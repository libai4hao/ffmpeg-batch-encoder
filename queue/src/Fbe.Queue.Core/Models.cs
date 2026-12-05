using System.Text.Json.Serialization;

namespace Fbe.Queue.Core;

/// <summary>媒体类型。队列同一时刻只允许一种类型处于活动批次（单类型锁）。</summary>
[JsonConverter(typeof(JsonStringEnumConverter))]
public enum MediaKind
{
    None,
    Video,
    Image,
    Audio
}

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum SegmentState
{
    Pending,
    Running,
    Completed,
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
        state is SegmentState.Completed or SegmentState.Failed or SegmentState.Cancelled or SegmentState.Interrupted;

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

    // 运行期进度（只更新内存，不每次重写快照）
    public string Stage { get; set; } = "";
    public double Percent { get; set; }
    public double? Fps { get; set; }
    public double? Speed { get; set; }
    public double? EtaSeconds { get; set; }
    public string? Encoder { get; set; }
    public long? SourceBytes { get; set; }
    public long? OutputBytes { get; set; }

    public string DisplayName => Inputs.Count switch
    {
        0 => "(空)",
        1 => Path.GetFileName(Inputs[0]),
        _ => $"{Path.GetFileName(Inputs[0])} 等 {Inputs.Count} 个文件"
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
    public bool Recursive { get; set; } = true;

    public string VideoProfile { get; set; } = "live";
    public int VideoMinGainPercent { get; set; } = 5;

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
    /// 本批次的镜像根（V3.25.1）：列表模式下产物路径 = OutputRoot + 相对该根的路径。
    /// 必须在建批时固定，否则同一文件会随 -ChunkSize 分组落到不同子目录
    /// （分块派发刚上线时就是这样：a.mp4 + sub\b.mp4 同组时 b 落 out\sub\b.hevc.mp4，
    /// 单独跑却落 out\b.hevc.mp4，重跑即产生第二份产物）。
    /// 批次开始派发后锁定：之后追加的文件若不在该根下，逐项拒绝而不是悄悄挪动别人的输出位置。
    /// 空字符串 = 交给引擎按本次调用的公共父目录推导（只在不走队列、手工调引擎时才发生）。
    /// </summary>
    public string MirrorRoot { get; set; } = "";

    public BatchSettings Clone() => (BatchSettings)MemberwiseClone();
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

    public int CountOf(SegmentState state) => Segments.Count(s => s.State == state);
    public bool HasActiveSegments() => Segments.Any(s => s.State.IsActive());
}

public sealed class QueueSnapshot
{
    public int SchemaVersion { get; set; } = 1;
    public string QueueId { get; set; } = Guid.NewGuid().ToString("N");

    /// <summary>类型锁：当前批次仍有非终态段时等于批次类型，否则为 None。</summary>
    public MediaKind LockedMediaKind { get; set; } = MediaKind.None;

    public Batch? CurrentBatch { get; set; }
    public List<Batch> History { get; set; } = new();
    public BatchSettings Defaults { get; set; } = new();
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
    public string Message { get; init; } = "";
}
