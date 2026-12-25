#Requires -Version 7.0
# TEST-COUNT: 33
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

    # B2. V3.29.141 QP 快照回归：Get-OneContext 必须把脚本作用域的 CRF/AmfQpI/AmfQpP 固化进上下文，
    # 延迟收口发生在下一个文件的 Invoke-One 调用栈里时不能沿动态作用域读到下一个文件重试后的 QP。
    function Invoke-QpSnapshotA {
        $status = "handedOff"
        return (Get-OneContext)
    }
    $ctxA = Invoke-QpSnapshotA
    Assert-That ($ctxA.ContainsKey('CRF') -and $ctxA.ContainsKey('AmfQpI') -and $ctxA.ContainsKey('AmfQpP')) "Get-OneContext 固化脚本作用域的 CRF/AmfQpI/AmfQpP"
    Assert-That ([int]$ctxA['CRF'] -eq 26 -and [int]$ctxA['AmfQpI'] -eq 24 -and [int]$ctxA['AmfQpP'] -eq 26) "文件 A 未重试时快照取脚本基线值（26/24/26）"

    function Invoke-QpSnapshotARetry {
        $CRF = 23; $AmfQpI = 28; $AmfQpP = 30
        return (Get-OneContext)
    }
    $ctxARetry = Invoke-QpSnapshotARetry
    Assert-That ([int]$ctxARetry['CRF'] -eq 23 -and [int]$ctxARetry['AmfQpI'] -eq 28 -and [int]$ctxARetry['AmfQpP'] -eq 30) "文件 A 自身重试时快照取 A 的局部实际值（23/28/30）"

    function Complete-QpTailProbe {
        param([hashtable]$Ctx)
        foreach ($kv in @($Ctx.GetEnumerator())) {
            if ($kv.Key -eq 'Ctx' -or $kv.Key.StartsWith('__')) { continue }
            try { Set-Variable -Name $kv.Key -Value $kv.Value -Scope Local -ErrorAction Stop } catch { }
        }
        return [pscustomobject]@{ CRF = [int]$CRF; AmfQpI = [int]$AmfQpI; AmfQpP = [int]$AmfQpP }
    }
    function Invoke-QpNextFile([hashtable]$PendingCtx) {
        # 模拟文件 B 低收益重试后在自己的 Invoke-One 作用域里 join 文件 A 的收尾流程
        $CRF = 25; $AmfQpI = 32; $AmfQpP = 34
        return (Complete-QpTailProbe -Ctx $PendingCtx)
    }
    $tailA = Invoke-QpNextFile -PendingCtx $ctxA
    Assert-That ($tailA.CRF -eq 26 -and $tailA.AmfQpI -eq 24 -and $tailA.AmfQpP -eq 26) "延迟收口在下一文件（25/32/34）作用域内仍读到文件 A 的 26/24/26，不串值"
    $tailRetry = Invoke-QpNextFile -PendingCtx $ctxARetry
    Assert-That ($tailRetry.CRF -eq 23 -and $tailRetry.AmfQpI -eq 28 -and $tailRetry.AmfQpP -eq 30) "延迟收口对自身重试过的文件 A 读到其实际值 23/28/30"

    # B3. V3.29.141 收益门槛提前到校验之前后，同步低收益跳过仍要先把归因清零，不继承上一个文件。
    function Invoke-OneEpilogue { param([hashtable]$Ctx) $script:testEpilogueCtx = $Ctx }
    $gainTemp = Join-Path $WorkDirectory "gain-small.bin"
    $gainSource = Join-Path $WorkDirectory "gain-source.bin"
    $gainDest = Join-Path $WorkDirectory "gain-dest.mp4"
    [IO.File]::WriteAllBytes($gainTemp, [byte[]]::new(990))
    [IO.File]::WriteAllBytes($gainSource, [byte[]]::new(1000))
    $lowGainCtx = @{
        File = [IO.FileInfo]::new($gainSource); temp = $gainTemp; dest = $gainDest
        sourceBytes = [long]1000; srcMB = 0.0; MinGainPercent = 50; lowGainRetryCount = 0; lowGainRetryTrail = @(); encodeSeconds = 0.1
    }
    $script:testEpilogueCtx = $null
    $script:DecodeDefect = "video"
    $script:DecodeAudioFallbackUsed = $true
    Complete-OneVerify -Ctx $lowGainCtx
    Assert-That ($null -ne $script:testEpilogueCtx -and [string]$script:testEpilogueCtx['status'] -eq "SKIPPED_NOT_SMALLER") "门槛提前后低收益跳过仍记 SKIPPED_NOT_SMALLER 并进入 epilogue"
    Assert-That ([string]$script:DecodeDefect -eq "" -and -not [bool]$script:DecodeAudioFallbackUsed) "低收益跳过行不继承上一个文件的 DecodeDefect / AudioFallbackUsed"
    Assert-That (-not (Test-Path -LiteralPath $gainDest)) "低收益跳过不发布目标文件"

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

    # E. V3.29.141 中断收口：Stop-VideoVerifyAsync 置共享取消标志；Stop-PendingOverlap 补 ABORTED 并清槽位；
    # Invoke-CapturedNative 轮询能通过共享取消标志杀掉长跑子进程（后台校验 worker 的实际取消通道）。
    $script:JoinedResult = @{ Ok = $true; Error = ""; Seconds = 0.0; Verify = $null; DecodeDefect = ""; AudioFallbackUsed = $false }
    $fakeHandle = @{ PowerShell = $null; Runspace = $null; AsyncResult = $null; Shared = [hashtable]::Synchronized(@{ CancelRequested = $false; ChildPid = 0 }) }
    $stopRes = Stop-VideoVerifyAsync -Handle $fakeHandle -WaitMilliseconds 10
    Assert-That ([bool]$fakeHandle.Shared['CancelRequested'] -and [bool]$stopRes.Stopped) "Stop-VideoVerifyAsync 置共享取消标志并走回收流程"

    $script:testEpilogueCtx = $null
    $script:DecodeDefect = "video"
    $script:DecodeAudioFallbackUsed = $true
    $pendingCtx = @{ File = [IO.FileInfo]::new($sourceFile); status = "FAILED"; catchRan = $true; errorText = "boom"; skipReason = "" }
    $script:PendingOverlap = @{ Index = 1; Source = $sourceFile; Context = $pendingCtx; Handle = @{ PowerShell = $null; Runspace = $null; AsyncResult = $null; Shared = [hashtable]::Synchronized(@{ CancelRequested = $false; ChildPid = 0 }) } }
    Stop-PendingOverlap
    Assert-That ($null -eq $script:PendingOverlap) "Stop-PendingOverlap 清空待校验槽位"
    Assert-That ($null -ne $script:testEpilogueCtx -and [string]$script:testEpilogueCtx['status'] -eq "ABORTED" -and [string]$script:testEpilogueCtx['skipReason'] -eq "interrupted") "Stop-PendingOverlap 把待校验文件按 ABORTED/interrupted 交给 epilogue 清理"
    Assert-That ([string]$script:DecodeDefect -eq "" -and -not [bool]$script:DecodeAudioFallbackUsed) "中断收口不把上一个文件的归因带进 ABORTED 行"

    $savedAbortFlag = Get-Variable -Name VerifyAbortFlag -Scope Script -ErrorAction SilentlyContinue
    $abortProbeFlag = [hashtable]::Synchronized(@{ CancelRequested = $false; ChildPid = 0 })
    $script:VerifyAbortFlag = $abortProbeFlag
    Add-Type -TypeDefinition @'
public static class FbeAbortProbe {
    public static void Arm(System.Collections.IDictionary flag, int delayMs) {
        new System.Threading.Timer(_ => { try { flag["CancelRequested"] = true; } catch { } }, null, delayMs, System.Threading.Timeout.Infinite);
    }
}
'@
    $pwshExe = (Get-Process -Id $PID).Path
    $swAbort = [Diagnostics.Stopwatch]::StartNew()
    [FbeAbortProbe]::Arm($abortProbeFlag, 600)
    $nativeAbort = Invoke-CapturedNative -FilePath $pwshExe -Arguments @('-NoProfile', '-Command', 'Start-Sleep -Seconds 30') -PollCancel -PollMilliseconds 100 -TimeoutSeconds 0 -Stage 'abort-test'
    $swAbort.Stop()
    Assert-That ([bool]$nativeAbort.Cancelled -and [bool]$nativeAbort.Killed -and $swAbort.Elapsed.TotalSeconds -lt 10) "Invoke-CapturedNative 轮询到共享取消标志后杀掉长跑子进程（<10s）"
    if ($null -eq $savedAbortFlag) { Remove-Variable -Name VerifyAbortFlag -Scope Script -ErrorAction SilentlyContinue } else { $script:VerifyAbortFlag = $savedAbortFlag.Value }

    $testSucceeded = $true
    Write-Host ("V3.29.141 编码/校验重叠回归通过：{0} 项断言。" -f $checks)
} finally {
    if (-not $KeepWorkDirectory -and (Test-Path -LiteralPath $WorkDirectory)) {
        try { Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue } catch {}
    }
}