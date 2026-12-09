#Requires -Version 7.0
# TEST-COUNT: 8

<#
.SYNOPSIS
    图片超时回归：用编译出来的 vips 桩验证"每文件超时"的终止、记账与清理。

.DESCRIPTION
    对应 docs/CODE-MAP.md §10.5 的 Test-Image-Timeout 条目。真实的 vips 不会挂住，所以这里用
    csc 现编两个小 exe 冒充 libvips：

      * `vips.exe`：收到 `--version` 就打印版本号；其余任何调用都睡 10 分钟（模拟挂死）；
      * `vipsheader.exe`：`--version` 同样打印版本号；其余调用打印一组合法头字段，
        让预检能正常通过、把流程推进到编码阶段。

    断言：两个文件都按 `-FileTimeoutSeconds` 各自超时（批次不中断）、状态为 `FAILED`、原因写明超时、
    不产出任何图片、不残留 `.partial`/`.tmp`、不留孤儿 vips 进程、总耗时远小于默认 600 秒。

    桩用 .NET Framework 的 csc.exe 编译（Windows 自带），不需要联网、不需要安装 SDK。

.PARAMETER WorkRoot
    工作目录。缺省为 %TEMP%\imgtimeout-<时间戳>，跑完自动删除。

.PARAMETER KeepArtifacts
    保留工作目录（排查失败用）。

.PARAMETER TimeoutSeconds
    传给主脚本的 `-FileTimeoutSeconds`，默认 3。调大只是让测试更慢，不会更可靠。

.EXAMPLE
    .\Test-Image-Timeout.ps1
#>
[CmdletBinding()]
param(
    [string]$WorkRoot = "",
    [switch]$KeepArtifacts,
    [ValidateRange(1, 60)][int]$TimeoutSeconds = 3
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:RepoRoot = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).ProviderPath }
$script:CompressScript = Join-Path $script:RepoRoot "Compress-Image.ps1"
$script:Results = New-Object System.Collections.ArrayList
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
# 桩的编译
# ---------------------------------------------------------------------------
function Get-CscPath {
    $candidates = @(
        (Join-Path $env:WINDIR "Microsoft.NET\Framework64\v4.0.30319\csc.exe"),
        (Join-Path $env:WINDIR "Microsoft.NET\Framework\v4.0.30319\csc.exe")
    )
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    throw "找不到 csc.exe（.NET Framework 4 编译器）。这个脚本用编译出的桩冒充 libvips，需要它。"
}

function New-VipsStub {
    # hang = $true：非 --version 调用一律睡 10 分钟；否则打印合法头字段。
    param([string]$Directory, [string]$Version, [switch]$Hang)

    [void][IO.Directory]::CreateDirectory($Directory)
    $program = if ($Hang) {
        @'
using System;
using System.Threading;
public class VipsStub {
    public static int Main(string[] args) {
        foreach (string a in args) { if (a == "--version") { Console.WriteLine("__VERSION__"); return 0; } }
        Thread.Sleep(600000);
        return 0;
    }
}
'@
    } else {
        @'
using System;
using System.Threading;
public class VipsHeaderStub {
    public static int Main(string[] args) {
        foreach (string a in args) { if (a == "--version") { Console.WriteLine("__VERSION__"); return 0; } }
        Console.WriteLine("width: 640");
        Console.WriteLine("height: 480");
        Console.WriteLine("bands: 3");
        Console.WriteLine("format: uchar");
        Console.WriteLine("interpretation: srgb");
        Console.WriteLine("n-pages: 1");
        return 0;
    }
}
'@
    }
    $program = $program.Replace("__VERSION__", $Version)
    $name = if ($Hang) { "vips" } else { "vipsheader" }
    $source = Join-Path $Directory "$name.cs"
    $exe = Join-Path $Directory "$name.exe"
    [IO.File]::WriteAllText($source, $program, [Text.UTF8Encoding]::new($false))

    $output = & $script:Csc /nologo /target:exe "/out:$exe" $source 2>&1
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $exe)) {
        throw ("编译 $name.exe 失败：{0}" -f ((@($output) -join "`n").Trim()))
    }
    return $exe
}

# 16×16 的极小 JPEG（Q90 噪声图），base64 内联，避免脚本依赖任何外部素材。
$script:TinyJpegBase64 = @(
    "/9j/4QC8RXhpZgAASUkqAAgAAAAGABIBAwABAAAAAQAAABoBBQABAAAAVgAAABsBBQABAAAAXgAAACgBAwABAAAAAgAAABMCAwABAAAAAQAAAGmHBAABAAAA",
    "ZgAAAAAAAAA4YwAA6AMAADhjAADoAwAABgAAkAcABAAAADAyMTABkQcABAAAAAECAwAAoAcABAAAADAxMDABoAMAAQAAAP//AAACoAQAAQAAABAAAAADoAQA",
    "AQAAABAAAAAAAAAA/9sAQwADAgIDAgIDAwMDBAMDBAUIBQUEBAUKBwcGCAwKDAwLCgsLDQ4SEA0OEQ4LCxAWEBETFBUVFQwPFxgWFBgSFBUU/9sAQwEDBAQF",
    "BAUJBQUJFA0LDRQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQU/8AAEQgAEAAQAwERAAIRAQMRAf/EAB8AAAEFAQEB",
    "AQEBAAAAAAAAAAABAgMEBQYHCAkKC//EALUQAAIBAwMCBAMFBQQEAAABfQECAwAEEQUSITFBBhNRYQcicRQygZGhCCNCscEVUtHwJDNicoIJChYXGBkaJSYn",
    "KCkqNDU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6g4SFhoeIiYqSk5SVlpeYmZqio6Slpqeoqaqys7S1tre4ubrCw8TFxsfIycrS09TV",
    "1tfY2drh4uPk5ebn6Onq8fLz9PX29/j5+v/EAB8BAAMBAQEBAQEBAQEAAAAAAAABAgMEBQYHCAkKC//EALURAAIBAgQEAwQHBQQEAAECdwABAgMRBAUhMQYS",
    "QVEHYXETIjKBCBRCkaGxwQkjM1LwFWJy0QoWJDThJfEXGBkaJicoKSo1Njc4OTpDREVGR0hJSlNUVVZXWFlaY2RlZmdoaWpzdHV2d3h5eoKDhIWGh4iJipKT",
    "lJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uLj5OXm5+jp6vLz9PX29/j5+v/aAAwDAQACEQMRAD8AW/k1W63HyhcT2/8Apto4",
    "UlZdrF2liZAUiw2xyCucKWzhcEAn07VvOsrFbx4dZjui5kvZpmMxI3SZ2oBJICQ28EsysAFTmgCnoUM5keKO5iklY/abaC6VJ7h5BHLl1hIdcAOWUMRksQDk",
    "YIBBDrmo/wBi2Vwmmf2GEVbd1nmWOYwpPJ8qMhBP71lIY4yWX/WAEqAf/9k="
) -join ""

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
$script:Csc = Get-CscPath
Write-Host "仓库：$script:RepoRoot" -ForegroundColor Cyan
Write-Host "编译器：$script:Csc" -ForegroundColor Cyan

if ([string]::IsNullOrWhiteSpace($WorkRoot)) {
    if ([string]::IsNullOrWhiteSpace($env:TEMP)) { throw "TEMP 为空，请用 -WorkRoot 显式指定工作目录。" }
    $WorkRoot = Join-Path $env:TEMP ("imgtimeout-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
}
if (-not (Test-Path -LiteralPath $WorkRoot)) { [void][IO.Directory]::CreateDirectory($WorkRoot) }
$WorkRoot = (Resolve-Path -LiteralPath $WorkRoot).ProviderPath
Write-Host "工作目录：$WorkRoot" -ForegroundColor Cyan

try {
    # =======================================================================
    # 用例 1：编码阶段挂死 → 每文件超时、批次继续、不留半成品
    # =======================================================================
    Test-Case "编码超时" {
        $stubDir = Join-Path $WorkRoot "stub"
        $src = Join-Path $WorkRoot "src"
        $out = Join-Path $WorkRoot "out"
        foreach ($dir in @($src, $out)) { [void][IO.Directory]::CreateDirectory($dir) }

        $version = "vips-8.18.8-stub"
        [void](New-VipsStub -Directory $stubDir -Version $version -Hang)
        [void](New-VipsStub -Directory $stubDir -Version $version)
        Add-Result "编码超时" "桩编译" "vips.exe + vipsheader.exe 均为版本 $version" "已生成" "PASS"

        $bytes = [Convert]::FromBase64String($script:TinyJpegBase64)
        1..2 | ForEach-Object { [IO.File]::WriteAllBytes((Join-Path $src "slow$_.jpg"), $bytes) }

        $stopwatch = [Diagnostics.Stopwatch]::StartNew()
        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $stubDir, "-FileTimeoutSeconds", "$TimeoutSeconds", "-ExitWithCode")
        $stopwatch.Stop()
        $elapsed = $stopwatch.Elapsed.TotalSeconds

        $rows = Get-ReportRows $out
        $failed = @($rows | Where-Object Status -eq "FAILED")
        Add-Result "编码超时" "两个文件都记 FAILED（批次不中断）" "2 行 FAILED" "$($failed.Count) 行 FAILED / 共 $($rows.Count) 行" $(if ($failed.Count -eq 2) { "PASS" } else { "FAIL" })

        $reasons = ($failed | ForEach-Object { [string]$_.Reason }) -join " | "
        $timeoutWorded = $failed.Count -gt 0 -and @($failed | Where-Object { [string]$_.Reason -like "*超时*" }).Count -eq $failed.Count
        Add-Result "编码超时" "原因写明超时" "每行原因都含'超时'" $reasons $(if ($timeoutWorded) { "PASS" } else { "FAIL" })

        $products = @(Get-ChildItem -LiteralPath $out -File -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -in @(".jpg", ".jpeg", ".png", ".webp") -and $_.Directory.Name -ne "_logs" })
        Add-Result "编码超时" "不产出图片" "0 个产物" "$($products.Count) 个" $(if ($products.Count -eq 0) { "PASS" } else { "FAIL" })

        $residue = @(Get-ChildItem -LiteralPath $out -File -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like "*.partial*" -or $_.Name -like "*.tmp" })
        Add-Result "编码超时" "不留临时文件" "0 个 .partial/.tmp" "$($residue.Count) 个" $(if ($residue.Count -eq 0) { "PASS" } else { "FAIL" })

        # 桩进程名就是 vips；超时终止必须连子进程一起杀掉，否则机器上会攒一堆睡死的 vips。
        $orphan = @(Get-Process -Name "vips" -ErrorAction SilentlyContinue)
        Add-Result "编码超时" "不留孤儿 vips 进程" "0 个" "$($orphan.Count) 个" $(if ($orphan.Count -eq 0) { "PASS" } else { "FAIL" })

        # 2 个文件 × 3 秒超时 + 启动开销；若超时没生效会等 600 秒，这里一眼能看出来。
        $fastEnough = $elapsed -lt 30
        Add-Result "编码超时" "按 -FileTimeoutSeconds 生效" "总耗时 < 30 秒（2 × $TimeoutSeconds 秒）" ("{0:N1} 秒" -f $elapsed) $(if ($fastEnough) { "PASS" } else { "FAIL" })

        Add-Result "编码超时" "退出码" "1" "$($run.ExitCode)" $(if ($run.ExitCode -eq 1) { "PASS" } else { "FAIL" })
    }
} finally {
    $pass = @($script:Results | Where-Object Verdict -eq "PASS").Count
    $fail = @($script:Results | Where-Object Verdict -eq "FAIL").Count
    $skip = @($script:Results | Where-Object Verdict -eq "SKIP").Count

    Write-Host ""
    $script:Results | Format-Table -AutoSize -Wrap Area, Check, Expected, Actual, Verdict | Out-String -Width 200 | Write-Host
    Write-Host ("图片超时：PASS {0} / FAIL {1} / SKIP {2}（共 {3} 项）" -f $pass, $fail, $skip, $script:Results.Count) -ForegroundColor $(if ($fail -gt 0) { "Red" } else { "Green" })

    if ($KeepArtifacts) {
        Write-Host "工作目录保留：$WorkRoot"
    } elseif (Test-Path -LiteralPath $WorkRoot) {
        try { Remove-Item -LiteralPath $WorkRoot -Recurse -Force } catch { Write-Host "清理工作目录失败：$($_.Exception.Message)" -ForegroundColor Yellow }
    }
}

if (@($script:Results | Where-Object Verdict -eq "FAIL").Count -gt 0) { exit 1 }
exit 0
