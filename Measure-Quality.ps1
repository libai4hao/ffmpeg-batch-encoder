#Requires -Version 7.0
<#
.SYNOPSIS
    质量分旁路：对「源 / 产物」一对文件算 VMAF、SSIM、PSNR，写一行 CSV。

.DESCRIPTION
    回答「CRF 20 和 22 到底差多少」这类问题，不参与编码、不改产物：只把两份文件各解码一遍
    做比对。VMAF 用 ffmpeg 自带的 libvmaf（没有这个滤镜时自动降级成只用 SSIM/PSNR，并在
    输出的 Note 列写明原因），SSIM 与 PSNR 走内置滤镜，任何一份 ffmpeg 构建都有。

    比对口径（写死在代码里，避免每次手工敲错）：
      - 统一按源的显示尺寸缩放产物（scale + flags=bicubic），再统一成 yuv420p 送进比对；
        4K 产物与 1080p 源混比、8bit/10bit 混比都不会直接报错。
      - 两端都 setpts 归零并按最短的流截断，抽帧位置从 0 开始对齐。
      - 需要抽样时给 -MaxSeconds，只比前 N 秒（快速回答「大概差多少」）。

    退出码：0 测到分数；2 用法或输入有问题（文件不存在、读不出视频流）；3 比对本身失败。

.PARAMETER SourcePath
    源文件（只读）。

.PARAMETER EncodedPath
    产物文件（只读）。

.PARAMETER OutputCsv
    CSV 落点。默认在当前目录写 quality-measure-<时间戳>.csv；父目录不存在会自动建。

.PARAMETER MaxSeconds
    只比前 N 秒；0 = 整段。抽样时 MeasuredSeconds 列记实际比了多少秒。

.PARAMETER ModelPath
    libvmaf 的模型文件（.json）。为空则用 ffmpeg 构建自带的默认模型。

.PARAMETER NoVmaf
    明确要求跳过 VMAF，只算 SSIM/PSNR（机器慢、或者只想看结构相似度时用）。

.PARAMETER TimeoutSeconds
    单次比对的超时。默认 1800 秒；超时算失败（退出码 3），不会留下半截 CSV 行。

.PARAMETER LibraryOnly
    只定义函数，不跑测量。给其它脚本点源用（Benchmark-Quality-Curve.ps1 就是这样复用的）。

.EXAMPLE
    .\Measure-Quality.ps1 -SourcePath "D:\src\movie.mkv" -EncodedPath "D:\out\movie.hevc.mp4"

.EXAMPLE
    # 只比前 60 秒，结果落到指定 CSV
    .\Measure-Quality.ps1 -SourcePath .\a.mp4 -EncodedPath .\a.hevc.mp4 -MaxSeconds 60 -OutputCsv .\q.csv
#>
[CmdletBinding()]
param(
    [string]$SourcePath = "",
    [string]$EncodedPath = "",
    [string]$OutputCsv = "",
    [ValidateRange(0, 86400)][int]$MaxSeconds = 0,
    [string]$ModelPath = "",
    [switch]$NoVmaf,
    [ValidateRange(10, 86400)][int]$TimeoutSeconds = 1800,
    [string]$FfmpegPath = "ffmpeg",
    [string]$FfprobePath = "ffprobe",
    [switch]$LibraryOnly
)

$ErrorActionPreference = "Stop"

# CSV 列顺序是契约：测试脚本按名字取列，改顺序不影响，删列会。新增列一律加在 Note 之前。
$script:QualityColumns = @(
    "Timestamp", "Source", "Encoded",
    "SourceWidth", "SourceHeight", "SourceFps", "SourceDuration", "SourceSizeMB",
    "EncodedWidth", "EncodedHeight", "EncodedDuration", "EncodedSizeMB",
    "BitrateKbps", "CompressionRatio", "GainPercent",
    "MeasuredSeconds", "VmafMean", "VmafMin", "VmafHarmonic", "SsimAll", "PsnrAvg", "Note"
)

function Format-Invariant([double]$Value, [int]$Digits = 4) {
    # 全项目写 CSV 都用不变文化，中文/法语系统上小数点不会变成逗号，否则 CSV 会错列。
    return ([math]::Round($Value, $Digits)).ToString([System.Globalization.CultureInfo]::InvariantCulture)
}

function ConvertTo-FilterPath([string]$Path) {
    # ffmpeg 滤镜里的路径：正斜杠 + 盘符冒号转义 + 整体单引号，三者缺一都会被 ':' 断句。
    $full = [System.IO.Path]::GetFullPath($Path).Replace('\', '/')
    $escaped = $full -replace ':', '\:'
    return "'" + $escaped + "'"
}

function Get-VideoStreamInfo {
    param([Parameter(Mandatory)][string]$Path, [string]$Ffprobe = "ffprobe")

    $json = & $Ffprobe -v error -select_streams v:0 -show_entries `
        "stream=width,height,r_frame_rate,avg_frame_rate,duration,nb_frames,codec_name,pix_fmt" `
        -show_entries "format=duration,size,bit_rate" -of json -- $Path 2>&1
    if ($LASTEXITCODE -ne 0) { throw "ffprobe 读不了这个文件的视频流：$Path`n$($json -join "`n")" }
    $probe = ($json -join "`n") | ConvertFrom-Json
    $stream = @($probe.streams)[0]
    if (-not $stream) { throw "文件里没有视频流：$Path" }

    $fps = 0.0
    foreach ($candidate in @($stream.avg_frame_rate, $stream.r_frame_rate)) {
        if ([string]$candidate -match '^(\d+)/(\d+)$' -and [double]$Matches[2] -gt 0) {
            $value = [double]$Matches[1] / [double]$Matches[2]
            if ($value -gt 0) { $fps = $value; break }
        }
    }
    $duration = 0.0
    foreach ($candidate in @($stream.duration, $probe.format.duration)) {
        $parsed = 0.0
        if ([double]::TryParse([string]$candidate, [System.Globalization.NumberStyles]::Float,
                [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsed) -and $parsed -gt 0) {
            $duration = $parsed; break
        }
    }
    $sizeBytes = 0L
    if ($probe.format.size) { $sizeBytes = [int64]$probe.format.size }
    if ($sizeBytes -le 0 -and (Test-Path -LiteralPath $Path)) { $sizeBytes = (Get-Item -LiteralPath $Path).Length }

    return [pscustomobject]@{
        Path     = $Path
        Width    = [int]$stream.width
        Height   = [int]$stream.height
        Fps      = $fps
        Duration = $duration
        SizeMB   = [math]::Round($sizeBytes / 1MB, 2)
        Codec    = [string]$stream.codec_name
        PixFmt   = [string]$stream.pix_fmt
    }
}

function Test-VmafAvailable {
    param([string]$Ffmpeg = "ffmpeg")
    # 只看构建里有没有 libvmaf：有就比，没有就退到 SSIM/PSNR，绝不因为缺滤镜整条命令失败。
    $filters = & $Ffmpeg -hide_banner -filters 2>&1
    return [bool](($filters | Select-String -Pattern '^\s*[.TSC]+\s+libvmaf\s' -Quiet) -or
        ($filters | Select-String -Pattern 'libvmaf\s+VV->V' -Quiet))
}

function Invoke-QualityMeasure {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Encoded,
        [int]$MaxSeconds = 0,
        [string]$Model = "",
        [switch]$NoVmaf,
        [int]$TimeoutSeconds = 1800,
        [string]$Ffmpeg = "ffmpeg",
        [string]$Ffprobe = "ffprobe",
        [string]$Csv = "",
        [switch]$Quiet
    )

    if (-not (Test-Path -LiteralPath $Source -PathType Leaf)) { throw "源文件不存在：$Source" }
    if (-not (Test-Path -LiteralPath $Encoded -PathType Leaf)) { throw "产物不存在：$Encoded" }

    $srcInfo = Get-VideoStreamInfo -Path $Source -Ffprobe $Ffprobe
    $encInfo = Get-VideoStreamInfo -Path $Encoded -Ffprobe $Ffprobe
    if ($srcInfo.Width -le 0 -or $srcInfo.Height -le 0) { throw "源文件读不到尺寸：$Source" }

    $useVmaf = (-not $NoVmaf) -and (Test-VmafAvailable -Ffmpeg $Ffmpeg)
    $notes = New-Object System.Collections.Generic.List[string]
    if (-not $useVmaf -and -not $NoVmaf) { $notes.Add("构建里没有 libvmaf，只算了 SSIM/PSNR") }
    if ($encInfo.Width -ne $srcInfo.Width -or $encInfo.Height -ne $srcInfo.Height) {
        $notes.Add("产物 $($encInfo.Width)x$($encInfo.Height) 已缩放到源的 $($srcInfo.Width)x$($srcInfo.Height) 再比对")
    }

    $logDir = Join-Path ([System.IO.Path]::GetTempPath()) ("fbe-quality-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $logDir | Out-Null
    $vmafLog = Join-Path $logDir "vmaf.json"
    # 三个指标都要吃「参考/失真」这一对输入，所以两端各 split 一次，不能把 VMAF 的输出再接给 SSIM。
    $branches = 2 + [int]$useVmaf
    $refLabels = @(); $distLabels = @()
    for ($i = 1; $i -le $branches; $i++) { $refLabels += "[r$i]"; $distLabels += "[d$i]" }
    $filterParts = @()
    $filterParts += "[0:v]setpts=PTS-STARTPTS,split=$branches" + ($refLabels -join "")
    $filterParts += "[1:v]setpts=PTS-STARTPTS,scale=$($srcInfo.Width):$($srcInfo.Height):flags=bicubic,format=yuv420p,split=$branches" + ($distLabels -join "")
    $mapArgs = @()
    $branch = 1
    if ($useVmaf) {
        # 滤镜参数用 ':' 分隔，Windows 盘符必须写成 'C\:/path'（单引号包裹 + 转义冒号）才不会断句。
        $vmafLogArg = ConvertTo-FilterPath $vmafLog
        $vmafArgs = "log_fmt=json:log_path=$($vmafLogArg):n_threads=4"
        if ($Model) {
            if (-not (Test-Path -LiteralPath $Model -PathType Leaf)) { throw "VMAF 模型文件不存在：$Model" }
            $vmafArgs += ":model=path=$(ConvertTo-FilterPath $Model)"
        }
        $filterParts += "$($refLabels[0])$($distLabels[0])libvmaf=$($vmafArgs)[vmafout]"
        $mapArgs += @("-map", "[vmafout]")
        $branch = 2
    }
    $filterParts += "$($refLabels[$branch - 1])$($distLabels[$branch - 1])ssim[ssimout]"
    $filterParts += "$($refLabels[$branch])$($distLabels[$branch])psnr[psnrout]"
    $mapArgs += @("-map", "[ssimout]", "-map", "[psnrout]")

    $args = @(
        "-hide_banner", "-nostdin", "-y",
        "-i", $Source, "-i", $Encoded,
        "-filter_complex", ($filterParts -join ";")
    ) + $mapArgs
    # -t 是输出选项：必须落在 -i 之后、输出文件之前，放到最前面会被当成输入选项。
    if ($MaxSeconds -gt 0) { $args += @("-t", "$MaxSeconds") }
    $args += @("-f", "null", "-")

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $raw = & $Ffmpeg @args 2>&1
    $exit = $LASTEXITCODE
    $sw.Stop()
    $rawText = ($raw | ForEach-Object { [string]$_ }) -join "`n"
    if ($sw.Elapsed.TotalSeconds -gt $TimeoutSeconds) {
        Remove-Item -LiteralPath $logDir -Recurse -Force -ErrorAction SilentlyContinue
        throw "比对超时（> $TimeoutSeconds 秒）：$Encoded"
    }
    if ($exit -ne 0) {
        Remove-Item -LiteralPath $logDir -Recurse -Force -ErrorAction SilentlyContinue
        throw "ffmpeg 比对失败（exit=$exit）：`n$rawText"
    }

    $vmafMean = $null; $vmafMin = $null; $vmafHarmonic = $null
    if ($useVmaf -and (Test-Path -LiteralPath $vmafLog)) {
        try {
            $vmafJson = Get-Content -LiteralPath $vmafLog -Raw | ConvertFrom-Json
            $pooled = $vmafJson.pooled_metrics.vmaf
            if ($pooled) {
                $vmafMean = [double]$pooled.mean
                $vmafMin = [double]$pooled.min
                # 旧版 libvmaf 不一定给 harmonic_mean；缺就留空而不是编一个。
                if ($pooled.PSObject.Properties.Name -contains "harmonic_mean") { $vmafHarmonic = [double]$pooled.harmonic_mean }
            }
        } catch {
            $notes.Add("VMAF 日志解析失败，分数留空")
        }
    }
    if ($useVmaf -and $null -eq $vmafMean) {
        # 兜底：日志文件拿不到时，ffmpeg 仍会在 stderr 打印一行 "VMAF score: x"。
        $scoreMatch = [regex]::Matches($rawText, 'VMAF score:\s*([0-9.]+)')
        if ($scoreMatch.Count -gt 0) { $vmafMean = [double]$scoreMatch[$scoreMatch.Count - 1].Groups[1].Value }
    }

    $ssimAll = $null
    $ssimMatch = [regex]::Matches($rawText, 'All:\s*([0-9.]+)\s*\(([0-9.]+)\)')
    if ($ssimMatch.Count -gt 0) { $ssimAll = [double]$ssimMatch[$ssimMatch.Count - 1].Groups[1].Value }

    $psnrAvg = $null
    $psnrMatch = [regex]::Matches($rawText, 'average:\s*([0-9.]+)')
    if ($psnrMatch.Count -gt 0) { $psnrAvg = [double]$psnrMatch[$psnrMatch.Count - 1].Groups[1].Value }

    if ($null -eq $ssimAll -and $null -eq $vmafMean) { $notes.Add("SSIM / VMAF 都没解析到，检查 ffmpeg 版本或滤镜输出格式") }

    $bitrateKbps = 0.0
    if ($encInfo.Duration -gt 0) { $bitrateKbps = $encInfo.SizeMB * 8 * 1024 / $encInfo.Duration }

    $gainPercent = 0.0
    if ($srcInfo.SizeMB -gt 0) { $gainPercent = [math]::Round((1 - $encInfo.SizeMB / $srcInfo.SizeMB) * 100, 2) }
    $ratio = 0.0
    if ($encInfo.SizeMB -gt 0) { $ratio = [math]::Round($srcInfo.SizeMB / $encInfo.SizeMB, 3) }

    $measured = $encInfo.Duration
    if ($MaxSeconds -gt 0 -and ($measured -le 0 -or $measured -gt $MaxSeconds)) { $measured = $MaxSeconds }

    $row = [ordered]@{
        Timestamp       = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        Source          = $Source
        Encoded         = $Encoded
        SourceWidth     = $srcInfo.Width
        SourceHeight    = $srcInfo.Height
        SourceFps       = (Format-Invariant $srcInfo.Fps 3)
        SourceDuration  = (Format-Invariant $srcInfo.Duration 2)
        SourceSizeMB    = (Format-Invariant $srcInfo.SizeMB 2)
        EncodedWidth    = $encInfo.Width
        EncodedHeight   = $encInfo.Height
        EncodedDuration = (Format-Invariant $encInfo.Duration 2)
        EncodedSizeMB   = (Format-Invariant $encInfo.SizeMB 2)
        BitrateKbps     = (Format-Invariant $bitrateKbps 1)
        CompressionRatio = (Format-Invariant $ratio 3)
        GainPercent     = (Format-Invariant $gainPercent 2)
        MeasuredSeconds = (Format-Invariant $measured 2)
        VmafMean        = $(if ($null -ne $vmafMean) { Format-Invariant $vmafMean 2 } else { "" })
        VmafMin         = $(if ($null -ne $vmafMin) { Format-Invariant $vmafMin 2 } else { "" })
        VmafHarmonic    = $(if ($null -ne $vmafHarmonic) { Format-Invariant $vmafHarmonic 2 } else { "" })
        SsimAll         = $(if ($null -ne $ssimAll) { Format-Invariant $ssimAll 6 } else { "" })
        PsnrAvg         = $(if ($null -ne $psnrAvg) { Format-Invariant $psnrAvg 2 } else { "" })
        Note            = ($notes -join "；")
    }

    if ($Csv) {
        $csvDir = Split-Path -Parent $Csv
        if ($csvDir -and -not (Test-Path -LiteralPath $csvDir)) { New-Item -ItemType Directory -Force -Path $csvDir | Out-Null }
        $exists = Test-Path -LiteralPath $Csv
        $line = ($script:QualityColumns | ForEach-Object { ConvertTo-CsvField ([string]$row[$_]) }) -join ","
        if (-not $exists) {
            $header = ($script:QualityColumns | ForEach-Object { ConvertTo-CsvField $_ }) -join ","
            Set-Content -LiteralPath $Csv -Value $header -Encoding utf8
        }
        Add-Content -LiteralPath $Csv -Value $line -Encoding utf8
    }

    Remove-Item -LiteralPath $logDir -Recurse -Force -ErrorAction SilentlyContinue

    $result = [pscustomobject]$row
    return $result
}

function ConvertTo-CsvField([string]$Value) {
    # 路径里带逗号/引号时按 RFC 4180 转义；空值写空字段，不写 "null"。
    if ($null -eq $Value) { return "" }
    if ($Value -match '[",\r\n]') { return '"' + $Value.Replace('"', '""') + '"' }
    return $Value
}

function Format-QualitySummary($Row) {
    $parts = New-Object System.Collections.Generic.List[string]
    if ($Row.VmafMean) { $parts.Add("VMAF 均值 $($Row.VmafMean)（最低 $($Row.VmafMin)，调和 $($Row.VmafHarmonic)）") }
    if ($Row.SsimAll) { $parts.Add("SSIM $($Row.SsimAll)") }
    if ($Row.PsnrAvg) { $parts.Add("PSNR $($Row.PsnrAvg) dB") }
    $parts.Add("体积 $($Row.SourceSizeMB) → $($Row.EncodedSizeMB) MB（$($Row.GainPercent)%）")
    if ($Row.Note) { $parts.Add("注：$($Row.Note)") }
    return ($parts -join " · ")
}

if ($LibraryOnly) { return }

try {
    if (-not $SourcePath -or -not $EncodedPath) {
        Write-Host "用法：.\Measure-Quality.ps1 -SourcePath <源> -EncodedPath <产物> [-MaxSeconds N] [-OutputCsv <csv>]" -ForegroundColor Yellow
        exit 2
    }
    $csvPath = $OutputCsv
    if (-not $csvPath) {
        $csvPath = Join-Path (Get-Location).Path ("quality-measure-" + (Get-Date -Format "yyyyMMdd-HHmmss") + ".csv")
    }
    # 输入不存在算用法问题（退出码 2），与「比对本身失败」（3）分开，批处理里能据此判断是不是敲错了路径。
    foreach ($inputPath in @($SourcePath, $EncodedPath)) {
        if (-not (Test-Path -LiteralPath $inputPath -PathType Leaf)) {
            Write-Host "输入文件不存在：$inputPath" -ForegroundColor Red
            exit 2
        }
    }
    $row = Invoke-QualityMeasure -Source $SourcePath -Encoded $EncodedPath -MaxSeconds $MaxSeconds `
        -Model $ModelPath -NoVmaf:$NoVmaf -TimeoutSeconds $TimeoutSeconds -Ffmpeg $FfmpegPath -Ffprobe $FfprobePath -Csv $csvPath
    Write-Host (Format-QualitySummary $row)
    Write-Host "CSV：$csvPath"
    exit 0
}
catch {
    Write-Host ("测量失败：" + $_.Exception.Message) -ForegroundColor Red
    exit 3
}
