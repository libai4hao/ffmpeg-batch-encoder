namespace Fbe.Queue.Core;

/// <summary>
/// BatchSettings → 引擎命令行参数的适配层（V3.29.126，Phase 2）。
///
/// 以前这段映射全部内联在 <see cref="EngineRunner.BuildArguments"/> 里：新增一个设置页字段要同时改
/// QueueService / EngineRunner / 引擎脚本三处，且命令行“默认值不传、偏离默认才传”的口径混在输入输出
/// 拼装逻辑里。本层只负责“设置值 → 参数”，不碰文件、不启动进程，也不决定输入/输出路径
/// （那些仍由 <see cref="EngineArgumentBuilder"/> 负责）。
/// </summary>
internal static class BatchSettingsEngineAdapter
{
    public static bool IsSourceMode(BatchSettings settings) =>
        string.Equals(settings.OutputMode, "source", StringComparison.OrdinalIgnoreCase);

    /// <summary>输出方式与镜像根：source 模式只传 -OutputMode source；external 模式校验输出根并传 -OutputPath / -MirrorRoot。</summary>
    public static void AppendOutputArguments(List<string> args, BatchSettings settings, bool useInputList)
    {
        if (IsSourceMode(settings))
        {
            args.Add("-OutputMode");
            args.Add("source");
            return;
        }

        if (OutputSettings.IsUnset(settings))
        {
            throw new InvalidOperationException("输出方式未设置：先选「输出到源目录」或「指定目录」再派发（TUI 按 F10）。");
        }
        if (string.IsNullOrWhiteSpace(settings.OutputRoot))
        {
            throw new InvalidOperationException("external 输出模式必须先设置输出根目录（OutputRoot）。");
        }
        args.Add("-OutputPath");
        args.Add(settings.OutputRoot);
        if (useInputList && !string.IsNullOrWhiteSpace(settings.MirrorRoot))
        {
            // 镜像根在建批时固定：分块怎么分都不会改变某个文件的产物路径。
            // 只在列表模式下传（引擎对 -InputPath + -MirrorRoot 会直接报错拒绝）。
            args.Add("-MirrorRoot");
            args.Add(settings.MirrorRoot);
        }
    }

    /// <summary>
    /// V3.29.132（P2-3）：队列侧 --gpu-sample 与引擎侧 GPU 采样同一时间只保留一个来源。
    /// 纯观测（没有节流/降档）时让队列采样器优先，跳过引擎的 -GpuUtilObserve；
    /// 节流或降档必须由引擎自己采样才能工作，此时队列采样器让位（见 QueueService.StartGpuSampler）。
    /// </summary>
    public static bool IsPureGpuObserve(BatchSettings settings) =>
        settings.GpuUtilObserve && !settings.GpuUtilWatchdog && !settings.GpuUtilDownshift;

    /// <summary>引擎侧是否有必须自己采样的控制功能（节流/降档）；有则队列侧采样器不启动。</summary>
    public static bool RequiresEngineGpuControlSampling(BatchSettings settings) =>
        settings.GpuUtilWatchdog || settings.GpuUtilDownshift;

    /// <summary>按媒体类型追加该引擎自己的设置参数。</summary>
    public static void AppendKindArguments(List<string> args, BatchSettings settings, MediaKind kind, bool suppressPureGpuObserve = false)
    {
        switch (kind)
        {
            case MediaKind.Video:
                AppendVideoArguments(args, settings, suppressPureGpuObserve);
                break;
            case MediaKind.Image:
                AppendImageArguments(args, settings);
                break;
            case MediaKind.Audio:
                AppendAudioArguments(args, settings);
                break;
            default:
                throw new InvalidOperationException("未知的媒体类型");
        }
    }

    /// <summary>跨媒体的冲突策略与无主产物覆盖策略。</summary>
    public static void AppendPolicyArguments(List<string> args, Batch batch)
    {
        var settings = batch.Settings;

        // 冲突策略（V3.28.3）：只有显式 overwrite 才传。默认 skip 不传，引擎按三态保护
        // 复用或报 SKIPPED_*_EXISTING，与 V3.28.2 及更早的批次数字节不变。
        if (string.Equals(settings.ConflictPolicy, "overwrite", StringComparison.OrdinalIgnoreCase))
        {
            args.Add("-Overwrite");
        }

        // V3.29.20：显式覆盖"没有来源清单的同名产物"。源目录模式下三个引擎语义一致
        // （视频/音频/图片都只在 -ReplaceUntracked 时放行无清单同名文件），所以不再按媒体类型限制；
        // 开关默认关闭时命令行逐字不变。
        if (settings.VideoReplaceUntracked && IsSourceMode(settings))
        {
            args.Add("-ReplaceUntracked");
        }
    }

    private static void AppendVideoArguments(List<string> args, BatchSettings settings, bool suppressPureGpuObserve = false)
    {
        args.Add("-Profile");
        args.Add(settings.VideoProfile);
        args.Add("-MinGainPercent");
        args.Add(settings.VideoMinGainPercent.ToString());
        // P-001：只有明确要兜底时才传，默认 off 时命令行逐字不变（对照旧日志不会多一个参数）。
        if (!string.IsNullOrWhiteSpace(settings.AudioFallback)
            && !string.Equals(settings.AudioFallback, "off", StringComparison.OrdinalIgnoreCase))
        {
            args.Add("-AudioFallback");
            args.Add(settings.AudioFallback);
        }
        // V3.28.0：模式开始携带编码器与 AMF QP。auto 不传——引擎默认就是 auto，
        // 传与不传等价，但"不传"能让 V3.27.0 之前的批次命令行逐字不变（对照日志时省事）。
        if (!string.IsNullOrWhiteSpace(settings.VideoEncoder)
            && !string.Equals(settings.VideoEncoder, "auto", StringComparison.OrdinalIgnoreCase))
        {
            args.Add("-Encoder");
            args.Add(settings.VideoEncoder);
        }
        // QP 成对才传：只给一个等于让引擎拿默认值配一个自定义值，产物与门槛都对不上。
        if (settings.VideoAmfQpI is int qpI && settings.VideoAmfQpP is int qpP)
        {
            args.Add("-AmfQpI");
            args.Add(qpI.ToString());
            args.Add("-AmfQpP");
            args.Add(qpP.ToString());
        }
        args.Add("-NoProgress");
        // V3.29.11：封面策略与低收益重试。只有偏离引擎默认（keep / 2 次）才传，
        // 与上面 Encoder / QP 同一口径：默认设置下命令行逐字不变。
        if (!string.IsNullOrWhiteSpace(settings.VideoCoverPolicy)
            && !string.Equals(settings.VideoCoverPolicy, "keep", StringComparison.OrdinalIgnoreCase))
        {
            args.Add("-CoverPolicy");
            args.Add(settings.VideoCoverPolicy);
        }
        if (settings.VideoLowGainRetries != 2)
        {
            args.Add("-LowGainRetries");
            args.Add(settings.VideoLowGainRetries.ToString());
        }
        // V3.29.130：预估采样透传。此前队列一个采样参数都不传，引擎默认 8 秒 × 最多 3 窗对每个视频
        // 都要先跑采样编码（外加每批每编码器 2 次启动开销探针），队列/TUI 批次根本关不掉。
        // 默认值（8 / 3）不传，命令行逐字不变；0 = 关闭；点数 1 = 单点时引擎把体积误差带自动放宽到 0.5–1.5 倍。范围以引擎为准：秒 0..60（Compress-Video ValidateRange(0,60)）、点 1..5（ValidateRange(1,5)，Get-EstimateSampleOffsets 有 2..5 点表）。
        if (settings.VideoEstimateSampleSeconds != 8)
        {
            args.Add("-EstimateSampleSeconds");
            args.Add(Math.Clamp(settings.VideoEstimateSampleSeconds, 0, 60).ToString());
        }
        if (settings.VideoEstimateSampleSeconds > 0 && settings.VideoEstimateSamplePoints != 3)
        {
            args.Add("-EstimateSamplePoints");
            args.Add(Math.Clamp(settings.VideoEstimateSamplePoints, 1, 5).ToString());
        }
        // V3.29.142：重叠校验流水线默认关闭（不传，命令行逐字不变）；只有显式开启才派发 -OverlapVerify。
        if (settings.VideoOverlapVerify)
        {
            args.Add("-OverlapVerify");
        }
        // 超时必须显式传：引擎默认 -VerifyTimeoutSeconds=0（不限时），队列不传就等于把
        // "验证阶段无期限等待"这条缺陷留在生产路径上。-1 让引擎按媒体时长推导上限。
        args.Add("-VerifyTimeoutSeconds");
        args.Add(settings.VerifyTimeoutSeconds.ToString());
        args.Add("-ProbeTimeoutSeconds");
        args.Add(settings.ProbeTimeoutSeconds.ToString());
        args.Add("-StallTimeoutSeconds");
        args.Add(settings.StallTimeoutSeconds.ToString());
        // 线程数同样要显式传：引擎默认 -1（半核），但 -1 是"自动"而不是"不传"，
        // 这里传过去才能保证宿主机换核数、机器不同都按同一口径。0 才表示交给 ffmpeg 默认。
        args.Add("-DecoderThreads");
        args.Add(settings.DecoderThreads.ToString());
        args.Add("-FilterThreads");
        args.Add(settings.FilterThreads.ToString());
        // V3.29.98：温度保护终于从队列透传下来。以前引擎有 -ThermalMaxC 但队列一个都不传，
        // 长批次在队列里跑就永远没有温控；只有手工调引擎或 Run-NightBatch 才享受得到。
        // 默认 0 = 关闭，命令行逐字不变（与 Encoder / QP / CoverPolicy 同一口径）。
        if (settings.ThermalMaxC > 0)
        {
            args.Add("-ThermalMaxC");
            args.Add(settings.ThermalMaxC.ToString());
            if (settings.ThermalResumeC > 0)
            {
                args.Add("-ThermalResumeC");
                args.Add(settings.ThermalResumeC.ToString());
            }
            if (settings.ThermalRequireSensor)
            {
                args.Add("-ThermalRequireSensor");
            }
            if (settings.ThermalWatchdog)
            {
                // 编码中挂起：引擎侧默认 30 秒采样 / 最长挂起 600 秒，队列不另设口径。
                args.Add("-ThermalWatchdog");
            }
        }
        // V3.29.100：利用率限载同样要能排队跑。两个开关各自独立派发——只观测不节流是
        // 正当用法（先量清楚这台机器），所以不能写成"开了 watchdog 才传 observe"。
        // V3.29.132（P2-3）：队列侧采样器已经负责采集时，纯观测不再重复派发 -GpuUtilObserve。
        if (settings.GpuUtilObserve && !suppressPureGpuObserve)
        {
            args.Add("-GpuUtilObserve");
        }
        if (settings.GpuUtilWatchdog)
        {
            args.Add("-GpuUtilWatchdog");
        }
        // 纯观测被队列侧接管时，连同限载阈值/轮询秒数一起不派发：否则引擎收到一组没有采样通道的调参参数。
        var engineGpuSampling = settings.GpuUtilWatchdog || settings.GpuUtilDownshift
            || (settings.GpuUtilObserve && !suppressPureGpuObserve);
        if (engineGpuSampling && settings.GpuUtilMaxPercent > 0)
        {
            args.Add("-GpuUtilMaxPercent");
            args.Add(settings.GpuUtilMaxPercent.ToString());
        }
        if (engineGpuSampling && settings.GpuUtilPollSeconds > 0)
        {
            args.Add("-GpuUtilPollSeconds");
            args.Add(settings.GpuUtilPollSeconds.ToString());
        }
        // V3.29.104：越线后对后续文件降档。降档要有占用数据才算得动，引擎那边"只开降档"
        // 会在启动时直接 throw（一个计数器都不读 = 开关静默失效）。无人值守的批次不该因为
        // 一个前置条件整票失败，所以这里就地补一个"只观测"——用户要的是降档，观测只是手段。
        if (settings.GpuUtilDownshift)
        {
            if (!settings.GpuUtilObserve && !settings.GpuUtilWatchdog)
            {
                args.Add("-GpuUtilObserve");
            }
            args.Add("-GpuUtilDownshift");
            if (settings.GpuUtilDownshiftAfterFiles > 0)
            {
                args.Add("-GpuUtilDownshiftAfterFiles");
                args.Add(settings.GpuUtilDownshiftAfterFiles.ToString());
            }
            if (settings.GpuUtilDownshiftQpStep > 0)
            {
                args.Add("-GpuUtilDownshiftQpStep");
                args.Add(settings.GpuUtilDownshiftQpStep.ToString());
            }
            if (settings.GpuUtilDownshiftCrfStep > 0)
            {
                args.Add("-GpuUtilDownshiftCrfStep");
                args.Add(settings.GpuUtilDownshiftCrfStep.ToString());
            }
            if (settings.GpuUtilDownshiftMaxSteps > 0)
            {
                args.Add("-GpuUtilDownshiftMaxSteps");
                args.Add(settings.GpuUtilDownshiftMaxSteps.ToString());
            }
        }
    }

    private static void AppendImageArguments(List<string> args, BatchSettings settings)
    {
        args.Add("-Profile");
        args.Add(settings.ImageProfile);
        args.Add("-TargetFormat");
        args.Add(settings.ImageTargetFormat);
        if (settings.ImageQuality > 0)
        {
            args.Add("-Quality");
            args.Add(settings.ImageQuality.ToString());
        }
        if (string.Equals(settings.ImageTargetFormat, "JPEG", StringComparison.OrdinalIgnoreCase))
        {
            // 透明图转 JPEG 必须给底色，否则引擎启动即报错（docs/CLI-AND-TUI-USAGE.md §3.4）
            args.Add("-AlphaBackground");
            args.Add("255 255 255");
        }
        args.Add("-MaxWorkers");
        args.Add("1"); // 队列强制单 Worker
        if (!string.IsNullOrWhiteSpace(settings.VipsPath))
        {
            args.Add("-VipsPath");
            args.Add(settings.VipsPath);
        }
    }

    private static void AppendAudioArguments(List<string> args, BatchSettings settings)
    {
        args.Add("-Preset");
        args.Add(settings.AudioPreset);
        args.Add("-AudioMinGainPercent");
        args.Add(settings.AudioMinGainPercent.ToString(System.Globalization.CultureInfo.InvariantCulture));
        args.Add("-VerifyTimeoutSeconds");
        args.Add(settings.VerifyTimeoutSeconds.ToString());
        args.Add("-ProbeTimeoutSeconds");
        args.Add(settings.ProbeTimeoutSeconds.ToString());
        args.Add("-EncodeTimeoutSeconds");
        args.Add(settings.EncodeTimeoutSeconds.ToString());
    }
}