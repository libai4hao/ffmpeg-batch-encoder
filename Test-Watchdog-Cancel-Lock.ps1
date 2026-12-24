#Requires -Version 7.0
# TEST-COUNT: 48
<#
.SYNOPSIS
    V3.29.131 复审回归：P0 看门狗按时间片采样 / 校验与预估采样取消即时响应 / 源文件读锁。

.DESCRIPTION
    A. P0：起一个"进度块每 0.9 秒稳定打一次"的 ffmpeg 桩（旧实现 Wait(1000) 每次都提前就绪，
       内层温控/GPU 采样一次都不进），断言 1 秒轮询的温控探针确实被按秒调用；并验证 -Quiet 的
       启动开销探针/预估采样不会武装看门狗。
    B. P1-1：完整解码校验中取消（<8 秒收口、退出码 90、result=cancelled、CSV=ABORTED、无
       decode-verify-failed）；既有产物解码验证中取消；预估采样（-Quiet）挂起时取消也能立刻终止。
    C. P1-3：hash 模式编码期间源文件读锁阻止写入、发布跳过二次哈希事件、结束后释放；源被别的
       程序以写权限占用时读锁拿不到，记录 source-lock-unavailable 并退回既有路径（后台哈希
       同样打不开源 → FAILED，无残留、无二次哈希跳过事件）。

    D. V3.29.132 复审修正：已取消请求下 Invoke-CapturedNative 不再白起进程（取消优先）；预估采样
       在一个点成功后收到取消仍返回 Success=false；解码归因与音频兜底严格解码遇到取消立即短路。

    需要 dotnet SDK 编译桩；只有运行时时跳过。
#>
[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-review131-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
    [switch]$KeepWorkDirectory
)

Set-StrictMode -Version Latest
$checks = 0
$ErrorActionPreference = "Stop"
function Assert-That([bool]$Condition, [string]$Message) {
    $script:checks++
    if (-not $Condition) { throw "断言失败：$Message" }
    Write-Host "PASS $Message"
}
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$pwsh = (Get-Command pwsh -ErrorAction Stop).Source
$compress = Join-Path $PSScriptRoot "Compress-Video.ps1"
if (-not (Test-Path -LiteralPath $compress -PathType Leaf)) { throw "找不到主程序：$compress" }

$dotnet = (Get-Command dotnet -ErrorAction SilentlyContinue)
if (-not $dotnet) {
    Write-Warning "未安装 dotnet SDK，跳过 V3.29.131 复审回归测试。"
    exit 0
}
$sdks = @(& dotnet --list-sdks 2>$null)
if ($sdks.Count -eq 0) {
    Write-Warning "dotnet 仅有运行时、没有 SDK，跳过 V3.29.131 复审回归测试。"
    exit 0
}
. (Join-Path $PSScriptRoot "TestKit.DotnetStub.ps1")
$tfm = Resolve-FbeStubTargetFramework -RepoRoot $PSScriptRoot

if (Test-Path -LiteralPath $WorkDirectory) {
    if (@(Get-ChildItem -LiteralPath $WorkDirectory -Force).Count -gt 0) { throw "测试目录必须为空：$WorkDirectory" }
} else {
    New-Item -ItemType Directory -Force -Path $WorkDirectory | Out-Null
}
$WorkDirectory = (Resolve-Path -LiteralPath $WorkDirectory).Path
$sourceDir = Join-Path $WorkDirectory "source"
$stubDir = Join-Path $WorkDirectory "stub"
$shimDir = Join-Path $WorkDirectory "shim"
New-Item -ItemType Directory -Force -Path $sourceDir, $stubDir, $shimDir | Out-Null
$stubExe = Join-Path $shimDir "ffmpeg.exe"
$savedPath = $env:PATH
$testSucceeded = $false

function Format-PsLiteral($Value) {
    if ($Value -is [bool]) { if ($Value) { return '$true' } else { return '$false' } }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [double]) { return [string]$Value }
    if ($Value -is [array]) { return "@(" + ((@($Value) | ForEach-Object { Format-PsLiteral $_ }) -join ", ") + ")" }
    return "'" + ([string]$Value -replace "'", "''") + "'"
}

function New-EngineParams {
    param([string]$InputPath, [string]$OutputDir, [hashtable]$Extra = @{})
    $p = [ordered]@{
        InputPath = $InputPath; OutputPath = $OutputDir; LogDirectory = (Join-Path $OutputDir "_logs")
        NoProgress = $true; Preset = "ultrafast"; X265Pools = 2; X265FrameThreads = 1
        StallTimeoutSeconds = 0; InterlaceProbeSeconds = 0; Thumbnail = "none"
        Encoder = "x265"; MinGainPercent = 0; EstimateSampleSeconds = 0
        VerifyTimeoutSeconds = 30; ExitWithCode = $true
    }
    foreach ($k in $Extra.Keys) { $p[$k] = $Extra[$k] }
    return $p
}

function Start-Engine {
    # 用生成的启动器在子进程里以哈希表 splat 调用引擎：数组/布尔参数（ThermalProbeArguments 等）
    # 经 pwsh -File 命令行无法原样传数组，启动器写法与测试脚本内直接调用完全一致。
    param([System.Collections.IDictionary]$Params)
    $launcherDir = Join-Path $WorkDirectory "launchers"
    New-Item -ItemType Directory -Force -Path $launcherDir | Out-Null
    $launcher = Join-Path $launcherDir ("run-" + [guid]::NewGuid().ToString("N") + ".ps1")
    $lines = @("`$ErrorActionPreference = 'Stop'", "`$params = @{")
    foreach ($k in $Params.Keys) { $lines += ("    {0} = {1}" -f $k, (Format-PsLiteral $Params[$k])) }
    $lines += "}"
    $lines += ("& '{0}' @params" -f ($compress -replace "'", "''"))
    # 被调脚本里的 `exit N` 只结束该脚本并写入 $LASTEXITCODE，不会直接结束宿主进程；启动器要显式透传。
    $lines += "exit `$LASTEXITCODE"
    Set-Content -LiteralPath $launcher -Value ($lines -join "`r`n") -Encoding utf8BOM
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $pwsh
    foreach ($t in @("-NoProfile", "-NonInteractive", "-File", $launcher)) { $psi.ArgumentList.Add([string]$t) }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::new()
    $p.StartInfo = $psi
    [void]$p.Start()
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    return [pscustomobject]@{ P = $p; Out = $outTask; Err = $errTask }
}

function Wait-EngineExit {
    param($Handle, [int]$TimeoutSeconds, [string]$Label)
    if (-not $Handle.P.WaitForExit($TimeoutSeconds * 1000)) {
        try { & taskkill /PID $Handle.P.Id /T /F 2>&1 | Out-Null } catch { }
        $tail = ""
        try { if ($Handle.Err.Wait(2000)) { $tail = (@($Handle.Err.Result -split "`n") | Select-Object -Last 12) -join "`n" } } catch { }
        throw "$Label 超时（$TimeoutSeconds 秒未退出）。stderr 尾部：`n$tail"
    }
    [void]$Handle.Out.Wait(5000)
    [void]$Handle.Err.Wait(5000)
    return [pscustomobject]@{ ExitCode = $Handle.P.ExitCode; StdOut = $Handle.Out.Result; StdErr = $Handle.Err.Result }
}

function Get-EventLines([string]$LogDir) {
    $files = @(Get-ChildItem -LiteralPath $LogDir -Filter "events-*.jsonl" -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)
    if ($files.Count -eq 0) { return @() }
    return @(Get-Content -LiteralPath $files[-1].FullName | Where-Object { $_.Trim() })
}

function Wait-EventSeen {
    param([string]$LogDir, [string]$Pattern, [int]$TimeoutSeconds)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $files = @(Get-ChildItem -LiteralPath $LogDir -Filter "events-*.jsonl" -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)
        if ($files.Count -gt 0 -and (Select-String -LiteralPath $files[-1].FullName -Pattern $Pattern -Quiet -ErrorAction SilentlyContinue)) { return $true }
        Start-Sleep -Milliseconds 50
    }
    return $false
}

function Wait-FileContains {
    param([string]$Path, [string]$Pattern, [int]$TimeoutSeconds)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if ((Test-Path -LiteralPath $Path) -and (Select-String -LiteralPath $Path -Pattern $Pattern -Quiet -ErrorAction SilentlyContinue)) { return $true }
        Start-Sleep -Milliseconds 50
    }
    return $false
}

function Wait-FileExists([string]$Path, [int]$TimeoutSeconds) {
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        if (Test-Path -LiteralPath $Path) { return $true }
        Start-Sleep -Milliseconds 50
    }
    return $false
}

function Get-OutputRows {
    param([string]$OutputDir, [string]$NameLike)
    $reports = @(Get-ChildItem -LiteralPath (Join-Path $OutputDir "_logs") -Filter "report-*.csv" -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)
    if ($reports.Count -eq 0) { return @() }
    $rows = @(Import-Csv -LiteralPath $reports[-1].FullName)
    return @($rows | Where-Object { $_.Source -like "*$NameLike*" })
}

function Get-Artifacts([string]$OutputDir, [string]$Filter) {
    return @(Get-ChildItem -LiteralPath $OutputDir -Filter $Filter -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.FullName -notlike "*_logs*" })
}

function Clear-StubEnv {
    foreach ($n in @("FBE_STUB_SLOW_PARTIAL", "FBE_STUB_HANG_VERIFY", "FBE_STUB_HANG_ESTIMATE", "FBE_STUB_WAIT_PARTIAL", "FBE_STUB_SENTINEL", "FBE_STUB_RELEASE")) {
        Remove-Item ("Env:" + $n) -ErrorAction SilentlyContinue
    }
}

try {
    Write-Host "[1/7] 生成样片并编译 FFmpeg 桩（$tfm）……"
    $srcFast = Join-Path $sourceDir "fast-2s.mp4"
    & $ffmpeg -hide_banner -y -f lavfi -i "testsrc2=size=320x240:rate=5" -t 2 -an -c:v libx264 -preset ultrafast -pix_fmt yuv420p $srcFast 2>$null
    if ($LASTEXITCODE -ne 0) { throw "生成 2 秒样片失败" }
    $srcLong = Join-Path $sourceDir "long-45s.mp4"
    & $ffmpeg -hide_banner -y -f lavfi -i "testsrc2=size=160x120:rate=5" -t 45 -an -c:v libx264 -preset ultrafast -pix_fmt yuv420p $srcLong 2>$null
    if ($LASTEXITCODE -ne 0) { throw "生成 45 秒样片失败" }
    $srcLock1 = Join-Path $sourceDir "lock-2s.mp4"
    $srcLock2 = Join-Path $sourceDir "lock-fallback-2s.mp4"
    Copy-Item -LiteralPath $srcFast -Destination $srcLock1
    Copy-Item -LiteralPath $srcFast -Destination $srcLock2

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
using System.IO;
using System.Linq;
using System.Threading;

class Program {
    static bool HasFullDecode(string[] args) {
        for (int i = 0; i < args.Length - 1; i++) {
            if (args[i] == "-f" && args[i + 1] == "null") return true;
        }
        return false;
    }

    static int Forward(string real, string[] args) {
        var psi = new ProcessStartInfo(real);
        psi.UseShellExecute = false;
        psi.RedirectStandardOutput = true;
        psi.RedirectStandardError = true;
        foreach (var a in args) psi.ArgumentList.Add(a);
        using (var p = Process.Start(psi)) {
            p.OutputDataReceived += (s, e) => { if (e.Data != null) Console.Out.WriteLine(e.Data); };
            p.ErrorDataReceived += (s, e) => { if (e.Data != null) Console.Error.WriteLine(e.Data); };
            p.BeginOutputReadLine();
            p.BeginErrorReadLine();
            p.WaitForExit();
            return p.ExitCode;
        }
    }

    static int Main(string[] args) {
        string real = Environment.GetEnvironmentVariable("REAL_FFMPEG");
        if (string.IsNullOrEmpty(real)) { Console.Error.WriteLine("REAL_FFMPEG 未设置"); return 9; }
        if (args.Contains("-version")) { Console.WriteLine("ffmpeg version fbe131-stub 1.0"); return 0; }
        bool partial = args.Any(a => a.EndsWith(".partial.mp4", StringComparison.OrdinalIgnoreCase));
        bool estimate = args.Any(a => a.Contains(".estimate."));

        if (Environment.GetEnvironmentVariable("FBE_STUB_HANG_ESTIMATE") == "1" && estimate) {
            string sentinel = Environment.GetEnvironmentVariable("FBE_STUB_SENTINEL");
            if (!string.IsNullOrEmpty(sentinel)) File.WriteAllText(sentinel, "estimate-hanging");
            Console.Error.WriteLine("stub: hanging in estimate sample");
            Console.Error.Flush();
            Thread.Sleep(Timeout.Infinite);
            return 0;
        }
        if (Environment.GetEnvironmentVariable("FBE_STUB_HANG_VERIFY") == "1" && HasFullDecode(args)) {
            Console.Error.WriteLine("stub: hanging in full-decode verification");
            Console.Error.Flush();
            Thread.Sleep(Timeout.Infinite);
            return 0;
        }
        if (partial && Environment.GetEnvironmentVariable("FBE_STUB_WAIT_PARTIAL") == "1") {
            string sentinel = Environment.GetEnvironmentVariable("FBE_STUB_SENTINEL");
            string release = Environment.GetEnvironmentVariable("FBE_STUB_RELEASE");
            if (!string.IsNullOrEmpty(sentinel)) File.WriteAllText(sentinel, "encoding-started");
            var deadline = DateTime.UtcNow.AddSeconds(120);
            while ((string.IsNullOrEmpty(release) || !File.Exists(release)) && DateTime.UtcNow < deadline) {
                Thread.Sleep(50);
            }
            if (string.IsNullOrEmpty(release) || !File.Exists(release)) return 3;
            return Forward(real, args);
        }
        if (partial && Environment.GetEnvironmentVariable("FBE_STUB_SLOW_PARTIAL") == "1") {
            // One progress block every 900 ms (< the 1000 ms old wait slice): the old loop's
            // Wait(1000) returns true on every iteration and its inner watchdog block never runs.
            for (int i = 1; i <= 8; i++) {
                Console.Out.WriteLine("frame=" + (i * 5));
                Console.Out.WriteLine("fps=5.00");
                Console.Out.WriteLine("out_time_us=" + Math.Min(2000000, i * 150000));
                Console.Out.WriteLine("speed=1.0x");
                Console.Out.WriteLine("progress=continue");
                Console.Out.Flush();
                Thread.Sleep(900);
            }
            return Forward(real, args);
        }
        return Forward(real, args);
    }
}
'@
    & dotnet build (Join-Path $stubDir "ffmpeg.csproj") -c Release -o $shimDir --nologo -v q 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "编译 ffmpeg 桩失败（dotnet build 退出码 $LASTEXITCODE）" }
    if (-not (Test-Path -LiteralPath $stubExe)) { throw "未生成桩可执行文件：$stubExe" }

    $sensorStub = Join-Path $WorkDirectory "sensor.ps1"
    @'
param([string]$CounterFile)
$n = 0
if (Test-Path -LiteralPath $CounterFile) { $n = [int](Get-Content -LiteralPath $CounterFile -Raw).Trim() }
$n++
Set-Content -LiteralPath $CounterFile -Value $n -Encoding ascii
'{"cpu_c": 50.0, "hotspot_c": 45.0}'
'@ | Set-Content -LiteralPath $sensorStub -Encoding utf8BOM

    $env:PATH = $shimDir + [IO.Path]::PathSeparator + $savedPath
    $env:REAL_FFMPEG = $ffmpeg

    # ================================================================ A. P0 采样循环
    Write-Host "[2/7] A. 稳定 0.9 秒进度块下，温控看门狗仍应每秒采样；-Quiet 调用不武装看门狗……"
    $outA1 = Join-Path $WorkDirectory "a1-slow-progress"
    $counterA1 = Join-Path $WorkDirectory "a1-probe-count.txt"
    $env:FBE_STUB_SLOW_PARTIAL = "1"
    $paramsA1 = New-EngineParams $srcFast $outA1 @{
        ThermalWatchdog = $true; ThermalMaxC = 100; ThermalWatchdogPollSeconds = 1
        ThermalProbeCommand = $pwsh; ThermalProbeArguments = @("-NoProfile", "-File", $sensorStub, $counterA1)
    }
    $runA1 = Wait-EngineExit (Start-Engine $paramsA1) 120 "A1 慢进度温控"
    Clear-StubEnv
    $probeA1 = if (Test-Path -LiteralPath $counterA1) { [int](Get-Content -LiteralPath $counterA1 -Raw).Trim() } else { 0 }
    $rowsA1 = @(Get-OutputRows $outA1 "fast-2s.mp4")
    $evA1 = @(Get-EventLines (Join-Path $outA1 "_logs"))
    Assert-That ($runA1.ExitCode -eq 0 -and $rowsA1.Count -eq 1 -and $rowsA1[0].Status -eq "SUCCESS") "A1 慢进度样片正常完成（exit=$($runA1.ExitCode) status=$(if ($rowsA1.Count -gt 0) { $rowsA1[0].Status } else { "无行" })）"
    Assert-That ($probeA1 -ge 5) "A1 进度块每 0.9s 一次时温控探针仍被调用 $probeA1 次（>=5；修复前为 0）"
    Assert-That (@($evA1 | Where-Object { $_ -match '"event":"thermal-encode-watchdog-armed"' }).Count -eq 1) "A1 主编码武装温控看门狗恰好 1 次"

    $outA2 = Join-Path $WorkDirectory "a2-quiet-estimate"
    $counterA2 = Join-Path $WorkDirectory "a2-probe-count.txt"
    $paramsA2 = New-EngineParams $srcLong $outA2 @{
        EstimateSampleSeconds = 2; EstimateSamplePoints = 1
        ThermalWatchdog = $true; ThermalMaxC = 100; ThermalWatchdogPollSeconds = 1
        ThermalProbeCommand = $pwsh; ThermalProbeArguments = @("-NoProfile", "-File", $sensorStub, $counterA2)
    }
    $runA2 = Wait-EngineExit (Start-Engine $paramsA2) 180 "A2 预估采样"
    $rowsA2 = @(Get-OutputRows $outA2 "long-45s.mp4")
    $evA2 = @(Get-EventLines (Join-Path $outA2 "_logs"))
    $probeA2 = if (Test-Path -LiteralPath $counterA2) { [int](Get-Content -LiteralPath $counterA2 -Raw).Trim() } else { 0 }
    Assert-That ($runA2.ExitCode -eq 0 -and $rowsA2.Count -eq 1 -and $rowsA2[0].Status -eq "SUCCESS") "A2 带预估采样的批次正常完成（exit=$($runA2.ExitCode)）"
    Assert-That (@($evA2 | Where-Object { $_ -match '"event":"encode-time-estimate"' }).Count -ge 1) "A2 预估采样实际执行过（有 encode-time-estimate 事件）"
    Assert-That (@($evA2 | Where-Object { $_ -match '"event":"thermal-encode-watchdog-armed"' }).Count -eq 1) "A2 探针/采样调用（-Quiet）不武装看门狗，仅主编码武装 1 次"
    Assert-That ($probeA2 -ge 1) "A2 主编码阶段仍有温控采样（$probeA2 次）"

    $encText = Get-Content -LiteralPath (Join-Path $PSScriptRoot "lib\video\VideoEncoder.ps1") -Raw
    Assert-That (($encText -match '\$lineReady\s*=\s*\$readTask\.Wait\(250\)') -and ($encText -notmatch '\$readTask\.Wait\(1000\)')) "A3 读取循环已改为 250ms 时间片（无 Wait(1000)）"
    Assert-That (($encText -match 'if \(-not \$Quiet -and \$ThermalWatchdog\)') -and ($encText -match 'if \(-not \$Quiet -and \(\$GpuUtilObserve -or \$GpuUtilWatchdog\)\)')) "A3 温控与 GPU 看门狗武装均排除 -Quiet 调用"

    # ================================================================ B. 取消响应
    Write-Host "[3/7] B1. 完整解码校验中取消：应 <8 秒收口、退出码 90、CSV=ABORTED 而非 FAILED……"
    $outB1 = Join-Path $WorkDirectory "b1-cancel-verify"
    $qB1 = Join-Path $WorkDirectory "queue-b1"
    New-Item -ItemType Directory -Force -Path $qB1 | Out-Null
    $cancelB1 = Join-Path $qB1 "job.cancel"
    $resultB1 = Join-Path $qB1 "job.result.json"
    $progressB1 = Join-Path $qB1 "job.progress.jsonl"
    $env:FBE_STUB_HANG_VERIFY = "1"
    $hB1 = Start-Engine (New-EngineParams $srcFast $outB1 @{
            QueueJobId = "job-b1"; QueueProgressPath = $progressB1; QueueResultPath = $resultB1; CancelFilePath = $cancelB1
        })
    $seenB1 = Wait-EventSeen (Join-Path $outB1 "_logs") '"event":"decode-verify-start"' 60
    Assert-That $seenB1 "B1 进入完整解码验证阶段（看到 decode-verify-start）"
    $swB1 = [Diagnostics.Stopwatch]::StartNew()
    Set-Content -LiteralPath $cancelB1 -Value "1" -Encoding ascii
    $runB1 = Wait-EngineExit $hB1 20 "B1 校验中取消"
    $swB1.Stop()
    Clear-StubEnv
    $evB1 = @(Get-EventLines (Join-Path $outB1 "_logs"))
    $rowsB1 = @(Get-OutputRows $outB1 "fast-2s.mp4")
    $resB1 = if (Test-Path -LiteralPath $resultB1) { Get-Content -LiteralPath $resultB1 -Raw | ConvertFrom-Json } else { $null }
    Assert-That ($swB1.Elapsed.TotalSeconds -lt 8) "B1 取消后解码验证在 $([math]::Round($swB1.Elapsed.TotalSeconds,1)) 秒内终止（<8 秒）"
    Assert-That ($runB1.ExitCode -eq 90) "B1 队列取消退出码 90（实际 $($runB1.ExitCode)）"
    Assert-That ($null -ne $resB1 -and $resB1.status -eq "cancelled") "B1 result.json 状态为 cancelled"
    Assert-That (@($evB1 | Where-Object { $_ -match '"event":"decode-verify-cancelled"' }).Count -ge 1) "B1 记录 decode-verify-cancelled 事件"
    Assert-That (@($evB1 | Where-Object { $_ -match '"event":"decode-verify-failed"' }).Count -eq 0) "B1 取消不落入解码失败归因（无 decode-verify-failed）"
    Assert-That ($rowsB1.Count -eq 1 -and $rowsB1[0].Status -eq "ABORTED") "B1 CSV 行状态为 ABORTED（实际 $(if ($rowsB1.Count -gt 0) { $rowsB1[0].Status } else { "无行" })）"
    Assert-That (@(Get-Artifacts $outB1 "*.partial*").Count -eq 0 -and @(Get-Artifacts $outB1 "*.hevc.mp4").Count -eq 0) "B1 取消后无 partial 临时文件、无已发布产物"
    $leftB1 = @(Get-Process -Name ffmpeg -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $stubExe })
    Assert-That ($leftB1.Count -eq 0) "B1 验证桩进程已清理干净"
    if ($leftB1.Count -gt 0) { $leftB1 | Stop-Process -Force -ErrorAction SilentlyContinue }

    Write-Host "[4/7] B2. 既有产物完整解码验证中取消：不记 SKIPPED_INVALID_EXISTING……"
    $outB2 = Join-Path $WorkDirectory "b2-cancel-existing"
    $runB2seed = Wait-EngineExit (Start-Engine (New-EngineParams $srcFast $outB2 @{})) 120 "B2 首轮生成产物"
    Assert-That ($runB2seed.ExitCode -eq 0 -and @(Get-Artifacts $outB2 "*.hevc.mp4").Count -eq 1) "B2 首轮正常产出已发布产物"
    $qB2 = Join-Path $WorkDirectory "queue-b2"
    New-Item -ItemType Directory -Force -Path $qB2 | Out-Null
    $cancelB2 = Join-Path $qB2 "job.cancel"
    $resultB2 = Join-Path $qB2 "job.result.json"
    $progressB2 = Join-Path $qB2 "job.progress.jsonl"
    $env:FBE_STUB_HANG_VERIFY = "1"
    $hB2 = Start-Engine (New-EngineParams $srcFast $outB2 @{
            VerifyExistingDecode = $true
            QueueJobId = "job-b2"; QueueProgressPath = $progressB2; QueueResultPath = $resultB2; CancelFilePath = $cancelB2
        })
    $seenB2 = Wait-EventSeen (Join-Path $outB2 "_logs") '"event":"existing-decode-verify-start"' 60
    Assert-That $seenB2 "B2 进入既有产物解码验证阶段"
    $swB2 = [Diagnostics.Stopwatch]::StartNew()
    Set-Content -LiteralPath $cancelB2 -Value "1" -Encoding ascii
    $runB2 = Wait-EngineExit $hB2 20 "B2 既有产物校验中取消"
    $swB2.Stop()
    Clear-StubEnv
    $evB2 = @(Get-EventLines (Join-Path $outB2 "_logs"))
    $rowsB2 = @(Get-OutputRows $outB2 "fast-2s.mp4")
    $resB2 = if (Test-Path -LiteralPath $resultB2) { Get-Content -LiteralPath $resultB2 -Raw | ConvertFrom-Json } else { $null }
    Assert-That ($swB2.Elapsed.TotalSeconds -lt 8 -and $runB2.ExitCode -eq 90) "B2 既有产物验证取消在 $([math]::Round($swB2.Elapsed.TotalSeconds,1)) 秒内收口、退出码 90（实际 $($runB2.ExitCode)）"
    Assert-That (@($evB2 | Where-Object { $_ -match '"event":"existing-decode-verify-cancelled"' }).Count -ge 1) "B2 记录 existing-decode-verify-cancelled 事件"
    Assert-That (@($evB2 | Where-Object { $_ -match '"event":"existing-decode-verify-failed"' }).Count -eq 0) "B2 取消不记既有产物解码失败"
    Assert-That ($rowsB2.Count -eq 1 -and $rowsB2[0].Status -eq "ABORTED") "B2 CSV 行状态为 ABORTED（实际 $(if ($rowsB2.Count -gt 0) { $rowsB2[0].Status } else { "无行" })）"
    Assert-That ($null -ne $resB2 -and $resB2.status -eq "cancelled") "B2 result.json 状态为 cancelled"
    $leftB2 = @(Get-Process -Name ffmpeg -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $stubExe })
    if ($leftB2.Count -gt 0) { $leftB2 | Stop-Process -Force -ErrorAction SilentlyContinue }
    Assert-That ($leftB2.Count -eq 0) "B2 验证桩进程已清理干净"

    Write-Host "[5/7] B3. 预估采样（-Quiet）挂起时取消：应立即终止采样并以 90 收口……"
    $outB3 = Join-Path $WorkDirectory "b3-cancel-estimate"
    $qB3 = Join-Path $WorkDirectory "queue-b3"
    New-Item -ItemType Directory -Force -Path $qB3 | Out-Null
    $cancelB3 = Join-Path $qB3 "job.cancel"
    $resultB3 = Join-Path $qB3 "job.result.json"
    $progressB3 = Join-Path $qB3 "job.progress.jsonl"
    $sentinelB3 = Join-Path $qB3 "estimate-hanging.txt"
    $env:FBE_STUB_HANG_ESTIMATE = "1"
    $env:FBE_STUB_SENTINEL = $sentinelB3
    $hB3 = Start-Engine (New-EngineParams $srcLong $outB3 @{
            EstimateSampleSeconds = 2; EstimateSamplePoints = 1
            QueueJobId = "job-b3"; QueueProgressPath = $progressB3; QueueResultPath = $resultB3; CancelFilePath = $cancelB3
        })
    $seenB3 = Wait-FileExists $sentinelB3 60
    Assert-That $seenB3 "B3 预估采样 ffmpeg 已挂起（看到哨兵）"
    $swB3 = [Diagnostics.Stopwatch]::StartNew()
    Set-Content -LiteralPath $cancelB3 -Value "1" -Encoding ascii
    $runB3 = Wait-EngineExit $hB3 20 "B3 预估采样中取消"
    $swB3.Stop()
    Clear-StubEnv
    $evB3 = @(Get-EventLines (Join-Path $outB3 "_logs"))
    $resB3 = if (Test-Path -LiteralPath $resultB3) { Get-Content -LiteralPath $resultB3 -Raw | ConvertFrom-Json } else { $null }
    $rowsB3 = @(Get-OutputRows $outB3 "long-45s.mp4")
    $totalRowsB3 = @(Get-OutputRows $outB3 ".mp4")
    Assert-That ($swB3.Elapsed.TotalSeconds -lt 8) "B3 取消后挂起的预估采样在 $([math]::Round($swB3.Elapsed.TotalSeconds,1)) 秒内终止（<8 秒）"
    Assert-That ($runB3.ExitCode -eq 90) "B3 采样阶段取消退出码 90（实际 $($runB3.ExitCode)）"
    Assert-That ($null -ne $resB3 -and $resB3.status -eq "cancelled") "B3 result.json 状态为 cancelled"
    Assert-That (@($evB3 | Where-Object { $_ -match '"event":"queue-cancelled"' }).Count -ge 1) "B3 记录 queue-cancelled 事件"
    Assert-That (@($evB3 | Where-Object { $_ -match '"event":"encode-time-estimate"' }).Count -eq 0) "B3 取消后不进入正式编码（无 encode-time-estimate）"
    Assert-That (@(Get-Artifacts $outB3 "*.partial*").Count -eq 0) "B3 无 partial 临时文件残留"

    # ================================================================ C. 源文件读锁
    Write-Host "[6/7] C1. hash 模式编码期间源文件被只读锁住、发布跳过二次哈希、退出后释放……"
    $outC1 = Join-Path $WorkDirectory "c1-source-lock"
    $sentinelC1 = Join-Path $WorkDirectory "c1-sentinel.txt"
    $releaseC1 = Join-Path $WorkDirectory "c1-release.txt"
    $env:FBE_STUB_WAIT_PARTIAL = "1"
    $env:FBE_STUB_SENTINEL = $sentinelC1
    $env:FBE_STUB_RELEASE = $releaseC1
    $hC1 = Start-Engine (New-EngineParams $srcLock1 $outC1 @{})
    $seenC1 = Wait-FileExists $sentinelC1 60
    Assert-That $seenC1 "C1 编码阶段已开始（看到哨兵）"
    $writeBlocked = $false
    $blockMsg = ""
    try {
        $probeWrite = [IO.File]::Open($srcLock1, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::ReadWrite)
        $probeWrite.Dispose()
    } catch [System.IO.IOException] {
        $writeBlocked = (($_.Exception.HResult -band 0xFFFF) -eq 0x20)
        $blockMsg = $_.Exception.Message
    }
    Assert-That $writeBlocked "C1 编码期间其他程序无法写入源文件（共享冲突：$blockMsg）"
    Set-Content -LiteralPath $releaseC1 -Value "go" -Encoding ascii
    $runC1 = Wait-EngineExit $hC1 120 "C1 源文件读锁"
    Clear-StubEnv
    $evC1 = @(Get-EventLines (Join-Path $outC1 "_logs"))
    $rowsC1 = @(Get-OutputRows $outC1 "lock-2s.mp4")
    Assert-That ($runC1.ExitCode -eq 0 -and $rowsC1.Count -eq 1 -and $rowsC1[0].Status -eq "SUCCESS") "C1 持锁批次正常发布（exit=$($runC1.ExitCode) status=$(if ($rowsC1.Count -gt 0) { $rowsC1[0].Status } else { "无行" })）"
    Assert-That (@($evC1 | Where-Object { $_ -match '"event":"source-lock-acquired"' }).Count -ge 1) "C1 记录 source-lock-acquired 事件"
    Assert-That (@($evC1 | Where-Object { $_ -match '"event":"publish-source-rehash-skipped"' }).Count -ge 1) "C1 发布跳过二次哈希复核（publish-source-rehash-skipped）"
    $readableAgain = $false
    try {
        $after = [IO.File]::Open($srcLock1, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::ReadWrite)
        $after.Dispose()
        $readableAgain = $true
    } catch [System.IO.IOException] { }
    Assert-That $readableAgain "C1 批次结束后源文件读锁已释放（可重新写入）"

    Write-Host "[7/7] C2. 拿不到读锁时记录回退事件并按既有路径处理（源被写占用 → FAILED，无残留）……"
    $outC2 = Join-Path $WorkDirectory "c2-lock-fallback"
    $sentinelC2 = Join-Path $WorkDirectory "c2-sentinel.txt"
    $releaseC2 = Join-Path $WorkDirectory "c2-release.txt"
    $hold = [IO.File]::Open($srcLock2, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::ReadWrite)
    try {
        $env:FBE_STUB_WAIT_PARTIAL = "1"
        $env:FBE_STUB_SENTINEL = $sentinelC2
        $env:FBE_STUB_RELEASE = $releaseC2
        $hC2 = Start-Engine (New-EngineParams $srcLock2 $outC2 @{})
        $seenC2 = Wait-FileExists $sentinelC2 60
        Assert-That $seenC2 "C2 编码阶段已开始（看到哨兵）"
        Set-Content -LiteralPath $releaseC2 -Value "go" -Encoding ascii
        $runC2 = Wait-EngineExit $hC2 120 "C2 读锁回退"
    } finally {
        try { $hold.Dispose() } catch { }
    }
    Clear-StubEnv
    $evC2 = @(Get-EventLines (Join-Path $outC2 "_logs"))
    $rowsC2 = @(Get-OutputRows $outC2 "lock-fallback-2s.mp4")
    # 既有语义：后台 SHA-256 自身也用 FileShare.Read 打开源文件，源被别的程序以写权限占着时本来
    # 就会在哈希那步失败（V3.29.131 之前即如此）。读锁拿不到就记回退事件、回到旧路径，不吞错、
    # 不留半成品，也不该出现"跳过二次哈希"事件。
    Assert-That ($runC2.ExitCode -ne 0 -and $rowsC2.Count -eq 1 -and $rowsC2[0].Status -eq "FAILED") "C2 源被写占用时按既有语义失败（exit=$($runC2.ExitCode) status=$(if ($rowsC2.Count -gt 0) { $rowsC2[0].Status } else { "无行" })）"
    Assert-That (@($evC2 | Where-Object { $_ -match '"event":"source-lock-unavailable"' }).Count -ge 1) "C2 记录 source-lock-unavailable 回退事件"
    Assert-That (@($evC2 | Where-Object { $_ -match '"event":"publish-source-rehash-skipped"' }).Count -eq 0) "C2 未持锁时不跳过发布前二次哈希"
    Assert-That (@($evC2 | Where-Object { $_ -match '"event":"source-lock-acquired"' }).Count -eq 0) "C2 未取得源文件读锁"
    Assert-That (@(Get-Artifacts $outC2 "*.partial*").Count -eq 0 -and @(Get-Artifacts $outC2 "*.hevc.mp4").Count -eq 0) "C2 失败后无 partial 残留、无已发布产物"

    # ================================================================ D. V3.29.132 复审修正
    Write-Host "[8/8] D. 取消边界：预取消不白起进程、采样单点成功后取消不报成功、归因/音频兜底取消短路……"
    . (Join-Path $PSScriptRoot "lib\common\CommonProcess.ps1")
    $script:QueueActive = $true
    $script:QueueResultPath = ""
    $script:QueueJobId = ""
    $script:CancelFilePath = Join-Path $WorkDirectory "d1-pre-cancel.flag"
    Set-Content -LiteralPath $script:CancelFilePath -Value "1" -Encoding ascii
    $cmdExe = (Get-Command cmd.exe -ErrorAction Stop).Source
    $d1 = Invoke-CapturedNative -FilePath $cmdExe -Arguments @("/c","exit","0") -TimeoutSeconds 10 -PollCancel
    Assert-That ($d1.Cancelled -and -not $d1.Killed) "D1 取消请求已存在时 Invoke-CapturedNative 直接返回 Cancelled=true、Killed=false（不白起进程）"

    . (Join-Path $PSScriptRoot "lib\video\VideoEncoder.ps1")
    $script:FakeSampleCancel = $false
    function Test-QueueCancelled { return [bool]$script:FakeSampleCancel }
    function Measure-EstimateStartupOverhead { return 0.05 }
    function Invoke-FfmpegWithProgress {
        param([string[]]$Arguments, [double]$DurationSeconds, [int]$Index, [int]$Total, [string]$DisplayName, [string]$StderrLog, [switch]$Quiet)
        $samplePath = [string]$Arguments[-1]
        [IO.File]::WriteAllText($samplePath, "fake-sample")
        $script:FakeSampleCancel = $true
        return [pscustomobject]@{ ExitCode = 0; ElapsedSeconds = 0.2; LastProgress = @{ speed = "10x" } }
    }
    $d2 = Invoke-FfmpegSampleEstimate -Arguments @("-i","fake-input.mp4","-c:v:0","libx265","fake-out.mp4") -DurationSeconds 900 -SampleSeconds 8 -Index 1 -Total 1 -DisplayName "d2" -StderrLog (Join-Path $WorkDirectory "d2.log") -TempPath (Join-Path $WorkDirectory "d2-sample") -Points 3
    Assert-That ((-not $d2.Success) -and $d2.Reason -eq "cancelled" -and $d2.Points -eq 0) "D2 预估采样首个成功点后收到取消仍返回 Success=false / Reason=cancelled（实际 success=$($d2.Success) reason=$($d2.Reason) points=$($d2.Points)）"

    $verifyText = Get-Content -LiteralPath (Join-Path $PSScriptRoot "lib\video\VideoVerify.ps1") -Raw
    $probeText = Get-Content -LiteralPath (Join-Path $PSScriptRoot "lib\video\VideoProbe.ps1") -Raw
    $shortCircuitOk = ($verifyText -match '\$fixVideo = Test-StrictDecode[^\r\n]*\r?\n\s*if \(\$fixVideo\.Cancelled\)') -and ($probeText -match '\$video = Test-StrictDecode[^\r\n]*\r?\n\s*if \(\$video\.Cancelled\)') -and ($probeText -match '\$audio = Test-StrictDecode[^\r\n]*\r?\n\s*if \(\$audio\.Cancelled\)')
    Assert-That $shortCircuitOk "D3 解码归因与音频兜底严格解码在启动下一条 ffmpeg 前先检查 Cancelled（避免取消后继续派发探针）"

    $testSucceeded = $true
    Write-Host "V3.29.131/132 复审回归通过：$checks 项断言（P0 按时间片采样 / 校验与采样取消 / 源文件读锁与回退 / 取消边界短路）。"
}
finally {
    $env:PATH = $savedPath
    Remove-Item Env:\REAL_FFMPEG -ErrorAction SilentlyContinue
    Clear-StubEnv
    $leftover = @(Get-Process -Name ffmpeg -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $stubExe })
    if ($leftover.Count -gt 0) { $leftover | Stop-Process -Force -ErrorAction SilentlyContinue }
    if ($testSucceeded -and -not $KeepWorkDirectory) {
        Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
    } elseif (-not $testSucceeded) {
        Write-Warning "测试未通过，保留现场：$WorkDirectory"
    }
}

Write-Host ("断言数：{0}" -f $checks)