#Requires -Version 7.0
# 音频引擎 内部模块：AudioNative.ps1（V3.29.125 Phase 1，自 Compress-Audio.ps1 按职责拆出）。
# 由 Compress-Audio.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Stop-AudioProcessTree {
    # 强杀之后必须有收敛窗口：进程处于不可中断状态时，裸 WaitForExit() 会把调用方一起挂死。
    param([Diagnostics.Process]$Process, [string]$Context)
    if (-not (Stop-NativeProcessTree -Process $Process -SettleMilliseconds 10000 -Context $Context)) {
        throw "进程在强制终止后 10 秒仍未退出（$Context），疑似驱动/内核态阻塞"
    }
}

function Invoke-AudioNative {
    param(
        [string]$FilePath,
        [string[]]$Arguments,
        [int]$TimeoutSeconds = 0,
        [string]$Stage = 'native',
        [switch]$PollCancel
    )
    # stderr 边跑边落盘：被强杀的 ffmpeg 也留下已经产生的错误行，不再因为 ReadToEndAsync 没返回而丢日志。
    $captured = Invoke-CapturedNative -FilePath $FilePath -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds `
        -Stage $Stage -PollCancel:$PollCancel -PollMilliseconds 250 -BelowNormal -DrainMilliseconds 5000
    return [pscustomobject]@{
        ExitCode = $captured.ExitCode
        Output = $captured.Output
        Error = $captured.Error
        TimedOut = $captured.TimedOut
        Cancelled = $captured.Cancelled
        TimeoutSeconds = $TimeoutSeconds
    }
}

