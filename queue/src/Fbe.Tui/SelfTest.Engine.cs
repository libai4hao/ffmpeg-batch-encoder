using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Fbe.Queue.Core;
using Terminal.Gui.Drivers;
using Terminal.Gui.Input;

namespace Fbe.Tui;

public static partial class SelfTest
{
    // ---------------- 真实引擎端到端 ----------------

    private static void EngineChecks(string state, string repoRoot, string logs, string work, string inputs,
        Dictionary<string, string> before)
    {
        var stateC = Path.Combine(state, "c");
        var store = new QueueStore(stateC);
        using var service = new QueueService(store, repoRoot, logs);

        var audioDir = Path.Combine(work, "in-audio");
        Directory.CreateDirectory(audioDir);
        for (var i = 1; i <= 3; i++)
        {
            RunFfmpeg($"-y -hide_banner -loglevel error -f lavfi -i sine=frequency={400 + i * 20}:duration=3:sample_rate=44100 \"{Path.Combine(audioDir, $"a{i}.wav")}\"");
        }

        var extraAudio = Path.Combine(work, "in-audio-extra");
        Directory.CreateDirectory(extraAudio);
        RunFfmpeg($"-y -hide_banner -loglevel error -f lavfi -i sine=frequency=880:duration=3:sample_rate=44100 \"{Path.Combine(extraAudio, "b1.wav")}\"");

        var videoDir = Path.Combine(work, "in-video");
        Directory.CreateDirectory(videoDir);
        RunFfmpeg($"-y -hide_banner -loglevel error -f lavfi -i testsrc=duration=2:size=160x120:rate=10 -f lavfi -i sine=frequency=440:duration=2 -c:v libx264 -preset ultrafast -pix_fmt yuv420p -c:a aac -shortest \"{Path.Combine(videoDir, "v1.mp4")}\"");

        var imageDir = Path.Combine(work, "in-image");
        Directory.CreateDirectory(imageDir);
        RunFfmpeg($"-y -hide_banner -loglevel error -f lavfi -i testsrc=size=640x480:rate=1 -frames:v 1 \"{Path.Combine(imageDir, "i1.jpg")}\"");

        var outRoot = Path.Combine(work, "out");
        Directory.CreateDirectory(outRoot);

        var settings = new BatchSettings
        {
            OutputMode = "external",
            OutputRoot = outRoot,
            AudioPreset = "archive",
            VideoProfile = "live",
            VideoMinGainPercent = 0,
            ImageProfile = "photo"
        };

        var audioBefore = SnapshotHashes(audioDir);
        var videoBefore = SnapshotHashes(videoDir);
        var imageBefore = SnapshotHashes(imageDir);

        // E0 预检走的是引擎 -Plan：它比正式编码早得多，CSV 行里引用的 $script: 变量若只在
        // "每个文件开始时"初始化，-Plan 路径就会在 StrictMode 下抛"变量未设置"，而这条路径
        // 在 V3.29.2 之前没有任何端到端覆盖（V3.29.4 实跑动漫预检才发现）。
        var pfStore = new QueueStore(Path.Combine(state, "preflight-plan"));
        var pfService = new PreflightService(pfStore, repoRoot, logs);
        var pfSettings = new BatchSettings
        {
            OutputMode = "external",
            OutputRoot = outRoot,
            VideoProfile = "live",
            VideoMinGainPercent = 0
        };
        var pf = pfService.Run(new[] { videoDir }, new PreflightOptions { Settings = pfSettings });
        Add("引擎 E0", "视频预检（引擎 -Plan）跑通并拿到 plannedEncoder",
            pf.Ok && pf.Files.Count > 0 && !string.IsNullOrEmpty(pf.Files[0].PlannedEncoder),
            $"ok={pf.Ok} 文件={pf.Files.Count} 编码器={(pf.Files.Count > 0 ? pf.Files[0].PlannedEncoder ?? "(空)" : "(无)")} 阻塞={string.Join(" | ", pf.Blocking)}");

        // E1 音频端到端 + 运行中追加 + 运行中拒绝其它类型
        var add = service.Add(new[] { audioDir }, settings);
        Add("引擎 E1", "音频入队（每文件一个 Segment）",
            add.AcceptedCount == 3 && service.CurrentBatch?.Segments.Count == 3,
            $"接受 {add.AcceptedCount}");

        service.StartWorker();
        service.Start();

        var appended = false;
        var rejectedOther = false;
        var deadline = DateTime.UtcNow.AddMinutes(3);
        while (DateTime.UtcNow < deadline)
        {
            var batch = service.CurrentBatch;
            if (batch is null) break;
            var running = batch.Segments.Any(s => s.State == SegmentState.Running);

            if (running && !appended)
            {
                var appendOutcome = service.Add(new[] { extraAudio }, settings);
                appended = appendOutcome.Appended && appendOutcome.AcceptedCount == 1;
            }

            if (running && !rejectedOther)
            {
                var otherOutcome = service.Add(new[] { imageDir }, settings);
                rejectedOther = otherOutcome.AcceptedCount == 0 &&
                                otherOutcome.Import.Rejected.Any(r => r.Reason == RejectReason.TypeMismatch);
            }

            if (!batch.HasActiveSegments()) break;
            Thread.Sleep(300);
        }

        var finalBatch = service.CurrentBatch;
        // 段先变终态、worker 随后才 Recompute 释放类型锁；这里给锁一个很短的收尾窗口，避免读早一拍。
        for (var i = 0; i < 30 && service.LockedMediaKind != MediaKind.None; i++) Thread.Sleep(100);
        Add("引擎 E2", "运行中追加同类型（当前 FFmpeg 不重启）",
            appended, appended ? "追加成功" : "未观察到运行中追加");
        Add("引擎 E3", "运行中加其它类型被拒绝",
            rejectedOther, rejectedOther ? "图片被拒绝" : "未观察到拒绝");
        Add("引擎 E1", "音频批次全部结束（完成或跳过）且类型锁释放",
            finalBatch is not null && finalBatch.Segments.All(s => s.State is SegmentState.Completed or SegmentState.Skipped)
            && service.LockedMediaKind == MediaKind.None,
            $"完成 {finalBatch?.CountOf(SegmentState.Completed)} + 跳过 {finalBatch?.CountOf(SegmentState.Skipped)} / 共 {finalBatch?.Segments.Count}，锁={service.LockedMediaKind}");

        var audioAfter = SnapshotHashes(audioDir);
        var audioChanged = audioBefore.Keys.Where(k => audioAfter.GetValueOrDefault(k) != audioBefore[k]).ToList();
        Add("源文件保护", "音频编码前后源 SHA-256 不变", audioChanged.Count == 0,
            audioChanged.Count == 0 ? $"{audioBefore.Count} 个文件一致" : string.Join(", ", audioChanged));

        var audioOutputs = Directory.Exists(outRoot)
            ? Directory.GetFiles(outRoot, "*.flac", SearchOption.AllDirectories).Length
            : 0;
        Add("引擎 E1", "音频产物已发布", audioOutputs >= 1, $"{audioOutputs} 个 .flac");

        // V3.29.54（§4.6）：上面那组断言只证明"读"对；这里看真实引擎"写"对没有——
        // 一个 job 的 result.json 与 progress 每一行都必须带 schemaVersion=1 / engine=audio。
        var jobsDir = Path.Combine(stateC, "jobs");
        var resultPaths = Directory.Exists(jobsDir) ? Directory.GetFiles(jobsDir, "*.result.json") : Array.Empty<string>();
        var badResults = new List<string>();
        var checkedResults = 0;
        foreach (var path in resultPaths)
        {
            try
            {
                using var doc = JsonDocument.Parse(File.ReadAllText(path, Encoding.UTF8));
                checkedResults++;
                var root = doc.RootElement;
                var sv = root.TryGetProperty("schemaVersion", out var svEl) && svEl.ValueKind == JsonValueKind.Number
                    ? svEl.GetInt32()
                    : -1;
                var engine = root.TryGetProperty("engine", out var enEl) && enEl.ValueKind == JsonValueKind.String
                    ? enEl.GetString()
                    : "(无)";
                if (sv != EngineContract.SupportedSchemaVersion || !string.Equals(engine, "audio", StringComparison.OrdinalIgnoreCase))
                {
                    badResults.Add($"{Path.GetFileName(path)}: schemaVersion={sv} engine={engine}");
                }
            }
            catch (Exception ex)
            {
                badResults.Add($"{Path.GetFileName(path)}: 解析失败 {ex.GetType().Name}");
            }
        }

        var progressPaths = Directory.Exists(jobsDir) ? Directory.GetFiles(jobsDir, "*.progress.jsonl") : Array.Empty<string>();
        var badProgressLines = 0;
        var checkedProgressLines = 0;
        foreach (var path in progressPaths)
        {
            foreach (var line in File.ReadLines(path, Encoding.UTF8))
            {
                if (line.Length == 0 || line[0] != '{') continue;
                checkedProgressLines++;
                try
                {
                    using var doc = JsonDocument.Parse(line);
                    var root = doc.RootElement;
                    var hasVersion = root.TryGetProperty("schemaVersion", out var svEl)
                                     && svEl.ValueKind == JsonValueKind.Number
                                     && svEl.GetInt32() == EngineContract.SupportedSchemaVersion;
                    var hasEngine = root.TryGetProperty("engine", out var enEl)
                                    && enEl.ValueKind == JsonValueKind.String
                                    && string.Equals(enEl.GetString(), "audio", StringComparison.OrdinalIgnoreCase);
                    if (!hasVersion || !hasEngine) badProgressLines++;
                }
                catch { badProgressLines++; }
            }
        }
        Add("引擎 E1", "真实音频 result 与每条 progress 都带 schemaVersion=1 / engine=audio",
            checkedResults > 0 && badResults.Count == 0 && checkedProgressLines > 0 && badProgressLines == 0,
            $"result {checkedResults} 份（坏 {badResults.Count}）· progress {checkedProgressLines} 行（坏 {badProgressLines}）"
            + (badResults.Count > 0 ? "；" + string.Join(" | ", badResults.Take(3)) : ""));

        // E4 取消当前段
        var cancelDir = Path.Combine(work, "in-cancel");
        Directory.CreateDirectory(cancelDir);
        for (var i = 1; i <= 6; i++)
        {
            RunFfmpeg($"-y -hide_banner -loglevel error -f lavfi -i sine=frequency={300 + i * 30}:duration=30:sample_rate=44100 \"{Path.Combine(cancelDir, $"c{i}.wav")}\"");
        }

        service.Add(new[] { cancelDir }, settings);
        service.Start();
        var sawRunning = false;
        var cancelDeadline = DateTime.UtcNow.AddSeconds(60);
        while (DateTime.UtcNow < cancelDeadline)
        {
            if (service.RunningSegment is not null) { sawRunning = true; break; }
            Thread.Sleep(100);
        }

        service.CancelCurrent();
        var cancelledSeen = false;
        var pendingKept = false;
        var cancelWait = DateTime.UtcNow.AddMinutes(2);
        while (DateTime.UtcNow < cancelWait)
        {
            var batch = service.CurrentBatch;
            if (batch is null) break;
            if (batch.Segments.Any(s => s.State == SegmentState.Cancelled)) cancelledSeen = true;
            if (batch.Segments.Any(s => s.State == SegmentState.Pending)) pendingKept = true;
            if (!batch.HasActiveSegments()) break;
            Thread.Sleep(300);
        }

        Add("引擎 E4", "取消当前段生效（exit 90 / Cancelled）",
            sawRunning && cancelledSeen, $"运行中={sawRunning}，出现 Cancelled={cancelledSeen}");
        Add("引擎 E4", "取消后其余 Pending 段保留", pendingKept, $"Pending 保留={pendingKept}");

        var leftovers = Directory.Exists(outRoot)
            ? Directory.GetFiles(outRoot, "*", SearchOption.AllDirectories)
                .Count(p => Path.GetFileName(p).Contains(".partial.", StringComparison.OrdinalIgnoreCase))
            : 0;
        Add("引擎 E4", "取消后无 partial 半成品残留", leftovers == 0, $"{leftovers} 个 partial");

        service.CancelBatch();

        // E5 视频端到端
        var videoAdd = service.Add(new[] { videoDir }, settings);
        service.Start();
        WaitForIdle(service, TimeSpan.FromMinutes(4));
        var videoBatch = service.CurrentBatch;
        Add("引擎 E5", "视频批次完成",
            videoAdd.AcceptedCount == 1 && videoBatch is not null
            && videoBatch.Segments.All(s => s.State == SegmentState.Completed),
            $"状态：{string.Join(",", videoBatch?.Segments.Select(s => $"{s.State}/exit={s.ExitCode}") ?? Array.Empty<string>())}");

        var videoAfter = SnapshotHashes(videoDir);
        var videoChanged = videoBefore.Keys.Where(k => videoAfter.GetValueOrDefault(k) != videoBefore[k]).ToList();
        Add("源文件保护", "视频编码前后源 SHA-256 不变", videoChanged.Count == 0,
            videoChanged.Count == 0 ? $"{videoBefore.Count} 个文件一致" : string.Join(", ", videoChanged));

        // E6 图片端到端（需要 libvips）
        // V3.29.94：ffmpeg 是硬依赖，libvips 只有图片链路要——新机器上常见"ffmpeg 有、vips 没有"。
        // 缺 vips 时判不了，降级成 SKIP（项数不变），不能把"少一个可选外部依赖"报成自检失败。
        var vips = ProbeVips();
        if (vips.Ok)
        {
            var imageAdd = service.Add(new[] { imageDir }, settings);
            service.Start();
            WaitForIdle(service, TimeSpan.FromMinutes(4));
            var imageBatch = service.CurrentBatch;
            var imageDone = imageBatch?.Segments.All(s => s.State is SegmentState.Completed or SegmentState.Skipped) ?? false;
            Add("引擎 E6", "图片批次正常结束（成功或跳过，libvips）",
                imageAdd.AcceptedCount == 1 && imageDone,
                $"状态：{string.Join(",", imageBatch?.Segments.Select(s => $"{s.State}/exit={s.ExitCode}") ?? Array.Empty<string>())}");

            var imageAfter = SnapshotHashes(imageDir);
            var imageChanged = imageBefore.Keys.Where(k => imageAfter.GetValueOrDefault(k) != imageBefore[k]).ToList();
            Add("源文件保护", "图片压缩前后源 SHA-256 不变", imageChanged.Count == 0,
                imageChanged.Count == 0 ? $"{imageBefore.Count} 个文件一致" : string.Join(", ", imageChanged));
        }
        else
        {
            AddSkipped("引擎 E6", "图片批次正常结束（成功或跳过，libvips）", $"图片链路没跑：{vips.Detail}");
            AddSkipped("源文件保护", "图片压缩前后源 SHA-256 不变", $"图片链路没跑：{vips.Detail}");
        }

        // E7 分块派发（V3.25.0）：ChunkSize=2 → 两个文件合成一次引擎调用，逐文件结果映射回各段
        var chunkState = Path.Combine(state, "d");
        var chunkStore = new QueueStore(chunkState);
        using var chunkService = new QueueService(chunkStore, repoRoot, logs);

        var chunkDir = Path.Combine(work, "in-chunk");
        Directory.CreateDirectory(chunkDir);
        for (var i = 1; i <= 2; i++)
        {
            RunFfmpeg($"-y -hide_banner -loglevel error -f lavfi -i sine=frequency={500 + i * 40}:duration=3:sample_rate=44100 \"{Path.Combine(chunkDir, $"k{i}.wav")}\"");
        }
        var chunkOut = Path.Combine(work, "out-chunk");
        Directory.CreateDirectory(chunkOut);
        var chunkBefore = SnapshotHashes(chunkDir);

        var chunkSettings = new BatchSettings
        {
            OutputMode = "external",
            OutputRoot = chunkOut,
            AudioPreset = "archive",
            ChunkSize = 2
        };
        var chunkAdd = chunkService.Add(new[] { chunkDir }, chunkSettings);
        chunkService.StartWorker();
        chunkService.Start();
        WaitForIdle(chunkService, TimeSpan.FromMinutes(4));

        var chunkBatch = chunkService.CurrentBatch;
        var jobIds = chunkBatch?.Segments.Select(s => s.JobId).Distinct().ToList() ?? new List<string?>();
        var listFiles = Directory.Exists(chunkStore.JobsDir)
            ? Directory.GetFiles(chunkStore.JobsDir, "*.inputlist.txt")
            : Array.Empty<string>();
        var listLines = listFiles.Length == 1 ? File.ReadAllLines(listFiles[0]).Length : 0;

        Add("引擎 E7", "ChunkSize=2 合成一次调用（共享 jobId + 一个列表文件）",
            chunkAdd.AcceptedCount == 2 && jobIds.Count == 1 && listFiles.Length == 1 && listLines == 2,
            $"jobId={jobIds.Count} 个 / 列表文件 {listFiles.Length} 个 / {listLines} 行");
        Add("引擎 E7", "逐文件结果映射回各段（全部 Completed）",
            chunkBatch is not null && chunkBatch.Segments.Count == 2
            && chunkBatch.Segments.All(s => s.State == SegmentState.Completed),
            $"状态：{string.Join(",", chunkBatch?.Segments.Select(s => $"{s.State}/exit={s.ExitCode}") ?? Array.Empty<string>())}");
        var chunkOutputs = Directory.Exists(chunkOut)
            ? Directory.GetFiles(chunkOut, "*.flac", SearchOption.AllDirectories).Length
            : 0;
        Add("引擎 E7", "两个文件各自产出 .flac", chunkOutputs == 2, $"{chunkOutputs} 个 .flac");

        var chunkAfter = SnapshotHashes(chunkDir);
        var chunkChanged = chunkBefore.Keys.Where(k => chunkAfter.GetValueOrDefault(k) != chunkBefore[k]).ToList();
        Add("源文件保护", "分块派发前后源 SHA-256 不变", chunkChanged.Count == 0,
            chunkChanged.Count == 0 ? $"{chunkBefore.Count} 个文件一致" : string.Join(", ", chunkChanged));

        // 队列状态不写进源目录
        var stateFilesInInputs = Directory.Exists(inputs)
            ? Directory.GetFiles(inputs, "queue-v1.json", SearchOption.AllDirectories).Length
            : 0;
        Add("源文件保护", "队列快照不写入源目录", stateFilesInInputs == 0, $"{stateFilesInInputs} 个快照");

        // E8 TUI 接线端到端：只经 QueueTui.CreateService + Start()，不手动 StartWorker。
        // 这一段是 V3.25.10 那个「按 F5 有提示但队列永远 Idle」的回归护栏。
        var tuiVideoDir = Path.Combine(work, "in-tui-video");
        Directory.CreateDirectory(tuiVideoDir);
        RunFfmpeg($"-y -hide_banner -loglevel error -f lavfi -i testsrc=duration=2:size=160x120:rate=10 -f lavfi -i sine=frequency=660:duration=2 -c:v libx264 -preset ultrafast -pix_fmt yuv420p -c:a aac -shortest \"{Path.Combine(tuiVideoDir, "w1.mp4")}\"");
        var tuiOut = Path.Combine(work, "out-tui");
        Directory.CreateDirectory(tuiOut);
        var tuiStore = new QueueStore(Path.Combine(state, "tui"));
        using (var tuiService = QueueTui.CreateService(tuiStore, repoRoot, logs))
        {
            tuiService.Add(new[] { tuiVideoDir }, new BatchSettings
            {
                OutputMode = "external",
                OutputRoot = tuiOut,
                VideoProfile = "live",
                VideoMinGainPercent = 0
            });
            tuiService.Start();     // 等价于按下 F5：只有 CreateService 起的线程在等这个信号
            WaitForIdle(tuiService, TimeSpan.FromMinutes(3));
            var seg = tuiService.CurrentBatch?.Segments.FirstOrDefault();
            Add("引擎 E8", "TUI 服务按 Start 就真的派发（不需要手动 StartWorker）",
                seg is not null && seg.State == SegmentState.Completed,
                $"段状态 {seg?.State} / exit={seg?.ExitCode} / worker={tuiService.IsWorkerRunning}");
            var tuiOutputs = Directory.Exists(tuiOut)
                ? Directory.GetFiles(tuiOut, "*", SearchOption.AllDirectories)
                    .Where(f => new FileInfo(f).Length > 0).ToArray()
                : Array.Empty<string>();
            Add("引擎 E8", "TUI 服务产出文件落地", tuiOutputs.Length >= 1,
                tuiOutputs.Length == 0 ? "输出目录为空" : string.Join(", ", tuiOutputs.Select(Path.GetFileName)));
        }
    }

    /// <summary>
    /// 混合批次端到端（V3.26.0，只在 --engines 下跑）：真起三个引擎，确认"一批三类"
    /// 不是只在模型里成立——视频/图片/音频各自派发、各自产出、各自回填结果。
    /// </summary>
    private static void EngineMixedChecks(string state, string repoRoot, string logs, string work)
    {
        var media = Path.Combine(work, "in-mixed-real");
        Directory.CreateDirectory(media);
        RunFfmpeg($"-y -hide_banner -loglevel error -f lavfi -i testsrc=duration=2:size=160x120:rate=10 " +
                  $"-f lavfi -i sine=frequency=440:duration=2 -c:v libx264 -preset ultrafast -pix_fmt yuv420p " +
                  $"-c:a aac -shortest \"{Path.Combine(media, "mv.mp4")}\"");
        // 图片样本要用"压得动"的图：testsrc 那种纯色块重压后反而更大，会被 SKIPPED_NOT_SMALLER 跳过。
        // V3.29.94：没有 libvips 时干脆不放图进来——放进去只会让这一段变成"图片段失败"，
        // 而那时能判的本来就只有视频与音频两类。
        var vips = ProbeVips();
        if (vips.Ok)
        {
            RunFfmpeg($"-y -hide_banner -loglevel error -f lavfi -i \"nullsrc=s=800x600,geq=random(1)*255:128:128\" " +
                      $"-frames:v 1 -q:v 1 \"{Path.Combine(media, "mi.jpg")}\"");
        }
        RunFfmpeg($"-y -hide_banner -loglevel error -f lavfi -i sine=frequency=660:duration=2:sample_rate=44100 \"{Path.Combine(media, "ma.wav")}\"");

        var outRoot = Path.Combine(work, "out-mixed");
        var store = new QueueStore(Path.Combine(state, "mixed-real"));
        using var service = new QueueService(store, repoRoot, logs);
        var settings = new BatchSettings
        {
            OutputMode = "external",
            OutputRoot = outRoot,
            VideoMinGainPercent = 0,
            AudioMinGainPercent = 0
        };
        Modes.Find("mixed")!.Apply(settings);

        var add = service.Add(new[] { media }, settings);
        service.StartWorker();
        service.Start();
        WaitForIdle(service, TimeSpan.FromMinutes(4));

        var segments = service.CurrentBatch?.Segments ?? new List<Segment>();
        var completed = segments.Count(s => s.State == SegmentState.Completed);
        var outputs = segments.Select(s => s.OutputPath ?? "").ToList();
        // 图片引擎在列表模式下不回填逐文件 output（顶层 output 为空），产物只能按命名规则去盘上找：
        // external 模式保持原文件名镜像到输出根。
        var imageOutput = Path.Combine(outRoot, "mi.jpg");
        var imageSource = new FileInfo(Path.Combine(media, "mi.jpg"));
        // 没有 libvips 时压根没放图片进来，这一条对图片不设期望（不是"通过了"，是"没验"），
        // 明细里已经写明"图片未参与"，别在这儿报一个假的 image=False 把人引向错误方向。
        var imageDone = !vips.Ok
            || (File.Exists(imageOutput)
                && new FileInfo(imageOutput).Length > 0
                && new FileInfo(imageOutput).Length != imageSource.Length);
        // 没有 libvips 时这一段只验视频+音频两类（项数不变），明细里写明图片没参与，
        // 免得读日志的人以为"混合模式只跑两类"是正常口径。
        var expected = vips.Ok ? 3 : 2;
        var summary = service.CurrentBatch?.Summarize(DateTime.UtcNow) ?? default;
        Add("混合模式 E2", "混合批次一次跑完视频/图片/音频并各自落盘",
            add.BatchCreated && add.AcceptedCount == expected && segments.Count == expected && completed == expected
            && summary.Ok == expected && summary.Skipped == 0
            && outputs.Any(p => p.EndsWith(".hevc.mp4", StringComparison.OrdinalIgnoreCase) && File.Exists(p))
            && outputs.Any(p => p.EndsWith(".archive.flac", StringComparison.OrdinalIgnoreCase) && File.Exists(p))
            && imageDone,
            $"接受 {add.AcceptedCount}/{expected}（{(!vips.Ok ? "本机无 libvips，图片未参与" : "含图片")}） / " +
            $"完成 {completed} / ok={summary.Ok} skip={summary.Skipped} / " +
            string.Join(" | ", segments.Select(s => $"{s.Kind}:{s.State}:{Path.GetFileName(s.OutputPath ?? "")}")) +
            $" | image={(vips.Ok ? imageDone.ToString() : "未参与")}");
    }

}
