using System.IO.Compression;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Fbe.Queue.Core;
using Terminal.Gui.Drivers;
using Terminal.Gui.Input;

namespace Fbe.Tui;

public static partial class SelfTest
{
    /// <summary>
    /// V3.29.127 Phase 3：RunReport / Review Bundle / 配置快照。
    /// 纯文件断言：构造一个含视频成功、图片低收益跳过、音频变大、音频失败 4 段的批次，
    /// 校验报告文件齐全、计数/字节/实际编码器/资源事件分离、CSV 转义、路径脱敏与媒体不入包。
    /// </summary>
    private static void CoreReportChecks(string work, string repoRoot, string logs)
    {
        var parseReport = Program.Parse(new[] { "report", "abc123", "--report-dir", Path.Combine(work, "r-dir"), "--json" });
        var parseBundle = Program.Parse(new[] { "bundle", "--out", Path.Combine(work, "r.zip"), "--sanitize", "--json" });
        Add("报告", "CLI 解析 report / bundle 与 --report-dir / --sanitize",
            parseReport.Error is null && parseReport.Command == "report" && parseReport.Paths.FirstOrDefault() == "abc123"
            && parseReport.ReportDir == Path.GetFullPath(Path.Combine(work, "r-dir")) && parseReport.Flags.Contains("--json")
            && parseBundle.Error is null && parseBundle.Command == "bundle"
            && parseBundle.Output == Path.GetFullPath(Path.Combine(work, "r.zip")) && parseBundle.Flags.Contains("--sanitize"),
            $"report={parseReport.Error ?? parseReport.Command} bundle={parseBundle.Error ?? parseBundle.Command}");

        Add("报告", "TUI Ctrl+B 复盘包快捷键（KeyCode.B / 0x02，不误命中裸字母）",
            QueueTui.IsReportBundleShortcut(new Key(KeyCode.B | KeyCode.CtrlMask))
            && QueueTui.IsReportBundleShortcut(new Key((KeyCode)'\u0002' | KeyCode.CtrlMask))
            && !QueueTui.IsReportBundleShortcut(new Key(KeyCode.B))
            && !QueueTui.IsReportBundleShortcut(new Key(KeyCode.Z | KeyCode.CtrlMask)),
            "Ctrl+B / Ctrl+Shift+B / 0x02 命中，裸字母与其它 Ctrl 组合不命中");

        var baseDir = Path.Combine(work, "report-selftest");
        var reportRoot = Path.Combine(baseDir, "Reports");
        var reportLogs = Path.Combine(baseDir, "logs");
        var reportJobs = Path.Combine(baseDir, "jobs");
        var manifestDir = Path.Combine(baseDir, "manifests-src");
        Directory.CreateDirectory(reportLogs);
        Directory.CreateDirectory(reportJobs);
        Directory.CreateDirectory(manifestDir);
        var videoManifest = Path.Combine(manifestDir, "v1.hevc.mp4.manifest.json");
        var imageManifest = Path.Combine(manifestDir, "i1.jpg.manifest.json");
        File.WriteAllText(videoManifest, """
            {
              "profile": "movie",
              "encoder": "auto",
              "actualEncoder": "amf-hevc",
              "rateControl": "cqp",
              "amfQuality": "22",
              "amfQpI": 22,
              "amfQpP": 24,
              "preset": "balanced",
              "outputCodec": "hevc",
              "outputPixelFormat": "yuv420p",
              "bitDepth": 8,
              "outputWidth": 1920,
              "outputHeight": 1080,
              "outputDurationSeconds": 12.5,
              "fps": 60,
              "ffmpegVersion": "ffmpeg version 8.0-selftest",
              "encoderParamHash": "paramhash-selftest",
              "validationLevel": "FULL_DECODE"
            }
            """);
        File.WriteAllText(imageManifest, """
            {
              "imagePolicyVersion": "image-policy-v1",
              "policy": {
                "imagePolicyVersion": "image-policy-v1",
                "profile": "photo",
                "targetFormat": "jpg",
                "quality": 82,
                "vipsVersion": "vips 8.16-selftest"
              },
              "output": { "width": 4000, "height": 3000, "format": "jpg" },
              "verification": { "structureVerified": true, "fullDecodeVerified": false },
              "tool": { "vipsVersion": "vips 8.16-selftest" }
            }
            """);
        var queueLog = Path.Combine(reportLogs, "queue-job-video.log");
        File.WriteAllText(queueLog, "queue log line for job-video\n");
        var engineLogDir = Path.Combine(reportLogs, "jobs", "job-video");
        Directory.CreateDirectory(engineLogDir);
        File.WriteAllText(Path.Combine(engineLogDir, "events-video.jsonl"), """
            {"timestamp":"2026-12-21T00:00:01Z","event":"thermal-pause","jobId":"job-video","message":"降温等待"}
            {"timestamp":"2026-12-21T00:00:02Z","event":"gpu-util-downshift","jobId":"job-video","message":"越线降档","steps":1}
            """);
        var jobResultPath = Path.Combine(reportJobs, "job-video.result.json");
        File.WriteAllText(jobResultPath, """{"jobId":"job-video","runId":"engine-run-1","status":"completed"}""");

        var queueEventsPath = Path.Combine(baseDir, "queue-events.jsonl");
        var created = DateTime.UtcNow.AddMinutes(-3);
        File.WriteAllText(queueEventsPath,
            "{\"timestampUtc\":\"" + created.AddSeconds(1).ToString("O") + "\",\"type\":\"add\",\"payload\":{\"count\":4}}\n" +
            "{\"timestampUtc\":\"" + created.AddSeconds(2).ToString("O") + "\",\"type\":\"segment-finish\",\"payload\":{\"jobId\":\"job-video\",\"exitCode\":0}}\n" +
            "{\"timestampUtc\":\"" + created.AddSeconds(3).ToString("O") + "\",\"type\":\"segment-finish\",\"payload\":{\"jobId\":\"foreign-job\",\"exitCode\":0}}\n");

        var videoSource = Path.Combine(baseDir, "in", "clip,one.mp4");
        var batch = new Batch
        {
            Id = "selftest-report-batch-0123456789",
            MediaKind = MediaKind.Mixed,
            State = BatchState.Completed,
            CreatedUtc = created,
            Settings = new BatchSettings
            {
                Mode = "video-movie",
                VideoEncoder = "auto",
                VideoProfile = "movie",
                VideoAmfQpI = 22,
                VideoAmfQpP = 24,
                ImageProfile = "photo",
                ImageTargetFormat = "jpg",
                ImageQuality = 82,
                OutputMode = "external",
                OutputRoot = Path.Combine(baseDir, "out")
            }
        };
        batch.Segments.Add(new Segment
        {
            Id = "seg-v1", Kind = MediaKind.Video, State = SegmentState.Completed, JobId = "job-video",
            PlannedEncoder = "amf-hevc", Encoder = "amf-hevc", Inputs = { videoSource },
            OutputPath = Path.Combine(baseDir, "out", "clip,one.hevc.mp4"), ManifestPath = videoManifest,
            SourceBytes = 1_000_000, OutputBytes = 400_000, FileStatus = "COMPLETED", ValidationLevel = "FULL_DECODE",
            Fps = 60, Speed = 1.5, StartedUtc = created.AddSeconds(10), FinishedUtc = created.AddSeconds(20)
        });
        batch.Segments.Add(new Segment
        {
            Id = "seg-i1", Kind = MediaKind.Image, State = SegmentState.Completed, JobId = "job-image",
            PlannedEncoder = "libvips", Inputs = { Path.Combine(baseDir, "in", "photo.jpg") },
            OutputPath = Path.Combine(baseDir, "out", "photo.optimized.jpg"), ManifestPath = imageManifest,
            SourceBytes = 900_000, OutputBytes = 800_000, FileStatus = "SKIPPED_GAIN_BELOW_THRESHOLD",
            SkipReason = "GAIN_BELOW_THRESHOLD（收益不足）", ValidationLevel = "STRUCTURE_ONLY",
            StartedUtc = created.AddSeconds(21), FinishedUtc = created.AddSeconds(23)
        });
        batch.Segments.Add(new Segment
        {
            Id = "seg-a1", Kind = MediaKind.Audio, State = SegmentState.Completed, JobId = "job-audio-bigger",
            PlannedEncoder = "ffmpeg", Encoder = "ffmpeg", Inputs = { Path.Combine(baseDir, "in", "song.wav") },
            OutputPath = Path.Combine(baseDir, "out", "song.optimized.flac"),
            SourceBytes = 500_000, OutputBytes = 600_000, FileStatus = "COMPLETED", ValidationLevel = "STRUCTURE",
            StartedUtc = created.AddSeconds(24), FinishedUtc = created.AddSeconds(26)
        });
        batch.Segments.Add(new Segment
        {
            Id = "seg-a2", Kind = MediaKind.Audio, State = SegmentState.Failed, JobId = "job-audio-fail",
            Inputs = { Path.Combine(baseDir, "in", "broken.wav") },
            SourceBytes = 200_000, FailureReason = "FFMPEG_EXIT_1",
            StartedUtc = created.AddSeconds(27), FinishedUtc = created.AddSeconds(28)
        });

        var snapshot = new QueueSnapshot { QueueId = "queue-selftest", CurrentBatch = batch };
        var options = new RunReportOptions
        {
            ReportRoot = reportRoot,
            QueueId = "queue-selftest",
            AppVersion = "V-selftest",
            LogDirectory = reportLogs,
            EventsPath = queueEventsPath,
            JobsDirectory = reportJobs,
            StateDirectory = Path.Combine(baseDir, "state"),
            ProbeEngines = false,
            EngineVersions = new[]
            {
                new EngineVersionInfo { Name = "ffmpeg", Version = "ffmpeg version 8.0-selftest", Source = "injected" },
                new EngineVersionInfo { Name = "libvips", Version = "vips 8.16-selftest", Source = "injected" }
            }
        };
        var report = RunReportWriter.Write(snapshot, batch, options);
        var reportDir = report.ReportDirectory;
        var required = new[]
        {
            "run-summary.json", "run-summary.md", "jobs.csv", "events.jsonl",
            "environment.json", "settings-snapshot.json", "engine-versions.json"
        };
        var missing = required.Where(name => !File.Exists(Path.Combine(reportDir, name))).ToList();
        Add("报告", "RunReport 文件齐全（summary/CSV/事件/环境/配置快照/引擎版本 + logs/manifests 副本）",
            report.Ok && missing.Count == 0
            && File.Exists(Path.Combine(reportDir, "logs", "job-video", "queue-job-video.log"))
            && File.Exists(Path.Combine(reportDir, "logs", "job-video", "events-video.jsonl"))
            && File.Exists(Path.Combine(reportDir, "logs", "job-video", "job", "job-video.result.json"))
            && Directory.EnumerateFiles(Path.Combine(reportDir, "manifests")).Count() == 2
            && !Directory.EnumerateFiles(reportDir, "*.mp4", SearchOption.AllDirectories).Any(),
            report.Ok ? $"缺={string.Join(",", missing)} files={report.Files.Count} warnings={report.Warnings.Count}" : report.Error ?? "fail");

        using var summaryDoc = JsonDocument.Parse(File.ReadAllText(Path.Combine(reportDir, "run-summary.json")));
        var root = summaryDoc.RootElement;
        var counts = root.GetProperty("counts");
        var bytes = root.GetProperty("bytes");
        var resources = root.GetProperty("resources");
        var throttling = resources.GetProperty("throttling").GetProperty("total").GetInt32();
        var quality = resources.GetProperty("qualityReduction").GetProperty("total").GetInt32();
        Add("报告", "摘要计数/字节/最差收益/变大项/错误项口径正确",
            counts.GetProperty("total").GetInt32() == 4
            && counts.GetProperty("completed").GetInt32() == 2
            && counts.GetProperty("skipped").GetInt32() == 1
            && counts.GetProperty("failed").GetInt32() == 1
            && bytes.GetProperty("sourceBytes").GetInt64() == 1_500_000
            && bytes.GetProperty("outputBytes").GetInt64() == 1_000_000
            && bytes.GetProperty("savedBytes").GetInt64() == 500_000
            && root.GetProperty("largerThanSource").GetArrayLength() == 1
            && root.GetProperty("lowGainSkipped").GetArrayLength() == 1
            && root.GetProperty("worstGain").GetProperty("reductionPercent").GetDouble() < 0
            && root.GetProperty("bestGain").GetProperty("reductionPercent").GetDouble() > 50
            && root.GetProperty("errors").EnumerateArray().Any(e => e.GetProperty("errorCode").GetString() == "FFMPEG_EXIT_1")
            && throttling == 1 && quality == 1,
            $"counts={counts} bytes={bytes} 节流={throttling} 降质={quality}");

        var csv = File.ReadAllText(Path.Combine(reportDir, "jobs.csv"));
        var csvLines = csv.Split('\n', StringSplitOptions.RemoveEmptyEntries);
        var settingsText = File.ReadAllText(Path.Combine(reportDir, "settings-snapshot.json"));
        var eventsText = File.ReadAllText(Path.Combine(reportDir, "events.jsonl"));
        var eventLines = eventsText.Split('\n', StringSplitOptions.RemoveEmptyEntries);
        var envelopesOk = eventLines.All(line =>
        {
            try
            {
                using var doc = JsonDocument.Parse(line);
                var r = doc.RootElement;
                return r.TryGetProperty("timestampUtc", out _) && r.TryGetProperty("runId", out _)
                       && r.TryGetProperty("queueId", out _) && r.TryGetProperty("jobId", out _)
                       && r.TryGetProperty("mediaKind", out _) && r.TryGetProperty("event", out _)
                       && r.TryGetProperty("data", out _);
            }
            catch { return false; }
        });
        using var settingsDoc = JsonDocument.Parse(settingsText);
        var effective = settingsDoc.RootElement.GetProperty("effectiveParameters");
        var videoEffective = effective.EnumerateArray().First(e => e.GetProperty("jobId").GetString() == "job-video");
        var imageEffective = effective.EnumerateArray().First(e => e.GetProperty("jobId").GetString() == "job-image");
        Add("报告", "jobs.csv 表头/转义/实际编码器参数与 events.jsonl 统一信封",
            csvLines.Length == 5
            && csvLines[0].Trim() == string.Join(",", RunReportWriter.CsvColumns)
            && csv.Contains("\"" + videoSource + "\"")
            && csv.Contains("amf-hevc")
            && videoEffective.GetProperty("actualEncoder").GetString() == "amf-hevc"
            && videoEffective.GetProperty("amfQpI").GetInt32() == 22
            && videoEffective.GetProperty("amfQpP").GetInt32() == 24
            && imageEffective.GetProperty("targetFormat").GetString() == "jpg"
            && imageEffective.GetProperty("qualityTarget").GetString() == "82"
            && imageEffective.GetProperty("validationLevel").GetString() == "STRUCTURE_ONLY"
            && (imageEffective.GetProperty("vipsVersion").GetString() ?? "").Contains("8.16-selftest")
            && envelopesOk
            && eventsText.Contains("\"event\":\"job-enqueued\"")
            && eventsText.Contains("\"event\":\"job-complete\"")
            && eventsText.Contains("\"event\":\"job-skipped\"")
            && eventsText.Contains("\"event\":\"job-failed\"")
            && !eventsText.Contains("foreign-job"),
            $"csv行={csvLines.Length} events={eventLines.Length} envelope={envelopesOk}");

        var sigBase = RunReportWriter.ComputeSettingsSignature(batch.Settings);
        var moved = batch.Settings.Clone();
        moved.OutputRoot = Path.Combine(baseDir, "another-output");
        moved.OutputMode = "source";
        moved.MirrorRoot = Path.Combine(baseDir, "another-mirror");
        var sigMoved = RunReportWriter.ComputeSettingsSignature(moved);
        var reportB = RunReportPaths.ReportDirectory(Path.Combine(baseDir, "Reports2"), batch.Id);
        var sigPath = RunReportWriter.ComputeSettingsSignature(batch.Settings);
        Add("报告", "配置签名只覆盖媒体策略：换输出根/输出方式/镜像根/报告目录不改签名",
            sigBase.Length == 64 && sigBase == sigMoved && sigBase == sigPath && reportB.Contains("Reports2"),
            $"base={sigBase[..12]} moved={sigMoved[..12]} path={sigPath[..12]}");

        using (var versionsDoc = JsonDocument.Parse(File.ReadAllText(Path.Combine(reportDir, "engine-versions.json"))))
        {
            var tools = versionsDoc.RootElement.GetProperty("tools");
            Add("报告", "engine-versions.json 汇总清单与探测到的实际编码器版本",
                tools.EnumerateArray().Any(t => t.GetProperty("name").GetString() == "ffmpeg" && (t.GetProperty("version").GetString() ?? "").Contains("8.0-selftest"))
                && tools.EnumerateArray().Any(t => t.GetProperty("name").GetString() == "libvips" && (t.GetProperty("version").GetString() ?? "").Contains("8.16-selftest")),
                tools.ToString());
        }

        // 故意在报告目录放一个"媒体文件"：复盘包必须跳过它，且脱敏后不含任何盘符绝对路径。
        File.WriteAllText(Path.Combine(reportDir, "stray-should-not-pack.mp4"), "not real media");
        var sanitizedZip = Path.Combine(baseDir, "bundle-sanitized.zip");
        var bundle = ReviewBundleExporter.Export(reportDir, sanitizedZip, sanitizePaths: true);
        var entries = new List<string>();
        var textBlob = new StringBuilder();
        if (bundle.Ok)
        {
            using var archive = ZipFile.OpenRead(sanitizedZip);
            foreach (var entry in archive.Entries)
            {
                entries.Add(entry.FullName);
                if (entry.FullName.EndsWith(".mp4", StringComparison.OrdinalIgnoreCase)) continue;
                using var reader = new StreamReader(entry.Open(), Encoding.UTF8);
                textBlob.AppendLine(reader.ReadToEnd());
            }
        }
        var allText = textBlob.ToString();
        var driveLeak = Regex.IsMatch(allText, @"[A-Za-z]:\\");
        var workLeak = allText.Contains(Path.GetFullPath(work), StringComparison.OrdinalIgnoreCase);
        Add("报告", "Review Bundle 可独立解压读取、不含媒体、脱敏后无绝对路径",
            bundle.Ok && bundle.Sanitized
            && entries.Contains("run-summary.json") && entries.Contains("jobs.csv") && entries.Contains("events.jsonl")
            && entries.Contains("settings-snapshot.json") && entries.Contains("manifests/job-video__" + Path.GetFileName(videoManifest))
            && entries.Any(e => e.StartsWith("logs/job-video/", StringComparison.OrdinalIgnoreCase))
            && !entries.Any(e => e.EndsWith(".mp4", StringComparison.OrdinalIgnoreCase))
            && !driveLeak && !workLeak && allText.Contains("<abs>/"),
            bundle.Ok ? $"entries={entries.Count} driveLeak={driveLeak} workLeak={workLeak} absTag={allText.Contains("<abs>/")}" : bundle.Error ?? "fail");

        // QueueService 包装：按批次前缀定位并生成报告，再导出复盘包。
        var svcState = Path.Combine(baseDir, "svc-state");
        var svcStore = new QueueStore(svcState);
        svcStore.Save(new QueueSnapshot { QueueId = "queue-svc", CurrentBatch = batch.DeepClone() });
        using var service = new QueueService(svcStore, repoRoot, reportLogs) { AppVersion = "V-svc" };
        var svcReport = service.GenerateReport(batch.Id[..12], Path.Combine(baseDir, "svc-reports"), probeEngines: false);
        var svcZip = Path.Combine(baseDir, "svc-bundle.zip");
        var svcBundle = service.ExportReviewBundle(batch.Id, svcZip, sanitizePaths: true, reportRoot: Path.Combine(baseDir, "svc-reports"));
        Add("报告", "QueueService.GenerateReport / ExportReviewBundle 支持批次前缀与复盘包导出",
            svcReport.Ok && File.Exists(Path.Combine(svcReport.ReportDirectory, "run-summary.json"))
            && svcBundle.Ok && File.Exists(svcZip) && svcBundle.EntryCount >= required.Length,
            $"report={svcReport.Ok} dir={svcReport.ReportDirectory} bundle={svcBundle.Ok} entries={svcBundle.EntryCount}");
    }
}