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
    # kept its size and mtime (copy, sync, backup restore, bulk rewrite) is still caught; "sample"
    # (V3.29.147) compares a sampled content hash (head/middle/tail 1 MiB windows) instead of the
    # whole file - cheap on slow archive disks, blind outside those windows; "metadata" trusts
    # size + mtime only and is meant for batches whose sources cannot change underneath the
    # archive. The mode in force is written to the manifest and reported in the CSV and summary.
    [ValidateSet("metadata","sample","hash")][string]$ResumeFingerprint = "hash",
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
    # historical behaviour. Slice threading does not change the pixels, so these are NOT part of
    # encoderParamHash: adding a cap must not re-encode an already verified archive.
    # V3.29.130：-1 自动不再是"各自半核"（16 核上解码 8 + 滤镜 8，再加 x265 pools 8 = 24 项上限 > 16 核），
    # 改为由同一张预算表推导：解码 + 滤镜 ≤ 核数 - X265Pools - 1（下限 4、上限 16），见 Get-VideoThreadBudgetPlan。
    [ValidateRange(-1,64)][int]$DecoderThreads = -1,   # -1=自动(预算推导) 0=交给 ffmpeg 默认 >0=固定
    [ValidateRange(-1,64)][int]$FilterThreads = -1,    # 同上
    # V3.29.130：完整解码验证的线程上限。验证在编码进程退出之后才跑（与编码阶段互斥，不占编码期预算），
    # 但 FFmpeg 解码线程默认 = 逻辑核数，长片/4K 验证会再出现一次满核峰值。同口径：-1=自动（核数 1/4，
    # 落在 2..4），0=交给 ffmpeg 默认（全部核），>0=固定。只约束解码器，不改像素，不进 encoderParamHash。
    [ValidateRange(-1,64)][int]$VerifyThreads = -1,
    # V3.29.134：编码/校验重叠流水线（可选，默认关闭）。开启后，实际编码器为 amf-hevc、启用完整
    # 解码校验且还有下一个文件时，本文件编码结束后立即在后台 runspace 启动校验，主线程继续编码下一个
    # 文件；单待校验槽位：下一个文件编码结束后先 join 并发布上一个文件，再启动自己的校验。
    # x265/CPU、auto 回退 x265、-NoDecodeVerify、最后一个文件仍走同步校验；不改变输出与清单。
    [switch]$OverlapVerify,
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

# 视频引擎内部职责模块（V3.29.124 Phase 1）：函数实现按职责拆到 lib\video\*.ps1，由入口脚本在顶层点源。
# 外部 CLI / 参数 / 输出 / 清单 / 事件与拆分前保持一致；故障排查时按职责去对应模块找实现。
$videoModuleDir = Join-Path $PSScriptRoot "lib\video"
if (-not (Test-Path -LiteralPath $videoModuleDir -PathType Container)) { throw "缺少视频模块目录：$videoModuleDir" }
foreach ($videoModuleFile in @(Get-ChildItem -LiteralPath $videoModuleDir -Filter "*.ps1" -File | Sort-Object Name)) {
    . $videoModuleFile.FullName
}

# Native FFmpeg/FFprobe diagnostics are UTF-8; decode them as UTF-8 so Chinese paths and
# encoder messages are not garbled in redirected stderr/log files on Chinese Windows.
try { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) } catch {}
# Color is a console affordance, never part of the record: the log file and every JSONL event keep
# plain text, so grep/Search-Logs and the contract tests stay unaffected. A scheduled task or
# `> out.txt` gets plain text too, because redirecting is exactly when escape codes become noise.
$script:SuppressLogConsole = $false
$script:OverlapVerifyRequested = [bool]$OverlapVerify
$script:PendingOverlap = $null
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
# 线程默认值（V3.25.14 自动半核 / V3.29.130 预算推导）：-1 = 自动，0 = 不传、让 ffmpeg 自选（等于全部核），>0 = 固定值。
# 默认走自动而不是"全部核"：解码与滤镜是 CPU 侧最吃满的两段，和独显满载叠在一起会把长批次推到高温保护之外
# （本机实测高负载长跑会掉电）。此前 Decoder/Filter 各自取半核，16 逻辑核上各得 8，分项上限合计 8+8+8(pools)=24；
# 现在两者由 Get-VideoThreadBudgetPlan 从同一份预算推导（只改默认推导，不进 encoderParamHash，存量归档不受影响）。
# 显式传 -DecoderThreads / -FilterThreads 原样生效（0 仍是"交回 ffmpeg 全核"的逃生口）。
$script:DecoderThreadsAuto = $false
$script:FilterThreadsAuto = $false
$script:VerifyThreadsAuto = $false
$script:ThreadBudgetPlan = $null
if ($DecoderThreads -eq -1 -or $FilterThreads -eq -1) {
    $threadBudgetPlan = Get-VideoThreadBudgetPlan -LogicalCores ([Environment]::ProcessorCount) -EncoderPoolThreads $X265Pools
    $script:ThreadBudgetPlan = $threadBudgetPlan
    if ($DecoderThreads -eq -1) { $script:DecoderThreadsAuto = $true; $DecoderThreads = [int]$threadBudgetPlan.DecoderThreads }
    if ($FilterThreads -eq -1) { $script:FilterThreadsAuto = $true; $FilterThreads = [int]$threadBudgetPlan.FilterThreads }
}
# 验证线程与编码阶段互斥，单独推导：逻辑核数的 1/4，落在 2..4（16 核 = 4，8 核 = 2，24 核以上 = 4）。
if ($VerifyThreads -eq -1) {
    $script:VerifyThreadsAuto = $true
    $VerifyThreads = [Math]::Max(2, [Math]::Min(4, [int][Math]::Ceiling([Environment]::ProcessorCount / 4.0)))
}

# 日志里要一眼看出"是自动推导出来的还是人手填的"，以及 0 表示交给 ffmpeg 而不是 0 个线程。
# V3.29.130（复核 P3-2）：只有一侧是自动时不能把整份预算推导值（d+f）当成实际值——未自动的那一侧可能是显式固定值
# 或 0（交 FFmpeg 全核）；此时只报预算 N 与本侧推导值，并注明另一侧是显式值。双侧都自动才写「预算N=d+f」。
$threadBudgetNote = if ($null -eq $script:ThreadBudgetPlan) { '' }
elseif ($script:DecoderThreadsAuto -and $script:FilterThreadsAuto) { "（自动:预算$($script:ThreadBudgetPlan.Budget)=$($script:ThreadBudgetPlan.DecoderThreads)+$($script:ThreadBudgetPlan.FilterThreads)）" }
elseif ($script:DecoderThreadsAuto) { "（自动:预算$($script:ThreadBudgetPlan.Budget)，仅解码=$($script:ThreadBudgetPlan.DecoderThreads)；滤镜为显式值）" }
else { "（自动:预算$($script:ThreadBudgetPlan.Budget)，仅滤镜=$($script:ThreadBudgetPlan.FilterThreads)；解码为显式值）" }
$threadText = @{
    Decoder = if ($DecoderThreads -gt 0) { "$DecoderThreads" + $(if ($script:DecoderThreadsAuto) { $threadBudgetNote } else { '' }) } else { 'ffmpeg 默认(全部核)' }
    Filter  = if ($FilterThreads -gt 0) { "$FilterThreads" + $(if ($script:FilterThreadsAuto) { $threadBudgetNote } else { '' }) } else { 'ffmpeg 默认(全部核)' }
    Verify  = if ($VerifyThreads -gt 0) { "$VerifyThreads" + $(if ($script:VerifyThreadsAuto) { '（自动:核数1/4）' } else { '' }) } else { 'ffmpeg 默认(全部核)' }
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
$script:VerifySecondsTotal = 0.0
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


# 日志目录降级的补记（V3.29.60）：分支发生在 Write-Log 定义之前，只能等这里再写。
if ($script:LogDirFallbackPending) {
    Write-Log "日志目录不可写，已退到临时目录：$($script:LogDirFallback.requested) → $($script:LogDirFallback.fallback)" "WARN" "log-dir-fallback" $script:LogDirFallback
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

























# 0 = 还没试过，1 = 可用，-1 = 编译失败（失败必须记住：否则每个文件、每次 Get-FileSha256 都会
# 重跑一遍 Add-Type，在"编译器被策略禁掉"的机器上等于每个文件多花一次全量编译的时间）。
$script:HashProviderState = 0




$script:SourceFingerprintCache = @{}
# V3.29.147：sample 口径的抽样指纹缓存（与全量哈希分开，值不可互换）。
$script:SampleFingerprintCache = @{}










# ---------------------------------------------------------------- V3.24.0 视频封面
# 一条封面就是 codec_type=video、disposition.attached_pic=1 的流，所以写入封面之后任何
# "取第一条视频流"都会取到 mjpeg。下面三个函数是唯一的取流入口：不允许任何模块自己再写
# Where-Object codec_type -eq "video" | Select-Object -First 1。


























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
Write-Log "本批任务：$resolvedInput → $($script:OutputRoot)（$modeText）| Profile=$Profile | $(if ($Plan) { "计划模式：只判定，不编码、不写产物" } else { "开始执行" })" "INFO" "batch-start" @{ input=$resolvedInput; output=$script:OutputRoot; recursive=[bool]$Recursive; progressEnabled=(-not $NoProgress); progressRefreshSeconds=$ProgressRefreshSeconds; stallTimeoutSeconds=$StallTimeoutSeconds; verifyTimeoutSeconds=$VerifyTimeoutSeconds; probeTimeoutSeconds=$ProbeTimeoutSeconds; verifyExistingDecode=[bool]$VerifyExistingDecode; ffmpeg=$script:FFmpeg; ffprobe=$script:FFprobe; ffmpegVersion=[string]$ffmpegVersion; maxHeight=$MaxHeight; maxShortEdge=$MaxShortEdge; x265Pools=$X265Pools; x265FrameThreads=$X265FrameThreads; decoderThreads=$DecoderThreads; filterThreads=$FilterThreads; verifyThreads=$VerifyThreads; outputMode=$OutputMode; amfRateControl=$AmfRateControl; amfQuality=$AmfQuality; amfQpI=$AmfQpI; amfQpP=$AmfQpP; interlacePolicy=$InterlacePolicy; estimateSampleSeconds=$EstimateSampleSeconds; skipIfEstimatedGainBelowThreshold=[bool]$SkipIfEstimatedGainBelowThreshold; includeHevcNamedSources=[bool]$IncludeHevcNamedSources; amfVbaq=[bool]$AmfVbaq; amfPreAnalysis=[bool]$AmfPreAnalysis; thermalMaxC=$ThermalMaxC; thermalResumeC=$ThermalResumeC; minGainPercent=$MinGainPercent; lowGainRetries=$LowGainRetries; coverPolicy=$CoverPolicy; resumeFingerprint=$ResumeFingerprint; plan=[bool]$Plan; logDirectory=$script:LogFile } -Key -Tone batch
Write-Log "编码策略：$policyText" "INFO" "batch-start-policy" @{ encoder=$Encoder; amfQuality=$AmfQuality; amfQpI=$AmfQpI; amfQpP=$AmfQpP; preset=$Preset; crf=$CRF } -Key -Tone decision
Write-Log "保护策略：$guardText" "INFO" "batch-start-guard" @{ minGainPercent=$MinGainPercent; lowGainRetries=$LowGainRetries; coverPolicy=$CoverPolicy; interlacePolicy=$InterlacePolicy; estimateSampleSeconds=$EstimateSampleSeconds; thermalMaxC=$ThermalMaxC; stallTimeoutSeconds=$StallTimeoutSeconds } -Key -Tone decision
if ($Plan -and $script:SourceOutputMode) {
    Write-Log "计划模式不写入源目录：计划报表与日志位于 $logDir" "INFO" "plan-log-location" @{ logDir=$logDir; inputRoot=$script:InputRoot } -Key -Tone note
}
Write-Log "批次开始 | 输入=$resolvedInput | 输出=$script:OutputRoot | OutputMode=$OutputMode | Profile=$Profile | Encoder=$Encoder | 速率控制=$(if ($Encoder -eq "auto") { "AUTO(8-bit SDR AMF / 10-bit x265)" } elseif ($Encoder -eq "amf-hevc") { "AMF $AmfRateControl" } else { "x265 CRF" }) | AMF速率控制=$(if ($Encoder -ne "x265") { "$AmfRateControl quality=$AmfQuality qp=$AmfQpI/$AmfQpP vbaq=$([int][bool]$AmfVbaq) pa=$([int][bool]$AmfPreAnalysis)" } else { "不适用" }) | Preset=$Preset | MaxHeight=$MaxHeight | MaxShortEdge=$MaxShortEdge | x265 pools=$X265Pools frameThreads=$X265FrameThreads | 解码线程=$($threadText.Decoder) 滤镜线程=$($threadText.Filter) 验证线程=$($threadText.Verify) | 隔行=$InterlacePolicy | 预估采样=${EstimateSampleSeconds}s | 温控=$(if ($ThermalMaxC -gt 0) { "阈值 $ThermalMaxC℃ / 回落 $(if ($ThermalResumeC -gt 0) { $ThermalResumeC } else { $ThermalMaxC - 8 })℃（$(if ($ThermalRequireSensor) { "无传感器即停" } else { "无传感器则仅告警" })）" } else { "关闭" }) | 编码中温控=$(if ($ThermalWatchdog) { "$ThermalWatchdogPollSeconds 秒采样 / 最长挂起 $ThermalWatchdogMaxPauseSeconds 秒" } else { "关闭" }) | 挂起看门狗=$(if ($StallTimeoutSeconds -gt 0) { "$StallTimeoutSeconds 秒" } else { "关闭" }) | 收益门槛=$(if ($MinGainPercent -gt 0) { "$MinGainPercent%" } else { "关闭" }) | 预估收益不足时跳过=$([bool]$SkipIfEstimatedGainBelowThreshold) | 解码验证超时=$(if ($VerifyTimeoutSeconds -eq -1) { "自动(按时长)" } elseif ($VerifyTimeoutSeconds -gt 0) { "$VerifyTimeoutSeconds 秒" } else { "关闭" }) | 探测超时=$(if ($ProbeTimeoutSeconds -gt 0) { "$ProbeTimeoutSeconds 秒" } else { "关闭" }) | $ffmpegVersion" "DEBUG" "batch-start-params" @{ input=$resolvedInput; output=$script:OutputRoot; recursive=[bool]$Recursive; progressEnabled=(-not $NoProgress); progressRefreshSeconds=$ProgressRefreshSeconds; stallTimeoutSeconds=$StallTimeoutSeconds; verifyTimeoutSeconds=$VerifyTimeoutSeconds; probeTimeoutSeconds=$ProbeTimeoutSeconds; verifyExistingDecode=[bool]$VerifyExistingDecode; ffmpeg=$script:FFmpeg; ffprobe=$script:FFprobe; ffmpegVersion=[string]$ffmpegVersion; maxHeight=$MaxHeight; maxShortEdge=$MaxShortEdge; x265Pools=$X265Pools; x265FrameThreads=$X265FrameThreads; decoderThreads=$DecoderThreads; filterThreads=$FilterThreads; verifyThreads=$VerifyThreads; outputMode=$OutputMode; amfRateControl=$AmfRateControl; amfQuality=$AmfQuality; amfQpI=$AmfQpI; amfQpP=$AmfQpP; interlacePolicy=$InterlacePolicy; estimateSampleSeconds=$EstimateSampleSeconds; skipIfEstimatedGainBelowThreshold=[bool]$SkipIfEstimatedGainBelowThreshold; includeHevcNamedSources=[bool]$IncludeHevcNamedSources; amfVbaq=[bool]$AmfVbaq; amfPreAnalysis=[bool]$AmfPreAnalysis; thermalMaxC=$ThermalMaxC; thermalResumeC=$ThermalResumeC; thermalWatchdog=[bool]$ThermalWatchdog; thermalWatchdogPollSeconds=$ThermalWatchdogPollSeconds; thermalWatchdogMaxPauseSeconds=$ThermalWatchdogMaxPauseSeconds; minGainPercent=$MinGainPercent; resumeFingerprint=$ResumeFingerprint; interlaceProbeSeconds=$InterlaceProbeSeconds; hardwareDecode=$HardwareDecode; hardwareScale=[bool]$HardwareScale }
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
        # 当前文件若提前返回（跳过/取消/非 AMF 回退等）而没有消费上一个待校验槽位，这里补收口。
        if ($null -ne $script:PendingOverlap -and [int]$script:PendingOverlap.Index -ne ($i + 1)) { Complete-PendingOverlap }
        $done = $i + 1
        if (-not $NoProgress) {
            Write-Progress -Id 2 -ParentId 1 -Activity "当前文件" -Completed -ErrorAction SilentlyContinue
            $displayFailed = @($script:Rows | Where-Object { $_.Status -in @("FAILED","SKIPPED_INVALID_EXISTING","SKIPPED_STALE_EXISTING","SKIPPED_UNTRACKED_EXISTING") }).Count
            $displaySkipped = @($script:Rows | Where-Object { $_.Status -like "SKIPPED*" -and $_.Status -notin @("SKIPPED_INVALID_EXISTING","SKIPPED_STALE_EXISTING","SKIPPED_UNTRACKED_EXISTING") }).Count
            Write-Progress -Id 1 -Activity "FFmpeg 批量压制" -Status ("已处理 {0}/{1} | 成功 {2} | 失败/需处理 {3} | 跳过 {4}" -f $done,$files.Count,@($script:Rows | Where-Object Status -eq "SUCCESS").Count,$displayFailed,$displaySkipped) -PercentComplete (($done / [double]$files.Count) * 100)
        }
    }
    # 最后一个已编码文件的待校验槽位（若存在）在汇总前收口；非重叠运行此处是空操作。
    if ($null -ne $script:PendingOverlap) { Complete-PendingOverlap }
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
    $totalVerifySeconds = [double]$script:VerifySecondsTotal
    $verifySharePercent = if (($totalEncodeSeconds + $totalVerifySeconds) -gt 0) { [math]::Round(($totalVerifySeconds / ($totalEncodeSeconds + $totalVerifySeconds)) * 100, 1) } else { 0.0 }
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
        verifyThreads = $VerifyThreads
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
        totalVerifySeconds = [math]::Round($totalVerifySeconds,2)
        verifySharePercent = $verifySharePercent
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
    Write-Log "批次结束 | 发现=$($files.Count) 成功=$success 失败=$failed 跳过=$skipped | 新编码输出=$(Format-ByteSize $outputBytesAll) | 已验证输出=$(Format-ByteSize $verifiedOutputBytes) | 已验证压缩率=$verifiedReductionPercent% | 完整解码验证=$($fullDecodeVerifiedRows.Count)/$($verifiedRows.Count)（仅结构 $($structureOnlyRows.Count)，等级未知 $($unknownValidationRows.Count)） | 报告=$script:CsvFile" "INFO" "batch-finish" @{ filesFound=$files.Count; success=$success; failed=$failed; skipped=$skipped; encodedOutputBytes=$outputBytesAll; verifiedOutputBytes=$verifiedOutputBytes; verifiedSourceBytes=$verifiedSourceBytes; verifiedFileCount=$verifiedRows.Count; fullDecodeVerifiedFileCount=$fullDecodeVerifiedRows.Count; structureOnlyFileCount=$structureOnlyRows.Count; unknownValidationFileCount=$unknownValidationRows.Count; totalVerifySeconds=$summary.totalVerifySeconds; verifySharePercent=$summary.verifySharePercent; summary=$script:SummaryFile; report=$script:CsvFile } -Key -Tone batch
} finally {
    # Single restore point: normal end, empty input, collision pre-check, Ctrl+C and terminating
    # errors all pass through here. Exit-KeepAwake is idempotent, so nothing double-restores.
    Exit-KeepAwake $script:KeepAwake
    # V3.29.141：Ctrl+C / 终止错误落在下一个文件编码期间时，上一个文件的待校验槽位还没 join/发布。
    # 必须在重算 aborted summary 之前停掉后台校验、补一行 ABORTED 并清掉临时产物/读锁/互斥量。
    if ($null -ne $script:PendingOverlap) { Stop-PendingOverlap }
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




