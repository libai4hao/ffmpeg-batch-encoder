#Requires -Version 7.0
# TEST-COUNT: 21

<#
.SYNOPSIS
    TIFF 输入回归：单页各色深/通道落到 PNG、多页整体跳过、显式目标格式与 alpha 规则。

.DESCRIPTION
    对应 docs/IMAGE-COMPRESSION-PROJECT-PLAN.md §13 Phase 5 的第一个格式（TIFF）。
    TIFF 只作为"源"支持：Get-ImageTargetFormat 在 -TargetFormat Source 时把 TIFF 映射到 PNG
    （不做 tiffsave），所以默认行为是"TIFF 进、PNG 出"。

    覆盖点：
      - 8 位 RGB / 灰度 / 带 alpha / CMYK / 16 位 五种 TIFF 的默认落盘结果与位深、通道、interpretation；
      - --page-height 存出的两页 TIFF 必须 SKIPPED_ANIMATED_OR_MULTIPAGE，绝不只输出首页；
      - 显式 -TargetFormat JPEG 时仍然受"带透明必须给 -AlphaBackground"这条硬规则约束；
      - .tiff 扩展名与大小写、以及"TIFF 扩展名 + JPEG 内容"的伪装必须拦下。

.PARAMETER VipsPath
    libvips 的 bin 目录或 vips.exe 路径。缺省按 VIPS_HOME 与 PATH 查找。

.PARAMETER WorkRoot
    工作目录。缺省为 %TEMP%\imgtif-test-<时间戳>，跑完自动删除。

.PARAMETER KeepArtifacts
    保留工作目录（排查失败用）。

.EXAMPLE
    .\Test-Image-Tiff.ps1 -VipsPath "C:\vips\bin"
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
    # vipsheader 输出形如 "640x480 ushort, 3 bands, rgb16, tiffload"；拆成可断言的字段。
    param([string]$Path)

    $text = (& $script:VipsHeader (ConvertTo-VipsPath $Path) 2>&1 | Select-Object -First 1)
    $text = ([string]$text).Trim()
    $fields = [ordered]@{ Raw = $text; Width = 0; Height = 0; Format = ""; Bands = 0; Interpretation = ""; Loader = "" }
    # 带路径调用时 vipsheader 会打 'C:/dir/a.png: 640x480 uchar, ...'，前缀允许任意字符。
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

# ---------------------------------------------------------------------------
# TIFF 样本生成（本机 libvips 8.18.8 有 tiffload/tiffsave）
# ---------------------------------------------------------------------------
function New-RgbVips {
    param([string]$WorkDir, [int]$Width = 640, [int]$Height = 480)

    $gray = ConvertTo-VipsPath (Join-Path $WorkDir "base-gray.v")
    $rgb = ConvertTo-VipsPath (Join-Path $WorkDir "base-rgb.v")
    Invoke-Vips @("gaussnoise", $gray, "$Width", "$Height", "--mean", "128", "--sigma", "18") | Out-Null
    Invoke-Vips @("bandjoin", "$gray $gray $gray", $rgb) | Out-Null
    Remove-TempFile $gray
    return $rgb
}

function New-TiffSamples {
    param([string]$WorkDir, [int]$Width = 640, [int]$Height = 480)

    $rgb = New-RgbVips -WorkDir $WorkDir -Width $Width -Height $Height
    $toVips = {
        param([string]$Name)
        return (ConvertTo-VipsPath (Join-Path $WorkDir $Name))
    }

    # 8 位 RGB
    Invoke-Vips @("tiffsave", $rgb, (& $toVips "rgb8.tif"), "--compression", "lzw") | Out-Null

    # 灰度（单 band）
    $gray = & $toVips "gray.v"
    Invoke-Vips @("gaussnoise", $gray, "$Width", "$Height", "--mean", "128", "--sigma", "18") | Out-Null
    Invoke-Vips @("tiffsave", $gray, (& $toVips "gray.tif"), "--compression", "lzw") | Out-Null

    # 带 alpha（bandjoin_const 追加常量 128 作为第 4 band）
    $rgba = & $toVips "rgba.v"
    Invoke-Vips @("bandjoin_const", $rgb, $rgba, "128") | Out-Null
    Invoke-Vips @("tiffsave", $rgba, (& $toVips "alpha.tif"), "--compression", "lzw") | Out-Null

    # CMYK
    $cmyk = & $toVips "cmyk.v"
    Invoke-Vips @("colourspace", $rgb, $cmyk, "cmyk") | Out-Null
    Invoke-Vips @("tiffsave", $cmyk, (& $toVips "cmyk.tif"), "--compression", "lzw") | Out-Null

    # 16 位（ushort 三通道 → rgb16）
    $u16 = & $toVips "deep16.v"
    Invoke-Vips @("cast", $rgb, $u16, "ushort") | Out-Null
    Invoke-Vips @("tiffsave", $u16, (& $toVips "deep16.tif"), "--compression", "lzw") | Out-Null

    # 两页 TIFF：两帧上下拼成高图 + --page-height
    $frame1 = & $toVips "frame1.v"
    $frame2 = & $toVips "frame2.v"
    $tall = & $toVips "tall.v"
    Invoke-Vips @("gaussnoise", $frame1, "$Width", "$Height", "--mean", "100", "--sigma", "10") | Out-Null
    Invoke-Vips @("gaussnoise", $frame2, "$Width", "$Height", "--mean", "160", "--sigma", "10") | Out-Null
    Invoke-Vips @("join", $frame1, $frame2, $tall, "vertical") | Out-Null
    Invoke-Vips @("tiffsave", $tall, (& $toVips "multi.tif"), "--page-height", "$Height", "--compression", "lzw") | Out-Null

    foreach ($temp in @($rgb, $gray, $rgba, $cmyk, $u16, $frame1, $frame2, $tall)) { Remove-TempFile $temp }
    Remove-TempFile (ConvertTo-VipsPath (Join-Path $WorkDir "rgb8.tif.gray.v"))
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
    $WorkRoot = Join-Path $env:TEMP ("imgtif-test-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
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
    # 用例 1：五种单页 TIFF 默认落 PNG，位深/通道/interpretation 符合预期
    # =======================================================================
    Test-Case "单页 TIFF 落 PNG" {
        $dir = New-CaseDir "single"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        $tmp = Join-Path $dir "tmp"
        New-TiffSamples -WorkDir $tmp
        foreach ($name in @("rgb8.tif", "gray.tif", "alpha.tif", "cmyk.tif", "deep16.tif", "multi.tif")) {
            Copy-Item -LiteralPath (Join-Path $tmp $name) -Destination (Join-Path $src $name)
        }
        Remove-Item -LiteralPath (Join-Path $src "multi.tif") -Force

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out
        Test-StatusSet "单页 TIFF 落 PNG" $rows @{
            "rgb8.tif"   = "SUCCESS"
            "gray.tif"   = "SUCCESS"
            "alpha.tif"  = "SUCCESS"
            "cmyk.tif"   = "SUCCESS"
            "deep16.tif" = "SUCCESS"
        }

        $targets = @($rows | ForEach-Object { [string]$_.TargetFormat } | Sort-Object -Unique) -join ','
        Add-Result "单页 TIFF 落 PNG" "默认目标格式" "PNG" $targets $(if ($targets -eq "PNG") { "PASS" } else { "FAIL" })

        $produced = @(Get-ImageOutputs $out)
        $exts = if ($produced.Count -gt 0) { (@($produced | ForEach-Object { $_.Extension } | Sort-Object -Unique) -join ',') } else { '-' }
        Add-Result "单页 TIFF 落 PNG" "产物数量与扩展名" "5 个，均为 .png" "$($produced.Count) 个，$exts" $(if ($produced.Count -eq 5 -and $exts -eq ".png") { "PASS" } else { "FAIL" })

        $stale = @($produced | Where-Object { $_.Name -match '\.tiff?$' })
        Add-Result "单页 TIFF 落 PNG" "不回写 TIFF" "无 .tif/.tiff 产物" $(if ($stale.Count -gt 0) { ($stale | ForEach-Object { $_.Name }) -join ',' } else { "无" }) $(if ($stale.Count -eq 0) { "PASS" } else { "FAIL" })

        $rgbHeader = Get-HeaderFields (Join-Path $out "rgb8.png")
        Add-Result "单页 TIFF 落 PNG" "8 位 RGB 保真" "640x480 uchar 3 bands srgb" $rgbHeader.Raw $(if ($rgbHeader.Width -eq 640 -and $rgbHeader.Height -eq 480 -and $rgbHeader.Format -eq "uchar" -and $rgbHeader.Bands -eq 3 -and $rgbHeader.Interpretation -eq "srgb") { "PASS" } else { "FAIL" })

        $grayHeader = Get-HeaderFields (Join-Path $out "gray.png")
        Add-Result "单页 TIFF 落 PNG" "灰度保持单 band" "1 band b-w" $grayHeader.Raw $(if ($grayHeader.Bands -eq 1 -and $grayHeader.Interpretation -eq "b-w") { "PASS" } else { "FAIL" })

        $alphaHeader = Get-HeaderFields (Join-Path $out "alpha.png")
        $alphaRow = Get-Row $rows "alpha.tif"
        $alphaFlag = if ($alphaRow) { [string]$alphaRow.HasAlpha } else { "(无记录)" }
        Add-Result "单页 TIFF 落 PNG" "alpha 通道保留" "4 bands srgb 且 HasAlpha=True" "$($alphaHeader.Raw) / HasAlpha=$alphaFlag" $(if ($alphaHeader.Bands -eq 4 -and $alphaHeader.Interpretation -eq "srgb" -and $alphaFlag -eq "True") { "PASS" } else { "FAIL" })

        # pngsave 不接受 CMYK：libvips 会自动转 sRGB（这一点写进了 README 已知限制）。
        $cmykHeader = Get-HeaderFields (Join-Path $out "cmyk.png")
        Add-Result "单页 TIFF 落 PNG" "CMYK 自动转 sRGB" "3 bands srgb" $cmykHeader.Raw $(if ($cmykHeader.Bands -eq 3 -and $cmykHeader.Interpretation -eq "srgb") { "PASS" } else { "FAIL" })

        # TIFF 进来时是 float/scrgb（tiffsave 的现场表示），cast 之后 PNG 写回 16 位。
        $deepHeader = Get-HeaderFields (Join-Path $out "deep16.png")
        Add-Result "单页 TIFF 落 PNG" "16 位位深不截断" "ushort 3 bands rgb16" $deepHeader.Raw $(if ($deepHeader.Format -eq "ushort" -and $deepHeader.Bands -eq 3) { "PASS" } else { "FAIL" })

        Add-Result "单页 TIFF 落 PNG" "退出码" "0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 2：多页 TIFF 整体跳过，绝不只输出首页
    # =======================================================================
    Test-Case "多页 TIFF 跳过" {
        $dir = New-CaseDir "multipage"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        $tmp = Join-Path $dir "tmp"
        New-TiffSamples -WorkDir $tmp
        Copy-Item -LiteralPath (Join-Path $tmp "multi.tif") -Destination (Join-Path $src "multi.tif")

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out
        Test-StatusSet "多页 TIFF 跳过" $rows @{ "multi.tif" = "SKIPPED_ANIMATED_OR_MULTIPAGE" }

        $row = Get-Row $rows "multi.tif"
        $reason = if ($row) { [string]$row.Reason } else { "(无记录)" }
        Add-Result "多页 TIFF 跳过" "原因说明页数" "含 n-pages" $reason $(if ($reason -like "*n-pages*") { "PASS" } else { "FAIL" })

        $produced = @(Get-ImageOutputs $out)
        $names = if ($produced.Count -gt 0) { ($produced | ForEach-Object { $_.Name }) -join ',' } else { '-' }
        Add-Result "多页 TIFF 跳过" "不产出首页" "0 个产物" "$($produced.Count) 个（$names）" $(if ($produced.Count -eq 0) { "PASS" } else { "FAIL" })
        Add-Result "多页 TIFF 跳过" "跳过不算失败" "exit=0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 3：显式 -TargetFormat JPEG 走原来的 alpha 硬规则
    # =======================================================================
    Test-Case "显式目标格式" {
        $dir = New-CaseDir "explicit"
        $src = Join-Path $dir "src"
        $outStrict = Join-Path $dir "out-strict"
        $outAlpha = Join-Path $dir "out-alpha"
        $tmp = Join-Path $dir "tmp"
        New-TiffSamples -WorkDir $tmp
        Copy-Item -LiteralPath (Join-Path $tmp "alpha.tif") -Destination (Join-Path $src "alpha.tif")
        [void][IO.Directory]::CreateDirectory($outStrict)
        [void][IO.Directory]::CreateDirectory($outAlpha)

        $strict = Invoke-Compress @("-InputPath", $src, "-OutputPath", $outStrict, "-LogDirectory", (Join-Path $outStrict "_logs"), "-Profile", "photo", "-TargetFormat", "JPEG", "-VipsPath", $script:Vips, "-ExitWithCode")
        $strictProduced = @(Get-ImageOutputs $outStrict)
        Add-Result "显式目标格式" "带透明转 JPEG 必须显式给底色" "exit=1 且 0 产物" "exit=$($strict.ExitCode)，$($strictProduced.Count) 个产物" $(if ($strict.ExitCode -eq 1 -and $strictProduced.Count -eq 0) { "PASS" } else { "FAIL" })
        Add-Result "显式目标格式" "提示文案" "输出含 -AlphaBackground" $(if ($strict.Output -like "*-AlphaBackground*") { "含提示" } else { "未提示" }) $(if ($strict.Output -like "*-AlphaBackground*") { "PASS" } else { "FAIL" })

        $withBg = Invoke-Compress @("-InputPath", $src, "-OutputPath", $outAlpha, "-LogDirectory", (Join-Path $outAlpha "_logs"), "-Profile", "photo", "-TargetFormat", "JPEG", "-AlphaBackground", "255 255 255", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $outAlpha
        $row = Get-Row $rows "alpha.tif"
        $status = if ($row) { [string]$row.Status } else { "(无记录)" }
        $target = if ($row) { [string]$row.TargetFormat } else { "(无记录)" }
        Add-Result "显式目标格式" "给白底后正常转 JPEG" "alpha.tif=SUCCESS，TargetFormat=JPEG" "$status，$target" $(if ($status -eq "SUCCESS" -and $target -eq "JPEG" -and $withBg.ExitCode -eq 0) { "PASS" } else { "FAIL" })

        $jpegHeader = Get-HeaderFields (Join-Path $outAlpha "alpha.jpg")
        Add-Result "显式目标格式" "JPEG 产物无 alpha" "3 bands srgb" $jpegHeader.Raw $(if ($jpegHeader.Bands -eq 3 -and $jpegHeader.Interpretation -eq "srgb") { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 4：扩展名大小写与伪装内容
    # =======================================================================
    Test-Case "扩展名与魔数" {
        $dir = New-CaseDir "naming"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        $tmp = Join-Path $dir "tmp"
        New-TiffSamples -WorkDir $tmp
        Copy-Item -LiteralPath (Join-Path $tmp "rgb8.tif") -Destination (Join-Path $src "upper.TIFF")

        $rgb = New-RgbVips -WorkDir $tmp
        $jpeg = ConvertTo-VipsPath (Join-Path $tmp "fake-source.jpg")
        Invoke-Vips @("jpegsave", $rgb, $jpeg, "--Q", "95") | Out-Null
        Copy-Item -LiteralPath (Join-Path $tmp "fake-source.jpg") -Destination (Join-Path $src "fake.tif")

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out
        Test-StatusSet "扩展名与魔数" $rows @{
            "upper.TIFF" = "SUCCESS"
            "fake.tif"   = "SKIPPED_FORMAT_MISMATCH"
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
    Write-Host ("TIFF 输入回归：PASS {0} / FAIL {1} / SKIP {2}（共 {3} 项）" -f $pass, $fail, $skip, $script:Results.Count) -ForegroundColor $(if ($fail -gt 0) { "Red" } else { "Green" })

    if ($KeepArtifacts) {
        Write-Host "工作目录保留：$WorkRoot"
    } elseif (Test-Path -LiteralPath $WorkRoot) {
        try { Remove-Item -LiteralPath $WorkRoot -Recurse -Force } catch { Write-Host "清理工作目录失败：$($_.Exception.Message)" -ForegroundColor Yellow }
    }
}

if (@($script:Results | Where-Object Verdict -eq "FAIL").Count -gt 0) { exit 1 }
exit 0
