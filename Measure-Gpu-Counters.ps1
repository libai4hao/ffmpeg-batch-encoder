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

function Get-FollowVerdict {
    # Pure decision for the auto-stop loop (V3.29.114): kept separate from Get-Process so the
    # boundary cases (grace window, never-seen, hard ceiling) are testable without real processes.
    # ExitedSeconds < 0 means "the followed process has not been seen to exit yet".
    param(
        [bool]$Armed,
        [bool]$Followed,
        [bool]$Seen,
        [double]$ExitedSeconds = -1,
        [double]$GraceSeconds = 3,
        [double]$LoopSeconds = 0,
        [double]$DurationSeconds = 30
    )
    if (-not $Armed) { return [pscustomobject]@{ Stop = $false; Reason = "not-armed" } }
    if ($Followed) {
        # Still running: -DurationSeconds is the ceiling, never a target.
        if ($LoopSeconds -ge $DurationSeconds) { return [pscustomobject]@{ Stop = $true; Reason = "duration-limit" } }
        return [pscustomobject]@{ Stop = $false; Reason = "running" }
    }
    if (-not $Seen) {
        # Not seen yet: a wrapper usually starts the sampler first, so keep waiting until the ceiling.
        if ($LoopSeconds -ge $DurationSeconds) { return [pscustomobject]@{ Stop = $true; Reason = "never-seen" } }
        return [pscustomobject]@{ Stop = $false; Reason = "waiting" }
    }
    # Seen and now gone: keep sampling through the grace window, then stop.
    if ($ExitedSeconds -gt $GraceSeconds) { return [pscustomobject]@{ Stop = $true; Reason = "process-exited" } }
    return [pscustomobject]@{ Stop = $false; Reason = "exited-grace" }
}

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


function Get-GpuEnginePidFilter {
    # V3.29.118：引擎统计的 PID 过滤只由 -EngineScope 决定，与"跟随谁判存活"彻底解耦。
    # followed：只看跟随进程（单文件直接跟 ffmpeg 时仍是对的）；all：整卡，不按进程过滤。
    # 队列级采样必须用 all——它跟的是队列宿主 PID，编码却发生在 ffmpeg 子进程里。
    [CmdletBinding()]
    param([string]$Scope = "followed", [int[]]$ProcessIds = @())
    if ($Scope -eq "all") { return @() }
    return @($ProcessIds | Where-Object { $_ -gt 0 })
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


function Get-GpuRunStatistics {
    # V3.29.119：引擎占用与设备读数分开取样本集。
    # - 引擎：仍只统计 EngineTotal>0 的活跃行（避免启动/收尾的空行把利用率拉成 0）。
    # - 显存/温度/热点/边缘/功耗：用完整行里"有读数"的样本。编码结束后温度还会继续爬、
    #   显存在引擎暂时空闲时仍可能维持高位；按活跃行过滤会把这类峰值丢掉，汇总就低于 CSV。
    # 返回的是纯对象，测试可以喂合成行验证口径，不必真起 GPU。
    [CmdletBinding()]
    param(
        $Rows = @(),
        $KnownColumns = @{},
        $EngineTypes = @()
    )

    $allRows = @($Rows)
    $activeRows = @($allRows | Where-Object { [double]$_.EngineTotal -gt 0 })
    $engineRows = if ($activeRows.Count -gt 0) { $activeRows } else { $allRows }

    $engineStats = [ordered]@{}
    foreach ($type in @($EngineTypes | Sort-Object)) {
        if (-not $KnownColumns.ContainsKey($type)) { continue }
        $column = $KnownColumns[$type]
        $engineStats[$type] = Get-GpuSampleStatistics -Values @($engineRows | ForEach-Object { [double]$_.$column })
    }

    # 显存为 0 的行多半是计数器查询失败（或核显本就不报专用显存）；有正值就只统计正值行，
    # 全为 0 时退回全部行，至少把"0 MB"如实报出来，而不是空对象。
    $memoryRows = @($allRows | Where-Object { [double]$_.GpuMemDedicatedMB -gt 0 })
    if ($memoryRows.Count -eq 0) { $memoryRows = $allRows }
    $memoryStats = Get-GpuSampleStatistics -Values @($memoryRows | ForEach-Object { [double]$_.GpuMemDedicatedMB })
    $thermalStats = Get-GpuSampleStatistics -Values @($allRows | Where-Object { $_.ThermalC -ne "" } | ForEach-Object { [double]$_.ThermalC })

    # Each extra field is summarised on its own rows: a probe that only reports a hotspot must not make
    # the CPU power average look like 0 W.
    function Get-ColumnStats([string]$Column) {
        return Get-GpuSampleStatistics -Values @($allRows | Where-Object { $_.$Column -ne "" } | ForEach-Object { [double]$_.$Column })
    }

    return [pscustomobject]@{
        Engine              = $engineStats
        Memory              = $memoryStats
        Thermal             = $thermalStats
        Hotspot             = Get-ColumnStats "ThermalHotspotC"
        Edge                = Get-ColumnStats "ThermalEdgeC"
        CpuPower            = Get-ColumnStats "CpuPowerW"
        GpuPower            = Get-ColumnStats "GpuPowerW"
        ActiveSampleCount   = $activeRows.Count
        EngineOverRows      = if ($activeRows.Count -gt 0) { "active" } else { "all" }
        DeviceOverRows      = "all"
    }
}


function Get-GpuRunFileNames {
    # V3.29.119：同一目录、同一秒起两个会话也不能互相覆盖。时间戳精确到毫秒，再拼一个运行标签：
    # 队列传 -SessionId，手工运行没有就生成 8 位随机；文件名与 summary 的 sessionId 一一对应。
    [CmdletBinding()]
    param(
        [string]$OutputDirectory,
        [string]$RunTag = "",
        [datetime]$Now = (Get-Date)
    )
    $stamp = $Now.ToString("yyyyMMdd-HHmmss-fff")
    $tag = ($RunTag -replace '[^A-Za-z0-9_-]', '')
    if ([string]::IsNullOrWhiteSpace($tag)) { $tag = [guid]::NewGuid().ToString('N').Substring(0, 8) }
    return [pscustomobject]@{
        Stamp       = $stamp
        Tag         = $tag
        CsvPath     = Join-Path $OutputDirectory "gpu-samples-$stamp-$tag.csv"
        SummaryPath = Join-Path $OutputDirectory "gpu-summary-$stamp-$tag.json"
    }
}


function ConvertFrom-HwInfoLabel {
    # HWiNFO publishes fixed-width NUL-terminated ANSI labels. ASCII labels (the common case, even on
    # a Chinese Windows) decode without help; anything with a byte >= 0x80 is re-decoded with the
    # system ANSI code page so "CPU 封装功耗" does not come back as mojibake and break label matching.
    [CmdletBinding()]
    param([byte[]]$Buffer, [int]$Offset, [int]$Length)
    if ($null -eq $Buffer -or $Offset -lt 0 -or $Length -le 0 -or $Offset -ge $Buffer.Length) { return "" }
    $end = [math]::Min($Offset + $Length, $Buffer.Length)
    $count = 0
    while (($Offset + $count) -lt $end -and $Buffer[$Offset + $count] -ne 0) { $count++ }
    if ($count -eq 0) { return "" }
    $encoding = [Text.Encoding]::ASCII
    for ($i = 0; $i -lt $count; $i++) {
        if ($Buffer[$Offset + $i] -lt 0x80) { continue }
        try {
            try { [Text.Encoding]::RegisterProvider([Text.CodePagesEncodingProvider]::Instance) } catch { }
            $codePage = [Globalization.CultureInfo]::CurrentCulture.TextInfo.ANSICodePage
            if ($codePage -gt 0) { $encoding = [Text.Encoding]::GetEncoding($codePage) }
        } catch { $encoding = [Text.Encoding]::ASCII }
        break
    }
    return $encoding.GetString($Buffer, $Offset, $count).Trim()
}


function ConvertFrom-HwInfoSensorBuffer {
    # Parses the HWiNFO shared-memory image into sensors + readings. Pure: give it the bytes, it gives
    # back objects, which is what makes the layout testable without HWiNFO running.
    #
    # Header (HWiNFO_SENSORS_SHARED_MEM2, little endian):
    #   0  DWORD   signature 'HWiS' (0x53695748)
    #   4  DWORD   version
    #   8  DWORD   revision
    #   12 int64   poll time
    #   20 DWORD   sensor section offset
    #   24 DWORD   sensor element size      (NOT the section size - see below)
    #   28 DWORD   sensor count
    #   32 DWORD   reading section offset
    #   36 DWORD   reading element size
    #   40 DWORD   reading count
    #   44 DWORD   polling period (ms)
    # Element sizes and counts both come from the header, because they are build-specific: HWiNFO 8.x
    # here publishes 392-byte sensors (8 + 3 x 128 name bytes) and 460-byte readings (12 + 3 x 128 +
    # 16 unit + 32 values). Assuming the textbook 264 / 316 / 320 structs shifts every field and
    # yields numbers that look like temperatures but are garbage.
    # Older builds that store the *section* size in fields 24/36 are still accepted: when the value
    # equals count x the classic element size, it is treated as a section total.
    [CmdletBinding()]
    param([byte[]]$Buffer)
    $snapshot = [pscustomobject]@{
        SignatureOk  = $false
        Version      = 0
        Revision     = 0
        SensorElementSize = 0
        ElementSize  = 0
        ValueOffset  = 0
        SensorCount  = 0
        ReadingCount = 0
        Sensors      = @()
        Readings     = @()
        Error        = ""
    }
    if ($null -eq $Buffer -or $Buffer.Length -lt 48) {
        $snapshot.Error = "缓冲区不足 48 字节（共享内存为空？）"
        return $snapshot
    }
    $signature = [BitConverter]::ToUInt32($Buffer, 0)
    if ($signature -ne 0x53695748) {
        $snapshot.Error = ("签名不符：0x{0:X8}，期望 0x53695748（'HWiS'）" -f $signature)
        return $snapshot
    }
    $snapshot.SignatureOk = $true
    $snapshot.Version = [BitConverter]::ToUInt32($Buffer, 4)
    $snapshot.Revision = [BitConverter]::ToUInt32($Buffer, 8)
    $sensorOffset = [int][BitConverter]::ToUInt32($Buffer, 20)
    $sensorUnit = [int][BitConverter]::ToUInt32($Buffer, 24)
    $sensorCount = [int][BitConverter]::ToUInt32($Buffer, 28)
    $readingOffset = [int][BitConverter]::ToUInt32($Buffer, 32)
    $readingUnit = [int][BitConverter]::ToUInt32($Buffer, 36)
    $readingCount = [int][BitConverter]::ToUInt32($Buffer, 40)
    # 264 = 8 + 2 x 128 (classic sensor struct). If the header field is the whole section, the count
    # times the classic element size matches it exactly; otherwise the field is already per element.
    $sensorElement = 264
    if ($sensorUnit -gt 0 -and -not ($sensorCount -gt 0 -and $sensorUnit -eq ($sensorCount * 264))) { $sensorElement = $sensorUnit }
    if ($sensorElement -lt 264) {
        $snapshot.Error = "传感器元素长度 $sensorElement 小于 264，布局不认识"
        return $snapshot
    }
    $readingElement = 0
    if ($readingUnit -gt 0) {
        $readingElement = $readingUnit
        foreach ($classic in @(316, 320)) {
            if ($readingCount -gt 0 -and $readingUnit -eq ($readingCount * $classic)) { $readingElement = $classic }
        }
        if ($readingElement -lt 300) {
            $snapshot.Error = "读数元素长度 $readingElement 太小，布局不认识"
            return $snapshot
        }
    }
    $snapshot.SensorElementSize = $sensorElement
    $snapshot.ElementSize = $readingElement
    $sensors = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $sensorCount; $i++) {
        $offset = $sensorOffset + $i * $sensorElement
        if ($offset + 264 -gt $Buffer.Length) { break }
        $sensors.Add([pscustomobject]@{
            Index    = $i
            Id       = [BitConverter]::ToUInt32($Buffer, $offset)
            Instance = [BitConverter]::ToUInt32($Buffer, $offset + 4)
            Name     = ConvertFrom-HwInfoLabel -Buffer $Buffer -Offset ($offset + 8) -Length 128
            NameUser = ConvertFrom-HwInfoLabel -Buffer $Buffer -Offset ($offset + 136) -Length 128
        })
    }
    $snapshot.SensorCount = $sensors.Count
    $snapshot.Sensors = $sensors.ToArray()
    if ($readingElement -eq 0) { return $snapshot }
    # 标签与单位的位置在所有已知布局里一致（labelOrig +12、labelUser +140、unit +268）；值区在
    # packed 布局里从 +284 起，在 aligned 布局里要先补 4 字节对齐到 +288。不写死，改用"四元组
    # 自洽"打分：正确的偏移下 Min <= Value <= Max 的读数成片成立，错的偏移下基本为 0。
    $valueOffset = 0
    if (($readingOffset + 284 + 32) -le $Buffer.Length) {
        $valueOffset = 284
        $bestScore = -1
        foreach ($candidate in @(284, 288)) {
            if (($candidate + 32) -gt $readingElement) { continue }
            $score = 0
            for ($i = 0; $i -lt $readingCount; $i++) {
                $base = $readingOffset + $i * $readingElement + $candidate
                if (($base + 32) -gt $Buffer.Length) { break }
                $value = [BitConverter]::ToDouble($Buffer, $base)
                $min = [BitConverter]::ToDouble($Buffer, $base + 8)
                $max = [BitConverter]::ToDouble($Buffer, $base + 16)
                if ([double]::IsNaN($value) -or [double]::IsInfinity($value)) { continue }
                if ([math]::Abs($value) -gt 1000000000) { continue }
                if ([double]::IsNaN($min) -or [double]::IsNaN($max)) { continue }
                if ($min -le $max -and $value -ge $min -and $value -le $max) { $score++ }
            }
            if ($score -gt $bestScore) { $bestScore = $score; $valueOffset = $candidate }
        }
    }
    $snapshot.ValueOffset = $valueOffset
    $readings = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $readingCount; $i++) {
        $offset = $readingOffset + $i * $readingElement
        if ($offset + $readingElement -gt $Buffer.Length) { break }
        $value = $null
        if ($valueOffset -gt 0) { $value = [BitConverter]::ToDouble($Buffer, $offset + $valueOffset) }
        $readings.Add([pscustomobject]@{
            Index       = $i
            Type        = [BitConverter]::ToUInt32($Buffer, $offset)
            SensorIndex = [int][BitConverter]::ToUInt32($Buffer, $offset + 4)
            ReadingId   = [BitConverter]::ToUInt32($Buffer, $offset + 8)
            Label       = ConvertFrom-HwInfoLabel -Buffer $Buffer -Offset ($offset + 12) -Length 128
            LabelUser   = ConvertFrom-HwInfoLabel -Buffer $Buffer -Offset ($offset + 140) -Length 128
            Unit        = ConvertFrom-HwInfoLabel -Buffer $Buffer -Offset ($offset + 268) -Length 16
            Value       = $value
        })
    }
    $snapshot.ReadingCount = $readings.Count
    $snapshot.Readings = $readings.ToArray()
    return $snapshot
}


function Open-HwInfoSharedMemory {
    # Keeps the mapping open for the whole run: HWiNFO rewrites the contents in place, so one view
    # sees every refresh. Failure is normal (not installed, shared memory disabled, or the free
    # edition's 12-hour window expired) and must never abort a sampling run.
    [CmdletBinding()]
    param([string]$Name = "Global\HWiNFO_SENS_SM2")
    $session = [pscustomobject]@{ Name = $Name; Available = $false; File = $null; View = $null; Error = "" }
    try {
        $session.File = [System.IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting($Name, [System.IO.MemoryMappedFiles.MemoryMappedFileRights]::Read)
        $session.View = $session.File.CreateViewAccessor(0, 0, [System.IO.MemoryMappedFiles.MemoryMappedFileAccess]::Read)
        $session.Available = $true
    } catch {
        $inner = $_.Exception.InnerException
        $message = if ($inner) { $inner.Message } else { $_.Exception.Message }
        if ($message -match 'find the specified file|cannot find') {
            $session.Error = "$Name 不存在：HWiNFO 未启动 / 设置里没开共享内存支持 / 免费版启动满 12 小时后自动关闭，重启 HWiNFO 可恢复"
        } else {
            $session.Error = "$Name 打不开：$message"
        }
    }
    return $session
}


function Read-HwInfoSnapshot {
    # One read of the shared memory image. Returns $null when the session is unusable or the buffer
    # is momentarily empty; the caller treats that as "no thermal source" instead of an error.
    [CmdletBinding()]
    param([object]$Session)
    if ($null -eq $Session -or -not $Session.Available -or $null -eq $Session.View) { return $null }
    try {
        $capacity = [int]$Session.View.Capacity
        if ($capacity -lt 40) { return $null }
        $buffer = New-Object byte[] $capacity
        $Session.View.ReadArray(0, $buffer, 0, $capacity) | Out-Null
        return (ConvertFrom-HwInfoSensorBuffer -Buffer $buffer)
    } catch { return $null }
}


function Close-HwInfoSharedMemory {
    [CmdletBinding()]
    param([object]$Session)
    if ($null -eq $Session) { return }
    if ($null -ne $Session.View) { try { $Session.View.Dispose() } catch { } }
    if ($null -ne $Session.File) { try { $Session.File.Dispose() } catch { } }
    $Session.Available = $false
}


function Get-HwInfoThermalField {
    # Maps one sampler field name onto the first HWiNFO reading that fits it. The unit check is what
    # keeps "GPU Power" (W) from being read as a temperature and a temperature from being read as
    # power; the range check drops the 0xFFFFFFFF-style sentinels HWiNFO uses for "no data".
    [CmdletBinding()]
    param([object]$Snapshot, [string]$Field)
    if ($null -eq $Snapshot) { return $null }
    $readings = @($Snapshot.Readings)
    if ($readings.Count -eq 0) { return $null }
    $key = ([string]$Field).ToLowerInvariant()
    $spec = switch ($key) {
        "hotspot_c" { @{ Pattern = "hot ?spot|hotspot|热点"; Unit = "C" } }
        "edge_c" { @{ Pattern = "\bedge\b|^gpu temperature$|边缘"; Unit = "C" } }
        "gpu_c" { @{ Pattern = "gpu (core|die|temperature|junction)|gpu 温度"; Unit = "C" } }
        "cpu_c" { @{ Pattern = "cpu (package|tctl|tdie|die|core max)|cpu 封装"; Unit = "C" } }
        "cpu_power_w" { @{ Pattern = "cpu package power|package power|cpu (ppt|package) power|封装功耗"; Unit = "W" } }
        "gpu_power_w" { @{ Pattern = "gpu power|gpu (asic|board|chip) power|total board power|gpu 功耗"; Unit = "W" } }
        default { $null }
    }
    if ($null -eq $spec) { return $null }
    foreach ($reading in $readings) {
        $label = ([string]$reading.Label).ToLowerInvariant()
        if (-not $label) { continue }
        if ($label -notmatch $spec.Pattern) { continue }
        $unit = [string]$reading.Unit
        if ($spec.Unit -eq "C") {
            # HWiNFO 在中文系统上写的是 ℃（U+2103），既不是 °C 也不是 C，三种都要认。
            if ($unit -notmatch 'C|℃|°') { continue }
        } else {
            if ($unit -notmatch '^W') { continue }
        }
        $value = [double]$reading.Value
        if ([double]::IsNaN($value) -or [double]::IsInfinity($value)) { continue }
        if ($spec.Unit -eq "C" -and ($value -lt -20 -or $value -gt 160)) { continue }
        if ($spec.Unit -eq "W" -and ($value -lt 0 -or $value -gt 2000)) { continue }
        return [pscustomobject]@{ Field = $key; Value = [math]::Round($value, 1); Label = [string]$reading.Label; Unit = $unit; SensorIndex = [int]$reading.SensorIndex }
    }
    return $null
}



function Get-GpuThermalSample {
    # Thermal reading with three possible sources: HWiNFO shared memory, an external JSON probe, and
    # LibreHardwareMonitor's web server — in that order for "auto". HWiNFO leads because it needs no
    # helper process and, on a plain Windows box, is the only one that hands back the GPU hotspot and
    # CPU package power at all.
    # Returns an object even when nothing could be read (Available = $false) so the caller can report
    # *why* the columns are empty instead of printing blanks with no explanation.
    [CmdletBinding()]
    param(
        [string]$ProbeCommand = "",
        [string[]]$ProbeArguments = @(),
        [string]$Fields = "hotspot_c,edge_c,gpu_c,cpu_c",
        [ValidateSet("auto", "hwinfo", "probe", "lhm", "off")][string]$Provider = "auto",
        [object]$HwInfoSession = $null
    )
    $candidates = @($Fields -split '[,;\s]+' | Where-Object { $_ })
    if ($candidates.Count -eq 0) { $candidates = @("hotspot_c", "edge_c", "gpu_c", "cpu_c") }
    $result = [pscustomobject]@{
        Available      = $false
        Celsius        = $null
        Source         = ""
        Provider       = ""
        Fields         = [ordered]@{}
        HwInfoReadings = 0
        Note           = ""
    }
    $sources = if ($Provider -eq "auto") { @("hwinfo", "probe", "lhm") } else { @($Provider) }
    foreach ($source in $sources) {
        if ($source -eq "off") { break }
        if ($source -eq "hwinfo") {
            $snapshot = Read-HwInfoSnapshot -Session $HwInfoSession
            if ($null -eq $snapshot) {
                if ([string]::IsNullOrEmpty($result.Note)) {
                    $result.Note = if ($HwInfoSession -and $HwInfoSession.Error) { [string]$HwInfoSession.Error } else { "HWiNFO 共享内存不可用" }
                }
                continue
            }
            if (-not $snapshot.SignatureOk) {
                if ([string]::IsNullOrEmpty($result.Note)) { $result.Note = "HWiNFO 共享内存：$($snapshot.Error)" }
                continue
            }
            $result.HwInfoReadings = [int]$snapshot.ReadingCount
            foreach ($field in @("hotspot_c", "edge_c", "gpu_c", "cpu_c", "cpu_power_w", "gpu_power_w")) {
                if ($result.Fields.Contains($field)) { continue }
                $hit = Get-HwInfoThermalField -Snapshot $snapshot -Field $field
                if ($hit) { $result.Fields[$field] = $hit }
            }
            if ($result.Fields.Count -gt 0) { $result.Provider = "hwinfo"; break }
            if ([string]::IsNullOrEmpty($result.Note)) { $result.Note = "HWiNFO 可读但没有匹配到温度/功耗标签" }
            continue
        }
        if ($source -eq "probe") {
            if ([string]::IsNullOrWhiteSpace($ProbeCommand)) { continue }
            try {
                $raw = & $ProbeCommand @ProbeArguments 2>$null
                $json = (@($raw) -join "`n").Trim()
                if ($json) {
                    $parsed = $json | ConvertFrom-Json
                    foreach ($field in $candidates) {
                        $node = $parsed
                        $found = $true
                        foreach ($part in ($field -split '\.')) {
                            if ($null -ne $node -and $node.PSObject.Properties.Name -contains $part) { $node = $node.$part } else { $found = $false; break }
                        }
                        if (-not $found -or $null -eq $node) { continue }
                        $value = 0.0
                        if ([double]::TryParse([string]$node, [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$value)) {
                            $result.Fields[$field] = [pscustomobject]@{ Field = $field; Value = [math]::Round($value, 1); Label = "probe:$field"; Unit = "C"; SensorIndex = -1 }
                        }
                    }
                }
            } catch { }
            if ($result.Fields.Count -gt 0) { $result.Provider = "probe"; break }
            continue
        }
        if ($source -eq "lhm") {
            try {
                $tree = Invoke-RestMethod -Uri "http://127.0.0.1:8085/data.json" -TimeoutSec 3 -ErrorAction Stop
                $stack = New-Object System.Collections.Generic.Stack[object]
                $stack.Push($tree)
                while ($stack.Count -gt 0) {
                    $node = $stack.Pop()
                    if ($null -eq $node) { continue }
                    $text = [string]$node.Text
                    if ($text -match '(Hot Spot|GPU Core|GPU Temperature|Core \(Tjmax\)|CPU Package)') {
                        $field = if ($text -match 'Hot Spot') { "hotspot_c" } elseif ($text -match 'GPU') { "gpu_c" } else { "cpu_c" }
                        if (-not $result.Fields.Contains($field)) {
                            $valueText = ([string]$node.Value) -replace '[^0-9\.]', ''
                            $value = 0.0
                            if ([double]::TryParse($valueText, [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$value)) {
                                $result.Fields[$field] = [pscustomobject]@{ Field = $field; Value = [math]::Round($value, 1); Label = "lhm:$text"; Unit = "C"; SensorIndex = -1 }
                            }
                        }
                    }
                    foreach ($child in @($node.Children)) { if ($null -ne $child) { $stack.Push($child) } }
                }
            } catch { }
            if ($result.Fields.Count -gt 0) { $result.Provider = "lhm"; break }
            continue
        }
    }
    $primary = $null
    foreach ($field in $candidates) {
        if ($result.Fields.Contains($field)) { $primary = $result.Fields[$field]; break }
    }
    if ($null -eq $primary) {
        # A power-only source is still useful in the extra columns, so only the primary reading is
        # required to be a temperature.
        foreach ($field in @($result.Fields.Keys)) {
            if (([string]$result.Fields[$field].Unit) -match 'C|℃|°') { $primary = $result.Fields[$field]; break }
        }
    }
    if ($null -eq $primary) {
        if ([string]::IsNullOrEmpty($result.Note)) { $result.Note = "没有可用温度源（HWiNFO 未就绪、无探针、LHM 无响应）" }
        return $result
    }
    $result.Available = $true
    $result.Celsius = [double]$primary.Value
    $result.Source = "$($result.Provider):$($primary.Field)"
    if ([string]::IsNullOrEmpty($result.Note)) { $result.Note = "来源 $($result.Provider)：$($primary.Label)" }
    return $result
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
        if ($remaining -gt 0) { Start-Sleep -Milliseconds ([int]($remaining * 1000)) }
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






