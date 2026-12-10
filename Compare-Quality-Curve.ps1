#Requires -Version 7.0
<#
.SYNOPSIS
    质量-码率曲线：同一片源上跑编码器阶梯，用 VMAF/SSIM/PSNR 找出"等质量点"。

.DESCRIPTION
    回答"AMF 的 QP 26 相当于 x265 的 CRF 几、体积差多少"。AMF 是 CQP（恒定 QP），x265 是 CRF
    （恒定质量因子），两边的数字**不能直接比**：同一组 22/24 在两种速率控制下不是同一件事。
    唯一可比的是"同一条片源上，两条曲线在某个质量分处各自的体积"——这个脚本就是把两条曲线
    量出来，并把 AMF 每个点投影到 x265 曲线上，给出等质量的体积差。

    流程（每一步都用仓库里现有的东西，不另造编码路径）：
      1. 对每个阶梯点调用 Compress-Video.ps1 真编码一次（-MinGainPercent 0、-NoDecodeVerify，
         只为了拿到"这套参数在这条源上的真实体积"）；
      2. 对每个产物调用 Measure-Quality.ps1（点源复用，不重复实现度量）算 VMAF/SSIM/PSNR；
      3. 写 curve.csv，并在控制台打印曲线与等质量建议。

    代价：N 个点 = N 次真编码 + N 次解码比对。默认阶梯是 x265 CRF 20/22/24/26 与 AMF QP
    22/24/26/28 共 8 点，长片请先给 -MaxSeconds 截一段，或者用 -DryRun 先看计划。

    -DryRun 只打印计划（点、输出目录、命令），不编码、不建目录，用来确认阶梯与成本。

.PARAMETER SourcePath
    固定片源。只读，不会修改它。

.PARAMETER OutputDirectory
    工作目录（编码产物、日志、curve.csv 都在这）。默认 .\quality-curve-<时间戳>。

.PARAMETER CrfValues
    x265 阶梯，默认 20,22,24,26。

.PARAMETER QpValues
    AMF 阶梯，默认 22,24,26,28；QP 越小质量越高，与 CRF 同向。

.PARAMETER Encoders
    x265 / amf-hevc / both（默认 both）。AMF 不可用（非 AMD 或驱动没装）时该组自动整组跳过，
    并在 CSV 里留一行说明，而不是静默少点。

.PARAMETER MaxSeconds
    只取源的前 N 秒做曲线（0 = 整条）。截断只影响本次测量，不改源文件。

.PARAMETER Preset
    引擎的 -Preset，默认 live（实拍档），与日常使用口径一致。

.PARAMETER DryRun
    只打印计划，不编码、不建目录、不写 CSV。

.PARAMETER LibraryOnly
    只定义函数，供其它脚本点源。

.EXAMPLE
    .\Compare-Quality-Curve.ps1 -SourcePath "D:\src\clip.mp4" -MaxSeconds 60 -DryRun

.EXAMPLE
    .\Compare-Quality-Curve.ps1 -SourcePath "D:\src\clip.mp4" -MaxSeconds 60 -Encoders both
#>
[CmdletBinding()]
param(
    [string]$SourcePath = "",
    [string]$OutputDirectory = "",
    # 阶梯用字符串收：pwsh -File 传 "20,28" 会被当成整数 2028，这里自己按逗号/空格拆。
    [string[]]$CrfValues = @("20", "22", "24", "26"),
    [string[]]$QpValues = @("22", "24", "26", "28"),
    [ValidateSet("x265", "amf-hevc", "both")][string]$Encoders = "both",
    [ValidateRange(0, 86400)][int]$MaxSeconds = 0,
    [ValidateSet("live", "movie", "mmd")][string]$Preset = "live",
    [switch]$DryRun,
    [switch]$LibraryOnly
)

$ErrorActionPreference = "Stop"

function ConvertTo-Ladder {
    param([string[]]$Values, [string]$Name)
    # "20,22" / "20 22" / 20 / "20, 22" 都收；越界直接报错，不让它到引擎里才炸。
    $list = New-Object System.Collections.Generic.List[int]
    foreach ($value in $Values) {
        foreach ($token in ($value -split '[,;\s]+')) {
            if (-not $token) { continue }
            $parsed = 0
            if (-not [int]::TryParse($token, [ref]$parsed)) { throw "$Name 不是整数：$token" }
            if ($parsed -lt 0 -or $parsed -gt 51) { throw "$Name 越界（0~51）：$parsed" }
            $list.Add($parsed)
        }
    }
    if ($list.Count -eq 0) { throw "$Name 至少给一个值" }
    return $list.ToArray()
}

function Get-CurvePlan {
    param(
        [Parameter(Mandatory)][string]$Source,
        [int[]]$Crf = @(20, 22, 24, 26),
        [int[]]$Qp = @(22, 24, 26, 28),
        [string]$Encoders = "both",
        [int]$MaxSeconds = 0,
        [string]$Preset = "live",
        [string]$OutputRoot = ""
    )
    # 计划的生成与执行分开：DryRun 与测试都只看这个函数，不需要真编码。
    if (-not $OutputRoot) { $OutputRoot = Join-Path (Get-Location).Path ("quality-curve-" + (Get-Date -Format "yyyyMMdd-HHmmss")) }
    $points = New-Object System.Collections.Generic.List[object]
    if ($Encoders -in @("x265", "both")) {
        foreach ($crfPoint in $Crf) {
            $points.Add([pscustomobject]@{
                Encoder = "x265"; Target = [int]$crfPoint; Label = "CRF $crfPoint"
                OutputDir = Join-Path $OutputRoot ("x265-crf" + $crfPoint)
            })
        }
    }
    if ($Encoders -in @("amf-hevc", "both")) {
        foreach ($qpPoint in $Qp) {
            $points.Add([pscustomobject]@{
                Encoder = "amf-hevc"; Target = [int]$qpPoint; Label = "QP $qpPoint"
                OutputDir = Join-Path $OutputRoot ("amf-qp" + $qpPoint)
            })
        }
    }
    return [pscustomobject]@{
        Source = $Source
        MaxSeconds = $MaxSeconds
        Preset = $Preset
        OutputRoot = $OutputRoot
        Points = $points.ToArray()
    }
}

function Test-AmfAvailable {
    param([string]$Ffmpeg = "ffmpeg")
    # 只看构建/驱动里有没有 hevc_amf：没有就整组跳过，让用户在 CSV 里看到原因。
    $out = & $Ffmpeg -hide_banner -h encoder=hevc_amf 2>&1
    return ($LASTEXITCODE -eq 0 -and (($out -join "`n") -match 'hevc_amf'))
}

function Find-CurveProduct {
    param([Parameter(Mandatory)][string]$Directory)
    # 引擎在 external 模式下把产物写成 <base>.hevc.mp4；清单与日志不算产物。
    $file = Get-ChildItem -LiteralPath $Directory -Filter "*.hevc.mp4" -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notlike "*.ffmpeg-batch.json" } | Sort-Object Length -Descending | Select-Object -First 1
    if ($file) { return $file.FullName }
    return ""
}

function Get-EqualQualityHints {
    param([object[]]$Rows)
    # 等质量投影：对每个 AMF 点，找 VMAF 最接近的 x265 点，报体积差（正=AMF 更小）。
    $hints = New-Object System.Collections.Generic.List[string]
    $x265 = @($Rows | Where-Object { $_.Encoder -eq "x265" -and $_.Status -eq "OK" -and $_.VmafMean -ne "" })
    $amf = @($Rows | Where-Object { $_.Encoder -eq "amf-hevc" -and $_.Status -eq "OK" -and $_.VmafMean -ne "" })
    if ($x265.Count -eq 0 -or $amf.Count -eq 0) {
        $hints.Add("等质量投影需要两边都有可用点（x265=$($x265.Count) / AMF=$($amf.Count)），本次跳过")
        return $hints.ToArray()
    }
    foreach ($a in $amf) {
        $best = $x265 | Sort-Object { [math]::Abs([double]$_.VmafMean - [double]$a.VmafMean) } | Select-Object -First 1
        $dv = [double]$a.VmafMean - [double]$best.VmafMean
        $ds = ([double]$best.OutputMB - [double]$a.OutputMB) / [double]$best.OutputMB * 100
        $hints.Add(("AMF {0}（VMAF {1}）≈ x265 {2}（VMAF {3}，差 {4:N2} 分）；体积 {5:N2} MB vs {6:N2} MB，AMF 省 {7:N1}%" -f `
            $a.Label, $a.VmafMean, $best.Label, $best.VmafMean, $dv, $a.OutputMB, $best.OutputMB, $ds))
    }
    return $hints.ToArray()
}

function Format-CurveReport {
    param([object[]]$Rows, [string[]]$Hints)
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("编码器 | 目标 | 状态 | 体积(MB) | 码率(kbps) | VMAF | SSIM | PSNR")
    foreach ($r in $Rows) {
        $lines.Add(("{0} | {1} | {2} | {3} | {4} | {5} | {6} | {7}" -f `
            $r.Encoder, $r.Label, $r.Status, $r.OutputMB, $r.BitrateKbps, $r.VmafMean, $r.SsimAll, $r.PsnrAvg))
    }
    if ($Hints.Count -gt 0) {
        $lines.Add("")
        $lines.Add("等质量投影（CQP 与 CRF 的数字本身不可比，只能按同一条源上的质量对齐）：")
        foreach ($h in $Hints) { $lines.Add("  - " + $h) }
    }
    return ($lines -join [Environment]::NewLine)
}

if ($LibraryOnly) { return }

try {
    if (-not $SourcePath -or -not (Test-Path -LiteralPath $SourcePath -PathType Leaf)) {
        Write-Host "用法：.\Compare-Quality-Curve.ps1 -SourcePath <源> [-MaxSeconds N] [-Encoders x265|amf-hevc|both] [-DryRun]" -ForegroundColor Yellow
        exit 2
    }
    $plan = Get-CurvePlan -Source $SourcePath -Crf (ConvertTo-Ladder $CrfValues "CrfValues") -Qp (ConvertTo-Ladder $QpValues "QpValues") -Encoders $Encoders -MaxSeconds $MaxSeconds -Preset $Preset -OutputRoot $OutputDirectory

    if ($DryRun) {
        Write-Host ("计划：{0} 个点（{1}）| 源 {2} | 截断 {3} | 输出 {4}" -f `
            $plan.Points.Count, $Encoders, $SourcePath, $(if ($MaxSeconds -gt 0) { "$MaxSeconds 秒" } else { "整条" }), $plan.OutputRoot)
        foreach ($p in $plan.Points) { Write-Host ("  - {0,-9} {1,-6} -> {2}" -f $p.Encoder, $p.Label, $p.OutputDir) }
        Write-Host "（-DryRun：不建目录、不编码、不写 CSV）"
        exit 0
    }

    if (-not $OutputDirectory) { $plan.OutputRoot = Join-Path (Get-Location).Path ("quality-curve-" + (Get-Date -Format "yyyyMMdd-HHmmss")) }
    $root = $plan.OutputRoot
    New-Item -ItemType Directory -Force -Path $root | Out-Null

    $amfOk = Test-AmfAvailable
    # 引擎是批量引擎、没有 -Start/-Duration，截断就先做一份样本：-c copy 不重编码，质量口径不变。
    $curveSource = $SourcePath
    if ($MaxSeconds -gt 0) {
        $sample = Join-Path $root "source-sample-$($MaxSeconds)s.mp4"
        & ffmpeg -hide_banner -loglevel error -y -t "$MaxSeconds" -i $SourcePath -c copy $sample
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $sample)) { throw "截取样本失败（-c copy，前 $MaxSeconds 秒）" }
        $curveSource = $sample
    }
    $engine = Join-Path $PSScriptRoot "Compress-Video.ps1"
    $measure = Join-Path $PSScriptRoot "Measure-Quality.ps1"
    if (-not (Test-Path -LiteralPath $engine -PathType Leaf)) { throw "找不到 Compress-Video.ps1：$engine" }
    if (-not (Test-Path -LiteralPath $measure -PathType Leaf)) { throw "找不到 Measure-Quality.ps1：$measure" }
    . $measure -LibraryOnly

    $csv = Join-Path $root "curve.csv"
    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($point in $plan.Points) {
        $outDir = $point.OutputDir
        $logDir = Join-Path $outDir "log"
        New-Item -ItemType Directory -Force -Path $outDir | Out-Null
        $status = "OK"; $note = ""; $product = ""; $row = $null
        if ($point.Encoder -eq "amf-hevc" -and -not $amfOk) {
            $status = "SKIPPED_NO_AMF"; $note = "构建里没有 hevc_amf（非 AMD 或驱动未装）"
        } else {
            Write-Host ("编码 {0} {1} ..." -f $point.Encoder, $point.Label)
            $engineArgs = @(
                "-NoProfile", "-File", $engine,
                "-InputPath", $curveSource, "-OutputPath", $outDir, "-LogDir", $logDir,
                "-Profile", $Preset, "-MinGainPercent", "0", "-NoDecodeVerify", "-NoProgress"
            )
            if ($point.Encoder -eq "amf-hevc") {
                $engineArgs += @("-Encoder", "amf-hevc", "-AmfQpI", "$($point.Target)", "-AmfQpP", "$([math]::Min(51, $point.Target + 2))")
            } else {
                # 必须显式钉住 x265：-Encoder auto 在 8-bit SDR 上会走 AMF，而 AMF 是 CQP、根本不看 -CRF，
                # 结果就是"CRF 20 和 28 体积一模一样"这种假曲线。
                $engineArgs += @("-Encoder", "x265", "-CRF", "$($point.Target)")
            }
            $engineOut = & pwsh @engineArgs 2>&1
            if ($LASTEXITCODE -ne 0) {
                $status = "ENCODE_FAILED"; $note = (($engineOut | Select-Object -Last 2) -join " ").Trim()
            } else {
                $product = Find-CurveProduct -Directory $outDir
                if (-not $product) { $status = "NO_PRODUCT"; $note = "编码成功但没有 .hevc.mp4 产物（可能被判跳过）" }
            }
        }
        if ($status -eq "OK") {
            try {
                $row = Invoke-QualityMeasure -Source $curveSource -Encoded $product -Csv ""
                $status = "OK"
            } catch {
                $status = "MEASURE_FAILED"; $note = $_.Exception.Message
            }
        }
        $entry = [pscustomobject]@{
            Encoder = $point.Encoder; Label = $point.Label; Target = $point.Target; Status = $status
            OutputMB = if ($row) { [double]$row.EncodedSizeMB } else { 0 }
            BitrateKbps = if ($row) { [double]$row.BitrateKbps } else { 0 }
            VmafMean = if ($row) { $row.VmafMean } else { "" }
            SsimAll = if ($row) { $row.SsimAll } else { "" }
            PsnrAvg = if ($row) { $row.PsnrAvg } else { "" }
            Note = $note
        }
        $rows.Add($entry)
        Write-Host ("  -> {0} 体积={1} MB VMAF={2} {3}" -f $status, $entry.OutputMB, $entry.VmafMean, $note)
    }

    $hints = Get-EqualQualityHints -Rows $rows.ToArray()
    $csvRows = $rows | Select-Object Encoder, Label, Target, Status, OutputMB, BitrateKbps, VmafMean, SsimAll, PsnrAvg, Note
    $csvRows | Export-Csv -LiteralPath $csv -NoTypeInformation -Encoding utf8BOM
    $report = Format-CurveReport -Rows $rows.ToArray() -Hints $hints
    Write-Host ""
    Write-Host $report
    Write-Host ""
    Write-Host ("曲线 CSV：{0}" -f $csv)
    $failed = @($rows | Where-Object { $_.Status -in @("ENCODE_FAILED", "MEASURE_FAILED", "NO_PRODUCT") }).Count
    exit ($(if ($failed -eq 0) { 0 } else { 3 }))
}
catch {
    Write-Host ("曲线测量失败：" + $_.Exception.Message) -ForegroundColor Red
    exit 3
}
