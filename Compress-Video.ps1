#Requires -Version 7.0
# Windows PowerShell 5.1 is not supported. Verified on 5.1: native stderr redirection
# (2> / 2>>) under $ErrorActionPreference='Stop' turns any FFmpeg/FFprobe stderr line into
# a terminating RemoteException and leaves the target log empty, which breaks ffprobe,
# decode verification and the benchmark. See docs/REVIEW-HISTORY.md (V3.8.3).


[CmdletBinding()]
param(
    [Parameter(Mandatory=$false)][string]$InputPath = "",
    # V3.25.0：一次运行处理多个散落文件。UTF-8 文本，一行一个文件路径（绝对或相对当前目录），
    # 空行与 # 开头的行忽略。与 -InputPath 互斥：两者必须且只能给一个。列表里的文件不扫描目录、
    # 不受 -Recursive / -ExcludeAmbiguousExtensions 影响，但输出镜像、碰撞预检、取消与续跑语义
    # 与目录模式完全一致（镜像根取所有条目的公共父目录；跨盘时只能配 -OutputMode source）。
    [string]$InputListPath = "",
    # V3.25.1：显式镜像根，只在 -InputListPath 下生效。列表模式默认用"所有条目的公共父目录"当镜像根，
    # 但那个根取决于"这一次和谁凑在一趟里"：队列按 -ChunkSize 分组时，同一文件会随分组变化落到
    # 不同的输出子目录。调用方（队列）把批次根固定下来传进来，输出路径就与分组解耦。
    # 给了就必须是每个条目的祖先（或等于其父目录），否则启动即抛错；跨盘列表只能配 -OutputMode source。
    [string]$MirrorRoot = "",
    [string]$OutputPath = "",
    [ValidateSet("live","movie","mmd")][string]$Profile = "live",
    [ValidateSet("auto","x265","amf-hevc")][string]$Encoder = "auto",
    [ValidateRange(0,51)][int]$CRF = 0,
    [ValidateSet("ultrafast","superfast","veryfast","faster","fast","medium","slow","slower","veryslow")][string]$Preset = "slow",
    [switch]$Recursive,
    [switch]$NoDecodeVerify,
    # P-001：全解码校验失败、且归因判定为"复制进来的音频流不可解"时，是否重编码音频再校验一次。
    # off（默认）= 不加这个参数时行为与以前完全一致（同样的 FAILED、同样的事件、同样的产物）；
    # reencode = 宁可重编码音频也要发布，代价是音轨不再流复制（AAC 二次编码，有损）。
    [ValidateSet("off","reencode")][string]$AudioFallback = "off",
    [switch]$Overwrite,
    # V3.29.17：-Overwrite 只覆盖"有本工具来源清单"的产物；没有清单的同名文件一律跳过（它可能是
    # 真正的同名源，比如 movie.mp4 旁边的 movie.hevc.mp4）。这个开关是"我确认那个同名产物不是源、
    # 可以丢掉"的显式许可，只在 -OutputMode source 下生效、只影响给到它的那些文件。
    # 替换照旧走"临时文件 + 原子替换（失败回滚）"，源文件本身在任何参数下都只读。
    [switch]$ReplaceUntracked,
    [switch]$KeepFailedTemp,
    # Minimum measured size gain before publishing. 5% is the safe archive default: do not replace
    # the source with an output that is larger or saves only a negligible amount. 0 disables the gate.
    [ValidateRange(0,100)][int]$MinGainPercent = 5,
    # V3.29.11：实测收益不足（产物比源还大，或省不到门槛）时，自动换更激进的参数再编一次。
    # 0 = 关闭（V3.29.10 及以前：完整编码 + 全解码校验跑完才发现不达标，然后整份丢弃）。
    # 每次重试 AMF cqp 的 QP +4、x265 的 CRF +3；重试产物写另一个临时文件，只有真的更小才替换，
    # 所以"本来就要丢弃的文件"只会多一次机会，不会让现在能正常发布的文件变差。
    [ValidateRange(0,3)][int]$LowGainRetries = 2,
    # Output location: external preserves the historical mirrored output tree; source writes a
    # sibling *.hevc.mp4 beside each input. The source mode uses sidecar manifests to avoid rescanning
    # generated outputs and always writes to a different filename from the original.
    [ValidateSet("external","source")][string]$OutputMode = "external",
    # V3.29.14: keep *.ffmpeg-batch.json sidecars out of the source tree. When set, the manifest for
    # each output is written to (and looked up from) this directory instead of <output>.ffmpeg-batch.json.
    # The lookup key is the absolute output path, so a later run finds it again even though the file
    # is no longer adjacent — resume keeps working. Empty (default) = historical behaviour.
    [string]$ManifestDirectory = "",
    # In source-output mode, generated *.hevc.mp4 siblings are not treated as new sources on the
    # next run. Set this only when a genuine source file intentionally uses that suffix.
    [switch]$IncludeHevcNamedSources,
    [switch]$SkipExistingHEVC,
    # Resume fingerprint. "hash" re-reads the source and compares SHA-256, so a replaced file that
    # kept its size and mtime (copy, sync, backup restore, bulk rewrite) is still caught; "metadata"
    # trusts size + mtime only and is meant for batches whose sources cannot change underneath the
    # archive. The mode in force is written to the manifest and reported in the CSV and summary.
    [ValidateSet("metadata","hash")][string]$ResumeFingerprint = "hash",
    # Dry run: decide skip/scale/encode per file and report it, without starting ffmpeg or writing
    # anything. Rows are Status=PLANNED, counted as skipped, exit code stays 0.
    [switch]$Plan,
    [switch]$ExcludeAmbiguousExtensions,
    [ValidateSet(0,720,1080,1440,2160)][int]$MaxHeight = 0,
    [ValidateSet(0,720,1080,1440,2160)][int]$MaxShortEdge = 0,
    [ValidateRange(1,32)][int]$X265Pools = 8,
    [ValidateRange(1,16)][int]$X265FrameThreads = 2,
    # Decode/filter threading is the other half of "how much of the machine does one file get".
    # pools/frame-threads only bound the encoder; a 4K HEVC source still decodes and scales on every
    # logical core unless these are set. 0 keeps FFmpeg's own default (all cores) and is the
    # historical behaviour. Slice threading does not change the pixels, so these two are NOT part of
    # encoderParamHash: adding a cap must not re-encode an already verified archive.
    [ValidateRange(-1,64)][int]$DecoderThreads = -1,   # -1=自动(半核) 0=交给 ffmpeg 默认
    [ValidateRange(-1,64)][int]$FilterThreads = -1,    # 同上
    # AMF rate control. CQP uses independent QP I/P controls (defaults 24/26); these are not x265
    # CRF values. QVBR uses -CRF as its quality-level input. Quality/QP values are included in the
    # encoder signature so a changed AMF tier cannot silently reuse an output encoded with other settings.
    [ValidateSet("cqp","qvbr")][string]$AmfRateControl = "cqp",
    [ValidateSet("speed","balanced","quality")][string]$AmfQuality = "balanced",
    [ValidateRange(0,51)][int]$AmfQpI = 24,
    [ValidateRange(0,51)][int]$AmfQpP = 26,
    [switch]$AmfVbaq,
    [switch]$AmfPreAnalysis,
    # Interlaced video policy. auto applies bwdif to streams whose field_order declares interlacing;
    # skip retains the previous protective behaviour. Unknown field order is warned and passed through.
    [ValidateSet("auto","skip")][string]$InterlacePolicy = "auto",
    # When field_order says nothing (common in TS/AVI and some MKV), idet samples a few windows and
    # decides. Windows of this many seconds at 10%/50%/90% of the file; 0 disables the probe and the
    # historical "assume progressive and warn" behaviour applies. Only runs for undeclared sources.
    [ValidateRange(0,10)][int]$InterlaceProbeSeconds = 2,
    # V3.24.0 embedded cover (docs/V3.24.0-THUMBNAIL-COVER-PLAN.md). One still frame is written as an
    # attached_pic stream so Explorer can draw a thumbnail for HEVC without the system decoder. none
    # keeps the V3.23 behaviour; frame always takes a frame; source only uses the source's own cover
    # and produces nothing when there is none; auto prefers a usable source cover and falls back to a
    # frame. auto is the default from V3.24.0: an archive without a cover is indistinguishable from
    # "the file is broken" in Explorer. Existing outputs are never re-encoded for this (see the
    # output-without-thumbnail WARN); -Thumbnail none opts out, also for privacy.
    [ValidateSet("none","auto","frame","source")][string]$Thumbnail = "auto",
    # Seek position as a percentage of duration. 10% skips the black frame / logo / title card that
    # the first frame usually is, without landing in the middle of the content.
    [ValidateRange(0,95)][int]$ThumbnailPercent = 10,
    # Long-edge limit of the cover (not a width: max(width,height) <= this, aspect preserved, never
    # upscaled, edges even). 16:9 -> 640x360, 9:16 -> 360x640, 4:3 -> 640x480.
    [ValidateRange(160,1920)][int]$ThumbnailMaxEdge = 640,
    # JPEG quality for the cover (2-31, lower is better). 4 is about 38 KB at a 640 long edge.
    [ValidateRange(2,31)][int]$ThumbnailQuality = 4,
    # V3.29.11 封面策略：源视频自带封面（attached_pic）时怎么办。
    #   keep（默认）= 保留原有封面：能直通就直通（mjpeg / SAR 1:1 / 无旋转 / 未超长边与体积上限），
    #                 超限才解码重编成规范化 mjpeg；源没有封面时照旧按 -Thumbnail 抽帧。
    #   overwrite    = 即使源有封面也用抽帧封面覆盖它。
    # 只在 -Thumbnail auto 时生效：显式给了 frame / source / none 就按显式值走，不被这个开关改写，
    # 这样既有的清单指纹（thumbnailParamHash）口径不变，回填脚本 Add-VideoThumbnail.ps1 也不会漂移。
    [ValidateSet("keep","overwrite")][string]$CoverPolicy = "keep",
    # Hardware decode via Direct3D11VA. Off by default on purpose: measured on the reference box
    # (i5-13400F + RX 6650 XT) it is SLOWER than software decode for 1080p H.264 (9.5x vs 13.3x) and
    # 4K HEVC 10-bit (7.3x vs 9.9x) because of surface copy/sync overhead. Kept as an opt-in for
    # machines where the CPU is busy with the encoder or the source is 4K on a weaker CPU.
    [ValidateSet("off","d3d11va")][string]$HardwareDecode = "off",
    # GPU scaling: only effective with -HardwareDecode d3d11va on the AMF path (vpp_amf). x265 keeps
    # scaling on the CPU because scale_d3d11 output cannot be consumed by libx265 and its 10-bit mode
    # fails on this driver.
    [switch]$HardwareScale,
    # Before a real encode, encode a short sample with the selected settings to estimate runtime
    # and projected size. 0 disables sampling. Estimates are advisory and corrected by live progress.
    [ValidateRange(0,60)][int]$EstimateSampleSeconds = 8,
    # How many sample windows to take. 1 keeps the historical head-only probe (fastest, but the
    # projected size from one point was measured off by 0.5x-1.5x and could even point the wrong
    # way). 3 samples 10%/50%/90% and takes the median bytes-per-second, which measured -13%/+20%.
    # The point count is reduced automatically when the windows would eat too much of a short clip.
    [ValidateRange(1,5)][int]$EstimateSamplePoints = 3,
    # Optional aggressive preflight: skip before the full encode when the short sample predicts
    # less than MinGainPercent. Off by default because short clips cannot represent every scene.
    [switch]$SkipIfEstimatedGainBelowThreshold,
    # 温控守门。文件之间那道检查（本组参数）默认只在两个文件之间生效：0 关闭（历史行为），
    # ResumeC 默认 MaxC-8，避免在阈值上抖。编码中的实时保护是另一组开关（-ThermalWatchdog），
    # 它对单个长任务是「挂起—恢复」，不是「跑一半把它杀了」。
    [ValidateRange(0,120)][int]$ThermalMaxC = 0,
    [ValidateRange(0,120)][int]$ThermalResumeC = 0,
    [ValidateRange(1,600)][int]$ThermalPollSeconds = 15,
    [ValidateRange(1,600)][int]$ThermalMaxWaitMinutes = 30,
    # Sensor source. Without -ThermalProbeCommand the guard reads LibreHardwareMonitor's web server
    # at 127.0.0.1:8085 (JSON). A probe command must print one JSON object; -ThermalJsonField names
    # the reading and may list several fields ("hotspot_c,cpu_c"), in which case the hottest one that
    # is present wins — a JSON with both cpu_c and hotspot_c must not be guarded on only one of them,
    # or the guard silently protects the GPU while the CPU cooks. Missing fields are skipped, not
    # fatal. This machine's HWiNFO-based probe lives in the recording-to-minutes project
    # (工具箱\_温控传感器.py) and is meant to be passed here.
    [string]$ThermalProbeCommand = "",
    [string[]]$ThermalProbeArguments = @(),
    [string]$ThermalJsonField = "hotspot_c,cpu_c",
    # Fail closed instead of open when the sensor cannot be read: a machine that has hard-powered-off
    # under load should stop the batch rather than keep encoding blind.
    [switch]$ThermalRequireSensor,
    # 编码中的实时保护（V3.29.96）。文件之间那道检查救不了单个 2–3 小时的长任务：跑到第 90 分钟
    # 温度越线时，旧实现什么都不会做。打开这项后，ffmpeg 跑起来之后每 N 秒采一次温度——超过
    # ThermalMaxC 就把整个 ffmpeg 冻住（挂起，不是杀掉，已编码的进度不丢），回落到 ThermalResumeC
    # 以下再恢复；连续挂起超过上限才终止本次编码，让这个文件以 FAILED 收场、下次续跑。
    # 默认关（老行为不变），要求 -ThermalMaxC > 0。温度保护与「GPU 利用率限载」是两件事：
    # 这里只管温度，不降低编码负载、也不改编码器。
    [switch]$ThermalWatchdog,
    [ValidateRange(1,600)][int]$ThermalWatchdogPollSeconds = 30,
    [ValidateRange(5,86400)][int]$ThermalWatchdogMaxPauseSeconds = 600,
    # V3.29.99：GPU 利用率限载（与温度保护是两条独立通道：温度是后果，利用率是原因）。
    # -GpuUtilObserve 只采样记账、不改编码节奏；-GpuUtilWatchdog 才真的按占空比挂起 ffmpeg。
    # 两个都不开时一次计数器查询都不做（命令行与旧日志逐字不变）。
    [switch]$GpuUtilObserve,
    [switch]$GpuUtilWatchdog,
    [ValidateRange(50,100)][int]$GpuUtilMaxPercent = 90,
    [ValidateRange(15,600)][int]$GpuUtilPollSeconds = 30,
    [ValidateRange(5,600)][int]$GpuUtilDutyOffSeconds = 20,
    [ValidateRange(5,600)][int]$GpuUtilDutyOnSeconds = 40,
    # V3.29.103：越线后对**后续文件**降档（默认关）。连续 N 个文件都有越线就把 QP/CRF 抬一档，
    # 最多抬 MaxSteps 档，遇到一个不越线的文件就清零。只影响之后开始的文件，不改已编码产物。
    [switch]$GpuUtilDownshift,
    [ValidateRange(1,20)][int]$GpuUtilDownshiftAfterFiles = 2,
    [ValidateRange(1,8)][int]$GpuUtilDownshiftQpStep = 4,
    [ValidateRange(1,8)][int]$GpuUtilDownshiftCrfStep = 2,
    [ValidateRange(1,4)][int]$GpuUtilDownshiftMaxSteps = 2,
    [switch]$NoProgress,
    [switch]$VerifyExistingDecode,
    [ValidateRange(1,60)][int]$ProgressRefreshSeconds = 1,
    [ValidateRange(0,86400)][int]$StallTimeoutSeconds = 600,
    # -1 = 自动（按时长推导，见 Resolve-StageTimeout）；0 = 不限时；>0 = 固定秒数。
    [ValidateRange(-1,86400)][int]$VerifyTimeoutSeconds = -1,
    [ValidateRange(0,86400)][int]$ProbeTimeoutSeconds = 120,
    # Console emphasis only: key decisions (encoder routing, estimate, gain gate, skips, totals) are
    # marked with ◆ and colored on an interactive terminal. Redirected output and -NoColor always get
    # plain text, and the log file/JSONL never contain escape sequences.
    [switch]$NoColor,
    [switch]$ExitWithCode,
    # V3.23.0 queue machine interface (V3.23.0-MEDIA-QUEUE-DESKTOP-PLAN.md §8.4). Only -QueueJobId
    # activates the interface: with it empty the engine behaves exactly like the CLI and ignores the
    # other three paths. Progress is one JSON object per line (stage/percent/fps/speed/etaSeconds/
    # encoder/sourceBytes/outputBytes/timestampUtc/jobId); the result file is written once at the end
    # (exitCode/status/output/skipReason/manifestPath/validationLevel/jobId/runId); a non-empty
    # -CancelFilePath that exists on disk asks the batch to stop at the next file boundary, deletes
    # the in-flight temp and exits 90.
    [string]$QueueJobId = "",
    [string]$QueueProgressPath = "",
    [string]$QueueResultPath = "",
    [string]$CancelFilePath = "",
    # V3.25.15：日志/CSV/summary/JSONL 默认不再写进输出根，产物目录只剩媒体。
    # 空 = 默认目录（%LOCALAPPDATA%\FFmpegBatchEncoder\logs\video\<runId>）；显式指定则原样使用。
    [string]$LogDirectory = ""
)


Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
# 公共函数（路径 / 取值 / 格式化 / 队列小工具）只在 lib\Fbe.Common.ps1 定义一份，三个引擎点源同一份。
$commonLib = Join-Path $PSScriptRoot "lib\Fbe.Common.ps1"
if (-not (Test-Path -LiteralPath $commonLib -PathType Leaf)) { throw "缺少公共库：$commonLib" }
. $commonLib

# Native FFmpeg/FFprobe diagnostics are UTF-8; decode them as UTF-8 so Chinese paths and
# encoder messages are not garbled in redirected stderr/log files on Chinese Windows.
try { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) } catch {}
# Color is a console affordance, never part of the record: the log file and every JSONL event keep
# plain text, so grep/Search-Logs and the contract tests stay unaffected. A scheduled task or
# `> out.txt` gets plain text too, because redirecting is exactly when escape codes become noise.
$script:UseAnsi = $false
try {
    $script:UseAnsi = (-not $NoColor) -and (-not [Console]::IsOutputRedirected) -and ($PSVersionTable.PSVersion.Major -ge 7)
} catch { $script:UseAnsi = $false }
$script:ToneColor = @{ decision = "96"; ok = "92"; warn = "93"; bad = "91"; batch = "95"; note = "90" }


$script:FFmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$script:FFprobe = (Get-Command ffprobe -ErrorAction Stop).Source
$script:Profiles = @{
    live  = @{ CRF = 22; Description = "实拍"; X265 = "aq-mode=3:aq-strength=1.0" }
    movie = @{ CRF = 21; Description = "电影"; X265 = "aq-mode=3:aq-strength=1.0:psy-rd=1.0" }
    mmd   = @{ CRF = 20; Description = "MMD"; X265 = "aq-mode=3:aq-strength=1.0:psy-rd=1.5:psy-rdoq=1.0" }
}
# Bump when audio mapping/fallback decisions change; stored in the sidecar so future policy
# changes invalidate only outputs built under the older policy.
$script:AudioPolicyVersion = "v2-channel-graded"
# .ts and .mts are also TypeScript source extensions, and .mpe is claimed by some editors as well.
# They stay scannable by default so -Recursive over a media library never silent-drops real
# recordings; -ExcludeAmbiguousExtensions turns exactly these three off when the input tree is a
# code checkout (an explicitly named file is still processed, see Get-VideoFiles).
$script:AmbiguousExtensions = @("ts","mts","mpe")
# Sidecar schema version. Bump only when the sidecar's shape or semantics change; every read and
# write below must go through this variable, otherwise one renamed literal silently turns every
# archived output into SKIPPED_STALE_EXISTING.
$script:ManifestSchemaVersion = "3.8"
# Cover size contract (V3.24.0). The target is what a 640-long-edge q4 JPEG of real footage usually
# lands on; the hard cap is what still passes as "one frame of picture" rather than a poster. Over
# target the generator lowers quality, then the long edge; over the cap the cover counts as failed
# and auto falls back to a frame. Neither number enters encoderParamHash: adding or tuning a cover
# must never re-encode an already verified output.
$script:ThumbnailTargetBytes = 60 * 1024
$script:ThumbnailHardMaxBytes = 512 * 1024
# Cover work runs before the encode and outside the stall/verify watchdogs, and its three quality
# tiers multiply any hang by three: with the 120 s probe timeout a stuck source cover or a stuck
# decode check added ~6 minutes to a file that would otherwise finish in seconds. Bound it here:
# 10 s per ffmpeg call, 20 s for the whole three-tier phase. Over budget the file publishes without
# a cover (WARN thumbnail-failed, reason THUMBNAIL_TIMEOUT) instead of blocking the batch.
$script:ThumbnailOpTimeoutSeconds = 10
$script:ThumbnailPhaseBudgetSeconds = 20
# ffprobe is the only remaining native call without a watchdog by default: a spun-down USB disk,
# a dying drive or a disconnected network share blocks the whole batch before the first log line.
# 120 s is far above any normal local probe while still bounded; 0 restores the wait-forever behavior.
$script:ProbeTimeoutSeconds = $ProbeTimeoutSeconds
# 线程默认值（V3.25.14）：-1 = 自动（逻辑核数一半，落在 2..8），0 = 不传、让 ffmpeg 自选（等于全部核），>0 = 固定值。
# 默认走自动而不是"全部核"：解码与滤镜是 CPU 侧最吃满的两段，和独显满载叠在一起会把长批次推到高温保护之外
# （本机实测高负载长跑会掉电）。半核足够喂满 AMF/x265，编码器本身还有 -threads/pools 自己的并行。
$script:DecoderThreadsAuto = $false
$script:FilterThreadsAuto = $false
if ($DecoderThreads -eq -1) {
    $script:DecoderThreadsAuto = $true
    $DecoderThreads = [Math]::Max(2, [Math]::Min(8, [int][Math]::Ceiling([Environment]::ProcessorCount / 2.0)))
}
if ($FilterThreads -eq -1) {
    $script:FilterThreadsAuto = $true
    $FilterThreads = [Math]::Max(2, [Math]::Min(8, [int][Math]::Ceiling([Environment]::ProcessorCount / 2.0)))
}

# 日志里要一眼看出"是自动推导出来的还是人手填的"，以及 0 表示交给 ffmpeg 而不是 0 个线程。
$threadText = @{
    Decoder = if ($DecoderThreads -gt 0) { "$DecoderThreads" + $(if ($script:DecoderThreadsAuto) { '（自动:半核）' } else { '' }) } else { 'ffmpeg 默认(全部核)' }
    Filter  = if ($FilterThreads -gt 0) { "$FilterThreads" + $(if ($script:FilterThreadsAuto) { '（自动:半核）' } else { '' }) } else { 'ffmpeg 默认(全部核)' }
}
# V3.29.24：电影档 22/24 以前只在队列入口成立（queue/modes.json → EngineRunner → -AmfQpI/-AmfQpP），
# 直调 -Profile movie 和夜间批次（Run-NightBatch.ps1 只传 Profile）实际仍跑参数默认 24/26，
# 与 README/QUICKSTART/CODE-MAP 写的"电影=22/24"不是一回事，而且没有任何测试比对产物 QP。
# 这里把 modes.json 的同一条映射搬进引擎：只在调用方没有显式传 -AmfQpI / -AmfQpP 时套用，
# 队列传值仍然优先；已有 24/26 的旧电影产物由续跑的迁移宽限（见 SKIPPED_STALE_EXISTING 前的
# isQpMigrationTarget）放行，不会因为这次对齐把整库重压一遍。
if (-not $PSBoundParameters.ContainsKey('AmfQpI') -or -not $PSBoundParameters.ContainsKey('AmfQpP')) {
    $profileQp = @{
        live  = @{ I = 24; P = 26 }
        movie = @{ I = 22; P = 24 }
        mmd   = @{ I = 24; P = 26 }
    }[$Profile]
    if ($null -ne $profileQp) {
        if (-not $PSBoundParameters.ContainsKey('AmfQpI')) { $AmfQpI = [int]$profileQp.I }
        if (-not $PSBoundParameters.ContainsKey('AmfQpP')) { $AmfQpP = [int]$profileQp.P }
    }
}
# V3.29.41：记下「-CRF 是不是调用方显式给的」。AMF cqp 分支完全不读 CRF，只在参数默认时静默
# 还不算问题；显式传了却毫无效果，是"编完发现画质没变"最典型的误判来源。
$script:CrfExplicit = $PSBoundParameters.ContainsKey('CRF')
$script:AmfCrfIgnoredLogged = $false
if ($CRF -le 0) { $CRF = [int]$script:Profiles[$Profile].CRF }
if ($MaxShortEdge -gt 0 -and $MaxHeight -gt 0) {
    throw "MaxShortEdge 与 MaxHeight 不能同时指定：前者按短边限制（横屏与竖屏像素预算一致），后者按高度限制（保留旧行为）。请只保留一个。"
}
# GPU scaling is pointless without a GPU decode path and a hardware encoder that can take its
# surfaces; fail at startup instead of silently scaling on the CPU and calling it "hardware".
if ($HardwareScale -and $HardwareDecode -ne "d3d11va") {
    throw "HardwareScale 需要同时指定 -HardwareDecode d3d11va：GPU 缩放（vpp_amf）只在 D3D11VA 解码 + AMF 编码这条全 GPU 路径上成立。"
}
if ($HardwareScale -and $Encoder -eq "x265") {
    throw "HardwareScale 不支持 -Encoder x265：scale_d3d11 的输出无法被 libx265 消费，且该滤镜的 10-bit 模式在本机驱动上不工作。"
}
# The watchdog measures silence between progress lines; FFmpeg emits one block per
# -stats_period. A threshold below a few refresh periods would kill healthy encodes.
if ($StallTimeoutSeconds -gt 0 -and $StallTimeoutSeconds -lt ($ProgressRefreshSeconds * 3)) {
    throw "StallTimeoutSeconds（$StallTimeoutSeconds）必须至少为 ProgressRefreshSeconds（$ProgressRefreshSeconds）的 3 倍，否则正常进度刷新间隔会被误判为挂起；设为 0 可关闭看门狗。"
}
# Hysteresis must be monotonic: a resume threshold at or above the pause threshold resumes instantly
# and polls in a tight loop for the whole batch.
if ($ThermalMaxC -gt 0 -and $ThermalResumeC -ge $ThermalMaxC) {
    throw "ThermalResumeC（$ThermalResumeC）必须小于 ThermalMaxC（$ThermalMaxC）；留 5–10 ℃ 的回差，否则温度刚过阈值就会立刻恢复。"
}
# 编码中温控：开关挂着但阈值是 0（等于关闭温控）属于配置错误，必须在扫盘、编码之前就拒绝，
# 而不是让整批文件一个个失败在同一个原因上。
if ($ThermalWatchdog -and $ThermalMaxC -le 0) {
    throw "已指定 -ThermalWatchdog，但没有给 -ThermalMaxC（阈值 0 等于关闭温控）；实时保护必须有一个明确的暂停阈值，例如 -ThermalMaxC 85。"
}
# V3.29.99：利用率看门狗要用 Measure-Gpu-Counters.ps1 里那套实例名解析与按引擎聚合，
# 但**不能**连带跑它的 30 秒采样主流程——-LibraryOnly 只装载函数就返回。开关没开时
# 连点源都不做，保证默认路径一个进程都不多起。
if ($GpuUtilObserve -or $GpuUtilWatchdog) {
    # V3.29.122：Measure-Gpu-Counters.ps1 的参数块里也声明了 ThermalProbeCommand /
    # ThermalProbeArguments / ThermalJsonField（采样器自己记温度用）。PowerShell 点源会执行
    # 它的 param 块，把这三个默认值写进本脚本作用域，覆盖掉刚绑定的引擎参数——温控探针
    # 从此为空，看门狗一次都调不到探针，批次级检查直接报 thermal-sensor-missing。
    # 点源前先快照引擎侧的值，点源后原样写回；库的参数名不动（改了会破坏采样器 CLI）。
    $thermalProbeCommandRestore = $ThermalProbeCommand
    $thermalProbeArgumentsRestore = $ThermalProbeArguments
    $thermalJsonFieldRestore = $ThermalJsonField
    . (Join-Path $PSScriptRoot 'Measure-Gpu-Counters.ps1') -LibraryOnly
    $ThermalProbeCommand = $thermalProbeCommandRestore
    $ThermalProbeArguments = $thermalProbeArgumentsRestore
    $ThermalJsonField = $thermalJsonFieldRestore
    Remove-Variable -Name thermalProbeCommandRestore, thermalProbeArgumentsRestore, thermalJsonFieldRestore
}
# 降档要有账可算：没开观测也没开节流时，一次 GPU 计数器都不会读，连续越线文件数永远是 0，
# -GpuUtilDownshift 会静默不生效——这种"看着开了其实没开"的设置必须启动即拒。
if ($GpuUtilDownshift -and -not ($GpuUtilObserve -or $GpuUtilWatchdog)) {
    throw "已指定 -GpuUtilDownshift，但既没开 -GpuUtilObserve 也没开 -GpuUtilWatchdog：没有占用数据就没有降档依据。至少开一个。"
}
$script:VideoExtensions = @(".m2ts",".m2t",".mts",".mpegts",".webm",".mp4",".mkv",".mov",".avi",".wmv",".m4v",".ts",".flv",".mpg",".mpeg",".mpe",".m1v",".m2v",".3gp",".3g2",".vob",".ogv",".mxf",".asf",".f4v")

function Test-VideoFileName([string]$Name) {
    # 与 Get-VideoNameInfo 同一套识别规则（含中文全角分隔符），但只需要"是不是视频"，
    # 供 -InputListPath 在函数定义之前就能过滤列表条目。扩展名集合只在这里定义一次，
    # Get-VideoNameInfo 也读它，避免两处漂移。
    foreach ($ext in $script:VideoExtensions) {
        if ($Name.EndsWith($ext, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    foreach ($ext in $script:VideoExtensions) {
        $token = $ext.Substring(1)
        if (-not $Name.EndsWith($token, [StringComparison]::OrdinalIgnoreCase)) { continue }
        $prefix = $Name.Substring(0, $Name.Length - $token.Length)
        if ($prefix.Length -lt 2) { continue }
        if ([char]::IsLetterOrDigit($prefix[$prefix.Length - 1])) { continue }
        return $true
    }
    return $false
}

$hasInputPath = -not [string]::IsNullOrWhiteSpace($InputPath)
$hasInputList = -not [string]::IsNullOrWhiteSpace($InputListPath)
if ($hasInputPath -eq $hasInputList) { throw "必须且只能指定 -InputPath 或 -InputListPath 之一。" }
if (-not [string]::IsNullOrWhiteSpace($MirrorRoot) -and -not $hasInputList) {
    throw "-MirrorRoot 只在 -InputListPath 下生效：目录模式与单文件模式的镜像根由输入自身决定，不接受覆盖。"
}
$script:ListMode = $hasInputList
$script:ListFiles = $null


if ($script:ListMode) {
    if (-not (Test-Path -LiteralPath $InputListPath -PathType Leaf)) { throw "输入列表文件不存在：$InputListPath" }
    $listSeen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $listItems = New-Object System.Collections.Generic.List[object]
    $listSkipped = New-Object System.Collections.Generic.List[string]
    # 列表模式不扫描目录，但"一键把输出目录也列进来"和"列表里混着上次中断的 partial"仍然很常见：
    # 这两类由推导产生（不是用户点名要压的文件），按扫描口径排除，避免把产物再压一遍。
    $listOutputPrefix = ""
    if ($OutputMode -ne "source" -and -not [string]::IsNullOrWhiteSpace($OutputPath)) {
        $listOutputPrefix = (Normalize-FullPath $OutputPath).TrimEnd('\','/') + [IO.Path]::DirectorySeparatorChar
    }
    foreach ($line in @(Get-Content -LiteralPath $InputListPath -Encoding UTF8)) {
        $entry = ([string]$line).Trim().Trim('"')
        if ($entry.Length -eq 0 -or $entry.StartsWith('#')) { continue }
        if (-not (Test-Path -LiteralPath $entry -PathType Leaf)) { $listSkipped.Add("$entry（不存在）"); continue }
        $full = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $entry).Path)
        if (-not $listSeen.Add($full)) { continue }
        if (-not (Test-VideoFileName ([IO.Path]::GetFileName($full)))) { $listSkipped.Add("$full（非视频扩展名）"); continue }
        if ($listOutputPrefix -and $full.StartsWith($listOutputPrefix, [StringComparison]::OrdinalIgnoreCase)) { $listSkipped.Add("$full（位于输出目录内）"); continue }
        if ([IO.Path]::GetFileName($full) -match '(?i)\.partial(?:\.retry\d+)?\.mp4(?:\.estimate\.mp4)?$') { $listSkipped.Add("$full（中断残留的临时文件）"); continue }
        $listItems.Add((Get-Item -LiteralPath $full))
    }
    if ($listItems.Count -eq 0) { throw "输入列表里没有可处理的视频文件：$InputListPath" }
    $script:ListFiles = $listItems
    # 日志文件此时还没建好，被跳过的条目先存着，等 Write-Log 可用后统一记一条 WARN。
    $script:ListSkipped = @($listSkipped)
    if (-not [string]::IsNullOrWhiteSpace($MirrorRoot)) {
        # 显式镜像根：批次根由调用方固定，分块/分组不再改变产物路径。
        if (-not [IO.Path]::IsPathRooted($MirrorRoot)) { throw "-MirrorRoot 必须是绝对路径：$MirrorRoot" }
        $commonRoot = Normalize-FullPath $MirrorRoot
        $mirrorPrefix = $commonRoot.TrimEnd('\','/') + [IO.Path]::DirectorySeparatorChar
        $outside = @($listItems | Where-Object { -not $_.FullName.StartsWith($mirrorPrefix, [StringComparison]::OrdinalIgnoreCase) })
        if ($outside.Count -gt 0) {
            $sample = (@($outside | Select-Object -First 3 | ForEach-Object { $_.FullName }) -join "；")
            throw "-MirrorRoot（$commonRoot）必须是列表里每个条目的父目录或更上层，以下 $($outside.Count) 个条目不在其下：$sample$(if ($outside.Count -gt 3) { ' …' } else { '' })"
        }
    } else {
        $commonRoot = Get-CommonAncestorDir ([string[]]@($listItems | ForEach-Object { $_.FullName }))
        if ($null -eq $commonRoot) {
            if ($OutputMode -ne "source") {
                throw "列表中的文件跨多个磁盘根目录，无法推导镜像输出根；请改用 -OutputMode source 或分批传入。"
            }
            $commonRoot = Split-Path -Parent $listItems[0].FullName
        }
    }
    $script:InputRoot = Normalize-FullPath $commonRoot
    $inputIsDirectory = $false
    $resolvedInput = (Resolve-Path -LiteralPath $InputListPath).Path
} else {
    if (-not (Test-Path -LiteralPath $InputPath)) { throw "输入路径不存在：$InputPath" }
    $resolvedInput = (Resolve-Path -LiteralPath $InputPath).Path
    if (Test-Path -LiteralPath $resolvedInput -PathType Container) {
        $script:InputRoot = Normalize-FullPath $resolvedInput
        $inputIsDirectory = $true
    } else {
        $script:InputRoot = Normalize-FullPath (Split-Path -Parent $resolvedInput)
        $inputIsDirectory = $false
    }
}
$script:SourceOutputMode = ($OutputMode -eq "source")
# V3.29.14: 清单集中存放（队列在"源文件旁"模式下用来避免 sidecar 落进素材目录）。
# 只影响清单的读写路径，产物、临时文件与续跑键都不变。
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

if ($script:SourceOutputMode) {
    if (-not [string]::IsNullOrWhiteSpace($OutputPath)) {
        throw "-OutputMode source 与 -OutputPath 不能同时指定；源目录模式会自动将输出放在每个源文件旁边。"
    }
    $script:OutputRoot = $script:InputRoot
} else {
    if ($ReplaceUntracked) {
        # 不静默忽略（日志系统此刻还没初始化，用 Write-Warning）：外部输出模式下"目标已存在"
        # 一律由 -Overwrite 决定是否覆盖产物，不存在"无清单产物"这回事。
        Write-Warning "-ReplaceUntracked 只在 -OutputMode source 下有意义，本次按未指定处理。"
    }

    if ([string]::IsNullOrWhiteSpace($OutputPath)) {
        $inputRootDrive = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($script:InputRoot))
        if ($script:InputRoot.Equals($inputRootDrive.TrimEnd('\','/'), [StringComparison]::OrdinalIgnoreCase) -or $script:InputRoot.Equals($inputRootDrive, [StringComparison]::OrdinalIgnoreCase)) {
            throw "输入根目录是磁盘根目录时必须显式指定 -OutputPath，避免默认输出到不确定位置。"
        }
        $OutputPath = Join-Path (Split-Path -Parent $script:InputRoot) "encoded"
    }
    [void][IO.Directory]::CreateDirectory($OutputPath)
    $script:OutputRoot = Normalize-FullPath (Resolve-Path -LiteralPath $OutputPath).Path
    if ($script:OutputRoot.Equals($script:InputRoot, [StringComparison]::OrdinalIgnoreCase)) {
        throw "输出目录不能与输入根目录相同；请使用 -OutputMode source 明确启用源目录输出。"
    }
}
if (-not $script:SourceOutputMode) {
    $inputPrefix = if ($script:InputRoot.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $script:InputRoot } else { $script:InputRoot + [IO.Path]::DirectorySeparatorChar }
    $outputPrefix = if ($script:OutputRoot.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $script:OutputRoot } else { $script:OutputRoot + [IO.Path]::DirectorySeparatorChar }
    if ($inputPrefix.StartsWith($outputPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "输出目录不能是输入目录的父目录，否则可能混淆输入与输出文件：$script:OutputRoot"
    }
    # External output roots must remain outside the scanned source tree. Source mode is an explicit
    # exception and uses manifest/partial-file filters in Get-VideoFiles. List mode never scans, so
    # an output root inside the (derived) input root cannot be re-encoded by this run.
    if ($inputIsDirectory -and -not $script:ListMode -and $outputPrefix.StartsWith($inputPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "输出目录不能位于输入目录之内；若确实需要同目录输出，请使用 -OutputMode source。"
    }
}
$runId = (Get-Date -Format "yyyyMMdd-HHmmss-fff") + "-" + ([guid]::NewGuid().ToString("N").Substring(0,8))
$script:RunId = $runId
# 日志/报表的落点（V3.25.15）。以前一律写 <输出根>\_logs：一次扫描之后，照片/影片目录里会多出
# _logs、ffmpeg-<runId> 一堆东西，镜像与备份工具还会把它们当数据。现在默认放到用户级日志根，
# 每次运行一个 <runId> 子目录；-LogDirectory 显式指定时原样使用（队列据此按 job 归置）。
# -Plan 仍然默认走临时目录，避免纯粹"看一眼"就在盘上留目录。
$logDir = ""
if (-not [string]::IsNullOrWhiteSpace($LogDirectory)) {
    $logDir = $LogDirectory
} elseif ($Plan) {
    $logDir = Join-Path ([IO.Path]::GetTempPath()) ("ffmpeg-batch-encoder-plan-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
} else {
    $logRoot = [IO.Path]::Combine([Environment]::GetFolderPath('LocalApplicationData'), "FFmpegBatchEncoder", "logs", "video")
    $logDir = Join-Path $logRoot $runId
}
$script:LogDirFallback = $null
$script:LogDirFallbackPending = $false
try {
    [void][IO.Directory]::CreateDirectory($logDir)
} catch {
    # 日志目录建不出来（权限、漫游配置、盘掉线）不该让整批压制失败：退到临时目录，
    # 日志文件建好之后再补一条 WARN（这里 Write-Log 还没法用）。
    $failedLogDir = $logDir
    $logDir = Join-Path ([IO.Path]::GetTempPath()) ("ffmpeg-batch-encoder-logs-" + $script:RunId)
    [void][IO.Directory]::CreateDirectory($logDir)
    $script:LogDirFallback = @{ requested = $failedLogDir; fallback = $logDir; error = $_.Exception.Message }
}
$script:RunStarted = Get-Date
$script:LogFile = Join-Path $logDir "batch-$runId.log"
$script:EventsFile = Join-Path $logDir "events-$runId.jsonl"
$script:CsvFile = Join-Path $logDir "report-$runId.csv"
$script:SummaryFile = Join-Path $logDir "summary-$runId.json"
$script:FfmpegLogDir = Join-Path $logDir "ffmpeg-$runId"
[void][IO.Directory]::CreateDirectory($script:FfmpegLogDir)
if ($script:LogDirFallback) {
    # V3.29.60：这条提示不能在降级分支里就地写——Write-Log 定义在下面，那时候还没有它，
    # 一调用就是 "Write-Log 不是 cmdlet" 并让整批直接结束（本版回归抓到的真问题）。
    # 记在 $script:LogDirFallback 里，等 Write-Log 定义完再补一条 WARN + log-dir-fallback 事件。
    $script:LogDirFallbackPending = $true
}
if ($script:ListMode -and $script:ListSkipped -and $script:ListSkipped.Count -gt 0) {
    Write-Log "输入列表中有 $($script:ListSkipped.Count) 条被跳过（不存在或不是视频扩展名）：$((@($script:ListSkipped | Select-Object -First 5)) -join '；')$(if ($script:ListSkipped.Count -gt 5) { ' …' } else { '' })" "WARN" "input-list-entries-skipped" @{ count=$script:ListSkipped.Count; sample=(@($script:ListSkipped | Select-Object -First 5)) -join '；' }
}
$script:Rows = New-Object System.Collections.Generic.List[object]
# P-001：本文件的解码归因（source|output|unknown，空=没有失败）。每处理一个文件都先清空，
# 否则上一个文件的归因会带到下一个成功文件的行里。
$script:DecodeDefect = ""
# 同上的另一列：兜底是否用过。CSV 行在 -Plan 路径下也会写到它，所以必须在这里先给默认值，
# 否则 Set-StrictMode 会在预检时抛"变量未设置"（V3.29.4 预检实跑发现）。
$script:DecodeAudioFallbackUsed = $false
$script:SavedRowCount = 0
$script:CompletedFileElapsedSeconds = 0.0
# Batch ETA is byte-throughput based: only files that really encoded contribute throughput,
# and files already verified/skipped are no longer counted as pending work.
$script:PendingSourceBytes = 0.0
$script:EncodedSourceBytesTotal = 0.0
$script:EncodedSecondsTotal = 0.0
$script:EstimatedThroughputBytesPerSecond = 0.0
$script:EstimatedEncodeSecondsTotal = 0.0
# Per-invocation ffmpeg startup cost (process spawn + demux probe + encoder init), measured once per
# encoder in a batch and reused. Estimate windows are short, so this fixed cost is a large share of a
# sample's wall time and inflates the implied "speed"; subtracting it is what makes the ETA an
# approximation instead of an upper bound.
$script:EstimateStartupOverheadSeconds = @{}
$script:FfmpegVersionDriftLogged = $false
# Same once-per-batch treatment for "auto reused an output produced by the other codec".
$script:EncoderPolicyReuseLogged = $false
# V3.28.0：模式开始携带 AMF QP（电影 22/24）。历史产物是按旧默认 24/26 压的，指纹因此不同；
# 这条宽限只放行"就是旧默认值"这一种差异，且每批只提示一次。
$script:QpMigrationGraceLogged = $false
$script:AmfKnobReuseLogged = $false
# Set once the normal summary is on disk; the batch loop's finally uses it to decide whether an
# interrupted run still needs an aborted summary.
$script:SummaryWritten = $false
# True while the sleep-block request is held; released on the normal and the interrupted path.
$script:KeepAwake = $false
# Thermal guard bookkeeping: the sensor-missing warning must appear once per batch, not per file.
$script:ThermalSensorMissingLogged = $false
$script:ThermalLhmLogged = $false
$script:ThermalHalted = $false
$script:ThermalPauseCount = 0
# 编码中实时温控的计数（V3.29.96）：挂起次数，以及「挂起超时被终止」的文件数，进 summary。
$script:ThermalEncodePauseCount = 0
$script:ThermalEncodeAbortCount = 0
# 利用率限载的计数（V3.29.99）：越线次数与真正挂起次数（只观测时后者恒为 0）。
$script:GpuUtilHighCount = 0
$script:GpuUtilPauseCount = 0
# 成功采到数的次数：用来在测试里证明编码循环里真的按间隔采了，而不是只有开关被记下来。
$script:GpuUtilSampleCount = 0
# 降档状态（V3.29.103）：Streak = 连续越线文件数，Steps = 已降档级数（0 = 没降）。
# HighCountAtFileStart 用来在每个文件开始时算出"上一个文件里越线了几次"——计数器只会加，
# 差值就是那个文件自己的账。
$script:GpuDownshiftStreak = 0
$script:GpuDownshiftSteps = 0
$script:GpuDownshiftCount = 0
$script:GpuUtilHighCountAtFileStart = 0
# 封面失败的计数：CSV 只有 Mode/Source/Bytes 三列（方案 §5.6），状态不上行，因此单独累计，
# 供 summary.thumbnailFailed 使用。-Plan 与 none 模式不会触碰这个计数器。
$script:ThumbnailFailedCount = 0
# 旧产物缺封面的次数（V3.24.0 之前压的）。每个文件仍留一条 INFO 事件，但控制台只在批次结束时
# 汇总成一条 WARN：升级后第一次续跑整库，逐文件 WARN 会把真正的告警淹掉。
$script:ThumbnailMissingCount = 0


function Write-Log([string]$Message, [string]$Level = "INFO", [string]$Event = "log", [hashtable]$Data = $null, [switch]$Key, [string]$Tone = "") {
    # $Key marks the handful of lines a human actually needs while a batch runs: what was decided,
    # what it produced, what was skipped and why, and the totals. Everything else stays INFO/DEBUG.
    # The ◆ marker is written to the log file too (it is part of the record); color is console-only.
    $now = Get-Date
    $text = if ($Key) { "◆ " + $Message } else { $Message }
    $plain = "{0} [{1}] {2}" -f $now.ToString("yyyy-MM-dd HH:mm:ss.fff"), $Level, $text
    if ($Key -and $script:UseAnsi) {
        $code = if ($Tone -and $script:ToneColor.ContainsKey($Tone)) { $script:ToneColor[$Tone] } else { "97" }
        Write-Host ("{0} [{1}] " -f $now.ToString("yyyy-MM-dd HH:mm:ss.fff"), $Level) -NoNewline
        Write-Host ("$([char]27)[{0}m{1}$([char]27)[0m" -f $code, $text)
    } else {
        Write-Host $plain
    }
    Add-Content -LiteralPath $script:LogFile -Value $plain -Encoding UTF8
    $record = [ordered]@{
        timestamp = $now.ToString("o")
        runId = $script:RunId
        level = $Level
        event = $Event
        message = $Message
        profile = $Profile
        encoder = $Encoder
        outputMode = $OutputMode
        amfQuality = $AmfQuality
        amfQpI = $AmfQpI
        amfQpP = $AmfQpP
        interlacePolicy = $InterlacePolicy
        estimateSampleSeconds = $EstimateSampleSeconds
        skipIfEstimatedGainBelowThreshold = [bool]$SkipIfEstimatedGainBelowThreshold
        estimatedEncodeSeconds = [math]::Round($script:EstimatedEncodeSecondsTotal,1)
        crf = $CRF
        preset = $Preset
    }
    if ($Key) { $record["key"] = $true }
    if ($Data) { foreach ($dataKey in $Data.Keys) { $record[$dataKey] = $Data[$dataKey] } }
    Add-Content -LiteralPath $script:EventsFile -Value ($record | ConvertTo-Json -Compress -Depth 8) -Encoding UTF8
}

# 日志目录降级的补记（V3.29.60）：分支发生在 Write-Log 定义之前，只能等这里再写。
if ($script:LogDirFallbackPending) {
    Write-Log "日志目录不可写，已退到临时目录：$($script:LogDirFallback.requested) → $($script:LogDirFallback.fallback)" "WARN" "log-dir-fallback" $script:LogDirFallback
}


function Write-SwallowedException([string]$Context, [string]$Message) {
    # A bare `catch {}` hides cleanup/diagnostic failures. Record them at DEBUG, but never let the
    # recording itself throw out of a catch/finally block (that would abort the remaining cleanup).
    try { Write-Log "已忽略异常（$Context）：$Message" "DEBUG" "swallowed-exception" @{ context=$Context; error=$Message } } catch {}
}


# ---- V3.23.0 queue machine interface (DESKTOP-PLAN §8.4) -------------------------------
# The desktop queue (phase 2) drives the engine through files instead of scraping its console.
# Every helper is a no-op unless -QueueJobId is non-empty, so CLI behaviour is byte-for-byte
# unchanged. Write failures degrade to a WARN event: the queue's view may go stale, but the
# encode itself must never be lost because a status file could not be written.
$script:QueueActive = -not [string]::IsNullOrEmpty($QueueJobId)
$script:QueueProgressOk = $true
$script:QueueCancelRequested = $false
# 机器接口契约版本（V3.29.54，ARCHITECTURE §4.6）：progress 每行与 result 顶层都写 schemaVersion
# 与 engine，队列据此判"这份结果是哪个契约、哪个引擎给的"。加字段不改版本，删字段/改语义才 +1。
# 与清单里的 schemaVersion（$script:ManifestSchemaVersion = 3.8）不是一回事。
$script:QueueContractSchemaVersion = 1
$script:QueueEngineName = "video"
# Filled by Invoke-One before the encode call so the progress reader (a different scope) can
# report the encoder actually in use (auto may resolve to amf-hevc or x265) and the source size.
$script:QueueEncoder = $null
$script:QueueSourceBytes = $null


function Write-QueueProgress([string]$Stage, $Percent, [hashtable]$Extra = $null) {
    if (-not ($script:QueueActive -and $script:QueueProgressOk -and -not [string]::IsNullOrEmpty($QueueProgressPath))) { return }
    try {
        $record = [ordered]@{
            schemaVersion = $script:QueueContractSchemaVersion
            engine = $script:QueueEngineName
            stage = $Stage
            # V3.29.101：Percent 可以是 $null——利用率节流的记录发生在编码中，此刻手里没有
            # "本文件编码到几成"的可信数字，硬填 0 会把队列的进度条打回起点。null = 本条不带百分比。
            percent = if ($null -eq $Percent) { $null } else { [math]::Round([math]::Max(0.0, [math]::Min(100.0, [double]$Percent)), 2) }
            fps = $null
            speed = $null
            etaSeconds = $null
            encoder = $null
            sourceBytes = $null
            outputBytes = $null
            timestampUtc = (Get-Date).ToUniversalTime().ToString("o")
            jobId = $QueueJobId
        }
        if ($Extra) { foreach ($key in $Extra.Keys) { $record[$key] = $Extra[$key] } }
        [IO.File]::AppendAllText($QueueProgressPath, (($record | ConvertTo-Json -Compress) + "`n"), ([System.Text.UTF8Encoding]::new($false)))
    } catch {
        $script:QueueProgressOk = $false
        Write-Log "队列进度文件写入失败，后续不再尝试：$QueueProgressPath | $($_.Exception.Message)" "WARN" "queue-progress-write-failed" @{ path=$QueueProgressPath; error=$_.Exception.Message }
    }
}

function Get-QueueFileResults {
    # 逐文件结果（V3.25.0）。队列把多个文件合成一次运行（-InputListPath）时，批次级 exitCode /
    # status 只能说明"这一趟跑得怎么样"，每个文件到底成功、跳过还是失败必须单独给，否则前端
    # 无法把结果映射回每个 Segment。字段与 CSV 报表同源（$script:Rows），不另立口径。
    return @($script:Rows | ForEach-Object {
        [ordered]@{
            path = [string]$_.Source
            status = [string]$_.Status
            output = [string]$_.Output
            skipReason = [string]$_.SkipReason
            validationLevel = [string]$_.ValidationLevel
            # V3.28.0 预检字段：队列要在开跑前回答"谁走 GPU、谁走 CPU、要多久、多大"。
            # 全部来自同一行 CSV，不另立口径；旧读取方按未知键忽略即可。
            plannedEncoder = [string]$_.Encoder
            sourceBytes = [long]$_.SourceBytes
            durationSeconds = [double]$_.DurationSeconds
            pixelFormat = [string]$_.SourcePixelFormat
            resolutionClass = [string]$_.ResolutionClass
        }
    })
}

function Write-QueueResult([int]$ExitCode, [string]$Status, [string]$Output, [string]$SkipReason = "", [string]$ManifestPath = "", [string]$ValidationLevel = "", [hashtable]$Thumbnail = $null, [object[]]$Files = $null) {
    if (-not ($script:QueueActive -and -not [string]::IsNullOrEmpty($QueueResultPath))) { return }
    try {
        $record = [ordered]@{
            schemaVersion = $script:QueueContractSchemaVersion
            engine = $script:QueueEngineName
            exitCode = $ExitCode
            status = $Status
            output = $Output
            skipReason = $SkipReason
            manifestPath = $ManifestPath
            validationLevel = $ValidationLevel
            jobId = $QueueJobId
            runId = $script:RunId
        }
        # 可选字段：V3.24.0 之前的队列结果没有 thumbnail，读取方必须按缺省处理。
        if ($null -ne $Thumbnail) { $record["thumbnail"] = $Thumbnail }
        # 可选字段：V3.25.0 之前的读取方忽略 files；单文件运行也会带（长度 1）。
        if ($null -ne $Files) { $record["files"] = @($Files) }
        $tmp = $QueueResultPath + ".tmp"
        [IO.File]::WriteAllText($tmp, ($record | ConvertTo-Json -Compress), ([System.Text.UTF8Encoding]::new($false)))
        Move-Item -LiteralPath $tmp -Destination $QueueResultPath -Force
    } catch {
        Write-Log "队列结果文件写入失败，退出码仍反映真实结果：$QueueResultPath | $($_.Exception.Message)" "WARN" "queue-result-write-failed" @{ path=$QueueResultPath; error=$_.Exception.Message }
    }
}


function Enter-KeepAwake {
    # Windows idle sleep does not look at CPU load, so an overnight batch on a normal power plan is
    # suspended mid-file and the encode silently dies. ES_SYSTEM_REQUIRED only blocks system sleep
    # (the display may still turn off) and is released when this process exits. Called from the
    # engine rather than the wrapper so every entry point (scheduler, single file, wrapper) is covered.
    try {
        if (-not ("FbeNative.Power" -as [type])) {
            Add-Type -Namespace "FbeNative" -Name "Power" -MemberDefinition '[DllImport("kernel32.dll", SetLastError = true)] public static extern uint SetThreadExecutionState(uint esFlags);'
        }
        # ES_CONTINUOUS (0x80000000) keeps the request in effect until it is explicitly reset;
        # ES_SYSTEM_REQUIRED (0x1) is the "system needs to stay awake" part.
        $requested = [FbeNative.Power]::SetThreadExecutionState([uint32]"0x80000001")
        if ($requested -eq 0) {
            Write-Log "防休眠请求被系统拒绝（SetThreadExecutionState 返回 0）；整夜批次可能被空闲睡眠挂起，建议把电源计划的“睡眠”设为从不" "WARN" "keep-awake-failed" @{}
            return $false
        }
        Write-Log "已请求禁止系统休眠（ES_CONTINUOUS|ES_SYSTEM_REQUIRED），批次结束后恢复" "INFO" "keep-awake-on" @{}
        return $true
    } catch {
        Write-SwallowedException "keep-awake" $_.Exception.Message
        return $false
    }
}


function Exit-KeepAwake([bool]$Active) {
    if (-not $Active) { return }
    # Idempotent: the flag is cleared before restoring so a second call cannot log the restore twice
    # (and a restore attempted after the request already failed stays a no-op).
    $script:KeepAwake = $false
    try {
        [void][FbeNative.Power]::SetThreadExecutionState([uint32]"0x80000000")
        Write-Log "已恢复系统默认休眠策略" "INFO" "keep-awake-off" @{}
    } catch { Write-SwallowedException "keep-awake-restore" $_.Exception.Message }
}


function Find-LhmTemperature {
    # LibreHardwareMonitor serves its sensor tree as {Text, Value, Children[]}. Temperatures are leaf
    # values formatted like "62.0 °C"; a GPU has both "GPU Core" (edge) and "GPU Hot Spot" (junction),
    # and on a 6650 XT the junction is what actually reaches 100 ℃+, so rank hot spot above core.
    param($Node, [ref]$Best)
    if ($null -eq $Node) { return }
    $text = [string](Get-ObjectField $Node "Text" "")
    $value = [string](Get-ObjectField $Node "Value" "")
    if ($text -and $value -match '(-?\d+(?:\.\d+)?)\s*°C') {
        $celsius = [double]$Matches[1]
        $priority = 0
        if ($text -match '(?i)hot\s*spot|junction') { $priority = 3 }
        elseif ($text -match '(?i)gpu core|tctl|tdie|cpu package') { $priority = 2 }
        elseif ($text -match '(?i)temperature') { $priority = 1 }
        if ($priority -gt 0 -and ($null -eq $Best.Value -or $priority -gt [int]$Best.Value.Priority)) {
            $Best.Value = [pscustomobject]@{ Celsius = $celsius; Source = "lhm:$text"; Priority = $priority }
        }
    }
    foreach ($child in @(Get-ObjectField $Node "Children" @())) { Find-LhmTemperature -Node $child -Best $Best }
}


function Get-HottestTemperatureField {
    # Pure: given one parsed sensor object and a list of candidate field names, return the hottest
    # reading that is actually present ($null when none is). Kept separate from Get-ThermalReading so
    # the selection rule can be unit-tested without launching a probe or waiting on a sensor.
    # Rationale: a probe that prints both cpu_c and hotspot_c is a two-sensor machine, and picking
    # whichever field happens to be named first means a runaway CPU still reads "cool" because the
    # GPU is idle. Missing fields (older probe versions, LHM-style JSON) are skipped rather than
    # treated as zero, so one absent sensor cannot pin the reading at 0 ℃ either.
    param($Parsed, [string[]]$Fields)
    $best = $null
    foreach ($field in $Fields) {
        if ([string]::IsNullOrWhiteSpace($field)) { continue }
        $property = $Parsed.PSObject.Properties[$field.Trim()]
        if ($null -eq $property -or $null -eq $property.Value) { continue }
        $value = Convert-ToInvariantDouble $property.Value -1
        if ($value -le 0) { continue }
        if ($null -eq $best -or $value -gt $best.Celsius) {
            $best = [pscustomobject]@{ Celsius = $value; Field = [string]$field.Trim() }
        }
    }
    return $best
}


function Get-ThermalReading {
    # Two sources, in order of trust: an external probe (on this machine the HWiNFO reader from the
    # recording-to-minutes kit, which proves freshness with a timestamp) and LHM's web server (no
    # timestamp, but it either answers now or it does not). Returns $null when neither answers; the
    # caller decides whether that is fatal, because most machines have neither installed.
    if (-not [string]::IsNullOrWhiteSpace($ThermalProbeCommand)) {
        try {
            $raw = & $ThermalProbeCommand @ThermalProbeArguments 2>$null
            $json = (@($raw) -join "`n").Trim()
            if ($json) {
                $parsed = $json | ConvertFrom-Json
                $fields = @($ThermalJsonField -split '[,;\s]+' | Where-Object { $_ })
                if ($fields.Count -eq 0) { $fields = @("hotspot_c") }
                # Legacy/alternate names are only consulted when the configured list yields nothing,
                # so an explicit choice always wins over the guess.
                $best = Get-HottestTemperatureField -Parsed $parsed -Fields $fields
                if ($null -eq $best) { $best = Get-HottestTemperatureField -Parsed $parsed -Fields @("hotspot_c", "edge_c", "cpu_c", "temperature_c") }
                if ($null -ne $best) { return [pscustomobject]@{ Celsius = $best.Celsius; Source = "probe:$($best.Field)" } }
            }
        } catch { Write-SwallowedException "thermal-probe" $_.Exception.Message }
    }
    try {
        $tree = Invoke-RestMethod -Uri "http://127.0.0.1:8085/data.json" -TimeoutSec 5 -ErrorAction Stop
        $best = [ref]$null
        Find-LhmTemperature -Node $tree -Best $best
        if ($null -ne $best.Value) {
            return [pscustomobject]@{ Celsius = [double]$best.Value.Celsius; Source = [string]$best.Value.Source }
        }
    } catch {
        # Connection refused is the normal case (LHM is not installed), so it is logged once per batch
        # instead of once per file check — a 500-file batch would otherwise bury the real lines.
        if (-not $script:ThermalLhmLogged) {
            Write-SwallowedException "thermal-lhm" $_.Exception.Message
            $script:ThermalLhmLogged = $true
        }
    }
    return $null
}


function Wait-ThermalHeadroom {
    # Called between files, never inside an encode: killing a 40-minute 4K encode halfway wastes the
    # work and leaves no output, while stopping at the next file boundary costs nothing (resume
    # picks the archive up where it stopped). Returns $true to continue, $false to stop the batch.
    param([int]$Index, [int]$Total)
    if ($ThermalMaxC -le 0) { return $true }
    $resumeC = if ($ThermalResumeC -gt 0) { $ThermalResumeC } else { [math]::Max(1, $ThermalMaxC - 8) }
    $reading = Get-ThermalReading
    if ($null -eq $reading) {
        if ($ThermalRequireSensor) {
            Write-Log "温控传感器不可用，且已指定 -ThermalRequireSensor；停止批次（文件 $Index/$Total 之前）" "ERROR" "thermal-sensor-missing-halt" @{ index=$Index; total=$Total; probe=$ThermalProbeCommand }
            return $false
        }
        if (-not $script:ThermalSensorMissingLogged) {
            Write-Log "温控传感器不可用（$ThermalProbeCommand / LHM 127.0.0.1:8085 都没有读数）；本批继续运行但不做温度保护，需要硬保护请加 -ThermalRequireSensor" "WARN" "thermal-sensor-missing" @{ probe=$ThermalProbeCommand }
            $script:ThermalSensorMissingLogged = $true
        }
        return $true
    }
    if ($reading.Celsius -lt $ThermalMaxC) { return $true }
    $script:ThermalPauseCount++
    Write-Log ("温度 {0:N1}℃ 达到暂停阈值 {1}℃，暂停到回落到 {2}℃ 以下（每 {3} 秒采样，最长等 {4} 分钟）| 文件 {5}/{6}" -f $reading.Celsius,$ThermalMaxC,$resumeC,$ThermalPollSeconds,$ThermalMaxWaitMinutes,$Index,$Total) "WARN" "thermal-pause" @{ celsius=$reading.Celsius; threshold=$ThermalMaxC; resumeC=$resumeC; source=$reading.Source; index=$Index; total=$Total } -Key -Tone warn
    # FR-9：等待必须是一条能被队列读到的进度记录，否则前端只能看到"进度不动了"。
    # percent 取文件边界口径（(index-1)/total），不伪造编码进度。
    $boundaryPercent = [math]::Max(0.0, (($Index - 1) / [math]::Max(1, $Total)) * 100.0)
    # 温控是批次级事件：这里写的是传感器来源，不是文件路径，不能占用 source 键
    # （队列按 source 把进度归到单个文件，用它会让这一行匹配不到任何段）。
    $waitData = @{ celsius = [math]::Round($reading.Celsius, 1); threshold = $ThermalMaxC; resumeC = $resumeC; index = $Index; total = $Total; sensorSource = $reading.Source }
    Write-QueueProgress "thermal-wait" $boundaryPercent $waitData
    $deadline = (Get-Date).AddMinutes($ThermalMaxWaitMinutes)
    $lastSampleC = $reading.Celsius
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds $ThermalPollSeconds
        $reading = Get-ThermalReading
        if ($null -eq $reading) { continue }
        if ([math]::Abs($reading.Celsius - $lastSampleC) -ge 0.1) {
            # 温度变了就再写一条：前端拿它刷新"78℃→70℃"，也让"无进度"判定知道我们还在等。
            $lastSampleC = $reading.Celsius
            $waitData["celsius"] = [math]::Round($reading.Celsius, 1)
            Write-QueueProgress "thermal-wait" $boundaryPercent $waitData
        }
        if ($reading.Celsius -le $resumeC) {
            Write-Log ("温度回落到 {0:N1}℃，继续批次" -f $reading.Celsius) "INFO" "thermal-resume" @{ celsius=$reading.Celsius; resumeC=$resumeC; source=$reading.Source; index=$Index; total=$Total } -Key -Tone ok
            Write-QueueProgress "thermal-resume" $boundaryPercent @{ celsius = [math]::Round($reading.Celsius, 1); index = $Index; total = $Total }
            return $true
        }
    }
    Write-Log ("温度在 {0} 分钟内没有回落到 {1}℃（最后读数 {2:N1}℃，来源 {3}）；停止本批次，剩余文件留待下次续跑 | 文件 {4}/{5}" -f $ThermalMaxWaitMinutes,$resumeC,$reading.Celsius,$reading.Source,$Index,$Total) "ERROR" "thermal-halt" @{ celsius=$reading.Celsius; resumeC=$resumeC; source=$reading.Source; waitMinutes=$ThermalMaxWaitMinutes; index=$Index; total=$Total }
    return $false
}


function Initialize-ProcessSuspendSupport {
    # 编码中温控要冻住的是整个 ffmpeg：x265 有线程池，SuspendThread 一条一条挂不干净，
    # ntdll 的 NtSuspendProcess / NtResumeProcess 才是「一次挂起整个进程」的稳定入口。
    # 只在这台机器上真能加载才继续；加载失败就降级成「不做实时保护」，并只告警一次。
    if ($null -ne (Get-Variable -Name SuspendSupportReady -Scope Script -ValueOnly -ErrorAction SilentlyContinue)) { return [bool]$script:SuspendSupportReady }
    try {
        Add-Type -Namespace FbeNative -Name ProcessSuspend -MemberDefinition @'
[DllImport("ntdll.dll")] public static extern int NtSuspendProcess(IntPtr processHandle);
[DllImport("ntdll.dll")] public static extern int NtResumeProcess(IntPtr processHandle);
'@ -ErrorAction Stop
        $script:SuspendSupportReady = $true
    }
    catch {
        $script:SuspendSupportReady = $false
        Write-SwallowedException "thermal-suspend-addtype" $_.Exception.Message
    }
    return [bool]$script:SuspendSupportReady
}

function Set-EncodeProcessSuspended {
    # 返回 $true 只代表 NTSTATUS 0、状态确实切过去了。失败时调用方必须能看出来，
    # 不能记一条「已挂起」然后继续烧 GPU。
    param([Diagnostics.Process]$Process, [bool]$Suspend)
    if ($null -eq $Process) { return $false }
    if (-not (Initialize-ProcessSuspendSupport)) { return $false }
    try {
        $handle = $Process.Handle
        $status = if ($Suspend) { [FbeNative.ProcessSuspend]::NtSuspendProcess($handle) } else { [FbeNative.ProcessSuspend]::NtResumeProcess($handle) }
        if ($status -ne 0) {
            $callName = if ($Suspend) { "NtSuspendProcess" } else { "NtResumeProcess" }
            Write-SwallowedException "thermal-suspend-status" ("{0} 返回 NTSTATUS {1}" -f $callName, $status)
            return $false
        }
        return $true
    }
    catch {
        Write-SwallowedException "thermal-suspend-call" $_.Exception.Message
        return $false
    }
}
function Get-GpuUtilVerdict {
    # 利用率判定的纯函数（V3.29.99）：不读计数器、不碰进程，只回答这一拍算「越线 / 解除 / 保持」。
    # 抽出来是为了能用固定序列测：真显卡上跑不出"连续两拍 95% 再回落"这种剧本。
    #   high  = 本次采样已经连续够次数（Streak 是**之前**的连续次数，含本次判定）
    #   clear = 回落到 MaxPercent - Hysteresis 以下，解除节流
    #   hold  = 中间地带：既没越过阈值够久，也没低到能解除（回差就是为这个地带存在的）
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][double]$Percent,
        [Parameter(Mandatory)][int]$MaxPercent,
        [int]$Hysteresis = 10,
        [int]$Streak = 0,
        [int]$RequiredStreak = 2
    )
    if ($Percent -ge $MaxPercent) {
        if (($Streak + 1) -ge $RequiredStreak) { return 'high' }
        return 'hold'
    }
    if ($Percent -le ($MaxPercent - $Hysteresis)) { return 'clear' }
    return 'hold'
}
function Get-GpuSuspendResumeAction {
    # 恢复失败后的下一步（V3.29.121）。纯函数，理由和上面的判定一样：真机上凑不出
    # "NtResumeProcess 连续失败"的剧本，规则必须能单独验。
    #   exited = 进程已经退出（外部杀掉了）：不必再恢复，也不必重试
    #   retry  = 还没到重试上限：保持"仍在挂起"状态，退避一个间隔再调一次
    #   abort  = 重试到头：进程很可能真的叫不醒，终止本文件并留下诊断——
    #            绝不能清掉挂起状态记成"已恢复"然后干等（那正是复审 P2-2 的问题）
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][int]$Failures,
        [int]$MaxAttempts = 5,
        [bool]$ProcessExited = $false
    )
    if ($ProcessExited) { return 'exited' }
    if ($Failures -lt [math]::Max(1, $MaxAttempts)) { return 'retry' }
    return 'abort'
}

function Get-GpuVideoEncodePercent {
    # 本次 ffmpeg 进程在 VideoEncode（AMD 老驱动只有一个合并的 video）引擎上的占用之和。
    # 只算这个进程：同机浏览器放视频、桌面合成也吃 3D，按整卡会把"别人的负载"算到自己头上。
    # 只算编码引擎：解码在 CPU 时 VideoDecode 是空的，三者相加会把更省电的路径误判成过载。
    [CmdletBinding()]
    param([Parameter(Mandatory)][int]$ProcessId)
    # V3.29.108：`\GPU Engine(*)` 有几百到近千个实例、实例表随进程起落不断变动，PDH 偶尔会抛
    # "其中一个性能计数器样本中的数据无效"。这类错误是瞬时的，下一拍重采通常就好；以前一次失败
    # 就让这一拍作废（真机节流实测碰到过：整文件的利用率判定直接放弃）。这里就地重试 3 次，
    # 全失败才把最后一次的异常抛给调用方（那边仍然只记账、不中断编码）。
    $counter = $null
    $lastError = $null
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try { $counter = Get-Counter '\GPU Engine(*)\Utilization Percentage' -ErrorAction Stop; break }
        catch {
            $lastError = $_
            if ($attempt -lt 3) { Start-Sleep -Milliseconds 200 }
        }
    }
    if ($null -eq $counter) { throw $lastError }
    $samples = @($counter.CounterSamples)
    # 计数器集读得到、但这个进程一个 GPU 引擎实例都没有（纯 CPU 跑 x265 就是这样）= 占用 0，
    # 不是"读不到"。两者混为一谈的话，每晚跑 CPU 编码都会刷一条假的"读不到计数器"告警。
    if ($samples.Count -eq 0) { return $null }
    $aggregate = Get-GpuEngineAggregate -CounterSamples $samples -ProcessIds @($ProcessId)
    if (-not $aggregate.Available) { return 0.0 }
    $sum = 0.0
    foreach ($key in @($aggregate.Engine.Keys)) {
        if ($key -eq 'videoencode' -or $key -eq 'video') { $sum += [double]$aggregate.Engine[$key] }
    }
    return [math]::Round($sum, 1)
}

function Get-GpuDownshiftUpdate {
    # 降档状态机（V3.29.103），纯函数：不读计数器、不碰文件，只回答"这个文件之后该不该降、降到第几档"。
    # 抽出来的理由和 Get-GpuUtilVerdict 一样——真显卡上凑不出"连续两个文件都越线"的剧本。
    #   HighInFile   = 上一个文件里有没有越线（由计数器差值算出）
    #   Streak       = 截至上一个文件的连续越线文件数
    #   Steps        = 已经降了几档
    # 规则：连续 AfterFiles 个文件都越线 → 降一档（最多 MaxSteps 档），然后把 streak 清零重新数；
    # 任何一个文件没越线 → 立刻清零，不累计。
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][bool]$HighInFile,
        [int]$Streak = 0,
        [int]$Steps = 0,
        [int]$AfterFiles = 2,
        [int]$MaxSteps = 2
    )
    if (-not $HighInFile) {
        return [pscustomobject]@{ Streak = 0; Steps = $Steps; Downshifted = $false }
    }
    $nextStreak = $Streak + 1
    if ($nextStreak -ge $AfterFiles -and $Steps -lt $MaxSteps) {
        return [pscustomobject]@{ Streak = 0; Steps = $Steps + 1; Downshifted = $true }
    }
    if ($nextStreak -ge $AfterFiles) {
        # 已经顶到上限：继续压只会把画质赔进去，如实保持并继续数（上层据此只记日志、不再降）。
        return [pscustomobject]@{ Streak = $nextStreak; Steps = $Steps; Downshifted = $false }
    }
    return [pscustomobject]@{ Streak = $nextStreak; Steps = $Steps; Downshifted = $false }
}

function Save-Report {
    if ($script:Rows.Count -gt $script:SavedRowCount) {
        $pending = New-Object System.Collections.Generic.List[object]
        for ($rowIndex = $script:SavedRowCount; $rowIndex -lt $script:Rows.Count; $rowIndex++) {
            $pending.Add($script:Rows[$rowIndex])
        }
        try {
            if (Test-Path -LiteralPath $script:CsvFile) {
                $pending | Export-Csv -LiteralPath $script:CsvFile -NoTypeInformation -Encoding utf8BOM -Append
            } else {
                $pending | Export-Csv -LiteralPath $script:CsvFile -NoTypeInformation -Encoding utf8BOM
            }
        } catch [System.IO.IOException], [System.UnauthorizedAccessException] {
            # 最常见的是运维把本轮 CSV 拖进 Excel 查看，Excel 会独占句柄。不能因此终止整批：
            # 切到并列的 fallback 文件继续记录，事件里留下两个路径。
            $fallback = "$($script:CsvFile).fallback.csv"
            Write-Log "CSV 写入失败（可能被 Excel 独占打开），本批剩余行改写到 $fallback：$($_.Exception.Message)" "WARN" "csv-write-fallback" @{ csv = $script:CsvFile; fallback = $fallback }
            $script:CsvFile = $fallback
            if (Test-Path -LiteralPath $fallback) {
                $pending | Export-Csv -LiteralPath $fallback -NoTypeInformation -Encoding utf8BOM -Append
            } else {
                $pending | Export-Csv -LiteralPath $fallback -NoTypeInformation -Encoding utf8BOM
            }
        }
        $script:SavedRowCount = $script:Rows.Count
    }
}


function Invoke-FfmpegWithProgress {
    param(
        [string[]]$Arguments,
        [double]$DurationSeconds,
        [int]$Index,
        [int]$Total,
        [string]$DisplayName,
        [string]$SourcePath = '',
        [string]$StderrLog,
        [switch]$Quiet
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:FFmpeg
    # V3.29.31（复审 D-115）：编码主路径改走 ArgumentList，与探测/校验（lib\Fbe.Common.ps1 的
    # Invoke-CapturedNative）同一条转义路径。以前这里手写 Quote-WindowsArgument 拼 $psi.Arguments，
    # 与另一条路径并存：这个函数一旦漂移，直接就是命令行注入面，而且它全仓无测试。
    # ArgumentList 由 .NET 按 CreateProcess 的规则转义，路径里的引号、结尾反斜杠、& | > 都不用自己处理。
    foreach ($argument in $Arguments) { $psi.ArgumentList.Add([string]$argument) }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    try { $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8 } catch { Write-SwallowedException "pipe-encoding-stdout" $_.Exception.Message }
    try { $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8 } catch { Write-SwallowedException "pipe-encoding-stderr" $_.Exception.Message }


    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $psi
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $lastLog = [Diagnostics.Stopwatch]::StartNew()
    $lastState = @{}
    $exitCode = -1
    $processStarted = $false
    $stderrStream = $null
    $stderrTask = $null
    try {
        # 日志文件要在启动 ffmpeg 之前开好：放在 Start() 之后的话，日志目录不可写或磁盘已满会让一个
        # 刚开始的编码直接失败，而它缺的只是一份诊断日志。开不起来就降级——stderr 仍然必须有人读，
        # 否则管道写满会把 ffmpeg 卡死，所以改成丢进 Stream.Null。
        try {
            $stderrStream = [IO.FileStream]::new($StderrLog, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::Read, 1)
        } catch {
            $stderrStream = $null
            Write-Log "无法创建 ffmpeg stderr 日志，本次编码继续但丢弃 stderr：$StderrLog" "WARN" "ffmpeg-stderr-log-unavailable" @{ source=$DisplayName; index=$Index; total=$Total; reason=$_.Exception.Message }
        }
        # V3.29.96：编码中实时温控的前置检查。要求「没传感器就不许盲跑」时，与其编码到一半才
        # 发现读不到温度，不如在启动前就把这个文件判失败——省下的是一整个文件的 GPU 时间。
        $thermalWatch = $null
        $thermalAborted = $false
        if ($ThermalWatchdog) {
            if ($ThermalMaxC -le 0) {
                throw "已指定 -ThermalWatchdog，但没有给 -ThermalMaxC（阈值 0 等于关闭温控）；实时保护必须有一个明确的暂停阈值。"
            }
            $encodeResumeC = if ($ThermalResumeC -gt 0) { $ThermalResumeC } else { [math]::Max(1, $ThermalMaxC - 8) }
            if ($ThermalRequireSensor) {
                $preReading = Get-ThermalReading
                if ($null -eq $preReading) {
                    Write-Log "编码中温控：传感器不可用，且已指定 -ThermalRequireSensor；本文件不开始编码（不盲跑长任务） | 文件 $Index/$Total" "ERROR" "thermal-encode-sensor-missing-halt" @{ source=$DisplayName; index=$Index; total=$Total; probe=$ThermalProbeCommand }
                    throw "温控：-ThermalWatchdog 与 -ThermalRequireSensor 同时要求硬保护，但读不到温度（$ThermalProbeCommand / LHM 127.0.0.1:8085 都没有读数），本文件不开始编码。"
                }
            }
            $thermalWatch = @{
                ResumeC        = $encodeResumeC
                NextSampleUtc  = [datetime]::UtcNow
                Suspended      = $false
                PausedFromUtc  = $null
                MissingLogged  = $false
                SuspendWarned  = $false
                LastPercent    = 0.0
            }
            Write-Log ("编码中温控已启用：每 {0} 秒采样，≥{1}℃ 挂起、<{2}℃ 恢复，最长挂起 {3} 秒 | 文件 {4}/{5}" -f $ThermalWatchdogPollSeconds,$ThermalMaxC,$encodeResumeC,$ThermalWatchdogMaxPauseSeconds,$Index,$Total) "INFO" "thermal-encode-watchdog-armed" @{ source=$DisplayName; index=$Index; total=$Total; threshold=$ThermalMaxC; resumeC=$encodeResumeC; pollSeconds=$ThermalWatchdogPollSeconds; maxPauseSeconds=$ThermalWatchdogMaxPauseSeconds }
        }
        # V3.29.99：利用率看门狗的状态。与温度那套共用挂起机制，但独立判定、独立计数——
        # 温度挂太久要判失败（散热真出问题），利用率只是节流，不该把文件搞成 FAILED。
        # V3.29.121：恢复失败的重试预算。NtResumeProcess 失败不等于 ffmpeg 已经在跑，
        # 所以失败后保留"仍挂起"状态、隔一段时间再试；超预算才终止本文件。
        $GpuUtilResumeMaxAttempts = 5
        $GpuUtilResumeRetrySeconds = 2
        $gpuWatch = $null
        if ($GpuUtilObserve -or $GpuUtilWatchdog) {
            $gpuWatch = @{
                NextSampleUtc = [datetime]::UtcNow.AddSeconds($GpuUtilPollSeconds)
                Stream        = 0
                Throttling    = $false
                ResumeAtUtc   = $null
                ResumeFailures = 0
                LastPercent   = 0.0
                MissingLogged = $false
                SuspendWarned = $false
            }
            Write-Log ("利用率看门狗已启用：每 {0} 秒采样一次 VideoEncode 占用，≥{1}% 判定过载{2}" -f $GpuUtilPollSeconds, $GpuUtilMaxPercent, $(if ($GpuUtilWatchdog) { "，按 停 $GpuUtilDutyOffSeconds 秒 / 跑 $GpuUtilDutyOnSeconds 秒 节流" } else { "，只观测不改编码节奏（-GpuUtilObserve）" })) "INFO" "gpu-util-watchdog-armed" @{ source=$DisplayName; index=$Index; total=$Total; maxPercent=$GpuUtilMaxPercent; pollSeconds=$GpuUtilPollSeconds; watchdog=[bool]$GpuUtilWatchdog; dutyOffSeconds=$GpuUtilDutyOffSeconds; dutyOnSeconds=$GpuUtilDutyOnSeconds }
        }
        if (-not $process.Start()) { throw "无法启动 FFmpeg 进程" }
        # 进程真的起来了才允许在后面判断 HasExited/Kill：前置检查直接抛（温控硬保护、缺少阈值）时
        # 进程从未创建，HasExited 会抛 "No process is associated with this object"。
        $processStarted = $true
        # BelowNormal keeps a multi-hour encode from starving the desktop. x265 already caps its
        # thread pool, so this only lowers the scheduling class; failing to set it is cosmetic.
        try { $process.PriorityClass = [Diagnostics.ProcessPriorityClass]::BelowNormal } catch { Write-SwallowedException "set-ffmpeg-priority" $_.Exception.Message }
        # Stream stderr straight to disk while reading progress from stdout. ReadToEndAsync kept the
        # whole log in memory and only wrote it at process exit, so a hard kill of the pwsh tree
        # (F8 twice) or a power drop threw away the only diagnostic for the file in flight.
        # bufferSize 1 disables FileStream's own buffer: every chunk CopyToAsync hands over is
        # already in the OS file rather than in this process, so killing it cannot lose the log.
        $stderrTask = if ($null -ne $stderrStream) {
            $process.StandardError.BaseStream.CopyToAsync($stderrStream)
        } else {
            $process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
        }
        # Read stdout through a timed async wait instead of a blocking ReadLine: a hung FFmpeg
        # (stalled disk/driver, dead network share) would otherwise block the whole batch forever
        # with no per-file watchdog. The 1 s wait slice also keeps Ctrl+C responsive.
        # Note: +faststart relocates the moov atom after the last progress line and emits nothing
        # while rewriting multi-GB outputs, so the stall threshold must cover that silent phase.
        $stallClock = [Diagnostics.Stopwatch]::StartNew()
        $readTask = $process.StandardOutput.ReadLineAsync()
        while ($true) {
            while (-not $readTask.Wait(1000)) {
                if ($StallTimeoutSeconds -gt 0 -and $stallClock.Elapsed.TotalSeconds -ge $StallTimeoutSeconds) {
                    Write-Log "FFmpeg 超过 $StallTimeoutSeconds 秒无进度输出（疑似挂起），终止进程：$DisplayName" "ERROR" "ffmpeg-stalled" @{ source=$DisplayName; index=$Index; total=$Total; stallTimeoutSeconds=$StallTimeoutSeconds; elapsedSeconds=[math]::Round($clock.Elapsed.TotalSeconds,1) }
                    try { $process.Kill($true); [void]$process.WaitForExit(10000) } catch { try { $process.Kill() } catch { Write-SwallowedException "kill-stalled-ffmpeg" $_.Exception.Message } }
                    try { [void]$stderrTask.Wait(5000) } catch { Write-SwallowedException "drain-stalled-stderr" $_.Exception.Message }
                    throw "FFmpeg 超过 $StallTimeoutSeconds 秒没有任何进度输出（疑似挂起），已终止进程。stderr 日志：$StderrLog。可用 -StallTimeoutSeconds 调整阈值（0=关闭）；+faststart 重写大文件期间同样没有进度输出，阈值需覆盖该阶段。"
                }
                # 取消检查放进编码循环：只在文件边界查会让 2 小时的电影收尾后才停，
                # 前端宽限 30 秒一到就强杀整棵进程树，留下 .partial 和无 result.json。
                if (-not $Quiet -and (Test-QueueCancelled)) {
                    Write-Log "队列请求取消，终止正在编码的 ffmpeg：$DisplayName" "WARN" "queue-cancelled-encode" @{ source=$SourcePath; index=$Index; total=$Total } -Key -Tone warn
                    try { $process.Kill($true); [void]$process.WaitForExit(10000) } catch { try { $process.Kill() } catch { Write-SwallowedException "kill-cancelled-ffmpeg" $_.Exception.Message } }
                    break
                }
                # V3.29.96：编码中的实时温控。挂起期间 ffmpeg 不产生任何输出，这是预期行为——
                # 所以挂起状态下每个 tick 都把停摆计时器重置一次，否则 -StallTimeoutSeconds 会把
                # 「温控保护」当成「进程挂死」杀掉，保护反而变成凶手。
                if ($null -ne $thermalWatch -and -not $process.HasExited) {
                    if ([datetime]::UtcNow -ge $thermalWatch.NextSampleUtc) {
                        $thermalWatch.NextSampleUtc = [datetime]::UtcNow.AddSeconds($ThermalWatchdogPollSeconds)
                        $watchReading = Get-ThermalReading
                        if ($null -eq $watchReading) {
                            if (-not $thermalWatch.MissingLogged) {
                                Write-Log "编码中温控读不到温度（$ThermalProbeCommand / LHM 127.0.0.1:8085 都没有读数）；本次编码不做实时保护，编码继续" "WARN" "thermal-encode-sensor-missing" @{ source=$DisplayName; index=$Index; total=$Total }
                                $thermalWatch.MissingLogged = $true
                            }
                        }
                        elseif (-not $thermalWatch.Suspended -and $watchReading.Celsius -ge $ThermalMaxC) {
                            if (Set-EncodeProcessSuspended -Process $process -Suspend $true) {
                                $thermalWatch.Suspended = $true
                                $thermalWatch.PausedFromUtc = [datetime]::UtcNow
                                $script:ThermalEncodePauseCount++
                                Write-Log ("编码中温度 {0:N1}℃ 达到阈值 {1}℃，已挂起 ffmpeg（PID {2}），等回落到 {3}℃ 以下 | 文件 {4}/{5}" -f $watchReading.Celsius,$ThermalMaxC,$process.Id,$thermalWatch.ResumeC,$Index,$Total) "WARN" "thermal-encode-pause" @{ source=$DisplayName; index=$Index; total=$Total; celsius=[math]::Round($watchReading.Celsius,1); threshold=$ThermalMaxC; resumeC=$thermalWatch.ResumeC; sensorSource=$watchReading.Source; pid=$process.Id; percent=[math]::Round([double]$thermalWatch.LastPercent,1) } -Key -Tone warn
                                if ($script:QueueActive -and -not $Quiet) { Write-QueueProgress -Stage "thermal-wait" -Percent ([double]$thermalWatch.LastPercent) -Extra @{ celsius=[math]::Round($watchReading.Celsius,1); threshold=$ThermalMaxC; resumeC=$thermalWatch.ResumeC; scope="encode"; source=$SourcePath; index=$Index; total=$Total } }
                            }
                            elseif (-not $thermalWatch.SuspendWarned) {
                                Write-Log "编码中温控：挂起 ffmpeg 失败（NtSuspendProcess 不可用或被拒绝），本次编码继续跑但不做温度保护" "WARN" "thermal-encode-suspend-failed" @{ source=$DisplayName; index=$Index; total=$Total }
                                $thermalWatch.SuspendWarned = $true
                            }
                        }
                        elseif ($thermalWatch.Suspended -and $watchReading.Celsius -lt $thermalWatch.ResumeC) {
                            $pausedNow = ([datetime]::UtcNow - $thermalWatch.PausedFromUtc).TotalSeconds
                            if (Set-EncodeProcessSuspended -Process $process -Suspend $false) {
                                $thermalWatch.Suspended = $false
                                $thermalWatch.PausedFromUtc = $null
                                Write-Log ("编码中温度回落到 {0:N1}℃，恢复 ffmpeg（挂了 {1:N0} 秒）| 文件 {2}/{3}" -f $watchReading.Celsius,$pausedNow,$Index,$Total) "INFO" "thermal-encode-resume" @{ source=$DisplayName; index=$Index; total=$Total; celsius=[math]::Round($watchReading.Celsius,1); resumeC=$thermalWatch.ResumeC; pausedSeconds=[math]::Round($pausedNow,1); pid=$process.Id } -Key -Tone ok
                                if ($script:QueueActive -and -not $Quiet) { Write-QueueProgress -Stage "thermal-resume" -Percent ([double]$thermalWatch.LastPercent) -Extra @{ celsius=[math]::Round($watchReading.Celsius,1); scope="encode"; pausedSeconds=[math]::Round($pausedNow,1); source=$SourcePath; index=$Index; total=$Total } }
                            }
                            else {
                                Write-Log "编码中温控：恢复 ffmpeg 失败（NtResumeProcess 返回异常），按挂起超时策略处理" "ERROR" "thermal-encode-resume-failed" @{ source=$DisplayName; index=$Index; total=$Total }
                            }
                        }
                    }
                    if ($thermalWatch.Suspended) {
                        $stallClock.Restart()
                        $pausedSeconds = ([datetime]::UtcNow - $thermalWatch.PausedFromUtc).TotalSeconds
                        if ($pausedSeconds -ge $ThermalWatchdogMaxPauseSeconds) {
                            $thermalAborted = $true
                            $thermalPausedSeconds = $pausedSeconds
                            $script:ThermalEncodeAbortCount++
                            Write-Log ("编码中温度持续 ≥{0}℃ 超过 {1} 秒（已挂起 {2:N0} 秒仍不回落），终止本次编码 | 文件 {3}/{4}" -f $ThermalMaxC,$ThermalWatchdogMaxPauseSeconds,$pausedSeconds,$Index,$Total) "ERROR" "thermal-encode-abort" @{ source=$DisplayName; index=$Index; total=$Total; threshold=$ThermalMaxC; maxPauseSeconds=$ThermalWatchdogMaxPauseSeconds; pausedSeconds=[math]::Round($pausedSeconds,1); pid=$process.Id } -Key -Tone warn
                            try { [void](Set-EncodeProcessSuspended -Process $process -Suspend $false) } catch { Write-SwallowedException "thermal-resume-before-abort" $_.Exception.Message }
                            try { $process.Kill($true); [void]$process.WaitForExit(10000) } catch { try { $process.Kill() } catch { Write-SwallowedException "kill-thermal-aborted-ffmpeg" $_.Exception.Message } }
                            break
                        }
                    }
                }
                # V3.29.99：编码中的利用率通道。判定用纯函数 Get-GpuUtilVerdict（越线要连续两拍、
                # 回差 10 个百分点），动作分两种：只观测时只记账；开 -GpuUtilWatchdog 才按占空比挂起。
                # 节流状态也要重置停摆计时器——挂起期间 ffmpeg 不输出进度，否则会被当成挂死杀掉。
                if ($null -ne $gpuWatch -and -not $process.HasExited) {
                    if ($gpuWatch.Throttling) {
                        $stallClock.Restart()
                        if ([datetime]::UtcNow -ge $gpuWatch.ResumeAtUtc) {
                            if (Set-EncodeProcessSuspended -Process $process -Suspend $false) {
                                $gpuWatch.Throttling = $false
                                $gpuWatch.ResumeFailures = 0
                                $gpuWatch.NextSampleUtc = [datetime]::UtcNow.AddSeconds($GpuUtilDutyOnSeconds)
                                if ($script:QueueActive -and -not $Quiet) { Write-QueueProgress -Stage "gpu-util-resume" -Percent $null -Extra @{ util=[math]::Round($gpuWatch.LastPercent,1); source=$SourcePath; index=$Index; total=$Total } }
                                Write-Log ("利用率节流：让 ffmpeg 跑 {0} 秒，之后重新采样（上一拍 {1:N1}%）| 文件 {2}/{3}" -f $GpuUtilDutyOnSeconds,$gpuWatch.LastPercent,$Index,$Total) "INFO" "gpu-util-duty-resume" @{ source=$DisplayName; index=$Index; total=$Total; dutyOnSeconds=$GpuUtilDutyOnSeconds; percent=[math]::Round($gpuWatch.LastPercent,1) }
                            }
                            else {
                                # V3.29.121：恢复失败 ≠ 已经恢复。旧代码在这里直接清掉 Throttling 并记
                                # "放弃节流并继续编码"，可 ffmpeg 很可能还冻着：停摆计时器随即接管，
                                # 无重试；默认看门狗约 600 秒后把它杀掉，关掉看门狗则可能永久卡住（复审 P2-2）。
                                # 现在保留"仍挂起"状态（停摆计时器继续被重置），按预算退避重试；
                                # 超过预算就明确终止本文件并留下诊断，绝不留一个叫不醒的进程等别人处理。
                                $gpuWatch.ResumeFailures++
                                $resumeAction = Get-GpuSuspendResumeAction -Failures $gpuWatch.ResumeFailures -MaxAttempts $GpuUtilResumeMaxAttempts -ProcessExited $process.HasExited
                                if ($resumeAction -eq 'exited') {
                                    $gpuWatch.Throttling = $false
                                    Write-Log ("利用率节流：恢复 ffmpeg 时发现进程已退出（PID {0}），不再重试 | 文件 {1}/{2}" -f $process.Id,$Index,$Total) "WARN" "gpu-util-resume-process-exited" @{ source=$DisplayName; index=$Index; total=$Total; pid=$process.Id }
                                }
                                elseif ($resumeAction -eq 'retry') {
                                    $gpuWatch.ResumeAtUtc = [datetime]::UtcNow.AddSeconds($GpuUtilResumeRetrySeconds)
                                    Write-Log ("利用率节流：恢复 ffmpeg 失败（NtResumeProcess 返回异常），进程可能仍在挂起；第 {0}/{1} 次重试将于 {2} 秒后 | 文件 {3}/{4}" -f $gpuWatch.ResumeFailures,$GpuUtilResumeMaxAttempts,$GpuUtilResumeRetrySeconds,$Index,$Total) "WARN" "gpu-util-resume-retry" @{ source=$DisplayName; index=$Index; total=$Total; attempt=$gpuWatch.ResumeFailures; maxAttempts=$GpuUtilResumeMaxAttempts; retrySeconds=$GpuUtilResumeRetrySeconds; pid=$process.Id }
                                }
                                else {
                                    Write-Log ("利用率节流：恢复 ffmpeg 连续失败 {0} 次（NtResumeProcess 返回异常），进程已无法确认恢复，终止本次编码 | 文件 {1}/{2} | stderr 日志：{3}" -f $gpuWatch.ResumeFailures,$Index,$Total,$StderrLog) "ERROR" "gpu-util-resume-abort" @{ source=$DisplayName; index=$Index; total=$Total; attempts=$gpuWatch.ResumeFailures; pid=$process.Id; stderrLog=$StderrLog } -Key -Tone warn
                                    try { $process.Kill($true); [void]$process.WaitForExit(10000) } catch { try { $process.Kill() } catch { Write-SwallowedException "kill-gpu-resume-aborted-ffmpeg" $_.Exception.Message } }
                                    $gpuWatch.Throttling = $false
                                    throw ("利用率节流：恢复 ffmpeg 失败（NtResumeProcess 连续 {0} 次都没成功），进程可能一直停在挂起状态，已终止本次编码。该文件未发布，留待下次续跑；stderr 日志：{1}" -f $gpuWatch.ResumeFailures, $StderrLog)
                                }
                            }
                        }
                    }
                    elseif ([datetime]::UtcNow -ge $gpuWatch.NextSampleUtc) {
                        $gpuWatch.NextSampleUtc = [datetime]::UtcNow.AddSeconds($GpuUtilPollSeconds)
                        $utilPercent = $null
                        try { $utilPercent = Get-GpuVideoEncodePercent -ProcessId $process.Id }
                        catch {
                            if (-not $gpuWatch.MissingLogged) {
                                Write-Log ("编码中利用率看门狗读不到 GPU Engine 计数器（{0}）；本次编码不做利用率判定，编码继续" -f $_.Exception.Message) "WARN" "gpu-util-unavailable" @{ source=$DisplayName; index=$Index; total=$Total } -Key -Tone warn
                                $gpuWatch.MissingLogged = $true
                            }
                        }
                        if ($null -ne $utilPercent) {
                            $script:GpuUtilSampleCount++
                            $gpuWatch.LastPercent = $utilPercent
                            $verdict = Get-GpuUtilVerdict -Percent $utilPercent -MaxPercent $GpuUtilMaxPercent -Hysteresis 10 -Streak $gpuWatch.Stream
                            if ($verdict -eq 'high') {
                                $gpuWatch.Stream = 0
                                $script:GpuUtilHighCount++
                                Write-Log ("编码中 VideoEncode 占用 {0:N1}% 连续达到阈值 {1}%（进程 {2}）| 文件 {3}/{4}" -f $utilPercent,$GpuUtilMaxPercent,$process.Id,$Index,$Total) "WARN" "gpu-util-high" @{ source=$DisplayName; index=$Index; total=$Total; percent=[math]::Round($utilPercent,1); threshold=$GpuUtilMaxPercent; pid=$process.Id; watchdog=[bool]$GpuUtilWatchdog }
                                if ($GpuUtilWatchdog -and (Set-EncodeProcessSuspended -Process $process -Suspend $true)) {
                                    $gpuWatch.Throttling = $true
                                    $gpuWatch.ResumeAtUtc = [datetime]::UtcNow.AddSeconds($GpuUtilDutyOffSeconds)
                                    $script:GpuUtilPauseCount++
                                    if ($script:QueueActive -and -not $Quiet) { Write-QueueProgress -Stage "gpu-util-wait" -Percent $null -Extra @{ util=[math]::Round($utilPercent,1); threshold=$GpuUtilMaxPercent; scope="encode"; source=$SourcePath; index=$Index; total=$Total } }
                                    Write-Log ("利用率节流：挂起 ffmpeg {0} 秒让 GPU 缓一口气（占用 {1:N1}% ≥ {2}%）| 文件 {3}/{4}" -f $GpuUtilDutyOffSeconds,$utilPercent,$GpuUtilMaxPercent,$Index,$Total) "WARN" "gpu-util-pause" @{ source=$DisplayName; index=$Index; total=$Total; percent=[math]::Round($utilPercent,1); threshold=$GpuUtilMaxPercent; dutyOffSeconds=$GpuUtilDutyOffSeconds; pid=$process.Id } -Key -Tone warn
                                }
                                elseif ($GpuUtilWatchdog -and -not $gpuWatch.SuspendWarned) {
                                    Write-Log "利用率节流：挂起 ffmpeg 失败（NtSuspendProcess 不可用或被拒绝），本次编码继续跑但只记账" "WARN" "gpu-util-suspend-failed" @{ source=$DisplayName; index=$Index; total=$Total }
                                    $gpuWatch.SuspendWarned = $true
                                }
                            }
                            elseif ($verdict -eq 'clear') {
                                $gpuWatch.Stream = 0
                            }
                            else {
                                $gpuWatch.Stream++
                            }
                        }
                    }
                }
            }
            if (-not $Quiet -and (Test-QueueCancelled)) {
                if (-not $process.HasExited) {
                    Write-Log "队列请求取消，终止正在编码的 ffmpeg：$DisplayName" "WARN" "queue-cancelled-encode" @{ source=$SourcePath; index=$Index; total=$Total } -Key -Tone warn
                    try { $process.Kill($true); [void]$process.WaitForExit(10000) } catch { try { $process.Kill() } catch { Write-SwallowedException "kill-cancelled-ffmpeg" $_.Exception.Message } }
                }
                break
            }
            $line = $readTask.GetAwaiter().GetResult()
            if ($null -eq $line) { break }
            $stallClock.Restart()
            $readTask = $process.StandardOutput.ReadLineAsync()
            if ($line -match '^([^=]+)=(.*)$') {
                $lastState[$Matches[1]] = $Matches[2]
                if ($Matches[1] -eq 'progress') {
                    $outSeconds = 0.0
                    if ($lastState.ContainsKey('out_time')) {
                        $parsedTime = [TimeSpan]::Zero
                        if ([TimeSpan]::TryParse([string]$lastState['out_time'], [Globalization.CultureInfo]::InvariantCulture, [ref]$parsedTime)) {
                            $outSeconds = $parsedTime.TotalSeconds
                        }
                    }
                    if ($outSeconds -le 0 -and $lastState.ContainsKey('out_time_us')) {
                        $microseconds = 0.0
                        if ([double]::TryParse([string]$lastState['out_time_us'], [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$microseconds)) {
                            $outSeconds = $microseconds / 1000000.0
                        }
                    }
                    $percent = if ($DurationSeconds -gt 0) { [math]::Min(99.9, [math]::Max(0.0, ($outSeconds / $DurationSeconds) * 100.0)) } else { 0.0 }
                    $speed = 0.0
                    if ($lastState.ContainsKey('speed')) {
                        $speedText = ([string]$lastState['speed']).TrimEnd('x')
                        [void][double]::TryParse($speedText, [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$speed)
                    }
                    if ($speed -le 0 -and $outSeconds -gt 0 -and $clock.Elapsed.TotalSeconds -gt 0) { $speed = $outSeconds / $clock.Elapsed.TotalSeconds }
                    $remaining = if ($speed -gt 0) { [math]::Max([double]0.0, ($DurationSeconds - $outSeconds) / $speed) } else { -1 }
                    $remainingFiles = [math]::Max(0, $Total - $Index)
                    # Estimate the queue from measured encode throughput (source bytes per encode
                    # second) instead of a per-file average: skipped/verified files finish in
                    # milliseconds and would otherwise make a resumed batch look almost done.
                    $throughputBytesPerSecond = if ($script:EncodedSecondsTotal -gt 0) { $script:EncodedSourceBytesTotal / $script:EncodedSecondsTotal } else { [double]$script:EstimatedThroughputBytesPerSecond }
                    $remainingQueueSeconds = if ([double]$script:PendingSourceBytes -le 0) { 0.0 }
                        elseif ($throughputBytesPerSecond -gt 0) { [double]$script:PendingSourceBytes / $throughputBytesPerSecond }
                        else { -1 }
                    $batchEta = if ($remaining -ge 0 -and $remainingQueueSeconds -ge 0) { $remaining + $remainingQueueSeconds } else { -1 }
                    $frame = if ($lastState.ContainsKey('frame')) { [string]$lastState['frame'] } else { "?" }
                    $fpsText = if ($lastState.ContainsKey('fps')) { [string]$lastState['fps'] } else { "?" }
                    $bitrate = if ($lastState.ContainsKey('bitrate')) { [string]$lastState['bitrate'] } else { "?" }
                    $speedLabel = if ($speed -gt 0) { ('{0:N2}x' -f $speed) } else { "N/A" }
                    $status = "文件 $Index/$Total | $DisplayName | {0}% | {1}/{2} | FPS {3} | {4} | bitrate {5} | 当前 ETA {6} | 批次 ETA {7}" -f ([math]::Round($percent,1)),(Format-Clock $outSeconds),(Format-Clock $DurationSeconds),$fpsText,$speedLabel,$bitrate,(Format-Clock $remaining),(Format-Clock $batchEta)
                    if (-not $NoProgress -and -not $Quiet) {
                        $overall = (($Index - 1) + ($percent / 100.0)) / [math]::Max(1,$Total) * 100.0
                        Write-Progress -Id 1 -Activity "FFmpeg 批量压制" -Status $status -PercentComplete ([math]::Min(99.9,$overall))
                        Write-Progress -Id 2 -ParentId 1 -Activity "当前文件" -Status ("frame={0} | elapsed={1}" -f $frame,(Format-Clock $clock.Elapsed.TotalSeconds)) -PercentComplete $percent
                    } else { $overall = (($Index - 1) + ($percent / 100.0)) / [math]::Max(1,$Total) * 100.0 }
                    if ($script:QueueActive -and -not $Quiet) {
                        Write-QueueProgress -Stage "encode" -Percent $overall -Extra @{ fps=$fpsText; speed=$speed; etaSeconds=$remaining; encoder=$script:QueueEncoder; sourceBytes=$script:QueueSourceBytes; source=$SourcePath; index=$Index; total=$Total }
                    }
                    if ($null -ne $thermalWatch) { $thermalWatch.LastPercent = $overall }
                    if ($lastLog.Elapsed.TotalSeconds -ge 30) {
                        Write-Log "编码进度：$status" "DEBUG" "progress" @{ source=$DisplayName; index=$Index; total=$Total; percent=[math]::Round($percent,1); outTimeSeconds=[math]::Round($outSeconds,2); speed=$speed; fps=$fpsText; frame=$frame; bitrate=$bitrate; etaSeconds=[math]::Round($remaining,1); batchEtaSeconds=[math]::Round($batchEta,1); remainingFiles=$remainingFiles }
                        $lastLog.Restart()
                    }
                }
            }
        }
        if ($thermalAborted) {
            # 抛而不是「让 exit code 非零」：AMF 自动回退只在 exit code 非零时触发，把温控终止
            # 混进去会变成「因为太热所以换 x265 再跑一遍」——正好是保护想避免的事。
            throw ("温控：编码中温度持续 ≥{0}℃ 超过 {1} 秒（已挂起 {2:N0} 秒仍不回落），已终止本次编码。该文件未发布，留待下次续跑；阈值、回差与挂起上限见 -ThermalMaxC / -ThermalResumeC / -ThermalWatchdogMaxPauseSeconds。stderr 日志：{3}" -f $ThermalMaxC, $ThermalWatchdogMaxPauseSeconds, [double]$thermalPausedSeconds, $StderrLog)
        }
        # ReadLineAsync returning null only means stdout closed; ffmpeg can still hang while flushing
        # the trailer. Bound the wait and never read ExitCode from a process that did not exit.
        if (-not (Wait-ProcessExitBounded -Process $process -WaitMilliseconds 60000 -Context "ffmpeg-post-stdout" -Data @{ source=$DisplayName; index=$Index; total=$Total })) {
            throw "FFmpeg 已停止输出但 60 秒内未退出，强制终止也无效：$DisplayName（stderr 日志：$StderrLog）。请检查该文件所在磁盘或网络共享。"
        }
        # Everything ffmpeg wrote is already in the file; only the last chunk may still be in flight.
        if (-not $stderrTask.Wait(10000)) {
            Write-Log "FFmpeg 已退出但 stderr 仍有内容未落盘，日志可能不完整：$DisplayName" "WARN" "ffmpeg-stderr-drain-timeout" @{ source=$DisplayName; index=$Index; total=$Total; stderrLog=$StderrLog }
        }
        $exitCode = $process.ExitCode
        if (-not $NoProgress) {
            # Encoding has ended, but keep the batch just below the file boundary until validation passes.
            $overallDone = (($Index - 0.01) / [math]::Max(1,$Total)) * 100.0
            Write-Progress -Id 2 -ParentId 1 -Activity "当前文件" -Completed
            Write-Progress -Id 1 -Activity "FFmpeg 批量压制" -Status "文件 $Index/$Total 编码完成，等待输出校验：$DisplayName" -PercentComplete ([math]::Min(99.9,$overallDone))
        }
        return [pscustomobject]@{ ExitCode=$exitCode; ElapsedSeconds=$clock.Elapsed.TotalSeconds; LastProgress=$lastState; StderrLog=$StderrLog }
    } finally {
        $clock.Stop()
        # V3.29.99：利用率节流也可能停在「冻住」的 ffmpeg 上，退出前同样先恢复。
        if ($null -ne $gpuWatch -and $gpuWatch.Throttling -and $processStarted -and -not $process.HasExited) {
            try { [void](Set-EncodeProcessSuspended -Process $process -Suspend $false) } catch { Write-SwallowedException "gpu-util-resume-on-exit" $_.Exception.Message }
            $gpuWatch.Throttling = $false
        }
        if ($null -ne $thermalWatch -and $thermalWatch.Suspended -and $processStarted -and -not $process.HasExited) {
            # 停在一个「冻住」的 ffmpeg 上：先恢复，再让它按正常退出路径收口（Kill 也能杀冻住的进程，
            # 但恢复后再退，stderr 管道才关得干净）。
            try { [void](Set-EncodeProcessSuspended -Process $process -Suspend $false) } catch { Write-SwallowedException "thermal-resume-on-exit" $_.Exception.Message }
            $thermalWatch.Suspended = $false
        }
        if ($process) {
            try {
                if ($processStarted -and -not $process.HasExited) {
                    # 退出路径同样不能无期限等待：Kill 之后卡住的进程会把整批留在 finally 里。
                    [void](Wait-ProcessExitBounded -Process $process -WaitMilliseconds 10000 -Context "ffmpeg-finally-kill" -Data @{ source=$DisplayName })
                }
            } catch { Write-SwallowedException "kill-ffmpeg-on-exit" $_.Exception.Message }
        }
        if ($stderrTask) {
            # 进程收干净之后再等落盘：管道没关之前 CopyToAsync 不会结束，提前 Dispose 会把还在
            # 路上的那一段连同日志一起丢掉。降级路径（没有日志文件）也要等，否则任务异常没人观察。
            try { [void]$stderrTask.Wait(5000) } catch { Write-SwallowedException "drain-ffmpeg-stderr" $_.Exception.Message }
        }
        if ($stderrStream) {
            try { $stderrStream.Dispose() } catch { Write-SwallowedException "close-ffmpeg-stderr" $_.Exception.Message }
        }
        if ($process) { $process.Dispose() }
    }
}


function Get-MedianValue {
    # Pure helper: medians are the whole point of multi-point sampling, because a single window can
    # land on an intro card (flat, tiny) or on an action scene (huge) and either one extrapolates
    # badly to the whole file. Median ignores one bad point instead of averaging it in.
    [CmdletBinding()]
    param([double[]]$Values)
    $clean = @($Values | Where-Object { $null -ne $_ -and [double]$_ -gt 0 })
    if ($clean.Count -eq 0) { return 0.0 }
    $sorted = @($clean | Sort-Object)
    $middle = [int][math]::Floor($sorted.Count / 2)
    if ($sorted.Count % 2 -eq 1) { return [double]$sorted[$middle] }
    return ([double]$sorted[$middle - 1] + [double]$sorted[$middle]) / 2.0
}


function Get-EstimateSampleOffsets {
    # Pure helper: where to seek for each estimate window. Points are spread over the timeline so a
    # long file is sampled across its scenes rather than only at the head. Two guards: windows stay
    # fully inside the clip, and the total sampled media stays under a fraction of the clip's duration.
    # The fraction is only a crude bound on media time, not on cost: sampling a fast encoder's short
    # clip is cheap in wall time, so the real budget is enforced in Invoke-FfmpegSampleEstimate, where
    # measured speed and startup overhead make the cost comparable to the encode it estimates.
    [CmdletBinding()]
    param([double]$DurationSeconds, [double]$SampleSeconds, [int]$Points = 3, [double]$MaxSampleFraction = 0.15)
    $emptyResult = [pscustomobject]@{ Points = 0; Offsets = @(); Percents = @(); Reduced = $false }
    if ($DurationSeconds -le 0 -or $SampleSeconds -le 0) { return $emptyResult }
    # PowerShell variable names are case-insensitive: naming the effective count $points would
    # silently overwrite the $Points parameter and make "was it reduced?" always false.
    $requestedPoints = $Points
    $window = [math]::Min($SampleSeconds, $DurationSeconds)
    $fraction = if ($MaxSampleFraction -gt 0 -and $MaxSampleFraction -le 1) { $MaxSampleFraction } else { 0.15 }
    $budget = $DurationSeconds * $fraction
    $maxPoints = [int][math]::Max([double]1.0, [math]::Floor($budget / $window))
    $effectivePoints = [int][math]::Min([math]::Max(1, $requestedPoints), [math]::Max(1, $maxPoints))
    $table = @{
        1 = @(0.0)
        2 = @(0.2, 0.8)
        3 = @(0.1, 0.5, 0.9)
        4 = @(0.1, 0.4, 0.6, 0.9)
        5 = @(0.05, 0.25, 0.5, 0.75, 0.95)
    }
    $percents = @($table[$effectivePoints])
    $offsets = New-Object System.Collections.Generic.List[double]
    foreach ($percent in $percents) {
        $center = $DurationSeconds * [double]$percent
        $offset = [math]::Max(0.0, [math]::Min($center - ($window / 2.0), $DurationSeconds - $window))
        $offsets.Add([math]::Round($offset, 3))
    }
    return [pscustomobject]@{ Points = $effectivePoints; Offsets = @($offsets.ToArray()); Percents = $percents; Reduced = ($effectivePoints -lt $requestedPoints) }
}


function Measure-EstimateStartupOverhead {
    # Fixed cost of one ffmpeg invocation that produces almost no media: process spawn, demux probe,
    # filter graph init, encoder init and muxer flush. Estimate windows are only a few seconds, so this
    # cost is a large share of their wall time and, if left in, makes the projected speed look worse
    # than it is (the ETA then reads as an upper bound).
    # Two tiny probes (0.2s and 0.4s of media) give a line: intercept = overhead, slope = media rate.
    # Result is cached per encoder for the whole batch, so the probe is paid once, not per file.
    [CmdletBinding()]
    param([string[]]$Arguments, [string]$EncoderKey, [int]$Index, [int]$Total, [string]$DisplayName, [string]$StderrLog, [string]$TempPath)
    if ([string]::IsNullOrWhiteSpace($EncoderKey)) { return 0.0 }
    if ($script:EstimateStartupOverheadSeconds.ContainsKey($EncoderKey)) { return [double]$script:EstimateStartupOverheadSeconds[$EncoderKey] }
    $inputIndex = -1
    for ($i = 0; $i -lt ($Arguments.Count - 1); $i++) { if ([string]$Arguments[$i] -eq "-i") { $inputIndex = $i; break } }
    if ($inputIndex -lt 0) { return 0.0 }
    $prefix = New-Object System.Collections.Generic.List[string]
    $suffix = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt $inputIndex; $i++) { $prefix.Add([string]$Arguments[$i]) }
    for ($i = $inputIndex; $i -lt ($Arguments.Count - 1); $i++) { $suffix.Add([string]$Arguments[$i]) }
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $probeSeconds = @(0.2, 0.4)
    $elapsed = New-Object System.Collections.Generic.List[double]
    foreach ($probe in $probeSeconds) {
        $probePath = $TempPath + ".overhead.$([int]($probe * 10)).mp4"
        if (Test-Path -LiteralPath $probePath) { try { Remove-Item -LiteralPath $probePath -Force } catch { Write-SwallowedException "reset-overhead-probe" $_.Exception.Message } }
        $probeArgs = New-Object System.Collections.Generic.List[string]
        foreach ($token in $prefix) { $probeArgs.Add($token) }
        foreach ($token in $suffix) { $probeArgs.Add($token) }
        $probeArgs.Add("-t"); $probeArgs.Add($probe.ToString("0.###", $culture)); $probeArgs.Add($probePath)
        try {
            $probeResult = Invoke-FfmpegWithProgress -Arguments ([string[]]$probeArgs.ToArray()) -DurationSeconds $probe -Index $Index -Total $Total -DisplayName ("启动开销探针 / " + $DisplayName) -StderrLog $StderrLog -Quiet
            if ($probeResult.ExitCode -ne 0) { return 0.0 }
            $elapsed.Add([double]$probeResult.ElapsedSeconds)
        } catch {
            return 0.0
        } finally {
            if (Test-Path -LiteralPath $probePath) { try { Remove-Item -LiteralPath $probePath -Force } catch { Write-SwallowedException "delete-overhead-probe" $_.Exception.Message } }
        }
    }
    if ($elapsed.Count -lt 2) { return 0.0 }
    # elapsed = overhead + media/rate; the second probe adds 0.2s of media, so the delta is that
    # media's cost and the intercept follows. Clamped because timer noise can invert the slope on a
    # machine where both probes end up in the same scheduler tick.
    $delta = [double]$elapsed[1] - [double]$elapsed[0]
    $overhead = [double]$elapsed[0] - $delta
    if ($overhead -lt 0) { $overhead = 0.0 }
    if ($overhead -gt [double]$elapsed[0]) { $overhead = [double]$elapsed[0] }
    $overhead = [math]::Round($overhead, 3)
    $script:EstimateStartupOverheadSeconds[$EncoderKey] = $overhead
    return $overhead
}


function Test-EstimateSampleCostBudget {
    # Pure guard for "is the next window still worth it?". The comparison is against the clip's own
    # projected encode time, not its duration: a 30-second clip encoded at 30x takes about a second,
    # so a second startup plus a window would already cost more than the encode it estimates.
    # Returns $true when another point fits in the remaining budget.
    [CmdletBinding()]
    param([double]$ElapsedSoFarSeconds, [double]$OverheadSeconds, [double]$WindowSeconds, [double]$ProjectedSpeed, [double]$DurationSeconds, [double]$CeilingShare = 0.5)
    if ($ProjectedSpeed -le 0 -or $DurationSeconds -le 0) { return $true }
    $share = if ($CeilingShare -gt 0 -and $CeilingShare -le 1) { $CeilingShare } else { 0.5 }
    $projectedEncode = ($DurationSeconds / $ProjectedSpeed) + [math]::Max(0.0, $OverheadSeconds)
    if ($projectedEncode -le 0) { return $true }
    $nextPointCost = [math]::Max(0.0, $OverheadSeconds) + ($WindowSeconds / $ProjectedSpeed)
    return (-not (($ElapsedSoFarSeconds + $nextPointCost) -gt ($projectedEncode * $share)))
}


function Invoke-FfmpegSampleEstimate {
    [CmdletBinding()]
    param(
        [string[]]$Arguments, [double]$DurationSeconds, [int]$SampleSeconds,
        [int]$Index, [int]$Total, [string]$DisplayName, [string]$StderrLog, [string]$TempPath,
        [int]$Points = 1
    )
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $empty = [pscustomobject]@{ Success=$false; Speed=0.0; ElapsedSeconds=0.0; SampleSeconds=0.0; SampleBytes=0L; BytesPerSecond=0.0; Points=0; Percents=@(); Reason="sampling-disabled-or-short-file"; OverheadSeconds=0.0; StoppedEarly=$false }
    # 采样只在主输入上做：带封面的参数里还有第二个 -i 与 -map 1:0 / -c:v:1 copy，直接复用会让
    # 每个窗口都额外 mux 一张 30~40 KB 的封面，样本体积与码率系统性偏高，ETA 跟着偏大。
    # 这里对参数做一次净化（而不是靠调用方记得传干净参数），调用方将来怎么传都不影响估算口径。
    $samplingArgs = New-Object System.Collections.Generic.List[string]
    $inputCount = 0
    for ($i = 0; $i -lt $Arguments.Count; $i++) {
        $token = [string]$Arguments[$i]
        if ($token -eq "-i") {
            $inputCount++
            if ($inputCount -gt 1) { $i++; continue }
            $samplingArgs.Add($token)
            if ($i + 1 -lt $Arguments.Count) { $i++; $samplingArgs.Add([string]$Arguments[$i]) }
            continue
        }
        if ($inputCount -gt 1 -and ($token -eq "-c:v:1" -or $token -eq "-disposition:v:1")) { $i++; continue }
        if ($inputCount -gt 1 -and $token -eq "-map" -and ($i + 1) -lt $Arguments.Count -and ([string]$Arguments[$i + 1]).StartsWith("1:")) { $i++; continue }
        $samplingArgs.Add($token)
    }
    $Arguments = [string[]]$samplingArgs.ToArray()
    if ($SampleSeconds -le 0 -or $DurationSeconds -lt 3 -or $Arguments.Count -lt 2) { return $empty }
    $window = [math]::Min([double]$SampleSeconds, [math]::Max(2.0, [math]::Min(15.0, $DurationSeconds * 0.05)))
    $plan = Get-EstimateSampleOffsets -DurationSeconds $DurationSeconds -SampleSeconds $window -Points $Points
    if ($plan.Points -le 0) { return $empty }
    $inputIndex = -1
    for ($i = 0; $i -lt ($Arguments.Count - 1); $i++) { if ([string]$Arguments[$i] -eq "-i") { $inputIndex = $i; break } }
    $prefix = New-Object System.Collections.Generic.List[string]
    $suffix = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt ($Arguments.Count - 1); $i++) {
        if ($i -eq $inputIndex) { break }
        $prefix.Add([string]$Arguments[$i])
    }
    if ($inputIndex -ge 0) {
        for ($i = $inputIndex; $i -lt ($Arguments.Count - 1); $i++) { $suffix.Add([string]$Arguments[$i]) }
    }
    $windowText = $window.ToString("0.###", $culture)
    $speeds = New-Object System.Collections.Generic.List[double]
    $rates = New-Object System.Collections.Generic.List[double]
    $failures = New-Object System.Collections.Generic.List[string]
    $executedPercents = New-Object System.Collections.Generic.List[double]
    $elapsedTotal = 0.0
    $succeeded = 0
    $stoppedEarly = $false
    # One probe per encoder for the batch; every window's wall time carries this cost.
    $encoderKey = ""
    for ($i = 0; $i -lt ($Arguments.Count - 1); $i++) {
        # V3.24.0 起编码器键写成 -c:v:0（为了不波及封面 copy 流）；两种写法都要认，否则采样
        # 分窗的编码器缓存键为空，每个窗口都要重探一次启动开销。
        $argText = [string]$Arguments[$i]
        if ($argText -eq "-c:v" -or $argText -eq "-c:v:0") { $encoderKey = [string]$Arguments[$i + 1]; break }
    }
    $overhead = Measure-EstimateStartupOverhead -Arguments $Arguments -EncoderKey $encoderKey -Index $Index -Total $Total -DisplayName $DisplayName -StderrLog $StderrLog -TempPath $TempPath
    # Sampling may cost at most half of the encode it is estimating. Below that the extra points buy
    # a real median; above it (tiny clip, very fast encoder) one window already tells us enough.
    $sampleCostCeilingShare = 0.5
    for ($p = 0; $p -lt $plan.Points; $p++) {
        $offset = [double]$plan.Offsets[$p]
        $samplePath = $TempPath + ".estimate.$($p + 1).mp4"
        if (Test-Path -LiteralPath $samplePath) { try { Remove-Item -LiteralPath $samplePath -Force } catch { Write-SwallowedException "reset-estimate-sample" $_.Exception.Message } }
        $sampleArgs = New-Object System.Collections.Generic.List[string]
        foreach ($token in $prefix) { $sampleArgs.Add($token) }
        # -ss before -i is an input seek: one keyframe jump instead of decoding the file up to the
        # offset, which on a 2-hour movie is the difference between 3 seconds and 3 minutes of setup.
        if ($inputIndex -ge 0 -and $offset -gt 0.05) {
            $sampleArgs.Add("-ss"); $sampleArgs.Add($offset.ToString("0.###", $culture))
        }
        foreach ($token in $suffix) { $sampleArgs.Add($token) }
        $sampleArgs.Add("-t"); $sampleArgs.Add($windowText); $sampleArgs.Add($samplePath)
        try {
            $label = if ($plan.Points -gt 1) { "速度预估 $($p + 1)/$($plan.Points) / $DisplayName" } else { "速度预估 / $DisplayName" }
            $sampleResult = Invoke-FfmpegWithProgress -Arguments ([string[]]$sampleArgs.ToArray()) -DurationSeconds $window -Index $Index -Total $Total -DisplayName $label -StderrLog $StderrLog -Quiet
            $elapsedTotal += [double]$sampleResult.ElapsedSeconds
            if ($sampleResult.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $samplePath)) { $failures.Add("point$($p + 1):encode-failed"); continue }
            # ffmpeg's own speed divides media time by wall time since process start, so it carries
            # the startup cost. With the overhead measured above, the encode rate of the window alone
            # is window/(elapsed-overhead) — the number the full encode actually runs at.
            $encodeSecondsForWindow = [double]$sampleResult.ElapsedSeconds - $overhead
            $speed = 0.0
            if ($overhead -gt 0 -and $encodeSecondsForWindow -gt 0.02) {
                $speed = $window / $encodeSecondsForWindow
            } else {
                if ($sampleResult.LastProgress -and $sampleResult.LastProgress.ContainsKey("speed")) {
                    $speedText = ([string]$sampleResult.LastProgress["speed"]).TrimEnd('x')
                    [void][double]::TryParse($speedText, [Globalization.NumberStyles]::Any, $culture, [ref]$speed)
                }
                if ($speed -le 0 -and $sampleResult.ElapsedSeconds -gt 0) { $speed = $window / $sampleResult.ElapsedSeconds }
            }
            $sampleBytes = [long](Get-Item -LiteralPath $samplePath).Length
            if ($speed -le 0 -or $sampleBytes -le 0) { $failures.Add("point$($p + 1):no-metric"); continue }
            $speeds.Add([double]$speed)
            $rates.Add([double]$sampleBytes / $window)
            $executedPercents.Add([double]$plan.Percents[$p])
            $succeeded++
            # Cost guard, evaluated against the clip's own projected encode rather than its duration:
            # a 30-second clip at 30x encodes in one second, so three 2-second windows plus three
            # startups would cost more than the encode itself.
            if ($p -lt ($plan.Points - 1)) {
                $medianSoFar = Get-MedianValue -Values $speeds.ToArray()
                $continueSampling = Test-EstimateSampleCostBudget -ElapsedSoFarSeconds $elapsedTotal -OverheadSeconds $overhead -WindowSeconds $window -ProjectedSpeed $medianSoFar -DurationSeconds $DurationSeconds -CeilingShare $sampleCostCeilingShare
                if (-not $continueSampling) {
                    $stoppedEarly = $true
                    break
                }
            }
        } catch {
            $failures.Add("point$($p + 1):" + $_.Exception.Message)
        } finally {
            if (Test-Path -LiteralPath $samplePath) { try { Remove-Item -LiteralPath $samplePath -Force } catch { Write-SwallowedException "delete-estimate-sample" $_.Exception.Message } }
        }
    }
    if ($succeeded -eq 0) {
        return [pscustomobject]@{ Success=$false; Speed=0.0; ElapsedSeconds=[math]::Round($elapsedTotal,2); SampleSeconds=$window; SampleBytes=0L; BytesPerSecond=0.0; Points=$plan.Points; Percents=@($plan.Percents); Reason=($failures -join "; "); OverheadSeconds=$overhead; StoppedEarly=$false }
    }
    $medianRate = Get-MedianValue -Values $rates.ToArray()
    $medianSpeed = Get-MedianValue -Values $speeds.ToArray()
    # SampleBytes keeps its historical meaning (bytes for one window) so the caller's
    # bytes * duration/window projection stays untouched; it is now the median window, not the head.
    $reason = "measured-$succeeded-of-$($plan.Points)-points"
    if ($stoppedEarly) { $reason += "; stopped-early-by-cost-guard" }
    if ($failures.Count -gt 0) { $reason += "; failed=" + ($failures -join "; ") }
    return [pscustomobject]@{ Success=$true; Speed=[math]::Round($medianSpeed,3); ElapsedSeconds=[math]::Round($elapsedTotal,2); SampleSeconds=$window; SampleBytes=[long][math]::Round($medianRate * $window); BytesPerSecond=[math]::Round($medianRate,1); Points=$succeeded; Percents=@($executedPercents.ToArray()); Speeds=@($speeds.ToArray()); Reason=$reason; OverheadSeconds=$overhead; StoppedEarly=$stoppedEarly }
}


function Get-InterlaceVerdict {
    # Pure decision over idet's four counters. Thresholds are deliberately blunt: idet counts frames,
    # and a file that is 4% "interlaced" is progressive footage with moving titles, not interlaced
    # video. 20% of frames showing combing, with at least 20 frames of evidence, is the bar for
    # spending bwdif (which costs sharpness on genuinely progressive motion).
    [CmdletBinding()]
    param([int]$Tff = 0, [int]$Bff = 0, [int]$Progressive = 0, [int]$Undetermined = 0)
    $total = $Tff + $Bff + $Progressive + $Undetermined
    if ($total -lt 20) {
        return [pscustomobject]@{ Verdict = "insufficient"; Interlaced = $false; FieldOrder = ""; Ratio = 0.0; Total = $total }
    }
    $interlacedFrames = $Tff + $Bff
    $ratio = [math]::Round($interlacedFrames / [double]$total, 4)
    if ($ratio -lt 0.2) {
        return [pscustomobject]@{ Verdict = "progressive"; Interlaced = $false; FieldOrder = ""; Ratio = $ratio; Total = $total }
    }
    # Mixed telecine and bad captures land here; bwdif with parity=auto copes with both, so the field
    # order is informational for the log rather than an input to the filter.
    $fieldOrder = if ($Tff -gt ($Bff * 2)) { "tt" } elseif ($Bff -gt ($Tff * 2)) { "bb" } else { "tb" }
    return [pscustomobject]@{ Verdict = "interlaced"; Interlaced = $true; FieldOrder = $fieldOrder; Ratio = $ratio; Total = $total }
}


function Get-InterlaceProbeOffsets {
    # Pure helper: same 10%/50%/90% spread as the size probe, but the window is short (2 s) and the
    # last window is pulled back so it never runs past the end of the file.
    [CmdletBinding()]
    param([double]$DurationSeconds, [double]$WindowSeconds)
    if ($DurationSeconds -le 0 -or $WindowSeconds -le 0) { return @() }
    $window = [math]::Min($WindowSeconds, $DurationSeconds)
    $offsets = New-Object System.Collections.Generic.List[double]
    foreach ($percent in @(0.1, 0.5, 0.9)) {
        $center = $DurationSeconds * $percent
        $offset = [math]::Max(0.0, [math]::Min($center - ($window / 2.0), $DurationSeconds - $window))
        $offsets.Add([math]::Round($offset, 3))
    }
    return @($offsets.ToArray())
}


function Get-InterlaceReading {
    # IO half of the probe: run idet over one window and read its summary counters. Errors return
    # $null and the caller falls back to "assume progressive", which is the historical behaviour —
    # a failed probe must never fail the file.
    [CmdletBinding()]
    param([string]$Path, [double]$OffsetSeconds, [double]$WindowSeconds, [string]$LogPath)
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $probeArgs = @(
        "-hide_banner","-nostdin","-y",
        "-ss", $OffsetSeconds.ToString("0.###", $culture),
        "-t", $WindowSeconds.ToString("0.###", $culture),
        "-i", $Path,
        "-an","-sn","-dn",
        "-vf","idet",
        "-f","null","-"
    )
    try {
        $result = Invoke-LoggedNative -FilePath $script:FFmpeg -Arguments $probeArgs -LogPath $LogPath -TimeoutSeconds $ProbeTimeoutSeconds
    } catch {
        Write-SwallowedException "interlace-probe" $_.Exception.Message
        return $null
    }
    if ($result.ExitCode -ne 0) { return $null }
    # Parse this run's stderr rather than the shared log file: the log is appended to per window, and
    # a regex over the whole file would happily return the first window's counters three times.
    $text = [string]$result.Error
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    # ffmpeg can print the summary more than once (an input seek re-initialises the filtergraph, so the
    # first instance reports zeros and the last one carries the real counters), so take the match with
    # the largest frame total instead of the first hit.
    $summaryMatches = [regex]::Matches($text, 'Multi frame detection:\s*TFF:\s*(\d+)\s*BFF:\s*(\d+)\s*Progressive:\s*(\d+)\s*Undetermined:\s*(\d+)')
    if ($summaryMatches.Count -eq 0) { return $null }
    $best = $null
    $bestTotal = -1
    foreach ($candidate in $summaryMatches) {
        $total = [int]$candidate.Groups[1].Value + [int]$candidate.Groups[2].Value + [int]$candidate.Groups[3].Value + [int]$candidate.Groups[4].Value
        if ($total -gt $bestTotal) { $best = $candidate; $bestTotal = $total }
    }
    return [pscustomobject]@{
        Tff = [int]$best.Groups[1].Value
        Bff = [int]$best.Groups[2].Value
        Progressive = [int]$best.Groups[3].Value
        Undetermined = [int]$best.Groups[4].Value
    }
}


function Invoke-LoggedNative([string]$FilePath, [string[]]$Arguments, [string]$LogPath, [int]$TimeoutSeconds = 0) {
    # PowerShell's native stderr redirection (2>>) resolves the target as a wildcard path,
    # so an output directory containing "[" or "]" fails with "wildcard path ... did not
    # resolve to a file". Capture both streams through ProcessStartInfo instead and append
    # stderr with Add-Content -LiteralPath, which treats the path literally.
    #
    # V3.29.8: the capture itself lives in lib\Fbe.Common.ps1 (Invoke-CapturedNative).
    # stderr is streamed to a temp file while the process runs instead of being buffered by
    # ReadToEndAsync until exit - a killed ffmpeg still leaves its warnings on disk, and a
    # grandchild holding the inherited pipe can no longer block the drain forever.
    # TimeoutSeconds > 0 bounds the wait: the process tree is killed and TimedOut is set so the
    # caller can tell "ran too long" apart from "failed". 0 keeps the historical wait-forever.
    $captured = Invoke-CapturedNative -FilePath $FilePath -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds `
        -Stage 'native' -BelowNormal -DrainMilliseconds 5000
    if ($captured.Killed) {
        $killContext = if ($captured.KillReason -eq 'cancel') { 'native-cancel-kill' } else { 'native-timeout-kill' }
        $killEvent = @{ file = $FilePath; timeoutSeconds = $TimeoutSeconds; waitedMilliseconds = $captured.WaitedMilliseconds; settled = $captured.KilledSettled }
        Write-Log ("进程 {0} 毫秒内未退出，强制终止（{1}）" -f $captured.WaitedMilliseconds, $killContext) "WARN" "process-kill-timeout" $killEvent
        if (-not $captured.KilledSettled) {
            Write-Log ("强制终止后 10 秒仍未退出（{0}），放弃等待并交回调用方" -f $killContext) "ERROR" "process-kill-unreaped" $killEvent
        }
    }
    if (-not $captured.OutputComplete) {
        # 排空有上限：stdout 没取全时 Output 可能只是前半段，ffprobe JSON / framemd5 都解析不出完整结论。
        Write-Log ("stdout 未在排空上限内取全，解析结果不可信（{0}）" -f $FilePath) "WARN" "native-stdout-truncated" @{ file = $FilePath; exitCode = $captured.ExitCode }
    }
    if (-not [string]::IsNullOrEmpty($captured.Error) -and -not [string]::IsNullOrWhiteSpace($LogPath)) {
        Add-Content -LiteralPath $LogPath -Value $captured.Error -Encoding UTF8
    }
    return [pscustomobject]@{
        ExitCode = $captured.ExitCode
        Output = $captured.Output
        Error = $captured.Error
        TimedOut = $captured.TimedOut
    }
}


function Test-StrictDecode([string]$Path, [string]$StreamSelector, [int]$TimeoutSeconds = 0) {
    # 单条流的严格解码（P-001）。三条约束：
    # - -xerror：第一个解码错误就结束，不必等整片解完；
    # - -progress pipe:1：拿到"错到哪儿了"的时间点（ffmpeg 的 error 行里没有时间，只有进度行有）；
    # - 只解指定的流：音频坏了不该让视频那一遍白跑，反之亦然。
    $arguments = @(
        "-nostdin","-v","error","-xerror","-i",$Path,
        "-map",$StreamSelector,"-f","null","NUL",
        "-nostats","-progress","pipe:1"
    )
    $result = Invoke-LoggedNative $script:FFmpeg $arguments $script:LogFile -TimeoutSeconds $TimeoutSeconds
    $seconds = $null
    foreach ($line in ([string]$result.Output -split "`n")) {
        if ($line -match '^out_time_us=(\d+)\s*$') { $seconds = [double]$matches[1] / 1000000.0 }
    }
    $errors = @(([string]$result.Error -split "`n") | Where-Object { $_.Trim() -and $_ -notmatch '^Last message repeated' })
    # hashtable 字面量里不能放 if 语句：先算好再塞进去（这个坑第一次就是在这里踩的）。
    $firstError = if ($errors.Count -gt 0) { ([string]$errors[0]).Trim() } else { "" }
    return [pscustomobject]@{
        Ok = ($result.ExitCode -eq 0 -and -not $result.TimedOut)
        TimedOut = [bool]$result.TimedOut
        ExitCode = [int]$result.ExitCode
        Seconds = $seconds
        FirstError = $firstError
        ErrorLines = $errors.Count
    }
}

function Format-ApproxTimestamp([double]$Seconds) {
    # "约 15:22" —— 审计要的是"错在哪儿"，秒级精度足够，不假装精确到帧。
    $span = [TimeSpan]::FromSeconds([math]::Max(0, $Seconds))
    # 注意：`return if (...)` 不是表达式，PS 会把 if 当命令名找（P-001 调试时踩过），必须拆开写。
    if ($span.TotalHours -ge 1) { return $span.ToString('h\:mm\:ss') }
    return $span.ToString('mm\:ss')
}

function Resolve-DecodeDefect([string]$OutputPath, [string]$SourcePath, [int]$TimeoutSeconds) {
    # 全解码失败时的归因（P-001 第 1、3 条）。判定顺序刻意先分"哪条流"，再分"源还是产物"：
    # 1) 产物视频流单独严格解码 → 失败就是 video；再用源的视频流确认是源还是产物
    #    （视频虽经重编码，源本身解不开时坏帧仍会被带进来；音频分支一直这么判，视频以前一律算产物的问题）；
    # 2) 产物音频流单独严格解码 → 通过说明不是音频（unknown）；
    # 3) 源音频同样严格解码 → 失败记 source（源里的坏包被 copy 搬进来了），否则记 output。
    $video = Test-StrictDecode -Path $OutputPath -StreamSelector "0:v:0" -TimeoutSeconds $TimeoutSeconds
    if (-not $video.Ok) {
        $sourceVideo = Test-StrictDecode -Path $SourcePath -StreamSelector "0:v:0" -TimeoutSeconds $TimeoutSeconds
        $defect = if (-not $sourceVideo.Ok) { "source" } else { "output" }
        return [pscustomobject]@{ Kind = "video"; Defect = $defect; Detail = $video; Source = $sourceVideo }
    }
    $audio = Test-StrictDecode -Path $OutputPath -StreamSelector "0:a?" -TimeoutSeconds $TimeoutSeconds
    if ($audio.Ok) {
        return [pscustomobject]@{ Kind = "unknown"; Defect = "unknown"; Detail = $audio; Source = $null }
    }
    $sourceAudio = Test-StrictDecode -Path $SourcePath -StreamSelector "0:a?" -TimeoutSeconds $TimeoutSeconds
    $defect = if (-not $sourceAudio.Ok) { "source" } else { "output" }
    return [pscustomobject]@{ Kind = "audio"; Defect = $defect; Detail = $audio; Source = $sourceAudio }
}


function Get-Probe([string]$Path) {
    # The timeout is what keeps a stuck source (bad disk, sleeping USB drive, dropped network
    # share) from hanging the whole batch during the very first step of the pipeline. On timeout
    # the process tree is killed and this becomes a per-file failure, so the batch moves on.
    $result = Invoke-LoggedNative $script:FFprobe @("-v","error","-show_streams","-show_format","-of","json",$Path) $script:LogFile -TimeoutSeconds $script:ProbeTimeoutSeconds
    if ($result.TimedOut) {
        Write-Log "ffprobe 探测超时（$($script:ProbeTimeoutSeconds) 秒），已终止进程：$Path" "ERROR" "probe-timeout" @{ path=$Path; probeTimeoutSeconds=$script:ProbeTimeoutSeconds }
        throw "ffprobe 探测超时（$($script:ProbeTimeoutSeconds) 秒）：源文件或所在磁盘/网络共享无响应，本文件未处理；可用 -ProbeTimeoutSeconds 调整阈值（0=关闭）"
    }
    if ($result.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($result.Output)) {
        # A .ts/.mpe that turned out to be source code or a truncated download is "not media",
        # not "the encoder failed". Keeping the two apart stops -Recursive scans of a code tree
        # from flooding the report with FAILED rows and flipping the batch exit code.
        if ([string]$result.Error -match 'Invalid data found when processing input|moov atom not found|Unknown input format|does not contain any stream') {
            throw "ffprobe 不是媒体文件：$Path"
        }
        throw "ffprobe 无法读取文件：$Path"
    }
    return ($result.Output | ConvertFrom-Json)
}


function ConvertTo-X265DisplayCoordinate([string]$Value, [int]$Scale = 10000) {
    # ffprobe reports mastering-display geometry as "num/den" rationals (0..1 chromaticity, cd/m2
    # luminance); x265's -x265-params master-display wants plain integers in 1/10000 units.
    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    $parts = $Value.Split('/')
    try {
        $number = [double]::Parse($parts[0].Trim(), [Globalization.CultureInfo]::InvariantCulture)
        if ($parts.Count -gt 1) {
            $denominator = [double]::Parse($parts[1].Trim(), [Globalization.CultureInfo]::InvariantCulture)
            if ($denominator -eq 0) { return $null }
            $number = $number / $denominator
        }
    } catch {
        return $null
    }
    return [int][math]::Round($number * $Scale)
}


function Get-HdrSideDataSummary($SideDataList) {
    # Pure formatter: turns ffprobe frame side_data entries into the two strings x265 needs.
    # Kept separate from the ffprobe call so the string arithmetic can be tested without media.
    $summary = [pscustomobject]@{ HasMastering = $false; HasContentLight = $false; HasDolbyVision = $false; MasterDisplay = ""; MaxCll = "" }
    foreach ($entry in @($SideDataList)) {
        $type = [string](Get-ObjectField $entry "side_data_type" "")
        if ($type -match "(?i)^Mastering display metadata") {
            $greenX = ConvertTo-X265DisplayCoordinate ([string](Get-ObjectField $entry "green_x" "")) 50000
            $greenY = ConvertTo-X265DisplayCoordinate ([string](Get-ObjectField $entry "green_y" "")) 50000
            $blueX = ConvertTo-X265DisplayCoordinate ([string](Get-ObjectField $entry "blue_x" "")) 50000
            $blueY = ConvertTo-X265DisplayCoordinate ([string](Get-ObjectField $entry "blue_y" "")) 50000
            $redX = ConvertTo-X265DisplayCoordinate ([string](Get-ObjectField $entry "red_x" "")) 50000
            $redY = ConvertTo-X265DisplayCoordinate ([string](Get-ObjectField $entry "red_y" "")) 50000
            $whiteX = ConvertTo-X265DisplayCoordinate ([string](Get-ObjectField $entry "white_point_x" "")) 50000
            $whiteY = ConvertTo-X265DisplayCoordinate ([string](Get-ObjectField $entry "white_point_y" "")) 50000
            $maxLum = ConvertTo-X265DisplayCoordinate ([string](Get-ObjectField $entry "max_luminance" "")) 10000
            $minLum = ConvertTo-X265DisplayCoordinate ([string](Get-ObjectField $entry "min_luminance" "")) 10000
            if (@($greenX,$greenY,$blueX,$blueY,$redX,$redY,$whiteX,$whiteY,$maxLum,$minLum) -notcontains $null) {
                $summary.HasMastering = $true
                $summary.MasterDisplay = "G($greenX,$greenY)B($blueX,$blueY)R($redX,$redY)WP($whiteX,$whiteY)L($maxLum,$minLum)"
            }
        } elseif ($type -match "(?i)^Content light level metadata") {
            $maxContent = Get-ObjectField $entry "max_content"
            $maxAverage = Get-ObjectField $entry "max_average"
            if ($null -ne $maxContent -and $null -ne $maxAverage) {
                $summary.HasContentLight = $true
                $summary.MaxCll = "$([int]$maxContent),$([int]$maxAverage)"
            }
        } elseif ($type -match "(?i)DOVI|Dolby Vision") {
            $summary.HasDolbyVision = $true
        }
    }
    return $summary
}


function Get-HdrSideData([string]$Path) {
    # HDR10 mastering/CLL live in the HEVC SEI, and ffprobe only surfaces them on *frames*
    # (stream-level side_data_list is empty for HEVC-in-MP4), so one frame has to be decoded.
    # Only called for files already classified as HDR10 candidates; failure returns $null and the
    # caller keeps the tags but skips master-display/max-cll instead of failing the file.
    $probeArgs = @("-v","error","-select_streams","v:0","-show_frames","-read_intervals","%+#1","-show_entries","frame=side_data_list","-of","json",$Path)
    try {
        $result = Invoke-LoggedNative $script:FFprobe $probeArgs $script:LogFile -TimeoutSeconds $script:ProbeTimeoutSeconds
    } catch {
        Write-SwallowedException "hdr-side-data" $_.Exception.Message
        return $null
    }
    if ($result.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($result.Output)) { return $null }
    try {
        $parsed = $result.Output | ConvertFrom-Json
    } catch {
        return $null
    }
    $frames = @(Get-ObjectField $parsed "frames" @())
    if ($frames.Count -eq 0) { return $null }
    return Get-HdrSideDataSummary (Get-ObjectField $frames[0] "side_data_list" @())
}


# 0 = 还没试过，1 = 可用，-1 = 编译失败（失败必须记住：否则每个文件、每次 Get-FileSha256 都会
# 重跑一遍 Add-Type，在"编译器被策略禁掉"的机器上等于每个文件多花一次全量编译的时间）。
$script:HashProviderState = 0

function Initialize-HashProvider {
    # 源哈希必须在后台线程上跑（编码前开始、与 ffmpeg 重叠），而 PowerShell 的脚本块不能在没有
    # runspace 的线程池线程上执行，所以哈希实现放在这里编译一次，同步与异步共用同一份代码。
    if ($script:HashProviderState -ne 0) { return ($script:HashProviderState -gt 0) }
    if ("FbeNative.Hash" -as [type]) { $script:HashProviderState = 1; return $true }
    try {
        Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Security.Cryptography;
using System.Threading.Tasks;

namespace FbeNative {
    public static class Hash {
        // Streamed in 4 MB blocks: a multi-GB source must not be pulled into memory whole.
        public static string Sha256File(string path) {
            using (var sha = IncrementalHash.CreateHash(HashAlgorithmName.SHA256))
            using (var stream = File.OpenRead(path)) {
                var buffer = new byte[4 * 1024 * 1024];
                int read;
                while ((read = stream.Read(buffer, 0, buffer.Length)) > 0) {
                    sha.AppendData(buffer, 0, read);
                }
                return BitConverter.ToString(sha.GetHashAndReset()).Replace("-", "");
            }
        }

        public static Task<string> Sha256FileAsync(string path) {
            return Task.Run(() => Sha256File(path));
        }
    }
}
'@
        $script:HashProviderState = 1
        return $true
    } catch {
        Write-SwallowedException "hash-provider" $_.Exception.Message
        $script:HashProviderState = -1
        return $false
    }
}


function Get-FileSha256([string]$Path) {
    # 后台哈希不可用（Add-Type 被禁、没有编译器）时退回纯 PowerShell 实现：同步路径必须一直可用，
    # 否则 Start-SourceHashAsync 返回 $null 之后，Complete-SourceHashAsync 的"退回同步"会把整个文件判失败。
    if (Initialize-HashProvider) { return [FbeNative.Hash]::Sha256File($Path) }
    $sha = [Security.Cryptography.SHA256]::Create()
    $stream = $null
    try {
        $stream = [IO.File]::OpenRead($Path)
        $buffer = New-Object byte[] (4MB)
        while ($true) {
            $read = $stream.Read($buffer, 0, $buffer.Length)
            if ($read -le 0) { break }
            [void]$sha.TransformBlock($buffer, 0, $read, $null, 0)
        }
        [void]$sha.TransformFinalBlock([byte[]]::new(0), 0, 0)
        return ([BitConverter]::ToString($sha.Hash)).Replace("-","")
    } finally {
        if ($stream) { $stream.Dispose() }
        $sha.Dispose()
    }
}


function Start-SourceHashAsync([string]$Path) {
    # 返回 $null 表示后台哈希不可用，调用方在 join 处退回同步计算，语义不变。
    # 续跑判定已经为这份源算过指纹时直接复用：同一份源再全量读一遍纯属浪费，4 GB 要数秒、
    # 机械盘上的大归档要几分钟，而编码已经等着发布（V3.29.7 前这里会重复哈希）。
    $cached = Get-CachedSourceFingerprint $Path
    if ($null -ne $cached) { return [Threading.Tasks.Task]::FromResult($cached) }
    if (-not (Initialize-HashProvider)) { return $null }
    try { return [FbeNative.Hash]::Sha256FileAsync($Path) }
    catch { Write-SwallowedException "start-source-hash" $_.Exception.Message; return $null }
}

function Get-SourceFingerprintKey([IO.FileInfo]$File) {
    # 缓存键 = 路径 + 大小 + 修改时间：源被改写时键就变了，不会拿旧哈希冒充新内容。
    $File.Refresh()
    return ("{0}|{1}|{2}" -f $File.FullName, $File.Length, $File.LastWriteTimeUtc.Ticks)
}

function Get-CachedSourceFingerprint([string]$Path) {
    # 只读缓存、不算：调用方要的是"已经算过的值"，没算过返回 $null 由它自己决定怎么算。
    try {
        $file = [IO.FileInfo]::new($Path)
        if (-not $file.Exists) { return $null }
        $key = Get-SourceFingerprintKey $file
        if ($script:SourceFingerprintCache.ContainsKey($key)) { return $script:SourceFingerprintCache[$key] }
    } catch { Write-SwallowedException "source-fingerprint-cache-lookup" $_.Exception.Message }
    return $null
}


function Complete-SourceHashAsync($Task, [string]$Path) {
    if ($null -eq $Task) { return (Get-FileSha256 $Path) }
    return $Task.GetAwaiter().GetResult()
}

$script:SourceFingerprintCache = @{}

function Get-SourceFingerprint([IO.FileInfo]$File) {
    # One hash per (file, size, ticks) per run: the resume check and the pre-publish re-check both
    # ask for the same answer, and a 4 GB source must not be read twice. Keying on size + ticks
    # means a file modified underneath us is re-hashed instead of serving a stale value.
    $key = Get-SourceFingerprintKey $File
    if ($script:SourceFingerprintCache.ContainsKey($key)) { return $script:SourceFingerprintCache[$key] }
    $hash = Get-FileSha256 $File.FullName
    $script:SourceFingerprintCache[$key] = $hash
    return $hash
}


function Get-EncoderParamSignature(
    [string]$EncoderName, [int]$Pools, [int]$FrameThreads, [int]$Crf, [string]$ProfileName,
    [string]$AmfRateControl = "cqp", [bool]$AmfVbaq = $false, [bool]$AmfPreAnalysis = $false,
    [string]$AmfQuality = "balanced", [int]$AmfQpI = 24, [int]$AmfQpP = 26
) {
    # Fingerprint every parameter that changes encoded pixels/bitstream. auto stores one policy
    # signature so a given source can resume deterministically even when its actual codec is chosen
    # per-file (AMF for supported 8-bit, x265 for 10-bit / AMF fallback).
    $x265Signature = "x265|pools=$Pools|frame-threads=$FrameThreads|" + [string]$script:Profiles[$ProfileName].X265
    if ($EncoderName -eq "x265") { return $x265Signature }
    $amfParts = @("amf-hevc", "quality=$AmfQuality", "rc=$AmfRateControl")
    if ($AmfRateControl -eq "qvbr") { $amfParts += "qvbr_level=$Crf" } else { $amfParts += "qp_i=$AmfQpI"; $amfParts += "qp_p=$AmfQpP" }
    if ($AmfVbaq) { $amfParts += "vbaq=1" }
    if ($AmfPreAnalysis) { $amfParts += "pa=1" }
    $amfSignature = $amfParts -join "|"
    if ($EncoderName -eq "amf-hevc") { return $amfSignature }
    return "auto|$amfSignature|fallback=$x265Signature"
}


function Get-SafeSum {
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]]$Items,
        [Parameter(Mandatory=$true)]
        [string]$Property
    )
    # Measure-Object -Sum does not expose Sum consistently for an empty pipeline under
    # StrictMode Latest. Explicit aggregation keeps empty/all-skipped batches valid.
    [double]$sum = 0.0
    foreach ($item in $Items) {
        if ($null -eq $item) { continue }
        $value = Get-ObjectField $item $Property $null
        if ($null -eq $value -or [string]::IsNullOrWhiteSpace([string]$value)) { continue }
        $number = 0.0
        if ([double]::TryParse([string]$value, [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$number)) {
            $sum += $number
        }
    }
    return $sum
}


function Get-VerifiedSavings([double]$SourceBytes, [double]$OutputBytes) {
    # Both literals must be double (0.0, not 0). PowerShell binds [math]::Max(0, <double>) to the
    # Int32 overload, so once a batch's verified savings exceed 2 GiB - measured at 2,928,952,063
    # bytes on a 3.4 GB -> 606 MB file - the summary line throws "Value was either too large or too
    # small for an Int32" *after* every file has already been encoded and published. A double
    # literal keeps the double overload, and a batch that grew still clamps to 0.
    return [math]::Max([double]0.0, $SourceBytes - $OutputBytes)
}


function Format-ByteSize([double]$Bytes) {
    if ($Bytes -lt 0) { return "-$((Format-ByteSize ([math]::Abs($Bytes))))" }
    if ($Bytes -ge 1TB) { return ("{0:N2} TB" -f ($Bytes / 1TB)) }
    if ($Bytes -ge 1GB) { return ("{0:N2} GB" -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ("{0:N2} MB" -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ("{0:N2} KB" -f ($Bytes / 1KB)) }
    return ("{0:N0} B" -f $Bytes)
}


function Get-FallbackAudioBitrate([int]$Channels) {
    # AAC-LC fallback bitrate by channel count. The previous 256k/320k split wasted bits on
    # mono/stereo and under-served 7.1; 128k/192k/256k/320k/448k tracks typical transparency.
    if ($Channels -le 1) { return "128k" }
    if ($Channels -eq 2) { return "192k" }
    if ($Channels -le 4) { return "256k" }
    if ($Channels -le 6) { return "320k" }
    return "448k"
}


function Convert-ToInvariantDouble($Value, [double]$Default = 0.0) {
    if ($null -eq $Value) { return $Default }
    $parsed = 0.0
    if ([double]::TryParse([string]$Value, [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)) { return $parsed }
    return $Default
}


function Get-ResolutionClass([int]$Width, [int]$Height) {
    # Use both long and short edges so anamorphic 1440x1080 is not mislabeled as 720p.
    $longEdge = [math]::Max($Width, $Height)
    $shortEdge = [math]::Min($Width, $Height)
    if ($longEdge -ge 3840 -or $shortEdge -ge 2160) { return "UHD_4K_PLUS_CLASS" }
    if ($longEdge -ge 2560 -or $shortEdge -ge 1440) { return "QHD_1440P_CLASS" }
    if ($longEdge -ge 1920 -or $shortEdge -ge 1080) { return "FHD_1080P_CLASS" }
    if ($longEdge -ge 1280 -or $shortEdge -ge 720) { return "HD_720P_CLASS" }
    return "SD_BELOW_720P"
}


function Get-DisplayGeometry($VideoStream) {
    # Shared by the encode path and the late classification of skip rows (untracked/legacy/
    # invalid/locked outputs return before the source is probed). FFmpeg autorotates 90/270
    # degree sources, so coded axes are swapped and SAR inverted before display aspect is
    # computed; anamorphic 1440x1080 with SAR 4:3 is reported as a 1920x1080 display frame.
    $codedWidth = [int](Get-ObjectField $VideoStream "width" 0)
    $codedHeight = [int](Get-ObjectField $VideoStream "height" 0)
    $rotation = 0.0
    foreach ($sideData in @(Get-ObjectField $VideoStream "side_data_list" @())) {
        $sideRotation = Get-ObjectField $sideData "rotation"
        if ($null -ne $sideRotation) {
            [void][double]::TryParse([string]$sideRotation, [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$rotation)
        }
    }
    $rotateTag = Get-ObjectField (Get-ObjectField $VideoStream "tags") "rotate"
    if ($rotation -eq 0 -and $null -ne $rotateTag) {
        [void][double]::TryParse([string]$rotateTag, [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$rotation)
    }
    $rotationNorm = ([math]::Abs($rotation) % 360)
    $swapsAxes = ([math]::Abs($rotationNorm - 90) -lt 1) -or ([math]::Abs($rotationNorm - 270) -lt 1)
    $displayWidth = if ($swapsAxes) { $codedHeight } else { $codedWidth }
    $displayHeight = if ($swapsAxes) { $codedWidth } else { $codedHeight }
    $sar = 1.0
    $sampleAspectRatio = [string](Get-ObjectField $VideoStream "sample_aspect_ratio" "1:1")
    if ($sampleAspectRatio -match '^(\d+):(\d+)$') {
        $sarNum = [double]$Matches[1]; $sarDen = [double]$Matches[2]
        if ($sarDen -gt 0) { $sar = $sarNum / $sarDen }
    }
    $displaySar = if ($swapsAxes) { if ($sar -gt 0) { 1.0 / $sar } else { 1.0 } } else { $sar }
    $displayAspect = if ($displayHeight -gt 0) { ($displayWidth * $displaySar) / $displayHeight } else { 1.0 }
    if ($displayHeight -gt 0 -and $displayAspect -gt 0) {
        $displayWidth = [int][math]::Round($displayHeight * $displayAspect, [MidpointRounding]::AwayFromZero)
    }
    return [pscustomobject]@{
        Width = $codedWidth
        Height = $codedHeight
        Rotation = $rotation
        Sar = $sar
        DisplaySar = $displaySar
        DisplayWidth = $displayWidth
        DisplayHeight = $displayHeight
        DisplayAspect = $displayAspect
        ResolutionClass = (Get-ResolutionClass $displayWidth $displayHeight)
    }
}


# ---------------------------------------------------------------- V3.24.0 视频封面
# 一条封面就是 codec_type=video、disposition.attached_pic=1 的流，所以写入封面之后任何
# "取第一条视频流"都会取到 mjpeg。下面三个函数是唯一的取流入口：不允许任何模块自己再写
# Where-Object codec_type -eq "video" | Select-Object -First 1。

function Get-PrimaryVideoStreams($Streams) {
    # 调用方一律用 @(Get-PrimaryVideoStreams $streams)：单个元素会被 PowerShell 展开。
    $primary = @()
    foreach ($stream in @($Streams)) {
        if ([string](Get-ObjectField $stream "codec_type" "") -ne "video") { continue }
        if ([int](Get-ObjectField (Get-ObjectField $stream "disposition") "attached_pic" 0) -eq 1) { continue }
        $primary += $stream
    }
    return $primary
}


function Get-PrimaryVideoStream($Streams) {
    # 取第一条主视频流；没有则返回 $null（源只有一个封面图时就是这种情况）。
    $primary = @(Get-PrimaryVideoStreams $Streams)
    if ($primary.Count -eq 0) { return $null }
    return $primary[0]
}


function Get-CoverStream($Streams) {
    # 第一条 attached_pic 流。多张封面时取第一条，顺序由容器决定，调用方只当"有/没有"用。
    foreach ($stream in @($Streams)) {
        if ([string](Get-ObjectField $stream "codec_type" "") -ne "video") { continue }
        if ([int](Get-ObjectField (Get-ObjectField $stream "disposition") "attached_pic" 0) -eq 1) { return $stream }
    }
    return $null
}


function Get-EvenEdge([double]$Value) {
    # 偶数边：mjpeg 与多数缩略图消费方对奇数尺寸的色度取样不友好。
    $rounded = [int][math]::Round($Value, [MidpointRounding]::AwayFromZero)
    if ($rounded -lt 2) { return 2 }
    if ($rounded % 2 -ne 0) { return $rounded + 1 }
    return $rounded
}


function Get-ThumbnailTargetSize($Geometry, [int]$MaxEdge) {
    # 长边上限，不是宽度上限：竖屏 1080x1920 的正确封面是 360x640，而不是 640x1138。
    # 不主动放大：源显示尺寸比上限小就保持原样，免得把 320x180 的源糊成 640x360。
    $displayWidth = [int](Get-ObjectField $Geometry "DisplayWidth" 0)
    $displayHeight = [int](Get-ObjectField $Geometry "DisplayHeight" 0)
    $aspect = [double](Get-ObjectField $Geometry "DisplayAspect" 0.0)
    if ($displayWidth -le 0 -or $displayHeight -le 0) {
        $displayWidth = [math]::Max(2, [int](Get-ObjectField $Geometry "Width" 16))
        $displayHeight = [math]::Max(2, [int](Get-ObjectField $Geometry "Height" 9))
        $aspect = $displayWidth / [double]$displayHeight
    }
    if ($aspect -le 0) { $aspect = $displayWidth / [double]$displayHeight }
    if ($aspect -ge 1.0) {
        $width = [math]::Min([double]$MaxEdge, [double]$displayWidth)
        $height = $width / $aspect
    } else {
        $height = [math]::Min([double]$MaxEdge, [double]$displayHeight)
        $width = $height * $aspect
    }
    return [pscustomobject]@{
        Width = (Get-EvenEdge $width)
        Height = (Get-EvenEdge $height)
        Aspect = [double]$aspect
    }
}


function Get-CoverSeekSeconds([double]$Duration, [int]$Percent) {
    # 0% 与 95% 都允许，但总时长未知（探测失败/容器无时长）时只能取首帧。
    if ($Duration -le 0) { return 0.0 }
    $clamped = [math]::Max(0, [math]::Min(95, $Percent))
    return [math]::Round($Duration * ($clamped / 100.0), 3)
}


function Test-CoverHdrSource($VideoStream) {
    # PQ / HLG 直接出图是一张灰片：必须先线性化，再 tonemap 回 bt709。
    $transfer = [string](Get-ObjectField $VideoStream "color_transfer" "")
    return ($transfer -eq "smpte2084" -or $transfer -eq "arib-std-b67")
}


function Get-ThumbnailParamSignature([string]$Mode, [int]$Percent, [int]$MaxEdge, [int]$Quality) {
    # 只描述封面本身的参数，只进 thumbnailParamHash，绝不进 encoderParamHash：复用判定对
    # encoderParamHash 是等值比较，把封面参数并进去等于让所有旧清单失效、整库重压。
    if ($Mode -eq "none") { return "none" }
    $parts = @($Mode)
    # source 模式不看取帧位置，把它写进指纹只会让"改了一个没用的参数"冒出新指纹。
    if ($Mode -in @("auto","frame")) { $parts += "percent=$Percent" }
    $parts += "maxEdge=$MaxEdge"
    $parts += "q=$Quality"
    return ($parts -join "|")
}


function Export-SourceCover($Path, $CoverStream, [string]$OutJpg, [int]$MaxEdge, [int]$Quality, [string]$LogPath = "") {
    # 源封面不一定是 JPEG：MP4 里 PNG 也能当 attached_pic，而 -c copy 只搬码流、不会转码。
    # 所以统一出口格式：能直通就直通（mjpeg + SAR 1:1 + 无旋转 + 未超长边），否则解码重编 mjpeg。
    # 失败返回 $null，由调用方决定回退（auto 取帧）还是跳过（source 不生成）。
    if ($null -eq $CoverStream) { return $null }
    # 全局流索引，不是视频序号：音轨排在前面时 0:v:1 会指到别的流上。
    $streamIndex = [int](Get-ObjectField $CoverStream "index" -1)
    if ($streamIndex -lt 0) { return $null }
    $geometry = Get-DisplayGeometry $CoverStream
    $codec = [string](Get-ObjectField $CoverStream "codec_name" "")
    $longEdge = [math]::Max($geometry.Width, $geometry.Height)
    $rotationFlat = [math]::Abs([double]$geometry.Rotation) -lt 1
    $sarFlat = [math]::Abs([double]$geometry.Sar - 1.0) -lt 0.001
    $canCopy = ($codec -eq "mjpeg") -and ($longEdge -gt 0) -and ($longEdge -le $MaxEdge) -and $rotationFlat -and $sarFlat
    # 封面单步上限 10 秒（不是探测超时）：三档重试会把一次挂起放大三倍。
    # 单元测试只 dot-source 单个函数、不执行脚本头部，所以带回退值。
    $timeout = 10
    $opTimeoutVar = Get-Variable -Name ThumbnailOpTimeoutSeconds -Scope Script -ErrorAction SilentlyContinue
    if ($null -ne $opTimeoutVar -and [int]$opTimeoutVar.Value -gt 0) { $timeout = [int]$opTimeoutVar.Value }
    if ($canCopy) {
        $copyArgs = @("-hide_banner","-nostdin","-y","-v","error","-i",$Path,"-map",("0:{0}" -f $streamIndex),"-c","copy",$OutJpg)
        $copy = Invoke-LoggedNative $script:FFmpeg $copyArgs $LogPath -TimeoutSeconds $timeout
        if (-not $copy.TimedOut -and $copy.ExitCode -eq 0 -and (Test-Path -LiteralPath $OutJpg -PathType Leaf)) {
            $copyBytes = (Get-Item -LiteralPath $OutJpg).Length
            if ($copyBytes -gt 0 -and $copyBytes -le $script:ThumbnailHardMaxBytes) {
                return [pscustomobject]@{ Path = $OutJpg; Bytes = [long]$copyBytes; SourceCodec = $codec; Normalized = $false }
            }
            # "长边合规"不等于"体积合规"：q1 的大图直通后仍会超过 512 KB 硬上限，三档重试只会
            # 反复复制同一张，最后稳定没有封面。降到重编分支去缩放/降质。
            try { Remove-Item -LiteralPath $OutJpg -Force } catch { Write-SwallowedException "delete-oversize-copy" $_.Exception.Message }
        }
    }
    $target = Get-ThumbnailTargetSize $geometry $MaxEdge
    $arguments = @(
        "-hide_banner","-nostdin","-y","-v","error",
        "-i",$Path,
        "-map",("0:{0}" -f $streamIndex),
        "-frames:v","1",
        "-vf",("scale={0}:{1}:flags=lanczos,setsar=1" -f $target.Width, $target.Height),
        "-c:v","mjpeg",
        "-q:v",[string]$Quality,
        $OutJpg
    )
    $result = Invoke-LoggedNative $script:FFmpeg $arguments $LogPath -TimeoutSeconds $timeout
    if ($result.TimedOut -or $result.ExitCode -ne 0) { return $null }
    if (-not (Test-Path -LiteralPath $OutJpg -PathType Leaf)) { return $null }
    $bytes = (Get-Item -LiteralPath $OutJpg).Length
    if ($bytes -le 0) { return $null }
    return [pscustomobject]@{
        Path = $OutJpg
        Bytes = [long]$bytes
        SourceCodec = $codec
        Normalized = $true
    }
}


function New-ThumbnailImage([string]$Path, [double]$Duration, [int]$Percent, [string]$OutJpg, [int]$MaxEdge, [int]$Quality, $VideoStream, [int]$VideoOrdinal = 0, [string]$LogPath = "") {
    # -ss 在 -i 之前：只解到目标点，不用扫全片。$VideoOrdinal 是"第几条视频流"，不是全局 index；
    # 编码前源里还没有封面，主视频恒为 0，保留参数是为了让调用方永远只交出一种序号。
    $geometry = Get-DisplayGeometry $VideoStream
    $target = Get-ThumbnailTargetSize $geometry $MaxEdge
    $seek = Get-CoverSeekSeconds $Duration $Percent
    $seekText = $seek.ToString("0.###", [Globalization.CultureInfo]::InvariantCulture)
    $filters = @()
    if (Test-CoverHdrSource $VideoStream) {
        $filters += "zscale=t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,format=yuv420p"
    }
    $filters += ("scale={0}:{1}:flags=lanczos" -f $target.Width, $target.Height)
    $filters += "setsar=1"
    $arguments = @(
        "-hide_banner","-nostdin","-y","-v","error",
        "-ss",$seekText,
        "-i",$Path,
        "-map",("0:v:{0}" -f $VideoOrdinal),
        "-frames:v","1",
        "-vf",($filters -join ","),
        "-c:v","mjpeg",
        "-q:v",[string]$Quality,
        $OutJpg
    )
    # 封面单步上限 10 秒：长时间挂起只说明这张图/这一帧有问题，重试不会变快。
    # 单元测试只 dot-source 单个函数、不执行脚本头部，所以带回退值。
    $timeout = 10
    $opTimeoutVar = Get-Variable -Name ThumbnailOpTimeoutSeconds -Scope Script -ErrorAction SilentlyContinue
    if ($null -ne $opTimeoutVar -and [int]$opTimeoutVar.Value -gt 0) { $timeout = [int]$opTimeoutVar.Value }
    $result = Invoke-LoggedNative $script:FFmpeg $arguments $LogPath -TimeoutSeconds $timeout
    if ($result.TimedOut -or $result.ExitCode -ne 0) { return $null }
    if (-not (Test-Path -LiteralPath $OutJpg -PathType Leaf)) { return $null }
    $bytes = (Get-Item -LiteralPath $OutJpg).Length
    if ($bytes -le 0) { return $null }
    return [pscustomobject]@{
        Path = $OutJpg
        Bytes = [long]$bytes
        Width = $target.Width
        Height = $target.Height
        SeekSeconds = $seek
    }
}


function Test-ThumbnailImage([string]$Path, [int]$MaxEdge, [string]$LogPath = "", [double]$ExpectedAspect = 0.0, [bool]$RequireAspectMatch = $false) {
    # 只看"文件存在、大小、尺寸"不够：主视频验证通过而封面是坏图，正是这条路最容易漏的失败，
    # 所以这里必须真解码一帧。宽高比只对 frame 来源有意义 —— 源封面可能是方图海报。
    $failed = {
        param([string]$Reason)
        [pscustomobject]@{ Ok = $false; Reason = $Reason; Width = 0; Height = 0; Bytes = 0; Codec = "" }
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return (& $failed "MISSING") }
    $bytes = (Get-Item -LiteralPath $Path).Length
    if ($bytes -le 0) { return (& $failed "EMPTY") }
    if ($bytes -gt $script:ThumbnailHardMaxBytes) { return (& $failed "TOO_LARGE") }
    $probe = $null
    try { $probe = Get-Probe $Path } catch { return (& $failed "UNREADABLE") }
    $stream = @(Get-ObjectField $probe "streams" @()) | Select-Object -First 1
    if ($null -eq $stream) { return (& $failed "NO_STREAM") }
    $codec = [string](Get-ObjectField $stream "codec_name" "")
    if ($codec -ne "mjpeg") { return (& $failed ("CODEC_" + $codec)) }
    $width = [int](Get-ObjectField $stream "width" 0)
    $height = [int](Get-ObjectField $stream "height" 0)
    if ($width -le 0 -or $height -le 0) { return (& $failed "NO_DIMENSIONS") }
    if ([math]::Max($width, $height) -gt ($MaxEdge + 2)) { return (& $failed "EDGE_TOO_LONG") }
    if ($RequireAspectMatch -and $ExpectedAspect -gt 0) {
        $actualAspect = $width / [double]$height
        if ([math]::Abs($actualAspect - $ExpectedAspect) / $ExpectedAspect -gt 0.02) { return (& $failed "ASPECT_MISMATCH") }
    }
    # 封面单步上限 10 秒：长时间挂起只说明这张图/这一帧有问题，重试不会变快。
    # 单元测试只 dot-source 单个函数、不执行脚本头部，所以带回退值。
    $timeout = 10
    $opTimeoutVar = Get-Variable -Name ThumbnailOpTimeoutSeconds -Scope Script -ErrorAction SilentlyContinue
    if ($null -ne $opTimeoutVar -and [int]$opTimeoutVar.Value -gt 0) { $timeout = [int]$opTimeoutVar.Value }
    $decode = Invoke-LoggedNative $script:FFmpeg @("-nostdin","-v","error","-xerror","-i",$Path,"-frames:v","1","-f","null","NUL") $LogPath -TimeoutSeconds $timeout
    if ($decode.TimedOut -or $decode.ExitCode -ne 0) { return (& $failed "DECODE_FAILED") }
    return [pscustomobject]@{ Ok = $true; Reason = "OK"; Width = $width; Height = $height; Bytes = [long]$bytes; Codec = $codec }
}


function Convert-Fraction([string]$Value) {
    if ([string]::IsNullOrWhiteSpace($Value) -or $Value -eq "0/0") { return 0.0 }
    if ($Value -match '^([0-9.]+)/([0-9.]+)$') {
        $n = [double]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture)
        $d = [double]::Parse($Matches[2], [Globalization.CultureInfo]::InvariantCulture)
        if ($d -ne 0) { return ($n / $d) }
    }
    $v = 0.0
    [void][double]::TryParse($Value, [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$v)
    return $v
}


function Is-UnderPath([string]$Path, [string]$Parent) {
    $p = Normalize-FullPath $Path
    $r = Normalize-FullPath $Parent
    $prefix = if ($r.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $r } else { $r + [IO.Path]::DirectorySeparatorChar }
    return $p.Equals($r, [StringComparison]::OrdinalIgnoreCase) -or
        $p.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
}


function Get-VideoNameInfo([string]$Name) {
    # Windows treats only ASCII "." as the extension separator. Chinese IME commonly produces
    # full-width punctuation instead (for example "视频。mp4"), and users also type spaces or
    # ASCII punctuation before mp4, all of which leave FileInfo.Extension empty even though
    # the file is a normal MP4. Recognise the same video suffixes when they follow any
    # non-alphanumeric separator, and strip that separator from the output base.
    $extensions = $script:VideoExtensions
    foreach ($ext in $extensions) {
        if ($Name.EndsWith($ext, [StringComparison]::OrdinalIgnoreCase)) {
            return [pscustomobject]@{
                Base = $Name.Substring(0, $Name.Length - $ext.Length)
                Extension = $ext.Substring(1).ToLowerInvariant()
                Ambiguous = ($script:AmbiguousExtensions -contains $ext.Substring(1).ToLowerInvariant())
            }
        }
    }
    foreach ($ext in $extensions) {
        $token = $ext.Substring(1)
        if (-not $Name.EndsWith($token, [StringComparison]::OrdinalIgnoreCase)) { continue }
        $prefix = $Name.Substring(0, $Name.Length - $token.Length)
        if ($prefix.Length -lt 2) { continue }
        $separator = $prefix[$prefix.Length - 1]
        if ([char]::IsLetterOrDigit($separator)) { continue }
        return [pscustomobject]@{
            Base = $prefix.Substring(0, $prefix.Length - 1)
            Extension = $token.ToLowerInvariant()
            Ambiguous = ($script:AmbiguousExtensions -contains $token.ToLowerInvariant())
        }
    }
    return $null
}


function Get-EncoderFallbackVerdict([string]$StderrTail) {
    # The AMF→x265 retry only makes sense when AMF is what failed. A batch killed by a full disk, a
    # denied write or an unreadable source would otherwise spend the same wall clock again in x265
    # (a one-hour film is ~3 h at slow) and fail identically at the end. Pure, so the rule is testable
    # without an actual AMF failure: the caller uses Class/Why in the log line.
    $text = [string]$StderrTail
    if ([string]::IsNullOrWhiteSpace($text)) {
        return @{ Allowed = $true; Class = "unknown"; Why = "没有 stderr 信息，按编码器失败处理" }
    }
    $rules = @(
        @{ Class = "io"; Regex = '(?i)no space left|disk (is )?full|permission denied|access is denied|read-only file system|error opening output|cannot open output' },
        @{ Class = "source"; Regex = '(?i)invalid data found when processing input|moov atom not found|error while decoding|error opening input|no such file or directory|could not find codec parameters|truncated|partial file' }
    )
    foreach ($rule in $rules) {
        $hit = [regex]::Match($text, $rule.Regex)
        if ($hit.Success) { return @{ Allowed = $false; Class = $rule.Class; Why = $hit.Value } }
    }
    return @{ Allowed = $true; Class = "encoder"; Why = "未匹配到 IO/源文件错误特征" }
}


function Get-VideoFiles([string]$Path, [bool]$Recurse, [bool]$IsDirectory) {
    # An explicitly named file is always processed: -ExcludeAmbiguousExtensions is a scanning
    # filter for directory trees, not a veto on what the caller just pointed at.
    if (-not $IsDirectory) { return ,(Get-Item -LiteralPath $Path) }
    $items = New-Object System.Collections.Generic.List[object]
    $ambiguous = New-Object System.Collections.Generic.List[object]
    $ownProducts = New-Object System.Collections.Generic.List[object]
    foreach ($item in (Get-ChildItem -LiteralPath $Path -File -Recurse:$Recurse)) {
        $nameInfo = Get-VideoNameInfo $item.Name
        if ($null -eq $nameInfo) { continue }
        if ($ExcludeAmbiguousExtensions -and $nameInfo.Ambiguous) { $ambiguous.Add($item); continue }
        if (-not $script:SourceOutputMode -and (Is-UnderPath $item.FullName $script:OutputRoot)) { $ownProducts.Add($item); continue }
        if ($script:SourceOutputMode) {
            # Products and leftovers of this kit only ever sit beside the sources in source-output mode.
            # The filter is scoped to that mode: in external mode a user file that happens to be named
            # "xxx.partial.mp4" is a normal source and must not disappear from the scan without a word.
            if ($item.Name -match '(?i)\.partial(?:\.retry\d+)?\.mp4(?:\.estimate\.mp4)?$') { $ownProducts.Add($item); continue }
            if (Test-Path -LiteralPath ($item.FullName + ".ffmpeg-batch.json")) { $ownProducts.Add($item); continue }
            # V3.29.14：清单集中存放时，靠"产物旁边有没有 sidecar"认不出自己的产物了。
            # 产物自己就是清单的命名键（清单名 = 产物路径哈希），直接按这个文件算回去。
            if (-not [string]::IsNullOrWhiteSpace($script:ManifestRoot) -and
                (Test-Path -LiteralPath (Get-ManifestFilePath $item.FullName))) {
                $ownProducts.Add($item); continue
            }
            if (-not $IncludeHevcNamedSources -and $item.Name -match '(?i)\.hevc\.mp4$') { $ownProducts.Add($item); continue }
        }
        $items.Add($item)
    }
    if ($ownProducts.Count -gt 0) {
        # Previously silent. A source tree that suddenly scans "0 files" needs an explanation in the
        # log, not just an empty batch.
        $sample = (@($ownProducts | Select-Object -First 5 | ForEach-Object { $_.Name }) -join "、")
        Write-Log "已排除 $($ownProducts.Count) 个本工具产物或残留文件（sidecar 登记的 *.hevc.mp4、partial/estimate 临时文件、输出目录内的文件），不会当作源重复编码：$sample$(if ($ownProducts.Count -gt 5) { ' …' } else { '' })" "INFO" "own-products-excluded" @{ count=$ownProducts.Count; sample=$sample; sourceOutputMode=[bool]$script:SourceOutputMode } -Key -Tone note
    }
    if ($ambiguous.Count -gt 0) {
        $sample = (@($ambiguous | Select-Object -First 10 | ForEach-Object { $_.FullName }) -join "；")
        Write-Log "按 -ExcludeAmbiguousExtensions 跳过 $($ambiguous.Count) 个歧义扩展名文件（ts/mts/mpe，可能是 TypeScript 源码或 MPEG-TS）：$sample$(if ($ambiguous.Count -gt 10) { ' …' } else { '' })" "WARN" "ambiguous-extensions-excluded" @{ count=$ambiguous.Count; extensions="ts,mts,mpe"; sample=$sample }
    }
    return $items
}


function Get-RelativeFilePath([System.IO.FileInfo]$File) {
    $prefix = $script:InputRoot.TrimEnd('\','/') + [IO.Path]::DirectorySeparatorChar
    if ($File.FullName.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
        return $File.FullName.Substring($prefix.Length)
    }
    return $File.Name
}


function Get-ManifestFilePath([string]$Dest) {
    # V3.29.14：清单落点的唯一出口。默认仍是 <产物>.ffmpeg-batch.json（历史行为）；
    # 指定 -ManifestDirectory 时集中存放，文件名用"产物名 + 产物绝对路径哈希"，
    # 这样同一产物在下一次运行（甚至换了 job 目录）仍能按路径算回同一个清单。
    # V3.29.53：命名规则收进 lib\Fbe.Common.ps1（三引擎共用，含长名截断）。
    if ([string]::IsNullOrWhiteSpace($script:ManifestRoot)) { return ($Dest + ".ffmpeg-batch.json") }
    return (Get-CentralManifestFilePath $script:ManifestRoot $Dest ".ffmpeg-batch.json")
}

function Get-ExistingManifestPath([string]$Dest, [string]$CanonicalPath) {
    # V3.29.16：读清单时的落点回退。集中目录里找不到，依次看（V3.29.53 起中间多一层）：
    #   1. 主目录里按产物路径算出来的规范位置
    #   2. 历史主目录（<主目录>\.legacy-dirs.txt，由队列按快照重写）
    #   3. 产物旁的 sidecar（历史写法、手工搬回来的归档）
    # 写入口径不变，仍写 Get-ManifestFilePath 算出的规范位置；回退只影响"读"，
    # 避免已有产物被误判成无主而白压一遍。
    # V3.29.59：三层里出现"同一产物、多份副本且互相矛盾"时按未托管处理（§4.5 冲突规则）：
    # 主目录优先；主目录没有时，多份历史副本必须彼此一致才敢用，否则宁可让用户显式覆盖。
    # 返回的路径在 conflict 下等于规范位置（不存在），调用方照旧按"没有清单"走 SKIPPED_UNTRACKED_EXISTING。
    $chain = Get-ManifestChain $script:ManifestRoot $Dest ".ffmpeg-batch.json"
    $script:ManifestChainState = $chain.State
    $script:ManifestChainConflict = $chain.Detail
    if ($chain.State -eq 'conflict') { return $CanonicalPath }
    return $chain.Path
}

function Get-OutputTarget([System.IO.FileInfo]$File) {
    # Single source of truth for "which file does this source produce". The batch-level collision
    # preflight and Invoke-One must derive the destination through this same function: if the two
    # copies of the naming rule drift apart, the preflight silently stops protecting anything.
    $nameInfo = Get-VideoNameInfo $File.Name
    $base = if ($null -ne $nameInfo) { $nameInfo.Base } else { [IO.Path]::GetFileNameWithoutExtension($File.Name) }
    $relative = Get-RelativeFilePath $File
    $relativeDir = Split-Path -Parent $relative
    $destDir = if ($script:SourceOutputMode) { Split-Path -Parent $File.FullName }
        elseif ([string]::IsNullOrWhiteSpace($relativeDir)) { $script:OutputRoot }
        else { Join-Path $script:OutputRoot $relativeDir }
    $sourceExt = if ($null -ne $nameInfo) { $nameInfo.Extension } else { $File.Extension.TrimStart('.').ToLowerInvariant() }
    if ([string]::IsNullOrWhiteSpace($sourceExt)) { $sourceExt = "video" }
    # Source mode uses one stable marker for every container (MP4/MKV/MOV/etc.). This keeps
    # generated HEVC siblings out of a later recursive scan even if the provenance sidecar
    # was interrupted between publishing the media file and writing its manifest.
    $outputBase = if ($script:SourceOutputMode -or $sourceExt -eq "mp4") { $base + ".hevc" } else { $base + "." + $sourceExt }
    $dest = Join-Path $destDir ($outputBase + ".mp4")
    return [pscustomobject]@{
        Base = $base
        RelativePath = $relative
        DestDir = $destDir
        OutputBase = $outputBase
        Dest = $dest
        Temp = (Join-Path $destDir ($outputBase + ".partial.mp4"))
        Manifest = (Get-ManifestFilePath $dest)
    }
}


function Assert-NoOutputCollision {
    param([object[]]$Files)
    # Different sources can map to the same destination: Get-VideoNameInfo drops a non-alphanumeric
    # separator before the extension, so "demo.mp4" and "demo。mp4" (Chinese IME) both become
    # "demo.hevc.mp4". Without this check the second file either fails after the first output exists,
    # or - with -Overwrite - silently replaces it while both rows still report SUCCESS, leaving one
    # output for two "archived" sources. Refuse the whole batch instead of inventing a renaming
    # rule: the output tree must stay a 1:1 mirror of the input tree.
    # Windows paths are case-insensitive, so compare with OrdinalIgnoreCase.
    $seen = [System.Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
    $sourcePaths = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($sourceFile in $Files) { if ($null -ne $sourceFile) { [void]$sourcePaths.Add([IO.Path]::GetFullPath($sourceFile.FullName)) } }
    $collisions = New-Object System.Collections.Generic.List[object]
    foreach ($file in $Files) {
        if ($null -eq $file) { continue }
        $target = Get-OutputTarget $file
        $key = [IO.Path]::GetFullPath($target.Dest)
        if ($script:SourceOutputMode -and $sourcePaths.Contains($key)) {
            $collisions.Add([pscustomobject]@{ Output = $target.Dest; First = $file.FullName; Second = "现有源文件路径，拒绝覆盖" })
            continue
        }
        # V3.29.16：这里以前把"目标已存在但没有本工具清单"也算成碰撞并整批终止。它其实不是碰撞
        # （没有两个源写同一个目标），而是"这一个文件该不该跳过"——Invoke-One 的
        # SKIPPED_UNTRACKED_EXISTING 分支本来就在判这件事，提示语也写着"只删这一个输出文件后重跑"。
        # 整批终止把那条提示变成了死代码：清单集中存放后，换日志目录、清理过 manifests/、把素材挂到
        # 另一台机器重跑，都会让一批已有产物因为找不到清单而整批被拒，一个文件都不编。
        # 现在交给逐文件判定：不给 -Overwrite 走三态保护，给了 -Overwrite 也照样跳过（见 Invoke-One）。
        $first = $null
        if ($seen.TryGetValue($key, [ref]$first)) {
            $collisions.Add([pscustomobject]@{ Output = $target.Dest; First = $first.FullName; Second = $file.FullName })
        } else {
            $seen[$key] = $file
        }
    }
    if ($collisions.Count -eq 0) { return }
    foreach ($collision in $collisions) {
        Write-Log "输出路径冲突：$($collision.First) 与 $($collision.Second) 都会写到 $($collision.Output)" "ERROR" "output-path-collision" @{ output=$collision.Output; firstSource=$collision.First; secondSource=$collision.Second }
    }
    $details = ($collisions | Select-Object -First 10 | ForEach-Object { "$($_.First) / $($_.Second) -> $($_.Output)" }) -join "；"
    throw "发现 $($collisions.Count) 组输出路径冲突，批次在编码前终止（不会自动改名，也不会用 -Overwrite 互相覆盖）：$details。请先重命名其中一个源文件再重跑。"
}


function Get-SizeMB([string]$Path) {
    if (Test-Path -LiteralPath $Path) { return [math]::Round((Get-Item -LiteralPath $Path).Length / 1MB, 2) }
    return 0.0
}


function New-FfmpegArgs {
    # Builds the ffmpeg argument list for one file. Pulled out of Invoke-One so it can be exercised
    # without running ffmpeg: it holds the only decisions about stream mapping, audio/subtitle codec
    # policy, colour tags and the encoder block.
    [CmdletBinding()]
    param(
        [IO.FileInfo]$File,
        $VideoStream,
        $AudioStreams,
        $SubStreams,
        [bool]$NeedScale,
        [string]$ScaleFilter,
        [string]$Encoder,
        [string]$Profile,
        [string]$Preset,
        [int]$CRF,
        [string]$OutputPixelFormat,
        [string]$OutputProfile,
        [int]$X265Pools,
        [int]$X265FrameThreads,
        [int]$DecoderThreads = 0,
        [int]$FilterThreads = 0,
        [string]$AmfRateControl = "cqp",
        [string]$AmfQuality = "balanced",
        [int]$AmfQpI = 24,
        [int]$AmfQpP = 26,
        [bool]$AmfVbaq = $false,
        [bool]$AmfPreAnalysis = $false,
        [string]$DeinterlaceFilter = "",
        [int]$ScaleWidth = 0,
        [int]$ScaleHeight = 0,
        [string]$HdrMasterDisplay = "",
        [string]$HdrMaxCll = "",
        [string]$HardwareDecode = "off",
        [bool]$HardwareScale = $false,
        [string]$Primaries,
        [string]$Transfer,
        [string]$ColorSpace,
        [string]$PixelFormat,
        [int]$ProgressRefreshSeconds,
        [string]$Temp,
        # V3.24.0：规范化后的封面 JPEG。非空时作为第二个输入，并在所有音频/字幕映射之后追加
        # -map 1:0，使它恒为第二条视频流（v:1），主视频恒为 v:0。
        [string]$ThumbCoverPath = ""
    )
    $v = $VideoStream
    $transferTagDropped = $false
    $sourceColorRange = ""
        $ffArgs = New-Object System.Collections.Generic.List[string]
        foreach ($a in @("-hide_banner","-nostdin","-y")) { $ffArgs.Add([string]$a) }
        # -filter_threads is a global option and must be set before the filtergraph is built; it caps
        # the slice threads lanczos scaling may use. -threads before -i caps the decoder. Both default
        # to FFmpeg's own choice (all logical cores), which is why a "pools=8" run still showed 16-core
        # load on 4K HEVC sources: the encoder was bounded, the decode/scale path was not.
        if ($FilterThreads -gt 0) { $ffArgs.Add("-filter_threads"); $ffArgs.Add([string]$FilterThreads) }
        if ($DecoderThreads -gt 0) { $ffArgs.Add("-threads"); $ffArgs.Add([string]$DecoderThreads) }
        # -hwaccel is an input option: it must sit before -i. D3D11VA frames stay on the GPU only when
        # the encoder can take them (hevc_amf can). For x265 the frames are downloaded automatically,
        # which is why this path is opt-in: measurements on the reference box show it is slower than
        # software decode for both 1080p H.264 and 4K HEVC 10-bit (see docs/Performance-Estimates.md).
        if ($HardwareDecode -eq "d3d11va") {
            $ffArgs.Add("-hwaccel"); $ffArgs.Add("d3d11va")
            if ($Encoder -eq "amf-hevc") { $ffArgs.Add("-hwaccel_output_format"); $ffArgs.Add("d3d11") }
        }
        foreach ($a in @("-i",$File.FullName)) { $ffArgs.Add([string]$a) }
        # 第二个输入：封面 JPEG。必须紧跟主输入、且在任何 -map 之前 —— 实测把 -i 放在主视频的
        # -map 之后，ffmpeg 会把这个 -map 当成对封面输入的选项，直接 "Error parsing options"。
        $thumbInputIndex = -1
        if (-not [string]::IsNullOrWhiteSpace($ThumbCoverPath)) {
            $ffArgs.Add("-i"); $ffArgs.Add($ThumbCoverPath)
            $thumbInputIndex = 1
        }
        $ffArgs.Add("-map"); $ffArgs.Add("0:$(Get-ObjectField $v "index" 0)")


        # Copy common MP4-compatible lossy/lossless codecs. Convert FLAC and integer PCM to ALAC.
        # Float PCM and uncommon codecs fall back to AAC because ALAC accepts integer PCM sample formats.
        for ($i=0; $i -lt $audioStreams.Count; $i++) {
            $s = $audioStreams[$i]
            $audioCodec = [string](Get-ObjectField $s "codec_name" "")
            $ffArgs.Add("-map"); $ffArgs.Add("0:$(Get-ObjectField $s "index" 0)")
            if (@("aac","mp3","ac3","eac3","alac") -contains $audioCodec) {
                $ffArgs.Add("-c:a:$i"); $ffArgs.Add("copy")
            } elseif (@("flac","pcm_s16le","pcm_s24le","pcm_s32le") -contains $audioCodec) {
                $ffArgs.Add("-c:a:$i"); $ffArgs.Add("alac")
            } else {
                $ffArgs.Add("-c:a:$i"); $ffArgs.Add("aac")
                $sourceChannels = [int](Convert-ToInvariantDouble (Get-ObjectField $s "channels" 2))
                if ($sourceChannels -lt 1) { $sourceChannels = 2 }
                $ffArgs.Add("-b:a:$i"); $ffArgs.Add((Get-FallbackAudioBitrate $sourceChannels))
            }
        }


        # MP4 text subtitles: convert to mov_text. Bitmap subtitles and ASS styling/attachments cannot be preserved fully in MP4.
        for ($i=0; $i -lt $subStreams.Count; $i++) {
            $ffArgs.Add("-map"); $ffArgs.Add("0:$(Get-ObjectField $subStreams[$i] "index" 0)")
            $ffArgs.Add("-c:s:$i"); $ffArgs.Add("mov_text")
        }
        if ($thumbInputIndex -ge 0) {
            # 封面必须最后映射：这样 v:0 恒为主视频、v:1 恒为封面，-c:v:1 copy 不会打错流。
            # JPEG 直通不重编码：封面在生成阶段已经是规范化后的 mjpeg（§5.2 Export-SourceCover）。
            $ffArgs.Add("-map"); $ffArgs.Add(("{0}:0" -f $thumbInputIndex))
            $ffArgs.Add("-c:v:1"); $ffArgs.Add("copy")
            $ffArgs.Add("-disposition:v:1"); $ffArgs.Add("attached_pic")
        }
        $ffArgs.Add("-map_metadata"); $ffArgs.Add("0")
        $ffArgs.Add("-map_chapters"); $ffArgs.Add("0")


        $videoFilters = New-Object System.Collections.Generic.List[string]
        if (-not [string]::IsNullOrWhiteSpace($DeinterlaceFilter)) { $videoFilters.Add($DeinterlaceFilter) }
        # GPU scaling only survives end-to-end on the AMF path: vpp_amf emits AMF surfaces that
        # hevc_amf consumes directly. scale_d3d11 output is rejected by hevc_amf and its 10-bit (p010)
        # mode fails on this driver, so x265 always scales on the CPU after a download.
        $gpuScale = $HardwareScale -and $HardwareDecode -eq "d3d11va" -and $Encoder -eq "amf-hevc" -and $ScaleWidth -gt 0 -and $ScaleHeight -gt 0
        if ($needScale) {
            # ${...} braces are mandatory here: "$ScaleWidth:h" would be parsed as a scope qualifier
            # and silently expand to an empty width ("vpp_amf=w==720").
            if ($gpuScale) { $videoFilters.Add(("vpp_amf=w={0}:h={1}" -f $ScaleWidth, $ScaleHeight)) } else { $videoFilters.Add($scaleFilter) }
        }
        if ($videoFilters.Count -gt 0) {
            # -vf 是 -filter:v 的别名；不限流时它同时作用于封面流，而封面是 -c:v:1 copy，实测直接
            # 报 "Filtering and streamcopy cannot be used together"（exit -22）。必须限到 v:0。
            $ffArgs.Add("-filter:v:0"); $ffArgs.Add([string]::Join(",", [string[]]$videoFilters.ToArray()))
        }
        # Verified against libx265: it rejects gamma22/gamma28 ("Invalid value for transfer") and
        # then writes no VUI transfer at all. Neither encoder can signal these, so the tag is
        # dropped by design and output validation allows exactly that.
        $unrepresentableTransfers = @("gamma22","gamma28")
        if ($transfer -in $unrepresentableTransfers) {
            $transferTagDropped = $true
            Write-Log "源色 transfer=$transfer 无法写入 HEVC VUI（编码器只接受有限名称）；输出 transfer 标记将为 unknown，其余流程继续：$($File.FullName)" "WARN" "color-transfer-not-representable" @{ source=$File.FullName; transfer=$transfer; encoder=$Encoder }
        }
        if ($Encoder -eq "x265") {
            $x265Params = "pools=${X265Pools}:frame-threads=${X265FrameThreads}:" + [string]$script:Profiles[$Profile].X265
            $allowedPrimaries = @("bt709","bt470m","bt470bg","smpte170m","smpte240m","film","bt2020","smpte428","smpte431","smpte432","jedec-p22")
            $allowedTransfers = @("bt709","bt470m","bt470bg","smpte170m","smpte240m","linear","log100","log316","iec61966-2-4","bt1361e","iec61966-2-1","bt2020-10","bt2020-12","smpte2084","smpte428","arib-std-b67")
            $allowedMatrices = @("gbr","bt709","fcc","bt470bg","smpte170m","smpte240m","ycgco","bt2020nc","bt2020c","smpte2085","chroma-derived-nc","chroma-derived-c","ictcp")
            if ($primaries -in $allowedPrimaries) { $x265Params += ":colorprim=$primaries" }
            if ($transfer -in $allowedTransfers) {
                $x265Params += ":transfer=$transfer"
            }
            if ($colorSpace -in $allowedMatrices) { $x265Params += ":colormatrix=$colorSpace" }
            # HDR10 pass-through: libx265 re-emits the mastering-display / MaxCLL SEI from these values,
            # and repeat-headers keeps the SEI attached to every keyframe so streamed copies keep it.
            if ($HdrMasterDisplay -or $HdrMaxCll) {
                if ($HdrMasterDisplay) { $x265Params += ":master-display=$HdrMasterDisplay" }
                if ($HdrMaxCll) { $x265Params += ":max-cll=$HdrMaxCll" }
                $x265Params += ":hdr10=1:repeat-headers=1"
            }
            foreach ($a in @("-c:v:0","libx265","-preset",$Preset,"-crf",[string]$CRF,"-pix_fmt:v:0",$outputPixelFormat,"-profile:v:0",$outputProfile,"-tag:v:0","hvc1","-x265-params",$x265Params)) { $ffArgs.Add([string]$a) }
        } else {
            # AMF rate control. cqp is the historical fallback: its QP values are not numerically
            # equivalent to x265 CRF. qvbr lets the encoder target quality and hold the bitrate down,
            # which is usually better at the same visual quality, but on this kit it stays opt-in
            # until Benchmark-Profile has measured both tiers against x265.
            # 编码器也必须限流到 v:0：不限流的 -c:v 会覆盖后面的 -c:v:1 copy，封面被重编成 hevc，
            # 而 mp4 不允许把 hevc 当 attached_pic，实测直接 "Could not find tag for codec hevc in stream #2"。
            $amfArgs = @("-c:v:0","hevc_amf","-usage","transcoding","-quality",$AmfQuality)
            if ($AmfRateControl -eq "qvbr") {
                $amfQualityLevel = [math]::Max(0, [math]::Min(51, $CRF))
                $amfArgs += @("-rc","qvbr","-qvbr_quality_level",[string]$amfQualityLevel)
            } else {
                $amfArgs += @("-rc","cqp","-qp_i",[string]$AmfQpI,"-qp_p",[string]$AmfQpP)
                # V3.29.41：cqp 只认 QP（profile→QP 映射与 -AmfQpI/-AmfQpP），CRF/Preset 不进码流。
                # 显式传了 -CRF 就明说一句，别让人对着"CRF 22 却没变化"猜。整批只记一次。
                # V3.29.46：两个开关都用 Get-Variable 读，不直接写 $script:xxx —— 本文件会被
                # Test-Hdr-And-Hardware 这类测试用 AST 抽取单独定义函数，脚本体一行都不会跑，
                # 那时赋值从未发生，StrictMode 下直接读就是"变量未设置"异常（实测把该测试打红）。
                $crfExplicitNow = $false
                $crfAlreadyLogged = $false
                $crfFlagVar = Get-Variable -Name CrfExplicit -Scope Script -ErrorAction SilentlyContinue
                if ($null -ne $crfFlagVar) { $crfExplicitNow = [bool]$crfFlagVar.Value }
                $crfLoggedVar = Get-Variable -Name AmfCrfIgnoredLogged -Scope Script -ErrorAction SilentlyContinue
                if ($null -ne $crfLoggedVar) { $crfAlreadyLogged = [bool]$crfLoggedVar.Value }
                if ($crfExplicitNow -and -not $crfAlreadyLogged) {
                    Set-Variable -Name AmfCrfIgnoredLogged -Value $true -Scope Script
                    Write-Log ("AMF cqp 不读 -CRF（当前 CRF={0}）：画质由 profile 映射与 -AmfQpI/-AmfQpP 决定；要按 CRF 走请用 -AmfRateControl qvbr 或 -Encoder x265" -f $CRF) "WARN" "amf-crf-ignored" @{ crf = $CRF; profile = $Profile; amfQpI = $AmfQpI; amfQpP = $AmfQpP; amfRateControl = $AmfRateControl } -Key
                }
            }
            if ($AmfVbaq) { $amfArgs += @("-vbaq","1") }
            if ($AmfPreAnalysis) { $amfArgs += @("-preanalysis","1") }
            if ($HardwareDecode -eq "d3d11va" -and $gpuScale) {
                # vpp_amf already hands AMF surfaces to the encoder; an explicit -pix_fmt makes the
                # wrapper negotiate a software format and fails with "Invalid argument".
                $amfArgs += @("-profile:v:0","main","-tag:v:0","hvc1")
            } elseif ($HardwareDecode -eq "d3d11va") {
                # Zero-copy: hevc_amf consumes d3d11 surfaces directly. Asking for nv12 here forces a
                # download and the encoder rejects the mismatched hw_frames_ctx.
                $amfArgs += @("-pix_fmt:v:0","d3d11","-profile:v:0","main","-tag:v:0","hvc1")
            } else {
                $amfArgs += @("-pix_fmt:v:0","nv12","-profile:v:0","main","-tag:v:0","hvc1")
            }
            foreach ($a in $amfArgs) { $ffArgs.Add([string]$a) }
        }
        $sourceColorRange = [string](Get-ObjectField $v "color_range" "")
        # 颜色类选项全部限流到 v:0：封面是 copy 流，把 bt709 这类标签写上去会让它自称与像素内容
        # 不符的色彩（实测封面会保留自身 pc/bt470bg，但显式限域才是正确意图，且不依赖版本行为）。
        if ($sourceColorRange -in @("tv","pc")) {
            $ffArgs.Add("-color_range:v:0"); $ffArgs.Add($sourceColorRange)
        } elseif ($pixelFormat -eq "yuvj420p") {
            # Legacy JPEG-range pixel format implies full range even if FFprobe omitted color_range.
            $sourceColorRange = "pc"
            $ffArgs.Add("-color_range:v:0"); $ffArgs.Add("pc")
        }
        if ($primaries -and $primaries -ne "unknown") { $ffArgs.Add("-color_primaries:v:0"); $ffArgs.Add($primaries) }
        # When the transfer is unrepresentable the tag is dropped by design, so it must not be
        # handed to libx265 through -color_trc either: FFmpeg copies AVCodecContext.color_trc into
        # the x265 VUI request, which contradicts "drop the tag" and depends on the encoder build
        # rejecting it. Validation below already accepts an unknown transfer in this case.
        if ($transfer -and $transfer -ne "unknown" -and -not $transferTagDropped) { $ffArgs.Add("-color_trc:v:0"); $ffArgs.Add($transfer) }
        if ($colorSpace -and $colorSpace -ne "unknown") { $ffArgs.Add("-colorspace:v:0"); $ffArgs.Add($colorSpace) }
        # -fps_mode 不限流会把封面当成 1 帧视频流做帧率同步，轻则告警重则改变其时间戳，同样限到 v:0。
        foreach ($a in @("-fps_mode:v:0","passthrough","-max_muxing_queue_size","2048","-movflags","+faststart","-stats_period",[string]$ProgressRefreshSeconds,"-progress","pipe:1","-nostats",$temp)) { $ffArgs.Add([string]$a) }
    return [pscustomobject]@{
        Arguments = $ffArgs
        TransferTagDropped = [bool]$transferTagDropped
        SourceColorRange = [string]$sourceColorRange
    }
}


function Publish-Output {
    # Re-checks the source immediately before publishing (another program may have rewritten it
    # mid-encode), drops the now-stale provenance sidecar, then replaces or moves the temp file.
    # Returns the published size so the caller can compute the compression metrics.
    [CmdletBinding()]
    param(
        [IO.FileInfo]$File,
        [string]$Temp,
        [string]$Dest,
        [string]$ManifestPath,
        [bool]$Overwrite,
        [long]$SourceBytes,
        [long]$SourceLastWriteUtcTicks,
        [string]$SourceSha256 = ""
    )
    $temp = $Temp; $dest = $Dest; $manifestPath = $ManifestPath
    $sourceBytes = $SourceBytes; $sourceLastWriteUtcTicks = $SourceLastWriteUtcTicks
        # Remove old provenance before publishing a replacement. If the process is interrupted
        # between output publication and writing the new manifest, the next run must treat it as untracked.
        $File.Refresh()
        if (-not $File.Exists) { throw "源文件在压制期间被删除，拒绝发布输出：$($File.FullName)" }
        if ([long]$File.Length -ne [long]$sourceBytes -or [long]$File.LastWriteTimeUtc.Ticks -ne $sourceLastWriteUtcTicks) {
            throw "源文件在压制期间发生变化，拒绝发布可能不一致的输出：$($File.FullName)"
        }
        if (-not [string]::IsNullOrEmpty($SourceSha256)) {
            # Size and mtime survive a rewrite; only a content hash catches a same-size rewrite.
            # Read fresh instead of using the run cache: the cached value was produced by the
            # background hash started just before ffmpeg (V3.29.5), so it describes the bytes read
            # at that moment - seconds before the encode on an SSD, up to minutes on a spinning
            # archive disk. This fresh read is what narrows the window down to the publish itself;
            # it does not prove "these are the bytes that were encoded", only "the source has not
            # changed since the background read until now".
            if ((Get-FileSha256 $File.FullName) -ne $SourceSha256) {
                throw "源文件在压制期间内容发生变化（大小与修改时间未变），拒绝发布可能不一致的输出：$($File.FullName)"
            }
        }
        # V3.29.16：读清单可能回退到产物旁的旧 sidecar（见 Get-ExistingManifestPath）。发布前两份
        # 都要从原位撤掉，否则被替换前的旧记录会留在原地，下次续跑读到的是"上一版产物"的指纹。
        $legacyManifest = $dest + ".ffmpeg-batch.json"
        $publishEvent = {
            param([string]$Name, [string]$Level, [string]$Message, [hashtable]$Data)
            Write-Log $Message $Level $Name $Data
        }
        # V3.29.121：旧清单不再"发布前直接删"。先挪进同目录的事务备份（旧的删除顺序在发布失败、
        # 旧产物回滚成功时会丢掉它的来源清单，下次续跑把这份产物当成无主，指纹复用失效）：
        # 发布失败且目标仍是旧产物就放回去，发布成功后清掉——新清单还没写的那段窗口里产物按
        # untracked 处理，这条保护不变。
        $manifestTx = Backup-ManifestBeforePublish -Paths @($manifestPath, $legacyManifest) -Destination $dest -OnEvent $publishEvent
        # V3.29.19：替换 / 回退 / 回滚统一走 lib\Fbe.Common.ps1 的 Publish-FileAtomically
        # （音频引擎同一份实现；以前这里和音频各写一套，音频那套没有回退）。
        try {
            Publish-FileAtomically -Source $temp -Destination $dest -Overwrite:$Overwrite -OnEvent $publishEvent | Out-Null
        } catch {
            Restore-ManifestBackup -Transaction $manifestTx -OnEvent $publishEvent | Out-Null
            throw
        }
        Complete-ManifestPublish -Transaction $manifestTx -OnEvent $publishEvent | Out-Null
        $outMB = Get-SizeMB $dest
        $outBytes = (Get-Item -LiteralPath $dest).Length
    return [pscustomobject]@{ OutputBytes = [long]$outBytes; OutputMB = [double]$outMB }
}


function Test-OutputMatchesPlan {
    # Structural + decode verification of the encoded temp file. Everything here throws on a
    # mismatch; the caller's catch turns it into FAILED with the message as the reason.
    [CmdletBinding()]
    param(
        [IO.FileInfo]$File,
        [string]$Temp,
        [int]$OutputWidth,
        [int]$OutputHeight,
        [string]$OutputProfile,
        [int]$BitDepth,
        [string]$Encoder,
        [string]$SourceColorRange,
        [string]$Primaries,
        [string]$Transfer,
        [string]$ColorSpace,
        [bool]$TransferTagDropped,
        [double]$Duration,
        [double]$Fps,
        [int]$AudioCount,
        [int]$SubtitleCount,
        [bool]$NoDecodeVerify,
        [int]$VerifyTimeoutSeconds,
        [bool]$NoProgress,
        [int]$Index,
        [int]$Total,
        [string]$Base,
        # V3.24.0 cover expectations. ExpectThumbnail says the temp file must carry exactly one
        # attached_pic mjpeg; ThumbnailRequireAspect is set only for frame-generated covers, because a
        # source cover can legitimately be a square poster and must not be failed for that.
        [bool]$ExpectThumbnail = $false,
        [int]$ThumbnailMaxEdge = 640,
        [bool]$ThumbnailRequireAspect = $false,
        [string]$ThumbnailSource = "none"
    )
    $temp = $Temp; $outputWidth = $OutputWidth; $outputHeight = $OutputHeight
    $outputProfile = $OutputProfile; $bitDepth = $BitDepth; $Encoder = $Encoder
    $sourceColorRange = $SourceColorRange; $primaries = $Primaries; $transfer = $Transfer
    $colorSpace = $ColorSpace; $transferTagDropped = $TransferTagDropped
    $duration = $Duration; $fps = $Fps; $audioCount = $AudioCount; $subtitleCount = $SubtitleCount
    $NoDecodeVerify = $NoDecodeVerify; $VerifyTimeoutSeconds = $VerifyTimeoutSeconds
    $NoProgress = $NoProgress; $Index = $Index; $Total = $Total; $base = $Base
        $outProbe = Get-Probe $temp
        $outProbeStreams = @(Get-ObjectField $outProbe "streams" @())
        # 封面本身也是一条 video 流：这里只能取"非 attached_pic"的那条当主视频，否则后面所有
        # 分辨率/编码/像素格式断言都会对着封面那张 mjpeg 做，而且会"通过"。
        $outVideoStreams = @($outProbeStreams | Where-Object { [string](Get-ObjectField $_ "codec_type" "") -eq "video" })
        $outCoverStreams = @($outVideoStreams | Where-Object { [int](Get-ObjectField (Get-ObjectField $_ "disposition") "attached_pic" 0) -eq 1 })
        $outVideo = @(Get-PrimaryVideoStream $outVideoStreams)
        if ($outVideo.Count -eq 0) { throw "输出文件没有可识别的视频流" }
        $outWidth = [int](Get-ObjectField $outVideo[0] "width" 0)
        $outHeight = [int](Get-ObjectField $outVideo[0] "height" 0)
        if ([math]::Abs($outWidth - $outputWidth) -gt 2 -or [math]::Abs($outHeight - $outputHeight) -gt 2) { throw "输出分辨率不符合预期：预期=${outputWidth}x${outputHeight} 实际=${outWidth}x${outHeight}" }
        $actualOutputCodec = [string](Get-ObjectField $outVideo[0] "codec_name" "")
        if ($actualOutputCodec -ne "hevc") { throw "输出视频编码不是 HEVC：$actualOutputCodec" }  # 本套件只归档 HEVC；若未来加 AV1/VP9 档位，这里与下面的 Profile 断言要改成按计划值比较
        $expectedProbeProfile = if ($outputProfile -eq "main10") { "Main 10" } else { "Main" }
        $actualOutputProfile = [string](Get-ObjectField $outVideo[0] "profile" "")
        if ($actualOutputProfile -ne $expectedProbeProfile) { throw "输出 HEVC Profile 不符合预期：预期=$expectedProbeProfile 实际=$actualOutputProfile" }
        $actualOutputPixFmt = [string](Get-ObjectField $outVideo[0] "pix_fmt" "")
        if ($bitDepth -eq 10) {
            if ($actualOutputPixFmt -ne "yuv420p10le") { throw "输出位深/像素格式不符合预期：预期=yuv420p10le 实际=$actualOutputPixFmt" }
        } elseif ($Encoder -eq "amf-hevc") {
            # AMF/FFmpeg builds may expose the encoder's 8-bit 4:2:0 output as nv12 or yuv420p.
            # Do not silently accept a bit-depth/chroma change; still require an 8-bit 4:2:0 format.
            if ($actualOutputPixFmt -notin @("nv12","yuv420p","yuvj420p")) {
                throw "AMF 输出位深/像素格式不符合预期：8-bit 4:2:0 实际=$actualOutputPixFmt"
            }
        } elseif ($actualOutputPixFmt -notin @("yuv420p","yuvj420p")) {
            throw "输出位深/像素格式不符合预期：8-bit 4:2:0 实际=$actualOutputPixFmt"
        }
        $actualOutputRange = [string](Get-ObjectField $outVideo[0] "color_range" "")
        if ($sourceColorRange -in @("tv","pc") -and $actualOutputRange -ne $sourceColorRange) {
            throw "输出色彩范围与源不一致：预期=$sourceColorRange 实际=$actualOutputRange"
        }
        $expectedColorTags = @{
            color_primaries = $primaries
            color_transfer = $transfer
            color_space = $colorSpace
        }
        foreach ($fieldName in $expectedColorTags.Keys) {
            $expectedColor = [string]$expectedColorTags[$fieldName]
            if (-not [string]::IsNullOrWhiteSpace($expectedColor) -and $expectedColor -ne "unknown") {
                $actualColor = [string](Get-ObjectField $outVideo[0] $fieldName "")
                if ($fieldName -eq "color_transfer" -and $transferTagDropped) {
                    # libx265 cannot signal gamma22/gamma28; the tag is dropped by design.
                    if ($actualColor -notin @("unknown","")) { throw "输出色彩元数据不一致：$fieldName 预期可丢失，实际=$actualColor" }
                } elseif ($actualColor -ne $expectedColor) {
                    throw "输出色彩元数据不一致：$fieldName 预期=$expectedColor 实际=$actualColor"
                }
            }
        }
        $outDuration = Convert-ToInvariantDouble (Get-ObjectField (Get-ObjectField $outProbe "format") "duration")
        if ($outDuration -le 0) { $outDuration = Convert-ToInvariantDouble (Get-ObjectField $outVideo[0] "duration") }
        if ($outDuration -le 0) {
            $outDurationTs = Convert-ToInvariantDouble (Get-ObjectField $outVideo[0] "duration_ts")
            $outTimeBase = Convert-Fraction ([string](Get-ObjectField $outVideo[0] "time_base" "0/0"))
            if ($outDurationTs -gt 0 -and $outTimeBase -gt 0) { $outDuration = $outDurationTs * $outTimeBase }
        }
        if ($outDuration -le 0) { throw "FFprobe 未能读取输出时长" }
        # Allow one frame plus a small timestamp-rounding floor; if FPS is unknown, fall
        # back to 100 ms. Cap at 2 s so a fixed tolerance cannot hide short-clip truncation.
        $frameDurationTolerance = if ($fps -gt 0) { 1.0 / $fps } else { 0.1 }
        $allowedDelta = [math]::Min(2.0, [math]::Max(0.02, [math]::Max($frameDurationTolerance, $duration * 0.001)))
        if ([math]::Abs($outDuration - $duration) -gt $allowedDelta) { throw "输出时长偏差过大：源=$duration 输出=$outDuration" }
        $outAudioCount = @($outProbeStreams | Where-Object { [string](Get-ObjectField $_ "codec_type" "") -eq "audio" }).Count
        if ($outAudioCount -ne $audioCount) { throw "音轨数量不一致：源=$audioCount 输出=$outAudioCount" }
        $outSubtitleCount = @($outProbeStreams | Where-Object { [string](Get-ObjectField $_ "codec_type" "") -eq "subtitle" }).Count
        if ($outSubtitleCount -ne $subtitleCount) { throw "文本字幕数量不一致：源可映射=$subtitleCount 输出=$outSubtitleCount" }

        # 封面断言：数量、编码、长边，以及"非封面视频流恰 1 条" —— 最后这条是防止将来再叠加
        # 一条视频流时静默通过。宽高比只对 frame 来源强制（源封面可能是方图海报）。
        $nonCoverVideoCount = @($outVideoStreams | Where-Object { [int](Get-ObjectField (Get-ObjectField $_ "disposition") "attached_pic" 0) -ne 1 }).Count
        if ($ExpectThumbnail) {
            if ($outCoverStreams.Count -ne 1) { throw "输出封面流数量不符合预期：预期=1 实际=$($outCoverStreams.Count)（来源=$ThumbnailSource）" }
            $coverCodec = [string](Get-ObjectField $outCoverStreams[0] "codec_name" "")
            if ($coverCodec -ne "mjpeg") { throw "输出封面不是 mjpeg：$coverCodec（来源=$ThumbnailSource；源封面必须被规范化，-c copy 不会把 PNG 变成 JPEG）" }
            $coverWidth = [int](Get-ObjectField $outCoverStreams[0] "width" 0)
            $coverHeight = [int](Get-ObjectField $outCoverStreams[0] "height" 0)
            if ($coverWidth -le 0 -or $coverHeight -le 0) { throw "输出封面尺寸不可读：${coverWidth}x${coverHeight}" }
            $coverLongEdge = [math]::Max($coverWidth, $coverHeight)
            if ($coverLongEdge -gt ($ThumbnailMaxEdge + 2)) { throw "封面长边超出上限：长边=$coverLongEdge 上限=$ThumbnailMaxEdge" }
            if ($nonCoverVideoCount -ne 1) { throw "输出非封面视频流数量不符合预期：预期=1 实际=$nonCoverVideoCount" }
            if ($ThumbnailRequireAspect -and $outputHeight -gt 0) {
                $expectedCoverAspect = $outputWidth / [double]$outputHeight
                $actualCoverAspect = $coverWidth / [double]$coverHeight
                if ([math]::Abs($actualCoverAspect - $expectedCoverAspect) / $expectedCoverAspect -gt 0.02) {
                    throw ("封面宽高比与输出画幅不一致：封面={0:N3} 输出={1:N3}" -f $actualCoverAspect, $expectedCoverAspect)
                }
            }
        } elseif ($outCoverStreams.Count -ne 0) {
            throw "未请求封面但输出含 $($outCoverStreams.Count) 条 attached_pic 流"
        }


        if (-not $NoDecodeVerify) {
            # 全解码验证的合理上限随媒体时长走：1.5 倍实时足够宽松（解码通常快于实时），
            # 但坏盘/断开的网络共享不会因为"视频很长"就该等一小时。
            $verifyLimit = Resolve-StageTimeout -Configured $VerifyTimeoutSeconds -DurationSeconds ([double]$Duration) -Factor 1.5 -Minimum 120
            Write-Log "执行完整视频/音频解码回归检查：$base" "INFO" "decode-verify-start" @{ source=$File.FullName; temp=$temp; verifyTimeoutSeconds=$verifyLimit; configured=$VerifyTimeoutSeconds }
            if (-not $NoProgress) { Write-Progress -Id 2 -ParentId 1 -Activity "完整解码验证" -Status "正在完整读取视频和音频流；大文件可能需要较长时间" -PercentComplete 0 }
            $decodeCheck = Invoke-LoggedNative $script:FFmpeg @("-nostdin","-v","error","-xerror","-i",$temp,"-map","0:v:0","-map","0:a?","-f","null","NUL") $script:LogFile -TimeoutSeconds $verifyLimit
            if ($decodeCheck.TimedOut) {
                Write-Log "完整解码检查超时（$verifyLimit 秒），输出未提交：$($File.FullName)" "ERROR" "decode-verify-timeout" @{ source=$File.FullName; temp=$temp; verifyTimeoutSeconds=$verifyLimit; configured=$VerifyTimeoutSeconds }
                throw "完整解码检查超时（$verifyLimit 秒）：疑似坏盘、网盘断连或解码器卡死，输出未提交；-VerifyTimeoutSeconds 0 可关闭、-1 为按时长自动"
            }
            if ($decodeCheck.ExitCode -ne 0) {
                # P-001：不再只报退出码。先归因（哪条流、源还是产物、错在约哪一刻），
                # 再决定是直接失败还是按 -AudioFallback 重编码音频。
                $defect = Resolve-DecodeDefect -OutputPath $temp -SourcePath $File.FullName -TimeoutSeconds $verifyLimit
                $at = if ($null -ne $defect.Detail.Seconds) { "约 " + (Format-ApproxTimestamp $defect.Detail.Seconds) } else { "位置未知" }
                $what = switch ($defect.Kind) { "audio" { "音频" } "video" { "视频" } default { "产物" } }
                $script:DecodeDefect = $defect.Defect
                $detailText = if ($defect.Detail.FirstError) { $defect.Detail.FirstError } else { "无 stderr 文本" }
                # 注意：hashtable 字面量里不能写 if 语句（PS 会当成命令名找），先算好再塞进去。
                # 归因到哪条流，就只填那条流的"源也可解码"字段：视频坏帧时把结果塞进
                # sourceAudioDecodable 会让读事件的人以为音频出了问题。
                $sourceStreamOk = if ($defect.Source) { $defect.Source.Ok } else { $null }
                $sourceAudioOk = if ($defect.Kind -eq "audio") { $sourceStreamOk } else { $null }
                $sourceVideoOk = if ($defect.Kind -eq "video") { $sourceStreamOk } else { $null }
                Write-Log ("完整解码检查失败：{0}{1}（{2} 行报错；defect={3}）| 首条：{4} | {5}" -f $what, $at, $defect.Detail.ErrorLines, $defect.Defect, $detailText, $File.FullName) `
                    "ERROR" "decode-verify-failed" @{
                        source = $File.FullName; temp = $temp; stream = $defect.Kind; defect = $defect.Defect
                        approximateSeconds = $defect.Detail.Seconds; errorLines = $defect.Detail.ErrorLines
                        firstError = $detailText; exitCode = $decodeCheck.ExitCode
                        sourceAudioDecodable = $sourceAudioOk
                        sourceVideoDecodable = $sourceVideoOk
                    }

                if ($defect.Kind -eq "audio" -and $AudioFallback -eq "reencode") {
                    # 兜底：视频流复制、音频重编码一次。产物换掉后要重新 probe（音频编码变了），
                    # 并把 validationLevel 标出来——报告里"验证通过"不能假装音频还是原样复制的。
                    $fallbackPath = [IO.Path]::Combine([IO.Path]::GetDirectoryName($temp),
                        [IO.Path]::GetFileNameWithoutExtension($temp) + ".audiofix" + [IO.Path]::GetExtension($temp))
                    if (Test-Path -LiteralPath $fallbackPath) { Remove-Item -LiteralPath $fallbackPath -Force }
                    $fixArgs = @("-nostdin","-v","error","-y","-i",$temp,"-map","0","-c","copy","-c:a","aac","-b:a","128k",$fallbackPath)
                    $fix = Invoke-LoggedNative $script:FFmpeg $fixArgs $script:LogFile -TimeoutSeconds $verifyLimit
                    $fixOk = $false
                    if ($fix.ExitCode -eq 0 -and (Test-Path -LiteralPath $fallbackPath)) {
                        $fixVideo = Test-StrictDecode -Path $fallbackPath -StreamSelector "0:v:0" -TimeoutSeconds $verifyLimit
                        $fixAudio = Test-StrictDecode -Path $fallbackPath -StreamSelector "0:a?" -TimeoutSeconds $verifyLimit
                        $fixOk = $fixVideo.Ok -and $fixAudio.Ok
                        if (-not $fixOk) { $detailText = if ($fixAudio.FirstError) { $fixAudio.FirstError } else { $fixVideo.FirstError } }
                    } else {
                        $detailText = ([string]$fix.Error -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
                    }
                    if ($fixOk) {
                        Remove-Item -LiteralPath $temp -Force
                        Move-Item -LiteralPath $fallbackPath -Destination $temp
                        $outProbe = Get-Probe $temp
                        $script:DecodeAudioFallbackUsed = $true
                        $validationLevel = "FULL_DECODE_AUDIO_FALLBACK"
                        Write-Log "音频兜底成功：音频已重编码（AAC 128k），产物通过严格解码 | $($File.FullName)" "WARN" "decode-audio-fallback-ok" @{
                            source = $File.FullName; temp = $temp; defect = $defect.Defect; approximateSeconds = $defect.Detail.Seconds
                        }
                    } else {
                        Remove-Item -LiteralPath $fallbackPath -Force -ErrorAction SilentlyContinue
                        throw "完整解码检查失败：${what}${at} ${detailText}（音频兜底重编码后仍不可解，defect=$($defect.Defect)）"
                    }
                } else {
                    $hint = if ($defect.Kind -eq "audio") { "；-AudioFallback reencode 可重编码音频后重试" } else { "" }
                    throw "完整解码检查失败：${what}${at} ${detailText}（defect=$($defect.Defect)$hint）"
                }
            }
            Write-Log "完整视频/音频解码回归检查通过：$base" "INFO" "decode-verify-success" @{ source=$File.FullName }
        }
    return [pscustomobject]@{
        Probe = $outProbe
        Video = $outVideo
        Duration = [double]$outDuration
        AudioCount = [int]$outAudioCount
        SubtitleCount = [int]$outSubtitleCount
        # 输出视频流总数（含封面）在清单里用于识别"这条产物本来有封面"，Commit 3 起写入。
        VideoStreamCount = [int]$outVideoStreams.Count
        CoverStream = $(if ($outCoverStreams.Count -eq 1) { $outCoverStreams[0] } else { $null })
    }
}


function Test-ExistingOutput {
    # Decides what to do with an already existing target when -Overwrite was not given: reuse it, or
    # one of the four "needs attention" skip states. Returns the decision plus whatever metrics the
    # existing manifest could supply, so the caller can reuse them for the row/summary without
    # probing the source again.
    [CmdletBinding()]
    param(
        [IO.FileInfo]$File,
        [string]$Dest,
        [string]$ManifestPath,
        [long]$SourceBytes,
        [string]$CurrentEncoderParamHash,
        [string]$CurrentThumbnailParamHash = "",
        [string]$ThumbnailMode = "none",
        [string]$ResumeFingerprint = "hash",
        [int]$Index = 1,
        [int]$Total = 1
    )
    $dest = $Dest; $manifestPath = $ManifestPath; $sourceBytes = $SourceBytes
    # V3.29.16：集中目录里读不到时回退产物旁的旧 sidecar（同一份清单的另一种历史落点）。
    $manifestPath = Get-ExistingManifestPath $dest $manifestPath
    $currentEncoderParamHash = $CurrentEncoderParamHash
    $currentThumbnailParamHash = $CurrentThumbnailParamHash
    $thumbnailMode = $ThumbnailMode
    $resumeFingerprint = $ResumeFingerprint
    $status = $null
    $skipReason = $null
    # StrictMode is on: every metric the caller may reuse is declared here so the collector below
    # can tell "not determined" ($null) from a real value.
    $outBytes = $null; $outMB = $null; $ratio = $null; $reduction = $null; $largerThanSource = $null
    $duration = $null; $width = $null; $height = $null; $displayWidth = $null; $displayHeight = $null
    $rotation = $null; $outputWidth = $null; $outputHeight = $null; $resolutionClass = $null
    $outputResolutionClass = $null; $validationLevel = $null; $outBitrateMbps = $null
    $outputPixelFormat = $null; $outputProfile = $null; $bitDepth = $null
    $audioCount = $null; $subtitleCount = $null
    # 复用行的封面信息来自清单（文件已存在，不再生成）；缺字段保持 $null，CSV 如实留空。
    $thumbMode = $null; $thumbSource = $null; $thumbBytes = $null
    $thumbStatus = $null; $thumbWidth = $null; $thumbHeight = $null
        try {
            $File.Refresh()
            if (-not $File.Exists) { throw "源文件已不存在：$($File.FullName)" }
            $existingProbe = Get-Probe $dest
            # 已有产物可能带封面（V3.24.0 或回填脚本加的）；取第一条 video 流会取到那张 mjpeg，
            # 于是 codec_name 不是 hevc，整条被误判成 SKIPPED_INVALID_EXISTING。
            $existingVideo = @(Get-PrimaryVideoStream (Get-ObjectField $existingProbe "streams" @()))
            if ($existingVideo.Count -eq 0 -or [string](Get-ObjectField $existingVideo[0] "codec_name" "") -ne "hevc") {
                $skipReason = "EXISTING_OUTPUT_IS_NOT_VALID_HEVC"
                $status = "SKIPPED_INVALID_EXISTING"
                Write-Log "目标文件不是可识别的 HEVC 视频；不会自动覆盖。有来源清单时用 -Overwrite 覆盖，没有清单时用 -ReplaceUntracked（源文件不动）：$dest" "ERROR"
            } elseif (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
                $skipReason = "EXISTING_OUTPUT_HAS_NO_PROVENANCE_SIDECAR"
                $status = "SKIPPED_UNTRACKED_EXISTING"
                if ($script:ManifestChainState -eq 'conflict') {
                    # §4.5：多份旧清单互相矛盾 —— 不采信任一份，按未托管处理并说清矛盾在哪。
                    $skipReason = "EXISTING_OUTPUT_MANIFESTS_CONFLICT"
                    Write-Log "目标文件有多份来源清单且互相矛盾（$($script:ManifestChainConflict)）；不采信任一份，按未托管处理。确认要重压时用 -Overwrite / -ReplaceUntracked：$dest" "WARN" "file-skip-manifest-conflict" @{ source=$File.FullName; output=$dest; status=$status; detail=$script:ManifestChainConflict; index=$Index; total=$Total }
                } else {
                    Write-Log "目标文件可播放但缺少本工程来源清单，无法确认源文件/CRF/分辨率设置是否一致；确认要重新压制时，可只删除这一个输出文件后重跑（无需 -Overwrite 整批重压），或用 -Overwrite：$dest" "WARN" "file-skip-untracked" @{ source=$File.FullName; output=$dest; status=$status; index=$Index; total=$Total }
                }
            } else {
                $existingManifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
                $sourceTicks = [long]$File.LastWriteTimeUtc.Ticks
                $sourceCurrentBytes = [long]$File.Length
                $expectedBytes = (Get-Item -LiteralPath $dest).Length
                $existingDuration = Convert-ToInvariantDouble (Get-ObjectField $existingProbe.format "duration")
                $manifestDuration = Convert-ToInvariantDouble (Get-ObjectField $existingManifest "outputDurationSeconds")
                $existingOutputPixFmt = [string](Get-ObjectField $existingVideo[0] "pix_fmt" "")
                $expectedOutputPixFmtFromManifest = [string](Get-ObjectField $existingManifest "outputPixelFormat" "")
                $existingOutputWidth = [int](Get-ObjectField $existingVideo[0] "width" 0)
                $existingOutputHeight = [int](Get-ObjectField $existingVideo[0] "height" 0)
                $manifestWidth = [int](Get-ObjectField $existingManifest "outputWidth" 0)
                $manifestHeight = [int](Get-ObjectField $existingManifest "outputHeight" 0)
                $existingAudioCount = @((Get-ObjectField $existingProbe "streams" @()) | Where-Object { [string](Get-ObjectField $_ "codec_type" "") -eq "audio" }).Count
                $existingSubtitleCount = @((Get-ObjectField $existingProbe "streams" @()) | Where-Object { [string](Get-ObjectField $_ "codec_type" "") -eq "subtitle" }).Count
                $manifestAudioCount = [int](Get-ObjectField $existingManifest "outputAudioCount" -1)
                $manifestSubtitleCount = [int](Get-ObjectField $existingManifest "outputSubtitleCount" -1)
                $durationTolerance = [math]::Max(2.0, $manifestDuration * 0.01)
                $outputStructureMatches =
                    ($manifestDuration -gt 0) -and
                    ($existingOutputPixFmt -eq $expectedOutputPixFmtFromManifest) -and
                    ([string](Get-ObjectField $existingManifest "outputProfile" "") -eq [string](Get-ObjectField $existingVideo[0] "profile" "")) -and
                    ($existingOutputWidth -eq $manifestWidth) -and
                    ($existingOutputHeight -eq $manifestHeight) -and
                    ($existingAudioCount -eq $manifestAudioCount) -and
                    ($existingSubtitleCount -eq $manifestSubtitleCount) -and
                    ([math]::Abs($existingDuration - $manifestDuration) -le $durationTolerance) -and
                    ([long](Get-ObjectField $existingManifest "outputBytes" 0) -eq [long]$expectedBytes)
                $manifestParamHash = [string](Get-ObjectField $existingManifest "encoderParamHash" "")
                $manifestAudioPolicy = [string](Get-ObjectField $existingManifest "audioPolicyVersion" "")
                $manifestRequestedEncoder = [string](Get-ObjectField $existingManifest "encoder" "")
                $manifestActualEncoder = [string](Get-ObjectField $existingManifest "actualEncoder" $manifestRequestedEncoder)
                $encoderPolicyMatches = ($manifestRequestedEncoder -eq [string]$Encoder)
                $expectedManifestParamHash = $currentEncoderParamHash
                if ($Encoder -eq "auto" -and $manifestActualEncoder -in @("x265","amf-hevc")) {
                    # Auto is a routing policy, not a forced re-encode policy. A previously verified
                    # x265 archive remains acceptable when switching the default to auto; new auto
                    # manifests store the actual encoder's signature so reruns can validate it.
                    $encoderPolicyMatches = $true
                    $expectedManifestParamHash = Get-StringSha256 (Get-EncoderParamSignature $manifestActualEncoder $X265Pools $X265FrameThreads $CRF $Profile $AmfRateControl ([bool]$AmfVbaq) ([bool]$AmfPreAnalysis) $AmfQuality $AmfQpI $AmfQpP)
                }
                # 迁移宽限（V3.28.0）：QP 进了参数指纹，"改一次模式默认值"就等于"整库重压"。
                # 这里额外算一份"按旧默认 24/26"的签名放行**这一次**迁移（电影 22/24）：
                # 只认该组合，不做通用放宽——手工把 QP 调到别的值仍按参数不符处理，
                # 否则"我要重压成 30/32"会被悄悄复用成 24/26 的旧产物。
                $legacyQpParamHash = ""
                $isQpMigrationTarget = ($Profile -eq "movie" -and $AmfQpI -eq 22 -and $AmfQpP -eq 24)
                if ($isQpMigrationTarget -and -not [string]::IsNullOrEmpty($manifestParamHash)) {
                    $legacyEncoderName = if ($Encoder -eq "auto" -and $manifestActualEncoder -in @("x265", "amf-hevc")) { $manifestActualEncoder } else { [string]$Encoder }
                    $legacyQpParamHash = Get-StringSha256 (Get-EncoderParamSignature $legacyEncoderName $X265Pools $X265FrameThreads $CRF $Profile $AmfRateControl ([bool]$AmfVbaq) ([bool]$AmfPreAnalysis) $AmfQuality 24 26)
                }
                # 续跑只比较"会改变产物"的键（V3.29.32，复审 D-112）。清单记着这份产物实际由哪个编码器产出：
                # 只有 x265 认 profile/crf/preset/pools/frame-threads；AMF CQP 的码流里没有这些键
                # （quality/rc/qp_i/qp_p/vbaq/pa 已经进了 encoderParamHash，qvbr 时 CRF 作为 level 也在里面）。
                # 以前无条件比对，在已归档的 AMF 库上改一下 -Preset 或 -CRF 就整批 SKIPPED_STALE_EXISTING
                # 重压一遍，而新产物与旧件逐字节无差别——纯烧算力。
                $comparisonEncoder = if ($manifestActualEncoder -in @("x265", "amf-hevc")) { $manifestActualEncoder } else { [string]$Encoder }
                $comparesX265Knobs = ($comparisonEncoder -ne "amf-hevc")
                $manifestX265KnobsDiffer =
                    ([string](Get-ObjectField $existingManifest "profile" "") -ne [string]$Profile) -or
                    ([int](Get-ObjectField $existingManifest "crf" -1) -ne [int]$CRF) -or
                    ([string](Get-ObjectField $existingManifest "preset" "") -ne [string]$Preset) -or
                    ([int](Get-ObjectField $existingManifest "x265Pools" -1) -ne [int]$X265Pools) -or
                    ([int](Get-ObjectField $existingManifest "x265FrameThreads" -1) -ne [int]$X265FrameThreads)
                $manifestMatches =
                    $outputStructureMatches -and
                    ([string](Get-ObjectField $existingManifest "kitVersion" "") -eq $script:ManifestSchemaVersion) -and
                    ([IO.Path]::GetFileName([string](Get-ObjectField $existingManifest "source" "")) -eq [string]$File.Name) -and
                    ([long](Get-ObjectField $existingManifest "sourceBytes" -1) -eq [long]$sourceCurrentBytes) -and
                    ([long](Get-ObjectField $existingManifest "sourceLastWriteUtcTicks" -1) -eq [long]$sourceTicks) -and
                    ((-not $comparesX265Knobs) -or ([string](Get-ObjectField $existingManifest "profile" "") -eq [string]$Profile)) -and
                    $encoderPolicyMatches -and
                    ((-not $comparesX265Knobs) -or ([int](Get-ObjectField $existingManifest "crf" -1) -eq [int]$CRF)) -and
                    ((-not $comparesX265Knobs) -or ([string](Get-ObjectField $existingManifest "preset" "") -eq [string]$Preset)) -and
                    ([int](Get-ObjectField $existingManifest "maxHeight" -1) -eq [int]$MaxHeight) -and
                    ([int](Get-ObjectField $existingManifest "maxShortEdge" 0) -eq [int]$MaxShortEdge) -and
                    ((-not $comparesX265Knobs) -or ([int](Get-ObjectField $existingManifest "x265Pools" -1) -eq [int]$X265Pools)) -and
                    ((-not $comparesX265Knobs) -or ([int](Get-ObjectField $existingManifest "x265FrameThreads" -1) -eq [int]$X265FrameThreads)) -and
                    ($manifestParamHash -eq "" -or $manifestParamHash -eq $expectedManifestParamHash -or ($legacyQpParamHash -ne "" -and $manifestParamHash -eq $legacyQpParamHash)) -and
                    ($manifestAudioPolicy -eq "" -or $manifestAudioPolicy -eq [string]$script:AudioPolicyVersion) -and
                    ([long](Get-ObjectField $existingManifest "outputBytes" -1) -eq [long]$expectedBytes)
                # -Encoder auto is a routing policy, so a verified output produced by the other codec is
                # reused instead of being re-encoded (an AMF archive must not be forced through x265).
                # The flip side: switching the default to auto does NOT put an existing x265 archive on
                # the GPU, and the ordinary skip line only says "parameters match". Say it once per
                # batch, with the escape hatch, so a whole library cannot quietly stay on the CPU path.
                if ($manifestMatches -and $manifestRequestedEncoder -ne [string]$Encoder -and -not $script:EncoderPolicyReuseLogged) {
                    Write-Log "续跑复用跨编码器产物（清单请求=$manifestRequestedEncoder 实际=$manifestActualEncoder，本次 -Encoder=$Encoder）；-Encoder auto 不会把已归档的 x265 产物改成 GPU 重压，需要时请对该目录使用 -Overwrite（本条仅记录一次）：$dest" "WARN" "encoder-policy-reuse" @{ source=$File.FullName; output=$dest; manifestEncoder=$manifestRequestedEncoder; manifestActualEncoder=$manifestActualEncoder; requestedEncoder=[string]$Encoder } -Key -Tone warn
                    $script:EncoderPolicyReuseLogged = $true
                }
                # 忽略这些键要能被看见：否则"改了 -Preset/-CRF 却没重压"只能靠猜。
                if ($manifestMatches -and (-not $comparesX265Knobs) -and $manifestX265KnobsDiffer -and -not $script:AmfKnobReuseLogged) {
                    Write-Log "续跑复用 AMF 产物：清单实际编码器为 $comparisonEncoder，profile/crf/preset/x265 线程设置不参与 AMF CQP 码流，故按参数指纹判定为有效（要按这些设置重压请对该目录使用 -Overwrite；本条仅记录一次）：$dest" "INFO" "existing-amf-knob-reuse" @{ source=$File.FullName; output=$dest; comparisonEncoder=$comparisonEncoder; manifestProfile=[string](Get-ObjectField $existingManifest "profile" ""); requestedProfile=[string]$Profile; manifestCrf=[int](Get-ObjectField $existingManifest "crf" -1); requestedCrf=[int]$CRF; manifestPreset=[string](Get-ObjectField $existingManifest "preset" ""); requestedPreset=[string]$Preset } -Key -Tone decision
                    $script:AmfKnobReuseLogged = $true
                }
                # 宽限命中要能被看见：否则"电影 QP 改了但产物没变"这件事只能靠猜。
                if ($manifestMatches -and $legacyQpParamHash -ne "" -and $manifestParamHash -eq $legacyQpParamHash -and -not $script:QpMigrationGraceLogged) {
                    Write-Log "迁移宽限：历史产物按旧默认 AMF QP 24/26 生成，与本次模式 QP $AmfQpI/$AmfQpP 不同，仍视为有效（本条仅记录一次；要按新 QP 重压请用 -Overwrite）：$dest" "INFO" "existing-qp-migration-grace" @{ source=$File.FullName; output=$dest; manifestQpI=24; manifestQpP=26; requestedQpI=$AmfQpI; requestedQpP=$AmfQpP } -Key -Tone decision
                    $script:QpMigrationGraceLogged = $true
                }
                # FFmpeg version and the absolute source folder are provenance only, not resume keys:
                # upgrading FFmpeg or moving/renaming the input folder must not invalidate verified outputs.
                # The output path is already derived from the relative source path; size + mtime identify
                # the *file*, but only the content hash below identifies the *content*. A copy, sync or
                # backup restore can replace a source and keep both size and mtime.
                $fingerprintMatches = $true
                $fingerprintReason = ""
                if ($manifestMatches -and $resumeFingerprint -eq "hash") {
                    $manifestSourceSha = [string](Get-ObjectField $existingManifest "sourceSha256" "")
                    if ([string]::IsNullOrEmpty($manifestSourceSha)) {
                        $fingerprintMatches = $false
                        $fingerprintReason = "MANIFEST_HAS_NO_SOURCE_SHA256"
                    } elseif ($manifestSourceSha -ne (Get-SourceFingerprint $File)) {
                        $fingerprintMatches = $false
                        $fingerprintReason = "SOURCE_CONTENT_CHANGED_SAME_SIZE_SAME_MTIME"
                    }
                }
                $manifestFfmpegVersion = [string](Get-ObjectField $existingManifest "ffmpegVersion" "")
                if ($manifestFfmpegVersion -ne [string]$script:FFmpegVersion) {
                    # Log the provenance drift once per batch; every other file would repeat it.
                    if (-not $script:FfmpegVersionDriftLogged) {
                        Write-Log "已有输出由不同 FFmpeg 版本生成（清单：$manifestFfmpegVersion）；参数与源指纹一致，仍视为有效（本条仅记录一次）：$dest" "INFO" "existing-ffmpeg-version-differs" @{ source=$File.FullName; output=$dest; manifestFfmpegVersion=$manifestFfmpegVersion; currentFfmpegVersion=[string]$script:FFmpegVersion }
                        $script:FfmpegVersionDriftLogged = $true
                    }
                }
                if ([string](Get-ObjectField $existingManifest "kitVersion" "") -ne $script:ManifestSchemaVersion) {
                    $status = "SKIPPED_STALE_EXISTING"
                    $skipReason = "OUTPUT_MANIFEST_VERSION_REQUIRES_REVALIDATION"
                    Write-Log "已有输出来源清单来自旧版本；需要使用 -Overwrite 重新压制并建立 V$($script:ManifestSchemaVersion) 清单：$dest" "WARN" "file-skip-old-manifest" @{ source=$File.FullName; output=$dest; status=$status; index=$Index; total=$Total }
                } elseif (-not $outputStructureMatches) {
                    $status = "SKIPPED_INVALID_EXISTING"
                    $skipReason = "OUTPUT_STRUCTURE_DOES_NOT_MATCH_PROVENANCE_SIDECAR"
                    Write-Log "目标文件可读取，但编码/尺寸/位深/时长/字节数与来源清单不一致；不会自动覆盖：$dest" "ERROR" "file-skip-invalid-structure" @{ source=$File.FullName; output=$dest; status=$status; index=$Index; total=$Total }
                } elseif ($manifestMatches -and -not $fingerprintMatches) {
                    $status = "SKIPPED_STALE_EXISTING"
                    $skipReason = $fingerprintReason
                    $contentChangedHint = if ($fingerprintReason -eq "SOURCE_CONTENT_CHANGED_SAME_SIZE_SAME_MTIME") { "大小与修改时间都相同，SHA-256 不同" } else { "清单缺少源 SHA-256，无法证明是本源产物" }
                    Write-Log "目标文件与当前源文件的内容指纹不一致（$contentChangedHint）；不会自动覆盖，使用 -Overwrite 重新压制：$dest" "WARN" "file-skip-content-changed" @{ source=$File.FullName; output=$dest; status=$status; index=$Index; total=$Total; fingerprintMode=$resumeFingerprint; reason=$fingerprintReason }
                } elseif ($manifestMatches) {
                    $existingDecodePassed = $true
                    $existingDecodeTimeout = $false
                    if ($VerifyExistingDecode) {
                        $existingVerifyLimit = Resolve-StageTimeout -Configured $VerifyTimeoutSeconds -DurationSeconds ([double]$duration) -Factor 1.5 -Minimum 120
                        Write-Log "对已存在的匹配输出执行完整解码验证：$dest" "INFO" "existing-decode-verify-start" @{ source=$File.FullName; output=$dest; verifyTimeoutSeconds=$existingVerifyLimit; configured=$VerifyTimeoutSeconds }
                        $existingDecode = Invoke-LoggedNative $script:FFmpeg @("-nostdin","-v","error","-xerror","-i",$dest,"-map","0:v:0","-map","0:a?","-f","null","NUL") $script:LogFile -TimeoutSeconds $existingVerifyLimit
                        if ($existingDecode.TimedOut) {
                            $existingDecodePassed = $false
                            $existingDecodeTimeout = $true
                            Write-Log "已有输出的完整解码验证超时（$existingVerifyLimit 秒），疑似坏盘/网盘断连：$dest" "ERROR" "existing-decode-verify-timeout" @{ source=$File.FullName; output=$dest; verifyTimeoutSeconds=$existingVerifyLimit; configured=$VerifyTimeoutSeconds }
                        } elseif ($existingDecode.ExitCode -ne 0) {
                            $existingDecodePassed = $false
                        }
                    }
                    if ($existingDecodePassed) {
                        # Populate output byte metrics for verified existing files. This lets
                        # resume-run summaries report the output corpus instead of 0 bytes.
                        $outBytes = [double]$expectedBytes
                        $outMB = [math]::Round($outBytes / 1MB, 2)
                        if ($sourceBytes -gt 0 -and $outBytes -gt 0) {
                            $ratio = [math]::Round($sourceBytes / $outBytes, 3)
                            $reduction = [math]::Round((1 - ($outBytes / $sourceBytes)) * 100, 2)
                            $largerThanSource = $outBytes -gt $sourceBytes
                        }
                        $duration = $existingDuration
                        $width = [int](Get-ObjectField $existingManifest "sourceWidth" 0)
                        $height = [int](Get-ObjectField $existingManifest "sourceHeight" 0)
                        $manifestDisplayWidth = [int](Get-ObjectField $existingManifest "sourceDisplayWidth" 0)
                        $manifestDisplayHeight = [int](Get-ObjectField $existingManifest "sourceDisplayHeight" 0)
                        if ($manifestDisplayWidth -gt 0 -and $manifestDisplayHeight -gt 0) {
                            $displayWidth = $manifestDisplayWidth
                            $displayHeight = $manifestDisplayHeight
                            $rotation = Convert-ToInvariantDouble (Get-ObjectField $existingManifest "sourceRotation" 0)
                        } else {
                            # Legacy (V3.9 and older) manifest: re-probe the source rather than
                            # substituting coded dimensions, otherwise an anamorphic 1280x720
                            # SAR 2:1 output is reported as HD on resume but QHD on first encode.
                            try {
                                $resumeProbe = Get-Probe $File.FullName
                                $resumeVideo = @((Get-ObjectField $resumeProbe "streams" @()) | Where-Object {
                                    [string](Get-ObjectField $_ "codec_type" "") -eq "video" -and
                                    [int](Get-ObjectField (Get-ObjectField $_ "disposition") "attached_pic" 0) -ne 1
                                } | Select-Object -First 1)
                                if ($resumeVideo.Count -gt 0) {
                                    $resumeGeometry = Get-DisplayGeometry $resumeVideo[0]
                                    $width = [int]$resumeGeometry.Width
                                    $height = [int]$resumeGeometry.Height
                                    $displayWidth = [int]$resumeGeometry.DisplayWidth
                                    $displayHeight = [int]$resumeGeometry.DisplayHeight
                                    $rotation = [double]$resumeGeometry.Rotation
                                }
                            } catch {
                                Write-Log "旧清单缺少显示尺寸，重新探测源失败，暂按编码尺寸归类：$dest | $($_.Exception.Message)" "WARN" "resume-geometry-probe-failed" @{ source=$File.FullName; output=$dest }
                            }
                        }
                        if ($displayWidth -le 0 -or $displayHeight -le 0) { $displayWidth = $width; $displayHeight = $height }
                        $outputWidth = $existingOutputWidth
                        $outputHeight = $existingOutputHeight
                        $resolutionClass = Get-ResolutionClass $displayWidth $displayHeight
                        $outputResolutionClass = Get-ResolutionClass $outputWidth $outputHeight
                        # Verification tier of the existing output: what was proven back then,
                        # plus what was just proven now with -VerifyExistingDecode.
                        $manifestFullDecode = Get-ObjectField $existingManifest "fullDecodeVerified" $null
                        $validationLevel =
                            if ($VerifyExistingDecode) { "FULL_DECODE" }
                            elseif ($null -eq $manifestFullDecode) { "UNKNOWN" }
                            elseif ([bool]$manifestFullDecode) { "FULL_DECODE" }
                            else { "STRUCTURE_ONLY" }
                        if ($duration -gt 0) { $outBitrateMbps = [math]::Round(($outBytes * 8 / $duration) / 1000000, 3) }
                        $outputPixelFormat = $existingOutputPixFmt
                        $outputProfile = [string](Get-ObjectField $existingVideo[0] "profile" "")
                        $bitDepth = if ($existingOutputPixFmt -match "(?i)(10|12|14|16)") { [int]([regex]::Match($existingOutputPixFmt, "(10|12|14|16)").Value) } else { 8 }
                        $audioCount = $existingAudioCount
                        $subtitleCount = $existingSubtitleCount
                        # ---- V3.24.0 封面复用判定（§5.5） ----
                        # 封面不是复用键：参数变了只提醒，不重压；旧清单没有封面字段也照常复用，
                        # 否则升级到 V3.24.0 会把整库打到 SKIPPED_STALE_EXISTING / 全量重压。
                        $manifestThumbMode = [string](Get-ObjectField $existingManifest "thumbnailMode" "")
                        $manifestThumbStatus = [string](Get-ObjectField $existingManifest "thumbnailStatus" "")
                        $manifestThumbSource = [string](Get-ObjectField $existingManifest "thumbnailSource" "")
                        $manifestThumbHash = [string](Get-ObjectField $existingManifest "thumbnailParamHash" "")
                        $wantsThumbnail = (-not [string]::IsNullOrEmpty($thumbnailMode)) -and $thumbnailMode -ne "none"
                        if (-not [string]::IsNullOrEmpty($manifestThumbMode)) {
                            $thumbMode = $manifestThumbMode
                            $thumbSource = if ($manifestThumbSource) { $manifestThumbSource } else { "none" }
                            $thumbStatus = if ($manifestThumbStatus) { $manifestThumbStatus } else { "none" }
                            $thumbBytes = [long](Get-ObjectField $existingManifest "thumbnailBytes" 0)
                            $thumbWidth = [int](Get-ObjectField $existingManifest "thumbnailWidth" 0)
                            $thumbHeight = [int](Get-ObjectField $existingManifest "thumbnailHeight" 0)
                            if ($wantsThumbnail -and $manifestThumbStatus -eq "created" -and $manifestThumbHash -and $manifestThumbHash -ne $currentThumbnailParamHash) {
                                Write-Log "已有输出带封面，但封面参数（尺寸/质量/取帧位置）与清单记录不同；V3.24.0 不重压、不补写，按原样复用。需要新封面时用 -Overwrite 或回填脚本：$dest" "WARN" "thumbnail-params-changed" @{ source=$File.FullName; output=$dest; manifestMode=$manifestThumbMode; requestedMode=$thumbnailMode; manifestThumbnailParamHash=$manifestThumbHash; currentThumbnailParamHash=$currentThumbnailParamHash }
                            } elseif ($wantsThumbnail -and $manifestThumbStatus -eq "failed" -and $thumbnailMode -in @("auto","frame")) {
                                Write-Log "已有输出上次封面生成失败；本次直接复用、不自动重试（避免每次续跑都重复取帧）。需要封面时用 -Overwrite：$dest" "WARN" "thumbnail-failed-existing" @{ source=$File.FullName; output=$dest; manifestMode=$manifestThumbMode; requestedMode=$thumbnailMode }
                            }
                        } elseif ($wantsThumbnail) {
                            $thumbMode = ""
                            $thumbStatus = "none"
                            $thumbSource = "none"
                            Write-Log "已有输出是 V3.24.0 之前的产物、没有封面；按参数复用、不重压。需要封面时对该文件用 -Overwrite，或用 Add-VideoThumbnail.ps1 回填：$dest" "INFO" "output-without-thumbnail" @{ source=$File.FullName; output=$dest; requestedMode=$thumbnailMode }
                            $script:ThumbnailMissingCount++
                        }
                        $status = "SKIPPED_EXISTS"
                        $skipReason = if ($VerifyExistingDecode) { "SOURCE_MANIFEST_AND_FULL_DECODE_MATCH" } else { "SOURCE_AND_ENCODING_MANIFEST_MATCH" }
                        Write-Log "跳过（源文件指纹、输出结构及压制参数与清单一致）：$dest" "INFO" "file-skip" @{ source=$File.FullName; output=$dest; status=$status; index=$Index; total=$Total; outputBytes=$outBytes; reductionPercent=$reduction; compressionRatio=$ratio; fullDecodeVerified=[bool]$VerifyExistingDecode; validationLevel=$validationLevel } -Key -Tone note
                    } else {
                        $status = "SKIPPED_INVALID_EXISTING"
                        $skipReason = if ($existingDecodeTimeout) { "EXISTING_OUTPUT_DECODE_VERIFY_TIMEOUT" } else { "EXISTING_OUTPUT_FULL_DECODE_FAILED" }
                        Write-Log "已有输出完整解码失败；不会自动覆盖，请检查后使用 -Overwrite：$dest" "ERROR" "existing-decode-verify-failed" @{ source=$File.FullName; output=$dest; status=$status }
                    }
                } else {
                    $status = "SKIPPED_STALE_EXISTING"
                    $skipReason = "SOURCE_OR_ENCODING_SETTINGS_CHANGED"
                    Write-Log "目标文件与当前源文件/压制参数不匹配；不会自动覆盖，使用 -Overwrite 重新压制：$dest" "WARN" "file-skip-stale" @{ source=$File.FullName; output=$dest; status=$status; index=$Index; total=$Total } -Key -Tone warn
                }
            }
        } catch {
            $skipReason = "EXISTING_OUTPUT_UNREADABLE_OR_MANIFEST_INVALID: $($_.Exception.Message)"
            $status = "SKIPPED_INVALID_EXISTING"
            Write-Log "目标文件或来源清单无法验证；不会自动覆盖，请检查后使用 -Overwrite：$dest | $($_.Exception.Message)" "ERROR"
        }
    $metrics = @{}
    foreach ($metricName in @("outBytes","outMB","ratio","reduction","largerThanSource","duration","width","height","displayWidth","displayHeight","rotation","outputWidth","outputHeight","resolutionClass","outputResolutionClass","validationLevel","outBitrateMbps","outputPixelFormat","outputProfile","bitDepth","audioCount","subtitleCount","thumbMode","thumbSource","thumbBytes","thumbStatus","thumbWidth","thumbHeight")) {
        $metricValue = Get-Variable -Name $metricName -ValueOnly
        if ($null -ne $metricValue) { $metrics[$metricName] = $metricValue }
    }
    return [pscustomobject]@{ Status = $status; SkipReason = $skipReason; Metrics = $metrics }
}


function Invoke-One([System.IO.FileInfo]$File, [int]$Index = 1, [int]$Total = 1) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $encodeTimer = $null
    # Same derivation as Assert-NoOutputCollision; do not duplicate the naming rule here.
    $target = Get-OutputTarget $File
    $base = $target.Base
    $dest = ""; $temp = ""; $fileLogPath = ""; $manifestPath = ""
    $outputMutex = $null; $ownsOutputMutex = $false
    $status = "FAILED"
    $errorText = ""
    $skipReason = ""
    $sourceBytes = 0.0
    $sourceLastWriteUtcTicks = 0L
    $srcMB = 0.0
    $outMB = 0.0; $outBytes = 0.0; $ratio = 0.0; $reduction = 0.0; $width = 0; $height = 0
    $fps = 0.0; $duration = 0.0; $encodeSeconds = 0.0; $realTimeFactor = 0.0; $encodeFPS = 0.0; $encodedFrameCount = 0L
    $outBitrateMbps = 0.0; $outVideoBitrateMbps = 0.0; $sourceVideoBitrateMbps = 0.0
    $sourceBitrateBasis = "unavailable"
    $sourceCodec = ""; $pixelFormat = ""; $audioCount = 0; $subtitleCount = 0
    # Initialize every value consumed by finally/reporting: strict mode must not mask the original error.
    $rotation = 0.0; $displayWidth = 0; $displayHeight = 0; $displaySar = 1.0
    $resolutionClass = ""; $outputResolutionClass = ""; $validationLevel = ""; $outputWidth = 0; $outputHeight = 0
    $probeTimedOut = $false
    # V3.29.112：HDR 只读标注。三个值只进 CSV/清单/事件，不进 encoderParamHash，也不改画面；
    # 在这里先给默认值，早期失败（探测超时、非媒体文件）的行也要能写出这三列。
    $hdrKind = ""; $hdrMasterDisplay = ""; $hdrMaxCll = ""
    $catchRan = $false
    $sourceSha256 = ""
    $sourceShaTask = $null
    $bitDepth = 0; $chromaSubsampling = ""; $outputPixelFormat = ""; $outputProfile = ""
    $transfer = ""; $primaries = ""; $colorSpace = ""; $codecTag = ""; $rawBits = 0
    $transferTagDropped = $false
    $largerThanSource = $false
    $requestedEncoder = $Encoder
    $actualEncoder = $Encoder
    $estimatedEncodeSeconds = 0.0; $estimateRealtimeFactor = 0.0; $estimateSampleElapsedSeconds = 0.0; $estimatedOutputBytes = 0.0; $estimatedReductionPercent = 0.0
    $estimatedBatchRemainingSeconds = 0.0; $estimatedBatchFinishAt = ""; $estimateCountedInBatchTotal = $false
    # V3.29.103：按上一个文件的越线情况决定本文件要不要降档。必须在 $currentEncoderParamHash
    # 与 $requested* 之前落定——清单里的 crf/QP、CSV、ffmpeg 参数三处必须读同一个值，否则续跑判定
    # 与产物参数会对不上。降档值的语义是"请求参数"：这份产物就是按这个质量做的。
    if ($GpuUtilDownshift) {
        $highInLastFile = ($script:GpuUtilHighCount - $script:GpuUtilHighCountAtFileStart) -gt 0
        $downshiftState = Get-GpuDownshiftUpdate -HighInFile $highInLastFile -Streak $script:GpuDownshiftStreak `
            -Steps $script:GpuDownshiftSteps -AfterFiles $GpuUtilDownshiftAfterFiles -MaxSteps $GpuUtilDownshiftMaxSteps
        $script:GpuDownshiftStreak = $downshiftState.Streak
        $script:GpuDownshiftSteps = $downshiftState.Steps
        $script:GpuUtilHighCountAtFileStart = $script:GpuUtilHighCount
        # V3.29.106：降档是"持久偏移"，不是"触发那一次加一次"。
        # $AmfQpI/$AmfQpP/$CRF 在 Invoke-One 里是局部变量，每调用一次都从脚本级基线重新读，所以偏移必须
        # 每个文件都按"累计档数 × 每档步长"重算；写在 Downshifted 分支里只有触发那个文件生效，
        # 下一个文件就退回基线（真机 4K 长片实测：第 2 档仍是 QP 28/30、再下个文件退回 24/26）。
        if ($script:GpuDownshiftSteps -gt 0) {
            $downshiftQpOffset = $script:GpuDownshiftSteps * $GpuUtilDownshiftQpStep
            $downshiftCrfOffset = $script:GpuDownshiftSteps * $GpuUtilDownshiftCrfStep
            $AmfQpI = [math]::Min(51, [int]$AmfQpI + $downshiftQpOffset)
            $AmfQpP = [math]::Min(51, [int]$AmfQpP + $downshiftQpOffset)
            $CRF = [math]::Min(51, [int]$CRF + $downshiftCrfOffset)
        }
        if ($downshiftState.Downshifted) {
            $script:GpuDownshiftCount++
            Write-Log ("连续 {0} 个文件 GPU 占用越线，对后续文件降档第 {1}/{2} 档：AMF QP {3}/{4}、x265 CRF {5} | 本文件 {6}/{7}" -f $GpuUtilDownshiftAfterFiles,$script:GpuDownshiftSteps,$GpuUtilDownshiftMaxSteps,$AmfQpI,$AmfQpP,$CRF,$Index,$Total) "WARN" "gpu-util-downshift" @{ source=$File.FullName; index=$Index; total=$Total; steps=$script:GpuDownshiftSteps; maxSteps=$GpuUtilDownshiftMaxSteps; amfQpI=$AmfQpI; amfQpP=$AmfQpP; crf=$CRF } -Key -Tone warn
        }
    }
    $currentEncoderParamHash = Get-StringSha256 (Get-EncoderParamSignature $Encoder $X265Pools $X265FrameThreads $CRF $Profile $AmfRateControl ([bool]$AmfVbaq) ([bool]$AmfPreAnalysis) $AmfQuality $AmfQpI $AmfQpP)
    # V3.29.12：低收益重试会就地抬高 $CRF/$AmfQpI/$AmfQpP。清单里的 crf 与 encoderParamHash 必须仍是"请求值"，
    # 否则同参数续跑会把重试产物判成 SKIPPED_STALE_EXISTING（x265 比对 crf，auto 比对重算的指纹）；
    # 实际生效的值另记在 effectiveCrf / amfQpI / amfQpP。
    $requestedCrf = [int]$CRF; $requestedAmfQpI = [int]$AmfQpI; $requestedAmfQpP = [int]$AmfQpP
    $scaleFilter = ""; $needScale = $false; $sourceColorRange = ""
    # 封面临时文件路径：finally 里无条件引用，必须先初始化（strict mode 下未定义会盖掉原始异常）。
    $thumbCoverPath = ""; $thumbSource = "none"; $thumbStatus = "none"; $thumbBytes = 0L
    $thumbWidth = 0; $thumbHeight = 0; $thumbMode = [string]$Thumbnail
    # V3.29.11：-CoverPolicy 只在 -Thumbnail auto 时改写"源有封面怎么办"，其余取值原样透传。
    # 落到 effectiveThumbnail 上再参与指纹/清单/封面决策，既有清单口径（thumbnailParamHash）不变。
    $effectiveThumbnail = if ($Thumbnail -eq "auto" -and $CoverPolicy -eq "overwrite") { "frame" } else { [string]$Thumbnail }
    $thumbMode = [string]$effectiveThumbnail
    # 封面指纹独立于 encoderParamHash（D2）：改封面参数只影响封面决策与 WARN，不触发重压。
    $currentThumbnailParamHash = Get-StringSha256 (Get-ThumbnailParamSignature $effectiveThumbnail $ThumbnailPercent $ThumbnailMaxEdge $ThumbnailQuality)


    try {
        # Snapshot the source before creating the matching output subtree. This keeps source-size
        # statistics available even when a destination subdirectory cannot be created.
        $File.Refresh()
        if (-not $File.Exists) { throw "扫描后源文件已不存在：$($File.FullName)" }
        $sourceBytes = [double]$File.Length
        $sourceLastWriteUtcTicks = [long]$File.LastWriteTimeUtc.Ticks
        $srcMB = [math]::Round($sourceBytes / 1MB, 2)
        # The current file's remaining time is tracked separately in the progress loop.
        $script:PendingSourceBytes = [math]::Max(0.0, [double]$script:PendingSourceBytes - $sourceBytes)


        # Resolve/create per-source output paths inside the guarded block: an inaccessible output
        # subdirectory must be recorded as a per-file failure, not abort the whole batch.
        $relative = $target.RelativePath
        $destDir = $target.DestDir
        # -Plan 是"只报告、不落盘"：不建输出子目录，避免干跑在归档树上留下空目录。
        if (-not $Plan) { [void][IO.Directory]::CreateDirectory($destDir) }
        $dest = $target.Dest
        $temp = $target.Temp
        # 登记临时产物：被队列强杀时本脚本的 finally 不会执行，只有登记过的路径能被队列安全清掉。
        # 只登记 *.partial* 命名的路径，队列侧还会再校验一次文件名，绝不按通配扫描删文件。
        Register-QueueTemp -Path $temp
        $fileLogName = ("{0:D5}_{1}.ffmpeg.log" -f $Index, ($base -replace '[^\w\.-]','_'))
        $fileLogPath = Join-Path $script:FfmpegLogDir $fileLogName
        $manifestPath = $target.Manifest


        # A named mutex prevents two PowerShell processes from writing the same output/temp file.
        $hashProvider = [Security.Cryptography.SHA256]::Create()
        try {
            $destHashBytes = $hashProvider.ComputeHash([Text.Encoding]::UTF8.GetBytes($dest.ToLowerInvariant()))
            $destHash = ([BitConverter]::ToString($destHashBytes)).Replace("-","")
        } finally { $hashProvider.Dispose() }
        # Global\ spans the whole machine (Task Scheduler vs interactive session); Local\ only
        # spans one logon session. Accounts without SeCreateGlobalPrivilege fall back to Local
        # instead of failing the file outright.
        $mutexName = "Global\FFmpegBatch_" + $destHash
        try {
            $outputMutex = [System.Threading.Mutex]::new($false, $mutexName)
        } catch {
            $mutexName = "Local\FFmpegBatch_" + $destHash
            Write-Log "无法创建全局互斥体（$($_.Exception.Message)），退回登录会话级 Local 互斥：$dest" "WARN" "mutex-global-fallback" @{ source=$File.FullName; output=$dest }
            $outputMutex = [System.Threading.Mutex]::new($false, $mutexName)
        }
        try { $ownsOutputMutex = $outputMutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $ownsOutputMutex = $true }
        if (-not $ownsOutputMutex) {
            $status = "SKIPPED_LOCKED"
            $skipReason = "OUTPUT_IS_BEING_PROCESSED_BY_ANOTHER_INSTANCE"
            Write-Log "跳过（另一个 FFmpeg 批处理实例正在处理同一目标）：$dest" "WARN" "file-skip-locked" @{ source=$File.FullName; output=$dest; status=$status; index=$Index; total=$Total }
            return
        }


        # V3.29.16：没有清单的同名产物不再让整批终止（见 Assert-NoOutputCollision），也绝不因为
        # -Overwrite 就覆盖它：那个文件可能是用户真正的 HEVC 源（movie.mp4 旁边的 movie.hevc.mp4），
        # 整批重压时被顺手换掉就是不可逆的数据丢失。逐文件跳过，出路是"只删这一个文件后重跑"。
        # V3.29.17：-ReplaceUntracked 是这条路唯一的显式放行——它替用户承担"这个文件不是源"的判断，
        # 只对当前文件生效（同批其它文件照旧跳过），发布仍走临时文件 + 原子替换，失败会回滚。
        $untrackedExisting = $script:SourceOutputMode -and (Test-Path -LiteralPath $dest) -and
            -not (Test-Path -LiteralPath (Get-ExistingManifestPath $dest $manifestPath))
        $replaceUntrackedHere = $untrackedExisting -and [bool]$ReplaceUntracked
        if ($untrackedExisting -and $script:ManifestChainState -eq 'conflict') {
            # V3.29.59：矛盾清单不算"没有清单"的另一种运气——先说清为什么不认，再走原来的出路。
            $skipReason = "EXISTING_OUTPUT_MANIFESTS_CONFLICT"
            Write-Log "目标文件的多份来源清单互相矛盾（$($script:ManifestChainConflict)）；按未托管处理（即使给了 -Overwrite 也不覆盖）：$dest" "WARN" "file-skip-manifest-conflict" @{ source=$File.FullName; output=$dest; detail=$script:ManifestChainConflict; index=$Index; total=$Total }
        }
        if ($untrackedExisting -and -not $replaceUntrackedHere -and $Overwrite) {
            $status = "SKIPPED_UNTRACKED_EXISTING"
            if ($skipReason -ne "EXISTING_OUTPUT_MANIFESTS_CONFLICT") { $skipReason = "EXISTING_OUTPUT_HAS_NO_PROVENANCE_SIDECAR" }
            Write-Log "目标文件缺少本工程来源清单，即使给了 -Overwrite 也不覆盖（可能是同名源文件）；确认要重压时只删除这一个输出文件后重跑，或显式加 -ReplaceUntracked：$dest" "WARN" "file-skip-untracked-overwrite" @{ source=$File.FullName; output=$dest; status=$status; index=$Index; total=$Total }
            return
        }
        if ($replaceUntrackedHere) {
            Write-Log "按 -ReplaceUntracked 替换没有来源清单的同名产物（源文件不动）：$dest" "WARN" "file-replace-untracked" @{ source=$File.FullName; output=$dest; status="REPLACING_UNTRACKED"; index=$Index; total=$Total }
        }
        $overwriteThisFile = [bool]$Overwrite -or $replaceUntrackedHere

        if ((Test-Path -LiteralPath $dest) -and -not $overwriteThisFile) {
            $existing = Test-ExistingOutput -File $File -Dest $dest -ManifestPath $manifestPath -SourceBytes ([long]$sourceBytes) -CurrentEncoderParamHash ([string]$currentEncoderParamHash) -CurrentThumbnailParamHash ([string]$currentThumbnailParamHash) -ThumbnailMode ([string]$effectiveThumbnail) -ResumeFingerprint $ResumeFingerprint -Index $Index -Total $Total
            if ($null -ne $existing.Status) { $status = $existing.Status }
            if ($null -ne $existing.SkipReason) { $skipReason = $existing.SkipReason }
            foreach ($metricName in $existing.Metrics.Keys) { Set-Variable -Name $metricName -Value $existing.Metrics[$metricName] }
            return
        }


        $requestedRateControl = if ($Encoder -eq "auto") { "AUTO(per-file AMF/CRF)" } elseif ($Encoder -eq "amf-hevc") { if ($AmfRateControl -eq "qvbr") { "QVBR" } else { "CQP" } } else { "CRF" }
        Write-Log "开始：$($File.FullName) | Profile=$Profile | 请求编码器=$Encoder | 速率控制策略=$requestedRateControl | 文件 $Index/$Total" "INFO" "file-start" @{ source=$File.FullName; output=$dest; index=$Index; total=$Total; sourceBytes=$File.Length; requestedEncoder=$Encoder; requestedRateControl=$requestedRateControl; amfQuality=$AmfQuality; amfQpI=$AmfQpI; amfQpP=$AmfQpP; amfVbaq=[bool]$AmfVbaq; amfPreAnalysis=[bool]$AmfPreAnalysis }
        # Bind the manifest to the bytes we are about to encode, not to whatever is on disk when the
        # encode finishes. The hash itself starts just before ffmpeg and is joined before publishing,
        # so Publish-Output still gets a value to re-check (the only way to catch a same-size,
        # same-mtime rewrite happening mid-encode).
        $probe = Get-Probe $File.FullName
        $probeStreams = @(Get-ObjectField $probe "streams" @())
        $v = Get-PrimaryVideoStream $probeStreams
        if ($null -eq $v) { throw "没有可用的视频流（可能只有封面图）" }
        $width = [int](Get-ObjectField $v "width" 0); $height = [int](Get-ObjectField $v "height" 0)
        $fps = Convert-Fraction ([string](Get-ObjectField $v "avg_frame_rate"))
        if ($fps -le 0) { $fps = Convert-Fraction ([string](Get-ObjectField $v "r_frame_rate")) }
        $duration = Convert-ToInvariantDouble (Get-ObjectField (Get-ObjectField $probe "format") "duration")
        if ($duration -le 0) { $duration = Convert-ToInvariantDouble (Get-ObjectField $v "duration") }
        if ($duration -le 0) {
            $durationTs = Convert-ToInvariantDouble (Get-ObjectField $v "duration_ts")
            $timeBaseSeconds = Convert-Fraction ([string](Get-ObjectField $v "time_base" "0/0"))
            if ($durationTs -gt 0 -and $timeBaseSeconds -gt 0) { $duration = $durationTs * $timeBaseSeconds }
        }
        $sourceCodec = [string](Get-ObjectField $v "codec_name" "")
        $pixelFormat = [string](Get-ObjectField $v "pix_fmt" "")
        $audioStreams = @($probeStreams | Where-Object { [string](Get-ObjectField $_ "codec_type" "") -eq "audio" })
        $audioCount = $audioStreams.Count
        $textSubtitleCodecs = @("subrip","srt","ass","ssa","webvtt","mov_text","text")
        $subStreams = @($probeStreams | Where-Object { [string](Get-ObjectField $_ "codec_type" "") -eq "subtitle" -and $textSubtitleCodecs -contains [string](Get-ObjectField $_ "codec_name" "") })
        $subtitleCount = $subStreams.Count
        # MP4 cannot carry every source stream. Count what is intentionally left behind so the
        # drop is visible at runtime instead of only in the README.
        $allVideoStreams = @($probeStreams | Where-Object { [string](Get-ObjectField $_ "codec_type" "") -eq "video" })
        $coverStreamCount = @($allVideoStreams | Where-Object { [int](Get-ObjectField (Get-ObjectField $_ "disposition") "attached_pic" 0) -eq 1 }).Count
        $extraVideoCount = [math]::Max(0, $allVideoStreams.Count - $coverStreamCount - 1)
        $allSubtitleCount = @($probeStreams | Where-Object { [string](Get-ObjectField $_ "codec_type" "") -eq "subtitle" }).Count
        $bitmapSubtitleCount = [math]::Max(0, $allSubtitleCount - $subtitleCount)
        $dataStreamCount = @($probeStreams | Where-Object { [string](Get-ObjectField $_ "codec_type" "") -eq "data" }).Count
        $attachmentCount = @($probeStreams | Where-Object { [string](Get-ObjectField $_ "codec_type" "") -eq "attachment" }).Count
        if (($extraVideoCount + $bitmapSubtitleCount + $dataStreamCount + $attachmentCount) -gt 0) {
            Write-Log ("将丢弃未映射流：额外视频 {0}、位图/非文本字幕 {1}、data {2}、附件 {3} | {4}" -f $extraVideoCount,$bitmapSubtitleCount,$dataStreamCount,$attachmentCount,$File.FullName) "INFO" "streams-dropped" @{ source=$File.FullName; extraVideoStreams=$extraVideoCount; bitmapSubtitles=$bitmapSubtitleCount; dataStreams=$dataStreamCount; attachments=$attachmentCount; coverStreams=$coverStreamCount }
        }


        $streamBitrate = Convert-ToInvariantDouble (Get-ObjectField $v "bit_rate")
        $containerBitrate = Convert-ToInvariantDouble (Get-ObjectField (Get-ObjectField $probe "format") "bit_rate")
        if ($streamBitrate -gt 0) {
            $sourceVideoBitrateMbps = [math]::Round(($streamBitrate / 1000000), 3)
            $sourceBitrateBasis = "video_stream"
        } elseif ($containerBitrate -gt 0) {
            $sourceVideoBitrateMbps = [math]::Round(($containerBitrate / 1000000), 3)
            $sourceBitrateBasis = "container_total_fallback"
        }


        # Detect display rotation before classification/scaling. FFmpeg autorotates by default.
        $sideDataList = Get-ObjectField $v "side_data_list" @()
        $geometry = Get-DisplayGeometry $v
        $rotation = $geometry.Rotation
        $sar = $geometry.Sar
        $displaySar = $geometry.DisplaySar
        $displayWidth = $geometry.DisplayWidth
        $displayHeight = $geometry.DisplayHeight
        $displayAspect = $geometry.DisplayAspect
        # Resolution class is finalized after SAR is applied, so anamorphic 1440x1080
        # with SAR 4:3 is reported as a 1920x1080 display frame, not 1440x1080.
        # Do this before HDR/format/interlace/HEVC skips: skipped rows must still carry a
        # ResolutionClass for CSV, summary.resolutionBreakdown and Search-Logs -ResolutionClass.
        $resolutionClass = [string]$geometry.ResolutionClass


        $transfer = [string](Get-ObjectField $v "color_transfer" "")
        $primaries = [string](Get-ObjectField $v "color_primaries" "")
        $colorSpace = [string](Get-ObjectField $v "color_space" "")
        $rawBits = 0
        $rawBitsValue = Get-ObjectField $v "bits_per_raw_sample"
        if ($null -ne $rawBitsValue) { [void][int]::TryParse([string]$rawBitsValue, [ref]$rawBits) }
        $sideDataText = if ($sideDataList) { $sideDataList | ConvertTo-Json -Compress -Depth 5 } else { "" }
        $codecTag = [string](Get-ObjectField $v "codec_tag_string" "")
        $sourceProfile = [string](Get-ObjectField $v "profile" "")
        $isDolbyVision = ($codecTag -in @("dvhe","dvh1")) -or ($sourceProfile -match "(?i)dolby vision|dovi") -or ($sideDataText -match "(?i)DOVI|Dolby Vision")
        # BT.2020 primaries alone do not prove HDR: BT.2020 SDR is valid. Detect HDR from transfer function or HDR side data.
        $hasHdrTransfer = $transfer -in @("smpte2084","arib-std-b67")
        $hasHdrSideData = $sideDataText -match "(?i)mastering display metadata|content light level metadata|dovi configuration"
        # HDR10 (PQ + BT.2020 + 10-bit 4:2:0) can be passed through: the same VUI tags travel to x265 and
        # the mastering/CLL SEI is re-emitted from the source values. Everything else still skips, because
        # Dolby Vision needs RPU pass-through and HLG has not been measured on this kit.
        $hdr10PixelFormats = @("yuv420p10le","yuv420p10be","p010le","p010be")
        $hdrFormat = ""
        if ($isDolbyVision) { $hdrFormat = "dolby-vision" }
        elseif ($transfer -eq "smpte2084") { $hdrFormat = "hdr10" }
        elseif ($transfer -eq "arib-std-b67") { $hdrFormat = "hlg" }
        elseif ($hasHdrSideData) { $hdrFormat = "hdr-side-data-only" }
        $hdr10PassThrough = ($hdrFormat -eq "hdr10") -and ($primaries -eq "bt2020") -and ($pixelFormat -in $hdr10PixelFormats)
        $looksHDR = $hdrFormat -ne ""
        $knownSdrTransfers = @("bt709","bt470m","bt470bg","smpte170m","smpte240m","gamma22","gamma28","linear","iec61966-2-1","iec61966-2-4","bt1361e","bt2020-10","bt2020-12")
        $ambiguousBt2020 = ($primaries -eq "bt2020") -and (-not $looksHDR) -and ($transfer -notin $knownSdrTransfers)
        $hdrMasterDisplay = ""
        $hdrMaxCll = ""
        $hdrKind = if ($hdrFormat) { $hdrFormat } else { "sdr" }
        # V3.29.112：HDR 素材一律取一次 SEI 做只读标注（直通的、跳过的都标），SDR 不探。
        # 这一步只读、只记录：mastering/CLL 只喂 x265 参数与报告，不改画面、不进 encoderParamHash。
        if ($looksHDR) {
            $hdrSideData = Get-HdrSideData $File.FullName
            if ($null -ne $hdrSideData) {
                if ($hdrSideData.HasDolbyVision -and -not $isDolbyVision) { $isDolbyVision = $true }
                $hdrMasterDisplay = [string]$hdrSideData.MasterDisplay
                $hdrMaxCll = [string]$hdrSideData.MaxCll
            }
            # DV 配置藏在 SEI 里：transfer 是 PQ 但带 dovi configuration 时，标注按 DV 记。
            if ($isDolbyVision) { $hdrKind = "dolby-vision" }
            Write-Log ("HDR 只读标注：{0} | kind={1} pix_fmt={2} transfer={3} primaries={4} master-display={5} max-cll={6}" -f `
                (Split-Path -Leaf $File.FullName), $hdrKind, $pixelFormat, $transfer, $primaries, `
                $(if ($hdrMasterDisplay) { $hdrMasterDisplay } else { "缺失" }), `
                $(if ($hdrMaxCll) { $hdrMaxCll } else { "缺失" })) "INFO" "hdr-detected" @{
                source = $File.FullName; resolutionClass = $resolutionClass; hdrKind = $hdrKind
                pixelFormat = $pixelFormat; transfer = $transfer; primaries = $primaries; colorSpace = $colorSpace
                masterDisplay = $hdrMasterDisplay; maxCll = $hdrMaxCll
                hasMastering = [bool]($hdrMasterDisplay -ne ""); hasContentLight = [bool]($hdrMaxCll -ne "")
            }
        }
        if ($hdr10PassThrough) {
            if (-not $isDolbyVision) {
                $hdrDetail = @("pix_fmt=$pixelFormat","transfer=$transfer")
                if ($hdrMasterDisplay) { $hdrDetail += "master-display=$hdrMasterDisplay" } else { $hdrDetail += "master-display=缺失" }
                if ($hdrMaxCll) { $hdrDetail += "max-cll=$hdrMaxCll" } else { $hdrDetail += "max-cll=缺失" }
                Write-Log ("HDR10 直通（x265 Main10，PQ + BT.2020 + 10-bit）：重写 VUI 与 mastering/CLL SEI，不做色调映射：{0} | {1}" -f $File.FullName, ($hdrDetail -join " ")) "INFO" "hdr10-passthrough" @{ source=$File.FullName; resolutionClass=$resolutionClass; pixelFormat=$pixelFormat; transfer=$transfer; primaries=$primaries; colorSpace=$colorSpace; masterDisplay=$hdrMasterDisplay; maxCll=$hdrMaxCll; hasMastering=[bool]($hdrMasterDisplay -ne ""); hasContentLight=[bool]($hdrMaxCll -ne "") } -Key -Tone decision
            }
        }
        if ($looksHDR -and -not ($hdr10PassThrough -and -not $isDolbyVision)) {
            $hdrWhy = switch ($hdrFormat) {
                "dolby-vision" { "DOLBY_VISION_RPU_PASSTHROUGH_UNSUPPORTED" }
                "hlg" { "HLG_PASSTHROUGH_NOT_ENABLED" }
                "hdr10" { "HDR10_NOT_10BIT_420_OR_NOT_BT2020" }
                default { "HDR_SIDE_DATA_WITHOUT_PQ_TRANSFER" }
            }
            $skipReason = "HDR_OR_DOLBY_VISION: ${hdrWhy}: pix_fmt=$pixelFormat transfer=$transfer primaries=$primaries colorspace=$colorSpace codecTag=$codecTag"
            $status = "SKIPPED_HDR"
            Write-Log "保护性跳过 $hdrFormat 素材（$hdrWhy）：$($File.FullName) | $skipReason" "WARN" "file-skip-hdr" @{ source=$File.FullName; resolutionClass=$resolutionClass; pixelFormat=$pixelFormat; transfer=$transfer; primaries=$primaries; colorSpace=$colorSpace; hdrFormat=$hdrFormat; hdrSkipReason=$hdrWhy }
            return
        }
        if ($ambiguousBt2020) {
            $skipReason = "BT2020_PRIMARIES_WITH_UNKNOWN_OR_UNSUPPORTED_TRANSFER: transfer=$transfer"
            $status = "SKIPPED_AMBIGUOUS_BT2020"
            Write-Log "保护性跳过色彩标签不完整的 BT.2020 素材，需确认 SDR/HDR 后再处理：$($File.FullName) | $skipReason" "WARN" "file-skip-ambiguous-color" @{ source=$File.FullName; resolutionClass=$resolutionClass; pixelFormat=$pixelFormat; transfer=$transfer; primaries=$primaries; colorSpace=$colorSpace }
            return
        }


        # Resolve auto per source: RX 6650 XT AMF is the primary path for SDR 8-bit 4:2:0;
        # SDR 10-bit stays on x265 Main10 because this kit does not enable AMF 10-bit output.
        if ($requestedEncoder -eq "auto") {
            if ($pixelFormat -in @("yuv420p","yuvj420p","nv12")) { $actualEncoder = "amf-hevc"; $encoderWhy = "SDR 8-bit 4:2:0 → GPU" }
            elseif ($pixelFormat -in @("yuv420p10le","yuv420p10be","p010le","p010be")) { $actualEncoder = "x265"; $encoderWhy = "10-bit 4:2:0 → x265 Main10（AMF 不做 10-bit）" }
            else { $actualEncoder = "x265"; $encoderWhy = "非 8-bit 4:2:0 → x265" }
            Write-Log "编码器：$actualEncoder（$encoderWhy，pix_fmt=$pixelFormat）— $($File.Name)" "INFO" "encoder-auto-selected" @{ source=$File.FullName; requestedEncoder=$requestedEncoder; actualEncoder=$actualEncoder; pixelFormat=$pixelFormat; reason=$encoderWhy } -Key -Tone decision
        }

        # Only encode 4:2:0 SDR sources supported by the selected output profile.
        if ($pixelFormat -in @("yuv420p","yuvj420p","nv12")) {
            $bitDepth = 8
            $outputPixelFormat = "yuv420p"
            $outputProfile = "main"
            $chromaSubsampling = "4:2:0"
        } elseif ($pixelFormat -in @("yuv420p10le","yuv420p10be","p010le","p010be")) {
            $bitDepth = 10
            $chromaSubsampling = "4:2:0"
            if ($actualEncoder -eq "amf-hevc") {
                $skipReason = "AMF_10BIT_PATH_NOT_ENABLED_IN_THIS_KIT"
                $status = "SKIPPED_AMF_10BIT"
                Write-Log "保护性跳过 AMF 10-bit 输入；请使用默认 x265 Main10 模式：$($File.FullName)" "WARN" "file-skip-amf-10bit" @{ source=$File.FullName; resolutionClass=$resolutionClass; pixelFormat=$pixelFormat }
                return
            }
            $outputPixelFormat = "yuv420p10le"
            $outputProfile = "main10"
        } else {
            $skipReason = "UNSUPPORTED_PIXEL_FORMAT_OR_CHROMA: pix_fmt=$pixelFormat"
            $status = "SKIPPED_UNSUPPORTED_FORMAT"
            Write-Log "保护性跳过非 4:2:0 SDR 或不支持像素格式：$($File.FullName) | $skipReason" "WARN" "file-skip-format" @{ source=$File.FullName; resolutionClass=$resolutionClass; pixelFormat=$pixelFormat }
            return
        }
        $fieldOrder = [string](Get-ObjectField $v "field_order" "unknown")
        $deinterlaceFilter = ""
        $interlaceSource = "declared"
        $unknownFieldOrder = [string]::IsNullOrWhiteSpace($fieldOrder) -or $fieldOrder -eq "unknown"
        if ($unknownFieldOrder -and $InterlaceProbeSeconds -gt 0 -and $duration -gt 0) {
            # A container that never declares field order used to mean "assume progressive and hope".
            # idet can tell combed frames apart from progressive ones in two seconds of decoding, so
            # probe three positions instead of trusting silence.
            $probeLog = $fileLogPath + ".idet.log"
            $probeWindow = [math]::Min([double]$InterlaceProbeSeconds, [math]::Max(1.0, $duration / 10.0))
            $sumTff = 0; $sumBff = 0; $sumProgressive = 0; $sumUndetermined = 0; $readings = 0
            foreach ($offset in (Get-InterlaceProbeOffsets -DurationSeconds $duration -WindowSeconds $probeWindow)) {
                $reading = Get-InterlaceReading -Path $File.FullName -OffsetSeconds $offset -WindowSeconds $probeWindow -LogPath $probeLog
                if ($null -ne $reading) {
                    $sumTff += $reading.Tff; $sumBff += $reading.Bff
                    $sumProgressive += $reading.Progressive; $sumUndetermined += $reading.Undetermined
                    $readings++
                }
            }
            if ($readings -gt 0) {
                $interlaceVerdict = Get-InterlaceVerdict -Tff $sumTff -Bff $sumBff -Progressive $sumProgressive -Undetermined $sumUndetermined
                if ($interlaceVerdict.Interlaced) {
                    $fieldOrder = $interlaceVerdict.FieldOrder
                    $interlaceSource = "idet"
                    Write-Log ("源未声明 field_order，idet 在 {0} 个位置判定为{1}（TFF {2} / BFF {3} / 逐行 {4} / 未定 {5}，隔行帧占比 {6:P1}）→ 按 {7} 去隔行：{8}" -f $readings,"隔行",$sumTff,$sumBff,$sumProgressive,$sumUndetermined,$interlaceVerdict.Ratio,$fieldOrder,$File.FullName) "INFO" "interlace-probe-interlaced" @{ source=$File.FullName; readings=$readings; tff=$sumTff; bff=$sumBff; progressive=$sumProgressive; undetermined=$sumUndetermined; ratio=$interlaceVerdict.Ratio; fieldOrder=$fieldOrder } -Key -Tone decision
                } else {
                    $interlaceSource = "idet-progressive"
                    Write-Log ("源未声明 field_order，idet 在 {0} 个位置判定为{1}（TFF {2} / BFF {3} / 逐行 {4} / 未定 {5}，隔行帧占比 {6:P1}），按逐行处理：{7}" -f $readings,$(if ($interlaceVerdict.Verdict -eq "insufficient") { "证据不足" } else { "逐行" }),$sumTff,$sumBff,$sumProgressive,$sumUndetermined,$interlaceVerdict.Ratio,$File.FullName) "INFO" "interlace-probe-progressive" @{ source=$File.FullName; readings=$readings; tff=$sumTff; bff=$sumBff; progressive=$sumProgressive; undetermined=$sumUndetermined; ratio=$interlaceVerdict.Ratio; verdict=$interlaceVerdict.Verdict } -Key -Tone note
                }
            } else {
                Write-Log "源未声明 field_order，idet 探测未取到读数（日志：$probeLog），按逐行处理：$($File.FullName)" "WARN" "interlace-probe-failed" @{ source=$File.FullName; log=$probeLog }
            }
        }
        if ($fieldOrder -in @("tt","bb","tb","bt")) {
            if ($InterlacePolicy -eq "skip") {
                $skipReason = "INTERLACED_SOURCE: field_order=$fieldOrder source=$interlaceSource"
                $status = "SKIPPED_INTERLACED"
                Write-Log "按 InterlacePolicy=skip 保护性跳过隔行视频：$($File.FullName) | $skipReason" "WARN" "file-skip-interlaced" @{ source=$File.FullName; resolutionClass=$resolutionClass; fieldOrder=$fieldOrder; pixelFormat=$pixelFormat; policy=$InterlacePolicy; detectedBy=$interlaceSource } -Key -Tone warn
                return
            }
            # bwdif uses the declared field order automatically. send_frame preserves nominal FPS;
            # send_field would double frames and materially increase encode time/output size.
            $deinterlaceFilter = "bwdif=mode=send_frame:parity=auto:deint=all"
            Write-Log "检测到隔行场序 $fieldOrder（来源 $interlaceSource），启用 bwdif 去隔行（send_frame，保持名义帧率）：$($File.FullName)" "INFO" "interlace-deinterlace-enabled" @{ source=$File.FullName; fieldOrder=$fieldOrder; filter=$deinterlaceFilter; policy=$InterlacePolicy; detectedBy=$interlaceSource } -Key -Tone decision
        } elseif ($unknownFieldOrder -and $InterlaceProbeSeconds -le 0) {
            # Probe disabled: keep the historical "assume progressive and say so" behaviour.
            Write-Log "源未声明 field_order（$fieldOrder），按逐行处理（idet 探测已关闭）；若画面有梳状条纹，请先人工去隔行再压制：$($File.FullName)" "WARN" "file-field-order-unknown" @{ source=$File.FullName; fieldOrder=$fieldOrder; codec=$sourceCodec } -Key -Tone warn
        }
        if ($width -le 0 -or $height -le 0 -or $duration -le 0) { throw "源视频参数不完整" }
        $outputWidth = $displayWidth
        $outputHeight = $displayHeight
        $needScale = $false
        if ($MaxShortEdge -gt 0) {
            # MaxShortEdge caps the SHORT edge so landscape and portrait footage keep the same
            # pixel budget: 3840x2160 -> 1920x1080 and 2160x3840 -> 1080x1920. Capping the height
            # instead (MaxHeight 1080) reduces the same 4K portrait clip to 606x1080, one third
            # of the pixels, purely because the phone was held upright.
            $shortEdge = [math]::Min($displayWidth, $displayHeight)
            if ($shortEdge -gt $MaxShortEdge) {
                $scaleRatio = $MaxShortEdge / $shortEdge
                if ($displayWidth -ge $displayHeight) {
                    $outputHeight = $MaxShortEdge
                    $outputWidth = [int]([math]::Floor((($displayWidth * $scaleRatio) / 2.0)) * 2)
                } else {
                    $outputWidth = $MaxShortEdge
                    $outputHeight = [int]([math]::Floor((($displayHeight * $scaleRatio) / 2.0)) * 2)
                }
                $needScale = $true
            }
        } elseif ($MaxHeight -gt 0 -and $displayHeight -gt $MaxHeight) {
            $outputHeight = $MaxHeight
            $outputWidth = [int]([math]::Floor((($outputHeight * $displayAspect) / 2.0)) * 2)
            $needScale = $true
        }
        if (-not $needScale -and (($displayWidth % 2) -ne 0 -or ($displayHeight % 2) -ne 0 -or [math]::Abs($sar - 1.0) -gt 0.0001)) {
            # Normalize odd 4:2:0 geometry and non-square pixels to even square-pixel output.
            $outputHeight = [int]([math]::Floor($displayHeight / 2.0) * 2)
            $outputWidth = [int]([math]::Floor((($outputHeight * $displayAspect) / 2.0)) * 2)
            $needScale = $true
        }
        if ($outputWidth -lt 2 -or $outputHeight -lt 2) { throw "计算得到的输出分辨率无效：${outputWidth}x${outputHeight}" }
        # Skip only when there is genuinely nothing to do. The skip used to run before the scale
        # decision, so a 4K HEVC library under -MaxHeight 1080 was marked SKIPPED_EXISTING_HEVC and
        # never downscaled.
        if ($SkipExistingHEVC -and -not $needScale -and $sourceCodec -in @("hevc","h265")) {
            $skipReason = "SOURCE_ALREADY_HEVC_NO_SCALE"
            $status = "SKIPPED_EXISTING_HEVC"
            Write-Log "跳过已是 HEVC 且无需缩放的源文件（如确实要重压，请不使用 -SkipExistingHEVC）：$($File.FullName)" "WARN" "file-skip-existing-hevc" @{ source=$File.FullName; resolutionClass=$resolutionClass; codec=$sourceCodec; pixelFormat=$pixelFormat; reason=$skipReason }
            return
        }
        $outputResolutionClass = Get-ResolutionClass $outputWidth $outputHeight
        if ($needScale) {
            # Use precomputed display geometry. A generic scale=w=-2:h=... can calculate against
            # coded dimensions before SAR is flattened, producing e.g. 960x720 (4:3) from a
            # 1440x1080 SAR 4:3 source whose display aspect is 16:9. Explicit dimensions avoid it.
            $scaleFilter = "scale=w=${outputWidth}:h=${outputHeight}:flags=lanczos,setsar=1"
        }
        if ($Plan) {
            # Dry run (-Plan): every decision up to this point is exactly what a real run would make
            # (skips already returned above), so reporting here is enough — no temp file, no encode.
            $status = "PLANNED"
            $skipReason = if ($needScale) { "ENCODE_WITH_SCALE" } else { "ENCODE_AS_IS" }
            $planAction = if ($needScale) { "缩放后编码" } else { "原尺寸编码" }
            Write-Log ("干跑（-Plan）：{0} | {1} -> {2} | {3}x{4}（{5}）-> {6}x{7}（{8}）| {9} | CRF={10} Preset={11}" -f $File.FullName,$base,$dest,$width,$height,$resolutionClass,$outputWidth,$outputHeight,$outputResolutionClass,$planAction,$CRF,$Preset) "INFO" "plan-decision" @{ source=$File.FullName; output=$dest; status=$status; resolutionClass=$resolutionClass; outputResolutionClass=$outputResolutionClass; outputWidth=$outputWidth; outputHeight=$outputHeight; needScale=[bool]$needScale; scaleFilter=$(if ($needScale) { $scaleFilter } else { "" }); bitDepth=$bitDepth; pixelFormat=$pixelFormat; sourceCodec=$sourceCodec; audioCount=$audioCount; subtitleCount=$subtitleCount; crf=$CRF; preset=$Preset; encoder=$Encoder }
            return
        }
        # Fail fast before a potentially multi-hour encode when the output volume cannot hold the
        # result: CRF output can legitimately exceed the source size (see larger-than-source
        # warning) and +faststart rewrites the file again. Require at least the source size free.
        $outputDriveFreeBytes = -1.0
        try {
            $outputDrive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($destDir))
            $outputDriveFreeBytes = [double]$outputDrive.AvailableFreeSpace
        } catch [System.ArgumentException] {
            # UNC/network output paths expose no DriveInfo; skip the local-volume check.
        }
        if ($outputDriveFreeBytes -ge 0 -and $outputDriveFreeBytes -lt $sourceBytes) {
            throw "输出磁盘可用空间不足：$([IO.Path]::GetPathRoot($destDir)) 剩余 $(Format-ByteSize $outputDriveFreeBytes)，小于源文件 $(Format-ByteSize $sourceBytes)；请清理磁盘空间或用 -OutputPath 指向其他磁盘"
        }
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force }


        # Per-file hardware-decode decision. D3D11VA is only safe when nothing in the chain needs
        # software frames (bwdif) and the decoder itself supports the codec; otherwise fall back to
        # software decode for this file instead of failing the encode.
        $fileHardwareDecode = $HardwareDecode
        $fileHardwareScale = [bool]$HardwareScale
        if ($fileHardwareDecode -eq "d3d11va") {
            $hwDecodable = @("h264","hevc","av1","vp9")
            if ($sourceCodec -notin $hwDecodable) {
                Write-Log "源编码 $sourceCodec 不在 D3D11VA 硬解白名单（h264/hevc/av1/vp9），本文件退回软件解码：$($File.FullName)" "WARN" "hardware-decode-fallback" @{ source=$File.FullName; codec=$sourceCodec; reason="codec-not-supported" }
                $fileHardwareDecode = "off"; $fileHardwareScale = $false
            } elseif (-not [string]::IsNullOrWhiteSpace($deinterlaceFilter)) {
                Write-Log "本文件需要 bwdif 去隔行（纯软件滤镜，不接受 d3d11 表面），退回软件解码：$($File.FullName)" "WARN" "hardware-decode-fallback" @{ source=$File.FullName; codec=$sourceCodec; reason="deinterlace-requires-software-frames" }
                $fileHardwareDecode = "off"; $fileHardwareScale = $false
            }
        }
        if ($fileHardwareScale -and ($fileHardwareDecode -ne "d3d11va" -or $actualEncoder -ne "amf-hevc" -or -not $needScale)) {
            $fileHardwareScale = $false
        }
        if ($fileHardwareDecode -eq "d3d11va") {
            Write-Log ("硬件解码：d3d11va{0} | {1} | 解码器切换到 GPU（实测本机型比软解慢，此路径为手动选择）" -f $(if ($fileHardwareScale) { " + GPU 缩放（vpp_amf ${outputWidth}x${outputHeight}）" } else { "（零拷贝 d3d11 表面）" }), $File.FullName) "INFO" "hardware-decode-enabled" @{ source=$File.FullName; hardwareDecode=$fileHardwareDecode; hardwareScale=[bool]$fileHardwareScale; encoder=$actualEncoder; outputWidth=$outputWidth; outputHeight=$outputHeight } -Key -Tone decision
        }


        $makeFfmpegPlan = {
            param([string]$EncoderName, [string]$ThumbPath = "", [string]$TempOverride = "")
            # V3.29.11：低收益重试要写另一个临时文件（成功才替换当前产物），所以临时路径可覆盖。
            $planTemp = if ([string]::IsNullOrWhiteSpace($TempOverride)) { $temp } else { $TempOverride }
            New-FfmpegArgs -File $File -VideoStream $v -AudioStreams $audioStreams -SubStreams $subStreams -NeedScale $needScale -ScaleFilter $(if ($needScale) { $scaleFilter } else { "" }) -ScaleWidth $outputWidth -ScaleHeight $outputHeight -Encoder $EncoderName -Profile $Profile -Preset $Preset -CRF $CRF -OutputPixelFormat $outputPixelFormat -OutputProfile $outputProfile -X265Pools $X265Pools -X265FrameThreads $X265FrameThreads -DecoderThreads $DecoderThreads -FilterThreads $FilterThreads -AmfRateControl $AmfRateControl -AmfQuality $AmfQuality -AmfQpI $AmfQpI -AmfQpP $AmfQpP -AmfVbaq ([bool]$AmfVbaq) -AmfPreAnalysis ([bool]$AmfPreAnalysis) -DeinterlaceFilter $deinterlaceFilter -HdrMasterDisplay $hdrMasterDisplay -HdrMaxCll $hdrMaxCll -HardwareDecode $fileHardwareDecode -HardwareScale ([bool]$fileHardwareScale) -Primaries $primaries -Transfer $transfer -ColorSpace $colorSpace -PixelFormat $pixelFormat -ProgressRefreshSeconds $ProgressRefreshSeconds -Temp $planTemp -ThumbCoverPath $ThumbPath
        }
        $ffPlan = & $makeFfmpegPlan $actualEncoder
        $ffArgs = $ffPlan.Arguments
        $transferTagDropped = $ffPlan.TransferTagDropped
        $sourceColorRange = $ffPlan.SourceColorRange


        # ---- V3.24.0 封面生成 ----
        # 在锁内、正式编码之前生成：两个实例撞到同一 dest 时封面临时文件名相同，锁外生成会互删。
        # 封面失败一律降级（WARN + 按无封面发布），绝不让一张图把一条本来能成功的编码拖失败。
        $thumbCoverPath = ""
        $thumbSource = "none"
        $thumbStatus = "none"
        $thumbBytes = 0L
        if ($effectiveThumbnail -ne "none") {
            $thumbCandidatePath = $temp + ".cover.jpg"
            $sourceCover = Get-CoverStream $probeStreams
            $outputAspect = if ($outputHeight -gt 0) { $outputWidth / [double]$outputHeight } else { 0.0 }
            $thumbLogPath = $fileLogPath + ".thumb.log"
            # 体积契约（D4）：目标 ≤60 KB，硬上限 512 KB。超目标先降 q，再缩长边；仍超硬上限按失败处理。
            # 每一档的产物都要过 Test-ThumbnailImage（真解码一帧），只看文件大小会放过坏图。
            $attempts = @(
                @{ Quality = $ThumbnailQuality; Edge = $ThumbnailMaxEdge },
                @{ Quality = [math]::Min(31, $ThumbnailQuality + 3); Edge = $ThumbnailMaxEdge },
                @{ Quality = [math]::Min(31, $ThumbnailQuality + 6); Edge = (Get-EvenEdge ([math]::Max(160.0, [double]$ThumbnailMaxEdge * 0.75))) }
            )
            $accepted = $null
            $oversize = $null
            # 整个封面阶段（三档 × 产出 + 校验）的总预算，防止单步 10 秒上限被三档叠加成半分钟以上。
            $thumbWatch = [Diagnostics.Stopwatch]::StartNew()
            # 记住"落在 60 KB 目标与 512 KB 硬上限之间"的那张图的真实来源。
            # 不能写回 $verdict.source：它是 Test-ThumbnailImage 造的只读性质对象，StrictMode 下
            # 补一个不存在的属性会抛异常，把一条本来能成功的编码直接判 FAILED。
            $oversizeSource = "none"
            $acceptedSource = "none"
            $failReason = ""
            # source 模式只继承、绝不取帧：源里没有封面就是"本文件不出封面"，这是正常结果不是失败。
            if ($effectiveThumbnail -eq "source" -and $null -eq $sourceCover) { $attempts = @(); $failReason = "SOURCE_HAS_NO_COVER" }
            foreach ($attempt in $attempts) {
                if ($thumbWatch.Elapsed.TotalSeconds -ge $script:ThumbnailPhaseBudgetSeconds) { $failReason = "THUMBNAIL_TIMEOUT"; break }
                $produced = $null
                $producedSource = "none"
                # auto/source 且源里确有封面：先尝试继承，规范化失败再按模式决定是否取帧。
                if ($effectiveThumbnail -in @("auto","source") -and $null -ne $sourceCover) {
                    $produced = Export-SourceCover -Path $File.FullName -CoverStream $sourceCover -OutJpg $thumbCandidatePath -MaxEdge ([int]$attempt.Edge) -Quality ([int]$attempt.Quality) -LogPath $thumbLogPath
                    if ($null -ne $produced) { $producedSource = "source" } else { $failReason = "SOURCE_COVER_UNREADABLE" }
                }
                if ($null -eq $produced -and $effectiveThumbnail -in @("auto","frame")) {
                    $produced = New-ThumbnailImage -Path $File.FullName -Duration $duration -Percent $ThumbnailPercent -OutJpg $thumbCandidatePath -MaxEdge ([int]$attempt.Edge) -Quality ([int]$attempt.Quality) -VideoStream $v -VideoOrdinal 0 -LogPath $thumbLogPath
                    if ($null -ne $produced) { $producedSource = "frame" } else { $failReason = "FRAME_EXTRACT_FAILED" }
                }
                # source 模式没有回退路径：同一张读不出的封面重试三次只是多跑三次 ffmpeg。
                if ($null -eq $produced -and $effectiveThumbnail -eq "source" -and $null -ne $sourceCover) { break }
                if ($null -eq $produced) { continue }
                $verdict = Test-ThumbnailImage -Path $thumbCandidatePath -MaxEdge ([int]$attempt.Edge) -LogPath $thumbLogPath -ExpectedAspect $outputAspect -RequireAspectMatch ($producedSource -eq "frame")
                if (-not $verdict.Ok) {
                    $failReason = $verdict.Reason
                    try { Remove-Item -LiteralPath $thumbCandidatePath -Force } catch { Write-SwallowedException "delete-invalid-cover" $_.Exception.Message }
                    continue
                }
                $thumbBytes = [long]$verdict.Bytes
                if ($thumbBytes -le $script:ThumbnailTargetBytes) {
                    $accepted = $verdict; $acceptedSource = $producedSource; break
                }
                # 落在"目标与硬上限之间"：先记住，继续试更省的一档；所有档都超目标就用它（可用但偏大）。
                $oversize = $verdict
                $oversizeSource = $producedSource
            }
            $finalVerdict = if ($null -ne $accepted) { $accepted } else { $oversize }
            if ($null -ne $finalVerdict) {
                $thumbCoverPath = $thumbCandidatePath
                $thumbStatus = "created"
                $thumbSource = if ($null -ne $accepted) { $acceptedSource } else { $oversizeSource }
                $thumbBytes = [long]$finalVerdict.Bytes
                $thumbWidth = [int]$finalVerdict.Width
                $thumbHeight = [int]$finalVerdict.Height
                # 封面来源用"人话"再说一遍：source=沿用源封面，frame=抽帧；overwrite 时源封面是被主动换掉的。
                $coverSourceText = if ($thumbSource -eq "source") { "沿用源封面" } elseif ($thumbSource -eq "frame" -and $null -ne $sourceCover) { "抽帧（已按 -CoverPolicy overwrite 覆盖源封面）" } elseif ($thumbSource -eq "frame") { "抽帧（源无封面）" } else { $thumbSource }
                Write-Log ("封面已生成：{0} | 来源={1} | {2}x{3} | {4:N1} KB{5} | 封面策略={6}" -f $File.FullName,$coverSourceText,$finalVerdict.Width,$finalVerdict.Height,($thumbBytes/1KB),$(if ($null -eq $accepted) { "（超过 60 KB 目标，已在硬上限内）" } else { "" }),$CoverPolicy) "INFO" "thumbnail-created" @{ source=$File.FullName; output=$dest; thumbnailSource=$thumbSource; thumbnailBytes=$thumbBytes; width=$finalVerdict.Width; height=$finalVerdict.Height; seekSeconds=$(if ($thumbSource -eq "frame") { [double](Get-CoverSeekSeconds $duration $ThumbnailPercent) } else { $null }); targetBytes=$script:ThumbnailTargetBytes; hardMaxBytes=$script:ThumbnailHardMaxBytes; mode=$effectiveThumbnail; coverPolicy=$CoverPolicy; sourceHadCover=($null -ne $sourceCover); percent=$ThumbnailPercent; maxEdge=$ThumbnailMaxEdge; quality=$ThumbnailQuality }
            } else {
                $thumbSource = "none"
                try { if (Test-Path -LiteralPath $thumbCandidatePath) { Remove-Item -LiteralPath $thumbCandidatePath -Force } } catch { Write-SwallowedException "delete-failed-cover" $_.Exception.Message }
                if ($failReason -eq "SOURCE_HAS_NO_COVER") {
                    Write-Log ("源文件没有封面，-Thumbnail source 不为它生成封面（不取帧）：{0}" -f $File.FullName) "INFO" "thumbnail-skipped-no-source-cover" @{ source=$File.FullName; mode=$effectiveThumbnail; coverPolicy=$CoverPolicy }
                } else {
                    # 状态写 failed 而不是 none：否则下次无法区分"用户本来就要 none"和"auto 曾经失败"，
                    # 断点续跑会把一次偶发失败永久固化成无封面。
                    $thumbStatus = "failed"
                    $script:ThumbnailFailedCount++
                    Write-Log ("封面生成失败，按无封面发布（本文件仍正常编码）：{0} | 模式={1} | 封面策略={2} | 原因={3}" -f $File.FullName,$effectiveThumbnail,$CoverPolicy,$failReason) "WARN" "thumbnail-failed" @{ source=$File.FullName; mode=$effectiveThumbnail; coverPolicy=$CoverPolicy; reason=$failReason; maxEdge=$ThumbnailMaxEdge; quality=$ThumbnailQuality }
                }
            }
            if ($thumbCoverPath) {
                $ffPlan = & $makeFfmpegPlan $actualEncoder $thumbCoverPath
                $ffArgs = $ffPlan.Arguments
                $transferTagDropped = $ffPlan.TransferTagDropped
                $sourceColorRange = $ffPlan.SourceColorRange
            }
        }


        $scaleLabel = if ($needScale) { $scaleFilter } else { "none" }
        Write-Log ("源参数：{0}x{1}（显示尺寸 {2}x{3}，{4}）@ {5:N3} fps, {6:N2}s, codec={7}, pix_fmt={8}, bitDepth={9}, 输出={10}x{11}, scale={12}, {13:N2} MB" -f $width,$height,$displayWidth,$displayHeight,$resolutionClass,$fps,$duration,$sourceCodec,$pixelFormat,$bitDepth,$outputWidth,$outputHeight,$scaleLabel,$srcMB) "INFO" "source-probe" @{ source=$File.FullName; width=$width; height=$height; displayWidth=$displayWidth; displayHeight=$displayHeight; resolutionClass=$resolutionClass; outputWidth=$outputWidth; outputHeight=$outputHeight; outputResolutionClass=$outputResolutionClass; bitDepth=$bitDepth; pixelFormat=$pixelFormat; sourceCodec=$sourceCodec; fps=$fps; durationSeconds=$duration; maxHeight=$MaxHeight; scaleFilter=$scaleFilter; outputDriveFreeBytes=$outputDriveFreeBytes }
        # The full argument vector at DEBUG: "did the thread cap / AMF tier really reach ffmpeg" is the
        # first question in every performance post-mortem, and the ffmpeg stderr log does not contain it.
        Write-Log ("ffmpeg 参数：" + [string]::Join(" ", [string[]]$ffArgs.ToArray())) "DEBUG" "ffmpeg-args" @{ requestedEncoder=$requestedEncoder; encoder=$actualEncoder; amfRateControl=$AmfRateControl; amfQuality=$AmfQuality; amfQpI=$AmfQpI; amfQpP=$AmfQpP; amfVbaq=[bool]$AmfVbaq; amfPreAnalysis=[bool]$AmfPreAnalysis; decoderThreads=$DecoderThreads; filterThreads=$FilterThreads; deinterlaceFilter=$deinterlaceFilter }

        # A short encode with the same codec, filters and audio policy produces a machine-specific
        # real-time factor estimate before the long encode starts. The sample is always disposable.
        if (-not $Plan -and $EstimateSampleSeconds -gt 0) {
            $estimateLog = $fileLogPath + ".estimate.log"
            $estimate = Invoke-FfmpegSampleEstimate -Arguments ([string[]]$ffArgs.ToArray()) -DurationSeconds $duration -SampleSeconds $EstimateSampleSeconds -Points $EstimateSamplePoints -Index $Index -Total $Total -DisplayName $File.Name -StderrLog $estimateLog -TempPath $temp
            if (-not $estimate.Success -and $requestedEncoder -eq "auto" -and $actualEncoder -eq "amf-hevc") {
                Write-Log "AMF 预估编码初始化失败，自动切换 x265 再测一次；原因=$($estimate.Reason)" "WARN" "encoder-auto-fallback" @{ source=$File.FullName; from="amf-hevc"; to="x265"; phase="estimate"; reason=$estimate.Reason } -Key -Tone warn
                $actualEncoder = "x265"
                $ffPlan = & $makeFfmpegPlan $actualEncoder $thumbCoverPath
                $ffArgs = $ffPlan.Arguments
                $transferTagDropped = $ffPlan.TransferTagDropped
                $sourceColorRange = $ffPlan.SourceColorRange
                Write-Log ("AMF 预估失败后 x265 参数：" + [string]::Join(" ", [string[]]$ffArgs.ToArray())) "DEBUG" "ffmpeg-args-fallback" @{ requestedEncoder=$requestedEncoder; encoder=$actualEncoder; phase="estimate" }
                $estimate = Invoke-FfmpegSampleEstimate -Arguments ([string[]]$ffArgs.ToArray()) -DurationSeconds $duration -SampleSeconds $EstimateSampleSeconds -Points $EstimateSamplePoints -Index $Index -Total $Total -DisplayName $File.Name -StderrLog $estimateLog -TempPath $temp
            }
            if ($estimate.Success) {
                $estimateRealtimeFactor = [math]::Round($estimate.Speed,3)
                $estimatedEncodeSeconds = [math]::Round(($duration / $estimate.Speed) + $estimate.ElapsedSeconds,1)
                $estimateSampleElapsedSeconds = [math]::Round($estimate.ElapsedSeconds,2)
                if ($estimate.SampleBytes -gt 0 -and $estimate.SampleSeconds -gt 0) {
                    $estimatedOutputBytes = [double]$estimate.SampleBytes * ($duration / $estimate.SampleSeconds)
                    $estimatedReductionPercent = if ($sourceBytes -gt 0) { [math]::Round((1 - ($estimatedOutputBytes / $sourceBytes))*100,2) } else { 0.0 }
                }
                # The sample has already consumed wall time. Remaining ETA is therefore the full
                # real encode estimate (duration/speed) plus the yet-unprocessed source queue.
                # The per-file total estimate separately includes sample overhead for accurate
                # end-to-end accounting.
                $script:EstimatedThroughputBytesPerSecond = if ($estimatedEncodeSeconds -gt 0) { $sourceBytes / $estimatedEncodeSeconds } else { 0.0 }
                $script:EstimatedEncodeSecondsTotal += $estimatedEncodeSeconds
                $estimateCountedInBatchTotal = $true
                $currentEncodeRemaining = if ($estimate.Speed -gt 0) { $duration / $estimate.Speed } else { 0.0 }
                $futureQueueEstimate = if ($script:EstimatedThroughputBytesPerSecond -gt 0) { [double]$script:PendingSourceBytes / $script:EstimatedThroughputBytesPerSecond } else { 0.0 }
                $estimatedBatchRemainingSeconds = $currentEncodeRemaining + $futureQueueEstimate
                $estimatedBatchFinishAt = (Get-Date).AddSeconds($estimatedBatchRemainingSeconds).ToString("yyyy-MM-dd HH:mm:ss")
                $batchElapsedNow = ((Get-Date) - $script:RunStarted).TotalSeconds
                $sampleBasisText = if ($estimate.Points -gt 1) { "$($estimate.Points) 点采样（$([string]::Join('/', @($estimate.Percents | ForEach-Object { [int]($_ * 100) })))%）中位数外推" } elseif (@($estimate.Percents).Count -gt 0) { "单点样本（$([int](@($estimate.Percents)[0] * 100))%）线性外推" } else { "单点样本线性外推" }
                $sizeBandText = if ($estimate.Points -ge 3) { "0.8–1.25 倍" } else { "0.5–1.5 倍" }
                $overheadText = "已扣除采样启动开销 {0:N2}s/次" -f [double]$estimate.OverheadSeconds
                $stoppedText = if ($estimate.StoppedEarly) { "；采样成本已占预计编码耗时一半，按预算提前收手" } else { "" }
                $estimateReductionText = if ($estimatedReductionPercent -lt 0) { "预计增大 {0:N2}%" -f (-$estimatedReductionPercent) } else { "预计缩减 {0:N2}%" -f $estimatedReductionPercent }
                Write-Log (("处理前预估：{0} | 编码器={1} | 采样 {2:N1}s 媒体 × {3} 点 / {4:N1}s 实耗 | 预计本文件总耗时（含采样）{5} | 实时倍速 {6:N2}x | 预计输出 {7:N2} MB | {8} | 本批次预计剩余 {9} | 预计完成 {10}（{11}：体积误差实测 {12}；{13}{14}；执行中按真实进度修正）" -f $File.Name,$actualEncoder,$estimate.SampleSeconds,$estimate.Points,$estimate.ElapsedSeconds,(Format-Clock $estimatedEncodeSeconds),$estimateRealtimeFactor,($estimatedOutputBytes/1MB),$estimateReductionText,(Format-Clock $estimatedBatchRemainingSeconds),$estimatedBatchFinishAt,$sampleBasisText,$sizeBandText,$overheadText,$stoppedText)) "INFO" "encode-time-estimate" @{ source=$File.FullName; encoder=$actualEncoder; sampleMediaSeconds=$estimate.SampleSeconds; samplePoints=$estimate.Points; sampleOffsetsPercent=@($estimate.Percents | ForEach-Object { [int]($_ * 100) }); sampleSpeeds=@($estimate.Speeds); sampleElapsedSeconds=$estimate.ElapsedSeconds; sampleOverheadSeconds=[double]$estimate.OverheadSeconds; sampleStoppedEarly=[bool]$estimate.StoppedEarly; estimateRealtimeFactor=$estimateRealtimeFactor; estimatedEncodeSeconds=$estimatedEncodeSeconds; estimatedBatchRemainingSeconds=$estimatedBatchRemainingSeconds; estimatedBatchFinishAt=$estimatedBatchFinishAt; elapsedBeforeEncodeSeconds=[math]::Round($batchElapsedNow,1); pendingSourceBytes=[long]$script:PendingSourceBytes; estimatedOutputBytes=[long]$estimatedOutputBytes; estimatedReductionPercent=$estimatedReductionPercent; estimateSampleSeconds=$EstimateSampleSeconds; sampleBasis=$(if ($estimate.Points -gt 1) { "median-of-$($estimate.Points)" } else { "single" }); sizeErrorBand=$sizeBandText } -Key -Tone decision
                # 预检只做"提示"，判定口径必须是门槛本身还开着：-MinGainPercent 0 的语义是
                # "关闭门槛，变大也发布"，此时把预计 -36% 说成"低于门槛 0%"再跳过，等于把
                # "变大也发布"偷偷改成"变大就跳过"（V3.25.4 修）。门槛开着时才比较，并且
                # 文案分三种：会跳过（不再有后面的真实校验）、只提示（会完整编码后按真实体积再判）、
                # 门槛关闭（只提示预计会变大）。
                if ($MinGainPercent -gt 0 -and $estimatedReductionPercent -lt $MinGainPercent) {
                    if ($SkipIfEstimatedGainBelowThreshold) {
                        $status = "SKIPPED_ESTIMATED_LOW_GAIN"
                        $skipReason = "SAMPLE_ESTIMATED_GAIN_BELOW_THRESHOLD: estimated=$estimatedReductionPercent% threshold=$MinGainPercent%"
                        Write-Log ("预估收益 {0:N2}% 低于门槛 {1}%，按 -SkipIfEstimatedGainBelowThreshold 跳过完整编码，不产出任何文件（预计输出 {2:N2} MB）：{3}" -f $estimatedReductionPercent,$MinGainPercent,($estimatedOutputBytes/1MB),$File.FullName) "WARN" "file-skipped-estimated-low-gain" @{ source=$File.FullName; encoder=$actualEncoder; estimatedReductionPercent=$estimatedReductionPercent; minGainPercent=$MinGainPercent; estimatedOutputBytes=[long]$estimatedOutputBytes }
                        return
                    }
                    $estimateGainText = if ($estimatedReductionPercent -lt 0) { "预计体积增大 {0:N2}%" -f (-$estimatedReductionPercent) } else { "预计缩减 {0:N2}%" -f $estimatedReductionPercent }
                    Write-Log ("预估压缩收益低于门槛（{0} / 门槛 {1}%，采样体积误差实测 0.8–1.25 倍）；仍会完整编码，产物按真实体积再判一次，不达标不发布。" -f $estimateGainText,$MinGainPercent) "WARN" "preflight-low-gain-risk" @{ source=$File.FullName; estimatedReductionPercent=$estimatedReductionPercent; minGainPercent=$MinGainPercent; estimatedOutputBytes=[long]$estimatedOutputBytes; willSkipEarly=[bool]$SkipIfEstimatedGainBelowThreshold }
                } elseif ($MinGainPercent -le 0 -and $estimatedReductionPercent -lt 0) {
                    Write-Log ("预检提示：预计输出比源大 {0:N2}%（预计 {1:N2} MB）；收益门槛已关闭（-MinGainPercent 0），仍会编码并按实际结果发布。" -f (-$estimatedReductionPercent),($estimatedOutputBytes/1MB)) "WARN" "preflight-larger-output-estimate" @{ source=$File.FullName; estimatedReductionPercent=$estimatedReductionPercent; minGainPercent=$MinGainPercent; estimatedOutputBytes=[long]$estimatedOutputBytes }
                }
            } else {
                Write-Log "处理时间预估不可用，继续实际编码；原因=$($estimate.Reason)" "WARN" "encode-time-estimate-unavailable" @{ source=$File.FullName; encoder=$actualEncoder; reason=$estimate.Reason }
            }
        }
        if (Test-QueueCancelled) { $script:QueueCancelRequested = $true; Write-Log "队列请求取消，本文件不开始编码：$($File.Name)" "WARN" "queue-cancelled" @{ source=$File.FullName; index=$Index; total=$Total } -Key -Tone warn; return }
        $script:QueueEncoder = $actualEncoder
        $script:QueueSourceBytes = [long]$sourceBytes
        # 源哈希与编码重叠：全量 SHA-256 要把源整个读一遍（4 GB 约 3 秒，机械盘上的大归档要
        # 几分钟），串行等它等于让 GPU 在这段时间里空转。任务在 ffmpeg 启动前开跑，发布前 join。
        if (-not $Plan -and $ResumeFingerprint -eq "hash") { $sourceShaTask = Start-SourceHashAsync $File.FullName }
        $encodeResult = Invoke-FfmpegWithProgress -Arguments ([string[]]$ffArgs.ToArray()) -DurationSeconds $duration -Index $Index -Total $Total -DisplayName $File.Name -SourcePath $File.FullName -StderrLog $fileLogPath
        $encodeSeconds = [math]::Round($encodeResult.ElapsedSeconds, 2)
        if (Test-QueueCancelled) {
            # Cancelled mid-encode: the temp is complete but unpublished, so dropping it leaves no
            # half-formal output and the next run starts the file from scratch.
            $script:QueueCancelRequested = $true
            try { if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force } } catch { Write-SwallowedException "delete-cancelled-temp" $_.Exception.Message }
            Write-Log "队列请求取消，丢弃本文件已完成但未发布的编码产物：$($File.Name)" "WARN" "queue-cancelled" @{ source=$File.FullName; index=$Index; total=$Total; phase="post-encode" } -Key -Tone warn
            return
        }
        if ($encodeResult.ExitCode -ne 0 -and $requestedEncoder -eq "auto" -and $actualEncoder -eq "amf-hevc") {
            $amfFailureTail = ""
            if (Test-Path -LiteralPath $fileLogPath) { $amfFailureTail = (Get-Content -LiteralPath $fileLogPath -Tail 20 -ErrorAction SilentlyContinue) -join " | " }
            $fallbackVerdict = Get-EncoderFallbackVerdict $amfFailureTail
            if (-not $fallbackVerdict.Allowed) {
                # Retry only when the encoder is the suspect. IO/source faults fail the same way twice.
                throw "AMF 编码失败，且失败特征属于$($fallbackVerdict.Class)（$($fallbackVerdict.Why)），不做 x265 重试。退出码：$($encodeResult.ExitCode)。stderr 日志：$fileLogPath。末尾信息：$amfFailureTail"
            }
            try { if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force } } catch { Write-SwallowedException "delete-amf-failed-temp" $_.Exception.Message }
            Write-Log "AMF 实际编码失败，自动回退 x265；文件不会发布 AMF 失败产物。原因=$amfFailureTail" "WARN" "encoder-auto-fallback" @{ source=$File.FullName; from="amf-hevc"; to="x265"; phase="encode"; reason=$amfFailureTail } -Key -Tone warn
            $actualEncoder = "x265"
            $ffPlan = & $makeFfmpegPlan $actualEncoder $thumbCoverPath
            $ffArgs = $ffPlan.Arguments
            $transferTagDropped = $ffPlan.TransferTagDropped
            $sourceColorRange = $ffPlan.SourceColorRange
            Write-Log ("AMF 实际编码失败后 x265 参数：" + [string]::Join(" ", [string[]]$ffArgs.ToArray())) "DEBUG" "ffmpeg-args-fallback" @{ requestedEncoder=$requestedEncoder; encoder=$actualEncoder; phase="encode" }
            if ($EstimateSampleSeconds -gt 0) {
                $estimate = Invoke-FfmpegSampleEstimate -Arguments ([string[]]$ffArgs.ToArray()) -DurationSeconds $duration -SampleSeconds $EstimateSampleSeconds -Points $EstimateSamplePoints -Index $Index -Total $Total -DisplayName $File.Name -StderrLog ($fileLogPath + ".estimate-x265.log") -TempPath $temp
                if ($estimate.Success) {
                    if ($estimateCountedInBatchTotal) { $script:EstimatedEncodeSecondsTotal = [math]::Max(0.0, $script:EstimatedEncodeSecondsTotal - $estimatedEncodeSeconds) }
                    $estimateRealtimeFactor = [math]::Round($estimate.Speed,3)
                    $estimatedEncodeSeconds = [math]::Round(($duration / $estimate.Speed) + $estimate.ElapsedSeconds,1)
                    $estimateSampleElapsedSeconds += [math]::Round($estimate.ElapsedSeconds,2)
                    if ($estimate.SampleBytes -gt 0 -and $estimate.SampleSeconds -gt 0) {
                        $estimatedOutputBytes = [double]$estimate.SampleBytes * ($duration / $estimate.SampleSeconds)
                        $estimatedReductionPercent = if ($sourceBytes -gt 0) { [math]::Round((1 - ($estimatedOutputBytes / $sourceBytes))*100,2) } else { 0.0 }
                    }
                    $script:EstimatedThroughputBytesPerSecond = if ($estimatedEncodeSeconds -gt 0) { $sourceBytes / $estimatedEncodeSeconds } else { 0.0 }
                    $script:EstimatedEncodeSecondsTotal += $estimatedEncodeSeconds
                    $estimateCountedInBatchTotal = $true
                    $estimatedBatchRemainingSeconds = ($duration / $estimate.Speed) + $(if ($script:EstimatedThroughputBytesPerSecond -gt 0) { [double]$script:PendingSourceBytes / $script:EstimatedThroughputBytesPerSecond } else { 0.0 })
                    $estimatedBatchFinishAt = (Get-Date).AddSeconds($estimatedBatchRemainingSeconds).ToString("yyyy-MM-dd HH:mm:ss")
                    Write-Log ("回退 x265 后重新预估：{0} | 实时倍速 {1:N2}x | 本文件总耗时 {2} | 预计输出 {3:N2} MB | 预计缩减 {4:N2}% | 本批次预计剩余 {5} | 预计完成 {6}" -f $File.Name,$estimateRealtimeFactor,(Format-Clock $estimatedEncodeSeconds),($estimatedOutputBytes/1MB),$estimatedReductionPercent,(Format-Clock $estimatedBatchRemainingSeconds),$estimatedBatchFinishAt) "INFO" "encode-time-estimate" @{ source=$File.FullName; encoder=$actualEncoder; estimateRealtimeFactor=$estimateRealtimeFactor; estimatedEncodeSeconds=$estimatedEncodeSeconds; estimatedOutputBytes=[long]$estimatedOutputBytes; estimatedReductionPercent=$estimatedReductionPercent; estimatedBatchRemainingSeconds=$estimatedBatchRemainingSeconds; estimatedBatchFinishAt=$estimatedBatchFinishAt; fallback=$true } -Key -Tone warn
                }
            }
            $encodeResult = Invoke-FfmpegWithProgress -Arguments ([string[]]$ffArgs.ToArray()) -DurationSeconds $duration -Index $Index -Total $Total -DisplayName ($File.Name + " [x265 fallback]") -SourcePath $File.FullName -StderrLog $fileLogPath
            $encodeSeconds = [math]::Round($encodeResult.ElapsedSeconds, 2)
        }
        if ($encodeResult.ExitCode -ne 0) {
            $tail = ""
            if (Test-Path -LiteralPath $fileLogPath) { $tail = (Get-Content -LiteralPath $fileLogPath -Tail 25 -ErrorAction SilentlyContinue) -join " | " }
            throw "FFmpeg 编码失败，退出码：$($encodeResult.ExitCode)。stderr 日志：$fileLogPath。末尾信息：$tail"
        }
        if (-not (Test-Path -LiteralPath $temp) -or (Get-Item -LiteralPath $temp).Length -lt 1024) { throw "输出文件不存在或异常过小" }

        # ---- V3.29.11 低收益自动重试（-LowGainRetries）----
        # 全解码校验按分钟算，而"产物比源还大"在编码结束那一刻就已经知道了。这里先按真实体积判一次：
        # 不达标且还有额度，就换更激进的参数重编到另一个临时文件，只有真的更小才替换当前产物。
        # 影响面只有"本来就要被门槛整份丢弃"的文件——现在能正常发布的文件一个字节都不会变。
        # V3.29.12：$artifact* 永远是"当前 $temp 这份产物实际用的参数"。重试编码前才把 $AmfQpI/$CRF 抬高给 ffmpeg 计划用，
        # 重试失败/没更小/被取消时立刻还原，避免 CSV、清单、日志记成一份没被采用的参数。
        $artifactQpI = [int]$AmfQpI; $artifactQpP = [int]$AmfQpP; $artifactCrf = [int]$CRF
        $lowGainRetryCount = 0
        $lowGainRetryTrail = New-Object System.Collections.Generic.List[string]
        while ($LowGainRetries -gt 0 -and $lowGainRetryCount -lt $LowGainRetries -and $MinGainPercent -gt 0 -and -not $Plan) {
            $currentBytes = [long](Get-Item -LiteralPath $temp).Length
            $currentGain = if ($sourceBytes -gt 0) { [math]::Round((1 - ($currentBytes / [double]$sourceBytes)) * 100, 2) } else { 0.0 }
            if ($currentGain -ge $MinGainPercent) { break }
            if (Test-QueueCancelled) { break }
            $nextQpI = [int]$artifactQpI; $nextQpP = [int]$artifactQpP; $nextCrf = [int]$artifactCrf
            if ($actualEncoder -eq "amf-hevc" -and $AmfRateControl -eq "cqp") {
                $nextQpI = [math]::Min(40, $nextQpI + 4); $nextQpP = [math]::Min(42, $nextQpP + 4)
                if ($nextQpI -eq [int]$AmfQpI -and $nextQpP -eq [int]$AmfQpP) {
                    Write-Log ("收益不足，但 AMF QP 已到重试上限（qp_i=$AmfQpI / qp_p=$AmfQpP），不再重试：{0}" -f $File.FullName) "WARN" "low-gain-retry-exhausted" @{ source=$File.FullName; encoder=$actualEncoder; qpI=$AmfQpI; qpP=$AmfQpP }
                    break
                }
                $escalationText = "AMF QP $AmfQpI/$AmfQpP → $nextQpI/$nextQpP"
            } elseif ($actualEncoder -eq "x265") {
                $nextCrf = [math]::Min(40, $nextCrf + 3)
                if ($nextCrf -eq [int]$CRF) {
                    Write-Log ("收益不足，但 x265 CRF 已到重试上限（CRF=$CRF），不再重试：{0}" -f $File.FullName) "WARN" "low-gain-retry-exhausted" @{ source=$File.FullName; encoder=$actualEncoder; crf=$CRF }
                    break
                }
                $escalationText = "x265 CRF $CRF → $nextCrf"
            } else {
                Write-Log ("收益不足，但当前速率控制（编码器={0} / {1}）没有可靠的更省旋钮，不重试：{2}" -f $actualEncoder,$AmfRateControl,$File.FullName) "WARN" "low-gain-retry-unsupported" @{ source=$File.FullName; encoder=$actualEncoder; amfRateControl=$AmfRateControl }
                break
            }
            # 重试产物与当前产物同目录，得先放得下：空间不够就老实放弃，别把盘写满。
            # 剩余空间必须现量：$outputDriveFreeBytes 是编码前的快照，那之后第一份产物已经占掉了 $currentBytes。
            $freeNow = -1.0
            try { $freeNow = [double][IO.DriveInfo]::new([IO.Path]::GetPathRoot($destDir)).AvailableFreeSpace } catch { $freeNow = -1.0 }
            if ($freeNow -ge 0 -and $freeNow -lt ($currentBytes + 64MB)) {
                Write-Log ("收益不足，但输出盘剩余空间不够再放一份重试产物（剩余 {0:N0} MB / 需要约 {1:N0} MB），不重试：{2}" -f ([long]$freeNow/1MB),(($currentBytes + 64MB)/1MB),$File.FullName) "WARN" "low-gain-retry-no-space" @{ source=$File.FullName; freeBytes=[long]$freeNow; currentBytes=$currentBytes }
                break
            }
            $attemptNo = $lowGainRetryCount + 1
            # 重试产物必须保留原扩展名：ffmpeg 靠扩展名认输出容器，xxx.mp4.retry1 会直接
            # "Unable to find a suitable output format"（实测退出码 -22）。
            $retryTemp = [IO.Path]::Combine([IO.Path]::GetDirectoryName($temp), ([IO.Path]::GetFileNameWithoutExtension($temp) + ".retry$attemptNo" + [IO.Path]::GetExtension($temp)))
            # V3.29.25：重试产物也登记——它同样可能因强杀/掉电留在磁盘上，只有登记过的路径
            # 才会被队列的强杀清理回收（清理只认 <jobId>.temps.txt，不做通配）。
            Register-QueueTemp -Path $retryTemp
            try { if (Test-Path -LiteralPath $retryTemp) { Remove-Item -LiteralPath $retryTemp -Force } } catch { Write-SwallowedException "delete-stale-retry-temp" $_.Exception.Message }
            # 参数就地抬高：后续的清单指纹、CSV 行、ffmpeg 参数日志都读这几个变量，必须记成实际用的值。
            $AmfQpI = $nextQpI; $AmfQpP = $nextQpP; $CRF = $nextCrf
            $retryPlan = & $makeFfmpegPlan $actualEncoder $thumbCoverPath $retryTemp
            $retryArgs = $retryPlan.Arguments
            Write-Log ("收益不足（{0:N2} MB → {1:N2} MB，{2:N2}%，门槛 {3}%），自动更激进重试 {4}/{5}：{6} | {7}" -f $srcMB,($currentBytes/1MB),$currentGain,$MinGainPercent,$attemptNo,$LowGainRetries,$escalationText,$File.FullName) "WARN" "low-gain-retry" @{ source=$File.FullName; encoder=$actualEncoder; attempt=$attemptNo; maxAttempts=$LowGainRetries; escalation=$escalationText; currentBytes=$currentBytes; currentGainPercent=$currentGain; minGainPercent=$MinGainPercent; qpI=$AmfQpI; qpP=$AmfQpP; crf=$CRF } -Key -Tone warn
            $retryResult = Invoke-FfmpegWithProgress -Arguments ([string[]]$retryArgs.ToArray()) -DurationSeconds $duration -Index $Index -Total $Total -DisplayName ($File.Name + " [重试 $attemptNo]") -SourcePath $File.FullName -StderrLog ($fileLogPath + ".retry$attemptNo.log")
            $lowGainRetryCount = $attemptNo
            if ($retryResult.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $retryTemp) -or (Get-Item -LiteralPath $retryTemp).Length -lt 1024) {
                try { if (Test-Path -LiteralPath $retryTemp) { Remove-Item -LiteralPath $retryTemp -Force } } catch { Write-SwallowedException "delete-failed-retry-temp" $_.Exception.Message }
                $AmfQpI = $artifactQpI; $AmfQpP = $artifactQpP; $CRF = $artifactCrf
                if (Test-QueueCancelled) { break }   # 取消导致 ffmpeg 被杀：不是"重试失败"，交给循环后的取消收口
                Write-Log ("更激进重试编码失败（退出码 {0}），放弃重试，保留原参数产物并照常按门槛判定：{1}" -f $retryResult.ExitCode,$File.FullName) "WARN" "low-gain-retry-failed" @{ source=$File.FullName; attempt=$attemptNo; exitCode=$retryResult.ExitCode }
                break
            }
            $retryBytes = [long](Get-Item -LiteralPath $retryTemp).Length
            $retryGain = if ($sourceBytes -gt 0) { [math]::Round((1 - ($retryBytes / [double]$sourceBytes)) * 100, 2) } else { 0.0 }
            if ($retryBytes -lt $currentBytes) {
                try { Remove-Item -LiteralPath $temp -Force } catch { Write-SwallowedException "delete-superseded-temp" $_.Exception.Message }
                Move-Item -LiteralPath $retryTemp -Destination $temp -Force
                $encodeResult = $retryResult
                $artifactQpI = $nextQpI; $artifactQpP = $nextQpP; $artifactCrf = $nextCrf
                $encodeSeconds = [math]::Round($encodeSeconds + $retryResult.ElapsedSeconds, 2)
                $lowGainRetryTrail.Add(("{0} → {1:N2} MB（收益 {2:N2}%）" -f $escalationText,($retryBytes/1MB),$retryGain))
                Write-Log ("重试产物更小（{0:N2} MB → {1:N2} MB，收益 {2:N2}%），已替换当前产物：{3}" -f ($currentBytes/1MB),($retryBytes/1MB),$retryGain,$File.FullName) "INFO" "low-gain-retry-adopted" @{ source=$File.FullName; attempt=$attemptNo; previousBytes=$currentBytes; retryBytes=$retryBytes; retryGainPercent=$retryGain } -Key -Tone decision
            } else {
                try { Remove-Item -LiteralPath $retryTemp -Force } catch { Write-SwallowedException "delete-useless-retry-temp" $_.Exception.Message }
                $AmfQpI = $artifactQpI; $AmfQpP = $artifactQpP; $CRF = $artifactCrf
                Write-Log ("重试产物没有更小（{0:N2} MB，当前 {1:N2} MB），停止重试：{2}" -f ($retryBytes/1MB),($currentBytes/1MB),$File.FullName) "WARN" "low-gain-retry-no-gain" @{ source=$File.FullName; attempt=$attemptNo; retryBytes=$retryBytes; currentBytes=$currentBytes }
                break
            }
        }

        # V3.29.12：重试期间被取消，别再跑完整解码校验（按分钟算）才发现该丢弃。
        if (Test-QueueCancelled) {
            $script:QueueCancelRequested = $true
            try { if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force } } catch { Write-SwallowedException "delete-cancelled-temp" $_.Exception.Message }
            Write-Log "队列请求取消，丢弃本文件已完成但未发布的编码产物：$($File.Name)" "WARN" "queue-cancelled" @{ source=$File.FullName; index=$Index; total=$Total; phase="post-retry" } -Key -Tone warn
            return
        }
        Write-Log "编码结束，开始输出容器/流信息校验：$($File.Name)" "INFO" "validation-start" @{ source=$File.FullName; temp=$temp }
        if (-not $NoProgress) {
            Write-Progress -Id 1 -Activity "FFmpeg 批量压制" -Status "文件 $Index/$Total 输出校验：$($File.Name)" -PercentComplete ([math]::Min(99.9,((($Index - 0.01) / [math]::Max(1,$Total)) * 100.0)))
            Write-Progress -Id 2 -ParentId 1 -Activity "输出校验" -Status "检查容器、分辨率、时长、音轨和字幕" -PercentComplete 50
        }


        $script:DecodeDefect = ""
        $script:DecodeAudioFallbackUsed = $false
        $verify = Test-OutputMatchesPlan -File $File -Temp $temp -OutputWidth $outputWidth -OutputHeight $outputHeight -OutputProfile $outputProfile -BitDepth $bitDepth -Encoder $actualEncoder -SourceColorRange $sourceColorRange -Primaries $primaries -Transfer $transfer -ColorSpace $colorSpace -TransferTagDropped ([bool]$transferTagDropped) -Duration ([double]$duration) -Fps ([double]$fps) -AudioCount ([int]$audioCount) -SubtitleCount ([int]$subtitleCount) -ExpectThumbnail ([bool]($thumbStatus -eq "created")) -ThumbnailMaxEdge ([int]$ThumbnailMaxEdge) -ThumbnailRequireAspect ([bool]($thumbSource -eq "frame")) -ThumbnailSource ([string]$thumbSource) -NoDecodeVerify ([bool]$NoDecodeVerify) -VerifyTimeoutSeconds ([int]$VerifyTimeoutSeconds) -NoProgress ([bool]$NoProgress) -Index $Index -Total $Total -Base $base
        $outProbe = $verify.Probe
        $outVideo = $verify.Video
        $outDuration = $verify.Duration
        $outAudioCount = $verify.AudioCount
        $outSubtitleCount = $verify.SubtitleCount

        # Gain gate, checked on the finished temp file and *before* publish: once Publish-Output has
        # moved the file and written a manifest, the only way back is -Overwrite. The temp size is the
        # real result (publish does not re-encode), so this is the same number the CSV would report.
        $tempBytes = [long](Get-Item -LiteralPath $temp).Length
        $gainPercent = if ($sourceBytes -gt 0) { [math]::Round((1 - ($tempBytes / [double]$sourceBytes)) * 100, 2) } else { 0.0 }
        if ($MinGainPercent -gt 0 -and $gainPercent -lt $MinGainPercent) {
            # The row keeps the measured size so the CSV still shows "would have been X MB", while
            # Output stays empty (nothing was published) and the temp file is removed by the finally.
            $outBytes = $tempBytes
            $outMB = [math]::Round($tempBytes / 1MB, 2)
            $reduction = $gainPercent
            $largerThanSource = $tempBytes -gt $sourceBytes
            $status = "SKIPPED_NOT_SMALLER"
            $retryNote = if ($lowGainRetryCount -le 0) { "" } elseif ($lowGainRetryTrail.Count -gt 0) { "；已自动更激进重试 $lowGainRetryCount 次（$($lowGainRetryTrail -join '；')）仍不达标" } else { "；已自动更激进重试 $lowGainRetryCount 次但没产出更小的产物，仍不达标" }
            $skipReason = "GAIN_BELOW_THRESHOLD: source=$sourceBytes output=$tempBytes gain=$gainPercent% threshold=$MinGainPercent% retries=$lowGainRetryCount"
            $gainWord = if ($largerThanSource) { "压完反而比源大" } else { "只省了 $gainPercent%" }
            Write-Log ("跳过（收益不足）：{0} | 原因：{1}（源 {2:N2} MB → 产物 {3:N2} MB，{4:N2}%，门槛 {5}%）{6} | 不发布，源文件保持原样" -f $File.Name,$gainWord,$srcMB,$outMB,$gainPercent,$MinGainPercent,$retryNote) "WARN" "file-skipped-low-gain" @{ source=$File.FullName; output=$dest; sourceBytes=$sourceBytes; outputBytes=$tempBytes; gainPercent=$gainPercent; minGainPercent=$MinGainPercent; lowGainRetries=$lowGainRetryCount; status=$status } -Key -Tone warn
            return
        }

        if (Test-QueueCancelled) {
            $script:QueueCancelRequested = $true
            try { if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force } } catch { Write-SwallowedException "delete-cancelled-temp" $_.Exception.Message }
            Write-Log "队列请求取消，丢弃本文件已验证但未发布的编码产物：$($File.Name)" "WARN" "queue-cancelled" @{ source=$File.FullName; index=$Index; total=$Total; phase="pre-publish" } -Key -Tone warn
            return
        }
        if ($null -ne $sourceShaTask) {
            # 编码前开始的后台哈希在这里收口：清单与发布前的复核都要这个值。
            $sourceSha256 = Complete-SourceHashAsync $sourceShaTask $File.FullName
            $sourceShaTask = $null
        }
        # publish and completed share the file-boundary percentage: the reader's last encode tick is
        # already (Index-1)+99.9%, so any value below Index would make the queue's progress bar go backwards.
        if ($script:QueueActive) { Write-QueueProgress -Stage "publish" -Percent ((($Index) / [math]::Max(1,$Total)) * 100.0) -Extra @{ encoder=$actualEncoder; sourceBytes=[long]$sourceBytes; source=$File.FullName; index=$Index; total=$Total } }
        $published = Publish-Output -File $File -Temp $temp -Dest $dest -ManifestPath $manifestPath -Overwrite ([bool]$overwriteThisFile) -SourceBytes ([long]$sourceBytes) -SourceLastWriteUtcTicks ([long]$sourceLastWriteUtcTicks) -SourceSha256 $sourceSha256
        $outBytes = $published.OutputBytes
        $outMB = $published.OutputMB
        if ($script:QueueActive) { Write-QueueProgress -Stage "completed" -Percent ((($Index) / [math]::Max(1,$Total)) * 100.0) -Extra @{ encoder=$actualEncoder; sourceBytes=[long]$sourceBytes; outputBytes=[long]$outBytes; source=$File.FullName; index=$Index; total=$Total; thumbnail=$(if ($thumbStatus -eq "created") { @{ source=[string]$thumbSource; width=[int]$thumbWidth; height=[int]$thumbHeight; bytes=[long]$thumbBytes } } else { $null }) } }
        if ($outBytes -gt 0 -and $sourceBytes -gt 0) {
            $ratio = [math]::Round($sourceBytes / $outBytes, 3)
            $reduction = [math]::Round((1 - ($outBytes / $sourceBytes)) * 100, 2)
            $largerThanSource = $outBytes -gt $sourceBytes
        }
        if ($largerThanSource) {
            # CRF is a quality target, not a size guarantee: already-efficient sources (low-bitrate
            # H.264, animation) can grow. Keep SUCCESS (the output is valid) but make it visible.
            Write-Log ("输出比源文件大：{0} | {1:N2} MB -> {2:N2} MB（{3:N2}%）；该文件白压，考虑跳过此内容或换更高 CRF" -f $dest,$srcMB,$outMB,$reduction) "WARN" "output-larger-than-source" @{ source=$File.FullName; output=$dest; sourceBytes=$sourceBytes; outputBytes=$outBytes; reductionPercent=$reduction }
        }
        if ($encodeResult.LastProgress -and $encodeResult.LastProgress.ContainsKey("frame")) {
            [void][long]::TryParse([string]$encodeResult.LastProgress["frame"], [ref]$encodedFrameCount)
        }
        if ($encodeSeconds -gt 0) {
            $realTimeFactor = [math]::Round($duration / $encodeSeconds, 3)
            if ($encodedFrameCount -gt 0) { $encodeFPS = [math]::Round($encodedFrameCount / $encodeSeconds, 2) }
            elseif ($fps -gt 0) { $encodeFPS = [math]::Round(($duration * $fps) / $encodeSeconds, 2) }
        }
        if ($duration -gt 0) { $outBitrateMbps = [math]::Round(($outBytes * 8 / $duration) / 1000000, 3) }
        $manifestEncoderParamHash = if ($requestedEncoder -eq "auto") {
            Get-StringSha256 (Get-EncoderParamSignature $actualEncoder $X265Pools $X265FrameThreads $requestedCrf $Profile $AmfRateControl ([bool]$AmfVbaq) ([bool]$AmfPreAnalysis) $AmfQuality $requestedAmfQpI $requestedAmfQpP)
        } else { $currentEncoderParamHash }
        $manifest = [ordered]@{
            kitVersion = $script:ManifestSchemaVersion
            source = $File.FullName
            sourceBytes = [long]$sourceBytes
            sourceLastWriteUtcTicks = [long]$sourceLastWriteUtcTicks
            # Empty in -ResumeFingerprint metadata mode: the manifest then says so through
            # fingerprintMode, and a later hash-mode run treats the output as unverifiable.
            sourceSha256 = [string]$sourceSha256
            fingerprintMode = [string]$ResumeFingerprint
            profile = $Profile
            encoder = $requestedEncoder
            actualEncoder = $actualEncoder
            outputMode = $OutputMode
            crf = $requestedCrf   # 请求值（续跑比对用）；重试后实际用的值在 effectiveCrf / amfQpI / amfQpP
            preset = $Preset
            maxHeight = $MaxHeight
            maxShortEdge = $MaxShortEdge
            outputDurationSeconds = [double]$outDuration
            outputCodec = [string](Get-ObjectField $outVideo[0] "codec_name" "")
            outputProfile = [string](Get-ObjectField $outVideo[0] "profile" "")
            outputPixelFormat = [string](Get-ObjectField $outVideo[0] "pix_fmt" "")
            outputAudioCount = [int]$outAudioCount
            outputSubtitleCount = [int]$outSubtitleCount
            # V3.24.0：视频流总数（含 attached_pic 封面）。旧清单没有这个字段，读取方必须按缺省处理，
            # 因此它只是记录，不参与复用判定。
            outputVideoStreamCount = [int]$verify.VideoStreamCount
            # 封面决策全部可选，旧清单缺失即"没有封面信息"（D1：不升 kitVersion，靠字段存在性判断）。
            thumbnailMode = [string]$effectiveThumbnail
            thumbnailSource = [string]$thumbSource
            thumbnailStatus = [string]$thumbStatus
            thumbnailWidth = [int]$thumbWidth
            thumbnailHeight = [int]$thumbHeight
            thumbnailBytes = [long]$thumbBytes
            thumbnailParamHash = [string]$currentThumbnailParamHash
            x265Pools = $X265Pools
            x265FrameThreads = $X265FrameThreads
            # Rate control is recorded separately from crf: for AMF, crf is a QP baseline (cqp) or the
            # qvbr quality level, and a reader must not compare it to an x265 CRF.
            rateControl = if ($actualEncoder -eq "amf-hevc") { if ($AmfRateControl -eq "qvbr") { "QVBR" } else { "CQP" } } else { "CRF" }
            amfRateControl = $AmfRateControl
            amfQuality = $AmfQuality
            amfQpI = $AmfQpI
            amfQpP = $AmfQpP
            effectiveCrf = [int]$CRF
            lowGainRetriesAdopted = [int]$lowGainRetryTrail.Count
            interlacePolicy = $InterlacePolicy
            amfVbaq = [bool]$AmfVbaq
            amfPreAnalysis = [bool]$AmfPreAnalysis
            decoderThreads = $DecoderThreads
            filterThreads = $FilterThreads
            encoderParamHash = $manifestEncoderParamHash
            audioPolicyVersion = [string]$script:AudioPolicyVersion
            sourceWidth = $width
            sourceHeight = $height
            # Display geometry is stored explicitly: coded dimensions alone cannot reproduce the
            # resolution class of an anamorphic or rotated source (1280x720 SAR 2:1 is a 2560x720
            # clip). Resume reads these back so run N and run N+1 report the same numbers.
            sourceSar = [string](Get-ObjectField $v "sample_aspect_ratio" "1:1")
            sourceRotation = [double][math]::Round([double]$rotation, 3)
            sourceDisplayWidth = [int]$displayWidth
            sourceDisplayHeight = [int]$displayHeight
            sourceResolutionClass = [string]$resolutionClass
            outputWidth = $outputWidth
            outputHeight = $outputHeight
            bitDepth = $bitDepth
            # V3.29.112：HDR 只读标注（kind= hdr10|hlg|dolby-vision|hdr-side-data-only|sdr）。旧清单没有这三个
            # 字段，读取方按缺省处理即可；它们不进 encoderParamHash，不会让存量产物被判成需要重压。
            hdrKind = [string]$hdrKind
            hdrMasterDisplay = [string]$hdrMasterDisplay
            hdrMaxCll = [string]$hdrMaxCll
            outputBytes = [long]$outBytes
            ffmpegVersion = [string]$script:FFmpegVersion
            completedAt = (Get-Date).ToString("o")
            # Verification tier. Older manifests have no such keys and are reported as UNKNOWN,
            # never as "full decode passed": -NoDecodeVerify skips the full read by design, and the
            # resume path must not upgrade that skip into a claim it cannot back.
            validationVersion = 1
            structureVerified = $true
            fullDecodeVerified = (-not $NoDecodeVerify)
            fullDecodeVerifiedAt = if ($NoDecodeVerify) { $null } else { (Get-Date).ToString("o") }
            decodeVerifySkipped = [bool]$NoDecodeVerify
        }
        $manifestTemp = $manifestPath + ".partial"
        Register-QueueTemp -Path $manifestTemp
        $manifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $manifestTemp -Encoding UTF8
        Move-Item -LiteralPath $manifestTemp -Destination $manifestPath -Force
        $outputVideoBitrate = Convert-ToInvariantDouble (Get-ObjectField $outVideo[0] "bit_rate")
        if ($outputVideoBitrate -gt 0) { $outVideoBitrateMbps = [math]::Round(($outputVideoBitrate / 1000000), 3) }
        $status = "SUCCESS"
        # SUCCESS with -NoDecodeVerify is a structured-only archive: the row and the manifest both
        # say so, and the summary counts it apart from full-decode-verified outputs.
        $validationLevel = if ($NoDecodeVerify) { "STRUCTURE_ONLY" } else { "FULL_DECODE" }
        $estimateNote = if ($estimateCountedInBatchTotal -and $estimatedEncodeSeconds -gt 0) { " | 估时 {0}（实际 {1}，偏差 {2:N0}%）" -f (Format-Clock $estimatedEncodeSeconds),(Format-Clock ($encodeSeconds + $estimateSampleElapsedSeconds)),((($encodeSeconds + $estimateSampleElapsedSeconds) - $estimatedEncodeSeconds) / $estimatedEncodeSeconds * 100) } else { "" }
        $thumbNote = if ($thumbStatus -eq "created") { " | 封面={0}x{1}/{2}KB" -f $thumbWidth,$thumbHeight,[math]::Round($thumbBytes / 1KB, 0) } else { "" }
        Write-Log ("成功：{0} | 压缩率 {1:N2}%（{2:N2} MB → {3:N2} MB，压缩比 {4}:1）| 编码器={5} | {6:N2} FPS | 实时倍速 {7:N2}x | 验证={8}{9}{10} | 输出={11}" -f (Split-Path -Leaf $dest),$reduction,$srcMB,$outMB,$ratio,$actualEncoder,$encodeFPS,$realTimeFactor,$validationLevel,$estimateNote,$thumbNote,$dest) "INFO" "file-success" @{ source=$File.FullName; output=$dest; status="SUCCESS"; index=$Index; total=$Total; resolutionClass=$resolutionClass; outputResolutionClass=$outputResolutionClass; width=$width; height=$height; displayWidth=$displayWidth; displayHeight=$displayHeight; outputWidth=$outputWidth; outputHeight=$outputHeight; bitDepth=$bitDepth; pixelFormat=$pixelFormat; sourceBytes=$sourceBytes; outputBytes=$outBytes; reductionPercent=$reduction; compressionRatio=$ratio; framesEncoded=$encodedFrameCount; encodeFPS=$encodeFPS; realtimeFactor=$realTimeFactor; encodeSeconds=$encodeSeconds; validationLevel=$validationLevel; actualEncoder=$actualEncoder; thumbnailMode=[string]$thumbMode; thumbnailSource=[string]$thumbSource; thumbnailStatus=[string]$thumbStatus; thumbnailWidth=[int]$thumbWidth; thumbnailHeight=[int]$thumbHeight; thumbnailBytes=[long]$thumbBytes; estimatedEncodeSeconds=$estimatedEncodeSeconds; estimateDeviationPercent=$(if ($estimateCountedInBatchTotal -and $estimatedEncodeSeconds -gt 0) { [math]::Round((($encodeSeconds + $estimateSampleElapsedSeconds) - $estimatedEncodeSeconds) / $estimatedEncodeSeconds * 100,0) } else { $null }); ffmpegLog=$fileLogPath } -Key -Tone ok
    }
    catch {
        $catchRan = $true
        $errorText = $_.Exception.Message
        # A probe that timed out means the medium itself is not answering; re-probing it in the
        # finally block for a resolution class would double the stall per file for nothing.
        if ($errorText -match "ffprobe 探测超时") { $probeTimedOut = $true }
        if ($errorText -like "ffprobe 不是媒体文件*") {
            # Ambiguous extensions (.ts/.mpe) and broken downloads land here: it is a skip, not a
            # failure, so the batch exit code stays 0 for a directory that merely contains non-media.
            $status = "SKIPPED_NOT_MEDIA"
            $skipReason = "not-media"
            Write-Log "跳过（不是媒体文件）：$($File.FullName)" "WARN" "file-skip-not-media" @{ source=$File.FullName; status=$status; index=$Index; total=$Total; error=$errorText }
        } else {
            Write-Log ("失败：{0} | 原因：{1} | 日志：{2}" -f $File.Name,$errorText,$fileLogPath) "ERROR" "file-failed" @{ source=$File.FullName; output=$dest; status="FAILED"; index=$Index; total=$Total; error=$errorText; ffmpegLog=$fileLogPath }
        }
    }
    finally {
        # 后台源哈希必须在所有退出路径上收口：提前 return（取消）或 throw 都会跳过发布前的 join，
        # 任务还握着源文件的读句柄、异常也没人观察。等不到就记一条告警——硬等会把一次取消拖成几分钟。
        if ($null -ne $sourceShaTask) {
            try {
                if (-not $sourceShaTask.Wait(5000)) {
                    Write-Log "源哈希后台任务在本文件结束时仍未完成，已放弃等待：$($File.FullName)" "WARN" "source-hash-abandoned" @{ source=$File.FullName; index=$Index; total=$Total }
                }
            } catch { Write-SwallowedException "abandon-source-hash" $_.Exception.Message }
            $sourceShaTask = $null
        }
        $timer.Stop()
        $script:CompletedFileElapsedSeconds += $timer.Elapsed.TotalSeconds
        # Ctrl+C stops the pipeline: the catch body never runs, but this finally does. Only a status
        # that is still the initial FAILED (skip paths assign their own SKIPPED_*, success assigns
        # SUCCESS, and a real failure always went through catch) can be an interruption. Without this
        # branch such a file was recorded as FAILED with an empty Error and left its .partial behind.
        if ($status -eq "FAILED" -and -not $catchRan) {
            $status = "ABORTED"
            $skipReason = "interrupted"
        }
        # Temp cleanup lives here, not in catch: it must also cover the ABORTED path. -KeepFailedTemp
        # still keeps the artifact for post-mortem, and a published SUCCESS has already moved it.
        if ($status -ne "SUCCESS" -and -not $KeepFailedTemp -and $temp) {
            if ([IO.File]::Exists($temp)) {
                try { [IO.File]::Delete($temp) } catch { Write-SwallowedException "delete-partial-temp" $_.Exception.Message }
            }
        }
        # 封面临时文件跟着临时视频一起清：SUCCESS 时它已被编码消费完、也没有进容器以外的地方；
        # -KeepFailedTemp 保留它以复现"封面把编码搞挂"的现场。它不在 $temp 路径上，必须单列一条。
        if ($thumbCoverPath -and -not ($status -ne "SUCCESS" -and $KeepFailedTemp)) {
            if ([IO.File]::Exists($thumbCoverPath)) {
                try { [IO.File]::Delete($thumbCoverPath) } catch { Write-SwallowedException "delete-cover-temp" $_.Exception.Message }
            }
        }
        # V3.29.11：低收益重试的临时产物（$temp.retryN）不能靠上面的 $temp 那一条兜住——重试中途
        # 抛异常时它会留在盘上。无条件清掉：能走到这里说明本次重试已经收口，产物要么已并入 $temp，
        # 要么已被判定无用。
        if ($temp) {
            try {
                # 与重试时的命名同口径：<无扩展名>.retryN<原扩展名>，所以通配符要落在扩展名之前。
                $retryLeftovers = @([IO.Directory]::GetFiles([IO.Path]::GetDirectoryName($temp), ([IO.Path]::GetFileNameWithoutExtension($temp) + ".retry*")))
            } catch {
                $retryLeftovers = @()
                Write-SwallowedException "enumerate-retry-temp" $_.Exception.Message
            }
            foreach ($retryLeftover in $retryLeftovers) {
                try { [IO.File]::Delete($retryLeftover) } catch { Write-SwallowedException "delete-retry-temp" $_.Exception.Message }
            }
        }
        if ($status -eq "SUCCESS" -and $encodeSeconds -gt 0 -and $sourceBytes -gt 0) {
            $script:EncodedSourceBytesTotal += $sourceBytes
            $script:EncodedSecondsTotal += $encodeSeconds
        }
        if ($ownsOutputMutex -and $null -ne $outputMutex) {
            try { $outputMutex.ReleaseMutex() } catch {}
        }
        if ($null -ne $outputMutex) { $outputMutex.Dispose() }
        if ([string]::IsNullOrWhiteSpace($resolutionClass) -and $File.Exists -and -not $probeTimedOut -and $status -notin @("ABORTED","SKIPPED_NOT_MEDIA")) {
            # Untracked / old-manifest / invalid / locked outputs return before the source is
            # probed. Classify them here so the CSV row, summary.resolutionBreakdown.found and
            # Search-Logs -ResolutionClass do not silently miss these files.
            try {
                $lateProbe = Get-Probe $File.FullName
                $lateVideo = @((Get-ObjectField $lateProbe "streams" @()) | Where-Object {
                    [string](Get-ObjectField $_ "codec_type" "") -eq "video" -and
                    [int](Get-ObjectField (Get-ObjectField $_ "disposition") "attached_pic" 0) -ne 1
                } | Select-Object -First 1)
                if ($lateVideo.Count -gt 0) {
                    $lateGeometry = Get-DisplayGeometry $lateVideo[0]
                    $width = [int]$lateGeometry.Width
                    $height = [int]$lateGeometry.Height
                    $displayWidth = [int]$lateGeometry.DisplayWidth
                    $displayHeight = [int]$lateGeometry.DisplayHeight
                    $resolutionClass = [string]$lateGeometry.ResolutionClass
                    if ($duration -le 0) { $duration = Convert-ToInvariantDouble (Get-ObjectField (Get-ObjectField $lateProbe "format") "duration") }
                    if ($duration -le 0) { $duration = Convert-ToInvariantDouble (Get-ObjectField $lateVideo[0] "duration") }
                    if ($fps -le 0) {
                        $fps = Convert-Fraction ([string](Get-ObjectField $lateVideo[0] "avg_frame_rate"))
                        if ($fps -le 0) { $fps = Convert-Fraction ([string](Get-ObjectField $lateVideo[0] "r_frame_rate")) }
                    }
                }
            } catch {
                # 补分辨率归类失败只影响报表一列，但不能静默：CSV 里 ResolutionClass 空着时，
                # 运维至少能在日志里看到是哪一步没探出来（复审 D-116）。
                Write-SwallowedException "late-geometry-probe" $_.Exception.Message
            }
        }
        # -CRF is x265's CRF / AMF QVBR quality-level compatibility input. AMF CQP uses the
        # independent -AmfQpI/-AmfQpP controls; keep the CRF column for compatibility but report
        # actual QP columns separately so cross-encoder reports are not misinterpreted.
        $isAmfRateControl = ($actualEncoder -eq "amf-hevc")
        $rateControl = if ($isAmfRateControl) { if ($AmfRateControl -eq "qvbr") { "QVBR" } else { "CQP" } } else { "CRF" }
        $qpI = if ($isAmfRateControl -and $AmfRateControl -ne "qvbr") { $AmfQpI } else { "" }
        $qpP = if ($isAmfRateControl -and $AmfRateControl -ne "qvbr") { $AmfQpP } else { "" }
        $row = [pscustomobject]@{
            CompletedAt = (Get-Date).ToString("o")
            Source = $File.FullName
            Output = if ($status -in @("SUCCESS","SKIPPED_EXISTS")) { $dest } else { "" }
            Profile = $Profile; Encoder = $actualEncoder; RequestedEncoder = $requestedEncoder; OutputMode = $OutputMode; CRF = $CRF; Preset = $Preset
            RateControl = $rateControl; QualityTarget = if ($isAmfRateControl -and $AmfRateControl -eq "cqp") { $AmfQpI } else { $CRF }; QpI = if ($isAmfRateControl -and $AmfRateControl -eq "cqp") { $AmfQpI } else { "" }; QpP = if ($isAmfRateControl -and $AmfRateControl -eq "cqp") { $AmfQpP } else { "" }
            SourceCodec = $sourceCodec; SourcePixelFormat = $pixelFormat; BitDepth = $bitDepth; ChromaSubsampling = $chromaSubsampling
            Width = $width; Height = $height; DisplayWidth = $displayWidth; DisplayHeight = $displayHeight
            OutputWidth = $outputWidth; OutputHeight = $outputHeight; ResolutionClass = $resolutionClass; OutputResolutionClass = $outputResolutionClass
            MaxHeight = $MaxHeight; MaxShortEdge = $MaxShortEdge; ScaleFilter = $scaleFilter; FPS = [math]::Round($fps,3)
            DurationSeconds = [math]::Round($duration,2); AudioTracks = $audioCount; TextSubtitleTracks = $subtitleCount
            SourceReportedBitrateMbps = $sourceVideoBitrateMbps; SourceBitrateBasis = $sourceBitrateBasis
            SourceBytes = $sourceBytes; OutputBytes = $outBytes
            FingerprintMode = $ResumeFingerprint
            SourceMB = $srcMB; OutputMB = $outMB; OutputVideoBitrateMbps = $outVideoBitrateMbps
            OutputTotalBitrateMbps = $outBitrateMbps; ReductionPercent = $reduction; CompressionRatio = $ratio
            LargerThanSource = [bool]$largerThanSource
            FramesEncoded = $encodedFrameCount; EncodeFPS = $encodeFPS; RealTimeFactor = $realTimeFactor
            EncodeSeconds = $encodeSeconds; TotalElapsedSeconds = [math]::Round($timer.Elapsed.TotalSeconds,1)
            EstimateSampleSeconds = $EstimateSampleSeconds; EstimateSampleElapsedSeconds = $estimateSampleElapsedSeconds
            EstimateRealtimeFactor = $estimateRealtimeFactor; EstimatedEncodeSeconds = $estimatedEncodeSeconds
            EstimatedBatchRemainingSeconds = $estimatedBatchRemainingSeconds; EstimatedBatchFinishAt = $estimatedBatchFinishAt
            EstimatedOutputMB = [math]::Round($estimatedOutputBytes/1MB,2); EstimatedReductionPercent = $estimatedReductionPercent
            ProjectedMinutesPerSourceHour = if ($realTimeFactor -gt 0) { [math]::Round(60 / $realTimeFactor,1) } else { 0 }
            Status = $status; SkipReason = $skipReason; Error = $errorText; ValidationLevel = $validationLevel
            FFmpegLog = if ($fileLogPath -and (Test-Path -LiteralPath $fileLogPath)) { $fileLogPath } else { "" }
            # V3.24.0 追加列（放末尾，既有列序不变，旧的 SPSS/Excel 视图仍能按列名读取）。
            ThumbnailMode = [string]$thumbMode
            ThumbnailSource = [string]$thumbSource
            ThumbnailBytes = if ($null -ne $thumbBytes) { [long]$thumbBytes } else { 0 }
            # P-001 追加列（放末尾，既有列序不变）：解码故障归因 source|output|unknown，空=没有失败。
            DecodeDefect = [string]$script:DecodeDefect
            AudioFallbackUsed = [bool]$script:DecodeAudioFallbackUsed
            # V3.29.112 追加列（放末尾）：HDR 只读标注，不改画面；SDR 记 sdr、HDR 记类型与峰值亮度。
            HdrKind = [string]$hdrKind
            HdrMasterDisplay = [string]$hdrMasterDisplay
            HdrMaxCll = [string]$hdrMaxCll
        }
        $script:Rows.Add($row)
        # V3.27.0：逐文件结局事件。分块组里先完成的文件不必等整组结束；组中途崩溃时，
        # 队列按这条事件保留它的真实状态，而不是把整组都改判中断。
        if ($script:QueueActive -and $status -ne "ABORTED") {
            Write-QueueProgress -Stage "file-done" -Percent 100 -Extra @{
                source = $File.FullName; index = $Index; total = $Total
                status = $status; skipReason = $skipReason
                output = $(if ($status -in @("SUCCESS","SKIPPED_EXISTS")) { $dest } else { "" })
                validationLevel = $validationLevel
            }
        }
        Save-Report
        if ($status -eq "ABORTED") {
            Write-Log "文件处理被中断（未提交输出）：$($File.FullName)" "WARN" "file-aborted" @{ source=$File.FullName; status=$status; index=$Index; total=$Total; reason="interrupted" }
        } elseif ($status -ne "SUCCESS" -and $status -notlike "SKIPPED*" -and $status -ne "PLANNED") {
            Write-Log "文件结束状态：$status | $($File.FullName)" "ERROR" "file-finish" @{ source=$File.FullName; status=$status; index=$Index; total=$Total; error=$errorText }
        } elseif ($status -like "SKIPPED*" -or $status -eq "PLANNED") {
            Write-Log ("文件结束状态：{0} | {1} | 原因：{2}" -f $status,(Split-Path -Leaf $File.FullName),$skipReason) "INFO" "file-finish" @{ source=$File.FullName; status=$status; index=$Index; total=$Total; reason=$skipReason }
        } else {
            Write-Log "文件处理完成：$($File.FullName)" "INFO" "file-finish" @{ source=$File.FullName; status=$status; index=$Index; total=$Total }
        }
    }
}


$ffmpegVersion = (& $script:FFmpeg -version 2>$null | Select-Object -First 1)
$script:FFmpegVersion = [string]$ffmpegVersion
# ---- Human-facing batch header -------------------------------------------------------------
# Three key lines instead of one 2 KB parameter wall: where it writes, which codec it will use and
# what it refuses to publish. The full parameter dump stays one DEBUG line below for the record.
$modeText = if ($script:SourceOutputMode) { "源目录输出，每个源旁写 <原名>.hevc.mp4" } else { "外部输出，镜像目录树" }
$policyText = switch ($Encoder) {
    "auto" { "auto — SDR 8-bit 4:2:0 → AMF hevc_amf（$AmfRateControl quality=$AmfQuality QP $AmfQpI/$AmfQpP），10-bit → x265 $Preset Main10（pools $X265Pools/ft $X265FrameThreads）" }
    "amf-hevc" { "固定 AMF hevc_amf（$AmfRateControl quality=$AmfQuality QP $AmfQpI/$AmfQpP）" }
    default { "固定 x265 $Preset（CRF $CRF，pools $X265Pools/ft $X265FrameThreads）" }
}
$gainGuardText = if ($MinGainPercent -gt 0) {
    if ($LowGainRetries -gt 0) { "$MinGainPercent%，不足不发布（不达标先自动更激进重试 $LowGainRetries 次）" } else { "$MinGainPercent%，不足不发布" }
} else { "关闭（变大也发布）" }
$coverGuardText = if ($CoverPolicy -eq "overwrite") { "覆盖（源有封面也抽帧替换）" } else { "保留原有（默认）" }
$guardText = "收益门槛 $gainGuardText · 封面策略 $coverGuardText · 隔行 $(if ($InterlacePolicy -eq "auto") { "auto（bwdif 去隔行）" } else { "skip（保护性跳过）" }) · 预估采样 $(if ($EstimateSampleSeconds -gt 0) { "$EstimateSampleSeconds 秒" } else { "关闭" }) · 温控 $(if ($ThermalMaxC -gt 0) { "$ThermalMaxC℃ 停 / 回落 $(if ($ThermalResumeC -gt 0) { $ThermalResumeC } else { $ThermalMaxC - 8 })℃" } else { "关闭" }) · 编码中温控 $(if ($ThermalWatchdog) { "开（${ThermalWatchdogPollSeconds}s 采样 / 最长挂起 ${ThermalWatchdogMaxPauseSeconds}s）" } else { "关闭（只在文件之间检查）" }) · 利用率 $(if ($GpuUtilWatchdog) { "节流（≥${GpuUtilMaxPercent}% 停 ${GpuUtilDutyOffSeconds}s / 跑 ${GpuUtilDutyOnSeconds}s）" } elseif ($GpuUtilObserve) { "只观测（≥${GpuUtilMaxPercent}%）" } else { "关闭" }) · 降档 $(if ($GpuUtilDownshift) { "连续 ${GpuUtilDownshiftAfterFiles} 个文件越线后 QP+${GpuUtilDownshiftQpStep} / CRF+${GpuUtilDownshiftCrfStep}，最多 ${GpuUtilDownshiftMaxSteps} 档" } else { "关闭" }) · 挂起看门狗 $(if ($StallTimeoutSeconds -gt 0) { "$StallTimeoutSeconds 秒" } else { "关闭" })"
Write-Log "本批任务：$resolvedInput → $($script:OutputRoot)（$modeText）| Profile=$Profile | $(if ($Plan) { "计划模式：只判定，不编码、不写产物" } else { "开始执行" })" "INFO" "batch-start" @{ input=$resolvedInput; output=$script:OutputRoot; recursive=[bool]$Recursive; progressEnabled=(-not $NoProgress); progressRefreshSeconds=$ProgressRefreshSeconds; stallTimeoutSeconds=$StallTimeoutSeconds; verifyTimeoutSeconds=$VerifyTimeoutSeconds; probeTimeoutSeconds=$ProbeTimeoutSeconds; verifyExistingDecode=[bool]$VerifyExistingDecode; ffmpeg=$script:FFmpeg; ffprobe=$script:FFprobe; ffmpegVersion=[string]$ffmpegVersion; maxHeight=$MaxHeight; maxShortEdge=$MaxShortEdge; x265Pools=$X265Pools; x265FrameThreads=$X265FrameThreads; decoderThreads=$DecoderThreads; filterThreads=$FilterThreads; outputMode=$OutputMode; amfRateControl=$AmfRateControl; amfQuality=$AmfQuality; amfQpI=$AmfQpI; amfQpP=$AmfQpP; interlacePolicy=$InterlacePolicy; estimateSampleSeconds=$EstimateSampleSeconds; skipIfEstimatedGainBelowThreshold=[bool]$SkipIfEstimatedGainBelowThreshold; includeHevcNamedSources=[bool]$IncludeHevcNamedSources; amfVbaq=[bool]$AmfVbaq; amfPreAnalysis=[bool]$AmfPreAnalysis; thermalMaxC=$ThermalMaxC; thermalResumeC=$ThermalResumeC; minGainPercent=$MinGainPercent; lowGainRetries=$LowGainRetries; coverPolicy=$CoverPolicy; resumeFingerprint=$ResumeFingerprint; plan=[bool]$Plan; logDirectory=$script:LogFile } -Key -Tone batch
Write-Log "编码策略：$policyText" "INFO" "batch-start-policy" @{ encoder=$Encoder; amfQuality=$AmfQuality; amfQpI=$AmfQpI; amfQpP=$AmfQpP; preset=$Preset; crf=$CRF } -Key -Tone decision
Write-Log "保护策略：$guardText" "INFO" "batch-start-guard" @{ minGainPercent=$MinGainPercent; lowGainRetries=$LowGainRetries; coverPolicy=$CoverPolicy; interlacePolicy=$InterlacePolicy; estimateSampleSeconds=$EstimateSampleSeconds; thermalMaxC=$ThermalMaxC; stallTimeoutSeconds=$StallTimeoutSeconds } -Key -Tone decision
if ($Plan -and $script:SourceOutputMode) {
    Write-Log "计划模式不写入源目录：计划报表与日志位于 $logDir" "INFO" "plan-log-location" @{ logDir=$logDir; inputRoot=$script:InputRoot } -Key -Tone note
}
Write-Log "批次开始 | 输入=$resolvedInput | 输出=$script:OutputRoot | OutputMode=$OutputMode | Profile=$Profile | Encoder=$Encoder | 速率控制=$(if ($Encoder -eq "auto") { "AUTO(8-bit SDR AMF / 10-bit x265)" } elseif ($Encoder -eq "amf-hevc") { "AMF $AmfRateControl" } else { "x265 CRF" }) | AMF速率控制=$(if ($Encoder -ne "x265") { "$AmfRateControl quality=$AmfQuality qp=$AmfQpI/$AmfQpP vbaq=$([int][bool]$AmfVbaq) pa=$([int][bool]$AmfPreAnalysis)" } else { "不适用" }) | Preset=$Preset | MaxHeight=$MaxHeight | MaxShortEdge=$MaxShortEdge | x265 pools=$X265Pools frameThreads=$X265FrameThreads | 解码线程=$($threadText.Decoder) 滤镜线程=$($threadText.Filter) | 隔行=$InterlacePolicy | 预估采样=${EstimateSampleSeconds}s | 温控=$(if ($ThermalMaxC -gt 0) { "阈值 $ThermalMaxC℃ / 回落 $(if ($ThermalResumeC -gt 0) { $ThermalResumeC } else { $ThermalMaxC - 8 })℃（$(if ($ThermalRequireSensor) { "无传感器即停" } else { "无传感器则仅告警" })）" } else { "关闭" }) | 编码中温控=$(if ($ThermalWatchdog) { "$ThermalWatchdogPollSeconds 秒采样 / 最长挂起 $ThermalWatchdogMaxPauseSeconds 秒" } else { "关闭" }) | 挂起看门狗=$(if ($StallTimeoutSeconds -gt 0) { "$StallTimeoutSeconds 秒" } else { "关闭" }) | 收益门槛=$(if ($MinGainPercent -gt 0) { "$MinGainPercent%" } else { "关闭" }) | 预估收益不足时跳过=$([bool]$SkipIfEstimatedGainBelowThreshold) | 解码验证超时=$(if ($VerifyTimeoutSeconds -eq -1) { "自动(按时长)" } elseif ($VerifyTimeoutSeconds -gt 0) { "$VerifyTimeoutSeconds 秒" } else { "关闭" }) | 探测超时=$(if ($ProbeTimeoutSeconds -gt 0) { "$ProbeTimeoutSeconds 秒" } else { "关闭" }) | $ffmpegVersion" "DEBUG" "batch-start-params" @{ input=$resolvedInput; output=$script:OutputRoot; recursive=[bool]$Recursive; progressEnabled=(-not $NoProgress); progressRefreshSeconds=$ProgressRefreshSeconds; stallTimeoutSeconds=$StallTimeoutSeconds; verifyTimeoutSeconds=$VerifyTimeoutSeconds; probeTimeoutSeconds=$ProbeTimeoutSeconds; verifyExistingDecode=[bool]$VerifyExistingDecode; ffmpeg=$script:FFmpeg; ffprobe=$script:FFprobe; ffmpegVersion=[string]$ffmpegVersion; maxHeight=$MaxHeight; maxShortEdge=$MaxShortEdge; x265Pools=$X265Pools; x265FrameThreads=$X265FrameThreads; decoderThreads=$DecoderThreads; filterThreads=$FilterThreads; outputMode=$OutputMode; amfRateControl=$AmfRateControl; amfQuality=$AmfQuality; amfQpI=$AmfQpI; amfQpP=$AmfQpP; interlacePolicy=$InterlacePolicy; estimateSampleSeconds=$EstimateSampleSeconds; skipIfEstimatedGainBelowThreshold=[bool]$SkipIfEstimatedGainBelowThreshold; includeHevcNamedSources=[bool]$IncludeHevcNamedSources; amfVbaq=[bool]$AmfVbaq; amfPreAnalysis=[bool]$AmfPreAnalysis; thermalMaxC=$ThermalMaxC; thermalResumeC=$ThermalResumeC; thermalWatchdog=[bool]$ThermalWatchdog; thermalWatchdogPollSeconds=$ThermalWatchdogPollSeconds; thermalWatchdogMaxPauseSeconds=$ThermalWatchdogMaxPauseSeconds; minGainPercent=$MinGainPercent; resumeFingerprint=$ResumeFingerprint; interlaceProbeSeconds=$InterlaceProbeSeconds; hardwareDecode=$HardwareDecode; hardwareScale=[bool]$HardwareScale }
$scanTimer = [Diagnostics.Stopwatch]::StartNew()
if ($script:ListMode) {
    $files = @($script:ListFiles | ForEach-Object { $_ })
} else {
    $files = @(Get-VideoFiles -Path $resolvedInput -Recurse ([bool]$Recursive) -IsDirectory $inputIsDirectory | Sort-Object FullName)
}
$scanTimer.Stop()
if ($files.Count -eq 0) {
    Write-Log "没有找到支持的视频文件。" "WARN" "batch-empty" @{ input=$resolvedInput }
    $global:FFmpegBatchExitCode = 2
    if ($ExitWithCode) { exit 2 }
    return [pscustomobject]@{ kind="batch-summary"; runId=$script:RunId; filesFound=0; success=0; failed=0; skipped=0; aborted=$false; exitCode=2; summaryFile=$script:SummaryFile; report=$script:CsvFile; log=$script:LogFile; events=$script:EventsFile; output=$script:OutputRoot }
}
$totalSourceBytes = Get-SafeSum -Items $files -Property "Length"
$script:PendingSourceBytes = [double]$totalSourceBytes
Write-Log "扫描完成：发现 $($files.Count) 个视频文件，总计 $(Format-ByteSize $totalSourceBytes)，扫描耗时 $([math]::Round($scanTimer.Elapsed.TotalSeconds,1)) 秒" "INFO" "batch-scan" @{ fileCount=$files.Count; totalSourceBytes=$totalSourceBytes; scanSeconds=[math]::Round($scanTimer.Elapsed.TotalSeconds,2) } -Key -Tone decision
# Before any encoding: refuse a batch whose sources map onto the same output file. This runs even
# with -Overwrite, because overwriting one archive with another is never the intended repair.
Assert-NoOutputCollision -Files @($files)
# The loop and the summary run inside try/finally so an operator Ctrl+C still leaves a summary
# behind: the stop aborts the loop and every statement after it, but this finally still runs.
# The sleep request is made *inside* the protected region on purpose: the scan, the empty-input
# exit and the output-collision pre-check all happen before it, so an early exit can no longer
# leave the machine pinned awake, and there is exactly one restore call (in the finally below).
$script:KeepAwake = Enter-KeepAwake
try {
    for ($i=0; $i -lt $files.Count; $i++) {
        $file = $files[$i]
        # Queue cancel sits at the same boundary as the thermal check: stopping here costs nothing
        # (resume continues from this file) and never leaves a half-published output behind.
        if (Test-QueueCancelled) { $script:QueueCancelRequested = $true; break }
        if ($script:QueueActive) { Write-QueueProgress -Stage "probe" -Percent (($i / [math]::Max(1,$files.Count)) * 100.0) }
        # Thermal check sits at the file boundary on purpose: stopping here costs nothing (resume
        # continues from this file), while stopping mid-encode wastes the whole file's work.
        if (-not $Plan -and -not (Wait-ThermalHeadroom -Index ($i+1) -Total $files.Count)) {
            $script:ThermalHalted = $true
            break
        }
        if (-not $NoProgress) { Write-Progress -Id 1 -Activity "FFmpeg 批量压制" -Status ("准备文件 {0}/{1}：{2}" -f ($i+1),$files.Count,$file.Name) -PercentComplete (($i / [double]$files.Count) * 100) }
        if ($script:QueueActive) { Write-QueueProgress -Stage "file-start" -Percent 0 -Extra @{ source = $file.FullName; index = ($i + 1); total = $files.Count } }
        Invoke-One -File $file -Index ($i+1) -Total $files.Count
        $done = $i + 1
        if (-not $NoProgress) {
            Write-Progress -Id 2 -ParentId 1 -Activity "当前文件" -Completed -ErrorAction SilentlyContinue
            $displayFailed = @($script:Rows | Where-Object { $_.Status -in @("FAILED","SKIPPED_INVALID_EXISTING","SKIPPED_STALE_EXISTING","SKIPPED_UNTRACKED_EXISTING") }).Count
            $displaySkipped = @($script:Rows | Where-Object { $_.Status -like "SKIPPED*" -and $_.Status -notin @("SKIPPED_INVALID_EXISTING","SKIPPED_STALE_EXISTING","SKIPPED_UNTRACKED_EXISTING") }).Count
            Write-Progress -Id 1 -Activity "FFmpeg 批量压制" -Status ("已处理 {0}/{1} | 成功 {2} | 失败/需处理 {3} | 跳过 {4}" -f $done,$files.Count,@($script:Rows | Where-Object Status -eq "SUCCESS").Count,$displayFailed,$displaySkipped) -PercentComplete (($done / [double]$files.Count) * 100)
        }
    }
    if (-not $NoProgress) {
        Write-Progress -Id 2 -Activity "当前文件" -Completed -ErrorAction SilentlyContinue
        Write-Progress -Id 1 -Activity "FFmpeg 批量压制" -Completed -ErrorAction SilentlyContinue
    }
    Save-Report
    $success = @($script:Rows | Where-Object Status -eq "SUCCESS").Count
    $failed = @($script:Rows | Where-Object { $_.Status -in @("FAILED","SKIPPED_INVALID_EXISTING","SKIPPED_STALE_EXISTING","SKIPPED_UNTRACKED_EXISTING") }).Count
    $skipped = @($script:Rows | Where-Object { ($_.Status -like "SKIPPED*" -or $_.Status -eq "PLANNED") -and $_.Status -notin @("SKIPPED_INVALID_EXISTING","SKIPPED_STALE_EXISTING","SKIPPED_UNTRACKED_EXISTING") }).Count
    $successfulRows = @($script:Rows | Where-Object Status -eq "SUCCESS")
    # 封面三项分开计数：created=本次新生成，reused=复用已有产物（未重压），failed=尝试过但降级发布。
    # 以行上的 ThumbnailStatus 为准，不另立计数器，Ctrl+C 中断路径也能从已写行重算。
    $thumbnailCreatedRows = @($script:Rows | Where-Object { $_.Status -eq "SUCCESS" -and [long]$_.ThumbnailBytes -gt 0 })
    $thumbnailReusedRows = @($script:Rows | Where-Object { $_.Status -eq "SKIPPED_EXISTS" -and [long]$_.ThumbnailBytes -gt 0 })
    $thumbnailFailed = $script:ThumbnailFailedCount
    $thumbnailMissing = $script:ThumbnailMissingCount
    if ($thumbnailMissing -gt 0) {
        Write-Log ("本批有 {0} 个已有产物没有封面（V3.24.0 之前的输出）；已按参数复用、未重压。需要封面时对这些文件用 -Overwrite 或跑 Add-VideoThumbnail.ps1" -f $thumbnailMissing) "WARN" "thumbnail-missing-summary" @{ count=$thumbnailMissing } -Key
    }
    $verifiedRows = @($script:Rows | Where-Object { $_.Status -in @("SUCCESS","SKIPPED_EXISTS") })
    $sourceBytesAll = [double](Get-SafeSum -Items @($script:Rows.ToArray()) -Property "SourceBytes")
    $successfulSourceBytes = [double](Get-SafeSum -Items $successfulRows -Property "SourceBytes")
    $outputBytesAll = [double](Get-SafeSum -Items $successfulRows -Property "OutputBytes")
    $verifiedSourceBytes = [double](Get-SafeSum -Items $verifiedRows -Property "SourceBytes")
    $verifiedOutputBytes = [double](Get-SafeSum -Items $verifiedRows -Property "OutputBytes")
    $totalEncodeSeconds = [double](Get-SafeSum -Items @($script:Rows.ToArray()) -Property "EncodeSeconds")
    $batchElapsed = (Get-Date) - $script:RunStarted
    $resolutionSummary = @{}
    foreach ($className in @("SD_BELOW_720P","HD_720P_CLASS","FHD_1080P_CLASS","QHD_1440P_CLASS","UHD_4K_PLUS_CLASS")) {
        $classRows = @($script:Rows | Where-Object { $_.ResolutionClass -eq $className })
        $classSuccess = @($classRows | Where-Object Status -eq "SUCCESS")
        $classSourceBytes = [double](Get-SafeSum -Items $classSuccess -Property "SourceBytes")
        $classOutputBytes = [double](Get-SafeSum -Items $classSuccess -Property "OutputBytes")
        $classVerified = @($classRows | Where-Object { $_.Status -in @("SUCCESS","SKIPPED_EXISTS") })
        $classVerifiedSourceBytes = [double](Get-SafeSum -Items $classVerified -Property "SourceBytes")
        $classVerifiedOutputBytes = [double](Get-SafeSum -Items $classVerified -Property "OutputBytes")
        $resolutionSummary[$className] = [ordered]@{ found=$classRows.Count; success=$classSuccess.Count; verified=$classVerified.Count; failed=@($classRows | Where-Object { $_.Status -in @("FAILED","SKIPPED_INVALID_EXISTING","SKIPPED_STALE_EXISTING","SKIPPED_UNTRACKED_EXISTING") }).Count; skipped=@($classRows | Where-Object { $_.Status -like "SKIPPED*" -and $_.Status -notin @("SKIPPED_INVALID_EXISTING","SKIPPED_STALE_EXISTING","SKIPPED_UNTRACKED_EXISTING") }).Count; sourceBytes=$classSourceBytes; outputBytes=$classOutputBytes; reductionPercent=if($classSourceBytes -gt 0){[math]::Round((1-($classOutputBytes/$classSourceBytes))*100,2)}else{0}; verifiedSourceBytes=$classVerifiedSourceBytes; verifiedOutputBytes=$classVerifiedOutputBytes; verifiedReductionPercent=if($classVerifiedSourceBytes -gt 0){[math]::Round((1-($classVerifiedOutputBytes/$classVerifiedSourceBytes))*100,2)}else{0} }
    }
    $verifiedReductionPercent = if ($verifiedSourceBytes -gt 0) { [math]::Round((1 - ($verifiedOutputBytes / $verifiedSourceBytes))*100,2) } else { 0 }
    # verifiedFileCount answers "how many outputs match their source" (structure + parameters).
    # It must not be read as "how many were fully decoded": -NoDecodeVerify, legacy manifests without
    # a verification tier and -VerifyExistingDecode all coexist in one batch. Keep the tiers apart.
    $fullDecodeVerifiedRows = @($verifiedRows | Where-Object { $_.ValidationLevel -eq "FULL_DECODE" })
    $structureOnlyRows = @($verifiedRows | Where-Object { $_.ValidationLevel -eq "STRUCTURE_ONLY" })
    $unknownValidationRows = @($verifiedRows | Where-Object { $_.ValidationLevel -ne "FULL_DECODE" -and $_.ValidationLevel -ne "STRUCTURE_ONLY" })
    $unverifiedRows = @($structureOnlyRows) + @($unknownValidationRows)
    $summary = [ordered]@{
        runId = $script:RunId
        startedAt = $script:RunStarted.ToString("o")
        finishedAt = (Get-Date).ToString("o")
        elapsedSeconds = [math]::Round($batchElapsed.TotalSeconds,2)
        aborted = $false
        plan = [bool]$Plan
        input = $resolvedInput
        output = $script:OutputRoot
        profile = $Profile
        encoder = $Encoder
        outputMode = $OutputMode
        crf = $CRF
        rateControl = if ($Encoder -eq "auto") { "AUTO(per-file AMF CQP / x265 CRF)" } elseif ($Encoder -eq "amf-hevc") { if ($AmfRateControl -eq "qvbr") { "QVBR" } else { "CQP" } } else { "CRF" }
        qualityTarget = $CRF
        preset = $Preset
        maxHeight = $MaxHeight
        maxShortEdge = $MaxShortEdge
        x265Pools = $X265Pools
        x265FrameThreads = $X265FrameThreads
        decoderThreads = $DecoderThreads
        filterThreads = $FilterThreads
        amfRateControl = if ($Encoder -ne "x265") { $AmfRateControl } else { "" }
        amfQuality = $AmfQuality
        amfQpI = $AmfQpI
        amfQpP = $AmfQpP
        interlacePolicy = $InterlacePolicy
        estimateSampleSeconds = $EstimateSampleSeconds
        estimatedEncodeSecondsTotal = [math]::Round($script:EstimatedEncodeSecondsTotal,1)
        skipIfEstimatedGainBelowThreshold = [bool]$SkipIfEstimatedGainBelowThreshold
        amfVbaq = [bool]$AmfVbaq
        amfPreAnalysis = [bool]$AmfPreAnalysis
        thermalMaxC = $ThermalMaxC
        thermalResumeC = $ThermalResumeC
        thermalPauseCount = $script:ThermalPauseCount
        thermalHalted = $script:ThermalHalted
        thermalWatchdog = [bool]$ThermalWatchdog
        thermalWatchdogPollSeconds = $ThermalWatchdogPollSeconds
        thermalWatchdogMaxPauseSeconds = $ThermalWatchdogMaxPauseSeconds
    gpuUtilObserve = [bool]$GpuUtilObserve
    gpuUtilWatchdog = [bool]$GpuUtilWatchdog
    gpuUtilMaxPercent = $GpuUtilMaxPercent
    gpuUtilPollSeconds = $GpuUtilPollSeconds
    gpuUtilHighCount = [int]$script:GpuUtilHighCount
    gpuUtilPauseCount = [int]$script:GpuUtilPauseCount
    gpuUtilSampleCount = [int]$script:GpuUtilSampleCount
    gpuUtilDownshift = [bool]$GpuUtilDownshift
    gpuUtilDownshiftSteps = [int]$script:GpuDownshiftSteps
    gpuUtilDownshiftCount = [int]$script:GpuDownshiftCount
        thermalEncodePauseCount = $script:ThermalEncodePauseCount
        thermalEncodeAbortCount = $script:ThermalEncodeAbortCount
        resumeFingerprint = $ResumeFingerprint
        stallTimeoutSeconds = $StallTimeoutSeconds
        verifyTimeoutSeconds = $VerifyTimeoutSeconds
        probeTimeoutSeconds = $ProbeTimeoutSeconds
        filesFound = $files.Count
        success = $success
        failed = $failed
        skipped = $skipped
        allInputBytes = $sourceBytesAll
        successfulSourceBytes = $successfulSourceBytes
        outputTotalBytes = $outputBytesAll
        verifiedFileCount = $verifiedRows.Count
        manifestMatchedFileCount = $verifiedRows.Count
        fullDecodeVerifiedFileCount = $fullDecodeVerifiedRows.Count
        structureOnlyFileCount = $structureOnlyRows.Count
        unverifiedFileCount = $unverifiedRows.Count
        validationBreakdown = [ordered]@{
            fullDecode = $fullDecodeVerifiedRows.Count
            structureOnly = $structureOnlyRows.Count
            unknown = $unknownValidationRows.Count
        }
        verifiedSourceBytes = $verifiedSourceBytes
        verifiedOutputBytes = $verifiedOutputBytes
        verifiedSourceMB = [math]::Round($verifiedSourceBytes / 1MB,2)
        verifiedOutputMB = [math]::Round($verifiedOutputBytes / 1MB,2)
        verifiedReductionPercent = $verifiedReductionPercent
        largerOutputCount = @($successfulRows | Where-Object { $_.LargerThanSource }).Count
        thumbnailCreated = $thumbnailCreatedRows.Count
        thumbnailReused = $thumbnailReusedRows.Count
        thumbnailFailed = $thumbnailFailed
        thumbnailMissing = $thumbnailMissing
        # Low-gain skips are protective, not failures: the source is untouched and nothing is wrong.
        # They are counted separately so "why did 40 files not shrink?" has an answer in the summary.
        lowGainSkipCount = @($script:Rows | Where-Object { $_.Status -in @("SKIPPED_NOT_SMALLER","SKIPPED_ESTIMATED_LOW_GAIN") }).Count
        # V3.29.25：显式 -Encoder amf-hevc 遇 10-bit 源会整片 SKIPPED_AMF_10BIT（保护性跳过，不是失败），
        # 以前这个数只散在 WARN 里，整批 10-bit 一张片没出时汇总上看不出来。单列出来。
        amf10BitSkipCount = @($script:Rows | Where-Object { $_.Status -eq "SKIPPED_AMF_10BIT" }).Count
        minGainPercent = $MinGainPercent
        resolutionBreakdown = $resolutionSummary
        sourceTotalMB = [math]::Round($sourceBytesAll / 1MB,2)
        successfulSourceMB = [math]::Round($successfulSourceBytes / 1MB,2)
        outputTotalMB = [math]::Round($outputBytesAll / 1MB,2)
        reductionPercentSuccessfulOnly = if ($successfulSourceBytes -gt 0) { [math]::Round((1 - ($outputBytesAll / $successfulSourceBytes))*100,2) } else { 0 }
        totalEncodeSeconds = [math]::Round($totalEncodeSeconds,2)
        report = $script:CsvFile
        log = $script:LogFile
        events = $script:EventsFile
    }
    $summary | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $script:SummaryFile -Encoding UTF8
    $script:SummaryWritten = $true
    if ($summary.amf10BitSkipCount -gt 0) {
        Write-Log ("本批有 {0} 个 10-bit 源在 AMF 下保护性跳过（未产出）：显式 -Encoder amf-hevc 不处理 10-bit，改用默认 auto / x265 才会走 Main10" -f $summary.amf10BitSkipCount) "WARN" "batch-amf-10bit-skips" @{ count = $summary.amf10BitSkipCount }
    }
    $verifiedSavingsBytes = Get-VerifiedSavings -SourceBytes $verifiedSourceBytes -OutputBytes $verifiedOutputBytes
    Write-Log ("本批净值：源 {0} → 已验证产物 {1}，减少 {2}（{3:N2}%）| 耗时 {4} | 平均 {5:N2} 倍速" -f (Format-ByteSize $verifiedSourceBytes),(Format-ByteSize $verifiedOutputBytes),(Format-ByteSize $verifiedSavingsBytes),$verifiedReductionPercent,(Format-Clock $batchElapsed.TotalSeconds),$(if ($batchElapsed.TotalSeconds -gt 0) { [double](Get-SafeSum -Items $verifiedRows -Property "DurationSeconds") / $batchElapsed.TotalSeconds } else { 0 })) "INFO" "batch-net" @{ verifiedSourceBytes=$verifiedSourceBytes; verifiedOutputBytes=$verifiedOutputBytes; savedBytes=$verifiedSavingsBytes; verifiedReductionPercent=$verifiedReductionPercent; elapsedSeconds=[math]::Round($batchElapsed.TotalSeconds,1) } -Key -Tone ok
    Write-Log "批次结束 | 发现=$($files.Count) 成功=$success 失败=$failed 跳过=$skipped | 新编码输出=$(Format-ByteSize $outputBytesAll) | 已验证输出=$(Format-ByteSize $verifiedOutputBytes) | 已验证压缩率=$verifiedReductionPercent% | 完整解码验证=$($fullDecodeVerifiedRows.Count)/$($verifiedRows.Count)（仅结构 $($structureOnlyRows.Count)，等级未知 $($unknownValidationRows.Count)） | 报告=$script:CsvFile" "INFO" "batch-finish" @{ filesFound=$files.Count; success=$success; failed=$failed; skipped=$skipped; encodedOutputBytes=$outputBytesAll; verifiedOutputBytes=$verifiedOutputBytes; verifiedSourceBytes=$verifiedSourceBytes; verifiedFileCount=$verifiedRows.Count; fullDecodeVerifiedFileCount=$fullDecodeVerifiedRows.Count; structureOnlyFileCount=$structureOnlyRows.Count; unknownValidationFileCount=$unknownValidationRows.Count; summary=$script:SummaryFile; report=$script:CsvFile } -Key -Tone batch
} finally {
    # Single restore point: normal end, empty input, collision pre-check, Ctrl+C and terminating
    # errors all pass through here. Exit-KeepAwake is idempotent, so nothing double-restores.
    Exit-KeepAwake $script:KeepAwake
    if (-not $script:SummaryWritten) {
        # Reached only when the loop was interrupted (Ctrl+C) or a terminating error escaped it.
        # Counts are recomputed from the rows already collected instead of reusing the normal path:
        # those variables may not exist yet, and strict mode would turn this cleanup into a new error.
        $abortedTotal = 0; $abortedSuccess = 0; $abortedFailed = 0; $abortedSkipped = 0; $abortedInterrupted = 0
        foreach ($row in $script:Rows) {
            $abortedTotal++
            $rowStatus = [string]$row.Status
            if ($rowStatus -eq "SUCCESS") { $abortedSuccess++ }
            elseif ($rowStatus -eq "ABORTED") { $abortedInterrupted++ }
            elseif ($rowStatus -like "SKIPPED*" -and $rowStatus -notin @("SKIPPED_INVALID_EXISTING","SKIPPED_STALE_EXISTING","SKIPPED_UNTRACKED_EXISTING")) { $abortedSkipped++ }
            else { $abortedFailed++ }
        }
        $abortedSummary = [ordered]@{
            runId = $script:RunId
            startedAt = $script:RunStarted.ToString("o")
            finishedAt = (Get-Date).ToString("o")
            elapsedSeconds = [math]::Round(((Get-Date) - $script:RunStarted).TotalSeconds,2)
            input = $resolvedInput
            output = $script:OutputRoot
            profile = $Profile
            encoder = $Encoder
            crf = $CRF
            aborted = $true
            rowsWritten = $abortedTotal
            success = $abortedSuccess
            failed = $abortedFailed
            skipped = $abortedSkipped
            interrupted = $abortedInterrupted
            report = $script:CsvFile
            log = $script:LogFile
            events = $script:EventsFile
        }
        $abortedSummary | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $script:SummaryFile -Encoding UTF8
        $global:FFmpegBatchExitCode = 1
        Write-Log "批次被中断 | 已写入 $abortedTotal 行（成功=$abortedSuccess 失败=$abortedFailed 跳过=$abortedSkipped 中断=$abortedInterrupted）| 汇总已按 aborted 落盘：$script:SummaryFile" "WARN" "batch-aborted" @{ rowsWritten=$abortedTotal; success=$abortedSuccess; failed=$abortedFailed; skipped=$abortedSkipped; interrupted=$abortedInterrupted; summary=$script:SummaryFile }
    }
}

Write-Host ""
Write-Log "产物与报告 | 日志=$script:LogFile | 事件=$script:EventsFile | CSV=$script:CsvFile | 汇总=$script:SummaryFile | FFmpeg 日志=$script:FfmpegLogDir" "INFO" "batch-artifacts" @{ log=$script:LogFile; events=$script:EventsFile; report=$script:CsvFile; summary=$script:SummaryFile; ffmpegLogs=$script:FfmpegLogDir } -Key -Tone note
if ($script:QueueCancelRequested) {
    # Queue cancel is neither success nor failure: every file that ran was published or dropped
    # whole, so the next run simply continues from the next file. Exit 90 tells the queue that.
    Write-Log "批次按队列请求取消 | 已写入 $($script:Rows.Count) 行 | 汇总=$script:SummaryFile" "WARN" "batch-cancelled" @{ rowsWritten=$script:Rows.Count; summary=$script:SummaryFile } -Key -Tone warn
    if ($script:QueueActive) { Write-QueueProgress -Stage "cancelled" -Percent 100 }
    Write-QueueResult -ExitCode 90 -Status "cancelled" -Output $script:OutputRoot -ManifestPath $script:CsvFile -Files (Get-QueueFileResults)
    $global:FFmpegBatchExitCode = 90
    exit 90
}
$global:FFmpegBatchExitCode = if ($failed -gt 0 -or $script:ThermalHalted) { 1 } else { 0 }
if ($script:ThermalHalted) {
    # Not the same as a failure: every file that ran finished cleanly. But the batch is incomplete,
    # so the wrapper must not report success and schedule the next job as if nothing happened.
    Write-Log "批次因温度保护提前结束（暂停 $($script:ThermalPauseCount) 次）；已完成的文件均已落盘并写入清单，剩余文件下次续跑" "WARN" "batch-thermal-halted" @{ pauseCount=$script:ThermalPauseCount; thermalMaxC=$ThermalMaxC; report=$script:CsvFile }
}
if ($script:QueueActive) {
    # 批次级验证等级：有一行 FULL_DECODE 成功才算；全跳过 / 仅结构校验时为空
    $script:QueueValidationLevel = if (@($script:Rows | Where-Object { $_.Status -eq "SUCCESS" -and $_.ValidationLevel -eq "FULL_DECODE" }).Count -gt 0) { "FULL_DECODE" } else { "" }
    Write-QueueProgress -Stage "completed" -Percent 100
    $queueStatus = if ($global:FFmpegBatchExitCode -eq 0) { "completed" } else { "failed" }
    Write-QueueResult -ExitCode $global:FFmpegBatchExitCode -Status $queueStatus -Output $script:OutputRoot -ManifestPath $script:CsvFile -ValidationLevel $script:QueueValidationLevel -Thumbnail @{ created=$thumbnailCreatedRows.Count; reused=$thumbnailReusedRows.Count; failed=$thumbnailFailed } -Files (Get-QueueFileResults)
}
if ($ExitWithCode) { exit $global:FFmpegBatchExitCode }
# The caller (Run-NightBatch, a future status UI) gets the numbers as data instead of reaching into
# $global:FFmpegBatchExitCode. `kind` marks the object so stray pipeline output cannot be mistaken
# for the batch result; the global is still set for old callers and for -ExitWithCode.
return [pscustomobject]@{
    kind = "batch-summary"
    runId = $script:RunId
    filesFound = $files.Count
    success = $success
    failed = $failed
    skipped = $skipped
    aborted = $false
    plan = [bool]$Plan
    thermalHalted = [bool]$script:ThermalHalted
    thermalPauseCount = [int]$script:ThermalPauseCount
    thermalWatchdog = [bool]$ThermalWatchdog
    thermalWatchdogPollSeconds = $ThermalWatchdogPollSeconds
    thermalWatchdogMaxPauseSeconds = $ThermalWatchdogMaxPauseSeconds
    gpuUtilObserve = [bool]$GpuUtilObserve
    gpuUtilWatchdog = [bool]$GpuUtilWatchdog
    gpuUtilMaxPercent = $GpuUtilMaxPercent
    gpuUtilPollSeconds = $GpuUtilPollSeconds
    gpuUtilHighCount = [int]$script:GpuUtilHighCount
    gpuUtilPauseCount = [int]$script:GpuUtilPauseCount
    gpuUtilSampleCount = [int]$script:GpuUtilSampleCount
    gpuUtilDownshift = [bool]$GpuUtilDownshift
    gpuUtilDownshiftSteps = [int]$script:GpuDownshiftSteps
    gpuUtilDownshiftCount = [int]$script:GpuDownshiftCount
    thermalEncodePauseCount = [int]$script:ThermalEncodePauseCount
    thermalEncodeAbortCount = [int]$script:ThermalEncodeAbortCount
    exitCode = $global:FFmpegBatchExitCode
    summaryFile = $script:SummaryFile
    report = $script:CsvFile
    log = $script:LogFile
    events = $script:EventsFile
    output = $script:OutputRoot
}




