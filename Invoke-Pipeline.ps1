#Requires -Version 7.0
<#
.SYNOPSIS
    一键流水线：环境 → 构建 → 队列自检 → 文档契约 → 全量测试 → 打包发布。

.DESCRIPTION
    把"改完代码到能发布"之间散落的手工步骤固定成一条命令，也是 CI 唯一调用的入口：
    .github/workflows/pipeline.yml 只负责 checkout + 调本脚本，不复制任何判定逻辑，
    免得本地和线上各有一套口径、慢慢漂移。

    阶段（-Stages 可裁剪，默认全跑）：
      Environment  检查 pwsh 7 / dotnet SDK 10 / git，缺了直接失败（后续阶段必用）；
                   ffmpeg / ffprobe / vips 只警告——缺了只有相关测试会失败，测试自己会报环境不可用
      Build        dotnet build 队列工程（Release）
      SelfTest     源码态跑 fbe-queue selftest，PASS 项数必须等于 SelfTest.cs 里声明的
                   CoreCheckCount（-WithEngines 时等于 EngineCheckCount），数字不写死
      Docs         Test-Docs-Consistency.ps1（文档与代码契约）
      Tests        逐个跑 Test-*.ps1：独立 pwsh 子进程 + 超时 + 逐项落盘；
                   判定看输出里的 [PASS]/[FAIL] 与异常痕迹，不看退出码
      Publish      Publish-Queue.ps1（文档契约 → publish → 冒烟自检 → 安装 → 安装后自检）

    默认 fail-fast：第一个失败阶段就停并以非 0 退出；-KeepGoing 跑完所有阶段再汇总。
    CI 用 -SkipPublish（不在 runner 上装东西）；本地要出包就默认全跑。

.PARAMETER Stages
    要跑的阶段，默认全部。执行顺序固定为 Environment → Build → SelfTest → Docs → Tests → Publish。
    可以写成 `-Stages Docs,Publish`：pwsh -File 不会拆逗号（会把整串当成一个值），
    所以脚本自己按逗号拆开再校验，交互式调用与 -File 调用都能用。

.PARAMETER SkipTests
    跳过 Tests 阶段（等价于从 -Stages 里去掉 Tests）。

.PARAMETER SkipPublish
    跳过 Publish 阶段（CI 用：runner 上不装安装目录、不出压缩包）。

.PARAMETER WithEngines
    SelfTest 阶段加 --engines（用真实引擎跑端到端，项数按 EngineCheckCount 校验）。

.PARAMETER LogRoot
    日志目录，默认 %TEMP%\fbe-pipeline-<时间戳>。Tests 阶段每个脚本一份 log，另有 summary.tsv。

.PARAMETER TestTimeoutSeconds
    单个测试脚本的超时（默认 1200 秒），超时强杀并记 TIMEOUT。

.PARAMETER TestFilter
    只跑名字匹配这些通配符的测试脚本（如 Test-Image-*.ps1）。默认全跑。

.PARAMETER Destination
    透传给 Publish-Queue.ps1 的安装目录。留空 = 仓库同级的 fbe-queue-dist\。

.PARAMETER Runtime
    透传给 Publish-Queue.ps1 的目标 RID，默认 win-x64。

.PARAMETER SelfContained
    透传给 Publish-Queue.ps1：把 .NET 运行时一起打进去。

.PARAMETER Zip
    透传给 Publish-Queue.ps1：另出 <安装目录名>-<版本>-<RID>.zip。

.PARAMETER KeepGoing
    阶段失败后继续跑后面的阶段，最后统一汇总（退出码仍非 0）。

.EXAMPLE
    .\Invoke-Pipeline.ps1                       # 本地全流程，最后发布到仓库同级 fbe-queue-dist\

.EXAMPLE
    .\Invoke-Pipeline.ps1 -SkipPublish           # CI 形状：构建 + 自检 + 文档 + 全量测试

.EXAMPLE
    .\Invoke-Pipeline.ps1 -Stages Build,SelfTest -WithEngines

.NOTES
    退出码：0 = 所选阶段全绿；1 = 有阶段失败。
    发布阶段固定带 -Force：流水线要能重复跑，而 Publish-Queue 的 -Force 只替换同名文件、
    不动安装目录里不认识的文件（例如 .fbe-queue 状态目录），不构成破坏性覆盖。
#>
[CmdletBinding()]
param(
    [string[]]$Stages = @('Environment', 'Build', 'SelfTest', 'Docs', 'Tests', 'Publish'),
    [switch]$SkipTests,
    [switch]$SkipPublish,
    [switch]$WithEngines,
    [string]$LogRoot = "",
    [ValidateRange(30, 86400)][int]$TestTimeoutSeconds = 1200,
    [string[]]$TestFilter,
    [string]$Destination = "",
    [ValidateSet('win-x64', 'win-arm64')][string]$Runtime = 'win-x64',
    [switch]$SelfContained,
    [switch]$Zip,
    [switch]$KeepGoing
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = $PSScriptRoot
$queueProject = Join-Path $repo 'queue\src\Fbe.Tui\Fbe.Tui.csproj'
$pwshExe = (Get-Process -Id $PID).Path
if (-not $LogRoot) { $LogRoot = Join-Path ([IO.Path]::GetTempPath()) ("fbe-pipeline-" + (Get-Date -Format 'yyyyMMdd-HHmmss')) }
$LogRoot = [IO.Path]::GetFullPath($LogRoot)
New-Item -ItemType Directory -Path $LogRoot -Force | Out-Null

$order = @('Environment', 'Build', 'SelfTest', 'Docs', 'Tests', 'Publish')
# pwsh -File 不拆逗号：`-Stages Docs,Publish` 会整串当成一个值传进来（仓库里 Benchmark-Image-Profile.ps1 踩过同样的坑），
# 所以这里自己按逗号拆开再校验，交互式调用与 -File 调用都能用。
$stageNames = New-Object System.Collections.Generic.List[string]
foreach ($item in $Stages) {
    foreach ($name in ("$item" -split ',')) {
        $trimmed = $name.Trim()
        if (-not $trimmed) { continue }
        if ($order -notcontains $trimmed) { throw "-Stages 只支持 $($order -join ' / ')（当前：$trimmed）" }
        if (-not $stageNames.Contains($trimmed)) { $stageNames.Add($trimmed) }
    }
}
$selected = @($order | Where-Object { $stageNames -contains $_ })
if ($SkipTests) { $selected = @($selected | Where-Object { $_ -ne 'Tests' }) }
if ($SkipPublish) { $selected = @($selected | Where-Object { $_ -ne 'Publish' }) }
if ($selected.Count -eq 0) { throw '没有选中任何阶段：检查 -Stages / -SkipTests / -SkipPublish' }

$results = New-Object System.Collections.Generic.List[object]

function Write-Step([string]$Text) { Write-Host "==> $Text" -ForegroundColor Cyan }
function Write-Ok([string]$Text) { Write-Host "    $Text" -ForegroundColor Green }
function Write-Bad([string]$Text) { Write-Host "    $Text" -ForegroundColor Red }

function Get-DeclaredCount([string]$Name) {
    # 自检项数的唯一出处是 SelfTest.cs：写死数字后，下一条断言就会让门禁假失败（v3.29.6 的教训）。
    $source = Get-Content -LiteralPath (Join-Path $repo 'queue\src\Fbe.Tui\SelfTest.cs') -Raw
    $m = [regex]::Match($source, "public\s+const\s+int\s+$Name\s*=\s*(\d+)")
    if (-not $m.Success) { throw "在 queue\src\Fbe.Tui\SelfTest.cs 里找不到 $Name" }
    return [int]$m.Groups[1].Value
}

function Invoke-Child([string]$FilePath, [string[]]$Arguments, [string]$LogPath, [int]$TimeoutMinutes = 30) {
    # 统一走子进程并把输出落盘：失败时能回看全文，也避免原生 stderr 在 $ErrorActionPreference='Stop' 下变成终止性异常。
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $FilePath
    foreach ($argument in $Arguments) { [void]$psi.ArgumentList.Add([string]$argument) }
    $psi.WorkingDirectory = $repo
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    # V3.29.97：子进程写的是 UTF-8（fbe-queue 的事件/日志一直是 UTF-8），但 ProcessStartInfo 不设编码时
    # 会用「当前控制台代码页」解码——在中文 Windows 上是 936，于是「自检结果：PASS 235 / FAIL 0」里的
    # 全角冒号把后面的首字母 P 一起吃进一个双字节字符（：PASS → 锛歅ASS），汇总正则就再也匹配不到，
    # SelfTest 阶段会报「没有 PASS/FAIL 汇总」而自检本身其实是 235/235。解码口径必须钉死成 UTF-8，
    # 不能随运行环境的控制台代码页漂移。
    $psi.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $psi.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
    $proc = [Diagnostics.Process]::new()
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    # V3.29.25：以前是无超时 WaitForExit()，Build/SelfTest/Docs/Publish 任一阶段卡住（编译死锁、
    # 发布被占用）就让整个流水线永久挂起，CI 只能靠外部取消。这里给每个子进程一个有界等待。
    $finished = $proc.WaitForExit($TimeoutMinutes * 60 * 1000)
    if (-not $finished) {
        try { $proc.Kill($true) } catch { /* 已经退出就无所谓 */ }
        [void]$proc.WaitForExit(10000)
    }
    # 读流也必须是有界的：进程进入不可终止状态（坏盘、僵死驱动、休眠的 USB 盘）时，
    # Kill 之后管道可能一直不关闭，裸 GetResult() 会把刚加的超时又变回永久挂起。
    [void][Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($outTask, $errTask), 10000)
    $drained = $outTask.Status -eq [Threading.Tasks.TaskStatus]::RanToCompletion -and
               $errTask.Status -eq [Threading.Tasks.TaskStatus]::RanToCompletion
    $out = if ($outTask.Status -eq [Threading.Tasks.TaskStatus]::RanToCompletion) { $outTask.Result } else { "" }
    $err = if ($errTask.Status -eq [Threading.Tasks.TaskStatus]::RanToCompletion) { $errTask.Result } else { "" }
    $code = if ($finished) { $proc.ExitCode } else { -1 }
    $proc.Dispose()
    $text = $out + "`n" + $err
    if (-not $finished) { $text = "（超时：{0} 分钟未结束，已强杀；输出可能不完整）`n{1}" -f $TimeoutMinutes, $text }
    elseif (-not $drained) { $text = "（进程已退出但输出流 10 秒内未读完，日志可能不完整）`n{0}" -f $text }
    Set-Content -LiteralPath $LogPath -Value $text -Encoding UTF8
    return [pscustomobject]@{ ExitCode = $code; Text = $text; TimedOut = (-not $finished) }
}

$stageBodies = @{
    Environment = {
        Write-Step '环境：pwsh / dotnet / git'
        $missing = New-Object System.Collections.Generic.List[string]
        if ($PSVersionTable.PSVersion.Major -lt 7) { $missing.Add('pwsh 7') }
        $dotnet = Get-Command dotnet -ErrorAction SilentlyContinue
        $sdk = ''
        if (-not $dotnet) { $missing.Add('dotnet（需要 .NET SDK 10）') }
        else {
            $sdk = ([string](& dotnet --version 2>$null | Select-Object -First 1)).Trim()
            if (-not $sdk.StartsWith('10.')) { $missing.Add("dotnet SDK 10（当前 $sdk）") }
        }
        if (-not (Get-Command git -ErrorAction SilentlyContinue)) { $missing.Add('git') }
        if ($missing.Count -gt 0) { throw ('缺少工具：' + ($missing -join '、')) }
        Write-Ok ("pwsh {0} · dotnet {1}" -f $PSVersionTable.PSVersion, $sdk)
        foreach ($tool in @('ffmpeg', 'ffprobe', 'vips')) {
            if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
                Write-Warning "$tool 不在 PATH：相关测试可能失败（测试脚本会自己探测常见安装路径）"
            }
        }
    }

    Build = {
        Write-Step '构建：dotnet build（Release）'
        $log = Join-Path $LogRoot 'build.log'
        # V3.29.25：主流水线的构建阶段也开 -warnaserror（以前只有轻量 pr.yml 开），
        # 否则 main 可以在带警告的情况下变绿，而警告里就有 CS8604 这类"可能为 null"的真问题。
        $run = Invoke-Child 'dotnet' @('build', $queueProject, '-c', 'Release', '--nologo', '-warnaserror') $log
        if ($run.ExitCode -ne 0) { throw "构建失败（exit $($run.ExitCode)），日志 $log" }
        $warn = [regex]::Match($run.Text, '(\d+)\s+(?:Warning\(s\)|个警告)')
        $err = [regex]::Match($run.Text, '(\d+)\s+(?:Error\(s\)|个错误)')
        Write-Ok ("构建通过：警告 {0} / 错误 {1}" -f
            $(if ($warn.Success) { $warn.Groups[1].Value } else { '?' }),
            $(if ($err.Success) { $err.Groups[1].Value } else { '?' }))
    }

    SelfTest = {
        Write-Step '队列自检：源码态 selftest'
        $expected = if ($WithEngines) { Get-DeclaredCount 'EngineCheckCount' } else { Get-DeclaredCount 'CoreCheckCount' }
        # 不加 --no-build：单独选这个阶段时也要能自己构建起来。
        # --strict-skip（V3.29.16）：CI 上"本机判不了"不算通过。虚拟化了删除的环境里，
        # "取消回退删除 partial"会降级成 SKIP，不加这个开关那条回归等于没跑。
        $arguments = @('run', '-c', 'Release', '--project', $queueProject, '--', 'selftest', '--repo', $repo, '--strict-skip')
        if ($WithEngines) { $arguments += '--engines' }
        $log = Join-Path $LogRoot 'selftest.log'
        $run = Invoke-Child 'dotnet' $arguments $log
        $summary = [regex]::Match($run.Text, 'PASS\s+(\d+)\s*/\s*FAIL\s+(\d+)')
        if (-not $summary.Success) { throw "自检输出里没有 PASS/FAIL 汇总（exit $($run.ExitCode)），日志 $log" }
        $pass = [int]$summary.Groups[1].Value
        $fail = [int]$summary.Groups[2].Value
        if ($run.ExitCode -ne 0 -or $fail -ne 0 -or $pass -ne $expected) {
            throw ("自检不达标：PASS {0} / FAIL {1}（exit {2}），而 SelfTest 声明 {3} 项；日志 {4}" -f $pass, $fail, $run.ExitCode, $expected, $log)
        }
        Write-Ok ("PASS {0} / FAIL 0（与 SelfTest 声明的 {1} 项一致）" -f $pass, $expected)
    }

    Docs = {
        Write-Step '文档契约：Test-Docs-Consistency.ps1'
        $log = Join-Path $LogRoot 'docs.log'
        $run = Invoke-Child $pwshExe @('-NoProfile', '-NonInteractive', '-File', (Join-Path $repo 'Test-Docs-Consistency.ps1')) $log
        $summary = [regex]::Match($run.Text, 'PASS\s+(\d+)\s*/\s*FAIL\s+(\d+)')
        if ($run.ExitCode -ne 0 -or -not $summary.Success -or [int]$summary.Groups[2].Value -ne 0) {
            throw "文档一致性检验未通过（exit $($run.ExitCode)），日志 $log"
        }
        Write-Ok ("PASS {0} / FAIL 0" -f $summary.Groups[1].Value)
    }

    Tests = {
        Write-Step "全量测试：Test-*.ps1（每个超时 ${TestTimeoutSeconds} 秒）"
        $scripts = @(Get-ChildItem -LiteralPath $repo -Filter 'Test-*.ps1' -File | Sort-Object Name)
        if ($TestFilter) {
            $scripts = @($scripts | Where-Object {
                $name = $_.Name
                @($TestFilter | Where-Object { $name -like $_ }).Count -gt 0
            })
        }
        if ($scripts.Count -eq 0) { throw '没有匹配到任何 Test-*.ps1' }

        $summaryPath = Join-Path $LogRoot 'summary.tsv'
        "name`tstatus`tseconds`tpassCount`tfailCount`tlog" | Set-Content -LiteralPath $summaryPath -Encoding UTF8
        $failed = New-Object System.Collections.Generic.List[string]

        foreach ($script in $scripts) {
            $log = Join-Path $LogRoot ($script.BaseName + '.log')
            $errLog = Join-Path $LogRoot ($script.BaseName + '.err.log')
            $watch = [Diagnostics.Stopwatch]::StartNew()
            $proc = Start-Process -FilePath $pwshExe `
                -ArgumentList @('-NoProfile', '-NonInteractive', '-File', ('"{0}"' -f $script.FullName)) `
                -WorkingDirectory $repo `
                -RedirectStandardOutput $log -RedirectStandardError $errLog `
                -NoNewWindow -PassThru
            $finished = $proc.WaitForExit($TestTimeoutSeconds * 1000)
            $status = 'OK'
            if (-not $finished) {
                try { $proc.Kill($true) } catch { }
                $status = 'TIMEOUT'
            }
            $watch.Stop()

            $text = ''
            if (Test-Path -LiteralPath $log) { $text += Get-Content -LiteralPath $log -Raw }
            $errText = ''
            if (Test-Path -LiteralPath $errLog) { $errText += Get-Content -LiteralPath $errLog -Raw }
            $all = $text + "`n" + $errText
            $passCount = ([regex]::Matches($all, '(?im)^\s*\[?PASS\]?\b')).Count
            $failCount = ([regex]::Matches($all, '(?im)^\s*\[?FAIL\]?\b')).Count

            $exitCode = if ($finished) { $proc.ExitCode } else { -1 }
            if ($finished) {
                # 判定不看退出码：多数测试脚本不调用 exit，退出码是内部最后一次原生调用的
                # （Test-Thermal-Guard 断言全绿也返回 64）。
                $hasThrow = $all -match '(?m)^\s*(CategoryInfo|FullyQualifiedErrorId|Exception:)'
                $saysNotPassed = $all -match '测试未通过|断言失败|回归失败|检验失败'
                if ($failCount -gt 0 -or $hasThrow -or $saysNotPassed) { $status = 'FAIL' }
                elseif ($text.Trim().Length -eq 0) { $status = 'EMPTY' }
                elseif ($exitCode -ne 0 -and $passCount -eq 0) {
                    # V3.29.25：一条断言都没跑却以非零退出（脚本静默 exit 1 / 起不来）= 假绿。
                    # 有 [PASS] 行的脚本仍按上面的文本判定，避免把"最后一次原生调用退出码"当失败。
                    $status = 'FAIL'
                }
            }

            $seconds = [math]::Round($watch.Elapsed.TotalSeconds, 1)
            # -Value 必须和值写在同一行：换行会被当成命令结束，下一行变成孤立表达式（报 "Missing an argument for parameter 'Value'"）。
            $line = "{0}`t{1}`t{2}`t{3}`t{4}`t{5}" -f $script.Name, $status, $seconds, $passCount, $failCount, $log
            Add-Content -LiteralPath $summaryPath -Value $line -Encoding UTF8
            if ($status -eq 'OK') {
                Write-Host ("    {0,-42} {1,-8} {2,7}s pass={3}" -f $script.Name, $status, $seconds, $passCount)
            }
            else {
                Write-Host ("    {0,-42} {1,-8} {2,7}s pass={3} fail={4}" -f $script.Name, $status, $seconds, $passCount, $failCount) -ForegroundColor Red
                $failed.Add($script.Name)
            }
        }

        if ($failed.Count -gt 0) {
            throw ("测试未通过 {0} 个：{1}；汇总 {2}" -f $failed.Count, ($failed -join ', '), $summaryPath)
        }
        Write-Ok ("{0} 个测试脚本全部通过，汇总 {1}" -f $scripts.Count, $summaryPath)
    }

    Publish = {
        Write-Step '打包发布：Publish-Queue.ps1'
        $log = Join-Path $LogRoot 'publish.log'
        $arguments = @('-NoProfile', '-NonInteractive', '-File', (Join-Path $repo 'Publish-Queue.ps1'), '-Runtime', $Runtime, '-Force')
        if ($Destination) { $arguments += @('-Destination', $Destination) }
        if ($SelfContained) { $arguments += '-SelfContained' }
        if ($Zip) { $arguments += '-Zip' }
        $run = Invoke-Child $pwshExe $arguments $log
        if ($run.ExitCode -ne 0) { throw "发布失败（exit $($run.ExitCode)），日志 $log" }
        Write-Ok '发布完成（门禁：文档契约 → 冒烟自检 → 安装后自检）'
    }
}

$overall = 0
foreach ($stage in $selected) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $status = 'OK'
    $message = ''
    try {
        & $stageBodies[$stage]
    }
    catch {
        $status = 'FAIL'
        $message = $_.Exception.Message
        Write-Bad ("{0} 失败：{1}" -f $stage, $message)
    }
    $watch.Stop()
    $results.Add([pscustomobject]@{
        Stage   = $stage
        Status  = $status
        Seconds = [math]::Round($watch.Elapsed.TotalSeconds, 1)
        Message = $message
    })
    if ($status -ne 'OK') {
        $overall = 1
        if (-not $KeepGoing) { break }
    }
}

Write-Host ''
Write-Host '=== 流水线汇总 ===' -ForegroundColor Cyan
$results | Format-Table Stage, Status, Seconds, Message -AutoSize | Out-String -Width 220 | Write-Host
Write-Host ("日志目录：{0}" -f $LogRoot)
if ($overall -ne 0) {
    Write-Bad '流水线未全绿'
    exit 1
}
Write-Ok '流水线全绿'
exit 0
