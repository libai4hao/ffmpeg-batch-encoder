#Requires -Version 7.0
# TEST-COUNT: 24
<#
.SYNOPSIS
    Test-Quality-Measure.ps1 — V3.29.111 质量分旁路脚本（Measure-Quality.ps1）测试。
.DESCRIPTION
    用 lavfi 现做一对 4 秒小片（源 + 高/低两档产物），断言旁路度量本身的行为：
    退出码分层（2 = 用法/文件不存在，3 = 比对失败）、-LibraryOnly 不测量、
    VMAF 单调（低档分必须低于高档）、SSIM/PSNR 都解析得出、CSV 22 列且追加不覆盖、
    -NoVmaf 只留 SSIM、-MaxSeconds 真的截断、跨分辨率产物自动缩放并写进 Note、
    受益百分比与体积一致。
#>
[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-quality-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
    [switch]$KeepArtifacts
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$results = [System.Collections.Generic.List[object]]::new()
function Add-Result {
    param([string]$Area, [string]$Check, [string]$Expected, [string]$Actual, [string]$Verdict)
    $script:results.Add([pscustomobject]@{
        Area = $Area; Check = $Check; Expected = $Expected; Actual = $Actual; Verdict = $Verdict
    })
    Write-Host ("  [{0}] {1} :: {2}（期望『{3}』实际『{4}』）" -f $Verdict, $Area, $Check, $Expected, $Actual)
}

$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$pwsh = (Get-Command pwsh -ErrorAction Stop).Source
$script = Join-Path $PSScriptRoot 'Measure-Quality.ps1'

New-Item -ItemType Directory -Path $WorkDirectory -Force | Out-Null
$WorkDirectory = (Resolve-Path -LiteralPath $WorkDirectory).Path

function Invoke-Quality {
    param([string[]]$Arguments)
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $script:pwsh
    foreach ($a in @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $script:script)) {
        $psi.ArgumentList.Add($a)
    }
    foreach ($a in $Arguments) { $psi.ArgumentList.Add($a) }
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $p = [System.Diagnostics.Process]::Start($psi)
    $stdout = $p.StandardOutput.ReadToEnd()
    $stderr = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Stdout = $stdout; Stderr = $stderr }
}

# ---- 0. 静态：文件存在 + BOM ----
$existsOk = Test-Path -LiteralPath $script -PathType Leaf
Add-Result -Area 'Static' -Check '脚本在磁盘上' -Expected '存在' -Actual ($(if ($existsOk) { '存在' } else { '缺失' })) `
    -Verdict ($(if ($existsOk) { 'PASS' } else { 'FAIL' }))

$bomOk = $false
if ($existsOk) {
    $bytes = [System.IO.File]::ReadAllBytes($script)
    $bomOk = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
}
Add-Result -Area 'Static' -Check 'UTF-8 BOM' -Expected '带 BOM' -Actual ($(if ($bomOk) { '带 BOM' } else { '缺 BOM' })) `
    -Verdict ($(if ($bomOk) { 'PASS' } else { 'FAIL' }))

if (-not $existsOk) {
    Write-Host '脚本缺失，后续用例无法执行。' -ForegroundColor Red
    exit 1
}

# ---- 1. 素材：源 / 高档 / 低档 / 缩水分辨率 / 纯音频 ----
$src = Join-Path $WorkDirectory 'source.mp4'
$high = Join-Path $WorkDirectory 'high.mp4'
$low = Join-Path $WorkDirectory 'low.mp4'
$small = Join-Path $WorkDirectory 'small.mp4'
$audioOnly = Join-Path $WorkDirectory 'tone.wav'

& $ffmpeg -hide_banner -loglevel error -y -f lavfi -i "testsrc2=size=320x240:rate=25:duration=4" -c:v libx264 -crf 12 -pix_fmt yuv420p $src
& $ffmpeg -hide_banner -loglevel error -y -i $src -c:v libx264 -crf 18 -pix_fmt yuv420p $high
& $ffmpeg -hide_banner -loglevel error -y -i $src -c:v libx264 -crf 40 -pix_fmt yuv420p $low
& $ffmpeg -hide_banner -loglevel error -y -i $src -vf "scale=160:120" -c:v libx264 -crf 18 -pix_fmt yuv420p $small
& $ffmpeg -hide_banner -loglevel error -y -f lavfi -i "sine=frequency=440:duration=1" $audioOnly

$csvMain = Join-Path $WorkDirectory 'quality-main.csv'
$csvNoVmaf = Join-Path $WorkDirectory 'quality-novmaf.csv'

# ---- 2. 用法与输入错误：退出码要分层 ----
$rHelp = Invoke-Quality -Arguments @()
Add-Result -Area 'Usage' -Check '缺参数' -Expected 'exit=2' -Actual ("exit=" + $rHelp.ExitCode) `
    -Verdict ($(if ($rHelp.ExitCode -eq 2) { 'PASS' } else { 'FAIL' }))

$rMissing = Invoke-Quality -Arguments @('-SourcePath', (Join-Path $WorkDirectory 'nope.mp4'), '-EncodedPath', $low, '-OutputCsv', (Join-Path $WorkDirectory 'never.csv'))
$missingOk = $rMissing.ExitCode -eq 2 -and $rMissing.Stdout -match '不存在' -and -not (Test-Path -LiteralPath (Join-Path $WorkDirectory 'never.csv'))
Add-Result -Area 'Usage' -Check '源不存在' -Expected 'exit=2 + 提示不存在 + 不建 CSV' `
    -Actual ("exit=" + $rMissing.ExitCode + " 提示=$([bool]($rMissing.Stdout -match '不存在'))") `
    -Verdict ($(if ($missingOk) { 'PASS' } else { 'FAIL' }))

$rAudio = Invoke-Quality -Arguments @('-SourcePath', $audioOnly, '-EncodedPath', $low, '-OutputCsv', (Join-Path $WorkDirectory 'never2.csv'))
$audioOk = $rAudio.ExitCode -eq 3 -and ($rAudio.Stdout + $rAudio.Stderr) -match '没有视频流'
Add-Result -Area 'Usage' -Check '纯音频无视频流' -Expected 'exit=3 + 说明没有视频流' `
    -Actual ("exit=" + $rAudio.ExitCode + " 提示=$([bool](($rAudio.Stdout + $rAudio.Stderr) -match '没有视频流'))") `
    -Verdict ($(if ($audioOk) { 'PASS' } else { 'FAIL' }))

# ---- 3. 正常测量：高档 + 低档各一行 ----
$rHigh = Invoke-Quality -Arguments @('-SourcePath', $src, '-EncodedPath', $high, '-OutputCsv', $csvMain)
$rLow = Invoke-Quality -Arguments @('-SourcePath', $src, '-EncodedPath', $low, '-OutputCsv', $csvMain)
$rows = @()
if (Test-Path -LiteralPath $csvMain) { $rows = @(Import-Csv -LiteralPath $csvMain) }

$highOk = $rHigh.ExitCode -eq 0 -and $rows.Count -ge 1 -and [double]$rows[0].VmafMean -ge 90
Add-Result -Area 'Measure' -Check 'CRF 18 高档 VMAF' -Expected 'exit=0 且 VMAF ≥ 90' `
    -Actual ("exit=" + $rHigh.ExitCode + " VMAF=" + $(if ($rows.Count -ge 1) { $rows[0].VmafMean } else { '无' })) `
    -Verdict ($(if ($highOk) { 'PASS' } else { 'FAIL' }))

$lowOk = $false
$detail = '无数据'
if ($rows.Count -ge 2) {
    $h = [double]$rows[0].VmafMean; $l = [double]$rows[1].VmafMean
    $lowOk = $rLow.ExitCode -eq 0 -and $l -lt $h -and ($h - $l) -ge 3
    $detail = "高档=$h 低档=$l"
}
Add-Result -Area 'Measure' -Check 'VMAF 随 CRF 单调下降' -Expected '低档至少低 3 分' -Actual $detail `
    -Verdict ($(if ($lowOk) { 'PASS' } else { 'FAIL' }))

$metricOk = $false
if ($rows.Count -ge 1) {
    $r = $rows[0]
    $metricOk = [double]$r.SsimAll -gt 0.5 -and [double]$r.PsnrAvg -gt 10 -and
        [double]$r.VmafMin -le [double]$r.VmafMean -and [double]$r.VmafHarmonic -le [double]$r.VmafMean
}
Add-Result -Area 'Measure' -Check 'SSIM/PSNR/VMAF 最小值与调和值都在' -Expected '三个数都在且 min/调和 ≤ 均值' `
    -Actual ($(if ($rows.Count -ge 1) { "SSIM=$($rows[0].SsimAll) PSNR=$($rows[0].PsnrAvg) min=$($rows[0].VmafMin) 调和=$($rows[0].VmafHarmonic)" } else { '无' })) `
    -Verdict ($(if ($metricOk) { 'PASS' } else { 'FAIL' }))

$headerOk = $false
$headerCount = 0
if (Test-Path -LiteralPath $csvMain) {
    $header = (Get-Content -LiteralPath $csvMain -TotalCount 1)
    $headerCount = @($header -split ',').Count
    $headerOk = $headerCount -eq 22 -and $header.StartsWith('Timestamp,Source,Encoded,') -and $header.EndsWith(',Note')
}
Add-Result -Area 'CSV' -Check '表头 22 列且顺序固定' -Expected '22 列，Timestamp 开头、Note 结尾' -Actual "$headerCount 列" `
    -Verdict ($(if ($headerOk) { 'PASS' } else { 'FAIL' }))

$appendOk = $rows.Count -eq 2 -and $rows[0].Encoded -ne $rows[1].Encoded
Add-Result -Area 'CSV' -Check '两次测量追加不覆盖' -Expected '2 行且路径不同' -Actual ("$($rows.Count) 行") `
    -Verdict ($(if ($appendOk) { 'PASS' } else { 'FAIL' }))

$gainOk = $false
$gainDetail = '无数据'
if ($rows.Count -ge 1) {
    $r = $rows[0]
    $expectedGain = (1 - [double]$r.EncodedSizeMB / [double]$r.SourceSizeMB) * 100
    $gainOk = [math]::Abs([double]$r.GainPercent - $expectedGain) -le 0.05
    $gainDetail = "列=$($r.GainPercent) 算=$([math]::Round($expectedGain, 2))"
}
Add-Result -Area 'CSV' -Check 'GainPercent 与体积自洽' -Expected '误差 ≤ 0.05' -Actual $gainDetail `
    -Verdict ($(if ($gainOk) { 'PASS' } else { 'FAIL' }))

$tsOk = $false
if ($rows.Count -ge 1) { $tsOk = $rows[0].Timestamp -match '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$' }
Add-Result -Area 'CSV' -Check '时间戳格式' -Expected 'yyyy-MM-dd HH:mm:ss' -Actual ($(if ($rows.Count -ge 1) { $rows[0].Timestamp } else { '无' })) `
    -Verdict ($(if ($tsOk) { 'PASS' } else { 'FAIL' }))

# ---- 4. -NoVmaf：只算 SSIM/PSNR ----
$rNoVmaf = Invoke-Quality -Arguments @('-SourcePath', $src, '-EncodedPath', $low, '-OutputCsv', $csvNoVmaf, '-NoVmaf')
$nvRows = @()
if (Test-Path -LiteralPath $csvNoVmaf) { $nvRows = @(Import-Csv -LiteralPath $csvNoVmaf) }
$noVmafOk = $rNoVmaf.ExitCode -eq 0 -and $nvRows.Count -eq 1 -and
    [string]::IsNullOrEmpty($nvRows[0].VmafMean) -and [double]$nvRows[0].SsimAll -gt 0
Add-Result -Area 'NoVmaf' -Check '跳过后 VMAF 空、SSIM 有值' -Expected 'exit=0 + VMAF 空 + SSIM 有值' `
    -Actual ("exit=" + $rNoVmaf.ExitCode + " VMAF='$(if ($nvRows.Count -ge 1) { $nvRows[0].VmafMean } else { '无' })' SSIM='$(if ($nvRows.Count -ge 1) { $nvRows[0].SsimAll } else { '无' })'") `
    -Verdict ($(if ($noVmafOk) { 'PASS' } else { 'FAIL' }))

# ---- 5. -MaxSeconds：只比前 2 秒 ----
$csvClip = Join-Path $WorkDirectory 'quality-clip.csv'
$rClip = Invoke-Quality -Arguments @('-SourcePath', $src, '-EncodedPath', $high, '-OutputCsv', $csvClip, '-MaxSeconds', '2')
$clipRows = @()
if (Test-Path -LiteralPath $csvClip) { $clipRows = @(Import-Csv -LiteralPath $csvClip) }
$clipOk = $rClip.ExitCode -eq 0 -and $clipRows.Count -eq 1 -and [double]$clipRows[0].MeasuredSeconds -eq 2
Add-Result -Area 'MaxSeconds' -Check '只比前 2 秒' -Expected 'MeasuredSeconds=2' `
    -Actual ("exit=" + $rClip.ExitCode + " 秒=" + $(if ($clipRows.Count -ge 1) { $clipRows[0].MeasuredSeconds } else { '无' })) `
    -Verdict ($(if ($clipOk) { 'PASS' } else { 'FAIL' }))

# ---- 6. 跨分辨率：产物 160x120 要对齐回 320x240 再比，并写进 Note ----
$csvSmall = Join-Path $WorkDirectory 'quality-small.csv'
$rSmall = Invoke-Quality -Arguments @('-SourcePath', $src, '-EncodedPath', $small, '-OutputCsv', $csvSmall)
$smallRows = @()
if (Test-Path -LiteralPath $csvSmall) { $smallRows = @(Import-Csv -LiteralPath $csvSmall) }
$smallOk = $rSmall.ExitCode -eq 0 -and $smallRows.Count -eq 1 -and
    [double]$smallRows[0].VmafMean -gt 0 -and $smallRows[0].Note -match '已缩放'
Add-Result -Area 'Scale' -Check '产物分辨率小于源' -Expected 'exit=0 + 有分数 + Note 写明缩放' `
    -Actual ("exit=" + $rSmall.ExitCode + " VMAF=" + $(if ($smallRows.Count -ge 1) { $smallRows[0].VmafMean } else { '无' }) + " Note=" + $(if ($smallRows.Count -ge 1) { $smallRows[0].Note } else { '无' })) `
    -Verdict ($(if ($smallOk) { 'PASS' } else { 'FAIL' }))

# ---- 7. 控制台摘要：一行分数 + CSV 落点，用户不打开 CSV 也知道结果 ----
$summaryOk = $rHigh.Stdout -match 'VMAF 均值' -and $rHigh.Stdout -match 'SSIM' -and $rHigh.Stdout -match 'CSV：'
Add-Result -Area 'Output' -Check '控制台摘要' -Expected '含 VMAF 均值 / SSIM / CSV 路径' -Actual ($rHigh.Stdout.Trim() -replace "`r`n", ' | ') `
    -Verdict ($(if ($summaryOk) { 'PASS' } else { 'FAIL' }))

# ---- 8. -LibraryOnly：点源只拿函数，不测量 ----
$probeCsv = Join-Path $WorkDirectory 'library-only.csv'
$dotSource = & {
    . $script -LibraryOnly
    [pscustomobject]@{
        HasMeasure = [bool](Get-Command Invoke-QualityMeasure -ErrorAction SilentlyContinue)
        HasFormat = [bool](Get-Command Format-QualitySummary -ErrorAction SilentlyContinue)
    }
}
$libOk = $dotSource.HasMeasure -and $dotSource.HasFormat -and -not (Test-Path -LiteralPath $probeCsv) -and
    $dotSource.HasMeasure -and (@($script:QualityColumns).Count -eq 22)
Add-Result -Area 'LibraryOnly' -Check '点源不测量、函数与列定义可复用' -Expected '函数在 + 无 CSV + 22 列' `
    -Actual ("函数=$($dotSource.HasMeasure)/$($dotSource.HasFormat) 列=$(@($script:QualityColumns).Count)") `
    -Verdict ($(if ($libOk) { 'PASS' } else { 'FAIL' }))

# ---- 9. 曲线脚本（V3.29.113）：计划、阶梯解析、越界与真跑一点 ----
$curveScript = Join-Path $PSScriptRoot 'Compare-Quality-Curve.ps1'
$curveExists = Test-Path -LiteralPath $curveScript -PathType Leaf
$curveBom = $false
if ($curveExists) {
    $cb = [System.IO.File]::ReadAllBytes($curveScript)
    $curveBom = $cb.Length -ge 3 -and $cb[0] -eq 0xEF -and $cb[1] -eq 0xBB -and $cb[2] -eq 0xBF
}
Add-Result -Area 'Curve' -Check '曲线脚本存在且带 BOM' -Expected '存在 + 带 BOM' -Actual ("exists=$curveExists bom=$curveBom") `
    -Verdict ($(if ($curveExists -and $curveBom) { 'PASS' } else { 'FAIL' }))

function Invoke-Curve {
    param([string[]]$Arguments)
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $script:pwsh
    foreach ($a in @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $curveScript)) { $psi.ArgumentList.Add($a) }
    foreach ($a in $Arguments) { $psi.ArgumentList.Add($a) }
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false
    $p = [System.Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEnd(); $err = $p.StandardError.ReadToEnd(); $p.WaitForExit()
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Stdout = $out; Stderr = $err }
}

if ($curveExists) {
    $dryRoot = Join-Path $WorkDirectory 'curve-dry'
    $rDry = Invoke-Curve -Arguments @('-SourcePath', $src, '-MaxSeconds', '1', '-OutputDirectory', $dryRoot, '-DryRun')
    $dryPoints = @([regex]::Matches(($rDry.Stdout + $rDry.Stderr), '(?m)^\s+- (x265|amf-hevc)\s')).Count
    $dryOk = $rDry.ExitCode -eq 0 -and $dryPoints -eq 8 -and -not (Test-Path -LiteralPath $dryRoot)
    Add-Result -Area 'Curve' -Check '-DryRun 出 8 点计划且不建目录' -Expected 'exit=0 + 8 点 + 目录不存在' `
        -Actual ("exit=" + $rDry.ExitCode + " 点=" + $dryPoints + " 建目录=" + (Test-Path -LiteralPath $dryRoot)) `
        -Verdict ($(if ($dryOk) { 'PASS' } else { 'FAIL' }))

    $rLadder = Invoke-Curve -Arguments @('-SourcePath', $src, '-Encoders', 'x265', '-CrfValues', '20,22', '-DryRun')
    $ladderOk = $rLadder.ExitCode -eq 0 -and ($rLadder.Stdout -match 'CRF 20') -and ($rLadder.Stdout -match 'CRF 22') -and
        ($rLadder.Stdout -notmatch 'CRF 2022')
    Add-Result -Area 'Curve' -Check '逗号阶梯按两个点解析' -Expected 'CRF 20 + CRF 22（不是 2022）' `
        -Actual (($rLadder.Stdout -split "`n" | Where-Object { $_ -match 'CRF' }) -join ' / ') `
        -Verdict ($(if ($ladderOk) { 'PASS' } else { 'FAIL' }))

    $rBad = Invoke-Curve -Arguments @('-SourcePath', $src, '-CrfValues', '52', '-DryRun')
    $badOk = $rBad.ExitCode -eq 3 -and ($rBad.Stdout + $rBad.Stderr) -match '越界'
    Add-Result -Area 'Curve' -Check '越界阶梯在计划阶段就拒' -Expected 'exit=3 + 提示越界' `
        -Actual ("exit=" + $rBad.ExitCode) -Verdict ($(if ($badOk) { 'PASS' } else { 'FAIL' }))

    $rNoSrc = Invoke-Curve -Arguments @('-SourcePath', (Join-Path $WorkDirectory 'nope.mp4'), '-DryRun')
    Add-Result -Area 'Curve' -Check '源不存在' -Expected 'exit=2' -Actual ("exit=" + $rNoSrc.ExitCode) `
        -Verdict ($(if ($rNoSrc.ExitCode -eq 2) { 'PASS' } else { 'FAIL' }))

    # 真跑一点：只钉 x265（auto 在 8-bit SDR 上会走 AMF，AMF 是 CQP、不看 CRF）
    $curveRoot = Join-Path $WorkDirectory 'curve-run'
    $rRun = Invoke-Curve -Arguments @('-SourcePath', $src, '-MaxSeconds', '2', '-Encoders', 'x265', '-CrfValues', '34', '-OutputDirectory', $curveRoot)
    $curveCsv = Join-Path $curveRoot 'curve.csv'
    $curveRows = @()
    if (Test-Path -LiteralPath $curveCsv) { $curveRows = @(Import-Csv -LiteralPath $curveCsv) }
    $runOk = $rRun.ExitCode -eq 0 -and $curveRows.Count -eq 1 -and $curveRows[0].Status -eq 'OK' -and [double]$curveRows[0].VmafMean -gt 0
    Add-Result -Area 'Curve' -Check '单点真跑出曲线行' -Expected 'exit=0 + 1 行 OK + 有 VMAF' `
        -Actual ("exit=" + $rRun.ExitCode + " 行=" + $curveRows.Count + " 状态=" + $(if ($curveRows.Count -ge 1) { $curveRows[0].Status } else { '无' }) + " VMAF=" + $(if ($curveRows.Count -ge 1) { $curveRows[0].VmafMean } else { '无' })) `
        -Verdict ($(if ($runOk) { 'PASS' } else { 'FAIL' }))

    $curveCols = if ($curveRows.Count -ge 1) { @($curveRows[0].PSObject.Properties.Name).Count } else { 0 }
    $colsOk = $curveCols -eq 10
    Add-Result -Area 'Curve' -Check 'curve.csv 列数固定' -Expected '10 列' -Actual "$curveCols 列" `
        -Verdict ($(if ($colsOk) { 'PASS' } else { 'FAIL' }))
}

# ---- 汇总 ----
$pass = @($results | Where-Object Verdict -eq 'PASS').Count
$fail = @($results | Where-Object Verdict -eq 'FAIL').Count
Write-Host ""
Write-Host ("质量分旁路测试：PASS {0} / FAIL {1}（共 {2} 项）" -f $pass, $fail, $results.Count)
if (-not $KeepArtifacts -and $fail -eq 0) {
    Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
} else {
    Write-Host ("工作目录保留：{0}" -f $WorkDirectory)
}
exit ($(if ($fail -eq 0) { 0 } else { 1 }))
