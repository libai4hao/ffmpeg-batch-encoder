#Requires -Version 7.0
# TEST-COUNT: 5

# Profile consistency regression.
#
# Why this exists: the three profiles (live/movie/mmd) are defined twice in code — $script:Profiles
# in Compress-Video.ps1 and $profiles in Benchmark-Profile.ps1 — plus once as documentation in
# profiles.json. Changing psy-rd in only one place makes the benchmark measure a different encoder
# than the one that archives the library, and the numbers silently stop meaning anything.
#
# The fix chosen over splitting the definitions into a shared data file: keep both scripts
# self-contained (single-file pipeline is a deliberate design choice) and fail this test when the
# three copies drift. Static AST extraction, no FFmpeg needed, so it runs in about a second.

[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$checks = 0
$ErrorActionPreference = "Stop"

$mainScript = Join-Path $PSScriptRoot "Compress-Video.ps1"
$benchmarkScript = Join-Path $PSScriptRoot "Benchmark-Profile.ps1"
$profilesJson = Join-Path $PSScriptRoot "profiles.json"
foreach ($required in @($mainScript, $benchmarkScript, $profilesJson)) {
    $checks++
    if (-not (Test-Path -LiteralPath $required -PathType Leaf)) { throw "找不到文件：$required" }
}

$problems = [System.Collections.Generic.List[string]]::new()

function Add-Problem([string]$Message) {
    $script:problems.Add($Message)
}

function Get-ProfileHashtableAst([string]$Path, [string]$VariableName) {
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$parseErrors)
    $checks++
    if ($parseErrors.Count -gt 0) {
        throw "$(Split-Path -Leaf $Path) 解析失败：$($parseErrors[0].Message)（行 $($parseErrors[0].Extent.StartLineNumber)）"
    }
    $assignment = @($ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
                $node.Left.VariablePath.UserPath -eq $VariableName
            }, $true))
    $checks++
    if ($assignment.Count -ne 1) {
        throw "$(Split-Path -Leaf $Path) 中应当恰好有一处 `$$VariableName 赋值，实际 $($assignment.Count) 处"
    }
    $right = $assignment[0].Right
    # $x = @{...} parses as Assignment -> Pipeline -> CommandExpression -> Hashtable; unwrap the
    # wrapping statement nodes until we get to the literal expression itself.
    while ($true) {
        if ($right -is [System.Management.Automation.Language.PipelineAst]) {
            if ($right.PipelineElements.Count -ne 1) { break }
            $right = $right.PipelineElements[0]
        } elseif ($right -is [System.Management.Automation.Language.CommandExpressionAst]) {
            $right = $right.Expression
        } else {
            break
        }
    }
    $checks++
    if (-not ($right -is [System.Management.Automation.Language.HashtableAst])) {
        throw "$(Split-Path -Leaf $Path) 的 `$$VariableName 不是字面量哈希表，无法做静态一致性比对"
    }
    return $right
}

function Get-ProfileTable([string]$Path, [string]$VariableName) {
    $table = (Get-ProfileHashtableAst $Path $VariableName).SafeGetValue()
    $checks++
    if ($null -eq $table -or $table.Count -eq 0) {
        throw "$(Split-Path -Leaf $Path) 的 `$$VariableName 未能求值（是否改成了非常量表达式？）"
    }
    return $table
}

function Get-ProfileValidateSet([string]$Path) {
    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$parseErrors)
    $paramBlock = $ast.ParamBlock
    $checks++
    if ($null -eq $paramBlock) { throw "$(Split-Path -Leaf $Path) 没有 param 块" }
    foreach ($parameter in $paramBlock.Parameters) {
        if ($parameter.Name.VariablePath.UserPath -ne "Profile") { continue }
        foreach ($attribute in $parameter.Attributes) {
            if ($attribute.TypeName.Name -eq "ValidateSet") {
                return @($attribute.PositionalArguments | ForEach-Object { [string]$_.SafeGetValue() })
            }
        }
    }
    throw "$(Split-Path -Leaf $Path) 的 -Profile 参数缺少 ValidateSet"
}

Write-Host "[1/4] 静态解析两处运行时 Profile 定义与 profiles.json……"
$mainProfiles = Get-ProfileTable $mainScript "script:Profiles"
$benchProfiles = Get-ProfileTable $benchmarkScript "profiles"
$documented = Get-Content -LiteralPath $profilesJson -Raw | ConvertFrom-Json
$checks++
if ($null -eq $documented.profiles) { throw "profiles.json 缺少 profiles 节点" }

Write-Host "[2/4] 比对主脚本与基准脚本的 profile 集合、CRF 与 x265 参数……"
$mainNames = @($mainProfiles.Keys | Sort-Object)
$benchNames = @($benchProfiles.Keys | Sort-Object)
if (($mainNames -join ",") -ne ($benchNames -join ",")) {
    Add-Problem "profile 集合不一致：Compress-Video=[$($mainNames -join ',')] Benchmark=[$($benchNames -join ',')]"
}
foreach ($name in $mainNames) {
    if ($benchNames -notcontains $name) { continue }
    $mainCrf = [int]$mainProfiles[$name].CRF
    $benchCrf = [int]$benchProfiles[$name].CRF
    if ($mainCrf -ne $benchCrf) {
        Add-Problem "profile '$name' 的 CRF 不一致：Compress-Video=$mainCrf Benchmark=$benchCrf（基准测试会压出与归档不同的质量）"
    }
    $mainX265 = [string]$mainProfiles[$name].X265
    $benchX265 = [string]$benchProfiles[$name].X265
    if ($mainX265 -ne $benchX265) {
        Add-Problem "profile '$name' 的 x265 参数不一致：Compress-Video=[$mainX265] Benchmark=[$benchX265]"
    }
    if ([string]::IsNullOrWhiteSpace($mainX265)) { Add-Problem "profile '$name' 的 x265 参数为空" }
}

Write-Host "[3/4] 比对 profiles.json 文档值与运行时值……"
$documentedNames = @($documented.profiles.PSObject.Properties.Name | Sort-Object)
if (($mainNames -join ",") -ne ($documentedNames -join ",")) {
    Add-Problem "profiles.json 与脚本的 profile 集合不一致：json=[$($documentedNames -join ',')] 脚本=[$($mainNames -join ',')]"
}
foreach ($name in $mainNames) {
    if ($documentedNames -notcontains $name) { continue }
    $doc = $documented.profiles.$name
    if ([int]$doc.crf -ne [int]$mainProfiles[$name].CRF) {
        Add-Problem "profiles.json 中 '$name' 的 crf=$($doc.crf)，脚本为 $($mainProfiles[$name].CRF)"
    }
    if ([string]$doc.x265_params -ne [string]$mainProfiles[$name].X265) {
        Add-Problem "profiles.json 中 '$name' 的 x265_params=[$($doc.x265_params)]，脚本为 [$($mainProfiles[$name].X265)]"
    }
    if ([string]$doc.description -ne [string]$mainProfiles[$name].Description) {
        Add-Problem "profiles.json 中 '$name' 的 description=[$($doc.description)]，脚本为 [$($mainProfiles[$name].Description)]"
    }
}

Write-Host "[4/4] 比对 -Profile 的 ValidateSet 与 profile 集合……"
$mainSet = @(Get-ProfileValidateSet $mainScript | Sort-Object)
if (($mainSet -join ",") -ne ($mainNames -join ",")) {
    Add-Problem "Compress-Video 的 -Profile ValidateSet=[$($mainSet -join ',')] 与 profile 表 [$($mainNames -join ',')] 不一致"
}
$benchSet = @(Get-ProfileValidateSet $benchmarkScript | Where-Object { $_ -ne "all" } | Sort-Object)
if (($benchSet -join ",") -ne ($benchNames -join ",")) {
    Add-Problem "Benchmark 的 -Profile ValidateSet（去掉 all）=[$($benchSet -join ',')] 与 profile 表 [$($benchNames -join ',')] 不一致"
}

$checks++
if ($problems.Count -gt 0) {
    Write-Host ""
    Write-Host "Profile 一致性检查失败，共 $($problems.Count) 项：" -ForegroundColor Red
    foreach ($problem in $problems) { Write-Host "  - $problem" -ForegroundColor Red }
    Write-Host ""
    Write-Host "修法：三处一起改（Compress-Video.ps1 的 `$script:Profiles、Benchmark-Profile.ps1 的 `$profiles、profiles.json）。" -ForegroundColor Yellow
    throw "Profile 定义不一致（$($problems.Count) 项）"
}

$summary = ($mainNames | ForEach-Object { "$_=CRF$([int]$mainProfiles[$_].CRF)" }) -join "，"
Write-Host "Profile 一致性通过：$summary；脚本两处与 profiles.json 的 CRF、x265 参数、描述与 ValidateSet 全部一致。" -ForegroundColor Green

Write-Host ("断言数：{0}" -f $checks)
