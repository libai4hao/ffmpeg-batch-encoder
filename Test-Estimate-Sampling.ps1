#Requires -Version 7.0
# Unit test for multi-point estimate sampling. No FFmpeg: the two decisions that made the old
# head-only probe unreliable are pure math — where to seek, and how to combine the windows.
# 1) one window can land on an intro card (flat, tiny output) or an action scene (huge output),
#    so the projection must come from a median, not from whichever scene happened to be at 0:00;
# 2) sampling must not cost more than the encode it is estimating; the budget is measured in expected
#    encode time (startup overhead included), not in clip duration;
# 3) V3.29.132（P2-1）：10 分钟以下短片固定降为 1 点（含 30 秒、5/8 分钟），长片才开多点中位数。
[CmdletBinding()]
param()
# TEST-COUNT: 43
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$compress = Join-Path $PSScriptRoot "Compress-Video.ps1"
if (-not (Test-Path -LiteralPath $compress -PathType Leaf)) { throw "找不到主程序：$compress" }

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
. ([scriptblock]::Create((Get-FunctionText $compress "Get-MedianValue")))
. ([scriptblock]::Create((Get-FunctionText $compress "Get-EstimateSampleOffsets")))

$passed = 0
$failures = New-Object System.Collections.Generic.List[string]
function Assert-That([bool]$Condition, [string]$Message) {
    if ($Condition) { $script:passed++ } else { $script:failures.Add($Message) }
}

# --- median ---
Assert-That ((Get-MedianValue -Values @(3.0)) -eq 3.0) "单个值应原样返回"
Assert-That ((Get-MedianValue -Values @(1.0,5.0,3.0)) -eq 3.0) "奇数个应取中间值（与顺序无关）"
Assert-That ((Get-MedianValue -Values @(4.0,2.0,8.0,6.0)) -eq 5.0) "偶数个应取中间两个的平均"
Assert-That ((Get-MedianValue -Values @()) -eq 0.0) "空集合应返回 0"
Assert-That ((Get-MedianValue -Values @(0.0,10.0,0.0)) -eq 10.0) "0 值应被忽略，避免一次失败把中位数拉低"
Assert-That ((Get-MedianValue -Values @(-5.0,7.0,7.0)) -eq 7.0) "负值应被忽略"
# The whole point: one blown-up scene must not drag the projection with it.
Assert-That ((Get-MedianValue -Values @(0.4,9.0,0.5)) -eq 0.5) "单个异常点不应主导中位数"

# --- offsets: 10 分钟以上长片开三点 ---
$long = Get-EstimateSampleOffsets -DurationSeconds 600 -SampleSeconds 8 -Points 3
Assert-That ($long.Points -eq 3) "600 秒片段应采样 3 点，实际 $($long.Points)"
Assert-That (($long.Percents -join ",") -eq "0.1,0.5,0.9") "3 点位置应为 10%/50%/90%，实际 $($long.Percents -join ",")"
Assert-That (($long.Offsets -join ",") -eq "56,296,536") "600 秒/8 秒窗口的偏移应为 56,296,536，实际 $($long.Offsets -join ",")"
Assert-That (-not $long.Reduced) "长片不应触发降级"
Assert-That (-not $long.ShortClipCapped) "600 秒及以上不触发短片降档"

$two = Get-EstimateSampleOffsets -DurationSeconds 600 -SampleSeconds 8 -Points 2
Assert-That (($two.Percents -join ",") -eq "0.2,0.8") "2 点位置应为 20%/80%，实际 $($two.Percents -join ",")"

$one = Get-EstimateSampleOffsets -DurationSeconds 600 -SampleSeconds 8 -Points 1
Assert-That (($one.Offsets -join ",") -eq "0") "单点仍从片头开始，保持旧行为"

$five = Get-EstimateSampleOffsets -DurationSeconds 7200 -SampleSeconds 8 -Points 5
Assert-That ($five.Points -eq 5) "2 小时片段允许 5 点（预算 360 秒）"
Assert-That (($five.Percents -join ",") -eq "0.05,0.25,0.5,0.75,0.95") "5 点位置应为 5/25/50/75/95%，实际 $($five.Percents -join ",")"

# --- 窗口必须完全落在片内 ---
foreach ($duration in @(600.0, 1200.0, 180.0)) {
    $plan = Get-EstimateSampleOffsets -DurationSeconds $duration -SampleSeconds 8 -Points 3
    $window = [math]::Min(8.0, $duration)
    foreach ($offset in $plan.Offsets) {
        Assert-That (($offset -ge 0) -and (($offset + $window) -le ($duration + 0.001))) "$duration 秒片段出现越界窗口：offset=$offset window=$window"
    }
    $sorted = @($plan.Offsets | Sort-Object)
    Assert-That (($sorted -join ",") -eq ($plan.Offsets -join ",")) "$duration 秒片段的偏移应递增"
}

# --- 短片：V3.29.132 起 10 分钟以下固定降为 1 点（媒体预算与成本闸门仍兜底） ---
$short = Get-EstimateSampleOffsets -DurationSeconds 30 -SampleSeconds 2 -Points 3
Assert-That ($short.Points -eq 1) "30 秒短片应降为 1 点，实际 $($short.Points)"
Assert-That ($short.Reduced -and $short.ShortClipCapped) "短片降级应同时标记 Reduced 与 ShortClipCapped"
Assert-That (($short.Offsets[-1] + 2) -le 30.001) "短片窗口仍须落在片内"
$fiveMin = Get-EstimateSampleOffsets -DurationSeconds 300 -SampleSeconds 8 -Points 3
Assert-That ($fiveMin.Points -eq 1) "5 分钟片段应降为 1 点，实际 $($fiveMin.Points)"
$eightMin = Get-EstimateSampleOffsets -DurationSeconds 480 -SampleSeconds 8 -Points 3
Assert-That ($eightMin.Points -eq 1) "8 分钟片段应降为 1 点，实际 $($eightMin.Points)"
$justUnderTenMin = Get-EstimateSampleOffsets -DurationSeconds 599 -SampleSeconds 8 -Points 5
Assert-That ($justUnderTenMin.Points -eq 1 -and $justUnderTenMin.ShortClipCapped) "599 秒即使请求 5 点也应降为 1 点并标记 ShortClipCapped，实际 $($justUnderTenMin.Points)"
$overrideShort = Get-EstimateSampleOffsets -DurationSeconds 300 -SampleSeconds 8 -Points 3 -ShortClipThresholdSeconds 0
Assert-That ($overrideShort.Points -eq 3 -and -not $overrideShort.ShortClipCapped) "阈值设 0 可关闭短片降档，实际 $($overrideShort.Points)"
$tenSeconds = Get-EstimateSampleOffsets -DurationSeconds 10 -SampleSeconds 8 -Points 3
Assert-That ($tenSeconds.Points -eq 1) "10 秒片段 8 秒窗口超过 15% 预算，仍应降为 1 点，实际 $($tenSeconds.Points)"
$fraction = Get-EstimateSampleOffsets -DurationSeconds 900 -SampleSeconds 8 -Points 3 -MaxSampleFraction 0.01
Assert-That ($fraction.Points -eq 1 -and -not $fraction.ShortClipCapped) "长片显式收紧到 1% 预算时仍应回到单点，实际 $($fraction.Points)"

# --- 成本闸门：按"预计编码耗时占比"而不是"片长占比"决定要不要再采一点 ---
. ([scriptblock]::Create((Get-FunctionText $compress "Test-EstimateSampleCostBudget")))
# 30 秒片、30x：整片约 1s，加 0.2s 启动；采到第 2 点后累计 0.53s，再要一点就超过半数编码耗时 → 收手。
Assert-That (Test-EstimateSampleCostBudget -ElapsedSoFarSeconds 0.267 -OverheadSeconds 0.2 -WindowSeconds 2 -ProjectedSpeed 30 -DurationSeconds 30) "第一点之后还应允许再采一点"
Assert-That (-not (Test-EstimateSampleCostBudget -ElapsedSoFarSeconds 0.53 -OverheadSeconds 0.2 -WindowSeconds 2 -ProjectedSpeed 30 -DurationSeconds 30)) "极快编码的短片在第二点后应停止继续采样"
# 同样开销放到 5 分钟片上：整片 10s，三点才 1.4s → 继续。
Assert-That (Test-EstimateSampleCostBudget -ElapsedSoFarSeconds 0.27 -OverheadSeconds 0.2 -WindowSeconds 2 -ProjectedSpeed 30 -DurationSeconds 300) "同样开销在长片上占比很小，应继续采样"
# x265 slow 级（0.8x）：整片 375s，采样成本可忽略。
Assert-That (Test-EstimateSampleCostBudget -ElapsedSoFarSeconds 3.0 -OverheadSeconds 0.9 -WindowSeconds 8 -ProjectedSpeed 0.8 -DurationSeconds 300) "慢编码器应允许采满"
# 速度未知（首点失败）时不阻塞后续尝试。
Assert-That (Test-EstimateSampleCostBudget -ElapsedSoFarSeconds 1.0 -OverheadSeconds 0.2 -WindowSeconds 2 -ProjectedSpeed 0 -DurationSeconds 30) "速度未知时应继续尝试"
# 启动开销极大而片极短：0.5s 片、2s 窗口、启动 1.2s → 再采一点毫无意义。
Assert-That (-not (Test-EstimateSampleCostBudget -ElapsedSoFarSeconds 1.3 -OverheadSeconds 1.2 -WindowSeconds 2 -ProjectedSpeed 10 -DurationSeconds 3)) "启动开销主导时应停止采样"

# --- 退化输入 ---
Assert-That ((Get-EstimateSampleOffsets -DurationSeconds 0 -SampleSeconds 8 -Points 3).Points -eq 0) "时长 0 应返回 0 点"
Assert-That ((Get-EstimateSampleOffsets -DurationSeconds 600 -SampleSeconds 0 -Points 3).Points -eq 0) "采样秒数 0 应返回 0 点"

if ($failures.Count -gt 0) { throw ("断言失败：`n - " + ($failures -join "`n - ")) }
Write-Host "多点采样单测通过：中位数抗单点异常，长片三点分布到 10/50/90%，10 分钟以下短片固定降为 1 点，长片按编码耗时占比给点并受窗口边界约束。（$passed 项断言）" -ForegroundColor Green

