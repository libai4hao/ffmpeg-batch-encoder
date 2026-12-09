#Requires -Version 7.0
# TEST-COUNT: 10
# Decode-verify timeout regression: builds a stub "ffmpeg.exe" that forwards every call to the real
# FFmpeg except the "-f null" full-decode pass, which hangs forever. The batch must kill it after
# -VerifyTimeoutSeconds, mark the file FAILED, keep the output unpublished and leave no partial
# file or stray process behind. Requires the .NET SDK to build the stub; skips with a warning when
# only the runtime is installed.

[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-verify-timeout-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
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
    Write-Warning "未安装 dotnet SDK，跳过解码验证超时测试（其余回归不受影响）。"
    exit 0
}
$sdks = @(& dotnet --list-sdks 2>$null)
if ($sdks.Count -eq 0) {
    Write-Warning "dotnet 仅有运行时、没有 SDK，跳过解码验证超时测试。"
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
    Write-Host "[1/4] 生成 1 秒真实样片（ffprobe 走真实 FFmpeg）……"
    & $ffmpeg -hide_banner -y -f lavfi -i "testsrc2=size=640x360:rate=5" -t 1 -an -c:v libx264 -preset ultrafast -pix_fmt yuv420p (Join-Path $sourceDir "verify-timeout-fixture.mp4") 2>$null
    $checks++
    if ($LASTEXITCODE -ne 0) { throw "生成样片失败" }

    Write-Host "[2/4] 编译转发桩 ffmpeg.exe：正常调用转给真实 FFmpeg，-f null 全解码永久挂起（$tfm）……"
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
    Set-Content -LiteralPath (Join-Path $stubDir "Program.cs") -Encoding UTF8 -Value @'
using System;
using System.Diagnostics;
using System.Threading;
class Program {
    static int Main(string[] args) {
        string real = Environment.GetEnvironmentVariable("REAL_FFMPEG");
        if (string.IsNullOrEmpty(real)) { Console.Error.WriteLine("REAL_FFMPEG 未设置"); return 9; }
        bool nullSink = false;
        for (int i = 0; i < args.Length - 1; i++) {
            if (args[i] == "-f" && args[i + 1] == "null") { nullSink = true; }
        }
        if (nullSink) {
            Console.Error.WriteLine("stub: hanging in full-decode verification");
            Console.Error.Flush();
            Thread.Sleep(Timeout.Infinite);
            return 0;
        }
        var psi = new ProcessStartInfo(real);
        psi.UseShellExecute = false;
        psi.RedirectStandardOutput = true;
        psi.RedirectStandardError = true;
        foreach (var a in args) { psi.ArgumentList.Add(a); }
        using (var p = Process.Start(psi)) {
            p.OutputDataReceived += (s, e) => { if (e.Data != null) { Console.Out.WriteLine(e.Data); } };
            p.ErrorDataReceived += (s, e) => { if (e.Data != null) { Console.Error.WriteLine(e.Data); } };
            p.BeginOutputReadLine();
            p.BeginErrorReadLine();
            p.WaitForExit();
            return p.ExitCode;
        }
    }
}
'@
    & dotnet build (Join-Path $stubDir "ffmpeg.csproj") -c Release -o $shimDir --nologo -v q 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "编译转发桩失败（dotnet build 退出码 $LASTEXITCODE）" }
    $stubExe = Join-Path $shimDir "ffmpeg.exe"
    if (-not (Test-Path -LiteralPath $stubExe)) { throw "未生成桩可执行文件：$stubExe" }

    Write-Host "[3/4] 解码验证超时：桩在全解码阶段挂起，应在约 5 秒后被终止并记 FAILED……"
    $env:REAL_FFMPEG = $ffmpeg
    $env:PATH = $shimDir + [IO.Path]::PathSeparator + $savedPath
    $global:FFmpegBatchExitCode = 0
    $watch = [Diagnostics.Stopwatch]::StartNew()
    & $compress -InputPath $sourceDir -OutputPath $outputDir -LogDirectory (Join-Path $outputDir '_logs') -NoProgress -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -VerifyTimeoutSeconds 5 -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0
    $watch.Stop()
    $env:PATH = $savedPath
    $checks++
    if ($global:FFmpegBatchExitCode -ne 1) { throw "解码验证超时批次应返回退出码 1，实际 $global:FFmpegBatchExitCode" }
    $checks++
    if ($watch.Elapsed.TotalSeconds -gt 60) { throw "解码验证超时耗时 $([math]::Round($watch.Elapsed.TotalSeconds,1)) 秒，远超 5 秒阈值" }

    Write-Host "[4/4] 校验 CSV/事件/未提交与进程清理……"
    $reports = @(Get-ChildItem -LiteralPath (Join-Path $outputDir "_logs") -Filter "report-*.csv" -File)
    if ($reports.Count -lt 1) { throw "未生成 CSV 报告" }
    $rows = @(Import-Csv -LiteralPath $reports[-1].FullName)
    $row = @($rows | Where-Object { $_.Source -like "*verify-timeout-fixture.mp4" })
    $checks++
    if ($row.Count -ne 1) { throw "CSV 中应有 1 条样片记录" }
    $checks++
    if ($row[0].Status -ne "FAILED") { throw "解码验证超时的文件状态应为 FAILED，实际 $($row[0].Status)" }
    $checks++
    if ($row[0].Error -notmatch "解码检查超时") { throw "失败原因应包含解码超时说明，实际：$($row[0].Error)" }
    $events = @(Get-ChildItem -LiteralPath (Join-Path $outputDir "_logs") -Filter "events-*.jsonl" -File)
    $timeoutEvents = @($events | ForEach-Object { Get-Content -LiteralPath $_.FullName } | Where-Object { $_ -match '"decode-verify-timeout"' })
    $checks++
    if ($timeoutEvents.Count -lt 1) { throw "事件日志缺少 decode-verify-timeout 记录" }
    $published = @(Get-ChildItem -LiteralPath $outputDir -Filter "*.mp4" -File -ErrorAction SilentlyContinue)
    $checks++
    if ($published.Count -gt 0) { throw "解码验证超时后不应发布输出，实际存在 $($published.Count) 个 mp4" }
    $partials = @(Get-ChildItem -LiteralPath $outputDir -Filter "*.partial.mp4" -Recurse -File -ErrorAction SilentlyContinue)
    $checks++
    if ($partials.Count -gt 0) { throw "失败后残留 partial 临时文件" }
    $leftover = @(Get-Process -Name ffmpeg -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $stubExe })
    $checks++
    if ($leftover.Count -gt 0) {
        $leftover | Stop-Process -Force
        throw "挂起的验证桩进程未被终止（残留 $($leftover.Count) 个）"
    }

    $testSucceeded = $true
    Write-Host "解码验证超时回归测试通过：约 $([math]::Round($watch.Elapsed.TotalSeconds,1)) 秒后终止、FAILED 记录、超时事件、输出未提交、无残留进程。"
}
finally {
    $env:PATH = $savedPath
    Remove-Item Env:\REAL_FFMPEG -ErrorAction SilentlyContinue
    if ($testSucceeded -and -not $KeepWorkDirectory) {
        Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
    } elseif (-not $testSucceeded) {
        Write-Warning "测试未通过，保留现场：$WorkDirectory"
    }
}

Write-Host ("断言数：{0}" -f $checks)
