#Requires -Version 7.0
# TEST-COUNT: 38

[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-punctuation-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
    [switch]$KeepWorkDirectory,
    [switch]$CleanupWorkDirectory
)

Set-StrictMode -Version Latest
$checks = 0
$ErrorActionPreference = "Stop"
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$compress = Join-Path $PSScriptRoot "Compress-Video.ps1"
if (-not (Test-Path -LiteralPath $compress -PathType Leaf)) { throw "找不到主程序：$compress" }
if (Test-Path -LiteralPath $WorkDirectory) {
    $existingItems = @(Get-ChildItem -LiteralPath $WorkDirectory -Force -ErrorAction Stop)
    $checks++
    if ($existingItems.Count -gt 0) { throw "测试目录必须为空：$WorkDirectory" }
} else {
    [void][IO.Directory]::CreateDirectory($WorkDirectory)
}
$WorkDirectory = (Resolve-Path -LiteralPath $WorkDirectory).Path
$sourceDir = Join-Path $WorkDirectory "源 目录，标点【一】[二]"
$outputDir = Join-Path $WorkDirectory "输出 目录，标点【三】[四]"
$nestedDir = Join-Path $sourceDir "子[目录] 空格，中文"
[void][IO.Directory]::CreateDirectory($sourceDir)
[void][IO.Directory]::CreateDirectory($outputDir)
[void][IO.Directory]::CreateDirectory($nestedDir)
$testSucceeded = $false
$workDirectoryWasExplicit = $PSBoundParameters.ContainsKey("WorkDirectory")

try {
    $base = Join-Path $WorkDirectory "base.mp4"
    & $ffmpeg -hide_banner -loglevel error -y -f lavfi -i "testsrc2=size=320x240:rate=10" -t 2 -an -c:v libx264 -preset ultrafast -crf 30 -pix_fmt yuv420p $base
    $checks++
    if ($LASTEXITCODE -ne 0) { throw "生成测试样片失败" }

    # The first two names deliberately use a full-width separator instead of ASCII ".".
    # Windows then reports FileInfo.Extension as empty, which used to make the scanner skip them.
    $names = @(
        "普通视频.mp4",
        "测试，视频。mp4",
        "测试，片段．mp4",
        "测试：片段；二！.mp4",
        "测试（一）、二【三】.mp4",
        "测试[方括号].mp4",
        "测试 空格 mp4",
        "旧格式.mts",
        "MPEG 示例.mpeg",
        "3GPP 样例.3gp"
    )
    foreach ($name in $names) {
        Copy-Item -LiteralPath $base -Destination (Join-Path $sourceDir $name)
    }
    $nestedName = "嵌套 视频【测试】[一].mp4"
    Copy-Item -LiteralPath $base -Destination (Join-Path $nestedDir $nestedName)

    Write-Host "[1/3] 扫描并压制中文标点/全角扩展名/带标点目录文件……"
    $global:FFmpegBatchExitCode = 0
    & $compress -InputPath $sourceDir -OutputPath $outputDir -LogDirectory (Join-Path $outputDir '_logs') -Recursive -Profile movie -Preset ultrafast -X265Pools 1 -X265FrameThreads 1 -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0
    $checks++
    if ($global:FFmpegBatchExitCode -ne 0) { throw "批次返回非零退出码：$global:FFmpegBatchExitCode" }
    Write-Host "二次运行 -Overwrite，验证已有输出替换不报空路径……"
    $global:FFmpegBatchExitCode = 0
    & $compress -InputPath $sourceDir -OutputPath $outputDir -LogDirectory (Join-Path $outputDir '_logs') -Recursive -Overwrite -Profile movie -Preset ultrafast -X265Pools 1 -X265FrameThreads 1 -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0
    $checks++
    if ($global:FFmpegBatchExitCode -ne 0) { throw "覆盖批次返回非零退出码：$global:FFmpegBatchExitCode" }

    Write-Host "[2/3] 检查 CSV 中 11 个文件全部进入处理……"
    $reports = @(Get-ChildItem -LiteralPath (Join-Path $outputDir "_logs") -Filter "report-*.csv" -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1)
    if ($reports.Count -eq 0) { throw "未生成 CSV 报告" }
    $rows = @(Import-Csv -LiteralPath $reports[0].FullName)
    $allNames = @($names) + $nestedName
    $checks++
    if ($rows.Count -ne $allNames.Count) { throw "预期 $($allNames.Count) 条结果，实际 $($rows.Count) 条" }
    foreach ($name in $allNames) {
        $row = $rows | Where-Object { [IO.Path]::GetFileName([string]$_.Source) -eq $name }
        $checks++
        if (-not $row) { throw "扫描漏掉文件：$name" }
        $checks++
        if ($row.Status -ne "SUCCESS") { throw "文件未成功处理：$name | 状态=$($row.Status) | 错误=$($row.Error)" }
    }

    Write-Host "[3/3] 检查输出目录结构和命名……"
    $expectedOutputs = @(
        "普通视频.hevc.mp4",
        "测试，视频.hevc.mp4",
        "测试，片段.hevc.mp4",
        "测试：片段；二！.hevc.mp4",
        "测试（一）、二【三】.hevc.mp4",
        "测试[方括号].hevc.mp4",
        "测试 空格.hevc.mp4",
        "旧格式.mts.mp4",
        "MPEG 示例.mpeg.mp4",
        "3GPP 样例.3gp.mp4"
    )
    foreach ($name in $expectedOutputs) {
        $path = Join-Path $outputDir $name
        $checks++
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "输出文件不存在：$name" }
    }
    $nestedOutput = Join-Path (Join-Path $outputDir "子[目录] 空格，中文") "嵌套 视频【测试】[一].hevc.mp4"
    $checks++
    if (-not (Test-Path -LiteralPath $nestedOutput -PathType Leaf)) { throw "嵌套目录输出不存在：$nestedOutput" }
    $doubleExtension = @(Get-ChildItem -LiteralPath $outputDir -File -Recurse | Where-Object { $_.Name -like "*..mp4" })
    $checks++
    if ($doubleExtension.Count -gt 0) { throw "输出名出现双扩展名：$($doubleExtension[0].Name)" }

    $testSucceeded = $true
    Write-Host "中文标点文件名/目录名测试通过：$($allNames.Count)/$($allNames.Count) 成功。"
}
finally {
    # Never delete failure evidence. A caller-provided directory is only cleaned when
    # -CleanupWorkDirectory is explicitly supplied, matching Test-Regression.ps1.
    $mayCleanup = (-not $workDirectoryWasExplicit) -or [bool]$CleanupWorkDirectory
    if ($testSucceeded -and -not $KeepWorkDirectory -and $mayCleanup) {
        if (Test-Path -LiteralPath $WorkDirectory) { Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue }
    } elseif (-not $testSucceeded) {
        Write-Host "失败现场已保留：$WorkDirectory" -ForegroundColor Yellow
    } else {
        Write-Host "测试目录保留：$WorkDirectory"
    }
}

Write-Host ("断言数：{0}" -f $checks)
