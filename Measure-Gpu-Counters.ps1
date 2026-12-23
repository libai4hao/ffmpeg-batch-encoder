#Requires -Version 7.0
<#
.SYNOPSIS
    Sidecar sampler for GPU engines, dedicated memory and (optionally) thermal readings.

.DESCRIPTION
    Answers "what was the GPU actually doing while the encoder ran?" without touching the encode
    path: it samples Windows' GPU performance counters every few seconds and writes a CSV timeline
    plus a summary. Run it in a second window next to Compress-Video.ps1, or wrap both in a script.

    Engine utilisation comes from \GPU Engine(*)\Utilization Percentage, which Windows reports per
    process *and* per engine type (3D / VideoDecode / VideoEncode / Copy). Those counters are the
    only way to tell "AMF encoded on the GPU" apart from "AMF encoded but decoding still ran on the
    CPU" — the two paths differ in VideoDecode, not in VideoEncode.

    Cost: one wildcard query enumerates ~700 instances on a typical desktop and takes ~2 s, so the
    default interval is 3 s. Shorter intervals just queue behind the query.

    Thermal fields come from three places, tried in this order: HWiNFO's shared memory
    (\Global\HWiNFO_SENS_SM2, read in-process — no helper executable), an external probe command
    that prints JSON on stdout, then LibreHardwareMonitor's web server. HWiNFO is the only one that
    can hand back Hot Spot and CPU Package Power with no extra tooling; a machine running none of
    the three leaves the thermal columns empty instead of printing a made-up 0.

.PARAMETER DurationSeconds
    How long to sample. Use a value comfortably longer than the encode you want to observe.
    With -FollowProcessId / -FollowProcessName this stays an upper bound: the sampler stops by
    itself when the encode exits instead of burning the full window.

.PARAMETER FollowProcessId
    Follow this process and stop sampling once it exits (plus -FollowGraceSeconds). The process id
    may not exist yet when the sampler starts? It must — use -FollowProcessName for that case.

.PARAMETER FollowProcessName
    Wait for the first process matching -ProcessName, then follow it. Sampling continues until that
    process exits; -DurationSeconds remains the hard ceiling.

.PARAMETER FollowGraceSeconds
    How many extra seconds to keep sampling after the followed process exits (default 3, so the
    last few GPU samples after the encoder drops its counters are not lost).

.PARAMETER StopFilePath
    Graceful stop sentinel. When this file appears the loop exits normally and the summary JSON is
    still written (follow.stopReason = stop-file). Used by the queue, which would otherwise have to
    kill the sampler and lose the summary.

.PARAMETER EngineScope
    Which processes the GPU Engine counters are filtered to. "followed" (default) keeps the old
    behaviour: only the followed process(es) count, which is right when the sampler follows ffmpeg
    itself. "all" aggregates every process (whole-GPU). The queue uses "all": it follows its own
    process only to know when to stop, while the encoding happens in ffmpeg child processes, so
    filtering engine rows by the queue PID would report an idle GPU during a GPU-bound encode.

.PARAMETER SessionId
    Opaque label written into the summary (top-level sessionId). The queue stamps one per batch and
    only accepts a summary carrying the id it launched, so a reused output directory or a leftover
    summary from an earlier batch can never be back-filled into the current batch.

.PARAMETER IntervalSeconds
    Target spacing between samples. Effective spacing is max(this, ~2 s counter query).
    The queue host (GpuSamplerHost) passes 5 s since V3.29.130: a 2 s target left no idle time
    behind the ~2 s query and turned the sidecar sampler into continuous polling.

.PARAMETER OutputDirectory
    Where the CSV and summary JSON go. Default: .\gpu-samples-<timestamp> next to the current folder.

.PARAMETER ThermalProbeCommand
    Optional executable that prints a JSON object with temperature fields on stdout.

.PARAMETER ThermalJsonField
    Comma/space separated candidate fields, tried in order. Default checks hotspot, edge, gpu, cpu.

.PARAMETER ThermalSource
    Which thermal source to use: auto (HWiNFO shared memory, then probe, then LHM), hwinfo, probe,
    lhm, or off. -NoThermal still means off and wins over this switch.

.PARAMETER HwInfoSharedMemoryName
    Name of HWiNFO's sensor shared memory. Default Global\HWiNFO_SENS_SM2, which is what "Shared
    Memory Support" in HWiNFO's settings publishes. The free edition drops that object 12 hours
    after start, so a long-running HWiNFO needs a restart before sampling.

.EXAMPLE
    .\Measure-Gpu-Counters.ps1 -DurationSeconds 120 -IntervalSeconds 3

.EXAMPLE
    # 边编码边采样：另开一个窗口跑这一行，然后在主窗口跑 Compress-Video.ps1
    .\Measure-Gpu-Counters.ps1 -DurationSeconds 90 -ProcessName ffmpeg
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 86400)][int]$DurationSeconds = 30,
    [ValidateRange(1, 60)][int]$IntervalSeconds = 3,
    [string]$OutputDirectory = "",
    [string]$ThermalProbeCommand = "",
    [string[]]$ThermalProbeArguments = @(),
    [string]$ThermalJsonField = "hotspot_c,edge_c,gpu_c,cpu_c",
    [ValidateSet("auto", "hwinfo", "probe", "lhm", "off")][string]$ThermalSource = "auto",
    [string]$HwInfoSharedMemoryName = "Global\HWiNFO_SENS_SM2",
    [string]$ProcessName = "",
        [switch]$NoThermal,
    # V3.29.114：跟随编码进程自动停。以前只有固定 -DurationSeconds：短批次白等、长批次采样不够。
    # -FollowProcessId 跟一个已知 PID；-FollowProcessName 配合 -ProcessName 等第一个同名进程出现再跟。
    # -DurationSeconds 仍是上限（防进程永不退出），进程退出后再多采 -FollowGraceSeconds 秒收尾。
    [ValidateRange(0, 2147483647)][int]$FollowProcessId = 0,
    [switch]$FollowProcessName,
    [ValidateRange(0, 3600)][int]$FollowGraceSeconds = 3,
    # V3.29.118：跟随 PID 与引擎统计 PID 分开。之前两者共用 -FollowProcessId，队列跟的是队列
    # 自己、编码在 ffmpeg 子进程里，过滤后编码负载一条都进不来（真机实测：AMF 编码 19.7%，
    # 跟随模式下 engines 为空）。队列级采样走 -EngineScope all。
    [ValidateSet("followed", "all")][string]$EngineScope = "followed",
    # V3.29.118：本次采样会话的标签，写进 summary；宿主只认自己起的那个会话，防止旧成绩单串批。
    [string]$SessionId = "",
    # V3.29.116：优雅停止。宿主（队列）在收工写这个哨兵文件，采样器看到就跳出循环、照常写 summary；
    # 直接 Kill 的进程只剩 CSV，没有 summary，回填就无从谈起。
    [string]$StopFilePath = "",
    # V3.29.99：点源本文件只为取函数（Compress-Video.ps1 的利用率看门狗用），不要在编码进程里
    # 顺手开一次 30 秒采样。不加这个开关时行为与以前完全一致。
    [switch]$LibraryOnly
)

$ErrorActionPreference = "Stop"
# Display order only; the aggregation itself is dynamic (see Get-GpuEngineAggregate).
$script:EngineOrder = @("3d", "video", "videodecode", "videoencode", "copy")

# GPU 计数器 内部职责模块（V3.29.125 Phase 1）：函数实现按职责拆到 lib\gpu\*.ps1，由入口脚本在顶层点源。
# 外部 CLI / 参数 / 输出 / 清单 / 事件与拆分前保持一致；故障排查时按职责去对应模块找实现。
$lib_gpuDir = Join-Path $PSScriptRoot "lib\gpu"
if (-not (Test-Path -LiteralPath $lib_gpuDir -PathType Container)) { throw "缺少模块目录：$lib_gpuDir" }
foreach ($lib_gpuFile in @(Get-ChildItem -LiteralPath $lib_gpuDir -Filter "*.ps1" -File | Sort-Object Name)) {
    . $lib_gpuFile.FullName
}















# V3.29.99：库模式到此为止——上面的函数定义拿完就返回，不进采样主流程。
if ($LibraryOnly) { return }

# 跟随模式的入参校验：跟名字必须有名字，两个跟随方式不能同时给（会互相打架）。
if ($FollowProcessName -and [string]::IsNullOrWhiteSpace($ProcessName)) {
    throw "-FollowProcessName 需要同时给 -ProcessName（否则没有可等的进程名）"
}
if ($FollowProcessName -and $FollowProcessId -gt 0) {
    throw "-FollowProcessName 与 -FollowProcessId 只能给一个"
}
$followArmed = ($FollowProcessId -gt 0) -or $FollowProcessName
$followSeen = $false
$followExitAt = $null
$followReason = if ($followArmed) { "waiting" } else { "not-armed" }

if ([string]::IsNullOrWhiteSpace($OutputDirectory)) {
    $OutputDirectory = Join-Path (Get-Location).Path ("gpu-samples-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
}
if (-not (Test-Path -LiteralPath $OutputDirectory)) { New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null }
$runFiles = Get-GpuRunFileNames -OutputDirectory $OutputDirectory -RunTag $SessionId
$csvPath = $runFiles.CsvPath
$summaryPath = $runFiles.SummaryPath

$culture = [Globalization.CultureInfo]::InvariantCulture
# The four thermal/power columns are appended after SampleSeconds on purpose: existing readers pick
# columns by name, and appending keeps the historical column order intact for anything positional.
$columns = @("Timestamp", "ProcessMatched", "Engine3D", "EngineVideo", "EngineVideoDecode", "EngineVideoEncode", "EngineCopy", "EngineOther", "EngineTotal", "GpuMemDedicatedMB", "ThermalC", "ThermalSource", "SampleSeconds", "ThermalHotspotC", "ThermalEdgeC", "CpuPowerW", "GpuPowerW")
# "EngineVideo" is the generic video engine some drivers report instead of separate decode/encode
# engines (AMD on RX 6000 does exactly that), so it must not be folded into "Other".
$knownColumns = @{ "3d" = "Engine3D"; "video" = "EngineVideo"; "videodecode" = "EngineVideoDecode"; "videoencode" = "EngineVideoEncode"; "copy" = "EngineCopy" }
$script:EngineTypesSeenCache = @{}
$writer = New-Object System.IO.StreamWriter($csvPath, $false, (New-Object System.Text.UTF8Encoding($false)))
$rows = New-Object System.Collections.Generic.List[object]
$thermalNote = "未配置探针且 LHM 无响应（预期行为）"
$unmatchedSamples = 0
$engineSeenAny = $false
# -NoThermal predates -ThermalSource and keeps its meaning: no thermal reads at all.
$thermalProvider = if ($NoThermal) { "off" } else { $ThermalSource }
$hwInfoSession = $null
$hwInfoInfo = [ordered]@{ name = $HwInfoSharedMemoryName; available = $false; version = 0; elementSize = 0; sensorCount = 0; readingCount = 0; error = "" }
if ($thermalProvider -in @("auto", "hwinfo")) {
    $hwInfoSession = Open-HwInfoSharedMemory -Name $HwInfoSharedMemoryName
    $hwInfoInfo.available = [bool]$hwInfoSession.Available
    $hwInfoInfo.error = [string]$hwInfoSession.Error
    if ($hwInfoSession.Available) {
        $hwProbe = Read-HwInfoSnapshot -Session $hwInfoSession
        if ($null -eq $hwProbe) {
            $hwInfoInfo.error = "共享内存已打开但读不到内容"
        } else {
            $hwInfoInfo.version = [int]$hwProbe.Version
            $hwInfoInfo.elementSize = [int]$hwProbe.ElementSize
            $hwInfoInfo.sensorCount = [int]$hwProbe.SensorCount
            $hwInfoInfo.readingCount = [int]$hwProbe.ReadingCount
            if (-not $hwProbe.SignatureOk) { $hwInfoInfo.error = [string]$hwProbe.Error }
            elseif ($hwProbe.ElementSize -eq 0 -and $hwProbe.ReadingCount -eq 0) { $hwInfoInfo.error = "读数段为空（HWiNFO 刚启动或未加载传感器）" }
        }
    }
    if (-not $hwInfoInfo.available -or $hwInfoInfo.error) { $thermalNote = "HWiNFO：$($hwInfoInfo.error)" }
}
try {
    $writer.WriteLine(($columns -join ","))
    $started = [Diagnostics.Stopwatch]::StartNew()
    $thermalTried = $false
    while ($started.Elapsed.TotalSeconds -lt $DurationSeconds) {
        # V3.29.116：宿主收工时写这个文件。这里先看再采样，跳出后 summary 照常落盘
        # （stopReason=stop-file），队列才有东西可回填。
        if (-not [string]::IsNullOrWhiteSpace($StopFilePath) -and (Test-Path -LiteralPath $StopFilePath)) {
            $followReason = "stop-file"
            break
        }
        $sampleWatch = [Diagnostics.Stopwatch]::StartNew()
        $aggregate = $null
        $processIds = @()
        $processMatched = $true
        if (-not [string]::IsNullOrWhiteSpace($ProcessName) -or $FollowProcessId -gt 0) {
            try { $processIds = @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | ForEach-Object { $_.Id }) } catch { $processIds = @() }
            if ($FollowProcessId -gt 0) {
                # 钉住 PID：进程退出后 processIds 立刻为空，跟名字相比不会被"同名新进程"骗到。
                $alive = $null -ne (Get-Process -Id $FollowProcessId -ErrorAction SilentlyContinue)
                $processIds = if ($alive) { @($FollowProcessId) } else { @() }
            }
            # With -ProcessName, an unmatched sample must not fall back to whole-GPU numbers: the
            # desktop compositor alone shows 5-10% 3D and would be misread as the encoder's own load.
            $processMatched = $processIds.Count -gt 0
        }
        # V3.29.118：是否采样看 EngineScope；按哪些 PID 过滤引擎只看 EngineScope。
        # 队列场景（EngineScope=all）即使跟随的宿主 PID 已退出，宽限窗口里仍可继续看整卡。
        $enginePidFilter = Get-GpuEnginePidFilter -Scope $EngineScope -ProcessIds $processIds
        $shouldSample = ($EngineScope -eq "all") -or $processMatched
        if ($shouldSample) {
            # Get-Counter intermittently throws "the data in one of the samples is not valid" when an
            # instance disappears between enumeration and read (an encoder process exiting mid-query).
            # One retry is enough; a still-failing sample is recorded as a gap instead of aborting.
            for ($attempt = 1; $attempt -le 2; $attempt++) {
                try {
                    $counter = Get-Counter -Counter @('\GPU Engine(*)\Utilization Percentage', '\GPU Adapter Memory(*)\Dedicated Usage') -MaxSamples 1 -ErrorAction Stop
                    $aggregate = Get-GpuEngineAggregate -CounterSamples @($counter.CounterSamples) -ProcessIds $enginePidFilter
                    if ($aggregate.Available) { $engineSeenAny = $true }
                    break
                } catch {
                    $aggregate = [pscustomobject]@{ Engine = @{}; Total = 0.0; MemoryBytes = 0.0; EngineSeen = 0; MemorySeen = $false; Available = $false }
                    if ($attempt -eq 1) { Start-Sleep -Milliseconds 400 }
                }
            }
        } else {
            $aggregate = [pscustomobject]@{ Engine = @{}; Total = 0.0; MemoryBytes = 0.0; EngineSeen = 0; MemorySeen = $false; Available = $false }
            $unmatchedSamples++
        }
        foreach ($type in @($aggregate.Engine.Keys)) { $script:EngineTypesSeenCache[$type] = $true }
        $thermal = $null
        if ($thermalProvider -ne "off") {
            $thermalTried = $true
            $thermal = Get-GpuThermalSample -ProbeCommand $ThermalProbeCommand -ProbeArguments $ThermalProbeArguments -Fields $ThermalJsonField -Provider $thermalProvider -HwInfoSession $hwInfoSession
            if ($thermal -and $thermal.Available) { $thermalNote = [string]$thermal.Note }
        }
        $sampleWatch.Stop()
        $engineValues = @{}
        foreach ($type in @($aggregate.Engine.Keys)) { $engineValues[$type] = [math]::Round([double]$aggregate.Engine[$type], 2) }
        $other = 0.0
        foreach ($type in @($engineValues.Keys)) { if (-not $knownColumns.ContainsKey($type)) { $other += [double]$engineValues[$type] } }
        # Field -> column for the thermal extras. A missing field stays an empty cell, never a 0: a
        # 0 ℃ hotspot would read as "the GPU is idle" and poison the summary statistics.
        $thermalFieldColumns = [ordered]@{ hotspot_c = "ThermalHotspotC"; edge_c = "ThermalEdgeC"; cpu_power_w = "CpuPowerW"; gpu_power_w = "GpuPowerW" }
        $thermalValues = @{}
        foreach ($field in $thermalFieldColumns.Keys) {
            $thermalValues[$thermalFieldColumns[$field]] = ""
            if ($null -ne $thermal -and $thermal.Fields.Contains($field)) { $thermalValues[$thermalFieldColumns[$field]] = [double]$thermal.Fields[$field].Value }
        }
        $row = [pscustomobject]@{
            Timestamp          = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss.fff", $culture)
            ProcessMatched     = if ($processMatched) { 1 } else { 0 }
            Engine3D           = if ($engineValues.ContainsKey("3d")) { $engineValues["3d"] } else { 0 }
            EngineVideo        = if ($engineValues.ContainsKey("video")) { $engineValues["video"] } else { 0 }
            EngineVideoDecode  = if ($engineValues.ContainsKey("videodecode")) { $engineValues["videodecode"] } else { 0 }
            EngineVideoEncode  = if ($engineValues.ContainsKey("videoencode")) { $engineValues["videoencode"] } else { 0 }
            EngineCopy         = if ($engineValues.ContainsKey("copy")) { $engineValues["copy"] } else { 0 }
            EngineOther        = [math]::Round($other, 2)
            EngineTotal        = [math]::Round([double]$aggregate.Total, 2)
            GpuMemDedicatedMB  = [math]::Round([double]$aggregate.MemoryBytes / 1MB, 1)
            ThermalC           = if ($thermal -and $thermal.Available) { [math]::Round([double]$thermal.Celsius, 1) } else { "" }
            ThermalSource      = if ($thermal -and $thermal.Available) { [string]$thermal.Source } else { "" }
            SampleSeconds      = [math]::Round($sampleWatch.Elapsed.TotalSeconds, 2)
            ThermalHotspotC    = $thermalValues["ThermalHotspotC"]
            ThermalEdgeC       = $thermalValues["ThermalEdgeC"]
            CpuPowerW          = $thermalValues["CpuPowerW"]
            GpuPowerW          = $thermalValues["GpuPowerW"]
        }
        $rows.Add($row)
        # Built from $columns so a new column cannot drift out of the header order.
        $writer.WriteLine((@($columns | ForEach-Object { $row.$_ }) -join ","))
        $writer.Flush()
        $remaining = $IntervalSeconds - $sampleWatch.Elapsed.TotalSeconds
        if ($followArmed) {
            # 先判定、再睡：进程已退出的那一拍不再白等一个间隔。
            $exitedSeconds = if ($null -ne $followExitAt) { ((Get-Date) - $followExitAt).TotalSeconds } else { -1 }
            $verdict = Get-FollowVerdict -Armed $true -Followed $processMatched -Seen $followSeen `
                -ExitedSeconds $exitedSeconds -GraceSeconds $FollowGraceSeconds `
                -LoopSeconds $started.Elapsed.TotalSeconds -DurationSeconds $DurationSeconds
            $followReason = $verdict.Reason
            if ($processMatched) { $followSeen = $true; $followExitAt = $null }
            elseif ($followSeen -and $null -eq $followExitAt) { $followExitAt = Get-Date }
            if ($verdict.Stop) { break }
        }
        # V3.29.130：整段 Start-Sleep 会让停止延迟随 IntervalSeconds 线性增长（间隔 5 秒时最长要等
        # 一整拍才看到哨兵，宿主 Stop 的 12 秒等待被吃紧甚至转 Kill → 丢 summary）。改为 ≤ 250 ms
        # 分片、每片检查哨兵：停止延迟只剩当前这一次计数器查询的尾巴，与间隔大小无关。
        if ($remaining -gt 0) {
            $sleepWatch = [Diagnostics.Stopwatch]::StartNew()
            $sleepMs = [int]($remaining * 1000)
            while ($sleepWatch.ElapsedMilliseconds -lt $sleepMs) {
                if (-not [string]::IsNullOrWhiteSpace($StopFilePath) -and (Test-Path -LiteralPath $StopFilePath)) {
                    $followReason = "stop-file"
                    break
                }
                $sliceMs = [Math]::Min(250, $sleepMs - $sleepWatch.ElapsedMilliseconds)
                if ($sliceMs -gt 0) { Start-Sleep -Milliseconds ([int]$sliceMs) }
            }
            if ($followReason -eq "stop-file") { break }
        }
    }
    $started.Stop()
    if ($followArmed -and $followReason -eq "running") { $followReason = "duration-limit" }
    # 进程从头到尾没出现过：也是撞上上限才停的，如实记 never-seen，别留在中间态 waiting。
    if ($followArmed -and $followReason -eq "waiting") { $followReason = "never-seen" }
} finally {
    $writer.Dispose()
    Close-HwInfoSharedMemory -Session $hwInfoSession
}

# V3.29.119：引擎统计只看活跃行；显存/温度/功耗看完整行（详见 Get-GpuRunStatistics）。
$runStats = Get-GpuRunStatistics -Rows $rows.ToArray() -KnownColumns $knownColumns `
    -EngineTypes @($script:EngineTypesSeenCache.Keys | Sort-Object)
$engineStats = $runStats.Engine
$memoryStats = $runStats.Memory
$thermalStats = $runStats.Thermal
$hotspotStats = $runStats.Hotspot
$edgeStats = $runStats.Edge
$cpuPowerStats = $runStats.CpuPower
$gpuPowerStats = $runStats.GpuPower
$activeRows = @($rows | Where-Object { [double]$_.EngineTotal -gt 0 })
if ($thermalTried -and $thermalStats.Count -eq 0 -and [string]::IsNullOrEmpty($hwInfoInfo.error)) { $thermalNote = "已尝试探针/LHM，均无读数" }

$summary = [ordered]@{
    sampledAt          = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    durationSeconds    = [math]::Round($started.Elapsed.TotalSeconds, 1)
    requestedDuration  = $DurationSeconds
    intervalSeconds    = $IntervalSeconds
    sampleCount        = $rows.Count
    matchedSampleCount = @($rows | Where-Object { $_.ProcessMatched -eq 1 }).Count
    activeSampleCount  = $activeRows.Count
    # V3.29.119：两个口径分开写。旧 statisticsOverRows 只有引擎一个口径，设备读数被误伤。
    engineStatisticsOverRows = $runStats.EngineOverRows
    deviceStatisticsOverRows = $runStats.DeviceOverRows
    unmatchedSamples   = $unmatchedSamples
    processName        = $ProcessName
    # V3.29.118：引擎统计的范围（followed / all）与本次会话标签。宿主据此确认"这份成绩单是我起的"。
    engineScope        = $EngineScope
    sessionId          = $SessionId
    engineSamplesSeen  = $engineSeenAny
    countersAvailable  = $engineSeenAny
    engines            = $engineStats
    gpuMemoryMb        = $memoryStats
    thermalC           = $thermalStats
    thermalNote        = $thermalNote
    thermalProvider    = $thermalProvider
    thermal            = [ordered]@{
        hotspotC  = $hotspotStats
        edgeC     = $edgeStats
        cpuPowerW = $cpuPowerStats
        gpuPowerW = $gpuPowerStats
    }
    hwInfo             = $hwInfoInfo
    # V3.29.114：跟随模式的结局，读 JSON 就知道"是编码结束停的，还是撞上 DurationSeconds 上限"。
    follow             = [ordered]@{
        armed          = [bool]$followArmed
        processId      = [int]$FollowProcessId
        processName    = $(if ($FollowProcessName) { $ProcessName } else { "" })
        graceSeconds   = [int]$FollowGraceSeconds
        stopReason     = [string]$followReason
        engineScope    = [string]$EngineScope
    }
    csv                = $csvPath
    interpretation     = "数值是同一引擎类型下所有实例之和（超 100 = 多引擎/跨进程叠加）。Windows 通常给 3d / videodecode / videoencode / copy 四类：videodecode 明显非 0 才说明解码在 GPU 上，3d 在软解路径上通常是帧上传的开销。AMD RX 6000 这类驱动只报一个 video 引擎（Windows 11 上实例名是 video codec / video decode，同样归到 video），编码与解码合并计数，此时只能看 video 是否被打满，无法区分编解码。单文件跟随用 -EngineScope followed（默认，配合 -ProcessName ffmpeg 排除浏览器/桌面合成）；队列级采样用 -EngineScope all 统计整卡，因为编码在 ffmpeg 子进程里、跟随的却是队列宿主。统计口径：engines 只覆盖 EngineTotal>0 的活跃行，显存/温度/功耗覆盖全部有效读数行（engineStatisticsOverRows / deviceStatisticsOverRows 会写明）。"
}
[IO.File]::WriteAllText($summaryPath, ($summary | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))

if (-not $engineSeenAny) {
    Write-Warning "没有读到 GPU Engine 计数器（可能没有独显/驱动未暴露计数器）。CSV 与 JSON 已生成，但引擎列为空。"
}
Write-Host ""
Write-Host ("GPU 采样：{0} 个样本 / {1:N1}s，间隔目标 {2}s" -f $rows.Count, $started.Elapsed.TotalSeconds, $IntervalSeconds)
if ($followArmed) {
    Write-Host ("  跟随：{0}，停止原因 {1}（宽限 {2}s）" -f `
        $(if ($FollowProcessId -gt 0) { "PID $FollowProcessId" } else { "进程名 $ProcessName" }), $followReason, $FollowGraceSeconds)
}
foreach ($key in $script:EngineOrder) {
    if (-not $engineStats.Contains($key)) { continue }
    $s = $engineStats[$key]
    if ($s.Count -gt 0) { Write-Host ("  {0,-14} 均值 {1,6:N2}%   P95 {2,6:N2}%   峰值 {3,6:N2}%" -f $key, $s.Mean, $s.P95, $s.Max) }
}
if ($memoryStats.Count -gt 0) { Write-Host ("  显存(专用)     均值 {0,6:N0} MB  峰值 {1,6:N0} MB" -f $memoryStats.Mean, $memoryStats.Max) }
if ($thermalStats.Count -gt 0) {
    Write-Host ("  温度({0}) 均值 {1,6:N1}℃   峰值 {2,6:N1}℃" -f $thermalProvider, $thermalStats.Mean, $thermalStats.Max)
    if ($hotspotStats.Count -gt 0) { Write-Host ("  Hot Spot       均值 {0,6:N1}℃   峰值 {1,6:N1}℃" -f $hotspotStats.Mean, $hotspotStats.Max) }
    if ($edgeStats.Count -gt 0) { Write-Host ("  Edge           均值 {0,6:N1}℃   峰值 {1,6:N1}℃" -f $edgeStats.Mean, $edgeStats.Max) }
    if ($cpuPowerStats.Count -gt 0) { Write-Host ("  CPU 封装功耗   均值 {0,6:N1} W  峰值 {1,6:N1} W" -f $cpuPowerStats.Mean, $cpuPowerStats.Max) }
    if ($gpuPowerStats.Count -gt 0) { Write-Host ("  GPU 功耗       均值 {0,6:N1} W  峰值 {1,6:N1} W" -f $gpuPowerStats.Mean, $gpuPowerStats.Max) }
} else { Write-Host ("  温度           无读数：{0}" -f $thermalNote) }
Write-Host ""
Write-Host "CSV：$csvPath"
Write-Host "汇总：$summaryPath"






