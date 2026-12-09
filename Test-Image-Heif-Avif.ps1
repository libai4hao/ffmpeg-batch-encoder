#Requires -Version 7.0
# TEST-COUNT: 16

<#
.SYNOPSIS
    HEIF 家族回归：AVIF 作为输入（默认落 JPEG）与 HEIC 在本构建上的明确拒绝。

.DESCRIPTION
    对应 docs/IMAGE-COMPRESSION-PROJECT-PLAN.md §13 Phase 5 的第三个格式（HEIC/HEIF → AVIF）。
    本机实测结论（libvips 8.18.8 + libheif，bin 目录只有 libaom 没有 libde265）：
      - HEIC（HEVC 编码）**读不出像素**：heifload 报 "Support for this compression format has not
        been built in: HEVC (a suitable decoder plugin is libde265)"，magickload 报
        NoDecodeDelegateForThisImageFormat；heifsave 写 HEIC 也是 Unsupported compression。
        因此 HEIC 保持 SKIPPED_UNSUPPORTED_FORMAT，不送进引擎，行为和文档一致。
      - AVIF（AV1 编码，与 HEIC 同容器族）可读可写：heifsave --compression av1 能造样本，
        heifload 能读回，带 alpha 时读到 4 band。
    策略：AVIF 是有损源且没有无损写端，`-TargetFormat Source` 默认落 JPEG（体量可控）；
    要保住解码后的像素就显式 -TargetFormat PNG（会显著变大，报表记 LargerThanSource）。

.PARAMETER VipsPath
    libvips 的 bin 目录或 vips.exe 路径。缺省按 VIPS_HOME 与 PATH 查找。

.PARAMETER WorkRoot
    工作目录。缺省为 %TEMP%\imgheif-test-<时间戳>，跑完自动删除。

.PARAMETER KeepArtifacts
    保留工作目录（排查失败用）。

.EXAMPLE
    .\Test-Image-Heif-Avif.ps1 -VipsPath "C:\vips\bin"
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
    # vipsheader 输出形如 "C:/dir/a.jpg: 640x480 uchar, 3 bands, srgb, jpegload"；前缀允许任意字符。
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

# ---------------------------------------------------------------------------
# 样本生成
# ---------------------------------------------------------------------------
function New-AvifSample {
    # 本机构建只有 AV1 编码器（libaom），heifsave 默认的 HEVC 会 Unsupported compression，
    # 所以必须显式 --compression av1；写出来的品牌是 avif，正是 Get-MagicFormat 判的 AVIF。
    param([string]$Path, [string]$WorkDir, [int]$Width = 640, [int]$Height = 480, [switch]$Alpha)

    $gray = ConvertTo-VipsPath (Join-Path $WorkDir "avif-gray.v")
    $rgb = ConvertTo-VipsPath (Join-Path $WorkDir "avif-rgb.v")
    Invoke-Vips @("gaussnoise", $gray, "$Width", "$Height", "--mean", "128", "--sigma", "18") | Out-Null
    Invoke-Vips @("bandjoin", "$gray $gray $gray", $rgb) | Out-Null
    $source = $rgb
    $rgba = $null
    if ($Alpha) {
        $rgba = ConvertTo-VipsPath (Join-Path $WorkDir "avif-rgba.v")
        # 左半不透明、右半半透明，方便验证 alpha 有没有被丢掉
        Invoke-Vips @("bandjoin_const", $rgb, $rgba, "128") | Out-Null
        $source = $rgba
    }
    $result = Invoke-Vips @("heifsave", $source, (ConvertTo-VipsPath $Path), "--compression", "av1", "--Q", "60") -AllowFailure
    foreach ($temp in @($gray, $rgb, $rgba)) { if ($temp) { Remove-TempFile $temp } }
    return ($result.ExitCode -eq 0)
}

function New-HeicContainerSample {
    # 只写 ftyp 头：'heic' brand 足以让 Get-MagicFormat 判成 HEIC。
    # 本构建解不出 HEVC 像素，所以这类文件必须保持 SKIPPED_UNSUPPORTED_FORMAT，不进引擎。
    param([string]$Path)

    $bytes = New-Object byte[] 64
    # size = 24, 'ftyp', major_brand 'heic', minor_version 0, compatible 'mif1' 'heic'
    $bytes[0] = 0; $bytes[1] = 0; $bytes[2] = 0; $bytes[3] = 24
    [Text.Encoding]::ASCII.GetBytes("ftyp").CopyTo($bytes, 4)
    [Text.Encoding]::ASCII.GetBytes("heic").CopyTo($bytes, 8)
    [Text.Encoding]::ASCII.GetBytes("mif1").CopyTo($bytes, 16)
    [Text.Encoding]::ASCII.GetBytes("heic").CopyTo($bytes, 20)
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

function Get-EventNames {
    # 读该输出根最新一次批次的事件流，返回事件名列表（用于断言"可检索的 warn 事件"确实写出）。
    param([string]$OutDir)
    $logDir = Join-Path $OutDir "_logs"
    if (-not (Test-Path -LiteralPath $logDir)) { return @() }
    $file = Get-ChildItem -LiteralPath $logDir -Filter "events-image-*.jsonl" -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime | Select-Object -Last 1
    if (-not $file) { return @() }
    return @(Get-Content -LiteralPath $file.FullName -Encoding UTF8 | Where-Object { $_.Trim() } | ForEach-Object { ($_ | ConvertFrom-Json).event })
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
    $WorkRoot = Join-Path $env:TEMP ("imgheif-test-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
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
    # 用例 1：AVIF 默认落 JPEG（体量可控），并如实记录"变大"
    # =======================================================================
    Test-Case "AVIF 默认落 JPEG" {
        $dir = New-CaseDir "avif-default"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        $tmp = Join-Path $dir "tmp"
        $made = New-AvifSample -Path (Join-Path $src "plain.avif") -WorkDir $tmp
        if (-not $made) {
            Add-Result "AVIF 默认落 JPEG" "样本生成" "heifsave --compression av1 成功" "本构建没有 AV1 编码器，用例跳过" "SKIP"
        } else {
            $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
            $rows = Get-ReportRows $out
            Test-StatusSet "AVIF 默认落 JPEG" $rows @{ "plain.avif" = "SUCCESS" }

            $row = Get-Row $rows "plain.avif"
            $target = if ($row) { [string]$row.TargetFormat } else { "(无记录)" }
            Add-Result "AVIF 默认落 JPEG" "默认目标格式" "JPEG" $target $(if ($target -eq "JPEG") { "PASS" } else { "FAIL" })

            $produced = @(Get-ImageOutputs $out)
            $names = if ($produced.Count -gt 0) { ($produced | ForEach-Object { $_.Name }) -join ',' } else { '-' }
            Add-Result "AVIF 默认落 JPEG" "产物" "1 个 plain.jpg" "$($produced.Count) 个（$names）" $(if ($produced.Count -eq 1 -and $names -eq "plain.jpg") { "PASS" } else { "FAIL" })

            $header = Get-HeaderFields (Join-Path $out "plain.jpg")
            Add-Result "AVIF 默认落 JPEG" "JPEG 产物尺寸与通道" "640x480 uchar 3 bands srgb" $header.Raw $(if ($header.Width -eq 640 -and $header.Height -eq 480 -and $header.Bands -eq 3 -and $header.Interpretation -eq "srgb") { "PASS" } else { "FAIL" })

            # Q60 的 AVIF 转 Q85 JPEG 通常会变大，报表必须如实记 LargerThanSource 而不是沉默
            $larger = if ($row) { [string]$row.LargerThanSource } else { "(无记录)" }
            Add-Result "AVIF 默认落 JPEG" "变大如实记录" "LargerThanSource=True" $larger $(if ($larger -eq "True") { "PASS" } else { "FAIL" })

            # 只有 CSV 里的布尔列不够：事件流里必须有可检索的 WARN，否则"转 PNG 把归档撑大几倍"没人会去看列
            $events = @(Get-EventNames $out)
            $largerEvents = @($events | Where-Object { $_ -eq "file-output-larger-than-source" }).Count
            Add-Result "AVIF 默认落 JPEG" "变大事件可检索" "file-output-larger-than-source 出现 1 次" "$largerEvents 次" $(if ($largerEvents -eq 1) { "PASS" } else { "FAIL" })
            Add-Result "AVIF 默认落 JPEG" "退出码" "0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
        }
    }

    # =======================================================================
    # 用例 2：AVIF 带 alpha —— 转 JPEG 必须显式给底色；转 PNG 保留 alpha
    # =======================================================================
    Test-Case "AVIF 带 alpha" {
        $dir = New-CaseDir "avif-alpha"
        $src = Join-Path $dir "src"
        $outStrict = Join-Path $dir "out-strict"
        $outBg = Join-Path $dir "out-bg"
        $outPng = Join-Path $dir "out-png"
        $tmp = Join-Path $dir "tmp"
        $made = New-AvifSample -Path (Join-Path $src "alpha.avif") -WorkDir $tmp -Alpha
        if (-not $made) {
            Add-Result "AVIF 带 alpha" "样本生成" "heifsave --compression av1 --alpha 成功" "本构建没有 AV1 编码器，用例跳过" "SKIP"
        } else {
            [void][IO.Directory]::CreateDirectory($outStrict)
            [void][IO.Directory]::CreateDirectory($outBg)
            [void][IO.Directory]::CreateDirectory($outPng)

            # 目标格式从源推导成 JPEG 时启动期校验不触发，必须由逐文件守卫拦下（不能默认黑底）
            $strict = Invoke-Compress @("-InputPath", $src, "-OutputPath", $outStrict, "-LogDirectory", (Join-Path $outStrict "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
            $strictRows = Get-ReportRows $outStrict
            $strictRow = Get-Row $strictRows "alpha.avif"
            $status = if ($strictRow) { [string]$strictRow.Status } else { "(无记录)" }
            $reason = if ($strictRow) { [string]$strictRow.Reason } else { "" }
            $strictProduced = @(Get-ImageOutputs $outStrict)
            Add-Result "AVIF 带 alpha" "不给底色必须拒绝" "FAILED 且原因含 AlphaBackground、0 产物" "$status / $reason / $($strictProduced.Count) 个产物" $(if ($status -eq "FAILED" -and $reason -like "*AlphaBackground*" -and $strictProduced.Count -eq 0 -and $strict.ExitCode -eq 1) { "PASS" } else { "FAIL" })

            $withBg = Invoke-Compress @("-InputPath", $src, "-OutputPath", $outBg, "-LogDirectory", (Join-Path $outBg "_logs"), "-Profile", "photo", "-AlphaBackground", "255 255 255", "-VipsPath", $script:Vips, "-ExitWithCode")
            $bgRow = Get-Row (Get-ReportRows $outBg) "alpha.avif"
            $bgStatus = if ($bgRow) { [string]$bgRow.Status } else { "(无记录)" }
            Add-Result "AVIF 带 alpha" "给白底后转 JPEG" "SUCCESS 且 exit=0" "$bgStatus / exit=$($withBg.ExitCode)" $(if ($bgStatus -eq "SUCCESS" -and $withBg.ExitCode -eq 0) { "PASS" } else { "FAIL" })

            $pngRun = Invoke-Compress @("-InputPath", $src, "-OutputPath", $outPng, "-LogDirectory", (Join-Path $outPng "_logs"), "-Profile", "photo", "-TargetFormat", "PNG", "-VipsPath", $script:Vips, "-ExitWithCode")
            $pngRow = Get-Row (Get-ReportRows $outPng) "alpha.avif"
            $pngStatus = if ($pngRow) { [string]$pngRow.Status } else { "(无记录)" }
            $pngHeader = Get-HeaderFields (Join-Path $outPng "alpha.png")
            Add-Result "AVIF 带 alpha" "显式 PNG 保留 alpha" "SUCCESS 且 4 band srgb" "$pngStatus / $($pngHeader.Raw)" $(if ($pngStatus -eq "SUCCESS" -and $pngHeader.Bands -eq 4 -and $pngHeader.Interpretation -eq "srgb" -and $pngRun.ExitCode -eq 0) { "PASS" } else { "FAIL" })
        }
    }

    # =======================================================================
    # 用例 3：HEIC 保持明确拒绝（本构建缺 HEVC 解码插件）
    # =======================================================================
    Test-Case "HEIC 明确拒绝" {
        $dir = New-CaseDir "heic"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        New-HeicContainerSample (Join-Path $src "photo.heic")
        New-HeicContainerSample (Join-Path $src "photo.heif")

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out
        Test-StatusSet "HEIC 明确拒绝" $rows @{
            "photo.heic" = "SKIPPED_UNSUPPORTED_FORMAT"
            "photo.heif" = "SKIPPED_UNSUPPORTED_FORMAT"
        }
        $produced = @(Get-ImageOutputs $out)
        Add-Result "HEIC 明确拒绝" "不送进引擎、不产半成品" "0 个产物" "$($produced.Count) 个" $(if ($produced.Count -eq 0) { "PASS" } else { "FAIL" })
        Add-Result "HEIC 明确拒绝" "跳过不算失败" "exit=0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 4：伪装扩展名
    # =======================================================================
    Test-Case "伪装扩展名" {
        $dir = New-CaseDir "spoof"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        $tmp = Join-Path $dir "tmp"
        $gray = ConvertTo-VipsPath (Join-Path $tmp "spoof-gray.v")
        $plain = ConvertTo-VipsPath (Join-Path $tmp "spoof-plain.png")
        Invoke-Vips @("gaussnoise", $gray, "320", "240", "--mean", "128", "--sigma", "10") | Out-Null
        Invoke-Vips @("copy", $gray, $plain) | Out-Null
        Copy-Item -LiteralPath (Join-Path $tmp "spoof-plain.png") -Destination (Join-Path $src "fake.avif")
        Remove-TempFile $gray
        Remove-TempFile $plain

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out
        Test-StatusSet "伪装扩展名" $rows @{ "fake.avif" = "SKIPPED_FORMAT_MISMATCH" }
        $produced = @(Get-ImageOutputs $out)
        Add-Result "伪装扩展名" "不产半成品" "0 个产物" "$($produced.Count) 个" $(if ($produced.Count -eq 0) { "PASS" } else { "FAIL" })
        Add-Result "伪装扩展名" "退出码" "0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
    }
} finally {
    $pass = @($script:Results | Where-Object Verdict -eq "PASS").Count
    $fail = @($script:Results | Where-Object Verdict -eq "FAIL").Count
    $skip = @($script:Results | Where-Object Verdict -eq "SKIP").Count

    Write-Host ""
    $script:Results | Format-Table -AutoSize -Wrap Area, Check, Expected, Actual, Verdict | Out-String -Width 200 | Write-Host
    Write-Host ("HEIF/AVIF 回归：PASS {0} / FAIL {1} / SKIP {2}（共 {3} 项）" -f $pass, $fail, $skip, $script:Results.Count) -ForegroundColor $(if ($fail -gt 0) { "Red" } else { "Green" })

    if ($KeepArtifacts) {
        Write-Host "工作目录保留：$WorkRoot"
    } elseif (Test-Path -LiteralPath $WorkRoot) {
        try { Remove-Item -LiteralPath $WorkRoot -Recurse -Force } catch { Write-Host "清理工作目录失败：$($_.Exception.Message)" -ForegroundColor Yellow }
    }
}

if (@($script:Results | Where-Object Verdict -eq "FAIL").Count -gt 0) { exit 1 }
exit 0
