using System.Diagnostics;
using System.Globalization;
using System.IO.Compression;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

namespace Fbe.Queue.Core;

/// <summary>
/// RunReport 生成参数（V3.29.127 Phase 3）。报告根默认是状态目录的同级 Reports
/// （默认状态目录 %LOCALAPPDATA%\FFmpegBatchEncoder\queue → %LOCALAPPDATA%\FFmpegBatchEncoder\Reports），
/// 可用 <see cref="ReportRoot"/> 覆盖；测试可关闭外部工具探测并用 <see cref="EngineVersions"/> 注入。
/// </summary>
public sealed class RunReportOptions
{
    public string? ReportRoot { get; set; }
    /// <summary>报告位置模式："central"（默认）/ "source-root"（中央报告 + 源根副本）/ "custom"。</summary>
    public string ReportLocation { get; set; } = "central";
    public string? QueueId { get; set; }
    public string? AppVersion { get; set; }
    public string? LogDirectory { get; set; }
    public string? EventsPath { get; set; }
    public string? JobsDirectory { get; set; }
    public string? StateDirectory { get; set; }
    public bool ProbeEngines { get; set; } = true;
    public IReadOnlyList<EngineVersionInfo>? EngineVersions { get; set; }
}

public sealed class EngineVersionInfo
{
    public string Name { get; set; } = "";
    public string? Version { get; set; }
    public string? Path { get; set; }
    public string Source { get; set; } = "";
}

public sealed class RunReportResult
{
    public bool Ok { get; set; }
    public string? Error { get; set; }
    public string RunId { get; set; } = "";
    public string ReportDirectory { get; set; } = "";
    public List<string> Files { get; set; } = new();
    public List<string> Warnings { get; set; } = new();
}

public static class RunReportPaths
{
    /// <summary>默认报告根：状态目录的兄弟目录 Reports；状态默认值正好落在 %LOCALAPPDATA%\FFmpegBatchEncoder\Reports。</summary>
    public static string ResolveRoot(string stateDir, string? explicitRoot = null)
    {
        if (!string.IsNullOrWhiteSpace(explicitRoot)) return Path.GetFullPath(explicitRoot);
        var state = Path.GetFullPath(stateDir).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        var parent = Directory.GetParent(state)?.FullName;
        return Path.Combine(parent ?? state, "Reports");
    }

    public static string SafeRunId(string? runId)
    {
        var text = (runId ?? "").Trim();
        if (text.Length == 0) return "run";
        var builder = new StringBuilder(text.Length);
        foreach (var c in text)
        {
            builder.Append(char.IsLetterOrDigit(c) || c is '-' or '_' or '.' ? c : '_');
        }
        var safe = builder.ToString().Trim().TrimEnd('.', ' ');
        // V3.29.129：只保留字母数字/-/_/.，但 "." 与 ".." 仍能穿过 —— 拼进报告根就会跳到上级目录。
        return safe.Length == 0 || safe is "." or ".." ? "run" : safe;
    }

    /// <summary>规范化报告位置模式；无法识别返回 null。</summary>
    public static string? NormalizeLocation(string? value)
    {
        var text = (value ?? "").Trim().ToLowerInvariant().Replace('_', '-');
        return text switch
        {
            "" => null,
            "central" or "default" => "central",
            "sourceroot" or "source-root" => "source-root",
            "custom" => "custom",
            _ => null
        };
    }

    /// <summary>持久化的报告位置配置（V3.29.129，存 &lt;stateDir&gt;\report-location.json，不动 queue-v1.json）。</summary>
    public sealed class ReportLocationConfig
    {
        public string ReportLocation { get; set; } = "central";
        public string ReportDirectory { get; set; } = "";
    }

    private static readonly JsonSerializerOptions ConfigJson = new()
    {
        WriteIndented = true,
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        PropertyNameCaseInsensitive = true,
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
    };

    public static string ConfigPath(string stateDir) => Path.Combine(Path.GetFullPath(stateDir), "report-location.json");

    public static ReportLocationConfig LoadConfig(string stateDir)
    {
        try
        {
            var path = ConfigPath(stateDir);
            if (!File.Exists(path)) return new ReportLocationConfig();
            var cfg = JsonSerializer.Deserialize<ReportLocationConfig>(File.ReadAllText(path, Encoding.UTF8), ConfigJson)
                ?? new ReportLocationConfig();
            cfg.ReportLocation = NormalizeLocation(cfg.ReportLocation) ?? "central";
            return cfg;
        }
        catch
        {
            return new ReportLocationConfig();
        }
    }

    public static void SaveConfig(string stateDir, string mode, string directory)
    {
        Directory.CreateDirectory(Path.GetFullPath(stateDir));
        var path = ConfigPath(stateDir);
        var tmp = path + ".tmp";
        var json = JsonSerializer.Serialize(new ReportLocationConfig { ReportLocation = mode, ReportDirectory = directory }, ConfigJson);
        File.WriteAllText(tmp, json, new UTF8Encoding(false));
        File.Move(tmp, path, overwrite: true);
    }

    /// <summary>
    /// 解析生效的报告位置（V3.29.129）：CLI 显式参数 &gt; 持久化配置 &gt; central。
    /// 返回的 Root 永远是中央报告根（source-root 也先写中央，再往源根拷副本）。
    /// </summary>
    public static (string Mode, string Root, string? Warning) Resolve(string stateDir,
        string? cliLocation = null, string? cliReportDir = null)
    {
        var persisted = LoadConfig(stateDir);
        var mode = NormalizeLocation(cliLocation);
        if (mode is null && !string.IsNullOrWhiteSpace(cliReportDir)) mode = "custom";
        mode ??= persisted.ReportLocation;
        var central = ResolveRoot(stateDir);
        if (mode == "custom")
        {
            var custom = !string.IsNullOrWhiteSpace(cliReportDir) ? cliReportDir : persisted.ReportDirectory;
            if (!string.IsNullOrWhiteSpace(custom))
            {
                try { return ("custom", Path.GetFullPath(custom!), null); }
                catch (Exception ex) { return ("central", central, $"自定义报告目录无效（{ex.Message}），已回退默认 Central"); }
            }
            return ("central", central, "reportLocation=custom 但没有设置 reportDir，已回退默认 Central");
        }
        return (mode, central, null);
    }

    public static string ReportDirectory(string root, string runId) =>
        Path.Combine(Path.GetFullPath(root), SafeRunId(runId));
}

/// <summary>
/// 批次复盘报告生成器（V3.29.127 Phase 3，评估报告 RunReport / Review Bundle / 配置快照）。
/// 每个批次（RunId = 批次 Id，失联的引擎 runId 逐行记在 jobs.csv）生成
/// run-summary.json / run-summary.md / jobs.csv / events.jsonl / environment.json /
/// settings-snapshot.json / engine-versions.json 及 logs/、manifests/ 副本。
/// 纯文件生成，不碰媒体文件；任何一步失败都不影响队列主流程。
/// </summary>
public static class RunReportWriter
{
    public static readonly string[] CsvColumns =
    {
        "RunId", "QueueId", "JobId", "Attempt", "MediaKind", "SourcePath", "OutputPath",
        "SourceBytes", "OutputBytes", "SavedBytes", "ReductionPercent", "CompressionRatio",
        "SourceFormat", "OutputFormat", "Width", "Height", "DurationSeconds", "FrameRate",
        "Profile", "RequestedEncoder", "ActualEncoder", "RateControl", "QualityTarget", "QpI", "QpP",
        "Preset", "TargetFormat", "OutputMode", "ReportLocation",
        "EstimatedSeconds", "ActualSeconds", "EstimateErrorPercent", "EstimatedOutputBytes",
        "ActualFps", "RealtimeFactor", "ValidationLevel", "Status", "SkipReason", "ErrorCode",
        "StartedUtc", "CompletedUtc", "EngineVersion", "ConfigurationSignature", "ManifestPath", "LogPath"
    };

    private static readonly JsonSerializerOptions PrettyJson = new()
    {
        WriteIndented = true,
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        DefaultIgnoreCondition = System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull
    };

    private static readonly JsonSerializerOptions CompactJson = new()
    {
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
        DefaultIgnoreCondition = System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull
    };

    public static RunReportResult Write(QueueSnapshot snapshot, Batch batch, RunReportOptions? options = null)
    {
        options ??= new RunReportOptions();
        var cloned = batch.DeepClone();
        var root = options.ReportRoot is { Length: > 0 }
            ? Path.GetFullPath(options.ReportRoot)
            : RunReportPaths.ResolveRoot(options.StateDirectory ?? QueueStore.DefaultStateDir);
        var reportDir = RunReportPaths.ReportDirectory(root, cloned.Id);
        var result = new RunReportResult
        {
            RunId = cloned.Id,
            ReportDirectory = reportDir,
            Ok = false
        };

        try
        {
            Directory.CreateDirectory(reportDir);
            // V3.29.128：logs/ 与 manifests/ 是生成物，每次重生成先重建；旧尝试/旧 job 的残留日志既不进包，
            // 也不能参与资源事件统计（重试后旧 job 目录还在，会把 thermal-pause 之类重复计数）。
            foreach (var sub in new[] { "logs", "manifests" })
            {
                var staleDir = Path.Combine(reportDir, sub);
                if (!Directory.Exists(staleDir)) continue;
                try { Directory.Delete(staleDir, recursive: true); }
                catch (Exception ex) { result.Warnings.Add($"清理旧 {sub} 失败（{ex.GetType().Name}）；旧文件可能残留在报告目录"); }
            }
            Directory.CreateDirectory(Path.Combine(reportDir, "logs"));
            Directory.CreateDirectory(Path.Combine(reportDir, "manifests"));

            var queueId = string.IsNullOrWhiteSpace(options.QueueId) ? snapshot.QueueId : options.QueueId!;
            var signature = ComputeSettingsSignature(cloned.Settings);
            var manifestBySegment = new Dictionary<string, ManifestData?>(StringComparer.Ordinal);
            foreach (var segment in cloned.Segments)
            {
                manifestBySegment[segment.Id] = ReadManifest(segment.ManifestPath);
            }

            var rows = cloned.Segments
                .Select(segment => BuildJobRow(cloned, segment, queueId, reportDir, manifestBySegment[segment.Id], signature, options))
                .ToList();

            // 日志与清单副本：同一个 jobId 只拷一次；日志写进 logs\<jobId>\，清单写进 manifests\。
            var copiedLogFiles = new List<string>();
            var logPathByJob = CopyLogs(cloned, options, reportDir, result.Warnings, copiedLogFiles);
            CopyManifests(cloned, reportDir, result.Warnings);
            foreach (var row in rows)
            {
                var jobId = row["JobId"]?.ToString() ?? "";
                if (jobId.Length == 0) continue;
                if (logPathByJob.TryGetValue(jobId, out var relativeLog))
                {
                    row["LogPath"] = relativeLog;
                }
                // V3.29.129：拷贝失败时不回退成日志目录绝对路径（旧行为会把机器路径带进 jobs.csv）。
            }

            // 只统计本次实际拷进来的日志文件，不扫报告目录里可能存在的任何旧文件。
            var resourceEvents = ClassifyResourceEvents(copiedLogFiles);
            var copyDirs = ResolveSourceRootCopies(cloned, reportDir, options);
            var summary = BuildSummary(cloned, queueId, rows, resourceEvents, signature, options);
            summary["reportLocation"] = string.IsNullOrWhiteSpace(options.ReportLocation) ? "central" : options.ReportLocation;
            summary["reportLocations"] = new List<string> { reportDir }.Concat(copyDirs).ToList();
            var written = new List<string>();

            WriteFile(reportDir, "run-summary.json", JsonSerializer.Serialize(summary, PrettyJson), written);
            WriteFile(reportDir, "run-summary.md", BuildMarkdown(cloned, rows, summary, resourceEvents, signature), written);
            WriteFile(reportDir, "jobs.csv", BuildCsv(rows), written);
            WriteFile(reportDir, "events.jsonl", BuildEventsJsonl(cloned, queueId, options, rows), written);

            var environment = new Dictionary<string, object?>
            {
                ["schemaVersion"] = 1,
                ["runId"] = cloned.Id,
                ["batchId"] = cloned.Id,
                ["queueId"] = queueId,
                ["generatedUtc"] = Iso(DateTime.UtcNow),
                ["appVersion"] = options.AppVersion ?? "dev",
                ["os"] = RuntimeInformation.OSDescription,
                ["osVersion"] = Environment.OSVersion.VersionString,
                ["osArchitecture"] = RuntimeInformation.OSArchitecture.ToString(),
                ["processArchitecture"] = RuntimeInformation.ProcessArchitecture.ToString(),
                ["framework"] = RuntimeInformation.FrameworkDescription,
                ["processorCount"] = Environment.ProcessorCount,
                ["machineName"] = Environment.MachineName,
                ["reportDirectory"] = reportDir,
                ["logDirectory"] = options.LogDirectory ?? "",
                ["stateDirectory"] = options.StateDirectory ?? "",
                ["jobsDirectory"] = options.JobsDirectory ?? "",
                ["eventsPath"] = options.EventsPath ?? ""
            };
            WriteFile(reportDir, "environment.json", JsonSerializer.Serialize(environment, PrettyJson), written);

            var settingsDoc = BuildSettingsDocument(cloned, queueId, signature, manifestBySegment, rows);
            WriteFile(reportDir, "settings-snapshot.json", JsonSerializer.Serialize(settingsDoc, PrettyJson), written);

            var versionsDoc = BuildEngineVersionsDocument(cloned, queueId, options, manifestBySegment.Values.Where(v => v is not null).Select(v => v!).ToList());
            WriteFile(reportDir, "engine-versions.json", JsonSerializer.Serialize(versionsDoc, PrettyJson), written);

            // source-root 模式：中央报告已落盘后，再往源根 `_ffmpeg-reports\<RunId>` 拷一份完整副本。
            foreach (var copyDir in copyDirs)
            {
                try
                {
                    CopyReportTree(reportDir, copyDir);
                }
                catch (Exception ex)
                {
                    result.Warnings.Add($"写入源根报告副本失败（{copyDir}）：{ex.GetType().Name}: {ex.Message}");
                }
            }

            result.Files = written;
            result.Ok = true;
            return result;
        }
        catch (Exception ex)
        {
            result.Error = ex.GetType().Name + ": " + ex.Message;
            return result;
        }
    }

    /// <summary>媒体策略签名：设置表去掉输出位置/报告路径类字段后按属性名排序做 SHA-256，换输出根不改签名。</summary>
    public static string ComputeSettingsSignature(BatchSettings settings)
    {
        var sorted = new SortedDictionary<string, object?>(StringComparer.Ordinal);
        foreach (var prop in typeof(BatchSettings).GetProperties(BindingFlags.Public | BindingFlags.Instance))
        {
            if (!prop.CanRead || prop.GetIndexParameters().Length > 0) continue;
            if (prop.Name is nameof(BatchSettings.OutputMode) or nameof(BatchSettings.OutputRoot)
                or nameof(BatchSettings.OutputRoots) or nameof(BatchSettings.MirrorRoot)
                or nameof(BatchSettings.VipsPath)) continue;
            sorted[prop.Name] = prop.GetValue(settings);
        }
        var json = JsonSerializer.Serialize(sorted, CompactJson);
        return Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(json))).ToLowerInvariant();
    }

    private static Dictionary<string, object?> BuildJobRow(Batch batch, Segment segment, string queueId,
        string reportDir, ManifestData? manifest, string signature, RunReportOptions options)
    {
        var kind = batch.KindOf(segment);
        var kindText = kind == MediaKind.None ? "none" : kind.ToString().ToLowerInvariant();
        var source = segment.Inputs.FirstOrDefault() ?? "";
        var output = segment.OutputPath ?? "";
        var sourceBytes = segment.SourceBytes;
        var outputBytes = segment.OutputBytes;
        var status = HistoryIndex.NormalizeStatus(segment);
        // V3.29.128：跳过项的产物没有发布，不能算“节省”。逐行收益/体积列留空，汇总口径与之一致（见 AggregateBytes / gainRows）。
        var isSkipped = segment.IsSkipped || status.StartsWith("SKIPPED", StringComparison.OrdinalIgnoreCase) || segment.State == SegmentState.Skipped;
        var hasBytes = !isSkipped && sourceBytes is > 0 && outputBytes is > 0;
        var saved = hasBytes ? sourceBytes!.Value - outputBytes!.Value : (long?)null;
        double? reduction = hasBytes
            ? Math.Round((1.0 - (double)outputBytes!.Value / sourceBytes!.Value) * 100.0, 2)
            : null;
        double? ratio = hasBytes ? Math.Round((double)sourceBytes!.Value / outputBytes!.Value, 3) : null;
        var profile = kind switch
        {
            MediaKind.Video => batch.Settings.VideoProfile,
            MediaKind.Image => batch.Settings.ImageProfile,
            MediaKind.Audio => batch.Settings.AudioPreset,
            _ => batch.Settings.Mode
        };
        var requestedEncoder = FirstText(
            manifest?.RequestedEncoder,
            kind == MediaKind.Video ? (string.IsNullOrWhiteSpace(batch.Settings.VideoEncoder) || batch.Settings.VideoEncoder == "auto" ? segment.PlannedEncoder : batch.Settings.VideoEncoder) : null,
            segment.PlannedEncoder,
            kind == MediaKind.Image ? "libvips" : null,
            kind == MediaKind.Audio ? "ffmpeg" : null);
        var actualEncoder = FirstText(
            manifest?.ActualEncoder,
            segment.Encoder,
            manifest?.RequestedEncoder,
            segment.PlannedEncoder,
            kind == MediaKind.Image ? "libvips" : null,
            kind == MediaKind.Audio ? "ffmpeg" : null);
        var quality = QualityTargetFor(manifest, kind);
        var targetFormat = kind == MediaKind.Image
            ? FirstText(batch.Settings.ImageTargetFormat, manifest?.TargetFormat, Path.GetExtension(output).TrimStart('.'))
            : FirstText(manifest?.TargetFormat, Path.GetExtension(output).TrimStart('.'));
        var validation = FirstText(segment.ValidationLevel, manifest?.ValidationLevel);
        var engineVersion = FirstText(manifest?.FfmpegVersion, manifest?.VipsVersion);
        var seconds = segment.StartedUtc is { } started && segment.FinishedUtc is { } finished
            ? Math.Round(Math.Max(0, (finished - started).TotalSeconds), 2)
            : (double?)null;
        // V3.29.129：取消不算错误（以前也填 ErrorCode，汇总 errors 会把 job-cancelled 当错误统计）。
        var errorCode = segment.State is SegmentState.Failed or SegmentState.Interrupted
            ? FirstText(segment.FailureReason, segment.Message, segment.FileStatus, segment.EngineStatus)
            : "";
        return new Dictionary<string, object?>
        {
            ["RunId"] = batch.Id,
            ["SegmentId"] = segment.Id,
            ["State"] = segment.State.ToString(),
            ["IsSkipped"] = isSkipped,
            ["QueueId"] = queueId,
            ["JobId"] = segment.JobId ?? "",
            ["Attempt"] = segment.Attempt,
            ["MediaKind"] = kindText,
            ["SourcePath"] = source,
            ["OutputPath"] = output,
            ["SourceBytes"] = sourceBytes,
            ["OutputBytes"] = outputBytes,
            ["SavedBytes"] = saved,
            ["ReductionPercent"] = reduction,
            ["CompressionRatio"] = ratio,
            ["SourceFormat"] = Path.GetExtension(source).TrimStart('.'),
            ["OutputFormat"] = Path.GetExtension(output).TrimStart('.'),
            ["Width"] = manifest?.Width,
            ["Height"] = manifest?.Height,
            ["DurationSeconds"] = manifest?.DurationSeconds,
            ["FrameRate"] = manifest?.FrameRate,
            ["Profile"] = profile,
            ["RequestedEncoder"] = requestedEncoder ?? "",
            ["ActualEncoder"] = actualEncoder ?? "",
            ["RateControl"] = manifest?.RateControl ?? "",
            ["QualityTarget"] = quality ?? "",
            // V3.29.128：QpI/QpP 只记实际 AMF CQP 产物（ReadManifest 已按 rateControl 门控）；不再对任意视频行回填请求值。
            ["QpI"] = manifest?.QpI,
            ["QpP"] = manifest?.QpP,
            ["Preset"] = manifest?.Preset ?? "",
            ["TargetFormat"] = targetFormat ?? "",
            ["OutputMode"] = batch.Settings.OutputMode,
            ["ReportLocation"] = reportDir,
            ["EstimatedSeconds"] = null,
            ["ActualSeconds"] = seconds,
            ["EstimateErrorPercent"] = null,
            ["EstimatedOutputBytes"] = null,
            ["ActualFps"] = segment.Fps is { } fps ? Math.Round(fps, 2) : null,
            ["RealtimeFactor"] = segment.Speed is { } speed ? Math.Round(speed, 3) : null,
            ["ValidationLevel"] = validation ?? "",
            ["Status"] = status,
            ["SkipReason"] = segment.SkipReason ?? "",
            ["ErrorCode"] = errorCode ?? "",
            ["StartedUtc"] = Iso(segment.StartedUtc),
            ["CompletedUtc"] = Iso(segment.FinishedUtc),
            ["EngineVersion"] = engineVersion ?? "",
            ["ConfigurationSignature"] = signature,
            ["ManifestPath"] = segment.ManifestPath ?? "",
            ["LogPath"] = ""
        };
    }

    private static Dictionary<string, object?> BuildSummary(Batch batch, string queueId, List<Dictionary<string, object?>> rows,
        Dictionary<string, Dictionary<string, int>> resourceEvents, string signature, RunReportOptions options)
    {
        int completed = 0, skipped = 0, failed = 0, cancelled = 0, interrupted = 0, pending = 0, conflict = 0;
        var statusCounts = new SortedDictionary<string, int>(StringComparer.OrdinalIgnoreCase);
        foreach (var row in rows)
        {
            var state = row["State"]?.ToString() ?? "";
            if (state.Length == 0)
            {
                // 行里没有 State 列，按 Status/段状态口径重算次数。
                state = StateFromRow(batch, row);
            }
            var status = row["Status"]?.ToString() ?? "";
            if (status.Length > 0) statusCounts[status] = statusCounts.TryGetValue(status, out var c) ? c + 1 : 1;
            var isSkipped = IsSkippedRow(row);
            // 冲突真正写在引擎的 SkipReason/Status（EXISTING_OUTPUT_MANIFESTS_CONFLICT），不在 status 一词里。
            if (status.Contains("CONFLICT", StringComparison.OrdinalIgnoreCase)
                || rowContains(row, "SkipReason", "CONFLICT")
                || rowContains(row, "ErrorCode", "CONFLICT")) conflict++;
            if (state == "Completed" && !isSkipped) completed++;
            else if (isSkipped) skipped++;
            else if (state == "Failed") failed++;
            else if (state == "Cancelled") cancelled++;
            else if (state == "Interrupted") interrupted++;
            else if (state == "Pending" || state == "Running") pending++;
        }

        var totalBytes = AggregateBytes(rows);
        var byKind = new Dictionary<string, object?>(StringComparer.OrdinalIgnoreCase);
        foreach (var kind in new[] { "video", "image", "audio", "none" })
        {
            var kindRows = rows.Where(r => string.Equals(r["MediaKind"]?.ToString(), kind, StringComparison.OrdinalIgnoreCase)).ToList();
            if (kindRows.Count == 0) continue;
            byKind[kind] = new Dictionary<string, object?>
            {
                ["count"] = kindRows.Count,
                ["skipped"] = kindRows.Count(IsSkippedRow),
                ["bytes"] = AggregateBytes(kindRows)
            };
        }

        var videoRows = rows.Where(r => string.Equals(r["MediaKind"]?.ToString(), "video", StringComparison.OrdinalIgnoreCase)).ToList();
        var fps = videoRows.Select(r => ToDouble(r["ActualFps"])).Where(v => v is > 0).Select(v => v!.Value).OrderBy(v => v).ToList();
        var speeds = videoRows.Select(r => ToDouble(r["RealtimeFactor"])).Where(v => v is > 0).Select(v => v!.Value).OrderBy(v => v).ToList();
        var performance = new Dictionary<string, object?>
        {
            ["averageFps"] = fps.Count > 0 ? Math.Round(fps.Average(), 2) : null,
            ["medianFps"] = fps.Count > 0 ? Math.Round(Median(fps), 2) : null,
            ["averageRealtimeFactor"] = speeds.Count > 0 ? Math.Round(speeds.Average(), 3) : null,
            ["queueElapsedSeconds"] = QueueElapsedSeconds(batch)
        };

        var validationCounts = new SortedDictionary<string, int>(StringComparer.OrdinalIgnoreCase);
        foreach (var row in rows)
        {
            var level = (row["ValidationLevel"]?.ToString() ?? "").Trim();
            if (level.Length == 0) level = "UNKNOWN";
            validationCounts[level] = validationCounts.TryGetValue(level, out var c) ? c + 1 : 1;
        }

        // V3.29.128：最差/最大收益与变大项只统计已发布产物（与 bytes 口径一致）；跳过项在最下方 lowGainSkipped 单列。
        var gainRows = rows.Where(r => r["ReductionPercent"] is not null && !IsSkippedRow(r)).ToList();
        var worst = gainRows.OrderBy(r => ToDouble(r["ReductionPercent"]) ?? double.MaxValue).FirstOrDefault();
        var best = gainRows.OrderByDescending(r => ToDouble(r["ReductionPercent"]) ?? double.MinValue).FirstOrDefault();
        var larger = gainRows.Where(r => (ToDouble(r["ReductionPercent"]) ?? 0) < 0)
            .OrderBy(r => ToDouble(r["ReductionPercent"]) ?? 0)
            .Select(CompactRow).ToList();
        var lowGain = rows.Where(r => IsSkippedRow(r) && (rowContains(r, "SkipReason", "GAIN") || rowContains(r, "Status", "GAIN") || rowContains(r, "Status", "SMALLER")))
            .Select(CompactRow).ToList();
        var errors = rows.Where(r => !string.IsNullOrWhiteSpace(r["ErrorCode"]?.ToString()))
            .GroupBy(r => r["ErrorCode"]?.ToString() ?? "", StringComparer.OrdinalIgnoreCase)
            .OrderByDescending(g => g.Count())
            .Take(10)
            .Select(g => new Dictionary<string, object?> { ["errorCode"] = g.Key, ["count"] = g.Count() })
            .ToList();

        var gpuSample = batch.GpuSample is { } sample
            ? new Dictionary<string, object?>
            {
                ["sampleCount"] = sample.SampleCount,
                ["durationSeconds"] = sample.DurationSeconds,
                ["peakEncodePercent"] = sample.PeakEncodePercent,
                ["peakVideoPercent"] = sample.PeakVideoPercent,
                ["peakMemoryMb"] = sample.PeakMemoryMb,
                ["maxTempC"] = sample.MaxTempC,
                ["stopReason"] = sample.StopReason,
                ["capturedUtc"] = Iso(sample.CapturedUtc)
            }
            : null;

        var started = batch.Segments.Select(s => s.StartedUtc).Where(t => t is not null).Min();
        var finished = batch.Segments.Select(s => s.FinishedUtc).Where(t => t is not null).Max();
        return new Dictionary<string, object?>
        {
            ["schemaVersion"] = 1,
            ["runId"] = batch.Id,
            ["batchId"] = batch.Id,
            ["queueId"] = queueId,
            ["generatedUtc"] = Iso(DateTime.UtcNow),
            ["batchState"] = batch.State.ToString(),
            ["mediaKind"] = batch.MediaKind.ToString(),
            ["createdUtc"] = Iso(batch.CreatedUtc),
            ["startedUtc"] = Iso(started),
            ["finishedUtc"] = Iso(finished),
            ["configurationSignature"] = signature,
            ["counts"] = new Dictionary<string, object?>
            {
                ["total"] = rows.Count,
                ["completed"] = completed,
                ["skipped"] = skipped,
                ["failed"] = failed,
                ["cancelled"] = cancelled,
                ["interrupted"] = interrupted,
                ["pending"] = pending,
                ["conflict"] = conflict
            },
            ["statusCounts"] = statusCounts,
            ["bytes"] = totalBytes,
            ["bytesByKind"] = byKind,
            ["performance"] = performance,
            ["validationLevels"] = validationCounts,
            ["worstGain"] = worst is null ? null : CompactRow(worst),
            ["bestGain"] = best is null ? null : CompactRow(best),
            ["largerThanSource"] = larger,
            ["lowGainSkipped"] = lowGain,
            ["errors"] = errors,
            ["resources"] = new Dictionary<string, object?>
            {
                ["throttling"] = resourceEvents["throttling"],
                ["qualityReduction"] = resourceEvents["qualityReduction"],
                ["gpuSample"] = gpuSample
            },
            ["environment"] = new Dictionary<string, object?>
            {
                ["appVersion"] = options.AppVersion ?? "dev",
                ["machineName"] = Environment.MachineName,
                ["processorCount"] = Environment.ProcessorCount
            }
        };
    }

    private static Dictionary<string, object?> AggregateBytes(List<Dictionary<string, object?>> rows)
    {
        long source = 0, output = 0;
        foreach (var row in rows)
        {
            if (row["SourceBytes"] is not long s || row["OutputBytes"] is not long o) continue;
            if (s <= 0 || o <= 0) continue;
            if (IsSkippedRow(row)) continue;
            source += s;
            output += o;
        }
        var saved = source - output;
        return new Dictionary<string, object?>
        {
            ["sourceBytes"] = source,
            ["outputBytes"] = output,
            ["savedBytes"] = saved,
            ["reductionPercent"] = source > 0 && output > 0 ? Math.Round((1.0 - (double)output / source) * 100.0, 2) : null,
            ["compressionRatio"] = output > 0 ? Math.Round((double)source / output, 3) : null
        };
    }

    private static double? QueueElapsedSeconds(Batch batch)
    {
        var starts = batch.Segments.Select(s => s.StartedUtc).Where(t => t is not null).ToList();
        var ends = batch.Segments.Select(s => s.FinishedUtc).Where(t => t is not null).ToList();
        if (starts.Count == 0 || ends.Count == 0) return null;
        return Math.Round(Math.Max(0, (ends.Max()!.Value - starts.Min()!.Value).TotalSeconds), 2);
    }

    private static Dictionary<string, object?>? CompactRow(Dictionary<string, object?> row)
    {
        if (row.Count == 0) return null;
        return new Dictionary<string, object?>
        {
            ["segmentId"] = row["SegmentId"],
            ["jobId"] = row["JobId"],
            ["mediaKind"] = row["MediaKind"],
            ["sourcePath"] = row["SourcePath"],
            ["outputPath"] = row["OutputPath"],
            ["sourceBytes"] = row["SourceBytes"],
            ["outputBytes"] = row["OutputBytes"],
            ["savedBytes"] = row["SavedBytes"],
            ["reductionPercent"] = row["ReductionPercent"],
            ["status"] = row["Status"],
            ["skipReason"] = row["SkipReason"],
            ["errorCode"] = row["ErrorCode"],
            ["actualEncoder"] = row["ActualEncoder"]
        };
    }

    /// <summary>source-root 模式的副本目录：源根取批次 MirrorRoot，否则取所有输入文件的公共祖先目录。</summary>
    private static List<string> ResolveSourceRootCopies(Batch batch, string centralReportDir, RunReportOptions options)
    {
        var copies = new List<string>();
        if (!string.Equals(options.ReportLocation, "source-root", StringComparison.OrdinalIgnoreCase)) return copies;
        var sourceRoot = batch.Settings.MirrorRoot;
        if (string.IsNullOrWhiteSpace(sourceRoot))
        {
            var inputs = batch.Segments.SelectMany(s => s.Inputs).Where(p => !string.IsNullOrWhiteSpace(p)).ToList();
            if (inputs.Count > 0) sourceRoot = MediaKinds.CommonAncestor(inputs);
        }
        if (string.IsNullOrWhiteSpace(sourceRoot)) return copies;
        try
        {
            var copyDir = Path.Combine(Path.GetFullPath(sourceRoot), "_ffmpeg-reports", RunReportPaths.SafeRunId(batch.Id));
            if (!string.Equals(Path.GetFullPath(copyDir), Path.GetFullPath(centralReportDir), StringComparison.OrdinalIgnoreCase))
            {
                copies.Add(copyDir);
            }
        }
        catch
        {
            // 源根路径非法：不阻断中央报告，只放弃副本。
        }
        return copies;
    }

    private static void CopyReportTree(string sourceDir, string targetDir)
    {
        Directory.CreateDirectory(targetDir);
        foreach (var dir in Directory.GetDirectories(sourceDir, "*", SearchOption.AllDirectories))
        {
            if (dir.StartsWith(Path.Combine(targetDir, ""), StringComparison.OrdinalIgnoreCase)) continue;
            var relative = Path.GetRelativePath(sourceDir, dir);
            Directory.CreateDirectory(Path.Combine(targetDir, relative));
        }
        foreach (var file in Directory.GetFiles(sourceDir, "*", SearchOption.AllDirectories))
        {
            if (file.StartsWith(Path.Combine(targetDir, ""), StringComparison.OrdinalIgnoreCase)) continue;
            var relative = Path.GetRelativePath(sourceDir, file);
            var dest = Path.Combine(targetDir, relative);
            Directory.CreateDirectory(Path.GetDirectoryName(dest)!);
            File.Copy(file, dest, overwrite: true);
        }
    }

    /// <summary>jobs.csv 与 settings-snapshot 共用的质量目标口径（V3.29.129 统一，避免两处各算一套）。</summary>
    private static string? QualityTargetFor(ManifestData? manifest, MediaKind kind) =>
        manifest?.QualityTarget ?? (kind == MediaKind.Video && manifest?.EffectiveCrf is { } crf ? crf.ToString(CultureInfo.InvariantCulture) : null);

    private static string BuildCsv(List<Dictionary<string, object?>> rows)
    {
        var builder = new StringBuilder();
        builder.AppendLine(string.Join(",", CsvColumns));
        foreach (var row in rows)
        {
            builder.AppendLine(string.Join(",", CsvColumns.Select(col => CsvValue(row.TryGetValue(col, out var value) ? value : null))));
        }
        return builder.ToString();
    }

    private static string CsvValue(object? value)
    {
        var text = value switch
        {
            null => "",
            string s => s,
            double d => d.ToString("0.###", CultureInfo.InvariantCulture),
            float f => f.ToString("0.###", CultureInfo.InvariantCulture),
            decimal m => m.ToString("0.###", CultureInfo.InvariantCulture),
            IFormattable formattable => formattable.ToString(null, CultureInfo.InvariantCulture),
            _ => value.ToString() ?? ""
        };
        // V3.29.129：CSV 公式注入防护——文本单元格以 = + - @ 或制表符开头时加单引号前缀，防止表格软件当公式执行。
        if (value is string && text.Length > 0 && text[0] is '=' or '+' or '-' or '@' or '\t' or '\r') text = "'" + text;
        if (text.IndexOfAny(new[] { ',', '"', '\r', '\n' }) < 0) return text;
        return "\"" + text.Replace("\"", "\"\"") + "\"";
    }

    private static string BuildMarkdown(Batch batch, List<Dictionary<string, object?>> rows, Dictionary<string, object?> summary,
        Dictionary<string, Dictionary<string, int>> resourceEvents, string signature)
    {
        var counts = (Dictionary<string, object?>)summary["counts"]!;
        var bytes = (Dictionary<string, object?>)summary["bytes"]!;
        var md = new StringBuilder();
        md.AppendLine($"# Run Report — `{batch.Id}`");
        md.AppendLine();
        md.AppendLine($"- 生成时间（UTC）：{summary["generatedUtc"]}");
        md.AppendLine($"- 批次类型：{batch.MediaKind}；状态：{batch.State}；创建时间：{summary["createdUtc"]}");
        md.AppendLine($"- 配置签名（configurationSignature）：`{signature}`");
        md.AppendLine();
        md.AppendLine("## 计数");
        md.AppendLine();
        md.AppendLine("| 总数 | 成功 | 跳过 | 失败 | 取消 | 中断 | 待处理 | 冲突 |");
        md.AppendLine("|---:|---:|---:|---:|---:|---:|---:|---:|");
        md.AppendLine($"| {counts["total"]} | {counts["completed"]} | {counts["skipped"]} | {counts["failed"]} | {counts["cancelled"]} | {counts["interrupted"]} | {counts["pending"]} | {counts["conflict"]} |");
        md.AppendLine();
        md.AppendLine("## 体积（已发布产物口径）");
        md.AppendLine();
        md.AppendLine("> 口径（V3.29.128）：跳过项（`SKIPPED*`）的产物未发布，不计入体积、收益极值、变大项与逐行收益列，仅在 `counts.skipped` / `bytesByKind.*.skipped` / `lowGainSkipped` 单列。");
        md.AppendLine();
        md.AppendLine("| 源字节 | 产物体积 | 节省字节 | 收益率 | 压缩比 |");
        md.AppendLine("|---:|---:|---:|---:|---:|");
        md.AppendLine($"| {Mdy(bytes["sourceBytes"])} | {Mdy(bytes["outputBytes"])} | {Mdy(bytes["savedBytes"])} | {Mdy(bytes["reductionPercent"])}% | {Mdy(bytes["compressionRatio"])} |");
        md.AppendLine();
        if (summary["bytesByKind"] is Dictionary<string, object?> byKind && byKind.Count > 0)
        {
            md.AppendLine("按媒体类型：");
            foreach (var kv in byKind)
            {
                var item = (Dictionary<string, object?>)kv.Value!;
                var b = (Dictionary<string, object?>)item["bytes"]!;
                md.AppendLine($"- {kv.Key}：{Mdy(item["count"])} 项（跳过 {Mdy(item["skipped"])}，不进体积/收益汇总），源 {Mdy(b["sourceBytes"])} → 产物 {Mdy(b["outputBytes"])}，节省 {Mdy(b["savedBytes"])}（{Mdy(b["reductionPercent"])}%）");
            }
            md.AppendLine();
        }
        md.AppendLine("## 性能与验证");
        md.AppendLine();
        var perf = (Dictionary<string, object?>)summary["performance"]!;
        md.AppendLine($"- 视频平均 FPS：{perf["averageFps"] ?? "—"}；中位 FPS：{perf["medianFps"] ?? "—"}；平均实时倍速：{perf["averageRealtimeFactor"] ?? "—"}");
        md.AppendLine($"- 队列总耗时：{perf["queueElapsedSeconds"] ?? "—"} 秒");
        md.AppendLine($"- 资源节流事件：{resourceEvents["throttling"].GetValueOrDefault("total")}；主动降质事件：{resourceEvents["qualityReduction"].GetValueOrDefault("total")}（两类分开统计）");
        md.AppendLine();
        md.AppendLine("## 最差 / 最大收益与异常");
        md.AppendLine();
        var worst = summary["worstGain"] as Dictionary<string, object?>;
        var best = summary["bestGain"] as Dictionary<string, object?>;
        md.AppendLine(worst is null ? "- 最差收益：—" : $"- 最差收益：{Mdy(worst["sourcePath"])} → {Mdy(worst["reductionPercent"])}%（{Mdy(worst["status"])}）");
        md.AppendLine(best is null ? "- 最大收益：—" : $"- 最大收益：{Mdy(best["sourcePath"])} → {Mdy(best["reductionPercent"])}%（{Mdy(best["status"])}）");
        if (summary["errors"] is List<Dictionary<string, object?>> errors && errors.Count > 0)
        {
            md.AppendLine("- 错误 Top N：" + string.Join("；", errors.Select(e => $"{e["errorCode"]} × {e["count"]}")));
        }
        md.AppendLine();
        md.AppendLine("## 逐项概览");
        md.AppendLine();
        md.AppendLine("| 类型 | 状态 | 源 | 产物 | 收益 | 实际编码器 | JobId |");
        md.AppendLine("|---|---|---|---|---:|---|---|");
        foreach (var row in rows)
        {
            md.AppendLine($"| {Mdy(row["MediaKind"])} | {Mdy(row["Status"])} | {Mdy(row["SourcePath"])} | {Mdy(row["OutputPath"])} | {Mdy(row["ReductionPercent"])}% | {Mdy(row["ActualEncoder"])} | {Mdy(row["JobId"])} |");
        }
        md.AppendLine();
        md.AppendLine("## 报告文件");
        md.AppendLine();
        md.AppendLine("- `run-summary.json` / `run-summary.md` / `jobs.csv` / `events.jsonl` / `environment.json` / `settings-snapshot.json` / `engine-versions.json`");
        md.AppendLine("- `logs/`：队列与引擎诊断日志副本；`manifests/`：产物 sidecar 清单副本（不含媒体正文）");
        return md.ToString();
    }

    private static string Mdy(object? value) => (value is IFormattable f ? f.ToString(null, CultureInfo.InvariantCulture) : value?.ToString() ?? "")
        .Replace("|", "\\|").Replace("\r", " ").Replace("\n", " ");

    private static string BuildEventsJsonl(Batch batch, string queueId, RunReportOptions options, List<Dictionary<string, object?>> rows)
    {
        var events = new List<(DateTime Ts, int Seq, string Line)>();
        var seq = 0;
        void AddEvent(DateTime ts, string line) => events.Add((ts, seq++, line));
        var jobIds = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var segment in batch.Segments)
        {
            if (!string.IsNullOrWhiteSpace(segment.JobId)) jobIds.Add(segment.JobId!);
        }
        foreach (var segment in batch.Segments)
        {
            var kind = batch.KindOf(segment).ToString();
            var jobId = segment.JobId ?? "";
            AddEvent(batch.CreatedUtc, EventLine(new Dictionary<string, object?>
            {
                ["timestampUtc"] = Iso(batch.CreatedUtc),
                ["runId"] = batch.Id, ["queueId"] = queueId, ["jobId"] = jobId, ["mediaKind"] = kind,
                ["event"] = "job-enqueued",
                ["data"] = new Dictionary<string, object?> { ["inputs"] = segment.Inputs, ["attempt"] = segment.Attempt }
            }));
            if (segment.StartedUtc is { } started)
            {
                AddEvent(started, EventLine(new Dictionary<string, object?>
                {
                    ["timestampUtc"] = Iso(started),
                    ["runId"] = batch.Id, ["queueId"] = queueId, ["jobId"] = jobId, ["mediaKind"] = kind,
                    ["event"] = "job-start",
                    ["data"] = new Dictionary<string, object?> { ["attempt"] = segment.Attempt, ["plannedEncoder"] = segment.PlannedEncoder }
                }));
            }
            var terminal = segment.State switch
            {
                SegmentState.Completed when segment.IsSkipped => "job-skipped",
                SegmentState.Completed => "job-complete",
                SegmentState.Skipped => "job-skipped",
                SegmentState.Failed => "job-failed",
                SegmentState.Cancelled => "job-cancelled",
                SegmentState.Interrupted => "job-interrupted",
                _ => null
            };
            if (terminal is not null)
            {
                var terminalAt = segment.FinishedUtc ?? segment.StartedUtc ?? batch.CreatedUtc;
                AddEvent(terminalAt, EventLine(new Dictionary<string, object?>
                {
                    ["timestampUtc"] = Iso(terminalAt),
                    ["runId"] = batch.Id, ["queueId"] = queueId, ["jobId"] = jobId, ["mediaKind"] = kind,
                    ["event"] = terminal,
                    ["data"] = new Dictionary<string, object?>
                    {
                        ["attempt"] = segment.Attempt,
                        ["status"] = HistoryIndex.NormalizeStatus(segment),
                        ["output"] = segment.OutputPath,
                        ["exitCode"] = segment.ExitCode,
                        ["validationLevel"] = segment.ValidationLevel,
                        ["skipReason"] = segment.SkipReason,
                        ["errorCode"] = segment.FailureReason
                    }
                }));
            }
        }

        if (!string.IsNullOrWhiteSpace(options.EventsPath))
        {
            var queueEventPaths = new List<string>();
            // V3.29.129：事件日志超过 8MB 会轮转成 queue-events.1.jsonl；只读当前文件会丢掉批次前半段的队列事件。
            var rotatedPath = Path.Combine(
                Path.GetDirectoryName(options.EventsPath) ?? "",
                Path.GetFileNameWithoutExtension(options.EventsPath) + ".1" + Path.GetExtension(options.EventsPath));
            if (File.Exists(rotatedPath)) queueEventPaths.Add(rotatedPath);
            if (File.Exists(options.EventsPath)) queueEventPaths.Add(options.EventsPath);
            var start = batch.CreatedUtc.AddSeconds(-5);
            // V3.29.128：批次只要还有活动段（Pending/Running）就不设上界——既避免以前无已完成段时
            // ?? DateTime.MaxValue 再 AddSeconds(5) 溢出被逐行 catch 吞掉全部队列事件，也避免"已有段完成、
            // 后续段仍在跑/仍可追加"时按最后 FinishedUtc 提前收口丢掉后面的 add / segment-finish 事件。
            // 只有全部段都到终态（或本就没有活动段）才按最后 FinishedUtc + 5s 收口。
            var finish = batch.HasActiveSegments()
                ? (DateTime?)null
                : batch.Segments.Select(s => s.FinishedUtc).Where(t => t is not null).Max();
            var finishLimit = finish is { } finishedAt ? finishedAt.AddSeconds(5) : DateTime.MaxValue;
            var queueLevelTypes = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
            {
                "add", "add-unstable-accepted", "cancel-batch", "retry", "clear-finished",
                "segment-start", "segment-finish", "worker-loop-error", "cancel-current", "kill-current",
                "snapshot-save-failed", "progress-save-failed"
            };
            foreach (var eventPath in queueEventPaths)
            foreach (var line in SafeReadLines(eventPath))
            {
                if (string.IsNullOrWhiteSpace(line)) continue;
                try
                {
                    using var doc = JsonDocument.Parse(line);
                    var root = doc.RootElement;
                    var type = root.TryGetProperty("type", out var typeEl) && typeEl.ValueKind == JsonValueKind.String ? typeEl.GetString() ?? "" : "";
                    if (type.Length == 0) continue;
                    var tsText = root.TryGetProperty("timestampUtc", out var tsEl) && tsEl.ValueKind == JsonValueKind.String ? tsEl.GetString() : null;
                    var ts = DateTime.TryParse(tsText, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out var parsed) ? parsed.ToUniversalTime() : start;
                    if (ts < start || ts > finishLimit) continue;
                    string? jobId = null;
                    if (root.TryGetProperty("payload", out var payloadEl) && payloadEl.ValueKind == JsonValueKind.Object
                        && payloadEl.TryGetProperty("jobId", out var jobEl) && jobEl.ValueKind == JsonValueKind.String)
                    {
                        jobId = jobEl.GetString();
                    }
                    if (!string.IsNullOrEmpty(jobId))
                    {
                        if (!jobIds.Contains(jobId)) continue;
                    }
                    else if (!queueLevelTypes.Contains(type))
                    {
                        continue;
                    }
                    AddEvent(ts, EventLine(new Dictionary<string, object?>
                    {
                        ["timestampUtc"] = tsText ?? Iso(ts),
                        ["runId"] = batch.Id, ["queueId"] = queueId, ["jobId"] = jobId ?? "", ["mediaKind"] = "",
                        ["event"] = type,
                        ["data"] = root.TryGetProperty("payload", out var payload) ? payload.Clone() : null
                    }));
                }
                catch
                {
                    // 队列事件流里一行坏 JSON 不能让整份报告失败；跳过该行即可。
                }
            }
        }
        // V3.29.129：合成事件与队列事件按时间戳合并排序（同刻保持原有相对顺序），文件读下来是时间顺序而不是“合成在前、队列在后”。
        var ordered = events.OrderBy(e => e.Ts).ThenBy(e => e.Seq).Select(e => e.Line).ToList();
        return string.Join("\n", ordered) + (ordered.Count > 0 ? "\n" : "");
    }

    private static string EventLine(Dictionary<string, object?> envelope) => JsonSerializer.Serialize(envelope, CompactJson);

    private static Dictionary<string, object?> BuildSettingsDocument(Batch batch, string queueId, string signature,
        Dictionary<string, ManifestData?> manifestBySegment, List<Dictionary<string, object?>> rows)
    {
        var effective = new List<Dictionary<string, object?>>();
        for (var effectiveIndex = 0; effectiveIndex < batch.Segments.Count; effectiveIndex++)
        {
            var segment = batch.Segments[effectiveIndex];
            manifestBySegment.TryGetValue(segment.Id, out var manifest);
            var kind = batch.KindOf(segment).ToString();
            var row = effectiveIndex < rows.Count ? rows[effectiveIndex] : null;
            effective.Add(new Dictionary<string, object?>
            {
                ["segmentId"] = segment.Id,
                ["jobId"] = segment.JobId ?? "",
                ["attempt"] = segment.Attempt,
                ["mediaKind"] = kind,
                ["requestedEncoder"] = row?["RequestedEncoder"],
                ["actualEncoder"] = row?["ActualEncoder"],
                ["rateControl"] = manifest?.RateControl,
                ["qualityTarget"] = QualityTargetFor(manifest, batch.KindOf(segment)),
                ["effectiveCrf"] = manifest?.EffectiveCrf,
                ["amfQpI"] = manifest?.QpI,
                ["amfQpP"] = manifest?.QpP,
                ["preset"] = manifest?.Preset,
                ["targetFormat"] = manifest?.TargetFormat ?? (batch.KindOf(segment) == MediaKind.Image
                    ? (string.IsNullOrWhiteSpace(batch.Settings.ImageTargetFormat) ? null : batch.Settings.ImageTargetFormat)
                    : null),
                ["profile"] = manifest?.Profile ?? (
                    batch.KindOf(segment) switch
                    {
                        MediaKind.Video => batch.Settings.VideoProfile,
                        MediaKind.Image => batch.Settings.ImageProfile,
                        MediaKind.Audio => batch.Settings.AudioPreset,
                        _ => batch.Settings.Mode
                    }),
                ["outputCodec"] = manifest?.OutputCodec,
                ["outputPixelFormat"] = manifest?.OutputPixelFormat,
                ["bitDepth"] = manifest?.BitDepth,
                ["ffmpegVersion"] = manifest?.FfmpegVersion,
                ["vipsVersion"] = manifest?.VipsVersion,
                ["imagePolicyVersion"] = manifest?.ImagePolicyVersion,
                ["audioPolicyVersion"] = manifest?.AudioPolicyVersion,
                ["encoderParamHash"] = manifest?.EncoderParamHash,
                ["validationLevel"] = FirstText(segment.ValidationLevel, manifest?.ValidationLevel),
                ["skipReason"] = segment.SkipReason,
                ["manifestPath"] = segment.ManifestPath,
                ["manifestCopied"] = manifest is not null
            });
        }
        return new Dictionary<string, object?>
        {
            ["schemaVersion"] = 1,
            ["runId"] = batch.Id,
            ["batchId"] = batch.Id,
            ["queueId"] = queueId,
            ["generatedUtc"] = Iso(DateTime.UtcNow),
            ["configurationSignature"] = signature,
            ["requested"] = new Dictionary<string, object?>
            {
                ["mode"] = batch.Settings.Mode,
                ["videoEncoder"] = batch.Settings.VideoEncoder,
                ["videoProfile"] = batch.Settings.VideoProfile,
                ["videoAmfQpI"] = batch.Settings.VideoAmfQpI,
                ["videoAmfQpP"] = batch.Settings.VideoAmfQpP,
                ["imageProfile"] = batch.Settings.ImageProfile,
                ["imageTargetFormat"] = batch.Settings.ImageTargetFormat,
                ["imageQuality"] = batch.Settings.ImageQuality,
                ["audioPreset"] = batch.Settings.AudioPreset,
                ["gpuUtilWatchdog"] = batch.Settings.GpuUtilWatchdog,
                ["gpuUtilDownshift"] = batch.Settings.GpuUtilDownshift,
                ["thermalWatchdog"] = batch.Settings.ThermalWatchdog
            },
            ["settings"] = batch.Settings,
            ["effectiveParameters"] = effective
        };
    }

    private static Dictionary<string, object?> BuildEngineVersionsDocument(Batch batch, string queueId, RunReportOptions options,
        List<ManifestData> manifests)
    {
        var tools = new List<EngineVersionInfo>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        void Add(EngineVersionInfo info)
        {
            if (string.IsNullOrWhiteSpace(info.Version)) return;
            var key = $"{info.Name}|{info.Version}|{info.Source}";
            if (!seen.Add(key)) return;
            tools.Add(info);
        }

        foreach (var manifest in manifests)
        {
            if (!string.IsNullOrWhiteSpace(manifest.FfmpegVersion))
                Add(new EngineVersionInfo { Name = "ffmpeg", Version = manifest.FfmpegVersion, Source = "manifest" });
            if (!string.IsNullOrWhiteSpace(manifest.VipsVersion))
                Add(new EngineVersionInfo { Name = "libvips", Version = manifest.VipsVersion, Source = "manifest" });
        }
        if (options.EngineVersions is not null)
        {
            foreach (var item in options.EngineVersions) Add(new EngineVersionInfo
            {
                Name = item.Name, Version = item.Version, Path = item.Path, Source = item.Source
            });
        }
        else if (options.ProbeEngines)
        {
            foreach (var item in EngineVersionProbe.DetectCached()) Add(new EngineVersionInfo
            {
                Name = item.Name, Version = item.Version, Path = item.Path, Source = item.Source
            });
        }

        return new Dictionary<string, object?>
        {
            ["schemaVersion"] = 1,
            ["runId"] = batch.Id,
            ["queueId"] = queueId,
            ["generatedUtc"] = Iso(DateTime.UtcNow),
            ["tools"] = tools
        };
    }

    private static Dictionary<string, string> CopyLogs(Batch batch, RunReportOptions options, string reportDir, List<string> warnings, List<string> copiedFiles)
    {
        var result = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        if (string.IsNullOrWhiteSpace(options.LogDirectory)) return result;
        var logDir = options.LogDirectory!;
        foreach (var jobId in batch.Segments.Select(s => s.JobId).Where(id => !string.IsNullOrWhiteSpace(id)).Distinct(StringComparer.OrdinalIgnoreCase)!)
        {
            var job = jobId!;
            var targetDir = Path.Combine(reportDir, "logs", RunReportPaths.SafeRunId(job));
            var copied = new List<string>();
            var queueLog = Path.Combine(logDir, "queue-" + job + ".log");
            if (CopyFileIfExists(queueLog, Path.Combine(targetDir, Path.GetFileName(queueLog)), warnings))
            {
                copiedFiles.Add(Path.Combine(targetDir, Path.GetFileName(queueLog)));
                copied.Add("logs/" + RunReportPaths.SafeRunId(job) + "/" + Path.GetFileName(queueLog));
            }
            var engineDir = Path.Combine(logDir, "jobs", job);
            if (Directory.Exists(engineDir))
            {
                foreach (var file in Directory.EnumerateFiles(engineDir, "*", SearchOption.TopDirectoryOnly))
                {
                    var target = Path.Combine(targetDir, Path.GetFileName(file));
                    if (CopyFileIfExists(file, target, warnings))
                    {
                        copiedFiles.Add(target);
                        copied.Add("logs/" + RunReportPaths.SafeRunId(job) + "/" + Path.GetFileName(file));
                    }
                }
            }
            if (!string.IsNullOrWhiteSpace(options.JobsDirectory))
            {
                var resultFile = Path.Combine(options.JobsDirectory!, job + ".result.json");
                var resultTarget = Path.Combine(targetDir, "job", Path.GetFileName(resultFile));
                if (CopyFileIfExists(resultFile, resultTarget, warnings))
                {
                    copiedFiles.Add(resultTarget);
                    copied.Add("logs/" + RunReportPaths.SafeRunId(job) + "/job/" + Path.GetFileName(resultFile));
                }
            }
            if (copied.Count > 0) result[job] = copied[0];
        }
        return result;
    }

    private static List<string> CopyManifests(Batch batch, string reportDir, List<string> warnings)
    {
        var copiedTargets = new List<string>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var usedNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var segment in batch.Segments)
        {
            var source = segment.ManifestPath;
            if (string.IsNullOrWhiteSpace(source) || !File.Exists(source)) continue;
            var full = Path.GetFullPath(source);
            if (!seen.Add(full)) continue;
            var prefix = !string.IsNullOrWhiteSpace(segment.JobId) ? segment.JobId! : segment.Id;
            var baseName = RunReportPaths.SafeRunId(prefix) + "__" + Path.GetFileName(full);
            // V3.29.128：分块组里多个产物同 JobId、清单同文件名时不再互相覆盖（追加 -2 / -3）。
            var name = baseName;
            for (var suffix = 2; !usedNames.Add(name); suffix++)
            {
                name = Path.GetFileNameWithoutExtension(baseName) + "-" + suffix + Path.GetExtension(baseName);
            }
            var target = Path.Combine(reportDir, "manifests", name);
            if (CopyFileIfExists(full, target, warnings)) copiedTargets.Add(target);
        }
        return copiedTargets;
    }

    private static bool CopyFileIfExists(string source, string target, List<string> warnings)
    {
        try
        {
            if (!File.Exists(source)) return false;
            const long limit = 32L * 1024 * 1024;
            var length = new FileInfo(source).Length;
            if (length > limit)
            {
                warnings.Add($"跳过超过 {limit / (1024 * 1024)}MB 的文件副本：{Path.GetFileName(source)}");
                return false;
            }
            Directory.CreateDirectory(Path.GetDirectoryName(target)!);
            File.Copy(source, target, overwrite: true);
            return true;
        }
        catch (Exception ex)
        {
            warnings.Add("复制失败：" + Path.GetFileName(source) + "（" + ex.GetType().Name + "）");
            return false;
        }
    }

    /// <summary>从引擎事件 JSONL 日志里把“资源节流”（挂起/占空比/温控等待）与“主动降质”（降档/低收益重试）分开计数。</summary>
    private static Dictionary<string, Dictionary<string, int>> ClassifyResourceEvents(IEnumerable<string> copiedFiles)
    {
        var throttling = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
        var quality = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
        foreach (var path in copiedFiles)
        {
            if (!File.Exists(path)) continue;
            foreach (var line in SafeReadLines(path))
            {
                if (string.IsNullOrWhiteSpace(line) || !line.Contains("\"event\"", StringComparison.Ordinal)) continue;
                try
                {
                    using var doc = JsonDocument.Parse(line);
                    if (!doc.RootElement.TryGetProperty("event", out var eventEl) || eventEl.ValueKind != JsonValueKind.String) continue;
                    var name = eventEl.GetString() ?? "";
                    var lower = name.ToLowerInvariant();
                    var isThrottle = lower.Contains("thermal-pause") || lower.Contains("thermal-wait")
                                     || lower.Contains("thermal-encode-pause") || lower.Contains("gpu-util-pause")
                                     || lower.Contains("gpu-util-wait") || lower.Contains("gpu-util-duty")
                                     || lower.Contains("thermal-sensor-missing");
                    var isQuality = lower.Contains("gpu-util-downshift") || lower.Contains("low-gain-retry");
                    if (isThrottle)
                    {
                        throttling[lower] = throttling.TryGetValue(lower, out var c) ? c + 1 : 1;
                    }
                    else if (isQuality)
                    {
                        quality[lower] = quality.TryGetValue(lower, out var c) ? c + 1 : 1;
                    }
                }
                catch
                {
                    // 非事件 JSON 行（普通引擎文本日志）忽略。
                }
            }
        }
        throttling["total"] = throttling.Values.Sum();
        quality["total"] = quality.Values.Sum();
        return new Dictionary<string, Dictionary<string, int>>
        {
            ["throttling"] = throttling,
            ["qualityReduction"] = quality
        };
    }

    private static ManifestData? ReadManifest(string? path)
    {
        if (string.IsNullOrWhiteSpace(path) || !File.Exists(path)) return null;
        try
        {
            using var doc = JsonDocument.Parse(File.ReadAllText(path, Encoding.UTF8));
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object) return null;
            var policy = Child(root, "policy");
            var output = Child(root, "output");
            var verification = Child(root, "verification");
            var tool = Child(root, "tool");

            // 三个引擎的 sidecar 字段层级不同：视频扁平、图片把策略放 policy / 尺寸放 output /
            // 版本放 tool / 验证放 verification、音频把编码结果放 codec/bitDepth，这里统一读。
            // 视频清单是扁平验证字段（validationVersion=数字 + 顶层 structureVerified/fullDecodeVerified/decodeVerifySkipped）。
            string? validation = Str(root, "validationLevel");
            if (validation is null)
            {
                var verObj = verification;
                var full = Bool(verObj is { } ver2 ? ver2 : root, "fullDecodeVerified");
                var structure = Bool(verObj is { } ver3 ? ver3 : root, "structureVerified");
                var skipNode = verObj is { } ver4
                    ? (ver4.TryGetProperty("decodeVerifySkipped", out var s1) ? s1 : (JsonElement?)null)
                    : (root.TryGetProperty("decodeVerifySkipped", out var s2) ? s2 : (JsonElement?)null);
                if (full == true) validation = "FULL_DECODE";
                else if (structure == true) validation = "STRUCTURE_ONLY";
                else if (skipNode is { ValueKind: JsonValueKind.True }) validation = "STRUCTURE_ONLY";
            }

            var rateControl = Str(root, "rateControl");
            // 与 VideoRunner 报表契约（V3.10.1）对齐：只有 AMF CQP 才把 QP 当质量目标并填 QpI/QpP，其余行留空。
            var isAmfCqp = string.Equals(rateControl, "CQP", StringComparison.OrdinalIgnoreCase);
            var outputFormat = Str(root, "targetFormat") ?? Str(policy, "targetFormat") ?? Str(output, "format") ?? Str(root, "codec") ?? Str(output, "codec");
            return new ManifestData
            {
                RequestedEncoder = Str(root, "encoder"),
                ActualEncoder = Str(root, "actualEncoder"),
                RateControl = rateControl,
                Preset = Str(root, "preset"),
                Profile = Str(root, "profile") ?? Str(policy, "profile"),
                OutputCodec = Str(root, "outputCodec") ?? Str(root, "codec") ?? Str(output, "codec"),
                OutputPixelFormat = Str(root, "outputPixelFormat") ?? Str(output, "pixelFormat"),
                BitDepth = Int(root, "bitDepth") ?? Int(output, "bitDepth"),
                TargetFormat = outputFormat,
                FfmpegVersion = Str(root, "ffmpegVersion") ?? Str(tool, "ffmpegVersion"),
                VipsVersion = Str(root, "vipsVersion") ?? Str(policy, "vipsVersion") ?? Str(tool, "vipsVersion"),
                EncoderParamHash = Str(root, "encoderParamHash"),
                ImagePolicyVersion = Str(root, "imagePolicyVersion") ?? Str(policy, "imagePolicyVersion"),
                AudioPolicyVersion = Str(root, "audioPolicyVersion"),
                ValidationLevel = validation,
                EffectiveCrf = Int(root, "effectiveCrf"),
                QpI = isAmfCqp ? Int(root, "amfQpI") : null,
                QpP = isAmfCqp ? Int(root, "amfQpP") : null,
                Width = Int(root, "outputWidth") ?? Int(root, "width") ?? Int(output, "width"),
                Height = Int(root, "outputHeight") ?? Int(root, "height") ?? Int(output, "height"),
                DurationSeconds = Num(root, "outputDurationSeconds") ?? Num(root, "durationSeconds"),
                FrameRate = Num(root, "sourceFps") ?? Num(root, "fps") ?? Num(root, "frameRate") ?? Num(root, "outputFps"),
                QualityTarget = isAmfCqp
                    ? (Str(root, "amfQpI") ?? Str(root, "amfQuality") ?? Str(root, "effectiveCrf") ?? Str(root, "crf"))
                    : (Str(root, "effectiveCrf") ?? Str(root, "quality") ?? Str(policy, "quality") ?? Str(root, "amfQuality") ?? Str(root, "crf"))
            };
        }
        catch
        {
            return null;
        }
    }

    private static JsonElement? Child(JsonElement root, string name)
    {
        if (root.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.Object) return value;
        return null;
    }

    private static bool? Bool(JsonElement? maybe, string name)
    {
        if (maybe is not { } root) return null;
        if (!root.TryGetProperty(name, out var value)) return null;
        return value.ValueKind switch { JsonValueKind.True => true, JsonValueKind.False => false, _ => null };
    }

    private static string? Str(JsonElement? maybe, string name)
    {
        if (maybe is not { } root) return null;
        if (!root.TryGetProperty(name, out var value)) return null;
        return value.ValueKind switch
        {
            JsonValueKind.String => value.GetString()?.Trim(),
            JsonValueKind.Number => value.GetRawText(),
            JsonValueKind.True => "true",
            JsonValueKind.False => "false",
            _ => null
        };
    }

    private static int? Int(JsonElement? maybe, string name)
    {
        if (maybe is not { } root) return null;
        if (!root.TryGetProperty(name, out var value)) return null;
        if (value.ValueKind == JsonValueKind.Number && value.TryGetInt32(out var n)) return n;
        if (value.ValueKind == JsonValueKind.String && int.TryParse(value.GetString(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var s)) return s;
        return null;
    }

    private static double? Num(JsonElement? maybe, string name)
    {
        if (maybe is not { } root) return null;
        if (!root.TryGetProperty(name, out var value)) return null;
        if (value.ValueKind == JsonValueKind.Number && value.TryGetDouble(out var d)) return d;
        if (value.ValueKind == JsonValueKind.String && double.TryParse(value.GetString(), NumberStyles.Float, CultureInfo.InvariantCulture, out var p)) return p;
        return null;
    }

    private static string? FirstText(params string?[] values)
    {
        foreach (var value in values)
        {
            if (!string.IsNullOrWhiteSpace(value)) return value.Trim();
        }
        return null;
    }

    private static bool IsSkippedRow(Dictionary<string, object?> row)
    {
        if (row.TryGetValue("IsSkipped", out var flag) && flag is true) return true;
        var status = row["Status"]?.ToString() ?? "";
        if (status.StartsWith("SKIPPED", StringComparison.OrdinalIgnoreCase)) return true;
        var state = row["State"]?.ToString() ?? "";
        return string.Equals(state, "Skipped", StringComparison.OrdinalIgnoreCase);
    }

    private static string StateFromRow(Batch batch, Dictionary<string, object?> row)
    {
        // 报告行没有 State 列：按原段（JobId/StartedUtc 对应）取状态；取不到则视作 Pending。
        var jobId = row["JobId"]?.ToString() ?? "";
        var seg = batch.Segments.FirstOrDefault(s => string.Equals(s.JobId ?? "", jobId, StringComparison.OrdinalIgnoreCase));
        return seg?.State.ToString() ?? "Pending";
    }

    private static bool rowContains(Dictionary<string, object?> row, string key, string needle) =>
        (row.TryGetValue(key, out var value) ? value?.ToString() ?? "" : "").Contains(needle, StringComparison.OrdinalIgnoreCase);

    private static double? ToDouble(object? value)
    {
        if (value is null) return null;
        if (value is double d) return d;
        if (value is float f) return f;
        if (value is decimal m) return (double)m;
        if (value is int i) return i;
        if (value is long l) return l;
        return double.TryParse(value.ToString(), NumberStyles.Float, CultureInfo.InvariantCulture, out var parsed) ? parsed : null;
    }

    private static double Median(List<double> sorted) =>
        sorted.Count == 0 ? 0 : sorted.Count % 2 == 1 ? sorted[sorted.Count / 2] : (sorted[sorted.Count / 2 - 1] + sorted[sorted.Count / 2]) / 2.0;

    private static string? Iso(DateTime? value) =>
        value?.ToUniversalTime().ToString("O", CultureInfo.InvariantCulture);

    private static void WriteFile(string dir, string name, string content, List<string> written)
    {
        var path = Path.Combine(dir, name);
        // V3.29.128：临时文件名带随机后缀，避免并发生成同一 RunId 时互相覆盖/抢同一个 .tmp。
        var temp = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
        // V3.29.128：CSV 带 UTF-8 BOM（与引擎侧 utf8BOM 报表一致，Excel 打开中文路径不乱码）；JSON/JSONL/MD 不带。
        var encoding = name.EndsWith(".csv", StringComparison.OrdinalIgnoreCase) ? new UTF8Encoding(true) : new UTF8Encoding(false);
        File.WriteAllText(temp, content, encoding);
        File.Move(temp, path, overwrite: true);
        written.Add(name);
    }

    private static IEnumerable<string> SafeReadLines(string path)
    {
        FileStream stream;
        try
        {
            // V3.29.129：流式逐行读（原先 File.ReadLines().ToArray() 会把整份文件先读进内存）；
            // 共享读避免队列进程正在写事件文件时整份读空。
            stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        }
        catch
        {
            yield break;
        }
        using (stream)
        using (var reader = new StreamReader(stream, Encoding.UTF8, detectEncodingFromByteOrderMarks: true))
        {
            while (true)
            {
                string? line;
                try { line = reader.ReadLine(); }
                catch { yield break; }
                if (line is null) yield break;
                yield return line;
            }
        }
    }

    private sealed class ManifestData
    {
        public string? RequestedEncoder { get; set; }
        public string? ActualEncoder { get; set; }
        public string? RateControl { get; set; }
        public string? Preset { get; set; }
        public string? Profile { get; set; }
        public string? OutputCodec { get; set; }
        public string? OutputPixelFormat { get; set; }
        public int? BitDepth { get; set; }
        public string? TargetFormat { get; set; }
        public string? FfmpegVersion { get; set; }
        public string? VipsVersion { get; set; }
        public string? EncoderParamHash { get; set; }
        public string? ImagePolicyVersion { get; set; }
        public string? AudioPolicyVersion { get; set; }
        public string? ValidationLevel { get; set; }
        public int? EffectiveCrf { get; set; }
        public int? QpI { get; set; }
        public int? QpP { get; set; }
        public int? Width { get; set; }
        public int? Height { get; set; }
        public double? DurationSeconds { get; set; }
        public double? FrameRate { get; set; }
        public string? QualityTarget { get; set; }
    }
}

/// <summary>ffmpeg / ffprobe / vips 版本探测，进程级缓存一次（报告生成不重复起进程）。</summary>
internal static class EngineVersionProbe
{
    private static readonly Lazy<IReadOnlyList<EngineVersionInfo>> Cached = new(Detect);
    public static IReadOnlyList<EngineVersionInfo> DetectCached() => Cached.Value;

    private static IReadOnlyList<EngineVersionInfo> Detect()
    {
        // V3.29.129：三个探测并发跑，最坏等待从 3×3s 降到 1×3s；结果仍按固定顺序输出。
        var probes = new[]
        {
            ("ffmpeg", "ffmpeg", "-version"),
            ("ffprobe", "ffprobe", "-version"),
            ("libvips", "vips", "--version")
        };
        var tasks = probes.Select(p => Task.Run(() =>
        {
            var (version, resolvedPath) = TryRun(p.Item2, p.Item3);
            return string.IsNullOrWhiteSpace(version)
                ? null
                : new EngineVersionInfo { Name = p.Item1, Version = version, Path = resolvedPath ?? p.Item2, Source = "probe" };
        })).ToArray();
        try { Task.WaitAll(tasks); } catch { /* 单个探测异常不影响其余 */ }
        var list = new List<EngineVersionInfo>();
        foreach (var task in tasks)
        {
            try
            {
                if (task.IsCompletedSuccessfully && task.Result is { } info) list.Add(info);
            }
            catch { /* 忽略单个探测失败 */ }
        }
        return list;
    }

    private static (string? Version, string? Path) TryRun(string file, string args)
    {
        string? resolvedPath = null;
        try
        {
            var psi = new ProcessStartInfo(file, args)
            {
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                UseShellExecute = false,
                CreateNoWindow = true
            };
            using var process = Process.Start(psi);
            if (process is null) return (null, null);
            try { resolvedPath = process.MainModule?.FileName; } catch { /* 尽力而为 */ }
            var stdout = process.StandardOutput.ReadToEndAsync();
            var stderr = process.StandardError.ReadToEndAsync();
            if (!process.WaitForExit(3000))
            {
                try { process.Kill(true); } catch { /* 尽力而为 */ }
                return (null, null);
            }
            var text = stdout.GetAwaiter().GetResult();
            if (string.IsNullOrWhiteSpace(text)) text = stderr.GetAwaiter().GetResult();
            var first = text.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries).FirstOrDefault()?.Trim();
            return (first is { Length: > 200 } ? first[..200] : first, resolvedPath);
        }
        catch
        {
            return (null, null);
        }
    }
}

/// <summary>
/// Review Bundle 导出（V3.29.127 Phase 3）：把报告目录打成 zip，不包含媒体文件；
/// <see cref="Export"/> 的 <c>sanitizePaths</c> 会把报告、日志、清单里的绝对路径替换成 &lt;abs&gt;/文件名，
/// 只保留根标签与相对文件名，避免分享复盘包泄露本机路径。
/// </summary>
public sealed class ReviewBundleResult
{
    public bool Ok { get; set; }
    public string? Error { get; set; }
    public string ZipPath { get; set; } = "";
    public int EntryCount { get; set; }
    public long Bytes { get; set; }
    public bool Sanitized { get; set; }
    public List<string> Entries { get; set; } = new();
}

public static class ReviewBundleExporter
{
    private static readonly HashSet<string> TextExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        ".json", ".jsonl", ".csv", ".md", ".txt", ".log", ".tsv", ".xml", ".yaml", ".yml"
    };

    // 复盘包永不打包媒体正文：即使报告目录里混进了媒体文件也直接跳过。
    private static readonly HashSet<string> ExcludedMediaExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        ".mp4", ".mkv", ".mov", ".avi", ".webm", ".m4v", ".ts", ".m2ts", ".mts", ".flv", ".wmv",
        ".jpg", ".jpeg", ".png", ".webp", ".gif", ".bmp", ".tif", ".tiff", ".heic", ".avif", ".jxl",
        ".mp3", ".aac", ".flac", ".wav", ".m4a", ".ogg", ".opus", ".wma", ".aiff", ".alac"
    };

    // V3.29.128：同时匹配反斜杠与正斜杠盘符路径（C:\... 与 C:/...、file:///C:/... 里的 C:/...）。
    private static readonly Regex DrivePathRegex = new(@"(?<![A-Za-z0-9])[A-Za-z]:[\\/][^\r\n""`,;|)\]]+", RegexOptions.Compiled);
    private static readonly Regex UncPathRegex = new(@"\\\\[^\s""`,;|)\]]+", RegexOptions.Compiled);

    public static ReviewBundleResult Export(string reportDirectory, string outputZipPath, bool sanitizePaths = false)
    {
        var result = new ReviewBundleResult { ZipPath = outputZipPath, Sanitized = sanitizePaths };
        try
        {
            var dir = Path.GetFullPath(reportDirectory);
            if (!Directory.Exists(dir))
            {
                result.Error = "报告目录不存在：" + dir;
                return result;
            }
            var zipPath = Path.GetFullPath(outputZipPath);
            Directory.CreateDirectory(Path.GetDirectoryName(zipPath)!);
            var files = Directory.EnumerateFiles(dir, "*", SearchOption.AllDirectories)
                .Select(f => (Full: f, Relative: Path.GetRelativePath(dir, f).Replace('\\', '/')))
                .Where(f => !string.Equals(f.Full, zipPath, StringComparison.OrdinalIgnoreCase))
                .Where(f => !f.Relative.EndsWith(".zip", StringComparison.OrdinalIgnoreCase) && !f.Relative.EndsWith(".tmp", StringComparison.OrdinalIgnoreCase))
                .Where(f => !ExcludedMediaExtensions.Contains(Path.GetExtension(f.Relative)))
                .OrderBy(f => f.Relative, StringComparer.OrdinalIgnoreCase)
                .ToList();

            // V3.29.129：不再把所有文件一次 ReadAllBytes 进内存（大日志/大量日志时内存随报告体积线性涨）。
            // 脱敏要先扫全部文本拿路径集合，所以分两遍按文件流式处理：第一遍逐个文本文件读入扫描后丢弃，
            // 第二遍打包时再逐个读/改写/流式拷贝，峰值内存只与最大单文件相当。
            var map = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            if (sanitizePaths)
            {
                var paths = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                foreach (var (full, relative) in files)
                {
                    if (!TextExtensions.Contains(Path.GetExtension(relative))) continue;
                    string text;
                    try { text = File.ReadAllText(full, Encoding.UTF8); }
                    catch { continue; }
                    CollectAbsolutePathsFromText(relative, text, paths);
                }
                foreach (var p in paths) map[p] = SanitizePathValue(p);
            }

            var temp = zipPath + ".tmp";
            if (File.Exists(temp)) File.Delete(temp);
            using (var stream = new FileStream(temp, FileMode.Create, FileAccess.ReadWrite))
            using (var archive = new ZipArchive(stream, ZipArchiveMode.Create, leaveOpen: false))
            {
                foreach (var (full, relative) in files)
                {
                    var ext = Path.GetExtension(relative);
                    byte[]? sanitizedBytes = null;
                    if (sanitizePaths && TextExtensions.Contains(ext))
                    {
                        string text;
                        try { text = File.ReadAllText(full, Encoding.UTF8); }
                        catch { continue; }
                        text = ext.Equals(".json", StringComparison.OrdinalIgnoreCase)
                            ? SanitizeJson(text, map)
                            : ext.Equals(".jsonl", StringComparison.OrdinalIgnoreCase)
                                ? SanitizeJsonLines(text, map)
                                : SanitizePlainText(text, map);
                        sanitizedBytes = new UTF8Encoding(false).GetBytes(text);
                    }
                    var entry = archive.CreateEntry(relative, CompressionLevel.Optimal);
                    using var entryStream = entry.Open();
                    if (sanitizedBytes is not null)
                    {
                        entryStream.Write(sanitizedBytes, 0, sanitizedBytes.Length);
                    }
                    else
                    {
                        using var source = new FileStream(full, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
                        source.CopyTo(entryStream, 81920);
                    }
                    result.Entries.Add(relative);
                }
            }
            File.Move(temp, zipPath, overwrite: true);
            result.Bytes = new FileInfo(zipPath).Length;
            result.EntryCount = result.Entries.Count;
            result.Ok = true;
            return result;
        }
        catch (Exception ex)
        {
            result.Error = ex.GetType().Name + ": " + ex.Message;
            try { if (File.Exists(outputZipPath + ".tmp")) File.Delete(outputZipPath + ".tmp"); } catch { /* 尽力而为 */ }
            return result;
        }
    }

    private static void CollectAbsolutePathsFromText(string relative, string text, HashSet<string> paths)
    {
        void ScanText(string content)
        {
            foreach (Match match in DrivePathRegex.Matches(content))
            {
                var candidate = StripTrailingPunctuation(match.Value);
                if (LooksAbsolute(candidate)) paths.Add(candidate);
            }
            foreach (Match match in UncPathRegex.Matches(content))
            {
                var candidate = StripTrailingPunctuation(match.Value);
                if (LooksAbsolute(candidate)) paths.Add(candidate);
            }
        }

        var ext = Path.GetExtension(relative);
        if (ext.Equals(".json", StringComparison.OrdinalIgnoreCase))
        {
            try
            {
                var node = JsonNode.Parse(text);
                CollectFromNode(node, paths);
            }
            catch
            {
                ScanText(text);
            }
        }
        else if (ext.Equals(".jsonl", StringComparison.OrdinalIgnoreCase))
        {
            foreach (var line in text.Split('\n'))
            {
                if (string.IsNullOrWhiteSpace(line)) continue;
                try { CollectFromNode(JsonNode.Parse(line), paths); }
                catch { ScanText(line); }
            }
        }
        else
        {
            ScanText(text);
        }
    }

    private static void CollectFromNode(JsonNode? node, HashSet<string> paths)
    {
        if (node is JsonObject obj)
        {
            foreach (var kv in obj) CollectFromNode(kv.Value, paths);
        }
        else if (node is JsonArray array)
        {
            foreach (var item in array) CollectFromNode(item, paths);
        }
        else if (node is JsonValue value && value.TryGetValue<string>(out var text))
        {
            if (LooksAbsolute(text)) paths.Add(text.Trim());
            else
            {
                foreach (Match match in DrivePathRegex.Matches(text))
                {
                    var candidate = StripTrailingPunctuation(match.Value);
                    if (LooksAbsolute(candidate)) paths.Add(candidate);
                }
                foreach (Match match in UncPathRegex.Matches(text))
                {
                    var candidate = StripTrailingPunctuation(match.Value);
                    if (LooksAbsolute(candidate)) paths.Add(candidate);
                }
            }
        }
    }

    private static bool LooksAbsolute(string text) =>
        (!string.IsNullOrWhiteSpace(text) && text.Length >= 3 && char.IsLetter(text[0]) && text[1] == ':' && (text[2] == '\\' || text[2] == '/'))
        || text.StartsWith(@"\\", StringComparison.Ordinal);

    private static string StripTrailingPunctuation(string text) => text.TrimEnd('.', ')', ']', '。', '，', '；', '：');

    private static string SanitizePathValue(string path)
    {
        var trimmed = path.Trim().Trim('"');
        var name = "";
        try { name = Path.GetFileName(trimmed.TrimEnd('\\', '/')); }
        catch { name = ""; }
        if (string.IsNullOrWhiteSpace(name)) name = "root";
        return "<abs>/" + name;
    }

    private static string SanitizeJson(string text, Dictionary<string, string> map)
    {
        try
        {
            var node = JsonNode.Parse(text);
            var sanitized = SanitizeNode(node, map);
            return sanitized?.ToJsonString(new JsonSerializerOptions
            {
                WriteIndented = true,
                Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
            }) ?? "null";
        }
        catch
        {
            return SanitizePlainText(text, map);
        }
    }

    private static string SanitizeJsonLines(string text, Dictionary<string, string> map)
    {
        var lines = new List<string>();
        foreach (var line in text.Split('\n'))
        {
            if (string.IsNullOrWhiteSpace(line)) continue;
            try
            {
                var node = SanitizeNode(JsonNode.Parse(line), map);
                lines.Add(node?.ToJsonString(new JsonSerializerOptions { Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping }) ?? "null");
            }
            catch
            {
                lines.Add(SanitizePlainText(line, map));
            }
        }
        return string.Join("\n", lines) + (lines.Count > 0 ? "\n" : "");
    }

    private static JsonNode? SanitizeNode(JsonNode? node, Dictionary<string, string> map)
    {
        if (node is JsonObject obj)
        {
            var copy = new JsonObject();
            foreach (var kv in obj)
            {
                copy[kv.Key] = SanitizeNode(kv.Value, map);
            }
            return copy;
        }
        if (node is JsonArray array)
        {
            var copy = new JsonArray();
            foreach (var item in array) copy.Add(SanitizeNode(item, map));
            return copy;
        }
        if (node is JsonValue value && value.TryGetValue<string>(out var text))
        {
            return JsonValue.Create(SanitizeString(text, map));
        }
        return node?.DeepClone();
    }

    private static string SanitizeString(string text, Dictionary<string, string> map)
    {
        if (LooksAbsolute(text.Trim()) && map.TryGetValue(text.Trim(), out var mapped)) return mapped;
        foreach (var kv in map.OrderByDescending(k => k.Key.Length))
        {
            if (text.Contains(kv.Key, StringComparison.OrdinalIgnoreCase))
            {
                text = text.Replace(kv.Key, kv.Value, StringComparison.OrdinalIgnoreCase);
            }
        }
        text = DrivePathRegex.Replace(text, "<abs>");
        text = UncPathRegex.Replace(text, "<abs>");
        return RedactHostAndUser(text);
    }

    /// <summary>
    /// V3.29.128：脱敏不只去盘符路径——机器名替换为 &lt;host&gt;，用户目录段里的用户名替换为 &lt;user&gt;。
    /// 用户名只按路径段匹配（[\\/]Users[\\/]&lt;name&gt;[\\/]），不做全局子串替换，避免短用户名误伤正文。
    /// </summary>
    private static string RedactHostAndUser(string text)
    {
        var host = Environment.MachineName;
        if (!string.IsNullOrWhiteSpace(host) && host.Length >= 3)
        {
            text = Regex.Replace(text, "(?<![A-Za-z0-9])" + Regex.Escape(host) + "(?![A-Za-z0-9])", "<host>", RegexOptions.IgnoreCase);
        }
        var user = Environment.UserName;
        if (!string.IsNullOrWhiteSpace(user))
        {
            text = Regex.Replace(text, @"([\\/]Users[\\/])" + Regex.Escape(user) + @"(?=[\\/])", "$1<user>", RegexOptions.IgnoreCase);
        }
        return text;
    }

    private static string SanitizePlainText(string text, Dictionary<string, string> map)
    {
        var result = SanitizeString(text, map);
        return result;
    }
}