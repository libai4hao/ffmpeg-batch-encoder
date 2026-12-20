#Requires -Version 7.0
# TEST-COUNT: 41
# 利用率限载回归（V3.29.99，V3.29.103 增降档状态机，V3.29.121 增恢复失败重试预算）。
#
# 三段：
#   A. 判定规则：越线要连续两拍（单拍 95% 只是观察），回落到 阈值-10 才算解除，中间地带保持原状。
#      规则抽成 Get-GpuUtilVerdict 纯函数，正是为了这一段不必依赖真显卡——真机上跑不出
#      "连续两拍 95% 再回落 85%" 这种剧本。
#   B. 读数：Get-GpuVideoEncodePercent 面对已退出的进程号、面对没有编码负载的本进程，都只能返回
#      数字或 null，不许抛——编码到一半因为计数器查询失败而崩掉，比不做事糟糕得多。
#   C. 端到端：默认（不带开关）不装看门狗、summary 里字段为假、事件流里没有 armed；开 -GpuUtilObserve
#      后按间隔真的采到数（gpuUtilSampleCount > 0）且一次都不挂起（gpuUtilPauseCount = 0）、产物正常；
#      参数越界（阈值 40%、间隔 10 秒）在启动时就被拒，不进编码。
#
# 采到数这一条必须有：只看 armed 事件和 summary 字段，把 tick 整段删掉测试照样全绿——间隔 15 秒 +
# 30 秒样片，编码至少要跑 15 秒以上才有第一拍，没真插入循环就凑不出这个计数。

[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-gpu-util-test-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
    [switch]$KeepWorkDirectory
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$compress = Join-Path $PSScriptRoot "Compress-Video.ps1"
if (-not (Test-Path -LiteralPath $compress -PathType Leaf)) { throw "找不到主程序：$compress" }

if (Test-Path -LiteralPath $WorkDirectory) {
    if (@(Get-ChildItem -LiteralPath $WorkDirectory -Force).Count -gt 0) { throw "测试目录必须为空：$WorkDirectory" }
} else {
    New-Item -ItemType Directory -Force -Path $WorkDirectory | Out-Null
}
$WorkDirectory = (Resolve-Path -LiteralPath $WorkDirectory).Path

$assertions = 0
function Assert-That([bool]$Condition, [string]$Message) {
    $script:assertions++
    if (-not $Condition) { throw "断言失败：$Message" }
    Write-Host "PASS $Message"
}

# ---- A. 判定规则（AST 抽取纯函数，不启动批处理） ----
function Get-FunctionText([string]$Path, [string]$Name) {
    # V3.29.124：视频引擎实现按职责拆到 lib\video\*.ps1；入口脚本先找，找不到再按文件名去模块里找。
    $candidates = @($Path)
    if ((Split-Path -Leaf $Path) -eq 'Compress-Video.ps1') {
        $moduleDir = Join-Path (Split-Path -Parent $Path) 'lib\video'
        if (Test-Path -LiteralPath $moduleDir -PathType Container) {
            $candidates += @(Get-ChildItem -LiteralPath $moduleDir -Filter '*.ps1' -File | Sort-Object Name | ForEach-Object { $_.FullName })
        }
    }
    foreach ($candidate in $candidates) {
        $tokens = $null; $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($candidate, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count -gt 0) { throw "$candidate 有语法错误：$($parseErrors[0].Message)" }
        $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name }, $true) | Select-Object -First 1
        if ($null -ne $fn) { return $fn.Extent.Text }
    }
    throw "找不到函数 $Name（$Path 与 lib\video\*.ps1）"
}
. ([scriptblock]::Create((Get-FunctionText $compress "Get-GpuUtilVerdict")))

Assert-That ((Get-GpuUtilVerdict -Percent 95 -MaxPercent 90 -Streak 0) -eq "hold") "首拍 95% 只是观察，不立刻挂起"
Assert-That ((Get-GpuUtilVerdict -Percent 95 -MaxPercent 90 -Streak 1) -eq "high") "连续第二拍 95% 判定越线"
Assert-That ((Get-GpuUtilVerdict -Percent 90 -MaxPercent 90 -Streak 1) -eq "high") "正好等于阈值也算越线"
Assert-That ((Get-GpuUtilVerdict -Percent 80 -MaxPercent 90 -Streak 1) -eq "clear") "回落到 阈值-10（80%）即解除"
Assert-That ((Get-GpuUtilVerdict -Percent 81 -MaxPercent 90 -Streak 1) -eq "hold") "回差内侧（81%）保持原状，避免抖动"
Assert-That ((Get-GpuUtilVerdict -Percent 95 -MaxPercent 90 -Streak 1 -RequiredStreak 3) -eq "hold") "RequiredStreak 可调：要第三次才算"

# ---- A2. 降档状态机（V3.29.103） ----
# 和判定规则同一个理由：真机上凑不出"连续两个文件都越线"的剧本，规则必须能单独验。
. ([scriptblock]::Create((Get-FunctionText $compress "Get-GpuDownshiftUpdate")))
$d1 = Get-GpuDownshiftUpdate -HighInFile $true -Streak 0 -Steps 0 -AfterFiles 2 -MaxSteps 2
Assert-That ($d1.Streak -eq 1 -and $d1.Steps -eq 0 -and -not $d1.Downshifted) "只越线一个文件不降档（只是记住连续数 1）"
$d2 = Get-GpuDownshiftUpdate -HighInFile $true -Streak 1 -Steps 0 -AfterFiles 2 -MaxSteps 2
Assert-That ($d2.Steps -eq 1 -and $d2.Downshifted -and $d2.Streak -eq 0) "连续第二个文件越线降一档，并重新开始数"
$d3 = Get-GpuDownshiftUpdate -HighInFile $false -Streak 1 -Steps 1 -AfterFiles 2 -MaxSteps 2
Assert-That ($d3.Streak -eq 0 -and $d3.Steps -eq 1 -and -not $d3.Downshifted) "没越线的文件清零连续数，但已降的档不回收"
$d4 = Get-GpuDownshiftUpdate -HighInFile $true -Streak 1 -Steps 2 -AfterFiles 2 -MaxSteps 2
Assert-That ($d4.Steps -eq 2 -and -not $d4.Downshifted) "顶到 MaxSteps 后不再降（画质不再赔）"
$d5 = Get-GpuDownshiftUpdate -HighInFile $true -Streak 1 -Steps 0 -AfterFiles 3 -MaxSteps 2
Assert-That ($d5.Steps -eq 0 -and $d5.Streak -eq 2 -and -not $d5.Downshifted) "AfterFiles=3 时第二个文件还不降（连续数到 2）"
$d5b = Get-GpuDownshiftUpdate -HighInFile $true -Streak 2 -Steps 0 -AfterFiles 3 -MaxSteps 2
Assert-That ($d5b.Steps -eq 1 -and $d5b.Downshifted) "AfterFiles=3 时第三个文件才降一档"
$d6 = Get-GpuDownshiftUpdate -HighInFile $true -Streak 0 -Steps 0 -AfterFiles 1 -MaxSteps 2
Assert-That ($d6.Steps -eq 1 -and $d6.Downshifted) "AfterFiles=1 时每个越线文件都立刻降一档"

# 纯函数再对也没用，得确认它真被逐文件流程调用了：文件开始时算一次、并在哈希之前落定参数。
$oneText = Get-FunctionText $compress "Invoke-One"
$downshiftCallAt = $oneText.IndexOf("Get-GpuDownshiftUpdate")
$hashAt = $oneText.IndexOf('$currentEncoderParamHash = Get-StringSha256')
Assert-That ($downshiftCallAt -gt 0 -and $hashAt -gt $downshiftCallAt -and $oneText.Contains("gpu-util-downshift")) "降档在逐文件流程里、且在参数哈希之前生效"

# V3.29.106：偏移必须乘累计档数。$AmfQpI 等在 Invoke-One 里是局部变量，每文件都从基线重读，
# 少了这个乘数就只有第 1 档生效、第 2 档起原地踏步（真机 4K 长片实测出来的）。
Assert-That ($oneText -match '\$downshiftQpOffset\s*=\s*\$script:GpuDownshiftSteps\s*\*\s*\$GpuUtilDownshiftQpStep') "QP 偏移按累计档数 × 每档步长计算"
Assert-That ($oneText -match '\$downshiftCrfOffset\s*=\s*\$script:GpuDownshiftSteps\s*\*\s*\$GpuUtilDownshiftCrfStep') "CRF 偏移按累计档数 × 每档步长计算"
$applyQpCount = ([regex]::Matches($oneText, '\+ \$downshiftQpOffset\)')).Count
$applyCrfCount = ([regex]::Matches($oneText, '\+ \$downshiftCrfOffset\)')).Count
Assert-That ($applyQpCount -eq 2 -and $applyCrfCount -eq 1) "QP i/p 与 CRF 三处都用了累计偏移（QP $applyQpCount 处 / CRF $applyCrfCount 处）"
# 偏移必须挂在"累计档数 > 0"上、且在写日志的 Downshifted 分支之前：降档是持久状态，
# 只在上一个文件触发时加一次，下一个文件就退回基线（真机实测过：file3 又回到 QP 24/26）。
$guardAt = $oneText.IndexOf('if ($script:GpuDownshiftSteps -gt 0)')
$logAt = $oneText.IndexOf('if ($downshiftState.Downshifted)')
Assert-That ($guardAt -gt 0 -and $logAt -gt $guardAt) "累计降档偏移在 Downshifted 分支之外、每个文件都施加"

# ---- A3. 恢复失败的重试预算（V3.29.121） ----
# 旧行为：NtResumeProcess 一失败就把 Throttling 清掉、记一句"放弃节流并继续编码"，可进程很可能还冻着。
# 之后停摆计时器接管、没有任何重试：默认看门狗约 600 秒后杀掉它，关掉看门狗则可能永久卡住。
# 现在规则是"保留仍挂起 → 退避重试 → 超预算明确终止本文件"，抽成纯函数单独验。
. ([scriptblock]::Create((Get-FunctionText $compress "Get-GpuSuspendResumeAction")))
Assert-That ((Get-GpuSuspendResumeAction -Failures 1 -MaxAttempts 5) -eq "retry") "恢复失败第 1 次：保留挂起状态、到点再试"
Assert-That ((Get-GpuSuspendResumeAction -Failures 4 -MaxAttempts 5) -eq "retry") "预算内最后一次（4/5）仍继续重试"
Assert-That ((Get-GpuSuspendResumeAction -Failures 5 -MaxAttempts 5) -eq "abort") "重试用尽（5/5）判定终止本文件"
Assert-That ((Get-GpuSuspendResumeAction -Failures 1 -MaxAttempts 1) -eq "abort") "预算为 1 时第一次失败就终止"
Assert-That ((Get-GpuSuspendResumeAction -Failures 1 -MaxAttempts 5 -ProcessExited $true) -eq "exited") "进程已退出：不再重试也不判失败"

# 纯函数再对也得确认真接进了编码循环，而且旧分支（只记一条 failed、清掉节流状态就继续）已经拆掉。
$encodeLoopText = Get-FunctionText $compress "Invoke-FfmpegWithProgress"
Assert-That ($encodeLoopText.Contains("Get-GpuSuspendResumeAction") -and $encodeLoopText.Contains("gpu-util-resume-abort") -and -not $encodeLoopText.Contains('"gpu-util-resume-failed"')) "节流恢复失败走「重试/终止」而不是标记已恢复"

# ---- B. 读数不抛 ----
. ([scriptblock]::Create((Get-FunctionText $compress "Get-GpuVideoEncodePercent")))
. (Join-Path $PSScriptRoot "Measure-Gpu-Counters.ps1") -LibraryOnly

$dead = Get-Process -Id $PID
$deadPid = $dead.Id
$null = $dead
# 用一个刚退出进程的 pid：先起一个立即退出的子进程拿 pid，再查它。
$probe = Start-Process -FilePath $ffmpeg -ArgumentList @("-version") -PassThru -WindowStyle Hidden
$probe.WaitForExit()
$deadValue = $null
$deadThrew = $false
try { $deadValue = Get-GpuVideoEncodePercent -ProcessId $probe.Id } catch { $deadThrew = $true }
Assert-That (-not $deadThrew) "对已退出进程号查询不抛异常"
Assert-That ($null -eq $deadValue -or $deadValue -ge 0) "对已退出进程号只给 null 或非负数（实际：$deadValue）"

$live = $null
$liveThrew = $false
try { $live = Get-GpuVideoEncodePercent -ProcessId $deadPid } catch { $liveThrew = $true }
Assert-That (-not $liveThrew) "对本进程查询不抛异常"
Assert-That ($null -eq $live -or ($live -ge -0.05 -and $live -le 100)) "对本进程的占用在 0..100 之间或为 null（实际：$live）"

# ---- C. 端到端 ----
function Invoke-Batch([string]$Name, [string[]]$ExtraArguments) {
    $sourceDir = Join-Path $WorkDirectory "src-$Name"
    $outputDir = Join-Path $WorkDirectory "out-$Name"
    if (-not (Test-Path -LiteralPath $sourceDir)) { New-Item -ItemType Directory -Force -Path $sourceDir | Out-Null }
    $params = @{
        InputPath    = $sourceDir
        OutputPath   = $outputDir
        LogDirectory = (Join-Path $WorkDirectory "logs-$Name")
        Profile      = "live"
        Preset       = "veryfast"
    }
    foreach ($argument in $ExtraArguments) {
        $parts = $argument -split "=", 2
        if ($parts.Count -eq 2) { $params[$parts[0]] = $parts[1] } else { $params[$parts[0]] = $true }
    }
    $summary = & $compress @params | Where-Object { $null -ne $_ -and $_.PSObject.Properties["kind"] -and $_.kind -eq "batch-summary" } | Select-Object -Last 1
    return [pscustomobject]@{ Summary = $summary; OutputDir = $outputDir; LogDirectory = (Join-Path $WorkDirectory "logs-$Name") }
}

$shortSrc = Join-Path $WorkDirectory "src-off"
New-Item -ItemType Directory -Force -Path $shortSrc | Out-Null
& $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i "testsrc2=size=640x360:rate=25:duration=6" -f lavfi -i "sine=frequency=440:duration=6" -c:v libx264 -preset veryfast -crf 28 -pix_fmt yuv420p -c:a aac -b:a 64k (Join-Path $shortSrc "off.mp4")

$off = Invoke-Batch -Name "off" -ExtraArguments @()
Assert-That ($null -ne $off.Summary) "默认批次跑完并给出 batch-summary"
Assert-That ($off.Summary.gpuUtilObserve -eq $false -and $off.Summary.gpuUtilWatchdog -eq $false) "默认两个开关都是关"
Assert-That ($off.Summary.gpuUtilDownshift -eq $false -and $off.Summary.gpuUtilDownshiftCount -eq 0 -and $off.Summary.gpuUtilDownshiftSteps -eq 0) "默认不降档（字段为假、级数 0、次数 0）"
$offEvents = Join-Path $off.LogDirectory (Get-ChildItem -LiteralPath $off.LogDirectory -Filter "events-*.jsonl" | Select-Object -First 1).Name
Assert-That (-not (Select-String -LiteralPath $offEvents -Pattern "gpu-util-watchdog-armed" -Quiet)) "默认不装看门狗（事件流里没有 armed）"

# 观测模式：30 秒 720p + 间隔 15 秒，保证编码时长跨过第一拍。
$longSrc = Join-Path $WorkDirectory "src-observe"
New-Item -ItemType Directory -Force -Path $longSrc | Out-Null
& $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i "testsrc2=size=1280x720:rate=30:duration=30" -f lavfi -i "sine=frequency=440:duration=30" -c:v libx264 -preset ultrafast -crf 20 -pix_fmt yuv420p -c:a aac -b:a 96k (Join-Path $longSrc "observe.mp4")

# 必须走 CPU 编码：这台机器走 AMF 时 720p 能到 650 FPS，30 秒样片 2 秒就编完，永远等不到 15 秒那一拍。
$observe = Invoke-Batch -Name "observe" -ExtraArguments @("GpuUtilObserve", "GpuUtilPollSeconds=15", "Encoder=x265", "Preset=slow")
Assert-That ($observe.Summary.gpuUtilObserve -eq $true -and $observe.Summary.gpuUtilWatchdog -eq $false) "观测模式只开观测开关"
Assert-That ($observe.Summary.gpuUtilSampleCount -ge 1) "编码循环里按间隔真的采到了数（$($observe.Summary.gpuUtilSampleCount) 次）"
Assert-That ($observe.Summary.gpuUtilPauseCount -eq 0 -and $observe.Summary.gpuUtilHighCount -eq 0) "只观测时从未挂起（越线计数 $($observe.Summary.gpuUtilHighCount) 也是 0，纯 CPU 编码）"
$produced = @(Get-ChildItem -LiteralPath $observe.OutputDir -Recurse -File -Filter "*.mp4")
Assert-That ($produced.Count -eq 1 -and $observe.Summary.exitCode -eq 0) "只观测不影响产物与退出码"

# 参数越界：启动即拒，不进编码。
$badRun = & pwsh -NoProfile -File $compress -InputPath $shortSrc -OutputPath (Join-Path $WorkDirectory "out-bad") -GpuUtilMaxPercent 40 2>&1
Assert-That ($LASTEXITCODE -ne 0) "阈值 40% 越界被拒（退出码 $LASTEXITCODE）"
$badPoll = & pwsh -NoProfile -File $compress -InputPath $shortSrc -OutputPath (Join-Path $WorkDirectory "out-bad2") -GpuUtilPollSeconds 10 2>&1
Assert-That ($LASTEXITCODE -ne 0) "采样间隔 10 秒越界被拒（退出码 $LASTEXITCODE）"

# 降档依赖占用数据：没开观测/节流却要降档，等于开了个永远不生效的开关，必须启动即拒。
$badDownshift = & pwsh -NoProfile -File $compress -InputPath $shortSrc -OutputPath (Join-Path $WorkDirectory "out-bad3") -GpuUtilDownshift 2>&1
Assert-That ($LASTEXITCODE -ne 0 -and ($badDownshift -join "`n") -match "GpuUtilDownshift") "只开 -GpuUtilDownshift 被拒（退出码 $LASTEXITCODE）"

if (-not $KeepWorkDirectory) { Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue }

# V3.29.108：PDH 的"样本数据无效"是瞬时错误，必须就地重试，而不是让这一拍作废
# （真机节流实测碰到过：一次失败就整文件放弃利用率判定）。用同名函数盖住 cmdlet 来注入。
# 这两条必须放在最后：引擎在本进程里跑，盖住的 Get-Counter 会影响它。
$global:FbeCounterCalls = 0
function global:Get-Counter {
    param([Parameter(ValueFromRemainingArguments)][object[]]$Rest)
    $global:FbeCounterCalls++
    if ($global:FbeCounterCalls -lt 3) { throw "其中一个性能计数器样本中的数据无效" }
    return [pscustomobject]@{ CounterSamples = @() }
}
$retried = $null
$retryThrew = $false
try { $retried = Get-GpuVideoEncodePercent -ProcessId $deadPid } catch { $retryThrew = $true }
Remove-Item function:global:Get-Counter -ErrorAction SilentlyContinue
Assert-That (-not $retryThrew -and $null -eq $retried -and $global:FbeCounterCalls -eq 3) "瞬时无效样本会重试（第 3 次成功即返回，调用 $global:FbeCounterCalls 次）"

$global:FbeCounterCalls = 0
function global:Get-Counter {
    param([Parameter(ValueFromRemainingArguments)][object[]]$Rest)
    $global:FbeCounterCalls++
    throw "其中一个性能计数器样本中的数据无效"
}
$allFailThrew = $false
$allFailMessage = ""
try { $null = Get-GpuVideoEncodePercent -ProcessId $deadPid } catch { $allFailThrew = $true; $allFailMessage = $_.Exception.Message }
Remove-Item function:global:Get-Counter -ErrorAction SilentlyContinue
Assert-That ($allFailThrew -and $global:FbeCounterCalls -eq 3 -and $allFailMessage -like '*样本中的数据无效*') "连续三次失败才抛，且抛的是原始异常（调用 $global:FbeCounterCalls 次）"

Write-Host ""
Write-Host "利用率限载检验：PASS $assertions / FAIL 0（共 $assertions 项）"
