using System.Text;
namespace Fbe.Queue.Core;

public sealed partial class QueueService
{
    internal static void ApplyGroupOutcomeLocked(RunGroup group, EngineOutcome outcome)
    {
        // V3.29.54（§4.6）：契约不兼容的整组结果一律不入账。哪怕 result 里带着 SUCCESS 的 files[]，
        // 也不按它落"完成"——字段口径都未必认得，产物也未必是这一版能续跑的东西。
        if (!string.IsNullOrWhiteSpace(outcome.ContractError))
        {
            MarkRejected(group.Segments, outcome, "引擎契约不兼容：");
            return;
        }

        // V3.29.55：主版本不同的派发在起进程前就被拒了，段要说"没跑过"，而不是"结果文件缺失"。
        if (!string.IsNullOrWhiteSpace(outcome.DispatchRefused))
        {
            MarkRejected(group.Segments, outcome, "");
            return;
        }

        // 引擎没给逐文件结果（V3.24 之前的引擎）且只有一个段：退回批次级判定，行为与旧版一致。
        // 但若这一段已经被 file-done 落了终态，就继续走下面的逐段逻辑，别让批次级判定把它覆盖掉。
        if (outcome.Files.Count == 0 && group.Segments.Count == 1 && !group.Segments[0].State.IsTerminal())
        {
            ApplyOutcomeLocked(group.Segments[0], outcome);
            return;
        }

        var byPath = new Dictionary<string, EngineFileResult>(StringComparer.OrdinalIgnoreCase);
        foreach (var file in outcome.Files)
        {
            var key = SafeFullPath(file.Path);
            if (key is null) continue;
            byPath[key] = file;
        }

        var cancelled = !outcome.Abandoned &&
                        (outcome.Killed ||
                         outcome.ExitCode == 90 ||
                         string.Equals(outcome.Status, "cancelled", StringComparison.OrdinalIgnoreCase));

        foreach (var segment in group.Segments)
        {
            segment.FinishedUtc ??= DateTime.UtcNow;
            segment.ExitCode = outcome.ExitCode;
            segment.EngineStatus = outcome.Status;
            segment.RunId = outcome.RunId;
            segment.ManifestPath = outcome.ManifestPath;

            EngineFileResult? file = null;
            foreach (var input in segment.Inputs)
            {
                var key = SafeFullPath(input);
                if (key is not null && byPath.TryGetValue(key, out var hit)) { file = hit; break; }
            }

            // 引擎在运行中已经用 file-done 给出结局的段（V3.27.0）：result.json 缺失时
            // 不能再按"没跑过"改判 Failed/Interrupted。已经完成/失败的文件是真结局。
            var earlyDone = segment.State.IsTerminal() && segment.State != SegmentState.Cancelled;

            var note = new StringBuilder();
            if (outcome.Abandoned) note.Append("强杀后进程仍未退出，已放弃等待（可能有残留进程与临时文件）；");
            else if (outcome.Killed) note.Append("取消超时，进程树已终止；");
            if (outcome.ResultMissing)
            {
                note.Append("result.json 缺失；");
                if (!string.IsNullOrWhiteSpace(outcome.ErrorTail)) note.Append($"引擎报错：{outcome.ErrorTail}；");
            }
            if (outcome.LogPath is not null) note.Append($"日志 {outcome.LogPath}");

            if (file is not null)
            {
                segment.OutputPath = file.Output;
                segment.SkipReason = file.SkipReason;
                // 逐文件 status 才是"跳过/完成"的机器口径（V3.26.1）；reason 只做展示。
                segment.FileStatus = file.Status;
                segment.ValidationLevel = file.ValidationLevel;
                var detail = new StringBuilder();
                if (!string.IsNullOrWhiteSpace(file.Status)) detail.Append($"引擎状态={file.Status}；");
                if (!string.IsNullOrWhiteSpace(file.SkipReason)) detail.Append($"原因={file.SkipReason}；");
                if (!string.IsNullOrWhiteSpace(file.ValidationLevel)) detail.Append($"验证={file.ValidationLevel}；");
                segment.Message = (detail.ToString() + note).TrimEnd('；');
                segment.State = ClassifyFileStatus(file.Status);
            }
            else if (earlyDone)
            {
                segment.Message = ("逐文件事件已给出结局，保留该状态；" + note).TrimEnd('；');
            }
            else if (outcome.Abandoned)
            {
                // 强杀没生效：不能记 Cancelled（会让人以为"已按要求停掉"），也不能记 Failed（引擎没说失败）。
                segment.Message = ("取消后进程未能终止，状态未确认；" + note).TrimEnd('；');
                segment.State = SegmentState.Interrupted;
            }
            else if (cancelled)
            {
                segment.Message = ("分组在处理到该文件之前被取消；" + note).TrimEnd('；');
                segment.State = SegmentState.Cancelled;
            }
            else
            {
                segment.Message = ("引擎结果里没有该文件的记录；" + note).TrimEnd('；');
                segment.State = SegmentState.Failed;
            }
        }
    }

    /// <summary>把引擎的逐文件状态映射成段状态。口径与引擎自己的统计一致：
    /// SUCCESS/COMPLETED/PLANNED 视为完成；普通 SKIPPED_* 视为 Skipped；
    /// FAILED 与四种"需人工处理"的 SKIPPED_*（INVALID/STALE/UNTRACKED_EXISTING、LOCKED）视为失败。</summary>
    internal static SegmentState ClassifyFileStatus(string status)
    {
        var s = (status ?? "").Trim().ToUpperInvariant();
        if (s is "SUCCESS" or "COMPLETED" or "PLANNED") return SegmentState.Completed;
        if (s is "SKIPPED_INVALID_EXISTING" or "SKIPPED_STALE_EXISTING" or "SKIPPED_UNTRACKED_EXISTING" or "SKIPPED_LOCKED") return SegmentState.Failed;
        if (s.StartsWith("SKIPPED")) return SegmentState.Skipped;
        return SegmentState.Failed;
    }

    private static string? SafeFullPath(string? path)
    {
        if (string.IsNullOrWhiteSpace(path)) return null;
        try { return Path.GetFullPath(path); }
        catch { return null; }
    }

    /// <summary>失败段补一行"能看懂的原因"：优先引擎给的 skipReason，其次日志尾部，最后才是拼接出来的 Message。</summary>
    private static void FillFailureReasonsLocked(RunGroup group, string? engineTail)
    {
        foreach (var segment in group.Segments.Where(s => s.State == SegmentState.Failed))
        {
            var reason = new[] { segment.SkipReason, segment.FailureReason, engineTail, segment.Message }
                .FirstOrDefault(v => !string.IsNullOrWhiteSpace(v));
            segment.FailureReason = reason?.Trim();
        }
    }

    /// <summary>
    /// 补齐源/产物字节数。进度行里的 outputBytes 是编码中的临时文件大小，发布后不一定等于最终产物，
    /// 所以完成的段一律以磁盘上的真实产物为准；读不到就保持原值（宁可没比率，也不报一个错数字）。
    /// </summary>
    private static void HydrateMetricsLocked(RunGroup group)
    {
        foreach (var segment in group.Segments)
        {
            if (segment.State is not (SegmentState.Completed or SegmentState.Skipped)) continue;
            if (segment.SourceBytes is null or <= 0 && segment.Inputs.Count == 1)
            {
                segment.SourceBytes = TryFileLength(segment.Inputs[0]);
            }
            if (segment.OutputBytes is null or <= 0 && !string.IsNullOrWhiteSpace(segment.OutputPath))
            {
                segment.OutputBytes = TryFileLength(segment.OutputPath);
            }
        }
    }

    private static long? TryFileLength(string path)
    {
        try
        {
            var info = new FileInfo(path);
            return info.Exists ? info.Length : null;
        }
        catch
        {
            return null;
        }
    }

    /// <summary>
    /// 结果不予采信（V3.29.54 起用于契约不兼容，V3.29.55 起也用于"派发被拒"）：整组判失败并写明原因。
    /// 不保留引擎给的 Outcome/SkipReason——那份结果本身就不被承认，照抄只会误导。
    /// </summary>
    private static void MarkRejected(IEnumerable<Segment> segments, EngineOutcome outcome, string prefix)
    {
        var reason = outcome.ContractError ?? outcome.DispatchRefused;
        foreach (var segment in segments)
        {
            segment.FinishedUtc ??= DateTime.UtcNow;
            segment.ExitCode = outcome.ExitCode;
            segment.EngineStatus = outcome.Status;
            segment.RunId = outcome.RunId;
            segment.State = SegmentState.Failed;
            segment.FailureReason = reason;
            segment.Message = (prefix + reason
                + (outcome.LogPath is null ? "" : $"（日志 {outcome.LogPath}）")).TrimEnd('；');
        }
    }

    private static void ApplyOutcomeLocked(Segment segment, EngineOutcome outcome)
    {
        if (!string.IsNullOrWhiteSpace(outcome.ContractError))
        {
            MarkRejected(new[] { segment }, outcome, "引擎契约不兼容：");
            return;
        }

        if (!string.IsNullOrWhiteSpace(outcome.DispatchRefused))
        {
            MarkRejected(new[] { segment }, outcome, "");
            return;
        }

        segment.FinishedUtc = DateTime.UtcNow;
        segment.ExitCode = outcome.ExitCode;
        segment.EngineStatus = outcome.Status;
        // 单段组退回批次级判定：批次 status 就是这一段的 status（图片引擎没有 files[]）。
        segment.FileStatus = outcome.Status;
        segment.OutputPath = outcome.Output;
        segment.SkipReason = outcome.SkipReason;
        segment.ManifestPath = outcome.ManifestPath;
        segment.ValidationLevel = outcome.ValidationLevel;
        segment.RunId = outcome.RunId;

        var note = new StringBuilder();
        if (outcome.Abandoned) note.Append("强杀后进程仍未退出，已放弃等待（可能有残留进程与临时文件）；");
        else if (outcome.Killed) note.Append("取消超时，进程树已终止；");
        if (outcome.ResultMissing) note.Append("result.json 缺失；");
        if (!string.IsNullOrWhiteSpace(outcome.SkipReason)) note.Append($"skipReason={outcome.SkipReason}；");
        if (!string.IsNullOrWhiteSpace(outcome.ValidationLevel)) note.Append($"验证={outcome.ValidationLevel}；");
        if (outcome.LogPath is not null) note.Append($"日志 {outcome.LogPath}");
        segment.Message = note.ToString().TrimEnd('；');

        segment.State = outcome.Abandoned
            ? SegmentState.Interrupted
            : outcome.Killed
                ? SegmentState.Cancelled
                : outcome.ExitCode == 90 || string.Equals(outcome.Status, "cancelled", StringComparison.OrdinalIgnoreCase)
                    ? SegmentState.Cancelled
                    : outcome.ExitCode == 0
                        ? SegmentState.Completed
                        : SegmentState.Failed;
    }

    /// <summary>
    /// 快照落盘重试：只对 IO/权限这类瞬时错误退避重试，4 次仍失败就回报一次，
    /// 主流程继续（内存状态还在，下次变更会再试）。抽成纯函数便于故障注入自检。
    /// </summary>
    internal static bool TrySaveWithRetry(Action save, Action<Exception> onFinalFailure)
    {
        for (var attempt = 1; attempt <= 4; attempt++)
        {
            try
            {
                save();
                return true;
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                if (attempt < 4)
                {
                    Thread.Sleep(50 * attempt);
                    continue;
                }
                onFinalFailure(ex);
                return false;
            }
        }
        return false;
    }

    /// <summary>
    /// 进度回调里的落盘必须永不外泄：EngineRunner.ReadProgress 把 onProgress 放在 try 里，
    /// 回调一旦抛出它就返回旧 offset，同一段 progress 会被无限重放、进度解析永久停在那儿，
    /// 后续的 file-done 再也读不到。改动前这个回调是空 lambda，不可能抛；现在它会落盘，
    /// 所以任何异常（序列化、事件处理器、已释放的 store）都要在这里吞掉并留一条事件。
    /// 抽成 internal static 便于自检直接灌异常验证。
    /// </summary>
    internal static void RunProgressSave(Action save, Action<Exception> onFailure)
    {
        try
        {
            save();
        }
        catch (Exception ex)
        {
            try { onFailure(ex); } catch { /* 记录失败同样不能影响编码 */ }
        }
    }
}
