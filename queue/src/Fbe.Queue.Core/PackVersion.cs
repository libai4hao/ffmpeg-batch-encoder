namespace Fbe.Queue.Core;

/// <summary>队列包与引擎包（仓库 `VERSION.txt`）的版本偏差等级（V3.29.55，文档 §4.6）。</summary>
public enum PackVersionLevel
{
    /// <summary>主次版本一致（补丁号不同也算一致：同一代的补丁不会改机器接口）。</summary>
    Ok,

    /// <summary>主版本相同、次版本不同：能跑，但两边不是同一个发布包，提示一句。</summary>
    Warn,

    /// <summary>主版本不同：引擎的队列接口口径可能已经改过，拒绝派发。</summary>
    Block,

    /// <summary>有一边读不到版本（仓库 VERSION.txt 缺失、队列是 dev 构建）：不阻断，但要说清"没比对成"。</summary>
    Unknown
}

/// <param name="RepoVersion">`&lt;仓库&gt;\VERSION.txt` 里的版本，读不到为 null。</param>
/// <param name="QueueVersion">队列包自己的版本（`Program.AppVersion`，形如 V3.29.55 或 dev）。</param>
public sealed record PackVersionCheck(string? RepoVersion, string QueueVersion, PackVersionLevel Level, string Message)
{
    public bool BlocksDispatch => Level == PackVersionLevel.Block;
}

/// <summary>
/// 包版本比对（V3.29.55，§4.6）。队列与引擎分开发布时，"哪一边换了代"决定了这次能不能派发：
/// 主版本不同意味着引擎的队列参数或结果字段可能已经改过，队列按旧口径派发只会得到一堆看不懂的失败。
/// </summary>
public static class PackVersion
{
    /// <summary>读 `<paramref name="repoRoot"/>\VERSION.txt` 里的 `Package version: x.y.z`。读不到返回 null。</summary>
    public static string? ReadRepoVersion(string repoRoot)
    {
        try
        {
            var path = Path.Combine(Path.GetFullPath(repoRoot), "VERSION.txt");
            if (!File.Exists(path)) return null;
            foreach (var line in File.ReadLines(path))
            {
                // 只认带点的三段式：`Package:` 那行、"本文件只放版本信息" 那段都不会误命中。
                var match = System.Text.RegularExpressions.Regex.Match(line, @"\b(\d+\.\d+)(?:\.(\d+))?\b");
                if (match.Success) return match.Value;
            }
        }
        catch
        {
            // 版本只用于提示与拦截：读不到按"没比对成"处理，不影响队列本身。
        }
        return null;
    }

    /// <summary>解析 x.y 或 x.y.z（允许前缀 V/v）。认不出返回 null。</summary>
    public static (int Major, int Minor, int Patch)? Parse(string? version)
    {
        if (string.IsNullOrWhiteSpace(version)) return null;
        var match = System.Text.RegularExpressions.Regex.Match(version.Trim(), @"^[Vv]?(\d+)\.(\d+)(?:\.(\d+))?$");
        if (!match.Success) return null;
        var patch = match.Groups[3].Success ? int.Parse(match.Groups[3].Value) : 0;
        return (int.Parse(match.Groups[1].Value), int.Parse(match.Groups[2].Value), patch);
    }

    public static PackVersionCheck Compare(string repoRoot, string queueVersion)
    {
        var repo = ReadRepoVersion(repoRoot);
        var q = Parse(queueVersion);
        var r = Parse(repo);

        if (q is null || r is null)
        {
            var detail = $"仓库 VERSION.txt：{(repo is null ? "未读到" : repo)}；队列包：{(q is null ? queueVersion + "（不是 x.y.z）" : queueVersion)}";
            return new PackVersionCheck(repo, queueVersion, PackVersionLevel.Unknown,
                $"没能比对引擎包版本（{detail}）：按不阻断处理，但引擎若不是同一个发布包，失败原因可能对不上号。");
        }

        var queueText = $"V{q.Value.Major}.{q.Value.Minor}.{q.Value.Patch}";
        var repoText = $"V{r.Value.Major}.{r.Value.Minor}.{r.Value.Patch}";

        if (q.Value.Major != r.Value.Major)
        {
            return new PackVersionCheck(repo, queueVersion, PackVersionLevel.Block,
                $"队列包 {queueText} 与引擎包 {repoText} 主版本不同：拒绝派发。"
                + "两边换回同一代（同一个发布包里的 fbe-queue.exe 与引擎脚本）再跑，否则引擎的队列接口口径未必对得上。");
        }

        if (q.Value.Minor != r.Value.Minor)
        {
            return new PackVersionCheck(repo, queueVersion, PackVersionLevel.Warn,
                $"队列包 {queueText} 与引擎包 {repoText} 次版本不同：可以跑，但两边不是同一个发布包，"
                + "引擎参数与报表口径可能有差异，建议对齐后再续跑重要批次。");
        }

        return new PackVersionCheck(repo, queueVersion, PackVersionLevel.Ok,
            $"队列包 {queueText} 与引擎包 {repoText} 同代。");
    }
}
