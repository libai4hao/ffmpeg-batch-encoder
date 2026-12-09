using System.Diagnostics;
using System.Globalization;
using System.Text;

namespace Fbe.Queue.Core;

/// <summary>预检里单个文件的一行结论。</summary>
public sealed class PreflightFile
{
    public string Path { get; init; } = "";
    public MediaKind Kind { get; init; }
    public string Status { get; init; } = "";
    public string? SkipReason { get; init; }
    public string? PlannedEncoder { get; init; }
    public long? SourceBytes { get; init; }
    public double? DurationSeconds { get; init; }
    public string? PixelFormat { get; init; }
    public string? ResolutionClass { get; init; }

    /// <summary>引擎认为这个文件不会产出新产物（SKIPPED_*）。没有引擎结论（图片/音频）时为 false。</summary>
    public bool PredictedSkip =>
        (!string.IsNullOrEmpty(Status) && Status.StartsWith("SKIPPED_", StringComparison.OrdinalIgnoreCase))
        || (!string.IsNullOrEmpty(SkipReason) && SkipReason.StartsWith("SKIPPED_", StringComparison.OrdinalIgnoreCase));
}

/// <summary>
/// 一次预检的汇总。纯数据 + 一个纯函数 <see cref="Recount"/>，界面与 CLI 都只读它，
/// 自检也断言同一套口径，不靠读屏幕猜。
/// </summary>
public sealed class PreflightReport
{
    public List<PreflightFile> Files { get; } = new();

    /// <summary>没被收进来的路径（.torrent / .url / 不稳定 / 在输出根里）。和"警告"分开：
    /// 动漫目录里十几个 .torrent 能把真正该看的提醒挤到看不见。</summary>
    public List<string> Rejected { get; } = new();

    public List<string> Warnings { get; } = new();

    /// <summary>
    /// 真正的启动阻断：输出方式没定、输出根不可写、没有任何可处理的媒体。
    /// 这些不修好，派发一定失败或一定做错，所以必须拦。
    /// </summary>
    public List<string> Blocking { get; } = new();

    /// <summary>
    /// 预检自身不可用（V3.29.13）：引擎 -Plan 起不来、超时、没吐结果。
    /// 与 <see cref="Blocking"/> 分开——**不阻断开始**（PRD R10："预检失败不阻断开始"）。
    /// 代价是 GPU/CPU 统计与 ETA 不完整，不影响队列按请求参数跑。
    /// </summary>
    public List<string> PlanUnavailable { get; } = new();

    public string StyleId { get; set; } = "";
    public int VideoCount { get; set; }
    public int ImageCount { get; set; }
    public int AudioCount { get; set; }
    public int GpuCount { get; set; }
    public int CpuCount { get; set; }
    public int UnknownEncoderCount { get; set; }
    public int SkipCount { get; set; }
    public long SourceBytes { get; set; }
    public double EstimatedSeconds { get; set; }
    public string EstimateBasis { get; set; } = "";

    /// <summary>能不能开始：只看启动阻断。</summary>
    public bool Ok => Blocking.Count == 0;

    /// <summary>计划信息是否完整（有结论且没有技术性失败）；不完整只影响统计与估时。</summary>
    public bool PlanComplete => PlanUnavailable.Count == 0 && Files.Count > 0;

    public int TotalCount => Files.Count;

    /// <summary>
    /// 按 files[] 重算计数与估时。AMF 与 x265 的"倍速"是经验值，只用来给数量级，
    /// 因此 <see cref="EstimateBasis"/> 必须一起显示——预检不该假装自己做过 benchmark。
    /// </summary>
    public void Recount()
    {
        GpuCount = CpuCount = UnknownEncoderCount = SkipCount = 0;
        SourceBytes = 0;
        double seconds = 0;

        foreach (var file in Files)
        {
            SourceBytes += file.SourceBytes ?? 0;
            if (file.Kind != MediaKind.Video) continue;   // 图片/音频没有引擎结论，不参与编码器统计
            if (file.PredictedSkip) { SkipCount++; continue; }

            var encoder = (file.PlannedEncoder ?? "").Trim().ToLowerInvariant();
            double speed;
            switch (encoder)
            {
                case "amf-hevc": GpuCount++; speed = 3.0; break;
                case "x265": CpuCount++; speed = 0.5; break;
                default: UnknownEncoderCount++; speed = 0.5; break;
            }

            if (file.DurationSeconds is > 0)
            {
                seconds += file.DurationSeconds.Value / (speed * ResolutionFactor(file.ResolutionClass));
            }
        }

        EstimatedSeconds = seconds;
        EstimateBasis = "粗估（非完成时间承诺）：AMF 3.0x / x265 0.5x，1080p 基准，按分辨率档位折算";
    }

    /// <summary>
    /// 分辨率折算系数。必须按引擎给出的完整类名精确匹配：类名取值只有
    /// SD_BELOW_720P / HD_720P_CLASS / FHD_1080P_CLASS / QHD_1440P_CLASS / UHD_4K_PLUS_CLASS 五个，
    /// 用 Contains("720") 会把 SD_BELOW_720P 误判成 720p 档，用 Contains("2160") 则永远匹配不到
    /// UHD_4K_PLUS_CLASS（3.5 成了死代码）。
    /// 系数本身是经验值、方向未经各档实测校准（见 Performance-Estimates.md），
    /// 所以 EstimateBasis 必须标成"粗估"，不能让界面把它当承诺。
    /// </summary>
    private static double ResolutionFactor(string? resolutionClass) => resolutionClass switch
    {
        "UHD_4K_PLUS_CLASS" => 3.5,
        "QHD_1440P_CLASS" => 2.2,
        "FHD_1080P_CLASS" => 1.0,
        "HD_720P_CLASS" => 0.6,
        _ => 0.5
    };
}

public sealed class PreflightOptions
{
    public BatchSettings Settings { get; init; } = new();

    /// <summary>模式 id 或别名（live / movie / anime / mmd），只用于提示，不改变 Settings。</summary>
    public string StyleId { get; init; } = "";

    public bool Recursive { get; init; } = true;

    /// <summary>稳定判定窗口。预检默认 0：只看不改，没必要为一份报告等两秒。</summary>
    public int StableSeconds { get; init; }

    public int PlanTimeoutSeconds { get; init; } = 900;
}

/// <summary>
/// 预检（V3.29.0 FR-1）：扫描 → 校验输出 → 对视频跑一次引擎 -Plan → 汇总。
/// 只覆盖视频：图片与音频引擎的 -WhatIf 是 Write-Host 文本，没有机读结果（PRD D6），
/// 这两类只报数量与目标目录，绝不编造"跳过几个"。
/// </summary>
public sealed class PreflightService
{
    private readonly QueueStore _store;
    private readonly EngineRunner _runner;
    private readonly string _logDir;

    public PreflightService(QueueStore store, string repoRoot, string logDir)
    {
        _store = store;
        _logDir = logDir;
        _runner = new EngineRunner(store, repoRoot, logDir);
    }

    /// <summary>
    /// 包版本偏差（V3.29.55，§4.6）：主版本不同 → 预检直接判"不可行"（不给出能跑的计划），
    /// 次版本不同 → 写进报告的 Warnings。预检不走 `EngineRunner.RunAsync`，所以这里单独判一次。
    /// </summary>
    public PackVersionCheck? PackVersion { get; set; }

    public PreflightReport Run(IEnumerable<string> paths, PreflightOptions options, CancellationToken cancellationToken = default)
    {
        var settings = options.Settings;
        var report = new PreflightReport { StyleId = options.StyleId };

        var inputs = new List<string>();
        foreach (var p in paths) inputs.AddRange(MediaKinds.SplitInputLine(p));

        if (inputs.Count == 0) report.Blocking.Add("没有给出路径。");
        if (OutputSettings.NeedsDecision(settings))
        {
            report.Blocking.Add(OutputSettings.IsUnset(settings)
                ? "输出方式未设置：先选「输出到源目录」或「指定目录」再预检。"
                : "输出模式是「指定目录」，但输出根为空。");
        }
        else if (OutputSettings.IsExternal(settings))
        {
            var problem = ProbeOutputRoot(settings.OutputRoot);
            if (problem is not null) report.Blocking.Add($"输出根不可写：{problem}");
        }

        if (report.Blocking.Count > 0) return report;

        // V3.29.55（§4.6）：包版本偏差。Block 进 Blocking（预检说"别跑"），Warn 进 Warnings。
        if (PackVersion is { Level: PackVersionLevel.Block } blocked) report.Blocking.Add(blocked.Message);
        else if (PackVersion is { Level: PackVersionLevel.Warn } warned) report.Warnings.Add(warned.Message);
        if (report.Blocking.Count > 0) return report;

        cancellationToken.ThrowIfCancellationRequested();

        var scan = new ImportService().Scan(inputs, new ImportOptions
        {
            Recursive = options.Recursive,
            StableSeconds = options.StableSeconds,
            StableSamples = 1,
            OutputRoot = OutputSettings.IsExternal(settings) ? settings.OutputRoot : null
        }, cancellationToken);

        report.VideoCount = scan.CountOf(MediaKind.Video);
        report.ImageCount = scan.CountOf(MediaKind.Image);
        report.AudioCount = scan.CountOf(MediaKind.Audio);

        foreach (var reject in scan.Rejected)
        {
            report.Rejected.Add($"{reject.Path}（{reject.Message}）");
        }

        if (report.VideoCount == 0 && report.ImageCount == 0 && report.AudioCount == 0)
        {
            report.Blocking.Add("这次输入里没有可处理的媒体文件。");
            return report;
        }

        if (report.VideoCount == 0)
        {
            report.Warnings.Add("这批没有视频，预检只做了路径与输出校验（图片/音频没有机读计划）。");
            report.Recount();
            return report;
        }

        // 按卷分组：-InputListPath 要求条目同卷，队列派发也是这么分的（V3.26.1）。
        var videos = scan.Candidates.Where(c => c.Kind == MediaKind.Video).ToList();
        foreach (var volumeGroup in videos.GroupBy(c => VolumeOf(c.Path), StringComparer.OrdinalIgnoreCase))
        {
            cancellationToken.ThrowIfCancellationRequested();
            var plan = RunPlanForVolume(volumeGroup.ToList(), settings, options, cancellationToken);
            if (plan.Unavailable is not null)
            {
                // V3.29.13：技术性失败只降级报告，不拦开始（PRD R10）。
                report.PlanUnavailable.Add(plan.Unavailable);
                continue;
            }
            report.Files.AddRange(plan.Files);
            report.Warnings.AddRange(plan.Warnings);
        }

        // 图片/音频出一行占位结论，界面才能显示"有 3 个图片，未预检"。
        foreach (var candidate in scan.Candidates.Where(c => c.Kind != MediaKind.Video))
        {
            report.Files.Add(new PreflightFile
            {
                Path = candidate.Path,
                Kind = candidate.Kind,
                Status = "NOT_PREFLIGHTED",
                SourceBytes = candidate.Length
            });
        }

        AnnotateStyle(report, options.StyleId);

        // 只有"既没有文件结论、也没有技术性失败记录"才算真的没拿到东西（那是程序缺陷）。
        // 有 PlanUnavailable 时说明白"计划不完整"，让调用方自己决定怎么展示。
        if (report.Files.Count == 0 && report.Blocking.Count == 0 && report.PlanUnavailable.Count == 0)
        {
            report.Blocking.Add("预检没有拿到任何文件结论。");
        }

        report.Recount();
        return report;
    }

    /// <summary>动漫先沿用 movie 一档、参数未定稿：报告里点明，避免把临时值当成结论。</summary>
    private static void AnnotateStyle(PreflightReport report, string styleId)
    {
        var preset = Modes.Find(styleId);
        if (preset is null) return;
        report.StyleId = preset.Id;
        if (preset.Temporary)
        {
            // 放最前面：这条是"别把临时值当结论"的提醒，不该排在文件级噪音后面。
            report.Warnings.Insert(0, $"「{preset.Label}」的参数还是临时的：沿用 {preset.VideoProfile} 的 profile 与 AMF QP {preset.AmfQpI}/{preset.AmfQpP}，样片扫描定稿后会变。");
        }
    }

    /// <summary>
    /// 只有"这台机器上真会遇到、且换个时机重试也一样的"运行时故障才降级成预检不可用：
    /// 目录建不出来（权限/盘满）、进程起不来（pwsh 被删、句柄耗尽）。
    /// <see cref="OutOfMemoryException"/> 与 <see cref="AccessViolationException"/> 不属于此类——
    /// 它们说明进程本身已经不可信，静默降级只会把"内存耗尽"伪装成 UI 上一行小字，然后整批
    /// 按错误参数继续跑。这两类原样抛给上层，让调用方看见真正的故障。
    /// </summary>
    private static bool IsRecoverablePlanFailure(Exception ex) =>
        ex is not OutOfMemoryException && ex is not AccessViolationException;

    /// <summary>
    /// 降级路径也要留证据：UI 上只有"预检不可用（XxxException）：消息"一行，日志里没有栈的话，
    /// 事后分不清是 pwsh 路径配错、磁盘满还是别的。写到 &lt;日志根&gt;\preflight-errors.log，
    /// 一条预检一行；写不进去就算了（这条路径本身就是"写东西失败"），不能盖过原始故障。
    /// </summary>
    private void TracePlanFailure(string jobId, Exception ex)
    {
        try
        {
            Directory.CreateDirectory(_logDir);
            var line = $"[{DateTimeOffset.UtcNow:o}] {jobId} {ex}{Environment.NewLine}{Environment.NewLine}";
            File.AppendAllText(Path.Combine(_logDir, "preflight-errors.log"), line, new UTF8Encoding(false));
        }
        catch
        {
            // best-effort：日志写不了不影响降级本身
        }
    }

    private sealed class PlanChunk
    {
        public List<PreflightFile> Files { get; init; } = new();
        public List<string> Warnings { get; init; } = new();

        /// <summary>技术性失败（起不来 / 超时 / 没结果）：降级成"计划不可用"，不阻断开始。</summary>
        public string? Unavailable { get; init; }
    }

    /// <summary>预检目录保留策略：留最近 20 份、且不超过 7 天，免得 -Plan 每跑一次就在 jobs 下留一个目录。</summary>
    private const int PreflightDirsKeep = 20;
    private static readonly TimeSpan PreflightDirMaxAge = TimeSpan.FromDays(7);

    private PlanChunk RunPlanForVolume(List<ImportCandidate> candidates, BatchSettings settings,
        PreflightOptions options, CancellationToken cancellationToken)
    {
        var files = new List<PreflightFile>();
        var warnings = new List<string>();
        var jobId = "preflight-" + Guid.NewGuid().ToString("N")[..12];

        var batch = new Batch { MediaKind = MediaKind.Video, Settings = settings.Clone() };
        var segments = candidates
            .Select(c => new Segment { Inputs = { c.Path }, Kind = MediaKind.Video })
            .ToList();
        var group = new RunGroup { Segments = segments };

        var jobDir = Path.Combine(_logDir, "jobs", jobId);
        var progressPath = Path.Combine(jobDir, "progress.jsonl");
        var resultPath = Path.Combine(jobDir, "result.json");
        var cancelPath = Path.Combine(jobDir, "cancel.flag");
        var consoleLog = Path.Combine(jobDir, "pwsh-console.log");

        PrunePreflightDirs();

        List<string> args;
        try
        {
            args = _runner.BuildArguments(batch, group, jobId, progressPath, resultPath, cancelPath);
        }
        catch (InvalidOperationException ex)
        {
            DiscardJobDir(jobDir);
            return new PlanChunk { Unavailable = $"无法构造预检命令：{ex.Message}" };
        }

        // -Plan 只做计划不落产物；与 -QueueResultPath 同用已在 V3.28.1 实测通过。
        args.Add("-Plan");

        var exitCode = 0;
        string tail = "";
        try
        {
            Directory.CreateDirectory(jobDir);
            exitCode = RunProcess(_runner.PwshPath, args, jobDir, consoleLog, options.PlanTimeoutSeconds,
                cancellationToken, out tail);
        }
        catch (OperationCanceledException)
        {
            // 取消要原样冒上去，调用方靠它区分"没结论"和"预检坏了"。
            DiscardJobDir(jobDir);
            throw;
        }
        catch (Exception ex) when (IsRecoverablePlanFailure(ex))
        {
            // V3.29.25：预检的契约是"失败只降级、不阻断"。建目录失败（权限/盘满）或进程起不来
            // （pwsh 被删、句柄不足）以前会直接把异常抛给 UI，整条预检链路跟着断。这里统一降级成
            // Unavailable，让调用方照常展示"预检不可用"。
            // V3.29.36：降级不等于失明——先把栈落到日志，再收摊（DiscardJobDir 会把 jobDir 删掉，
            // 所以证据写在 _logDir 下的固定文件里）。
            TracePlanFailure(jobId, ex);
            DiscardJobDir(jobDir);
            return new PlanChunk { Unavailable = $"视频预检不可用（{ex.GetType().Name}）：{ex.Message}" };
        }

        // 取消：这次没结论，也不算失败。临时目录丢掉，异常交给调用方收尾。
        if (exitCode == PreflightCancelledExit)
        {
            DiscardJobDir(jobDir);
            cancellationToken.ThrowIfCancellationRequested();
            return new PlanChunk { Unavailable = "预检已取消。" };
        }

        var dto = EngineRunner.ReadResult(resultPath);

        if (dto is null)
        {
            return new PlanChunk
            {
                Unavailable = $"视频预检没有拿到结果（exit={exitCode}）：{tail}（日志：{consoleLog}）"
            };
        }

        if (exitCode != 0 && dto.Files.Count == 0)
        {
            return new PlanChunk
            {
                Unavailable = $"视频预检失败（exit={exitCode}）：{dto.SkipReason ?? tail}（日志：{consoleLog}）"
            };
        }

        var byPath = new Dictionary<string, PreflightFile>(StringComparer.OrdinalIgnoreCase);
        foreach (var f in dto.Files)
        {
            var item = new PreflightFile
            {
                Path = f.Path,
                Kind = MediaKind.Video,
                Status = f.Status,
                SkipReason = f.SkipReason,
                PlannedEncoder = f.PlannedEncoder,
                SourceBytes = f.SourceBytes,
                DurationSeconds = f.DurationSeconds,
                PixelFormat = f.PixelFormat,
                ResolutionClass = f.ResolutionClass
            };
            files.Add(item);
            byPath[Normalize(item.Path)] = item;
        }

        foreach (var candidate in candidates)
        {
            if (!byPath.ContainsKey(Normalize(candidate.Path)))
            {
                warnings.Add($"预检漏了这个视频：{candidate.Path}（引擎 files[] 里没有）");
            }
        }

        // 成功：结果已读进内存，临时目录（progress/result/console 日志）没有保留价值。
        // 失败的分支上面直接 return，目录留着当证据，由 PrunePreflightDirs 兜底回收。
        DiscardJobDir(jobDir);

        return new PlanChunk { Files = files, Warnings = warnings };
    }

    private static string Normalize(string path)
    {
        try { return Path.GetFullPath(path); }
        catch { return path; }
    }

    private static string VolumeOf(string path)
    {
        try { return (Path.GetPathRoot(Path.GetFullPath(path)) ?? "").ToUpperInvariant(); }
        catch { return ""; }
    }

    /// <summary>
    /// 输出根可写性由"跑队列的这个进程"亲自回答：跨进程能写、本进程被 ACL/应用控制挡住是常事
    /// （fbe-queue probe 的存在理由，见 Program.ProbeCommand）。
    /// </summary>
    private static string? ProbeOutputRoot(string root)
    {
        if (string.IsNullOrWhiteSpace(root)) return "路径为空";
        try
        {
            Directory.CreateDirectory(root);
            var probe = Path.Combine(root, ".fbe-preflight-" + Guid.NewGuid().ToString("N")[..8]);
            Directory.CreateDirectory(probe);
            Directory.Delete(probe, true);
            return null;
        }
        catch (Exception ex)
        {
            return $"{root}（{ex.GetType().Name}: {ex.Message}）";
        }
    }

    /// <summary>预检被取消时的返回码，与 ffmpeg/pwsh 的正常退出码区分开。</summary>
    public const int PreflightCancelledExit = 130;

    /// <summary>
    /// 跑一次引擎 -Plan。输出走两条路：内存只留末尾 ≤8 KB 做报错摘要，完整输出追加到
    /// jobDir 里的 pwsh-console.log（同样有 8 MB 上限）——以前是无限 StringBuilder，
    /// 一个大目录的预检能把进程内存顶上去。
    /// </summary>
    private static int RunProcess(string pwsh, List<string> args, string workDir, string consoleLog,
        int timeoutSeconds, CancellationToken cancellationToken, out string tail)
    {
        tail = "";
        var psi = new ProcessStartInfo(pwsh)
        {
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            CreateNoWindow = true,
            WorkingDirectory = workDir
        };
        foreach (var a in args) psi.ArgumentList.Add(a);

        using var process = new Process { StartInfo = psi };

        const int tailLimit = 8 * 1024;
        const long logLimit = 8L * 1024 * 1024;
        var buffer = new StringBuilder();
        var logLock = new object();
        var logBytes = 0L;
        var logTruncated = false;
        StreamWriter? log = null;
        try
        {
            log = new StreamWriter(new FileStream(consoleLog, FileMode.Append, FileAccess.Write, FileShare.ReadWrite),
                new UTF8Encoding(false)) { AutoFlush = false };
        }
        catch { log = null; /* 日志写不了不能让预检停摆：内存摘要还在 */ }

        void Capture(string? line)
        {
            if (line is null) return;
            lock (buffer)
            {
                buffer.AppendLine(line);
                if (buffer.Length > tailLimit * 2) buffer.Remove(0, buffer.Length - tailLimit);
            }

            lock (logLock)
            {
                if (log is null || logTruncated) return;
                try
                {
                    log.WriteLine(line);
                    logBytes += line.Length + 2;
                    if (logBytes >= logLimit)
                    {
                        logTruncated = true;
                        log.WriteLine("…（输出超过 8 MB，后续已截断）");
                        log.Flush();
                    }
                }
                catch { /* 磁盘满/占用：丢掉这一行，不影响进程本身 */ }
            }
        }

        process.OutputDataReceived += (_, e) => Capture(e.Data);
        process.ErrorDataReceived += (_, e) => Capture(e.Data);

        try
        {
            process.Start();
            process.BeginOutputReadLine();
            process.BeginErrorReadLine();

            var deadline = Environment.TickCount64 + Math.Max(10, timeoutSeconds) * 1000L;
            while (!process.WaitForExit(200))
            {
                if (cancellationToken.IsCancellationRequested)
                {
                    KillTree(process);
                    WaitBounded(process, 5000);
                    tail = "预检已取消";
                    return PreflightCancelledExit;
                }
                if (Environment.TickCount64 >= deadline)
                {
                    KillTree(process);
                    WaitBounded(process, 5000);
                    tail = "预检超时，已终止";
                    return 124;
                }
            }
            process.WaitForExit();   // 再等一次，让异步读取把最后几行吐完
        }
        catch (Exception ex)
        {
            tail = ex.Message;
            return 1;
        }
        finally
        {
            lock (logLock)
            {
                try { log?.Flush(); } catch { /* 忽略 */ }
                try { log?.Dispose(); } catch { /* 忽略 */ }
            }
        }

        lock (buffer)
        {
            var text = buffer.ToString().Trim();
            if (text.Length > 400) text = text[^400..];
            tail = text.Replace("\r", "").Replace("\n", " | ");
        }
        return process.ExitCode;
    }

    private static void KillTree(Process process)
    {
        try { if (!process.HasExited) process.Kill(entireProcessTree: true); } catch { /* 已经退出 */ }
    }

    private static void WaitBounded(Process process, int milliseconds)
    {
        try { process.WaitForExit(milliseconds); } catch { /* 忽略 */ }
    }

    /// <summary>删掉一份预检临时目录；删不掉（被占用/权限）就留给保留策略下次回收。</summary>
    private static void DiscardJobDir(string jobDir)
    {
        try { if (Directory.Exists(jobDir)) Directory.Delete(jobDir, true); } catch { /* 尽力而为 */ }
    }

    /// <summary>
    /// 预检目录保留：只留最近 <see cref="PreflightDirsKeep"/> 份、且不超过 <see cref="PreflightDirMaxAge"/>。
    /// 只动 jobs 下 preflight- 前缀的目录，队列真实任务的 job 目录一个都不碰。
    /// </summary>
    private void PrunePreflightDirs()
    {
        try
        {
            var jobsDir = Path.Combine(_logDir, "jobs");
            if (!Directory.Exists(jobsDir)) return;
            var dirs = new DirectoryInfo(jobsDir).GetDirectories("preflight-*")
                .OrderByDescending(d => d.LastWriteTimeUtc)
                .ToList();
            var cutoff = DateTime.UtcNow - PreflightDirMaxAge;
            for (var i = 0; i < dirs.Count; i++)
            {
                if (i < PreflightDirsKeep && dirs[i].LastWriteTimeUtc >= cutoff) continue;
                try { dirs[i].Delete(true); } catch { /* 正在被别的预检用着就算了 */ }
            }
        }
        catch { /* 清理失败不影响预检 */ }
    }
}
