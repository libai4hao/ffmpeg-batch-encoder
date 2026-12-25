using System.Text.Json;

namespace Fbe.Queue.Core;

/// <summary>
/// 引擎 progress JSONL 一行的不可变快照（V3.29.126，Phase 2；评估 3.4）。
/// <see cref="EngineRunner"/> 只负责解析成这个值对象，不再直接改 <see cref="Segment"/>；
/// 真正的状态写入统一走 <see cref="QueueService.ApplyProgressLocked"/>（队列锁内）。
/// </summary>
internal sealed record EngineProgressUpdate(
    string? Stage,
    string? Source,
    double? Percent,
    double? Fps,
    double? Speed,
    double? EtaSeconds,
    int? Index,
    int? Total,
    string? Encoder,
    string? Status,
    string? SkipReason,
    string? Output,
    string? ValidationLevel,
    long? SourceBytes,
    long? OutputBytes,
    double? Celsius,
    double? UtilPercent)
{
    /// <summary>解析一行 JSON；空行、非 JSON、坏行返回 null（进度坏行只影响显示，不影响任务）。</summary>
    public static EngineProgressUpdate? TryParse(string line)
    {
        if (line.Length == 0 || line[0] != '{') return null;
        try
        {
            using var doc = JsonDocument.Parse(line);
            var root = doc.RootElement;

            string? stage = null, source = null, encoder = null, status = null, skipReason = null, output = null, validationLevel = null;
            double? percent = null, fps = null, speed = null, eta = null, celsius = null, utilPercent = null;
            int? index = null, total = null;
            long? sourceBytes = null, outputBytes = null;

            if (root.TryGetProperty("stage", out var stageEl) && stageEl.ValueKind == JsonValueKind.String)
                stage = stageEl.GetString();
            if (root.TryGetProperty("celsius", out var celsiusEl) && celsiusEl.ValueKind == JsonValueKind.Number)
                celsius = celsiusEl.GetDouble();
            if (root.TryGetProperty("source", out var sourceEl) && sourceEl.ValueKind == JsonValueKind.String)
                source = sourceEl.GetString();
            if (root.TryGetProperty("percent", out var percentEl) && percentEl.ValueKind == JsonValueKind.Number)
                percent = percentEl.GetDouble();
            if (root.TryGetProperty("index", out var indexEl) && indexEl.ValueKind == JsonValueKind.Number)
                index = indexEl.GetInt32();
            if (root.TryGetProperty("total", out var totalEl) && totalEl.ValueKind == JsonValueKind.Number)
                total = totalEl.GetInt32();
            if (root.TryGetProperty("fps", out var fpsEl) && fpsEl.ValueKind == JsonValueKind.Number)
                fps = fpsEl.GetDouble();
            if (root.TryGetProperty("speed", out var speedEl) && speedEl.ValueKind == JsonValueKind.Number)
                speed = speedEl.GetDouble();
            if (root.TryGetProperty("etaSeconds", out var etaEl) && etaEl.ValueKind == JsonValueKind.Number)
                eta = etaEl.GetDouble();
            if (root.TryGetProperty("encoder", out var encoderEl) && encoderEl.ValueKind == JsonValueKind.String)
                encoder = encoderEl.GetString();
            if (root.TryGetProperty("status", out var statusEl) && statusEl.ValueKind == JsonValueKind.String)
                status = statusEl.GetString();
            if (root.TryGetProperty("skipReason", out var reasonEl) && reasonEl.ValueKind == JsonValueKind.String)
                skipReason = reasonEl.GetString();
            if (root.TryGetProperty("output", out var outputEl) && outputEl.ValueKind == JsonValueKind.String)
                output = outputEl.GetString();
            if (root.TryGetProperty("validationLevel", out var validationEl) && validationEl.ValueKind == JsonValueKind.String)
                validationLevel = validationEl.GetString();
            if (root.TryGetProperty("sourceBytes", out var sb) && sb.ValueKind == JsonValueKind.Number)
                sourceBytes = sb.GetInt64();
            if (root.TryGetProperty("outputBytes", out var ob) && ob.ValueKind == JsonValueKind.Number)
                outputBytes = ob.GetInt64();
            // V3.29.101：利用率节流的等待记录（gpu-util-wait）。占用百分比走单独的 util 字段，
            // 不复用 percent——percent 是"本文件编码到几成"，两条线混用会让进度条跳回去。
            if (root.TryGetProperty("util", out var utilEl) && utilEl.ValueKind == JsonValueKind.Number)
                utilPercent = utilEl.GetDouble();

            return new EngineProgressUpdate(stage, source, percent, fps, speed, eta, index, total, encoder,
                status, skipReason, output, validationLevel, sourceBytes, outputBytes, celsius, utilPercent);
        }
        catch
        {
            return null;
        }
    }

    /// <summary>进度行的 stage 是不是"针对某一个文件"的。批次级事件（温控、整批探针）不按 source 归属。</summary>
    public static bool IsFileScopedStage(string? stage) =>
        string.Equals(stage, "file-start", StringComparison.OrdinalIgnoreCase)
        || string.Equals(stage, "file-done", StringComparison.OrdinalIgnoreCase);

    /// <summary>
    /// 把一条解析好的进度应用到组内段上。调用方必须持有队列状态锁（<see cref="QueueService.ApplyProgressLocked"/>），
    /// 否则会回到评估 3.4 的"进度字段在锁外写"。
    /// </summary>
    public void ApplyToGroup(RunGroup group, Action<string, string>? onProtocolError = null)
    {
        // 引擎的 percent 是整批口径 ((index-1)+p)/total；归到单段时换算回本文件的百分比。
        // 行里带 source 时只写给那一段，避免"组里每个段都显示同一个百分比"。
        var targets = group.Segments;
        if (!string.IsNullOrWhiteSpace(Source))
        {
            var matched = group.Segments
                .Where(s => s.Inputs.Any(i => string.Equals(NormalizeForCompare(i), NormalizeForCompare(Source), StringComparison.OrdinalIgnoreCase)))
                .ToList();
            if (matched.Count > 0)
            {
                targets = matched;
            }
            else if (IsFileScopedStage(Stage))
            {
                // 引擎报的文件不在这个组里（版本错配、路径被改写、组被重新分块）。
                // 回退到整组会让一条 file-done 把全组都标成完成并写上同一个输出路径，
                // 所以整行丢弃并报协议错误，让组按引擎 result 的真实结局收场。
                onProtocolError?.Invoke(Stage ?? "(无 stage)", Source);
                return;
            }
        }
        var percent = Percent;
        if (targets.Count < group.Segments.Count && percent.HasValue && Index.HasValue && Total is > 0)
        {
            percent = Math.Clamp(percent.Value * Total.Value - (Index.Value - 1) * 100.0, 0.0, 100.0);
        }

        foreach (var segment in targets)
        {
            if (Stage is not null) segment.Stage = Stage;
            if (percent.HasValue)
            {
                // V3.29.142：重叠校验流水线会在下一个文件编码期间提前写出上一个文件的 publish/completed；
                // 队列进度只允许前进（特别是单段组或同段复用场景），迟到/乱序的边界百分比不能把进度条拉回去。
                var isBoundaryStage = string.Equals(Stage, "publish", StringComparison.OrdinalIgnoreCase)
                    || string.Equals(Stage, "completed", StringComparison.OrdinalIgnoreCase);
                if (!isBoundaryStage || percent.Value >= segment.Percent)
                {
                    segment.Percent = percent.Value;
                }
            }
            if (Fps.HasValue) segment.Fps = Fps.Value;
            if (Speed.HasValue) segment.Speed = Speed.Value;
            if (EtaSeconds.HasValue) segment.EtaSeconds = EtaSeconds.Value;
            if (Encoder is not null) segment.Encoder = Encoder;
            if (SourceBytes.HasValue) segment.SourceBytes = SourceBytes.Value;
            if (OutputBytes.HasValue) segment.OutputBytes = OutputBytes.Value;

            // FR-9：温控等待是一条真实进度记录（引擎在文件边界写），队列据此显示"降温等待"，
            // 而不是让用户对着不动的百分比猜是不是卡死了。thermal-resume 清掉等待态。
            if (string.Equals(Stage, "thermal-wait", StringComparison.OrdinalIgnoreCase))
            {
                segment.WaitingFor = Celsius is { } c ? $"降温等待 {c:0.#}℃" : "降温等待";
                segment.LastProgressUtc = DateTime.UtcNow;
            }
            else if (string.Equals(Stage, "thermal-resume", StringComparison.OrdinalIgnoreCase))
            {
                segment.WaitingFor = null;
                segment.LastProgressUtc = DateTime.UtcNow;
            }
            else if (string.Equals(Stage, "gpu-util-wait", StringComparison.OrdinalIgnoreCase))
            {
                // V3.29.101：利用率节流时 ffmpeg 被挂起，停止输出进度。不写这条的话，界面
                // 会静默卡住几十秒（还有可能被 60 秒无进度判定当成卡死）。文案要与"降温等待"
                // 分得开：一个是散热，一个是显卡被占满。
                segment.WaitingFor = UtilPercent is { } u ? $"利用率等待 {u:0.#}%" : "利用率等待";
                segment.LastProgressUtc = DateTime.UtcNow;
            }
            else if (string.Equals(Stage, "gpu-util-resume", StringComparison.OrdinalIgnoreCase))
            {
                segment.WaitingFor = null;
                segment.LastProgressUtc = DateTime.UtcNow;
            }
            else
            {
                // 其它进度都是"任务在动"的证据：无进度计时从这里重新开始
                segment.LastProgressUtc = DateTime.UtcNow;
                if (segment.WaitingFor is not null && !string.Equals(Stage, "thermal-wait", StringComparison.OrdinalIgnoreCase))
                {
                    segment.WaitingFor = null;
                }
            }

            // V3.27.0：逐文件事件让分块组里的每张图/每个视频在引擎返回前就有结局。
            // 组内某个文件完成后再崩溃/强杀时，队列不会把已完成的文件一起改判中断。
            if (string.Equals(Stage, "file-start", StringComparison.OrdinalIgnoreCase))
            {
                segment.StartedUtc = DateTime.UtcNow;
            }
            else if (string.Equals(Stage, "file-done", StringComparison.OrdinalIgnoreCase))
            {
                segment.FinishedUtc = DateTime.UtcNow;
                if (!string.IsNullOrWhiteSpace(Status))
                {
                    segment.FileStatus = Status;
                    segment.State = QueueService.ClassifyFileStatus(Status);
                }
                if (SkipReason is not null) segment.SkipReason = SkipReason;
                if (Output is not null) segment.OutputPath = string.IsNullOrWhiteSpace(Output) ? null : Output;
                if (ValidationLevel is not null) segment.ValidationLevel = ValidationLevel;
            }
        }
    }

    /// <summary>路径比较用：完整路径、去尾分隔符、统一反斜杠。</summary>
    private static string NormalizeForCompare(string path)
    {
        try
        {
            var full = Path.GetFullPath(path);
            var root = Path.GetPathRoot(full);
            if (full.Length > (root?.Length ?? 0))
                full = full.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            return full;
        }
        catch
        {
            return path;
        }
    }
}