#Requires -Version 7.0
# TEST-COUNT: 16
# 续跑源指纹回归：验证"同大小、同 mtime、内容不同"的源不会被复用。
# 视频侧 3.14.0 之前只比 size+mtime，会把它误判成 SKIPPED_EXISTS；本测试先在真机上把这条路径
# 钉死，再验证 -ResumeFingerprint metadata 是显式选择的弱口径（复用），以及旧清单（没有
# sourceSha256）在 hash 口径下不会被静默复用。
# 图片侧用同一个构造，并断言 stale 的理由指名"只有 SHA-256 不同"。
# 需要 ffmpeg；图片部分需要 libvips（-VipsPath），缺失时跳过该段而不是整体失败。

[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-resume-fingerprint-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
    [string]$VipsPath = "",
    [switch]$KeepWorkDirectory
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$videoScript = Join-Path $PSScriptRoot "Compress-Video.ps1"
$imageScript = Join-Path $PSScriptRoot "Compress-Image.ps1"
foreach ($required in @($videoScript, $imageScript)) {
    if (-not (Test-Path -LiteralPath $required -PathType Leaf)) { throw "找不到脚本：$required" }
}

$vipsExe = $null
if (-not [string]::IsNullOrWhiteSpace($VipsPath)) {
    $candidate = if ((Get-Item -LiteralPath $VipsPath).PSIsContainer) { Join-Path $VipsPath "vips.exe" } else { $VipsPath }
    if (Test-Path -LiteralPath $candidate -PathType Leaf) { $vipsExe = $candidate }
}
if ($null -eq $vipsExe) {
    $onPath = Get-Command vips -ErrorAction SilentlyContinue
    if ($onPath) { $vipsExe = $onPath.Source }
}

if (Test-Path -LiteralPath $WorkDirectory) {
    if (@(Get-ChildItem -LiteralPath $WorkDirectory -Force).Count -gt 0) { throw "测试目录必须为空：$WorkDirectory" }
} else {
    New-Item -ItemType Directory -Force -Path $WorkDirectory | Out-Null
}
$WorkDirectory = (Resolve-Path -LiteralPath $WorkDirectory).Path

$failures = New-Object System.Collections.Generic.List[string]
$testSucceeded = $false
$skippedVips = $false
function Add-Result([string]$Area, [string]$Name, [string]$Expected, [string]$Actual, [bool]$Pass) {
    $verdict = if ($Pass) { "PASS" } else { "FAIL" }
    $line = "{0,-8} {1,-6} {2,-28} 期望={3} 实测={4}" -f $verdict, $Area, $Name, $Expected, $Actual
    Write-Host $line
    if (-not $Pass) { $failures.Add("$Area/$Name 期望=$Expected 实测=$Actual") }
}

function Set-SameSizeSameMtime([string]$Path, [double]$Fraction) {
    # 改动内容但保持长度，并把 mtime 原样写回：这正是 size+mtime 指纹看不见的那一类变化。
    $before = (Get-Item -LiteralPath $Path)
    $mtime = $before.LastWriteTimeUtc
    $bytes = [IO.File]::ReadAllBytes($Path)
    $offset = [int]($bytes.Length * $Fraction)
    for ($i = 0; $i -lt 64 -and ($offset + $i) -lt $bytes.Length; $i++) {
        $bytes[$offset + $i] = [byte](($bytes[$offset + $i] + 128) % 256)
    }
    [IO.File]::WriteAllBytes($Path, $bytes)
    (Get-Item -LiteralPath $Path).LastWriteTimeUtc = $mtime
    $after = Get-Item -LiteralPath $Path
    if ($after.Length -ne $before.Length -or $after.LastWriteTimeUtc -ne $mtime) { throw "构造失败：长度或 mtime 变了" }
    return $true
}

function Get-Row([string]$OutRoot, [string]$File) {
    $csv = Get-ChildItem -LiteralPath (Join-Path $OutRoot "_logs") -Filter "report-*.csv" -File |
        Sort-Object LastWriteTime | Select-Object -Last 1
    if ($null -eq $csv) { throw "没有报告：$OutRoot" }
    # 视频报告用 Source（绝对路径），图片报告用 File（相对路径）——按存在的列取叶子名比较。
    return (Import-Csv -LiteralPath $csv.FullName | Where-Object {
            $name = if ($_.PSObject.Properties["File"]) { [string]$_.File } else { Split-Path -Leaf ([string]$_.Source) }
            $name -like $File
        } | Select-Object -First 1)
}

try {
    # =======================================================================
    Write-Host "[1/5] 视频：hash 口径（默认）必须识别同大小同 mtime 的内容变化……"
    $v1 = Join-Path $WorkDirectory "video-hash"
    $v1In = New-Item -ItemType Directory -Force -Path (Join-Path $v1 "in") | Select-Object -ExpandProperty FullName
    $v1Out = New-Item -ItemType Directory -Force -Path (Join-Path $v1 "out") | Select-Object -ExpandProperty FullName
    $clip = Join-Path $v1In "clip.mp4"
    & $ffmpeg -hide_banner -y -v error -f lavfi -i "testsrc2=size=320x240:rate=25" -t 2 -an -c:v libx264 -preset ultrafast -pix_fmt yuv420p $clip 2>$null
    if ($LASTEXITCODE -ne 0) { throw "生成视频样片失败" }
    & $videoScript -InputPath $v1In -OutputPath $v1Out -LogDirectory (Join-Path $v1Out '_logs') -Preset veryfast -CRF 34 -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 | Out-Null
    $first = Get-Row $v1Out "clip.mp4"
    Add-Result "视频" "首轮编码" "SUCCESS" $first.Status ($first.Status -eq "SUCCESS")
    $manifestPath = (Get-ChildItem -LiteralPath $v1Out -Recurse -Filter "*.ffmpeg-batch.json" -File | Select-Object -First 1).FullName
    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    $shaInManifest = [string]$manifest.sourceSha256
    Add-Result "视频" "清单记录 sourceSha256" "64 位十六进制" ("len=" + $shaInManifest.Length) ($shaInManifest -match '^[0-9A-Fa-f]{64}$')
    $modeInManifest = [string]$manifest.PSObject.Properties["fingerprintMode"].Value
    Add-Result "视频" "清单记录 fingerprintMode" "hash" $modeInManifest ($modeInManifest -eq "hash")

    Set-SameSizeSameMtime $clip 0.7 | Out-Null
    & $videoScript -InputPath $v1In -OutputPath $v1Out -LogDirectory (Join-Path $v1Out '_logs') -Preset veryfast -CRF 34 -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 | Out-Null
    $second = Get-Row $v1Out "clip.mp4"
    Add-Result "视频" "同大小同 mtime 篡改判 stale" "SKIPPED_STALE_EXISTING" ("$($second.Status) / $($second.SkipReason)") ($second.Status -eq "SKIPPED_STALE_EXISTING" -and $second.SkipReason -eq "SOURCE_CONTENT_CHANGED_SAME_SIZE_SAME_MTIME")

    # =======================================================================
    Write-Host "[2/5] 视频：-ResumeFingerprint metadata 是弱口径，同场景应复用……"
    $v2 = Join-Path $WorkDirectory "video-metadata"
    $v2In = New-Item -ItemType Directory -Force -Path (Join-Path $v2 "in") | Select-Object -ExpandProperty FullName
    $v2Out = New-Item -ItemType Directory -Force -Path (Join-Path $v2 "out") | Select-Object -ExpandProperty FullName
    $clip2 = Join-Path $v2In "clip.mp4"
    & $ffmpeg -hide_banner -y -v error -f lavfi -i "testsrc2=size=320x240:rate=25" -t 2 -an -c:v libx264 -preset ultrafast -pix_fmt yuv420p $clip2 2>$null
    & $videoScript -InputPath $v2In -OutputPath $v2Out -LogDirectory (Join-Path $v2Out '_logs') -Preset veryfast -CRF 34 -NoProgress -ResumeFingerprint metadata -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 | Out-Null
    Set-SameSizeSameMtime $clip2 0.7 | Out-Null
    & $videoScript -InputPath $v2In -OutputPath $v2Out -LogDirectory (Join-Path $v2Out '_logs') -Preset veryfast -CRF 34 -NoProgress -ResumeFingerprint metadata -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 | Out-Null
    $meta = Get-Row $v2Out "clip.mp4"
    Add-Result "视频" "metadata 模式同场景复用（弱口径）" "SKIPPED_EXISTS" $meta.Status ($meta.Status -eq "SKIPPED_EXISTS")
    Add-Result "视频" "metadata 模式报告列可检索" "metadata" ([string]$meta.FingerprintMode) ([string]$meta.FingerprintMode -eq "metadata")

    # =======================================================================
    Write-Host "[3/5] 视频：旧清单（没有 sourceSha256）在 hash 口径下不得静默复用……"
    $v3 = Join-Path $WorkDirectory "video-legacy"
    $v3In = New-Item -ItemType Directory -Force -Path (Join-Path $v3 "in") | Select-Object -ExpandProperty FullName
    $v3Out = New-Item -ItemType Directory -Force -Path (Join-Path $v3 "out") | Select-Object -ExpandProperty FullName
    & $ffmpeg -hide_banner -y -v error -f lavfi -i "testsrc2=size=320x240:rate=25" -t 2 -an -c:v libx264 -preset ultrafast -pix_fmt yuv420p (Join-Path $v3In "clip.mp4") 2>$null
    & $videoScript -InputPath $v3In -OutputPath $v3Out -LogDirectory (Join-Path $v3Out '_logs') -Preset veryfast -CRF 34 -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 | Out-Null
    $legacyManifest = (Get-ChildItem -LiteralPath $v3Out -Recurse -Filter "*.ffmpeg-batch.json" -File | Select-Object -First 1).FullName
    $legacyText = Get-Content -LiteralPath $legacyManifest -Raw
    $legacyText = $legacyText -replace '(?m)^\s*"sourceSha256":\s*"[^"]*",?\s*\r?\n', ''
    [IO.File]::WriteAllText($legacyManifest, $legacyText, (New-Object Text.UTF8Encoding($false)))
    & $videoScript -InputPath $v3In -OutputPath $v3Out -LogDirectory (Join-Path $v3Out '_logs') -Preset veryfast -CRF 34 -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 | Out-Null
    $legacyRow = Get-Row $v3Out "clip.mp4"
    Add-Result "视频" "旧清单需重压而不是复用" "SKIPPED_STALE_EXISTING" ("$($legacyRow.Status) / $($legacyRow.SkipReason)") ($legacyRow.Status -eq "SKIPPED_STALE_EXISTING" -and $legacyRow.SkipReason -eq "MANIFEST_HAS_NO_SOURCE_SHA256")

    # =======================================================================
    Write-Host "[3b/5] 视频：改封面参数（none -> auto / 改长边）不得触发重压……"
    # 封面参数只进 thumbnailParamHash，不进 encoderParamHash：V3.24.0 的复用门对它是等值比较，
    # 一旦混入就会让整库旧清单失效。这里用真机跑一遍，钉死"只换封面选项不重压"。
    $v4 = Join-Path $WorkDirectory "video-thumbnail-params"
    $v4In = New-Item -ItemType Directory -Force -Path (Join-Path $v4 "in") | Select-Object -ExpandProperty FullName
    $v4Out = New-Item -ItemType Directory -Force -Path (Join-Path $v4 "out") | Select-Object -ExpandProperty FullName
    $clip4 = Join-Path $v4In "clip.mp4"
    & $ffmpeg -hide_banner -y -v error -f lavfi -i "testsrc2=size=320x240:rate=25" -t 1 -an -c:v libx264 -preset ultrafast -pix_fmt yuv420p $clip4 2>$null
    & $videoScript -InputPath $v4In -OutputPath $v4Out -LogDirectory (Join-Path $v4Out '_logs') -Preset veryfast -CRF 34 -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 -Thumbnail none | Out-Null
    $thumbOffRow = Get-Row $v4Out "clip.mp4"
    $v4Manifest = (Get-ChildItem -LiteralPath $v4Out -Recurse -Filter "*.ffmpeg-batch.json" -File | Select-Object -First 1).FullName
    $v4Output = Join-Path $v4Out "clip.hevc.mp4"
    if (-not (Test-Path -LiteralPath $v4Output)) {
        $v4Output = (Get-ChildItem -LiteralPath $v4Out -Recurse -File -Filter "*.mp4" | Where-Object { $_.Name -notlike "*.ffmpeg-batch*" } | Select-Object -First 1).FullName
    }
    $thumbOffWrite = (Get-Item -LiteralPath $v4Output).LastWriteTimeUtc
    Add-Result "视频" "首轮按 none 编码" "SUCCESS" $thumbOffRow.Status ($thumbOffRow.Status -eq "SUCCESS")
    Add-Result "视频" "清单记录 thumbnailMode=none" "none" ([string]$thumbOffRow.ThumbnailMode) ([string]$thumbOffRow.ThumbnailMode -eq "none")

    & $videoScript -InputPath $v4In -OutputPath $v4Out -LogDirectory (Join-Path $v4Out '_logs') -Preset veryfast -CRF 34 -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 -Thumbnail auto -ThumbnailMaxEdge 480 -ThumbnailQuality 6 | Out-Null
    $thumbOnRow = Get-Row $v4Out "clip.mp4"
    Add-Result "视频" "none -> auto 仍复用" "SKIPPED_EXISTS" ("$($thumbOnRow.Status) / $($thumbOnRow.SkipReason)") ($thumbOnRow.Status -eq "SKIPPED_EXISTS")
    Add-Result "视频" "改封面参数未重写产物" "mtime 不变" ((Get-Item -LiteralPath $v4Output).LastWriteTimeUtc.ToString("o")) ((Get-Item -LiteralPath $v4Output).LastWriteTimeUtc -eq $thumbOffWrite)
    $v4Record = Get-Content -LiteralPath $v4Manifest -Raw | ConvertFrom-Json
    Add-Result "视频" "清单未被封面选项改写" "thumbnailMode=none" ([string]$v4Record.thumbnailMode) ([string]$v4Record.thumbnailMode -eq "none")

    # =======================================================================
    if ($null -eq $vipsExe) {
        $skippedVips = $true
        Write-Host "[4/5] 图片段未运行：未找到 vips（-VipsPath 可指定），本次回归不完整。" -ForegroundColor Yellow
        Write-Host "[5/5] 同上，跳过"
    } else {
        Write-Host "[4/5] 图片：hash 口径必须识别同大小同 mtime 的内容变化……"
        $i1 = Join-Path $WorkDirectory "image-hash"
        $i1In = New-Item -ItemType Directory -Force -Path (Join-Path $i1 "in") | Select-Object -ExpandProperty FullName
        $i1Out = New-Item -ItemType Directory -Force -Path (Join-Path $i1 "out") | Select-Object -ExpandProperty FullName
        $pic = Join-Path $i1In "pic.jpg"
        & $ffmpeg -hide_banner -y -v error -f lavfi -i "testsrc2=size=1600x1200" -frames:v 1 -q:v 2 $pic 2>$null
        & $imageScript -InputPath $i1In -OutputPath $i1Out -LogDirectory (Join-Path $i1Out '_logs') -VipsPath $vipsExe | Out-Null
        $picFirst = Get-Row $i1Out "pic.jpg"
        Add-Result "图片" "首轮编码" "SUCCESS" $picFirst.Status ($picFirst.Status -eq "SUCCESS")
        Set-SameSizeSameMtime $pic 0.7 | Out-Null
        & $imageScript -InputPath $i1In -OutputPath $i1Out -LogDirectory (Join-Path $i1Out '_logs') -VipsPath $vipsExe | Out-Null
        $picSecond = Get-Row $i1Out "pic.jpg"
        $reasonIsSpecific = ([string]$picSecond.Reason) -like "*只有 SHA-256 不同*"
        Add-Result "图片" "同大小同 mtime 篡改判 stale" "SKIPPED_STALE_EXISTING" $picSecond.Status ($picSecond.Status -eq "SKIPPED_STALE_EXISTING")
        Add-Result "图片" "stale 理由指名内容而非 mtime" "只有 SHA-256 不同" ([string]$picSecond.Reason) $reasonIsSpecific

        Write-Host "[5/5] 图片：旧清单（没有 ticks）仍能按 ISO 时间解析并复用……"
        $i2 = Join-Path $WorkDirectory "image-legacy"
        $i2In = New-Item -ItemType Directory -Force -Path (Join-Path $i2 "in") | Select-Object -ExpandProperty FullName
        $i2Out = New-Item -ItemType Directory -Force -Path (Join-Path $i2 "out") | Select-Object -ExpandProperty FullName
        & $ffmpeg -hide_banner -y -v error -f lavfi -i "testsrc2=size=1600x1200" -frames:v 1 -q:v 2 (Join-Path $i2In "pic.jpg") 2>$null
        & $imageScript -InputPath $i2In -OutputPath $i2Out -LogDirectory (Join-Path $i2Out '_logs') -VipsPath $vipsExe | Out-Null
        $picManifest = (Get-ChildItem -LiteralPath $i2Out -Recurse -Filter "*.image-batch.json" -File | Select-Object -First 1).FullName
        $picText = Get-Content -LiteralPath $picManifest -Raw
        $picText = $picText -replace '(?m)^\s*"lastWriteUtcTicks":\s*\d+,?\s*\r?\n', ''
        [IO.File]::WriteAllText($picManifest, $picText, (New-Object Text.UTF8Encoding($false)))
        & $imageScript -InputPath $i2In -OutputPath $i2Out -LogDirectory (Join-Path $i2Out '_logs') -VipsPath $vipsExe | Out-Null
        $picLegacy = Get-Row $i2Out "pic.jpg"
        Add-Result "图片" "旧清单无 ticks 仍复用" "SKIPPED_EXISTS" $picLegacy.Status ($picLegacy.Status -eq "SKIPPED_EXISTS")
    }

    if ($failures.Count -eq 0) {
        Write-Host ""
        Write-Host "续跑指纹回归：全部通过（$WorkDirectory）"
        if ($skippedVips) { Write-Host "注意：图片段未运行，本次回归不完整（退出码 2）。" -ForegroundColor Yellow }
        $testSucceeded = $true
    } else {
        Write-Host ""
        Write-Host ("续跑指纹回归：{0} 项失败" -f $failures.Count)
        foreach ($f in $failures) { Write-Host "  - $f" }
    }
} finally {
    if (-not $KeepWorkDirectory -and $testSucceeded) {
        Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
    } elseif (-not $testSucceeded) {
        Write-Host "测试目录已保留：$WorkDirectory"
    }
}

if (-not $testSucceeded) { exit 1 }
if ($skippedVips) { exit 2 }
exit 0
