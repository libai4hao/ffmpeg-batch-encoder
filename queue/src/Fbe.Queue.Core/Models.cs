using System.Reflection;
using System.Text.Json.Serialization;

namespace Fbe.Queue.Core;

/// <summary>
/// 媒体类型。队列同一时刻只允许一个批次处于活动状态（类型锁）；
/// 混合模式（V3.26.0）下批次的类型记为 <see cref="Mixed"/>，锁也按"混合"记，
/// 于是同批可以同时装视频、图片、音频，逐段按自己的类型派发给对应引擎。
/// </summary>
[JsonConverter(typeof(JsonStringEnumConverter))]
public enum MediaKind
{
    None,
    Video,
    Image,
    Audio,
    /// <summary>批次级哨兵：本批不只一种类型。段自己的 Kind 永远是具体类型。</summary>
    Mixed
}

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum SegmentState
{
    Pending,
    Running,
    Completed,
    /// <summary>引擎正常返回、但判定为跳过（SKIPPED_*，且不属于需人工处理的那几种）。</summary>
    Skipped,
    Failed,
    Cancelled,
    Interrupted
}

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum BatchState
{
    /// <summary>有 Pending 段但尚未开始派发。</summary>
    Idle,
    Running,
    Paused,
    Completed,
    Cancelled
}

public static class SegmentStateExtensions
{
    public static bool IsTerminal(this SegmentState state) =>
        state is SegmentState.Completed or SegmentState.Skipped or SegmentState.Failed or SegmentState.Cancelled or SegmentState.Interrupted;

    public static bool IsActive(this SegmentState state) =>
        state is SegmentState.Pending or SegmentState.Running;
}

/// <summary>
/// 一个 Segment = 一次引擎进程调用。
/// 视频/音频：每文件一个 Segment（引擎 -InputPath 只接受单文件或单目录）。
/// 图片：一个 Segment 可带多个路径（引擎 -InputPath 是 string[]）。
/// </summary>
public sealed class Segment
{
    public string Id { get; set; } = Guid.NewGuid().ToString("N");
    public List<string> Inputs { get; set; } = new();

    /// <summary>
    /// 本段的媒体类型（V3.26.0）。混合批次里同一批可以有不同的 Kind，派发时按它选引擎；
    /// 单类型批次也一律填上——老快照没有这个字段，读回来是 None，用 <see cref="Batch.KindOf"/> 兜底。
    /// </summary>
    public MediaKind Kind { get; set; } = MediaKind.None;

    /// <summary>
    /// 预检给出的编码器结论（V3.28.4）：amf-hevc / x265；null = 没预检过或结论未知。
    /// 只有它才能让"视频里 GPU 先于 CPU"成立——按扩展名或大小猜顺序等于编数据。
    /// </summary>
    public string? PlannedEncoder { get; set; }
    public SegmentState State { get; set; } = SegmentState.Pending;
    public int Attempt { get; set; } = 1;

    public string? JobId { get; set; }
    /// <summary>同一次引擎进程调用（分块派发）里的所有 Segment 共享一个 RunGroupId；单文件派发时为空。</summary>
    public string? RunGroupId { get; set; }
    public string? ProgressPath { get; set; }
    public string? ResultPath { get; set; }
    public string? CancelPath { get; set; }

    public DateTime? StartedUtc { get; set; }
    public DateTime? FinishedUtc { get; set; }
    public int? ExitCode { get; set; }

    /// <summary>引擎 result.json 的 status：completed / failed / cancelled。</summary>
    public string? EngineStatus { get; set; }
    public string? SkipReason { get; set; }
    public string? Message { get; set; }
    public string? OutputPath { get; set; }
    public string? ManifestPath { get; set; }
    public string? ValidationLevel { get; set; }
    public string? RunId { get; set; }

    /// <summary>失败的关键原因（一行，给列表用）。完整过程仍在 Message 与引擎日志里。</summary>
    public string? FailureReason { get; set; }

    // 运行期进度（只更新内存，不每次重写快照）
    public string Stage { get; set; } = "";
    public double Percent { get; set; }
    public double? Fps { get; set; }
    public double? Speed { get; set; }
    public double? EtaSeconds { get; set; }
    public string? Encoder { get; set; }

    /// <summary>
    /// 等待中的原因（FR-9，显示层状态、不新增持久状态机）：引擎在文件边界写了 `thermal-wait` 时
    /// 这里是"降温等待 78.4℃"，`thermal-resume` 或下一条普通进度到达时清空。
    /// </summary>
    public string? WaitingFor { get; set; }

    /// <summary>最近一条进度记录的时间（本地进程时钟，只用于"无进度 N 分钟"判定，不进快照语义）。</summary>
    public DateTime? LastProgressUtc { get; set; }

    /// <summary>F8 已按下、引擎尚未退出：界面显示"取消中"而不是装作还在正常跑。</summary>
    public DateTime? CancelRequestedUtc { get; set; }
    public long? SourceBytes { get; set; }
    public long? OutputBytes { get; set; }

    public string DisplayName => Inputs.Count switch
    {
        0 => "(空)",
        1 => Path.GetFileName(Inputs[0]),
        _ => $"{Path.GetFileName(Inputs[0])} 等 {Inputs.Count} 个文件"
    };

    /// <summary>压制比率（输出/源，百分数）。任一字节数缺失时返回 null——不猜一个看起来像真的数字。</summary>
    public double? RatioPercent =>
        SourceBytes is > 0 && OutputBytes is > 0 ? OutputBytes.Value * 100.0 / SourceBytes.Value : null;

    /// <summary>本文件耗时。运行中按"到现在"算，所以列表里能实时涨。</summary>
    public TimeSpan? Elapsed(DateTime nowUtc) =>
        StartedUtc is { } started ? (FinishedUtc ?? nowUtc) - started : null;

    /// <summary>
    /// 本段对应的逐文件引擎状态（V3.26.1）：视频/音频的 <c>SKIPPED_*</c> 在这里，<c>SkipReason</c> 只是给人看的说明。
    /// 老快照没有这个字段（null），IsSkipped 会退回按 reason 前缀判断。
    /// </summary>
    public string? FileStatus { get; set; }

    /// <summary>
    /// 完成但被跳过：机器口径看逐文件 status（<c>SKIPPED_*</c>），不能看 reason——
    /// 引擎的 reason 是自由文本：视频写 <c>GAIN_BELOW_THRESHOLD…</c>、<c>HDR_OR_DOLBY_VISION…</c>，
    /// 音频成功写"已发布"、跳过写"有损源…不做归档转码"。两种口径混用会同时误报两类（V3.26.0 的教训）。
    /// </summary>
    public bool IsSkipped => State == SegmentState.Skipped
                             || (State == SegmentState.Completed
                                 && (FileStatus is { Length: > 0 } status
                                     ? status.StartsWith("SKIPPED", StringComparison.OrdinalIgnoreCase)
                                     : SkipReason is { Length: > 0 } reason
                                       && reason.StartsWith("SKIPPED", StringComparison.OrdinalIgnoreCase)));

    /// <summary>
    /// 深拷贝一份段（<see cref="Inputs"/> 单独复制）。只给 <see cref="QueueViewSnapshot"/> 用：
    /// 界面拿到的是与队列内部完全脱钩的副本，管道线程或派发线程再改内部对象也回写不到它。
    /// 新增字段时必须在这里补上，否则界面会读到默认值——漏一个字段不会报错，只会显示错。
    /// </summary>
    public Segment Clone() => new()
    {
        Id = Id,
        Inputs = new List<string>(Inputs),
        Kind = Kind,
        PlannedEncoder = PlannedEncoder,
        State = State,
        Attempt = Attempt,
        JobId = JobId,
        RunGroupId = RunGroupId,
        ProgressPath = ProgressPath,
        ResultPath = ResultPath,
        CancelPath = CancelPath,
        StartedUtc = StartedUtc,
        FinishedUtc = FinishedUtc,
        ExitCode = ExitCode,
        EngineStatus = EngineStatus,
        SkipReason = SkipReason,
        Message = Message,
        OutputPath = OutputPath,
        ManifestPath = ManifestPath,
        ValidationLevel = ValidationLevel,
        RunId = RunId,
        FailureReason = FailureReason,
        Stage = Stage,
        Percent = Percent,
        Fps = Fps,
        Speed = Speed,
        EtaSeconds = EtaSeconds,
        Encoder = Encoder,
        WaitingFor = WaitingFor,
        LastProgressUtc = LastProgressUtc,
        CancelRequestedUtc = CancelRequestedUtc,
        SourceBytes = SourceBytes,
        OutputBytes = OutputBytes,
        FileStatus = FileStatus
    };
}

/// <summary>入队时锁定的设置快照；全局默认变更只影响之后新建的批次。</summary>
public sealed class BatchSettings
{
    /// <summary>
    /// 模式（预设）名，见 <see cref="Modes"/>：video / video-movie / video-mmd / image / audio。
    /// 空字符串 = 未选模式（沿用各自字段的默认值，与旧快照行为一致）。
    /// 模式只决定引擎与 profile/门槛，输出目录仍由 OutputRoot 单独决定。
    /// </summary>
    public string Mode { get; set; } = "";

    /// <summary>external = 镜像到 OutputRoot；source = 产物写在源文件旁（不同文件名）。</summary>
    public string OutputMode { get; set; } = "external";
    public string OutputRoot { get; set; } = "";

    /// <summary>
    /// 按类型记住的输出位置（V3.28.6，FR-12）：video / image / audio / mixed →
    /// "source" 或 "external|&lt;根&gt;"。换类型时直接沿用该类型上次的选择，首次才问。
    /// 取代 V3.25.16 的"换模式一律清空"——那条规则的本意是防串根，按类型各记一份同样做得到。
    /// </summary>
    public Dictionary<string, string> OutputRoots { get; set; } = new(StringComparer.OrdinalIgnoreCase);
    public bool Recursive { get; set; } = true;

    public string VideoProfile { get; set; } = "live";
    public int VideoMinGainPercent { get; set; } = 5;

    /// <summary>
    /// 视频编码器策略（V3.28.0）：auto = 引擎按源自行分流（8-bit 走 AMF、10-bit 走 x265）。
    /// 只有模式里显式写了非 auto 才会被派发；auto 不传，保持旧批次命令行逐字不变。
    /// 强制 amf-hevc 会让 10-bit 源整片 SKIPPED_AMF_10BIT，内置模式都不这么做。
    /// </summary>
    public string VideoEncoder { get; set; } = "auto";

    /// <summary>
    /// AMF 的 CQP I/P 量化参数（V3.28.0）。null = 不传，引擎用默认 24/26（旧批次行为）。
    /// 只有 AMF 走 CQP 时才有意义：x265 路径用的是 profile 自带的 CRF，两者互不影响。
    /// </summary>
    public int? VideoAmfQpI { get; set; }
    public int? VideoAmfQpP { get; set; }

    /// <summary>
    /// 封面策略（V3.29.11）：源视频自带 attached_pic 封面时怎么办。
    /// keep（默认，与引擎默认一致）= 保留原有封面；overwrite = 即使源有封面也用抽帧封面覆盖。
    /// 只有非 keep 才派发 -CoverPolicy，默认值下命令行逐字不变。
    /// </summary>
    public string VideoCoverPolicy { get; set; } = "keep";

    /// <summary>
    /// 覆盖"没有本工具来源清单的同名产物"（V3.29.17；V3.29.20 起视频/音频/图片统一）。只在源文件旁模式
    /// （source）下有意义：默认 false = 引擎的三态保护，无清单产物一律 SKIPPED_UNTRACKED_EXISTING
    /// （它可能是同名的真源）；true = 显式授权替换那一个文件（原子替换失败会回滚），源文件本身永远只读。
    /// 与 <see cref="ConflictPolicy"/> 正交：overwrite 只覆盖"有清单"的产物。建批时冻结。
    /// 属性名保留 Video 前缀是为了不破坏已持久化的队列状态；它对三种媒体都生效。
    /// </summary>
    public bool VideoReplaceUntracked { get; set; }

    /// <summary>
    /// 收益不足时自动更激进重试的次数（V3.29.11）：AMF cqp 的 QP +4 / x265 的 CRF +3。
    /// 2 = 引擎默认（与不传等价，所以默认不派发）；0 = 关闭，回到"编完不达标直接丢弃"。
    /// </summary>
    public int VideoLowGainRetries { get; set; } = 2;

    /// <summary>
    /// 编码前预估采样的秒数（V3.29.130）。引擎默认 8 秒、每个视频最多 3 个窗口——在正式编码前先跑
    /// 一遍采样编码，只用于 ETA 与输出体积预估（默认 SkipIfEstimatedGainBelowThreshold 关闭时不跳过正式编码）。
    /// 以前队列一个采样参数都不传，队列/TUI 批次关不掉这笔额外开销。8 = 引擎默认（不传，命令行逐字不变）；
    /// 0 = 关闭采样，ETA 由正式编码的实时进度接管（不改编码质量参数）。
    /// </summary>
    public int VideoEstimateSampleSeconds { get; set; } = 8;

    /// <summary>
    /// 预估采样的窗口数（V3.29.130）：3 = 引擎默认（三点，体积误差带 0.8–1.25 倍）；
    /// 1 = 单点快速（误差带自动放宽到 0.5–1.5 倍）。只在 <see cref="VideoEstimateSampleSeconds"/> &gt; 0 时有意义；
    /// 默认 3 不传，偏离默认才派发 -EstimateSamplePoints（合法范围 1..5，与引擎 ValidateRange(1,5) 一致；1 = 单点快速，2..5 取多点中位数）。
    /// </summary>
    public int VideoEstimateSamplePoints { get; set; } = 3;

    /// <summary>
    /// 编码与完整解码校验重叠流水线（V3.29.142，引擎 V3.29.134）：默认 false = 不传 -OverlapVerify，
    /// 命令行与旧批次逐字不变。true 时才派发；仅实际编码器 AMF、启用完整解码校验且非末文件走
    /// 后台异步校验，x265/-NoDecodeVerify/末文件仍同步。用内存与 CPU 并发换时间（4K 校验峰值约 378 MB
    /// 叠加在编码进程上），要省资源就保持关闭。建批时冻结；改默认值只影响未开跑的批次与之后新建的批次。
    /// </summary>
    public bool VideoOverlapVerify { get; set; }

    /// <summary>
    /// P-001：全解码校验失败且归因是"复制音频流不可解"时的兜底。off（默认）保持历史行为；
    /// reencode 会把音频重编码一次再校验，代价是音轨不再流复制。建批时冻结，改默认值不影响已入队批次。
    /// </summary>
    public string AudioFallback { get; set; } = "off";

    /// <summary>
    /// 全解码验证超时秒数。-1 = 自动（引擎按媒体时长推导），0 = 不限时，>0 = 固定值。
    /// 以前队列不传这个参数，引擎默认 0，等于队列派发的任务在验证阶段永远不限时：
    /// 坏盘、断开的网络共享、卡死的解码器能把整批挂在那里。
    /// </summary>
    public int VerifyTimeoutSeconds { get; set; } = -1;

    /// <summary>探测超时秒数（ffprobe）。与时长无关，固定值即可；0 = 不限时。</summary>
    public int ProbeTimeoutSeconds { get; set; } = 120;

    /// <summary>编码挂起看门狗秒数（视频）。0 = 关闭。</summary>
    public int StallTimeoutSeconds { get; set; } = 600;

    /// <summary>音频编码超时秒数。-1 = 自动（引擎按时长推导），0 = 不限时。</summary>
    public int EncodeTimeoutSeconds { get; set; } = -1;

    /// <summary>
    /// 解码线程数。-1 = 自动（引擎取逻辑核数一半，落在 2..8），0 = 不传、交给 ffmpeg 默认（全部核），>0 = 固定。
    /// 队列以前完全不传，等于默认吃满全部核；解码 + 滤镜 + 硬件编码同时满载会把长批次推过高温保护。
    /// </summary>
    public int DecoderThreads { get; set; } = -1;

    /// <summary>滤镜线程数，取值含义同 <see cref="DecoderThreads"/>。</summary>
    public int FilterThreads { get; set; } = -1;

    /// <summary>
    /// 温度保护阈值（V3.29.98）：0 = 关闭（默认，与引擎一致）。>0 时派发 -ThermalMaxC，
    /// 引擎在**文件之间**到这条线就暂停采样、回落到回差以下再继续；等满 ThermalMaxWaitMinutes
    /// 仍不回落就停机。以前队列完全不传，长批次只能靠人盯——引擎那套温控写了却没人用得上。
    /// </summary>
    public int ThermalMaxC { get; set; }

    /// <summary>
    /// 恢复温度（回差下沿）。0 = 交给引擎按 MaxC-8 自动算，这是常态；只有需要更宽/更窄的回差才显式给。
    /// </summary>
    public int ThermalResumeC { get; set; }

    /// <summary>
    /// 读不到温度就停（默认 false = 只告警继续）。无人值守的长批次建议打开：传感器被占用、
    /// 命令写错、驱动没装时，"看起来有温控"比没有更危险。
    /// </summary>
    public bool ThermalRequireSensor { get; set; }

    /// <summary>
    /// 编码中的实时温控（V3.29.96 引擎能力；V3.29.98 起队列可开）：越线挂起 ffmpeg、回落恢复，
    /// 挂起超过引擎的 ThermalWatchdogMaxPauseSeconds 才终止本文件。只在 <see cref="ThermalMaxC"/> &gt; 0 时有意义。
    /// </summary>
    public bool ThermalWatchdog { get; set; }

    /// <summary>
    /// GPU 利用率只观测（V3.29.99 引擎能力；V3.29.100 起队列可开）：编码中按间隔采本进程
    /// Video Encode 占用、越线写事件与计数，但**不改编码节奏**。想先摸清机器实际占用时用这个。
    /// </summary>
    public bool GpuUtilObserve { get; set; }

    /// <summary>
    /// GPU 利用率越线就节流（V3.29.99 引擎能力；V3.29.100 起队列可开）：越线挂起 ffmpeg、
    /// 按占空比停/跑，回落恢复。与温度保护相互独立——温度是滞后指标，利用率是先行指标。
    /// </summary>
    public bool GpuUtilWatchdog { get; set; }

    /// <summary>
    /// 利用率阈值（百分比）。0 = 不传，交给引擎默认 90。>0 才派发 -GpuUtilMaxPercent，
    /// 与 ThermalMaxC 同一口径："没设过"和"设成 0"不是一回事，0 在这里表示不干预。
    /// </summary>
    public int GpuUtilMaxPercent { get; set; }

    /// <summary>
    /// 采样间隔（秒）。0 = 不传，交给引擎默认 30。引擎下限 15：单次计数器查询本身约 2 秒，
    /// 压得更密等于自己成了负载。
    /// </summary>
    public int GpuUtilPollSeconds { get; set; }

    /// <summary>
    /// 越线后对后续文件降档（V3.29.103 引擎能力；V3.29.104 起队列可开）：连续几个文件都有越线
    /// 记录时，把后续文件的 QP/CRF 抬一档。**它改的是产物参数**（画质换发热），所以默认关；
    /// 且必须有占用数据才算得动，EngineRunner 在观测/节流都没开时会补一个 -GpuUtilObserve。
    /// </summary>
    public bool GpuUtilDownshift { get; set; }

    /// <summary>连续多少个文件越线才降一档。0 = 不传，交给引擎默认 2。</summary>
    public int GpuUtilDownshiftAfterFiles { get; set; }

    /// <summary>每降一档 AMF QP 加多少。0 = 不传，交给引擎默认 4。</summary>
    public int GpuUtilDownshiftQpStep { get; set; }

    /// <summary>每降一档 x265 CRF 加多少。0 = 不传，交给引擎默认 2。</summary>
    public int GpuUtilDownshiftCrfStep { get; set; }

    /// <summary>最多降几档。0 = 不传，交给引擎默认 2。</summary>
    public int GpuUtilDownshiftMaxSteps { get; set; }

    public string ImageProfile { get; set; } = "photo";
    public string ImageTargetFormat { get; set; } = "Source";
    public int ImageQuality { get; set; }
    public string VipsPath { get; set; } = "";

    public string AudioPreset { get; set; } = "archive";
    public double AudioMinGainPercent { get; set; } = 2;

    /// <summary>
    /// 视频/音频一次派发最多合并多少个文件（V3.25.0 的 -InputListPath）。
    /// 1 = 每文件一个引擎进程（V3.24 行为，进程启动开销最大但取消/重试粒度最细）。
    /// >1 = 连续 Pending 段合成一次调用，引擎在文件边界检查取消；逐文件结果由 result.files 映射回各段。
    /// 图片忽略此项：一次 Add 的全部图片本来就合成一个 Segment（引擎收 -InputListPath）。
    /// </summary>
    public int ChunkSize { get; set; } = 1;

    /// <summary>
    /// 组间派发顺序（V3.28.3）：
    ///   video-first（默认）= 视频 → 音频 → 图片，视频排前面是因为它最慢、最容易堵住后面；
    ///   as-added          = 按首次出现顺序，不看类型。
    /// 组内规则不变（同类型同卷、不要求连续）。`light-first` 明确不实现：单 Worker 下它只换来
    /// "短任务先完成"，却要多一套排序与测试面。
    /// </summary>
    public string OrderPolicy { get; set; } = "video-first";

    /// <summary>
    /// 已有同名产物怎么办（V3.28.3）：
    ///   skip（默认）= 交给引擎的三态保护（SKIPPED_EXISTS 复用 / STALE / UNTRACKED），一个字节都不动；
    ///   overwrite   = 派发时带 -Overwrite，引擎重压并覆盖（ReplaceFile，失败有备份回滚）。
    /// 没有"加序号"：续跑靠清单认同一个产物，加序号会让每次重跑都生成新文件。
    /// </summary>
    public string ConflictPolicy { get; set; } = "skip";

    /// <summary>
    /// 本批次的镜像根（V3.25.1）：列表模式下产物路径 = OutputRoot + 相对该根的路径。
    /// 必须在建批时固定，否则同一文件会随 -ChunkSize 分组落到不同子目录
    /// （分块派发刚上线时就是这样：a.mp4 + sub\b.mp4 同组时 b 落 out\sub\b.hevc.mp4，
    /// 单独跑却落 out\b.hevc.mp4，重跑即产生第二份产物）。
    /// 批次开始派发后锁定：之后追加的文件若不在该根下，逐项拒绝而不是悄悄挪动别人的输出位置。
    /// 空字符串 = 交给引擎按本次调用的公共父目录推导（只在不走队列、手工调引擎时才发生）。
    /// </summary>
    public string MirrorRoot { get; set; } = "";

    public BatchSettings Clone()
    {
        var copy = (BatchSettings)MemberwiseClone();
        // 字典是引用类型，浅拷贝会让批次和默认值共用一个记忆表：该批次一改，默认值跟着变
        copy.OutputRoots = OutputRoots is null
            ? new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
            : new Dictionary<string, string>(OutputRoots, StringComparer.OrdinalIgnoreCase);
        return copy;
    }

    /// <summary>
    /// 把另一份设置搬到自己身上（V3.29.62，ARCHITECTURE §4.2）。
    /// <para>
    /// 以前 <c>QueueService.UpdateDefaults</c> 手写二十多行 <c>settings.X = _snapshot.Defaults.X</c>，
    /// 补新设置项时漏一行**不报错**：默认值改了、正在排队的批次不跟，用户看到的是
    /// "F10 里改了封面策略，F5 跑出来还是老样子"（当时的漏项就是 `VideoCoverPolicy` /
    /// `VideoLowGainRetries` / `AudioFallback` / `Recursive`）。这里改成按属性表搬，
    /// 新增字段自动跟随，漏项由自检的反射用例抓。
    /// </para>
    /// <para>
    /// 三个例外由调用方管，不在这里搬：<c>OutputMode</c> / <c>OutputRoot</c>（"还没选输出方式"时
    /// 绝不能拿空值覆盖已建批次的位置）、<c>MirrorRoot</c>（要按该批次自己的输入重算）。
    /// </para>
    /// </summary>
    public void CopyFrom(BatchSettings other, bool includeOutput = true)
    {
        foreach (var prop in typeof(BatchSettings).GetProperties(BindingFlags.Public | BindingFlags.Instance))
        {
            if (!prop.CanRead || !prop.CanWrite || prop.GetIndexParameters().Length > 0) continue;
            if (prop.Name is nameof(MirrorRoot)) continue;
            if (!includeOutput && prop.Name is nameof(OutputMode) or nameof(OutputRoot)) continue;

            // 字典必须换新对象，否则批次与默认值共用同一张记忆表。
            if (prop.Name is nameof(OutputRoots))
            {
                OutputRoots = other.OutputRoots is null
                    ? new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
                    : new Dictionary<string, string>(other.OutputRoots, StringComparer.OrdinalIgnoreCase);
                continue;
            }

            prop.SetValue(this, prop.GetValue(other));
        }
    }
}

/// <summary>
/// 输出方式的三种状态（V3.25.16）：
///   source  = 产物写在源文件旁；
///   external= 镜像到 OutputRoot；
///   空串    = 还没选（换模式后会被重置成这个状态，逼用户重新确认位置）。
/// 以前只有 source/external 两种，默认 external 且根为空，界面上和"已选 external"分不开：
/// 用户换了模式却还沿用上一类的输出目录，图片和视频混进同一个根。
/// 这里把"未选"做成显式状态，TUI/CLI/引擎三处都按同一个判定走。
/// </summary>
public static class OutputSettings
{
    public const string Unset = "";

    public static bool IsUnset(BatchSettings settings) => string.IsNullOrWhiteSpace(settings.OutputMode);

    public static bool IsSource(BatchSettings settings) =>
        string.Equals(settings.OutputMode, "source", StringComparison.OrdinalIgnoreCase);

    public static bool IsExternal(BatchSettings settings) =>
        string.Equals(settings.OutputMode, "external", StringComparison.OrdinalIgnoreCase);

    /// <summary>需要用户做决定：没选过，或选了指定目录却没填根。</summary>
    public static bool NeedsDecision(BatchSettings settings) =>
        IsUnset(settings) || (IsExternal(settings) && string.IsNullOrWhiteSpace(settings.OutputRoot));

    public static void Clear(BatchSettings settings)
    {
        settings.OutputMode = Unset;
        settings.OutputRoot = "";
    }

    public static void UseSource(BatchSettings settings)
    {
        settings.OutputMode = "source";
        settings.OutputRoot = "";
        Remember(settings);
    }

    public static void UseExternal(BatchSettings settings, string root)
    {
        settings.OutputMode = "external";
        settings.OutputRoot = root;
        Remember(settings);
    }

    /// <summary>按类型记忆的键：video / image / audio / mixed；模式还没选时为空（不记忆也不回填）。</summary>
    public static string KindKey(BatchSettings settings)
    {
        var preset = Modes.Find(settings.Mode);
        if (preset is null) return "";
        return preset.Kind switch
        {
            MediaKind.Video => "video",
            MediaKind.Image => "image",
            MediaKind.Audio => "audio",
            MediaKind.Mixed => "mixed",
            _ => ""
        };
    }

    /// <summary>把当前选择记进该类型那一格（混合模式同时记 video/image/audio 三格：一批只有一个根）。</summary>
    public static void Remember(BatchSettings settings)
    {
        var key = KindKey(settings);
        if (key.Length == 0 || IsUnset(settings)) return;
        if (settings.OutputRoots is null) settings.OutputRoots = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);

        var spec = IsSource(settings) ? "source" : "external|" + settings.OutputRoot;
        settings.OutputRoots[key] = spec;
        if (key == "mixed")
        {
            settings.OutputRoots["video"] = spec;
            settings.OutputRoots["image"] = spec;
            settings.OutputRoots["audio"] = spec;
        }
    }

    /// <summary>
    /// 换类型后回填该类型的记忆（V3.28.6）。没记过、或混合输入各类型记的根不一致时，
    /// 回到"未选"让调用方问一次——不一致就替用户挑一个，正是 R3' 要避免的事。
    /// </summary>
    public static bool ApplyRemembered(BatchSettings settings)
    {
        var key = KindKey(settings);
        if (key.Length == 0) { Clear(settings); return false; }
        if (settings.OutputRoots is null) { Clear(settings); return false; }

        if (key == "mixed")
        {
            // 混合批次只有"三类都记过、且记得完全一致"才自动回填。缺格不算一致：
            // 只有 Video 记过时，去掉空值再 Distinct 只剩一个根，旧逻辑会把它当成三类共识悄悄沿用，
            // 而用户根本没给图片/音频选过输出位置。
            var kinds = new[] { "video", "image", "audio" };
            var specs = kinds
                .Select(k => settings.OutputRoots.TryGetValue(k, out var value) ? value : "")
                .ToArray();
            if (specs.All(spec => !string.IsNullOrWhiteSpace(spec))
                && specs.Distinct(StringComparer.OrdinalIgnoreCase).Count() == 1)
            {
                return ApplySpec(settings, specs[0]);
            }
            Clear(settings);
            return false;
        }

        if (settings.OutputRoots.TryGetValue(key, out var spec)) return ApplySpec(settings, spec);
        // 没记过：必须回到"未选"让界面问一次。这里曾经写成 TryGetValue(...) && ApplySpec(...)，
        // 短路后直接返回 false 却没清空——上一类的根就这么留在了新类型的设置里（自检当场逮到）。
        Clear(settings);
        return false;
    }

    private static bool ApplySpec(BatchSettings settings, string spec)
    {
        if (string.Equals(spec, "source", StringComparison.OrdinalIgnoreCase))
        {
            settings.OutputMode = "source";
            settings.OutputRoot = "";
            return true;
        }
        const string prefix = "external|";
        if (spec is not null && spec.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
        {
            var root = spec.Substring(prefix.Length).Trim();
            if (root.Length > 0)
            {
                settings.OutputMode = "external";
                settings.OutputRoot = root;
                return true;
            }
        }
        settings.OutputMode = Unset;
        settings.OutputRoot = "";
        return false;
    }
}

public sealed class Batch
{
    public string Id { get; set; } = Guid.NewGuid().ToString("N");
    public MediaKind MediaKind { get; set; }
    public BatchState State { get; set; } = BatchState.Idle;
    public BatchSettings Settings { get; set; } = new();
    public List<Segment> Segments { get; set; } = new();
    public DateTime CreatedUtc { get; set; } = DateTime.UtcNow;

    /// <summary>运行中追加次数（仅用于界面提示）。</summary>
    public int AppendedCount { get; set; }

    /// <summary>
    /// 本批的 GPU 采样成绩（V3.29.116，只有开了 <c>--gpu-sample</c> 且采样器正常收尾才有）。
    /// </summary>
    public GpuSampleSummary? GpuSample { get; set; }

    public int CountOf(SegmentState state) => Segments.Count(s => s.State == state);
    public bool HasActiveSegments() => Segments.Any(s => s.State.IsActive());

    /// <summary>混合批次（V3.26.0）：批次类型记为 Mixed，段各自带具体类型。</summary>
    public bool IsMixed => MediaKind == MediaKind.Mixed;

    /// <summary>
    /// 某一段的媒体类型。老快照（V3.25.x 及更早）的段没有 Kind 字段，读回是 None，
    /// 这时退回批次类型；混合批次的段不可能缺 Kind（建段时就写死）。
    /// </summary>
    public MediaKind KindOf(Segment segment) =>
        segment.Kind != MediaKind.None
            ? segment.Kind
            : (IsMixed ? MediaKind.None : MediaKind);

    /// <summary>本批实际出现的类型，固定按 视频 → 图片 → 音频 的顺序，便于比对与展示。</summary>
    public IReadOnlyList<MediaKind> KindsUsed()
    {
        var used = new List<MediaKind>();
        foreach (var kind in new[] { MediaKind.Video, MediaKind.Image, MediaKind.Audio })
        {
            if (Segments.Any(s => KindOf(s) == kind)) used.Add(kind);
        }
        return used;
    }

    /// <summary>一句话的类型说明：单类型给"视频"，混合给"混合（视频 2 / 图片 5 / 音频 1）"。</summary>
    public string KindSummary()
    {
        var counts = new List<string>();
        foreach (var kind in new[] { MediaKind.Video, MediaKind.Image, MediaKind.Audio })
        {
            var n = Segments.Count(s => KindOf(s) == kind);
            if (n > 0) counts.Add($"{MediaKinds.KindLabel(kind)} {n}");
        }
        if (counts.Count == 0) return MediaKinds.KindLabel(MediaKind);
        return IsMixed || counts.Count > 1
            ? $"混合（{string.Join(" / ", counts)}）"
            : MediaKinds.KindLabel(MediaKind);
    }

    /// <summary>
    /// 批次汇总：成功 / 跳过 / 失败 / 取消 / 中断 / 待处理、总耗时、总节省字节。
    /// 抽成纯函数（带 nowUtc 参数）是为了让自检能断言口径，而不是靠读界面猜。
    /// 耗时 = 最早开始 → 最晚结束；还没跑完时右端取 now，界面上能看到它一直涨。
    /// 节省空间按已完成且有双端字节的段累加，输出变大的文件贡献负值——报喜不报忧会骗人。
    /// </summary>
    public BatchSummary Summarize(DateTime nowUtc)
    {
        int ok = 0, skipped = 0, failed = 0, cancelled = 0, interrupted = 0, pending = 0;
        long saved = 0;
        DateTime? firstStart = null;
        DateTime? lastFinish = null;

        foreach (var segment in Segments)
        {
            switch (segment.State)
            {
                case SegmentState.Completed when segment.IsSkipped: skipped++; break;
                case SegmentState.Skipped: skipped++; break;
                case SegmentState.Completed: ok++; break;
                case SegmentState.Failed: failed++; break;
                case SegmentState.Cancelled: cancelled++; break;
                case SegmentState.Interrupted: interrupted++; break;
                default: pending++; break;
            }

            if (segment.StartedUtc is { } started && (firstStart is null || started < firstStart)) firstStart = started;
            if (segment.FinishedUtc is { } finished && (lastFinish is null || finished > lastFinish)) lastFinish = finished;

            if (segment.State == SegmentState.Completed
                && segment.SourceBytes is > 0
                && segment.OutputBytes is > 0)
            {
                saved += segment.SourceBytes.Value - segment.OutputBytes.Value;
            }
        }

        var elapsed = firstStart is null ? TimeSpan.Zero : (lastFinish ?? nowUtc) - firstStart.Value;
        return new BatchSummary(ok, skipped, failed, cancelled, interrupted, pending, saved, elapsed);
    }

    /// <summary>
    /// 深拷贝整批（设置走 <see cref="BatchSettings.Clone"/>，段逐个 <see cref="Segment.Clone"/>）。
    /// 只给 <see cref="QueueViewSnapshot"/> 用：副本上的 <see cref="Segments"/> 是界面私有的，
    /// 枚举它不会和管道线程的 Add 抢同一个 List&lt;T&gt;（那是"集合已修改"的来源）。
    /// 副本仍然是可变类型——界面不写它，写入一律走 <see cref="QueueService.ApplyPlan"/> 这类加锁入口。
    /// </summary>
    public Batch DeepClone() => new()
    {
        Id = Id,
        MediaKind = MediaKind,
        State = State,
        Settings = Settings.Clone(),
        Segments = Segments.Select(s => s.Clone()).ToList(),
        CreatedUtc = CreatedUtc,
        AppendedCount = AppendedCount,
        GpuSample = GpuSample?.Clone()
    };
}

/// <summary>
/// 批次跑完后回填的 GPU 采样成绩（V3.29.116）。全部可空：驱动可能不报编码引擎、机器可能没温度探针，
/// 那时界面就不显示那一段，而不是显示 0。它不参与编码决策，也不进 <c>encoderParamHash</c>。
/// </summary>
public sealed class GpuSampleSummary
{
    public int SampleCount { get; set; }
    public double DurationSeconds { get; set; }
    public double? PeakEncodePercent { get; set; }
    /// <summary>
    /// 通用 video 引擎峰值（V3.29.118）。AMD 只报一个 video 引擎、编解码合并计数，
    /// 不能塞进 <see cref="PeakEncodePercent"/> 冒充编码占用；两个字段各自可空、各自显示。
    /// </summary>
    public double? PeakVideoPercent { get; set; }
    public double? PeakMemoryMb { get; set; }
    public double? MaxTempC { get; set; }
    public string? StopReason { get; set; }
    public string? CsvPath { get; set; }
    public DateTime CapturedUtc { get; set; } = DateTime.UtcNow;

    /// <summary>从一次采样的成绩单生成回填对象（V3.29.118）。编码与通用 video 各自保留，不合并。</summary>
    public static GpuSampleSummary FromReport(GpuSamplerReport report) => new()
    {
        SampleCount = report.SampleCount,
        DurationSeconds = report.DurationSeconds,
        PeakEncodePercent = report.PeakEncodePercent,
        PeakVideoPercent = report.PeakVideoPercent,
        PeakMemoryMb = report.PeakMemoryMb,
        MaxTempC = report.MaxTempC,
        StopReason = report.StopReason,
        CsvPath = report.CsvPath
    };

    public GpuSampleSummary Clone() => (GpuSampleSummary)MemberwiseClone();
}

/// <summary>
/// 界面读取队列的只读入口：<see cref="QueueService.ViewSnapshot"/> 在 <c>_gate</c> 内一次性深拷出来。
/// 以前界面直接拿 <c>CurrentBatch</c> / <c>Defaults</c> / <c>RunningSegment</c> 的可变引用去读，
/// 管道线程一 Add 就是"集合已修改"、预检写回段又不在锁内；现在界面只碰这份副本。
/// </summary>
public sealed class QueueViewSnapshot
{
    public MediaKind LockedMediaKind { get; init; }
    public bool IsPaused { get; init; }

    /// <summary>当前批次的深拷贝（没有批次时为 null）。</summary>
    public Batch? CurrentBatch { get; init; }

    /// <summary>正在跑的段的深拷贝（没有运行中的段时为 null）。</summary>
    public Segment? Running { get; init; }

    /// <summary>默认设置的克隆。</summary>
    public BatchSettings Defaults { get; init; } = new();
}

/// <summary>一次批次汇总的纯数据（见 <see cref="Batch.Summarize"/>）。</summary>
public readonly record struct BatchSummary(
    int Ok,
    int Skipped,
    int Failed,
    int Cancelled,
    int Interrupted,
    int Pending,
    long SavedBytes,
    TimeSpan Elapsed)
{
    public int Total => Ok + Skipped + Failed + Cancelled + Interrupted + Pending;
    public int Done => Total - Pending;
}

public sealed class QueueSnapshot
{
    /// <summary>
    /// 快照格式版本。默认 <b>0</b> 而不是当前版（V3.29.24）：以前默认当前版，导致"文件里根本没有
    /// SchemaVersion 字段"的旧快照被判成"已是当前版"，迁移分支永不触发。0 表示"没写过版本"，
    /// 一律走迁移；落盘时由 <see cref="QueueStore.Save"/> 统一盖成当前版。
    /// </summary>
    public int SchemaVersion { get; set; }
    public string QueueId { get; set; } = Guid.NewGuid().ToString("N");

    /// <summary>类型锁：当前批次仍有非终态段时等于批次类型，否则为 None。</summary>
    public MediaKind LockedMediaKind { get; set; } = MediaKind.None;

    public Batch? CurrentBatch { get; set; }
    public List<Batch> History { get; set; } = new();
    public BatchSettings Defaults { get; set; } = new();

    /// <summary>
    /// 日志保存目录（V3.29.11）。空 = 用默认位置（%LOCALAPPDATA%\FFmpegBatchEncoder\logs）。
    /// 在 TUI 设置页里改过就记在这里，下次启动直接沿用；命令行 --log-dir 仍然优先。
    /// 存的是"用户的选择"而不是解析结果：默认位置不可写时的回退每次启动重新算，不写回快照。
    /// </summary>
    public string LogDirectory { get; set; } = "";

    /// <summary>
    /// 集中清单主目录（V3.29.22）。空 = 尚未解析：启动时由 <see cref="ManifestPaths.Resolve"/>
    /// 定一次（升级取当时 <see cref="LogDirectory"/> 下的 manifests 作种子，新装落
    /// %LOCALAPPDATA%\FFmpegBatchEncoder\manifests），之后写回这里、不再跟着日志目录走。
    /// 存的是解析结果：改日志目录不会改它，否则改一次日志就丢一次续跑。
    /// </summary>
    public string ManifestDirectory { get; set; } = "";

    /// <summary>
    /// 历史清单主目录（V3.29.53，R3 读取链第 2 层）。主目录每换一次就把旧值追加进来，
    /// 只增不减、去重、不含当前主目录。引擎只读：启动时由队列写成
    /// <c>&lt;ManifestDirectory&gt;\.legacy-dirs.txt</c>（一行一个绝对路径），让换过目录之后
    /// 旧位置里那些清单仍然算数，不至于整批产物被判成无主。
    /// </summary>
    public List<string> LegacyManifestDirectories { get; set; } = new();

    public DateTime SavedUtc { get; set; } = DateTime.UtcNow;
}

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum RejectReason
{
    NotFound,
    Unsupported,
    ToolOutput,
    Duplicate,
    Unstable,
    InOutputRoot,
    OutputRootLocked,
    TypeMismatch,
    MixedKinds,
    /// <summary>选了模式（video/image/audio），本次输入里混着别的类型：按模式逐项拒绝并点名。</summary>
    ModeMismatch
}

public sealed class ImportReject
{
    public string Path { get; init; } = "";
    public RejectReason Reason { get; init; }
    public MediaKind Kind { get; init; } = MediaKind.None;
    public string Message { get; init; } = "";
}

public sealed class ImportCandidate
{
    public string Path { get; init; } = "";
    public MediaKind Kind { get; init; }
    public long Length { get; init; }
    public DateTime LastWriteUtc { get; init; }
}

/// <summary>一次导入（扫描）的结果：候选 + 拒绝项。类型锁策略由 QueueService 决定。</summary>
public sealed class ImportResult
{
    public List<ImportCandidate> Candidates { get; } = new();
    public List<ImportReject> Rejected { get; } = new();

    /// <summary>强制加入的候选（稳定判定没过，但调用方明确要求收）：Candidates 里也包含它们。</summary>
    public List<ImportCandidate> UnstableAccepted { get; } = new();
    public Dictionary<MediaKind, int> KindCounts { get; } = new();

    public int CountOf(MediaKind kind) => KindCounts.TryGetValue(kind, out var n) ? n : 0;

    public string DescribeKinds()
    {
        var parts = new List<string>();
        if (CountOf(MediaKind.Video) > 0) parts.Add($"{CountOf(MediaKind.Video)} 个视频");
        if (CountOf(MediaKind.Image) > 0) parts.Add($"{CountOf(MediaKind.Image)} 个图片");
        if (CountOf(MediaKind.Audio) > 0) parts.Add($"{CountOf(MediaKind.Audio)} 个音频");
        return parts.Count == 0 ? "0 个可处理文件" : string.Join("、", parts);
    }
}

/// <summary>Add 的最终结果：入队、拒绝与给用户的一句话说明。</summary>
public sealed class AddOutcome
{
    public ImportResult Import { get; init; } = new();
    public bool BatchCreated { get; init; }
    public bool Appended { get; init; }
    public bool WholeRejected { get; init; }
    public int AcceptedCount { get; init; }

    /// <summary>
    /// 混合类型输入、而当前模式不是「混合」：什么都没落盘，等用户确认要不要建成混合批次（FR-13 / R3'）。
    /// 调用方确认后带 <c>allowMixedKinds: true</c> 再调一次 <see cref="QueueService.Add"/>。
    /// 以前这种情况是整次拒绝，用户只能去 F6 换成混合模式、再把文件重拖一遍。
    /// </summary>
    public bool NeedsMixedConfirmation { get; init; }

    /// <summary>待确认时的类型计数（"视频 2、图片 5、音频 1"），给确认卡用；其它情况为空。</summary>
    public string MixedSummary { get; init; } = "";
    public string Message { get; init; } = "";
}
