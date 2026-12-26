#Requires -Version 7.0
# Windows PowerShell 5.1 is not supported (same reason as Compress-Video.ps1: native stderr
# redirection under $ErrorActionPreference='Stop' is fatal on 5.1). See docs/REVIEW-HISTORY.md V3.8.3.

<#
.SYNOPSIS
    图片批量压缩（Phase 2：单图 / 单目录 / 多目录 + 清单 / 五态续跑 / 完整解码 / CSV / 汇总）。

.DESCRIPTION
    与 Compress-Video.ps1 是两条独立流水线：共享日志与状态命名等约定，不共享编码逻辑。
    本文件是 Phase 2 的实现（见 docs/IMAGE-COMPRESSION-PROJECT-PLAN.md §13）：
    参数校验 → 扫描 → 输出映射 → 全批次碰撞预检 → 格式/动画拒绝 → 续跑五态判定
    → 多段 vips 调用 → 结构校验 → 完整解码（--vips-fatal）→ 发布 → 清单 → CSV/汇总。

    续跑靠 <输出>.image-batch.json：源尺寸/mtime/SHA-256 + 策略签名 + 产物结构。
    没有清单 = SKIPPED_UNTRACKED_EXISTING，清单不匹配 = STALE，产物不通过 = INVALID，
    只有全部吻合才 SKIPPED_EXISTS（复用）。-Overwrite 无条件重压。

    Phase 3+ 才做：Search-Logs 的 -MediaType 扩展、Test-Media-Contract、进程级并发。

    引擎契约（Phase 0 实测，见 docs/IMAGE-FORMAT-POLICY.md）：
      - jpegsave 对四通道输入静默丢 alpha → 目标为 JPEG 且有 alpha 时必须先 flatten；
      - APNG 在 libvips 里不可见（n-pages 缺失、转存丢帧）→ 自己扫 acTL；
      - --vips-fatal 的失败退出码是 0xC0000409，不是 1 → 只判"非 0"；
      - vips copy 不接受 --keep，保存器选项走 --option 形式或输出名后缀。

.PARAMETER InputPath
    一个或多个输入：文件或目录。多输入时输出按 <OutputPath>\<根标签>\<相对路径> 镜像。

.PARAMETER OutputPath
    输出根目录。省略时为输入根的兄弟目录 encoded-images。

.PARAMETER Profile
    photo（有损，适合照片）或 graphics（PNG/WebP 无损、JPEG 直通）。

.PARAMETER TargetFormat
    Source 保持源格式；JPEG/PNG/WebP 显式转换（转换豁免"不变大才发布"的体积门槛）。

.PARAMETER Quality
    覆盖 profile 里的质量参数（JPEG/WebP 的 Q，0=用 profile 默认）。

.PARAMETER MaxLongEdge
    长边上限像素；0=不缩放。只缩不放。

.PARAMETER MinGainPercent
    同格式重压缩的最小收益门槛（百分比），默认 3，0=只要变小就发布（旧行为）。收益按
    (源字节 - 产物字节) / 源字节 计算，达不到门槛就判 SKIPPED_NOT_SMALLER 不发布：
    用一次有损重编码换 0.5% 的体积是无意义的账，还平白掉一代画质。
    只约束同格式重压缩；显式换格式（-TargetFormat）不受此限。

.PARAMETER AlphaBackground
    目标为 JPEG 时合成透明区用的底色，形如 "255 255 255"。源含 alpha 且转 JPEG 时必须显式给出。

.PARAMETER InputName
    多输入时的根标签，顺序与 InputPath 对应；省略则取目录叶名/文件基名。

.PARAMETER NoDecodeVerify
    跳过发布前的完整解码（vips --vips-fatal avg）。产物只做结构验证，清单记 STRUCTURE_ONLY；
    续跑不会把它当成"完整解码通过"。

.PARAMETER RequireCompleteFile
    结构性完整性检查：编码前先看源文件尾部该有的结束标记（JPEG 的 FF D9、PNG 的 IEND+固定 CRC、
    WebP 的 RIFF 声明长度），缺失即判 FAILED、不产出。源文件尾部读不动（权限、坏扇区、网络共享
    掉线）同样判 FAILED——门禁打开时不产出不可信的源，而不是静默放过。默认关闭以保持历史行为——
    libvips 会把截断的 JPEG 容错解码（缺的区域补灰）并顺利通过完整解码验证，归档里就会出现
    "能读但下半截是灰的"图。做归档时建议打开。TIFF/BMP/AVIF 没有统一的尾部结束标记，不在检查范围内。

.PARAMETER VerifyExistingDecode
    对本次续跑复用的每个既有产物强制重做一次完整解码（即使清单里已经记过 FULL_DECODE）。
    解码失败判 SKIPPED_INVALID_EXISTING 并计入需关注项；通过则刷新清单里的验证等级与时间戳。
    用途：对归档做定期体检，能发现"字节数没变但内容被就地改坏"的产物。

.PARAMETER MaxWorkers
    同时处理文件的 worker 进程数。默认 1（串行）。大于 1 时启动独立的 pwsh 子进程，每个子进程
    一次只处理一个文件、只开 1 个 libvips 线程，并把进程优先级降到 BelowNormal。

    取值会被三层限制削下来，任何一层生效都会在日志里记一条事件：
      1. CPU：不超过 min(8, 逻辑核数 - 1)，给系统和父进程留余量；
      2. 内存：按本批最大一张图的像素数估算单 worker 峰值（约 2 倍像素字节，V3.29.135 实测校准），只允许用掉
         空闲物理内存的 45%；
      3. 文件数：不超过本批真正要处理的文件数。

    这不是"越多越快"的开关：图片压缩是 CPU + 磁盘密集，实测 4 进程 2.8x，再往上收益递减
    而峰值内存线性增长。想压满机器前先看日志里的 workers-* 事件。

.EXAMPLE
    .\Compress-Image.ps1 -InputPath "D:\photos\2026" -OutputPath "D:\photos-encoded" -Profile photo

.EXAMPLE
    .\Compress-Image.ps1 -InputPath "D:\a","D:\b" -OutputPath "D:\out" -TargetFormat WebP -WhatIf
#>

[CmdletBinding()]
param(
    # -InputPath 与 -InputListPath 必须且只能给一个（worker 模式例外：worker 只读父进程的作业清单）。
    [Parameter(Mandatory=$false)][string[]]$InputPath = @(),
    # V3.25.1：列表输入。UTF-8 文本，一行一个文件；整批当作一个输入根，产物按相对根的路径镜像。
    # 与 -InputPath 互斥。队列用它把一批散落图片合成一次调用（不再是每图一个根/一层目录）。
    [string]$InputListPath = "",
    # V3.25.1：显式镜像根，只在 -InputListPath 下生效（队列固定批次根，避免分块改变产物路径）。
    [string]$MirrorRoot = "",
    [string]$OutputPath = "",
    # external（默认）= 集中输出目录，行为与 V3.22.1 完全一致；source = 产物落在各源文件父目录，
    # 命名 <base>.optimized.<target-ext>（PRD-V3.23.0 §5.2）。source 与 -OutputPath 互斥。
    [ValidateSet("external","source")][string]$OutputMode = "external",
    [ValidateSet("photo","graphics")][string]$Profile = "photo",
    [ValidateSet("Source","JPEG","PNG","WebP")][string]$TargetFormat = "Source",
    [ValidateRange(0,100)][int]$Quality = 0,
    [ValidateRange(0,10000)][int]$MaxLongEdge = 0,
    [ValidateRange(0,100)][int]$MinGainPercent = 3,
    [string]$AlphaBackground = "",
    [string[]]$InputName = @(),
    [switch]$Recursive,
    [switch]$Overwrite,
    # V3.29.20：源文件旁模式下，没有本工具清单的同名图片即使给了 -Overwrite 也不覆盖；
    # 只有这个开关显式放行（与视频/音频同一规则）。
    [switch]$ReplaceUntracked,
    [switch]$KeepFailedTemp,
    [switch]$WhatIf,
    [switch]$NoDecodeVerify,
    [switch]$VerifyExistingDecode,
    [switch]$RequireCompleteFile,
    # 续跑指纹：hash = 每次续跑都重算 SHA-256（大小与 mtime 相同也要比）；sample（V3.29.147）= 比头/中/尾
    # 各 1 MiB 的抽样内容指纹（慢盘/大图省掉整文件读，窗口外改写抓不到）；metadata = 只信 size+mtime，
    # 仅在 mtime 变了时才用哈希区分"被 touch"与"内容改了"。模式写进清单、CSV 与 summary。
    [ValidateSet("metadata","sample","hash")][string]$ResumeFingerprint = "hash",
    [ValidateRange(1,16)][int]$MaxWorkers = 1,
    [string]$VipsPath = "",
    [ValidateRange(1,1800)][int]$FileTimeoutSeconds = 600,
    [switch]$ExitWithCode,
    # 队列机器接口（V3.23.0）：-QueueJobId 为空 = 普通 CLI 调用，四个参数全部不生效。
    # 激活后按 JSONL 追加进度、原子写出结果、轮询取消文件；取消以退出码 90 结束。
    [string]$QueueJobId = "",
    [string]$QueueProgressPath = "",
    [string]$QueueResultPath = "",
    [string]$CancelFilePath = "",
    # 内部参数：-MaxWorkers > 1 时父进程用它们拉起子进程，不供手工调用。
    [string]$WorkerJobsFile = "",
    [ValidateRange(0,63)][int]$WorkerIndex = -1,
    [ValidateRange(0,64)][int]$WorkerCount = 0,
    [string]$WorkerResultFile = "",
    [string]$RunIdOverride = "",
    [ValidateRange(0,2147483647)][int]$WorkerParentPid = 0,
    # V3.25.15：日志/CSV/summary 默认不再写进输出根，产物目录只剩图片。
    # 空 = 默认目录（%LOCALAPPDATA%\FFmpegBatchEncoder\logs\image\<runId>）；显式指定则原样使用。
    [string]$LogDirectory = "",
    # V3.29.20：清单集中存放（与视频/音频同名同义），只影响清单落点，产物/临时文件/日志不变。
    [string]$ManifestDirectory = ""
)


Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
# 公共函数（路径 / 取值 / 格式化 / 队列小工具）只在 lib\Fbe.Common.ps1 定义一份，三个引擎点源同一份。
$commonLib = Join-Path $PSScriptRoot "lib\Fbe.Common.ps1"
if (-not (Test-Path -LiteralPath $commonLib -PathType Leaf)) { throw "缺少公共库：$commonLib" }
. $commonLib

# 图片引擎 内部职责模块（V3.29.125 Phase 1）：函数实现按职责拆到 lib\image\*.ps1，由入口脚本在顶层点源。
# 外部 CLI / 参数 / 输出 / 清单 / 事件与拆分前保持一致；故障排查时按职责去对应模块找实现。
$lib_imageDir = Join-Path $PSScriptRoot "lib\image"
if (-not (Test-Path -LiteralPath $lib_imageDir -PathType Container)) { throw "缺少模块目录：$lib_imageDir" }
foreach ($lib_imageFile in @(Get-ChildItem -LiteralPath $lib_imageDir -Filter "*.ps1" -File | Sort-Object Name)) {
    . $lib_imageFile.FullName
}

try { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) } catch {}

# Bump when the pixel/quality decisions change. Phase 2 writes this into the manifest so policy
# changes invalidate only outputs built under the older policy (see plan §8.1).
$script:ImagePolicyVersion = "1"
$script:ManifestSchemaVersion = 1
$script:StatusChoices = @(
    "SUCCESS",
    "SKIPPED_EXISTS",
    "SKIPPED_UNTRACKED_EXISTING",
    "SKIPPED_STALE_EXISTING",
    "SKIPPED_INVALID_EXISTING",
    "SKIPPED_LOCKED",
    "SKIPPED_UNSUPPORTED_FORMAT",
    "SKIPPED_ANIMATED_OR_MULTIPAGE",
    "SKIPPED_FORMAT_MISMATCH",
    "SKIPPED_POLICY_PASSTHROUGH",
    "SKIPPED_NOT_SMALLER",
    "FAILED"
)
# 这些状态需要人工处理，批次退出码为 1；其余跳过属于"明确的跳过"（0）。
$script:NeedsAttentionStatuses = @(
    "FAILED",
    "SKIPPED_UNTRACKED_EXISTING",
    "SKIPPED_STALE_EXISTING",
    "SKIPPED_INVALID_EXISTING"
)

# Extensions we will look at. Everything here that we cannot handle gets an explicit
# SKIPPED_* status instead of being silently ignored: "not listed" and "not supported" are
# different answers for a user auditing an archive.
$script:ImageExtensions = @(
    ".jpg",".jpeg",".jpe",".jfif",".png",".webp",".gif",".tif",".tiff",
    ".bmp",".heic",".heif",".avif",".jxl",".tga",".psd",".svg",".pdf",".dng"
)
# TIFF / BMP / AVIF 是 Phase 5 落地的输入格式：只作为"源"支持，输出仍是 JPEG/PNG/WebP 三选一。
# HEIC（HEVC 编码）不在其中：本机 libheif 没有 HEVC 解码插件（libde265），读不出像素。
$script:SupportedSourceFormats = @("JPEG","PNG","WebP","TIFF","BMP","AVIF")

# 有可靠魔数、且我们确实会处理的格式：这些扩展名读不出魔数只能是文件坏了。
# 其余扩展名（tga/psd/svg/dng…）本来就不支持，读不出魔数不能报"可能已损坏"。
$script:SignatureCheckedExtensions = @(
    ".jpg",".jpeg",".jpe",".jfif",".png",".webp",".gif",".tif",".tiff",
    ".bmp",".heic",".heif",".avif",".jxl",".pdf"
)

# 首版明确不支持、且没有"多帧"概念的容器：直接判 SKIPPED_UNSUPPORTED_FORMAT，
# 不送进 libvips（PDF 会去调 ghostscript、DNG 会去调 dcraw，失败信息对用户没有意义）。
$script:DefinitelyUnsupportedFormats = @("HEIC","ISOBMFF","JXL","PDF","PSD","SVG","TGA")
# RAW 家族与 TIFF 共魔数，靠扩展名提前挡掉，避免 dcraw 的加载器差异进入判定。
$script:UnsupportedRawExtensions = @(".dng",".cr2",".cr3",".nef",".arw",".raf",".orf",".rw2",".pef",".srw")

# 资源估算系数（复审 E-127：4 个魔法数字以前散在三个函数体里，调一个得全文搜）。
# 全是"偏保守的经验值"，集中在此，改的时候只改这里：
$script:PeakBytesPerSampleFactor = 2      # 单 worker 峰值 ≈ 像素 × 通道 × 样本字节 × 本系数（V3.29.135 实测校准：最坏路径约 1.1×原始栅格，取 2 倍留余量）
$script:PeakProcessOverheadBytes = 96MB   # 外加一档进程自身开销（运行时 + vips 结构）
$script:PeakFloorBytes = 512MB            # 算不出峰值时的兜底，也是输出卷预检的最低要求
$script:DiskHeadroomRatio = 0.45          # 并发只允许吃掉空闲内存的这个比例
$script:OutputBytesRatio = 0.6            # 输出卷预检按源的 60% 估产物大小



# ---------------------------------------------------------------------------
# 引擎发现：显式 -VipsPath → VIPS_HOME → PATH。两个工具必须同目录。
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# 参数校验（在扫描之前失败，避免跑到一半才发现策略不成立）
# ---------------------------------------------------------------------------
if ([string]::IsNullOrWhiteSpace($AlphaBackground)) {
    if ($TargetFormat -eq "JPEG") {
        throw "目标为 JPEG 时必须显式给出 -AlphaBackground（如 ""255 255 255""）：有透明区的源会被合成到这个底色上，默认白底/黑底属于隐性决策，工具不替用户决定。"
    }
} elseif ($AlphaBackground -notmatch '^\s*\d{1,3}\s+\d{1,3}\s+\d{1,3}\s*$') {
    throw "-AlphaBackground 需要三个 0-255 的整数，例如 ""255 255 255""（当前：$AlphaBackground）。"
} else {
    foreach ($component in ($AlphaBackground.Trim() -split '\s+')) {
        if ([int]$component -gt 255) { throw "-AlphaBackground 的分量必须 ≤255（当前：$AlphaBackground）。" }
    }
}

$script:Tools = Resolve-VipsTools $VipsPath
$script:Vips = $script:Tools.Vips
$script:VipsHeader = $script:Tools.Header
$script:VipsVersion = (@(& $script:Vips --version 2>&1) -join " ").Trim()
$script:HeaderVersion = (@(& $script:VipsHeader --version 2>&1) -join " ").Trim()
if (-not [string]::IsNullOrWhiteSpace($script:VipsVersion) -and $script:VipsVersion -ne $script:HeaderVersion) {
    throw "vips 与 vipsheader 版本不一致（$($script:VipsVersion) / $($script:HeaderVersion)），拒绝混用。"
}

# image-profiles.json 是唯一运行时真值（与视频侧 profiles.json 的"说明副本"性质不同）。
$script:ProfilesPath = Join-Path $PSScriptRoot "image-profiles.json"
if (-not (Test-Path -LiteralPath $script:ProfilesPath -PathType Leaf)) {
    throw "缺少 image-profiles.json（应与本脚本同目录）：$script:ProfilesPath"
}
$profileDocument = (Get-Content -LiteralPath $script:ProfilesPath -Raw -Encoding UTF8) | ConvertFrom-Json
$profileTable = Get-ObjectField $profileDocument "profiles" $null
if ($null -eq $profileTable) { throw "image-profiles.json 缺少 profiles 节点。" }
if ($null -eq $profileTable.PSObject.Properties[$Profile]) {
    throw "image-profiles.json 里没有 profile '$Profile'；现有：$((@($profileTable.PSObject.Properties.Name)) -join ', ')"
}
$script:ActiveProfile = $profileTable.$Profile
$documentPolicy = [string](Get-ObjectField $profileDocument "policyVersion" "")
if (-not [string]::IsNullOrWhiteSpace($documentPolicy)) { $script:ImagePolicyVersion = $documentPolicy }

# ---------------------------------------------------------------------------
# worker 模式：-MaxWorkers > 1 时由父进程拉起，只处理属于自己切片的那批文件。
# 子进程不扫描、不探测、不抢输出根互斥量（父进程已经在整批期间持锁），
# 也不写权威 CSV/summary——那些由父进程合并后统一写。
# ---------------------------------------------------------------------------
$script:VipsConcurrency = 0
$workerJob = $null
$script:WorkerMode = $false
if (-not [string]::IsNullOrWhiteSpace($WorkerJobsFile)) {
    if ($WorkerIndex -lt 0 -or $WorkerCount -lt 1) { throw "worker 模式缺少 -WorkerIndex / -WorkerCount。" }
    if (-not (Test-Path -LiteralPath $WorkerJobsFile)) { throw "worker 作业文件不存在：$WorkerJobsFile" }
    $workerJob = [IO.File]::ReadAllText($WorkerJobsFile, [Text.UTF8Encoding]::new($false)) | ConvertFrom-Json
    $script:WorkerMode = $true
    # outputMode 必须先恢复：source 模式下不恢复 -OutputPath（父进程也没传，恢复了反而触发"同传"校验）。
    # 旧作业文件没有 outputMode 字段时按 external 处理，行为与旧版本一致。
    $OutputMode = if ($null -ne $workerJob.settings.PSObject.Properties['outputMode']) { [string]$workerJob.settings.outputMode } else { "external" }
    if ($OutputMode -eq "source") {
        $OutputPath = ""
    } else {
        $OutputPath = [string]$workerJob.settings.outputRoot
    }
    $Profile = [string]$workerJob.settings.profile
    # -Quality 会改变产物字节，也进 policySignature：不恢复它，worker 就会按 profile 默认 Q 产出，
    # 清单签名记成 quality=0，下一轮串行重跑同一参数被判 SKIPPED_STALE_EXISTING。
    $Quality = [int]$workerJob.settings.quality
    $MaxLongEdge = [int]$workerJob.settings.maxLongEdge
    # 发布门槛也必须下发：worker 按自己的默认 3% 判，就会和父进程的 0（或 10）判出不同结果，
    # 同一批 CSV 里同一策略出现两种状态。字段缺失（旧作业文件）时保留本脚本默认值。
    if ($null -ne $workerJob.settings.PSObject.Properties['minGainPercent']) {
        $MinGainPercent = [int]$workerJob.settings.minGainPercent
    }
    $AlphaBackground = [string]$workerJob.settings.alphaBackground
    $Overwrite = [bool]$workerJob.settings.overwrite
    # V3.29.20：无主产物放行与清单集中目录必须与父进程一致，否则并发批次里 worker 会把清单写回素材目录。
    if ($null -ne $workerJob.settings.PSObject.Properties['replaceUntracked']) {
        $ReplaceUntracked = [bool]$workerJob.settings.replaceUntracked
    }
    if ($null -ne $workerJob.settings.PSObject.Properties['manifestDirectory']) {
        $ManifestDirectory = [string]$workerJob.settings.manifestDirectory
    }
    $KeepFailedTemp = [bool]$workerJob.settings.keepFailedTemp
    $NoDecodeVerify = [bool]$workerJob.settings.noDecodeVerify
    $VerifyExistingDecode = [bool]$workerJob.settings.verifyExistingDecode
    $FileTimeoutSeconds = [int]$workerJob.settings.fileTimeoutSeconds
    # 并发靠进程数而不是线程数：每个 worker 只给 libvips 1 个线程（Phase 0 实测单图多线程无收益）。
    $script:VipsConcurrency = 1
}

# ---------------------------------------------------------------------------
# 输出根与日志
# ---------------------------------------------------------------------------
$script:InputSpecs = New-Object System.Collections.Generic.List[object]
# V3.25.1：列表输入（-InputListPath）。队列把一批显式文件交进来时，以前只能拆成 N 个
# -InputPath 单文件根：多根必须标签唯一（同名图直接抛错），且每张图会被镜像到
# <Out>\<基名>\<基名>.jpg。列表模式把整批当成一个输入根，产物按相对根的路径镜像，
# 与"加一个目录"的布局一致；镜像根可由 -MirrorRoot 固定（队列分块时不再随分组漂移）。
$script:ListMode = -not [string]::IsNullOrWhiteSpace($InputListPath)
$script:ListItems = $null
$script:ListSkipped = @()
$InputPathProvided = @($InputPath | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count -gt 0
if ($null -eq $workerJob) {
    if ($InputPathProvided -eq $script:ListMode) { throw "必须且只能指定 -InputPath 或 -InputListPath 之一。" }
    if (-not [string]::IsNullOrWhiteSpace($MirrorRoot) -and -not $script:ListMode) {
        throw "-MirrorRoot 只在 -InputListPath 下生效：目录模式与单文件模式的镜像根由输入自身决定，不接受覆盖。"
    }
    if ($script:ListMode -and $InputName.Count -gt 0) {
        throw "-InputName 只用于 -InputPath 的多输入根标签；列表模式整批只有一个镜像根，不接受 -InputName。"
    }
}

if ($script:ListMode) {
    if (-not (Test-Path -LiteralPath $InputListPath -PathType Leaf)) { throw "输入列表文件不存在：$InputListPath" }
    $listSeen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $listItems = New-Object System.Collections.Generic.List[object]
    $listSkipped = New-Object System.Collections.Generic.List[string]
    foreach ($line in @(Get-Content -LiteralPath $InputListPath -Encoding UTF8)) {
        $entry = ([string]$line).Trim().Trim('"')
        if ($entry.Length -eq 0 -or $entry.StartsWith('#')) { continue }
        if (-not (Test-Path -LiteralPath $entry -PathType Leaf)) { $listSkipped.Add("$entry（不存在）"); continue }
        $full = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $entry).Path)
        if (-not $listSeen.Add($full)) { continue }
        if ($script:ImageExtensions -notcontains [IO.Path]::GetExtension($full).ToLowerInvariant()) { $listSkipped.Add("$full（非图片扩展名）"); continue }
        if ([IO.Path]::GetFileName($full) -match '\.optimized\.') { $listSkipped.Add("$full（本工具产物）"); continue }
        $listItems.Add((Get-Item -LiteralPath $full))
    }
    if ($listItems.Count -eq 0) { throw "输入列表里没有可处理的图片文件：$InputListPath" }
    $script:ListItems = $listItems
    $script:ListSkipped = @($listSkipped)
    if (-not [string]::IsNullOrWhiteSpace($MirrorRoot)) {
        if (-not [IO.Path]::IsPathRooted($MirrorRoot)) { throw "-MirrorRoot 必须是绝对路径：$MirrorRoot" }
        $listRoot = Normalize-FullPath ([IO.Path]::GetFullPath($MirrorRoot))
        $listRootPrefix = $listRoot.TrimEnd('\','/') + [IO.Path]::DirectorySeparatorChar
        $outside = @($listItems | Where-Object { -not $_.FullName.StartsWith($listRootPrefix, [StringComparison]::OrdinalIgnoreCase) })
        if ($outside.Count -gt 0) {
            $sample = (@($outside | Select-Object -First 3 | ForEach-Object { $_.FullName }) -join "；")
            throw "-MirrorRoot（$listRoot）必须是列表里每个条目的父目录或更上层，以下 $($outside.Count) 个条目不在其下：$sample$(if ($outside.Count -gt 3) { ' …' } else { '' })"
        }
    } else {
        $listRoot = Get-CommonAncestorDir ([string[]]@($listItems | ForEach-Object { $_.FullName }))
        if ($null -eq $listRoot) { throw "列表中的文件跨多个磁盘根目录，无法推导镜像输出根；请分批传入或改用 -OutputMode source。" }
    }
    $script:InputSpecs.Add([pscustomobject]@{
        Spec = $InputListPath
        Path = Normalize-FullPath $listRoot
        IsDirectory = $true
        Leaf = ""
    })
    # 日志/事件里的"输入"一栏在列表模式下显示列表文件本身。
    $InputPath = @($InputListPath)
} else {
foreach ($entry in $InputPath) {
    if (-not (Test-Path -LiteralPath $entry)) { throw "输入路径不存在：$entry" }
    $resolved = (Resolve-Path -LiteralPath $entry).ProviderPath
    $isDirectory = Test-Path -LiteralPath $resolved -PathType Container
    $script:InputSpecs.Add([pscustomobject]@{
        Spec = $entry
        Path = Normalize-FullPath $resolved
        IsDirectory = $isDirectory
        Leaf = if ($isDirectory) { Split-Path -Leaf (Normalize-FullPath $resolved) } else { [IO.Path]::GetFileNameWithoutExtension($resolved) }
    })
}
}
if ($InputName.Count -gt 0 -and $InputName.Count -ne $script:InputSpecs.Count) {
    throw "-InputName 的数量（$($InputName.Count)）必须与 -InputPath 的数量（$($script:InputSpecs.Count)）一致。"
}

# 显式指定的单文件输入若是本工具产物（.optimized. 命名），直接拒绝：这几乎总是把"输出"误当"输入"。
# 目录扫描则由扫描过滤静默排除（见下方 $items 过滤）。
foreach ($spec in $script:InputSpecs) {
    if (-not $spec.IsDirectory -and ([IO.Path]::GetFileName($spec.Path) -match '\.optimized\.')) {
        throw "输入文件看起来是本工具的产物（.optimized. 命名），不能作为输入：$($spec.Path)"
    }
}

if ($OutputMode -eq "source" -and -not [string]::IsNullOrWhiteSpace($OutputPath)) {
    throw "-OutputMode source 与 -OutputPath 不能同时指定；源目录模式会把输出放在每个源文件旁边。"
}

# V3.29.20：清单集中存放（与视频/音频同一套解析）。只影响清单读写落点。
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
if ($OutputMode -ne "source" -and $ReplaceUntracked) {
    Write-Warning "-ReplaceUntracked 只在 -OutputMode source 下有意义，本次按未指定处理。"
}

if ($OutputMode -eq "source") {
    # 源目录模式：没有集中输出根，产物落在各源文件父目录（命名 <base>.optimized.<target-ext>）。
    # 日志/CSV/summary 落在第一个输入根的 _logs 下，与视频引擎 source 模式一致；
    # 输出根位置三检查（同根/父目录/内部）只对集中输出根有意义，source 模式整体跳过。
    $firstSpec = $script:InputSpecs[0]
    $script:OutputRoot = if ($firstSpec.IsDirectory) { $firstSpec.Path } else { Normalize-FullPath (Split-Path -Parent $firstSpec.Path) }
} else {
    if ([string]::IsNullOrWhiteSpace($OutputPath)) {
        $firstRoot = if ($script:InputSpecs[0].IsDirectory) { $script:InputSpecs[0].Path } else { Split-Path -Parent $script:InputSpecs[0].Path }
        $drive = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($firstRoot))
        if ($firstRoot.Equals($drive.TrimEnd('\','/'), [StringComparison]::OrdinalIgnoreCase) -or $firstRoot.Equals($drive, [StringComparison]::OrdinalIgnoreCase)) {
            throw "输入根是磁盘根目录时必须显式指定 -OutputPath。"
        }
        $OutputPath = Join-Path (Split-Path -Parent $firstRoot) "encoded-images"
    }
    if ($WhatIf) {
        # V3.29.24：-WhatIf 的契约是"不产出图片、不改已有产物"（CODE-MAP §10.7），
        # 以前这里无条件建目录，dry-run 会凭空在归档盘上留下空目录。预检只需要路径本身，
        # 不解析真实大小写（目录还不存在，Resolve-Path 会直接抛错）。
        $script:OutputRoot = Normalize-FullPath $OutputPath
    } else {
        [void][IO.Directory]::CreateDirectory($OutputPath)
        $script:OutputRoot = Normalize-FullPath (Resolve-Path -LiteralPath $OutputPath).ProviderPath
    }
    $outputPrefix = $script:OutputRoot + [IO.Path]::DirectorySeparatorChar

    foreach ($spec in $script:InputSpecs) {
        $inputRootForCheck = if ($spec.IsDirectory) { $spec.Path } else { Normalize-FullPath (Split-Path -Parent $spec.Path) }
        $inputPrefixForCheck = $inputRootForCheck + [IO.Path]::DirectorySeparatorChar
        if ($script:OutputRoot.Equals($inputRootForCheck, [StringComparison]::OrdinalIgnoreCase)) {
            throw "输出目录不能与输入根相同：$($script:OutputRoot)"
        }
        if ($inputPrefixForCheck.StartsWith($outputPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            throw "输出目录不能是输入目录的父目录，否则下一轮会把输出当输入：$($script:OutputRoot)"
        }
        # 列表模式不扫描目录，"产物被下一轮当输入"这个前提不存在（视频/音频引擎同样在列表模式
        # 跳过这条）。镜像根本身常常就是输出根的祖先——例如输入 D:\media\100，输出 D:\media\encoded
        # ——这里若沿用扫描口径会把合法的队列批次直接拒掉。
        if (-not $script:ListMode -and $outputPrefix.StartsWith($inputPrefixForCheck, [StringComparison]::OrdinalIgnoreCase)) {
            throw "输出目录不能位于输入目录之内，否则扫描会把自己的产物当输入：$($script:OutputRoot)"
        }
    }
}


$script:RunId = if ([string]::IsNullOrWhiteSpace($RunIdOverride)) { (Get-Date -Format "yyyyMMdd-HHmmss-fff") + "-" + ([guid]::NewGuid().ToString("N").Substring(0,8)) } else { $RunIdOverride }
# 日志/报表落点（V3.25.15）：不再写 <输出根>\_logs。默认放用户级日志根，每次运行一个 <runId> 子目录；
# -LogDirectory 显式指定时原样使用。Worker 子进程带着父进程的 RunIdOverride 启动，因此落在同一目录。
$logDir = ""
if (-not [string]::IsNullOrWhiteSpace($LogDirectory)) {
    $logDir = $LogDirectory
} elseif ($WhatIf) {
    # 预检只是"看一眼"，不往默认日志根里堆目录。
    $logDir = Join-Path ([IO.Path]::GetTempPath()) ("ffmpeg-batch-encoder-image-plan-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
} else {
    $logDir = Join-Path ([IO.Path]::Combine([Environment]::GetFolderPath('LocalApplicationData'), "FFmpegBatchEncoder", "logs", "image")) $script:RunId
}
$script:LogDirFallback = $null
try {
    [void][IO.Directory]::CreateDirectory($logDir)
} catch {
    $failedLogDir = $logDir
    $logDir = Join-Path ([IO.Path]::GetTempPath()) ("ffmpeg-batch-encoder-image-logs-" + $script:RunId)
    [void][IO.Directory]::CreateDirectory($logDir)
    $script:LogDirFallback = @{ requested = $failedLogDir; fallback = $logDir; error = $_.Exception.Message }
}
$script:RunStarted = Get-Date
$script:LogFile = Join-Path $logDir ("batch-image-" + $script:RunId + ".log")
$script:EventsFile = Join-Path $logDir ("events-image-" + $script:RunId + ".jsonl")
$script:CsvFile = if ($script:WorkerMode) { "" } else { Join-Path $logDir ("report-image-" + $script:RunId + ".csv") }
$script:SummaryFile = Join-Path $logDir ("summary-image-" + $script:RunId + ".json")
$script:VipsLogDir = Join-Path $logDir ("vips-" + $script:RunId)
[void][IO.Directory]::CreateDirectory($script:VipsLogDir)
# 降级提示不在这里打：Write-Log 还在下面才定义（同 mutex-abandoned 的处理），到定义之后统一补记，
# 这样控制台、batch-image 日志与 events JSONL 里都有同一句话。
$script:Rows = New-Object System.Collections.Generic.List[object]
$script:CsvEncoding = New-Object Text.UTF8Encoding($true)
$csvHeader = "File,Status,Reason,Profile,TargetFormat,SourceBytes,OutputBytes,ReductionPercent,SourceWidth,SourceHeight,OutputWidth,OutputHeight,HasAlpha,Orientation,ValidationLevel,LargerThanSource,ElapsedSeconds,SourceSha256,FingerprintMode,Source,Dest,Manifest,VipsLog,CompletedAt"
if (-not $script:WorkerMode) { [IO.File]::WriteAllText($script:CsvFile, $csvHeader + "`r`n", $script:CsvEncoding) }

# 输出根级别的进程互斥：同一输出目录不允许两个实例同时写（视频侧是逐目录锁）。
# 命名空间只在"创建 Global 对象本身失败"（权限/命名空间不可用）时降级到 Local；
# Global 创建成功但 WaitOne 拿不到，说明确实有另一个实例，必须判 LOCKED——不能降级到 Local 蒙混过去。
$script:Mutex = $null
$script:MutexAcquired = $false
$script:MutexAbandoned = $false
$script:MutexName = ""
# source 模式没有"一个输出根"可锁：改为按输入根各拿一把锁（V3.29.28），存在这里统一释放。
$script:ExtraMutexes = [System.Collections.Generic.List[object]]::new()
if (-not $script:WorkerMode -and $OutputMode -ne "source") {
    $mutexSuffix = (Get-StringSha256 $script:OutputRoot).Substring(0, 32)
    foreach ($scope in @("Global", "Local")) {
        $mutexName = "{0}\ffmpeg-batch-encoder-image-{1}" -f $scope, $mutexSuffix
        try {
            $script:Mutex = New-Object Threading.Mutex($false, $mutexName)
        } catch {
            $script:Mutex = $null
            continue
        }
        $script:MutexName = $mutexName
        try {
            if ($script:Mutex.WaitOne(0)) { $script:MutexAcquired = $true }
        } catch [System.Threading.AbandonedMutexException] {
            # 上一个实例被强制终止（Ctrl+C、任务管理器、崩溃）时互斥量处于 abandoned 状态：WaitOne
            # 会抛异常，但所有权已经交给本次调用。按"已获得"继续，否则这个输出根会永久 LOCKED，
            # 运维上只能重启机器或等句柄被回收才能自愈。视频侧逐目录锁同样按这种方式处理。
            $script:MutexAcquired = $true
            $script:MutexAbandoned = $true
        }
        break
    }
} else {
    # 父进程整批期间持锁，子进程不再抢；抢了必然失败，会把整批误判成 SKIPPED_LOCKED。
    # source 模式这里先按"未持有"处理，等输入根确定之后再按根逐个加锁（Initialize-SourceRootMutexes）；
    # 只有一个集中输出根的场景（external）在启动期就锁好了。
    $script:MutexAcquired = $script:WorkerMode -or ($OutputMode -ne "source")
}

# 策略签名：与"会不会改变产物字节"的决策绑定，用于续跑判定。
$script:PolicySignatureCache = @{}

# abandoned 只可能在 Write-Log 定义之前被检测到（互斥量在启动期就获取），所以在这里补记一次。
if ($script:MutexAbandoned) {
    Write-Log "输出根互斥量处于 abandoned 状态（上一个实例被强制终止），已接管并继续本批" "WARN" "mutex-abandoned-adopted" @{ mutex = $script:MutexName }
}

# 日志目录降级同理（V3.29.60）：三个引擎都要在事件流里留 log-dir-fallback，
# 只给一行控制台提示的话，事后按事件排查就找不到"这次的日志为什么不在我给的目录里"。
if ($script:LogDirFallback) {
    Write-Log ("日志目录不可写，已退到临时目录：{0} → {1}" -f $script:LogDirFallback.requested, $script:LogDirFallback.fallback) "WARN" "log-dir-fallback" $script:LogDirFallback
}

# ---------------------------------------------------------------------------
# 队列机器接口（V3.23.0）：与视频/音频引擎同一契约，见 -QueueJobId 注释。
# 串行路径逐文件上报 probe/encode/verify/publish/completed；worker 模式不传四参数，
# 由父进程按批次首尾上报。
# ---------------------------------------------------------------------------
$script:QueueActive = -not [string]::IsNullOrEmpty($QueueJobId)
$script:QueueProgressOk = $true
$script:QueueCancelRequested = $false
$script:QueueLastDest = ""
# 机器接口契约版本（V3.29.54，ARCHITECTURE §4.6）：progress 每行与 result 顶层都写 schemaVersion
# 与 engine。加字段不改版本，删字段/改语义才 +1。与清单里的 schemaVersion 无关。
$script:QueueContractSchemaVersion = 1
$script:QueueEngineName = "image"





# ---------------------------------------------------------------------------
# 原生调用：ArgumentList + 双流捕获 + 进程树超时终止。
# 不走 PowerShell 的 2>：输出目录里带 [ ] 时会被当通配符（视频侧踩过，见 REVIEW-HISTORY V3.8.5）。
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# 格式识别：只认魔数，扩展名只用于初筛（plan §4.1 "扩展名与内容不一致 → SKIPPED_FORMAT_MISMATCH"）
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# 输出映射与碰撞预检：Get-ImageOutputTarget 是唯一推导入口。
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# 扫描（worker 模式下改为读父进程给的作业清单，不重新扫描/探测）
# ---------------------------------------------------------------------------
# 从这里到脚本结束整体包在 try/finally 里：空输入 return、-WhatIf、碰撞预检抛错、Ctrl+C、
# worker 的 exit 0 都必须先释放输出根互斥量，否则那个输出根会被一个已经不存在的实例长期占用
# （对外表现为后续批次一直 SKIPPED_LOCKED）。主体缩进保持不动，块边界由这两行注释标出。
try {
$script:KeepAwake = $false
# 整批期间阻止系统空闲睡眠。worker 子进程不重复请求：父进程持锁期间一直有效，退出时统一释放。
if (-not $script:WorkerMode) { $script:KeepAwake = Enter-KeepAwake }
if ($null -ne $workerJob) {
    $items = New-Object System.Collections.Generic.List[object]
    $work = New-Object System.Collections.Generic.List[object]
    foreach ($jobEntry in $workerJob.entries) {
        $file = Get-Item -LiteralPath ([string]$jobEntry.source) -ErrorAction Stop
        $item = [pscustomobject]@{
            File         = $file
            RelativePath = [string]$jobEntry.relativePath
            Label        = [string]$jobEntry.label
            RootPath     = [string]$jobEntry.rootPath
        }
        # Get-ImageOutputTarget 读的是 Item.TargetFormat（扫描时才 Add-Member 上去的），这里补上。
        $item | Add-Member -NotePropertyName TargetFormat -NotePropertyValue ([string]$jobEntry.targetFormat) -Force
        $work.Add([pscustomobject]@{
            Item            = $item
            Status          = [string]$jobEntry.status
            Reason          = [string]$jobEntry.reason
            Probe           = $jobEntry.probe
            TargetFormat    = [string]$jobEntry.targetFormat
            ContainerFormat = [string]$jobEntry.containerFormat
            Sequence        = [int]$jobEntry.sequence
        })
    }
    $planned = @($work | Where-Object { [string]::IsNullOrEmpty($_.Status) })
} else {
if ($script:ListMode) {
    # 列表模式：整批一个镜像根，没有根标签（产物 = 输出根 + 相对根的路径），
    # 与"加一个目录"的布局一致；同名图不再触发"输入根标签重复"。
    $items = New-Object System.Collections.Generic.List[object]
    $listRoot = $script:InputSpecs[0].Path
    $listRootPrefix = $listRoot.TrimEnd('\','/') + [IO.Path]::DirectorySeparatorChar
    foreach ($file in $script:ListItems) {
        $relative = if ($file.FullName.StartsWith($listRootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
            $file.FullName.Substring($listRootPrefix.Length)
        } else { $file.Name }
        $items.Add([pscustomobject]@{
            File = $file
            RelativePath = $relative
            Label = ""
            RootPath = $listRoot
        })
    }
} else {
$useLabel = $script:InputSpecs.Count -gt 1
$labelSeen = @{}
$items = New-Object System.Collections.Generic.List[object]
foreach ($index in 0..($script:InputSpecs.Count - 1)) {
    $spec = $script:InputSpecs[$index]
    $label = if ($InputName.Count -gt 0) { $InputName[$index] } else { $spec.Leaf }
    if ([string]::IsNullOrWhiteSpace($label)) { throw "无法为输入推导根标签：$($spec.Path)；请用 -InputName 指定。" }
    if ($useLabel) {
        $labelKey = $label.ToLowerInvariant()
        if ($labelSeen.ContainsKey($labelKey)) {
            throw "输入根标签重复：'$label'（$($labelSeen[$labelKey]) 与 $($spec.Path)）。多输入必须有唯一标签，请用 -InputName 指定，工具不会自动去重覆盖。"
        }
        $labelSeen[$labelKey] = $spec.Path
        $itemLabel = $label
    } else {
        $itemLabel = ""
    }

    $files = @()
    if ($spec.IsDirectory) {
        $files = @(Get-ChildItem -LiteralPath $spec.Path -File -Recurse:$Recursive -ErrorAction Stop |
            Where-Object { $script:ImageExtensions -contains $_.Extension.ToLowerInvariant() })
        foreach ($file in $files) {
            $relative = $file.FullName.Substring($spec.Path.Length).TrimStart('\','/')
            $items.Add([pscustomobject]@{
                File = $file
                RelativePath = $relative
                Label = $itemLabel
                RootPath = $spec.Path
            })
        }
    } else {
        $fileInfo = Get-Item -LiteralPath $spec.Path
        $items.Add([pscustomobject]@{
            File = $fileInfo
            RelativePath = $fileInfo.Name
            Label = $itemLabel
            RootPath = (Split-Path -Parent $spec.Path)
        })
    }
}
}

# 扫描过滤：_logs、中断残留的 partial 产物、本工具的 .optimized.* 产物都要跳过，
# 否则下一轮会把它们当输入（source 模式产物就在源目录里，这条过滤是幂等重跑的关键）。
$items = @($items | Where-Object {
    $relative = $_.RelativePath
    if ($relative -match '(^|[\\/])_logs([\\/]|$)') { return $false }
    if ($_.File.Name -match '\.partial\.') { return $false }
    if ($_.File.Name -match '\.image-batch\.json$') { return $false }
    if ($_.File.Name -match '\.optimized\.') { return $false }
    return $true
})

# 重叠输入去重（V3.29.27）：同时给 D:\a 与 D:\a\sub 时，同一物理文件会被枚举两次；
# worker 按源 FullName 认领，序号却按条目顺序分配，后一条会覆盖前一条的序号，
# 最后被补成"worker 未回传 FAILED"。按完整路径去重，保留首次出现（含它的根标签与相对路径）。
$uniqueItems = [System.Collections.Generic.List[object]]::new()
$seenItemPaths = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$duplicateItemCount = 0
foreach ($item in $items) {
    if ($seenItemPaths.Add($item.File.FullName)) { $uniqueItems.Add($item) } else { $duplicateItemCount++ }
}
if ($duplicateItemCount -gt 0) {
    Write-Log ("重叠输入合并：{0} 条重复条目被丢弃（按完整路径去重，保留首次出现），候选 {1} 个" -f $duplicateItemCount, $uniqueItems.Count) "WARN" "batch-input-duplicates-merged" @{ dropped = $duplicateItemCount; remaining = $uniqueItems.Count }
}
# 用 ::new() 造 List：`New-Object System.Collections.Generic.List[object]` 造出来的实例喂给 @() 时，
# 本机 pwsh 7.6 会抛 "Argument types do not match"（元素是裸字符串时稳定复现）；ToArray() 两种造法都安全。
$items = $uniqueItems.ToArray()

if ($items.Count -eq 0) {
    Write-Log "没有找到可处理的图片文件（扩展名白名单见脚本头部）。" "WARN" "batch-empty" @{ input = ($InputPath -join '; ') }
    Write-Host "没有找到可处理的图片文件。"
    $global:ImageBatchExitCode = 2
    if ($ExitWithCode) { exit $global:ImageBatchExitCode }
    return
}

# ---------------------------------------------------------------------------
# 预检：探测 + 门禁（不做任何编码）
# ---------------------------------------------------------------------------
if ($script:ListMode -and $script:ListSkipped.Count -gt 0) {
    $sample = (@($script:ListSkipped | Select-Object -First 5) -join '；')
    Write-Log "输入列表中有 $($script:ListSkipped.Count) 条被跳过（不存在 / 非图片扩展名 / 本工具产物）：$sample$(if ($script:ListSkipped.Count -gt 5) { ' …' } else { '' })" "WARN" "input-list-entries-skipped" @{ count=$script:ListSkipped.Count; sample=$sample }
}
Write-Log "批次开始 | 输入=$($InputPath -join '; ') 输出=$($script:OutputRoot) profile=$Profile 目标格式=$TargetFormat 候选=$($items.Count)" "INFO" "batch-start" @{
    input = ($InputPath -join '; ')
    output = $script:OutputRoot
    candidateCount = $items.Count
    vipsVersion = $script:VipsVersion
    vipsPath = $script:Vips
    recursive = [bool]$Recursive
    overwrite = [bool]$Overwrite
    maxLongEdge = $MaxLongEdge
    resumeFingerprint = $ResumeFingerprint
}

$work = New-Object System.Collections.Generic.List[object]
foreach ($item in $items) {
    $extension = $item.File.Extension.ToLowerInvariant()
    $magic = Get-MagicFormat $item.File.FullName

    if ($magic -eq "UNKNOWN") {
        # 有可靠魔数、且我们本来会处理的格式：读不出魔数 = 文件坏了或不是图片。
        # 其余扩展名（tga/psd/svg 无签名、以及白名单里本来就不支持的格式）不该报"已损坏"。
        if ($script:SignatureCheckedExtensions -contains $extension) {
            $work.Add([pscustomobject]@{ Item = $item; Status = "FAILED"; Reason = "无法识别文件内容（魔数不匹配任何支持格式），可能已损坏"; Probe = $null; TargetFormat = ""; ContainerFormat = "" })
        } else {
            $work.Add([pscustomobject]@{ Item = $item; Status = "SKIPPED_UNSUPPORTED_FORMAT"; Reason = "首版不支持 $extension（无法校验魔数，也未送进引擎）"; Probe = $null; TargetFormat = ""; ContainerFormat = "" })
        }
        continue
    }

    $expectedByExtension = switch ($extension) {
        ".jpg" { "JPEG" } ".jpeg" { "JPEG" } ".jpe" { "JPEG" } ".jfif" { "JPEG" }
        ".png" { "PNG" }
        ".webp" { "WebP" }
        ".gif" { "GIF" }
        ".tif" { "TIFF" } ".tiff" { "TIFF" }
        ".bmp" { "BMP" }
        ".heic" { "HEIC" } ".heif" { "HEIC" }
        ".avif" { "AVIF" }
        ".jxl" { "JXL" }
        default { "" }
    }
    if (-not [string]::IsNullOrEmpty($expectedByExtension) -and $expectedByExtension -ne $magic) {
        # HEIC/AVIF 共用 ISO-BMFF 容器，brand 判定允许互换，不算不匹配
        $containerPair = (@("HEIC","AVIF") -contains $expectedByExtension) -and (@("HEIC","AVIF","ISOBMFF") -contains $magic)
        if (-not $containerPair) {
            $work.Add([pscustomobject]@{ Item = $item; Status = "SKIPPED_FORMAT_MISMATCH"; Reason = "扩展名暗示 $expectedByExtension，实际内容是 $magic"; Probe = $null; TargetFormat = ""; ContainerFormat = "" })
            continue
        }
    }

    # 明确不支持、且没有"多帧"概念的容器：不送进 libvips（PDF 会去调 ghostscript、
    # DNG 会去调 dcraw，失败原因对用户没有意义），直接给出可读的跳过原因。
    if ($script:DefinitelyUnsupportedFormats -contains $magic) {
        $work.Add([pscustomobject]@{ Item = $item; Status = "SKIPPED_UNSUPPORTED_FORMAT"; Reason = "首版不支持 $magic 输入（见方案 §4.1）"; Probe = $null; TargetFormat = ""; ContainerFormat = $magic })
        continue
    }
    if ($script:UnsupportedRawExtensions -contains $extension) {
        $work.Add([pscustomobject]@{ Item = $item; Status = "SKIPPED_UNSUPPORTED_FORMAT"; Reason = "首版不支持 RAW（$extension）输入（见方案 §4.1）"; Probe = $null; TargetFormat = ""; ContainerFormat = $magic })
        continue
    }

    # V3.29.29：APNG 判定不需要 vips（自己扫 PNG 块），提到探测之前——探测下放后，
    # 这是父进程还能零成本拦住的最后一道"动图"门禁。
    if ($magic -eq "PNG") {
        # V3.29.27：三态判定 + fail-closed。'unknown'（读不出来/结构不认识/首个 IDAT 在 1 MB 之外）
        # 以前会被当成"静态"放行，而这正是这个函数要拦的那类文件。
        $apngState = Test-PngHasAnimationControl $item.File.FullName
        if ($apngState -ne 'static') {
            $apngReason = if ($apngState -eq 'animated') {
                "APNG（含 acTL，libvips 看不到这个块），转存会静默丢帧"
            } else {
                "无法确认是否 APNG（读不出块结构，或首个 IDAT 在 1 MB 之外），按动图跳过（fail-closed）"
            }
            $work.Add([pscustomobject]@{ Item = $item; Status = "SKIPPED_ANIMATED_OR_MULTIPAGE"; Reason = $apngReason; Probe = $null; TargetFormat = ""; ContainerFormat = $magic })
            continue
        }
    }
    if ($RequireCompleteFile) {
        $complete = Test-SourceFileComplete $item.File.FullName $magic
        if (-not $complete.Complete) {
            $work.Add([pscustomobject]@{ Item = $item; Status = "FAILED"; Reason = $complete.Reason; Probe = $null; TargetFormat = ""; ContainerFormat = $magic })
            continue
        }
    }

    # 变量名不能叫 $targetFormat：PowerShell 变量名大小写不敏感，会直接改写参数 $TargetFormat，
    # 结果是"第一个文件是 PNG 之后整批都变 PNG"（已踩过）。
    $resolvedTargetFormat = Get-ImageTargetFormat $magic $TargetFormat

    if (-not $WhatIf) {
        # V3.29.29：探测下放。vipsheader 一次一个进程（几十到几百毫秒），以前全在父进程串行做，
        # -MaxWorkers 只并行编码、探测照旧排队。这里不再探，交给真正处理该文件的 Invoke-OneImage：
        # 并发模式下就是各 worker 自己并行探，串行模式下顺序与以前完全一致。
        # 依赖探测的三道门禁（读头失败 / 多帧多页 / 格式白名单）随之下移，判定文案不变。
        # -WhatIf 例外：预检清单要真结果，仍旧在父进程探。
        $work.Add([pscustomobject]@{ Item = $item; Status = ""; Reason = ""; Probe = $null; TargetFormat = $resolvedTargetFormat; ContainerFormat = $magic })
        continue
    }

    $probe = Get-ImageProbe $item.File.FullName
    if (-not $probe.Ok) {
        $work.Add([pscustomobject]@{ Item = $item; Status = "FAILED"; Reason = "无法读取图片头：$($probe.Error)"; Probe = $null; TargetFormat = ""; ContainerFormat = "" })
        continue
    }

    # 动画/多页门禁先于"支持格式"判定：动画 GIF 更应该报"多帧"，而不是笼统的"不支持"。
    # n-pages 管 GIF / 动画 WebP / 多页 TIFF；APNG 只能自己扫 acTL。
    if ($probe.Pages -gt 1) {
        $work.Add([pscustomobject]@{ Item = $item; Status = "SKIPPED_ANIMATED_OR_MULTIPAGE"; Reason = "多帧/多页（n-pages=$($probe.Pages)），首版整体跳过"; Probe = $probe; TargetFormat = ""; ContainerFormat = $magic })
        continue
    }
    if ($script:SupportedSourceFormats -notcontains $magic) {
        $work.Add([pscustomobject]@{ Item = $item; Status = "SKIPPED_UNSUPPORTED_FORMAT"; Reason = "首版不支持 $magic 输入（见方案 §4.1）"; Probe = $probe; TargetFormat = ""; ContainerFormat = $magic })
        continue
    }
    if ($probe.HasGainMap) {
        $work.Add([pscustomobject]@{ Item = $item; Status = "SKIPPED_POLICY_PASSTHROUGH"; Reason = "检测到 HDR GainMap 元数据（hdrgm/MPF 或 ISO 21496-1）；libvips 重编码会丢失增益图，首版保护性跳过（源文件不动）"; Probe = $probe; TargetFormat = ""; ContainerFormat = $magic })
        continue
    }

    $work.Add([pscustomobject]@{ Item = $item; Status = ""; Reason = ""; Probe = $probe; TargetFormat = $resolvedTargetFormat; ContainerFormat = $magic })
}

# 碰撞预检只针对真正会产出的项，先给每个候选算出目标路径
$planned = @($work | Where-Object { [string]::IsNullOrEmpty($_.Status) })
foreach ($entry in $planned) {
    $entry.Item | Add-Member -NotePropertyName TargetFormat -NotePropertyValue $entry.TargetFormat -Force
}
if ($planned.Count -gt 0) { Assert-NoOutputCollision -Items @($planned | ForEach-Object { $_.Item }) }

# source 模式的锁：没有集中输出根可锁，就按输入根逐个加锁（V3.29.28）。
# 放在碰撞预检之后、-WhatIf 之前：-WhatIf 也照样走一次"被别人占着就报 LOCKED"的语义。
if (-not $script:WorkerMode -and $OutputMode -eq "source" -and $planned.Count -gt 0) {
    $script:MutexAcquired = Initialize-SourceRootMutexes
}

if ($WhatIf) {
    Write-Host ""
    Write-Host "=== 预检清单（-WhatIf：不产出图片、不改已有产物；_logs 里的运行日志照写）==="
    foreach ($entry in $work) {
        $target = if ([string]::IsNullOrEmpty($entry.Status)) { (Get-ImageOutputTarget $entry.Item).Dest } else { "-" }
        $state = if ([string]::IsNullOrEmpty($entry.Status)) { "PLANNED" } else { $entry.Status }
        Write-Host ("{0,-34} {1,-10} {2}" -f $entry.Item.RelativePath, $state, $target)
        if (-not [string]::IsNullOrEmpty($entry.Reason)) { Write-Host ("    " + $entry.Reason) -ForegroundColor DarkYellow }
    }
    $wouldSkip = @($work | Where-Object { -not [string]::IsNullOrEmpty($_.Status) }).Count
    Write-Host ""
    Write-Host ("候选 {0} 个：计划处理 {1}，预检已排除 {2}。" -f $work.Count, $planned.Count, $wouldSkip)
    $global:ImageBatchExitCode = 0
    if ($ExitWithCode) { exit $global:ImageBatchExitCode }
    return
}
}

# ---------------------------------------------------------------------------
# 输出卷磁盘剩余预检（V3.29.27）：写满时失败会散落在最后几张图上，日志/清单/CSV 也可能
# 一起写坏（同一个卷）。宁可开跑前停一次，并给出"可用 / 需要"两个数。
# 只在父进程判定：worker 子进程不重复跑（它们看到的是同一块盘，结论一样）。
# ---------------------------------------------------------------------------
if ($null -eq $workerJob -and $planned.Count -gt 0) {
    $firstDest = (Get-ImageOutputTarget $planned[0].Item).Dest
    $outputDir = Split-Path -Parent $firstDest
    $freeBytes = if ([string]::IsNullOrWhiteSpace($outputDir)) { $null } else { Get-OutputFreeBytes $outputDir }
    if ($null -eq $freeBytes) {
        Write-Log "读不到输出卷剩余空间（$outputDir），本次跳过磁盘预检" "WARN" "image-disk-space-unknown" @{ path = $outputDir }
    } else {
        $plannedSourceBytes = 0L
        foreach ($entry in $planned) { $plannedSourceBytes += [long]$entry.Item.File.Length }
        $requiredBytes = Get-RequiredOutputBytes $plannedSourceBytes
        if ($freeBytes -lt $requiredBytes) {
            $spaceMessage = "输出卷剩余 {0}，本批预计需要 {1}（{2} 张，源合计 {3}）。已停止，未产出任何文件。" -f (Format-ByteSize $freeBytes),(Format-ByteSize $requiredBytes),$planned.Count,(Format-ByteSize $plannedSourceBytes)
            Write-Log $spaceMessage "ERROR" "batch-disk-space-insufficient" @{ freeBytes = $freeBytes; requiredBytes = $requiredBytes; outputDir = $outputDir; plannedCount = $planned.Count; sourceBytes = $plannedSourceBytes }
            Write-Host ""
            Write-Host $spaceMessage -ForegroundColor Red
            Write-Host "腾出空间，或把 -OutputPath 指到别的卷后重跑。"
            $global:ImageBatchExitCode = 2
            if ($ExitWithCode) { exit $global:ImageBatchExitCode }
            return
        }
        Write-Log ("输出卷剩余 {0}，预检需要 {1}（{2} 张）" -f (Format-ByteSize $freeBytes),(Format-ByteSize $requiredBytes),$planned.Count) "DEBUG" "image-disk-space-ok" @{ freeBytes = $freeBytes; requiredBytes = $requiredBytes; plannedCount = $planned.Count }
    }
}

# worker 模式：只保留自己那一片（按文件序号对 worker 数取模）。
if ($null -ne $workerJob) {
    $slice = New-Object System.Collections.Generic.List[object]
    foreach ($entry in $work) {
        $sequence = if ($null -ne $entry.PSObject.Properties["Sequence"]) { [int]$entry.Sequence } else { 0 }
        if ($sequence -gt 0 -and ((($sequence - 1) % $WorkerCount) -eq $WorkerIndex)) { $slice.Add($entry) }
    }
    $work = $slice
    $planned = @($work | Where-Object { [string]::IsNullOrEmpty($_.Status) })
}

# ---------------------------------------------------------------------------
# 保存参数：profile × 目标格式
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# Phase 2：清单、策略签名、产物校验、完整解码、CSV
# ---------------------------------------------------------------------------
# V3.29.20：Get-FileSha256 由 lib\Fbe.Common.ps1 提供（三个引擎同一条实现）。

# V3.29.29：探测下放后，"读头失败 / 多帧多页 / 格式白名单"这三道门禁在 Invoke-OneImage 里收口。
# 这些行既要保住判定文案（与下放前父进程一致），也要保住宽高/alpha/方向的记账，
# 否则并发与串行的 CSV 会在"被跳过的行"上出现字段差异。
# ---------------------------------------------------------------------------
# 单文件流水线
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# 并发：-MaxWorkers > 1 时用 worker 子进程跑（worker 模式自身不再分叉）
# 设计约束：并发是"允许同时压几张"，不是"能压多快"。三层限流 + 进程级隔离，
# 目的是让机器在跑批时仍然可用、且不会因为峰值内存被系统杀掉。
# ---------------------------------------------------------------------------
# 单 worker 峰值 ≈ 像素 × 通道 × 样本字节 × 2 + 96MB 进程开销。V3.29.135 按 JPEG/TIFF/PNG、EXIF 旋转、缩放与 16-bit 路径实测校准：最坏单 worker 约 1.1×原始栅格，取 2 倍作保守上界。
# V3.29.29：探测下放后 $Entries 里通常没有 Probe；V3.29.133 起峰值锚点按体积取前 8 个候选全部探测、取最大单 worker 峰值，
# 公式只留这一份，两条路径共用，避免改一处漏一处。
$effectiveWorkers = 1
if ($MaxWorkers -gt 1 -and -not $script:WorkerMode) {
    $effectiveWorkers = Get-EffectiveWorkerCount -Requested $MaxWorkers -Entries $planned
    if ($effectiveWorkers -gt $planned.Count) { $effectiveWorkers = [math]::Max(1, $planned.Count) }
}

# ---------------------------------------------------------------------------
# 主循环
# ---------------------------------------------------------------------------
$index = 0
$totalPlanned = $planned.Count
if (-not $script:MutexAcquired) {
    # 另一个实例占着同一个输出根（source 模式则是同一个输入根）：整批记 SKIPPED_LOCKED，不猜也不并发写。
    $lockScope = if ($OutputMode -eq "source") { "源目录" } else { "输出根" }
    Write-Host "$lockScope 被另一个实例占用，本批不处理任何文件。" -ForegroundColor Yellow
    foreach ($entry in $work) {
        $row = New-Row $entry.Item "SKIPPED_LOCKED" "$lockScope 被另一个实例占用（命名互斥量未获取到），本批未处理"
        if ($null -ne $entry.Probe) {
            $row.SourceWidth = $entry.Probe.Width
            $row.SourceHeight = $entry.Probe.Height
            $row.HasAlpha = $entry.Probe.HasAlpha
            $row.Orientation = $entry.Probe.Orientation
        }
        $row.CompletedAt = (Get-Date).ToString("o")
        $script:Rows.Add($row)
        Add-CsvRow $row
        Write-Log "跳过（输出根被占用）：$($entry.Item.RelativePath)" "WARN" "file-skipped-locked" @{ source = $entry.Item.File.FullName; status = "SKIPPED_LOCKED" }
    }
} elseif ($effectiveWorkers -le 1) {
    foreach ($entry in $work) {
        # 父进程没了就停：不留孤儿进程继续写输出根（那时已经没有人持锁了）。
        if ($script:WorkerMode -and $WorkerParentPid -gt 0) {
            if (-not (Get-Process -Id $WorkerParentPid -ErrorAction SilentlyContinue)) {
                Write-Log "父进程已退出，worker 主动停止" "ERROR" "worker-parent-gone" @{ workerIndex = $WorkerIndex; parentPid = $WorkerParentPid }
                exit 1
            }
        }
        $index++
        if ($script:QueueActive) {
            if (Test-QueueCancelled) {
                $script:QueueCancelRequested = $true
                Write-Log "队列请求取消，批次在文件边界停止：已处理 $($index - 1)/$($work.Count)" "WARN" "queue-cancelled" @{ phase = "file-boundary"; processed = $index - 1 }
                break
            }
            Write-QueueProgress "probe" ((($index - 1) / [math]::Max(1, $work.Count)) * 100.0) @{ encoder = "libvips" }
            Write-QueueProgress "file-start" 0 @{ source = $entry.Item.File.FullName; index = $index; total = $work.Count }
        }
        if (-not [string]::IsNullOrEmpty($entry.Status)) {
            $row = New-Row $entry.Item $entry.Status $entry.Reason
            if ($null -ne $entry.Probe) {
                $row.SourceWidth = $entry.Probe.Width
                $row.SourceHeight = $entry.Probe.Height
                $row.HasAlpha = $entry.Probe.HasAlpha
                $row.Orientation = $entry.Probe.Orientation
            }
            $row.CompletedAt = (Get-Date).ToString("o")
            $script:Rows.Add($row)
            Write-ImageFileDone $row $index $work.Count
            Add-CsvRow $row
            Write-Log ("跳过 [{0}/{1}] {2}：{3}" -f $index, $work.Count, $entry.Item.RelativePath, $entry.Reason) "WARN" "file-skipped" @{ source = $entry.Item.File.FullName; status = $entry.Status }
            continue
        }
        Write-Host ("[{0}/{1}] {2}" -f $index, $work.Count, $entry.Item.RelativePath) -ForegroundColor Cyan
        $row = Invoke-OneImage $entry $index $work.Count
        $row.CompletedAt = (Get-Date).ToString("o")
        $script:Rows.Add($row)
        Write-ImageFileDone $row $index $work.Count
        Add-CsvRow $row
    }
} else {
    Write-Host ("并发模式：{0} 个 worker 进程（每个单线程、优先级 BelowNormal）" -f $effectiveWorkers) -ForegroundColor Cyan
    Write-Log ("并发模式启动：worker {0}/{1}，候选 {2}" -f $effectiveWorkers, $MaxWorkers, $planned.Count) "INFO" "worker-batch-start" @{ effective = $effectiveWorkers; requested = $MaxWorkers; planned = $planned.Count }
    # 传 ToArray：直接把 List[object] 绑到 [object[]] 参数会触发 PSEnumerableBinder 的
    # "Argument types do not match"（元素是 PSCustomObject 时的已知绑定缺陷）。
    $workerRows = Invoke-ImageWorkerBatch -Work $work.ToArray() -WorkerCount $effectiveWorkers -LogDir $logDir
    foreach ($row in $workerRows) {
        $script:Rows.Add($row)
        Add-CsvRow $row
    }
}

# worker 模式：把本分片的行交回父进程，不写权威 CSV/summary（父进程合并后统一写）。
if ($script:WorkerMode) {
    $resultPayload = [ordered]@{
        schemaVersion = 1
        runId         = $script:RunId
        workerIndex   = $WorkerIndex
        workerCount   = $WorkerCount
        rowCount      = $script:Rows.Count
        rows          = $script:Rows.ToArray()
    }
    if (-not [string]::IsNullOrWhiteSpace($WorkerResultFile)) {
        $tmpResult = $WorkerResultFile + ".tmp"
        [IO.File]::WriteAllText($tmpResult, ($resultPayload | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        Move-Item -LiteralPath $tmpResult -Destination $WorkerResultFile -Force
    }
    Write-Host ("worker {0}/{1} 完成：{2} 个文件" -f $WorkerIndex, $WorkerCount, $script:Rows.Count) -ForegroundColor Cyan
    exit 0
}

# ---------------------------------------------------------------------------
# 批次汇总
# ---------------------------------------------------------------------------
$successRows = @($script:Rows | Where-Object { $_.Status -eq "SUCCESS" })
$skippedRows = @($script:Rows | Where-Object { $_.Status -like "SKIPPED*" })
$failedRows = @($script:Rows | Where-Object { $_.Status -eq "FAILED" })
[double]$sourceBytesAll = 0.0
[double]$outputBytesAll = 0.0
foreach ($row in $successRows) { $sourceBytesAll += [double]$row.SourceBytes; $outputBytesAll += [double]$row.OutputBytes }
$reduction = if ($sourceBytesAll -gt 0) { [math]::Round((1 - ($outputBytesAll / $sourceBytesAll)) * 100, 2) } else { 0 }
$batchElapsed = (Get-Date) - $script:RunStarted
$largerCount = @($successRows | Where-Object { $_.LargerThanSource }).Count
$colorConversionCounts = [ordered]@{}
foreach ($colorRow in $successRows) {
    $conversion = [string]$colorRow.ColorConversion
    if ([string]::IsNullOrEmpty($conversion)) { continue }
    $colorConversionCounts[$conversion] = [int]$colorConversionCounts[$conversion] + 1
}
$statusBreakdown = [ordered]@{}
foreach ($choice in $script:StatusChoices) {
    $statusBreakdown[$choice] = @($script:Rows | Where-Object { $_.Status -eq $choice }).Count
}
$validationBreakdown = [ordered]@{
    FULL_DECODE    = @($script:Rows | Where-Object { $_.ValidationLevel -eq "FULL_DECODE" }).Count
    STRUCTURE_ONLY = @($script:Rows | Where-Object { $_.ValidationLevel -eq "STRUCTURE_ONLY" }).Count
    UNKNOWN        = @($script:Rows | Where-Object { $_.ValidationLevel -eq "UNKNOWN" }).Count
}

Write-Host ""
Write-Host "=== 批次结果 ===" -ForegroundColor Cyan
$script:Rows | Select-Object @{Name="文件";Expression={$_.RelativePath}}, Status, @{Name="源";Expression={Format-ByteSize $_.SourceBytes}}, @{Name="产物";Expression={if($_.OutputBytes -gt 0){Format-ByteSize $_.OutputBytes}else{"-"}}}, Reason |
    Format-Table -AutoSize | Out-String -Width 200 | Write-Host
Write-Host ("合计：候选 {0}，成功 {1}，跳过 {2}，失败 {3}；输出 {4}，成功项源 {5}，压缩率 {6}%，耗时 {7}" -f `
    $script:Rows.Count, $successRows.Count, $skippedRows.Count, $failedRows.Count, `
    (Format-ByteSize $outputBytesAll), (Format-ByteSize $sourceBytesAll), $reduction, (Format-Clock $batchElapsed.TotalSeconds))
if ($largerCount -gt 0) {
    Write-Host ("提示：{0} 个产物比源文件大（显式格式转换正常会出现，已记录在事件流）" -f $largerCount) -ForegroundColor Yellow
}
$naiveCmykCount = [int]$colorConversionCounts["naive-cmyk-to-srgb"]
if ($naiveCmykCount -gt 0) {
    Write-Host ("提示：{0} 张 CMYK 图在格式转换时被 libvips 朴素转为 sRGB（未经 ICC，色彩可能偏移；详情见清单与 color-conversion-naive-cmyk 事件）" -f $naiveCmykCount) -ForegroundColor Yellow
}
Write-Host "日志：$($script:LogFile)"
Write-Host "事件：$($script:EventsFile)"
Write-Host "CSV： $($script:CsvFile)"
Write-Host "汇总：$($script:SummaryFile)"
Write-Host "vips 输出：$($script:VipsLogDir)"

$summaryRecord = [ordered]@{
    schemaVersion        = 1
    imagePolicyVersion   = $script:ImagePolicyVersion
    runId                = $script:RunId
    profile              = $Profile
    targetFormat         = $TargetFormat
    maxLongEdge          = $MaxLongEdge
    decodeVerify         = (-not $NoDecodeVerify)
    verifyExistingDecode = [bool]$VerifyExistingDecode
    vipsVersion          = $script:VipsVersion
    filesFound           = $script:Rows.Count
    success              = $successRows.Count
    skipped              = $skippedRows.Count
    failed               = $failedRows.Count
    outputBytes          = $outputBytesAll
    sourceBytes          = $sourceBytesAll
    reductionPercent     = $reduction
    largerOutputCount    = $largerCount
    colorConversions     = $colorConversionCounts
    statusBreakdown      = $statusBreakdown
    validationBreakdown  = $validationBreakdown
    elapsedSeconds       = [math]::Round($batchElapsed.TotalSeconds, 2)
    maxWorkers           = $MaxWorkers
    effectiveWorkers     = $effectiveWorkers
    resumeFingerprint    = $ResumeFingerprint
    log                  = $script:LogFile
    events               = $script:EventsFile
    csv                  = $script:CsvFile
    summary              = $script:SummaryFile
    vipsLogDir           = $script:VipsLogDir
}
try {
    [IO.File]::WriteAllText($script:SummaryFile, ($summaryRecord | ConvertTo-Json -Depth 6), (New-Object Text.UTF8Encoding($false)))
} catch {
    Write-Host "汇总写入失败：$($_.Exception.Message)" -ForegroundColor Yellow
}

Write-Log ("批次结束 | 候选={0} 成功={1} 跳过={2} 失败={3} | 输出={4} 成功项源={5} 压缩率={6}%" -f `
    $script:Rows.Count, $successRows.Count, $skippedRows.Count, $failedRows.Count, `
    (Format-ByteSize $outputBytesAll), (Format-ByteSize $sourceBytesAll), $reduction) "INFO" "batch-finish" @{
    filesFound = $script:Rows.Count
    success = $successRows.Count
    skipped = $skippedRows.Count
    failed = $failedRows.Count
    outputBytes = $outputBytesAll
    sourceBytes = $sourceBytesAll
    reductionPercent = $reduction
    largerOutputCount = $largerCount
    colorConversions = $colorConversionCounts
    fullDecodeVerified = $validationBreakdown["FULL_DECODE"]
    structureOnly = $validationBreakdown["STRUCTURE_ONLY"]
    elapsedSeconds = [math]::Round($batchElapsed.TotalSeconds, 2)
    maxWorkers = $MaxWorkers
    effectiveWorkers = $effectiveWorkers
    log = $script:LogFile
    events = $script:EventsFile
    csv = $script:CsvFile
    summary = $script:SummaryFile
    vipsLogDir = $script:VipsLogDir
}

$attentionCount = @($script:Rows | Where-Object { $script:NeedsAttentionStatuses -contains $_.Status }).Count
$global:ImageBatchExitCode = if ($attentionCount -gt 0) { 1 } else { 0 }

if ($script:QueueActive) {
    if ($script:QueueCancelRequested) {
        # 取消必须以 90 退出，不走 -ExitWithCode 闸门（队列靠退出码识别取消，而不是靠是否传了开关）。
        Write-Log "批次按队列请求取消" "WARN" "batch-cancelled" @{ processed = $script:Rows.Count; candidates = $work.Count }
        Write-QueueProgress "cancelled" 100
        Write-QueueResult 90 "cancelled" $script:QueueLastDest "队列请求取消" $script:SummaryFile "" -Files (Get-QueueFileResults)
        $global:ImageBatchExitCode = 90
        exit 90
    }
    # 批次级验证等级：有一行 FULL_DECODE 成功才算；全跳过 / 仅结构校验时为空
    $script:QueueValidationLevel = if (@($script:Rows | Where-Object { $_.Status -eq "SUCCESS" -and $_.ValidationLevel -eq "FULL_DECODE" }).Count -gt 0) { "FULL_DECODE" } else { "" }
    Write-QueueProgress "completed" 100
    if ($global:ImageBatchExitCode -eq 0) {
        Write-QueueResult 0 "completed" $script:QueueLastDest "" $script:SummaryFile $script:QueueValidationLevel -Files (Get-QueueFileResults)
    } else {
        Write-QueueResult 1 "failed" $script:QueueLastDest "" $script:SummaryFile "" -Files (Get-QueueFileResults)
    }
}

if ($ExitWithCode) { exit $global:ImageBatchExitCode }
} finally {
    # 唯一释放点：上面所有出口都经过这里。Release-OutputMutex 与 Exit-KeepAwake 都幂等。
    Exit-KeepAwake $script:KeepAwake
    Release-OutputMutex
}

