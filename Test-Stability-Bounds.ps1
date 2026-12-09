#Requires -Version 7.0
# TEST-COUNT: 12
<#
.SYNOPSIS
    稳定性边界回归：防休眠请求的成对性、输出根互斥量的释放与接管、进程等待的有界性、
    以及 -RequireCompleteFile 的 fail-closed 行为。

.DESCRIPTION
    这些用例对应 2026-12-03 复核报告里的 P2：都属于"异常路径上资源没收回"类缺陷，
    正常批次跑通看不出问题，所以每条都必须真的走一遍异常出口（空输入、强杀、截断源）。

    覆盖：
      A  视频空目录：不留下未恢复的休眠请求（以前空目录 return 会跳掉恢复调用）
      B  视频正常批次：keep-awake-on / keep-awake-off 严格成对
      C  图片空目录后同一输出根的下一次批次不再 SKIPPED_LOCKED（互斥量已释放）
      D  上一个实例被强杀（abandoned mutex）后能接管并记 mutex-abandoned-adopted
      E  -RequireCompleteFile：有效 JPEG/PNG/WebP 放行，截断的 JPEG/PNG 判 FAILED
      F  静态契约：两脚本的裸 WaitForExit() 只允许出现在"调用方明确不限时"的分支里

.PARAMETER VipsPath
    libvips 的 bin 目录（含 vips.exe / vipsheader.exe）。不在 PATH 时必须传。

.PARAMETER WorkDirectory
    测试工作目录，默认在 %TEMP% 下新建。

.EXAMPLE
    .\Test-Stability-Bounds.ps1 -VipsPath 'C:\vips\bin'
#>
param(
    [string]$VipsPath = $env:VIPS_PATH,
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-stability-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
    [switch]$KeepWorkDirectory
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$repo = $PSScriptRoot
$videoScript = Join-Path $repo 'Compress-Video.ps1'
$imageScript = Join-Path $repo 'Compress-Image.ps1'
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$ffprobe = (Get-Command ffprobe -ErrorAction Stop).Source
$pwshExe = (Get-Process -Id $PID).Path

if ([string]::IsNullOrWhiteSpace($VipsPath)) {
    $vipsCmd = Get-Command vips -ErrorAction SilentlyContinue
    if ($null -eq $vipsCmd) { throw '找不到 vips：请用 -VipsPath 指定 libvips 的 bin 目录（或设置 VIPS_PATH）。' }
    $VipsPath = Split-Path -Parent $vipsCmd.Source
}
$vipsExe = Join-Path $VipsPath 'vips.exe'
if (-not (Test-Path -LiteralPath $vipsExe)) { throw "找不到 vips.exe：$vipsExe" }

New-Item -ItemType Directory -Path $WorkDirectory -Force | Out-Null

$pass = 0
$fail = 0
$testSucceeded = $false

function Check([string]$Name, [bool]$Ok, [string]$Detail = "") {
    if ($Ok) { $script:pass++ } else { $script:fail++ }
    $tag = if ($Ok) { "PASS" } else { "FAIL" }
    Write-Host ("{0,-6}{1,-44}{2}" -f $tag, $Name, $Detail)
}

function Get-LatestEventText([string]$LogDir, [string]$Pattern) {
    if (-not (Test-Path -LiteralPath $LogDir)) { return "" }
    $file = Get-ChildItem -LiteralPath $LogDir -Filter $Pattern -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1
    if ($null -eq $file) { return "" }
    return [IO.File]::ReadAllText($file.FullName)
}

function Get-StatusOf([string]$CsvPath, [string]$FileName) {
    $row = @(Import-Csv -LiteralPath $CsvPath | Where-Object { $_.File -eq $FileName -or $_.Source -eq $FileName })
    if ($row.Count -eq 0) { return "" }
    if ($row[0].PSObject.Properties['Status']) { return [string]$row[0].Status }
    return ""
}

function Get-NamedMutexSuffix([string]$Path) {
    # 与脚本内的 Get-StringSha256(Normalize-FullPath(...)) 保持一致：SHA-256 十六进制，取前 32 位。
    $full = [IO.Path]::GetFullPath($Path)
    $root = [IO.Path]::GetPathRoot($full)
    $normalized = if ($full.Length -gt $root.Length) { $full.TrimEnd('\', '/') } else { $root }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($normalized)))).Replace('-', '').Substring(0, 32) }
    finally { $sha.Dispose() }
}

try {
    # -----------------------------------------------------------------------
    # A. 视频空目录：休眠请求不该被留下
    # -----------------------------------------------------------------------
    $aIn = Join-Path $WorkDirectory 'A-in'
    $aOut = Join-Path $WorkDirectory 'A-out'
    New-Item -ItemType Directory -Path $aIn, $aOut -Force | Out-Null
    & $pwshExe -NoProfile -File $videoScript -InputPath $aIn -OutputPath $aOut -LogDirectory (Join-Path $aOut '_logs') -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 2>&1 | Out-Null
    $aEvents = Get-LatestEventText (Join-Path $aOut '_logs') 'events-*.jsonl'
    $aOn = ([regex]::Matches($aEvents, 'keep-awake-on')).Count
    $aOff = ([regex]::Matches($aEvents, 'keep-awake-off')).Count
    Check '视频/空目录不留下未恢复的休眠请求' (($aOn -eq 0) -and ($aOff -eq 0)) "on=$aOn off=$aOff"
    Check '视频/空目录仍正常收尾' ($aEvents -match 'batch-empty')

    # -----------------------------------------------------------------------
    # B. 视频正常批次：请求与恢复严格成对
    # -----------------------------------------------------------------------
    $bIn = Join-Path $WorkDirectory 'B-in'
    $bOut = Join-Path $WorkDirectory 'B-out'
    New-Item -ItemType Directory -Path $bIn, $bOut -Force | Out-Null
    & $ffmpeg -hide_banner -loglevel error -f lavfi -i 'testsrc=size=64x48:rate=5:duration=1' -c:v libx264 -pix_fmt yuv420p (Join-Path $bIn 'clip.mp4') -y 2>&1 | Out-Null
    & $pwshExe -NoProfile -File $videoScript -InputPath $bIn -OutputPath $bOut -LogDirectory (Join-Path $bOut '_logs') -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 2>&1 | Out-Null
    $bEvents = Get-LatestEventText (Join-Path $bOut '_logs') 'events-*.jsonl'
    $bOn = ([regex]::Matches($bEvents, 'keep-awake-on')).Count
    $bOff = ([regex]::Matches($bEvents, 'keep-awake-off')).Count
    Check '视频/正常批次休眠请求成对' (($bOn -eq 1) -and ($bOff -eq 1)) "on=$bOn off=$bOff"

    # -----------------------------------------------------------------------
    # C. 图片：空目录提前返回后，同一输出根的下一次批次不该被判 LOCKED
    # -----------------------------------------------------------------------
    Add-Type -AssemblyName System.Drawing
    $cIn = Join-Path $WorkDirectory 'C-in'
    $cEmpty = Join-Path $WorkDirectory 'C-empty'
    $cOut = Join-Path $WorkDirectory 'C-out'
    New-Item -ItemType Directory -Path $cIn, $cEmpty, $cOut -Force | Out-Null
    $bmp = New-Object Drawing.Bitmap 64, 48
    try {
        $graphics = [Drawing.Graphics]::FromImage($bmp)
        try { $graphics.Clear([Drawing.Color]::FromArgb(255, 30, 120, 200)) } finally { $graphics.Dispose() }
        $bmp.Save((Join-Path $cIn 'pic.png'), [Drawing.Imaging.ImageFormat]::Png)
    } finally { $bmp.Dispose() }

    & $pwshExe -NoProfile -File $imageScript -InputPath $cEmpty -OutputPath $cOut -LogDirectory (Join-Path $cOut '_logs') -VipsPath $VipsPath 2>&1 | Out-Null
    & $pwshExe -NoProfile -File $imageScript -InputPath $cIn -OutputPath $cOut -LogDirectory (Join-Path $cOut '_logs') -VipsPath $VipsPath 2>&1 | Out-Null
    $cCsv = (Get-ChildItem -LiteralPath (Join-Path $cOut '_logs') -Filter 'report-image-*.csv' -File | Sort-Object LastWriteTime | Select-Object -Last 1).FullName
    $cStatus = Get-StatusOf $cCsv 'pic.png'
    Check '图片/空目录后同根批次不 LOCKED' (($cStatus -ne "") -and ($cStatus -ne 'SKIPPED_LOCKED')) "status=$cStatus"

    # -----------------------------------------------------------------------
    # D. 图片：上一个实例被强杀（abandoned mutex）后能接管
    #    需要"见证"进程持有句柄：命名内核对象在所有句柄关闭时即销毁，那时新进程拿到的是
    #    一个全新对象，不会出现 abandoned 状态。
    # -----------------------------------------------------------------------
    $dOut = Join-Path $WorkDirectory 'D-out'
    New-Item -ItemType Directory -Path $dOut -Force | Out-Null
    $mutexName = 'Global\ffmpeg-batch-encoder-image-' + (Get-NamedMutexSuffix $dOut)
    $holderFlag = Join-Path $WorkDirectory 'holder.flag'
    $witnessFlag = Join-Path $WorkDirectory 'witness.flag'
    $witnessScript = Join-Path $WorkDirectory 'witness.ps1'
    $holderScript = Join-Path $WorkDirectory 'holder.ps1'
    [IO.File]::WriteAllText($witnessScript, @"
`$m = [Threading.Mutex]::new(`$false, '$mutexName')
[IO.File]::WriteAllText('$witnessFlag', 'ok')
Start-Sleep -Seconds 180
"@, (New-Object Text.UTF8Encoding($false)))
    [IO.File]::WriteAllText($holderScript, @"
`$m = [Threading.Mutex]::new(`$false, '$mutexName')
if (-not `$m.WaitOne(0)) { exit 3 }
[IO.File]::WriteAllText('$holderFlag', 'ok')
Start-Sleep -Seconds 120
"@, (New-Object Text.UTF8Encoding($false)))

    $witness = Start-Process -FilePath $pwshExe -ArgumentList @('-NoProfile', '-File', ('"{0}"' -f $witnessScript)) -PassThru
    $waited = 0
    while (-not (Test-Path -LiteralPath $witnessFlag) -and $waited -lt 40) { Start-Sleep -Milliseconds 250; $waited++ }
    $holder = Start-Process -FilePath $pwshExe -ArgumentList @('-NoProfile', '-File', ('"{0}"' -f $holderScript)) -PassThru
    $waited = 0
    while (-not (Test-Path -LiteralPath $holderFlag) -and $waited -lt 40) { Start-Sleep -Milliseconds 250; $waited++ }
    $held = Test-Path -LiteralPath $holderFlag
    if ($held) { Stop-Process -Id $holder.Id -Force; Start-Sleep -Milliseconds 1000 }
    & $pwshExe -NoProfile -File $imageScript -InputPath $cIn -OutputPath $dOut -LogDirectory (Join-Path $dOut '_logs') -VipsPath $VipsPath 2>&1 | Out-Null
    if (-not $witness.HasExited) { Stop-Process -Id $witness.Id -Force }
    $dEvents = Get-LatestEventText (Join-Path $dOut '_logs') 'events-image-*.jsonl'
    $dAdopted = $dEvents -match 'mutex-abandoned-adopted'
    $dCsv = (Get-ChildItem -LiteralPath (Join-Path $dOut '_logs') -Filter 'report-image-*.csv' -File | Sort-Object LastWriteTime | Select-Object -Last 1).FullName
    $dStatus = Get-StatusOf $dCsv 'pic.png'
    Check '图片/强杀后互斥量被接管' ($held -and $dAdopted -and ($dStatus -ne 'SKIPPED_LOCKED')) "held=$held adopted=$dAdopted status=$dStatus"

    # -----------------------------------------------------------------------
    # E. 完整性门禁：有效源必须放行，截断源必须拦下（fail-closed）
    # -----------------------------------------------------------------------
    $eIn = Join-Path $WorkDirectory 'E-in'
    $eOut = Join-Path $WorkDirectory 'E-out'
    New-Item -ItemType Directory -Path $eIn, $eOut -Force | Out-Null
    & $vipsExe copy (Join-Path $cIn 'pic.png') (Join-Path $eIn 'ok.jpg') 2>&1 | Out-Null
    & $vipsExe copy (Join-Path $cIn 'pic.png') (Join-Path $eIn 'ok.webp') 2>&1 | Out-Null
    Copy-Item -LiteralPath (Join-Path $cIn 'pic.png') -Destination (Join-Path $eIn 'ok.png') -Force
    foreach ($pair in @(@('ok.jpg', 'cut.jpg'), @('ok.png', 'cut.png'))) {
        $bytes = [IO.File]::ReadAllBytes((Join-Path $eIn $pair[0]))
        $keep = [int]($bytes.Length * 0.6)
        $sliced = New-Object byte[] $keep
        [Array]::Copy($bytes, $sliced, $keep)
        [IO.File]::WriteAllBytes((Join-Path $eIn $pair[1]), $sliced)
    }
    & $pwshExe -NoProfile -File $imageScript -InputPath $eIn -OutputPath $eOut -LogDirectory (Join-Path $eOut '_logs') -VipsPath $VipsPath -RequireCompleteFile 2>&1 | Out-Null
    $eCsv = (Get-ChildItem -LiteralPath (Join-Path $eOut '_logs') -Filter 'report-image-*.csv' -File | Sort-Object LastWriteTime | Select-Object -Last 1).FullName
    foreach ($name in @('ok.jpg', 'ok.png', 'ok.webp')) {
        $status = Get-StatusOf $eCsv $name
        Check "完整性/有效源放行 $name" (($status -ne "") -and ($status -ne 'FAILED')) "status=$status"
    }
    foreach ($name in @('cut.jpg', 'cut.png')) {
        $status = Get-StatusOf $eCsv $name
        Check "完整性/截断源判 FAILED $name" ($status -eq 'FAILED') "status=$status"
    }

    # -----------------------------------------------------------------------
    # F. 静态契约：裸 WaitForExit() 只允许出现在"调用方明确不限时"的分支
    # -----------------------------------------------------------------------
    foreach ($scriptFile in @($videoScript, $imageScript)) {
        $lines = [IO.File]::ReadAllLines($scriptFile)
        $offenders = New-Object System.Collections.Generic.List[string]
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -notmatch '\.WaitForExit\(\)\s*$') { continue }
            $from = [math]::Max(0, $i - 6)
            $context = ($lines[$from..$i] -join "`n")
            if ($context -notmatch 'TimeoutSeconds = 0' -and $context -notmatch '不限时') {
                $offenders.Add(("L{0}: {1}" -f ($i + 1), $lines[$i].Trim()))
            }
        }
        Check ("静态/{0} 无无界 WaitForExit" -f (Split-Path -Leaf $scriptFile)) ($offenders.Count -eq 0) ($offenders -join ' | ')
    }

    $testSucceeded = ($fail -eq 0)
} finally {
    Write-Host ""
    Write-Host ("稳定性边界回归：PASS {0} / FAIL {1}（工作目录：{2}）" -f $pass, $fail, $WorkDirectory)
    if (-not $KeepWorkDirectory -and $testSucceeded) {
        Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
    } elseif (-not $testSucceeded) {
        Write-Host "工作目录已保留：$WorkDirectory"
    }
}

if (-not $testSucceeded) { exit 1 }
