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
    # V3.29.142：编码与完整解码校验重叠（默认关，原样透传 -OverlapVerify；只有 AMF + 校验 + 非末文件生效）。
    [switch]$OverlapVerify,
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
    [ValidateRange(0,100)][int]$MinGainPercent = 5,
    [ValidateRange(1,32)][int]$X265Pools = 8,
    [ValidateRange(1,16)][int]$X265FrameThreads = 2,
    # Decode/filter caps and AMF rate control are forwarded verbatim; the engine owns their meaning
    # and their effect on the manifest signature (see Compress-Video.ps1 param block).
    [ValidateRange(0,64)][int]$DecoderThreads = 0,
    [ValidateRange(0,64)][int]$FilterThreads = 0,
    # V3.29.130：完整解码验证的线程上限，-1=自动（核数 1/4，2..4），0=交给 ffmpeg（全部核）。
    [ValidateRange(-1,64)][int]$VerifyThreads = -1,
    [ValidateSet("cqp","qvbr")][string]$AmfRateControl = "cqp",
    [ValidateSet("speed","balanced","quality")][string]$AmfQuality = "balanced",
    [ValidateRange(0,51)][int]$AmfQpI = 24,
    [ValidateRange(0,51)][int]$AmfQpP = 26,
    [ValidateSet("external","source")][string]$OutputMode = "external",
    [switch]$IncludeHevcNamedSources,
    [ValidateSet("auto","skip")][string]$InterlacePolicy = "auto",
    [ValidateRange(0,60)][int]$EstimateSampleSeconds = 8,
    [switch]$SkipIfEstimatedGainBelowThreshold,
    [switch]$AmfVbaq,
    [switch]$AmfPreAnalysis,
    [ValidateSet("auto","x265","amf-hevc")][string]$Encoder = "auto",
    # Thermal guard. Default off so the wrapper keeps its historical behaviour; a machine that has
    # hard-powered-off under load should run it with -ThermalMaxC 85 -ThermalRequireSensor.
    [ValidateRange(0,120)][int]$ThermalMaxC = 0,
    [ValidateRange(0,120)][int]$ThermalResumeC = 0,
    [ValidateRange(1,600)][int]$ThermalPollSeconds = 15,
    [ValidateRange(1,600)][int]$ThermalMaxWaitMinutes = 30,
    [string]$ThermalProbeCommand = "",
    [string[]]$ThermalProbeArguments = @(),
    [string]$ThermalJsonField = "hotspot_c,cpu_c",
    [switch]$ThermalRequireSensor,
    [ValidateRange(1,60)][int]$ProgressRefreshSeconds = 1,
    [ValidateRange(0,86400)][int]$StallTimeoutSeconds = 600,
    # -1 = 自动（引擎按媒体时长推导）；0 = 不限时
    [ValidateRange(-1,86400)][int]$VerifyTimeoutSeconds = -1,
    [ValidateRange(0,86400)][int]$ProbeTimeoutSeconds = 120
)
$ErrorActionPreference = "Continue"
if ($MaxShortEdge -gt 0 -and $MaxHeight -gt 0) { throw "MaxShortEdge 与 MaxHeight 不能同时指定。" }
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$main = Join-Path $here "Compress-Video.ps1"
if (-not (Test-Path -LiteralPath $main)) { throw "找不到主程序：$main" }
if ($OutputMode -eq "external") { [void][IO.Directory]::CreateDirectory($OutputRoot) }

# Jobs are data, not three hard-coded parameters: a config file can run any subset of the
# categories (or four of them), and per-job output paths stay visible in one place. Precedence:
# an explicit -ConfigPath wins; otherwise night-batch.json is used only when no -XxxInput was given,
# so an existing shortcut/START script keeps working even after a config file appears next to it.
$jobs = @()
$useConfig = $PSBoundParameters.ContainsKey("ConfigPath") -or
    ([string]::IsNullOrWhiteSpace($LiveInput) -and [string]::IsNullOrWhiteSpace($MovieInput) -and [string]::IsNullOrWhiteSpace($MmdInput))
if ($useConfig -and (Test-Path -LiteralPath $ConfigPath)) {
    $config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($OutputMode -eq "external" -and $config.PSObject.Properties["outputRoot"] -and -not [string]::IsNullOrWhiteSpace([string]$config.outputRoot)) {
        $OutputRoot = [string]$config.outputRoot
        [void][IO.Directory]::CreateDirectory($OutputRoot)
    } elseif ($OutputMode -eq "source" -and $config.PSObject.Properties["outputRoot"] -and -not [string]::IsNullOrWhiteSpace([string]$config.outputRoot)) {
        Write-Warning "已选择 -OutputMode source，配置中的 outputRoot 将被忽略。"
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
$thermalStops = 0
$jobIndex = 0
foreach ($job in $jobs) {
    $jobIndex++
    if (-not (Test-Path -LiteralPath $job.Input)) {
        Write-Warning "输入路径不存在：$($job.Input)"
        $missingInputs++
        continue
    }
    if ($OutputMode -eq "source" -and -not [string]::IsNullOrWhiteSpace([string]$job.Output)) {
        throw "任务 $($job.Name) 显式设置了 output，不能与 -OutputMode source 同时使用；请删除该 output 配置。"
    }
    $out = if ($OutputMode -eq "source") { "" } elseif (-not [string]::IsNullOrWhiteSpace([string]$job.Output)) { [string]$job.Output } else { Join-Path $OutputRoot $job.Name }
    # banner 只在该批次真的收到显式 QP 时才印数字；否则印"按 profile 映射"，
    # 免得把 24/26 这个默认值当成电影档的实际参数（V3.29.40）。
    $qpText = if ($PSBoundParameters.ContainsKey("AmfQpI") -or $PSBoundParameters.ContainsKey("AmfQpP")) { "QP $AmfQpI/$AmfQpP" } else { "QP=按 profile 映射" }
    Write-Host "`n===== $($job.Name) / $($job.Profile) | Encoder=$Encoder$(if ($Encoder -ne "x265") { "($AmfRateControl/$AmfQuality $qpText)" }) | CRF=$(if ($CRF -gt 0) { $CRF } else { 'profile-default' }) | Preset=$Preset | MaxHeight=$MaxHeight | MaxShortEdge=$MaxShortEdge | pools=$X265Pools frameThreads=$X265FrameThreads | 解码线程=$(if ($DecoderThreads -gt 0) { $DecoderThreads } else { '默认' }) | 验证线程=$(if ($VerifyThreads -gt 0) { $VerifyThreads } elseif ($VerifyThreads -eq -1) { '自动' } else { '默认' }) | 温控=$(if ($ThermalMaxC -gt 0) { "$ThermalMaxC℃" } else { '关闭' }) ====="
    $params = @{
        InputPath = $job.Input
        Profile = $job.Profile
        Encoder = $Encoder
        OutputMode = $OutputMode
        IncludeHevcNamedSources = [bool]$IncludeHevcNamedSources
        SkipIfEstimatedGainBelowThreshold = [bool]$SkipIfEstimatedGainBelowThreshold
        MaxHeight = $MaxHeight
        MaxShortEdge = $MaxShortEdge
        Preset = $Preset
        CRF = $CRF
        X265Pools = $X265Pools
        X265FrameThreads = $X265FrameThreads
        MinGainPercent = $MinGainPercent
        DecoderThreads = $DecoderThreads
        FilterThreads = $FilterThreads
        VerifyThreads = $VerifyThreads
        AmfRateControl = $AmfRateControl
        AmfQuality = $AmfQuality
        InterlacePolicy = $InterlacePolicy
        EstimateSampleSeconds = $EstimateSampleSeconds
        AmfVbaq = [bool]$AmfVbaq
        AmfPreAnalysis = [bool]$AmfPreAnalysis
        ThermalMaxC = $ThermalMaxC
        ThermalResumeC = $ThermalResumeC
        ThermalPollSeconds = $ThermalPollSeconds
        ThermalMaxWaitMinutes = $ThermalMaxWaitMinutes
        ThermalJsonField = $ThermalJsonField
        ThermalRequireSensor = [bool]$ThermalRequireSensor
    }
    # V3.29.40：QP 只在调用方显式传了的时候才转发。以前无条件把脚本自己的默认 24/26 传下去，
    # 而引擎的 profile→QP 映射只在"没收到 -AmfQpI/-AmfQpP"时生效——于是夜间批次的电影任务
    # 一直在跑 24/26，文档写的却是"电影=22/24"，而且从输出上看不出任何异常。
    if ($PSBoundParameters.ContainsKey("AmfQpI")) { $params.AmfQpI = $AmfQpI }
    if ($PSBoundParameters.ContainsKey("AmfQpP")) { $params.AmfQpP = $AmfQpP }
    if (-not [string]::IsNullOrWhiteSpace($ThermalProbeCommand)) {
        $params.ThermalProbeCommand = $ThermalProbeCommand
        if ($ThermalProbeArguments.Count -gt 0) { $params.ThermalProbeArguments = $ThermalProbeArguments }
    }
    if ($OutputMode -eq "external") { $params.OutputPath = $out }
    if ($Recursive) { $params.Recursive = $true }
    if ($NoDecodeVerify) { $params.NoDecodeVerify = $true }
    if ($OverlapVerify) { $params.OverlapVerify = $true }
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
        # Thermal halt is not a failure: every file that ran is on disk with a manifest. It still has
        # to stop the remaining jobs, because the machine is at its temperature threshold and the
        # next batch would only re-trigger the same pause.
        if ($null -ne $batchResult -and $batchResult.PSObject.Properties["thermalHalted"] -and $batchResult.thermalHalted) {
            $thermalStops++
            Write-Warning "批次因温度保护提前结束：$($job.Name)；剩余 $($jobs.Count - $jobIndex) 个任务不再开始，等机器冷却后续跑（已完成文件均已落盘）"
            break
        }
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
if ($thermalStops -gt 0) {
    Write-Warning "有 $thermalStops 个批次因温度保护提前结束，剩余任务未开始。这不是数据错误：已完成文件均已落盘并写好清单，机器冷却后直接重跑同一命令即可续跑。"
    # V3.29.40：温控提前结束给独立退出码 75（EX_TEMPFAIL），不再与真失败共用 1——
    # 计划任务/CI 才分得清"该等冷却后续跑"和"有文件压坏了要人看"。
    exit 75
}
if ($failedBatches -gt 0 -or $missingInputs -gt 0) {
    # V3.25.15：引擎默认把日志写进 %LOCALAPPDATA%\FFmpegBatchEncoder\logs\video\<runId>，不再落输出目录。
    $defaultLogRoot = Join-Path ([IO.Path]::Combine([Environment]::GetFolderPath('LocalApplicationData'), 'FFmpegBatchEncoder', 'logs', 'video'))
    Write-Warning "批次失败=$failedBatches，缺失输入=$missingInputs，空批次=$emptyBatches。日志在默认日志根（按运行时间排序取最新的 runId 子目录）：$defaultLogRoot"
    exit 1
}
if ($emptyBatches -gt 0) { Write-Warning "有 $emptyBatches 个批次目录里没有可处理的视频文件；不计为失败。" }
Write-Host "所有已配置批次执行完毕。"
exit 0
