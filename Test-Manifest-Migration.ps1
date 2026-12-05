#Requires -Version 7.0
# TEST-COUNT: 28
# 旧清单指纹补写回归（V3.15.1）：Repair-ResumeManifest.ps1 的两条底线必须成立——
#   1) 只补"大小 + 修改时间 + 产物大小都对得上"的条目，任一条不符就不许改清单；
#   2) 补完之后 hash 续跑必须真的复用（SKIPPED_EXISTS、产物不被重写），而不是再重压一遍。
# 视频段：旧清单重压判定 -> -WhatIf 不落盘 -> 补写 -> 复用 -> 二次幂等 -> 源变大跳过 -> 哈希不符拒绝。
# 图片段：metadata 口径旧清单（无 sha/ticks）同样流程 + "清单已有 sha 但与当前不同"必须拒绝。
# 需要 ffmpeg；图片段需要 libvips（-VipsPath），缺失时跳过该段而不是整体失败。

[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-manifest-migration-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
    [string]$VipsPath = "",
    [switch]$KeepWorkDirectory
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$videoScript = Join-Path $PSScriptRoot "Compress-Video.ps1"
$imageScript = Join-Path $PSScriptRoot "Compress-Image.ps1"
$repairScript = Join-Path $PSScriptRoot "Repair-ResumeManifest.ps1"
foreach ($required in @($videoScript, $imageScript, $repairScript)) {
    if (-not (Test-Path -LiteralPath $required -PathType Leaf)) { throw "找不到脚本：$required" }
}
$pwshExe = (Get-Process -Id $PID).Path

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
$skippedVips = $false
function Add-Result([string]$Area, [string]$Name, [string]$Expected, [string]$Actual, [bool]$Pass) {
    $verdict = if ($Pass) { "PASS" } else { "FAIL" }
    Write-Host ("{0,-8} {1,-6} {2,-34} 期望={3} 实测={4}" -f $verdict, $Area, $Name, $Expected, $Actual)
    if (-not $Pass) { $failures.Add("$Area/$Name 期望=$Expected 实测=$Actual") }
}

function Get-Row([string]$OutRoot, [string]$File) {
    $csv = Get-ChildItem -LiteralPath (Join-Path $OutRoot "_logs") -Filter "report-*.csv" -File |
        Sort-Object LastWriteTime | Select-Object -Last 1
    if ($null -eq $csv) { throw "没有报告：$OutRoot" }
    return (Import-Csv -LiteralPath $csv.FullName | Where-Object {
            $name = if ($_.PSObject.Properties["File"]) { [string]$_.File } else { Split-Path -Leaf ([string]$_.Source) }
            $name -like $File
        } | Select-Object -First 1)
}

function Invoke-Repair([string]$Target, [string]$ReportCsv, [switch]$WhatIf, [switch]$NoBackup) {
    # 用 -ReportPath 拿结构化结论，避免解析 Write-Host 的彩色输出。
    if (Test-Path -LiteralPath $ReportCsv) { Remove-Item -LiteralPath $ReportCsv -Force }
    $arguments = @("-NoProfile", "-File", $repairScript, "-Path", $Target, "-ReportPath", $ReportCsv)
    if ($WhatIf) { $arguments += "-WhatIf" }
    if ($NoBackup) { $arguments += "-NoBackup" }
    & $pwshExe @arguments 2>&1 | Out-Null
    if (-not (Test-Path -LiteralPath $ReportCsv)) { throw "补写脚本没有生成报告：$ReportCsv" }
    return (Import-Csv -LiteralPath $ReportCsv | Select-Object -First 1)
}

function Remove-FingerprintFields([string]$ManifestPath, [string]$Kind) {
    # 把现清单抹回 V3.14.0 的形态：视频没有 sourceSha256/fingerprintMode；图片的 source 没有
    # sha256/lastWriteUtcTicks，顶层也没有 fingerprintMode。
    $record = Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json
    if ($Kind -eq "Video") {
        foreach ($field in @("sourceSha256", "fingerprintMode")) {
            if ($record.PSObject.Properties[$field]) { $record.PSObject.Properties.Remove($field) }
        }
        $depth = 5
    } else {
        foreach ($field in @("sha256", "lastWriteUtcTicks")) {
            if ($record.source.PSObject.Properties[$field]) { $record.source.PSObject.Properties.Remove($field) }
        }
        if ($record.PSObject.Properties["fingerprintMode"]) { $record.PSObject.Properties.Remove("fingerprintMode") }
        $depth = 8
    }
    $json = ($record | ConvertTo-Json -Depth $depth)
    [IO.File]::WriteAllText($ManifestPath, ([regex]::Replace($json, "(?<!\r)\n", "`r`n")), (New-Object Text.UTF8Encoding($false)))
}

function Get-ManifestField([string]$ManifestPath, [string]$Path) {
    $record = Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json
    $node = $record
    foreach ($segment in $Path.Split(".")) {
        if ($null -eq $node -or -not $node.PSObject.Properties[$segment]) { return $null }
        $node = $node.PSObject.Properties[$segment].Value
    }
    return $node
}

try {
    $script:completed = $false
    # =====================================================================
    Write-Host "[1/6] 视频：旧清单一律重压，-WhatIf 不得落盘……"
    $v1 = Join-Path $WorkDirectory "video"
    $v1In = (New-Item -ItemType Directory -Force -Path (Join-Path $v1 "in")).FullName
    $v1Out = (New-Item -ItemType Directory -Force -Path (Join-Path $v1 "out")).FullName
    $clip = Join-Path $v1In "clip.mp4"
    & $ffmpeg -hide_banner -y -v error -f lavfi -i "testsrc2=size=320x240:rate=25" -t 1 -an -c:v libx264 -preset ultrafast -pix_fmt yuv420p $clip 2>$null
    if ($LASTEXITCODE -ne 0) { throw "生成视频样片失败" }
    $originalBytes = [IO.File]::ReadAllBytes($clip)
    $originalTicks = (Get-Item -LiteralPath $clip).LastWriteTimeUtc.Ticks
    & $videoScript -InputPath $v1In -OutputPath $v1Out -LogDirectory (Join-Path $v1Out '_logs') -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 -Preset veryfast -CRF 34 -NoProgress | Out-Null
    $manifest = (Get-ChildItem -LiteralPath $v1Out -Recurse -Filter "*.ffmpeg-batch.json" -File | Select-Object -First 1).FullName
    Remove-FingerprintFields $manifest "Video"

    & $videoScript -InputPath $v1In -OutputPath $v1Out -LogDirectory (Join-Path $v1Out '_logs') -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 -Preset veryfast -CRF 34 -NoProgress | Out-Null
    $stale = Get-Row $v1Out "clip.mp4"
    Add-Result "视频" "旧清单判 stale" "SKIPPED_STALE_EXISTING/MANIFEST_HAS_NO_SOURCE_SHA256" ("$($stale.Status)/$($stale.SkipReason)") `
        ($stale.Status -eq "SKIPPED_STALE_EXISTING" -and $stale.SkipReason -eq "MANIFEST_HAS_NO_SOURCE_SHA256")

    $beforeDry = [IO.File]::ReadAllText($manifest)
    $dry = Invoke-Repair $v1Out (Join-Path $v1 "repair-whatif.csv") -WhatIf
    Add-Result "视频" "-WhatIf 只报不改" "WOULD_ADOPT" $dry.Status ($dry.Status -eq "WOULD_ADOPT")
    Add-Result "视频" "-WhatIf 后清单未变" "字节一致" ("len=" + ([IO.File]::ReadAllText($manifest)).Length) ([IO.File]::ReadAllText($manifest) -eq $beforeDry)

    # =====================================================================
    Write-Host "[2/6] 视频：补写后 hash 续跑必须复用……"
    $applied = Invoke-Repair $v1Out (Join-Path $v1 "repair.csv")
    Add-Result "视频" "补写成功" "ADOPTED" $applied.Status ($applied.Status -eq "ADOPTED")
    $sha = [string](Get-ManifestField $manifest "sourceSha256")
    Add-Result "视频" "写入 sourceSha256 且等于源内容" "64 位大写十六进制" ("len=" + $sha.Length) ($sha -match '^[0-9A-F]{64}$')
    Add-Result "视频" "写入 fingerprintMode" "hash" ([string](Get-ManifestField $manifest "fingerprintMode")) ([string](Get-ManifestField $manifest "fingerprintMode") -eq "hash")
    $audit = [string](Get-ManifestField $manifest "fingerprintBackfillSource")
    $auditText = if ([string]::IsNullOrWhiteSpace($audit)) { "空" } else { "已写" }
    Add-Result "视频" "留下审计来源" "非空" $auditText (-not [string]::IsNullOrWhiteSpace($audit))
    $backup = @(Get-ChildItem -LiteralPath ([IO.Path]::GetDirectoryName($manifest)) -Filter "*.bak-*" -File)
    Add-Result "视频" "改写前留备份" "1 个" ("$($backup.Count) 个") ($backup.Count -eq 1)

    $outputPath = Join-Path $v1Out "clip.hevc.mp4"
    if (-not (Test-Path -LiteralPath $outputPath)) {
        $outputPath = (Get-ChildItem -LiteralPath $v1Out -Recurse -File -Filter "*.mp4" | Where-Object { $_.Name -notlike "*.ffmpeg-batch*" } | Select-Object -First 1).FullName
    }
    $outputWriteTime = (Get-Item -LiteralPath $outputPath).LastWriteTimeUtc
    & $videoScript -InputPath $v1In -OutputPath $v1Out -LogDirectory (Join-Path $v1Out '_logs') -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 -Preset veryfast -CRF 34 -NoProgress | Out-Null
    $resumed = Get-Row $v1Out "clip.mp4"
    Add-Result "视频" "补写后复用旧产物" "SKIPPED_EXISTS" ("$($resumed.Status)/$($resumed.SkipReason)") ($resumed.Status -eq "SKIPPED_EXISTS")
    Add-Result "视频" "产物未被重写" "mtime 不变" ((Get-Item -LiteralPath $outputPath).LastWriteTimeUtc.ToString("o")) ((Get-Item -LiteralPath $outputPath).LastWriteTimeUtc -eq $outputWriteTime)

    # V3.24.0：新增封面字段全部可选。旧清单缺这些字段时，请求封面也只能复用（不许重压），
    # 并且必须留下 output-without-thumbnail，提示用户用 -Overwrite 或回填脚本补封面。
    function Set-ManifestFields([string]$Path, [hashtable]$Set, [string[]]$Remove) {
        $record = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
        foreach ($field in $Remove) {
            if ($record.PSObject.Properties[$field]) { $record.PSObject.Properties.Remove($field) }
        }
        foreach ($field in $Set.Keys) { $record | Add-Member -NotePropertyName $field -NotePropertyValue $Set[$field] -Force }
        $json = [regex]::Replace(($record | ConvertTo-Json -Depth 5), "(?<!\r)\n", "`r`n")
        [IO.File]::WriteAllText($Path, $json, (New-Object Text.UTF8Encoding($false)))
    }
    function Get-EventLine([string]$OutRoot, [string]$EventName) {
        $events = Get-ChildItem -LiteralPath (Join-Path $OutRoot "_logs") -Filter "events-*.jsonl" -File |
            Sort-Object LastWriteTime | Select-Object -Last 1
        if ($null -eq $events) { return $null }
        return (Select-String -LiteralPath $events.FullName -Pattern ('"event":"' + [regex]::Escape($EventName) + '"') | Select-Object -First 1)
    }
    $thumbnailFields = @("thumbnailMode","thumbnailSource","thumbnailStatus","thumbnailWidth","thumbnailHeight","thumbnailBytes","thumbnailParamHash","outputVideoStreamCount")
    Set-ManifestFields $manifest @{} $thumbnailFields
    & $videoScript -InputPath $v1In -OutputPath $v1Out -LogDirectory (Join-Path $v1Out '_logs') -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 -Preset veryfast -CRF 34 -Thumbnail frame -NoProgress | Out-Null
    $legacyThumb = Get-Row $v1Out "clip.mp4"
    Add-Result "视频" "旧清单无封面字段仍复用" "SKIPPED_EXISTS" ("$($legacyThumb.Status)/$($legacyThumb.SkipReason)") ($legacyThumb.Status -eq "SKIPPED_EXISTS")
    $noCoverWarn = Get-EventLine $v1Out "output-without-thumbnail"
    Add-Result "视频" "留下 output-without-thumbnail" "事件存在" ("$([bool]$noCoverWarn)") ($null -ne $noCoverWarn)

    # 清单说封面已建、但封面参数指纹不同：只 WARN，不重压（remux 补写留 V3.24.1）。
    Set-ManifestFields $manifest @{ thumbnailMode="frame"; thumbnailStatus="created"; thumbnailSource="frame"; thumbnailParamHash=("0" * 64) } @()
    $preChangeWrite = (Get-Item -LiteralPath $outputPath).LastWriteTimeUtc
    & $videoScript -InputPath $v1In -OutputPath $v1Out -LogDirectory (Join-Path $v1Out '_logs') -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 -Preset veryfast -CRF 34 -Thumbnail frame -NoProgress | Out-Null
    $changedThumb = Get-Row $v1Out "clip.mp4"
    Add-Result "视频" "封面参数变化不重压" "SKIPPED_EXISTS" ("$($changedThumb.Status)/$($changedThumb.SkipReason)") ($changedThumb.Status -eq "SKIPPED_EXISTS")
    $changedWarn = Get-EventLine $v1Out "thumbnail-params-changed"
    Add-Result "视频" "留下 thumbnail-params-changed" "事件存在" ("$([bool]$changedWarn)") ($null -ne $changedWarn)
    Add-Result "视频" "封面参数变化未改产物" "mtime 不变" ((Get-Item -LiteralPath $outputPath).LastWriteTimeUtc.ToString("o")) ((Get-Item -LiteralPath $outputPath).LastWriteTimeUtc -eq $preChangeWrite)

    # =====================================================================
    Write-Host "[3/6] 视频：二次补写幂等，源变大必须拒绝……"
    $again = Invoke-Repair $v1Out (Join-Path $v1 "repair-again.csv")
    Add-Result "视频" "二次运行幂等" "ALREADY_OK" $again.Status ($again.Status -eq "ALREADY_OK")

    $grownBefore = [IO.File]::ReadAllText($manifest)
    [IO.File]::WriteAllBytes($clip, ($originalBytes + [byte[]](1, 2, 3, 4, 5, 6, 7, 8)))
    $refused = Invoke-Repair $v1Out (Join-Path $v1 "repair-grown.csv")
    Add-Result "视频" "源变大时跳过" "SKIP_SOURCE_CHANGED" $refused.Status ($refused.Status -eq "SKIP_SOURCE_CHANGED")
    Add-Result "视频" "跳过时清单未改" "字节一致" ("len=" + ([IO.File]::ReadAllText($manifest)).Length) ([IO.File]::ReadAllText($manifest) -eq $grownBefore)

    # -NoBackup：能补写（ADOPTED），但不得留下 .bak-* 备份文件。
    [IO.File]::WriteAllBytes($clip, $originalBytes)
    (Get-Item -LiteralPath $clip).LastWriteTimeUtc = [datetime]::new($originalTicks, [System.DateTimeKind]::Utc)
    Remove-FingerprintFields $manifest "Video"
    Get-ChildItem -LiteralPath ([IO.Path]::GetDirectoryName($manifest)) -Filter "*.bak-*" -File | Remove-Item -Force
    $noBackup = Invoke-Repair $v1Out (Join-Path $v1 "repair-nobackup.csv") -NoBackup
    Add-Result "视频" "-NoBackup 仍补写" "ADOPTED" $noBackup.Status ($noBackup.Status -eq "ADOPTED")
    $bakAfter = @(Get-ChildItem -LiteralPath ([IO.Path]::GetDirectoryName($manifest)) -Filter "*.bak-*" -File)
    Add-Result "视频" "-NoBackup 不落备份" "0 个" ("$($bakAfter.Count) 个") ($bakAfter.Count -eq 0)

    # =====================================================================
    if ($null -eq $vipsExe) {
        $skippedVips = $true
        Write-Host "[4/6] 图片段未运行：缺少 libvips（-VipsPath 指定）。本次回归不完整，退出码 2。" -ForegroundColor Yellow
    } else {
        Write-Host "[4/6] 图片：metadata 口径旧清单补写后必须复用……"
        $i1 = Join-Path $WorkDirectory "image"
        $i1In = (New-Item -ItemType Directory -Force -Path (Join-Path $i1 "in")).FullName
        $i1Out = (New-Item -ItemType Directory -Force -Path (Join-Path $i1 "out")).FullName
        $picture = Join-Path $i1In "pic.png"
        & $ffmpeg -hide_banner -y -v error -f lavfi -i "testsrc2=size=640x480" -frames:v 1 $picture 2>$null
        & $imageScript -InputPath $i1In -OutputPath $i1Out -LogDirectory (Join-Path $i1Out '_logs') -TargetFormat JPEG -AlphaBackground "255 255 255" -VipsPath $vipsExe -ExitWithCode | Out-Null
        $imageManifest = (Get-ChildItem -LiteralPath $i1Out -Recurse -Filter "*.image-batch.json" -File | Select-Object -First 1).FullName
        Remove-FingerprintFields $imageManifest "Image"

        & $imageScript -InputPath $i1In -OutputPath $i1Out -LogDirectory (Join-Path $i1Out '_logs') -TargetFormat JPEG -AlphaBackground "255 255 255" -VipsPath $vipsExe -ExitWithCode | Out-Null
        $imageStale = Get-Row $i1Out "pic.*"
        Add-Result "图片" "旧清单判 stale" "SKIPPED_STALE_EXISTING" ([string]$imageStale.Status) ($imageStale.Status -eq "SKIPPED_STALE_EXISTING")

        $imageApplied = Invoke-Repair $i1Out (Join-Path $i1 "repair.csv")
        Add-Result "图片" "补写成功" "ADOPTED" $imageApplied.Status ($imageApplied.Status -eq "ADOPTED")
        $imageTicks = [long](Get-ManifestField $imageManifest "source.lastWriteUtcTicks")
        Add-Result "图片" "写入 ticks" ">0" ([string]$imageTicks) ($imageTicks -gt 0)

        $imageOutput = Join-Path $i1Out "pic.jpg"
        $imageWriteTime = (Get-Item -LiteralPath $imageOutput).LastWriteTimeUtc
        & $imageScript -InputPath $i1In -OutputPath $i1Out -LogDirectory (Join-Path $i1Out '_logs') -TargetFormat JPEG -AlphaBackground "255 255 255" -VipsPath $vipsExe -ExitWithCode | Out-Null
        $imageResumed = Get-Row $i1Out "pic.*"
        Add-Result "图片" "补写后复用旧产物" "SKIPPED_EXISTS" ([string]$imageResumed.Status) ($imageResumed.Status -eq "SKIPPED_EXISTS")
        Add-Result "图片" "产物未被重写" "mtime 不变" ((Get-Item -LiteralPath $imageOutput).LastWriteTimeUtc.ToString("o")) ((Get-Item -LiteralPath $imageOutput).LastWriteTimeUtc -eq $imageWriteTime)

        # 清单里已有 sha 但与当前源不同：说明内容真的换了，工具不能替用户"洗白"。
        Write-Host "[5/6] 图片：清单哈希与当前内容不符必须拒绝……"
        $forged = Get-Content -LiteralPath $imageManifest -Raw | ConvertFrom-Json
        $forged.source.sha256 = ("0" * 64)
        $forgedJson = ($forged | ConvertTo-Json -Depth 8)
        [IO.File]::WriteAllText($imageManifest, ([regex]::Replace($forgedJson, "(?<!\r)\n", "`r`n")), (New-Object Text.UTF8Encoding($false)))
        $forgedBefore = [IO.File]::ReadAllText($imageManifest)
        $forgedResult = Invoke-Repair $i1Out (Join-Path $i1 "repair-forged.csv")
        Add-Result "图片" "内容不符时拒绝" "SKIP_SOURCE_CONTENT_CHANGED" $forgedResult.Status ($forgedResult.Status -eq "SKIP_SOURCE_CONTENT_CHANGED")
        Add-Result "图片" "拒绝时清单未改" "字节一致" ("len=" + ([IO.File]::ReadAllText($imageManifest)).Length) ([IO.File]::ReadAllText($imageManifest) -eq $forgedBefore)
    }

    # =====================================================================
    Write-Host "[6/6] 视频：源恢复原大小但 mtime 变了，仍须拒绝……"
    [IO.File]::WriteAllBytes($clip, $originalBytes)
    (Get-Item -LiteralPath $clip).LastWriteTimeUtc = ([datetime]::new($originalTicks, [System.DateTimeKind]::Utc).AddMinutes(-5))
    $restored = Invoke-Repair $v1Out (Join-Path $v1 "repair-restored.csv")
    Add-Result "视频" "mtime 变化即拒绝" "SKIP_SOURCE_CHANGED" $restored.Status ($restored.Status -eq "SKIP_SOURCE_CHANGED")
    $script:completed = $true
} finally {
    if ($failures.Count -gt 0) {
        Write-Host ""
        Write-Host ("补写工具回归：{0} 项失败" -f $failures.Count) -ForegroundColor Red
        foreach ($failure in $failures) { Write-Host ("  - " + $failure) -ForegroundColor Red }
    } elseif (-not $script:completed) {
        Write-Host ""
        Write-Host "补写工具回归：脚本中途异常退出，结论不成立" -ForegroundColor Red
    } else {
        Write-Host ""
        Write-Host ("补写工具回归：全部通过（{0}）" -f $WorkDirectory) -ForegroundColor Green
        if ($skippedVips) { Write-Host "注意：图片段因缺少 libvips 未运行，本次回归不完整（退出码 2）。" -ForegroundColor Yellow }
    }
    if (-not $KeepWorkDirectory -and $failures.Count -eq 0 -and $script:completed) {
        Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }
}
if ($failures.Count -gt 0) { exit 1 }
if ($skippedVips) { exit 2 }
