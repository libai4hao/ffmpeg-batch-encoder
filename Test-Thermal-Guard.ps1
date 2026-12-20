#Requires -Version 7.0
# TEST-COUNT: 41
# 温控守门回归（V3.16.2；V3.29.96 补编码中实时温控）。
#
# 三段：
#   A. 单元：Get-HottestTemperatureField 的取值规则——一个 JSON 里同时有 cpu_c 和 hotspot_c 时
#      必须取最热的那个，缺字段跳过而不是当 0 ℃，字符串数字也要认。规则抽成纯函数正是为了这
#      一段能在秒级跑完、不用等传感器。
#   B. 端到端（文件之间）：用一个会自变的探针桩跑真实批次。先热后凉 → thermal-pause 再 thermal-resume，
#      两个文件都 SUCCESS、退出码 0；探针完全不可读且 -ThermalRequireSensor → 停机、只处理第一个
#      文件、退出码 1。这条路径是"夜里没人看着"的全部意义所在，必须真跑。
#   C. 端到端（编码中，-ThermalWatchdog）：开编之后一直热 → 冻住 ffmpeg、超过挂起上限才终止本次
#      编码且不留产物/残件；热一次再回落 → 恢复并正常发布；开编前读不到温度且硬保护 → 不盲跑；
#      只开开关不给阈值 → 启动即拒绝。判定依据是结果（FAILED/无产物）而不是日志措辞：3 秒样片
#      正常编码只要 1 秒左右，没真冻住进程它会在挂起上限之前就成功。

[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-thermal-test-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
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

# ---- A. 取值规则（AST 抽取纯函数，不启动批处理） ----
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
. ([scriptblock]::Create((Get-FunctionText $compress "Convert-ToInvariantDouble")))
. ([scriptblock]::Create((Get-FunctionText $compress "Get-HottestTemperatureField")))

$twoSensors = '{"cpu_c": 95, "hotspot_c": 30.5}' | ConvertFrom-Json
$picked = Get-HottestTemperatureField -Parsed $twoSensors -Fields @("hotspot_c", "cpu_c")
Assert-That ($null -ne $picked -and $picked.Celsius -eq 95 -and $picked.Field -eq "cpu_c") "两路传感器取最热（cpu 95 > hotspot 30.5）"
$picked = Get-HottestTemperatureField -Parsed $twoSensors -Fields @("hotspot_c")
Assert-That ($null -ne $picked -and $picked.Celsius -eq 30.5) "只点名 hotspot_c 时只读它"
$picked = Get-HottestTemperatureField -Parsed ('{"cpu_c": "88.5"}' | ConvertFrom-Json) -Fields @("cpu_c")
Assert-That ($null -ne $picked -and $picked.Celsius -eq 88.5) "字符串数字按数值解析"
Assert-That ($null -eq (Get-HottestTemperatureField -Parsed ('{}' | ConvertFrom-Json) -Fields @("cpu_c", "hotspot_c"))) "字段全缺时返回 null（不当成 0 ℃）"
Assert-That ($null -eq (Get-HottestTemperatureField -Parsed ('{"cpu_c": 0}' | ConvertFrom-Json) -Fields @("cpu_c"))) "读数 0 视为缺失（探针读不到常给 0）"
Assert-That ($null -eq (Get-HottestTemperatureField -Parsed ('{"cpu_c": 70}' | ConvertFrom-Json) -Fields @())) "字段列表为空时返回 null"

# ---- B. 端到端 ----
$sourceDir = Join-Path $WorkDirectory "source"
New-Item -ItemType Directory -Force -Path $sourceDir | Out-Null
foreach ($name in @("a.mp4", "b.mp4")) {
    & $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i "testsrc2=size=640x360:rate=25:duration=3" -f lavfi -i "sine=frequency=440:duration=3" -c:v libx264 -preset veryfast -crf 28 -pix_fmt yuv420p -c:a aac -b:a 64k (Join-Path $sourceDir $name)
}
$pwsh = (Get-Process -Id $PID).Path

# 探针桩：第一次报 95 ℃（CPU 很热、GPU 凉），之后报 45 ℃。数值写死 JSON，走真实探针路径。
$stubDir = Join-Path $WorkDirectory "stub"
New-Item -ItemType Directory -Force -Path $stubDir | Out-Null
$counterFile = Join-Path $stubDir "calls.txt"
$stub = Join-Path $stubDir "sensor.ps1"
@'
param([string]$CounterFile)
$n = 0
if (Test-Path -LiteralPath $CounterFile) { $n = [int](Get-Content -LiteralPath $CounterFile -Raw) }
$n++
Set-Content -LiteralPath $CounterFile -Value $n -Encoding ascii
if ($n -le 1) { '{"cpu_c": 95.0, "hotspot_c": 30.0}' } else { '{"cpu_c": 45.0, "hotspot_c": 28.0}' }
'@ | Set-Content -LiteralPath $stub -Encoding utf8BOM

function Invoke-Batch([string]$OutputDir, [hashtable]$Extra) {
    $params = @{
        InputPath = $sourceDir; OutputPath = $OutputDir; LogDirectory = (Join-Path $OutputDir "_logs"); Profile = "live"; Preset = "veryfast"
        NoProgress = $true; ThermalPollSeconds = 1; ThermalMaxWaitMinutes = 2
        Encoder = "x265"; MinGainPercent = 0; EstimateSampleSeconds = 0
    }
    foreach ($k in $Extra.Keys) { $params[$k] = $Extra[$k] }
    $summary = & $compress @params | Where-Object { $null -ne $_ -and $_.PSObject.Properties["kind"] -and $_.kind -eq "batch-summary" } | Select-Object -Last 1
    # A batch halted before its first file never writes a CSV; that is allowed here.
    $rows = if (Test-Path -LiteralPath $summary.report) { @(Import-Csv -LiteralPath $summary.report) } else { @() }
    return [pscustomobject]@{ Summary = $summary; Rows = @($rows); OutputDir = $OutputDir }
}

$testSucceeded = $false
try {
    $out1 = Join-Path $WorkDirectory "out-resume"
    $case1 = Invoke-Batch $out1 @{
        ThermalMaxC = 85
        ThermalJsonField = "hotspot_c,cpu_c"
        ThermalProbeCommand = $pwsh
        ThermalProbeArguments = @("-NoProfile", "-File", $stub, $counterFile)
        ThermalRequireSensor = $true
    }
    Assert-That ($case1.Rows.Count -eq 2 -and @($case1.Rows | Where-Object Status -eq "SUCCESS").Count -eq 2) "热后回落：两个文件都完成（$($case1.Rows.Count) 行）"
    Assert-That ($case1.Summary.thermalPauseCount -ge 1) "summary 记录了暂停次数（$($case1.Summary.thermalPauseCount)）"
    Assert-That (-not [bool]$case1.Summary.thermalHalted) "回落之后没有停机"
    Assert-That ($case1.Summary.exitCode -eq 0) "退出码 0"
    $events = @(Get-ChildItem -LiteralPath (Join-Path $out1 "_logs") -Filter "events-*.jsonl" | ForEach-Object { Get-Content -LiteralPath $_.FullName })
    $pause = @($events | Where-Object { $_ -match '"event":"thermal-pause"' })
    $resume = @($events | Where-Object { $_ -match '"event":"thermal-resume"' })
    Assert-That ($pause.Count -eq 1) "发出一条 thermal-pause"
    Assert-That ($resume.Count -eq 1) "发出一条 thermal-resume"
    # 这条是本次修复的核心：JSON 里 hotspot 只有 30 ℃，只守 GPU 的旧实现根本不会暂停。
    Assert-That ($pause[0] -match '"celsius":\s*95' -and $pause[0] -match 'probe:cpu_c') "暂停读数是 CPU 的 95 ℃（不是 hotspot 的 30 ℃）"

    $out2 = Join-Path $WorkDirectory "out-halt"
    $case2 = Invoke-Batch $out2 @{
        ThermalMaxC = 85
        ThermalJsonField = "cpu_c"
        ThermalProbeCommand = $pwsh
        ThermalProbeArguments = @("-NoProfile", "-File", (Join-Path $WorkDirectory "no-such-sensor.ps1"))
        ThermalRequireSensor = $true
    }
    Assert-That ([bool]$case2.Summary.thermalHalted) "传感器不可读 + -ThermalRequireSensor：批次停机"
    Assert-That ($case2.Summary.exitCode -eq 1) "停机时退出码 1（计划任务能看出来）"
    Assert-That (@($case2.Rows).Count -eq 0) "停机发生在第一个文件之前，不写任何行"
    $haltEvents = @(Get-ChildItem -LiteralPath (Join-Path $out2 "_logs") -Filter "events-*.jsonl" | ForEach-Object { Get-Content -LiteralPath $_.FullName } | Where-Object { $_ -match '"event":"thermal-sensor-missing-halt"' })
    Assert-That ($haltEvents.Count -eq 1) "发出一条 thermal-sensor-missing-halt"

    # ---- C. 编码中实时温控（-ThermalWatchdog）：挂起 / 恢复 / 中止 ----
    # 和段 B 的区别：段 B 的暂停发生在文件之间（Wait-ThermalHeadroom 把整个批次停下来），
    # 这里要验的是「已经开始编码之后」那条路径——冻住 ffmpeg 而不是杀进程，回落到阈值以下
    # 再恢复，挂起太久才终止本次编码。三个桩都先报一拍凉，让文件边界检查放行。
    # C 段需要一段「编码够久」的素材：段 B 的 3 秒 640x360 片子单次编码不到 1 秒，看门狗还没采到
    # 第一拍就已经收工，测不到挂起。10 秒 720p 大约编码 6~8 秒，能覆盖「采样 → 挂起 → 超时」。
    $heavySource = Join-Path $sourceDir "heavy.mp4"
    & $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i "testsrc2=size=1280x720:rate=25:duration=10" -f lavfi -i "sine=frequency=330:duration=10" -c:v libx264 -preset veryfast -crf 28 -pix_fmt yuv420p -c:a aac -b:a 64k $heavySource

    $counterHot = Join-Path $stubDir "calls-hot.txt"
    $stubHot = Join-Path $stubDir "sensor-hot.ps1"
    @'
param([string]$CounterFile)
$n = 0
if (Test-Path -LiteralPath $CounterFile) { $n = [int](Get-Content -LiteralPath $CounterFile -Raw) }
$n++
Set-Content -LiteralPath $CounterFile -Value $n -Encoding ascii
if ($n -le 1) { '{"cpu_c": 45.0}' } else { '{"cpu_c": 95.0}' }
'@ | Set-Content -LiteralPath $stubHot -Encoding utf8BOM

    $counterDip = Join-Path $stubDir "calls-dip.txt"
    $stubDip = Join-Path $stubDir "sensor-dip.ps1"
    @'
param([string]$CounterFile)
$n = 0
if (Test-Path -LiteralPath $CounterFile) { $n = [int](Get-Content -LiteralPath $CounterFile -Raw) }
$n++
Set-Content -LiteralPath $CounterFile -Value $n -Encoding ascii
if ($n -eq 2) { '{"cpu_c": 95.0}' } else { '{"cpu_c": 45.0}' }
'@ | Set-Content -LiteralPath $stubDip -Encoding utf8BOM

    $counterGone = Join-Path $stubDir "calls-gone.txt"
    $stubGone = Join-Path $stubDir "sensor-gone.ps1"
    @'
param([string]$CounterFile)
$n = 0
if (Test-Path -LiteralPath $CounterFile) { $n = [int](Get-Content -LiteralPath $CounterFile -Raw) }
$n++
Set-Content -LiteralPath $CounterFile -Value $n -Encoding ascii
if ($n -le 1) { '{"cpu_c": 45.0}' } else { exit 3 }
'@ | Set-Content -LiteralPath $stubGone -Encoding utf8BOM

    function Get-Events([string]$OutputDir) {
        return @(Get-ChildItem -LiteralPath (Join-Path $OutputDir "_logs") -Filter "events-*.jsonl" -ErrorAction SilentlyContinue | ForEach-Object { Get-Content -LiteralPath $_.FullName })
    }
    function Get-Products([string]$OutputDir) {
        return @(Get-ChildItem -LiteralPath $OutputDir -Filter "*.mp4" -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike "*.partial.*" })
    }
    function Get-Partials([string]$OutputDir) {
        return @(Get-ChildItem -LiteralPath $OutputDir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "*.partial*" })
    }

    # C1：编码中一直热 → 挂起，超过 -ThermalWatchdogMaxPauseSeconds 后终止本次编码。
    # 断言「真的挂住了」的关键不是日志文字，而是结果：3 秒 640x360 的片子单次编码只要 1 秒左右，
    # 若只是记日志没冻进程，它会在 5 秒上限之前正常结束并 SUCCESS。
    $out3 = Join-Path $WorkDirectory "out-encode-abort"
    $case3 = Invoke-Batch $out3 @{
        InputPath = $heavySource
        ThermalMaxC = 85
        ThermalJsonField = "cpu_c"
        ThermalWatchdog = $true
        ThermalWatchdogPollSeconds = 1
        ThermalWatchdogMaxPauseSeconds = 5
        ThermalProbeCommand = $pwsh
        ThermalProbeArguments = @("-NoProfile", "-File", $stubHot, $counterHot)
    }
    Assert-That ($case3.Rows.Count -eq 1 -and @($case3.Rows | Where-Object Status -eq "FAILED").Count -eq 1) "编码中超时：该文件 FAILED（$($case3.Rows.Count) 行）"
    Assert-That ($case3.Summary.thermalEncodePauseCount -ge 1) "summary 记录了编码中挂起次数（$($case3.Summary.thermalEncodePauseCount)）"
    Assert-That ($case3.Summary.thermalEncodeAbortCount -ge 1) "summary 记录了编码中终止次数（$($case3.Summary.thermalEncodeAbortCount)）"
    Assert-That ($case3.Summary.exitCode -eq 1) "退出码 1"
    Assert-That (-not [bool]$case3.Summary.thermalHalted) "编码中终止不算整批停机（下一个文件仍可继续）"
    $events3 = Get-Events $out3
    Assert-That (@($events3 | Where-Object { $_ -match '"event":"thermal-encode-pause"' }).Count -ge 1) "发出一条 thermal-encode-pause"
    Assert-That (@($events3 | Where-Object { $_ -match '"event":"thermal-encode-abort"' }).Count -ge 1) "发出一条 thermal-encode-abort"
    Assert-That (@(Get-Products $out3).Count -eq 0) "中止后没有发布任何产物"
    Assert-That (@(Get-Partials $out3).Count -eq 0) "中止后没有留下 .partial 残件"

    # C2：编码中热一次再回落 → 恢复编码并正常发布（挂起不是杀进程的全部意义）。
    $out4 = Join-Path $WorkDirectory "out-encode-resume"
    $case4 = Invoke-Batch $out4 @{
        InputPath = $heavySource
        ThermalMaxC = 85
        ThermalJsonField = "cpu_c"
        ThermalWatchdog = $true
        ThermalWatchdogPollSeconds = 1
        ThermalWatchdogMaxPauseSeconds = 60
        ThermalProbeCommand = $pwsh
        ThermalProbeArguments = @("-NoProfile", "-File", $stubDip, $counterDip)
    }
    Assert-That ($case4.Rows.Count -eq 1 -and @($case4.Rows | Where-Object Status -eq "SUCCESS").Count -eq 1) "编码中挂起后回落：文件完成"
    Assert-That ($case4.Summary.thermalEncodePauseCount -ge 1 -and $case4.Summary.thermalEncodeAbortCount -eq 0) "挂起一次、没有中止（pause=$($case4.Summary.thermalEncodePauseCount) abort=$($case4.Summary.thermalEncodeAbortCount)）"
    Assert-That ($case4.Summary.exitCode -eq 0) "退出码 0"
    $events4 = Get-Events $out4
    Assert-That (@($events4 | Where-Object { $_ -match '"event":"thermal-encode-resume"' }).Count -ge 1) "发出一条 thermal-encode-resume"
    Assert-That (@(Get-Partials $out4).Count -eq 0) "正常发布后没有 .partial 残件"
    Assert-That ([bool]$case4.Summary.thermalWatchdog -eq $true -and $case4.Summary.thermalWatchdogPollSeconds -eq 1) "summary 记下看门狗开关与采样间隔"

    # C3：编码开始后才发现读不到温度，且 -ThermalRequireSensor → 文件不开始编码（不盲跑）。
    $out5 = Join-Path $WorkDirectory "out-encode-sensor-gone"
    $case5 = Invoke-Batch $out5 @{
        InputPath = $heavySource
        ThermalMaxC = 85
        ThermalJsonField = "cpu_c"
        ThermalWatchdog = $true
        ThermalRequireSensor = $true
        ThermalWatchdogPollSeconds = 1
        ThermalProbeCommand = $pwsh
        ThermalProbeArguments = @("-NoProfile", "-File", $stubGone, $counterGone)
    }
    Assert-That ($case5.Rows.Count -eq 1 -and @($case5.Rows | Where-Object Status -eq "FAILED").Count -eq 1) "编码前读不到温度 + 硬保护：文件 FAILED"
    $events5 = Get-Events $out5
    Assert-That (@($events5 | Where-Object { $_ -match '"event":"thermal-encode-sensor-missing-halt"' }).Count -eq 1) "发出一条 thermal-encode-sensor-missing-halt"
    Assert-That (@(Get-Partials $out5).Count -eq 0 -and @(Get-Products $out5).Count -eq 0) "没有开始编码，也就没有产物与 .partial"

    # C4：开关挂着但阈值是 0 —— 配置错误必须在扫盘/编码之前就被拒绝，不能每个文件各失败一次。
    $threw = $false
    $threwMessage = ""
    try {
        [void](Invoke-Batch (Join-Path $WorkDirectory "out-no-threshold") @{
            InputPath = $heavySource
            ThermalWatchdog = $true
            ThermalProbeCommand = $pwsh
            ThermalProbeArguments = @("-NoProfile", "-File", $stub, $counterFile)
        })
    } catch {
        $threw = $true
        $threwMessage = $_.Exception.Message
    }
    Assert-That ($threw -and $threwMessage -match "ThermalMaxC") "只给 -ThermalWatchdog 不给 -ThermalMaxC：启动即拒绝并点名 ThermalMaxC"

    # C5（V3.29.122）：温控与 GpuUtilWatchdog 同开。V3.29.121 及之前，引擎启用利用率看门狗会
    # 点源 Measure-Gpu-Counters.ps1 -LibraryOnly，其参数块里的 ThermalProbeCommand /
    # ThermalProbeArguments / ThermalJsonField 默认值把已绑定的引擎温控参数覆盖成空——探针
    # 一次都不被调，批次级检查直接报 sensor-missing。断言修复后探针真的被调用且批次正常。
    $counterC5 = Join-Path $stubDir "calls-c5.txt"
    $stubC5 = Join-Path $stubDir "sensor-c5.ps1"
    @'
param([string]$CounterFile)
$n = 0
if (Test-Path -LiteralPath $CounterFile) { $n = [int](Get-Content -LiteralPath $CounterFile -Raw) }
$n++
Set-Content -LiteralPath $CounterFile -Value $n -Encoding ascii
'{"cpu_c": 45.0}'
'@ | Set-Content -LiteralPath $stubC5 -Encoding utf8BOM
    $outC5 = Join-Path $WorkDirectory "out-thermal-plus-gpuutil"
    $caseC5 = Invoke-Batch $outC5 @{
        InputPath = $heavySource
        ThermalMaxC = 85
        ThermalJsonField = "cpu_c"
        ThermalWatchdog = $true
        ThermalWatchdogPollSeconds = 1
        ThermalProbeCommand = $pwsh
        ThermalProbeArguments = @("-NoProfile", "-File", $stubC5, $counterC5)
        GpuUtilWatchdog = $true
        GpuUtilMaxPercent = 99
        GpuUtilPollSeconds = 15
        GpuUtilDutyOffSeconds = 5
        GpuUtilDutyOnSeconds = 5
    }
    $probeCallsC5 = if (Test-Path -LiteralPath $counterC5) { [int](Get-Content -LiteralPath $counterC5 -Raw) } else { 0 }
    Assert-That ($probeCallsC5 -ge 1) "双守护同开：温控探针被真的调用（调用 $probeCallsC5 次）"
    Assert-That ($caseC5.Rows.Count -eq 1 -and @($caseC5.Rows | Where-Object Status -eq "SUCCESS").Count -eq 1) "双守护同开：文件正常完成（修复前此组合报 thermal-sensor-missing）"
    Assert-That ($caseC5.Summary.exitCode -eq 0) "双守护同开：退出码 0"
    $eventsC5 = Get-Events $outC5
    Assert-That (@($eventsC5 | Where-Object { $_ -match 'sensor-missing' }).Count -eq 0) "双守护同开：事件流里没有 sensor-missing"
    Assert-That (@(Get-Partials $outC5).Count -eq 0) "双守护同开：无 .partial 残件"

    $testSucceeded = $true
    Write-Host "温控守门回归通过：$assertions 项断言（多传感器取最热 / 热后回落继续 / 传感器缺失硬停且退出码 1 / 编码中挂起恢复、挂起超时终止且不留残件 / 缺阈值启动即拒绝 / 双守护同开探针不丢）。"
}
finally {
    if ($testSucceeded -and -not $KeepWorkDirectory) {
        Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
    } elseif (-not $testSucceeded) {
        Write-Warning "测试未通过，保留现场：$WorkDirectory"
    }
}
