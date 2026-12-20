#Requires -Version 5.1
# TEST-COUNT: 22
<#
.SYNOPSIS
    在新机器上验证"解压即用"：只要 PowerShell 7 + ffmpeg，不碰仓库、不设环境变量。
    图片链路另需 libvips，缺了只 SKIP 并说明，不算失败。

.DESCRIPTION
    为什么单独有这个脚本：`Test-Publish-Bundle.ps1` 已经验了本机发的包能解压、
    能跑 `selftest --engines`，但它跑在开发机上——仓库在、pwsh 7 在、ffmpeg 在
    PATH 里、所有路径都是 ASCII。真正会翻车的是另一台 Windows：

      * 只有 Windows PowerShell 5.1，没有 pwsh 7（引擎 `#Requires -Version 7.0`）；
      * ffmpeg 没进 PATH，或者进 PATH 的是别的构建；
      * 解压目录带空格与中文（`C:\Users\张三\Desktop\新 目录\`）；
      * 环境里还有 `FBE_REPO` 之类的变量，把引擎指回开发机的仓库。

    这个脚本把这些逐条当作前置条件与断言来跑：解压到带空格+中文的临时目录、
    清掉 `FBE_REPO`、用随包 exe 跑 `selftest --engines`，再用随包 `Compress-Video.ps1`
    真压一个 4 秒合成样片，最后检查产物、日志与退出码。

    跑法（把 zip 拷到目标机，仓库不需要存在）：

        pwsh -NoProfile -File .\Verify-Bundle-OnNewMachine.ps1 -BundleZip D:\下载\fbe-queue-3.29.91-win-x64.zip

    加 `-Keep` 保留临时目录看现场。全部通过退出码 0，有失败退出码 1。

.PARAMETER BundleZip
    `Publish-Queue.ps1 -Bundle -Zip` 产出的 zip。

.PARAMETER WorkRoot
    解压与跑测试的根目录，默认 `%TEMP%`。目录名会故意带空格与中文。

.PARAMETER Keep
    结束后不删临时目录与产物。
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$BundleZip,
    [string]$WorkRoot = $env:TEMP,
    [switch]$Keep
)

$ErrorActionPreference = 'Stop'
$script:total = 0
$script:pass = 0
$script:skip = 0
$script:fail = 0

function Check([bool]$Condition, [string]$Name, [string]$Actual) {
    $script:total++
    if ($Condition) {
        $script:pass++
        Write-Host ("[PASS] {0}" -f $Name) -ForegroundColor Green
    } else {
        $script:fail++
        Write-Host ("[FAIL] {0} —— 实际：{1}" -f $Name, $Actual) -ForegroundColor Red
    }
}

# 本机不具备判定条件（可选外部依赖缺失）时的降级：算进总数，但既不算通过也不算失败。
# 明细必须写清为什么判不了——否则"SKIP"会变成掩盖问题的口袋。
function Skip([string]$Name, [string]$Why) {
    $script:total++
    $script:skip++
    Write-Host ("[SKIP] {0} —— {1}" -f $Name, $Why) -ForegroundColor Yellow
}

function New-Section([string]$Text) {
    Write-Host ""
    Write-Host ("== {0} ==" -f $Text) -ForegroundColor Cyan
}

function Get-ToolVersion([string]$Exe, [string[]]$Arguments) {
    try {
        $out = & $Exe @Arguments 2>&1
        return (($out | ForEach-Object { [string]$_ }) -join ' ').Trim()
    } catch {
        return "调用失败：$($_.Exception.Message)"
    }
}

# ----------------------------------------------
# 0. 机器与环境报告（不判对错，只留证据）
# ----------------------------------------------
New-Section '这台机器'
$os = try { Get-CimInstance Win32_OperatingSystem } catch { $null }
$osText = if ($os) { "$($os.Caption) $($os.Version)（Build $($os.BuildNumber)）" } else { [Environment]::OSVersion.VersionString }
$cpu = try { (Get-CimInstance Win32_Processor | Select-Object -First 1).Name } catch { '未知' }
$freeGb = try { [math]::Round((Get-PSDrive -Name ($env:SystemDrive.Substring(0, 1))).Free / 1GB, 1) } catch { -1 }
Write-Host ("操作系统：{0}" -f $osText)
Write-Host ("CPU：{0}" -f $cpu.Trim())
Write-Host ("系统盘可用：{0} GB" -f $freeGb)
Write-Host ("当前 PowerShell：{0} {1}（{2}）" -f $PSVersionTable.PSVersion, $PSVersionTable.PSEdition, $PSHOME)
Write-Host ("进程架构：{0}" -f [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture)
foreach ($ev in @('FBE_REPO', 'FBE_HOME', 'FBE_QUEUE_REPO')) {
    if (Test-Path -LiteralPath "Env:$ev") { Write-Host ("环境变量 {0} = {1}（本脚本会清掉）" -f $ev, (Get-Item -LiteralPath "Env:$ev").Value) -ForegroundColor Yellow }
}

# ----------------------------------------------
# 1. 前置条件：zip、pwsh 7、ffmpeg（必需）、libvips（可选）
# ----------------------------------------------
New-Section '前置条件'
Check (Test-Path -LiteralPath $BundleZip -PathType Leaf) 'zip 存在' $BundleZip
$zipItem = if (Test-Path -LiteralPath $BundleZip -PathType Leaf) { Get-Item -LiteralPath $BundleZip } else { $null }
Check ($null -ne $zipItem -and $zipItem.Length -gt 1MB) 'zip 大于 1 MB（不是空壳）' ("{0:N1} MB" -f ($(if ($zipItem) { $zipItem.Length / 1MB } else { 0 })))

$pwshCmd = Get-Command pwsh -ErrorAction SilentlyContinue
$pwshPath = if ($pwshCmd) { $pwshCmd.Source } else { '' }
$pwshText = if ($pwshPath) { (& $pwshPath -NoProfile -Command '$PSVersionTable.PSVersion.ToString()' 2>&1 | Out-String).Trim() } else { '未安装' }
Check ($pwshPath -ne '') '找到 pwsh（引擎 #Requires -Version 7.0，Windows 自带的 5.1 不够）' $pwshText
$pwshMajor = 0
if ($pwshPath -ne '' -and $pwshText -match '^(\d+)\.') { $pwshMajor = [int]$Matches[1] }
Check ($pwshMajor -ge 7) 'pwsh 主版本 >= 7' $pwshText

$ffmpegCmd = Get-Command ffmpeg -ErrorAction SilentlyContinue
$ffmpegPath = if ($ffmpegCmd) { $ffmpegCmd.Source } else { '' }
$ffmpegText = if ($ffmpegPath) { (Get-ToolVersion $ffmpegPath @('-version')).Split("`n")[0] } else { '未安装' }
Check ($ffmpegPath -ne '') 'ffmpeg 在 PATH 里（随包不带 ffmpeg，目标机必须自备）' $ffmpegText
if ($ffmpegText.Length -gt 120) { $ffmpegText = $ffmpegText.Substring(0, 120) + " …" }
Write-Host ("ffmpeg：{0}" -f $ffmpegText)

# libvips 只服务图片链路：没有它，视频/音频/队列照常，`selftest --engines` 会把图片两项
# 判成 SKIP（V3.29.94）。所以这里不判"必须有"，但要留证据，并确认 vipsheader 与它同目录
# ——引擎在两处不一致时是直接拒绝，不跨目录拼版本。
$vipsExe = ''
$vipsHome = $env:VIPS_HOME
if (-not [string]::IsNullOrWhiteSpace($vipsHome)) {
    foreach ($candidate in @((Join-Path $vipsHome 'bin\vips.exe'), (Join-Path $vipsHome 'vips.exe'))) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $vipsExe = $candidate; break }
    }
}
if ($vipsExe -eq '') {
    $vipsCmd = Get-Command vips.exe -ErrorAction SilentlyContinue
    if ($vipsCmd) { $vipsExe = $vipsCmd.Source }
}
if ($vipsExe -ne '') {
    $vipsHeader = Join-Path (Split-Path -Parent $vipsExe) 'vipsheader.exe'
    Check (Test-Path -LiteralPath $vipsHeader -PathType Leaf) 'libvips 与 vipsheader 同目录（图片链路可用）' ("找到 $vipsExe，缺 $vipsHeader")
    Write-Host ("libvips：{0}" -f $vipsExe)
} else {
    Skip 'libvips 可用（VIPS_HOME / PATH，可选）' '没装 libvips：视频/音频/队列不受影响，图片链路的自检项会 SKIP'
}

# 环境变量清干净，避免引擎被指回开发机
foreach ($ev in @('FBE_REPO', 'FBE_HOME', 'FBE_QUEUE_REPO')) {
    if (Test-Path -LiteralPath "Env:$ev") { Remove-Item -LiteralPath "Env:$ev" -Force }
}

# ----------------------------------------------
# 2. 解压到"带空格 + 中文"的目录
# ----------------------------------------------
New-Section '解压'
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$room = Join-Path $WorkRoot ("fbe 新机 验证 $stamp")
$zipRoom = Join-Path $room 'zip 解压 出来的包'
New-Item -ItemType Directory -Path $zipRoom -Force | Out-Null
Write-Host ("临时目录：{0}" -f $room)
Check (($zipRoom -match '\s') -and ($zipRoom -match '[^\x00-\x7F]')) '解压路径同时含空格与中文（考的是引号与编码）' $zipRoom

Expand-Archive -LiteralPath $BundleZip -DestinationPath $zipRoom -Force
$exe = Get-ChildItem -LiteralPath $zipRoom -Filter 'fbe-queue.exe' -Recurse -File | Select-Object -First 1
Check ($null -ne $exe) '解压后找得到 fbe-queue.exe' ($(if ($exe) { $exe.FullName } else { '没找到' }))
$appRoot = if ($exe) { $exe.DirectoryName } else { $zipRoom }
$engineDir = Join-Path $appRoot 'engine'
$bundleRelFiles = @('Compress-Video.ps1', 'Compress-Audio.ps1', 'Compress-Image.ps1', 'lib\Fbe.Common.ps1')
# V3.29.125 Phase 1：职责模块随包校验覆盖 video/image/audio/gpu/common。
foreach ($moduleArea in @('video', 'image', 'audio', 'gpu', 'common')) {
    $bundleRelFiles += @(Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot (Join-Path 'lib' $moduleArea)) -Filter '*.ps1' -File -ErrorAction SilentlyContinue | Sort-Object Name | ForEach-Object { 'lib' + '\' + $moduleArea + '\' + $_.Name })
}
foreach ($rel in $bundleRelFiles) {
    Check (Test-Path -LiteralPath (Join-Path $engineDir $rel) -PathType Leaf) ("engine\{0} 在包里" -f $rel) $engineDir
}

# ----------------------------------------------
# 3. 随包自检：selftest --engines
# ----------------------------------------------
New-Section '随包自检'
$selfTestLog = & $exe.FullName selftest --engines 2>&1
$selfTestCode = $LASTEXITCODE
$selfTestText = (($selfTestLog | ForEach-Object { [string]$_ }) -join "`n")
Check ($selfTestCode -eq 0) 'selftest --engines 退出码 0' $selfTestCode
Check ($selfTestText -notmatch 'FAIL\s+[1-9]') '自检汇总里没有 FAIL' (($selfTestText -split "`n" | Where-Object { $_ -match 'FAIL' } | Select-Object -Last 2) -join ' / ')
Check ($selfTestText -match 'engine') '自检输出里出现 engine 字样（旁证，不是强断言）' (($selfTestText -split "`n" | Select-Object -Last 1))

# ----------------------------------------------
# 4. 真压一个 4 秒合成样片
# ----------------------------------------------
New-Section '端到端编码'
$srcDir = Join-Path $room '源 素材'
$outDir = Join-Path $room '输出 结果'
$logDir = Join-Path $room '日志 目录'
New-Item -ItemType Directory -Path $srcDir, $outDir, $logDir -Force | Out-Null
$sample = Join-Path $srcDir '新机 验证 样片.mp4'
& $ffmpegPath -hide_banner -loglevel error -y -f lavfi -i 'testsrc=size=320x180:rate=25' -t 4 -pix_fmt yuv420p -c:v libx264 -preset ultrafast $sample 2>&1 | Out-Null
if (-not (Test-Path -LiteralPath $sample -PathType Leaf)) {
    # 目标机的 ffmpeg 没编 libx264 时退回 mpeg4，只为造个 4 秒样片
    & $ffmpegPath -hide_banner -loglevel error -y -f lavfi -i 'testsrc=size=320x180:rate=25' -t 4 -pix_fmt yuv420p -c:v mpeg4 $sample 2>&1 | Out-Null
}
Check ((Test-Path -LiteralPath $sample -PathType Leaf) -and ((Get-Item -LiteralPath $sample).Length -gt 10KB)) '合成样片生成（4 秒 320×180）' $sample

$engineScript = Join-Path $engineDir 'Compress-Video.ps1'
$engineArgs = @('-NoProfile', '-File', $engineScript, '-InputPath', $srcDir, '-OutputPath', $outDir, '-LogDirectory', $logDir, '-Profile', 'live', '-NoProgress')
$runLog = & $pwshPath @engineArgs 2>&1
$runCode = $LASTEXITCODE
$runText = (($runLog | ForEach-Object { [string]$_ }) -join "`n")
Check ($runCode -eq 0) '随包 Compress-Video.ps1 退出码 0' ("退出码 $runCode；" + (($runText -split "`n" | Select-Object -Last 3) -join ' / '))

$products = @(Get-ChildItem -LiteralPath $outDir -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -eq '.mp4' })
Check ($products.Count -ge 1) '输出目录里有 mp4 产物' ("$($products.Count) 个")
Check (($products | Measure-Object -Property Length -Sum).Sum -gt 10KB) '产物不是 0 字节' ("{0:N0} 字节" -f (($products | Measure-Object -Property Length -Sum).Sum))
$reports = @(Get-ChildItem -LiteralPath $logDir -Recurse -File -Filter 'report-*.csv' -ErrorAction SilentlyContinue)
Check ($reports.Count -ge 1) '日志目录里有 report-*.csv' ("$($reports.Count) 个")
$events = @(Get-ChildItem -LiteralPath $logDir -Recurse -File -Filter '*.jsonl' -ErrorAction SilentlyContinue)
Check ($events.Count -ge 1) '日志目录里有 JSONL 事件流' ("$($events.Count) 个")
Check (-not ($runText -match '找不到引擎脚本目录|找不到主程序')) '没有"找不到引擎/主程序"这类路径错' (($runText -split "`n" | Where-Object { $_ -match '找不到' } | Select-Object -First 2) -join ' / ')

# ----------------------------------------------
# 5. 收尾
# ----------------------------------------------
New-Section '结果'
$summaryColor = if ($script:fail -gt 0) { 'Red' } else { 'Green' }
if ($script:skip -gt 0) {
    Write-Host ("新机器解压即用验证：PASS {0} / SKIP {1} / FAIL {2}（共 {3} 项）" -f $script:pass, $script:skip, $script:fail, $script:total) -ForegroundColor $summaryColor
} else {
    Write-Host ("新机器解压即用验证：PASS {0} / FAIL {1}（共 {2} 项）" -f $script:pass, $script:fail, $script:total) -ForegroundColor $summaryColor
}
if ($script:fail -gt 0) {
    Write-Host ("有 {0} 项判错，见上面 [FAIL] 行。" -f $script:fail) -ForegroundColor Red
}
if ($Keep) {
    Write-Host ("现场已保留：{0}" -f $room)
} else {
    Remove-Item -LiteralPath $room -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host '临时目录已清理（加 -Keep 可保留现场）。'
}
if ($script:fail -gt 0) { exit 1 }
exit 0
