#Requires -Version 7.0
# 视频引擎内部模块：VideoVerify.ps1（V3.29.124 Phase 1，自 Compress-Video.ps1 按职责拆出）。
# 由 Compress-Video.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Test-OutputMatchesPlan {
    # Structural + decode verification of the encoded temp file. Everything here throws on a
    # mismatch; the caller's catch turns it into FAILED with the message as the reason.
    [CmdletBinding()]
    param(
        [IO.FileInfo]$File,
        [string]$Temp,
        [int]$OutputWidth,
        [int]$OutputHeight,
        [string]$OutputProfile,
        [int]$BitDepth,
        [string]$Encoder,
        [string]$SourceColorRange,
        [string]$Primaries,
        [string]$Transfer,
        [string]$ColorSpace,
        [bool]$TransferTagDropped,
        [double]$Duration,
        [double]$Fps,
        [int]$AudioCount,
        [int]$SubtitleCount,
        [bool]$NoDecodeVerify,
        [int]$VerifyTimeoutSeconds,
        [int]$VerifyThreads = 0,
        [bool]$NoProgress,
        [int]$Index,
        [int]$Total,
        [string]$Base,
        # V3.24.0 cover expectations. ExpectThumbnail says the temp file must carry exactly one
        # attached_pic mjpeg; ThumbnailRequireAspect is set only for frame-generated covers, because a
        # source cover can legitimately be a square poster and must not be failed for that.
        [bool]$ExpectThumbnail = $false,
        [int]$ThumbnailMaxEdge = 640,
        [bool]$ThumbnailRequireAspect = $false,
        [string]$ThumbnailSource = "none"
    )
    $temp = $Temp; $outputWidth = $OutputWidth; $outputHeight = $OutputHeight
    $outputProfile = $OutputProfile; $bitDepth = $BitDepth; $Encoder = $Encoder
    $sourceColorRange = $SourceColorRange; $primaries = $Primaries; $transfer = $Transfer
    $colorSpace = $ColorSpace; $transferTagDropped = $TransferTagDropped
    $duration = $Duration; $fps = $Fps; $audioCount = $AudioCount; $subtitleCount = $SubtitleCount
    $NoDecodeVerify = $NoDecodeVerify; $VerifyTimeoutSeconds = $VerifyTimeoutSeconds
    $VerifyThreads = $VerifyThreads
    $NoProgress = $NoProgress; $Index = $Index; $Total = $Total; $base = $Base
        $outProbe = Get-Probe $temp
        $outProbeStreams = @(Get-ObjectField $outProbe "streams" @())
        # 封面本身也是一条 video 流：这里只能取"非 attached_pic"的那条当主视频，否则后面所有
        # 分辨率/编码/像素格式断言都会对着封面那张 mjpeg 做，而且会"通过"。
        $outVideoStreams = @($outProbeStreams | Where-Object { [string](Get-ObjectField $_ "codec_type" "") -eq "video" })
        $outCoverStreams = @($outVideoStreams | Where-Object { [int](Get-ObjectField (Get-ObjectField $_ "disposition") "attached_pic" 0) -eq 1 })
        $outVideo = @(Get-PrimaryVideoStream $outVideoStreams)
        if ($outVideo.Count -eq 0) { throw "输出文件没有可识别的视频流" }
        $outWidth = [int](Get-ObjectField $outVideo[0] "width" 0)
        $outHeight = [int](Get-ObjectField $outVideo[0] "height" 0)
        if ([math]::Abs($outWidth - $outputWidth) -gt 2 -or [math]::Abs($outHeight - $outputHeight) -gt 2) { throw "输出分辨率不符合预期：预期=${outputWidth}x${outputHeight} 实际=${outWidth}x${outHeight}" }
        $actualOutputCodec = [string](Get-ObjectField $outVideo[0] "codec_name" "")
        if ($actualOutputCodec -ne "hevc") { throw "输出视频编码不是 HEVC：$actualOutputCodec" }  # 本套件只归档 HEVC；若未来加 AV1/VP9 档位，这里与下面的 Profile 断言要改成按计划值比较
        $expectedProbeProfile = if ($outputProfile -eq "main10") { "Main 10" } else { "Main" }
        $actualOutputProfile = [string](Get-ObjectField $outVideo[0] "profile" "")
        if ($actualOutputProfile -ne $expectedProbeProfile) { throw "输出 HEVC Profile 不符合预期：预期=$expectedProbeProfile 实际=$actualOutputProfile" }
        $actualOutputPixFmt = [string](Get-ObjectField $outVideo[0] "pix_fmt" "")
        if ($bitDepth -eq 10) {
            if ($actualOutputPixFmt -ne "yuv420p10le") { throw "输出位深/像素格式不符合预期：预期=yuv420p10le 实际=$actualOutputPixFmt" }
        } elseif ($Encoder -eq "amf-hevc") {
            # AMF/FFmpeg builds may expose the encoder's 8-bit 4:2:0 output as nv12 or yuv420p.
            # Do not silently accept a bit-depth/chroma change; still require an 8-bit 4:2:0 format.
            if ($actualOutputPixFmt -notin @("nv12","yuv420p","yuvj420p")) {
                throw "AMF 输出位深/像素格式不符合预期：8-bit 4:2:0 实际=$actualOutputPixFmt"
            }
        } elseif ($actualOutputPixFmt -notin @("yuv420p","yuvj420p")) {
            throw "输出位深/像素格式不符合预期：8-bit 4:2:0 实际=$actualOutputPixFmt"
        }
        $actualOutputRange = [string](Get-ObjectField $outVideo[0] "color_range" "")
        if ($sourceColorRange -in @("tv","pc") -and $actualOutputRange -ne $sourceColorRange) {
            throw "输出色彩范围与源不一致：预期=$sourceColorRange 实际=$actualOutputRange"
        }
        $expectedColorTags = @{
            color_primaries = $primaries
            color_transfer = $transfer
            color_space = $colorSpace
        }
        foreach ($fieldName in $expectedColorTags.Keys) {
            $expectedColor = [string]$expectedColorTags[$fieldName]
            if (-not [string]::IsNullOrWhiteSpace($expectedColor) -and $expectedColor -ne "unknown") {
                $actualColor = [string](Get-ObjectField $outVideo[0] $fieldName "")
                if ($fieldName -eq "color_transfer" -and $transferTagDropped) {
                    # libx265 cannot signal gamma22/gamma28; the tag is dropped by design.
                    if ($actualColor -notin @("unknown","")) { throw "输出色彩元数据不一致：$fieldName 预期可丢失，实际=$actualColor" }
                } elseif ($actualColor -ne $expectedColor) {
                    throw "输出色彩元数据不一致：$fieldName 预期=$expectedColor 实际=$actualColor"
                }
            }
        }
        $outDuration = Convert-ToInvariantDouble (Get-ObjectField (Get-ObjectField $outProbe "format") "duration")
        if ($outDuration -le 0) { $outDuration = Convert-ToInvariantDouble (Get-ObjectField $outVideo[0] "duration") }
        if ($outDuration -le 0) {
            $outDurationTs = Convert-ToInvariantDouble (Get-ObjectField $outVideo[0] "duration_ts")
            $outTimeBase = Convert-Fraction ([string](Get-ObjectField $outVideo[0] "time_base" "0/0"))
            if ($outDurationTs -gt 0 -and $outTimeBase -gt 0) { $outDuration = $outDurationTs * $outTimeBase }
        }
        if ($outDuration -le 0) { throw "FFprobe 未能读取输出时长" }
        # Allow one frame plus a small timestamp-rounding floor; if FPS is unknown, fall
        # back to 100 ms. Cap at 2 s so a fixed tolerance cannot hide short-clip truncation.
        $frameDurationTolerance = if ($fps -gt 0) { 1.0 / $fps } else { 0.1 }
        $allowedDelta = [math]::Min(2.0, [math]::Max(0.02, [math]::Max($frameDurationTolerance, $duration * 0.001)))
        if ([math]::Abs($outDuration - $duration) -gt $allowedDelta) { throw "输出时长偏差过大：源=$duration 输出=$outDuration" }
        $outAudioCount = @($outProbeStreams | Where-Object { [string](Get-ObjectField $_ "codec_type" "") -eq "audio" }).Count
        if ($outAudioCount -ne $audioCount) { throw "音轨数量不一致：源=$audioCount 输出=$outAudioCount" }
        $outSubtitleCount = @($outProbeStreams | Where-Object { [string](Get-ObjectField $_ "codec_type" "") -eq "subtitle" }).Count
        if ($outSubtitleCount -ne $subtitleCount) { throw "文本字幕数量不一致：源可映射=$subtitleCount 输出=$outSubtitleCount" }

        # 封面断言：数量、编码、长边，以及"非封面视频流恰 1 条" —— 最后这条是防止将来再叠加
        # 一条视频流时静默通过。宽高比只对 frame 来源强制（源封面可能是方图海报）。
        $nonCoverVideoCount = @($outVideoStreams | Where-Object { [int](Get-ObjectField (Get-ObjectField $_ "disposition") "attached_pic" 0) -ne 1 }).Count
        if ($ExpectThumbnail) {
            if ($outCoverStreams.Count -ne 1) { throw "输出封面流数量不符合预期：预期=1 实际=$($outCoverStreams.Count)（来源=$ThumbnailSource）" }
            $coverCodec = [string](Get-ObjectField $outCoverStreams[0] "codec_name" "")
            if ($coverCodec -ne "mjpeg") { throw "输出封面不是 mjpeg：$coverCodec（来源=$ThumbnailSource；源封面必须被规范化，-c copy 不会把 PNG 变成 JPEG）" }
            $coverWidth = [int](Get-ObjectField $outCoverStreams[0] "width" 0)
            $coverHeight = [int](Get-ObjectField $outCoverStreams[0] "height" 0)
            if ($coverWidth -le 0 -or $coverHeight -le 0) { throw "输出封面尺寸不可读：${coverWidth}x${coverHeight}" }
            $coverLongEdge = [math]::Max($coverWidth, $coverHeight)
            if ($coverLongEdge -gt ($ThumbnailMaxEdge + 2)) { throw "封面长边超出上限：长边=$coverLongEdge 上限=$ThumbnailMaxEdge" }
            if ($nonCoverVideoCount -ne 1) { throw "输出非封面视频流数量不符合预期：预期=1 实际=$nonCoverVideoCount" }
            if ($ThumbnailRequireAspect -and $outputHeight -gt 0) {
                $expectedCoverAspect = $outputWidth / [double]$outputHeight
                $actualCoverAspect = $coverWidth / [double]$coverHeight
                if ([math]::Abs($actualCoverAspect - $expectedCoverAspect) / $expectedCoverAspect -gt 0.02) {
                    throw ("封面宽高比与输出画幅不一致：封面={0:N3} 输出={1:N3}" -f $actualCoverAspect, $expectedCoverAspect)
                }
            }
        } elseif ($outCoverStreams.Count -ne 0) {
            throw "未请求封面但输出含 $($outCoverStreams.Count) 条 attached_pic 流"
        }


        if (-not $NoDecodeVerify) {
            # 全解码验证的合理上限随媒体时长走：1.5 倍实时足够宽松（解码通常快于实时），
            # 但坏盘/断开的网络共享不会因为"视频很长"就该等一小时。
            $verifyLimit = Resolve-StageTimeout -Configured $VerifyTimeoutSeconds -DurationSeconds ([double]$Duration) -Factor 1.5 -Minimum 120
            # V3.29.130：验证解码限线程（-threads 在 -i 之前；0/自动推导为 0 时不传 = ffmpeg 默认全核）。
            $verifyThreadArgs = @(Get-DecodeVerifyThreadArgs -Threads $VerifyThreads)
            $verifyThreadsEffective = if ($verifyThreadArgs.Count -gt 0) { [int]$verifyThreadArgs[1] } else { 0 }
            Write-Log "执行完整视频/音频解码回归检查：$base" "INFO" "decode-verify-start" @{ source=$File.FullName; temp=$temp; verifyTimeoutSeconds=$verifyLimit; configured=$VerifyTimeoutSeconds; verifyThreads=$verifyThreadsEffective }
            if (-not $NoProgress) { Write-Progress -Id 2 -ParentId 1 -Activity "完整解码验证" -Status "正在完整读取视频和音频流；大文件可能需要较长时间" -PercentComplete 0 }
            $decodeCheck = Invoke-LoggedNative $script:FFmpeg (@("-nostdin","-v","error","-xerror") + $verifyThreadArgs + @("-i",$temp,"-map","0:v:0","-map","0:a?","-f","null","NUL")) $script:LogFile -TimeoutSeconds $verifyLimit -PollCancel
            if ($decodeCheck.Cancelled) {
                # V3.29.131（复审 P1-1）：取消必须单独返回，不能落进下面的退出码归因——
                # 被杀掉的解码在归因里会被当成"产物解码失败"，整行被记成 FAILED。
                Write-Log "队列请求取消，终止完整解码验证：$base" "WARN" "decode-verify-cancelled" @{ source=$File.FullName; temp=$temp; index=$Index; total=$Total } -Key -Tone warn
                return [pscustomobject]@{
                    Cancelled = $true
                    Probe = $outProbe; Video = $outVideo; Duration = [double]$outDuration
                    AudioCount = [int]$outAudioCount; SubtitleCount = [int]$outSubtitleCount
                    VideoStreamCount = [int]$outVideoStreams.Count
                    CoverStream = $(if ($outCoverStreams.Count -eq 1) { $outCoverStreams[0] } else { $null })
                }
            }
            if ($decodeCheck.TimedOut) {
                Write-Log "完整解码检查超时（$verifyLimit 秒），输出未提交：$($File.FullName)" "ERROR" "decode-verify-timeout" @{ source=$File.FullName; temp=$temp; verifyTimeoutSeconds=$verifyLimit; configured=$VerifyTimeoutSeconds }
                throw "完整解码检查超时（$verifyLimit 秒）：疑似坏盘、网盘断连或解码器卡死，输出未提交；-VerifyTimeoutSeconds 0 可关闭、-1 为按时长自动"
            }
            if ($decodeCheck.ExitCode -ne 0) {
                # P-001：不再只报退出码。先归因（哪条流、源还是产物、错在约哪一刻），
                # 再决定是直接失败还是按 -AudioFallback 重编码音频。
                $defect = Resolve-DecodeDefect -OutputPath $temp -SourcePath $File.FullName -TimeoutSeconds $verifyLimit
                $attributionCancelled = [bool]$defect.Detail.Cancelled -or ($null -ne $defect.Source -and [bool]$defect.Source.Cancelled)
                if ($attributionCancelled) {
                    Write-Log "队列请求取消，终止解码归因：$base" "WARN" "decode-verify-cancelled" @{ source=$File.FullName; temp=$temp; index=$Index; total=$Total; phase="attribution" } -Key -Tone warn
                    return [pscustomobject]@{
                        Cancelled = $true
                        Probe = $outProbe; Video = $outVideo; Duration = [double]$outDuration
                        AudioCount = [int]$outAudioCount; SubtitleCount = [int]$outSubtitleCount
                        VideoStreamCount = [int]$outVideoStreams.Count
                        CoverStream = $(if ($outCoverStreams.Count -eq 1) { $outCoverStreams[0] } else { $null })
                    }
                }
                $at = if ($null -ne $defect.Detail.Seconds) { "约 " + (Format-ApproxTimestamp $defect.Detail.Seconds) } else { "位置未知" }
                $what = switch ($defect.Kind) { "audio" { "音频" } "video" { "视频" } default { "产物" } }
                $script:DecodeDefect = $defect.Defect
                $detailText = if ($defect.Detail.FirstError) { $defect.Detail.FirstError } else { "无 stderr 文本" }
                # 注意：hashtable 字面量里不能写 if 语句（PS 会当成命令名找），先算好再塞进去。
                # 归因到哪条流，就只填那条流的"源也可解码"字段：视频坏帧时把结果塞进
                # sourceAudioDecodable 会让读事件的人以为音频出了问题。
                $sourceStreamOk = if ($defect.Source) { $defect.Source.Ok } else { $null }
                $sourceAudioOk = if ($defect.Kind -eq "audio") { $sourceStreamOk } else { $null }
                $sourceVideoOk = if ($defect.Kind -eq "video") { $sourceStreamOk } else { $null }
                Write-Log ("完整解码检查失败：{0}{1}（{2} 行报错；defect={3}）| 首条：{4} | {5}" -f $what, $at, $defect.Detail.ErrorLines, $defect.Defect, $detailText, $File.FullName) `
                    "ERROR" "decode-verify-failed" @{
                        source = $File.FullName; temp = $temp; stream = $defect.Kind; defect = $defect.Defect
                        approximateSeconds = $defect.Detail.Seconds; errorLines = $defect.Detail.ErrorLines
                        firstError = $detailText; exitCode = $decodeCheck.ExitCode
                        sourceAudioDecodable = $sourceAudioOk
                        sourceVideoDecodable = $sourceVideoOk
                    }

                if ($defect.Kind -eq "audio" -and $AudioFallback -eq "reencode") {
                    # 兜底：视频流复制、音频重编码一次。产物换掉后要重新 probe（音频编码变了），
                    # 并把 validationLevel 标出来——报告里"验证通过"不能假装音频还是原样复制的。
                    $fallbackPath = [IO.Path]::Combine([IO.Path]::GetDirectoryName($temp),
                        [IO.Path]::GetFileNameWithoutExtension($temp) + ".audiofix" + [IO.Path]::GetExtension($temp))
                    if (Test-Path -LiteralPath $fallbackPath) { Remove-Item -LiteralPath $fallbackPath -Force }
                    $fixArgs = @("-nostdin","-v","error","-y","-i",$temp,"-map","0","-c","copy","-c:a","aac","-b:a","128k",$fallbackPath)
                    $fix = Invoke-LoggedNative $script:FFmpeg $fixArgs $script:LogFile -TimeoutSeconds $verifyLimit -PollCancel
                    if ($fix.Cancelled) {
                        Write-Log "队列请求取消，终止音频兜底重编码：$base" "WARN" "decode-verify-cancelled" @{ source=$File.FullName; temp=$temp; index=$Index; total=$Total; phase="audio-fallback" } -Key -Tone warn
                        return [pscustomobject]@{
                            Cancelled = $true
                            Probe = $outProbe; Video = $outVideo; Duration = [double]$outDuration
                            AudioCount = [int]$outAudioCount; SubtitleCount = [int]$outSubtitleCount
                            VideoStreamCount = [int]$outVideoStreams.Count
                            CoverStream = $(if ($outCoverStreams.Count -eq 1) { $outCoverStreams[0] } else { $null })
                        }
                    }
                    $fixOk = $false
                    if ($fix.ExitCode -eq 0 -and (Test-Path -LiteralPath $fallbackPath)) {
                        $fixVideo = Test-StrictDecode -Path $fallbackPath -StreamSelector "0:v:0" -TimeoutSeconds $verifyLimit
                        if ($fixVideo.Cancelled) {
                            Write-Log "队列请求取消，终止音频兜底后严格解码：$base" "WARN" "decode-verify-cancelled" @{ source=$File.FullName; temp=$temp; index=$Index; total=$Total; phase="audio-fallback-verify" } -Key -Tone warn
                            return [pscustomobject]@{
                                Cancelled = $true
                                Probe = $outProbe; Video = $outVideo; Duration = [double]$outDuration
                                AudioCount = [int]$outAudioCount; SubtitleCount = [int]$outSubtitleCount
                                VideoStreamCount = [int]$outVideoStreams.Count
                                CoverStream = $(if ($outCoverStreams.Count -eq 1) { $outCoverStreams[0] } else { $null })
                            }
                        }
                        $fixAudio = Test-StrictDecode -Path $fallbackPath -StreamSelector "0:a?" -TimeoutSeconds $verifyLimit
                        if ($fixAudio.Cancelled) {
                            Write-Log "队列请求取消，终止音频兜底后严格解码：$base" "WARN" "decode-verify-cancelled" @{ source=$File.FullName; temp=$temp; index=$Index; total=$Total; phase="audio-fallback-verify" } -Key -Tone warn
                            return [pscustomobject]@{
                                Cancelled = $true
                                Probe = $outProbe; Video = $outVideo; Duration = [double]$outDuration
                                AudioCount = [int]$outAudioCount; SubtitleCount = [int]$outSubtitleCount
                                VideoStreamCount = [int]$outVideoStreams.Count
                                CoverStream = $(if ($outCoverStreams.Count -eq 1) { $outCoverStreams[0] } else { $null })
                            }
                        }
                        $fixOk = $fixVideo.Ok -and $fixAudio.Ok
                        if (-not $fixOk) { $detailText = if ($fixAudio.FirstError) { $fixAudio.FirstError } else { $fixVideo.FirstError } }
                    } else {
                        $detailText = ([string]$fix.Error -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
                    }
                    if ($fixOk) {
                        Remove-Item -LiteralPath $temp -Force
                        Move-Item -LiteralPath $fallbackPath -Destination $temp
                        $outProbe = Get-Probe $temp
                        $script:DecodeAudioFallbackUsed = $true
                        $validationLevel = "FULL_DECODE_AUDIO_FALLBACK"
                        Write-Log "音频兜底成功：音频已重编码（AAC 128k），产物通过严格解码 | $($File.FullName)" "WARN" "decode-audio-fallback-ok" @{
                            source = $File.FullName; temp = $temp; defect = $defect.Defect; approximateSeconds = $defect.Detail.Seconds
                        }
                    } else {
                        Remove-Item -LiteralPath $fallbackPath -Force -ErrorAction SilentlyContinue
                        throw "完整解码检查失败：${what}${at} ${detailText}（音频兜底重编码后仍不可解，defect=$($defect.Defect)）"
                    }
                } else {
                    $hint = if ($defect.Kind -eq "audio") { "；-AudioFallback reencode 可重编码音频后重试" } else { "" }
                    throw "完整解码检查失败：${what}${at} ${detailText}（defect=$($defect.Defect)$hint）"
                }
            }
            Write-Log "完整视频/音频解码回归检查通过：$base" "INFO" "decode-verify-success" @{ source=$File.FullName }
        }
    return [pscustomobject]@{
        Cancelled = $false
        Probe = $outProbe
        Video = $outVideo
        Duration = [double]$outDuration
        AudioCount = [int]$outAudioCount
        SubtitleCount = [int]$outSubtitleCount
        # 输出视频流总数（含封面）在清单里用于识别"这条产物本来有封面"，Commit 3 起写入。
        VideoStreamCount = [int]$outVideoStreams.Count
        CoverStream = $(if ($outCoverStreams.Count -eq 1) { $outCoverStreams[0] } else { $null })
    }
}

function Test-ExistingOutput {
    # Decides what to do with an already existing target when -Overwrite was not given: reuse it, or
    # one of the four "needs attention" skip states. Returns the decision plus whatever metrics the
    # existing manifest could supply, so the caller can reuse them for the row/summary without
    # probing the source again.
    [CmdletBinding()]
    param(
        [IO.FileInfo]$File,
        [string]$Dest,
        [string]$ManifestPath,
        [long]$SourceBytes,
        [string]$CurrentEncoderParamHash,
        [string]$CurrentThumbnailParamHash = "",
        [string]$ThumbnailMode = "none",
        [string]$ResumeFingerprint = "hash",
        [int]$Index = 1,
        [int]$Total = 1
    )
    $dest = $Dest; $manifestPath = $ManifestPath; $sourceBytes = $SourceBytes
    # V3.29.16：集中目录里读不到时回退产物旁的旧 sidecar（同一份清单的另一种历史落点）。
    $manifestPath = Get-ExistingManifestPath $dest $manifestPath
    $currentEncoderParamHash = $CurrentEncoderParamHash
    $currentThumbnailParamHash = $CurrentThumbnailParamHash
    $thumbnailMode = $ThumbnailMode
    $resumeFingerprint = $ResumeFingerprint
    $status = $null
    $skipReason = $null
    # StrictMode is on: every metric the caller may reuse is declared here so the collector below
    # can tell "not determined" ($null) from a real value.
    $outBytes = $null; $outMB = $null; $ratio = $null; $reduction = $null; $largerThanSource = $null
    $duration = $null; $width = $null; $height = $null; $displayWidth = $null; $displayHeight = $null
    $rotation = $null; $outputWidth = $null; $outputHeight = $null; $resolutionClass = $null
    $outputResolutionClass = $null; $validationLevel = $null; $outBitrateMbps = $null
    $outputPixelFormat = $null; $outputProfile = $null; $bitDepth = $null
    $audioCount = $null; $subtitleCount = $null
    # 复用行的封面信息来自清单（文件已存在，不再生成）；缺字段保持 $null，CSV 如实留空。
    $thumbMode = $null; $thumbSource = $null; $thumbBytes = $null
    $thumbStatus = $null; $thumbWidth = $null; $thumbHeight = $null
        try {
            $File.Refresh()
            if (-not $File.Exists) { throw "源文件已不存在：$($File.FullName)" }
            $existingProbe = Get-Probe $dest
            # 已有产物可能带封面（V3.24.0 或回填脚本加的）；取第一条 video 流会取到那张 mjpeg，
            # 于是 codec_name 不是 hevc，整条被误判成 SKIPPED_INVALID_EXISTING。
            $existingVideo = @(Get-PrimaryVideoStream (Get-ObjectField $existingProbe "streams" @()))
            if ($existingVideo.Count -eq 0 -or [string](Get-ObjectField $existingVideo[0] "codec_name" "") -ne "hevc") {
                $skipReason = "EXISTING_OUTPUT_IS_NOT_VALID_HEVC"
                $status = "SKIPPED_INVALID_EXISTING"
                Write-Log "目标文件不是可识别的 HEVC 视频；不会自动覆盖。有来源清单时用 -Overwrite 覆盖，没有清单时用 -ReplaceUntracked（源文件不动）：$dest" "ERROR"
            } elseif (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
                $skipReason = "EXISTING_OUTPUT_HAS_NO_PROVENANCE_SIDECAR"
                $status = "SKIPPED_UNTRACKED_EXISTING"
                if ($script:ManifestChainState -eq 'conflict') {
                    # §4.5：多份旧清单互相矛盾 —— 不采信任一份，按未托管处理并说清矛盾在哪。
                    $skipReason = "EXISTING_OUTPUT_MANIFESTS_CONFLICT"
                    Write-Log "目标文件有多份来源清单且互相矛盾（$($script:ManifestChainConflict)）；不采信任一份，按未托管处理。确认要重压时用 -Overwrite / -ReplaceUntracked：$dest" "WARN" "file-skip-manifest-conflict" @{ source=$File.FullName; output=$dest; status=$status; detail=$script:ManifestChainConflict; index=$Index; total=$Total }
                } else {
                    Write-Log "目标文件可播放但缺少本工程来源清单，无法确认源文件/CRF/分辨率设置是否一致；确认要重新压制时，可只删除这一个输出文件后重跑（无需 -Overwrite 整批重压），或用 -Overwrite：$dest" "WARN" "file-skip-untracked" @{ source=$File.FullName; output=$dest; status=$status; index=$Index; total=$Total }
                }
            } else {
                $existingManifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
                $sourceTicks = [long]$File.LastWriteTimeUtc.Ticks
                $sourceCurrentBytes = [long]$File.Length
                $expectedBytes = (Get-Item -LiteralPath $dest).Length
                $existingDuration = Convert-ToInvariantDouble (Get-ObjectField $existingProbe.format "duration")
                $manifestDuration = Convert-ToInvariantDouble (Get-ObjectField $existingManifest "outputDurationSeconds")
                $existingOutputPixFmt = [string](Get-ObjectField $existingVideo[0] "pix_fmt" "")
                $expectedOutputPixFmtFromManifest = [string](Get-ObjectField $existingManifest "outputPixelFormat" "")
                $existingOutputWidth = [int](Get-ObjectField $existingVideo[0] "width" 0)
                $existingOutputHeight = [int](Get-ObjectField $existingVideo[0] "height" 0)
                $manifestWidth = [int](Get-ObjectField $existingManifest "outputWidth" 0)
                $manifestHeight = [int](Get-ObjectField $existingManifest "outputHeight" 0)
                $existingAudioCount = @((Get-ObjectField $existingProbe "streams" @()) | Where-Object { [string](Get-ObjectField $_ "codec_type" "") -eq "audio" }).Count
                $existingSubtitleCount = @((Get-ObjectField $existingProbe "streams" @()) | Where-Object { [string](Get-ObjectField $_ "codec_type" "") -eq "subtitle" }).Count
                $manifestAudioCount = [int](Get-ObjectField $existingManifest "outputAudioCount" -1)
                $manifestSubtitleCount = [int](Get-ObjectField $existingManifest "outputSubtitleCount" -1)
                $durationTolerance = [math]::Max(2.0, $manifestDuration * 0.01)
                $outputStructureMatches =
                    ($manifestDuration -gt 0) -and
                    ($existingOutputPixFmt -eq $expectedOutputPixFmtFromManifest) -and
                    ([string](Get-ObjectField $existingManifest "outputProfile" "") -eq [string](Get-ObjectField $existingVideo[0] "profile" "")) -and
                    ($existingOutputWidth -eq $manifestWidth) -and
                    ($existingOutputHeight -eq $manifestHeight) -and
                    ($existingAudioCount -eq $manifestAudioCount) -and
                    ($existingSubtitleCount -eq $manifestSubtitleCount) -and
                    ([math]::Abs($existingDuration - $manifestDuration) -le $durationTolerance) -and
                    ([long](Get-ObjectField $existingManifest "outputBytes" 0) -eq [long]$expectedBytes)
                $manifestParamHash = [string](Get-ObjectField $existingManifest "encoderParamHash" "")
                $manifestAudioPolicy = [string](Get-ObjectField $existingManifest "audioPolicyVersion" "")
                $manifestRequestedEncoder = [string](Get-ObjectField $existingManifest "encoder" "")
                $manifestActualEncoder = [string](Get-ObjectField $existingManifest "actualEncoder" $manifestRequestedEncoder)
                $encoderPolicyMatches = ($manifestRequestedEncoder -eq [string]$Encoder)
                $expectedManifestParamHash = $currentEncoderParamHash
                if ($Encoder -eq "auto" -and $manifestActualEncoder -in @("x265","amf-hevc")) {
                    # Auto is a routing policy, not a forced re-encode policy. A previously verified
                    # x265 archive remains acceptable when switching the default to auto; new auto
                    # manifests store the actual encoder's signature so reruns can validate it.
                    $encoderPolicyMatches = $true
                    $expectedManifestParamHash = Get-StringSha256 (Get-EncoderParamSignature $manifestActualEncoder $X265Pools $X265FrameThreads $CRF $Profile $AmfRateControl ([bool]$AmfVbaq) ([bool]$AmfPreAnalysis) $AmfQuality $AmfQpI $AmfQpP)
                }
                # 迁移宽限（V3.28.0）：QP 进了参数指纹，"改一次模式默认值"就等于"整库重压"。
                # 这里额外算一份"按旧默认 24/26"的签名放行**这一次**迁移（电影 22/24）：
                # 只认该组合，不做通用放宽——手工把 QP 调到别的值仍按参数不符处理，
                # 否则"我要重压成 30/32"会被悄悄复用成 24/26 的旧产物。
                $legacyQpParamHash = ""
                $isQpMigrationTarget = ($Profile -eq "movie" -and $AmfQpI -eq 22 -and $AmfQpP -eq 24)
                if ($isQpMigrationTarget -and -not [string]::IsNullOrEmpty($manifestParamHash)) {
                    $legacyEncoderName = if ($Encoder -eq "auto" -and $manifestActualEncoder -in @("x265", "amf-hevc")) { $manifestActualEncoder } else { [string]$Encoder }
                    $legacyQpParamHash = Get-StringSha256 (Get-EncoderParamSignature $legacyEncoderName $X265Pools $X265FrameThreads $CRF $Profile $AmfRateControl ([bool]$AmfVbaq) ([bool]$AmfPreAnalysis) $AmfQuality 24 26)
                }
                # 续跑只比较"会改变产物"的键（V3.29.32，复审 D-112）。清单记着这份产物实际由哪个编码器产出：
                # 只有 x265 认 profile/crf/preset/pools/frame-threads；AMF CQP 的码流里没有这些键
                # （quality/rc/qp_i/qp_p/vbaq/pa 已经进了 encoderParamHash，qvbr 时 CRF 作为 level 也在里面）。
                # 以前无条件比对，在已归档的 AMF 库上改一下 -Preset 或 -CRF 就整批 SKIPPED_STALE_EXISTING
                # 重压一遍，而新产物与旧件逐字节无差别——纯烧算力。
                $comparisonEncoder = if ($manifestActualEncoder -in @("x265", "amf-hevc")) { $manifestActualEncoder } else { [string]$Encoder }
                $comparesX265Knobs = ($comparisonEncoder -ne "amf-hevc")
                $manifestX265KnobsDiffer =
                    ([string](Get-ObjectField $existingManifest "profile" "") -ne [string]$Profile) -or
                    ([int](Get-ObjectField $existingManifest "crf" -1) -ne [int]$CRF) -or
                    ([string](Get-ObjectField $existingManifest "preset" "") -ne [string]$Preset) -or
                    ([int](Get-ObjectField $existingManifest "x265Pools" -1) -ne [int]$X265Pools) -or
                    ([int](Get-ObjectField $existingManifest "x265FrameThreads" -1) -ne [int]$X265FrameThreads)
                $manifestMatches =
                    $outputStructureMatches -and
                    ([string](Get-ObjectField $existingManifest "kitVersion" "") -eq $script:ManifestSchemaVersion) -and
                    ([IO.Path]::GetFileName([string](Get-ObjectField $existingManifest "source" "")) -eq [string]$File.Name) -and
                    ([long](Get-ObjectField $existingManifest "sourceBytes" -1) -eq [long]$sourceCurrentBytes) -and
                    ([long](Get-ObjectField $existingManifest "sourceLastWriteUtcTicks" -1) -eq [long]$sourceTicks) -and
                    ((-not $comparesX265Knobs) -or ([string](Get-ObjectField $existingManifest "profile" "") -eq [string]$Profile)) -and
                    $encoderPolicyMatches -and
                    ((-not $comparesX265Knobs) -or ([int](Get-ObjectField $existingManifest "crf" -1) -eq [int]$CRF)) -and
                    ((-not $comparesX265Knobs) -or ([string](Get-ObjectField $existingManifest "preset" "") -eq [string]$Preset)) -and
                    ([int](Get-ObjectField $existingManifest "maxHeight" -1) -eq [int]$MaxHeight) -and
                    ([int](Get-ObjectField $existingManifest "maxShortEdge" 0) -eq [int]$MaxShortEdge) -and
                    ((-not $comparesX265Knobs) -or ([int](Get-ObjectField $existingManifest "x265Pools" -1) -eq [int]$X265Pools)) -and
                    ((-not $comparesX265Knobs) -or ([int](Get-ObjectField $existingManifest "x265FrameThreads" -1) -eq [int]$X265FrameThreads)) -and
                    ($manifestParamHash -eq "" -or $manifestParamHash -eq $expectedManifestParamHash -or ($legacyQpParamHash -ne "" -and $manifestParamHash -eq $legacyQpParamHash)) -and
                    ($manifestAudioPolicy -eq "" -or $manifestAudioPolicy -eq [string]$script:AudioPolicyVersion) -and
                    ([long](Get-ObjectField $existingManifest "outputBytes" -1) -eq [long]$expectedBytes)
                # -Encoder auto is a routing policy, so a verified output produced by the other codec is
                # reused instead of being re-encoded (an AMF archive must not be forced through x265).
                # The flip side: switching the default to auto does NOT put an existing x265 archive on
                # the GPU, and the ordinary skip line only says "parameters match". Say it once per
                # batch, with the escape hatch, so a whole library cannot quietly stay on the CPU path.
                if ($manifestMatches -and $manifestRequestedEncoder -ne [string]$Encoder -and -not $script:EncoderPolicyReuseLogged) {
                    Write-Log "续跑复用跨编码器产物（清单请求=$manifestRequestedEncoder 实际=$manifestActualEncoder，本次 -Encoder=$Encoder）；-Encoder auto 不会把已归档的 x265 产物改成 GPU 重压，需要时请对该目录使用 -Overwrite（本条仅记录一次）：$dest" "WARN" "encoder-policy-reuse" @{ source=$File.FullName; output=$dest; manifestEncoder=$manifestRequestedEncoder; manifestActualEncoder=$manifestActualEncoder; requestedEncoder=[string]$Encoder } -Key -Tone warn
                    $script:EncoderPolicyReuseLogged = $true
                }
                # 忽略这些键要能被看见：否则"改了 -Preset/-CRF 却没重压"只能靠猜。
                if ($manifestMatches -and (-not $comparesX265Knobs) -and $manifestX265KnobsDiffer -and -not $script:AmfKnobReuseLogged) {
                    Write-Log "续跑复用 AMF 产物：清单实际编码器为 $comparisonEncoder，profile/crf/preset/x265 线程设置不参与 AMF CQP 码流，故按参数指纹判定为有效（要按这些设置重压请对该目录使用 -Overwrite；本条仅记录一次）：$dest" "INFO" "existing-amf-knob-reuse" @{ source=$File.FullName; output=$dest; comparisonEncoder=$comparisonEncoder; manifestProfile=[string](Get-ObjectField $existingManifest "profile" ""); requestedProfile=[string]$Profile; manifestCrf=[int](Get-ObjectField $existingManifest "crf" -1); requestedCrf=[int]$CRF; manifestPreset=[string](Get-ObjectField $existingManifest "preset" ""); requestedPreset=[string]$Preset } -Key -Tone decision
                    $script:AmfKnobReuseLogged = $true
                }
                # 宽限命中要能被看见：否则"电影 QP 改了但产物没变"这件事只能靠猜。
                if ($manifestMatches -and $legacyQpParamHash -ne "" -and $manifestParamHash -eq $legacyQpParamHash -and -not $script:QpMigrationGraceLogged) {
                    Write-Log "迁移宽限：历史产物按旧默认 AMF QP 24/26 生成，与本次模式 QP $AmfQpI/$AmfQpP 不同，仍视为有效（本条仅记录一次；要按新 QP 重压请用 -Overwrite）：$dest" "INFO" "existing-qp-migration-grace" @{ source=$File.FullName; output=$dest; manifestQpI=24; manifestQpP=26; requestedQpI=$AmfQpI; requestedQpP=$AmfQpP } -Key -Tone decision
                    $script:QpMigrationGraceLogged = $true
                }
                # FFmpeg version and the absolute source folder are provenance only, not resume keys:
                # upgrading FFmpeg or moving/renaming the input folder must not invalidate verified outputs.
                # The output path is already derived from the relative source path; size + mtime identify
                # the *file*, but only the content hash below identifies the *content*. A copy, sync or
                # backup restore can replace a source and keep both size and mtime.
                $fingerprintMatches = $true
                $fingerprintReason = ""
                if ($manifestMatches -and $resumeFingerprint -eq "hash") {
                    $manifestSourceSha = [string](Get-ObjectField $existingManifest "sourceSha256" "")
                    if ([string]::IsNullOrEmpty($manifestSourceSha)) {
                        $fingerprintMatches = $false
                        $fingerprintReason = "MANIFEST_HAS_NO_SOURCE_SHA256"
                    } elseif ($manifestSourceSha -ne (Get-SourceFingerprint $File)) {
                        $fingerprintMatches = $false
                        $fingerprintReason = "SOURCE_CONTENT_CHANGED_SAME_SIZE_SAME_MTIME"
                    }
                } elseif ($manifestMatches -and $resumeFingerprint -eq "sample") {
                    # V3.29.147：sample 第三档。清单记了 sourceSampleSha256 就按抽样指纹比（头/中/尾各 1 MiB）；
                    # 只有 hash 口径清单（带完整 sourceSha256、没有抽样值）时退回全量哈希复核——"至少同等强度"，
                    # 不会为了换口径把整个 hash 归档库重压一遍。两者都没有（metadata 口径产出）才判 stale。
                    $manifestSampleSha = [string](Get-ObjectField $existingManifest "sourceSampleSha256" "")
                    $manifestSourceSha = [string](Get-ObjectField $existingManifest "sourceSha256" "")
                    if (-not [string]::IsNullOrEmpty($manifestSampleSha)) {
                        if ($manifestSampleSha -ne (Get-SampledSourceFingerprint $File)) {
                            $fingerprintMatches = $false
                            $fingerprintReason = "SOURCE_CONTENT_CHANGED_SAME_SIZE_SAME_MTIME"
                        }
                    } elseif (-not [string]::IsNullOrEmpty($manifestSourceSha)) {
                        if ($manifestSourceSha -ne (Get-SourceFingerprint $File)) {
                            $fingerprintMatches = $false
                            $fingerprintReason = "SOURCE_CONTENT_CHANGED_SAME_SIZE_SAME_MTIME"
                        }
                    } else {
                        $fingerprintMatches = $false
                        $fingerprintReason = "MANIFEST_HAS_NO_SOURCE_SAMPLE_SHA256"
                    }
                }
                $manifestFfmpegVersion = [string](Get-ObjectField $existingManifest "ffmpegVersion" "")
                if ($manifestFfmpegVersion -ne [string]$script:FFmpegVersion) {
                    # Log the provenance drift once per batch; every other file would repeat it.
                    if (-not $script:FfmpegVersionDriftLogged) {
                        Write-Log "已有输出由不同 FFmpeg 版本生成（清单：$manifestFfmpegVersion）；参数与源指纹一致，仍视为有效（本条仅记录一次）：$dest" "INFO" "existing-ffmpeg-version-differs" @{ source=$File.FullName; output=$dest; manifestFfmpegVersion=$manifestFfmpegVersion; currentFfmpegVersion=[string]$script:FFmpegVersion }
                        $script:FfmpegVersionDriftLogged = $true
                    }
                }
                if ([string](Get-ObjectField $existingManifest "kitVersion" "") -ne $script:ManifestSchemaVersion) {
                    $status = "SKIPPED_STALE_EXISTING"
                    $skipReason = "OUTPUT_MANIFEST_VERSION_REQUIRES_REVALIDATION"
                    Write-Log "已有输出来源清单来自旧版本；需要使用 -Overwrite 重新压制并建立 V$($script:ManifestSchemaVersion) 清单：$dest" "WARN" "file-skip-old-manifest" @{ source=$File.FullName; output=$dest; status=$status; index=$Index; total=$Total }
                } elseif (-not $outputStructureMatches) {
                    $status = "SKIPPED_INVALID_EXISTING"
                    $skipReason = "OUTPUT_STRUCTURE_DOES_NOT_MATCH_PROVENANCE_SIDECAR"
                    Write-Log "目标文件可读取，但编码/尺寸/位深/时长/字节数与来源清单不一致；不会自动覆盖：$dest" "ERROR" "file-skip-invalid-structure" @{ source=$File.FullName; output=$dest; status=$status; index=$Index; total=$Total }
                } elseif ($manifestMatches -and -not $fingerprintMatches) {
                    $status = "SKIPPED_STALE_EXISTING"
                    $skipReason = $fingerprintReason
                    $contentChangedHint = if ($fingerprintReason -eq "SOURCE_CONTENT_CHANGED_SAME_SIZE_SAME_MTIME") { if ($resumeFingerprint -eq "sample") { "大小与修改时间都相同，抽样内容指纹不同（仅覆盖头/中/尾各 1 MiB；怀疑非抽样段被改可用 -ResumeFingerprint hash 复核）" } else { "大小与修改时间都相同，SHA-256 不同" } } elseif ($fingerprintReason -eq "MANIFEST_HAS_NO_SOURCE_SAMPLE_SHA256") { "清单缺少源抽样内容指纹，无法证明是本源产物" } else { "清单缺少源 SHA-256，无法证明是本源产物" }
                    Write-Log "目标文件与当前源文件的内容指纹不一致（$contentChangedHint）；不会自动覆盖，使用 -Overwrite 重新压制：$dest" "WARN" "file-skip-content-changed" @{ source=$File.FullName; output=$dest; status=$status; index=$Index; total=$Total; fingerprintMode=$resumeFingerprint; reason=$fingerprintReason }
                } elseif ($manifestMatches) {
                    $existingDecodePassed = $true
                    $existingDecodeTimeout = $false
                    if ($VerifyExistingDecode) {
                        # V3.29.130 修：这里原来用 [double]$duration，而 $duration 到 :444 才被赋值，此处恒为 $null → 0，
                        # Resolve-StageTimeout 永远返回下限 120 秒：长片（≥2 小时按 1.5 倍应给 ≥180 分钟）的既有产物
                        # 验证只有 2 分钟预算，慢机/软解 4K 会超时误判 SKIPPED_INVALID_EXISTING。改用 $existingDuration。
                        $existingVerifyLimit = Resolve-StageTimeout -Configured $VerifyTimeoutSeconds -DurationSeconds ([double]$existingDuration) -Factor 1.5 -Minimum 120
                        $existingVerifyThreadArgs = @(Get-DecodeVerifyThreadArgs)
                        $existingVerifyThreads = if ($existingVerifyThreadArgs.Count -gt 0) { [int]$existingVerifyThreadArgs[1] } else { 0 }
                        Write-Log "对已存在的匹配输出执行完整解码验证：$dest" "INFO" "existing-decode-verify-start" @{ source=$File.FullName; output=$dest; verifyTimeoutSeconds=$existingVerifyLimit; configured=$VerifyTimeoutSeconds; verifyThreads=$existingVerifyThreads }
                        $existingDecode = Invoke-LoggedNative $script:FFmpeg (@("-nostdin","-v","error","-xerror") + $existingVerifyThreadArgs + @("-i",$dest,"-map","0:v:0","-map","0:a?","-f","null","NUL")) $script:LogFile -TimeoutSeconds $existingVerifyLimit -PollCancel
                        if ($existingDecode.Cancelled) {
                            Write-Log "队列请求取消，终止既有产物完整解码验证：$dest" "WARN" "existing-decode-verify-cancelled" @{ source=$File.FullName; output=$dest; index=$Index; total=$Total } -Key -Tone warn
                            return [pscustomobject]@{ Status = $null; SkipReason = $null; Metrics = @{}; Cancelled = $true }
                        }
                        if ($existingDecode.TimedOut) {
                            $existingDecodePassed = $false
                            $existingDecodeTimeout = $true
                            Write-Log "已有输出的完整解码验证超时（$existingVerifyLimit 秒），疑似坏盘/网盘断连：$dest" "ERROR" "existing-decode-verify-timeout" @{ source=$File.FullName; output=$dest; verifyTimeoutSeconds=$existingVerifyLimit; configured=$VerifyTimeoutSeconds }
                        } elseif ($existingDecode.ExitCode -ne 0) {
                            $existingDecodePassed = $false
                        }
                    }
                    if ($existingDecodePassed) {
                        # Populate output byte metrics for verified existing files. This lets
                        # resume-run summaries report the output corpus instead of 0 bytes.
                        $outBytes = [double]$expectedBytes
                        $outMB = [math]::Round($outBytes / 1MB, 2)
                        if ($sourceBytes -gt 0 -and $outBytes -gt 0) {
                            $ratio = [math]::Round($sourceBytes / $outBytes, 3)
                            $reduction = [math]::Round((1 - ($outBytes / $sourceBytes)) * 100, 2)
                            $largerThanSource = $outBytes -gt $sourceBytes
                        }
                        $duration = $existingDuration
                        $width = [int](Get-ObjectField $existingManifest "sourceWidth" 0)
                        $height = [int](Get-ObjectField $existingManifest "sourceHeight" 0)
                        $manifestDisplayWidth = [int](Get-ObjectField $existingManifest "sourceDisplayWidth" 0)
                        $manifestDisplayHeight = [int](Get-ObjectField $existingManifest "sourceDisplayHeight" 0)
                        if ($manifestDisplayWidth -gt 0 -and $manifestDisplayHeight -gt 0) {
                            $displayWidth = $manifestDisplayWidth
                            $displayHeight = $manifestDisplayHeight
                            $rotation = Convert-ToInvariantDouble (Get-ObjectField $existingManifest "sourceRotation" 0)
                        } else {
                            # Legacy (V3.9 and older) manifest: re-probe the source rather than
                            # substituting coded dimensions, otherwise an anamorphic 1280x720
                            # SAR 2:1 output is reported as HD on resume but QHD on first encode.
                            try {
                                $resumeProbe = Get-Probe $File.FullName
                                $resumeVideo = @((Get-ObjectField $resumeProbe "streams" @()) | Where-Object {
                                    [string](Get-ObjectField $_ "codec_type" "") -eq "video" -and
                                    [int](Get-ObjectField (Get-ObjectField $_ "disposition") "attached_pic" 0) -ne 1
                                } | Select-Object -First 1)
                                if ($resumeVideo.Count -gt 0) {
                                    $resumeGeometry = Get-DisplayGeometry $resumeVideo[0]
                                    $width = [int]$resumeGeometry.Width
                                    $height = [int]$resumeGeometry.Height
                                    $displayWidth = [int]$resumeGeometry.DisplayWidth
                                    $displayHeight = [int]$resumeGeometry.DisplayHeight
                                    $rotation = [double]$resumeGeometry.Rotation
                                }
                            } catch {
                                Write-Log "旧清单缺少显示尺寸，重新探测源失败，暂按编码尺寸归类：$dest | $($_.Exception.Message)" "WARN" "resume-geometry-probe-failed" @{ source=$File.FullName; output=$dest }
                            }
                        }
                        if ($displayWidth -le 0 -or $displayHeight -le 0) { $displayWidth = $width; $displayHeight = $height }
                        $outputWidth = $existingOutputWidth
                        $outputHeight = $existingOutputHeight
                        $resolutionClass = Get-ResolutionClass $displayWidth $displayHeight
                        $outputResolutionClass = Get-ResolutionClass $outputWidth $outputHeight
                        # Verification tier of the existing output: what was proven back then,
                        # plus what was just proven now with -VerifyExistingDecode.
                        $manifestFullDecode = Get-ObjectField $existingManifest "fullDecodeVerified" $null
                        $validationLevel =
                            if ($VerifyExistingDecode) { "FULL_DECODE" }
                            elseif ($null -eq $manifestFullDecode) { "UNKNOWN" }
                            elseif ([bool]$manifestFullDecode) { "FULL_DECODE" }
                            else { "STRUCTURE_ONLY" }
                        if ($duration -gt 0) { $outBitrateMbps = [math]::Round(($outBytes * 8 / $duration) / 1000000, 3) }
                        $outputPixelFormat = $existingOutputPixFmt
                        $outputProfile = [string](Get-ObjectField $existingVideo[0] "profile" "")
                        $bitDepth = if ($existingOutputPixFmt -match "(?i)(10|12|14|16)") { [int]([regex]::Match($existingOutputPixFmt, "(10|12|14|16)").Value) } else { 8 }
                        $audioCount = $existingAudioCount
                        $subtitleCount = $existingSubtitleCount
                        # ---- V3.24.0 封面复用判定（§5.5） ----
                        # 封面不是复用键：参数变了只提醒，不重压；旧清单没有封面字段也照常复用，
                        # 否则升级到 V3.24.0 会把整库打到 SKIPPED_STALE_EXISTING / 全量重压。
                        $manifestThumbMode = [string](Get-ObjectField $existingManifest "thumbnailMode" "")
                        $manifestThumbStatus = [string](Get-ObjectField $existingManifest "thumbnailStatus" "")
                        $manifestThumbSource = [string](Get-ObjectField $existingManifest "thumbnailSource" "")
                        $manifestThumbHash = [string](Get-ObjectField $existingManifest "thumbnailParamHash" "")
                        $wantsThumbnail = (-not [string]::IsNullOrEmpty($thumbnailMode)) -and $thumbnailMode -ne "none"
                        if (-not [string]::IsNullOrEmpty($manifestThumbMode)) {
                            $thumbMode = $manifestThumbMode
                            $thumbSource = if ($manifestThumbSource) { $manifestThumbSource } else { "none" }
                            $thumbStatus = if ($manifestThumbStatus) { $manifestThumbStatus } else { "none" }
                            $thumbBytes = [long](Get-ObjectField $existingManifest "thumbnailBytes" 0)
                            $thumbWidth = [int](Get-ObjectField $existingManifest "thumbnailWidth" 0)
                            $thumbHeight = [int](Get-ObjectField $existingManifest "thumbnailHeight" 0)
                            if ($wantsThumbnail -and $manifestThumbStatus -eq "created" -and $manifestThumbHash -and $manifestThumbHash -ne $currentThumbnailParamHash) {
                                Write-Log "已有输出带封面，但封面参数（尺寸/质量/取帧位置）与清单记录不同；V3.24.0 不重压、不补写，按原样复用。需要新封面时用 -Overwrite 或回填脚本：$dest" "WARN" "thumbnail-params-changed" @{ source=$File.FullName; output=$dest; manifestMode=$manifestThumbMode; requestedMode=$thumbnailMode; manifestThumbnailParamHash=$manifestThumbHash; currentThumbnailParamHash=$currentThumbnailParamHash }
                            } elseif ($wantsThumbnail -and $manifestThumbStatus -eq "failed" -and $thumbnailMode -in @("auto","frame")) {
                                Write-Log "已有输出上次封面生成失败；本次直接复用、不自动重试（避免每次续跑都重复取帧）。需要封面时用 -Overwrite：$dest" "WARN" "thumbnail-failed-existing" @{ source=$File.FullName; output=$dest; manifestMode=$manifestThumbMode; requestedMode=$thumbnailMode }
                            }
                        } elseif ($wantsThumbnail) {
                            $thumbMode = ""
                            $thumbStatus = "none"
                            $thumbSource = "none"
                            Write-Log "已有输出是 V3.24.0 之前的产物、没有封面；按参数复用、不重压。需要封面时对该文件用 -Overwrite，或用 Add-VideoThumbnail.ps1 回填：$dest" "INFO" "output-without-thumbnail" @{ source=$File.FullName; output=$dest; requestedMode=$thumbnailMode }
                            $script:ThumbnailMissingCount++
                        }
                        $status = "SKIPPED_EXISTS"
                        $skipReason = if ($VerifyExistingDecode) { "SOURCE_MANIFEST_AND_FULL_DECODE_MATCH" } else { "SOURCE_AND_ENCODING_MANIFEST_MATCH" }
                        Write-Log "跳过（源文件指纹、输出结构及压制参数与清单一致）：$dest" "INFO" "file-skip" @{ source=$File.FullName; output=$dest; status=$status; index=$Index; total=$Total; outputBytes=$outBytes; reductionPercent=$reduction; compressionRatio=$ratio; fullDecodeVerified=[bool]$VerifyExistingDecode; validationLevel=$validationLevel } -Key -Tone note
                    } else {
                        $status = "SKIPPED_INVALID_EXISTING"
                        $skipReason = if ($existingDecodeTimeout) { "EXISTING_OUTPUT_DECODE_VERIFY_TIMEOUT" } else { "EXISTING_OUTPUT_FULL_DECODE_FAILED" }
                        Write-Log "已有输出完整解码失败；不会自动覆盖，请检查后使用 -Overwrite：$dest" "ERROR" "existing-decode-verify-failed" @{ source=$File.FullName; output=$dest; status=$status }
                    }
                } else {
                    $status = "SKIPPED_STALE_EXISTING"
                    $skipReason = "SOURCE_OR_ENCODING_SETTINGS_CHANGED"
                    Write-Log "目标文件与当前源文件/压制参数不匹配；不会自动覆盖，使用 -Overwrite 重新压制：$dest" "WARN" "file-skip-stale" @{ source=$File.FullName; output=$dest; status=$status; index=$Index; total=$Total } -Key -Tone warn
                }
            }
        } catch {
            $skipReason = "EXISTING_OUTPUT_UNREADABLE_OR_MANIFEST_INVALID: $($_.Exception.Message)"
            $status = "SKIPPED_INVALID_EXISTING"
            Write-Log "目标文件或来源清单无法验证；不会自动覆盖，请检查后使用 -Overwrite：$dest | $($_.Exception.Message)" "ERROR"
        }
    $metrics = @{}
    foreach ($metricName in @("outBytes","outMB","ratio","reduction","largerThanSource","duration","width","height","displayWidth","displayHeight","rotation","outputWidth","outputHeight","resolutionClass","outputResolutionClass","validationLevel","outBitrateMbps","outputPixelFormat","outputProfile","bitDepth","audioCount","subtitleCount","thumbMode","thumbSource","thumbBytes","thumbStatus","thumbWidth","thumbHeight")) {
        $metricValue = Get-Variable -Name $metricName -ValueOnly
        if ($null -ne $metricValue) { $metrics[$metricName] = $metricValue }
    }
    return [pscustomobject]@{ Status = $status; SkipReason = $skipReason; Metrics = $metrics; Cancelled = $false }
}
function Start-VideoVerifyAsync {
    # V3.29.134：编码/校验重叠流水线的异步校验端。在独立 runspace 里执行与同步路径相同的
    # Test-OutputMatchesPlan；同一进程内共享 .NET 对象，日志/事件改写到每任务临时文件，
    # 等主线程 join 时按序回放，避免两个线程同时 Add-Content 同一条日志。
    param([hashtable]$VerifyParams)
    $autoNames = @(
        '?','args','input','MyInvocation','PSBoundParameters','PSCmdlet','PSCommandPath','PSScriptRoot',
        'this','foreach','switch','Matches','Error','ExecutionContext','Host','HOME','PID','PSVersionTable',
        'IsWindows','IsLinux','IsMacOS','IsCoreCLR','LASTEXITCODE','OFS','PWD','ShellId','StackTrace',
        'NestedPromptLevel','ConfirmPreference','WhatIfPreference','VerbosePreference','DebugPreference',
        'ErrorActionPreference','WarningActionPreference','InformationActionPreference','ProgressActionPreference',
        'PSDefaultParameterValues','MaximumHistoryCount','EnabledExperimentalFeatures','Event','EventArgs',
        'EventSubscriber','Sender','Remoting','ConsoleFileName','GitCommitId','PSCulture','PSEdition','PSHOME',
        'PSUICulture','true','false','null','Profile','PSItem','PSStyle','ConsoleHost','PSNativeCommandArgumentPassing','PSNativeCommandUseErrorActionPreference','RepoRoot','ScriptVars','VerifyParams','Shared','TempLog','TempEvents'
    )
    $scriptVars = @{}
    foreach ($v in @(Get-Variable -Scope Script)) {
        if ($autoNames -contains $v.Name) { continue }
        if ($v.Name -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { continue }
        if ([bool]($v.Options -band ([System.Management.Automation.ScopedItemOptions]::ReadOnly -bor [System.Management.Automation.ScopedItemOptions]::Constant -bor [System.Management.Automation.ScopedItemOptions]::AllScope))) { continue }
        $scriptVars[$v.Name] = $v.Value
    }
    # 顶层 -Profile 参数名与自动 $Profile 同名；显式从当前脚本作用域取参数值。
    try { $scriptVars['Profile'] = [string](Get-Variable -Name Profile -Scope Script -ValueOnly -ErrorAction Stop) } catch {}
    $logDir = Split-Path -Parent ([string]$script:LogFile)
    if ([string]::IsNullOrWhiteSpace($logDir)) { $logDir = [IO.Path]::GetTempPath() }
    $tag = [guid]::NewGuid().ToString("N")
    $tempLog = Join-Path $logDir ("verify-async-{0}.log" -f $tag)
    $tempEvents = Join-Path $logDir ("verify-async-{0}.jsonl" -f $tag)
    $shared = [hashtable]::Synchronized(@{
        Done = $false; Ok = $false; Error = ""; Seconds = 0.0
        Verify = $null; DecodeDefect = ""; AudioFallbackUsed = $false
        # V3.29.141：主线程中断收口用的取消标志（Stop-VideoVerifyAsync 置 true，worker 内的
        # Invoke-CapturedNative 轮询会据此杀掉解码子进程树并返回 Cancelled）与当前子进程 PID 兜底。
        CancelRequested = $false; ChildPid = 0
    })
    $repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    $worker = @'
param($RepoRoot, $ScriptVars, $VerifyParams, $Shared, $TempLog, $TempEvents)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
foreach ($kv in @($ScriptVars.GetEnumerator())) {
    try { Set-Variable -Name $kv.Key -Value $kv.Value -Scope Script -ErrorAction Stop } catch { }
}
$script:LogFile = $TempLog
$script:EventsFile = $TempEvents
$script:UseAnsi = $false
$script:SuppressLogConsole = $true
$script:QueueProgressOk = $false
# V3.29.141：把同步取消标志暴露给 Invoke-CapturedNative 的轮询（脚本作用域变量，主进程不会设置它）。
$script:VerifyAbortFlag = $Shared
$sw = [Diagnostics.Stopwatch]::StartNew()
try {
    . (Join-Path $RepoRoot 'lib\Fbe.Common.ps1')
    $videoDir = Join-Path $RepoRoot 'lib\video'
    foreach ($f in @(Get-ChildItem -LiteralPath $videoDir -Filter '*.ps1' -File | Sort-Object Name)) {
        . $f.FullName
    }
    $script:DecodeDefect = ""
    $script:DecodeAudioFallbackUsed = $false
    $verify = Test-OutputMatchesPlan @VerifyParams
    $Shared.Verify = $verify
    $Shared.DecodeDefect = [string]$script:DecodeDefect
    $Shared.AudioFallbackUsed = [bool]$script:DecodeAudioFallbackUsed
    $Shared.Ok = $true
} catch {
    $Shared.Ok = $false
    $Shared.Error = $_.Exception.Message
}
$sw.Stop()
$Shared.Seconds = $sw.Elapsed.TotalSeconds
$Shared.Done = $true
'@
    $runspace = [runspacefactory]::CreateRunspace()
    $runspace.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $runspace
    [void]$ps.AddScript($worker).AddArgument($repoRoot).AddArgument($scriptVars).AddArgument($VerifyParams).AddArgument($shared).AddArgument($tempLog).AddArgument($tempEvents)
    $async = $ps.BeginInvoke()
    return @{ PowerShell = $ps; Runspace = $runspace; AsyncResult = $async; Shared = $shared; TempLog = $tempLog; TempEvents = $tempEvents }
}

function Wait-VideoVerifyAsync {
    # 等待异步校验完成，回收 runspace，并把临时日志/事件按完成顺序追加回主日志；
    # 任何异常都返回 Ok=$false，由调用方按普通校验失败路径记 FAILED 并清理临时产物。
    param([hashtable]$Handle)
    $result = @{ Ok = $false; Error = ""; Seconds = 0.0; Verify = $null; DecodeDefect = ""; AudioFallbackUsed = $false }
    try {
        try { [void]$Handle.PowerShell.EndInvoke($Handle.AsyncResult) } catch { $result.Error = $_.Exception.Message }
        $shared = $Handle.Shared
        if ($shared -and $shared.Ok) {
            $result.Ok = $true
            $result.Seconds = [double]$shared.Seconds
            $result.Verify = $shared.Verify
            $result.DecodeDefect = [string]$shared.DecodeDefect
            $result.AudioFallbackUsed = [bool]$shared.AudioFallbackUsed
        } elseif ([string]::IsNullOrWhiteSpace($result.Error)) {
            $result.Seconds = if ($shared) { [double]$shared.Seconds } else { 0.0 }
            $result.Error = if ($shared -and -not [string]::IsNullOrWhiteSpace([string]$shared.Error)) { [string]$shared.Error } else { "异步校验未返回结果" }
        }
    } finally {
        try { if ($Handle.PowerShell) { $Handle.PowerShell.Dispose() } } catch {}
        try { if ($Handle.Runspace) { $Handle.Runspace.Close(); $Handle.Runspace.Dispose() } } catch {}
        foreach ($pair in @(@($Handle.TempLog, $script:LogFile), @($Handle.TempEvents, $script:EventsFile))) {
            $tmp = [string]$pair[0]; $dst = [string]$pair[1]
            try {
                if ($tmp -and $dst -and [IO.File]::Exists($tmp)) {
                    $bytes = [IO.File]::ReadAllBytes($tmp)
                    if ($bytes.Length -gt 0) {
                        $dstDir = Split-Path -Parent $dst
                        if ($dstDir -and -not [IO.Directory]::Exists($dstDir)) { [void][IO.Directory]::CreateDirectory($dstDir) }
                        $fs = [IO.File]::Open($dst, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
                        try { $fs.Write($bytes, 0, $bytes.Length) } finally { $fs.Dispose() }
                    }
                }
            } catch {} finally {
                try { if ($tmp -and [IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } } catch {}
            }
        }
    }
    return $result
}

function Stop-VideoVerifyAsync {
    # V3.29.141：中断收口（Ctrl+C / 终止错误）时停掉后台校验。不能只 PowerShell.Stop()：
    # Invoke-CapturedNative 只在轮询看到取消标志时才杀解码子进程树，Stop() 只会让它的 finally
    # 释放 Process 对象，ffmpeg 会变孤儿继续跑。所以先置共享取消标志并等待 worker 自行收口，
    # 超时再停止管线、按 Shared.ChildPid 兜底杀进程树，最后仍走 Wait-VideoVerifyAsync 回收
    # runspace 并把 verify-async 临时日志合并/清理。
    param([hashtable]$Handle, [int]$WaitMilliseconds = 15000)
    if ($null -eq $Handle) { return @{ Stopped = $false; FinishedInTime = $false; Joined = $null } }
    try { if ($Handle.Shared) { $Handle.Shared['CancelRequested'] = $true } } catch { }
    $finished = $false
    try {
        if ($Handle.AsyncResult -and $Handle.AsyncResult.AsyncWaitHandle) {
            $finished = $Handle.AsyncResult.AsyncWaitHandle.WaitOne([Math]::Max(0, $WaitMilliseconds))
        }
    } catch { $finished = $false }
    if (-not $finished) {
        try { if ($Handle.PowerShell) { $Handle.PowerShell.Stop() } } catch { }
        $childPid = 0
        try { if ($Handle.Shared -and $Handle.Shared['ChildPid']) { $childPid = [int]$Handle.Shared['ChildPid'] } } catch { }
        if ($childPid -gt 0) {
            try { $child = [Diagnostics.Process]::GetProcessById($childPid); try { $child.Kill($true) } catch { try { $child.Kill() } catch { } } } catch { }
        }
        try { if ($Handle.AsyncResult -and $Handle.AsyncResult.AsyncWaitHandle) { [void]$Handle.AsyncResult.AsyncWaitHandle.WaitOne(5000) } } catch { }
    }
    $joined = $null
    try { $joined = Wait-VideoVerifyAsync -Handle $Handle } catch { }
    return @{ Stopped = $true; FinishedInTime = $finished; Joined = $joined }
}
