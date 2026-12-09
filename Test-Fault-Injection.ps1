#Requires -Version 7.0
# TEST-COUNT: 15
<#
.SYNOPSIS
    故障注入回归（V3.25.15）：输出目录拒写、UNC 断链、目标文件被独占锁定。

.DESCRIPTION
    这三类故障的共同点：不是"编码错了"，而是环境坏了。回归要证明的是引擎在这种环境下
    **快速失败、不破坏已有数据、不留下半截产物**，而不是把批次挂死。

    用例：
      1. 输出目录 ACL 拒写（icacls deny W）：逐文件 FAILED、退出码 1、不产出图片、秒级返回。
      2. UNC 路径不可达（\\127.0.0.1\fbe-missing-share）：启动即失败、退出码非 0、不挂死。
      3. 目标文件被独占锁定 + -Overwrite：发布失败但旧文件字节不变，不留 .fbe-bak-*、不留 .partial。

    未覆盖（有意标注，避免"看起来全测过了"）：
      · 磁盘写满（ENOSPC）：需要一个容量受限的卷（VHD/分区），普通目录造不出来。
      · 真·跨卷回退链路（ReplaceFile 不支持 → 备份+移动 → 新文件移动失败 → 回滚）：
        需要可精确控制"移动新文件失败而移动旧文件成功"的卷，本机无法稳定构造；
        该分支由 Test-Media-Contract 的源码契约 + Compress-Video.ps1 的 publish-rollback 事件覆盖。

.PARAMETER KeepArtifacts
    保留临时工作目录，便于手工排查。

.EXAMPLE
    pwsh -NoProfile -File .\Test-Fault-Injection.ps1
#>
[CmdletBinding()]
param([switch]$KeepArtifacts)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RepoRoot = $PSScriptRoot
$VideoScript = Join-Path $RepoRoot 'Compress-Video.ps1'
$ImageScript = Join-Path $RepoRoot 'Compress-Image.ps1'
$Pwsh = (Get-Command pwsh -ErrorAction Stop).Source

$Ffmpeg = if ($env:FBE_FFMPEG) { $env:FBE_FFMPEG } elseif (Test-Path -LiteralPath 'D:\dev\ffmpeg\bin\ffmpeg.exe') { 'D:\dev\ffmpeg\bin\ffmpeg.exe' } else { (Get-Command ffmpeg -ErrorAction SilentlyContinue).Source }
if (-not $Ffmpeg) { throw '找不到 ffmpeg.exe（可用 FBE_FFMPEG 指定）。' }
$Vips = if ($env:VIPS_HOME) {
    $candidate = Join-Path $env:VIPS_HOME 'bin\vips.exe'
    if (-not (Test-Path -LiteralPath $candidate)) { $candidate = Join-Path $env:VIPS_HOME 'vips.exe' }
    $candidate
} else { (Get-Command vips.exe -ErrorAction SilentlyContinue).Source }
if (-not $Vips) { throw '找不到 vips.exe（可用 VIPS_HOME 指定）。' }

$WorkRoot = Join-Path ([IO.Path]::GetTempPath()) ('fbe-fault-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Path $WorkRoot -Force | Out-Null

$script:Pass = 0
$script:Fail = 0
$script:Skip = 0
$script:DeniedDirs = New-Object System.Collections.Generic.List[string]

function Add-Result {
    param([string]$Area, [string]$Check, [string]$Expected, [string]$Actual, [string]$Verdict)
    $color = if ($Verdict -eq 'PASS') { 'Green' } elseif ($Verdict -eq 'FAIL') { 'Red' } else { 'Gray' }
    Write-Host ("[{0}] {1} :: {2} —— 期望 {3}，实际 {4}" -f $Verdict, $Area, $Check, $Expected, $Actual) -ForegroundColor $color
    if ($Verdict -eq 'PASS') { $script:Pass++ } elseif ($Verdict -eq 'FAIL') { $script:Fail++ } else { $script:Skip++ }
    [void]$script:Results.Add([pscustomobject]@{ Area = $Area; Check = $Check; Expected = $Expected; Actual = $Actual; Verdict = $Verdict })
}
$script:Results = New-Object System.Collections.Generic.List[object]

function Invoke-Engine {
    param([string]$Script, [string[]]$Arguments, [string]$LogDirectory = '')
    $argList = @('-NoProfile', '-NonInteractive', '-File', $Script) + $Arguments
    if ($LogDirectory) { $argList += @('-LogDirectory', $LogDirectory) }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $out = & $Pwsh @argList 2>&1
    $sw.Stop()
    return [pscustomobject]@{
        ExitCode = $LASTEXITCODE
        Output   = (($out | ForEach-Object { [string]$_ }) -join "`n")
        Seconds  = $sw.Elapsed.TotalSeconds
    }
}

function New-RgbJpeg([string]$Path, [int]$W = 640, [int]$H = 480) {
    Add-Type -AssemblyName System.Drawing
    $bmp = [System.Drawing.Bitmap]::new($W, $H)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    try {
        $g.Clear([System.Drawing.Color]::DimGray)
        $g.FillRectangle([System.Drawing.Brushes]::Orange, 30, 30, [int]($W - 60), [int]($H - 60))
    } finally { $g.Dispose() }
    try { $bmp.Save($Path, [System.Drawing.Imaging.ImageFormat]::Jpeg) } finally { $bmp.Dispose() }
}

function Get-Sha([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

try {
    # -------------------------------------------------- 1. 输出目录 ACL 拒写
    Write-Host "`n--- 1. 输出目录 ACL 拒写 ---" -ForegroundColor Cyan
    do {
        $dir = Join-Path $WorkRoot 'acl'
        $src = Join-Path $dir 'src'; $out = Join-Path $dir 'out'; $log = Join-Path $dir 'logs'
        New-Item -ItemType Directory -Path $src, $out, $log -Force | Out-Null
        New-RgbJpeg (Join-Path $src 'a.jpg')

        $user = "$env:USERDOMAIN\$env:USERNAME"
        & icacls $out /deny "${user}:(OI)(CI)(W)" 2>&1 | Out-Null
        $script:DeniedDirs.Add($out)
        # 确认拒绝真的生效：写一个探针文件，期望失败。
        $probeFailed = $false
        try {
            [IO.File]::WriteAllText((Join-Path $out 'probe.txt'), 'x')
        } catch { $probeFailed = $true }
        Add-Result 'ACL 拒写' '前置：ACL 拒绝生效' '探针写入失败' $(if ($probeFailed) { '失败' } else { '居然写成功' }) $(if ($probeFailed) { 'PASS' } else { 'FAIL' })

        $run = Invoke-Engine $ImageScript @('-InputPath', $src, '-OutputPath', $out, '-TargetFormat', 'WebP', '-Profile', 'photo', '-MinGainPercent', '0', '-VipsPath', $Vips, '-ExitWithCode') $log
        Add-Result 'ACL 拒写' '退出码非 0' 'exit≠0' "exit=$($run.ExitCode)" $(if ($run.ExitCode -ne 0) { 'PASS' } else { 'FAIL' })
        Add-Result 'ACL 拒写' '不挂死' '<120s' ("{0:N1}s" -f $run.Seconds) $(if ($run.Seconds -lt 120) { 'PASS' } else { 'FAIL' })

        $reports = @(Get-ChildItem -LiteralPath $log -Filter 'report-image-*.csv' -File -ErrorAction SilentlyContinue)
        $failedRow = $false
        if ($reports.Count -gt 0) {
            $rows = @(Import-Csv -LiteralPath $reports[0].FullName)
            $failedRow = @($rows | Where-Object Status -eq 'FAILED').Count -eq 1
        }
        Add-Result 'ACL 拒写' '记录到逐文件 FAILED' '1 行 FAILED' $(if ($failedRow) { '有' } else { '没有' }) $(if ($failedRow) { 'PASS' } else { 'FAIL' })

        $products = @(Get-ChildItem -LiteralPath $out -File -Recurse -ErrorAction SilentlyContinue | Where-Object Extension -in @('.webp', '.jpg'))
        Add-Result 'ACL 拒写' '没有产出图片' '0 个' "$($products.Count) 个" $(if ($products.Count -eq 0) { 'PASS' } else { 'FAIL' })

        $partial = @(Get-ChildItem -LiteralPath $out -File -Recurse -ErrorAction SilentlyContinue | Where-Object Name -like '*.partial*')
        Add-Result 'ACL 拒写' '不留 partial 残留' '0 个' "$($partial.Count) 个" $(if ($partial.Count -eq 0) { 'PASS' } else { 'FAIL' })
    } while ($false)

    # -------------------------------------------------- 2. UNC 断链
    Write-Host "`n--- 2. UNC 路径不可达 ---" -ForegroundColor Cyan
    do {
        $dir = Join-Path $WorkRoot 'unc'
        $src = Join-Path $dir 'src'; $log = Join-Path $dir 'logs'
        New-Item -ItemType Directory -Path $src, $log -Force | Out-Null
        New-RgbJpeg (Join-Path $src 'a.jpg')
        $deadUnc = '\\127.0.0.1\fbe-missing-share\out'

        $run = Invoke-Engine $ImageScript @('-InputPath', $src, '-OutputPath', $deadUnc, '-TargetFormat', 'WebP', '-Profile', 'photo', '-MinGainPercent', '0', '-VipsPath', $Vips, '-ExitWithCode') $log
        Add-Result 'UNC 断链' '退出码非 0' 'exit≠0' "exit=$($run.ExitCode)" $(if ($run.ExitCode -ne 0) { 'PASS' } else { 'FAIL' })
        Add-Result 'UNC 断链' '不挂死' '<120s' ("{0:N1}s" -f $run.Seconds) $(if ($run.Seconds -lt 120) { 'PASS' } else { 'FAIL' })
        $mentionsPath = $run.Output -match 'fbe-missing-share'
        Add-Result 'UNC 断链' '报错里带出问题路径' '含 fbe-missing-share' $(if ($mentionsPath) { '含' } else { '不含' }) $(if ($mentionsPath) { 'PASS' } else { 'FAIL' })
    } while ($false)

    # -------------------------------------------------- 3. 目标文件被独占锁定
    Write-Host "`n--- 3. 目标文件被独占锁定（-Overwrite） ---" -ForegroundColor Cyan
    do {
        $dir = Join-Path $WorkRoot 'locked'
        $src = Join-Path $dir 'src'; $out = Join-Path $dir 'out'; $log = Join-Path $dir 'logs'
        New-Item -ItemType Directory -Path $src, $out, $log -Force | Out-Null
        & $Ffmpeg -v error -nostdin -y -f lavfi -i 'testsrc2=size=320x240:rate=15:duration=2' -c:v libx264 -preset ultrafast -crf 20 -pix_fmt yuv420p (Join-Path $src 'clip.mp4') 2>&1 | Out-Null

        $dest = Join-Path $out 'clip.hevc.mp4'
        $oldBytes = [byte[]]::new(12345)
        [IO.File]::WriteAllBytes($dest, $oldBytes)
        $oldSha = Get-Sha $dest

        $stream = [IO.File]::Open($dest, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        try {
            $run = Invoke-Engine $VideoScript @('-InputPath', $src, '-OutputPath', $out, '-OutputMode', 'external', '-Overwrite', '-Encoder', 'x265', '-Preset', 'ultrafast', '-CRF', '34', '-MinGainPercent', '0', '-EstimateSampleSeconds', '0', '-NoProgress', '-ExitWithCode') $log
        } finally {
            $stream.Dispose()
        }

        Add-Result '目标锁定' '退出码非 0' 'exit≠0' "exit=$($run.ExitCode)" $(if ($run.ExitCode -ne 0) { 'PASS' } else { 'FAIL' })
        Add-Result '目标锁定' '不挂死' '<180s' ("{0:N1}s" -f $run.Seconds) $(if ($run.Seconds -lt 180) { 'PASS' } else { 'FAIL' })

        $newSha = Get-Sha $dest
        Add-Result '目标锁定' '旧文件字节未被破坏' 'SHA-256 不变' $(if ($newSha -eq $oldSha) { '不变' } else { '已变' }) $(if ($newSha -eq $oldSha) { 'PASS' } else { 'FAIL' })

        $baks = @(Get-ChildItem -LiteralPath $out -File -ErrorAction SilentlyContinue | Where-Object Name -like '*.fbe-bak-*')
        Add-Result '目标锁定' '不留 .fbe-bak-*' '0 个' "$($baks.Count) 个" $(if ($baks.Count -eq 0) { 'PASS' } else { 'FAIL' })

        $partial = @(Get-ChildItem -LiteralPath $out -File -Recurse -ErrorAction SilentlyContinue | Where-Object Name -like '*.partial*')
        Add-Result '目标锁定' '不留 .partial 半截产物' '0 个' "$($partial.Count) 个" $(if ($partial.Count -eq 0) { 'PASS' } else { 'FAIL' })

        $reports = @(Get-ChildItem -LiteralPath $log -Filter 'report-*.csv' -File -ErrorAction SilentlyContinue)
        $hasFailed = $false
        if ($reports.Count -gt 0) {
            $rows = @(Import-Csv -LiteralPath $reports[0].FullName)
            $hasFailed = @($rows | Where-Object Status -eq 'FAILED').Count -ge 1
        }
        Add-Result '目标锁定' '记录到 FAILED' '>=1 行' $(if ($hasFailed) { '有' } else { '没有' }) $(if ($hasFailed) { 'PASS' } else { 'FAIL' })
    } while ($false)

    # -------------------------------------------------- 4. 明确未覆盖
    Write-Host "`n--- 4. 未覆盖项（显式标注） ---" -ForegroundColor Cyan
    Add-Result '未覆盖' '磁盘写满（ENOSPC）' '需容量受限卷' '本机无法构造，未覆盖' 'SKIP'
    Add-Result '未覆盖' '跨卷发布回滚全链路' '需可控的 ReplaceFile 失败卷' '由 Test-Media-Contract 源码契约覆盖' 'SKIP'
}
finally {
    foreach ($d in $script:DeniedDirs) {
        try { & icacls $d /remove:d "$env:USERDOMAIN\$env:USERNAME" 2>&1 | Out-Null } catch { }
    }
    if (-not $KeepArtifacts) {
        try { Remove-Item -LiteralPath $WorkRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
}

$total = $script:Pass + $script:Fail
Write-Host ""
if ($script:Fail -eq 0) {
    Write-Host "故障注入回归：PASS $($script:Pass) / FAIL 0 / SKIP $($script:Skip)（共 $total 项判定 + $($script:Skip) 项标注未覆盖）" -ForegroundColor Green
    exit 0
}
Write-Host "故障注入回归：PASS $($script:Pass) / FAIL $($script:Fail) / SKIP $($script:Skip)（共 $total 项判定）" -ForegroundColor Red
if (-not $KeepArtifacts) { Write-Host "临时目录已清理（加 -KeepArtifacts 可保留）。" }
exit 1
