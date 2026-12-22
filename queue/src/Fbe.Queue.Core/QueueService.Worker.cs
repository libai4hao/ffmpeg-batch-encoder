namespace Fbe.Queue.Core;

public sealed partial class QueueService
{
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

        // V3.29.115：开跑才起采样（批次可能被暂停/取消，空转的采样只有噪音）。
        // 一次运行一个采样器：已开就什么都不做，换批次才会换目录。
        StartGpuSampler(batch);

        EngineOutcome outcome;
        try
        {
            outcome = await _runner.RunAsync(batch, group, _ => OnGroupProgress(group), _cts.Token, work => { lock (_gate) work(); }).ConfigureAwait(false);
        }
        catch (Exception ex)
        {
            outcome = new EngineOutcome { ExitCode = -1, Status = "failed", ResultMissing = true };
            Raise($"任务异常：{DescribeGroup(group)} — {ex.Message}");
        }

        var batchDone = false;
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
            // 整批没有活动段了：这一批的采样到此为止。下一次派发会重新起一个（可能换个批次、换个目录）。
            batchDone = !batch.HasActiveSegments();
        }

        if (batchDone) StopGpuSampler("batch-done");

        _store.AppendEvent("segment-finish", new
        {
            groupId = group.Id,
            jobId = group.JobId,
            exitCode = outcome.ExitCode,
            status = outcome.Status,
            states = group.Segments.Select(s => s.State.ToString()).ToList()
        });

        // V3.29.127 Phase 3；V3.29.128 移到 segment-finish 之后：自动报告要能包含本批最后一条队列事件。
        // 整批收工（含 GPU 成绩回填之后）自动落一份 RunReport；失败只记事件，不回滚编码结果。
        if (batchDone) TryWriteRunReportBestEffort(batch.Id);

        Raise($"{DescribeGroup(group)} → {string.Join("/", group.Segments.Select(s => s.State.ToString()).Distinct())}（exit={outcome.ExitCode}）。");
        NotifyChanged();
    }
}
