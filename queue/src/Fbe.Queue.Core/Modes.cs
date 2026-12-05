namespace Fbe.Queue.Core;

/// <summary>
/// 模式（预设）= 一个名字打包"用哪个引擎 + 哪套 profile + 多高的收益门槛"。
/// 解决的问题：新建队列时 Defaults 里散着 VideoProfile / ImageProfile / AudioPreset /
/// 三个门槛，TUI 里没有任何入口去改它们，于是只能靠改代码或手改 queue-v1.json。
/// 模式只动"选哪个引擎、用哪套参数"，不碰输出目录（OutputRoot 是位置，不是风格）。
/// </summary>
public sealed class ModePreset
{
    public required string Id { get; init; }
    public required string Label { get; init; }
    public required MediaKind Kind { get; init; }

    public string VideoProfile { get; init; } = "";
    public int VideoMinGainPercent { get; init; }
    public string ImageProfile { get; init; } = "";
    public string ImageTargetFormat { get; init; } = "";
    public string AudioPreset { get; init; } = "";
    public double AudioMinGainPercent { get; init; }

    /// <summary>写进设置：模式名 + 该模式对应的引擎参数。不动 OutputMode / OutputRoot / ChunkSize。</summary>
    public void Apply(BatchSettings settings)
    {
        settings.Mode = Id;
        switch (Kind)
        {
            case MediaKind.Video:
                settings.VideoProfile = VideoProfile;
                settings.VideoMinGainPercent = VideoMinGainPercent;
                break;
            case MediaKind.Image:
                settings.ImageProfile = ImageProfile;
                settings.ImageTargetFormat = ImageTargetFormat;
                break;
            case MediaKind.Audio:
                settings.AudioPreset = AudioPreset;
                settings.AudioMinGainPercent = AudioMinGainPercent;
                break;
        }
    }

    /// <summary>状态栏/提示用的一句话（不带媒体类型前缀时也看得懂）。</summary>
    public string Summary => Kind switch
    {
        MediaKind.Video => $"视频 · {VideoProfile} · 收益门槛 {VideoMinGainPercent}%",
        MediaKind.Image => $"图片 · {ImageProfile}/{ImageTargetFormat}",
        MediaKind.Audio => $"音频 · {AudioPreset} · 收益门槛 {AudioMinGainPercent}%",
        _ => Label
    };
}

public static class Modes
{
    /// <summary>
    /// 只用引擎真实接受的取值：视频 profile 是 live/movie/mmd（Compress-Video.ps1 的 ValidateSet），
    /// 图片 profile 是 photo、目标格式默认 Source（与引擎默认一致），音频 preset 是 archive。
    /// </summary>
    public static readonly IReadOnlyList<ModePreset> All = new List<ModePreset>
    {
        new()
        {
            Id = "video", Label = "视频 · 实拍", Kind = MediaKind.Video,
            VideoProfile = "live", VideoMinGainPercent = 5
        },
        new()
        {
            Id = "video-movie", Label = "视频 · 电影", Kind = MediaKind.Video,
            VideoProfile = "movie", VideoMinGainPercent = 5
        },
        new()
        {
            Id = "video-mmd", Label = "视频 · MMD", Kind = MediaKind.Video,
            VideoProfile = "mmd", VideoMinGainPercent = 5
        },
        new()
        {
            Id = "image", Label = "图片 · 照片", Kind = MediaKind.Image,
            ImageProfile = "photo", ImageTargetFormat = "Source"
        },
        new()
        {
            Id = "audio", Label = "音频 · 归档", Kind = MediaKind.Audio,
            AudioPreset = "archive", AudioMinGainPercent = 2
        }
    };

    public static ModePreset? Find(string? id)
    {
        if (string.IsNullOrWhiteSpace(id)) return null;
        return All.FirstOrDefault(m => string.Equals(m.Id, id.Trim(), StringComparison.OrdinalIgnoreCase));
    }

    /// <summary>F6 循环用：没选过模式时落到第一个，选过就下一个（到头回第一个）。</summary>
    public static ModePreset Next(string? id)
    {
        var current = Find(id);
        if (current is null) return All[0];
        var index = All.ToList().IndexOf(current);
        return All[(index + 1) % All.Count];
    }

    public static string Describe(string? id)
    {
        var preset = Find(id);
        return preset is null ? "未设置（按 F6 选择模式）" : $"{preset.Label}（{preset.Summary}）";
    }

    public static string Ids => string.Join(" / ", All.Select(m => m.Id));
}
