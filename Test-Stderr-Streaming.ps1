#Requires -Version 7.0
# TEST-COUNT: 4
<#
.SYNOPSIS
    ffmpeg stderr 流式落盘回归：引擎进程被强杀时，当前文件已经产生的 stderr 必须已经在磁盘上。

.DESCRIPTION
    引擎用 -progress pipe:1 把进度走 stdout，stderr 只剩告警与错误——恰恰是出问题时才要看的东西。
    如果 stderr 整段留在内存里、等进程结束才写文件，那么 F8 连按两次强杀 pwsh 树、或者掉电，
    当前文件最关键的诊断线索就没了。

    本测试用桩 ffmpeg 立刻往 stderr 写一行标记，然后永久挂起；等它确实写过 stderr 之后
    从外部强杀整个 pwsh 进程树，再断言 ffmpeg 日志里已经有那行标记。

    需要 dotnet SDK 编译桩；只有运行时时跳过。

.PARAMETER WorkDirectory
    临时工作目录，必须为空或不存在。

.PARAMETER KeepWorkDirectory
    保留临时工作目录，便于手工排查。

.EXAMPLE
    pwsh -NoProfile -File .\Test-Stderr-Streaming.ps1
#>
[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-stderr-test-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
    [switch]$KeepWorkDirectory
)

Set-StrictMode -Version Latest
$checks = 0
$ErrorActionPreference = "Stop"
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$pwsh = (Get-Command pwsh -ErrorAction Stop).Source
$compress = Join-Path $PSScriptRoot "Compress-Video.ps1"
if (-not (Test-Path -LiteralPath $compress -PathType Leaf)) { throw "找不到主程序：$compress" }

$dotnet = (Get-Command dotnet -ErrorAction SilentlyContinue)
if (-not $dotnet) {
    Write-Warning "未安装 dotnet SDK，跳过 stderr 流式落盘测试（其余回归不受影响）。"
    exit 0
}
$sdks = @(& dotnet --list-sdks 2>$null)
if ($sdks.Count -eq 0) {
    Write-Warning "dotnet 仅有运行时、没有 SDK，跳过 stderr 流式落盘测试。"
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

$marker = 'FBE-STDERR-MARKER-9f3a'
$sentinel = Join-Path $WorkDirectory "stub-reached.txt"
$childOut = Join-Path $WorkDirectory "child-stdout.txt"
$childErr = Join-Path $WorkDirectory "child-stderr.txt"
$testSucceeded = $false
$savedPath = $env:PATH
$stubExe = Join-Path $shimDir "ffmpeg.exe"

try {
    Write-Host "[1/4] 生成 1 秒真实样片（ffprobe 走真实 FFmpeg）……"
    & $ffmpeg -hide_banner -y -f lavfi -i "testsrc2=size=320x240:rate=5" -t 1 -an -c:v libx264 -preset ultrafast -pix_fmt yuv420p (Join-Path $sourceDir "stderr-fixture.mp4") 2>$null
    $checks++
    if ($LASTEXITCODE -ne 0) { throw "生成样片失败" }

    Write-Host "[2/4] 编译写完 stderr 就挂起的桩 ffmpeg.exe（$tfm）……"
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
using System.IO;
using System.Threading;
class Program {
    static int Main(string[] args) {
        foreach (var a in args) {
            if (a == "-version") { Console.WriteLine("ffmpeg version stderr-stub 1.0"); return 0; }
        }
        Console.Error.WriteLine("$marker");
        Console.Error.Flush();
        var sentinel = Environment.GetEnvironmentVariable("FBE_STUB_SENTINEL");
        if (!string.IsNullOrEmpty(sentinel)) File.WriteAllText(sentinel, string.Join(" ", args));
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
    if ($LASTEXITCODE -ne 0) { throw "编译桩失败（dotnet build 退出码 $LASTEXITCODE）" }
    if (-not (Test-Path -LiteralPath $stubExe)) { throw "未生成桩可执行文件：$stubExe" }

    Write-Host "[3/4] 起引擎子进程，等桩写完 stderr 后从外部强杀整棵进程树……"
    $env:PATH = $shimDir + [IO.Path]::PathSeparator + $savedPath
    $env:FBE_STUB_SENTINEL = $sentinel
    $child = Start-Process -FilePath $pwsh -PassThru -RedirectStandardOutput $childOut -RedirectStandardError $childErr -ArgumentList @(
        "-NoProfile", "-NonInteractive", "-File", ('"{0}"' -f $compress),
        "-InputPath", ('"{0}"' -f $sourceDir),
        "-OutputPath", ('"{0}"' -f $outputDir),
        "-LogDirectory", ('"{0}"' -f (Join-Path $outputDir '_logs')),
        "-NoProgress", "-Preset", "ultrafast",
        "-X265Pools", "2", "-X265FrameThreads", "1",
        "-StallTimeoutSeconds", "0",
        "-InterlaceProbeSeconds", "0",
        "-Thumbnail", "none",
        "-Encoder", "x265", "-MinGainPercent", "0", "-EstimateSampleSeconds", "0"
    )

    $reached = $false
    $deadline = (Get-Date).AddSeconds(90)
    while ((Get-Date) -lt $deadline) {
        if (Test-Path -LiteralPath $sentinel) { $reached = $true; break }
        if ($child.HasExited) { break }
        Start-Sleep -Milliseconds 200
    }
    $checks++
    if (-not $reached) {
        $tail = if (Test-Path -LiteralPath $childErr) { (Get-Content -LiteralPath $childErr -Tail 15) -join "`n" } else { "(无 stderr)" }
        throw "桩 ffmpeg 没有跑到写 stderr 那一步（引擎已退出=$($child.HasExited)）。子进程 stderr 尾部：`n$tail"
    }

    # 留一点时间给引擎把管道里的字节读完，再强杀：断言的是"进程没了但日志还在"。
    Start-Sleep -Seconds 2
    & taskkill /PID $child.Id /T /F 2>&1 | Out-Null
    Start-Sleep -Seconds 2

    Write-Host "[4/4] 断言 ffmpeg 日志里已经有那行 stderr 标记……"
    $logs = @(Get-ChildItem -LiteralPath (Join-Path $outputDir "_logs") -Recurse -Filter "*.ffmpeg.log" -File -ErrorAction SilentlyContinue)
    $content = if ($logs.Count -gt 0) { [string](Get-Content -LiteralPath $logs[0].FullName -Raw -ErrorAction SilentlyContinue) } else { "" }
    $checks++
    if ($logs.Count -eq 0) {
        throw "引擎被强杀后磁盘上没有任何 *.ffmpeg.log：stderr 全程留在内存里，进程一没就丢了"
    }
    $checks++
    if ($content -notmatch [regex]::Escape($marker)) {
        throw "ffmpeg 日志里没有 stderr 标记（进程已被强杀，stderr 没有落盘）：$($logs[0].FullName)"
    }

    $testSucceeded = $true
    Write-Host "stderr 流式落盘回归通过：引擎进程被强杀后，ffmpeg 日志仍保留已产生的 stderr（$($logs[0].Name)）。"
}
finally {
    $env:PATH = $savedPath
    Remove-Item Env:FBE_STUB_SENTINEL -ErrorAction SilentlyContinue
    $leftover = @(Get-Process -Name ffmpeg -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $stubExe })
    if ($leftover.Count -gt 0) { $leftover | Stop-Process -Force -ErrorAction SilentlyContinue }
    if ($testSucceeded -and -not $KeepWorkDirectory) {
        Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
    } elseif (-not $testSucceeded) {
        Write-Warning "测试未通过，保留现场：$WorkDirectory"
    }
}

Write-Host ("断言数：{0}" -f $checks)
