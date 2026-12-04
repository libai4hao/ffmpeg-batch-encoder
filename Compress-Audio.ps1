#Requires -Version 7.0
<#
.SYNOPSIS
    Compress-Audio.ps1 — 音频批量编码引擎（V3.23.0 第一阶段：探测与预设路由）。
.DESCRIPTION
    用 ffprobe 探测音频文件，按预设路由（技术方案 §9.2）：
      archive       无损源 → 计划 FLAC；FLAC 源 → SKIPPED_ALREADY_OPTIMAL；有损源 → SKIPPED_ALREADY_LOSSY（绝无有损→有损）。
      preserve      只探测不产出，源即交付物。
      portable-aac   显式预设 → 计划 AAC-LC / M4A。
      compact-opus   显式预设 → 计划 Opus。
    本任务（Task 3）只交付计划输出：可编码文件状态 PLANNED，不产出任何输出文件；
    编码、验证与发布在 Task 4 落地（-WhatIf/-Overwrite 届时接线）。
    输出模式：external（默认，必须指定 -OutputPath）或 source（输出到各源文件旁，与 -OutputPath 互斥）。
    attached_pic 流不计为视频（PRD §3.1 / 技术方案 §5.1）。
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$InputPath,          # 单文件或目录
    [string]$OutputPath = "",                           # external 模式必填
    [ValidateSet("external","source")][string]$OutputMode = "external",
    [ValidateSet("archive","preserve","portable-aac","compact-opus")][string]$Preset = "archive",
    [double]$AudioMinGainPercent = 2,                   # 仅 archive 无损转换用（Task 4 收益门槛）
    [switch]$Overwrite,                                 # Task 4 接线
    [switch]$WhatIf,                                     # Task 4 接线（Task 3 本身即计划模式）
    [switch]$ExitWithCode,
    [string]$LogDir = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---- 参数校验（对齐视频/图片引擎先例）----
if ($OutputMode -eq 'source' -and $OutputPath) {
    throw "-OutputMode source 与 -OutputPath 不能同时指定；源目录模式会把输出放在每个源文件旁边。"
}
if ($OutputMode -eq 'external' -and -not $OutputPath) {
    throw "external 输出模式必须指定 -OutputPath（或改用 -OutputMode source）。"
}

# ---- 工具解析 ----
$script:FFprobe = (Get-Command ffprobe -ErrorAction Stop).Source
$script:FFmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source

# ---- 输入解析 ----
$InputPath = (Resolve-Path -LiteralPath $InputPath).Path
$script:InputRoot = if (Test-Path -LiteralPath $InputPath -PathType Container) { $InputPath } else { Split-Path -Parent $InputPath }

# 候选扩展名（技术方案 §5.2）
$script:AudioExtensions = @('.mp3','.m4a','.aac','.flac','.wav','.wave','.aiff','.aif',
    '.ogg','.oga','.opus','.wma','.mka','.ape','.wv','.caf','.ac3','.eac3','.dts','.amr')

function Test-AudioCandidate {
    param([System.IO.FileInfo]$File)
    # 本工具产物与中间文件不进候选（幂等重跑的关键）
    if ($File.Name -match '\.partial\.') { return $false }
    if ($File.Name -match '\.audio-batch\.json$') { return $false }
    if ($File.Name -match '\.(archive\.flac|portable\.m4a|compact\.opus)$') { return $false }
    if ($File.FullName -match '[\\/]_logs[\\/]') { return $false }
    return ($script:AudioExtensions -contains $File.Extension.ToLowerInvariant())
}

function Get-AudioCandidates {
    if (Test-Path -LiteralPath $InputPath -PathType Container) {
        return @(Get-ChildItem -LiteralPath $InputPath -Recurse -File | Where-Object { Test-AudioCandidate $_ })
    }
    $f = Get-Item -LiteralPath $InputPath
    # 显式单文件：不按扩展名拦截（交给 ffprobe 判定），但拒绝本工具产物
    if ($f.Name -match '\.(archive\.flac|portable\.m4a|compact\.opus)$') {
        throw "输入文件看起来是本工具的产物（archive/portable/compact 命名），不能作为输入：$($f.FullName)"
    }
    return @($f)
}

# ---- 探测（技术方案 §5.1：attached_pic 不计为视频流）----
function Get-AudioProbe {
    param([string]$Path)
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $script:FFprobe
    foreach ($a in @('-v','error','-print_format','json','-show_streams','-show_format',$Path)) { $psi.ArgumentList.Add($a) }
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $p = [System.Diagnostics.Process]::Start($psi)
    $json = $p.StandardOutput.ReadToEnd()
    $err = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    if ($p.ExitCode -ne 0 -or -not $json.Trim()) {
        return @{ Ok = $false; Reason = "无法探测（ffprobe 退出码 $($p.ExitCode)）$(if ($err) { '：' + ($err -split "`n")[0] } else { '' })" }
    }
    $doc = $json | ConvertFrom-Json
    $streams = @($doc.streams)
    $audio = @($streams | Where-Object { $_.codec_type -eq 'audio' })
    if ($audio.Count -eq 0) {
        return @{ Ok = $false; Reason = '无音频流' }
    }
    $first = $audio[0]
    $hasPic = @($streams | Where-Object { $_.codec_type -eq 'video' -and $_.disposition -and $_.disposition.attached_pic -eq 1 }).Count -gt 0
    $bitDepth = 0
    foreach ($s in $audio) {
        if ($s.PSObject.Properties['bits_per_raw_sample'] -and $s.bits_per_raw_sample) { $bitDepth = [math]::Max($bitDepth, [int]$s.bits_per_raw_sample) }
        elseif ($s.PSObject.Properties['bits_per_sample'] -and $s.bits_per_sample) { $bitDepth = [math]::Max($bitDepth, [int]$s.bits_per_sample) }
    }
    return @{
        Ok = $true
        Codec = [string]$first.codec_name
        SampleRate = [string]$first.sample_rate
        Channels = [int]$first.channels
        BitDepth = $bitDepth
        DurationSeconds = [double]($doc.format.duration ?? 0)
        AudioTracks = $audio.Count
        HasAttachedPic = $hasPic
    }
}

# ---- 路由（纯函数，技术方案 §9.2）----
$script:LosslessCodecs = @('alac','ape','truehd','mlp','wavpack','wmalossless','tta')
function Get-AudioPlan {
    param([object]$Probe, [string]$PresetName, [string]$Extension)
    $codec = [string]$Probe.Codec
    if ($codec -like 'dsd*') {
        return @{ Status = 'SKIPPED_UNSUPPORTED'; Plan = ''; Reason = "DSD（$codec）暂不支持" }
    }
    $isLossless = ($codec -eq 'flac') -or ($script:LosslessCodecs -contains $codec) -or ($codec -like 'pcm*')
    # shortcut: 未做解码器可用性检查——罕见编码在 Task 4 编码时以 FAILED 暴露，计划阶段不阻塞
    switch ($PresetName) {
        'preserve' {
            return @{ Status = 'SKIPPED_ALREADY_OPTIMAL'; Plan = ''; Reason = 'preserve 预设只探测不产出，源即交付物' }
        }
        'archive' {
            # 「已是 FLAC」只认裸 .flac 文件；MKA/WAV 等容器里的 FLAC/PCM 轨仍是归档对象
            if ($codec -eq 'flac' -and $Extension -eq '.flac') { return @{ Status = 'SKIPPED_ALREADY_OPTIMAL'; Plan = ''; Reason = '源已是 FLAC' } }
            if ($isLossless) { return @{ Status = 'PLANNED'; Plan = 'flac'; Reason = "无损源（$codec）→ FLAC 归档" } }
            return @{ Status = 'SKIPPED_ALREADY_LOSSY'; Plan = ''; Reason = "有损源（$codec）不做归档转码（绝无有损→有损）" }
        }
        'portable-aac' {
            return @{ Status = 'PLANNED'; Plan = 'aac'; Reason = "显式预设确认转码：$codec → AAC-LC / M4A" }
        }
        'compact-opus' {
            return @{ Status = 'PLANNED'; Plan = 'opus'; Reason = "显式预设确认转码：$codec → Opus" }
        }
    }
    return @{ Status = 'SKIPPED_UNSUPPORTED'; Plan = ''; Reason = "未知预设：$PresetName" }
}

# ---- 日志目录 ----
if (-not $LogDir) {
    $LogDir = if ($OutputMode -eq 'external') { Join-Path $OutputPath '_logs' } else { Join-Path $script:InputRoot '_logs' }
}
New-Item -ItemType Directory -Path $LogDir -Force | Out-Null

# ---- 批次主流程（Task 3：探测 → 路由 → 报表，不编码）----
$candidates = Get-AudioCandidates
$rows = [System.Collections.Generic.List[object]]::new()
$failed = 0
foreach ($file in $candidates) {
    $probe = Get-AudioProbe -Path $file.FullName
    if (-not $probe.Ok) {
        $plan = @{ Status = 'SKIPPED_UNSUPPORTED'; Plan = ''; Reason = [string]$probe.Reason }
        $probeProps = @{ Codec = ''; SampleRate = ''; Channels = 0; BitDepth = 0; DurationSeconds = 0; AudioTracks = 0; HasAttachedPic = $false }
    } else {
        $plan = Get-AudioPlan -Probe $probe -PresetName $Preset -Extension $file.Extension.ToLowerInvariant()
        $probeProps = $probe
    }
    if ($plan.Status -eq 'FAILED') { $failed++ }
    Write-Host ("{0} → {1}{2}" -f $file.Name, $plan.Status, $(if ($plan.Plan) { "（计划 $($plan.Plan)）" } else { '' }))
    $rows.Add([pscustomobject]@{
        File = $file.Name
        FullPath = $file.FullName
        Status = $plan.Status
        Plan = $plan.Plan
        Reason = $plan.Reason
        Preset = $Preset
        Codec = $probeProps.Codec
        SampleRate = $probeProps.SampleRate
        Channels = $probeProps.Channels
        BitDepth = $probeProps.BitDepth
        DurationSeconds = $probeProps.DurationSeconds
        AudioTracks = $probeProps.AudioTracks
        HasAttachedPic = $probeProps.HasAttachedPic
        SourceBytes = $file.Length
    })
}

# ---- 报表 ----
$stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss')
$reportPath = Join-Path $LogDir ("report-audio-{0}.csv" -f $stamp)
$rows | Export-Csv -LiteralPath $reportPath -NoTypeInformation -Encoding utf8BOM

$byStatus = @{}
foreach ($r in $rows) { $byStatus[$r.Status] = 1 + ($byStatus[$r.Status] ?? 0) }
Write-Host ""
Write-Host ("音频批次完成（Task 3 计划模式）：共 {0} 个候选，报表 {1}" -f $rows.Count, $reportPath)
foreach ($kv in $byStatus.GetEnumerator() | Sort-Object Name) {
    Write-Host ("  {0} × {1}" -f $kv.Key, $kv.Value)
}

if ($ExitWithCode -and $failed -gt 0) { exit 1 }
exit 0
