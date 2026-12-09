#Requires -Version 7.0
# TEST-COUNT: 18
# V3.28.0 QP 迁移宽限回归：电影模式开始携带 AMF QP 22/24，历史产物（旧默认 24/26）必须仍被复用，
# 而手工改成别的 QP 必须仍判 STALE —— 宽限是"这一次迁移专用"，不是通用放宽。
# V3.29.24 起 movie 的 22/24 由引擎自己给（调用方不传 -AmfQpI/-AmfQpP 时生效），本脚本同时钉住
# "直调 -Profile movie 真的产出 22/24"这条以前没有任何测试比对的契约。
[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-qp-grace-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
    [switch]$KeepWorkDirectory
)
Set-StrictMode -Version Latest
$checks = 0
$ErrorActionPreference = "Stop"
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$compress = Join-Path $PSScriptRoot "Compress-Video.ps1"
if (-not (Test-Path -LiteralPath $compress -PathType Leaf)) { throw "找不到主程序：$compress" }
if (Test-Path -LiteralPath $WorkDirectory) {
    $checks++
    if (@(Get-ChildItem -LiteralPath $WorkDirectory -Force).Count -gt 0) { throw "测试目录必须为空：$WorkDirectory" }
} else { New-Item -ItemType Directory -Force -Path $WorkDirectory | Out-Null }
$WorkDirectory = (Resolve-Path -LiteralPath $WorkDirectory).Path
$sourceDir = Join-Path $WorkDirectory "source"
$outDir = Join-Path $WorkDirectory "out"
New-Item -ItemType Directory -Force -Path $sourceDir | Out-Null
$source = Join-Path $sourceDir "qp.mp4"
$dest = Join-Path $outDir "qp.hevc.mp4"
$manifestPath = $dest + ".ffmpeg-batch.json"
$testOk = $false

function Invoke-Encode([hashtable]$Extra) {
    $argv = @{
        InputPath = $source
        OutputPath = $outDir
        LogDirectory = (Join-Path $WorkDirectory "logs")
        Profile = "movie"
        Encoder = "auto"
        CRF = 30
        Preset = "ultrafast"
        MinGainPercent = 0
        EstimateSampleSeconds = 0
        NoProgress = $true
    }
    foreach ($key in $Extra.Keys) { $argv[$key] = $Extra[$key] }
    $summary = & $compress @argv | Where-Object { $null -ne $_ -and $_.PSObject.Properties["kind"] -and $_.kind -eq "batch-summary" } | Select-Object -Last 1
    $checks++
    if (-not $summary) { throw "未返回 batch-summary" }
    return $summary
}

function Get-Row($summary) { return Import-Csv -LiteralPath $summary.report | Select-Object -Last 1 }

try {
    # 高细节源片：CRF 30 + ultrafast 保证第一次一定能产出与源不同的成品。
    & $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i "testsrc2=size=640x360:rate=25:duration=8" -c:v libx264 -preset veryfast -crf 12 -pix_fmt yuv420p $source
    $checks++
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $source)) { throw "无法生成源样片" }

    # [1/6] 显式旧默认 24/26：模拟 V3.29.23 及以前"电影档实际跑 24/26"的历史产物。
    $s1 = Invoke-Encode @{ AmfQpI = 24; AmfQpP = 26 }
    $row1 = Get-Row $s1
    $checks++
    if ($row1.Status -ne "SUCCESS") { throw "首次编码未成功：$($row1.Status) / $($row1.Error)" }
    $checks++
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { throw "缺少 sidecar：$manifestPath" }
    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    # 本脚本不 dot-source 引擎，所以不用引擎里的 Get-ObjectField：属性缺失时退回请求编码器。
    $actualEncoder = [string]$manifest.actualEncoder
    if ([string]::IsNullOrWhiteSpace($actualEncoder)) { $actualEncoder = [string]$manifest.encoder }
    if ($actualEncoder -ne "amf-hevc") {
        Write-Host "SKIP：本次 auto 回退到 $actualEncoder，QP 不进参数指纹，宽限路径不适用。" -ForegroundColor Yellow
        $testOk = $true
        return
    }
    $checks++
    if ([int]$manifest.amfQpI -ne 24 -or [int]$manifest.amfQpP -ne 26) {
        throw "旧默认产物的清单 QP 不是 24/26：$($manifest.amfQpI)/$($manifest.amfQpP)"
    }
    $mtime = (Get-Item -LiteralPath $dest).LastWriteTimeUtc
    Write-Host "PASS     旧默认     显式 24/26 编码成功，清单记录 24/26，实际编码器=$actualEncoder" -ForegroundColor Green

    # [2/6] 电影档引擎默认（V3.29.24 起 movie=22/24，调用方不传 QP）：旧产物必须复用，
    # 且只记一次宽限事件——这正是"直调 -Profile movie 不再跑 24/26、但存量不被整库重压"的契约。
    $s2 = Invoke-Encode @{}
    $row2 = Get-Row $s2
    $checks++
    if ($row2.Status -ne "SKIPPED_EXISTS") { throw "旧 QP 产物未被复用：$($row2.Status) / $($row2.SkipReason)" }
    $checks++
    if ((Get-Item -LiteralPath $dest).LastWriteTimeUtc -ne $mtime) { throw "旧 QP 产物被重写（mtime 变了）" }
    $events = @(Get-Content -LiteralPath $s2.events | ForEach-Object { $_ | ConvertFrom-Json })
    $grace = @($events | Where-Object { $_.event -eq "existing-qp-migration-grace" })
    $checks++
    if ($grace.Count -ne 1) { throw "宽限事件数量不对：$($grace.Count)" }
    Write-Host "PASS     迁移宽限   旧 QP 产物复用为 SKIPPED_EXISTS，mtime 未变，宽限事件 1 条" -ForegroundColor Green

    # [3/6] 手工改成别的 QP（30/32）：宽限不得命中，必须回到 STALE。
    $s3 = Invoke-Encode @{ AmfQpI = 30; AmfQpP = 32 }
    $row3 = Get-Row $s3
    $checks++
    if ($row3.Status -ne "SKIPPED_STALE_EXISTING") { throw "非迁移目标的 QP 被误放行：$($row3.Status)" }
    $checks++
    if ([string]$row3.SkipReason -ne "SOURCE_OR_ENCODING_SETTINGS_CHANGED") { throw "STALE 原因不符：$($row3.SkipReason)" }
    $checks++
    if ((Get-Item -LiteralPath $dest).LastWriteTimeUtc -ne $mtime) { throw "判 STALE 时仍改动了产物" }
    Write-Host "PASS     宽限边界   30/32 判 SKIPPED_STALE_EXISTING，不误放行" -ForegroundColor Green

    # [4/6] 电影档引擎默认必须真的改变产物：-Overwrite 以 profile movie（不传 QP）重压，
    # 清单应记 22/24。复审指出"没有任何测试比对产物 QP"，这条补上那个缺口。
    $s4 = Invoke-Encode @{ Overwrite = $true }
    $row4 = Get-Row $s4
    $checks++
    if ($row4.Status -ne "SUCCESS") { throw "默认 QP 重压未成功：$($row4.Status) / $($row4.Error)" }
    $manifest4 = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    $checks++
    if ([int]$manifest4.amfQpI -ne 22 -or [int]$manifest4.amfQpP -ne 24) {
        throw "profile movie 默认 QP 没有落到 22/24：$($manifest4.amfQpI)/$($manifest4.amfQpP)"
    }
    Write-Host "PASS     电影默认   不传 QP 的 movie 产物清单记录 22/24" -ForegroundColor Green

    # [5/6] 复审 D-112：AMF 库上改 -Preset/-CRF 不该整批重压。这两者对 AMF CQP 码流无影响，
    # 以前却无条件进续跑等值比较，改一次就 SKIPPED_STALE_EXISTING 重压一遍、产出逐字节无差别。
    # 现在只比该编码器真正吃得下的键：必须复用（mtime 不变），并留一条 existing-amf-knob-reuse。
    $mtime5 = (Get-Item -LiteralPath $dest).LastWriteTimeUtc
    $s5 = Invoke-Encode @{ Preset = "slow"; CRF = 32 }
    $row5 = Get-Row $s5
    $checks++
    if ($row5.Status -ne "SKIPPED_EXISTS") { throw "AMF 产物因 -Preset/-CRF 被重压：$($row5.Status) / $($row5.SkipReason)" }
    $checks++
    if ((Get-Item -LiteralPath $dest).LastWriteTimeUtc -ne $mtime5) { throw "改 -Preset/-CRF 后 AMF 产物被重写（mtime 变了）" }
    $events5 = @(Get-Content -LiteralPath $s5.events | ForEach-Object { $_ | ConvertFrom-Json })
    $knob = @($events5 | Where-Object { $_.event -eq "existing-amf-knob-reuse" })
    $checks++
    if ($knob.Count -ne 1) { throw "AMF 键忽略事件数量不对：$($knob.Count)" }
    Write-Host "PASS     AMF 键忽略 改 -Preset/-CRF 仍复用为 SKIPPED_EXISTS，mtime 未变，说明事件 1 条" -ForegroundColor Green

    # [6/6] 复审"零覆盖"第 2 条：QP 到底有没有改变产物，以前只到清单字段与源码正则。
    # 这里真压一遍高 QP（40/42）并与刚产出的 22/24 比字节：QP 是量化步长，差 18 档还压不出
    # 体积差就说明参数根本没进编码器（这正是复审怀疑的那类"清单写了、码流没动"）。
    $sizeMid = [long](Get-Item -LiteralPath $dest).Length
    $s6 = Invoke-Encode @{ AmfQpI = 40; AmfQpP = 42; Overwrite = $true }
    $row6 = Get-Row $s6
    $checks++
    if ($row6.Status -ne "SUCCESS") { throw "高 QP 重压未成功：$($row6.Status) / $($row6.Error)" }
    $manifest6 = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    $checks++
    if ([int]$manifest6.amfQpI -ne 40 -or [int]$manifest6.amfQpP -ne 42) {
        throw "高 QP 产物清单没有记录 40/42：$($manifest6.amfQpI)/$($manifest6.amfQpP)"
    }
    $sizeHigh = [long](Get-Item -LiteralPath $dest).Length
    # 门槛取 0.75：QP 22→40 步长翻了三倍多，实测体积通常掉到一半以下，留足余量给内容差异。
    $checks++
    if ($sizeHigh -ge [long]($sizeMid * 0.75)) {
        throw ("QP 从 22/24 调到 40/42 后体积几乎没变：{0} → {1} 字节（比 {2:P0}），参数可能没进码流" -f $sizeMid, $sizeHigh, ([double]$sizeHigh / [double]$sizeMid))
    }
    Write-Host ("PASS     QP 产物级 22/24={0} 40/42={1}（{2:P0}），参数真的进了码流" -f $sizeMid, $sizeHigh, ([double]$sizeHigh / [double]$sizeMid)) -ForegroundColor Green

    $testOk = $true
    Write-Host "QP 迁移宽限回归通过：旧默认产物复用、新 QP 不重压、非迁移目标仍判 stale、movie 默认落到 22/24、AMF 无关键不触发重压、QP 真的改变产物。" -ForegroundColor Green
    Write-Host "现场：$WorkDirectory"
}
finally {
    if ($testOk -and -not $KeepWorkDirectory) { Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue }
    elseif (-not $testOk) { Write-Warning "测试失败，保留现场：$WorkDirectory" }
}

Write-Host ("断言数：{0}" -f $checks)
