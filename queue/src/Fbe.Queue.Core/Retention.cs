namespace Fbe.Queue.Core;

/// <summary>
/// 保留策略（V3.25.2）：历史批次只留最近 <see cref="HistoryLimit"/> 个，被淘汰批次的 jobs 文件一并删除。
/// 拆成纯函数是为了能离线断言：给定快照和 jobs 目录的文件清单，算出"该留哪些、该删哪些"，
/// 不碰真实文件、不需要引擎。
/// </summary>
public static class Retention
{
    /// <summary>历史批次上限。超出的批次从快照里淘汰，它们的 jobs 文件也删掉。</summary>
    public const int HistoryLimit = 30;

    /// <summary>队列自己在 jobs 目录里生成的文件后缀；只删这些，别的一概不碰。</summary>
    private static readonly string[] JobFileSuffixes =
    {
        ".inputlist.txt",
        ".progress.jsonl",
        ".result.json",
        ".cancel"
    };

    /// <summary>
    /// 截断历史批次，按 CreatedUtc 从新到旧保留前 <paramref name="limit"/> 个。
    /// 返回被淘汰的批次（调用方据此删它们的 jobs 文件）。
    /// </summary>
    public static List<Batch> Trim(QueueSnapshot snapshot, int limit = HistoryLimit)
    {
        var dropped = new List<Batch>();
        if (limit < 0) limit = 0;
        if (snapshot.History.Count <= limit) return dropped;

        var ordered = snapshot.History
            .OrderByDescending(b => b.CreatedUtc)
            .ToList();

        dropped.AddRange(ordered.Skip(limit));
        snapshot.History = ordered.Take(limit).ToList();
        return dropped;
    }

    /// <summary>
    /// 当前批次 + 保留中的历史批次引用到的 JobId。其余 jobs 文件都是"已淘汰的批次"或
    /// "崩溃留下的孤儿"，可以删。
    /// </summary>
    public static HashSet<string> ReferencedJobIds(QueueSnapshot snapshot)
    {
        var ids = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

        void Collect(Batch? batch)
        {
            if (batch is null) return;
            foreach (var segment in batch.Segments)
            {
                if (!string.IsNullOrWhiteSpace(segment.JobId)) ids.Add(segment.JobId!);
            }
        }

        Collect(snapshot.CurrentBatch);
        foreach (var batch in snapshot.History) Collect(batch);
        return ids;
    }

    /// <summary>
    /// 从 jobs 目录的文件清单里挑出可删除的：文件名形如 <c>&lt;jobId&gt;.&lt;已知后缀&gt;</c>，
    /// 且该 jobId 已不被任何保留批次引用。未知文件名一律保留（宁可不删）。
    /// </summary>
    public static List<string> PlanJobFileDeletions(QueueSnapshot snapshot, IEnumerable<string> jobFiles)
    {
        var referenced = ReferencedJobIds(snapshot);
        var doomed = new List<string>();

        foreach (var path in jobFiles)
        {
            var name = Path.GetFileName(path);
            var suffix = JobFileSuffixes.FirstOrDefault(s => name.EndsWith(s, StringComparison.OrdinalIgnoreCase));
            if (suffix is null) continue;

            var jobId = name.Substring(0, name.Length - suffix.Length);
            if (jobId.Length == 0) continue;
            if (referenced.Contains(jobId)) continue;

            doomed.Add(path);
        }

        return doomed;
    }
}
