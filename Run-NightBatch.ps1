#Requires -Version 7.0

[CmdletBinding()]
param(
    # Job list source. When night-batch.json exists next to this script it is used automatically;
    # -ConfigPath points at a different file. Without a config file the three legacy -XxxInput
    # parameters below are used instead, so existing shortcuts keep working.
    [string]$ConfigPath = (Join-Path $PSScriptRoot "night-batch.json"),
    [string]$LiveInput,
    [string]$MovieInput,
    [string]$MmdInput,
    # 公开仓库不写死盘符：默认落在脚本同级的 encoded 目录，真实归档根由 -OutputRoot 或
    # night-batch.config.json 指定。
    [string]$OutputRoot = (Join-Path $PSScriptRoot "encoded"),
    [switch]$Recursive,
    [switch]$NoDecodeVerify,
    [switch]$NoProgress,
    [switch]$VerifyExistingDecode,
    [switch]$Overwrite,
    [switch]$KeepFailedTemp,
    [ValidateSet(0,720,1080,1440,2160)][int]$MaxHeight = 0,
    [ValidateSet(0,720,1080,1440,2160)][int]$MaxShortEdge = 0,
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
if ($MaxShortEdge -gt 0 -and $MaxHeight -gt 0) { throw "MaxShortEdge 与 MaxHeight 不能同时指定。" }
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$main = Join-Path $here "Compress-Video.ps1"
if (-not (Test-Path -LiteralPath $main)) { throw "找不到主程序：$main" }
[void][IO.Directory]::CreateDirectory($OutputRoot)

# Jobs are data, not three hard-coded parameters: a config file can run any subset of the
# categories (or four of them), and per-job output paths stay visible in one place. Precedence:
# an explicit -ConfigPath wins; otherwise night-batch.json is used only when no -XxxInput was given,
# so an existing shortcut/START script keeps working even after a config file appears next to it.
$jobs = @()
$useConfig = $PSBoundParameters.ContainsKey("ConfigPath") -or
    ([string]::IsNullOrWhiteSpace($LiveInput) -and [string]::IsNullOrWhiteSpace($MovieInput) -and [string]::IsNullOrWhiteSpace($MmdInput))
if ($useConfig -and (Test-Path -LiteralPath $ConfigPath)) {
    $config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($config.PSObject.Properties["outputRoot"] -and -not [string]::IsNullOrWhiteSpace([string]$config.outputRoot)) {
        $OutputRoot = [string]$config.outputRoot
        [void][IO.Directory]::CreateDirectory($OutputRoot)
    }
    $configJobs = @($config.jobs)
    if ($configJobs.Count -eq 0) { throw "配置文件里没有任何批次任务（jobs 为空）：$ConfigPath" }
    foreach ($configJob in $configJobs) {
        $jobName = [string]$configJob.name
        $jobInput = [string]$configJob.input
        $jobProfile = [string]$configJob.profile
        if ([string]::IsNullOrWhiteSpace($jobName) -or [string]::IsNullOrWhiteSpace($jobInput) -or [string]::IsNullOrWhiteSpace($jobProfile)) {
            throw "配置文件的每个任务都需要 name、input、profile 三个字段：$ConfigPath"
        }
        $jobs += @{ Name = $jobName; Input = $jobInput; Profile = $jobProfile; Output = [string]$configJob.output }
    }
    Write-Host "批次任务来自配置文件：$ConfigPath（$($jobs.Count) 个）"
} else {
    if ($PSBoundParameters.ContainsKey("ConfigPath")) { throw "找不到配置文件：$ConfigPath" }
    if ([string]::IsNullOrWhiteSpace($LiveInput) -and [string]::IsNullOrWhiteSpace($MovieInput) -and [string]::IsNullOrWhiteSpace($MmdInput)) {
        throw "没有找到配置文件 $ConfigPath，也没有通过 -LiveInput/-MovieInput/-MmdInput 指定任何输入目录。"
    }
    foreach ($legacyJob in @(
        @{ Name="Live"; Input=$LiveInput; Profile="live" },
        @{ Name="Movies"; Input=$MovieInput; Profile="movie" },
        @{ Name="MMD"; Input=$MmdInput; Profile="mmd" })) {
        if (-not [string]::IsNullOrWhiteSpace([string]$legacyJob.Input)) { $jobs += $legacyJob }
    }
}

$failedBatches = 0
$emptyBatches = 0
$missingInputs = 0
foreach ($job in $jobs) {
    if (-not (Test-Path -LiteralPath $job.Input)) {
        Write-Warning "输入路径不存在：$($job.Input)"
        $missingInputs++
        continue
    }
    $out = if (-not [string]::IsNullOrWhiteSpace([string]$job.Output)) { [string]$job.Output } else { Join-Path $OutputRoot $job.Name }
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
        # The engine returns its counts as an object; the global is still read as a fallback so a
        # -ExitWithCode run (which exits instead of returning) keeps its old meaning here.
        $batchOutput = @(& $main @params)
        $batchResult = $batchOutput | Where-Object { $null -ne $_ -and $_.PSObject.Properties["kind"] -and $_.kind -eq "batch-summary" } | Select-Object -Last 1
        $batchExitCode = if ($null -ne $batchResult) { [int]$batchResult.exitCode } else { [int]$global:FFmpegBatchExitCode }
        if ($batchExitCode -eq 2) {
            Write-Warning "批次未发现视频文件，不计为失败：$($job.Name)（$($job.Input)）"
            $emptyBatches++
        } elseif ($batchExitCode -ne 0) {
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
