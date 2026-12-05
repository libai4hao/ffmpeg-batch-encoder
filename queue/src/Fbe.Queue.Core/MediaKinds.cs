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

    public static bool IsToolOutput(string path) =>
        ToolOutputPattern.IsMatch(path) || SidecarPattern.IsMatch(path);

    public static string KindLabel(MediaKind kind) => kind switch
    {
        MediaKind.Video => "视频",
        MediaKind.Image => "图片",
        MediaKind.Audio => "音频",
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
        return p.StartsWith(d + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase)
               || string.Equals(p, d, StringComparison.OrdinalIgnoreCase);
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
