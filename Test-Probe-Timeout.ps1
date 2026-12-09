#Requires -Version 7.0
# TEST-COUNT: 12
# ffprobe timeout regression: builds a stub "ffprobe.exe" that never answers (the signature of a
# dying disk, a spun-down USB drive or a dropped network share), puts it first on PATH and verifies
# that Compress-Video.ps1 kills it after -ProbeTimeoutSeconds, records FAILED rows with a
# probe-timeout event, and keeps going through the rest of the batch. Requires the .NET SDK to
# build the stub; skips with a warning when only the runtime is installed.

[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-probe-timeout-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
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
    Write-Warning "未安装 dotnet SDK，跳过 ffprobe 探测超时测试（其余回归不受影响）。"
    exit 0
}
$sdks = @(& dotnet --list-sdks 2>$null)
if ($sdks.Count -eq 0) {
    Write-Warning "dotnet 仅有运行时、没有 SDK，跳过 ffprobe 探测超时测试。"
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
    Write-Host "[1/4] 生成两个 1 秒真实样片（用真实 FFmpeg，桩只替换 ffprobe）……"
    foreach ($fixtureName in @("probe-stuck-a.mp4","probe-stuck-b.mp4")) {
        & $ffmpeg -hide_banner -y -f lavfi -i "testsrc2=size=320x240:rate=5" -t 1 -an -c:v libx264 -preset ultrafast -pix_fmt yuv420p (Join-Path $sourceDir $fixtureName) 2>$null
        $checks++
        if ($LASTEXITCODE -ne 0) { throw "生成样片失败：$fixtureName" }
    }

    Write-Host "[2/4] 编译挂起桩 ffprobe.exe：任何调用都不输出、不退出（$tfm）……"
    Set-Content -LiteralPath (Join-Path $stubDir "ffprobe.csproj") -Encoding UTF8 -Value @"
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>$tfm</TargetFramework>
    <AssemblyName>ffprobe</AssemblyName>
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
        // A wedged drive never answers: no stdout, no stderr, no exit.
        Thread.Sleep(Timeout.Infinite);
        return 0;
    }
}
"@
    & dotnet build (Join-Path $stubDir "ffprobe.csproj") -c Release -o $shimDir --nologo -v q 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "编译探测桩失败（dotnet build 退出码 $LASTEXITCODE）" }
    $stubExe = Join-Path $shimDir "ffprobe.exe"
    if (-not (Test-Path -LiteralPath $stubExe)) { throw "未生成桩可执行文件：$stubExe" }

    Write-Host "[3/4] 探测超时：两个文件各应在约 3 秒后失败，批次不中断……"
    $env:PATH = $shimDir + [IO.Path]::PathSeparator + $savedPath
    $global:FFmpegBatchExitCode = 0
    $watch = [Diagnostics.Stopwatch]::StartNew()
    & $compress -InputPath $sourceDir -OutputPath $outputDir -LogDirectory (Join-Path $outputDir '_logs') -NoProgress -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -ProbeTimeoutSeconds 3 -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0
    $watch.Stop()
    $env:PATH = $savedPath
    $checks++
    if ($global:FFmpegBatchExitCode -ne 1) { throw "全部文件探测失败时批次应返回退出码 1，实际 $global:FFmpegBatchExitCode" }
    # Two files x 3 s; anything near the stall default (600 s) would mean the timeout was ignored.
    $checks++
    if ($watch.Elapsed.TotalSeconds -gt 90) { throw "探测超时耗时 $([math]::Round($watch.Elapsed.TotalSeconds,1)) 秒，远超每文件 3 秒阈值" }

    Write-Host "[4/4] 校验 CSV/事件/无输出残留/进程清理……"
    $reports = @(Get-ChildItem -LiteralPath (Join-Path $outputDir "_logs") -Filter "report-*.csv" -File)
    if ($reports.Count -lt 1) { throw "未生成 CSV 报告" }
    $rows = @(Import-Csv -LiteralPath $reports[-1].FullName)
    $checks++
    if ($rows.Count -ne 2) { throw "探测失败后批次应继续处理其余文件，CSV 应为 2 行，实际 $($rows.Count)" }
    foreach ($row in $rows) {
        $checks++
        if ($row.Status -ne "FAILED") { throw "探测超时的文件状态应为 FAILED，实际 $($row.Status)（$($row.Source)）" }
        $checks++
        if ($row.Error -notmatch "探测超时") { throw "失败原因应包含探测超时说明，实际：$($row.Error)" }
    }
    $events = @(Get-ChildItem -LiteralPath (Join-Path $outputDir "_logs") -Filter "events-*.jsonl" -File)
    $timeoutEvents = @($events | ForEach-Object { Get-Content -LiteralPath $_.FullName } | Where-Object { $_ -match '"probe-timeout"' })
    $checks++
    if ($timeoutEvents.Count -lt 2) { throw "事件日志应记录每个文件的 probe-timeout，实际 $($timeoutEvents.Count) 条" }
    $published = @(Get-ChildItem -LiteralPath $outputDir -Filter "*.mp4" -File -ErrorAction SilentlyContinue)
    $checks++
    if ($published.Count -gt 0) { throw "探测失败不应产生输出，实际存在 $($published.Count) 个 mp4" }
    $leftover = @(Get-Process -Name ffprobe -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $stubExe })
    $checks++
    if ($leftover.Count -gt 0) {
        $leftover | Stop-Process -Force
        throw "挂起的 ffprobe 进程未被终止（残留 $($leftover.Count) 个）"
    }

    $testSucceeded = $true
    Write-Host "ffprobe 探测超时回归测试通过：约 $([math]::Round($watch.Elapsed.TotalSeconds,1)) 秒内两个文件均记 FAILED、事件 probe-timeout、无输出、无残留进程。"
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
