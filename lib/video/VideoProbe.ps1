#Requires -Version 7.0
# 视频引擎内部模块：VideoProbe.ps1（V3.29.124 Phase 1，自 Compress-Video.ps1 按职责拆出）。
# 由 Compress-Video.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Get-InterlaceVerdict {
    # Pure decision over idet's four counters. Thresholds are deliberately blunt: idet counts frames,
    # and a file that is 4% "interlaced" is progressive footage with moving titles, not interlaced
    # video. 20% of frames showing combing, with at least 20 frames of evidence, is the bar for
    # spending bwdif (which costs sharpness on genuinely progressive motion).
    [CmdletBinding()]
    param([int]$Tff = 0, [int]$Bff = 0, [int]$Progressive = 0, [int]$Undetermined = 0)
    $total = $Tff + $Bff + $Progressive + $Undetermined
    if ($total -lt 20) {
        return [pscustomobject]@{ Verdict = "insufficient"; Interlaced = $false; FieldOrder = ""; Ratio = 0.0; Total = $total }
    }
    $interlacedFrames = $Tff + $Bff
    $ratio = [math]::Round($interlacedFrames / [double]$total, 4)
    if ($ratio -lt 0.2) {
        return [pscustomobject]@{ Verdict = "progressive"; Interlaced = $false; FieldOrder = ""; Ratio = $ratio; Total = $total }
    }
    # Mixed telecine and bad captures land here; bwdif with parity=auto copes with both, so the field
    # order is informational for the log rather than an input to the filter.
    $fieldOrder = if ($Tff -gt ($Bff * 2)) { "tt" } elseif ($Bff -gt ($Tff * 2)) { "bb" } else { "tb" }
    return [pscustomobject]@{ Verdict = "interlaced"; Interlaced = $true; FieldOrder = $fieldOrder; Ratio = $ratio; Total = $total }
}

function Get-InterlaceProbeOffsets {
    # Pure helper: same 10%/50%/90% spread as the size probe, but the window is short (2 s) and the
    # last window is pulled back so it never runs past the end of the file.
    [CmdletBinding()]
    param([double]$DurationSeconds, [double]$WindowSeconds)
    if ($DurationSeconds -le 0 -or $WindowSeconds -le 0) { return @() }
    $window = [math]::Min($WindowSeconds, $DurationSeconds)
    $offsets = New-Object System.Collections.Generic.List[double]
    foreach ($percent in @(0.1, 0.5, 0.9)) {
        $center = $DurationSeconds * $percent
        $offset = [math]::Max(0.0, [math]::Min($center - ($window / 2.0), $DurationSeconds - $window))
        $offsets.Add([math]::Round($offset, 3))
    }
    return @($offsets.ToArray())
}

function Get-InterlaceReading {
    # IO half of the probe: run idet over one window and read its summary counters. Errors return
    # $null and the caller falls back to "assume progressive", which is the historical behaviour —
    # a failed probe must never fail the file.
    [CmdletBinding()]
    param([string]$Path, [double]$OffsetSeconds, [double]$WindowSeconds, [string]$LogPath)
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $probeArgs = @(
        "-hide_banner","-nostdin","-y",
        "-ss", $OffsetSeconds.ToString("0.###", $culture),
        "-t", $WindowSeconds.ToString("0.###", $culture),
        "-i", $Path,
        "-an","-sn","-dn",
        "-vf","idet",
        "-f","null","-"
    )
    try {
        $result = Invoke-LoggedNative -FilePath $script:FFmpeg -Arguments $probeArgs -LogPath $LogPath -TimeoutSeconds $ProbeTimeoutSeconds
    } catch {
        Write-SwallowedException "interlace-probe" $_.Exception.Message
        return $null
    }
    if ($result.ExitCode -ne 0) { return $null }
    # Parse this run's stderr rather than the shared log file: the log is appended to per window, and
    # a regex over the whole file would happily return the first window's counters three times.
    $text = [string]$result.Error
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    # ffmpeg can print the summary more than once (an input seek re-initialises the filtergraph, so the
    # first instance reports zeros and the last one carries the real counters), so take the match with
    # the largest frame total instead of the first hit.
    $summaryMatches = [regex]::Matches($text, 'Multi frame detection:\s*TFF:\s*(\d+)\s*BFF:\s*(\d+)\s*Progressive:\s*(\d+)\s*Undetermined:\s*(\d+)')
    if ($summaryMatches.Count -eq 0) { return $null }
    $best = $null
    $bestTotal = -1
    foreach ($candidate in $summaryMatches) {
        $total = [int]$candidate.Groups[1].Value + [int]$candidate.Groups[2].Value + [int]$candidate.Groups[3].Value + [int]$candidate.Groups[4].Value
        if ($total -gt $bestTotal) { $best = $candidate; $bestTotal = $total }
    }
    return [pscustomobject]@{
        Tff = [int]$best.Groups[1].Value
        Bff = [int]$best.Groups[2].Value
        Progressive = [int]$best.Groups[3].Value
        Undetermined = [int]$best.Groups[4].Value
    }
}

function Invoke-LoggedNative([string]$FilePath, [string[]]$Arguments, [string]$LogPath, [int]$TimeoutSeconds = 0, [switch]$PollCancel) {
    # V3.29.131（复审 P1-1）：-PollCancel 把队列取消检查透传给 Invoke-CapturedNative，让完整解码
    # 校验/严格解码这类长命令在取消后 0.25 秒内终止，而不是等验证超时或队列 30 秒宽限强杀进程树。
    # PowerShell's native stderr redirection (2>>) resolves the target as a wildcard path,
    # so an output directory containing "[" or "]" fails with "wildcard path ... did not
    # resolve to a file". Capture both streams through ProcessStartInfo instead and append
    # stderr with Add-Content -LiteralPath, which treats the path literally.
    #
    # V3.29.8: the capture itself lives in lib\Fbe.Common.ps1 (Invoke-CapturedNative).
    # stderr is streamed to a temp file while the process runs instead of being buffered by
    # ReadToEndAsync until exit - a killed ffmpeg still leaves its warnings on disk, and a
    # grandchild holding the inherited pipe can no longer block the drain forever.
    # TimeoutSeconds > 0 bounds the wait: the process tree is killed and TimedOut is set so the
    # caller can tell "ran too long" apart from "failed". 0 keeps the historical wait-forever.
    $captureArgs = @{
        FilePath = $FilePath; Arguments = $Arguments; TimeoutSeconds = $TimeoutSeconds
        Stage = 'native'; BelowNormal = $true; DrainMilliseconds = 5000
    }
    if ($PollCancel) { $captureArgs['PollCancel'] = $true }
    $captured = Invoke-CapturedNative @captureArgs
    if ($captured.Killed) {
        $killContext = if ($captured.KillReason -eq 'cancel') { 'native-cancel-kill' } else { 'native-timeout-kill' }
        $killEvent = @{ file = $FilePath; timeoutSeconds = $TimeoutSeconds; waitedMilliseconds = $captured.WaitedMilliseconds; settled = $captured.KilledSettled }
        Write-Log ("进程 {0} 毫秒内未退出，强制终止（{1}）" -f $captured.WaitedMilliseconds, $killContext) "WARN" "process-kill-timeout" $killEvent
        if (-not $captured.KilledSettled) {
            Write-Log ("强制终止后 10 秒仍未退出（{0}），放弃等待并交回调用方" -f $killContext) "ERROR" "process-kill-unreaped" $killEvent
        }
    }
    if (-not $captured.OutputComplete) {
        # 排空有上限：stdout 没取全时 Output 可能只是前半段，ffprobe JSON / framemd5 都解析不出完整结论。
        Write-Log ("stdout 未在排空上限内取全，解析结果不可信（{0}）" -f $FilePath) "WARN" "native-stdout-truncated" @{ file = $FilePath; exitCode = $captured.ExitCode }
    }
    if (-not [string]::IsNullOrEmpty($captured.Error) -and -not [string]::IsNullOrWhiteSpace($LogPath)) {
        Add-Content -LiteralPath $LogPath -Value $captured.Error -Encoding UTF8
    }
    return [pscustomobject]@{
        ExitCode = $captured.ExitCode
        Output = $captured.Output
        Error = $captured.Error
        TimedOut = $captured.TimedOut
        Cancelled = [bool]($captured.PSObject.Properties['Cancelled'] -and $captured.Cancelled)
    }
}

function Get-DecodeVerifyThreadArgs {
    # V3.29.130：完整解码验证 / 单流严格解码的线程上限参数，插在 -i 之前（与编码侧 -threads 同一写法，
    # 只约束解码器，不改像素）。验证在编码进程退出之后才跑，上限单独推导，不和编码期预算相加。
    # -Threads 显式给出时用给定值；不给时读入口脚本归一化后的 $script:VerifyThreads。
    # ≤0 返回空数组 = 交给 FFmpeg 默认（全部逻辑核），保持旧命令行的逃生口。
    # 单元测试只 dot-source 单个模块、不执行脚本头部，所以读脚本作用域必须带回退（同 Test-ThumbnailImage 的写法）。
    [CmdletBinding()]
    param([int]$Threads = -1)
    $effective = $Threads
    if (-not $PSBoundParameters.ContainsKey('Threads')) {
        $verifyVar = Get-Variable -Name VerifyThreads -Scope Script -ErrorAction SilentlyContinue
        $effective = if ($null -ne $verifyVar) { [int]$verifyVar.Value } else { 0 }
    }
    if ($effective -gt 0) { return @("-threads", [string]$effective) }
    return @()
}

function Test-StrictDecode([string]$Path, [string]$StreamSelector, [int]$TimeoutSeconds = 0) {
    # 单条流的严格解码（P-001）。三条约束：
    # - -xerror：第一个解码错误就结束，不必等整片解完；
    # - -progress pipe:1：拿到"错到哪儿了"的时间点（ffmpeg 的 error 行里没有时间，只有进度行有）；
    # - 只解指定的流：音频坏了不该让视频那一遍白跑，反之亦然。
    # V3.29.130：-threads 放在 -i 之前限制解码线程（同 Get-DecodeVerifyThreadArgs）。
    $arguments = @("-nostdin","-v","error","-xerror") + @(Get-DecodeVerifyThreadArgs) + @(
        "-i",$Path,
        "-map",$StreamSelector,"-f","null","NUL",
        "-nostats","-progress","pipe:1"
    )
    $result = Invoke-LoggedNative $script:FFmpeg $arguments $script:LogFile -TimeoutSeconds $TimeoutSeconds -PollCancel
    $seconds = $null
    foreach ($line in ([string]$result.Output -split "`n")) {
        if ($line -match '^out_time_us=(\d+)\s*$') { $seconds = [double]$matches[1] / 1000000.0 }
    }
    $errors = @(([string]$result.Error -split "`n") | Where-Object { $_.Trim() -and $_ -notmatch '^Last message repeated' })
    # hashtable 字面量里不能放 if 语句：先算好再塞进去（这个坑第一次就是在这里踩的）。
    $firstError = if ($errors.Count -gt 0) { ([string]$errors[0]).Trim() } else { "" }
    return [pscustomobject]@{
        Ok = ($result.ExitCode -eq 0 -and -not $result.TimedOut -and -not $result.Cancelled)
        TimedOut = [bool]$result.TimedOut
        Cancelled = [bool]$result.Cancelled
        ExitCode = [int]$result.ExitCode
        Seconds = $seconds
        FirstError = $firstError
        ErrorLines = $errors.Count
    }
}

function Format-ApproxTimestamp([double]$Seconds) {
    # "约 15:22" —— 审计要的是"错在哪儿"，秒级精度足够，不假装精确到帧。
    $span = [TimeSpan]::FromSeconds([math]::Max(0, $Seconds))
    # 注意：`return if (...)` 不是表达式，PS 会把 if 当命令名找（P-001 调试时踩过），必须拆开写。
    if ($span.TotalHours -ge 1) { return $span.ToString('h\:mm\:ss') }
    return $span.ToString('mm\:ss')
}

function Resolve-DecodeDefect([string]$OutputPath, [string]$SourcePath, [int]$TimeoutSeconds) {
    # 全解码失败时的归因（P-001 第 1、3 条）。判定顺序刻意先分"哪条流"，再分"源还是产物"：
    # 1) 产物视频流单独严格解码 → 失败就是 video；再用源的视频流确认是源还是产物
    #    （视频虽经重编码，源本身解不开时坏帧仍会被带进来；音频分支一直这么判，视频以前一律算产物的问题）；
    # 2) 产物音频流单独严格解码 → 通过说明不是音频（unknown）；
    # 3) 源音频同样严格解码 → 失败记 source（源里的坏包被 copy 搬进来了），否则记 output。
    $video = Test-StrictDecode -Path $OutputPath -StreamSelector "0:v:0" -TimeoutSeconds $TimeoutSeconds
    if ($video.Cancelled) {
        return [pscustomobject]@{ Kind = "video"; Defect = "cancelled"; Detail = $video; Source = $null }
    }
    if (-not $video.Ok) {
        $sourceVideo = Test-StrictDecode -Path $SourcePath -StreamSelector "0:v:0" -TimeoutSeconds $TimeoutSeconds
        if ($sourceVideo.Cancelled) {
            return [pscustomobject]@{ Kind = "video"; Defect = "cancelled"; Detail = $video; Source = $sourceVideo }
        }
        $defect = if (-not $sourceVideo.Ok) { "source" } else { "output" }
        return [pscustomobject]@{ Kind = "video"; Defect = $defect; Detail = $video; Source = $sourceVideo }
    }
    $audio = Test-StrictDecode -Path $OutputPath -StreamSelector "0:a?" -TimeoutSeconds $TimeoutSeconds
    if ($audio.Cancelled) {
        return [pscustomobject]@{ Kind = "audio"; Defect = "cancelled"; Detail = $audio; Source = $null }
    }
    if ($audio.Ok) {
        return [pscustomobject]@{ Kind = "unknown"; Defect = "unknown"; Detail = $audio; Source = $null }
    }
    $sourceAudio = Test-StrictDecode -Path $SourcePath -StreamSelector "0:a?" -TimeoutSeconds $TimeoutSeconds
    if ($sourceAudio.Cancelled) {
        return [pscustomobject]@{ Kind = "audio"; Defect = "cancelled"; Detail = $audio; Source = $sourceAudio }
    }
    $defect = if (-not $sourceAudio.Ok) { "source" } else { "output" }
    return [pscustomobject]@{ Kind = "audio"; Defect = $defect; Detail = $audio; Source = $sourceAudio }
}

function Get-Probe([string]$Path) {
    # The timeout is what keeps a stuck source (bad disk, sleeping USB drive, dropped network
    # share) from hanging the whole batch during the very first step of the pipeline. On timeout
    # the process tree is killed and this becomes a per-file failure, so the batch moves on.
    $result = Invoke-LoggedNative $script:FFprobe @("-v","error","-show_streams","-show_format","-of","json",$Path) $script:LogFile -TimeoutSeconds $script:ProbeTimeoutSeconds
    if ($result.TimedOut) {
        Write-Log "ffprobe 探测超时（$($script:ProbeTimeoutSeconds) 秒），已终止进程：$Path" "ERROR" "probe-timeout" @{ path=$Path; probeTimeoutSeconds=$script:ProbeTimeoutSeconds }
        throw "ffprobe 探测超时（$($script:ProbeTimeoutSeconds) 秒）：源文件或所在磁盘/网络共享无响应，本文件未处理；可用 -ProbeTimeoutSeconds 调整阈值（0=关闭）"
    }
    if ($result.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($result.Output)) {
        # A .ts/.mpe that turned out to be source code or a truncated download is "not media",
        # not "the encoder failed". Keeping the two apart stops -Recursive scans of a code tree
        # from flooding the report with FAILED rows and flipping the batch exit code.
        if ([string]$result.Error -match 'Invalid data found when processing input|moov atom not found|Unknown input format|does not contain any stream') {
            throw "ffprobe 不是媒体文件：$Path"
        }
        throw "ffprobe 无法读取文件：$Path"
    }
    return ($result.Output | ConvertFrom-Json)
}

function ConvertTo-X265DisplayCoordinate([string]$Value, [int]$Scale = 10000) {
    # ffprobe reports mastering-display geometry as "num/den" rationals (0..1 chromaticity, cd/m2
    # luminance); x265's -x265-params master-display wants plain integers in 1/10000 units.
    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    $parts = $Value.Split('/')
    try {
        $number = [double]::Parse($parts[0].Trim(), [Globalization.CultureInfo]::InvariantCulture)
        if ($parts.Count -gt 1) {
            $denominator = [double]::Parse($parts[1].Trim(), [Globalization.CultureInfo]::InvariantCulture)
            if ($denominator -eq 0) { return $null }
            $number = $number / $denominator
        }
    } catch {
        return $null
    }
    return [int][math]::Round($number * $Scale)
}

function Get-HdrSideDataSummary($SideDataList) {
    # Pure formatter: turns ffprobe frame side_data entries into the two strings x265 needs.
    # Kept separate from the ffprobe call so the string arithmetic can be tested without media.
    $summary = [pscustomobject]@{ HasMastering = $false; HasContentLight = $false; HasDolbyVision = $false; MasterDisplay = ""; MaxCll = "" }
    foreach ($entry in @($SideDataList)) {
        $type = [string](Get-ObjectField $entry "side_data_type" "")
        if ($type -match "(?i)^Mastering display metadata") {
            $greenX = ConvertTo-X265DisplayCoordinate ([string](Get-ObjectField $entry "green_x" "")) 50000
            $greenY = ConvertTo-X265DisplayCoordinate ([string](Get-ObjectField $entry "green_y" "")) 50000
            $blueX = ConvertTo-X265DisplayCoordinate ([string](Get-ObjectField $entry "blue_x" "")) 50000
            $blueY = ConvertTo-X265DisplayCoordinate ([string](Get-ObjectField $entry "blue_y" "")) 50000
            $redX = ConvertTo-X265DisplayCoordinate ([string](Get-ObjectField $entry "red_x" "")) 50000
            $redY = ConvertTo-X265DisplayCoordinate ([string](Get-ObjectField $entry "red_y" "")) 50000
            $whiteX = ConvertTo-X265DisplayCoordinate ([string](Get-ObjectField $entry "white_point_x" "")) 50000
            $whiteY = ConvertTo-X265DisplayCoordinate ([string](Get-ObjectField $entry "white_point_y" "")) 50000
            $maxLum = ConvertTo-X265DisplayCoordinate ([string](Get-ObjectField $entry "max_luminance" "")) 10000
            $minLum = ConvertTo-X265DisplayCoordinate ([string](Get-ObjectField $entry "min_luminance" "")) 10000
            if (@($greenX,$greenY,$blueX,$blueY,$redX,$redY,$whiteX,$whiteY,$maxLum,$minLum) -notcontains $null) {
                $summary.HasMastering = $true
                $summary.MasterDisplay = "G($greenX,$greenY)B($blueX,$blueY)R($redX,$redY)WP($whiteX,$whiteY)L($maxLum,$minLum)"
            }
        } elseif ($type -match "(?i)^Content light level metadata") {
            $maxContent = Get-ObjectField $entry "max_content"
            $maxAverage = Get-ObjectField $entry "max_average"
            if ($null -ne $maxContent -and $null -ne $maxAverage) {
                $summary.HasContentLight = $true
                $summary.MaxCll = "$([int]$maxContent),$([int]$maxAverage)"
            }
        } elseif ($type -match "(?i)DOVI|Dolby Vision") {
            $summary.HasDolbyVision = $true
        }
    }
    return $summary
}

function Get-HdrSideData([string]$Path) {
    # HDR10 mastering/CLL live in the HEVC SEI, and ffprobe only surfaces them on *frames*
    # (stream-level side_data_list is empty for HEVC-in-MP4), so one frame has to be decoded.
    # Only called for files already classified as HDR10 candidates; failure returns $null and the
    # caller keeps the tags but skips master-display/max-cll instead of failing the file.
    $probeArgs = @("-v","error","-select_streams","v:0","-show_frames","-read_intervals","%+#1","-show_entries","frame=side_data_list","-of","json",$Path)
    try {
        $result = Invoke-LoggedNative $script:FFprobe $probeArgs $script:LogFile -TimeoutSeconds $script:ProbeTimeoutSeconds
    } catch {
        Write-SwallowedException "hdr-side-data" $_.Exception.Message
        return $null
    }
    if ($result.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($result.Output)) { return $null }
    try {
        $parsed = $result.Output | ConvertFrom-Json
    } catch {
        return $null
    }
    $frames = @(Get-ObjectField $parsed "frames" @())
    if ($frames.Count -eq 0) { return $null }
    return Get-HdrSideDataSummary (Get-ObjectField $frames[0] "side_data_list" @())
}

