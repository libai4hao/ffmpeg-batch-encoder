namespace Fbe.Queue.Core;

public sealed partial class QueueService
{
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
    /// V3.29.126（评估 3.4）：进度字段的应用与这里读段状态都在同一把 _gate 内（EngineRunner.RunAsync
    /// 的 progressSync 包住整批进度应用 + 本回调），不再有"worker 线程锁外写显示字段"。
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
}
