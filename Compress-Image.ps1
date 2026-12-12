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
      2. 内存：按本批最大一张图的像素数估算单 worker 峰值（约 8 倍像素字节），只允许用掉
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
    # 续跑指纹：hash = 每次续跑都重算 SHA-256（大小与 mtime 相同也要比）；metadata = 只信 size+mtime，
    # 仅在 mtime 变了时才用哈希区分"被 touch"与"内容改了"。模式写进清单、CSV 与 summary。
    [ValidateSet("metadata","hash")][string]$ResumeFingerprint = "hash",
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
$script:PeakBytesPerSampleFactor = 8      # 单 worker 峰值 ≈ 像素 × 通道 × 样本字节 × 本系数
$script:PeakProcessOverheadBytes = 96MB   # 外加一档进程自身开销（运行时 + vips 结构）
$script:PeakFloorBytes = 512MB            # 算不出峰值时的兜底，也是输出卷预检的最低要求
$script:DiskHeadroomRatio = 0.45          # 并发只允许吃掉空闲内存的这个比例
$script:OutputBytesRatio = 0.6            # 输出卷预检按源的 60% 估产物大小


function Format-ByteSize([double]$Bytes) {
    if ($Bytes -lt 0) { return "-$((Format-ByteSize ([math]::Abs($Bytes))))" }
    if ($Bytes -ge 1GB) { return ("{0:N2} GB" -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ("{0:N2} MB" -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ("{0:N2} KB" -f ($Bytes / 1KB)) }
    return ("{0:N0} B" -f $Bytes)
}


# ---------------------------------------------------------------------------
# 引擎发现：显式 -VipsPath → VIPS_HOME → PATH。两个工具必须同目录。
# ---------------------------------------------------------------------------
function Resolve-VipsTools([string]$ExplicitPath) {
    $candidate = $null
    if (-not [string]::IsNullOrWhiteSpace($ExplicitPath)) {
        if (Test-Path -LiteralPath $ExplicitPath -PathType Container) {
            $candidate = Join-Path $ExplicitPath "vips.exe"
            # V3.29.51：也接受安装根。官方 Windows 包解压出来是 <根>\bin\vips.exe，用户给的
            # 往往是大目录（与 $env:VIPS_HOME 的解析口径一致），不能让这种写法在派发时才炸。
            if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
                $nested = Join-Path $ExplicitPath "bin\vips.exe"
                if (Test-Path -LiteralPath $nested -PathType Leaf) { $candidate = $nested }
            }
        } else {
            $candidate = $ExplicitPath
        }
    } elseif ($env:VIPS_HOME) {
        $candidate = Join-Path $env:VIPS_HOME "bin\vips.exe"
        if (-not (Test-Path -LiteralPath $candidate)) { $candidate = Join-Path $env:VIPS_HOME "vips.exe" }
    } else {
        $command = Get-Command vips.exe -ErrorAction SilentlyContinue
        if ($command) { $candidate = $command.Source }
    }
    if (-not $candidate -or -not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
        throw "找不到 vips.exe。请用 -VipsPath 指定 vips.exe、其所在目录，或安装根（会自动找 <根>\bin\vips.exe）；解压路径与版本要求见 docs/IMAGE-FORMAT-POLICY.md §2。"
    }
    $vips = (Resolve-Path -LiteralPath $candidate).ProviderPath
    $toolDir = Split-Path -Parent $vips
    $header = Join-Path $toolDir "vipsheader.exe"
    if (-not (Test-Path -LiteralPath $header -PathType Leaf)) {
        throw "vipsheader.exe 必须与 vips.exe 同目录，未在 $toolDir 找到。不允许跨目录拼凑两个版本。"
    }
    return [pscustomobject]@{ Vips = $vips; Header = (Resolve-Path -LiteralPath $header).ProviderPath; Dir = $toolDir }
}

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

function Write-Log([string]$Message, [string]$Level = "INFO", [string]$Event = "log", [hashtable]$Data = $null) {
    $now = Get-Date
    $line = "{0} [{1}] {2}" -f $now.ToString("yyyy-MM-dd HH:mm:ss.fff"), $Level, $Message
    Write-Host $line
    Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8
    $record = [ordered]@{
        timestamp = $now.ToString("o")
        runId = $script:RunId
        level = $Level
        event = $Event
        message = $Message
        profile = $Profile
        targetFormat = $TargetFormat
        imagePolicyVersion = $script:ImagePolicyVersion
    }
    if ($Data) { foreach ($key in $Data.Keys) { $record[$key] = $Data[$key] } }
    Add-Content -LiteralPath $script:EventsFile -Value ($record | ConvertTo-Json -Compress -Depth 8) -Encoding UTF8
}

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


function Write-QueueProgress([string]$Stage, [double]$Percent, [hashtable]$Extra = $null) {
    if (-not ($script:QueueActive -and $script:QueueProgressOk -and -not [string]::IsNullOrWhiteSpace($QueueProgressPath))) { return }
    $record = [ordered]@{
        schemaVersion = $script:QueueContractSchemaVersion
        engine      = $script:QueueEngineName
        stage       = $Stage
        percent     = [math]::Round($Percent, 2)
        fps         = $null
        speed       = $null
        etaSeconds  = $null
        encoder     = $null
        sourceBytes = $null
        outputBytes = $null
        timestampUtc = (Get-Date).ToUniversalTime().ToString("o")
        jobId       = $QueueJobId
    }
    if ($Extra) { foreach ($key in $Extra.Keys) { $record[$key] = $Extra[$key] } }
    try {
        [IO.File]::AppendAllText($QueueProgressPath, (($record | ConvertTo-Json -Compress) + "`n"), [Text.UTF8Encoding]::new($false))
    } catch {
        $script:QueueProgressOk = $false
        Write-Log "队列进度写入失败，后续不再上报：$($_.Exception.Message)" "WARN" "queue-progress-write-failed" @{ stage = $Stage; path = $QueueProgressPath }
    }
}

function Get-QueueFileResults {
    # 逐文件结果（V3.26.2）：队列把一个批量段合并成一次 -InputListPath 调用时，批次级
    # status 说不清每张图的结局。字段与 CSV 报表同源（$script:Rows），不另立口径；
    # 状态必须用 Status 而不是 Reason——"跳过"与"失败"只差在这里（与视频/音频同一契约）。
    return @($script:Rows | ForEach-Object {
        # 只有"本次确实发布了"或"复用已有产物"才有可打开的产物路径；
        # SKIPPED_NOT_SMALLER 等行里的 Dest 只是计划落点，文件并不存在，不能当产物报给队列。
        $hasOutput = $_.Status -in @("SUCCESS", "SKIPPED_EXISTS")
        [ordered]@{
            path            = [string]$_.Source
            status          = [string]$_.Status
            output          = if ($hasOutput) { [string]$_.Dest } else { "" }
            skipReason      = [string]$_.Reason
            validationLevel = [string]$_.ValidationLevel
        }
    })
}

function Write-ImageFileDone([object]$Row, [int]$Index, [int]$Total) {
    # V3.27.0：逐文件结局。worker 模式下不传队列四参数，只有父进程会走到这里。
    if (-not $script:QueueActive) { return }
    if ([string]$Row.Reason -eq "队列请求取消") { return }
    $hasOutput = $Row.Status -in @("SUCCESS", "SKIPPED_EXISTS")
    Write-QueueProgress "file-done" 100 @{
        source          = [string]$Row.Source
        index           = [int]$Index
        total           = [int]$Total
        status          = [string]$Row.Status
        skipReason      = [string]$Row.Reason
        output          = if ($hasOutput) { [string]$Row.Dest } else { "" }
        validationLevel = [string]$Row.ValidationLevel
    }
}

function Write-QueueResult([int]$ExitCode, [string]$Status, [string]$Output, [string]$SkipReason = "", [string]$ManifestPath = "", [string]$ValidationLevel = "", [object[]]$Files = $null) {
    if (-not ($script:QueueActive -and -not [string]::IsNullOrWhiteSpace($QueueResultPath))) { return }
    $record = [ordered]@{
        schemaVersion   = $script:QueueContractSchemaVersion
        engine          = $script:QueueEngineName
        exitCode        = $ExitCode
        status          = $Status
        output          = $Output
        skipReason      = $SkipReason
        manifestPath    = $ManifestPath
        validationLevel = $ValidationLevel
        jobId           = $QueueJobId
        runId           = $script:RunId
    }
    # 可选字段：V3.26.1 及更早的读取方忽略 files；单文件运行也会带（长度 1）。
    if ($null -ne $Files) { $record["files"] = @($Files) }
    try {
        $tmp = $QueueResultPath + ".tmp"
        [IO.File]::WriteAllText($tmp, ($record | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
        Move-Item -LiteralPath $tmp -Destination $QueueResultPath -Force
    } catch {
        Write-Log "队列结果写入失败：$($_.Exception.Message)" "WARN" "queue-result-write-failed" @{ path = $QueueResultPath }
    }
}


function Enter-KeepAwake {
    # 与视频侧同一实现：Windows 的空闲睡眠不看 CPU 负载，图片归档批次同样会跑数小时，
    # 无值守的整夜批次会被挂起在某个文件中间。ES_SYSTEM_REQUIRED 只挡睡眠，不挡关屏。
    try {
        if (-not ("FbeNative.Power" -as [type])) {
            Add-Type -Namespace "FbeNative" -Name "Power" -MemberDefinition '[DllImport("kernel32.dll", SetLastError = true)] public static extern uint SetThreadExecutionState(uint esFlags);'
        }
        $requested = [FbeNative.Power]::SetThreadExecutionState([uint32]"0x80000001")
        if ($requested -eq 0) {
            Write-Log "防休眠请求被系统拒绝（SetThreadExecutionState 返回 0）；整夜批次可能被空闲睡眠挂起，建议把电源计划的“睡眠”设为从不" "WARN" "keep-awake-failed" @{}
            return $false
        }
        Write-Log "已请求禁止系统休眠（ES_CONTINUOUS|ES_SYSTEM_REQUIRED），批次结束后恢复" "INFO" "keep-awake-on" @{}
        return $true
    } catch {
        Write-Log "防休眠请求失败（已忽略）：$($_.Exception.Message)" "DEBUG" "swallowed-exception" @{ context = "keep-awake" }
        return $false
    }
}


function Exit-KeepAwake([bool]$Active) {
    if (-not $Active) { return }
    $script:KeepAwake = $false
    try {
        [void][FbeNative.Power]::SetThreadExecutionState([uint32]"0x80000000")
        Write-Log "已恢复系统默认休眠策略" "INFO" "keep-awake-off" @{}
    } catch {
        Write-Log "恢复休眠策略失败（已忽略）：$($_.Exception.Message)" "DEBUG" "swallowed-exception" @{ context = "keep-awake-restore" }
    }
}


function Release-OutputMutex {
    # 幂等释放：只在真正持有锁时 Release，Dispose 之后把状态清掉，重复调用是空操作。
    # 放在批次主体的 finally 里调用，任何出口（空输入、-WhatIf、预检抛错、Ctrl+C）都会走到。
    if ($script:MutexAcquired -and $null -ne $script:Mutex) {
        try { [void]$script:Mutex.ReleaseMutex() } catch {}
    }
    if ($null -ne $script:Mutex) {
        try { $script:Mutex.Dispose() } catch {}
        $script:Mutex = $null
    }
    # source 模式的按输入根锁：只释放确实拿到的那些（没拿到时 WaitOne 失败、不持有）。
    foreach ($entry in $script:ExtraMutexes) {
        try { [void]$entry.Mutex.ReleaseMutex() } catch {}
        try { $entry.Mutex.Dispose() } catch {}
    }
    $script:ExtraMutexes.Clear()
    $script:MutexAcquired = $false
}

function Get-SourceRootMutexSuffix([string]$Path) {
    # 路径先规范化（大小写 + 尾分隔符），否则 D:\a 与 D:\a\ 会得到两把不同的锁，
    # 两个实例就能同时进同一个源树。哈希沿用输出根互斥量的同一套（Get-StringSha256，SHA-256 取前 32 位）。
    $normalized = [IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
    return (Get-StringSha256 $normalized.ToLowerInvariant()).Substring(0, 32)
}

function Initialize-SourceRootMutexes {
    # V3.29.28：source 模式以前完全不抢锁，两个实例跑同一源树会互相覆盖产物与清单。
    # 现在按"每个输入根一把锁"：重叠根（D:\a 与 D:\a\sub）必然在 D:\a 这把锁上撞车，
    # 正是要拦的情况。降级规则与输出根互斥量一致，但要注意方向：
    #   - 创建 Global 对象本身失败（无权限/命名空间不可用）→ 退到 Local；
    #   - Global 创建成功但 WaitOne 拿不到 → 确实有别的实例，直接判占用，**不许**退到 Local 蒙混。
    # 返回 $true 表示全部拿到；拿不到时把撞车的源根写进 $script:MutexName 便于日志。
    foreach ($spec in $script:InputSpecs) {
        $suffix = Get-SourceRootMutexSuffix $spec.Path
        $owned = $null
        $blocked = $false
        foreach ($scope in @("Global", "Local")) {
            $candidate = "{0}\ffmpeg-batch-encoder-image-src-{1}" -f $scope, $suffix
            $mutex = $null
            try {
                $mutex = New-Object Threading.Mutex($false, $candidate)
            } catch {
                # 只有"创建/打开不了"才降级；有了对象就拿到的结论说话。
                continue
            }
            $got = $false
            try {
                if ($mutex.WaitOne(0)) { $got = $true }
            } catch [System.Threading.AbandonedMutexException] {
                # 上一个实例被强杀：所有权已经交给我们（与输出根互斥量同一处理）。
                $got = $true
                Write-Log "源根互斥量处于 abandoned 状态，已接管继续：$($spec.Path)" "WARN" "mutex-abandoned-adopted" @{ mutex = $candidate; sourceRoot = $spec.Path }
            }
            if ($got) {
                $owned = [pscustomobject]@{ Mutex = $mutex; Name = $candidate }
                break
            }
            try { $mutex.Dispose() } catch {}
            $blocked = $true
            break
        }
        if ($null -eq $owned) {
            $script:MutexName = "source-root:$($spec.Path)"
            if (-not $blocked) {
                Write-Log "拿不到源根互斥量对象（Global 与 Local 都建不出来），按占用处理：$($spec.Path)" "WARN" "mutex-unavailable" @{ sourceRoot = $spec.Path }
            }
            return $false
        }
        $script:ExtraMutexes.Add($owned)
    }
    return $true
}

# ---------------------------------------------------------------------------
# 原生调用：ArgumentList + 双流捕获 + 进程树超时终止。
# 不走 PowerShell 的 2>：输出目录里带 [ ] 时会被当通配符（视频侧踩过，见 REVIEW-HISTORY V3.8.5）。
# ---------------------------------------------------------------------------
function Invoke-VipsNative([string[]]$Arguments, [string]$LogPath, [int]$TimeoutSeconds = 0) {
    # worker 模式强制单线程：并发靠进程数，不靠线程数（多线程只会同时抬高内存与 CPU 争抢）。
    $all = @()
    if ($script:VipsConcurrency -gt 0) { $all += "--vips-concurrency=$($script:VipsConcurrency)" }
    $all += $Arguments
    # V3.29.8：捕获统一走 lib\Fbe.Common.ps1（Invoke-CapturedNative），stderr 边跑边落盘，
    # 不再用 ReadToEndAsync 把全部标准错误堆在内存里等到进程退出。
    $captured = Invoke-CapturedNative -FilePath $script:Vips -Arguments $all -TimeoutSeconds $TimeoutSeconds -Stage 'vips' -DrainMilliseconds 5000
    if ($captured.Killed) {
        $killContext = if ($captured.KillReason -eq 'cancel') { 'vips-cancel-kill' } else { 'vips-timeout-kill' }
        $killEvent = @{ command = ('vips ' + ($Arguments -join ' ')); waitedMilliseconds = $captured.WaitedMilliseconds; settled = $captured.KilledSettled }
        Write-Log ("进程 {0} 毫秒内未退出，强制终止（{1}）" -f $captured.WaitedMilliseconds, $killContext) "WARN" "process-kill-timeout" $killEvent
        if (-not $captured.KilledSettled) {
            Write-Log ("强制终止后 10 秒仍未退出（{0}），放弃等待并交回调用方" -f $killContext) "ERROR" "process-kill-unreaped" $killEvent
        }
    }
    if (-not $captured.OutputComplete) {
        Write-Log ("stdout 未在排空上限内取全，vips 输出可能不完整（{0}）" -f ('vips ' + ($Arguments -join ' '))) "WARN" "native-stdout-truncated" @{ exitCode = $captured.ExitCode }
    }
    if (-not [string]::IsNullOrWhiteSpace($LogPath)) {
        $header = "`n--- vips " + ($Arguments -join " ") + "`n"
        Add-Content -LiteralPath $LogPath -Value $header -Encoding UTF8
        if (-not [string]::IsNullOrEmpty($captured.Output)) { Add-Content -LiteralPath $LogPath -Value $captured.Output -Encoding UTF8 }
        if (-not [string]::IsNullOrEmpty($captured.Error)) { Add-Content -LiteralPath $LogPath -Value $captured.Error -Encoding UTF8 }
    }
    return [pscustomobject]@{
        ExitCode = $captured.ExitCode
        Output = $captured.Output
        Error = $captured.Error
        TimedOut = $captured.TimedOut
    }
}

function Invoke-VipsHeader([string[]]$Arguments, [int]$TimeoutSeconds = 60) {
    $captured = Invoke-CapturedNative -FilePath $script:VipsHeader -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds -Stage 'vipsheader' -DrainMilliseconds 5000
    if ($captured.Killed) {
        $killContext = if ($captured.KillReason -eq 'cancel') { 'vipsheader-cancel-kill' } else { 'vipsheader-timeout-kill' }
        $killEvent = @{ command = ('vipsheader ' + ($Arguments -join ' ')); waitedMilliseconds = $captured.WaitedMilliseconds; settled = $captured.KilledSettled }
        Write-Log ("进程 {0} 毫秒内未退出，强制终止（{1}）" -f $captured.WaitedMilliseconds, $killContext) "WARN" "process-kill-timeout" $killEvent
        if (-not $captured.KilledSettled) {
            Write-Log ("强制终止后 10 秒仍未退出（{0}），放弃等待并交回调用方" -f $killContext) "ERROR" "process-kill-unreaped" $killEvent
        }
    }
    if (-not $captured.OutputComplete) {
        Write-Log ("stdout 未在排空上限内取全，vipsheader 输出可能不完整（{0}）" -f ('vipsheader ' + ($Arguments -join ' '))) "WARN" "native-stdout-truncated" @{ exitCode = $captured.ExitCode }
    }
    return [pscustomobject]@{
        ExitCode = $captured.ExitCode
        Output = $captured.Output
        Error = $captured.Error
        TimedOut = $captured.TimedOut
    }
}
# ---------------------------------------------------------------------------
# 格式识别：只认魔数，扩展名只用于初筛（plan §4.1 "扩展名与内容不一致 → SKIPPED_FORMAT_MISMATCH"）
# ---------------------------------------------------------------------------
function Test-TgaFooterSignature([string]$Path) {
    # TGA 2.0 在文件尾 18 字节写 "TRUEVISION-XFILE.\0"；老式 TGA 没有签名。
    $stream = $null
    try {
        $stream = [IO.File]::OpenRead($Path)
        if ($stream.Length -lt 26) { return $false }
        [void]$stream.Seek(-26, [IO.SeekOrigin]::End)
        $buffer = New-Object byte[] 26
        [void]$stream.Read($buffer, 0, 26)
        $text = [Text.Encoding]::GetEncoding(28591).GetString($buffer, 0, 17)
        return $text.StartsWith("TRUEVISION-XFILE")
    } catch {
        return $false
    } finally {
        if ($stream) { $stream.Dispose() }
    }
}

function Test-SvgSignature([string]$Path) {
    $stream = $null
    try {
        $stream = [IO.File]::OpenRead($Path)
        $length = [int][math]::Min(2048, $stream.Length)
        if ($length -le 0) { return $false }
        $buffer = New-Object byte[] $length
        [void]$stream.Read($buffer, 0, $length)
        $text = [Text.Encoding]::UTF8.GetString($buffer).TrimStart([char]0xFEFF, ' ', "`t", "`r", "`n")
        if (-not $text.StartsWith("<")) { return $false }
        return ($text -match '(?i)<svg[\s>]')
    } catch {
        return $false
    } finally {
        if ($stream) { $stream.Dispose() }
    }
}

function Get-MagicFormat([string]$Path) {
    $stream = $null
    try {
        $stream = [IO.File]::OpenRead($Path)
        $buffer = New-Object byte[] 32
        $read = $stream.Read($buffer, 0, $buffer.Length)
        if ($read -lt 12) { return "UNKNOWN" }
        if ($buffer[0] -eq 0xFF -and $buffer[1] -eq 0xD8 -and $buffer[2] -eq 0xFF) { return "JPEG" }
        if ($buffer[0] -eq 0x89 -and $buffer[1] -eq 0x50 -and $buffer[2] -eq 0x4E -and $buffer[3] -eq 0x47) { return "PNG" }
        if ($buffer[0] -eq 0x47 -and $buffer[1] -eq 0x49 -and $buffer[2] -eq 0x46) { return "GIF" }
        if ($buffer[0] -eq 0x42 -and $buffer[1] -eq 0x4D) { return "BMP" }
        if (($buffer[0] -eq 0x49 -and $buffer[1] -eq 0x49 -and $buffer[2] -eq 0x2A) -or ($buffer[0] -eq 0x4D -and $buffer[1] -eq 0x4D -and $buffer[3] -eq 0x2A)) { return "TIFF" }
        if ($buffer[0] -eq 0x52 -and $buffer[1] -eq 0x49 -and $buffer[2] -eq 0x46 -and $buffer[3] -eq 0x46 -and
            $buffer[8] -eq 0x57 -and $buffer[9] -eq 0x45 -and $buffer[10] -eq 0x42 -and $buffer[11] -eq 0x50) { return "WebP" }
        if ($buffer[0] -eq 0xFF -and $buffer[1] -eq 0x0A) { return "JXL" }
        # ISO-BMFF: 4 字节长度 + 'ftyp' + brand
        if ($buffer[4] -eq 0x66 -and $buffer[5] -eq 0x74 -and $buffer[6] -eq 0x79 -and $buffer[7] -eq 0x70) {
            $brand = [Text.Encoding]::ASCII.GetString($buffer, 8, 4)
            if ($brand -in @("avif","avis")) { return "AVIF" }
            if ($brand -in @("heic","heix","hevc","mif1","msf1")) { return "HEIC" }
            return "ISOBMFF"
        }
        if ($buffer[0] -eq 0x25 -and $buffer[1] -eq 0x50 -and $buffer[2] -eq 0x44 -and $buffer[3] -eq 0x46) { return "PDF" }
        # PSD: '8BPS'
        if ($buffer[0] -eq 0x38 -and $buffer[1] -eq 0x42 -and $buffer[2] -eq 0x50 -and $buffer[3] -eq 0x53) { return "PSD" }
        # TGA 没有文件头魔数，标准做法是看文件尾 18 字节的签名；无签名时按 UNKNOWN 处理。
        if ($Path -match '(?i)\.tga$' -and (Test-TgaFooterSignature $Path)) { return "TGA" }
        # SVG 是文本：允许 BOM/XML 声明/注释在 <svg 之前，所以在文件开头 2 KB 里嗅探。
        if ($buffer[0] -eq 0x3C -or ($buffer[0] -eq 0xEF -and $buffer[1] -eq 0xBB)) {
            if (Test-SvgSignature $Path) { return "SVG" }
        }
        return "UNKNOWN"
    } catch {
        return "UNKNOWN"
    } finally {
        if ($stream) { $stream.Dispose() }
    }
}

function Test-SourceFileComplete {
    # 结构性完整性检查：只看"文件尾部该有的结束标记在不在"，不解码。
    # 起因：截断到 60% 的 JPEG 会被 libvips 容错解码（缺的区域补灰），产物能过完整解码验证，
    # 于是归档里会静默出现"能读但下半截是灰的"图。默认不启用（保持历史行为），
    # 用 -RequireCompleteFile 显式打开后，这类源直接判 FAILED，不进编码。
    param([string]$Path, [string]$Magic)

    $tailSize = 65536
    $tail = $null
    try {
        $stream = [IO.File]::OpenRead($Path)
        try {
            $length = [int][math]::Min($tailSize, $stream.Length)
            $stream.Seek(-$length, [IO.SeekOrigin]::End) | Out-Null
            $tail = New-Object byte[] $length
            $read = 0
            while ($read -lt $length) {
                $n = $stream.Read($tail, $read, $length - $read)
                if ($n -le 0) { break }
                $read += $n
            }
        } finally {
            $stream.Dispose()
        }
    } catch {
        # fail-closed：打开 -RequireCompleteFile 就是"源不可信就不产出"。读不动（权限、坏扇区、
        # 网络共享掉线、正被别的进程写）与"尾部没有结束标记"一样不可信，这里必须判不完整并写明原因。
        # 历史实现在这个分支 return $true（fail-open），等于让门禁在最需要它的时候静默放过。
        return [pscustomobject]@{ Complete = $false; Reason = "源文件尾部无法读取（$($_.Exception.Message)），按 -RequireCompleteFile 判为不完整" }
    }

    switch ($Magic) {
        "JPEG" {
            # JPEG 以 FF D9 结束；有的写入器会在 EOI 后追加字节（缩略图、厂商私有段），所以扫尾部而不是只看最后两字节。
            for ($i = $tail.Length - 2; $i -ge 0; $i--) {
                if ($tail[$i] -eq 0xFF -and $tail[$i + 1] -eq 0xD9) {
                    return [pscustomobject]@{ Complete = $true; Reason = "" }
                }
            }
            return [pscustomobject]@{ Complete = $false; Reason = "缺少 JPEG 结束标记（FF D9），文件被截断" }
        }
        "PNG" {
            # 只找 ASCII "IEND" 会误判：IDAT 压缩流里可能恰好出现这四个字节。IEND 是长度 0 的块，
            # 后面紧跟固定 CRC AE 42 60 82，所以按"IEND + CRC"这八个字节扫尾部，才算结构校验。
            $signature = [byte[]](0x49,0x45,0x4E,0x44,0xAE,0x42,0x60,0x82)
            for ($i = $tail.Length - $signature.Length; $i -ge 0; $i--) {
                $hit = $true
                for ($k = 0; $k -lt $signature.Length; $k++) {
                    if ($tail[$i + $k] -ne $signature[$k]) { $hit = $false; break }
                }
                if ($hit) { return [pscustomobject]@{ Complete = $true; Reason = "" } }
            }
            return [pscustomobject]@{ Complete = $false; Reason = "缺少 PNG IEND 块（含固定 CRC），文件被截断" }
        }
        "WebP" {
            # RIFF 头里的长度必须与实际文件长度一致（+8 字节头）；不一致说明写到一半断了。
            $stream = [IO.File]::OpenRead($Path)
            try {
                $header = New-Object byte[] 8
                $read = $stream.Read($header, 0, 8)
                $declared = if ($read -eq 8) { [BitConverter]::ToUInt32($header, 4) } else { 0 }
                $actual = [int64]$stream.Length
            } finally {
                $stream.Dispose()
            }
            if ($declared -gt 0 -and ($declared + 8) -eq $actual) { return [pscustomobject]@{ Complete = $true; Reason = "" } }
            return [pscustomobject]@{ Complete = $false; Reason = "RIFF 声明长度与实际不符（声明 $declared、实际 $($actual - 8)），文件被截断" }
        }
        # GIF 分支已删除：GIF 不在 SupportedSourceFormats 里，编码前就在"格式不支持"那一关被
        # SKIPPED_UNSUPPORTED_FORMAT 拦下，这里的 0x3B 检查从来不可能执行到（V3.12.0 的覆盖声明是空转）。
        default {
            # TIFF / BMP / AVIF 没有统一的尾部结束标记（TIFF 靠 IFD 链、BMP 靠头里的字节数字段），
            # 不做结构校验是已知边界；这些格式的截断由后续 vips 探测/完整解码验证兜底。
            return [pscustomobject]@{ Complete = $true; Reason = "" }
        }
    }
}

function Test-PngHasAnimationControl([string]$Path) {
    # APNG 的 acTL 出现在第一个 IDAT 之前；按 PNG chunk 结构（长度 4 + 类型 4 + 数据 + CRC 4）
    # 逐个类型判定，最多走到第一个 IDAT 就停。
    # 不能像早期实现那样在 8 KB 文本里 Contains("acTL")：tEXt/iTXt 里出现这四个字符就会把普通
    # PNG 误判成动图而整张跳过（libvips 8.18.8 看不到 acTL，只能自己扫）。
    # V3.29.27 起改成三态 'animated' / 'static' / 'unknown'，并且 fail-closed：
    # 读不出来、结构不认识、1 MB 内还没走到 IDAT —— 一律 'unknown'，调用方按动图跳过。
    # 以前所有异常路径 return $false，等于把"没看懂"当成"静态"，正好放过它存在的意义。
    $stream = $null
    try {
        $stream = [IO.File]::OpenRead($Path)
        $header = New-Object byte[] 8
        if ($stream.Read($header, 0, 8) -ne 8) { return 'unknown' }
        if ($header[0] -ne 0x89 -or $header[1] -ne 0x50 -or $header[2] -ne 0x4E -or $header[3] -ne 0x47) { return 'unknown' }
        $offset = 8
        while ($offset -lt 1048576) {
            $chunkHeader = New-Object byte[] 8
            if ($stream.Read($chunkHeader, 0, 8) -ne 8) { return 'unknown' }
            $length = [System.Net.IPAddress]::NetworkToHostOrder([BitConverter]::ToInt32($chunkHeader, 0))
            $type = [Text.Encoding]::ASCII.GetString($chunkHeader, 4, 4)
            if ($type -eq "acTL") { return 'animated' }
            if ($type -eq "IDAT" -or $type -eq "IEND") { return 'static' }
            if ($length -lt 0 -or $length -gt 8388608) { return 'unknown' }
            [void]$stream.Seek([int64]$length + 4, [IO.SeekOrigin]::Current)
            $offset += 12 + $length
        }
        # 前 1 MB 全是元数据块：acTL 可能还在后面，不能判静态。
        return 'unknown'
    } catch {
        return 'unknown'
    } finally {
        if ($stream) { $stream.Dispose() }
    }
}

function Convert-EnumToken([string]$Value) {
    if ($Value -match 'VIPS_[A-Z_]+_([A-Za-z0-9]+)\s*\)') { return $Matches[1].ToLowerInvariant() }
    return $Value.Trim().ToLowerInvariant()
}

function Get-RequiredOutputBytes([long]$SourceBytes) {
    # 输出卷预检口径（V3.29.27）：图片产物按"源的 60%"估——优化型编码正常不会比原图大，
    # 个别变大的是收益门槛与 -Overwrite 各自的事；再留 512 MB 给日志/清单/CSV/临时文件。
    $scaled = [long][math]::Ceiling([double]$SourceBytes * $script:OutputBytesRatio)
    return [long][math]::Max($script:PeakFloorBytes, $scaled)
}

function Get-OutputFreeBytes([string]$Path) {
    # 输出卷可用字节；读不到（UNC、无盘符、权限不足）返回 $null，调用方按"预检不了"处理，
    # 不因为读不到空间就拒绝整批。
    try {
        $full = [IO.Path]::GetFullPath($Path)
        $root = [IO.Path]::GetPathRoot($full)
        if ([string]::IsNullOrWhiteSpace($root)) { return $null }
        if ($root.StartsWith('\\')) { return $null }
        return [long]([IO.DriveInfo]::new($root).AvailableFreeSpace)
    } catch {
        return $null
    }
}

function Get-AlphaFromHeader([string]$Interpretation, [int]$Bands) {
    # libvips 的惯例：alpha 不是一个标签，而是"多出来的 band"。
    # 基础 band 数由色彩解释决定：cmyk=4，单色=1，其余 RGB 类=3。
    $base = 3
    switch ($Interpretation) {
        "cmyk" { $base = 4 }
        "cmykq" { $base = 4 }
        "b-w" { $base = 1 }
        "grey16" { $base = 1 }
        "srgb" { $base = 3 }
        "rgb16" { $base = 3 }
        "scrgb" { $base = 3 }
        "multiband" { $base = $Bands }
        default { $base = $Bands }
    }
    return ($Bands -gt $base)
}

function Get-ImageProbe([string]$Path) {
    # 一次 vipsheader -a 拿到全部字段：逐字段 -f 要 6-7 次进程启动（28.6 ms/次），
    # 上千张小图会白花两分钟。-a 对二进制字段只输出"N bytes of binary data"，
    # 不会把 ICC/EXIF 的几 MB 内容倒进 PowerShell 字符串（这一点已实测）。
    $result = Invoke-VipsHeader @("-a", $Path) 60
    if ($result.TimedOut) {
        return [pscustomobject]@{ Ok = $false; Error = "vipsheader 超时"; Path = $Path }
    }
    if ($result.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; Error = (($result.Error -split "`n" | Where-Object { $_ -match '\S' } | Select-Object -First 3) -join " ").Trim(); Path = $Path }
    }
    $fields = @{}
    foreach ($line in ($result.Output -split "`r?`n")) {
        if ($line -match '^([A-Za-z0-9_\-]+):\s?(.*)$') {
            $key = $Matches[1]
            $value = $Matches[2]
            if (-not $fields.ContainsKey($key)) { $fields[$key] = $value }
        }
    }
    if (-not $fields.ContainsKey("width") -or -not $fields.ContainsKey("height")) {
        return [pscustomobject]@{ Ok = $false; Error = "vipsheader 未返回宽高"; Path = $Path }
    }
    $bands = 0
    [void][int]::TryParse([string]$fields["bands"], [ref]$bands)
    $interpretation = Convert-EnumToken ([string]$fields["interpretation"])
    # 注意命名：这是"每样本的位深类型"（uchar/ushort/float），不是容器格式（JPEG/PNG）。
    # 早期版本把它叫 Format 并与目标格式比较，导致所有文件都被判"类型不符"。
    $bandFormat = Convert-EnumToken ([string]$fields["format"])
    $orientation = 1
    if ($fields.ContainsKey("orientation")) { [void][int]::TryParse([string]$fields["orientation"], [ref]$orientation) }
    $pages = 1
    if ($fields.ContainsKey("n-pages")) {
        $parsedPages = 0
        if ([int]::TryParse([string]$fields["n-pages"], [ref]$parsedPages)) { $pages = $parsedPages }
    }
    return [pscustomobject]@{
        Ok = $true
        Path = $Path
        Width = [int]$fields["width"]
        Height = [int]$fields["height"]
        Bands = $bands
        BandFormat = $bandFormat
        Interpretation = $interpretation
        Orientation = $orientation
        Pages = $pages
        Loader = [string]$fields["vips-loader"]
        HasIcc = $fields.ContainsKey("icc-profile-data")
        HasAlpha = (Get-AlphaFromHeader $interpretation $bands)
        Error = ""
    }
}

function Get-LongEdge([int]$Width, [int]$Height) {
    if ($Width -ge $Height) { return $Width }
    return $Height
}

# ---------------------------------------------------------------------------
# 输出映射与碰撞预检：Get-ImageOutputTarget 是唯一推导入口。
# ---------------------------------------------------------------------------
function Get-ImageTargetFormat([string]$SourceFormat, [string]$Requested) {
    if ($Requested -ne "Source") { return $Requested }
    # TIFF/BMP 没有对应的输出档（不做 tiffsave/bmpsave，何况 BMP 也不适合当归档格式）：
    # 默认落到 PNG，无损；要别的格式就显式给 -TargetFormat JPEG/PNG/WebP。
    if ($SourceFormat -in @("TIFF","BMP")) { return "PNG" }
    # AVIF 是有损源且没有可用的无损写端：默认落 JPEG（体量可控），
    # 想保住解码后的像素就显式 -TargetFormat PNG（会显著变大，报表记 LargerThanSource）。
    if ($SourceFormat -eq "AVIF") { return "JPEG" }
    return $SourceFormat
}

function Get-OutputExtension([string]$ImageFormat) {
    switch ($ImageFormat) {
        "JPEG" { return ".jpg" }
        "PNG" { return ".png" }
        "WebP" { return ".webp" }
        default { return "" }
    }
}

function Get-ImageOutputTarget([object]$Item) {
    $base = [IO.Path]::GetFileNameWithoutExtension($Item.File.Name)
    $extension = Get-OutputExtension $Item.TargetFormat
    if ($OutputMode -eq "source") {
        # 源目录模式：产物落在源文件父目录，命名 <base>.optimized.<target-ext>，
        # 与视频引擎的 <base>.hevc.mp4 同一思路（PRD §5.2 命名表）。
        $destDir = Split-Path -Parent $Item.File.FullName
        $dest = Join-Path $destDir ($base + ".optimized" + $extension)
    } else {
        $relativeDir = Split-Path -Parent $Item.RelativePath
        $destDir = if ([string]::IsNullOrWhiteSpace($relativeDir)) {
            Join-Path $script:OutputRoot $Item.Label
        } else {
            Join-Path (Join-Path $script:OutputRoot $Item.Label) $relativeDir
        }
        $dest = Join-Path $destDir ($base + $extension)
    }
    return [pscustomobject]@{
        Base = $base
        DestDir = $destDir
        Dest = $dest
        Partial = ($dest + ".partial" + $extension)
        TempPrefix = ($dest + ".partial")
    }
}

function Assert-NoOutputCollision([object[]]$Items) {
    $seen = [System.Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
    $collisions = New-Object System.Collections.Generic.List[object]
    foreach ($item in $Items) {
        if ($null -eq $item) { continue }
        $target = Get-ImageOutputTarget $item
        $key = [IO.Path]::GetFullPath($target.Dest)
        $first = $null
        if ($seen.TryGetValue($key, [ref]$first)) {
            $collisions.Add([pscustomobject]@{ Output = $target.Dest; First = $first.File.FullName; Second = $item.File.FullName })
        } else {
            $seen[$key] = $item
        }
    }
    if ($collisions.Count -eq 0) { return }
    foreach ($collision in $collisions) {
        Write-Log "输出路径冲突：$($collision.First) 与 $($collision.Second) 都会写到 $($collision.Output)" "ERROR" "output-path-collision" @{ output=$collision.Output; firstSource=$collision.First; secondSource=$collision.Second }
    }
    $details = ($collisions | Select-Object -First 10 | ForEach-Object { "$($_.First) / $($_.Second) -> $($_.Output)" }) -join "；"
    throw "发现 $($collisions.Count) 组输出路径冲突，批次在任何编码前终止（不自动改名，-Overwrite 也不放行）：$details"
}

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
function Get-SaveArguments([string]$ImageFormat, [string]$InputPathForSave, [string]$OutputPathForSave) {
    $profileNode = Get-ObjectField $script:ActiveProfile $ImageFormat.ToLowerInvariant() $null
    if ($null -eq $profileNode) { throw "image-profiles.json 的 '$Profile' 缺少 '$($ImageFormat.ToLowerInvariant())' 节点。" }
    $arguments = New-Object System.Collections.Generic.List[string]
    switch ($ImageFormat) {
        "JPEG" {
            $arguments.Add("jpegsave")
            $arguments.Add($InputPathForSave)
            $arguments.Add($OutputPathForSave)
            $quality = if ($Quality -gt 0) { $Quality } else { [int](Get-ObjectField $profileNode "Q" 85) }
            $arguments.Add("--Q"); $arguments.Add([string]$quality)
        }
        "PNG" {
            $arguments.Add("pngsave")
            $arguments.Add($InputPathForSave)
            $arguments.Add($OutputPathForSave)
            $compression = [int](Get-ObjectField $profileNode "compression" 6)
            $arguments.Add("--compression"); $arguments.Add([string]$compression)
        }
        "WebP" {
            $arguments.Add("webpsave")
            $arguments.Add($InputPathForSave)
            $arguments.Add($OutputPathForSave)
            $lossless = [bool](Get-ObjectField $profileNode "lossless" $false)
            if ($lossless) {
                $arguments.Add("--lossless")
            } else {
                $quality = if ($Quality -gt 0) { $Quality } else { [int](Get-ObjectField $profileNode "Q" 82) }
                $arguments.Add("--Q"); $arguments.Add([string]$quality)
            }
            $arguments.Add("--effort"); $arguments.Add([string][int](Get-ObjectField $profileNode "effort" 4))
            if ([bool](Get-ObjectField $profileNode "exact" $false)) { $arguments.Add("--exact") }
        }
        default { throw "不支持的目标格式：$ImageFormat" }
    }
    # keep 必须显式：默认值属于实现细节，升级后可能变，而"默认变 none"会静默删掉用户的 ICC。
    $arguments.Add("--keep"); $arguments.Add("all")
    return $arguments.ToArray()
}

function Get-JpegPassthrough([string]$ImageFormat) {
    if ($ImageFormat -ne "JPEG") { return $false }
    return [bool](Get-ObjectField (Get-ObjectField $script:ActiveProfile "jpeg" $null) "passthrough" $false)
}

# ---------------------------------------------------------------------------
# Phase 2：清单、策略签名、产物校验、完整解码、CSV
# ---------------------------------------------------------------------------
# V3.29.20：Get-FileSha256 由 lib\Fbe.Common.ps1 提供（三个引擎同一条实现）。

function Get-PolicyDescriptor([string]$ResolvedTargetFormat) {
    # 只放"会改变产物字节"的决策；日志路径、并发等不影响产物的东西不进签名，
    # 否则换个输出目录就会让整库失效。
    return [ordered]@{
        imagePolicyVersion    = $script:ImagePolicyVersion
        profile               = $Profile
        targetFormat          = $ResolvedTargetFormat
        quality               = $(if ($Quality -gt 0) { $Quality } else { 0 })
        maxLongEdge           = $MaxLongEdge
        alphaBackground       = $AlphaBackground.Trim()
        keep                  = "all"
        vipsVersion           = $script:VipsVersion
    }
}

function Get-PolicySignature([string]$ResolvedTargetFormat) {
    $descriptor = Get-PolicyDescriptor $ResolvedTargetFormat
    $canonical = ($descriptor.GetEnumerator() | Sort-Object Key | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ";"
    return Get-StringSha256 $canonical
}

function Get-ManifestPath([string]$Dest) {
    # V3.29.20：与视频/音频同规则——默认 <产物>.image-batch.json；指定 -ManifestDirectory 时集中存放，
    # 文件名 = 产物名 + 产物绝对路径哈希（下一次运行仍能按产物路径找回来）。
    # V3.29.53：命名规则收进 lib\Fbe.Common.ps1（三引擎共用，含长名截断）。
    if ([string]::IsNullOrWhiteSpace($script:ManifestRoot)) { return ($Dest + ".image-batch.json") }
    return (Get-CentralManifestFilePath $script:ManifestRoot $Dest ".image-batch.json")
}

function Get-ExistingManifestPath([string]$Dest) {
    # 读的落点回退：主目录 → 历史主目录（<主目录>\.legacy-dirs.txt，V3.29.53）→ 产物旁旧清单。
    # 只影响"读"：写仍写 Get-ManifestPath 算出的规范位置，避免已有产物被当成无主。
    # V3.29.59：多份历史副本互相矛盾时按未托管处理（§4.5），返回规范位置（不存在）。
    $chain = Get-ManifestChain $script:ManifestRoot $Dest ".image-batch.json"
    $script:ManifestChainState = $chain.State
    $script:ManifestChainConflict = $chain.Detail
    if ($chain.State -eq 'conflict') { return (Get-ManifestPath $Dest) }
    return $chain.Path
}

function Read-ImageManifest([string]$Dest) {
    $path = Get-ExistingManifestPath $Dest
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    try {
        $document = (Get-Content -LiteralPath $path -Raw -Encoding UTF8) | ConvertFrom-Json
        if ($null -eq $document) { return $null }
        return $document
    } catch {
        # 清单读不动等同于没有清单：宁可当 untracked 让用户看见，也不要猜。
        return $null
    }
}

function Write-ImageManifest([string]$Dest, $Record) {
    # V3.29.20：清单原子写走公共实现（编码中崩溃不会留下半截 JSON）。
    Write-JsonFileAtomically -Path (Get-ManifestPath $Dest) -Object $Record -Depth 8
}

function Test-OutputStructure([string]$Path, [string]$ExpectFormat, [int]$ExpectWidth, [int]$ExpectHeight, [long]$ExpectLength) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return [pscustomobject]@{ Ok = $false; Reason = "产物不存在"; Probe = $null }
    }
    $length = (Get-Item -LiteralPath $Path).Length
    if ($length -le 0) { return [pscustomobject]@{ Ok = $false; Reason = "产物为 0 字节"; Probe = $null } }
    if ($ExpectLength -gt 0 -and $length -ne $ExpectLength) {
        return [pscustomobject]@{ Ok = $false; Reason = "产物字节数与清单不符（实际 $length，清单 $ExpectLength）"; Probe = $null }
    }
    $magic = Get-MagicFormat $Path
    if ($magic -ne $ExpectFormat) {
        return [pscustomobject]@{ Ok = $false; Reason = "产物容器格式不符（实际 $magic，期望 $ExpectFormat）"; Probe = $null }
    }
    $probe = Get-ImageProbe $Path
    if (-not $probe.Ok) { return [pscustomobject]@{ Ok = $false; Reason = "产物头不可读：$($probe.Error)"; Probe = $null } }
    if ($probe.Pages -gt 1) { return [pscustomobject]@{ Ok = $false; Reason = "产物变成多页（n-pages=$($probe.Pages)）"; Probe = $probe } }
    if ($ExpectWidth -gt 0 -and ($probe.Width -ne $ExpectWidth -or $probe.Height -ne $ExpectHeight)) {
        return [pscustomobject]@{ Ok = $false; Reason = "产物尺寸与清单不符（实际 $($probe.Width)x$($probe.Height)，清单 ${ExpectWidth}x${ExpectHeight}）"; Probe = $probe }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ""; Probe = $probe }
}

function Invoke-FullDecodeVerify([string]$Path, [string]$LogPath, [int]$TimeoutSeconds) {
    # Phase 0 实测：截断 JPEG 下 vips avg 的退出码仍是 0（只有 WARNING），
    # 必须加 --vips-fatal 才会以 0xC0000409 失败，所以判定只能写"≠0"。
    $result = Invoke-VipsNative @("--vips-fatal", "avg", $Path) $LogPath $TimeoutSeconds
    if ($result.TimedOut) { return [pscustomobject]@{ Ok = $false; Reason = "完整解码超时（$TimeoutSeconds 秒），已终止进程" } }
    if ($result.ExitCode -ne 0) {
        $detail = (($result.Error -split "`n" | Where-Object { $_ -match '\S' } | Select-Object -First 1) -join "").Trim()
        return [pscustomobject]@{ Ok = $false; Reason = "完整解码失败（exit=$($result.ExitCode)）：$detail" }
    }
    return [pscustomobject]@{ Ok = $true; Reason = "" }
}

function ConvertTo-CsvField([object]$Value) {
    $text = if ($null -eq $Value) { "" } else { [string]$Value }
    if ($text -match '[",\r\n]') { return '"' + $text.Replace('"', '""') + '"' }
    return $text
}

function Add-CsvRow([object]$Row) {
    if ([string]::IsNullOrWhiteSpace($script:CsvFile)) { return }
    $fields = @(
        $Row.RelativePath, $Row.Status, $Row.Reason, $Row.Profile, $Row.TargetFormat,
        $Row.SourceBytes, $Row.OutputBytes, $Row.ReductionPercent,
        $Row.SourceWidth, $Row.SourceHeight, $Row.OutputWidth, $Row.OutputHeight,
        $Row.HasAlpha, $Row.Orientation, $Row.ValidationLevel, $Row.LargerThanSource,
        $Row.ElapsedSeconds, $Row.SourceSha256, $Row.FingerprintMode, $Row.Source, $Row.Dest, $Row.Manifest, $Row.VipsLog, $Row.CompletedAt
    )
    $line = (($fields | ForEach-Object { ConvertTo-CsvField $_ }) -join ",") + "`r`n"
    try {
        [IO.File]::AppendAllText($script:CsvFile, $line, $script:CsvEncoding)
    } catch [System.IO.IOException], [System.UnauthorizedAccessException] {
        # 本轮 CSV 被 Excel 之类的程序独占打开时，不能中断整批：切到并列的 fallback 文件，
        # 新文件先写表头，事件里留下两个路径。
        $fallback = "$($script:CsvFile).fallback.csv"
        Write-Log "CSV 写入失败（可能被 Excel 独占打开），本批剩余行改写到 $fallback：$($_.Exception.Message)" "WARN" "csv-write-fallback" @{ csv = $script:CsvFile; fallback = $fallback }
        $script:CsvFile = $fallback
        if (-not (Test-Path -LiteralPath $fallback)) {
            [IO.File]::WriteAllText($fallback, $csvHeader + "`r`n", $script:CsvEncoding)
        }
        [IO.File]::AppendAllText($script:CsvFile, $line, $script:CsvEncoding)
    }
}

function New-Row([object]$Item, [string]$Status, [string]$Reason) {
    return [pscustomobject]@{
        Source = $Item.File.FullName
        RelativePath = $Item.RelativePath
        Status = $Status
        Reason = $Reason
        Dest = ""
        Manifest = ""
        VipsLog = ""
        Profile = $Profile
        SourceBytes = $Item.File.Length
        OutputBytes = 0
        ReductionPercent = 0.0
        SourceWidth = 0
        SourceHeight = 0
        OutputWidth = 0
        OutputHeight = 0
        HasAlpha = $false
        Orientation = 1
        TargetFormat = ""
        SourceSha256 = ""
        FingerprintMode = $ResumeFingerprint
        ValidationLevel = "UNKNOWN"
        LargerThanSource = $false
        ElapsedSeconds = 0.0
        CompletedAt = ""
    }
}

# V3.29.29：探测下放后，"读头失败 / 多帧多页 / 格式白名单"这三道门禁在 Invoke-OneImage 里收口。
# 这些行既要保住判定文案（与下放前父进程一致），也要保住宽高/alpha/方向的记账，
# 否则并发与串行的 CSV 会在"被跳过的行"上出现字段差异。
function New-ProbeGateRow([object]$Item, [object]$Probe, [string]$Status, [string]$Reason, [string]$TargetFormat) {
    $row = New-Row $Item $Status $Reason
    $row.TargetFormat = $TargetFormat
    # 探测成功才有像素信息可记；读头失败时按 New-Row 的默认值（0/false/1）出行。
    if ($null -ne $Probe -and $Probe.Ok) {
        $row.SourceWidth = $Probe.Width
        $row.SourceHeight = $Probe.Height
        $row.HasAlpha = [bool]$Probe.HasAlpha
        $row.Orientation = [int]$Probe.Orientation
    }
    return $row
}

# ---------------------------------------------------------------------------
# 单文件流水线
# ---------------------------------------------------------------------------
function ConvertTo-UtcTicks([object]$Value) {
    # 清单里的时间读回来可能是字符串（原始形态），也可能是 DateTime——PowerShell 7.5 起
    # ConvertFrom-Json 会把 ISO 8601 串自动转成 DateTime，7.0-7.4 不会。两种都必须还原成 ticks
    # 再比较；直接用 [string] 去比 ISO 串会得到随区域设置变化的格式，永远不相等。
    if ($null -eq $Value) { return [long]-1 }
    # 清单把 lastWriteUtcTicks 写成 JSON 整数，PS 7.5+ 的 ConvertFrom-Json 读回成 Int64；
    # 直接当作 ticks 返回，否则下面 [string] 化后 TryParse 会失败、丢掉整条时间戳。
    if ($Value -is [long] -or $Value -is [int]) { return [long]$Value }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime().Ticks }
    $text = [string]$Value
    if ([string]::IsNullOrWhiteSpace($text)) { return [long]-1 }
    $parsed = [datetime]::MinValue
    if ([datetime]::TryParse($text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) {
        return $parsed.ToUniversalTime().Ticks
    }
    return [long]-1
}

function Get-ResumeDecision([string]$Dest, [string]$SourcePath, [string]$PolicySignature) {
    # Phase 2 五态续跑：没有清单 → untracked；清单在但策略/源/产物对不上 → stale/invalid；
    # 全对上 → exists（复用）。只有 -Overwrite 才无条件重压，调用方负责。
    $manifest = Read-ImageManifest $Dest
    if ($null -eq $manifest) {
        if ($script:ManifestChainState -eq 'conflict') {
            # §4.5：多份旧清单互相矛盾 → 不采信任一份，按未托管处理并说清矛盾在哪。
            Write-Log "目标文件的多份来源清单互相矛盾：$($script:ManifestChainConflict)；按未托管处理：$Dest" 'WARN' 'file-skip-manifest-conflict' @{ output=$Dest; detail=$script:ManifestChainConflict }
            return [pscustomobject]@{ Status = "SKIPPED_UNTRACKED_EXISTING"; Reason = "目标已存在，多份旧清单互相矛盾（$($script:ManifestChainConflict)），不采信任一份；确认后加 -ReplaceUntracked"; Manifest = $null; ValidationLevel = "UNKNOWN" }
        }
        return [pscustomobject]@{ Status = "SKIPPED_UNTRACKED_EXISTING"; Reason = "目标已存在但没有清单，无法证明是本源的产物；源目录模式下 -Overwrite 也不覆盖，确认后加 -ReplaceUntracked"; Manifest = $null; ValidationLevel = "UNKNOWN" }
    }
    $schema = 0
    [void][int]::TryParse([string](Get-ObjectField $manifest "schemaVersion" 0), [ref]$schema)
    if ($schema -ne $script:ManifestSchemaVersion) {
        return [pscustomobject]@{ Status = "SKIPPED_UNTRACKED_EXISTING"; Reason = "清单 schemaVersion=$schema，当前版本是 $($script:ManifestSchemaVersion)；按未托管处理"; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
    }
    $recordedSignature = [string](Get-ObjectField $manifest "policySignature" "")
    if ($recordedSignature -ne $PolicySignature) {
        return [pscustomobject]@{ Status = "SKIPPED_STALE_EXISTING"; Reason = "策略、profile 或 vips 版本与清单不同（签名不匹配），需 -Overwrite 重压"; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
    }
    $sourceNode = Get-ObjectField $manifest "source" $null
    if ($null -eq $sourceNode) {
        return [pscustomobject]@{ Status = "SKIPPED_UNTRACKED_EXISTING"; Reason = "清单缺少 source 节点，按未托管处理"; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
    }
    $recordedLength = [long](Get-ObjectField $sourceNode "length" 0)
    $recordedSha = [string](Get-ObjectField $sourceNode "sha256" "")
    # ticks 优先；旧清单没有 ticks 时退回解析 lastWriteTimeUtc。两种都读不到就按"无法证明是本源的
    # 产物"处理——不能拿 [string] 的格式化结果去比 ISO 串，那既丢精度又随区域设置变化。
    $recordedTicks = ConvertTo-UtcTicks (Get-ObjectField $sourceNode "lastWriteUtcTicks" $null)
    if ($recordedTicks -lt 0) { $recordedTicks = ConvertTo-UtcTicks (Get-ObjectField $sourceNode "lastWriteTimeUtc" $null) }
    $info = Get-Item -LiteralPath $SourcePath
    if ($info.Length -ne $recordedLength) {
        return [pscustomobject]@{ Status = "SKIPPED_STALE_EXISTING"; Reason = "源文件大小与清单不符（$($info.Length) vs $recordedLength）"; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
    }
    if ($recordedTicks -lt 0) {
        return [pscustomobject]@{ Status = "SKIPPED_STALE_EXISTING"; Reason = "清单缺少可比较的源时间戳，无法证明是本源的产物；需 -Overwrite 重压"; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
    }
    $mtimeSame = ([long]$info.LastWriteTimeUtc.Ticks -eq [long]$recordedTicks)
    # hash 模式：大小与 mtime 都相同也要比内容——复制、同步、备份还原都能让"旧产物对应新内容"。
    # metadata 模式：只在 mtime 变了时才花一次哈希，用来区分"只是被 touch"与"内容真的改了"。
    if ($ResumeFingerprint -eq "hash" -or -not $mtimeSame) {
        if ([string]::IsNullOrEmpty($recordedSha)) {
            return [pscustomobject]@{ Status = "SKIPPED_STALE_EXISTING"; Reason = "清单没有记录源的 SHA-256，无法验证内容；需 -Overwrite 重压"; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
        }
        $currentSha = Get-FileSha256 $SourcePath
        if ($currentSha -ne $recordedSha) {
            $staleReason = if ($mtimeSame) { "源文件内容变了（大小与修改时间都没变，只有 SHA-256 不同）；旧产物已失效" } else { "源文件内容变了（mtime 与 SHA-256 均不同）；旧产物已失效" }
            return [pscustomobject]@{ Status = "SKIPPED_STALE_EXISTING"; Reason = $staleReason; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
        }
    }
    $outputNode = Get-ObjectField $manifest "output" $null
    if ($null -eq $outputNode) {
        return [pscustomobject]@{ Status = "SKIPPED_UNTRACKED_EXISTING"; Reason = "清单缺少 output 节点，按未托管处理"; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
    }
    $check = Test-OutputStructure $Dest ([string](Get-ObjectField $outputNode "format" "")) ([int](Get-ObjectField $outputNode "width" 0)) ([int](Get-ObjectField $outputNode "height" 0)) ([long](Get-ObjectField $outputNode "length" 0))
    if (-not $check.Ok) {
        return [pscustomobject]@{ Status = "SKIPPED_INVALID_EXISTING"; Reason = "既有产物结构校验不通过：$($check.Reason)"; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
    }
    $verification = Get-ObjectField $manifest "verification" $null
    $fullDecode = [bool](Get-ObjectField $verification "fullDecodeVerified" $false)
    $level = if ($fullDecode) { "FULL_DECODE" } else { "STRUCTURE_ONLY" }
    return [pscustomobject]@{ Status = "SKIPPED_EXISTS"; Reason = "清单与源、策略、产物全部匹配，复用既有产物"; Manifest = $manifest; ValidationLevel = $level }
}

function Remove-TempArtifacts([object]$Item, [object]$Target) {
    foreach ($candidate in @($Target.Partial)) {
        if (Test-Path -LiteralPath $candidate) { Remove-Item -LiteralPath $candidate -Force -ErrorAction SilentlyContinue }
    }
    $prefix = $Target.TempPrefix
    $directory = Split-Path -Parent $prefix
    $leaf = Split-Path -Leaf $prefix
    if (Test-Path -LiteralPath $directory) {
        Get-ChildItem -LiteralPath $directory -File -Filter ($leaf + "*.v") -ErrorAction SilentlyContinue |
            ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-OneImage([object]$Entry, [int]$Index, [int]$Total) {
    $item = $Entry.Item
    $probe = $Entry.Probe
    if ($null -eq $probe) {
        # V3.29.29：探测下放。扫描阶段只做魔数/扩展名/APNG/完整性这类不花钱的判定，
        # 真正处理这个文件的一方（并发模式下是某个 worker）才 vipsheader 一次，于是探测也跟着并行。
        # 依赖探测的三道门禁在这里收口，顺序与文案与下放前的父进程逐字一致：
        # 先"读头失败"，再"多帧多页"（动画 GIF 应该报多帧，而不是笼统的不支持），最后才是格式白名单。
        $probe = Get-ImageProbe $item.File.FullName
        $gateStatus = ""
        $gateReason = ""
        if (-not $probe.Ok) {
            $gateStatus = "FAILED"
            $gateReason = "无法读取图片头：$($probe.Error)"
        } elseif ($probe.Pages -gt 1) {
            $gateStatus = "SKIPPED_ANIMATED_OR_MULTIPAGE"
            $gateReason = "多帧/多页（n-pages=$($probe.Pages)），首版整体跳过"
        } elseif ($script:SupportedSourceFormats -notcontains [string]$Entry.ContainerFormat) {
            $gateStatus = "SKIPPED_UNSUPPORTED_FORMAT"
            $gateReason = "首版不支持 $($Entry.ContainerFormat) 输入（见方案 §4.1）"
        }
        if (-not [string]::IsNullOrEmpty($gateStatus)) {
            $gateRow = New-ProbeGateRow -Item $item -Probe $probe -Status $gateStatus -Reason $gateReason -TargetFormat $Entry.TargetFormat
            if ($gateStatus -eq "FAILED") {
                Write-Log "失败 | $($item.RelativePath)：$gateReason" "ERROR" "file-failed" @{ source = $item.File.FullName; reason = $gateReason }
            } else {
                Write-Log ("跳过 {0}：{1}" -f $item.RelativePath, $gateReason) "WARN" "file-skipped" @{ source = $item.File.FullName; status = $gateStatus }
            }
            return $gateRow
        }
    }
    $target = Get-ImageOutputTarget $item
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $row = New-Row $item "FAILED" ""
    $row.SourceWidth = $probe.Width
    $row.SourceHeight = $probe.Height
    $row.HasAlpha = $probe.HasAlpha
    $row.Orientation = $probe.Orientation
    $row.TargetFormat = $Entry.TargetFormat
    $fileLog = Join-Path $script:VipsLogDir (($item.RelativePath -replace '[\\/]','_') + ".vips.log")
    $row.VipsLog = $fileLog
    $stages = New-Object System.Collections.Generic.List[string]
    $status = "FAILED"
    $reason = ""
    $dest = $target.Dest
    $row.Dest = $dest
    $row.Manifest = Get-ManifestPath $dest
    $policySignature = Get-PolicySignature $Entry.TargetFormat

    try {
        [void][IO.Directory]::CreateDirectory($target.DestDir)

        # 续跑：五态判定（untracked / stale / invalid / exists / 继续处理）。
        # V3.29.20：源目录模式下的无主同名图片即使给了 -Overwrite 也不覆盖（与视频/音频统一），
        # 只有 -ReplaceUntracked 显式放行才进入重新编码分支。
        if ((Test-Path -LiteralPath $dest) -and (
                -not $Overwrite -or
                ($OutputMode -eq "source" -and
                 -not (Test-Path -LiteralPath (Get-ManifestPath $dest)) -and
                 -not $ReplaceUntracked))) {
            $decision = Get-ResumeDecision $dest $item.File.FullName $policySignature
            if ($decision.Status -eq "SKIPPED_EXISTS" -and $VerifyExistingDecode) {
                # -VerifyExistingDecode：对复用的产物强制重做完整解码（不是只补 STRUCTURE_ONLY）。
                # 这样能发现"长度没变但内容被就地改坏"的产物；通过则刷新清单里的验证等级与时间戳。
                $wasFullDecode = ($decision.ValidationLevel -eq "FULL_DECODE")
                $upgrade = Invoke-FullDecodeVerify $dest $fileLog $FileTimeoutSeconds
                if (-not $upgrade.Ok) {
                    $decision = [pscustomobject]@{ Status = "SKIPPED_INVALID_EXISTING"; Reason = "既有产物完整解码失败：$($upgrade.Reason)"; Manifest = $decision.Manifest; ValidationLevel = "STRUCTURE_ONLY" }
                } else {
                    $doc = $decision.Manifest
                    $verification = Get-ObjectField $doc "verification" $null
                    if ($null -ne $verification) {
                        $verification | Add-Member -NotePropertyName fullDecodeVerified -NotePropertyValue $true -Force
                        $verification | Add-Member -NotePropertyName fullDecodeVerifiedAt -NotePropertyValue (Get-Date).ToString("o") -Force
                        $verification | Add-Member -NotePropertyName decodeVerifySkipped -NotePropertyValue $false -Force
                        try { Write-ImageManifest $dest $doc } catch { Write-Log "清单升级写入失败：$($_.Exception.Message)" "WARN" "manifest-upgrade-failed" @{ dest = $dest } }
                    }
                    $upgradeReason = if ($wasFullDecode) { "复用既有产物，本次按 -VerifyExistingDecode 重做完整解码并通过" } else { "复用既有产物，本次补做了完整解码验证并已写入清单" }
                    $decision = [pscustomobject]@{ Status = "SKIPPED_EXISTS"; Reason = $upgradeReason; Manifest = $doc; ValidationLevel = "FULL_DECODE" }
                }
            }
            if ($null -ne $decision) {
                $row.Status = $decision.Status
                $row.Reason = $decision.Reason
                $row.ValidationLevel = $decision.ValidationLevel
                if ($decision.Status -eq "SKIPPED_EXISTS") {
                    $outputNode = Get-ObjectField $decision.Manifest "output" $null
                    if ($null -ne $outputNode) {
                        $row.OutputBytes = [long](Get-ObjectField $outputNode "length" 0)
                        $row.OutputWidth = [int](Get-ObjectField $outputNode "width" 0)
                        $row.OutputHeight = [int](Get-ObjectField $outputNode "height" 0)
                        if ($row.SourceBytes -gt 0 -and $row.OutputBytes -gt 0) {
                            $row.ReductionPercent = [math]::Round((1 - ($row.OutputBytes / [double]$row.SourceBytes)) * 100, 2)
                        }
                    }
                    Write-Log "跳过（已验证复用）：$($item.RelativePath) [$($row.ValidationLevel)]" "INFO" "file-skipped-exists" @{ source=$item.File.FullName; dest=$dest; validationLevel=$row.ValidationLevel }
                } else {
                    Write-Log "跳过（$($decision.Status)）：$($item.RelativePath)：$($decision.Reason)" "WARN" "file-skipped-existing-state" @{ source=$item.File.FullName; dest=$dest; status=$decision.Status }
                }
                return $row
            }
        }

        # graphics + JPEG + 无像素变更 → 直通，不做无意义的重编码
        $needsRotate = ($probe.Orientation -ne 1)
        $resize = $null
        if ($MaxLongEdge -gt 0) {
            $longEdge = Get-LongEdge $probe.Width $probe.Height
            if ($longEdge -gt $MaxLongEdge) {
                $scale = $MaxLongEdge / [double]$longEdge
                $resize = [pscustomobject]@{
                    Width = [int][math]::Max([double]1.0, [math]::Round($probe.Width * $scale))
                    Height = [int][math]::Max([double]1.0, [math]::Round($probe.Height * $scale))
                }
            }
        }
        $needsFlatten = ($Entry.TargetFormat -eq "JPEG" -and $probe.HasAlpha)

        if ((Get-JpegPassthrough $Entry.TargetFormat) -and $Entry.ContainerFormat -eq "JPEG" -and -not $needsRotate -and -not $needsFlatten -and $null -eq $resize) {
            $row.Status = "SKIPPED_POLICY_PASSTHROUGH"
            $row.Reason = "graphics 档的 JPEG 直通策略：不改像素、不重编码，因此不产出新文件"
            Write-Log "跳过（JPEG 直通）：$($item.RelativePath)" "INFO" "file-skipped-passthrough" @{ source=$item.File.FullName }
            return $row
        }

        # 目标格式是"由源推导"出来的 JPEG（例如 AVIF 默认落 JPEG）时，启动期那条
        # "-TargetFormat JPEG 必须给 -AlphaBackground" 的校验不会触发，而 flatten 拿空
        # 底色会退成 libvips 默认黑底——正是工具明确拒绝的隐性决策。这里按文件拦下。
        if ($Entry.TargetFormat -eq "JPEG" -and $probe.HasAlpha -and [string]::IsNullOrWhiteSpace($AlphaBackground)) {
            $row.Status = "FAILED"
            $row.Reason = "源带透明区且目标为 JPEG，但未给 -AlphaBackground：合成底色不能由工具默认决定"
            Write-Log "失败（缺 -AlphaBackground）：$($item.RelativePath)" "ERROR" "file-failed-alpha-background" @{ source=$item.File.FullName; targetFormat=$Entry.TargetFormat }
            return $row
        }

        $sourceLengthBefore = $item.File.Length
        $sourceWriteBefore = $item.File.LastWriteTimeUtc.Ticks
        # 源内容指纹：写进清单，续跑时用来区分"只是 mtime 变了"与"内容真的改了"。
        $sourceSha = Get-FileSha256 $item.File.FullName
        $row.SourceSha256 = $sourceSha

        $current = $item.File.FullName
        $stageIndex = 0

        if ($needsRotate) {
            $stageIndex++
            $rotated = "$($target.TempPrefix).$stageIndex.v"
            $stages.Add($rotated)
            $result = Invoke-VipsNative @("autorot", $current, $rotated) $fileLog $FileTimeoutSeconds
            if ($result.TimedOut) { throw "autorot 超时（$FileTimeoutSeconds 秒），已终止进程" }
            if ($result.ExitCode -ne 0) { throw "autorot 失败（exit=$($result.ExitCode)）：$(($result.Error -split "`n")[0])" }
            $current = $rotated
        }
        if ($needsFlatten) {
            $stageIndex++
            $flattened = "$($target.TempPrefix).$stageIndex.v"
            $stages.Add($flattened)
            $result = Invoke-VipsNative @("flatten", $current, $flattened, "--background", $AlphaBackground.Trim()) $fileLog $FileTimeoutSeconds
            if ($result.TimedOut) { throw "flatten 超时（$FileTimeoutSeconds 秒），已终止进程" }
            if ($result.ExitCode -ne 0) { throw "flatten 失败（exit=$($result.ExitCode)）：$(($result.Error -split "`n")[0])" }
            $current = $flattened
        }
        if ($null -ne $resize) {
            $stageIndex++
            $resized = "$($target.TempPrefix).$stageIndex.v"
            $stages.Add($resized)
            # 已经 autorot 过，禁止 thumbnail 再按 EXIF 自转一次（--no-rotate）；
            # size=force 才能保证回读尺寸与这里算的像素完全一致。
            $result = Invoke-VipsNative @("thumbnail", $current, $resized, [string]$resize.Width, "--height", [string]$resize.Height, "--size", "force", "--no-rotate") $fileLog $FileTimeoutSeconds
            if ($result.TimedOut) { throw "thumbnail 超时（$FileTimeoutSeconds 秒），已终止进程" }
            if ($result.ExitCode -ne 0) { throw "thumbnail 失败（exit=$($result.ExitCode)）：$(($result.Error -split "`n")[0])" }
            $current = $resized
        }

        $saveArguments = Get-SaveArguments $Entry.TargetFormat $current $target.Partial
        # 队列进度按"文件起点 + 文件内固定阶段偏移"计算，同一文件内严格递增，跨文件也递增。
        if ($script:QueueActive) {
            $fileBase = (($Index - 1) / [math]::Max(1, $Total)) * 100.0
            $fileSpan = 100.0 / [math]::Max(1, $Total)
            Write-QueueProgress "encode" ($fileBase + $fileSpan * 0.05) @{ encoder = "libvips"; source = [string]$item.File.FullName; index = [int]$Index; total = [int]$Total; sourceBytes = [long]$sourceLengthBefore }
        }
        $saveResult = Invoke-VipsNative $saveArguments $fileLog $FileTimeoutSeconds
        if ($saveResult.TimedOut) { throw "保存超时（$FileTimeoutSeconds 秒），已终止进程" }
        if ($saveResult.ExitCode -ne 0) { throw "保存失败（exit=$($saveResult.ExitCode)）：$(($saveResult.Error -split "`n")[0])" }
        if (-not (Test-Path -LiteralPath $target.Partial)) { throw "保存命令退出码为 0 但没有产物：$($target.Partial)" }

        # 回读验证：结构（尺寸/页数/格式/alpha）必须与决策一致
        $verify = Get-ImageProbe $target.Partial
        if (-not $verify.Ok) { throw "回读产物失败：$($verify.Error)" }
        if ($verify.Pages -gt 1) { throw "产物变成多页（n-pages=$($verify.Pages)），拒绝发布" }
        if ($null -ne $resize) {
            if ($verify.Width -ne $resize.Width -or $verify.Height -ne $resize.Height) {
                throw "缩放尺寸不符：期望 $($resize.Width)x$($resize.Height)，实际 $($verify.Width)x$($verify.Height)"
            }
        } elseif ($verify.Width -ne $probe.Width -or $verify.Height -ne $probe.Height) {
            # 未要求缩放时尺寸必须与源一致：autorot 会交换宽高，所以这里比较"旋转后应有的尺寸"
            $expectedWidth = if ($needsRotate) { $probe.Height } else { $probe.Width }
            $expectedHeight = if ($needsRotate) { $probe.Width } else { $probe.Height }
            if ($verify.Width -ne $expectedWidth -or $verify.Height -ne $expectedHeight) {
                throw "尺寸不符：期望 ${expectedWidth}x${expectedHeight}，实际 $($verify.Width)x$($verify.Height)"
            }
        }
        $expectedFormatLower = $Entry.TargetFormat.ToLowerInvariant()
        # 容器格式与位深分开验证：位深类型（uchar/ushort）和容器（JPEG/PNG）是两个概念，
        # 早期版本混为一谈，导致每个文件都被判"类型不符"。
        $partialMagic = Get-MagicFormat $target.Partial
        if ($partialMagic -ne $Entry.TargetFormat) {
            throw "产物容器格式不符：期望 $($Entry.TargetFormat)，实际 $partialMagic"
        }
        $sameFormat = ($Entry.TargetFormat -eq $Entry.ContainerFormat)
        if ($sameFormat -and $verify.BandFormat -ne $probe.BandFormat) {
            # 同格式重压缩不得改位深（16-bit PNG 被降成 8-bit 是不可接受的静默降级）；
            # 换格式时位深变化是预期行为（例如 16-bit PNG → JPEG 必然是 8-bit）。
            throw "位深被意外改变：源 $($probe.BandFormat)，产物 $($verify.BandFormat)"
        }
        if ($Entry.TargetFormat -in @("PNG","WebP") -and $probe.HasAlpha -and -not $verify.HasAlpha) {
            throw "alpha 丢失：源有透明区，$($Entry.TargetFormat) 产物没有"
        }
        if ($Entry.TargetFormat -eq "JPEG" -and $verify.HasAlpha) {
            throw "产物仍是四通道：JPEG 不应保留 alpha，说明 flatten 没有生效"
        }

        $outputLength = (Get-Item -LiteralPath $target.Partial).Length
        $row.OutputWidth = $verify.Width
        $row.OutputHeight = $verify.Height

        # 体积规则（方案 §5.5）：同格式重压缩时才要求"不变大"；显式换格式豁免，但要如实记录。
        $row.LargerThanSource = ($outputLength -gt $sourceLengthBefore)
        $gainPercent = if ($sourceLengthBefore -gt 0) { [math]::Round((1 - ($outputLength / [double]$sourceLengthBefore)) * 100, 2) } else { 0.0 }
        if ($sameFormat -and $outputLength -ge $sourceLengthBefore) {
            Remove-TempArtifacts $item $target
            $row.Status = "SKIPPED_NOT_SMALLER"
            $row.Reason = "同格式重压缩后没有变小（源 $(Format-ByteSize $sourceLengthBefore)，产物 $(Format-ByteSize $outputLength)），不发布"
            Write-Log "跳过（未变小）：$($item.RelativePath) $(Format-ByteSize $sourceLengthBefore) -> $(Format-ByteSize $outputLength)" "WARN" "file-skipped-not-smaller" @{ source=$item.File.FullName; sourceBytes=$sourceLengthBefore; outputBytes=$outputLength }
            return $row
        }
        # 收益门槛：0.5% 的"变小"要用一代有损重编码去换，不划算。默认 3%，-MinGainPercent 0 关闭。
        # 只约束同格式重压缩；显式换格式是用户主动的格式决策，不参与这个账。
        if ($sameFormat -and $MinGainPercent -gt 0 -and $gainPercent -lt $MinGainPercent) {
            Remove-TempArtifacts $item $target
            $row.Status = "SKIPPED_NOT_SMALLER"
            $row.Reason = "同格式重压缩收益不足（源 $(Format-ByteSize $sourceLengthBefore)，产物 $(Format-ByteSize $outputLength)，仅省 $gainPercent%，低于门槛 $MinGainPercent%），不发布"
            Write-Log "跳过（收益不足）：$($item.RelativePath) 仅省 $gainPercent%（门槛 $MinGainPercent%）" "WARN" "file-skipped-low-gain" @{ source=$item.File.FullName; sourceBytes=$sourceLengthBefore; outputBytes=$outputLength; gainPercent=$gainPercent; minGainPercent=$MinGainPercent }
            return $row
        }
        if ($row.LargerThanSource) {
            # 显式换格式时比源大是允许的（例如 16MP JPEG 转 PNG 会到 3-4 倍），但必须有可检索的事件，
            # 否则一批"转 PNG"能把归档目录撑大几倍而只有 CSV 里一个布尔列能看出来。
            Write-Log "产物比源大：$($item.RelativePath) $(Format-ByteSize $sourceLengthBefore) -> $(Format-ByteSize $outputLength)（显式格式转换，已发布）" "WARN" "file-output-larger-than-source" @{ source=$item.File.FullName; sourceBytes=$sourceLengthBefore; outputBytes=$outputLength }
        }

        # 源在编码期间被改动 → 不发布。长度/mtime 先查（便宜）；hash 模式下再比一次内容哈希，
        # 因为"同大小、同 mtime、内容已换"正是 mtime 检查看不见的那一类。
        $item.File.Refresh()
        $sourceChangedReason = ""
        if ($item.File.Length -ne $sourceLengthBefore -or $item.File.LastWriteTimeUtc.Ticks -ne $sourceWriteBefore) {
            $sourceChangedReason = "源文件在处理期间被修改（大小或修改时间变了），已丢弃产物"
        } elseif ($ResumeFingerprint -eq "hash" -and -not [string]::IsNullOrEmpty($sourceSha)) {
            if ((Get-FileSha256 $item.File.FullName) -ne $sourceSha) {
                $sourceChangedReason = "源文件在处理期间被修改（大小与修改时间没变，内容变了），已丢弃产物"
            }
        }
        if (-not [string]::IsNullOrEmpty($sourceChangedReason)) {
            Remove-TempArtifacts $item $target
            $row.Status = "FAILED"
            $row.Reason = $sourceChangedReason
            Write-Log "源文件在处理期间变化：$($item.File.FullName)" "ERROR" "source-changed" @{ source=$item.File.FullName; reason=$sourceChangedReason }
            return $row
        }
        $fullDecodeVerified = $false
        if ($script:QueueActive) {
            # 编码已完成但尚未验证：队列此时取消，丢弃 partial，不留半成品。
            if (Test-QueueCancelled) {
                Remove-TempArtifacts $item $target
                $script:QueueCancelRequested = $true
                Write-Log "队列请求取消，丢弃已编码未验证的产物：$($item.RelativePath)" "WARN" "queue-cancelled" @{ source=$item.File.FullName; phase = "pre-verify" }
                $row.Reason = "队列请求取消"
                return $row
            }
            $fileBase = (($Index - 1) / [math]::Max(1, $Total)) * 100.0
            $fileSpan = 100.0 / [math]::Max(1, $Total)
            Write-QueueProgress "verify" ($fileBase + $fileSpan * 0.5) @{ encoder = "libvips"; source = [string]$item.File.FullName; index = [int]$Index; total = [int]$Total; sourceBytes = [long]$sourceLengthBefore; outputBytes = [long]$outputLength }
        }
        if ($NoDecodeVerify) {
            $row.ValidationLevel = "STRUCTURE_ONLY"
        } else {
            $fullDecode = Invoke-FullDecodeVerify $target.Partial $fileLog $FileTimeoutSeconds
            if (-not $fullDecode.Ok) { throw $fullDecode.Reason }
            $fullDecodeVerified = $true
            $row.ValidationLevel = "FULL_DECODE"
        }

        if ($script:QueueActive -and (Test-QueueCancelled)) {
            # 发布前最后一道检查点：产物已通过完整解码，但队列要停，就不落地（partial 由 finally 清理）。
            Remove-TempArtifacts $item $target
            $script:QueueCancelRequested = $true
            Write-Log "队列请求取消，丢弃已验证未发布的产物：$($item.RelativePath)" "WARN" "queue-cancelled" @{ source=$item.File.FullName; phase = "pre-publish" }
            $row.Reason = "队列请求取消"
            return $row
        }
        $fileBase = (($Index - 1) / [math]::Max(1, $Total)) * 100.0
        $fileSpan = 100.0 / [math]::Max(1, $Total)
        if ($script:QueueActive) { Write-QueueProgress "publish" ($fileBase + $fileSpan * 0.75) @{ encoder = "libvips"; source = [string]$item.File.FullName; index = [int]$Index; total = [int]$Total; sourceBytes = [long]$sourceLengthBefore; outputBytes = [long]$outputLength } }
        # V3.29.24：发布前先把两份旧清单（规范落点 + 产物旁的历史 sidecar）从原位撤掉，对齐视频引擎
        # Compress-Video.ps1 的发布口径。读清单会回退到 legacy sidecar（见 Get-ExistingManifestPath），
        # 不撤的话换过 -ManifestDirectory 之后，续跑可能读到"上一版产物"的指纹，把不合格的旧件
        # 误判成合格归档（复审 P3-7）。
        $publishedManifest = Get-ManifestPath $dest
        # 是否允许覆盖已存在的产物：与续跑门禁同一口径。**必须在挪清单之前算**——
        # 清单一撤，Test-Path 只会回答"没有清单"，把"有清单可覆盖"误判成"无主产物"。
        $allowReplace = $Overwrite -and -not ($OutputMode -eq "source" -and -not (Test-Path -LiteralPath $publishedManifest) -and -not $ReplaceUntracked)
        $legacyImageManifest = $dest + ".image-batch.json"
        $publishEvent = { param($name, $level, $message, $data) Write-Log $message $level $name $data }
        # V3.29.121：旧清单挪进事务备份而不是直接删——发布失败、旧产物回滚到位时把它放回去，
        # 旧产物的续跑指纹才不会凭空消失（与视频引擎同一份实现，见 lib\Fbe.Common.ps1）。
        $manifestTx = Backup-ManifestBeforePublish -Paths @($publishedManifest, $legacyImageManifest) -Destination $dest -OnEvent $publishEvent
        # V3.29.28：发布改走 lib\Fbe.Common.ps1 的原子发布。以前是"Test-Path 判不存在 → Move -Force"，
        # 两步之间目标被别的实例/别的程序创建出来就会被静默覆盖，而"不覆盖无主产物"是 source 模式
        # 唯一的保命条款。现在默认只创建不覆盖（File.Move 在目标存在时直接失败），只有续跑门禁
        # 明确放行（-Overwrite 且不是无主产物）才走 Replace；目标在最后一刻出现时按竞态给结论、不覆盖。
        try {
            $null = Publish-FileAtomically -Source $target.Partial -Destination $dest -Overwrite:$allowReplace -OnEvent $publishEvent
        } catch {
            # 目标还是旧产物就恢复旧清单；已经是别人的新文件（或根本没落地）就留在备份里，不拿旧记录背书。
            Restore-ManifestBackup -Transaction $manifestTx -OnEvent $publishEvent | Out-Null
            $raceError = $_.Exception.Message
            if (-not (Test-Path -LiteralPath $dest)) { throw }
            Remove-TempArtifacts $item $target
            $raceDecision = Get-ResumeDecision $dest $item.File.FullName $policySignature
            $raceStatus = if ($null -ne $raceDecision) { [string]$raceDecision.Status } else { "SKIPPED_UNTRACKED_EXISTING" }
            $row.Status = $raceStatus
            $row.Reason = "发布瞬间目标已存在（另一个实例或程序刚创建），未覆盖；按既有产物判定：$raceError"
            Write-Log "发布竞态：$($item.RelativePath) 目标已存在，未覆盖（$raceStatus）" "WARN" "file-publish-race-existing" @{ source = $item.File.FullName; dest = $dest; status = $raceStatus }
            return $row
        }
        Complete-ManifestPublish -Transaction $manifestTx -OnEvent $publishEvent | Out-Null
        foreach ($stage in $stages) {
            if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Force -ErrorAction SilentlyContinue }
        }

        # 清单最后写：产物已落地，写清单失败只会让下次判成 untracked（可重压），不会丢产物。
        $manifestRecord = [ordered]@{
            schemaVersion      = $script:ManifestSchemaVersion
            outputMode         = $OutputMode
            # 本清单的源指纹口径，便于续跑时审阅："hash" 表示 source.sha256 是本次真实内容哈希。
            fingerprintMode    = [string]$ResumeFingerprint
            imagePolicyVersion = $script:ImagePolicyVersion
            policySignature    = $policySignature
            profile            = $Profile
            policy             = Get-PolicyDescriptor $Entry.TargetFormat
            source             = [ordered]@{
                fullPath         = $item.File.FullName
                length           = $sourceLengthBefore
                lastWriteTimeUtc = $item.File.LastWriteTimeUtc.ToString("o")
                # ticks 是续跑比较用的权威值：ISO 串会被 ConvertFrom-Json 按版本转成 DateTime，
                # 读回来再格式化就成了随区域设置变化的短格式，不能用来做相等比较。
                lastWriteUtcTicks = [long]$sourceWriteBefore
                sha256           = $sourceSha
            }
            output             = [ordered]@{
                fileName   = [IO.Path]::GetFileName($dest)
                length     = $outputLength
                width      = $verify.Width
                height     = $verify.Height
                format     = $Entry.TargetFormat
                bandFormat = $verify.BandFormat
                hasAlpha   = $verify.HasAlpha
                pages      = $verify.Pages
            }
            verification       = [ordered]@{
                structureVerified    = $true
                fullDecodeVerified   = $fullDecodeVerified
                fullDecodeVerifiedAt = $(if ($fullDecodeVerified) { (Get-Date).ToString("o") } else { "" })
                decodeVerifySkipped  = [bool]$NoDecodeVerify
            }
            tool               = [ordered]@{ vipsVersion = $script:VipsVersion; vipsPath = $script:Vips }
            runId              = $script:RunId
            createdAt          = (Get-Date).ToString("o")
        }
        try {
            Write-ImageManifest $dest $manifestRecord
        } catch {
            Write-Log "清单写入失败（产物已发布，下次会判为 untracked）：$($_.Exception.Message)" "WARN" "manifest-write-failed" @{ dest = $dest }
        }

        $row.Status = "SUCCESS"
        $row.OutputBytes = $outputLength
        $script:QueueLastDest = $dest
        if ($script:QueueActive) { Write-QueueProgress "completed" ((($Index) / [math]::Max(1, $Total)) * 100.0) @{ encoder = "libvips"; source = [string]$item.File.FullName; index = [int]$Index; total = [int]$Total; sourceBytes = [long]$sourceLengthBefore; outputBytes = [long]$outputLength } }
        $row.ReductionPercent = if ($sourceLengthBefore -gt 0) { [math]::Round((1 - ($outputLength / $sourceLengthBefore)) * 100, 2) } else { 0 }
        $row.Reason = if ($row.LargerThanSource) { "显式格式转换：产物比源大（已如实记录）" } else { "" }
        $ratio = if ($sourceLengthBefore -gt 0) { [math]::Round((1 - ($outputLength / $sourceLengthBefore)) * 100, 1) } else { 0 }
        Write-Log ("完成 | {0} | {1} -> {2} | {3} -> {4} | 压缩率 {5}% | 验证 {6}" -f $item.RelativePath, (Format-ByteSize $sourceLengthBefore), (Format-ByteSize $outputLength), "$($probe.Width)x$($probe.Height)", "$($verify.Width)x$($verify.Height)", $ratio, $row.ValidationLevel) "INFO" "file-success" @{
            source = $item.File.FullName
            dest = $dest
            sourceBytes = $sourceLengthBefore
            outputBytes = $outputLength
            sourceWidth = $probe.Width
            sourceHeight = $probe.Height
            outputWidth = $verify.Width
            outputHeight = $verify.Height
            hasAlpha = $probe.HasAlpha
            orientation = $probe.Orientation
            targetFormat = $Entry.TargetFormat
            largerThanSource = $row.LargerThanSource
            validationLevel = $row.ValidationLevel
            sourceSha256 = $sourceSha
            manifest = $row.Manifest
        }
        return $row
    } catch {
        $status = "FAILED"
        $reason = $_.Exception.Message
        $row.Status = "FAILED"
        $row.Reason = $reason
        Write-Log "失败 | $($item.RelativePath)：$reason" "ERROR" "file-failed" @{ source=$item.File.FullName; reason=$reason }
        if (-not $KeepFailedTemp) {
            Remove-TempArtifacts $item $target
        } else {
            Write-Log "已保留失败产物（-KeepFailedTemp）：$($target.TempPrefix)*" "WARN" "failed-temp-kept" @{ prefix = $target.TempPrefix }
        }
        return $row
    } finally {
        $timer.Stop()
        $row.ElapsedSeconds = [math]::Round($timer.Elapsed.TotalSeconds, 2)
    }
}

# ---------------------------------------------------------------------------
# 并发：-MaxWorkers > 1 时用 worker 子进程跑（worker 模式自身不再分叉）
# 设计约束：并发是"允许同时压几张"，不是"能压多快"。三层限流 + 进程级隔离，
# 目的是让机器在跑批时仍然可用、且不会因为峰值内存被系统杀掉。
# ---------------------------------------------------------------------------
# 单 worker 峰值 ≈ 解码 + 变换 + 保存 ≈ 8 倍像素字节（经验系数，偏保守），加 96MB 进程开销。
# V3.29.29：探测下放后 $Entries 里通常没有 Probe，峰值锚点改为"探最大的那个源文件"，
# 公式只留这一份，两条路径共用，避免改一处漏一处。
function Get-ImagePeakBytes([object]$Probe) {
    if ($null -eq $Probe -or -not $Probe.Ok) { return 0L }
    $pixels = [double]$Probe.Width * [double]$Probe.Height
    if ($pixels -le 0) { return 0L }
    $bands = if ($Probe.Bands -gt 0) { [int]$Probe.Bands } else { 4 }
    $sampleBytes = switch ([string]$Probe.BandFormat) {
        "ushort" { 2 } "short" { 2 }
        "uint" { 4 } "int" { 4 } "float" { 4 }
        "double" { 8 }
        default { 1 }
    }
    return [long]($pixels * $bands * $sampleBytes * $script:PeakBytesPerSampleFactor) + [long]$script:PeakProcessOverheadBytes
}

function Get-EffectiveWorkerCount([int]$Requested, [object[]]$Entries) {
    $cores = [Environment]::ProcessorCount
    $coreCap = [math]::Max(1, [math]::Min(8, $cores - 1))
    $count = [math]::Min($Requested, $coreCap)
    if ($count -lt $Requested) {
        Write-Log "并发数被 CPU 上限削减：请求 $Requested，实际 $count（逻辑核 $cores，硬上限 $coreCap）" "WARN" "workers-cpu-capped" @{ requested = $Requested; effective = $count; cores = $cores }
    }

    $maxPeak = 0L
    foreach ($entry in $Entries) {
        $peak = Get-ImagePeakBytes $entry.Probe
        if ($peak -gt $maxPeak) { $maxPeak = $peak }
    }
    if ($maxPeak -le 0 -and $Entries.Count -gt 0) {
        # V3.29.29：探测已下放到处理环节，整批都还没有 Probe，上面这轮算不出峰值。
        # 直接退回 512MB 定值会让"整批大图"被明显高估并发（一个 1 亿像素的 TIFF 峰值远超定值）。
        # 折中：只探"源文件最大"的那一个当锚点——一次 vipsheader 换一个真实量级的上限。
        # 文件最大不等于像素最多，但比定值接近得多；上界仍由"空闲内存 45%"兜住。
        $anchor = $null
        foreach ($entry in $Entries) {
            if ($null -eq $entry.Item -or $null -eq $entry.Item.File) { continue }
            if ($null -eq $anchor -or [long]$entry.Item.File.Length -gt [long]$anchor.Item.File.Length) { $anchor = $entry }
        }
        if ($null -ne $anchor) {
            $maxPeak = Get-ImagePeakBytes (Get-ImageProbe $anchor.Item.File.FullName)
            if ($maxPeak -gt 0) {
                Write-Log ("单 worker 峰值按最大源文件探测：{0}（{1}）" -f $anchor.Item.RelativePath, (Format-ByteSize $maxPeak)) "INFO" "workers-peak-anchored" @{ anchor = $anchor.Item.File.FullName; peakBytes = $maxPeak }
            }
        }
    }
    if ($maxPeak -le 0) { $maxPeak = [long]$script:PeakFloorBytes }

    $freeBytes = 0L
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $freeBytes = [long]$os.FreePhysicalMemory * 1024L
    } catch {
        Write-Log "读不到空闲物理内存（$($_.Exception.Message)），并发数按 CPU 上限 $count 执行" "WARN" "workers-memory-unknown" @{ effective = $count }
    }
    if ($freeBytes -gt 0) {
        # 只允许用掉 45% 空闲内存：留出系统、杀毒扫描和其它程序的余量。
        $allowed = [int][math]::Floor(([double]$freeBytes * $script:DiskHeadroomRatio) / [double]$maxPeak)
        if ($allowed -lt 1) { $allowed = 1 }
        if ($allowed -lt $count) {
            Write-Log ("并发数被内存上限削减：{0} -> {1}（单 worker 峰值约 {2}，空闲 {3}）" -f $count, $allowed, (Format-ByteSize $maxPeak), (Format-ByteSize $freeBytes)) "WARN" "workers-memory-capped" @{ requested = $count; effective = $allowed; peakBytes = $maxPeak; freeBytes = $freeBytes }
            $count = $allowed
        }
    }
    return [math]::Max(1, $count)
}

function Invoke-ImageWorkerBatch {
    param(
        [object[]]$Work,
        [int]$WorkerCount,
        [string]$LogDir
    )

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $selfExe = (Get-Process -Id $PID).Path
    $jobFile = Join-Path $LogDir ("jobs-image-" + $script:RunId + ".json")

    # 只有"真的要做"的条目才进作业文件；预检已排除的由父进程就地出行，省一次进程调度。
    $jobEntries = New-Object System.Collections.Generic.List[object]
    $sequenceOf = @{}
    $index = 0
    foreach ($entry in $Work) {
        $index++
        $sequenceOf[[string]$entry.Item.File.FullName] = $index
        if (-not [string]::IsNullOrEmpty($entry.Status)) { continue }
        $jobEntries.Add([ordered]@{
            sequence        = $index
            source          = $entry.Item.File.FullName
            relativePath    = $entry.Item.RelativePath
            label           = $entry.Item.Label
            rootPath        = $entry.Item.RootPath
            targetFormat    = [string]$entry.TargetFormat
            containerFormat = [string]$entry.ContainerFormat
            status          = ""
            reason          = ""
            probe           = $entry.Probe
        })
    }

    $payload = [ordered]@{
        schemaVersion = 1
        runId         = $script:RunId
        settings      = [ordered]@{
            outputMode         = $OutputMode
            outputRoot         = $script:OutputRoot
            profile            = $Profile
            # 凡是进入 policySignature 的决策都必须随作业文件下发；漏一个就会出现
            # "串行与并发产物不同、清单签名也对不上"的静默分叉（-Quality 曾经就是这样丢的）。
            quality            = [int]$Quality
            maxLongEdge        = $MaxLongEdge
            minGainPercent     = [int]$MinGainPercent
            alphaBackground    = $AlphaBackground
            overwrite          = [bool]$Overwrite
            replaceUntracked   = [bool]$ReplaceUntracked
            manifestDirectory  = [string]$script:ManifestRoot
            keepFailedTemp     = [bool]$KeepFailedTemp
            noDecodeVerify     = [bool]$NoDecodeVerify
            verifyExistingDecode = [bool]$VerifyExistingDecode
            fileTimeoutSeconds = $FileTimeoutSeconds
        }
        # 必须 ToArray：对 List[object]（元素是字典/PSCustomObject）用 @() 会在
        # PSEnumerableBinder 里抛 Argument types do not match，这是 PowerShell 的绑定缺陷。
        entries       = $jobEntries.ToArray()
    }
    [IO.File]::WriteAllText($jobFile, ($payload | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))

    $processes = New-Object System.Collections.Generic.List[object]
    try {
        for ($i = 0; $i -lt $WorkerCount; $i++) {
            $resultFile = Join-Path $LogDir ("worker-image-" + $script:RunId + "-w$i.json")
            if (Test-Path -LiteralPath $resultFile) { Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue }
            $psi = [Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $selfExe
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.WorkingDirectory = $PSScriptRoot
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            # source 模式不能把 -OutputPath 传给 worker（会触发 source+OutputPath 互斥校验）；
            # worker 从作业文件恢复 outputMode=source 后自己推导各源文件的父目录。
            $workerArgs = [System.Collections.Generic.List[string]]::new()
            foreach ($argument in @(
                "-NoLogo", "-NoProfile", "-NonInteractive",
                "-ExecutionPolicy", "Bypass",
                "-File", $PSCommandPath,
                "-InputPath", $script:InputSpecs[0].Path,
                "-WorkerJobsFile", $jobFile,
                "-WorkerIndex", $i,
                "-WorkerCount", $WorkerCount,
                "-WorkerResultFile", $resultFile,
                "-WorkerParentPid", $PID,
                "-RunIdOverride", ($script:RunId + "-w$i"),
                # 日志目录必须显式下传：父进程可能用了 -LogDirectory，worker 自己按 RunId 推导会算到别处，
                # 而且每个 worker 都会在默认日志根下多建一个空目录。
                "-LogDirectory", $LogDir
            )) { [void]$workerArgs.Add([string]$argument) }
            if ($OutputMode -eq "source") {
                [void]$workerArgs.Add("-OutputMode"); [void]$workerArgs.Add("source")
            } else {
                [void]$workerArgs.Add("-OutputPath"); [void]$workerArgs.Add($script:OutputRoot)
            }
            # 子进程不继承父进程的 -VipsPath，必须显式传下去（否则会去默认路径找不到 vips）。
            if (-not [string]::IsNullOrWhiteSpace($VipsPath)) {
                [void]$workerArgs.Add("-VipsPath")
                [void]$workerArgs.Add($VipsPath)
            }
            if ($ExitWithCode) { [void]$workerArgs.Add("-ExitWithCode") }
            # 指纹口径必须与父进程一致：否则并发批次里 worker 会按另一种口径判定续跑并写清单。
            [void]$workerArgs.Add("-ResumeFingerprint")
            [void]$workerArgs.Add($ResumeFingerprint)
            foreach ($argument in $workerArgs) { [void]$psi.ArgumentList.Add([string]$argument) }

            $process = [Diagnostics.Process]::new()
            $process.StartInfo = $psi
            [void]$process.Start()
            try { $process.PriorityClass = [Diagnostics.ProcessPriorityClass]::BelowNormal } catch {}
            Write-Log "worker $i 已启动（PID $($process.Id)，优先级 BelowNormal）" "INFO" "worker-started" @{ workerIndex = $i; pid = $process.Id }
            $processes.Add([pscustomobject]@{
                Index      = $i
                Process    = $process
                ResultFile = $resultFile
                StdOut     = $process.StandardOutput.ReadToEndAsync()
                StdErr     = $process.StandardError.ReadToEndAsync()
            })
        }

        $rows = @{}
        # 每个 worker 只分到 jobEntries 的一份；用分片大小（而非含预检跳过的 $Work 总数）推上限，
        # 否则 MaxWorkers 倍地放大等待时长，卡死的 worker 要空等很久才被杀。
        $perWorkerJobs = [int][math]::Ceiling($jobEntries.Count / [double][math]::Max(1, $WorkerCount))
        foreach ($slot in $processes) {
            # worker 自己按 -FileTimeoutSeconds 收尾，但卡在不可中断状态时同样收不回来：父进程给一个
            # 由"单文件超时 × 本分片候选数"推出的上限，超了就强杀并让该分片按 FAILED 记账。
            $slotCeiling = [int][math]::Min([int]::MaxValue, ([double]$FileTimeoutSeconds * [double][math]::Max(1, $perWorkerJobs) + 600) * 1000)
            [void](Wait-ProcessExitBounded -Process $slot.Process -WaitMilliseconds $slotCeiling -Context "image-worker" -Data @{ workerIndex = $slot.Index; waitSeconds = [math]::Round($slotCeiling / 1000.0, 1) })
            # 收不回来的进程读 ExitCode 会抛异常，用一个哨兵值让下面的日志/记账继续走完。
            $slotExitCode = if ($slot.Process.HasExited) { $slot.Process.ExitCode } else { -1 }
            $outText = ""
            $errText = ""
            try { $outText = $slot.StdOut.GetAwaiter().GetResult() } catch {}
            try { $errText = $slot.StdErr.GetAwaiter().GetResult() } catch {}
            $consoleFile = Join-Path $LogDir ("worker-image-" + $script:RunId + "-w$($slot.Index).console.log")
            [IO.File]::WriteAllText($consoleFile, ($outText + $errText), [Text.UTF8Encoding]::new($true))

            if (Test-Path -LiteralPath $slot.ResultFile) {
                try {
                    $result = [IO.File]::ReadAllText($slot.ResultFile, [Text.UTF8Encoding]::new($false)) | ConvertFrom-Json
                    $adopted = 0
                    foreach ($row in $result.rows) {
                        # 行本身不带序号（New-Row 不知道自己在第几个），按源路径回查父进程的序号。
                        $key = [string]$row.Source
                        if ($sequenceOf.ContainsKey($key)) { $rows[[int]$sequenceOf[$key]] = $row; $adopted++ }
                        else { Write-Log "worker $($slot.Index) 回传了未知文件的行：$key" "WARN" "worker-row-unknown" @{ workerIndex = $slot.Index; source = $key; status = $row.Status } }
                    }
                    Write-Log "worker $($slot.Index) 完成：$($result.rowCount) 行，采纳 $adopted（退出码 $slotExitCode）" "INFO" "worker-finished" @{ workerIndex = $slot.Index; rowCount = $result.rowCount; adopted = $adopted; exitCode = $slotExitCode }
                } catch {
                    Write-Log "worker $($slot.Index) 结果文件无法解析：$($_.Exception.Message)" "ERROR" "worker-result-unreadable" @{ workerIndex = $slot.Index; resultFile = $slot.ResultFile }
                }
            } else {
                Write-Log "worker $($slot.Index) 没有产出结果文件（退出码 $slotExitCode），其分片按 FAILED 记账：$consoleFile" "ERROR" "worker-no-result" @{ workerIndex = $slot.Index; exitCode = $slotExitCode; consoleLog = $consoleFile }
            }
        }
    } finally {
        foreach ($slot in $processes) {
            if (-not $slot.Process.HasExited) {
                try { $slot.Process.Kill($true) } catch {}
                Write-Log "worker $($slot.Index) 未正常退出，已强制结束" "WARN" "worker-killed" @{ workerIndex = $slot.Index }
            }
            $slot.Process.Dispose()
        }
    }

    # 按原始顺序出行：预检跳过的父进程本地生成，其余取 worker 结果，缺的补 FAILED（绝不丢行）。
    $ordered = New-Object System.Collections.Generic.List[object]
    $index = 0
    foreach ($entry in $Work) {
        $index++
        if (-not [string]::IsNullOrEmpty($entry.Status)) {
            $row = New-Row $entry.Item $entry.Status $entry.Reason
            if ($null -ne $entry.Probe) {
                $row.SourceWidth = $entry.Probe.Width
                $row.SourceHeight = $entry.Probe.Height
                $row.HasAlpha = $entry.Probe.HasAlpha
                $row.Orientation = $entry.Probe.Orientation
            }
            $row.CompletedAt = (Get-Date).ToString("o")
            $ordered.Add($row)
            Write-Log ("跳过 [{0}/{1}] {2}：{3}" -f $index, $Work.Count, $entry.Item.RelativePath, $entry.Reason) "WARN" "file-skipped" @{ source = $entry.Item.File.FullName; status = $entry.Status }
            continue
        }
        if ($rows.ContainsKey($index)) {
            $ordered.Add($rows[$index])
            continue
        }
        $row = New-Row $entry.Item "FAILED" "worker 进程未产出该文件的结果（可能被强制结束或崩溃），详见批次日志 _logs\worker-image-*.console.log"
        if ($null -ne $entry.Probe) {
            $row.SourceWidth = $entry.Probe.Width
            $row.SourceHeight = $entry.Probe.Height
            $row.HasAlpha = $entry.Probe.HasAlpha
            $row.Orientation = $entry.Probe.Orientation
        }
        $row.CompletedAt = (Get-Date).ToString("o")
        $ordered.Add($row)
        Write-Log "worker 未回传结果，按 FAILED 记账：$($entry.Item.File.FullName)" "ERROR" "worker-row-missing" @{ source = $entry.Item.File.FullName }
    }

    Write-Log ("并发批结束：worker {0}，文件 {1}，耗时 {2:N1}s" -f $WorkerCount, $Work.Count, $sw.Elapsed.TotalSeconds) "INFO" "worker-batch-finished" @{ workers = $WorkerCount; files = $Work.Count; elapsedSeconds = [math]::Round($sw.Elapsed.TotalSeconds, 1) }
    return $ordered.ToArray()
}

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

