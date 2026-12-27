#Requires -Version 7.0
# TEST-COUNT: 38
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

function Get-EventText([string]$LogRoot) {
    # 图片并发 worker 各写各的 events-image-<runId>-wN.jsonl，按目录拼接后再查事件名。
    $files = @(Get-ChildItem -LiteralPath $LogRoot -Recurse -Filter "events-*.jsonl" -File -ErrorAction SilentlyContinue)
    return (@($files | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw -ErrorAction SilentlyContinue }) -join "`n")
}

function Test-HasEvent([string]$EventText, [string]$Name) {
    return ($EventText -match ('"event"\s*:\s*"' + [regex]::Escape($Name) + '"'))
}

try {
    # =======================================================================
    Write-Host "[1/8] 视频：hash 口径（默认）必须识别同大小同 mtime 的内容变化……"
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
    Write-Host "[2/8] 视频：-ResumeFingerprint sample 第三档与 hash 清单兼容（V3.29.147）……"
    # sample = 大小 + mtime + 头/中/尾各 1 MiB 抽样内容指纹：慢盘/归档盘上续跑不必整读源文件。
    # 兼容规则：sample 产出的清单只有 sourceSampleSha256，切回 hash 必须判 stale；
    # 反过来 hash 清单（只有全量 sourceSha256）在 sample 口径下退回全量哈希复核（至少同等强度），未改动可复用。
    $vs = Join-Path $WorkDirectory "video-sample"
    $vsIn = New-Item -ItemType Directory -Force -Path (Join-Path $vs "in") | Select-Object -ExpandProperty FullName
    $vsOut = New-Item -ItemType Directory -Force -Path (Join-Path $vs "out") | Select-Object -ExpandProperty FullName
    $clipS = Join-Path $vsIn "clip.mp4"
    & $ffmpeg -hide_banner -y -v error -f lavfi -i "testsrc2=size=320x240:rate=25" -t 2 -an -c:v libx264 -preset ultrafast -pix_fmt yuv420p $clipS 2>$null
    & $videoScript -InputPath $vsIn -OutputPath $vsOut -LogDirectory (Join-Path $vsOut '_logs') -Preset veryfast -CRF 34 -NoProgress -ResumeFingerprint sample -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 | Out-Null
    $sRow1 = Get-Row $vsOut "clip.mp4"
    Add-Result "视频" "sample 首轮编码" "SUCCESS" ([string]$sRow1.Status) ($sRow1.Status -eq "SUCCESS")
    Add-Result "视频" "sample 报告列 FingerprintMode" "sample" ([string]$sRow1.FingerprintMode) ([string]$sRow1.FingerprintMode -eq "sample")
    $sManifestPath = (Get-ChildItem -LiteralPath $vsOut -Recurse -Filter "*.ffmpeg-batch.json" -File | Select-Object -First 1).FullName
    $sManifest = Get-Content -LiteralPath $sManifestPath -Raw | ConvertFrom-Json
    $sSampleInManifest = [string]$sManifest.PSObject.Properties["sourceSampleSha256"].Value
    $sFullInManifest = [string]$sManifest.PSObject.Properties["sourceSha256"].Value
    Add-Result "视频" "sample 清单记录 sourceSampleSha256" "64 位十六进制" ("len=" + $sSampleInManifest.Length) ($sSampleInManifest -match '^[0-9A-Fa-f]{64}$')
    Add-Result "视频" "sample 清单不写全量 sourceSha256" "空" ("len=" + $sFullInManifest.Length) ([string]::IsNullOrEmpty($sFullInManifest))
    # V3.29.147 复核跟进：sample 首轮走真实视频引擎，确认持锁路径真的生效——source-lock-acquired 带
    # fingerprintMode=sample，发布前按锁内抽样值跳过二次抽样（publish-source-rehash-skipped），且没有退回无锁告警。
    $evV = Get-EventText (Join-Path $vsOut '_logs')
    $vLockLine = @($evV -split "`n" | Where-Object { $_ -match '"event"\s*:\s*"source-lock-acquired"' }) -join "`n"
    $vSkipLine = @($evV -split "`n" | Where-Object { $_ -match '"event"\s*:\s*"publish-source-rehash-skipped"' }) -join "`n"
    $vLockModeOk = $vLockLine -match '"fingerprintMode"\s*:\s*"sample"'
    $vLockOk = $vLockModeOk -and $vSkipLine.Length -gt 0 -and -not (Test-HasEvent $evV "source-lock-unavailable")
    Add-Result "视频" "sample 首轮持源读锁并跳过发布前抽样复核" "source-lock-acquired(fingerprintMode=sample) + publish-source-rehash-skipped，无 unavailable" ("lock=" + [int]($vLockLine.Length -gt 0) + " modeSample=" + [int]$vLockModeOk + " skip=" + [int]($vSkipLine.Length -gt 0) + " unavailable=" + [int](Test-HasEvent $evV "source-lock-unavailable")) $vLockOk

    & $videoScript -InputPath $vsIn -OutputPath $vsOut -LogDirectory (Join-Path $vsOut '_logs') -Preset veryfast -CRF 34 -NoProgress -ResumeFingerprint sample -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 | Out-Null
    $sRow2 = Get-Row $vsOut "clip.mp4"
    Add-Result "视频" "sample 未改动续跑复用" "SKIPPED_EXISTS" ([string]$sRow2.Status) ($sRow2.Status -eq "SKIPPED_EXISTS")

    Set-SameSizeSameMtime $clipS 0.7 | Out-Null
    & $videoScript -InputPath $vsIn -OutputPath $vsOut -LogDirectory (Join-Path $vsOut '_logs') -Preset veryfast -CRF 34 -NoProgress -ResumeFingerprint sample -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 | Out-Null
    $sRow3 = Get-Row $vsOut "clip.mp4"
    Add-Result "视频" "sample 同大小同 mtime 篡改判 stale" "SKIPPED_STALE_EXISTING / SOURCE_CONTENT_CHANGED_SAME_SIZE_SAME_MTIME" ("$($sRow3.Status) / $($sRow3.SkipReason)") ($sRow3.Status -eq "SKIPPED_STALE_EXISTING" -and $sRow3.SkipReason -eq "SOURCE_CONTENT_CHANGED_SAME_SIZE_SAME_MTIME")

    & $videoScript -InputPath $vsIn -OutputPath $vsOut -LogDirectory (Join-Path $vsOut '_logs') -Preset veryfast -CRF 34 -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 | Out-Null
    $sRow4 = Get-Row $vsOut "clip.mp4"
    Add-Result "视频" "sample 产物在 hash 口径下不静默复用" "SKIPPED_STALE_EXISTING / MANIFEST_HAS_NO_SOURCE_SHA256" ("$($sRow4.Status) / $($sRow4.SkipReason)") ($sRow4.Status -eq "SKIPPED_STALE_EXISTING" -and $sRow4.SkipReason -eq "MANIFEST_HAS_NO_SOURCE_SHA256")

    $vc = Join-Path $WorkDirectory "video-sample-compat"
    $vcIn = New-Item -ItemType Directory -Force -Path (Join-Path $vc "in") | Select-Object -ExpandProperty FullName
    $vcOut = New-Item -ItemType Directory -Force -Path (Join-Path $vc "out") | Select-Object -ExpandProperty FullName
    $clipC = Join-Path $vcIn "clip.mp4"
    & $ffmpeg -hide_banner -y -v error -f lavfi -i "testsrc2=size=320x240:rate=25" -t 2 -an -c:v libx264 -preset ultrafast -pix_fmt yuv420p $clipC 2>$null
    & $videoScript -InputPath $vcIn -OutputPath $vcOut -LogDirectory (Join-Path $vcOut '_logs') -Preset veryfast -CRF 34 -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 | Out-Null
    & $videoScript -InputPath $vcIn -OutputPath $vcOut -LogDirectory (Join-Path $vcOut '_logs') -Preset veryfast -CRF 34 -NoProgress -ResumeFingerprint sample -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 | Out-Null
    $cRow1 = Get-Row $vcOut "clip.mp4"
    Add-Result "视频" "hash 清单在 sample 口径下未改动复用" "SKIPPED_EXISTS" ("$($cRow1.Status) / $($cRow1.SkipReason)") ($cRow1.Status -eq "SKIPPED_EXISTS")
    Set-SameSizeSameMtime $clipC 0.7 | Out-Null
    & $videoScript -InputPath $vcIn -OutputPath $vcOut -LogDirectory (Join-Path $vcOut '_logs') -Preset veryfast -CRF 34 -NoProgress -ResumeFingerprint sample -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 | Out-Null
    $cRow2 = Get-Row $vcOut "clip.mp4"
    Add-Result "视频" "hash 清单在 sample 口径下篡改判 stale" "SKIPPED_STALE_EXISTING / SOURCE_CONTENT_CHANGED_SAME_SIZE_SAME_MTIME" ("$($cRow2.Status) / $($cRow2.SkipReason)") ($cRow2.Status -eq "SKIPPED_STALE_EXISTING" -and $cRow2.SkipReason -eq "SOURCE_CONTENT_CHANGED_SAME_SIZE_SAME_MTIME")

    # =======================================================================
    Write-Host "[3/8] 视频：-ResumeFingerprint metadata 是弱口径，同场景应复用……"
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
    Write-Host "[4/8] 视频：旧清单（没有 sourceSha256）在 hash 口径下不得静默复用……"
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
    Write-Host "[5/8] 视频：改封面参数（none -> auto / 改长边）不得触发重压……"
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
        Write-Host "[6/8] 图片段未运行：未找到 vips（-VipsPath 可指定），本次回归不完整。" -ForegroundColor Yellow
        Write-Host "[7/8] 同上，跳过"
        Write-Host "[8/8] 同上，跳过"
    } else {
        Write-Host "[6/8] 图片：hash 口径必须识别同大小同 mtime 的内容变化……"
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

        Write-Host "[7/8] 图片：sample 口径、hash 清单兼容与源文件读锁（V3.29.147）……"
        $i3 = Join-Path $WorkDirectory "image-sample"
        $i3In = New-Item -ItemType Directory -Force -Path (Join-Path $i3 "in") | Select-Object -ExpandProperty FullName
        $i3Out = New-Item -ItemType Directory -Force -Path (Join-Path $i3 "out") | Select-Object -ExpandProperty FullName
        $picS = Join-Path $i3In "pic.jpg"
        & $ffmpeg -hide_banner -y -v error -f lavfi -i "testsrc2=size=1600x1200" -frames:v 1 -q:v 2 $picS 2>$null
        & $imageScript -InputPath $i3In -OutputPath $i3Out -LogDirectory (Join-Path $i3Out '_logs') -VipsPath $vipsExe -ResumeFingerprint sample | Out-Null
        $picS1 = Get-Row $i3Out "pic.jpg"
        Add-Result "图片" "sample 首轮编码" "SUCCESS" ([string]$picS1.Status) ($picS1.Status -eq "SUCCESS")
        $picSManifestPath = (Get-ChildItem -LiteralPath $i3Out -Recurse -Filter "*.image-batch.json" -File | Select-Object -First 1).FullName
        $picSManifest = Get-Content -LiteralPath $picSManifestPath -Raw | ConvertFrom-Json
        $picSSample = [string]$picSManifest.source.sampleSha256
        $picSFull = [string]$picSManifest.source.sha256
        $picSMode = [string]$picSManifest.fingerprintMode
        Add-Result "图片" "sample 清单字段（sampleSha256 有值 / sha256 空 / mode=sample）" "一致" ("sample=" + $picSSample.Length + " sha=" + $picSFull.Length + " mode=" + $picSMode) ($picSSample -match '^[0-9A-Fa-f]{64}$' -and [string]::IsNullOrEmpty($picSFull) -and $picSMode -eq "sample")
        $evS = Get-EventText (Join-Path $i3Out "_logs")
        $lockEventsOk = (Test-HasEvent $evS "source-lock-acquired") -and (Test-HasEvent $evS "publish-source-rehash-skipped") -and -not (Test-HasEvent $evS "source-lock-unavailable")
        Add-Result "图片" "处理期间持源读锁并跳过发布前二次哈希" "acquired + skipped，无 unavailable" ("acquired=$(Test-HasEvent $evS 'source-lock-acquired') skipped=$(Test-HasEvent $evS 'publish-source-rehash-skipped') unavailable=$(Test-HasEvent $evS 'source-lock-unavailable')") $lockEventsOk

        & $imageScript -InputPath $i3In -OutputPath $i3Out -LogDirectory (Join-Path $i3Out '_logs') -VipsPath $vipsExe -ResumeFingerprint sample | Out-Null
        $picS2 = Get-Row $i3Out "pic.jpg"
        Add-Result "图片" "sample 未改动续跑复用" "SKIPPED_EXISTS" ([string]$picS2.Status) ($picS2.Status -eq "SKIPPED_EXISTS")
        Set-SameSizeSameMtime $picS 0.7 | Out-Null
        & $imageScript -InputPath $i3In -OutputPath $i3Out -LogDirectory (Join-Path $i3Out '_logs') -VipsPath $vipsExe -ResumeFingerprint sample | Out-Null
        $picS3 = Get-Row $i3Out "pic.jpg"
        Add-Result "图片" "sample 同大小同 mtime 篡改判 stale（理由指名抽样指纹）" "SKIPPED_STALE_EXISTING + 只有抽样内容指纹不同" ("$($picS3.Status) | $($picS3.Reason)") ($picS3.Status -eq "SKIPPED_STALE_EXISTING" -and ([string]$picS3.Reason) -like "*只有抽样内容指纹不同*")
        & $imageScript -InputPath $i3In -OutputPath $i3Out -LogDirectory (Join-Path $i3Out '_logs') -VipsPath $vipsExe | Out-Null
        $picS4 = Get-Row $i3Out "pic.jpg"
        Add-Result "图片" "sample 产物在 hash 口径下不静默复用" "SKIPPED_STALE_EXISTING（缺 SHA-256）" ("$($picS4.Status) | $($picS4.Reason)") ($picS4.Status -eq "SKIPPED_STALE_EXISTING" -and ([string]$picS4.Reason) -like "*没有记录源的 SHA-256*")

        # 图片 metadata 口径仍会记录全量 source.sha256（V3.29.34 起 mtime 变化时靠它区分 touch 与改写），
        # 所以 sample 口径下不是"缺指纹"：退回全量哈希复核后未改动可正常复用，hash 口径同理。
        $i3m = Join-Path $WorkDirectory "image-metadata-compat"
        $i3mIn = New-Item -ItemType Directory -Force -Path (Join-Path $i3m "in") | Select-Object -ExpandProperty FullName
        $i3mOut = New-Item -ItemType Directory -Force -Path (Join-Path $i3m "out") | Select-Object -ExpandProperty FullName
        $picM = Join-Path $i3mIn "pic.jpg"
        & $ffmpeg -hide_banner -y -v error -f lavfi -i "testsrc2=size=1600x1200" -frames:v 1 -q:v 2 $picM 2>$null
        & $imageScript -InputPath $i3mIn -OutputPath $i3mOut -LogDirectory (Join-Path $i3mOut '_logs') -VipsPath $vipsExe -ResumeFingerprint metadata | Out-Null
        $picMManifestPath = (Get-ChildItem -LiteralPath $i3mOut -Recurse -Filter "*.image-batch.json" -File | Select-Object -First 1).FullName
        $picMManifest = Get-Content -LiteralPath $picMManifestPath -Raw | ConvertFrom-Json
        $picMManifestSha = [string]$picMManifest.source.sha256
        $picMManifestSample = [string]$picMManifest.source.sampleSha256
        Add-Result "图片" "metadata 清单记全量 sha256（不留空）" "sha256 64 位 / sampleSha256 空 / mode=metadata" ("sha=" + $picMManifestSha.Length + " sample=" + $picMManifestSample.Length + " mode=" + [string]$picMManifest.fingerprintMode) ($picMManifestSha -match '^[0-9A-Fa-f]{64}$' -and [string]::IsNullOrEmpty($picMManifestSample) -and [string]$picMManifest.fingerprintMode -eq "metadata")
        & $imageScript -InputPath $i3mIn -OutputPath $i3mOut -LogDirectory (Join-Path $i3mOut '_logs') -VipsPath $vipsExe -ResumeFingerprint sample | Out-Null
        $picM2 = Get-Row $i3mOut "pic.jpg"
        & $imageScript -InputPath $i3mIn -OutputPath $i3mOut -LogDirectory (Join-Path $i3mOut '_logs') -VipsPath $vipsExe | Out-Null
        $picM3 = Get-Row $i3mOut "pic.jpg"
        Add-Result "图片" "metadata 清单在 sample/hash 口径下退回全量复核并复用" "sample→SKIPPED_EXISTS；hash→SKIPPED_EXISTS" ("sample=" + [string]$picM2.Status + " / hash=" + [string]$picM3.Status) ($picM2.Status -eq "SKIPPED_EXISTS" -and $picM3.Status -eq "SKIPPED_EXISTS")

        $ic = Join-Path $WorkDirectory "image-sample-compat"
        $icIn = New-Item -ItemType Directory -Force -Path (Join-Path $ic "in") | Select-Object -ExpandProperty FullName
        $icOut = New-Item -ItemType Directory -Force -Path (Join-Path $ic "out") | Select-Object -ExpandProperty FullName
        $picC = Join-Path $icIn "pic.jpg"
        & $ffmpeg -hide_banner -y -v error -f lavfi -i "testsrc2=size=1600x1200" -frames:v 1 -q:v 2 $picC 2>$null
        & $imageScript -InputPath $icIn -OutputPath $icOut -LogDirectory (Join-Path $icOut '_logs') -VipsPath $vipsExe | Out-Null
        & $imageScript -InputPath $icIn -OutputPath $icOut -LogDirectory (Join-Path $icOut '_logs') -VipsPath $vipsExe -ResumeFingerprint sample | Out-Null
        $picC1 = Get-Row $icOut "pic.jpg"
        Add-Result "图片" "hash 清单在 sample 口径下未改动复用" "SKIPPED_EXISTS" ("$($picC1.Status) | $($picC1.Reason)") ($picC1.Status -eq "SKIPPED_EXISTS")
        Set-SameSizeSameMtime $picC 0.7 | Out-Null
        & $imageScript -InputPath $icIn -OutputPath $icOut -LogDirectory (Join-Path $icOut '_logs') -VipsPath $vipsExe -ResumeFingerprint sample | Out-Null
        $picC2 = Get-Row $icOut "pic.jpg"
        Add-Result "图片" "hash 清单在 sample 口径下篡改判 stale" "SKIPPED_STALE_EXISTING + 只有 SHA-256 不同" ("$($picC2.Status) | $($picC2.Reason)") ($picC2.Status -eq "SKIPPED_STALE_EXISTING" -and ([string]$picC2.Reason) -like "*只有 SHA-256 不同*")

        # 只读占用者（如看图软件）不挡引擎取锁：两边都是 Read + 允许他人读，引擎仍持锁并跳二次哈希
        $il = Join-Path $WorkDirectory "image-lock-reader"
        $ilIn = New-Item -ItemType Directory -Force -Path (Join-Path $il "in") | Select-Object -ExpandProperty FullName
        $ilOut = New-Item -ItemType Directory -Force -Path (Join-Path $il "out") | Select-Object -ExpandProperty FullName
        $picL = Join-Path $ilIn "pic.jpg"
        & $ffmpeg -hide_banner -y -v error -f lavfi -i "testsrc2=size=1600x1200" -frames:v 1 -q:v 2 $picL 2>$null
        $viewer = [IO.FileStream]::new($picL, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try {
            & $imageScript -InputPath $ilIn -OutputPath $ilOut -LogDirectory (Join-Path $ilOut '_logs') -VipsPath $vipsExe | Out-Null
        } finally {
            $viewer.Dispose()
        }
        $picLRow = Get-Row $ilOut "pic.jpg"
        $evL = Get-EventText (Join-Path $ilOut "_logs")
        $readerOk = $picLRow.Status -eq "SUCCESS" -and (Test-HasEvent $evL "source-lock-acquired") -and (Test-HasEvent $evL "publish-source-rehash-skipped")
        Add-Result "图片" "已有只读占用者时仍能持锁并跳二次哈希" "SUCCESS + acquired + skipped" ("$($picLRow.Status) acquired=$(Test-HasEvent $evL 'source-lock-acquired') skipped=$(Test-HasEvent $evL 'publish-source-rehash-skipped')") $readerOk

        $probePath = Join-Path $WorkDirectory "lock-probe.bin"
        [IO.File]::WriteAllBytes($probePath, [byte[]](1..64))
        $engineLock = [IO.FileStream]::new($probePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        $writeBlocked = $false
        try {
            try { $w = [IO.File]::OpenWrite($probePath); $w.Dispose() } catch { $writeBlocked = $true }
        } finally {
            $engineLock.Dispose()
        }
        Add-Result "图片" "处理期读锁阻止外部写入" "blocked=True" ("blocked=$writeBlocked") $writeBlocked

        Write-Host "[8/8] 图片：旧清单（没有 ticks）仍能按 ISO 时间解析并复用……"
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
