#Requires -Version 7.0
# TEST-COUNT: 49

<#
.SYNOPSIS
    图片流水线回归测试：用合成样本端到端跑 Compress-Image.ps1，断言状态、产物、清单与退出码。

.DESCRIPTION
    覆盖 docs/CODE-MAP.md §10.7 手工矩阵里能自动判定的部分：批量成功、五态续跑、
    体积规则、格式门禁、碰撞预检、透明转 JPEG 的底色强制、缩放、验证等级、并发一致性与空批次。

    样本全部现场用 libvips 合成（gaussnoise + bandjoin），不需要外部素材，也不依赖 FFmpeg。
    每个用例独立输入/输出目录，互不影响；失败不会中断后续用例，最后汇总 PASS/FAIL 并给出退出码。

    这不是质量评估：压缩率、画质取舍属于 Benchmark-Image-Profile.ps1（Phase 4）的职责。

.PARAMETER VipsPath
    libvips 的 bin 目录或 vips.exe 路径。缺省按 VIPS_HOME 与 PATH 查找。

.PARAMETER WorkRoot
    工作目录。缺省为 %TEMP%\imgreg-<时间戳>，跑完自动删除。

.PARAMETER KeepArtifacts
    保留工作目录（排查失败用）。

.PARAMETER SkipConcurrency
    跳过并发一致性用例（机器很忙时可省一轮时间）。

.EXAMPLE
    .\Test-Image-Regression.ps1 -VipsPath "C:\vips\bin"

.EXAMPLE
    .\Test-Image-Regression.ps1 -KeepArtifacts -SkipConcurrency
#>
[CmdletBinding()]
param(
    [string]$VipsPath = "",
    [string]$WorkRoot = "",
    [switch]$KeepArtifacts,
    [switch]$SkipConcurrency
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
    # 每个用例包一层：异常记 FAIL 并继续，不让单点失败带走整轮。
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

function Get-SampleBandFormat([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return "(无产物)" }
    foreach ($line in @(& $script:VipsHeader -a $Path 2>&1)) {
        if ($line -match '^format:\s*(\S+)\s*$') { return $Matches[1] }
    }
    return "(未知)"
}

# ---------------------------------------------------------------------------
# 样本生成
# ---------------------------------------------------------------------------
function New-NoiseJpeg {
    # 轻噪声 + Q100：重压到 Q85 一定变小，能稳定走到 SUCCESS 而不是 SKIPPED_NOT_SMALLER。
    param([string]$Path, [int]$Width = 1200, [int]$Height = 900, [int]$Sigma = 18)

    $gray = ConvertTo-VipsPath ($Path + ".gray.v")
    $rgb = ConvertTo-VipsPath ($Path + ".rgb.v")
    Invoke-Vips @("gaussnoise", $gray, "$Width", "$Height", "--mean", "128", "--sigma", "$Sigma") | Out-Null
    Invoke-Vips @("bandjoin", "$gray $gray $gray", $rgb) | Out-Null
    Invoke-Vips @("copy", $rgb, ((ConvertTo-VipsPath $Path) + "[Q=100]")) | Out-Null
    foreach ($temp in @($gray, $rgb)) {
        $windowsPath = $temp -replace '/', '\'
        if (Test-Path -LiteralPath $windowsPath) { Remove-Item -LiteralPath $windowsPath -Force }
    }
}

function New-RgbaPng {
    # 4 band srgb + alpha=128：用来验证"透明转 JPEG 必须显式给底色"。
    param([string]$Path, [int]$Width = 800, [int]$Height = 600)

    $gray = ConvertTo-VipsPath ($Path + ".gray.v")
    $rgb = ConvertTo-VipsPath ($Path + ".rgb.v")
    $rgba = ConvertTo-VipsPath ($Path + ".rgba.v")
    $srgb = ConvertTo-VipsPath ($Path + ".srgb.v")
    Invoke-Vips @("gaussnoise", $gray, "$Width", "$Height", "--mean", "128", "--sigma", "12") | Out-Null
    Invoke-Vips @("bandjoin", "$gray $gray $gray", $rgb) | Out-Null
    Invoke-Vips @("bandjoin_const", $rgb, $rgba, "128") | Out-Null
    # pngsave 不接受 [interpretation=...]（只认 compression/effort 等保存器属性），
    # 必须先用 colourspace 把 4 band multiband 变成 srgb，否则 alpha 判定不成立。
    Invoke-Vips @("colourspace", $rgba, $srgb, "srgb") | Out-Null
    Invoke-Vips @("copy", $srgb, (ConvertTo-VipsPath $Path)) | Out-Null
    foreach ($temp in @($gray, $rgb, $rgba, $srgb)) {
        $windowsPath = $temp -replace '/', '\'
        if (Test-Path -LiteralPath $windowsPath) { Remove-Item -LiteralPath $windowsPath -Force }
    }
}

# BMP 在 V3.13 起也是受支持的输入格式了，这里改用 PSD（只有魔数 '8BPS'，内容无所谓）
# 作为"认识但不支持"的样本。
function New-PsdSample {
    param([string]$Path, [int]$Size = 256)
    $bytes = New-Object byte[] $Size
    $bytes[0] = 0x38; $bytes[1] = 0x42; $bytes[2] = 0x50; $bytes[3] = 0x53   # '8BPS'
    $bytes[4] = 0; $bytes[5] = 1                                             # version 1
    [IO.File]::WriteAllBytes($Path, $bytes)
}
function New-TiffSample {
    param([string]$Path, [int]$Width = 640, [int]$Height = 480)
    $gray = ConvertTo-VipsPath ($Path + ".gray.v")
    Invoke-Vips @("gaussnoise", $gray, "$Width", "$Height", "--mean", "128", "--sigma", "10") | Out-Null
    Invoke-Vips @("copy", $gray, (ConvertTo-VipsPath $Path)) | Out-Null
    $windowsPath = $gray -replace '/', '\'
    if (Test-Path -LiteralPath $windowsPath) { Remove-Item -LiteralPath $windowsPath -Force }
}

function New-16BitGraySample {
    # 16-bit 灰度噪声：PNG 用 compression=0 写源，保证默认 profile 重压后确实变小。
    param([string]$Path, [int]$Width = 1200, [int]$Height = 800)
    $parent = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    $raw = ConvertTo-VipsPath ($Path + ".raw.v")
    $cast16 = ConvertTo-VipsPath ($Path + ".u16.v")
    Invoke-Vips @("gaussnoise", $raw, "$Width", "$Height", "--mean", "32000", "--sigma", "500") | Out-Null
    Invoke-Vips @("cast", $raw, $cast16, "ushort") | Out-Null
    $outPath = ConvertTo-VipsPath $Path
    if ([IO.Path]::GetExtension($Path).ToLowerInvariant() -eq ".png") {
        Invoke-Vips @("pngsave", $cast16, $outPath, "--compression", "0", "--bitdepth", "16") | Out-Null
    } else {
        Invoke-Vips @("tiffsave", $cast16, $outPath) | Out-Null
    }
    foreach ($temp in @($raw, $cast16)) {
        $windowsPath = $temp -replace '/', '\'
        if (Test-Path -LiteralPath $windowsPath) { Remove-Item -LiteralPath $windowsPath -Force }
    }
}

function New-AnimatedGif {
    # 两帧上下拼接 + --page-height：一个真正多帧的 GIF（n-pages=2），
    # 用来验证"多帧门禁随探测一起下放后，串行与并发给出同样的结论"。
    param([string]$Path, [string]$WorkDir, [int]$Width = 320, [int]$Height = 240)
    $first = ConvertTo-VipsPath (Join-Path $WorkDir "frame1.v")
    $second = ConvertTo-VipsPath (Join-Path $WorkDir "frame2.v")
    $tall = ConvertTo-VipsPath (Join-Path $WorkDir "tall.v")
    Invoke-Vips @("gaussnoise", $first, "$Width", "$Height", "--mean", "100", "--sigma", "10") | Out-Null
    Invoke-Vips @("gaussnoise", $second, "$Width", "$Height", "--mean", "160", "--sigma", "10") | Out-Null
    Invoke-Vips @("join", $first, $second, $tall, "vertical") | Out-Null
    Invoke-Vips @("gifsave", $tall, (ConvertTo-VipsPath $Path), "--page-height", "$Height") | Out-Null
    foreach ($temp in @($first, $second, $tall)) {
        $windowsPath = $temp -replace '/', '\'
        if (Test-Path -LiteralPath $windowsPath) { Remove-Item -LiteralPath $windowsPath -Force }
    }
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
    # 必须在 Dispose 之前取：Dispose 之后 ExitCode 读不到（会变成空值，所有退出码断言都假失败）。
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

function Get-Summary {
    param([string]$OutDir)
    $logDir = Join-Path $OutDir "_logs"
    if (-not (Test-Path -LiteralPath $logDir)) { return $null }
    $file = Get-ChildItem -LiteralPath $logDir -Filter "summary-image-*.json" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime | Select-Object -Last 1
    if (-not $file) { return $null }
    return ([IO.File]::ReadAllText($file.FullName, [Text.UTF8Encoding]::new($false)) | ConvertFrom-Json)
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

function Get-Sha256([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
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
    $WorkRoot = Join-Path $env:TEMP ("imgreg-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
}
if (-not (Test-Path -LiteralPath $WorkRoot)) { [void][IO.Directory]::CreateDirectory($WorkRoot) }
$WorkRoot = (Resolve-Path -LiteralPath $WorkRoot).ProviderPath
Write-Host "工作目录：$WorkRoot" -ForegroundColor Cyan

function New-CaseDir([string]$Name) {
    $dir = Join-Path $WorkRoot $Name
    foreach ($child in @("src", "out", "out2")) {
        [void][IO.Directory]::CreateDirectory((Join-Path $dir $child))
    }
    return $dir
}

try {
    # =======================================================================
    # 用例 1：基本批量 + 报表
    # =======================================================================
    Test-Case "批量与报表" {
        $dir = New-CaseDir "basic"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        1..3 | ForEach-Object { New-NoiseJpeg (Join-Path $src "p$_.jpg") }

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out
        Add-Result "批量与报表" "退出码" "0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
        Test-StatusSet "批量与报表" $rows @{ "p1.jpg" = "SUCCESS"; "p2.jpg" = "SUCCESS"; "p3.jpg" = "SUCCESS" }

        $missing = @()
        foreach ($name in @("p1.jpg", "p2.jpg", "p3.jpg")) {
            foreach ($target in @((Join-Path $out $name), (Join-Path $out "$name.image-batch.json"))) {
                if (-not (Test-Path -LiteralPath $target)) { $missing += $target }
            }
        }
        Add-Result "批量与报表" "产物与清单齐全" "6 个文件都在" $(if ($missing.Count -eq 0) { "6/6" } else { "缺 $($missing.Count) 个" }) $(if ($missing.Count -eq 0) { "PASS" } else { "FAIL" })

        $summary = Get-Summary $out
        $ok = $null -ne $summary -and $summary.success -eq 3 -and $summary.failed -eq 0 -and $summary.effectiveWorkers -eq 1
        Add-Result "批量与报表" "summary 计数与串行标识" "success=3 failed=0 effectiveWorkers=1" $(if ($null -eq $summary) { "无 summary" } else { "success=$($summary.success) failed=$($summary.failed) effectiveWorkers=$($summary.effectiveWorkers)" }) $(if ($ok) { "PASS" } else { "FAIL" })

        $row = $rows | Where-Object File -eq "p1.jpg"
        $smaller = $null -ne $row -and [int64]$row.OutputBytes -lt [int64]$row.SourceBytes
        $verified = $null -ne $row -and $row.ValidationLevel -eq "FULL_DECODE"
        Add-Result "批量与报表" "产物变小且完成完整解码" "OutputBytes<SourceBytes 且 FULL_DECODE" "变小=$smaller 等级=$(if ($row) { $row.ValidationLevel } else { '-' })" $(if ($smaller -and $verified) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 2：原样重跑必须全部复用
    # =======================================================================
    Test-Case "幂等续跑" {
        $dir = Join-Path $WorkRoot "basic"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        $before = @{}
        foreach ($name in @("p1.jpg", "p2.jpg", "p3.jpg")) { $before[$name] = (Get-Sha256 (Join-Path $out $name)) }

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out
        Add-Result "幂等续跑" "退出码" "0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
        Test-StatusSet "幂等续跑" $rows @{ "p1.jpg" = "SKIPPED_EXISTS"; "p2.jpg" = "SKIPPED_EXISTS"; "p3.jpg" = "SKIPPED_EXISTS" }

        $changed = @()
        foreach ($name in $before.Keys) {
            if ((Get-Sha256 (Join-Path $out $name)) -ne $before[$name]) { $changed += $name }
        }
        Add-Result "幂等续跑" "产物未被重写" "字节不变" $(if ($changed.Count -eq 0) { "3/3 未变" } else { "变了：$($changed -join ',')" }) $(if ($changed.Count -eq 0) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 3：只改 mtime 仍复用；内容同长度篡改判 stale
    # =======================================================================
    Test-Case "源指纹" {
        $dir = Join-Path $WorkRoot "basic"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"

        $target = Join-Path $src "p1.jpg"
        (Get-Item -LiteralPath $target).LastWriteTimeUtc = (Get-Date).ToUniversalTime().AddMinutes(-30)
        $run1 = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows1 = Get-ReportRows $out
        $touched = ($rows1 | Where-Object File -eq "p1.jpg").Status
        Add-Result "源指纹" "只改 mtime 仍复用" "SKIPPED_EXISTS" $touched $(if ($touched -eq "SKIPPED_EXISTS") { "PASS" } else { "FAIL" })

        $bytes = [IO.File]::ReadAllBytes($target)
        $middle = [int]($bytes.Length / 2)
        $bytes[$middle] = [byte](($bytes[$middle] + 97) % 256)
        [IO.File]::WriteAllBytes($target, $bytes)
        $run2 = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows2 = Get-ReportRows $out
        $stale = ($rows2 | Where-Object File -eq "p1.jpg").Status
        Add-Result "源指纹" "同长度篡改判 stale" "SKIPPED_STALE_EXISTING 且 exit=1" "$stale / exit=$($run2.ExitCode)" $(if ($stale -eq "SKIPPED_STALE_EXISTING" -and $run2.ExitCode -eq 1) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 4：删清单 -> untracked；截断产物 -> invalid
    # =======================================================================
    Test-Case "既有产物异常" {
        $dir = Join-Path $WorkRoot "basic"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        Remove-Item -LiteralPath (Join-Path $out "p2.jpg.image-batch.json") -Force -ErrorAction SilentlyContinue
        $truncate = Join-Path $out "p3.jpg"
        $stream = [IO.File]::Open($truncate, "Open", "Write")
        $stream.SetLength(1000)
        $stream.Dispose()

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out
        Test-StatusSet "既有产物异常" $rows @{ "p2.jpg" = "SKIPPED_UNTRACKED_EXISTING"; "p3.jpg" = "SKIPPED_INVALID_EXISTING" }
        Add-Result "既有产物异常" "需处理项给出 exit 1" "1" "$($run.ExitCode)" $(if ($run.ExitCode -eq 1) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 5：graphics 档 JPEG 直通
    # =======================================================================
    Test-Case "graphics 直通" {
        $dir = New-CaseDir "graphics"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        1..2 | ForEach-Object { New-NoiseJpeg (Join-Path $src "g$_.jpg") 800 600 }

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "graphics", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out
        Test-StatusSet "graphics 直通" $rows @{ "g1.jpg" = "SKIPPED_POLICY_PASSTHROUGH"; "g2.jpg" = "SKIPPED_POLICY_PASSTHROUGH" }
        $produced = @(Get-ChildItem -LiteralPath $out -File -Filter "*.jpg" -ErrorAction SilentlyContinue)
        Add-Result "graphics 直通" "不产出文件且退出码 0" "0 个产物 / exit=0" "$($produced.Count) 个产物 / exit=$($run.ExitCode)" $(if ($produced.Count -eq 0 -and $run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 6：格式门禁（不支持 / 伪装扩展名 / 正常）
    # =======================================================================
    Test-Case "格式门禁" {
        $dir = New-CaseDir "formats"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        New-NoiseJpeg (Join-Path $src "ok.jpg") 800 600
        New-PsdSample (Join-Path $src "scan.psd")
        New-RgbaPng (Join-Path $src "really.png") 400 300
        Copy-Item -LiteralPath (Join-Path $src "really.png") -Destination (Join-Path $src "fake.jpg")

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out
        Test-StatusSet "格式门禁" $rows @{
            "ok.jpg"     = "SUCCESS"
            "scan.psd"   = "SKIPPED_UNSUPPORTED_FORMAT"
            "fake.jpg"   = "SKIPPED_FORMAT_MISMATCH"
        }
        # 噪声 PNG 在 compression 6 下本来就可能压不小，这里只关心它被正常处理（没被 alpha/格式挡住）。
        $pngStatus = ($rows | Where-Object File -eq "really.png").Status
        $pngHandled = $pngStatus -in @("SUCCESS", "SKIPPED_NOT_SMALLER")
        Add-Result "格式门禁" "带 alpha 的 PNG 正常处理" "SUCCESS 或 SKIPPED_NOT_SMALLER" "$pngStatus" $(if ($pngHandled) { "PASS" } else { "FAIL" })
        $psdOutput = Test-Path -LiteralPath (Join-Path $out "scan.psd")
        Add-Result "格式门禁" "不支持的格式不落产物" "scan.psd 无输出" $(if ($psdOutput) { "存在输出" } else { "无输出" }) $(if (-not $psdOutput) { "PASS" } else { "FAIL" })
        Add-Result "格式门禁" "退出码" "0（跳过不算失败）" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 7：目标撞车必须在编码前整批拒绝
    # =======================================================================
    Test-Case "碰撞预检" {
        $dir = New-CaseDir "collision"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        New-NoiseJpeg (Join-Path $src "same.jpg") 600 400
        New-RgbaPng (Join-Path $src "same.png") 600 400

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-TargetFormat", "PNG", "-AlphaBackground", "255 255 255", "-VipsPath", $script:Vips, "-ExitWithCode")
        $produced = @(Get-ChildItem -LiteralPath $out -File -Recurse -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike "*.log" -and $_.Directory.Name -ne "_logs" })
        Add-Result "碰撞预检" "整批拒绝" "退出码非 0 且无产物" "exit=$($run.ExitCode)，产物 $($produced.Count) 个" $(if ($run.ExitCode -ne 0 -and $produced.Count -eq 0) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 8：空目录 exit 2 / -WhatIf 不写文件
    # =======================================================================
    Test-Case "空输入与 WhatIf" {
        $dir = New-CaseDir "empty"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        $empty = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        Add-Result "空输入与 WhatIf" "空目录退出码" "2" "$($empty.ExitCode)" $(if ($empty.ExitCode -eq 2) { "PASS" } else { "FAIL" })

        $dir2 = New-CaseDir "whatif"
        $src2 = Join-Path $dir2 "src"
        $out2 = Join-Path $dir2 "out"
        1..2 | ForEach-Object { New-NoiseJpeg (Join-Path $src2 "w$_.jpg") 600 400 }
        $whatIf = Invoke-Compress @("-InputPath", $src2, "-OutputPath", $out2, "-LogDirectory", (Join-Path $out2 "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-WhatIf", "-ExitWithCode")
        # -WhatIf 仍然写日志（_logs 在预检前就建好），但绝不能有任何图片产物。
        $images = @(Get-ChildItem -LiteralPath $out2 -File -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -in @(".jpg", ".jpeg", ".png", ".webp") })
        $outsideLogs = @(Get-ChildItem -LiteralPath $out2 -File -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -notlike "*\_logs\*" })
        Add-Result "空输入与 WhatIf" "-WhatIf 不产出图片" "0 个图片 / 0 个非日志文件" "$($images.Count) 个图片 / $($outsideLogs.Count) 个非日志文件，exit=$($whatIf.ExitCode)" $(if ($images.Count -eq 0 -and $outsideLogs.Count -eq 0 -and $whatIf.ExitCode -eq 0) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 9：透明 PNG 转 JPEG 必须显式给底色
    # =======================================================================
    Test-Case "透明转 JPEG" {
        $dir = New-CaseDir "alpha"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        New-RgbaPng (Join-Path $src "icon.png") 400 300

        $noBg = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-TargetFormat", "JPEG", "-VipsPath", $script:Vips, "-ExitWithCode")
        $produced = @(Get-ChildItem -LiteralPath $out -File -Filter "*.jpg" -ErrorAction SilentlyContinue)
        Add-Result "透明转 JPEG" "未给底色即拒绝" "退出码非 0 且无产物" "exit=$($noBg.ExitCode)，产物 $($produced.Count)" $(if ($noBg.ExitCode -ne 0 -and $produced.Count -eq 0) { "PASS" } else { "FAIL" })

        $withBg = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-TargetFormat", "JPEG", "-AlphaBackground", "255 255 255", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out
        $status = ($rows | Where-Object File -eq "icon.png").Status
        Add-Result "透明转 JPEG" "给了底色后成功" "SUCCESS" "$status / exit=$($withBg.ExitCode)" $(if ($status -eq "SUCCESS" -and $withBg.ExitCode -eq 0) { "PASS" } else { "FAIL" })

        $jpg = Join-Path $out "icon.jpg"
        if (Test-Path -LiteralPath $jpg) {
            $bands = (& $script:VipsHeader -f bands $jpg 2>&1 | Select-Object -First 1).Trim()
            Add-Result "透明转 JPEG" "丢弃 alpha（3 通道）" "bands=3" "bands=$bands" $(if ($bands -eq "3") { "PASS" } else { "FAIL" })
        } else {
            Add-Result "透明转 JPEG" "丢弃 alpha（3 通道）" "bands=3" "产物不存在" "FAIL"
        }
    }

    # =======================================================================
    # 用例 10：-MaxLongEdge 只缩不放
    # =======================================================================
    Test-Case "缩放" {
        $dir = New-CaseDir "resize"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        New-NoiseJpeg (Join-Path $src "big.jpg") 2400 1600
        New-NoiseJpeg (Join-Path $src "small.jpg") 600 400

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-MaxLongEdge", "800", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out
        $big = $rows | Where-Object File -eq "big.jpg"
        $small = $rows | Where-Object File -eq "small.jpg"
        Add-Result "缩放" "大图长边压到 800" "800x533" "$($big.OutputWidth)x$($big.OutputHeight)" $(if ($big -and [int]$big.OutputWidth -eq 800 -and [int]$big.OutputHeight -eq 533) { "PASS" } else { "FAIL" })
        Add-Result "缩放" "小图不被放大" "600x400" "$($small.OutputWidth)x$($small.OutputHeight)" $(if ($small -and [int]$small.OutputWidth -eq 600 -and [int]$small.OutputHeight -eq 400) { "PASS" } else { "FAIL" })
        Add-Result "缩放" "退出码" "0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 10b：16-bit 位深保持（同格式重压、-MaxLongEdge 缩放、TIFF→PNG）
    # =======================================================================
    Test-Case "16-bit 位深保持" {
        $dir = New-CaseDir "bitdepth16"
        $srcDirect = Join-Path $dir "direct-src"
        $outDirect = Join-Path $dir "direct-out"
        New-16BitGraySample (Join-Path $srcDirect "same.png") 600 400

        $runDirect = Invoke-Compress @("-InputPath", $srcDirect, "-OutputPath", $outDirect, "-LogDirectory", (Join-Path $outDirect "_logs"), "-Profile", "photo", "-MinGainPercent", "0", "-VipsPath", $script:Vips, "-ExitWithCode")
        $directRow = Get-ReportRows $outDirect | Where-Object File -eq "same.png"
        $directOut = Join-Path $outDirect "same.png"
        $directFormat = Get-SampleBandFormat $directOut
        Add-Result "16-bit 位深保持" "16-bit PNG 同格式重压成功" "SUCCESS / exit=0" "$($directRow.Status) / exit=$($runDirect.ExitCode)" $(if ($directRow.Status -eq "SUCCESS" -and $runDirect.ExitCode -eq 0) { "PASS" } else { "FAIL" })
        Add-Result "16-bit 位深保持" "16-bit PNG 同格式重压保留 ushort" "ushort" "$directFormat" $(if ($directFormat -eq "ushort") { "PASS" } else { "FAIL" })

        $srcResize = Join-Path $dir "resize-src"
        $outResize = Join-Path $dir "resize-out"
        New-16BitGraySample (Join-Path $srcResize "big.png") 1200 800
        New-16BitGraySample (Join-Path $srcResize "from-tiff.tif") 1200 800
        $runResize = Invoke-Compress @("-InputPath", $srcResize, "-OutputPath", $outResize, "-LogDirectory", (Join-Path $outResize "_logs"), "-Profile", "photo", "-MaxLongEdge", "600", "-MinGainPercent", "0", "-VipsPath", $script:Vips, "-ExitWithCode")
        $resizeRows = Get-ReportRows $outResize
        $pngRow = $resizeRows | Where-Object File -eq "big.png"
        $tifRow = $resizeRows | Where-Object File -eq "from-tiff.tif"
        $pngOut = Join-Path $outResize "big.png"
        $tifOut = Join-Path $outResize "from-tiff.png"
        $pngFormat = Get-SampleBandFormat $pngOut
        $tifFormat = Get-SampleBandFormat $tifOut
        Add-Result "16-bit 位深保持" "16-bit PNG 缩放成功且尺寸正确" "SUCCESS / 600x400" "$($pngRow.Status) / $($pngRow.OutputWidth)x$($pngRow.OutputHeight) / exit=$($runResize.ExitCode)" $(if ($pngRow.Status -eq "SUCCESS" -and [int]$pngRow.OutputWidth -eq 600 -and [int]$pngRow.OutputHeight -eq 400 -and $runResize.ExitCode -eq 0) { "PASS" } else { "FAIL" })
        Add-Result "16-bit 位深保持" "16-bit PNG 缩放保留 ushort" "ushort" "$pngFormat" $(if ($pngFormat -eq "ushort") { "PASS" } else { "FAIL" })
        Add-Result "16-bit 位深保持" "16-bit TIFF 转 PNG 缩放保留 ushort" "SUCCESS / ushort" "$($tifRow.Status) / $tifFormat" $(if ($tifRow.Status -eq "SUCCESS" -and $tifFormat -eq "ushort") { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 11：-NoDecodeVerify 的验证等级与续跑口径
    # =======================================================================
    Test-Case "验证等级" {
        $dir = New-CaseDir "nodecode"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        New-NoiseJpeg (Join-Path $src "n1.jpg") 800 600

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-NoDecodeVerify", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out
        $level = ($rows | Where-Object File -eq "n1.jpg").ValidationLevel
        Add-Result "验证等级" "CSV 记 STRUCTURE_ONLY" "STRUCTURE_ONLY" $level $(if ($level -eq "STRUCTURE_ONLY") { "PASS" } else { "FAIL" })

        $manifestPath = Join-Path $out "n1.jpg.image-batch.json"
        $manifest = [IO.File]::ReadAllText($manifestPath, [Text.UTF8Encoding]::new($false)) | ConvertFrom-Json
        $flag = $manifest.verification.decodeVerifySkipped
        $verified = $manifest.verification.fullDecodeVerified
        Add-Result "验证等级" "清单标记跳过解码" "decodeVerifySkipped=true / fullDecodeVerified=false" "skip=$flag / verified=$verified" $(if ($flag -eq $true -and $verified -eq $false) { "PASS" } else { "FAIL" })

        $resume = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VerifyExistingDecode", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows2 = Get-ReportRows $out
        $status = ($rows2 | Where-Object File -eq "n1.jpg").Status
        $manifest2 = [IO.File]::ReadAllText($manifestPath, [Text.UTF8Encoding]::new($false)) | ConvertFrom-Json
        Add-Result "验证等级" "补做解码后升级为 FULL_DECODE" "SKIPPED_EXISTS + fullDecodeVerified=true" "$status / verified=$($manifest2.verification.fullDecodeVerified)" $(if ($status -eq "SKIPPED_EXISTS" -and $manifest2.verification.fullDecodeVerified -eq $true) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 12：并发与串行结果必须逐字节一致
    # =======================================================================
    if ($SkipConcurrency) {
        Add-Result "并发一致性" "用例" "已跳过" "-SkipConcurrency" "SKIP"
    } else {
        Test-Case "并发一致性" {
            $dir = New-CaseDir "parallel"
            $src = Join-Path $dir "src"
            $outSerial = Join-Path $dir "out"
            $outParallel = Join-Path $dir "out2"
            1..4 | ForEach-Object { New-NoiseJpeg (Join-Path $src "c$_.jpg") 1600 1200 }

            # -Quality 会进 policySignature：串行与并发必须用同一个值。V3.15.2 之前 worker 收不到
            # -Quality，并发批次实际按 profile 默认 Q 产出、清单却记 quality=0，这里同时守住"字节相同"
            # 与"签名相同"两件事。
            $serial = Invoke-Compress @("-InputPath", $src, "-OutputPath", $outSerial, "-LogDirectory", (Join-Path $outSerial "_logs"), "-Profile", "photo", "-Quality", "70", "-VipsPath", $script:Vips, "-MaxWorkers", "1", "-ExitWithCode")
            $parallel = Invoke-Compress @("-InputPath", $src, "-OutputPath", $outParallel, "-LogDirectory", (Join-Path $outParallel "_logs"), "-Profile", "photo", "-Quality", "70", "-VipsPath", $script:Vips, "-MaxWorkers", "2", "-ExitWithCode")
            Add-Result "并发一致性" "两次运行退出码" "0 / 0" "$($serial.ExitCode) / $($parallel.ExitCode)" $(if ($serial.ExitCode -eq 0 -and $parallel.ExitCode -eq 0) { "PASS" } else { "FAIL" })

            $diff = @()
            foreach ($name in @("c1.jpg", "c2.jpg", "c3.jpg", "c4.jpg")) {
                $a = Join-Path $outSerial $name
                $b = Join-Path $outParallel $name
                if (-not (Test-Path -LiteralPath $a) -or -not (Test-Path -LiteralPath $b)) { $diff += "$name 缺失"; continue }
                if ((Get-Sha256 $a) -ne (Get-Sha256 $b)) { $diff += "$name 字节不同" }
            }
            Add-Result "并发一致性" "产物逐字节相同" "4/4 相同" $(if ($diff.Count -eq 0) { "4/4 相同" } else { $diff -join "; " }) $(if ($diff.Count -eq 0) { "PASS" } else { "FAIL" })

            # 清单必须与命令行参数一致：policySignature 相同，且 policy.quality 记录的是 70 而不是 0。
            $manifestA = $null
            $manifestB = $null
            try { $manifestA = [IO.File]::ReadAllText((Join-Path $outSerial "c1.jpg.image-batch.json"), [Text.UTF8Encoding]::new($false)) | ConvertFrom-Json } catch {}
            try { $manifestB = [IO.File]::ReadAllText((Join-Path $outParallel "c1.jpg.image-batch.json"), [Text.UTF8Encoding]::new($false)) | ConvertFrom-Json } catch {}
            # StrictMode 下不能直接摸 $null 的属性，先拆成安全值再断言。
            $sigA = if ($null -eq $manifestA) { "" } else { [string]$manifestA.policySignature }
            $sigB = if ($null -eq $manifestB) { "" } else { [string]$manifestB.policySignature }
            $qualityB = if ($null -eq $manifestB) { "" } else { [string]$manifestB.policy.quality }
            $signatureSame = ($sigA -ne "" -and $sigA -eq $sigB)
            $qualityRecorded = ($qualityB -eq "70")
            Add-Result "并发一致性" "清单签名与 -Quality 一致" "签名相同且 policy.quality=70" $(if ($null -eq $manifestB) { "并行清单缺失" } else { "sig=$($sigA -eq $sigB) quality=$qualityB" }) $(if ($signatureSame -and $qualityRecorded) { "PASS" } else { "FAIL" })

            $rows = Get-ReportRows $outParallel
            $names = @($rows | ForEach-Object File)
            $ordered = ($names -join ",") -eq "c1.jpg,c2.jpg,c3.jpg,c4.jpg"
            Add-Result "并发一致性" "CSV 行序与输入顺序一致" "c1..c4" ($names -join ",") $(if ($ordered) { "PASS" } else { "FAIL" })

            $summary = Get-Summary $outParallel
            $workers = if ($null -ne $summary) { $summary.effectiveWorkers } else { "-" }
            Add-Result "并发一致性" "summary 记录生效并发" "effectiveWorkers>=2" "effectiveWorkers=$workers" $(if ($workers -ge 2) { "PASS" } else { "FAIL" })

            $consoleLogs = @(Get-ChildItem -LiteralPath (Join-Path $outParallel "_logs") -Filter "worker-image-*.console.log" -ErrorAction SilentlyContinue)
            Add-Result "并发一致性" "worker 控制台日志落盘" "≥1 个 console.log" "$($consoleLogs.Count) 个" $(if ($consoleLogs.Count -ge 1) { "PASS" } else { "FAIL" })
        }
    }

    # =======================================================================
    # 用例 13：探测下放（V3.29.29）
    #   非 -WhatIf 批次里父进程不再串行 vipsheader：作业文件的 entry.probe 全为 null，
    #   像素信息由真正处理该文件的一方探出来；于是"多帧/多页"这类依赖探测的判定随之下移，
    #   串行与并发必须仍给出逐条相同的结果。-WhatIf 例外，预览仍旧由父进程探。
    # =======================================================================
    Test-Case "探测下放" {
        $dir = New-CaseDir "probe-defer"
        $src = Join-Path $dir "src"
        $outSerial = Join-Path $dir "out"
        $outParallel = Join-Path $dir "out2"
        New-NoiseJpeg (Join-Path $src "k1.jpg") 1200 900
        New-NoiseJpeg (Join-Path $src "k2.jpg") 1200 900
        New-AnimatedGif -Path (Join-Path $src "anim.gif") -WorkDir $src

        $serial = Invoke-Compress @("-InputPath", $src, "-OutputPath", $outSerial, "-LogDirectory", (Join-Path $outSerial "_logs"), "-Profile", "photo", "-Quality", "70", "-VipsPath", $script:Vips, "-MaxWorkers", "1", "-ExitWithCode")
        $parallel = Invoke-Compress @("-InputPath", $src, "-OutputPath", $outParallel, "-LogDirectory", (Join-Path $outParallel "_logs"), "-Profile", "photo", "-Quality", "70", "-VipsPath", $script:Vips, "-MaxWorkers", "2", "-ExitWithCode")
        Add-Result "探测下放" "串行与并发退出码" "0 / 0" "$($serial.ExitCode) / $($parallel.ExitCode)" $(if ($serial.ExitCode -eq 0 -and $parallel.ExitCode -eq 0) { "PASS" } else { "FAIL" })

        # 作业文件是父进程交给 worker 的全部输入：probe 字段全为 null 才说明探测确实没在父进程发生。
        $jobs = @(Get-ChildItem -LiteralPath (Join-Path $outParallel "_logs") -Filter "jobs-image-*.json" -ErrorAction SilentlyContinue)
        $jobActual = "作业文件缺失"
        $jobOk = $false
        if ($jobs.Count -ge 1) {
            $payload = [IO.File]::ReadAllText($jobs[0].FullName, [Text.UTF8Encoding]::new($false)) | ConvertFrom-Json
            $entries = @($payload.entries)
            $nullCount = @($entries | Where-Object { $null -eq $_.probe }).Count
            $jobActual = "$nullCount/$($entries.Count) 条 probe=null"
            $jobOk = ($entries.Count -ge 3 -and $nullCount -eq $entries.Count)
        }
        Add-Result "探测下放" "作业文件不再下发 probe" "3/3 条 probe=null" $jobActual $(if ($jobOk) { "PASS" } else { "FAIL" })

        # 多帧 GIF 的门禁现在跑在处理端：串行/并发必须给出同一结论，且宽高照样记账。
        $rowsSerial = Get-ReportRows $outSerial
        $rowsParallel = Get-ReportRows $outParallel
        $gifSerial = $rowsSerial | Where-Object File -eq "anim.gif"
        $gifParallel = $rowsParallel | Where-Object File -eq "anim.gif"
        $gifStatus = if ($null -eq $gifParallel) { "缺行" } else { [string]$gifParallel.Status }
        Add-Result "探测下放" "多帧 GIF 在处理端被判跳" "SKIPPED_ANIMATED_OR_MULTIPAGE" $gifStatus $(if ($gifStatus -eq "SKIPPED_ANIMATED_OR_MULTIPAGE") { "PASS" } else { "FAIL" })

        $mismatch = @()
        foreach ($name in @("anim.gif", "k1.jpg", "k2.jpg")) {
            $a = $rowsSerial | Where-Object File -eq $name
            $b = $rowsParallel | Where-Object File -eq $name
            $sa = if ($null -eq $a) { "缺行" } else { "$($a.Status)|$($a.Reason)" }
            $sb = if ($null -eq $b) { "缺行" } else { "$($b.Status)|$($b.Reason)" }
            if ($sa -ne $sb) { $mismatch += ("{0}: [{1}] vs [{2}]" -f $name, $sa, $sb) }
        }
        $widthOk = ($null -ne $gifParallel -and [int]$gifParallel.SourceWidth -eq 320 -and [int]$gifParallel.SourceHeight -eq 240)
        Add-Result "探测下放" "跳过行的结论与宽高一致" "3 条状态/原因相同且 320x240" $(if ($mismatch.Count -eq 0) { "状态一致；宽高=$($gifParallel.SourceWidth)x$($gifParallel.SourceHeight)" } else { $mismatch -join "; " }) $(if ($mismatch.Count -eq 0 -and $widthOk) { "PASS" } else { "FAIL" })

        # -WhatIf 仍走父进程探测：预览清单里必须已经标出"多帧跳过"，而不是含糊的 PLANNED。
        $outWhatIf = Join-Path $dir "out3"
        $whatIf = Invoke-Compress @("-InputPath", $src, "-OutputPath", $outWhatIf, "-LogDirectory", (Join-Path $outWhatIf "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-WhatIf")
        $previewed = ($whatIf.Output -match 'anim\.gif\s+SKIPPED_ANIMATED_OR_MULTIPAGE')
        Add-Result "探测下放" "-WhatIf 预览仍在父进程探" "anim.gif=SKIPPED_ANIMATED_OR_MULTIPAGE" $(if ($previewed) { "预览已标出" } else { "预览未见该状态" }) $(if ($previewed) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 14：峰值锚点 top-K（V3.29.133）
    #   字节最大不等于像素最多：噪声 900x900 Q100 约 1.3 MB 但只有 0.81 MP，
    #   纯黑 3000x3000 Q75 只有约 106 KB 却有 9 MP。旧实现只探字节最大的噪声图，
    #   峰值被低估；新实现按体积取前 8 个候选全部探测，必须选中 9 MP 的 big.jpg。
    # =======================================================================
    Test-Case "峰值锚点" {
        $dir = New-CaseDir "peak-anchor"
        $src = Join-Path $dir "src"
        [void][IO.Directory]::CreateDirectory($src)
        New-NoiseJpeg (Join-Path $src "noise.jpg") 900 900 80
        $big = Join-Path $src "big.jpg"
        Invoke-Vips @("black", ((ConvertTo-VipsPath $big) + "[Q=75]"), "3000", "3000") | Out-Null
        $sizeNoise = (Get-Item -LiteralPath (Join-Path $src "noise.jpg")).Length
        $sizeBig = (Get-Item -LiteralPath $big).Length
        Add-Result "峰值锚点" "样本构造：噪声文件字节更大但像素更少" "noise 字节 > big 且 big 像素更大" ("noise={0:N0} B / big={1:N0} B" -f $sizeNoise, $sizeBig) $(if ($sizeNoise -gt $sizeBig) { "PASS" } else { "FAIL" })

        $out = Join-Path $dir "out"
        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-Quality", "70", "-MinGainPercent", "0", "-VipsPath", $script:Vips, "-MaxWorkers", "2", "-ExitWithCode")
        $eventsFile = @(Get-ChildItem -LiteralPath (Join-Path $out "_logs") -Filter "events-image-*.jsonl" -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1)
        $anchorEvent = $null
        if ($eventsFile.Count -eq 1) {
            foreach ($line in @(Get-Content -LiteralPath $eventsFile[0].FullName -Encoding UTF8)) {
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                $evt = $line | ConvertFrom-Json
                if ([string]$evt.event -eq "workers-peak-anchored") { $anchorEvent = $evt; break }
            }
        }
        $anchorName = if ($null -eq $anchorEvent) { "(无事件)" } else { [IO.Path]::GetFileName([string]$anchorEvent.anchor) }
        $anchorCount = if ($null -eq $anchorEvent) { -1 } else { [int]$anchorEvent.anchorCount }
        $anchorPeak = if ($null -eq $anchorEvent) { 0L } else { [long]$anchorEvent.peakBytes }
        Add-Result "峰值锚点" "前 8 候选取最大像素峰值" "anchor=big.jpg 且 anchorCount=2" ("anchor={0} anchorCount={1} peak={2:N0} B" -f $anchorName, $anchorCount, $anchorPeak) $(if ($anchorName -eq "big.jpg" -and $anchorCount -eq 2 -and $run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
        $expectedAnchorPeak = [long](3000L * 3000L * 1L * 1L * 2L) + [long](96MB)  # V3.29.135 校准公式：像素×通道×样本×2 + 96 MB（vips black 为 1-band 灰度）
        Add-Result "峰值锚点" "峰值覆盖 9 MP 并符合校准公式" ("peakBytes = {0} B（约 {1:N1} MB）" -f $expectedAnchorPeak, ($expectedAnchorPeak / 1MB)) ("{0:N0} B（{1:N1} MB）" -f $anchorPeak, ($anchorPeak / 1MB)) $(if ($anchorPeak -eq $expectedAnchorPeak) { "PASS" } else { "FAIL" })
    }
} finally {
    $pass = @($script:Results | Where-Object Verdict -eq "PASS").Count
    $fail = @($script:Results | Where-Object Verdict -eq "FAIL").Count
    $skip = @($script:Results | Where-Object Verdict -eq "SKIP").Count

    Write-Host ""
    $script:Results | Format-Table -AutoSize -Wrap Area, Check, Expected, Actual, Verdict | Out-String -Width 200 | Write-Host
    Write-Host ("图片回归：PASS {0} / FAIL {1} / SKIP {2}（共 {3} 项）" -f $pass, $fail, $skip, $script:Results.Count) -ForegroundColor $(if ($fail -gt 0) { "Red" } else { "Green" })

    if ($KeepArtifacts) {
        Write-Host "工作目录保留：$WorkRoot"
    } elseif (Test-Path -LiteralPath $WorkRoot) {
        try { Remove-Item -LiteralPath $WorkRoot -Recurse -Force } catch { Write-Host "清理工作目录失败：$($_.Exception.Message)" -ForegroundColor Yellow }
    }
}

if (@($script:Results | Where-Object Verdict -eq "FAIL").Count -gt 0) { exit 1 }
exit 0
