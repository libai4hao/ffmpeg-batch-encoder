#Requires -Version 5.1
<#
.SYNOPSIS
给已经有 MP4 产物补写内嵌封面（covr / attached_pic），让资源管理器在没装 HEVC 解码扩展的机器上也能显示缩略图。

.DESCRIPTION
本脚本只做一件事：往现有 MP4 里加一条 attached_pic 图片流。整条路径是
-c copy 封装，不重编码、不解码视频、不改变任何码流字节，几秒一个文件；
HEVC 依旧不能解码的机器也能出缩略图，因为外壳取的是封面而不是视频帧。

它解决的是"V3.23.0 及更早压出来的产物没有封面"这一段存量：重新压制一遍要
几十分钟到几小时，补封面只要几秒。

每个文件走这几步，任一步失败都保留原文件不动：

  1. ffprobe 探测。没有视频流 -> SKIPPED_NOT_VIDEO；已有 attached_pic 且没给
     -Overwrite -> SKIPPED_HAS_COVER（不会静默替换你自己的封面）。
  2. 取帧：默认在总时长的 10% 处取 1 帧，长边不超过 -MaxEdge（别名 -MaxWidth），
     JPEG 质量 -Quality。10% 而不是第 0 帧，是因为首帧常是黑场、台标或版权页。
     HDR（PQ / HLG）源走 zscale+tonemap，否则封面会发灰。
  3. 封装：源流全部原样 copy，追加封面作为最后一条视频流并标 attached_pic，
     +faststart，保留 chapters 与容器级元数据。
  4. 校验：临时文件先探测（封面存在、主视频编码/分辨率/时长/音轨/字幕数与源
     一致），通过后才原子替换；-DecodeVerify 再加一次全解码。
  5. 替换：同一目录内 File.Replace，原文件进备份；时间戳恢复、可选全解码、清单
     更新全部成功后，才删备份。任一步失败都把备份换回原处。

并发与事务：每个目标先取引擎同款互斥（Global\FFmpegBatch_<sha256(产物)>，
无权限时退 Local\），拿不到判 SKIPPED_LOCKED；临时文件与备份名都带本次运行的
唯一后缀，两次运行/上次崩溃残留不会互相覆盖。旧版固定名 .thumb.tmp.bak 如果还
在，只改名让位（.bak-<时间戳>），不会删。

风险边界（务必先读）：

  - 它改的是产物文件本身。默认会先取帧再替换，失败不动原文件；但它是原地
    改写，不是新写一个文件，所以对"已经备份过、不允许任何字节变化"的归档请
    先 -WhatIf 看清范围。
  - 加封面会改变文件大小（约 +30~50 KB）与 moov 布局，SHA-256 随之改变。
    Compress-Video.ps1 的续跑判定看的是源指纹与产物大小，不比对产物哈希，
    所以不会被判成 stale；但如果你自己用哈希校验归档，请把这一步排在
    校验之后。
  - 封面是画面内容，会出现在资源管理器缩略图里。不想暴露就用 -Percent 选一个
    不敏感的位置，或者干脆不要跑本脚本。
  - 资源管理器有缩略图缓存。补完封面后如果还是旧图/无图，改个文件名或清
    thumbcache 再看；这不是脚本没生效。

.PARAMETER Path
要处理的一个或多个文件或目录。目录默认不递归。

.PARAMETER Recurse
目录递归。

.PARAMETER Include
文件名匹配的通配符，默认只碰本工具产出的 *.hevc.mp4。要处理全部 MP4 用 -Include *.mp4。

.PARAMETER Percent
取帧位置，占总时长的百分比，默认 10。

.PARAMETER MaxEdge
封面长边上限（像素），默认 640。竖屏源按高度限制，不会把竖屏拉成横屏。旧名 -MaxWidth 仍可用（别名）。

.PARAMETER Quality
JPEG 质量 2-31，越小越好，默认 4（640 宽真实画面约 35~45 KB）。

.PARAMETER Overwrite
已有封面时替换掉。不给则跳过。

.PARAMETER DecodeVerify
替换后再做一次全解码校验（-map 0:v:0 -map 0:a? -f null）。默认不做：这一步
是纯封装，没有解码过任何帧。

.PARAMETER KeepTemp
失败或校验不通过时保留临时文件与封面图，便于排查。

.PARAMETER KeepBackup
替换前的原文件改名为 <base>.thumb.tmp.<本次运行后缀>.bak 留在原地，确认无误后自己删。产物是唯一副本时建议加。

.PARAMETER ReportPath
逐条结果另存 CSV（UTF-8 带 BOM，Excel 直接打开）。

.PARAMETER SidecarDirectory
产物与 sidecar（`<产物>.ffmpeg-batch.json`）不在一起时，指定 sidecar 所在目录（按文件名平铺查找）。
必须给：Compress-Video.ps1 的续跑判定把 outputBytes 当复用键，回填后产物变大 30~50 KB，
清单不改就会被判 stale、整批重压。找不到清单时脚本只报告 NO_SIDECAR，不动任何文件。

.PARAMETER TimeoutSeconds
单次 FFmpeg/FFprobe 调用的上限，默认 600；0 不限时。

.PARAMETER FFmpegPath
ffmpeg.exe 路径。默认从 PATH 取。

.PARAMETER FFprobePath
ffprobe.exe 路径。默认从 PATH 取。

.EXAMPLE
pwsh -NoProfile -File .\Add-VideoThumbnail.ps1 -Path "D:\Encoded\Movies" -WhatIf

.EXAMPLE
pwsh -NoProfile -File .\Add-VideoThumbnail.ps1 -Path "D:\Encoded\Movies" -Recurse -ReportPath .\thumb-backfill.csv

.EXAMPLE
# 想换成 25% 处、480 宽、更小的封面
pwsh -NoProfile -File .\Add-VideoThumbnail.ps1 -Path "D:\Encoded\Movies" -Percent 25 -MaxEdge 480
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = "Medium")]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string[]]$Path,

    [switch]$Recurse,

    [string[]]$Include = @("*.hevc.mp4"),

    [ValidateRange(0, 95)]
    [int]$Percent = 10,

    [ValidateRange(160, 1920)]
    [Alias("MaxWidth")]
    [int]$MaxEdge = 640,

    [ValidateRange(2, 31)]
    [int]$Quality = 4,

    [switch]$Overwrite,

    [switch]$DecodeVerify,

    [switch]$KeepTemp,

    # 保留替换前的原文件（<base>.thumb.tmp.<本次运行后缀>.bak）。产物是唯一副本时用：脚本校验通过才替换，
    # 但校验通过不等于你想立刻失去原件。
    [switch]$KeepBackup,

    [string]$SidecarDirectory = "",

    [string]$ReportPath = "",

    [ValidateRange(0, 86400)]
    [int]$TimeoutSeconds = 600,

    [string]$FFmpegPath = "",
    [string]$FFprobePath = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
# Native FFmpeg/FFprobe diagnostics are UTF-8; decode them as UTF-8 so Chinese paths are not garbled.
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false } catch {}

function Resolve-ToolPath([string]$Explicit, [string]$Name) {
    if (-not [string]::IsNullOrWhiteSpace($Explicit)) {
        if (-not (Test-Path -LiteralPath $Explicit -PathType Leaf)) { throw "找不到 $Name：$Explicit" }
        return (Resolve-Path -LiteralPath $Explicit).ProviderPath
    }
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($null -eq $cmd) { throw "PATH 里没有 $Name。把 FFmpeg 的 bin 目录加进 PATH，或用 -FFmpegPath / -FFprobePath 指定。" }
    return $cmd.Source
}

$script:FFmpeg = Resolve-ToolPath $FFmpegPath "ffmpeg"
$script:FFprobe = Resolve-ToolPath $FFprobePath "ffprobe"

function ConvertTo-NativeArg([string]$Value) {
    # Windows 命令行引用规则：只在含空白或引号时加引号，引号前的反斜杠成对加倍，
    # 结尾反斜杠也要加倍。5.1 没有 ProcessStartInfo.ArgumentList，只能自己拼字符串。
    if ($Value -eq "") { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $pendingBackslashes = 0
    foreach ($ch in $Value.ToCharArray()) {
        if ($ch -eq [char]'\') { $pendingBackslashes++; continue }
        if ($ch -eq [char]'"') {
            [void]$sb.Append([string]::new([char]'\', ($pendingBackslashes * 2) + 1))
            [void]$sb.Append('"')
            $pendingBackslashes = 0
            continue
        }
        if ($pendingBackslashes -gt 0) {
            [void]$sb.Append([string]::new([char]'\', $pendingBackslashes))
            $pendingBackslashes = 0
        }
        [void]$sb.Append($ch)
    }
    if ($pendingBackslashes -gt 0) {
        [void]$sb.Append([string]::new([char]'\', $pendingBackslashes * 2))
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Invoke-Native([string]$Exe, [string[]]$Arguments, [int]$Timeout) {
    # 不靠 `2>` 重定向：5.1 在 $ErrorActionPreference='Stop' 下会把原生 stderr 当终止错误。
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding $false
    $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding $false
    $psi.Arguments = (($Arguments | ForEach-Object { ConvertTo-NativeArg $_ }) -join ' ')

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $psi
    [void]$process.Start()
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    $timedOut = $false
    if ($Timeout -gt 0) {
        if (-not $process.WaitForExit($Timeout * 1000)) {
            $timedOut = $true
            try { $process.Kill() } catch {}
            [void]$process.WaitForExit(10000)
        }
    }
    $process.WaitForExit()
    $result = [pscustomobject]@{
        ExitCode = $(if ($timedOut) { -1 } else { $process.ExitCode })
        StdOut   = $stdoutTask.Result
        StdErr   = $stderrTask.Result
        TimedOut = $timedOut
    }
    $process.Dispose()
    return $result
}

function Get-Field($Object, [string]$Name, $Default = $null) {
    # StrictMode 下访问不存在的属性会抛错，所有探测字段都从这里取。
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $Default }
    if ($null -eq $property.Value) { return $Default }
    return $property.Value
}

function Get-Probe([string]$File) {
    $args = @("-v", "error", "-print_format", "json", "-show_streams", "-show_format", "-i", $File)
    $run = Invoke-Native $script:FFprobe $args $TimeoutSeconds
    if ($run.TimedOut) { throw "ffprobe 超时（${TimeoutSeconds}s）：$File" }
    if ($run.ExitCode -ne 0) { throw ("ffprobe 失败（exit={0}）：{1}" -f $run.ExitCode, (Get-TailLine $run.StdErr)) }
    return ($run.StdOut | ConvertFrom-Json)
}

function Get-TailLine([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return "(无输出)" }
    $lines = @($Text -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($lines.Count -eq 0) { return "(无输出)" }
    return $lines[$lines.Count - 1].Trim()
}

function Get-DisplayGeometry($VideoStream) {
    # 与 Compress-Video.ps1 同一口径：90/270 度旋转交换编码轴并取 SAR 倒数，
    # 变形像素(1440x1080 SAR 4:3)按显示宽高比折算。
    $codedWidth = [int](Get-Field $VideoStream "width" 0)
    $codedHeight = [int](Get-Field $VideoStream "height" 0)
    $rotation = 0.0
    foreach ($sideData in @(Get-Field $VideoStream "side_data_list" @())) {
        $sideRotation = Get-Field $sideData "rotation"
        if ($null -ne $sideRotation) {
            $parsed = 0.0
            [void][double]::TryParse([string]$sideRotation, [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)
            $rotation = $parsed
        }
    }
    $rotateTag = Get-Field (Get-Field $VideoStream "tags") "rotate"
    if ($rotation -eq 0 -and $null -ne $rotateTag) {
        $parsed = 0.0
        [void][double]::TryParse([string]$rotateTag, [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)
        $rotation = $parsed
    }
    $rotationNorm = ([math]::Abs($rotation) % 360)
    $swapsAxes = (([math]::Abs($rotationNorm - 90) -lt 1) -or ([math]::Abs($rotationNorm - 270) -lt 1))
    $displayWidth = $(if ($swapsAxes) { $codedHeight } else { $codedWidth })
    $displayHeight = $(if ($swapsAxes) { $codedWidth } else { $codedHeight })

    $sar = 1.0
    $sampleAspectRatio = [string](Get-Field $VideoStream "sample_aspect_ratio" "1:1")
    if ($sampleAspectRatio -match '^(\d+):(\d+)$') {
        $sarNum = [double]$Matches[1]; $sarDen = [double]$Matches[2]
        if ($sarDen -gt 0) { $sar = $sarNum / $sarDen }
    }
    $displaySar = $(if ($swapsAxes) { $(if ($sar -gt 0) { 1.0 / $sar } else { 1.0 }) } else { $sar })
    $aspect = $(if ($displayHeight -gt 0) { ($displayWidth * $displaySar) / $displayHeight } else { 1.0 })
    if ($displayHeight -gt 0 -and $aspect -gt 0) {
        $displayWidth = [int][math]::Round($displayHeight * $aspect, [MidpointRounding]::AwayFromZero)
    }
    return [pscustomobject]@{
        Width = $codedWidth; Height = $codedHeight; Rotation = $rotation
        DisplayWidth = $displayWidth; DisplayHeight = $displayHeight; Aspect = $aspect
    }
}

function Get-EvenInt([double]$Value) {
    $rounded = [int][math]::Round($Value, [MidpointRounding]::AwayFromZero)
    if ($rounded -lt 2) { $rounded = 2 }
    if ($rounded % 2 -ne 0) { $rounded = $rounded + 1 }
    return $rounded
}

function Get-TargetSize($Geometry, [int]$Limit) {
    # 不放大：源比上限小时保持源显示尺寸。竖屏按高度限制，横屏按宽度限制。
    $aspect = [double]$Geometry.Aspect
    if ($aspect -le 0) { $aspect = 16.0 / 9.0 }
    if ($aspect -ge 1.0) {
        $width = [math]::Min([double]$Limit, [double]$Geometry.DisplayWidth)
        $height = Get-EvenInt ($width / $aspect)
        return [pscustomobject]@{ Width = (Get-EvenInt $width); Height = $height }
    }
    $height = [math]::Min([double]$Limit, [double]$Geometry.DisplayHeight)
    $width = Get-EvenInt ($height * $aspect)
    return [pscustomobject]@{ Width = $width; Height = (Get-EvenInt $height) }
}

function Test-HdrSource($VideoStream) {
    $transfer = [string](Get-Field $VideoStream "color_transfer" "")
    return (($transfer -eq "smpte2084") -or ($transfer -eq "arib-std-b67"))
}

function New-CoverImage {
    param(
        [string]$Source,
        [string]$OutFile,
        [int]$VideoOrdinal,
        [double]$Duration,
        $VideoStream
    )
    $geometry = Get-DisplayGeometry $VideoStream
    $target = Get-TargetSize $geometry $MaxEdge
    $seek = 0.0
    if ($Duration -gt 0) { $seek = $Duration * ($Percent / 100.0) }
    $seekText = $seek.ToString("0.###", [Globalization.CultureInfo]::InvariantCulture)

    $filters = @()
    if (Test-HdrSource $VideoStream) {
        # 不变换就直接出图会得到一张灰片：PQ/HLG 需要线性化 -> Hable -> bt709。
        $filters += "zscale=t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,format=yuv420p"
    }
    $filters += ("scale={0}:{1}:flags=lanczos" -f $target.Width, $target.Height)
    $filters += "setsar=1"
    $filterText = ($filters -join ",")

    $args = @(
        "-hide_banner", "-nostdin", "-y", "-v", "error",
        "-ss", $seekText,
        "-i", $Source,
        "-map", ("0:v:{0}" -f $VideoOrdinal),
        "-frames:v", "1",
        "-vf", $filterText,
        "-c:v", "mjpeg",
        "-q:v", [string]$Quality,
        "-f", "image2",
        $OutFile
    )
    $run = Invoke-Native $script:FFmpeg $args $TimeoutSeconds
    if ($run.TimedOut) { throw "取帧超时（${TimeoutSeconds}s）" }
    if ($run.ExitCode -ne 0) { throw ("取帧失败（exit={0}）：{1}" -f $run.ExitCode, (Get-TailLine $run.StdErr)) }
    if (-not (Test-Path -LiteralPath $OutFile -PathType Leaf)) { throw "取帧没有产出文件：$OutFile" }
    $bytes = (Get-Item -LiteralPath $OutFile).Length
    if ($bytes -lt 512) { throw "取帧结果异常（$bytes 字节）" }
    return [pscustomobject]@{ Width = $target.Width; Height = $target.Height; Bytes = $bytes; SeekSeconds = $seek }
}

function Add-CoverStream {
    param(
        [string]$Source,
        [string]$CoverFile,
        [string]$OutFile,
        [int[]]$CoverOrdinals,
        [int]$CoverOutputOrdinal
    )
    $args = New-Object System.Collections.Generic.List[string]
    foreach ($a in @("-hide_banner", "-nostdin", "-y", "-v", "error", "-i", $Source, "-i", $CoverFile, "-map", "0")) { [void]$args.Add($a) }
    foreach ($ordinal in $CoverOrdinals) {
        # 旧封面先脱掉，否则 -Overwrite 会在文件里叠第二张图。
        [void]$args.Add("-map"); [void]$args.Add(("-0:v:{0}" -f $ordinal))
    }
    foreach ($a in @(
        "-map", "1:0",
        "-c", "copy",
        "-disposition:v:$CoverOutputOrdinal", "attached_pic",
        "-map_metadata", "0",
        "-map_chapters", "0",
        "-movflags", "+faststart",
        "-f", "mp4",
        $OutFile
    )) { [void]$args.Add($a) }

    $run = Invoke-Native $script:FFmpeg $args.ToArray() $TimeoutSeconds
    if ($run.TimedOut) { throw "封装超时（${TimeoutSeconds}s）" }
    if ($run.ExitCode -ne 0) { throw ("封装失败（exit={0}）：{1}" -f $run.ExitCode, (Get-TailLine $run.StdErr)) }
    if (-not (Test-Path -LiteralPath $OutFile -PathType Leaf)) { throw "封装没有产出文件：$OutFile" }
}

function Test-RemuxResult {
    param($SourceProbe, [string]$OutFile, $PrimaryCount, $AudioCount, $SubtitleCount, [double]$SourceDuration)
    $outProbe = Get-Probe $OutFile
    $outStreams = @(Get-Field $outProbe "streams" @())
    $outVideos = @($outStreams | Where-Object { [string](Get-Field $_ "codec_type" "") -eq "video" })
    $outCovers = @($outVideos | Where-Object { [int](Get-Field (Get-Field $_ "disposition") "attached_pic" 0) -eq 1 })
    $outPrimary = @($outVideos | Where-Object { [int](Get-Field (Get-Field $_ "disposition") "attached_pic" 0) -ne 1 })
    $outAudios = @($outStreams | Where-Object { [string](Get-Field $_ "codec_type" "") -eq "audio" })
    $outSubs = @($outStreams | Where-Object { [string](Get-Field $_ "codec_type" "") -eq "subtitle" })

    if ($outCovers.Count -ne 1) { throw "校验失败：产物里 attached_pic 流数 = $($outCovers.Count)，期望 1" }
    if ([string](Get-Field $outCovers[0] "codec_name" "") -ne "mjpeg") { throw "校验失败：封面不是 mjpeg，而是 $([string](Get-Field $outCovers[0] 'codec_name' ''))" }
    if ($outPrimary.Count -ne $PrimaryCount) { throw "校验失败：非封面视频流数 = $($outPrimary.Count)，期望 $PrimaryCount" }
    if ($PrimaryCount -ge 1) {
        $srcPrimary = @(@(Get-Field $SourceProbe "streams" @()) | Where-Object { [string](Get-Field $_ "codec_type" "") -eq "video" -and [int](Get-Field (Get-Field $_ "disposition") "attached_pic" 0) -ne 1 })[0]
        if ([string](Get-Field $srcPrimary "codec_name" "") -ne [string](Get-Field $outPrimary[0] "codec_name" "")) { throw "校验失败：主视频编码从 $([string](Get-Field $srcPrimary 'codec_name' '')) 变成了 $([string](Get-Field $outPrimary[0] 'codec_name' ''))" }
        if ([int](Get-Field $srcPrimary "width" 0) -ne [int](Get-Field $outPrimary[0] "width" 0) -or [int](Get-Field $srcPrimary "height" 0) -ne [int](Get-Field $outPrimary[0] "height" 0)) { throw "校验失败：主视频分辨率变了" }
    }
    if ($outAudios.Count -ne $AudioCount) { throw "校验失败：音轨数从 $AudioCount 变成 $($outAudios.Count)" }
    if ($outSubs.Count -ne $SubtitleCount) { throw "校验失败：字幕流数从 $SubtitleCount 变成 $($outSubs.Count)" }

    $outDuration = 0.0
    $durationText = [string](Get-Field (Get-Field $outProbe "format") "duration" "0")
    [void][double]::TryParse($durationText, [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$outDuration)
    if ($SourceDuration -gt 0 -and $outDuration -gt 0 -and [math]::Abs($outDuration - $SourceDuration) -gt 0.5) {
        throw ("校验失败：时长从 {0:N3}s 变成 {1:N3}s" -f $SourceDuration, $outDuration)
    }
    return [pscustomobject]@{
        CoverWidth = [int](Get-Field $outCovers[0] "width" 0)
        CoverHeight = [int](Get-Field $outCovers[0] "height" 0)
    }
}

function Test-FullDecode([string]$File) {
    $args = @("-nostdin", "-v", "error", "-xerror", "-i", $File, "-map", "0:v:0", "-map", "0:a?", "-f", "null", "NUL")
    $run = Invoke-Native $script:FFmpeg $args $TimeoutSeconds
    if ($run.TimedOut) { throw "全解码校验超时（${TimeoutSeconds}s）" }
    if ($run.ExitCode -ne 0) { throw ("全解码校验失败（exit={0}）：{1}" -f $run.ExitCode, (Get-TailLine $run.StdErr)) }
}

function Get-StringSha256([string]$Text) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)))).Replace("-", "") }
    finally { $sha.Dispose() }
}

function Get-TargetMutex([string]$Target) {
    # 必须与 Compress-Video.ps1 用同一个名字：两个进程同时改同一个产物时，靠它互斥而不是
    # 靠"希望不会撞上"。Global\ 跨会话；无权限（非管理员且无 SeCreateGlobalPrivilege）时退 Local\。
    $hash = Get-StringSha256 $Target.ToLowerInvariant()
    try { return [System.Threading.Mutex]::new($false, ("Global\FFmpegBatch_" + $hash)) }
    catch { return [System.Threading.Mutex]::new($false, ("Local\FFmpegBatch_" + $hash)) }
}

function Get-ThumbnailParamSignatureLocal([string]$Mode, [int]$Percent, [int]$MaxEdge, [int]$Quality) {
    # 与 Compress-Video.ps1 的 Get-ThumbnailParamSignature 逐字一致（含顺序）。两处一旦漂移，
    # 回填后的清单会被引擎判成"封面参数变了"；Test-Thumbnail 的 AST 用例会比对这两个串。
    if ($Mode -eq "none") { return "none" }
    $parts = @($Mode)
    if ($Mode -in @("auto", "frame")) { $parts += "percent=$Percent" }
    $parts += "maxEdge=$MaxEdge"
    $parts += "q=$Quality"
    return ($parts -join "|")
}

function Publish-LocalFile([string]$Source, [string]$Target, [string]$BackupForReplace) {
    # 换掉目标文件的统一出口。`File.Replace` 只在 NTFS/ReFS 上可用：exFAT/FAT32 移动硬盘与
    # 部分 SMB 共享会直接抛 ERROR_NOT_SUPPORTED，而"给移动硬盘上的片子补封面"正是本脚本的
    # 常见用法——以前那条路径必然失败（发布点抛错 → REPACK_FAILED）。
    # 退路：把原件改名让位（就用调用方给的备份名，回滚/保留备份都靠它）→ 新文件就位 → 删让位件；
    # 新文件搬不进去就把原件搬回来。语义与 lib\Fbe.Common.ps1 的 Publish-FileAtomically、
    # Compress-AudioForUpload.ps1 的 Publish-UploadFile 同源；本脚本声明 5.1 兼容，
    # 不能点源 7.0 的 lib，所以这里留一份最小实现（三处要一起改）。
    if (-not (Test-Path -LiteralPath $Target -PathType Leaf)) {
        [IO.File]::Move($Source, $Target)
        return
    }
    try {
        [IO.File]::Replace($Source, $Target, $(if ([string]::IsNullOrEmpty($BackupForReplace)) { [NullString]::Value } else { $BackupForReplace }))
        return
    } catch [System.PlatformNotSupportedException] {
    } catch [System.IO.IOException] {
        # exFAT/SMB 上的 "request is not supported" 也是 IOException；不能只看异常类型，
        # 真正能判定的只有"Replace 没成功、文件还在原地"这个事实。
    }
    $parked = if ([string]::IsNullOrEmpty($BackupForReplace)) {
        $Target + ".publish-bak-" + [guid]::NewGuid().ToString("N").Substring(0, 8)
    } else {
        $BackupForReplace
    }
    [IO.File]::Move($Target, $parked)
    try {
        [IO.File]::Move($Source, $Target)
    } catch {
        try { [IO.File]::Move($parked, $Target) } catch {}
        throw
    }
    if ($parked -ne $BackupForReplace) { Remove-Item -LiteralPath $parked -Force -ErrorAction SilentlyContinue }
}

function Restore-FromBackup([string]$Target, [string]$Backup) {
    # 发布后失败（清单没写成、时间戳没恢复）的唯一善后方式：把原件换回来。换不回来时保留备份
    # 并在结果里说明，绝不能悄悄删掉它——那是用户唯一的一份。
    if (-not (Test-Path -LiteralPath $Backup -PathType Leaf)) { return $false }
    try { [IO.File]::Replace($Backup, $Target, [NullString]::Value); return $true }
    catch {
        try { [IO.File]::Copy($Backup, $Target, $true); return $true } catch { return $false }
    }
}

function Update-SidecarOutputBytes {
    param([System.IO.FileInfo]$File, [long]$PreviousBytes, [long]$NewBytes, $CoverInfo, [int]$OutputVideoStreamCount = 0, [string]$ThumbnailParamHash = "")
    # 续跑判定把 outputBytes 当复用键（Compress-Video.ps1 Test-ExistingOutput），回填后产物
    # 大了 30~50 KB；不改清单，下次续跑会判 stale 把整批重压一遍——那等于这次白干。
    $sidecarPath = $File.FullName + ".ffmpeg-batch.json"
    if (-not (Test-Path -LiteralPath $sidecarPath -PathType Leaf) -and -not [string]::IsNullOrWhiteSpace($SidecarDirectory)) {
        $candidate = Join-Path $SidecarDirectory ($File.Name + ".ffmpeg-batch.json")
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $sidecarPath = $candidate }
    }
    if (-not (Test-Path -LiteralPath $sidecarPath -PathType Leaf)) { return "NO_SIDECAR" }

    $manifest = Get-Content -LiteralPath $sidecarPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $recorded = [long](Get-Field $manifest "outputBytes" -1)
    if ($recorded -gt 0 -and $recorded -ne $PreviousBytes) {
        # 清单记的字节数与回填前的产物不符，说明清单本来就已经过期；此时改它等于替旧产物背书。
        return "SIDECAR_SIZE_MISMATCH"
    }

    $backup = ("{0}.bak-{1}" -f $sidecarPath, (Get-Date -Format "yyyyMMdd-HHmmss"))
    Copy-Item -LiteralPath $sidecarPath -Destination $backup -Force
    $manifest | Add-Member -NotePropertyName outputBytes -NotePropertyValue $NewBytes -Force
    $manifest | Add-Member -NotePropertyName thumbnailBackfilledUtc -NotePropertyValue ((Get-Date).ToUniversalTime().ToString("o")) -Force
    # V3.24.0 契约字段：不写这几个键，引擎会把产物当成"旧清单 / 无封面"，续跑时要么 WARN、
    # 要么（若 outputBytes 对不上）判 SKIPPED_INVALID_EXISTING 并整批重压。
    $manifest | Add-Member -NotePropertyName thumbnailMode -NotePropertyValue "frame" -Force
    $manifest | Add-Member -NotePropertyName thumbnailSource -NotePropertyValue "frame" -Force
    $manifest | Add-Member -NotePropertyName thumbnailStatus -NotePropertyValue "created" -Force
    $manifest | Add-Member -NotePropertyName thumbnailWidth -NotePropertyValue $CoverInfo.Width -Force
    $manifest | Add-Member -NotePropertyName thumbnailHeight -NotePropertyValue $CoverInfo.Height -Force
    $manifest | Add-Member -NotePropertyName thumbnailBytes -NotePropertyValue $CoverInfo.Bytes -Force
    if (-not [string]::IsNullOrWhiteSpace($ThumbnailParamHash)) {
        $manifest | Add-Member -NotePropertyName thumbnailParamHash -NotePropertyValue $ThumbnailParamHash -Force
    }
    if ($OutputVideoStreamCount -gt 0) {
        $manifest | Add-Member -NotePropertyName outputVideoStreamCount -NotePropertyValue $OutputVideoStreamCount -Force
    }
    $temp = $sidecarPath + ".tmp"
    $manifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $temp -Encoding UTF8
    # 走统一出口：exFAT/SMB 上没有 File.Replace，直连会让"封面已加、清单没改"变成永远的回滚。
    Publish-LocalFile -Source $temp -Target $sidecarPath -BackupForReplace $null
    return "UPDATED"
}

function Invoke-BackfillOne([System.IO.FileInfo]$File) {
    $result = [pscustomobject]@{
        Path = $File.FullName; Status = ""; Reason = ""; CoverSource = ""
        CoverWidth = 0; CoverHeight = 0; CoverBytes = 0; OutputBytes = $File.Length
        SeekSeconds = 0.0; ElapsedMs = 0; Sidecar = ""; BackupPath = ""; Message = ""
    }
    $stopwatch = [Diagnostics.Stopwatch]::StartNew()
    # 唯一后缀：同一目录并发跑两次、或上次崩溃留下同名临时文件时，不会互相覆盖/误删。
    $runTag = [guid]::NewGuid().ToString("N").Substring(0, 8)
    $tempMp4 = Join-Path $File.DirectoryName ("{0}.thumb.tmp.{1}.mp4" -f $File.BaseName, $runTag)
    $tempJpg = Join-Path $File.DirectoryName ("{0}.thumb.tmp.{1}.jpg" -f $File.BaseName, $runTag)
    $backup = Join-Path $File.DirectoryName ("{0}.thumb.tmp.{1}.bak" -f $File.BaseName, $runTag)
    $originalCreated = $File.CreationTimeUtc
    $originalWrite = $File.LastWriteTimeUtc
    $originalBytes = $File.Length
    $published = $false
    $outputMutex = $null; $ownsOutputMutex = $false

    try {
        # 与引擎同一把锁：批处理正在写这个目标时直接 SKIPPED_LOCKED，不排队、不碰文件。
        $outputMutex = Get-TargetMutex $File.FullName
        try { $ownsOutputMutex = $outputMutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $ownsOutputMutex = $true }
        if (-not $ownsOutputMutex) {
            $result.Status = "SKIPPED_LOCKED"; $result.Reason = "OUTPUT_IS_BEING_PROCESSED_BY_ANOTHER_INSTANCE"
            return $result
        }
        $probe = Get-Probe $File.FullName
        $streams = @(Get-Field $probe "streams" @())
        $videoStreams = @($streams | Where-Object { [string](Get-Field $_ "codec_type" "") -eq "video" })
        $primaryStreams = @($videoStreams | Where-Object { [int](Get-Field (Get-Field $_ "disposition") "attached_pic" 0) -ne 1 })
        $coverOrdinals = New-Object System.Collections.Generic.List[int]
        for ($i = 0; $i -lt $videoStreams.Count; $i++) {
            if ([int](Get-Field (Get-Field $videoStreams[$i] "disposition") "attached_pic" 0) -eq 1) { [void]$coverOrdinals.Add($i) }
        }
        if ($primaryStreams.Count -eq 0) {
            $result.Status = "SKIPPED_NOT_VIDEO"; $result.Reason = "NO_PRIMARY_VIDEO_STREAM"
            return $result
        }
        if ($coverOrdinals.Count -gt 0 -and -not $Overwrite) {
            $result.Status = "SKIPPED_HAS_COVER"; $result.Reason = "ALREADY_HAS_ATTACHED_PIC"
            return $result
        }

        $audioCount = @($streams | Where-Object { [string](Get-Field $_ "codec_type" "") -eq "audio" }).Count
        $subtitleCount = @($streams | Where-Object { [string](Get-Field $_ "codec_type" "") -eq "subtitle" }).Count
        $duration = 0.0
        [void][double]::TryParse([string](Get-Field (Get-Field $probe "format") "duration" "0"), [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$duration)

        $primaryOrdinal = 0
        for ($i = 0; $i -lt $videoStreams.Count; $i++) {
            if ([int](Get-Field (Get-Field $videoStreams[$i] "disposition") "attached_pic" 0) -ne 1) { $primaryOrdinal = $i; break }
        }

        # 先看 -WhatIf：直接给出 WOULD_ADD，不打印宿主的 "What if:" 噪声。
        if ($WhatIfPreference) {
            $result.Status = "WOULD_ADD"; $result.Reason = "WHATIF"
            return $result
        }
        if (-not $PSCmdlet.ShouldProcess($File.FullName, "写入内嵌封面")) {
            $result.Status = "SKIPPED_DECLINED"; $result.Reason = "CONFIRM_DECLINED"
            return $result
        }

        $cover = New-CoverImage -Source $File.FullName -OutFile $tempJpg -VideoOrdinal $primaryOrdinal -Duration $duration -VideoStream $videoStreams[$primaryOrdinal]
        $result.CoverBytes = $cover.Bytes
        $result.SeekSeconds = [math]::Round($cover.SeekSeconds, 3)

        $coverOutputOrdinal = $primaryStreams.Count
        Add-CoverStream -Source $File.FullName -CoverFile $tempJpg -OutFile $tempMp4 -CoverOrdinals $coverOrdinals.ToArray() -CoverOutputOrdinal $coverOutputOrdinal

        $verified = Test-RemuxResult -SourceProbe $probe -OutFile $tempMp4 -PrimaryCount $primaryStreams.Count -AudioCount $audioCount -SubtitleCount $subtitleCount -SourceDuration $duration
        $result.CoverWidth = $verified.CoverWidth
        $result.CoverHeight = $verified.CoverHeight

        if ($DecodeVerify) { Test-FullDecode $tempMp4 }

        # 旧版脚本用固定名 .thumb.tmp.bak：残留文件不静默删除，改名让位并记录。
        $legacyBackup = Join-Path $File.DirectoryName ($File.BaseName + ".thumb.tmp.bak")
        if (Test-Path -LiteralPath $legacyBackup -PathType Leaf) {
            $parked = "{0}-{1}" -f $legacyBackup, (Get-Date -Format "yyyyMMdd-HHmmss")
            Move-Item -LiteralPath $legacyBackup -Destination $parked -Force
            $result.Message = "旧备份已改名为 " + (Split-Path -Leaf $parked)
        }
        if (Test-Path -LiteralPath $backup -PathType Leaf) { throw "临时备份已存在，拒绝覆盖：$backup" }
        $thumbnailParamHash = Get-StringSha256 (Get-ThumbnailParamSignatureLocal "frame" $Percent $MaxEdge $Quality)
        # 走统一出口：NTFS 上等价于 File.Replace（原件落到 $backup，回滚与 -KeepBackup 都靠它），
        # exFAT/SMB 上退到改名让位，封面不再"永远加不上"。
        Publish-LocalFile -Source $tempMp4 -Target $File.FullName -BackupForReplace $backup
        # published 紧跟 Replace：从这里开始任何失败都意味着"文件已经是新的"，终态必须区分，
        # 否则下次续跑会把一个半成品当成"没动过"。
        $published = $true
        [IO.File]::SetCreationTimeUtc($File.FullName, $originalCreated)
        [IO.File]::SetLastWriteTimeUtc($File.FullName, $originalWrite)
        if ($DecodeVerify) { Test-FullDecode $File.FullName }

        $result.CoverSource = "frame"
        $result.OutputBytes = (Get-Item -LiteralPath $File.FullName).Length
        # 清单成功之前不能删备份：它是回滚的唯一依据。
        $result.Sidecar = Update-SidecarOutputBytes -File $File -PreviousBytes $originalBytes -NewBytes $result.OutputBytes -CoverInfo $cover -OutputVideoStreamCount ($primaryStreams.Count + 1) -ThumbnailParamHash $thumbnailParamHash
        if ($result.Sidecar -in @("NO_SIDECAR", "SIDECAR_SIZE_MISMATCH")) {
            # 没有可信清单可改：产物已带封面，但清单对不上，下一批不会认这条产物。
            # 保留备份并明确告知"拒收"后果，别让用户以为只是少写了一个字段。
            $result.BackupPath = $backup
            $consequence = if ($result.Sidecar -eq "NO_SIDECAR") { "下一批会判 SKIPPED_UNTRACKED_EXISTING 并拒收" } else { "下一批会判 SKIPPED_INVALID_EXISTING 并拒收" }
            Write-Warning ("{0}：清单状态 {1}，{2}；备份保留在 {3}" -f $File.Name, $result.Sidecar, $consequence, $backup)
        } elseif ($KeepBackup) {
            # 唯一副本的归档：替换前的原文件留在原地，确认无误后自己删。
            $result.BackupPath = $backup
        } else {
            Remove-Item -LiteralPath $backup -Force
        }
        $result.Status = "COVER_ADDED"; $result.Reason = "OK"
        if ($coverOrdinals.Count -gt 0) { $result.Reason = "REPLACED_EXISTING_COVER" }
        return $result
    } catch {
        if ($published) {
            # 发布后失败：先尝试把原件换回来。换回来就是一次干净的失败；换不回来才落
            # FAILED_AFTER_PUBLISH 并保留备份，让用户看得见"文件现在是新的、但没验完"。
            $restored = Restore-FromBackup -Target $File.FullName -Backup $backup
            if ($restored) {
                $result.Status = "FAILED"
                $result.Reason = if ($_.Exception.Message -like "SIDECAR*") { "SIDECAR_UPDATE_FAILED_ROLLED_BACK" } else { "POST_PUBLISH_CHECK_ROLLED_BACK" }
                try {
                    [IO.File]::SetCreationTimeUtc($File.FullName, $originalCreated)
                    [IO.File]::SetLastWriteTimeUtc($File.FullName, $originalWrite)
                } catch {}
            } else {
                $result.Status = "FAILED_AFTER_PUBLISH"; $result.Reason = "POST_PUBLISH_CHECK"
                $result.BackupPath = $backup
            }
        } else {
            $result.Status = "FAILED"; $result.Reason = "REPACK_FAILED"
        }
        $result.Message = $_.Exception.Message
        return $result
    } finally {
        $stopwatch.Stop()
        $result.ElapsedMs = [int]$stopwatch.ElapsedMilliseconds
        if (-not $KeepTemp) {
            $temps = @($tempMp4, $tempJpg)
            # 备份只在"已成功且不需要保留"时清；FAILED_AFTER_PUBLISH / NO_SIDECAR 时它是唯一退路。
            if (-not $KeepBackup -and $result.BackupPath -eq "" -and $result.Status -eq "COVER_ADDED") { $temps += $backup }
            foreach ($temp in $temps) {
                if (Test-Path -LiteralPath $temp -PathType Leaf) { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
            }
        }
        if ($ownsOutputMutex -and $null -ne $outputMutex) { try { $outputMutex.ReleaseMutex() } catch {} }
        if ($null -ne $outputMutex) { $outputMutex.Dispose() }
    }
}

# ---------- 收集文件 ----------
$patterns = @($Include | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
if ($patterns.Count -eq 0) { $patterns = @("*.mp4") }

$files = New-Object System.Collections.Generic.List[System.IO.FileInfo]
foreach ($item in $Path) {
    if (-not (Test-Path -LiteralPath $item)) { throw "路径不存在：$item" }
    $resolved = (Get-Item -LiteralPath $item)
    if ($resolved.PSIsContainer) {
        $candidates = Get-ChildItem -LiteralPath $resolved.FullName -File -Recurse:$Recurse -ErrorAction Stop
        foreach ($candidate in $candidates) {
            foreach ($pattern in $patterns) {
                if ($candidate.Name -like $pattern) { $files.Add($candidate); break }
            }
        }
    } else {
        $files.Add($resolved)
    }
}
$files = @($files | Sort-Object FullName -Unique)
if ($files.Count -eq 0) {
    Write-Host ("没有匹配的文件（Include: {0}）。" -f ($patterns -join ", ")) -ForegroundColor Yellow
    exit 0
}

# ---------- 逐条处理 ----------
$rows = New-Object System.Collections.Generic.List[object]
$counts = @{ COVER_ADDED = 0; SKIPPED_HAS_COVER = 0; SKIPPED_NOT_VIDEO = 0; SKIPPED_DECLINED = 0; SKIPPED_LOCKED = 0; WOULD_ADD = 0; FAILED = 0; FAILED_AFTER_PUBLISH = 0 }
$index = 0

foreach ($file in $files) {
    $index++
    $row = Invoke-BackfillOne $file
    $rows.Add($row)
    if ($counts.ContainsKey($row.Status)) { $counts[$row.Status]++ } else { $counts["FAILED"]++ }

    $tag = "[{0,3}/{1}]" -f $index, $files.Count
    $sizeText = ""
    if ($row.CoverBytes -gt 0) {
        $sizeText = ("封面 {0}x{1} / {2} KB · {3:N0} ms" -f $row.CoverWidth, $row.CoverHeight, [int][math]::Round($row.CoverBytes / 1KB), $row.ElapsedMs)
    }
    $line = "{0} {1}  {2}  {3}" -f $tag, $row.Status, $file.Name, $sizeText
    switch ($row.Status) {
        "COVER_ADDED" {
            Write-Host $line -ForegroundColor Green
            if (-not [string]::IsNullOrWhiteSpace($row.BackupPath)) {
                Write-Host ("      原文件已保留：{0}" -f $row.BackupPath) -ForegroundColor DarkGray
            }
            if ($row.Sidecar -eq "SIDECAR_SIZE_MISMATCH") {
                Write-Host ("      清单记录的产物大小与回填前不一致，未改清单；下次续跑会把它判 stale，需要的话用 -Overwrite 重压或手工修清单：{0}" -f $file.Name) -ForegroundColor Yellow
            } elseif ($row.Sidecar -eq "UPDATE_FAILED") {
                Write-Host ("      清单写回失败（{0}）；产物本身有封面，但清单里的 outputBytes 已过期" -f $row.Message) -ForegroundColor Yellow
            }
        }
        "WOULD_ADD" { Write-Host ("{0} {1}  {2}  (干跑，未落盘)" -f $tag, $row.Status, $file.Name) -ForegroundColor Cyan }
        "SKIPPED_HAS_COVER" { Write-Host ("{0} {1}  {2}  (已有封面，-Overwrite 可替换)" -f $tag, $row.Status, $file.Name) -ForegroundColor DarkGray }
        "SKIPPED_NOT_VIDEO" { Write-Host ("{0} {1}  {2}" -f $tag, $row.Status, $file.Name) -ForegroundColor DarkGray }
        "SKIPPED_LOCKED" { Write-Host ("{0} {1}  {2}  (另一个实例正在处理同一产物)" -f $tag, $row.Status, $file.Name) -ForegroundColor DarkYellow }
        default { Write-Host ("{0} {1}  {2}`n      {3}" -f $tag, $row.Status, $file.Name, $row.Message) -ForegroundColor Red }
    }
}

# ---------- 汇总 ----------
$failedCount = $counts["FAILED"] + $counts["FAILED_AFTER_PUBLISH"]
Write-Host ""
Write-Host ("总计 {0} 个文件：补写 {1}，已有封面 {2}，干跑 {3}，跳过(非视频) {4}，失败 {5}" -f `
    $files.Count, $counts["COVER_ADDED"], $counts["SKIPPED_HAS_COVER"], $counts["WOULD_ADD"], $counts["SKIPPED_NOT_VIDEO"], $failedCount)

if (-not [string]::IsNullOrWhiteSpace($ReportPath)) {
    $csv = $rows | Select-Object Path, Status, Reason, CoverSource, CoverWidth, CoverHeight, CoverBytes, OutputBytes, SeekSeconds, ElapsedMs, Sidecar, BackupPath, Message
    # 与两个主脚本同一口径：UTF-8 带 BOM，Excel 双击直接认。
    # 注意这里不能用 Path.GetFullPath(str, basePath)：那是 .NET Core 才有的重载，5.1 会抛
    # "Cannot find an overload"。
    $csvText = ($csv | ConvertTo-Csv -NoTypeInformation) -join "`r`n"
    $reportFull = $ReportPath
    if (-not [IO.Path]::IsPathRooted($reportFull)) { $reportFull = Join-Path (Get-Location).ProviderPath $reportFull }
    $reportFull = [IO.Path]::GetFullPath($reportFull)
    [IO.File]::WriteAllText($reportFull, $csvText + "`r`n", (New-Object System.Text.UTF8Encoding $true))
    Write-Host ("逐条结果已写入：{0}" -f $reportFull)
}

if ($failedCount -gt 0) { exit 1 }
exit 0
