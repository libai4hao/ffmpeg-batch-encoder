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

    /// <summary>
    /// 命令行/输入行里的短名。用户想说的是"电影模式"，不该逼他记 video-movie；
    /// 这些别名与 Id 一样能被 Parse 与 TUI 选择面板接受（大小写不敏感）。
    /// </summary>
    public string[] Aliases { get; init; } = Array.Empty<string>();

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
            case MediaKind.Mixed:
                // 混合模式（V3.26.0）：三类参数各写一份默认值，引擎按段的类型取自己那几项。
                // 少写一项就会出现"图片段跑的是上一个视频模式的残留 profile"这类跨类型串味。
                settings.VideoProfile = VideoProfile;
                settings.VideoMinGainPercent = VideoMinGainPercent;
                settings.ImageProfile = ImageProfile;
                settings.ImageTargetFormat = ImageTargetFormat;
                settings.AudioPreset = AudioPreset;
                settings.AudioMinGainPercent = AudioMinGainPercent;
                break;
        }
    }

    /// <summary>
    /// 换模式专用（V3.25.16）：除了套预设，还把输出方式清回"未选"。
    /// 理由：视频根里塞图片、图片根里塞音频，用户是看不出来的；换模式就该重新确认位置一次。
    /// 已经存在的批次不受影响——它的设置入队时已锁定，仍是自己的输出根。
    /// </summary>
    public void ApplyForModeSwitch(BatchSettings settings)
    {
        Apply(settings);
        OutputSettings.Clear(settings);
    }


    /// <summary>状态栏/提示用的一句话（不带媒体类型前缀时也看得懂）。</summary>
    public string Summary => Kind switch
    {
        MediaKind.Video => $"视频 · {VideoProfile} · 收益门槛 {VideoMinGainPercent}%",
        MediaKind.Image => $"图片 · {ImageProfile}/{ImageTargetFormat}",
        MediaKind.Audio => $"音频 · {AudioPreset} · 收益门槛 {AudioMinGainPercent}%",
        MediaKind.Mixed => $"视频 {VideoProfile} · 图片 {ImageProfile} · 音频 {AudioPreset}（一批可混装）",
        _ => Label
    };

    /// <summary>选择面板/usage 里的一行：短名在前，长 Id 在后，用户两种都能敲。</summary>
    public string MenuLine => Aliases.Length == 0
        ? $"{Label}   {Id}   {Summary}"
        : $"{Label}   {Id}（{string.Join(" / ", Aliases)}）   {Summary}";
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
            Aliases = new[] { "live", "实拍" },
            VideoProfile = "live", VideoMinGainPercent = 5
        },
        new()
        {
            Id = "video-movie", Label = "视频 · 电影", Kind = MediaKind.Video,
            Aliases = new[] { "movie", "电影" },
            VideoProfile = "movie", VideoMinGainPercent = 5
        },
        new()
        {
            Id = "video-mmd", Label = "视频 · MMD", Kind = MediaKind.Video,
            Aliases = new[] { "mmd" },
            VideoProfile = "mmd", VideoMinGainPercent = 5
        },
        new()
        {
            Id = "image", Label = "图片 · 照片", Kind = MediaKind.Image,
            Aliases = new[] { "photo", "照片" },
            ImageProfile = "photo", ImageTargetFormat = "Source"
        },
        new()
        {
            Id = "audio", Label = "音频 · 归档", Kind = MediaKind.Audio,
            Aliases = new[] { "archive", "音频" },
            AudioPreset = "archive", AudioMinGainPercent = 2
        },
        new()
        {
            // 混合模式（V3.26.0）：一个批次同时装视频 / 图片 / 音频，派发时按段的类型各走各的引擎。
            // 类型不再由"批次"决定，所以 Kind 用 Mixed 这个哨兵，锁与追加判定都按它走。
            Id = "mixed", Label = "混合 · 视频+图片+音频", Kind = MediaKind.Mixed,
            Aliases = new[] { "mix", "混合" },
            VideoProfile = "live", VideoMinGainPercent = 5,
            ImageProfile = "photo", ImageTargetFormat = "Source",
            AudioPreset = "archive", AudioMinGainPercent = 2
        }
    };

    /// <summary>按 Id 或别名找模式（大小写不敏感）。"movie" / "电影" / "video-movie" 等价。</summary>
    public static ModePreset? Find(string? id)
    {
        if (string.IsNullOrWhiteSpace(id)) return null;
        var key = id.Trim();
        return All.FirstOrDefault(m =>
            string.Equals(m.Id, key, StringComparison.OrdinalIgnoreCase)
            || m.Aliases.Any(a => string.Equals(a, key, StringComparison.OrdinalIgnoreCase)));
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
