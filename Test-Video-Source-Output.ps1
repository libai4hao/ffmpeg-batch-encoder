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

    # An untracked existing sibling could be a genuine source named *.hevc.mp4, so source mode never
    # overwrites it — not even with -Overwrite. But it must be a per-file skip, not a batch veto
    # (V3.29.16): the rest of the batch still has to run.
    $collisionDir = Join-Path $WorkDirectory "source-collision"
    New-Item -ItemType Directory -Force -Path $collisionDir | Out-Null
    Copy-Item -LiteralPath $source -Destination (Join-Path $collisionDir "aaa.mp4")
    Copy-Item -LiteralPath $source -Destination (Join-Path $collisionDir "bbb.mp4")
    $collisionTarget = Join-Path $collisionDir "bbb.hevc.mp4"
    Copy-Item -LiteralPath $source -Destination $collisionTarget
    $collisionHash = (Get-FileHash -LiteralPath $collisionTarget -Algorithm SHA256).Hash
    $collisionSummary = & $compress -InputPath $collisionDir -LogDirectory (Join-Path $collisionDir '_logs') -OutputMode source -Encoder x265 -CRF 34 -Preset ultrafast -MinGainPercent 0 -EstimateSampleSeconds 0 -Overwrite -NoProgress |
        Where-Object { $null -ne $_ -and $_.PSObject.Properties["kind"] -and $_.kind -eq "batch-summary" } | Select-Object -Last 1
    if (-not $collisionSummary) { throw "无清单同名目标的批次没有返回 batch-summary（整批被拒了）" }
    $collisionRows = @(Import-Csv -LiteralPath $collisionSummary.report)
    $skippedRow = @($collisionRows | Where-Object { $_.Source -like "*bbb.mp4" })
    $encodedRow = @($collisionRows | Where-Object { $_.Source -like "*aaa.mp4" })
    if ($skippedRow.Count -ne 1 -or $skippedRow[0].Status -ne "SKIPPED_UNTRACKED_EXISTING") {
        throw "无清单的同名目标没有逐文件跳过：$($skippedRow[0].Status)"
    }
    if ($encodedRow.Count -ne 1 -or $encodedRow[0].Status -ne "SUCCESS") {
        throw "同批的其它文件被无清单目标拖住没编：$($encodedRow[0].Status)"
    }
    if ([int]$collisionSummary.exitCode -ne 1) { throw "无清单的同名目标应计入需处理（exitCode=1），实际 $($collisionSummary.exitCode)" }
    if ((Get-FileHash -LiteralPath $collisionTarget -Algorithm SHA256).Hash -ne $collisionHash) { throw "源目录模式覆盖了没有清单的既有文件" }

    # V3.29.17: -ReplaceUntracked is the explicit way past that skip — and the only one. It replaces the
    # untracked sibling through the normal temp-file + atomic replace path, writes a fresh provenance
    # manifest so the next run sees a tracked output, and never touches the source itself.
    $replaceSummary = & $compress -InputPath $collisionDir -LogDirectory (Join-Path $collisionDir '_logs') -OutputMode source -Encoder x265 -CRF 34 -Preset ultrafast -MinGainPercent 0 -EstimateSampleSeconds 0 -ReplaceUntracked -NoProgress |
        Where-Object { $null -ne $_ -and $_.PSObject.Properties["kind"] -and $_.kind -eq "batch-summary" } | Select-Object -Last 1
    $replaceRows = @(Import-Csv -LiteralPath $replaceSummary.report)
    $bbbRow = @($replaceRows | Where-Object { $_.Source -like "*bbb.mp4" })
    if ($bbbRow.Count -ne 1 -or $bbbRow[0].Status -ne "SUCCESS") {
        throw "-ReplaceUntracked 没有替换无清单产物：$($bbbRow[0].Status)"
    }
    if ((Get-FileHash -LiteralPath $collisionTarget -Algorithm SHA256).Hash -eq $collisionHash) { throw "-ReplaceUntracked 报成功但产物没变" }
    if (-not (Test-Path -LiteralPath ($collisionTarget + ".ffmpeg-batch.json") -PathType Leaf)) {
        throw "-ReplaceUntracked 替换后没有写回来源清单（下次会又变成无清单产物）"
    }
    $bbbSourceHash = (Get-FileHash -LiteralPath (Join-Path $collisionDir "bbb.mp4") -Algorithm SHA256).Hash
    if ($bbbSourceHash -ne (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash) { throw "-ReplaceUntracked 动了源文件" }
    if ([int]$replaceSummary.exitCode -ne 0) { throw "-ReplaceUntracked 全部成功后退出码应为 0，实际 $($replaceSummary.exitCode)" }

    # V3.29.16: a centralized manifest must be found by the next run (nothing is written beside the
    # product), and a lost / rotated manifest directory must degrade to a per-file skip instead of
    # "the whole batch is refused" — that was the failure mode when manifests moved under the log root.
    $centralDir = Join-Path $WorkDirectory "source-central"
    New-Item -ItemType Directory -Force -Path $centralDir | Out-Null
    Copy-Item -LiteralPath $source -Destination (Join-Path $centralDir "ccc.mp4")
    $centralProduct = Join-Path $centralDir "ccc.hevc.mp4"
    $manifestA = Join-Path $WorkDirectory "manifests-a"
    $manifestB = Join-Path $WorkDirectory "manifests-b"
    $centralCommon = @{
        InputPath = $centralDir; OutputMode = "source"; Encoder = "x265"; CRF = 34; Preset = "ultrafast"
        MinGainPercent = 0; EstimateSampleSeconds = 0; NoProgress = $true; LogDirectory = (Join-Path $centralDir '_logs')
    }
    function Get-BatchSummary($run) { $run | Where-Object { $null -ne $_ -and $_.PSObject.Properties["kind"] -and $_.kind -eq "batch-summary" } | Select-Object -Last 1 }
    $central1 = Get-BatchSummary (& $compress @centralCommon -ManifestDirectory $manifestA)
    if (-not (Test-Path -LiteralPath $centralProduct -PathType Leaf)) { throw "集中清单模式没有产出：$centralProduct" }
    if (Test-Path -LiteralPath ($centralProduct + ".ffmpeg-batch.json")) { throw "集中清单模式仍在产物旁写了 sidecar" }
    $centralManifests = @(Get-ChildItem -LiteralPath $manifestA -Filter "*.ffmpeg-batch.json" -File -ErrorAction SilentlyContinue)
    if ($centralManifests.Count -ne 1) { throw "集中清单目录应有 1 份清单，实际 $($centralManifests.Count)" }
    $centralHash = (Get-FileHash -LiteralPath $centralProduct -Algorithm SHA256).Hash

    $central2 = Get-BatchSummary (& $compress @centralCommon -ManifestDirectory $manifestA)
    $centralRow2 = @(Import-Csv -LiteralPath $central2.report)[0]
    if ($centralRow2.Status -ne "SKIPPED_EXISTS") { throw "集中清单没能按产物路径找回，续跑判 $($centralRow2.Status)" }

    $central3 = Get-BatchSummary (& $compress @centralCommon -ManifestDirectory $manifestB)
    $centralRow3 = @(Import-Csv -LiteralPath $central3.report)[0]
    if ($centralRow3.Status -ne "SKIPPED_UNTRACKED_EXISTING") { throw "换了清单目录后应逐文件跳过，实际 $($centralRow3.Status)" }
    if ([int]$central3.exitCode -ne 1) { throw "无清单的既有产物应计入需处理（exitCode=1），实际 $($central3.exitCode)" }
    if ((Get-FileHash -LiteralPath $centralProduct -Algorithm SHA256).Hash -ne $centralHash) { throw "换了清单目录后产物被重写" }

    $testOk = $true
    Write-Host "源目录输出与处理前估时回归通过：输出不覆盖源文件、sidecar 存在、ETA 写入 CSV/JSONL、重复扫描不把产物作为输入；集中清单可续跑、清单目录丢失时逐文件跳过；-ReplaceUntracked 才替换无清单产物（源只读、替换后写回清单）。"
    Write-Host "输出：$output"
    Write-Host "报告：$($summary.report)"
}
finally {
    if ($testOk -and -not $KeepWorkDirectory) { Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue }
    elseif (-not $testOk) { Write-Warning "测试失败，保留现场：$WorkDirectory" }
}
