using System.Text;

namespace Fbe.Queue.Core;

/// <summary>
/// 队列核心：单类型锁 + 单 Worker 调度 + 追加/取消/重试/清理 + 崩溃对账。
/// 规则见 docs/../推荐方案-TUI-单类型批次.md（R1–R5）。
/// V3.29.126 Phase 2：按职责拆成 partial（Lifecycle / Worker / Outcome / Progress / Gpu / Intake / Settings）。
/// </summary>
public sealed partial class QueueService : IDisposable
{
    private readonly object _gate = new();
    private readonly QueueStore _store;
    private readonly ImportService _importer = new();
    private readonly EngineRunner _runner;
    private readonly GpuSamplerHost _gpuSampler;
    private readonly QueueSnapshot _snapshot;
    private readonly SemaphoreSlim _signal = new(0);
    private readonly CancellationTokenSource _cts = new();

    private Task? _worker;
    private bool _paused;
    private DateTime _lastProgressSaveUtc = DateTime.MinValue;
    private int _progressTerminalSeen;

    /// <summary>
    /// 当前批次是否被 F5（Start）放行过。加文件只排队不放行：
    /// 常驻 worker 起来以后，如果 add 就直接派发，用户还没来得及看模式和输出方式，压制就已经开始了（V3.25.11）。
    /// </summary>
    private bool _released;
    private RunGroup? _runningGroup;

    /// <summary>
    /// 这次采样会话归哪个批次（V3.29.121）。开跑时固定下来，停止时按它回填——
    /// 采样停止的那几秒里用户可能追加任务，旧批次会被归档、新批次成为 <c>CurrentBatch</c>，
    /// 那时再读"当前批次"就会把旧批次的 GPU 统计写进新批次。
    /// </summary>
    private string? _gpuSampleBatchId;

    public event Action<string>? Message;
    public event Action? Changed;

    public QueueService(QueueStore store, string repoRoot, string logDir, string? pwshPath = null)
    {
        _store = store;
        _runner = new EngineRunner(store, repoRoot, logDir, pwshPath);
        // V3.29.115：旁路 GPU 采样。挂在这里而不是引擎里——它要跟的是"整个队列会话"，
        // 而不是某一个文件的编码窗口（窗口内那套由 Compress-Video 的 -GpuUtilObserve 负责）。
        _gpuSampler = new GpuSamplerHost(m => Raise(m));
        _snapshot = store.Load();

        // V3.29.22：清单主目录解析一次、写进快照。升级种子是当时的 <日志>\manifests（存量中央清单
        // 就在这里），新装落 %LOCALAPPDATA%\FFmpegBatchEncoder\manifests；之后改日志目录不再动它。
        var manifestDir = ManifestPaths.Resolve(_snapshot.ManifestDirectory, _runner.LogDir);
        _runner.SetManifestDirectory(manifestDir);
        var manifestChanged = !string.Equals(_snapshot.ManifestDirectory, manifestDir, StringComparison.OrdinalIgnoreCase);

        // V3.29.53（R3 读取链第 2 层）：主目录换了就把旧值收进历史链——只增不减、去重、不含当前主目录。
        // 否则"改了清单目录"等于宣告此前所有产物无主（逐文件 SKIPPED_UNTRACKED_EXISTING）。
        var legacyDirs = _snapshot.LegacyManifestDirectories ??= new List<string>();
        var legacyBefore = string.Join("|", legacyDirs);
        if (manifestChanged && !string.IsNullOrWhiteSpace(_snapshot.ManifestDirectory)
            && !legacyDirs.Any(d => string.Equals(d, manifestDir, StringComparison.OrdinalIgnoreCase)))
        {
            legacyDirs.Add(_snapshot.ManifestDirectory);
        }
        legacyDirs.RemoveAll(d => string.IsNullOrWhiteSpace(d)
            || string.Equals(d, manifestDir, StringComparison.OrdinalIgnoreCase));
        _snapshot.ManifestDirectory = manifestDir;

        // 引擎只读这份列表：写在主目录里，跟着主目录走，换机器/换日志目录都还在同一处。
        ManifestPaths.WriteLegacyList(manifestDir, legacyDirs);

        // 历史链被清理过（例如手改过快照、把当前主目录写了进去）也要落盘，别只在内存里干净。
        if (manifestChanged || !string.Equals(legacyBefore, string.Join("|", legacyDirs), StringComparison.Ordinal))
        {
            try { _store.Save(_snapshot); } catch { /* 下一次写入会带上 */ }
        }

        Reconcile();
        MigrateMirrorRoot();
        lock (_gate) ApplyRetentionLocked();

        // V3.29.26：modes.json 改成逐条拒收后，坏条目不再让整份模式表失效；但"模式列表少了一项"
        // 在界面上只是个更短的列表。把被跳过的条目写进事件流，排查时才有落点。
        if (!string.IsNullOrWhiteSpace(Modes.LoadWarning))
        {
            try
            {
                _store.AppendEvent("modes-entries-skipped", new
                {
                    warning = Modes.LoadWarning,
                    source = Modes.SourceLabel
                });
            }
            catch { /* 事件写失败不影响启动 */ }
        }

        // V3.29.38：整份回退（文件坏 / 一条都收不下）以前只在 Modes.LoadError 里留字，事件流与界面都看不见——
        // 用户自定义的 QP、收益门槛全被内置默认顶掉，模式列表照常显示 7 项，没人会发现少了什么。
        if (!string.IsNullOrWhiteSpace(Modes.LoadError))
        {
            try
            {
                _store.AppendEvent("modes-file-rejected", new
                {
                    error = Modes.LoadError,
                    source = Modes.SourceLabel,
                    fallback = "builtin"
                });
            }
            catch { /* 事件写失败不影响启动 */ }
        }
    }

    /// <summary>
    /// 旁路 GPU 采样开关（V3.29.115）。运行时设置：不写快照、不进清单、不参与复用判定，
    /// 关掉/重开都不影响已入队的批次。
    /// </summary>
    public GpuSamplerOptions GpuSamplerOptions
    {
        get => _gpuSampler.Options;
        set => _gpuSampler.Options = value ?? GpuSamplerOptions.Disabled;
    }

    /// <summary>采样器现状（State / 落盘目录 / 一句说明），给界面显示用。</summary>
    public (string State, string? Directory, string? Detail) GpuSamplerStatus =>
        (_gpuSampler.State, _gpuSampler.OutputDirectory, _gpuSampler.Detail);


    public EngineRunner Runner => _runner;

    /// <summary>当前日志目录（V3.29.11）：队列自己的 queue-&lt;jobId&gt;.log 与引擎日志都落在这里。</summary>
    public string LogDirectory => _runner.LogDir;

    /// <summary>集中清单主目录（V3.29.22）：与日志目录解耦，改日志目录不影响它。</summary>
    /// <summary>
    /// 逐文件进度落盘的最小间隔（秒）。file-done 让段进了终态，但引擎进程还在跑，
    /// 这时把快照写下去，中途崩溃或掉电才不会把已完成的文件记成中断。
    /// 节流是为了几百张小图的批次不必每张都序列化一次整个快照；0 = 每次终态变化都写。
    /// </summary>
    public int ProgressSaveThrottleSeconds { get; set; } = 10;

    // ---------------- 只读视图（结构性变更都在锁内） ----------------

    public MediaKind LockedMediaKind { get { lock (_gate) return _snapshot.LockedMediaKind; } }
    public bool IsPaused { get { lock (_gate) return _paused; } }

    /// <summary>
    /// 当前批次的深拷副本（V3.29.126，评估 3.4：公开入口不再暴露内部可变对象）。
    /// 界面走 <see cref="ViewSnapshot"/>；自检需要读状态可直接用，但改不到队列内部。
    /// </summary>
    public Batch? CurrentBatch { get { lock (_gate) return _snapshot.CurrentBatch?.DeepClone(); } }

    /// <summary>自检专用：内部活引用，只用于注入"已有完成段"等状态验证；界面与生产路径禁止使用。</summary>
    internal Batch? LiveCurrentBatch { get { lock (_gate) return _snapshot.CurrentBatch; } }

    /// <summary>历史批次的深拷副本列表；改返回值不会影响队列状态。</summary>
    public IReadOnlyList<Batch> History { get { lock (_gate) return _snapshot.History.Select(b => b.DeepClone()).ToList(); } }

    /// <summary>
    /// 已处理文件列表（V3.29.50）：在 _gate 内把当前批次 + 历史批次摊成不可变记录再交给调用方。
    /// 界面不重跑 Collect、也不拿批次的活引用——否则 worker 正在 Add 段时界面枚举会抛"集合已修改"。
    /// </summary>
    public IReadOnlyList<HistoryEntry> QueryHistory(HistoryQuery? query = null)
    {
        lock (_gate) return HistoryIndex.Collect(_snapshot, query);
    }

    /// <summary>正在跑的段的深拷副本（V3.29.126，评估 3.4）；界面走 <see cref="QueueViewSnapshot.Running"/>。</summary>
    public Segment? RunningSegment { get { lock (_gate) return _runningGroup?.Segments.FirstOrDefault()?.Clone(); } }

    /// <summary>
    /// 当前批次的段数组（V3.29.126 起元素也是深拷副本；改返回值不影响队列内部）。
    /// 界面一律走 <see cref="ViewSnapshot"/>，避免与管道线程 Add 抢同一个 List&lt;T&gt;。
    /// </summary>
    public Segment[] SegmentsSnapshot()
    {
        lock (_gate)
        {
            var batch = _snapshot.CurrentBatch;
            return batch is null ? Array.Empty<Segment>() : batch.Segments.Select(s => s.Clone()).ToArray();
        }
    }
    /// <summary>当前分组大小（分块派发时 &gt;1），界面用来提示"这一趟有多个文件"。</summary>
    public int RunningGroupSize { get { lock (_gate) return _runningGroup?.Segments.Count ?? 0; } }

    /// <summary>默认设置的深拷副本（V3.29.126，评估 3.4）；写入只走 <see cref="UpdateDefaults"/> / <see cref="RestoreDefaults"/>。</summary>
    public BatchSettings Defaults { get { lock (_gate) return _snapshot.Defaults.Clone(); } }

    /// <summary>自检专用：默认设置的内部活引用（整表同步类断言先变异再 UpdateDefaults）；生产路径禁止使用。</summary>
    internal BatchSettings LiveDefaults { get { lock (_gate) return _snapshot.Defaults; } }

    /// <summary>
    /// 界面读取队列的唯一入口：在 <c>_gate</c> 内把界面会读的东西一次性深拷出来。
    /// 副本与内部对象完全脱钩——管道线程 Add、派发线程改段状态都回写不到已取走的快照，
    /// 界面枚举 <c>CurrentBatch.Segments</c> 也不会和 Add 抢同一个 List&lt;T&gt;。
    /// V3.29.126（评估 3.4）：进度写入已改为统一在 <c>_gate</c> 内应用（<see cref="EngineProgressUpdate"/> +
    /// <see cref="EngineRunner.RunAsync"/> 的 progressSync），不再存在"字段来自不同时刻"的锁外进度边界。
    /// </summary>
    public QueueViewSnapshot ViewSnapshot()
    {
        lock (_gate)
        {
            var batch = _snapshot.CurrentBatch;
            return new QueueViewSnapshot
            {
                LockedMediaKind = _snapshot.LockedMediaKind,
                IsPaused = _paused,
                CurrentBatch = batch?.DeepClone(),
                Running = _runningGroup?.Segments.FirstOrDefault()?.Clone(),
                Defaults = _snapshot.Defaults.Clone()
            };
        }
    }

    /// <summary>
    /// 把预检结论（路径 → 编码器）写回当前批次的 Pending 段。
    /// 以前这段逻辑在界面线程上直接写 <c>segment.PlannedEncoder</c>，不在 <c>_gate</c> 内：
    /// 派发线程同时在读同一批段，UI 的写入就成了跨线程写。UI 只提交映射，写入在这里加锁做。
    /// 一组里编码器不一致（混合分辨率/位深）就不标：排序宁可不动，也不能把结论编大。
    /// </summary>
    public void ApplyPlan(IReadOnlyDictionary<string, string?> plan)
    {
        lock (_gate)
        {
            var batch = _snapshot.CurrentBatch;
            if (batch is null) return;

            foreach (var segment in batch.Segments)
            {
                if (segment.State is not SegmentState.Pending) continue;

                string? encoder = null;
                var consistent = segment.Inputs.Count > 0;
                foreach (var input in segment.Inputs)
                {
                    if (!plan.TryGetValue(input, out var planned) || string.IsNullOrWhiteSpace(planned))
                    {
                        consistent = false;
                        break;
                    }
                    encoder ??= planned;
                    if (!string.Equals(encoder, planned, StringComparison.OrdinalIgnoreCase)) consistent = false;
                }
                segment.PlannedEncoder = consistent ? encoder : null;
            }
        }
    }

    public void StartWorker()
    {
        // 线程已经退出（异常收尾或取消）时必须能重新拉起，否则队列看起来"有线程"，实际没人接信号。
        if (_worker is null || _worker.IsCompleted) _worker = Task.Run(WorkerLoopAsync);
    }

    /// <summary>
    /// 派发线程是否还在跑。只看 _worker 非空是不够的：线程因异常结束时任务已完成，
    /// 但字段还指着它，界面会一直显示"运行中"（V3.29.7 前）。
    /// </summary>
    public bool IsWorkerRunning => _worker is not null && !_worker.IsCompleted;

    // ---------------- 启动对账 ----------------

    /// <summary>
    /// 关闭时等 worker 收敛的上限：覆盖引擎取消宽限（30s）+ 强杀收敛（15s）再加一点余量。
    /// 超时不代表出错，只代表"引擎不配合"，调用方据此决定要不要放单实例锁。
    /// </summary>
    public static readonly TimeSpan ShutdownTimeout = TimeSpan.FromSeconds(60);

    private bool _shutdownDone;
    private bool _converged;

    /// <summary>
    /// 请求取消并等 worker 收敛（有界等待）。返回 true = worker 已停，可以放锁、进程可以干净退出；
    /// false = 超时仍未收敛，调用方应保留单实例锁直接退出（另一个实例此时启动会与仍在写快照的 worker 撞车）。
    /// 幂等：重复调用返回第一次的结果，不会再等一轮。
    /// </summary>
    public bool Shutdown(TimeSpan timeout)
    {
        if (_shutdownDone) return _converged;
        _shutdownDone = true;

        // 先请求协作取消，再等 worker：反过来的话 worker 只会在超时之后才被要求取消。
        // 读引用进锁（同 CancelBatch），避免与 worker 收尾的置空竞态。
        RunGroup? running;
        lock (_gate) { running = _runningGroup; }
        if (running is not null && running.Segments.Count > 0)
        {
            WriteCancelFile(running.Segments[0]);
            _runner.RequestCancel(running);
        }

        _cts.Cancel();
        var stopped = true;
        try { stopped = _worker is null || _worker.Wait(timeout); } catch { stopped = false; }
        _converged = stopped;

        // V3.29.115：采样器是最后一个收的——它跟的就是本进程，这里主动停是让 CSV 在退出前收尾，
        // 而不是等进程结束时由"跟随"逻辑兜（那条路也没问题，只是会少最后几秒的 flush）。
        StopGpuSampler("shutdown");

        // worker 还没停下来就不释放 CTS / 信号量：RunAsync 里还会读 ct.IsCancellationRequested、
        // 还会 await _signal.WaitAsync，提前 Dispose 只会把"干净退出"换成未观察的 ObjectDisposedException。
        // 进程退出时这些句柄由操作系统回收。
        if (stopped)
        {
            _cts.Dispose();
            _signal.Dispose();
        }

        return stopped;
    }

    public void Dispose()
    {
        if (_shutdownDone) return;
        Shutdown(ShutdownTimeout);
    }
}
