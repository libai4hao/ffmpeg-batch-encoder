#Requires -Version 7.0
# 视频引擎内部模块：VideoThumbnail.ps1（V3.29.124 Phase 1，自 Compress-Video.ps1 按职责拆出）。
# 由 Compress-Video.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Get-PrimaryVideoStreams($Streams) {
    # 调用方一律用 @(Get-PrimaryVideoStreams $streams)：单个元素会被 PowerShell 展开。
    $primary = @()
    foreach ($stream in @($Streams)) {
        if ([string](Get-ObjectField $stream "codec_type" "") -ne "video") { continue }
        if ([int](Get-ObjectField (Get-ObjectField $stream "disposition") "attached_pic" 0) -eq 1) { continue }
        $primary += $stream
    }
    return $primary
}

function Get-PrimaryVideoStream($Streams) {
    # 取第一条主视频流；没有则返回 $null（源只有一个封面图时就是这种情况）。
    $primary = @(Get-PrimaryVideoStreams $Streams)
    if ($primary.Count -eq 0) { return $null }
    return $primary[0]
}

function Get-CoverStream($Streams) {
    # 第一条 attached_pic 流。多张封面时取第一条，顺序由容器决定，调用方只当"有/没有"用。
    foreach ($stream in @($Streams)) {
        if ([string](Get-ObjectField $stream "codec_type" "") -ne "video") { continue }
        if ([int](Get-ObjectField (Get-ObjectField $stream "disposition") "attached_pic" 0) -eq 1) { return $stream }
    }
    return $null
}

function Get-EvenEdge([double]$Value) {
    # 偶数边：mjpeg 与多数缩略图消费方对奇数尺寸的色度取样不友好。
    $rounded = [int][math]::Round($Value, [MidpointRounding]::AwayFromZero)
    if ($rounded -lt 2) { return 2 }
    if ($rounded % 2 -ne 0) { return $rounded + 1 }
    return $rounded
}

function Get-ThumbnailTargetSize($Geometry, [int]$MaxEdge) {
    # 长边上限，不是宽度上限：竖屏 1080x1920 的正确封面是 360x640，而不是 640x1138。
    # 不主动放大：源显示尺寸比上限小就保持原样，免得把 320x180 的源糊成 640x360。
    $displayWidth = [int](Get-ObjectField $Geometry "DisplayWidth" 0)
    $displayHeight = [int](Get-ObjectField $Geometry "DisplayHeight" 0)
    $aspect = [double](Get-ObjectField $Geometry "DisplayAspect" 0.0)
    if ($displayWidth -le 0 -or $displayHeight -le 0) {
        $displayWidth = [math]::Max(2, [int](Get-ObjectField $Geometry "Width" 16))
        $displayHeight = [math]::Max(2, [int](Get-ObjectField $Geometry "Height" 9))
        $aspect = $displayWidth / [double]$displayHeight
    }
    if ($aspect -le 0) { $aspect = $displayWidth / [double]$displayHeight }
    if ($aspect -ge 1.0) {
        $width = [math]::Min([double]$MaxEdge, [double]$displayWidth)
        $height = $width / $aspect
    } else {
        $height = [math]::Min([double]$MaxEdge, [double]$displayHeight)
        $width = $height * $aspect
    }
    return [pscustomobject]@{
        Width = (Get-EvenEdge $width)
        Height = (Get-EvenEdge $height)
        Aspect = [double]$aspect
    }
}

function Get-CoverSeekSeconds([double]$Duration, [int]$Percent) {
    # 0% 与 95% 都允许，但总时长未知（探测失败/容器无时长）时只能取首帧。
    if ($Duration -le 0) { return 0.0 }
    $clamped = [math]::Max(0, [math]::Min(95, $Percent))
    return [math]::Round($Duration * ($clamped / 100.0), 3)
}

function Test-CoverHdrSource($VideoStream) {
    # PQ / HLG 直接出图是一张灰片：必须先线性化，再 tonemap 回 bt709。
    $transfer = [string](Get-ObjectField $VideoStream "color_transfer" "")
    return ($transfer -eq "smpte2084" -or $transfer -eq "arib-std-b67")
}

function Get-ThumbnailParamSignature([string]$Mode, [int]$Percent, [int]$MaxEdge, [int]$Quality) {
    # 只描述封面本身的参数，只进 thumbnailParamHash，绝不进 encoderParamHash：复用判定对
    # encoderParamHash 是等值比较，把封面参数并进去等于让所有旧清单失效、整库重压。
    if ($Mode -eq "none") { return "none" }
    $parts = @($Mode)
    # source 模式不看取帧位置，把它写进指纹只会让"改了一个没用的参数"冒出新指纹。
    if ($Mode -in @("auto","frame")) { $parts += "percent=$Percent" }
    $parts += "maxEdge=$MaxEdge"
    $parts += "q=$Quality"
    return ($parts -join "|")
}

function Export-SourceCover($Path, $CoverStream, [string]$OutJpg, [int]$MaxEdge, [int]$Quality, [string]$LogPath = "") {
    # 源封面不一定是 JPEG：MP4 里 PNG 也能当 attached_pic，而 -c copy 只搬码流、不会转码。
    # 所以统一出口格式：能直通就直通（mjpeg + SAR 1:1 + 无旋转 + 未超长边），否则解码重编 mjpeg。
    # 失败返回 $null，由调用方决定回退（auto 取帧）还是跳过（source 不生成）。
    if ($null -eq $CoverStream) { return $null }
    # 全局流索引，不是视频序号：音轨排在前面时 0:v:1 会指到别的流上。
    $streamIndex = [int](Get-ObjectField $CoverStream "index" -1)
    if ($streamIndex -lt 0) { return $null }
    $geometry = Get-DisplayGeometry $CoverStream
    $codec = [string](Get-ObjectField $CoverStream "codec_name" "")
    $longEdge = [math]::Max($geometry.Width, $geometry.Height)
    $rotationFlat = [math]::Abs([double]$geometry.Rotation) -lt 1
    $sarFlat = [math]::Abs([double]$geometry.Sar - 1.0) -lt 0.001
    $canCopy = ($codec -eq "mjpeg") -and ($longEdge -gt 0) -and ($longEdge -le $MaxEdge) -and $rotationFlat -and $sarFlat
    # 封面单步上限 10 秒（不是探测超时）：三档重试会把一次挂起放大三倍。
    # 单元测试只 dot-source 单个函数、不执行脚本头部，所以带回退值。
    $timeout = 10
    $opTimeoutVar = Get-Variable -Name ThumbnailOpTimeoutSeconds -Scope Script -ErrorAction SilentlyContinue
    if ($null -ne $opTimeoutVar -and [int]$opTimeoutVar.Value -gt 0) { $timeout = [int]$opTimeoutVar.Value }
    if ($canCopy) {
        $copyArgs = @("-hide_banner","-nostdin","-y","-v","error","-i",$Path,"-map",("0:{0}" -f $streamIndex),"-c","copy",$OutJpg)
        $copy = Invoke-LoggedNative $script:FFmpeg $copyArgs $LogPath -TimeoutSeconds $timeout
        if (-not $copy.TimedOut -and $copy.ExitCode -eq 0 -and (Test-Path -LiteralPath $OutJpg -PathType Leaf)) {
            $copyBytes = (Get-Item -LiteralPath $OutJpg).Length
            if ($copyBytes -gt 0 -and $copyBytes -le $script:ThumbnailHardMaxBytes) {
                return [pscustomobject]@{ Path = $OutJpg; Bytes = [long]$copyBytes; SourceCodec = $codec; Normalized = $false }
            }
            # "长边合规"不等于"体积合规"：q1 的大图直通后仍会超过 512 KB 硬上限，三档重试只会
            # 反复复制同一张，最后稳定没有封面。降到重编分支去缩放/降质。
            try { Remove-Item -LiteralPath $OutJpg -Force } catch { Write-SwallowedException "delete-oversize-copy" $_.Exception.Message }
        }
    }
    $target = Get-ThumbnailTargetSize $geometry $MaxEdge
    $arguments = @(
        "-hide_banner","-nostdin","-y","-v","error",
        "-i",$Path,
        "-map",("0:{0}" -f $streamIndex),
        "-frames:v","1",
        "-vf",("scale={0}:{1}:flags=lanczos,setsar=1" -f $target.Width, $target.Height),
        "-c:v","mjpeg",
        "-q:v",[string]$Quality,
        $OutJpg
    )
    $result = Invoke-LoggedNative $script:FFmpeg $arguments $LogPath -TimeoutSeconds $timeout
    if ($result.TimedOut -or $result.ExitCode -ne 0) { return $null }
    if (-not (Test-Path -LiteralPath $OutJpg -PathType Leaf)) { return $null }
    $bytes = (Get-Item -LiteralPath $OutJpg).Length
    if ($bytes -le 0) { return $null }
    return [pscustomobject]@{
        Path = $OutJpg
        Bytes = [long]$bytes
        SourceCodec = $codec
        Normalized = $true
    }
}

function New-ThumbnailImage([string]$Path, [double]$Duration, [int]$Percent, [string]$OutJpg, [int]$MaxEdge, [int]$Quality, $VideoStream, [int]$VideoOrdinal = 0, [string]$LogPath = "") {
    # -ss 在 -i 之前：只解到目标点，不用扫全片。$VideoOrdinal 是"第几条视频流"，不是全局 index；
    # 编码前源里还没有封面，主视频恒为 0，保留参数是为了让调用方永远只交出一种序号。
    $geometry = Get-DisplayGeometry $VideoStream
    $target = Get-ThumbnailTargetSize $geometry $MaxEdge
    $seek = Get-CoverSeekSeconds $Duration $Percent
    $seekText = $seek.ToString("0.###", [Globalization.CultureInfo]::InvariantCulture)
    $filters = @()
    if (Test-CoverHdrSource $VideoStream) {
        $filters += "zscale=t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,format=yuv420p"
    }
    $filters += ("scale={0}:{1}:flags=lanczos" -f $target.Width, $target.Height)
    $filters += "setsar=1"
    $arguments = @(
        "-hide_banner","-nostdin","-y","-v","error",
        "-ss",$seekText,
        "-i",$Path,
        "-map",("0:v:{0}" -f $VideoOrdinal),
        "-frames:v","1",
        "-vf",($filters -join ","),
        "-c:v","mjpeg",
        "-q:v",[string]$Quality,
        $OutJpg
    )
    # 封面单步上限 10 秒：长时间挂起只说明这张图/这一帧有问题，重试不会变快。
    # 单元测试只 dot-source 单个函数、不执行脚本头部，所以带回退值。
    $timeout = 10
    $opTimeoutVar = Get-Variable -Name ThumbnailOpTimeoutSeconds -Scope Script -ErrorAction SilentlyContinue
    if ($null -ne $opTimeoutVar -and [int]$opTimeoutVar.Value -gt 0) { $timeout = [int]$opTimeoutVar.Value }
    $result = Invoke-LoggedNative $script:FFmpeg $arguments $LogPath -TimeoutSeconds $timeout
    if ($result.TimedOut -or $result.ExitCode -ne 0) { return $null }
    if (-not (Test-Path -LiteralPath $OutJpg -PathType Leaf)) { return $null }
    $bytes = (Get-Item -LiteralPath $OutJpg).Length
    if ($bytes -le 0) { return $null }
    return [pscustomobject]@{
        Path = $OutJpg
        Bytes = [long]$bytes
        Width = $target.Width
        Height = $target.Height
        SeekSeconds = $seek
    }
}

function Test-ThumbnailImage([string]$Path, [int]$MaxEdge, [string]$LogPath = "", [double]$ExpectedAspect = 0.0, [bool]$RequireAspectMatch = $false) {
    # 只看"文件存在、大小、尺寸"不够：主视频验证通过而封面是坏图，正是这条路最容易漏的失败，
    # 所以这里必须真解码一帧。宽高比只对 frame 来源有意义 —— 源封面可能是方图海报。
    $failed = {
        param([string]$Reason)
        [pscustomobject]@{ Ok = $false; Reason = $Reason; Width = 0; Height = 0; Bytes = 0; Codec = "" }
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return (& $failed "MISSING") }
    $bytes = (Get-Item -LiteralPath $Path).Length
    if ($bytes -le 0) { return (& $failed "EMPTY") }
    if ($bytes -gt $script:ThumbnailHardMaxBytes) { return (& $failed "TOO_LARGE") }
    $probe = $null
    try { $probe = Get-Probe $Path } catch { return (& $failed "UNREADABLE") }
    $stream = @(Get-ObjectField $probe "streams" @()) | Select-Object -First 1
    if ($null -eq $stream) { return (& $failed "NO_STREAM") }
    $codec = [string](Get-ObjectField $stream "codec_name" "")
    if ($codec -ne "mjpeg") { return (& $failed ("CODEC_" + $codec)) }
    $width = [int](Get-ObjectField $stream "width" 0)
    $height = [int](Get-ObjectField $stream "height" 0)
    if ($width -le 0 -or $height -le 0) { return (& $failed "NO_DIMENSIONS") }
    if ([math]::Max($width, $height) -gt ($MaxEdge + 2)) { return (& $failed "EDGE_TOO_LONG") }
    if ($RequireAspectMatch -and $ExpectedAspect -gt 0) {
        $actualAspect = $width / [double]$height
        if ([math]::Abs($actualAspect - $ExpectedAspect) / $ExpectedAspect -gt 0.02) { return (& $failed "ASPECT_MISMATCH") }
    }
    # 封面单步上限 10 秒：长时间挂起只说明这张图/这一帧有问题，重试不会变快。
    # 单元测试只 dot-source 单个函数、不执行脚本头部，所以带回退值。
    $timeout = 10
    $opTimeoutVar = Get-Variable -Name ThumbnailOpTimeoutSeconds -Scope Script -ErrorAction SilentlyContinue
    if ($null -ne $opTimeoutVar -and [int]$opTimeoutVar.Value -gt 0) { $timeout = [int]$opTimeoutVar.Value }
    # V3.29.130：封面解码也走同一个验证线程上限（只解 1 帧；读不到脚本作用域的 -VerifyThreads 时不传）。
    $decode = Invoke-LoggedNative $script:FFmpeg (@("-nostdin","-v","error","-xerror") + @(Get-DecodeVerifyThreadArgs) + @("-i",$Path,"-frames:v","1","-f","null","NUL")) $LogPath -TimeoutSeconds $timeout
    if ($decode.TimedOut -or $decode.ExitCode -ne 0) { return (& $failed "DECODE_FAILED") }
    return [pscustomobject]@{ Ok = $true; Reason = "OK"; Width = $width; Height = $height; Bytes = [long]$bytes; Codec = $codec }
}

