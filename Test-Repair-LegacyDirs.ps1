#Requires -Version 7.0
<#
.SYNOPSIS
    修复工具跟随历史清单目录的回归（V3.29.63，配合 ARCHITECTURE §4.5 的读取链）。

.DESCRIPTION
    队列每次启动把"历史清单主目录"写成 <主目录>\.legacy-dirs.txt（一行一个绝对路径，UTF-8 无 BOM），
    引擎读清单已经跟着这条链走（V3.29.53）。修复工具以前只扫 -Path 给的目录，于是"改过清单位置"
    的用户会遇到最难堪的一种状态：旧目录里的清单引擎认，工具看不见——这些清单永远补不上指纹。

    这里验 -FollowLegacyDirs 的六件事（不依赖 FFmpeg / libvips）：

      1. 不加开关时行为不变：只扫 -Path 给的目录，历史目录里的清单不在报告里；
      2. 加开关后链上的清单都进报告，控制台明说跟了几个目录；
      3. -WhatIf 一份都不改（历史目录里的清单字节不变）；
      4. 实跑给历史目录里的清单补上 sourceSha256 / fingerprintMode / fingerprintBackfilledUtc，
         并留 .bak-<时间戳> 备份；
      5. 去重：列表里写自身目录、大小写变体、尾随分隔符、重复行、空行、# 注释，都不重复处理；
      6. 列到的目录不存在只告警不中断；-Path 传单个清单文件时开关不起作用、行为不变。

.PARAMETER KeepArtifacts
    保留临时工作目录，便于手工排查。

.EXAMPLE
    pwsh -NoProfile -File .\Test-Repair-LegacyDirs.ps1
#>
[CmdletBinding()]
param([switch]$KeepArtifacts)

# TEST-COUNT: 13

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RepoRoot = $PSScriptRoot
$RepairScript = Join-Path $RepoRoot 'Repair-ResumeManifest.ps1'
if (-not (Test-Path -LiteralPath $RepairScript -PathType Leaf)) { throw "找不到 $RepairScript" }
$Pwsh = (Get-Command pwsh -ErrorAction Stop).Source

$WorkRoot = Join-Path ([IO.Path]::GetTempPath()) ('fbe-repair-legacy-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Path $WorkRoot -Force | Out-Null

$script:Pass = 0
$script:Fail = 0

function Add-Result {
    param([string]$Area, [string]$Check, [string]$Expected, [string]$Actual)
    $ok = ($Expected -eq $Actual)
    $Verdict = if ($ok) { 'PASS' } else { 'FAIL' }
    $color = if ($ok) { 'Green' } else { 'Red' }
    Write-Host ("[{0}] {1} :: {2} —— 期望 {3}，实际 {4}" -f $Verdict, $Area, $Check, $Expected, $Actual) -ForegroundColor $color
    if ($ok) { $script:Pass++ } else { $script:Fail++ }
}

function Invoke-Repair {
    param([string[]]$PathArguments, [string]$Report, [switch]$WhatIf)
    $all = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $RepairScript) + $PathArguments
    if ($WhatIf) { $all += '-WhatIf' }
    if (-not [string]::IsNullOrWhiteSpace($Report)) { $all += @('-ReportPath', $Report) }
    $out = & $Pwsh @all *>&1 | Out-String
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Text = $out }
}

function New-VideoFixture {
    # 产物旁写法（<产物>.ffmpeg-batch.json）：去掉后缀就是产物路径，工具不用哈希定位。
    param([string]$Dir, [string]$Stem, [string]$SourcePath, [long]$SourceTicks)
    $output = Join-Path $Dir ($Stem + '.mp4')
    [IO.File]::WriteAllBytes($output, (New-Object byte[] 2048))
    $manifest = "$output.ffmpeg-batch.json"
    $record = [ordered]@{
        kitVersion              = '3.8'
        source                  = $SourcePath
        sourceBytes             = 4096
        sourceLastWriteUtcTicks = $SourceTicks
        sourceSha256            = ''
        fingerprintMode         = 'metadata'
        outputBytes             = 2048
        completedAt             = '2026-01-02T03:04:05.0000000Z'
    }
    [IO.File]::WriteAllText($manifest, ($record | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding($false)))
    return $manifest
}

function Write-LegacyList {
    param([string]$Dir, [string[]]$Lines)
    $file = Join-Path $Dir '.legacy-dirs.txt'
    [IO.File]::WriteAllLines($file, $Lines, (New-Object Text.UTF8Encoding($false)))
    return $file
}

try {
    $srcDir = Join-Path $WorkRoot 'src'
    $mainDir = Join-Path $WorkRoot 'manifests-main'
    $legacyDir = Join-Path $WorkRoot 'manifests-old'
    $olderDir = Join-Path $WorkRoot 'manifests-older'
    foreach ($d in @($srcDir, $mainDir, $legacyDir, $olderDir)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }

    $source = Join-Path $srcDir 'clip.mkv'
    [IO.File]::WriteAllBytes($source, (New-Object byte[] 4096))
    (Get-Item -LiteralPath $source).LastWriteTimeUtc = [datetime]::new(2026, 1, 2, 3, 4, 5, [System.DateTimeKind]::Utc)
    $ticks = (Get-Item -LiteralPath $source).LastWriteTimeUtc.Ticks

    $mainManifest = New-VideoFixture -Dir $mainDir -Stem 'main' -SourcePath $source -SourceTicks $ticks
    $legacyManifest = New-VideoFixture -Dir $legacyDir -Stem 'old' -SourcePath $source -SourceTicks $ticks
    $olderManifest = New-VideoFixture -Dir $olderDir -Stem 'oldest' -SourcePath $source -SourceTicks $ticks

    # 链：main -> old -> older（旧主目录自己也留着一份列表，改过两次目录就是这种形状）
    Write-LegacyList -Dir $mainDir -Lines @($legacyDir) | Out-Null
    Write-LegacyList -Dir $legacyDir -Lines @($olderDir) | Out-Null
    $legacyBefore = [IO.File]::ReadAllText($legacyManifest)

    # ---------------- 1. 不加开关：只扫主目录 ----------------
    $r1 = Invoke-Repair -PathArguments @($mainDir) -Report (Join-Path $WorkRoot 'r1.csv') -WhatIf
    $rows1 = @(Import-Csv -LiteralPath (Join-Path $WorkRoot 'r1.csv'))
    Add-Result '不变' '不加 -FollowLegacyDirs 只扫主目录' '1' ([string]$rows1.Count)
    Add-Result '不变' '那一条就是主目录里的清单' 'True' ([string]($rows1[0].Manifest -like "$mainDir*"))

    # ---------------- 2. 加开关：链上三份都进报告，且不改盘 ----------------
    $r2 = Invoke-Repair -PathArguments @($mainDir, '-FollowLegacyDirs') -Report (Join-Path $WorkRoot 'r2.csv') -WhatIf
    $rows2 = @(Import-Csv -LiteralPath (Join-Path $WorkRoot 'r2.csv'))
    Add-Result '跟链' '链上三份清单都进报告' '3' ([string]$rows2.Count)
    Add-Result '跟链' '控制台报出跟随 2 个历史目录' 'True' ([string]($r2.Text -match '跟随历史清单目录 2 个'))
    Add-Result '跟链' '-WhatIf 不改历史目录里的清单' 'True' ([string]([IO.File]::ReadAllText($legacyManifest) -ceq $legacyBefore))

    # ---------------- 3. 实跑：历史目录里的清单被补写并留下备份 ----------------
    $r3 = Invoke-Repair -PathArguments @($mainDir, '-FollowLegacyDirs') -Report (Join-Path $WorkRoot 'r3.csv')
    $rows3 = @(Import-Csv -LiteralPath (Join-Path $WorkRoot 'r3.csv'))
    $legacyAfter = [IO.File]::ReadAllText($legacyManifest)
    Add-Result '补写' '三份都判 ADOPTED' '3' ([string](@($rows3 | Where-Object { $_.Status -eq 'ADOPTED' }).Count))
    Add-Result '补写' '历史目录清单补上 sourceSha256' 'True' ([string]($legacyAfter -match '"sourceSha256":\s*"[0-9A-F]{64}"'))
    Add-Result '补写' '历史目录清单标记 hash 口径' 'True' ([string]($legacyAfter -match '"fingerprintMode":\s*"hash"'))
    Add-Result '补写' '历史目录清单带 fingerprintBackfilledUtc' 'True' ([string]($legacyAfter -match '"fingerprintBackfilledUtc":\s*"'))
    Add-Result '补写' '历史目录清单留下 .bak 备份' 'True' ([string](@(Get-ChildItem -LiteralPath $legacyDir -Filter '*.bak-*' -File).Count -ge 1))

    # ---------------- 4. 去重与脏条目：自身、大小写变体、尾随分隔符、重复、空行、注释 ----------------
    $missingDir = Join-Path $WorkRoot 'manifests-gone'
    Write-LegacyList -Dir $mainDir -Lines @(
        $legacyDir
        ($legacyDir + '\')
        $legacyDir.ToUpperInvariant()
        ''
        '   '
        '# 这一行是注释，队列不会写，但手工维护也不该把整条链读坏'
        $missingDir
        $legacyDir
    ) | Out-Null
    $r4 = Invoke-Repair -PathArguments @($mainDir, '-FollowLegacyDirs') -Report (Join-Path $WorkRoot 'r4.csv') -WhatIf
    $rows4 = @(Import-Csv -LiteralPath (Join-Path $WorkRoot 'r4.csv'))
    Add-Result '去重' '重复/自身/大小写/尾随分隔符不重复处理' '3' ([string]$rows4.Count)
    Add-Result '脏条目' '不存在的历史目录只告警不中断' 'True' ([string](($r4.ExitCode -eq 0) -and ($r4.Text -match '历史清单目录不存在')))

    # ---------------- 5. 单文件模式：开关不起作用，行为不变 ----------------
    $r5 = Invoke-Repair -PathArguments @($legacyManifest, '-FollowLegacyDirs') -Report (Join-Path $WorkRoot 'r5.csv') -WhatIf
    $rows5 = @(Import-Csv -LiteralPath (Join-Path $WorkRoot 'r5.csv'))
    Add-Result '单文件' '-Path 传单个清单文件时只看它自己' '1' ([string]$rows5.Count)
} finally {
    Write-Host ''
    Write-Host ("修复工具历史目录回归：PASS $($script:Pass) / FAIL $($script:Fail)") -ForegroundColor $(if ($script:Fail -gt 0) { 'Red' } else { 'Green' })
    if ($script:Fail -eq 0 -and -not $KeepArtifacts) {
        Remove-Item -LiteralPath $WorkRoot -Recurse -Force -ErrorAction SilentlyContinue
    } else {
        Write-Host "工作目录：$WorkRoot"
    }
}

if ($script:Fail -gt 0) { exit 1 }
exit 0
