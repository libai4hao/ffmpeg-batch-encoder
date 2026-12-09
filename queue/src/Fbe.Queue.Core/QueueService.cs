using System.Text;

namespace Fbe.Queue.Core;

/// <summary>
/// 队列核心：单类型锁 + 单 Worker 调度 + 追加/取消/重试/清理 + 崩溃对账。
/// 规则见 docs/../推荐方案-TUI-单类型批次.md（R1–R5）。
/// </summary>
public sealed class QueueService : IDisposable
{
    private readonly object _gate = new();
    private readonly QueueStore _store;
    private readonly ImportService _importer = new();
    private readonly EngineRunner _runner;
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

    public event Action<string>? Message;
    public event Action? Changed;

    public QueueService(QueueStore store, string repoRoot, string logDir, string? pwshPath = null)
    {
        _store = store;
        _runner = new EngineRunner(store, repoRoot, logDir, pwshPath);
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
    /// 保留策略（V3.25.2）：历史批次只留最近 <see cref="Retention.HistoryLimit"/> 个，
    /// 被淘汰批次与崩溃孤儿在 jobs 目录里留下的文件一并删除——只删队列自己生成的那几种后缀，
    /// 不碰媒体、sidecar、报告，也不碰源目录。
    /// </summary>
    private void ApplyRetentionLocked()
    {
        var dropped = Retention.Trim(_snapshot);

        var deleted = 0;
        try
        {
            if (Directory.Exists(_store.JobsDir))
            {
                var files = Directory.GetFiles(_store.JobsDir);
                foreach (var path in Retention.PlanJobFileDeletions(_snapshot, files))
                {
                    try { File.Delete(path); deleted++; } catch { /* 占用中（如正在跑的另一实例）就留到下次 */ }
                }
            }
        }
        catch { /* 目录枚举失败不影响保留批次本身 */ }

        if (dropped.Count > 0 || deleted > 0)
        {
            try { _store.Save(_snapshot); } catch { /* 下一次写入会带上 */ }
            _store.AppendEvent("history-pruned", new
            {
                limit = Retention.HistoryLimit,
                droppedBatches = dropped.Count,
                deletedJobFiles = deleted
            });
        }
    }

    /// <summary>
    /// V3.25.1 之前建的批次没有 MirrorRoot。升级后继续跑这种批次时，必须补一个稳定的根，
    /// 否则它会按"每次调用的公共父目录"推导，产物布局又随分组漂移。这里用批次全部输入补一次，
    /// 只补空值，不动用户已固定的根。
    /// </summary>
    private void MigrateMirrorRoot()
    {
        var batch = _snapshot.CurrentBatch;
        if (batch is null) return;
        if (!string.Equals(batch.Settings.OutputMode, "external", StringComparison.OrdinalIgnoreCase)) return;
        if (!string.IsNullOrWhiteSpace(batch.Settings.MirrorRoot)) return;

        var inputs = batch.Segments.Where(s => s.Inputs.Count > 0).SelectMany(s => s.Inputs).ToList();
        if (inputs.Count == 0) return;
        var root = MediaKinds.CommonAncestor(inputs);
        if (string.IsNullOrWhiteSpace(root)) return;
        batch.Settings.MirrorRoot = root;
        try { _store.Save(_snapshot); } catch { /* 保存失败不影响诊断，下一次写入会带上 */ }
    }

    public EngineRunner Runner => _runner;

    /// <summary>当前日志目录（V3.29.11）：队列自己的 queue-&lt;jobId&gt;.log 与引擎日志都落在这里。</summary>
    public string LogDirectory => _runner.LogDir;

    /// <summary>集中清单主目录（V3.29.22）：与日志目录解耦，改日志目录不影响它。</summary>
    public string ManifestDirectory => _runner.ManifestDirectory;

    /// <summary>
    /// 换清单主目录（V3.29.53，R3 读取链）：旧值进历史链、重写 &lt;新目录&gt;\.legacy-dirs.txt、
    /// 写回快照。换过之后旧位置里的清单仍然算数——否则等于当场宣告此前所有产物无主。
    /// </summary>
    public bool SetManifestDirectory(string dir, out string error)
    {
        error = "";
        string full;
        try { full = Path.GetFullPath(dir); }
        catch (Exception ex) { error = $"清单目录不是有效路径：{ex.Message}"; return false; }
        if (!CanWriteDirectory(full))
        {
            error = $"清单目录不可写：{full}（父目录不存在或没有写权限）";
            return false;
        }

        List<string> legacy;
        lock (_gate)
        {
            legacy = _snapshot.LegacyManifestDirectories ??= new List<string>();
            var current = _snapshot.ManifestDirectory;
            if (string.Equals(current, full, StringComparison.OrdinalIgnoreCase))
            {
                _runner.SetManifestDirectory(full);
                ManifestPaths.WriteLegacyList(full, legacy);
                return true;
            }

            if (!string.IsNullOrWhiteSpace(current)
                && !legacy.Any(d => string.Equals(d, full, StringComparison.OrdinalIgnoreCase)))
            {
                legacy.Add(current);
            }
            legacy.RemoveAll(d => string.IsNullOrWhiteSpace(d)
                || string.Equals(d, full, StringComparison.OrdinalIgnoreCase));
            _snapshot.ManifestDirectory = full;
            _runner.SetManifestDirectory(full);
            ManifestPaths.WriteLegacyList(full, legacy);
            try { _store.Save(_snapshot); } catch { /* 下一次写入会带上 */ }
        }

        return true;
    }

    /// <summary>
    /// 改日志保存目录并记住它（V3.29.11）。先探针再落：写不进去就拒绝，不把队列带进一个写不了的目录。
    /// 只影响之后派发的 job；已经在跑的那个 job 的日志留在原处。
    /// </summary>
    public bool TrySetLogDirectory(string dir, out string error)
    {
        error = "";
        if (string.IsNullOrWhiteSpace(dir))
        {
            error = "目录不能为空";
            return false;
        }

        string full;
        try
        {
            full = Path.GetFullPath(dir);
        }
        catch (Exception ex)
        {
            error = $"不是有效路径：{ex.Message}";
            return false;
        }

        if (!TryProbeDirectory(full, out var probeError))
        {
            error = $"目录不可写：{probeError}";
            return false;
        }

        lock (_gate)
        {
            _runner.SetLogDirectory(full);
            _snapshot.LogDirectory = full;
            try
            {
                _store.Save(_snapshot);
            }
            catch (Exception ex)
            {
                // 目录已经切过去了，只是没记住：本次会话照常写新目录，下次启动回默认位置。
                error = $"已切到新目录，但写回状态失败（下次启动会回默认位置）：{ex.Message}";
            }
        }

        return true;
    }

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
    /// 当前批次的**可变引用**。界面禁止使用：<see cref="ViewSnapshot"/> 才是界面入口。
    /// 保留它是因为自检与内部流程需要直接改段（例如把某段标成终态）。
    /// </summary>
    public Batch? CurrentBatch { get { lock (_gate) return _snapshot.CurrentBatch; } }
    public IReadOnlyList<Batch> History { get { lock (_gate) return _snapshot.History.ToList(); } }

    /// <summary>
    /// 已处理文件列表（V3.29.50）：在 _gate 内把当前批次 + 历史批次摊成不可变记录再交给调用方。
    /// 界面不重跑 Collect、也不拿批次的活引用——否则 worker 正在 Add 段时界面枚举会抛"集合已修改"。
    /// </summary>
    public IReadOnlyList<HistoryEntry> QueryHistory(HistoryQuery? query = null)
    {
        lock (_gate) return HistoryIndex.Collect(_snapshot, query);
    }

    /// <summary>正在跑的段的**可变引用**。界面禁止使用，改走 <see cref="QueueViewSnapshot.Running"/>。</summary>
    public Segment? RunningSegment { get { lock (_gate) return _runningGroup?.Segments.FirstOrDefault(); } }

    /// <summary>
    /// 当前批次的段数组（浅拷贝：元素仍是内部的可变 Segment）。自检与内部流程用；
    /// 界面一律走 <see cref="ViewSnapshot"/>，否则管道线程的 Add 会在枚举时抛"集合已修改"。
    /// </summary>
    public Segment[] SegmentsSnapshot()
    {
        lock (_gate)
        {
            var batch = _snapshot.CurrentBatch;
            return batch is null ? Array.Empty<Segment>() : batch.Segments.ToArray();
        }
    }
    /// <summary>当前分组大小（分块派发时 &gt;1），界面用来提示"这一趟有多个文件"。</summary>
    public int RunningGroupSize { get { lock (_gate) return _runningGroup?.Segments.Count ?? 0; } }

    /// <summary>默认设置的**可变引用**。界面禁止直接读，改走 <see cref="QueueViewSnapshot.Defaults"/>；写入只走 <see cref="UpdateDefaults"/>。</summary>
    public BatchSettings Defaults { get { lock (_gate) return _snapshot.Defaults; } }

    /// <summary>
    /// 界面读取队列的唯一入口：在 <c>_gate</c> 内把界面会读的东西一次性深拷出来。
    /// 副本与内部对象完全脱钩——管道线程 Add、派发线程改段状态都回写不到已取走的快照，
    /// 界面枚举 <c>CurrentBatch.Segments</c> 也不会和 Add 抢同一个 List&lt;T&gt;。
    /// 残留边界：引擎进度由 <see cref="EngineRunner"/> 在锁外写到段上，快照可能取到"字段来自不同时刻"的组合
    /// （只影响显示，不抛异常）；要彻底消除得让进度写也进锁，那是另一件事。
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

    public void UpdateDefaults(Action<BatchSettings> mutate)
    {
        lock (_gate)
        {
            mutate(_snapshot.Defaults);

            // 还没开跑的批次跟着走。批次设置是入队那一刻克隆的，如果只改 Defaults，
            // 用户先加文件、再用 F10 换输出方式，换的是"下次"，F5 仍然按旧设置派发——
            // 于是每个输出方式都"不可写"（V3.25.12）。
            var batch = _snapshot.CurrentBatch;
            if (batch is not null && batch.Segments.All(s => s.State == SegmentState.Pending))
            {
                var settings = batch.Settings;
                settings.ChunkSize = _snapshot.Defaults.ChunkSize;
                // 输出方式为空 = 刚换过模式、还没重新选（V3.25.16）。此时绝不能用空值覆盖已建批次的
                // 输出根——那会把"换模式"变成"正在排队的批次输出位置丢了"。
                if (!OutputSettings.IsUnset(_snapshot.Defaults))
                {
                    settings.OutputMode = _snapshot.Defaults.OutputMode;
                    settings.OutputRoot = _snapshot.Defaults.OutputRoot;
                }
                // 按类型记忆也跟着走，否则批次快照里留着一份旧记忆，换类型回填时会把用户绕回去
                settings.OutputRoots = _snapshot.Defaults.OutputRoots is null
                    ? new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
                    : new Dictionary<string, string>(_snapshot.Defaults.OutputRoots, StringComparer.OrdinalIgnoreCase);
                settings.VideoProfile = _snapshot.Defaults.VideoProfile;
                settings.VideoMinGainPercent = _snapshot.Defaults.VideoMinGainPercent;
                settings.ImageProfile = _snapshot.Defaults.ImageProfile;
                settings.ImageTargetFormat = _snapshot.Defaults.ImageTargetFormat;
                settings.ImageQuality = _snapshot.Defaults.ImageQuality;
                settings.VipsPath = _snapshot.Defaults.VipsPath;
                settings.AudioPreset = _snapshot.Defaults.AudioPreset;
                settings.AudioMinGainPercent = _snapshot.Defaults.AudioMinGainPercent;
                settings.Mode = _snapshot.Defaults.Mode;
                // V3.28.5：模式和它带下来的编码器/QP 必须一起走。只同步 Mode 会出现
                // "批次说自己是实拍、却还带着电影那套 22/24"——命令行看上去完全正常，产物却是错的。
                settings.VideoEncoder = _snapshot.Defaults.VideoEncoder;
                settings.VideoAmfQpI = _snapshot.Defaults.VideoAmfQpI;
                settings.VideoAmfQpP = _snapshot.Defaults.VideoAmfQpP;
                // 同理：设置页改的冲突/顺序策略如果在未开跑的批次上不生效，用户会看到
                // "改成覆盖了、F5 还是按跳过跑"，而界面上没有任何地方能看出这个差异。
                settings.ConflictPolicy = _snapshot.Defaults.ConflictPolicy;
                settings.OrderPolicy = _snapshot.Defaults.OrderPolicy;
                settings.DecoderThreads = _snapshot.Defaults.DecoderThreads;
                settings.FilterThreads = _snapshot.Defaults.FilterThreads;
                settings.VerifyTimeoutSeconds = _snapshot.Defaults.VerifyTimeoutSeconds;
                settings.ProbeTimeoutSeconds = _snapshot.Defaults.ProbeTimeoutSeconds;
                settings.StallTimeoutSeconds = _snapshot.Defaults.StallTimeoutSeconds;
                settings.EncodeTimeoutSeconds = _snapshot.Defaults.EncodeTimeoutSeconds;
                if (string.Equals(settings.OutputMode, "external", StringComparison.OrdinalIgnoreCase))
                {
                    var inputs = batch.Segments.SelectMany(s => s.Inputs).ToList();
                    settings.MirrorRoot = inputs.Count > 0 ? MediaKinds.CommonAncestor(inputs) : "";
                }
            }
            _store.Save(_snapshot);
        }
        NotifyChanged();
    }

    /// <summary>
    /// 只替换默认设置，**不**同步当前批次（V3.29.16）：无人值守的 -y 覆盖是"这一次"的，
    /// 收尾时把进门前那份默认设置原样还回去。走 <see cref="UpdateDefaults"/> 会把还回去的值
    /// 再刷给已经跑完的批次，把"这一批实际按什么设置跑的"留档也一起改掉。
    /// </summary>
    public void RestoreDefaults(BatchSettings settings)
    {
        lock (_gate)
        {
            _snapshot.Defaults = settings.Clone();
            _store.Save(_snapshot);
        }
        NotifyChanged();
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

    private void Reconcile()
    {
        lock (_gate)
        {
            var interrupted = 0;
            var batch = _snapshot.CurrentBatch;
            if (batch is not null)
            {
                foreach (var segment in batch.Segments.Where(s => s.State == SegmentState.Running))
                {
                    // 崩溃恢复：Running 绝不静默变 Completed（PRD §11.1）
                    segment.State = SegmentState.Interrupted;
                    segment.FinishedUtc = DateTime.UtcNow;
                    segment.Message = "应用上次异常退出，未确认完成；可重试。";
                    interrupted++;
                }
            }

            RecomputeLocked();
            _store.Save(_snapshot);
            if (interrupted > 0)
            {
                _store.AppendEvent("reconcile-interrupted", new { count = interrupted });
                Raise($"启动对账：{interrupted} 个运行中任务标记为 Interrupted。");
            }
        }
    }

    // ---------------- 入队（追加） ----------------

    /// <summary>
    /// 入队（追加）。扫描在锁外做，所以取消只会打断扫描、不会留下半截状态；
    /// 取消时抛 <see cref="OperationCanceledException"/>，调用方（管道/界面）负责收尾。
    /// </summary>
    public AddOutcome Add(IEnumerable<string> inputs, BatchSettings? settings = null, bool forceUnstable = false,
        bool allowMixedKinds = false, CancellationToken cancellationToken = default)
    {
        var inputList = inputs.Where(i => !string.IsNullOrWhiteSpace(i)).ToList();

        // 换模式后输出方式会被清成"未选"（V3.25.16）。"未选"不是"默认 external"：
        // 没有位置就不入队，免得加进去、按 F5 才发现整批派不出去。
        // （external 已选但根为空的旧路径保持原样：仍然入队并在结果里提示，见下面。）
        var targetSettings = CurrentBatch?.Settings ?? settings ?? _snapshot.Defaults;
        if (OutputSettings.IsUnset(targetSettings))
        {
            return new AddOutcome
            {
                Message = "还没选输出方式：先定「输出到源目录」或「指定目录」（TUI 按 F10；命令行用 --out <目录> 或 --here），再添加文件。"
            };
        }

        var known = KnownPaths();
        var outputRoot = CurrentBatch?.Settings.OutputRoot ?? Defaults.OutputRoot;

        // 扫描在锁外进行，避免大目录导入卡住界面
        var scan = _importer.Scan(inputList, new ImportOptions
        {
            Recursive = settings?.Recursive ?? Defaults.Recursive,
            StableSeconds = 2,
            StableSamples = 3,
            ForceUnstable = forceUnstable,
            OutputRoot = string.IsNullOrWhiteSpace(outputRoot) ? null : outputRoot,
            KnownPaths = known
        }, cancellationToken);

        AddOutcome outcome;
        lock (_gate)
        {
            outcome = ApplyAddLocked(scan, settings, allowMixedKinds);
            RecomputeLocked();
            _store.Save(_snapshot);
        }

        // external 模式没有输出根时，引擎会在派发那一刻才抛错（EngineRunner 的守卫）。
        // 入队这一步就先说清楚，别让用户以为"加进去了就等结果"。
        var effectiveOutputMode = settings?.OutputMode ?? _snapshot.Defaults.OutputMode;
        var effectiveOutputRoot = CurrentBatch?.Settings.OutputRoot ?? settings?.OutputRoot ?? _snapshot.Defaults.OutputRoot;
        if (outcome.AcceptedCount > 0
            && string.Equals(effectiveOutputMode, "external", StringComparison.OrdinalIgnoreCase)
            && string.IsNullOrWhiteSpace(effectiveOutputRoot))
        {
            outcome = new AddOutcome
            {
                Import = outcome.Import,
                BatchCreated = outcome.BatchCreated,
                Appended = outcome.Appended,
                WholeRejected = outcome.WholeRejected,
                AcceptedCount = outcome.AcceptedCount,
                Message = outcome.Message +
                          "\n⚠ 还没有设置输出目录：external 模式在派发时会直接报错。请先设置（TUI 按 F10，或 `fbe-queue add --output <目录>`）。"
            };
        }

        _store.AppendEvent("add", new
        {
            accepted = outcome.AcceptedCount,
            rejected = outcome.Import.Rejected.Count,
            unstableAccepted = outcome.Import.UnstableAccepted.Count,
            batchCreated = outcome.BatchCreated,
            appended = outcome.Appended,
            wholeRejected = outcome.WholeRejected,
            lockedMediaKind = _snapshot.LockedMediaKind.ToString()
        });

        // 强制收的条目必须在场（用户是按 F8/--force-unstable 明确要求的），但不能悄悄混进正常候选里。
        if (outcome.Import.UnstableAccepted.Count > 0)
        {
            var names = string.Join("、", outcome.Import.UnstableAccepted.Take(3).Select(c => Path.GetFileName(c.Path)));
            var more = outcome.Import.UnstableAccepted.Count > 3 ? $" 等 {outcome.Import.UnstableAccepted.Count} 个" : "";
            _store.AppendEvent("add-unstable-accepted", new { count = outcome.Import.UnstableAccepted.Count });
            Raise($"强制加入了仍在写入的文件：{names}{more}（未等稳定判定，可能在压制时仍在变化）");
        }

        Raise(outcome.Message);
        NotifyChanged();
        if (outcome.AcceptedCount > 0) _signal.Release();
        return outcome;
    }

    private AddOutcome ApplyAddLocked(ImportResult scan, BatchSettings? settings, bool allowMixedKinds = false)
    {
        // 扫描期间队列可能变化：再做一次去重
        var knownNow = KnownPathsLocked();
        foreach (var candidate in scan.Candidates.Where(c => knownNow.Contains(c.Path)).ToList())
        {
            scan.Candidates.Remove(candidate);
            scan.Rejected.Add(new ImportReject
            {
                Path = candidate.Path,
                Kind = candidate.Kind,
                Reason = RejectReason.Duplicate,
                Message = "已在队列中（Pending/Running）"
            });
            scan.KindCounts[candidate.Kind] = Math.Max(0, scan.CountOf(candidate.Kind) - 1);
        }

        // 模式（预设）先筛一遍：选了"视频"模式又拖进图片时，按项拒绝并点名，
        // 而不是让后面的 R3 混合整次拒绝把视频也一起打回去。
        // 混合模式（V3.26.0）不筛：它存在的意义就是三类一起装。
        var mode = Modes.Find(settings?.Mode ?? _snapshot.Defaults.Mode);
        if (mode is not null && mode.Kind is not (MediaKind.None or MediaKind.Mixed))
        {
            foreach (var candidate in scan.Candidates.Where(c => c.Kind != mode.Kind).ToList())
            {
                scan.Candidates.Remove(candidate);
                scan.KindCounts[candidate.Kind] = Math.Max(0, scan.CountOf(candidate.Kind) - 1);
                scan.Rejected.Add(new ImportReject
                {
                    Path = candidate.Path,
                    Kind = candidate.Kind,
                    Reason = RejectReason.ModeMismatch,
                    Message = $"当前模式是「{mode.Label}」，{MediaKinds.KindLabel(candidate.Kind)}不入队；请切到{MediaKinds.KindLabel(candidate.Kind)}模式后单独添加"
                });
            }
        }

        if (scan.Candidates.Count == 0)
        {
            return new AddOutcome
            {
                Import = scan,
                Message = BuildNoCandidateMessage(scan)
            };
        }

        var kinds = scan.KindCounts.Where(kv => kv.Value > 0).Select(kv => kv.Key).ToList();
        var locked = _snapshot.LockedMediaKind;

        if (locked == MediaKind.None)
        {
            // 混合模式（V3.26.0）：显式选了 mixed 才允许一次装多类。
            // 没选模式却混着拖进来时仍按 R3 整次拒绝——那是"用户没想清楚"，不是"用户要混合"。
            var mixedRequested = mode?.Kind == MediaKind.Mixed;
            // FR-13 / R3'：用户确认过"就建成混合批次"（预检卡上按了 Enter），效果与选了混合模式一致。
            // 注意只影响"队列为空时建批"这一支：已锁定的单类型批次仍然不接受别的类型。
            if (allowMixedKinds && kinds.Count > 1) mixedRequested = true;
            // 选了混合模式就建混合批次，哪怕这次只拖进来一类（V3.26.1）：
            // 先加视频、后加图片是最常见的用法，按"首次输入有几类"决定批次类型会让第二次添加被锁拒绝。
            var batchKind = mixedRequested ? MediaKind.Mixed : kinds[0];

            if (kinds.Count > 1 && !mixedRequested)
            {
                // R3（V3.28.9 修订）：不再整次拒绝，而是把"要不要建成混合批次"交回给用户——
                // 预检卡上 Enter 确认后调用方带 allowMixedKinds 再来一次，Esc 就什么都不建。
                // 这一支不落任何状态：批次、锁、计数都不动，用户可以放心地拒绝。
                var rejectedKinds = scan.DescribeKinds();
                foreach (var candidate in scan.Candidates)
                {
                    scan.Rejected.Add(new ImportReject
                    {
                        Path = candidate.Path,
                        Kind = candidate.Kind,
                        Reason = RejectReason.MixedKinds,
                        Message = "混合类型输入：等待确认是否建成混合批次"
                    });
                }
                scan.Candidates.Clear();
                scan.KindCounts.Clear();
                return new AddOutcome
                {
                    Import = scan,
                    WholeRejected = true,
                    NeedsMixedConfirmation = true,
                    MixedSummary = rejectedKinds,
                    Message = $"这批混了 {rejectedKinds}：还没建成批次，等确认（Enter 建成混合批次 / Esc 不建）。\n" +
                              "命令行请显式写 --mode mixed（或 `fbe-queue mixed <路径>`）。"
                };
            }

            ArchiveIfFinishedLocked();
            var batch = new Batch
            {
                MediaKind = batchKind,
                State = BatchState.Idle,
                Settings = settings?.Clone() ?? Defaults.Clone()
            };
            // 批次根在入队这一刻固定：之后无论 -ChunkSize 怎么分组、分几趟跑，
            // 每个文件的产物路径都是 OutputRoot + 相对这个根的路径。
            if (string.Equals(batch.Settings.OutputMode, "external", StringComparison.OrdinalIgnoreCase)) {
                batch.Settings.MirrorRoot = MediaKinds.CommonAncestor(scan.Candidates.Select(c => c.Path));
            }
            _snapshot.CurrentBatch = batch;
            _released = false;      // 新批次默认不放行，等 F5（Start）确认模式与输出方式后再跑
            AddSegmentsLocked(batch, scan.Candidates);

            var described = scan.DescribeKinds();
            return new AddOutcome
            {
                Import = scan,
                BatchCreated = true,
                AcceptedCount = scan.Candidates.Count,
                Message = batchKind == MediaKind.Mixed
                    ? $"已新建混合批次：{described}，派发时各走各的引擎。" + RejectTail(scan)
                    : $"已新建{MediaKinds.KindLabel(batchKind)}批次：{described}。" + RejectTail(scan)
            };
        }

        // 已锁定：混合批次什么类型都收；单类型批次只收同类型，其它逐项拒绝并汇总
        var accepted = new List<ImportCandidate>();
        foreach (var candidate in scan.Candidates)
        {
            if (locked == MediaKind.Mixed || candidate.Kind == locked)
            {
                accepted.Add(candidate);
            }
            else
            {
                scan.Rejected.Add(new ImportReject
                {
                    Path = candidate.Path,
                    Kind = candidate.Kind,
                    Reason = RejectReason.TypeMismatch,
                    Message = $"当前批次是{MediaKinds.KindLabel(locked)}，不能加入{MediaKinds.KindLabel(candidate.Kind)}"
                });
            }
        }

        var rejectedSummary = DescribeRejectedKinds(scan);
        scan.Candidates.Clear();
        scan.KindCounts.Clear();
        foreach (var candidate in accepted)
        {
            scan.Candidates.Add(candidate);
            scan.KindCounts[candidate.Kind] = scan.CountOf(candidate.Kind) + 1;
        }

        var current = _snapshot.CurrentBatch;
        if (accepted.Count == 0 || current is null)
        {
            return new AddOutcome
            {
                Import = scan,
                WholeRejected = accepted.Count == 0,
                Message = $"当前批次是「{MediaKinds.KindLabel(locked)}」，不能加入其它类型。\n" +
                          $"请等{MediaKinds.KindLabel(locked)}批次完成，或取消整个批次后再切换类型。\n" +
                          $"本次已拒绝：{rejectedSummary}。"
            };
        }

        var rootNote = ApplyMirrorRootLocked(current, accepted, scan);
        if (accepted.Count == 0)
        {
            return new AddOutcome
            {
                Import = scan,
                WholeRejected = true,
                Message = rootNote
            };
        }

        current.AppendedCount++;
        AddSegmentsLocked(current, accepted);

        return new AddOutcome
        {
            Import = scan,
            Appended = true,
            AcceptedCount = accepted.Count,
            Message = $"已追加 {accepted.Count} 个{DescribeAcceptedKinds(accepted)}到当前批次尾部（当前任务不受影响）。" +
                      rootNote +
                      (rejectedSummary.Length > 0 || scan.Rejected.Count > 0 ? $"\n本次已拒绝：{rejectedSummary}。" : string.Empty)
        };
    }

    /// <summary>追加结果里"追加了什么类型"的一句话：混合批次里一次可能同时追加两类。</summary>
    private static string DescribeAcceptedKinds(List<ImportCandidate> accepted)
    {
        var parts = new List<string>();
        foreach (var kind in new[] { MediaKind.Video, MediaKind.Image, MediaKind.Audio })
        {
            var n = accepted.Count(c => c.Kind == kind);
            if (n > 0) parts.Add($"{MediaKinds.KindLabel(kind)} {n}");
        }
        return parts.Count <= 1
            ? MediaKinds.KindLabel(accepted.FirstOrDefault()?.Kind ?? MediaKind.None)
            : $"文件（{string.Join("、", parts)}）";
    }

    /// <summary>
    /// 追加时的镜像根处理（V3.25.1）：根取"本批全部输入"的公共父目录，只增不减。
    /// 入队阶段（还没有段开始）追加文件时，根自然扩展到覆盖全部文件，早建/晚建批次得到同一个根；
    /// 批次已开始后追加别处的文件，根同样扩展——已完成项的产物已经落盘、位置不变，
    /// 未开始的段按新根落盘（多出几层子目录），既不会重复产出，也不用拒绝用户的追加。
    /// 唯一拒绝的情况是"跨盘根"：连公共父目录都不存在，无法给整批一个镜像根。
    /// 返回给用户的补充说明（空字符串 = 无需提示）。
    /// </summary>
    private string ApplyMirrorRootLocked(Batch batch, List<ImportCandidate> accepted, ImportResult scan)
    {
        if (!string.Equals(batch.Settings.OutputMode, "external", StringComparison.OrdinalIgnoreCase)) return "";

        var all = batch.Segments.SelectMany(s => s.Inputs).Concat(accepted.Select(c => c.Path)).ToList();
        var widened = MediaKinds.CommonAncestor(all);
        if (string.IsNullOrWhiteSpace(widened))
        {
            RejectAll(accepted, scan, RejectReason.OutputRootLocked,
                "与本批已有文件不在同一个盘根下，无法共用输出镜像根；请先完成本批，或改用 source 输出模式");
            accepted.Clear();   // 只从 scan.Candidates 移除不够：调用方按 accepted.Count 判断整次拒绝
            return "新加入的文件与本批不在同一个盘根下，已全部拒绝。";
        }

        var previous = batch.Settings.MirrorRoot;
        if (string.Equals(widened, previous, StringComparison.OrdinalIgnoreCase)) return "";

        batch.Settings.MirrorRoot = widened;
        return string.IsNullOrWhiteSpace(previous)
            ? ""
            : $"\n输出镜像根已从 {previous} 扩展到 {widened}：已完成项的产物位置不变，未开始的段按新根落盘。";
    }

    private static void RejectAll(List<ImportCandidate> candidates, ImportResult scan, RejectReason reason, string message)
    {
        foreach (var candidate in candidates)
        {
            scan.Candidates.Remove(candidate);
            scan.KindCounts[candidate.Kind] = Math.Max(0, scan.CountOf(candidate.Kind) - 1);
            scan.Rejected.Add(new ImportReject
            {
                Path = candidate.Path,
                Kind = candidate.Kind,
                Reason = reason,
                Message = message
            });
        }
    }

    private void AddSegmentsLocked(Batch batch, List<ImportCandidate> candidates)
    {
        // 按类型 + 卷根分组建段（V3.26.1）：混合批次里一次添加可能同时有视频、图片、音频；
        // 跨盘/跨共享的图片绝不能塞进同一个段——图片引擎在 -InputListPath 下要推导一个镜像根，
        // 跨卷时推导不出来，整段失败（V3.26.0 的典型症状：外部输出 + 不同目录的图片一起压）。
        // 类型与卷的首次出现顺序保持用户拖入顺序，不再把所有图片挪到视频之后。
        var buckets = new List<(MediaKind Kind, string Volume, List<ImportCandidate> Items)>();
        foreach (var candidate in candidates)
        {
            var volume = MediaKinds.VolumeKey(candidate.Path);
            var index = buckets.FindIndex(b => b.Kind == candidate.Kind
                                               && string.Equals(b.Volume, volume, StringComparison.OrdinalIgnoreCase));
            if (index < 0)
            {
                buckets.Add((candidate.Kind, volume, new List<ImportCandidate> { candidate }));
            }
            else
            {
                buckets[index].Items.Add(candidate);
            }
        }

        foreach (var bucket in buckets)
        {
            // 视频/音频/图片统一一文件一段（V3.26.2）：图片以前"一个段带本次全部图片"，
            // 一次调用里某张失败/跳过只能记在整段上，前端就无法说清是哪张。现在一图一段、
            // 调度时再把同卷的图片段合成一次 -InputListPath 调用（PickGroup），既保住批量
            // 启动开销，又让每个文件的结果、重试和状态各自独立。
            foreach (var candidate in bucket.Items)
            {
                batch.Segments.Add(new Segment
                {
                    Kind = bucket.Kind,
                    Inputs = new List<string> { candidate.Path }
                });
            }
        }
    }

    private static string DescribeRejectedKinds(ImportResult scan)
    {
        var video = scan.Rejected.Count(r => r.Reason == RejectReason.TypeMismatch && r.Kind == MediaKind.Video);
        var image = scan.Rejected.Count(r => r.Reason == RejectReason.TypeMismatch && r.Kind == MediaKind.Image);
        var audio = scan.Rejected.Count(r => r.Reason == RejectReason.TypeMismatch && r.Kind == MediaKind.Audio);
        var parts = new List<string>();
        if (video > 0) parts.Add($"{video} 个视频");
        if (image > 0) parts.Add($"{image} 个图片");
        if (audio > 0) parts.Add($"{audio} 个音频");
        var other = scan.Rejected.Count(r => r.Reason != RejectReason.TypeMismatch);
        if (other > 0) parts.Add($"{other} 个其它（不支持/重复/工具产物）");
        return parts.Count == 0 ? "0 个" : string.Join("、", parts);
    }

    private static string RejectTail(ImportResult scan)
    {
        if (scan.Rejected.Count == 0) return string.Empty;
        var unsupported = scan.Rejected.Count(r => r.Reason == RejectReason.Unsupported);
        var duplicate = scan.Rejected.Count(r => r.Reason == RejectReason.Duplicate);
        var toolOutput = scan.Rejected.Count(r => r.Reason == RejectReason.ToolOutput);
        var unstable = scan.Rejected.Count(r => r.Reason == RejectReason.Unstable);
        var parts = new List<string>();
        if (unsupported > 0) parts.Add($"不支持 {unsupported}");
        if (duplicate > 0) parts.Add($"重复 {duplicate}");
        if (toolOutput > 0) parts.Add($"工具产物 {toolOutput}");
        if (unstable > 0) parts.Add($"写入中 {unstable}");
        var rest = scan.Rejected.Count - unsupported - duplicate - toolOutput - unstable;
        if (rest > 0) parts.Add($"其它 {rest}");
        return $"\n已跳过：{string.Join("、", parts)}。";
    }

    private static string BuildNoCandidateMessage(ImportResult scan)
    {
        if (scan.Rejected.Count == 0) return "没有可入队的文件。";
        var lines = new List<string> { "没有可入队的文件。" };
        foreach (var group in scan.Rejected.GroupBy(r => r.Reason))
        {
            lines.Add($"- {ReasonLabel(group.Key)}：{group.Count()} 个（例：{Path.GetFileName(group.First().Path)}）");
        }
        return string.Join("\n", lines);
    }

    private static string ReasonLabel(RejectReason reason) => reason switch
    {
        RejectReason.NotFound => "路径不存在或无法读取",
        RejectReason.Unsupported => "不支持的类型",
        RejectReason.ToolOutput => "本工具产物/sidecar",
        RejectReason.Duplicate => "已在队列中",
        RejectReason.Unstable => "文件仍在写入",
        RejectReason.InOutputRoot => "位于输出根内",
        RejectReason.TypeMismatch => "类型与当前批次不符",
        RejectReason.MixedKinds => "混合类型",
        RejectReason.ModeMismatch => "与当前模式不符",
        _ => reason.ToString()
    };

    private HashSet<string> KnownPaths()
    {
        lock (_gate) return KnownPathsLocked();
    }

    private HashSet<string> KnownPathsLocked()
    {
        var set = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var batch = _snapshot.CurrentBatch;
        if (batch is null) return set;
        foreach (var segment in batch.Segments.Where(s => s.State.IsActive()))
        {
            foreach (var input in segment.Inputs) set.Add(input);
        }
        return set;
    }

    // ---------------- 控制 ----------------

    public void Start()
    {
        var unwritable = Array.Empty<(string Dir, string Error)>();
        lock (_gate)
        {
            var batch = _snapshot.CurrentBatch;
            if (batch is not null && OutputSettings.IsUnset(batch.Settings))
            {
                Raise("还没选输出方式：先定「输出到源目录」或「指定目录」（TUI 按 F10；命令行 --out <目录> 或 --here），再按开始。");
                return;
            }
            if (batch is not null)
            {
                unwritable = UnwritableTargetDirsLocked(batch).ToArray();
                if (unwritable.Length > 0)
                {
                    // 门禁：目标目录不可写时，别把整批丢给引擎。
                    // 以前是 8 个段各起一个 pwsh、各报一次 Access denied，全都埋在 queue-*.log 里，
                    // 界面上只剩一句"result.json 缺失"（V3.25.11 / V3.25.12）。
                    var hint = string.Equals(batch.Settings.OutputMode, "external", StringComparison.OrdinalIgnoreCase)
                        ? "换一个可写目录（F10 或 --out <目录>）再试。"
                        : "输出到源目录模式要求源目录可写；F10 改选指定目录（--out <目录>）再试。";
                    var lines = unwritable.Select(u => u.Error.Length > 0 ? $"{u.Dir}（{u.Error}）" : u.Dir);
                    var processBlocked = unwritable.Any(u => u.Error.Contains("UnauthorizedAccessException", StringComparison.Ordinal));
                    Raise($"输出目录不可写，未开始：{string.Join("；", lines)}。{hint}"
                          + (processBlocked
                              ? "\n提示：如果同一个目录换个程序（资源管理器、PowerShell）就能建目录，说明是本机按进程拦截写入，不是文件权限；把程序换到别的目录运行，或把它加进安全软件的信任列表再试。"
                              : ""));
                    _store.AppendEvent("preflight-failed", new
                    {
                        outputMode = batch.Settings.OutputMode,
                        outputRoot = batch.Settings.OutputRoot,
                        targets = unwritable.Select(u => new { dir = u.Dir, error = u.Error }).ToArray()
                    });
                    NotifyChanged();
                }
            }
        }
        if (unwritable.Length > 0) return;

        lock (_gate)
        {
            _paused = false;
            _released = true;
            RecomputeLocked();
            _store.Save(_snapshot);
        }
        _signal.Release();
        Raise("开始派发队列。");
        NotifyChanged();
    }

    /// <summary>
    /// 派发前要落地的目录：外部输出为输出根；源文件旁为每个待处理段的源目录。
    /// 返回不可写的那些，附上系统给的原因（别只留一句"不可写"）。
    /// </summary>
    private List<(string Dir, string Error)> UnwritableTargetDirsLocked(Batch batch)
    {
        var dirs = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        if (string.Equals(batch.Settings.OutputMode, "external", StringComparison.OrdinalIgnoreCase))
        {
            if (!string.IsNullOrWhiteSpace(batch.Settings.OutputRoot)) dirs.Add(batch.Settings.OutputRoot);
        }
        else
        {
            foreach (var segment in batch.Segments)
            {
                if (segment.State != SegmentState.Pending) continue;
                foreach (var input in segment.Inputs)
                {
                    var dir = Path.GetDirectoryName(input);
                    if (!string.IsNullOrWhiteSpace(dir)) dirs.Add(dir);
                }
            }
        }

        var bad = new List<(string, string)>();
        foreach (var dir in dirs)
        {
            if (!TryProbeDirectory(dir, out var error)) bad.Add((dir, error));
        }
        return bad;
    }

    public static bool CanWriteDirectory(string dir) => TryProbeDirectory(dir, out _);

    /// <summary>
    /// 在目录里建一个探针子目录再删掉——和引擎的 `_logs` 是同一类操作，
    /// 比"写个文件"更接近真实失败点；也顺手覆盖了同名文件被占用的情形。
    /// </summary>
    public static bool TryProbeDirectory(string dir, out string error)
    {
        error = "";
        var probe = Path.Combine(dir, ".fbe-write-probe-" + Guid.NewGuid().ToString("N").Substring(0, 8));
        try
        {
            if (!Directory.Exists(dir)) Directory.CreateDirectory(dir);
            Directory.CreateDirectory(probe);
            return true;
        }
        catch (Exception ex)
        {
            error = ex.GetType().Name + ": " + ex.Message;
            return false;
        }
        finally
        {
            try { if (Directory.Exists(probe)) Directory.Delete(probe); } catch { /* 权限不足时删不掉，留着也比吞掉异常好 */ }
        }
    }

    public void Pause()
    {
        lock (_gate)
        {
            _paused = true;
            RecomputeLocked();
            _store.Save(_snapshot);
        }
        Raise("已暂停派发（当前正在编码的任务继续）。");
        NotifyChanged();
    }

    /// <summary>
    /// 立即终止（用户显式要求）：不写取消文件等文件边界，直接终止进程树。
    /// 与 <see cref="CancelCurrent"/> 的区别是"当前这个文件不会完成"，会留下未发布的临时产物。
    /// </summary>
    public bool KillCurrent()
    {
        RunGroup? group;
        lock (_gate) group = _runningGroup;
        if (group is null || group.Segments.Count == 0)
        {
            Raise("当前没有运行中的任务。");
            return false;
        }

        var killed = _runner.KillTree(group);
        _store.AppendEvent("kill-current", new { groupId = group.Id, jobId = group.JobId, killed });
        Raise(killed
            ? $"已强制终止：{DescribeGroup(group)}（进程树，当前文件不会完成）。"
            : "强制终止未生效：该任务可能尚未注册到调度器，请用 F8 取消当前再重试。");
        NotifyChanged();
        return killed;
    }

    public void CancelCurrent()
    {
        RunGroup? group;
        lock (_gate) group = _runningGroup;
        if (group is null || group.Segments.Count == 0)
        {
            Raise("当前没有运行中的任务。");
            return;
        }

        // 直接写取消文件：即使引擎进程尚未注册到 runner 也不会丢（避免启动竞态）
        var ok = WriteCancelFile(group.Segments[0]);
        // FR-9："取消中"是显示层状态，靠这个时间戳让界面说真话（而不是继续装作在正常编码）。
        lock (_gate)
        {
            foreach (var segment in group.Segments.Where(s => s.State == SegmentState.Running))
            {
                segment.CancelRequestedUtc = DateTime.UtcNow;
            }
        }
        _runner.RequestCancel(group);   // 已注册时顺便启动宽限计时
        _store.AppendEvent("cancel-current", new { groupId = group.Id, jobId = group.JobId, requested = ok });
        Raise(ok
            ? $"已请求取消：{DescribeGroup(group)}（引擎在文件边界退出，超时 {_runner.CancelGraceSeconds}s 则终止进程树）。"
            : "取消请求写入失败。");
        NotifyChanged();
    }

    private static string DescribeGroup(RunGroup group) =>
        group.Segments.Count <= 1
            ? group.Segments[0].DisplayName
            : $"{group.Segments[0].DisplayName} 等 {group.Segments.Count} 个文件（本组）";

    private static bool WriteCancelFile(Segment segment)
    {
        if (string.IsNullOrWhiteSpace(segment.CancelPath)) return false;
        try
        {
            File.WriteAllText(segment.CancelPath, "cancel");
            return true;
        }
        catch
        {
            return false;
        }
    }

    public void CancelBatch()
    {
        lock (_gate)
        {
            var batch = _snapshot.CurrentBatch;
            if (batch is null)
            {
                Raise("当前没有批次。");
                return;
            }

            foreach (var segment in batch.Segments.Where(s => s.State == SegmentState.Pending))
            {
                segment.State = SegmentState.Cancelled;
                segment.FinishedUtc = DateTime.UtcNow;
                segment.Message = "批次被取消";
            }
            batch.State = BatchState.Cancelled;
            RecomputeLocked();
            _store.Save(_snapshot);
        }

        // V3.29.25：读 _runningGroup 也进锁。写点在 _gate 内（worker 收尾置空），锁外读引用
        // 与置空竞态时可能拿到"刚要清掉"的组、取消文件写到已结束的段上。
        RunGroup? running;
        lock (_gate) { running = _runningGroup; }
        if (running is not null && running.Segments.Count > 0)
        {
            WriteCancelFile(running.Segments[0]);
            _runner.RequestCancel(running);
        }
        _store.AppendEvent("cancel-batch", new { });
        Raise("已取消整个批次；类型锁将在当前任务结束后释放。");
        NotifyChanged();
    }

    public void RetryFailed()
    {
        int count;
        lock (_gate)
        {
            var batch = _snapshot.CurrentBatch;
            if (batch is null)
            {
                Raise("当前没有批次。");
                return;
            }

            count = 0;
            foreach (var segment in batch.Segments.Where(s =>
                         s.State is SegmentState.Failed or SegmentState.Interrupted or SegmentState.Cancelled))
            {
                segment.State = SegmentState.Pending;
                segment.Attempt++;
                segment.JobId = null;
                segment.RunGroupId = null;
                segment.ProgressPath = null;
                segment.ResultPath = null;
                segment.CancelPath = null;
                segment.StartedUtc = null;
                segment.FinishedUtc = null;
                segment.ExitCode = null;
                segment.EngineStatus = null;
                segment.FileStatus = null;
                segment.SkipReason = null;
                segment.Message = null;
                segment.OutputPath = null;
                segment.ManifestPath = null;
                segment.ValidationLevel = null;
                segment.RunId = null;
                segment.FailureReason = null;
                // 进度/指标（V3.26.1）：不清会在重试排队期间显示上一次的比率、FPS 与字节数。
                segment.Percent = 0;
                segment.Fps = null;
                segment.Speed = null;
                segment.EtaSeconds = null;
                segment.Encoder = null;
                segment.SourceBytes = null;
                segment.OutputBytes = null;
                segment.Stage = "";
                count++;
            }

            if (count > 0)
            {
                if (batch.State is BatchState.Completed or BatchState.Cancelled) batch.State = BatchState.Idle;
                RecomputeLocked();
                _store.Save(_snapshot);
            }
        }

        if (count == 0)
        {
            Raise("没有可重试的失败/中断/取消任务。");
            return;
        }

        _store.AppendEvent("retry", new { count });
        Raise($"已重新排队 {count} 个任务（不复用旧 partial）。");
        _signal.Release();
        NotifyChanged();
    }

    public void ClearFinished()
    {
        lock (_gate)
        {
            var batch = _snapshot.CurrentBatch;
            if (batch is null) return;

            batch.Segments.RemoveAll(s => s.State.IsTerminal());
            if (batch.Segments.Count == 0)
            {
                _snapshot.History.Insert(0, batch);
                // 先摘掉 CurrentBatch 再收敛：否则这批的 jobs 文件仍算"被引用"，要等下次启动才删得掉
                _snapshot.CurrentBatch = null;
                ApplyRetentionLocked();
            }

            RecomputeLocked();
            _store.Save(_snapshot);
        }

        _store.AppendEvent("clear-finished", new { });
        Raise("已清理完成项（只影响队列展示，不删除任何媒体、sidecar 或报告）。");
        NotifyChanged();
    }

    private void ArchiveIfFinishedLocked()
    {
        var batch = _snapshot.CurrentBatch;
        if (batch is null) return;
        if (batch.HasActiveSegments()) return;

        _snapshot.History.Insert(0, batch);
        // 同上：先摘掉 CurrentBatch，再按"保留 30 个"收敛 jobs 文件
        _snapshot.CurrentBatch = null;
        ApplyRetentionLocked();
    }

    // ---------------- 调度 ----------------

    /// <summary>
    /// 组间顺序（V3.28.3 R16）：只重排"谁先当队首"，组内规则仍由 <see cref="PickGroup"/> 决定。
    /// 默认 video-first 把视频提到最前——它最慢，压在一堆图片后面时队列看起来像卡死；
    /// as-added 保持首次出现顺序。用稳定的 OrderBy，同类型内部顺序不变。
    /// </summary>
    internal static List<Segment> OrderPending(Batch batch, List<Segment> pending)
    {
        var policy = batch.Settings.OrderPolicy;
        if (!string.Equals(policy, "video-first", StringComparison.OrdinalIgnoreCase)) return pending;
        // 同类内再按预检结论排（V3.28.4）：先把 AMF 的段推上去，x265 的段排在后面。
        // 注意这只改变"谁先当队首"，不产生并发——派发线程一次只 await 一个组（见 WorkerIterationAsync），
        // 单 Worker 的前提是宁可不并行也不让两个编码任务争同一张卡/同一批 CPU。
        // 真要 AMF 与 x265 并行，必须另外设计 GPU/CPU 资源配额与调度，不能靠这里的顺序。
        // PlannedEncoder 为 null（没预检）时 EncoderRank 都给中间值，顺序与之前完全一致。
        return pending
            .OrderBy(s => KindRank(batch.KindOf(s)))
            .ThenBy(s => EncoderRank(s.PlannedEncoder))
            .ToList();
    }

    private static int EncoderRank(string? encoder) => encoder switch
    {
        "amf-hevc" => 0,
        "x265" => 2,
        _ => 1
    };

    private static int KindRank(MediaKind kind) => kind switch
    {
        MediaKind.Video => 0,
        MediaKind.Audio => 1,
        MediaKind.Image => 2,
        _ => 3
    };

    /// <summary>
    /// 本次派发要合成一组的段（V3.26.2）。混合批次里不同类型的段绝不能塞进同一个引擎调用：
    /// 一次 -InputListPath 只对应一个引擎脚本；跨卷（盘/UNC 共享）的段也不能合并，
    /// 否则引擎推导不出公共镜像根，整组启动即失败。所以只取"与队首同类型、同卷"的段。
    /// 图片段虽然一图一段，仍按同卷合并成一次调用：一次启动处理整批图片的批量语义不变，
    /// 但每张图各有自己的段，结果、失败与重试不再连坐（不受 -ChunkSize 影响——图片本来
    /// 就没有"每个文件起一个进程"的历史包袱，改成 ChunkSize=1 会让几百张图起几百个进程）。
    /// </summary>
    internal static List<Segment> PickGroup(Batch batch, IReadOnlyList<Segment> pending, int chunkSize)
    {
        var first = pending[0];
        var kind = batch.KindOf(first);
        var volume = SegmentVolume(first);
        var same = pending
            .Where(s => batch.KindOf(s) == kind && string.Equals(SegmentVolume(s), volume, StringComparison.OrdinalIgnoreCase))
            .ToList();
        if (kind == MediaKind.Image) return same;

        var take = chunkSize > 1 ? Math.Min(chunkSize, same.Count) : 1;
        return same.Take(take).ToList();
    }

    /// <summary>段所在的卷根（D:\ / \\server\share）；没有输入时为空串，只与同为空串的段合并。</summary>
    internal static string SegmentVolume(Segment segment)
    {
        foreach (var input in segment.Inputs)
        {
            if (string.IsNullOrWhiteSpace(input)) continue;
            try { return MediaKinds.VolumeKey(input); } catch { return ""; }
        }
        return "";
    }

    private async Task WorkerLoopAsync()
    {
        // 循环本身必须是"不死"的：序列化失败、事件处理器抛异常，都不能让派发线程消失。
        // 线程一消失，Start() 放行的信号就没人接，段永远停在 Running，界面上只看到"运行中"，
        // 而 IsWorkerRunning 还因为 _worker 非空一直返回 true（V3.29.7 前）。
        while (!_cts.IsCancellationRequested)
        {
            try
            {
                await WorkerIterationAsync().ConfigureAwait(false);
            }
            catch (OperationCanceledException) when (_cts.IsCancellationRequested)
            {
                break;
            }
            catch (Exception ex)
            {
                HandleWorkerLoopFault(ex);
                try { await Task.Delay(WorkerFaultBackoffMilliseconds, CancellationToken.None).ConfigureAwait(false); }
                catch { /* 退避本身被打断也要继续下一轮 */ }
            }
        }
    }

    /// <summary>循环出错后的退避：否则每 500ms 抛一次，事件文件会滚成雪球。</summary>
    private const int WorkerFaultBackoffMilliseconds = 2000;

    /// <summary>
    /// 派发线程抛异常后的收尾：留一条可检索的事件、把仍挂在 Running 的段标成中断、重算批次状态。
    /// 抽成 internal 便于自检直接注入异常验证，不必真的把线程打崩。
    /// </summary>
    internal void HandleWorkerLoopFault(Exception ex)
    {
        try
        {
            lock (_gate)
            {
                var group = _runningGroup;
                if (group is not null)
                {
                    foreach (var segment in group.Segments.Where(s => s.State == SegmentState.Running))
                    {
                        segment.State = SegmentState.Interrupted;
                        segment.FinishedUtc = DateTime.UtcNow;
                        segment.Message = "派发线程异常，未确认完成：" + ex.Message;
                    }
                    _runningGroup = null;
                }
                RecomputeLocked();
                SaveSnapshotSafe("worker-fault");
            }
        }
        catch { /* 收尾本身失败也要继续：事件与消息比状态更要紧 */ }

        try { _store.AppendEvent("worker-loop-error", new { error = ex.GetType().Name, message = ex.Message }); }
        catch { /* 事件写不进去不影响下一轮 */ }
        Raise($"派发线程异常：{ex.Message}；已记录并继续重试。");
        NotifyChanged();
    }

    private async Task WorkerIterationAsync()
    {
        RunGroup? group = null;
        Batch? batch = null;

        lock (_gate)
        {
            var current = _snapshot.CurrentBatch;
            if (!_paused && _released && current is not null && current.HasActiveSegments())
            {
                var pending = current.Segments.Where(s => s.State == SegmentState.Pending).ToList();
                if (pending.Count > 0)
                {
                    // R5：一次一个分组。ChunkSize=1 时就是 V3.24 的"每文件一个进程"；
                    // >1 时把同类型连续的 Pending 段合成一次 -InputListPath 调用，省掉每文件的启动开销。
                    var picked = PickGroup(current, OrderPending(current, pending), current.Settings.ChunkSize);
                    var jobId = Guid.NewGuid().ToString("N");
                    var progressPath = Path.Combine(_store.JobsDir, jobId + ".progress.jsonl");
                    var resultPath = Path.Combine(_store.JobsDir, jobId + ".result.json");
                    var cancelPath = Path.Combine(_store.JobsDir, jobId + ".cancel");

                    group = new RunGroup
                    {
                        Segments = picked,
                        JobId = jobId,
                        ProgressPath = progressPath,
                        ResultPath = resultPath,
                        CancelPath = cancelPath
                    };

                    foreach (var segment in picked)
                    {
                        segment.State = SegmentState.Running;
                        segment.StartedUtc = DateTime.UtcNow;
                        // 上一轮留下的等待/取消态不能带进新一遍：否则界面一开跑就显示"取消中"
                        segment.WaitingFor = null;
                        segment.LastProgressUtc = DateTime.UtcNow;
                        segment.CancelRequestedUtc = null;
                        segment.JobId = jobId;
                        segment.RunGroupId = picked.Count > 1 ? group.Id : null;
                        segment.ProgressPath = progressPath;
                        segment.ResultPath = resultPath;
                        segment.CancelPath = cancelPath;
                    }

                    _runningGroup = group;
                    batch = current;
                    RecomputeLocked();
                    SaveSnapshotSafe("worker-start");
                    _progressTerminalSeen = 0;
                    _lastProgressSaveUtc = DateTime.UtcNow;
                }
            }
        }

        if (group is null || batch is null)
        {
            try { await _signal.WaitAsync(TimeSpan.FromMilliseconds(500), _cts.Token).ConfigureAwait(false); }
            catch (OperationCanceledException) { return; }
            return;
        }

        _store.AppendEvent("segment-start", new
        {
            groupId = group.Id,
            jobId = group.JobId,
            inputs = group.Segments.SelectMany(s => s.Inputs).ToList()
        });

        EngineOutcome outcome;
        try
        {
            outcome = await _runner.RunAsync(batch, group, _ => OnGroupProgress(group), _cts.Token).ConfigureAwait(false);
        }
        catch (Exception ex)
        {
            outcome = new EngineOutcome { ExitCode = -1, Status = "failed", ResultMissing = true };
            Raise($"任务异常：{DescribeGroup(group)} — {ex.Message}");
        }

        lock (_gate)
        {
            try
            {
                ApplyGroupOutcomeLocked(group, outcome);
                // 失败原因与字节指标是"给人看"的两件事，统一在结果落定后补一次：
                // 引擎的 result.json 只给状态和路径，真正的原因在引擎日志尾部，产物大小得问文件系统。
                if (group.Segments.Any(s => s.State == SegmentState.Failed))
                {
                    FillFailureReasonsLocked(group, outcome.ErrorTail ?? EngineRunner.ReadErrorTail(outcome.LogPath));
                }
                HydrateMetricsLocked(group);
            }
            catch (Exception ex)
            {
                // 回填异常不能让段永远停在 Running：标成中断并留下原因，批次的锁随活动段重算。
                foreach (var segment in group.Segments.Where(s => s.State == SegmentState.Running))
                {
                    segment.State = SegmentState.Interrupted;
                    segment.FinishedUtc = DateTime.UtcNow;
                    segment.Message = ("回填引擎结果时异常：" + ex.Message + "；").TrimEnd('；');
                }
                Raise($"回填结果异常：{DescribeGroup(group)} — {ex.Message}");
            }
            if (ReferenceEquals(_runningGroup, group)) _runningGroup = null;
            RecomputeLocked();
            SaveSnapshotSafe("worker-finish");
        }

        _store.AppendEvent("segment-finish", new
        {
            groupId = group.Id,
            jobId = group.JobId,
            exitCode = outcome.ExitCode,
            status = outcome.Status,
            states = group.Segments.Select(s => s.State.ToString()).ToList()
        });

        Raise($"{DescribeGroup(group)} → {string.Join("/", group.Segments.Select(s => s.State.ToString()).Distinct())}（exit={outcome.ExitCode}）。");
        NotifyChanged();
    }

    internal static void ApplyGroupOutcomeLocked(RunGroup group, EngineOutcome outcome)
    {
        // V3.29.54（§4.6）：契约不兼容的整组结果一律不入账。哪怕 result 里带着 SUCCESS 的 files[]，
        // 也不按它落"完成"——字段口径都未必认得，产物也未必是这一版能续跑的东西。
        if (!string.IsNullOrWhiteSpace(outcome.ContractError))
        {
            MarkRejected(group.Segments, outcome, "引擎契约不兼容：");
            return;
        }

        // V3.29.55：主版本不同的派发在起进程前就被拒了，段要说"没跑过"，而不是"结果文件缺失"。
        if (!string.IsNullOrWhiteSpace(outcome.DispatchRefused))
        {
            MarkRejected(group.Segments, outcome, "");
            return;
        }

        // 引擎没给逐文件结果（V3.24 之前的引擎）且只有一个段：退回批次级判定，行为与旧版一致。
        // 但若这一段已经被 file-done 落了终态，就继续走下面的逐段逻辑，别让批次级判定把它覆盖掉。
        if (outcome.Files.Count == 0 && group.Segments.Count == 1 && !group.Segments[0].State.IsTerminal())
        {
            ApplyOutcomeLocked(group.Segments[0], outcome);
            return;
        }

        var byPath = new Dictionary<string, EngineFileResult>(StringComparer.OrdinalIgnoreCase);
        foreach (var file in outcome.Files)
        {
            var key = SafeFullPath(file.Path);
            if (key is null) continue;
            byPath[key] = file;
        }

        var cancelled = !outcome.Abandoned &&
                        (outcome.Killed ||
                         outcome.ExitCode == 90 ||
                         string.Equals(outcome.Status, "cancelled", StringComparison.OrdinalIgnoreCase));

        foreach (var segment in group.Segments)
        {
            segment.FinishedUtc ??= DateTime.UtcNow;
            segment.ExitCode = outcome.ExitCode;
            segment.EngineStatus = outcome.Status;
            segment.RunId = outcome.RunId;
            segment.ManifestPath = outcome.ManifestPath;

            EngineFileResult? file = null;
            foreach (var input in segment.Inputs)
            {
                var key = SafeFullPath(input);
                if (key is not null && byPath.TryGetValue(key, out var hit)) { file = hit; break; }
            }

            // 引擎在运行中已经用 file-done 给出结局的段（V3.27.0）：result.json 缺失时
            // 不能再按"没跑过"改判 Failed/Interrupted。已经完成/失败的文件是真结局。
            var earlyDone = segment.State.IsTerminal() && segment.State != SegmentState.Cancelled;

            var note = new StringBuilder();
            if (outcome.Abandoned) note.Append("强杀后进程仍未退出，已放弃等待（可能有残留进程与临时文件）；");
            else if (outcome.Killed) note.Append("取消超时，进程树已终止；");
            if (outcome.ResultMissing)
            {
                note.Append("result.json 缺失；");
                if (!string.IsNullOrWhiteSpace(outcome.ErrorTail)) note.Append($"引擎报错：{outcome.ErrorTail}；");
            }
            if (outcome.LogPath is not null) note.Append($"日志 {outcome.LogPath}");

            if (file is not null)
            {
                segment.OutputPath = file.Output;
                segment.SkipReason = file.SkipReason;
                // 逐文件 status 才是"跳过/完成"的机器口径（V3.26.1）；reason 只做展示。
                segment.FileStatus = file.Status;
                segment.ValidationLevel = file.ValidationLevel;
                var detail = new StringBuilder();
                if (!string.IsNullOrWhiteSpace(file.Status)) detail.Append($"引擎状态={file.Status}；");
                if (!string.IsNullOrWhiteSpace(file.SkipReason)) detail.Append($"原因={file.SkipReason}；");
                if (!string.IsNullOrWhiteSpace(file.ValidationLevel)) detail.Append($"验证={file.ValidationLevel}；");
                segment.Message = (detail.ToString() + note).TrimEnd('；');
                segment.State = ClassifyFileStatus(file.Status);
            }
            else if (earlyDone)
            {
                segment.Message = ("逐文件事件已给出结局，保留该状态；" + note).TrimEnd('；');
            }
            else if (outcome.Abandoned)
            {
                // 强杀没生效：不能记 Cancelled（会让人以为"已按要求停掉"），也不能记 Failed（引擎没说失败）。
                segment.Message = ("取消后进程未能终止，状态未确认；" + note).TrimEnd('；');
                segment.State = SegmentState.Interrupted;
            }
            else if (cancelled)
            {
                segment.Message = ("分组在处理到该文件之前被取消；" + note).TrimEnd('；');
                segment.State = SegmentState.Cancelled;
            }
            else
            {
                segment.Message = ("引擎结果里没有该文件的记录；" + note).TrimEnd('；');
                segment.State = SegmentState.Failed;
            }
        }
    }

    /// <summary>把引擎的逐文件状态映射成段状态。口径与引擎自己的统计一致：
    /// SUCCESS/COMPLETED/PLANNED 视为完成；普通 SKIPPED_* 视为 Skipped；
    /// FAILED 与四种"需人工处理"的 SKIPPED_*（INVALID/STALE/UNTRACKED_EXISTING、LOCKED）视为失败。</summary>
    internal static SegmentState ClassifyFileStatus(string status)
    {
        var s = (status ?? "").Trim().ToUpperInvariant();
        if (s is "SUCCESS" or "COMPLETED" or "PLANNED") return SegmentState.Completed;
        if (s is "SKIPPED_INVALID_EXISTING" or "SKIPPED_STALE_EXISTING" or "SKIPPED_UNTRACKED_EXISTING" or "SKIPPED_LOCKED") return SegmentState.Failed;
        if (s.StartsWith("SKIPPED")) return SegmentState.Skipped;
        return SegmentState.Failed;
    }

    private static string? SafeFullPath(string? path)
    {
        if (string.IsNullOrWhiteSpace(path)) return null;
        try { return Path.GetFullPath(path); }
        catch { return null; }
    }

    /// <summary>失败段补一行"能看懂的原因"：优先引擎给的 skipReason，其次日志尾部，最后才是拼接出来的 Message。</summary>
    private static void FillFailureReasonsLocked(RunGroup group, string? engineTail)
    {
        foreach (var segment in group.Segments.Where(s => s.State == SegmentState.Failed))
        {
            var reason = new[] { segment.SkipReason, segment.FailureReason, engineTail, segment.Message }
                .FirstOrDefault(v => !string.IsNullOrWhiteSpace(v));
            segment.FailureReason = reason?.Trim();
        }
    }

    /// <summary>
    /// 补齐源/产物字节数。进度行里的 outputBytes 是编码中的临时文件大小，发布后不一定等于最终产物，
    /// 所以完成的段一律以磁盘上的真实产物为准；读不到就保持原值（宁可没比率，也不报一个错数字）。
    /// </summary>
    private static void HydrateMetricsLocked(RunGroup group)
    {
        foreach (var segment in group.Segments)
        {
            if (segment.State is not (SegmentState.Completed or SegmentState.Skipped)) continue;
            if (segment.SourceBytes is null or <= 0 && segment.Inputs.Count == 1)
            {
                segment.SourceBytes = TryFileLength(segment.Inputs[0]);
            }
            if (segment.OutputBytes is null or <= 0 && !string.IsNullOrWhiteSpace(segment.OutputPath))
            {
                segment.OutputBytes = TryFileLength(segment.OutputPath);
            }
        }
    }

    private static long? TryFileLength(string path)
    {
        try
        {
            var info = new FileInfo(path);
            return info.Exists ? info.Length : null;
        }
        catch
        {
            return null;
        }
    }

    /// <summary>
    /// 结果不予采信（V3.29.54 起用于契约不兼容，V3.29.55 起也用于"派发被拒"）：整组判失败并写明原因。
    /// 不保留引擎给的 Outcome/SkipReason——那份结果本身就不被承认，照抄只会误导。
    /// </summary>
    private static void MarkRejected(IEnumerable<Segment> segments, EngineOutcome outcome, string prefix)
    {
        var reason = outcome.ContractError ?? outcome.DispatchRefused;
        foreach (var segment in segments)
        {
            segment.FinishedUtc ??= DateTime.UtcNow;
            segment.ExitCode = outcome.ExitCode;
            segment.EngineStatus = outcome.Status;
            segment.RunId = outcome.RunId;
            segment.State = SegmentState.Failed;
            segment.FailureReason = reason;
            segment.Message = (prefix + reason
                + (outcome.LogPath is null ? "" : $"（日志 {outcome.LogPath}）")).TrimEnd('；');
        }
    }

    private static void ApplyOutcomeLocked(Segment segment, EngineOutcome outcome)
    {
        if (!string.IsNullOrWhiteSpace(outcome.ContractError))
        {
            MarkRejected(new[] { segment }, outcome, "引擎契约不兼容：");
            return;
        }

        if (!string.IsNullOrWhiteSpace(outcome.DispatchRefused))
        {
            MarkRejected(new[] { segment }, outcome, "");
            return;
        }

        segment.FinishedUtc = DateTime.UtcNow;
        segment.ExitCode = outcome.ExitCode;
        segment.EngineStatus = outcome.Status;
        // 单段组退回批次级判定：批次 status 就是这一段的 status（图片引擎没有 files[]）。
        segment.FileStatus = outcome.Status;
        segment.OutputPath = outcome.Output;
        segment.SkipReason = outcome.SkipReason;
        segment.ManifestPath = outcome.ManifestPath;
        segment.ValidationLevel = outcome.ValidationLevel;
        segment.RunId = outcome.RunId;

        var note = new StringBuilder();
        if (outcome.Abandoned) note.Append("强杀后进程仍未退出，已放弃等待（可能有残留进程与临时文件）；");
        else if (outcome.Killed) note.Append("取消超时，进程树已终止；");
        if (outcome.ResultMissing) note.Append("result.json 缺失；");
        if (!string.IsNullOrWhiteSpace(outcome.SkipReason)) note.Append($"skipReason={outcome.SkipReason}；");
        if (!string.IsNullOrWhiteSpace(outcome.ValidationLevel)) note.Append($"验证={outcome.ValidationLevel}；");
        if (outcome.LogPath is not null) note.Append($"日志 {outcome.LogPath}");
        segment.Message = note.ToString().TrimEnd('；');

        segment.State = outcome.Abandoned
            ? SegmentState.Interrupted
            : outcome.Killed
                ? SegmentState.Cancelled
                : outcome.ExitCode == 90 || string.Equals(outcome.Status, "cancelled", StringComparison.OrdinalIgnoreCase)
                    ? SegmentState.Cancelled
                    : outcome.ExitCode == 0
                        ? SegmentState.Completed
                        : SegmentState.Failed;
    }

    /// <summary>
    /// 快照落盘重试：只对 IO/权限这类瞬时错误退避重试，4 次仍失败就回报一次，
    /// 主流程继续（内存状态还在，下次变更会再试）。抽成纯函数便于故障注入自检。
    /// </summary>
    internal static bool TrySaveWithRetry(Action save, Action<Exception> onFinalFailure)
    {
        for (var attempt = 1; attempt <= 4; attempt++)
        {
            try
            {
                save();
                return true;
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                if (attempt < 4)
                {
                    Thread.Sleep(50 * attempt);
                    continue;
                }
                onFinalFailure(ex);
                return false;
            }
        }
        return false;
    }

    /// <summary>
    /// 进度回调里的落盘必须永不外泄：EngineRunner.ReadProgress 把 onProgress 放在 try 里，
    /// 回调一旦抛出它就返回旧 offset，同一段 progress 会被无限重放、进度解析永久停在那儿，
    /// 后续的 file-done 再也读不到。改动前这个回调是空 lambda，不可能抛；现在它会落盘，
    /// 所以任何异常（序列化、事件处理器、已释放的 store）都要在这里吞掉并留一条事件。
    /// 抽成 internal static 便于自检直接灌异常验证。
    /// </summary>
    internal static void RunProgressSave(Action save, Action<Exception> onFailure)
    {
        try
        {
            save();
        }
        catch (Exception ex)
        {
            try { onFailure(ex); } catch { /* 记录失败同样不能影响编码 */ }
        }
    }

    private void SaveSnapshotSafe(string context)
    {
        TrySaveSnapshot(context);
    }

    /// <summary>保存快照并返回是否真的落盘：调用方（逐文件进度）要据此决定能不能推进"已落盘"计数。</summary>
    private bool TrySaveSnapshot(string context)
    {
        return TrySaveWithRetry(() => _store.Save(_snapshot), ex =>
        {
            try { _store.AppendEvent("snapshot-save-failed", new { context, error = ex.Message }); } catch { /* 事件写失败不影响主流程 */ }
            Raise($"队列状态保存失败（{context}）：{ex.Message}；将继续尝试，下次状态变化时重试。");
        });
    }

    /// <summary>
    /// 引擎逐文件进度的落盘入口：组里有段进了终态（file-done）就把快照写下去，不等 worker-finish。
    /// 进度本身由 EngineRunner 在锁外应用到段上——只改显示字段、不改结构，所以不持锁也不会崩；
    /// 这里只负责把结果持久化，让中途崩溃或掉电后已完成的文件不被记成中断。
    /// </summary>
    private void OnGroupProgress(RunGroup group)
    {
        var terminal = 0;
        foreach (var segment in group.Segments)
        {
            if (segment.State.IsTerminal()) terminal++;
        }
        if (terminal <= _progressTerminalSeen) return;

        var now = DateTime.UtcNow;
        if ((now - _lastProgressSaveUtc).TotalSeconds < ProgressSaveThrottleSeconds) return;

        var saved = false;
        RunProgressSave(
            () => { lock (_gate) { saved = TrySaveSnapshot("file-done"); } },
            ex =>
            {
                try { _store.AppendEvent("progress-save-failed", new { error = ex.Message }); }
                catch { /* 事件写失败同样不能让进度解析停住 */ }
            });
        // 只有真落盘才推进计数与节流窗口：保存失败还往前推，除非下一次状态变更或线程结束，
        // 这批已完成的文件就再也不会重试保存（V3.29.7 前）。
        if (saved)
        {
            _progressTerminalSeen = terminal;
            _lastProgressSaveUtc = now;
        }
    }

    private void RecomputeLocked()
    {
        var batch = _snapshot.CurrentBatch;
        if (batch is null)
        {
            _snapshot.LockedMediaKind = MediaKind.None;
            return;
        }

        var anyRunning = batch.Segments.Any(s => s.State == SegmentState.Running);
        var anyPending = batch.Segments.Any(s => s.State == SegmentState.Pending);

        // 已取消的批次必须保持"已取消"：CancelBatch 之后这里曾经把它改回 Running，等最后一段
        // 跑完又变成 Completed，历史里显示"已完成"，用户会以为整批都压完了。
        if (batch.State == BatchState.Cancelled)
        {
            // 状态不改，只更新锁
        }
        else if (anyRunning || anyPending)
        {
            batch.State = _paused ? BatchState.Paused : (anyRunning ? BatchState.Running : BatchState.Idle);
        }
        else
        {
            batch.State = BatchState.Completed;
        }

        // R1/R5：批次全部终态即释放类型锁，队列回到 Idle，可切换媒体类型
        _snapshot.LockedMediaKind = batch.HasActiveSegments() ? batch.MediaKind : MediaKind.None;
    }

    private void Raise(string message)
    {
        try { Message?.Invoke(message); } catch { /* UI 异常不影响队列 */ }
    }

    /// <summary>
    /// 状态变化的统一通知口。事件处理器是前端代码，抛异常不能让入队、派发、保存一起失败，
    /// 更不能把派发线程打死（Raise 一直是这么防的，Changed 以前没有）。
    /// </summary>
    private void NotifyChanged()
    {
        try { Changed?.Invoke(); } catch { /* UI 异常不影响队列 */ }
    }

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
