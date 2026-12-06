#Requires -Version 7.0
# 三个引擎共用的纯函数与队列小工具。
#
# 用点源（dot-source）而不是 Import-Module 装载：Test-QueueCancelled / Register-QueueTemp 要读引擎自己的
# $script:QueueActive、$QueueResultPath、$CancelFilePath，模块会把函数关进自己的会话状态，
# 点源才会顺着调用方的作用域找到这些变量。
#
# 这里的实现是唯一一份，引擎里不再留副本；AST 抽取型测试也从这里取函数。
# 改任何函数都要重跑 Test-Engine-PathLogic、Test-Hdr-And-Hardware、Test-Thumbnail、
# Test-Queue-Machine-Interface 与 Test-Regression。

function Normalize-FullPath([string]$Path) {
    $full = [IO.Path]::GetFullPath($Path)
    $rootPath = [IO.Path]::GetPathRoot($full)
    if ($full.Length -gt $rootPath.Length) { return $full.TrimEnd('\','/') }
    return $rootPath
}

function Get-CommonAncestorDir([string[]]$Paths) {
    # 列表模式的镜像根：所有条目目录部分的公共前缀；跨卷或不同 UNC 共享（无公共根）返回 $null。
    # 用 [IO.Path] 取卷根再比相对段：手工按分隔符切字符串会丢掉 UNC 前导 \\，
    # 也会把 "D:\a.mkv","D:\b.mkv" 拼成 "D:\D:"；这里让 GetPathRoot 决定什么是"根"。
    if ($null -eq $Paths -or $Paths.Count -eq 0) { return $null }
    $dirs = @(foreach ($path in $Paths) {
        $full = [IO.Path]::GetFullPath($path)
        $dir = [IO.Path]::GetDirectoryName($full)
        if ([string]::IsNullOrEmpty($dir)) { return $null }
        $dir
    })
    if ($dirs.Count -eq 0) { return $null }
    $root = [IO.Path]::GetPathRoot($dirs[0])
    if ([string]::IsNullOrEmpty($root)) { return $null }
    # UNC 的卷根必须是 \\server\share；不同共享的 GetPathRoot 各自成根，这里统一判为跨根。
    if ($root.StartsWith('\\') -and @($root.TrimEnd('\','/') -split '[\\/]' | Where-Object { $_ -ne '' }).Count -lt 2) { return $null }
    foreach ($dir in $dirs) {
        if (-not [string]::Equals([IO.Path]::GetPathRoot($dir), $root, [StringComparison]::OrdinalIgnoreCase)) { return $null }
    }
    $seps = [char[]]@('\','/')
    $common = @($dirs[0].Substring($root.Length).Split($seps, [StringSplitOptions]::RemoveEmptyEntries))
    foreach ($dir in $dirs) {
        $parts = @($dir.Substring($root.Length).Split($seps, [StringSplitOptions]::RemoveEmptyEntries))
        $limit = [math]::Min($common.Count, $parts.Count)
        $keep = 0
        while ($keep -lt $limit -and $common[$keep].Equals($parts[$keep], [StringComparison]::OrdinalIgnoreCase)) { $keep++ }
        if ($keep -eq 0) { $common = @(); break }
        $common = @($common[0..($keep - 1)])
    }
    if ($common.Count -eq 0) { return $root.TrimEnd('\','/') + [IO.Path]::DirectorySeparatorChar }
    return [IO.Path]::Combine($root, ($common -join [IO.Path]::DirectorySeparatorChar))
}

function Get-ObjectField($Object, [string]$Name, $Default = $null) {
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $Default
}

function Format-Clock([double]$Seconds) {
    if ($Seconds -lt 0 -or [double]::IsNaN($Seconds) -or [double]::IsInfinity($Seconds)) { return "--:--:--" }
    $time = [TimeSpan]::FromSeconds($Seconds)
    return ("{0:D2}:{1:D2}:{2:D2}" -f [int][math]::Floor($time.TotalHours),$time.Minutes,$time.Seconds)
}

function Get-StringSha256([string]$Text) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)))).Replace("-","")
    } finally { $sha.Dispose() }
}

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

        返回值：ExitCode / Output / Error / ErrorCapture（file|memory）/ TimedOut / Cancelled / Killed / KilledSettled / Stage。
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
    $stderrPath = [IO.Path]::Combine([IO.Path]::GetTempPath(), ("fbe-stderr-{0}-{1}.tmp" -f $PID, [guid]::NewGuid().ToString('N')))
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
    try {
        if (-not $process.Start()) { throw "无法启动进程：$FilePath" }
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
            if ($PollCancel -and (Test-QueueCancelled)) { $cancelled = $true; break }
            if ($TimeoutSeconds -gt 0 -and $watch.Elapsed.TotalSeconds -ge $TimeoutSeconds) { $timedOut = $true; break }
            Start-Sleep -Milliseconds $PollMilliseconds
        }
        if ($cancelled -or $timedOut) {
            $killed = $true
            $killStage = if ($cancelled) { 'cancel' } else { 'timeout' }
            $settled = Stop-NativeProcessTree -Process $process -SettleMilliseconds 10000 -Context ("{0}-{1}" -f $Stage, $killStage)
        }
        if (-not $process.HasExited) {
            # 已经强杀过还收不回来：读 ExitCode 只会抛一个看不出原因的错误，按失败交回调用方。
            throw "进程在强制终止后仍未退出：$FilePath（$Stage）"
        }

        # 排空也要有上限：子进程可能继承了句柄，管道迟迟不到末尾时不能把收尾一起挂住。
        # 超时就带着已落盘的内容返回——这正是"边跑边写日志"的意义。
        if ($null -ne $copyTask) { try { [void]$copyTask.Wait($DrainMilliseconds) } catch { } }
        $stdout = ""
        if ($null -ne $stdoutTask) {
            try { [void]$stdoutTask.Wait($DrainMilliseconds) } catch { }
            if ($stdoutTask.IsCompleted -and -not $stdoutTask.IsFaulted) { $stdout = [string]$stdoutTask.GetAwaiter().GetResult() }
        }
        if ($null -ne $stderrStream) { try { $stderrStream.Dispose() } catch { } ; $stderrStream = $null }

        $stderr = ""
        if ($capture -eq 'file') {
            try {
                if (Test-Path -LiteralPath $stderrPath) { $stderr = [IO.File]::ReadAllText($stderrPath, [Text.Encoding]::UTF8) }
            } catch { }
        } elseif ($null -ne $stderrTask) {
            try { [void]$stderrTask.Wait($DrainMilliseconds) } catch { }
            if ($stderrTask.IsCompleted -and -not $stderrTask.IsFaulted) { try { $stderr = [string]$stderrTask.GetAwaiter().GetResult() } catch { } }
        }

        $exitCode = -1
        try { $exitCode = [int]$process.ExitCode } catch { }
        return [pscustomobject]@{
            ExitCode = $exitCode
            Output = $stdout
            Error = $stderr
            ErrorCapture = $capture
            TimedOut = $timedOut
            Cancelled = $cancelled
            Killed = $killed
            KilledSettled = $settled
            Stage = $Stage
            TimeoutSeconds = $TimeoutSeconds
        }
    } finally {
        if ($null -ne $stderrStream) { try { $stderrStream.Dispose() } catch { } }
        try { if (Test-Path -LiteralPath $stderrPath) { Remove-Item -LiteralPath $stderrPath -Force } } catch { }
        $process.Dispose()
    }
}
