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

    private readonly EngineProcessSupervisor _supervisor = new();
    private readonly EngineArgumentBuilder _argumentBuilder;

    /// <summary>
    /// 队列侧 GPU 采样器（--gpu-sample）当前是否在为本批采集。V3.29.132（P2-3）：开启时纯观测
    /// 不再向引擎派发 -GpuUtilObserve，避免两边同时枚举 \GPU Engine(*)；节流/降档时采样器不会启动，
    /// 这里保持 false，引擎侧照常采样。
    /// </summary>
    public bool QueueGpuSamplerActive { get; set; }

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
        _argumentBuilder = new EngineArgumentBuilder(store.JobsDir, ScriptFor, () => _manifestDir);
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

    /// <summary>引擎命令行拼装（V3.29.126 Phase 2 拆到 EngineArgumentBuilder + BatchSettingsEngineAdapter）。</summary>
    public List<string> BuildArguments(Batch batch, RunGroup group, string jobId, string progressPath, string resultPath, string cancelPath, string? logDir = null)
    {
        // V3.29.12：日志目录由调用方在派发时取一次传进来；TUI 中途改目录时，同一个 job 的引擎日志与
        // queue-<jobId>.log 不会各写各的。不传就用当前值（预检与测试沿用旧行为）。
        var jobLogDir = logDir ?? _logDir;
        var suppressPureGpuObserve = QueueGpuSamplerActive && BatchSettingsEngineAdapter.IsPureGpuObserve(batch.Settings);
        return _argumentBuilder.Build(batch, group, jobId, progressPath, resultPath, cancelPath, jobLogDir, suppressPureGpuObserve);
    }

    /// <summary>该组是否已注册到调度器（自检与 UI 用来区分"还没起来"和"已经在跑"）。</summary>
    public bool HasRunning(string groupId) => _supervisor.HasRunning(groupId);

    public bool RequestCancel(RunGroup group) => _supervisor.RequestCancel(group);

    /// <summary>
    /// 立即终止当前任务（用户显式要求，不等文件边界）。
    /// 返回 true 只代表"终止动作至少有一条路走通了"，进程是否真的退出以 outcome.Killed/Abandoned 为准。
    /// </summary>
    public bool KillTree(RunGroup group) => _supervisor.KillTree(group);

    internal static Task<bool> DrainWithinAsync(IEnumerable<Task> drains, TimeSpan limit) =>
        EngineProcessSupervisor.DrainWithinAsync(drains, limit);

    public static string? ReadErrorTail(string? logPath) => EngineResultReader.ReadErrorTail(logPath);

    internal static EngineResultReader.ResultDto? ReadResult(string path) => EngineResultReader.ReadResult(path);

    internal static Task CleanupRegisteredTempsAsync(string jobId, string resultPath, string logPath) =>
        EngineProcessSupervisor.CleanupRegisteredTempsAsync(jobId, resultPath, logPath);

    internal static int LogWriteFailures => EngineProcessSupervisor.LogWriteFailures;
    public async Task<EngineOutcome> RunAsync(Batch batch, RunGroup group, Action<Segment> onProgress, CancellationToken ct, Action<Action>? progressSync = null)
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
                EngineProcessSupervisor.LogLine(logPath, $"[queue] 清单主目录不可写：{_manifestDir}（{ex.GetType().Name}: {ex.Message}）");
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
            EngineProcessSupervisor.LogLine(logPath, $"[queue] 拒绝派发：{blocked.Message}");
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
            EngineProcessSupervisor.LogLine(logPath, $"[queue] 版本提示：{warned.Message}");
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
            EngineProcessSupervisor.LogLine(logPath, $"[queue] 无法创建作业对象：{ex.GetType().Name}: {ex.Message}");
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
        EngineResultReader.ResultDto? result;
        // V3.29.54：契约头的判定结果留到 try 外，收尾时据此决定段状态（见 EngineContract）。
        EngineContract.Verdict? contract = null;
        // 这一组的类型：契约里的 engine 字段要跟它对上（混合批次里组内同类型）。
        var kind = KindOfGroup(batch, group);

        // 进度行里的 source 匹配不到组内任何段：记进事件日志和作业日志，别让它静默消失。
        void OnProtocolError(string stage, string source)
        {
            EngineProcessSupervisor.LogLine(logPath, $"[queue] 进度协议错误：stage={stage} 的 source 不在本组内，已丢弃该行（source={source}）。");
            try { _store.AppendEvent("progress-source-unmatched", new { jobId, stage, source }); }
            catch { /* 事件写失败不影响收尾 */ }
        }

        // V3.29.126（评估 3.4）：进度解析只产出不可变 EngineProgressUpdate；应用到 Segment 与
        // onProgress 回调（QueueService.OnGroupProgress 落盘）统一在 progressSync 提供的队列锁内执行。
        void PollProgress(bool saveOffset)
        {
            void Work()
            {
                var next = ReadProgress(progressPath, progressOffset, remainder, group, onProgress, OnProtocolError);
                if (saveOffset) progressOffset = next;
            }
            if (progressSync is null) Work(); else progressSync(Work);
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
                EngineProcessSupervisor.LogLine(logPath, $"[queue] 无法启动引擎进程：{ex.GetType().Name}: {ex.Message}");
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

            _supervisor.Register(group.Id, job);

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
                    EngineProcessSupervisor.LogLine(logPath, "[queue] 警告：AssignProcessToJobObject 失败，进程树保护降级（取消回退将用 process.Kill）。");
                }
            }
            catch (Exception ex)
            {
                job.JobAssigned = false;
                EngineProcessSupervisor.LogLine(logPath, $"[queue] 作业对象绑定异常：{ex.GetType().Name}: {ex.Message}，按绑定失败处理并回收进程。");
                return new EngineOutcome
                {
                    ExitCode = -1,
                    Status = "failed",
                    ResultMissing = true,
                    LogPath = logPath,
                    ErrorTail = $"作业对象绑定异常：{ex.Message}"
                };
            }

            EngineProcessSupervisor.LogLine(logPath, $"[queue] 启动 {batch.KindOf(group.Segments[0])} job={jobId}");
            EngineProcessSupervisor.LogLine(logPath, "[queue] 参数：" + string.Join(" ", args.Select(EngineProcessSupervisor.QuoteForLog)));

            var outTask = EngineProcessSupervisor.DrainAsync(process.StandardOutput, logPath);
            var errTask = EngineProcessSupervisor.DrainAsync(process.StandardError, logPath);

            while (true)
            {
                // ct 取消：只有第一次记到取消时间时才写取消文件（MarkCancelRequested 返回 false
                // 说明 UI 那边已经记过、文件也写了，不重复写）。
                if (ct.IsCancellationRequested && job.MarkCancelRequested(DateTime.UtcNow))
                {
                    try { File.WriteAllText(cancelPath, "cancel"); } catch { /* 忽略 */ }
                }

                PollProgress(true);

                if (job.CancelRequestedUtc is not null)
                {
                    var cancelledFor = DateTime.UtcNow - job.CancelRequestedUtc.Value;
                    if (!job.KillAttempted && cancelledFor > TimeSpan.FromSeconds(CancelGraceSeconds))
                    {
                        EngineProcessSupervisor.LogLine(logPath, $"[queue] 取消宽限 {CancelGraceSeconds}s 超时，终止进程树。");
                        EngineProcessSupervisor.ForceKill(job, "grace-timeout");
                    }

                    // 强杀之后还没有退出：给一个收敛窗口，再收不回来就放弃等待。
                    // 没有这条上限时，进程处于不可终止状态会让 while 永远空转，finally 永不执行，
                    // 也就永远走不到 process.Kill / Dispose 那两道兜底。
                    if (job.KillAttempted && cancelledFor > TimeSpan.FromSeconds(CancelGraceSeconds + KillSettleSeconds))
                    {
                        job.Abandoned = true;
                        EngineProcessSupervisor.LogLine(logPath,
                            $"[queue] 强杀后 {KillSettleSeconds}s 进程仍未退出（pid={EngineProcessSupervisor.SafePid(process)}），放弃等待并交给 finally 兜底。");
                        break;
                    }
                }

                if (process.HasExited) break;
                // 取消后 ct 已废弃，Task.Delay(200, ct) 会立刻抛异常，循环退化成"读进度文件 +
                // 查进程"的满负荷空转（最长 CancelGraceSeconds 秒）。给退避用一个永远不取消的 token。
                // V3.29.130（S5-4）：轮询间隔 200ms → 400ms，降低读进度文件与抢队列锁的频率。
                try
                {
                    var waitToken = ct.IsCancellationRequested ? CancellationToken.None : ct;
                    await Task.Delay(400, waitToken).ConfigureAwait(false);
                }
                catch (OperationCanceledException) { /* 下一轮写取消文件 */ }
            }

            if (!job.Abandoned)
            {
                // 放弃等待时不能等这两条：管道还开着，ReadLineAsync 不会返回，等于把死等挪到收尾。
                // 也不能无限等：pwsh 退出而 ffmpeg 仍持有句柄时，这里会一直等到 ffmpeg 结束（V3.29.7 前）。
                var drained = await EngineProcessSupervisor.DrainWithinAsync(new Task[] { outTask, errTask },
                    TimeSpan.FromSeconds(PipeDrainSeconds)).ConfigureAwait(false);
                if (!drained)
                {
                    EngineProcessSupervisor.LogLine(logPath,
                        $"[queue] 进程已退出，但输出管道 {PipeDrainSeconds}s 内未读到末尾（子进程仍持有句柄），放弃等待并终止作业对象。");
                    try { _store.AppendEvent("pipe-drain-abandoned", new { jobId, seconds = PipeDrainSeconds }); }
                    catch { /* 事件写失败不影响收尾 */ }
                    EngineProcessSupervisor.TerminateJobOnly(job, "pipe-drain-timeout");
                }
            }

            // 收尾再读一次进度，拿到最终 publish 阶段
            PollProgress(false);

            // 必须在 Dispose 之前取：Dispose 之后 ExitCode 读不到
            exitCode = EngineProcessSupervisor.SafeExitCode(process);
            result = EngineResultReader.ReadResult(resultPath);

            // V3.29.54（§4.6）：契约头判定。缺版本按 v0 兼容（旧引擎不能因为队列升级就整批判失败），
            // 主版本过高或 engine 与组类型对不上则这一段的结果不入账——宁可判失败，也不能把
            // 一份自己认不得的结果当成 SUCCESS 写进批次。
            if (result is not null)
            {
                contract = EngineContract.Inspect(result.SchemaVersion, result.Engine, kind);
                if (contract.Legacy)
                {
                    EngineProcessSupervisor.LogLine(logPath, $"[queue] 引擎结果没有 schemaVersion（按 v0 契约兼容）：{contract.Reason ?? "旧引擎"}");
                    try { _store.AppendEvent("contract-legacy", new { jobId, engine = result.Engine, kind = kind.ToString() }); }
                    catch { /* 事件写失败不影响收尾 */ }
                }
                else if (!contract.Ok)
                {
                    EngineProcessSupervisor.LogLine(logPath, $"[queue] 契约不兼容，这一段结果不入账：{contract.Reason}");
                    try { _store.AppendEvent("engine-contract-rejected", new { jobId, schemaVersion = result.SchemaVersion, engine = result.Engine, kind = kind.ToString(), reason = contract.Reason }); }
                    catch { /* 事件写失败不影响收尾 */ }
                }
            }
        }
        finally
        {
            _supervisor.Unregister(group.Id);
            try { if (!process.HasExited) process.Kill(entireProcessTree: true); } catch { /* 忽略 */ }
            // 强杀是异步生效的：给一小段收敛时间再判定"收不回来"，否则刚 Kill 完就查 HasExited
            // 会把"马上就退出了"误报成残留进程。
            var exitedBeforeDispose = EngineProcessSupervisor.SafeWaitForExit(process, 5000);
            if (!exitedBeforeDispose)
            {
                // 进程连进程树强杀都不认，Dispose 也救不回来。这条必须留痕，否则"文件一直没结束"查不到原因。
                EngineProcessSupervisor.LogLine(logPath, $"[queue] 严重：进程在 finally 中仍未退出（pid={EngineProcessSupervisor.SafePid(process)}），可能有残留子进程。");
                job.Abandoned = true;
            }
            jobObject.Dispose();   // KILL_ON_JOB_CLOSE：残留 ffmpeg 一并终止

            // 引擎被强杀时它的 finally 不会执行，.partial 会留在磁盘上。
            // 只删引擎登记过的路径（<jobId>.temps.txt），不按 *.partial.* 通配扫描：
            // 用户自己的 xxx.partial.mp4 是合法源文件，通配清理会误删。
            if (job.KillAttempted) await EngineProcessSupervisor.CleanupRegisteredTempsAsync(jobId, resultPath, logPath).ConfigureAwait(false);

            process.Dispose();
        }

        EngineProcessSupervisor.LogLine(logPath, $"[queue] 结束 exit={exitCode} status={result?.Status ?? "(无 result)"} files={result?.Files.Count ?? 0} kill={job.KillPath ?? "-"} abandoned={(job.Abandoned ? "yes" : "no")}");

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
            ErrorTail = contractRejected ? contract!.Reason : result is null ? EngineResultReader.ReadErrorTail(logPath) : null,
            Files = result is null ? Array.Empty<EngineFileResult>() : result.Files,
            ContractError = contractRejected ? contract!.Reason : null,
            ContractLegacy = contract is { Legacy: true },
            ContractSchemaVersion = result?.SchemaVersion
        };
    }

    /// <summary>
    /// 增量读取 progress JSONL，只取最后一行渲染；percent 由引擎保证单调不减。
    /// 分组内各段默认共享进度；带 <c>source</c> 的行只落到对应文件那一段（V3.26.1）。
    /// 读取按字节缓冲、按换行切行后再解码：一次读到的块可能正好切断多字节字符，
    /// 先解码再切行会把那一行解坏并静默丢弃。
    /// V3.29.126：sync 非空时，整批进度应用与 onProgress 回调都包在 sync 内（队列锁）。
    /// </summary>
    internal static long ReadProgress(string path, long offset, List<byte> remainder, RunGroup group, Action<Segment> onProgress)
        => ReadProgress(path, offset, remainder, group, onProgress, null, null);

    internal static long ReadProgress(string path, long offset, List<byte> remainder, RunGroup group, Action<Segment> onProgress,
        Action<string, string>? onProtocolError, Action<Action>? sync = null)
    {
        if (!File.Exists(path)) return offset;

        try
        {
            long nextOffset;
            var updates = new List<EngineProgressUpdate>();
            // V3.29.130（S5-4）：文件读取、切行与 JSON 解析（EngineProgressUpdate.TryParse）全部挪到队列锁外，
            // sync 锁内只剩 ApplyToGroup + onProgress，缩短高频轮询时的锁持有时间。
            using (var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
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
                nextOffset = offset + read;

                foreach (var line in complete.Split('\n', StringSplitOptions.RemoveEmptyEntries))
                {
                    var update = EngineProgressUpdate.TryParse(line.Trim());
                    if (update is not null) updates.Add(update);
                }
            }

            void ApplyAll()
            {
                foreach (var update in updates) update.ApplyToGroup(group, onProtocolError);
                foreach (var segment in group.Segments) onProgress(segment);
            }

            if (sync is null) ApplyAll(); else sync(ApplyAll);
            return nextOffset;
        }
        catch
        {
            return offset;
        }
    }

    internal static void ApplyProgressLine(string line, RunGroup group)
        => ApplyProgressLine(line, group, null);

    /// <param name="onProtocolError">
    /// 带 source 却匹配不到组内任何段时回调（stage + source），调用方负责落事件日志。
    /// 留空表示只丢这一行。
    /// </param>
    internal static void ApplyProgressLine(string line, RunGroup group, Action<string, string>? onProtocolError)
    {
        var update = EngineProgressUpdate.TryParse(line);
        update?.ApplyToGroup(group, onProtocolError);
    }
}