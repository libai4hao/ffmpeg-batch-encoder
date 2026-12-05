using System.Text.RegularExpressions;

namespace Fbe.Queue.Core;

/// <summary>
/// 扩展名 → 媒体类型。列表取自三个引擎脚本自身的候选白名单，
/// 只收录引擎确实会处理的格式，避免把注定被引擎跳过的文件塞进队列。
/// </summary>
public static class MediaKinds
{
    public static readonly string[] VideoExtensions =
    {
        ".m2ts", ".m2t", ".mts", ".mpegts", ".webm", ".mp4", ".mkv", ".mov", ".avi", ".wmv",
        ".m4v", ".ts", ".flv", ".mpg", ".mpeg", ".mpe", ".m1v", ".m2v", ".3gp", ".3g2",
        ".vob", ".ogv", ".mxf", ".asf", ".f4v"
    };

    /// <summary>Compress-Image.ps1 的 SupportedSourceFormats：JPEG / PNG / WebP / TIFF / BMP / AVIF。</summary>
    public static readonly string[] ImageExtensions =
    {
        ".jpg", ".jpeg", ".jpe", ".jfif", ".png", ".webp", ".tif", ".tiff", ".bmp", ".avif"
    };

    public static readonly string[] AudioExtensions =
    {
        ".mp3", ".m4a", ".aac", ".flac", ".wav", ".wave", ".aiff", ".aif", ".ogg", ".oga",
        ".opus", ".wma", ".mka", ".ape", ".wv", ".caf", ".ac3", ".eac3", ".dts", ".amr"
    };

    private static readonly HashSet<string> VideoSet = new(VideoExtensions, StringComparer.OrdinalIgnoreCase);
    private static readonly HashSet<string> ImageSet = new(ImageExtensions, StringComparer.OrdinalIgnoreCase);
    private static readonly HashSet<string> AudioSet = new(AudioExtensions, StringComparer.OrdinalIgnoreCase);

    /// <summary>本工具产物后缀（PRD §5.2），导入时必须排除，避免重复压缩自己的输出。</summary>
    private static readonly Regex ToolOutputPattern = new(
        @"(?i)(\.hevc\.mp4$|\.optimized\.[a-z0-9]+$|\.archive\.flac$|\.portable\.m4a$|\.compact\.opus$|\.partial\.)",
        RegexOptions.Compiled);

    private static readonly Regex SidecarPattern = new(
        @"(?i)\.(ffmpeg-batch|image-batch|audio-batch)\.json$",
        RegexOptions.Compiled);

    public static MediaKind Classify(string path)
    {
        var ext = Path.GetExtension(path);
        if (string.IsNullOrEmpty(ext)) return MediaKind.None;
        if (VideoSet.Contains(ext)) return MediaKind.Video;
        if (ImageSet.Contains(ext)) return MediaKind.Image;
        if (AudioSet.Contains(ext)) return MediaKind.Audio;
        return MediaKind.None;
    }

    public static bool IsToolOutput(string path)
    {
        // 只看文件名：这两个正则里 ".partial." 没有结尾锚点，如果拿整条路径去匹配，
        // 一个叫 D:\backup.partial.2024 的普通目录会把它下面的所有源文件判成本工具产物。
        var name = Path.GetFileName(path);
        return ToolOutputPattern.IsMatch(name) || SidecarPattern.IsMatch(name);
    }

    public static string KindLabel(MediaKind kind) => kind switch
    {
        MediaKind.Video => "视频",
        MediaKind.Image => "图片",
        MediaKind.Audio => "音频",
        MediaKind.Mixed => "混合",
        _ => "未知"
    };

    /// <summary>规范化完整路径：大小写不敏感比较用，统一去掉尾部分隔符。</summary>
    public static string Normalize(string path)
    {
        var full = Path.GetFullPath(path);
        var root = Path.GetPathRoot(full);
        if (full.Length > (root?.Length ?? 0))
        {
            full = full.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        }
        return full;
    }

    public static bool IsUnder(string path, string directory)
    {
        if (string.IsNullOrWhiteSpace(directory)) return false;
        var p = Normalize(path);
        var d = Normalize(directory);
        // 盘根（D:\）在 Normalize 里保留了尾分隔符，不能再拼一个分隔符去比前缀。
        var prefix = d.EndsWith(Path.DirectorySeparatorChar) ? d : d + Path.DirectorySeparatorChar;
        return p.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)
               || string.Equals(p, d, StringComparison.OrdinalIgnoreCase);
    }

    /// <summary>
    /// 一批文件的公共父目录（镜像根）。跨盘返回空串。
    /// 与引擎的 Get-CommonAncestorDir 同一口径：只有盘符一个组件时返回 D:\，
    /// 绝不能返回 "D:\D:" 这种拼接产物（PowerShell 的 1..0 切片会取到首尾两个元素）。
    /// </summary>
    public static string CommonAncestor(IEnumerable<string> paths)
    {
        List<string>? common = null;
        var unc = false;
        foreach (var path in paths)
        {
            var parent = Path.GetDirectoryName(Normalize(path));
            if (string.IsNullOrWhiteSpace(parent)) return "";
            if (parent.StartsWith(@"\\", StringComparison.Ordinal)) unc = true;
            var parts = parent.Split(new[] { Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar },
                StringSplitOptions.RemoveEmptyEntries).ToList();
            if (parts.Count == 0) return "";
            if (common is null)
            {
                common = parts;
                continue;
            }
            if (!string.Equals(common[0], parts[0], StringComparison.OrdinalIgnoreCase)) return "";
            var keep = 0;
            while (keep < Math.Min(common.Count, parts.Count)
                   && string.Equals(common[keep], parts[keep], StringComparison.OrdinalIgnoreCase))
            {
                keep++;
            }
            if (keep == 0) return "";
            common = common.Take(keep).ToList();
        }

        if (common is null || common.Count == 0) return "";
        // UNC（\\server\share）不能丢掉前导双反斜杠，否则拼出来的根并不是一个可访问路径。
        var prefix = unc ? @"\\" : "";
        if (common.Count == 1) return prefix + common[0] + Path.DirectorySeparatorChar;
        return prefix + string.Join(Path.DirectorySeparatorChar, common);
    }

    /// <summary>把终端拖放/粘贴进来的一行拆成路径列表（支持带引号的多路径）。</summary>
    public static List<string> SplitInputLine(string line)
    {
        var result = new List<string>();
        if (string.IsNullOrWhiteSpace(line)) return result;

        var current = new System.Text.StringBuilder();
        var inQuotes = false;
        foreach (var c in line)
        {
            if (c == '"')
            {
                inQuotes = !inQuotes;
                continue;
            }
            if (!inQuotes && (c == ' ' || c == '\t'))
            {
                if (current.Length > 0)
                {
                    result.Add(current.ToString());
                    current.Clear();
                }
                continue;
            }
            current.Append(c);
        }
        if (current.Length > 0) result.Add(current.ToString());

        return result
            .Select(p => p.Trim().Trim('"'))
            .Where(p => p.Length > 0)
            .ToList();
    }
}
