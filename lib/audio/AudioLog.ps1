#Requires -Version 7.0
# 音频引擎 内部模块：AudioLog.ps1（V3.29.125 Phase 1，自 Compress-Audio.ps1 按职责拆出）。
# 由 Compress-Audio.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Write-Event {
    param([string]$Event, [string]$File, [hashtable]$Extra = @{})
    $o = [ordered]@{
        timestampUtc = (Get-Date).ToUniversalTime().ToString('o')
        level = 'info'
        event = $Event
        file = $File
    }
    foreach ($k in $Extra.Keys) { $o.$k = $Extra[$k] }
    ($o | ConvertTo-Json -Compress) | Add-Content -LiteralPath $script:EventsPath -Encoding utf8
}

function Write-QueueProgress {
    param([string]$Stage, [double]$Percent, [hashtable]$Extra = @{})
    if (-not ($script:QueueActive -and $QueueProgressPath -and $script:QueueProgressOk)) { return }
    $o = [ordered]@{
        schemaVersion = $script:QueueContractSchemaVersion; engine = $script:QueueEngineName
        stage = $Stage; percent = [math]::Round($Percent, 2)
        fps = $null; speed = $null; etaSeconds = $null; encoder = $null
        sourceBytes = $null; outputBytes = $null
        timestampUtc = (Get-Date).ToUniversalTime().ToString('o'); jobId = $QueueJobId
    }
    foreach ($k in $Extra.Keys) { $o.$k = $Extra[$k] }
    try {
        [IO.File]::AppendAllText($QueueProgressPath, (($o | ConvertTo-Json -Compress) + "`n"), [Text.UTF8Encoding]::new($false))
    } catch {
        # 报告失败不能拖垮编码：记一条警告后降级为不再写（Review Focus #4）
        $script:QueueProgressOk = $false
        Write-Event -Event 'queue-progress-write-failed' -File '' -Extra @{ level = 'warn'; reason = $_.Exception.Message }
    }
}

function Get-QueueFileResults {
    # 逐文件结果（V3.25.0）：队列把多个文件合成一次运行时，批次级 status 说不清每个文件的结局。
    return @($rows | ForEach-Object {
        [ordered]@{
            path = [string]$_.FullPath
            status = [string]$_.Status
            output = [string]$_.OutputPath
            skipReason = [string]$_.Reason
            validationLevel = [string]$_.ValidationLevel
        }
    })
}

function Write-QueueResult {
    param([int]$ExitCode, [string]$Status, [string]$Output, [string]$SkipReason = '', [string]$ManifestPath = '', [string]$ValidationLevel = '', [object[]]$Files = $null)
    if (-not ($script:QueueActive -and $QueueResultPath)) { return }
    $o = [ordered]@{
        schemaVersion = $script:QueueContractSchemaVersion; engine = $script:QueueEngineName
        exitCode = $ExitCode; status = $Status; output = $Output; skipReason = $SkipReason
        manifestPath = $ManifestPath; validationLevel = $ValidationLevel; jobId = $QueueJobId; runId = $script:RunId
    }
    if ($null -ne $Files) { $o['files'] = @($Files) }
    try {
        $tmp = $QueueResultPath + '.tmp'
        [IO.File]::WriteAllText($tmp, ($o | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
        Move-Item -LiteralPath $tmp -Destination $QueueResultPath -Force
    } catch {
        # 退出码必须反映真实处理结果，不因报告写失败变成 FAILED（Review Focus #4）
        Write-Event -Event 'queue-result-write-failed' -File '' -Extra @{ level = 'warn'; reason = $_.Exception.Message }
    }
}

