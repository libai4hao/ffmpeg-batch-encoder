using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Fbe.Queue.Core;
using Terminal.Gui.Drivers;
using Terminal.Gui.Input;

namespace Fbe.Tui;

/// <summary>
/// 验收自检：对应《推荐方案-TUI-单类型批次》§11 与 PRD §11.1。
/// 默认只跑核心逻辑（不启动引擎）；--engines 追加真实引擎端到端。
/// </summary>
public static class SelfTest
{
    private sealed class Check
    {
        public string Area { get; init; } = "";
        public string Name { get; init; } = "";
        public bool Pass { get; init; }
        /// <summary>本机不具备判定条件（例如文件系统把删除虚拟化）时置位：不算通过，也不算失败。</summary>
        public bool Skipped { get; init; }
        public string Detail { get; init; } = "";
    }

    private static readonly List<Check> Results = new();

    /// <param name="requireNoSkip">
    /// V3.29.16：SKIP 只能说明"本机判不了"，不能当通过。CI 上必须每一项都真的判过，
    /// 否则"取消回退删除 partial"这种回归在虚拟化了删除的环境里会静默变成零覆盖。
    /// </param>
    public static int Run(string stateDir, string repoRoot, string logDir, bool withEngines, bool keep, string? workRoot = null,
        bool requireNoSkip = false)
    {
        var work = string.IsNullOrWhiteSpace(workRoot)
            ? CreateWorkDir(Path.GetTempPath())
            : CreateWorkDir(Path.GetFullPath(workRoot));
        var state = Path.Combine(work, "state");
        var logs = Path.Combine(work, "logs");
        var inputs = Path.Combine(work, "in");
        Directory.CreateDirectory(inputs);

        Console.WriteLine($"自检工作目录：{work}");
        Console.WriteLine($"引擎仓库：{repoRoot}");
        Console.WriteLine(withEngines ? "模式：核心 + 真实引擎端到端" : "模式：仅核心逻辑（加 --engines 跑真实引擎）");
        Console.WriteLine();

        try
        {
            // 自检把"新装默认清单根"钉到工作目录：不依赖用户 profile 是否可写（V3.29.22）。
            ManifestPaths.RootOverride = Path.Combine(work, "manifest-root-default");
            var videoDir = MakeDir(inputs, "video");
            var imageDir = MakeDir(inputs, "image");
            var audioDir = MakeDir(inputs, "audio");
            var mixedDir = MakeDir(inputs, "mixed");
            var outputDir = MakeDir(inputs, "outputs");

            WriteDummy(videoDir, "v1.mp4");
            WriteDummy(videoDir, "v2.mkv");
            WriteDummy(imageDir, "i1.jpg");
            WriteDummy(imageDir, "i2.png");
            WriteDummy(audioDir, "a1.wav");
            WriteDummy(mixedDir, "m1.mp4");
            WriteDummy(mixedDir, "m2.jpg");
            WriteDummy(mixedDir, "m3.wav");
            WriteDummy(outputDir, "x.hevc.mp4");
            WriteDummy(outputDir, "y.optimized.jpg");
            WriteDummy(outputDir, "z.ffmpeg-batch.json");
            WriteDummy(outputDir, "real.jpg");

            var before = SnapshotHashes(inputs);

            CoreImportChecks(videoDir, imageDir, audioDir, outputDir);
            CoreTypeLockChecks(state, repoRoot, logs, videoDir, imageDir, audioDir, mixedDir);
            CoreReconcileChecks(state, repoRoot, logs, videoDir);
            CoreSchemaChecks(state);
            CoreContractChecks(state, repoRoot, logs, work, videoDir);
            CorePackVersionChecks(state, repoRoot, logs, work, videoDir);
            CorePipeV1Checks(state, repoRoot, logs, work, videoDir);
            CorePathListChecks(work, repoRoot);
            CoreIntakeChecks();
            CoreSettingsChecks(state, repoRoot, logs, videoDir);
            CorePathParsingChecks(work);
            CoreKeyChecks();
            CoreMetricsChecks();
            CoreThreadChecks(state, repoRoot, logs, work);
            CoreViewSnapshotChecks(state, repoRoot, logs, work);
            CoreStableChecks(work);
            CoreDispatchWiringCheck(state, repoRoot, logs);
            CoreGateChecks(state, repoRoot, logs);
            CoreCancelFallbackChecks(state, repoRoot, logs, work, videoDir);
            CoreProgressPersistChecks(state, repoRoot, logs, work, videoDir);
            CoreWorkerResilienceChecks(state, repoRoot, logs, work, videoDir);
            CoreShutdownLifecycleChecks(state, repoRoot, logs, work, videoDir);
            CoreChunkChecks(state, repoRoot, logs, work, videoDir);
            CoreMirrorRootChecks(state, repoRoot, logs, work);
            CoreVolumeAndSkipChecks(state, repoRoot, logs, work);
            CoreModeChecks(state, repoRoot, logs, videoDir, mixedDir);
            CoreMixedBatchChecks(state, repoRoot, logs, videoDir, mixedDir);
            CorePreflightChecks(state, repoRoot, logs, videoDir);
            CorePolicyChecks(state, repoRoot, logs);
            CoreGpuSamplerChecks(work, repoRoot, logs);

            if (withEngines)
            {
                EngineChecks(state, repoRoot, logs, work, inputs, before);
                EngineMixedChecks(state, repoRoot, logs, work);
            }

            var after = SnapshotHashes(inputs);
            var changed = before.Keys.Where(k => !after.TryGetValue(k, out var v) || v != before[k]).ToList();
            Add("源文件保护", "全部自检前后源文件 SHA-256 不变", changed.Count == 0,
                changed.Count == 0 ? $"{before.Count} 个文件全部一致" : $"变化：{string.Join(", ", changed.Take(5))}");
        }
        catch (Exception ex)
        {
            Add("自检", "执行未抛异常", false, ex.ToString());
        }
        finally
        {
            ManifestPaths.RootOverride = null;
            if (!keep && Directory.Exists(work))
            {
                try { Directory.Delete(work, true); } catch { /* 忽略 */ }
            }
            else if (Directory.Exists(work))
            {
                Console.WriteLine($"保留工作目录：{work}");
            }
        }

        Console.WriteLine();
        foreach (var check in Results)
        {
            var tag = check.Skipped ? "SKIP" : check.Pass ? "PASS" : "FAIL";
            Console.WriteLine($"  [{tag}] {check.Area} :: {check.Name}（{check.Detail}）");
        }

        var pass = Results.Count(c => c.Pass && !c.Skipped);
        var fail = Results.Count(c => !c.Pass && !c.Skipped);
        var skip = Results.Count(c => c.Skipped);
        Console.WriteLine();
        Console.WriteLine($"自检结果：PASS {pass} / FAIL {fail} / SKIP {skip}（共 {Results.Count} 项）");

        // 项数的单一事实源（Test-Docs-Consistency 会拿它跟 queue/README 与 CODE-MAP 对账）。
        // 加/删断言时同步改这两个常量，忘了就会在这里红。
        var expected = withEngines ? EngineCheckCount : CoreCheckCount;
        if (Results.Count != expected)
        {
            Console.WriteLine($"自检项数与声明不符：实际 {Results.Count} 项，声明 {expected} 项" +
                              "（改断言后同步更新 SelfTest.CoreCheckCount / EngineCheckCount，以及 queue/README 与 CODE-MAP 的 queue-selftest 标记）");
            return 2;
        }

        // SKIP 不是通过：--strict-skip 下只要有一项判不了就红，并把"为什么判不了"再打一遍。
        if (requireNoSkip && skip > 0)
        {
            Console.WriteLine();
            Console.WriteLine($"自检要求零 SKIP（--strict-skip），实际 {skip} 项判不了：");
            foreach (var check in Results.Where(c => c.Skipped))
            {
                Console.WriteLine($"  [SKIP] {check.Area} :: {check.Name}（{check.Detail}）");
            }
            return 1;
        }

        return fail == 0 ? 0 : 1;
    }

    /// <summary>
    /// 自检工作目录：优先 baseDir；不可写（受管环境里 %TEMP% 常被拒）就退到程序目录旁的 .fbe-queue，
    /// 这样 `fbe-queue selftest` 不用先手动改 $env:TEMP 也能跑。
    /// </summary>
    private static string CreateWorkDir(string baseDir)
    {
        var name = "fbe-selftest-" + Guid.NewGuid().ToString("N")[..8];
        var primary = Path.Combine(baseDir, name);
        try
        {
            Directory.CreateDirectory(primary);
            return primary;
        }
        catch (Exception ex) when (ex is UnauthorizedAccessException or IOException)
        {
            var fallback = Path.Combine(AppContext.BaseDirectory, ".fbe-queue", name);
            Directory.CreateDirectory(fallback);
            Console.WriteLine($"自检：{baseDir} 不可写（{ex.GetType().Name}），改用 {fallback}");
            return fallback;
        }
    }

    /// <summary>核心自检项数（不含真实引擎）。与 queue/README、CODE-MAP 的标记对账。</summary>
    public const int CoreCheckCount = 276;

    /// <summary>含真实引擎端到端的项数。</summary>
    public const int EngineCheckCount = 299;

    private static void Add(string area, string name, bool pass, string detail) =>
        Results.Add(new Check { Area = area, Name = name, Pass = pass, Detail = detail });

    /// <summary>本机不具备判定条件时的降级：既不算通过也不算失败，明细里必须写清为什么。</summary>
    private static void AddSkipped(string area, string name, string detail) =>
        Results.Add(new Check { Area = area, Name = name, Skipped = true, Detail = detail });

    /// <summary>
    /// 探针：这台机器上的删除是不是真的生效。某些受管环境（文件系统过滤驱动/快照沙箱）里
    /// DeleteFile 返回成功、文件却仍在——那就无法判定“已删掉”，只能降级成 SKIP。
    /// </summary>
    private static bool ProbeDeleteWorks(string dir)
    {
        var probe = Path.Combine(dir, ".delete-probe-" + Guid.NewGuid().ToString("N")[..8] + ".tmp");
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

    // ---------------- 核心逻辑 ----------------

    private static void CoreImportChecks(string videoDir, string imageDir, string audioDir, string outputDir)
    {
        var importer = new ImportService();
        var options = new ImportOptions { StableSeconds = 0 };

        var video = importer.Scan(new[] { videoDir }, options);
        Add("导入", "目录递归按扩展名分类（视频）",
            video.Candidates.Count == 2 && video.CountOf(MediaKind.Video) == 2,
            $"{video.Candidates.Count} 个候选 / {video.DescribeKinds()}");

        var image = importer.Scan(new[] { imageDir }, options);
        Add("导入", "目录递归按扩展名分类（图片）",
            image.Candidates.Count == 2 && image.CountOf(MediaKind.Image) == 2,
            image.DescribeKinds());

        var audio = importer.Scan(new[] { audioDir }, options);
        Add("导入", "目录递归按扩展名分类（音频）",
            audio.Candidates.Count == 1 && audio.CountOf(MediaKind.Audio) == 1,
            audio.DescribeKinds());

        var outputs = importer.Scan(new[] { outputDir }, options);
        var toolOutputs = outputs.Rejected.Count(r => r.Reason == RejectReason.ToolOutput);
        Add("导入", "排除本工具产物与 sidecar",
            outputs.Candidates.Count == 1 && toolOutputs == 3,
            $"候选 {outputs.Candidates.Count}（应为 1 real.jpg）/ 产物拒绝 {toolOutputs}（应为 3）");

        var single = importer.Scan(new[] { Path.Combine(videoDir, "v1.mp4") }, options);
        Add("导入", "单文件入队", single.Candidates.Count == 1, $"{single.Candidates.Count} 个候选");

        var missing = importer.Scan(new[] { Path.Combine(videoDir, "nope.mp4") }, options);
        Add("导入", "不存在路径被拒绝",
            missing.Candidates.Count == 0 && missing.Rejected.Any(r => r.Reason == RejectReason.NotFound),
            $"{missing.Rejected.Count} 个拒绝");

        var unsupported = MakeTempUnsupported(videoDir);
        var unsup = importer.Scan(new[] { unsupported }, options);
        Add("导入", "不支持类型被拒绝",
            unsup.Candidates.Count == 0 && unsup.Rejected.Any(r => r.Reason == RejectReason.Unsupported),
            unsup.Rejected.FirstOrDefault()?.Message ?? "");

        // 属性读取本身会做文件系统访问（文件被删、ACL 变化、网络目录掉线），枚举之后才失败。
        // 一个 entry 读不到属性不能终止整次扫描：记拒绝、跳过、继续扫其他文件。
        var flaky = new ImportService
        {
            AttributeReader = info => info.Name == "v1.mp4"
                ? throw new UnauthorizedAccessException("拒绝访问")
                : info.Attributes
        };
        var partial = flaky.Scan(new[] { videoDir }, options);
        var attrRejected = partial.Rejected
            .Where(r => r.Message.Contains("属性"))
            .ToList();
        Add("导入", "属性读取失败只拒绝该 entry",
            partial.Candidates.Count == 1 && attrRejected.Count == 1
                && attrRejected[0].Path.EndsWith("v1.mp4", StringComparison.OrdinalIgnoreCase),
            $"候选 {partial.Candidates.Count}（应为 1）/ 属性拒绝 {attrRejected.Count}（应为 1）");
    }

    private static void CoreTypeLockChecks(string state, string repoRoot, string logs,
        string videoDir, string imageDir, string audioDir, string mixedDir)
    {
        var stateA = Path.Combine(state, "a");
        var storeA = new QueueStore(stateA);
        using var service = new QueueService(storeA, repoRoot, logs);

        var mixed = service.Add(new[] { mixedDir });
        Add("类型锁 R3", "空队列混合输入先要确认，确认前什么都不落盘（FR-13）",
            mixed.NeedsMixedConfirmation && mixed.AcceptedCount == 0 && service.CurrentBatch is null
            && service.LockedMediaKind == MediaKind.None && mixed.MixedSummary.Contains("视频", StringComparison.Ordinal),
            $"待确认={mixed.NeedsMixedConfirmation} 批次={(service.CurrentBatch is null ? "未创建" : "已创建")} 摘要={mixed.MixedSummary}");

        // FR-13 / R3'：用户确认后（allowMixedKinds）才建混合批次——不用先切 mixed 模式再重拖一遍。
        // 这也钉住"确认前零副作用"：待确认的那次调用没有留下锁、批次或段。
        var confirmState = Path.Combine(state, "a-confirm");
        using var confirmService = new QueueService(new QueueStore(confirmState), repoRoot, logs);
        confirmService.UpdateDefaults(d => OutputSettings.UseExternal(d, Path.Combine(state, "a-confirm-out")));
        var awaiting = confirmService.Add(new[] { mixedDir });
        var confirmed = confirmService.Add(new[] { mixedDir }, allowMixedKinds: true);
        var confirmBatch = confirmService.CurrentBatch;
        Add("类型锁 R3'", "确认后建成混合批次（视频/图片/音频各就各位）",
            awaiting.NeedsMixedConfirmation && confirmBatch is not null
            && confirmed.BatchCreated && confirmed.AcceptedCount == 3
            && confirmBatch.MediaKind == MediaKind.Mixed
            && confirmBatch.Segments.Count(s => s.Kind == MediaKind.Video) == 1
            && confirmBatch.Segments.Count(s => s.Kind == MediaKind.Image) == 1
            && confirmBatch.Segments.Count(s => s.Kind == MediaKind.Audio) == 1,
            $"待确认={awaiting.NeedsMixedConfirmation} 建成={confirmed.BatchCreated} 接受={confirmed.AcceptedCount} " +
            $"锁={confirmService.LockedMediaKind} 段数={confirmBatch?.Segments.Count}");

        var first = service.Add(new[] { videoDir });
        Add("类型锁 R1", "首次成功添加决定类型并加锁",
            first.BatchCreated && service.LockedMediaKind == MediaKind.Video && service.CurrentBatch?.Segments.Count == 2,
            $"锁={service.LockedMediaKind}，段数={service.CurrentBatch?.Segments.Count}");

        var audioTry = service.Add(new[] { audioDir });
        Add("类型锁 R1", "运行/未释放时加入音频被直接拒绝",
            audioTry.AcceptedCount == 0 && audioTry.Import.Rejected.All(r => r.Reason == RejectReason.TypeMismatch)
            && service.CurrentBatch?.Segments.Count == 2 && service.LockedMediaKind == MediaKind.Video,
            $"接受 {audioTry.AcceptedCount}，拒绝 {audioTry.Import.Rejected.Count}，段数 {service.CurrentBatch?.Segments.Count}");

        var imageTry = service.Add(new[] { imageDir });
        Add("类型锁 R1", "加入图片被直接拒绝且不入队",
            imageTry.AcceptedCount == 0 && service.CurrentBatch?.Segments.Count == 2,
            imageTry.Message.Replace("\n", " | "));

        var append = service.Add(new[] { Path.Combine(videoDir, "v1.mp4"), Path.Combine(videoDir, "v2.mkv") });
        Add("去重 G7", "同类型重复路径被拒绝",
            append.AcceptedCount == 0 && append.Import.Rejected.All(r => r.Reason == RejectReason.Duplicate),
            $"接受 {append.AcceptedCount}，重复拒绝 {append.Import.Rejected.Count}");

        Add("持久化", "快照与事件日志落在状态目录",
            File.Exists(storeA.SnapshotPath) && File.Exists(storeA.EventsPath),
            $"snapshot={File.Exists(storeA.SnapshotPath)} events={File.Exists(storeA.EventsPath)}");

        var reloaded = new QueueStore(stateA).Load();
        Add("持久化", "快照可重载且保留批次",
            reloaded.CurrentBatch?.MediaKind == MediaKind.Video && reloaded.CurrentBatch.Segments.Count == 2,
            $"锁={reloaded.LockedMediaKind}，段数={reloaded.CurrentBatch?.Segments.Count}");

        // V3.28.5：设置页改的是默认值，而批次建批时克隆了一份——未开跑的批次必须跟着走，
        // 否则"改成覆盖"之后按 F5 仍然按跳过跑，界面上没任何地方能看出这个差异。
        service.UpdateDefaults(d =>
        {
            d.ConflictPolicy = "overwrite";
            d.OrderPolicy = "as-added";
            d.VideoEncoder = "x265";
            d.VideoAmfQpI = 22;
            d.VideoAmfQpP = 24;
            d.DecoderThreads = 4;
        });
        var live = service.CurrentBatch!.Settings;
        Add("设置同步", "未开跑批次跟随默认值（冲突/顺序/编码器/QP/线程）",
            live.ConflictPolicy == "overwrite" && live.OrderPolicy == "as-added"
            && live.VideoEncoder == "x265" && live.VideoAmfQpI == 22 && live.VideoAmfQpP == 24
            && live.DecoderThreads == 4,
            $"conflict={live.ConflictPolicy} order={live.OrderPolicy} encoder={live.VideoEncoder} " +
            $"qp={live.VideoAmfQpI}/{live.VideoAmfQpP} dec={live.DecoderThreads}");

        // 已经产出结果的批次不许再被默认值改动：那些参数早就进了引擎命令行
        service.CurrentBatch!.Segments[0].State = SegmentState.Completed;
        service.UpdateDefaults(d => d.ConflictPolicy = "skip");
        var frozen = service.CurrentBatch!.Settings.ConflictPolicy;
        service.CurrentBatch!.Segments[0].State = SegmentState.Pending;
        Add("设置同步", "已有完成段后默认值不再改批次（入队即锁定）",
            frozen == "overwrite", $"conflict={frozen}（应为 overwrite）");

        // 单类型锁在批次全部终态后释放（用重试/取消路径验证状态机）
        service.CancelBatch();
        var afterCancel = service.CurrentBatch;
        Add("取消整批", "Pending 段标记取消且锁释放",
            afterCancel is not null && afterCancel.Segments.All(s => s.State == SegmentState.Cancelled)
            && service.LockedMediaKind == MediaKind.None,
            $"锁={service.LockedMediaKind}，状态={afterCancel?.State}");

        var imageAfter = service.Add(new[] { imageDir });
        Add("类型锁 R5", "批次结束后可切换媒体类型",
            imageAfter.BatchCreated && service.LockedMediaKind == MediaKind.Image,
            $"锁={service.LockedMediaKind}");
    }

    /// <summary>
    /// 模式（预设）与输出根（V3.25.5）：模式只写自己那类的参数、F6 循环顺序、
    /// 选模式后混合目录按项拒绝、未设输出根时入队就提示、模式随默认设置持久化。
    /// </summary>
    private static void CoreModeChecks(string state, string repoRoot, string logs, string videoDir, string mixedDir)
    {
        var videoSettings = new BatchSettings();
        var imageSettings = new BatchSettings();
        Modes.Find("video-movie")!.Apply(videoSettings);
        Modes.Find("image")!.Apply(imageSettings);
        Add("模式", "预设只写自己那类的参数",
            videoSettings.Mode == "video-movie" && videoSettings.VideoProfile == "movie"
            && videoSettings.VideoMinGainPercent == 5 && imageSettings.Mode == "image"
            && imageSettings.ImageProfile == "photo" && imageSettings.ImageTargetFormat == "Source"
            && videoSettings.AudioPreset == "archive" && imageSettings.VideoProfile == "live",
            $"video={videoSettings.Mode}/{videoSettings.VideoProfile}/{videoSettings.VideoMinGainPercent}% " +
            $"image={imageSettings.Mode}/{imageSettings.ImageProfile}/{imageSettings.ImageTargetFormat}");

        Add("模式", "循环顺序与大小写容错（video → … → anime → 动漫归档 → image → audio → mixed（回绕））",
            Modes.Next(null).Id == "video" && Modes.Next("video-mmd").Id == "video-anime"
            && Modes.Next("video-anime").Id == "video-anime-archive"
            && Modes.Next("video-anime-archive").Id == "image"
            && Modes.Next("image").Id == "audio" && Modes.Next("audio").Id == "mixed"
            && Modes.Next("mixed").Id == "video" && Modes.Find("VIDEO-MOVIE")?.VideoProfile == "movie",
            $"{Modes.Next(null).Id} → {Modes.Next("video-mmd").Id} → {Modes.Next("video-anime").Id} → {Modes.Next("video-anime-archive").Id} → {Modes.Next("image").Id} → {Modes.Next("audio").Id} → {Modes.Next("mixed").Id}（回绕）");

        // V3.29.117：动漫归档钉 x265（四点取样曲线：1080p 高码率源上 AMF 够不到 x265 下限）。
        var animeArchive = Modes.Find("anime-archive");
        var archiveSettings = new BatchSettings();
        animeArchive?.Apply(archiveSettings);
        Add("模式", "动漫归档钉 x265、沿用 movie profile、不写 AMF QP",
            animeArchive is not null && animeArchive.Encoder == "x265" && animeArchive.VideoProfile == "movie"
            && animeArchive.AmfQpI is null && animeArchive.AmfQpP is null
            && archiveSettings.VideoEncoder == "x265" && archiveSettings.VideoProfile == "movie"
            && archiveSettings.Mode == "video-anime-archive",
            $"mode={archiveSettings.Mode} encoder={archiveSettings.VideoEncoder} profile={archiveSettings.VideoProfile} " +
            $"qp={archiveSettings.VideoAmfQpI?.ToString() ?? "<null>"}/{archiveSettings.VideoAmfQpP?.ToString() ?? "<null>"}");

        Add("模式", "短名/别名解析（movie、电影、photo、archive）",
            Modes.Find("movie")?.Id == "video-movie" && Modes.Find("电影")?.Id == "video-movie"
            && Modes.Find("mmd")?.Id == "video-mmd" && Modes.Find("photo")?.Id == "image"
            && Modes.Find("archive")?.Id == "audio" && Modes.Find("实拍")?.Id == "video",
            $"movie→{Modes.Find("movie")?.Id} 电影→{Modes.Find("电影")?.Id} " +
            $"photo→{Modes.Find("photo")?.Id} archive→{Modes.Find("archive")?.Id}");

        // V3.29.25：modes.json 的"漏写/写错必须整份拒收"。以前 videoMinGainPercent 是非空 int，
        // 漏写静默变 0（= 几乎不跳过、整批重编码）；kind 用 Enum.TryParse 也会把 "999" 收成未定义值。
        var okMode = Modes.ParseForTest(
            """{ "schema": 1, "modes": [ { "id": "video", "kind": "video", "videoProfile": "live", "videoMinGainPercent": 5 } ] }""",
            out var okProblem);
        Add("模式", "合法的最小模式条目能解析（对照组）",
            okMode.Count == 1 && okProblem.Length == 0,
            $"count={okMode.Count} problem={okProblem}");

        var noGain = Modes.ParseForTest(
            """{ "schema": 1, "modes": [ { "id": "video", "kind": "video", "videoProfile": "live" } ] }""",
            out var noGainProblem);
        var noAudioGain = Modes.ParseForTest(
            """{ "schema": 1, "modes": [ { "id": "audio", "kind": "audio", "audioPreset": "archive" } ] }""",
            out var noAudioGainProblem);
        Add("模式", "漏写 videoMinGainPercent / audioMinGainPercent 的条目被拒收（不再静默当 0%）",
            noGain.Count == 0 && noGainProblem.Contains("videoMinGainPercent")
            && noAudioGain.Count == 0 && noAudioGainProblem.Contains("audioMinGainPercent"),
            $"video: count={noGain.Count} {noGainProblem} | audio: count={noAudioGain.Count} {noAudioGainProblem}");

        var badKindNumber = Modes.ParseForTest(
            """{ "schema": 1, "modes": [ { "id": "x", "kind": "999", "videoMinGainPercent": 5 } ] }""",
            out var badKindNumberProblem);
        var badKindNone = Modes.ParseForTest(
            """{ "schema": 1, "modes": [ { "id": "x", "kind": "None", "videoMinGainPercent": 5 } ] }""",
            out var badKindNoneProblem);
        Add("模式", "kind 为数字字符串或 None 时拒收（TryParse 会把它们收成未定义值）",
            badKindNumber.Count == 0 && badKindNumberProblem.Contains("kind")
            && badKindNone.Count == 0 && badKindNoneProblem.Contains("kind"),
            $"999: {badKindNumberProblem} | None: {badKindNoneProblem}");

        // V3.29.26：坏条目只丢自己，好条目照常生效（以前一条坏就整份退回内置默认）。
        var partial = Modes.ParseForTest(
            """{ "schema": 1, "modes": [ { "id": "video", "kind": "video", "videoProfile": "live", "videoMinGainPercent": 5 }, { "id": "broken", "kind": "video", "videoProfile": "live" } ] }""",
            out var partialProblem);
        Add("模式", "坏条目逐条拒收、好条目保留（并说明跳过了谁）",
            partial.Count == 1 && partial[0].Id == "video"
            && partialProblem.Contains("broken") && partialProblem.Contains("videoMinGainPercent"),
            $"count={partial.Count} ids={string.Join(",", partial.Select(m => m.Id))} {partialProblem}");

        // V3.29.38：一条都收不下 = 整份失败。判据是"解析结果为空 + 原因里逐条点名"，
        // Modes.Load 据此写 LoadError 并回退 BuiltIn；只报一句"modes 为空"会让人以为文件是空的。
        var allBad = Modes.ParseForTest(
            """{ "schema": 1, "modes": [ { "id": "broken-a", "kind": "video", "videoProfile": "live" }, { "id": "broken-b", "kind": "999", "videoMinGainPercent": 5 } ] }""",
            out var allBadProblem);
        Add("模式", "一条都收不下时逐条点名（整份回退内置默认的判据）",
            allBad.Count == 0 && allBadProblem.Contains("broken-a") && allBadProblem.Contains("broken-b")
            && allBadProblem.Contains("videoMinGainPercent") && allBadProblem.Contains("kind"),
            $"count={allBad.Count} {allBadProblem}");

        var stateMode = Path.Combine(state, "mode");
        var storeMode = new QueueStore(stateMode);
        using var modeService = new QueueService(storeMode, repoRoot, logs);
        modeService.UpdateDefaults(d =>
        {
            d.OutputRoot = Path.Combine(state, "mode-out");
            Modes.Find("video")!.Apply(d);
        });
        var modeAdd = modeService.Add(new[] { mixedDir });
        var modeRejects = modeAdd.Import.Rejected.Count(r => r.Reason == RejectReason.ModeMismatch);
        Add("模式", "选视频模式时混合目录按项拒绝（不整批打回）",
            modeAdd.AcceptedCount == 1 && modeService.CurrentBatch?.MediaKind == MediaKind.Video && modeRejects == 2,
            $"接受 {modeAdd.AcceptedCount}，模式拒绝 {modeRejects}，批次={modeService.CurrentBatch?.MediaKind}");

        // ---- 换模式 = 换了一类产物：输出方式必须重新选（V3.25.16） ----
        var switched = new BatchSettings();
        Modes.Find("video")!.Apply(switched);
        OutputSettings.UseExternal(switched, Path.Combine(state, "video-out"));
        Modes.Find("image")!.ApplyForModeSwitch(switched);
        Add("模式", "首次使用某类型时输出方式为「未选」（不沿用上一类的根）",
            OutputSettings.IsUnset(switched) && switched.OutputRoot.Length == 0
            && OutputSettings.NeedsDecision(switched)
            && switched.Mode == "image" && switched.ImageProfile == "photo",
            $"mode={switched.Mode} output='{switched.OutputMode}' root='{switched.OutputRoot}' " +
            $"needs={OutputSettings.NeedsDecision(switched)}");

        var sourceSwitched = new BatchSettings();
        OutputSettings.UseSource(sourceSwitched);
        Modes.Find("audio")!.ApplyForModeSwitch(sourceSwitched);
        Add("模式", "首次使用某类型时也不沿用「源文件旁」",
            OutputSettings.IsUnset(sourceSwitched) && !OutputSettings.IsSource(sourceSwitched)
            && Program.OutputModeText(sourceSwitched).Contains("未选择", StringComparison.Ordinal),
            $"output='{sourceSwitched.OutputMode}' 文案={Program.OutputModeText(sourceSwitched)}");

        // ---- V3.28.6：输出位置按类型记忆（FR-12），混合各类型不一致时问一次 ----
        var remembered = new BatchSettings();
        Modes.Find("video")!.Apply(remembered);
        OutputSettings.UseExternal(remembered, "V:\\video-out");
        Modes.Find("image")!.ApplyForModeSwitch(remembered);
        var imageAsked = OutputSettings.NeedsDecision(remembered);
        OutputSettings.UseExternal(remembered, "V:\\image-out");
        Modes.Find("video")!.ApplyForModeSwitch(remembered);
        var backToVideo = remembered.OutputRoot;
        Modes.Find("image")!.ApplyForModeSwitch(remembered);
        var backToImage = remembered.OutputRoot;
        Add("输出记忆", "视频/图片各记一份根：首次问、回到旧类型不问",
            imageAsked && backToVideo == "V:\\video-out" && backToImage == "V:\\image-out",
            $"图片首次需询问={imageAsked} 回到视频={backToVideo} 回到图片={backToImage}");

        var mixedMemory = new BatchSettings();
        Modes.Find("video")!.Apply(mixedMemory);
        OutputSettings.UseExternal(mixedMemory, "V:\\video-out");
        Modes.Find("image")!.ApplyForModeSwitch(mixedMemory);
        OutputSettings.UseExternal(mixedMemory, "V:\\image-out");
        Modes.Find("mixed")!.ApplyForModeSwitch(mixedMemory);
        var mixedAsked = OutputSettings.NeedsDecision(mixedMemory);
        OutputSettings.UseExternal(mixedMemory, "V:\\mixed-out");
        Modes.Find("video")!.ApplyForModeSwitch(mixedMemory);
        var afterMixed = mixedMemory.OutputRoot;
        Add("输出记忆", "混合各类型根不一致时问一次；选完后三类共用一个根",
            mixedAsked && afterMixed == "V:\\mixed-out",
            $"混合需询问={mixedAsked} 之后回到视频={afterMixed}");

        // 混合模式只在三类都记过、且记得完全一致时才自动回填。
        // 少一格不能算"一致"：只有 Video 记过时，去掉空值后 Distinct 只剩一个根，
        // 旧逻辑会把它当成三类共识悄悄沿用，用户根本没为图片/音频选过输出位置。
        var onlyVideo = new BatchSettings();
        Modes.Find("video")!.Apply(onlyVideo);
        OutputSettings.UseExternal(onlyVideo, "V:\\video-out");
        Modes.Find("mixed")!.ApplyForModeSwitch(onlyVideo);
        var onlyVideoAsked = OutputSettings.NeedsDecision(onlyVideo);
        var onlyVideoRoot = onlyVideo.OutputRoot;

        var sameThree = new BatchSettings();
        Modes.Find("video")!.Apply(sameThree);
        OutputSettings.UseExternal(sameThree, "V:\\all-out");
        Modes.Find("image")!.ApplyForModeSwitch(sameThree);
        OutputSettings.UseExternal(sameThree, "V:\\all-out");
        Modes.Find("audio")!.ApplyForModeSwitch(sameThree);
        OutputSettings.UseExternal(sameThree, "V:\\all-out");
        Modes.Find("mixed")!.ApplyForModeSwitch(sameThree);
        var sameThreeAuto = !OutputSettings.NeedsDecision(sameThree) && sameThree.OutputRoot == "V:\\all-out";

        var conflictThree = new BatchSettings();
        Modes.Find("video")!.Apply(conflictThree);
        OutputSettings.UseExternal(conflictThree, "V:\\video-out");
        Modes.Find("image")!.ApplyForModeSwitch(conflictThree);
        OutputSettings.UseExternal(conflictThree, "V:\\image-out");
        Modes.Find("audio")!.ApplyForModeSwitch(conflictThree);
        OutputSettings.UseExternal(conflictThree, "V:\\video-out");
        Modes.Find("mixed")!.ApplyForModeSwitch(conflictThree);
        var conflictAsked = OutputSettings.NeedsDecision(conflictThree)
            && conflictThree.OutputRoot.Length == 0;

        Add("输出记忆", "混合模式：只有 Video 记过时仍要问（缺格不等于一致）",
            onlyVideoAsked && onlyVideoRoot.Length == 0,
            $"需询问={onlyVideoAsked} 根='{onlyVideoRoot}'");

        Add("输出记忆", "混合模式：三类记忆一致时自动回填",
            sameThreeAuto,
            $"mode={sameThree.Mode} 根='{sameThree.OutputRoot}' needs={OutputSettings.NeedsDecision(sameThree)}");

        Add("输出记忆", "混合模式：三类记忆不一致时清空并问一次",
            conflictAsked,
            $"需询问={conflictAsked} 根='{conflictThree.OutputRoot}'");

        // 已入队的批次设置是锁定的：切模式只改"下一批"，不能把在排队的文件挪走
        var stateSwitch = Path.Combine(state, "switch");
        using var switchService = new QueueService(new QueueStore(stateSwitch), repoRoot, logs);
        var keepOut = Path.Combine(state, "switch-keep");
        switchService.UpdateDefaults(d => OutputSettings.UseExternal(d, keepOut));
        switchService.Add(new[] { videoDir });
        var rootBeforeSwitch = switchService.CurrentBatch?.Settings.OutputRoot;
        switchService.UpdateDefaults(d => Modes.Find("image")!.ApplyForModeSwitch(d));
        var rootAfterSwitch = switchService.CurrentBatch?.Settings.OutputRoot;
        Add("模式", "换模式不影响已入队批次的输出根（只影响下一批）",
            rootBeforeSwitch == keepOut && rootAfterSwitch == keepOut
            && OutputSettings.IsUnset(switchService.Defaults)
            && switchService.CurrentBatch?.Settings.OutputMode == "external",
            $"批次根 {rootBeforeSwitch} → {rootAfterSwitch} / 默认 output='{switchService.Defaults.OutputMode}'");

        // 未选输出方式时不该悄悄入队：以前是加进去，按 F5 才派发失败
        var stateUnset = Path.Combine(state, "unset");
        using var unsetService = new QueueService(new QueueStore(stateUnset), repoRoot, logs);
        unsetService.UpdateDefaults(d => OutputSettings.Clear(d));
        var refused = unsetService.Add(new[] { videoDir });
        Add("入队", "输出方式未选时拒绝入队并说明怎么设",
            refused.AcceptedCount == 0 && unsetService.CurrentBatch is null
            && refused.Message.Contains("还没选输出方式", StringComparison.Ordinal),
            refused.Message.Replace("\n", " | "));

        var stateRoot = Path.Combine(state, "root");
        var storeRoot = new QueueStore(stateRoot);
        using var rootService = new QueueService(storeRoot, repoRoot, logs);
        var warned = rootService.Add(new[] { videoDir });
        var warnedText = warned.Message.Contains("还没有设置输出目录", StringComparison.Ordinal);
        var batchStillThere = rootService.CurrentBatch?.Segments.Count == 2;

        rootService.UpdateDefaults(d => d.OutputRoot = Path.Combine(state, "root-out"));
        rootService.CancelBatch();
        var quiet = rootService.Add(new[] { videoDir });
        Add("入队", "未设输出根时入队就提示（批次仍建立），设好后不再提示",
            warned.AcceptedCount == 2 && warnedText && batchStillThere
            && quiet.AcceptedCount == 2 && !quiet.Message.Contains("还没有设置输出目录", StringComparison.Ordinal),
            $"提示={warnedText} 段数={rootService.CurrentBatch?.Segments.Count} 设好后接受 {quiet.AcceptedCount}");

        rootService.UpdateDefaults(d => Modes.Find("audio")!.Apply(d));
        var reloaded = new QueueStore(stateRoot).Load();
        Add("持久化", "模式随默认设置重载保留",
            reloaded.Defaults.Mode == "audio" && reloaded.Defaults.AudioPreset == "archive",
            $"mode={reloaded.Defaults.Mode} preset={reloaded.Defaults.AudioPreset}");

        // ---- 三步化命令行：第一个词是模式 = add；--out / --here 决定输出方式 ----
        var cliOut = Path.Combine(state, "cli-out");
        var cli = Program.Parse(new[] { "movie", videoDir, "--out", cliOut });
        var cliHere = Program.Parse(new[] { "video", videoDir, "--here" });
        var cliAdd = Program.Parse(new[] { "add", videoDir, "--mode", "mmd" });
        var cliConflict = Program.Parse(new[] { "movie", videoDir, "--out", cliOut, "--here" });
        var cliStatus = Program.Parse(new[] { "status" });
        Add("CLI", "第一个词是模式即 add，--out / --here 决定输出方式",
            cli.Command == "add" && cli.Mode == "video-movie" && cli.Output is not null
            && cli.Paths.Count == 1
            && cliHere.Command == "add" && cliHere.Mode == "video" && cliHere.OutputMode == "source"
            && cliAdd.Command == "add" && cliAdd.Mode == "video-mmd"
            && cliConflict.Error is not null && cliStatus.Command == "status",
            $"movie→{cli.Mode}/{cli.Paths.Count} 路径 --here→{cliHere.OutputMode} " +
            $"冲突被拒={cliConflict.Error is not null} status={cliStatus.Command}");

        // FR-11 / FR-14：第一个词是已存在的路径 → 进 TUI 并把路径带上（以前是"未知命令"）；
        // -y 只是把"卡上那一次 Enter"省掉，解析层只记录意图，开跑判定仍在 TUI 里（有阻塞照样弹卡）。
        var cliPath = Program.Parse(new[] { videoDir, "-y" });
        var cliPathNoYes = Program.Parse(new[] { videoDir });
        var cliPathPlusOut = Program.Parse(new[] { videoDir, "--out", cliOut });
        Add("CLI", "第一个词是已存在路径即入队（FR-11），-y 记为自动确认（FR-14）",
            cliPath.Command == "tui" && cliPath.InitialPaths.Count == 1
            && string.Equals(cliPath.InitialPaths[0], videoDir, StringComparison.OrdinalIgnoreCase) && cliPath.Yes
            && cliPathNoYes.Command == "tui" && cliPathNoYes.InitialPaths.Count == 1 && !cliPathNoYes.Yes
            && cliPathPlusOut.InitialPaths.Count == 1 && cliPathPlusOut.Output is not null && !cliPathPlusOut.Yes,
            $"带 -y → {cliPath.Command}/{cliPath.InitialPaths.Count} yes={cliPath.Yes}；" +
            $"不带 → {cliPathNoYes.Command} yes={cliPathNoYes.Yes}；带 --out → {cliPathPlusOut.InitialPaths.Count} 路径");

        var stateOut = Path.Combine(state, "outmode");
        var storeOut = new QueueStore(stateOut);
        using var outService = new QueueService(storeOut, repoRoot, logs);
        Program.ApplyOverrides(outService, "movie", null, null, "source");
        var asSource = outService.Defaults.OutputMode;
        Program.ApplyOverrides(outService, null, Path.Combine(state, "outmode-out"), null, null);
        Add("输出方式", "--here 落 source，--out 落 external 且写输出根（模式不被冲掉）",
            asSource == "source"
            && outService.Defaults.OutputMode == "external"
            && outService.Defaults.OutputRoot.EndsWith("outmode-out", StringComparison.OrdinalIgnoreCase)
            && outService.Defaults.Mode == "video-movie"
            && Program.OutputModeText(outService.Defaults).StartsWith("指定目录", StringComparison.Ordinal),
            $"先 source={asSource} → 再 {outService.Defaults.OutputMode}/{outService.Defaults.OutputRoot} " +
            $"mode={outService.Defaults.Mode}");

        // 命令行单独换模式 = TUI 的 F6：输出方式必须重新确认（V3.25.16）
        var stateCliSwitch = Path.Combine(state, "cli-switch");
        using var cliSwitch = new QueueService(new QueueStore(stateCliSwitch), repoRoot, logs);
        Program.ApplyOverrides(cliSwitch, "video", null, null, "source");
        Program.ApplyOverrides(cliSwitch, "image", null, null, null);
        var clearedByMode = OutputSettings.IsUnset(cliSwitch.Defaults) && cliSwitch.Defaults.Mode == "image";
        Program.ApplyOverrides(cliSwitch, "audio", Path.Combine(state, "cli-switch-out"), null, null);
        Add("输出方式", "命令行单独换模式也清空输出；同一条命令带 --out 时按给的落",
            clearedByMode
            && OutputSettings.IsExternal(cliSwitch.Defaults)
            && cliSwitch.Defaults.OutputRoot.EndsWith("cli-switch-out", StringComparison.OrdinalIgnoreCase)
            && cliSwitch.Defaults.Mode == "audio",
            $"换模式后 cleared={clearedByMode} → 带 --out 后 {cliSwitch.Defaults.OutputMode}/{cliSwitch.Defaults.OutputRoot}");

        // V3.28.7（P2-2）：--out / --here 必须走 UseExternal / UseSource，从而写进"按类型记忆"。
        // 直接赋 OutputMode/OutputRoot 的话，命令行定下的根在 TUI 里换个类型再换回来就丢了——
        // 下面的序列正是那次往返：命令行给视频根 → 切图片（未记过，应清空）→ 切回视频（应回填）。
        var memoRoot = Path.Combine(state, "cli-memo-out");
        Program.ApplyOverrides(cliSwitch, "video-mmd", memoRoot, null, null);
        var memoWritten = cliSwitch.Defaults.OutputRoots is { } roots
                          && roots.TryGetValue("video", out var memoSpec)
                          && memoSpec.EndsWith("cli-memo-out", StringComparison.OrdinalIgnoreCase);
        Program.ApplyOverrides(cliSwitch, "image", null, null, null);
        var imageCleared = OutputSettings.IsUnset(cliSwitch.Defaults);
        Program.ApplyOverrides(cliSwitch, "video", null, null, null);
        Add("输出方式", "命令行 --out 写进按类型记忆（切走再切回仍在，P2-2）",
            memoWritten && imageCleared
            && OutputSettings.IsExternal(cliSwitch.Defaults)
            && string.Equals(cliSwitch.Defaults.OutputRoot, Path.GetFullPath(memoRoot), StringComparison.OrdinalIgnoreCase),
            $"记忆写入={memoWritten} 切图片后={imageCleared} 切回视频={cliSwitch.Defaults.OutputMode}/{cliSwitch.Defaults.OutputRoot}");

        // V3.29.19：未知选项必须报错。以前任何带 - 的词都落进 Flags，`--overwite` 拼错等于静默关闭覆盖。
        var typoCli = Program.Parse(new[] { "add", videoDir, "--overwite" });
        var dashPathCli = Program.Parse(new[] { "add", "--", "-dash-dir" });
        var knownFlagCli = Program.Parse(new[] { "add", videoDir, "--force-unstable" });
        Add("CLI", "未知选项直接报错，-- 之后的词一律当路径，已知开关不受影响",
            typoCli.Error is not null && typoCli.Error.Contains("未知选项", StringComparison.Ordinal)
            && dashPathCli.Error is null && dashPathCli.Paths.Count == 1
            && dashPathCli.Paths[0] == "-dash-dir"
            && knownFlagCli.Error is null && knownFlagCli.Flags.Contains("--force-unstable"),
            $"拼错→{(typoCli.Error is null ? "被吞" : "报错")}；-- 后→{dashPathCli.Paths.Count} 路径；" +
            $"已知开关→{knownFlagCli.Flags.Count} 个");

        // V3.29.19：真实管道上一来一回。请求必须把每一项覆盖都带过去——以前 chunk/order/audio-fallback
        // 在这里蒸发，而客户端只凭"连上了"就返回 0。
        var ipcState = Path.Combine(state, "ipc");
        Directory.CreateDirectory(ipcState);
        var pipeName = Program.PipeNameFor(ipcState);
        string? seenRequest = null;
        var stub = new System.IO.Pipes.NamedPipeServerStream(pipeName, System.IO.Pipes.PipeDirection.InOut, 1,
            System.IO.Pipes.PipeTransmissionMode.Byte, System.IO.Pipes.PipeOptions.Asynchronous);
        var stubTask = Task.Run(() =>
        {
            stub.WaitForConnection();
            using var reader = new StreamReader(stub, Encoding.UTF8);
            using var writer = new StreamWriter(stub, new UTF8Encoding(false)) { AutoFlush = true };
            seenRequest = reader.ReadLine();
            var reply = new Program.QueueAddResponse(true, null, 3, 1, true, false, false, "已入队 3 个",
                new[] { @"D:\x.mp4：已在队列中（Pending/Running）" });
            writer.WriteLine(JsonSerializer.Serialize(reply, Program.PipeJson));
        });
        PipeProtocol.Reply? remote;
        try
        {
            var sent = new Program.QueueAddRequest(new[] { videoDir }, "video", null, "source", 7, true,
                "as-added", "reencode", true, true, Path.Combine(state, "ipc-manifest"));
            remote = Program.TrySendToRunningInstance(ipcState, sent);
            stubTask.Wait(5000);
        }
        finally
        {
            stub.Dispose();
        }
        var echoed = string.IsNullOrWhiteSpace(seenRequest)
            ? null
            : JsonSerializer.Deserialize<PipeProtocol.Envelope>(seenRequest, Program.PipeJson)?.Request;
        Add("CLI 管道", "v1 信封透传全部分块/顺序/音频兜底/清单目录字段，回执解析成结构化结果",
            echoed is not null && echoed.ChunkSize == 7 && echoed.Order == "as-added"
            && echoed.AudioFallback == "reencode" && echoed.Overwrite && echoed.ReplaceUntracked
            && echoed.OutputMode == "source" && echoed.ForceUnstable
            && echoed.ManifestDir is not null
            && remote is { Ok: true, Accepted: 3, Rejected: 1, Code: "partial" }
            && PipeProtocol.ExitCodeFor(remote) == 0,
            $"回显 chunk={echoed?.ChunkSize} order={echoed?.Order} audio={echoed?.AudioFallback} " +
            $"manifest={(echoed?.ManifestDir is null ? "无" : "有")}；回执 accepted={remote?.Accepted} rejected={remote?.Rejected} code={remote?.Code}");

        // 退出码口径：只有"请求被拒"才是 2；全都拒绝是 1；入队成功是 0。
        var exitOk = Program.ExitCodeFor(new Program.QueueAddResponse(true, null, 2, 0, true, false, false, "", Array.Empty<string>()));
        var exitRejected = Program.ExitCodeFor(new Program.QueueAddResponse(true, null, 0, 2, false, false, false, "", Array.Empty<string>()));
        var exitFailed = Program.ExitCodeFor(Program.QueueAddResponse.Fail("参数被拒"));
        Add("CLI 管道", "退出码：入队 0 / 全拒绝 1 / 请求失败 2",
            exitOk == 0 && exitRejected == 1 && exitFailed == 2,
            $"入队={exitOk} 全拒绝={exitRejected} 请求失败={exitFailed}");

        // 另一端接了连接却不回（TUI 正在导入/界面线程被占）：必须当"没有可用实例"，
        // 1.5 秒放弃、交回本机抢实例锁；既不能干等，也不能把这次当成已入队。
        var busyState = Path.Combine(state, "ipc-busy");
        Directory.CreateDirectory(busyState);
        var busyPipe = new System.IO.Pipes.NamedPipeServerStream(Program.PipeNameFor(busyState),
            System.IO.Pipes.PipeDirection.InOut, 1, System.IO.Pipes.PipeTransmissionMode.Byte,
            System.IO.Pipes.PipeOptions.Asynchronous);
        var busyTask = Task.Run(() =>
        {
            busyPipe.WaitForConnection();
            Thread.Sleep(3000);
        });
        _ = busyTask;
        var busyWatch = System.Diagnostics.Stopwatch.StartNew();
        PipeProtocol.Reply? busyResult;
        try
        {
            busyResult = Program.TrySendToRunningInstance(busyState,
                new Program.QueueAddRequest(new[] { videoDir }, null, null, null, null, false, null, null, false, false));
            busyWatch.Stop();
        }
        finally
        {
            try { busyPipe.Dispose(); } catch { }
        }
        Add("CLI 管道", "另一端忙（接了连接不回）→ 连接+读都有超时，超时后交回本机抢锁",
            busyResult is null && busyWatch.ElapsedMilliseconds < 6000,
            $"结果={(busyResult is null ? "无实例" : "回执")} 耗时={busyWatch.ElapsedMilliseconds}ms");

        // V3.29.45：补客户端侧的对立面——服务端"连上但不发"必须自己超时断开。
        // 以前 SelfTest 只测客户端（对端忙时放弃），服务端的 PipeReadTimeout 没有任何用例；
        // 而半开连接会把唯一一个管道实例占住，之后所有入队都表现为"没有可用实例"，
        // 用户看到的只是"队列没反应"。这里直接喂一个只连不写的连接，验证 200ms 内抛 TimeoutException。
        var halfOpenName = "fbe-selftest-halfopen-" + Guid.NewGuid().ToString("N");
        using (var halfServer = new System.IO.Pipes.NamedPipeServerStream(halfOpenName,
            System.IO.Pipes.PipeDirection.InOut, 1, System.IO.Pipes.PipeTransmissionMode.Byte,
            System.IO.Pipes.PipeOptions.Asynchronous))
        using (var halfClient = new System.IO.Pipes.NamedPipeClientStream(".", halfOpenName,
            System.IO.Pipes.PipeDirection.InOut, System.IO.Pipes.PipeOptions.Asynchronous))
        {
            var accept = halfServer.WaitForConnectionAsync();
            halfClient.Connect(2000);
            accept.GetAwaiter().GetResult();
            using var halfReader = new StreamReader(halfServer, Encoding.UTF8);
            var halfTimedOut = false;
            var halfWatch = System.Diagnostics.Stopwatch.StartNew();
            try
            {
                _ = QueueTui.ReadBoundedLineAsync(halfReader, 256, TimeSpan.FromMilliseconds(200), CancellationToken.None)
                    .GetAwaiter().GetResult();
            }
            catch (TimeoutException) { halfTimedOut = true; }
            halfWatch.Stop();
            Add("CLI 管道", "服务端：连上不发请求 → 200ms 读超时断开，不占住管道实例",
                halfTimedOut && halfWatch.ElapsedMilliseconds < 5000,
                $"超时={halfTimedOut} 耗时={halfWatch.ElapsedMilliseconds}ms");
        }

        // 另一半：单行长度上限。粘贴一个超长路径列表不该把内存读爆，超限按坏请求断开。
        var overLongName = "fbe-selftest-overlong-" + Guid.NewGuid().ToString("N");
        using (var longServer = new System.IO.Pipes.NamedPipeServerStream(overLongName,
            System.IO.Pipes.PipeDirection.InOut, 1, System.IO.Pipes.PipeTransmissionMode.Byte,
            System.IO.Pipes.PipeOptions.Asynchronous))
        using (var longClient = new System.IO.Pipes.NamedPipeClientStream(".", overLongName,
            System.IO.Pipes.PipeDirection.InOut, System.IO.Pipes.PipeOptions.Asynchronous))
        {
            var accept = longServer.WaitForConnectionAsync();
            longClient.Connect(2000);
            accept.GetAwaiter().GetResult();
            var writeTask = Task.Run(() =>
            {
                using var w = new StreamWriter(longClient, new UTF8Encoding(false)) { AutoFlush = true };
                w.Write(new string('x', 200));
            });
            using var longReader = new StreamReader(longServer, Encoding.UTF8);
            var overLongRejected = false;
            try
            {
                _ = QueueTui.ReadBoundedLineAsync(longReader, 32, TimeSpan.FromSeconds(5), CancellationToken.None)
                    .GetAwaiter().GetResult();
            }
            catch (InvalidDataException) { overLongRejected = true; }
            try { writeTask.Wait(2000); } catch { /* 对端已断开，写入失败属预期 */ }
            Add("CLI 管道", "服务端：单行超过上限 → 按坏请求断开（InvalidDataException）",
                overLongRejected, $"拒绝={overLongRejected}");
        }

        // 服务端：参数应用在入队之前，且失败即拒绝（不是记条日志继续用旧设置）。
        var ipcAudioDir = Path.Combine(state, "ipc-audio");
        Directory.CreateDirectory(ipcAudioDir);
        WriteDummy(ipcAudioDir, "a1.wav");
        var handlerState = Path.Combine(state, "ipc-handler");
        using var handlerService = new QueueService(new QueueStore(handlerState), repoRoot, logs);
        var goodJson = JsonSerializer.Serialize(new Program.QueueAddRequest(new[] { ipcAudioDir }, "audio", null,
            "source", 4, false, "as-added", "reencode", false, false), Program.PipeJson);
        var handled = QueueTui.HandleAddRequest(handlerService, goodJson, CancellationToken.None);
        var handledDefaults = handlerService.Defaults;
        Add("CLI 管道", "服务端先应用 chunk-size/order/audio-fallback 再入队",
            handled.Success && handled.AcceptedCount == 1
            && handledDefaults.ChunkSize == 4 && handledDefaults.OrderPolicy == "as-added"
            && handledDefaults.AudioFallback == "reencode" && handledDefaults.Mode == "audio"
            && string.Equals(handledDefaults.OutputMode, "source", StringComparison.OrdinalIgnoreCase),
            $"success={handled.Success} accepted={handled.AcceptedCount} chunk={handledDefaults.ChunkSize} " +
            $"order={handledDefaults.OrderPolicy} audio={handledDefaults.AudioFallback}");

        var badModeJson = JsonSerializer.Serialize(new Program.QueueAddRequest(new[] { ipcAudioDir }, "no-such-mode",
            null, "source", null, false, null, null, false, false), Program.PipeJson);
        var badChunkJson = JsonSerializer.Serialize(new Program.QueueAddRequest(new[] { ipcAudioDir }, "audio",
            null, "source", 0, false, null, null, false, false), Program.PipeJson);
        var badMode = QueueTui.HandleAddRequest(handlerService, badModeJson, CancellationToken.None);
        var badChunk = QueueTui.HandleAddRequest(handlerService, badChunkJson, CancellationToken.None);
        var freshState = Path.Combine(state, "ipc-no-output");
        using var freshService = new QueueService(new QueueStore(freshState), repoRoot, logs);
        var noOutputJson = JsonSerializer.Serialize(new Program.QueueAddRequest(new[] { ipcAudioDir }, null, null,
            null, null, false, null, null, false, false), Program.PipeJson);
        var noOutput = QueueTui.HandleAddRequest(freshService, noOutputJson, CancellationToken.None);
        Add("CLI 管道", "参数非法/输出方式未定 → 回执 Success=false 且不入队",
            !badMode.Success && badMode.Error is not null && badMode.Error.Contains("未知模式", StringComparison.Ordinal)
            && !badChunk.Success && badChunk.Error is not null && badChunk.Error.Contains("chunk-size", StringComparison.Ordinal)
            && !noOutput.Success && noOutput.Error is not null && noOutput.Error.Contains("输出方式", StringComparison.Ordinal)
            && freshService.CurrentBatch is null,
            $"坏模式={badMode.Success}/{badMode.Error?.Length} 坏分块={badChunk.Success}/{badChunk.Error?.Length} " +
            $"未定输出={noOutput.Success} 新队列批次={(freshService.CurrentBatch is null ? "无" : "有")}");
    }

    /// <summary>
    /// 混合模式（V3.26.0）：一批同时装视频/图片/音频。重点是三件事——
    /// 预设三类参数都写全、段自带类型且锁记「混合」、派发分组与选引擎绝不跨类型。
    /// </summary>
    private static void CoreMixedBatchChecks(string state, string repoRoot, string logs, string videoDir, string mixedDir)
    {
        var preset = Modes.Find("mixed")!;
        var settings = new BatchSettings();
        preset.Apply(settings);
        Add("混合模式", "预设一次写全三类参数（视频/图片/音频）",
            preset.Kind == MediaKind.Mixed && settings.Mode == "mixed"
            && settings.VideoProfile == "live" && settings.VideoMinGainPercent == 5
            && settings.ImageProfile == "photo" && settings.ImageTargetFormat == "Source"
            && settings.AudioPreset == "archive" && settings.AudioMinGainPercent == 2,
            $"mode={settings.Mode} v={settings.VideoProfile} i={settings.ImageProfile} a={settings.AudioPreset}");

        // mixed 目录：m1.mp4 + m2.jpg + m3.wav
        var mixedState = Path.Combine(state, "mixed-batch");
        var mixedStore = new QueueStore(mixedState);
        using var service = new QueueService(mixedStore, repoRoot, logs);
        service.UpdateDefaults(d =>
        {
            preset.Apply(d);
            OutputSettings.UseExternal(d, Path.Combine(state, "mixed-out"));
        });

        var created = service.Add(new[] { mixedDir });
        var batch = service.CurrentBatch;
        Add("混合模式", "一个批次同时装下视频/图片/音频，锁记为「混合」",
            created.BatchCreated && created.AcceptedCount == 3 && batch is not null
            && batch.MediaKind == MediaKind.Mixed && service.LockedMediaKind == MediaKind.Mixed
            && batch.Segments.Count == 3
            && batch.KindsUsed().SequenceEqual(new[] { MediaKind.Video, MediaKind.Image, MediaKind.Audio })
            && batch.Segments.All(s => s.Kind != MediaKind.None),
            $"接受 {created.AcceptedCount} / 段 {batch?.Segments.Count} / 锁 {service.LockedMediaKind} / " +
            $"类型 {string.Join(",", batch?.KindsUsed() ?? new List<MediaKind>())}");

        Add("混合模式", "批次行读作「混合（视频 1 / 图片 1 / 音频 1）」",
            batch is not null && batch.KindSummary().Contains("混合", StringComparison.Ordinal)
            && batch.KindSummary().Contains("视频 1", StringComparison.Ordinal)
            && batch.KindSummary().Contains("音频 1", StringComparison.Ordinal),
            batch?.KindSummary() ?? "");

        // 追加：混合批次里什么类型都收，锁不因追加而改变
        var appended = service.Add(new[] { Path.Combine(videoDir, "v1.mp4") });
        Add("混合模式", "混合批次里追加任意类型都收（不再按单类型拒绝）",
            appended.AcceptedCount == 1 && service.CurrentBatch?.Segments.Count == 4
            && service.LockedMediaKind == MediaKind.Mixed,
            $"接受 {appended.AcceptedCount} / 段 {service.CurrentBatch?.Segments.Count} / 锁 {service.LockedMediaKind}");

        // 派发分组：-ChunkSize 再大也不能把不同类型塞进同一个引擎调用
        var mixedBatch = service.CurrentBatch!;
        var pending = mixedBatch.Segments.Where(s => s.State == SegmentState.Pending).ToList();
        var group = QueueService.PickGroup(mixedBatch, pending, 4);
        Add("混合模式", "派发分组只取同类型段（ChunkSize=4 也不会跨类型合并）",
            group.Count == 2 && group.All(s => mixedBatch.KindOf(s) == MediaKind.Video),
            $"{group.Count} 段，类型 {string.Join(",", group.Select(s => mixedBatch.KindOf(s)))}");

        var imageSegment = mixedBatch.Segments.First(s => mixedBatch.KindOf(s) == MediaKind.Image);
        var imageGroup = QueueService.PickGroup(mixedBatch, new[] { imageSegment }, 4);
        Add("混合模式", "图片段单张成组，同卷多张在派发时合并（跨类型不合并）",
            imageGroup.Count == 1 && ReferenceEquals(imageGroup[0], imageSegment),
            $"{imageGroup.Count} 段");

        // 同一个混合批次里，两个段各自选到自己的引擎脚本
        var runner = new EngineRunner(mixedStore, repoRoot, logs);
        var imageArgs = runner.BuildArguments(mixedBatch,
            new RunGroup { Segments = new[] { imageSegment } }, "mixed-img", "p.json", "r.json", "c.flag");
        var audioSegment = mixedBatch.Segments.First(s => mixedBatch.KindOf(s) == MediaKind.Audio);
        var audioArgs = runner.BuildArguments(mixedBatch,
            new RunGroup { Segments = new[] { audioSegment } }, "mixed-audio", "p.json", "r.json", "c.flag");
        Add("混合模式", "同一批里图片段走 Compress-Image、音频段走 Compress-Audio",
            imageArgs[3].EndsWith("Compress-Image.ps1", StringComparison.OrdinalIgnoreCase)
            && imageArgs.Contains("-MaxWorkers")
            && audioArgs[3].EndsWith("Compress-Audio.ps1", StringComparison.OrdinalIgnoreCase)
            && audioArgs.Contains("-Preset"),
            $"image→{Path.GetFileName(imageArgs[3])} audio→{Path.GetFileName(audioArgs[3])}");

        // 快照往返：段类型与「混合」锁都要留得住（否则重启后按批次类型派发就全错）
        var reloaded = new QueueStore(mixedState).Load();
        Add("混合模式", "快照往返保留每段类型与「混合」锁",
            reloaded.CurrentBatch?.MediaKind == MediaKind.Mixed
            && reloaded.LockedMediaKind == MediaKind.Mixed
            && reloaded.CurrentBatch.KindsUsed().Count == 3,
            $"锁={reloaded.LockedMediaKind} 类型数={reloaded.CurrentBatch?.KindsUsed().Count}");

        // 回归（V3.26.0 P1）：选了混合模式、但第一次只拖一类时，批次仍须是「混合」。
        // 以前按"首次输入有几类"判，单类会退化成视频批，第二次加图片就被单类型锁拒绝。
        var firstState = Path.Combine(state, "mixed-first-one-kind");
        using var firstService = new QueueService(new QueueStore(firstState), repoRoot, logs);
        firstService.UpdateDefaults(d =>
        {
            preset.Apply(d);
            OutputSettings.UseExternal(d, Path.Combine(state, "mixed-first-out"));
        });
        var firstAdd = firstService.Add(new[] { Path.Combine(videoDir, "v1.mp4") });
        var firstBatch = firstService.CurrentBatch;
        var secondAdd = firstService.Add(new[] { Path.Combine(mixedDir, "m2.jpg") });
        Add("混合模式", "混合预设下首次只加一类仍建 Mixed 批次（第二次加图片不被锁拒）",
            firstAdd.BatchCreated && firstBatch is not null
            && firstBatch.MediaKind == MediaKind.Mixed
            && firstService.LockedMediaKind == MediaKind.Mixed
            && secondAdd.AcceptedCount == 1,
            $"首批类型={firstBatch?.MediaKind} 锁={firstService.LockedMediaKind} 二次接受={secondAdd.AcceptedCount}");
    }

    private static void CoreReconcileChecks(string state, string repoRoot, string logs, string videoDir)
    {
        var stateB = Path.Combine(state, "b");
        var store = new QueueStore(stateB);

        // 手工造一个"上次崩溃"的快照：Running 段必须变 Interrupted，不能静默 Completed
        var snapshot = new QueueSnapshot
        {
            LockedMediaKind = MediaKind.Video,
            CurrentBatch = new Batch
            {
                MediaKind = MediaKind.Video,
                State = BatchState.Running,
                Segments =
                {
                    new Segment
                    {
                        Inputs = { Path.Combine(videoDir, "v1.mp4") },
                        State = SegmentState.Running,
                        JobId = "deadbeef"
                    },
                    new Segment
                    {
                        Inputs = { Path.Combine(videoDir, "v2.mkv") },
                        State = SegmentState.Pending
                    }
                }
            }
        };
        store.Save(snapshot);

        using var service = new QueueService(store, repoRoot, logs);
        var batch = service.CurrentBatch;
        var running = batch?.Segments.FirstOrDefault(s => s.State == SegmentState.Interrupted);
        Add("崩溃对账", "Running 段重启后变 Interrupted（不误标 Completed）",
            running is not null && batch!.Segments.All(s => s.State != SegmentState.Completed),
            running?.Message ?? "未找到 Interrupted 段");
        Add("崩溃对账", "Pending 段保留、锁按活动段重算",
            batch?.CountOf(SegmentState.Pending) == 1 && service.LockedMediaKind == MediaKind.Video,
            $"锁={service.LockedMediaKind}，Pending={batch?.CountOf(SegmentState.Pending)}");
    }

    private static void CorePathParsingChecks(string work)
    {
        var parsed = MediaKinds.SplitInputLine("\"D:\\a b\\1.mp4\" \"D:\\c\\2.mkv\" D:\\d\\3.mp4");
        Add("输入解析", "终端拖放粘贴的多路径可解析",
            parsed.Count == 3 && parsed[0] == "D:\\a b\\1.mp4",
            string.Join(" | ", parsed));

        // V3.29.16：终端一次粘进来的多行路径（Everything 的"复制完整路径"没有引号，路径里带空格）。
        // 以前只按空格拆，整行被拆碎、换行符被粘进路径，一次粘贴一个都收不下。
        var pasteDir = Path.Combine(work, "paste-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(pasteDir);
        try
        {
            var paste1 = Path.Combine(pasteDir, "a b.mp4");
            var paste2 = Path.Combine(pasteDir, "c d.mkv");
            File.WriteAllText(paste1, "x");
            File.WriteAllText(paste2, "x");
            var multiLine = MediaKinds.SplitInputLine(paste1 + "\r\n" + paste2 + "\r\n");
            var singleQuoted = MediaKinds.SplitInputLine("\"" + paste1 + "\"");
            Add("输入解析", "多行粘贴按行拆开、含空格的路径整行收下",
                multiLine.Count == 2 && multiLine[0] == paste1 && multiLine[1] == paste2
                && singleQuoted.Count == 1 && singleQuoted[0] == paste1,
                $"多行={string.Join(" | ", multiLine)}；单行引号={string.Join(" | ", singleQuoted)}");
        }
        finally
        {
            try { Directory.Delete(pasteDir, true); } catch { /* 忽略 */ }
        }

        // V3.29.16：素材目录里叫 anime / movie / photo 的文件夹很常见。首词既是模式名、后面还有参数时
        // 必须按模式解释，否则模式丢失、文件夹本身还会被入队；只有一个词时仍按"已存在的路径"。
        var modeWordDir = Path.Combine(work, "modeword-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(Path.Combine(modeWordDir, "anime"));
        var cwd = Directory.GetCurrentDirectory();
        try
        {
            Directory.SetCurrentDirectory(modeWordDir);
            var modeWins = Program.Parse(new[] { "anime", @"D:\in\a.mp4", "-y" });
            var singleWordPath = Program.Parse(new[] { "anime" });
            Add("命令行解析", "同名文件夹在场时模式词优先（首词是模式 + 后面有参数）",
                modeWins.Command == "tui" && modeWins.Mode == "video-anime" && modeWins.Yes
                && modeWins.InitialPaths.Count == 1 && modeWins.InitialPaths[0] == @"D:\in\a.mp4"
                && singleWordPath.Command == "tui" && singleWordPath.InitialPaths.Count == 1
                && singleWordPath.InitialPaths[0] == "anime",
                $"多参数 command={modeWins.Command} mode={modeWins.Mode} initial={modeWins.InitialPaths.Count}；" +
                $"单词 command={singleWordPath.Command} initial={string.Join(",", singleWordPath.InitialPaths)}");
        }
        finally
        {
            Directory.SetCurrentDirectory(cwd);
            try { Directory.Delete(modeWordDir, true); } catch { /* 忽略 */ }
        }

        // V3.26.1：公共祖先的四个边界。盘根不能拼出 D:\D:，UNC 不能丢 \\，不同共享/不同盘必须判为跨根。
        var deep = MediaKinds.CommonAncestor(new[] { @"D:\Media\A\x.mkv", @"D:\Media\B\y.mkv" });
        Add("公共根", "同卷深层兄弟目录取最近公共父目录", string.Equals(deep, @"D:\Media", StringComparison.OrdinalIgnoreCase), deep);

        var driveRoot = MediaKinds.CommonAncestor(new[] { @"D:\Movies\x.mkv", @"D:\Anime\y.mkv" });
        Add("公共根", "盘根兄弟目录返回卷根，不拼成 D:\\D:", string.Equals(driveRoot.TrimEnd('\\'), @"D:", StringComparison.OrdinalIgnoreCase), driveRoot);

        var oneAtRoot = MediaKinds.CommonAncestor(new[] { @"D:\a.mkv", @"D:\Anime\b.mkv" });
        Add("公共根", "一个文件在盘根时返回卷根", string.Equals(oneAtRoot.TrimEnd('\\'), @"D:", StringComparison.OrdinalIgnoreCase), oneAtRoot);

        var unc = MediaKinds.CommonAncestor(new[] { @"\\nas\share\a\x.mkv", @"\\nas\share\b\y.mkv" });
        Add("公共根", "UNC 同共享保留 \\\\server\\share 前缀", string.Equals(unc.TrimEnd('\\'), @"\\nas\share", StringComparison.OrdinalIgnoreCase), unc);

        var uncSplit = MediaKinds.CommonAncestor(new[] { @"\\nas\share1\a\x.mkv", @"\\nas\share2\b\y.mkv" });
        Add("公共根", "UNC 不同共享判为跨卷（返回空）", uncSplit.Length == 0, $"返回「{uncSplit}」");

        var crossDrive = MediaKinds.CommonAncestor(new[] { @"D:\a.mkv", @"E:\b.mkv" });
        Add("公共根", "跨盘返回空", crossDrive.Length == 0, $"返回「{crossDrive}」");

        Add("卷根", "VolumeKey 归一化盘符与 UNC（去尾分隔符、统一反斜杠）",
            MediaKinds.VolumeKey(@"D:\a\b.mkv") == "D:"
            && MediaKinds.VolumeKey(@"\\nas\share\a\x.mkv").Equals(@"\\nas\share", StringComparison.OrdinalIgnoreCase),
            $"{MediaKinds.VolumeKey(@"D:\a\b.mkv")} / {MediaKinds.VolumeKey(@"\\nas\share\a\x.mkv")}");

        // V3.29.15：`fbe-queue video <路径> -y` 以前落到 add，打印"已新建"就退出 0、根本没开跑。
        // 模式在前的写法必须和路径在前的写法一样进无人值守。
        var modeYes = Program.Parse(new[] { "video", @"D:\in\a.mp4", "-y" });
        Add("命令行解析", "模式在前的 -y 进无人值守（不落 add）",
            modeYes.Command == "tui" && modeYes.Yes && modeYes.InitialPaths.Count == 1 && modeYes.Mode == "video",
            $"command={modeYes.Command} yes={modeYes.Yes} initial={modeYes.InitialPaths.Count} mode={modeYes.Mode}");

        var modeAdd = Program.Parse(new[] { "video", @"D:\in\a.mp4" });
        Add("命令行解析", "模式在前不带 -y 仍是 add（只建批不开跑）",
            modeAdd.Command == "add" && modeAdd.Paths.Count == 1 && modeAdd.InitialPaths.Count == 0,
            $"command={modeAdd.Command} paths={modeAdd.Paths.Count} initial={modeAdd.InitialPaths.Count}");

        // V3.29.17：三种"看起来都在动文件"的动作必须分得开——
        //   --here      输出到源目录（产物另起名，源只读）
        //   --overwrite 只覆盖有本工具清单的产物
        //   --replace-untracked 才允许替换""没有清单的同名产物""
        // 而 --replace-source（替换原片）根本不存在：必须明确拒绝，不能当未知参数吞掉后静默不生效。
        var replaceSource = Program.Parse(new[] { "video", @"D:\in\a.mp4", "--replace-source", "-y" });
        var replaceUntrackedParsed = Program.Parse(new[] { "video", @"D:\in\a.mp4", "--replace-untracked", "-y" });
        Add("命令行解析", "--replace-source 明确拒绝；--replace-untracked 解析成单独的一次性授权",
            replaceSource.Error is not null && replaceSource.Error.Contains("从不替换源文件", StringComparison.Ordinal)
            && replaceUntrackedParsed.Error is null && replaceUntrackedParsed.ReplaceUntracked
            && !replaceUntrackedParsed.Flags.Contains("--replace-untracked"),
            $"replace-source 报错={replaceSource.Error is not null}；replace-untracked={replaceUntrackedParsed.ReplaceUntracked}");
    }

    // ---------------- 分块派发（V3.25.0：-InputListPath） ----------------

    /// <summary>
    /// 按键映射：TUI 的键位是"字符不进窗口就不会失灵"的那套约定，改成表驱动后可以直接断言，
    /// 不用靠人手一个个按（V3.25.9 复核"其他按键"时补的）。
    /// </summary>
    private static void CoreKeyChecks()
    {
        Add("按键", "功能键映射（Enter/F1–F12）",
            QueueTui.MapFunctionKey(Key.Enter) == QueueTui.UiCommand.AddInput
            && QueueTui.MapFunctionKey(Key.F1) == QueueTui.UiCommand.Help
            && QueueTui.MapFunctionKey(Key.F2) == QueueTui.UiCommand.AddInput
            && QueueTui.MapFunctionKey(Key.F3) == QueueTui.UiCommand.Retry
            && QueueTui.MapFunctionKey(Key.F4) == QueueTui.UiCommand.Clear
            && QueueTui.MapFunctionKey(Key.F5) == QueueTui.UiCommand.Start
            && QueueTui.MapFunctionKey(Key.F6) == QueueTui.UiCommand.ModePicker
            && QueueTui.MapFunctionKey(Key.F7) == QueueTui.UiCommand.TogglePause
            && QueueTui.MapFunctionKey(Key.F8) == QueueTui.UiCommand.CancelCurrent
            && QueueTui.MapFunctionKey(Key.F9) == QueueTui.UiCommand.CancelBatch
            && QueueTui.MapFunctionKey(Key.F10) == QueueTui.UiCommand.Settings
            && QueueTui.MapFunctionKey(Key.F11) == QueueTui.UiCommand.CopyView
            && QueueTui.MapFunctionKey(Key.F12) == QueueTui.UiCommand.Quit,
            "Enter/F2→添加 F1→帮助 F3→重试 F4→清理 F5→开始 F6→模式 F7→暂停 F8→取消当前 F9→取消整批 F10→设置 F11→复制视图 F12→退出");

        Add("按键", "字母回退映射（c 与 C 不同义，未绑定键不动作）",
            QueueTui.MapLetter('a') == QueueTui.UiCommand.AddInput
            && QueueTui.MapLetter('M') == QueueTui.UiCommand.ModePicker
            && QueueTui.MapLetter('o') == QueueTui.UiCommand.OutputPicker
            && QueueTui.MapLetter('s') == QueueTui.UiCommand.Start
            && QueueTui.MapLetter('p') == QueueTui.UiCommand.TogglePause
            && QueueTui.MapLetter('c') == QueueTui.UiCommand.CancelCurrent
            && QueueTui.MapLetter('C') == QueueTui.UiCommand.CancelBatch
            && QueueTui.MapLetter('r') == QueueTui.UiCommand.Retry
            && QueueTui.MapLetter('x') == QueueTui.UiCommand.Clear
            && QueueTui.MapLetter('q') == QueueTui.UiCommand.Quit
            && QueueTui.MapLetter('z') == QueueTui.UiCommand.None
            && QueueTui.MapLetter('1') == QueueTui.UiCommand.None,
            "a/m/o/s/p/c/C/r/x/q 全部命中；z 与数字不触发任何动作");

        // F11 复制：文本要能直接粘进聊天窗口，且必须带上用户想抄的那几行
        var snapshot = QueueTui.BuildSnapshotText(
            new DateTime(2026, 12, 5, 23, 59, 0),
            "状态：视频批次 运行中    锁：视频    模式 视频 · 电影    输出 源文件旁",
            "当前：a.mp4  编码  42.0%  1.6x",
            "批次：视频 / movie / 输出 D:\\Encoded\\Movie / 已追加 1\n耗时 1m02s    成功 1 · 跳过 0 · 失败 1 · 取消 0 · 待处理 0 / 共 2    总节省 12.0 MB",
            new[] { "[✓] a.mp4  比率 62% 1m02s", "[✗] b.mp4  失败：目标被占用" },
            new[] { "[23:59:00] 开始派发：2 个待处理段。" });
        Add("复制", "F11 快照含状态/批次/队列/消息且是纯文本",
            snapshot.Contains("视图快照", StringComparison.Ordinal)
            && snapshot.Contains("状态：视频批次 运行中", StringComparison.Ordinal)
            && snapshot.Contains("批次：视频 / movie", StringComparison.Ordinal)
            && snapshot.Contains("1. [✓] a.mp4", StringComparison.Ordinal)
            && snapshot.Contains("2. [✗] b.mp4", StringComparison.Ordinal)
            && snapshot.Contains("开始派发：2 个待处理段", StringComparison.Ordinal)
            && !snapshot.Contains('\u001b') && !snapshot.Contains('\r'),
            $"{snapshot.Split('\n').Length} 行 / {snapshot.Length} 字符");

        Add("复制", "F1 帮助里写明 F11 与鼠标拖选（键位契约）",
            QueueTui.KeyHelpText.Contains("F11", StringComparison.Ordinal)
            && QueueTui.KeyHelpText.Contains("复制", StringComparison.Ordinal)
            && QueueTui.KeyHelpText.Contains("鼠标", StringComparison.Ordinal),
            "帮助含 F11/复制/鼠标三条");

        // Windows Terminal 把 F11 当全屏，复制不能只挂在 F11 上。注意 TG 2.6 里 Ctrl 组合的
        // AsRune 恒为 0，判据必须落在 KeyCode 上——这条断言就是防它退回按 rune 判的旧实现。
        Add("复制", "Ctrl+Y 按 KeyCode 命中（含 Shift 形态与 0x19），裸 y / Ctrl+Z 不算",
            QueueTui.IsCopyShortcut(new Key(KeyCode.Y | KeyCode.CtrlMask))
            && QueueTui.IsCopyShortcut(new Key(KeyCode.Y | KeyCode.CtrlMask | KeyCode.ShiftMask))
            && QueueTui.IsCopyShortcut(new Key((KeyCode)'\u0019' | KeyCode.CtrlMask))
            && !QueueTui.IsCopyShortcut(new Key(KeyCode.Y))
            && !QueueTui.IsCopyShortcut(new Key(KeyCode.Z | KeyCode.CtrlMask)),
            "Ctrl+Y / Ctrl+Shift+Y / 0x19 命中，裸 y 与 Ctrl+Z 不命中");

        // F8 两档语义：第一次是"文件边界停"，3 秒内再按才是强杀。边界写错就会把普通取消变成强杀。
        var now = new DateTime(2026, 12, 5, 12, 0, 0, DateTimeKind.Utc);
        Add("按键", "F8 第一次=取消当前、3 秒内再按=立即强杀、过期后回到取消",
            QueueTui.ResolveCancelCurrent(now, DateTime.MinValue) == QueueTui.CancelCurrentAction.Cancel
            && QueueTui.ResolveCancelCurrent(now, now.AddSeconds(3)) == QueueTui.CancelCurrentAction.Kill
            && QueueTui.ResolveCancelCurrent(now.AddSeconds(3), now.AddSeconds(3)) == QueueTui.CancelCurrentAction.Cancel,
            "未武装→取消；武装中→强杀；窗口过期→取消");
    }

    /// <summary>
    /// 列表与汇总的渲染口径（V3.25.14）：完成的文件要给出比率+耗时，失败的给出关键原因，
    /// 汇总要给出总耗时、成功/跳过/总数、总节省空间。这些是纯函数，直接断言，不用起界面。
    /// </summary>
    private static void CoreMetricsChecks()
    {
        var now = new DateTime(2026, 12, 5, 12, 0, 0, DateTimeKind.Utc);
        var done = new Segment
        {
            State = SegmentState.Completed,
            Inputs = { @"D:\in\a.mp4" },
            SourceBytes = 1000,
            OutputBytes = 380,
            StartedUtc = now.AddSeconds(-10),
            FinishedUtc = now.AddSeconds(-8)
        };
        var skipped = new Segment
        {
            State = SegmentState.Completed,
            Inputs = { @"D:\in\b.mp4" },
            // 机器口径看逐文件 status；reason 是自由文本，故意写成非 SKIPPED 前缀，证明不再按 reason 误判。
            FileStatus = "SKIPPED_ALREADY_HEVC",
            SkipReason = "GAIN_BELOW_THRESHOLD: source=100 output=120",
            StartedUtc = now.AddSeconds(-8),
            FinishedUtc = now.AddSeconds(-7)
        };
        var failed = new Segment
        {
            State = SegmentState.Failed,
            Inputs = { @"D:\in\c.mp4" },
            FailureReason = "ffprobe 探测超时（120 秒）：源文件或所在磁盘/网络共享无响应",
            StartedUtc = now.AddSeconds(-7),
            FinishedUtc = now.AddSeconds(-1)
        };
        var pending = new Segment { State = SegmentState.Pending, Inputs = { @"D:\in\d.mp4" } };
        // V3.29.11：这条是"用户实际踩到的那一行"——4K60 高码率源压完反而更大，被判 SKIPPED_NOT_SMALLER。
        // 断言它显示的是人话（体积变化 + 重试次数），而不是 GAIN_BELOW_THRESHOLD 原文。
        // 故意不进 batch：批次的计数断言按 4 段写死，多一段会把它们全带偏。
        var lowGainSkipped = new Segment
        {
            State = SegmentState.Completed,
            Inputs = { @"D:\in\e.mp4" },
            FileStatus = "SKIPPED_NOT_SMALLER",
            SkipReason = "GAIN_BELOW_THRESHOLD: source=1824705793 output=2055123148 gain=-12.65% threshold=5% retries=2",
            SourceBytes = 1824705793,
            OutputBytes = 2055123148,
            StartedUtc = now.AddSeconds(-6),
            FinishedUtc = now.AddSeconds(-1)
        };

        var batch = new Batch { MediaKind = MediaKind.Video };
        batch.Segments.AddRange(new[] { done, skipped, failed, pending });

        var summary = batch.Summarize(now);
        Add("展示", "完成行在文件名后给出压缩率与耗时",
            QueueTui.BuildSegmentLine(done, now).Contains("压缩率 62%", StringComparison.Ordinal)
            && QueueTui.BuildSegmentLine(done, now).Contains("2s", StringComparison.Ordinal),
            QueueTui.BuildSegmentLine(done, now));
        Add("展示", "失败行给出关键原因（过长截断，不让一行吃掉整个屏幕）",
            QueueTui.BuildSegmentLine(failed, now).Contains("失败：ffprobe 探测超时", StringComparison.Ordinal)
            && QueueTui.BuildSegmentLine(failed, now).Length <= 120,
            QueueTui.BuildSegmentLine(failed, now));
        Add("展示", "跳过行单独标注原因，不混进成功数",
            QueueTui.BuildSegmentLine(skipped, now).Contains("跳过", StringComparison.Ordinal) && summary.Skipped == 1,
            QueueTui.BuildSegmentLine(skipped, now));
        Add("展示", "收益不足的跳过行说人话：给体积变化与重试次数，不甩状态码原文",
            QueueTui.BuildSegmentLine(lowGainSkipped, now).Contains("压完反而比源大", StringComparison.Ordinal)
            && QueueTui.BuildSegmentLine(lowGainSkipped, now).Contains("重试 2 次", StringComparison.Ordinal)
            && !QueueTui.BuildSegmentLine(lowGainSkipped, now).Contains("GAIN_BELOW_THRESHOLD", StringComparison.Ordinal),
            QueueTui.BuildSegmentLine(lowGainSkipped, now));
        Add("展示", "批次汇总：成功/跳过/失败/待处理/总数与总耗时",
            summary.Ok == 1 && summary.Skipped == 1 && summary.Failed == 1 && summary.Pending == 1
            && summary.Total == 4 && Math.Abs(summary.Elapsed.TotalSeconds - 9) < 0.001,
            $"ok={summary.Ok} skip={summary.Skipped} fail={summary.Failed} pending={summary.Pending} total={summary.Total} 耗时={summary.Elapsed.TotalSeconds}s");
        Add("展示", "总节省空间只算已完成且有双端字节的段",
            summary.SavedBytes == 620,
            $"{summary.SavedBytes} 字节（期望 620）");
        Add("展示", "汇总行含总耗时、成功/跳过/总数与总节省",
            QueueTui.BuildSummaryLine(summary).Contains("耗时 9s", StringComparison.Ordinal)
            && QueueTui.BuildSummaryLine(summary).Contains("成功 1", StringComparison.Ordinal)
            && QueueTui.BuildSummaryLine(summary).Contains("共 4", StringComparison.Ordinal)
            && QueueTui.BuildSummaryLine(summary).Contains("总节省 620 B", StringComparison.Ordinal),
            QueueTui.BuildSummaryLine(summary));
        Add("展示", "字节按 MB/GB 显示（1 GB 起用 GB，其余用 MB）",
            QueueTui.FormatBytes(700L * 1024 * 1024) == "700.0 MB"
            && QueueTui.FormatBytes(3L * 1024 * 1024 * 1024) == "3.00 GB"
            && QueueTui.FormatBytes(1536L * 1024 * 1024) == "1.50 GB",
            $"{QueueTui.FormatBytes(700L * 1024 * 1024)} / {QueueTui.FormatBytes(3L * 1024 * 1024 * 1024)}");
        Add("展示", "输出变大时汇总显示体积增加而不是负节省",
            QueueTui.BuildSummaryLine(new BatchSummary(1, 0, 0, 0, 0, 0, -2L * 1024 * 1024, TimeSpan.FromMinutes(2)))
                .Contains("总体积增加 2.0 MB", StringComparison.Ordinal),
            QueueTui.BuildSummaryLine(new BatchSummary(1, 0, 0, 0, 0, 0, -2L * 1024 * 1024, TimeSpan.FromMinutes(2))));
    }

    /// <summary>
    /// 界面只读快照：界面必须经 <see cref="QueueService.ViewSnapshot"/> 拿深拷副本，
    /// 不能再直接读 CurrentBatch / Defaults / RunningSegment 的可变引用；
    /// 预检结论的写回也必须走加锁的 <see cref="QueueService.ApplyPlan"/>，不能在界面线程上改段。
    /// </summary>
    private static void CoreViewSnapshotChecks(string state, string repoRoot, string logs, string work)
    {
        var srcDir = Path.Combine(work, "view-src");
        Directory.CreateDirectory(srcDir);
        var paths = new List<string>();
        for (var i = 0; i < 12; i++)
        {
            WriteDummy(srcDir, $"s{i}.mp4");
            var path = Path.Combine(srcDir, $"s{i}.mp4");
            // 稳定判定只看最近 120 秒内改过的文件；把时间戳压老，Add 就不必为每个文件睡 2 秒。
            File.SetLastWriteTimeUtc(path, DateTime.UtcNow.AddMinutes(-30));
            paths.Add(path);
        }

        var store = new QueueStore(Path.Combine(state, "view"));
        using var service = QueueTui.CreateService(store, repoRoot, logs);
        service.UpdateDefaults(d => OutputSettings.UseSource(d));

        service.Add(new[] { paths[0] });
        service.Add(new[] { paths[1] });

        service.ApplyPlan(new Dictionary<string, string?>(StringComparer.OrdinalIgnoreCase)
        {
            [paths[0]] = "amf-hevc",
            [paths[1]] = "x265"
        });
        var segs = service.CurrentBatch!.Segments;
        var plannedOk = segs[0].PlannedEncoder == "amf-hevc" && segs[1].PlannedEncoder == "x265";

        // 快照取走之后，队列内部再变（改段状态、再写一次结论）都不能回写进快照。
        var view = service.ViewSnapshot();
        segs[0].State = SegmentState.Completed;
        service.ApplyPlan(new Dictionary<string, string?>(StringComparer.OrdinalIgnoreCase)
        {
            [paths[0]] = "x265",
            [paths[1]] = "x265"
        });
        var frozenOk = segs[0].PlannedEncoder == "amf-hevc";

        Add("视图快照", "预检结论经加锁入口只写 Pending 段",
            plannedOk && frozenOk,
            $"写回={plannedOk} 终态段未被改写={frozenOk}（段0={segs[0].PlannedEncoder ?? "(null)"} 段1={segs[1].PlannedEncoder ?? "(null)"}）");

        var detached = view.CurrentBatch is { } snapshot
                       && snapshot.Segments.Count == 2
                       && snapshot.Segments.All(s => s.State == SegmentState.Pending)
                       && snapshot.Segments[0].PlannedEncoder == "amf-hevc"
                       && !ReferenceEquals(snapshot, service.CurrentBatch)
                       && !ReferenceEquals(snapshot.Segments[0], service.CurrentBatch!.Segments[0])
                       && !ReferenceEquals(view.Defaults, service.Defaults);
        Add("视图快照", "快照与队列内部对象脱钩（改状态/再写结论不回写已取快照）",
            detached,
            $"快照段数={view.CurrentBatch?.Segments.Count} 快照状态={view.CurrentBatch?.Segments[0].State} 快照结论={view.CurrentBatch?.Segments[0].PlannedEncoder ?? "(null)"}");

        // 管道线程追加 + 界面线程读快照并发：以前界面直接枚举 CurrentBatch.Segments，
        // 管道一 Add 就是"集合已修改"，在 Terminal.Gui 的定时器回调里就是一次崩溃。
        Exception? concurrent = null;
        var done = false;
        var adder = Task.Run(() =>
        {
            try
            {
                for (var i = 2; i < paths.Count; i++) service.Add(new[] { paths[i] });
            }
            catch (Exception ex) { concurrent = ex; }
            finally { done = true; }
        });

        var reads = 0;
        var maxSegments = 0;
        while (!done && concurrent is null)
        {
            try
            {
                var snap = service.ViewSnapshot();
                if (snap.CurrentBatch is { } b)
                {
                    foreach (var segment in b.Segments)
                    {
                        QueueTui.BuildSegmentLine(segment, DateTime.UtcNow, b.Settings.StallTimeoutSeconds, 120);
                    }
                    maxSegments = Math.Max(maxSegments, b.Segments.Count);
                }
                reads++;
            }
            catch (Exception ex) { concurrent = ex; }
            Thread.Yield();
        }
        adder.Wait(TimeSpan.FromSeconds(60));

        Add("视图快照", "管道追加与界面读取并发不抛异常",
            concurrent is null && reads > 0 && maxSegments > 2,
            $"读取 {reads} 次 快照最大段数={maxSegments} 异常={concurrent?.GetType().Name ?? "(无)"}");
    }

    /// <summary>
    /// 线程预算（V3.25.14）：引擎 -1=自动半核、0=交给 ffmpeg 默认、&gt;0=固定；队列必须原样透传。
    /// 以前两处默认都是"全部核"、队列还不传，解码 + 滤镜 + 硬件编码同时满载会把长批次推过高温保护。
    /// </summary>
    private static void CoreThreadChecks(string state, string repoRoot, string logs, string work)
    {
        static string ValueOf(List<string> args, string name)
        {
            var i = args.IndexOf(name);
            return i >= 0 && i + 1 < args.Count ? args[i + 1] : "<missing>";
        }

        var defaults = new BatchSettings();
        Add("线程预算", "解码/滤镜线程默认 -1（自动半核，不默认吃满全部核）",
            defaults.DecoderThreads == -1 && defaults.FilterThreads == -1,
            $"decoder={defaults.DecoderThreads} filter={defaults.FilterThreads}");

        var store = new QueueStore(Path.Combine(state, "thread"));
        var runner = new EngineRunner(store, repoRoot, logs);
        var outRoot = Path.Combine(work, "out-thread-core");
        Directory.CreateDirectory(outRoot);
        var batch = new Batch
        {
            MediaKind = MediaKind.Video,
            Settings = new BatchSettings
            {
                OutputMode = "external",
                OutputRoot = outRoot,
                VideoProfile = "live",
                VideoMinGainPercent = 0
            }
        };
        var seg = new Segment { Inputs = { Path.Combine(work, "t.mp4") } };
        batch.Segments.Add(seg);
        var group = new RunGroup { Segments = new[] { seg } };

        var defArgs = runner.BuildArguments(batch, group, "job-thread-1", "p.json", "r.json", "c.flag");
        var defDecoder = ValueOf(defArgs, "-DecoderThreads");
        var defFilter = ValueOf(defArgs, "-FilterThreads");
        Add("线程预算", "队列显式透传 -DecoderThreads/-FilterThreads（口径与引擎一致）",
            defDecoder == "-1" && defFilter == "-1", $"decoder={defDecoder} filter={defFilter}");

        batch.Settings.DecoderThreads = 3;
        batch.Settings.FilterThreads = 2;
        var setArgs = runner.BuildArguments(batch, group, "job-thread-2", "p.json", "r.json", "c.flag");
        var setDecoder = ValueOf(setArgs, "-DecoderThreads");
        var setFilter = ValueOf(setArgs, "-FilterThreads");
        Add("线程预算", "自定义线程数原样透传（不缩放、不改写）",
            setDecoder == "3" && setFilter == "2", $"decoder={setDecoder} filter={setFilter}");
        // V3.29.98：温度保护透传。默认 0 时必须一个参数都不多（对照旧日志逐字不变），
        // 开了就必须把阈值/硬保护/编码中挂起都带上——否则队列里的长批次还是"看着有温控、其实没开"。
        var thermalOff = ValueOf(defArgs, "-ThermalMaxC");
        Add("温度保护", "默认（0）不派发任何温控参数，命令行逐字不变",
            thermalOff == "<missing>" && !defArgs.Contains("-ThermalRequireSensor") && !defArgs.Contains("-ThermalWatchdog"),
            $"maxC={thermalOff}");
        batch.Settings.ThermalMaxC = 85;
        batch.Settings.ThermalRequireSensor = true;
        batch.Settings.ThermalWatchdog = true;
        var thermalArgs = runner.BuildArguments(batch, group, "job-thermal-1", "p.json", "r.json", "c.flag");
        Add("温度保护", "开到 85℃ 时派发阈值 + 硬保护 + 编码中挂起（回差 0 不传，交给引擎按 MaxC-8 算）",
            ValueOf(thermalArgs, "-ThermalMaxC") == "85"
            && thermalArgs.Contains("-ThermalRequireSensor")
            && thermalArgs.Contains("-ThermalWatchdog")
            && !thermalArgs.Contains("-ThermalResumeC"),
            $"maxC={ValueOf(thermalArgs, "-ThermalMaxC")} require={thermalArgs.Contains("-ThermalRequireSensor")} watchdog={thermalArgs.Contains("-ThermalWatchdog")}");
        batch.Settings.ThermalResumeC = 70;
        var thermalResumeArgs = runner.BuildArguments(batch, group, "job-thermal-2", "p.json", "r.json", "c.flag");
        Add("温度保护", "自定义回差原样透传（-ThermalResumeC）",
            ValueOf(thermalResumeArgs, "-ThermalResumeC") == "70", $"resume={ValueOf(thermalResumeArgs, "-ThermalResumeC")}");
        batch.Settings.ThermalMaxC = 0;
        batch.Settings.ThermalResumeC = 0;
        batch.Settings.ThermalRequireSensor = false;
        batch.Settings.ThermalWatchdog = false;

        // V3.29.100：利用率限载透传。同样先钉"默认一个参数不多"，再钉开关与阈值的各自独立——
        // 只观测不节流是正当用法（先量清楚机器），写成"开了 watchdog 才传 observe"就把它弄丢了。
        Add("GPU 利用率", "默认不派发任何利用率参数，命令行逐字不变",
            ValueOf(defArgs, "-GpuUtilMaxPercent") == "<missing>"
            && !defArgs.Contains("-GpuUtilObserve")
            && !defArgs.Contains("-GpuUtilWatchdog")
            && !defArgs.Contains("-GpuUtilPollSeconds"),
            $"max={ValueOf(defArgs, "-GpuUtilMaxPercent")}");
        batch.Settings.GpuUtilObserve = true;
        var gpuObserveArgs = runner.BuildArguments(batch, group, "job-gpu-1", "p.json", "r.json", "c.flag");
        Add("GPU 利用率", "只观测时只派发 -GpuUtilObserve（阈值/间隔留空走引擎默认 90% / 30 秒）",
            gpuObserveArgs.Contains("-GpuUtilObserve")
            && !gpuObserveArgs.Contains("-GpuUtilWatchdog")
            && ValueOf(gpuObserveArgs, "-GpuUtilMaxPercent") == "<missing>"
            && ValueOf(gpuObserveArgs, "-GpuUtilPollSeconds") == "<missing>",
            $"observe={gpuObserveArgs.Contains("-GpuUtilObserve")} max={ValueOf(gpuObserveArgs, "-GpuUtilMaxPercent")}");
        batch.Settings.GpuUtilObserve = false;
        batch.Settings.GpuUtilWatchdog = true;
        batch.Settings.GpuUtilMaxPercent = 80;
        batch.Settings.GpuUtilPollSeconds = 60;
        var gpuWatchArgs = runner.BuildArguments(batch, group, "job-gpu-2", "p.json", "r.json", "c.flag");
        Add("GPU 利用率", "节流模式派发开关 + 阈值 80 + 间隔 60（不传 -GpuUtilObserve）",
            gpuWatchArgs.Contains("-GpuUtilWatchdog")
            && !gpuWatchArgs.Contains("-GpuUtilObserve")
            && ValueOf(gpuWatchArgs, "-GpuUtilMaxPercent") == "80"
            && ValueOf(gpuWatchArgs, "-GpuUtilPollSeconds") == "60",
            $"watchdog={gpuWatchArgs.Contains("-GpuUtilWatchdog")} max={ValueOf(gpuWatchArgs, "-GpuUtilMaxPercent")} poll={ValueOf(gpuWatchArgs, "-GpuUtilPollSeconds")}");
        batch.Settings.GpuUtilObserve = false;
        batch.Settings.GpuUtilWatchdog = false;
        batch.Settings.GpuUtilMaxPercent = 0;
        batch.Settings.GpuUtilPollSeconds = 0;

        // V3.29.104：越线后对后续文件降档。三件事要钉住：默认一个参数不多、开着时数值留空走引擎默认、
        // 以及"只开降档"会自动补一个 -GpuUtilObserve（引擎那边只开降档会直接 throw）。
        Add("后续文件降档", "默认不派发降档参数",
            !defArgs.Contains("-GpuUtilDownshift"), $"downshift={defArgs.Contains("-GpuUtilDownshift")}");
        batch.Settings.GpuUtilObserve = true;
        batch.Settings.GpuUtilDownshift = true;
        var gpuShiftArgs = runner.BuildArguments(batch, group, "job-gpu-3", "p.json", "r.json", "c.flag");
        Add("后续文件降档", "开着时派发 -GpuUtilDownshift，档位数值留空走引擎默认（2 / +4 / +2 / 2 档）",
            gpuShiftArgs.Contains("-GpuUtilDownshift")
            && ValueOf(gpuShiftArgs, "-GpuUtilDownshiftAfterFiles") == "<missing>"
            && ValueOf(gpuShiftArgs, "-GpuUtilDownshiftQpStep") == "<missing>"
            && ValueOf(gpuShiftArgs, "-GpuUtilDownshiftCrfStep") == "<missing>"
            && ValueOf(gpuShiftArgs, "-GpuUtilDownshiftMaxSteps") == "<missing>",
            $"downshift={gpuShiftArgs.Contains("-GpuUtilDownshift")} after={ValueOf(gpuShiftArgs, "-GpuUtilDownshiftAfterFiles")}");
        batch.Settings.GpuUtilObserve = false;
        var gpuShiftOnlyArgs = runner.BuildArguments(batch, group, "job-gpu-4", "p.json", "r.json", "c.flag");
        Add("后续文件降档", "只开降档时自动补 -GpuUtilObserve（否则引擎启动即拒）",
            gpuShiftOnlyArgs.Contains("-GpuUtilDownshift") && gpuShiftOnlyArgs.Contains("-GpuUtilObserve"),
            $"downshift={gpuShiftOnlyArgs.Contains("-GpuUtilDownshift")} observe={gpuShiftOnlyArgs.Contains("-GpuUtilObserve")}");
        batch.Settings.GpuUtilDownshift = false;

        // V3.29.14：F10 改日志目录之后，新派发要走新目录；显式传入的目录优先（一次派发内只读一次，
        // 不会把同一个 job 的 -LogDirectory 与 queue-<jobId>.log 劈到两个目录）。
        var originalLogDir = runner.LogDir;
        var logA = Path.Combine(work, "logdir-a");
        var logB = Path.Combine(work, "logdir-b");
        runner.SetLogDirectory(logA);
        var logArgsA = runner.BuildArguments(batch, group, "job-log-1", "p.json", "r.json", "c.flag");
        runner.SetLogDirectory(logB);
        var logArgsB = runner.BuildArguments(batch, group, "job-log-2", "p.json", "r.json", "c.flag");
        var logArgsPinned = runner.BuildArguments(batch, group, "job-log-3", "p.json", "r.json", "c.flag", logA);
        runner.SetLogDirectory(originalLogDir);
        Add("日志目录", "改目录后新派发走新目录；显式传入的目录优先",
            ValueOf(logArgsA, "-LogDirectory") == Path.Combine(logA, "jobs", "job-log-1") &&
            ValueOf(logArgsB, "-LogDirectory") == Path.Combine(logB, "jobs", "job-log-2") &&
            ValueOf(logArgsPinned, "-LogDirectory") == Path.Combine(logA, "jobs", "job-log-3"),
            $"a={ValueOf(logArgsA, "-LogDirectory")} b={ValueOf(logArgsB, "-LogDirectory")} pinned={ValueOf(logArgsPinned, "-LogDirectory")}");

        // V3.29.22：清单主目录与日志目录解耦。解析只看磁盘：快照里记的 > <日志>\manifests 有清单 > 默认根。
        var seedRoot = Path.Combine(work, "seed-log");
        Directory.CreateDirectory(Path.Combine(seedRoot, "manifests"));
        File.WriteAllText(Path.Combine(seedRoot, "manifests", "seed.ffmpeg-batch.json"), "{}");
        var seededDir = ManifestPaths.Resolve("", seedRoot);
        var freshDir = ManifestPaths.Resolve("", Path.Combine(work, "empty-log"));
        var configuredDir = ManifestPaths.Resolve(Path.Combine(work, "cfg-manifests"), seedRoot);
        Add("清单主目录", "升级种子取 <日志>\\manifests，新装落 LOCALAPPDATA，快照里记的优先",
            seededDir == Path.Combine(seedRoot, "manifests")
            && freshDir == ManifestPaths.DefaultRoot
            && configuredDir == Path.GetFullPath(Path.Combine(work, "cfg-manifests")),
            $"seeded={seededDir} fresh={freshDir} configured={configuredDir}");

        // V3.29.14/3.29.22：源文件旁模式把侧车清单写进固定的主目录，素材目录只留产物；
        // 引擎按产物绝对路径算清单名，所以下一次运行仍能找回同一份清单续跑。
        var manifestRootA = Path.Combine(work, "manifest-root-a");
        var originalManifestDir = runner.ManifestDirectory;
        runner.SetManifestDirectory(manifestRootA);
        var sourceBatch = new Batch
        {
            MediaKind = MediaKind.Video,
            Settings = new BatchSettings { OutputMode = "source" }
        };
        var sourceGroup = new RunGroup { Segments = new[] { new Segment { Inputs = { Path.Combine(work, "s.mp4") } } } };
        var sourceArgs = runner.BuildArguments(sourceBatch, sourceGroup, "job-src-1", "p.json", "r.json", "c.flag", logA);
        var manifestArg = ValueOf(sourceArgs, "-ManifestDirectory");
        Add("清单落点", "源文件旁模式把清单写进固定的主目录（不再跟日志目录走）",
            manifestArg == manifestRootA, $"manifestDir={manifestArg}");

        // 换日志目录后清单落点不变：F10 只换日志，不打断续跑。
        var sourceArgsB = runner.BuildArguments(sourceBatch, sourceGroup, "job-src-2", "p.json", "r.json", "c.flag", logB);
        Add("清单落点", "改日志目录后清单主目录不变",
            ValueOf(sourceArgsB, "-ManifestDirectory") == manifestRootA,
            $"logA→{manifestArg} logB→{ValueOf(sourceArgsB, "-ManifestDirectory")}");

        // 服务层：解析后写回快照；之后改日志目录只换日志，快照里的清单主目录不动。
        var mfState = new QueueStore(Path.Combine(state, "manifest-dir"));
        var mfLogA = Path.Combine(work, "mf-log-a");
        var mfLogB = Path.Combine(work, "mf-log-b");
        using (var mfService = new QueueService(mfState, repoRoot, mfLogA))
        {
            var resolvedDir = mfService.ManifestDirectory;
            var persistedDir = mfState.Load().ManifestDirectory;
            mfService.TrySetLogDirectory(mfLogB, out _);
            Add("清单主目录", "QueueService 解析后写回快照，改日志目录后主目录不变",
                resolvedDir.Length > 0
                && string.Equals(persistedDir, resolvedDir, StringComparison.OrdinalIgnoreCase)
                && string.Equals(mfService.ManifestDirectory, resolvedDir, StringComparison.OrdinalIgnoreCase)
                && string.Equals(mfService.LogDirectory, Path.GetFullPath(mfLogB), StringComparison.OrdinalIgnoreCase),
                $"resolved={resolvedDir} snapshot={persistedDir} after={mfService.ManifestDirectory} log={mfService.LogDirectory}");
        }

        // V3.29.53（R3 读取链第 2 层）：换主目录时旧值要进历史链，并写成 <新主目录>\.legacy-dirs.txt
        // 给引擎读。当前主目录自己不能出现在这份列表里，重复启动不能重复追加。
        var lcState = new QueueStore(Path.Combine(state, "legacy-dirs"));
        var lcA = Path.Combine(work, "mf-legacy-a");
        var lcB = Path.Combine(work, "mf-legacy-b");
        var lcLog = Path.Combine(work, "mf-legacy-log");
        Directory.CreateDirectory(lcA);
        Directory.CreateDirectory(lcB);

        using (var lcService = new QueueService(lcState, repoRoot, lcLog))
        {
            var initial = lcService.ManifestDirectory;   // 自检把默认根钉在临时目录，起手就有值
            var okA = lcService.SetManifestDirectory(lcA, out var errA);
            var afterA = lcState.Load();
            var okB = lcService.SetManifestDirectory(lcB, out var errB);
            var afterB = lcState.Load();
            var fileB = Path.Combine(lcB, ".legacy-dirs.txt");
            var lines = File.Exists(fileB) ? File.ReadAllLines(fileB) : Array.Empty<string>();

            using (var lcAgain = new QueueService(lcState, repoRoot, lcLog))
            {
                var after = lcState.Load().LegacyManifestDirectories;
                Add("清单主目录", "换主目录后旧值进历史链、写成 .legacy-dirs.txt、重复启动不重复追加",
                    okA && okB && errA.Length == 0 && errB.Length == 0
                    && string.Equals(afterA.ManifestDirectory, Path.GetFullPath(lcA), StringComparison.OrdinalIgnoreCase)
                    && afterA.LegacyManifestDirectories.Count == 1
                    && string.Equals(afterA.LegacyManifestDirectories[0], initial, StringComparison.OrdinalIgnoreCase)
                    && string.Equals(afterB.ManifestDirectory, Path.GetFullPath(lcB), StringComparison.OrdinalIgnoreCase)
                    && afterB.LegacyManifestDirectories.Count == 2
                    && afterB.LegacyManifestDirectories.Count(d => string.Equals(d, Path.GetFullPath(lcA), StringComparison.OrdinalIgnoreCase)) == 1
                    && !afterB.LegacyManifestDirectories.Any(d => string.Equals(d, Path.GetFullPath(lcB), StringComparison.OrdinalIgnoreCase))
                    && lines.Count(l => string.Equals(l.TrimEnd('\\', '/'), lcA.TrimEnd('\\', '/'), StringComparison.OrdinalIgnoreCase)) == 1
                    && string.Equals(lcAgain.ManifestDirectory, Path.GetFullPath(lcB), StringComparison.OrdinalIgnoreCase)
                    && after.Count == 2
                    && after.Count(d => string.Equals(d, Path.GetFullPath(lcA), StringComparison.OrdinalIgnoreCase)) == 1,
                    $"initial={initial} A=[{string.Join(",", afterA.LegacyManifestDirectories)}] " +
                    $"B=[{string.Join(",", afterB.LegacyManifestDirectories)}] file={lines.Length}行 restart=[{string.Join(",", after)}] err={errA}{errB}");
            }
        }

        // V3.29.20：三个引擎都声明了 -ManifestDirectory，源文件旁模式一律集中清单（混合批次同规则）。
        var audioSourceBatch = new Batch
        {
            MediaKind = MediaKind.Audio,
            Settings = new BatchSettings { OutputMode = "source" }
        };
        var audioSourceGroup = new RunGroup { Segments = new[] { new Segment { Inputs = { Path.Combine(work, "s.wav") } } } };
        var audioSourceArgs = runner.BuildArguments(audioSourceBatch, audioSourceGroup, "job-src-a", "p.json", "r.json", "c.flag", logA);
        var imageSourceBatch = new Batch
        {
            MediaKind = MediaKind.Image,
            Settings = new BatchSettings { OutputMode = "source" }
        };
        var imageSourceGroup = new RunGroup { Segments = new[] { new Segment { Inputs = { Path.Combine(work, "s.jpg") } } } };
        var imageSourceArgs = runner.BuildArguments(imageSourceBatch, imageSourceGroup, "job-src-i", "p.json", "r.json", "c.flag", logA);
        Add("清单落点", "源文件旁模式三个引擎都传 -ManifestDirectory（混合批次同一条规则）",
            ValueOf(audioSourceArgs, "-ManifestDirectory") == manifestRootA
            && ValueOf(imageSourceArgs, "-ManifestDirectory") == manifestRootA,
            $"audio={ValueOf(audioSourceArgs, "-ManifestDirectory")} image={ValueOf(imageSourceArgs, "-ManifestDirectory")}");
        runner.SetManifestDirectory(originalManifestDir);

        // V3.29.20：-ReplaceUntracked 是"替换没有清单的同名产物"的唯一放行，三种媒体同一口径：
        // 源目录输出 + 开关打开才派发；外部输出没有"无清单产物"这回事。
        // 默认关闭时命令行必须逐字不变——否则老批次的指纹/行为都会被这次改动带偏。
        var replaceBatch = new Batch
        {
            MediaKind = MediaKind.Video,
            Settings = new BatchSettings { OutputMode = "source", VideoReplaceUntracked = true }
        };
        var replaceArgs = runner.BuildArguments(replaceBatch, sourceGroup, "job-rep-1", "p.json", "r.json", "c.flag", logA);
        var keepBatch = new Batch { MediaKind = MediaKind.Video, Settings = new BatchSettings { OutputMode = "source" } };
        var keepArgs = runner.BuildArguments(keepBatch, sourceGroup, "job-rep-2", "p.json", "r.json", "c.flag", logA);
        var extBatch = new Batch
        {
            MediaKind = MediaKind.Video,
            Settings = new BatchSettings { OutputMode = "external", OutputRoot = Path.Combine(work, "rep-out"), VideoReplaceUntracked = true }
        };
        var extArgs = runner.BuildArguments(extBatch, sourceGroup, "job-rep-3", "p.json", "r.json", "c.flag", logA);
        var audioReplaceBatch = new Batch
        {
            MediaKind = MediaKind.Audio,
            Settings = new BatchSettings { OutputMode = "source", VideoReplaceUntracked = true }
        };
        var audioReplaceArgs = runner.BuildArguments(audioReplaceBatch, audioSourceGroup, "job-rep-4", "p.json", "r.json", "c.flag", logA);
        var imageReplaceBatch = new Batch
        {
            MediaKind = MediaKind.Image,
            Settings = new BatchSettings { OutputMode = "source", VideoReplaceUntracked = true }
        };
        var imageReplaceArgs = runner.BuildArguments(imageReplaceBatch, imageSourceGroup, "job-rep-5", "p.json", "r.json", "c.flag", logA);
        Add("覆盖无清单", "-ReplaceUntracked 只在 源目录输出 · 开关打开 时派发（视频/音频/图片一致）",
            replaceArgs.Contains("-ReplaceUntracked")
            && audioReplaceArgs.Contains("-ReplaceUntracked")
            && imageReplaceArgs.Contains("-ReplaceUntracked")
            && !keepArgs.Contains("-ReplaceUntracked")
            && !extArgs.Contains("-ReplaceUntracked"),
            $"视频={replaceArgs.Contains("-ReplaceUntracked")} 音频={audioReplaceArgs.Contains("-ReplaceUntracked")} " +
            $"图片={imageReplaceArgs.Contains("-ReplaceUntracked")} 开关关={keepArgs.Contains("-ReplaceUntracked")} " +
            $"外部输出={extArgs.Contains("-ReplaceUntracked")}");

        // V3.29.14：拖入/粘贴的路径按当前模式过滤：视频批次只收视频（目录照收），
        // 图片、非媒体、不存在的路径分别计数且不重复入队。
        var dropDir = Path.Combine(work, "drop-core");
        Directory.CreateDirectory(dropDir);
        var dropVideo = Path.Combine(dropDir, "a.mp4");
        var dropImage = Path.Combine(dropDir, "b.jpg");
        var dropText = Path.Combine(dropDir, "c.txt");
        File.WriteAllText(dropVideo, "v");
        File.WriteAllText(dropImage, "i");
        File.WriteAllText(dropText, "t");
        var dropped = QueueTui.SelectDropPaths(
            new[] { dropVideo, dropImage, dropText, dropVideo, Path.Combine(dropDir, "nope.mp4"), dropDir },
            MediaKind.Video, out var dropNonMedia, out var dropOtherKind, out var dropMissing);
        Add("拖入", "按当前模式过滤（视频批次收视频与目录，图片/非媒体/缺失分别计数，重复路径去重）",
            dropped.Count == 2 && dropped.Contains(dropVideo) && dropped.Contains(dropDir)
            && dropOtherKind == 1 && dropNonMedia == 1 && dropMissing == 1,
            $"accepted={dropped.Count} other={dropOtherKind} nonMedia={dropNonMedia} missing={dropMissing}");

        // V3.29.14：空闲行显示刚完成那个任务的状态、耗时、压缩率与本批累计节省。
        var doneBatch = new Batch
        {
            MediaKind = MediaKind.Video,
            Settings = new BatchSettings { OutputMode = "external", OutputRoot = outRoot, VideoProfile = "live" }
        };
        var startedUtc = DateTime.UtcNow.AddSeconds(-20);
        doneBatch.Segments.Add(new Segment
        {
            Inputs = { Path.Combine(work, "done.mp4") },
            State = SegmentState.Completed,
            SourceBytes = 1000,
            OutputBytes = 600,
            StartedUtc = startedUtc,
            FinishedUtc = startedUtc.AddSeconds(12),
            FileStatus = "SUCCESS"
        });
        var lastDoneLine = QueueTui.BuildLastDoneLine(doneBatch, DateTime.UtcNow);
        Add("完成显示", "空闲行给出最近完成任务的 状态/耗时/压缩率/本批总节省",
            lastDoneLine.Contains("最近完成") && lastDoneLine.Contains("完成")
            && lastDoneLine.Contains("12s") && lastDoneLine.Contains("压缩率 40%")
            && lastDoneLine.Contains("总节省 400 B"),
            lastDoneLine);
    }

    /// <summary>
    /// 稳定文件判定（V3.25.14）：窗口内多次采样，抓"拷贝中途停顿"；--force-unstable 可以强行收下。
    /// </summary>
    private static void CoreStableChecks(string work)
    {
        var dir = Path.Combine(work, "stable-core");
        Directory.CreateDirectory(dir);
        var mover = new ImportService();
        var options = new ImportOptions
        {
            StableSeconds = 1,
            StableSamples = 3,
            KnownPaths = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        };

        static string MakeGrowing(DirectoryInfo d, string name, int writeMilliseconds)
        {
            var path = Path.Combine(d.FullName, name);
            File.WriteAllBytes(path, new byte[1024]);
            var stop = DateTime.UtcNow.AddMilliseconds(writeMilliseconds);
            Task.Run(() =>
            {
                while (DateTime.UtcNow < stop)
                {
                    try
                    {
                        using var fs = new FileStream(path, FileMode.Append, FileAccess.Write, FileShare.ReadWrite);
                        fs.Write(new byte[256]);
                        fs.Flush();
                    }
                    catch { /* 采样期间被删/被锁都算"不稳定" */ }
                    Thread.Sleep(100);
                }
            });
            return path;
        }

        var growing = MakeGrowing(new DirectoryInfo(dir), "growing.mp4", 1600);

        var strict = mover.Scan(new[] { growing }, options);
        Add("稳定判定", "多次采样抓住仍在写入的文件（不再只比两个点）",
            strict.Candidates.Count == 0
            && strict.Rejected.Any(r => r.Reason == RejectReason.Unstable
                                        && r.Message.Contains("次采样", StringComparison.Ordinal)),
            strict.Rejected.Count == 0 ? "没有拒绝项" : strict.Rejected[0].Message);

        var growingForce = MakeGrowing(new DirectoryInfo(dir), "growing-force.mp4", 4000);
        var forced = mover.Scan(new[] { growingForce }, new ImportOptions
        {
            StableSeconds = 1,
            StableSamples = 3,
            ForceUnstable = true,
            KnownPaths = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        });
        Add("稳定判定", "ForceUnstable 强行收下并单独记账（与正常候选分开）",
            forced.Candidates.Count == 1 && forced.UnstableAccepted.Count == 1
            && forced.Candidates[0].Path.Equals(growingForce, StringComparison.OrdinalIgnoreCase),
            $"候选={forced.Candidates.Count} 强制={forced.UnstableAccepted.Count}");

        var settled = Path.Combine(dir, "settled.mp4");
        File.WriteAllBytes(settled, new byte[2048]);
        File.SetLastWriteTimeUtc(settled, DateTime.UtcNow.AddMinutes(-5));
        var pass = mover.Scan(new[] { settled }, options);
        Add("稳定判定", "已经定下来的文件正常通过（不误判）",
            pass.Candidates.Count == 1 && pass.UnstableAccepted.Count == 0,
            $"候选={pass.Candidates.Count} 拒绝={pass.Rejected.Count}");
    }

    /// <summary>
    /// 派发线程接线：TUI 必须用 QueueTui.CreateService（自带 StartWorker）。
    /// V3.25.10 之前的 TUI 漏了这一步，F5 有提示但队列永远 Idle；自检因为手动调 StartWorker 没抓到。
    /// </summary>
    private static void CoreDispatchWiringCheck(string state, string repoRoot, string logs)
    {
        var plainStore = new QueueStore(Path.Combine(state, "wiring-plain"));
        using var plain = new QueueService(plainStore, repoRoot, logs);
        var plainHasWorker = plain.IsWorkerRunning;

        var tuiStore = new QueueStore(Path.Combine(state, "wiring-tui"));
        using var tui = QueueTui.CreateService(tuiStore, repoRoot, logs);

        Add("队列", "TUI 建的服务自带派发线程（漏掉就是永远 Idle）",
            !plainHasWorker && tui.IsWorkerRunning,
            $"裸服务 worker={plainHasWorker}，TUI 服务 worker={tui.IsWorkerRunning}");
    }

    /// <summary>
    /// 压制门禁：派发前先验输出目录可写，失败时把引擎自己喊的那句话透出来。
    /// V3.25.11 之前 8 个段各起一次 pwsh、各报一次 Access denied，界面上只剩"result.json 缺失"。
    /// </summary>
    private static void CoreGateChecks(string state, string repoRoot, string logs)
    {
        var dir = Path.Combine(state, "gate");
        Directory.CreateDirectory(dir);

        Add("门禁", "可写目录探针通过", QueueService.CanWriteDirectory(dir), dir);

        var blocker = Path.Combine(dir, "not-a-dir");
        File.WriteAllText(blocker, "x");
        var blocked = Path.Combine(blocker, "child");
        Add("门禁", "父路径是文件时探针判为不可写", !QueueService.CanWriteDirectory(blocked), blocked);

        var log = Path.Combine(dir, "engine-fail.log");
        File.WriteAllLines(log, new[]
        {
            "[queue] 启动 Video job=abc",
            "\u001b[31;1mCompress-Video.ps1: 调用“CreateDirectory”时发生异常：“Access to the path 'D:\\x\\_logs' is denied.”\u001b[0m",
            ""
        });
        var tail = EngineRunner.ReadErrorTail(log);
        Add("门禁", "失败原因从引擎日志尾部提取（去 ANSI、跳过 [queue] 行）",
            tail is not null && tail.Contains("Access to the path") && !tail.Contains("[queue]"),
            tail ?? "(null)");

        // Start() 拒绝启动：输出根本落不下去时，段必须留在 Pending，并给一条能照着做的提示。
        var inDir = Path.Combine(state, "gate-in");
        Directory.CreateDirectory(inDir);
        var input = Path.Combine(inDir, "a.mp4");
        File.WriteAllBytes(input, Encoding.UTF8.GetBytes("fbe-selftest gate"));
        var gateStore = new QueueStore(Path.Combine(state, "gate-start"));
        using var gateService = QueueTui.CreateService(gateStore, repoRoot, logs);
        var messages = new List<string>();
        gateService.Message += m => { lock (messages) messages.Add(m); };
        gateService.Add(new[] { input }, new BatchSettings
        {
            OutputMode = "external",
            OutputRoot = blocked,          // 父路径是文件：CreateDirectory 必然失败
            VideoProfile = "live",
            VideoMinGainPercent = 0
        });
        gateService.Start();
        Thread.Sleep(300);
        var stillPending = gateService.CurrentBatch?.Segments.All(s => s.State == SegmentState.Pending) ?? false;
        var gateSaid = false;
        lock (messages) gateSaid = messages.Any(m => m.Contains("不可写") && m.Contains("--out"));
        Add("门禁", "输出目录不可写时 Start 拒绝派发并给出改法",
            stillPending && gateSaid,
            $"段数={gateService.CurrentBatch?.Segments.Count ?? -1} 状态={string.Join(",", gateService.CurrentBatch?.Segments.Select(s => s.State) ?? Array.Empty<SegmentState>())} 批次={gateService.CurrentBatch?.State} / 提示含改法={gateSaid}");

        // 加了文件再换输出方式：批次必须跟着改，否则 F5 永远按入队时的旧设置派发，
        // 用户看到的就是"每种输出方式都不可写"。
        var propIn = Path.Combine(state, "prop-in");
        Directory.CreateDirectory(propIn);
        var propFile = Path.Combine(propIn, "p.mp4");
        File.WriteAllBytes(propFile, Encoding.UTF8.GetBytes("fbe-selftest prop"));
        var propStore = new QueueStore(Path.Combine(state, "prop"));
        using var propService = QueueTui.CreateService(propStore, repoRoot, logs);
        propService.Add(new[] { propFile }, new BatchSettings
        {
            OutputMode = "source",
            VideoProfile = "live",
            VideoMinGainPercent = 0
        });
        var propOut = Path.Combine(state, "prop-out");
        Directory.CreateDirectory(propOut);
        Program.ApplyOverrides(propService, null, propOut, null, null);
        var propBatch = propService.CurrentBatch;
        var propOk = propBatch is not null
                     && string.Equals(propBatch.Settings.OutputMode, "external", StringComparison.OrdinalIgnoreCase)
                     && string.Equals(propBatch.Settings.OutputRoot, Path.GetFullPath(propOut), StringComparison.OrdinalIgnoreCase);
        Add("门禁", "加了文件再改输出方式，未开跑的批次跟着改",
            propOk,
            $"批次 OutputMode={propBatch?.Settings.OutputMode} / root={propBatch?.Settings.OutputRoot}");
    }

    private static void CoreChunkChecks(string state, string repoRoot, string logs, string work, string videoDir)
    {
        Add("分块派发", "默认 ChunkSize = 1（保持每文件一个进程）",
            new BatchSettings().ChunkSize == 1, $"ChunkSize={new BatchSettings().ChunkSize}");

        var store = new QueueStore(Path.Combine(state, "chunk"));
        var runner = new EngineRunner(store, repoRoot, logs);
        var outRoot = Path.Combine(work, "out-chunk-core");
        Directory.CreateDirectory(outRoot);

        var batch = new Batch
        {
            MediaKind = MediaKind.Video,
            Settings = new BatchSettings
            {
                OutputMode = "external",
                OutputRoot = outRoot,
                VideoProfile = "live",
                VideoMinGainPercent = 0
            }
        };
        var s1 = new Segment { Inputs = { Path.Combine(videoDir, "v1.mp4") } };
        var s2 = new Segment { Inputs = { Path.Combine(videoDir, "v2.mkv") } };
        batch.Segments.Add(s1);
        batch.Segments.Add(s2);

        var singleArgs = runner.BuildArguments(batch, new RunGroup { Segments = new[] { s1 } },
            "job-single", "p.json", "r.json", "c.flag");
        Add("分块派发", "单文件分组仍走 -InputPath（不产生列表文件）",
            singleArgs.Contains("-InputPath") && !singleArgs.Contains("-InputListPath"),
            string.Join(" ", singleArgs.Take(8)) + " …");

        var groupArgs = runner.BuildArguments(batch, new RunGroup { Segments = new[] { s1, s2 } },
            "job-chunk", "p.json", "r.json", "c.flag");
        var listIdx = groupArgs.IndexOf("-InputListPath");
        var listPath = listIdx >= 0 && listIdx + 1 < groupArgs.Count ? groupArgs[listIdx + 1] : "";
        var lines = listIdx >= 0 && File.Exists(listPath) ? File.ReadAllLines(listPath) : Array.Empty<string>();
        var bytes = listIdx >= 0 && File.Exists(listPath) ? File.ReadAllBytes(listPath) : Array.Empty<byte>();
        var noBom = bytes.Length < 3 || !(bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF);
        var inJobsDir = listPath.StartsWith(Path.GetFullPath(store.JobsDir), StringComparison.OrdinalIgnoreCase);
        Add("分块派发", "多文件分组改用 -InputListPath（列表落在队列 jobs 目录、UTF-8 无 BOM）",
            listIdx >= 0 && lines.Length == 2 && noBom && inJobsDir && !groupArgs.Contains("-InputPath"),
            $"列表 {lines.Length} 行 / BOM={!noBom} / 在 jobs 目录={inJobsDir}");
    }

    // ---------------- Intake 拆分与模型克隆（V3.29.58，ARCHITECTURE §4.2） ----------------

    /// <summary>
    /// §4.2 把 <c>QueueService</c> 按职责拆 partial 时配的两件事：拆完还是同一个类型（拆文件不拆语义）、
    /// 以及 <c>Segment</c> / <c>BatchSettings</c> / <c>Batch</c> 的每个可写属性都被对应 Clone 覆盖。
    /// 后者是"漏一个不报错、只在界面上显示错值"的那类缺陷——注释里写了三遍"新增字段要补 Clone"，
    /// 靠人记不住，这里用反射逐个属性改一遍再比。
    /// </summary>
    private static void CoreIntakeChecks()
    {
        // 只拆文件：Add / ApplyAddLocked 仍在 QueueService 上（partial 合并后是同一个类型），
        // 并且没有为了拆分另立一个 Intake 类型把状态掰成两半。
        var type = typeof(QueueService);
        var applyAdd = type.GetMethod("ApplyAddLocked", BindingFlags.Instance | BindingFlags.NonPublic);
        var knownPaths = type.GetMethod("KnownPathsLocked", BindingFlags.Instance | BindingFlags.NonPublic);
        var strayIntake = type.Assembly.GetTypes().Any(t => t.Name is "Intake" or "QueueIntake" or "IntakeService");
        Add("Intake 拆分", "拆 partial 后仍是同一个 QueueService：Add / ApplyAddLocked / KnownPathsLocked 都在它上面，没有另立 Intake 类型",
            typeof(QueueService).GetMethod("Add") is not null && applyAdd is not null && knownPaths is not null
            && !strayIntake && type.IsSealed && !type.IsAbstract,
            $"Add={(type.GetMethod("Add") is not null)} ApplyAddLocked={(applyAdd is not null)} KnownPathsLocked={(knownPaths is not null)} 多余的 Intake 类型={strayIntake}");

        // 每个拒绝理由都要有中文文案：漏一个只会在"没有可入队的文件"里冒出英文枚举名。
        var missingLabels = Enum.GetValues<RejectReason>()
            .Where(reason => QueueService.ReasonLabel(reason) == reason.ToString())
            .Select(reason => reason.ToString())
            .ToList();
        Add("Intake 拆分", "每个 RejectReason 都有中文文案（不会把枚举名漏给用户）",
            missingLabels.Count == 0,
            missingLabels.Count == 0
                ? $"{Enum.GetValues<RejectReason>().Length} 个理由全部有文案"
                : $"缺文案：{string.Join(", ", missingLabels)}");

        // Clone 覆盖：把每个可写属性都改成探测值，再克隆，逐个对比。
        var segment = new Segment { Id = "seg-probe", Inputs = { @"D:\probe\a.mkv" } };
        MutateAllWritable(segment, "seg");
        var segmentMiss = FirstPropertyNotCopied(segment, segment.Clone(), "Segment");
        Add("模型克隆", "Segment.Clone 覆盖每个可写属性（Inputs 还是独立列表，不是共用同一个 List）",
            segmentMiss is null && !ReferenceEquals(segment.Inputs, segment.Clone().Inputs),
            segmentMiss ?? "全部属性都被复制");

        var settings = new BatchSettings();
        MutateAllWritable(settings, "set");
        var settingsMiss = FirstPropertyNotCopied(settings, settings.Clone(), "BatchSettings");
        Add("模型克隆", "BatchSettings.Clone 覆盖每个可写属性（含 OutputRoots 字典是副本）",
            settingsMiss is null && !ReferenceEquals(settings.OutputRoots, settings.Clone().OutputRoots),
            settingsMiss ?? "全部属性都被复制");

        var batch = new Batch { Id = "batch-probe" };
        batch.Segments.Add(new Segment { Id = "inner", Inputs = { @"D:\probe\b.mp4" } });
        MutateAllWritable(batch, "batch");
        var batchClone = batch.DeepClone();
        var batchMiss = FirstPropertyNotCopied(batch, batchClone, "Batch");
        Add("模型克隆", "Batch.DeepClone 覆盖每个可写属性，且 Settings 与 Segments 都是深拷贝",
            batchMiss is null
            && !ReferenceEquals(batch.Settings, batchClone.Settings)
            && !ReferenceEquals(batch.Segments, batchClone.Segments)
            && batch.Segments.Count == batchClone.Segments.Count
            && !ReferenceEquals(batch.Segments[0], batchClone.Segments[0]),
            batchMiss ?? "全部属性都被复制，嵌套设置与段都是新对象");
    }

    // ---------------- 设置块与默认值同步（V3.29.62，ARCHITECTURE §4.2 第二行） ----------------

    /// <summary>
    /// <c>QueueService.Settings.cs</c> 拆出来之后要钉住的两类东西：
    /// 一是"默认值改了对未开跑批次生效"必须是**整表**生效（以前手写字段，漏了四个）；
    /// 二是那三个例外不能被整表搬移冲掉（输出未选时不许覆盖、镜像根按本批次重算、
    /// 已开跑的批次一律不许动）。漏一处都不报错，只在界面上表现为"改了没用"或"位置丢了"。
    /// </summary>
    private static void CoreSettingsChecks(string state, string repoRoot, string logs, string videoDir)
    {
        var batchRoot = Path.Combine(state, "settings-batch");
        using var service = new QueueService(new QueueStore(batchRoot), repoRoot, logs);

        var outDir = Path.Combine(state, "settings-out");
        Directory.CreateDirectory(outDir);
        var added = service.Add(new[] { Path.Combine(videoDir, "v1.mp4") }, new BatchSettings
        {
            OutputMode = "external",
            OutputRoot = outDir
        });
        if (!added.BatchCreated || service.CurrentBatch is null)
        {
            Add("设置同步", "能建出一个未开跑的视频批次（后续断言的载体）", false,
                $"BatchCreated={added.BatchCreated} 批次={(service.CurrentBatch is null ? "无" : "有")}");
            return;
        }

        // 1) 整表同步：把默认值的每个属性都改成探测值，再调一次空的 UpdateDefaults。
        var defaults = service.Defaults;
        MutateAllWritable(defaults, "defaults");
        service.UpdateDefaults(_ => { });

        var batchSettings = service.CurrentBatch!.Settings;
        var missed = new List<string>();
        foreach (var prop in typeof(BatchSettings).GetProperties(BindingFlags.Public | BindingFlags.Instance))
        {
            if (!prop.CanRead || prop.GetIndexParameters().Length > 0) continue;
            // 镜像根是例外：它按该批次自己的输入重算，不从默认值搬（空值会毁掉镜像布局）。
            if (prop.Name == nameof(BatchSettings.MirrorRoot)) continue;

            var mine = prop.GetValue(defaults);
            var copy = prop.GetValue(batchSettings);
            if (prop.PropertyType == typeof(Dictionary<string, string>))
            {
                var left = (Dictionary<string, string>)mine!;
                var right = (Dictionary<string, string>)copy!;
                if (ReferenceEquals(left, right)
                    || left.Count != right.Count
                    || left.Any(kv => !right.TryGetValue(kv.Key, out var v) || v != kv.Value))
                {
                    missed.Add(prop.Name);
                }
                continue;
            }
            if (!Equals(mine, copy)) missed.Add(prop.Name);
        }
        Add("设置同步", "未开跑批次跟随默认值的每个属性（整表同步，不靠手写字段）",
            missed.Count == 0,
            missed.Count == 0 ? "全部属性一致（OutputRoots 是副本）" : $"没跟上：{string.Join(", ", missed)}");

        // 2) 输出方式为空（刚换过模式、还没重新选）时不许覆盖已建批次的位置。
        var keepMode = batchSettings.OutputMode;
        var keepRoot = batchSettings.OutputRoot;
        service.UpdateDefaults(d => OutputSettings.Clear(d));
        Add("设置同步", "输出方式未选时不覆盖已建批次的输出方式/输出根",
            batchSettings.OutputMode == keepMode && batchSettings.OutputRoot == keepRoot,
            $"mode={batchSettings.OutputMode}（应 {keepMode}）root={batchSettings.OutputRoot}（应 {keepRoot}）");

        // 3) 按类型记忆表是深拷：批次那一份改了不许回头改默认值。
        service.UpdateDefaults(d => OutputSettings.UseExternal(d, outDir));
        var defaultsBefore = service.Defaults.OutputRoots.Count;
        batchSettings.OutputRoots["probe-only-in-batch"] = "x";
        Add("设置同步", "默认值与批次的 OutputRoots 是两份（改批次不动默认值）",
            service.Defaults.OutputRoots.Count == defaultsBefore
            && !service.Defaults.OutputRoots.ContainsKey("probe-only-in-batch"),
            $"默认值 {service.Defaults.OutputRoots.Count} 项（改前 {defaultsBefore}），默认值里含探针键={service.Defaults.OutputRoots.ContainsKey("probe-only-in-batch")}");

        // 4) 已有终态段 = 这一批早就派发过了：默认值再怎么改都不许碰它。
        batchSettings.VideoCoverPolicy = "keep";
        service.CurrentBatch!.Segments[0].State = SegmentState.Completed;
        service.UpdateDefaults(d => d.VideoCoverPolicy = "embed");
        var frozen = batchSettings.VideoCoverPolicy;
        service.CurrentBatch!.Segments[0].State = SegmentState.Pending;
        Add("设置同步", "批次里有终态段后默认值不再改它（入队即锁定）",
            frozen == "keep", $"coverPolicy={frozen}（应为 keep）");
    }

    /// <summary>把每个可写属性改成"肯定不是默认值"的探测值（按类型造，造不出来就跳过）。</summary>
    private static void MutateAllWritable(object target, string tag)
    {
        foreach (var prop in target.GetType().GetProperties(BindingFlags.Public | BindingFlags.Instance))
        {
            if (!prop.CanWrite || prop.GetIndexParameters().Length > 0) continue;
            var current = prop.CanRead ? prop.GetValue(target) : null;
            var probe = ProbeValue(prop.PropertyType, tag, current);
            try { prop.SetValue(target, probe); } catch { /* init/只读接缝：跳过，对比阶段会暴露 */ }
        }
    }

    private static object? ProbeValue(Type type, string tag, object? current)
    {
        if (type == typeof(string)) return "probe-" + tag + "-" + Guid.NewGuid().ToString("N")[..4];
        if (type == typeof(int) || type == typeof(int?)) return 4242;
        if (type == typeof(long) || type == typeof(long?)) return 4242L;
        if (type == typeof(double) || type == typeof(double?)) return 42.5;
        if (type == typeof(bool)) return current is true ? false : true;
        var stamp = new DateTime(2020, 1, 2, 3, 4, 5, DateTimeKind.Utc);
        if (type == typeof(DateTime) || type == typeof(DateTime?)) return stamp;
        if (type == typeof(TimeSpan) || type == typeof(TimeSpan?)) return TimeSpan.FromSeconds(42);
        if (type.IsEnum)
        {
            var currentText = current?.ToString();
            foreach (var value in Enum.GetValues(type))
            {
                if (value.ToString() != currentText) return value;
            }
            return current;
        }
        if (type == typeof(List<string>)) return new List<string> { "probe-a", "probe-b" };
        if (type == typeof(Dictionary<string, string>))
            return new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase) { ["probe"] = "1" };
        if (type == typeof(BatchSettings)) return new BatchSettings { Mode = "probe-mode" };
        if (type == typeof(List<Segment>))
            return new List<Segment> { new() { Id = "probe-seg", Inputs = { @"D:\probe\c.mkv" } } };
        return current;
    }

    /// <summary>返回第一个"原对象改了、副本没跟上"的属性；全部覆盖时返回 null。</summary>
    private static string? FirstPropertyNotCopied(object original, object clone, string path)
    {
        foreach (var prop in original.GetType().GetProperties(BindingFlags.Public | BindingFlags.Instance))
        {
            if (!prop.CanRead || prop.GetIndexParameters().Length > 0) continue;
            var mine = prop.GetValue(original);
            var copy = prop.GetValue(clone);
            var label = path + "." + prop.Name;
            if (mine is null && copy is null) continue;
            if (mine is null || copy is null) return $"{label}：一边是 null（原 {mine ?? "null"} / 副本 {copy ?? "null"}）";

            if (prop.PropertyType == typeof(List<Segment>))
            {
                var left = (List<Segment>)mine;
                var right = (List<Segment>)copy;
                if (ReferenceEquals(left, right)) return $"{label}：列表共用同一对象";
                if (left.Count != right.Count) return $"{label}：长度 {left.Count} → {right.Count}";
                for (var i = 0; i < left.Count; i++)
                {
                    if (ReferenceEquals(left[i], right[i])) return $"{label}[{i}]：段共用同一对象";
                    var inner = FirstPropertyNotCopied(left[i], right[i], $"{label}[{i}]");
                    if (inner is not null) return inner;
                }
                continue;
            }

            if (prop.PropertyType == typeof(BatchSettings))
            {
                if (ReferenceEquals(mine, copy)) return $"{label}：设置共用同一对象";
                var inner = FirstPropertyNotCopied(mine, copy, label);
                if (inner is not null) return inner;
                continue;
            }

            if (prop.PropertyType == typeof(List<string>))
            {
                var left = (List<string>)mine;
                var right = (List<string>)copy;
                if (ReferenceEquals(left, right)) return $"{label}：列表共用同一对象";
                if (!left.SequenceEqual(right, StringComparer.Ordinal))
                    return $"{label}：[{string.Join(" | ", left)}] → [{string.Join(" | ", right)}]";
                continue;
            }

            if (prop.PropertyType == typeof(Dictionary<string, string>))
            {
                var left = (Dictionary<string, string>)mine;
                var right = (Dictionary<string, string>)copy;
                if (ReferenceEquals(left, right)) return $"{label}：字典共用同一对象";
                if (left.Count != right.Count) return $"{label}：条目 {left.Count} → {right.Count}";
                foreach (var pair in left)
                {
                    if (!right.TryGetValue(pair.Key, out var value) || value != pair.Value)
                        return $"{label}：键 {pair.Key} 没复制过去";
                }
                continue;
            }

            if (!Equals(mine, copy)) return $"{label}：原 {mine} / 副本 {copy}";
        }
        return null;
    }

    // ---------------- 路径列表入口（V3.29.57，ARCHITECTURE §4.4） ----------------

    /// <summary>
    /// `--list` / `--stdin`：Everything 与"发送到"菜单一次拖几百个文件时，命令行会撞
    /// CreateProcess 的 32767 字符上限；改成从文件或管道读，每行一个路径。
    /// </summary>
    private static void CorePathListChecks(string work, string repoRoot)
    {
        // 文件的形状按 Everything"复制完整路径"来：一行一个、不加引号，路径里可以有空格。
        // 空行与 # 开头的行跳过（手写清单时常用它写注释）。
        var listFile = Path.Combine(work, "paths.txt");
        File.WriteAllLines(listFile, new[]
        {
            @"D:\素材 库\第一 集.mkv",
            "",
            "# 这一行是注释，不该进队列",
            @"D:\in\第二集.mkv",
            "  ",
            @"D:\in\带[方括号] 的 名字.mp4"
        }, new UTF8Encoding(false));

        var parsed = Program.Parse(new[] { "add", "--list", listFile, "--here" });
        // 关键不是"数对了"，而是这些路径要能整段穿过后面的拆分层（拖拽粘贴那条通道还要按空格拆）。
        var expanded = parsed.Paths.SelectMany(MediaKinds.SplitInputLine).ToList();
        Add("路径列表", "--list：每行一个路径，空行与 # 注释跳过，带空格/方括号的路径原样保留",
            parsed.Error is null && parsed.Command == "add" && expanded.Count == 3
            && expanded[0] == @"D:\素材 库\第一 集.mkv"
            && expanded[2] == @"D:\in\带[方括号] 的 名字.mp4",
            $"命令={parsed.Command} 拆分后={expanded.Count} 首个={expanded.FirstOrDefault()} 错误={parsed.Error ?? "无"}");

        var fromStdin = Program.ReadPathLines(new StringReader("D:\\a.mkv\r\n\r\n# 注释\r\nD:\\b c.mp4\r\n"));
        Add("路径列表", "--stdin：同一个读取口径（换行统一、注释与空行跳过）",
            fromStdin.Count == 2 && fromStdin[1].EndsWith("b c.mp4", StringComparison.Ordinal),
            $"读到 {fromStdin.Count} 条：{string.Join(" | ", fromStdin)}");

        // 5000 条是 §6-B 的验收口径：不能让"路径太多"变成静默截断。
        var bigFile = Path.Combine(work, "paths-5000.txt");
        File.WriteAllLines(bigFile, Enumerable.Range(0, 5000).Select(i => $@"D:\in\{i:D4}.mkv"), new UTF8Encoding(false));
        var big = Program.Parse(new[] { "add", "--list", bigFile, "--here" });
        var bigExpanded = big.Paths.SelectMany(MediaKinds.SplitInputLine).ToList();
        Add("路径列表", "5000 个路径：一条不少地进队列（不截断、不吞行）",
            big.Error is null && bigExpanded.Count == 5000
            && bigExpanded[4999] == @"D:\in\4999.mkv",
            $"路径={bigExpanded.Count} 末尾={bigExpanded.LastOrDefault()} 错误={big.Error ?? "无"}");

        var missing = Program.Parse(new[] { "add", "--list", Path.Combine(work, "不存在.txt"), "--here" });
        Add("路径列表", "--list 文件不存在：用法错退出（2），并说明是哪个文件",
            missing.Error is not null && missing.Error.Contains("不存在.txt"),
            $"错误={missing.Error ?? "无"}");

        // fbe-queue-add.cmd："发送到"菜单的入口。没参数时不能把 exe 当 TUI 拉起来（看着像卡住），
        // 要给用法并退出 2；这里只验这一条，真拖文件需要交互。
        // 这个 .cmd 是跟着 exe 走的分发件：安装目录里就摆在 exe 旁边，开发时在仓库根。
        // 所以先看 exe 目录，再退回 repoRoot——-Bundle 安装的 repoRoot 是 <exe>\engine，
        // 那里只放引擎，没有这个 .cmd（V3.29.61 打随包时就是在这里红的）。
        var cmdCandidates = new[]
        {
            Path.Combine(AppContext.BaseDirectory, "fbe-queue-add.cmd"),
            Path.Combine(repoRoot, "fbe-queue-add.cmd")
        };
        var repoCmd = cmdCandidates.FirstOrDefault(File.Exists) ?? cmdCandidates[0];
        var rc = -1;
        var output = "";
        if (OperatingSystem.IsWindows() && File.Exists(repoCmd))
        {
            var psi = new System.Diagnostics.ProcessStartInfo("cmd.exe", $"/c \"\"{repoCmd}\"\"")
            {
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                StandardOutputEncoding = new UTF8Encoding(false),
                UseShellExecute = false,
                CreateNoWindow = true
            };
            using var proc = System.Diagnostics.Process.Start(psi)!;
            output = proc.StandardOutput.ReadToEnd();
            proc.WaitForExit(10000);
            rc = proc.ExitCode;
        }
        Add("路径列表", "fbe-queue-add.cmd 无参数：给用法并退出 2，不拉起 TUI",
            !OperatingSystem.IsWindows() || (File.Exists(repoCmd) && rc == 2 && output.Contains("Usage")),
            $"脚本={repoCmd} 退出码={rc} 输出={(output.Length > 40 ? output[..40] + "…" : output)}");
    }

    // ---------------- IPC v1 信封（V3.29.56，ARCHITECTURE §4.3） ----------------

    /// <summary>
    /// 信封层：hello / status / add 三个 op、未知版本与未知 op 的拒绝、旧格式兼容、以及
    /// <c>--manifest-dir</c> 能跟着信封过来。全部走服务端的 HandleLine（不起界面、不连管道）。
    /// </summary>
    private static void CorePipeV1Checks(string state, string repoRoot, string logs, string work, string videoDir)
    {
        var pipeState = Path.Combine(state, "pipe-v1");
        var store = new QueueStore(pipeState);
        using var service = QueueTui.CreateService(store, repoRoot, logs);
        var ct = CancellationToken.None;

        string? Call(object payload) =>
            QueueTui.HandlePipeLineForSelfTest(service, JsonSerializer.Serialize(payload, Program.PipeJson), ct);

        // hello：回协议版本与两边包版本（§4.6 的 hello 回包），客户端不必自己读 VERSION.txt。
        var helloLine = Call(new PipeProtocol.Envelope(PipeProtocol.Version, "h1", "hello", null));
        PipeProtocol.Reply? hello = null;
        try { hello = helloLine is null ? null : JsonSerializer.Deserialize<PipeProtocol.Reply>(helloLine, Program.PipeJson); }
        catch (JsonException) { }
        Add("IPC v1", "hello：回 v1 信封、队列版本、引擎版本与包版本等级",
            hello is { Ok: true, Op: "hello", V: PipeProtocol.Version }
            && hello.Data?.ContainsKey("queueVersion") == true
            && hello.Data.ContainsKey("engineVersion")
            && hello.Data.ContainsKey("packLevel"),
            $"op={hello?.Op} code={hello?.Code} data={string.Join(",", hello?.Data?.Keys.Select(k => k) ?? Enumerable.Empty<string>())}");

        // status：只在内存里的状态（暂停 / 类型锁 / 当前批次计数）能拿到，CLI 不必等快照落盘。
        var statusLine = Call(new PipeProtocol.Envelope(PipeProtocol.Version, "s1", "status", null));
        PipeProtocol.Reply? status = null;
        try { status = statusLine is null ? null : JsonSerializer.Deserialize<PipeProtocol.Reply>(statusLine, Program.PipeJson); }
        catch (JsonException) { }
        Add("IPC v1", "status：回暂停/类型锁/当前批次计数",
            status is { Ok: true, Op: "status" }
            && status.Data?.ContainsKey("paused") == true
            && status.Data.ContainsKey("locked"),
            $"op={status?.Op} code={status?.Code} data={string.Join(",", status?.Data?.Keys.Select(k => k) ?? Enumerable.Empty<string>())}");

        // 未知主版本：不猜语义，直接 version-unsupported（退出码 2）。
        var futureLine = Call(new PipeProtocol.Envelope(PipeProtocol.Version + 1, "f1", "add", null));
        PipeProtocol.Reply? future = null;
        try { future = futureLine is null ? null : JsonSerializer.Deserialize<PipeProtocol.Reply>(futureLine, Program.PipeJson); }
        catch (JsonException) { }
        Add("IPC v1", "未知协议版本：回 version-unsupported，不当成 add 硬解",
            future is { Ok: false, Code: "version-unsupported" } && PipeProtocol.ExitCodeFor(future) == 2,
            $"code={future?.Code} 退出码={(future is null ? "-" : PipeProtocol.ExitCodeFor(future))}");

        var unknownOpLine = Call(new PipeProtocol.Envelope(PipeProtocol.Version, "u1", "drop", null));
        PipeProtocol.Reply? unknownOp = null;
        try { unknownOp = unknownOpLine is null ? null : JsonSerializer.Deserialize<PipeProtocol.Reply>(unknownOpLine, Program.PipeJson); }
        catch (JsonException) { }
        Add("IPC v1", "未知 op：回 bad-request 并列出可用操作",
            unknownOp is { Ok: false, Code: "bad-request" } && (unknownOp.Message?.Contains("hello") ?? false),
            $"code={unknownOp?.Code} 消息={unknownOp?.Message}");

        // 旧格式（V3.29.55 及更早的裸 QueueAddRequest）仍要回旧结构：旧 CLI 不认信封，
        // 若这里回 v1 结构，它会读到 success=false → 把成功入队报成失败。
        var legacyLine = QueueTui.HandlePipeLineForSelfTest(service,
            JsonSerializer.Serialize(new Program.QueueAddRequest(Array.Empty<string>(), null, null, null, null,
                false, null, null, false, false), Program.PipeJson), ct);
        var legacyHasV = false;
        var legacyHasSuccess = false;
        try
        {
            using var doc = JsonDocument.Parse(legacyLine ?? "{}");
            legacyHasV = doc.RootElement.TryGetProperty("v", out _);
            legacyHasSuccess = doc.RootElement.TryGetProperty("success", out _);
        }
        catch (JsonException) { }
        Add("IPC v1", "旧格式请求回旧结构（不带 v、带 success），旧 CLI 不会把成功读成失败",
            legacyLine is not null && !legacyHasV && legacyHasSuccess,
            $"回执带 v={legacyHasV} success={legacyHasSuccess}");

        // --manifest-dir 现在跟着信封过来：服务端在车道里切主目录再入队（V3.29.53 那时有实例在跑会直接拒）。
        var manifestDir = Path.Combine(work, "pipe-v1-manifests");
        var addLine = Call(new PipeProtocol.Envelope(PipeProtocol.Version, "a1", "add",
            new Program.QueueAddRequest(new[] { videoDir }, "video", null, "source", null,
                false, null, null, false, false, manifestDir)));
        PipeProtocol.Reply? add = null;
        try { add = addLine is null ? null : JsonSerializer.Deserialize<PipeProtocol.Reply>(addLine, Program.PipeJson); }
        catch (JsonException) { }
        var snapshotManifest = service.ViewSnapshot();
        var manifestApplied = string.Equals(store.Load().ManifestDirectory, Path.GetFullPath(manifestDir),
            StringComparison.OrdinalIgnoreCase);
        Add("IPC v1", "add 带 --manifest-dir：服务端切主目录再入队，快照里记的是新目录",
            add is { Ok: true } && manifestApplied,
            $"回执 ok={add?.Ok} code={add?.Code}；快照主目录={store.Load().ManifestDirectory}");

        // 真管道（不只是 HandleLine）：4 个监听实例 + add 串行车道。两个并发 add 都必须拿到回执，
        // 不能像以前那样"第二个连不上、报没有实例"。
        var realState = Path.Combine(state, "pipe-v1-real");
        Directory.CreateDirectory(realState);
        var realStore = new QueueStore(realState);
        using var realService = QueueTui.CreateService(realStore, repoRoot, logs);
        using var realCts = new CancellationTokenSource();
        var serverTask = QueueTui.StartPipeServerForSelfTest(realService, Program.PipeNameFor(realState), realCts.Token);
        PipeProtocol.Reply? helloReal = null;
        var listenWatch = System.Diagnostics.Stopwatch.StartNew();
        while (listenWatch.ElapsedMilliseconds < 5000 && helloReal is null)
        {
            helloReal = Program.PipeCall(realState, "hello", null, 800);
            if (helloReal is null) Thread.Sleep(120);
        }

        Program.QueueAddRequest RealRequest() => new(new[] { videoDir }, "video", null, "source", null,
            false, null, null, false, false);

        var addA = Task.Run(() => Program.TrySendToRunningInstance(realState, RealRequest()));
        var addB = Task.Run(() => Program.TrySendToRunningInstance(realState, RealRequest()));
        var bothDone = Task.WaitAll(new Task[] { addA, addB }, 20000);
        var replyA = bothDone ? addA.Result : null;
        var replyB = bothDone ? addB.Result : null;

        realCts.Cancel();
        try { serverTask.Wait(TimeSpan.FromSeconds(5)); } catch { /* 关停期间中断是正常的 */ }

        Add("IPC v1", "真实管道：hello 有回执；两个并发 add 都拿到回执（4 实例 + 串行车道）",
            helloReal is { Ok: true, Op: "hello" }
            && replyA is not null && replyA.Ok
            && replyB is not null && replyB.Ok,
            $"hello={(helloReal?.Op ?? "无")} addA={(replyA?.Code ?? "无")} addB={(replyB?.Code ?? "无")} 用时={listenWatch.ElapsedMilliseconds}ms");
    }

    // ---------------- 包版本偏差（V3.29.55，ARCHITECTURE §4.6） ----------------

    /// <summary>
    /// 队列包与引擎包（仓库 VERSION.txt）的比对规则：同代放行、次版本只警告、主版本拒绝派发、
    /// 读不到不阻断。最后一条用假引擎验"拒绝"发生在真的起进程之前——不能等引擎跑完再看结果。
    /// </summary>
    private static void CorePackVersionChecks(string state, string repoRoot, string logs, string work, string videoDir)
    {
        var repo = Path.Combine(state, "pack-version-repo");
        Directory.CreateDirectory(repo);

        void WriteVersion(string text) =>
            File.WriteAllText(Path.Combine(repo, "VERSION.txt"),
                "Package: FFmpeg Multi-Resolution Batch Encoding Kit" + Environment.NewLine +
                "Package version: " + text + Environment.NewLine, new UTF8Encoding(false));

        // 同代：补丁号不同也算一致——同一代的补丁不改机器接口，不必每打一个补丁就提示。
        WriteVersion("3.29.9");
        var same = PackVersion.Compare(repo, "V3.29.55");
        Add("包版本", "同一代（主次版本相同、补丁不同）：Ok 且不阻断",
            same.Level == PackVersionLevel.Ok && !same.BlocksDispatch && same.RepoVersion == "3.29.9",
            $"等级={same.Level} 读到的引擎版本={same.RepoVersion ?? "(空)"}");

        WriteVersion("3.30.0");
        var minor = PackVersion.Compare(repo, "V3.29.55");
        Add("包版本", "次版本不同：Warn 且照常派发，原因说得清",
            minor.Level == PackVersionLevel.Warn && !minor.BlocksDispatch && minor.Message.Contains("次版本"),
            $"等级={minor.Level} 消息={minor.Message}");

        WriteVersion("4.0.0");
        var major = PackVersion.Compare(repo, "V3.29.55");
        Add("包版本", "主版本不同：Block 且原因里点名两边",
            major.Level == PackVersionLevel.Block && major.BlocksDispatch
            && major.Message.Contains("主版本") && major.Message.Contains("V3.29.55") && major.Message.Contains("V4.0.0"),
            $"等级={major.Level} 消息={major.Message}");

        // 读不到版本（新装的开发树、或 VERSION.txt 被删）：不阻断，但必须说"没比对成"，
        // 不能静默当成"同代"——那等于假装检查过。
        // 用"另建一个空仓库目录"造这个场景，不靠 File.Delete：受管环境里 DeleteFile 会返回成功而文件仍在
        // （同 ProbeDeleteWorks 那条注释），拿"删了还在"去判会把它记成缺陷。
        var missingRepo = Path.Combine(state, "pack-version-repo-missing");
        Directory.CreateDirectory(missingRepo);
        var unknown = PackVersion.Compare(missingRepo, "dev");
        Add("包版本", "读不到版本（无 VERSION.txt / dev 构建）：Unknown 且不阻断",
            unknown.Level == PackVersionLevel.Unknown && !unknown.BlocksDispatch && unknown.RepoVersion is null,
            $"等级={unknown.Level} 消息={unknown.Message}");

        // 拒绝必须发生在起进程之前：假引擎一旦被派发就会写 marker 文件，marker 存在即说明没拦住。
        var marker = Path.Combine(work, "pack-block-marker.txt");
        var blocker = Path.Combine(work, "fake-engine-pack-block.ps1");
        File.WriteAllText(blocker,
            "Set-Content -LiteralPath '" + marker + "' -Value 'ran' -Encoding utf8NoBOM" + Environment.NewLine +
            "exit 0" + Environment.NewLine,
            new UTF8Encoding(false));

        var blockStore = new QueueStore(Path.Combine(state, "pack-block"));
        using (var service = QueueTui.CreateService(blockStore, repoRoot, logs))
        {
            service.Runner.ScriptResolver = _ => blocker;
            service.Runner.PackVersion = major;
            service.Add(new[] { Path.Combine(videoDir, "v1.mp4") }, new BatchSettings
            {
                OutputMode = "source",
                VideoProfile = "live",
                VideoMinGainPercent = 0
            });
            service.Start();
            WaitForIdle(service, TimeSpan.FromSeconds(30));
            var seg = service.SegmentsSnapshot().FirstOrDefault();
            Add("包版本", "主版本不同：段在起进程之前就被拒（假引擎没有运行痕迹）",
                seg?.State == SegmentState.Failed
                && !File.Exists(marker)
                && (seg.Message?.Contains("主版本") ?? false),
                $"状态={seg?.State.ToString() ?? "(无)"} 引擎已运行={File.Exists(marker)} 消息={seg?.Message}");
        }
    }

    // ---------------- 引擎契约（V3.29.54，ARCHITECTURE §4.6） ----------------

    /// <summary>
    /// 引擎 result / progress 的契约头（schemaVersion + engine）怎么判：当前版入账、缺字段按 v0 兼容、
    /// 主版本过高或 engine 对不上则整组不入账。这里只喂值，不造引擎进程；"引擎真的写了这两行"
    /// 由 --engines 的 EngineChecks 在真实产物上验。
    /// </summary>
    private static void CoreContractChecks(string state, string repoRoot, string logs, string work, string videoDir)
    {
        var current = EngineContract.Inspect(EngineContract.SupportedSchemaVersion, "video", MediaKind.Video);
        Add("引擎契约", "schemaVersion=1 且 engine 与组类型一致：结果入账",
            current.Ok && !current.Legacy && current.Reason is null,
            $"ok={current.Ok} legacy={current.Legacy} 原因={current.Reason ?? "(无)"}");

        // V3.29.53 及更早的引擎一个字段都没有。队列升级不能把它们的每一批判失败——
        // 那是"升级当天整库续跑全红"，比不检查更糟。
        var legacy = EngineContract.Inspect(null, null, MediaKind.Audio);
        Add("引擎契约", "缺 schemaVersion（V3.29.53 及更早的引擎）：按 v0 兼容且标 legacy",
            legacy.Ok && legacy.Legacy,
            $"ok={legacy.Ok} legacy={legacy.Legacy}");

        var tooNew = EngineContract.SupportedSchemaVersion + 1;
        var future = EngineContract.Inspect(tooNew, "image", MediaKind.Image);
        Add("引擎契约", "schemaVersion 高于支持：拒绝入账，原因里带两边版本",
            !future.Ok && !future.Legacy
            && future.Reason is not null
            && future.Reason.Contains($"schemaVersion={tooNew}")
            && future.Reason.Contains(EngineContract.SupportedSchemaVersion.ToString()),
            $"ok={future.Ok} 原因={future.Reason ?? "(空)"}");

        var wrongEngine = EngineContract.Inspect(1, "audio", MediaKind.Video);
        Add("引擎契约", "engine 与组类型不符：拒绝入账（脚本选错 / 结果被换过）",
            !wrongEngine.Ok && wrongEngine.Reason is not null && wrongEngine.Reason.Contains("audio"),
            $"ok={wrongEngine.Ok} 原因={wrongEngine.Reason ?? "(空)"}");

        // V3.29.123（报告 3.3）：带 schemaVersion 但缺 engine 的结果以前会从检查下面漏过去。
        var missingEngine = EngineContract.Inspect(EngineContract.SupportedSchemaVersion, null, MediaKind.Video);
        Add("引擎契约", "有 schemaVersion 但缺 engine：拒绝入账（协议错误，不按 legacy 放行）",
            !missingEngine.Ok && !missingEngine.Legacy
            && missingEngine.Reason is not null
            && missingEngine.Reason.Contains("engine"),
            $"ok={missingEngine.Ok} legacy={missingEngine.Legacy} 原因={missingEngine.Reason ?? "(空)"}");

        var blankEngine = EngineContract.Inspect(EngineContract.SupportedSchemaVersion, "   ", MediaKind.Image);
        Add("引擎契约", "有 schemaVersion 但 engine 为空白：拒绝入账",
            !blankEngine.Ok && !blankEngine.Legacy
            && blankEngine.Reason is not null
            && blankEngine.Reason.Contains("engine"),
            $"ok={blankEngine.Ok} legacy={blankEngine.Legacy} 原因={blankEngine.Reason ?? "(空)"}");

        // 判定层的作用点：哪怕 result 里 files[] 写着 SUCCESS，契约不兼容也必须判失败——
        // 一份自己认不得的结果被当成"完成"，下次续跑就会按不可信的产物跳过。
        var rejected = new Segment { Inputs = { Path.Combine(state, "contract", "a.mp4") } };
        var rejectedGroup = new RunGroup
        {
            Segments = new[] { rejected },
            Id = "contract-rejected"
        };
        QueueService.ApplyGroupOutcomeLocked(rejectedGroup, new EngineOutcome
        {
            ExitCode = 0,
            Status = "success",
            Files = new[] { new EngineFileResult { Path = rejected.Inputs[0], Status = "SUCCESS" } },
            ContractError = $"引擎契约 schemaVersion={tooNew} 高于本程序支持的 1",
            ContractSchemaVersion = tooNew
        });
        Add("引擎契约", "契约不兼容：files[] 里的 SUCCESS 不被采信，段判失败并写原因",
            rejected.State == SegmentState.Failed
            && (rejected.Message?.Contains("契约不兼容") ?? false)
            && rejected.FailureReason is not null,
            $"状态={rejected.State} 消息={rejected.Message}");

        // 对照：同一份 files[]，只是契约头兼容（v0 legacy），就该照常判完成。
        var accepted = new Segment { Inputs = { Path.Combine(state, "contract", "b.mp4") } };
        var acceptedGroup = new RunGroup
        {
            Segments = new[] { accepted },
            Id = "contract-legacy"
        };
        QueueService.ApplyGroupOutcomeLocked(acceptedGroup, new EngineOutcome
        {
            ExitCode = 0,
            Status = "success",
            Files = new[] { new EngineFileResult { Path = accepted.Inputs[0], Status = "SUCCESS" } },
            ContractLegacy = true
        });
        Add("引擎契约", "v0 兼容（legacy）路段照常判完成",
            accepted.State == SegmentState.Completed,
            $"状态={accepted.State} 消息={accepted.Message}");

        // 注意：脚本里不能碰 $input —— 它是 PowerShell 的自动变量（管道输入枚举器）。
        // 派发时子进程继承了父进程的 stdin 句柄，脚本一旦引用它就会去读管道并挂住，
        // 队列只能在取消宽限 30s 后强杀（自检里就变成一条 30 秒的假超时）。
        var injectEngine = Path.Combine(work, "fake-engine-contract-99.ps1");
        File.WriteAllText(injectEngine,
            "# 假引擎：写出 schemaVersion=99 的 result.json（模拟引擎比队列新）" + Environment.NewLine +
            "$result = $null; $inPath = $null" + Environment.NewLine +
            "for ($i = 0; $i -lt ($args.Count - 1); $i++) {" + Environment.NewLine +
            "    if ($args[$i] -eq '-QueueResultPath') { $result = $args[$i + 1] }" + Environment.NewLine +
            "    if ($args[$i] -eq '-InputPath') { $inPath = $args[$i + 1] }" + Environment.NewLine +
            "}" + Environment.NewLine +
            "$o = [ordered]@{ schemaVersion = 99; engine = 'video'; exitCode = 0; status = 'completed'; files = @([ordered]@{ path = $inPath; status = 'SUCCESS' }) }" + Environment.NewLine +
            "Set-Content -LiteralPath $result -Value ($o | ConvertTo-Json -Depth 5 -Compress) -Encoding utf8NoBOM" + Environment.NewLine +
            "exit 0" + Environment.NewLine,
            new UTF8Encoding(false));

        var injectStore = new QueueStore(Path.Combine(state, "contract-inject"));
        using (var service = QueueTui.CreateService(injectStore, repoRoot, logs))
        {
            service.Runner.ScriptResolver = _ => injectEngine;
            service.Add(new[] { Path.Combine(videoDir, "v1.mp4") }, new BatchSettings
            {
                OutputMode = "source",
                VideoProfile = "live",
                VideoMinGainPercent = 0
            });
            service.Start();
            WaitForIdle(service, TimeSpan.FromSeconds(30));
            var seg = service.SegmentsSnapshot().FirstOrDefault();
            var events = File.Exists(injectStore.EventsPath)
                ? File.ReadAllText(injectStore.EventsPath, Encoding.UTF8)
                : "";
            Add("引擎契约", "注入 schemaVersion=99：真实派发链上该段判失败、原因写明、事件留下 engine-contract-rejected",
                seg?.State == SegmentState.Failed
                && (seg.Message?.Contains("契约不兼容") ?? false)
                && events.Contains("engine-contract-rejected"),
                $"状态={seg?.State.ToString() ?? "(无)"} 事件={(events.Contains("engine-contract-rejected") ? "有" : "无")} 消息={seg?.Message}");
        }

        // V3.29.123（报告 3.3）：schemaVersion=1 但结果里没写 engine 的不完整头部，
        // 以前会被当作有效结果入账。现在必须走拒绝路径并留下 engine-contract-rejected。
        var noEngineFile = Path.Combine(work, "fake-engine-contract-noengine.ps1");
        File.WriteAllText(noEngineFile,
            "# 假引擎：写出 schemaVersion=1 但缺 engine 的 result.json（协议错误）" + Environment.NewLine +
            "$result = $null; $inPath = $null" + Environment.NewLine +
            "for ($i = 0; $i -lt ($args.Count - 1); $i++) {" + Environment.NewLine +
            "    if ($args[$i] -eq '-QueueResultPath') { $result = $args[$i + 1] }" + Environment.NewLine +
            "    if ($args[$i] -eq '-InputPath') { $inPath = $args[$i + 1] }" + Environment.NewLine +
            "}" + Environment.NewLine +
            "$o = [ordered]@{ schemaVersion = 1; exitCode = 0; status = 'completed'; files = @([ordered]@{ path = $inPath; status = 'SUCCESS' }) }" + Environment.NewLine +
            "Set-Content -LiteralPath $result -Value ($o | ConvertTo-Json -Depth 5 -Compress) -Encoding utf8NoBOM" + Environment.NewLine +
            "exit 0" + Environment.NewLine,
            new UTF8Encoding(false));

        var noEngineStore = new QueueStore(Path.Combine(state, "contract-inject-noengine"));
        using (var service = QueueTui.CreateService(noEngineStore, repoRoot, logs))
        {
            service.Runner.ScriptResolver = _ => noEngineFile;
            service.Add(new[] { Path.Combine(videoDir, "v1.mp4") }, new BatchSettings
            {
                OutputMode = "source",
                VideoProfile = "live",
                VideoMinGainPercent = 0
            });
            service.Start();
            WaitForIdle(service, TimeSpan.FromSeconds(30));
            var seg = service.SegmentsSnapshot().FirstOrDefault();
            var events = File.Exists(noEngineStore.EventsPath)
                ? File.ReadAllText(noEngineStore.EventsPath, Encoding.UTF8)
                : "";
            Add("引擎契约", "注入 schemaVersion=1 但缺 engine：真实派发链上该段判失败、事件留下 engine-contract-rejected",
                seg?.State == SegmentState.Failed
                && (seg.Message?.Contains("契约不兼容") ?? false)
                && (seg.Message?.Contains("engine") ?? false)
                && events.Contains("engine-contract-rejected"),
                $"状态={seg?.State.ToString() ?? "(无)"} 事件={(events.Contains("engine-contract-rejected") ? "有" : "无")} 消息={seg?.Message}");
        }
    }

    // ---------------- 快照版本（V3.29.23） ----------------

    /// <summary>
    /// 快照的 SchemaVersion 必须被读：更高的拒绝加载（不降级、不清空），更低的迁移后加载并留 .bak。
    /// 以前版本号只写不读，换代时旧程序会把新快照当"空队列"直接覆盖。
    /// </summary>
    private static void CoreSchemaChecks(string state)
    {
        var tooNewDir = Path.Combine(state, "schema-too-new");
        var tooNewStore = new QueueStore(tooNewDir);
        var futureVersion = QueueStore.CurrentSchemaVersion + 1;
        var tooNewJson = "{\"SchemaVersion\": " + futureVersion + ", \"QueueId\": \"from-future\"}";
        File.WriteAllText(tooNewStore.SnapshotPath, tooNewJson);
        Exception? tooNewError = null;
        QueueSnapshot? tooNewLoaded = null;
        try { tooNewLoaded = tooNewStore.Load(); } catch (Exception ex) { tooNewError = ex; }
        var quarantined = Directory.GetFiles(tooNewDir, "*.corrupt-*").Length;
        Add("快照版本", "SchemaVersion 高于当前：拒绝加载、不当空队列、不隔离原文件",
            tooNewError is QueueSchemaTooNewException e
            && e.FileVersion == futureVersion
            && e.SupportedVersion == QueueStore.CurrentSchemaVersion
            && e.Message.Contains($"schemaVersion={futureVersion}")
            && tooNewLoaded is null
            && quarantined == 0
            && File.Exists(tooNewStore.SnapshotPath)
            && File.ReadAllText(tooNewStore.SnapshotPath) == tooNewJson,
            $"异常={tooNewError?.GetType().Name ?? "(无)"} 载入={tooNewLoaded?.QueueId ?? "(空)"} 隔离={quarantined}");

        var oldStore = new QueueStore(Path.Combine(state, "schema-old"));
        File.WriteAllText(oldStore.SnapshotPath, "{\"SchemaVersion\": 0, \"QueueId\": \"legacy-queue\"}");
        QueueSnapshot? migrated = null;
        Exception? migrateError = null;
        try { migrated = oldStore.Load(); } catch (Exception ex) { migrateError = ex; }
        QueueSnapshot? onDisk = null;
        try
        {
            onDisk = JsonSerializer.Deserialize<QueueSnapshot>(
                File.ReadAllText(oldStore.SnapshotPath), QueueStore.JsonOptions);
        }
        catch { /* 下面按 null 判失败 */ }
        Add("快照版本", "SchemaVersion 低于当前：迁移后加载，旧文件留 .bak，数据不丢",
            migrateError is null
            && migrated?.SchemaVersion == QueueStore.CurrentSchemaVersion
            && migrated.QueueId == "legacy-queue"
            && onDisk?.SchemaVersion == QueueStore.CurrentSchemaVersion
            && onDisk.QueueId == "legacy-queue"
            && File.Exists(oldStore.BackupPath),
            $"异常={migrateError?.GetType().Name ?? "(无)"} 内存={migrated?.SchemaVersion} 磁盘={onDisk?.SchemaVersion} 队列={migrated?.QueueId} bak={File.Exists(oldStore.BackupPath)}");

        // V3.29.24：反序列化"能解析"不等于"合法"。JSON 里显式的 null 集合会被属性初始化器覆盖，
        // 越界整数枚举会被 JsonStringEnumConverter 静默收下——两者都会在后续 NRE 或 switch 里
        // 变成"看起来像真的"坏状态。这里分别断言：null 归一化成空集合、越界枚举按损坏隔离。
        var nullStore = new QueueStore(Path.Combine(state, "schema-null-collections"));
        File.WriteAllText(nullStore.SnapshotPath,
            "{\"SchemaVersion\": " + QueueStore.CurrentSchemaVersion + ", \"QueueId\": \"null-collections\", " +
            "\"History\": null, \"Defaults\": null, \"LockedMediaKind\": \"None\", \"CurrentBatch\": null}");
        QueueSnapshot? nullLoaded = null;
        Exception? nullError = null;
        try { nullLoaded = nullStore.Load(); } catch (Exception ex) { nullError = ex; }
        Add("快照健壮性", "显式 null 的集合被归一化成空集合，不抛 NRE 也不隔离文件",
            nullError is null
            && nullLoaded?.QueueId == "null-collections"
            && nullLoaded.History is { Count: 0 }
            && nullLoaded.Defaults is not null
            && Directory.GetFiles(nullStore.StateDir, "*.corrupt-*").Length == 0,
            $"异常={nullError?.GetType().Name ?? "(无)"} 历史={nullLoaded?.History?.Count.ToString() ?? "(null)"} 默认设置={(nullLoaded?.Defaults is null ? "null" : "ok")}");

        var badEnumDir = Path.Combine(state, "schema-bad-enum");
        var badEnumStore = new QueueStore(badEnumDir);
        File.WriteAllText(badEnumStore.SnapshotPath,
            "{\"SchemaVersion\": " + QueueStore.CurrentSchemaVersion + ", \"QueueId\": \"bad-enum\", " +
            "\"LockedMediaKind\": \"None\", \"CurrentBatch\": {\"State\": 99, \"Segments\": null}}");
        QueueSnapshot? badEnumLoaded = null;
        Exception? badEnumError = null;
        try { badEnumLoaded = badEnumStore.Load(); } catch (Exception ex) { badEnumError = ex; }
        Add("快照健壮性", "越界整数枚举按损坏处理：隔离原文件并退回空快照，不把未知状态当 Pending",
            badEnumError is null
            && badEnumLoaded?.QueueId != "bad-enum"
            && Directory.GetFiles(badEnumDir, "*.corrupt-*").Length == 1,
            $"异常={badEnumError?.GetType().Name ?? "(无)"} 载入={badEnumLoaded?.QueueId ?? "(空)"} 隔离={Directory.GetFiles(badEnumDir, "*.corrupt-*").Length}");

        // V3.29.122（P-004）：隔离文件名带毫秒（17 位时间戳），重名追加序号且绝不覆盖已有隔离件。
        // 旧实现（秒级 + overwrite:true）在同一 UTC 秒内第二次隔离会覆盖第一份隔离件，丢证据。
        // 这里连续两次隔离同一坏快照：断言两份证据都在、内容一致、时间戳部分是 17 位。
        var twiceDir = Path.Combine(state, "schema-corrupt-twice");
        var twiceStore = new QueueStore(twiceDir);
        var corruptJson = "{\"SchemaVersion\": " + QueueStore.CurrentSchemaVersion + ", \"QueueId\": \"corrupt-twice\", " +
            "\"LockedMediaKind\": \"None\", \"CurrentBatch\": {\"State\": 99, \"Segments\": null}}";
        File.WriteAllText(twiceStore.SnapshotPath, corruptJson);
        try { twiceStore.Load(); } catch { /* 坏快照在 Load 内部按隔离处理 */ }
        File.WriteAllText(twiceStore.SnapshotPath, corruptJson);
        try { twiceStore.Load(); } catch { /* 同上 */ }
        var twiceFiles = Directory.GetFiles(twiceDir, "*.corrupt-*");
        var twiceOk = twiceFiles.Length == 2;
        foreach (var f in twiceFiles)
        {
            twiceOk = twiceOk
                && System.Text.RegularExpressions.Regex.IsMatch(f, @"\.corrupt-\d{17}(-\d+)?$")
                && File.ReadAllText(f) == corruptJson;
        }
        Add("快照健壮性", "连续两次坏快照隔离互不覆盖，文件名带毫秒时间戳（P-004）",
            twiceOk,
            $"隔离数={twiceFiles.Length} 名称={string.Join("|", twiceFiles.Select(Path.GetFileName))}");
    }

    // ---------------- 取消回退（P1-02） ----------------

    /// <summary>假作业对象：把"绑定成功/终止成功"变成可注入的布尔值。</summary>
    private sealed class FakeJobObject : IJobObject
    {
        private readonly bool _assignSucceeds;
        private readonly bool _terminateSucceeds;
        private readonly bool _assignThrows;
        private readonly string? _waitForFile;

        public FakeJobObject(bool assignSucceeds, bool terminateSucceeds, bool assignThrows = false, string? waitForFile = null)
        {
            _assignSucceeds = assignSucceeds;
            _terminateSucceeds = terminateSucceeds;
            _assignThrows = assignThrows;
            _waitForFile = waitForFile;
        }

        public int AssignCalls { get; private set; }
        public int TerminateCalls { get; private set; }
        public int DisposeCalls { get; private set; }

        public bool Available => true;

        public bool Assign(IntPtr processHandle)
        {
            AssignCalls++;
            if (_waitForFile is not null)
            {
                // 等假引擎把 PID 写出来再抛：保证"进程已经真正跑起来"，检验的是回收而不是启动竞态。
                var waited = System.Diagnostics.Stopwatch.StartNew();
                while (waited.Elapsed < TimeSpan.FromSeconds(10)
                       && !(File.Exists(_waitForFile) && new FileInfo(_waitForFile).Length > 0))
                {
                    System.Threading.Thread.Sleep(50);
                }
            }
            // V3.29.123：模拟 AssignProcessToJobObject 抛异常（而不是返回 false）。
            if (_assignThrows) throw new InvalidOperationException("injected: Assign failed");
            return _assignSucceeds;
        }

        public bool Terminate(uint exitCode)
        {
            TerminateCalls++;
            return _terminateSucceeds;
        }

        public void Dispose() { DisposeCalls++; }
    }

    /// <summary>
    /// P1-02 的回归：作业对象绑不上时，取消超时必须真的把进程收走，而且只杀一次、只记一条。
    /// 用假引擎（只 sleep、不读取消文件）复现"引擎不配合"的场景——真引擎收到取消文件会在文件边界退出，
    /// 那样永远走不到强杀分支。
    /// </summary>
    private static void CoreCancelFallbackChecks(string state, string repoRoot, string logs, string work, string videoDir)
    {
        var fakeEngine = Path.Combine(work, "fake-engine.ps1");
        // 不带 param 块：必须容忍 EngineRunner 传的一长串命名参数（-Profile / -QueueJobId …）
        File.WriteAllText(fakeEngine,
            "# 假引擎：只睡，不读取消文件，用来验证队列的强杀回退" + Environment.NewLine +
            "Start-Sleep -Seconds 600" + Environment.NewLine +
            "exit 0" + Environment.NewLine);

        var cases = new[]
        {
            new { Name = "绑定失败→进程树强杀", Assign = false, Terminate = true, ExpectPath = "tree" },
            new { Name = "绑定成功但 Terminate 失败→回退进程树", Assign = true, Terminate = false, ExpectPath = "job+tree" }
        };

        foreach (var item in cases)
        {
            var caseState = Path.Combine(state, "cancel-" + (item.Assign ? "assign-ok" : "assign-fail"));
            var caseLogs = Path.Combine(logs, "cancel-" + (item.Assign ? "assign-ok" : "assign-fail"));
            var store = new QueueStore(caseState);
            var fake = new FakeJobObject(item.Assign, item.Terminate);
            var runner = new EngineRunner(store, repoRoot, caseLogs, null, () => fake)
            {
                ScriptResolver = _ => fakeEngine,
                CancelGraceSeconds = 2,
                KillSettleSeconds = 5
            };

            var batch = new Batch
            {
                MediaKind = MediaKind.Video,
                Settings = new BatchSettings { OutputMode = "source", VideoMinGainPercent = 0 }
            };
            var segment = new Segment { Inputs = { Path.Combine(videoDir, "v1.mp4") } };
            batch.Segments.Add(segment);
            var group = new RunGroup { Segments = new[] { segment } };

            var sw = System.Diagnostics.Stopwatch.StartNew();
            var task = runner.RunAsync(batch, group, _ => { }, CancellationToken.None);
            var registered = WaitUntil(() => runner.HasRunning(group.Id), TimeSpan.FromSeconds(10));
            runner.RequestCancel(group);
            var finished = task.Wait(TimeSpan.FromSeconds(30));
            sw.Stop();

            EngineOutcome outcome = finished ? task.Result : new EngineOutcome();
            var logPath = Path.Combine(Path.GetFullPath(caseLogs), $"queue-{group.JobId}.log");
            var killLines = File.Exists(logPath)
                ? File.ReadAllLines(logPath).Count(l => l.Contains("取消宽限", StringComparison.Ordinal))
                : 0;

            Add("取消回退", $"{item.Name}：进程确实退出", registered && finished && !outcome.Abandoned,
                $"注册={registered} 完成={finished} 耗时={sw.Elapsed.TotalSeconds:0.0}s 放弃={outcome.Abandoned}");
            Add("取消回退", $"{item.Name}：走了预期路径", outcome.KillPath == item.ExpectPath,
                $"killPath={outcome.KillPath ?? "(null)"}（期望 {item.ExpectPath}）");
            Add("取消回退", $"{item.Name}：强杀只做一次（日志只有一条）", killLines == 1, $"{killLines} 条取消宽限日志");
        }

        // 未注册的组不能假装杀成功
        var strayRunner = new EngineRunner(new QueueStore(Path.Combine(state, "cancel-stray")), repoRoot,
            Path.Combine(logs, "cancel-stray"));
        Add("取消回退", "未注册的组调用 KillTree 返回 false",
            !strayRunner.KillTree(new RunGroup { Segments = Array.Empty<Segment>() }), "返回 true 说明入口会谎报成功");

        // V3.29.123（报告 3.5 / P0-03、P0-05）：Assign 抛异常时进程与资源也必须被回收。
        // 假引擎先把 PID 写进文件再长睡；FakeJobObject.Assign 等到 PID 文件出现后抛异常，
        // 复现"进程已启动、绑定到一半炸了"——以前这一步在主 try/finally 之外，进程会成为孤儿。
        var throwPidFile = Path.Combine(work, "assign-throw.pid");
        if (File.Exists(throwPidFile)) File.Delete(throwPidFile);
        var throwEngine = Path.Combine(work, "fake-engine-assign-throw.ps1");
        File.WriteAllText(throwEngine,
            "# 假引擎：写下 PID 再长睡，用来验证 Assign 抛异常时进程被统一所有权边界回收" + Environment.NewLine +
            "$PID | Set-Content -LiteralPath '" + throwPidFile.Replace("'", "''") + "' -Encoding ascii" + Environment.NewLine +
            "Start-Sleep -Seconds 600" + Environment.NewLine +
            "exit 0" + Environment.NewLine);
        var throwStore = new QueueStore(Path.Combine(state, "cancel-assign-throw"));
        var throwLogs = Path.Combine(logs, "cancel-assign-throw");
        var throwFake = new FakeJobObject(true, true, assignThrows: true, waitForFile: throwPidFile);
        var throwRunner = new EngineRunner(throwStore, repoRoot, throwLogs, null, () => throwFake)
        {
            ScriptResolver = _ => throwEngine,
            CancelGraceSeconds = 2,
            KillSettleSeconds = 5
        };
        var throwBatch = new Batch
        {
            MediaKind = MediaKind.Video,
            Settings = new BatchSettings { OutputMode = "source", VideoMinGainPercent = 0 }
        };
        var throwSegment = new Segment { Inputs = { Path.Combine(videoDir, "v1.mp4") } };
        throwBatch.Segments.Add(throwSegment);
        var throwGroup = new RunGroup { Segments = new[] { throwSegment } };
        var throwWatch = System.Diagnostics.Stopwatch.StartNew();
        var throwTask = throwRunner.RunAsync(throwBatch, throwGroup, _ => { }, CancellationToken.None);
        var throwFinished = throwTask.Wait(TimeSpan.FromSeconds(30));
        throwWatch.Stop();
        var throwOutcome = throwFinished ? throwTask.Result : new EngineOutcome();
        var throwPid = 0;
        var pidFileSeen = WaitUntil(() =>
        {
            if (!File.Exists(throwPidFile)) return false;
            return int.TryParse(File.ReadAllText(throwPidFile).Trim(), out throwPid) && throwPid > 0;
        }, TimeSpan.FromSeconds(3));
        var pidStillAlive = false;
        if (pidFileSeen)
        {
            try
            {
                using var leftover = System.Diagnostics.Process.GetProcessById(throwPid);
                pidStillAlive = !leftover.HasExited;
            }
            catch (ArgumentException) { pidStillAlive = false; }
            catch (InvalidOperationException) { pidStillAlive = false; }
        }
        Add("进程所有权", "Assign 抛异常：收敛为失败结果，进程被回收，作业对象释放且运行登记清空",
            throwFinished && throwOutcome.Status == "failed" && throwOutcome.ResultMissing
            && (throwOutcome.ErrorTail?.Contains("作业对象绑定异常") ?? false)
            && throwFake.AssignCalls == 1 && throwFake.DisposeCalls == 1
            && pidFileSeen && !pidStillAlive && !throwRunner.HasRunning(throwGroup.Id)
            && throwWatch.Elapsed < TimeSpan.FromSeconds(25),
            $"完成={throwFinished} 状态={throwOutcome.Status} 尾部={throwOutcome.ErrorTail ?? "(空)"} pid已见={pidFileSeen} pid仍活={pidStillAlive} 处置={throwFake.DisposeCalls} 耗时={throwWatch.Elapsed.TotalSeconds:0.0}s");

        // 强杀后的临时产物清理：只删登记过的且文件名含 .partial 的路径，用户自己的同名风格文件不能被误删
        var cleanDir = Path.Combine(work, "cancel-temps");
        Directory.CreateDirectory(cleanDir);
        var ownedPartial = Path.Combine(cleanDir, "film.partial.mp4");
        var userPartial = Path.Combine(cleanDir, "user.partial.mp4");
        var realOutput = Path.Combine(cleanDir, "film.hevc.mp4");
        var missingPartial = Path.Combine(cleanDir, "gone.partial.mp4");
        File.WriteAllText(ownedPartial, "x");
        File.WriteAllText(userPartial, "x");
        File.WriteAllText(realOutput, "x");

        var registryRoot = Path.Combine(state, "cancel-temps");
        Directory.CreateDirectory(registryRoot);
        var resultPath = Path.Combine(registryRoot, "job-temps.result.json");
        // 清单里故意混进一个真实产物：即使登记了，文件名不带 .partial 也不能删。
        // 用户自己的 user.partial.mp4 不在清单里，靠"只删登记过的"这一条天然保住。
        File.WriteAllLines(Path.Combine(registryRoot, "job-temps.temps.txt"),
            new[] { ownedPartial, realOutput, missingPartial });
        var tempLog = Path.Combine(logs, "cancel-temps.log");
        EngineRunner.CleanupRegisteredTempsAsync("job-temps", resultPath, tempLog).GetAwaiter().GetResult();

        // 删掉的判定给一点宽限：Windows 上删除可能因外部句柄"挂起"，等一会儿才真消失
        var partialGone = !File.Exists(ownedPartial);
        for (var i = 0; i < 100 && !partialGone; i++)
        {
            System.Threading.Thread.Sleep(20);
            partialGone = !File.Exists(ownedPartial);
        }

        // 先确认这台机器的删除是不是真生效：受管环境里 DeleteFile 会"报成功但不删"，
        // 那种情况下"已删掉"无从判定，只能降级成 SKIP；"没误删产物"这半仍然要判。
        var deletesWork = ProbeDeleteWorks(cleanDir);
        var keptOk = File.Exists(realOutput) && File.Exists(userPartial);
        if (!keptOk)
        {
            Add("取消回退", "强杀清理只删登记的 partial（真实产物与未登记的用户 partial 都保留）", false,
                $"误删：产物保留={File.Exists(realOutput)} 用户 partial 保留={File.Exists(userPartial)}");
        }
        else if (!deletesWork)
        {
            AddSkipped("取消回退", "强杀清理只删登记的 partial（真实产物与未登记的用户 partial 都保留）",
                "本机删除被虚拟化（File.Delete 不抛错但文件仍在），跳过“登记 partial 已删除”判定；产物与用户 partial 均保留");
        }
        else
        {
            Add("取消回退", "强杀清理只删登记的 partial（真实产物与未登记的用户 partial 都保留）",
                partialGone && keptOk,
                $"登记 partial 已删={partialGone} 产物保留={File.Exists(realOutput)} 用户 partial 保留={File.Exists(userPartial)}");
        }
    }

    // ---------------- 逐文件进度落盘 ----------------

    /// <summary>
    /// 组内某个文件已经 file-done、引擎进程还在跑的时候，这个结局必须已经写进快照。
    /// 否则中途崩溃或掉电会把已完成的文件记成中断，重跑时每个都要重新哈希一遍源文件。
    /// 假引擎写完一条 file-done 就继续睡，断言因此发生在"进程仍在跑"的窗口里。
    /// </summary>
    private static void CoreProgressPersistChecks(string state, string repoRoot, string logs, string work, string videoDir)
    {
        var fakeEngine = Path.Combine(work, "fake-engine-filedone.ps1");
        // 不带 param 块：必须容忍 EngineRunner 传的一长串命名参数（-Profile / -QueueJobId …）
        File.WriteAllText(fakeEngine,
            "# 假引擎：写一条 file-done 后继续睡，模拟组内文件已完成、进程仍在跑" + Environment.NewLine +
            "$progress = $null" + Environment.NewLine +
            "for ($i = 0; $i -lt $args.Count - 1; $i++) { if ($args[$i] -eq '-QueueProgressPath') { $progress = $args[$i + 1] } }" + Environment.NewLine +
            "$line = '{\"stage\":\"file-done\",\"status\":\"SUCCESS\",\"index\":1,\"total\":1,\"percent\":100}'" + Environment.NewLine +
            "[IO.File]::AppendAllText($progress, $line + \"`n\", [Text.UTF8Encoding]::new($false))" + Environment.NewLine +
            "Start-Sleep -Seconds 30" + Environment.NewLine +
            "exit 0" + Environment.NewLine);

        var progStore = new QueueStore(Path.Combine(state, "progress-persist"));
        using var service = QueueTui.CreateService(progStore, repoRoot, logs);
        service.Runner.ScriptResolver = _ => fakeEngine;
        service.ProgressSaveThrottleSeconds = 0;

        service.Add(new[] { Path.Combine(videoDir, "v1.mp4") }, new BatchSettings
        {
            OutputMode = "source",
            VideoProfile = "live",
            VideoMinGainPercent = 0
        });
        service.Start();

        var persisted = WaitUntil(
            () => IsTerminalStateText(SnapshotSegmentState(progStore.SnapshotPath)) && service.RunningSegment is not null,
            TimeSpan.FromSeconds(12));
        var onDisk = SnapshotSegmentState(progStore.SnapshotPath);
        var groupStillRunning = service.RunningSegment is not null;

        Add("进度落盘", "file-done 在引擎仍在运行时写进快照", persisted && groupStillRunning,
            $"快照终态={onDisk ?? "(无)"} 引擎仍在跑={groupStillRunning}");

        Add("进度落盘", "落盘的终态就是 file-done 给的结局（不是别的状态）",
            onDisk == nameof(SegmentState.Completed),
            $"磁盘={onDisk ?? "(无)"} 期望={nameof(SegmentState.Completed)}");

        service.KillCurrent();
        WaitForIdle(service, TimeSpan.FromSeconds(30));

        // 节流窗口内不能写：进度回调是每轮轮询都触发的，不节流的话几百张小图会每张序列化一次整份快照。
        var throttleStore = new QueueStore(Path.Combine(state, "progress-throttle"));
        using var throttled = QueueTui.CreateService(throttleStore, repoRoot, logs);
        throttled.Runner.ScriptResolver = _ => fakeEngine;
        throttled.ProgressSaveThrottleSeconds = 30;
        throttled.Add(new[] { Path.Combine(videoDir, "v1.mp4") }, new BatchSettings
        {
            OutputMode = "source",
            VideoProfile = "live",
            VideoMinGainPercent = 0
        });
        throttled.Start();

        var fileDoneSeen = WaitUntil(() => throttled.RunningSegment?.State.IsTerminal() == true, TimeSpan.FromSeconds(12));
        var throttledOnDisk = SnapshotSegmentState(throttleStore.SnapshotPath);
        var throttledStillRunning = throttled.RunningSegment is not null;

        Add("进度落盘", "节流窗口内 file-done 只改内存、不落盘（磁盘仍是 Running）",
            fileDoneSeen && throttledStillRunning && throttledOnDisk == nameof(SegmentState.Running),
            $"内存终态={fileDoneSeen} 引擎仍在跑={throttledStillRunning} 磁盘={throttledOnDisk ?? "(无)"}");

        throttled.KillCurrent();
        WaitForIdle(throttled, TimeSpan.FromSeconds(30));

        // 进度回调里的落盘一旦外泄，EngineRunner.ReadProgress 会返回旧 offset 并无限重放同一段，
        // 进度解析就永久停在那里、后面的 file-done 再也读不到——所以这里直接灌异常确认两层都不外泄。
        Exception? captured = null;
        var leaked = false;
        try
        {
            QueueService.RunProgressSave(
                () => throw new InvalidOperationException("进度落盘炸了"),
                ex => captured = ex);
        }
        catch { leaked = true; }
        Add("进度落盘", "进度回调里的落盘异常不外泄（外泄会让进度解析永久卡住）",
            !leaked && captured is InvalidOperationException,
            $"外泄={leaked} 捕获={captured?.GetType().Name ?? "(null)"}");

        var leakedFromHandler = false;
        try
        {
            QueueService.RunProgressSave(
                () => throw new IOException("快照写不进去"),
                _ => throw new InvalidOperationException("记事件也炸了"));
        }
        catch { leakedFromHandler = true; }
        Add("进度落盘", "记录失败（onFailure 自己再抛）同样不外泄", !leakedFromHandler,
            $"外泄={leakedFromHandler}");

        using (var defaults = QueueTui.CreateService(new QueueStore(Path.Combine(state, "progress-defaults")), repoRoot, logs))
        {
            Add("进度落盘", "默认节流间隔是 10 秒",
                defaults.ProgressSaveThrottleSeconds == 10,
                $"实际={defaults.ProgressSaveThrottleSeconds}");
        }
    }

    // ---------------- 退出生命周期（P1） ----------------

    /// <summary>
    /// 关闭序列的三条底线：
    /// 1) 导入扫描能被取消——否则界面关闭要白等一次完整的大目录扫描（稳定窗口 2 秒）；
    /// 2) worker 没收敛时不能放单实例锁——另一个实例会在 worker 还在写快照时启动，两个写入者互相覆盖；
    /// 3) worker 收敛后必须放锁——否则第二次启动会被自己留下的锁拦住。
    /// 抢锁一律在另一个线程上做：Mutex 对同一线程是可重入的，同线程 WaitOne(0) 永远成功，测不出问题。
    /// </summary>
    private static void CoreShutdownLifecycleChecks(string state, string repoRoot, string logs, string work, string videoDir)
    {
        static bool TryAcquireFromOtherThread(string name)
        {
            var acquired = false;
            var probe = Task.Run(() =>
            {
                using var other = new Mutex(false, name, out _);
                if (other.WaitOne(0))
                {
                    acquired = true;
                    other.ReleaseMutex();
                }
            });
            probe.Wait(TimeSpan.FromSeconds(5));
            return acquired;
        }

        // 1) 扫描取消：刚写过的文件要等稳定窗口（2 秒），取消必须能在窗口里打断。
        var cancelDir = Path.Combine(work, "cancel-scan");
        Directory.CreateDirectory(cancelDir);
        for (var i = 0; i < 3; i++) WriteDummy(cancelDir, $"c{i}.mp4");

        var importer = new ImportService();
        using (var cts = new CancellationTokenSource())
        {
            var sw = System.Diagnostics.Stopwatch.StartNew();
            Exception? thrown = null;
            var scan = Task.Run(() =>
            {
                try
                {
                    importer.Scan(new[] { cancelDir },
                        new ImportOptions { StableSeconds = 2, StableSamples = 3 }, cts.Token);
                }
                catch (Exception ex) { thrown = ex; }
            });
            Thread.Sleep(200);
            cts.Cancel();
            scan.Wait(TimeSpan.FromSeconds(10));
            sw.Stop();

            Add("退出生命周期", "导入扫描在稳定窗口内可取消（不等满 2 秒）",
                thrown is OperationCanceledException && sw.Elapsed.TotalSeconds < 1.8,
                $"耗时={sw.Elapsed.TotalSeconds:0.00}s 异常={thrown?.GetType().Name ?? "(无)"}");
        }

        // 管道侧同样可取消：Add 必须把 token 传进扫描。
        var addStore = new QueueStore(Path.Combine(state, "shutdown-add"));
        using (var service = QueueTui.CreateService(addStore, repoRoot, logs))
        using (var cts = new CancellationTokenSource())
        {
            var settings = new BatchSettings { OutputMode = "source", VideoProfile = "live", VideoMinGainPercent = 0 };
            Exception? thrown = null;
            var add = Task.Run(() =>
            {
                try { service.Add(new[] { cancelDir }, settings, cancellationToken: cts.Token); }
                catch (Exception ex) { thrown = ex; }
            });
            Thread.Sleep(200);
            cts.Cancel();
            add.Wait(TimeSpan.FromSeconds(10));

            Add("退出生命周期", "入队（管道侧）同样能被取消",
                thrown is OperationCanceledException,
                $"异常={thrown?.GetType().Name ?? "(无)"}");
        }

        // 2) 引擎不配合（假引擎不读取消文件）+ 1 秒上限：worker 收不敛，锁必须留着。
        var fakeEngine = Path.Combine(work, "fake-engine-shutdown.ps1");
        // 不带 param 块：必须容忍 EngineRunner 传的一长串命名参数（-Profile / -QueueJobId …）
        File.WriteAllText(fakeEngine,
            "# 假引擎：只睡，不读取消文件，模拟引擎不配合" + Environment.NewLine +
            "Start-Sleep -Seconds 600" + Environment.NewLine +
            "exit 0" + Environment.NewLine);

        var heldName = "fbe-selftest-shutdown-held-" + Guid.NewGuid().ToString("N");
        var heldMutex = new Mutex(true, heldName);
        var heldStore = new QueueStore(Path.Combine(state, "shutdown-held"));
        var held = QueueTui.CreateService(heldStore, repoRoot, logs);
        held.Runner.ScriptResolver = _ => fakeEngine;
        held.Add(new[] { Path.Combine(videoDir, "v1.mp4") }, new BatchSettings
        {
            OutputMode = "source",
            VideoProfile = "live",
            VideoMinGainPercent = 0
        });
        held.Start();
        var running = WaitUntil(() => held.RunningSegment is not null, TimeSpan.FromSeconds(15));

        var converged = QueueTui.ShutdownSequence(held, null, null, heldMutex, TimeSpan.FromSeconds(1));
        var stolen = TryAcquireFromOtherThread(heldName);
        Add("退出生命周期", "worker 未收敛时保留单实例锁（另一线程抢锁失败）",
            running && !converged && !stolen,
            $"进入运行中={running} 收敛={converged} 被别的线程抢到={stolen}");

        // 收尾：强制终止假引擎让 worker 自己落地（Shutdown 幂等，不会再等一轮）。
        held.KillCurrent();
        WaitForIdle(held, TimeSpan.FromSeconds(60));
        try { heldMutex.ReleaseMutex(); } catch { /* 忽略 */ }
        heldMutex.Dispose();

        // 3) 引擎配合（假引擎立刻退出）：worker 收敛，锁必须放掉。
        var quickEngine = Path.Combine(work, "fake-engine-quick.ps1");
        File.WriteAllText(quickEngine,
            "# 假引擎：立刻退出，让 worker 正常收敛" + Environment.NewLine +
            "exit 0" + Environment.NewLine);

        var freeName = "fbe-selftest-shutdown-free-" + Guid.NewGuid().ToString("N");
        var freeMutex = new Mutex(true, freeName);
        var freeStore = new QueueStore(Path.Combine(state, "shutdown-free"));
        var free = QueueTui.CreateService(freeStore, repoRoot, logs);
        free.Runner.ScriptResolver = _ => quickEngine;
        free.Add(new[] { Path.Combine(videoDir, "v1.mp4") }, new BatchSettings
        {
            OutputMode = "source",
            VideoProfile = "live",
            VideoMinGainPercent = 0
        });
        free.Start();
        WaitForIdle(free, TimeSpan.FromSeconds(30));

        var freeConverged = QueueTui.ShutdownSequence(free, null, null, freeMutex, TimeSpan.FromSeconds(10));
        var acquired = TryAcquireFromOtherThread(freeName);
        Add("退出生命周期", "worker 收敛后放掉单实例锁（另一线程能抢到）",
            freeConverged && acquired,
            $"收敛={freeConverged} 另一线程抢到={acquired}");
    }

    // ---------------- 派发线程与管道收尾（V3.29.7） ----------------

    private static void CoreWorkerResilienceChecks(string state, string repoRoot, string logs, string work, string videoDir)
    {
        // 假引擎只挂 2 秒：既足够让段进入 Running，又不会让 runner 的停滞看门狗
        // （默认 600 秒没有进度就判停滞）把整轮自检拖成十分钟。
        var fakeEngine = Path.Combine(work, "fake-engine-hang.ps1");
        File.WriteAllText(fakeEngine,
            "# 假引擎：什么都不写，只是挂着，让段停在 Running" + Environment.NewLine +
            "Start-Sleep -Seconds 2" + Environment.NewLine +
            "exit 0" + Environment.NewLine);

        // 1) 派发线程抛异常后：线程继续活着，运行中的段不能永远停在 Running。
        var faultStore = new QueueStore(Path.Combine(state, "worker-fault"));
        using (var service = QueueTui.CreateService(faultStore, repoRoot, logs))
        {
            service.Runner.ScriptResolver = _ => fakeEngine;
            service.Add(new[] { Path.Combine(videoDir, "v1.mp4") }, new BatchSettings
            {
                OutputMode = "source",
                VideoProfile = "live",
                VideoMinGainPercent = 0
            });
            service.Start();

            var running = WaitUntil(() => service.RunningSegment is not null, TimeSpan.FromSeconds(15));
            var messageCount = 0;
            service.Message += _ => messageCount++;
            service.HandleWorkerLoopFault(new InvalidOperationException("自检注入：派发线程炸了"));
            var afterFault = service.SegmentsSnapshot().FirstOrDefault()?.State;

            Add("派发线程", "注入异常后运行中的段被标为中断（不会永远停在 Running）",
                running && afterFault == SegmentState.Interrupted,
                $"先进入运行中={running}；异常后状态={afterFault?.ToString() ?? "(无)"}");

            Add("派发线程", "注入异常后线程仍可继续派发（IsWorkerRunning 为真，且有对外提示）",
                service.IsWorkerRunning && messageCount > 0,
                $"IsWorkerRunning={service.IsWorkerRunning} 提示条数={messageCount}");

            // 不调 KillCurrent：收尾已经把运行组摘掉了（这正是"界面不再显示运行中"的效果），
            // 假引擎 2 秒后自己退出，等它落地即可。
            WaitForIdle(service, TimeSpan.FromSeconds(30));
        }

        // 2) 事件处理器是前端代码：它抛异常时，入队这次调用本身不能失败。
        var throwStore = new QueueStore(Path.Combine(state, "changed-throw"));
        using (var service = QueueTui.CreateService(throwStore, repoRoot, logs))
        {
            service.Changed += () => throw new InvalidOperationException("自检注入：UI 处理器炸了");
            AddOutcome? outcome = null;
            var leaked = false;
            try
            {
                outcome = service.Add(new[] { Path.Combine(videoDir, "v1.mp4") }, new BatchSettings
                {
                    OutputMode = "source",
                    VideoProfile = "live",
                    VideoMinGainPercent = 0
                });
            }
            catch { leaked = true; }

            Add("派发线程", "Changed 处理器抛异常不会让入队失败",
                !leaked && outcome?.AcceptedCount == 1,
                $"外泄={leaked} 接受={outcome?.AcceptedCount.ToString() ?? "(null)"}");
        }

        // 3) 进程退出后的管道排空必须有上限：永不完成的管道要按超时返回，不能让收尾一起挂住。
        var never = new TaskCompletionSource<bool>();
        var stopwatch = System.Diagnostics.Stopwatch.StartNew();
        var drainedNever = EngineRunner.DrainWithinAsync(new[] { never.Task }, TimeSpan.FromMilliseconds(80))
            .GetAwaiter().GetResult();
        stopwatch.Stop();
        var drainedDone = EngineRunner.DrainWithinAsync(new[] { Task.CompletedTask }, TimeSpan.FromSeconds(5))
            .GetAwaiter().GetResult();

        Add("管道收尾", "排空等待有上限：未完成的管道按超时返回，已完成的立即返回",
            !drainedNever && drainedDone && stopwatch.Elapsed < TimeSpan.FromSeconds(5),
            $"未完成→{drainedNever}（{stopwatch.ElapsedMilliseconds}ms）已完成→{drainedDone}");
    }

    /// <summary>读快照里第一个段的状态文本；快照不存在、还在写或没有当前批次时返回 null。</summary>
    private static string? SnapshotSegmentState(string snapshotPath)
    {
        try
        {
            if (!File.Exists(snapshotPath)) return null;
            using var doc = JsonDocument.Parse(File.ReadAllText(snapshotPath, Encoding.UTF8));
            if (!doc.RootElement.TryGetProperty("CurrentBatch", out var batch) || batch.ValueKind != JsonValueKind.Object) return null;
            if (!batch.TryGetProperty("Segments", out var segments) || segments.ValueKind != JsonValueKind.Array) return null;
            foreach (var segment in segments.EnumerateArray())
            {
                if (segment.TryGetProperty("State", out var state) && state.ValueKind == JsonValueKind.String)
                {
                    return state.GetString();
                }
            }
            return null;
        }
        catch
        {
            return null;
        }
    }

    /// <summary>快照里的状态文本是不是终态（Pending/Running 之外的都算）。</summary>
    private static bool IsTerminalStateText(string? state) =>
        state is nameof(SegmentState.Completed) or nameof(SegmentState.Skipped) or nameof(SegmentState.Failed)
            or nameof(SegmentState.Cancelled) or nameof(SegmentState.Interrupted);

    // ---------------- 镜像根与图片批（V3.25.1） ----------------

    private static void CoreMirrorRootChecks(string state, string repoRoot, string logs, string work)
    {
        var inRoot = Path.Combine(work, "in-mirror");
        var sub = Path.Combine(inRoot, "sub");
        Directory.CreateDirectory(sub);
        WriteDummy(inRoot, "m1.mp4");
        WriteDummy(sub, "m2.mp4");
        var outRoot = Path.Combine(work, "out-mirror");
        Directory.CreateDirectory(outRoot);

        var store = new QueueStore(Path.Combine(state, "mirror"));
        using var service = new QueueService(store, repoRoot, logs);
        var settings = new BatchSettings
        {
            OutputMode = "external",
            OutputRoot = outRoot,
            VideoProfile = "live",
            VideoMinGainPercent = 0,
            ChunkSize = 2
        };
        service.Add(new[] { inRoot }, settings);

        var batch = service.CurrentBatch;
        var expected = MediaKinds.Normalize(inRoot);
        Add("镜像根", "建批时把批次根固定成入队集合的公共父目录",
            batch is not null && string.Equals(batch.Settings.MirrorRoot, expected, StringComparison.OrdinalIgnoreCase),
            $"MirrorRoot={batch?.Settings.MirrorRoot}（期望 {expected}）");

        var runner = new EngineRunner(store, repoRoot, logs);
        string ArgAfter(List<string> args, string name)
        {
            var idx = args.IndexOf(name);
            return idx >= 0 && idx + 1 < args.Count ? args[idx + 1] : "";
        }

        if (batch is not null && batch.Segments.Count == 2)
        {
            var one = runner.BuildArguments(batch, new RunGroup { Segments = new[] { batch.Segments[0] } },
                "mirror-one", "p.json", "r.json", "c.flag");
            var two = runner.BuildArguments(batch, new RunGroup { Segments = batch.Segments.ToArray() },
                "mirror-two", "p.json", "r.json", "c.flag");
            var rootOne = ArgAfter(one, "-MirrorRoot");
            var rootTwo = ArgAfter(two, "-MirrorRoot");
            Add("镜像根", "单文件与合并派发都走列表且 -MirrorRoot 相同（产物路径与分组无关）",
                one.Contains("-InputListPath") && two.Contains("-InputListPath")
                && rootOne.Length > 0 && string.Equals(rootOne, rootTwo, StringComparison.OrdinalIgnoreCase),
                $"{rootOne} / {rootTwo}");
        }
        else
        {
            Add("镜像根", "单文件与合并派发都走列表且 -MirrorRoot 相同（产物路径与分组无关）", false,
                $"段数={batch?.Segments.Count}（期望 2）");
        }

        // 批次已开始（模拟第一段已完成）后，加入根外的文件：根扩展（只增不减），不拒绝、不重复产出
        if (batch is not null && batch.Segments.Count > 0)
        {
            batch.Segments[0].State = SegmentState.Completed;
            var outside = Path.Combine(work, "in-mirror-outside");
            Directory.CreateDirectory(outside);
            WriteDummy(outside, "m9.mp4");
            var appended = service.Add(new[] { outside });
            var widenedRoot = batch.Settings.MirrorRoot;
            Add("镜像根", "批次开始后追加根外文件：根扩展到公共父目录（不拒绝已有能力）",
                appended.AcceptedCount == 1
                && appended.Import.Rejected.All(r => r.Reason != RejectReason.OutputRootLocked)
                && string.Equals(widenedRoot, MediaKinds.Normalize(work), StringComparison.OrdinalIgnoreCase),
                $"接受 {appended.AcceptedCount} / 新根={widenedRoot}");
        }

        // 图片：一次 Add 的多张图（含同名）必须走 -InputListPath，而不是 N 个 -InputPath 根
        var imgState = new QueueStore(Path.Combine(state, "mirror-img"));
        using var imgService = new QueueService(imgState, repoRoot, logs);
        var dirA = Path.Combine(work, "in-img-a");
        var dirB = Path.Combine(work, "in-img-b");
        Directory.CreateDirectory(dirA);
        Directory.CreateDirectory(dirB);
        WriteDummy(dirA, "IMG_0001.jpg");
        WriteDummy(dirB, "IMG_0001.jpg");
        var imgOut = Path.Combine(work, "out-mirror-img");
        Directory.CreateDirectory(imgOut);
        imgService.Add(new[] { Path.Combine(dirA, "IMG_0001.jpg"), Path.Combine(dirB, "IMG_0001.jpg") },
            new BatchSettings { OutputMode = "external", OutputRoot = imgOut, ImageProfile = "photo" });
        var imgBatch = imgService.CurrentBatch;
        if (imgBatch is not null)
        {
            var imgRunner = new EngineRunner(imgState, repoRoot, logs);
            var imgArgs = imgRunner.BuildArguments(imgBatch,
                new RunGroup { Segments = imgBatch.Segments.ToArray() }, "mirror-img", "p.json", "r.json", "c.flag");
            var imgInputs = imgBatch.Segments.Sum(s => s.Inputs.Count);
            Add("图片批", "一图一段，但派发仍合成一个 -InputListPath（不再每图一个输入根）",
                imgBatch.Segments.Count == 2 && imgBatch.Segments.All(s => s.Inputs.Count == 1) && imgInputs == 2
                && imgArgs.Contains("-InputListPath") && !imgArgs.Contains("-InputPath"),
                $"段数={imgBatch.Segments.Count} / 文件={imgInputs} / 列表={imgArgs.Contains("-InputListPath")}");
            var imgRoot = MediaKinds.CommonAncestor(new[] { Path.Combine(dirA, "IMG_0001.jpg"), Path.Combine(dirB, "IMG_0001.jpg") });
            Add("图片批", "同名图的镜像根是父目录（产物按相对路径落盘，不撞名）",
                string.Equals(imgRoot, MediaKinds.Normalize(work), StringComparison.OrdinalIgnoreCase)
                && string.Equals(imgBatch.Settings.MirrorRoot, imgRoot, StringComparison.OrdinalIgnoreCase),
                $"根={imgBatch.Settings.MirrorRoot}");
        }

        // 稳定判定：N 个刚写入的文件只等一轮窗口，而不是每个文件各睡一次
        var stableDir = Path.Combine(work, "in-stable");
        Directory.CreateDirectory(stableDir);
        WriteDummy(stableDir, "s1.mp4");
        WriteDummy(stableDir, "s2.mp4");
        WriteDummy(stableDir, "s3.mp4");
        var stableStore = new QueueStore(Path.Combine(state, "stable"));
        using var stableService = new QueueService(stableStore, repoRoot, logs);
        var sw = System.Diagnostics.Stopwatch.StartNew();
        stableService.Add(new[] { stableDir });
        sw.Stop();
        Add("稳定判定", "一次 Add 只等一轮稳定窗口（3 个新文件 ≈ 2 秒，不是 6 秒）",
            sw.Elapsed < TimeSpan.FromSeconds(4.5), $"{sw.Elapsed.TotalSeconds:0.0}s");

        CoreRetentionChecks(state, repoRoot, logs);
        CoreHistoryChecks();
    }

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
        var retrySegment = retryService.CurrentBatch?.Segments.FirstOrDefault();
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

    private static void WaitForIdle(QueueService service, TimeSpan timeout)
    {
        var deadline = DateTime.UtcNow + timeout;
        while (DateTime.UtcNow < deadline)
        {
            var batch = service.CurrentBatch;
            if (batch is null || !batch.HasActiveSegments()) return;
            Thread.Sleep(300);
        }
    }

    /// <summary>50ms 一跳地等条件成立；SpinWait.SpinUntil 在等进程启动这类长等待上会空转烧 CPU。</summary>
    private static bool WaitUntil(Func<bool> predicate, TimeSpan timeout)
    {
        var deadline = DateTime.UtcNow + timeout;
        while (DateTime.UtcNow < deadline)
        {
            if (predicate()) return true;
            Thread.Sleep(50);
        }
        return predicate();
    }

    // ---------------- 工具 ----------------

    private static string MakeDir(string root, string name)
    {
        var dir = Path.Combine(root, name);
        Directory.CreateDirectory(dir);
        return dir;
    }

    private static void WriteDummy(string dir, string name)
    {
        var path = Path.Combine(dir, name);
        File.WriteAllBytes(path, Encoding.UTF8.GetBytes("fbe-selftest " + name));
    }

    private static string MakeTempUnsupported(string dir)
    {
        var path = Path.Combine(dir, "note.pdf");
        File.WriteAllBytes(path, Encoding.UTF8.GetBytes("%PDF-1.4 fbe-selftest"));
        return path;
    }

    private static Dictionary<string, string> SnapshotHashes(string root)
    {
        var map = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        if (!Directory.Exists(root)) return map;
        foreach (var file in Directory.GetFiles(root, "*", SearchOption.AllDirectories))
        {
            using var stream = File.OpenRead(file);
            map[file] = Convert.ToHexString(SHA256.HashData(stream));
        }
        return map;
    }

    /// <summary>
    /// 这台机器上有没有可用的 libvips（V3.29.94）。
    /// 口径与 `Compress-Image.ps1` 的 `Resolve-VipsTools` 对齐：`VIPS_HOME`（含"安装根"写法）
    /// 与 PATH 两个来源，且 `vipsheader.exe` 必须与 `vips.exe` 同目录——引擎在两处不一致时是
    /// 直接拒绝，不跨目录拼版本。
    /// 为什么需要这个探针：`selftest --engines` 在只装了 ffmpeg 的新机器上会把图片链路判成
    /// FAIL（引擎起不来），把"缺一个可选依赖"报成"自检有 2 项失败"。缺 libvips 时判不了，
    /// 如实降级成 SKIP 才是对的。
    /// </summary>
    private static (bool Ok, string Detail) ProbeVips()
    {
        var candidates = new List<string>();
        var home = Environment.GetEnvironmentVariable("VIPS_HOME");
        if (!string.IsNullOrWhiteSpace(home))
        {
            candidates.Add(Path.Combine(home, "bin", "vips.exe"));
            candidates.Add(Path.Combine(home, "vips.exe"));
        }
        var pathVar = Environment.GetEnvironmentVariable("PATH") ?? "";
        foreach (var dir in pathVar.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
        {
            var trimmed = dir.Trim().Trim('"');
            if (trimmed.Length == 0) continue;
            candidates.Add(Path.Combine(trimmed, "vips.exe"));
        }

        foreach (var candidate in candidates)
        {
            bool exists;
            try { exists = File.Exists(candidate); }
            catch (Exception ex) when (ex is ArgumentException or IOException or UnauthorizedAccessException) { continue; }
            if (!exists) continue;
            var toolDir = Path.GetDirectoryName(candidate) ?? "";
            var header = Path.Combine(toolDir, "vipsheader.exe");
            if (!File.Exists(header))
            {
                return (false, $"找到 {candidate}，但同目录没有 vipsheader.exe（引擎拒绝跨目录拼版本）");
            }
            return (true, candidate);
        }
        return (false, "VIPS_HOME 与 PATH 都找不到 vips.exe（libvips 是图片链路的可选外部依赖，需单独安装）");
    }

    private static void RunFfmpeg(string arguments)    {
        var psi = new System.Diagnostics.ProcessStartInfo
        {
            FileName = "ffmpeg",
            Arguments = arguments,
            UseShellExecute = false,
            RedirectStandardError = true,
            RedirectStandardOutput = true,
            CreateNoWindow = true
        };
        using var process = System.Diagnostics.Process.Start(psi)!;
        process.StandardOutput.ReadToEnd();
        var err = process.StandardError.ReadToEnd();
        process.WaitForExit();
        if (process.ExitCode != 0)
        {
            throw new InvalidOperationException($"ffmpeg 生成素材失败（exit={process.ExitCode}）：{err}");
        }
    }

    /// <summary>
    /// V3.29.115：旁路 GPU 采样。两件事分开测——
    /// 参数解析（`--gpu-sample` / `--gpu-sample-dir`）与宿主行为（关着不起进程、脚本缺失只记状态、
    /// 开着按当前进程起一个、停得掉、停掉还能再起）。
    /// 宿主用例用桩脚本，不依赖真引擎与真实性能计数器：真计数器在 CI/无独显机器上可能没有。
    /// </summary>
    private static void CoreGpuSamplerChecks(string work, string repoRoot, string logs)
    {
        var parseOn = Program.Parse(new[] { "add", work, "--gpu-sample" });
        Add("GPU 采样", "--gpu-sample 打开开关且不要求目录",
            parseOn.Error is null && parseOn.GpuSample && parseOn.GpuSampleDir is null,
            parseOn.Error ?? $"enabled={parseOn.GpuSample} dir={parseOn.GpuSampleDir ?? "<null>"}");

        var explicitDir = Path.Combine(work, "gpu-samples-explicit");
        var parseDir = Program.Parse(new[] { "add", work, "--gpu-sample-dir", explicitDir });
        Add("GPU 采样", "--gpu-sample-dir 顺手打开开关并解析成绝对路径",
            parseDir.Error is null && parseDir.GpuSample
            && string.Equals(parseDir.GpuSampleDir, Path.GetFullPath(explicitDir), StringComparison.OrdinalIgnoreCase),
            parseDir.Error ?? parseDir.GpuSampleDir ?? "<null>");

        var parseMissing = Program.Parse(new[] { "add", work, "--gpu-sample-dir" });
        Add("GPU 采样", "--gpu-sample-dir 缺参数在解析阶段就拒",
            parseMissing.Error is not null && parseMissing.Error.Contains("--gpu-sample-dir"),
            parseMissing.Error ?? "<没有报错>");

        var runner = new EngineRunner(new QueueStore(Path.Combine(work, "gpu-sampler-state")), repoRoot, logs);
        using var host = new GpuSamplerHost();

        var disabledDir = Path.Combine(work, "gpu-disabled");
        var disabledStarted = host.EnsureStarted(repoRoot, runner.PwshPath, logs, disabledDir);
        Add("GPU 采样", "开关关着时不启进程、也不建目录",
            !disabledStarted && host.State == "disabled" && !Directory.Exists(disabledDir),
            $"started={disabledStarted} state={host.State}");

        var emptyRepo = Path.Combine(work, "gpu-empty-repo");
        Directory.CreateDirectory(emptyRepo);
        host.Options = GpuSamplerOptions.EnabledWith(null);
        var missingStarted = host.EnsureStarted(emptyRepo, runner.PwshPath, logs, Path.Combine(work, "gpu-missing"));
        Add("GPU 采样", "仓库里没有采样脚本时判 script-missing，不抛异常",
            !missingStarted && host.State == "script-missing",
            $"started={missingStarted} state={host.State} detail={host.Detail}");

        var stubRepo = Path.Combine(work, "gpu-stub-repo");
        Directory.CreateDirectory(stubRepo);
        File.WriteAllText(Path.Combine(stubRepo, "Measure-Gpu-Counters.ps1"), """
            param(
                [int]$DurationSeconds = 10,
                [int]$IntervalSeconds = 1,
                [int]$FollowProcessId = 0,
                [int]$FollowGraceSeconds = 3,
                [string]$EngineScope = 'followed',
                [string]$SessionId = '',
                [string]$OutputDirectory = '',
                [string]$StopFilePath = ''
            )
            # V3.29.116 桩：跟真脚本一样看哨兵文件收尾，收尾时写一份 summary，
            # 这样自检验的是"优雅停止 → 读到成绩单"的真链路，而不是喂一段假 JSON。
            # V3.29.118：把宿主传进来的 PID/范围/会话号落盘，自检据此确认"跟随"和"统计"已经分开。
            Set-Content -LiteralPath (Join-Path $OutputDirectory 'invocation.txt') -Value @(
                "pid=$FollowProcessId", "scope=$EngineScope", "session=$SessionId")
            $i = 0
            while ($i -lt $DurationSeconds) {
                if ($StopFilePath -and (Test-Path -LiteralPath $StopFilePath)) { break }
                Start-Sleep -Milliseconds 300
                $i++
            }
            @{
                sampleCount = 2
                durationSeconds = 1.2
                sessionId = $SessionId
                engineScope = $EngineScope
                engines = @{
                    videoencode = @{ Count = 2; Mean = 40; P95 = 60; Max = 61.5 }
                    video = @{ Count = 2; Mean = 12; P95 = 18; Max = 19.7 }
                }
                gpuMemoryMb = @{ Count = 2; Mean = 5000; P95 = 6000; Max = 6144 }
                thermal = @{ hotspotC = @{ Count = 0; Mean = $null; P95 = $null; Max = $null } }
                follow = @{ stopReason = 'stop-file' }
                csv = (Join-Path $OutputDirectory 'samples.csv')
            } | ConvertTo-Json -Depth 5 |
                Set-Content -LiteralPath (Join-Path $OutputDirectory 'gpu-summary-20260101-000000.json')
            """);
        var stubDir = Path.Combine(work, "gpu-stub-out");
        var started = host.EnsureStarted(stubRepo, runner.PwshPath, logs, stubDir);
        var firstSessionDir = host.OutputDirectory;
        Add("GPU 采样", "开着开关时按当前进程起一个采样器并建会话目录",
            started && host.State == "running"
            && firstSessionDir is not null && Directory.Exists(firstSessionDir)
            && firstSessionDir.StartsWith(Path.Combine(stubDir, "session-"), StringComparison.OrdinalIgnoreCase)
            && File.Exists(Path.Combine(firstSessionDir, "sampler.log")),
            $"started={started} state={host.State} dir={firstSessionDir}");

        // V3.29.118：队列跟的是自己的 PID（判断何时停），引擎统计必须整卡（-EngineScope all），
        // 两者不能再共用一个 PID——编码在 ffmpeg 子进程里，按队列 PID 过滤会把编码负载滤光。
        var invocationPath = Path.Combine(firstSessionDir ?? stubDir, "invocation.txt");
        for (var wait = 0; wait < 40 && !File.Exists(invocationPath); wait++) Thread.Sleep(50);
        var invocation = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        if (File.Exists(invocationPath))
        {
            foreach (var line in File.ReadAllLines(invocationPath))
            {
                var at = line.IndexOf('=');
                if (at > 0) invocation[line[..at].Trim()] = line[(at + 1)..].Trim();
            }
        }
        invocation.TryGetValue("pid", out var pidArg);
        invocation.TryGetValue("scope", out var scopeArg);
        invocation.TryGetValue("session", out var sessionArg);
        Add("GPU 采样", "跟随 PID 只用于存活判定，GPU 引擎统计按整卡（-EngineScope all + 每次会话 ID）",
            pidArg == Environment.ProcessId.ToString()
            && scopeArg == "all"
            && !string.IsNullOrEmpty(sessionArg) && sessionArg.Length >= 8,
            invocation.Count == 0 ? "<没有 invocation.txt>" :
                $"pid={pidArg} scope={scopeArg} session={sessionArg} hostPid={Environment.ProcessId}");

        var stoppedReport = host.Stop("selftest");
        Add("GPU 采样", "停止后状态落 stopped 且进程已退出",
            host.State == "stopped" && !host.IsRunning,
            $"state={host.State} detail={host.Detail}");

        Add("GPU 采样", "优雅停止后读回 summary（拍数/编码峰值/通用 video 峰值/显存/停止原因），Max 为 null 也不整份作废",
            stoppedReport is not null && stoppedReport.SampleCount == 2
            && Math.Abs((stoppedReport.PeakEncodePercent ?? 0) - 61.5) < 0.01
            && Math.Abs((stoppedReport.PeakVideoPercent ?? 0) - 19.7) < 0.01
            && Math.Abs((stoppedReport.PeakMemoryMb ?? 0) - 6144) < 0.01
            && stoppedReport.MaxTempC is null
            && stoppedReport.StopReason == "stop-file",
            stoppedReport is null
                ? "<没有成绩单>"
                : $"拍={stoppedReport.SampleCount} 编码={stoppedReport.PeakEncodePercent} 视频={stoppedReport.PeakVideoPercent} 显存={stoppedReport.PeakMemoryMb} 温度={stoppedReport.MaxTempC?.ToString() ?? "<null>"} 原因={stoppedReport.StopReason}");

        var sampleSuffix = QueueTui.GpuSampleSuffix(new GpuSampleSummary
        {
            SampleCount = 12,
            PeakEncodePercent = 61.5,
            PeakVideoPercent = 19.7,
            PeakMemoryMb = 6144,
            MaxTempC = 73.5
        });
        Add("GPU 采样", "批次行摘要按拍数/编码/视频/显存/温度顺序拼，缺的读数不占位",
            sampleSuffix.Contains("12 拍") && sampleSuffix.Contains("编码 61.5%")
            && sampleSuffix.Contains("视频 19.7%")
            && sampleSuffix.Contains("显存 6.0 GB") && sampleSuffix.Contains("73.5℃")
            && QueueTui.GpuSampleSuffix(null) == ""
            && QueueTui.GpuSampleSuffix(new GpuSampleSummary { SampleCount = 1, PeakMemoryMb = 2048 })
                == "    GPU 1 拍 / 显存 2.0 GB",
            sampleSuffix.Trim());

        // V3.29.118：第一批成功、第二批启动失败（输出路径是个文件）——第二批绝不能捡第一批的成绩单。
        var blockedDir = Path.Combine(work, "gpu-blocked-dir");
        File.WriteAllText(blockedDir, "not a directory");
        var blockedStarted = host.EnsureStarted(stubRepo, runner.PwshPath, logs, blockedDir);
        var staleReport = host.Stop("batch-2");
        Add("GPU 采样", "上一批成功、这一批启动失败时 Stop 返回 null，不回填旧成绩单",
            !blockedStarted && host.State == "start-failed" && staleReport is null
            && host.Report is null,
            $"started={blockedStarted} state={host.State} report={(staleReport is null ? "<null>" : staleReport.SampleCount.ToString())}");
        File.Delete(blockedDir);

        // V3.29.118：固定 --gpu-sample-dir 时目录会复用。别人（上一批/外部）写的 summary 即使更新，
        // 只要 sessionId 对不上就不能当本次成绩。
        var foreignRepo = Path.Combine(work, "gpu-foreign-repo");
        Directory.CreateDirectory(foreignRepo);
        File.WriteAllText(Path.Combine(foreignRepo, "Measure-Gpu-Counters.ps1"), """
            param(
                [int]$DurationSeconds = 10,
                [int]$IntervalSeconds = 1,
                [int]$FollowProcessId = 0,
                [int]$FollowGraceSeconds = 3,
                [string]$EngineScope = 'followed',
                [string]$SessionId = '',
                [string]$OutputDirectory = '',
                [string]$StopFilePath = ''
            )
            while (-not ($StopFilePath -and (Test-Path -LiteralPath $StopFilePath))) { Start-Sleep -Milliseconds 200 }
            @{
                sampleCount = 99
                durationSeconds = 1
                sessionId = 'foreign-session'
                engines = @{ video = @{ Count = 1; Mean = 99; P95 = 99; Max = 99 } }
                follow = @{ stopReason = 'stop-file' }
            } | ConvertTo-Json -Depth 5 |
                Set-Content -LiteralPath (Join-Path $OutputDirectory 'gpu-summary-20260101-000001.json')
            """);
        var foreignDir = Path.Combine(work, "gpu-foreign-out");
        var foreignStarted = host.EnsureStarted(foreignRepo, runner.PwshPath, logs, foreignDir);
        var foreignReport = host.Stop("batch-3");
        Add("GPU 采样", "目录复用时会话 ID 对不上的 summary 不被当成本批成绩",
            foreignStarted && foreignReport is null,
            $"started={foreignStarted} report={(foreignReport is null ? "<null>" : foreignReport.SampleCount.ToString())}");

        // V3.29.118：AMD 通用 video 指标从成绩单 → 回填对象 → 快照落盘 → TUI 全链路都要在。
        var videoReport = new GpuSamplerReport(12, 60, null, 19.7, 2.1, 6144, null, "batch-done", null, null);
        var videoSummary = GpuSampleSummary.FromReport(videoReport);
        var store = new QueueStore(Path.Combine(work, "gpu-persist"));
        var persistSnapshot = new QueueSnapshot { SchemaVersion = QueueStore.CurrentSchemaVersion };
        persistSnapshot.History.Add(new Batch { GpuSample = videoSummary });
        store.Save(persistSnapshot);
        var persisted = store.Load().History.Single().GpuSample;
        var videoSuffix = QueueTui.GpuSampleSuffix(persisted);
        Add("GPU 采样", "AMD 通用 video 从成绩单回填、落快照到 TUI 都保留为独立指标",
            videoSummary.PeakEncodePercent is null
            && Math.Abs((videoSummary.PeakVideoPercent ?? 0) - 19.7) < 0.01
            && persisted is not null
            && Math.Abs((persisted.PeakVideoPercent ?? 0) - 19.7) < 0.01
            && videoSuffix.Contains("视频 19.7%") && !videoSuffix.Contains("编码"),
            persisted is null
                ? "<没有落盘>"
                : $"编码={persisted.PeakEncodePercent?.ToString() ?? "<null>"} 视频={persisted.PeakVideoPercent} 行={videoSuffix.Trim()}");

        // V3.29.121：成绩单必须回填到"开跑时登记的那个批次"。停止采样要等采样器自己收尾（最多十几秒），
        // 这期间用户追加任务会先把已完成批次归档进历史、再让新批次成为 CurrentBatch；旧实现回填时读
        // CurrentBatch，旧批次的统计就被写进了新批次（历史记录污染）。
        var backfillStore = new QueueStore(Path.Combine(work, "gpu-backfill"));
        var archivedBatch = new Batch { Id = "gpubackfill0001", MediaKind = MediaKind.Video };
        archivedBatch.Segments.Add(new Segment { Inputs = { @"D:\in\a.mp4" }, State = SegmentState.Completed });
        var freshBatch = new Batch { Id = "gpubackfill0002", MediaKind = MediaKind.Video };
        freshBatch.Segments.Add(new Segment { Inputs = { @"D:\in\b.mp4" }, State = SegmentState.Pending });
        backfillStore.Save(new QueueSnapshot
        {
            CurrentBatch = freshBatch,
            History = new List<Batch> { archivedBatch }
        });
        using (var backfillService = new QueueService(backfillStore, repoRoot, logs))
        {
            var originWritten = backfillService.BackfillGpuSample(archivedBatch.Id,
                new GpuSampleSummary { SampleCount = 7, PeakEncodePercent = 61.5 }, out var originDetail);
            var unknownWritten = backfillService.BackfillGpuSample("nosuchbatch0000",
                new GpuSampleSummary { SampleCount = 3 }, out var unknownDetail);
            var noIdWritten = backfillService.BackfillGpuSample(null,
                new GpuSampleSummary { SampleCount = 3 }, out _);
            var reloaded = backfillStore.Load();
            var reloadedArchived = reloaded.History.Single(b => b.Id == archivedBatch.Id).GpuSample;
            Add("GPU 采样", "成绩单按开跑时登记的批次 ID 回填：归档批次拿到数据，停止期间新建的当前批次不被写",
                originWritten && originDetail is null
                && reloadedArchived is not null && reloadedArchived.SampleCount == 7
                && reloaded.CurrentBatch?.GpuSample is null
                && !unknownWritten && unknownDetail is not null
                && !noIdWritten,
                $"归档={(reloadedArchived is null ? "<null>" : reloadedArchived.SampleCount.ToString())}" +
                $" 当前={(reloaded.CurrentBatch?.GpuSample is null ? "<null>" : "有数据")}" +
                $" 未知ID={unknownDetail ?? "<null>"}");
        }

        var restarted = host.EnsureStarted(stubRepo, runner.PwshPath, logs, stubDir);
        Add("GPU 采样", "停掉之后还能为下一批重新起一个（新会话用独立子目录，不覆盖上一批文件）",
            restarted && host.State == "running"
            && host.OutputDirectory is not null && host.OutputDirectory != firstSessionDir,
            $"started={restarted} state={host.State} dir1={firstSessionDir} dir2={host.OutputDirectory}");
        host.Stop("selftest-cleanup");
    }
}

