namespace Fbe.Queue.Core;

public sealed partial class QueueService
{
    /// <summary>
    /// 批次开跑时确认采样器在跑：CSV 按批次落到 <c>&lt;日志&gt;\gpu-samples\&lt;批次Id&gt;</c>，
    /// 或者用户用 <c>--gpu-sample-dir</c> 指定的目录。起不来只记一句，不改批次状态。
    /// </summary>
    private void StartGpuSampler(Batch batch)
    {
        _runner.QueueGpuSamplerActive = false;
        if (!_gpuSampler.Options.Enabled) return;
        // V3.29.132（P2-3）：同一时间只保留一个 GPU 采集来源。节流/降档必须由引擎自己采样，
        // 否则队列侧采样器与引擎侧会同时枚举 \GPU Engine(*)；这种批次跳过队列采样并提示。
        if (BatchSettingsEngineAdapter.RequiresEngineGpuControlSampling(batch.Settings))
        {
            Raise("本批启用引擎侧 GPU 限载/降档采样，跳过队列侧 --gpu-sample 采样（避免双份枚举 \\GPU Engine(*)）；本批 GPU 数据见引擎日志与 summary。");
            return;
        }

        string dir;
        if (string.IsNullOrWhiteSpace(_gpuSampler.Options.OutputDirectory))
        {
            dir = Path.Combine(_runner.LogDir, "gpu-samples", batch.Id);
        }
        else
        {
            dir = _gpuSampler.Options.OutputDirectory!;
        }

        try
        {
            if (!_gpuSampler.EnsureStarted(_runner.RepoRoot, _runner.PwshPath, _runner.LogDir, dir))
            {
                if (_gpuSampler.State is "script-missing" or "unsupported-platform" or "start-failed")
                {
                    Raise($"GPU 采样没起来（{_gpuSampler.State}：{_gpuSampler.Detail}）；编码照常，本批没有采样 CSV。");
                }
            }
            // V3.29.121：会话归属在这一刻钉住。之后不管 CurrentBatch 怎么换（追加任务、归档旧批），
            // 停止采样时都按这个 ID 回填，而不是按"停止那一刻的当前批次"。
            _gpuSampleBatchId = _gpuSampler.HasActiveSession ? batch.Id : null;
            _runner.QueueGpuSamplerActive = _gpuSampler.HasActiveSession;
            if (_runner.QueueGpuSamplerActive && BatchSettingsEngineAdapter.IsPureGpuObserve(batch.Settings))
            {
                Raise("队列侧 GPU 采样已开启，本批引擎侧不再派发 -GpuUtilObserve（同一时间只保留一个采集来源）。");
            }
        }
        catch (Exception ex)
        {
            // 旁路的任何异常都必须留在这里：引擎已经要开跑了，不能被采样拖住。
            Raise($"GPU 采样异常（{ex.GetType().Name}: {ex.Message}）；编码照常。");
        }
    }

    /// <summary>
    /// 停采样器并把成绩单回填到它所属的批次（V3.29.116，V3.29.121 起按批次 ID 回填）。
    /// 采样器是优雅收尾的（哨兵文件），所以 summary 读得到；读不到就什么都不改，只当这次没采样数据。
    /// 回填失败、保存失败都不影响队列——这是旁路。
    /// </summary>
    private void StopGpuSampler(string reason)
    {
        _runner.QueueGpuSamplerActive = false;
        var wasActive = _gpuSampler.HasActiveSession;
        // 归属批次在开跑时就定了（见 StartGpuSampler）。这里先取走再停：停止最多要等十几秒，
        // 期间 CurrentBatch 完全可能已经换成新批次——那正是不能回填到"当前批次"的原因。
        var batchId = _gpuSampleBatchId;
        GpuSamplerReport? report;
        try { report = _gpuSampler.Stop(reason); }
        catch (Exception ex)
        {
            _gpuSampleBatchId = null;
            Raise($"GPU 采样收尾异常（不影响编码）：{ex.GetType().Name}: {ex.Message}");
            return;
        }
        _gpuSampleBatchId = null;

        if (report is null)
        {
            // 停得太早（首拍还没落地）、采样器被强杀、或这轮根本没起来：一句话说清，不装成功。
            // 没有活动会话时（批次已收工后的 Shutdown 兜底）不再重复提示，也不回填任何旧数据。
            if (wasActive && _gpuSampler.State == "stopped" && _gpuSampler.OutputDirectory is { } dir)
            {
                Raise($"GPU 采样：这次没读到 summary（{reason}），CSV 见 {dir}");
            }
            return;
        }

        var backfilled = false;
        string? detail = null;
        try
        {
            backfilled = BackfillGpuSample(batchId, GpuSampleSummary.FromReport(report), out detail);
        }
        catch (Exception ex)
        {
            // 回填是旁路：写快照炸了也不能把停止流程带走。
            detail = ex.GetType().Name + ": " + ex.Message;
        }
        if (backfilled) NotifyChanged();
        else if (detail is not null) Raise($"GPU 采样：成绩单没有回填（{detail}）。");

        var text = report.Describe();
        if (text is not null) Raise($"GPU 采样：{text}");
    }

    /// <summary>
    /// 把成绩单写回它所属的批次（V3.29.121）。当前批次与历史批次都按 ID 找，找不到就不写。
    /// 停止采样期间用户追加任务会先把已完成批次归档进历史、再建新的当前批次；
    /// 如果这里退回"取当前批次"，旧批次的统计就会污染新批次的历史记录。
    /// </summary>
    internal bool BackfillGpuSample(string? batchId, GpuSampleSummary summary, out string? detail)
    {
        lock (_gate)
        {
            if (string.IsNullOrEmpty(batchId))
            {
                detail = "没有登记采样所属的批次";
                return false;
            }

            var batch = FindBatchByIdLocked(batchId);
            if (batch is null)
            {
                detail = $"找不到批次 {batchId}（可能已被保留策略淘汰）";
                return false;
            }

            batch.GpuSample = summary;
            SaveSnapshotSafe("gpu-sample");
            detail = null;
            return true;
        }
    }
}
