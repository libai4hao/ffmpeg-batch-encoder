#Requires -Version 7.0
# GPU 计数器职责模块拆分边界回归（V3.29.125，P-005 Phase 1）。
#
# Measure-Gpu-Counters.ps1 的函数实现按职责拆到 lib\gpu\*.ps1 后，最容易悄悄回归的是：
#   - 函数漏搬/重复搬/被搬进模块的嵌套作用域（点源后行为会变）；
#   - 模块里出现顶层可执行语句或 param()（点源会执行并可能覆盖入口参数）；
#   - 入口又把函数定义写回来，形成双份实现。
# 本测试只做静态 AST + 装载边界校验，不跑 FFmpeg。
[CmdletBinding()]
param()
# TEST-COUNT: 14

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = $PSScriptRoot
$entryPath = Join-Path $repo 'Measure-Gpu-Counters.ps1'
$moduleDir = Join-Path $repo 'lib\gpu'

# 职责归属基线：新增/移动函数时必须同步这张表与 TEST-COUNT，防止拆分边界无声漂移。
$expectedModules = [ordered]@{
    GpuStats = @('Get-FollowVerdict', 'ConvertFrom-GpuEngineInstanceName', 'Get-GpuEnginePidFilter', 'Get-GpuEngineAggregate', 'Get-GpuSampleStatistics', 'Get-GpuRunStatistics', 'Get-GpuRunFileNames')
    GpuThermal = @('ConvertFrom-HwInfoLabel', 'ConvertFrom-HwInfoSensorBuffer', 'Open-HwInfoSharedMemory', 'Read-HwInfoSnapshot', 'Close-HwInfoSharedMemory', 'Get-HwInfoThermalField', 'Get-GpuThermalSample')
}
$allExpected = @($expectedModules.Values | ForEach-Object { $_ })

$passed = 0
$failures = New-Object System.Collections.Generic.List[string]
function Assert-That([bool]$Condition, [string]$Label, [string]$Detail) {
    if ($Condition) {
        $script:passed++
        Write-Host "[PASS] $Label"
    } else {
        $script:failures.Add("$Label：$Detail")
        Write-Host "[FAIL] $Label — $Detail"
    }
}

function Get-ParsedFile([string]$Path) {
    $tokens = $null; $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$parseErrors)
    return [pscustomobject]@{ Ast = $ast; Errors = @($parseErrors) }
}

$entryExists = Test-Path -LiteralPath $entryPath -PathType Leaf
Assert-That ($entryExists) '入口 / Measure-Gpu-Counters.ps1 存在' "缺少 $entryPath"

$moduleDirExists = Test-Path -LiteralPath $moduleDir -PathType Container
Assert-That ($moduleDirExists) '模块 / lib\gpu 目录存在' "缺少 $moduleDir"

$moduleFiles = if ($moduleDirExists) { @(Get-ChildItem -LiteralPath $moduleDir -Filter '*.ps1' -File | Sort-Object Name) } else { @() }
$actualNames = @($moduleFiles | ForEach-Object { $_.BaseName })
$expectedNames = @($expectedModules.Keys | Sort-Object)
Assert-That (($actualNames -join ',') -eq ($expectedNames -join ',')) '模块 / 文件清单与职责基线一致' ("实际：" + ($actualNames -join ',') + "；预期：" + ($expectedNames -join ','))

$noBom = @()
foreach ($file in $moduleFiles) {
    $bytes = [System.IO.File]::ReadAllBytes($file.FullName)
    if (-not ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)) { $noBom += $file.Name }
}
Assert-That ($moduleFiles.Count -gt 0 -and $noBom.Count -eq 0) '模块 / 全部带 UTF-8 BOM' ("缺 BOM：" + ($noBom -join ', '))

$moduleParseIssues = @()
$moduleTopIssues = @()
$moduleParamIssues = @()
$moduleMappingIssues = @()
$allDefined = @()
foreach ($file in $moduleFiles) {
    $parsed = Get-ParsedFile $file.FullName
    if ($parsed.Errors.Count -gt 0) { $moduleParseIssues += ("{0}: {1}" -f $file.Name, $parsed.Errors[0].Message); continue }
    $top = @($parsed.Ast.EndBlock.Statements)
    $topNonFunc = @($top | Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] })
    if ($topNonFunc.Count -gt 0) { $moduleTopIssues += ("{0} 有 {1} 条顶层非函数语句" -f $file.Name, $topNonFunc.Count) }
    $allFns = @($parsed.Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
    # V3.29.125：Get-ColumnStats 是 Get-GpuRunStatistics 的体内嵌套辅助函数，按设计留在 GpuStats.ps1；只允许这一处嵌套。
    $nestedFns = @($allFns | Where-Object { $_.Parent -isnot [System.Management.Automation.Language.NamedBlockAst] })
    $badNested = @($nestedFns | Where-Object { $_.Name -ne 'Get-ColumnStats' -or $_.Parent -isnot [System.Management.Automation.Language.FunctionDefinitionAst] -or $_.Parent.Name -ne 'Get-GpuRunStatistics' })
    if ($badNested.Count -gt 0 -or ($allFns.Count - $top.Count) -gt 1) { $moduleTopIssues += ("{0} 含非预期嵌套函数定义（顶层 {1} / 全部 {2}）" -f $file.Name, $top.Count, $allFns.Count) }
    if ($null -ne $parsed.Ast.ParamBlock) { $moduleParamIssues += $file.Name }
    $names = @($top | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] } | ForEach-Object { $_.Name })
    $allDefined += $names
    if ($expectedModules.Contains($file.BaseName)) {
        $expectedForFile = @($expectedModules[$file.BaseName] | Sort-Object)
        if ((@($names | Sort-Object) -join ',') -ne ($expectedForFile -join ',')) {
            $moduleMappingIssues += ("{0}: 实际 [{1}] / 预期 [{2}]" -f $file.Name, (@($names | Sort-Object) -join ','), ($expectedForFile -join ','))
        }
    }
}
Assert-That ($moduleParseIssues.Count -eq 0) '模块 / 语法解析零错误' ($moduleParseIssues -join '；')
Assert-That ($moduleTopIssues.Count -eq 0) '模块 / 顶层只有函数定义（无顶层可执行语句；仅允许 Get-GpuRunStatistics 内嵌 Get-ColumnStats）' ($moduleTopIssues -join '；')
Assert-That ($moduleParamIssues.Count -eq 0) '模块 / 无 param() 块（防点源覆盖入口参数）' ("含 param 块：" + ($moduleParamIssues -join ', '))
Assert-That ($moduleMappingIssues.Count -eq 0) '模块 / 每个函数的职责归属与基线一致' ($moduleMappingIssues -join '；')

$dupes = @($allDefined | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
$missing = @($allExpected | Where-Object { $allDefined -notcontains $_ })
$extra = @($allDefined | Where-Object { $allExpected -notcontains $_ } | Sort-Object -Unique)
Assert-That ($dupes.Count -eq 0 -and $missing.Count -eq 0 -and $extra.Count -eq 0 -and $allDefined.Count -eq $allExpected.Count -and $allExpected.Count -eq 14) '函数 / 14 个不丢不重（无跨模块重复定义）' ("重复：" + ($dupes -join ',') + "；缺失：" + ($missing -join ',') + "；多余：" + ($extra -join ',') + "；定义数=$($allDefined.Count)")

$entryParsed = if ($entryExists) { Get-ParsedFile $entryPath } else { $null }
Assert-That ($entryExists -and $entryParsed.Errors.Count -eq 0) '入口 / 语法解析零错误' ($entryParsed.Errors | Select-Object -First 1 | ForEach-Object { $_.Message })

$entryFns = @(if ($entryParsed) { $entryParsed.Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) })
Assert-That ($entryFns.Count -eq 0) '入口 / 不再保留任何函数定义' ("仍定义：" + (@($entryFns | ForEach-Object { $_.Name }) -join ','))

$entryText = if ($entryExists) { Get-Content -LiteralPath $entryPath -Raw } else { '' }
Assert-That ($entryText.Contains('$lib_gpuDir = Join-Path $PSScriptRoot "lib\gpu"') -and $entryText.Contains('Sort-Object Name') -and $entryText.Contains('. $lib_gpuFile.FullName')) '入口 / 声明模块目录、按名排序并顶层点源' '找不到模块点源块'
$gpuIndex = $entryText.IndexOf('$script:EngineOrder = @("3d", "video", "videodecode", "videoencode", "copy")')
$gpuModuleIdx = $entryText.IndexOf('. $lib_gpuFile.FullName')
Assert-That ($gpuIndex -ge 0 -and $gpuModuleIdx -gt $gpuIndex) '入口 / 模块点源位于 $script:EngineOrder 之后' ("engineOrderIdx=$gpuIndex moduleIdx=$gpuModuleIdx")

# 真实装载：按入口同样的顺序点源公共库与全部模块，确认 14 个函数都能解析到真实实现。
$loadIssues = @()
try {
    . (Join-Path $repo "Measure-Gpu-Counters.ps1") -LibraryOnly
} catch {
    $loadIssues += ("装载异常：" + $_.Exception.Message)
}
$resolvedMissing = @()
$resolvedWrongFile = @()
foreach ($name in $allExpected) {
    $cmd = Get-Command -Name $name -CommandType Function -ErrorAction SilentlyContinue
    if (-not $cmd) { $resolvedMissing += $name; continue }
    $filePath = $cmd.ScriptBlock.File
    if (-not $filePath -or ($filePath -notlike '*\gpu\*')) { $resolvedWrongFile += ("{0}={1}" -f $name, $filePath) }
}
Assert-That ($loadIssues.Count -eq 0 -and $resolvedMissing.Count -eq 0 -and $resolvedWrongFile.Count -eq 0) '装载 / 点源后 14 个函数全部可用且来自 lib\gpu' ("异常：" + ($loadIssues -join '；') + "；缺失：" + ($resolvedMissing -join ',') + "；来源异常：" + ($resolvedWrongFile -join ','))

$total = $passed + $failures.Count
Write-Host ""
if ($failures.Count -gt 0) {
    Write-Host ("GPU 模块拆分边界回归：PASS {0} / FAIL {1}（共 {2} 项）" -f $passed, $failures.Count, $total) -ForegroundColor Red
    throw ("断言失败：`n - " + ($failures -join "`n - "))
}
Write-Host ("GPU 模块拆分边界回归：PASS {0} / FAIL 0（共 {1} 项）" -f $passed, $total) -ForegroundColor Green