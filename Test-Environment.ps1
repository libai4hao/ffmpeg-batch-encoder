#Requires -Version 7.0

[CmdletBinding()]
param([string]$Sample = "")
$ErrorActionPreference = "Stop"

$ffmpegCmd = Get-Command ffmpeg -ErrorAction Stop
$ffprobeCmd = Get-Command ffprobe -ErrorAction Stop
$ffmpeg = $ffmpegCmd.Source
$ffprobe = $ffprobeCmd.Source

Write-Host "PowerShell: $($PSVersionTable.PSVersion)"
Write-Host "FFmpeg: $ffmpeg"
Write-Host "FFprobe: $ffprobe"
& $ffmpeg -version | Select-Object -First 1
& $ffprobe -version | Select-Object -First 1

$encoderText = & $ffmpeg -hide_banner -encoders 2>&1 | Out-String
if ($encoderText -match '(?m)\blibx265\b') { Write-Host "[OK] libx265 可用" -ForegroundColor Green }
else { throw "当前 FFmpeg 没有 libx265，无法运行默认压制工程。" }
if ($encoderText -match '(?m)\bhevc_amf\b') {
    # The encoder can be compiled in without a usable AMD device/runtime. Actually open it:
    # this catches missing drivers and invalid option sets before a night batch.
    # Use a normal frame size: AMF refuses tiny frames (64x64 fails Init() with error 5 even
    # on a working RX 6650 XT), which used to report a false "AMF unavailable" warning.
    $amfProbe = & $ffmpeg -hide_banner -loglevel error -f lavfi -i "color=c=black:s=320x240:r=5" -frames:v 3 -c:v hevc_amf -usage transcoding -quality quality -rc cqp -qp_i 22 -qp_p 24 -pix_fmt nv12 -profile:v main -f null NUL 2>&1
    $amfExit = $LASTEXITCODE
    if ($amfExit -eq 0) { Write-Host "[OK] hevc_amf 可用（可选）" -ForegroundColor Green }
    else {
        $amfError = (@($amfProbe) -join " | ").Trim()
        Write-Warning "hevc_amf 编码器存在，但当前设备无法初始化（通常是 AMD GPU/驱动/AMF runtime 缺失）；AMF 模式不可用，不影响 x265。FFmpeg 诊断：$amfError"
    }
} else { Write-Warning "未发现 hevc_amf；AMF 加速模式不可用，但不影响 x265 软件编码。" }

# Smoke-test FFmpeg's machine-readable progress protocol used by Compress-Video.ps1.
$progressProbe = & $ffmpeg -hide_banner -loglevel error -f lavfi -i "color=c=black:s=64x64:r=1" -frames:v 1 -c:v libx265 -preset ultrafast -x265-params "pools=2:frame-threads=1" -fps_mode passthrough -max_muxing_queue_size 2048 -stats_period 1 -progress pipe:1 -nostats -f null NUL 2>$null
if ($LASTEXITCODE -eq 0 -and ($progressProbe -contains "progress=end")) {
    Write-Host "[OK] FFmpeg -progress pipe:1 可用" -ForegroundColor Green
} else {
    throw "FFmpeg 烟测失败：需要 libx265、-progress pipe:1、-fps_mode（FFmpeg 5.1+）和 -stats_period；请升级 FFmpeg 构建。"
}

if ($Sample) {
    if (-not (Test-Path -LiteralPath $Sample -PathType Leaf)) { throw "样片不存在：$Sample" }
    $raw = & $ffprobe -v error -show_streams -show_format -of json $Sample | ConvertFrom-Json
    $v = @($raw.streams | Where-Object { $_.codec_type -eq "video" -and (-not $_.disposition -or $_.disposition.attached_pic -ne 1) } | Select-Object -First 1)
    if ($v.Count -eq 0) { throw "样片没有视频流" }
    Write-Host ("[OK] 样片：{0}x{1}, codec={2}, pix_fmt={3}, avg_fps={4}, duration={5}s" -f $v[0].width,$v[0].height,$v[0].codec_name,$v[0].pix_fmt,$v[0].avg_frame_rate,$raw.format.duration)
    $audioCount = @($raw.streams | Where-Object { $_.codec_type -eq "audio" }).Count
    $subtitleCount = @($raw.streams | Where-Object { $_.codec_type -eq "subtitle" }).Count
    Write-Host ("[INFO] 音轨数：{0}；字幕流数：{1}" -f $audioCount,$subtitleCount)
    $transfer = [string]$v[0].color_transfer
    $primaries = [string]$v[0].color_primaries
    $sideDataText = if ($v[0].side_data_list) { $v[0].side_data_list | ConvertTo-Json -Compress -Depth 5 } else { "" }
    $isHdr = ($transfer -in @("smpte2084","arib-std-b67")) -or ($sideDataText -match "(?i)mastering display metadata|content light level metadata|DOVI|Dolby Vision") -or ([string]$v[0].codec_tag_string -in @("dvhe","dvh1"))
    $knownSdr = @("bt709","bt470m","bt470bg","smpte170m","smpte240m","gamma22","gamma28","linear","iec61966-2-1","iec61966-2-4","bt1361e","bt2020-10","bt2020-12")
    $ambiguousBt2020 = ($primaries -eq "bt2020") -and (-not $isHdr) -and ($transfer -notin $knownSdr)
    if ($isHdr) {
        Write-Warning "该样片为 HDR/Dolby Vision；批量脚本会保护性跳过，需单独确认色彩流程。"
    } elseif ($ambiguousBt2020) {
        Write-Warning "该样片为 BT.2020 primaries 但 transfer 缺失/未知（SKIPPED_AMBIGUOUS_BT2020）；请先确认是 SDR 还是 HDR 再处理。"
    } elseif ([string]$v[0].pix_fmt -match '(10|12|14|16)(le|be)?$') {
        Write-Host "[INFO] 该样片为高位深 SDR 候选；当前主程序支持 10-bit 4:2:0 SDR 的 HEVC Main10。" -ForegroundColor Cyan
    }
}
Write-Host "环境检查完成。"
