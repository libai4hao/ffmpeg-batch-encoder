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

    Thermal fields are read from an external probe command (JSON on stdout) when one is configured;
    otherwise LibreHardwareMonitor's web server is tried. Most machines have neither, in which case
    the thermal columns stay empty — that is expected, not an error.

.PARAMETER DurationSeconds
    How long to sample. Use a value comfortably longer than the encode you want to observe.

.PARAMETER IntervalSeconds
    Target spacing between samples. Effective spacing is max(this, ~2 s counter query).

.PARAMETER OutputDirectory
    Where the CSV and summary JSON go. Default: .\gpu-samples-<timestamp> next to the current folder.

.PARAMETER ThermalProbeCommand
    Optional executable that prints a JSON object with temperature fields on stdout.

.PARAMETER ThermalJsonField
    Comma/space separated candidate fields, tried in order. Default checks hotspot, edge, gpu, cpu.

.EXAMPLE
    .\Measure-Gpu-Counters.ps1 -DurationSeconds 120 -IntervalSeconds 3

.EXAMPLE
    # 边编码边采样：另开一个窗口跑这一行，然后在主窗口跑 Compress-Video.ps1
    .\Measure-Gpu-Counters.ps1 -DurationSeconds 90 -ThermalProbeCommand 'C:\Tools\hwinfo-read.exe'
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 86400)][int]$DurationSeconds = 30,
    [ValidateRange(1, 60)][int]$IntervalSeconds = 3,
    [string]$OutputDirectory = "",
    [string]$ThermalProbeCommand = "",
    [string[]]$ThermalProbeArguments = @(),
    [string]$ThermalJsonField = "hotspot_c,edge_c,gpu_c,cpu_c",
    [string]$ProcessName = "",
    [switch]$NoThermal
)

$ErrorActionPreference = "Stop"
# Display order only; the aggregation itself is dynamic (see Get-GpuEngineAggregate).
$script:EngineOrder = @("3d", "video", "videodecode", "videoencode", "copy")

function ConvertFrom-GpuEngineInstanceName {
    # Turns "pid_1852_luid_0x00000000_0x0001040a_phys_0_eng_1_engtype_copy" into its parts.
    # Anything that is not a GPU Engine instance (adapter memory rows, other counters) returns $null
    # so the caller can skip it without string surgery of its own.
    [CmdletBinding()]
    param([string]$InstanceName)
    if ([string]::IsNullOrWhiteSpace($InstanceName)) { return $null }
    if ($InstanceName -notmatch 'engtype_([A-Za-z0-9_]+)') { return $null }
    $engType = $Matches[1].ToLowerInvariant()
    # Windows spells the decode/encode engines as "videodecode"/"videoencode"; older builds use
    # "video_decode". Normalising here keeps the aggregation and the CSV columns stable.
    $engType = $engType -replace '_', ''
    $pidValue = 0
    if ($InstanceName -match 'pid_(\d+)') { $pidValue = [int]$Matches[1] }
    return [pscustomobject]@{ Pid = $pidValue; EngType = $engType; Instance = $InstanceName }
}


function Get-GpuEngineAggregate {
    # Sums utilisation per engine type across every process/physical-engine instance, and picks up
    # the adapter's dedicated memory. Summing per type (instead of averaging) is deliberate: two 3D
    # instances at 10% mean the 3D engine was busy 20% of the sample window, which is what a reader
    # comparing "GPU encoding" with "GPU decoding" wants to see.
    # Engine types are collected dynamically instead of from a fixed list: Windows normally reports
    # 3d / videodecode / videoencode / copy, but AMD's driver on RX 6000 exposes a single "video"
    # engine covering encode *and* decode. A fixed map would silently drop the only signal that
    # matters on this machine into "other" — which is exactly the bug this comment is here to stop.
    [CmdletBinding()]
    param([object[]]$CounterSamples, [int[]]$ProcessIds = @())
    $engine = @{}
    $memoryBytes = 0.0
    $engineSeen = 0
    $memorySeen = $false
    $pidFilter = @($ProcessIds | Where-Object { $_ -gt 0 })
    foreach ($sample in @($CounterSamples)) {
        if ($null -eq $sample) { continue }
        $path = [string]$sample.Path
        $instance = [string]$sample.InstanceName
        $value = 0.0
        try { $value = [double]$sample.CookedValue } catch { continue }
        if ($path -match 'Adapter Memory') {
            if ($value -gt $memoryBytes) { $memoryBytes = $value }
            $memorySeen = $true
            continue
        }
        $parsed = ConvertFrom-GpuEngineInstanceName -InstanceName $instance
        if ($null -eq $parsed) { continue }
        if ($pidFilter.Count -gt 0 -and ($pidFilter -notcontains $parsed.Pid)) { continue }
        $engineSeen++
        if (-not $engine.ContainsKey($parsed.EngType)) { $engine[$parsed.EngType] = 0.0 }
        $engine[$parsed.EngType] += $value
    }
    $total = 0.0
    foreach ($key in $engine.Keys) { $total += [double]$engine[$key] }
    return [pscustomobject]@{
        Engine        = $engine
        Total         = [math]::Round($total, 3)
        MemoryBytes   = [double]$memoryBytes
        EngineSeen    = $engineSeen
        MemorySeen    = $memorySeen
        Available     = ($engineSeen -gt 0)
    }
}


function Get-GpuSampleStatistics {
    # Mean / p95 / max over the collected samples. p95 uses nearest-rank so a single spike still
    # shows up as the max rather than being smoothed away.
    [CmdletBinding()]
    param([double[]]$Values)
    $clean = @($Values | Where-Object { $null -ne $_ -and -not [double]::IsNaN($_) } | Sort-Object)
    if ($clean.Count -eq 0) { return [pscustomobject]@{ Count = 0; Mean = $null; P95 = $null; Max = $null } }
    $sum = 0.0
    foreach ($v in $clean) { $sum += $v }
    $rank = [int][math]::Ceiling($clean.Count * 0.95) - 1
    if ($rank -lt 0) { $rank = 0 }
    if ($rank -ge $clean.Count) { $rank = $clean.Count - 1 }
    return [pscustomobject]@{
        Count = $clean.Count
        Mean  = [math]::Round($sum / $clean.Count, 2)
        P95   = [math]::Round([double]$clean[$rank], 2)
        Max   = [math]::Round([double]$clean[-1], 2)
    }
}


function Get-GpuThermalSample {
    # Same two sources as the video pipeline's guard: an external probe that prints JSON, then LHM's
    # web server. Returns $null when neither answers, because most machines run without either.
    [CmdletBinding()]
    param([string]$ProbeCommand, [string[]]$ProbeArguments, [string]$Fields)
    if (-not [string]::IsNullOrWhiteSpace($ProbeCommand)) {
        try {
            $raw = & $ProbeCommand @ProbeArguments 2>$null
            $json = (@($raw) -join "`n").Trim()
            if ($json) {
                $parsed = $json | ConvertFrom-Json
                $candidates = @($Fields -split '[,;\s]+' | Where-Object { $_ })
                if ($candidates.Count -eq 0) { $candidates = @("hotspot_c", "edge_c", "gpu_c", "cpu_c") }
                foreach ($field in $candidates) {
                    $node = $parsed
                    $found = $true
                    foreach ($part in ($field -split '\.')) {
                        if ($null -ne $node -and $node.PSObject.Properties.Name -contains $part) { $node = $node.$part } else { $found = $false; break }
                    }
                    if ($found -and $null -ne $node) {
                        $value = 0.0
                        if ([double]::TryParse([string]$node, [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$value)) {
                            return [pscustomobject]@{ Celsius = $value; Source = "probe:$field" }
                        }
                    }
                }
            }
        } catch { }
    }
    try {
        $tree = Invoke-RestMethod -Uri "http://127.0.0.1:8085/data.json" -TimeoutSec 3 -ErrorAction Stop
        $stack = New-Object System.Collections.Generic.Stack[object]
        $stack.Push($tree)
        while ($stack.Count -gt 0) {
            $node = $stack.Pop()
            if ($null -eq $node) { continue }
            $text = [string]$node.Text
            if ($text -match '(Hot Spot|GPU Core|Core \(Tjmax\)|CPU Package)') {
                $valueText = ([string]$node.Value) -replace '[^0-9\.]', ''
                $value = 0.0
                if ([double]::TryParse($valueText, [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$value)) {
                    return [pscustomobject]@{ Celsius = $value; Source = "lhm:$text" }
                }
            }
            foreach ($child in @($node.Children)) { if ($null -ne $child) { $stack.Push($child) } }
        }
    } catch { }
    return $null
}


if ([string]::IsNullOrWhiteSpace($OutputDirectory)) {
    $OutputDirectory = Join-Path (Get-Location).Path ("gpu-samples-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
}
if (-not (Test-Path -LiteralPath $OutputDirectory)) { New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null }
$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$csvPath = Join-Path $OutputDirectory "gpu-samples-$stamp.csv"
$summaryPath = Join-Path $OutputDirectory "gpu-summary-$stamp.json"

$culture = [Globalization.CultureInfo]::InvariantCulture
$columns = @("Timestamp", "ProcessMatched", "Engine3D", "EngineVideo", "EngineVideoDecode", "EngineVideoEncode", "EngineCopy", "EngineOther", "EngineTotal", "GpuMemDedicatedMB", "ThermalC", "ThermalSource", "SampleSeconds")
# "EngineVideo" is the generic video engine some drivers report instead of separate decode/encode
# engines (AMD on RX 6000 does exactly that), so it must not be folded into "Other".
$knownColumns = @{ "3d" = "Engine3D"; "video" = "EngineVideo"; "videodecode" = "EngineVideoDecode"; "videoencode" = "EngineVideoEncode"; "copy" = "EngineCopy" }
$script:EngineTypesSeenCache = @{}
$writer = New-Object System.IO.StreamWriter($csvPath, $false, (New-Object System.Text.UTF8Encoding($false)))
$rows = New-Object System.Collections.Generic.List[object]
$thermalNote = "未配置探针且 LHM 无响应（预期行为）"
$unmatchedSamples = 0
$engineSeenAny = $false
try {
    $writer.WriteLine(($columns -join ","))
    $started = [Diagnostics.Stopwatch]::StartNew()
    $thermalTried = $false
    while ($started.Elapsed.TotalSeconds -lt $DurationSeconds) {
        $sampleWatch = [Diagnostics.Stopwatch]::StartNew()
        $aggregate = $null
        $processIds = @()
        $processMatched = $true
        if (-not [string]::IsNullOrWhiteSpace($ProcessName)) {
            try { $processIds = @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue | ForEach-Object { $_.Id }) } catch { $processIds = @() }
            # With -ProcessName, an unmatched sample must not fall back to whole-GPU numbers: the
            # desktop compositor alone shows 5-10% 3D and would be misread as the encoder's own load.
            $processMatched = $processIds.Count -gt 0
        }
        if ($processMatched) {
            # Get-Counter intermittently throws "the data in one of the samples is not valid" when an
            # instance disappears between enumeration and read (an encoder process exiting mid-query).
            # One retry is enough; a still-failing sample is recorded as a gap instead of aborting.
            for ($attempt = 1; $attempt -le 2; $attempt++) {
                try {
                    $counter = Get-Counter -Counter @('\GPU Engine(*)\Utilization Percentage', '\GPU Adapter Memory(*)\Dedicated Usage') -MaxSamples 1 -ErrorAction Stop
                    $aggregate = Get-GpuEngineAggregate -CounterSamples @($counter.CounterSamples) -ProcessIds $processIds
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
        if (-not $NoThermal) {
            $thermalTried = $true
            $thermal = Get-GpuThermalSample -ProbeCommand $ThermalProbeCommand -ProbeArguments $ThermalProbeArguments -Fields $ThermalJsonField
        }
        $sampleWatch.Stop()
        $engineValues = @{}
        foreach ($type in @($aggregate.Engine.Keys)) { $engineValues[$type] = [math]::Round([double]$aggregate.Engine[$type], 2) }
        $other = 0.0
        foreach ($type in @($engineValues.Keys)) { if (-not $knownColumns.ContainsKey($type)) { $other += [double]$engineValues[$type] } }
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
            ThermalC           = if ($thermal) { [math]::Round([double]$thermal.Celsius, 1) } else { "" }
            ThermalSource      = if ($thermal) { [string]$thermal.Source } else { "" }
            SampleSeconds      = [math]::Round($sampleWatch.Elapsed.TotalSeconds, 2)
        }
        $rows.Add($row)
        $writer.WriteLine((@($row.Timestamp, $row.ProcessMatched, $row.Engine3D, $row.EngineVideo, $row.EngineVideoDecode, $row.EngineVideoEncode, $row.EngineCopy, $row.EngineOther, $row.EngineTotal, $row.GpuMemDedicatedMB, $row.ThermalC, $row.ThermalSource, $row.SampleSeconds) -join ","))
        $writer.Flush()
        $remaining = $IntervalSeconds - $sampleWatch.Elapsed.TotalSeconds
        if ($remaining -gt 0) { Start-Sleep -Milliseconds ([int]($remaining * 1000)) }
    }
    $started.Stop()
} finally {
    $writer.Dispose()
}

# Statistics only cover rows that actually carried GPU work: with -ProcessName the projector is idle
# before ffmpeg spawns and after it exits, and even mid-run the first Get-Counter read of a short clip
# can come back empty. Averaging those zero rows would report an encoder that never used the GPU.
$activeRows = @($rows | Where-Object { [double]$_.EngineTotal -gt 0 })
$statRows = if ($activeRows.Count -gt 0) { $activeRows } else { $rows }
$engineStats = [ordered]@{}
foreach ($type in @($script:EngineTypesSeenCache.Keys | Sort-Object)) {
    if (-not $knownColumns.ContainsKey($type)) { continue }
    $column = $knownColumns[$type]
    $engineStats[$type] = Get-GpuSampleStatistics -Values @($statRows | ForEach-Object { [double]$_.$column })
}
$memoryStats = Get-GpuSampleStatistics -Values @($statRows | ForEach-Object { [double]$_.GpuMemDedicatedMB })
$thermalStats = Get-GpuSampleStatistics -Values @($statRows | Where-Object { $_.ThermalC -ne "" } | ForEach-Object { [double]$_.ThermalC })
if ($thermalTried -and $thermalStats.Count -eq 0) { $thermalNote = "已尝试探针/LHM，均无读数" }

$summary = [ordered]@{
    sampledAt          = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    durationSeconds    = [math]::Round($started.Elapsed.TotalSeconds, 1)
    requestedDuration  = $DurationSeconds
    intervalSeconds    = $IntervalSeconds
    sampleCount        = $rows.Count
    matchedSampleCount = @($rows | Where-Object { $_.ProcessMatched -eq 1 }).Count
    activeSampleCount  = $activeRows.Count
    statisticsOverRows = if ($activeRows.Count -gt 0) { "active" } else { "all" }
    unmatchedSamples   = $unmatchedSamples
    processName        = $ProcessName
    engineSamplesSeen  = $engineSeenAny
    countersAvailable  = $engineSeenAny
    engines            = $engineStats
    gpuMemoryMb        = $memoryStats
    thermalC           = $thermalStats
    thermalNote        = $thermalNote
    csv                = $csvPath
    interpretation     = "数值是同一引擎类型下所有实例之和（超 100 = 多引擎/跨进程叠加）。Windows 通常给 3d / videodecode / videoencode / copy 四类：videodecode 明显非 0 才说明解码在 GPU 上，3d 在软解路径上通常是帧上传的开销。AMD RX 6000 这类驱动只报一个 video 引擎，编码与解码合并计数，此时只能看 video 是否被打满，无法区分编解码。启用 -ProcessName ffmpeg 可只看编码进程，排除浏览器/桌面合成的干扰。"
}
[IO.File]::WriteAllText($summaryPath, ($summary | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))

if (-not $engineSeenAny) {
    Write-Warning "没有读到 GPU Engine 计数器（可能没有独显/驱动未暴露计数器）。CSV 与 JSON 已生成，但引擎列为空。"
}
Write-Host ""
Write-Host ("GPU 采样：{0} 个样本 / {1:N1}s，间隔目标 {2}s" -f $rows.Count, $started.Elapsed.TotalSeconds, $IntervalSeconds)
foreach ($key in $script:EngineOrder) {
    if (-not $engineStats.Contains($key)) { continue }
    $s = $engineStats[$key]
    if ($s.Count -gt 0) { Write-Host ("  {0,-14} 均值 {1,6:N2}%   P95 {2,6:N2}%   峰值 {3,6:N2}%" -f $key, $s.Mean, $s.P95, $s.Max) }
}
if ($memoryStats.Count -gt 0) { Write-Host ("  显存(专用)     均值 {0,6:N0} MB  峰值 {1,6:N0} MB" -f $memoryStats.Mean, $memoryStats.Max) }
if ($thermalStats.Count -gt 0) { Write-Host ("  温度           均值 {0,6:N1}℃   峰值 {1,6:N1}℃" -f $thermalStats.Mean, $thermalStats.Max) } else { Write-Host ("  温度           无读数：{0}" -f $thermalNote) }
Write-Host ""
Write-Host "CSV：$csvPath"
Write-Host "汇总：$summaryPath"



