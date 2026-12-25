#Requires -Version 7.0
# 图片引擎 内部模块：ImageVips.ps1（V3.29.125 Phase 1，自 Compress-Image.ps1 按职责拆出）。
# 由 Compress-Image.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Resolve-VipsTools([string]$ExplicitPath) {
    $candidate = $null
    if (-not [string]::IsNullOrWhiteSpace($ExplicitPath)) {
        if (Test-Path -LiteralPath $ExplicitPath -PathType Container) {
            $candidate = Join-Path $ExplicitPath "vips.exe"
            # V3.29.51：也接受安装根。官方 Windows 包解压出来是 <根>\bin\vips.exe，用户给的
            # 往往是大目录（与 $env:VIPS_HOME 的解析口径一致），不能让这种写法在派发时才炸。
            if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
                $nested = Join-Path $ExplicitPath "bin\vips.exe"
                if (Test-Path -LiteralPath $nested -PathType Leaf) { $candidate = $nested }
            }
        } else {
            $candidate = $ExplicitPath
        }
    } elseif ($env:VIPS_HOME) {
        $candidate = Join-Path $env:VIPS_HOME "bin\vips.exe"
        if (-not (Test-Path -LiteralPath $candidate)) { $candidate = Join-Path $env:VIPS_HOME "vips.exe" }
    } else {
        $command = Get-Command vips.exe -ErrorAction SilentlyContinue
        if ($command) { $candidate = $command.Source }
    }
    if (-not $candidate -or -not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
        throw "找不到 vips.exe。请用 -VipsPath 指定 vips.exe、其所在目录，或安装根（会自动找 <根>\bin\vips.exe）；解压路径与版本要求见 docs/IMAGE-FORMAT-POLICY.md §2。"
    }
    $vips = (Resolve-Path -LiteralPath $candidate).ProviderPath
    $toolDir = Split-Path -Parent $vips
    $header = Join-Path $toolDir "vipsheader.exe"
    if (-not (Test-Path -LiteralPath $header -PathType Leaf)) {
        throw "vipsheader.exe 必须与 vips.exe 同目录，未在 $toolDir 找到。不允许跨目录拼凑两个版本。"
    }
    return [pscustomobject]@{ Vips = $vips; Header = (Resolve-Path -LiteralPath $header).ProviderPath; Dir = $toolDir }
}

function ConvertTo-VipsNativePath([string]$Argument) {
    # libvips 8.18 的 Windows 文件打开不走长路径感知 API，超过 MAX_PATH 的绝对路径会报不存在；
    # 仅对长路径加 \\?\ 前缀（UNC 用 \\?\UNC\），短路径保持原样，避免影响日志与兼容性。
    if ([string]::IsNullOrEmpty($Argument) -or $Argument.StartsWith('\\?\')) { return $Argument }
    if ($Argument -notmatch '^[A-Za-z]:[\\/]' -and -not $Argument.StartsWith('\\')) { return $Argument }
    $normalized = $Argument -replace '/', '\'
    if ($normalized.Length -lt 240) { return $Argument }
    if ($normalized.StartsWith('\\')) { return '\\?\UNC\' + $normalized.Substring(2) }
    return '\\?\' + $normalized
}

function Invoke-VipsNative([string[]]$Arguments, [string]$LogPath, [int]$TimeoutSeconds = 0) {
    # worker 模式强制单线程：并发靠进程数，不靠线程数（多线程只会同时抬高内存与 CPU 争抢）。
    $all = @()
    if ($script:VipsConcurrency -gt 0) { $all += "--vips-concurrency=$($script:VipsConcurrency)" }
    $all += @($Arguments | ForEach-Object { ConvertTo-VipsNativePath $_ })
    # V3.29.8：捕获统一走 lib\Fbe.Common.ps1（Invoke-CapturedNative），stderr 边跑边落盘，
    # 不再用 ReadToEndAsync 把全部标准错误堆在内存里等到进程退出。
    $captured = Invoke-CapturedNative -FilePath $script:Vips -Arguments $all -TimeoutSeconds $TimeoutSeconds -Stage 'vips' -DrainMilliseconds 5000
    if ($captured.Killed) {
        $killContext = if ($captured.KillReason -eq 'cancel') { 'vips-cancel-kill' } else { 'vips-timeout-kill' }
        $killEvent = @{ command = ('vips ' + ($Arguments -join ' ')); waitedMilliseconds = $captured.WaitedMilliseconds; settled = $captured.KilledSettled }
        Write-Log ("进程 {0} 毫秒内未退出，强制终止（{1}）" -f $captured.WaitedMilliseconds, $killContext) "WARN" "process-kill-timeout" $killEvent
        if (-not $captured.KilledSettled) {
            Write-Log ("强制终止后 10 秒仍未退出（{0}），放弃等待并交回调用方" -f $killContext) "ERROR" "process-kill-unreaped" $killEvent
        }
    }
    if (-not $captured.OutputComplete) {
        Write-Log ("stdout 未在排空上限内取全，vips 输出可能不完整（{0}）" -f ('vips ' + ($Arguments -join ' '))) "WARN" "native-stdout-truncated" @{ exitCode = $captured.ExitCode }
    }
    if (-not [string]::IsNullOrWhiteSpace($LogPath)) {
        $header = "`n--- vips " + ($Arguments -join " ") + "`n"
        Add-Content -LiteralPath $LogPath -Value $header -Encoding UTF8
        if (-not [string]::IsNullOrEmpty($captured.Output)) { Add-Content -LiteralPath $LogPath -Value $captured.Output -Encoding UTF8 }
        if (-not [string]::IsNullOrEmpty($captured.Error)) { Add-Content -LiteralPath $LogPath -Value $captured.Error -Encoding UTF8 }
    }
    return [pscustomobject]@{
        ExitCode = $captured.ExitCode
        Output = $captured.Output
        Error = $captured.Error
        TimedOut = $captured.TimedOut
    }
}

function Invoke-VipsHeader([string[]]$Arguments, [int]$TimeoutSeconds = 60) {
    $nativeArguments = @($Arguments | ForEach-Object { ConvertTo-VipsNativePath $_ })
    $captured = Invoke-CapturedNative -FilePath $script:VipsHeader -Arguments $nativeArguments -TimeoutSeconds $TimeoutSeconds -Stage 'vipsheader' -DrainMilliseconds 5000
    if ($captured.Killed) {
        $killContext = if ($captured.KillReason -eq 'cancel') { 'vipsheader-cancel-kill' } else { 'vipsheader-timeout-kill' }
        $killEvent = @{ command = ('vipsheader ' + ($Arguments -join ' ')); waitedMilliseconds = $captured.WaitedMilliseconds; settled = $captured.KilledSettled }
        Write-Log ("进程 {0} 毫秒内未退出，强制终止（{1}）" -f $captured.WaitedMilliseconds, $killContext) "WARN" "process-kill-timeout" $killEvent
        if (-not $captured.KilledSettled) {
            Write-Log ("强制终止后 10 秒仍未退出（{0}），放弃等待并交回调用方" -f $killContext) "ERROR" "process-kill-unreaped" $killEvent
        }
    }
    if (-not $captured.OutputComplete) {
        Write-Log ("stdout 未在排空上限内取全，vipsheader 输出可能不完整（{0}）" -f ('vipsheader ' + ($Arguments -join ' '))) "WARN" "native-stdout-truncated" @{ exitCode = $captured.ExitCode }
    }
    return [pscustomobject]@{
        ExitCode = $captured.ExitCode
        Output = $captured.Output
        Error = $captured.Error
        TimedOut = $captured.TimedOut
    }
}

