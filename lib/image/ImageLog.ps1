#Requires -Version 7.0
# 图片引擎 内部模块：ImageLog.ps1（V3.29.125 Phase 1，自 Compress-Image.ps1 按职责拆出）。
# 由 Compress-Image.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Write-Log([string]$Message, [string]$Level = "INFO", [string]$Event = "log", [hashtable]$Data = $null) {
    $now = Get-Date
    $line = "{0} [{1}] {2}" -f $now.ToString("yyyy-MM-dd HH:mm:ss.fff"), $Level, $Message
    Write-Host $line
    Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8
    $record = [ordered]@{
        timestamp = $now.ToString("o")
        runId = $script:RunId
        level = $Level
        event = $Event
        message = $Message
        profile = $Profile
        targetFormat = $TargetFormat
        imagePolicyVersion = $script:ImagePolicyVersion
    }
    if ($Data) { foreach ($key in $Data.Keys) { $record[$key] = $Data[$key] } }
    Add-Content -LiteralPath $script:EventsFile -Value ($record | ConvertTo-Json -Compress -Depth 8) -Encoding UTF8
}

function Write-QueueProgress([string]$Stage, [double]$Percent, [hashtable]$Extra = $null) {
    if (-not ($script:QueueActive -and $script:QueueProgressOk -and -not [string]::IsNullOrWhiteSpace($QueueProgressPath))) { return }
    $record = [ordered]@{
        schemaVersion = $script:QueueContractSchemaVersion
        engine      = $script:QueueEngineName
        stage       = $Stage
        percent     = [math]::Round($Percent, 2)
        fps         = $null
        speed       = $null
        etaSeconds  = $null
        encoder     = $null
        sourceBytes = $null
        outputBytes = $null
        timestampUtc = (Get-Date).ToUniversalTime().ToString("o")
        jobId       = $QueueJobId
    }
    if ($Extra) { foreach ($key in $Extra.Keys) { $record[$key] = $Extra[$key] } }
    try {
        [IO.File]::AppendAllText($QueueProgressPath, (($record | ConvertTo-Json -Compress) + "`n"), [Text.UTF8Encoding]::new($false))
    } catch {
        $script:QueueProgressOk = $false
        Write-Log "队列进度写入失败，后续不再上报：$($_.Exception.Message)" "WARN" "queue-progress-write-failed" @{ stage = $Stage; path = $QueueProgressPath }
    }
}

function Get-QueueFileResults {
    # 逐文件结果（V3.26.2）：队列把一个批量段合并成一次 -InputListPath 调用时，批次级
    # status 说不清每张图的结局。字段与 CSV 报表同源（$script:Rows），不另立口径；
    # 状态必须用 Status 而不是 Reason——"跳过"与"失败"只差在这里（与视频/音频同一契约）。
    return @($script:Rows | ForEach-Object {
        # 只有"本次确实发布了"或"复用已有产物"才有可打开的产物路径；
        # SKIPPED_NOT_SMALLER 等行里的 Dest 只是计划落点，文件并不存在，不能当产物报给队列。
        $hasOutput = $_.Status -in @("SUCCESS", "SKIPPED_EXISTS")
        [ordered]@{
            path            = [string]$_.Source
            status          = [string]$_.Status
            output          = if ($hasOutput) { [string]$_.Dest } else { "" }
            skipReason      = [string]$_.Reason
            validationLevel = [string]$_.ValidationLevel
        }
    })
}

function Write-ImageFileDone([object]$Row, [int]$Index, [int]$Total) {
    # V3.27.0：逐文件结局。worker 模式下不传队列四参数，只有父进程会走到这里。
    if (-not $script:QueueActive) { return }
    if ([string]$Row.Reason -eq "队列请求取消") { return }
    $hasOutput = $Row.Status -in @("SUCCESS", "SKIPPED_EXISTS")
    Write-QueueProgress "file-done" 100 @{
        source          = [string]$Row.Source
        index           = [int]$Index
        total           = [int]$Total
        status          = [string]$Row.Status
        skipReason      = [string]$Row.Reason
        output          = if ($hasOutput) { [string]$Row.Dest } else { "" }
        validationLevel = [string]$Row.ValidationLevel
    }
}

function Write-QueueResult([int]$ExitCode, [string]$Status, [string]$Output, [string]$SkipReason = "", [string]$ManifestPath = "", [string]$ValidationLevel = "", [object[]]$Files = $null) {
    if (-not ($script:QueueActive -and -not [string]::IsNullOrWhiteSpace($QueueResultPath))) { return }
    $record = [ordered]@{
        schemaVersion   = $script:QueueContractSchemaVersion
        engine          = $script:QueueEngineName
        exitCode        = $ExitCode
        status          = $Status
        output          = $Output
        skipReason      = $SkipReason
        manifestPath    = $ManifestPath
        validationLevel = $ValidationLevel
        jobId           = $QueueJobId
        runId           = $script:RunId
    }
    # 可选字段：V3.26.1 及更早的读取方忽略 files；单文件运行也会带（长度 1）。
    if ($null -ne $Files) { $record["files"] = @($Files) }
    try {
        $tmp = $QueueResultPath + ".tmp"
        [IO.File]::WriteAllText($tmp, ($record | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
        Move-Item -LiteralPath $tmp -Destination $QueueResultPath -Force
    } catch {
        Write-Log "队列结果写入失败：$($_.Exception.Message)" "WARN" "queue-result-write-failed" @{ path = $QueueResultPath }
    }
}

function Enter-KeepAwake {
    # 与视频侧同一实现：Windows 的空闲睡眠不看 CPU 负载，图片归档批次同样会跑数小时，
    # 无值守的整夜批次会被挂起在某个文件中间。ES_SYSTEM_REQUIRED 只挡睡眠，不挡关屏。
    try {
        if (-not ("FbeNative.Power" -as [type])) {
            Add-Type -Namespace "FbeNative" -Name "Power" -MemberDefinition '[DllImport("kernel32.dll", SetLastError = true)] public static extern uint SetThreadExecutionState(uint esFlags);'
        }
        $requested = [FbeNative.Power]::SetThreadExecutionState([uint32]"0x80000001")
        if ($requested -eq 0) {
            Write-Log "防休眠请求被系统拒绝（SetThreadExecutionState 返回 0）；整夜批次可能被空闲睡眠挂起，建议把电源计划的“睡眠”设为从不" "WARN" "keep-awake-failed" @{}
            return $false
        }
        Write-Log "已请求禁止系统休眠（ES_CONTINUOUS|ES_SYSTEM_REQUIRED），批次结束后恢复" "INFO" "keep-awake-on" @{}
        return $true
    } catch {
        Write-Log "防休眠请求失败（已忽略）：$($_.Exception.Message)" "DEBUG" "swallowed-exception" @{ context = "keep-awake" }
        return $false
    }
}

function Exit-KeepAwake([bool]$Active) {
    if (-not $Active) { return }
    $script:KeepAwake = $false
    try {
        [void][FbeNative.Power]::SetThreadExecutionState([uint32]"0x80000000")
        Write-Log "已恢复系统默认休眠策略" "INFO" "keep-awake-off" @{}
    } catch {
        Write-Log "恢复休眠策略失败（已忽略）：$($_.Exception.Message)" "DEBUG" "swallowed-exception" @{ context = "keep-awake-restore" }
    }
}

