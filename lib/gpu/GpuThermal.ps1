#Requires -Version 7.0
# GPU 计数器 内部模块：GpuThermal.ps1（V3.29.125 Phase 1，自 Measure-Gpu-Counters.ps1 按职责拆出）。
# 由 Measure-Gpu-Counters.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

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

