#Requires -Version 7.0
# 视频引擎内部模块：VideoLog.ps1（V3.29.124 Phase 1，自 Compress-Video.ps1 按职责拆出）。
# 由 Compress-Video.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Write-Log([string]$Message, [string]$Level = "INFO", [string]$Event = "log", [hashtable]$Data = $null, [switch]$Key, [string]$Tone = "") {
    # $Key marks the handful of lines a human actually needs while a batch runs: what was decided,
    # what it produced, what was skipped and why, and the totals. Everything else stays INFO/DEBUG.
    # The ◆ marker is written to the log file too (it is part of the record); color is console-only.
    $now = Get-Date
    $text = if ($Key) { "◆ " + $Message } else { $Message }
    $plain = "{0} [{1}] {2}" -f $now.ToString("yyyy-MM-dd HH:mm:ss.fff"), $Level, $text
    $suppressLogConsole = $false
    try { $suppressLogConsole = [bool](Get-Variable -Name SuppressLogConsole -Scope Script -ValueOnly -ErrorAction Stop) } catch { $suppressLogConsole = $false }
    if (-not $suppressLogConsole) {
        if ($Key -and $script:UseAnsi) {
            $code = if ($Tone -and $script:ToneColor.ContainsKey($Tone)) { $script:ToneColor[$Tone] } else { "97" }
            Write-Host ("{0} [{1}] " -f $now.ToString("yyyy-MM-dd HH:mm:ss.fff"), $Level) -NoNewline
            Write-Host ("$([char]27)[{0}m{1}$([char]27)[0m" -f $code, $text)
        } else {
            Write-Host $plain
        }
    }
    Add-Content -LiteralPath $script:LogFile -Value $plain -Encoding UTF8
    $record = [ordered]@{
        timestamp = $now.ToString("o")
        runId = $script:RunId
        level = $Level
        event = $Event
        message = $Message
        profile = $Profile
        encoder = $Encoder
        outputMode = $OutputMode
        amfQuality = $AmfQuality
        amfQpI = $AmfQpI
        amfQpP = $AmfQpP
        interlacePolicy = $InterlacePolicy
        estimateSampleSeconds = $EstimateSampleSeconds
        skipIfEstimatedGainBelowThreshold = [bool]$SkipIfEstimatedGainBelowThreshold
        estimatedEncodeSeconds = [math]::Round($script:EstimatedEncodeSecondsTotal,1)
        crf = $CRF
        preset = $Preset
    }
    if ($Key) { $record["key"] = $true }
    if ($Data) { foreach ($dataKey in $Data.Keys) { $record[$dataKey] = $Data[$dataKey] } }
    Add-Content -LiteralPath $script:EventsFile -Value ($record | ConvertTo-Json -Compress -Depth 8) -Encoding UTF8
}

function Write-SwallowedException([string]$Context, [string]$Message) {
    # A bare `catch {}` hides cleanup/diagnostic failures. Record them at DEBUG, but never let the
    # recording itself throw out of a catch/finally block (that would abort the remaining cleanup).
    try { Write-Log "已忽略异常（$Context）：$Message" "DEBUG" "swallowed-exception" @{ context=$Context; error=$Message } } catch {}
}

function Write-QueueProgress([string]$Stage, $Percent, [hashtable]$Extra = $null) {
    if (-not ($script:QueueActive -and $script:QueueProgressOk -and -not [string]::IsNullOrEmpty($QueueProgressPath))) { return }
    try {
        $record = [ordered]@{
            schemaVersion = $script:QueueContractSchemaVersion
            engine = $script:QueueEngineName
            stage = $Stage
            # V3.29.101：Percent 可以是 $null——利用率节流的记录发生在编码中，此刻手里没有
            # "本文件编码到几成"的可信数字，硬填 0 会把队列的进度条打回起点。null = 本条不带百分比。
            percent = if ($null -eq $Percent) { $null } else { [math]::Round([math]::Max(0.0, [math]::Min(100.0, [double]$Percent)), 2) }
            fps = $null
            speed = $null
            etaSeconds = $null
            encoder = $null
            sourceBytes = $null
            outputBytes = $null
            timestampUtc = (Get-Date).ToUniversalTime().ToString("o")
            jobId = $QueueJobId
        }
        if ($Extra) { foreach ($key in $Extra.Keys) { $record[$key] = $Extra[$key] } }
        [IO.File]::AppendAllText($QueueProgressPath, (($record | ConvertTo-Json -Compress) + "`n"), ([System.Text.UTF8Encoding]::new($false)))
    } catch {
        $script:QueueProgressOk = $false
        Write-Log "队列进度文件写入失败，后续不再尝试：$QueueProgressPath | $($_.Exception.Message)" "WARN" "queue-progress-write-failed" @{ path=$QueueProgressPath; error=$_.Exception.Message }
    }
}

function Get-QueueFileResults {
    # 逐文件结果（V3.25.0）。队列把多个文件合成一次运行（-InputListPath）时，批次级 exitCode /
    # status 只能说明"这一趟跑得怎么样"，每个文件到底成功、跳过还是失败必须单独给，否则前端
    # 无法把结果映射回每个 Segment。字段与 CSV 报表同源（$script:Rows），不另立口径。
    return @($script:Rows | ForEach-Object {
        [ordered]@{
            path = [string]$_.Source
            status = [string]$_.Status
            output = [string]$_.Output
            skipReason = [string]$_.SkipReason
            validationLevel = [string]$_.ValidationLevel
            # V3.28.0 预检字段：队列要在开跑前回答"谁走 GPU、谁走 CPU、要多久、多大"。
            # 全部来自同一行 CSV，不另立口径；旧读取方按未知键忽略即可。
            plannedEncoder = [string]$_.Encoder
            sourceBytes = [long]$_.SourceBytes
            durationSeconds = [double]$_.DurationSeconds
            pixelFormat = [string]$_.SourcePixelFormat
            resolutionClass = [string]$_.ResolutionClass
        }
    })
}

function Write-QueueResult([int]$ExitCode, [string]$Status, [string]$Output, [string]$SkipReason = "", [string]$ManifestPath = "", [string]$ValidationLevel = "", [hashtable]$Thumbnail = $null, [object[]]$Files = $null) {
    if (-not ($script:QueueActive -and -not [string]::IsNullOrEmpty($QueueResultPath))) { return }
    try {
        $record = [ordered]@{
            schemaVersion = $script:QueueContractSchemaVersion
            engine = $script:QueueEngineName
            exitCode = $ExitCode
            status = $Status
            output = $Output
            skipReason = $SkipReason
            manifestPath = $ManifestPath
            validationLevel = $ValidationLevel
            jobId = $QueueJobId
            runId = $script:RunId
        }
        # 可选字段：V3.24.0 之前的队列结果没有 thumbnail，读取方必须按缺省处理。
        if ($null -ne $Thumbnail) { $record["thumbnail"] = $Thumbnail }
        # 可选字段：V3.25.0 之前的读取方忽略 files；单文件运行也会带（长度 1）。
        if ($null -ne $Files) { $record["files"] = @($Files) }
        $tmp = $QueueResultPath + ".tmp"
        [IO.File]::WriteAllText($tmp, ($record | ConvertTo-Json -Compress), ([System.Text.UTF8Encoding]::new($false)))
        Move-Item -LiteralPath $tmp -Destination $QueueResultPath -Force
    } catch {
        Write-Log "队列结果文件写入失败，退出码仍反映真实结果：$QueueResultPath | $($_.Exception.Message)" "WARN" "queue-result-write-failed" @{ path=$QueueResultPath; error=$_.Exception.Message }
    }
}

function Enter-KeepAwake {
    # Windows idle sleep does not look at CPU load, so an overnight batch on a normal power plan is
    # suspended mid-file and the encode silently dies. ES_SYSTEM_REQUIRED only blocks system sleep
    # (the display may still turn off) and is released when this process exits. Called from the
    # engine rather than the wrapper so every entry point (scheduler, single file, wrapper) is covered.
    try {
        if (-not ("FbeNative.Power" -as [type])) {
            Add-Type -Namespace "FbeNative" -Name "Power" -MemberDefinition '[DllImport("kernel32.dll", SetLastError = true)] public static extern uint SetThreadExecutionState(uint esFlags);'
        }
        # ES_CONTINUOUS (0x80000000) keeps the request in effect until it is explicitly reset;
        # ES_SYSTEM_REQUIRED (0x1) is the "system needs to stay awake" part.
        $requested = [FbeNative.Power]::SetThreadExecutionState([uint32]"0x80000001")
        if ($requested -eq 0) {
            Write-Log "防休眠请求被系统拒绝（SetThreadExecutionState 返回 0）；整夜批次可能被空闲睡眠挂起，建议把电源计划的“睡眠”设为从不" "WARN" "keep-awake-failed" @{}
            return $false
        }
        Write-Log "已请求禁止系统休眠（ES_CONTINUOUS|ES_SYSTEM_REQUIRED），批次结束后恢复" "INFO" "keep-awake-on" @{}
        return $true
    } catch {
        Write-SwallowedException "keep-awake" $_.Exception.Message
        return $false
    }
}

function Exit-KeepAwake([bool]$Active) {
    if (-not $Active) { return }
    # Idempotent: the flag is cleared before restoring so a second call cannot log the restore twice
    # (and a restore attempted after the request already failed stays a no-op).
    $script:KeepAwake = $false
    try {
        [void][FbeNative.Power]::SetThreadExecutionState([uint32]"0x80000000")
        Write-Log "已恢复系统默认休眠策略" "INFO" "keep-awake-off" @{}
    } catch { Write-SwallowedException "keep-awake-restore" $_.Exception.Message }
}

function Save-Report {
    if ($script:Rows.Count -gt $script:SavedRowCount) {
        $pending = New-Object System.Collections.Generic.List[object]
        for ($rowIndex = $script:SavedRowCount; $rowIndex -lt $script:Rows.Count; $rowIndex++) {
            $pending.Add($script:Rows[$rowIndex])
        }
        try {
            if (Test-Path -LiteralPath $script:CsvFile) {
                $pending | Export-Csv -LiteralPath $script:CsvFile -NoTypeInformation -Encoding utf8BOM -Append
            } else {
                $pending | Export-Csv -LiteralPath $script:CsvFile -NoTypeInformation -Encoding utf8BOM
            }
        } catch [System.IO.IOException], [System.UnauthorizedAccessException] {
            # 最常见的是运维把本轮 CSV 拖进 Excel 查看，Excel 会独占句柄。不能因此终止整批：
            # 切到并列的 fallback 文件继续记录，事件里留下两个路径。
            $fallback = "$($script:CsvFile).fallback.csv"
            Write-Log "CSV 写入失败（可能被 Excel 独占打开），本批剩余行改写到 $fallback：$($_.Exception.Message)" "WARN" "csv-write-fallback" @{ csv = $script:CsvFile; fallback = $fallback }
            $script:CsvFile = $fallback
            if (Test-Path -LiteralPath $fallback) {
                $pending | Export-Csv -LiteralPath $fallback -NoTypeInformation -Encoding utf8BOM -Append
            } else {
                $pending | Export-Csv -LiteralPath $fallback -NoTypeInformation -Encoding utf8BOM
            }
        }
        $script:SavedRowCount = $script:Rows.Count
    }
}

