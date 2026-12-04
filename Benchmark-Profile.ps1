#Requires -Version 7.0

[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$InputFile,
    [ValidateSet("live","movie","mmd","all")][string]$Profile = "all",
    [ValidateSet("x265","amf-hevc")][string]$Encoder = "x265",
    [ValidateSet("ultrafast","superfast","veryfast","faster","fast","medium","slow","slower","veryslow")][string]$Preset = "slow",
    [ValidateRange(1,86400)][int]$SampleSeconds = 180,
    [string]$Start = "00:05:00",
    [string]$OutputDirectory = ".\benchmark-results",
    [ValidateSet(0,720,1080,1440,2160)][int]$MaxHeight = 0,
    [ValidateRange(1,32)][int]$X265Pools = 8,
    [ValidateRange(1,16)][int]$X265FrameThreads = 2,
    # Mirrors Compress-Video so a benchmark row can be reproduced as a real batch command. Without
    # these, "AMF qvbr+vbaq vs x265" cannot be measured at all — which is exactly the comparison the
    # 2026-12 review asked for.
    [ValidateRange(0,64)][int]$DecoderThreads = 0,
    [ValidateRange(0,64)][int]$FilterThreads = 0,
    [ValidateSet("cqp","qvbr")][string]$AmfRateControl = "cqp",
    [switch]$AmfVbaq,
    [switch]$AmfPreAnalysis,
    [switch]$KeepSamples,
    [switch]$NoProgress,
    [ValidateRange(1,60)][int]$ProgressRefreshSeconds = 1,
    [ValidateRange(0,86400)][int]$StallTimeoutSeconds = 600,
    [ValidateRange(0,86400)][int]$ProbeTimeoutSeconds = 120
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
try { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) } catch {}
# The benchmark drives FFmpeg through the same progress pipe as the main script, so it needs the
# same watchdog: without it a hung encoder blocks ReadLine() and the finally cleanup never runs.
if ($StallTimeoutSeconds -gt 0 -and $StallTimeoutSeconds -lt ($ProgressRefreshSeconds * 3)) {
    throw "StallTimeoutSeconds（$StallTimeoutSeconds）必须至少为 ProgressRefreshSeconds（$ProgressRefreshSeconds）的 3 倍，否则正常进度刷新间隔会被误判为挂起；设为 0 可关闭看门狗。"
}
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$ffprobe = (Get-Command ffprobe -ErrorAction Stop).Source
if (-not (Test-Path -LiteralPath $InputFile -PathType Leaf)) { throw "样片不存在：$InputFile" }
[void][IO.Directory]::CreateDirectory($OutputDirectory)
$OutputDirectory = (Resolve-Path -LiteralPath $OutputDirectory).Path
$InputFile = (Resolve-Path -LiteralPath $InputFile).Path
$runId = (Get-Date -Format "yyyyMMdd-HHmmss-fff") + "-" + [guid]::NewGuid().ToString("N").Substring(0,8)
$logFile = Join-Path $OutputDirectory "benchmark-$runId.log"
$eventsFile = Join-Path $OutputDirectory "benchmark-events-$runId.jsonl"
$csvFile = Join-Path $OutputDirectory "benchmark-report-$runId.csv"
$rows = New-Object System.Collections.Generic.List[object]
$savedRows = 0

function Write-BenchLog([string]$Message, [string]$Level = "INFO", [string]$Event = "log", [hashtable]$Data = $null) {
    $now = Get-Date
    $line = "{0} [{1}] {2}" -f $now.ToString("yyyy-MM-dd HH:mm:ss.fff"),$Level,$Message
    Write-Host $line
    Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8
    $record = [ordered]@{ timestamp=$now.ToString("o"); runId=$runId; level=$Level; event=$Event; message=$Message; input=$InputFile; encoder=$Encoder }
    if ($Data) { foreach ($key in $Data.Keys) { $record[$key] = $Data[$key] } }
    Add-Content -LiteralPath $eventsFile -Value ($record | ConvertTo-Json -Compress -Depth 8) -Encoding UTF8
}

function Get-Field($Object, [string]$Name, $Default = $null) {
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $Default
}

function Convert-ToInvariantDouble($Value, [double]$Default = 0.0) {
    if ($null -eq $Value) { return $Default }
    $parsed = 0.0
    [void][double]::TryParse([string]$Value,[Globalization.NumberStyles]::Any,[Globalization.CultureInfo]::InvariantCulture,[ref]$parsed)
    return $parsed
}

function Invoke-BenchCaptured([string]$FilePath, [string[]]$Arguments, [string]$LogPath, [int]$TimeoutSeconds = 0) {
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $FilePath
    foreach ($argument in $Arguments) { [void]$psi.ArgumentList.Add([string]$argument) }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    try { $psi.StandardOutputEncoding = [Text.Encoding]::UTF8 } catch {}
    try { $psi.StandardErrorEncoding = [Text.Encoding]::UTF8 } catch {}
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $psi
    try {
        if (-not $process.Start()) { throw "无法启动进程：$FilePath" }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        # Wait before draining: ReadToEndAsync only completes at EOF, so a hung ffprobe would block
        # the read forever and never reach the timeout branch.
        if ($TimeoutSeconds -gt 0 -and -not $process.WaitForExit([int]($TimeoutSeconds * 1000))) {
            try { $process.Kill($true) } catch { try { $process.Kill() } catch {} }
            [void]$process.WaitForExit(10000)
            throw "ffprobe/ffmpeg 探测超过 $TimeoutSeconds 秒无响应，已终止进程：$FilePath"
        }
        if (-not $process.HasExited) { $process.WaitForExit() }
        $stdout = $stdoutTask.GetAwaiter().GetResult()
        $stderr = $stderrTask.GetAwaiter().GetResult()
        if (-not [string]::IsNullOrEmpty($stderr) -and -not [string]::IsNullOrWhiteSpace($LogPath)) {
            Add-Content -LiteralPath $LogPath -Value $stderr -Encoding UTF8
        }
        return [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $stdout; Error = $stderr }
    } finally {
        $process.Dispose()
    }
}

function Save-BenchmarkReport {
    if ($rows.Count -gt $savedRows) {
        $pending = New-Object System.Collections.Generic.List[object]
        for ($j=$savedRows; $j -lt $rows.Count; $j++) { $pending.Add($rows[$j]) }
        if (Test-Path -LiteralPath $csvFile) {
            $pending | Export-Csv -LiteralPath $csvFile -NoTypeInformation -Encoding utf8BOM -Append
        } else {
            $pending | Export-Csv -LiteralPath $csvFile -NoTypeInformation -Encoding utf8BOM
        }
        $script:savedRows = $rows.Count
    }
}

function Convert-Fraction([string]$Value) {
    if ([string]::IsNullOrWhiteSpace($Value) -or $Value -eq "0/0") { return 0.0 }
    if ($Value -match '^([0-9.]+)/([0-9.]+)$') {
        $n = [double]::Parse($Matches[1],[Globalization.CultureInfo]::InvariantCulture)
        $d = [double]::Parse($Matches[2],[Globalization.CultureInfo]::InvariantCulture)
        if ($d -gt 0) { return $n/$d }
    }
    return 0.0
}

function Format-Clock([double]$Seconds) {
    if ($Seconds -lt 0 -or [double]::IsNaN($Seconds) -or [double]::IsInfinity($Seconds)) { return "--:--:--" }
    $ts = [TimeSpan]::FromSeconds($Seconds)
    return ("{0:D2}:{1:D2}:{2:D2}" -f [int][math]::Floor($ts.TotalHours),$ts.Minutes,$ts.Seconds)
}

Write-BenchLog "基准测试开始 | $InputFile | Profile=$Profile | Encoder=$Encoder | Preset=$Preset | x265 pools=$X265Pools frameThreads=$X265FrameThreads | Sample=$SampleSeconds sec | Start=$Start | 挂起看门狗=$(if ($StallTimeoutSeconds -gt 0) { "$StallTimeoutSeconds 秒" } else { "关闭" }) | 探测超时=$(if ($ProbeTimeoutSeconds -gt 0) { "$ProbeTimeoutSeconds 秒" } else { "关闭" })" "INFO" "benchmark-start" @{ outputDirectory=$OutputDirectory; ffmpeg=$ffmpeg; ffprobe=$ffprobe; progressEnabled=(-not $NoProgress); progressRefreshSeconds=$ProgressRefreshSeconds; stallTimeoutSeconds=$StallTimeoutSeconds; probeTimeoutSeconds=$ProbeTimeoutSeconds }
$probeResult = Invoke-BenchCaptured $ffprobe @("-v","error","-show_streams","-show_format","-of","json",$InputFile) $logFile -TimeoutSeconds $ProbeTimeoutSeconds
$raw = if ($probeResult.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($probeResult.Output)) { $probeResult.Output | ConvertFrom-Json } else { $null }
if ($probeResult.ExitCode -ne 0 -or -not $raw) { throw "FFprobe 无法读取输入样片。详见 $logFile" }
$v = @((Get-Field $raw "streams" @()) | Where-Object { [string](Get-Field $_ "codec_type" "") -eq "video" -and [int](Get-Field (Get-Field $_ "disposition") "attached_pic" 0) -ne 1 } | Select-Object -First 1)
if ($v.Count -eq 0) { throw "样片没有可用的视频流" }
$pix = [string](Get-Field $v[0] "pix_fmt" "")
$transfer = [string](Get-Field $v[0] "color_transfer" "")
$primaries = [string](Get-Field $v[0] "color_primaries" "")
$sourceBitrateMbps = 0.0
$sourceBitrateBasis = "unavailable"
$videoBitrateText = [string](Get-Field $v[0] "bit_rate" "")
if (-not [string]::IsNullOrWhiteSpace($videoBitrateText)) {
    $sourceBitrateMbps = [math]::Round(([double]$videoBitrateText/1000000),3)
    $sourceBitrateBasis = "video_stream"
} elseif (-not [string]::IsNullOrWhiteSpace([string](Get-Field (Get-Field $raw "format") "bit_rate" ""))) {
    $sourceBitrateMbps = [math]::Round(([double](Get-Field (Get-Field $raw "format") "bit_rate")/1000000),3)
    $sourceBitrateBasis = "container_total_fallback"
}
$sourceColorSpace = [string](Get-Field $v[0] "color_space" "")
$sourceColorRange = [string](Get-Field $v[0] "color_range" "")
$codecTag = [string](Get-Field $v[0] "codec_tag_string" "")
$sourceProfile = [string](Get-Field $v[0] "profile" "")
$sideData = Get-Field $v[0] "side_data_list" @()
$sideDataText = if ($sideData) { $sideData | ConvertTo-Json -Compress -Depth 5 } else { "" }
$isDolbyVision = ($codecTag -in @("dvhe","dvh1")) -or ($sourceProfile -match "(?i)dolby vision|dovi") -or ($sideDataText -match "(?i)DOVI|Dolby Vision|dovi configuration")
$hasHdrSideData = $sideDataText -match "(?i)mastering display metadata|content light level metadata"
$knownSdrTransfers = @("bt709","bt470m","bt470bg","smpte170m","smpte240m","gamma22","gamma28","linear","iec61966-2-1","iec61966-2-4","bt1361e","bt2020-10","bt2020-12")
if ($pix -notin @("yuv420p","yuvj420p","nv12")) {
    throw "Benchmark 只接受 SDR 8-bit 4:2:0（yuv420p/yuvj420p/nv12）；当前 pix_fmt=$pix。"
}
if (($transfer -in @("smpte2084","arib-std-b67")) -or $hasHdrSideData -or $isDolbyVision) {
    throw "样片疑似 HDR/Dolby Vision；该基准脚本不做 HDR 测试，请换 SDR 8-bit 4:2:0 样片。"
}
if ($primaries -eq "bt2020" -and $transfer -notin $knownSdrTransfers) {
    throw "BT.2020 primaries 缺少可确认的 SDR transfer（当前 transfer=$transfer）；为避免把 HDR/未知色彩误作 SDR，拒绝测速。"
}
# Mirror Compress-Video: an unrepresentable transfer is dropped in the x265 params AND must not be
# handed over through -color_trc either, otherwise the tag comes back in through AVCodecContext.
$unrepresentableTransfers = @("gamma22","gamma28")
$transferTagDropped = $transfer -in $unrepresentableTransfers
if ($transferTagDropped) {
    Write-BenchLog "源色 transfer=$transfer 无法写入 HEVC VUI，基准输出将不带 transfer 标签：$InputFile" "WARN" "color-transfer-not-representable" @{ transfer=$transfer; encoder=$Encoder }
}

$duration = [double](Convert-ToInvariantDouble (Get-Field (Get-Field $raw "format") "duration" ""))
$startExplicit = $PSBoundParameters.ContainsKey("Start")
$startSeconds = 0.0
try { $startSeconds = [TimeSpan]::Parse($Start,[Globalization.CultureInfo]::InvariantCulture).TotalSeconds } catch { throw "Start 时间格式无效：$Start（应类似 00:05:00）" }
if ($startSeconds -lt 0) { throw "Start 不允许为负数：$Start" }
if ($duration -gt 0) {
    if (-not $startExplicit -and ($startSeconds -ge $duration -or ($startSeconds + $SampleSeconds) -gt $duration)) {
        # Default 00:05:00 would produce an empty/short sample for short clips; fall back to the start.
        $Start = "00:00:00"; $startSeconds = 0.0
        Write-BenchLog "样片时长不足，自动把 -Start 改为 00:00:00（默认起点无法提供完整样片）" "INFO" "benchmark-start-adjusted" @{ durationSeconds=$duration; sampleSeconds=$SampleSeconds }
    } elseif ($startExplicit -and $startSeconds -ge $duration) {
        throw "Start=$Start 超出样片时长（$([math]::Round($duration,1)) 秒）；请改用 00:00:00 或更小的起点。"
    }
}
$effectiveSampleSeconds = if ($duration -gt 0) { [math]::Min([double]$SampleSeconds, [math]::Max(0.0, $duration - $startSeconds)) } else { [double]$SampleSeconds }
if ($effectiveSampleSeconds -le 0) { throw "无法从 Start=$Start 截取有效样片；输入时长=$duration 秒。" }
$sampleDurationArg = $effectiveSampleSeconds.ToString("0.###",[Globalization.CultureInfo]::InvariantCulture)

# Match Compress-Video's display-geometry logic (SAR + MaxHeight cap), so benchmark timing
# reflects the same scaled frame size as the night batch.
$srcWidth = [int](Convert-ToInvariantDouble (Get-Field $v[0] "width" 0))
$srcHeight = [int](Convert-ToInvariantDouble (Get-Field $v[0] "height" 0))
if ($srcWidth -le 0 -or $srcHeight -le 0) { throw "FFprobe 返回的源分辨率无效：${srcWidth}x${srcHeight}" }
$sar = 1.0
$sampleAspectRatio = [string](Get-Field $v[0] "sample_aspect_ratio" "1:1")
if ($sampleAspectRatio -match '^(\d+):(\d+)$' -and [double]$Matches[2] -gt 0) { $sar = [double]$Matches[1] / [double]$Matches[2] }
# Keep geometry in lockstep with Compress-Video: FFmpeg autorotates 90/270-degree sources,
# so swap coded axes and invert SAR before calculating display aspect and scale dimensions.
$rotation = 0.0
foreach ($entry in @($sideData)) {
    $sideRotation = Get-Field $entry "rotation"
    if ($null -ne $sideRotation) { [void][double]::TryParse([string]$sideRotation,[Globalization.NumberStyles]::Any,[Globalization.CultureInfo]::InvariantCulture,[ref]$rotation) }
}
$rotateTag = Get-Field (Get-Field $v[0] "tags") "rotate"
if ($rotation -eq 0 -and $null -ne $rotateTag) { [void][double]::TryParse([string]$rotateTag,[Globalization.NumberStyles]::Any,[Globalization.CultureInfo]::InvariantCulture,[ref]$rotation) }
$displayWidth = $srcWidth
$displayHeight = $srcHeight
$displaySar = $sar
$rotationNorm = [math]::Abs($rotation) % 360
if ([math]::Abs($rotationNorm - 90) -lt 1 -or [math]::Abs($rotationNorm - 270) -lt 1) {
    $displayWidth = $srcHeight
    $displayHeight = $srcWidth
    $displaySar = if ($sar -gt 0) { 1.0 / $sar } else { 1.0 }
}
$displayAspect = if ($displayHeight -gt 0) { ($displayWidth * $displaySar) / $displayHeight } else { 1.0 }
if ($displayHeight -gt 0 -and $displayAspect -gt 0) {
    $displayWidth = [int][math]::Round($displayHeight * $displayAspect,[MidpointRounding]::AwayFromZero)
}
$scaleFilter = ""
if ($MaxHeight -gt 0 -and $displayHeight -gt $MaxHeight) {
    $displayHeight = $MaxHeight
    $displayWidth = [int]([math]::Floor((($displayHeight * $displayAspect) / 2.0)) * 2)
    $scaleFilter = "scale=w=${displayWidth}:h=${displayHeight}:flags=lanczos,setsar=1"
} elseif (($displayWidth % 2) -ne 0 -or ($displayHeight % 2) -ne 0 -or [math]::Abs($sar - 1.0) -gt 0.0001) {
    $displayHeight = [int]([math]::Floor($displayHeight / 2.0) * 2)
    $displayWidth = [int]([math]::Floor((($displayHeight * $displayAspect) / 2.0)) * 2)
    $scaleFilter = "scale=w=${displayWidth}:h=${displayHeight}:flags=lanczos,setsar=1"
}

$profiles = @{
    live  = @{ CRF = 22; X265 = "aq-mode=3:aq-strength=1.0" }
    movie = @{ CRF = 21; X265 = "aq-mode=3:aq-strength=1.0:psy-rd=1.0" }
    mmd   = @{ CRF = 20; X265 = "aq-mode=3:aq-strength=1.0:psy-rd=1.5:psy-rdoq=1.0" }
}
$testProfiles = if ($Profile -eq "all") { @("live","movie","mmd") } else { @($Profile) }

foreach ($name in $testProfiles) {
    $crf = [int]$profiles[$name].CRF
    # Mirror Compress-Video: -CRF carries an x265 CRF for libx265, but only a QP baseline for
    # AMF (-rc cqp with qp_i=CRF, qp_p=CRF+2). Report the mode and the QP values explicitly so a
    # benchmark table cannot be read as "AMF CRF 21 equals x265 CRF 21".
    $isAmfRateControl = ($Encoder -eq "amf-hevc")
    $rateControl = if ($isAmfRateControl) { if ($AmfRateControl -eq "qvbr") { "QVBR" } else { "CQP" } } else { "CRF" }
    $qpI = if ($isAmfRateControl -and $AmfRateControl -ne "qvbr") { [math]::Min(51, $crf) } else { "" }
    $qpP = if ($isAmfRateControl -and $AmfRateControl -ne "qvbr") { [math]::Min(51, ($crf + 2)) } else { "" }
    $suffix = $runId
    $out = Join-Path $OutputDirectory ("bench-{0}-{1}-{2}.mp4" -f $name,$Encoder,$suffix)
    $stderrLog = Join-Path $OutputDirectory ("bench-{0}-{1}-{2}.ffmpeg.log" -f $name,$Encoder,$suffix)
    $ffArgs = New-Object System.Collections.Generic.List[string]
    foreach ($a in @("-hide_banner","-nostdin","-y")) { $ffArgs.Add([string]$a) }
    if ($FilterThreads -gt 0) { $ffArgs.Add("-filter_threads"); $ffArgs.Add([string]$FilterThreads) }
    if ($DecoderThreads -gt 0) { $ffArgs.Add("-threads"); $ffArgs.Add([string]$DecoderThreads) }
    foreach ($a in @("-ss",$Start,"-i",$InputFile,"-t",$sampleDurationArg,"-map","0:$([int](Get-Field $v[0] "index" 0))","-an","-sn","-dn")) { $ffArgs.Add([string]$a) }
    if ($Encoder -eq "x265") {
        $x265Params = "pools=${X265Pools}:frame-threads=${X265FrameThreads}:" + [string]$profiles[$name].X265
        $allowedPrimaries = @("bt709","bt470m","bt470bg","smpte170m","smpte240m","film","bt2020","smpte428","smpte431","smpte432","jedec-p22")
        $allowedTransfers = @("bt709","bt470m","bt470bg","smpte170m","smpte240m","linear","log100","log316","iec61966-2-4","bt1361e","iec61966-2-1","bt2020-10","bt2020-12","smpte2084","smpte428","arib-std-b67")
        $allowedMatrices = @("gbr","bt709","fcc","bt470bg","smpte170m","smpte240m","ycgco","bt2020nc","bt2020c","smpte2085","chroma-derived-nc","chroma-derived-c","ictcp")
        if ($primaries -in $allowedPrimaries) { $x265Params += ":colorprim=$primaries" }
        if ($transfer -in $allowedTransfers) { $x265Params += ":transfer=$transfer" }
        if ($sourceColorSpace -in $allowedMatrices) { $x265Params += ":colormatrix=$sourceColorSpace" }
        foreach ($a in @("-c:v","libx265","-preset",$Preset,"-crf",[string]$crf,"-pix_fmt","yuv420p","-profile:v","main","-tag:v","hvc1","-x265-params",$x265Params)) { $ffArgs.Add([string]$a) }
    } else {
        $amfArgs = @("-c:v","hevc_amf","-usage","transcoding","-quality","quality")
        if ($AmfRateControl -eq "qvbr") {
            $amfQualityLevel = [math]::Max(0, [math]::Min(51, $crf))
            $amfArgs += @("-rc","qvbr","-qvbr_quality_level",[string]$amfQualityLevel)
        } else {
            $amfArgs += @("-rc","cqp","-qp_i",[string][math]::Min(51,$crf),"-qp_p",[string][math]::Min(51,($crf+2)))
        }
        if ($AmfVbaq) { $amfArgs += @("-vbaq","1") }
        if ($AmfPreAnalysis) { $amfArgs += @("-preanalysis","1") }
        $amfArgs += @("-pix_fmt","nv12","-profile:v","main","-tag:v","hvc1")
        foreach ($a in $amfArgs) { $ffArgs.Add([string]$a) }
    }
    if ($sourceColorRange -in @("tv","pc")) {
        $ffArgs.Add("-color_range"); $ffArgs.Add($sourceColorRange)
    } elseif ($pix -eq "yuvj420p") {
        $ffArgs.Add("-color_range"); $ffArgs.Add("pc")
    }
    if ($primaries -and $primaries -ne "unknown") { $ffArgs.Add("-color_primaries"); $ffArgs.Add($primaries) }
    if ($transfer -and $transfer -ne "unknown" -and -not $transferTagDropped) { $ffArgs.Add("-color_trc"); $ffArgs.Add($transfer) }
    if ($sourceColorSpace -and $sourceColorSpace -ne "unknown") { $ffArgs.Add("-colorspace"); $ffArgs.Add($sourceColorSpace) }
    if ($scaleFilter) { $ffArgs.Add("-vf"); $ffArgs.Add($scaleFilter) }
    foreach ($a in @("-movflags","+faststart","-stats_period",[string]$ProgressRefreshSeconds,"-progress","pipe:1","-nostats",$out)) { $ffArgs.Add([string]$a) }

    Write-BenchLog "开始基准编码：$name | $rateControl=$crf | 输出=${displayWidth}x${displayHeight} | MaxHeight=$MaxHeight | 输出=$out" "INFO" "benchmark-profile-start" @{ profile=$name; crf=$crf; rateControl=$rateControl; qualityTarget=$crf; qpI=$qpI; qpP=$qpP; preset=$Preset; maxHeight=$MaxHeight; scaleFilter=$scaleFilter; output=$out; stderrLog=$stderrLog }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $lastState = @{}
    $lastLog = [Diagnostics.Stopwatch]::StartNew()
    $nativeArgs = [string[]]$ffArgs.ToArray()
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $ffmpeg
    foreach ($argument in $nativeArgs) { [void]$psi.ArgumentList.Add([string]$argument) }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    try { $psi.StandardOutputEncoding = [Text.Encoding]::UTF8 } catch {}
    try { $psi.StandardErrorEncoding = [Text.Encoding]::UTF8 } catch {}
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $psi
    $processStarted = $false
    $exitCode = -1
    $stderr = ""
    $stderrTask = $null
    try {
        if (-not $process.Start()) { throw "无法启动 FFmpeg 基准进程" }
        $processStarted = $true
        $stderrTask = $process.StandardError.ReadToEndAsync()
        # Timed async read instead of a blocking ReadLine(): a hung encoder used to block here
        # forever, so the finally-based cleanup never ran.
        $stallClock = [Diagnostics.Stopwatch]::StartNew()
        $readTask = $process.StandardOutput.ReadLineAsync()
        while ($true) {
            while (-not $readTask.Wait(1000)) {
                if ($StallTimeoutSeconds -gt 0 -and $stallClock.Elapsed.TotalSeconds -ge $StallTimeoutSeconds) {
                    Write-BenchLog "FFmpeg 基准编码超过 $StallTimeoutSeconds 秒无进度输出（疑似挂起），终止进程：$name" "ERROR" "benchmark-stalled" @{ profile=$name; stallTimeoutSeconds=$StallTimeoutSeconds; elapsedSeconds=[math]::Round($sw.Elapsed.TotalSeconds,1); output=$out }
                    try { $process.Kill($true); [void]$process.WaitForExit(10000) } catch { try { $process.Kill() } catch {} }
                    if (Test-Path -LiteralPath $out) { Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue }
                    if (Test-Path -LiteralPath $stderrLog) { Add-Content -LiteralPath $stderrLog -Value "benchmark stalled: no progress output for $StallTimeoutSeconds s" -Encoding UTF8 }
                    throw "FFmpeg 基准编码超过 $StallTimeoutSeconds 秒没有任何进度输出（疑似挂起），已终止进程：$name。可用 -StallTimeoutSeconds 调整阈值（0=关闭）。"
                }
            }
            $line = $readTask.GetAwaiter().GetResult()
            if ($null -eq $line) { break }
            $stallClock.Restart()
            $readTask = $process.StandardOutput.ReadLineAsync()
            $line = [string]$line
            if ($line -match '^([^=]+)=(.*)$') {
                $lastState[$Matches[1]] = $Matches[2]
                if ($Matches[1] -eq "progress") {
                    $outTime = 0.0
                    if ($lastState.ContainsKey("out_time_us")) {
                        $microseconds = 0.0
                        if ([double]::TryParse([string]$lastState["out_time_us"],[Globalization.NumberStyles]::Any,[Globalization.CultureInfo]::InvariantCulture,[ref]$microseconds)) { $outTime = $microseconds/1000000.0 }
                    }
                    $percent = [math]::Min(99.9,[math]::Max([double]0.0,($outTime/[double]$effectiveSampleSeconds)*100))
                    $speed = 0.0
                    if ($lastState.ContainsKey("speed")) {
                        $speedText = ([string]$lastState["speed"]).TrimEnd('x')
                        [void][double]::TryParse($speedText,[Globalization.NumberStyles]::Any,[Globalization.CultureInfo]::InvariantCulture,[ref]$speed)
                    }
                    if (-not $NoProgress) {
                        $fpsNow = if ($lastState.ContainsKey("fps")) { [string]$lastState["fps"] } else { "?" }
                        $bitrateNow = if ($lastState.ContainsKey("bitrate")) { [string]$lastState["bitrate"] } else { "?" }
                        $eta = if ($speed -gt 0) { [math]::Max([double]0.0,($effectiveSampleSeconds-$outTime)/$speed) } else { -1 }
                        Write-Progress -Id 20 -Activity "FFmpeg 基准测试" -Status ("{0} | {1}% | {2}/{3} | FPS {4} | speed {5:N2}x | bitrate {6} | ETA {7}" -f $name,[math]::Round($percent,1),(Format-Clock $outTime),(Format-Clock $effectiveSampleSeconds),$fpsNow,$speed,$bitrateNow,(Format-Clock $eta)) -PercentComplete $percent
                    }
                    if ($lastLog.Elapsed.TotalSeconds -ge 30) {
                        Write-BenchLog "基准进度：$name | $([math]::Round($percent,1))% | out=$([math]::Round($outTime,1))s | speed=$speed" "DEBUG" "benchmark-progress" @{ profile=$name; percent=[math]::Round($percent,1); outTimeSeconds=[math]::Round($outTime,2); speed=$speed }
                        $lastLog.Restart()
                    }
                }
            }
        }
        $stderr = $stderrTask.GetAwaiter().GetResult()
        $process.WaitForExit()
        $exitCode = $process.ExitCode    } finally {
        # Do not leave a child FFmpeg process running when Ctrl+C or a read/log error aborts the benchmark.
        if ($processStarted -and -not $process.HasExited) {
            try { $process.Kill($true) } catch { try { $process.Kill() } catch {} }
            try { [void]$process.WaitForExit(5000) } catch {}
        }
        if ($null -ne $stderrTask -and [string]::IsNullOrEmpty($stderr)) {
            try { $stderr = $stderrTask.GetAwaiter().GetResult() } catch {}
        }
        try {
            if ($processStarted -and -not [string]::IsNullOrEmpty($stderr)) {
                Add-Content -LiteralPath $stderrLog -Value $stderr -Encoding UTF8
            }
        } finally {
            try { $process.Dispose() } finally { $sw.Stop() }
        }
    }
    if (-not $NoProgress) { Write-Progress -Id 20 -Activity "FFmpeg 基准测试" -Completed }
    if ($exitCode -ne 0 -or -not (Test-Path -LiteralPath $out)) {
        $tail = if (Test-Path -LiteralPath $stderrLog) { (Get-Content -LiteralPath $stderrLog -Tail 25 -ErrorAction SilentlyContinue) -join " | " } else { "无 stderr 日志" }
        Write-BenchLog "基准编码失败：$name | exit=$exitCode | $tail" "ERROR" "benchmark-profile-failed" @{ profile=$name; exitCode=$exitCode; stderrLog=$stderrLog }
        # A failed encode leaves a truncated sample behind; it would otherwise be counted on the
        # next run of the same output directory as a real benchmark artefact.
        if (Test-Path -LiteralPath $out) { Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue }
        throw "基准编码失败：$name。详见 $stderrLog"
    }

    $outProbeResult = Invoke-BenchCaptured $ffprobe @("-v","error","-show_streams","-show_format","-of","json",$out) $logFile
    $outProbe = if ($outProbeResult.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($outProbeResult.Output)) { $outProbeResult.Output | ConvertFrom-Json } else { $null }
    if ($outProbeResult.ExitCode -ne 0 -or -not $outProbe) { throw "无法读取基准输出：$out" }
    $outStream = @((Get-Field $outProbe "streams" @()) | Where-Object { [string](Get-Field $_ "codec_type" "") -eq "video" } | Select-Object -First 1)
    if ($outStream.Count -eq 0) { throw "基准输出没有可识别的视频流：$out" }
    $outVideoStream = $outStream[0]
    $outDurText = [string](Get-Field (Get-Field $outProbe "format") "duration" "")
    $outDur = if ([string]::IsNullOrWhiteSpace($outDurText)) { 0.0 } else { [double]::Parse($outDurText,[Globalization.CultureInfo]::InvariantCulture) }
    $rate = Convert-Fraction ([string](Get-Field $outVideoStream "avg_frame_rate" ""))
    $framesEncoded = 0L
    if ($lastState.ContainsKey("frame")) { [void][long]::TryParse([string]$lastState["frame"],[Globalization.NumberStyles]::Integer,[Globalization.CultureInfo]::InvariantCulture,[ref]$framesEncoded) }
    $fps = if ($sw.Elapsed.TotalSeconds -gt 0 -and $framesEncoded -gt 0) { [math]::Round($framesEncoded/$sw.Elapsed.TotalSeconds,2) } elseif ($sw.Elapsed.TotalSeconds -gt 0) { [math]::Round(($outDur*$rate)/$sw.Elapsed.TotalSeconds,2) } else { 0 }
    $factor = if ($sw.Elapsed.TotalSeconds -gt 0) { [math]::Round($outDur/$sw.Elapsed.TotalSeconds,3) } else { 0 }
    $outBytes = (Get-Item -LiteralPath $out).Length
    $sizeMB = [math]::Round($outBytes/1MB,2)
    $totalBitrate = if ($outDur -gt 0) { [math]::Round((($outBytes*8/$outDur)/1000000),3) } else { 0 }
    $outVideoBitrateText = [string](Get-Field $outVideoStream "bit_rate" "")
    $videoBitrate = if ([string]::IsNullOrWhiteSpace($outVideoBitrateText)) { 0 } else { [math]::Round(([double]$outVideoBitrateText/1000000),3) }
    $minsPerHour = if ($factor -gt 0) { [math]::Round(60/$factor,1) } else { 0 }
    $ratioBasis = if ($videoBitrate -gt 0) { "output_video_stream" } else { "output_container_total" }
    $ratioOutputBitrate = if ($videoBitrate -gt 0) { $videoBitrate } else { $totalBitrate }
    $compressionRatio = if ($ratioOutputBitrate -gt 0 -and $sourceBitrateMbps -gt 0 -and $sourceBitrateBasis -eq "video_stream") { [math]::Round($sourceBitrateMbps/$ratioOutputBitrate,3) } else { 0 }
    $reductionPercent = if ($compressionRatio -gt 0) { [math]::Round((1-(1/$compressionRatio))*100,2) } else { 0 }

    $row = [pscustomobject]@{
        CompletedAt=(Get-Date).ToString("o"); RunId=$runId; Profile=$name; Encoder=$Encoder; CRF=$crf; RateControl=$rateControl; QualityTarget=$crf; QpI=$qpI; QpP=$qpP; Preset=$Preset; MaxHeight=$MaxHeight; X265Pools=$X265Pools; X265FrameThreads=$X265FrameThreads; DecoderThreads=$DecoderThreads; FilterThreads=$FilterThreads; AmfVbaq=[bool]$AmfVbaq; AmfPreAnalysis=[bool]$AmfPreAnalysis; AmfRateControl=if ($Encoder -eq "amf-hevc") { $AmfRateControl } else { "" }; InputFile=$InputFile; SampleSeconds=$outDur
        SourceWidth=$srcWidth; SourceHeight=$srcHeight; OutputWidth=$displayWidth; OutputHeight=$displayHeight; RotationDegrees=$rotation; SampleStartSeconds=$startSeconds; SampleRequestedSeconds=$SampleSeconds; SampleEncodedSeconds=$effectiveSampleSeconds; ScaleFilter=$scaleFilter
        FramesEncoded=$framesEncoded; EncodeSeconds=[math]::Round($sw.Elapsed.TotalSeconds,2); EncodeFPS=$fps; RealTimeFactor=$factor
        ProjectedMinutesPerSourceHour=$minsPerHour; SourceBitrateMbps=$sourceBitrateMbps; SourceBitrateBasis=$sourceBitrateBasis
        OutputMB=$sizeMB; OutputVideoBitrateMbps=$videoBitrate; OutputTotalBitrateMbps=$totalBitrate
        CompressionRatio=$compressionRatio; BitrateReductionPercent=$reductionPercent; RatioBasis=$ratioBasis
        File=$out; SampleDeleted=(-not $KeepSamples); FFmpegLog=$stderrLog
    }
    $rows.Add($row)
    Save-BenchmarkReport
    if (-not $KeepSamples) { Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue }
    Write-BenchLog ("完成：{0} | {1}={2} | {3:N2} FPS | {4:N2}x realtime | {5:N1} min/source-hour | {6:N2} MB | output {7:N3} Mbps | ratio {8}:1" -f $name,$rateControl,$crf,$fps,$factor,$minsPerHour,$sizeMB,$totalBitrate,$compressionRatio) "INFO" "benchmark-profile-success" @{ profile=$name; crf=$crf; rateControl=$rateControl; qualityTarget=$crf; qpI=$qpI; qpP=$qpP; encodeFPS=$fps; realTimeFactor=$factor; outputMB=$sizeMB; outputBitrateMbps=$totalBitrate; compressionRatio=$compressionRatio; stderrLog=$stderrLog }
}

$rows | Format-Table Profile,Encoder,RateControl,QualityTarget,QpI,QpP,EncodeFPS,RealTimeFactor,ProjectedMinutesPerSourceHour,SourceBitrateMbps,OutputTotalBitrateMbps,CompressionRatio,OutputMB -AutoSize
Write-BenchLog "基准测试结束 | 报告=$csvFile" "INFO" "benchmark-finish" @{ report=$csvFile; events=$eventsFile; log=$logFile; rows=$rows.Count }
Write-Host "`nCSV 报告：$csvFile"
Write-Host "运行日志：$logFile"
Write-Host "结构化事件：$eventsFile"

