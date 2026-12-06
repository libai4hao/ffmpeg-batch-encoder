#Requires -Version 7.0
<#
.SYNOPSIS
    图片压测基准：把"同一批真实素材 × 一组参数"跑成可复现的压缩率/耗时/内存/画质对照表。

.DESCRIPTION
    Compress-Image.ps1 管的是"把这一批图压好"，本脚本管的是"换参数到底值不值"：
    对样本目录按 矩阵（Profile × TargetFormat × Quality × MaxLongEdge）逐格跑一遍真实流水线，
    每格读回流水线自己的 CSV（产物、字节数、逐文件耗时、状态），再用 FFmpeg 对源/产物算 PSNR 与 SSIM，
    同时采样 vips 进程的峰值工作集。输出 CSV（逐格）+ JSON（汇总）+ Markdown（可直接贴进文档的表格）。

    为什么复用 Compress-Image.ps1 而不是自己调 vips：压测必须走真正会用的那条路径，
    包括格式推导、alpha 守卫、不变大不发布、完整解码验证；自己写一份 vips 调用测出来的数字不代表线上行为。

    人工并排看图仍然是最后一步：PSNR/SSIM 只是筛掉明显不该发布的档位，不替代人眼判断
    （实测 WebP 的 PSNR 高于 JPEG，但文字/二维码肉眼更糊）。

.PARAMETER InputPath
    样本目录（可多个）。建议按内容分组：人像/风景/截图/透明 PNG/噪点各一个目录。

.PARAMETER WorkRoot
    工作目录，默认 %TEMP%\imgbench-<时间戳>。每格输出在 run-<序号>\out 下。

.PARAMETER Profile
    要测的图片 Profile，可多选（默认 photo）。

.PARAMETER TargetFormat
    要测的目标格式，可多选（默认 Source，即按源推导）。

.PARAMETER Quality
    要测的质量值，可多选；0 表示"用 image-profiles.json 里的默认值"。

.PARAMETER MaxLongEdge
    要测的长边上限，可多选；0 表示不缩放（默认）。

.PARAMETER Recursive
    递归扫描样本目录。

.PARAMETER SampleLimit
    每个样本目录最多取多少张（0 = 不限）。做快速试跑时用。

.PARAMETER NoQualityMetric
    跳过 FFmpeg 质量度量（只出体积/耗时/内存）。没装 FFmpeg 时自动跳过并记 SKIP。

.PARAMETER KeepOutputs
    保留每格产物（默认只保留 CSV/JSON/Markdown，产物随工作目录一起删）。

.PARAMETER CsvPath
.PARAMETER JsonPath
.PARAMETER MarkdownPath
    三份报告的输出路径，默认落在 WorkRoot 下。

.PARAMETER RunTimeoutSeconds
    单格超时（默认 1800 秒），超时杀进程树并记该格 FAILED。

.EXAMPLE
    .\Benchmark-Image-Profile.ps1 -InputPath "D:\Photos\人物" -Quality 75,80,85,88,92

.EXAMPLE
    .\Benchmark-Image-Profile.ps1 -InputPath "D:\Photos\人物" -Quality 85 -MaxLongEdge 0,2560,1920 -TargetFormat Source,WebP

.EXAMPLE
    # 测 JPEG 输出必须给底色，否则流水线的 alpha 守卫会让这一格 0 张、exit 1
    .\Benchmark-Image-Profile.ps1 -InputPath "D:\Photos\截图" -Profile graphics -TargetFormat JPEG -AlphaBackground "255 255 255"

.NOTES
    退出码：0 全部格子跑完（个别格子失败会在报告里标出并计入 exit 1）；1 有格子失败或环境不可用；2 样本为 0。
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string[]]$InputPath,
    [string]$WorkRoot = "",
    # 这几个矩阵维度接受 "-Quality 75,85"（单参数）与 "-Quality 75 85"（数组）两种写法：
    # pwsh -File 传 "75,85" 时会被 PowerShell 当成带千位分隔符的单个整数 7585，必须自己拆。
    [object[]]$Profile = @("photo"),
    [object[]]$TargetFormat = @("Source"),
    [object[]]$Quality = @(0),
    [object[]]$MaxLongEdge = @(0),
    [switch]$Recursive,
    [ValidateRange(0, 100000)][int]$SampleLimit = 0,
    [switch]$NoQualityMetric,
    [switch]$KeepOutputs,
    # 只有目标格是 JPEG 时才需要（流水线在 -TargetFormat JPEG 下强制要求显式底色）。
    # 不传时 JPEG 格会 exit 1，报告里会显示 0 张——这是流水线的显式决策，不是基准脚本坏了。
    [string]$AlphaBackground = "",
    [string]$CsvPath = "",
    [string]$JsonPath = "",
    [string]$MarkdownPath = "",
    [string]$VipsPath = "",
    [string]$FFmpegPath = "",
    [ValidateRange(30, 86400)][int]$RunTimeoutSeconds = 1800
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:RepoRoot = $PSScriptRoot
$script:CompressScript = Join-Path $script:RepoRoot "Compress-Image.ps1"
$script:Pwsh = (Get-Process -Id $PID).Path
$script:Vips = ""
$script:VipsHeader = ""
$script:FFmpeg = ""
$script:Rows = New-Object System.Collections.Generic.List[object]
$script:Started = Get-Date
if ($InputPath.Count -gt 1) {
    Write-Warning ("一次只能测一个输入根（子进程用 pwsh -File 启动，多值数组参数传不过去），本次只测：{0}。其余请分开调用。" -f $InputPath[0])
    $InputPath = @($InputPath[0])
}

# ---------------------------------------------------------------------------
# 基础工具
# ---------------------------------------------------------------------------
function Format-ByteSize([double]$Bytes) {
    if ($Bytes -ge 1GB) { return ("{0:N2} GB" -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ("{0:N2} MB" -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ("{0:N1} KB" -f ($Bytes / 1KB)) }
    return ("{0} B" -f [int]$Bytes)
}

function Format-Clock([double]$Seconds) {
    $span = [TimeSpan]::FromSeconds($Seconds)
    if ($span.TotalHours -ge 1) { return ("{0:hh\:mm\:ss}" -f $span) }
    return ("{0:mm\:ss}" -f $span)
}

function ConvertTo-VipsPath([string]$Path) {
    return ($Path -replace '\\', '/')
}

function Resolve-VipsTool([string]$Candidate) {
    $vips = $null
    if (-not [string]::IsNullOrWhiteSpace($Candidate)) {
        if (Test-Path -LiteralPath $Candidate -PathType Leaf) { $vips = $Candidate }
        else {
            foreach ($relative in @("vips.exe", "bin\vips.exe")) {
                $probe = Join-Path $Candidate $relative
                if (Test-Path -LiteralPath $probe -PathType Leaf) { $vips = $probe; break }
            }
        }
    }
    if (-not $vips -and -not [string]::IsNullOrWhiteSpace($env:VIPS_HOME)) {
        foreach ($relative in @("bin\vips.exe", "vips.exe")) {
            $probe = Join-Path $env:VIPS_HOME $relative
            if (Test-Path -LiteralPath $probe -PathType Leaf) { $vips = $probe; break }
        }
    }
    if (-not $vips) {
        $command = Get-Command "vips.exe" -ErrorAction SilentlyContinue
        if ($command) { $vips = $command.Source }
    }
    if (-not $vips -or -not (Test-Path -LiteralPath $vips -PathType Leaf)) {
        throw "找不到 vips.exe。请用 -VipsPath 指定 bin 目录或 vips.exe。"
    }
    $header = Join-Path (Split-Path -Parent $vips) "vipsheader.exe"
    if (-not (Test-Path -LiteralPath $header -PathType Leaf)) { throw "vipsheader.exe 必须与 vips.exe 同目录：$header" }
    $script:Vips = (Resolve-Path -LiteralPath $vips).ProviderPath
    $script:VipsHeader = (Resolve-Path -LiteralPath $header).ProviderPath
}

function Resolve-FFmpegTool([string]$Candidate) {
    $exe = $null
    if (-not [string]::IsNullOrWhiteSpace($Candidate)) {
        if (Test-Path -LiteralPath $Candidate -PathType Leaf) { $exe = $Candidate }
        else {
            $probe = Join-Path $Candidate "ffmpeg.exe"
            if (Test-Path -LiteralPath $probe -PathType Leaf) { $exe = $probe }
        }
    }
    if (-not $exe) {
        $command = Get-Command "ffmpeg.exe" -ErrorAction SilentlyContinue
        if ($command) { $exe = $command.Source }
    }
    if ($exe -and (Test-Path -LiteralPath $exe -PathType Leaf)) {
        $script:FFmpeg = (Resolve-Path -LiteralPath $exe).ProviderPath
    } else {
        $script:FFmpeg = ""
    }
}

function Get-HeaderFields([string]$Path) {
    $text = (& $script:VipsHeader "-a" $Path 2>&1 | Out-String)
    $fields = @{}
    foreach ($line in ($text -split "`r?`n")) {
        if ($line -match '^([A-Za-z0-9_\-]+):\s?(.*)$') {
            if (-not $fields.ContainsKey($Matches[1])) { $fields[$Matches[1]] = $Matches[2] }
        }
    }
    return $fields
}

# ---------------------------------------------------------------------------
# 跑一格：真实流水线 + 峰值内存采样
# ---------------------------------------------------------------------------
function Invoke-PipelineRun {
    # 返回：ExitCode / Output / WallSeconds / PeakMemoryMB
    param([string[]]$Arguments, [int]$TimeoutSeconds)

    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $script:Pwsh
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    foreach ($argument in (@("-NoProfile", "-NonInteractive", "-File", $script:CompressScript) + $Arguments)) {
        [void]$psi.ArgumentList.Add([string]$argument)
    }

    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $psi
    $sw = [Diagnostics.Stopwatch]::StartNew()
    [void]$process.Start()
    $outTask = $process.StandardOutput.ReadToEndAsync()
    $errTask = $process.StandardError.ReadToEndAsync()

    # vips.exe 是被流水线逐文件拉起的短命进程，这里按名字轮询工作集取峰值（采样，不是内核计数器）。
    $peak = 0L
    $timedOut = $false
    while (-not $process.WaitForExit(80)) {
        try {
            $live = @(Get-Process -Name "vips" -ErrorAction SilentlyContinue)
            foreach ($item in $live) {
                if ($item.WorkingSet64 -gt $peak) { $peak = [int64]$item.WorkingSet64 }
            }
        } catch { }
        if ($sw.Elapsed.TotalSeconds -gt $TimeoutSeconds) {
            $timedOut = $true
            try { $process.Kill($true) } catch { }
            break
        }
    }
    if (-not $timedOut) { [void]$process.WaitForExit() }
    $sw.Stop()
    $text = ($outTask.GetAwaiter().GetResult() + $errTask.GetAwaiter().GetResult())
    $code = if ($timedOut) { 1 } else { $process.ExitCode }
    $process.Dispose()

    return [pscustomobject]@{
        ExitCode     = $code
        Output       = $text
        WallSeconds  = [math]::Round($sw.Elapsed.TotalSeconds, 2)
        PeakMemoryMB = [math]::Round($peak / 1MB, 1)
        TimedOut     = $timedOut
    }
}

function Get-ReportRows([string]$OutDir) {
    $logDir = Join-Path $OutDir "_logs"
    if (-not (Test-Path -LiteralPath $logDir)) { return @() }
    $report = Get-ChildItem -LiteralPath $logDir -Filter "report-image-*.csv" -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime | Select-Object -Last 1
    if (-not $report) { return @() }
    return @(Import-Csv -LiteralPath $report.FullName -Encoding UTF8)
}

# ---------------------------------------------------------------------------
# 画质：FFmpeg psnr / ssim（带缩放归一）
# ---------------------------------------------------------------------------
function Measure-Quality([string]$Dest, [string]$Source, [int]$SourceWidth) {
    if (-not $script:FFmpeg) { return [pscustomobject]@{ Status = "SKIP"; Psnr = $null; Ssim = $null } }

    $destHeader = Get-HeaderFields $Dest
    $destWidth = if ($destHeader.ContainsKey("width")) { [int]$destHeader["width"] } else { 0 }
    if ($destWidth -le 0) { return [pscustomobject]@{ Status = "SKIP"; Psnr = $null; Ssim = $null } }

    $pre = if ($destWidth -eq $SourceWidth) { "" } else { "[1:v]scale=${destWidth}:-1:flags=lanczos[ref];" }
    $inputs = if ($destWidth -eq $SourceWidth) { "[0:v][1:v]" } else { "[0:v][ref]" }

    $psnrText = (& $script:FFmpeg -hide_banner -i $Dest -i $Source -lavfi "$pre${inputs}psnr" -f null - 2>&1 | Out-String)
    $ssimText = (& $script:FFmpeg -hide_banner -i $Dest -i $Source -lavfi "$pre${inputs}ssim" -f null - 2>&1 | Out-String)

    $psnr = $null
    if ($psnrText -match "average:(inf|[\d\.]+)") {
        $psnr = if ($Matches[1] -eq "inf") { [double]::PositiveInfinity } else { [double]$Matches[1] }
    }
    $ssim = $null
    if ($ssimText -match "All:([\d\.]+)") { $ssim = [double]$Matches[1] }

    if ($null -eq $psnr -and $null -eq $ssim) { return [pscustomobject]@{ Status = "SKIP"; Psnr = $null; Ssim = $null } }
    return [pscustomobject]@{ Status = "OK"; Psnr = $psnr; Ssim = $ssim }
}

# ---------------------------------------------------------------------------
# 环境准备
# ---------------------------------------------------------------------------
Resolve-VipsTool $VipsPath
Resolve-FFmpegTool $FFmpegPath
$version = (& $script:Vips --version 2>&1 | Select-Object -First 1).Trim()

if ([string]::IsNullOrWhiteSpace($WorkRoot)) {
    if ([string]::IsNullOrWhiteSpace($env:TEMP)) { throw "TEMP 为空，请用 -WorkRoot 显式指定工作目录。" }
    $WorkRoot = Join-Path $env:TEMP ("imgbench-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
}
if (-not (Test-Path -LiteralPath $WorkRoot)) { [void][IO.Directory]::CreateDirectory($WorkRoot) }
$WorkRoot = (Resolve-Path -LiteralPath $WorkRoot).ProviderPath

if ([string]::IsNullOrWhiteSpace($CsvPath)) { $CsvPath = Join-Path $WorkRoot "benchmark-image-summary.csv" }
if ([string]::IsNullOrWhiteSpace($JsonPath)) { $JsonPath = Join-Path $WorkRoot "benchmark-image-summary.json" }
if ([string]::IsNullOrWhiteSpace($MarkdownPath)) { $MarkdownPath = Join-Path $WorkRoot "benchmark-image-summary.md" }

# 样本清点：只数本流水线支持的扩展名，避免把 .txt 之类算进去
$supportedExtensions = @(".jpg", ".jpeg", ".png", ".webp", ".tif", ".tiff", ".bmp", ".avif")
$samples = New-Object System.Collections.Generic.List[object]
foreach ($root in $InputPath) {
    if (-not (Test-Path -LiteralPath $root)) { throw "样本目录不存在：$root" }
    $files = @(Get-ChildItem -LiteralPath $root -File -Recurse:$Recursive -ErrorAction SilentlyContinue |
        Where-Object { $supportedExtensions -contains $_.Extension.ToLowerInvariant() } |
        Sort-Object FullName)
    if ($SampleLimit -gt 0 -and $files.Count -gt $SampleLimit) { $files = @($files[0..($SampleLimit - 1)]) }
    foreach ($file in $files) { $samples.Add($file) }
}

# 矩阵维度归一：拆逗号、去空白、校验取值
$profileList = @($Profile | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$formatList = @($TargetFormat | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$qualityList = @($Quality | ForEach-Object { "$_" -split ',' } | ForEach-Object { [int]$_.Trim() })
$longEdgeList = @($MaxLongEdge | ForEach-Object { "$_" -split ',' } | ForEach-Object { [int]$_.Trim() })
foreach ($name in $profileList) {
    if ($name -notin @("photo", "graphics")) { throw "-Profile 只支持 photo / graphics（当前：$name）" }
}
foreach ($name in $formatList) {
    if ($name -notin @("Source", "JPEG", "PNG", "WebP")) { throw "-TargetFormat 只支持 Source/JPEG/PNG/WebP（当前：$name）" }
}
foreach ($value in $qualityList) {
    if ($value -lt 0 -or $value -gt 100) { throw "-Quality 必须在 0-100（当前：$value；0 = 用 profile 默认）" }
}
foreach ($value in $longEdgeList) {
    if ($value -lt 0 -or $value -gt 10000) { throw "-MaxLongEdge 必须在 0-10000（当前：$value；0 = 不缩放）" }
}

$sampleBytes = 0.0
foreach ($item in $samples) { $sampleBytes += $item.Length }

Write-Host "仓库：$script:RepoRoot" -ForegroundColor Cyan
Write-Host "libvips：$version（$script:Vips）" -ForegroundColor Cyan
Write-Host ("FFmpeg：{0}" -f $(if ($script:FFmpeg) { $script:FFmpeg } else { "未找到，画质度量将 SKIP" })) -ForegroundColor Cyan
Write-Host "工作目录：$WorkRoot" -ForegroundColor Cyan
Write-Host ("样本：{0} 张，合计 {1}" -f $samples.Count, (Format-ByteSize $sampleBytes)) -ForegroundColor Cyan

if ($samples.Count -eq 0) {
    Write-Host "样本为 0：检查 -InputPath 与扩名过滤（支持 jpg/jpeg/png/webp/tif/tiff/bmp/avif）。" -ForegroundColor Yellow
    exit 2
}

$matrix = New-Object System.Collections.Generic.List[object]
foreach ($profileName in $profileList) {
    foreach ($format in $formatList) {
        # 循环变量不能叫 $quality：PowerShell 变量名大小写不敏感，会直接覆盖上面 [object[]]$Quality 参数，
        # 而带类型约束的变量赋值会把 int 包成单元素 object[]，CSV/JSON 的 Quality 列就导出成 "System.Object[]"。
        foreach ($qualityValue in $qualityList) {
            foreach ($longEdge in $longEdgeList) {
                $matrix.Add([pscustomobject]@{
                    Profile     = $profileName
                    TargetFormat = $format
                    Quality     = $qualityValue
                    MaxLongEdge = $longEdge
                })
            }
        }
    }
}

Write-Host ("矩阵：{0} 格（{1} Profile × {2} 格式 × {3} 质量 × {4} 长边）" -f `
    $matrix.Count, $profileList.Count, $formatList.Count, $qualityList.Count, $longEdgeList.Count) -ForegroundColor Cyan

# ---------------------------------------------------------------------------
# 逐格跑
# ---------------------------------------------------------------------------
$index = 0
foreach ($cell in $matrix) {
    $index++
    $cellName = "{0}_{1}_q{2}_e{3}" -f $cell.Profile, $cell.TargetFormat, $(if ($cell.Quality -eq 0) { "def" } else { $cell.Quality }), $(if ($cell.MaxLongEdge -eq 0) { "orig" } else { $cell.MaxLongEdge })
    $outDir = Join-Path (Join-Path $WorkRoot ("run-{0:d2}" -f $index)) "out"
    if (-not (Test-Path -LiteralPath $outDir)) { [void][IO.Directory]::CreateDirectory($outDir) }

    # 一次只能测一个输入根：子进程是 pwsh -File 启动的，-File 不做参数解析，
    # 多值数组参数只吃第一个值，其余会被当成位置参数硬绑到后面的参数上（实测绑到 -MaxLongEdge 报转换失败）；
    # 拼成逗号串也不行（-File 不拆逗号，整个串被当成一个不存在的路径）。
    # 要测多个根，就分多次调用，或把它们放在同一个父目录下用 -Recursive。
    $arguments = @("-InputPath", $InputPath[0]) + @("-OutputPath", $outDir, "-Profile", $cell.Profile, "-VipsPath", $script:Vips)
    if ($cell.TargetFormat -ne "Source") { $arguments += @("-TargetFormat", $cell.TargetFormat) }
    if ($cell.Quality -gt 0) { $arguments += @("-Quality", [string]$cell.Quality) }
    if ($cell.MaxLongEdge -gt 0) { $arguments += @("-MaxLongEdge", [string]$cell.MaxLongEdge) }
    if ($Recursive) { $arguments += "-Recursive" }
    if (-not [string]::IsNullOrWhiteSpace($AlphaBackground)) { $arguments += @("-AlphaBackground", $AlphaBackground) }
    # V3.25.15 起 Compress-Image.ps1 的日志/CSV/summary 默认落用户级日志根，不再写 <输出根>\_logs。
    # 基准要按格读回流水线自己的 CSV（Get-ReportRows），所以必须把 -LogDirectory 显式钉在本格工作目录里：
    # 否则每格读不到报表（Files=0、字节与压缩率全 0、PSNR 空），还会往用户真实日志根里堆一堆 run-* 目录。
    $arguments += @("-LogDirectory", (Join-Path $outDir "_logs"))
    $arguments += "-ExitWithCode"

    Write-Host ("[{0}/{1}] {2}" -f $index, $matrix.Count, $cellName) -ForegroundColor Cyan -NoNewline
    $run = Invoke-PipelineRun -Arguments $arguments -TimeoutSeconds $RunTimeoutSeconds
    # 注意：PowerShell 变量名大小写不敏感，$rows 会覆盖 $script:Rows（踩过，"Collection was of a fixed size"）。
    $reportRows = @(Get-ReportRows $outDir)
    $success = @($reportRows | Where-Object { $_.Status -eq "SUCCESS" })

    $sourceBytes = 0.0; $outputBytes = 0.0; $fileSeconds = 0.0
    $psnrValues = New-Object System.Collections.Generic.List[double]
    $ssimValues = New-Object System.Collections.Generic.List[double]
    $identical = 0
    $qualityStatus = if ($script:FFmpeg -and -not $NoQualityMetric) { "OK" } else { "SKIP" }

    foreach ($row in $success) {
        $sourceBytes += [double]$row.SourceBytes
        $outputBytes += [double]$row.OutputBytes
        if ($row.ElapsedSeconds) { $fileSeconds += [double]$row.ElapsedSeconds }
        if ($qualityStatus -eq "OK") {
            $measured = Measure-Quality -Dest ([string]$row.Dest) -Source ([string]$row.Source) -SourceWidth ([int]$row.SourceWidth)
            if ($measured.Status -ne "OK") {
                $qualityStatus = "SKIP"
            } else {
                if ([double]::IsPositiveInfinity($measured.Psnr)) { $identical++ }
                else { $psnrValues.Add([double]$measured.Psnr) }
                if ($null -ne $measured.Ssim) { $ssimValues.Add([double]$measured.Ssim) }
            }
        }
    }

    $reduction = if ($sourceBytes -gt 0) { [math]::Round((1 - ($outputBytes / $sourceBytes)) * 100, 2) } else { 0 }
    $record = [pscustomobject]@{
        Variant          = $cellName
        Profile          = $cell.Profile
        TargetFormat     = $cell.TargetFormat
        Quality          = $cell.Quality
        MaxLongEdge      = $cell.MaxLongEdge
        Files            = $success.Count
        SourceBytes      = [int64]$sourceBytes
        OutputBytes      = [int64]$outputBytes
        ReductionPercent = $reduction
        WallSeconds      = $run.WallSeconds
        FileSeconds      = [math]::Round($fileSeconds, 2)
        PeakMemoryMB     = $run.PeakMemoryMB
        PsnrAvg          = if ($psnrValues.Count -gt 0) { [math]::Round(($psnrValues | Measure-Object -Average).Average, 2) } else { $null }
        PsnrMin          = if ($psnrValues.Count -gt 0) { [math]::Round(($psnrValues | Measure-Object -Minimum).Minimum, 2) } else { $null }
        SsimAvg          = if ($ssimValues.Count -gt 0) { [math]::Round(($ssimValues | Measure-Object -Average).Average, 4) } else { $null }
        SsimMin          = if ($ssimValues.Count -gt 0) { [math]::Round(($ssimValues | Measure-Object -Minimum).Minimum, 4) } else { $null }
        IdenticalCount   = $identical
        LargerCount      = @($success | Where-Object { [string]$_.LargerThanSource -eq "True" }).Count
        SkippedCount     = @($reportRows | Where-Object { $_.Status -like "SKIPPED*" }).Count
        FailedCount      = @($reportRows | Where-Object { $_.Status -eq "FAILED" }).Count
        PipelineExitCode = $run.ExitCode
        QualityStatus    = $qualityStatus
        TimedOut         = $run.TimedOut
        OutDir           = $outDir
    }
    $script:Rows.Add($record)

    $psnrText = if ($record.PsnrAvg) { "$($record.PsnrAvg) dB" } elseif ($identical -gt 0) { "∞（$identical 张逐像素相同）" } else { "-" }
    $color = if ($run.ExitCode -ne 0 -or $run.TimedOut) { "Yellow" } else { "Green" }
    Write-Host ("  {0} 张 / {1} / {2} / {3} s / 峰值 {4} MB / exit {5}" -f `
        $record.Files, (Format-ByteSize $record.OutputBytes), $psnrText, $record.WallSeconds, $record.PeakMemoryMB, $record.PipelineExitCode) -ForegroundColor $color
}

# ---------------------------------------------------------------------------
# 报告
# ---------------------------------------------------------------------------
$script:Rows | Export-Csv -LiteralPath $CsvPath -NoTypeInformation -Encoding UTF8

$failCells = @($script:Rows | Where-Object { $_.PipelineExitCode -ne 0 -or $_.TimedOut })
# 有序字典里不要直接写 if 表达式（会抛 "Argument types do not match"），先算好再塞。
$qualityMetricText = if ($script:FFmpeg -and -not $NoQualityMetric) { "psnr+ssim (ffmpeg)" } else { "skipped" }
# 同理：List[T] 不能直接塞进 [ordered]@{}（实测 @($list) 会抛 Argument types do not match），先 ToArray。
$variantsArray = $script:Rows.ToArray()
$failedArray = [string[]]@($failCells | ForEach-Object { $_.Variant })
$summary = [ordered]@{
    schemaVersion        = 1
    generatedAt          = (Get-Date).ToString("o")
    libvipsVersion       = $version
    vipsPath             = $script:Vips
    ffmpegPath           = $script:FFmpeg
    inputs               = [string[]]$InputPath
    sampleCount          = $samples.Count
    sampleBytes          = [int64]$sampleBytes
    recursive            = [bool]$Recursive
    qualityMetric        = $qualityMetricText
    elapsedSeconds       = [math]::Round(((Get-Date) - $script:Started).TotalSeconds, 1)
    variants             = $variantsArray
    failedVariants       = $failedArray
}
$summary | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $JsonPath -Encoding UTF8

$md = New-Object System.Collections.Generic.List[string]
$md.Add("# 图片基准结果")
$md.Add("")
$md.Add(("- 生成时间：{0}" -f (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")))
$md.Add(("- libvips：{0}（{1}）" -f $version, $script:Vips))
$md.Add(("- 画质度量：{0}" -f $summary.qualityMetric))
$md.Add(("- 样本：{0} 张，合计 {1}（{2} 个目录{3}）" -f $samples.Count, (Format-ByteSize $summary.sampleBytes), $InputPath.Count, $(if ($Recursive) { "，递归" } else { "" })))
$md.Add("")
$md.Add("| 变体 | 文件 | 产物 | 压缩 | PSNR 均值 | PSNR 最低 | SSIM 均值 | 耗时 | 峰值内存 | 变大 | 跳过 | 失败 | exit |")
$md.Add("| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |")
foreach ($row in $script:Rows) {
    $psnrAvg = if ($row.PsnrAvg) { "$($row.PsnrAvg) dB" } elseif ($row.IdenticalCount -gt 0) { "∞" } else { "-" }
    $psnrMin = if ($row.PsnrMin) { "$($row.PsnrMin) dB" } elseif ($row.IdenticalCount -gt 0) { "∞" } else { "-" }
    $md.Add(("| `{0}` | {1} | {2} | {3}% | {4} | {5} | {6} | {7} s | {8} MB | {9} | {10} | {11} | {12} |" -f `
        $row.Variant, $row.Files, (Format-ByteSize $row.OutputBytes), $row.ReductionPercent, $psnrAvg, $psnrMin, `
        $(if ($row.SsimAvg) { $row.SsimAvg } else { "-" }), $row.WallSeconds, $row.PeakMemoryMB, $row.LargerCount, $row.SkippedCount, $row.FailedCount, $row.PipelineExitCode))
}
$md.Add("")
$md.Add("> PSNR/SSIM 只用于筛掉明显不该发布的档位，最终仍要人眼并排看图：实测 WebP 的 PSNR 高于 JPEG Q85，但文字/二维码边缘肉眼更糊。")
$md | Set-Content -LiteralPath $MarkdownPath -Encoding UTF8

Write-Host ""
Write-Host "=== 基准结果 ===" -ForegroundColor Cyan
$script:Rows | Select-Object Variant, Files, @{Name="产物";Expression={Format-ByteSize $_.OutputBytes}}, @{Name="压缩%";Expression={$_.ReductionPercent}}, PsnrAvg, PsnrMin, @{Name="耗时s";Expression={$_.WallSeconds}}, @{Name="峰值MB";Expression={$_.PeakMemoryMB}}, LargerCount, SkippedCount, FailedCount, PipelineExitCode |
    Format-Table -AutoSize | Out-String -Width 220 | Write-Host
Write-Host ("CSV： {0}" -f $CsvPath)
Write-Host ("JSON：{0}" -f $JsonPath)
Write-Host ("MD：  {0}" -f $MarkdownPath)
Write-Host ("合计耗时：{0}" -f (Format-Clock ((Get-Date) - $script:Started).TotalSeconds))
if ($failCells.Count -gt 0) {
    Write-Host ("注意：{0} 格以非 0 退出（{1}）" -f $failCells.Count, (($failCells | ForEach-Object { $_.Variant }) -join ", ")) -ForegroundColor Yellow
}

if (-not $KeepOutputs) {
    # 只删本脚本自己建的 run-* 目录，不动用户给的任何路径
    Get-ChildItem -LiteralPath $WorkRoot -Directory -Filter "run-*" -ErrorAction SilentlyContinue | ForEach-Object {
        try { Remove-Item -LiteralPath $_.FullName -Recurse -Force } catch { Write-Host "清理产物失败：$($_.Exception.Message)" -ForegroundColor Yellow }
    }
}

if ($failCells.Count -gt 0) { exit 1 }
exit 0
