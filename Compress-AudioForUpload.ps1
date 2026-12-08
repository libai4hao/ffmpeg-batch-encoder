#Requires -Version 5.1
<#
.SYNOPSIS
    Compress-AudioForUpload.ps1 —— 把音频压到"单文件不超过 N MB"，供有上传上限的场景复用。

.DESCRIPTION
    与 Compress-Audio.ps1 的分工：那个管质量预设（archive / portable-aac / compact-opus，有损源绝不二次有损），
    这个管一个字节天花板——给一个 -MaxSizeMB，用解码时长反推码率；一个文件放得下就不切片，放不下才按时间等分。

    三个关键判断：

      1. 码率来自算术，不来自猜：kbps = 目标字节 × 8 ÷ 解码时长 ÷ 1000，再夹进 [-MinBitrateKbps, -BitrateKbps]，
         并对齐 MP3 的合法码率档（8/16/24/32/40/48/56/64/80/96/112/128/160/192/224/256/320）。
      2. 只用解码时长，不用容器时长。中插 ID3 的录音容器时长会虚高：实测一条 3h43m 的录音 ffprobe 报 03:43:46，
         实际只有 13404 s（虚高 21.9 s）。拿容器时长反推码率会白压一档，拿它校验会把正常产物误判成"丢了 22 秒"。
      3. 校验也只比解码时长：源与产物各全解码一次、取最后一个 time=，差值超过 -VerifyToleranceSeconds 判 FAILED。
         不解析 stderr 的 "Header missing"——损坏帧只产生警告、退出码仍是 0，用它判成败两头都不准。

    源文件绝不被覆盖。默认产出到 <输入根>\压缩；已达标（≤ -MaxSizeMB）的源直接 SKIPPED_WITHIN_LIMIT，不重复压缩。

.PARAMETER InputPath
    单个音频文件，或目录（递归扫描）。

.PARAMETER OutputPath
    产物目录。留空 = <输入根>\压缩。该目录会被自动排除在扫描之外，重跑不会把产物再压一遍。

.PARAMETER MaxSizeMB
    单文件体积上限，默认 250。

.PARAMETER BitrateKbps
    码率上限，默认 64。体积允许时不会超过它。

.PARAMETER MinBitrateKbps
    码率下限，默认 32。压到下限仍超限时才切片；低于这个值语音识别与回听都会明显劣化。

.PARAMETER SampleRate
    输出采样率，默认 24000。语音足够，且比 48k 省一半体积。

.PARAMETER Channels
    输出声道数，默认 1（单声道）。会议录音足以覆盖。

.PARAMETER SplitMode
    auto（默认）= 压到下限仍超限时按时间等分切片；never = 拒绝切片，直接判 FAILED。

.PARAMETER SizeSafetyRatio
    体积预算折扣，默认 0.97。给容器开销与码率抖动留 3% 余量。

.PARAMETER Force
    重编码已有产物（默认遇到同名产物判 SKIPPED_EXISTS）。

.PARAMETER NoVerify
    跳过解码时长核验（不推荐，仅用于已知源有损坏、只想尽快拿到产物时）。

.PARAMETER VerifyToleranceSeconds
    时长核验容差，默认 1.0 秒。切片模式下按片数放宽（每多一片加 0.5 秒）。

.PARAMETER WhatIf
    只规划不编码，打印每个文件打算用多少码率、切几片。

.PARAMETER ExitWithCode
    有 FAILED 时以退出码 1 结束（默认恒为 0，便于在别的脚本里调用）。

.PARAMETER LogDir
    报表目录，留空 = %LOCALAPPDATA%\FFmpegBatchEncoder\logs\upload，每次运行写一个 upload-<时间戳>.csv。

.PARAMETER TimeoutSeconds
    单次 ffmpeg/ffprobe 调用的超时（秒），默认 120；显式给 0 才表示不超时。
    以前默认 0：坏盘、休眠后没醒的移动硬盘、掉线的 SMB 会让一次 ffprobe/ffmpeg 永久挂住整批。

.EXAMPLE
    # 把一整个录音目录压到单文件 250MB 以下（最常用）
    .\Compress-AudioForUpload.ps1 -InputPath 'D:\Audio\Recordings'

.EXAMPLE
    # 只规划，不产出：先看哪些文件会被切片
    .\Compress-AudioForUpload.ps1 -InputPath 'D:\Audio\Recordings' -WhatIf

.EXAMPLE
    # 更省：64k 单声道、上限 100MB，够不到就切
    .\Compress-AudioForUpload.ps1 -InputPath 'D:\Audio\Recordings' -MaxSizeMB 100 -OutputPath 'D:\Audio\Uploads'

.NOTES
    版本 3.29.30。PowerShell 5.1 与 7 均支持（5.1 没有 ProcessStartInfo.ArgumentList，命令行自行拼引用；
    因此也不能点源 lib\Fbe.Common.ps1——那一份顶部是 #Requires -Version 7.0，发布逻辑在本文件里
    另有一份语义相同的最小实现 Publish-UploadFile，改语义时两处都要动）。
    设计说明与实测数据见 Upload-Size-Guide.md；回归见 Test-Upload-Fit.ps1。
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)][string]$InputPath,
    [string]$OutputPath = "",
    [double]$MaxSizeMB = 250,
    [int]$BitrateKbps = 64,
    [int]$MinBitrateKbps = 32,
    [int]$SampleRate = 24000,
    [int]$Channels = 1,
    [ValidateSet("auto", "never")][string]$SplitMode = "auto",
    [double]$SizeSafetyRatio = 0.97,
    [switch]$Force,
    [switch]$NoVerify,
    [double]$VerifyToleranceSeconds = 1.0,
    [switch]$WhatIf,
    [switch]$ExitWithCode,
    [string]$LogDir = "",
    [string]$FFmpegPath = "",
    [string]$FFprobePath = "",
    [int]$TimeoutSeconds = 120
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------- 参数校验
if ($MaxSizeMB -le 0) { throw "-MaxSizeMB 必须为正数。" }
if ($MinBitrateKbps -le 0) { throw "-MinBitrateKbps 必须为正数。" }
if ($MinBitrateKbps -gt $BitrateKbps) { throw "-MinBitrateKbps 不能高于 -BitrateKbps。" }
if ($SizeSafetyRatio -le 0 -or $SizeSafetyRatio -gt 1) { throw "-SizeSafetyRatio 必须落在 (0,1]。" }
if ($Channels -lt 1 -or $Channels -gt 2) { throw "-Channels 只支持 1 或 2。" }
if ($SampleRate -lt 8000) { throw "-SampleRate 低于 8000 没有意义。" }

$script:RunId = [guid]::NewGuid().ToString('N').Substring(0, 8)
$script:MaxBytes = [long][math]::Floor($MaxSizeMB * 1MB * $SizeSafetyRatio)
# V3.29.30：0.97 折扣只用于"按体积反推码率"（给容器开销留余量）。判"本来就没超上限、根本不必重压"
# 必须用真实上限，否则介于 0.97×与 1.0×之间的文件会被白白重压一遍、白掉质量（复审 F-135）。
$script:HardMaxBytes = [long][math]::Floor($MaxSizeMB * 1MB)

# MP3 的合法 CBR 档位：libmp3lame 只认这些，中间值会被悄悄夹到最近一档，
# 与其让编码器替我们决定，不如规划阶段就对齐，报表里写的就是真实码率。
$script:ValidMp3Kbps = @(8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320)

function Get-NearestMp3Kbps {
    # 取"不超过请求值"的最大合法档，确保按上限找的码率不会反过来超体积。
    param([double]$Requested)
    $pick = $script:ValidMp3Kbps[0]
    foreach ($rate in $script:ValidMp3Kbps) {
        if ($rate -le $Requested) { $pick = $rate }
    }
    return [int]$pick
}

# ---------------------------------------------------------------- 规划（纯函数）
function Get-UploadPlan {
    <#
    纯函数：只吃数字、只吐数字，供 Test-Upload-Fit.ps1 直接单测，不碰文件系统。
    返回 Mode（single/split）、Kbps、Parts、SegmentSeconds、Feasible、Reason。
    #>
    param(
        [double]$DurationSeconds,
        [long]$MaxBytes,
        [int]$CeilingKbps,
        [int]$FloorKbps,
        [string]$SplitMode = "auto"
    )
    $plan = @{ Mode = "single"; Kbps = 0; Parts = 1; SegmentSeconds = 0; Feasible = $false; Reason = "" }

    if ($DurationSeconds -le 0) { $plan.Reason = "解码时长为 0，无法规划"; return $plan }
    if ($MaxBytes -le 0) { $plan.Reason = "体积上限必须为正"; return $plan }
    if ($FloorKbps -gt $CeilingKbps) { $plan.Reason = "下限码率高于上限码率"; return $plan }

    # 单文件能装下的最大码率（kbps）
    $needed = $MaxBytes * 8 / $DurationSeconds / 1000

    if ($needed -ge $CeilingKbps) {
        $plan.Kbps = Get-NearestMp3Kbps $CeilingKbps
        $plan.Feasible = $true
        $plan.Reason = "上限码率已放得下，不降码率"
        return $plan
    }
    if ($needed -ge $FloorKbps) {
        $plan.Kbps = Get-NearestMp3Kbps ([math]::Floor($needed))
        if ($plan.Kbps -lt (Get-NearestMp3Kbps $FloorKbps)) { $plan.Kbps = Get-NearestMp3Kbps $FloorKbps }
        $plan.Feasible = $true
        $plan.Reason = "按体积上限反推码率"
        return $plan
    }

    # 压到下限仍超限：要么切片，要么拒绝
    if ($SplitMode -eq "never") {
        $plan.Kbps = Get-NearestMp3Kbps $FloorKbps
        $plan.Reason = ("下限 {0}k 仍超限，-SplitMode never 拒绝切片" -f $FloorKbps)
        return $plan
    }
    $bytesAtFloor = $DurationSeconds * $FloorKbps * 1000 / 8
    $parts = [int][math]::Ceiling($bytesAtFloor / $MaxBytes)
    if ($parts -lt 2) { $parts = 2 }
    $plan.Mode = "split"
    $plan.Kbps = Get-NearestMp3Kbps $FloorKbps
    $plan.Parts = $parts
    # 片长宁可向上取整：segment muxer 在 pts >= k×片长 处下刀，只要 parts×片长 略小于时长，
    # 末尾就会多出一个只有一帧的尾片（实测 90.024 s 切两片时 45.01 会出三片、45.02 才是两片）。
    $segment = [math]::Ceiling(($DurationSeconds / $parts) * 100) / 100
    while ($segment * $parts -le $DurationSeconds) { $segment = [math]::Round($segment + 0.05, 2) }
    $plan.SegmentSeconds = $segment
    $plan.Feasible = $true
    $plan.Reason = ("下限码率下需切 {0} 片" -f $parts)
    return $plan
}

# ---------------------------------------------------------------- 原生进程封装
function ConvertTo-NativeArg {
    # Windows 命令行引用规则：只在含空白或引号时加引号，引号前的反斜杠成对加倍，结尾反斜杠也加倍。
    # 5.1 没有 ProcessStartInfo.ArgumentList，只能自己拼字符串（与 Add-VideoThumbnail.ps1 同源）。
    param([string]$Value)
    if ($Value -eq "") { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $pendingBackslashes = 0
    foreach ($ch in $Value.ToCharArray()) {
        if ($ch -eq [char]'\') { $pendingBackslashes++; continue }
        if ($ch -eq [char]'"') {
            [void]$sb.Append([string]::new([char]'\', ($pendingBackslashes * 2) + 1))
            [void]$sb.Append('"')
            $pendingBackslashes = 0
            continue
        }
        if ($pendingBackslashes -gt 0) {
            [void]$sb.Append([string]::new([char]'\', $pendingBackslashes))
            $pendingBackslashes = 0
        }
        [void]$sb.Append($ch)
    }
    if ($pendingBackslashes -gt 0) {
        [void]$sb.Append([string]::new([char]'\', $pendingBackslashes * 2))
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Invoke-Native {
    # 不靠 `2>` 重定向：5.1 在 $ErrorActionPreference='Stop' 下会把原生 stderr 当终止错误。
    param([string]$Exe, [string[]]$Arguments, [int]$Timeout = 0)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding $false
    $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding $false
    $psi.Arguments = (($Arguments | ForEach-Object { ConvertTo-NativeArg $_ }) -join ' ')

    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $psi
    [void]$process.Start()
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    $timedOut = $false
    if ($Timeout -gt 0) {
        if (-not $process.WaitForExit($Timeout * 1000)) {
            $timedOut = $true
            try { $process.Kill() } catch { }
            [void]$process.WaitForExit(10000)
        }
    }
    $process.WaitForExit()
    $result = [pscustomobject]@{
        ExitCode = $(if ($timedOut) { -1 } else { $process.ExitCode })
        StdOut   = $stdoutTask.Result
        StdErr   = $stderrTask.Result
        TimedOut = $timedOut
    }
    $process.Dispose()
    return $result
}

function Publish-UploadFile {
    # V3.29.30（复审 F-132）：发布不再直连 [IO.File]::Replace/Move。Replace 只在 NTFS/ReFS 上可用，
    # exFAT/FAT32 移动硬盘与部分 SMB 共享会直接拒绝，而"压到移动硬盘再上传"正是本工具的常见用法；
    # 直连 Move 在目标不存在时还会把"期间被别的进程创建"变成未捕获异常、整批中止。
    #
    # 语义与 lib\Fbe.Common.ps1 的 Publish-FileAtomically 同一套（目标不存在→移动；允许覆盖→Replace；
    # Replace 不可用→旧文件改名备份+新文件就位+删备份，任一步失败把旧文件放回；开工前先收上次遗留的备份）。
    # 之所以不点源那一份：本脚本声明 5.1 兼容，而 lib\Fbe.Common.ps1 顶部是 #Requires -Version 7.0。
    # 改发布语义时两处都要动。
    param([string]$Source, [string]$Destination, [switch]$Overwrite)

    if (-not (Test-Path -LiteralPath $Source -PathType Leaf)) { throw "要发布的产物不存在：$Source" }
    $backupSuffix = '.upload-bak-'

    # 上次发布死在"旧文件已改名、新文件未就位"之间（掉电、强杀）：目标不见了而备份还在，
    # 对用户就是"文件凭空消失"。先把最新的备份移回目标，再按正常流程发布。
    if (-not (Test-Path -LiteralPath $Destination)) {
        $dir = [IO.Path]::GetDirectoryName($Destination)
        if (-not [string]::IsNullOrEmpty($dir) -and (Test-Path -LiteralPath $dir -PathType Container)) {
            $pattern = [IO.Path]::GetFileName($Destination) + $backupSuffix + '*'
            $newest = $null
            $newestTime = [DateTime]::MinValue
            foreach ($candidate in [IO.Directory]::GetFiles($dir, $pattern)) {
                $stamp = [IO.File]::GetLastWriteTimeUtc($candidate)
                if ($stamp -gt $newestTime) { $newestTime = $stamp; $newest = $candidate }
            }
            if ($null -ne $newest) { [IO.File]::Move($newest, $Destination) }
        }
    }

    if (-not (Test-Path -LiteralPath $Destination)) {
        [IO.File]::Move($Source, $Destination)
        return
    }
    if (-not $Overwrite) { throw "目标已存在且未指定 -Force：$Destination" }

    $replaced = $false
    try {
        [void][IO.File]::Replace($Source, $Destination, $null)
        $replaced = $true
    } catch {
        # exFAT/SMB 等不支持 Replace 的卷：落到下面的备份换位。
        $replaced = $false
    }
    if ($replaced) { return }

    $backup = $Destination + $backupSuffix + $script:RunId
    [IO.File]::Move($Destination, $backup)
    try {
        [IO.File]::Move($Source, $Destination)
    } catch {
        # 宁可留旧文件，也不让目录里什么都没有。
        try { [IO.File]::Move($backup, $Destination) } catch { }
        throw
    }
    try { [IO.File]::Delete($backup) } catch { }
}

function Resolve-ToolPath {
    param([string]$Explicit, [string]$Name)
    if ($Explicit) {
        if (-not (Test-Path -LiteralPath $Explicit -PathType Leaf)) { throw "找不到 $Name：$Explicit" }
        return (Resolve-Path -LiteralPath $Explicit).Path
    }
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($null -eq $cmd) { throw "PATH 里没有 $Name。把 FFmpeg 的 bin 目录加进 PATH，或用 -FFmpegPath / -FFprobePath 指定。" }
    return $cmd.Source
}

$script:FFmpeg = Resolve-ToolPath $FFmpegPath "ffmpeg"
$script:FFprobe = Resolve-ToolPath $FFprobePath "ffprobe"

# ---------------------------------------------------------------- 探测与解码时长
function Get-AudioInfo {
    param([string]$File)
    $run = Invoke-Native $script:FFprobe @("-v", "error", "-print_format", "json", "-show_streams", "-show_format", "-i", $File) $TimeoutSeconds
    if ($run.TimedOut) { return @{ Ok = $false; Reason = "ffprobe 超时（${TimeoutSeconds}s）" } }
    if ($run.ExitCode -ne 0 -or -not $run.StdOut.Trim()) {
        $first = @($run.StdErr -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
        return @{ Ok = $false; Reason = ("ffprobe 失败（退出码 {0}）{1}" -f $run.ExitCode, $(if ($first.Count -gt 0) { "：" + $first[0] } else { "" })) }
    }
    try { $doc = $run.StdOut | ConvertFrom-Json } catch { return @{ Ok = $false; Reason = "ffprobe 输出不是合法 JSON" } }

    $audio = @($doc.streams | Where-Object { $_.codec_type -eq 'audio' })
    if ($audio.Count -eq 0) { return @{ Ok = $false; Reason = "没有音频流" } }
    $first = $audio[0]
    $sr = 0
    if ($null -ne $first.PSObject.Properties['sample_rate']) { $sr = [int]$first.sample_rate }
    $ch = 0
    if ($null -ne $first.PSObject.Properties['channels']) { $ch = [int]$first.channels }
    $container = 0.0
    if ($null -ne $doc.format.PSObject.Properties['duration']) { $container = [double]$doc.format.duration }
    return @{
        Ok               = $true
        Codec            = [string]$first.codec_name
        SampleRate       = $sr
        Channels         = $ch
        AudioTracks      = $audio.Count
        ContainerSeconds = $container
        Reason           = ""
    }
}

function Get-DecodedSeconds {
    # 全解码一次取最后一个 time=。容器时长会被中插 ID3 撑大，解码时长才是真实内容长度。
    param([string]$File)
    $run = Invoke-Native $script:FFmpeg @("-hide_banner", "-nostdin", "-i", $File, "-map", "0:a:0", "-f", "null", "-") $TimeoutSeconds
    if ($run.TimedOut) { return $null }
    $timeMatches = [regex]::Matches($run.StdErr, 'time=(\d+):(\d+):([0-9.]+)')
    if ($timeMatches.Count -eq 0) { return $null }
    $g = $timeMatches[$timeMatches.Count - 1].Groups
    return ([double]$g[1].Value * 3600 + [double]$g[2].Value * 60 + [double]$g[3].Value)
}

# ---------------------------------------------------------------- 候选文件
function Test-IsUploadProduct {
    # 本工具的产物与中间目录不进候选，否则重跑会滚雪球。
    param([string]$FullName)
    $leaf = Split-Path -Leaf $FullName
    if ($leaf -match '\.upload\d+k(\.p\d+)?\.mp3$') { return $true }
    if ($FullName -match '[\\/]\.upload-[0-9a-f]+\.tmp[\\/]') { return $true }
    return $false
}

$script:AudioExtensions = @('.mp3', '.m4a', '.aac', '.flac', '.wav', '.wave', '.aiff', '.aif',
    '.ogg', '.oga', '.opus', '.wma', '.mka', '.ape', '.wv', '.caf', '.ac3', '.dts', '.amr', '.wma')

$InputPath = (Resolve-Path -LiteralPath $InputPath).Path
$inputRoot = if (Test-Path -LiteralPath $InputPath -PathType Container) { $InputPath } else { Split-Path -Parent $InputPath }
if (-not $OutputPath) { $OutputPath = Join-Path $inputRoot '压缩' }
$OutputPath = [IO.Path]::GetFullPath($OutputPath)
$outputPrefix = $OutputPath.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar

function Test-IsCandidate {
    param([System.IO.FileInfo]$File)
    if (Test-IsUploadProduct $File.FullName) { return $false }
    # 输出目录自身（含递归）不参与扫描
    if ($File.FullName.StartsWith($outputPrefix, [StringComparison]::OrdinalIgnoreCase)) { return $false }
    if (-not (Test-Path -LiteralPath $InputPath -PathType Container)) { return $true }   # 显式单文件：交给 ffprobe 判定
    return ($script:AudioExtensions -contains $File.Extension.ToLowerInvariant())
}

if (Test-Path -LiteralPath $InputPath -PathType Container) {
    $candidates = @(Get-ChildItem -LiteralPath $InputPath -Recurse -File | Where-Object { Test-IsCandidate $_ })
}
else {
    $candidates = @(Get-Item -LiteralPath $InputPath | Where-Object { Test-IsCandidate $_ })
}
if ($candidates.Count -eq 0) { throw "没有找到可处理的音频文件：$InputPath" }

$stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
# V3.25.15：报表默认不再写进输出目录，落到用户级日志根（%LOCALAPPDATA%\FFmpegBatchEncoder\logs\upload）。
if (-not $LogDir) {
    $LogDir = [IO.Path]::Combine([Environment]::GetFolderPath('LocalApplicationData'), 'FFmpegBatchEncoder', 'logs', 'upload')
}
$rows = New-Object System.Collections.Generic.List[object]

function Add-Row {
    param([System.IO.FileInfo]$File, [string]$Status, [string]$Reason, [string]$Codec,
        [double]$DurationSeconds, [double]$Kbps, [int]$Parts, [long]$OutputBytes, [string]$OutputPathValue)
    $rows.Add([pscustomobject]@{
            File            = $File.Name
            FullPath        = $File.FullName
            Status          = $Status
            Reason          = $Reason
            Codec           = $Codec
            DurationSeconds = [math]::Round($DurationSeconds, 2)
            Kbps            = $Kbps
            Parts           = $Parts
            SourceBytes     = $File.Length
            OutputBytes     = $OutputBytes
            ReductionPct    = $(if ($File.Length -gt 0 -and $OutputBytes -gt 0) { [math]::Round((1 - $OutputBytes / $File.Length) * 100, 1) } else { 0 })
            Output          = $OutputPathValue
        })
}

# ---------------------------------------------------------------- 编码
function Invoke-EncodeAudio {
    param([string]$Source, [string]$Dest, [int]$Kbps, [int]$PartsCount, [double]$SegmentSeconds)
    $baseArgs = @("-hide_banner", "-nostdin", "-y", "-v", "error", "-i", $Source,
        "-map", "0:a:0", "-map_metadata", "0",
        "-c:a", "libmp3lame", "-b:a", ("{0}k" -f $Kbps),
        "-ac", "$Channels", "-ar", "$SampleRate")
    if ($PartsCount -le 1) {
        $args = $baseArgs + @($Dest)
    }
    else {
        $args = $baseArgs + @("-f", "segment", "-segment_format", "mp3",
            "-segment_time", ([string]::Format([Globalization.CultureInfo]::InvariantCulture, "{0:0.###}", $SegmentSeconds)),
            "-reset_timestamps", "1", $Dest)
    }
    return (Invoke-Native $script:FFmpeg $args $TimeoutSeconds)
}

$failed = 0
$completed = 0
$idx = 0

foreach ($file in $candidates) {
    $idx++
    Write-Host ("[{0}/{1}] {2}" -f $idx, $candidates.Count, $file.Name)

    # V3.29.30（复审 F-132）：单文件的任何异常都必须变成一条 FAILED 行然后继续。
    # 以前 New-Item / Remove-Item / Get-Item / 发布任一抛错都会冒出循环，后面文件不处理、CSV 也不写。
    $tempDir = $null
    try {
        $info = Get-AudioInfo -File $file.FullName
        if (-not $info.Ok) {
            Write-Host ("  FAILED  {0}" -f $info.Reason)
            Add-Row -File $file -Status 'FAILED' -Reason $info.Reason -Codec '' -DurationSeconds 0 -Kbps 0 -Parts 0 -OutputBytes 0 -OutputPathValue ''
            $failed++
            continue
        }

        # V3.29.30（复审 F-136）：-map 0:a:0 只取首条音轨，多音轨源会静默丢掉其余音轨。
        # 本工具面向"上传用的单文件"，不替用户挑音轨，但必须说出来。
        $trackNote = ''
        if ($info.AudioTracks -gt 1) {
            $trackNote = ("；源有 {0} 条音轨，只压首条（0:a:0），其余音轨不进产物" -f $info.AudioTracks)
            Write-Host ("  WARN  多音轨：源有 {0} 条音轨，只压首条 0:a:0" -f $info.AudioTracks)
        }

        # 跳过判定用真实上限（-MaxSizeMB），不是打了 0.97 折扣的规划上限（V3.29.30，复审 F-135）。
        if ($file.Length -le $script:HardMaxBytes) {
            $ratio = [math]::Round($file.Length / 1MB, 2)
            Write-Host ("  SKIPPED_WITHIN_LIMIT  已是 {0} MB，未超 {1} MB" -f $ratio, $MaxSizeMB)
            Add-Row -File $file -Status 'SKIPPED_WITHIN_LIMIT' -Reason (("原始 {0} MB 未超上限 {1} MB" -f $ratio, $MaxSizeMB) + $trackNote) -Codec $info.Codec -DurationSeconds $info.ContainerSeconds -Kbps 0 -Parts 0 -OutputBytes 0 -OutputPathValue ''
            continue
        }

        $decoded = Get-DecodedSeconds -File $file.FullName
        if ($null -eq $decoded -or $decoded -le 0) {
            Write-Host "  FAILED  解码不出时长（文件可能整体损坏）"
            Add-Row -File $file -Status 'FAILED' -Reason ('全解码取不到时长' + $trackNote) -Codec $info.Codec -DurationSeconds 0 -Kbps 0 -Parts 0 -OutputBytes 0 -OutputPathValue ''
            $failed++
            continue
        }

        $plan = Get-UploadPlan -DurationSeconds $decoded -MaxBytes $script:MaxBytes `
            -CeilingKbps $BitrateKbps -FloorKbps $MinBitrateKbps -SplitMode $SplitMode

        if (-not $plan.Feasible) {
            Write-Host ("  FAILED  {0}" -f $plan.Reason)
            Add-Row -File $file -Status 'FAILED' -Reason ($plan.Reason + $trackNote) -Codec $info.Codec -DurationSeconds $decoded -Kbps $plan.Kbps -Parts 0 -OutputBytes 0 -OutputPathValue ''
            $failed++
            continue
        }

        $base = [IO.Path]::GetFileNameWithoutExtension($file.Name)
        $suffix = ("upload{0}k" -f $plan.Kbps)
        $destDir = $OutputPath
        if ($plan.Mode -eq 'split') {
            $destPaths = @()
            for ($i = 1; $i -le $plan.Parts; $i++) {
                $destPaths += (Join-Path $destDir ("{0}.{1}.p{2}.mp3" -f $base, $suffix, $i.ToString('00')))
            }
        }
        else {
            $destPaths = @(Join-Path $destDir ("{0}.{1}.mp3" -f $base, $suffix))
        }

        $existing = @($destPaths | Where-Object { Test-Path -LiteralPath $_ })
        if ($existing.Count -gt 0 -and -not $Force) {
            Write-Host ("  SKIPPED_EXISTS  {0}" -f (Split-Path -Leaf $existing[0]))
            Add-Row -File $file -Status 'SKIPPED_EXISTS' -Reason ('产物已存在（-Force 重编码）' + $trackNote) -Codec $info.Codec -DurationSeconds $decoded -Kbps $plan.Kbps -Parts $plan.Parts -OutputBytes 0 -OutputPathValue ($existing[0])
            continue
        }

        $durations = [string]::Format([Globalization.CultureInfo]::InvariantCulture, "{0:0.#} 分钟", ($decoded / 60))
        if ($plan.Mode -eq 'split') {
            Write-Host ("  PLANNED  {0}k × {1} 片，每片 {2:0.#} 分钟（原 {3}）" -f $plan.Kbps, $plan.Parts, ($plan.SegmentSeconds / 60), $durations)
        }
        else {
            Write-Host ("  PLANNED  {0}k 单声道（原 {1}）；{2}" -f $plan.Kbps, $durations, $plan.Reason)
        }

        if ($WhatIf) {
            Add-Row -File $file -Status 'PLANNED' -Reason ($plan.Reason + $trackNote) -Codec $info.Codec -DurationSeconds $decoded -Kbps $plan.Kbps -Parts $plan.Parts -OutputBytes 0 -OutputPathValue ($destPaths[0])
            continue
        }

        if (-not (Test-Path -LiteralPath $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
        $tempDir = Join-Path $destDir (".upload-{0}.tmp" -f $script:RunId)
        if (-not (Test-Path -LiteralPath $tempDir)) { New-Item -ItemType Directory -Path $tempDir -Force | Out-Null }

        $srcStamp = Get-Item -LiteralPath $file.FullName -Force
        $tempTarget = if ($plan.Mode -eq 'split') { Join-Path $tempDir 'part%03d.mp3' } else { Join-Path $tempDir 'single.mp3' }
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $enc = Invoke-EncodeAudio -Source $file.FullName -Dest $tempTarget -Kbps $plan.Kbps `
            -PartsCount $plan.Parts -SegmentSeconds $plan.SegmentSeconds
        $sw.Stop()

        $produced = @(Get-ChildItem -LiteralPath $tempDir -File -Filter '*.mp3' | Sort-Object Name)
        $encOk = ($enc.ExitCode -eq 0) -and ($produced.Count -eq $plan.Parts)
        if (-not $encOk) {
            $first = @($enc.StdErr -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
            $reason = ("ffmpeg 退出码 {0}，产物 {1}/{2} 片{3}" -f $enc.ExitCode, $produced.Count, $plan.Parts,
                $(if ($first.Count -gt 0) { "：" + $first[0] } else { "" }))
            Write-Host ("  FAILED  {0}" -f $reason)
            Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
            Add-Row -File $file -Status 'FAILED' -Reason ($reason + $trackNote) -Codec $info.Codec -DurationSeconds $decoded -Kbps $plan.Kbps -Parts $plan.Parts -OutputBytes 0 -OutputPathValue ''
            $failed++
            continue
        }

        # 校验：解码时长对得上才算成功。切片模式下各片累加后再比，容差按片数放宽。
        $verifyNote = ''
        if (-not $NoVerify) {
            $outSeconds = 0.0
            foreach ($part in $produced) {
                $sec = Get-DecodedSeconds -File $part.FullName
                if ($null -eq $sec) { $outSeconds = -1; break }
                $outSeconds += $sec
            }
            $tolerance = $VerifyToleranceSeconds + [math]::Max(0, ($produced.Count - 1)) * 0.5
            if ($outSeconds -lt 0) {
                $verifyNote = '产物无法完整解码'
            }
            elseif ([math]::Abs($outSeconds - $decoded) -gt $tolerance) {
                $verifyNote = ("时长不符：源 {0:0.##}s，产物 {1:0.##}s，容差 {2:0.##}s" -f $decoded, $outSeconds, $tolerance)
            }
            if ($verifyNote) {
                Write-Host ("  FAILED  {0}" -f $verifyNote)
                Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
                Add-Row -File $file -Status 'FAILED' -Reason ($verifyNote + $trackNote) -Codec $info.Codec -DurationSeconds $decoded -Kbps $plan.Kbps -Parts $plan.Parts -OutputBytes 0 -OutputPathValue ''
                $failed++
                continue
            }
        }

        $now = Get-Item -LiteralPath $file.FullName -Force
        if ($now.Length -ne $srcStamp.Length -or $now.LastWriteTimeUtc.Ticks -ne $srcStamp.LastWriteTimeUtc.Ticks) {
            Write-Host "  FAILED  编码期间源文件已变化，不发布"
            Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
            Add-Row -File $file -Status 'FAILED' -Reason ('编码期间源文件已变化' + $trackNote) -Codec $info.Codec -DurationSeconds $decoded -Kbps $plan.Kbps -Parts $plan.Parts -OutputBytes 0 -OutputPathValue ''
            $failed++
            continue
        }

        # 发布：走 Publish-UploadFile（Replace → 备份换位 → 回滚），exFAT/SMB 上也能落盘。
        $totalOut = 0L
        $publishError = ''
        for ($i = 0; $i -lt $produced.Count; $i++) {
            $dest = $destPaths[$i]
            try {
                Publish-UploadFile -Source $produced[$i].FullName -Destination $dest -Overwrite:$Force
            }
            catch {
                $publishError = ("发布第 {0}/{1} 片失败（前 {2} 片已落盘）：{3}" -f ($i + 1), $produced.Count, $i, $_.Exception.Message)
                break
            }
            $totalOut += (Get-Item -LiteralPath $dest).Length
        }
        if ($publishError) {
            Write-Host ("  FAILED  {0}" -f $publishError)
            Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
            Add-Row -File $file -Status 'FAILED' -Reason ($publishError + $trackNote) -Codec $info.Codec -DurationSeconds $decoded -Kbps $plan.Kbps -Parts $plan.Parts -OutputBytes 0 -OutputPathValue ''
            $failed++
            continue
        }
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue

        $secs = [math]::Round($sw.Elapsed.TotalSeconds, 1)
        Write-Host ("  COMPLETED  {0} MB → {1} MB（-{2}%），{3}s" -f `
            [math]::Round($file.Length / 1MB, 2), [math]::Round($totalOut / 1MB, 2),
            [math]::Round((1 - $totalOut / $file.Length) * 100, 1), $secs)
        $completed++
        Add-Row -File $file -Status 'COMPLETED' -Reason ($plan.Reason + $trackNote) -Codec $info.Codec -DurationSeconds $decoded -Kbps $plan.Kbps -Parts $plan.Parts -OutputBytes $totalOut -OutputPathValue ($destPaths[0])
    }
    catch {
        # 兜底：把这条记成 FAILED（含临时目录清理），继续下一个文件。CSV 由后面的报表段统一写。
        $reason = ("处理异常：{0}" -f $_.Exception.Message)
        if ($null -ne $tempDir -and (Test-Path -LiteralPath $tempDir)) {
            Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        Write-Host ("  FAILED  {0}" -f $reason)
        Add-Row -File $file -Status 'FAILED' -Reason $reason -Codec '' -DurationSeconds 0 -Kbps 0 -Parts 0 -OutputBytes 0 -OutputPathValue ''
        $failed++
    }
}

# ---------------------------------------------------------------- 报表
# -WhatIf 是零产物模式：不建目录、不写 CSV，规划结果只走控制台。
if (-not $WhatIf) {
    if (-not (Test-Path -LiteralPath $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
    $reportPath = Join-Path $LogDir ("upload-{0}.csv" -f $stamp)
    $rows | Export-Csv -LiteralPath $reportPath -NoTypeInformation -Encoding UTF8
}
else {
    $reportPath = '（-WhatIf 不写报表）'
}

Write-Host ""
Write-Host ("上传音源压缩完成{0}：{1} 个候选，报表 {2}" -f $(if ($WhatIf) { '（计划模式）' } else { '' }), $rows.Count, $reportPath)
$byStatus = @{}
foreach ($row in $rows) {
    if ($byStatus.ContainsKey($row.Status)) { $byStatus[$row.Status] = $byStatus[$row.Status] + 1 }
    else { $byStatus[$row.Status] = 1 }
}
foreach ($key in ($byStatus.Keys | Sort-Object)) { Write-Host ("  {0} × {1}" -f $key, $byStatus[$key]) }
if (-not $WhatIf -and $completed -gt 0) {
    $srcTotal = [long]0; $outTotal = [long]0
    foreach ($row in $rows) {
        if ($row.Status -eq 'COMPLETED') { $srcTotal += $row.SourceBytes; $outTotal += $row.OutputBytes }
    }
    Write-Host ("  合计 {0} MB → {1} MB" -f [math]::Round($srcTotal / 1MB, 2), [math]::Round($outTotal / 1MB, 2))
}

if ($failed -gt 0 -and $ExitWithCode) { exit 1 }
exit 0
