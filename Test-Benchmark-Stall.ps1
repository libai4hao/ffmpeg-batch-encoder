#Requires -Version 7.0
# TEST-COUNT: 9
# Benchmark stall-watchdog regression: builds a stub "ffmpeg.exe" that answers -version and then
# prints one progress block and hangs forever, puts it first on PATH, and verifies that
# Benchmark-Profile.ps1 stops waiting after -StallTimeoutSeconds (instead of blocking ReadLine()
# forever), records a benchmark-stalled event, deletes the half-written sample and leaves no child
# process behind. Requires the .NET SDK to build the stub; skips with a warning otherwise.

[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-benchmark-stall-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
    [switch]$KeepWorkDirectory
)

Set-StrictMode -Version Latest
$checks = 0
$ErrorActionPreference = "Stop"
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$benchmark = Join-Path $PSScriptRoot "Benchmark-Profile.ps1"
$checks++
if (-not (Test-Path -LiteralPath $benchmark -PathType Leaf)) { throw "找不到基准脚本：$benchmark" }

$dotnet = (Get-Command dotnet -ErrorAction SilentlyContinue)
if (-not $dotnet) {
    Write-Warning "未安装 dotnet SDK，跳过 Benchmark 挂起看门狗测试（其余回归不受影响）。"
    exit 0
}
$sdks = @(& dotnet --list-sdks 2>$null)
if ($sdks.Count -eq 0) {
    Write-Warning "dotnet 仅有运行时、没有 SDK，跳过 Benchmark 挂起看门狗测试。"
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
$benchDir = Join-Path $WorkDirectory "bench"
$stubDir = Join-Path $WorkDirectory "stub"
$shimDir = Join-Path $WorkDirectory "shim"
New-Item -ItemType Directory -Force -Path $sourceDir,$benchDir,$stubDir,$shimDir | Out-Null
$testSucceeded = $false
$savedPath = $env:PATH

try {
    Write-Host "[1/5] 生成 3 秒真实样片（ffprobe 走真实 FFmpeg）……"
    & $ffmpeg -hide_banner -y -f lavfi -i "testsrc2=size=320x240:rate=5" -t 3 -an -c:v libx264 -preset ultrafast -pix_fmt yuv420p (Join-Path $sourceDir "bench-stall-fixture.mp4") 2>$null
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
            if (a == "-version") { Console.WriteLine("ffmpeg version bench-stall-stub 1.0"); return 0; }
        }
        Console.WriteLine("frame=1");
        Console.WriteLine("out_time_us=200000");
        Console.WriteLine("fps=5");
        Console.WriteLine("speed=1.0x");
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
        & $benchmark -InputFile (Join-Path $sourceDir "bench-stall-fixture.mp4") -OutputDirectory $benchDir -StallTimeoutSeconds 2 -ProgressRefreshSeconds 1 | Out-Null
    } catch {
        if ($_.Exception.Message -match "3 倍") { $validationRejected = $true }
    }
    $checks++
    if (-not $validationRejected) { throw "Benchmark 的 StallTimeoutSeconds < 3x ProgressRefreshSeconds 未被拒绝" }

    Write-Host "[4/5] 挂起看门狗：桩输出一行进度后永久挂起，应在约 3 秒后终止并抛出……"
    $env:PATH = $shimDir + [IO.Path]::PathSeparator + $savedPath
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $stalled = $false
    try {
        & $benchmark -InputFile (Join-Path $sourceDir "bench-stall-fixture.mp4") -OutputDirectory $benchDir -Profile live -SampleSeconds 2 -Start "00:00:00" -NoProgress -StallTimeoutSeconds 3 | Out-Null
    } catch {
        $checks++
        if ($_.Exception.Message -match "疑似挂起") { $stalled = $true } else { throw }
    }
    $watch.Stop()
    $env:PATH = $savedPath
    $checks++
    if (-not $stalled) { throw "Benchmark 未在挂起时报错退出（看门狗未生效）" }
    $checks++
    if ($watch.Elapsed.TotalSeconds -gt 60) { throw "Benchmark 看门狗耗时 $([math]::Round($watch.Elapsed.TotalSeconds,1)) 秒，远超 3 秒阈值" }

    Write-Host "[5/5] 校验事件/半成品清理/进程清理……"
    $eventFiles = @(Get-ChildItem -LiteralPath $benchDir -Filter "benchmark-events-*.jsonl" -File)
    if ($eventFiles.Count -lt 1) { throw "未生成基准事件文件" }
    $stallEvents = @($eventFiles | ForEach-Object { Get-Content -LiteralPath $_.FullName } | Where-Object { $_ -match '"benchmark-stalled"' })
    $checks++
    if ($stallEvents.Count -lt 1) { throw "事件日志缺少 benchmark-stalled 记录" }
    $leftoverSamples = @(Get-ChildItem -LiteralPath $benchDir -Filter "bench-*.mp4" -File -ErrorAction SilentlyContinue)
    $checks++
    if ($leftoverSamples.Count -gt 0) { throw "挂起终止后残留基准样片 $($leftoverSamples.Count) 个" }
    $leftover = @(Get-Process -Name ffmpeg -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $stubExe })
    $checks++
    if ($leftover.Count -gt 0) {
        $leftover | Stop-Process -Force
        throw "挂起的基准进程未被终止（残留 $($leftover.Count) 个）"
    }

    $testSucceeded = $true
    Write-Host "Benchmark 挂起看门狗回归测试通过：阈值校验、约 $([math]::Round($watch.Elapsed.TotalSeconds,1)) 秒终止、benchmark-stalled 事件、样片与进程清理均符合预期。"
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
