#Requires -Version 7.0
# GPU 计数器 内部模块：GpuStats.ps1（V3.29.125 Phase 1，自 Measure-Gpu-Counters.ps1 按职责拆出）。
# 由 Measure-Gpu-Counters.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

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

