#Requires -Version 7.0
<#
.SYNOPSIS
    日志/JSON 落点回归（V3.25.15）：默认目录、显式 -LogDirectory、不可写时降级。

.DESCRIPTION
    V3.25.15 起三个引擎不再把 batch-*.log / events-*.jsonl / report-*.csv / summary-*.json 写进
    <输出根>\_logs，默认落到用户级日志根：

        %LOCALAPPDATA%\FFmpegBatchEncoder\logs\<video|image|audio>\<runId>\

    -LogDirectory 显式给定时原样使用（队列据此按 job 归置）；目录建不出来时降级到
    %TEMP%\ffmpeg-batch-encoder-<engine>-logs-<runId>，并在日志/事件里留 log-dir-fallback。

    断言：
      1. 图片引擎不传 -LogDirectory：日志落默认根，输出目录里只有产物、没有 _logs。
      2. 音频引擎同上（-LogDir / -LogDirectory 是同一个参数的两个名字）。
      3. 视频引擎同上。
      4. 显式 -LogDirectory 生效：文件写在该目录里，默认根不新增 runId 目录。
      5. -LogDirectory 指向不可建目录（父级是文件）：降级到临时目录并给出提示。

.PARAMETER KeepArtifacts
    保留临时工作目录，便于手工排查。

.EXAMPLE
    pwsh -NoProfile -File .\Test-Log-Directory.ps1
#>
[CmdletBinding()]
param([switch]$KeepArtifacts)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RepoRoot = $PSScriptRoot
$VideoScript = Join-Path $RepoRoot 'Compress-Video.ps1'
$ImageScript = Join-Path $RepoRoot 'Compress-Image.ps1'
$AudioScript = Join-Path $RepoRoot 'Compress-Audio.ps1'
$Pwsh = (Get-Command pwsh -ErrorAction Stop).Source

foreach ($p in @($VideoScript, $ImageScript, $AudioScript)) {
    if (-not (Test-Path -LiteralPath $p)) { throw "缺少引擎脚本：$p" }
}

$Ffmpeg = if ($env:FBE_FFMPEG) { $env:FBE_FFMPEG } elseif (Test-Path -LiteralPath 'D:\dev\ffmpeg\bin\ffmpeg.exe') { 'D:\dev\ffmpeg\bin\ffmpeg.exe' } else { (Get-Command ffmpeg -ErrorAction SilentlyContinue).Source }
if (-not $Ffmpeg) { throw '找不到 ffmpeg.exe（可用 FBE_FFMPEG 指定）。' }
$Vips = if ($env:VIPS_HOME) {
    $candidate = Join-Path $env:VIPS_HOME 'bin\vips.exe'
    if (-not (Test-Path -LiteralPath $candidate)) { $candidate = Join-Path $env:VIPS_HOME 'vips.exe' }
    $candidate
} else { (Get-Command vips.exe -ErrorAction SilentlyContinue).Source }
if (-not $Vips) { throw '找不到 vips.exe（可用 VIPS_HOME 指定）。' }

$WorkRoot = Join-Path ([IO.Path]::GetTempPath()) ('fbe-logdir-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Path $WorkRoot -Force | Out-Null

$DefaultRoot = [IO.Path]::Combine([Environment]::GetFolderPath('LocalApplicationData'), 'FFmpegBatchEncoder', 'logs')
$script:Pass = 0
$script:Fail = 0
$script:Results = New-Object System.Collections.Generic.List[object]

function Add-Result {
    param([string]$Area, [string]$Check, [string]$Expected, [string]$Actual, [string]$Verdict)
    $color = if ($Verdict -eq 'PASS') { 'Green' } elseif ($Verdict -eq 'FAIL') { 'Red' } else { 'Gray' }
    Write-Host ("[{0}] {1} :: {2} —— 期望 {3}，实际 {4}" -f $Verdict, $Area, $Check, $Expected, $Actual) -ForegroundColor $color
    if ($Verdict -eq 'PASS') { $script:Pass++ } elseif ($Verdict -eq 'FAIL') { $script:Fail++ }
    $script:Results.Add([pscustomobject]@{ Area = $Area; Check = $Check; Expected = $Expected; Actual = $Actual; Verdict = $Verdict })
}

function Invoke-Engine {
    param([string]$Script, [string[]]$Arguments)
    $out = & $Pwsh -NoProfile -NonInteractive -File $Script @Arguments 2>&1
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = (($out | ForEach-Object { [string]$_ }) -join "`n") }
}

function Get-RunDirs([string]$Engine) {
    $p = Join-Path $DefaultRoot $Engine
    if (-not (Test-Path -LiteralPath $p)) { return @() }
    return @(Get-ChildItem -LiteralPath $p -Directory -ErrorAction SilentlyContinue)
}

function New-RgbJpeg([string]$Path, [int]$W = 640, [int]$H = 480) {
    Add-Type -AssemblyName System.Drawing
    $bmp = [System.Drawing.Bitmap]::new($W, $H)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    try {
        $g.Clear([System.Drawing.Color]::SteelBlue)
        $g.FillEllipse([System.Drawing.Brushes]::Gold, 40, 40, [int]($W / 2), [int]($H / 2))
    } finally { $g.Dispose() }
    try { $bmp.Save($Path, [System.Drawing.Imaging.ImageFormat]::Jpeg) } finally { $bmp.Dispose() }
}

function Find-NewRunDir([string]$Engine, [string[]]$Before) {
    $after = @(Get-RunDirs $Engine)
    return @($after | Where-Object { $Before -notcontains $_.Name })
}

function Get-TempLogDirs {
    @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Directory -Filter 'ffmpeg-batch-encoder*-logs-*' -ErrorAction SilentlyContinue)
}

function Test-ManifestStaysInMainDir {
    # V3.29.60（R3 验收 §6-A 4）：日志目录不可写、引擎退到临时目录时，清单必须仍读写 -ManifestDirectory。
    # 这一条不成立会怎样：日志一降级，清单跟着落到 %TEMP%，下一次续跑主目录里没有清单，
    # 整批产物被判成"无主"或被当成"没有清单的同名文件"而不覆盖——降级一次就毁一批续跑。
    param(
        [string]$Name,
        [string]$Script,
        [string]$Product,
        [string]$Suffix,
        [scriptblock]$ArgumentBuilder
    )

    Write-Host "`n--- 6. 日志降级下的清单落点（$Name） ---" -ForegroundColor Cyan
    $dir = Join-Path $WorkRoot ("manifest-$Name")
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    # 用一个"文件"当父目录：CreateDirectory 必定失败，且不需要 ACL/管理员权限。
    $blocker = Join-Path $dir 'blocker.txt'
    Set-Content -LiteralPath $blocker -Value 'not a directory' -Encoding utf8
    $badLogDir = Join-Path $blocker 'logs'
    $manifestDir = Join-Path $dir 'manifests'
    New-Item -ItemType Directory -Path $manifestDir -Force | Out-Null

    $tempBefore = @(Get-TempLogDirs | ForEach-Object Name)
    $first = Invoke-Engine $Script (& $ArgumentBuilder $dir $manifestDir $badLogDir)
    $newTemp = @(Get-TempLogDirs | Where-Object { $tempBefore -notcontains $_.Name })

    Add-Result "降级清单/$Name" '批次仍完成' 'exit=0' "exit=$($first.ExitCode)" $(if ($first.ExitCode -eq 0) { 'PASS' } else { 'FAIL' })
    $productOk = Test-Path -LiteralPath $Product -PathType Leaf
    Add-Result "降级清单/$Name" '产物照常产出' '存在' $(if ($productOk) { '存在' } else { '不存在' }) $(if ($productOk) { 'PASS' } else { 'FAIL' })
    Add-Result "降级清单/$Name" '日志确实降级到临时目录' '1 个新目录' "$($newTemp.Count) 个" $(if ($newTemp.Count -eq 1) { 'PASS' } else { 'FAIL' })

    $fallbackEvents = 0
    $finalizedInTempDir = 0
    if ($newTemp.Count -eq 1) {
        $fallbackEvents = @(Get-ChildItem -LiteralPath $newTemp[0].FullName -File -Filter 'events-*-*.jsonl' -ErrorAction SilentlyContinue |
            Select-String -Pattern 'log-dir-fallback' -List -ErrorAction SilentlyContinue).Count
        $finalizedInTempDir = @(Get-ChildItem -LiteralPath $newTemp[0].FullName -File -Filter "*$Suffix" -ErrorAction SilentlyContinue).Count
    }
    Add-Result "降级清单/$Name" '降级事件有落点（log-dir-fallback）' '1' "$fallbackEvents" $(if ($fallbackEvents -eq 1) { 'PASS' } else { 'FAIL' })
    Add-Result "降级清单/$Name" '降级日志目录里没有清单' '0' "$finalizedInTempDir" $(if ($finalizedInTempDir -eq 0) { 'PASS' } else { 'FAIL' })

    $manifests = @(Get-ChildItem -LiteralPath $manifestDir -File -Filter "*$Suffix" -ErrorAction SilentlyContinue)
    Add-Result "降级清单/$Name" '清单落在主目录' '1 份' "$($manifests.Count) 份" $(if ($manifests.Count -eq 1) { 'PASS' } else { 'FAIL' })
    $hash = if ($productOk) { (Get-FileHash -LiteralPath $Product -Algorithm SHA256).Hash } else { '' }

    # 再跑一遍：日志仍然降级，但清单在主目录里 → 必须续跑复用，产物字节不变。
    $second = Invoke-Engine $Script (& $ArgumentBuilder $dir $manifestDir $badLogDir)
    Add-Result "降级清单/$Name" '二次运行仍能续跑复用' 'SKIPPED_EXISTS' $(if ($second.Output -match 'SKIPPED_EXISTS') { 'SKIPPED_EXISTS' } else { '不是' }) $(if ($second.Output -match 'SKIPPED_EXISTS') { 'PASS' } else { 'FAIL' })
    $hashAfter = if (Test-Path -LiteralPath $Product -PathType Leaf) { (Get-FileHash -LiteralPath $Product -Algorithm SHA256).Hash } else { '' }
    Add-Result "降级清单/$Name" '复用时不重写产物' '哈希不变' $(if ($hash -and $hash -eq $hashAfter) { '一致' } else { '变了' }) $(if ($hash -and $hash -eq $hashAfter) { 'PASS' } else { 'FAIL' })
    $manifestsAfter = @(Get-ChildItem -LiteralPath $manifestDir -File -Filter "*$Suffix" -ErrorAction SilentlyContinue)
    Add-Result "降级清单/$Name" '续跑不补写第二份清单' '1 份' "$($manifestsAfter.Count) 份" $(if ($manifestsAfter.Count -eq 1) { 'PASS' } else { 'FAIL' })
}

try {
    # ---------------------------------------------------------------- 1. 图片默认目录
    Write-Host "`n--- 1. 图片引擎默认日志目录 ---" -ForegroundColor Cyan
    do {
        $dir = Join-Path $WorkRoot 'image-default'
        $src = Join-Path $dir 'src'; $out = Join-Path $dir 'out'
        New-Item -ItemType Directory -Path $src, $out -Force | Out-Null
        New-RgbJpeg (Join-Path $src 'a.jpg')

        $before = @(Get-RunDirs 'image' | ForEach-Object Name)
        $run = Invoke-Engine $ImageScript @('-InputPath', $src, '-OutputPath', $out, '-TargetFormat', 'WebP', '-Profile', 'photo', '-MinGainPercent', '0', '-VipsPath', $Vips, '-ExitWithCode')
        $newDirs = @(Find-NewRunDir 'image' $before)
        Add-Result '图片默认目录' '退出码' '0' "exit=$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { 'PASS' } else { 'FAIL' })
        Add-Result '图片默认目录' '默认根新增 1 个 runId 目录' '1' "$($newDirs.Count)" $(if ($newDirs.Count -eq 1) { 'PASS' } else { 'FAIL' })

        $logFile = @()
        if ($newDirs.Count -eq 1) { $logFile = @(Get-ChildItem -LiteralPath $newDirs[0].FullName -Filter 'batch-image-*.log' -File -ErrorAction SilentlyContinue) }
        Add-Result '图片默认目录' 'batch-image 日志在默认根' '1 个' "$($logFile.Count) 个" $(if ($logFile.Count -eq 1) { 'PASS' } else { 'FAIL' })

        $logsInOut = Test-Path -LiteralPath (Join-Path $out '_logs')
        Add-Result '图片默认目录' '输出目录不再有 _logs' '不存在' $(if ($logsInOut) { '仍存在' } else { '不存在' }) $(if ($logsInOut) { 'FAIL' } else { 'PASS' })

        $products = @(Get-ChildItem -LiteralPath $out -File -Recurse | Where-Object Extension -in @('.webp', '.jpg', '.json'))
        Add-Result '图片默认目录' '输出目录只剩产物与清单' '产物+json' "$($products.Count) 个文件" $(if ($products.Count -ge 1) { 'PASS' } else { 'FAIL' })
    } while ($false)

    # ---------------------------------------------------------------- 2. 音频默认目录（-LogDir 缺省）
    Write-Host "`n--- 2. 音频引擎默认日志目录 ---" -ForegroundColor Cyan
    do {
        $dir = Join-Path $WorkRoot 'audio-default'
        $src = Join-Path $dir 'src'; $out = Join-Path $dir 'out'
        New-Item -ItemType Directory -Path $src, $out -Force | Out-Null
        & $Ffmpeg -v error -nostdin -y -f lavfi -i 'sine=frequency=440:duration=2:sample_rate=48000' -ac 2 (Join-Path $src 'tone.wav') 2>&1 | Out-Null

        $before = @(Get-RunDirs 'audio' | ForEach-Object Name)
        $run = Invoke-Engine $AudioScript @('-InputPath', $src, '-OutputPath', $out, '-OutputMode', 'external', '-Preset', 'archive', '-ExitWithCode')
        $newDirs = @(Find-NewRunDir 'audio' $before)
        Add-Result '音频默认目录' '退出码' '0' "exit=$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { 'PASS' } else { 'FAIL' })
        Add-Result '音频默认目录' '默认根新增 1 个 runId 目录' '1' "$($newDirs.Count)" $(if ($newDirs.Count -eq 1) { 'PASS' } else { 'FAIL' })

        $reports = @()
        if ($newDirs.Count -eq 1) { $reports = @(Get-ChildItem -LiteralPath $newDirs[0].FullName -Filter 'report-audio-*.csv' -File -ErrorAction SilentlyContinue) }
        Add-Result '音频默认目录' 'report-audio CSV 在默认根' '1 个' "$($reports.Count) 个" $(if ($reports.Count -eq 1) { 'PASS' } else { 'FAIL' })

        $logsInOut = Test-Path -LiteralPath (Join-Path $out '_logs')
        Add-Result '音频默认目录' '输出目录不再有 _logs' '不存在' $(if ($logsInOut) { '仍存在' } else { '不存在' }) $(if ($logsInOut) { 'FAIL' } else { 'PASS' })
    } while ($false)

    # ---------------------------------------------------------------- 3. 视频默认目录
    Write-Host "`n--- 3. 视频引擎默认日志目录 ---" -ForegroundColor Cyan
    do {
        $dir = Join-Path $WorkRoot 'video-default'
        $src = Join-Path $dir 'src'; $out = Join-Path $dir 'out'
        New-Item -ItemType Directory -Path $src, $out -Force | Out-Null
        & $Ffmpeg -v error -nostdin -y -f lavfi -i 'testsrc2=size=320x240:rate=15:duration=2' -c:v libx264 -preset ultrafast -crf 20 -pix_fmt yuv420p (Join-Path $src 'clip.mp4') 2>&1 | Out-Null

        $before = @(Get-RunDirs 'video' | ForEach-Object Name)
        $run = Invoke-Engine $VideoScript @('-InputPath', $src, '-OutputPath', $out, '-OutputMode', 'external', '-Encoder', 'x265', '-Preset', 'ultrafast', '-CRF', '34', '-MinGainPercent', '0', '-EstimateSampleSeconds', '0', '-NoProgress', '-ExitWithCode')
        $newDirs = @(Find-NewRunDir 'video' $before)
        Add-Result '视频默认目录' '退出码' '0' "exit=$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { 'PASS' } else { 'FAIL' })
        Add-Result '视频默认目录' '默认根新增 1 个 runId 目录' '1' "$($newDirs.Count)" $(if ($newDirs.Count -eq 1) { 'PASS' } else { 'FAIL' })

        $summaries = @()
        if ($newDirs.Count -eq 1) { $summaries = @(Get-ChildItem -LiteralPath $newDirs[0].FullName -Filter 'summary-*.json' -File -ErrorAction SilentlyContinue) }
        Add-Result '视频默认目录' 'summary JSON 在默认根' '1 个' "$($summaries.Count) 个" $(if ($summaries.Count -eq 1) { 'PASS' } else { 'FAIL' })

        $logsInOut = Test-Path -LiteralPath (Join-Path $out '_logs')
        Add-Result '视频默认目录' '输出目录不再有 _logs' '不存在' $(if ($logsInOut) { '仍存在' } else { '不存在' }) $(if ($logsInOut) { 'FAIL' } else { 'PASS' })
    } while ($false)

    # ---------------------------------------------------------------- 4. 显式 -LogDirectory
    Write-Host "`n--- 4. 显式 -LogDirectory ---" -ForegroundColor Cyan
    do {
        $dir = Join-Path $WorkRoot 'explicit'
        $src = Join-Path $dir 'src'; $out = Join-Path $dir 'out'; $log = Join-Path $dir 'my-logs'
        New-Item -ItemType Directory -Path $src, $out -Force | Out-Null
        New-RgbJpeg (Join-Path $src 'a.jpg')

        $before = @(Get-RunDirs 'image' | ForEach-Object Name)
        $run = Invoke-Engine $ImageScript @('-InputPath', $src, '-OutputPath', $out, '-TargetFormat', 'WebP', '-Profile', 'photo', '-MinGainPercent', '0', '-LogDirectory', $log, '-VipsPath', $Vips, '-ExitWithCode')
        $newDirs = @(Find-NewRunDir 'image' $before)
        $files = @(Get-ChildItem -LiteralPath $log -File -ErrorAction SilentlyContinue)
        Add-Result '显式目录' '退出码' '0' "exit=$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { 'PASS' } else { 'FAIL' })
        Add-Result '显式目录' '日志写在指定目录' '>=4 个文件' "$($files.Count) 个" $(if ($files.Count -ge 4) { 'PASS' } else { 'FAIL' })
        Add-Result '显式目录' '默认根没有被占用' '0 个新目录' "$($newDirs.Count) 个" $(if ($newDirs.Count -eq 0) { 'PASS' } else { 'FAIL' })
    } while ($false)

    # ---------------------------------------------------------------- 5. 不可写 → 降级
    Write-Host "`n--- 5. 日志目录建不出来 → 临时目录降级 ---" -ForegroundColor Cyan
    do {
        $dir = Join-Path $WorkRoot 'fallback'
        $src = Join-Path $dir 'src'; $out = Join-Path $dir 'out'
        New-Item -ItemType Directory -Path $src, $out -Force | Out-Null
        New-RgbJpeg (Join-Path $src 'a.jpg')
        # 用一个"文件"当父目录：CreateDirectory 必定失败，且不需要 ACL/管理员权限。
        $blocker = Join-Path $dir 'blocker.txt'
        Set-Content -LiteralPath $blocker -Value 'not a directory' -Encoding utf8
        $badLogDir = Join-Path $blocker 'logs'

        $tempBefore = @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Directory -Filter 'ffmpeg-batch-encoder-image-logs-*' -ErrorAction SilentlyContinue | ForEach-Object Name)
        $run = Invoke-Engine $ImageScript @('-InputPath', $src, '-OutputPath', $out, '-TargetFormat', 'WebP', '-Profile', 'photo', '-MinGainPercent', '0', '-LogDirectory', $badLogDir, '-VipsPath', $Vips, '-ExitWithCode')
        $tempAfter = @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Directory -Filter 'ffmpeg-batch-encoder-image-logs-*' -ErrorAction SilentlyContinue | Where-Object { $tempBefore -notcontains $_.Name })

        Add-Result '降级' '批次仍完成' 'exit=0' "exit=$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { 'PASS' } else { 'FAIL' })
        Add-Result '降级' '提示已退到临时目录' '输出含『已退到临时目录』' $(if ($run.Output -match '已退到临时目录') { '含' } else { '不含' }) $(if ($run.Output -match '已退到临时目录') { 'PASS' } else { 'FAIL' })
        Add-Result '降级' '临时目录里确有本次日志' '1 个新目录' "$($tempAfter.Count) 个" $(if ($tempAfter.Count -eq 1) { 'PASS' } else { 'FAIL' })

        $fallbackLog = @()
        if ($tempAfter.Count -eq 1) { $fallbackLog = @(Get-ChildItem -LiteralPath $tempAfter[0].FullName -Filter 'batch-image-*.log' -File -ErrorAction SilentlyContinue) }
        Add-Result '降级' '降级目录里有 batch-image 日志' '1 个' "$($fallbackLog.Count) 个" $(if ($fallbackLog.Count -eq 1) { 'PASS' } else { 'FAIL' })
    } while ($false)

    # ---------------------------------------------------------------- 6. 降级时清单仍在主目录
    do {
        $vdir = Join-Path $WorkRoot 'manifest-video'
        $vsrc = Join-Path $vdir 'src'; $vout = Join-Path $vdir 'out'
        New-Item -ItemType Directory -Path $vsrc, $vout -Force | Out-Null
        & $Ffmpeg -v error -nostdin -y -f lavfi -i 'testsrc2=size=320x240:rate=15:duration=2' -c:v libx264 -preset ultrafast -crf 20 -pix_fmt yuv420p (Join-Path $vsrc 'clip.mp4') 2>&1 | Out-Null
        Test-ManifestStaysInMainDir -Name 'video' -Script $VideoScript -Product (Join-Path $vout 'clip.hevc.mp4') -Suffix '.ffmpeg-batch.json' -ArgumentBuilder {
            param($dir, $manifest, $log)
            @('-InputPath', (Join-Path $dir 'src'), '-OutputPath', (Join-Path $dir 'out'), '-OutputMode', 'external',
              '-Encoder', 'x265', '-Preset', 'ultrafast', '-CRF', '34', '-MinGainPercent', '0', '-EstimateSampleSeconds', '0',
              '-NoProgress', '-LogDirectory', $log, '-ManifestDirectory', $manifest)
        }
    } while ($false)

    do {
        $idir = Join-Path $WorkRoot 'manifest-image'
        $isrc = Join-Path $idir 'src'; $iout = Join-Path $idir 'out'
        New-Item -ItemType Directory -Path $isrc, $iout -Force | Out-Null
        New-RgbJpeg (Join-Path $isrc 'a.jpg')
        Test-ManifestStaysInMainDir -Name 'image' -Script $ImageScript -Product (Join-Path $iout 'a.webp') -Suffix '.image-batch.json' -ArgumentBuilder {
            param($dir, $manifest, $log)
            @('-InputPath', (Join-Path $dir 'src'), '-OutputPath', (Join-Path $dir 'out'), '-TargetFormat', 'WebP',
              '-Profile', 'photo', '-MinGainPercent', '0', '-LogDirectory', $log, '-ManifestDirectory', $manifest, '-VipsPath', $Vips)
        }
    } while ($false)

    do {
        $adir = Join-Path $WorkRoot 'manifest-audio'
        $asrc = Join-Path $adir 'src'; $aout = Join-Path $adir 'out'
        New-Item -ItemType Directory -Path $asrc, $aout -Force | Out-Null
        & $Ffmpeg -v error -nostdin -y -f lavfi -i 'sine=frequency=440:duration=2:sample_rate=48000' -ac 2 (Join-Path $asrc 'tone.wav') 2>&1 | Out-Null
        Test-ManifestStaysInMainDir -Name 'audio' -Script $AudioScript -Product (Join-Path $aout 'tone.archive.flac') -Suffix '.audio-batch.json' -ArgumentBuilder {
            param($dir, $manifest, $log)
            @('-InputPath', (Join-Path $dir 'src'), '-OutputPath', (Join-Path $dir 'out'), '-OutputMode', 'external',
              '-Preset', 'archive', '-LogDir', $log, '-ManifestDirectory', $manifest)
        }
    } while ($false)
}
finally {
    if (-not $KeepArtifacts) {
        try { Remove-Item -LiteralPath $WorkRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
}

$total = $script:Pass + $script:Fail
Write-Host ""
if ($script:Fail -eq 0) {
    Write-Host "日志落点回归：PASS $($script:Pass) / FAIL 0（共 $total 项）" -ForegroundColor Green
    exit 0
}
Write-Host "日志落点回归：PASS $($script:Pass) / FAIL $($script:Fail)（共 $total 项）" -ForegroundColor Red
if (-not $KeepArtifacts) { Write-Host "临时目录已清理（加 -KeepArtifacts 可保留）。" }
exit 1

# TEST-COUNT: 47
