#Requires -Version 7.0
# TEST-COUNT: 10
# 单元回归：测试桩的目标框架选择（V3.29.123 / P0-01）。
# 背景：Test-Benchmark-Stall / Test-Probe-Timeout / Test-Source-Hash-Background / Test-Stall-Watchdog /
# Test-Stderr-Streaming / Test-Verify-Timeout 六个脚本原先用 `dotnet --list-runtimes` 取最高主版本拼 TFM。
# 打包机上是 .NET 11 运行时 + SDK 10，于是桩项目写成 net11.0，SDK 10 编译不过，六个脚本全挂在编译桩，
# 一条断言都没跑到。目标框架的唯一出处必须是项目声明的 TargetFramework（net10.0），不是已装运行时。
# 本测试不依赖 ffmpeg / libvips / 网络：静态检查 + 纯函数喂值 + 真实环境一次。
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'TestKit.DotnetStub.ps1')

$script:passed = 0
$script:failed = 0
function Check([string]$Name, [bool]$Pass, [string]$Detail) {
    $verdict = if ($Pass) { 'PASS' } else { 'FAIL' }
    Write-Host ("{0} {1}（{2}）" -f $verdict, $Name, $Detail)
    if ($Pass) { $script:passed++ } else { $script:failed++ }
}

$project = Join-Path $PSScriptRoot 'queue\src\Fbe.Queue.Core\Fbe.Queue.Core.csproj'
$projectTfm = Get-FbeProjectTargetFramework -ProjectPath $project
Check '项目 TFM 解析：Fbe.Queue.Core.csproj 声明 net10.0' ($projectTfm -eq 'net10.0') "tfm=$projectTfm"

# 本机回归：环境里同时装着 .NET 11 运行时与 SDK 10，选择结果必须是 net10.0（旧实现会给出 net11.0）。
$realTfm = Resolve-FbeStubTargetFramework -RepoRoot $PSScriptRoot
Check '真实环境：跟随项目得 net10.0（不是已装运行时的 net11.0）' ($realTfm -eq $projectTfm -and $realTfm -ne 'net11.0') "tfm=$realTfm"

$ok10 = Resolve-FbeStubTargetFramework -RepoRoot $PSScriptRoot -InstalledSdkVersion '10.0.405'
Check '矩阵：SDK 10 + 项目 net10.0 → net10.0' ($ok10 -eq 'net10.0') "tfm=$ok10"

$sdk11 = Resolve-FbeStubTargetFramework -RepoRoot $PSScriptRoot -InstalledSdkVersion '11.0.100'
Check '矩阵：只有 SDK 11 → 仍按项目 net10.0，不自动抬高 TFM' ($sdk11 -eq 'net10.0') "tfm=$sdk11"

$sdk9Message = ''
$sdk9Threw = $false
try { Resolve-FbeStubTargetFramework -RepoRoot $PSScriptRoot -InstalledSdkVersion '9.0.320' | Out-Null }
catch { $sdk9Threw = $true; $sdk9Message = $_.Exception.Message }
Check '矩阵：SDK 9 不够编译 net10.0 → 明确失败并指出 SDK 基线' `
    ($sdk9Threw -and $sdk9Message -like '*SDK 10*' -and $sdk9Message -like '*9.0.320*') "threw=$sdk9Threw $sdk9Message"

# 静态接线：六个脚本都不再问运行时要 TFM，且都走同一个公共函数。
$six = @('Test-Benchmark-Stall.ps1', 'Test-Probe-Timeout.ps1', 'Test-Source-Hash-Background.ps1',
    'Test-Stall-Watchdog.ps1', 'Test-Stderr-Streaming.ps1', 'Test-Verify-Timeout.ps1')
$badScripts = @()
foreach ($name in $six) {
    $text = [IO.File]::ReadAllText((Join-Path $PSScriptRoot $name))
    if ($text.Contains('--list-runtimes') -or -not $text.Contains('Resolve-FbeStubTargetFramework')) { $badScripts += $name }
}
Check '六个脚本都改用 Resolve-FbeStubTargetFramework 且不再读 --list-runtimes' ($badScripts.Count -eq 0) ("遗漏：" + ($badScripts -join ','))
$helperAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'TestKit.DotnetStub.ps1'), [ref]$null, [ref]$null)
$resolverText = ($helperAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Resolve-FbeStubTargetFramework' }, $true) | Select-Object -First 1).Extent.Text
Check '目标框架解析函数绝不查询 --list-runtimes' (-not $resolverText.Contains('--list-runtimes')) '函数体里不应出现 list-runtimes'

# 回退：缺项目文件时按仓库 global.json 的 SDK 主版本；两者都没有则明确失败。
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('fbe-stub-tfm-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
try {
    [IO.File]::WriteAllText((Join-Path $tmp 'global.json'),
        '{ "sdk": { "version": "10.0.100", "rollForward": "latestFeature" } }', [Text.UTF8Encoding]::new($false))
    $fallback = Resolve-FbeStubTargetFramework -RepoRoot $tmp -InstalledSdkVersion '10.0.405'
    Check '缺项目文件：回退 global.json 的 SDK 主版本 → net10.0' ($fallback -eq 'net10.0') "tfm=$fallback"

    Remove-Item -LiteralPath (Join-Path $tmp 'global.json') -Force
    $emptyThrew = $false
    try { Resolve-FbeStubTargetFramework -RepoRoot $tmp -InstalledSdkVersion '10.0.405' | Out-Null }
    catch { $emptyThrew = $true }
    Check '既缺项目文件又缺 global.json：明确抛错，不猜 TFM' $emptyThrew '应抛错'

    $oddProject = Join-Path $tmp 'odd.csproj'
    [IO.File]::WriteAllText($oddProject, '<Project><PropertyGroup><TargetFramework>net10.0-windows</TargetFramework></PropertyGroup></Project>', [Text.UTF8Encoding]::new($false))
    $oddMessage = ''
    $oddThrew = $false
    try { Resolve-FbeStubTargetFramework -RepoRoot $tmp -ProjectPath $oddProject -InstalledSdkVersion '10.0.405' | Out-Null }
    catch { $oddThrew = $true; $oddMessage = $_.Exception.Message }
    Check '项目 TFM 带 OS 后缀：明确拒绝而不是照搬给控制台桩' ($oddThrew -and $oddMessage -like '*netX.0*') "threw=$oddThrew $oddMessage"
}
finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ("`n测试桩目标框架单测：PASS {0} / FAIL {1}" -f $script:passed, $script:failed)
if ($script:failed -gt 0) { exit 1 }
exit 0