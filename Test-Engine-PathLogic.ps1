#Requires -Version 5.1
# TEST-COUNT: 12
<#
.SYNOPSIS
    校验三个引擎装载的公共路径逻辑一致，且跨卷/UNC 不误合并。
.DESCRIPTION
    不执行引擎主体（会真的开始转码），只用 AST 取出函数定义，在当前作用域重定义后喂用例。

    抽公共库之后实现只在 lib\Fbe.Common.ps1 里有一份，本测试因此管两件事：
      1) 装载契约（每引擎 1 项）：引擎没有本地副本时，必须在顶层把 lib\Fbe.Common.ps1
         赋给一个变量再点源它，且点源要早于任何顶层的公共函数调用。
         只认"引擎文本里出现过 lib\Fbe.Common.ps1"会被引擎自己的注释骗过，只认变量名
         commonLib 又会把写错的路径当成通过——所以这里解析赋值语句与点源命令本身，
         取 Join-Path 的字面量参数拼出相对路径来比。
      2) 同一份实现（1 项）：三个引擎解析到的实现文本必须逐字相同，谁自带副本谁就会被判失败。
      3) 功能用例（8 项）：对这份实现跑同目录/兄弟目录/卷根/跨卷/UNC/单文件/大小写用例。
    项数固定为 3 + 1 + 8 = 12。
#>
[CmdletBinding()]
param(
    [string]$RepoRoot
)

$ErrorActionPreference = 'Stop'

# Windows PowerShell 5.1 在 param 默认值里可能还拿不到 $PSScriptRoot，放到脚本体里兜底。
if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $RepoRoot = if (-not [string]::IsNullOrWhiteSpace($PSScriptRoot)) {
        $PSScriptRoot
    }
    elseif ($MyInvocation.MyCommand.Path) {
        Split-Path -Parent $MyInvocation.MyCommand.Path
    }
    else {
        (Get-Location).Path
    }
}

$engines = @('Compress-Video.ps1', 'Compress-Audio.ps1', 'Compress-Image.ps1')
$commonPath = Join-Path $RepoRoot 'lib\Fbe.Common.ps1'
$libRelative = 'lib\Fbe.Common.ps1'
# lib\Fbe.Common.ps1 里的全部函数：点源必须早于它们在顶层的任何调用。
$sharedFunctions = @(
    'Normalize-FullPath', 'Get-CommonAncestorDir', 'Get-ObjectField', 'Format-Clock',
    'Get-StringSha256', 'Resolve-StageTimeout', 'Test-QueueCancelled', 'Register-QueueTemp',
    'Stop-NativeProcessTree', 'Wait-ProcessExitBounded', 'Invoke-CapturedNative'
)
$cases = @(
    [pscustomobject]@{ Name = '同目录'; Paths = @('D:\a\b\x.mp4', 'D:\a\b\y.mp4'); Expected = 'D:\a\b' }
    [pscustomobject]@{ Name = '兄弟目录'; Paths = @('D:\a\b\c\x.mp4', 'D:\a\b\d\y.mp4'); Expected = 'D:\a\b' }
    [pscustomobject]@{ Name = '同卷不同一级目录'; Paths = @('D:\a\x.mp4', 'D:\b\y.mp4'); Expected = 'D:\' }
    [pscustomobject]@{ Name = '跨卷'; Paths = @('D:\a\x.mp4', 'E:\a\y.mp4'); Expected = $null }
    [pscustomobject]@{ Name = '同 UNC 共享'; Paths = @('\\srv\share\a\x.mp4', '\\srv\share\a\y.mp4'); Expected = '\\srv\share\a' }
    [pscustomobject]@{ Name = '不同 UNC 共享'; Paths = @('\\srv\share1\a\x.mp4', '\\srv\share2\a\y.mp4'); Expected = $null }
    [pscustomobject]@{ Name = '单文件'; Paths = @('D:\a\x.mp4'); Expected = 'D:\a' }
    [pscustomobject]@{ Name = '大小写不敏感'; Paths = @('D:\A\B\x.mp4', 'd:\a\b\y.mp4'); Expected = 'D:\A\B' }
)

function Test-TopLevelNode($Node, $Root) {
    # 只认"脚本顶层语句"：函数体、if/try/循环/switch 里的点源运行时可能根本不执行，
    # 嵌套脚本块（& { . $lib }）同样不算装载。
    $cur = $Node
    while ($null -ne $cur) {
        if ($cur -is [System.Management.Automation.Language.FunctionDefinitionAst] -or
            $cur -is [System.Management.Automation.Language.IfStatementAst] -or
            $cur -is [System.Management.Automation.Language.TryStatementAst] -or
            $cur -is [System.Management.Automation.Language.ForEachStatementAst] -or
            $cur -is [System.Management.Automation.Language.ForStatementAst] -or
            $cur -is [System.Management.Automation.Language.WhileStatementAst] -or
            $cur -is [System.Management.Automation.Language.DoWhileStatementAst] -or
            $cur -is [System.Management.Automation.Language.DoUntilStatementAst] -or
            $cur -is [System.Management.Automation.Language.SwitchStatementAst] -or
            $cur -is [System.Management.Automation.Language.TrapStatementAst]) { return $false }
        if ($cur -is [System.Management.Automation.Language.ScriptBlockAst]) { return ($cur -eq $Root) }
        $cur = $cur.Parent
    }
    return $false
}

function Get-LibPathAssignment($Ast) {
    # 找出"把 $PSScriptRoot 下的 lib\Fbe.Common.ps1 赋给变量"的顶层赋值，返回变量名与行号。
    $found = @()
    $assignments = $Ast.FindAll({
            param($node)
            $node -is [System.Management.Automation.Language.AssignmentStatementAst]
        }, $true)
    foreach ($assign in $assignments) {
        if ($assign.Left -isnot [System.Management.Automation.Language.VariableExpressionAst]) { continue }
        if (-not (Test-TopLevelNode $assign $Ast)) { continue }

        # 赋值的右侧是 PipelineAst 包着 CommandAst，先剥一层再判。
        $right = $assign.Right
        if ($right -is [System.Management.Automation.Language.PipelineAst]) {
            $pipelineElements = @($right.PipelineElements)
            if ($pipelineElements.Count -ne 1) { continue }
            $right = $pipelineElements[0]
        }
        if ($right -isnot [System.Management.Automation.Language.CommandAst]) { continue }
        if ($right.GetCommandName() -ne 'Join-Path') { continue }

        # 位置参数与 -Path/-ChildPath 之类的命名参数都还原成值列表。
        $values = @()
        $elements = @($right.CommandElements)
        for ($i = 1; $i -lt $elements.Count; $i++) {
            $element = $elements[$i]
            if ($element -is [System.Management.Automation.Language.CommandParameterAst]) {
                if ($null -ne $element.Argument) { $values += $element.Argument }
                elseif ($i + 1 -lt $elements.Count) { $i++; $values += $elements[$i] }
                continue
            }
            $values += $element
        }
        if ($values.Count -lt 2) { continue }

        # 基必须是 $PSScriptRoot：写成相对路径或 $PWD 会让装载随调用位置漂移。
        $base = $values[0]
        if ($base -isnot [System.Management.Automation.Language.VariableExpressionAst]) { continue }
        if ($base.VariablePath.UserPath -ne 'PSScriptRoot') { continue }

        $literals = @($values[1..($values.Count - 1)])
        if (@($literals | Where-Object { $_ -isnot [System.Management.Automation.Language.StringConstantExpressionAst] }).Count -gt 0) { continue }
        $relative = (@($literals | ForEach-Object { $_.Value }) -join '\')
        if (-not [string]::Equals($relative, $libRelative, [StringComparison]::OrdinalIgnoreCase)) { continue }

        $found += [pscustomobject]@{ Name = $assign.Left.VariablePath.UserPath; Line = $assign.Extent.StartLineNumber }
    }
    return $found
}

function Get-FirstSharedCallLine($Ast) {
    # 顶层最早的一次公共函数调用；函数体里的调用等函数被调用时才执行，不按行号排序。
    $lines = @()
    foreach ($call in $Ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.CommandAst] -and
                $sharedFunctions -contains $node.GetCommandName()
            }, $true)) {
        if (Test-TopLevelNode $call $Ast) { $lines += $call.Extent.StartLineNumber }
    }
    if ($lines.Count -eq 0) { return 0 }
    return ($lines | Measure-Object -Minimum).Minimum
}

$failures = 0
$implTexts = @{}
foreach ($engine in $engines) {
    $path = Join-Path $RepoRoot $engine
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        Write-Host "[FAIL] $engine :: 装载契约 :: 文件不存在" -ForegroundColor Red
        $failures++
        continue
    }

    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count -gt 0) {
        Write-Host "[FAIL] $engine :: 装载契约 :: 解析失败：$($parseErrors[0].Message)" -ForegroundColor Red
        $failures++
        continue
    }

    $fn = $ast.Find({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -eq 'Get-CommonAncestorDir'
        }, $true)

    if ($null -ne $fn) {
        # 引擎自带副本：与另外两个引擎比对时会判"不是同一份实现"，这里不算装载失败。
        Write-Host "[PASS] $engine :: 装载契约 :: 使用引擎本地副本" -ForegroundColor Green
        $implTexts[$engine] = $fn.Extent.Text
        continue
    }

    $assignments = @(Get-LibPathAssignment $ast)
    $dotLine = 0
    foreach ($assign in $assignments) {
        foreach ($dot in $ast.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.CommandAst] -and
                    $node.InvocationOperator -eq [System.Management.Automation.Language.TokenKind]::Dot
                }, $true)) {
            $target = @($dot.CommandElements | Where-Object { $_ -isnot [System.Management.Automation.Language.CommandParameterAst] })[0]
            if ($target -isnot [System.Management.Automation.Language.VariableExpressionAst]) { continue }
            if ($target.VariablePath.UserPath -ne $assign.Name) { continue }
            if (-not (Test-TopLevelNode $dot $ast)) { continue }
            if ($dot.Extent.StartLineNumber -le $assign.Line) { continue }
            $dotLine = $dot.Extent.StartLineNumber
            break
        }
        if ($dotLine -gt 0) { break }
    }

    $firstCall = Get-FirstSharedCallLine $ast
    $libExists = Test-Path -LiteralPath $commonPath -PathType Leaf
    $detail = $null
    if (-not $libExists) { $detail = "公共库不存在：$commonPath" }
    elseif ($assignments.Count -eq 0) { $detail = "顶层没有把 `$PSScriptRoot 下的 $libRelative 赋给变量（注释、相对路径、别的变量名都不算）" }
    elseif ($dotLine -eq 0) { $detail = "没有在赋值之后、顶层点源 `$($assignments[0].Name)" }
    elseif ($firstCall -gt 0 -and $dotLine -gt $firstCall) { $detail = "点源在第 $dotLine 行，晚于第 $firstCall 行的公共函数调用" }

    if ($null -ne $detail) {
        Write-Host "[FAIL] $engine :: 装载契约 :: $detail" -ForegroundColor Red
        $failures++
        continue
    }

    if (-not (Test-Path -LiteralPath $commonPath -PathType Leaf)) { continue }
    # V3.29.125 Phase 1：Fbe.Common.ps1 拆成兼容入口 + lib\common\*.ps1，函数要顺着入口与模块一起找。
    $commonSources = @($commonPath) + @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'lib\common') -Filter '*.ps1' -File -ErrorAction SilentlyContinue | Sort-Object Name | ForEach-Object { $_.FullName })
    $fn = $null
    $commonParseError = $null
    foreach ($commonSource in $commonSources) {
        $commonTokens = $null
        $commonErrors = $null
        $commonAst = [System.Management.Automation.Language.Parser]::ParseFile($commonSource, [ref]$commonTokens, [ref]$commonErrors)
        if ($commonErrors.Count -gt 0) {
            $commonParseError = "$commonSource：$($commonErrors[0].Message)"
            break
        }
        $fn = $commonAst.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq 'Get-CommonAncestorDir'
            }, $true)
        if ($null -ne $fn) { break }
    }
    if ($null -ne $commonParseError) {
        Write-Host "[FAIL] lib\Fbe.Common.ps1 :: 解析失败：$commonParseError" -ForegroundColor Red
        $failures++
        continue
    }
    if ($null -eq $fn) {
        Write-Host "[FAIL] lib\Fbe.Common.ps1 :: 找不到 Get-CommonAncestorDir" -ForegroundColor Red
        $failures++
        continue
    }

    Write-Host "[PASS] $engine :: 装载契约 :: 顶层点源 $libRelative（第 $dotLine 行）" -ForegroundColor Green
    $implTexts[$engine] = $fn.Extent.Text
}

# 三个引擎必须解析到同一份实现文本，否则"抽公共库"这件事已经漂了。
$distinct = @($implTexts.Values | Sort-Object -Unique)
if ($implTexts.Count -ne $engines.Count) {
    Write-Host "[FAIL] 同一份实现 :: 只有 $($implTexts.Count) / $($engines.Count) 个引擎取到了实现" -ForegroundColor Red
    $failures++
}
elseif ($distinct.Count -ne 1) {
    Write-Host "[FAIL] 同一份实现 :: 三个引擎取到 $($distinct.Count) 份不同实现（引擎里不该再留本地副本）" -ForegroundColor Red
    $failures++
}
else {
    Write-Host "[PASS] 同一份实现 :: 三个引擎共用同一份 Get-CommonAncestorDir" -ForegroundColor Green
}

if ($distinct.Count -eq 1) {
    . ([scriptblock]::Create($distinct[0]))
    foreach ($case in $cases) {
        $actual = Get-CommonAncestorDir -Paths $case.Paths
        $ok = if ($null -eq $case.Expected) {
            $null -eq $actual
        }
        else {
            [string]::Equals([string]$actual, [string]$case.Expected, [StringComparison]::OrdinalIgnoreCase)
        }
        if ($ok) {
            Write-Host ("[PASS] 用例 :: {0}" -f $case.Name) -ForegroundColor Green
        }
        else {
            Write-Host ("[FAIL] 用例 :: {0} 期望「{1}」实际「{2}」" -f $case.Name, $case.Expected, $actual) -ForegroundColor Red
            $failures++
        }
    }
}

if ($failures -gt 0) {
    Write-Host "路径逻辑测试失败：$failures 项" -ForegroundColor Red
    exit 1
}
Write-Host "路径逻辑测试通过：12 项（3 个引擎装载契约 + 1 项同一实现 + 8 个公共祖先用例）" -ForegroundColor Green
exit 0
