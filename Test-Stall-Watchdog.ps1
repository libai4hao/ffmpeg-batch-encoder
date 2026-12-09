#Requires -Version 7.0
# TEST-COUNT: 10
# Stall-watchdog regression: builds a stub "ffmpeg.exe" that prints one progress block and then
# hangs forever, puts it first on PATH, and verifies Compress-Video.ps1 kills it after
# -StallTimeoutSeconds instead of blocking the batch indefinitely. Also checks the parameter
# validation rule (threshold >= 3x progress refresh period). Requires the .NET SDK to build the
# stub; skips with a warning when only the runtime is installed.

[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-stall-test-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
    [switch]$KeepWorkDirectory
)

Set-StrictMode -Version Latest
$checks = 0
$ErrorActionPreference = "Stop"
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$compress = Join-Path $PSScriptRoot "Compress-Video.ps1"
if (-not (Test-Path -LiteralPath $compress -PathType Leaf)) { throw "找不到主程序：$compress" }

$dotnet = (Get-Command dotnet -ErrorAction SilentlyContinue)
if (-not $dotnet) {
    Write-Warning "未安装 dotnet SDK，跳过挂起看门狗测试（其余回归不受影响）。"
    exit 0
}
$sdks = @(& dotnet --list-sdks 2>$null)
if ($sdks.Count -eq 0) {
    Write-Warning "dotnet 仅有运行时、没有 SDK，跳过挂起看门狗测试。"
    exit 0
}
$runtimes = @(& dotnet --list-runtimes 2>$null | Where-Object { $_ -match '^Microsoft\.NETCore\.App (\d+)\.' } | ForEach-Object { [int]$Matches[1] })
if ($runtimes.Count -eq 0) { throw "无法解析 dotnet 运行时版本" }
$tfm = "net$(($runtimes | Measure-Object -Maximum).Maximum).0"

if (Test-Path -LiteralPath $WorkDirectory) {
    $checks++
    if (@(Get-ChildItem -LiteralPath $WorkDirectory -Force).Count -gt 0) { throw "测试目录必须为空：$WorkDirectory" }
} else {
    New-Item -ItemType Directory -Force -Path $WorkDirectory | Out-Null
}
$WorkDirectory = (Resolve-Path -LiteralPath $WorkDirectory).Path
$sourceDir = Join-Path $WorkDirectory "source"
$outputDir = Join-Path $WorkDirectory "output"
$stubDir = Join-Path $WorkDirectory "stub"
$shimDir = Join-Path $WorkDirectory "shim"
New-Item -ItemType Directory -Force -Path $sourceDir,$outputDir,$stubDir,$shimDir | Out-Null
$testSucceeded = $false
$savedPath = $env:PATH

try {
    Write-Host "[1/5] 生成 1 秒真实样片（ffprobe 走真实 FFmpeg）……"
    & $ffmpeg -hide_banner -y -f lavfi -i "testsrc2=size=320x240:rate=5" -t 1 -an -c:v libx264 -preset ultrafast -pix_fmt yuv420p (Join-Path $sourceDir "stall-fixture.mp4") 2>$null
    $checks++
    if ($LASTEXITCODE -ne 0) { throw "生成样片失败" }

    Write-Host "[2/5] 编译挂起桩 ffmpeg.exe（$tfm）……"
    Set-Content -LiteralPath (Join-Path $stubDir "ffmpeg.csproj") -Encoding UTF8 -Value @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>$tfm</TargetFramework>
    <AssemblyName>ffmpeg</AssemblyName>
    <Nullable>disable</Nullable>
    <ImplicitUsings>disable</ImplicitUsings>
  </PropertyGroup>
</Project>
"@
    Set-Content -LiteralPath (Join-Path $stubDir "Program.cs") -Encoding UTF8 -Value @"
using System;
using System.Threading;
class Program {
    static int Main(string[] args) {
        foreach (var a in args) {
            if (a == "-version") { Console.WriteLine("ffmpeg version stall-stub 1.0"); return 0; }
        }
        Console.WriteLine("frame=1");
        Console.WriteLine("out_time=00:00:00.200000");
        Console.WriteLine("progress=continue");
        Console.Out.Flush();
        Thread.Sleep(Timeout.Infinite);
        return 0;
    }
}
"@
    & dotnet build (Join-Path $stubDir "ffmpeg.csproj") -c Release -o $shimDir --nologo -v q 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "编译挂起桩失败（dotnet build 退出码 $LASTEXITCODE）" }
    $stubExe = Join-Path $shimDir "ffmpeg.exe"
    if (-not (Test-Path -LiteralPath $stubExe)) { throw "未生成桩可执行文件：$stubExe" }

    Write-Host "[3/5] 参数校验：阈值低于 3 倍刷新周期必须直接拒绝……"
    $validationRejected = $false
    try {
        & $compress -InputPath $sourceDir -OutputPath $outputDir -LogDirectory (Join-Path $outputDir '_logs') -NoProgress -StallTimeoutSeconds 2 -ProgressRefreshSeconds 1 -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 | Out-Null
    } catch {
        if ($_.Exception.Message -match "3 倍") { $validationRejected = $true }
    }
    $checks++
    if (-not $validationRejected) { throw "StallTimeoutSeconds < 3x ProgressRefreshSeconds 未被拒绝" }

    Write-Host "[4/5] 挂起看门狗：桩进程输出一行进度后永久挂起，应在约 3 秒后被终止……"
    $env:PATH = $shimDir + [IO.Path]::PathSeparator + $savedPath
    $global:FFmpegBatchExitCode = 0
    $watch = [Diagnostics.Stopwatch]::StartNew()
    & $compress -InputPath $sourceDir -OutputPath $outputDir -LogDirectory (Join-Path $outputDir '_logs') -NoProgress -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -StallTimeoutSeconds 3 -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0
    $watch.Stop()
    $env:PATH = $savedPath
    $checks++
    if ($global:FFmpegBatchExitCode -ne 1) { throw "挂起批次应返回退出码 1，实际 $global:FFmpegBatchExitCode" }
    $checks++
    if ($watch.Elapsed.TotalSeconds -gt 60) { throw "看门狗耗时 $([math]::Round($watch.Elapsed.TotalSeconds,1)) 秒，远超 3 秒阈值" }

    Write-Host "[5/5] 校验 CSV/事件/进程清理……"
    $reports = @(Get-ChildItem -LiteralPath (Join-Path $outputDir "_logs") -Filter "report-*.csv" -File)
    if ($reports.Count -lt 1) { throw "未生成 CSV 报告" }
    $rows = @(Import-Csv -LiteralPath $reports[-1].FullName)
    $stallRow = @($rows | Where-Object { $_.Source -like "*stall-fixture.mp4" })
    $checks++
    if ($stallRow.Count -ne 1) { throw "CSV 中应有 1 条样片记录" }
    $checks++
    if ($stallRow[0].Status -ne "FAILED") { throw "挂起文件状态应为 FAILED，实际 $($stallRow[0].Status)" }
    $checks++
    if ($stallRow[0].Error -notmatch "疑似挂起") { throw "失败原因应包含挂起说明，实际：$($stallRow[0].Error)" }
    $events = @(Get-ChildItem -LiteralPath (Join-Path $outputDir "_logs") -Filter "events-*.jsonl" -File)
    $stallEvents = @($events | ForEach-Object { Get-Content -LiteralPath $_.FullName } | Where-Object { $_ -match '"ffmpeg-stalled"' })
    $checks++
    if ($stallEvents.Count -lt 1) { throw "事件日志缺少 ffmpeg-stalled 记录" }
    $leftover = @(Get-Process -Name ffmpeg -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $stubExe })
    $checks++
    if ($leftover.Count -gt 0) {
        $leftover | Stop-Process -Force
        throw "挂起桩进程未被看门狗终止（残留 $($leftover.Count) 个）"
    }
    $partials = @(Get-ChildItem -LiteralPath $outputDir -Filter "*.partial.mp4" -Recurse -File -ErrorAction SilentlyContinue)
    $checks++
    if ($partials.Count -gt 0) { throw "失败后残留 partial 临时文件" }

    $testSucceeded = $true
    Write-Host "挂起看门狗回归测试通过：阈值校验、超时终止、FAILED 记录、事件与进程清理均符合预期（看门狗实际耗时 $([math]::Round($watch.Elapsed.TotalSeconds,1)) 秒）。"
}
finally {
    $env:PATH = $savedPath
    if ($testSucceeded -and -not $KeepWorkDirectory) {
        Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
    } elseif (-not $testSucceeded) {
        Write-Warning "测试未通过，保留现场：$WorkDirectory"
    }
}

Write-Host ("断言数：{0}" -f $checks)
