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
        service.LiveCurrentBatch!.Segments[0].State = SegmentState.Completed;
        service.UpdateDefaults(d => d.ConflictPolicy = "skip");
        var frozen = service.CurrentBatch!.Settings.ConflictPolicy;
        service.LiveCurrentBatch!.Segments[0].State = SegmentState.Pending;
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

        // 前两条同卷但在卷根分叉（common 塌缩为空）后，第三条跨盘仍必须判为跨根——旧实现用 break
        // 跳出循环，会漏掉对第三条的卷校验，错返 D:\。
        var collapseThenCrossDrive = MediaKinds.CommonAncestor(new[] { @"D:\Movies\x.mkv", @"D:\Anime\y.mkv", @"E:\z.mkv" });
        Add("公共根", "同卷先塌缩到盘根后，再遇跨盘仍返回空", collapseThenCrossDrive.Length == 0, $"返回「{collapseThenCrossDrive}」");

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
        var segs = service.LiveCurrentBatch!.Segments;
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

}
