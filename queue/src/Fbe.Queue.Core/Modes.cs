using System.Text.Json;
using System.Text.Json.Serialization;

namespace Fbe.Queue.Core;

/// <summary>
/// 模式（预设）= 一个名字打包"接哪类媒体 + 用哪个 profile + 多高的收益门槛 + 编码器策略"。
/// 解决的问题：新建队列时 Defaults 里散着 VideoProfile / ImageProfile / AudioPreset /
/// 三个门槛，TUI 里没有任何入口去改它们，于是只能靠改代码或手改 queue-v1.json。
/// 模式只动"选哪个引擎、用哪套参数"，不碰输出目录（OutputRoot 是位置，不是风格）。
///
/// V3.28.0 起模式是**数据**：默认值来自仓库根的 <c>queue/modes.json</c>，
/// 代码里的 <see cref="Modes.BuiltIn"/> 只是同一份内容的兜底，两者不一致以文件为准。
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

    /// <summary>
    /// 视频编码器策略（V3.28.0）：auto = 引擎按源分流（8-bit → AMF，10-bit → x265）。
    /// 只接受 auto / x265；强制 amf-hevc 会让 10-bit 源整片 SKIPPED_AMF_10BIT，
    /// 而电影与动漫素材里 10-bit 很常见，所以内置模式一律 auto。
    /// </summary>
    public string Encoder { get; init; } = "auto";

    /// <summary>
    /// AMF CQP 的 I/P 量化参数。null = 不传，引擎用默认 24/26（与 V3.27.0 及更早的批次逐字一致）。
    /// 只在 AMF 走 CQP 时有意义：x265 路径的质量由 profile 自带的 CRF 决定。
    /// </summary>
    public int? AmfQpI { get; init; }
    public int? AmfQpP { get; init; }

    /// <summary>
    /// 参数尚未用样片定稿（V3.29.0 的动漫曾用它让界面与预检明说"临时值"）。
    /// V3.29.4 两档码率扫描定稿后已摘：留着这个字段，是为了下一个还没量过的模式能直接标出来，
    /// 而不是先假装参数是结论。
    /// </summary>
    public bool Temporary { get; init; }

    /// <summary>写进设置：模式名 + 该模式对应的引擎参数。不动 OutputMode / OutputRoot / ChunkSize。</summary>
    public void Apply(BatchSettings settings)
    {
        settings.Mode = Id;
        switch (Kind)
        {
            case MediaKind.Video:
                ApplyVideo(settings);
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
                ApplyVideo(settings);
                settings.ImageProfile = ImageProfile;
                settings.ImageTargetFormat = ImageTargetFormat;
                settings.AudioPreset = AudioPreset;
                settings.AudioMinGainPercent = AudioMinGainPercent;
                break;
        }
    }

    /// <summary>
    /// 视频那几项单独抽出来：混合模式也要写，但只写一遍，免得两个分支各写一份再漂移。
    /// 模式没声明 QP（老数据文件）时写 null，派发端就不传 -AmfQpI/-AmfQpP。
    /// </summary>
    private void ApplyVideo(BatchSettings settings)
    {
        settings.VideoProfile = VideoProfile;
        settings.VideoMinGainPercent = VideoMinGainPercent;
        settings.VideoEncoder = Encoder;
        settings.VideoAmfQpI = AmfQpI;
        settings.VideoAmfQpP = AmfQpP;
    }

    /// <summary>
    /// 换模式专用：套预设之后再决定输出位置（V3.28.6 修订 V3.25.16）。
    /// 原来一律清空回"未选"，逼用户重选一次；现在先查该类型记过的位置，记过就直接沿用，
    /// 只有首次使用、或混合输入各类型记的根不一致时才回到"未选"由界面问一次。
    /// 防串根的本意保留：视频、图片、音频各记一份，换回视频不会拿到图片的根。
    /// 已经存在的批次不受影响——它的设置入队时已锁定，仍是自己的输出根。
    /// </summary>
    public void ApplyForModeSwitch(BatchSettings settings)
    {
        Apply(settings);
        OutputSettings.ApplyRemembered(settings);
    }


    /// <summary>状态栏/提示用的一句话（不带媒体类型前缀时也看得懂）。</summary>
    public string Summary
    {
        get
        {
            var text = Kind switch
            {
                MediaKind.Video => $"视频 · {VideoProfile} · 收益门槛 {VideoMinGainPercent}%{EncoderQpText}",
                MediaKind.Image => $"图片 · {ImageProfile}/{ImageTargetFormat}",
                MediaKind.Audio => $"音频 · {AudioPreset} · 收益门槛 {AudioMinGainPercent}%",
                MediaKind.Mixed => $"视频 {VideoProfile}{EncoderQpText} · 图片 {ImageProfile} · 音频 {AudioPreset}（一批可混装）",
                _ => Label
            };
            // 临时参数必须长在用户看得见的那句话里，不能只躲在 JSON 里（V3.28.2 动漫）。
            return Temporary ? text + " · 参数临时" : text;
        }
    }

    /// <summary>
    /// 编码器与 QP 的一小段后缀。auto 不写"auto"而是写"GPU 优先"，因为用户看到的是行为；
    /// 没有 QP 的老模式（或 x265 固定档）不追加任何内容，保持既有提示文案不变。
    /// </summary>
    private string EncoderQpText
    {
        get
        {
            if (AmfQpI is not int qpI || AmfQpP is not int qpP) return "";
            var enc = string.Equals(Encoder, "x265", StringComparison.OrdinalIgnoreCase) ? "仅 CPU" : "GPU 优先";
            return $" · {enc} QP {qpI}/{qpP}";
        }
    }

    /// <summary>选择面板/usage 里的一行：短名在前，长 Id 在后，用户两种都能敲。</summary>
    public string MenuLine => Aliases.Length == 0
        ? $"{Label}   {Id}   {Summary}"
        : $"{Label}   {Id}（{string.Join(" / ", Aliases)}）   {Summary}";
}

public static class Modes
{
    /// <summary>
    /// 模式文件的候选位置（V3.28.0）。先看可执行文件旁边（安装/发布后的形态），
    /// 再往上看两层（仓库里 queue/src/Fbe.*/bin/Release/net10.0 → queue/modes.json）。
    /// 都找不到就用 <see cref="BuiltIn"/>，所以把 fbe-queue 单文件拷走也能跑。
    /// </summary>
    private static IEnumerable<string> CandidatePaths()
    {
        // 从可执行文件所在目录往上找：发布形态命中的是 exe 旁边那份；
        // 仓库里命中的是 queue/modes.json（bin/Release/net10.0 要往上第 5 层才到 queue）。
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        for (var depth = 0; depth < 6 && dir is not null; depth++)
        {
            yield return Path.Combine(dir.FullName, "modes.json");
            dir = dir.Parent;
        }
        var explicitPath = Environment.GetEnvironmentVariable("FBE_MODES_PATH");
        if (!string.IsNullOrWhiteSpace(explicitPath)) yield return explicitPath;
    }

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = true,
        ReadCommentHandling = JsonCommentHandling.Skip,
        AllowTrailingCommas = true
    };

    // 这两个属性必须声明在 Loaded 之前：静态字段按文本顺序初始化，写在后面会被自身的
    // 初始值覆盖掉 Load() 刚写进去的来源与错误信息（踩过就再也查不出文件到底读没读到）。
    /// <summary>模式从哪来：数据文件路径，或"内置默认"。状态栏/自检用来确认文件真的被读到。</summary>
    public static string SourceLabel { get; private set; } = "内置默认";

    /// <summary>文件存在但内容不合法时的原因；为空表示没有出错（含"没找到文件"）。</summary>
    public static string LoadError { get; private set; } = "";

    /// <summary>
    /// 逐条拒收时被跳过的条目（"谁、为什么"）；为空表示文件里每一条都收下了。
    /// 与 <see cref="LoadError"/> 的区别：这里有值说明模式表仍在使用，只是少了几个条目。
    /// </summary>
    public static string LoadWarning { get; private set; } = "";

    private static readonly IReadOnlyList<ModePreset> Loaded = Load();

    /// <summary>当前生效的模式表。加载失败时等于 <see cref="BuiltIn"/>。</summary>
    public static IReadOnlyList<ModePreset> All => Loaded;

    /// <summary>
    /// 加载口径（V3.29.38 把"一条都收不下"这条写清，以前只在代码里隐含）：
    /// 1) 文件不存在 → <see cref="BuiltIn"/>，<see cref="LoadError"/> 为空（这是正常的直调装法）；
    /// 2) 文件在但读不动 / JSON 坏 → <see cref="BuiltIn"/>，LoadError 记路径与异常；
    /// 3) JSON 能读但一条都收不下（逐条校验全拒）→ <see cref="BuiltIn"/>，LoadError 记路径与每条的拒绝原因；
    /// 4) 只坏了部分 → 用文件里其余条目，<see cref="LoadWarning"/> 记「谁、为什么」，不回退。
    /// 两条回退（2/3）都会在 QueueService 构造时写一条 modes-file-rejected 事件：界面上模式列表变回
    /// 内置 7 项、用户自定义的 QP 与收益门槛全被顶掉，光看界面分辨不出来。
    /// </summary>
    private static IReadOnlyList<ModePreset> Load()
    {
        foreach (var path in CandidatePaths())
        {
            if (!File.Exists(path)) continue;
            try
            {
                var doc = JsonSerializer.Deserialize<ModesDocument>(File.ReadAllText(path), JsonOptions);
                var modes = Materialize(doc, out var skipped);
                if (modes.Count == 0)
                {
                    LoadError = $"{path}：没有可用的模式条目，已回退内置默认（{skipped}）";
                    return BuiltIn;
                }
                SourceLabel = path;
                // V3.29.26：部分条目被跳过时仍然用这份文件，只把"少了谁"记下来（见 LoadWarning）。
                LoadWarning = skipped.Length == 0 ? "" : $"{path}：{skipped}";
                return modes;
            }
            catch (Exception ex)
            {
                LoadError = $"{path}：{ex.GetType().Name} {ex.Message}（已回退内置默认）";
                return BuiltIn;
            }
        }
        return BuiltIn;
    }

    /// <summary>
    /// DTO → 模式对象。V3.29.26 起逐条校验、逐条拒收：坏条目记进 <paramref name="problem"/>（谁、为什么），
    /// 其余条目照常生效；只有一条都没收下才算整份失败（<see cref="LoadError"/>）。
    /// 以前任一坏条目就让整份模式表退回内置默认——用户自定义的 6 个模式会因 1 个漏字段全丢，
    /// 界面上只看到"模式列表变短了"，看不出原因。
    /// </summary>
    private static List<ModePreset> Materialize(ModesDocument? doc, out string problem)
    {
        problem = "";
        var result = new List<ModePreset>();
        if (doc?.Modes is not { Count: > 0 })
        {
            problem = "modes 为空";
            return result;
        }
        var skipped = new List<string>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        for (var index = 0; index < doc.Modes.Count; index++)
        {
            var dto = doc.Modes[index];
            var name = string.IsNullOrWhiteSpace(dto.Id) ? $"第 {index + 1} 条" : dto.Id;
            var reason = "";
            var kind = MediaKind.None;
            if (string.IsNullOrWhiteSpace(dto.Id)) reason = "缺 id";
            else if (!seen.Add(dto.Id)) reason = "id 重复";
            else if (!Enum.TryParse<MediaKind>(dto.Kind, true, out kind)) reason = $"kind 不认识：{dto.Kind}";
            // TryParse 对数字字符串也返回 true（"999" → 未定义值），且 "None" 本身是合法枚举。
            // 这两种都会让下游 switch 落到 default、把未知类型当混合模式用。
            else if (!Enum.IsDefined(kind) || kind == MediaKind.None) reason = $"kind 不是有效的媒体类型：{dto.Kind}";
            else
            {
                var wantsVideo = kind is MediaKind.Video or MediaKind.Mixed;
                var wantsAudio = kind is MediaKind.Audio or MediaKind.Mixed;
                // 收益门槛是"漏写要认出来"的字段：漏写静默变 0 = 几乎不跳过、整批重编码。
                if (wantsVideo && dto.VideoMinGainPercent is null) reason = "缺少 videoMinGainPercent";
                else if (wantsAudio && dto.AudioMinGainPercent is null) reason = "缺少 audioMinGainPercent";
                else if (dto.VideoMinGainPercent is int gainV && (gainV < 0 || gainV > 100)) reason = $"videoMinGainPercent 超出 0..100：{gainV}";
                else if (dto.AudioMinGainPercent is double gainA && (gainA < 0 || gainA > 100)) reason = $"audioMinGainPercent 超出 0..100：{gainA}";
            }
            var encoder = string.IsNullOrWhiteSpace(dto.Encoder) ? "auto" : dto.Encoder.Trim();
            if (reason.Length == 0
                && !string.Equals(encoder, "auto", StringComparison.OrdinalIgnoreCase)
                && !string.Equals(encoder, "x265", StringComparison.OrdinalIgnoreCase))
            {
                // amf-hevc 会让 10-bit 源整片跳过，这不是"选项不好"而是"数据写错"。
                reason = $"encoder 只能是 auto 或 x265：{dto.Encoder}";
            }
            if (reason.Length == 0 && (dto.AmfQpI is null) != (dto.AmfQpP is null)) reason = "amfQpI/amfQpP 必须成对出现";
            if (reason.Length == 0)
            {
                foreach (var qp in new[] { dto.AmfQpI, dto.AmfQpP })
                {
                    if (qp is int v && (v < 0 || v > 51)) { reason = $"AMF QP 超出 0..51：{v}"; break; }
                }
            }
            if (reason.Length > 0) { skipped.Add($"{name}（{reason}）"); continue; }
            result.Add(new ModePreset
            {
                // id 在上面按 "缺 id" 拦过了，编译器的可空分析看不到这层校验。
                // 用 ! 而不是 ?? ""：后者会让"校验被绕过"变成一条静默的空 id 模式。
                Id = dto.Id!,
                Label = string.IsNullOrWhiteSpace(dto.Label) ? dto.Id! : dto.Label,
                Kind = kind,
                Aliases = dto.Aliases ?? Array.Empty<string>(),
                VideoProfile = dto.VideoProfile ?? "",
                VideoMinGainPercent = dto.VideoMinGainPercent ?? 0,
                ImageProfile = dto.ImageProfile ?? "",
                ImageTargetFormat = string.IsNullOrWhiteSpace(dto.ImageTargetFormat) ? "" : dto.ImageTargetFormat,
                AudioPreset = dto.AudioPreset ?? "",
                AudioMinGainPercent = dto.AudioMinGainPercent ?? 0,
                Encoder = encoder,
                AmfQpI = dto.AmfQpI,
                AmfQpP = dto.AmfQpP,
                Temporary = dto.Temporary
            });
        }
        if (skipped.Count > 0) problem = "跳过 " + skipped.Count + " 条：" + string.Join("；", skipped);
        return result;
    }

    /// <summary>
    /// 自检用测试缝（V3.29.25）：对一段 modes.json 文本跑同一套 DTO → 语义校验，
    /// 不读磁盘、不影响线上 <see cref="All"/>。<paramref name="problem"/> 是"被跳过的条目"汇总：
    /// 全坏时等于整份失败，部分坏时只是提示（V3.29.26 起逐条拒收）。
    /// </summary>
    internal static List<ModePreset> ParseForTest(string json, out string problem)
    {
        var doc = JsonSerializer.Deserialize<ModesDocument>(json, JsonOptions);
        var modes = Materialize(doc, out problem);
        return modes;
    }

    /// <summary>
    /// 内置兜底：与 queue/modes.json 同一份内容。只负责"文件没了也能起来"，
    /// 调整模式请改 JSON —— 两份不一致时以文件为准（`Modes.SourceLabel` 会指出当前用的是哪一份）。
    /// </summary>
    public static readonly IReadOnlyList<ModePreset> BuiltIn = new List<ModePreset>
    {
        new()
        {
            Id = "video", Label = "视频 · 实拍", Kind = MediaKind.Video,
            Aliases = new[] { "live", "实拍" },
            VideoProfile = "live", VideoMinGainPercent = 5, Encoder = "auto", AmfQpI = 24, AmfQpP = 26
        },
        new()
        {
            Id = "video-movie", Label = "视频 · 电影", Kind = MediaKind.Video,
            Aliases = new[] { "movie", "电影" },
            VideoProfile = "movie", VideoMinGainPercent = 5, Encoder = "auto", AmfQpI = 22, AmfQpP = 24
        },
        new()
        {
            Id = "video-mmd", Label = "视频 · MMD", Kind = MediaKind.Video,
            Aliases = new[] { "mmd" },
            VideoProfile = "mmd", VideoMinGainPercent = 5, Encoder = "auto", AmfQpI = 24, AmfQpP = 26
        },
        new()
        {
            // 动漫（V3.29.4）：沿用 movie 的 profile 与 22/24，已由两档码率的 VMAF 扫描定稿，
            // 不再标 Temporary（0.46 Mbps 样本见 docs/2026-12-06-anime-params.md，3.47 Mbps EP06 见同文 §EP06）。
            Id = "video-anime", Label = "视频 · 动漫", Kind = MediaKind.Video,
            Aliases = new[] { "anime", "动漫" },
            VideoProfile = "movie", VideoMinGainPercent = 5, Encoder = "auto", AmfQpI = 22, AmfQpP = 24
        },
        new()
        {
            // 动漫归档（V3.29.117）：钉 x265。依据是 2026-12-11 的四点取样曲线——1080p 2.2~2.4 Mbps
            // 源上 x265 同码率高 1.4~2 分、AMF 够不到 x265 下限；720p 0.88 Mbps 源上两者打平，
            // 所以只作"高码率 1080p 归档"的可选档，不动 video-anime 的默认 auto。
            Id = "video-anime-archive", Label = "视频 · 动漫归档", Kind = MediaKind.Video,
            Aliases = new[] { "anime-archive", "动漫归档" },
            VideoProfile = "movie", VideoMinGainPercent = 5, Encoder = "x265"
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
            VideoProfile = "live", VideoMinGainPercent = 5, Encoder = "auto", AmfQpI = 24, AmfQpP = 26,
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

    /// <summary>modes.json 的顶层结构。</summary>
    private sealed class ModesDocument
    {
        [JsonPropertyName("schema")] public int Schema { get; set; }
        [JsonPropertyName("modes")] public List<ModeDto>? Modes { get; set; }
    }

    /// <summary>
    /// 与 modes.json 一一对应的字段。刻意用可空类型：文件里漏写一项要能被认出来，
    /// 而不是悄悄变成 0 当成"QP 0"传到引擎。
    /// </summary>
    private sealed class ModeDto
    {
        [JsonPropertyName("id")] public string? Id { get; set; }
        [JsonPropertyName("label")] public string? Label { get; set; }
        [JsonPropertyName("kind")] public string? Kind { get; set; }
        [JsonPropertyName("aliases")] public string[]? Aliases { get; set; }
        [JsonPropertyName("encoder")] public string? Encoder { get; set; }
        [JsonPropertyName("videoProfile")] public string? VideoProfile { get; set; }
        [JsonPropertyName("videoMinGainPercent")] public int? VideoMinGainPercent { get; set; }
        [JsonPropertyName("amfQpI")] public int? AmfQpI { get; set; }
        [JsonPropertyName("amfQpP")] public int? AmfQpP { get; set; }
        [JsonPropertyName("imageProfile")] public string? ImageProfile { get; set; }
        [JsonPropertyName("imageTargetFormat")] public string? ImageTargetFormat { get; set; }
        [JsonPropertyName("audioPreset")] public string? AudioPreset { get; set; }
        [JsonPropertyName("audioMinGainPercent")] public double? AudioMinGainPercent { get; set; }
        [JsonPropertyName("temporary")] public bool Temporary { get; set; }
    }
}
