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
    # Layout (HWiNFO.sdk "HWiNFO_SENSORS_SHARED_MEM2", 64-bit, default alignment):
    #   0 DWORD signature 'HWiS' | 4 DWORD version | 8 DWORD revision | 12 pad
    #   16 int64 poll time | 24 sensor offset | 28 sensor bytes | 32 reading offset | 36 reading bytes
    #   sensor  element = 4+4+128+128 = 264 bytes,  reading element = 316 (packed) or 320 (aligned)
    # The reading element size is *derived* instead of assumed: the header only gives the byte count
    # of the section, and getting this wrong shifts every value by a few bytes, which reads as
    # plausible-but-wrong temperatures. Both published layouts are accepted.
    [CmdletBinding()]
    param([byte[]]$Buffer)
    $snapshot = [pscustomobject]@{
        SignatureOk  = $false
        Version      = 0
        Revision     = 0
        ElementSize  = 0
        SensorCount  = 0
        ReadingCount = 0
        Sensors      = @()
        Readings     = @()
        Error        = ""
    }
    if ($null -eq $Buffer -or $Buffer.Length -lt 40) {
        $snapshot.Error = "缓冲区不足 40 字节（共享内存为空？）"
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
    $sensorOffset = [int][BitConverter]::ToUInt32($Buffer, 24)
    $sensorBytes = [int][BitConverter]::ToUInt32($Buffer, 28)
    $readingOffset = [int][BitConverter]::ToUInt32($Buffer, 32)
    $readingBytes = [int][BitConverter]::ToUInt32($Buffer, 36)
    $sensorElement = 264
    if ($sensorBytes -lt 0 -or ($sensorBytes % $sensorElement) -ne 0) {
        $snapshot.Error = "传感器段长度 $sensorBytes 不是 $sensorElement 的整数倍"
        return $snapshot
    }
    $readingElement = 0
    if ($readingBytes -gt 0) {
        foreach ($candidate in @(320, 316)) {
            if (($readingBytes % $candidate) -eq 0) { $readingElement = $candidate; break }
        }
        if ($readingElement -eq 0) {
            $snapshot.Error = "读数段长度 $readingBytes 既不是 316 也不是 320 的整数倍"
            return $snapshot
        }
    }
    $snapshot.ElementSize = $readingElement
    $sensorCount = [int]($sensorBytes / $sensorElement)
    $sensors = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $sensorCount; $i++) {
        $offset = $sensorOffset + $i * $sensorElement
        if ($offset + $sensorElement -gt $Buffer.Length) { break }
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
    # value 偏移跟着元素大小走：末尾固定 4 个 double，单位串紧挨在它们前面。
    $valueOffset = $readingElement - 32
    $unitOffset = $valueOffset - 16
    $readingCount = [int]($readingBytes / $readingElement)
    $readings = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $readingCount; $i++) {
        $offset = $readingOffset + $i * $readingElement
        if ($offset + $readingElement -gt $Buffer.Length) { break }
        $readings.Add([pscustomobject]@{
            Index       = $i
            Type        = [BitConverter]::ToUInt32($Buffer, $offset)
            SensorIndex = [int][BitConverter]::ToUInt32($Buffer, $offset + 4)
            ReadingId   = [BitConverter]::ToUInt32($Buffer, $offset + 8)
            Label       = ConvertFrom-HwInfoLabel -Buffer $Buffer -Offset ($offset + 12) -Length 128
            LabelUser   = ConvertFrom-HwInfoLabel -Buffer $Buffer -Offset ($offset + 140) -Length 128
            Unit        = ConvertFrom-HwInfoLabel -Buffer $Buffer -Offset ($offset + $unitOffset) -Length 16
            Value       = [BitConverter]::ToDouble($Buffer, $offset + $valueOffset)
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
        $session.File = [System.IO.MemoryMappedFiles.MemoryMappedFile]::OpenExisting($Name)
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
        "edge_c" { @{ Pattern = "\bedge\b|边缘"; Unit = "C" } }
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
            if ($unit -notmatch 'C|°') { continue }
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
            if (([string]$result.Fields[$field].Unit) -match 'C|°') { $primary = $result.Fields[$field]; break }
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


if ([string]::IsNullOrWhiteSpace($OutputDirectory)) {
    $OutputDirectory = Join-Path (Get-Location).Path ("gpu-samples-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
}
if (-not (Test-Path -LiteralPath $OutputDirectory)) { New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null }
$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$csvPath = Join-Path $OutputDirectory "gpu-samples-$stamp.csv"
$summaryPath = Join-Path $OutputDirectory "gpu-summary-$stamp.json"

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
        if ($remaining -gt 0) { Start-Sleep -Milliseconds ([int]($remaining * 1000)) }
    }
    $started.Stop()
} finally {
    $writer.Dispose()
    Close-HwInfoSharedMemory -Session $hwInfoSession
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
# Each extra field is summarised on its own rows: a probe that only reports a hotspot must not make
# the CPU power average look like 0 W.
function Get-ThermalColumnStats([string]$Column) {
    return Get-GpuSampleStatistics -Values @($statRows | Where-Object { $_.$Column -ne "" } | ForEach-Object { [double]$_.$Column })
}
$hotspotStats = Get-ThermalColumnStats "ThermalHotspotC"
$edgeStats = Get-ThermalColumnStats "ThermalEdgeC"
$cpuPowerStats = Get-ThermalColumnStats "CpuPowerW"
$gpuPowerStats = Get-ThermalColumnStats "GpuPowerW"
if ($thermalTried -and $thermalStats.Count -eq 0 -and [string]::IsNullOrEmpty($hwInfoInfo.error)) { $thermalNote = "已尝试探针/LHM，均无读数" }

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
    thermalProvider    = $thermalProvider
    thermal            = [ordered]@{
        hotspotC  = $hotspotStats
        edgeC     = $edgeStats
        cpuPowerW = $cpuPowerStats
        gpuPowerW = $gpuPowerStats
    }
    hwInfo             = $hwInfoInfo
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



