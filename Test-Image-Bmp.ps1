#Requires -Version 7.0
# TEST-COUNT: 17

<#
.SYNOPSIS
    BMP 输入回归：1/8/24/32 位单页 BMP 默认落 PNG、行序无关、alpha 保留、显式目标与伪装扩展名。

.DESCRIPTION
    对应 docs/IMAGE-COMPRESSION-PROJECT-PLAN.md §13 Phase 5 的第二个格式（BMP）。
    和 TIFF 一样，BMP 只作为"源"支持：`-TargetFormat Source` 时 Get-ImageTargetFormat 映射到 PNG，
    不新增 bmpsave 写端（本机 libvips 构建也确实没有 bmpsave，读 BMP 走的是 magickload）。

    样本全部手写 BITMAPINFOHEADER：`bmpsave` 不存在，只能自己拼文件头。
    覆盖点：
      - 1 位调色板、8 位调色板、24 位真彩、32 位带 alpha 四种位深都能读，输出统一 3/4 band srgb PNG；
      - 负高度（top-down）与正高度（bottom-up）存同一张图时必须产出逐字节相同的 PNG——行序由加载器负责；
      - 32 位 BMP 的 alpha 不被丢弃（PNG 4 band、报表 HasAlpha=True、alpha 均值可核对）；
      - 显式 `-TargetFormat JPEG` 仍受"带透明必须给 -AlphaBackground"约束；
      - `.BMP` 大小写与"BMP 扩展名 + JPEG 内容"的伪装。

.PARAMETER VipsPath
    libvips 的 bin 目录或 vips.exe 路径。缺省按 VIPS_HOME 与 PATH 查找。

.PARAMETER WorkRoot
    工作目录。缺省为 %TEMP%\imgbmp-test-<时间戳>，跑完自动删除。

.PARAMETER KeepArtifacts
    保留工作目录（排查失败用）。

.EXAMPLE
    .\Test-Image-Bmp.ps1 -VipsPath "C:\vips\bin"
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

function Get-HeaderFields {
    # vipsheader 输出形如 "C:/dir/a.png: 640x480 uchar, 3 bands, srgb, pngload"；前缀允许任意字符。
    param([string]$Path)

    $text = (& $script:VipsHeader (ConvertTo-VipsPath $Path) 2>&1 | Select-Object -First 1)
    $text = ([string]$text).Trim()
    $fields = [ordered]@{ Raw = $text; Width = 0; Height = 0; Format = ""; Bands = 0; Interpretation = ""; Loader = "" }
    if ($text -match '^.*?(\d+)x(\d+)\s+(\w+),\s+(\d+)\s+band[s]?,\s*([^,]+),\s*(\w+)$') {
        $fields.Width = [int]$Matches[1]
        $fields.Height = [int]$Matches[2]
        $fields.Format = $Matches[3]
        $fields.Bands = [int]$Matches[4]
        $fields.Interpretation = $Matches[5].Trim()
        $fields.Loader = $Matches[6]
    }
    return [pscustomobject]$fields
}

function Get-BandMean {
    param([string]$ImagePath, [int]$Band, [string]$WorkDir)

    # 注意：局部变量不能叫 $band —— 与 [int]$Band 同名（PowerShell 大小写不敏感）会把路径写进整型参数。
    $bandFile = Join-Path $WorkDir ("band-" + [IO.Path]::GetFileNameWithoutExtension($ImagePath) + "-$Band.v")
    Invoke-Vips @("extract_band", (ConvertTo-VipsPath $ImagePath), (ConvertTo-VipsPath $bandFile), "$Band") | Out-Null
    $text = (& $script:Vips avg (ConvertTo-VipsPath $bandFile) 2>&1 | Select-Object -First 1)
    Remove-TempFile $bandFile
    return [double](([string]$text).Trim())
}

# ---------------------------------------------------------------------------
# BMP 样本生成（本机构建没有 bmpsave，按 BITMAPINFOHEADER 手写）
# ---------------------------------------------------------------------------
function New-BmpFile {
    param(
        [string]$Path,
        [int]$Width = 320,
        [int]$Height = 240,
        [ValidateSet(1, 8, 24, 32)][int]$BitsPerPixel = 24,
        [switch]$TopDown
    )

    $bytesPerPixel = [int]($BitsPerPixel / 8)
    $rowBytes = [int]([math]::Floor(($Width * $BitsPerPixel / 8 + 3) / 4) * 4)
    $pixelBytes = $rowBytes * $Height
    # 1 位用 2 色调色板（黑白），8 位用 256 级灰阶调色板
    $paletteCount = if ($BitsPerPixel -eq 1) { 2 } elseif ($BitsPerPixel -eq 8) { 256 } else { 0 }
    $paletteBytes = $paletteCount * 4
    $dataOffset = 54 + $paletteBytes
    $fileSize = $dataOffset + $pixelBytes

    $bytes = New-Object byte[] $fileSize
    $bytes[0] = 0x42; $bytes[1] = 0x4D
    [BitConverter]::GetBytes([int]$fileSize).CopyTo($bytes, 2)
    [BitConverter]::GetBytes([int]$dataOffset).CopyTo($bytes, 10)
    [BitConverter]::GetBytes([int]40).CopyTo($bytes, 14)
    [BitConverter]::GetBytes([int]$Width).CopyTo($bytes, 18)
    $storedHeight = if ($TopDown) { -$Height } else { $Height }
    [BitConverter]::GetBytes([int]$storedHeight).CopyTo($bytes, 22)
    [BitConverter]::GetBytes([int16]1).CopyTo($bytes, 26)
    [BitConverter]::GetBytes([int16]$BitsPerPixel).CopyTo($bytes, 28)
    [BitConverter]::GetBytes([int]$pixelBytes).CopyTo($bytes, 34)
    if ($paletteCount -gt 0) {
        [BitConverter]::GetBytes([int]$paletteCount).CopyTo($bytes, 46)
        [BitConverter]::GetBytes([int]$paletteCount).CopyTo($bytes, 50)
        for ($i = 0; $i -lt $paletteCount; $i++) {
            $value = if ($paletteCount -eq 2) { if ($i -eq 0) { 0 } else { 255 } } else { $i }
            $entry = 54 + $i * 4
            $bytes[$entry] = [byte]$value
            $bytes[$entry + 1] = [byte]$value
            $bytes[$entry + 2] = [byte]$value
        }
    }

    # 内容：自顶向下由亮到暗的灰阶，左半 alpha=255、右半 alpha=64（仅 32 位）。
    # 行序按"显示第几行"算，两存储顺序（正/负 biHeight）必须得到同一张图。
    for ($stored = 0; $stored -lt $Height; $stored++) {
        $displayRow = if ($TopDown) { $stored } else { $Height - 1 - $stored }
        $value = [byte](255 - [int](255 * ($displayRow / $Height)))
        for ($x = 0; $x -lt $Width; $x++) {
            switch ($BitsPerPixel) {
                32 {
                    $offset = $dataOffset + $rowBytes * $stored + $x * 4
                    $bytes[$offset] = $value
                    $bytes[$offset + 1] = $value
                    $bytes[$offset + 2] = $value
                    $bytes[$offset + 3] = if ($x -lt ($Width / 2)) { 255 } else { 64 }
                }
                24 {
                    $offset = $dataOffset + $rowBytes * $stored + $x * 3
                    $bytes[$offset] = $value
                    $bytes[$offset + 1] = $value
                    $bytes[$offset + 2] = $value
                }
                8 {
                    $bytes[$dataOffset + $rowBytes * $stored + $x] = $value
                }
                1 {
                    # 上半黑、下半白（调色板 0=黑、1=白）
                    $bit = if ($displayRow -lt ($Height / 2)) { 0 } else { 1 }
                    $offset = $dataOffset + $rowBytes * $stored + [int][math]::Floor($x / 8)
                    if ($bit -eq 0) {
                        $bytes[$offset] = [byte]($bytes[$offset] -bor ([byte]0x80 -shr ($x % 8)))
                    }
                }
            }
        }
    }
    [IO.File]::WriteAllBytes($Path, $bytes)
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

function Format-Statuses {
    param([object[]]$Rows)
    return (($Rows | ForEach-Object { "$($_.File)=$($_.Status)" }) -join ", ")
}

function Test-StatusSet {
    param(
        [string]$Area,
        [object[]]$Rows,
        [hashtable]$Expected   # 文件名(不含路径) -> 期望状态
    )
    $actual = @{}
    foreach ($row in $Rows) { $actual[[string]$row.File] = [string]$row.Status }
    $mismatch = New-Object System.Collections.Generic.List[string]
    foreach ($name in $Expected.Keys) {
        $seen = if ($actual.ContainsKey($name)) { $actual[$name] } else { "(无记录)" }
        if ($seen -ne $Expected[$name]) { $mismatch.Add("$name 期望 $($Expected[$name]) 实际 $seen") }
    }
    $verdict = if ($mismatch.Count -eq 0) { "PASS" } else { "FAIL" }
    Add-Result $Area "逐文件状态" (($Expected.Keys | ForEach-Object { "$_=$($Expected[$_])" }) -join ", ") $(if ($verdict -eq "PASS") { Format-Statuses $Rows } else { $mismatch -join "; " }) $verdict
}

function Get-ImageOutputs {
    # 只数图片产物，_logs 与清单 JSON 不算。
    param([string]$OutDir)
    if (-not (Test-Path -LiteralPath $OutDir)) { return @() }
    return @(Get-ChildItem -LiteralPath $OutDir -File -Recurse -ErrorAction SilentlyContinue |
        Where-Object { $_.Extension -in @(".jpg", ".jpeg", ".png", ".webp", ".gif") -and $_.Directory.Name -ne "_logs" })
}

function Get-Row {
    param([object[]]$Rows, [string]$Name)
    return ($Rows | Where-Object File -eq $Name | Select-Object -First 1)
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
    $WorkRoot = Join-Path $env:TEMP ("imgbmp-test-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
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
    # 用例 1：四种位深的单页 BMP 默认落 PNG，行序无关、alpha 保留
    # =======================================================================
    Test-Case "单页 BMP 落 PNG" {
        $dir = New-CaseDir "single"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        $tmp = Join-Path $dir "tmp"
        New-BmpFile -Path (Join-Path $src "below.bmp") -BitsPerPixel 24
        New-BmpFile -Path (Join-Path $src "above.bmp") -BitsPerPixel 24 -TopDown
        New-BmpFile -Path (Join-Path $src "alpha32.bmp") -BitsPerPixel 32
        New-BmpFile -Path (Join-Path $src "pal8.bmp") -BitsPerPixel 8
        New-BmpFile -Path (Join-Path $src "mono1.bmp") -BitsPerPixel 1

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out
        Test-StatusSet "单页 BMP 落 PNG" $rows @{
            "below.bmp"   = "SUCCESS"
            "above.bmp"   = "SUCCESS"
            "alpha32.bmp" = "SUCCESS"
            "pal8.bmp"    = "SUCCESS"
            "mono1.bmp"   = "SUCCESS"
        }

        $targets = @($rows | ForEach-Object { [string]$_.TargetFormat } | Sort-Object -Unique) -join ','
        Add-Result "单页 BMP 落 PNG" "默认目标格式" "PNG" $targets $(if ($targets -eq "PNG") { "PASS" } else { "FAIL" })

        $produced = @(Get-ImageOutputs $out)
        $exts = if ($produced.Count -gt 0) { (@($produced | ForEach-Object { $_.Extension } | Sort-Object -Unique) -join ',') } else { '-' }
        Add-Result "单页 BMP 落 PNG" "产物数量与扩展名" "5 个，均为 .png" "$($produced.Count) 个，$exts" $(if ($produced.Count -eq 5 -and $exts -eq ".png") { "PASS" } else { "FAIL" })

        $stale = @($produced | Where-Object { $_.Name -match '\.bmp$' })
        Add-Result "单页 BMP 落 PNG" "不回写 BMP" "无 .bmp 产物" $(if ($stale.Count -gt 0) { ($stale | ForEach-Object { $_.Name }) -join ',' } else { "无" }) $(if ($stale.Count -eq 0) { "PASS" } else { "FAIL" })

        # 同一张图用正/负 biHeight 两种存储顺序：加载器负责翻转，产物必须逐字节相同。
        $aboveHash = (Get-FileHash -LiteralPath (Join-Path $out "above.png")).Hash
        $belowHash = (Get-FileHash -LiteralPath (Join-Path $out "below.png")).Hash
        Add-Result "单页 BMP 落 PNG" "行序无关（top-down 与 bottom-up 等价）" "两个产物 SHA-256 相同" $(if ($aboveHash -eq $belowHash) { "相同" } else { "不同" }) $(if ($aboveHash -eq $belowHash) { "PASS" } else { "FAIL" })

        $belowHeader = Get-HeaderFields (Join-Path $out "below.png")
        Add-Result "单页 BMP 落 PNG" "24 位真彩落 8 位 RGB" "320x240 uchar 3 bands srgb" $belowHeader.Raw $(if ($belowHeader.Width -eq 320 -and $belowHeader.Height -eq 240 -and $belowHeader.Format -eq "uchar" -and $belowHeader.Bands -eq 3 -and $belowHeader.Interpretation -eq "srgb") { "PASS" } else { "FAIL" })

        $monoHeader = Get-HeaderFields (Join-Path $out "mono1.png")
        Add-Result "单页 BMP 落 PNG" "1 位调色板展开为 RGB" "320x240 3 bands srgb" $monoHeader.Raw $(if ($monoHeader.Bands -eq 3 -and $monoHeader.Interpretation -eq "srgb") { "PASS" } else { "FAIL" })

        $alphaHeader = Get-HeaderFields (Join-Path $out "alpha32.png")
        $alphaRow = Get-Row $rows "alpha32.bmp"
        $alphaFlag = if ($alphaRow) { [string]$alphaRow.HasAlpha } else { "(无记录)" }
        Add-Result "单页 BMP 落 PNG" "32 位 alpha 保留" "4 bands srgb 且 HasAlpha=True" "$($alphaHeader.Raw) / HasAlpha=$alphaFlag" $(if ($alphaHeader.Bands -eq 4 -and $alphaHeader.Interpretation -eq "srgb" -and $alphaFlag -eq "True") { "PASS" } else { "FAIL" })

        # 左半 alpha=255、右半 64 → 均值 159.5，能证明 alpha 值真的被搬进 PNG 而不是被铺成不透明
        $alphaMean = Get-BandMean -ImagePath (Join-Path $out "alpha32.png") -Band 3 -WorkDir $tmp
        Add-Result "单页 BMP 落 PNG" "alpha 数值未被改写" "alpha 均值 159.5" ("{0:N1}" -f $alphaMean) $(if ([math]::Abs($alphaMean - 159.5) -lt 0.6) { "PASS" } else { "FAIL" })

        Add-Result "单页 BMP 落 PNG" "退出码" "0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 2：显式 -TargetFormat JPEG 仍受 alpha 底色硬规则约束
    # =======================================================================
    Test-Case "显式目标格式" {
        $dir = New-CaseDir "explicit"
        $src = Join-Path $dir "src"
        $outStrict = Join-Path $dir "out-strict"
        $outAlpha = Join-Path $dir "out-alpha"
        New-BmpFile -Path (Join-Path $src "alpha32.bmp") -BitsPerPixel 32
        [void][IO.Directory]::CreateDirectory($outStrict)
        [void][IO.Directory]::CreateDirectory($outAlpha)

        $strict = Invoke-Compress @("-InputPath", $src, "-OutputPath", $outStrict, "-LogDirectory", (Join-Path $outStrict "_logs"), "-Profile", "photo", "-TargetFormat", "JPEG", "-VipsPath", $script:Vips, "-ExitWithCode")
        $strictProduced = @(Get-ImageOutputs $outStrict)
        Add-Result "显式目标格式" "带透明转 JPEG 必须显式给底色" "exit=1 且 0 产物" "exit=$($strict.ExitCode)，$($strictProduced.Count) 个产物" $(if ($strict.ExitCode -eq 1 -and $strictProduced.Count -eq 0) { "PASS" } else { "FAIL" })
        Add-Result "显式目标格式" "提示文案" "输出含 -AlphaBackground" $(if ($strict.Output -like "*-AlphaBackground*") { "含提示" } else { "未提示" }) $(if ($strict.Output -like "*-AlphaBackground*") { "PASS" } else { "FAIL" })

        $withBg = Invoke-Compress @("-InputPath", $src, "-OutputPath", $outAlpha, "-LogDirectory", (Join-Path $outAlpha "_logs"), "-Profile", "photo", "-TargetFormat", "JPEG", "-AlphaBackground", "255 255 255", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $outAlpha
        $row = Get-Row $rows "alpha32.bmp"
        $status = if ($row) { [string]$row.Status } else { "(无记录)" }
        $target = if ($row) { [string]$row.TargetFormat } else { "(无记录)" }
        Add-Result "显式目标格式" "给白底后正常转 JPEG" "alpha32.bmp=SUCCESS，TargetFormat=JPEG" "$status，$target" $(if ($status -eq "SUCCESS" -and $target -eq "JPEG" -and $withBg.ExitCode -eq 0) { "PASS" } else { "FAIL" })

        $jpegHeader = Get-HeaderFields (Join-Path $outAlpha "alpha32.jpg")
        Add-Result "显式目标格式" "JPEG 产物无 alpha" "3 bands srgb" $jpegHeader.Raw $(if ($jpegHeader.Bands -eq 3 -and $jpegHeader.Interpretation -eq "srgb") { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 3：扩展名大小写与伪装内容
    # =======================================================================
    Test-Case "扩展名与魔数" {
        $dir = New-CaseDir "naming"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        $tmp = Join-Path $dir "tmp"
        New-BmpFile -Path (Join-Path $src "upper.BMP") -BitsPerPixel 24

        $gray = ConvertTo-VipsPath (Join-Path $tmp "seed-gray.v")
        $rgb = ConvertTo-VipsPath (Join-Path $tmp "seed-rgb.v")
        Invoke-Vips @("gaussnoise", $gray, "64", "48", "--mean", "128", "--sigma", "10") | Out-Null
        Invoke-Vips @("bandjoin", "$gray $gray $gray", $rgb) | Out-Null
        Invoke-Vips @("jpegsave", $rgb, (ConvertTo-VipsPath (Join-Path $src "fake.bmp")), "--Q", "95") | Out-Null
        Remove-TempFile $gray
        Remove-TempFile $rgb

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out
        Test-StatusSet "扩展名与魔数" $rows @{
            "upper.BMP" = "SUCCESS"
            "fake.bmp"  = "SKIPPED_FORMAT_MISMATCH"
        }
        $produced = @(Get-ImageOutputs $out)
        $names = if ($produced.Count -gt 0) { ($produced | ForEach-Object { $_.Name }) -join ',' } else { '-' }
        Add-Result "扩展名与魔数" "只产出合法项" "1 个产物 upper.png" "$($produced.Count) 个（$names）" $(if ($produced.Count -eq 1 -and $names -eq "upper.png") { "PASS" } else { "FAIL" })
        Add-Result "扩展名与魔数" "退出码" "0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
    }
} finally {
    $pass = @($script:Results | Where-Object Verdict -eq "PASS").Count
    $fail = @($script:Results | Where-Object Verdict -eq "FAIL").Count
    $skip = @($script:Results | Where-Object Verdict -eq "SKIP").Count

    Write-Host ""
    $script:Results | Format-Table -AutoSize -Wrap Area, Check, Expected, Actual, Verdict | Out-String -Width 200 | Write-Host
    Write-Host ("BMP 输入回归：PASS {0} / FAIL {1} / SKIP {2}（共 {3} 项）" -f $pass, $fail, $skip, $script:Results.Count) -ForegroundColor $(if ($fail -gt 0) { "Red" } else { "Green" })

    if ($KeepArtifacts) {
        Write-Host "工作目录保留：$WorkRoot"
    } elseif (Test-Path -LiteralPath $WorkRoot) {
        try { Remove-Item -LiteralPath $WorkRoot -Recurse -Force } catch { Write-Host "清理工作目录失败：$($_.Exception.Message)" -ForegroundColor Yellow }
    }
}

if (@($script:Results | Where-Object Verdict -eq "FAIL").Count -gt 0) { exit 1 }
exit 0
