#Requires -Version 7.0
# TEST-COUNT: 47
# 视频侧最小收益门槛（-MinGainPercent）回归。
#
# 造两个源：一个已经被压到很小（再压必变大），一个高码率（再压明显变小）。要验证的四件事：
#   1) 显式 MinGainPercent=0 时关闭门槛——产物变大也照常发布，只留 output-larger-than-source 告警；
#   2) 门槛 3 时变大/几乎不省的产物被判 SKIPPED_NOT_SMALLER，不发布、不写清单、临时文件清掉；
#   3) 事件 file-skipped-low-gain 带 gainPercent/minGainPercent，可被 Search-Logs 捞到；
#   4) summary 里 lowGainSkipCount 计数正确（否则"为什么这批没变小"没有答案）。
#
# 用真实的 Compress-Video.ps1 跑，不用桩：这条规则的价值就在于它和发布路径的前后顺序。

[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-mingain-test-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
    [switch]$KeepWorkDirectory
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$compress = Join-Path $PSScriptRoot "Compress-Video.ps1"
if (-not (Test-Path -LiteralPath $compress -PathType Leaf)) { throw "找不到主程序：$compress" }

if (Test-Path -LiteralPath $WorkDirectory) {
    if (@(Get-ChildItem -LiteralPath $WorkDirectory -Force).Count -gt 0) { throw "测试目录必须为空：$WorkDirectory" }
} else {
    New-Item -ItemType Directory -Force -Path $WorkDirectory | Out-Null
}
$WorkDirectory = (Resolve-Path -LiteralPath $WorkDirectory).Path
$sourceDir = Join-Path $WorkDirectory "source"
New-Item -ItemType Directory -Force -Path $sourceDir | Out-Null

$assertions = 0
function Assert-That([bool]$Condition, [string]$Message) {
    $script:assertions++
    if (-not $Condition) { throw "断言失败：$Message" }
    Write-Host "PASS $Message"
}

# 6 秒 720p。窄源（CRF 34）用于"再压会变大"；宽源（CRF 4）用于"再压明显变小"。
$narrow = Join-Path $sourceDir "narrow.mp4"
$rich = Join-Path $sourceDir "rich.mp4"
& $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i "testsrc2=size=1280x720:rate=25:duration=6" -f lavfi -i "sine=frequency=440:duration=6" -c:v libx264 -preset veryfast -crf 34 -pix_fmt yuv420p -c:a aac -b:a 96k $narrow
& $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i "testsrc2=size=1280x720:rate=25:duration=6" -f lavfi -i "sine=frequency=440:duration=6" -c:v libx264 -preset veryfast -crf 4 -pix_fmt yuv420p -c:a aac -b:a 192k $rich
$narrowBytes = (Get-Item -LiteralPath $narrow).Length
$richBytes = (Get-Item -LiteralPath $rich).Length
Assert-That ($narrowBytes -gt 0 -and $richBytes -gt $narrowBytes) "样片生成（窄源 $narrowBytes B，宽源 $richBytes B）"

function Invoke-Batch([string]$InputPath, [string]$OutputDir, [hashtable]$Extra) {
    $params = @{ InputPath = $InputPath; OutputPath = $OutputDir; LogDirectory = (Join-Path $OutputDir "_logs"); Profile = "live"; Preset = "veryfast"; NoProgress = $true; Encoder = "x265"; EstimateSampleSeconds = 0; MinGainPercent = 0 }
    foreach ($k in $Extra.Keys) { $params[$k] = $Extra[$k] }
    $summary = & $compress @params | Where-Object { $null -ne $_ -and $_.PSObject.Properties["kind"] -and $_.kind -eq "batch-summary" } | Select-Object -Last 1
    $row = (Import-Csv -LiteralPath $summary.report) | Select-Object -Last 1
    return [pscustomobject]@{ Summary = $summary; Row = $row; Report = $summary.report; OutputDir = $OutputDir }
}

$testSucceeded = $false
try {
    # ---- 1. 显式关闭门槛：变大也发布（供兼容性路径验证） ----
    $case1 = Invoke-Batch $narrow (Join-Path $WorkDirectory "out-off") @{ CRF = 16; MinGainPercent = 0 }
    Assert-That ($case1.Row.Status -eq "SUCCESS") "门槛关闭时变大也发布（状态 $($case1.Row.Status)）"
    $case1Output = @(Get-ChildItem -LiteralPath $case1.OutputDir -Filter "*.hevc.mp4" -Recurse -File)
    Assert-That ($case1Output.Count -eq 1) "门槛关闭时产物已落盘"
    Assert-That ([bool]$case1.Row.LargerThanSource) "门槛关闭时 LargerThanSource 如实为 true"
    $largerEvents = @(Get-ChildItem -LiteralPath (Join-Path $case1.OutputDir "_logs") -Filter "events-*.jsonl" | ForEach-Object { Get-Content -LiteralPath $_.FullName } | Where-Object { $_ -match '"event":"output-larger-than-source"' })
    Assert-That ($largerEvents.Count -ge 1) "门槛关闭时留下 output-larger-than-source 告警"

    # ---- 2. 门槛 3：变大 → SKIPPED_NOT_SMALLER，不发布 ----
    # V3.29.11 起默认会"不达标先更激进重试"，这条用例要验的是门槛本身的丢弃路径，所以显式关掉重试。
    $outDir2 = Join-Path $WorkDirectory "out-gate"
    $case2 = Invoke-Batch $narrow $outDir2 @{ CRF = 16; MinGainPercent = 3; LowGainRetries = 0 }
    Assert-That ($case2.Row.Status -eq "SKIPPED_NOT_SMALLER") "门槛 3 时判 SKIPPED_NOT_SMALLER（实际 $($case2.Row.Status)）"
    Assert-That ([string]::IsNullOrEmpty([string]$case2.Row.Output)) "跳过行不记录 output"
    Assert-That ($case2.Row.SkipReason -like "GAIN_BELOW_THRESHOLD*") "跳过原因写明门槛（$($case2.Row.SkipReason)）"
    $case2Outputs = @(Get-ChildItem -LiteralPath $outDir2 -Filter "*.hevc.mp4" -Recurse -File)
    Assert-That ($case2Outputs.Count -eq 0) "跳过后没有发布任何产物"
    $case2Manifests = @(Get-ChildItem -LiteralPath $outDir2 -Filter "*.ffmpeg-batch.json" -Recurse -File)
    Assert-That ($case2Manifests.Count -eq 0) "跳过后没有写清单（下次运行仍会重试而不是判 SKIPPED_EXISTS）"
    $case2Partial = @(Get-ChildItem -LiteralPath $outDir2 -Filter "*.partial*" -Recurse -File -ErrorAction SilentlyContinue)
    Assert-That ($case2Partial.Count -eq 0) "跳过后临时文件已清理"

    $lowGainEvents = @(Get-ChildItem -LiteralPath (Join-Path $outDir2 "_logs") -Filter "events-*.jsonl" | ForEach-Object { Get-Content -LiteralPath $_.FullName } | Where-Object { $_ -match '"event":"file-skipped-low-gain"' })
    Assert-That ($lowGainEvents.Count -eq 1) "发出一条 file-skipped-low-gain 事件"
    $lowGainPayload = $lowGainEvents[0] | ConvertFrom-Json
    Assert-That ([double]$lowGainPayload.gainPercent -lt 3) "事件里的 gainPercent 低于门槛（$($lowGainPayload.gainPercent)）"
    Assert-That ([int]$lowGainPayload.minGainPercent -eq 3) "事件里的 minGainPercent 为 3"
    Assert-That ([long]$lowGainPayload.outputBytes -gt [long]$lowGainPayload.sourceBytes) "事件记录了实际产物大小（大于源）"

    $case2Summary = Get-Content -LiteralPath $case2.Summary.summaryFile -Raw | ConvertFrom-Json
    Assert-That ([int]$case2Summary.lowGainSkipCount -eq 1) "summary.lowGainSkipCount = 1"
    Assert-That ([int]$case2Summary.minGainPercent -eq 3) "summary.minGainPercent = 3"
    Assert-That ($case2.Summary.exitCode -eq 0) "低收益跳过不算失败（退出码 0）"

    # ---- 3. 门槛 3 但确实变小 → 照常发布 ----
    $case3 = Invoke-Batch $rich (Join-Path $WorkDirectory "out-gain") @{ CRF = 32; MinGainPercent = 3 }
    Assert-That ($case3.Row.Status -eq "SUCCESS") "明显变小时照常发布（状态 $($case3.Row.Status)）"
    Assert-That ([double]$case3.Row.ReductionPercent -ge 3) "收益达到门槛（$($case3.Row.ReductionPercent)%）"

    # ---- 4. 预检看到"预计变大"，但门槛已关闭：只提示，不拦、不跳过 ----
    # 这里是 V3.25.4 修的逻辑漏洞：旧代码拿"预计 -36% < 门槛 0"当低收益，文案还说
    # "仍会经过完整收益校验"，而门槛 0 时真实闸门根本不会生效；配上
    # -SkipIfEstimatedGainBelowThreshold 更会把"变大也发布"变成"变大就跳过"。
    $outDir4 = Join-Path $WorkDirectory "out-preflight-off"
    $case4 = Invoke-Batch $narrow $outDir4 @{ CRF = 16; MinGainPercent = 0; EstimateSampleSeconds = 2 }
    Assert-That ($case4.Row.Status -eq "SUCCESS") "门槛关闭 + 预计变大：照常编码发布（状态 $($case4.Row.Status)）"
    $case4Outputs = @(Get-ChildItem -LiteralPath $outDir4 -Filter "*.hevc.mp4" -Recurse -File)
    Assert-That ($case4Outputs.Count -eq 1) "门槛关闭 + 预计变大：产物已落盘"
    $case4Events = @(Get-ChildItem -LiteralPath (Join-Path $outDir4 "_logs") -Filter "events-*.jsonl" | ForEach-Object { Get-Content -LiteralPath $_.FullName })
    Assert-That (@($case4Events | Where-Object { $_ -match '"event":"preflight-low-gain-risk"' }).Count -eq 0) "门槛关闭时不发 preflight-low-gain-risk（不再说成低于门槛）"
    Assert-That (@($case4Events | Where-Object { $_ -match '"event":"preflight-larger-output-estimate"' }).Count -eq 1) "门槛关闭时改发 preflight-larger-output-estimate 提示"

    # ---- 5. 门槛开着 + -SkipIfEstimatedGainBelowThreshold：预检直接跳过，不产出 ----
    $outDir5 = Join-Path $WorkDirectory "out-preflight-skip"
    $case5 = Invoke-Batch $narrow $outDir5 @{ CRF = 16; MinGainPercent = 3; EstimateSampleSeconds = 2; SkipIfEstimatedGainBelowThreshold = $true }
    Assert-That ($case5.Row.Status -eq "SKIPPED_ESTIMATED_LOW_GAIN") "门槛开启 + 显式要求：预检跳过（状态 $($case5.Row.Status)）"
    Assert-That (@(Get-ChildItem -LiteralPath $outDir5 -Filter "*.hevc.mp4" -Recurse -File).Count -eq 0) "预检跳过时没有产出"

    # ---- 6. V3.29.11：不达标先自动更激进重试（默认 -LowGainRetries 2）----
    # 断言只钉"重试确实发生、临时文件不残留、结果自洽"，不钉"重试一定救得回来"——
    # 合成样片能不能靠 CRF +3 压到门槛以下取决于编码器，不该让回归测试跟着抖。
    $outDir6 = Join-Path $WorkDirectory "out-retry"
    $case6 = Invoke-Batch $narrow $outDir6 @{ CRF = 16; MinGainPercent = 3; LowGainRetries = 2 }
    $case6Events = @(Get-ChildItem -LiteralPath (Join-Path $outDir6 "_logs") -Filter "events-*.jsonl" | ForEach-Object { Get-Content -LiteralPath $_.FullName })
    $retryEvents = @($case6Events | Where-Object { $_ -match '"event":"low-gain-retry"' })
    Assert-That ($retryEvents.Count -ge 1) "不达标时自动更激进重试（low-gain-retry 事件 $($retryEvents.Count) 条）"
    Assert-That (@($case6Events | Where-Object { $_ -match '"event":"low-gain-retry-exhausted"' }).Count -eq 0) "CRF 未到重试上限前不会因为到顶而放弃"
    $case6Leftovers = @(Get-ChildItem -LiteralPath $outDir6 -Filter "*.retry*" -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.FullName -notlike "*_logs*" })
    Assert-That ($case6Leftovers.Count -eq 0) "重试临时文件不残留（_logs 里的重试 stderr 日志是正常产物）"
    if ($case6.Row.Status -eq "SUCCESS") {
        Assert-That ([double]$case6.Row.ReductionPercent -ge 3) "重试救回来时收益达标（$($case6.Row.ReductionPercent)%）"
        Assert-That (@(Get-ChildItem -LiteralPath $outDir6 -Filter "*.hevc.mp4" -Recurse -File).Count -eq 1) "重试救回来时产物已发布"
    } else {
        Assert-That ($case6.Row.Status -eq "SKIPPED_NOT_SMALLER") "重试仍不达标时判 SKIPPED_NOT_SMALLER（实际 $($case6.Row.Status)）"
        Assert-That ([string]$case6.Row.SkipReason -match "retries=") "跳过原因记录了重试次数（$($case6.Row.SkipReason)）"
        Assert-That (@(Get-ChildItem -LiteralPath $outDir6 -Filter "*.hevc.mp4" -Recurse -File).Count -eq 0) "重试仍不达标时不发布"
    }

    # ---- 7. V3.29.12：重试救回来的产物，同参数续跑必须识别为已完成 ----
    # 重试会把 CRF 抬高给 ffmpeg 用，但清单里的 crf / encoderParamHash 记的是"请求值"；记成实际值的话，
    # 续跑会把产物判成 SKIPPED_STALE_EXISTING 并要求 -Overwrite。门槛按宽源在 CRF 16 的实测收益 +3 来定，
    # 让第一遍必然不达标、CRF +3 重试才有机会达标；不钉"一定救得回来"，救不回来就只验跳过路径。
    $base7 = Invoke-Batch $rich (Join-Path $WorkDirectory "out-retry-base") @{ CRF = 16; MinGainPercent = 0; LowGainRetries = 0 }
    $threshold7 = [int][math]::Floor([double]$base7.Row.ReductionPercent) + 3
    $outDir7 = Join-Path $WorkDirectory "out-retry-resume"
    $case7 = Invoke-Batch $rich $outDir7 @{ CRF = 16; MinGainPercent = $threshold7; LowGainRetries = 2 }
    $case7Events = @(Get-ChildItem -LiteralPath (Join-Path $outDir7 "_logs") -Filter "events-*.jsonl" | ForEach-Object { Get-Content -LiteralPath $_.FullName })
    Assert-That (@($case7Events | Where-Object { $_ -match '"event":"low-gain-retry"' }).Count -ge 1) "宽源门槛 $threshold7%：第一遍不达标，触发了重试"
    if ($case7.Row.Status -eq "SUCCESS") {
        $case7Manifest = @(Get-ChildItem -LiteralPath $outDir7 -Filter "*.ffmpeg-batch.json" -Recurse -File | Where-Object { $_.FullName -notlike "*_logs*" })
        Assert-That ($case7Manifest.Count -eq 1) "重试救回来时写了清单"
        $case7Json = Get-Content -LiteralPath $case7Manifest[0].FullName -Raw | ConvertFrom-Json
        Assert-That ([int]$case7Json.crf -eq 16) "清单 crf 记请求值 16（实际 $($case7Json.crf)）"
        Assert-That ([int]$case7Json.effectiveCrf -gt 16 -and [int]$case7Json.lowGainRetriesAdopted -ge 1) "实际生效的 CRF 与采用的重试次数另有字段（effectiveCrf=$($case7Json.effectiveCrf) adopted=$($case7Json.lowGainRetriesAdopted)）"
        $case7Rerun = Invoke-Batch $rich $outDir7 @{ CRF = 16; MinGainPercent = $threshold7; LowGainRetries = 2 }
        Assert-That ($case7Rerun.Row.Status -eq "SKIPPED_EXISTS") "重试产物同参数续跑被识别为已完成（实际 $($case7Rerun.Row.Status)）"
    } else {
        Assert-That ($case7.Row.Status -eq "SKIPPED_NOT_SMALLER") "重试仍不达标时判 SKIPPED_NOT_SMALLER（实际 $($case7.Row.Status)）"
    }

    # ---- 8. V3.29.14：重试途中被取消 ----
    # 取消只会杀掉正在跑的 ffmpeg；以前这段会记成 low-gain-retry-failed，然后照旧跑一遍
    # 按分钟计的完整解码校验，最后记成"跳过（收益不足）"。现在要求：立刻收口、标注 post-retry、
    # 不留临时文件、不发布、result.json 记 cancelled。
    $outDir8 = Join-Path $WorkDirectory "out-cancel-retry"
    $queueDir8 = Join-Path $WorkDirectory "queue-cancel-retry"
    New-Item -ItemType Directory -Force -Path $queueDir8 | Out-Null
    $cancel8 = Join-Path $queueDir8 "job.cancel"
    $result8 = Join-Path $queueDir8 "job.result.json"
    $progress8 = Join-Path $queueDir8 "job.progress.jsonl"
    $logDir8 = Join-Path $outDir8 "_logs"
    $watcher8 = Start-Job -ScriptBlock {
        param($LogDir, $CancelPath)
        $deadline = (Get-Date).AddSeconds(120)
        while ((Get-Date) -lt $deadline) {
            $ev = Get-ChildItem -LiteralPath $LogDir -Filter "events-*.jsonl" -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($ev -and (Select-String -LiteralPath $ev.FullName -Pattern '"event":"low-gain-retry"' -Quiet -ErrorAction SilentlyContinue)) {
                Set-Content -LiteralPath $CancelPath -Value "1"
                return "cancel-created"
            }
            Start-Sleep -Milliseconds 50
        }
        return "timeout"
    } -ArgumentList $logDir8, $cancel8

    $params8 = @{
        InputPath = $rich; OutputPath = $outDir8; LogDirectory = $logDir8; Profile = "live"; Preset = "veryfast"
        NoProgress = $true; Encoder = "x265"; EstimateSampleSeconds = 0; CRF = 16
        MinGainPercent = $threshold7; LowGainRetries = 2
        QueueJobId = "job-cancel"; QueueProgressPath = $progress8; QueueResultPath = $result8; CancelFilePath = $cancel8
    }
    & $compress @params8 2>&1 | Out-Null
    $cancelExit8 = $LASTEXITCODE
    $watch8 = (Receive-Job $watcher8 -Wait) -join ","
    Remove-Job $watcher8 -Force
    $events8 = @(Get-ChildItem -LiteralPath $logDir8 -Filter "events-*.jsonl" | ForEach-Object { Get-Content -LiteralPath $_.FullName })
    $cancelEvents8 = @($events8 | Where-Object { $_ -match '"event":"queue-cancelled"' })
    Assert-That ($watch8 -eq "cancel-created") "取消标志在重试编码期间置位（$watch8）"
    Assert-That ($cancelEvents8.Count -eq 1) "重试中取消写出 queue-cancelled 事件（$($cancelEvents8.Count) 条）"
    if ($cancelEvents8.Count -eq 1) {
        $cancelPayload8 = $cancelEvents8[0] | ConvertFrom-Json
        Assert-That ($cancelPayload8.phase -eq "post-retry") "取消事件标注 phase=post-retry（实际 $($cancelPayload8.phase)）"
    }
    Assert-That (@($events8 | Where-Object { $_ -match '"event":"file-skipped-low-gain"' }).Count -eq 0) "被取消不记成低收益跳过"
    Assert-That (@($events8 | Where-Object { $_ -match '"event":"low-gain-retry-failed"' }).Count -eq 0) "被取消不记成重试失败"
    Assert-That (@(Get-ChildItem -LiteralPath $outDir8 -Filter "*.retry*" -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.FullName -notlike "*_logs*" }).Count -eq 0) "取消后重试临时文件不残留"
    Assert-That (@(Get-ChildItem -LiteralPath $outDir8 -Filter "*.partial*" -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.FullName -notlike "*_logs*" }).Count -eq 0) "取消后未发布的临时产物不残留"
    Assert-That (@(Get-ChildItem -LiteralPath $outDir8 -Filter "*.hevc.mp4" -Recurse -File).Count -eq 0) "取消后没有发布产物"
    Assert-That ($cancelExit8 -eq 90) "队列取消退出码为 90（实际 $cancelExit8）"
    $result8Json = if (Test-Path -LiteralPath $result8) { Get-Content -LiteralPath $result8 -Raw | ConvertFrom-Json } else { $null }
    Assert-That ($null -ne $result8Json -and $result8Json.status -eq "cancelled") "result.json 状态为 cancelled（实际 $($result8Json.status)）"

    $testSucceeded = $true
    Write-Host "视频侧最小收益门槛回归通过：$assertions 项断言（关闭时发布并告警 / 开启时跳过且不发布不写清单 / 事件与 summary 计数一致 / 真变小仍发布 / 预检不越过关闭的门槛 / 不达标自动更激进重试 / 重试中取消立即收口且不留产物）。"
}
finally {
    if ($testSucceeded -and -not $KeepWorkDirectory) {
        Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
    } elseif (-not $testSucceeded) {
        Write-Warning "测试未通过，保留现场：$WorkDirectory"
    }
}
