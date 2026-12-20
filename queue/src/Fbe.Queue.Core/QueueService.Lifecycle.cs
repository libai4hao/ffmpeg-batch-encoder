namespace Fbe.Queue.Core;

public sealed partial class QueueService
{
    /// <summary>按 ID 找批次：当前批次优先，其次历史（历史里存的是同一批对象的引用，改它就等于改快照）。</summary>
    private Batch? FindBatchByIdLocked(string batchId)
    {
        if (_snapshot.CurrentBatch is { } current && string.Equals(current.Id, batchId, StringComparison.Ordinal))
        {
            return current;
        }

        foreach (var batch in _snapshot.History)
        {
            if (string.Equals(batch.Id, batchId, StringComparison.Ordinal)) return batch;
        }

        return null;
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
        var reportBatchId = "";
        var reportReady = false;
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
            reportBatchId = batch.Id;
            reportReady = !batch.HasActiveSegments();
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
        if (reportReady) TryWriteRunReportBestEffort(reportBatchId);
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

}
