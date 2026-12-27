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
    [ValidateSet("metadata","sample","hash")][string]$ResumeFingerprint = "hash"   # 续跑判定口径（与视频/图片引擎同名同义）：hash = 比全量 SHA-256；sample（V3.29.147）= 比头/中/尾各 1 MiB 抽样指纹；metadata = 只比长度+mtime
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
# 公共函数（路径 / 取值 / 格式化 / 队列小工具）只在 lib\Fbe.Common.ps1 定义一份，三个引擎点源同一份。
$commonLib = Join-Path $PSScriptRoot "lib\Fbe.Common.ps1"
if (-not (Test-Path -LiteralPath $commonLib -PathType Leaf)) { throw "缺少公共库：$commonLib" }
. $commonLib

# 音频引擎 内部职责模块（V3.29.125 Phase 1）：函数实现按职责拆到 lib\audio\*.ps1，由入口脚本在顶层点源。
# 外部 CLI / 参数 / 输出 / 清单 / 事件与拆分前保持一致；故障排查时按职责去对应模块找实现。
$lib_audioDir = Join-Path $PSScriptRoot "lib\audio"
if (-not (Test-Path -LiteralPath $lib_audioDir -PathType Container)) { throw "缺少模块目录：$lib_audioDir" }
foreach ($lib_audioFile in @(Get-ChildItem -LiteralPath $lib_audioDir -Filter "*.ps1" -File | Sort-Object Name)) {
    . $lib_audioFile.FullName
}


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
# V3.29.129：音频清单补记 ffmpeg 版本（报告 jobs.csv EngineVersion / engine-versions.json 需要）。
$script:FFmpegVersion = try { [string]((& $script:FFmpeg -version 2>$null | Select-Object -First 1)) } catch { "" }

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

# ---- 探测（技术方案 §5.1：attached_pic 不计为视频流）----
# ---- 路由（纯函数，技术方案 §9.2）----
# V3.29.25：补 tak/als/shn——ffmpeg 的无损编码里这三种很常见（tak 尤其），漏在名单外时
# archive 预设会把它们判成"有损源"直接 SKIPPED_ALREADY_LOSSY，等于整批不归档还不报错。
$script:LosslessCodecs = @('alac','ape','truehd','mlp','wavpack','wmalossless','tta','tak','als','shn')
# ---- 输出目标（PRD §5.1/§5.2：external 镜像目录结构，source 源文件旁）----
# 输出路径冲突预检（PRD §5.4 #5、OUTPUT §6：对齐图片引擎 Assert-NoOutputCollision）
# 不同源文件映射到同一产物路径（如 a.aiff 与 a.aif 同目录）时，整批在任何编码前终止；
# 不自动改名，-Overwrite 也不放行——否则后一个会静默覆盖前一个的产物。
# 发布前复核源文件未变（PRD §5.4 #7：只替换本工具产出、且基于当前源）：编码期间源被改写则丢弃 partial。
# V3.29.19：与视频/图片引擎对齐，除了大小与 mtime 还要比内容 SHA-256——"同长度、同时间戳"的改写
# （备份还原、同步工具回写、脚本原地覆盖后恢复 mtime）只靠前两项抓不到。
# 发布：目标已存在（-Overwrite 重编码）时原子替换，不支持 ReplaceFile 的卷（exFAT/FAT32、部分 SMB）
# 回退到"备份旧文件 → 移动新文件"，失败回滚。实现与视频引擎共用 lib\Fbe.Common.ps1 里的同一条路径
# （V3.29.19 前音频只有裸 File.Replace，外接盘/NAS 上的覆盖会直接失败）。
# ---- sidecar（对齐图片引擎 .image-batch.json 先例）----
# V3.29.19：source.sha256 写"编码开始前取到的基准哈希"，不再在发布后重算。
# 发布后重算等于把"当前源"记成"本次产物对应的源"——源在编码期间被同长度改写时，
# 产物来自旧内容而 sidecar 却为新内容背书，下次续跑会把不一致的产物判成 SKIPPED_EXISTS。
# ---- 编码（技术方案 §9.2 参数表）----
# ---- 验证（技术方案 §9.3：无损 framemd5 逐流比对，有损全解码无错）----
# ---- 事件（SPEC §4.2：JSONL，id kebab-case）----
# ---- 队列机器接口（技术方案 §8.4；三引擎各自内联，不抽公共模块）----
# ---- 外部进程执行器（V3.29.8）----
# 等待 / 强杀 / 双流捕获统一到 lib\Fbe.Common.ps1（Invoke-CapturedNative、Stop-NativeProcessTree），
# 音频这里只剩两个包装，保住音频特有的两点：
#   1) 等待期间轮询取消文件——以前只在 ffmpeg 返回之后才看一眼取消，进程卡死时按取消完全无效；
#   2) 超时/取消杀掉后收不回来就抛错，而不是继续去读 ExitCode。
# v3.29.6 审计指出的"每个引擎各有一套 ReadToEndAsync + 等待 + 强杀"到此只剩一份实现。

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
    # V3.29.147：hash/sample 口径下编码前持有的源文件只读排他句柄（FileShare.Read），本文件收口时在 finally 释放。
    $sourceReadLock = $null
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
                    # V3.29.147：与视频/图片引擎同一条取舍——hash/sample 口径先拿源文件只读排他句柄（FileShare.Read），
                    # ffmpeg 照常能读，其它程序在编码/验证/发布期间写、删、改名会因共享冲突失败；内容被钉住后
                    # 发布前不必再把源整读一遍（hash 口径原来编码前同步一次、发布前 Test-FileFingerprint 又全读一次）。
                    # 拿不到句柄（已有写占用/共享模式不支持）记事件后退回原来的发布前二次复核。
                    $sourceLockSkipReverify = $false
                    if ($ResumeFingerprint -eq 'hash' -or $ResumeFingerprint -eq 'sample') {
                        try {
                            $sourceReadLock = [IO.FileStream]::new($file.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read, 1, [IO.FileOptions]::None)
                            $sourceLockSkipReverify = $true
                            Write-Event -Event 'source-lock-acquired' -File $file.Name -Extra @{ level = 'debug'; message = '已持有源文件读锁（编码/验证/发布期间阻止写入与改名）'; source = $file.FullName; skipPublishRehash = $true; fingerprintMode = [string]$ResumeFingerprint }
                        } catch {
                            Write-Event -Event 'source-lock-unavailable' -File $file.Name -Extra @{ level = 'warn'; message = '无法取得源文件读锁（可能有程序正打开写入），退回发布前二次复核'; source = $file.FullName; reason = $_.Exception.Message; fingerprintMode = [string]$ResumeFingerprint }
                        }
                    }
                    # V3.29.19：内容基准必须在编码开始前取（发布后再算等于用"当前源"给"旧内容的产物"背书）。
                    # V3.29.34：metadata 口径不读全文——基准哈希留空，发布前复核退到长度 + mtime，sidecar 也不写哈希。
                    # V3.29.147：sample 口径只取抽样指纹（头/中/尾各 1 MiB），sidecar 写 source.sampleSha256、不写全量 sha256。
                    $srcSha = if ($ResumeFingerprint -eq 'hash') { Get-AudioFileSha256 -Path $file.FullName } else { '' }
                    $srcSample = if ($ResumeFingerprint -eq 'sample') { Get-SampledFileSha256 -Path $file.FullName } else { '' }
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
                            else {
                                # V3.29.147：源是否在编码期间被改写。处理前拿到源文件读锁（hash/sample 口径）且
                                # 基准就是在锁下/锁前取得时，内容已被钉住——跳过发布前二次读盘（事件 publish-source-rehash-skipped）；
                                # 拿不到锁时照旧复核全量哈希（hash）或抽样指纹（sample），metadata 只比长度+mtime。
                                $sourceChanged = $false
                                if ($sourceLockSkipReverify -and ($ResumeFingerprint -eq 'hash' -or $ResumeFingerprint -eq 'sample')) {
                                    Write-Event -Event 'publish-source-rehash-skipped' -File $file.Name -Extra @{ level = 'debug'; message = '源文件读锁自编码前持有至发布，跳过发布前二次哈希复核'; source = $file.FullName; fingerprintMode = [string]$ResumeFingerprint }
                                    $sourceChanged = -not (Test-AudioSourceUnchanged -File $file -Length $srcStamp.Length -WriteTimeUtc $srcStamp.LastWriteTimeUtc)
                                } else {
                                    $sourceChanged = -not (Test-AudioSourceUnchanged -File $file -Length $srcStamp.Length -WriteTimeUtc $srcStamp.LastWriteTimeUtc -Sha256 $srcSha -SampleSha256 $srcSample)
                                }
                                if ($sourceChanged) {
                                # 编码期间源被改写（含"同长度同时间戳"的改写）：partial 对应的是旧源，不能发布（PRD §5.4 #7）
                                Remove-Item -LiteralPath $target.Partial -Force
                                $plan = @{ Status = 'FAILED'; Plan = ''; Reason = '编码期间源文件已变化，不发布' }
                                $failed++
                            }
                            else {
                                Write-QueueProgress -Stage 'publish' -Percent (($idx - 0.25) / $total * 100) -Extra @{ sourceBytes = $file.Length; outputBytes = $enc.Bytes; source = $file.FullName; index = $idx; total = $total }
                                # V3.29.x：是否允许覆盖已存在目标，与续跑门禁同一口径（对齐图片/视频引擎）。
                                # 旧实现固定 -Overwrite:$true，门禁形同虚设——编码期间别的实例/程序在目标位
                                # 放了同名文件也会被无声替换。这里按门禁结果传，不覆盖时交给下面按竞态处理。
                                $allowReplace = $Overwrite -and -not ($OutputMode -eq 'source' -and -not (Test-Path -LiteralPath $existingSidecar) -and -not $ReplaceUntracked)
                                $publishError = ''
                                try {
                                    Publish-AudioFile -Partial $target.Partial -Dest $target.Dest -Overwrite:$allowReplace
                                } catch {
                                    # 替换失败且回滚失败会抛到这里：本文件记 FAILED，带上备份路径的原始信息，整批继续。
                                    $publishError = $_.Exception.Message
                                }
                                if ($publishError -match '目标文件已存在') {
                                    # 发布瞬间目标已存在（另一实例/程序刚创建）且未授权覆盖：按未托管既有产物处理，不算失败。
                                    Remove-Item -LiteralPath $target.Partial -Force -ErrorAction SilentlyContinue
                                    $plan = @{ Status = 'SKIPPED_UNTRACKED_EXISTING'; Plan = ''; Reason = "发布瞬间目标已存在（另一个实例或程序刚创建），未覆盖；确认后用 -ReplaceUntracked 或 -Overwrite 处理：$publishError" }
                                    $needsAttention++
                                } elseif ($publishError) {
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
                                    Write-AudioSidecar -SidecarPath $target.Sidecar -File $file -Dest $target.Dest -DestBytes $destBytes -Probe $probe -ValidationLevel 'FULL_DECODE' -SourceSha256 $srcSha -SourceSampleSha256 $srcSample -SourceLength $srcStamp.Length -SourceLastWriteUtcTicks $srcStamp.LastWriteTimeUtc.Ticks -FingerprintMode $ResumeFingerprint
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
    } finally {
        # 编码成功、失败、低收益跳过或取消 break 都经过这里：释放源文件读锁，后续文件才能正常写入/改名。
        if ($null -ne $sourceReadLock) {
            try { $sourceReadLock.Dispose() } catch { }
            $sourceReadLock = $null
        }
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
