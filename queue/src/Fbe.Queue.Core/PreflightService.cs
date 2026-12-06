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
    public List<string> Blocking { get; } = new();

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

    public bool Ok => Blocking.Count == 0;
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

    public PreflightReport Run(IEnumerable<string> paths, PreflightOptions options)
    {
        var settings = options.Settings;
        var report = new PreflightReport { StyleId = options.StyleId };

        var inputs = new List<string>();
        foreach (var p in paths) inputs.AddRange(MediaKinds.SplitInputLine(p));

        if (inputs.Count == 0) report.Blocking.Add("没有给出路径。");
        if (OutputSettings.NeedsDecision(settings))
        {
            report.Blocking.Add(OutputSettings.IsUnset(settings)
                ? "输出方式未设置：先选「源文件旁」或「指定目录」再预检。"
                : "输出模式是「指定目录」，但输出根为空。");
        }
        else if (OutputSettings.IsExternal(settings))
        {
            var problem = ProbeOutputRoot(settings.OutputRoot);
            if (problem is not null) report.Blocking.Add($"输出根不可写：{problem}");
        }

        if (report.Blocking.Count > 0) return report;

        var scan = new ImportService().Scan(inputs, new ImportOptions
        {
            Recursive = options.Recursive,
            StableSeconds = options.StableSeconds,
            StableSamples = 1,
            OutputRoot = OutputSettings.IsExternal(settings) ? settings.OutputRoot : null
        });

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
            var plan = RunPlanForVolume(volumeGroup.ToList(), settings, options);
            if (plan.Blocking is not null)
            {
                report.Blocking.Add(plan.Blocking);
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

        if (report.Files.Count == 0 && report.Blocking.Count == 0)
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

    private sealed class PlanChunk
    {
        public List<PreflightFile> Files { get; init; } = new();
        public List<string> Warnings { get; init; } = new();
        public string? Blocking { get; init; }
    }

    private PlanChunk RunPlanForVolume(List<ImportCandidate> candidates, BatchSettings settings, PreflightOptions options)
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
        Directory.CreateDirectory(jobDir);

        List<string> args;
        try
        {
            args = _runner.BuildArguments(batch, group, jobId, progressPath, resultPath, cancelPath);
        }
        catch (InvalidOperationException ex)
        {
            return new PlanChunk { Blocking = $"无法构造预检命令：{ex.Message}" };
        }

        // -Plan 只做计划不落产物；与 -QueueResultPath 同用已在 V3.28.1 实测通过。
        args.Add("-Plan");

        var exitCode = RunProcess(_runner.PwshPath, args, jobDir, options.PlanTimeoutSeconds, out var tail);
        var dto = EngineRunner.ReadResult(resultPath);

        if (dto is null)
        {
            return new PlanChunk
            {
                Blocking = $"视频预检没有拿到结果（exit={exitCode}）：{tail}"
            };
        }

        if (exitCode != 0 && dto.Files.Count == 0)
        {
            return new PlanChunk { Blocking = $"视频预检失败（exit={exitCode}）：{dto.SkipReason ?? tail}" };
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

    private static int RunProcess(string pwsh, List<string> args, string workDir, int timeoutSeconds, out string tail)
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
        var buffer = new StringBuilder();
        process.OutputDataReceived += (_, e) => { if (e.Data is not null) lock (buffer) buffer.AppendLine(e.Data); };
        process.ErrorDataReceived += (_, e) => { if (e.Data is not null) lock (buffer) buffer.AppendLine(e.Data); };

        try
        {
            process.Start();
            process.BeginOutputReadLine();
            process.BeginErrorReadLine();
            if (!process.WaitForExit(Math.Max(10, timeoutSeconds) * 1000))
            {
                try { process.Kill(entireProcessTree: true); } catch { /* 已经退出 */ }
                tail = "预检超时，已终止";
                return 124;
            }
            process.WaitForExit();
        }
        catch (Exception ex)
        {
            tail = ex.Message;
            return 1;
        }

        lock (buffer)
        {
            var text = buffer.ToString().Trim();
            if (text.Length > 400) text = text[^400..];
            tail = text.Replace("\r", "").Replace("\n", " | ");
        }
        return process.ExitCode;
    }
}
