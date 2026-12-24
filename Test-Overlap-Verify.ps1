#Requires -Version 7.0
# TEST-COUNT: 20
<#
.SYNOPSIS
    V3.29.134 编码/校验重叠流水线回归：异步 runspace 校验、日志/事件回放、待校验槽位收口与静态接线。
#>
[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-overlap-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
    [switch]$KeepWorkDirectory
)

Set-StrictMode -Version Latest
$checks = 0
$ErrorActionPreference = "Stop"
function Assert-That([bool]$Condition, [string]$Message) {
    $script:checks++
    if (-not $Condition) { throw "断言失败：$Message" }
    Write-Host "PASS $Message"
}

$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$ffprobe = (Get-Command ffprobe -ErrorAction Stop).Source
$repo = $PSScriptRoot
if (Test-Path -LiteralPath $WorkDirectory) {
    if (@(Get-ChildItem -LiteralPath $WorkDirectory -Force).Count -gt 0) { throw "测试目录必须为空：$WorkDirectory" }
} else {
    New-Item -ItemType Directory -Force -Path $WorkDirectory | Out-Null
}
$WorkDirectory = (Resolve-Path -LiteralPath $WorkDirectory).Path
$testSucceeded = $false

try {
    . (Join-Path $repo "lib\Fbe.Common.ps1")
    foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $repo "lib\video") -Filter "*.ps1" -File | Sort-Object Name)) { . $f.FullName }

    # 与入口同名的脚本级状态：异步 worker 会把它们从当前脚本作用域带过去。
    $script:FFmpeg = $ffmpeg
    $script:FFprobe = $ffprobe
    $script:ProbeTimeoutSeconds = 120
    $script:VerifyTimeoutSeconds = 60
    $script:VerifyThreads = 1
    $script:FfmpegLogDir = $WorkDirectory
    $script:UseAnsi = $false
    $script:SuppressLogConsole = $false
    $script:LogFile = Join-Path $WorkDirectory "main.log"
    $script:EventsFile = Join-Path $WorkDirectory "main.jsonl"
    $script:RunId = "overlap-test"
    $script:QueueActive = $false
    $script:QueueProgressOk = $false
    $script:QueueCancelRequested = $false
    $script:EstimatedEncodeSecondsTotal = 0.0
    $script:VerifySecondsTotal = 0.0
    $script:ToneColor = @{ ok = "92"; warn = "93"; decision = "96" }
    $Profile = "live"
    $Encoder = "x265"
    $OutputMode = "external"
    $AmfQuality = "balanced"
    $AmfQpI = 24
    $AmfQpP = 26
    $InterlacePolicy = "auto"
    $EstimateSampleSeconds = 0
    $SkipIfEstimatedGainBelowThreshold = $false
    $CRF = 26
    $Preset = "ultrafast"

    $tempVideo = Join-Path $WorkDirectory "temp.mp4"
    $sourceFile = Join-Path $WorkDirectory "source.mp4"
    [IO.File]::WriteAllBytes($sourceFile, [byte[]](1..64))
    & $ffmpeg -hide_banner -loglevel error -y -f lavfi -i "testsrc2=size=320x180:rate=25:duration=1" -c:v libx265 -preset ultrafast -x265-params "log-level=error" -pix_fmt yuv420p -color_range tv -an $tempVideo
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $tempVideo)) { throw "生成测试 HEVC 临时产物失败" }

    $goodVerifyParams = @{
        File = [IO.FileInfo]::new($sourceFile); Temp = $tempVideo
        OutputWidth = 320; OutputHeight = 180; OutputProfile = "main"; BitDepth = 8; Encoder = "x265"
        SourceColorRange = "tv"; Primaries = ""; Transfer = ""; ColorSpace = ""; TransferTagDropped = $false
        Duration = 1.0; Fps = 25.0; AudioCount = 0; SubtitleCount = 0
        ExpectThumbnail = $false; ThumbnailMaxEdge = 640; ThumbnailRequireAspect = $false; ThumbnailSource = "none"
        NoDecodeVerify = $false; VerifyTimeoutSeconds = 30; VerifyThreads = 1; NoProgress = $true
        Index = 1; Total = 2; Base = "overlap-test"
    }

    # A. 异步校验成功：独立 runspace 用同一 Test-OutputMatchesPlan 跑完整解码，日志/事件在 join 时回写主文件。
    $handle = Start-VideoVerifyAsync -VerifyParams $goodVerifyParams
    $joined = Wait-VideoVerifyAsync -Handle $handle
    Assert-That ($joined.Ok -and $null -ne $joined.Verify) ("异步校验成功返回 Ok 与 Verify 结果")
    Assert-That ([string]$joined.Verify.Video[0].codec_name -eq "hevc") "异步校验结果保留输出流信息（hevc）"
    Assert-That ($joined.Seconds -gt 0) "异步校验返回耗时（Seconds > 0）"
    $mainLog = if (Test-Path -LiteralPath $script:LogFile) { Get-Content -LiteralPath $script:LogFile -Raw } else { "" }
    Assert-That ($mainLog -match "完整视频/音频解码回归检查通过" -and $mainLog -match "执行完整视频/音频解码回归检查") "异步校验日志按顺序回放到主日志（start 在 success 前）"
    $mainEvents = if (Test-Path -LiteralPath $script:EventsFile) { Get-Content -LiteralPath $script:EventsFile -Raw } else { "" }
    Assert-That ($mainEvents -match '"event":"decode-verify-success"') "异步校验事件回放到主 events.jsonl"
    $leftoverA = @(Get-ChildItem -LiteralPath $WorkDirectory -Filter "verify-async-*" -Force)
    Assert-That ($leftoverA.Count -eq 0) "异步校验完成后清理临时日志/事件文件"

    # B. 异步校验失败：异常走 Ok=false + Error，主线程可按普通 FAILED 路径处理，且不残留临时文件。
    $badParams = @{} + $goodVerifyParams
    $badParams.Temp = Join-Path $WorkDirectory "missing-temp.mp4"
    $badHandle = Start-VideoVerifyAsync -VerifyParams $badParams
    $badJoined = Wait-VideoVerifyAsync -Handle $badHandle
    Assert-That (-not $badJoined.Ok) "异步校验失败返回 Ok=false"
    Assert-That (-not [string]::IsNullOrWhiteSpace([string]$badJoined.Error)) "异步校验失败带回错误消息"
    $leftoverB = @(Get-ChildItem -LiteralPath $WorkDirectory -Filter "verify-async-*" -Force)
    Assert-That ($leftoverB.Count -eq 0) "异步校验失败后同样清理临时日志/事件文件"

    # C. 单待校验槽位收口：注入结果/错误与清理 PendingOverlap。
    $script:CapturedCtx = $null
    $script:JoinedResult = @{
        Ok = $true; Error = ""; Seconds = 1.25
        Verify = [pscustomobject]@{ Probe = $null; Video = $null; Duration = 1.0; AudioCount = 0; SubtitleCount = 0; VideoStreamCount = 1 }
        DecodeDefect = "none"; AudioFallbackUsed = $true
    }
    function Wait-VideoVerifyAsync { param([hashtable]$Handle) return $script:JoinedResult }
    function Complete-OneVerify { param([hashtable]$Ctx) $script:CapturedCtx = $Ctx }
    function Write-Log { param([Parameter(ValueFromRemainingArguments = $true)]$Rest) }

    $script:PendingOverlap = @{ Index = 1; Source = $sourceFile; Context = @{ File = [IO.FileInfo]::new($sourceFile) }; Handle = @{ Fake = $true } }
    Complete-PendingOverlap
    Assert-That ($null -ne $script:CapturedCtx -and $null -ne $script:CapturedCtx["__OverlapVerifyResult"]) "Complete-PendingOverlap 把异步 Verify 结果注入上下文"
    Assert-That ($null -ne $script:CapturedCtx -and [double]$script:CapturedCtx["__OverlapVerifySeconds"] -eq 1.25) "Complete-PendingOverlap 注入校验耗时"
    Assert-That ($null -ne $script:CapturedCtx -and [string]$script:CapturedCtx["__OverlapDecodeDefect"] -eq "none" -and [bool]$script:CapturedCtx["__OverlapAudioFallbackUsed"]) "Complete-PendingOverlap 注入解码缺陷与音频兜底标记"
    Assert-That ($null -eq $script:PendingOverlap) "Complete-PendingOverlap 收口后清空待校验槽位"

    $script:CapturedCtx = $null
    $script:JoinedResult = @{ Ok = $false; Error = "模拟后台校验抛错"; Seconds = 0.0; Verify = $null; DecodeDefect = ""; AudioFallbackUsed = $false }
    $script:PendingOverlap = @{ Index = 2; Source = $sourceFile; Context = @{ File = [IO.FileInfo]::new($sourceFile) }; Handle = @{ Fake = $true } }
    Complete-PendingOverlap
    Assert-That ($null -ne $script:CapturedCtx -and [string]$script:CapturedCtx["__OverlapVerifyError"] -eq "模拟后台校验抛错") "异步校验失败时注入 __OverlapVerifyError 交给 Complete-OneVerify 记 FAILED"
    Assert-That ($null -eq $script:PendingOverlap) "异步校验失败后同样清空待校验槽位"

    $script:CapturedCtx = "sentinel"
    Complete-PendingOverlap
    Assert-That ($script:CapturedCtx -eq "sentinel") "没有待校验槽位时 Complete-PendingOverlap 是空操作"

    # D. 静态接线：默认关闭、只在 AMF 完整解码且非末文件时 defer、入口主循环收口、后台控制台静默。
    $entryText = Get-Content -LiteralPath (Join-Path $repo "Compress-Video.ps1") -Raw
    $runnerText = Get-Content -LiteralPath (Join-Path $repo "lib\video\VideoRunner.ps1") -Raw
    $verifyText = Get-Content -LiteralPath (Join-Path $repo "lib\video\VideoVerify.ps1") -Raw
    $logText = Get-Content -LiteralPath (Join-Path $repo "lib\video\VideoLog.ps1") -Raw
    $gateOk = $entryText -match '\[switch\]\$OverlapVerify' -and $entryText -match '\$script:OverlapVerifyRequested\s*=\s*\[bool\]\$OverlapVerify' -and $entryText -match '\$script:PendingOverlap\s*=\s*\$null'
    Assert-That $gateOk "入口定义 -OverlapVerify 并初始化重叠/槽位状态（默认关闭）"
    $deferGateOk = $runnerText -match '\$canOverlapVerify\s*=\s*\$script:OverlapVerifyRequested\s*-and\s*\$actualEncoder\s*-eq\s*"amf-hevc"\s*-and\s*-not\s*\$NoDecodeVerify\s*-and\s*\$Index\s*-lt\s*\$Total'
    Assert-That $deferGateOk "Invoke-One 只在显式开关 + amf-hevc + 完整解码 + 非末文件时走异步校验"
    $drainOk = $runnerText -match 'Complete-PendingOverlap' -and $entryText -match 'PendingOverlap\.Index -ne \(\$i \+ 1\)' -and $entryText -match 'if \(\$null -ne \$script:PendingOverlap\) \{ Complete-PendingOverlap \}'
    Assert-That $drainOk "待校验槽位在下一文件 defer 前/提前返回路径/循环结束前均会收口"
    $quietOk = $logText -match 'if \(-not \$suppressLogConsole\)' -and $verifyText -match '\$script:SuppressLogConsole = \$true' -and $runnerText -match 'System\.Management\.Automation\.ScopedItemOptions'
    Assert-That $quietOk "后台校验抑制控制台日志，且上下文/worker 跳过只读与 AllScope 自动变量"

    $testSucceeded = $true
    Write-Host ("V3.29.134 编码/校验重叠回归通过：{0} 项断言。" -f $checks)
} finally {
    if (-not $KeepWorkDirectory -and (Test-Path -LiteralPath $WorkDirectory)) {
        try { Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue } catch {}
    }
}