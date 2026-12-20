#Requires -Version 7.0
<#
.SYNOPSIS
    测试桩（stub）的 dotnet 目标框架选择：跟随仓库项目声明的 TargetFramework，不看已装运行时。

.DESCRIPTION
    V3.29.123（Phase 0 / P0-01）：六个用 dotnet 编译假 ffmpeg/ffprobe 桩的测试脚本原先各自用
    `dotnet --list-runtimes` 取最高主版本再拼 TFM。运行时与 SDK 是两回事：装了 .NET 11 运行时
    而 SDK 仍是 10 的机器会生成 net11.0 桩，SDK 10 编译不过，六个脚本全部在编译桩那一步失败，
    断言一条都没跑到。

    目标框架的唯一出处是项目文件（queue\src\Fbe.Queue.Core\Fbe.Queue.Core.csproj 的
    <TargetFramework>）；缺少项目文件时才退回仓库声明的 SDK 基线（global.json 的 sdk.version
    主版本）。已装 SDK 的最高主版本低于目标框架时明确抛错——不跟着运行时自动抬高 TFM，
    也不在 SDK 不够时悄悄降级。

    本文件只被测试脚本点源，不参与引擎运行，也不进发布包。
#>

function Get-FbeProjectTargetFramework {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$ProjectPath)

    if (-not (Test-Path -LiteralPath $ProjectPath -PathType Leaf)) {
        throw "找不到项目文件：$ProjectPath"
    }
    $text = Get-Content -LiteralPath $ProjectPath -Raw
    $match = [regex]::Match($text, '<TargetFramework>\s*([^<\s]+)\s*</TargetFramework>')
    if (-not $match.Success) {
        throw "项目文件里没有 <TargetFramework>：$ProjectPath"
    }
    return $match.Groups[1].Value
}

function Get-FbeHighestSdkVersion {
    [CmdletBinding()]
    param([string]$DotnetPath = 'dotnet')

    $best = $null
    foreach ($line in @(& $DotnetPath --list-sdks 2>$null)) {
        $match = [regex]::Match([string]$line, '^\s*(\d+)\.(\d+)\.(\d+)')
        if (-not $match.Success) { continue }
        $parsed = [version]("{0}.{1}.{2}" -f $match.Groups[1].Value, $match.Groups[2].Value, $match.Groups[3].Value)
        if ($null -eq $best -or $parsed -gt $best) { $best = $parsed }
    }
    return $best
}

function Resolve-FbeStubTargetFramework {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [string]$ProjectPath = '',
        [string]$InstalledSdkVersion = ''
    )

    if (-not $ProjectPath) {
        $ProjectPath = Join-Path $RepoRoot 'queue\src\Fbe.Queue.Core\Fbe.Queue.Core.csproj'
    }

    $tfm = $null
    if (Test-Path -LiteralPath $ProjectPath -PathType Leaf) {
        $tfm = Get-FbeProjectTargetFramework -ProjectPath $ProjectPath
    } else {
        $globalJson = Join-Path $RepoRoot 'global.json'
        if (Test-Path -LiteralPath $globalJson -PathType Leaf) {
            $sdkVersion = [string](Get-Content -LiteralPath $globalJson -Raw | ConvertFrom-Json).sdk.version
            $sdkMajorMatch = [regex]::Match($sdkVersion, '^(\d+)\.')
            if ($sdkMajorMatch.Success) { $tfm = "net$($sdkMajorMatch.Groups[1].Value).0" }
        }
    }
    if (-not $tfm) {
        throw "无法确定测试桩目标框架：缺项目文件 $ProjectPath，且仓库根目录 global.json 也声明不出 SDK 主版本"
    }

    # 测试桩是普通控制台程序，只接受 netX.0（net10.0-windows 这类带 OS 后缀的不能照搬）。
    $tfmMatch = [regex]::Match($tfm, '^net(\d+)\.0$')
    if (-not $tfmMatch.Success) {
        throw "测试桩只支持 netX.0 形态的目标框架，项目声明的是 $tfm（改项目 TFM 时同步检查本函数）"
    }
    $requiredMajor = [int]$tfmMatch.Groups[1].Value

    if (-not $InstalledSdkVersion) {
        $highest = Get-FbeHighestSdkVersion
        if ($null -eq $highest) {
            throw "没有可用的 .NET SDK（dotnet --list-sdks 为空），无法编译测试桩（目标框架 $tfm）"
        }
        $InstalledSdkVersion = $highest.ToString()
    }
    $sdkMajorMatch = [regex]::Match($InstalledSdkVersion, '^(\d+)\.')
    $sdkMajor = if ($sdkMajorMatch.Success) { [int]$sdkMajorMatch.Groups[1].Value } else { 0 }
    if ($sdkMajor -lt $requiredMajor) {
        throw "测试桩目标框架 $tfm 需要 .NET SDK $requiredMajor 或更高，当前最高 SDK 是 $InstalledSdkVersion：请安装/切换 SDK（不会跟随运行时自动抬高 TFM）"
    }

    return $tfm
}