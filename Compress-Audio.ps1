#Requires -Version 7.0
<#
.SYNOPSIS
    Compress-Audio.ps1 — 音频批量编码引擎（V3.23.0 第一阶段）。
.DESCRIPTION
    用 ffprobe 探测音频文件，按预设路由并编码（技术方案 §9.2/§9.3/§10.2）：
      archive       无损源 → FLAC 归档（framemd5 逐流验证 + 收益门槛）；FLAC 源 → SKIPPED_ALREADY_OPTIMAL；
                    有损源 → SKIPPED_ALREADY_LOSSY（绝无有损→有损）。
      preserve      只探测不产出，源即交付物。
      portable-aac   显式预设 → AAC-LC 192k / M4A。
      compact-opus   显式预设 → Opus 96k。
    发布顺序：partial → 验证 → 收益门槛（仅 archive）→ 原子替换 → sidecar（技术方案 §10.2）。
    -WhatIf 为计划模式（PLANNED 行、零产物）；-Overwrite 跳过既有目标三态判定直接重编码。
    输出模式：external（默认，必须指定 -OutputPath，镜像源目录结构）或 source（输出到各源文件旁，与 -OutputPath 互斥）。
    产物命名：<base>.archive.flac / <base>.portable.m4a / <base>.compact.opus（PRD §5.2）。
    attached_pic 流不计为视频（PRD §3.1 / 技术方案 §5.1），封面尽力保留到输出。
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory=$false)][string]$InputPath = "",          # 单文件或目录
    # V3.25.0：一次运行处理多个散落文件。UTF-8 文本，一行一个文件路径，空行与 # 开头行忽略。
    # 与 -InputPath 互斥（必须且只能给一个）。列表不扫描目录，镜像根取所有条目的公共父目录。
    [string]$InputListPath = "",
    # V3.25.1：显式镜像根，只在 -InputListPath 下生效（队列固定批次根用）。
    # 不给则用所有条目的公共父目录；给了就必须是每个条目的祖先，否则启动即抛错。
    [string]$MirrorRoot = "",
    [string]$OutputPath = "",                           # external 模式必填
    [ValidateSet("external","source")][string]$OutputMode = "external",
    [ValidateSet("archive","preserve","portable-aac","compact-opus")][string]$Preset = "archive",
    [double]$AudioMinGainPercent = 2,                   # 仅 archive 无损转换用（收益门槛）
    [switch]$Overwrite,                                 # 无此开关时既有产物走三态保护（见 README §10）
    # V3.29.20：与视频/图片统一的"无主同名产物"规则——源文件旁模式下，没有本工具 sidecar 的
    # 同名文件一律不覆盖（-Overwrite 也不放行），只有这个开关能显式放行。外部输出模式下无意义。
    [switch]$ReplaceUntracked,
    [switch]$WhatIf,                                    # 只探测与路由，不编码不发布
    [switch]$ExitWithCode,
    [Alias('LogDirectory')][string]$LogDir = "",
    # V3.29.20：与视频引擎同名同义——把 sidecar 集中到指定目录（队列在源文件旁模式下用），
    # 素材目录只留产物。只影响 sidecar 的读写落点，产物与临时文件命名不变。
    [string]$ManifestDirectory = "",
    # ---- 队列机器接口（技术方案 §8.4；QueueJobId 为空 = CLI 行为完全不变）----
    [string]$QueueJobId = "",
    [string]$QueueProgressPath = "",   # JSONL 只追加：stage/percent/fps/speed/etaSeconds/encoder/sourceBytes/outputBytes/timestampUtc
    [string]$QueueResultPath = "",    # 任务结束原子写一个 JSON
    [string]$CancelFilePath = "",      # 文件存在 = 协作取消（退出码 90）
    # ---- 外部进程超时（V3.25.13）----
    # 以前探测、编码、framemd5、全解码四处都是裸 WaitForExit()：坏盘或断开的网络共享能让整批永久停住。
    # -1 = 自动（按媒体时长推导，见 Resolve-StageTimeout），0 = 不限时，>0 = 固定秒数。
    [ValidateRange(-1,86400)][int]$VerifyTimeoutSeconds = -1,
    [ValidateRange(-1,86400)][int]$EncodeTimeoutSeconds = -1,
    [ValidateRange(0,86400)][int]$ProbeTimeoutSeconds = 120,
    [ValidateSet("metadata","hash")][string]$ResumeFingerprint = "hash"   # 续跑判定口径（与视频引擎同名同义）：hash = 比内容 SHA-256；metadata = 只比长度+mtime
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
# 公共函数（路径 / 取值 / 格式化 / 队列小工具）只在 lib\Fbe.Common.ps1 定义一份，三个引擎点源同一份。
$commonLib = Join-Path $PSScriptRoot "lib\Fbe.Common.ps1"
if (-not (Test-Path -LiteralPath $commonLib -PathType Leaf)) { throw "缺少公共库：$commonLib" }
. $commonLib


# ---- 参数校验（对齐视频/图片引擎先例）----
if ($OutputMode -eq 'source' -and $OutputPath) {
    throw "-OutputMode source 与 -OutputPath 不能同时指定；源目录模式会把输出放在每个源文件旁边。"
}
if ($OutputMode -eq 'external' -and -not $OutputPath) {
    throw "external 输出模式必须指定 -OutputPath（或改用 -OutputMode source）。"
}
# V3.29.20：清单集中存放（与视频引擎同一套解析）。只影响 sidecar 落点，产物与临时文件不变。
$script:ManifestRoot = ""
# V3.29.59：最近一次清单读取链的结论（main/legacy/conflict/none）与矛盾说明，供无主分支说清原因。
$script:ManifestChainState = ""
$script:ManifestChainConflict = ""
if (-not [string]::IsNullOrWhiteSpace($ManifestDirectory)) {
    $manifestDirFull = ""
    $resolvedManifestDir = Resolve-Path -LiteralPath $ManifestDirectory -ErrorAction SilentlyContinue
    if ($null -ne $resolvedManifestDir) { $manifestDirFull = Normalize-FullPath $resolvedManifestDir.Path }
    if ([string]::IsNullOrWhiteSpace($manifestDirFull)) {
        try {
            [void][IO.Directory]::CreateDirectory($ManifestDirectory)
            $manifestDirFull = Normalize-FullPath $ManifestDirectory
        } catch {
            throw "清单目录不可建：$ManifestDirectory | $($_.Exception.Message)"
        }
    }
    $script:ManifestRoot = $manifestDirFull
}
if ($OutputMode -ne 'source' -and $ReplaceUntracked) {
    Write-Warning "-ReplaceUntracked 只在 -OutputMode source 下有意义，本次按未指定处理。"
}
# 队列机器接口只在 QueueJobId 非空时激活；CLI 不传四参数 = 行为与 V3.22.1 完全一致
$script:QueueActive = [bool]$QueueJobId
$script:QueueProgressOk = $true
$script:QueueCancelRequested = $false
# 机器接口契约版本（V3.29.54，ARCHITECTURE §4.6）：progress 每行与 result 顶层都写 schemaVersion
# 与 engine。加字段不改版本，删字段/改语义才 +1。与清单里的 schemaVersion 无关。
$script:QueueContractSchemaVersion = 1
$script:QueueEngineName = "audio"

# ---- 工具解析 ----
$script:FFprobe = (Get-Command ffprobe -ErrorAction Stop).Source
$script:FFmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source

# ---- 输入解析（互斥校验在此；列表装载放在 Test-AudioCandidate 定义之后）----
$hasInputPath = -not [string]::IsNullOrWhiteSpace($InputPath)
$hasInputList = -not [string]::IsNullOrWhiteSpace($InputListPath)
if ($hasInputPath -eq $hasInputList) { throw "必须且只能指定 -InputPath 或 -InputListPath 之一。" }
if (-not [string]::IsNullOrWhiteSpace($MirrorRoot) -and -not $hasInputList) {
    throw "-MirrorRoot 只在 -InputListPath 下生效：目录模式与单文件模式的镜像根由输入自身决定，不接受覆盖。"
}
$script:ListMode = $hasInputList
$script:ListCandidates = $null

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

if ($script:ListMode) {
    if (-not (Test-Path -LiteralPath $InputListPath -PathType Leaf)) { throw "输入列表文件不存在：$InputListPath" }
    $listSeen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $listItems = [System.Collections.Generic.List[object]]::new()
    $listSkipped = [System.Collections.Generic.List[string]]::new()
    foreach ($line in @(Get-Content -LiteralPath $InputListPath -Encoding UTF8)) {
        $entry = ([string]$line).Trim().Trim('"')
        if ($entry.Length -eq 0 -or $entry.StartsWith('#')) { continue }
        if (-not (Test-Path -LiteralPath $entry -PathType Leaf)) { $listSkipped.Add("$entry（不存在）"); continue }
        $full = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $entry).Path)
        if (-not $listSeen.Add($full)) { continue }
        $item = Get-Item -LiteralPath $full
        # 列表条目按目录扫描同一口径过滤（本工具产物、partial、_logs 都不进候选）
        if (-not (Test-AudioCandidate $item)) { $listSkipped.Add("$full（非候选音频或本工具产物）"); continue }
        $listItems.Add($item)
    }
    if ($listItems.Count -eq 0) { throw "输入列表里没有可处理的音频文件：$InputListPath" }
    $script:ListCandidates = $listItems
    $script:ListSkipped = @($listSkipped)
    if (-not [string]::IsNullOrWhiteSpace($MirrorRoot)) {
        if (-not [IO.Path]::IsPathRooted($MirrorRoot)) { throw "-MirrorRoot 必须是绝对路径：$MirrorRoot" }
        $commonRoot = ([IO.Path]::GetFullPath($MirrorRoot)).TrimEnd('\','/')
        $mirrorPrefix = $commonRoot + [IO.Path]::DirectorySeparatorChar
        $outside = @($listItems | Where-Object { -not $_.FullName.StartsWith($mirrorPrefix, [StringComparison]::OrdinalIgnoreCase) })
        if ($outside.Count -gt 0) {
            $sample = (@($outside | Select-Object -First 3 | ForEach-Object { $_.FullName }) -join "；")
            throw "-MirrorRoot（$commonRoot）必须是列表里每个条目的父目录或更上层，以下 $($outside.Count) 个条目不在其下：$sample$(if ($outside.Count -gt 3) { ' …' } else { '' })"
        }
    } else {
        $commonRoot = Get-CommonAncestorDir ([string[]]@($listItems | ForEach-Object { $_.FullName }))
        if ($null -eq $commonRoot) {
            if ($OutputMode -ne 'source') { throw "列表中的文件跨多个磁盘根目录，无法推导镜像输出根；请改用 -OutputMode source 或分批传入。" }
            $commonRoot = Split-Path -Parent $listItems[0].FullName
        }
    }
    $script:InputRoot = $commonRoot
    $InputPath = (Resolve-Path -LiteralPath $InputListPath).Path
} else {
    $InputPath = (Resolve-Path -LiteralPath $InputPath).Path
    $script:InputRoot = if (Test-Path -LiteralPath $InputPath -PathType Container) { $InputPath } else { Split-Path -Parent $InputPath }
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

# ---- 探测（技术方案 §5.1：attached_pic 不计为视频流）----
function Get-AudioProbe {
    param([string]$Path)
    $probeLimit = $ProbeTimeoutSeconds
    $result = Invoke-AudioNative -FilePath $script:FFprobe -TimeoutSeconds $probeLimit -Stage 'probe' -Arguments @(
        '-v','error','-print_format','json','-show_streams','-show_format',$Path)
    if ($result.TimedOut) {
        return @{ Ok = $false; Reason = "ffprobe 探测超时（$probeLimit 秒）：源文件或所在磁盘/网络共享无响应，本文件未处理" }
    }
    $json = $result.Output
    $err = $result.Error
    if ($result.ExitCode -ne 0 -or -not $json.Trim()) {
        return @{ Ok = $false; Reason = "无法探测（ffprobe 退出码 $($result.ExitCode)）$(if ($err) { '：' + ($err -split "`n")[0] } else { '' })" }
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
        DurationSeconds = [double]$doc.format.duration
        AudioTracks = $audio.Count
        HasAttachedPic = $hasPic
    }
}

# ---- 路由（纯函数，技术方案 §9.2）----
# V3.29.25：补 tak/als/shn——ffmpeg 的无损编码里这三种很常见（tak 尤其），漏在名单外时
# archive 预设会把它们判成"有损源"直接 SKIPPED_ALREADY_LOSSY，等于整批不归档还不报错。
$script:LosslessCodecs = @('alac','ape','truehd','mlp','wavpack','wmalossless','tta','tak','als','shn')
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

# ---- 输出目标（PRD §5.1/§5.2：external 镜像目录结构，source 源文件旁）----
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

# 输出路径冲突预检（PRD §5.4 #5、OUTPUT §6：对齐图片引擎 Assert-NoOutputCollision）
# 不同源文件映射到同一产物路径（如 a.aiff 与 a.aif 同目录）时，整批在任何编码前终止；
# 不自动改名，-Overwrite 也不放行——否则后一个会静默覆盖前一个的产物。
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

# 发布前复核源文件未变（PRD §5.4 #7：只替换本工具产出、且基于当前源）：编码期间源被改写则丢弃 partial。
# V3.29.19：与视频/图片引擎对齐，除了大小与 mtime 还要比内容 SHA-256——"同长度、同时间戳"的改写
# （备份还原、同步工具回写、脚本原地覆盖后恢复 mtime）只靠前两项抓不到。
function Test-AudioSourceUnchanged {
    param([System.IO.FileInfo]$File, [long]$Length, [datetime]$WriteTimeUtc, [string]$Sha256 = '')
    # V3.29.20：判定逻辑搬进 lib\Fbe.Common.ps1（三个引擎同一条），这里只保留历史签名。
    return (Test-FileFingerprint -Path $File.FullName -Length $Length -WriteTimeUtcTicks $WriteTimeUtc.Ticks -Sha256 $Sha256)
}

function Get-AudioFileSha256 {
    param([string]$Path)
    return (Get-FileSha256 -Path $Path)
}

# 发布：目标已存在（-Overwrite 重编码）时原子替换，不支持 ReplaceFile 的卷（exFAT/FAT32、部分 SMB）
# 回退到"备份旧文件 → 移动新文件"，失败回滚。实现与视频引擎共用 lib\Fbe.Common.ps1 里的同一条路径
# （V3.29.19 前音频只有裸 File.Replace，外接盘/NAS 上的覆盖会直接失败）。
function Publish-AudioFile {
    param([string]$Partial, [string]$Dest)
    Publish-FileAtomically -Source $Partial -Destination $Dest -Overwrite:$true -OnEvent {
        param([string]$Name, [string]$Level, [string]$Message, [hashtable]$Data)
        $extra = @{ level = $Level.ToLowerInvariant(); message = $Message }
        foreach ($key in $Data.Keys) { $extra[$key] = $Data[$key] }
        Write-Event -Event $Name -File ([IO.Path]::GetFileName($Dest)) -Extra $extra
    } | Out-Null
}

# ---- sidecar（对齐图片引擎 .image-batch.json 先例）----
# V3.29.19：source.sha256 写"编码开始前取到的基准哈希"，不再在发布后重算。
# 发布后重算等于把"当前源"记成"本次产物对应的源"——源在编码期间被同长度改写时，
# 产物来自旧内容而 sidecar 却为新内容背书，下次续跑会把不一致的产物判成 SKIPPED_EXISTS。
function Write-AudioSidecar {
    param([string]$SidecarPath, [System.IO.FileInfo]$File, [string]$Dest, [long]$DestBytes, [object]$Probe,
          [string]$ValidationLevel, [string]$SourceSha256 = '', [long]$SourceLength = 0,
          [long]$SourceLastWriteUtcTicks = 0, [string]$FingerprintMode = 'hash')
    $sourceLength = if ($SourceLength -gt 0) { $SourceLength } else { $File.Length }
    $sourceTicks = if ($SourceLastWriteUtcTicks -gt 0) { $SourceLastWriteUtcTicks } else { $File.LastWriteTimeUtc.Ticks }
    # metadata 口径下不留哈希：一是没必要为此把整文件读一遍，二是留个空串比留"猜出来的值"诚实——
    # 后续切回 hash 模式时，Test-SidecarMatches 会因为缺哈希判 stale 并重编码，而不是拿错的口径复用。
    $sourceSha = if ($FingerprintMode -eq 'metadata') { '' }
                 elseif ([string]::IsNullOrEmpty($SourceSha256)) { Get-AudioFileSha256 -Path $File.FullName }
                 else { $SourceSha256 }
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
        }
        output = [ordered]@{ fileName = [IO.Path]::GetFileName($Dest); length = $DestBytes }
        codec = [string]$Probe.Codec
        sampleRate = [string]$Probe.SampleRate
        channels = [int]$Probe.Channels
        bitDepth = [int]$Probe.BitDepth
        validationLevel = $ValidationLevel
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
    # hash 模式下清单没记哈希（metadata 口径产出的 sidecar）等于无法证明是本源产物，与视频侧同样判 stale。
    if ([string]::IsNullOrEmpty($recorded)) { return $false }
    if ($recorded -ne (Get-FileHash -LiteralPath $File.FullName -Algorithm SHA256).Hash) { return $false }
    return ([long]$sc.output.length -eq $DestBytes)
}

# ---- 编码（技术方案 §9.2 参数表）----
function Invoke-AudioEncode {
    param([System.IO.FileInfo]$File, [hashtable]$Target, [object]$Probe, [string]$PlanName)
    $encArgs = [System.Collections.Generic.List[string]]::new()
    $encArgs.Add('-hide_banner'); $encArgs.Add('-nostdin'); $encArgs.Add('-y'); $encArgs.Add('-v'); $encArgs.Add('error')
    $encArgs.Add('-i'); $encArgs.Add($File.FullName)
    switch ($PlanName) {
        'flac' {
            $encArgs.Add('-map'); $encArgs.Add('0:a'); $encArgs.Add('-map_metadata'); $encArgs.Add('0')
            # 封面尽力保留（attached_pic → FLAC METADATA_BLOCK_PICTURE）
            if ($Probe.HasAttachedPic) {
                $encArgs.Add('-map'); $encArgs.Add('0:v'); $encArgs.Add('-c:v'); $encArgs.Add('copy')
                $encArgs.Add('-disposition:v:0'); $encArgs.Add('attached_pic')
            }
            $encArgs.Add('-c:a'); $encArgs.Add('flac'); $encArgs.Add('-compression_level'); $encArgs.Add('8')
        }
        'aac' {
            $encArgs.Add('-map'); $encArgs.Add('0:a'); $encArgs.Add('-map_metadata'); $encArgs.Add('0')
            # V3.29.25：M4A/MP4 用 covr 携带封面，补 attached_pic 映射。以前只转音频流，
            # portable-aac 出来的 M4A 静默丢封面（与文件头"封面尽力保留"的承诺不符）。
            if ($Probe.HasAttachedPic) {
                $encArgs.Add('-map'); $encArgs.Add('0:v'); $encArgs.Add('-c:v'); $encArgs.Add('copy')
                $encArgs.Add('-disposition:v:0'); $encArgs.Add('attached_pic')
            }
            $encArgs.Add('-c:a'); $encArgs.Add('aac'); $encArgs.Add('-b:a'); $encArgs.Add('192k')
        }
        'opus' {
            # Ogg 容器不接收独立视频流（attached_pic 走 METADATA_BLOCK_PICTURE，ffmpeg 的 ogg 封装
            # 不支持从视频流搬运），所以这里刻意不映射封面——与 aac 的差异是容器能力，不是漏写。
            $encArgs.Add('-map'); $encArgs.Add('0:a'); $encArgs.Add('-map_metadata'); $encArgs.Add('0')
            $encArgs.Add('-c:a'); $encArgs.Add('libopus'); $encArgs.Add('-b:a'); $encArgs.Add('96k')
        }
    }
    $encArgs.Add($Target.Partial)

    # 编码前先登记临时产物：被强杀时引擎的 finally 不会执行，只有登记过的路径能被队列安全清掉。
    Register-QueueTemp -Path $Target.Partial

    # 6 倍实时对音频编码非常宽松（flac/opus/aac 通常远快于实时），但能兜住卡死的进程。
    $encLimit = Resolve-StageTimeout -Configured $EncodeTimeoutSeconds -DurationSeconds ([double]$Probe.DurationSeconds) -Factor 6 -Minimum 600
    # -PollCancel：编码期间就响应取消文件。以前只在 ffmpeg 返回后检查，卡死时按取消完全没用。
    $result = Invoke-AudioNative -FilePath $script:FFmpeg -Arguments $encArgs -TimeoutSeconds $encLimit -Stage 'encode' -PollCancel

    if ($result.Cancelled) {
        if (Test-Path -LiteralPath $Target.Partial) { Remove-Item -LiteralPath $Target.Partial -Force -ErrorAction SilentlyContinue }
        return @{ Ok = $false; Cancelled = $true; Reason = '编码期间收到取消' }
    }
    if ($result.TimedOut) {
        if (Test-Path -LiteralPath $Target.Partial) { Remove-Item -LiteralPath $Target.Partial -Force -ErrorAction SilentlyContinue }
        return @{ Ok = $false; Cancelled = $false; Reason = "编码超时（$encLimit 秒）：疑似坏盘、网盘断连或编码器卡死；-EncodeTimeoutSeconds 0 可关闭、-1 为按时长自动" }
    }

    $err = $result.Error
    if ($result.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $Target.Partial)) {
        if (Test-Path -LiteralPath $Target.Partial) { Remove-Item -LiteralPath $Target.Partial -Force }
        $first = @($err -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
        return @{ Ok = $false; Cancelled = $false; Reason = "ffmpeg 退出码 $($result.ExitCode)$(if ($first) { '：' + $first } else { '' })" }
    }
    return @{ Ok = $true; Cancelled = $false; Bytes = (Get-Item -LiteralPath $Target.Partial).Length }
}

# ---- 验证（技术方案 §9.3：无损 framemd5 逐流比对，有损全解码无错）----
function Get-FrameMd5Hash {
    # framemd5 的数据行形如 "0, 0, 0, 1024, 4096, <32位hash>"；表头行（# 开头）返回 $null。
    param([string]$Line)
    if ([string]::IsNullOrWhiteSpace($Line) -or $Line.StartsWith('#')) { return $null }
    $m = [regex]::Match($Line, '([0-9a-fA-F]{32})\s*$')
    if (-not $m.Success) { return $null }
    return $m.Groups[1].Value.ToLowerInvariant()
}

function Test-AudioMd5Equal {
    # 两个 framemd5 流式逐帧比对：任何时刻只持有一行，内存不随帧数增长。
    # 不一致立刻收工并杀两个进程；帧数不同（多帧/缺帧）也算不一致。
    param([string]$SourcePath, [string]$OutputPath, [double]$DurationSeconds = 0)
    $limit = Resolve-StageTimeout -Configured $VerifyTimeoutSeconds -DurationSeconds $DurationSeconds -Factor 3 -Minimum 180

    # 必须统一分帧再算哈希：WAV 解码常给 4096 样本/帧，FLAC 解码按编码块大小（可能 1024），
    # 逐帧比对前先 asetnsamples 成固定 4096，否则同一段音频会因为帧边界不同被判成不一致。
    $args1 = @('-v', 'error', '-i', $SourcePath, '-map', '0:a', '-af', 'asetnsamples=n=4096:p=1', '-f', 'framemd5', '-')
    $args2 = @('-v', 'error', '-i', $OutputPath, '-map', '0:a', '-af', 'asetnsamples=n=4096:p=1', '-f', 'framemd5', '-')

    $p1 = [Diagnostics.Process]::new()
    $p2 = [Diagnostics.Process]::new()
    foreach ($pair in @(@($p1, $args1), @($p2, $args2))) {
        $psi = [System.Diagnostics.ProcessStartInfo]::new()
        $psi.FileName = $script:FFmpeg
        foreach ($a in $pair[1]) { $psi.ArgumentList.Add([string]$a) }
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        try { $psi.StandardOutputEncoding = [Text.Encoding]::UTF8 } catch { }
        $pair[0].StartInfo = $psi
    }

    $frames = 0
    $reason = ''
    $timedOut = $false
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        if (-not $p1.Start()) { return @{ Ok = $false; Reason = '无法启动源文件 framemd5 校验进程'; Frames = 0 } }
        if (-not $p2.Start()) { Stop-AudioProcessTree -Process $p1 -Context 'verify-md5-start'; return @{ Ok = $false; Reason = '无法启动输出文件 framemd5 校验进程'; Frames = 0 } }
        try { $p1.PriorityClass = 'BelowNormal' } catch { }
        try { $p2.PriorityClass = 'BelowNormal' } catch { }

        $err1 = $p1.StandardError.ReadToEndAsync()
        $err2 = $p2.StandardError.ReadToEndAsync()
        $r1 = $p1.StandardOutput
        $r2 = $p2.StandardOutput
        $t1 = $null
        $t2 = $null

        while ($true) {
            if ($null -eq $t1) { $t1 = $r1.ReadLineAsync() }
            if ($null -eq $t2) { $t2 = $r2.ReadLineAsync() }

            if (-not [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($t1, $t2), 250)) {
                # 两个进程都在等 IO 时也不能无限等：超时就双双掐掉。
                if ($sw.Elapsed.TotalSeconds -ge $limit) { $timedOut = $true; $reason = "framemd5 校验超时（$limit 秒）"; break }
                if (Test-QueueCancelled) { $reason = '校验期间收到取消'; break }
                continue
            }

            $line1 = $null; $line2 = $null
            try { $line1 = $t1.GetAwaiter().GetResult(); $line2 = $t2.GetAwaiter().GetResult() } catch { $reason = "读取 framemd5 输出失败：$($_.Exception.Message)"; break }
            $t1 = $null; $t2 = $null

            if ($null -eq $line1 -and $null -eq $line2) { break }              # 两边同时结束
            if ($null -eq $line1 -or $null -eq $line2) {
                $reason = "帧数不一致（源=$(if ($null -eq $line1) { '已结束' } else { '还有帧' })，输出=$(if ($null -eq $line2) { '已结束' } else { '还有帧' })，第 $($frames + 1) 帧处）"
                break
            }

            $h1 = Get-FrameMd5Hash $line1
            $h2 = Get-FrameMd5Hash $line2
            if ($null -eq $h1 -or $null -eq $h2) { continue }                   # 表头/空行不计帧

            $frames++
            if ($h1 -ne $h2) { $reason = "第 $frames 帧哈希不一致（源 $h1 / 输出 $h2）"; break }
        }
    } finally {
        $sw.Stop()
        foreach ($p in @($p1, $p2)) {
            try { if (-not $p.HasExited) { $p.Kill($true) } } catch { }
            $p.Dispose()
        }
    }

    if ($timedOut) {
        Write-Event -Event 'audio-verify-md5-timeout' -File $OutputPath -Extra @{ level = 'error'; timeoutSeconds = $limit }
        return @{ Ok = $false; Reason = $reason; Frames = $frames }
    }
    if ($reason) {
        Write-Event -Event 'audio-verify-md5-mismatch' -File $OutputPath -Extra @{ level = 'error'; frames = $frames; reason = $reason }
        return @{ Ok = $false; Reason = $reason; Frames = $frames }
    }
    if ($frames -eq 0) { return @{ Ok = $false; Reason = 'framemd5 没有产生任何帧，无法证明无损'; Frames = 0 } }
    return @{ Ok = $true; Reason = ''; Frames = $frames }
}

function Test-AudioDecodable {
    param([string]$Path, [double]$DurationSeconds = 0)
    $limit = Resolve-StageTimeout -Configured $VerifyTimeoutSeconds -DurationSeconds $DurationSeconds -Factor 3 -Minimum 180
    $result = Invoke-AudioNative -FilePath $script:FFmpeg -TimeoutSeconds $limit -Stage 'verify-decode' -Arguments @(
        '-v', 'error', '-i', $Path, '-map', '0:a', '-f', 'null', '-')
    if ($result.TimedOut) {
        Write-Event -Event 'audio-verify-decode-timeout' -File $Path -Extra @{ level = 'error'; timeoutSeconds = $limit }
        return @{ Ok = $false; Reason = "解码验证超时（$limit 秒）：疑似坏盘、网盘断连或解码器卡死" }
    }
    $err = $result.Error
    if ($result.ExitCode -ne 0 -or $err.Trim()) {
        return @{ Ok = $false; Reason = "解码验证失败$(if ($err.Trim()) { '：' + ($err -split "`n")[0] } else { '' })" }
    }
    return @{ Ok = $true; Reason = '' }
}

function Test-AudioVerified {
    param([System.IO.FileInfo]$File, [hashtable]$Target, [string]$PlanName, [double]$DurationSeconds = 0)
    if ($PlanName -eq 'flac') {
        $cmp = Test-AudioMd5Equal -SourcePath $File.FullName -OutputPath $Target.Partial -DurationSeconds $DurationSeconds
        if (-not $cmp.Ok) {
            return @{ Ok = $false; Reason = "framemd5 逐流比对未通过（输出非无损）：$($cmp.Reason)" }
        }
        return @{ Ok = $true; Reason = '' }
    }
    return Test-AudioDecodable -Path $Target.Partial -DurationSeconds $DurationSeconds
}

# ---- 事件（SPEC §4.2：JSONL，id kebab-case）----
function Write-Event {
    param([string]$Event, [string]$File, [hashtable]$Extra = @{})
    $o = [ordered]@{
        timestampUtc = (Get-Date).ToUniversalTime().ToString('o')
        level = 'info'
        event = $Event
        file = $File
    }
    foreach ($k in $Extra.Keys) { $o.$k = $Extra[$k] }
    ($o | ConvertTo-Json -Compress) | Add-Content -LiteralPath $script:EventsPath -Encoding utf8
}

# ---- 队列机器接口（技术方案 §8.4；三引擎各自内联，不抽公共模块）----
function Write-QueueProgress {
    param([string]$Stage, [double]$Percent, [hashtable]$Extra = @{})
    if (-not ($script:QueueActive -and $QueueProgressPath -and $script:QueueProgressOk)) { return }
    $o = [ordered]@{
        schemaVersion = $script:QueueContractSchemaVersion; engine = $script:QueueEngineName
        stage = $Stage; percent = [math]::Round($Percent, 2)
        fps = $null; speed = $null; etaSeconds = $null; encoder = $null
        sourceBytes = $null; outputBytes = $null
        timestampUtc = (Get-Date).ToUniversalTime().ToString('o'); jobId = $QueueJobId
    }
    foreach ($k in $Extra.Keys) { $o.$k = $Extra[$k] }
    try {
        [IO.File]::AppendAllText($QueueProgressPath, (($o | ConvertTo-Json -Compress) + "`n"), [Text.UTF8Encoding]::new($false))
    } catch {
        # 报告失败不能拖垮编码：记一条警告后降级为不再写（Review Focus #4）
        $script:QueueProgressOk = $false
        Write-Event -Event 'queue-progress-write-failed' -File '' -Extra @{ level = 'warn'; reason = $_.Exception.Message }
    }
}

# ---- 外部进程执行器（V3.29.8）----
# 等待 / 强杀 / 双流捕获统一到 lib\Fbe.Common.ps1（Invoke-CapturedNative、Stop-NativeProcessTree），
# 音频这里只剩两个包装，保住音频特有的两点：
#   1) 等待期间轮询取消文件——以前只在 ffmpeg 返回之后才看一眼取消，进程卡死时按取消完全无效；
#   2) 超时/取消杀掉后收不回来就抛错，而不是继续去读 ExitCode。
# v3.29.6 审计指出的"每个引擎各有一套 ReadToEndAsync + 等待 + 强杀"到此只剩一份实现。

function Stop-AudioProcessTree {
    # 强杀之后必须有收敛窗口：进程处于不可中断状态时，裸 WaitForExit() 会把调用方一起挂死。
    param([Diagnostics.Process]$Process, [string]$Context)
    if (-not (Stop-NativeProcessTree -Process $Process -SettleMilliseconds 10000 -Context $Context)) {
        throw "进程在强制终止后 10 秒仍未退出（$Context），疑似驱动/内核态阻塞"
    }
}

function Invoke-AudioNative {
    param(
        [string]$FilePath,
        [string[]]$Arguments,
        [int]$TimeoutSeconds = 0,
        [string]$Stage = 'native',
        [switch]$PollCancel
    )
    # stderr 边跑边落盘：被强杀的 ffmpeg 也留下已经产生的错误行，不再因为 ReadToEndAsync 没返回而丢日志。
    $captured = Invoke-CapturedNative -FilePath $FilePath -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds `
        -Stage $Stage -PollCancel:$PollCancel -PollMilliseconds 250 -BelowNormal -DrainMilliseconds 5000
    return [pscustomobject]@{
        ExitCode = $captured.ExitCode
        Output = $captured.Output
        Error = $captured.Error
        TimedOut = $captured.TimedOut
        Cancelled = $captured.Cancelled
        TimeoutSeconds = $TimeoutSeconds
    }
}
function Get-QueueFileResults {
    # 逐文件结果（V3.25.0）：队列把多个文件合成一次运行时，批次级 status 说不清每个文件的结局。
    return @($rows | ForEach-Object {
        [ordered]@{
            path = [string]$_.FullPath
            status = [string]$_.Status
            output = [string]$_.OutputPath
            skipReason = [string]$_.Reason
            validationLevel = [string]$_.ValidationLevel
        }
    })
}

function Write-QueueResult {
    param([int]$ExitCode, [string]$Status, [string]$Output, [string]$SkipReason = '', [string]$ManifestPath = '', [string]$ValidationLevel = '', [object[]]$Files = $null)
    if (-not ($script:QueueActive -and $QueueResultPath)) { return }
    $o = [ordered]@{
        schemaVersion = $script:QueueContractSchemaVersion; engine = $script:QueueEngineName
        exitCode = $ExitCode; status = $Status; output = $Output; skipReason = $SkipReason
        manifestPath = $ManifestPath; validationLevel = $ValidationLevel; jobId = $QueueJobId; runId = $script:RunId
    }
    if ($null -ne $Files) { $o['files'] = @($Files) }
    try {
        $tmp = $QueueResultPath + '.tmp'
        [IO.File]::WriteAllText($tmp, ($o | ConvertTo-Json -Compress), [Text.UTF8Encoding]::new($false))
        Move-Item -LiteralPath $tmp -Destination $QueueResultPath -Force
    } catch {
        # 退出码必须反映真实处理结果，不因报告写失败变成 FAILED（Review Focus #4）
        Write-Event -Event 'queue-result-write-failed' -File '' -Extra @{ level = 'warn'; reason = $_.Exception.Message }
    }
}

# ---- 日志目录（V3.25.15：默认不再写进输出/源目录）----
# 空 = %LOCALAPPDATA%\FFmpegBatchEncoder\logs\audio\<runId>；显式给 -LogDir/-LogDirectory 则原样使用。
$script:RunId = [guid]::NewGuid().ToString('N')
if (-not $LogDir) {
    if ($WhatIf) {
        # 预检只看一眼，不往默认日志根堆目录。
        $LogDir = Join-Path ([IO.Path]::GetTempPath()) ("ffmpeg-batch-encoder-audio-plan-{0}" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    } else {
        $LogDir = Join-Path ([IO.Path]::Combine([Environment]::GetFolderPath('LocalApplicationData'), 'FFmpegBatchEncoder', 'logs', 'audio')) $script:RunId
    }
}
$script:LogDirFallback = $null
try {
    # V3.29.60：必须用 [IO.Directory]::CreateDirectory 并且核验真的建出来了。
    # 以前用 New-Item -ItemType Directory -Force：父级是个文件时它既不报错也不建目录，
    # 降级分支永远不触发，接着写 events-*.jsonl 才炸在 Add-Content 上（整批 exit 1）。
    [void][IO.Directory]::CreateDirectory($LogDir)
    if (-not (Test-Path -LiteralPath $LogDir -PathType Container)) { throw "目录没能建出来：$LogDir" }
} catch {
    $failedLogDir = $LogDir
    $LogDir = Join-Path ([IO.Path]::GetTempPath()) ("ffmpeg-batch-encoder-audio-logs-{0}" -f $script:RunId)
    [void][IO.Directory]::CreateDirectory($LogDir)
    $script:LogDirFallback = @{ requested = $failedLogDir; fallback = $LogDir; error = $_.Exception.Message }
}

# ---- 批次主流程：探测 → 路由 → 编码 → 验证 → 发布（技术方案 §10.2）----
$stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss')
$script:EventsPath = Join-Path $LogDir ("events-audio-{0}.jsonl" -f $stamp)
$reportPath = Join-Path $LogDir ("report-audio-{0}.csv" -f $stamp)
$summaryPath = Join-Path $LogDir ("summary-audio-{0}.json" -f $stamp)

if ($script:LogDirFallback) {
    Write-Event -Event 'log-dir-fallback' -File '' -Extra @{
        level = 'warn'
        requested = $script:LogDirFallback.requested
        fallback = $script:LogDirFallback.fallback
        error = $script:LogDirFallback.error
    }
}

if ($script:ListMode -and $script:ListSkipped -and $script:ListSkipped.Count -gt 0) {
    Write-Event -Event 'input-list-entries-skipped' -File '' -Extra @{ level = 'warn'; count = $script:ListSkipped.Count; sample = (@($script:ListSkipped | Select-Object -First 5)) -join '；' }
}

Write-Event -Event 'batch-start' -File '' -Extra @{
    input = $InputPath
    preset = $Preset
    outputMode = $OutputMode
    output = $(if ($OutputMode -eq 'external') { $OutputPath } else { '' })
    whatIf = [bool]$WhatIf
    # -1 是"按时长自动"，不是"关闭"：把配置值原样记下来，排障时能区分三种语义
    probeTimeoutSeconds = $ProbeTimeoutSeconds
    encodeTimeoutSeconds = $EncodeTimeoutSeconds
    verifyTimeoutSeconds = $VerifyTimeoutSeconds
}

$candidates = @(Get-AudioCandidates)   # 单文件输入时函数只返回一个 FileInfo，没有 Count；包成数组才能在 strict mode 下取长度
Assert-AudioNoOutputCollision -Files $candidates -PresetName $Preset
$rows = [System.Collections.Generic.List[object]]::new()
$failed = 0
$needsAttention = 0   # FAILED / UNTRACKED / STALE：需人工处理，exit 1
$total = $candidates.Count
$idx = 0
$script:LastOutputPath = ''
foreach ($file in $candidates) {
    $idx++
    # V3.29.24：逐文件异常隔离。主循环以前没有 per-file try/catch，而报表(907)/summary(915)
    # 在循环之后：任何一个文件抛异常（建目录、删 partial、取文件、写 sidecar、写事件）都会冒出
    # 循环——整批中止、剩余文件不处理，连已处理文件的结局都落不下盘。视频引擎有 Invoke-One
    # 这一层，音频漏了。这里先给 catch 备好默认值，异常只把本文件记 FAILED，循环继续。
    $plan = @{ Status = 'FAILED'; Plan = ''; Reason = '未处理' }
    $probeProps = @{ Codec = ''; SampleRate = ''; Channels = 0; BitDepth = 0; DurationSeconds = 0; AudioTracks = 0; HasAttachedPic = $false }
    $extra = @{ OutputBytes = ''; GainPercent = ''; LargerThanSource = 'False'; ValidationLevel = ''; OutputPath = '' }
    $target = $null
    try {
        # 协作取消检查点：文件边界（Review Focus #3：不留半正式文件）
        if (Test-QueueCancelled) { $script:QueueCancelRequested = $true; break }
        Write-QueueProgress -Stage 'file-start' -Percent (($idx - 1) / $total * 100) -Extra @{ source = $file.FullName; index = $idx; total = $total }
        $pct = $idx / $total * 100
        $extra = @{
            OutputBytes = ''; GainPercent = ''; LargerThanSource = 'False'; ValidationLevel = ''; OutputPath = ''
        }
        Write-QueueProgress -Stage 'probe' -Percent (($idx - 0.9) / $total * 100) -Extra @{ sourceBytes = $file.Length; source = $file.FullName; index = $idx; total = $total }
        $probe = Get-AudioProbe -Path $file.FullName
        if (-not $probe.Ok) {
            $plan = @{ Status = 'SKIPPED_UNSUPPORTED'; Plan = ''; Reason = [string]$probe.Reason }
            $probeProps = @{ Codec = ''; SampleRate = ''; Channels = 0; BitDepth = 0; DurationSeconds = 0; AudioTracks = 0; HasAttachedPic = $false }
        } else {
            $plan = Get-AudioPlan -Probe $probe -PresetName $Preset -Extension $file.Extension.ToLowerInvariant()
            $probeProps = $probe
            if ($plan.Status -eq 'PLANNED') {
                $target = Get-AudioOutputTarget -File $file -PlanName $plan.Plan
                $extra.OutputPath = $target.Dest
                # V3.29.21：判定"有没有本工具的清单"要沿"集中目录 → 产物旁"找。
                # 只认规范位置时，升级到 3.29.20（清单改成集中）或换过 -ManifestDirectory 之后，
                # 旧产物旁边的 sidecar 会被无视，整批音频被判成无主。
                $existingSidecar = Get-ExistingAudioManifestPath $target.Dest
                if ($WhatIf) {
                    # 计划模式：只出 PLANNED 行，不编码不产出
                }
                elseif ((Test-Path -LiteralPath $target.Dest) -and (
                        -not $Overwrite -or
                        # V3.29.20：源目录模式下的无主同名文件即使给了 -Overwrite 也不覆盖（与视频/图片统一），
                        # 只有 -ReplaceUntracked 显式放行才落到编码分支。
                        ($OutputMode -eq 'source' -and
                         -not (Test-Path -LiteralPath $existingSidecar) -and
                         -not $ReplaceUntracked))) {
                    # 既有目标三态判定（对齐视频/图片引擎先例：无 sidecar 不覆盖）
                    $destBytes = (Get-Item -LiteralPath $target.Dest).Length
                    if (-not (Test-Path -LiteralPath $existingSidecar)) {
                        $plan = @{ Status = 'SKIPPED_UNTRACKED_EXISTING'; Plan = ''; Reason = '目标已存在但无 sidecar，不覆盖；确认是产物后用 -ReplaceUntracked 显式替换' }
                        if ($script:ManifestChainState -eq 'conflict') {
                            # §4.5：多份旧清单互相矛盾 → 不采信任一份，按未托管处理并说清矛盾在哪。
                            $plan.Reason = "目标已存在，多份旧清单互相矛盾（$($script:ManifestChainConflict)），不采信任一份；确认后用 -ReplaceUntracked 显式替换"
                            Write-Event -Event 'file-skip-manifest-conflict' -File $target.Dest -Extra @{
                                source = $file.FullName; output = $target.Dest; detail = $script:ManifestChainConflict
                            }
                            Write-Host ("目标文件的多份来源清单互相矛盾（{0}）；按未托管处理：{1}" -f $script:ManifestChainConflict, $target.Dest) -ForegroundColor Yellow
                        }
                        $needsAttention++
                    }
                    elseif (Test-SidecarMatches -SidecarPath $existingSidecar -File $file -DestBytes $destBytes -FingerprintMode $ResumeFingerprint) {
                        $plan = @{ Status = 'SKIPPED_EXISTS'; Plan = ''; Reason = 'sidecar 匹配，复用既有产物' }
                    }
                    else {
                        $plan = @{ Status = 'SKIPPED_STALE_EXISTING'; Plan = ''; Reason = 'sidecar 不匹配（源或参数已变），需 -Overwrite 重编码' }
                        $needsAttention++
                    }
                }
                elseif ($Preset -eq 'archive' -and $probe.AudioTracks -gt 1) {
                    # FLAC 容器单音轨：多音轨归档必然丢轨，预检直接失败而不是留给 ffmpeg 报错
                    $plan = @{ Status = 'FAILED'; Plan = ''; Reason = "多音频轨（$($probe.AudioTracks)）无法归档到 FLAC 单轨容器" }
                    $failed++
                }
                else {
                    # ffmpeg 不会自建输出目录：镜像子目录必须先建好再编码
                    New-Item -ItemType Directory -Path $target.DestDir -Force | Out-Null
                    $srcStamp = Get-Item -LiteralPath $file.FullName -Force   # 发布前复核源未变的基准（PRD §5.4 #7）
                    # V3.29.19：内容基准必须在编码开始前取（发布后再算等于用"当前源"给"旧内容的产物"背书）。
                    # V3.29.34：metadata 口径不读全文——编码前的基准哈希留空，发布前复核退到长度 + mtime
                    # （Test-FileFingerprint 对空哈希就是这个语义），sidecar 也不写哈希。
                    $srcSha = if ($ResumeFingerprint -eq 'hash') { Get-AudioFileSha256 -Path $file.FullName } else { '' }
                    Write-QueueProgress -Stage 'encode' -Percent (($idx - 0.75) / $total * 100) -Extra @{ sourceBytes = $file.Length; source = $file.FullName; index = $idx; total = $total }
                    $enc = Invoke-AudioEncode -File $file -Target $target -Probe $probe -PlanName $plan.Plan
                    if ($enc.Cancelled) {
                        # 编码中被取消（执行器轮询到取消文件后已强杀 ffmpeg）：丢弃本 RunId 的 partial
                        Remove-Item -LiteralPath $target.Partial -Force -ErrorAction SilentlyContinue
                        $script:QueueCancelRequested = $true
                        break
                    }
                    if (-not $enc.Ok) {
                        $plan = @{ Status = 'FAILED'; Plan = ''; Reason = [string]$enc.Reason }
                        $failed++
                    }
                    elseif (Test-QueueCancelled) {
                        # 编码期间收到取消：丢弃本 RunId 的 partial，不进入验证/发布
                        Remove-Item -LiteralPath $target.Partial -Force -ErrorAction SilentlyContinue
                        $script:QueueCancelRequested = $true
                        break
                    }
                    else {
                        Write-QueueProgress -Stage 'verify' -Percent (($idx - 0.5) / $total * 100) -Extra @{ sourceBytes = $file.Length; outputBytes = $enc.Bytes; source = $file.FullName; index = $idx; total = $total }
                        $verify = Test-AudioVerified -File $file -Target $target -PlanName $plan.Plan -DurationSeconds ([double]$probe.DurationSeconds)
                        if (-not $verify.Ok) {
                            Remove-Item -LiteralPath $target.Partial -Force
                            $plan = @{ Status = 'FAILED'; Plan = ''; Reason = [string]$verify.Reason }
                            $failed++
                        }
                        elseif (Test-QueueCancelled) {
                            # 发布原子替换前的最后一道取消检查点（Review Focus #3）
                            Remove-Item -LiteralPath $target.Partial -Force
                            $script:QueueCancelRequested = $true
                            break
                        }
                        else {
                            $gain = if ($file.Length -gt 0) { [math]::Round((1 - $enc.Bytes / $file.Length) * 100, 2) } else { 0 }
                            $larger = $enc.Bytes -ge $file.Length
                            if ($Preset -eq 'archive' -and $gain -lt $AudioMinGainPercent) {
                                # 收益门槛仅 archive（技术方案 §9.2：有损预设按质量目标，不走门槛）
                                Remove-Item -LiteralPath $target.Partial -Force
                                $plan = @{ Status = 'SKIPPED_LOW_GAIN'; Plan = ''; Reason = "收益 {0}% 低于门槛 {1}%，不发布" -f $gain, $AudioMinGainPercent }
                                $extra.OutputBytes = $enc.Bytes; $extra.GainPercent = $gain; $extra.LargerThanSource = "$larger"
                            }
                            elseif (-not (Test-AudioSourceUnchanged -File $file -Length $srcStamp.Length -WriteTimeUtc $srcStamp.LastWriteTimeUtc -Sha256 $srcSha)) {
                                # 编码期间源被改写（含"同长度同时间戳"的改写）：partial 对应的是旧源，不能发布（PRD §5.4 #7）
                                Remove-Item -LiteralPath $target.Partial -Force
                                $plan = @{ Status = 'FAILED'; Plan = ''; Reason = '编码期间源文件已变化，不发布' }
                                $failed++
                            }
                            else {
                                Write-QueueProgress -Stage 'publish' -Percent (($idx - 0.25) / $total * 100) -Extra @{ sourceBytes = $file.Length; outputBytes = $enc.Bytes; source = $file.FullName; index = $idx; total = $total }
                                $publishError = ''
                                try {
                                    Publish-AudioFile -Partial $target.Partial -Dest $target.Dest
                                } catch {
                                    # 替换失败且回滚失败会抛到这里：本文件记 FAILED，带上备份路径的原始信息，整批继续。
                                    $publishError = $_.Exception.Message
                                }
                                if ($publishError) {
                                    Remove-Item -LiteralPath $target.Partial -Force -ErrorAction SilentlyContinue
                                    $plan = @{ Status = 'FAILED'; Plan = ''; Reason = "发布失败：$publishError" }
                                    $failed++
                                } else {
                                    $destBytes = (Get-Item -LiteralPath $target.Dest).Length
                                    # V3.29.21：集中清单替换成功后，清掉产物旁的旧 sidecar（与视频引擎同口径）。
                                    # 否则集中目录被清掉时，回退会读到"上一版产物"的指纹，把新产物判成 STALE。
                                    $legacySidecar = $target.Dest + ".audio-batch.json"
                                    if ($legacySidecar -ne $target.Sidecar -and (Test-Path -LiteralPath $legacySidecar)) {
                                        Remove-Item -LiteralPath $legacySidecar -Force
                                    }
                                    # sidecar 记编码前的基准（长度/mtime/哈希），不记发布后重算的当前值。
                                    Write-AudioSidecar -SidecarPath $target.Sidecar -File $file -Dest $target.Dest -DestBytes $destBytes -Probe $probe -ValidationLevel 'FULL_DECODE' -SourceSha256 $srcSha -SourceLength $srcStamp.Length -SourceLastWriteUtcTicks $srcStamp.LastWriteTimeUtc.Ticks -FingerprintMode $ResumeFingerprint
                                    $plan = @{ Status = 'COMPLETED'; Plan = $plan.Plan; Reason = '已发布' }
                                    $extra.OutputBytes = $destBytes; $extra.GainPercent = $gain; $extra.LargerThanSource = "$larger"
                                    $extra.ValidationLevel = 'FULL_DECODE'
                                    $script:LastOutputPath = $target.Dest
                                }
                            }
                        }
                    }
                }
            }
        }
    } catch {
        $caught = $_
        $plan = @{ Status = 'FAILED'; Plan = ''; Reason = "处理异常：$($caught.Exception.Message)" }
        $failed++
        if ($null -ne $target) {
            try { Remove-Item -LiteralPath $target.Partial -Force -ErrorAction SilentlyContinue } catch { }
        }
        try {
            Write-Event -Event 'file-exception' -File $file.Name -Extra @{ level = 'error'; reason = [string]$plan.Reason; exceptionType = $caught.Exception.GetType().Name }
        } catch { }
    }
    if ($plan.Status -eq 'FAILED') { Write-Event -Event 'file-failed' -File $file.Name -Extra @{ reason = [string]$plan.Reason } }
    elseif ($plan.Status -eq 'COMPLETED') { Write-Event -Event 'file-completed' -File $file.Name -Extra @{ output = $extra.OutputPath; bytes = $extra.OutputBytes } }
    else { Write-Event -Event 'file-skipped' -File $file.Name -Extra @{ status = $plan.Status; reason = [string]$plan.Reason } }
    Write-Host ("{0} → {1}{2}" -f $file.Name, $plan.Status, $(if ($plan.Plan) { "（$($plan.Plan)）" } else { '' }))
    Write-QueueProgress -Stage 'completed' -Percent $pct -Extra @{ sourceBytes = $file.Length; outputBytes = $extra.OutputBytes; source = $file.FullName; index = $idx; total = $total }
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
        OutputBytes = $extra.OutputBytes
        GainPercent = $extra.GainPercent
        LargerThanSource = $extra.LargerThanSource
        ValidationLevel = $extra.ValidationLevel
        OutputPath = $extra.OutputPath
    })
    # V3.27.0：逐文件结局事件，分块组的段不必等整组结束才落状态。
    if ($script:QueueActive) {
        $doneOutput = if ($plan.Status -in @('COMPLETED', 'SKIPPED_EXISTS')) { [string]$extra.OutputPath } else { '' }
        Write-QueueProgress -Stage 'file-done' -Percent 100 -Extra @{
            source = $file.FullName; index = $idx; total = $total
            status = $plan.Status; skipReason = [string]$plan.Reason
            output = $doneOutput; validationLevel = [string]$extra.ValidationLevel
        }
    }
}

# ---- 报表与汇总 ----
$rows | Export-Csv -LiteralPath $reportPath -NoTypeInformation -Encoding utf8BOM

$completed = @($rows | Where-Object Status -eq 'COMPLETED').Count
$skipped = @($rows | Where-Object { $_.Status -like 'SKIPPED_*' }).Count
# shortcut: 空集管道 Measure-Object 结果为 $null，StrictMode 下 .Sum 会抛——先判空再求和
$srcBytes = if ($rows.Count -gt 0) { [long](($rows | Measure-Object -Property SourceBytes -Sum).Sum) } else { 0 }
$outBytes = if ($completed -gt 0) { [long](($rows | Where-Object Status -eq 'COMPLETED' | Measure-Object -Property OutputBytes -Sum).Sum) } else { 0 }
$reduction = if ($srcBytes -gt 0) { [math]::Round((1 - $outBytes / $srcBytes) * 100, 2) } else { 0 }
$summary = [ordered]@{
    schemaVersion = 1
    runId = $script:RunId
    preset = $Preset
    outputMode = $OutputMode
    filesFound = $rows.Count
    completed = $completed
    skipped = $skipped
    failed = $failed
    sourceBytes = $srcBytes
    outputBytes = $outBytes
    reductionPercent = $reduction
    report = $reportPath
    events = $script:EventsPath
    createdAtUtc = (Get-Date).ToUniversalTime().ToString('o')
}
$summary | ConvertTo-Json | Set-Content -LiteralPath $summaryPath -Encoding utf8BOM
Write-Event -Event 'batch-summary' -File '' -Extra @{ completed = $completed; skipped = $skipped; failed = $failed }

$byStatus = @{}
foreach ($r in $rows) {
    $seen = $byStatus[$r.Status]
    if ($null -eq $seen) { $seen = 0 }
    $byStatus[$r.Status] = 1 + $seen
}
Write-Host ""
Write-Host ("音频批次完成$(if ($WhatIf) { '（计划模式）' } else { '' })：共 {0} 个候选，报表 {1}" -f $rows.Count, $reportPath)
foreach ($kv in $byStatus.GetEnumerator() | Sort-Object Name) {
    Write-Host ("  {0} × {1}" -f $kv.Key, $kv.Value)
}

if ($script:QueueCancelRequested) {
    Write-Host "队列取消：已停止，未发布的 partial 已清理"
    Write-QueueProgress -Stage 'cancelled' -Percent (($idx - 1) / $total * 100)
    Write-QueueResult -ExitCode 90 -Status 'cancelled' -Output $script:LastOutputPath -Files (Get-QueueFileResults)
    exit 90
}
if ($failed -gt 0 -or $needsAttention -gt 0) {
    Write-QueueResult -ExitCode 1 -Status 'failed' -Output $script:LastOutputPath -Files (Get-QueueFileResults)
    if ($ExitWithCode) { exit 1 }
}
else {
    # 批次级验证等级：有一行 COMPLETED 且 FULL_DECODE 才算；全跳过时为空
    $script:QueueValidationLevel = if (@($rows | Where-Object { $_.Status -eq 'COMPLETED' -and $_.ValidationLevel -eq 'FULL_DECODE' }).Count -gt 0) { 'FULL_DECODE' } else { '' }
    Write-QueueProgress -Stage 'completed' -Percent 100
    Write-QueueResult -ExitCode 0 -Status 'completed' -Output $script:LastOutputPath -ManifestPath $reportPath -ValidationLevel $script:QueueValidationLevel -Files (Get-QueueFileResults)
}
exit 0
