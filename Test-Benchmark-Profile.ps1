#Requires -Version 7.0
# TEST-COUNT: 15

[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-benchmark-test-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
    [switch]$KeepWorkDirectory,
    [switch]$CleanupWorkDirectory
)

Set-StrictMode -Version Latest
$checks = 0
$ErrorActionPreference = "Stop"
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$ffprobe = (Get-Command ffprobe -ErrorAction Stop).Source
$benchmark = Join-Path $PSScriptRoot "Benchmark-Profile.ps1"
$checks++
if (-not (Test-Path -LiteralPath $benchmark -PathType Leaf)) { throw "找不到基准脚本：$benchmark" }
if (Test-Path -LiteralPath $WorkDirectory) {
    $existingItems = @(Get-ChildItem -LiteralPath $WorkDirectory -Force -ErrorAction Stop)
    $checks++
    if ($existingItems.Count -gt 0) { throw "测试目录必须为空：$WorkDirectory" }
} else {
    [void][IO.Directory]::CreateDirectory($WorkDirectory)
}
$WorkDirectory = (Resolve-Path -LiteralPath $WorkDirectory).Path
$sourceDir = Join-Path $WorkDirectory "source"
$benchmarkDir = Join-Path $WorkDirectory "benchmark"
$rejectDir = Join-Path $WorkDirectory "reject"
[void][IO.Directory]::CreateDirectory($sourceDir)
[void][IO.Directory]::CreateDirectory($benchmarkDir)
[void][IO.Directory]::CreateDirectory($rejectDir)
$ffmpegLog = Join-Path $WorkDirectory "fixture-generation.log"
$testSucceeded = $false
$workDirectoryWasExplicit = $PSBoundParameters.ContainsKey("WorkDirectory")

function Invoke-FixtureFFmpeg([string[]]$Arguments, [string]$Name) {
    & $ffmpeg @Arguments 2>> $ffmpegLog
    $checks++
    if ($LASTEXITCODE -ne 0) { throw "生成 Benchmark 回归样片失败：$Name；详见 $ffmpegLog" }
}

try {
    Write-Host "[1/3] 生成带 90° 显示矩阵的 1080p SDR 4:2:0 样片，以及 4:2:2 拒绝样片……"
    $base = Join-Path $sourceDir "rotation-base.mp4"
    $rotated = Join-Path $sourceDir "rotation90.mp4"
    $unsupported = Join-Path $sourceDir "unsupported-422.mp4"
    Invoke-FixtureFFmpeg @("-hide_banner","-loglevel","error","-y","-f","lavfi","-i","testsrc2=size=1920x1080:rate=10","-t","4","-an","-c:v","libx264","-preset","ultrafast","-pix_fmt","yuv420p",$base) "1080p base"
    Invoke-FixtureFFmpeg @("-hide_banner","-loglevel","error","-y","-display_rotation","90","-i",$base,"-c","copy",$rotated) "rotation 90"
    Invoke-FixtureFFmpeg @("-hide_banner","-loglevel","error","-y","-f","lavfi","-i","testsrc2=size=640x360:rate=10,format=yuv422p","-t","2","-an","-c:v","libx264","-pix_fmt","yuv422p",$unsupported) "unsupported 4:2:2"

    Write-Host "[2/3] 测试旋转几何、MaxHeight、短样片实际时长与帧数统计……"
    & $benchmark -InputFile $rotated -Profile movie -Encoder x265 -Preset ultrafast -SampleSeconds 180 -MaxHeight 1080 -X265Pools 1 -X265FrameThreads 1 -OutputDirectory $benchmarkDir -KeepSamples -NoProgress
    $reports = @(Get-ChildItem -LiteralPath $benchmarkDir -Filter "benchmark-report-*.csv" -File | Sort-Object LastWriteTime -Descending)
    $checks++
    if ($reports.Count -ne 1) { throw "预期生成 1 份 Benchmark CSV，实际 $($reports.Count) 份" }
    $rows = @(Import-Csv -LiteralPath $reports[0].FullName)
    $checks++
    if ($rows.Count -ne 1) { throw "预期 1 行 Benchmark 结果，实际 $($rows.Count) 行" }
    $row = $rows[0]
    $checks++
    if ([math]::Abs([double]$row.RotationDegrees) -lt 89 -or [math]::Abs([double]$row.RotationDegrees) -gt 91) { throw "Benchmark 未记录 90° 旋转：$($row.RotationDegrees)" }
    $checks++
    if ([int]$row.OutputWidth -ne 606 -or [int]$row.OutputHeight -ne 1080) { throw "旋转 + MaxHeight 输出尺寸错误：$($row.OutputWidth)x$($row.OutputHeight)，预期 606x1080" }
    $checks++
    if ([double]$row.SampleStartSeconds -ne 0) { throw "短样片默认起点应自动回退到 0 秒，实际=$($row.SampleStartSeconds)" }
    $checks++
    if ([double]$row.SampleEncodedSeconds -lt 3.5 -or [double]$row.SampleEncodedSeconds -gt 4.5) { throw "短样片实际编码时长计算错误：$($row.SampleEncodedSeconds)" }
    $checks++
    if ([long]$row.FramesEncoded -le 0 -or [double]$row.EncodeFPS -le 0) { throw "Benchmark 未记录实际帧数/FPS：frames=$($row.FramesEncoded), fps=$($row.EncodeFPS)" }
    $checks++
    if (-not (Test-Path -LiteralPath ([string]$row.File) -PathType Leaf)) { throw "-KeepSamples 未保留测试输出：$($row.File)" }
    # -CRF is a real CRF for x265, so the benchmark table must label it as such and leave the
    # AMF-only QP columns empty instead of echoing the CRF number into them.
    $checks++
    if ($row.RateControl -ne "CRF") { throw "x265 基准行的 RateControl 应为 CRF，实际 $($row.RateControl)" }
    $checks++
    if ([int]$row.QualityTarget -ne 21 -or [int]$row.CRF -ne 21) { throw "x265 基准行质量目标错误：QualityTarget=$($row.QualityTarget) CRF=$($row.CRF)" }
    $checks++
    if (-not [string]::IsNullOrWhiteSpace([string]$row.QpI) -or -not [string]::IsNullOrWhiteSpace([string]$row.QpP)) { throw "x265 基准行的 QpI/QpP 应为空，实际 $($row.QpI)/$($row.QpP)" }
    $checks++
    if ([string]::IsNullOrWhiteSpace([string]$row.RunId)) { throw "Benchmark CSV 未记录 RunId" }

    Write-Host "[3/3] 验证非 4:2:0 输入被明确拒绝……"
    $rejection = ""
    try {
        & $benchmark -InputFile $unsupported -Profile live -Encoder x265 -Preset ultrafast -SampleSeconds 1 -Start "00:00:00" -OutputDirectory $rejectDir -X265Pools 1 -X265FrameThreads 1 -NoProgress
    } catch {
        $rejection = [string]$_.Exception.Message
    }
    $checks++
    if ($rejection -notmatch "只接受 SDR 8-bit 4:2:0") { throw "Benchmark 未按预期拒绝 4:2:2 输入；错误=$rejection" }
    $rejectedOutputs = @(Get-ChildItem -LiteralPath $rejectDir -Filter "bench-*.mp4" -File -ErrorAction SilentlyContinue)
    $checks++
    if ($rejectedOutputs.Count -gt 0) { throw "拒绝不支持格式时不应产生编码输出" }

    $testSucceeded = $true
    Write-Host "Benchmark 回归通过：旋转/SAR 几何、限高、短样片长度、帧数统计、4:2:2 安全拒绝。" -ForegroundColor Green
    Write-Host "测试 CSV：$($reports[0].FullName)"
}
finally {
    # Preserve failure evidence. A caller-provided directory is only cleaned on explicit request.
    $mayCleanup = (-not $workDirectoryWasExplicit) -or [bool]$CleanupWorkDirectory
    if ($testSucceeded -and -not $KeepWorkDirectory -and $mayCleanup) {
        Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
    } elseif (-not $testSucceeded) {
        Write-Host "失败现场已保留：$WorkDirectory" -ForegroundColor Yellow
    } else {
        Write-Host "测试目录保留：$WorkDirectory"
    }
}

Write-Host ("断言数：{0}" -f $checks)
