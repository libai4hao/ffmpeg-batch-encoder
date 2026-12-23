#Requires -Version 7.0
# 视频引擎内部模块：VideoPolicy.ps1（V3.29.124 Phase 1，自 Compress-Video.ps1 按职责拆出）。
# 由 Compress-Video.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Test-VideoFileName([string]$Name) {
    # 与 Get-VideoNameInfo 同一套识别规则（含中文全角分隔符），但只需要"是不是视频"，
    # 供 -InputListPath 在函数定义之前就能过滤列表条目。扩展名集合只在这里定义一次，
    # Get-VideoNameInfo 也读它，避免两处漂移。
    foreach ($ext in $script:VideoExtensions) {
        if ($Name.EndsWith($ext, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    foreach ($ext in $script:VideoExtensions) {
        $token = $ext.Substring(1)
        if (-not $Name.EndsWith($token, [StringComparison]::OrdinalIgnoreCase)) { continue }
        $prefix = $Name.Substring(0, $Name.Length - $token.Length)
        if ($prefix.Length -lt 2) { continue }
        if ([char]::IsLetterOrDigit($prefix[$prefix.Length - 1])) { continue }
        return $true
    }
    return $false
}

function Get-FallbackAudioBitrate([int]$Channels) {
    # AAC-LC fallback bitrate by channel count. The previous 256k/320k split wasted bits on
    # mono/stereo and under-served 7.1; 128k/192k/256k/320k/448k tracks typical transparency.
    if ($Channels -le 1) { return "128k" }
    if ($Channels -eq 2) { return "192k" }
    if ($Channels -le 4) { return "256k" }
    if ($Channels -le 6) { return "320k" }
    return "448k"
}

function Get-VideoNameInfo([string]$Name) {
    # Windows treats only ASCII "." as the extension separator. Chinese IME commonly produces
    # full-width punctuation instead (for example "视频。mp4"), and users also type spaces or
    # ASCII punctuation before mp4, all of which leave FileInfo.Extension empty even though
    # the file is a normal MP4. Recognise the same video suffixes when they follow any
    # non-alphanumeric separator, and strip that separator from the output base.
    $extensions = $script:VideoExtensions
    foreach ($ext in $extensions) {
        if ($Name.EndsWith($ext, [StringComparison]::OrdinalIgnoreCase)) {
            return [pscustomobject]@{
                Base = $Name.Substring(0, $Name.Length - $ext.Length)
                Extension = $ext.Substring(1).ToLowerInvariant()
                Ambiguous = ($script:AmbiguousExtensions -contains $ext.Substring(1).ToLowerInvariant())
            }
        }
    }
    foreach ($ext in $extensions) {
        $token = $ext.Substring(1)
        if (-not $Name.EndsWith($token, [StringComparison]::OrdinalIgnoreCase)) { continue }
        $prefix = $Name.Substring(0, $Name.Length - $token.Length)
        if ($prefix.Length -lt 2) { continue }
        $separator = $prefix[$prefix.Length - 1]
        if ([char]::IsLetterOrDigit($separator)) { continue }
        return [pscustomobject]@{
            Base = $prefix.Substring(0, $prefix.Length - 1)
            Extension = $token.ToLowerInvariant()
            Ambiguous = ($script:AmbiguousExtensions -contains $token.ToLowerInvariant())
        }
    }
    return $null
}

function Get-EncoderFallbackVerdict([string]$StderrTail) {
    # The AMF→x265 retry only makes sense when AMF is what failed. A batch killed by a full disk, a
    # denied write or an unreadable source would otherwise spend the same wall clock again in x265
    # (a one-hour film is ~3 h at slow) and fail identically at the end. Pure, so the rule is testable
    # without an actual AMF failure: the caller uses Class/Why in the log line.
    $text = [string]$StderrTail
    if ([string]::IsNullOrWhiteSpace($text)) {
        return @{ Allowed = $true; Class = "unknown"; Why = "没有 stderr 信息，按编码器失败处理" }
    }
    $rules = @(
        @{ Class = "io"; Regex = '(?i)no space left|disk (is )?full|permission denied|access is denied|read-only file system|error opening output|cannot open output' },
        @{ Class = "source"; Regex = '(?i)invalid data found when processing input|moov atom not found|error while decoding|error opening input|no such file or directory|could not find codec parameters|truncated|partial file' }
    )
    foreach ($rule in $rules) {
        $hit = [regex]::Match($text, $rule.Regex)
        if ($hit.Success) { return @{ Allowed = $false; Class = $rule.Class; Why = $hit.Value } }
    }
    return @{ Allowed = $true; Class = "encoder"; Why = "未匹配到 IO/源文件错误特征" }
}

function New-FfmpegArgs {
    # Builds the ffmpeg argument list for one file. Pulled out of Invoke-One so it can be exercised
    # without running ffmpeg: it holds the only decisions about stream mapping, audio/subtitle codec
    # policy, colour tags and the encoder block.
    [CmdletBinding()]
    param(
        [IO.FileInfo]$File,
        $VideoStream,
        $AudioStreams,
        $SubStreams,
        [bool]$NeedScale,
        [string]$ScaleFilter,
        [string]$Encoder,
        [string]$Profile,
        [string]$Preset,
        [int]$CRF,
        [string]$OutputPixelFormat,
        [string]$OutputProfile,
        [int]$X265Pools,
        [int]$X265FrameThreads,
        [int]$DecoderThreads = 0,
        [int]$FilterThreads = 0,
        [string]$AmfRateControl = "cqp",
        [string]$AmfQuality = "balanced",
        [int]$AmfQpI = 24,
        [int]$AmfQpP = 26,
        [bool]$AmfVbaq = $false,
        [bool]$AmfPreAnalysis = $false,
        [string]$DeinterlaceFilter = "",
        [int]$ScaleWidth = 0,
        [int]$ScaleHeight = 0,
        [string]$HdrMasterDisplay = "",
        [string]$HdrMaxCll = "",
        [string]$HardwareDecode = "off",
        [bool]$HardwareScale = $false,
        [string]$Primaries,
        [string]$Transfer,
        [string]$ColorSpace,
        [string]$PixelFormat,
        [int]$ProgressRefreshSeconds,
        [string]$Temp,
        # V3.24.0：规范化后的封面 JPEG。非空时作为第二个输入，并在所有音频/字幕映射之后追加
        # -map 1:0，使它恒为第二条视频流（v:1），主视频恒为 v:0。
        [string]$ThumbCoverPath = ""
    )
    $v = $VideoStream
    $transferTagDropped = $false
    $sourceColorRange = ""
        $ffArgs = New-Object System.Collections.Generic.List[string]
        foreach ($a in @("-hide_banner","-nostdin","-y")) { $ffArgs.Add([string]$a) }
        # -filter_threads is a global option and must be set before the filtergraph is built; it caps
        # the slice threads lanczos scaling may use. -threads before -i caps the decoder. Both default
        # to FFmpeg's own choice (all logical cores), which is why a "pools=8" run still showed 16-core
        # load on 4K HEVC sources: the encoder was bounded, the decode/scale path was not.
        if ($FilterThreads -gt 0) { $ffArgs.Add("-filter_threads"); $ffArgs.Add([string]$FilterThreads) }
        if ($DecoderThreads -gt 0) { $ffArgs.Add("-threads"); $ffArgs.Add([string]$DecoderThreads) }
        # -hwaccel is an input option: it must sit before -i. D3D11VA frames stay on the GPU only when
        # the encoder can take them (hevc_amf can). For x265 the frames are downloaded automatically,
        # which is why this path is opt-in: measurements on the reference box show it is slower than
        # software decode for both 1080p H.264 and 4K HEVC 10-bit (see docs/Performance-Estimates.md).
        if ($HardwareDecode -eq "d3d11va") {
            $ffArgs.Add("-hwaccel"); $ffArgs.Add("d3d11va")
            if ($Encoder -eq "amf-hevc") { $ffArgs.Add("-hwaccel_output_format"); $ffArgs.Add("d3d11") }
        }
        foreach ($a in @("-i",$File.FullName)) { $ffArgs.Add([string]$a) }
        # 第二个输入：封面 JPEG。必须紧跟主输入、且在任何 -map 之前 —— 实测把 -i 放在主视频的
        # -map 之后，ffmpeg 会把这个 -map 当成对封面输入的选项，直接 "Error parsing options"。
        $thumbInputIndex = -1
        if (-not [string]::IsNullOrWhiteSpace($ThumbCoverPath)) {
            $ffArgs.Add("-i"); $ffArgs.Add($ThumbCoverPath)
            $thumbInputIndex = 1
        }
        $ffArgs.Add("-map"); $ffArgs.Add("0:$(Get-ObjectField $v "index" 0)")


        # Copy common MP4-compatible lossy/lossless codecs. Convert FLAC and integer PCM to ALAC.
        # Float PCM and uncommon codecs fall back to AAC because ALAC accepts integer PCM sample formats.
        for ($i=0; $i -lt $audioStreams.Count; $i++) {
            $s = $audioStreams[$i]
            $audioCodec = [string](Get-ObjectField $s "codec_name" "")
            $ffArgs.Add("-map"); $ffArgs.Add("0:$(Get-ObjectField $s "index" 0)")
            if (@("aac","mp3","ac3","eac3","alac") -contains $audioCodec) {
                $ffArgs.Add("-c:a:$i"); $ffArgs.Add("copy")
            } elseif (@("flac","pcm_s16le","pcm_s24le","pcm_s32le") -contains $audioCodec) {
                $ffArgs.Add("-c:a:$i"); $ffArgs.Add("alac")
            } else {
                $ffArgs.Add("-c:a:$i"); $ffArgs.Add("aac")
                $sourceChannels = [int](Convert-ToInvariantDouble (Get-ObjectField $s "channels" 2))
                if ($sourceChannels -lt 1) { $sourceChannels = 2 }
                $ffArgs.Add("-b:a:$i"); $ffArgs.Add((Get-FallbackAudioBitrate $sourceChannels))
            }
        }


        # MP4 text subtitles: convert to mov_text. Bitmap subtitles and ASS styling/attachments cannot be preserved fully in MP4.
        for ($i=0; $i -lt $subStreams.Count; $i++) {
            $ffArgs.Add("-map"); $ffArgs.Add("0:$(Get-ObjectField $subStreams[$i] "index" 0)")
            $ffArgs.Add("-c:s:$i"); $ffArgs.Add("mov_text")
        }
        if ($thumbInputIndex -ge 0) {
            # 封面必须最后映射：这样 v:0 恒为主视频、v:1 恒为封面，-c:v:1 copy 不会打错流。
            # JPEG 直通不重编码：封面在生成阶段已经是规范化后的 mjpeg（§5.2 Export-SourceCover）。
            $ffArgs.Add("-map"); $ffArgs.Add(("{0}:0" -f $thumbInputIndex))
            $ffArgs.Add("-c:v:1"); $ffArgs.Add("copy")
            $ffArgs.Add("-disposition:v:1"); $ffArgs.Add("attached_pic")
        }
        $ffArgs.Add("-map_metadata"); $ffArgs.Add("0")
        $ffArgs.Add("-map_chapters"); $ffArgs.Add("0")


        $videoFilters = New-Object System.Collections.Generic.List[string]
        if (-not [string]::IsNullOrWhiteSpace($DeinterlaceFilter)) { $videoFilters.Add($DeinterlaceFilter) }
        # GPU scaling only survives end-to-end on the AMF path: vpp_amf emits AMF surfaces that
        # hevc_amf consumes directly. scale_d3d11 output is rejected by hevc_amf and its 10-bit (p010)
        # mode fails on this driver, so x265 always scales on the CPU after a download.
        $gpuScale = $HardwareScale -and $HardwareDecode -eq "d3d11va" -and $Encoder -eq "amf-hevc" -and $ScaleWidth -gt 0 -and $ScaleHeight -gt 0
        if ($needScale) {
            # ${...} braces are mandatory here: "$ScaleWidth:h" would be parsed as a scope qualifier
            # and silently expand to an empty width ("vpp_amf=w==720").
            if ($gpuScale) { $videoFilters.Add(("vpp_amf=w={0}:h={1}" -f $ScaleWidth, $ScaleHeight)) } else { $videoFilters.Add($scaleFilter) }
        }
        if ($videoFilters.Count -gt 0) {
            # -vf 是 -filter:v 的别名；不限流时它同时作用于封面流，而封面是 -c:v:1 copy，实测直接
            # 报 "Filtering and streamcopy cannot be used together"（exit -22）。必须限到 v:0。
            $ffArgs.Add("-filter:v:0"); $ffArgs.Add([string]::Join(",", [string[]]$videoFilters.ToArray()))
        }
        # Verified against libx265: it rejects gamma22/gamma28 ("Invalid value for transfer") and
        # then writes no VUI transfer at all. Neither encoder can signal these, so the tag is
        # dropped by design and output validation allows exactly that.
        $unrepresentableTransfers = @("gamma22","gamma28")
        if ($transfer -in $unrepresentableTransfers) {
            $transferTagDropped = $true
            Write-Log "源色 transfer=$transfer 无法写入 HEVC VUI（编码器只接受有限名称）；输出 transfer 标记将为 unknown，其余流程继续：$($File.FullName)" "WARN" "color-transfer-not-representable" @{ source=$File.FullName; transfer=$transfer; encoder=$Encoder }
        }
        if ($Encoder -eq "x265") {
            $x265Params = "pools=${X265Pools}:frame-threads=${X265FrameThreads}:" + [string]$script:Profiles[$Profile].X265
            $allowedPrimaries = @("bt709","bt470m","bt470bg","smpte170m","smpte240m","film","bt2020","smpte428","smpte431","smpte432","jedec-p22")
            $allowedTransfers = @("bt709","bt470m","bt470bg","smpte170m","smpte240m","linear","log100","log316","iec61966-2-4","bt1361e","iec61966-2-1","bt2020-10","bt2020-12","smpte2084","smpte428","arib-std-b67")
            $allowedMatrices = @("gbr","bt709","fcc","bt470bg","smpte170m","smpte240m","ycgco","bt2020nc","bt2020c","smpte2085","chroma-derived-nc","chroma-derived-c","ictcp")
            if ($primaries -in $allowedPrimaries) { $x265Params += ":colorprim=$primaries" }
            if ($transfer -in $allowedTransfers) {
                $x265Params += ":transfer=$transfer"
            }
            if ($colorSpace -in $allowedMatrices) { $x265Params += ":colormatrix=$colorSpace" }
            # HDR10 pass-through: libx265 re-emits the mastering-display / MaxCLL SEI from these values,
            # and repeat-headers keeps the SEI attached to every keyframe so streamed copies keep it.
            if ($HdrMasterDisplay -or $HdrMaxCll) {
                if ($HdrMasterDisplay) { $x265Params += ":master-display=$HdrMasterDisplay" }
                if ($HdrMaxCll) { $x265Params += ":max-cll=$HdrMaxCll" }
                $x265Params += ":hdr10=1:repeat-headers=1"
            }
            foreach ($a in @("-c:v:0","libx265","-preset",$Preset,"-crf",[string]$CRF,"-pix_fmt:v:0",$outputPixelFormat,"-profile:v:0",$outputProfile,"-tag:v:0","hvc1","-x265-params",$x265Params)) { $ffArgs.Add([string]$a) }
        } else {
            # AMF rate control. cqp is the historical fallback: its QP values are not numerically
            # equivalent to x265 CRF. qvbr lets the encoder target quality and hold the bitrate down,
            # which is usually better at the same visual quality, but on this kit it stays opt-in
            # until Benchmark-Profile has measured both tiers against x265.
            # 编码器也必须限流到 v:0：不限流的 -c:v 会覆盖后面的 -c:v:1 copy，封面被重编成 hevc，
            # 而 mp4 不允许把 hevc 当 attached_pic，实测直接 "Could not find tag for codec hevc in stream #2"。
            $amfArgs = @("-c:v:0","hevc_amf","-usage","transcoding","-quality",$AmfQuality)
            if ($AmfRateControl -eq "qvbr") {
                $amfQualityLevel = [math]::Max(0, [math]::Min(51, $CRF))
                $amfArgs += @("-rc","qvbr","-qvbr_quality_level",[string]$amfQualityLevel)
            } else {
                $amfArgs += @("-rc","cqp","-qp_i",[string]$AmfQpI,"-qp_p",[string]$AmfQpP)
                # V3.29.41：cqp 只认 QP（profile→QP 映射与 -AmfQpI/-AmfQpP），CRF/Preset 不进码流。
                # 显式传了 -CRF 就明说一句，别让人对着"CRF 22 却没变化"猜。整批只记一次。
                # V3.29.46：两个开关都用 Get-Variable 读，不直接写 $script:xxx —— 本文件会被
                # Test-Hdr-And-Hardware 这类测试用 AST 抽取单独定义函数，脚本体一行都不会跑，
                # 那时赋值从未发生，StrictMode 下直接读就是"变量未设置"异常（实测把该测试打红）。
                $crfExplicitNow = $false
                $crfAlreadyLogged = $false
                $crfFlagVar = Get-Variable -Name CrfExplicit -Scope Script -ErrorAction SilentlyContinue
                if ($null -ne $crfFlagVar) { $crfExplicitNow = [bool]$crfFlagVar.Value }
                $crfLoggedVar = Get-Variable -Name AmfCrfIgnoredLogged -Scope Script -ErrorAction SilentlyContinue
                if ($null -ne $crfLoggedVar) { $crfAlreadyLogged = [bool]$crfLoggedVar.Value }
                if ($crfExplicitNow -and -not $crfAlreadyLogged) {
                    Set-Variable -Name AmfCrfIgnoredLogged -Value $true -Scope Script
                    Write-Log ("AMF cqp 不读 -CRF（当前 CRF={0}）：画质由 profile 映射与 -AmfQpI/-AmfQpP 决定；要按 CRF 走请用 -AmfRateControl qvbr 或 -Encoder x265" -f $CRF) "WARN" "amf-crf-ignored" @{ crf = $CRF; profile = $Profile; amfQpI = $AmfQpI; amfQpP = $AmfQpP; amfRateControl = $AmfRateControl } -Key
                }
            }
            if ($AmfVbaq) { $amfArgs += @("-vbaq","1") }
            if ($AmfPreAnalysis) { $amfArgs += @("-preanalysis","1") }
            if ($HardwareDecode -eq "d3d11va" -and $gpuScale) {
                # vpp_amf already hands AMF surfaces to the encoder; an explicit -pix_fmt makes the
                # wrapper negotiate a software format and fails with "Invalid argument".
                $amfArgs += @("-profile:v:0","main","-tag:v:0","hvc1")
            } elseif ($HardwareDecode -eq "d3d11va") {
                # Zero-copy: hevc_amf consumes d3d11 surfaces directly. Asking for nv12 here forces a
                # download and the encoder rejects the mismatched hw_frames_ctx.
                $amfArgs += @("-pix_fmt:v:0","d3d11","-profile:v:0","main","-tag:v:0","hvc1")
            } else {
                $amfArgs += @("-pix_fmt:v:0","nv12","-profile:v:0","main","-tag:v:0","hvc1")
            }
            foreach ($a in $amfArgs) { $ffArgs.Add([string]$a) }
        }
        $sourceColorRange = [string](Get-ObjectField $v "color_range" "")
        # 颜色类选项全部限流到 v:0：封面是 copy 流，把 bt709 这类标签写上去会让它自称与像素内容
        # 不符的色彩（实测封面会保留自身 pc/bt470bg，但显式限域才是正确意图，且不依赖版本行为）。
        if ($sourceColorRange -in @("tv","pc")) {
            $ffArgs.Add("-color_range:v:0"); $ffArgs.Add($sourceColorRange)
        } elseif ($pixelFormat -eq "yuvj420p") {
            # Legacy JPEG-range pixel format implies full range even if FFprobe omitted color_range.
            $sourceColorRange = "pc"
            $ffArgs.Add("-color_range:v:0"); $ffArgs.Add("pc")
        }
        if ($primaries -and $primaries -ne "unknown") { $ffArgs.Add("-color_primaries:v:0"); $ffArgs.Add($primaries) }
        # When the transfer is unrepresentable the tag is dropped by design, so it must not be
        # handed to libx265 through -color_trc either: FFmpeg copies AVCodecContext.color_trc into
        # the x265 VUI request, which contradicts "drop the tag" and depends on the encoder build
        # rejecting it. Validation below already accepts an unknown transfer in this case.
        if ($transfer -and $transfer -ne "unknown" -and -not $transferTagDropped) { $ffArgs.Add("-color_trc:v:0"); $ffArgs.Add($transfer) }
        if ($colorSpace -and $colorSpace -ne "unknown") { $ffArgs.Add("-colorspace:v:0"); $ffArgs.Add($colorSpace) }
        # -fps_mode 不限流会把封面当成 1 帧视频流做帧率同步，轻则告警重则改变其时间戳，同样限到 v:0。
        foreach ($a in @("-fps_mode:v:0","passthrough","-max_muxing_queue_size","2048","-movflags","+faststart","-stats_period",[string]$ProgressRefreshSeconds,"-progress","pipe:1","-nostats",$temp)) { $ffArgs.Add([string]$a) }
    return [pscustomobject]@{
        Arguments = $ffArgs
        TransferTagDropped = [bool]$transferTagDropped
        SourceColorRange = [string]$sourceColorRange
    }
}

function Get-VideoThreadBudgetPlan {
    # V3.29.130：解码 / 滤镜两个分项上限的唯一推导入口（纯函数，不读进程状态、不写日志）。
    # 此前两者各自取"逻辑核数一半，落在 2..8"，16 核上各得 8：解码 8 + 滤镜 8 + x265 pools 8 = 24 项上限 > 16 核，
    # 没有任何一处对"整条编码流水线最多用多少核"负责。
    # 预算口径：解码 + 滤镜 ≤ 核数 - 编码器线程池 - 1（给系统留 1 核），下限 4、上限 16；解码占 60%、滤镜占余量，
    # 两者各自落在 2..8。X265Pools 默认 8 不在本函数里改：它进了 encoderParamHash，改默认会让存量 x265 归档
    # 判 SKIPPED_STALE_EXISTING，所以只把它当作已占用的固定额扣掉（显式 -X265Pools 仍会改变预算）。
    # 完整解码验证与编码阶段互斥（编码进程退出后才跑），不在这里相加，单独由 -VerifyThreads 推导（核数 1/4，2..4）。
    # 返回的是分项上限的起始假设，不是实测最优：0.6 / 0.4 的切分需要用真实素材 A/B 校准。
    [CmdletBinding()]
    param(
        [ValidateRange(1, 1024)][int]$LogicalCores,
        [ValidateRange(1, 32)][int]$EncoderPoolThreads = 8,
        [ValidateRange(0.2, 0.8)][double]$DecoderShare = 0.6
    )
    # 预算 = 钳制到 [4, 16] 的 (核数 - pools - 1)。低核机器（8 核、pools 8）扣完是负数，钳到下限 4。
    $budget = [Math]::Max(4, [Math]::Min(16, $LogicalCores - $EncoderPoolThreads - 1))
    $decoder = [Math]::Max(2, [Math]::Min(8, [int][Math]::Round($budget * $DecoderShare)))
    $filter = [Math]::Max(2, [Math]::Min(8, $budget - $decoder))
    return [pscustomobject]@{
        LogicalCores = $LogicalCores
        EncoderPoolThreads = $EncoderPoolThreads
        Budget = $budget
        DecoderThreads = $decoder
        FilterThreads = $filter
    }
}

