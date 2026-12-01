#Requires -Version 7.0

[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$LiveInput,
    [Parameter(Mandatory=$true)][string]$MovieInput,
    [Parameter(Mandatory=$true)][string]$MmdInput,
    [string]$OutputRoot = "D:\Encoded",
    [switch]$Recursive,
    [switch]$NoDecodeVerify,
    [switch]$NoProgress,
    [switch]$VerifyExistingDecode,
    [switch]$Overwrite,
    [switch]$KeepFailedTemp,
    [ValidateRange(0,2160)][int]$MaxHeight = 0,
    [ValidateRange(0,2160)][int]$MaxShortEdge = 0,
    [ValidateRange(0,51)][int]$CRF = 0,
    [ValidateSet("ultrafast","superfast","veryfast","faster","fast","medium","slow","slower","veryslow")][string]$Preset = "slow",
    [switch]$SkipExistingHEVC,
    [switch]$ExcludeAmbiguousExtensions,
    [ValidateRange(1,32)][int]$X265Pools = 8,
    [ValidateRange(1,16)][int]$X265FrameThreads = 2,
    [ValidateSet("x265","amf-hevc")][string]$Encoder = "x265",
    [ValidateRange(1,60)][int]$ProgressRefreshSeconds = 1,
    [ValidateRange(0,86400)][int]$StallTimeoutSeconds = 600,
    [ValidateRange(0,86400)][int]$VerifyTimeoutSeconds = 0,
    [ValidateRange(0,86400)][int]$ProbeTimeoutSeconds = 120
)
$ErrorActionPreference = "Continue"
if ($MaxHeight -notin @(0,720,1080,1440,2160)) { throw "MaxHeight 仅允许 0、720、1080、1440、2160。" }
if ($MaxShortEdge -notin @(0,720,1080,1440,2160)) { throw "MaxShortEdge 仅允许 0、720、1080、1440、2160。" }
if ($MaxShortEdge -gt 0 -and $MaxHeight -gt 0) { throw "MaxShortEdge 与 MaxHeight 不能同时指定。" }
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$main = Join-Path $here "Compress-Video.ps1"
if (-not (Test-Path -LiteralPath $main)) { throw "找不到主程序：$main" }
[void][IO.Directory]::CreateDirectory($OutputRoot)
$jobs = @(
    @{ Name="Live"; Input=$LiveInput; Profile="live" },
    @{ Name="Movies"; Input=$MovieInput; Profile="movie" },
    @{ Name="MMD"; Input=$MmdInput; Profile="mmd" }
)
$failedBatches = 0
$emptyBatches = 0
$missingInputs = 0
foreach ($job in $jobs) {
    if (-not (Test-Path -LiteralPath $job.Input)) {
        Write-Warning "输入路径不存在：$($job.Input)"
        $missingInputs++
        continue
    }
    $out = Join-Path $OutputRoot $job.Name
    Write-Host "`n===== $($job.Name) / $($job.Profile) | Encoder=$Encoder | CRF=$(if ($CRF -gt 0) { $CRF } else { 'profile-default' }) | Preset=$Preset | MaxHeight=$MaxHeight | MaxShortEdge=$MaxShortEdge | pools=$X265Pools frameThreads=$X265FrameThreads ====="
    $params = @{
        InputPath = $job.Input
        OutputPath = $out
        Profile = $job.Profile
        Encoder = $Encoder
        MaxHeight = $MaxHeight
        MaxShortEdge = $MaxShortEdge
        Preset = $Preset
        CRF = $CRF
        X265Pools = $X265Pools
        X265FrameThreads = $X265FrameThreads
    }
    if ($Recursive) { $params.Recursive = $true }
    if ($NoDecodeVerify) { $params.NoDecodeVerify = $true }
    if ($NoProgress) { $params.NoProgress = $true }
    if ($VerifyExistingDecode) { $params.VerifyExistingDecode = $true }
    if ($Overwrite) { $params.Overwrite = $true }
    if ($KeepFailedTemp) { $params.KeepFailedTemp = $true }
    if ($SkipExistingHEVC) { $params.SkipExistingHEVC = $true }
    if ($ExcludeAmbiguousExtensions) { $params.ExcludeAmbiguousExtensions = $true }
    $params.ProgressRefreshSeconds = $ProgressRefreshSeconds
    $params.StallTimeoutSeconds = $StallTimeoutSeconds
    $params.VerifyTimeoutSeconds = $VerifyTimeoutSeconds
    $params.ProbeTimeoutSeconds = $ProbeTimeoutSeconds
    $global:FFmpegBatchExitCode = 0
    try {
        & $main @params
        if ($global:FFmpegBatchExitCode -eq 2) {
            Write-Warning "批次未发现视频文件，不计为失败：$($job.Name)（$($job.Input)）"
            $emptyBatches++
        } elseif ($global:FFmpegBatchExitCode -ne 0) {
            $failedBatches++
        }
    } catch {
        Write-Warning "批次执行异常：$($job.Name) | $($_.Exception.Message)"
        $failedBatches++
    }
}
if ($failedBatches -gt 0 -or $missingInputs -gt 0) {
    Write-Warning "批次失败=$failedBatches，缺失输入=$missingInputs，空批次=$emptyBatches。请检查各输出目录的 _logs。"
    exit 1
}
if ($emptyBatches -gt 0) { Write-Warning "有 $emptyBatches 个批次目录里没有可处理的视频文件；不计为失败。" }
Write-Host "所有已配置批次执行完毕。"
exit 0
