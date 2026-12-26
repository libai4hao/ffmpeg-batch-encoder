#Requires -Version 7.0
# TEST-COUNT: 34
<#
.SYNOPSIS
    Test-Audio-Encode.ps1 — V3.23.0 音频引擎编码/验证/发布测试（Task 4）。
.DESCRIPTION
    用 ffmpeg 生成小素材，断言 Compress-Audio.ps1 的编码管线（技术方案 §9.2/§9.3/§10.2）：
    archive 真编码 + framemd5 无损验证 + <base>.archive.flac 发布 + sidecar；
    external 镜像目录结构与 source 源文件旁输出；重跑复用（EXISTS）与无 sidecar 不覆盖
    （UNTRACKED_EXISTING）；收益门槛 SKIPPED_LOW_GAIN 与 LargerThanSource 不发布；
    编码失败清理本 RunId partial 且不动他人 partial；有损预设照常发布；
    attached_pic 封面尽力保留到 FLAC。
#>
[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-audio-encode-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
    [switch]$KeepArtifacts
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$results = [System.Collections.Generic.List[object]]::new()
function Add-Result {
    param([string]$Area, [string]$Check, [string]$Expected, [string]$Actual, [string]$Verdict)
    $script:results.Add([pscustomobject]@{
        Area = $Area; Check = $Check; Expected = $Expected; Actual = $Actual; Verdict = $Verdict
    })
    Write-Host ("  [{0}] {1} :: {2}（期望『{3}』实际『{4}』）" -f $Verdict, $Area, $Check, $Expected, $Actual)
}

function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    Write-Host ("== 用例：{0}" -f $Name)
    try {
        & $Body
    } catch {
        Add-Result -Area $Name -Check '用例执行' -Expected '无异常' -Actual $_.Exception.Message -Verdict 'FAIL'
    }
}

$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$ffprobe = (Get-Command ffprobe -ErrorAction Stop).Source
$engine = Join-Path $PSScriptRoot 'Compress-Audio.ps1'
$pwsh = (Get-Command pwsh -ErrorAction Stop).Source

New-Item -ItemType Directory -Path $WorkDirectory -Force | Out-Null
$WorkDirectory = (Resolve-Path -LiteralPath $WorkDirectory).Path

function Invoke-Engine {
    param([string]$InputPath, [string]$OutputPath, [string]$Preset, [string]$OutputMode,
          [string]$LogDir, [double]$AudioMinGainPercent = -1, [switch]$Overwrite,
          [switch]$ReplaceUntracked, [string]$ManifestDirectory, [string]$ResumeFingerprint)
    $args = [System.Collections.Generic.List[string]]::new()
    $args.Add('-NoLogo'); $args.Add('-NoProfile'); $args.Add('-NonInteractive')
    $args.Add('-ExecutionPolicy'); $args.Add('Bypass')
    $args.Add('-File'); $args.Add($script:engine)
    $args.Add('-InputPath'); $args.Add($InputPath)
    if ($OutputPath) { $args.Add('-OutputPath'); $args.Add($OutputPath) }
    if ($Preset) { $args.Add('-Preset'); $args.Add($Preset) }
    if ($OutputMode) { $args.Add('-OutputMode'); $args.Add($OutputMode) }
    if ($LogDir) { $args.Add('-LogDir'); $args.Add($LogDir) }
    if ($AudioMinGainPercent -ge 0) { $args.Add('-AudioMinGainPercent'); $args.Add("$AudioMinGainPercent") }
    if ($Overwrite) { $args.Add('-Overwrite') }
    if ($ReplaceUntracked) { $args.Add('-ReplaceUntracked') }
    if ($ManifestDirectory) { $args.Add('-ManifestDirectory'); $args.Add($ManifestDirectory) }
    if ($ResumeFingerprint) { $args.Add('-ResumeFingerprint'); $args.Add($ResumeFingerprint) }
    $args.Add('-ExitWithCode')
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $script:pwsh
    foreach ($a in $args) { $psi.ArgumentList.Add($a) }
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $p = [System.Diagnostics.Process]::Start($psi)
    $stdout = $p.StandardOutput.ReadToEnd()
    $stderr = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    return @{ ExitCode = $p.ExitCode; Stdout = $stdout; Stderr = $stderr }
}

function Start-Engine {
    # 与 Invoke-Engine 同一套参数，但不等退出：Run J 要在编码期间改写源文件。
    param([string]$InputPath, [string]$OutputPath, [string]$Preset, [string]$OutputMode, [string]$LogDir,
          [double]$AudioMinGainPercent = -1, [switch]$Overwrite)
    $arguments = [System.Collections.Generic.List[string]]::new()
    $arguments.Add('-NoLogo'); $arguments.Add('-NoProfile'); $arguments.Add('-NonInteractive')
    $arguments.Add('-ExecutionPolicy'); $arguments.Add('Bypass')
    $arguments.Add('-File'); $arguments.Add($script:engine)
    $arguments.Add('-InputPath'); $arguments.Add($InputPath)
    if ($OutputPath) { $arguments.Add('-OutputPath'); $arguments.Add($OutputPath) }
    if ($Preset) { $arguments.Add('-Preset'); $arguments.Add($Preset) }
    if ($OutputMode) { $arguments.Add('-OutputMode'); $arguments.Add($OutputMode) }
    if ($LogDir) { $arguments.Add('-LogDir'); $arguments.Add($LogDir) }
    if ($AudioMinGainPercent -ge 0) { $arguments.Add('-AudioMinGainPercent'); $arguments.Add("$AudioMinGainPercent") }
    if ($Overwrite) { $arguments.Add('-Overwrite') }
    $arguments.Add('-ExitWithCode')
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $script:pwsh
    foreach ($a in $arguments) { $psi.ArgumentList.Add($a) }
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    return [System.Diagnostics.Process]::Start($psi)
}

function Get-ReportRows {
    param([string]$LogRoot)
    $latest = Get-ChildItem -LiteralPath $LogRoot -Filter 'report-audio-*.csv' -File |
        Sort-Object LastWriteTimeUtc | Select-Object -Last 1
    if (-not $latest) { throw "找不到 report-audio-*.csv（目录：$LogRoot）" }
    return @(Import-Csv -LiteralPath $latest.FullName)
}

function Get-RowByFile {
    param([object[]]$Rows, [string]$Name)
    return @($Rows | Where-Object { $_.File -eq $Name } | Select-Object -First 1)
}

function Get-FileSha256 {
    param([string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Get-AudioMd5 {
    param([string]$Path)
    # framemd5 逐流摘要：无损验证的测试侧独立口径（技术方案 §9.3）
    $text = (& $script:ffmpeg -hide_banner -nostdin -v error -i $Path -map 0:a -f framemd5 - 2>$null) -join "`n"
    if ($LASTEXITCODE -ne 0) { throw "framemd5 失败：$Path" }
    return ([regex]::Matches($text, '[0-9a-f]{32}') | ForEach-Object { $_.Value }) -join ','
}

Test-Case '前置：引擎存在' {
    if (Test-Path -LiteralPath $engine) {
        Add-Result -Area '前置' -Check 'Compress-Audio.ps1 存在' -Expected '存在' -Actual '存在' -Verdict 'PASS'
    } else {
        Add-Result -Area '前置' -Check 'Compress-Audio.ps1 存在' -Expected '存在' -Actual '不存在' -Verdict 'FAIL'
    }
}

# ---- 素材生成 ----
# 可压缩 WAV（正弦）：FLAC 收益显著
$inA = Join-Path $WorkDirectory 'inA'
New-Item -ItemType Directory -Path (Join-Path $inA 'music') -Force | Out-Null
$sineWav = Join-Path $inA 'music\sine.wav'
& $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i 'sine=frequency=440:duration=2:sample_rate=44100' -c:a pcm_s16le $sineWav 2>$null
if ($LASTEXITCODE -ne 0) { throw '生成 sine.wav 失败' }

# 白噪声 WAV：FLAC 必变大（LargerThanSource 素材）
$inD = Join-Path $WorkDirectory 'inD'
New-Item -ItemType Directory -Path $inD -Force | Out-Null
$noiseWav = Join-Path $inD 'noise.wav'
& $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i 'anoisesrc=color=white:duration=2:sample_rate=44100:amplitude=0.99' -c:a pcm_s16le $noiseWav 2>$null
if ($LASTEXITCODE -ne 0) { throw '生成 noise.wav 失败' }

# 1MHz 采样率 WAV：ffprobe 可读、FLAC 编码必败（失败清理素材）
$inE = Join-Path $WorkDirectory 'inE'
New-Item -ItemType Directory -Path $inE -Force | Out-Null
$hiWav = Join-Path $inE 'hi1m.wav'
& $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i 'sine=frequency=440:duration=1:sample_rate=1000000' -c:a pcm_s16le $hiWav 2>$null
if ($LASTEXITCODE -ne 0) { throw '生成 hi1m.wav 失败' }

# 带封面（Matroska attachment，ffprobe 报 attached_pic=1）的 PCM 音轨 MKA：
# 封面尽力保留素材（PCM 源保证收益过门槛；普通映射的 mjpeg 视频流不带 attached_pic，不算封面）
$inG = Join-Path $WorkDirectory 'inG'
New-Item -ItemType Directory -Path $inG -Force | Out-Null
$coverJpg = Join-Path $WorkDirectory 'cover.jpg'
& $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i 'testsrc=size=64x64:rate=1:duration=1' -frames:v 1 $coverJpg 2>$null
if ($LASTEXITCODE -ne 0) { throw '生成封面失败' }
$coverMka = Join-Path $inG 'cover.mka'
& $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i 'sine=frequency=440:duration=2:sample_rate=44100' `
    -attach $coverJpg -metadata:s:t mimetype=image/jpeg -c:a pcm_s16le $coverMka 2>$null
if ($LASTEXITCODE -ne 0) { throw '生成 cover.mka 失败' }

# source 模式素材（独立输入根）
$inB = Join-Path $WorkDirectory 'inB'
New-Item -ItemType Directory -Path $inB -Force | Out-Null
Copy-Item $sineWav (Join-Path $inB 'sine.wav')

# 有损预设素材（独立输入根）
$inF = Join-Path $WorkDirectory 'inF'
New-Item -ItemType Directory -Path $inF -Force | Out-Null
Copy-Item $sineWav (Join-Path $inF 'sine.wav')

# ---- Run A：external archive 编码 + 验证 + 发布 ----
$outA = Join-Path $WorkDirectory 'outA'
$logA = Join-Path $WorkDirectory 'logA'
$destA = Join-Path $outA 'music\sine.archive.flac'
$sidecarA = "$destA.audio-batch.json"
$shaA = Get-FileSha256 $sineWav
Test-Case 'Run A：archive 编码发布（external 镜像目录）' {
    $r = Invoke-Engine -InputPath $inA -OutputPath $outA -Preset 'archive' -LogDir $logA
    if ($r.ExitCode -ne 0) {
        Add-Result -Area 'Run A' -Check '引擎退出码' -Expected '0' -Actual "$($r.ExitCode)：$($r.Stderr)" -Verdict 'FAIL'
        return
    }
    Add-Result -Area 'Run A' -Check '引擎退出码' -Expected '0' -Actual '0' -Verdict 'PASS'

    $exists = Test-Path -LiteralPath $destA
    Add-Result -Area 'Run A' -Check '镜像目录产物 <base>.archive.flac' -Expected '存在' `
        -Actual ("$(if ($exists) { '存在' } else { '缺失' })：$destA") -Verdict ($(if ($exists) { 'PASS' } else { 'FAIL' }))

    $rows = Get-ReportRows -LogRoot $logA
    $row = Get-RowByFile $rows 'sine.wav'
    $rowOk = $row -and $row.Status -eq 'COMPLETED' -and [long]$row.OutputBytes -gt 0 -and [double]$row.GainPercent -gt 0
    Add-Result -Area 'Run A' -Check '行状态 COMPLETED + OutputBytes/GainPercent' -Expected 'COMPLETED 且 >0' `
        -Actual ("$(if ($row) { $row.Status + ' out=' + $row.OutputBytes + ' gain=' + $row.GainPercent } else { '无行' })") `
        -Verdict ($(if ($rowOk) { 'PASS' } else { 'FAIL' }))

    $sidecarOk = $false; $sidecarDetail = '缺失'
    if (Test-Path -LiteralPath $sidecarA) {
        $sc = Get-Content -LiteralPath $sidecarA -Raw | ConvertFrom-Json
        $missing = @(
            'outputMode', 'preset', 'runId', 'codec', 'sampleRate', 'channels', 'bitDepth', 'validationLevel',
            'source.fullPath', 'source.sha256', 'output.fileName', 'output.length'
        ) | Where-Object {
            $parts = $_.Split('.')
            $v = $sc
            foreach ($p in $parts) { $v = $v.$p }
            $null -eq $v -or '' -eq "$v"
        }
        $sidecarOk = (@($missing).Count -eq 0) -and $sc.outputMode -eq 'external' -and $sc.validationLevel -eq 'FULL_DECODE' -and $sc.source.sha256 -eq $script:shaA
        $sidecarDetail = "缺字段：$(@($missing) -join ',')"
    }
    Add-Result -Area 'Run A' -Check 'sidecar 字段齐全（outputMode/source/output/runId/…）' -Expected '齐全且 external/FULL_DECODE' `
        -Actual $sidecarDetail -Verdict ($(if ($sidecarOk) { 'PASS' } else { 'FAIL' }))

    $md5Ok = $false; $md5Detail = '产物缺失'
    if ($exists) {
        $srcMd5 = Get-AudioMd5 $script:sineWav
        $outMd5 = Get-AudioMd5 $script:destA
        $md5Ok = ($srcMd5 -eq $outMd5) -and ($srcMd5.Length -gt 0)
        $md5Detail = "$(if ($md5Ok) { '逐流一致' } else { '不一致' })"
    }
    Add-Result -Area 'Run A' -Check '测试侧独立 framemd5 源/输出一致' -Expected '逐流一致' -Actual $md5Detail `
        -Verdict ($(if ($md5Ok) { 'PASS' } else { 'FAIL' }))

    $csvOk = [bool](Get-ChildItem -LiteralPath $logA -Filter 'report-audio-*.csv' -File -ErrorAction SilentlyContinue)
    $jsonlOk = [bool](Get-ChildItem -LiteralPath $logA -Filter 'events-audio-*.jsonl' -File -ErrorAction SilentlyContinue)
    $summaryOk = [bool](Get-ChildItem -LiteralPath $logA -Filter 'summary-audio-*.json' -File -ErrorAction SilentlyContinue)
    Add-Result -Area 'Run A' -Check 'CSV/JSONL/summary 三件套生成' -Expected '全部存在' `
        -Actual "csv=$csvOk jsonl=$jsonlOk summary=$summaryOk" `
        -Verdict ($(if ($csvOk -and $jsonlOk -and $summaryOk) { 'PASS' } else { 'FAIL' }))
}

Test-Case 'Run A2：原样重跑 → sidecar 匹配复用' {
    $script:bytesA1 = (Get-Item -LiteralPath $destA).Length
    $r = Invoke-Engine -InputPath $inA -OutputPath $outA -Preset 'archive' -LogDir $logA
    $row = $null
    if ($r.ExitCode -eq 0) { $row = Get-RowByFile (Get-ReportRows -LogRoot $logA) 'sine.wav' }
    $bytesA2 = (Get-Item -LiteralPath $destA).Length
    $ok = $r.ExitCode -eq 0 -and $row -and $row.Status -eq 'SKIPPED_EXISTS' -and $bytesA2 -eq $script:bytesA1
    Add-Result -Area 'Run A2' -Check '重跑复用且产物字节不变' -Expected 'exit=0 SKIPPED_EXISTS 字节不变' `
        -Actual ("$(if ($row) { $row.Status } else { 'exit=' + $r.ExitCode }) bytes=$bytesA2") `
        -Verdict ($(if ($ok) { 'PASS' } else { 'FAIL' }))
}

Test-Case 'Run A3：删 sidecar 重跑 → 不覆盖无主产物' {
    Remove-Item -LiteralPath $sidecarA -Force
    $r = Invoke-Engine -InputPath $inA -OutputPath $outA -Preset 'archive' -LogDir $logA
    $row = $null
    if ($r.ExitCode -ne 0) { $row = Get-RowByFile (Get-ReportRows -LogRoot $logA) 'sine.wav' }
    $bytesA3 = (Get-Item -LiteralPath $destA).Length
    $ok = $r.ExitCode -ne 0 -and $row -and $row.Status -eq 'SKIPPED_UNTRACKED_EXISTING' -and $bytesA3 -eq $script:bytesA1
    Add-Result -Area 'Run A3' -Check '无 sidecar 产物不覆盖且 exit=1' -Expected 'SKIPPED_UNTRACKED_EXISTING 字节不变 exit=1' `
        -Actual ("$(if ($row) { $row.Status } else { 'exit=' + $r.ExitCode }) bytes=$bytesA3 exit=$($r.ExitCode)") `
        -Verdict ($(if ($ok) { 'PASS' } else { 'FAIL' }))
}

Test-Case 'Run A4：-Overwrite 覆盖发布，产物与 sidecar 一起更新' {
    # V3.29.19：覆盖发布走 lib\Fbe.Common.ps1 的 Publish-FileAtomically（Replace / 备份回退 / 回滚）。
    # 源换成 660Hz：时长与采样格式不变 → 同字节数，产物内容必须真的变。
    $shaBefore = Get-FileSha256 $destA
    $bytesBefore = (Get-Item -LiteralPath $destA).Length
    & $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i 'sine=frequency=660:duration=2:sample_rate=44100' -c:a pcm_s16le $sineWav 2>$null
    if ($LASTEXITCODE -ne 0) { throw '生成 660Hz sine.wav 失败' }
    $srcSha = Get-FileSha256 $sineWav
    $r = Invoke-Engine -InputPath $inA -OutputPath $outA -Preset 'archive' -LogDir $logA -Overwrite
    $row = $null
    if ($r.ExitCode -eq 0) { $row = Get-RowByFile (Get-ReportRows -LogRoot $logA) 'sine.wav' }
    $shaAfter = Get-FileSha256 $destA
    $sc = $null
    if (Test-Path -LiteralPath $sidecarA) { $sc = Get-Content -LiteralPath $sidecarA -Raw | ConvertFrom-Json }
    $backups = @(Get-ChildItem -LiteralPath $outA -Recurse -Filter '*.fbe-bak-*' -File -ErrorAction SilentlyContinue)
    $ok = $r.ExitCode -eq 0 -and $row -and $row.Status -eq 'COMPLETED' -and $shaAfter -ne $shaBefore `
        -and $sc -and $sc.source.sha256 -eq $srcSha -and $backups.Count -eq 0
    Add-Result -Area 'Run A4' -Check '覆盖发布：产物内容变了、sidecar 记新源、无备份残留' `
        -Expected 'COMPLETED 且产物哈希变化、sidecar=源哈希、0 备份' `
        -Actual ("$(if ($row) { $row.Status } else { 'exit=' + $r.ExitCode }) changed=$($shaAfter -ne $shaBefore) " +
                 "sidecar匹配=$($sc -and $sc.source.sha256 -eq $srcSha) bak=$($backups.Count)") `
        -Verdict ($(if ($ok) { 'PASS' } else { 'FAIL' }))
}

# ---- Run B：source 模式输出到源文件旁 ----
Test-Case 'Run B：source 模式 <base>.archive.flac 落源目录' {
    $r = Invoke-Engine -InputPath (Join-Path $inB 'sine.wav') -OutputMode 'source' -Preset 'archive' -LogDir (Join-Path $WorkDirectory 'logB')
    $dest = Join-Path $inB 'sine.archive.flac'
    $row = $null
    if ($r.ExitCode -eq 0) { $row = Get-RowByFile (Get-ReportRows -LogRoot (Join-Path $WorkDirectory 'logB')) 'sine.wav' }
    $exists = Test-Path -LiteralPath $dest
    $sc = $null
    if (Test-Path -LiteralPath "$dest.audio-batch.json") { $sc = Get-Content -LiteralPath "$dest.audio-batch.json" -Raw | ConvertFrom-Json }
    $ok = $r.ExitCode -eq 0 -and $exists -and $row -and $row.Status -eq 'COMPLETED' -and $sc -and $sc.outputMode -eq 'source'
    Add-Result -Area 'Run B' -Check '源目录产物 + sidecar outputMode=source' -Expected 'COMPLETED 且 outputMode=source' `
        -Actual ("$(if ($row) { $row.Status } else { 'exit=' + $r.ExitCode }) exists=$exists mode=$($(if ($sc) { $sc.outputMode } else { '无sidecar' }))") `
        -Verdict ($(if ($ok) { 'PASS' } else { 'FAIL' }))
}

# ---- Run C：收益门槛 ----
Test-Case 'Run C：AudioMinGainPercent=99 → SKIPPED_LOW_GAIN' {
    $out = Join-Path $WorkDirectory 'outC'; $log = Join-Path $WorkDirectory 'logC'
    $shaBefore = Get-FileSha256 $sineWav
    $r = Invoke-Engine -InputPath $inA -OutputPath $out -Preset 'archive' -LogDir $log -AudioMinGainPercent 99
    $row = $null
    if ($r.ExitCode -eq 0) { $row = Get-RowByFile (Get-ReportRows -LogRoot $log) 'sine.wav' }
    $produced = @(Get-ChildItem -LiteralPath $out -Recurse -File -ErrorAction SilentlyContinue)
    $partials = @($produced | Where-Object Name -match '\.partial\.')
    $shaAfter = Get-FileSha256 $sineWav
    $ok = $row -and $row.Status -eq 'SKIPPED_LOW_GAIN' -and $produced.Count -eq 0 -and $partials.Count -eq 0 -and $shaAfter -eq $shaBefore
    Add-Result -Area 'Run C' -Check '门槛不过不发布不留 partial 源不动' -Expected 'SKIPPED_LOW_GAIN 0产物' `
        -Actual ("$(if ($row) { $row.Status } else { '无行' }) 产物=$($produced.Count) partial=$($partials.Count) 源不变=$($shaAfter -eq $shaBefore)") `
        -Verdict ($(if ($ok) { 'PASS' } else { 'FAIL' }))
}

# ---- Run D：输出变大不发布 ----
Test-Case 'Run D：白噪声 FLAC 变大 → SKIPPED_LOW_GAIN + LargerThanSource' {
    $out = Join-Path $WorkDirectory 'outD'; $log = Join-Path $WorkDirectory 'logD'
    $shaBefore = Get-FileSha256 $noiseWav
    $r = Invoke-Engine -InputPath $inD -OutputPath $out -Preset 'archive' -LogDir $log
    $row = $null
    if ($r.ExitCode -eq 0) { $row = Get-RowByFile (Get-ReportRows -LogRoot $log) 'noise.wav' }
    $produced = @(Get-ChildItem -LiteralPath $out -Recurse -File -ErrorAction SilentlyContinue)
    $shaAfter = Get-FileSha256 $noiseWav
    $ok = $row -and $row.Status -eq 'SKIPPED_LOW_GAIN' -and $row.LargerThanSource -eq 'True' -and $produced.Count -eq 0 -and $shaAfter -eq $shaBefore
    Add-Result -Area 'Run D' -Check '变大不发布且 LargerThanSource=True' -Expected 'SKIPPED_LOW_GAIN LargerThanSource=True' `
        -Actual ("$(if ($row) { $row.Status + ' larger=' + $row.LargerThanSource } else { '无行' }) 产物=$($produced.Count) 源不变=$($shaAfter -eq $shaBefore)") `
        -Verdict ($(if ($ok) { 'PASS' } else { 'FAIL' }))
}

# ---- Run E：编码失败清理本 RunId partial ----
Test-Case 'Run E：1MHz WAV 编码失败 → FAILED + 只清自己的 partial' {
    $out = Join-Path $WorkDirectory 'outE'; $log = Join-Path $WorkDirectory 'logE'
    New-Item -ItemType Directory -Path $out -Force | Out-Null
    # 他人 RunId 的 partial：引擎失败清理时必须幸存
    $decoy = Join-Path $out 'decoy.archive.flac.partial.ffffffffffffffffffffffffffffffff.flac'
    [IO.File]::WriteAllText($decoy, 'decoy')
    $shaBefore = Get-FileSha256 $hiWav
    $r = Invoke-Engine -InputPath $inE -OutputPath $out -Preset 'archive' -LogDir $log
    $row = $null
    if ($r.ExitCode -ne 0) { $row = Get-RowByFile (Get-ReportRows -LogRoot $log) 'hi1m.wav' }
    $leftovers = @(Get-ChildItem -LiteralPath $out -Recurse -File -Filter '*.partial.*' -ErrorAction SilentlyContinue)
    $decoyAlive = Test-Path -LiteralPath $decoy
    $shaAfter = Get-FileSha256 $hiWav
    $ok = $r.ExitCode -eq 1 -and $row -and $row.Status -eq 'FAILED' -and $leftovers.Count -eq 1 -and $decoyAlive -and $shaAfter -eq $shaBefore
    Add-Result -Area 'Run E' -Check 'FAILED exit=1 自己 partial 已清 decoy 幸存' -Expected 'FAILED exit=1 仅剩 decoy' `
        -Actual ("$(if ($row) { $row.Status } else { '无行' }) exit=$($r.ExitCode) 剩余partial=$($leftovers.Count) decoy存活=$decoyAlive 源不变=$($shaAfter -eq $shaBefore)") `
        -Verdict ($(if ($ok) { 'PASS' } else { 'FAIL' }))
}

# ---- Run P：批量里一个坏文件不中断其余（复审"零覆盖"第 5 条的落地用例）----
# 复审原话是"音频主循环 per-file 异常隔离只测了单文件清理，没测一个抛异常其余继续"。
# 这里刻意把必失败的文件排在最前（a-bad.wav 按名称先处理）：若主循环没有 per-file 隔离，
# 后面两个好文件根本轮不到，报表也不会落盘，断言会同时在三处报红。
Test-Case 'Run P：批量首文件必失败，其余照常编码、报表照落盘' {
    $inP = Join-Path $WorkDirectory 'inP'
    New-Item -ItemType Directory -Path $inP -Force | Out-Null
    Copy-Item -LiteralPath $hiWav -Destination (Join-Path $inP 'a-bad.wav')
    Copy-Item -LiteralPath $sineWav -Destination (Join-Path $inP 'b-good.wav')
    Copy-Item -LiteralPath $sineWav -Destination (Join-Path $inP 'c-good.wav')
    $outP = Join-Path $WorkDirectory 'outK'; $logP = Join-Path $WorkDirectory 'logK'
    New-Item -ItemType Directory -Path $outP -Force | Out-Null
    $r = Invoke-Engine -InputPath $inP -OutputPath $outP -Preset 'archive' -LogDir $logP
    $rows = @()
    try { $rows = Get-ReportRows -LogRoot $logP } catch { $rows = @() }
    $badRow = Get-RowByFile $rows 'a-bad.wav'
    $good1 = Get-RowByFile $rows 'b-good.wav'
    $good2 = Get-RowByFile $rows 'c-good.wav'
    $published = @(Get-ChildItem -LiteralPath $outP -Recurse -File -Filter '*.archive.flac' -ErrorAction SilentlyContinue)
    $ok = $r.ExitCode -eq 1 -and $rows.Count -eq 3 `
        -and $badRow -and $badRow.Status -eq 'FAILED' `
        -and $good1 -and $good1.Status -eq 'COMPLETED' -and [long]$good1.OutputBytes -gt 0 `
        -and $good2 -and $good2.Status -eq 'COMPLETED' -and [long]$good2.OutputBytes -gt 0 `
        -and $published.Count -eq 2
    Add-Result -Area 'Run P' -Check '首个文件 FAILED 不中断，后两个照常发布，报表 3 行' -Expected 'exit=1 3 行 2 个 COMPLETED' `
        -Actual ("exit=$($r.ExitCode) 行数=$($rows.Count) bad=$(if ($badRow) { $badRow.Status } else { '无行' }) good=$(@($good1, $good2 | Where-Object { $_ -and $_.Status -eq 'COMPLETED' }).Count) 产物=$($published.Count)") `
        -Verdict ($(if ($ok) { 'PASS' } else { 'FAIL' }))
}

# ---- Run F：有损预设照常发布 ----
Test-Case 'Run F：portable-aac → <base>.portable.m4a 发布' {
    $out = Join-Path $WorkDirectory 'outF'; $log = Join-Path $WorkDirectory 'logF'
    $r = Invoke-Engine -InputPath $inF -OutputPath $out -Preset 'portable-aac' -LogDir $log
    $dest = Join-Path $out 'sine.portable.m4a'
    $row = $null
    if ($r.ExitCode -eq 0) { $row = Get-RowByFile (Get-ReportRows -LogRoot $log) 'sine.wav' }
    $exists = Test-Path -LiteralPath $dest
    $sc = $null
    if (Test-Path -LiteralPath "$dest.audio-batch.json") { $sc = Get-Content -LiteralPath "$dest.audio-batch.json" -Raw | ConvertFrom-Json }
    $ok = $r.ExitCode -eq 0 -and $exists -and $row -and $row.Status -eq 'COMPLETED' -and $sc -and $sc.preset -eq 'portable-aac' -and $sc.validationLevel -eq 'FULL_DECODE'
    Add-Result -Area 'Run F' -Check '有损发布 + sidecar preset/validationLevel' -Expected 'COMPLETED portable-aac/FULL_DECODE' `
        -Actual ("$(if ($row) { $row.Status } else { 'exit=' + $r.ExitCode }) exists=$exists preset=$($(if ($sc) { $sc.preset } else { '无sidecar' }))") `
        -Verdict ($(if ($ok) { 'PASS' } else { 'FAIL' }))
}

# ---- Run G：attached_pic 尽力保留 ----
Test-Case 'Run G：MKA 封面 → FLAC 尽力保留 attached_pic' {
    $out = Join-Path $WorkDirectory 'outG'; $log = Join-Path $WorkDirectory 'logG'
    $r = Invoke-Engine -InputPath $inG -OutputPath $out -Preset 'archive' -LogDir $log
    $dest = Join-Path $out 'cover.archive.flac'
    $row = $null
    if ($r.ExitCode -eq 0) { $row = Get-RowByFile (Get-ReportRows -LogRoot $log) 'cover.mka' }
    $picKept = $false
    if (Test-Path -LiteralPath $dest) {
        $json = & $script:ffprobe -v error -print_format json -show_streams $dest 2>$null | Out-String
        $doc = $json | ConvertFrom-Json
        $picKept = @(@($doc.streams) | Where-Object { $_.disposition.attached_pic -eq 1 }).Count -gt 0
    }
    $ok = $r.ExitCode -eq 0 -and $row -and $row.Status -eq 'COMPLETED' -and $picKept
    Add-Result -Area 'Run G' -Check '封面保留到输出 FLAC' -Expected 'COMPLETED 且输出含 attached_pic 流' `
        -Actual ("$(if ($row) { $row.Status } else { 'exit=' + $r.ExitCode }) 封面保留=$picKept") `
        -Verdict ($(if ($ok) { 'PASS' } else { 'FAIL' }))
}

# ---- Run H：输出路径冲突预检（PRD §5.4 #5：.aiff/.aif 同 base 同映射 → 编码前终止）----
$inH = Join-Path $WorkDirectory 'inH'
New-Item -ItemType Directory -Path $inH -Force | Out-Null
$aiffA = Join-Path $inH 'a.aiff'; $aiffB = Join-Path $inH 'a.aif'
& $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i 'sine=frequency=440:duration=1:sample_rate=44100' -c:a pcm_s16be $aiffA 2>$null
& $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i 'sine=frequency=660:duration=1:sample_rate=44100' -c:a pcm_s16be $aiffB 2>$null
Test-Case 'Run H：a.aiff + a.aif 同目录 → 冲突预检在编码前终止' {
    $out = Join-Path $WorkDirectory 'outH'; $log = Join-Path $WorkDirectory 'logH'
    $r = Invoke-Engine -InputPath $inH -OutputPath $out -Preset 'archive' -LogDir $log
    $produced = @(Get-ChildItem -LiteralPath $out -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.FullName -notmatch '\\_logs\\' })
    $text = $r.Stdout + $r.Stderr
    $ok = $r.ExitCode -ne 0 -and $text -match '冲突' -and $produced.Count -eq 0
    Add-Result -Area 'Run H' -Check '冲突预检：exit≠0、输出含「冲突」、0 产物' -Expected '编码前终止且 0 产物' `
        -Actual ("exit=$($r.ExitCode) 冲突=$($text -match '冲突') 产物=$($produced.Count)") `
        -Verdict ($(if ($ok) { 'PASS' } else { 'FAIL' }))
}

# ---- Run I：多音轨源真编码 → FAILED 并写明 FLAC 单轨限制（技术方案 §9.2 多音轨条目）----
$inI = Join-Path $WorkDirectory 'inI'
New-Item -ItemType Directory -Path $inI -Force | Out-Null
$multiMka = Join-Path $inI 'multi.mka'
& $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i 'sine=frequency=440:duration=1:sample_rate=44100' -f lavfi -i 'sine=frequency=660:duration=1:sample_rate=44100' -map 0:a -map 1:a -c:a flac $multiMka 2>$null
if ($LASTEXITCODE -ne 0) { throw '生成 multi.mka 失败' }
Test-Case 'Run I：双 FLAC 轨 MKA 真编码 → FAILED 原因含「多音频轨」' {
    $out = Join-Path $WorkDirectory 'outI'; $log = Join-Path $WorkDirectory 'logI'
    $r = Invoke-Engine -InputPath $inI -OutputPath $out -Preset 'archive' -LogDir $log
    $row = $null
    if ($r.ExitCode -ne 0 -or $true) { $row = Get-RowByFile (Get-ReportRows -LogRoot $log) 'multi.mka' }
    $partials = @(Get-ChildItem -LiteralPath $out -Recurse -File -ErrorAction SilentlyContinue | Where-Object Name -match '\.partial\.')
    $ok = $r.ExitCode -eq 1 -and $row -and $row.Status -eq 'FAILED' -and $row.Reason -match '多音频轨' -and $partials.Count -eq 0
    Add-Result -Area 'Run I' -Check '多音轨 FAILED：exit=1、Reason 含多音频轨、0 partial' -Expected 'FAILED 且 0 partial' `
        -Actual ("exit=$($r.ExitCode) $(if ($row) { $row.Status + ' / ' + $row.Reason } else { '无行' }) partial=$($partials.Count)") `
        -Verdict ($(if ($ok) { 'PASS' } else { 'FAIL' }))
}

# ---- Run J：编码期间源被"同长度同时间戳"改写 → 默认路径被源读锁挡住（V3.29.19 / V3.29.147）----
# V3.29.19 起靠"编码前哈希 + 发布前再比一次"识破同长度同 mtime 改写；V3.29.147 在此之上先持源文件
# 读锁（FileShare.Read），把"编码期间被改写"变成"写不进去"：外部覆盖/写入收到共享冲突，源保持原样，
# 产物照常发布。没拿到读锁时（源已被写占用）仍退回发布前二次复核——那种情况下连哈希都读不动，按既有
# 语义 FAILED 并记 source-lock-unavailable（见 Run T）。
$inJ = Join-Path $WorkDirectory 'inJ'
New-Item -ItemType Directory -Path $inJ -Force | Out-Null
$srcJ = Join-Path $inJ 'long.wav'
& $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i 'sine=frequency=440:duration=240:sample_rate=44100' -c:a pcm_s16le $srcJ 2>$null
if ($LASTEXITCODE -ne 0) { throw '生成 long.wav 失败' }
$replacementJ = Join-Path $WorkDirectory 'long-replacement.wav'
& $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i 'sine=frequency=330:duration=240:sample_rate=44100' -c:a pcm_s16le $replacementJ 2>$null
if ($LASTEXITCODE -ne 0) { throw '生成 long-replacement.wav 失败' }
$srcSizeJ = (Get-Item -LiteralPath $srcJ).Length
Test-Case 'Run J：编码期间外部同长度同时间戳改写被源读锁挡住 → 源不变、照常发布' {
    $out = Join-Path $WorkDirectory 'outJ'; $log = Join-Path $WorkDirectory 'logJ'
    $originalMtime = (Get-Item -LiteralPath $srcJ).LastWriteTimeUtc
    $shaBefore = Get-FileSha256 $srcJ
    $p = Start-Engine -InputPath $inJ -OutputPath $out -Preset 'portable-aac' -LogDir $log
    $blocked = $false
    $overwrote = $false
    $sawPartial = $false
    $deadline = [DateTime]::UtcNow.AddSeconds(180)
    while (-not $p.HasExited -and [DateTime]::UtcNow -lt $deadline -and -not $blocked -and -not $overwrote) {
        if (-not $sawPartial) {
            $sawPartial = [bool](Get-ChildItem -LiteralPath $out -Recurse -Filter '*.partial.*' -File -ErrorAction SilentlyContinue |
                Select-Object -First 1)
        }
        if ($sawPartial) {
            try {
                Copy-Item -LiteralPath $replacementJ -Destination $srcJ -Force
                $overwrote = $true
            } catch { $blocked = $true }
        }
        Start-Sleep -Milliseconds 20
    }
    $p.WaitForExit()
    $text = $p.StandardOutput.ReadToEnd() + $p.StandardError.ReadToEnd()
    $code = $p.ExitCode
    $row = Get-RowByFile (Get-ReportRows -LogRoot $log) 'long.wav'
    $dest = Join-Path $out 'long.portable.m4a'
    $partials = @(Get-ChildItem -LiteralPath $out -Recurse -File -ErrorAction SilentlyContinue | Where-Object Name -match '\.partial\.')
    $sizeAfter = (Get-Item -LiteralPath $srcJ).Length
    $mtimeAfter = (Get-Item -LiteralPath $srcJ).LastWriteTimeUtc
    $shaAfter = Get-FileSha256 $srcJ
    $eventsFileJ = Get-ChildItem -LiteralPath $log -Filter 'events-audio-*.jsonl' -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTimeUtc | Select-Object -Last 1
    $eventsJ = if ($eventsFileJ) { Get-Content -LiteralPath $eventsFileJ.FullName -Raw -Encoding UTF8 } else { '' }
    $lockOk = $eventsJ -match '"event":"source-lock-acquired"'
    $ok = $sawPartial -and $blocked -and -not $overwrote -and $sizeAfter -eq $srcSizeJ `
        -and $mtimeAfter -eq $originalMtime -and $shaAfter -eq $shaBefore `
        -and $code -eq 0 -and $row -and $row.Status -eq 'COMPLETED' -and (Test-Path -LiteralPath $dest) -and $partials.Count -eq 0 -and $lockOk
    Add-Result -Area 'Run J' -Check '编码期外部改写被源读锁挡住：源哈希不变、照常 COMPLETED、无残留' `
        -Expected 'blocked=True、源哈希不变、COMPLETED、有产物、0 partial、事件 source-lock-acquired' `
        -Actual ("见到partial=$sawPartial 被挡=$blocked 覆盖成功=$overwrote 源哈希不变=$($shaAfter -eq $shaBefore) " +
                 "exit=$code $(if ($row) { $row.Status + ' / ' + $row.Reason } else { '无行' }) 产物=$(Test-Path -LiteralPath $dest) partial=$($partials.Count) lock=$lockOk") `
        -Verdict ($(if ($ok) { 'PASS' } else { 'FAIL' }))
    if (-not $ok -and $text) { Write-Host ($text.Substring(0, [math]::Min(600, $text.Length))) }
}
# ---- Run K：源目录无主同名产物：-Overwrite 不覆盖，-ReplaceUntracked 才替换（V3.29.20）----
Test-Case 'Run K：源目录无主产物 -Overwrite 不覆盖、-ReplaceUntracked 才替换' {
    $inK = Join-Path $WorkDirectory 'inK'
    New-Item -ItemType Directory -Path $inK -Force | Out-Null
    Copy-Item -LiteralPath $sineWav -Destination (Join-Path $inK 'tone.wav') -Force
    $dest = Join-Path $inK 'tone.archive.flac'
    $sidecar = "$dest.audio-batch.json"

    $r1 = Invoke-Engine -InputPath $inK -OutputMode 'source' -Preset 'archive' -LogDir (Join-Path $WorkDirectory 'logK1')
    $firstOk = (Test-Path -LiteralPath $dest) -and (Test-Path -LiteralPath $sidecar)

    # 抹掉来源清单，把产物换成"别人的同名文件"：大小/内容都不同，且不是可解码音频。
    Remove-Item -LiteralPath $sidecar -Force -ErrorAction SilentlyContinue
    Set-Content -LiteralPath $dest -Value 'not-our-product' -NoNewline
    $userBytes = (Get-Item -LiteralPath $dest).Length
    $userHash = Get-FileSha256 $dest

    $r2 = Invoke-Engine -InputPath $inK -OutputMode 'source' -Preset 'archive' -LogDir (Join-Path $WorkDirectory 'logK2') -Overwrite
    $row2 = Get-RowByFile (Get-ReportRows -LogRoot (Join-Path $WorkDirectory 'logK2')) 'tone.wav'
    $untouched = (Get-FileSha256 $dest) -eq $userHash

    $r3 = Invoke-Engine -InputPath $inK -OutputMode 'source' -Preset 'archive' -LogDir (Join-Path $WorkDirectory 'logK3') -Overwrite -ReplaceUntracked
    $row3 = Get-RowByFile (Get-ReportRows -LogRoot (Join-Path $WorkDirectory 'logK3')) 'tone.wav'
    $replaced = (Get-FileSha256 $dest) -ne $userHash -and (Test-Path -LiteralPath $sidecar)

    # 需要人看一眼的跳过（SKIPPED_*_EXISTING）按引擎口径是 exit 1，不是 0。
    $ok = $firstOk -and $r2.ExitCode -eq 1 -and $row2 -and $row2.Status -eq 'SKIPPED_UNTRACKED_EXISTING' -and $untouched `
        -and $r3.ExitCode -eq 0 -and $row3 -and $row3.Status -eq 'COMPLETED' -and $replaced
    Add-Result -Area 'Run K' -Check '无主同名产物：-Overwrite 跳过、-ReplaceUntracked 替换' `
        -Expected 'SKIPPED_UNTRACKED_EXISTING → COMPLETED' `
        -Actual ("首发=$firstOk 二次=$(if ($row2) { $row2.Status } else { 'exit=' + $r2.ExitCode }) 原文件未动=$untouched " +
                 "三次=$(if ($row3) { $row3.Status } else { 'exit=' + $r3.ExitCode }) 已替换=$replaced 用户文件=$userBytes 字节") `
        -Verdict ($(if ($ok) { 'PASS' } else { 'FAIL' }))
}

# ---- Run L：-ManifestDirectory 把 sidecar 集中存放（V3.29.20）----
Test-Case 'Run L：-ManifestDirectory 集中清单，产物旁不再写 sidecar' {
    $inL = Join-Path $WorkDirectory 'inL'
    New-Item -ItemType Directory -Path $inL -Force | Out-Null
    Copy-Item -LiteralPath $sineWav -Destination (Join-Path $inL 'tone.wav') -Force
    $manL = Join-Path $WorkDirectory 'manifestsL'
    $r = Invoke-Engine -InputPath $inL -OutputMode 'source' -Preset 'archive' -LogDir (Join-Path $WorkDirectory 'logL') -ManifestDirectory $manL
    $dest = Join-Path $inL 'tone.archive.flac'
    $central = @(Get-ChildItem -LiteralPath $manL -Filter '*.audio-batch.json' -File -ErrorAction SilentlyContinue)
    $beside = Test-Path -LiteralPath "$dest.audio-batch.json"
    $ok = $r.ExitCode -eq 0 -and (Test-Path -LiteralPath $dest) -and $central.Count -eq 1 -and -not $beside
    Add-Result -Area 'Run L' -Check '清单落到指定目录、产物旁无 sidecar' `
        -Expected '1 份集中清单 + 0 份旁路清单' `
        -Actual ("集中=$($central.Count) 旁路=$beside exit=$($r.ExitCode)") `
        -Verdict ($(if ($ok) { 'PASS' } else { 'FAIL' }))
}

# ---- Run M：旧 sidecar 在产物旁、清单已集中 → 续跑仍判 SKIPPED_EXISTS（V3.29.21）----
# 3.29.20 把清单改成集中存放却没有读回退：升级后第一次续跑，旧产物会被当成"无主"。
Test-Case 'Run M：旁车旧清单仍在、集中目录为空 → 续跑复用不判无主' {
    $inM = Join-Path $WorkDirectory 'inM'
    New-Item -ItemType Directory -Path $inM -Force | Out-Null
    Copy-Item -LiteralPath $sineWav -Destination (Join-Path $inM 'tone.wav') -Force
    $destM = Join-Path $inM 'tone.archive.flac'
    $legacyM = "$destM.audio-batch.json"
    # 第一次按 V3.29.20 之前的形态跑：清单落在产物旁。
    $r1 = Invoke-Engine -InputPath $inM -OutputMode 'source' -Preset 'archive' -LogDir (Join-Path $WorkDirectory 'logM1')
    $hashM = if (Test-Path -LiteralPath $destM) { Get-FileSha256 $destM } else { '' }
    # 第二次按 3.29.20 的形态跑：清单集中到新目录（空），产物旁的旧 sidecar 还在。
    $manM = Join-Path $WorkDirectory 'manifestsM'
    $r2 = Invoke-Engine -InputPath $inM -OutputMode 'source' -Preset 'archive' -LogDir (Join-Path $WorkDirectory 'logM2') -ManifestDirectory $manM
    $row2 = Get-RowByFile (Get-ReportRows -LogRoot (Join-Path $WorkDirectory 'logM2')) 'tone.wav'
    $hashAfter = if (Test-Path -LiteralPath $destM) { Get-FileSha256 $destM } else { '' }
    $ok = $r1.ExitCode -eq 0 -and (Test-Path -LiteralPath $legacyM) -and $r2.ExitCode -eq 0 `
        -and $row2 -and $row2.Status -eq 'SKIPPED_EXISTS' -and $hashAfter -eq $hashM
    Add-Result -Area 'Run M' -Check '升级后旧旁车清单仍被读到：SKIPPED_EXISTS、产物不动' `
        -Expected 'SKIPPED_EXISTS 字节不变' `
        -Actual ("首发=$($r1.ExitCode) 旁车=$(Test-Path -LiteralPath $legacyM) 二次=$(if ($row2) { $row2.Status } else { 'exit=' + $r2.ExitCode }) 字节不变=$($hashAfter -eq $hashM)") `
        -Verdict ($(if ($ok) { 'PASS' } else { 'FAIL' }))
}

# ---- Run N：集中清单覆盖发布时清掉旁车旧 sidecar（V3.29.21）----
# 不清的话，集中目录被清空后回退会读到"上一版产物"的指纹，把新产物判成 STALE。
Test-Case 'Run N：-ManifestDirectory + -Overwrite 发布后旁车旧清单被清掉' {
    $inN = Join-Path $WorkDirectory 'inN'
    New-Item -ItemType Directory -Path $inN -Force | Out-Null
    Copy-Item -LiteralPath $sineWav -Destination (Join-Path $inN 'tone.wav') -Force
    $destN = Join-Path $inN 'tone.archive.flac'
    $legacyN = "$destN.audio-batch.json"
    $r1 = Invoke-Engine -InputPath $inN -OutputMode 'source' -Preset 'archive' -LogDir (Join-Path $WorkDirectory 'logN1')
    $legacyBefore = Test-Path -LiteralPath $legacyN
    # V3.29.105：首跑的退出码与错误行必须进断言。这里原本写成 `$null = Invoke-Engine ...`，
    # 首跑一旦失败，断言只会给出"旁车=False"——看不出是没编码、编码报错，还是清单没写。
    # V3.29.104 的全量 Tests 里就出过一次这种偶发（单跑 12 次都复现不了），当时因此查不到原因。
    $firstLine = @(($r1.Stderr + "`n" + $r1.Stdout) -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
    Add-Result -Area 'Run N' -Check '首跑落地产物与旁车清单（退出码 0）' `
        -Expected 'exit=0 旁车=True' `
        -Actual ("exit=$($r1.ExitCode) 产物=$(Test-Path -LiteralPath $destN) 旁车=$legacyBefore 首行=$firstLine") `
        -Verdict ($(if ($r1.ExitCode -eq 0 -and $legacyBefore) { 'PASS' } else { 'FAIL' }))
    $manN = Join-Path $WorkDirectory 'manifestsN'
    $r2 = Invoke-Engine -InputPath $inN -OutputMode 'source' -Preset 'archive' -LogDir (Join-Path $WorkDirectory 'logN2') -ManifestDirectory $manN -Overwrite
    $centralN = @(Get-ChildItem -LiteralPath $manN -Filter '*.audio-batch.json' -File -ErrorAction SilentlyContinue)
    $ok = $legacyBefore -and $r1.ExitCode -eq 0 -and $r2.ExitCode -eq 0 -and $centralN.Count -eq 1 -and -not (Test-Path -LiteralPath $legacyN)
    Add-Result -Area 'Run N' -Check '集中发布：1 份集中清单、旁车旧清单已清' `
        -Expected '集中=1 旁车=0' `
        -Actual ("首发旁车=$legacyBefore 集中=$($centralN.Count) 旁车=$(Test-Path -LiteralPath $legacyN) exit=$($r2.ExitCode)") `
        -Verdict ($(if ($ok) { 'PASS' } else { 'FAIL' }))
}

# ---- Run O：续跑口径 metadata（V3.29.34）----
# hash 模式每次续跑都把源整文件读一遍算 SHA-256，几十 GB 的归档库等于每次都做一遍全盘读；
# metadata 只比长度 + mtime。代价是抓不到"同长度同 mtime 的内容改写"，这条要明确可见：
# metadata 产出的 sidecar 不写哈希，切回 hash 时必须判 stale 重编码，而不是拿错口径复用。
Test-Case 'Run O：-ResumeFingerprint metadata 续跑与切回 hash' {
    $inO = Join-Path $WorkDirectory 'inO'
    $outO = Join-Path $WorkDirectory 'outO'
    New-Item -ItemType Directory -Path $inO -Force | Out-Null
    Copy-Item -LiteralPath $sineWav -Destination (Join-Path $inO 'tone.wav') -Force
    $destO = Join-Path $outO 'tone.archive.flac'
    $sidecarO = "$destO.audio-batch.json"
    $r1 = Invoke-Engine -InputPath $inO -OutputPath $outO -Preset 'archive' -LogDir (Join-Path $WorkDirectory 'logO1') -ResumeFingerprint 'metadata'
    $sc = $null
    if (Test-Path -LiteralPath $sidecarO) { $sc = Get-Content -LiteralPath $sidecarO -Raw | ConvertFrom-Json }
    $modeOk = $sc -and [string]$sc.fingerprintMode -eq 'metadata' -and [string]::IsNullOrEmpty([string]$sc.source.sha256)
    $mtimeO = if (Test-Path -LiteralPath $destO) { (Get-Item -LiteralPath $destO).LastWriteTimeUtc } else { [datetime]::MinValue }
    $r2 = Invoke-Engine -InputPath $inO -OutputPath $outO -Preset 'archive' -LogDir (Join-Path $WorkDirectory 'logO2') -ResumeFingerprint 'metadata'
    $row2 = $null
    if ($r2.ExitCode -eq 0) { $row2 = Get-RowByFile (Get-ReportRows -LogRoot (Join-Path $WorkDirectory 'logO2')) 'tone.wav' }
    $reusedOk = $row2 -and $row2.Status -eq 'SKIPPED_EXISTS' -and (Get-Item -LiteralPath $destO).LastWriteTimeUtc -eq $mtimeO
    $r3 = Invoke-Engine -InputPath $inO -OutputPath $outO -Preset 'archive' -LogDir (Join-Path $WorkDirectory 'logO3')
    $row3 = $null
    if ($r3.ExitCode -ne 0) { $row3 = Get-RowByFile (Get-ReportRows -LogRoot (Join-Path $WorkDirectory 'logO3')) 'tone.wav' }
    $staleOk = $row3 -and $row3.Status -eq 'SKIPPED_STALE_EXISTING'
    $ok = $r1.ExitCode -eq 0 -and $modeOk -and $reusedOk -and $staleOk
    Add-Result -Area 'Run O' -Check 'metadata 续跑复用、sidecar 不记哈希、切回 hash 判 stale' `
        -Expected 'COMPLETED + fingerprintMode=metadata/无哈希 + SKIPPED_EXISTS 字节不变 + SKIPPED_STALE_EXISTING' `
        -Actual ("mode=$($(if ($sc) { $sc.fingerprintMode } else { '无sidecar' })) sha空=$($sc -and [string]::IsNullOrEmpty([string]$sc.source.sha256)) " +
                 "复用=$(if ($row2) { $row2.Status } else { 'exit=' + $r2.ExitCode }) stale=$(if ($row3) { $row3.Status } else { 'exit=' + $r3.ExitCode })") `
        -Verdict ($(if ($ok) { 'PASS' } else { 'FAIL' }))
}

function Get-LatestAudioEvents([string]$LogDir) {
    $latest = Get-ChildItem -LiteralPath $LogDir -Filter 'events-audio-*.jsonl' -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTimeUtc | Select-Object -Last 1
    if (-not $latest) { return '' }
    return (Get-Content -LiteralPath $latest.FullName -Raw -Encoding UTF8)
}

function Set-SameSizeSameMtime([string]$Path, [double]$Fraction) {
    $before = Get-Item -LiteralPath $Path
    $mtime = $before.LastWriteTimeUtc
    $bytes = [IO.File]::ReadAllBytes($Path)
    $offset = [int]($bytes.Length * $Fraction)
    for ($i = 0; $i -lt 64 -and ($offset + $i) -lt $bytes.Length; $i++) {
        $bytes[$offset + $i] = [byte](($bytes[$offset + $i] + 128) % 256)
    }
    [IO.File]::WriteAllBytes($Path, $bytes)
    (Get-Item -LiteralPath $Path).LastWriteTimeUtc = $mtime
}

# ---- Run S：-ResumeFingerprint sample 第三档与清单兼容（V3.29.147）----
# sample = 大小 + mtime + 头/中/尾各 1 MiB 抽样内容指纹：慢盘续跑不必整读源文件。
# 兼容规则：sample 产出的 sidecar 只有 source.sampleSha256，切回 hash 必须判 stale；
# hash 产出的 sidecar 在 sample 口径下退回全量哈希复核（至少同等强度），未改动可复用。
Test-Case 'Run S：-ResumeFingerprint sample 续跑与 hash 清单兼容' {
    $inS = Join-Path $WorkDirectory 'inS'
    $outS = Join-Path $WorkDirectory 'outS'
    New-Item -ItemType Directory -Path $inS -Force | Out-Null
    Copy-Item -LiteralPath $sineWav -Destination (Join-Path $inS 'tone.wav') -Force
    $destS = Join-Path $outS 'tone.archive.flac'
    $sidecarS = "$destS.audio-batch.json"
    $logS1 = Join-Path $WorkDirectory 'logS1'; $logS2 = Join-Path $WorkDirectory 'logS2'
    $r1 = Invoke-Engine -InputPath $inS -OutputPath $outS -Preset 'archive' -LogDir $logS1 -ResumeFingerprint 'sample'
    $sc = $null
    if (Test-Path -LiteralPath $sidecarS) { $sc = Get-Content -LiteralPath $sidecarS -Raw | ConvertFrom-Json }
    $sampleSha = if ($sc -and $sc.source.PSObject.Properties['sampleSha256']) { [string]$sc.source.sampleSha256 } else { '' }
    $p1Ok = $r1.ExitCode -eq 0 -and $sc -and [string]$sc.fingerprintMode -eq 'sample' -and
        $sampleSha -match '^[0-9A-Fa-f]{64}$' -and [string]::IsNullOrEmpty([string]$sc.source.sha256)
    Add-Result -Area 'Run S' -Check 'sample 首轮完成且 sidecar 字段正确（mode=sample、有抽样值、全量 sha256 空）' `
        -Expected 'COMPLETED + sample/64位/sha空' `
        -Actual ("exit=$($r1.ExitCode) mode=$(if ($sc) { $sc.fingerprintMode } else { '无sidecar' }) sampleLen=$($sampleSha.Length) sha空=$($sc -and [string]::IsNullOrEmpty([string]$sc.source.sha256))") `
        -Verdict ($(if ($p1Ok) { 'PASS' } else { 'FAIL' }))

    $r2 = Invoke-Engine -InputPath $inS -OutputPath $outS -Preset 'archive' -LogDir $logS2 -ResumeFingerprint 'sample'
    $row2 = Get-RowByFile (Get-ReportRows -LogRoot $logS2) 'tone.wav'
    $p2Ok = $r2.ExitCode -eq 0 -and $row2 -and $row2.Status -eq 'SKIPPED_EXISTS'
    Add-Result -Area 'Run S' -Check 'sample 未改动续跑复用' -Expected 'SKIPPED_EXISTS' `
        -Actual ("exit=$($r2.ExitCode) $(if ($row2) { $row2.Status } else { '无行' })") -Verdict ($(if ($p2Ok) { 'PASS' } else { 'FAIL' }))

    Set-SameSizeSameMtime (Join-Path $inS 'tone.wav') 0.7
    $logS3 = Join-Path $WorkDirectory 'logS3'
    $r3 = Invoke-Engine -InputPath $inS -OutputPath $outS -Preset 'archive' -LogDir $logS3 -ResumeFingerprint 'sample'
    $row3 = Get-RowByFile (Get-ReportRows -LogRoot $logS3) 'tone.wav'
    $p3Ok = $r3.ExitCode -ne 0 -and $row3 -and $row3.Status -eq 'SKIPPED_STALE_EXISTING'
    Add-Result -Area 'Run S' -Check 'sample 同大小同 mtime 篡改判 stale' -Expected 'SKIPPED_STALE_EXISTING' `
        -Actual ("exit=$($r3.ExitCode) $(if ($row3) { $row3.Status + ' / ' + $row3.Reason } else { '无行' })") -Verdict ($(if ($p3Ok) { 'PASS' } else { 'FAIL' }))

    $logS4 = Join-Path $WorkDirectory 'logS4'
    $r4 = Invoke-Engine -InputPath $inS -OutputPath $outS -Preset 'archive' -LogDir $logS4 -ResumeFingerprint 'hash'
    $row4 = Get-RowByFile (Get-ReportRows -LogRoot $logS4) 'tone.wav'
    $p4Ok = $r4.ExitCode -ne 0 -and $row4 -and $row4.Status -eq 'SKIPPED_STALE_EXISTING'
    Add-Result -Area 'Run S' -Check 'sample 产物在 hash 口径下不静默复用（缺全量哈希）' -Expected 'SKIPPED_STALE_EXISTING' `
        -Actual ("exit=$($r4.ExitCode) $(if ($row4) { $row4.Status + ' / ' + $row4.Reason } else { '无行' })") -Verdict ($(if ($p4Ok) { 'PASS' } else { 'FAIL' }))

    # hash 清单在 sample 口径下的兼容：未改动 → 退回全量哈希复核后复用
    $inSc = Join-Path $WorkDirectory 'inSc'; $outSc = Join-Path $WorkDirectory 'outSc'
    New-Item -ItemType Directory -Path $inSc -Force | Out-Null
    Copy-Item -LiteralPath $sineWav -Destination (Join-Path $inSc 'tone.wav') -Force
    $r5a = Invoke-Engine -InputPath $inSc -OutputPath $outSc -Preset 'archive' -LogDir (Join-Path $WorkDirectory 'logS5a')
    $logS5b = Join-Path $WorkDirectory 'logS5b'
    $r5b = Invoke-Engine -InputPath $inSc -OutputPath $outSc -Preset 'archive' -LogDir $logS5b -ResumeFingerprint 'sample'
    $row5 = Get-RowByFile (Get-ReportRows -LogRoot $logS5b) 'tone.wav'
    $p5Ok = $r5a.ExitCode -eq 0 -and $r5b.ExitCode -eq 0 -and $row5 -and $row5.Status -eq 'SKIPPED_EXISTS'
    Add-Result -Area 'Run S' -Check 'hash 清单在 sample 口径下未改动复用' -Expected 'SKIPPED_EXISTS' `
        -Actual ("首发exit=$($r5a.ExitCode) 续跑exit=$($r5b.ExitCode) $(if ($row5) { $row5.Status } else { '无行' })") -Verdict ($(if ($p5Ok) { 'PASS' } else { 'FAIL' }))
}

# ---- Run T：hash 口径源读锁——跳过发布前二次读盘；写占用时记回退事件（V3.29.147）----
Test-Case 'Run T：hash 口径源读锁跳二次哈希、写占用回退与外部写入被挡' {
    $inT = Join-Path $WorkDirectory 'inT'
    $outT = Join-Path $WorkDirectory 'outT'
    New-Item -ItemType Directory -Path $inT -Force | Out-Null
    Copy-Item -LiteralPath $sineWav -Destination (Join-Path $inT 'tone.wav') -Force
    $logT = Join-Path $WorkDirectory 'logT'
    $rT = Invoke-Engine -InputPath $inT -OutputPath $outT -Preset 'archive' -LogDir $logT
    $evT = Get-LatestAudioEvents $logT
    $hasLock = $evT -match '"event":"source-lock-acquired"'
    $hasSkip = $evT -match '"event":"publish-source-rehash-skipped"'
    $t1Ok = $rT.ExitCode -eq 0 -and $hasLock -and $hasSkip -and ($evT -notmatch '"event":"source-lock-unavailable"')
    Add-Result -Area 'Run T' -Check 'hash 正常完成：持源读锁并跳过发布前二次哈希（不再二次全读源）' `
        -Expected 'COMPLETED + source-lock-acquired + publish-source-rehash-skipped，无 unavailable' `
        -Actual ("exit=$($rT.ExitCode) acquired=$hasLock skipped=$hasSkip unavailable=$($evT -match 'source-lock-unavailable')") `
        -Verdict ($(if ($t1Ok) { 'PASS' } else { 'FAIL' }))

    # 引擎同款读锁（Read + FileShare.Read）存在时：外部写入被共享冲突挡住
    $probePath = Join-Path $WorkDirectory 'audio-lock-probe.bin'
    [IO.File]::WriteAllBytes($probePath, [byte[]](1..64))
    $engineLock = [IO.FileStream]::new($probePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    $writeBlocked = $false
    try {
        try { $w = [IO.File]::OpenWrite($probePath); $w.Dispose() } catch { $writeBlocked = $true }
    } finally { $engineLock.Dispose() }
    Add-Result -Area 'Run T' -Check '编码期源读锁阻止外部写入' -Expected 'blocked=True' `
        -Actual ("blocked=$writeBlocked") -Verdict ($(if ($writeBlocked) { 'PASS' } else { 'FAIL' }))

    # 源已被别的程序以读写方式占用：取锁失败记 source-lock-unavailable，按既有语义失败且绝不记 skipped
    $inT2 = Join-Path $WorkDirectory 'inT2'; $outT2 = Join-Path $WorkDirectory 'outT2'; $logT2 = Join-Path $WorkDirectory 'logT2'
    New-Item -ItemType Directory -Path $inT2 -Force | Out-Null
    $srcT2 = Join-Path $inT2 'tone.wav'
    Copy-Item -LiteralPath $sineWav -Destination $srcT2 -Force
    $hold = [IO.FileStream]::new($srcT2, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::ReadWrite)
    try {
        $rT2 = Invoke-Engine -InputPath $inT2 -OutputPath $outT2 -Preset 'archive' -LogDir $logT2
    } finally { $hold.Dispose() }
    $evT2 = Get-LatestAudioEvents $logT2
    $rowT2 = Get-RowByFile (Get-ReportRows -LogRoot $logT2) 'tone.wav'
    $t3Ok = $rT2.ExitCode -ne 0 -and $rowT2 -and $rowT2.Status -eq 'FAILED' -and ($evT2 -match '"event":"source-lock-unavailable"') -and ($evT2 -notmatch '"event":"publish-source-rehash-skipped"')
    Add-Result -Area 'Run T' -Check '源被写占用：记 source-lock-unavailable 回退事件、按既有语义失败且不记 skipped' `
        -Expected 'FAILED + source-lock-unavailable + 无 skipped' `
        -Actual ("exit=$($rT2.ExitCode) $(if ($rowT2) { $rowT2.Status } else { '无行' }) unavailable=$($evT2 -match 'source-lock-unavailable') skipped=$($evT2 -match 'publish-source-rehash-skipped')") `
        -Verdict ($(if ($t3Ok) { 'PASS' } else { 'FAIL' }))
}

# ---- 汇总 ----
$pass = @($results | Where-Object Verdict -eq 'PASS').Count
$fail = @($results | Where-Object Verdict -eq 'FAIL').Count
Write-Host ""
Write-Host ("音频编码测试：PASS {0} / FAIL {1}（共 {2} 项）" -f $pass, $fail, $results.Count)
if (-not $KeepArtifacts -and $fail -eq 0) {
    Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
} else {
    Write-Host ("工作目录保留：{0}" -f $WorkDirectory)
}
exit ($(if ($fail -eq 0) { 0 } else { 1 }))
