#Requires -Version 7.0
# 公共库 内部模块：CommonProcess.ps1（V3.29.125 Phase 1，自 lib\Fbe.Common.ps1 按职责拆出）。
# 由 lib\Fbe.Common.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Resolve-StageTimeout {
    # 把"配置值"翻译成"本次实际用的秒数"。
    #   -1 = 自动：按媒体时长推导（长视频给长上限，短视频给最小兜底），0 = 明确不限时，>0 = 固定值。
    # 固定短超时会误杀长视频的全解码验证，固定长超时又让短视频卡死后白等——所以默认走自动。
    param(
        [int]$Configured,
        [double]$DurationSeconds,
        [double]$Factor = 1.5,
        [int]$Minimum = 120
    )
    if ($Configured -gt 0) { return $Configured }
    if ($Configured -eq 0) { return 0 }
    if ($DurationSeconds -le 0) { return $Minimum }
    return [int][math]::Ceiling([math]::Max($Minimum, $DurationSeconds * $Factor))
}

function Test-QueueCancelled {
    return ($script:QueueActive -and -not [string]::IsNullOrEmpty($CancelFilePath) -and (Test-Path -LiteralPath $CancelFilePath))
}

function Register-QueueTemp {
    # 登记本次运行创建的临时产物（队列强杀后只删这里登记过的路径）。
    # 不按 *.partial.* 通配清理：xxx.partial.mp4 / xxx.partial.flac 在各引擎里都是合法源文件，通配会误删用户文件。
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    if (-not ($script:QueueActive -and $QueueResultPath -and $QueueJobId)) { return }
    try {
        $dir = Split-Path -Parent $QueueResultPath
        if ([string]::IsNullOrWhiteSpace($dir)) { return }
        $registry = Join-Path $dir ("{0}.temps.txt" -f $QueueJobId)
        [IO.File]::AppendAllText($registry, $Path + "`n", [Text.UTF8Encoding]::new($false))
    } catch {
        # 登记失败只影响"强杀后能不能清理"，不能影响编码本身
    }
}

function Stop-NativeProcessTree {
    # 强杀之后必须有收敛窗口：进程处于不可中断状态（坏盘、休眠的 USB 盘、僵死的网络共享、
    # 被挂起的驱动）时，裸 WaitForExit() 会把调用方一起挂死。
    # 返回 $false 表示 10 秒内没收回，调用方据此改判失败，而不是继续去读 ExitCode。
    param(
        [Diagnostics.Process]$Process,
        [int]$SettleMilliseconds = 10000,
        [string]$Context = 'native'
    )
    if ($null -eq $Process) { return $true }
    try { if ($Process.HasExited) { return $true } } catch { return $true }
    # 已退出时 Kill 会抛异常，先树后单进程两级兜底，都失败也不影响后面的收敛等待。
    try { $Process.Kill($true) } catch { try { $Process.Kill() } catch { } }
    try { return $Process.WaitForExit($SettleMilliseconds) } catch { return $false }
}

function Wait-ProcessExitBounded {
    # 所有等待都必须有天花板。超时后强杀进程树、再给 10 秒收敛窗口；
    # 仍收不回来就返回 $false，由调用方决定怎么记失败。
    # 这里要打日志，所以只有同时定义了 Write-Log 的引擎（视频、图片）调用它；
    # 音频走 Invoke-CapturedNative 的内部强杀 + 自己的 throw 口径。
    param([Diagnostics.Process]$Process, [int]$WaitMilliseconds, [string]$Context, [hashtable]$Data = $null)
    if ($Process.HasExited) { return $true }
    if ($Process.WaitForExit($WaitMilliseconds)) { return $true }
    $eventData = @{ context = $Context; waitMilliseconds = $WaitMilliseconds }
    if ($null -ne $Data) { foreach ($key in $Data.Keys) { $eventData[$key] = $Data[$key] } }
    Write-Log "进程 $WaitMilliseconds 毫秒内未退出，强制终止（$Context）" "WARN" "process-kill-timeout" $eventData
    try { $Process.Kill($true) } catch { try { $Process.Kill() } catch { } }
    if ($Process.WaitForExit(10000)) { return $true }
    Write-Log "强制终止后 10 秒仍未退出（$Context），放弃等待并交回调用方" "ERROR" "process-kill-unreaped" $eventData
    return $false
}

function Invoke-CapturedNative {
    <#
    .SYNOPSIS
        统一的"起进程 → 边跑边落盘 stderr → 超时/取消就杀树"执行器。
    .DESCRIPTION
        V3.29.8 起三个引擎共用这一份实现。以前各自 ReadToEndAsync，把全部标准错误堆在内存里
        等到进程退出：ffmpeg 被强杀时日志是空的，子进程握着继承来的句柄时管道永远读不到末尾。

        现在 stderr 用 CopyToAsync 直接写临时文件，进程退出后再读回给调用方做归因
        （文本内容与以前一致，-FirstErrorLines 之类的口径不变），但：
          - 运行期间不再把整条错误流攒在内存里，也不阻塞在 ReadToEndAsync 上；
          - 进程退出后等排空也有上限（DrainMilliseconds），等不到就用已落盘的部分；
          - 超时/取消的强杀与收敛窗口只有这一处实现。

        返回值：ExitCode / Output / OutputComplete（stdout 是否取全）/ Error / ErrorCapture（file|memory）/
        TimedOut / Cancelled / Killed / KilledSettled / KillReason（timeout|cancel）/ WaitedMilliseconds / Stage。
    #>
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [int]$TimeoutSeconds = 0,
        [switch]$PollCancel,
        [int]$PollMilliseconds = 250,
        [switch]$BelowNormal,
        [int]$DrainMilliseconds = 5000,
        [string]$Stage = 'native'
    )
    # V3.29.141：异步解码校验的 worker 把共享取消标志挂在脚本作用域 VerifyAbortFlag（主进程与其它
    # 引擎没有该变量，解析为 $null 时行为不变）。它和队列取消文件一样在轮询里生效，让 Ctrl+C /
    # 中断收口能通过正常路径杀掉解码子进程树，而不是只释放 Process 对象留下孤儿 ffmpeg。
    $abortFlag = $null
    $abortVar = Get-Variable -Name VerifyAbortFlag -Scope Script -ErrorAction SilentlyContinue
    if ($null -ne $abortVar -and $abortVar.Value -is [System.Collections.IDictionary]) { $abortFlag = $abortVar.Value }
    # 取消在启动前已落地时别白起进程：直接返回 cancelled（Killed=false 表示没有需要清理的子进程）。
    if ($PollCancel -and ((Test-QueueCancelled) -or ($null -ne $abortFlag -and [bool]$abortFlag['CancelRequested']))) {
        return [pscustomobject]@{
            ExitCode = -1; Output = ""; OutputComplete = $true; Error = ""; ErrorCapture = 'file'
            TimedOut = $false; Cancelled = $true; Killed = $false; KilledSettled = $true
            KillReason = 'cancel'; WaitedMilliseconds = 0; Stage = $Stage; TimeoutSeconds = $TimeoutSeconds
        }
    }
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $FilePath
    foreach ($argument in $Arguments) { [void]$psi.ArgumentList.Add([string]$argument) }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    try { $psi.StandardOutputEncoding = [Text.Encoding]::UTF8 } catch { }
    try { $psi.StandardErrorEncoding = [Text.Encoding]::UTF8 } catch { }

    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $psi
    # 文件名带 .partial 并登记进队列的临时产物清单：引擎被强杀（F8 连按两次、掉电、崩溃）时
    # finally 走不到，队列收尾只会删"登记过且文件名含 .partial"的路径
    # （见 EngineRunner.CleanupRegisteredTemps），不登记就是 %TEMP% 里只增不减的垃圾。
    $stderrPath = [IO.Path]::Combine([IO.Path]::GetTempPath(), ("fbe-stderr-{0}-{1}.partial.tmp" -f $PID, [guid]::NewGuid().ToString('N')))
    Register-QueueTemp -Path $stderrPath
    # 手动跑（没有队列收拾）时顺手清一次一天前的同类残留；每个进程只扫一次，别让扫描进热路径。
    if (-not (Get-Variable -Name FbeStderrSwept -Scope Script -ErrorAction SilentlyContinue)) {
        try { Set-Variable -Name FbeStderrSwept -Scope Script -Value $true } catch { }
        try {
            $staleBefore = [DateTime]::UtcNow.AddHours(-24)
            $staleDir = [IO.Path]::GetDirectoryName($stderrPath)
            foreach ($stale in @(Get-ChildItem -LiteralPath $staleDir -Filter 'fbe-stderr-*.partial.tmp' -File -ErrorAction SilentlyContinue)) {
                try {
                    if ($stale.LastWriteTimeUtc -lt $staleBefore -and $stale.FullName -ne $stderrPath) {
                        Remove-Item -LiteralPath $stale.FullName -Force -ErrorAction Stop
                    }
                } catch { }
            }
        } catch { }
    }
    $stderrStream = $null
    $copyTask = $null
    $stdoutTask = $null
    $stderrTask = $null
    # 临时文件只是"边跑边落盘"的载体，不是任务成败的前提：受管环境里 %TEMP% 常被拒写
    # （fbe-queue 自带探针会直接报 UnauthorizedAccessException，队列也因此退化到程序目录）。
    # 打不开就退回 ReadToEndAsync 全量缓存（V3.29.8 之前的行为），绝不让整批文件跟着失败。
    $capture = 'file'
    $timedOut = $false
    $cancelled = $false
    $killed = $false
    $settled = $true
    $startedPid = 0
    try {
        if (-not $process.Start()) { throw "无法启动进程：$FilePath" }
        $startedPid = $process.Id
        if ($null -ne $abortFlag) { try { $abortFlag['ChildPid'] = $startedPid } catch { } }
        if ($BelowNormal) { try { $process.PriorityClass = [Diagnostics.ProcessPriorityClass]::BelowNormal } catch { } }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        try {
            $stderrStream = [IO.File]::Open($stderrPath, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
            $copyTask = $process.StandardError.BaseStream.CopyToAsync($stderrStream)
        } catch {
            if ($null -ne $stderrStream) { try { $stderrStream.Dispose() } catch { } ; $stderrStream = $null }
            $capture = 'memory'
            $stderrTask = $process.StandardError.ReadToEndAsync()
        }

        $watch = [Diagnostics.Stopwatch]::StartNew()
        while (-not $process.HasExited) {
            if ($PollCancel -and ((Test-QueueCancelled) -or ($null -ne $abortFlag -and [bool]$abortFlag['CancelRequested']))) { $cancelled = $true; break }
            # 用内核事件等一个"不超过轮询间隔"的切片，而不是傻睡：进程 10 毫秒就退出时
            # 不该再等满 250 毫秒（图片批次每文件 3~5 次调用，攒起来是好几分钟）。
            $remaining = if ($TimeoutSeconds -gt 0) { $TimeoutSeconds * 1000 - $watch.Elapsed.TotalMilliseconds } else { $PollMilliseconds }
            $slice = [int][Math]::Min($PollMilliseconds, [Math]::Max(0, $remaining))
            if ($slice -le 0) { $timedOut = $true; break }
            if ($process.WaitForExit($slice)) { break }
            if ($TimeoutSeconds -gt 0 -and $watch.Elapsed.TotalSeconds -ge $TimeoutSeconds) { $timedOut = $true; break }
        }
        $waitedMilliseconds = [int]$watch.Elapsed.TotalMilliseconds
        $killReason = $null
        if ($cancelled -or $timedOut) {
            $killed = $true
            $killReason = if ($cancelled) { 'cancel' } else { 'timeout' }
            $settled = Stop-NativeProcessTree -Process $process -SettleMilliseconds 10000 -Context ("{0}-{1}" -f $Stage, $killReason)
        }
        if (-not $process.HasExited) {
            # 已经强杀过还收不回来：读 ExitCode 只会抛一个看不出原因的错误，按失败交回调用方。
            throw ("进程在强制终止后仍未退出：{0}（{1}-{2}），疑似驱动/内核态阻塞" -f $FilePath, $Stage, $killReason)
        }

        # 排空也要有上限：子进程可能继承了句柄，管道迟迟不到末尾时不能把收尾一起挂住。
        # 超时就带着已落盘的内容返回——这正是"边跑边写日志"的意义。
        # 两个流并行等同一个预算，而不是各等一份（串行时病态路径单次要 5+5 秒）。
        $drainTasks = @()
        if ($null -ne $copyTask) { $drainTasks += $copyTask }
        if ($null -ne $stdoutTask) { $drainTasks += $stdoutTask }
        if ($null -ne $stderrTask) { $drainTasks += $stderrTask }
        if ($drainTasks.Count -gt 0) {
            try { [void][Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]$drainTasks, [int]$DrainMilliseconds) } catch { }
        }

        $stdout = ""
        $outputComplete = ($null -eq $stdoutTask)
        if ($null -ne $stdoutTask) {
            $outputComplete = [bool]$stdoutTask.IsCompleted -and (-not $stdoutTask.IsFaulted)
            if ($outputComplete) { try { $stdout = [string]$stdoutTask.GetAwaiter().GetResult() } catch { $outputComplete = $false; $stdout = "" } }
        }

        if ($null -ne $stderrStream) { try { $stderrStream.Dispose() } catch { } ; $stderrStream = $null }

        $stderr = ""
        if ($capture -eq 'file') {
            try {
                if (Test-Path -LiteralPath $stderrPath) { $stderr = [IO.File]::ReadAllText($stderrPath, [Text.Encoding]::UTF8) }
            } catch { }
        } elseif ($null -ne $stderrTask) {
            if ($stderrTask.IsCompleted -and -not $stderrTask.IsFaulted) { try { $stderr = [string]$stderrTask.GetAwaiter().GetResult() } catch { } }
        }

        # 取消可能在轮询切片之间/进程退出后落地：只要请求还在，就按取消返回（取消优先于完成），
        # 避免快速命令刚好在切片外退出时把已请求取消的调用当成正常成功。
        if ($PollCancel -and -not $cancelled -and ((Test-QueueCancelled) -or ($null -ne $abortFlag -and [bool]$abortFlag['CancelRequested']))) {
            $cancelled = $true
            $killReason = 'cancel'
        }
        $exitCode = -1
        try { $exitCode = [int]$process.ExitCode } catch { }
        return [pscustomobject]@{
            ExitCode = $exitCode
            Output = $stdout
            OutputComplete = $outputComplete
            Error = $stderr
            ErrorCapture = $capture
            TimedOut = $timedOut
            Cancelled = $cancelled
            Killed = $killed
            KilledSettled = $settled
            KillReason = $killReason
            WaitedMilliseconds = $waitedMilliseconds
            Stage = $Stage
            TimeoutSeconds = $TimeoutSeconds
        }
    } finally {
        if ($null -ne $abortFlag -and $startedPid -gt 0) { try { if ([int]$abortFlag['ChildPid'] -eq $startedPid) { $abortFlag['ChildPid'] = 0 } } catch { } }
        if ($null -ne $stderrStream) { try { $stderrStream.Dispose() } catch { } }
        try { if (Test-Path -LiteralPath $stderrPath) { Remove-Item -LiteralPath $stderrPath -Force } } catch { }
        $process.Dispose()
    }
}

