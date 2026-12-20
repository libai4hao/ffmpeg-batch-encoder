#Requires -Version 7.0
# 音频引擎 内部模块：AudioPolicy.ps1（V3.29.125 Phase 1，自 Compress-Audio.ps1 按职责拆出）。
# 由 Compress-Audio.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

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
    if ($script:ListMode) { return @($script:ListCandidates) }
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

