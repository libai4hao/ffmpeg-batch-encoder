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
    /// <summary>
    /// V3.26.1：跨卷分块、跳过口径与重试清理。外部清单里"跨盘文件同组整组失败"与
    /// "SKIPPED_* 显示成完成"两条的回归。
    /// </summary>
    private static void CoreVolumeAndSkipChecks(string state, string repoRoot, string logs, string work)
    {
        var dDir = Path.Combine(work, "vol-d");
        var outDir = Path.Combine(work, "vol-out");
        Directory.CreateDirectory(dDir);
        Directory.CreateDirectory(outDir);
        WriteDummy(dDir, "same.jpg");
        var dImg = Path.Combine(dDir, "same.jpg");

        // V3.26.1：PickGroup 只合并同卷段。路径不需要真实存在——分组只看卷根，
        // 这样跨盘用例不依赖本机能不能在第二个盘上建目录。
        var videoBatch = new Batch { MediaKind = MediaKind.Video, Settings = new BatchSettings { ChunkSize = 4 } };
        var d1 = new Segment { Kind = MediaKind.Video, Inputs = { @"D:\a\x.mp4" } };
        var d2 = new Segment { Kind = MediaKind.Video, Inputs = { @"D:\b\y.mp4" } };
        var e1 = new Segment { Kind = MediaKind.Video, Inputs = { @"E:\c\z.mp4" } };
        var firstGroup = QueueService.PickGroup(videoBatch, new[] { d1, e1, d2 }, 4);
        var secondGroup = QueueService.PickGroup(videoBatch, new[] { e1, d2 }, 4);
        Add("跨卷分块", "ChunkSize=4 只合并同卷段（D+D，不含 E）",
            firstGroup.Count == 2 && firstGroup.All(s => s.Inputs.All(i => MediaKinds.VolumeKey(i) == MediaKinds.VolumeKey(@"D:\a\x.mp4"))),
            $"首组 {firstGroup.Count} 段：{string.Join(",", firstGroup.Select(s => s.Inputs[0]))}");
        Add("跨卷分块", "队首换到另一卷后只取该卷段（E 单独成组）",
            secondGroup.Count == 1 && secondGroup[0] == e1, $"次组 {secondGroup.Count} 段：{secondGroup[0].Inputs[0]}");

        var imageBatch = new Batch { MediaKind = MediaKind.Image, Settings = new BatchSettings { ChunkSize = 4 } };
        var i1 = new Segment { Kind = MediaKind.Image, Inputs = { @"D:\p\a.jpg" } };
        var i1b = new Segment { Kind = MediaKind.Image, Inputs = { @"D:\p\b.jpg" } };
        var i2 = new Segment { Kind = MediaKind.Image, Inputs = { @"E:\q\b.jpg" } };
        var imageGroup = QueueService.PickGroup(imageBatch, new[] { i1, i2, i1b }, 4);
        Add("跨卷分块", "图片同卷段合并成一次调用（不含 E 盘）",
            imageGroup.Count == 2 && imageGroup.Contains(i1) && imageGroup.Contains(i1b),
            $"图片组 {imageGroup.Count} 段：{string.Join(",", imageGroup.Select(s => s.Inputs[0]))}");
        var imageOther = QueueService.PickGroup(imageBatch, new[] { i2, i1b }, 4);
        Add("跨卷分块", "队首换到另一卷后图片也不跨盘合并（E 单独成组）",
            imageOther.Count == 1 && imageOther[0] == i2, $"图片组 {imageOther.Count} 段：{imageOther[0].Inputs[0]}");

        Add("卷根", "D: 与 E: 是不同卷根（分块不会跨盘合并）",
            !string.Equals(MediaKinds.VolumeKey(@"D:\a\x.mp4"), MediaKinds.VolumeKey(@"E:\c\z.mp4"), StringComparison.OrdinalIgnoreCase),
            $"{MediaKinds.VolumeKey(@"D:\a\x.mp4")} / {MediaKinds.VolumeKey(@"E:\c\z.mp4")}");

        // V3.27.0：服务级 Add——本批已有 E 盘段时，外部镜像根扩不到 C 盘，新文件必须整次拒绝。
        var crossState = Path.Combine(work, "crossvol-state");
        var crossStore = new QueueStore(crossState);
        crossStore.Save(new QueueSnapshot
        {
            LockedMediaKind = MediaKind.Video,
            CurrentBatch = new Batch
            {
                MediaKind = MediaKind.Video,
                Settings = new BatchSettings { OutputMode = "external", OutputRoot = outDir },
                Segments = { new Segment { Kind = MediaKind.Video, Inputs = { @"E:\seed\seed.mp4" } } }
            }
        });
        WriteDummy(dDir, "crossvol.mp4");
        using var crossService = new QueueService(crossStore, repoRoot, logs);
        var crossAdded = crossService.Add(new[] { Path.Combine(dDir, "crossvol.mp4") });
        Add("跨卷 Add", "已有 E 盘段时外部镜像根无法扩到 C 盘，新文件整次拒绝且批次不变",
            crossAdded.AcceptedCount == 0
            && crossAdded.Import.Rejected.Any(r => r.Reason == RejectReason.OutputRootLocked)
            && crossService.CurrentBatch?.Segments.Count == 1,
            $"接受={crossAdded.AcceptedCount} 拒绝={crossAdded.Import.Rejected.Count} 段={crossService.CurrentBatch?.Segments.Count}");

        var skipCases = new[]
        {
            (Segment: new Segment { State = SegmentState.Skipped }, Expected: true, Name: "独立 Skipped 状态"),
            (Segment: new Segment { State = SegmentState.Completed, FileStatus = "SKIPPED_NOT_SMALLER" }, Expected: true, Name: "逐文件 status=SKIPPED_*"),
            (Segment: new Segment { State = SegmentState.Completed, SkipReason = "GAIN_BELOW_THRESHOLD: source=1 output=2" }, Expected: false, Name: "视频收益不足的 reason 不是 SKIPPED 前缀"),
            (Segment: new Segment { State = SegmentState.Completed, FileStatus = "COMPLETED", SkipReason = "GAIN_BELOW_THRESHOLD" }, Expected: false, Name: "有 status 时不被旧 reason 带偏"),
            (Segment: new Segment { State = SegmentState.Completed, SkipReason = "SKIPPED_LOCKED" }, Expected: true, Name: "旧快照无 status 时退回 reason 前缀")
        };
        var skipOk = skipCases.All(c => c.Segment.IsSkipped == c.Expected);
        Add("跳过口径", "IsSkipped 以逐文件 status 为准，旧快照才退回 reason",
            skipOk, string.Join(" / ", skipCases.Select(c => $"{c.Name}={c.Segment.IsSkipped}")));

        var statusCases = new[]
        {
            (Status: "SUCCESS", Expected: SegmentState.Completed),
            (Status: "SKIPPED_NOT_SMALLER", Expected: SegmentState.Skipped),
            (Status: "SKIPPED_LOCKED", Expected: SegmentState.Failed),
            (Status: "FAILED", Expected: SegmentState.Failed)
        };
        Add("状态映射", "SKIPPED_LOCKED 算失败，普通跳过算完成（图片/视频同一口径）",
            statusCases.All(c => QueueService.ClassifyFileStatus(c.Status) == c.Expected),
            string.Join(" / ", statusCases.Select(c => $"{c.Status}={QueueService.ClassifyFileStatus(c.Status)}")));

        var progressA = new Segment { Kind = MediaKind.Image, Inputs = { @"D:\p\a.jpg" } };
        var progressB = new Segment { Kind = MediaKind.Image, Inputs = { @"D:\p\b.jpg" } };
        var attributionGroup = new RunGroup { Segments = new[] { progressA, progressB } };
        EngineRunner.ApplyProgressLine(
            "{\"stage\":\"encode\",\"percent\":75,\"source\":\"D:\\\\p\\\\b.jpg\",\"index\":2,\"total\":2}",
            attributionGroup);
        Add("进度归属", "带 source 的进度只写命中段，并把整批百分比换算回本文件（75%→50%）",
            string.IsNullOrEmpty(progressA.Stage) && progressA.Percent == 0
            && progressB.Stage == "encode" && Math.Abs(progressB.Percent - 50) < 0.01,
            $"A={progressA.Stage}/{progressA.Percent} B={progressB.Stage}/{progressB.Percent}");

        // 协议兜底：带 source 的行如果一个段都匹配不上，说明引擎报的文件不在这个组里
        // （引擎版本错配、路径被改写、组被重新分块）。旧行为是回退到整组，一条 file-done
        // 就能把全组都标成完成并写上同一个输出路径。
        var missA = new Segment { Kind = MediaKind.Video, Inputs = { @"D:\p\m1.mp4" }, State = SegmentState.Running };
        var missB = new Segment { Kind = MediaKind.Video, Inputs = { @"D:\p\m2.mp4" }, State = SegmentState.Running };
        var missGroup = new RunGroup { Segments = new[] { missA, missB } };
        var missErrors = new List<string>();
        EngineRunner.ApplyProgressLine(
            "{\"stage\":\"file-done\",\"percent\":100,\"source\":\"D:\\\\elsewhere\\\\ghost.mp4\",\"index\":1,\"total\":2,\"status\":\"SUCCESS\",\"output\":\"D:\\\\out\\\\ghost.mp4\"}",
            missGroup, (stage, source) => missErrors.Add($"{stage}|{source}"));
        Add("进度归属", "带 source 却匹配不到任何段时整行丢弃并记协议错误，不把终态写给整组",
            missErrors.Count == 1 && missErrors[0] == "file-done|D:\\elsewhere\\ghost.mp4"
            && missA.State == SegmentState.Running && missB.State == SegmentState.Running
            && missA.FileStatus is null && missB.FileStatus is null
            && missA.OutputPath is null && missB.OutputPath is null && missA.FinishedUtc is null,
            $"协议错误={missErrors.Count}（{string.Join(",", missErrors)}）A={missA.State}/{missA.FileStatus ?? "(空)"}/{missA.OutputPath ?? "(空)"} B={missB.State}/{missB.FileStatus ?? "(空)"}/{missB.OutputPath ?? "(空)"}");

        // 温控是批次级事件：引擎写的是传感器来源而不是文件路径，不能按 source 归属。
        var sensor = new Segment { Kind = MediaKind.Video, Inputs = { @"D:\p\s1.mp4" }, State = SegmentState.Running };
        var sensorGroup = new RunGroup { Segments = new[] { sensor } };
        var sensorErrors = new List<string>();
        EngineRunner.ApplyProgressLine(
            "{\"stage\":\"thermal-wait\",\"percent\":40,\"source\":\"gpu-hotspot\",\"index\":1,\"total\":3,\"celsius\":81.2}",
            sensorGroup, (stage, source) => sensorErrors.Add($"{stage}|{source}"));
        Add("进度归属", "thermal-wait 带非路径 source 时仍作用于整组（批次级事件不按 source 归属）",
            sensorErrors.Count == 0 && sensor.WaitingFor is not null
            && sensor.WaitingFor.Contains("降温等待", StringComparison.Ordinal),
            $"协议错误={sensorErrors.Count} 等待={sensor.WaitingFor ?? "(空)"}");

        // V3.27.0：分块组里先完成的文件不能被“整组失败/取消”改判。
        var earlyA = new Segment { Kind = MediaKind.Video, Inputs = { @"D:\p\x.mp4" } };
        var earlyB = new Segment { Kind = MediaKind.Video, Inputs = { @"D:\p\y.mp4" } };
        var earlyGroup = new RunGroup { Segments = new[] { earlyA, earlyB } };
        EngineRunner.ApplyProgressLine(
            "{\"stage\":\"file-done\",\"percent\":100,\"source\":\"D:\\\\p\\\\x.mp4\",\"index\":1,\"total\":2,\"status\":\"COMPLETED\"}",
            earlyGroup);
        QueueService.ApplyGroupOutcomeLocked(earlyGroup, new EngineOutcome
        {
            ExitCode = 1,
            Status = "failed",
            ResultMissing = true,
            Killed = true
        });
        var singleEarly = new Segment { Kind = MediaKind.Video, Inputs = { @"D:\p\solo.mp4" } };
        var singleGroup = new RunGroup { Segments = new[] { singleEarly } };
        EngineRunner.ApplyProgressLine(
            "{\"stage\":\"file-done\",\"percent\":100,\"source\":\"D:\\\\p\\\\solo.mp4\",\"index\":1,\"total\":1,\"status\":\"COMPLETED\"}",
            singleGroup);
        QueueService.ApplyGroupOutcomeLocked(singleGroup, new EngineOutcome
        {
            ExitCode = 1,
            Status = "failed",
            ResultMissing = true,
            Killed = true
        });
        Add("逐文件结局", "file-done 已完成的段在整组被杀/无 result 时保持完成，单段早返回也不例外",
            earlyA.State == SegmentState.Completed && earlyB.State == SegmentState.Cancelled
            && singleEarly.State == SegmentState.Completed,
            $"A={earlyA.State}/{earlyA.FileStatus} B={earlyB.State}/{earlyB.FileStatus} solo={singleEarly.State}");

        // FR-9：温控等待是引擎写的真实进度记录，不是前端猜出来的。注入 thermal-wait → 显示"降温等待"，
        // thermal-resume → 清空；等待期间那条记录同时刷新"最近一次进度"，否则会被误判成"无进度"。
        var thermal = new Segment { Kind = MediaKind.Video, Inputs = { @"D:\p\t.mp4" }, State = SegmentState.Running };
        var thermalGroup = new RunGroup { Segments = new[] { thermal } };
        EngineRunner.ApplyProgressLine(
            "{\"stage\":\"thermal-wait\",\"percent\":40,\"source\":\"D:\\\\p\\\\t.mp4\",\"index\":2,\"total\":5,\"celsius\":78.4}",
            thermalGroup);
        var waitText = thermal.WaitingFor;
        var waitLine = QueueTui.BuildSegmentLine(thermal, DateTime.UtcNow, 600, 120);
        EngineRunner.ApplyProgressLine(
            "{\"stage\":\"thermal-resume\",\"percent\":40,\"source\":\"D:\\\\p\\\\t.mp4\",\"index\":2,\"total\":5,\"celsius\":69.5}",
            thermalGroup);
        Add("等待可见", "注入 thermal-wait 后状态行出现「降温等待」，thermal-resume 后消失（FR-9）",
            waitText is not null && waitText.Contains("降温等待", StringComparison.Ordinal)
            && waitText.Contains("78.4", StringComparison.Ordinal)
            && waitLine.Contains("降温等待", StringComparison.Ordinal)
            && thermal.WaitingFor is null && thermal.LastProgressUtc is not null,
            $"等待={waitText} 行={waitLine} 恢复后={thermal.WaitingFor ?? "(空)"}");

        // V3.29.101：利用率节流的等待同样走 WaitingFor，但文案必须与"降温等待"分得开——
        // 一个是散热、一个是显卡被占满，混成一句话就分不清该怪谁。percent 故意缺省：
        // 引擎此刻手里没有"本文件编码到几成"的可信数字，硬填会让进度条跳回起点。
        var gpu = new Segment { Kind = MediaKind.Video, Inputs = { @"D:\p\g.mp4" }, State = SegmentState.Running, Percent = 62 };
        var gpuGroup = new RunGroup { Segments = new[] { gpu } };
        EngineRunner.ApplyProgressLine(
            "{\"stage\":\"gpu-util-wait\",\"source\":\"D:\\\\p\\\\g.mp4\",\"index\":2,\"total\":5,\"util\":94.5,\"threshold\":90}",
            gpuGroup);
        var gpuWaitText = gpu.WaitingFor;
        var gpuWaitLine = QueueTui.BuildSegmentLine(gpu, DateTime.UtcNow, 600, 120);
        EngineRunner.ApplyProgressLine(
            "{\"stage\":\"gpu-util-resume\",\"source\":\"D:\\\\p\\\\g.mp4\",\"index\":2,\"total\":5,\"util\":71.2}",
            gpuGroup);
        Add("等待可见", "注入 gpu-util-wait 后显示「利用率等待 94.5%」且进度不被打回 0，gpu-util-resume 后消失",
            gpuWaitText is not null && gpuWaitText.Contains("利用率等待", StringComparison.Ordinal)
            && gpuWaitText.Contains("94.5", StringComparison.Ordinal)
            && gpuWaitLine.Contains("利用率等待", StringComparison.Ordinal)
            && gpu.Percent == 62 && gpu.WaitingFor is null,
            $"等待={gpuWaitText} 行={gpuWaitLine} 进度={gpu.Percent} 恢复后={gpu.WaitingFor ?? "(空)"}");

        // FR-7 宽度降级：≥100 全列 / 80–99 去 fps / 60–79 去编码器与 ETA / <60 单行
        var wide = new Segment
        {
            Kind = MediaKind.Video,
            Inputs = { @"D:\p\第07集.mkv" },
            State = SegmentState.Running,
            Percent = 68,
            Fps = 42,
            EtaSeconds = 360,
            Encoder = "amf-hevc",
            LastProgressUtc = DateTime.UtcNow
        };
        var line120 = QueueTui.BuildSegmentLine(wide, DateTime.UtcNow, 600, 120);
        var line90 = QueueTui.BuildSegmentLine(wide, DateTime.UtcNow, 600, 90);
        var line70 = QueueTui.BuildSegmentLine(wide, DateTime.UtcNow, 600, 70);
        var line50 = QueueTui.BuildSegmentLine(wide, DateTime.UtcNow, 600, 50);
        Add("宽度降级", "120 列含 fps/ETA/编码器，90 去 fps，70 去编码器与 ETA，50 只剩单行百分比（FR-7）",
            line120.Contains("42fps", StringComparison.Ordinal) && line120.Contains("amf-hevc", StringComparison.Ordinal)
            && !line90.Contains("fps", StringComparison.Ordinal) && line90.Contains("amf-hevc", StringComparison.Ordinal)
            && !line70.Contains("amf-hevc", StringComparison.Ordinal) && !line70.Contains("ETA", StringComparison.Ordinal)
            && line70.Contains("####", StringComparison.Ordinal)
            && !line50.Contains("####", StringComparison.Ordinal) && line50.Contains("68%", StringComparison.Ordinal),
            $"120={line120} | 90={line90} | 70={line70} | 50={line50}");

        // FR-7 颜色一重：状态 → 颜色名是纯映射；NO_COLOR 非空时整条颜色编码关掉（只剩图标 + 文字）。
        var colorNames = new[]
        {
            SegmentState.Pending, SegmentState.Running, SegmentState.Completed,
            SegmentState.Skipped, SegmentState.Failed, SegmentState.Cancelled
        }.Select(QueueTui.StateColorName).ToArray();
        Add("颜色编码", "六种状态各有颜色、运行/完成/失败互不相同；NO_COLOR 置位则不着色（FR-7）",
            colorNames.Distinct().Count() >= 5
            && colorNames[1] != colorNames[2] && colorNames[2] != colorNames[4] && colorNames[1] != colorNames[4]
            && QueueTui.ColorEnabled(null) && QueueTui.ColorEnabled("") && !QueueTui.ColorEnabled("1"),
            $"颜色={string.Join(",", colorNames)}");

        // FR-6：底部提示只列当前可用的键
        var hintIdle = QueueTui.BuildHintLine(noBatch: false, paused: false, canceling: false, hasFailed: false, running: false);
        var hintRun = QueueTui.BuildHintLine(false, false, false, false, true);
        var hintFail = QueueTui.BuildHintLine(false, false, false, true, true);
        var hintCancel = QueueTui.BuildHintLine(false, false, true, true, true);
        Add("提示行", "待命/运行/有失败/取消中各列自己的键（FR-6）",
            hintIdle.Contains("F5", StringComparison.Ordinal) && !hintIdle.Contains("F8", StringComparison.Ordinal)
            && hintRun.Contains("Space 暂停", StringComparison.Ordinal) && hintRun.Contains("F8", StringComparison.Ordinal)
            && !hintRun.Contains("F3", StringComparison.Ordinal)
            && hintFail.Contains("F3 重试失败", StringComparison.Ordinal)
            && hintCancel.Contains("取消中", StringComparison.Ordinal) && !hintCancel.Contains("Space", StringComparison.Ordinal),
            $"待命={hintIdle} | 运行={hintRun} | 失败={hintFail} | 取消={hintCancel}");

        // FR-8：汇总页数字来自 Batch.Summarize，失败列表逐条列出（最多 8 条 + 还有 N 个）
        var summaryBatch = new Batch
        {
            MediaKind = MediaKind.Video,
            State = BatchState.Completed,
            Segments =
            {
                new Segment { Kind = MediaKind.Video, Inputs = { @"D:\p\ok1.mp4" }, State = SegmentState.Completed,
                    SourceBytes = 1000, OutputBytes = 400,
                    StartedUtc = DateTime.UtcNow.AddMinutes(-30), FinishedUtc = DateTime.UtcNow.AddMinutes(-20) },
                new Segment { Kind = MediaKind.Video, Inputs = { @"D:\p\skip1.mp4" }, State = SegmentState.Completed,
                    FileStatus = "SKIPPED_NOT_SMALLER", SkipReason = "SKIPPED_NOT_SMALLER" },
                new Segment { Kind = MediaKind.Video, Inputs = { @"D:\p\bad.mp4" }, State = SegmentState.Failed,
                    FailureReason = "校验失败：音频坏包" }
            }
        };
        var summaryText = string.Join("\n", QueueTui.BuildSummaryPage(summaryBatch, DateTime.UtcNow));
        Add("汇总页", "全部终态后汇总页含成功/跳过/失败/节省与失败原因（FR-8）",
            summaryText.Contains("成功 1", StringComparison.Ordinal)
            && summaryText.Contains("跳过 1", StringComparison.Ordinal)
            && summaryText.Contains("失败 1", StringComparison.Ordinal)
            && summaryText.Contains("节省 600 B", StringComparison.Ordinal)
            && summaryText.Contains("校验失败：音频坏包", StringComparison.Ordinal)
            && summaryText.Contains("F3 重试失败", StringComparison.Ordinal),
            summaryText.Replace("\n", " | "));

        // V3.27.0：progress 文件被截断/轮转后必须从头重读，不能卡在旧 offset 之后。
        // V3.29.6：写进自检工作目录，而不是再单独 Path.GetTempPath()。受管环境里 %TEMP% 对整个
        // exe 不可写（本机火绒 HIPS 就是），工作目录已经由 CreateWorkDir 回退到程序目录旁的
        // .fbe-queue，这里另开一个裸 %TEMP% 路径会让整轮自检在第 98 项抛异常退出，
        // 文档承诺的"不用先改 $env:TEMP"也就落空了。
        var truncPath = Path.Combine(work, $"fbe-progress-{Guid.NewGuid():N}.jsonl");
        var truncSegment = new Segment { Kind = MediaKind.Video, Inputs = { @"D:\p\z.mp4" } };
        double truncPercent = -1;
        long truncEnd = -1;
        long truncLength = -1;
        try
        {
            File.WriteAllText(truncPath, "{\"stage\":\"probe\",\"percent\":11}\n{\"stage\":\"encode\",\"percent\":33}\n");
            var truncRemainder = new List<byte>();
            var firstEnd = EngineRunner.ReadProgress(truncPath, 0, truncRemainder,
                new RunGroup { Segments = new[] { truncSegment } }, s => truncPercent = s.Percent);
            File.WriteAllText(truncPath, "{\"stage\":\"encode\",\"percent\":22}\n");
            truncLength = new FileInfo(truncPath).Length;
            truncEnd = EngineRunner.ReadProgress(truncPath, firstEnd, truncRemainder,
                new RunGroup { Segments = new[] { truncSegment } }, s => truncPercent = s.Percent);
        }
        finally
        {
            if (File.Exists(truncPath)) File.Delete(truncPath);
        }
        Add("进度截断", "progress 变短（轮转/截断）后 offset 归零重读，最终百分比来自新文件",
            Math.Abs(truncPercent - 22) < 0.01 && truncEnd == truncLength,
            $"percent={truncPercent} end={truncEnd}/{truncLength}");

        // V3.27.0：快照保存的瞬时错误重试与最终失败回报（故障注入）。
        var saveCalls = 0;
        var saveFinalFailures = 0;
        var saveRecovered = QueueService.TrySaveWithRetry(() =>
        {
            saveCalls++;
            if (saveCalls < 3) throw new IOException("injected");
        }, _ => saveFinalFailures++);
        var alwaysCalls = 0;
        var alwaysFinalFailures = 0;
        var saveGaveUp = !QueueService.TrySaveWithRetry(() =>
        {
            alwaysCalls++;
            throw new IOException("always");
        }, _ => alwaysFinalFailures++);
        Add("快照重试", "IO 失败第 3 次成功；连续 4 次失败只回报一次且不抛出",
            saveRecovered && saveCalls == 3 && saveFinalFailures == 0
            && saveGaveUp && alwaysCalls == 4 && alwaysFinalFailures == 1,
            $"recovered={saveRecovered} calls={saveCalls}/{saveFinalFailures} "
            + $"gaveUp={saveGaveUp} always={alwaysCalls}/{alwaysFinalFailures}");

        var retryStore = new QueueStore(Path.Combine(state, "vol-retry"));
        using var retryService = new QueueService(retryStore, repoRoot, logs);
        retryService.Add(new[] { dImg }, new BatchSettings { OutputMode = "external", OutputRoot = outDir, ImageProfile = "photo" });
        var retrySegment = retryService.LiveCurrentBatch?.Segments.FirstOrDefault();
        if (retrySegment is not null)
        {
            retrySegment.State = SegmentState.Failed;
            retrySegment.ValidationLevel = "FULL_DECODE";
            retrySegment.ManifestPath = "m.json";
            retrySegment.RunId = "run-1";
            retrySegment.Fps = 29.97;
            retrySegment.Speed = 1.5;
            retrySegment.EtaSeconds = 12;
            retrySegment.Encoder = "x265";
            retrySegment.SourceBytes = 100;
            retrySegment.OutputBytes = 50;
            retryService.RetryFailed();
            var cleared = retrySegment.State == SegmentState.Pending
                          && retrySegment.ValidationLevel is null && retrySegment.ManifestPath is null
                          && retrySegment.RunId is null && retrySegment.Fps is null && retrySegment.Speed is null
                          && retrySegment.EtaSeconds is null && retrySegment.Encoder is null
                          && retrySegment.SourceBytes is null && retrySegment.OutputBytes is null;
            Add("重试清理", "RetryFailed 清掉上一轮的验证/清单/指标字段", cleared,
                $"state={retrySegment.State} validation={retrySegment.ValidationLevel ?? "(null)"} sourceBytes={retrySegment.SourceBytes?.ToString() ?? "(null)"}");
        }

        // 进度解码（V3.26.1）：多字节字符被读边界切断时，不能把整行解坏后静默丢掉。
        // 先只写半个"编"字，读一次；再补全整行，用上次 offset 继续读，最终必须解出完整 JSON 行。
        var progressPath = Path.Combine(work, "progress-utf8.jsonl");
        var line = "{\"stage\":\"编码\",\"percent\":42,\"source\":\"D:\\\\a\\\\x.mp4\",\"index\":1,\"total\":2}";
        var lineBytes = Encoding.UTF8.GetBytes(line + "\n");
        var cut = Encoding.UTF8.GetBytes("{\"stage\":\"").Length + 1;
        File.WriteAllBytes(progressPath, lineBytes[..cut]);
        var progressSegment = new Segment { Inputs = { @"D:\a\x.mp4" } };
        var progressGroup = new RunGroup { Segments = new[] { progressSegment } };
        var remainder = new List<byte>();
        var progressOffset = EngineRunner.ReadProgress(progressPath, 0, remainder, progressGroup, _ => { });
        var stageAfterPartial = progressSegment.Stage;
        File.WriteAllBytes(progressPath, lineBytes);
        progressOffset = EngineRunner.ReadProgress(progressPath, progressOffset, remainder, progressGroup, _ => { });
        Add("进度解码", "UTF-8 多字节字符跨读截断后仍能解出整行",
            stageAfterPartial.Length == 0 && progressSegment.Stage == "编码"
            && Math.Abs(progressSegment.Percent - 42) < 0.001,
            $"截断时 stage=「{stageAfterPartial}」→ 补全后 stage=「{progressSegment.Stage}」 percent={progressSegment.Percent}");

        // V3.29.130（S5-4）：ReadProgress 把文件读取/切行/EngineProgressUpdate.TryParse 挪到队列锁外，
        // sync 只在应用阶段（ApplyToGroup + onProgress）进入一次——一次读到多行也只进一次锁；
        // 坏行照旧跳过；进入 sync 时段字段已被本批全部进度更新。
        var lockPath = Path.Combine(work, $"fbe-progress-lock-{Guid.NewGuid():N}.jsonl");
        var lockSegment = new Segment { Kind = MediaKind.Video, Inputs = { @"D:\a\y.mp4" } };
        var lockGroup = new RunGroup { Segments = new[] { lockSegment } };
        var syncCalls = 0;
        var percentInSync = -1.0;
        var stageInSync = "";
        try
        {
            File.WriteAllText(lockPath,
                "{\"stage\":\"probe\",\"percent\":10}\nnot-json\n{\"stage\":\"encode\",\"percent\":55}\n{\"stage\":\"verify\",\"percent\":72,\"source\":\"D:\\\\a\\\\y.mp4\"}\n");
            EngineRunner.ReadProgress(lockPath, 0, new List<byte>(), lockGroup, _ => { }, null, work =>
            {
                syncCalls++;
                work();
                percentInSync = lockSegment.Percent;
                stageInSync = lockSegment.Stage;
            });
        }
        finally
        {
            if (File.Exists(lockPath)) File.Delete(lockPath);
        }
        Add("进度锁", "ReadProgress 锁外读取/切行/解析：多行只进一次 sync，进锁时本批进度已应用到段",
            syncCalls == 1 && Math.Abs(percentInSync - 72) < 0.001 && stageInSync == "verify",
            $"sync={syncCalls} stage=「{stageInSync}」 percent={percentInSync}");
    }

    /// <summary>
    /// 保留策略（V3.25.2）：历史批次只留最近 30 个，被淘汰批次与崩溃孤儿的 jobs 文件一并删掉。
    /// </summary>
    private static void CoreRetentionChecks(string state, string repoRoot, string logs)
    {
        var now = DateTime.UtcNow;

        // 1) Trim 只留下最近 30 个，且顺序仍是新到旧
        var snapshot = new QueueSnapshot();
        for (var i = 0; i < 35; i++)
        {
            snapshot.History.Add(HistoryBatch($"hist{i}", now.AddMinutes(-i)));
        }
        var dropped = Retention.Trim(snapshot);
        var keptIds = snapshot.History.Select(b => b.Segments[0].JobId).ToList();
        var droppedIds = dropped.Select(b => b.Segments[0].JobId).ToList();
        var trimOk = snapshot.History.Count == Retention.HistoryLimit
                     && droppedIds.Count == 5
                     && keptIds.First() == "hist0" && keptIds.Last() == "hist29"
                     && droppedIds.All(id => !keptIds.Contains(id));
        Add("保留策略", $"历史批次只留最近 {Retention.HistoryLimit} 个（新的在前）", trimOk,
            $"留 {snapshot.History.Count} / 淘汰 {dropped.Count}（{string.Join(",", droppedIds)}）");

        // 2) jobs 文件：只删"已不被任何保留批次引用 + 已知后缀"，未知文件名一律保留
        var jobFiles = new[]
        {
            @"C:\state\jobs\hist0.progress.jsonl",
            @"C:\state\jobs\hist7.result.json",
            @"C:\state\jobs\hist30.progress.jsonl",
            @"C:\state\jobs\orphan123.inputlist.txt",
            @"C:\state\jobs\hist1.cancel",
            @"C:\state\jobs\notes.txt"
        };
        var doomed = Retention.PlanJobFileDeletions(snapshot, jobFiles)
            .Select(f => Path.GetFileName(f)).OrderBy(n => n, StringComparer.Ordinal).ToList();
        var expectedDoomed = new[] { "hist30.progress.jsonl", "orphan123.inputlist.txt" };
        Add("保留策略", "只删淘汰批次与孤儿的已知后缀文件（保留中的批次、未知文件不碰）",
            doomed.SequenceEqual(expectedDoomed), $"待删：{string.Join(",", doomed)}");

        // 3) 集成：旧快照 32 个批次 + 32 份 jobs 文件 + 1 个孤儿，启动后自动收敛
        var retStore = new QueueStore(Path.Combine(state, "retention"));
        var old = new QueueSnapshot();
        for (var i = 0; i < 32; i++) old.History.Add(HistoryBatch($"old{i}", now.AddMinutes(-i)));
        retStore.Save(old);
        for (var i = 0; i < 32; i++)
        {
            File.WriteAllText(Path.Combine(retStore.JobsDir, $"old{i}.progress.jsonl"), "{}");
        }
        File.WriteAllText(Path.Combine(retStore.JobsDir, "ghost.result.json"), "{}");
        File.WriteAllText(Path.Combine(retStore.JobsDir, "keep-me.txt"), "用户文件");

        // 本机是否真的能删掉文件：受管沙箱/安全软件下 File.Delete 可能"返回成功但文件仍在"
        // （重命名、复制正常，只有删除被吞）。这种情况下目录清单不可信，改按事件计数对账。
        var deleteEffective = DeleteTakesEffect(retStore.StateDir);

        using (var retService = new QueueService(retStore, repoRoot, logs))
        {
            var deadline = DateTime.UtcNow.AddSeconds(5);
            List<string> remaining;
            bool gone;
            while (true)
            {
                remaining = Directory.GetFiles(retStore.JobsDir)
                    .Select(f => Path.GetFileName(f)).OrderBy(n => n, StringComparer.Ordinal).ToList();
                gone = !remaining.Contains("old30.progress.jsonl")
                       && !remaining.Contains("old31.progress.jsonl")
                       && !remaining.Contains("ghost.result.json");
                if (gone || !deleteEffective || DateTime.UtcNow >= deadline) break;
                Thread.Sleep(100);
            }
            var trimmedOk = retService.History.Count == Retention.HistoryLimit;
            var keptOk = remaining.Contains("old0.progress.jsonl") && remaining.Contains("keep-me.txt");
            var eventsText = File.Exists(retStore.EventsPath) ? File.ReadAllText(retStore.EventsPath) : "";
            var deletedCount = DeletedJobFilesFromEvents(eventsText);
            Add("保留策略", "启动时收敛旧快照：批次裁到 30 个，淘汰批次的 jobs 文件按计划删除",
                trimmedOk && keptOk && (deleteEffective ? gone : deletedCount == 3),
                $"历史={retService.History.Count} / 剩余文件={remaining.Count}（删除生效={deleteEffective}，" +
                $"事件 deletedJobFiles={deletedCount}）");
        }

        var eventsText2 = File.Exists(retStore.EventsPath) ? File.ReadAllText(retStore.EventsPath) : "";
        Add("保留策略", "清理动作留事件 history-pruned（可审计）",
            eventsText2.Contains("history-pruned"),
            eventsText2.Contains("history-pruned")
                ? $"已记录（deletedJobFiles={DeletedJobFilesFromEvents(eventsText2)}）"
                : "未记录");
    }

    /// <summary>
    /// 删除在本机是否真的生效。返回 false 时，目录清单不能用来判定"文件已删"——
    /// 实测某些受管环境里 File.Delete 返回成功但文件仍在（重命名/复制不受影响）。
    /// </summary>
    private static bool DeleteTakesEffect(string dir)
    {
        var probe = Path.Combine(dir, "delete-probe-" + Guid.NewGuid().ToString("N")[..6] + ".tmp");
        try
        {
            File.WriteAllText(probe, "x");
            File.Delete(probe);
            return !File.Exists(probe);
        }
        catch
        {
            return false;
        }
    }

    /// <summary>从事件日志里取最近一次 history-pruned 的 deletedJobFiles 计数（取不到返回 -1）。</summary>
    private static int DeletedJobFilesFromEvents(string eventsText)
    {
        var last = -1;
        foreach (System.Text.RegularExpressions.Match match in
                 System.Text.RegularExpressions.Regex.Matches(eventsText, "\"deletedJobFiles\"\\s*:\\s*(\\d+)"))
        {
            if (int.TryParse(match.Groups[1].Value, out var value)) last = value;
        }
        return last;
    }

    private static Batch HistoryBatch(string jobId, DateTime createdUtc)
    {
        var batch = new Batch { MediaKind = MediaKind.Video, State = BatchState.Completed, CreatedUtc = createdUtc };
        batch.Segments.Add(new Segment
        {
            Inputs = { $@"D:\in\{jobId}.mp4" },
            State = SegmentState.Completed,
            JobId = jobId
        });
        return batch;
    }

    // ---------------- 已处理文件（V3.29.50 FR-4） ----------------

    /// <summary>
    /// 已处理文件列表：聚合粒度（只收终态、批次去重）、状态归一、四个检索维度、排序与上限。
    /// 全走纯函数，直接喂快照断言，不起界面、不碰文件系统。
    /// </summary>
    private static void CoreHistoryChecks()
    {
        var t0 = new DateTime(2026, 12, 7, 8, 0, 0, DateTimeKind.Utc);

        // 当前批次：一条待处理（不进列表）、一条完成、一条"完成但引擎说跳过"
        var current = new Batch { Id = "cur00000aaaa1111", MediaKind = MediaKind.Video, CreatedUtc = t0 };
        current.Settings.Mode = "video-movie";
        current.Segments.Add(new Segment { Inputs = { @"D:\in\pending.mp4" }, State = SegmentState.Pending });
        current.Segments.Add(new Segment
        {
            Inputs = { @"D:\in\done.mp4" },
            State = SegmentState.Completed,
            OutputPath = @"D:\out\done.mp4",
            SourceBytes = 1000,
            OutputBytes = 400,
            StartedUtc = t0.AddMinutes(1),
            FinishedUtc = t0.AddMinutes(2)
        });
        current.Segments.Add(new Segment
        {
            Inputs = { @"D:\in\small.mp4" },
            State = SegmentState.Completed,
            FileStatus = "SKIPPED_NOT_SMALLER",
            SkipReason = "输出不会更小",
            StartedUtc = t0.AddMinutes(2),
            FinishedUtc = t0.AddMinutes(3)
        });

        // 历史批次：图片分块一段两个文件，引擎状态 SKIPPED_*
        var imageBatch = new Batch { Id = "hist1111bbbb2222", MediaKind = MediaKind.Mixed, CreatedUtc = t0.AddMinutes(-30) };
        imageBatch.Settings.Mode = "image-batch";
        imageBatch.Segments.Add(new Segment
        {
            Inputs = { @"D:\pics\img1.jpg", @"D:\pics\img2.jpg" },
            Kind = MediaKind.Image,
            State = SegmentState.Skipped,
            FileStatus = "SKIPPED_HDR_OR_10BIT",
            SourceBytes = 2048,
            OutputBytes = 512,
            StartedUtc = t0,
            FinishedUtc = t0.AddMinutes(5)
        });

        // 历史批次：失败，没有引擎状态，只能按段状态归一
        var failedBatch = new Batch { Id = "hist3333cccc4444", MediaKind = MediaKind.Audio, CreatedUtc = t0.AddMinutes(-60) };
        failedBatch.Settings.Mode = "audio-lossy";
        failedBatch.Segments.Add(new Segment
        {
            Inputs = { @"D:\in\bad.flac" },
            State = SegmentState.Failed,
            FailureReason = "解码失败",
            FinishedUtc = t0.AddMinutes(6)
        });

        // 当前批次同时出现在 History 里（建批即入历史），必须按 Id 去重
        var snapshot = new QueueSnapshot
        {
            CurrentBatch = current,
            History = new List<Batch> { current, imageBatch, failedBatch }
        };

        var all = HistoryIndex.Collect(snapshot, new HistoryQuery { Limit = 0 });
        Add("已处理", "只聚合终态段、当前批次与历史按 Id 去重（待处理不进列表）",
            all.Count == 4
            && all.All(e => e.State != SegmentState.Pending)
            && all.Select(e => e.SegmentId).Distinct().Count() == 4
            && all.Count(e => e.BatchId == current.Id) == 2,
            $"{all.Count} 条 / 批次 {string.Join(",", all.Select(e => e.BatchId).Distinct())}");

        Add("已处理", "按 EffectiveUtc 从新到旧排（完成时间优先，缺失回落开始/建批）",
            all[0].BatchId == failedBatch.Id
            && all[1].BatchId == imageBatch.Id
            && all[2].Status == "SKIPPED_NOT_SMALLER"
            && all[3].OutputPath == @"D:\out\done.mp4",
            string.Join(" | ", all.Select(e => $"{e.Status}@{e.EffectiveUtc:HH:mm}")));

        Add("已处理", "状态归一：引擎逐文件状态优先，否则 Completed→SUCCESS / Skipped→SKIPPED / Failed→FAILED",
            HistoryIndex.NormalizeStatus(current.Segments[1]) == "SUCCESS"
            && HistoryIndex.NormalizeStatus(current.Segments[2]) == "SKIPPED_NOT_SMALLER"
            && HistoryIndex.NormalizeStatus(imageBatch.Segments[0]) == "SKIPPED_HDR_OR_10BIT"
            && HistoryIndex.NormalizeStatus(failedBatch.Segments[0]) == "FAILED"
            && HistoryIndex.NormalizeStatus(current.Segments[0]) == "PENDING",
            "四类终态 + Pending 兜底");

        Add("已处理", "状态过滤是“完全相等或前缀加下划线”：SKIPPED 命中 SKIPPED_*，SKIP 不命中",
            HistoryIndex.MatchesStatus("SKIPPED_NOT_SMALLER", new[] { "SKIPPED" })
            && HistoryIndex.MatchesStatus("success", new[] { "SUCCESS" })
            && !HistoryIndex.MatchesStatus("SKIPPED_NOT_SMALLER", new[] { "SKIP" })
            && !HistoryIndex.MatchesStatus("SUCCESS", new[] { "FAILED" })
            && HistoryIndex.SplitStatuses("success, SKIPPED;failed  Success").Count == 3,
            "SKIPPED→命中、SKIP→不命中、空格/逗号/分号拆分去重");

        Add("已处理", "关键字命中输出路径 / 输入路径 / 批次号前缀，且不区分大小写",
            HistoryIndex.Collect(snapshot, new HistoryQuery { Keyword = @"d:\OUT" }).Count == 1
            && HistoryIndex.Collect(snapshot, new HistoryQuery { Keyword = "PICS" }).Count == 1
            && HistoryIndex.Collect(snapshot, new HistoryQuery { Keyword = "hist3333" }).Count == 1
            && HistoryIndex.Collect(snapshot, new HistoryQuery { Keyword = "nomatch" }).Count == 0,
            "out→1 pics→1 hist3333→1 nomatch→0");

        Add("已处理", "媒体类型 / 模式 / 时间窗三个维度可叠加",
            HistoryIndex.Collect(snapshot, new HistoryQuery { Kind = MediaKind.Image }).Count == 1
            && HistoryIndex.Collect(snapshot, new HistoryQuery { Kind = MediaKind.Video, Mode = "video-movie" }).Count == 2
            && HistoryIndex.Collect(snapshot, new HistoryQuery { SinceUtc = t0.AddMinutes(4) }).Count == 2
            && HistoryIndex.Collect(snapshot, new HistoryQuery { UntilUtc = t0.AddMinutes(3) }).Count == 2
            && HistoryIndex.Collect(snapshot, new HistoryQuery { SinceUtc = t0.AddMinutes(3), UntilUtc = t0.AddMinutes(5) }).Count == 2
            && HistoryIndex.Collect(snapshot, new HistoryQuery { BatchId = "HIST" }).Count == 2,
            "image→1 video+mode→2 since4→2 until3→2 窗口→2 批次前缀HIST→2");

        Add("已处理", "上限按最新截断，0/负数=不限",
            HistoryIndex.Collect(snapshot, new HistoryQuery { Limit = 2 }).Count == 2
            && HistoryIndex.Collect(snapshot, new HistoryQuery { Limit = 2 })[0].BatchId == failedBatch.Id
            && HistoryIndex.Collect(snapshot, new HistoryQuery { Limit = 0 }).Count == 4
            && HistoryIndex.Collect(snapshot, new HistoryQuery { Limit = -5 }).Count == 4,
            "Limit2→最新两条，0/-5→全量");

        var image = all.First(e => e.DisplayName.StartsWith("img1", StringComparison.Ordinal));
        var line = QueueTui.BuildHistoryLine(image, 200);
        Add("已处理", "列表行含时间、类型、状态、多文件名与产物百分比",
            image.DisplayName == "img1.jpg 等 2 个文件"
            && image.RatioPercent is { } pct && Math.Abs(pct - 25.0) < 0.01
            && image.Seconds is { } secs && Math.Abs(secs - 300) < 0.5
            && line.Contains("图片", StringComparison.Ordinal)
            && line.Contains("SKIPPED_HDR_OR_10BIT", StringComparison.Ordinal)
            && line.Contains("img1.jpg 等 2 个文件", StringComparison.Ordinal)
            && line.Contains("25%", StringComparison.Ordinal),
            line);

        Add("已处理", "Ctrl+R / Ctrl+L 按 KeyCode 命中（含 Shift 形态与控制字符），裸字母不算",
            QueueTui.IsHistoryShortcut(new Key(KeyCode.R | KeyCode.CtrlMask))
            && QueueTui.IsHistoryShortcut(new Key(KeyCode.R | KeyCode.CtrlMask | KeyCode.ShiftMask))
            && QueueTui.IsHistoryShortcut(new Key((KeyCode)'\u0012' | KeyCode.CtrlMask))
            && !QueueTui.IsHistoryShortcut(new Key(KeyCode.R))
            && !QueueTui.IsHistoryShortcut(new Key(KeyCode.Z | KeyCode.CtrlMask))
            && QueueTui.IsLogDirectoryShortcut(new Key(KeyCode.L | KeyCode.CtrlMask))
            && QueueTui.IsLogDirectoryShortcut(new Key(KeyCode.L | KeyCode.CtrlMask | KeyCode.ShiftMask))
            && QueueTui.IsLogDirectoryShortcut(new Key((KeyCode)'\u000C' | KeyCode.CtrlMask))
            && !QueueTui.IsLogDirectoryShortcut(new Key(KeyCode.L))
            && !QueueTui.IsLogDirectoryShortcut(new Key(KeyCode.Z | KeyCode.CtrlMask))
            && QueueTui.HistorySelectionFor(0) is null
            && QueueTui.HistorySelectionFor(3) == 0,
            "Ctrl+R / Ctrl+Shift+R / 0x12 与 Ctrl+L / Ctrl+Shift+L / 0x0C 命中，裸字母不命中；空历史选中项为 null");
    }

    // ---------------- 预检（V3.29.0 FR-1） ----------------

    private static void CorePreflightChecks(string state, string repoRoot, string logs, string videoDir)
    {
        // 汇总口径：GPU / CPU / 跳过 三桶互斥，估时按倍速与分辨率档位折算。
        var report = new PreflightReport();
        report.Files.Add(new PreflightFile { Path = "a.mp4", Kind = MediaKind.Video, Status = "PLANNED", SkipReason = "ENCODE_AS_IS", PlannedEncoder = "amf-hevc", DurationSeconds = 100, ResolutionClass = "FHD_1080P_CLASS" });
        report.Files.Add(new PreflightFile { Path = "b.mp4", Kind = MediaKind.Video, Status = "PLANNED", PlannedEncoder = "x265", DurationSeconds = 100, ResolutionClass = "FHD_1080P_CLASS" });
        report.Files.Add(new PreflightFile { Path = "c.mp4", Kind = MediaKind.Video, Status = "SKIPPED_HDR_TO_SDR_UNSUPPORTED" });
        report.Files.Add(new PreflightFile { Path = "d.jpg", Kind = MediaKind.Image, Status = "NOT_PREFLIGHTED" });
        report.Recount();
        var expected = 100 / 3.0 + 100 / 0.5;
        Add("预检", "分流计数与估时口径（GPU/CPU/跳过 互斥，图片不计编码器）",
            report.GpuCount == 1 && report.CpuCount == 1 && report.SkipCount == 1
            && report.UnknownEncoderCount == 0 && Math.Abs(report.EstimatedSeconds - expected) < 1.0,
            $"gpu={report.GpuCount} cpu={report.CpuCount} skip={report.SkipCount} 未知={report.UnknownEncoderCount} 估时={report.EstimatedSeconds:0.0}s（应 {expected:0.0}s）");

        // 分辨率档位必须按精确类名匹配：Contains("720") 会把 SD_BELOW_720P 误命中 0.6，
        // Contains("2160") 对 UHD_4K_PLUS_CLASS 根本不命中（3.5 是死代码）。
        var tiers = new (string? Class, double Factor)[]
        {
            ("UHD_4K_PLUS_CLASS", 3.5),
            ("QHD_1440P_CLASS", 2.2),
            ("FHD_1080P_CLASS", 1.0),
            ("HD_720P_CLASS", 0.6),
            ("SD_BELOW_720P", 0.5),
            (null, 0.5)
        };
        var tierOk = true;
        var tierDetail = new List<string>();
        foreach (var (cls, factor) in tiers)
        {
            var probe = new PreflightReport();
            probe.Files.Add(new PreflightFile
            {
                Path = "t.mp4", Kind = MediaKind.Video, Status = "PLANNED",
                PlannedEncoder = "amf-hevc", DurationSeconds = 100, ResolutionClass = cls
            });
            probe.Recount();
            var expectedSeconds = 100 / (3.0 * factor);
            var ok = Math.Abs(probe.EstimatedSeconds - expectedSeconds) < 0.01;
            if (!ok) tierOk = false;
            tierDetail.Add($"{cls ?? "(null)"}={probe.EstimatedSeconds:0.00}s(应 {expectedSeconds:0.00})");
        }
        Add("预检", "分辨率档位按精确类名折算（SD 不误命中 720p，4K 档真正生效）",
            tierOk, string.Join(" ", tierDetail));

        Add("预检", "估时明确标注为粗估而非完成时间承诺",
            report.EstimateBasis.Contains("粗估") && report.EstimateBasis.Contains("1080p"),
            report.EstimateBasis);

        // 动漫数据（V3.29.4）：沿用 movie 一档，两档码率扫描已定稿，不再标 temporary——
        // 界面与预检因此不再提示"参数临时"，用户看到的模式名就是最终结论。
        var anime = Modes.Find("动漫");
        Add("预检", "动漫模式存在、沿用 movie 的 profile 与 QP 22/24，且参数已定稿（不再标临时）",
            anime is not null && anime.Id == "video-anime" && anime.VideoProfile == "movie"
            && anime.AmfQpI == 22 && anime.AmfQpP == 24 && !anime.Temporary,
            anime is null ? "没找到" : $"{anime.Id} profile={anime.VideoProfile} QP={anime.AmfQpI}/{anime.AmfQpP} temporary={anime.Temporary}");

        // 输出方式未设置 → 预检直接给阻塞，且不去起引擎（早退路径，不该有进程）。
        var store = new QueueStore(Path.Combine(state, "preflight"));
        var service = new PreflightService(store, repoRoot, logs);
        var settings = new BatchSettings();
        OutputSettings.Clear(settings);
        var blocked = service.Run(new[] { videoDir }, new PreflightOptions { Settings = settings });
        Add("预检", "输出方式未设置时给出阻塞而不起引擎",
            !blocked.Ok && blocked.Blocking.Any(b => b.Contains("输出方式")) && blocked.Files.Count == 0,
            $"阻塞={blocked.Blocking.Count} 结论={blocked.Files.Count} 首条={(blocked.Blocking.FirstOrDefault() ?? "无")}");

        // V3.29.13（审阅 P1-3）：引擎 -Plan 的技术性失败只降级报告，不阻断开始——
        // PRD R10"预检失败不阻断开始"。这里断言判定口径本身，不伪造一个坏引擎。
        var planGap = new PreflightReport { VideoCount = 2 };
        planGap.PlanUnavailable.Add("模拟：视频预检超时（exit=124）");
        planGap.Recount();
        Add("预检", "计划不可用不阻断开始（Ok 仍真，PlanComplete 假）",
            planGap.Ok && !planGap.PlanComplete && planGap.Blocking.Count == 0,
            $"Ok={planGap.Ok} PlanComplete={planGap.PlanComplete} 阻塞={planGap.Blocking.Count} 不可用={planGap.PlanUnavailable.Count}");

        // V3.29.13（审阅 P1-2）：预检要能取消——取消令牌一置位就抛 OperationCanceledException，
        // 且不把 preflight-* 临时目录留在 jobs 下。
        var cancelStore = new QueueStore(Path.Combine(state, "preflight-cancel"));
        var cancelLogs = Path.Combine(state, "preflight-cancel-logs");
        Directory.CreateDirectory(cancelLogs);
        var cancelService = new PreflightService(cancelStore, repoRoot, cancelLogs);
        var cancelSettings = new BatchSettings();
        OutputSettings.UseSource(cancelSettings);
        var cancelCts = new CancellationTokenSource();
        cancelCts.Cancel();
        var cancelled = false;
        try
        {
            cancelService.Run(new[] { videoDir }, new PreflightOptions { Settings = cancelSettings }, cancelCts.Token);
        }
        catch (OperationCanceledException) { cancelled = true; }
        finally { cancelCts.Dispose(); }
        var jobsRoot = Path.Combine(cancelLogs, "jobs");
        var leftoverDirs = Directory.Exists(jobsRoot) ? Directory.GetDirectories(jobsRoot, "preflight-*").Length : 0;
        Add("预检", "取消预检抛取消异常且不留临时目录",
            cancelled && leftoverDirs == 0,
            $"取消={cancelled} 残留目录={leftoverDirs}");
    }

    // ---------------- 冲突策略与顺序策略（V3.28.3） ----------------

    private static void CorePolicyChecks(string state, string repoRoot, string logs)
    {
        var store = new QueueStore(Path.Combine(state, "policy"));
        var runner = new EngineRunner(store, repoRoot, logs);
        var outRoot = Path.Combine(state, "policy-out");
        Directory.CreateDirectory(outRoot);

        var batch = new Batch { MediaKind = MediaKind.Video };
        batch.Settings.OutputMode = "external";
        batch.Settings.OutputRoot = outRoot;
        var group = new RunGroup { Segments = new[] { new Segment { Kind = MediaKind.Video, Inputs = { @"D:\in\a.mp4" } } } };

        var skipArgs = string.Join(" ", runner.BuildArguments(batch, group, "job-skip", "p.jsonl", "r.json", "c.flag"));
        batch.Settings.ConflictPolicy = "overwrite";
        var overwriteArgs = string.Join(" ", runner.BuildArguments(batch, group, "job-ow", "p.jsonl", "r.json", "c.flag"));
        Add("冲突策略", "默认 skip 不传 -Overwrite，overwrite 才传",
            !skipArgs.Contains("-Overwrite") && overwriteArgs.Contains("-Overwrite")
            && skipArgs.Contains("-Profile") && overwriteArgs.Contains("-Profile"),
            $"skip 含={skipArgs.Contains("-Overwrite")} overwrite 含={overwriteArgs.Contains("-Overwrite")}");

        // P-001：-AudioFallback 默认 off 时命令行必须逐字不变（不传），只有显式 reencode 才出现。
        batch.Settings.ConflictPolicy = "skip";
        batch.Settings.AudioFallback = "off";
        var fallbackOffArgs = string.Join(" ", runner.BuildArguments(batch, group, "job-af0", "p.jsonl", "r.json", "c.flag"));
        batch.Settings.AudioFallback = "reencode";
        var fallbackOnArgs = string.Join(" ", runner.BuildArguments(batch, group, "job-af1", "p.jsonl", "r.json", "c.flag"));
        Add("音频兜底", "off 时命令行不出现 -AudioFallback，reencode 时出现在视频分支（P-001）",
            !fallbackOffArgs.Contains("-AudioFallback")
            && fallbackOnArgs.Contains("-AudioFallback reencode"),
            $"off 含={fallbackOffArgs.Contains("-AudioFallback")} reencode 含={fallbackOnArgs.Contains("-AudioFallback reencode")}");

        // 顺序策略只决定"谁先当队首"，组内规则仍归 PickGroup。
        var mixed = new Batch { MediaKind = MediaKind.Mixed };
        var image = new Segment { Kind = MediaKind.Image, Inputs = { @"D:\in\a.jpg" } };
        var video1 = new Segment { Kind = MediaKind.Video, Inputs = { @"D:\in\b.mp4" } };
        var audio = new Segment { Kind = MediaKind.Audio, Inputs = { @"D:\in\c.wav" } };
        var video2 = new Segment { Kind = MediaKind.Video, Inputs = { @"D:\in\d.mp4" } };
        var pending = new List<Segment> { image, video1, audio, video2 };

        var videoFirst = QueueService.OrderPending(mixed, pending);
        mixed.Settings.OrderPolicy = "as-added";
        var asAdded = QueueService.OrderPending(mixed, pending);
        Add("顺序策略", "video-first 把视频提到队首，as-added 保持首次出现顺序",
            videoFirst[0].Kind == MediaKind.Video && videoFirst[1].Kind == MediaKind.Video
            && videoFirst[3].Kind == MediaKind.Image
            && asAdded[0].Kind == MediaKind.Image && asAdded[1].Kind == MediaKind.Video
            && pending[0].Kind == MediaKind.Image,
            $"video-first={string.Join(",", videoFirst.Select(s => s.Kind))} as-added={string.Join(",", asAdded.Select(s => s.Kind))}");

        // V3.28.4：预检结论要能改队首——GPU 一段只跑一条，CPU 段跟它并行也不抢显存。
        var cpuVideo = new Segment { Kind = MediaKind.Video, Inputs = { @"D:\in\x265.mp4" }, PlannedEncoder = "x265" };
        var gpuVideo = new Segment { Kind = MediaKind.Video, Inputs = { @"D:\in\amf.mp4" }, PlannedEncoder = "amf-hevc" };
        var unknownVideo = new Segment { Kind = MediaKind.Video, Inputs = { @"D:\in\unk.mp4" } };
        var ordered = QueueService.OrderPending(new Batch { MediaKind = MediaKind.Video },
            new List<Segment> { cpuVideo, gpuVideo, unknownVideo });
        Add("顺序策略", "同类内按预检结论把 AMF 提前，未知结论排在中间、CPU 收尾",
            ordered[0].PlannedEncoder == "amf-hevc"
            && ordered[1].PlannedEncoder is null && ordered[2].PlannedEncoder == "x265",
            $"顺序={string.Join(",", ordered.Select(s => s.PlannedEncoder ?? "null"))}");

        // V3.29.16：无人值守的 -y 覆盖以前走 UpdateDefaults，会把模式 / 输出根留在持久默认值里——
        // 计划任务跑过一次，之后不带该参数的交互式 TUI 也会继续往同一个根写。收尾必须还原。
        // V3.29.18：覆盖类开关已不再进默认设置（见下面那条），这里只剩下位置/模式要还原。
        var oneShotStore = new QueueStore(Path.Combine(state, "oneshot"));
        using var oneShotService = new QueueService(oneShotStore, repoRoot, logs);
        var beforeOverrides = oneShotService.ViewSnapshot().Defaults.Clone();
        var snapshotToRestore = oneShotService.ViewSnapshot().Defaults.Clone();
        Program.ApplyOverrides(oneShotService, "video", null, null, "source");
        var afterOverrides = oneShotService.ViewSnapshot().Defaults;
        var overridden = afterOverrides.OutputMode == "source";
        oneShotService.RestoreDefaults(snapshotToRestore);
        var restored = oneShotService.ViewSnapshot().Defaults;
        Add("无人值守", "-y 的模式/输出只作用于本次，收尾把默认设置还回去",
            overridden
            && restored.ConflictPolicy == beforeOverrides.ConflictPolicy
            && restored.OutputMode == beforeOverrides.OutputMode
            && restored.Mode == beforeOverrides.Mode,
            $"覆盖后 conflict={afterOverrides.ConflictPolicy}/output={afterOverrides.OutputMode}；" +
            $"还原后 conflict={restored.ConflictPolicy}/output={restored.OutputMode}/mode={restored.Mode}");

        // V3.29.51：跑到一半的批次设置是冻结的，-y 追加的新文件按它落盘，而回显读的是本次参数。
        // 计划任务里这表现为"产物落到上一次的目录"，没有任何提示——设置对不上要在入队前退出 2。
        var halfRun = new Batch
        {
            MediaKind = MediaKind.Video,
            Settings = new BatchSettings { OutputMode = "external", OutputRoot = Path.Combine(state, "out-old"), Mode = "movie" },
            Segments =
            {
                new Segment { State = SegmentState.Completed },
                new Segment { State = SegmentState.Pending }
            }
        };
        var mismatchNow = Program.HeadlessSettingsMismatch(halfRun,
            new BatchSettings { OutputMode = "source", Mode = "movie" });
        Add("无人值守", "跑到一半的批次与本次输出方式不一致 → 拦下（说明里带两边设置）",
            mismatchNow is not null && mismatchNow.Contains("源目录") && mismatchNow.Contains("out-old"),
            mismatchNow is null ? "未拦截" : mismatchNow.Replace("\n", " "));

        var finishedBatch = new Batch
        {
            MediaKind = MediaKind.Video,
            Settings = halfRun.Settings,
            Segments = { new Segment { State = SegmentState.Completed } }
        };
        Add("无人值守", "设置一致（含输出根末尾分隔符差异）/ 批次已结束 / 没有批次 → 不拦",
            Program.HeadlessSettingsMismatch(halfRun,
                new BatchSettings { OutputMode = "external", OutputRoot = Path.Combine(state, "out-old") + Path.DirectorySeparatorChar, Mode = "movie" }) is null
            && Program.HeadlessSettingsMismatch(finishedBatch, new BatchSettings { OutputMode = "source", Mode = "movie" }) is null
            && Program.HeadlessSettingsMismatch(null, new BatchSettings { OutputMode = "source", Mode = "movie" }) is null,
            "误拦了一致的设置或已结束的批次");

        // V3.29.18：统一口径——危险开关（--overwrite 覆盖已有产物、--replace-untracked 覆盖无清单产物）
        // 一律一次性：只进本次批次的设置，默认设置一位都不能变。以前 --overwrite 会写默认设置，
        // 跑过一次就粘住，之后每次运行都悄悄覆盖别人的产物；要长期覆盖只能显式到 F10 设。
        var defaultsBeforeReplace = oneShotService.ViewSnapshot().Defaults.Clone();
        var oneShotSettings = Program.OneShotOverrides(oneShotService, overwrite: true, replaceUntracked: true);
        var defaultsAfterReplace = oneShotService.ViewSnapshot().Defaults;
        Add("一次性覆盖", "危险开关（--overwrite / --replace-untracked）只进本次批次设置，不写默认设置",
            oneShotSettings is { ConflictPolicy: "overwrite", VideoReplaceUntracked: true }
            && defaultsAfterReplace.ConflictPolicy == defaultsBeforeReplace.ConflictPolicy
            && defaultsAfterReplace.VideoReplaceUntracked == defaultsBeforeReplace.VideoReplaceUntracked
            && defaultsBeforeReplace.ConflictPolicy == "skip"
            && Program.OneShotOverrides(oneShotService, overwrite: false, replaceUntracked: false) is null,
            $"本次 conflict={oneShotSettings?.ConflictPolicy}/replace={oneShotSettings?.VideoReplaceUntracked}；" +
            $"默认 conflict={defaultsBeforeReplace.ConflictPolicy}→{defaultsAfterReplace.ConflictPolicy} " +
            $"replace={defaultsBeforeReplace.VideoReplaceUntracked}→{defaultsAfterReplace.VideoReplaceUntracked}");

        // V3.29.107：--gpu-util-* 一次性开关。三件事要成立：解析出来的值与给的一致、越界在命令行就拒、
        // 落进批次设置的那一份与默认设置互不污染（尤其"只开降档"要自动补观测，否则引擎启动即拒）。
        var gpuParsed = Program.Parse(new[] { "add", @"D:\in", "--out", @"D:\out",
            "--gpu-util-watchdog", "--gpu-util-downshift",
            "--gpu-util-max-percent", "55", "--gpu-util-poll-seconds", "20",
            "--gpu-util-downshift-after-files", "3", "--gpu-util-downshift-qp-step", "5",
            "--gpu-util-downshift-crf-step", "3", "--gpu-util-downshift-max-steps", "4" });
        Add("一次性覆盖", "GPU 利用率开关解析：开关与数值都落到同一个覆盖对象",
            gpuParsed.Error is null && gpuParsed.GpuUtil is
            {
                Watchdog: true, Downshift: true, MaxPercent: 55, PollSeconds: 20,
                AfterFiles: 3, QpStep: 5, CrfStep: 3, MaxSteps: 4, Observe: false
            },
            gpuParsed.Error ?? System.Text.Json.JsonSerializer.Serialize(gpuParsed.GpuUtil));

        var gpuOutOfRange = Program.Parse(new[] { "add", @"D:\in", "--out", @"D:\out", "--gpu-util-max-percent", "40" });
        var gpuBadStep = Program.Parse(new[] { "add", @"D:\in", "--out", @"D:\out", "--gpu-util-downshift-max-steps", "9" });
        Add("一次性覆盖", "GPU 利用率开关越界在命令行就拒（阈值 40 / 档数 9），不留给引擎 throw",
            gpuOutOfRange.Error is not null && gpuOutOfRange.Error.Contains("50~100")
            && gpuBadStep.Error is not null && gpuBadStep.Error.Contains("1~4"),
            $"阈值40={gpuOutOfRange.Error ?? "未拒"}；档数9={gpuBadStep.Error ?? "未拒"}");

        var defaultsBeforeGpu = oneShotService.ViewSnapshot().Defaults.Clone();
        var gpuSettings = Program.OneShotOverrides(oneShotService, overwrite: false, replaceUntracked: false,
            new Program.GpuUtilOverride(Observe: true, MaxPercent: 55, Downshift: true, AfterFiles: 3));
        var defaultsAfterGpu = oneShotService.ViewSnapshot().Defaults;
        Add("一次性覆盖", "GPU 利用率开关只进本次批次设置，默认设置一位都不动",
            gpuSettings is { GpuUtilObserve: true, GpuUtilDownshift: true, GpuUtilMaxPercent: 55, GpuUtilDownshiftAfterFiles: 3 }
            && defaultsAfterGpu.GpuUtilObserve == defaultsBeforeGpu.GpuUtilObserve
            && defaultsAfterGpu.GpuUtilDownshift == defaultsBeforeGpu.GpuUtilDownshift
            && defaultsAfterGpu.GpuUtilMaxPercent == defaultsBeforeGpu.GpuUtilMaxPercent
            && !defaultsBeforeGpu.GpuUtilObserve && !defaultsBeforeGpu.GpuUtilDownshift,
            $"本次 observe={gpuSettings?.GpuUtilObserve}/downshift={gpuSettings?.GpuUtilDownshift}/max={gpuSettings?.GpuUtilMaxPercent}；" +
            $"默认 observe={defaultsBeforeGpu.GpuUtilObserve}→{defaultsAfterGpu.GpuUtilObserve}");

        var downshiftOnly = Program.OneShotOverrides(oneShotService, overwrite: false, replaceUntracked: false,
            new Program.GpuUtilOverride(Downshift: true));
        Add("一次性覆盖", "只给 --gpu-util-downshift 时自动补观测（否则引擎启动即拒）",
            downshiftOnly is { GpuUtilDownshift: true, GpuUtilObserve: true, GpuUtilWatchdog: false },
            downshiftOnly is null ? "未生成设置" : $"observe={downshiftOnly.GpuUtilObserve}/watchdog={downshiftOnly.GpuUtilWatchdog}");

        var gpuEnvelope = System.Text.Json.JsonSerializer.Serialize(
            new Program.QueueAddRequest(new[] { @"D:\in" }, "video", null, "source", null, false, null, null, false, false,
                ManifestDir: null, GpuUtil: new Program.GpuUtilOverride(Observe: true, MaxPercent: 55)),
            Program.PipeJson);
        var gpuBack = System.Text.Json.JsonSerializer.Deserialize<Program.QueueAddRequest>(gpuEnvelope, Program.PipeJson);
        Add("一次性覆盖", "GPU 利用率开关随管道请求体过一遍 JSON 不丢字段",
            gpuBack?.GpuUtil is { Observe: true, MaxPercent: 55, Downshift: false } && !gpuBack.GpuUtil.IsEmpty,
            gpuEnvelope);

        // V3.29.109：--thermal-* 一次性开关。与 GPU 那组同一套要求，另加一条这台机器特有的坑：
        // 引擎在阈值 ≤ 0 时整套温控直接跳过，RequireSensor/Watchdog 会变成静默空转或派发即拒，
        // 所以"有开关没阈值"必须在入队前就被拦下来。
        var thermalParsed = Program.Parse(new[] { "add", @"D:\in", "--out", @"D:\out",
            "--thermal-max-c", "85", "--thermal-resume-c", "77",
            "--thermal-watchdog", "--thermal-require-sensor" });
        Add("一次性覆盖", "温度保护开关解析：阈值/回差/两个开关都落到同一个覆盖对象",
            thermalParsed.Error is null && thermalParsed.Thermal is
            { MaxC: 85, ResumeC: 77, Watchdog: true, RequireSensor: true },
            thermalParsed.Error ?? System.Text.Json.JsonSerializer.Serialize(thermalParsed.Thermal));

        var thermalOutOfRange = Program.Parse(new[] { "add", @"D:\in", "--out", @"D:\out", "--thermal-max-c", "130" });
        var thermalBadResume = Program.Parse(new[] { "add", @"D:\in", "--out", @"D:\out", "--thermal-resume-c", "0" });
        Add("一次性覆盖", "温度保护开关越界在命令行就拒（阈值 130 / 回差 0），不留给引擎 throw",
            thermalOutOfRange.Error is not null && thermalOutOfRange.Error.Contains("1~120")
            && thermalBadResume.Error is not null && thermalBadResume.Error.Contains("1~120"),
            $"阈值130={thermalOutOfRange.Error ?? "未拒"}；回差0={thermalBadResume.Error ?? "未拒"}");

        var defaultsBeforeThermal = oneShotService.ViewSnapshot().Defaults.Clone();
        var thermalSettings = Program.OneShotOverrides(oneShotService, overwrite: false, replaceUntracked: false,
            gpuUtil: null, new Program.ThermalOverride(MaxC: 85, Watchdog: true));
        var defaultsAfterThermal = oneShotService.ViewSnapshot().Defaults;
        Add("一次性覆盖", "温度保护开关只进本次批次设置，默认设置一位都不动",
            thermalSettings is { ThermalMaxC: 85, ThermalWatchdog: true }
            && defaultsAfterThermal.ThermalMaxC == defaultsBeforeThermal.ThermalMaxC
            && defaultsAfterThermal.ThermalWatchdog == defaultsBeforeThermal.ThermalWatchdog
            && defaultsBeforeThermal.ThermalMaxC == 0 && !defaultsBeforeThermal.ThermalWatchdog,
            $"本次 maxC={thermalSettings?.ThermalMaxC}/watchdog={thermalSettings?.ThermalWatchdog}；" +
            $"默认 maxC={defaultsBeforeThermal.ThermalMaxC}→{defaultsAfterThermal.ThermalMaxC}");

        var watchdogNoThreshold = new Program.ThermalOverride(Watchdog: true)
            .Problem(new BatchSettings());
        var sensorNoThreshold = new Program.ThermalOverride(RequireSensor: true)
            .Problem(new BatchSettings());
        var resumeAboveMax = new Program.ThermalOverride(MaxC: 80, ResumeC: 82)
            .Problem(new BatchSettings());
        var thermalOk = new Program.ThermalOverride(MaxC: 85).Problem(new BatchSettings());
        Add("一次性覆盖", "温控缺阈值 / 回差 ≥ 阈值在入队前就拦（引擎要到派发才 throw）",
            watchdogNoThreshold is not null && watchdogNoThreshold.Contains("必须有一个明确的暂停阈值")
            && sensorNoThreshold is not null && sensorNoThreshold.Contains("只在有阈值时才有意义")
            && resumeAboveMax is not null && resumeAboveMax.Contains("必须低于暂停阈值")
            && thermalOk is null,
            $"缺阈值={watchdogNoThreshold ?? "未拦"}；回差倒挂={resumeAboveMax ?? "未拦"}；合法={thermalOk ?? "通过"}");

        var thermalEnvelope = System.Text.Json.JsonSerializer.Serialize(
            new Program.QueueAddRequest(new[] { @"D:\in" }, "video", null, "source", null, false, null, null, false, false,
                ManifestDir: null, GpuUtil: null, Thermal: new Program.ThermalOverride(MaxC: 85, RequireSensor: true)),
            Program.PipeJson);
        var thermalBack = System.Text.Json.JsonSerializer.Deserialize<Program.QueueAddRequest>(thermalEnvelope, Program.PipeJson);
        Add("一次性覆盖", "温度保护开关随管道请求体过一遍 JSON 不丢字段",
            thermalBack?.Thermal is { MaxC: 85, RequireSensor: true, Watchdog: false } && !thermalBack.Thermal.IsEmpty,
            thermalEnvelope);
    }


}
