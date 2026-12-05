#Requires -Version 7.0
# Source-directory output + pre-encode ETA regression. Requires PowerShell 7 and FFmpeg with libx265.
[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-source-output-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
    [switch]$KeepWorkDirectory
)
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$ffprobe = (Get-Command ffprobe -ErrorAction Stop).Source
$compress = Join-Path $PSScriptRoot "Compress-Video.ps1"
if (-not (Test-Path -LiteralPath $compress -PathType Leaf)) { throw "找不到主程序：$compress" }
if (Test-Path -LiteralPath $WorkDirectory) {
    if (@(Get-ChildItem -LiteralPath $WorkDirectory -Force).Count -gt 0) { throw "测试目录必须为空：$WorkDirectory" }
} else { New-Item -ItemType Directory -Force -Path $WorkDirectory | Out-Null }
$WorkDirectory = (Resolve-Path -LiteralPath $WorkDirectory).Path
$sourceDir = Join-Path $WorkDirectory "source"
New-Item -ItemType Directory -Force -Path $sourceDir | Out-Null
$source = Join-Path $sourceDir "源视频.mp4"
$output = Join-Path $sourceDir "源视频.hevc.mp4"
$testOk = $false
try {
    # High-detail H.264 source should shrink substantially under HEVC CRF 34.
    & $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i "testsrc2=size=640x360:rate=25:duration=12" -f lavfi -i "sine=frequency=440:duration=12" -c:v libx264 -preset veryfast -crf 12 -pix_fmt yuv420p -c:a aac -b:a 128k $source
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $source)) { throw "无法生成源样片" }
    $sourceHashBefore = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash
    $sourceBytesBefore = (Get-Item -LiteralPath $source).Length

    $summary = & $compress -InputPath $sourceDir -LogDirectory (Join-Path $sourceDir '_logs') -OutputMode source -Profile movie -Encoder x265 -CRF 34 -Preset ultrafast -MinGainPercent 0 -EstimateSampleSeconds 2 -NoProgress |
        Where-Object { $null -ne $_ -and $_.PSObject.Properties["kind"] -and $_.kind -eq "batch-summary" } | Select-Object -Last 1
    if (-not $summary) { throw "未返回 batch-summary" }
    if (-not (Test-Path -LiteralPath $output -PathType Leaf)) { throw "源目录输出文件不存在：$output" }
    if ((Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash -ne $sourceHashBefore) { throw "源文件内容被改动" }
    if ((Get-Item -LiteralPath $source).Length -ne $sourceBytesBefore) { throw "源文件大小被改动" }
    if (-not (Test-Path -LiteralPath ($output + ".ffmpeg-batch.json"))) { throw "输出清单 sidecar 不存在" }

    $report = Import-Csv -LiteralPath $summary.report | Select-Object -Last 1
    foreach ($column in @("EstimateSampleSeconds","EstimateSampleElapsedSeconds","EstimateRealtimeFactor","EstimatedEncodeSeconds","EstimatedOutputMB","EstimatedReductionPercent","EstimatedBatchRemainingSeconds","EstimatedBatchFinishAt")) {
        if ($null -eq $report.PSObject.Properties[$column]) { throw "CSV 缺少估时列：$column" }
    }
    $events = @(Get-Content -LiteralPath $summary.events | ForEach-Object { $_ | ConvertFrom-Json })
    $estimateEvent = @($events | Where-Object event -eq "encode-time-estimate")
    if ($estimateEvent.Count -lt 1) { throw "缺少 encode-time-estimate 事件" }
    if ([double]$report.EstimatedEncodeSeconds -le 0 -or [double]$report.EstimateRealtimeFactor -le 0) { throw "估时/倍速结果不合理" }

    # Second directory scan must not treat the generated *.hevc.mp4 file as a source.
    $summary2 = & $compress -InputPath $sourceDir -LogDirectory (Join-Path $sourceDir '_logs') -OutputMode source -Profile movie -Encoder x265 -CRF 34 -Preset ultrafast -MinGainPercent 0 -EstimateSampleSeconds 0 -NoProgress |
        Where-Object { $null -ne $_ -and $_.PSObject.Properties["kind"] -and $_.kind -eq "batch-summary" } | Select-Object -Last 1
    if ([int]$summary2.filesFound -ne 1) { throw "重复扫描把生成输出当成源文件，filesFound=$($summary2.filesFound)" }
    $rows2 = @(Import-Csv -LiteralPath $summary2.report)
    if ($rows2.Count -ne 1 -or $rows2[0].Status -ne "SKIPPED_EXISTS") { throw "第二次运行未正确识别现有输出：$($rows2[0].Status)" }

    # Explicit external output behaviour remains compatible, but source mode must reject an OutputPath.
    $reject = $false
    try { & $compress -InputPath $source -OutputMode source -OutputPath (Join-Path $WorkDirectory "external") -LogDirectory (Join-Path (Join-Path $WorkDirectory "external") '_logs') -Encoder x265 -NoProgress | Out-Null }
    catch { $reject = $_.Exception.Message -match "OutputMode source 与 -OutputPath 不能同时指定" }
    if (-not $reject) { throw "源目录模式未拒绝冲突的 OutputPath" }

    # An untracked existing sibling could be a genuine source named *.hevc.mp4. Even with
    # -Overwrite, source mode must refuse rather than clobber that ambiguous file.
    $collisionDir = Join-Path $WorkDirectory "source-collision"
    New-Item -ItemType Directory -Force -Path $collisionDir | Out-Null
    $collisionSource = Join-Path $collisionDir "movie.mp4"
    $collisionTarget = Join-Path $collisionDir "movie.hevc.mp4"
    Copy-Item -LiteralPath $source -Destination $collisionSource
    Copy-Item -LiteralPath $source -Destination $collisionTarget
    $collisionHash = (Get-FileHash -LiteralPath $collisionTarget -Algorithm SHA256).Hash
    $collisionRejected = $false
    try { & $compress -InputPath $collisionDir -LogDirectory (Join-Path $collisionDir '_logs') -OutputMode source -Encoder x265 -CRF 34 -Preset ultrafast -MinGainPercent 0 -EstimateSampleSeconds 0 -Overwrite -NoProgress | Out-Null }
    catch { $collisionRejected = $_.Exception.Message -match "同目录目标已存在但没有本工具清单" }
    if (-not $collisionRejected) { throw "源目录模式未拒绝没有 provenance sidecar 的既有目标文件" }
    if ((Get-FileHash -LiteralPath $collisionTarget -Algorithm SHA256).Hash -ne $collisionHash) { throw "源目录模式覆盖了没有清单的既有文件" }

    $testOk = $true
    Write-Host "源目录输出与处理前估时回归通过：输出不覆盖源文件、sidecar 存在、ETA 写入 CSV/JSONL、重复扫描不把产物作为输入。" -ForegroundColor Green
    Write-Host "输出：$output"
    Write-Host "报告：$($summary.report)"
}
finally {
    if ($testOk -and -not $KeepWorkDirectory) { Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue }
    elseif (-not $testOk) { Write-Warning "测试失败，保留现场：$WorkDirectory" }
}
