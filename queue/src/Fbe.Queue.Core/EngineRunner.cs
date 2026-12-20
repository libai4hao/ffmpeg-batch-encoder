using System.Collections.Concurrent;
using System.Diagnostics;
using System.Text;
using System.Text.Json;

namespace Fbe.Queue.Core;

public sealed class EngineFileResult
{
    public string Path { get; init; } = "";
    public string Status { get; init; } = "";
    public string? Output { get; init; }
    public string? SkipReason { get; init; }
    public string? ValidationLevel { get; init; }

    // V3.28.1 起 Compress-Video.ps1 -Plan 会带这五项，预检据此汇总"GPU 几个 / CPU 几个 / 多久"，
    // 不必再为每个文件单独 ffprobe。普通编码的 files[] 没有它们，保持 null。
    public string? PlannedEncoder { get; init; }
    public long? SourceBytes { get; init; }
    public double? DurationSeconds { get; init; }
    public string? PixelFormat { get; init; }
    public string? ResolutionClass { get; init; }
}

/// <summary>
/// 一次引擎进程调用。V3.24 之前恒为 1 个 Segment；V3.25.0 起视频/音频可按 BatchSettings.ChunkSize
/// 把多个连续 Pending 段合成一次调用（引擎 -InputListPath），所有段共享 jobId 与三个队列文件路径。
/// </summary>
public sealed class RunGroup
{
    public string Id { get; init; } = Guid.NewGuid().ToString("N");
    public required IReadOnlyList<Segment> Segments { get; init; }
    public string JobId { get; set; } = "";
    public string ProgressPath { get; set; } = "";
    public string ResultPath { get; set; } = "";
    public string CancelPath { get; set; } = "";
}

public sealed class EngineOutcome
{
    public int ExitCode { get; init; }
    public string? Status { get; init; }
    public string? Output { get; init; }
    public string? SkipReason { get; init; }
    public string? ManifestPath { get; init; }
    public string? ValidationLevel { get; init; }
    public string? RunId { get; init; }
    public bool ResultMissing { get; init; }
    public bool Killed { get; init; }

    /// <summary>强杀走的是哪条路：job（作业对象）/ tree（进程树）/ none（都失败）。未强杀时为 null。</summary>
    public string? KillPath { get; init; }

    /// <summary>强杀后进程仍未退出，队列放弃等待。此时判 INTERRUPTED，由用户决定重试。</summary>
    public bool Abandoned { get; init; }

    public string? LogPath { get; init; }

    /// <summary>result.json 缺失时引擎自己喊的最后一句（从队列日志尾部提取），用来代替"result.json 缺失"这种空话。</summary>
    public string? ErrorTail { get; init; }

    /// <summary>引擎 result.json 的 files[]（V3.25.0）：每个输入文件一行结果。单文件运行也可能带。</summary>
    public IReadOnlyList<EngineFileResult> Files { get; init; } = Array.Empty<EngineFileResult>();

    /// <summary>
    /// 契约不兼容（V3.29.54，§4.6）：非空表示这份 result 不能按当前口径入账，
    /// 组内所有段一律判失败，原因就是这行字。缺版本（v0 兼容）不在这里，见 <see cref="ContractLegacy"/>。
    /// </summary>
    public string? ContractError { get; init; }

    /// <summary>结果来自 V3.29.53 及更早的引擎（没有 schemaVersion 字段）：按其 v0 口径继续用。</summary>
    public bool ContractLegacy { get; init; }

    /// <summary>结果里声明的契约版本（null = 旧引擎没写）。</summary>
    public int? ContractSchemaVersion { get; init; }

    /// <summary>
    /// 派发被拒（V3.29.55）：队列包与引擎包主版本不同时的原文原因。非空表示这一段**根本没起进程**，
    /// 与"引擎跑了但失败"要分开说——否则用户会去翻一份不存在的作业日志。
    /// </summary>
    public string? DispatchRefused { get; init; }
}

/// <summary>
/// 引擎适配器：pwsh -NoProfile -File &lt;引擎&gt; + 队列四参数
/// （-QueueJobId / -QueueProgressPath / -QueueResultPath / -CancelFilePath）+ -ExitWithCode。
/// 只读源文件；不解析本地化控制台文本作为主接口，进度与结果都走 JSON。
/// </summary>
public sealed class EngineRunner
{
    private readonly QueueStore _store;
    private readonly string _repoRoot;
    private string _logDir;
    private string _manifestDir;
    private readonly string _pwsh;
    private readonly Func<IJobObject> _jobFactory;

    private readonly ConcurrentDictionary<string, RunningJob> _running = new();

    /// <summary>写取消文件后等待引擎在阶段边界退出的宽限秒数，超时则终止进程树。</summary>
    public int CancelGraceSeconds { get; set; } = 30;

    /// <summary>
    /// 强杀之后等进程真正退出的秒数。超过仍不退出就放弃等待（判 INTERRUPTED），
    /// 而不是让 while 循环永远空转——不可终止状态下 HasExited 可能永远为 false。
    /// </summary>
    public int KillSettleSeconds { get; set; } = 15;

    /// <summary>
    /// 进程退出后等两条输出管道读到末尾的秒数。超时就放弃等待并终止作业对象：
    /// pwsh 已退出、但它拉起的 ffmpeg 还握着继承来的句柄时，ReadLineAsync 不会返回，
    /// 无限等下去会把收尾一起挂住，而取消循环此时已经退出（V3.29.7 前）。
    /// </summary>
    public int PipeDrainSeconds { get; set; } = 5;

    /// <summary>
    /// 测试接缝：替换引擎脚本路径。自检用假引擎（只 sleep）验证取消与强杀路径，
    /// 不依赖真实媒体文件，也不受本机 ffmpeg 状态影响。生产路径不会设置它。
    /// </summary>
    internal Func<MediaKind, string>? ScriptResolver { get; set; }

    public EngineRunner(QueueStore store, string repoRoot, string logDir, string? pwshPath = null)
        : this(store, repoRoot, logDir, pwshPath, null)
    {
    }

    /// <summary>自检专用：注入作业对象工厂，用来复现"Assign 失败"的分支。</summary>
    internal EngineRunner(QueueStore store, string repoRoot, string logDir, string? pwshPath, Func<IJobObject>? jobFactory)
    {
        _store = store;
        _repoRoot = Path.GetFullPath(repoRoot);
        _logDir = Path.GetFullPath(logDir);
        _manifestDir = ManifestPaths.Resolve(null, _logDir);
        Directory.CreateDirectory(_logDir);
        _pwsh = ResolvePwsh(pwshPath);
        _jobFactory = jobFactory ?? (() => new JobObject());
    }

    public string PwshPath => _pwsh;
    public string RepoRoot => _repoRoot;
    public string LogDir => _logDir;

    /// <summary>集中清单主目录（V3.29.22）：源文件旁模式三个引擎都写这里，与日志目录无关。</summary>
    public string ManifestDirectory => _manifestDir;

    /// <summary>
    /// 队列包与引擎包的版本偏差（V3.29.55，§4.6）。启动时算一次，派发前看一眼：
    /// 主版本不同直接拒绝（这里的单一卡点保证 TUI / CLI / 无人值守都绕不过），次版本不同只写一行日志。
    /// </summary>
    public PackVersionCheck? PackVersion { get; set; }

    /// <summary>设定清单主目录。只在启动时按快照解析一次，改日志目录不会调它。</summary>
    public void SetManifestDirectory(string dir)
    {
        if (string.IsNullOrWhiteSpace(dir)) return;
        _manifestDir = Path.GetFullPath(dir);
    }

    /// <summary>
    /// V3.29.11：改日志目录（TUI 设置页）。只影响之后派发的 job——已经在跑的 job 的
    /// queue-&lt;jobId&gt;.log 与 jobs\&lt;jobId&gt; 目录已经打开/写定，中途搬家会留下半截文件。
    /// </summary>
    public void SetLogDirectory(string dir)
    {
        if (string.IsNullOrWhiteSpace(dir)) return;
        _logDir = dir;
    }

    private static string ResolvePwsh(string? explicitPath)
    {
        if (!string.IsNullOrWhiteSpace(explicitPath) && File.Exists(explicitPath)) return explicitPath;

        var pathEnv = Environment.GetEnvironmentVariable("PATH") ?? "";
        foreach (var dir in pathEnv.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
        {
            var candidate = Path.Combine(dir.Trim(), OperatingSystem.IsWindows() ? "pwsh.exe" : "pwsh");
            if (File.Exists(candidate)) return candidate;
        }

        throw new InvalidOperationException("找不到 pwsh（PowerShell 7）。引擎脚本要求 PowerShell 7。");
    }

    /// <summary>解析后的 pwsh 路径。预检要直接起一次 -Plan，必须与派发用同一个解释器。</summary>
    public string ScriptFor(MediaKind kind) => ScriptResolver?.Invoke(kind) ?? kind switch
    {
        MediaKind.Video => Path.Combine(_repoRoot, "Compress-Video.ps1"),
        MediaKind.Image => Path.Combine(_repoRoot, "Compress-Image.ps1"),
        MediaKind.Audio => Path.Combine(_repoRoot, "Compress-Audio.ps1"),
        _ => throw new InvalidOperationException("未知的媒体类型")
    };

    /// <summary>这一组段的媒体类型；老快照的段没有 Kind 时退回批次类型。</summary>
    internal static MediaKind KindOfGroup(Batch batch, RunGroup group)
    {
        if (group.Segments.Count == 0) return batch.MediaKind;
        return batch.KindOf(group.Segments[0]);
    }

    public List<string> BuildArguments(Batch batch, RunGroup group, string jobId, string progressPath, string resultPath, string cancelPath, string? logDir = null)
    {
        // V3.29.12：日志目录由调用方在派发时取一次传进来；TUI 中途改目录时，同一个 job 的引擎日志与
        // queue-<jobId>.log 不会各写各的。不传就用当前值（预检与测试沿用旧行为）。
        var jobLogDir = logDir ?? _logDir;
        var settings = batch.Settings;
        // 引擎按"这一组的类型"选（V3.26.0）：混合批次里组内段全是同一类型，
        // 图片段走 Compress-Image、音频段走 Compress-Audio，互不串味。
        var kind = KindOfGroup(batch, group);
        var args = new List<string>
        {
            "-NoProfile", "-NonInteractive", "-File", ScriptFor(kind)
        };

        var inputs = group.Segments.SelectMany(s => s.Inputs).ToList();
        var sourceMode = string.Equals(settings.OutputMode, "source", StringComparison.OrdinalIgnoreCase);
        // external 模式且已固定镜像根时，单个文件也走 -InputListPath：-InputPath 的镜像根是
        // "该文件的父目录"，于是 sub\b.mp4 单独跑会落 out\b.hevc.mp4、和别的文件同组却落
        // out\sub\b.hevc.mp4——同一批的产物路径又跟分组绑上了。统一走列表 + 显式根才真正解耦。
        var useInputList = inputs.Count > 1 || (!sourceMode && !string.IsNullOrWhiteSpace(settings.MirrorRoot));

        if (useInputList)
        {
            // 一次跑多个文件（视频/音频的 -ChunkSize>1，图片把一个 Segment 的全部文件），
            // 或 external 模式固定镜像根后的单文件。
            // 列表文件放在队列自己的 jobs 目录，不写源目录（源目录只读是硬规则）；
            // 引擎按行读取，绝对路径一行一个。
            var listPath = Path.Combine(_store.JobsDir, jobId + ".inputlist.txt");
            File.WriteAllText(listPath, string.Join(Environment.NewLine, inputs) + Environment.NewLine, new UTF8Encoding(false));
            args.Add("-InputListPath");
            args.Add(listPath);
        }
        else
        {
            if (inputs.Count != 1)
            {
                throw new InvalidOperationException($"{MediaKinds.KindLabel(kind)} 分组里没有输入文件。");
            }
            args.Add("-InputPath");
            args.Add(inputs[0]);
        }

        if (sourceMode)
        {
            args.Add("-OutputMode");
            args.Add("source");
        }
        else
        {
            if (OutputSettings.IsUnset(settings))
            {
                throw new InvalidOperationException("输出方式未设置：先选「输出到源目录」或「指定目录」再派发（TUI 按 F10）。");
            }
            if (string.IsNullOrWhiteSpace(settings.OutputRoot))
            {
                throw new InvalidOperationException("external 输出模式必须先设置输出根目录（OutputRoot）。");
            }
            args.Add("-OutputPath");
            args.Add(settings.OutputRoot);
            if (useInputList && !string.IsNullOrWhiteSpace(settings.MirrorRoot))
            {
                // 镜像根在建批时固定：分块怎么分都不会改变某个文件的产物路径。
                // 只在列表模式下传（引擎对 -InputPath + -MirrorRoot 会直接报错拒绝）。
                args.Add("-MirrorRoot");
                args.Add(settings.MirrorRoot);
            }
        }

        switch (kind)
        {
            case MediaKind.Video:
                args.Add("-Profile");
                args.Add(settings.VideoProfile);
                args.Add("-MinGainPercent");
                args.Add(settings.VideoMinGainPercent.ToString());
                // P-001：只有明确要兜底时才传，默认 off 时命令行逐字不变（对照旧日志不会多一个参数）。
                if (!string.IsNullOrWhiteSpace(settings.AudioFallback)
                    && !string.Equals(settings.AudioFallback, "off", StringComparison.OrdinalIgnoreCase))
                {
                    args.Add("-AudioFallback");
                    args.Add(settings.AudioFallback);
                }
                // V3.28.0：模式开始携带编码器与 AMF QP。auto 不传——引擎默认就是 auto，
                // 传与不传等价，但"不传"能让 V3.27.0 之前的批次命令行逐字不变（对照日志时省事）。
                if (!string.IsNullOrWhiteSpace(settings.VideoEncoder)
                    && !string.Equals(settings.VideoEncoder, "auto", StringComparison.OrdinalIgnoreCase))
                {
                    args.Add("-Encoder");
                    args.Add(settings.VideoEncoder);
                }
                // QP 成对才传：只给一个等于让引擎拿默认值配一个自定义值，产物与门槛都对不上。
                if (settings.VideoAmfQpI is int qpI && settings.VideoAmfQpP is int qpP)
                {
                    args.Add("-AmfQpI");
                    args.Add(qpI.ToString());
                    args.Add("-AmfQpP");
                    args.Add(qpP.ToString());
                }
                args.Add("-NoProgress");
                // V3.29.11：封面策略与低收益重试。只有偏离引擎默认（keep / 2 次）才传，
                // 与上面 Encoder / QP 同一口径：默认设置下命令行逐字不变。
                if (!string.IsNullOrWhiteSpace(settings.VideoCoverPolicy)
                    && !string.Equals(settings.VideoCoverPolicy, "keep", StringComparison.OrdinalIgnoreCase))
                {
                    args.Add("-CoverPolicy");
                    args.Add(settings.VideoCoverPolicy);
                }
                if (settings.VideoLowGainRetries != 2)
                {
                    args.Add("-LowGainRetries");
                    args.Add(settings.VideoLowGainRetries.ToString());
                }
                // 超时必须显式传：引擎默认 -VerifyTimeoutSeconds=0（不限时），队列不传就等于把
                // "验证阶段无期限等待"这条缺陷留在生产路径上。-1 让引擎按媒体时长推导上限。
                args.Add("-VerifyTimeoutSeconds");
                args.Add(settings.VerifyTimeoutSeconds.ToString());
                args.Add("-ProbeTimeoutSeconds");
                args.Add(settings.ProbeTimeoutSeconds.ToString());
                args.Add("-StallTimeoutSeconds");
                args.Add(settings.StallTimeoutSeconds.ToString());
                // 线程数同样要显式传：引擎默认 -1（半核），但 -1 是"自动"而不是"不传"，
                // 这里传过去才能保证宿主机换核数、机器不同都按同一口径。0 才表示交给 ffmpeg 默认。
                args.Add("-DecoderThreads");
                args.Add(settings.DecoderThreads.ToString());
                args.Add("-FilterThreads");
                args.Add(settings.FilterThreads.ToString());
                // V3.29.98：温度保护终于从队列透传下来。以前引擎有 -ThermalMaxC 但队列一个都不传，
                // 长批次在队列里跑就永远没有温控；只有手工调引擎或 Run-NightBatch 才享受得到。
                // 默认 0 = 关闭，命令行逐字不变（与 Encoder / QP / CoverPolicy 同一口径）。
                if (settings.ThermalMaxC > 0)
                {
                    args.Add("-ThermalMaxC");
                    args.Add(settings.ThermalMaxC.ToString());
                    if (settings.ThermalResumeC > 0)
                    {
                        args.Add("-ThermalResumeC");
                        args.Add(settings.ThermalResumeC.ToString());
                    }
                    if (settings.ThermalRequireSensor)
                    {
                        args.Add("-ThermalRequireSensor");
                    }
                    if (settings.ThermalWatchdog)
                    {
                        // 编码中挂起：引擎侧默认 30 秒采样 / 最长挂起 600 秒，队列不另设口径。
                        args.Add("-ThermalWatchdog");
                    }
                }
                // V3.29.100：利用率限载同样要能排队跑。两个开关各自独立派发——只观测不节流是
                // 正当用法（先量清楚这台机器），所以不能写成"开了 watchdog 才传 observe"。
                if (settings.GpuUtilObserve)
                {
                    args.Add("-GpuUtilObserve");
                }
                if (settings.GpuUtilWatchdog)
                {
                    args.Add("-GpuUtilWatchdog");
                }
                if ((settings.GpuUtilObserve || settings.GpuUtilWatchdog) && settings.GpuUtilMaxPercent > 0)
                {
                    args.Add("-GpuUtilMaxPercent");
                    args.Add(settings.GpuUtilMaxPercent.ToString());
                }
                if ((settings.GpuUtilObserve || settings.GpuUtilWatchdog) && settings.GpuUtilPollSeconds > 0)
                {
                    args.Add("-GpuUtilPollSeconds");
                    args.Add(settings.GpuUtilPollSeconds.ToString());
                }
                // V3.29.104：越线后对后续文件降档。降档要有占用数据才算得动，引擎那边"只开降档"
                // 会在启动时直接 throw（一个计数器都不读 = 开关静默失效）。无人值守的批次不该因为
                // 一个前置条件整票失败，所以这里就地补一个"只观测"——用户要的是降档，观测只是手段。
                if (settings.GpuUtilDownshift)
                {
                    if (!settings.GpuUtilObserve && !settings.GpuUtilWatchdog)
                    {
                        args.Add("-GpuUtilObserve");
                    }
                    args.Add("-GpuUtilDownshift");
                    if (settings.GpuUtilDownshiftAfterFiles > 0)
                    {
                        args.Add("-GpuUtilDownshiftAfterFiles");
                        args.Add(settings.GpuUtilDownshiftAfterFiles.ToString());
                    }
                    if (settings.GpuUtilDownshiftQpStep > 0)
                    {
                        args.Add("-GpuUtilDownshiftQpStep");
                        args.Add(settings.GpuUtilDownshiftQpStep.ToString());
                    }
                    if (settings.GpuUtilDownshiftCrfStep > 0)
                    {
                        args.Add("-GpuUtilDownshiftCrfStep");
                        args.Add(settings.GpuUtilDownshiftCrfStep.ToString());
                    }
                    if (settings.GpuUtilDownshiftMaxSteps > 0)
                    {
                        args.Add("-GpuUtilDownshiftMaxSteps");
                        args.Add(settings.GpuUtilDownshiftMaxSteps.ToString());
                    }
                }
                break;

            case MediaKind.Image:
                args.Add("-Profile");
                args.Add(settings.ImageProfile);
                args.Add("-TargetFormat");
                args.Add(settings.ImageTargetFormat);
                if (settings.ImageQuality > 0)
                {
                    args.Add("-Quality");
                    args.Add(settings.ImageQuality.ToString());
                }
                if (string.Equals(settings.ImageTargetFormat, "JPEG", StringComparison.OrdinalIgnoreCase))
                {
                    // 透明图转 JPEG 必须给底色，否则引擎启动即报错（docs/CLI-AND-TUI-USAGE.md §3.4）
                    args.Add("-AlphaBackground");
                    args.Add("255 255 255");
                }
                args.Add("-MaxWorkers");
                args.Add("1"); // 队列强制单 Worker
                if (!string.IsNullOrWhiteSpace(settings.VipsPath))
                {
                    args.Add("-VipsPath");
                    args.Add(settings.VipsPath);
                }
                break;

            case MediaKind.Audio:
                args.Add("-Preset");
                args.Add(settings.AudioPreset);
                args.Add("-AudioMinGainPercent");
                args.Add(settings.AudioMinGainPercent.ToString(System.Globalization.CultureInfo.InvariantCulture));
                args.Add("-VerifyTimeoutSeconds");
                args.Add(settings.VerifyTimeoutSeconds.ToString());
                args.Add("-ProbeTimeoutSeconds");
                args.Add(settings.ProbeTimeoutSeconds.ToString());
                args.Add("-EncodeTimeoutSeconds");
                args.Add(settings.EncodeTimeoutSeconds.ToString());
                break;
        }

        // 冲突策略（V3.28.3）：只有显式 overwrite 才传。默认 skip 不传，引擎按三态保护
        // 复用或报 SKIPPED_*_EXISTING，与 V3.28.2 及更早的批次数字节不变。
        if (string.Equals(settings.ConflictPolicy, "overwrite", StringComparison.OrdinalIgnoreCase))
        {
            args.Add("-Overwrite");
        }

        // V3.29.20：显式覆盖"没有来源清单的同名产物"。源目录模式下三个引擎语义一致
        // （视频/音频/图片都只在 -ReplaceUntracked 时放行无清单同名文件），所以不再按媒体类型限制；
        // 开关默认关闭时命令行逐字不变。
        if (batch.Settings.VideoReplaceUntracked
            && string.Equals(batch.Settings.OutputMode, "source", StringComparison.OrdinalIgnoreCase))
        {
            args.Add("-ReplaceUntracked");
        }

        args.Add("-ExitWithCode");
        args.Add("-QueueJobId");
        args.Add(jobId);
        args.Add("-QueueProgressPath");
        args.Add(progressPath);
        args.Add("-QueueResultPath");
        args.Add(resultPath);
        args.Add("-CancelFilePath");
        args.Add(cancelPath);

        // 引擎自己的日志/CSV/summary 由队列指定落点（V3.25.15）：一个 job 一个子目录，与
        // queue-<jobId>.log 相邻。不指定的话引擎会按 runId 往 %LOCALAPPDATA% 默认日志根加目录，
        // 排队跑一夜就是几十个互不关联的 runId，排障时对不上号。
        args.Add("-LogDirectory");
        args.Add(Path.Combine(jobLogDir, "jobs", jobId));

        // V3.29.22：清单主目录与日志目录解耦。这里给的是启动时解析、写进快照的那一个：
        // 换日志目录（F10）只换日志，不再把清单一起搬走——搬走会让下一次续跑按无主处理。
        if (string.Equals(batch.Settings.OutputMode, "source", StringComparison.OrdinalIgnoreCase))
        {
            args.Add("-ManifestDirectory");
            args.Add(_manifestDir);
        }

        return args;
    }

    private sealed class RunningJob
    {
        public required Process Process { get; init; }
        public required IJobObject Job { get; init; }
        public required string CancelPath { get; init; }
        public required string LogPath { get; init; }

        /// <summary>AssignProcessToJobObject 是否成功。取消回退必须靠它选路，不能靠 Terminate 的返回值。</summary>
        public bool JobAssigned { get; set; }

        private long _cancelRequestedTicks;
        private int _killAttempted;

        /// <summary>
        /// 取消请求时间。UI 线程（RequestCancel）、引擎线程（宽限计时）、关闭流程会并发读写，
        /// 而 <c>Nullable&lt;DateTime&gt;</c> 是 16 字节结构，无同步读写可能读到撕裂值、让宽限计时错乱。
        /// V3.29.25 起改 ticks + Interlocked 读取；V3.29.26 起去掉 setter——唯一写法是
        /// <see cref="MarkCancelRequested"/>，"后写覆盖先写"会把宽限起点往后推。
        /// </summary>
        public DateTime? CancelRequestedUtc
        {
            get
            {
                var ticks = Interlocked.Read(ref _cancelRequestedTicks);
                return ticks == 0 ? null : new DateTime(ticks, DateTimeKind.Utc);
            }
        }

        /// <summary>只在还没记过时写入（等价 <c>??=</c>）：并发下保留最早一次取消时间。</summary>
        public bool MarkCancelRequested(DateTime utc) =>
            Interlocked.CompareExchange(ref _cancelRequestedTicks, utc.Ticks, 0) == 0;

        /// <summary>强杀是否已经发起过（日志/结果里读快照用）。</summary>
        public bool KillAttempted => Volatile.Read(ref _killAttempted) != 0;

        /// <summary>
        /// 抢占"这次强杀由我发起"。UI 手动强杀与 worker 宽限超时会同时进来，只有第一个返回 true；
        /// 以前是 <c>if (KillAttempted) return; KillAttempted = true;</c>，两个线程都能通过检查，
        /// 于是重复 TerminateJobObject / Kill 同一棵树（V3.29.25）。
        /// </summary>
        public bool TryMarkKillAttempted() => Interlocked.CompareExchange(ref _killAttempted, 1, 0) == 0;

        /// <summary>强杀走通的路（job / tree / job+tree / none）。</summary>
        public string? KillPath { get; set; }

        /// <summary>强杀后仍然收不回来，队列已放弃等待。</summary>
        public bool Abandoned { get; set; }
    }

    /// <summary>该组是否已注册到调度器（自检与 UI 用来区分"还没起来"和"已经在跑"）。</summary>
    public bool HasRunning(string groupId) => !string.IsNullOrWhiteSpace(groupId) && _running.ContainsKey(groupId);

    public bool RequestCancel(RunGroup group)
    {
        if (!_running.TryGetValue(group.Id, out var job)) return false;
        job.MarkCancelRequested(DateTime.UtcNow);
        try
        {
            // 引擎在文件边界检查取消文件，退出码 90
            File.WriteAllText(job.CancelPath, "cancel");
            return true;
        }
        catch
        {
            return false;
        }
    }

    /// <summary>
    /// 立即终止当前任务（用户显式要求，不等文件边界）。
    /// 返回 true 只代表"终止动作至少有一条路走通了"，进程是否真的退出以 outcome.Killed/Abandoned 为准。
    /// </summary>
    public bool KillTree(RunGroup group)
    {
        if (!_running.TryGetValue(group.Id, out var job)) return false;
        ForceKill(job, "manual");
        return job.KillPath is not null and not "none";
    }

    /// <summary>
    /// 一次性强制终止。作业已绑定时优先 TerminateJobObject；未绑定或 API 失败时回退进程树强杀。
    ///
    /// 这里不用 TerminateJobObject 的返回值当判据：作业里一个进程都没有时它同样返回 TRUE，
    /// 绑定失败又去叫它，只会得到一句"成功"却什么都没杀。绑定状态才是唯一可靠的依据。
    /// </summary>
    private static void ForceKill(RunningJob job, string reason)
    {
        if (!job.TryMarkKillAttempted()) return;

        var killedByJob = false;
        if (job.JobAssigned)
        {
            var ok = job.Job.Terminate(1);
            killedByJob = ok;
            LogLine(job.LogPath, ok
                ? $"[queue] 终止作业对象（{reason}）"
                : $"[queue] 警告：TerminateJobObject 失败（{reason}），回退进程树强杀。");
        }
        else
        {
            LogLine(job.LogPath, $"[queue] 作业对象未绑定（{reason}），直接进程树强杀。");
        }

        if (killedByJob)
        {
            job.KillPath = "job";
            return;
        }

        try
        {
            job.Process.Kill(entireProcessTree: true);
            job.KillPath = job.JobAssigned ? "job+tree" : "tree";
        }
        catch (Exception ex)
        {
            // 进程已经退出时会抛，这不算失败
            job.KillPath = job.Process.HasExited ? "job" : "none";
            if (job.KillPath == "none")
            {
                LogLine(job.LogPath, $"[queue] 强杀失败（{reason}）：{ex.GetType().Name}: {ex.Message}");
            }
        }
    }

    /// <summary>
    /// 管道排空超时后的收尾：只终止作业对象，让仍握着管道的残留子进程一起结束。
    /// 刻意不设置 <see cref="RunningJob.KillAttempted"/>：作业可能已经成功写出 result.json，
    /// 记成"已强杀"会被上层当作取消，把一个成功的文件算成 cancelled。
    /// </summary>
    private static void TerminateJobOnly(RunningJob job, string reason)
    {
        if (job.JobAssigned)
        {
            var ok = job.Job.Terminate(1);
            LogLine(job.LogPath, ok
                ? $"[queue] 终止作业对象（{reason}）：残留子进程仍在持有输出管道。"
                : $"[queue] 警告：TerminateJobObject 失败（{reason}），残留子进程留给作业对象关闭时清理。");
            return;
        }
        try { job.Process.Kill(entireProcessTree: true); }
        catch { /* 进程已退出，子进程只能等作业对象关闭 */ }
        LogLine(job.LogPath, $"[queue] 作业对象未绑定（{reason}），残留子进程可能继续占用管道。");
    }

    /// <summary>
    /// 有上限地等一组排空任务。返回 false 表示超时（管道仍被别的进程持有），由调用方决定怎么收尾。
    /// 抽成 internal static 便于自检用一个永不完成的任务验证上限，而不必真去占管道。
    /// </summary>
    internal static async Task<bool> DrainWithinAsync(IEnumerable<Task> drains, TimeSpan limit)
    {
        var all = Task.WhenAll(drains);
        var finished = await Task.WhenAny(all, Task.Delay(limit)).ConfigureAwait(false);
        if (!ReferenceEquals(finished, all))
        {
            // 超时后不会再有人 await 它：把异常观察掉，避免"未观察的任务异常"。
            _ = all.ContinueWith(t => { _ = t.Exception; }, TaskScheduler.Default);
            return false;
        }
        await all.ConfigureAwait(false);
        return true;
    }

    public async Task<EngineOutcome> RunAsync(Batch batch, RunGroup group, Action<Segment> onProgress, CancellationToken ct)
    {
        var jobId = string.IsNullOrWhiteSpace(group.JobId) ? Guid.NewGuid().ToString("N") : group.JobId;
        var jobsDir = _store.JobsDir;
        var progressPath = string.IsNullOrWhiteSpace(group.ProgressPath) ? Path.Combine(jobsDir, jobId + ".progress.jsonl") : group.ProgressPath;
        var resultPath = string.IsNullOrWhiteSpace(group.ResultPath) ? Path.Combine(jobsDir, jobId + ".result.json") : group.ResultPath;
        var cancelPath = string.IsNullOrWhiteSpace(group.CancelPath) ? Path.Combine(jobsDir, jobId + ".cancel") : group.CancelPath;
        var jobLogDir = _logDir;   // 取一次：这个 job 的全部日志都落在派发那一刻的目录里
        var logPath = Path.Combine(jobLogDir, $"queue-{jobId}.log");

        group.JobId = jobId;
        group.ProgressPath = progressPath;
        group.ResultPath = resultPath;
        group.CancelPath = cancelPath;

        var args = BuildArguments(batch, group, jobId, progressPath, resultPath, cancelPath, jobLogDir);

        // V3.29.22：清单主目录不可写时整批不派发，并把原因写进队列日志与 ErrorTail。
        // 不静默降级到日志目录——那份清单下次可能就找不到了，等于悄悄丢掉续跑。
        if (string.Equals(batch.Settings.OutputMode, "source", StringComparison.OrdinalIgnoreCase))
        {
            try
            {
                Directory.CreateDirectory(_manifestDir);
            }
            catch (Exception ex)
            {
                LogLine(logPath, $"[queue] 清单主目录不可写：{_manifestDir}（{ex.GetType().Name}: {ex.Message}）");
                return new EngineOutcome
                {
                    ExitCode = -1,
                    Status = "failed",
                    ResultMissing = true,
                    LogPath = logPath,
                    ErrorTail = $"清单主目录不可写：{_manifestDir}。换一个可写的日志/清单目录后重试。"
                };
            }
        }

        // V3.29.55（§4.6）：包版本偏差。主版本不同不派发——引擎的队列参数/结果字段可能已经改过，
        // 硬跑只会得到一堆"看不懂的失败"，比直接拒绝更难查。次版本不同照跑，但日志里留一句。
        if (PackVersion is { Level: PackVersionLevel.Block } blocked)
        {
            LogLine(logPath, $"[queue] 拒绝派发：{blocked.Message}");
            return new EngineOutcome
            {
                ExitCode = -1,
                Status = "failed",
                ResultMissing = true,
                LogPath = logPath,
                ErrorTail = blocked.Message,
                DispatchRefused = blocked.Message
            };
        }
        if (PackVersion is { Level: PackVersionLevel.Warn } warned)
        {
            LogLine(logPath, $"[queue] 版本提示：{warned.Message}");
        }

        var psi = new ProcessStartInfo
        {
            FileName = _pwsh,
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            CreateNoWindow = true,
            WorkingDirectory = _repoRoot,
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8
        };
        foreach (var arg in args) psi.ArgumentList.Add(arg);

        var process = new Process { StartInfo = psi };
        // V3.29.25：作业对象工厂也必须在 try 里。以前先 new Process 再调工厂，工厂抛异常时
        // Process 句柄和作业对象都没人释放（外层只兜 process.Start() 的异常）。
        IJobObject jobObject;
        try
        {
            jobObject = _jobFactory();
        }
        catch (Exception ex)
        {
            process.Dispose();
            LogLine(logPath, $"[queue] 无法创建作业对象：{ex.GetType().Name}: {ex.Message}");
            return new EngineOutcome
            {
                ExitCode = -1,
                Status = "failed",
                ResultMissing = true,
                LogPath = logPath,
                ErrorTail = $"无法创建作业对象：{ex.Message}"
            };
        }

        var job = new RunningJob { Process = process, Job = jobObject, CancelPath = cancelPath, LogPath = logPath };

        long progressOffset = 0;
        var remainder = new List<byte>();
        int exitCode;
        ResultDto? result;
        // V3.29.54：契约头的判定结果留到 try 外，收尾时据此决定段状态（见 EngineContract）。
        EngineContract.Verdict? contract = null;
        // 这一组的类型：契约里的 engine 字段要跟它对上（混合批次里组内同类型）。
        var kind = KindOfGroup(batch, group);

        // 进度行里的 source 匹配不到组内任何段：记进事件日志和作业日志，别让它静默消失。
        void OnProtocolError(string stage, string source)
        {
            LogLine(logPath, $"[queue] 进度协议错误：stage={stage} 的 source 不在本组内，已丢弃该行（source={source}）。");
            try { _store.AppendEvent("progress-source-unmatched", new { jobId, stage, source }); }
            catch { /* 事件写失败不影响收尾 */ }
        }

        // V3.29.123（P0-03）：从启动进程起就进入统一的 try/finally 所有权边界。
        // 以前 process.Start() 之后到主循环 try 之前（登记 _running、Assign、写日志、起排空任务）
        // 不在任何 finally 里：Assign 一旦抛异常，刚启动的进程、作业对象和 Process 句柄都没人回收。
        try
        {
            bool started;
            try
            {
                started = process.Start();
            }
            catch (Exception ex)
            {
                // Start() 抛异常（pwsh 被删/路径不可执行/句柄不足）时，作业对象与 Process 都还没人管：
                // 只处理"返回 false"会把这两份句柄漏在这里（V3.29.7 前）；现在 finally 也会兜底。
                LogLine(logPath, $"[queue] 无法启动引擎进程：{ex.GetType().Name}: {ex.Message}");
                return new EngineOutcome
                {
                    ExitCode = -1,
                    Status = "failed",
                    ResultMissing = true,
                    LogPath = logPath,
                    ErrorTail = $"无法启动引擎进程：{ex.Message}"
                };
            }

            if (!started)
            {
                return new EngineOutcome { ExitCode = -1, Status = "failed", ResultMissing = true, LogPath = logPath };
            }

            _running[group.Id] = job;

            // 取消可能在进程启动前就已写入取消文件（QueueService 直接写文件）：
            // 这里补记取消时间，宽限超时后仍能终止进程树。
            if (File.Exists(cancelPath)) job.MarkCancelRequested(DateTime.UtcNow);

            // 绑定结果要留下来：取消回退靠它选路。之前只写一行警告，等于把事实丢了。
            // V3.29.123：Assign 本身也可能抛（假作业对象/系统异常）。异常按"绑定失败"收敛成失败结果，
            // 由 finally 回收进程树——不能让它绕过所有权边界留下活进程。
            try
            {
                job.JobAssigned = jobObject.Assign(process.Handle);
                if (!job.JobAssigned)
                {
                    // 嵌套作业不可用时降级：仍可取消，但强杀只能杀直接子进程
                    LogLine(logPath, "[queue] 警告：AssignProcessToJobObject 失败，进程树保护降级（取消回退将用 process.Kill）。");
                }
            }
            catch (Exception ex)
            {
                job.JobAssigned = false;
                LogLine(logPath, $"[queue] 作业对象绑定异常：{ex.GetType().Name}: {ex.Message}，按绑定失败处理并回收进程。");
                return new EngineOutcome
                {
                    ExitCode = -1,
                    Status = "failed",
                    ResultMissing = true,
                    LogPath = logPath,
                    ErrorTail = $"作业对象绑定异常：{ex.Message}"
                };
            }

            LogLine(logPath, $"[queue] 启动 {batch.KindOf(group.Segments[0])} job={jobId}");
            LogLine(logPath, "[queue] 参数：" + string.Join(" ", args.Select(QuoteForLog)));

            var outTask = DrainAsync(process.StandardOutput, logPath);
            var errTask = DrainAsync(process.StandardError, logPath);

            while (true)
            {
                // ct 取消：只有第一次记到取消时间时才写取消文件（MarkCancelRequested 返回 false
                // 说明 UI 那边已经记过、文件也写了，不重复写）。
                if (ct.IsCancellationRequested && job.MarkCancelRequested(DateTime.UtcNow))
                {
                    try { File.WriteAllText(cancelPath, "cancel"); } catch { /* 忽略 */ }
                }

                progressOffset = ReadProgress(progressPath, progressOffset, remainder, group, onProgress, OnProtocolError);

                if (job.CancelRequestedUtc is not null)
                {
                    var cancelledFor = DateTime.UtcNow - job.CancelRequestedUtc.Value;
                    if (!job.KillAttempted && cancelledFor > TimeSpan.FromSeconds(CancelGraceSeconds))
                    {
                        LogLine(logPath, $"[queue] 取消宽限 {CancelGraceSeconds}s 超时，终止进程树。");
                        ForceKill(job, "grace-timeout");
                    }

                    // 强杀之后还没有退出：给一个收敛窗口，再收不回来就放弃等待。
                    // 没有这条上限时，进程处于不可终止状态会让 while 永远空转，finally 永不执行，
                    // 也就永远走不到 process.Kill / Dispose 那两道兜底。
                    if (job.KillAttempted && cancelledFor > TimeSpan.FromSeconds(CancelGraceSeconds + KillSettleSeconds))
                    {
                        job.Abandoned = true;
                        LogLine(logPath,
                            $"[queue] 强杀后 {KillSettleSeconds}s 进程仍未退出（pid={SafePid(process)}），放弃等待并交给 finally 兜底。");
                        break;
                    }
                }

                if (process.HasExited) break;
                // 取消后 ct 已废弃，Task.Delay(200, ct) 会立刻抛异常，循环退化成"读进度文件 +
                // 查进程"的满负荷空转（最长 CancelGraceSeconds 秒）。给退避用一个永远不取消的 token。
                try
                {
                    var waitToken = ct.IsCancellationRequested ? CancellationToken.None : ct;
                    await Task.Delay(200, waitToken).ConfigureAwait(false);
                }
                catch (OperationCanceledException) { /* 下一轮写取消文件 */ }
            }

            if (!job.Abandoned)
            {
                // 放弃等待时不能等这两条：管道还开着，ReadLineAsync 不会返回，等于把死等挪到收尾。
                // 也不能无限等：pwsh 退出而 ffmpeg 仍持有句柄时，这里会一直等到 ffmpeg 结束（V3.29.7 前）。
                var drained = await DrainWithinAsync(new Task[] { outTask, errTask },
                    TimeSpan.FromSeconds(PipeDrainSeconds)).ConfigureAwait(false);
                if (!drained)
                {
                    LogLine(logPath,
                        $"[queue] 进程已退出，但输出管道 {PipeDrainSeconds}s 内未读到末尾（子进程仍持有句柄），放弃等待并终止作业对象。");
                    try { _store.AppendEvent("pipe-drain-abandoned", new { jobId, seconds = PipeDrainSeconds }); }
                    catch { /* 事件写失败不影响收尾 */ }
                    TerminateJobOnly(job, "pipe-drain-timeout");
                }
            }

            // 收尾再读一次进度，拿到最终 publish 阶段
            ReadProgress(progressPath, progressOffset, remainder, group, onProgress, OnProtocolError);

            // 必须在 Dispose 之前取：Dispose 之后 ExitCode 读不到
            exitCode = SafeExitCode(process);
            result = ReadResult(resultPath);

            // V3.29.54（§4.6）：契约头判定。缺版本按 v0 兼容（旧引擎不能因为队列升级就整批判失败），
            // 主版本过高或 engine 与组类型对不上则这一段的结果不入账——宁可判失败，也不能把
            // 一份自己认不得的结果当成 SUCCESS 写进批次。
            if (result is not null)
            {
                contract = EngineContract.Inspect(result.SchemaVersion, result.Engine, kind);
                if (contract.Legacy)
                {
                    LogLine(logPath, $"[queue] 引擎结果没有 schemaVersion（按 v0 契约兼容）：{contract.Reason ?? "旧引擎"}");
                    try { _store.AppendEvent("contract-legacy", new { jobId, engine = result.Engine, kind = kind.ToString() }); }
                    catch { /* 事件写失败不影响收尾 */ }
                }
                else if (!contract.Ok)
                {
                    LogLine(logPath, $"[queue] 契约不兼容，这一段结果不入账：{contract.Reason}");
                    try { _store.AppendEvent("engine-contract-rejected", new { jobId, schemaVersion = result.SchemaVersion, engine = result.Engine, kind = kind.ToString(), reason = contract.Reason }); }
                    catch { /* 事件写失败不影响收尾 */ }
                }
            }
        }
        finally
        {
            _running.TryRemove(group.Id, out _);
            try { if (!process.HasExited) process.Kill(entireProcessTree: true); } catch { /* 忽略 */ }
            // 强杀是异步生效的：给一小段收敛时间再判定"收不回来"，否则刚 Kill 完就查 HasExited
            // 会把"马上就退出了"误报成残留进程。
            var exitedBeforeDispose = SafeWaitForExit(process, 5000);
            if (!exitedBeforeDispose)
            {
                // 进程连进程树强杀都不认，Dispose 也救不回来。这条必须留痕，否则"文件一直没结束"查不到原因。
                LogLine(logPath, $"[queue] 严重：进程在 finally 中仍未退出（pid={SafePid(process)}），可能有残留子进程。");
                job.Abandoned = true;
            }
            jobObject.Dispose();   // KILL_ON_JOB_CLOSE：残留 ffmpeg 一并终止

            // 引擎被强杀时它的 finally 不会执行，.partial 会留在磁盘上。
            // 只删引擎登记过的路径（<jobId>.temps.txt），不按 *.partial.* 通配扫描：
            // 用户自己的 xxx.partial.mp4 是合法源文件，通配清理会误删。
            if (job.KillAttempted) await CleanupRegisteredTempsAsync(jobId, resultPath, logPath).ConfigureAwait(false);

            process.Dispose();
        }

        LogLine(logPath, $"[queue] 结束 exit={exitCode} status={result?.Status ?? "(无 result)"} files={result?.Files.Count ?? 0} kill={job.KillPath ?? "-"} abandoned={(job.Abandoned ? "yes" : "no")}");

        var contractRejected = contract is { Ok: false };
        return new EngineOutcome
        {
            ExitCode = exitCode,
            // 契约不兼容时批次级状态也要改：上层先看 Status，段级判定只是补细节。
            Status = contractRejected ? "failed" : result?.Status,
            Output = result?.Output,
            SkipReason = result?.SkipReason,
            ManifestPath = result?.ManifestPath,
            ValidationLevel = result?.ValidationLevel,
            RunId = result?.RunId,
            ResultMissing = result is null,
            Killed = job.KillAttempted,
            KillPath = job.KillPath,
            Abandoned = job.Abandoned,
            LogPath = logPath,
            ErrorTail = contractRejected ? contract!.Reason : result is null ? ReadErrorTail(logPath) : null,
            Files = result is null ? Array.Empty<EngineFileResult>() : result.Files,
            ContractError = contractRejected ? contract!.Reason : null,
            ContractLegacy = contract is { Legacy: true },
            ContractSchemaVersion = result?.SchemaVersion
        };
    }

    /// <summary>
    /// 引擎没写 result.json 时，日志尾部通常已经有真实原因（权限、参数、脚本异常）。
    /// 取最后一条不是 [queue] 自己的行，去掉 ANSI，截断到 300 字符。
    /// </summary>
    public static string? ReadErrorTail(string? logPath)
    {
        try
        {
            if (string.IsNullOrWhiteSpace(logPath) || !File.Exists(logPath)) return null;
            var lines = File.ReadLines(logPath).TakeLast(40).ToArray();
            for (var i = lines.Length - 1; i >= 0; i--)
            {
                var text = StripAnsi(lines[i]).Trim();
                if (text.Length == 0) continue;
                if (text.StartsWith("[queue]", StringComparison.Ordinal)) continue;
                return text.Length <= 300 ? text : text.Substring(0, 300) + "…";
            }
            return null;
        }
        catch
        {
            return null;
        }
    }

    private static string StripAnsi(string text)
    {
        if (text.IndexOf('\u001b') < 0) return text;
        return System.Text.RegularExpressions.Regex.Replace(text, "\u001b\\[[0-9;]*m", "");
    }

    private static int SafeExitCode(Process process)
    {
        try { return process.ExitCode; }
        catch { return -1; }
    }

    /// <summary>
    /// 强杀之后清理引擎登记过的临时产物。清单由引擎自己写在 result.json 同目录的 &lt;jobId&gt;.temps.txt，
    /// 一行一个绝对路径。只删文件名里带 ".partial" 的路径——清单万一被写坏也不会波及真实产物。
    /// </summary>
    internal static async Task CleanupRegisteredTempsAsync(string jobId, string resultPath, string logPath)
    {
        try
        {
            var dir = Path.GetDirectoryName(Path.GetFullPath(resultPath));
            if (string.IsNullOrWhiteSpace(dir)) return;
            var registry = Path.Combine(dir, jobId + ".temps.txt");
            if (!File.Exists(registry)) return;

            var deleted = 0;
            var skipped = 0;
            foreach (var raw in File.ReadAllLines(registry))
            {
                var path = raw.Trim();
                if (path.Length == 0) continue;
                if (Path.GetFileName(path).IndexOf(".partial", StringComparison.OrdinalIgnoreCase) < 0)
                {
                    skipped++;
                    continue;
                }
                try
                {
                    if (!File.Exists(path)) continue;
                    File.Delete(path);
                    // Windows 语义：还有别的句柄（刚被杀掉的 ffmpeg、杀软扫描、索引器）时，
                    // Delete 会返回成功但文件进入"删除挂起"，要等最后一个句柄关闭才真消失。
                    // 这里短暂等一下再判，删不掉就如实算"未删"，不把没做到的事记成做到。
                    // V3.29.25：改 await Task.Delay——以前 Thread.Sleep(20)×100 同步阻塞最多 2 秒，
                    // 而这个方法跑在派发线程的 finally 里，会把整条队列的下一批一起拖住。
                    for (var i = 0; i < 100 && File.Exists(path); i++)
                    {
                        await Task.Delay(20).ConfigureAwait(false);
                    }
                    if (File.Exists(path))
                    {
                        skipped++;
                        LogLine(logPath, $"[queue] 临时产物已请求删除但仍在（句柄未释放）：{path}");
                        continue;
                    }
                    deleted++;
                }
                catch (Exception ex)
                {
                    LogLine(logPath, $"[queue] 临时产物清理失败：{path} — {ex.GetType().Name}: {ex.Message}");
                }
            }

            LogLine(logPath, $"[queue] 强杀后清理登记临时产物：删除 {deleted} 个，跳过 {skipped} 个非 partial 路径。");
        }
        catch (Exception ex)
        {
            LogLine(logPath, $"[queue] 读取临时产物清单失败：{ex.Message}");
        }
    }

    private static bool SafeWaitForExit(Process process, int milliseconds)
    {
        try { return process.WaitForExit(milliseconds); }
        catch { return true; }   // 句柄已经没了：当作已退出，别把它当成残留
    }

    private static string SafePid(Process process)
    {
        try { return process.Id.ToString(); }
        catch { return "?"; }
    }

    /// <summary>
    /// 只给日志看的近似引号（V3.29.39 从 Quote 改名）：含空格就加一对双引号，不含原样返回。
    /// 它不是真正的命令行转义——参数里带引号、或末尾是反斜杠时，渲染出来的串与真实 argv 不等价
    /// （真转义由 <see cref="System.Diagnostics.ProcessStartInfo.ArgumentList"/> 负责）。名字里带
    /// ForLog 就是为了别让人拿它去拼命令行，那等于把 V3.29.31 在 PowerShell 侧修掉的引号 bug 原样搬回 C#。
    /// </summary>
    private static string QuoteForLog(string arg) => arg.Contains(' ') ? "\"" + arg + "\"" : arg;

    private static async Task DrainAsync(StreamReader reader, string logPath)
    {
        try
        {
            string? line;
            while ((line = await reader.ReadLineAsync().ConfigureAwait(false)) is not null)
            {
                LogLine(logPath, line);
            }
        }
        catch
        {
            // 日志写失败不影响任务结果
        }
    }

    // V3.29.24：stdout / stderr 两条 DrainAsync 在同一进程里并发往同一个 queue-<jobId>.log 落行。
    // File.AppendAllText 打开的是独占写句柄（FileShare.Read），两个写者撞上就是 IOException，
    // 而外层的 catch 会把它吞掉 —— 引擎日志静默丢行，事后排障只能看到半截。改为进程内串行化，
    // 并放开 FileShare.ReadWrite，让日志查看器不再挡住写入；失败改为计数留痕，不再完全无声。
    private static readonly object LogGate = new();
    private static int _logWriteFailures;

    /// <summary>本进程内写引擎日志失败的次数（上层可据此提示"日志可能不完整"）。</summary>
    internal static int LogWriteFailures => Volatile.Read(ref _logWriteFailures);

    private static void LogLine(string logPath, string line)
    {
        var bytes = new UTF8Encoding(false).GetBytes(line + Environment.NewLine);
        try
        {
            lock (LogGate)
            {
                using var stream = new FileStream(logPath, FileMode.Append, FileAccess.Write,
                    FileShare.ReadWrite, 4096, FileOptions.None);
                stream.Write(bytes, 0, bytes.Length);
            }
        }
        catch (Exception ex)
        {
            // 日志写失败不影响任务结果，但必须留下可查的痕迹。
            Interlocked.Increment(ref _logWriteFailures);
            System.Diagnostics.Debug.WriteLine($"queue-log-write-failed {logPath}: {ex.Message}");
        }
    }

    internal sealed class ResultDto
    {
        public int? SchemaVersion { get; init; }
        public string? Engine { get; init; }
        public string? Status { get; init; }
        public string? Output { get; init; }
        public string? SkipReason { get; init; }
        public string? ManifestPath { get; init; }
        public string? ValidationLevel { get; init; }
        public string? RunId { get; init; }
        public List<EngineFileResult> Files { get; init; } = new();
    }

    internal static ResultDto? ReadResult(string path)
    {
        for (var attempt = 0; attempt < 5; attempt++)
        {
            try
            {
                if (!File.Exists(path)) return null;
                var json = File.ReadAllText(path, Encoding.UTF8);
                if (string.IsNullOrWhiteSpace(json)) { Thread.Sleep(100); continue; }
                using var doc = JsonDocument.Parse(json);
                var root = doc.RootElement;
                string? Get(string name) => root.TryGetProperty(name, out var v) && v.ValueKind != JsonValueKind.Null
                    ? v.GetString()
                    : null;

                var files = new List<EngineFileResult>();
                if (root.TryGetProperty("files", out var filesElement) && filesElement.ValueKind == JsonValueKind.Array)
                {
                    foreach (var item in filesElement.EnumerateArray())
                    {
                        if (item.ValueKind != JsonValueKind.Object) continue;
                        string? Item(string name) => item.TryGetProperty(name, out var v) && v.ValueKind != JsonValueKind.Null
                            ? v.GetString()
                            : null;
                        long? ItemLong(string name) => item.TryGetProperty(name, out var v)
                                                       && v.ValueKind == JsonValueKind.Number
                                                       && v.TryGetInt64(out var n) ? n : null;
                        double? ItemDouble(string name) => item.TryGetProperty(name, out var v)
                                                           && v.ValueKind == JsonValueKind.Number
                                                           && v.TryGetDouble(out var d) ? d : null;
                        files.Add(new EngineFileResult
                        {
                            Path = Item("path") ?? "",
                            Status = Item("status") ?? "",
                            Output = Item("output"),
                            SkipReason = Item("skipReason"),
                            ValidationLevel = Item("validationLevel"),
                            PlannedEncoder = Item("plannedEncoder"),
                            SourceBytes = ItemLong("sourceBytes"),
                            DurationSeconds = ItemDouble("durationSeconds"),
                            PixelFormat = Item("pixelFormat"),
                            ResolutionClass = Item("resolutionClass")
                        });
                    }
                }

                return new ResultDto
                {
                    // V3.29.54（§4.6）：契约头只在 result 顶层。数值走 Number 判断，
                    // 字符串 "1" 或 null 都按"没写"处理——宁可按 v0 兼容，也不猜。
                    SchemaVersion = root.TryGetProperty("schemaVersion", out var svEl)
                                    && svEl.ValueKind == JsonValueKind.Number
                                    && svEl.TryGetInt32(out var sv) ? sv : null,
                    Engine = Get("engine"),
                    Status = Get("status"),
                    Output = Get("output"),
                    SkipReason = Get("skipReason"),
                    ManifestPath = Get("manifestPath"),
                    ValidationLevel = Get("validationLevel"),
                    RunId = Get("runId"),
                    Files = files
                };
            }
            catch
            {
                Thread.Sleep(100);
            }
        }
        return null;
    }

    /// <summary>
    /// 增量读取 progress JSONL，只取最后一行渲染；percent 由引擎保证单调不减。
    /// 分组内各段默认共享进度；带 <c>source</c> 的行只落到对应文件那一段（V3.26.1）。
    /// 读取按字节缓冲、按换行切行后再解码：一次读到的块可能正好切断多字节字符，
    /// 先解码再切行会把那一行解坏并静默丢弃。
    /// </summary>
    internal static long ReadProgress(string path, long offset, List<byte> remainder, RunGroup group, Action<Segment> onProgress)
        => ReadProgress(path, offset, remainder, group, onProgress, null);

    internal static long ReadProgress(string path, long offset, List<byte> remainder, RunGroup group, Action<Segment> onProgress, Action<string, string>? onProtocolError)
    {
        if (!File.Exists(path)) return offset;

        try
        {
            using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            // progress 被截断/轮转（长度反而变短）时从头重读；否则 offset 会永远卡在旧长度之后，
            // 后续所有进度都读不到。残留的半行也要丢掉，避免和新文件拼成坏行。
            if (stream.Length < offset)
            {
                offset = 0;
                remainder.Clear();
            }
            if (stream.Length == offset) return offset;
            stream.Seek(offset, SeekOrigin.Begin);

            var buffer = new byte[stream.Length - offset];
            var read = stream.Read(buffer, 0, buffer.Length);
            if (read <= 0) return offset;

            for (var i = 0; i < read; i++) remainder.Add(buffer[i]);
            var lastNewline = remainder.LastIndexOf((byte)'\n');
            if (lastNewline < 0) return offset + read;

            var complete = Encoding.UTF8.GetString(remainder.GetRange(0, lastNewline).ToArray());
            remainder.RemoveRange(0, lastNewline + 1);

            foreach (var line in complete.Split('\n', StringSplitOptions.RemoveEmptyEntries))
            {
                ApplyProgressLine(line.Trim(), group, onProtocolError);
            }

            foreach (var segment in group.Segments) onProgress(segment);
            return offset + read;
        }
        catch
        {
            return offset;
        }
    }

    /// <summary>进度行的 stage 是不是"针对某一个文件"的。批次级事件（温控、整批探针）不按 source 归属。</summary>
    private static bool IsFileScopedStage(string? stage) =>
        string.Equals(stage, "file-start", StringComparison.OrdinalIgnoreCase)
        || string.Equals(stage, "file-done", StringComparison.OrdinalIgnoreCase);

    internal static void ApplyProgressLine(string line, RunGroup group)
        => ApplyProgressLine(line, group, null);

    /// <param name="onProtocolError">
    /// 带 source 却匹配不到组内任何段时回调（stage + source），调用方负责落事件日志。
    /// 留空表示只丢这一行。
    /// </param>
    internal static void ApplyProgressLine(string line, RunGroup group, Action<string, string>? onProtocolError)
    {
        if (line.Length == 0 || line[0] != '{') return;
        try
        {
            using var doc = JsonDocument.Parse(line);
            var root = doc.RootElement;

            string? stage = null;
            string? source = null;
            double? percent = null, fps = null, speed = null, eta = null;
            int? index = null, total = null;
            string? encoder = null;
            string? status = null, skipReason = null, output = null, validationLevel = null;
            long? sourceBytes = null, outputBytes = null;
            double? celsius = null;
            double? utilPercent = null;

            if (root.TryGetProperty("stage", out var stageEl) && stageEl.ValueKind == JsonValueKind.String)
                stage = stageEl.GetString();
            if (root.TryGetProperty("celsius", out var celsiusEl) && celsiusEl.ValueKind == JsonValueKind.Number)
                celsius = celsiusEl.GetDouble();
            if (root.TryGetProperty("source", out var sourceEl) && sourceEl.ValueKind == JsonValueKind.String)
                source = sourceEl.GetString();
            if (root.TryGetProperty("percent", out var percentEl) && percentEl.ValueKind == JsonValueKind.Number)
                percent = percentEl.GetDouble();
            if (root.TryGetProperty("index", out var indexEl) && indexEl.ValueKind == JsonValueKind.Number)
                index = indexEl.GetInt32();
            if (root.TryGetProperty("total", out var totalEl) && totalEl.ValueKind == JsonValueKind.Number)
                total = totalEl.GetInt32();
            if (root.TryGetProperty("fps", out var fpsEl) && fpsEl.ValueKind == JsonValueKind.Number)
                fps = fpsEl.GetDouble();
            if (root.TryGetProperty("speed", out var speedEl) && speedEl.ValueKind == JsonValueKind.Number)
                speed = speedEl.GetDouble();
            if (root.TryGetProperty("etaSeconds", out var etaEl) && etaEl.ValueKind == JsonValueKind.Number)
                eta = etaEl.GetDouble();
            if (root.TryGetProperty("encoder", out var encoderEl) && encoderEl.ValueKind == JsonValueKind.String)
                encoder = encoderEl.GetString();
            if (root.TryGetProperty("status", out var statusEl) && statusEl.ValueKind == JsonValueKind.String)
                status = statusEl.GetString();
            if (root.TryGetProperty("skipReason", out var reasonEl) && reasonEl.ValueKind == JsonValueKind.String)
                skipReason = reasonEl.GetString();
            if (root.TryGetProperty("output", out var outputEl) && outputEl.ValueKind == JsonValueKind.String)
                output = outputEl.GetString();
            if (root.TryGetProperty("validationLevel", out var validationEl) && validationEl.ValueKind == JsonValueKind.String)
                validationLevel = validationEl.GetString();
            if (root.TryGetProperty("sourceBytes", out var sb) && sb.ValueKind == JsonValueKind.Number)
                sourceBytes = sb.GetInt64();
            if (root.TryGetProperty("outputBytes", out var ob) && ob.ValueKind == JsonValueKind.Number)
                outputBytes = ob.GetInt64();
            // V3.29.101：利用率节流的等待记录（gpu-util-wait）。占用百分比走单独的 util 字段，
            // 不复用 percent——percent 是"本文件编码到几成"，两条线混用会让进度条跳回去。
            if (root.TryGetProperty("util", out var utilEl) && utilEl.ValueKind == JsonValueKind.Number)
                utilPercent = utilEl.GetDouble();

            // 引擎的 percent 是整批口径 ((index-1)+p)/total；归到单段时换算回本文件的百分比。
            // 行里带 source 时只写给那一段，避免"组里每个段都显示同一个百分比"。
            var targets = group.Segments;
            if (!string.IsNullOrWhiteSpace(source))
            {
                var matched = group.Segments
                    .Where(s => s.Inputs.Any(i => string.Equals(NormalizeForCompare(i), NormalizeForCompare(source), StringComparison.OrdinalIgnoreCase)))
                    .ToList();
                if (matched.Count > 0)
                {
                    targets = matched;
                }
                else if (IsFileScopedStage(stage))
                {
                    // 引擎报的文件不在这个组里（版本错配、路径被改写、组被重新分块）。
                    // 回退到整组会让一条 file-done 把全组都标成完成并写上同一个输出路径，
                    // 所以整行丢弃并报协议错误，让组按引擎 result 的真实结局收场。
                    onProtocolError?.Invoke(stage ?? "(无 stage)", source);
                    return;
                }
            }
            if (targets.Count < group.Segments.Count && percent.HasValue && index.HasValue && total is > 0)
            {
                percent = Math.Clamp(percent.Value * total.Value - (index.Value - 1) * 100.0, 0.0, 100.0);
            }

            foreach (var segment in targets)
            {
                if (stage is not null) segment.Stage = stage;
                if (percent.HasValue) segment.Percent = percent.Value;
                if (fps.HasValue) segment.Fps = fps.Value;
                if (speed.HasValue) segment.Speed = speed.Value;
                if (eta.HasValue) segment.EtaSeconds = eta.Value;
                if (encoder is not null) segment.Encoder = encoder;
                if (sourceBytes.HasValue) segment.SourceBytes = sourceBytes.Value;
                if (outputBytes.HasValue) segment.OutputBytes = outputBytes.Value;

                // FR-9：温控等待是一条真实进度记录（引擎在文件边界写），队列据此显示"降温等待"，
                // 而不是让用户对着不动的百分比猜是不是卡死了。thermal-resume 清掉等待态。
                if (string.Equals(stage, "thermal-wait", StringComparison.OrdinalIgnoreCase))
                {
                    segment.WaitingFor = celsius is { } c ? $"降温等待 {c:0.#}℃" : "降温等待";
                    segment.LastProgressUtc = DateTime.UtcNow;
                }
                else if (string.Equals(stage, "thermal-resume", StringComparison.OrdinalIgnoreCase))
                {
                    segment.WaitingFor = null;
                    segment.LastProgressUtc = DateTime.UtcNow;
                }
                else if (string.Equals(stage, "gpu-util-wait", StringComparison.OrdinalIgnoreCase))
                {
                    // V3.29.101：利用率节流时 ffmpeg 被挂起，停止输出进度。不写这条的话，界面
                    // 会静默卡住几十秒（还有可能被 60 秒无进度判定当成卡死）。文案要与"降温等待"
                    // 分得开：一个是散热，一个是显卡被占满。
                    segment.WaitingFor = utilPercent is { } u ? $"利用率等待 {u:0.#}%" : "利用率等待";
                    segment.LastProgressUtc = DateTime.UtcNow;
                }
                else if (string.Equals(stage, "gpu-util-resume", StringComparison.OrdinalIgnoreCase))
                {
                    segment.WaitingFor = null;
                    segment.LastProgressUtc = DateTime.UtcNow;
                }
                else
                {
                    // 其它进度都是"任务在动"的证据：无进度计时从这里重新开始
                    segment.LastProgressUtc = DateTime.UtcNow;
                    if (segment.WaitingFor is not null && !string.Equals(stage, "thermal-wait", StringComparison.OrdinalIgnoreCase))
                    {
                        segment.WaitingFor = null;
                    }
                }

                // V3.27.0：逐文件事件让分块组里的每张图/每个视频在引擎返回前就有结局。
                // 组内某个文件完成后再崩溃/强杀时，队列不会把已完成的文件一起改判中断。
                if (string.Equals(stage, "file-start", StringComparison.OrdinalIgnoreCase))
                {
                    segment.StartedUtc = DateTime.UtcNow;
                }
                else if (string.Equals(stage, "file-done", StringComparison.OrdinalIgnoreCase))
                {
                    segment.FinishedUtc = DateTime.UtcNow;
                    if (!string.IsNullOrWhiteSpace(status))
                    {
                        segment.FileStatus = status;
                        segment.State = QueueService.ClassifyFileStatus(status);
                    }
                    if (skipReason is not null) segment.SkipReason = skipReason;
                    if (output is not null) segment.OutputPath = string.IsNullOrWhiteSpace(output) ? null : output;
                    if (validationLevel is not null) segment.ValidationLevel = validationLevel;
                }
            }
        }
        catch
        {
            // 进度行损坏只影响显示，不影响任务
        }
    }

    /// <summary>路径比较用：完整路径、去尾分隔符、统一反斜杠。</summary>
    private static string NormalizeForCompare(string path)
    {
        try
        {
            var full = Path.GetFullPath(path);
            var root = Path.GetPathRoot(full);
            if (full.Length > (root?.Length ?? 0))
                full = full.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            return full;
        }
        catch
        {
            return path;
        }
    }
}
