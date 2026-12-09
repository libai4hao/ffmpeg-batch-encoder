#Requires -Version 7.0
# TEST-COUNT: 15
<#
.SYNOPSIS
    Test-Audio-Routing.ps1 — V3.23.0 音频引擎探测与预设路由测试（Task 3）。
.DESCRIPTION
    用 ffmpeg 生成小素材，断言 Compress-Audio.ps1 的探测与路由表（技术方案 §9.2）：
    无损源 + archive → 计划 FLAC；有损源 + archive → SKIPPED_ALREADY_LOSSY；
    FLAC + archive → SKIPPED_ALREADY_OPTIMAL；portable-aac / compact-opus 显式转码；
    preserve 只探测不产出；损坏文件 → SKIPPED_UNSUPPORTED；attached_pic 不算视频流；
    多音轨全部纳入计划；本工具产物（.archive.flac 等）不进候选。
    Task 4 起引擎默认真编码，本测试统一加 -WhatIf 走计划模式：可编码文件状态为 PLANNED，不产出任何输出文件。
#>
[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-audio-routing-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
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
    param([string]$InputPath, [string]$OutputPath, [string]$Preset, [string]$OutputMode, [string]$LogDir)
    $args = [System.Collections.Generic.List[string]]::new()
    $args.Add('-NoLogo'); $args.Add('-NoProfile'); $args.Add('-NonInteractive')
    $args.Add('-ExecutionPolicy'); $args.Add('Bypass')
    $args.Add('-File'); $args.Add($script:engine)
    $args.Add('-InputPath'); $args.Add($InputPath)
    if ($OutputPath) { $args.Add('-OutputPath'); $args.Add($OutputPath) }
    if ($Preset) { $args.Add('-Preset'); $args.Add($Preset) }
    if ($OutputMode) { $args.Add('-OutputMode'); $args.Add($OutputMode) }
    if ($LogDir) { $args.Add('-LogDir'); $args.Add($LogDir) }
    # Task 4 起引擎默认真编码；路由断言针对计划态，统一走 -WhatIf 计划模式
    $args.Add('-WhatIf')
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

function Get-ReportRows {
    param([string]$LogRoot)
    # 引擎约定：-LogDir 即日志目录本身（缺省为 OutputRoot\_logs / 输入根\_logs）
    $latest = Get-ChildItem -LiteralPath $LogRoot -Filter 'report-audio-*.csv' -File |
        Sort-Object LastWriteTimeUtc | Select-Object -Last 1
    if (-not $latest) { throw "找不到 report-audio-*.csv（目录：$LogRoot）" }
    return @(Import-Csv -LiteralPath $latest.FullName)
}

function Get-RowByFile {
    param([object[]]$Rows, [string]$Name)
    return @($Rows | Where-Object { $_.File -eq $Name } | Select-Object -First 1)
}

Test-Case '前置：引擎存在' {
    if (Test-Path -LiteralPath $engine) {
        Add-Result -Area '前置' -Check 'Compress-Audio.ps1 存在' -Expected '存在' -Actual '存在' -Verdict 'PASS'
    } else {
        Add-Result -Area '前置' -Check 'Compress-Audio.ps1 存在' -Expected '存在' -Actual '不存在' -Verdict 'FAIL'
    }
}

Test-Case '前置：参数块定义' {
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($engine, [ref]$null, [ref]$null)
    $paramBlock = $ast.ParamBlock
    $ok = $true; $detail = ''
    if (-not $paramBlock) { $ok = $false; $detail = '无 param 块' }
    else {
        $om = @($paramBlock.Parameters | Where-Object { $_.Name.Extent.Text -eq '$OutputMode' }) | Select-Object -First 1
        $preset = @($paramBlock.Parameters | Where-Object { $_.Name.Extent.Text -eq '$Preset' }) | Select-Object -First 1
        if (-not $om) { $ok = $false; $detail = '缺 -OutputMode' }
        elseif (-not (($om.Attributes | ForEach-Object { $_.TypeName.Name }) -contains 'ValidateSet')) { $ok = $false; $detail = '-OutputMode 无 ValidateSet' }
        elseif (-not $om.DefaultValue -or -not ($om.DefaultValue.Extent.Text -match 'external')) { $ok = $false; $detail = '-OutputMode 默认值不是 external' }
        elseif (-not $preset) { $ok = $false; $detail = '缺 -Preset' }
        elseif (-not (($preset.Attributes | ForEach-Object { $_.TypeName.Name }) -contains 'ValidateSet')) { $ok = $false; $detail = '-Preset 无 ValidateSet' }
        elseif (-not $preset.DefaultValue -or -not ($preset.DefaultValue.Extent.Text -match 'archive')) { $ok = $false; $detail = '-Preset 默认值不是 archive' }
    }
    Add-Result -Area '参数块' -Check 'OutputMode/Preset 定义与默认值' -Expected 'ValidateSet 且默认 external/archive' `
        -Actual ($(if ($ok) { '符合' } else { '不符合：' + $detail })) -Verdict ($(if ($ok) { 'PASS' } else { 'FAIL' }))
}

# ---- 素材生成 ----
$mediaDir = Join-Path $WorkDirectory 'media'
New-Item -ItemType Directory -Path $mediaDir -Force | Out-Null

function New-Sine {
    param([string]$Path, [string]$CodecArgs, [string]$ExtraArgs = '')
    $cmd = @('-hide_banner', '-nostdin', '-y', '-v', 'error', '-f', 'lavfi', '-i', 'sine=frequency=440:duration=1')
    if ($ExtraArgs) { $cmd += $ExtraArgs.Split(' ') | Where-Object { $_ } }
    $cmd += @('-c:a') + $CodecArgs.Split(' ') + @($Path)
    & $ffmpeg @cmd 2>$null
    if ($LASTEXITCODE -ne 0) { throw "ffmpeg 生成素材失败：$Path" }
}

New-Sine -Path (Join-Path $mediaDir 'tone.wav') -CodecArgs 'pcm_s16le'
New-Sine -Path (Join-Path $mediaDir 'song.mp3') -CodecArgs 'libmp3lame -b:a 128k'
New-Sine -Path (Join-Path $mediaDir 'track.flac') -CodecArgs 'flac'

# 带封面图（attached_pic）的 MP3：视频流不计为视频，仍按音频路由
$coverJpg = Join-Path $WorkDirectory 'cover.jpg'
& $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i 'testsrc=size=64x64:rate=1:duration=1' -frames:v 1 $coverJpg 2>$null
if ($LASTEXITCODE -ne 0) { throw 'ffmpeg 生成封面失败' }
& $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i 'sine=frequency=440:duration=1' -i $coverJpg `
    -map 0:a -map 1:v -c:a libmp3lame -b:a 128k -c:v mjpeg -disposition:v attached_pic -id3v2_version 3 `
    (Join-Path $mediaDir 'cover.mp3') 2>$null
if ($LASTEXITCODE -ne 0) { throw 'ffmpeg 生成带封面 MP3 失败' }

# 多音轨 MKA（两条 FLAC 音轨）：全部纳入计划，不丢轨
& $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i 'sine=frequency=440:duration=1' -f lavfi -i 'sine=frequency=880:duration=1' `
    -map 0:a -map 1:a -c:a flac (Join-Path $mediaDir 'multi.mka') 2>$null
if ($LASTEXITCODE -ne 0) { throw 'ffmpeg 生成多音轨 MKA 失败' }

# 损坏文件：垃圾字节 + 音频扩展名
$corruptPath = Join-Path $mediaDir 'corrupt.mp3'
[IO.File]::WriteAllBytes($corruptPath, [byte[]](0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07))

# 本工具产物（source 模式命名）：不进候选
Copy-Item (Join-Path $mediaDir 'track.flac') (Join-Path $mediaDir 'done.archive.flac')

# ---- Run A：目录扫描 + archive 路由 ----
$outA = Join-Path $WorkDirectory 'outA'
$logA = Join-Path $WorkDirectory 'logA'
Test-Case 'Run A：archive 目录路由' {
    $r = Invoke-Engine -InputPath $mediaDir -OutputPath $outA -Preset 'archive' -LogDir $logA
    if ($r.ExitCode -ne 0) {
        Add-Result -Area 'Run A' -Check '引擎退出码' -Expected '0' -Actual "$($r.ExitCode)：$($r.Stderr)" -Verdict 'FAIL'
        return
    }
    $rows = Get-ReportRows -LogRoot $logA

    $wav = Get-RowByFile $rows 'tone.wav'
    Add-Result -Area 'Run A' -Check 'WAV+archive → 计划 FLAC' -Expected 'PLANNED/flac' `
        -Actual ("$(if ($wav) { $wav.Status + '/' + $wav.Plan } else { '无行' })") -Verdict ($(if ($wav -and $wav.Status -eq 'PLANNED' -and $wav.Plan -eq 'flac') { 'PASS' } else { 'FAIL' }))

    $mp3 = Get-RowByFile $rows 'song.mp3'
    Add-Result -Area 'Run A' -Check 'MP3+archive → SKIPPED_ALREADY_LOSSY（绝无有损→有损/无损）' -Expected 'SKIPPED_ALREADY_LOSSY' `
        -Actual ("$(if ($mp3) { $mp3.Status } else { '无行' })") -Verdict ($(if ($mp3 -and $mp3.Status -eq 'SKIPPED_ALREADY_LOSSY') { 'PASS' } else { 'FAIL' }))

    $flac = Get-RowByFile $rows 'track.flac'
    Add-Result -Area 'Run A' -Check 'FLAC+archive → SKIPPED_ALREADY_OPTIMAL' -Expected 'SKIPPED_ALREADY_OPTIMAL' `
        -Actual ("$(if ($flac) { $flac.Status } else { '无行' })") -Verdict ($(if ($flac -and $flac.Status -eq 'SKIPPED_ALREADY_OPTIMAL') { 'PASS' } else { 'FAIL' }))

    $corrupt = Get-RowByFile $rows 'corrupt.mp3'
    Add-Result -Area 'Run A' -Check '损坏文件 → SKIPPED_UNSUPPORTED 带原因' -Expected 'SKIPPED_UNSUPPORTED' `
        -Actual ("$(if ($corrupt) { $corrupt.Status + '（原因：' + $corrupt.Reason + '）' } else { '无行' })") `
        -Verdict ($(if ($corrupt -and $corrupt.Status -eq 'SKIPPED_UNSUPPORTED' -and $corrupt.Reason) { 'PASS' } else { 'FAIL' }))

    $cover = Get-RowByFile $rows 'cover.mp3'
    Add-Result -Area 'Run A' -Check 'attached_pic 不算视频流，仍按音频路由' -Expected 'SKIPPED_ALREADY_LOSSY' `
        -Actual ("$(if ($cover) { $cover.Status } else { '无行' })") -Verdict ($(if ($cover -and $cover.Status -eq 'SKIPPED_ALREADY_LOSSY' -and $cover.HasAttachedPic -eq 'True') { 'PASS' } else { 'FAIL' }))

    $multi = Get-RowByFile $rows 'multi.mka'
    Add-Result -Area 'Run A' -Check '多音轨全部纳入计划（AudioTracks=2）' -Expected 'PLANNED 且 AudioTracks=2' `
        -Actual ("$(if ($multi) { $multi.Status + ' AudioTracks=' + $multi.AudioTracks } else { '无行' })") `
        -Verdict ($(if ($multi -and $multi.Status -eq 'PLANNED' -and $multi.AudioTracks -eq '2') { 'PASS' } else { 'FAIL' }))

    $artifact = Get-RowByFile $rows 'done.archive.flac'
    Add-Result -Area 'Run A' -Check '本工具产物 .archive.flac 不进候选' -Expected '无行' `
        -Actual ("$(if ($artifact) { '有行' } else { '无行' })") -Verdict ($(if (-not $artifact) { 'PASS' } else { 'FAIL' }))

    $produced = @(Get-ChildItem -LiteralPath $outA -Recurse -File -ErrorAction SilentlyContinue)
    Add-Result -Area 'Run A' -Check 'Task 3 计划模式不产出输出文件' -Expected '0 个' -Actual "$($produced.Count) 个" `
        -Verdict ($(if ($produced.Count -eq 0) { 'PASS' } else { 'FAIL' }))
}

# ---- Run B/C/D：显式预设与 preserve ----
Test-Case 'Run B：MP3+portable-aac → 计划 AAC' {
    $out = Join-Path $WorkDirectory 'outB'; $log = Join-Path $WorkDirectory 'logB'
    $r = Invoke-Engine -InputPath (Join-Path $mediaDir 'song.mp3') -OutputPath $out -Preset 'portable-aac' -LogDir $log
    $row = $null
    if ($r.ExitCode -eq 0) { $row = Get-RowByFile (Get-ReportRows -LogRoot $log) 'song.mp3' }
    Add-Result -Area 'Run B' -Check '显式预设即确认转码' -Expected 'PLANNED/aac' `
        -Actual ("$(if ($row) { $row.Status + '/' + $row.Plan } else { 'exit=' + $r.ExitCode })") `
        -Verdict ($(if ($row -and $row.Status -eq 'PLANNED' -and $row.Plan -eq 'aac') { 'PASS' } else { 'FAIL' }))
}

Test-Case 'Run C：MP3+compact-opus → 计划 Opus' {
    $out = Join-Path $WorkDirectory 'outC'; $log = Join-Path $WorkDirectory 'logC'
    $r = Invoke-Engine -InputPath (Join-Path $mediaDir 'song.mp3') -OutputPath $out -Preset 'compact-opus' -LogDir $log
    $row = $null
    if ($r.ExitCode -eq 0) { $row = Get-RowByFile (Get-ReportRows -LogRoot $log) 'song.mp3' }
    Add-Result -Area 'Run C' -Check '显式预设即确认转码' -Expected 'PLANNED/opus' `
        -Actual ("$(if ($row) { $row.Status + '/' + $row.Plan } else { 'exit=' + $r.ExitCode })") `
        -Verdict ($(if ($row -and $row.Status -eq 'PLANNED' -and $row.Plan -eq 'opus') { 'PASS' } else { 'FAIL' }))
}

Test-Case 'Run D：preserve 只探测不产出' {
    $out = Join-Path $WorkDirectory 'outD'; $log = Join-Path $WorkDirectory 'logD'
    $r = Invoke-Engine -InputPath (Join-Path $mediaDir 'track.flac') -OutputPath $out -Preset 'preserve' -LogDir $log
    $row = $null
    if ($r.ExitCode -eq 0) { $row = Get-RowByFile (Get-ReportRows -LogRoot $log) 'track.flac' }
    $produced = @(Get-ChildItem -LiteralPath $out -Recurse -File -ErrorAction SilentlyContinue).Count
    Add-Result -Area 'Run D' -Check 'preserve 明确跳过且不产出文件' -Expected 'SKIPPED_ALREADY_OPTIMAL 且 0 个输出' `
        -Actual ("$(if ($row) { $row.Status } else { 'exit=' + $r.ExitCode }) / $produced 个输出") `
        -Verdict ($(if ($row -and $row.Status -eq 'SKIPPED_ALREADY_OPTIMAL' -and $produced -eq 0) { 'PASS' } else { 'FAIL' }))
}

# ---- Run E/F：参数校验 ----
Test-Case 'Run E：external 缺 -OutputPath 拒绝' {
    $r = Invoke-Engine -InputPath (Join-Path $mediaDir 'tone.wav') -OutputPath '' -Preset 'archive' -LogDir (Join-Path $WorkDirectory 'logE')
    $refused = $r.ExitCode -ne 0 -and (($r.Stdout + $r.Stderr) -match 'OutputPath')
    Add-Result -Area 'Run E' -Check 'external 必须指定输出目录' -Expected 'exit≠0 且提示 OutputPath' -Actual "exit=$($r.ExitCode)" `
        -Verdict ($(if ($refused) { 'PASS' } else { 'FAIL' }))
}

Test-Case 'Run F：source+OutputPath 同传拒绝' {
    $r = Invoke-Engine -InputPath (Join-Path $mediaDir 'tone.wav') -OutputPath (Join-Path $WorkDirectory 'outF') `
        -Preset 'archive' -OutputMode 'source' -LogDir (Join-Path $WorkDirectory 'logF')
    $refused = $r.ExitCode -ne 0 -and (($r.Stdout + $r.Stderr) -match '不能同时指定')
    Add-Result -Area 'Run F' -Check 'source 与 -OutputPath 互斥' -Expected 'exit≠0 且提示互斥' -Actual "exit=$($r.ExitCode)" `
        -Verdict ($(if ($refused) { 'PASS' } else { 'FAIL' }))
}

# ---- 汇总 ----
$pass = @($results | Where-Object Verdict -eq 'PASS').Count
$fail = @($results | Where-Object Verdict -eq 'FAIL').Count
Write-Host ""
Write-Host ("音频路由测试：PASS {0} / FAIL {1}（共 {2} 项）" -f $pass, $fail, $results.Count)
if (-not $KeepArtifacts -and $fail -eq 0) {
    Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
} else {
    Write-Host ("工作目录保留：{0}" -f $WorkDirectory)
}
exit ($(if ($fail -eq 0) { 0 } else { 1 }))
