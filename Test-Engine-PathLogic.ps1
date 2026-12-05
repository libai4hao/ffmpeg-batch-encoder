#Requires -Version 5.1
# TEST-COUNT: 24
<#
.SYNOPSIS
    校验三个 PowerShell 引擎里 Get-CommonAncestorDir 的口径一致，且跨卷/UNC 不误合并。
.DESCRIPTION
    不执行引擎主体（会真的开始转码），只用 AST 取出函数定义，在当前作用域重定义后喂用例。
    这样测的是脚本里的真实实现，不是复制一份逻辑；三个引擎各自跑一遍，谁漂移谁失败。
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

$failures = 0
foreach ($engine in $engines) {
    $path = Join-Path $RepoRoot $engine
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        Write-Host "[FAIL] $engine :: 文件不存在" -ForegroundColor Red
        $failures++
        continue
    }

    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count -gt 0) {
        Write-Host "[FAIL] $engine :: 解析失败：$($parseErrors[0].Message)" -ForegroundColor Red
        $failures++
        continue
    }

    $fn = $ast.Find({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -eq 'Get-CommonAncestorDir'
        }, $true)
    if ($null -eq $fn) {
        Write-Host "[FAIL] $engine :: 找不到 Get-CommonAncestorDir" -ForegroundColor Red
        $failures++
        continue
    }

    . ([scriptblock]::Create($fn.Extent.Text))

    $engineFailures = 0
    foreach ($case in $cases) {
        $actual = Get-CommonAncestorDir -Paths $case.Paths
        $ok = if ($null -eq $case.Expected) {
            $null -eq $actual
        }
        else {
            [string]::Equals([string]$actual, [string]$case.Expected, [StringComparison]::OrdinalIgnoreCase)
        }
        if (-not $ok) {
            Write-Host ("  [FAIL] {0} :: {1} 期望「{2}」实际「{3}」" -f $engine, $case.Name, $case.Expected, $actual) -ForegroundColor Red
            $engineFailures++
        }
    }

    if ($engineFailures -eq 0) {
        Write-Host ("[PASS] {0} :: {1} 个公共祖先用例全部通过" -f $engine, $cases.Count) -ForegroundColor Green
    }
    else {
        $failures += $engineFailures
    }
}

if ($failures -gt 0) {
    Write-Host "路径逻辑测试失败：$failures 项" -ForegroundColor Red
    exit 1
}
Write-Host "路径逻辑测试通过：$($engines.Count) 个引擎 × $($cases.Count) 个用例" -ForegroundColor Green
exit 0
