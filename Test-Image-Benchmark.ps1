#Requires -Version 7.0
# TEST-COUNT: 14
<#
.SYNOPSIS
    Benchmark-Image-Profile.ps1 的冒烟回归：固定样本、两格矩阵，校验三份报告与清理行为。

.DESCRIPTION
    基准脚本算错一个百分比不会有人发现，所以这里把"报告本身"当成被测对象：
    行数、列名、字节数与压缩率的自洽、Markdown/JSON 是否落地、FFmpeg 缺失时的降级、run-* 目录清理。

    样本全部现场合成（`gaussnoise` + `bandjoin`），不依赖 FFmpeg；有 FFmpeg 时额外断言 PSNR 有值。

.PARAMETER VipsPath
    libvips 的 bin 目录或 vips.exe。

.PARAMETER WorkRoot
    工作目录，默认 %TEMP%\imgbench-test-<时间戳>。

.PARAMETER KeepArtifacts
    保留工作目录（默认成功后清理）。

.NOTES
    退出码 0 = 全部 PASS，1 = 有 FAIL 或环境不可用。
#>
[CmdletBinding()]
param(
    [string]$VipsPath = "",
    [string]$WorkRoot = "",
    [switch]$KeepArtifacts
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:RepoRoot = $PSScriptRoot
$script:BenchmarkScript = Join-Path $script:RepoRoot "Benchmark-Image-Profile.ps1"
$script:Pwsh = (Get-Process -Id $PID).Path
$script:Vips = ""
$script:VipsHeader = ""
$script:Results = New-Object System.Collections.Generic.List[object]

function Add-Result([string]$Area, [string]$Check, [string]$Expected, [string]$Actual, [string]$Verdict) {
    $script:Results.Add([pscustomobject]@{
        Area     = $Area
        Check    = $Check
        Expected = $Expected
        Actual   = $Actual
        Verdict  = $Verdict
    })
    $color = switch ($Verdict) {
        "PASS" { "Green" }
        "FAIL" { "Red" }
        default { "Yellow" }
    }
    Write-Host ("[{0}] {1} :: {2}" -f $Verdict, $Area, $Check) -ForegroundColor $color
}

function Invoke-Case([string]$Name, [scriptblock]$Body) {
    Write-Host ""
    Write-Host "=== $Name ===" -ForegroundColor Cyan
    try { & $Body } catch {
        Add-Result $Name "用例未抛异常" "无异常" $_.Exception.Message "FAIL"
    }
}

function Resolve-VipsTool([string]$Candidate) {
    $vips = $null
    if (-not [string]::IsNullOrWhiteSpace($Candidate)) {
        if (Test-Path -LiteralPath $Candidate -PathType Leaf) { $vips = $Candidate }
        else {
            foreach ($relative in @("vips.exe", "bin\vips.exe")) {
                $probe = Join-Path $Candidate $relative
                if (Test-Path -LiteralPath $probe -PathType Leaf) { $vips = $probe; break }
            }
        }
    }
    if (-not $vips -and -not [string]::IsNullOrWhiteSpace($env:VIPS_HOME)) {
        foreach ($relative in @("bin\vips.exe", "vips.exe")) {
            $probe = Join-Path $env:VIPS_HOME $relative
            if (Test-Path -LiteralPath $probe -PathType Leaf) { $vips = $probe; break }
        }
    }
    if (-not $vips) {
        $command = Get-Command "vips.exe" -ErrorAction SilentlyContinue
        if ($command) { $vips = $command.Source }
    }
    if (-not $vips -or -not (Test-Path -LiteralPath $vips -PathType Leaf)) {
        throw "找不到 vips.exe。请用 -VipsPath 指定 bin 目录或 vips.exe。"
    }
    $header = Join-Path (Split-Path -Parent $vips) "vipsheader.exe"
    if (-not (Test-Path -LiteralPath $header -PathType Leaf)) { throw "vipsheader.exe 必须与 vips.exe 同目录：$header" }
    $script:Vips = (Resolve-Path -LiteralPath $vips).ProviderPath
    $script:VipsHeader = (Resolve-Path -LiteralPath $header).ProviderPath
}

function Invoke-Vips {
    param([string[]]$Arguments)
    $text = & $script:Vips @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw ("vips {0} 失败（退出码 {1}）：{2}" -f ($Arguments -join ' '), $LASTEXITCODE, ((@($text) -join "`n").Trim()))
    }
}

function ConvertTo-VipsPath([string]$Path) { return ($Path -replace '\\', '/') }

function Invoke-Benchmark {
    param([string[]]$Arguments)
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $script:Pwsh
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    foreach ($argument in (@("-NoProfile", "-NonInteractive", "-File", $script:BenchmarkScript) + $Arguments)) {
        [void]$psi.ArgumentList.Add([string]$argument)
    }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $psi
    [void]$process.Start()
    $outTask = $process.StandardOutput.ReadToEndAsync()
    $errTask = $process.StandardError.ReadToEndAsync()
    $process.WaitForExit()
    $text = ($outTask.GetAwaiter().GetResult() + $errTask.GetAwaiter().GetResult())
    $code = $process.ExitCode
    $process.Dispose()
    return [pscustomobject]@{ ExitCode = $code; Output = $text }
}

# ---------------------------------------------------------------------------
# 环境准备
# ---------------------------------------------------------------------------
Resolve-VipsTool $VipsPath
$version = (& $script:Vips --version 2>&1 | Select-Object -First 1).Trim()
$ffmpeg = Get-Command "ffmpeg.exe" -ErrorAction SilentlyContinue
$hasFFmpeg = $null -ne $ffmpeg

Write-Host "仓库：$script:RepoRoot" -ForegroundColor Cyan
Write-Host "libvips：$version（$script:Vips）" -ForegroundColor Cyan
Write-Host ("FFmpeg：{0}" -f $(if ($hasFFmpeg) { $ffmpeg.Source } else { "未找到（画质断言按 SKIP 处理）" })) -ForegroundColor Cyan

if ([string]::IsNullOrWhiteSpace($WorkRoot)) {
    if ([string]::IsNullOrWhiteSpace($env:TEMP)) { throw "TEMP 为空，请用 -WorkRoot 显式指定工作目录。" }
    $WorkRoot = Join-Path $env:TEMP ("imgbench-test-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
}
if (-not (Test-Path -LiteralPath $WorkRoot)) { [void][IO.Directory]::CreateDirectory($WorkRoot) }
$WorkRoot = (Resolve-Path -LiteralPath $WorkRoot).ProviderPath
Write-Host "工作目录：$WorkRoot" -ForegroundColor Cyan

try {
    # =======================================================================
    # 用例 1：两格矩阵的三份报告
    # =======================================================================
    Invoke-Case "报告与自洽" {
        $src = Join-Path $WorkRoot "src"
        $out = Join-Path $WorkRoot "bench"
        $tmp = Join-Path $WorkRoot "tmp"
        foreach ($dir in @($src, $out, $tmp)) { if (-not (Test-Path -LiteralPath $dir)) { [void][IO.Directory]::CreateDirectory($dir) } }

        # 两个不同内容的样本：一张平滑、一张噪声，避免压缩率恰好相同的巧合
        Invoke-Vips @("gaussnoise", (ConvertTo-VipsPath (Join-Path $tmp "n.v")), "480", "360", "--mean", "128", "--sigma", "10")
        Invoke-Vips @("bandjoin", "$(ConvertTo-VipsPath (Join-Path $tmp 'n.v')) $(ConvertTo-VipsPath (Join-Path $tmp 'n.v')) $(ConvertTo-VipsPath (Join-Path $tmp 'n.v'))", (ConvertTo-VipsPath (Join-Path $tmp "rgb.v")))
        Invoke-Vips @("jpegsave", (ConvertTo-VipsPath (Join-Path $tmp "rgb.v")), (ConvertTo-VipsPath (Join-Path $src "flat.jpg")), "--Q", "100")
        Invoke-Vips @("gaussnoise", (ConvertTo-VipsPath (Join-Path $tmp "noise.v")), "480", "360", "--mean", "128", "--sigma", "60")
        Invoke-Vips @("bandjoin", "$(ConvertTo-VipsPath (Join-Path $tmp 'noise.v')) $(ConvertTo-VipsPath (Join-Path $tmp 'noise.v')) $(ConvertTo-VipsPath (Join-Path $tmp 'noise.v'))", (ConvertTo-VipsPath (Join-Path $tmp "rgb2.v")))
        Invoke-Vips @("jpegsave", (ConvertTo-VipsPath (Join-Path $tmp "rgb2.v")), (ConvertTo-VipsPath (Join-Path $src "noisy.jpg")), "--Q", "100")

        $run = Invoke-Benchmark @("-InputPath", $src, "-WorkRoot", $out, "-VipsPath", $script:Vips, "-Quality", "70,90")
        Add-Result "报告与自洽" "退出码" "0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })

        $csvPath = Join-Path $out "benchmark-image-summary.csv"
        $mdPath = Join-Path $out "benchmark-image-summary.md"
        $jsonPath = Join-Path $out "benchmark-image-summary.json"
        $csvOk = (Test-Path -LiteralPath $csvPath) -and (Test-Path -LiteralPath $mdPath) -and (Test-Path -LiteralPath $jsonPath)
        Add-Result "报告与自洽" "三份报告落地" "CSV + MD + JSON" "$(($csvOk) ? "齐全" : "缺失")" $(if ($csvOk) { "PASS" } else { "FAIL" })

        $rows = @(Import-Csv -LiteralPath $csvPath -Encoding UTF8)
        Add-Result "报告与自洽" "CSV 行数" "2（两格）" "$($rows.Count)" $(if ($rows.Count -eq 2) { "PASS" } else { "FAIL" })

        $required = @("Variant", "Files", "SourceBytes", "OutputBytes", "ReductionPercent", "WallSeconds", "PeakMemoryMB", "PsnrAvg", "PsnrMin", "SsimAvg", "LargerCount", "SkippedCount", "FailedCount", "PipelineExitCode", "QualityStatus")
        $columns = @($rows[0].PSObject.Properties.Name)
        $missing = @($required | Where-Object { $columns -notcontains $_ })
        Add-Result "报告与自洽" "CSV 必需列" ($required -join ",") $(if ($missing.Count -eq 0) { "全部存在" } else { "缺：" + ($missing -join ",") }) $(if ($missing.Count -eq 0) { "PASS" } else { "FAIL" })

        $mismatch = New-Object System.Collections.Generic.List[string]
        foreach ($row in $rows) {
            $sourceBytes = [double]$row.SourceBytes
            $outputBytes = [double]$row.OutputBytes
            if ($sourceBytes -le 0) { $mismatch.Add("$($row.Variant) SourceBytes=0"); continue }
            $expected = [math]::Round((1 - ($outputBytes / $sourceBytes)) * 100, 2)
            if ([math]::Abs($expected - [double]$row.ReductionPercent) -gt 0.02) {
                $mismatch.Add("$($row.Variant) 期望 $expected 实际 $($row.ReductionPercent)")
            }
        }
        Add-Result "报告与自洽" "压缩率与字节数自洽" "逐格误差 <=0.02" $(if ($mismatch.Count -eq 0) { "一致" } else { $mismatch -join "; " }) $(if ($mismatch.Count -eq 0) { "PASS" } else { "FAIL" })

        $filesOk = @($rows | Where-Object { [int]$_.Files -ne 2 }).Count -eq 0
        Add-Result "报告与自洽" "每格文件数" "2" (($rows | ForEach-Object { "$($_.Variant)=$($_.Files)" }) -join " ") $(if ($filesOk) { "PASS" } else { "FAIL" })

        $json = Get-Content -LiteralPath $jsonPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $jsonOk = $json.variants.Count -eq 2 -and $json.sampleCount -eq 2 -and $json.schemaVersion -eq 1
        Add-Result "报告与自洽" "JSON 汇总" "variants=2 / sampleCount=2 / schemaVersion=1" "variants=$($json.variants.Count) / sampleCount=$($json.sampleCount) / schemaVersion=$($json.schemaVersion)" $(if ($jsonOk) { "PASS" } else { "FAIL" })

        $mdText = Get-Content -LiteralPath $mdPath -Raw -Encoding UTF8
        $mdOk = $mdText -match "\| 变体 \|" -and $mdText -match "photo_Source_q70_eorig" -and $mdText -match "photo_Source_q90_eorig"
        Add-Result "报告与自洽" "Markdown 表格" "含表头与两行变体" $(if ($mdOk) { "命中" } else { "缺行" }) $(if ($mdOk) { "PASS" } else { "FAIL" })

        if ($hasFFmpeg) {
            $psnrOk = @($rows | Where-Object { $_.QualityStatus -ne "OK" -or -not $_.PsnrAvg }).Count -eq 0
            Add-Result "报告与自洽" "FFmpeg 画质有值" "两格 QualityStatus=OK 且 PSNR 非空" (($rows | ForEach-Object { "$($_.Variant)=$($_.QualityStatus)/$(if ($_.PsnrAvg) { $_.PsnrAvg } else { "-" })" }) -join " ") $(if ($psnrOk) { "PASS" } else { "FAIL" })
        } else {
            Add-Result "报告与自洽" "FFmpeg 缺失时降级" "QualityStatus=SKIP" (($rows | ForEach-Object { $_.QualityStatus }) -join ",") $(if (@($rows | Where-Object { $_.QualityStatus -ne "SKIP" }).Count -eq 0) { "PASS" } else { "FAIL" })
        }
    }

    # =======================================================================
    # 用例 2：-NoQualityMetric 与清理行为
    # =======================================================================
    Invoke-Case "降级与清理" {
        $src = Join-Path $WorkRoot "src"
        $out = Join-Path $WorkRoot "bench-nofq"
        $run = Invoke-Benchmark @("-InputPath", $src, "-WorkRoot", $out, "-VipsPath", $script:Vips, "-Quality", "80", "-NoQualityMetric")
        Add-Result "降级与清理" "退出码" "0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })

        $rows = @(Import-Csv -LiteralPath (Join-Path $out "benchmark-image-summary.csv") -Encoding UTF8)
        $skipAll = @($rows | Where-Object { $_.QualityStatus -eq "SKIP" }).Count -eq $rows.Count
        Add-Result "降级与清理" "-NoQualityMetric 一律 SKIP" "全部 SKIP" (($rows | ForEach-Object { $_.QualityStatus }) -join ",") $(if ($skipAll) { "PASS" } else { "FAIL" })
        $emptyMetrics = @($rows | Where-Object { $_.PsnrAvg -or $_.SsimAvg }).Count -eq 0
        Add-Result "降级与清理" "跳过度量时不写画质值" "PsnrAvg/SSimAvg 为空" $(if ($emptyMetrics) { "空" } else { "有值" }) $(if ($emptyMetrics) { "PASS" } else { "FAIL" })

        $leftover = @(Get-ChildItem -LiteralPath $out -Directory -Filter "run-*" -ErrorAction SilentlyContinue)
        Add-Result "降级与清理" "默认清理 run-* 产物" "0 个残留" "$($leftover.Count) 个" $(if ($leftover.Count -eq 0) { "PASS" } else { "FAIL" })
        $reportsKept = (Test-Path -LiteralPath (Join-Path $out "benchmark-image-summary.md"))
        Add-Result "降级与清理" "报告不被清理" "MD 仍存在" $(if ($reportsKept) { "存在" } else { "缺失" }) $(if ($reportsKept) { "PASS" } else { "FAIL" })
    }
} finally {
    $pass = @($script:Results | Where-Object Verdict -eq "PASS").Count
    $fail = @($script:Results | Where-Object Verdict -eq "FAIL").Count
    $skip = @($script:Results | Where-Object Verdict -eq "SKIP").Count

    Write-Host ""
    $script:Results | Format-Table -AutoSize -Wrap Area, Check, Expected, Actual, Verdict | Out-String -Width 200 | Write-Host
    Write-Host ("图片基准回归：PASS {0} / FAIL {1} / SKIP {2}（共 {3} 项）" -f $pass, $fail, $skip, $script:Results.Count) -ForegroundColor $(if ($fail -gt 0) { "Red" } else { "Green" })

    if ($KeepArtifacts) {
        Write-Host "工作目录保留：$WorkRoot"
    } elseif (Test-Path -LiteralPath $WorkRoot) {
        try { Remove-Item -LiteralPath $WorkRoot -Recurse -Force } catch { Write-Host "清理工作目录失败：$($_.Exception.Message)" -ForegroundColor Yellow }
    }
}

if (@($script:Results | Where-Object Verdict -eq "FAIL").Count -gt 0) { exit 1 }
exit 0
