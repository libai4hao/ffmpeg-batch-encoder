#Requires -Version 7.0
# Unit test for multi-point estimate sampling. No FFmpeg: the two decisions that made the old
# head-only probe unreliable are pure math — where to seek, and how to combine the windows.
# 1) one window can land on an intro card (flat, tiny output) or an action scene (huge output),
#    so the projection must come from a median, not from whichever scene happened to be at 0:00;
# 2) sampling must never cost more than the encode it is estimating, so short clips fall back to
#    one point instead of three.
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$compress = Join-Path $PSScriptRoot "Compress-Video.ps1"
if (-not (Test-Path -LiteralPath $compress -PathType Leaf)) { throw "找不到主程序：$compress" }

function Get-FunctionText([string]$Path, [string]$Name) {
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name }, $true) | Select-Object -First 1
    if (-not $fn) { throw "找不到函数：$Name" }
    return $fn.Extent.Text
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

# --- 短片段：采样不能比编码还贵，降为单点 ---
$short = Get-EstimateSampleOffsets -DurationSeconds 30 -SampleSeconds 2 -Points 3
Assert-That ($short.Points -eq 1) "30 秒短片应降为 1 点（3 窗口占 20% 时长），实际 $($short.Points)"
Assert-That ($short.Reduced) "降级时应标记 Reduced，日志才能解释为什么只采了一个点"
$fiveMin = Get-EstimateSampleOffsets -DurationSeconds 300 -SampleSeconds 8 -Points 3
Assert-That ($fiveMin.Points -eq 1) "5 分钟片段 3×8 秒超过 5% 预算，应降为 1 点，实际 $($fiveMin.Points)"
$eightMin = Get-EstimateSampleOffsets -DurationSeconds 480 -SampleSeconds 8 -Points 3
Assert-That ($eightMin.Points -eq 3) "8 分钟片段恰好够 3 点（24 秒 = 5%），实际 $($eightMin.Points)"

# --- 退化输入 ---
Assert-That ((Get-EstimateSampleOffsets -DurationSeconds 0 -SampleSeconds 8 -Points 3).Points -eq 0) "时长 0 应返回 0 点"
Assert-That ((Get-EstimateSampleOffsets -DurationSeconds 600 -SampleSeconds 0 -Points 3).Points -eq 0) "采样秒数 0 应返回 0 点"

if ($failures.Count -gt 0) { throw ("断言失败：`n - " + ($failures -join "`n - ")) }
Write-Host "多点采样单测通过：中位数抗单点异常，长片三点分布到 10/50/90%，短片自动降为单点且不越界。（$passed 项断言）" -ForegroundColor Green
