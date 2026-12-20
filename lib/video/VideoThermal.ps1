#Requires -Version 7.0
# 视频引擎内部模块：VideoThermal.ps1（V3.29.124 Phase 1，自 Compress-Video.ps1 按职责拆出）。
# 由 Compress-Video.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Find-LhmTemperature {
    # LibreHardwareMonitor serves its sensor tree as {Text, Value, Children[]}. Temperatures are leaf
    # values formatted like "62.0 °C"; a GPU has both "GPU Core" (edge) and "GPU Hot Spot" (junction),
    # and on a 6650 XT the junction is what actually reaches 100 ℃+, so rank hot spot above core.
    param($Node, [ref]$Best)
    if ($null -eq $Node) { return }
    $text = [string](Get-ObjectField $Node "Text" "")
    $value = [string](Get-ObjectField $Node "Value" "")
    if ($text -and $value -match '(-?\d+(?:\.\d+)?)\s*°C') {
        $celsius = [double]$Matches[1]
        $priority = 0
        if ($text -match '(?i)hot\s*spot|junction') { $priority = 3 }
        elseif ($text -match '(?i)gpu core|tctl|tdie|cpu package') { $priority = 2 }
        elseif ($text -match '(?i)temperature') { $priority = 1 }
        if ($priority -gt 0 -and ($null -eq $Best.Value -or $priority -gt [int]$Best.Value.Priority)) {
            $Best.Value = [pscustomobject]@{ Celsius = $celsius; Source = "lhm:$text"; Priority = $priority }
        }
    }
    foreach ($child in @(Get-ObjectField $Node "Children" @())) { Find-LhmTemperature -Node $child -Best $Best }
}

function Get-HottestTemperatureField {
    # Pure: given one parsed sensor object and a list of candidate field names, return the hottest
    # reading that is actually present ($null when none is). Kept separate from Get-ThermalReading so
    # the selection rule can be unit-tested without launching a probe or waiting on a sensor.
    # Rationale: a probe that prints both cpu_c and hotspot_c is a two-sensor machine, and picking
    # whichever field happens to be named first means a runaway CPU still reads "cool" because the
    # GPU is idle. Missing fields (older probe versions, LHM-style JSON) are skipped rather than
    # treated as zero, so one absent sensor cannot pin the reading at 0 ℃ either.
    param($Parsed, [string[]]$Fields)
    $best = $null
    foreach ($field in $Fields) {
        if ([string]::IsNullOrWhiteSpace($field)) { continue }
        $property = $Parsed.PSObject.Properties[$field.Trim()]
        if ($null -eq $property -or $null -eq $property.Value) { continue }
        $value = Convert-ToInvariantDouble $property.Value -1
        if ($value -le 0) { continue }
        if ($null -eq $best -or $value -gt $best.Celsius) {
            $best = [pscustomobject]@{ Celsius = $value; Field = [string]$field.Trim() }
        }
    }
    return $best
}

function Get-ThermalReading {
    # Two sources, in order of trust: an external probe (on this machine the HWiNFO reader from the
    # recording-to-minutes kit, which proves freshness with a timestamp) and LHM's web server (no
    # timestamp, but it either answers now or it does not). Returns $null when neither answers; the
    # caller decides whether that is fatal, because most machines have neither installed.
    if (-not [string]::IsNullOrWhiteSpace($ThermalProbeCommand)) {
        try {
            $raw = & $ThermalProbeCommand @ThermalProbeArguments 2>$null
            $json = (@($raw) -join "`n").Trim()
            if ($json) {
                $parsed = $json | ConvertFrom-Json
                $fields = @($ThermalJsonField -split '[,;\s]+' | Where-Object { $_ })
                if ($fields.Count -eq 0) { $fields = @("hotspot_c") }
                # Legacy/alternate names are only consulted when the configured list yields nothing,
                # so an explicit choice always wins over the guess.
                $best = Get-HottestTemperatureField -Parsed $parsed -Fields $fields
                if ($null -eq $best) { $best = Get-HottestTemperatureField -Parsed $parsed -Fields @("hotspot_c", "edge_c", "cpu_c", "temperature_c") }
                if ($null -ne $best) { return [pscustomobject]@{ Celsius = $best.Celsius; Source = "probe:$($best.Field)" } }
            }
        } catch { Write-SwallowedException "thermal-probe" $_.Exception.Message }
    }
    try {
        $tree = Invoke-RestMethod -Uri "http://127.0.0.1:8085/data.json" -TimeoutSec 5 -ErrorAction Stop
        $best = [ref]$null
        Find-LhmTemperature -Node $tree -Best $best
        if ($null -ne $best.Value) {
            return [pscustomobject]@{ Celsius = [double]$best.Value.Celsius; Source = [string]$best.Value.Source }
        }
    } catch {
        # Connection refused is the normal case (LHM is not installed), so it is logged once per batch
        # instead of once per file check — a 500-file batch would otherwise bury the real lines.
        if (-not $script:ThermalLhmLogged) {
            Write-SwallowedException "thermal-lhm" $_.Exception.Message
            $script:ThermalLhmLogged = $true
        }
    }
    return $null
}

function Wait-ThermalHeadroom {
    # Called between files, never inside an encode: killing a 40-minute 4K encode halfway wastes the
    # work and leaves no output, while stopping at the next file boundary costs nothing (resume
    # picks the archive up where it stopped). Returns $true to continue, $false to stop the batch.
    param([int]$Index, [int]$Total)
    if ($ThermalMaxC -le 0) { return $true }
    $resumeC = if ($ThermalResumeC -gt 0) { $ThermalResumeC } else { [math]::Max(1, $ThermalMaxC - 8) }
    $reading = Get-ThermalReading
    if ($null -eq $reading) {
        if ($ThermalRequireSensor) {
            Write-Log "温控传感器不可用，且已指定 -ThermalRequireSensor；停止批次（文件 $Index/$Total 之前）" "ERROR" "thermal-sensor-missing-halt" @{ index=$Index; total=$Total; probe=$ThermalProbeCommand }
            return $false
        }
        if (-not $script:ThermalSensorMissingLogged) {
            Write-Log "温控传感器不可用（$ThermalProbeCommand / LHM 127.0.0.1:8085 都没有读数）；本批继续运行但不做温度保护，需要硬保护请加 -ThermalRequireSensor" "WARN" "thermal-sensor-missing" @{ probe=$ThermalProbeCommand }
            $script:ThermalSensorMissingLogged = $true
        }
        return $true
    }
    if ($reading.Celsius -lt $ThermalMaxC) { return $true }
    $script:ThermalPauseCount++
    Write-Log ("温度 {0:N1}℃ 达到暂停阈值 {1}℃，暂停到回落到 {2}℃ 以下（每 {3} 秒采样，最长等 {4} 分钟）| 文件 {5}/{6}" -f $reading.Celsius,$ThermalMaxC,$resumeC,$ThermalPollSeconds,$ThermalMaxWaitMinutes,$Index,$Total) "WARN" "thermal-pause" @{ celsius=$reading.Celsius; threshold=$ThermalMaxC; resumeC=$resumeC; source=$reading.Source; index=$Index; total=$Total } -Key -Tone warn
    # FR-9：等待必须是一条能被队列读到的进度记录，否则前端只能看到"进度不动了"。
    # percent 取文件边界口径（(index-1)/total），不伪造编码进度。
    $boundaryPercent = [math]::Max(0.0, (($Index - 1) / [math]::Max(1, $Total)) * 100.0)
    # 温控是批次级事件：这里写的是传感器来源，不是文件路径，不能占用 source 键
    # （队列按 source 把进度归到单个文件，用它会让这一行匹配不到任何段）。
    $waitData = @{ celsius = [math]::Round($reading.Celsius, 1); threshold = $ThermalMaxC; resumeC = $resumeC; index = $Index; total = $Total; sensorSource = $reading.Source }
    Write-QueueProgress "thermal-wait" $boundaryPercent $waitData
    $deadline = (Get-Date).AddMinutes($ThermalMaxWaitMinutes)
    $lastSampleC = $reading.Celsius
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds $ThermalPollSeconds
        $reading = Get-ThermalReading
        if ($null -eq $reading) { continue }
        if ([math]::Abs($reading.Celsius - $lastSampleC) -ge 0.1) {
            # 温度变了就再写一条：前端拿它刷新"78℃→70℃"，也让"无进度"判定知道我们还在等。
            $lastSampleC = $reading.Celsius
            $waitData["celsius"] = [math]::Round($reading.Celsius, 1)
            Write-QueueProgress "thermal-wait" $boundaryPercent $waitData
        }
        if ($reading.Celsius -le $resumeC) {
            Write-Log ("温度回落到 {0:N1}℃，继续批次" -f $reading.Celsius) "INFO" "thermal-resume" @{ celsius=$reading.Celsius; resumeC=$resumeC; source=$reading.Source; index=$Index; total=$Total } -Key -Tone ok
            Write-QueueProgress "thermal-resume" $boundaryPercent @{ celsius = [math]::Round($reading.Celsius, 1); index = $Index; total = $Total }
            return $true
        }
    }
    Write-Log ("温度在 {0} 分钟内没有回落到 {1}℃（最后读数 {2:N1}℃，来源 {3}）；停止本批次，剩余文件留待下次续跑 | 文件 {4}/{5}" -f $ThermalMaxWaitMinutes,$resumeC,$reading.Celsius,$reading.Source,$Index,$Total) "ERROR" "thermal-halt" @{ celsius=$reading.Celsius; resumeC=$resumeC; source=$reading.Source; waitMinutes=$ThermalMaxWaitMinutes; index=$Index; total=$Total }
    return $false
}

function Initialize-ProcessSuspendSupport {
    # 编码中温控要冻住的是整个 ffmpeg：x265 有线程池，SuspendThread 一条一条挂不干净，
    # ntdll 的 NtSuspendProcess / NtResumeProcess 才是「一次挂起整个进程」的稳定入口。
    # 只在这台机器上真能加载才继续；加载失败就降级成「不做实时保护」，并只告警一次。
    if ($null -ne (Get-Variable -Name SuspendSupportReady -Scope Script -ValueOnly -ErrorAction SilentlyContinue)) { return [bool]$script:SuspendSupportReady }
    try {
        Add-Type -Namespace FbeNative -Name ProcessSuspend -MemberDefinition @'
[DllImport("ntdll.dll")] public static extern int NtSuspendProcess(IntPtr processHandle);
[DllImport("ntdll.dll")] public static extern int NtResumeProcess(IntPtr processHandle);
'@ -ErrorAction Stop
        $script:SuspendSupportReady = $true
    }
    catch {
        $script:SuspendSupportReady = $false
        Write-SwallowedException "thermal-suspend-addtype" $_.Exception.Message
    }
    return [bool]$script:SuspendSupportReady
}

function Set-EncodeProcessSuspended {
    # 返回 $true 只代表 NTSTATUS 0、状态确实切过去了。失败时调用方必须能看出来，
    # 不能记一条「已挂起」然后继续烧 GPU。
    param([Diagnostics.Process]$Process, [bool]$Suspend)
    if ($null -eq $Process) { return $false }
    if (-not (Initialize-ProcessSuspendSupport)) { return $false }
    try {
        $handle = $Process.Handle
        $status = if ($Suspend) { [FbeNative.ProcessSuspend]::NtSuspendProcess($handle) } else { [FbeNative.ProcessSuspend]::NtResumeProcess($handle) }
        if ($status -ne 0) {
            $callName = if ($Suspend) { "NtSuspendProcess" } else { "NtResumeProcess" }
            Write-SwallowedException "thermal-suspend-status" ("{0} 返回 NTSTATUS {1}" -f $callName, $status)
            return $false
        }
        return $true
    }
    catch {
        Write-SwallowedException "thermal-suspend-call" $_.Exception.Message
        return $false
    }
}

function Get-GpuUtilVerdict {
    # 利用率判定的纯函数（V3.29.99）：不读计数器、不碰进程，只回答这一拍算「越线 / 解除 / 保持」。
    # 抽出来是为了能用固定序列测：真显卡上跑不出"连续两拍 95% 再回落"这种剧本。
    #   high  = 本次采样已经连续够次数（Streak 是**之前**的连续次数，含本次判定）
    #   clear = 回落到 MaxPercent - Hysteresis 以下，解除节流
    #   hold  = 中间地带：既没越过阈值够久，也没低到能解除（回差就是为这个地带存在的）
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][double]$Percent,
        [Parameter(Mandatory)][int]$MaxPercent,
        [int]$Hysteresis = 10,
        [int]$Streak = 0,
        [int]$RequiredStreak = 2
    )
    if ($Percent -ge $MaxPercent) {
        if (($Streak + 1) -ge $RequiredStreak) { return 'high' }
        return 'hold'
    }
    if ($Percent -le ($MaxPercent - $Hysteresis)) { return 'clear' }
    return 'hold'
}

function Get-GpuSuspendResumeAction {
    # 恢复失败后的下一步（V3.29.121）。纯函数，理由和上面的判定一样：真机上凑不出
    # "NtResumeProcess 连续失败"的剧本，规则必须能单独验。
    #   exited = 进程已经退出（外部杀掉了）：不必再恢复，也不必重试
    #   retry  = 还没到重试上限：保持"仍在挂起"状态，退避一个间隔再调一次
    #   abort  = 重试到头：进程很可能真的叫不醒，终止本文件并留下诊断——
    #            绝不能清掉挂起状态记成"已恢复"然后干等（那正是复审 P2-2 的问题）
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Failures,
        [int]$MaxAttempts = 5,
        [bool]$ProcessExited = $false
    )
    if ($ProcessExited) { return 'exited' }
    if ($Failures -lt [math]::Max(1, $MaxAttempts)) { return 'retry' }
    return 'abort'
}

function Get-GpuVideoEncodePercent {
    # 本次 ffmpeg 进程在 VideoEncode（AMD 老驱动只有一个合并的 video）引擎上的占用之和。
    # 只算这个进程：同机浏览器放视频、桌面合成也吃 3D，按整卡会把"别人的负载"算到自己头上。
    # 只算编码引擎：解码在 CPU 时 VideoDecode 是空的，三者相加会把更省电的路径误判成过载。
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$ProcessId)
    # V3.29.108：`\GPU Engine(*)` 有几百到近千个实例、实例表随进程起落不断变动，PDH 偶尔会抛
    # "其中一个性能计数器样本中的数据无效"。这类错误是瞬时的，下一拍重采通常就好；以前一次失败
    # 就让这一拍作废（真机节流实测碰到过：整文件的利用率判定直接放弃）。这里就地重试 3 次，
    # 全失败才把最后一次的异常抛给调用方（那边仍然只记账、不中断编码）。
    $counter = $null
    $lastError = $null
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try { $counter = Get-Counter '\GPU Engine(*)\Utilization Percentage' -ErrorAction Stop; break }
        catch {
            $lastError = $_
            if ($attempt -lt 3) { Start-Sleep -Milliseconds 200 }
        }
    }
    if ($null -eq $counter) { throw $lastError }
    $samples = @($counter.CounterSamples)
    # 计数器集读得到、但这个进程一个 GPU 引擎实例都没有（纯 CPU 跑 x265 就是这样）= 占用 0，
    # 不是"读不到"。两者混为一谈的话，每晚跑 CPU 编码都会刷一条假的"读不到计数器"告警。
    if ($samples.Count -eq 0) { return $null }
    $aggregate = Get-GpuEngineAggregate -CounterSamples $samples -ProcessIds @($ProcessId)
    if (-not $aggregate.Available) { return 0.0 }
    $sum = 0.0
    foreach ($key in @($aggregate.Engine.Keys)) {
        if ($key -eq 'videoencode' -or $key -eq 'video') { $sum += [double]$aggregate.Engine[$key] }
    }
    return [math]::Round($sum, 1)
}

function Get-GpuDownshiftUpdate {
    # 降档状态机（V3.29.103），纯函数：不读计数器、不碰文件，只回答"这个文件之后该不该降、降到第几档"。
    # 抽出来的理由和 Get-GpuUtilVerdict 一样——真显卡上凑不出"连续两个文件都越线"的剧本。
    #   HighInFile   = 上一个文件里有没有越线（由计数器差值算出）
    #   Streak       = 截至上一个文件的连续越线文件数
    #   Steps        = 已经降了几档
    # 规则：连续 AfterFiles 个文件都越线 → 降一档（最多 MaxSteps 档），然后把 streak 清零重新数；
    # 任何一个文件没越线 → 立刻清零，不累计。
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][bool]$HighInFile,
        [int]$Streak = 0,
        [int]$Steps = 0,
        [int]$AfterFiles = 2,
        [int]$MaxSteps = 2
    )
    if (-not $HighInFile) {
        return [pscustomobject]@{ Streak = 0; Steps = $Steps; Downshifted = $false }
    }
    $nextStreak = $Streak + 1
    if ($nextStreak -ge $AfterFiles -and $Steps -lt $MaxSteps) {
        return [pscustomobject]@{ Streak = 0; Steps = $Steps + 1; Downshifted = $true }
    }
    if ($nextStreak -ge $AfterFiles) {
        # 已经顶到上限：继续压只会把画质赔进去，如实保持并继续数（上层据此只记日志、不再降）。
        return [pscustomobject]@{ Streak = $nextStreak; Steps = $Steps; Downshifted = $false }
    }
    return [pscustomobject]@{ Streak = $nextStreak; Steps = $Steps; Downshifted = $false }
}

