namespace Fbe.Queue.Core;

/// <summary>
/// 一条"已处理文件"记录（V3.29.50）。
/// 粒度是 <see cref="Segment"/>：视频/音频一段就是一个文件，图片分块时一段可能带多个文件
/// （<see cref="Inputs"/> 全列出来，<see cref="DisplayName"/> 显示"首个 等 N 个"）。
/// 刻意不编造"每文件产物大小"：快照里只有段级的 <see cref="SourceBytes"/>/<see cref="OutputBytes"/>，
/// 分块段摊到每个文件就是假数，宁可给 null。
/// 只收终态段（完成 / 跳过 / 失败 / 取消 / 中断）——"已处理"不包含待处理与运行中。
/// </summary>
public sealed class HistoryEntry
{
    public string BatchId { get; init; } = "";
    public DateTime BatchCreatedUtc { get; init; }
    public string SegmentId { get; init; } = "";
    public int Attempt { get; init; }

    /// <summary>视频 / 图片 / 音频（混合批次按段各自的类型）。</summary>
    public MediaKind Kind { get; init; }

    /// <summary>建批时锁定的模式 Id（video / video-movie / image / audio…），老快照可能是空串。</summary>
    public string Mode { get; init; } = "";

    /// <summary>段状态：PASS 用的就是 <see cref="SegmentState"/> 的英文名。</summary>
    public SegmentState State { get; init; }

    /// <summary>
    /// 给人看也给人筛的状态：优先用引擎写的逐文件状态（<c>SUCCESS</c> / <c>SKIPPED_*</c> / <c>FAILED</c>），
    /// 没有就按段状态归一化（Completed→SUCCESS、Skipped→SKIPPED…）。见 <see cref="HistoryIndex.NormalizeStatus"/>。
    /// </summary>
    public string Status { get; init; } = "";

    /// <summary>本段涉及的全部输入文件（图片分块会多于一个）。</summary>
    public IReadOnlyList<string> Inputs { get; init; } = Array.Empty<string>();

    /// <summary>列表里显示的名字：单文件是文件名，多文件是"首个 等 N 个文件"。</summary>
    public string DisplayName { get; init; } = "";

    public string? OutputPath { get; init; }
    public long? SourceBytes { get; init; }
    public long? OutputBytes { get; init; }

    /// <summary>产物/源（百分数）；任一端缺失就是 null，不猜。</summary>
    public double? RatioPercent =>
        SourceBytes is > 0 && OutputBytes is > 0 ? OutputBytes.Value * 100.0 / SourceBytes.Value : null;

    public DateTime? StartedUtc { get; init; }
    public DateTime? FinishedUtc { get; init; }

    /// <summary>段耗时（秒）；两端都有才给。</summary>
    public double? Seconds =>
        StartedUtc is { } started && FinishedUtc is { } finished
            ? Math.Max(0, (finished - started).TotalSeconds)
            : null;

    /// <summary>跳过原因 / 失败原因 / 引擎消息里挑一句最能说明问题的，只给一行。</summary>
    public string? Note { get; init; }

    /// <summary>排序与时间过滤用的时刻：完成时间优先，其次开始，最后批次创建时间。</summary>
    public DateTime EffectiveUtc => FinishedUtc ?? StartedUtc ?? BatchCreatedUtc;
}

/// <summary>
/// 检索条件（V3.29.50）。所有条件都是 AND；空集合 = 不限制。
/// 时间一律是 UTC：命令行传本地时间，解析时换算好再进来。
/// </summary>
public sealed class HistoryQuery
{
    /// <summary>路径关键字：输入或输出路径包含它（不区分大小写），也可以拿批次号前缀来搜。</summary>
    public string? Keyword { get; set; }

    /// <summary>状态过滤：<c>SKIPPED</c> 这种前缀会命中所有 <c>SKIPPED_*</c>；见 <see cref="HistoryIndex.MatchesStatus"/>。</summary>
    public List<string> Statuses { get; } = new();

    public DateTime? SinceUtc { get; set; }
    public DateTime? UntilUtc { get; set; }

    /// <summary>批次 Id 前缀。</summary>
    public string? BatchId { get; set; }

    public MediaKind? Kind { get; set; }
    public string? Mode { get; set; }

    /// <summary>最多返回多少条（按时间从新到旧）；0 或负数 = 不限。</summary>
    public int Limit { get; set; } = 300;
}

/// <summary>
/// 已处理文件列表与检索（V3.29.50）：只聚合快照里现成的批次（当前批次 + 最近 30 个历史批次），
/// 不另建台账、不读引擎日志、不碰文件系统。
/// 这么定的理由：30 个之外的批次连 jobs 文件都被 <see cref="Retention"/> 删了，做成"永久台账"
/// 就得新增一份要自己清理的存储；而这批数据的用途是"刚才那个文件到底处理成什么样了"。
/// 真要跨月追溯，用引擎的 report-*.csv（按批次落在日志目录里）。
/// </summary>
public static class HistoryIndex
{
    /// <summary>
    /// 把快照摊成逐段记录并按时间从新到旧排好，再套用 <paramref name="query"/> 的过滤与上限。
    /// 当前批次与历史批次可能重复（批次开跑时会被插进 History），按 Id 去重。
    /// </summary>
    public static List<HistoryEntry> Collect(QueueSnapshot snapshot, HistoryQuery? query = null)
    {
        var settings = query ?? new HistoryQuery();
        var entries = new List<HistoryEntry>();
        var seenBatches = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        foreach (var batch in BatchesNewestFirst(snapshot))
        {
            if (!seenBatches.Add(batch.Id)) continue;
            if (!BatchMatches(batch, settings)) continue;

            foreach (var segment in batch.Segments)
            {
                if (!IsFinished(segment.State)) continue;

                var entry = ToEntry(batch, segment);
                if (!Matches(entry, settings)) continue;
                entries.Add(entry);
            }
        }

        entries.Sort((a, b) => b.EffectiveUtc.CompareTo(a.EffectiveUtc));
        if (settings.Limit > 0 && entries.Count > settings.Limit) entries = entries.GetRange(0, settings.Limit);
        return entries;
    }

    /// <summary>终态才算"已处理"：待处理与运行中不进列表。</summary>
    public static bool IsFinished(SegmentState state) => state is
        SegmentState.Completed or SegmentState.Skipped or SegmentState.Failed
        or SegmentState.Cancelled or SegmentState.Interrupted;

    /// <summary>
    /// 状态归一化：引擎逐文件状态优先（它是唯一能区分"完成但跳过"的口径），否则按段状态映射。
    /// 都转大写，方便命令行不区分大小写地筛。
    /// </summary>
    public static string NormalizeStatus(Segment segment)
    {
        if (!string.IsNullOrWhiteSpace(segment.FileStatus)) return segment.FileStatus.Trim().ToUpperInvariant();
        return segment.State switch
        {
            SegmentState.Completed => "SUCCESS",
            SegmentState.Skipped => "SKIPPED",
            SegmentState.Failed => "FAILED",
            SegmentState.Cancelled => "CANCELLED",
            SegmentState.Interrupted => "INTERRUPTED",
            SegmentState.Running => "RUNNING",
            _ => "PENDING"
        };
    }

    /// <summary>
    /// 状态匹配：完全相等，或"前缀 + 下划线"（<c>SKIPPED</c> 命中 <c>SKIPPED_NOT_SMALLER</c>）。
    /// 不做纯前缀匹配，否则 <c>FAIL</c> 会把 <c>FAILED</c> 和将来某个 <c>FAILED_AFTER_PUBLISH</c> 一起算进来——
    /// 那是想要的，而 <c>SKIP</c> 命中 <c>SKIPPED</c> 这种"少打一个字母也算"才是灾难。
    /// </summary>
    public static bool MatchesStatus(string status, IReadOnlyList<string> tokens)
    {
        if (tokens.Count == 0) return true;
        var value = status.Trim().ToUpperInvariant();
        foreach (var token in tokens)
        {
            var wanted = token.Trim().ToUpperInvariant();
            if (wanted.Length == 0) continue;
            if (string.Equals(value, wanted, StringComparison.Ordinal)) return true;
            if (value.StartsWith(wanted + "_", StringComparison.Ordinal)) return true;
        }
        return false;
    }

    /// <summary>把 <c>--status a,b;c</c> 拆成多个状态词；空串得到空表（= 不筛）。</summary>
    public static List<string> SplitStatuses(string? text)
    {
        var result = new List<string>();
        if (string.IsNullOrWhiteSpace(text)) return result;
        foreach (var part in text.Split(new[] { ',', ';', ' ', '\t' }, StringSplitOptions.RemoveEmptyEntries))
        {
            var token = part.Trim();
            if (token.Length == 0) continue;
            if (!result.Contains(token, StringComparer.OrdinalIgnoreCase)) result.Add(token);
        }
        return result;
    }

    private static IEnumerable<Batch> BatchesNewestFirst(QueueSnapshot snapshot)
    {
        if (snapshot.CurrentBatch is { } current) yield return current;
        foreach (var batch in snapshot.History ?? new List<Batch>()) yield return batch;
    }

    private static bool BatchMatches(Batch batch, HistoryQuery query)
    {
        if (!string.IsNullOrWhiteSpace(query.BatchId)
            && !batch.Id.StartsWith(query.BatchId.Trim(), StringComparison.OrdinalIgnoreCase)) return false;
        if (!string.IsNullOrWhiteSpace(query.Mode)
            && !string.Equals(batch.Settings.Mode, query.Mode.Trim(), StringComparison.OrdinalIgnoreCase)) return false;
        return true;
    }

    private static HistoryEntry ToEntry(Batch batch, Segment segment)
    {
        var inputs = segment.Inputs is { Count: > 0 } ? segment.Inputs.ToArray() : Array.Empty<string>();
        var name = inputs.Length switch
        {
            0 => "(空)",
            1 => Path.GetFileName(inputs[0]),
            _ => $"{Path.GetFileName(inputs[0])} 等 {inputs.Length} 个文件"
        };
        return new HistoryEntry
        {
            BatchId = batch.Id,
            BatchCreatedUtc = batch.CreatedUtc,
            SegmentId = segment.Id,
            Attempt = segment.Attempt,
            Kind = batch.KindOf(segment),
            Mode = batch.Settings.Mode,
            State = segment.State,
            Status = NormalizeStatus(segment),
            Inputs = inputs,
            DisplayName = name,
            OutputPath = segment.OutputPath,
            SourceBytes = segment.SourceBytes,
            OutputBytes = segment.OutputBytes,
            StartedUtc = segment.StartedUtc,
            FinishedUtc = segment.FinishedUtc,
            Note = FirstNonEmpty(segment.SkipReason, segment.FailureReason, segment.Message)
        };
    }

    private static bool Matches(HistoryEntry entry, HistoryQuery query)
    {
        if (query.Kind is { } kind && kind != MediaKind.None && entry.Kind != kind) return false;
        if (!MatchesStatus(entry.Status, query.Statuses)) return false;

        var at = entry.EffectiveUtc;
        if (query.SinceUtc is { } since && at < since) return false;
        if (query.UntilUtc is { } until && at > until) return false;

        if (!string.IsNullOrWhiteSpace(query.Keyword))
        {
            var keyword = query.Keyword.Trim();
            var hit = entry.BatchId.StartsWith(keyword, StringComparison.OrdinalIgnoreCase);
            if (!hit && entry.OutputPath is { Length: > 0 } output)
            {
                hit = output.Contains(keyword, StringComparison.OrdinalIgnoreCase);
            }
            if (!hit)
            {
                foreach (var input in entry.Inputs)
                {
                    if (input.Contains(keyword, StringComparison.OrdinalIgnoreCase)) { hit = true; break; }
                }
            }
            if (!hit) return false;
        }

        return true;
    }

    private static string? FirstNonEmpty(params string?[] values)
    {
        foreach (var value in values)
        {
            if (!string.IsNullOrWhiteSpace(value)) return value.Trim();
        }
        return null;
    }
}
