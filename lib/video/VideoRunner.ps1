#Requires -Version 7.0
# 视频引擎内部模块：VideoRunner.ps1（V3.29.124 Phase 1，自 Compress-Video.ps1 按职责拆出）。
# 由 Compress-Video.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。


function New-VideoJob {
    # V3.29.142（阶段3）：显式任务对象。逐文件收尾（Complete-OneVerify / Invoke-OneEpilogue）只读这里传入的哈希表，
    # 不再用 Get-Variable 抓调用者局部变量或依赖动态作用域；字段必须与收尾段引用一一对应（Test-Overlap-Verify 静态校验）。
    # 参数只在调用点求值一次，延迟发布时不会读到下一个文件重试后的 CRF/QP 等可变值。
    param(
        [AllowNull()]$actualEncoder,
        [AllowNull()]$AmfQpI,
        [AllowNull()]$AmfQpP,
        [AllowNull()]$audioCount,
        [AllowNull()]$base,
        [AllowNull()]$bitDepth,
        [AllowNull()]$catchRan,
        [AllowNull()]$chromaSubsampling,
        [AllowNull()]$colorSpace,
        [AllowNull()]$CRF,
        [AllowNull()]$currentEncoderParamHash,
        [AllowNull()]$currentThumbnailParamHash,
        [AllowNull()]$dest,
        [AllowNull()]$displayHeight,
        [AllowNull()]$displayWidth,
        [AllowNull()]$duration,
        [AllowNull()]$effectiveThumbnail,
        [AllowNull()]$encodedFrameCount,
        [AllowNull()]$encodeFPS,
        [AllowNull()]$encodeResult,
        [AllowNull()]$encodeSeconds,
        [AllowNull()]$errorText,
        [AllowNull()]$estimateCountedInBatchTotal,
        [AllowNull()]$estimatedBatchFinishAt,
        [AllowNull()]$estimatedBatchRemainingSeconds,
        [AllowNull()]$estimatedEncodeSeconds,
        [AllowNull()]$estimatedOutputBytes,
        [AllowNull()]$estimatedReductionPercent,
        [AllowNull()]$estimateRealtimeFactor,
        [AllowNull()]$estimateSampleElapsedSeconds,
        [AllowNull()]$File,
        [AllowNull()]$fileLogPath,
        [AllowNull()]$fps,
        [AllowNull()]$hdrKind,
        [AllowNull()]$hdrMasterDisplay,
        [AllowNull()]$hdrMaxCll,
        [AllowNull()]$height,
        [AllowNull()]$Index,
        [AllowNull()]$largerThanSource,
        [AllowNull()]$lowGainRetryCount,
        [AllowNull()]$lowGainRetryTrail,
        [AllowNull()]$manifestPath,
        [AllowNull()]$outBitrateMbps,
        [AllowNull()]$outBytes,
        [AllowNull()]$outMB,
        [AllowNull()]$outputHeight,
        [AllowNull()]$outputMutex,
        [AllowNull()]$outputProfile,
        [AllowNull()]$outputResolutionClass,
        [AllowNull()]$outputWidth,
        [AllowNull()]$outVideoBitrateMbps,
        [AllowNull()]$overwriteThisFile,
        [AllowNull()]$ownsOutputMutex,
        [AllowNull()]$pixelFormat,
        [AllowNull()]$primaries,
        [AllowNull()]$probeTimedOut,
        [AllowNull()]$ratio,
        [AllowNull()]$realTimeFactor,
        [AllowNull()]$reduction,
        [AllowNull()]$requestedAmfQpI,
        [AllowNull()]$requestedAmfQpP,
        [AllowNull()]$requestedCrf,
        [AllowNull()]$requestedEncoder,
        [AllowNull()]$resolutionClass,
        [AllowNull()]$rotation,
        [AllowNull()]$scaleFilter,
        [AllowNull()]$sourceBitrateBasis,
        [AllowNull()]$sourceBytes,
        [AllowNull()]$sourceCodec,
        [AllowNull()]$sourceColorRange,
        [AllowNull()]$sourceLastWriteUtcTicks,
        [AllowNull()]$sourceLockCanSkipRehash,
        [AllowNull()]$sourceReadLock,
        [AllowNull()]$sourceSampleLockCanSkipRehash,
        [AllowNull()]$sourceSampleSha256,
        [AllowNull()]$sourceVideoBitrateMbps,
        [AllowNull()]$skipReason,
        [AllowNull()]$sourceSha256,
        [AllowNull()]$sourceShaTask,
        [AllowNull()]$srcMB,
        [AllowNull()]$status,
        [AllowNull()]$subtitleCount,
        [AllowNull()]$temp,
        [AllowNull()]$thumbBytes,
        [AllowNull()]$thumbCoverPath,
        [AllowNull()]$thumbHeight,
        [AllowNull()]$thumbMode,
        [AllowNull()]$thumbSource,
        [AllowNull()]$thumbStatus,
        [AllowNull()]$thumbWidth,
        [AllowNull()]$timer,
        [AllowNull()]$Total,
        [AllowNull()]$transfer,
        [AllowNull()]$transferTagDropped,
        [AllowNull()]$AmfPreAnalysis,
        [AllowNull()]$AmfQuality,
        [AllowNull()]$AmfRateControl,
        [AllowNull()]$AmfVbaq,
        [AllowNull()]$DecoderThreads,
        [AllowNull()]$EstimateSampleSeconds,
        [AllowNull()]$FilterThreads,
        [AllowNull()]$InterlacePolicy,
        [AllowNull()]$KeepFailedTemp,
        [AllowNull()]$MaxHeight,
        [AllowNull()]$MaxShortEdge,
        [AllowNull()]$MinGainPercent,
        [AllowNull()]$NoDecodeVerify,
        [AllowNull()]$NoProgress,
        [AllowNull()]$OutputMode,
        [AllowNull()]$Preset,
        [AllowNull()]$Profile,
        [AllowNull()]$ResumeFingerprint,
        [AllowNull()]$ThumbnailMaxEdge,
        [AllowNull()]$VerifyThreads,
        [AllowNull()]$VerifyTimeoutSeconds,
        [AllowNull()]$X265FrameThreads,
        [AllowNull()]$X265Pools,
        [AllowNull()]$v,
        [AllowNull()]$verifySeconds,
        [AllowNull()]$verifySharePercent,
        [AllowNull()]$validationLevel,
        [AllowNull()]$width
    )
    $job = @{}
    foreach ($kv in $PSBoundParameters.GetEnumerator()) { $job[$kv.Key] = $kv.Value }
    return $job
}

function Invoke-OneEpilogue([hashtable]$Job) {
    # 逐文件收尾：源哈希/读锁/互斥量清理、晚补探分辨率、CSV 行、队列 file-done、Save-Report、file-finish 日志。
    # 同步路径与延迟完成路径都从这里走，保证字段与清理行为只有一份。
    foreach ($kv in @($Job.GetEnumerator())) {
        if ($kv.Key -eq 'Job' -or $kv.Key.StartsWith('__')) { continue }
        try { Set-Variable -Name $kv.Key -Value $kv.Value -Scope Local -ErrorAction Stop } catch { }
    }
        # 后台源哈希必须在所有退出路径上收口：提前 return（取消）或 throw 都会跳过发布前的 join，
        # 任务还握着源文件的读句柄、异常也没人观察。等不到就记一条告警——硬等会把一次取消拖成几分钟。
        # V3.29.146：走不到发布 join 的路径（失败、低收益跳过、队列取消）上这份哈希已经没人要了，
        # 不取消的话线程会继续把整个大文件读完，和下一个文件的编码抢磁盘 IO、还一直占着
        # FileShare.Read 源句柄。取消只在下一轮 4 MB 分块检查生效，阻塞读（烂 SMB）仍可能等不到，
        # 所以下面的有界等待与告警原样保留。
        if ($null -ne $sourceShaTask) {
            try {
                if (-not $sourceShaTask.IsCompleted) {
                    try {
                        [FbeNative.Hash]::Cancel($sourceShaTask)
                        Write-Log "本文件提前收口，已请求取消后台源哈希：$($File.FullName)" "DEBUG" "source-hash-cancel-requested" @{ source=$File.FullName; index=$Index; total=$Total }
                    } catch { Write-SwallowedException "cancel-source-hash" $_.Exception.Message }
                }
                $settled = $true
                try { $settled = $sourceShaTask.Wait(5000) }
                catch [System.AggregateException] {
                    # 取消/异常终态同样算收口；Faulted 仍留一条 swallowed-exception 便于排查
                    if ($sourceShaTask.IsFaulted) { Write-SwallowedException "abandon-source-hash" ([string]$sourceShaTask.Exception.GetBaseException().Message) }
                    $settled = $true
                }
                if (-not $settled) {
                    Write-Log "源哈希后台任务在本文件结束时仍未完成，已放弃等待：$($File.FullName)" "WARN" "source-hash-abandoned" @{ source=$File.FullName; index=$Index; total=$Total }
                }
            } catch { Write-SwallowedException "abandon-source-hash" $_.Exception.Message }
            $sourceShaTask = $null
        }
        # 源文件读锁在所有退出路径上释放（成功、取消、失败都一样）；它只挡写入/改名，不挡读取。
        if ($null -ne $sourceReadLock) {
            try { $sourceReadLock.Dispose() } catch { Write-SwallowedException "release-source-read-lock" $_.Exception.Message }
            $sourceReadLock = $null
        }
        $timer.Stop()
        $script:CompletedFileElapsedSeconds += $timer.Elapsed.TotalSeconds
        # Ctrl+C stops the pipeline: the catch body never runs, but this finally does. Only a status
        # that is still the initial FAILED (skip paths assign their own SKIPPED_*, success assigns
        # SUCCESS, and a real failure always went through catch) can be an interruption. Without this
        # branch such a file was recorded as FAILED with an empty Error and left its .partial behind.
        if ($status -eq "FAILED" -and -not $catchRan) {
            $status = "ABORTED"
            $skipReason = "interrupted"
        }
        # Temp cleanup lives here, not in catch: it must also cover the ABORTED path. -KeepFailedTemp
        # still keeps the artifact for post-mortem, and a published SUCCESS has already moved it.
        if ($status -ne "SUCCESS" -and -not $KeepFailedTemp -and $temp) {
            if ([IO.File]::Exists($temp)) {
                try { [IO.File]::Delete($temp) } catch { Write-SwallowedException "delete-partial-temp" $_.Exception.Message }
            }
        }
        # 封面临时文件跟着临时视频一起清：SUCCESS 时它已被编码消费完、也没有进容器以外的地方；
        # -KeepFailedTemp 保留它以复现"封面把编码搞挂"的现场。它不在 $temp 路径上，必须单列一条。
        if ($thumbCoverPath -and -not ($status -ne "SUCCESS" -and $KeepFailedTemp)) {
            if ([IO.File]::Exists($thumbCoverPath)) {
                try { [IO.File]::Delete($thumbCoverPath) } catch { Write-SwallowedException "delete-cover-temp" $_.Exception.Message }
            }
        }
        # V3.29.11：低收益重试的临时产物（$temp.retryN）不能靠上面的 $temp 那一条兜住——重试中途
        # 抛异常时它会留在盘上。无条件清掉：能走到这里说明本次重试已经收口，产物要么已并入 $temp，
        # 要么已被判定无用。
        if ($temp) {
            try {
                # 与重试时的命名同口径：<无扩展名>.retryN<原扩展名>，所以通配符要落在扩展名之前。
                $retryLeftovers = @([IO.Directory]::GetFiles([IO.Path]::GetDirectoryName($temp), ([IO.Path]::GetFileNameWithoutExtension($temp) + ".retry*")))
            } catch {
                $retryLeftovers = @()
                Write-SwallowedException "enumerate-retry-temp" $_.Exception.Message
            }
            foreach ($retryLeftover in $retryLeftovers) {
                try { [IO.File]::Delete($retryLeftover) } catch { Write-SwallowedException "delete-retry-temp" $_.Exception.Message }
            }
        }
        if ($status -eq "SUCCESS" -and $encodeSeconds -gt 0 -and $sourceBytes -gt 0) {
            $script:EncodedSourceBytesTotal += $sourceBytes
            $script:EncodedSecondsTotal += $encodeSeconds
        }
        if ($ownsOutputMutex -and $null -ne $outputMutex) {
            try { $outputMutex.ReleaseMutex() } catch {}
        }
        if ($null -ne $outputMutex) { $outputMutex.Dispose() }
        if ([string]::IsNullOrWhiteSpace($resolutionClass) -and $File.Exists -and -not $probeTimedOut -and $status -notin @("ABORTED","SKIPPED_NOT_MEDIA")) {
            # Untracked / old-manifest / invalid / locked outputs return before the source is
            # probed. Classify them here so the CSV row, summary.resolutionBreakdown.found and
            # Search-Logs -ResolutionClass do not silently miss these files.
            try {
                $lateProbe = Get-Probe $File.FullName
                $lateVideo = @((Get-ObjectField $lateProbe "streams" @()) | Where-Object {
                    [string](Get-ObjectField $_ "codec_type" "") -eq "video" -and
                    [int](Get-ObjectField (Get-ObjectField $_ "disposition") "attached_pic" 0) -ne 1
                } | Select-Object -First 1)
                if ($lateVideo.Count -gt 0) {
                    $lateGeometry = Get-DisplayGeometry $lateVideo[0]
                    $width = [int]$lateGeometry.Width
                    $height = [int]$lateGeometry.Height
                    $displayWidth = [int]$lateGeometry.DisplayWidth
                    $displayHeight = [int]$lateGeometry.DisplayHeight
                    $resolutionClass = [string]$lateGeometry.ResolutionClass
                    if ($duration -le 0) { $duration = Convert-ToInvariantDouble (Get-ObjectField (Get-ObjectField $lateProbe "format") "duration") }
                    if ($duration -le 0) { $duration = Convert-ToInvariantDouble (Get-ObjectField $lateVideo[0] "duration") }
                    if ($fps -le 0) {
                        $fps = Convert-Fraction ([string](Get-ObjectField $lateVideo[0] "avg_frame_rate"))
                        if ($fps -le 0) { $fps = Convert-Fraction ([string](Get-ObjectField $lateVideo[0] "r_frame_rate")) }
                    }
                }
            } catch {
                # 补分辨率归类失败只影响报表一列，但不能静默：CSV 里 ResolutionClass 空着时，
                # 运维至少能在日志里看到是哪一步没探出来（复审 D-116）。
                Write-SwallowedException "late-geometry-probe" $_.Exception.Message
            }
        }
        # -CRF is x265's CRF / AMF QVBR quality-level compatibility input. AMF CQP uses the
        # independent -AmfQpI/-AmfQpP controls; keep the CRF column for compatibility but report
        # actual QP columns separately so cross-encoder reports are not misinterpreted.
        $isAmfRateControl = ($actualEncoder -eq "amf-hevc")
        $rateControl = if ($isAmfRateControl) { if ($AmfRateControl -eq "qvbr") { "QVBR" } else { "CQP" } } else { "CRF" }
        $qpI = if ($isAmfRateControl -and $AmfRateControl -ne "qvbr") { $AmfQpI } else { "" }
        $qpP = if ($isAmfRateControl -and $AmfRateControl -ne "qvbr") { $AmfQpP } else { "" }
        $row = [pscustomobject]@{
            CompletedAt = (Get-Date).ToString("o")
            Source = $File.FullName
            Output = if ($status -in @("SUCCESS","SKIPPED_EXISTS")) { $dest } else { "" }
            Profile = $Profile; Encoder = $actualEncoder; RequestedEncoder = $requestedEncoder; OutputMode = $OutputMode; CRF = $CRF; Preset = $Preset
            RateControl = $rateControl; QualityTarget = if ($isAmfRateControl -and $AmfRateControl -eq "cqp") { $AmfQpI } else { $CRF }; QpI = if ($isAmfRateControl -and $AmfRateControl -eq "cqp") { $AmfQpI } else { "" }; QpP = if ($isAmfRateControl -and $AmfRateControl -eq "cqp") { $AmfQpP } else { "" }
            SourceCodec = $sourceCodec; SourcePixelFormat = $pixelFormat; BitDepth = $bitDepth; ChromaSubsampling = $chromaSubsampling
            Width = $width; Height = $height; DisplayWidth = $displayWidth; DisplayHeight = $displayHeight
            OutputWidth = $outputWidth; OutputHeight = $outputHeight; ResolutionClass = $resolutionClass; OutputResolutionClass = $outputResolutionClass
            MaxHeight = $MaxHeight; MaxShortEdge = $MaxShortEdge; ScaleFilter = $scaleFilter; FPS = [math]::Round($fps,3)
            DurationSeconds = [math]::Round($duration,2); AudioTracks = $audioCount; TextSubtitleTracks = $subtitleCount
            SourceReportedBitrateMbps = $sourceVideoBitrateMbps; SourceBitrateBasis = $sourceBitrateBasis
            SourceBytes = $sourceBytes; OutputBytes = $outBytes
            FingerprintMode = $ResumeFingerprint
            SourceMB = $srcMB; OutputMB = $outMB; OutputVideoBitrateMbps = $outVideoBitrateMbps
            OutputTotalBitrateMbps = $outBitrateMbps; ReductionPercent = $reduction; CompressionRatio = $ratio
            LargerThanSource = [bool]$largerThanSource
            FramesEncoded = $encodedFrameCount; EncodeFPS = $encodeFPS; RealTimeFactor = $realTimeFactor
            EncodeSeconds = $encodeSeconds; TotalElapsedSeconds = [math]::Round($timer.Elapsed.TotalSeconds,1)
            EstimateSampleSeconds = $EstimateSampleSeconds; EstimateSampleElapsedSeconds = $estimateSampleElapsedSeconds
            EstimateRealtimeFactor = $estimateRealtimeFactor; EstimatedEncodeSeconds = $estimatedEncodeSeconds
            EstimatedBatchRemainingSeconds = $estimatedBatchRemainingSeconds; EstimatedBatchFinishAt = $estimatedBatchFinishAt
            EstimatedOutputMB = [math]::Round($estimatedOutputBytes/1MB,2); EstimatedReductionPercent = $estimatedReductionPercent
            ProjectedMinutesPerSourceHour = if ($realTimeFactor -gt 0) { [math]::Round(60 / $realTimeFactor,1) } else { 0 }
            Status = $status; SkipReason = $skipReason; Error = $errorText; ValidationLevel = $validationLevel
            FFmpegLog = if ($fileLogPath -and (Test-Path -LiteralPath $fileLogPath)) { $fileLogPath } else { "" }
            # V3.24.0 追加列（放末尾，既有列序不变，旧的 SPSS/Excel 视图仍能按列名读取）。
            ThumbnailMode = [string]$thumbMode
            ThumbnailSource = [string]$thumbSource
            ThumbnailBytes = if ($null -ne $thumbBytes) { [long]$thumbBytes } else { 0 }
            # P-001 追加列（放末尾，既有列序不变）：解码故障归因 source|output|unknown，空=没有失败。
            DecodeDefect = [string]$script:DecodeDefect
            AudioFallbackUsed = [bool]$script:DecodeAudioFallbackUsed
            # V3.29.112 追加列（放末尾）：HDR 只读标注，不改画面；SDR 记 sdr、HDR 记类型与峰值亮度。
            HdrKind = [string]$hdrKind
            HdrMasterDisplay = [string]$hdrMasterDisplay
            HdrMaxCll = [string]$hdrMaxCll
        }
        $script:Rows.Add($row)
        # V3.27.0：逐文件结局事件。分块组里先完成的文件不必等整组结束；组中途崩溃时，
        # 队列按这条事件保留它的真实状态，而不是把整组都改判中断。
        if ($script:QueueActive -and $status -ne "ABORTED") {
            Write-QueueProgress -Stage "file-done" -Percent 100 -Extra @{
                source = $File.FullName; index = $Index; total = $Total
                status = $status; skipReason = $skipReason
                output = $(if ($status -in @("SUCCESS","SKIPPED_EXISTS")) { $dest } else { "" })
                validationLevel = $validationLevel
            }
        }
        Save-Report
        if ($status -eq "ABORTED") {
            Write-Log "文件处理被中断（未提交输出）：$($File.FullName)" "WARN" "file-aborted" @{ source=$File.FullName; status=$status; index=$Index; total=$Total; reason="interrupted" }
        } elseif ($status -ne "SUCCESS" -and $status -notlike "SKIPPED*" -and $status -ne "PLANNED") {
            Write-Log "文件结束状态：$status | $($File.FullName)" "ERROR" "file-finish" @{ source=$File.FullName; status=$status; index=$Index; total=$Total; error=$errorText }
        } elseif ($status -like "SKIPPED*" -or $status -eq "PLANNED") {
            Write-Log ("文件结束状态：{0} | {1} | 原因：{2}" -f $status,(Split-Path -Leaf $File.FullName),$skipReason) "INFO" "file-finish" @{ source=$File.FullName; status=$status; index=$Index; total=$Total; reason=$skipReason }
        } else {
            Write-Log "文件处理完成：$($File.FullName)" "INFO" "file-finish" @{ source=$File.FullName; status=$status; index=$Index; total=$Total }
        }
}

function Get-GainPercent([long]$OutputBytes, [double]$SourceBytes) {
    # V3.29.141：收益门槛的统一口径（相对源文件缩减百分比，保留两位小数）。
    # 低收益重试循环、重叠校验预判与 Complete-OneVerify 门槛三处必须读同一个数，
    # 否则取整边界（如原始收益 49.999%、门槛 50%）会出现预判与门槛结论不一致。
    if ($SourceBytes -le 0) { return 0.0 }
    return [math]::Round((1 - ($OutputBytes / [double]$SourceBytes)) * 100, 2)
}

function Complete-OneVerify([hashtable]$Job) {
    # V3.29.134：从校验开始到发布完成的尾部流程。同步路径直接调用；重叠路径由
    # Complete-PendingOverlap 在下一个文件编码结束后把异步校验结果注入 $Job 再调用。
    foreach ($kv in @($Job.GetEnumerator())) {
        if ($kv.Key -eq 'Job' -or $kv.Key.StartsWith('__')) { continue }
        try { Set-Variable -Name $kv.Key -Value $kv.Value -Scope Local -ErrorAction Stop } catch { }
    }
    try {
        # V3.29.141：门槛判断前移到校验之前后，低收益跳过路径不会再经过下面的验证分支，
        # 归因必须在这里先清零；否则该行会继承上一个文件的 DecodeDefect / AudioFallbackUsed。
        $script:DecodeDefect = ""
        $script:DecodeAudioFallbackUsed = $false
        if ($Job.ContainsKey('__OverlapVerifyError') -and -not [string]::IsNullOrWhiteSpace([string]$Job['__OverlapVerifyError'])) {
            throw ("异步校验失败：{0}" -f [string]$Job['__OverlapVerifyError'])
        }
        # Gain gate, checked on the finished temp file and *before* publish: once Publish-Output has
        # moved the file and written a manifest, the only way back is -Overwrite. The temp size is the
        # real result (publish does not re-encode), so this is the same number the CSV would report.
        $tempBytes = [long](Get-Item -LiteralPath $temp).Length
        $gainPercent = Get-GainPercent -OutputBytes $tempBytes -SourceBytes $sourceBytes
        if ($MinGainPercent -gt 0 -and $gainPercent -lt $MinGainPercent) {
            # The row keeps the measured size so the CSV still shows "would have been X MB", while
            # Output stays empty (nothing was published) and the temp file is removed by the finally.
            $outBytes = $tempBytes
            $outMB = [math]::Round($tempBytes / 1MB, 2)
            $reduction = $gainPercent
            $largerThanSource = $tempBytes -gt $sourceBytes
            $status = "SKIPPED_NOT_SMALLER"
            $retryNote = if ($lowGainRetryCount -le 0) { "" } elseif ($lowGainRetryTrail.Count -gt 0) { "；已自动更激进重试 $lowGainRetryCount 次（$($lowGainRetryTrail -join '；')）仍不达标" } else { "；已自动更激进重试 $lowGainRetryCount 次但没产出更小的产物，仍不达标" }
            $skipReason = "GAIN_BELOW_THRESHOLD: source=$sourceBytes output=$tempBytes gain=$gainPercent% threshold=$MinGainPercent% retries=$lowGainRetryCount"
            $gainWord = if ($largerThanSource) { "压完反而比源大" } else { "只省了 $gainPercent%" }
            Write-Log ("跳过（收益不足）：{0} | 原因：{1}（源 {2:N2} MB → 产物 {3:N2} MB，{4:N2}%，门槛 {5}%）{6} | 不发布，源文件保持原样" -f $File.Name,$gainWord,$srcMB,$outMB,$gainPercent,$MinGainPercent,$retryNote) "WARN" "file-skipped-low-gain" @{ source=$File.FullName; output=$dest; sourceBytes=$sourceBytes; outputBytes=$tempBytes; gainPercent=$gainPercent; minGainPercent=$MinGainPercent; lowGainRetries=$lowGainRetryCount; status=$status } -Key -Tone warn
            return
        }

        if ($Job.ContainsKey('__OverlapVerifyResult')) {
            $script:DecodeDefect = [string]$Job['__OverlapDecodeDefect']
            $script:DecodeAudioFallbackUsed = [bool]$Job['__OverlapAudioFallbackUsed']
            $verify = $Job['__OverlapVerifyResult']
            $verifySeconds = [math]::Round([double]$Job['__OverlapVerifySeconds'], 2)
            $verifySharePercent = if (($encodeSeconds + $verifySeconds) -gt 0) { [math]::Round(($verifySeconds / ($encodeSeconds + $verifySeconds)) * 100, 1) } else { 0.0 }
            $script:VerifySecondsTotal += $verifySeconds
            Write-Log ("校验耗时 {0:N2}s（占编码+校验 {1:N1}%；重叠异步）" -f $verifySeconds,$verifySharePercent) "DEBUG" "validation-timing" @{ source=$File.FullName; index=$Index; total=$Total; verifySeconds=$verifySeconds; encodeSeconds=$encodeSeconds; verifySharePercent=$verifySharePercent }
        } else {
            $script:DecodeDefect = ""
            $script:DecodeAudioFallbackUsed = $false
            $verifyWatch = [Diagnostics.Stopwatch]::StartNew()
            try {
                $verify = Test-OutputMatchesPlan -File $File -Temp $temp -OutputWidth $outputWidth -OutputHeight $outputHeight -OutputProfile $outputProfile -BitDepth $bitDepth -Encoder $actualEncoder -SourceColorRange $sourceColorRange -Primaries $primaries -Transfer $transfer -ColorSpace $colorSpace -TransferTagDropped ([bool]$transferTagDropped) -Duration ([double]$duration) -Fps ([double]$fps) -AudioCount ([int]$audioCount) -SubtitleCount ([int]$subtitleCount) -ExpectThumbnail ([bool]($thumbStatus -eq "created")) -ThumbnailMaxEdge ([int]$ThumbnailMaxEdge) -ThumbnailRequireAspect ([bool]($thumbSource -eq "frame")) -ThumbnailSource ([string]$thumbSource) -NoDecodeVerify ([bool]$NoDecodeVerify) -VerifyTimeoutSeconds ([int]$VerifyTimeoutSeconds) -VerifyThreads ([int]$VerifyThreads) -NoProgress ([bool]$NoProgress) -Index $Index -Total $Total -Base $base
            } finally {
                $verifyWatch.Stop()
                $verifySeconds = [math]::Round($verifyWatch.Elapsed.TotalSeconds, 2)
                $verifySharePercent = if (($encodeSeconds + $verifySeconds) -gt 0) { [math]::Round(($verifySeconds / ($encodeSeconds + $verifySeconds)) * 100, 1) } else { 0.0 }
                $script:VerifySecondsTotal += $verifySeconds
                Write-Log ("校验耗时 {0:N2}s（占编码+校验 {1:N1}%）" -f $verifySeconds,$verifySharePercent) "DEBUG" "validation-timing" @{ source=$File.FullName; index=$Index; total=$Total; verifySeconds=$verifySeconds; encodeSeconds=$encodeSeconds; verifySharePercent=$verifySharePercent }
            }
        }
        if ($verify.PSObject.Properties['Cancelled'] -and $verify.Cancelled) {
            # V3.29.131：完整解码验证被取消单独返回，不进入收益判定/发布，也不记 FAILED。
            $script:QueueCancelRequested = $true
            try { if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force } } catch { Write-SwallowedException "delete-cancelled-temp" $_.Exception.Message }
            Write-Log "队列请求取消，丢弃本文件已完成但未通过校验的编码产物：$($File.Name)" "WARN" "queue-cancelled" @{ source=$File.FullName; index=$Index; total=$Total; phase="decode-verify" } -Key -Tone warn
            return
        }
        $outProbe = $verify.Probe
        $outVideo = $verify.Video
        $outDuration = $verify.Duration
        $outAudioCount = $verify.AudioCount
        $outSubtitleCount = $verify.SubtitleCount

        if (Test-QueueCancelled) {
            $script:QueueCancelRequested = $true
            try { if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force } } catch { Write-SwallowedException "delete-cancelled-temp" $_.Exception.Message }
            Write-Log "队列请求取消，丢弃本文件已验证但未发布的编码产物：$($File.Name)" "WARN" "queue-cancelled" @{ source=$File.FullName; index=$Index; total=$Total; phase="pre-publish" } -Key -Tone warn
            return
        }
        if ($null -ne $sourceShaTask) {
            # 编码前开始的后台哈希在这里收口：清单与发布前的复核都要这个值。
            $sourceSha256 = Complete-SourceHashAsync $sourceShaTask $File.FullName
            $sourceShaTask = $null
        }
        # publish and completed share the file-boundary percentage: the reader's last encode tick is
        # already (Index-1)+99.9%, so any value below Index would make the queue's progress bar go backwards.
        if ($script:QueueActive) { Write-QueueProgress -Stage "publish" -Percent ((($Index) / [math]::Max(1,$Total)) * 100.0) -Extra @{ encoder=$actualEncoder; sourceBytes=[long]$sourceBytes; source=$File.FullName; index=$Index; total=$Total } }
        $published = Publish-Output -File $File -Temp $temp -Dest $dest -ManifestPath $manifestPath -Overwrite ([bool]$overwriteThisFile) -SourceBytes ([long]$sourceBytes) -SourceLastWriteUtcTicks ([long]$sourceLastWriteUtcTicks) -SourceSha256 $sourceSha256 -SourceLockHeld ([bool]($sourceLockCanSkipRehash -and $null -ne $sourceReadLock)) -SourceSampleSha256 $sourceSampleSha256 -SourceSampleLockHeld ([bool]($sourceSampleLockCanSkipRehash -and $null -ne $sourceReadLock))
        $outBytes = $published.OutputBytes
        $outMB = $published.OutputMB
        if ($script:QueueActive) { Write-QueueProgress -Stage "completed" -Percent ((($Index) / [math]::Max(1,$Total)) * 100.0) -Extra @{ encoder=$actualEncoder; sourceBytes=[long]$sourceBytes; outputBytes=[long]$outBytes; source=$File.FullName; index=$Index; total=$Total; thumbnail=$(if ($thumbStatus -eq "created") { @{ source=[string]$thumbSource; width=[int]$thumbWidth; height=[int]$thumbHeight; bytes=[long]$thumbBytes } } else { $null }) } }
        if ($outBytes -gt 0 -and $sourceBytes -gt 0) {
            $ratio = [math]::Round($sourceBytes / $outBytes, 3)
            $reduction = [math]::Round((1 - ($outBytes / $sourceBytes)) * 100, 2)
            $largerThanSource = $outBytes -gt $sourceBytes
        }
        if ($largerThanSource) {
            # CRF is a quality target, not a size guarantee: already-efficient sources (low-bitrate
            # H.264, animation) can grow. Keep SUCCESS (the output is valid) but make it visible.
            Write-Log ("输出比源文件大：{0} | {1:N2} MB -> {2:N2} MB（{3:N2}%）；该文件白压，考虑跳过此内容或换更高 CRF" -f $dest,$srcMB,$outMB,$reduction) "WARN" "output-larger-than-source" @{ source=$File.FullName; output=$dest; sourceBytes=$sourceBytes; outputBytes=$outBytes; reductionPercent=$reduction }
        }
        if ($encodeResult.LastProgress -and $encodeResult.LastProgress.ContainsKey("frame")) {
            [void][long]::TryParse([string]$encodeResult.LastProgress["frame"], [ref]$encodedFrameCount)
        }
        if ($encodeSeconds -gt 0) {
            $realTimeFactor = [math]::Round($duration / $encodeSeconds, 3)
            if ($encodedFrameCount -gt 0) { $encodeFPS = [math]::Round($encodedFrameCount / $encodeSeconds, 2) }
            elseif ($fps -gt 0) { $encodeFPS = [math]::Round(($duration * $fps) / $encodeSeconds, 2) }
        }
        if ($duration -gt 0) { $outBitrateMbps = [math]::Round(($outBytes * 8 / $duration) / 1000000, 3) }
        $manifestEncoderParamHash = if ($requestedEncoder -eq "auto") {
            Get-StringSha256 (Get-EncoderParamSignature $actualEncoder $X265Pools $X265FrameThreads $requestedCrf $Profile $AmfRateControl ([bool]$AmfVbaq) ([bool]$AmfPreAnalysis) $AmfQuality $requestedAmfQpI $requestedAmfQpP)
        } else { $currentEncoderParamHash }
        $manifest = [ordered]@{
            kitVersion = $script:ManifestSchemaVersion
            source = $File.FullName
            sourceBytes = [long]$sourceBytes
            sourceLastWriteUtcTicks = [long]$sourceLastWriteUtcTicks
            # Empty in -ResumeFingerprint metadata mode and for the full hash in sample mode: the manifest
            # says which content fingerprint it carries through fingerprintMode (V3.29.147 adds
            # sourceSampleSha256 for sample), and a later stronger-mode run treats a missing value as
            # unverifiable instead of silently trusting it.
            sourceSha256 = [string]$sourceSha256
            sourceSampleSha256 = [string]$sourceSampleSha256
            fingerprintMode = [string]$ResumeFingerprint
            profile = $Profile
            encoder = $requestedEncoder
            actualEncoder = $actualEncoder
            outputMode = $OutputMode
            crf = $requestedCrf   # 请求值（续跑比对用）；重试后实际用的值在 effectiveCrf / amfQpI / amfQpP
            preset = $Preset
            maxHeight = $MaxHeight
            maxShortEdge = $MaxShortEdge
            # V3.29.129：报告 FrameRate 列读清单；以前清单不写帧率，jobs.csv 的 FrameRate 恒空。
            sourceFps = [math]::Round($fps, 3)
            outputDurationSeconds = [double]$outDuration
            outputCodec = [string](Get-ObjectField $outVideo[0] "codec_name" "")
            outputProfile = [string](Get-ObjectField $outVideo[0] "profile" "")
            outputPixelFormat = [string](Get-ObjectField $outVideo[0] "pix_fmt" "")
            outputAudioCount = [int]$outAudioCount
            outputSubtitleCount = [int]$outSubtitleCount
            # V3.24.0：视频流总数（含 attached_pic 封面）。旧清单没有这个字段，读取方必须按缺省处理，
            # 因此它只是记录，不参与复用判定。
            outputVideoStreamCount = [int]$verify.VideoStreamCount
            # 封面决策全部可选，旧清单缺失即"没有封面信息"（D1：不升 kitVersion，靠字段存在性判断）。
            thumbnailMode = [string]$effectiveThumbnail
            thumbnailSource = [string]$thumbSource
            thumbnailStatus = [string]$thumbStatus
            thumbnailWidth = [int]$thumbWidth
            thumbnailHeight = [int]$thumbHeight
            thumbnailBytes = [long]$thumbBytes
            thumbnailParamHash = [string]$currentThumbnailParamHash
            x265Pools = $X265Pools
            x265FrameThreads = $X265FrameThreads
            # Rate control is recorded separately from crf: for AMF, crf is a QP baseline (cqp) or the
            # qvbr quality level, and a reader must not compare it to an x265 CRF.
            rateControl = if ($actualEncoder -eq "amf-hevc") { if ($AmfRateControl -eq "qvbr") { "QVBR" } else { "CQP" } } else { "CRF" }
            amfRateControl = $AmfRateControl
            amfQuality = $AmfQuality
            amfQpI = $AmfQpI
            amfQpP = $AmfQpP
            effectiveCrf = [int]$CRF
            lowGainRetriesAdopted = [int]$lowGainRetryTrail.Count
            interlacePolicy = $InterlacePolicy
            amfVbaq = [bool]$AmfVbaq
            amfPreAnalysis = [bool]$AmfPreAnalysis
            decoderThreads = $DecoderThreads
            filterThreads = $FilterThreads
            verifyThreads = $VerifyThreads
            encoderParamHash = $manifestEncoderParamHash
            audioPolicyVersion = [string]$script:AudioPolicyVersion
            sourceWidth = $width
            sourceHeight = $height
            # Display geometry is stored explicitly: coded dimensions alone cannot reproduce the
            # resolution class of an anamorphic or rotated source (1280x720 SAR 2:1 is a 2560x720
            # clip). Resume reads these back so run N and run N+1 report the same numbers.
            sourceSar = [string](Get-ObjectField $v "sample_aspect_ratio" "1:1")
            sourceRotation = [double][math]::Round([double]$rotation, 3)
            sourceDisplayWidth = [int]$displayWidth
            sourceDisplayHeight = [int]$displayHeight
            sourceResolutionClass = [string]$resolutionClass
            outputWidth = $outputWidth
            outputHeight = $outputHeight
            bitDepth = $bitDepth
            # V3.29.112：HDR 只读标注（kind= hdr10|hlg|dolby-vision|hdr-side-data-only|sdr）。旧清单没有这三个
            # 字段，读取方按缺省处理即可；它们不进 encoderParamHash，不会让存量产物被判成需要重压。
            hdrKind = [string]$hdrKind
            hdrMasterDisplay = [string]$hdrMasterDisplay
            hdrMaxCll = [string]$hdrMaxCll
            outputBytes = [long]$outBytes
            ffmpegVersion = [string]$script:FFmpegVersion
            completedAt = (Get-Date).ToString("o")
            # Verification tier. Older manifests have no such keys and are reported as UNKNOWN,
            # never as "full decode passed": -NoDecodeVerify skips the full read by design, and the
            # resume path must not upgrade that skip into a claim it cannot back.
            validationVersion = 1
            structureVerified = $true
            fullDecodeVerified = (-not $NoDecodeVerify)
            fullDecodeVerifiedAt = if ($NoDecodeVerify) { $null } else { (Get-Date).ToString("o") }
            decodeVerifySkipped = [bool]$NoDecodeVerify
            verifySeconds = $verifySeconds
            verifySharePercent = $verifySharePercent
        }
        $manifestTemp = $manifestPath + ".partial"
        Register-QueueTemp -Path $manifestTemp
        $manifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $manifestTemp -Encoding UTF8
        Move-Item -LiteralPath $manifestTemp -Destination $manifestPath -Force
        $outputVideoBitrate = Convert-ToInvariantDouble (Get-ObjectField $outVideo[0] "bit_rate")
        if ($outputVideoBitrate -gt 0) { $outVideoBitrateMbps = [math]::Round(($outputVideoBitrate / 1000000), 3) }
        $status = "SUCCESS"
        # SUCCESS with -NoDecodeVerify is a structured-only archive: the row and the manifest both
        # say so, and the summary counts it apart from full-decode-verified outputs.
        $validationLevel = if ($NoDecodeVerify) { "STRUCTURE_ONLY" } else { "FULL_DECODE" }
        $estimateNote = if ($estimateCountedInBatchTotal -and $estimatedEncodeSeconds -gt 0) { " | 估时 {0}（实际 {1}，偏差 {2:N0}%）" -f (Format-Clock $estimatedEncodeSeconds),(Format-Clock ($encodeSeconds + $estimateSampleElapsedSeconds)),((($encodeSeconds + $estimateSampleElapsedSeconds) - $estimatedEncodeSeconds) / $estimatedEncodeSeconds * 100) } else { "" }
        $thumbNote = if ($thumbStatus -eq "created") { " | 封面={0}x{1}/{2}KB" -f $thumbWidth,$thumbHeight,[math]::Round($thumbBytes / 1KB, 0) } else { "" }
        Write-Log ("成功：{0} | 压缩率 {1:N2}%（{2:N2} MB → {3:N2} MB，压缩比 {4}:1）| 编码器={5} | {6:N2} FPS | 实时倍速 {7:N2}x | 验证={8}{9}{10} | 输出={11}" -f (Split-Path -Leaf $dest),$reduction,$srcMB,$outMB,$ratio,$actualEncoder,$encodeFPS,$realTimeFactor,$validationLevel,$estimateNote,$thumbNote,$dest) "INFO" "file-success" @{ source=$File.FullName; output=$dest; status="SUCCESS"; index=$Index; total=$Total; resolutionClass=$resolutionClass; outputResolutionClass=$outputResolutionClass; width=$width; height=$height; displayWidth=$displayWidth; displayHeight=$displayHeight; outputWidth=$outputWidth; outputHeight=$outputHeight; bitDepth=$bitDepth; pixelFormat=$pixelFormat; sourceBytes=$sourceBytes; outputBytes=$outBytes; reductionPercent=$reduction; compressionRatio=$ratio; framesEncoded=$encodedFrameCount; encodeFPS=$encodeFPS; realtimeFactor=$realTimeFactor; encodeSeconds=$encodeSeconds; verifySeconds=$verifySeconds; verifySharePercent=$verifySharePercent; validationLevel=$validationLevel; actualEncoder=$actualEncoder; thumbnailMode=[string]$thumbMode; thumbnailSource=[string]$thumbSource; thumbnailStatus=[string]$thumbStatus; thumbnailWidth=[int]$thumbWidth; thumbnailHeight=[int]$thumbHeight; thumbnailBytes=[long]$thumbBytes; estimatedEncodeSeconds=$estimatedEncodeSeconds; estimateDeviationPercent=$(if ($estimateCountedInBatchTotal -and $estimatedEncodeSeconds -gt 0) { [math]::Round((($encodeSeconds + $estimateSampleElapsedSeconds) - $estimatedEncodeSeconds) / $estimatedEncodeSeconds * 100,0) } else { $null }); ffmpegLog=$fileLogPath } -Key -Tone ok
    }
    catch {
        $catchRan = $true
        $errorText = $_.Exception.Message
        # A probe that timed out means the medium itself is not answering; re-probing it in the
        # finally block for a resolution class would double the stall per file for nothing.
        if ($errorText -match "ffprobe 探测超时") { $probeTimedOut = $true }
        if ($errorText -like "ffprobe 不是媒体文件*") {
            # Ambiguous extensions (.ts/.mpe) and broken downloads land here: it is a skip, not a
            # failure, so the batch exit code stays 0 for a directory that merely contains non-media.
            $status = "SKIPPED_NOT_MEDIA"
            $skipReason = "not-media"
            Write-Log "跳过（不是媒体文件）：$($File.FullName)" "WARN" "file-skip-not-media" @{ source=$File.FullName; status=$status; index=$Index; total=$Total; error=$errorText }
        } else {
            Write-Log ("失败：{0} | 原因：{1} | 日志：{2}" -f $File.Name,$errorText,$fileLogPath) "ERROR" "file-failed" @{ source=$File.FullName; output=$dest; status="FAILED"; index=$Index; total=$Total; error=$errorText; ffmpegLog=$fileLogPath }
        }
    }
    finally {
        # V3.29.142：收尾段会改写 status/skipReason/outBytes 等字段；把结果写回同一个显式任务对象，
        # 再交给 epilogue。epilogue 只读这份任务对象，不再重新抓调用者局部变量。
        foreach ($jobKey in @($Job.Keys)) {
            try {
                $jobValue = Get-Variable -Name $jobKey -Scope Local -ValueOnly -ErrorAction Stop
                $Job[$jobKey] = $jobValue
            } catch { }
        }
        Invoke-OneEpilogue $Job
    }
}

function Complete-PendingOverlap {
    # 单待校验槽位：join 上一个文件的异步校验并把结果交给 Complete-OneVerify 发布；
    # 没有待校验文件时是空操作。
    if ($null -eq $script:PendingOverlap) { return }
    $pending = $script:PendingOverlap
    # 槽位要等 join 结束再清空：Ctrl+C 恰好落在等待期间时，主脚本的 finally 还要靠它找到
    # 待校验句柄并做中断收口（Stop-PendingOverlap）。
    try { $joined = Wait-VideoVerifyAsync -Handle $pending.Handle }
    catch { $joined = @{ Ok = $false; Error = $_.Exception.Message; Seconds = 0.0; Verify = $null; DecodeDefect = ""; AudioFallbackUsed = $false } }
    $script:PendingOverlap = $null
    $job = $pending.Job
    if ($joined.Ok) {
        $job['__OverlapVerifyResult'] = $joined.Verify
        $job['__OverlapVerifySeconds'] = [double]$joined.Seconds
        $job['__OverlapDecodeDefect'] = [string]$joined.DecodeDefect
        $job['__OverlapAudioFallbackUsed'] = [bool]$joined.AudioFallbackUsed
    } else {
        $job['__OverlapVerifyError'] = [string]$joined.Error
    }
    Write-Log ("重叠校验加入：{0} | 结果={1} | 异步耗时 {2:N2}s" -f (Split-Path -Leaf ([string]$pending.Source)), $(if ($joined.Ok) { "ok" } else { "failed" }), [double]$joined.Seconds) "DEBUG" "overlap-verify-joined" @{ source=$pending.Source; index=$pending.Index; ok=[bool]$joined.Ok; verifySeconds=[double]$joined.Seconds; error=[string]$joined.Error }
    Complete-OneVerify $job
}

function Complete-PendingOverlapIfReady {
    # V3.29.142（阶段4）：编码循环里的非阻塞检查。上一个文件的异步校验已完成就立刻 join + 发布，
    # 不再等当前文件编码和低收益重试全部结束（长片时那个空窗等于整个下一文件的编码时间）。
    # 未完成时只读一个 IsCompleted，不进等待；异常按"未完成"处理，留给文件边界的 Complete-PendingOverlap 收口。
    if ($null -eq $script:PendingOverlap) { return $false }
    $handle = $script:PendingOverlap.Handle
    $ready = $false
    try {
        $ready = ($null -ne $handle) -and ($null -ne $handle.AsyncResult) -and [bool]$handle.AsyncResult.IsCompleted
    } catch {
        $ready = $false
    }
    if (-not $ready) { return $false }
    Complete-PendingOverlap
    return $true
}

function Stop-PendingOverlap {
    # V3.29.141：中断收口（Ctrl+C / 终止错误）。待校验文件还没发布，后台校验可能仍在跑：
    # 先让后台校验取消并等它退出（避免残留 ffmpeg 解码进程与 verify-async 临时日志），
    # 再把该文件按 ABORTED 记账并走统一 epilogue 清理临时产物、源读锁与目标互斥量。
    if ($null -eq $script:PendingOverlap) { return }
    $pending = $script:PendingOverlap
    $script:PendingOverlap = $null
    try { [void](Stop-VideoVerifyAsync -Handle $pending.Handle) } catch { Write-SwallowedException "stop-pending-overlap-verify" $_.Exception.Message }
    $script:DecodeDefect = ""
    $script:DecodeAudioFallbackUsed = $false
    $job = $pending.Job
    $job['status'] = "ABORTED"
    $job['catchRan'] = $false
    $job['errorText'] = ""
    $job['skipReason'] = "interrupted"
    try { Invoke-OneEpilogue $job } catch { Write-SwallowedException "pending-overlap-abort-epilogue" $_.Exception.Message }
    Write-Log ("待校验文件因中断丢弃：{0}（后台校验已停止，未提交输出）" -f [string]$pending.Source) "WARN" "overlap-verify-aborted" @{ source=$pending.Source; index=$pending.Index; status="ABORTED" }
}

function Invoke-One([System.IO.FileInfo]$File, [int]$Index = 1, [int]$Total = 1) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $encodeTimer = $null
    # Same derivation as Assert-NoOutputCollision; do not duplicate the naming rule here.
    $target = Get-OutputTarget $File
    $base = $target.Base
    $dest = ""; $temp = ""; $fileLogPath = ""; $manifestPath = ""
    $outputMutex = $null; $ownsOutputMutex = $false
    $status = "FAILED"
    $errorText = ""
    $skipReason = ""
    $sourceBytes = 0.0
    $sourceLastWriteUtcTicks = 0L
    $srcMB = 0.0
    $outMB = 0.0; $outBytes = 0.0; $ratio = 0.0; $reduction = 0.0; $width = 0; $height = 0
    $fps = 0.0; $duration = 0.0; $encodeSeconds = 0.0; $realTimeFactor = 0.0; $encodeFPS = 0.0; $encodedFrameCount = 0L
    $outBitrateMbps = 0.0; $outVideoBitrateMbps = 0.0; $sourceVideoBitrateMbps = 0.0
    $sourceBitrateBasis = "unavailable"
    $sourceCodec = ""; $pixelFormat = ""; $audioCount = 0; $subtitleCount = 0
    # Initialize every value consumed by finally/reporting: strict mode must not mask the original error.
    $rotation = 0.0; $displayWidth = 0; $displayHeight = 0; $displaySar = 1.0
    $resolutionClass = ""; $outputResolutionClass = ""; $validationLevel = ""; $outputWidth = 0; $outputHeight = 0
    $probeTimedOut = $false
    # V3.29.112：HDR 只读标注。三个值只进 CSV/清单/事件，不进 encoderParamHash，也不改画面；
    # 在这里先给默认值，早期失败（探测超时、非媒体文件）的行也要能写出这三列。
    $hdrKind = ""; $hdrMasterDisplay = ""; $hdrMaxCll = ""
    $catchRan = $false
    $sourceSha256 = ""
    $sourceShaTask = $null
    # V3.29.131：hash 模式下编码前持有的源文件只读排他句柄（FileShare.Read），发布完成后释放。
    $sourceReadLock = $null
    $sourceLockCanSkipRehash = $false
    # V3.29.147：sample 口径的抽样内容指纹（头/中/尾各 1 MiB）与“锁内取得、可跳过发布前复核”标记。
    $sourceSampleSha256 = ""
    $sourceSampleLockCanSkipRehash = $false
    $bitDepth = 0; $chromaSubsampling = ""; $outputPixelFormat = ""; $outputProfile = ""
    $transfer = ""; $primaries = ""; $colorSpace = ""; $codecTag = ""; $rawBits = 0
    $transferTagDropped = $false
    $largerThanSource = $false
    $requestedEncoder = $Encoder
    $actualEncoder = $Encoder
    $estimatedEncodeSeconds = 0.0; $estimateRealtimeFactor = 0.0; $estimateSampleElapsedSeconds = 0.0; $estimatedOutputBytes = 0.0; $estimatedReductionPercent = 0.0
    $estimatedBatchRemainingSeconds = 0.0; $estimatedBatchFinishAt = ""; $estimateCountedInBatchTotal = $false
    # V3.29.132（P2-2）：本文件完整校验（结构比对 + 完整解码/音频兜底）耗时与占编码+校验的比例；
    # 供"编码与校验重叠"决策前从日志/summary 统计校验时间占比，不改 CSV 列契约。
    $verifySeconds = 0.0; $verifySharePercent = 0.0
    # V3.29.103：按上一个文件的越线情况决定本文件要不要降档。必须在 $currentEncoderParamHash
    # 与 $requested* 之前落定——清单里的 crf/QP、CSV、ffmpeg 参数三处必须读同一个值，否则续跑判定
    # 与产物参数会对不上。降档值的语义是"请求参数"：这份产物就是按这个质量做的。
    if ($GpuUtilDownshift) {
        $highInLastFile = ($script:GpuUtilHighCount - $script:GpuUtilHighCountAtFileStart) -gt 0
        $downshiftState = Get-GpuDownshiftUpdate -HighInFile $highInLastFile -Streak $script:GpuDownshiftStreak `
            -Steps $script:GpuDownshiftSteps -AfterFiles $GpuUtilDownshiftAfterFiles -MaxSteps $GpuUtilDownshiftMaxSteps
        $script:GpuDownshiftStreak = $downshiftState.Streak
        $script:GpuDownshiftSteps = $downshiftState.Steps
        $script:GpuUtilHighCountAtFileStart = $script:GpuUtilHighCount
        # V3.29.106：降档是"持久偏移"，不是"触发那一次加一次"。
        # $AmfQpI/$AmfQpP/$CRF 在 Invoke-One 里是局部变量，每调用一次都从脚本级基线重新读，所以偏移必须
        # 每个文件都按"累计档数 × 每档步长"重算；写在 Downshifted 分支里只有触发那个文件生效，
        # 下一个文件就退回基线（真机 4K 长片实测：第 2 档仍是 QP 28/30、再下个文件退回 24/26）。
        if ($script:GpuDownshiftSteps -gt 0) {
            $downshiftQpOffset = $script:GpuDownshiftSteps * $GpuUtilDownshiftQpStep
            $downshiftCrfOffset = $script:GpuDownshiftSteps * $GpuUtilDownshiftCrfStep
            $AmfQpI = [math]::Min(51, [int]$AmfQpI + $downshiftQpOffset)
            $AmfQpP = [math]::Min(51, [int]$AmfQpP + $downshiftQpOffset)
            $CRF = [math]::Min(51, [int]$CRF + $downshiftCrfOffset)
        }
        if ($downshiftState.Downshifted) {
            $script:GpuDownshiftCount++
            Write-Log ("连续 {0} 个文件 GPU 占用越线，对后续文件降档第 {1}/{2} 档：AMF QP {3}/{4}、x265 CRF {5} | 本文件 {6}/{7}" -f $GpuUtilDownshiftAfterFiles,$script:GpuDownshiftSteps,$GpuUtilDownshiftMaxSteps,$AmfQpI,$AmfQpP,$CRF,$Index,$Total) "WARN" "gpu-util-downshift" @{ source=$File.FullName; index=$Index; total=$Total; steps=$script:GpuDownshiftSteps; maxSteps=$GpuUtilDownshiftMaxSteps; amfQpI=$AmfQpI; amfQpP=$AmfQpP; crf=$CRF } -Key -Tone warn
        }
    }
    $currentEncoderParamHash = Get-StringSha256 (Get-EncoderParamSignature $Encoder $X265Pools $X265FrameThreads $CRF $Profile $AmfRateControl ([bool]$AmfVbaq) ([bool]$AmfPreAnalysis) $AmfQuality $AmfQpI $AmfQpP)
    # V3.29.12：低收益重试会就地抬高 $CRF/$AmfQpI/$AmfQpP。清单里的 crf 与 encoderParamHash 必须仍是"请求值"，
    # 否则同参数续跑会把重试产物判成 SKIPPED_STALE_EXISTING（x265 比对 crf，auto 比对重算的指纹）；
    # 实际生效的值另记在 effectiveCrf / amfQpI / amfQpP。
    $requestedCrf = [int]$CRF; $requestedAmfQpI = [int]$AmfQpI; $requestedAmfQpP = [int]$AmfQpP
    $scaleFilter = ""; $needScale = $false; $sourceColorRange = ""
    # 封面临时文件路径：finally 里无条件引用，必须先初始化（strict mode 下未定义会盖掉原始异常）。
    $thumbCoverPath = ""; $thumbSource = "none"; $thumbStatus = "none"; $thumbBytes = 0L
    $thumbWidth = 0; $thumbHeight = 0; $thumbMode = [string]$Thumbnail
    # V3.29.11：-CoverPolicy 只在 -Thumbnail auto 时改写"源有封面怎么办"，其余取值原样透传。
    # 落到 effectiveThumbnail 上再参与指纹/清单/封面决策，既有清单口径（thumbnailParamHash）不变。
    $effectiveThumbnail = if ($Thumbnail -eq "auto" -and $CoverPolicy -eq "overwrite") { "frame" } else { [string]$Thumbnail }
    $thumbMode = [string]$effectiveThumbnail
    # 封面指纹独立于 encoderParamHash（D2）：改封面参数只影响封面决策与 WARN，不触发重压。
    $currentThumbnailParamHash = Get-StringSha256 (Get-ThumbnailParamSignature $effectiveThumbnail $ThumbnailPercent $ThumbnailMaxEdge $ThumbnailQuality)


    # V3.29.142（阶段3）：显式任务对象需要这些字段在任意早期 return 的 finally 里都已初始化（StrictMode 不允许未赋值变量）。
    $encodeResult = $null
    $lowGainRetryCount = 0
    $lowGainRetryTrail = [System.Collections.Generic.List[string]]::new()
    $overwriteThisFile = $false
    $v = $null

    # 显式任务对象构建器：这里逐个列出收尾段会读取的全部变量，调用时立即取值；
    # 延迟发布（重叠校验）持有的是这份快照，而不是调用者作用域的引用。
    $makeJob = {
        New-VideoJob `
            -actualEncoder $actualEncoder `
            -AmfQpI $AmfQpI `
            -AmfQpP $AmfQpP `
            -audioCount $audioCount `
            -base $base `
            -bitDepth $bitDepth `
            -catchRan $catchRan `
            -chromaSubsampling $chromaSubsampling `
            -colorSpace $colorSpace `
            -CRF $CRF `
            -currentEncoderParamHash $currentEncoderParamHash `
            -currentThumbnailParamHash $currentThumbnailParamHash `
            -dest $dest `
            -displayHeight $displayHeight `
            -displayWidth $displayWidth `
            -duration $duration `
            -effectiveThumbnail $effectiveThumbnail `
            -encodedFrameCount $encodedFrameCount `
            -encodeFPS $encodeFPS `
            -encodeResult $encodeResult `
            -encodeSeconds $encodeSeconds `
            -errorText $errorText `
            -estimateCountedInBatchTotal $estimateCountedInBatchTotal `
            -estimatedBatchFinishAt $estimatedBatchFinishAt `
            -estimatedBatchRemainingSeconds $estimatedBatchRemainingSeconds `
            -estimatedEncodeSeconds $estimatedEncodeSeconds `
            -estimatedOutputBytes $estimatedOutputBytes `
            -estimatedReductionPercent $estimatedReductionPercent `
            -estimateRealtimeFactor $estimateRealtimeFactor `
            -estimateSampleElapsedSeconds $estimateSampleElapsedSeconds `
            -File $File `
            -fileLogPath $fileLogPath `
            -fps $fps `
            -hdrKind $hdrKind `
            -hdrMasterDisplay $hdrMasterDisplay `
            -hdrMaxCll $hdrMaxCll `
            -height $height `
            -Index $Index `
            -largerThanSource $largerThanSource `
            -lowGainRetryCount $lowGainRetryCount `
            -lowGainRetryTrail $lowGainRetryTrail `
            -manifestPath $manifestPath `
            -outBitrateMbps $outBitrateMbps `
            -outBytes $outBytes `
            -outMB $outMB `
            -outputHeight $outputHeight `
            -outputMutex $outputMutex `
            -outputProfile $outputProfile `
            -outputResolutionClass $outputResolutionClass `
            -outputWidth $outputWidth `
            -outVideoBitrateMbps $outVideoBitrateMbps `
            -overwriteThisFile $overwriteThisFile `
            -ownsOutputMutex $ownsOutputMutex `
            -pixelFormat $pixelFormat `
            -primaries $primaries `
            -probeTimedOut $probeTimedOut `
            -ratio $ratio `
            -realTimeFactor $realTimeFactor `
            -reduction $reduction `
            -requestedAmfQpI $requestedAmfQpI `
            -requestedAmfQpP $requestedAmfQpP `
            -requestedCrf $requestedCrf `
            -requestedEncoder $requestedEncoder `
            -resolutionClass $resolutionClass `
            -rotation $rotation `
            -scaleFilter $scaleFilter `
            -sourceBitrateBasis $sourceBitrateBasis `
            -sourceBytes $sourceBytes `
            -sourceCodec $sourceCodec `
            -sourceColorRange $sourceColorRange `
            -sourceLastWriteUtcTicks $sourceLastWriteUtcTicks `
            -sourceLockCanSkipRehash $sourceLockCanSkipRehash `
            -sourceReadLock $sourceReadLock `
            -sourceSampleLockCanSkipRehash $sourceSampleLockCanSkipRehash `
            -sourceSampleSha256 $sourceSampleSha256 `
            -sourceVideoBitrateMbps $sourceVideoBitrateMbps `
            -skipReason $skipReason `
            -sourceSha256 $sourceSha256 `
            -sourceShaTask $sourceShaTask `
            -srcMB $srcMB `
            -status $status `
            -subtitleCount $subtitleCount `
            -temp $temp `
            -thumbBytes $thumbBytes `
            -thumbCoverPath $thumbCoverPath `
            -thumbHeight $thumbHeight `
            -thumbMode $thumbMode `
            -thumbSource $thumbSource `
            -thumbStatus $thumbStatus `
            -thumbWidth $thumbWidth `
            -timer $timer `
            -Total $Total `
            -transfer $transfer `
            -transferTagDropped $transferTagDropped `
            -AmfPreAnalysis $AmfPreAnalysis `
            -AmfQuality $AmfQuality `
            -AmfRateControl $AmfRateControl `
            -AmfVbaq $AmfVbaq `
            -DecoderThreads $DecoderThreads `
            -EstimateSampleSeconds $EstimateSampleSeconds `
            -FilterThreads $FilterThreads `
            -InterlacePolicy $InterlacePolicy `
            -KeepFailedTemp $KeepFailedTemp `
            -MaxHeight $MaxHeight `
            -MaxShortEdge $MaxShortEdge `
            -MinGainPercent $MinGainPercent `
            -NoDecodeVerify $NoDecodeVerify `
            -NoProgress $NoProgress `
            -OutputMode $OutputMode `
            -Preset $Preset `
            -Profile $Profile `
            -ResumeFingerprint $ResumeFingerprint `
            -ThumbnailMaxEdge $ThumbnailMaxEdge `
            -VerifyThreads $VerifyThreads `
            -VerifyTimeoutSeconds $VerifyTimeoutSeconds `
            -X265FrameThreads $X265FrameThreads `
            -X265Pools $X265Pools `
            -v $v `
            -verifySeconds $verifySeconds `
            -verifySharePercent $verifySharePercent `
            -validationLevel $validationLevel `
            -width $width
    }

    $handedOffToPipeline = $false
    try {
        # Snapshot the source before creating the matching output subtree. This keeps source-size
        # statistics available even when a destination subdirectory cannot be created.
        $File.Refresh()
        if (-not $File.Exists) { throw "扫描后源文件已不存在：$($File.FullName)" }
        $sourceBytes = [double]$File.Length
        $sourceLastWriteUtcTicks = [long]$File.LastWriteTimeUtc.Ticks
        $srcMB = [math]::Round($sourceBytes / 1MB, 2)
        # The current file's remaining time is tracked separately in the progress loop.
        $script:PendingSourceBytes = [math]::Max(0.0, [double]$script:PendingSourceBytes - $sourceBytes)


        # Resolve/create per-source output paths inside the guarded block: an inaccessible output
        # subdirectory must be recorded as a per-file failure, not abort the whole batch.
        $relative = $target.RelativePath
        $destDir = $target.DestDir
        # -Plan 是"只报告、不落盘"：不建输出子目录，避免干跑在归档树上留下空目录。
        if (-not $Plan) { [void][IO.Directory]::CreateDirectory($destDir) }
        $dest = $target.Dest
        $temp = $target.Temp
        # 登记临时产物：被队列强杀时本脚本的 finally 不会执行，只有登记过的路径能被队列安全清掉。
        # 只登记 *.partial* 命名的路径，队列侧还会再校验一次文件名，绝不按通配扫描删文件。
        Register-QueueTemp -Path $temp
        $fileLogName = ("{0:D5}_{1}.ffmpeg.log" -f $Index, ($base -replace '[^\w\.-]','_'))
        $fileLogPath = Join-Path $script:FfmpegLogDir $fileLogName
        $manifestPath = $target.Manifest


        # A named mutex prevents two PowerShell processes from writing the same output/temp file.
        $hashProvider = [Security.Cryptography.SHA256]::Create()
        try {
            $destHashBytes = $hashProvider.ComputeHash([Text.Encoding]::UTF8.GetBytes($dest.ToLowerInvariant()))
            $destHash = ([BitConverter]::ToString($destHashBytes)).Replace("-","")
        } finally { $hashProvider.Dispose() }
        # Global\ spans the whole machine (Task Scheduler vs interactive session); Local\ only
        # spans one logon session. Accounts without SeCreateGlobalPrivilege fall back to Local
        # instead of failing the file outright.
        $mutexName = "Global\FFmpegBatch_" + $destHash
        try {
            $outputMutex = [System.Threading.Mutex]::new($false, $mutexName)
        } catch {
            $mutexName = "Local\FFmpegBatch_" + $destHash
            Write-Log "无法创建全局互斥体（$($_.Exception.Message)），退回登录会话级 Local 互斥：$dest" "WARN" "mutex-global-fallback" @{ source=$File.FullName; output=$dest }
            $outputMutex = [System.Threading.Mutex]::new($false, $mutexName)
        }
        try { $ownsOutputMutex = $outputMutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $ownsOutputMutex = $true }
        if (-not $ownsOutputMutex) {
            $status = "SKIPPED_LOCKED"
            $skipReason = "OUTPUT_IS_BEING_PROCESSED_BY_ANOTHER_INSTANCE"
            Write-Log "跳过（另一个 FFmpeg 批处理实例正在处理同一目标）：$dest" "WARN" "file-skip-locked" @{ source=$File.FullName; output=$dest; status=$status; index=$Index; total=$Total }
            return
        }


        # V3.29.16：没有清单的同名产物不再让整批终止（见 Assert-NoOutputCollision），也绝不因为
        # -Overwrite 就覆盖它：那个文件可能是用户真正的 HEVC 源（movie.mp4 旁边的 movie.hevc.mp4），
        # 整批重压时被顺手换掉就是不可逆的数据丢失。逐文件跳过，出路是"只删这一个文件后重跑"。
        # V3.29.17：-ReplaceUntracked 是这条路唯一的显式放行——它替用户承担"这个文件不是源"的判断，
        # 只对当前文件生效（同批其它文件照旧跳过），发布仍走临时文件 + 原子替换，失败会回滚。
        $untrackedExisting = $script:SourceOutputMode -and (Test-Path -LiteralPath $dest) -and
            -not (Test-Path -LiteralPath (Get-ExistingManifestPath $dest $manifestPath))
        $replaceUntrackedHere = $untrackedExisting -and [bool]$ReplaceUntracked
        if ($untrackedExisting -and $script:ManifestChainState -eq 'conflict') {
            # V3.29.59：矛盾清单不算"没有清单"的另一种运气——先说清为什么不认，再走原来的出路。
            $skipReason = "EXISTING_OUTPUT_MANIFESTS_CONFLICT"
            Write-Log "目标文件的多份来源清单互相矛盾（$($script:ManifestChainConflict)）；按未托管处理（即使给了 -Overwrite 也不覆盖）：$dest" "WARN" "file-skip-manifest-conflict" @{ source=$File.FullName; output=$dest; detail=$script:ManifestChainConflict; index=$Index; total=$Total }
        }
        if ($untrackedExisting -and -not $replaceUntrackedHere -and $Overwrite) {
            $status = "SKIPPED_UNTRACKED_EXISTING"
            if ($skipReason -ne "EXISTING_OUTPUT_MANIFESTS_CONFLICT") { $skipReason = "EXISTING_OUTPUT_HAS_NO_PROVENANCE_SIDECAR" }
            Write-Log "目标文件缺少本工程来源清单，即使给了 -Overwrite 也不覆盖（可能是同名源文件）；确认要重压时只删除这一个输出文件后重跑，或显式加 -ReplaceUntracked：$dest" "WARN" "file-skip-untracked-overwrite" @{ source=$File.FullName; output=$dest; status=$status; index=$Index; total=$Total }
            return
        }
        if ($replaceUntrackedHere) {
            Write-Log "按 -ReplaceUntracked 替换没有来源清单的同名产物（源文件不动）：$dest" "WARN" "file-replace-untracked" @{ source=$File.FullName; output=$dest; status="REPLACING_UNTRACKED"; index=$Index; total=$Total }
        }
        $overwriteThisFile = [bool]$Overwrite -or $replaceUntrackedHere

        if ((Test-Path -LiteralPath $dest) -and -not $overwriteThisFile) {
            $existing = Test-ExistingOutput -File $File -Dest $dest -ManifestPath $manifestPath -SourceBytes ([long]$sourceBytes) -CurrentEncoderParamHash ([string]$currentEncoderParamHash) -CurrentThumbnailParamHash ([string]$currentThumbnailParamHash) -ThumbnailMode ([string]$effectiveThumbnail) -ResumeFingerprint $ResumeFingerprint -Index $Index -Total $Total
            if ($existing.PSObject.Properties['Cancelled'] -and $existing.Cancelled) {
                # V3.29.131：既有产物解码验证期间被取消。保持 status=FAILED 不动（finally 归为
                # ABORTED），不写 SKIPPED_INVALID_EXISTING，也不算失败。
                $script:QueueCancelRequested = $true
                Write-Log "队列请求取消，本文件在既有产物验证阶段中止：$($File.Name)" "WARN" "queue-cancelled" @{ source=$File.FullName; index=$Index; total=$Total; phase="existing-decode-verify" } -Key -Tone warn
                return
            }
            if ($null -ne $existing.Status) { $status = $existing.Status }
            if ($null -ne $existing.SkipReason) { $skipReason = $existing.SkipReason }
            foreach ($metricName in $existing.Metrics.Keys) { Set-Variable -Name $metricName -Value $existing.Metrics[$metricName] }
            return
        }


        $requestedRateControl = if ($Encoder -eq "auto") { "AUTO(per-file AMF/CRF)" } elseif ($Encoder -eq "amf-hevc") { if ($AmfRateControl -eq "qvbr") { "QVBR" } else { "CQP" } } else { "CRF" }
        Write-Log "开始：$($File.FullName) | Profile=$Profile | 请求编码器=$Encoder | 速率控制策略=$requestedRateControl | 文件 $Index/$Total" "INFO" "file-start" @{ source=$File.FullName; output=$dest; index=$Index; total=$Total; sourceBytes=$File.Length; requestedEncoder=$Encoder; requestedRateControl=$requestedRateControl; amfQuality=$AmfQuality; amfQpI=$AmfQpI; amfQpP=$AmfQpP; amfVbaq=[bool]$AmfVbaq; amfPreAnalysis=[bool]$AmfPreAnalysis }
        # Bind the manifest to the bytes we are about to encode, not to whatever is on disk when the
        # encode finishes. The hash itself starts just before ffmpeg and is joined before publishing,
        # so Publish-Output still gets a value to re-check (the only way to catch a same-size,
        # same-mtime rewrite happening mid-encode).
        $probe = Get-Probe $File.FullName
        $probeStreams = @(Get-ObjectField $probe "streams" @())
        $v = Get-PrimaryVideoStream $probeStreams
        if ($null -eq $v) { throw "没有可用的视频流（可能只有封面图）" }
        $width = [int](Get-ObjectField $v "width" 0); $height = [int](Get-ObjectField $v "height" 0)
        $fps = Convert-Fraction ([string](Get-ObjectField $v "avg_frame_rate"))
        if ($fps -le 0) { $fps = Convert-Fraction ([string](Get-ObjectField $v "r_frame_rate")) }
        $duration = Convert-ToInvariantDouble (Get-ObjectField (Get-ObjectField $probe "format") "duration")
        if ($duration -le 0) { $duration = Convert-ToInvariantDouble (Get-ObjectField $v "duration") }
        if ($duration -le 0) {
            $durationTs = Convert-ToInvariantDouble (Get-ObjectField $v "duration_ts")
            $timeBaseSeconds = Convert-Fraction ([string](Get-ObjectField $v "time_base" "0/0"))
            if ($durationTs -gt 0 -and $timeBaseSeconds -gt 0) { $duration = $durationTs * $timeBaseSeconds }
        }
        $sourceCodec = [string](Get-ObjectField $v "codec_name" "")
        $pixelFormat = [string](Get-ObjectField $v "pix_fmt" "")
        $audioStreams = @($probeStreams | Where-Object { [string](Get-ObjectField $_ "codec_type" "") -eq "audio" })
        $audioCount = $audioStreams.Count
        $textSubtitleCodecs = @("subrip","srt","ass","ssa","webvtt","mov_text","text")
        $subStreams = @($probeStreams | Where-Object { [string](Get-ObjectField $_ "codec_type" "") -eq "subtitle" -and $textSubtitleCodecs -contains [string](Get-ObjectField $_ "codec_name" "") })
        $subtitleCount = $subStreams.Count
        # MP4 cannot carry every source stream. Count what is intentionally left behind so the
        # drop is visible at runtime instead of only in the README.
        $allVideoStreams = @($probeStreams | Where-Object { [string](Get-ObjectField $_ "codec_type" "") -eq "video" })
        $coverStreamCount = @($allVideoStreams | Where-Object { [int](Get-ObjectField (Get-ObjectField $_ "disposition") "attached_pic" 0) -eq 1 }).Count
        $extraVideoCount = [math]::Max(0, $allVideoStreams.Count - $coverStreamCount - 1)
        $allSubtitleCount = @($probeStreams | Where-Object { [string](Get-ObjectField $_ "codec_type" "") -eq "subtitle" }).Count
        $bitmapSubtitleCount = [math]::Max(0, $allSubtitleCount - $subtitleCount)
        $dataStreamCount = @($probeStreams | Where-Object { [string](Get-ObjectField $_ "codec_type" "") -eq "data" }).Count
        $attachmentCount = @($probeStreams | Where-Object { [string](Get-ObjectField $_ "codec_type" "") -eq "attachment" }).Count
        if (($extraVideoCount + $bitmapSubtitleCount + $dataStreamCount + $attachmentCount) -gt 0) {
            Write-Log ("将丢弃未映射流：额外视频 {0}、位图/非文本字幕 {1}、data {2}、附件 {3} | {4}" -f $extraVideoCount,$bitmapSubtitleCount,$dataStreamCount,$attachmentCount,$File.FullName) "INFO" "streams-dropped" @{ source=$File.FullName; extraVideoStreams=$extraVideoCount; bitmapSubtitles=$bitmapSubtitleCount; dataStreams=$dataStreamCount; attachments=$attachmentCount; coverStreams=$coverStreamCount }
        }


        $streamBitrate = Convert-ToInvariantDouble (Get-ObjectField $v "bit_rate")
        $containerBitrate = Convert-ToInvariantDouble (Get-ObjectField (Get-ObjectField $probe "format") "bit_rate")
        if ($streamBitrate -gt 0) {
            $sourceVideoBitrateMbps = [math]::Round(($streamBitrate / 1000000), 3)
            $sourceBitrateBasis = "video_stream"
        } elseif ($containerBitrate -gt 0) {
            $sourceVideoBitrateMbps = [math]::Round(($containerBitrate / 1000000), 3)
            $sourceBitrateBasis = "container_total_fallback"
        }


        # Detect display rotation before classification/scaling. FFmpeg autorotates by default.
        $sideDataList = Get-ObjectField $v "side_data_list" @()
        $geometry = Get-DisplayGeometry $v
        $rotation = $geometry.Rotation
        $sar = $geometry.Sar
        $displaySar = $geometry.DisplaySar
        $displayWidth = $geometry.DisplayWidth
        $displayHeight = $geometry.DisplayHeight
        $displayAspect = $geometry.DisplayAspect
        # Resolution class is finalized after SAR is applied, so anamorphic 1440x1080
        # with SAR 4:3 is reported as a 1920x1080 display frame, not 1440x1080.
        # Do this before HDR/format/interlace/HEVC skips: skipped rows must still carry a
        # ResolutionClass for CSV, summary.resolutionBreakdown and Search-Logs -ResolutionClass.
        $resolutionClass = [string]$geometry.ResolutionClass


        $transfer = [string](Get-ObjectField $v "color_transfer" "")
        $primaries = [string](Get-ObjectField $v "color_primaries" "")
        $colorSpace = [string](Get-ObjectField $v "color_space" "")
        $rawBits = 0
        $rawBitsValue = Get-ObjectField $v "bits_per_raw_sample"
        if ($null -ne $rawBitsValue) { [void][int]::TryParse([string]$rawBitsValue, [ref]$rawBits) }
        $sideDataText = if ($sideDataList) { $sideDataList | ConvertTo-Json -Compress -Depth 5 } else { "" }
        $codecTag = [string](Get-ObjectField $v "codec_tag_string" "")
        $sourceProfile = [string](Get-ObjectField $v "profile" "")
        $isDolbyVision = ($codecTag -in @("dvhe","dvh1")) -or ($sourceProfile -match "(?i)dolby vision|dovi") -or ($sideDataText -match "(?i)DOVI|Dolby Vision")
        # BT.2020 primaries alone do not prove HDR: BT.2020 SDR is valid. Detect HDR from transfer function or HDR side data.
        $hasHdrTransfer = $transfer -in @("smpte2084","arib-std-b67")
        $hasHdrSideData = $sideDataText -match "(?i)mastering display metadata|content light level metadata|dovi configuration"
        # HDR10 (PQ + BT.2020 + 10-bit 4:2:0) can be passed through: the same VUI tags travel to x265 and
        # the mastering/CLL SEI is re-emitted from the source values. Everything else still skips, because
        # Dolby Vision needs RPU pass-through and HLG has not been measured on this kit.
        $hdr10PixelFormats = @("yuv420p10le","yuv420p10be","p010le","p010be")
        $hdrFormat = ""
        if ($isDolbyVision) { $hdrFormat = "dolby-vision" }
        elseif ($transfer -eq "smpte2084") { $hdrFormat = "hdr10" }
        elseif ($transfer -eq "arib-std-b67") { $hdrFormat = "hlg" }
        elseif ($hasHdrSideData) { $hdrFormat = "hdr-side-data-only" }
        $hdr10PassThrough = ($hdrFormat -eq "hdr10") -and ($primaries -eq "bt2020") -and ($pixelFormat -in $hdr10PixelFormats)
        $looksHDR = $hdrFormat -ne ""
        $knownSdrTransfers = @("bt709","bt470m","bt470bg","smpte170m","smpte240m","gamma22","gamma28","linear","iec61966-2-1","iec61966-2-4","bt1361e","bt2020-10","bt2020-12")
        $ambiguousBt2020 = ($primaries -eq "bt2020") -and (-not $looksHDR) -and ($transfer -notin $knownSdrTransfers)
        $hdrMasterDisplay = ""
        $hdrMaxCll = ""
        $hdrKind = if ($hdrFormat) { $hdrFormat } else { "sdr" }
        # V3.29.112：HDR 素材一律取一次 SEI 做只读标注（直通的、跳过的都标），SDR 不探。
        # 这一步只读、只记录：mastering/CLL 只喂 x265 参数与报告，不改画面、不进 encoderParamHash。
        if ($looksHDR) {
            $hdrSideData = Get-HdrSideData $File.FullName
            if ($null -ne $hdrSideData) {
                if ($hdrSideData.HasDolbyVision -and -not $isDolbyVision) { $isDolbyVision = $true }
                $hdrMasterDisplay = [string]$hdrSideData.MasterDisplay
                $hdrMaxCll = [string]$hdrSideData.MaxCll
            }
            # DV 配置藏在 SEI 里：transfer 是 PQ 但带 dovi configuration 时，标注按 DV 记。
            if ($isDolbyVision) { $hdrKind = "dolby-vision" }
            Write-Log ("HDR 只读标注：{0} | kind={1} pix_fmt={2} transfer={3} primaries={4} master-display={5} max-cll={6}" -f `
                (Split-Path -Leaf $File.FullName), $hdrKind, $pixelFormat, $transfer, $primaries, `
                $(if ($hdrMasterDisplay) { $hdrMasterDisplay } else { "缺失" }), `
                $(if ($hdrMaxCll) { $hdrMaxCll } else { "缺失" })) "INFO" "hdr-detected" @{
                source = $File.FullName; resolutionClass = $resolutionClass; hdrKind = $hdrKind
                pixelFormat = $pixelFormat; transfer = $transfer; primaries = $primaries; colorSpace = $colorSpace
                masterDisplay = $hdrMasterDisplay; maxCll = $hdrMaxCll
                hasMastering = [bool]($hdrMasterDisplay -ne ""); hasContentLight = [bool]($hdrMaxCll -ne "")
            }
        }
        if ($hdr10PassThrough) {
            if (-not $isDolbyVision) {
                $hdrDetail = @("pix_fmt=$pixelFormat","transfer=$transfer")
                if ($hdrMasterDisplay) { $hdrDetail += "master-display=$hdrMasterDisplay" } else { $hdrDetail += "master-display=缺失" }
                if ($hdrMaxCll) { $hdrDetail += "max-cll=$hdrMaxCll" } else { $hdrDetail += "max-cll=缺失" }
                Write-Log ("HDR10 直通（x265 Main10，PQ + BT.2020 + 10-bit）：重写 VUI 与 mastering/CLL SEI，不做色调映射：{0} | {1}" -f $File.FullName, ($hdrDetail -join " ")) "INFO" "hdr10-passthrough" @{ source=$File.FullName; resolutionClass=$resolutionClass; pixelFormat=$pixelFormat; transfer=$transfer; primaries=$primaries; colorSpace=$colorSpace; masterDisplay=$hdrMasterDisplay; maxCll=$hdrMaxCll; hasMastering=[bool]($hdrMasterDisplay -ne ""); hasContentLight=[bool]($hdrMaxCll -ne "") } -Key -Tone decision
            }
        }
        if ($looksHDR -and -not ($hdr10PassThrough -and -not $isDolbyVision)) {
            $hdrWhy = switch ($hdrFormat) {
                "dolby-vision" { "DOLBY_VISION_RPU_PASSTHROUGH_UNSUPPORTED" }
                "hlg" { "HLG_PASSTHROUGH_NOT_ENABLED" }
                "hdr10" { "HDR10_NOT_10BIT_420_OR_NOT_BT2020" }
                default { "HDR_SIDE_DATA_WITHOUT_PQ_TRANSFER" }
            }
            $skipReason = "HDR_OR_DOLBY_VISION: ${hdrWhy}: pix_fmt=$pixelFormat transfer=$transfer primaries=$primaries colorspace=$colorSpace codecTag=$codecTag"
            $status = "SKIPPED_HDR"
            Write-Log "保护性跳过 $hdrFormat 素材（$hdrWhy）：$($File.FullName) | $skipReason" "WARN" "file-skip-hdr" @{ source=$File.FullName; resolutionClass=$resolutionClass; pixelFormat=$pixelFormat; transfer=$transfer; primaries=$primaries; colorSpace=$colorSpace; hdrFormat=$hdrFormat; hdrSkipReason=$hdrWhy }
            return
        }
        if ($ambiguousBt2020) {
            $skipReason = "BT2020_PRIMARIES_WITH_UNKNOWN_OR_UNSUPPORTED_TRANSFER: transfer=$transfer"
            $status = "SKIPPED_AMBIGUOUS_BT2020"
            Write-Log "保护性跳过色彩标签不完整的 BT.2020 素材，需确认 SDR/HDR 后再处理：$($File.FullName) | $skipReason" "WARN" "file-skip-ambiguous-color" @{ source=$File.FullName; resolutionClass=$resolutionClass; pixelFormat=$pixelFormat; transfer=$transfer; primaries=$primaries; colorSpace=$colorSpace }
            return
        }


        # Resolve auto per source: RX 6650 XT AMF is the primary path for SDR 8-bit 4:2:0;
        # SDR 10-bit stays on x265 Main10 because this kit does not enable AMF 10-bit output.
        if ($requestedEncoder -eq "auto") {
            if ($pixelFormat -in @("yuv420p","yuvj420p","nv12")) { $actualEncoder = "amf-hevc"; $encoderWhy = "SDR 8-bit 4:2:0 → GPU" }
            elseif ($pixelFormat -in @("yuv420p10le","yuv420p10be","p010le","p010be")) { $actualEncoder = "x265"; $encoderWhy = "10-bit 4:2:0 → x265 Main10（AMF 不做 10-bit）" }
            else { $actualEncoder = "x265"; $encoderWhy = "非 8-bit 4:2:0 → x265" }
            Write-Log "编码器：$actualEncoder（$encoderWhy，pix_fmt=$pixelFormat）— $($File.Name)" "INFO" "encoder-auto-selected" @{ source=$File.FullName; requestedEncoder=$requestedEncoder; actualEncoder=$actualEncoder; pixelFormat=$pixelFormat; reason=$encoderWhy } -Key -Tone decision
        }

        # Only encode 4:2:0 SDR sources supported by the selected output profile.
        if ($pixelFormat -in @("yuv420p","yuvj420p","nv12")) {
            $bitDepth = 8
            $outputPixelFormat = "yuv420p"
            $outputProfile = "main"
            $chromaSubsampling = "4:2:0"
        } elseif ($pixelFormat -in @("yuv420p10le","yuv420p10be","p010le","p010be")) {
            $bitDepth = 10
            $chromaSubsampling = "4:2:0"
            if ($actualEncoder -eq "amf-hevc") {
                $skipReason = "AMF_10BIT_PATH_NOT_ENABLED_IN_THIS_KIT"
                $status = "SKIPPED_AMF_10BIT"
                Write-Log "保护性跳过 AMF 10-bit 输入；请使用默认 x265 Main10 模式：$($File.FullName)" "WARN" "file-skip-amf-10bit" @{ source=$File.FullName; resolutionClass=$resolutionClass; pixelFormat=$pixelFormat }
                return
            }
            $outputPixelFormat = "yuv420p10le"
            $outputProfile = "main10"
        } else {
            $skipReason = "UNSUPPORTED_PIXEL_FORMAT_OR_CHROMA: pix_fmt=$pixelFormat"
            $status = "SKIPPED_UNSUPPORTED_FORMAT"
            Write-Log "保护性跳过非 4:2:0 SDR 或不支持像素格式：$($File.FullName) | $skipReason" "WARN" "file-skip-format" @{ source=$File.FullName; resolutionClass=$resolutionClass; pixelFormat=$pixelFormat }
            return
        }
        # V3.29.146：参数完整性、缩放计算与 HEVC 跳过都不依赖场序 / idet 结果，所以整体放在 idet 探测之前：
        # 未声明 field_order 的 HEVC 源在 -SkipExistingHEVC 下本来就注定跳过，先探测等于白解码最多 3 个 2 秒窗口。
        # 行为变化：InterlacePolicy=skip 下的隔行 HEVC 源，状态由 SKIPPED_INTERLACED 变为 SKIPPED_EXISTING_HEVC（同为跳过）。
        if ($width -le 0 -or $height -le 0 -or $duration -le 0) { throw "源视频参数不完整" }
        $outputWidth = $displayWidth
        $outputHeight = $displayHeight
        $needScale = $false
        if ($MaxShortEdge -gt 0) {
            # MaxShortEdge caps the SHORT edge so landscape and portrait footage keep the same
            # pixel budget: 3840x2160 -> 1920x1080 and 2160x3840 -> 1080x1920. Capping the height
            # instead (MaxHeight 1080) reduces the same 4K portrait clip to 606x1080, one third
            # of the pixels, purely because the phone was held upright.
            $shortEdge = [math]::Min($displayWidth, $displayHeight)
            if ($shortEdge -gt $MaxShortEdge) {
                $scaleRatio = $MaxShortEdge / $shortEdge
                if ($displayWidth -ge $displayHeight) {
                    $outputHeight = $MaxShortEdge
                    $outputWidth = [int]([math]::Floor((($displayWidth * $scaleRatio) / 2.0)) * 2)
                } else {
                    $outputWidth = $MaxShortEdge
                    $outputHeight = [int]([math]::Floor((($displayHeight * $scaleRatio) / 2.0)) * 2)
                }
                $needScale = $true
            }
        } elseif ($MaxHeight -gt 0 -and $displayHeight -gt $MaxHeight) {
            $outputHeight = $MaxHeight
            $outputWidth = [int]([math]::Floor((($outputHeight * $displayAspect) / 2.0)) * 2)
            $needScale = $true
        }
        if (-not $needScale -and (($displayWidth % 2) -ne 0 -or ($displayHeight % 2) -ne 0 -or [math]::Abs($sar - 1.0) -gt 0.0001)) {
            # Normalize odd 4:2:0 geometry and non-square pixels to even square-pixel output.
            $outputHeight = [int]([math]::Floor($displayHeight / 2.0) * 2)
            $outputWidth = [int]([math]::Floor((($outputHeight * $displayAspect) / 2.0)) * 2)
            $needScale = $true
        }
        if ($outputWidth -lt 2 -or $outputHeight -lt 2) { throw "计算得到的输出分辨率无效：${outputWidth}x${outputHeight}" }
        # Skip only when there is genuinely nothing to do. The skip used to run before the scale
        # decision, so a 4K HEVC library under -MaxHeight 1080 was marked SKIPPED_EXISTING_HEVC and
        # never downscaled.
        if ($SkipExistingHEVC -and -not $needScale -and $sourceCodec -in @("hevc","h265")) {
            $skipReason = "SOURCE_ALREADY_HEVC_NO_SCALE"
            $status = "SKIPPED_EXISTING_HEVC"
            Write-Log "跳过已是 HEVC 且无需缩放的源文件（如确实要重压，请不使用 -SkipExistingHEVC）：$($File.FullName)" "WARN" "file-skip-existing-hevc" @{ source=$File.FullName; resolutionClass=$resolutionClass; codec=$sourceCodec; pixelFormat=$pixelFormat; reason=$skipReason }
            return
        }
        $outputResolutionClass = Get-ResolutionClass $outputWidth $outputHeight
        if ($needScale) {
            # Use precomputed display geometry. A generic scale=w=-2:h=... can calculate against
            # coded dimensions before SAR is flattened, producing e.g. 960x720 (4:3) from a
            # 1440x1080 SAR 4:3 source whose display aspect is 16:9. Explicit dimensions avoid it.
            $scaleFilter = "scale=w=${outputWidth}:h=${outputHeight}:flags=lanczos,setsar=1"
        }
        $fieldOrder = [string](Get-ObjectField $v "field_order" "unknown")
        $deinterlaceFilter = ""
        $interlaceSource = "declared"
        $unknownFieldOrder = [string]::IsNullOrWhiteSpace($fieldOrder) -or $fieldOrder -eq "unknown"
        if ($unknownFieldOrder -and $InterlaceProbeSeconds -gt 0 -and $duration -gt 0) {
            # A container that never declares field order used to mean "assume progressive and hope".
            # idet can tell combed frames apart from progressive ones in two seconds of decoding, so
            # probe three positions instead of trusting silence.
            $probeLog = $fileLogPath + ".idet.log"
            $probeWindow = [math]::Min([double]$InterlaceProbeSeconds, [math]::Max(1.0, $duration / 10.0))
            $sumTff = 0; $sumBff = 0; $sumProgressive = 0; $sumUndetermined = 0; $readings = 0
            foreach ($offset in (Get-InterlaceProbeOffsets -DurationSeconds $duration -WindowSeconds $probeWindow)) {
                $reading = Get-InterlaceReading -Path $File.FullName -OffsetSeconds $offset -WindowSeconds $probeWindow -LogPath $probeLog
                if ($null -ne $reading) {
                    $sumTff += $reading.Tff; $sumBff += $reading.Bff
                    $sumProgressive += $reading.Progressive; $sumUndetermined += $reading.Undetermined
                    $readings++
                }
            }
            if ($readings -gt 0) {
                $interlaceVerdict = Get-InterlaceVerdict -Tff $sumTff -Bff $sumBff -Progressive $sumProgressive -Undetermined $sumUndetermined
                if ($interlaceVerdict.Interlaced) {
                    $fieldOrder = $interlaceVerdict.FieldOrder
                    $interlaceSource = "idet"
                    Write-Log ("源未声明 field_order，idet 在 {0} 个位置判定为{1}（TFF {2} / BFF {3} / 逐行 {4} / 未定 {5}，隔行帧占比 {6:P1}）→ 按 {7} 去隔行：{8}" -f $readings,"隔行",$sumTff,$sumBff,$sumProgressive,$sumUndetermined,$interlaceVerdict.Ratio,$fieldOrder,$File.FullName) "INFO" "interlace-probe-interlaced" @{ source=$File.FullName; readings=$readings; tff=$sumTff; bff=$sumBff; progressive=$sumProgressive; undetermined=$sumUndetermined; ratio=$interlaceVerdict.Ratio; fieldOrder=$fieldOrder } -Key -Tone decision
                } else {
                    $interlaceSource = "idet-progressive"
                    Write-Log ("源未声明 field_order，idet 在 {0} 个位置判定为{1}（TFF {2} / BFF {3} / 逐行 {4} / 未定 {5}，隔行帧占比 {6:P1}），按逐行处理：{7}" -f $readings,$(if ($interlaceVerdict.Verdict -eq "insufficient") { "证据不足" } else { "逐行" }),$sumTff,$sumBff,$sumProgressive,$sumUndetermined,$interlaceVerdict.Ratio,$File.FullName) "INFO" "interlace-probe-progressive" @{ source=$File.FullName; readings=$readings; tff=$sumTff; bff=$sumBff; progressive=$sumProgressive; undetermined=$sumUndetermined; ratio=$interlaceVerdict.Ratio; verdict=$interlaceVerdict.Verdict } -Key -Tone note
                }
            } else {
                Write-Log "源未声明 field_order，idet 探测未取到读数（日志：$probeLog），按逐行处理：$($File.FullName)" "WARN" "interlace-probe-failed" @{ source=$File.FullName; log=$probeLog }
            }
        }
        if ($fieldOrder -in @("tt","bb","tb","bt")) {
            if ($InterlacePolicy -eq "skip") {
                $skipReason = "INTERLACED_SOURCE: field_order=$fieldOrder source=$interlaceSource"
                $status = "SKIPPED_INTERLACED"
                Write-Log "按 InterlacePolicy=skip 保护性跳过隔行视频：$($File.FullName) | $skipReason" "WARN" "file-skip-interlaced" @{ source=$File.FullName; resolutionClass=$resolutionClass; fieldOrder=$fieldOrder; pixelFormat=$pixelFormat; policy=$InterlacePolicy; detectedBy=$interlaceSource } -Key -Tone warn
                return
            }
            # bwdif uses the declared field order automatically. send_frame preserves nominal FPS;
            # send_field would double frames and materially increase encode time/output size.
            $deinterlaceFilter = "bwdif=mode=send_frame:parity=auto:deint=all"
            Write-Log "检测到隔行场序 $fieldOrder（来源 $interlaceSource），启用 bwdif 去隔行（send_frame，保持名义帧率）：$($File.FullName)" "INFO" "interlace-deinterlace-enabled" @{ source=$File.FullName; fieldOrder=$fieldOrder; filter=$deinterlaceFilter; policy=$InterlacePolicy; detectedBy=$interlaceSource } -Key -Tone decision
        } elseif ($unknownFieldOrder -and $InterlaceProbeSeconds -le 0) {
            # Probe disabled: keep the historical "assume progressive and say so" behaviour.
            Write-Log "源未声明 field_order（$fieldOrder），按逐行处理（idet 探测已关闭）；若画面有梳状条纹，请先人工去隔行再压制：$($File.FullName)" "WARN" "file-field-order-unknown" @{ source=$File.FullName; fieldOrder=$fieldOrder; codec=$sourceCodec } -Key -Tone warn
        }
        if ($Plan) {
            # Dry run (-Plan): every decision up to this point is exactly what a real run would make
            # (skips already returned above), so reporting here is enough — no temp file, no encode.
            $status = "PLANNED"
            $skipReason = if ($needScale) { "ENCODE_WITH_SCALE" } else { "ENCODE_AS_IS" }
            $planAction = if ($needScale) { "缩放后编码" } else { "原尺寸编码" }
            Write-Log ("干跑（-Plan）：{0} | {1} -> {2} | {3}x{4}（{5}）-> {6}x{7}（{8}）| {9} | CRF={10} Preset={11}" -f $File.FullName,$base,$dest,$width,$height,$resolutionClass,$outputWidth,$outputHeight,$outputResolutionClass,$planAction,$CRF,$Preset) "INFO" "plan-decision" @{ source=$File.FullName; output=$dest; status=$status; resolutionClass=$resolutionClass; outputResolutionClass=$outputResolutionClass; outputWidth=$outputWidth; outputHeight=$outputHeight; needScale=[bool]$needScale; scaleFilter=$(if ($needScale) { $scaleFilter } else { "" }); bitDepth=$bitDepth; pixelFormat=$pixelFormat; sourceCodec=$sourceCodec; audioCount=$audioCount; subtitleCount=$subtitleCount; crf=$CRF; preset=$Preset; encoder=$Encoder }
            return
        }
        # Fail fast before a potentially multi-hour encode when the output volume cannot hold the
        # result: CRF output can legitimately exceed the source size (see larger-than-source
        # warning) and +faststart rewrites the file again. Require at least the source size free.
        $outputDriveFreeBytes = -1.0
        try {
            $outputDrive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($destDir))
            $outputDriveFreeBytes = [double]$outputDrive.AvailableFreeSpace
        } catch [System.ArgumentException] {
            # UNC/network output paths expose no DriveInfo; skip the local-volume check.
        }
        if ($outputDriveFreeBytes -ge 0 -and $outputDriveFreeBytes -lt $sourceBytes) {
            throw "输出磁盘可用空间不足：$([IO.Path]::GetPathRoot($destDir)) 剩余 $(Format-ByteSize $outputDriveFreeBytes)，小于源文件 $(Format-ByteSize $sourceBytes)；请清理磁盘空间或用 -OutputPath 指向其他磁盘"
        }
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force }


        # Per-file hardware-decode decision. D3D11VA is only safe when nothing in the chain needs
        # software frames (bwdif) and the decoder itself supports the codec; otherwise fall back to
        # software decode for this file instead of failing the encode.
        $fileHardwareDecode = $HardwareDecode
        $fileHardwareScale = [bool]$HardwareScale
        if ($fileHardwareDecode -eq "d3d11va") {
            $hwDecodable = @("h264","hevc","av1","vp9")
            if ($sourceCodec -notin $hwDecodable) {
                Write-Log "源编码 $sourceCodec 不在 D3D11VA 硬解白名单（h264/hevc/av1/vp9），本文件退回软件解码：$($File.FullName)" "WARN" "hardware-decode-fallback" @{ source=$File.FullName; codec=$sourceCodec; reason="codec-not-supported" }
                $fileHardwareDecode = "off"; $fileHardwareScale = $false
            } elseif (-not [string]::IsNullOrWhiteSpace($deinterlaceFilter)) {
                Write-Log "本文件需要 bwdif 去隔行（纯软件滤镜，不接受 d3d11 表面），退回软件解码：$($File.FullName)" "WARN" "hardware-decode-fallback" @{ source=$File.FullName; codec=$sourceCodec; reason="deinterlace-requires-software-frames" }
                $fileHardwareDecode = "off"; $fileHardwareScale = $false
            }
        }
        if ($fileHardwareScale -and ($fileHardwareDecode -ne "d3d11va" -or $actualEncoder -ne "amf-hevc" -or -not $needScale)) {
            $fileHardwareScale = $false
        }
        if ($fileHardwareDecode -eq "d3d11va") {
            Write-Log ("硬件解码：d3d11va{0} | {1} | 解码器切换到 GPU（实测本机型比软解慢，此路径为手动选择）" -f $(if ($fileHardwareScale) { " + GPU 缩放（vpp_amf ${outputWidth}x${outputHeight}）" } else { "（零拷贝 d3d11 表面）" }), $File.FullName) "INFO" "hardware-decode-enabled" @{ source=$File.FullName; hardwareDecode=$fileHardwareDecode; hardwareScale=[bool]$fileHardwareScale; encoder=$actualEncoder; outputWidth=$outputWidth; outputHeight=$outputHeight } -Key -Tone decision
        }


        $makeFfmpegPlan = {
            param([string]$EncoderName, [string]$ThumbPath = "", [string]$TempOverride = "")
            # V3.29.11：低收益重试要写另一个临时文件（成功才替换当前产物），所以临时路径可覆盖。
            $planTemp = if ([string]::IsNullOrWhiteSpace($TempOverride)) { $temp } else { $TempOverride }
            New-FfmpegArgs -File $File -VideoStream $v -AudioStreams $audioStreams -SubStreams $subStreams -NeedScale $needScale -ScaleFilter $(if ($needScale) { $scaleFilter } else { "" }) -ScaleWidth $outputWidth -ScaleHeight $outputHeight -Encoder $EncoderName -Profile $Profile -Preset $Preset -CRF $CRF -OutputPixelFormat $outputPixelFormat -OutputProfile $outputProfile -X265Pools $X265Pools -X265FrameThreads $X265FrameThreads -DecoderThreads $DecoderThreads -FilterThreads $FilterThreads -AmfRateControl $AmfRateControl -AmfQuality $AmfQuality -AmfQpI $AmfQpI -AmfQpP $AmfQpP -AmfVbaq ([bool]$AmfVbaq) -AmfPreAnalysis ([bool]$AmfPreAnalysis) -DeinterlaceFilter $deinterlaceFilter -HdrMasterDisplay $hdrMasterDisplay -HdrMaxCll $hdrMaxCll -HardwareDecode $fileHardwareDecode -HardwareScale ([bool]$fileHardwareScale) -Primaries $primaries -Transfer $transfer -ColorSpace $colorSpace -PixelFormat $pixelFormat -ProgressRefreshSeconds $ProgressRefreshSeconds -Temp $planTemp -ThumbCoverPath $ThumbPath
        }
        $ffPlan = & $makeFfmpegPlan $actualEncoder
        $ffArgs = $ffPlan.Arguments
        $transferTagDropped = $ffPlan.TransferTagDropped
        $sourceColorRange = $ffPlan.SourceColorRange


        # ---- V3.24.0 封面生成 ----
        # 在锁内、正式编码之前生成：两个实例撞到同一 dest 时封面临时文件名相同，锁外生成会互删。
        # 封面失败一律降级（WARN + 按无封面发布），绝不让一张图把一条本来能成功的编码拖失败。
        $thumbCoverPath = ""
        $thumbSource = "none"
        $thumbStatus = "none"
        $thumbBytes = 0L
        if ($effectiveThumbnail -ne "none") {
            $thumbCandidatePath = $temp + ".cover.jpg"
            $sourceCover = Get-CoverStream $probeStreams
            $outputAspect = if ($outputHeight -gt 0) { $outputWidth / [double]$outputHeight } else { 0.0 }
            $thumbLogPath = $fileLogPath + ".thumb.log"
            # 体积契约（D4）：目标 ≤60 KB，硬上限 512 KB。超目标先降 q，再缩长边；仍超硬上限按失败处理。
            # 每一档的产物都要过 Test-ThumbnailImage（真解码一帧），只看文件大小会放过坏图。
            $attempts = @(
                @{ Quality = $ThumbnailQuality; Edge = $ThumbnailMaxEdge },
                @{ Quality = [math]::Min(31, $ThumbnailQuality + 3); Edge = $ThumbnailMaxEdge },
                @{ Quality = [math]::Min(31, $ThumbnailQuality + 6); Edge = (Get-EvenEdge ([math]::Max(160.0, [double]$ThumbnailMaxEdge * 0.75))) }
            )
            $accepted = $null
            $oversize = $null
            # 整个封面阶段（三档 × 产出 + 校验）的总预算，防止单步 10 秒上限被三档叠加成半分钟以上。
            $thumbWatch = [Diagnostics.Stopwatch]::StartNew()
            # 记住"落在 60 KB 目标与 512 KB 硬上限之间"的那张图的真实来源。
            # 不能写回 $verdict.source：它是 Test-ThumbnailImage 造的只读性质对象，StrictMode 下
            # 补一个不存在的属性会抛异常，把一条本来能成功的编码直接判 FAILED。
            $oversizeSource = "none"
            $acceptedSource = "none"
            $failReason = ""
            # source 模式只继承、绝不取帧：源里没有封面就是"本文件不出封面"，这是正常结果不是失败。
            if ($effectiveThumbnail -eq "source" -and $null -eq $sourceCover) { $attempts = @(); $failReason = "SOURCE_HAS_NO_COVER" }
            foreach ($attempt in $attempts) {
                if ($thumbWatch.Elapsed.TotalSeconds -ge $script:ThumbnailPhaseBudgetSeconds) { $failReason = "THUMBNAIL_TIMEOUT"; break }
                $produced = $null
                $producedSource = "none"
                # auto/source 且源里确有封面：先尝试继承，规范化失败再按模式决定是否取帧。
                if ($effectiveThumbnail -in @("auto","source") -and $null -ne $sourceCover) {
                    $produced = Export-SourceCover -Path $File.FullName -CoverStream $sourceCover -OutJpg $thumbCandidatePath -MaxEdge ([int]$attempt.Edge) -Quality ([int]$attempt.Quality) -LogPath $thumbLogPath
                    if ($null -ne $produced) { $producedSource = "source" } else { $failReason = "SOURCE_COVER_UNREADABLE" }
                }
                if ($null -eq $produced -and $effectiveThumbnail -in @("auto","frame")) {
                    $produced = New-ThumbnailImage -Path $File.FullName -Duration $duration -Percent $ThumbnailPercent -OutJpg $thumbCandidatePath -MaxEdge ([int]$attempt.Edge) -Quality ([int]$attempt.Quality) -VideoStream $v -VideoOrdinal 0 -LogPath $thumbLogPath
                    if ($null -ne $produced) { $producedSource = "frame" } else { $failReason = "FRAME_EXTRACT_FAILED" }
                }
                # source 模式没有回退路径：同一张读不出的封面重试三次只是多跑三次 ffmpeg。
                if ($null -eq $produced -and $effectiveThumbnail -eq "source" -and $null -ne $sourceCover) { break }
                if ($null -eq $produced) { continue }
                $verdict = Test-ThumbnailImage -Path $thumbCandidatePath -MaxEdge ([int]$attempt.Edge) -LogPath $thumbLogPath -ExpectedAspect $outputAspect -RequireAspectMatch ($producedSource -eq "frame")
                if (-not $verdict.Ok) {
                    $failReason = $verdict.Reason
                    try { Remove-Item -LiteralPath $thumbCandidatePath -Force } catch { Write-SwallowedException "delete-invalid-cover" $_.Exception.Message }
                    continue
                }
                $thumbBytes = [long]$verdict.Bytes
                if ($thumbBytes -le $script:ThumbnailTargetBytes) {
                    $accepted = $verdict; $acceptedSource = $producedSource; break
                }
                # 落在"目标与硬上限之间"：先记住，继续试更省的一档；所有档都超目标就用它（可用但偏大）。
                $oversize = $verdict
                $oversizeSource = $producedSource
            }
            $finalVerdict = if ($null -ne $accepted) { $accepted } else { $oversize }
            if ($null -ne $finalVerdict) {
                $thumbCoverPath = $thumbCandidatePath
                $thumbStatus = "created"
                $thumbSource = if ($null -ne $accepted) { $acceptedSource } else { $oversizeSource }
                $thumbBytes = [long]$finalVerdict.Bytes
                $thumbWidth = [int]$finalVerdict.Width
                $thumbHeight = [int]$finalVerdict.Height
                # 封面来源用"人话"再说一遍：source=沿用源封面，frame=抽帧；overwrite 时源封面是被主动换掉的。
                $coverSourceText = if ($thumbSource -eq "source") { "沿用源封面" } elseif ($thumbSource -eq "frame" -and $null -ne $sourceCover) { "抽帧（已按 -CoverPolicy overwrite 覆盖源封面）" } elseif ($thumbSource -eq "frame") { "抽帧（源无封面）" } else { $thumbSource }
                Write-Log ("封面已生成：{0} | 来源={1} | {2}x{3} | {4:N1} KB{5} | 封面策略={6}" -f $File.FullName,$coverSourceText,$finalVerdict.Width,$finalVerdict.Height,($thumbBytes/1KB),$(if ($null -eq $accepted) { "（超过 60 KB 目标，已在硬上限内）" } else { "" }),$CoverPolicy) "INFO" "thumbnail-created" @{ source=$File.FullName; output=$dest; thumbnailSource=$thumbSource; thumbnailBytes=$thumbBytes; width=$finalVerdict.Width; height=$finalVerdict.Height; seekSeconds=$(if ($thumbSource -eq "frame") { [double](Get-CoverSeekSeconds $duration $ThumbnailPercent) } else { $null }); targetBytes=$script:ThumbnailTargetBytes; hardMaxBytes=$script:ThumbnailHardMaxBytes; mode=$effectiveThumbnail; coverPolicy=$CoverPolicy; sourceHadCover=($null -ne $sourceCover); percent=$ThumbnailPercent; maxEdge=$ThumbnailMaxEdge; quality=$ThumbnailQuality }
            } else {
                $thumbSource = "none"
                try { if (Test-Path -LiteralPath $thumbCandidatePath) { Remove-Item -LiteralPath $thumbCandidatePath -Force } } catch { Write-SwallowedException "delete-failed-cover" $_.Exception.Message }
                if ($failReason -eq "SOURCE_HAS_NO_COVER") {
                    Write-Log ("源文件没有封面，-Thumbnail source 不为它生成封面（不取帧）：{0}" -f $File.FullName) "INFO" "thumbnail-skipped-no-source-cover" @{ source=$File.FullName; mode=$effectiveThumbnail; coverPolicy=$CoverPolicy }
                } else {
                    # 状态写 failed 而不是 none：否则下次无法区分"用户本来就要 none"和"auto 曾经失败"，
                    # 断点续跑会把一次偶发失败永久固化成无封面。
                    $thumbStatus = "failed"
                    $script:ThumbnailFailedCount++
                    Write-Log ("封面生成失败，按无封面发布（本文件仍正常编码）：{0} | 模式={1} | 封面策略={2} | 原因={3}" -f $File.FullName,$effectiveThumbnail,$CoverPolicy,$failReason) "WARN" "thumbnail-failed" @{ source=$File.FullName; mode=$effectiveThumbnail; coverPolicy=$CoverPolicy; reason=$failReason; maxEdge=$ThumbnailMaxEdge; quality=$ThumbnailQuality }
                }
            }
            if ($thumbCoverPath) {
                $ffPlan = & $makeFfmpegPlan $actualEncoder $thumbCoverPath
                $ffArgs = $ffPlan.Arguments
                $transferTagDropped = $ffPlan.TransferTagDropped
                $sourceColorRange = $ffPlan.SourceColorRange
            }
        }


        $scaleLabel = if ($needScale) { $scaleFilter } else { "none" }
        Write-Log ("源参数：{0}x{1}（显示尺寸 {2}x{3}，{4}）@ {5:N3} fps, {6:N2}s, codec={7}, pix_fmt={8}, bitDepth={9}, 输出={10}x{11}, scale={12}, {13:N2} MB" -f $width,$height,$displayWidth,$displayHeight,$resolutionClass,$fps,$duration,$sourceCodec,$pixelFormat,$bitDepth,$outputWidth,$outputHeight,$scaleLabel,$srcMB) "INFO" "source-probe" @{ source=$File.FullName; width=$width; height=$height; displayWidth=$displayWidth; displayHeight=$displayHeight; resolutionClass=$resolutionClass; outputWidth=$outputWidth; outputHeight=$outputHeight; outputResolutionClass=$outputResolutionClass; bitDepth=$bitDepth; pixelFormat=$pixelFormat; sourceCodec=$sourceCodec; fps=$fps; durationSeconds=$duration; maxHeight=$MaxHeight; scaleFilter=$scaleFilter; outputDriveFreeBytes=$outputDriveFreeBytes }
        # The full argument vector at DEBUG: "did the thread cap / AMF tier really reach ffmpeg" is the
        # first question in every performance post-mortem, and the ffmpeg stderr log does not contain it.
        Write-Log ("ffmpeg 参数：" + [string]::Join(" ", [string[]]$ffArgs.ToArray())) "DEBUG" "ffmpeg-args" @{ requestedEncoder=$requestedEncoder; encoder=$actualEncoder; amfRateControl=$AmfRateControl; amfQuality=$AmfQuality; amfQpI=$AmfQpI; amfQpP=$AmfQpP; amfVbaq=[bool]$AmfVbaq; amfPreAnalysis=[bool]$AmfPreAnalysis; decoderThreads=$DecoderThreads; filterThreads=$FilterThreads; deinterlaceFilter=$deinterlaceFilter }

        # A short encode with the same codec, filters and audio policy produces a machine-specific
        # real-time factor estimate before the long encode starts. The sample is always disposable.
        if (-not $Plan -and $EstimateSampleSeconds -gt 0) {
            $estimateLog = $fileLogPath + ".estimate.log"
            $estimate = Invoke-FfmpegSampleEstimate -Arguments ([string[]]$ffArgs.ToArray()) -DurationSeconds $duration -SampleSeconds $EstimateSampleSeconds -Points $EstimateSamplePoints -Index $Index -Total $Total -DisplayName $File.Name -StderrLog $estimateLog -TempPath $temp
            if (-not $estimate.Success -and -not (Test-QueueCancelled) -and $requestedEncoder -eq "auto" -and $actualEncoder -eq "amf-hevc") {
                Write-Log "AMF 预估编码初始化失败，自动切换 x265 再测一次；原因=$($estimate.Reason)" "WARN" "encoder-auto-fallback" @{ source=$File.FullName; from="amf-hevc"; to="x265"; phase="estimate"; reason=$estimate.Reason } -Key -Tone warn
                $actualEncoder = "x265"
                $ffPlan = & $makeFfmpegPlan $actualEncoder $thumbCoverPath
                $ffArgs = $ffPlan.Arguments
                $transferTagDropped = $ffPlan.TransferTagDropped
                $sourceColorRange = $ffPlan.SourceColorRange
                Write-Log ("AMF 预估失败后 x265 参数：" + [string]::Join(" ", [string[]]$ffArgs.ToArray())) "DEBUG" "ffmpeg-args-fallback" @{ requestedEncoder=$requestedEncoder; encoder=$actualEncoder; phase="estimate" }
                $estimate = Invoke-FfmpegSampleEstimate -Arguments ([string[]]$ffArgs.ToArray()) -DurationSeconds $duration -SampleSeconds $EstimateSampleSeconds -Points $EstimateSamplePoints -Index $Index -Total $Total -DisplayName $File.Name -StderrLog $estimateLog -TempPath $temp
            }
            if ($estimate.Success) {
                $estimateRealtimeFactor = [math]::Round($estimate.Speed,3)
                $estimatedEncodeSeconds = [math]::Round(($duration / $estimate.Speed) + $estimate.ElapsedSeconds,1)
                $estimateSampleElapsedSeconds = [math]::Round($estimate.ElapsedSeconds,2)
                if ($estimate.SampleBytes -gt 0 -and $estimate.SampleSeconds -gt 0) {
                    $estimatedOutputBytes = [double]$estimate.SampleBytes * ($duration / $estimate.SampleSeconds)
                    $estimatedReductionPercent = if ($sourceBytes -gt 0) { [math]::Round((1 - ($estimatedOutputBytes / $sourceBytes))*100,2) } else { 0.0 }
                }
                # The sample has already consumed wall time. Remaining ETA is therefore the full
                # real encode estimate (duration/speed) plus the yet-unprocessed source queue.
                # The per-file total estimate separately includes sample overhead for accurate
                # end-to-end accounting.
                $script:EstimatedThroughputBytesPerSecond = if ($estimatedEncodeSeconds -gt 0) { $sourceBytes / $estimatedEncodeSeconds } else { 0.0 }
                $historyThroughputBytesPerSecond = if ($script:EncodedSecondsTotal -gt 0 -and $script:EncodedSourceBytesTotal -gt 0) { $script:EncodedSourceBytesTotal / $script:EncodedSecondsTotal } else { 0.0 }
                $queueThroughputBytesPerSecond = if ($historyThroughputBytesPerSecond -gt 0) { $historyThroughputBytesPerSecond } else { $script:EstimatedThroughputBytesPerSecond }
                $throughputSource = if ($historyThroughputBytesPerSecond -gt 0) { "history" } else { "sample" }
                $script:EstimatedEncodeSecondsTotal += $estimatedEncodeSeconds
                $estimateCountedInBatchTotal = $true
                $currentEncodeRemaining = if ($estimate.Speed -gt 0) { $duration / $estimate.Speed } else { 0.0 }
                # V3.29.132（P2-1）：同一批已完成过文件时，后续队列估时优先用本批实测吞吐量
                # （EncodedSourceBytesTotal / EncodedSecondsTotal），不再拿当前单文件样本外推整批。
                $futureQueueEstimate = if ($queueThroughputBytesPerSecond -gt 0) { [double]$script:PendingSourceBytes / $queueThroughputBytesPerSecond } else { 0.0 }
                $estimatedBatchRemainingSeconds = $currentEncodeRemaining + $futureQueueEstimate
                $estimatedBatchFinishAt = (Get-Date).AddSeconds($estimatedBatchRemainingSeconds).ToString("yyyy-MM-dd HH:mm:ss")
                $batchElapsedNow = ((Get-Date) - $script:RunStarted).TotalSeconds
                $sampleBasisText = if ($estimate.Points -gt 1) { "$($estimate.Points) 点采样（$([string]::Join('/', @($estimate.Percents | ForEach-Object { [int]($_ * 100) })))%）中位数外推" } elseif (@($estimate.Percents).Count -gt 0) { "单点样本（$([int](@($estimate.Percents)[0] * 100))%）线性外推" } else { "单点样本线性外推" }
                $sizeBandText = if ($estimate.Points -ge 3) { "0.8–1.25 倍" } else { "0.5–1.5 倍" }
                $overheadText = "已扣除采样启动开销 {0:N2}s/次" -f [double]$estimate.OverheadSeconds
                $stoppedText = if ($estimate.StoppedEarly) { "；采样成本已占预计编码耗时一半，按预算提前收手" } else { "" }
                $estimateReductionText = if ($estimatedReductionPercent -lt 0) { "预计增大 {0:N2}%" -f (-$estimatedReductionPercent) } else { "预计缩减 {0:N2}%" -f $estimatedReductionPercent }
                Write-Log (("处理前预估：{0} | 编码器={1} | 采样 {2:N1}s 媒体 × {3} 点 / {4:N1}s 实耗 | 预计本文件总耗时（含采样）{5} | 实时倍速 {6:N2}x | 预计输出 {7:N2} MB | {8} | 本批次预计剩余 {9} | 预计完成 {10}（{11}：体积误差实测 {12}；{13}{14}；执行中按真实进度修正）" -f $File.Name,$actualEncoder,$estimate.SampleSeconds,$estimate.Points,$estimate.ElapsedSeconds,(Format-Clock $estimatedEncodeSeconds),$estimateRealtimeFactor,($estimatedOutputBytes/1MB),$estimateReductionText,(Format-Clock $estimatedBatchRemainingSeconds),$estimatedBatchFinishAt,$sampleBasisText,$sizeBandText,$overheadText,$stoppedText)) "INFO" "encode-time-estimate" @{ source=$File.FullName; encoder=$actualEncoder; sampleMediaSeconds=$estimate.SampleSeconds; samplePoints=$estimate.Points; sampleOffsetsPercent=@($estimate.Percents | ForEach-Object { [int]($_ * 100) }); sampleSpeeds=@($estimate.Speeds); sampleElapsedSeconds=$estimate.ElapsedSeconds; sampleOverheadSeconds=[double]$estimate.OverheadSeconds; sampleStoppedEarly=[bool]$estimate.StoppedEarly; estimateRealtimeFactor=$estimateRealtimeFactor; estimatedEncodeSeconds=$estimatedEncodeSeconds; estimatedBatchRemainingSeconds=$estimatedBatchRemainingSeconds; estimatedBatchFinishAt=$estimatedBatchFinishAt; elapsedBeforeEncodeSeconds=[math]::Round($batchElapsedNow,1); pendingSourceBytes=[long]$script:PendingSourceBytes; estimatedOutputBytes=[long]$estimatedOutputBytes; estimatedReductionPercent=$estimatedReductionPercent; estimateSampleSeconds=$EstimateSampleSeconds; sampleBasis=$(if ($estimate.Points -gt 1) { "median-of-$($estimate.Points)" } else { "single" }); sizeErrorBand=$sizeBandText; shortClipCapped=[bool]$estimate.ShortClipCapped; throughputSource=$throughputSource; queueThroughputBytesPerSecond=[math]::Round($queueThroughputBytesPerSecond,1) } -Key -Tone decision
                # 预检只做"提示"，判定口径必须是门槛本身还开着：-MinGainPercent 0 的语义是
                # "关闭门槛，变大也发布"，此时把预计 -36% 说成"低于门槛 0%"再跳过，等于把
                # "变大也发布"偷偷改成"变大就跳过"（V3.25.4 修）。门槛开着时才比较，并且
                # 文案分三种：会跳过（不再有后面的真实校验）、只提示（会完整编码后按真实体积再判）、
                # 门槛关闭（只提示预计会变大）。
                if ($MinGainPercent -gt 0 -and $estimatedReductionPercent -lt $MinGainPercent) {
                    if ($SkipIfEstimatedGainBelowThreshold) {
                        $status = "SKIPPED_ESTIMATED_LOW_GAIN"
                        $skipReason = "SAMPLE_ESTIMATED_GAIN_BELOW_THRESHOLD: estimated=$estimatedReductionPercent% threshold=$MinGainPercent%"
                        Write-Log ("预估收益 {0:N2}% 低于门槛 {1}%，按 -SkipIfEstimatedGainBelowThreshold 跳过完整编码，不产出任何文件（预计输出 {2:N2} MB）：{3}" -f $estimatedReductionPercent,$MinGainPercent,($estimatedOutputBytes/1MB),$File.FullName) "WARN" "file-skipped-estimated-low-gain" @{ source=$File.FullName; encoder=$actualEncoder; estimatedReductionPercent=$estimatedReductionPercent; minGainPercent=$MinGainPercent; estimatedOutputBytes=[long]$estimatedOutputBytes }
                        return
                    }
                    $estimateGainText = if ($estimatedReductionPercent -lt 0) { "预计体积增大 {0:N2}%" -f (-$estimatedReductionPercent) } else { "预计缩减 {0:N2}%" -f $estimatedReductionPercent }
                    Write-Log ("预估压缩收益低于门槛（{0} / 门槛 {1}%，采样体积误差实测 0.8–1.25 倍）；仍会完整编码，产物按真实体积再判一次，不达标不发布。" -f $estimateGainText,$MinGainPercent) "WARN" "preflight-low-gain-risk" @{ source=$File.FullName; estimatedReductionPercent=$estimatedReductionPercent; minGainPercent=$MinGainPercent; estimatedOutputBytes=[long]$estimatedOutputBytes; willSkipEarly=[bool]$SkipIfEstimatedGainBelowThreshold }
                } elseif ($MinGainPercent -le 0 -and $estimatedReductionPercent -lt 0) {
                    Write-Log ("预检提示：预计输出比源大 {0:N2}%（预计 {1:N2} MB）；收益门槛已关闭（-MinGainPercent 0），仍会编码并按实际结果发布。" -f (-$estimatedReductionPercent),($estimatedOutputBytes/1MB)) "WARN" "preflight-larger-output-estimate" @{ source=$File.FullName; estimatedReductionPercent=$estimatedReductionPercent; minGainPercent=$MinGainPercent; estimatedOutputBytes=[long]$estimatedOutputBytes }
                }
            } else {
                Write-Log "处理时间预估不可用，继续实际编码；原因=$($estimate.Reason)" "WARN" "encode-time-estimate-unavailable" @{ source=$File.FullName; encoder=$actualEncoder; reason=$estimate.Reason }
            }
        }
        if (Test-QueueCancelled) { $script:QueueCancelRequested = $true; Write-Log "队列请求取消，本文件不开始编码：$($File.Name)" "WARN" "queue-cancelled" @{ source=$File.FullName; index=$Index; total=$Total } -Key -Tone warn; return }
        $script:QueueEncoder = $actualEncoder
        $script:QueueSourceBytes = [long]$sourceBytes
        # 源哈希与编码重叠：全量 SHA-256 要把源整个读一遍（4 GB 约 3 秒，机械盘上的大归档要
        # 几分钟），串行等它等于让 GPU 在这段时间里空转。任务在 ffmpeg 启动前开跑，发布前 join。
        # V3.29.131（复审 P1-3）：同时在哈希之前持有源文件 FileShare.Read 读句柄直到发布完成，
        # 期间其他程序无法写入/删除/改名——内容被钉住后发布前就不必把整个源文件再读一遍算 SHA-256。
        # 拿不到句柄（已有程序打开写入，或网络共享不支持共享模式）时退回原有的发布前二次哈希。
        # 缓存命中（续跑判定时已算过）不算“锁内算出的哈希”，不省复核：缓存值对应的内容可能
        # 在拿锁前已被同大小同 mtime 改写，仍由发布前的新鲜哈希兜底。
        if (-not $Plan -and $ResumeFingerprint -eq "hash") {
            $cachedBeforeHash = $null -ne (Get-CachedSourceFingerprint $File.FullName)
            try {
                $sourceReadLock = [IO.FileStream]::new($File.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read, 1, [IO.FileOptions]::None)
                $sourceLockCanSkipRehash = -not $cachedBeforeHash
                Write-Log "已持有源文件读锁（编码/校验/发布期间阻止写入与改名）：$($File.FullName)" "DEBUG" "source-lock-acquired" @{ source=$File.FullName; index=$Index; total=$Total; cachedHash=$cachedBeforeHash; skipPublishRehash=$sourceLockCanSkipRehash }
            } catch {
                Write-Log "无法取得源文件读锁（可能有程序正打开写入），退回发布前二次哈希复核：$($File.FullName) | $($_.Exception.Message)" "WARN" "source-lock-unavailable" @{ source=$File.FullName; index=$Index; total=$Total; reason=$_.Exception.Message }
            }
            $sourceShaTask = Start-SourceHashAsync $File.FullName
        } elseif (-not $Plan -and $ResumeFingerprint -eq "sample") {
            # V3.29.147：sample 口径同样先拿 FileShare.Read 读锁再取头部/中部/尾部各 1 MiB 的抽样指纹——
            # 拿不到锁（已有写占用 / 共享模式不支持）时退回发布前新鲜抽样复核；缓存命中（续跑判定已取过）
            # 不算“锁内取得”，仍由发布前的新鲜抽样复核兜底（与 hash 口径同一条取舍）。
            $cachedSampleBeforeLock = $false
            try { $cachedSampleBeforeLock = $script:SampleFingerprintCache.ContainsKey((Get-SourceFingerprintKey $File)) } catch { }
            try {
                $sourceReadLock = [IO.FileStream]::new($File.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read, 1, [IO.FileOptions]::None)
                $sourceSampleLockCanSkipRehash = -not $cachedSampleBeforeLock
                Write-Log "已持有源文件读锁（编码/校验/发布期间阻止写入与改名）：$($File.FullName)" "DEBUG" "source-lock-acquired" @{ source=$File.FullName; index=$Index; total=$Total; cachedSample=$cachedSampleBeforeLock; skipPublishRehash=$sourceSampleLockCanSkipRehash; fingerprintMode="sample" }
            } catch {
                Write-Log "无法取得源文件读锁（可能有程序正打开写入），退回发布前二次抽样复核：$($File.FullName) | $($_.Exception.Message)" "WARN" "source-lock-unavailable" @{ source=$File.FullName; index=$Index; total=$Total; reason=$_.Exception.Message; fingerprintMode="sample" }
            }
            $sourceSampleSha256 = Get-SampledSourceFingerprint $File
        }
        $encodeResult = Invoke-FfmpegWithProgress -Arguments ([string[]]$ffArgs.ToArray()) -DurationSeconds $duration -Index $Index -Total $Total -DisplayName $File.Name -SourcePath $File.FullName -StderrLog $fileLogPath
        $encodeSeconds = [math]::Round($encodeResult.ElapsedSeconds, 2)
        if (Test-QueueCancelled) {
            # Cancelled mid-encode: the temp is complete but unpublished, so dropping it leaves no
            # half-formal output and the next run starts the file from scratch.
            $script:QueueCancelRequested = $true
            try { if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force } } catch { Write-SwallowedException "delete-cancelled-temp" $_.Exception.Message }
            Write-Log "队列请求取消，丢弃本文件已完成但未发布的编码产物：$($File.Name)" "WARN" "queue-cancelled" @{ source=$File.FullName; index=$Index; total=$Total; phase="post-encode" } -Key -Tone warn
            return
        }
        if ($encodeResult.ExitCode -ne 0 -and $requestedEncoder -eq "auto" -and $actualEncoder -eq "amf-hevc") {
            $amfFailureTail = ""
            if (Test-Path -LiteralPath $fileLogPath) { $amfFailureTail = (Get-Content -LiteralPath $fileLogPath -Tail 20 -ErrorAction SilentlyContinue) -join " | " }
            $fallbackVerdict = Get-EncoderFallbackVerdict $amfFailureTail
            if (-not $fallbackVerdict.Allowed) {
                # Retry only when the encoder is the suspect. IO/source faults fail the same way twice.
                throw "AMF 编码失败，且失败特征属于$($fallbackVerdict.Class)（$($fallbackVerdict.Why)），不做 x265 重试。退出码：$($encodeResult.ExitCode)。stderr 日志：$fileLogPath。末尾信息：$amfFailureTail"
            }
            try { if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force } } catch { Write-SwallowedException "delete-amf-failed-temp" $_.Exception.Message }
            Write-Log "AMF 实际编码失败，自动回退 x265；文件不会发布 AMF 失败产物。原因=$amfFailureTail" "WARN" "encoder-auto-fallback" @{ source=$File.FullName; from="amf-hevc"; to="x265"; phase="encode"; reason=$amfFailureTail } -Key -Tone warn
            $actualEncoder = "x265"
            $ffPlan = & $makeFfmpegPlan $actualEncoder $thumbCoverPath
            $ffArgs = $ffPlan.Arguments
            $transferTagDropped = $ffPlan.TransferTagDropped
            $sourceColorRange = $ffPlan.SourceColorRange
            Write-Log ("AMF 实际编码失败后 x265 参数：" + [string]::Join(" ", [string[]]$ffArgs.ToArray())) "DEBUG" "ffmpeg-args-fallback" @{ requestedEncoder=$requestedEncoder; encoder=$actualEncoder; phase="encode" }
            if ($EstimateSampleSeconds -gt 0) {
                $estimate = Invoke-FfmpegSampleEstimate -Arguments ([string[]]$ffArgs.ToArray()) -DurationSeconds $duration -SampleSeconds $EstimateSampleSeconds -Points $EstimateSamplePoints -Index $Index -Total $Total -DisplayName $File.Name -StderrLog ($fileLogPath + ".estimate-x265.log") -TempPath $temp
                if ($estimate.Success) {
                    if ($estimateCountedInBatchTotal) { $script:EstimatedEncodeSecondsTotal = [math]::Max(0.0, $script:EstimatedEncodeSecondsTotal - $estimatedEncodeSeconds) }
                    $estimateRealtimeFactor = [math]::Round($estimate.Speed,3)
                    $estimatedEncodeSeconds = [math]::Round(($duration / $estimate.Speed) + $estimate.ElapsedSeconds,1)
                    $estimateSampleElapsedSeconds += [math]::Round($estimate.ElapsedSeconds,2)
                    if ($estimate.SampleBytes -gt 0 -and $estimate.SampleSeconds -gt 0) {
                        $estimatedOutputBytes = [double]$estimate.SampleBytes * ($duration / $estimate.SampleSeconds)
                        $estimatedReductionPercent = if ($sourceBytes -gt 0) { [math]::Round((1 - ($estimatedOutputBytes / $sourceBytes))*100,2) } else { 0.0 }
                    }
                    $script:EstimatedThroughputBytesPerSecond = if ($estimatedEncodeSeconds -gt 0) { $sourceBytes / $estimatedEncodeSeconds } else { 0.0 }
                    $historyThroughputBytesPerSecond = if ($script:EncodedSecondsTotal -gt 0 -and $script:EncodedSourceBytesTotal -gt 0) { $script:EncodedSourceBytesTotal / $script:EncodedSecondsTotal } else { 0.0 }
                    $queueThroughputBytesPerSecond = if ($historyThroughputBytesPerSecond -gt 0) { $historyThroughputBytesPerSecond } else { $script:EstimatedThroughputBytesPerSecond }
                    $throughputSource = if ($historyThroughputBytesPerSecond -gt 0) { "history" } else { "sample" }
                    $script:EstimatedEncodeSecondsTotal += $estimatedEncodeSeconds
                    $estimateCountedInBatchTotal = $true
                    $estimatedBatchRemainingSeconds = ($duration / $estimate.Speed) + $(if ($queueThroughputBytesPerSecond -gt 0) { [double]$script:PendingSourceBytes / $queueThroughputBytesPerSecond } else { 0.0 })
                    $estimatedBatchFinishAt = (Get-Date).AddSeconds($estimatedBatchRemainingSeconds).ToString("yyyy-MM-dd HH:mm:ss")
                    Write-Log ("回退 x265 后重新预估：{0} | 实时倍速 {1:N2}x | 本文件总耗时 {2} | 预计输出 {3:N2} MB | 预计缩减 {4:N2}% | 本批次预计剩余 {5} | 预计完成 {6}" -f $File.Name,$estimateRealtimeFactor,(Format-Clock $estimatedEncodeSeconds),($estimatedOutputBytes/1MB),$estimatedReductionPercent,(Format-Clock $estimatedBatchRemainingSeconds),$estimatedBatchFinishAt) "INFO" "encode-time-estimate" @{ source=$File.FullName; encoder=$actualEncoder; estimateRealtimeFactor=$estimateRealtimeFactor; estimatedEncodeSeconds=$estimatedEncodeSeconds; estimatedOutputBytes=[long]$estimatedOutputBytes; estimatedReductionPercent=$estimatedReductionPercent; estimatedBatchRemainingSeconds=$estimatedBatchRemainingSeconds; estimatedBatchFinishAt=$estimatedBatchFinishAt; fallback=$true; shortClipCapped=[bool]$estimate.ShortClipCapped; throughputSource=$throughputSource } -Key -Tone warn
                }
            }
            $encodeResult = Invoke-FfmpegWithProgress -Arguments ([string[]]$ffArgs.ToArray()) -DurationSeconds $duration -Index $Index -Total $Total -DisplayName ($File.Name + " [x265 fallback]") -SourcePath $File.FullName -StderrLog $fileLogPath
            $encodeSeconds = [math]::Round($encodeResult.ElapsedSeconds, 2)
        }
        if ($encodeResult.ExitCode -ne 0) {
            $tail = ""
            if (Test-Path -LiteralPath $fileLogPath) { $tail = (Get-Content -LiteralPath $fileLogPath -Tail 25 -ErrorAction SilentlyContinue) -join " | " }
            throw "FFmpeg 编码失败，退出码：$($encodeResult.ExitCode)。stderr 日志：$fileLogPath。末尾信息：$tail"
        }
        if (-not (Test-Path -LiteralPath $temp) -or (Get-Item -LiteralPath $temp).Length -lt 1024) { throw "输出文件不存在或异常过小" }

        # ---- V3.29.11 低收益自动重试（-LowGainRetries）----
        # 全解码校验按分钟算，而"产物比源还大"在编码结束那一刻就已经知道了。这里先按真实体积判一次：
        # 不达标且还有额度，就换更激进的参数重编到另一个临时文件，只有真的更小才替换当前产物。
        # 影响面只有"本来就要被门槛整份丢弃"的文件——现在能正常发布的文件一个字节都不会变。
        # V3.29.12：$artifact* 永远是"当前 $temp 这份产物实际用的参数"。重试编码前才把 $AmfQpI/$CRF 抬高给 ffmpeg 计划用，
        # 重试失败/没更小/被取消时立刻还原，避免 CSV、清单、日志记成一份没被采用的参数。
        $artifactQpI = [int]$AmfQpI; $artifactQpP = [int]$AmfQpP; $artifactCrf = [int]$CRF
        $lowGainRetryCount = 0
        $lowGainRetryTrail = New-Object System.Collections.Generic.List[string]
        while ($LowGainRetries -gt 0 -and $lowGainRetryCount -lt $LowGainRetries -and $MinGainPercent -gt 0 -and -not $Plan) {
            $currentBytes = [long](Get-Item -LiteralPath $temp).Length
            $currentGain = Get-GainPercent -OutputBytes $currentBytes -SourceBytes $sourceBytes
            if ($currentGain -ge $MinGainPercent) { break }
            if (Test-QueueCancelled) { break }
            $nextQpI = [int]$artifactQpI; $nextQpP = [int]$artifactQpP; $nextCrf = [int]$artifactCrf
            if ($actualEncoder -eq "amf-hevc" -and $AmfRateControl -eq "cqp") {
                $nextQpI = [math]::Min(40, $nextQpI + 4); $nextQpP = [math]::Min(42, $nextQpP + 4)
                if ($nextQpI -eq [int]$AmfQpI -and $nextQpP -eq [int]$AmfQpP) {
                    Write-Log ("收益不足，但 AMF QP 已到重试上限（qp_i=$AmfQpI / qp_p=$AmfQpP），不再重试：{0}" -f $File.FullName) "WARN" "low-gain-retry-exhausted" @{ source=$File.FullName; encoder=$actualEncoder; qpI=$AmfQpI; qpP=$AmfQpP }
                    break
                }
                $escalationText = "AMF QP $AmfQpI/$AmfQpP → $nextQpI/$nextQpP"
            } elseif ($actualEncoder -eq "x265") {
                $nextCrf = [math]::Min(40, $nextCrf + 3)
                if ($nextCrf -eq [int]$CRF) {
                    Write-Log ("收益不足，但 x265 CRF 已到重试上限（CRF=$CRF），不再重试：{0}" -f $File.FullName) "WARN" "low-gain-retry-exhausted" @{ source=$File.FullName; encoder=$actualEncoder; crf=$CRF }
                    break
                }
                $escalationText = "x265 CRF $CRF → $nextCrf"
            } else {
                Write-Log ("收益不足，但当前速率控制（编码器={0} / {1}）没有可靠的更省旋钮，不重试：{2}" -f $actualEncoder,$AmfRateControl,$File.FullName) "WARN" "low-gain-retry-unsupported" @{ source=$File.FullName; encoder=$actualEncoder; amfRateControl=$AmfRateControl }
                break
            }
            # 重试产物与当前产物同目录，得先放得下：空间不够就老实放弃，别把盘写满。
            # 剩余空间必须现量：$outputDriveFreeBytes 是编码前的快照，那之后第一份产物已经占掉了 $currentBytes。
            $freeNow = -1.0
            try { $freeNow = [double][IO.DriveInfo]::new([IO.Path]::GetPathRoot($destDir)).AvailableFreeSpace } catch { $freeNow = -1.0 }
            if ($freeNow -ge 0 -and $freeNow -lt ($currentBytes + 64MB)) {
                Write-Log ("收益不足，但输出盘剩余空间不够再放一份重试产物（剩余 {0:N0} MB / 需要约 {1:N0} MB），不重试：{2}" -f ([long]$freeNow/1MB),(($currentBytes + 64MB)/1MB),$File.FullName) "WARN" "low-gain-retry-no-space" @{ source=$File.FullName; freeBytes=[long]$freeNow; currentBytes=$currentBytes }
                break
            }
            $attemptNo = $lowGainRetryCount + 1
            # 重试产物必须保留原扩展名：ffmpeg 靠扩展名认输出容器，xxx.mp4.retry1 会直接
            # "Unable to find a suitable output format"（实测退出码 -22）。
            $retryTemp = [IO.Path]::Combine([IO.Path]::GetDirectoryName($temp), ([IO.Path]::GetFileNameWithoutExtension($temp) + ".retry$attemptNo" + [IO.Path]::GetExtension($temp)))
            # V3.29.25：重试产物也登记——它同样可能因强杀/掉电留在磁盘上，只有登记过的路径
            # 才会被队列的强杀清理回收（清理只认 <jobId>.temps.txt，不做通配）。
            Register-QueueTemp -Path $retryTemp
            try { if (Test-Path -LiteralPath $retryTemp) { Remove-Item -LiteralPath $retryTemp -Force } } catch { Write-SwallowedException "delete-stale-retry-temp" $_.Exception.Message }
            # 参数就地抬高：后续的清单指纹、CSV 行、ffmpeg 参数日志都读这几个变量，必须记成实际用的值。
            $AmfQpI = $nextQpI; $AmfQpP = $nextQpP; $CRF = $nextCrf
            $retryPlan = & $makeFfmpegPlan $actualEncoder $thumbCoverPath $retryTemp
            $retryArgs = $retryPlan.Arguments
            Write-Log ("收益不足（{0:N2} MB → {1:N2} MB，{2:N2}%，门槛 {3}%），自动更激进重试 {4}/{5}：{6} | {7}" -f $srcMB,($currentBytes/1MB),$currentGain,$MinGainPercent,$attemptNo,$LowGainRetries,$escalationText,$File.FullName) "WARN" "low-gain-retry" @{ source=$File.FullName; encoder=$actualEncoder; attempt=$attemptNo; maxAttempts=$LowGainRetries; escalation=$escalationText; currentBytes=$currentBytes; currentGainPercent=$currentGain; minGainPercent=$MinGainPercent; qpI=$AmfQpI; qpP=$AmfQpP; crf=$CRF } -Key -Tone warn
            $retryResult = Invoke-FfmpegWithProgress -Arguments ([string[]]$retryArgs.ToArray()) -DurationSeconds $duration -Index $Index -Total $Total -DisplayName ($File.Name + " [重试 $attemptNo]") -SourcePath $File.FullName -StderrLog ($fileLogPath + ".retry$attemptNo.log")
            $lowGainRetryCount = $attemptNo
            if ($retryResult.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $retryTemp) -or (Get-Item -LiteralPath $retryTemp).Length -lt 1024) {
                try { if (Test-Path -LiteralPath $retryTemp) { Remove-Item -LiteralPath $retryTemp -Force } } catch { Write-SwallowedException "delete-failed-retry-temp" $_.Exception.Message }
                $AmfQpI = $artifactQpI; $AmfQpP = $artifactQpP; $CRF = $artifactCrf
                if (Test-QueueCancelled) { break }   # 取消导致 ffmpeg 被杀：不是"重试失败"，交给循环后的取消收口
                Write-Log ("更激进重试编码失败（退出码 {0}），放弃重试，保留原参数产物并照常按门槛判定：{1}" -f $retryResult.ExitCode,$File.FullName) "WARN" "low-gain-retry-failed" @{ source=$File.FullName; attempt=$attemptNo; exitCode=$retryResult.ExitCode }
                break
            }
            $retryBytes = [long](Get-Item -LiteralPath $retryTemp).Length
            $retryGain = Get-GainPercent -OutputBytes $retryBytes -SourceBytes $sourceBytes
            if ($retryBytes -lt $currentBytes) {
                try { Remove-Item -LiteralPath $temp -Force } catch { Write-SwallowedException "delete-superseded-temp" $_.Exception.Message }
                Move-Item -LiteralPath $retryTemp -Destination $temp -Force
                $encodeResult = $retryResult
                $artifactQpI = $nextQpI; $artifactQpP = $nextQpP; $artifactCrf = $nextCrf
                $encodeSeconds = [math]::Round($encodeSeconds + $retryResult.ElapsedSeconds, 2)
                $lowGainRetryTrail.Add(("{0} → {1:N2} MB（收益 {2:N2}%）" -f $escalationText,($retryBytes/1MB),$retryGain))
                Write-Log ("重试产物更小（{0:N2} MB → {1:N2} MB，收益 {2:N2}%），已替换当前产物：{3}" -f ($currentBytes/1MB),($retryBytes/1MB),$retryGain,$File.FullName) "INFO" "low-gain-retry-adopted" @{ source=$File.FullName; attempt=$attemptNo; previousBytes=$currentBytes; retryBytes=$retryBytes; retryGainPercent=$retryGain } -Key -Tone decision
            } else {
                try { Remove-Item -LiteralPath $retryTemp -Force } catch { Write-SwallowedException "delete-useless-retry-temp" $_.Exception.Message }
                $AmfQpI = $artifactQpI; $AmfQpP = $artifactQpP; $CRF = $artifactCrf
                Write-Log ("重试产物没有更小（{0:N2} MB，当前 {1:N2} MB），停止重试：{2}" -f ($retryBytes/1MB),($currentBytes/1MB),$File.FullName) "WARN" "low-gain-retry-no-gain" @{ source=$File.FullName; attempt=$attemptNo; retryBytes=$retryBytes; currentBytes=$currentBytes }
                break
            }
        }
        # 单待校验槽位：上一个文件的异步校验在本文件编码期间已经跑完/仍在跑，
        # 在进入本文件校验前先 join 并发布它，避免两个文件同时占校验槽。
        if ($null -ne $script:PendingOverlap) { Complete-PendingOverlap }
        # V3.29.12：重试期间被取消，别再跑完整解码校验（按分钟算）才发现该丢弃。
        if (Test-QueueCancelled) {
            $script:QueueCancelRequested = $true
            try { if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force } } catch { Write-SwallowedException "delete-cancelled-temp" $_.Exception.Message }
            Write-Log "队列请求取消，丢弃本文件已完成但未发布的编码产物：$($File.Name)" "WARN" "queue-cancelled" @{ source=$File.FullName; index=$Index; total=$Total; phase="post-retry" } -Key -Tone warn
            return
        }
        # V3.29.134：编码/校验重叠开关。只在显式 -OverlapVerify、实际编码器为 AMF 硬件编码、
        # 启用了完整解码校验且不是最后一个文件时走异步校验；x265/CPU、-NoDecodeVerify 与末文件保持同步。
        $canOverlapVerify = $script:OverlapVerifyRequested -and $actualEncoder -eq "amf-hevc" -and -not $NoDecodeVerify -and $Index -lt $Total
        # 收益不足的产物不会发布，不必为它起后台校验。
        if ($canOverlapVerify -and $MinGainPercent -gt 0 -and $sourceBytes -gt 0) {
            $preGateTempBytes = [long](Get-Item -LiteralPath $temp).Length
            $canOverlapVerify = (Get-GainPercent -OutputBytes $preGateTempBytes -SourceBytes $sourceBytes) -ge $MinGainPercent
        }
        if ($canOverlapVerify) {
            $overlapParams = @{
                File = $File; Temp = $temp; OutputWidth = $outputWidth; OutputHeight = $outputHeight; OutputProfile = $outputProfile; BitDepth = $bitDepth; Encoder = $actualEncoder; SourceColorRange = $sourceColorRange; Primaries = $primaries; Transfer = $transfer; ColorSpace = $colorSpace; TransferTagDropped = [bool]$transferTagDropped; Duration = [double]$duration; Fps = [double]$fps; AudioCount = [int]$audioCount; SubtitleCount = [int]$subtitleCount; ExpectThumbnail = [bool]($thumbStatus -eq "created"); ThumbnailMaxEdge = [int]$ThumbnailMaxEdge; ThumbnailRequireAspect = [bool]($thumbSource -eq "frame"); ThumbnailSource = [string]$thumbSource; NoDecodeVerify = [bool]$NoDecodeVerify; VerifyTimeoutSeconds = [int]$VerifyTimeoutSeconds; VerifyThreads = [int]$VerifyThreads; NoProgress = $true; Index = $Index; Total = $Total; Base = $base
            }
            # 交接时冻结单文件计时：收口发生在下一文件编码结束后，不冻结会把下一文件的编码时间
            # 算进本文件的 TotalElapsedSeconds。冻结后重叠行的 TotalElapsedSeconds 只含本文件编码段
            # （不含后台校验与发布），与同步行（含校验与发布）口径不同，跨行比较时需分别看 verifySeconds。
            $timer.Stop()
            $overlapJob = & $makeJob
            $overlapHandle = Start-VideoVerifyAsync -VerifyParams $overlapParams
            $script:PendingOverlap = @{ Index = $Index; Source = $File.FullName; Job = $overlapJob; Handle = $overlapHandle }
            Write-Log ("重叠校验已启动：{0}（后台校验，同时继续下一个文件）" -f $File.Name) "INFO" "overlap-verify-start" @{ source=$File.FullName; index=$Index; total=$Total; encoder=$actualEncoder }
            $handedOffToPipeline = $true
            return
        }
        Write-Log "编码结束，开始输出容器/流信息校验：$($File.Name)" "INFO" "validation-start" @{ source=$File.FullName; temp=$temp }
        if (-not $NoProgress) {
            Write-Progress -Id 1 -Activity "FFmpeg 批量压制" -Status "文件 $Index/$Total 输出校验：$($File.Name)" -PercentComplete ([math]::Min(99.9,((($Index - 0.01) / [math]::Max(1,$Total)) * 100.0)))
            Write-Progress -Id 2 -ParentId 1 -Activity "输出校验" -Status "检查容器、分辨率、时长、音轨和字幕" -PercentComplete 50
        }


        Complete-OneVerify (& $makeJob)
        $handedOffToPipeline = $true
    }
    catch {
        $catchRan = $true
        $errorText = $_.Exception.Message
        # A probe that timed out means the medium itself is not answering; re-probing it in the
        # finally block for a resolution class would double the stall per file for nothing.
        if ($errorText -match "ffprobe 探测超时") { $probeTimedOut = $true }
        if ($errorText -like "ffprobe 不是媒体文件*") {
            # Ambiguous extensions (.ts/.mpe) and broken downloads land here: it is a skip, not a
            # failure, so the batch exit code stays 0 for a directory that merely contains non-media.
            $status = "SKIPPED_NOT_MEDIA"
            $skipReason = "not-media"
            Write-Log "跳过（不是媒体文件）：$($File.FullName)" "WARN" "file-skip-not-media" @{ source=$File.FullName; status=$status; index=$Index; total=$Total; error=$errorText }
        } else {
            Write-Log ("失败：{0} | 原因：{1} | 日志：{2}" -f $File.Name,$errorText,$fileLogPath) "ERROR" "file-failed" @{ source=$File.FullName; output=$dest; status="FAILED"; index=$Index; total=$Total; error=$errorText; ffmpegLog=$fileLogPath }
        }
    }
    finally {
        if (-not $handedOffToPipeline) { Invoke-OneEpilogue (& $makeJob) }
    }
}
