#Requires -Version 7.0
# 视频引擎内部模块：VideoEncoder.ps1（V3.29.124 Phase 1，自 Compress-Video.ps1 按职责拆出）。
# 由 Compress-Video.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Invoke-FfmpegWithProgress {
    param(
        [string[]]$Arguments,
        [double]$DurationSeconds,
        [int]$Index,
        [int]$Total,
        [string]$DisplayName,
        [string]$SourcePath = '',
        [string]$StderrLog,
        [switch]$Quiet
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:FFmpeg
    # V3.29.31（复审 D-115）：编码主路径改走 ArgumentList，与探测/校验（lib\Fbe.Common.ps1 的
    # Invoke-CapturedNative）同一条转义路径。以前这里手写 Quote-WindowsArgument 拼 $psi.Arguments，
    # 与另一条路径并存：这个函数一旦漂移，直接就是命令行注入面，而且它全仓无测试。
    # ArgumentList 由 .NET 按 CreateProcess 的规则转义，路径里的引号、结尾反斜杠、& | > 都不用自己处理。
    foreach ($argument in $Arguments) { $psi.ArgumentList.Add([string]$argument) }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    try { $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8 } catch { Write-SwallowedException "pipe-encoding-stdout" $_.Exception.Message }
    try { $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8 } catch { Write-SwallowedException "pipe-encoding-stderr" $_.Exception.Message }


    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $psi
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $lastLog = [Diagnostics.Stopwatch]::StartNew()
    $lastState = @{}
    $exitCode = -1
    $processStarted = $false
    $stderrStream = $null
    $stderrTask = $null
    try {
        # 日志文件要在启动 ffmpeg 之前开好：放在 Start() 之后的话，日志目录不可写或磁盘已满会让一个
        # 刚开始的编码直接失败，而它缺的只是一份诊断日志。开不起来就降级——stderr 仍然必须有人读，
        # 否则管道写满会把 ffmpeg 卡死，所以改成丢进 Stream.Null。
        try {
            $stderrStream = [IO.FileStream]::new($StderrLog, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::Read, 1)
        } catch {
            $stderrStream = $null
            Write-Log "无法创建 ffmpeg stderr 日志，本次编码继续但丢弃 stderr：$StderrLog" "WARN" "ffmpeg-stderr-log-unavailable" @{ source=$DisplayName; index=$Index; total=$Total; reason=$_.Exception.Message }
        }
        # V3.29.96：编码中实时温控的前置检查。要求「没传感器就不许盲跑」时，与其编码到一半才
        # 发现读不到温度，不如在启动前就把这个文件判失败——省下的是一整个文件的 GPU 时间。
        $thermalWatch = $null
        $thermalAborted = $false
        # V3.29.131（复审补充）：-Quiet 是预估采样/启动开销探针这类短命诊断调用，不武装编码中
        # 看门狗——否则每个采样窗都会写一遍 armed 日志，修好采样循环后还会真的去采温度（首个
        # 时间片 NextSampleUtc 已到期）。主编码调用不带 -Quiet，保护不受影响。
        if (-not $Quiet -and $ThermalWatchdog) {
            if ($ThermalMaxC -le 0) {
                throw "已指定 -ThermalWatchdog，但没有给 -ThermalMaxC（阈值 0 等于关闭温控）；实时保护必须有一个明确的暂停阈值。"
            }
            $encodeResumeC = if ($ThermalResumeC -gt 0) { $ThermalResumeC } else { [math]::Max(1, $ThermalMaxC - 8) }
            if ($ThermalRequireSensor) {
                $preReading = Get-ThermalReading
                if ($null -eq $preReading) {
                    Write-Log "编码中温控：传感器不可用，且已指定 -ThermalRequireSensor；本文件不开始编码（不盲跑长任务） | 文件 $Index/$Total" "ERROR" "thermal-encode-sensor-missing-halt" @{ source=$DisplayName; index=$Index; total=$Total; probe=$ThermalProbeCommand }
                    throw "温控：-ThermalWatchdog 与 -ThermalRequireSensor 同时要求硬保护，但读不到温度（$ThermalProbeCommand / LHM 127.0.0.1:8085 都没有读数），本文件不开始编码。"
                }
            }
            $thermalWatch = @{
                ResumeC        = $encodeResumeC
                NextSampleUtc  = [datetime]::UtcNow
                Suspended      = $false
                PausedFromUtc  = $null
                MissingLogged  = $false
                SuspendWarned  = $false
                LastPercent    = 0.0
            }
            Write-Log ("编码中温控已启用：每 {0} 秒采样，≥{1}℃ 挂起、<{2}℃ 恢复，最长挂起 {3} 秒 | 文件 {4}/{5}" -f $ThermalWatchdogPollSeconds,$ThermalMaxC,$encodeResumeC,$ThermalWatchdogMaxPauseSeconds,$Index,$Total) "INFO" "thermal-encode-watchdog-armed" @{ source=$DisplayName; index=$Index; total=$Total; threshold=$ThermalMaxC; resumeC=$encodeResumeC; pollSeconds=$ThermalWatchdogPollSeconds; maxPauseSeconds=$ThermalWatchdogMaxPauseSeconds }
        }
        # V3.29.99：利用率看门狗的状态。与温度那套共用挂起机制，但独立判定、独立计数——
        # 温度挂太久要判失败（散热真出问题），利用率只是节流，不该把文件搞成 FAILED。
        # V3.29.121：恢复失败的重试预算。NtResumeProcess 失败不等于 ffmpeg 已经在跑，
        # 所以失败后保留"仍挂起"状态、隔一段时间再试；超预算才终止本文件。
        $GpuUtilResumeMaxAttempts = 5
        $GpuUtilResumeRetrySeconds = 2
        $gpuWatch = $null
        if (-not $Quiet -and ($GpuUtilObserve -or $GpuUtilWatchdog)) {
            $gpuWatch = @{
                NextSampleUtc = [datetime]::UtcNow.AddSeconds($GpuUtilPollSeconds)
                Stream        = 0
                Throttling    = $false
                ResumeAtUtc   = $null
                ResumeFailures = 0
                LastPercent   = 0.0
                MissingLogged = $false
                SuspendWarned = $false
            }
            Write-Log ("利用率看门狗已启用：每 {0} 秒采样一次 VideoEncode 占用，≥{1}% 判定过载{2}" -f $GpuUtilPollSeconds, $GpuUtilMaxPercent, $(if ($GpuUtilWatchdog) { "，按 停 $GpuUtilDutyOffSeconds 秒 / 跑 $GpuUtilDutyOnSeconds 秒 节流" } else { "，只观测不改编码节奏（-GpuUtilObserve）" })) "INFO" "gpu-util-watchdog-armed" @{ source=$DisplayName; index=$Index; total=$Total; maxPercent=$GpuUtilMaxPercent; pollSeconds=$GpuUtilPollSeconds; watchdog=[bool]$GpuUtilWatchdog; dutyOffSeconds=$GpuUtilDutyOffSeconds; dutyOnSeconds=$GpuUtilDutyOnSeconds }
        }
        if (-not $process.Start()) { throw "无法启动 FFmpeg 进程" }
        # 进程真的起来了才允许在后面判断 HasExited/Kill：前置检查直接抛（温控硬保护、缺少阈值）时
        # 进程从未创建，HasExited 会抛 "No process is associated with this object"。
        $processStarted = $true
        # BelowNormal keeps a multi-hour encode from starving the desktop. x265 already caps its
        # thread pool, so this only lowers the scheduling class; failing to set it is cosmetic.
        try { $process.PriorityClass = [Diagnostics.ProcessPriorityClass]::BelowNormal } catch { Write-SwallowedException "set-ffmpeg-priority" $_.Exception.Message }
        # Stream stderr straight to disk while reading progress from stdout. ReadToEndAsync kept the
        # whole log in memory and only wrote it at process exit, so a hard kill of the pwsh tree
        # (F8 twice) or a power drop threw away the only diagnostic for the file in flight.
        # bufferSize 1 disables FileStream's own buffer: every chunk CopyToAsync hands over is
        # already in the OS file rather than in this process, so killing it cannot lose the log.
        $stderrTask = if ($null -ne $stderrStream) {
            $process.StandardError.BaseStream.CopyToAsync($stderrStream)
        } else {
            $process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
        }
        # Read stdout through a timed async wait instead of a blocking ReadLine: a hung FFmpeg
        # (stalled disk/driver, dead network share) would otherwise block the whole batch forever
        # with no per-file watchdog. The 250 ms wait slice also keeps Ctrl+C/cancel responsive.
        # V3.29.131（复审 P0）：采样与取消按时间片执行，不能只在 Wait 超时（= 这一秒没有新进度行）
        # 时才跑。-stats_period 默认 1 秒、每个进度块又是十余行 key=value，只要任一行在 1 秒内到达
        # Wait(1000) 就返回 true，旧内层 while 一次都不进——稳定出进度的正常编码反而不采样，时序
        # 稍一抖动（或读取耗时几十毫秒）温控、GPU 观测、越线计数与自动降档就全部失效。
        # Note: +faststart relocates the moov atom after the last progress line and emits nothing
        # while rewriting multi-GB outputs, so the stall threshold must cover that silent phase.
        $stallClock = [Diagnostics.Stopwatch]::StartNew()
        $readTask = $process.StandardOutput.ReadLineAsync()
        while ($true) {
            $lineReady = $readTask.Wait(250)
            if (-not $lineReady) {
                if ($StallTimeoutSeconds -gt 0 -and $stallClock.Elapsed.TotalSeconds -ge $StallTimeoutSeconds) {
                    Write-Log "FFmpeg 超过 $StallTimeoutSeconds 秒无进度输出（疑似挂起），终止进程：$DisplayName" "ERROR" "ffmpeg-stalled" @{ source=$DisplayName; index=$Index; total=$Total; stallTimeoutSeconds=$StallTimeoutSeconds; elapsedSeconds=[math]::Round($clock.Elapsed.TotalSeconds,1) }
                    try { $process.Kill($true); [void]$process.WaitForExit(10000) } catch { try { $process.Kill() } catch { Write-SwallowedException "kill-stalled-ffmpeg" $_.Exception.Message } }
                    try { [void]$stderrTask.Wait(5000) } catch { Write-SwallowedException "drain-stalled-stderr" $_.Exception.Message }
                    throw "FFmpeg 超过 $StallTimeoutSeconds 秒没有任何进度输出（疑似挂起），已终止进程。stderr 日志：$StderrLog。可用 -StallTimeoutSeconds 调整阈值（0=关闭）；+faststart 重写大文件期间同样没有进度输出，阈值需覆盖该阶段。"
                }
            }
            # 取消检查每个时间片都做，且不受 -Quiet 影响：预估采样/启动开销探针也是 ffmpeg 调用，
            # 取消后同样要立即停，不能白跑到采样窗结束或等队列 30 秒宽限强杀进程树。
            # （放进编码循环而不是只在文件边界查：2 小时的电影收尾后才停就来不及了。）
            if (Test-QueueCancelled) {
                if (-not $process.HasExited) {
                    Write-Log "队列请求取消，终止正在编码的 ffmpeg：$DisplayName" "WARN" "queue-cancelled-encode" @{ source=$SourcePath; index=$Index; total=$Total } -Key -Tone warn
                    try { $process.Kill($true); [void]$process.WaitForExit(10000) } catch { try { $process.Kill() } catch { Write-SwallowedException "kill-cancelled-ffmpeg" $_.Exception.Message } }
                }
                break
            }
                # V3.29.142（阶段4）：当前文件编码期间轮询上一个文件的异步校验；完成就立即 join/发布。
                # 每个时间片只读一次 AsyncResult.IsCompleted，不阻塞编码读取；PendingOverlap 为空时是空检查。
                if ($null -ne $script:PendingOverlap) {
                    try { [void](Complete-PendingOverlapIfReady) } catch { Write-SwallowedException "overlap-verify-early-publish" $_.Exception.Message }
                }
                # V3.29.96：编码中的实时温控。挂起期间 ffmpeg 不产生任何输出，这是预期行为——
                # 所以挂起状态下每个 tick 都把停摆计时器重置一次，否则 -StallTimeoutSeconds 会把
                # 「温控保护」当成「进程挂死」杀掉，保护反而变成凶手。
                if ($null -ne $thermalWatch -and -not $process.HasExited) {
                    if ([datetime]::UtcNow -ge $thermalWatch.NextSampleUtc) {
                        $thermalWatch.NextSampleUtc = [datetime]::UtcNow.AddSeconds($ThermalWatchdogPollSeconds)
                        $watchReading = Get-ThermalReading
                        if ($null -eq $watchReading) {
                            if (-not $thermalWatch.MissingLogged) {
                                Write-Log "编码中温控读不到温度（$ThermalProbeCommand / LHM 127.0.0.1:8085 都没有读数）；本次编码不做实时保护，编码继续" "WARN" "thermal-encode-sensor-missing" @{ source=$DisplayName; index=$Index; total=$Total }
                                $thermalWatch.MissingLogged = $true
                            }
                        }
                        elseif (-not $thermalWatch.Suspended -and $watchReading.Celsius -ge $ThermalMaxC) {
                            if (Set-EncodeProcessSuspended -Process $process -Suspend $true) {
                                $thermalWatch.Suspended = $true
                                $thermalWatch.PausedFromUtc = [datetime]::UtcNow
                                $script:ThermalEncodePauseCount++
                                Write-Log ("编码中温度 {0:N1}℃ 达到阈值 {1}℃，已挂起 ffmpeg（PID {2}），等回落到 {3}℃ 以下 | 文件 {4}/{5}" -f $watchReading.Celsius,$ThermalMaxC,$process.Id,$thermalWatch.ResumeC,$Index,$Total) "WARN" "thermal-encode-pause" @{ source=$DisplayName; index=$Index; total=$Total; celsius=[math]::Round($watchReading.Celsius,1); threshold=$ThermalMaxC; resumeC=$thermalWatch.ResumeC; sensorSource=$watchReading.Source; pid=$process.Id; percent=[math]::Round([double]$thermalWatch.LastPercent,1) } -Key -Tone warn
                                if ($script:QueueActive -and -not $Quiet) { Write-QueueProgress -Stage "thermal-wait" -Percent ([double]$thermalWatch.LastPercent) -Extra @{ celsius=[math]::Round($watchReading.Celsius,1); threshold=$ThermalMaxC; resumeC=$thermalWatch.ResumeC; scope="encode"; source=$SourcePath; index=$Index; total=$Total } }
                            }
                            elseif (-not $thermalWatch.SuspendWarned) {
                                Write-Log "编码中温控：挂起 ffmpeg 失败（NtSuspendProcess 不可用或被拒绝），本次编码继续跑但不做温度保护" "WARN" "thermal-encode-suspend-failed" @{ source=$DisplayName; index=$Index; total=$Total }
                                $thermalWatch.SuspendWarned = $true
                            }
                        }
                        elseif ($thermalWatch.Suspended -and $watchReading.Celsius -lt $thermalWatch.ResumeC) {
                            $pausedNow = ([datetime]::UtcNow - $thermalWatch.PausedFromUtc).TotalSeconds
                            if (Set-EncodeProcessSuspended -Process $process -Suspend $false) {
                                $thermalWatch.Suspended = $false
                                $thermalWatch.PausedFromUtc = $null
                                Write-Log ("编码中温度回落到 {0:N1}℃，恢复 ffmpeg（挂了 {1:N0} 秒）| 文件 {2}/{3}" -f $watchReading.Celsius,$pausedNow,$Index,$Total) "INFO" "thermal-encode-resume" @{ source=$DisplayName; index=$Index; total=$Total; celsius=[math]::Round($watchReading.Celsius,1); resumeC=$thermalWatch.ResumeC; pausedSeconds=[math]::Round($pausedNow,1); pid=$process.Id } -Key -Tone ok
                                if ($script:QueueActive -and -not $Quiet) { Write-QueueProgress -Stage "thermal-resume" -Percent ([double]$thermalWatch.LastPercent) -Extra @{ celsius=[math]::Round($watchReading.Celsius,1); scope="encode"; pausedSeconds=[math]::Round($pausedNow,1); source=$SourcePath; index=$Index; total=$Total } }
                            }
                            else {
                                Write-Log "编码中温控：恢复 ffmpeg 失败（NtResumeProcess 返回异常），按挂起超时策略处理" "ERROR" "thermal-encode-resume-failed" @{ source=$DisplayName; index=$Index; total=$Total }
                            }
                        }
                    }
                    if ($thermalWatch.Suspended) {
                        $stallClock.Restart()
                        $pausedSeconds = ([datetime]::UtcNow - $thermalWatch.PausedFromUtc).TotalSeconds
                        if ($pausedSeconds -ge $ThermalWatchdogMaxPauseSeconds) {
                            $thermalAborted = $true
                            $thermalPausedSeconds = $pausedSeconds
                            $script:ThermalEncodeAbortCount++
                            Write-Log ("编码中温度持续 ≥{0}℃ 超过 {1} 秒（已挂起 {2:N0} 秒仍不回落），终止本次编码 | 文件 {3}/{4}" -f $ThermalMaxC,$ThermalWatchdogMaxPauseSeconds,$pausedSeconds,$Index,$Total) "ERROR" "thermal-encode-abort" @{ source=$DisplayName; index=$Index; total=$Total; threshold=$ThermalMaxC; maxPauseSeconds=$ThermalWatchdogMaxPauseSeconds; pausedSeconds=[math]::Round($pausedSeconds,1); pid=$process.Id } -Key -Tone warn
                            try { [void](Set-EncodeProcessSuspended -Process $process -Suspend $false) } catch { Write-SwallowedException "thermal-resume-before-abort" $_.Exception.Message }
                            try { $process.Kill($true); [void]$process.WaitForExit(10000) } catch { try { $process.Kill() } catch { Write-SwallowedException "kill-thermal-aborted-ffmpeg" $_.Exception.Message } }
                            break
                        }
                    }
                }
                # V3.29.99：编码中的利用率通道。判定用纯函数 Get-GpuUtilVerdict（越线要连续两拍、
                # 回差 10 个百分点），动作分两种：只观测时只记账；开 -GpuUtilWatchdog 才按占空比挂起。
                # 节流状态也要重置停摆计时器——挂起期间 ffmpeg 不输出进度，否则会被当成挂死杀掉。
                if ($null -ne $gpuWatch -and -not $process.HasExited) {
                    if ($gpuWatch.Throttling) {
                        $stallClock.Restart()
                        if ([datetime]::UtcNow -ge $gpuWatch.ResumeAtUtc) {
                            if (Set-EncodeProcessSuspended -Process $process -Suspend $false) {
                                $gpuWatch.Throttling = $false
                                $gpuWatch.ResumeFailures = 0
                                $gpuWatch.NextSampleUtc = [datetime]::UtcNow.AddSeconds($GpuUtilDutyOnSeconds)
                                if ($script:QueueActive -and -not $Quiet) { Write-QueueProgress -Stage "gpu-util-resume" -Percent $null -Extra @{ util=[math]::Round($gpuWatch.LastPercent,1); source=$SourcePath; index=$Index; total=$Total } }
                                Write-Log ("利用率节流：让 ffmpeg 跑 {0} 秒，之后重新采样（上一拍 {1:N1}%）| 文件 {2}/{3}" -f $GpuUtilDutyOnSeconds,$gpuWatch.LastPercent,$Index,$Total) "INFO" "gpu-util-duty-resume" @{ source=$DisplayName; index=$Index; total=$Total; dutyOnSeconds=$GpuUtilDutyOnSeconds; percent=[math]::Round($gpuWatch.LastPercent,1) }
                            }
                            else {
                                # V3.29.121：恢复失败 ≠ 已经恢复。旧代码在这里直接清掉 Throttling 并记
                                # "放弃节流并继续编码"，可 ffmpeg 很可能还冻着：停摆计时器随即接管，
                                # 无重试；默认看门狗约 600 秒后把它杀掉，关掉看门狗则可能永久卡住（复审 P2-2）。
                                # 现在保留"仍挂起"状态（停摆计时器继续被重置），按预算退避重试；
                                # 超过预算就明确终止本文件并留下诊断，绝不留一个叫不醒的进程等别人处理。
                                $gpuWatch.ResumeFailures++
                                $resumeAction = Get-GpuSuspendResumeAction -Failures $gpuWatch.ResumeFailures -MaxAttempts $GpuUtilResumeMaxAttempts -ProcessExited $process.HasExited
                                if ($resumeAction -eq 'exited') {
                                    $gpuWatch.Throttling = $false
                                    Write-Log ("利用率节流：恢复 ffmpeg 时发现进程已退出（PID {0}），不再重试 | 文件 {1}/{2}" -f $process.Id,$Index,$Total) "WARN" "gpu-util-resume-process-exited" @{ source=$DisplayName; index=$Index; total=$Total; pid=$process.Id }
                                }
                                elseif ($resumeAction -eq 'retry') {
                                    $gpuWatch.ResumeAtUtc = [datetime]::UtcNow.AddSeconds($GpuUtilResumeRetrySeconds)
                                    Write-Log ("利用率节流：恢复 ffmpeg 失败（NtResumeProcess 返回异常），进程可能仍在挂起；第 {0}/{1} 次重试将于 {2} 秒后 | 文件 {3}/{4}" -f $gpuWatch.ResumeFailures,$GpuUtilResumeMaxAttempts,$GpuUtilResumeRetrySeconds,$Index,$Total) "WARN" "gpu-util-resume-retry" @{ source=$DisplayName; index=$Index; total=$Total; attempt=$gpuWatch.ResumeFailures; maxAttempts=$GpuUtilResumeMaxAttempts; retrySeconds=$GpuUtilResumeRetrySeconds; pid=$process.Id }
                                }
                                else {
                                    Write-Log ("利用率节流：恢复 ffmpeg 连续失败 {0} 次（NtResumeProcess 返回异常），进程已无法确认恢复，终止本次编码 | 文件 {1}/{2} | stderr 日志：{3}" -f $gpuWatch.ResumeFailures,$Index,$Total,$StderrLog) "ERROR" "gpu-util-resume-abort" @{ source=$DisplayName; index=$Index; total=$Total; attempts=$gpuWatch.ResumeFailures; pid=$process.Id; stderrLog=$StderrLog } -Key -Tone warn
                                    try { $process.Kill($true); [void]$process.WaitForExit(10000) } catch { try { $process.Kill() } catch { Write-SwallowedException "kill-gpu-resume-aborted-ffmpeg" $_.Exception.Message } }
                                    $gpuWatch.Throttling = $false
                                    throw ("利用率节流：恢复 ffmpeg 失败（NtResumeProcess 连续 {0} 次都没成功），进程可能一直停在挂起状态，已终止本次编码。该文件未发布，留待下次续跑；stderr 日志：{1}" -f $gpuWatch.ResumeFailures, $StderrLog)
                                }
                            }
                        }
                    }
                    elseif ([datetime]::UtcNow -ge $gpuWatch.NextSampleUtc) {
                        $gpuWatch.NextSampleUtc = [datetime]::UtcNow.AddSeconds($GpuUtilPollSeconds)
                        $utilPercent = $null
                        try { $utilPercent = Get-GpuVideoEncodePercent -ProcessId $process.Id }
                        catch {
                            if (-not $gpuWatch.MissingLogged) {
                                Write-Log ("编码中利用率看门狗读不到 GPU Engine 计数器（{0}）；本次编码不做利用率判定，编码继续" -f $_.Exception.Message) "WARN" "gpu-util-unavailable" @{ source=$DisplayName; index=$Index; total=$Total } -Key -Tone warn
                                $gpuWatch.MissingLogged = $true
                            }
                        }
                        if ($null -ne $utilPercent) {
                            $script:GpuUtilSampleCount++
                            $gpuWatch.LastPercent = $utilPercent
                            $verdict = Get-GpuUtilVerdict -Percent $utilPercent -MaxPercent $GpuUtilMaxPercent -Hysteresis 10 -Streak $gpuWatch.Stream
                            if ($verdict -eq 'high') {
                                $gpuWatch.Stream = 0
                                $script:GpuUtilHighCount++
                                Write-Log ("编码中 VideoEncode 占用 {0:N1}% 连续达到阈值 {1}%（进程 {2}）| 文件 {3}/{4}" -f $utilPercent,$GpuUtilMaxPercent,$process.Id,$Index,$Total) "WARN" "gpu-util-high" @{ source=$DisplayName; index=$Index; total=$Total; percent=[math]::Round($utilPercent,1); threshold=$GpuUtilMaxPercent; pid=$process.Id; watchdog=[bool]$GpuUtilWatchdog }
                                if ($GpuUtilWatchdog -and (Set-EncodeProcessSuspended -Process $process -Suspend $true)) {
                                    $gpuWatch.Throttling = $true
                                    $gpuWatch.ResumeAtUtc = [datetime]::UtcNow.AddSeconds($GpuUtilDutyOffSeconds)
                                    $script:GpuUtilPauseCount++
                                    if ($script:QueueActive -and -not $Quiet) { Write-QueueProgress -Stage "gpu-util-wait" -Percent $null -Extra @{ util=[math]::Round($utilPercent,1); threshold=$GpuUtilMaxPercent; scope="encode"; source=$SourcePath; index=$Index; total=$Total } }
                                    Write-Log ("利用率节流：挂起 ffmpeg {0} 秒让 GPU 缓一口气（占用 {1:N1}% ≥ {2}%）| 文件 {3}/{4}" -f $GpuUtilDutyOffSeconds,$utilPercent,$GpuUtilMaxPercent,$Index,$Total) "WARN" "gpu-util-pause" @{ source=$DisplayName; index=$Index; total=$Total; percent=[math]::Round($utilPercent,1); threshold=$GpuUtilMaxPercent; dutyOffSeconds=$GpuUtilDutyOffSeconds; pid=$process.Id } -Key -Tone warn
                                }
                                elseif ($GpuUtilWatchdog -and -not $gpuWatch.SuspendWarned) {
                                    Write-Log "利用率节流：挂起 ffmpeg 失败（NtSuspendProcess 不可用或被拒绝），本次编码继续跑但只记账" "WARN" "gpu-util-suspend-failed" @{ source=$DisplayName; index=$Index; total=$Total }
                                    $gpuWatch.SuspendWarned = $true
                                }
                            }
                            elseif ($verdict -eq 'clear') {
                                $gpuWatch.Stream = 0
                            }
                            else {
                                $gpuWatch.Stream++
                            }
                        }
                    }
                }
            if (-not $lineReady) { continue }
            $line = $readTask.GetAwaiter().GetResult()
            if ($null -eq $line) { break }
            $stallClock.Restart()
            $readTask = $process.StandardOutput.ReadLineAsync()
            if ($line -match '^([^=]+)=(.*)$') {
                $lastState[$Matches[1]] = $Matches[2]
                if ($Matches[1] -eq 'progress') {
                    $outSeconds = 0.0
                    if ($lastState.ContainsKey('out_time')) {
                        $parsedTime = [TimeSpan]::Zero
                        if ([TimeSpan]::TryParse([string]$lastState['out_time'], [Globalization.CultureInfo]::InvariantCulture, [ref]$parsedTime)) {
                            $outSeconds = $parsedTime.TotalSeconds
                        }
                    }
                    if ($outSeconds -le 0 -and $lastState.ContainsKey('out_time_us')) {
                        $microseconds = 0.0
                        if ([double]::TryParse([string]$lastState['out_time_us'], [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$microseconds)) {
                            $outSeconds = $microseconds / 1000000.0
                        }
                    }
                    $percent = if ($DurationSeconds -gt 0) { [math]::Min(99.9, [math]::Max(0.0, ($outSeconds / $DurationSeconds) * 100.0)) } else { 0.0 }
                    $speed = 0.0
                    if ($lastState.ContainsKey('speed')) {
                        $speedText = ([string]$lastState['speed']).TrimEnd('x')
                        [void][double]::TryParse($speedText, [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$speed)
                    }
                    if ($speed -le 0 -and $outSeconds -gt 0 -and $clock.Elapsed.TotalSeconds -gt 0) { $speed = $outSeconds / $clock.Elapsed.TotalSeconds }
                    $remaining = if ($speed -gt 0) { [math]::Max([double]0.0, ($DurationSeconds - $outSeconds) / $speed) } else { -1 }
                    $remainingFiles = [math]::Max(0, $Total - $Index)
                    # Estimate the queue from measured encode throughput (source bytes per encode
                    # second) instead of a per-file average: skipped/verified files finish in
                    # milliseconds and would otherwise make a resumed batch look almost done.
                    $throughputBytesPerSecond = if ($script:EncodedSecondsTotal -gt 0) { $script:EncodedSourceBytesTotal / $script:EncodedSecondsTotal } else { [double]$script:EstimatedThroughputBytesPerSecond }
                    $remainingQueueSeconds = if ([double]$script:PendingSourceBytes -le 0) { 0.0 }
                        elseif ($throughputBytesPerSecond -gt 0) { [double]$script:PendingSourceBytes / $throughputBytesPerSecond }
                        else { -1 }
                    $batchEta = if ($remaining -ge 0 -and $remainingQueueSeconds -ge 0) { $remaining + $remainingQueueSeconds } else { -1 }
                    $frame = if ($lastState.ContainsKey('frame')) { [string]$lastState['frame'] } else { "?" }
                    $fpsText = if ($lastState.ContainsKey('fps')) { [string]$lastState['fps'] } else { "?" }
                    $bitrate = if ($lastState.ContainsKey('bitrate')) { [string]$lastState['bitrate'] } else { "?" }
                    $speedLabel = if ($speed -gt 0) { ('{0:N2}x' -f $speed) } else { "N/A" }
                    $status = "文件 $Index/$Total | $DisplayName | {0}% | {1}/{2} | FPS {3} | {4} | bitrate {5} | 当前 ETA {6} | 批次 ETA {7}" -f ([math]::Round($percent,1)),(Format-Clock $outSeconds),(Format-Clock $DurationSeconds),$fpsText,$speedLabel,$bitrate,(Format-Clock $remaining),(Format-Clock $batchEta)
                    if (-not $NoProgress -and -not $Quiet) {
                        $overall = (($Index - 1) + ($percent / 100.0)) / [math]::Max(1,$Total) * 100.0
                        Write-Progress -Id 1 -Activity "FFmpeg 批量压制" -Status $status -PercentComplete ([math]::Min(99.9,$overall))
                        Write-Progress -Id 2 -ParentId 1 -Activity "当前文件" -Status ("frame={0} | elapsed={1}" -f $frame,(Format-Clock $clock.Elapsed.TotalSeconds)) -PercentComplete $percent
                    } else { $overall = (($Index - 1) + ($percent / 100.0)) / [math]::Max(1,$Total) * 100.0 }
                    if ($script:QueueActive -and -not $Quiet) {
                        Write-QueueProgress -Stage "encode" -Percent $overall -Extra @{ fps=$fpsText; speed=$speed; etaSeconds=$remaining; encoder=$script:QueueEncoder; sourceBytes=$script:QueueSourceBytes; source=$SourcePath; index=$Index; total=$Total }
                    }
                    if ($null -ne $thermalWatch) { $thermalWatch.LastPercent = $overall }
                    if ($lastLog.Elapsed.TotalSeconds -ge 30) {
                        Write-Log "编码进度：$status" "DEBUG" "progress" @{ source=$DisplayName; index=$Index; total=$Total; percent=[math]::Round($percent,1); outTimeSeconds=[math]::Round($outSeconds,2); speed=$speed; fps=$fpsText; frame=$frame; bitrate=$bitrate; etaSeconds=[math]::Round($remaining,1); batchEtaSeconds=[math]::Round($batchEta,1); remainingFiles=$remainingFiles }
                        $lastLog.Restart()
                    }
                }
            }
        }
        if ($thermalAborted) {
            # 抛而不是「让 exit code 非零」：AMF 自动回退只在 exit code 非零时触发，把温控终止
            # 混进去会变成「因为太热所以换 x265 再跑一遍」——正好是保护想避免的事。
            throw ("温控：编码中温度持续 ≥{0}℃ 超过 {1} 秒（已挂起 {2:N0} 秒仍不回落），已终止本次编码。该文件未发布，留待下次续跑；阈值、回差与挂起上限见 -ThermalMaxC / -ThermalResumeC / -ThermalWatchdogMaxPauseSeconds。stderr 日志：{3}" -f $ThermalMaxC, $ThermalWatchdogMaxPauseSeconds, [double]$thermalPausedSeconds, $StderrLog)
        }
        # ReadLineAsync returning null only means stdout closed; ffmpeg can still hang while flushing
        # the trailer. Bound the wait and never read ExitCode from a process that did not exit.
        if (-not (Wait-ProcessExitBounded -Process $process -WaitMilliseconds 60000 -Context "ffmpeg-post-stdout" -Data @{ source=$DisplayName; index=$Index; total=$Total })) {
            throw "FFmpeg 已停止输出但 60 秒内未退出，强制终止也无效：$DisplayName（stderr 日志：$StderrLog）。请检查该文件所在磁盘或网络共享。"
        }
        # Everything ffmpeg wrote is already in the file; only the last chunk may still be in flight.
        if (-not $stderrTask.Wait(10000)) {
            Write-Log "FFmpeg 已退出但 stderr 仍有内容未落盘，日志可能不完整：$DisplayName" "WARN" "ffmpeg-stderr-drain-timeout" @{ source=$DisplayName; index=$Index; total=$Total; stderrLog=$StderrLog }
        }
        $exitCode = $process.ExitCode
        if (-not $NoProgress) {
            # Encoding has ended, but keep the batch just below the file boundary until validation passes.
            $overallDone = (($Index - 0.01) / [math]::Max(1,$Total)) * 100.0
            Write-Progress -Id 2 -ParentId 1 -Activity "当前文件" -Completed
            Write-Progress -Id 1 -Activity "FFmpeg 批量压制" -Status "文件 $Index/$Total 编码完成，等待输出校验：$DisplayName" -PercentComplete ([math]::Min(99.9,$overallDone))
        }
        return [pscustomobject]@{ ExitCode=$exitCode; ElapsedSeconds=$clock.Elapsed.TotalSeconds; LastProgress=$lastState; StderrLog=$StderrLog }
    } finally {
        $clock.Stop()
        # V3.29.99：利用率节流也可能停在「冻住」的 ffmpeg 上，退出前同样先恢复。
        if ($null -ne $gpuWatch -and $gpuWatch.Throttling -and $processStarted -and -not $process.HasExited) {
            try { [void](Set-EncodeProcessSuspended -Process $process -Suspend $false) } catch { Write-SwallowedException "gpu-util-resume-on-exit" $_.Exception.Message }
            $gpuWatch.Throttling = $false
        }
        if ($null -ne $thermalWatch -and $thermalWatch.Suspended -and $processStarted -and -not $process.HasExited) {
            # 停在一个「冻住」的 ffmpeg 上：先恢复，再让它按正常退出路径收口（Kill 也能杀冻住的进程，
            # 但恢复后再退，stderr 管道才关得干净）。
            try { [void](Set-EncodeProcessSuspended -Process $process -Suspend $false) } catch { Write-SwallowedException "thermal-resume-on-exit" $_.Exception.Message }
            $thermalWatch.Suspended = $false
        }
        if ($process) {
            try {
                if ($processStarted -and -not $process.HasExited) {
                    # 退出路径同样不能无期限等待：Kill 之后卡住的进程会把整批留在 finally 里。
                    [void](Wait-ProcessExitBounded -Process $process -WaitMilliseconds 10000 -Context "ffmpeg-finally-kill" -Data @{ source=$DisplayName })
                }
            } catch { Write-SwallowedException "kill-ffmpeg-on-exit" $_.Exception.Message }
        }
        if ($stderrTask) {
            # 进程收干净之后再等落盘：管道没关之前 CopyToAsync 不会结束，提前 Dispose 会把还在
            # 路上的那一段连同日志一起丢掉。降级路径（没有日志文件）也要等，否则任务异常没人观察。
            try { [void]$stderrTask.Wait(5000) } catch { Write-SwallowedException "drain-ffmpeg-stderr" $_.Exception.Message }
        }
        if ($stderrStream) {
            try { $stderrStream.Dispose() } catch { Write-SwallowedException "close-ffmpeg-stderr" $_.Exception.Message }
        }
        if ($process) { $process.Dispose() }
    }
}

function Get-MedianValue {
    # Pure helper: medians are the whole point of multi-point sampling, because a single window can
    # land on an intro card (flat, tiny) or on an action scene (huge) and either one extrapolates
    # badly to the whole file. Median ignores one bad point instead of averaging it in.
    [CmdletBinding()]
    param([double[]]$Values)
    $clean = @($Values | Where-Object { $null -ne $_ -and [double]$_ -gt 0 })
    if ($clean.Count -eq 0) { return 0.0 }
    $sorted = @($clean | Sort-Object)
    $middle = [int][math]::Floor($sorted.Count / 2)
    if ($sorted.Count % 2 -eq 1) { return [double]$sorted[$middle] }
    return ([double]$sorted[$middle - 1] + [double]$sorted[$middle]) / 2.0
}

function Get-EstimateSampleOffsets {
    # Pure helper: where to seek for each estimate window. Points are spread over the timeline so a
    # long file is sampled across its scenes rather than only at the head. Two guards: windows stay
    # fully inside the clip, and the total sampled media stays under a fraction of the clip's duration.
    # The fraction is only a crude bound on media time, not on cost: sampling a fast encoder's short
    # clip is cheap in wall time, so the real budget is enforced in Invoke-FfmpegSampleEstimate, where
    # measured speed and startup overhead make the cost comparable to the encode it estimates.
    # V3.29.132（P2-1）：10 分钟以下短片固定降为 1 点——对几分钟的片子 3 点 × 8 秒的固定开销仍占
    # 可观比例，单点 + 较宽的 0.5–1.5 倍体积误差带更划算；长片才用多点中位数抗单点异常。
    [CmdletBinding()]
    param([double]$DurationSeconds, [double]$SampleSeconds, [int]$Points = 3, [double]$MaxSampleFraction = 0.15, [double]$ShortClipThresholdSeconds = 600.0)
    $emptyResult = [pscustomobject]@{ Points = 0; Offsets = @(); Percents = @(); Reduced = $false; ShortClipCapped = $false }
    if ($DurationSeconds -le 0 -or $SampleSeconds -le 0) { return $emptyResult }
    # PowerShell variable names are case-insensitive: naming the effective count $points would
    # silently overwrite the $Points parameter and make "was it reduced?" always false.
    $requestedPoints = $Points
    $window = [math]::Min($SampleSeconds, $DurationSeconds)
    $fraction = if ($MaxSampleFraction -gt 0 -and $MaxSampleFraction -le 1) { $MaxSampleFraction } else { 0.15 }
    $budget = $DurationSeconds * $fraction
    $maxPoints = [int][math]::Max([double]1.0, [math]::Floor($budget / $window))
    $effectivePoints = [int][math]::Min([math]::Max(1, $requestedPoints), [math]::Max(1, $maxPoints))
    $shortClipCapped = $false
    if ($ShortClipThresholdSeconds -gt 0 -and $DurationSeconds -lt $ShortClipThresholdSeconds -and $effectivePoints -gt 1) {
        $effectivePoints = 1
        $shortClipCapped = $true
    }
    $table = @{
        1 = @(0.0)
        2 = @(0.2, 0.8)
        3 = @(0.1, 0.5, 0.9)
        4 = @(0.1, 0.4, 0.6, 0.9)
        5 = @(0.05, 0.25, 0.5, 0.75, 0.95)
    }
    $percents = @($table[$effectivePoints])
    $offsets = New-Object System.Collections.Generic.List[double]
    foreach ($percent in $percents) {
        $center = $DurationSeconds * [double]$percent
        $offset = [math]::Max(0.0, [math]::Min($center - ($window / 2.0), $DurationSeconds - $window))
        $offsets.Add([math]::Round($offset, 3))
    }
    return [pscustomobject]@{ Points = $effectivePoints; Offsets = @($offsets.ToArray()); Percents = $percents; Reduced = ($effectivePoints -lt $requestedPoints); ShortClipCapped = $shortClipCapped }
}

function Measure-EstimateStartupOverhead {
    # Fixed cost of one ffmpeg invocation that produces almost no media: process spawn, demux probe,
    # filter graph init, encoder init and muxer flush. Estimate windows are only a few seconds, so this
    # cost is a large share of their wall time and, if left in, makes the projected speed look worse
    # than it is (the ETA then reads as an upper bound).
    # Two tiny probes (0.2s and 0.4s of media) give a line: intercept = overhead, slope = media rate.
    # Result is cached per encoder for the whole batch, so the probe is paid once, not per file.
    [CmdletBinding()]
    param([string[]]$Arguments, [string]$EncoderKey, [int]$Index, [int]$Total, [string]$DisplayName, [string]$StderrLog, [string]$TempPath)
    if ([string]::IsNullOrWhiteSpace($EncoderKey)) { return 0.0 }
    if ($script:EstimateStartupOverheadSeconds.ContainsKey($EncoderKey)) { return [double]$script:EstimateStartupOverheadSeconds[$EncoderKey] }
    $inputIndex = -1
    for ($i = 0; $i -lt ($Arguments.Count - 1); $i++) { if ([string]$Arguments[$i] -eq "-i") { $inputIndex = $i; break } }
    if ($inputIndex -lt 0) { return 0.0 }
    $prefix = New-Object System.Collections.Generic.List[string]
    $suffix = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt $inputIndex; $i++) { $prefix.Add([string]$Arguments[$i]) }
    for ($i = $inputIndex; $i -lt ($Arguments.Count - 1); $i++) { $suffix.Add([string]$Arguments[$i]) }
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $probeSeconds = @(0.2, 0.4)
    $elapsed = New-Object System.Collections.Generic.List[double]
    foreach ($probe in $probeSeconds) {
        $probePath = $TempPath + ".overhead.$([int]($probe * 10)).mp4"
        if (Test-Path -LiteralPath $probePath) { try { Remove-Item -LiteralPath $probePath -Force } catch { Write-SwallowedException "reset-overhead-probe" $_.Exception.Message } }
        $probeArgs = New-Object System.Collections.Generic.List[string]
        foreach ($token in $prefix) { $probeArgs.Add($token) }
        foreach ($token in $suffix) { $probeArgs.Add($token) }
        $probeArgs.Add("-t"); $probeArgs.Add($probe.ToString("0.###", $culture)); $probeArgs.Add($probePath)
        try {
            $probeResult = Invoke-FfmpegWithProgress -Arguments ([string[]]$probeArgs.ToArray()) -DurationSeconds $probe -Index $Index -Total $Total -DisplayName ("启动开销探针 / " + $DisplayName) -StderrLog $StderrLog -Quiet
            if (Test-QueueCancelled) { return 0.0 }
            if ($probeResult.ExitCode -ne 0) { return 0.0 }
            $elapsed.Add([double]$probeResult.ElapsedSeconds)
        } catch {
            return 0.0
        } finally {
            if (Test-Path -LiteralPath $probePath) { try { Remove-Item -LiteralPath $probePath -Force } catch { Write-SwallowedException "delete-overhead-probe" $_.Exception.Message } }
        }
    }
    if ($elapsed.Count -lt 2) { return 0.0 }
    # elapsed = overhead + media/rate; the second probe adds 0.2s of media, so the delta is that
    # media's cost and the intercept follows. Clamped because timer noise can invert the slope on a
    # machine where both probes end up in the same scheduler tick.
    $delta = [double]$elapsed[1] - [double]$elapsed[0]
    $overhead = [double]$elapsed[0] - $delta
    if ($overhead -lt 0) { $overhead = 0.0 }
    if ($overhead -gt [double]$elapsed[0]) { $overhead = [double]$elapsed[0] }
    $overhead = [math]::Round($overhead, 3)
    $script:EstimateStartupOverheadSeconds[$EncoderKey] = $overhead
    return $overhead
}

function Test-EstimateSampleCostBudget {
    # Pure guard for "is the next window still worth it?". The comparison is against the clip's own
    # projected encode time, not its duration: a 30-second clip encoded at 30x takes about a second,
    # so a second startup plus a window would already cost more than the encode it estimates.
    # Returns $true when another point fits in the remaining budget.
    [CmdletBinding()]
    param([double]$ElapsedSoFarSeconds, [double]$OverheadSeconds, [double]$WindowSeconds, [double]$ProjectedSpeed, [double]$DurationSeconds, [double]$CeilingShare = 0.5)
    if ($ProjectedSpeed -le 0 -or $DurationSeconds -le 0) { return $true }
    $share = if ($CeilingShare -gt 0 -and $CeilingShare -le 1) { $CeilingShare } else { 0.5 }
    $projectedEncode = ($DurationSeconds / $ProjectedSpeed) + [math]::Max(0.0, $OverheadSeconds)
    if ($projectedEncode -le 0) { return $true }
    $nextPointCost = [math]::Max(0.0, $OverheadSeconds) + ($WindowSeconds / $ProjectedSpeed)
    return (-not (($ElapsedSoFarSeconds + $nextPointCost) -gt ($projectedEncode * $share)))
}

function Invoke-FfmpegSampleEstimate {
    [CmdletBinding()]
    param(
        [string[]]$Arguments, [double]$DurationSeconds, [int]$SampleSeconds,
        [int]$Index, [int]$Total, [string]$DisplayName, [string]$StderrLog, [string]$TempPath,
        [int]$Points = 1
    )
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $empty = [pscustomobject]@{ Success=$false; Speed=0.0; ElapsedSeconds=0.0; SampleSeconds=0.0; SampleBytes=0L; BytesPerSecond=0.0; Points=0; Percents=@(); Reason="sampling-disabled-or-short-file"; OverheadSeconds=0.0; StoppedEarly=$false; ShortClipCapped=$false }
    # 采样只在主输入上做：带封面的参数里还有第二个 -i 与 -map 1:0 / -c:v:1 copy，直接复用会让
    # 每个窗口都额外 mux 一张 30~40 KB 的封面，样本体积与码率系统性偏高，ETA 跟着偏大。
    # 这里对参数做一次净化（而不是靠调用方记得传干净参数），调用方将来怎么传都不影响估算口径。
    $samplingArgs = New-Object System.Collections.Generic.List[string]
    $inputCount = 0
    for ($i = 0; $i -lt $Arguments.Count; $i++) {
        $token = [string]$Arguments[$i]
        if ($token -eq "-i") {
            $inputCount++
            if ($inputCount -gt 1) { $i++; continue }
            $samplingArgs.Add($token)
            if ($i + 1 -lt $Arguments.Count) { $i++; $samplingArgs.Add([string]$Arguments[$i]) }
            continue
        }
        if ($inputCount -gt 1 -and ($token -eq "-c:v:1" -or $token -eq "-disposition:v:1")) { $i++; continue }
        if ($inputCount -gt 1 -and $token -eq "-map" -and ($i + 1) -lt $Arguments.Count -and ([string]$Arguments[$i + 1]).StartsWith("1:")) { $i++; continue }
        $samplingArgs.Add($token)
    }
    $Arguments = [string[]]$samplingArgs.ToArray()
    if ($SampleSeconds -le 0 -or $DurationSeconds -lt 3 -or $Arguments.Count -lt 2) { return $empty }
    $window = [math]::Min([double]$SampleSeconds, [math]::Max(2.0, [math]::Min(15.0, $DurationSeconds * 0.05)))
    $plan = Get-EstimateSampleOffsets -DurationSeconds $DurationSeconds -SampleSeconds $window -Points $Points
    if ($plan.Points -le 0) { return $empty }
    $inputIndex = -1
    for ($i = 0; $i -lt ($Arguments.Count - 1); $i++) { if ([string]$Arguments[$i] -eq "-i") { $inputIndex = $i; break } }
    $prefix = New-Object System.Collections.Generic.List[string]
    $suffix = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt ($Arguments.Count - 1); $i++) {
        if ($i -eq $inputIndex) { break }
        $prefix.Add([string]$Arguments[$i])
    }
    if ($inputIndex -ge 0) {
        for ($i = $inputIndex; $i -lt ($Arguments.Count - 1); $i++) { $suffix.Add([string]$Arguments[$i]) }
    }
    $windowText = $window.ToString("0.###", $culture)
    $speeds = New-Object System.Collections.Generic.List[double]
    $rates = New-Object System.Collections.Generic.List[double]
    $failures = New-Object System.Collections.Generic.List[string]
    $executedPercents = New-Object System.Collections.Generic.List[double]
    $elapsedTotal = 0.0
    $succeeded = 0
    $stoppedEarly = $false
    # One probe per encoder for the batch; every window's wall time carries this cost.
    $encoderKey = ""
    for ($i = 0; $i -lt ($Arguments.Count - 1); $i++) {
        # V3.24.0 起编码器键写成 -c:v:0（为了不波及封面 copy 流）；两种写法都要认，否则采样
        # 分窗的编码器缓存键为空，每个窗口都要重探一次启动开销。
        $argText = [string]$Arguments[$i]
        if ($argText -eq "-c:v" -or $argText -eq "-c:v:0") { $encoderKey = [string]$Arguments[$i + 1]; break }
    }
    $overhead = Measure-EstimateStartupOverhead -Arguments $Arguments -EncoderKey $encoderKey -Index $Index -Total $Total -DisplayName $DisplayName -StderrLog $StderrLog -TempPath $TempPath
    if (Test-QueueCancelled) {
        return [pscustomobject]@{ Success=$false; Speed=0.0; ElapsedSeconds=0.0; SampleSeconds=$window; SampleBytes=0L; BytesPerSecond=0.0; Points=0; Percents=@(); Reason="cancelled"; OverheadSeconds=$overhead; StoppedEarly=$false; ShortClipCapped=$false }
    }
    # Sampling may cost at most half of the encode it is estimating. Below that the extra points buy
    # a real median; above it (tiny clip, very fast encoder) one window already tells us enough.
    $sampleCostCeilingShare = 0.5
    for ($p = 0; $p -lt $plan.Points; $p++) {
        if (Test-QueueCancelled) { $failures.Add("cancelled"); break }
        $offset = [double]$plan.Offsets[$p]
        $samplePath = $TempPath + ".estimate.$($p + 1).mp4"
        if (Test-Path -LiteralPath $samplePath) { try { Remove-Item -LiteralPath $samplePath -Force } catch { Write-SwallowedException "reset-estimate-sample" $_.Exception.Message } }
        $sampleArgs = New-Object System.Collections.Generic.List[string]
        foreach ($token in $prefix) { $sampleArgs.Add($token) }
        # -ss before -i is an input seek: one keyframe jump instead of decoding the file up to the
        # offset, which on a 2-hour movie is the difference between 3 seconds and 3 minutes of setup.
        if ($inputIndex -ge 0 -and $offset -gt 0.05) {
            $sampleArgs.Add("-ss"); $sampleArgs.Add($offset.ToString("0.###", $culture))
        }
        foreach ($token in $suffix) { $sampleArgs.Add($token) }
        $sampleArgs.Add("-t"); $sampleArgs.Add($windowText); $sampleArgs.Add($samplePath)
        try {
            $label = if ($plan.Points -gt 1) { "速度预估 $($p + 1)/$($plan.Points) / $DisplayName" } else { "速度预估 / $DisplayName" }
            $sampleResult = Invoke-FfmpegWithProgress -Arguments ([string[]]$sampleArgs.ToArray()) -DurationSeconds $window -Index $Index -Total $Total -DisplayName $label -StderrLog $StderrLog -Quiet
            $elapsedTotal += [double]$sampleResult.ElapsedSeconds
            if (Test-QueueCancelled) { $failures.Add("cancelled"); break }
            if ($sampleResult.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $samplePath)) { $failures.Add("point$($p + 1):encode-failed"); continue }
            # ffmpeg's own speed divides media time by wall time since process start, so it carries
            # the startup cost. With the overhead measured above, the encode rate of the window alone
            # is window/(elapsed-overhead) — the number the full encode actually runs at.
            $encodeSecondsForWindow = [double]$sampleResult.ElapsedSeconds - $overhead
            $speed = 0.0
            if ($overhead -gt 0 -and $encodeSecondsForWindow -gt 0.02) {
                $speed = $window / $encodeSecondsForWindow
            } else {
                if ($sampleResult.LastProgress -and $sampleResult.LastProgress.ContainsKey("speed")) {
                    $speedText = ([string]$sampleResult.LastProgress["speed"]).TrimEnd('x')
                    [void][double]::TryParse($speedText, [Globalization.NumberStyles]::Any, $culture, [ref]$speed)
                }
                if ($speed -le 0 -and $sampleResult.ElapsedSeconds -gt 0) { $speed = $window / $sampleResult.ElapsedSeconds }
            }
            $sampleBytes = [long](Get-Item -LiteralPath $samplePath).Length
            if ($speed -le 0 -or $sampleBytes -le 0) { $failures.Add("point$($p + 1):no-metric"); continue }
            $speeds.Add([double]$speed)
            $rates.Add([double]$sampleBytes / $window)
            $executedPercents.Add([double]$plan.Percents[$p])
            $succeeded++
            # Cost guard, evaluated against the clip's own projected encode rather than its duration:
            # a 30-second clip at 30x encodes in one second, so three 2-second windows plus three
            # startups would cost more than the encode itself.
            if ($p -lt ($plan.Points - 1)) {
                $medianSoFar = Get-MedianValue -Values $speeds.ToArray()
                $continueSampling = Test-EstimateSampleCostBudget -ElapsedSoFarSeconds $elapsedTotal -OverheadSeconds $overhead -WindowSeconds $window -ProjectedSpeed $medianSoFar -DurationSeconds $DurationSeconds -CeilingShare $sampleCostCeilingShare
                if (-not $continueSampling) {
                    $stoppedEarly = $true
                    break
                }
            }
        } catch {
            $failures.Add("point$($p + 1):" + $_.Exception.Message)
        } finally {
            if (Test-Path -LiteralPath $samplePath) { try { Remove-Item -LiteralPath $samplePath -Force } catch { Write-SwallowedException "delete-estimate-sample" $_.Exception.Message } }
        }
    }
    # 取消可能在采样点之间或最后一个点返回后落地：只要请求还在就按取消收口，不能因为
    # 前面已有成功点而返回 Success=$true（否则调用方会记 encode-time-estimate 并更新吞吐量）。
    if (Test-QueueCancelled) {
        return [pscustomobject]@{ Success=$false; Speed=0.0; ElapsedSeconds=[math]::Round($elapsedTotal,2); SampleSeconds=$window; SampleBytes=0L; BytesPerSecond=0.0; Points=0; Percents=@(); Reason="cancelled"; OverheadSeconds=$overhead; StoppedEarly=$false; ShortClipCapped=[bool]$plan.ShortClipCapped }
    }
    if ($succeeded -eq 0) {
        return [pscustomobject]@{ Success=$false; Speed=0.0; ElapsedSeconds=[math]::Round($elapsedTotal,2); SampleSeconds=$window; SampleBytes=0L; BytesPerSecond=0.0; Points=$plan.Points; Percents=@($plan.Percents); Reason=($failures -join "; "); OverheadSeconds=$overhead; StoppedEarly=$false; ShortClipCapped=[bool]$plan.ShortClipCapped }
    }
    $medianRate = Get-MedianValue -Values $rates.ToArray()
    $medianSpeed = Get-MedianValue -Values $speeds.ToArray()
    # SampleBytes keeps its historical meaning (bytes for one window) so the caller's
    # bytes * duration/window projection stays untouched; it is now the median window, not the head.
    $reason = "measured-$succeeded-of-$($plan.Points)-points"
    if ($stoppedEarly) { $reason += "; stopped-early-by-cost-guard" }
    if ($failures.Count -gt 0) { $reason += "; failed=" + ($failures -join "; ") }
    return [pscustomobject]@{ Success=$true; Speed=[math]::Round($medianSpeed,3); ElapsedSeconds=[math]::Round($elapsedTotal,2); SampleSeconds=$window; SampleBytes=[long][math]::Round($medianRate * $window); BytesPerSecond=[math]::Round($medianRate,1); Points=$succeeded; Percents=@($executedPercents.ToArray()); Speeds=@($speeds.ToArray()); Reason=$reason; OverheadSeconds=$overhead; StoppedEarly=$stoppedEarly; ShortClipCapped=[bool]$plan.ShortClipCapped }
}

