namespace Fbe.Queue.Core;

/// <summary>
/// 队列侧的 RunReport / Review Bundle 入口（V3.29.127 Phase 3）：
/// 批次自然收工（Worker 收尾或整批取消）时自动生成复盘报告；界面/CLI 也可按批次前缀或当前批次按需重生成与导出复盘包。
/// </summary>
public sealed partial class QueueService
{
    /// <summary>报告 environment.json 里的队列版本；由前端（Program）设置，未设置时退回仓库 VERSION.txt 或 dev。</summary>
    public string? AppVersion { get; set; }

    /// <summary>
    /// 生成指定批次（支持 Id 前缀；空 = 当前批次，否则最近一个历史批次）的运行报告。
    /// 返回报告目录与落盘文件列表；不抛异常，失败放在 <see cref="RunReportResult.Error"/>。
    /// </summary>
    public RunReportResult GenerateReport(string? batchId = null, string? reportRoot = null, bool probeEngines = true)
    {
        string queueId;
        Batch? clone = null;
        string? resolvedRoot = reportRoot;
        string resolvedLocation = "central";
        lock (_gate)
        {
            var batch = ResolveReportBatchLocked(batchId);
            if (batch is not null) clone = batch.DeepClone();
            queueId = _snapshot.QueueId;
            if (string.IsNullOrWhiteSpace(reportRoot))
            {
                // V3.29.129：未显式指定报告根时沿用持久化报告位置配置（report-location.json）。
                var (mode, root, _) = RunReportPaths.Resolve(_store.StateDir);
                resolvedRoot = root;
                resolvedLocation = mode;
            }
            else
            {
                resolvedLocation = "custom";
            }
        }
        if (clone is null)
        {
            return new RunReportResult
            {
                Ok = false,
                Error = string.IsNullOrWhiteSpace(batchId) ? "当前没有批次可生成报告" : $"找不到批次：{batchId}"
            };
        }

        var options = new RunReportOptions
        {
            ReportRoot = resolvedRoot,
            ReportLocation = resolvedLocation,
            QueueId = queueId,
            AppVersion = ResolveReportAppVersion(),
            LogDirectory = _runner.LogDir,
            EventsPath = _store.EventsPath,
            JobsDirectory = _store.JobsDir,
            StateDirectory = _store.StateDir,
            ProbeEngines = probeEngines
        };
        return RunReportWriter.Write(new QueueSnapshot { QueueId = queueId }, clone, options);
    }

    /// <summary>导出指定批次的 Review Bundle；默认先重生成报告，默认落 &lt;报告目录&gt;\review-bundle-&lt;RunId&gt;.zip。</summary>
    public ReviewBundleResult ExportReviewBundle(string? batchId = null, string? outputZipPath = null,
        bool sanitizePaths = false, string? reportRoot = null)
    {
        var report = GenerateReport(batchId, reportRoot);
        if (!report.Ok)
        {
            return new ReviewBundleResult { Ok = false, Error = report.Error };
        }
        var zip = string.IsNullOrWhiteSpace(outputZipPath)
            ? Path.Combine(report.ReportDirectory, "review-bundle-" + RunReportPaths.SafeRunId(report.RunId) + ".zip")
            : outputZipPath!;
        return ReviewBundleExporter.Export(report.ReportDirectory, zip, sanitizePaths);
    }

    /// <summary>Worker 收尾/整批取消时后台生成报告；任何异常只记事件，不影响队列主流程。</summary>
    internal void TryWriteRunReportBestEffort(string batchId)
    {
        // V3.29.129：报告要读日志、探测引擎版本（最坏 3s）并落盘，不在 worker / UI 线程上同步做，
        // 丢到线程池后立刻返回；异常仍只记 run-report-failed 事件。
        _ = Task.Run(() => WriteRunReportBestEffortNow(batchId));
    }

    private void WriteRunReportBestEffortNow(string batchId)
    {
        try
        {
            var result = GenerateReport(batchId, null, probeEngines: true);
            if (!result.Ok)
            {
                _store.AppendEvent("run-report-failed", new { batchId, error = result.Error });
            }
        }
        catch (Exception ex)
        {
            try { _store.AppendEvent("run-report-failed", new { batchId, error = ex.GetType().Name + ": " + ex.Message }); }
            catch { /* 事件写失败不影响主流程 */ }
        }
    }

    private Batch? ResolveReportBatchLocked(string? batchId)
    {
        if (string.IsNullOrWhiteSpace(batchId))
        {
            return _snapshot.CurrentBatch ?? _snapshot.History.FirstOrDefault();
        }
        var key = batchId.Trim();
        if (_snapshot.CurrentBatch is { } current && current.Id.StartsWith(key, StringComparison.OrdinalIgnoreCase))
        {
            return current;
        }
        return _snapshot.History.FirstOrDefault(b => b.Id.StartsWith(key, StringComparison.OrdinalIgnoreCase));
    }

    private string ResolveReportAppVersion()
    {
        if (!string.IsNullOrWhiteSpace(AppVersion)) return AppVersion!;
        var repoVersion = PackVersion.ReadRepoVersion(_runner.RepoRoot);
        return string.IsNullOrWhiteSpace(repoVersion) ? "dev" : "V" + repoVersion;
    }
}