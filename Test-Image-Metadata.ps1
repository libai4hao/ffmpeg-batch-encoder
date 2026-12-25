#Requires -Version 7.0
# TEST-COUNT: 25

<#
.SYNOPSIS
    图片元数据/色彩通道回归：灰度、CMYK、alpha、EXIF 方向。

.DESCRIPTION
    对应 docs/CODE-MAP.md §10.5 的 Test-Image-Metadata 条目。用 libvips 现场合成样本，断言
    "不该改的东西没被改"：

    1. 灰度 JPEG 输出仍是 1 band `b-w`——不被悄悄转成 RGB（体积会翻三倍）；
    2. CMYK JPEG 输出仍是 4 band `cmyk`——当前策略不自动转 sRGB（已写进 README 已知限制）；
    3. 带 alpha 的 PNG 输出 4 band `srgb`，报表 `HasAlpha=True`；
    4. EXIF Orientation=6 的源被 `autorot` 摆正（640×480 → 480×640），报表 `Orientation=6`，
       产物里的 orientation 归一成 1；
    5. 手工注入的 XMP APP1 与 IPTC APP13 元数据经 `--keep all` 重编码后仍存在且内容不丢。

    不覆盖：ICC 配置文件保真（另做过 sRGB ICC 手工复核，字节数保持一致，尚未固化为用例）、16-bit（已由 Test-Image-Regression.ps1 覆盖）。
    GainMap 行为：合成 XMP 样本验证"检测到增益图标记即保护性跳过"；另用两张真实 Adobe Camera Raw 增益图
    JPEG（Greg Benz 公开样片）手工实测过，libvips 8.18.8 重编码会丢掉 MPF 增益图与 hdrgm 数值，
    因此策略是不改源并记 SKIPPED_POLICY_PASSTHROUGH（真实样片有版权，未入库）。

.PARAMETER VipsPath
    libvips 的 bin 目录或 vips.exe 路径。缺省按 VIPS_HOME 与 PATH 查找。

.PARAMETER WorkRoot
    工作目录。缺省为 %TEMP%\imgmeta-<时间戳>，跑完自动删除。

.PARAMETER KeepArtifacts
    保留工作目录（排查失败用）。

.EXAMPLE
    .\Test-Image-Metadata.ps1 -VipsPath "C:\vips\bin"
#>
[CmdletBinding()]
param(
    [string]$VipsPath = "",
    [string]$WorkRoot = "",
    [switch]$KeepArtifacts
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:RepoRoot = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).ProviderPath }
$script:CompressScript = Join-Path $script:RepoRoot "Compress-Image.ps1"
$script:Results = New-Object System.Collections.ArrayList
$script:Vips = $null
$script:VipsHeader = $null
$script:Pwsh = (Get-Process -Id $PID).Path

if (-not (Test-Path -LiteralPath $script:CompressScript)) { throw "缺少主脚本：$script:CompressScript" }

# ---------------------------------------------------------------------------
# 结果记录
# ---------------------------------------------------------------------------
function Add-Result {
    param(
        [string]$Area,
        [string]$Check,
        [string]$Expected,
        [string]$Actual,
        [string]$Verdict   # PASS / FAIL / SKIP
    )
    $null = $script:Results.Add([pscustomobject]@{
        Area     = $Area
        Check    = $Check
        Expected = $Expected
        Actual   = $Actual
        Verdict  = $Verdict
    })
    $color = switch ($Verdict) { "PASS" { "Green" } "FAIL" { "Red" } default { "Gray" } }
    Write-Host ("[{0}] {1} / {2} => {3}" -f $Verdict, $Area, $Check, $Actual) -ForegroundColor $color
}

function Test-Case {
    param([string]$Name, [scriptblock]$Body)

    Write-Host ""
    Write-Host "--- $Name ---" -ForegroundColor Cyan
    try {
        & $Body
    } catch {
        Add-Result $Name "用例执行" "正常完成" "抛错：$($_.Exception.Message)" "FAIL"
    }
}

# ---------------------------------------------------------------------------
# libvips 解析与调用（路径统一转正斜杠：vips 的命令行解析会把反斜杠当转义符）
# ---------------------------------------------------------------------------
function Resolve-VipsTool {
    param([string]$ExplicitPath)

    $candidate = ""
    if (-not [string]::IsNullOrWhiteSpace($ExplicitPath)) {
        if (Test-Path -LiteralPath $ExplicitPath -PathType Container) {
            $candidate = Join-Path $ExplicitPath "vips.exe"
        } else {
            $candidate = $ExplicitPath
        }
    } elseif (-not [string]::IsNullOrWhiteSpace($env:VIPS_HOME)) {
        foreach ($relative in @("bin\vips.exe", "vips.exe")) {
            $probe = Join-Path $env:VIPS_HOME $relative
            if (Test-Path -LiteralPath $probe -PathType Leaf) { $candidate = $probe; break }
        }
    }
    if (-not $candidate) {
        $command = Get-Command "vips.exe" -ErrorAction SilentlyContinue
        if ($command) { $candidate = $command.Source }
    }
    if (-not $candidate -or -not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
        throw "找不到 vips.exe。请用 -VipsPath 指定 bin 目录或 vips.exe。"
    }
    $header = Join-Path (Split-Path -Parent $candidate) "vipsheader.exe"
    if (-not (Test-Path -LiteralPath $header -PathType Leaf)) { throw "vipsheader.exe 必须与 vips.exe 同目录：$header" }

    $script:Vips = (Resolve-Path -LiteralPath $candidate).ProviderPath
    $script:VipsHeader = (Resolve-Path -LiteralPath $header).ProviderPath
}

function Invoke-Vips {
    param([string[]]$Arguments, [switch]$AllowFailure)

    $text = & $script:Vips @Arguments 2>&1
    $code = $LASTEXITCODE
    if ($code -ne 0 -and -not $AllowFailure) {
        throw ("vips {0} 失败（退出码 {1}）：{2}" -f ($Arguments -join ' '), $code, ((@($text) -join "`n").Trim()))
    }
    return [pscustomobject]@{ ExitCode = $code; Text = (@($text) -join "`n").Trim() }
}

function ConvertTo-VipsPath([string]$Path) {
    return ($Path -replace '\\', '/')
}

function Remove-TempFile([string]$Path) {
    $windowsPath = $Path -replace '/', '\'
    if (Test-Path -LiteralPath $windowsPath) { Remove-Item -LiteralPath $windowsPath -Force }
}

function Get-FieldValue {
    # vipsheader -a 的字符串字段带注解：HUAWEI (HUAWEI, ASCII, 7 components, 7 bytes)。
    # 断言比的是值本身，取第一个 " (" 之前的部分。
    param([hashtable]$Fields, [string]$Key)
    if (-not $Fields.ContainsKey($Key)) { return $null }
    return (($Fields[$Key] -split " \(")[0]).Trim()
}

function Get-HeaderFields {
    # vipsheader -a 的 "key: value" 行解析成哈希表；只取用得到的几个字段。
    param([string]$Path)
    $text = (& $script:VipsHeader "-a" $Path 2>&1 | Out-String)
    $fields = @{}
    foreach ($line in ($text -split "`r?`n")) {
        if ($line -match '^([A-Za-z0-9_\-]+):\s?(.*)$') {
            if (-not $fields.ContainsKey($Matches[1])) { $fields[$Matches[1]] = $Matches[2] }
        }
    }
    return $fields
}

# ---------------------------------------------------------------------------
# 样本生成
# ---------------------------------------------------------------------------
function New-RgbBase {
    # 轻噪声 3 band uchar，作为灰度/CMYK/alpha 三种派生的共同底片。
    param([string]$WorkDir, [int]$Width = 640, [int]$Height = 480)

    $gray = ConvertTo-VipsPath (Join-Path $WorkDir "base-gray.v")
    $rgb = ConvertTo-VipsPath (Join-Path $WorkDir "base-rgb.v")
    Invoke-Vips @("gaussnoise", $gray, "$Width", "$Height", "--mean", "128", "--sigma", "18") | Out-Null
    Invoke-Vips @("bandjoin", "$gray $gray $gray", $rgb) | Out-Null
    return [pscustomobject]@{ Gray = $gray; Rgb = $rgb }
}

function Add-ExifOrientation {
    # 往 JPEG 的 SOI 之后插一个 APP1/Exif 段，只带 IFD0（Orientation，可选相机标签）。
    # 手工构造的原因：libvips 命令行没有"写 EXIF"的入口，而这一段恰好是 autorot 的输入。
    # -WithCameraTags 额外写 Make/Model/DateTime，用来验证"重编码不丢相机元数据"
    # （2026-12-01 用三张真机手机照片实测：重编码前后 vipsheader -a 的 79 个字段完全一致）。
    param([string]$SourcePath, [string]$TargetPath, [int]$Orientation = 6, [switch]$WithCameraTags)

    $tags = if ($WithCameraTags) {
        [ordered]@{
            Make     = [Text.Encoding]::ASCII.GetBytes("HUAWEI" + [char]0)
            Model    = [Text.Encoding]::ASCII.GetBytes("COR-AL10" + [char]0)
            DateTime = [Text.Encoding]::ASCII.GetBytes("2022:06:08 08:06:03" + [char]0)
        }
    } else { $null }
    $entryCount = if ($WithCameraTags) { 4 } else { 1 }
    $dataStart = 8 + 2 + (12 * $entryCount) + 4

    $data = New-Object System.Collections.Generic.List[byte]
    $offsets = @{}
    if ($WithCameraTags) {
        foreach ($name in $tags.Keys) {
            $offsets[$name] = $dataStart + $data.Count
            $data.AddRange($tags[$name])
        }
    }

    $tiff = New-Object System.Collections.Generic.List[byte]
    $tiff.AddRange([byte[]](0x49, 0x49, 0x2A, 0x00, 0x08, 0x00, 0x00, 0x00))
    $tiff.Add([byte]$entryCount)
    $tiff.Add([byte]0x00)

    # TIFF 要求条目按 tag 升序：Make(0x010F) / Model(0x0110) / Orientation(0x0112) / DateTime(0x0132)
    $writeEntry = {
        param([int]$Tag, [int]$Type, [long]$Count, [long]$Value)
        $tiff.Add([byte]($Tag -band 0xFF)); $tiff.Add([byte](($Tag -shr 8) -band 0xFF))
        $tiff.Add([byte]$Type); $tiff.Add([byte]0x00)
        for ($i = 0; $i -lt 4; $i++) { $tiff.Add([byte](($Count -shr (8 * $i)) -band 0xFF)) }
        for ($i = 0; $i -lt 4; $i++) { $tiff.Add([byte](($Value -shr (8 * $i)) -band 0xFF)) }
    }
    if ($WithCameraTags) {
        & $writeEntry 0x010F 2 $tags.Make.Length $offsets.Make
        & $writeEntry 0x0110 2 $tags.Model.Length $offsets.Model
    }
    & $writeEntry 0x0112 3 1 ([long]$Orientation)
    if ($WithCameraTags) { & $writeEntry 0x0132 2 $tags.DateTime.Length $offsets.DateTime }
    $tiff.AddRange([byte[]](0x00, 0x00, 0x00, 0x00))          # next IFD = 0
    $tiff.AddRange($data.ToArray())

    $payload = New-Object System.Collections.Generic.List[byte]
    $payload.AddRange([Text.Encoding]::ASCII.GetBytes("Exif"))
    $payload.AddRange([byte[]](0, 0))
    $payload.AddRange($tiff.ToArray())

    $length = $payload.Count + 2
    $app1 = New-Object System.Collections.Generic.List[byte]
    $app1.AddRange([byte[]]@(0xFF, 0xE1, [byte](($length -shr 8) -band 0xFF), [byte]($length -band 0xFF)))
    $app1.AddRange($payload.ToArray())

    $jpeg = [IO.File]::ReadAllBytes($SourcePath)
    $composed = New-Object System.Collections.Generic.List[byte]
    $composed.AddRange([byte[]]@($jpeg[0], $jpeg[1]))          # SOI
    $composed.AddRange($app1.ToArray())
    $composed.AddRange([byte[]]$jpeg[2..($jpeg.Length - 1)])
    [IO.File]::WriteAllBytes($TargetPath, $composed.ToArray())
}

function Add-XmpAndIptc {
    # 手工往 JPEG 插 APP1/XMP 与 APP13/IPTC（libvips 命令行不能写这两类元数据）。
    # 结构按 JPEG/Photoshop 资源块规范构造，供验证 --keep all 重编码不丢内容。
    param([string]$SourcePath, [string]$TargetPath)

    $newAppSegment = {
        param([byte]$Marker, [byte[]]$Payload)
        $length = $Payload.Length + 2
        $list = [Collections.Generic.List[byte]]::new()
        $list.Add(0xFF); $list.Add($Marker)
        $list.Add([byte](($length -shr 8) -band 0xFF)); $list.Add([byte]($length -band 0xFF))
        $list.AddRange($Payload)
        return [byte[]]$list.ToArray()
    }
    $insertSegment = {
        param([byte[]]$Jpeg, [byte[]]$Segment)
        $list = [Collections.Generic.List[byte]]::new()
        $list.Add($Jpeg[0]); $list.Add($Jpeg[1])
        $list.AddRange($Segment)
        $list.AddRange([byte[]]$Jpeg[2..($Jpeg.Length - 1)])
        return [byte[]]$list.ToArray()
    }

    $xmp = @'
<?xpacket begin="﻿" id="W5M0MpCehiHzreSzNTczkc9d"?>
<x:xmpmeta xmlns:x="adobe:ns:meta/">
 <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
  <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/">
   <dc:title><rdf:Alt><rdf:li xml:lang="x-default">FBE-META-XMP-TITLE</rdf:li></rdf:Alt></dc:title>
   <dc:subject><rdf:Bag><rdf:li>FBE-META-KEYWORD</rdf:li></rdf:Bag></dc:subject>
  </rdf:Description>
 </rdf:RDF>
</x:xmpmeta>
<?xpacket end="w"?>
'@
    $app1 = [Collections.Generic.List[byte]]::new()
    $app1.AddRange([Text.Encoding]::ASCII.GetBytes("http://ns.adobe.com/xap/1.0/" + [char]0))
    $app1.AddRange([Text.Encoding]::UTF8.GetBytes($xmp))

    $newIptcDataset = {
        param([int]$Record, [int]$Dataset, [string]$Value)
        $bytes = [Text.Encoding]::UTF8.GetBytes($Value)
        $list = [Collections.Generic.List[byte]]::new()
        $list.Add(0x1C); $list.Add([byte]$Record); $list.Add([byte]$Dataset)
        $list.Add([byte](($bytes.Length -shr 8) -band 0xFF)); $list.Add([byte]($bytes.Length -band 0xFF))
        $list.AddRange($bytes)
        return [byte[]]$list.ToArray()
    }
    $iptc = [Collections.Generic.List[byte]]::new()
    $iptc.AddRange([byte[]](& $newIptcDataset 2 5 "FBE-META-IPTC-TITLE"))
    $iptc.AddRange([byte[]](& $newIptcDataset 2 25 "FBE-META-IPTC-KEYWORD"))
    $iptc.AddRange([byte[]](& $newIptcDataset 2 120 "FBE-META-IPTC-CAPTION"))
    $iptcBytes = $iptc.ToArray()

    $app13 = [Collections.Generic.List[byte]]::new()
    $app13.AddRange([Text.Encoding]::ASCII.GetBytes("Photoshop 3.0" + [char]0))
    $app13.AddRange([Text.Encoding]::ASCII.GetBytes("8BIM"))
    $app13.AddRange([byte[]](0x04, 0x04))
    $app13.AddRange([byte[]](0x00, 0x00))
    for ($i = 3; $i -ge 0; $i--) { $app13.Add([byte](($iptcBytes.Length -shr (8 * $i)) -band 0xFF)) }
    $app13.AddRange($iptcBytes)
    if (($iptcBytes.Length % 2) -eq 1) { $app13.Add(0) }

    $jpeg = [IO.File]::ReadAllBytes($SourcePath)
    $jpeg = [byte[]](& $insertSegment $jpeg ([byte[]](& $newAppSegment 0xE1 ([byte[]]$app1.ToArray()))))
    $jpeg = [byte[]](& $insertSegment $jpeg ([byte[]](& $newAppSegment 0xED ([byte[]]$app13.ToArray()))))
    [IO.File]::WriteAllBytes($TargetPath, $jpeg)
}

function Add-GainMapXmp {
    # 往 JPEG 的 SOI 之后插一个带 GainMap 标记的 APP1/XMP 段，模拟 Adobe/UltraHDR 的 hdrgm 元数据。
    param([string]$SourcePath, [string]$TargetPath)

    $xmp = @'
<?xpacket begin="﻿" id="W5M0MpCehiHzreSzNTczkc9d"?>
<x:xmpmeta xmlns:x="adobe:ns:meta/">
 <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
  <rdf:Description rdf:about="" xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/"
   hdrgm:Version="1.0" hdrgm:GainMapMax="3.0" hdrgm:HDRCapacityMax="2.0"/>
 </rdf:RDF>
</x:xmpmeta>
<?xpacket end="w"?>
'@
    $payload = [Collections.Generic.List[byte]]::new()
    $payload.AddRange([Text.Encoding]::ASCII.GetBytes("http://ns.adobe.com/xap/1.0/" + [char]0))
    $payload.AddRange([Text.Encoding]::UTF8.GetBytes($xmp))
    $payloadBytes = $payload.ToArray()
    $length = $payloadBytes.Length + 2
    $segment = [Collections.Generic.List[byte]]::new()
    $segment.Add(0xFF); $segment.Add(0xE1)
    $segment.Add([byte](($length -shr 8) -band 0xFF)); $segment.Add([byte]($length -band 0xFF))
    $segment.AddRange($payloadBytes)

    $jpeg = [IO.File]::ReadAllBytes($SourcePath)
    $composed = [Collections.Generic.List[byte]]::new()
    $composed.Add($jpeg[0]); $composed.Add($jpeg[1])
    $composed.AddRange($segment.ToArray())
    $composed.AddRange([byte[]]$jpeg[2..($jpeg.Length - 1)])
    [IO.File]::WriteAllBytes($TargetPath, $composed.ToArray())
}

function Test-JpegContainsAscii([string]$Path, [string]$Text) {
    $bytes = [IO.File]::ReadAllBytes($Path)
    $asciiHaystack = [Text.Encoding]::GetEncoding(28591).GetString($bytes)
    return $asciiHaystack.Contains($Text)
}

# ---------------------------------------------------------------------------
# 调用主脚本与读取结果
# ---------------------------------------------------------------------------
function Invoke-Compress {
    param([string[]]$Arguments)

    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $script:Pwsh
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    foreach ($argument in (@("-NoProfile", "-NonInteractive", "-File", $script:CompressScript) + $Arguments)) {
        [void]$psi.ArgumentList.Add([string]$argument)
    }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $psi
    [void]$process.Start()
    $outTask = $process.StandardOutput.ReadToEndAsync()
    $errTask = $process.StandardError.ReadToEndAsync()
    $process.WaitForExit()
    $text = ($outTask.GetAwaiter().GetResult() + $errTask.GetAwaiter().GetResult())
    # 必须在 Dispose 之前取：Dispose 之后 ExitCode 读不到（会变成空值，退出码断言假失败）。
    $code = $process.ExitCode
    $process.Dispose()
    return [pscustomobject]@{ ExitCode = $code; Output = $text }
}

function Get-ReportRows {
    param([string]$OutDir)
    $logDir = Join-Path $OutDir "_logs"
    if (-not (Test-Path -LiteralPath $logDir)) { return @() }
    $report = Get-ChildItem -LiteralPath $logDir -Filter "report-image-*.csv" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime | Select-Object -Last 1
    if (-not $report) { return @() }
    return @(Import-Csv -LiteralPath $report.FullName)
}

# ---------------------------------------------------------------------------
# 环境准备
# ---------------------------------------------------------------------------
Resolve-VipsTool $VipsPath
$version = (& $script:Vips --version 2>&1 | Select-Object -First 1).Trim()
Write-Host "仓库：$script:RepoRoot" -ForegroundColor Cyan
Write-Host "libvips：$version（$script:Vips）" -ForegroundColor Cyan

if ([string]::IsNullOrWhiteSpace($WorkRoot)) {
    if ([string]::IsNullOrWhiteSpace($env:TEMP)) { throw "TEMP 为空，请用 -WorkRoot 显式指定工作目录。" }
    $WorkRoot = Join-Path $env:TEMP ("imgmeta-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
}
if (-not (Test-Path -LiteralPath $WorkRoot)) { [void][IO.Directory]::CreateDirectory($WorkRoot) }
$WorkRoot = (Resolve-Path -LiteralPath $WorkRoot).ProviderPath
Write-Host "工作目录：$WorkRoot" -ForegroundColor Cyan

function New-CaseDir([string]$Name) {
    $dir = Join-Path $WorkRoot $Name
    foreach ($child in @("src", "out", "tmp")) {
        [void][IO.Directory]::CreateDirectory((Join-Path $dir $child))
    }
    return $dir
}

try {
    # =======================================================================
    # 用例 1：色彩通道与 alpha 保真
    # =======================================================================
    Test-Case "通道与 alpha" {
        $dir = New-CaseDir "channels"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        $tmp = Join-Path $dir "tmp"
        $base = New-RgbBase $tmp

        Invoke-Vips @("jpegsave", $base.Gray, (ConvertTo-VipsPath (Join-Path $src "gray.jpg")), "--Q", "100") | Out-Null
        $cmyk = ConvertTo-VipsPath (Join-Path $tmp "cmyk.v")
        Invoke-Vips @("colourspace", $base.Rgb, $cmyk, "cmyk") | Out-Null
        Invoke-Vips @("jpegsave", $cmyk, (ConvertTo-VipsPath (Join-Path $src "cmyk.jpg")), "--Q", "100") | Out-Null
        $rgba = ConvertTo-VipsPath (Join-Path $tmp "rgba.v")
        Invoke-Vips @("bandjoin_const", $base.Rgb, $rgba, "128") | Out-Null
        Invoke-Vips @("pngsave", $rgba, (ConvertTo-VipsPath (Join-Path $src "alpha.png")), "--compression", "1") | Out-Null

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out

        $grayHeader = Get-HeaderFields (Join-Path $out "gray.jpg")
        $grayOk = $grayHeader.ContainsKey("bands") -and [int]$grayHeader["bands"] -eq 1 -and $grayHeader["interpretation"] -eq "b-w"
        Add-Result "通道与 alpha" "灰度保持 1 band b-w" "bands=1 / b-w" "bands=$(if ($grayHeader.ContainsKey('bands')) { $grayHeader['bands'] } else { '-' }) / $(if ($grayHeader.ContainsKey('interpretation')) { $grayHeader['interpretation'] } else { '-' })" $(if ($grayOk) { "PASS" } else { "FAIL" })

        $cmykHeader = Get-HeaderFields (Join-Path $out "cmyk.jpg")
        $cmykOk = $cmykHeader.ContainsKey("bands") -and [int]$cmykHeader["bands"] -eq 4 -and $cmykHeader["interpretation"] -eq "cmyk"
        Add-Result "通道与 alpha" "CMYK 保持 4 band cmyk" "bands=4 / cmyk（不自动转 sRGB）" "bands=$(if ($cmykHeader.ContainsKey('bands')) { $cmykHeader['bands'] } else { '-' }) / $(if ($cmykHeader.ContainsKey('interpretation')) { $cmykHeader['interpretation'] } else { '-' })" $(if ($cmykOk) { "PASS" } else { "FAIL" })

        $cmykManifest = $null
        try { $cmykManifest = [IO.File]::ReadAllText((Join-Path $out "cmyk.jpg.image-batch.json"), [Text.UTF8Encoding]::new($false)) | ConvertFrom-Json } catch {}
        $cmykPassOk = $null -ne $cmykManifest -and [string]$cmykManifest.sourceInterpretation -eq "cmyk" -and [string]$cmykManifest.outputInterpretation -eq "cmyk" -and [string]$cmykManifest.colorConversion -eq ""
        Add-Result "通道与 alpha" "CMYK JPEG 直通不记色彩转换" "cmyk -> cmyk / colorConversion 为空" "$(if ($cmykManifest) { "$($cmykManifest.sourceInterpretation) -> $($cmykManifest.outputInterpretation) / '$($cmykManifest.colorConversion)'" } else { '(无清单)' })" $(if ($cmykPassOk) { "PASS" } else { "FAIL" })

        $alphaHeader = Get-HeaderFields (Join-Path $out "alpha.png")
        $alphaRow = $rows | Where-Object File -eq "alpha.png"
        $alphaOk = $alphaHeader.ContainsKey("bands") -and [int]$alphaHeader["bands"] -eq 4 -and
            $alphaHeader["interpretation"] -eq "srgb" -and $alphaRow -and ([string]$alphaRow.HasAlpha -eq "True")
        Add-Result "通道与 alpha" "alpha 保留且报表标 HasAlpha" "bands=4 / srgb / HasAlpha=True" "bands=$(if ($alphaHeader.ContainsKey('bands')) { $alphaHeader['bands'] } else { '-' }) / $(if ($alphaHeader.ContainsKey('interpretation')) { $alphaHeader['interpretation'] } else { '-' }) / HasAlpha=$(if ($alphaRow) { $alphaRow.HasAlpha } else { '-' })" $(if ($alphaOk) { "PASS" } else { "FAIL" })

        Add-Result "通道与 alpha" "退出码" "0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 2：EXIF Orientation 被 autorot 摆正
    # =======================================================================
    Test-Case "EXIF 方向" {
        $dir = New-CaseDir "orientation"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        $tmp = Join-Path $dir "tmp"
        $base = New-RgbBase $tmp

        $plain = Join-Path $tmp "plain.jpg"
        Invoke-Vips @("jpegsave", $base.Rgb, (ConvertTo-VipsPath $plain), "--Q", "100") | Out-Null
        Add-ExifOrientation -SourcePath $plain -TargetPath (Join-Path $src "rot6.jpg") -Orientation 6
        # 手机照片的常态：IFD0 里同时有 Make/Model/DateTime 和方向。真机实测这三项在重编码后原样保留，
        # 这里固化成断言，避免以后换 jpegsave 参数（例如加 --strip）时静默丢相机信息。
        Add-ExifOrientation -SourcePath $plain -TargetPath (Join-Path $src "camera.jpg") -Orientation 6 -WithCameraTags

        $sourceHeader = Get-HeaderFields (Join-Path $src "rot6.jpg")
        Add-Result "EXIF 方向" "样本带 Orientation=6" "orientation=6" "orientation=$(if ($sourceHeader.ContainsKey('orientation')) { $sourceHeader['orientation'] } else { '-' })" $(if ($sourceHeader.ContainsKey('orientation') -and $sourceHeader['orientation'] -eq "6") { "PASS" } else { "FAIL" })

        $srcCamera = Get-HeaderFields (Join-Path $src "camera.jpg")
        $srcTagsOk = (Get-FieldValue $srcCamera "exif-ifd0-Make") -eq "HUAWEI" -and (Get-FieldValue $srcCamera "exif-ifd0-Model") -eq "COR-AL10" -and (Get-FieldValue $srcCamera "exif-ifd0-DateTime") -eq "2022:06:08 08:06:03"
        Add-Result "EXIF 方向" "样本带相机标签" "Make=HUAWEI / Model=COR-AL10 / DateTime=2022:06:08 08:06:03" "Make=$(Get-FieldValue $srcCamera 'exif-ifd0-Make') / Model=$(Get-FieldValue $srcCamera 'exif-ifd0-Model') / DateTime=$(Get-FieldValue $srcCamera 'exif-ifd0-DateTime')" $(if ($srcTagsOk) { "PASS" } else { "FAIL" })

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out
        $row = $rows | Where-Object File -eq "rot6.jpg"
        $rotated = $row -and ([int]$row.OutputWidth -eq 480) -and ([int]$row.OutputHeight -eq 640)
        Add-Result "EXIF 方向" "autorot 把 640×480 摆成 480×640" "480x640" "$(if ($row) { "$($row.OutputWidth)x$($row.OutputHeight)" } else { '(无记录)' })" $(if ($rotated) { "PASS" } else { "FAIL" })

        $reportOrientation = if ($row) { [string]$row.Orientation } else { "-" }
        Add-Result "EXIF 方向" "报表记录源方向" "Orientation=6" "Orientation=$reportOrientation" $(if ($reportOrientation -eq "6") { "PASS" } else { "FAIL" })

        $outHeader = Get-HeaderFields (Join-Path $out "rot6.jpg")
        $normalized = $outHeader.ContainsKey("orientation") -and $outHeader["orientation"] -eq "1"
        Add-Result "EXIF 方向" "产物方向归一为 1" "orientation=1" "orientation=$(if ($outHeader.ContainsKey('orientation')) { $outHeader['orientation'] } else { '(无)' })" $(if ($normalized) { "PASS" } else { "FAIL" })

        $outCamera = Get-HeaderFields (Join-Path $out "camera.jpg")
        $kept = @("Make", "Model", "DateTime") | ForEach-Object { "exif-ifd0-$_" } | Where-Object { $outCamera.ContainsKey($_) }
        $tagsOk = (Get-FieldValue $outCamera "exif-ifd0-Make") -eq "HUAWEI" -and (Get-FieldValue $outCamera "exif-ifd0-Model") -eq "COR-AL10" -and (Get-FieldValue $outCamera "exif-ifd0-DateTime") -eq "2022:06:08 08:06:03"
        Add-Result "EXIF 方向" "重编码保留相机标签" "Make/Model/DateTime 三项原样保留" "$($kept.Count)/3 项（Make=$(Get-FieldValue $outCamera 'exif-ifd0-Make') / Model=$(Get-FieldValue $outCamera 'exif-ifd0-Model') / DateTime=$(Get-FieldValue $outCamera 'exif-ifd0-DateTime')）" $(if ($tagsOk) { "PASS" } else { "FAIL" })
        Add-Result "EXIF 方向" "退出码" "0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 3：XMP / IPTC 元数据重编码保留
    # =======================================================================
    Test-Case "XMP/IPTC 元数据" {
        $dir = New-CaseDir "xmp-iptc"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        $tmp = Join-Path $dir "tmp"
        $base = New-RgbBase $tmp
        $plain = Join-Path $tmp "plain.jpg"
        Invoke-Vips @("jpegsave", $base.Rgb, (ConvertTo-VipsPath $plain), "--Q", "100") | Out-Null
        Add-XmpAndIptc -SourcePath $plain -TargetPath (Join-Path $src "meta.jpg")

        $srcHeader = Get-HeaderFields (Join-Path $src "meta.jpg")
        $srcHasMeta = $srcHeader.ContainsKey("xmp-data") -and $srcHeader.ContainsKey("iptc-data") -and
            (Test-JpegContainsAscii (Join-Path $src "meta.jpg") "FBE-META-XMP-TITLE") -and
            (Test-JpegContainsAscii (Join-Path $src "meta.jpg") "FBE-META-IPTC-CAPTION")
        Add-Result "XMP/IPTC 元数据" "样本同时带 XMP 与 IPTC" "xmp-data / iptc-data 存在且标记文本可读" "xmp-data=$(if ($srcHeader.ContainsKey('xmp-data')) { $srcHeader['xmp-data'] } else { '-' }) / iptc-data=$(if ($srcHeader.ContainsKey('iptc-data')) { $srcHeader['iptc-data'] } else { '-' })" $(if ($srcHasMeta) { "PASS" } else { "FAIL" })

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $outPath = Join-Path $out "meta.jpg"
        $outHeader = Get-HeaderFields $outPath
        $outHasMeta = $outHeader.ContainsKey("xmp-data") -and $outHeader.ContainsKey("iptc-data") -and
            (Test-JpegContainsAscii $outPath "FBE-META-XMP-TITLE") -and
            (Test-JpegContainsAscii $outPath "FBE-META-IPTC-TITLE") -and
            (Test-JpegContainsAscii $outPath "FBE-META-IPTC-CAPTION")
        Add-Result "XMP/IPTC 元数据" "重编码保留 XMP 与 IPTC 内容" "xmp-data / iptc-data 仍在，标题与说明文本不丢" "xmp-data=$(if ($outHeader.ContainsKey('xmp-data')) { $outHeader['xmp-data'] } else { '-' }) / iptc-data=$(if ($outHeader.ContainsKey('iptc-data')) { $outHeader['iptc-data'] } else { '-' })" $(if ($outHasMeta) { "PASS" } else { "FAIL" })
        Add-Result "XMP/IPTC 元数据" "退出码" "0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 4：CMYK 显式转换 PNG 时记录朴素色彩转换
    # =======================================================================
    Test-Case "CMYK 格式转换记录" {
        $dir = New-CaseDir "cmyk-convert"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        $tmp = Join-Path $dir "tmp"
        $base = New-RgbBase $tmp
        $cmyk = ConvertTo-VipsPath (Join-Path $tmp "cmyk.v")
        Invoke-Vips @("colourspace", $base.Rgb, $cmyk, "cmyk") | Out-Null
        Invoke-Vips @("jpegsave", $cmyk, (ConvertTo-VipsPath (Join-Path $src "cmyk.jpg")), "--Q", "100") | Out-Null

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-TargetFormat", "PNG", "-VipsPath", $script:Vips, "-ExitWithCode")
        $outPath = Join-Path $out "cmyk.png"
        $outHeader = Get-HeaderFields $outPath
        $pngOk = $outHeader.ContainsKey("bands") -and [int]$outHeader["bands"] -eq 3 -and $outHeader["interpretation"] -eq "srgb"
        Add-Result "CMYK 格式转换记录" "CMYK JPEG -> PNG 输出 srgb" "bands=3 / srgb" "bands=$(if ($outHeader.ContainsKey('bands')) { $outHeader['bands'] } else { '-' }) / $(if ($outHeader.ContainsKey('interpretation')) { $outHeader['interpretation'] } else { '-' })" $(if ($pngOk) { "PASS" } else { "FAIL" })

        $manifest = $null
        try { $manifest = [IO.File]::ReadAllText((Join-Path $out "cmyk.png.image-batch.json"), [Text.UTF8Encoding]::new($false)) | ConvertFrom-Json } catch {}
        $manifestOk = $null -ne $manifest -and [string]$manifest.sourceInterpretation -eq "cmyk" -and [string]$manifest.outputInterpretation -eq "srgb" -and [string]$manifest.colorConversion -eq "naive-cmyk-to-srgb"
        Add-Result "CMYK 格式转换记录" "清单记录来源与色彩转换" "cmyk -> srgb / naive-cmyk-to-srgb" "$(if ($manifest) { "$($manifest.sourceInterpretation) -> $($manifest.outputInterpretation) / $($manifest.colorConversion)" } else { '(无清单)' })" $(if ($manifestOk) { "PASS" } else { "FAIL" })

        $summary = $null
        $summaryFile = Get-ChildItem -LiteralPath (Join-Path $out "_logs") -Filter "summary-image-*.json" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1
        if ($summaryFile) { try { $summary = [IO.File]::ReadAllText($summaryFile.FullName, [Text.UTF8Encoding]::new($false)) | ConvertFrom-Json } catch {} }
        $conversionCount = 0
        if ($summary -and $summary.PSObject.Properties["colorConversions"] -and $summary.colorConversions.PSObject.Properties["naive-cmyk-to-srgb"]) {
            $conversionCount = [int]$summary.colorConversions."naive-cmyk-to-srgb"
        }
        Add-Result "CMYK 格式转换记录" "summary 统计转换次数" "naive-cmyk-to-srgb=1" "$(if ($summary) { "naive-cmyk-to-srgb=$conversionCount" } else { '(无汇总)' })" $(if ($conversionCount -eq 1) { "PASS" } else { "FAIL" })

        $eventsFile = Get-ChildItem -LiteralPath (Join-Path $out "_logs") -Filter "events-image-*.jsonl" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1
        $hasEvent = $false
        if ($eventsFile) { $hasEvent = $null -ne (Select-String -LiteralPath $eventsFile.FullName -SimpleMatch "color-conversion-naive-cmyk" -Quiet) }
        Add-Result "CMYK 格式转换记录" "事件流有朴素转换事件" "color-conversion-naive-cmyk" "$(if ($hasEvent) { '存在' } else { '缺失' })" $(if ($hasEvent) { "PASS" } else { "FAIL" })

        Add-Result "CMYK 格式转换记录" "退出码" "0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 5：GainMap JPEG 保护性跳过（不重压、不丢增益图）
    # =======================================================================
    Test-Case "GainMap JPEG 保护性跳过" {
        $dir = New-CaseDir "gainmap-skip"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        $tmp = Join-Path $dir "tmp"
        $base = New-RgbBase $tmp
        $plain = Join-Path $tmp "plain.jpg"
        Invoke-Vips @("jpegsave", $base.Rgb, (ConvertTo-VipsPath $plain), "--Q", "100") | Out-Null
        $srcFile = Join-Path $src "hdr-gainmap.jpg"
        Add-GainMapXmp -SourcePath $plain -TargetPath $srcFile

        $hasMarker = Test-JpegContainsAscii $srcFile "hdrgm:GainMapMax"
        Add-Result "GainMap 保护" "样本可检出 GainMap 标记" "hdrgm:GainMapMax 存在" $(if ($hasMarker) { "存在" } else { "缺失" }) $(if ($hasMarker) { "PASS" } else { "FAIL" })

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = @(Get-ReportRows $out)
        $statusOk = ($rows.Count -eq 1 -and [string]$rows[0].Status -eq "SKIPPED_POLICY_PASSTHROUGH")
        Add-Result "GainMap 保护" "状态为策略直通跳过" "SKIPPED_POLICY_PASSTHROUGH" "$(if ($rows.Count -gt 0) { $rows[0].Status } else { '(无记录)' })" $(if ($statusOk) { "PASS" } else { "FAIL" })

        $noOutput = -not (Test-Path -LiteralPath (Join-Path $out "hdr-gainmap.jpg"))
        Add-Result "GainMap 保护" "不产出压缩产物（源文件保持原样）" "输出目录无 hdr-gainmap.jpg" $(if ($noOutput) { "无产物" } else { "产物存在" }) $(if ($noOutput) { "PASS" } else { "FAIL" })

        $eventsFile = Get-ChildItem -LiteralPath (Join-Path $out "_logs") -Filter "events-image-*.jsonl" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1
        $hasEvent = $false
        if ($eventsFile) { $hasEvent = $null -ne (Select-String -LiteralPath $eventsFile.FullName -SimpleMatch "file-skipped-gainmap" -Quiet) }
        Add-Result "GainMap 保护" "事件流有 GainMap 跳过事件" "file-skipped-gainmap" "$(if ($hasEvent) { '存在' } else { '缺失' })" $(if ($hasEvent) { "PASS" } else { "FAIL" })

        Add-Result "GainMap 保护" "退出码" "0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
    }
} finally {
    $pass = @($script:Results | Where-Object Verdict -eq "PASS").Count
    $fail = @($script:Results | Where-Object Verdict -eq "FAIL").Count
    $skip = @($script:Results | Where-Object Verdict -eq "SKIP").Count

    Write-Host ""
    $script:Results | Format-Table -AutoSize -Wrap Area, Check, Expected, Actual, Verdict | Out-String -Width 200 | Write-Host
    Write-Host ("图片元数据：PASS {0} / FAIL {1} / SKIP {2}（共 {3} 项）" -f $pass, $fail, $skip, $script:Results.Count) -ForegroundColor $(if ($fail -gt 0) { "Red" } else { "Green" })

    if ($KeepArtifacts) {
        Write-Host "工作目录保留：$WorkRoot"
    } elseif (Test-Path -LiteralPath $WorkRoot) {
        try { Remove-Item -LiteralPath $WorkRoot -Recurse -Force } catch { Write-Host "清理工作目录失败：$($_.Exception.Message)" -ForegroundColor Yellow }
    }
}

if (@($script:Results | Where-Object Verdict -eq "FAIL").Count -gt 0) { exit 1 }
exit 0
