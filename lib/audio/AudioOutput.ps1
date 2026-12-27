#Requires -Version 7.0
# 音频引擎 内部模块：AudioOutput.ps1（V3.29.125 Phase 1，自 Compress-Audio.ps1 按职责拆出）。
# 由 Compress-Audio.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Get-AudioManifestPath([string]$Dest) {
    # V3.29.20：与视频引擎的 Get-ManifestFilePath 同一规则——默认 <产物>.audio-batch.json；
    # 指定 -ManifestDirectory 时集中存放，文件名 = "产物名 + 产物绝对路径哈希"，
    # 下次运行（哪怕换了 job 目录）仍能按产物路径算回同一份清单。
    # V3.29.53：命名规则收进 lib\Fbe.Common.ps1（三引擎共用，含长名截断）。
    if ([string]::IsNullOrWhiteSpace($script:ManifestRoot)) { return ($Dest + ".audio-batch.json") }
    return (Get-CentralManifestFilePath $script:ManifestRoot $Dest ".audio-batch.json")
}

function Get-ExistingAudioManifestPath([string]$Dest) {
    # V3.29.21：读清单时的落点回退（与视频/图片同形）。
    # V3.29.53 起顺序是：主目录 → 历史主目录（<主目录>\.legacy-dirs.txt）→ 产物旁 sidecar。
    # 写入口径不变，仍写 Get-AudioManifestPath 算出的规范位置；回退只影响"读"，
    # 避免已有产物被当成无主（升级后整批音频被判 SKIPPED_UNTRACKED_EXISTING）。
    # V3.29.59：多份历史副本互相矛盾时按未托管处理（§4.5），返回规范位置（不存在）。
    $chain = Get-ManifestChain $script:ManifestRoot $Dest ".audio-batch.json"
    $script:ManifestChainState = $chain.State
    $script:ManifestChainConflict = $chain.Detail
    if ($chain.State -eq 'conflict') { return (Get-AudioManifestPath $Dest) }
    return $chain.Path
}

function Get-AudioOutputTarget {
    param([System.IO.FileInfo]$File, [string]$PlanName)
    # 产物命名两种模式一致（PRD §5.2）
    $suffix = switch ($PlanName) {
        'flac' { '.archive.flac' }
        'aac'  { '.portable.m4a' }
        'opus' { '.compact.opus' }
    }
    $base = [IO.Path]::GetFileNameWithoutExtension($File.Name)
    if ($OutputMode -eq 'source') {
        $destDir = Split-Path -Parent $File.FullName
    } else {
        # external：镜像源目录结构（单文件输入时 InputRoot 为其父目录，destDir 即输出根）
        $rel = $File.FullName.Substring($script:InputRoot.Length).TrimStart('\', '/')
        $relDir = Split-Path -Parent $rel
        $destDir = if ($relDir) { Join-Path $OutputPath $relDir } else { $OutputPath }
    }
    $dest = Join-Path $destDir ($base + $suffix)
    return @{
        DestDir = $destDir
        Dest = $dest
        Partial = "{0}.partial.{1}{2}" -f $dest, $script:RunId, $suffix
        Sidecar = (Get-AudioManifestPath $dest)
    }
}

function Assert-AudioNoOutputCollision {
    param([System.IO.FileInfo[]]$Files, [string]$PresetName)
    $planName = switch ($PresetName) { 'archive' { 'flac' } 'portable-aac' { 'aac' } 'compact-opus' { 'opus' } default { '' } }
    if (-not $planName) { return }
    $seen = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $conflicts = [System.Collections.Generic.List[string]]::new()
    foreach ($file in $Files) {
        $target = Get-AudioOutputTarget -File $file -PlanName $planName
        if ($seen.ContainsKey($target.Dest)) {
            $conflicts.Add(("{0}  ←  {1}  /  {2}" -f $target.Dest, $seen[$target.Dest], $file.FullName))
        } else {
            $seen[$target.Dest] = $file.FullName
        }
    }
    if ($conflicts.Count -gt 0) {
        throw ("发现 {0} 组输出路径冲突，批次在任何编码前终止（不自动改名，-Overwrite 也不放行）：`n{1}" -f $conflicts.Count, ($conflicts -join "`n"))
    }
}

function Test-AudioSourceUnchanged {
    param([System.IO.FileInfo]$File, [long]$Length, [datetime]$WriteTimeUtc, [string]$Sha256 = '', [string]$SampleSha256 = '')
    # V3.29.20：判定逻辑搬进 lib\Fbe.Common.ps1（三个引擎同一条），这里只保留历史签名。
    # V3.29.147：sample 口径传 -SampleSha256（头/中/尾各 1 MiB 抽样指纹），与 -Sha256 二选一。
    return (Test-FileFingerprint -Path $File.FullName -Length $Length -WriteTimeUtcTicks $WriteTimeUtc.Ticks -Sha256 $Sha256 -SampleSha256 $SampleSha256)
}

function Get-AudioFileSha256 {
    param([string]$Path)
    return (Get-FileSha256 -Path $Path)
}

function Publish-AudioFile {
    param([string]$Partial, [string]$Dest, [switch]$Overwrite)
    Publish-FileAtomically -Source $Partial -Destination $Dest -Overwrite:$Overwrite -OnEvent {
        param([string]$Name, [string]$Level, [string]$Message, [hashtable]$Data)
        $extra = @{ level = $Level.ToLowerInvariant(); message = $Message }
        foreach ($key in $Data.Keys) { $extra[$key] = $Data[$key] }
        Write-Event -Event $Name -File ([IO.Path]::GetFileName($Dest)) -Extra $extra
    } | Out-Null
}

function Write-AudioSidecar {
    param([string]$SidecarPath, [System.IO.FileInfo]$File, [string]$Dest, [long]$DestBytes, [object]$Probe,
          [string]$ValidationLevel, [string]$SourceSha256 = '', [long]$SourceLength = 0,
          [long]$SourceLastWriteUtcTicks = 0, [string]$FingerprintMode = 'hash', [string]$SourceSampleSha256 = '')
    $sourceLength = if ($SourceLength -gt 0) { $SourceLength } else { $File.Length }
    $sourceTicks = if ($SourceLastWriteUtcTicks -gt 0) { $SourceLastWriteUtcTicks } else { $File.LastWriteTimeUtc.Ticks }
    # metadata 口径下不留哈希：一是没必要为此把整文件读一遍，二是留个空串比留"猜出来的值"诚实——
    # 后续切回 hash 模式时，Test-SidecarMatches 会因为缺哈希判 stale 并重编码，而不是拿错的口径复用。
    # V3.29.147：sample 口径只写 source.sampleSha256（头/中/尾各 1 MiB 抽样），全量 sha256 留空；
    # hash 口径的清单没有抽样值，切到 sample 续跑时由 Test-SidecarMatches 退回全量哈希复核。
    $sourceSha = if ($FingerprintMode -eq 'metadata' -or $FingerprintMode -eq 'sample') { '' }
                 elseif ([string]::IsNullOrEmpty($SourceSha256)) { Get-AudioFileSha256 -Path $File.FullName }
                 else { $SourceSha256 }
    $sourceSample = if ($FingerprintMode -eq 'sample') {
                        if ([string]::IsNullOrEmpty($SourceSampleSha256)) { Get-SampledFileSha256 -Path $File.FullName } else { $SourceSampleSha256 }
                    } else { '' }
    $record = [ordered]@{
        schemaVersion = 1
        outputMode = $OutputMode
        preset = $Preset
        fingerprintMode = $FingerprintMode
        runId = $script:RunId
        createdAtUtc = (Get-Date).ToUniversalTime().ToString('o')
        source = [ordered]@{
            fullPath = $File.FullName
            length = $sourceLength
            lastWriteUtcTicks = $sourceTicks
            sha256 = $sourceSha
            sampleSha256 = $sourceSample
        }
        output = [ordered]@{ fileName = [IO.Path]::GetFileName($Dest); length = $DestBytes }
        codec = [string]$Probe.Codec
        sampleRate = [string]$Probe.SampleRate
        channels = [int]$Probe.Channels
        bitDepth = [int]$Probe.BitDepth
        validationLevel = $ValidationLevel
        # V3.29.129：补记 ffmpeg 版本，供复盘报告 EngineVersion 列与 engine-versions.json 读取。
        ffmpegVersion = [string]$script:FFmpegVersion
    }
    # V3.29.20：sidecar 走公共原子写（临时文件 + 移动），编码中崩溃不会留下半截 JSON。
    # BOM 保留：历史文件的编码不变，外部工具按 UTF-8 BOM 打开仍正常。
    Write-JsonFileAtomically -Path $SidecarPath -Object $record -Depth 4 -Bom
}

function Test-SidecarMatches {
    param([string]$SidecarPath, [System.IO.FileInfo]$File, [long]$DestBytes, [string]$FingerprintMode = 'hash')
    # sidecar 不可读按不匹配处理（调用方归入 STALE，-Overwrite 才重编码）
    try { $sc = Get-Content -LiteralPath $SidecarPath -Raw | ConvertFrom-Json } catch { return $false }
    if ([string]$sc.preset -ne $Preset -or [string]$sc.outputMode -ne $OutputMode) { return $false }
    # V3.29.34（复审）：续跑口径与视频引擎同名同义。hash 模式整文件算 SHA-256，几十 GB 的归档库
    # 每次续跑都要从头读一遍；metadata 模式只比长度 + mtime，代价接近零，代价是抓不到
    # "同长度、同 mtime 的内容改写"——那正是视频侧 -ResumeFingerprint metadata 的公开取舍。
    if ([long]$sc.source.length -ne [long]$File.Length) { return $false }
    if ([long]$sc.source.lastWriteUtcTicks -ne [long]$File.LastWriteTimeUtc.Ticks) { return $false }
    if ($FingerprintMode -eq 'metadata') { return ([long]$sc.output.length -eq $DestBytes) }
    $recorded = [string]$sc.source.sha256
    $recordedSample = ''
    try { $sampleProp = $sc.source.PSObject.Properties['sampleSha256']; if ($null -ne $sampleProp -and $null -ne $sampleProp.Value) { $recordedSample = [string]$sampleProp.Value } } catch { }
    if ($FingerprintMode -eq 'sample') {
        # V3.29.147：sample 口径。sidecar 记了 sampleSha256 就比抽样指纹；只有 hash 口径记的全量 sha256 时
        # 退回全量哈希复核（至少同等强度，不因换口径重编码整库）；两者都没有（metadata 口径）判 stale。
        if (-not [string]::IsNullOrEmpty($recordedSample)) {
            if ($recordedSample -ne (Get-SampledFileSha256 -Path $File.FullName)) { return $false }
            return ([long]$sc.output.length -eq $DestBytes)
        }
        if ([string]::IsNullOrEmpty($recorded)) { return $false }
        if ($recorded -ne (Get-FileHash -LiteralPath $File.FullName -Algorithm SHA256).Hash) { return $false }
        return ([long]$sc.output.length -eq $DestBytes)
    }
    # hash 模式下清单没记哈希（metadata/sample 口径产出的 sidecar）等于无法证明是本源产物，与视频侧同样判 stale。
    if ([string]::IsNullOrEmpty($recorded)) { return $false }
    if ($recorded -ne (Get-FileHash -LiteralPath $File.FullName -Algorithm SHA256).Hash) { return $false }
    return ([long]$sc.output.length -eq $DestBytes)
}
