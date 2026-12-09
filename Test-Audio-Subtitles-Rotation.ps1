#Requires -Version 7.0
# TEST-COUNT: 21

[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-tracks-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
    [switch]$KeepWorkDirectory,
    [switch]$CleanupWorkDirectory
)

Set-StrictMode -Version Latest
$checks = 0
$ErrorActionPreference = "Stop"
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$ffprobe = (Get-Command ffprobe -ErrorAction Stop).Source
$compress = Join-Path $PSScriptRoot "Compress-Video.ps1"
if (-not (Test-Path -LiteralPath $compress -PathType Leaf)) { throw "找不到主程序：$compress" }
if (Test-Path -LiteralPath $WorkDirectory) {
    $existingItems = @(Get-ChildItem -LiteralPath $WorkDirectory -Force -ErrorAction Stop)
    $checks++
    if ($existingItems.Count -gt 0) { throw "测试目录必须为空，避免覆盖或删除已有文件：$WorkDirectory" }
} else {
    New-Item -ItemType Directory -Force -Path $WorkDirectory | Out-Null
}
$WorkDirectory = (Resolve-Path -LiteralPath $WorkDirectory).Path
$sourceDir = Join-Path $WorkDirectory "source"
$outputDir = Join-Path $WorkDirectory "output"
New-Item -ItemType Directory -Force -Path $sourceDir,$outputDir | Out-Null
$ffmpegLog = Join-Path $WorkDirectory "fixture-generation.log"
$testSucceeded = $false
$workDirectoryWasExplicit = $PSBoundParameters.ContainsKey("WorkDirectory")

function Invoke-FixtureFFmpeg([string[]]$FfmpegArgs, [string]$Name) {
    & $ffmpeg @FfmpegArgs 2>> $ffmpegLog
    $checks++
    if ($LASTEXITCODE -ne 0) { throw "生成测试样片失败：$Name；详见 $ffmpegLog" }
}
function Get-Field($Object, [string]$Name, $Default = $null) {
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $Default
}
function Get-VideoProbe([string]$Path) {
    $json = & $ffprobe -v error -show_streams -show_format -of json $Path 2>> $ffmpegLog
    $checks++
    if ($LASTEXITCODE -ne 0 -or -not $json) { throw "FFprobe 读取失败：$Path" }
    return ($json | ConvertFrom-Json)
}

try {
    Write-Host "[1/5] 生成旋转 90° 与多音轨（AAC、AC3 5.1、FLAC、立体声/单声道 float PCM）+ SRT 字幕样片……"
    $baseRotation = Join-Path $WorkDirectory "base-rotation.mp4"
    Invoke-FixtureFFmpeg @("-hide_banner","-loglevel","error","-y","-f","lavfi","-i","testsrc2=size=320x240:rate=2","-t","2","-an","-c:v","libx264","-preset","ultrafast","-pix_fmt","yuv420p",$baseRotation) "rotation base"
    Invoke-FixtureFFmpeg @("-hide_banner","-loglevel","error","-y","-display_rotation","90","-i",$baseRotation,"-c","copy",(Join-Path $sourceDir "rotation90.mp4")) "rotation 90"

    $srt = Join-Path $WorkDirectory "sub.srt"
    Set-Content -LiteralPath $srt -Encoding utf8 -Value "1`r`n00:00:00,000 --> 00:00:01,500`r`nHello regression`r`n"
    Invoke-FixtureFFmpeg @(
        "-hide_banner","-loglevel","error","-y",
        "-f","lavfi","-i","testsrc2=size=640x360:rate=2",
        "-f","lavfi","-i","sine=frequency=440:sample_rate=48000",
        "-f","lavfi","-i","anoisesrc=color=pink:sample_rate=48000",
        "-f","lavfi","-i","sine=frequency=880:sample_rate=48000",
        "-f","lavfi","-i","sine=frequency=220:sample_rate=48000",
        "-f","lavfi","-i","sine=frequency=330:sample_rate=48000",
        "-i",$srt,
        "-t","2","-map","0:v","-map","1:a","-map","2:a","-map","3:a","-map","4:a","-map","5:a","-map","6:s",
        "-c:v","libx264","-preset","ultrafast","-pix_fmt","yuv420p",
        "-c:a:0","aac","-b:a:0","128k","-ac:a:0","2",
        "-c:a:1","ac3","-b:a:1","384k","-ac:a:1","6",
        "-c:a:2","flac","-ac:a:2","2",
        "-c:a:3","pcm_f32le","-ac:a:3","2",
        "-c:a:4","pcm_f32le","-ac:a:4","1",
        "-c:s","srt",(Join-Path $sourceDir "audio-sub.mkv")
    ) "audio/subtitle"

    Write-Host "[2/5] 执行批量压制……"
    $global:FFmpegBatchExitCode = 0
    & $compress -InputPath $sourceDir -OutputPath $outputDir -LogDirectory (Join-Path $outputDir '_logs') -Profile movie -MaxHeight 0 -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0
    $checks++
    if ($global:FFmpegBatchExitCode -ne 0) { throw "音轨/字幕/旋转批次返回非零退出码：$global:FFmpegBatchExitCode" }

    Write-Host "[3/5] 检查旋转 90° 的输出尺寸……"
    $reports = @(Get-ChildItem -LiteralPath (Join-Path $outputDir "_logs") -Filter "report-*.csv" -File | Sort-Object LastWriteTime -Descending)
    if ($reports.Count -eq 0) { throw "未生成 CSV 报告" }
    $rows = @(Import-Csv -LiteralPath $reports[0].FullName)
    $checks++
    if ($rows.Count -ne 2) { throw "预期 2 条处理结果，实际 $($rows.Count) 条" }
    $rotationRow = $rows | Where-Object { $_.Source -like "*rotation90.mp4" }
    $audioRow = $rows | Where-Object { $_.Source -like "*audio-sub.mkv" }
    $checks++
    if ($rotationRow.Status -ne "SUCCESS") { throw "旋转样片压制失败：$($rotationRow.Status) $($rotationRow.Error)" }
    $checks++
    if ([int]$rotationRow.OutputWidth -ne 240 -or [int]$rotationRow.OutputHeight -ne 320) { throw "旋转 90° 输出尺寸错误：$($rotationRow.OutputWidth)x$($rotationRow.OutputHeight)，预期 240x320" }
    $rotationProbe = Get-VideoProbe $rotationRow.Output
    $rotationVideo = @((Get-Field $rotationProbe "streams" @()) | Where-Object { [string](Get-Field $_ "codec_type" "") -eq "video" } | Select-Object -First 1)
    $checks++
    if ($rotationVideo.Count -eq 0) { throw "旋转输出没有视频流" }
    $checks++
    if ([int](Get-Field $rotationVideo[0] "width" 0) -ne 240 -or [int](Get-Field $rotationVideo[0] "height" 0) -ne 320) { throw "旋转输出流尺寸错误" }
    $remainingRotation = @(@(Get-Field $rotationVideo[0] "side_data_list" @()) | Where-Object { $null -ne (Get-Field $_ "rotation" $null) })
    $checks++
    if ($remainingRotation.Count -gt 0) { throw "旋转输出的显示矩阵应已归零，实际仍带 rotation side data" }
    Write-Host "[4/5] 检查音轨复制/转 ALAC/回退 AAC 与字幕……"
    $checks++
    if ($audioRow.Status -ne "SUCCESS") { throw "多音轨样片压制失败：$($audioRow.Status) $($audioRow.Error)" }
    $checks++
    if ([int]$audioRow.AudioTracks -ne 5) { throw "应保留 5 条音轨，实际 $($audioRow.AudioTracks)" }
    $checks++
    if ([int]$audioRow.TextSubtitleTracks -ne 1) { throw "应保留 1 条文本字幕，实际 $($audioRow.TextSubtitleTracks)" }
    $audioStreams = @((Get-Field (Get-VideoProbe $audioRow.Output) "streams" @()) | Where-Object { [string](Get-Field $_ "codec_type" "") -eq "audio" })
    $subtitleStreams = @((Get-Field (Get-VideoProbe $audioRow.Output) "streams" @()) | Where-Object { [string](Get-Field $_ "codec_type" "") -eq "subtitle" })
    $checks++
    if ($audioStreams.Count -ne 5) { throw "输出音轨数错误：$($audioStreams.Count)" }
    $codecs = @($audioStreams | ForEach-Object { [string](Get-Field $_ "codec_name" "") })
    $checks++
    if ($codecs[0] -ne "aac") { throw "AAC 音轨应直接复制，实际 $($codecs[0])" }
    $checks++
    if ($codecs[1] -ne "ac3") { throw "AC3 音轨应直接复制，实际 $($codecs[1])" }
    $checks++
    if ($codecs[2] -ne "alac") { throw "FLAC 应转为 ALAC，实际 $($codecs[2])" }
    $checks++
    if ($codecs[3] -ne "aac" -or $codecs[4] -ne "aac") { throw "float PCM 应回退 AAC，实际 $($codecs[3])/$($codecs[4])" }
    $channels = @($audioStreams | ForEach-Object { [int](Get-Field $_ "channels" 0) })
    $checks++
    if (($channels -join ',') -ne '2,6,2,2,1') { throw "音轨声道数错误：$($channels -join ',')，预期 2,6,2,2,1" }
    $bitrates = @($audioStreams | ForEach-Object { [double](Get-Field $_ "bit_rate" 0) })
    $checks++
    if ($bitrates[1] -lt 300000) { throw "AC3 复制码率异常：$($bitrates[1])" }
    $checks++
    if ($bitrates[2] -lt 100000) { throw "ALAC 输出码率异常：$($bitrates[2])" }
    $stereoAac = $bitrates[3]
    $monoAac = $bitrates[4]
    $checks++
    if ($stereoAac -lt 150000 -or $stereoAac -gt 240000) { throw "立体声 AAC 回退码率应约为 192k，实际 $([math]::Round($stereoAac/1000,1))k" }
    $checks++
    if ($monoAac -lt 95000 -or $monoAac -gt 160000) { throw "单声道 AAC 回退码率应约为 128k，实际 $([math]::Round($monoAac/1000,1))k" }
    $checks++
    if ($subtitleStreams.Count -ne 1 -or [string](Get-Field $subtitleStreams[0] "codec_name" "") -ne "mov_text") { throw "SRT 应转换为 mov_text 字幕" }

    Write-Host "[5/5] 音轨/字幕/旋转回归全部通过。" -ForegroundColor Green
    Write-Host "测试目录：$WorkDirectory"
    Write-Host "CSV：$($reports[0].FullName)"
    $testSucceeded = $true
}
catch {
    Write-Error $_
    Write-Host "失败现场已保留：$WorkDirectory" -ForegroundColor Yellow
    throw
}
finally {
    $mayCleanup = (-not $workDirectoryWasExplicit) -or [bool]$CleanupWorkDirectory
    if (-not $KeepWorkDirectory -and $testSucceeded -and $mayCleanup) {
        Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ("断言数：{0}" -f $checks)
