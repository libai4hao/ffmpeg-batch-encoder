#Requires -Version 5.1

<#
.SYNOPSIS
    验证 libvips 是否满足图片压缩子系统的保存契约（Phase 0 门禁）。

.DESCRIPTION
    对指定 libvips 构建逐项实测，输出"期望 vs 实测 vs 判定"矩阵，并把结论落成
    可引用的证据。核心不是为了"能跑就行"，而是把几条会静默产出坏数据的契约钉死：

      - jpegsave 对四通道输入静默丢 alpha（必须显式 flatten）
      - APNG 在 n-pages 上不可见（必须自己扫 acTL）
      - 截断文件在普通模式下退出码为 0（必须 --vips-fatal）
      - --vips-fatal 的失败退出码是崩溃码 0xC0000409（不是 1）
      - vips copy 不接受 --keep（要写进输出文件名的 [keep=all] 后缀）
      - --vips-concurrency 对单图耗时几乎无影响（并发要靠多进程）

    本脚本刻意保持 5.1 兼容：它应当在"什么都还没配好"的机器上也能跑起来做诊断。
    结果矩阵与详细结论见 docs/IMAGE-FORMAT-POLICY.md。

.PARAMETER VipsPath
    vips.exe 的完整路径，或包含 vips.exe 的目录。缺省按 VIPS_HOME、PATH 顺序查找。

.PARAMETER WorkRoot
    临时工作目录。缺省为 %TEMP%\vips-image-env-<随机>，结束后删除（除非 -KeepArtifacts）。

.PARAMETER KeepArtifacts
    保留临时产物（排查契约时用）。

.PARAMETER SkipTiming
    跳过并发耗时测试（约需 10 秒，纯信息性，不影响判定）。

.EXAMPLE
    .\Test-Image-Environment.ps1 -VipsPath "C:\vips\bin"

.EXAMPLE
    .\Test-Image-Environment.ps1 -VipsPath "C:\vips\bin\vips.exe" -KeepArtifacts -Verbose
#>

[CmdletBinding()]
param(
    [string]$VipsPath = "",
    [string]$WorkRoot = "",
    [switch]$KeepArtifacts,
    [switch]$SkipTiming
)

$ErrorActionPreference = "Stop"

# 期望锁定的版本。与方案 §3.1 一致；不符时给 WARN 而不是 FAIL——版本升级本来就是允许的，
# 但"没重新验证就换版本"必须能一眼看出来。
$ExpectedVersion = "vips-8.18.8"

$script:Results = New-Object System.Collections.ArrayList
$script:Vips = $null
$script:VipsHeader = $null

function Add-Result {
    param(
        [string]$Area,
        [string]$Check,
        [string]$Expected,
        [string]$Actual,
        [string]$Verdict  # PASS / FAIL / WARN / SKIP
    )
    $null = $script:Results.Add([pscustomobject]@{
        Area     = $Area
        Check    = $Check
        Expected = $Expected
        Actual   = $Actual
        Verdict  = $Verdict
    })
    $color = "Gray"
    if ($Verdict -eq "PASS") { $color = "Green" }
    elseif ($Verdict -eq "FAIL") { $color = "Red" }
    elseif ($Verdict -eq "WARN") { $color = "Yellow" }
    Write-Host ("[{0}] {1} :: {2} => {3}" -f $Verdict, $Area, $Check, $Actual) -ForegroundColor $color
}

function Invoke-Vips {
    param([string[]]$Arguments)
    $text = & $script:Vips @Arguments 2>&1
    return [pscustomobject]@{
        ExitCode = $LASTEXITCODE
        Text     = (@($text) -join "`n").Trim()
    }
}

function Get-HeaderField {
    param([string]$Path, [string]$Field)
    $text = & $script:VipsHeader -f $Field $Path 2>&1
    return [pscustomobject]@{
        Value    = (@($text) -join " ").Trim()
        ExitCode = $LASTEXITCODE
    }
}

function Get-HeaderAll {
    param([string]$Path)
    return (@(& $script:VipsHeader -a $Path 2>&1) -join "`n")
}

# 在 JPEG 的 SOI 之后插入 APP1(EXIF, 仅 Orientation) 或 APP2(ICC_PROFILE) 段。
# 手工构造位流而不是引入 ExifTool：本脚本要能在纯净机器上跑，而样本必须可控。
function New-JpegWithExifOrientation {
    param([string]$Source, [string]$Destination, [int]$Orientation)

    $bytes = [System.IO.File]::ReadAllBytes($Source)
    # Big-endian TIFF header + 一个 IFD + 一个 SHORT 类型的 Orientation 条目
    $tiff = [byte[]](
        0x4D, 0x4D, 0x00, 0x2A, 0x00, 0x00, 0x00, 0x08,
        0x00, 0x01,
        0x01, 0x12, 0x00, 0x03, 0x00, 0x00, 0x00, 0x01,
        (($Orientation -shr 8) -band 0xFF), ($Orientation -band 0xFF), 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00
    )
    $payload = [System.Text.Encoding]::ASCII.GetBytes("Exif") + [byte[]](0, 0) + $tiff
    $segmentLength = $payload.Length + 2
    $app1 = [byte[]](0xFF, 0xE1, (($segmentLength -shr 8) -band 0xFF), ($segmentLength -band 0xFF)) + $payload
    Write-AppSegment -Source $Source -Destination $Destination -Segment $app1
}

function New-JpegWithIccProfile {
    param([string]$Source, [string]$Destination, [string]$ProfilePath)

    $profile = [System.IO.File]::ReadAllBytes($ProfilePath)
    $header = [System.Text.Encoding]::ASCII.GetBytes("ICC_PROFILE") + [byte[]](0, 1, 1)
    $payload = $header + $profile
    $segmentLength = $payload.Length + 2
    $app2 = [byte[]](0xFF, 0xE2, (($segmentLength -shr 8) -band 0xFF), ($segmentLength -band 0xFF)) + $payload
    Write-AppSegment -Source $Source -Destination $Destination -Segment $app2
}

function Write-AppSegment {
    param([string]$Source, [string]$Destination, [byte[]]$Segment)

    $bytes = [System.IO.File]::ReadAllBytes($Source)
    if ($bytes.Length -lt 2 -or $bytes[0] -ne 0xFF -or $bytes[1] -ne 0xD8) {
        throw "源文件不是 JPEG（缺 SOI）：$Source"
    }
    $out = New-Object byte[] ($bytes.Length + $Segment.Length)
    $out[0] = $bytes[0]
    $out[1] = $bytes[1]
    [System.Array]::Copy($Segment, 0, $out, 2, $Segment.Length)
    [System.Array]::Copy($bytes, 2, $out, 2 + $Segment.Length, $bytes.Length - 2)
    [System.IO.File]::WriteAllBytes($Destination, $out)
}

function Test-PngChunk {
    param([string]$Path, [string]$ChunkName)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    # Latin1 逐字节映射，避免多字节 Unicode 解码把二进制里的字节序列"吃掉"
    $text = [System.Text.Encoding]::GetEncoding(28591).GetString($bytes)
    return $text.Contains($ChunkName)
}

# vipsheader -f format / interpretation 返回的是 GObject 枚举文本，
# 形如 ((VipsBandFormat) VIPS_FORMAT_USHORT)；-a 里却是 'ushort'。两种都要能比对。
function Get-EnumToken {
    param([string]$Value)
    if ($Value -match 'VIPS_[A-Z_]+_([A-Za-z0-9]+)\s*\)') { return $Matches[1].ToLowerInvariant() }
    return $Value.Trim().ToLowerInvariant()
}

Write-Host "=== libvips 图片子系统环境验证（Phase 0 门禁）===" -ForegroundColor Cyan
Write-Host "PowerShell: $($PSVersionTable.PSVersion)"

# ---------------------------------------------------------------------------
# 1. 定位工具
# ---------------------------------------------------------------------------
$candidate = $null
if ($VipsPath) {
    if (Test-Path -LiteralPath $VipsPath -PathType Container) {
        $candidate = Join-Path $VipsPath "vips.exe"
        # V3.29.51：与 Compress-Image.ps1 同口径，安装根（<根>\bin\vips.exe）也算。
        if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            $nested = Join-Path $VipsPath "bin\vips.exe"
            if (Test-Path -LiteralPath $nested -PathType Leaf) { $candidate = $nested }
        }
    } else {
        $candidate = $VipsPath
    }
} elseif ($env:VIPS_HOME) {
    $candidate = Join-Path $env:VIPS_HOME "bin\vips.exe"
    if (-not (Test-Path -LiteralPath $candidate)) { $candidate = Join-Path $env:VIPS_HOME "vips.exe" }
} else {
    $cmd = Get-Command vips.exe -ErrorAction SilentlyContinue
    if ($cmd) { $candidate = $cmd.Source }
}

if (-not $candidate -or -not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
    throw "找不到 vips.exe。请用 -VipsPath 指定 vips.exe、其所在目录，或安装根（见 docs/IMAGE-FORMAT-POLICY.md §1）。"
}

$script:Vips = (Resolve-Path -LiteralPath $candidate).ProviderPath
$toolDir = Split-Path -Parent $script:Vips
$headerPath = Join-Path $toolDir "vipsheader.exe"

$vipsVersion = (@(& $script:Vips --version 2>&1) -join " ").Trim()
Write-Host "vips      : $script:Vips（$vipsVersion）"

if (-not (Test-Path -LiteralPath $headerPath -PathType Leaf)) {
    Add-Result -Area "工具" -Check "vipsheader.exe 同目录" -Expected "存在" -Actual "缺失：$headerPath" -Verdict "FAIL"
    throw "vipsheader.exe 必须与 vips.exe 同目录（不允许跨目录拼凑两个版本）。"
}
$script:VipsHeader = (Resolve-Path -LiteralPath $headerPath).ProviderPath
$headerVersion = (@(& $script:VipsHeader --version 2>&1) -join " ").Trim()
Write-Host "vipsheader: $script:VipsHeader（$headerVersion）"

Add-Result -Area "工具" -Check "两个工具同目录" -Expected "同目录" -Actual $toolDir -Verdict "PASS"
if ($vipsVersion -eq $headerVersion) {
    $verdict = "PASS"
    if ($vipsVersion -ne $ExpectedVersion) { $verdict = "WARN" }
    Add-Result -Area "工具" -Check "版本一致" -Expected $ExpectedVersion -Actual $vipsVersion -Verdict $verdict
    if ($verdict -eq "WARN") {
        Write-Warning "版本与方案锁定值 $ExpectedVersion 不同；升级前需按方案 §3.1 重跑全部验证并记录像素/字节差异。"
    }
} else {
    Add-Result -Area "工具" -Check "版本一致" -Expected "两者相同" -Actual "vips=$vipsVersion ; vipsheader=$headerVersion" -Verdict "FAIL"
}

# ---------------------------------------------------------------------------
# 2. 格式能力
# ---------------------------------------------------------------------------
$classList = (@(& $script:Vips -l 2>&1) -join "`n")
$operationNames = New-Object System.Collections.Generic.HashSet[string]
foreach ($m in [regex]::Matches($classList, '(?m)^\s+[A-Za-z0-9]+ \(([a-z0-9]+)\)')) {
    $null = $operationNames.Add($m.Groups[1].Value)
}

$requiredLoaders = @("jpegload", "pngload", "webpload", "gifload", "tiffload")
$requiredSavers = @("jpegsave", "pngsave", "webpsave", "gifsave", "tiffsave")
$optionalOps = @("heifload", "heifsave", "jxlload", "jxlsave", "pdfload", "svgload")

$missingLoaders = @($requiredLoaders | Where-Object { -not $operationNames.Contains($_) })
$missingSavers = @($requiredSavers | Where-Object { -not $operationNames.Contains($_) })

if ($missingLoaders.Count -eq 0) {
    Add-Result -Area "格式" -Check "必需 loader" -Expected ($requiredLoaders -join ",") -Actual "全部存在" -Verdict "PASS"
} else {
    Add-Result -Area "格式" -Check "必需 loader" -Expected ($requiredLoaders -join ",") -Actual ("缺失 " + ($missingLoaders -join ",")) -Verdict "FAIL"
}
if ($missingSavers.Count -eq 0) {
    Add-Result -Area "格式" -Check "必需 saver" -Expected ($requiredSavers -join ",") -Actual "全部存在" -Verdict "PASS"
} else {
    Add-Result -Area "格式" -Check "必需 saver" -Expected ($requiredSavers -join ",") -Actual ("缺失 " + ($missingSavers -join ",")) -Verdict "FAIL"
}

$optionalPresent = @($optionalOps | Where-Object { $operationNames.Contains($_) })
Add-Result -Area "格式" -Check "可选 loader/saver" -Expected "仅信息" -Actual ("存在：" + ($optionalPresent -join ",")) -Verdict "PASS"

# ---------------------------------------------------------------------------
# 3. 工作目录与合成样本
# ---------------------------------------------------------------------------
if ($WorkRoot) {
    $work = $WorkRoot
    if (-not (Test-Path -LiteralPath $work)) { $null = New-Item -ItemType Directory -Path $work -Force }
} else {
    $work = Join-Path ([System.IO.Path]::GetTempPath()) ("vips-image-env-" + [System.Guid]::NewGuid().ToString("N").Substring(0, 8))
    $null = New-Item -ItemType Directory -Path $work -Force
}
Write-Host "工作目录: $work"

function Join-Work { param([string]$Name) return (Join-Path $work $Name) }

# 320x240 / 3 band / uchar 的 sRGB 基础样本，四通道版本通过 bandjoin_const 追加 alpha。
$rgb = Invoke-Vips @("black", (Join-Work "rgb.v"), "320", "240", "--bands", "3")
if ($rgb.ExitCode -ne 0) { throw "无法生成基础样本：$($rgb.Text)" }
$null = Invoke-Vips @("copy", (Join-Work "rgb.v"), (Join-Work "rgb_srgb.v"), "--interpretation", "srgb")
$null = Invoke-Vips @("bandjoin_const", (Join-Work "rgb_srgb.v"), (Join-Work "rgba.v"), "128")
$null = Invoke-Vips @("copy", (Join-Work "rgba.v"), (Join-Work "rgba.png"))
$null = Invoke-Vips @("jpegsave", (Join-Work "rgb_srgb.v"), (Join-Work "base.jpg"), "--Q", "92")

$rgbaBands = Get-HeaderField -Path (Join-Work "rgba.png") -Field "bands"
Add-Result -Area "样本" -Check "RGBA 样本就绪" -Expected "4" -Actual $rgbaBands.Value -Verdict $(if ($rgbaBands.Value -eq "4") { "PASS" } else { "FAIL" })

# ---------------------------------------------------------------------------
# 4. 保存契约：alpha
# ---------------------------------------------------------------------------
$jpegFromRgba = Invoke-Vips @("jpegsave", (Join-Work "rgba.png"), (Join-Work "noflatten.jpg"), "--Q", "85")
$lossBands = Get-HeaderField -Path (Join-Work "noflatten.jpg") -Field "bands"
$lossActual = "exit=$($jpegFromRgba.ExitCode) bands=$($lossBands.Value) stderr='" + $jpegFromRgba.Text + "'"
if ($jpegFromRgba.ExitCode -eq 0 -and $lossBands.Value -eq "3" -and $jpegFromRgba.Text -eq "") {
    Add-Result -Area "保存契约" -Check "jpegsave 对 RGBA 静默丢 alpha" -Expected "exit=0、无输出、bands=3（缺陷已确认）" -Actual $lossActual -Verdict "PASS"
} else {
    Add-Result -Area "保存契约" -Check "jpegsave 对 RGBA 静默丢 alpha" -Expected "exit=0、无输出、bands=3（缺陷已确认）" -Actual $lossActual -Verdict "FAIL"
}

$flat = Invoke-Vips @("flatten", (Join-Work "rgba.png"), (Join-Work "flat.v"), "--background", "255 255 255")
$flatBands = Get-HeaderField -Path (Join-Work "flat.v") -Field "bands"
$flatSave = Invoke-Vips @("jpegsave", (Join-Work "flat.v"), (Join-Work "flat.jpg"), "--Q", "85")
$flatOutBands = Get-HeaderField -Path (Join-Work "flat.jpg") -Field "bands"
if ($flat.ExitCode -eq 0 -and $flatBands.Value -eq "3" -and $flatSave.ExitCode -eq 0 -and $flatOutBands.Value -eq "3") {
    Add-Result -Area "保存契约" -Check "flatten 后可正常存 JPEG" -Expected "flatten exit=0、bands=3；输出 bands=3" -Actual "flatten=$($flatBands.Value) 输出=$($flatOutBands.Value)" -Verdict "PASS"
} else {
    Add-Result -Area "保存契约" -Check "flatten 后可正常存 JPEG" -Expected "flatten exit=0、bands=3；输出 bands=3" -Actual "flatten exit=$($flat.ExitCode) bands=$($flatBands.Value) 保存 exit=$($flatSave.ExitCode)" -Verdict "FAIL"
}

# ---------------------------------------------------------------------------
# 5. 元数据：keep=all / keep=none / 默认
# ---------------------------------------------------------------------------
$oriented = Join-Work "ori6.jpg"
New-JpegWithExifOrientation -Source (Join-Work "base.jpg") -Destination $oriented -Orientation 6
$metaSample = Join-Work "meta.jpg"
$iccPath = "C:\Windows\System32\spool\drivers\color\sRGB Color Space Profile.icm"

if (Test-Path -LiteralPath $iccPath) {
    New-JpegWithIccProfile -Source $oriented -Destination $metaSample -ProfilePath $iccPath
} else {
    Copy-Item -LiteralPath $oriented -Destination $metaSample
    Add-Result -Area "元数据" -Check "ICC 样本" -Expected "可用 ICC 文件" -Actual "系统无 ICC 配置，ICC 项跳过" -Verdict "SKIP"
}

$sourceHeader = Get-HeaderAll -Path $metaSample
$sourceHasExif = $sourceHeader -match "orientation:\s*6"
$sourceHasIcc = $sourceHeader -match "icc-profile-data:"
Add-Result -Area "元数据" -Check "样本注入" -Expected "orientation=6 且含 ICC" -Actual "exif=$sourceHasExif icc=$sourceHasIcc" -Verdict $(if ($sourceHasExif) { "PASS" } else { "FAIL" })

function Test-SavedMetadata {
    param([string]$Tag, [string]$Label, [string[]]$ExtraArguments, [bool]$ExpectExif, [bool]$ExpectIcc)
    $target = Join-Work ("keep_" + $Tag + ".jpg")
    $vipsArgs = @("jpegsave", $metaSample, $target, "--Q", "90") + $ExtraArguments
    $run = Invoke-Vips $vipsArgs
    $header = Get-HeaderAll -Path $target
    $hasExif = $header -match "orientation:"
    $hasIcc = $header -match "icc-profile-data:"
    $ok = ($run.ExitCode -eq 0) -and ($hasExif -eq $ExpectExif)
    if ($sourceHasIcc) { $ok = $ok -and ($hasIcc -eq $ExpectIcc) }
    $actual = "exit=$($run.ExitCode) exif=$hasExif icc=$hasIcc"
    $expected = "exit=0 exif=$ExpectExif icc=$ExpectIcc"
    Add-Result -Area "元数据" -Check $Label -Expected $expected -Actual $actual -Verdict $(if ($ok) { "PASS" } else { "FAIL" })
}

Test-SavedMetadata -Tag "all" -Label "keep=all 保留 EXIF+ICC" -ExtraArguments @("--keep", "all") -ExpectExif $true -ExpectIcc $true
Test-SavedMetadata -Tag "none" -Label "keep=none 清除 EXIF+ICC" -ExtraArguments @("--keep", "none") -ExpectExif $false -ExpectIcc $false
Test-SavedMetadata -Tag "default" -Label "不传 keep（默认值）" -ExtraArguments @() -ExpectExif $true -ExpectIcc $true

# vips copy 不吃 --keep：这是最容易写错的地方，必须显式记录"哪种写法会失败"。
$copyBad = Invoke-Vips @("copy", $metaSample, (Join-Work "copy_bad.jpg"), "--keep", "all", "--Q", "90")
$copyGood = Invoke-Vips @("copy", $metaSample, ((Join-Work "copy_good.jpg") + "[keep=all,Q=90]"))
if ($copyBad.ExitCode -ne 0 -and $copyGood.ExitCode -eq 0) {
    Add-Result -Area "元数据" -Check "copy 的 keep 语法" -Expected "copy --keep 失败；copy out[keep=all] 成功" -Actual "bad exit=$($copyBad.ExitCode)；good exit=$($copyGood.ExitCode)" -Verdict "PASS"
} else {
    Add-Result -Area "元数据" -Check "copy 的 keep 语法" -Expected "copy --keep 失败；copy out[keep=all] 成功" -Actual "bad exit=$($copyBad.ExitCode) msg='$($copyBad.Text)'；good exit=$($copyGood.ExitCode) msg='$($copyGood.Text)'" -Verdict "FAIL"
}

# ---------------------------------------------------------------------------
# 6. 方向：Orientation 1-8
# ---------------------------------------------------------------------------
$orientationFailures = New-Object System.Collections.ArrayList
for ($orientation = 1; $orientation -le 8; $orientation++) {
    $src = Join-Work ("ori" + $orientation + ".jpg")
    $rotated = Join-Work ("rot" + $orientation + ".v")
    New-JpegWithExifOrientation -Source (Join-Work "base.jpg") -Destination $src -Orientation $orientation
    $rot = Invoke-Vips @("autorot", $src, $rotated)
    $w = Get-HeaderField -Path $rotated -Field "width"
    $h = Get-HeaderField -Path $rotated -Field "height"
    $tag = Get-HeaderField -Path $rotated -Field "orientation"
    $expectSwap = ($orientation -ge 5)
    $dimsOk = $false
    if ($expectSwap) { $dimsOk = ($w.Value -eq "240" -and $h.Value -eq "320") } else { $dimsOk = ($w.Value -eq "320" -and $h.Value -eq "240") }
    # autorot 实测行为：像素已旋转，标签被归一到 1（等价于"不会二次旋转"）。
    # 归一与删除都能防二次旋转，但验证必须按实测值断言，不能凭文档写"已移除"。
    if (-not ($rot.ExitCode -eq 0 -and $dimsOk -and $tag.Value -eq "1")) {
        $null = $orientationFailures.Add("ori$orientation(W=$($w.Value) H=$($h.Value) tag=$($tag.Value))")
    }
}
if ($orientationFailures.Count -eq 0) {
    Add-Result -Area "方向" -Check "autorot 1-8 全档" -Expected "1-4 保持 320x240；5-8 交换为 240x320；orientation 归一到 1" -Actual "8/8 符合" -Verdict "PASS"
} else {
    Add-Result -Area "方向" -Check "autorot 1-8 全档" -Expected "1-4 保持 320x240；5-8 交换为 240x320；orientation 归一到 1" -Actual ("不符：" + ($orientationFailures -join " ")) -Verdict "FAIL"
}

# ---------------------------------------------------------------------------
# 7. 页数 / 动画检测
# ---------------------------------------------------------------------------
$multiTiff = Join-Work "multi.tif"
$null = Invoke-Vips @("tiffsave", (Join-Work "rgb_srgb.v"), $multiTiff, "--page-height", "120")
$tiffPages = Get-HeaderField -Path $multiTiff -Field "n-pages"
Add-Result -Area "动画" -Check "多页 TIFF 可识别" -Expected "n-pages=2" -Actual ("n-pages=" + $tiffPages.Value) -Verdict $(if ($tiffPages.Value -eq "2") { "PASS" } else { "FAIL" })

$singlePages = Get-HeaderField -Path (Join-Work "base.jpg") -Field "n-pages"
$singleOk = ($singlePages.ExitCode -ne 0 -and $singlePages.Value -match "not found")
Add-Result -Area "动画" -Check "单页文件无 n-pages 字段" -Expected "exit!=0 且提示 field not found（实现须按 1 页处理，不能当失败）" -Actual ("exit=" + $singlePages.ExitCode + " msg=" + $singlePages.Value) -Verdict $(if ($singleOk) { "PASS" } else { "FAIL" })

$ffmpegCmd = Get-Command ffmpeg.exe -ErrorAction SilentlyContinue
if ($ffmpegCmd) {
    $ffmpeg = $ffmpegCmd.Source
    $null = & $ffmpeg -hide_banner -loglevel error -f lavfi -i "testsrc=size=160x120:rate=5" -t 1 -loop 0 -y (Join-Work "anim.gif") 2>&1
    $null = & $ffmpeg -hide_banner -loglevel error -f lavfi -i "testsrc=size=160x120:rate=5" -t 1 -c:v libwebp_anim -loop 0 -y (Join-Work "anim.webp") 2>&1
    $null = & $ffmpeg -hide_banner -loglevel error -f lavfi -i "testsrc=size=160x120:rate=5" -t 1 -plays 0 -f apng -y (Join-Work "anim.png") 2>&1

    $gifPages = Get-HeaderField -Path (Join-Work "anim.gif") -Field "n-pages"
    Add-Result -Area "动画" -Check "动画 GIF 可识别" -Expected "n-pages>1" -Actual ("n-pages=" + $gifPages.Value) -Verdict $(if ([int]$gifPages.Value -gt 1) { "PASS" } else { "FAIL" })

    $webpPages = Get-HeaderField -Path (Join-Work "anim.webp") -Field "n-pages"
    Add-Result -Area "动画" -Check "动画 WebP 可识别" -Expected "n-pages>1" -Actual ("n-pages=" + $webpPages.Value) -Verdict $(if ([int]$webpPages.Value -gt 1) { "PASS" } else { "FAIL" })

    # APNG 是首版最危险的一类输入：文件确实是动画，但 libvips 只读到第一帧且不报错。
    $apngPath = Join-Work "anim.png"
    if (Test-Path -LiteralPath $apngPath) {
        $hasActl = Test-PngChunk -Path $apngPath -ChunkName "acTL"
        $apngPages = Get-HeaderField -Path $apngPath -Field "n-pages"
        $apngSave = Invoke-Vips @("copy", $apngPath, (Join-Work "apng_still.png"))
        $stillHasActl = Test-PngChunk -Path (Join-Work "apng_still.png") -ChunkName "acTL"
        $actual = "源有 acTL=$hasActl；n-pages=$($apngPages.Value)/exit=$($apngPages.ExitCode)；转存后 acTL=$stillHasActl"
        if ($hasActl -and $apngPages.ExitCode -ne 0 -and -not $stillHasActl) {
            Add-Result -Area "动画" -Check "APNG 对 libvips 不可见" -Expected "源含 acTL 但 n-pages 不可用，转存后动画丢失（须自行扫 acTL 拦截）" -Actual $actual -Verdict "PASS"
        } else {
            Add-Result -Area "动画" -Check "APNG 对 libvips 不可见" -Expected "源含 acTL 但 n-pages 不可用，转存后动画丢失（须自行扫 acTL 拦截）" -Actual $actual -Verdict "FAIL"
        }
    }
} else {
    Add-Result -Area "动画" -Check "动画 GIF/WebP/APNG" -Expected "ffmpeg 生成样本" -Actual "未找到 ffmpeg，跳过" -Verdict "SKIP"
}

# ---------------------------------------------------------------------------
# 8. 损坏输入：普通模式 vs --vips-fatal
# ---------------------------------------------------------------------------
$sourceBytes = [System.IO.File]::ReadAllBytes((Join-Work "base.jpg"))
$cutLength = [int]($sourceBytes.Length * 0.6)
$truncatedPath = Join-Work "truncated.jpg"
$truncated = New-Object byte[] $cutLength
[System.Array]::Copy($sourceBytes, 0, $truncated, 0, $cutLength)
[System.IO.File]::WriteAllBytes($truncatedPath, $truncated)

$plainAvg = Invoke-Vips @("avg", $truncatedPath)
$fatalAvg = Invoke-Vips @("--vips-fatal", "avg", $truncatedPath)
$fatalSave = Invoke-Vips @("--vips-fatal", "jpegsave", $truncatedPath, (Join-Work "truncated_out.jpg"), "--Q", "85")

if ($plainAvg.ExitCode -eq 0) {
    Add-Result -Area "损坏输入" -Check "普通模式静默通过" -Expected "exit=0（风险已确认，不能当验证手段）" -Actual ("exit=" + $plainAvg.ExitCode) -Verdict "PASS"
} else {
    Add-Result -Area "损坏输入" -Check "普通模式静默通过" -Expected "exit=0（风险已确认）" -Actual ("exit=" + $plainAvg.ExitCode) -Verdict "WARN"
}

if ($fatalAvg.ExitCode -ne 0 -and $fatalSave.ExitCode -ne 0 -and -not (Test-Path -LiteralPath (Join-Work "truncated_out.jpg"))) {
    # 实测退出码是 0xC0000409（无符号 3221226519 / 有符号 -1073740791），属于 libvips 主动崩溃而非正常返回。
    # 所以判定只要求"非 0"，同时把原始码打出来，避免实现里写成 'if ($code -ne 1) { ... }' 那种只认 1 的逻辑。
    $signed = $fatalAvg.ExitCode
    $unsigned = $signed
    if ($signed -lt 0) { $unsigned = $signed + 4294967296 }
    Add-Result -Area "损坏输入" -Check "--vips-fatal 失败且不留产物" -Expected "非 0 退出码、不产出文件" -Actual ("avg exit=$signed (0x" + $unsigned.ToString("X8") + ")，保存 exit=$($fatalSave.ExitCode)，产物不存在") -Verdict "PASS"
} else {
    Add-Result -Area "损坏输入" -Check "--vips-fatal 失败且不留产物" -Expected "非 0 退出码、不产出文件" -Actual ("avg exit=$($fatalAvg.ExitCode)，保存 exit=$($fatalSave.ExitCode)") -Verdict "FAIL"
}

# 尾随垃圾（相机/编辑器常见）不得被 --vips-fatal 判死，否则会误杀正常文件。
$tail = New-Object byte[] ($sourceBytes.Length + 200)
[System.Array]::Copy($sourceBytes, 0, $tail, 0, $sourceBytes.Length)
[System.IO.File]::WriteAllBytes((Join-Work "tail.jpg"), $tail)
$tailFatal = Invoke-Vips @("--vips-fatal", "avg", (Join-Work "tail.jpg"))
Add-Result -Area "损坏输入" -Check "尾随垃圾不误判" -Expected "exit=0（正常文件带尾随字节）" -Actual ("exit=" + $tailFatal.ExitCode) -Verdict $(if ($tailFatal.ExitCode -eq 0) { "PASS" } else { "WARN" })

# ---------------------------------------------------------------------------
# 9. 色彩：CMYK 与位深
# ---------------------------------------------------------------------------
$cmyk = Invoke-Vips @("colourspace", (Join-Work "rgb_srgb.v"), (Join-Work "cmyk.v"), "cmyk")
$cmykJpeg = Invoke-Vips @("jpegsave", (Join-Work "cmyk.v"), (Join-Work "cmyk.jpg"), "--Q", "85")
$cmykBands = Get-HeaderField -Path (Join-Work "cmyk.jpg") -Field "bands"
$cmykToPng = Invoke-Vips @("copy", (Join-Work "cmyk.jpg"), (Join-Work "cmyk.png"))
$pngBands = Get-HeaderField -Path (Join-Work "cmyk.png") -Field "bands"
$pngInterp = Get-EnumToken (Get-HeaderField -Path (Join-Work "cmyk.png") -Field "interpretation").Value
$cmykOk = ($cmykJpeg.ExitCode -eq 0 -and $cmykBands.Value -eq "4" -and $cmykToPng.ExitCode -eq 0 -and $pngBands.Value -eq "3")
Add-Result -Area "色彩" -Check "CMYK 存 JPEG / 转 PNG" -Expected "JPEG 保留 4 bands cmyk；转 PNG 需显式转换（朴素 cmyk->srgb，无 ICC 不准确）" -Actual ("jpeg bands=$($cmykBands.Value)；png bands=$($pngBands.Value) interp=$pngInterp") -Verdict $(if ($cmykOk) { "PASS" } else { "FAIL" })

$deep = Invoke-Vips @("cast", (Join-Work "rgb_srgb.v"), (Join-Work "rgb16.v"), "ushort", "--shift")
$deepPng = Invoke-Vips @("pngsave", (Join-Work "rgb16.v"), (Join-Work "b16.png"), "--compression", "6")
$deepFormat = Get-EnumToken (Get-HeaderField -Path (Join-Work "b16.png") -Field "format").Value
Add-Result -Area "色彩" -Check "16-bit PNG 不降位" -Expected "format=ushort" -Actual ("format=" + $deepFormat) -Verdict $(if ($deepFormat -eq "ushort") { "PASS" } else { "FAIL" })

# ---------------------------------------------------------------------------
# 10. 并发与内存（信息性）
# ---------------------------------------------------------------------------
if (-not $SkipTiming) {
    $bigPath = Join-Work "big.png"
    # 6 MP 带噪点的样本：libvips 自带的 gaussnoise 只有单波段，够用来测耗时；
    # 有 ffmpeg 时优先生成三波段彩图，更接近真实照片的编码成本。
    $noise = $null
    if ($ffmpegCmd) {
        $ffmpegForBig = $ffmpegCmd.Source
        $null = & $ffmpegForBig -hide_banner -loglevel error -f lavfi -i "testsrc2=size=3008x2008" -frames:v 1 -vf "noise=alls=18:allf=t" -y $bigPath 2>&1
        if (Test-Path -LiteralPath $bigPath) { $noise = [pscustomobject]@{ ExitCode = 0; Text = "" } }
    }
    if (-not $noise) {
        $noiseV = Join-Work "big.v"
        $noise8 = Join-Work "big8.v"
        $noise = Invoke-Vips @("gaussnoise", $noiseV, "3008", "2008", "--mean", "128", "--sigma", "45")
        if ($noise.ExitCode -eq 0) {
            $null = Invoke-Vips @("cast", $noiseV, $noise8, "uchar")
            $noise = Invoke-Vips @("pngsave", $noise8, $bigPath, "--compression", "1")
        }
    }
    if ($noise.ExitCode -ne 0) {
        Add-Result -Area "并发" -Check "大图样本" -Expected "可生成" -Actual ("exit=" + $noise.ExitCode + " " + $noise.Text) -Verdict "WARN"
    } else {
        $timings = @{}
        foreach ($threads in @(1, 8)) {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $null = Invoke-Vips @("jpegsave", $bigPath, (Join-Work ("big_c" + $threads + ".jpg")), "--Q", "85", "--vips-concurrency", "$threads")
            $sw.Stop()
            $timings[$threads] = $sw.ElapsedMilliseconds
            Add-Result -Area "并发" -Check ("单图 jpegsave concurrency=" + $threads) -Expected "信息性" -Actual ($sw.ElapsedMilliseconds.ToString() + " ms") -Verdict "PASS"
        }
        $ratio = [double]$timings[1] / [math]::Max([double]1.0, [double]$timings[8])
        $verdict = "PASS"
        $note = "线程数对单图耗时收益有限，批量并发应走多进程"
        if ($ratio -lt 1.2) { $verdict = "WARN" }
        Add-Result -Area "并发" -Check "线程数收益（1 vs 8）" -Expected "若 <1.2x 则确认需进程级并发" -Actual ("{0:N2}x —— {1}" -f $ratio, $note) -Verdict $verdict

        $serialStart = [System.Diagnostics.Stopwatch]::StartNew()
        1..4 | ForEach-Object { $null = Invoke-Vips @("jpegsave", $bigPath, (Join-Work ("seq" + $_ + ".jpg")), "--Q", "85", "--vips-concurrency", "1") }
        $serialStart.Stop()
        $parallelStart = [System.Diagnostics.Stopwatch]::StartNew()
        $procs = 1..4 | ForEach-Object {
            Start-Process -FilePath $script:Vips -ArgumentList @("jpegsave", ('"{0}"' -f $bigPath), ('"{0}"' -f (Join-Work ("par" + $_ + ".jpg"))), "--Q", "85", "--vips-concurrency", "1") -NoNewWindow -PassThru -RedirectStandardError (Join-Work ("par" + $_ + ".err"))
        }
        $procs | Wait-Process -ErrorAction SilentlyContinue
        $parallelStart.Stop()
        $serialMs = $serialStart.ElapsedMilliseconds
        $parallelMs = $parallelStart.ElapsedMilliseconds
        $speedup = 0
        if ($parallelMs -gt 0) { $speedup = [double]$serialMs / [double]$parallelMs }
        Add-Result -Area "并发" -Check "4 进程并行 vs 串行" -Expected "并行明显更快（>2x）" -Actual ("串行 ${serialMs} ms / 并行 ${parallelMs} ms = {0:N2}x" -f $speedup) -Verdict $(if ($speedup -gt 1.5) { "PASS" } else { "WARN" })
    }
    $peak = $null
    $memProbe = Start-Process -FilePath $script:Vips -ArgumentList @("jpegsave", ('"{0}"' -f (Join-Work "big.png")), ('"{0}"' -f (Join-Work "mem.jpg")), "--Q", "85", "--vips-concurrency", "1") -NoNewWindow -PassThru -RedirectStandardError (Join-Work "mem.err")
    $peak = 0
    while (-not $memProbe.HasExited) {
        try {
            $memProbe.Refresh()
            if ($memProbe.PeakWorkingSet64 -gt $peak) { $peak = $memProbe.PeakWorkingSet64 }
        } catch { }
        Start-Sleep -Milliseconds 25
    }
    if ($peak -gt 0) {
        Add-Result -Area "并发" -Check "单进程峰值内存（6 MP, concurrency=1）" -Expected "信息性" -Actual ("{0:N1} MB" -f ($peak / 1MB)) -Verdict "PASS"
    }
}

# ---------------------------------------------------------------------------
# 11. 结论
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "=== 结果矩阵 ===" -ForegroundColor Cyan
$script:Results | Format-Table -AutoSize -Wrap Area, Check, Expected, Actual, Verdict | Out-String -Width 200 | Write-Host

$failures = @($script:Results | Where-Object { $_.Verdict -eq "FAIL" })
$warnings = @($script:Results | Where-Object { $_.Verdict -eq "WARN" })
$skipped = @($script:Results | Where-Object { $_.Verdict -eq "SKIP" })

Write-Host ("汇总：PASS={0}  WARN={1}  FAIL={2}  SKIP={3}" -f `
    (@($script:Results | Where-Object { $_.Verdict -eq "PASS" }).Count), $warnings.Count, $failures.Count, $skipped.Count)

if ($failures.Count -gt 0) {
    Write-Host "[FAIL] 存在与方案契约不符的项，Phase 0 未通过；不得开始写主流水线。" -ForegroundColor Red
    foreach ($f in $failures) { Write-Host ("  - " + $f.Area + " / " + $f.Check + "：期望 " + $f.Expected + "，实测 " + $f.Actual) -ForegroundColor Red }
} else {
    Write-Host "[OK] 关键保存契约全部符合预期。" -ForegroundColor Green
}
if ($warnings.Count -gt 0) {
    Write-Host "[WARN] 以下项需要人工确认（通常不影响开工）：" -ForegroundColor Yellow
    foreach ($w in $warnings) { Write-Host ("  - " + $w.Area + " / " + $w.Check + "：" + $w.Actual) -ForegroundColor Yellow }
}

if (-not $KeepArtifacts -and -not $WorkRoot) {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
} else {
    Write-Host "样本保留在：$work"
}

if ($failures.Count -gt 0) { exit 1 }
exit 0

