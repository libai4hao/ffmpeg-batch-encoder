#Requires -Version 7.0
# TEST-COUNT: 11
<#
.SYNOPSIS
    编码前源哈希必须与编码并行，且提前收口时要能被取消。

.DESCRIPTION
    源文件的全量 SHA-256 要把整个文件读一遍（4 GB 约 3 秒，机械盘上的 40 GB 归档要几分钟），
    而它是写清单与续跑判定要的指纹，必须在编码前开始。串行做等于让 GPU 在这段时间里空转。

    本测试把一个 1 秒样片用稀疏扩展撑到 4 GB（ffprobe 仍能解析，哈希耗时约 3 秒），
    起一个"一启动就写哨兵然后永久挂起"的 ffmpeg 桩，再从外部观察：
    哨兵出现之后，源文件是否仍被引擎占用——占用即说明哈希和编码在同时进行。

    V3.29.146 追加两组断言：
    - 直测仓库里编译的 `FbeNative.Hash`：同步重载结果不变；8 GB 稀疏文件上 Cancel 后
      5 秒内落定且终态为 Canceled（取消真的把读盘停下来了，而不是等它读完）；
    - 失败收口集成：桩一启动就 exit 1，引擎失败收尾必须记 `source-hash-cancel-requested`、
      不出现 `source-hash-abandoned`（后者说明还在走"等 5 秒就放弃"的旧路径），退出码仍为 1。

    需要 dotnet SDK 编译桩；只有运行时时跳过。

.PARAMETER WorkDirectory
    临时工作目录，必须为空或不存在。

.PARAMETER KeepWorkDirectory
    保留临时工作目录，便于手工排查。

.EXAMPLE
    pwsh -NoProfile -File .\Test-Source-Hash-Background.ps1
#>
[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-hashbg-test-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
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
    Write-Warning "未安装 dotnet SDK，跳过编码前哈希后台化测试（其余回归不受影响）。"
    exit 0
}
$sdks = @(& dotnet --list-sdks 2>$null)
if ($sdks.Count -eq 0) {
    Write-Warning "dotnet 仅有运行时、没有 SDK，跳过编码前哈希后台化测试。"
    exit 0
}
# V3.29.123（P0-01）：目标框架跟随项目声明（net10.0），不看已装运行时最高主版本。
. (Join-Path $PSScriptRoot "TestKit.DotnetStub.ps1")
$tfm = Resolve-FbeStubTargetFramework -RepoRoot $PSScriptRoot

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

$sourcePath = Join-Path $sourceDir "hashbg-fixture.mp4"
$sentinel = Join-Path $WorkDirectory "stub-started.txt"
$childOut = Join-Path $WorkDirectory "child-stdout.txt"
$childErr = Join-Path $WorkDirectory "child-stderr.txt"
$testSucceeded = $false
$savedPath = $env:PATH
$stubExe = Join-Path $shimDir "ffmpeg.exe"

try {
    Write-Host "[1/6] 生成 1 秒样片并稀疏扩展到 4 GB（ffprobe 仍可解析，哈希约 3 秒）……"
    & $ffmpeg -hide_banner -y -f lavfi -i "testsrc2=size=320x240:rate=5" -t 1 -an -c:v libx264 -preset ultrafast -pix_fmt yuv420p $sourcePath 2>$null
    $checks++
    if ($LASTEXITCODE -ne 0) { throw "生成样片失败" }
    $grow = [IO.File]::Open($sourcePath, [IO.FileMode]::Open, [IO.FileAccess]::Write)
    try { $grow.SetLength(4GB) } finally { $grow.Dispose() }

    Write-Host "[2/6] 编译『一启动就写哨兵然后挂起』的 ffmpeg 桩（$tfm）……"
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
using System.Linq;
using System.Threading;
class Program {
    static int Main(string[] args) {
        if (args.Contains("-version")) { Console.WriteLine("ffmpeg version hashbg-stub 1.0"); return 0; }
        // 只有真正的编码调用带 -progress；探测/封面之类的短调用直接放行。
        if (!args.Contains("-progress")) return 0;
        var sentinel = Environment.GetEnvironmentVariable("FBE_STUB_SENTINEL");
        if (!string.IsNullOrEmpty(sentinel)) File.WriteAllText(sentinel, "started");
        // V3.29.146：失败收口用例让桩直接模拟编码器报错退出。
        if (Environment.GetEnvironmentVariable("FBE_STUB_MODE") == "fail") {
            Console.Error.WriteLine("hashbg-stub: simulated encoder failure");
            return 1;
        }
        Thread.Sleep(Timeout.Infinite);
        return 0;
    }
}
"@
    & dotnet build (Join-Path $stubDir "ffmpeg.csproj") -c Release -o $shimDir --nologo -v q 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "编译桩失败（dotnet build 退出码 $LASTEXITCODE）" }
    if (-not (Test-Path -LiteralPath $stubExe)) { throw "未生成桩可执行文件：$stubExe" }

    Write-Host "[3/6] 起引擎子进程，等桩启动后观察源文件是否仍被引擎占用……"
    # 基线：引擎起跑之前源文件必须没人占用，否则后面"被占用"证明不了是引擎的哈希任务在读它。
    try {
        $baseline = [IO.File]::Open($sourcePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
        $baseline.Dispose()
    } catch [System.IO.IOException] {
        throw "测试前提不成立：源文件在引擎启动前已被其他进程占用（$($_.Exception.Message)）"
    }
    $env:PATH = $shimDir + [IO.Path]::PathSeparator + $savedPath
    $env:FBE_STUB_SENTINEL = $sentinel
    $child = $null
    $started = $false
    $startErrors = @()
    foreach ($attempt in 1..2) {
        if ($attempt -gt 1) {
            if ($null -ne $child -and -not $child.HasExited) { & taskkill /PID $child.Id /T /F 2>&1 | Out-Null }
            Remove-Item -LiteralPath $sentinel,$childOut,$childErr -Force -ErrorAction SilentlyContinue
        }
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
        $deadline = (Get-Date).AddSeconds(120)
        while ((Get-Date) -lt $deadline) {
            if (Test-Path -LiteralPath $sentinel) { $started = $true; break }
            if ($child.HasExited) { break }
            Start-Sleep -Milliseconds 200
        }
        if ($started) { break }
        $exitText = if ($child.HasExited) { "已退出（退出码 $($child.ExitCode)）" } else { "120 秒内未启动桩（仍在运行）" }
        $errTail = if (Test-Path -LiteralPath $childErr) { (Get-Content -LiteralPath $childErr -Tail 8) -join " | " } else { "(无 stderr)" }
        $outTail = if (Test-Path -LiteralPath $childOut) { (Get-Content -LiteralPath $childOut -Tail 4) -join " | " } else { "(无 stdout)" }
        $startErrors += "第 $attempt 次：$exitText；stderr=$errTail；stdout 末尾=$outTail"
    }
    $checks++
    if (-not $started) {
        throw "桩 ffmpeg 没有启动到编码那一步（已尝试 2 次）：`n$($startErrors -join "`n")"
    }
    # 哨兵之后源文件仍被占用 = 哈希还在跑 = 哈希与编码并行。
    $lockedByEngine = $false
    $observed = ""
    $probeDeadline = (Get-Date).AddSeconds(20)
    while ((Get-Date) -lt $probeDeadline -and -not $lockedByEngine) {
        try {
            $handle = [IO.File]::Open($sourcePath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
            $handle.Dispose()
        } catch [System.IO.IOException] {
            # 只有共享冲突（ERROR_SHARING_VIOLATION = 0x20）才算"有人占着"；路径没了、磁盘错误之类的
            # IOException 不能拿来当"哈希在跑"的证据。引擎已经退出时占用也不是它的。
            $checks++
            if (($_.Exception.HResult -band 0xFFFF) -ne 0x20) { throw "探测源文件占用时出现非共享冲突的 IO 异常：$($_.Exception.Message)" }
            if ($child.HasExited) { break }
            $lockedByEngine = $true
            $observed = $_.Exception.Message
        }
        if (-not $lockedByEngine) { Start-Sleep -Milliseconds 100 }
    }

    Write-Host "[4/6] 强杀进程树并断言……"
    & taskkill /PID $child.Id /T /F 2>&1 | Out-Null
    Start-Sleep -Seconds 1

    $checks++
    if (-not $lockedByEngine) {
        throw "ffmpeg 启动后源文件始终没有被引擎占用：编码前哈希是串行做完才起 ffmpeg 的，GPU 在哈希期间空转"
    }

    Write-Host "[5/6] 直测仓库里编译的 FbeNative.Hash：Cancel 能把进行中的哈希停下来……"
    $fingerprintPath = Join-Path $PSScriptRoot "lib\video\VideoFingerprint.ps1"
    $fingerprintText = Get-Content -LiteralPath $fingerprintPath -Raw
    $csharpMatch = [regex]::Match($fingerprintText, "Add-Type -TypeDefinition @'\r?\n(.*?)\r?\n'@", [System.Text.RegularExpressions.RegexOptions]::Singleline)
    if (-not $csharpMatch.Success) { throw "在 lib\video\VideoFingerprint.ps1 里找不到 FbeNative.Hash 的 C# 源" }
    Add-Type -TypeDefinition $csharpMatch.Groups[1].Value

    # 重载改造不能改变同步口径：同步 Sha256File 仍要给出与 Get-FileHash 相同的值。
    $smallPath = Join-Path $WorkDirectory "small-hash.bin"
    [IO.File]::WriteAllBytes($smallPath, [Text.Encoding]::UTF8.GetBytes("fbe-source-hash-cancel"))
    $expectedSmall = (Get-FileHash -LiteralPath $smallPath -Algorithm SHA256).Hash
    $actualSmall = [FbeNative.Hash]::Sha256File($smallPath)
    $checks++
    if ($actualSmall -ne $expectedSmall) { throw "Sha256File 同步重载结果不对：$actualSmall ≠ $expectedSmall" }

    $cancelFixture = Join-Path $WorkDirectory "cancel-fixture.bin"
    $growCancel = [IO.File]::Open($cancelFixture, [IO.FileMode]::Create, [IO.FileAccess]::Write)
    try { $growCancel.SetLength(8GB) } finally { $growCancel.Dispose() }
    $hashTask = [FbeNative.Hash]::Sha256FileAsync($cancelFixture)
    Start-Sleep -Milliseconds 150
    $checks++
    if ($hashTask.IsCompleted) { throw "8 GB 稀疏文件 150 ms 就哈希完了，取消用例的前提不成立" }
    [FbeNative.Hash]::Cancel($hashTask)
    $hashSettled = $false
    try { $hashSettled = $hashTask.Wait(5000) } catch [System.AggregateException] { $hashSettled = $true }
    $checks++
    if (-not $hashSettled) { throw "Cancel 之后 5 秒内后台哈希仍未落定" }
    $checks++
    if (-not $hashTask.IsCanceled) { throw "Cancel 之后任务不是 Canceled 终态：$($hashTask.Status)" }

    Write-Host "[6/6] 编码失败收口：后台哈希应被取消，而不是等 5 秒后就地放弃……"
    $failOutDir = Join-Path $WorkDirectory "fail-output"
    $failLogDir = Join-Path $WorkDirectory "fail-logs"
    $failSentinel = Join-Path $WorkDirectory "stub-failed.txt"
    $failOut = Join-Path $WorkDirectory "fail-stdout.txt"
    $failErr = Join-Path $WorkDirectory "fail-stderr.txt"
    New-Item -ItemType Directory -Force -Path $failOutDir,$failLogDir | Out-Null
    $env:FBE_STUB_SENTINEL = $failSentinel
    $env:FBE_STUB_MODE = "fail"
    $failChild = Start-Process -FilePath $pwsh -PassThru -RedirectStandardOutput $failOut -RedirectStandardError $failErr -ArgumentList @(
        "-NoProfile", "-NonInteractive", "-File", ('"{0}"' -f $compress),
        "-InputPath", ('"{0}"' -f $sourceDir),
        "-OutputPath", ('"{0}"' -f $failOutDir),
        "-LogDirectory", ('"{0}"' -f $failLogDir),
        "-NoProgress", "-Preset", "ultrafast",
        "-X265Pools", "2", "-X265FrameThreads", "1",
        "-StallTimeoutSeconds", "0",
        "-InterlaceProbeSeconds", "0",
        "-Thumbnail", "none",
        "-Encoder", "x265", "-MinGainPercent", "0", "-EstimateSampleSeconds", "0",
        "-ExitWithCode"
    )
    $failDeadline = (Get-Date).AddSeconds(120)
    while ((Get-Date) -lt $failDeadline -and -not $failChild.HasExited) { Start-Sleep -Milliseconds 200 }
    if (-not $failChild.HasExited) {
        & taskkill /PID $failChild.Id /T /F 2>&1 | Out-Null
        throw "失败收口子进程 120 秒内没有退出"
    }
    $failExit = $failChild.ExitCode
    $failLogText = (@(Get-ChildItem -LiteralPath $failLogDir -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join "`n")
    $checks++
    if ($failExit -ne 1) { throw "编码失败的批次退出码应为 1，实际 $failExit（日志：$failLogText）" }
    $checks++
    if ($failLogText -notmatch 'source-hash-cancel-requested') { throw "编码失败收口时没有取消后台源哈希（缺 source-hash-cancel-requested）：$failLogText" }
    $checks++
    if ($failLogText -match 'source-hash-abandoned') { throw "后台源哈希没有被及时取消，走到了 source-hash-abandoned 兜底" }

    $testSucceeded = $true
    Write-Host "编码前哈希后台化回归通过：ffmpeg 启动后引擎仍在读源文件算 SHA-256（占用证据：$observed）；取消与失败收口断言通过。"
}
finally {
    $env:PATH = $savedPath
    Remove-Item Env:FBE_STUB_SENTINEL -ErrorAction SilentlyContinue
    Remove-Item Env:FBE_STUB_MODE -ErrorAction SilentlyContinue
    $leftover = @(Get-Process -Name ffmpeg -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $stubExe })
    if ($leftover.Count -gt 0) { $leftover | Stop-Process -Force -ErrorAction SilentlyContinue }
    if ($testSucceeded -and -not $KeepWorkDirectory) {
        Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
    } elseif (-not $testSucceeded) {
        Write-Warning "测试未通过，保留现场：$WorkDirectory"
    }
}

Write-Host ("断言数：{0}" -f $checks)
