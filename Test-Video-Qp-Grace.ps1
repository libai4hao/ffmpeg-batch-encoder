#Requires -Version 7.0
# V3.28.0 QP 迁移宽限回归：电影模式开始携带 AMF QP 22/24，历史产物（旧默认 24/26）必须仍被复用，
# 而手工改成别的 QP 必须仍判 STALE —— 宽限是"这一次迁移专用"，不是通用放宽。
[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-qp-grace-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
    [switch]$KeepWorkDirectory
)
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$compress = Join-Path $PSScriptRoot "Compress-Video.ps1"
if (-not (Test-Path -LiteralPath $compress -PathType Leaf)) { throw "找不到主程序：$compress" }
if (Test-Path -LiteralPath $WorkDirectory) {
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
    if (-not $summary) { throw "未返回 batch-summary" }
    return $summary
}

function Get-Row($summary) { return Import-Csv -LiteralPath $summary.report | Select-Object -Last 1 }

try {
    # 高细节源片：CRF 30 + ultrafast 保证第一次一定能产出与源不同的成品。
    & $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i "testsrc2=size=640x360:rate=25:duration=8" -c:v libx264 -preset veryfast -crf 12 -pix_fmt yuv420p $source
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $source)) { throw "无法生成源样片" }

    # [1/3] 旧默认：不传 QP，产物清单里记的是 24/26。
    $s1 = Invoke-Encode @{}
    $row1 = Get-Row $s1
    if ($row1.Status -ne "SUCCESS") { throw "首次编码未成功：$($row1.Status) / $($row1.Error)" }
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
    $mtime = (Get-Item -LiteralPath $dest).LastWriteTimeUtc
    Write-Host "PASS     旧默认     首次编码成功且清单记录实际编码器=$actualEncoder" -ForegroundColor Green

    # [2/3] 电影模式新 QP（22/24）：旧产物必须复用，且只记一次宽限事件。
    $s2 = Invoke-Encode @{ AmfQpI = 22; AmfQpP = 24 }
    $row2 = Get-Row $s2
    if ($row2.Status -ne "SKIPPED_EXISTS") { throw "旧 QP 产物未被复用：$($row2.Status) / $($row2.SkipReason)" }
    if ((Get-Item -LiteralPath $dest).LastWriteTimeUtc -ne $mtime) { throw "旧 QP 产物被重写（mtime 变了）" }
    $events = @(Get-Content -LiteralPath $s2.events | ForEach-Object { $_ | ConvertFrom-Json })
    $grace = @($events | Where-Object { $_.event -eq "existing-qp-migration-grace" })
    if ($grace.Count -ne 1) { throw "宽限事件数量不对：$($grace.Count)" }
    Write-Host "PASS     迁移宽限   旧 QP 产物复用为 SKIPPED_EXISTS，mtime 未变，宽限事件 1 条" -ForegroundColor Green

    # [3/3] 手工改成别的 QP（30/32）：宽限不得命中，必须回到 STALE。
    $s3 = Invoke-Encode @{ AmfQpI = 30; AmfQpP = 32 }
    $row3 = Get-Row $s3
    if ($row3.Status -ne "SKIPPED_STALE_EXISTING") { throw "非迁移目标的 QP 被误放行：$($row3.Status)" }
    if ([string]$row3.SkipReason -ne "SOURCE_OR_ENCODING_SETTINGS_CHANGED") { throw "STALE 原因不符：$($row3.SkipReason)" }
    if ((Get-Item -LiteralPath $dest).LastWriteTimeUtc -ne $mtime) { throw "判 STALE 时仍改动了产物" }
    Write-Host "PASS     宽限边界   30/32 判 SKIPPED_STALE_EXISTING，不误放行" -ForegroundColor Green

    $testOk = $true
    Write-Host "QP 迁移宽限回归通过：旧默认产物复用、新 QP 不重压、非迁移目标仍判 stale。" -ForegroundColor Green
    Write-Host "现场：$WorkDirectory"
}
finally {
    if ($testOk -and -not $KeepWorkDirectory) { Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue }
    elseif (-not $testOk) { Write-Warning "测试失败，保留现场：$WorkDirectory" }
}
