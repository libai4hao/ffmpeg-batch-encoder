#Requires -Version 7.0
# TEST-COUNT: 137

[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-regression-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
    [switch]$KeepWorkDirectory,
    [switch]$CleanupWorkDirectory
)

Set-StrictMode -Version Latest
$checks = 0
$ErrorActionPreference = "Stop"
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$ffprobe = (Get-Command ffprobe -ErrorAction Stop).Source
$compress = Join-Path $PSScriptRoot "Compress-Video.ps1"
if (-not (Test-Path -LiteralPath $compress -PathType Leaf)) { throw "找不到主程序：$compress" }
if (Test-Path -LiteralPath $WorkDirectory) {
    $existingItems = @(Get-ChildItem -LiteralPath $WorkDirectory -Force -ErrorAction Stop)
    $checks++
    if ($existingItems.Count -gt 0) { throw "回归测试目录必须为空，避免覆盖或删除已有文件：$WorkDirectory" }
} else {
    New-Item -ItemType Directory -Force -Path $WorkDirectory | Out-Null
}
$WorkDirectory = (Resolve-Path -LiteralPath $WorkDirectory).Path
$sourceDir = Join-Path $WorkDirectory "source"
$outputDir = Join-Path $WorkDirectory "output"
New-Item -ItemType Directory -Force -Path $sourceDir,$outputDir | Out-Null
$ffmpegLog = Join-Path $WorkDirectory "fixture-generation.log"
$testSucceeded = $false
$workDirectoryWasExplicit = $PSBoundParameters.ContainsKey("WorkDirectory")

function Invoke-FixtureFFmpeg([string[]]$FfmpegArgs, [string]$Name) {
    & $ffmpeg @FfmpegArgs 2>> $ffmpegLog
    $checks++
    if ($LASTEXITCODE -ne 0) { throw "生成回归样片失败：$Name；详见 $ffmpegLog" }
}
function Get-VideoProbe([string]$Path) {
    $json = & $ffprobe -v error -show_streams -show_format -of json $Path 2>> $ffmpegLog
    $checks++
    if ($LASTEXITCODE -ne 0 -or -not $json) { throw "FFprobe 读取失败：$Path" }
    return ($json | ConvertFrom-Json)
}

try {
    Write-Host "[1/14] 生成 720p、1080p、1440p、4K、1440x1080 SAR、full-range、SDR Main10、BT.2020 SDR/未知 transfer、HDR10 直通与 HLG 跳过样片……"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=1280x720:rate=2","-t","2","-an","-c:v","libx264","-preset","ultrafast","-crf","35","-pix_fmt","yuv420p",(Join-Path $sourceDir "fixture-720p.mp4")) "720p"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=1920x1080:rate=2","-t","2","-an","-c:v","libx264","-preset","ultrafast","-crf","35","-pix_fmt","yuv420p",(Join-Path $sourceDir "fixture-1080p.mp4")) "1080p"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=2560x1440:rate=1","-t","1","-an","-c:v","libx264","-preset","ultrafast","-crf","38","-pix_fmt","yuv420p",(Join-Path $sourceDir "fixture-1440p.mp4")) "1440p"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=3840x2160:rate=1","-t","1","-an","-c:v","libx264","-preset","ultrafast","-crf","38","-pix_fmt","yuv420p",(Join-Path $sourceDir "fixture-4k.mp4")) "4K"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=1440x1080:rate=2,setsar=4/3","-t","2","-an","-c:v","libx264","-preset","ultrafast","-crf","35","-pix_fmt","yuv420p",(Join-Path $sourceDir "fixture-1440x1080-sar.mp4")) "1440x1080 SAR 4:3"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=640x360:rate=1,format=yuvj420p","-frames:v","1","-an","-c:v","libx264","-preset","ultrafast","-pix_fmt","yuvj420p","-color_range","pc",(Join-Path $sourceDir "fixture-fullrange.mp4")) "full-range yuvj420p"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=1280x720:rate=2,format=yuv420p10le","-t","2","-an","-c:v","libx265","-preset","ultrafast","-pix_fmt","yuv420p10le","-profile:v","main10","-x265-params","pools=2:frame-threads=1:log-level=error",(Join-Path $sourceDir "fixture-sdr-10bit.mp4")) "SDR Main10"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=1280x720:rate=2,format=yuv420p","-t","2","-an","-c:v","libx265","-preset","ultrafast","-pix_fmt","yuv420p","-profile:v","main","-color_primaries","bt2020","-color_trc","bt709","-colorspace","bt2020nc","-x265-params","pools=2:frame-threads=1:log-level=error:colorprim=bt2020:transfer=bt709:colormatrix=bt2020nc",(Join-Path $sourceDir "fixture-bt2020-sdr.mp4")) "BT.2020 SDR tagged"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=1280x720:rate=2,format=yuv420p","-t","2","-an","-c:v","libx265","-preset","ultrafast","-pix_fmt","yuv420p","-profile:v","main","-color_primaries","bt2020","-colorspace","bt2020nc","-x265-params","pools=2:frame-threads=1:log-level=error:colorprim=bt2020:colormatrix=bt2020nc",(Join-Path $sourceDir "fixture-bt2020-unknown.mp4")) "BT.2020 unknown transfer"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=1280x720:rate=2,format=yuv420p10le","-t","2","-an","-c:v","libx265","-preset","ultrafast","-pix_fmt","yuv420p10le","-profile:v","main10","-color_primaries","bt2020","-color_trc","smpte2084","-colorspace","bt2020nc","-x265-params","pools=2:frame-threads=1:log-level=error:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:hdr10=1:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,50):max-cll=1000,400",(Join-Path $sourceDir "fixture-hdr10.mp4")) "HDR10 tagged"
    # HLG 走的是"仍然跳过"的分支：V3.19.0 只放行 HDR10（PQ），HLG 未实测，必须保住这条保护线。
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=1280x720:rate=2,format=yuv420p10le","-t","2","-an","-c:v","libx265","-preset","ultrafast","-pix_fmt","yuv420p10le","-profile:v","main10","-color_primaries","bt2020","-color_trc","arib-std-b67","-colorspace","bt2020nc","-x265-params","pools=2:frame-threads=1:log-level=error:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc",(Join-Path $sourceDir "fixture-hlg.mp4")) "HLG tagged"

    Write-Host "[2/14] 执行混合分辨率批量压制（1440p/4K 最高限制 1080p）……"
    $global:FFmpegBatchExitCode = 0
    & $compress -InputPath $sourceDir -OutputPath $outputDir -LogDirectory (Join-Path $outputDir '_logs') -Profile movie -MaxHeight 1080 -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0
    $checks++
    if ($global:FFmpegBatchExitCode -ne 0) { throw "回归批次返回非零退出码：$global:FFmpegBatchExitCode" }

    Write-Host "[3/14] 检查 CSV 状态和分辨率……"
    $reports = Get-ChildItem -LiteralPath (Join-Path $outputDir "_logs") -Filter "report-*.csv" -File
    if (-not $reports) { throw "未生成 CSV 报告" }
    $rows = @(Import-Csv -LiteralPath $reports[0].FullName)
    $checks++
    if ($rows.Count -ne 11) { throw "预期 11 条处理结果，实际 $($rows.Count) 条" }
    $r720 = $rows | Where-Object { $_.Source -like "*fixture-720p.mp4" }
    $r1080 = $rows | Where-Object { $_.Source -like "*fixture-1080p.mp4" }
    $r1440 = $rows | Where-Object { $_.Source -like "*fixture-1440p.mp4" }
    $r4k = $rows | Where-Object { $_.Source -like "*fixture-4k.mp4" }
    $rSar = $rows | Where-Object { $_.Source -like "*fixture-1440x1080-sar.mp4" }
    $rFullRange = $rows | Where-Object { $_.Source -like "*fixture-fullrange.mp4" }
    $r10 = $rows | Where-Object { $_.Source -like "*fixture-sdr-10bit.mp4" }
    $rBt2020Sdr = $rows | Where-Object { $_.Source -like "*fixture-bt2020-sdr.mp4" }
    $rBt2020Unknown = $rows | Where-Object { $_.Source -like "*fixture-bt2020-unknown.mp4" }
    $rHdr = $rows | Where-Object { $_.Source -like "*fixture-hdr10.mp4" }
    $rHlg = $rows | Where-Object { $_.Source -like "*fixture-hlg.mp4" }
    $checks++
    if ($r720.Status -ne "SUCCESS" -or [int]$r720.OutputWidth -ne 1280 -or [int]$r720.OutputHeight -ne 720) { throw "720p 原分辨率保留测试失败" }
    $checks++
    if ($r1080.Status -ne "SUCCESS" -or [int]$r1080.OutputWidth -ne 1920 -or [int]$r1080.OutputHeight -ne 1080) { throw "1080p 原分辨率保留测试失败" }
    $checks++
    if ($r1440.Status -ne "SUCCESS" -or [int]$r1440.OutputWidth -ne 1920 -or [int]$r1440.OutputHeight -ne 1080 -or $r1440.ResolutionClass -ne "QHD_1440P_CLASS") { throw "1440p 下采样/分类测试失败" }
    $checks++
    if ($r4k.Status -ne "SUCCESS" -or [int]$r4k.OutputWidth -ne 1920 -or [int]$r4k.OutputHeight -ne 1080) { throw "4K 下采样至 1080p 测试失败" }
    $checks++
    if ($rSar.Status -ne "SUCCESS" -or [int]$rSar.OutputWidth -ne 1920 -or [int]$rSar.OutputHeight -ne 1080 -or [int]$rSar.DisplayWidth -ne 1920 -or [int]$rSar.DisplayHeight -ne 1080 -or $rSar.ResolutionClass -ne "FHD_1080P_CLASS") { throw "非方形像素 SAR 显示尺寸/规范化/分类测试失败" }
    $checks++
    if ($rFullRange.Status -ne "SUCCESS") { throw "full-range yuvj420p 输入测试失败：$($rFullRange.Status)" }
    $checks++
    if ($r10.Status -ne "SUCCESS" -or [int]$r10.BitDepth -ne 10) { throw "SDR 10-bit Main10 输入测试失败" }
    $checks++
    if ($rBt2020Sdr.Status -ne "SUCCESS") { throw "BT.2020 SDR 不应仅因色域标签而被误判 HDR；实际状态=$($rBt2020Sdr.Status)" }
    $checks++
    if ($rBt2020Unknown.Status -ne "SKIPPED_AMBIGUOUS_BT2020") { throw "BT.2020 未知 transfer 应保护性跳过；实际状态=$($rBt2020Unknown.Status)" }
    # V3.19.0：HDR10（PQ + BT.2020 + 10bit）改为直通，HLG 与 Dolby Vision 仍然跳过。
    $checks++
    if ($rHdr.Status -ne "SUCCESS" -or [int]$rHdr.BitDepth -ne 10) { throw "HDR10 应直通压制并保持 10-bit；实际状态=$($rHdr.Status) 位深=$($rHdr.BitDepth)" }
    $hdrOutput = Join-Path $outputDir "fixture-hdr10.hevc.mp4"
    $checks++
    if (-not (Test-Path -LiteralPath $hdrOutput)) { throw "HDR10 直通未产出文件：$hdrOutput" }
    $hdrStream = & ffprobe -v error -select_streams v:0 -show_entries stream=color_primaries,color_transfer,pix_fmt -of json $hdrOutput | ConvertFrom-Json
    $hdrV = @($hdrStream.streams)[0]
    $checks++
    if ($hdrV.color_transfer -ne "smpte2084" -or $hdrV.color_primaries -ne "bt2020" -or $hdrV.pix_fmt -ne "yuv420p10le") { throw "HDR10 输出 VUI 应保持 PQ+BT.2020+10bit；实际 $($hdrV.color_transfer)/$($hdrV.color_primaries)/$($hdrV.pix_fmt)" }
    $hdrFrame = & ffprobe -v error -select_streams v:0 -show_frames -read_intervals "%+#1" -show_entries frame=side_data_list -of json $hdrOutput | ConvertFrom-Json
    $hdrSide = @((@($hdrFrame.frames)[0]).side_data_list)
    $checks++
    if (@($hdrSide | Where-Object { [string]$_.side_data_type -match "Mastering display metadata" }).Count -ne 1) { throw "HDR10 输出缺少 mastering display SEI" }
    $checks++
    if (@($hdrSide | Where-Object { [string]$_.side_data_type -match "Content light level metadata" }).Count -ne 1) { throw "HDR10 输出缺少 content light level SEI" }
    $checks++
    if ($rHlg.Status -ne "SKIPPED_HDR") { throw "HLG 仍应保护性跳过；实际状态=$($rHlg.Status)" }
    foreach ($skippedRow in @($rBt2020Unknown,$rHlg)) {
        $checks++
        if ([string]::IsNullOrWhiteSpace([string]$skippedRow.ResolutionClass)) { throw "被跳过文件的 ResolutionClass 不应为空：$($skippedRow.Source)" }
    }
    $checks++
    if (@($rows | Where-Object { $_.LargerThanSource -eq "True" }).Count -eq 0) { throw "测试样片应至少有一个输出大于源文件，用于验证 larger-than-source 标记" }
    # x265 rows: -CRF is a real CRF, so RateControl must say CRF, QualityTarget mirrors it, and the
    # AMF-only QP columns stay empty instead of silently repeating the CRF number.
    $checks++
    if ($r720.RateControl -ne "CRF" -or [int]$r720.QualityTarget -ne 21) { throw "x265 报表质量口径错误：RateControl=$($r720.RateControl) QualityTarget=$($r720.QualityTarget)" }
    $checks++
    if (-not [string]::IsNullOrWhiteSpace([string]$r720.QpI) -or -not [string]::IsNullOrWhiteSpace([string]$r720.QpP)) { throw "x265 行的 QpI/QpP 应为空，实际 $($r720.QpI)/$($r720.QpP)" }
    $checks++
    if ([int]$r720.CRF -ne 21) { throw "兼容列 CRF 应保留 x265 的 CRF 值，实际 $($r720.CRF)" }
    $csvHead = [byte[]](Get-Content -LiteralPath $reports[0].FullName -AsByteStream -TotalCount 3)
    $checks++
    if (($csvHead -join ',') -ne '239,187,191') { throw "CSV 报告缺少 UTF-8 BOM，Excel 打开中文路径可能乱码" }
    $manifestSample = Get-ChildItem -LiteralPath $outputDir -Recurse -Filter "*.ffmpeg-batch.json" -File | Select-Object -First 1
    $manifestObject = Get-Content -LiteralPath $manifestSample.FullName -Raw | ConvertFrom-Json
    $checks++
    if ([string]::IsNullOrWhiteSpace([string]$manifestObject.encoderParamHash) -or [string]::IsNullOrWhiteSpace([string]$manifestObject.audioPolicyVersion)) { throw "新清单缺少 encoderParamHash/audioPolicyVersion" }
    $checks++
    if ([int]$manifestObject.validationVersion -ne 1 -or -not [bool]$manifestObject.fullDecodeVerified -or [bool]$manifestObject.decodeVerifySkipped) { throw "新清单缺少验证等级（validationVersion/fullDecodeVerified/decodeVerifySkipped）" }
    foreach ($geometryField in @("sourceSar","sourceRotation","sourceDisplayWidth","sourceDisplayHeight","sourceResolutionClass")) {
        $checks++
        if ($null -eq $manifestObject.PSObject.Properties[$geometryField]) { throw "新清单缺少显示尺寸字段：$geometryField" }
    }

    Write-Host "[4/14] 验证输出 Main/Main10 与完整解码……"
    foreach ($row in @($r720,$r1080,$r1440,$r4k,$rSar,$rFullRange,$r10,$rBt2020Sdr)) {
        $probe = Get-VideoProbe $row.Output
        $v = @($probe.streams | Where-Object codec_type -eq "video" | Select-Object -First 1)[0]
        $checks++
        if ($v.codec_name -ne "hevc") { throw "输出不是 HEVC：$($row.Output)" }
        $checks++
        if ($row.Source -ne $r10.Source -and $v.profile -ne "Main") { throw "8-bit 输出 HEVC Profile 不是 Main：$($v.profile)" }
        $checks++
        if ($row.Source -eq $r10.Source -and ($v.pix_fmt -ne "yuv420p10le" -or $v.profile -ne "Main 10")) { throw "10-bit Main10 输出像素格式/Profile 错误：$($v.pix_fmt) / $($v.profile)" }
        $checks++
        if ($row.Source -eq $rFullRange.Source -and ($v.pix_fmt -ne "yuvj420p" -or $v.color_range -ne "pc")) { throw "full-range 输出标签/像素格式错误：$($v.pix_fmt) range=$($v.color_range)" }
        & $ffmpeg -nostdin -v error -xerror -i $row.Output -map "0:v:0" -f null NUL 2>> $ffmpegLog
        $checks++
        if ($LASTEXITCODE -ne 0) { throw "输出完整解码检查失败：$($row.Output)" }
    }

    Write-Host "[5/14] 验证断点恢复/重复运行……"
    $global:FFmpegBatchExitCode = 0
    & $compress -InputPath $sourceDir -OutputPath $outputDir -LogDirectory (Join-Path $outputDir '_logs') -Profile movie -MaxHeight 1080 -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -NoProgress -VerifyExistingDecode -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0
    $checks++
    if ($global:FFmpegBatchExitCode -ne 0) { throw "第二次运行返回非零退出码：$global:FFmpegBatchExitCode" }
    $reportsAfterResume = Get-ChildItem -LiteralPath (Join-Path $outputDir "_logs") -Filter "report-*.csv" -File | Sort-Object LastWriteTime -Descending
    $resumeRows = @(Import-Csv -LiteralPath $reportsAfterResume[0].FullName)
    $resumeSuccessfulSkips = @($resumeRows | Where-Object Status -eq "SKIPPED_EXISTS").Count
    $checks++
    if ($resumeSuccessfulSkips -ne 9) { throw "重复运行应识别 9 个有清单且匹配的成功输出，实际 $resumeSuccessfulSkips" }
    $resumeSummaries = Get-ChildItem -LiteralPath (Join-Path $outputDir "_logs") -Filter "summary-*.json" -File | Sort-Object LastWriteTime -Descending
    if (-not $resumeSummaries) { throw "重复运行未生成 summary JSON；空 SUCCESS 集合可能触发汇总错误" }
    $resumeSummary = Get-Content -LiteralPath $resumeSummaries[0].FullName -Raw | ConvertFrom-Json
    $checks++
    if ([int]$resumeSummary.success -ne 0 -or [int]$resumeSummary.verifiedFileCount -ne 9) { throw "重复运行汇总计数错误：success=$($resumeSummary.success), verifiedFileCount=$($resumeSummary.verifiedFileCount)" }
    $checks++
    if ([double]$resumeSummary.verifiedOutputBytes -le 0) { throw "重复运行汇总未统计已验证的既有输出字节数" }
    $checks++
    if ([double]$resumeSummary.outputTotalBytes -ne 0) { throw "重复运行不应将未重新编码的文件计入本次新编码输出" }
    Write-Host "[5b/14] 验证 FFmpeg 版本变化与输入目录移动不会使已验证输出失效……"
    foreach ($manifestFile in @(Get-ChildItem -LiteralPath $outputDir -Recurse -Filter "*.ffmpeg-batch.json" -File)) {
        $manifestObject = Get-Content -LiteralPath $manifestFile.FullName -Raw | ConvertFrom-Json
        $manifestObject.ffmpegVersion = "ffmpeg version 0.0 (simulated upgrade)"
        $manifestObject | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $manifestFile.FullName -Encoding UTF8
    }
    $movedSourceDir = Join-Path $WorkDirectory "source-moved"
    New-Item -ItemType Directory -Force -Path $movedSourceDir | Out-Null
    foreach ($sourceFile in @(Get-ChildItem -LiteralPath $sourceDir -File)) {
        $copy = Copy-Item -LiteralPath $sourceFile.FullName -Destination $movedSourceDir -PassThru
        $copy.LastWriteTimeUtc = $sourceFile.LastWriteTimeUtc
    }
    $global:FFmpegBatchExitCode = 0
    & $compress -InputPath $movedSourceDir -OutputPath $outputDir -LogDirectory (Join-Path $outputDir '_logs') -Profile movie -MaxHeight 1080 -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0
    $checks++
    if ($global:FFmpegBatchExitCode -ne 0) { throw "FFmpeg 版本/目录变化后的续跑返回非零退出码：$global:FFmpegBatchExitCode" }
    $driftReport = Get-ChildItem -LiteralPath (Join-Path $outputDir "_logs") -Filter "report-*.csv" -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    $driftSkips = @(Import-Csv -LiteralPath $driftReport.FullName | Where-Object Status -eq "SKIPPED_EXISTS").Count
    $checks++
    if ($driftSkips -ne 9) { throw "FFmpeg 版本变化 + 输入目录移动后应仍识别 9 个有效输出，实际 $driftSkips" }

    Write-Host "[6/14] 验证默认模式保留 1440p / 4K 源分辨率……"
    $nativeOutputDir = Join-Path $WorkDirectory "output-native"
    New-Item -ItemType Directory -Force -Path $nativeOutputDir | Out-Null
    $global:FFmpegBatchExitCode = 0
    & $compress -InputPath $sourceDir -OutputPath $nativeOutputDir -LogDirectory (Join-Path $nativeOutputDir '_logs') -Profile movie -MaxHeight 0 -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0
    $checks++
    if ($global:FFmpegBatchExitCode -ne 0) { throw "原分辨率保留测试批次返回非零退出码：$global:FFmpegBatchExitCode" }
    $nativeReports = Get-ChildItem -LiteralPath (Join-Path $nativeOutputDir "_logs") -Filter "report-*.csv" -File
    $nativeRows = @(Import-Csv -LiteralPath $nativeReports[0].FullName)
    $native1440 = $nativeRows | Where-Object { $_.Source -like "*fixture-1440p.mp4" }
    $native4k = $nativeRows | Where-Object { $_.Source -like "*fixture-4k.mp4" }
    $checks++
    if ($native1440.Status -ne "SUCCESS" -or [int]$native1440.OutputWidth -ne 2560 -or [int]$native1440.OutputHeight -ne 1440) { throw "默认模式未保留 1440p 原始分辨率" }
    $checks++
    if ($native4k.Status -ne "SUCCESS" -or [int]$native4k.OutputWidth -ne 3840 -or [int]$native4k.OutputHeight -ne 2160) { throw "默认模式未保留 4K 原始分辨率" }

    Write-Host "[7/14] 验证 anamorphic SAR 4:3 源限高到 720 时仍保持 16:9 显示比例……"
    $sarCapOutputDir = Join-Path $WorkDirectory "output-sar-cap"
    New-Item -ItemType Directory -Force -Path $sarCapOutputDir | Out-Null
    $global:FFmpegBatchExitCode = 0
    & $compress -InputPath (Join-Path $sourceDir "fixture-1440x1080-sar.mp4") -OutputPath $sarCapOutputDir -LogDirectory (Join-Path $sarCapOutputDir '_logs') -Profile movie -MaxHeight 720 -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0
    $checks++
    if ($global:FFmpegBatchExitCode -ne 0) { throw "anamorphic SAR 限高测试批次返回非零退出码：$global:FFmpegBatchExitCode" }
    $sarCapReports = Get-ChildItem -LiteralPath (Join-Path $sarCapOutputDir "_logs") -Filter "report-*.csv" -File
    $sarCapRows = @(Import-Csv -LiteralPath $sarCapReports[0].FullName)
    $sarCapRow = $sarCapRows | Where-Object { $_.Source -like "*fixture-1440x1080-sar.mp4" }
    $checks++
    if ($sarCapRow.Status -ne "SUCCESS" -or [int]$sarCapRow.OutputWidth -ne 1280 -or [int]$sarCapRow.OutputHeight -ne 720) { throw "anamorphic SAR 限高后尺寸错误：$($sarCapRow.OutputWidth)x$($sarCapRow.OutputHeight)" }
    $sarCapProbe = Get-VideoProbe $sarCapRow.Output
    $sarCapVideo = @($sarCapProbe.streams | Where-Object codec_type -eq "video" | Select-Object -First 1)[0]
    $checks++
    if ($sarCapVideo.sample_aspect_ratio -ne "1:1" -or $sarCapVideo.display_aspect_ratio -ne "16:9") { throw "anamorphic SAR 限高后显示比例错误：SAR=$($sarCapVideo.sample_aspect_ratio) DAR=$($sarCapVideo.display_aspect_ratio)" }

    Write-Host "[8/14] 验证竖屏短边限制与 HEVC 跳过顺序……"
    $extraSourceDir = Join-Path $WorkDirectory "source-extra"
    New-Item -ItemType Directory -Force -Path $extraSourceDir | Out-Null
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=2160x3840:rate=1","-t","1","-an","-c:v","libx264","-preset","ultrafast","-crf","38","-pix_fmt","yuv420p",(Join-Path $extraSourceDir "fixture-portrait-4k.mp4")) "portrait 4K"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=3840x2160:rate=1","-t","1","-an","-c:v","libx265","-preset","ultrafast","-crf","38","-pix_fmt","yuv420p","-x265-params","pools=2:frame-threads=1:log-level=error",(Join-Path $extraSourceDir "fixture-4k-hevc.mp4")) "4K HEVC"
    # 3840x2160 -> 1920x1080 and 2160x3840 -> 1080x1920: the same pixel budget regardless of
    # orientation. Capping the height instead reduced the portrait clip to 606x1080.
    $portraitOutputDir = Join-Path $WorkDirectory "output-portrait"
    New-Item -ItemType Directory -Force -Path $portraitOutputDir | Out-Null
    $global:FFmpegBatchExitCode = 0
    & $compress -InputPath (Join-Path $extraSourceDir "fixture-portrait-4k.mp4") -OutputPath $portraitOutputDir -LogDirectory (Join-Path $portraitOutputDir '_logs') -Profile movie -MaxShortEdge 1080 -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0
    $checks++
    if ($global:FFmpegBatchExitCode -ne 0) { throw "竖屏短边限制批次返回非零退出码：$global:FFmpegBatchExitCode" }
    $portraitRows = @(Import-Csv -LiteralPath (Get-ChildItem -LiteralPath (Join-Path $portraitOutputDir "_logs") -Filter "report-*.csv" -File)[0].FullName)
    $portraitRow = $portraitRows | Where-Object { $_.Source -like "*fixture-portrait-4k.mp4" }
    $checks++
    if ($portraitRow.Status -ne "SUCCESS" -or [int]$portraitRow.OutputWidth -ne 1080 -or [int]$portraitRow.OutputHeight -ne 1920) { throw "竖屏 4K 限短边 1080 后尺寸错误：$($portraitRow.OutputWidth)x$($portraitRow.OutputHeight)" }
    $portraitProbe = Get-VideoProbe $portraitRow.Output
    $portraitVideo = @($portraitProbe.streams | Where-Object codec_type -eq "video" | Select-Object -First 1)[0]
    $checks++
    if ($portraitVideo.sample_aspect_ratio -ne "1:1" -or $portraitVideo.display_aspect_ratio -ne "9:16") { throw "竖屏短边限制后显示比例错误：SAR=$($portraitVideo.sample_aspect_ratio) DAR=$($portraitVideo.display_aspect_ratio)" }
    # -SkipExistingHEVC must not hide a required downscale: 4K HEVC under -MaxHeight 1080 has work to do.
    $hevcScaleDir = Join-Path $WorkDirectory "output-hevc-scale"
    New-Item -ItemType Directory -Force -Path $hevcScaleDir | Out-Null
    $global:FFmpegBatchExitCode = 0
    & $compress -InputPath (Join-Path $extraSourceDir "fixture-4k-hevc.mp4") -OutputPath $hevcScaleDir -LogDirectory (Join-Path $hevcScaleDir '_logs') -Profile movie -MaxHeight 1080 -SkipExistingHEVC -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0
    $checks++
    if ($global:FFmpegBatchExitCode -ne 0) { throw "HEVC 缩放批次返回非零退出码：$global:FFmpegBatchExitCode" }
    $hevcScaleRows = @(Import-Csv -LiteralPath (Get-ChildItem -LiteralPath (Join-Path $hevcScaleDir "_logs") -Filter "report-*.csv" -File)[0].FullName)
    $hevcScaleRow = $hevcScaleRows | Where-Object { $_.Source -like "*fixture-4k-hevc.mp4" }
    $checks++
    if ($hevcScaleRow.Status -ne "SUCCESS" -or [int]$hevcScaleRow.OutputWidth -ne 1920 -or [int]$hevcScaleRow.OutputHeight -ne 1080) { throw "4K HEVC 在限高 1080 + -SkipExistingHEVC 下应重压到 1920x1080，实际状态=$($hevcScaleRow.Status) 尺寸=$($hevcScaleRow.OutputWidth)x$($hevcScaleRow.OutputHeight)" }
    # Without a downscale the same flag must still skip, otherwise it would re-encode every HEVC file.
    $hevcNoopDir = Join-Path $WorkDirectory "output-hevc-noop"
    New-Item -ItemType Directory -Force -Path $hevcNoopDir | Out-Null
    $global:FFmpegBatchExitCode = 0
    & $compress -InputPath (Join-Path $extraSourceDir "fixture-4k-hevc.mp4") -OutputPath $hevcNoopDir -LogDirectory (Join-Path $hevcNoopDir '_logs') -Profile movie -SkipExistingHEVC -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0
    $checks++
    if ($global:FFmpegBatchExitCode -ne 0) { throw "HEVC 无缩放跳过批次返回非零退出码：$global:FFmpegBatchExitCode" }
    $hevcNoopRow = @(Import-Csv -LiteralPath (Get-ChildItem -LiteralPath (Join-Path $hevcNoopDir "_logs") -Filter "report-*.csv" -File)[0].FullName) | Where-Object { $_.Source -like "*fixture-4k-hevc.mp4" }
    $checks++
    if ($hevcNoopRow.Status -ne "SKIPPED_EXISTING_HEVC") { throw "无需缩放的 HEVC 源应保持跳过，实际状态=$($hevcNoopRow.Status)" }
    # The two caps describe different geometry and must not be combined silently.
    $mixedCapsRejected = $false
    try {
        & $compress -InputPath (Join-Path $extraSourceDir "fixture-portrait-4k.mp4") -OutputPath (Join-Path $WorkDirectory "output-mixed-caps") -LogDirectory (Join-Path (Join-Path $WorkDirectory "output-mixed-caps") '_logs') -MaxHeight 1080 -MaxShortEdge 1080 -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0 | Out-Null
    } catch {
        if ($_.Exception.Message -match "不能同时指定") { $mixedCapsRejected = $true }
    }
    $checks++
    if (-not $mixedCapsRejected) { throw "-MaxHeight 与 -MaxShortEdge 同时指定时未被拒绝" }

    Write-Host "[9/14] 验证色彩标签透传（gamma 2.2 的 bt470m 名称）与 SAR 2:1 显示尺寸……"
    $metaSourceDir = Join-Path $WorkDirectory "source-meta"
    New-Item -ItemType Directory -Force -Path $metaSourceDir | Out-Null
    # transfer=4 is gamma 2.2. Modern FFprobe names it bt470m (the literal "gamma22" only survives in
    # older tooling) and libx265 accepts bt470m, so the tag must round-trip instead of being dropped.
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=640x360:rate=2,format=yuv420p","-t","2","-an","-vf","setparams=color_primaries=bt470bg:color_trc=4:colorspace=bt470bg","-c:v","libx264","-preset","ultrafast","-crf","35","-pix_fmt","yuv420p",(Join-Path $metaSourceDir "fixture-gamma22.mp4")) "gamma22 (bt470m) tagged"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=1280x720:rate=2,setsar=2/1","-t","2","-an","-c:v","libx264","-preset","ultrafast","-crf","35","-pix_fmt","yuv420p",(Join-Path $metaSourceDir "fixture-sar-2-1.mp4")) "SAR 2:1"
    $gammaSourceProbe = Get-VideoProbe (Join-Path $metaSourceDir "fixture-gamma22.mp4")
    $gammaSourceVideo = @($gammaSourceProbe.streams | Where-Object codec_type -eq "video" | Select-Object -First 1)[0]
    $checks++
    if ($gammaSourceVideo.color_transfer -ne "bt470m") { throw "gamma 2.2 样片未带上标签：color_transfer=$($gammaSourceVideo.color_transfer)" }
    $metaOutputDir = Join-Path $WorkDirectory "output-meta"
    New-Item -ItemType Directory -Force -Path $metaOutputDir | Out-Null
    $global:FFmpegBatchExitCode = 0
    & $compress -InputPath $metaSourceDir -OutputPath $metaOutputDir -LogDirectory (Join-Path $metaOutputDir '_logs') -Profile movie -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0
    $checks++
    if ($global:FFmpegBatchExitCode -ne 0) { throw "色彩/几何测试批次返回非零退出码：$global:FFmpegBatchExitCode" }
    $metaReport = Get-ChildItem -LiteralPath (Join-Path $metaOutputDir "_logs") -Filter "report-*.csv" -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    $metaRows = @(Import-Csv -LiteralPath $metaReport.FullName)
    $gammaRow = $metaRows | Where-Object { $_.Source -like "*fixture-gamma22.mp4" }
    $sarRow = $metaRows | Where-Object { $_.Source -like "*fixture-sar-2-1.mp4" }
    $checks++
    if ($gammaRow.Status -ne "SUCCESS") { throw "gamma 2.2 源压制失败：$($gammaRow.Status) $($gammaRow.Error)" }
    $gammaOutProbe = Get-VideoProbe $gammaRow.Output
    $gammaOutVideo = @($gammaOutProbe.streams | Where-Object codec_type -eq "video" | Select-Object -First 1)[0]
    $checks++
    if ($gammaOutVideo.color_transfer -ne "bt470m" -or $gammaOutVideo.color_primaries -ne "bt470bg" -or $gammaOutVideo.color_space -ne "bt470bg") {
        throw "输出色彩标签未按源透传：transfer=$($gammaOutVideo.color_transfer) primaries=$($gammaOutVideo.color_primaries) space=$($gammaOutVideo.color_space)"
    }
    $checks++
    if ($sarRow.Status -ne "SUCCESS" -or [int]$sarRow.DisplayWidth -ne 2560 -or [int]$sarRow.DisplayHeight -ne 720 -or $sarRow.ResolutionClass -ne "QHD_1440P_CLASS" -or [int]$sarRow.OutputWidth -ne 2560) {
        throw "SAR 2:1 显示尺寸/分辨率分类错误：显示=$($sarRow.DisplayWidth)x$($sarRow.DisplayHeight) 分类=$($sarRow.ResolutionClass) 输出=$($sarRow.OutputWidth)x$($sarRow.OutputHeight)"
    }

    Write-Host "[10/14] 验证续跑报表与首次编码一致（显示尺寸、分辨率分类、验证等级）……"
    $global:FFmpegBatchExitCode = 0
    & $compress -InputPath $metaSourceDir -OutputPath $metaOutputDir -LogDirectory (Join-Path $metaOutputDir '_logs') -Profile movie -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -NoProgress -VerifyExistingDecode -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0
    $checks++
    if ($global:FFmpegBatchExitCode -ne 0) { throw "续跑一致性批次返回非零退出码：$global:FFmpegBatchExitCode" }
    $metaResumeRows = @(Import-Csv -LiteralPath (Get-ChildItem -LiteralPath (Join-Path $metaOutputDir "_logs") -Filter "report-*.csv" -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1).FullName)
    foreach ($firstRow in $metaRows) {
        $resumeRow = $metaResumeRows | Where-Object { $_.Source -eq $firstRow.Source }
        $checks++
        if ($null -eq $resumeRow) { throw "续跑报表缺少文件：$($firstRow.Source)" }
        $checks++
        if ($resumeRow.Status -ne "SKIPPED_EXISTS") { throw "续跑应跳过已匹配输出：$($firstRow.Source) -> $($resumeRow.Status)" }
        $checks++
        if ([int]$resumeRow.DisplayWidth -ne [int]$firstRow.DisplayWidth -or [int]$resumeRow.DisplayHeight -ne [int]$firstRow.DisplayHeight) {
            throw "续跑显示尺寸与首次不一致：$($firstRow.Source) 首次=$($firstRow.DisplayWidth)x$($firstRow.DisplayHeight) 续跑=$($resumeRow.DisplayWidth)x$($resumeRow.DisplayHeight)"
        }
        $checks++
        if ($resumeRow.ResolutionClass -ne $firstRow.ResolutionClass) { throw "续跑分辨率分类与首次不一致：$($firstRow.Source) 首次=$($firstRow.ResolutionClass) 续跑=$($resumeRow.ResolutionClass)" }
        $checks++
        if ([int]$resumeRow.OutputWidth -ne [int]$firstRow.OutputWidth -or [int]$resumeRow.OutputHeight -ne [int]$firstRow.OutputHeight) { throw "续跑输出尺寸与首次不一致：$($firstRow.Source)" }
        $checks++
        if ($resumeRow.ValidationLevel -ne "FULL_DECODE") { throw "带 -VerifyExistingDecode 的续跑应记为 FULL_DECODE，实际 $($resumeRow.ValidationLevel)" }
    }
    # V3.9 and older manifests have no display fields. Resume must re-probe the source instead of
    # substituting coded dimensions, otherwise the same file lands in a different resolution class.
    $sarManifestPath = $sarRow.Output + ".ffmpeg-batch.json"
    $legacyManifest = Get-Content -LiteralPath $sarManifestPath -Raw | ConvertFrom-Json
    foreach ($legacyField in @("sourceDisplayWidth","sourceDisplayHeight","sourceResolutionClass","sourceSar","sourceRotation")) {
        $legacyManifest.PSObject.Properties.Remove($legacyField)
    }
    $legacyManifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $sarManifestPath -Encoding UTF8
    $global:FFmpegBatchExitCode = 0
    & $compress -InputPath (Join-Path $metaSourceDir "fixture-sar-2-1.mp4") -OutputPath $metaOutputDir -LogDirectory (Join-Path $metaOutputDir '_logs') -Profile movie -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0
    $checks++
    if ($global:FFmpegBatchExitCode -ne 0) { throw "旧清单续跑返回非零退出码：$global:FFmpegBatchExitCode" }
    $legacyResumeRow = @(Import-Csv -LiteralPath (Get-ChildItem -LiteralPath (Join-Path $metaOutputDir "_logs") -Filter "report-*.csv" -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1).FullName) | Where-Object { $_.Source -like "*fixture-sar-2-1.mp4" }
    $checks++
    if ($legacyResumeRow.Status -ne "SKIPPED_EXISTS") { throw "旧清单续跑应跳过匹配输出，实际 $($legacyResumeRow.Status)" }
    $checks++
    if ([int]$legacyResumeRow.DisplayWidth -ne 2560 -or $legacyResumeRow.ResolutionClass -ne "QHD_1440P_CLASS") {
        throw "旧清单续跑未重新探测显示尺寸：$($legacyResumeRow.DisplayWidth)x$($legacyResumeRow.DisplayHeight) $($legacyResumeRow.ResolutionClass)"
    }

    Write-Host "[11/14] 验证 -NoDecodeVerify 的验证等级不会被伪装成完整解码……"
    $tierOutputDir = Join-Path $WorkDirectory "output-structure-only"
    New-Item -ItemType Directory -Force -Path $tierOutputDir | Out-Null
    $global:FFmpegBatchExitCode = 0
    & $compress -InputPath $metaSourceDir -OutputPath $tierOutputDir -LogDirectory (Join-Path $tierOutputDir '_logs') -Profile movie -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -NoProgress -NoDecodeVerify -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0
    $checks++
    if ($global:FFmpegBatchExitCode -ne 0) { throw "-NoDecodeVerify 批次返回非零退出码：$global:FFmpegBatchExitCode" }
    foreach ($tierManifestFile in @(Get-ChildItem -LiteralPath $tierOutputDir -Filter "*.ffmpeg-batch.json" -File)) {
        $tierManifest = Get-Content -LiteralPath $tierManifestFile.FullName -Raw | ConvertFrom-Json
        $checks++
        if ([bool]$tierManifest.fullDecodeVerified) { throw "跳过完整解码却把 fullDecodeVerified 记为 true：$($tierManifestFile.Name)" }
        $checks++
        if (-not [bool]$tierManifest.decodeVerifySkipped) { throw "清单未记录 decodeVerifySkipped：$($tierManifestFile.Name)" }
        $checks++
        if ($null -ne $tierManifest.fullDecodeVerifiedAt) { throw "跳过完整解码却写入了 fullDecodeVerifiedAt：$($tierManifestFile.Name)" }
    }
    $tierSummary = Get-Content -LiteralPath (Get-ChildItem -LiteralPath (Join-Path $tierOutputDir "_logs") -Filter "summary-*.json" -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1).FullName -Raw | ConvertFrom-Json
    $checks++
    if ([int]$tierSummary.fullDecodeVerifiedFileCount -ne 0 -or [int]$tierSummary.structureOnlyFileCount -ne 2 -or [int]$tierSummary.unverifiedFileCount -ne 2) {
        throw "仅结构验证批次的汇总口径错误：full=$($tierSummary.fullDecodeVerifiedFileCount) structureOnly=$($tierSummary.structureOnlyFileCount) unverified=$($tierSummary.unverifiedFileCount)"
    }
    $global:FFmpegBatchExitCode = 0
    & $compress -InputPath $metaSourceDir -OutputPath $tierOutputDir -LogDirectory (Join-Path $tierOutputDir '_logs') -Profile movie -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -NoProgress -Encoder x265 -MinGainPercent 0 -EstimateSampleSeconds 0
    $checks++
    if ($global:FFmpegBatchExitCode -ne 0) { throw "仅结构验证输出的续跑返回非零退出码：$global:FFmpegBatchExitCode" }
    $tierResumeRows = @(Import-Csv -LiteralPath (Get-ChildItem -LiteralPath (Join-Path $tierOutputDir "_logs") -Filter "report-*.csv" -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1).FullName)
    foreach ($tierRow in $tierResumeRows) {
        $checks++
        if ($tierRow.ValidationLevel -ne "STRUCTURE_ONLY") { throw "仅结构验证的输出在续跑中被改写成 $($tierRow.ValidationLevel)：$($tierRow.Source)" }
    }
    $tierResumeSummary = Get-Content -LiteralPath (Get-ChildItem -LiteralPath (Join-Path $tierOutputDir "_logs") -Filter "summary-*.json" -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1).FullName -Raw | ConvertFrom-Json
    $checks++
    if ([int]$tierResumeSummary.fullDecodeVerifiedFileCount -ne 0) { throw "仅结构验证的输出在续跑汇总中被计入完整解码" }

    Write-Host "[12/14] 验证输出路径碰撞预检（demo.mp4 与 demo。mp4 必须拒绝整批）……"
    $collisionSourceDir = Join-Path $WorkDirectory "source-collision"
    $collisionOutputDir = Join-Path $WorkDirectory "output-collision"
    New-Item -ItemType Directory -Force -Path $collisionSourceDir,$collisionOutputDir | Out-Null
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=320x240:rate=2","-t","1","-an","-c:v","libx264","-preset","ultrafast","-crf","35","-pix_fmt","yuv420p",(Join-Path $collisionSourceDir "demo.mp4")) "collision demo"
    # FFmpeg refuses to write "。mp4" (it is not an extension at all), so build the second fixture
    # under a normal name and rename it: that is exactly the Chinese-IME file name that collides.
    $collisionTemp = Join-Path $WorkDirectory "collision-temp.mp4"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=320x240:rate=2","-t","1","-an","-c:v","libx264","-preset","ultrafast","-crf","35","-pix_fmt","yuv420p",$collisionTemp) "collision full-width"
    Move-Item -LiteralPath $collisionTemp -Destination (Join-Path $collisionSourceDir "demo。mp4") -Force
    foreach ($overwriteMode in @($false,$true)) {
        $collisionParams = @{ InputPath = $collisionSourceDir; OutputPath = $collisionOutputDir; LogDirectory = (Join-Path $collisionOutputDir "_logs"); Profile = "movie"; Preset = "ultrafast"; X265Pools = 2; X265FrameThreads = 1; NoProgress = $true; Encoder = "x265"; MinGainPercent = 0; EstimateSampleSeconds = 0 }
        if ($overwriteMode) { $collisionParams["Overwrite"] = $true }
        $collisionRejected = $false
        $checks++
        try { & $compress @collisionParams | Out-Null } catch { if ($_.Exception.Message -match "输出路径冲突") { $collisionRejected = $true } else { throw } }
        $checks++
        if (-not $collisionRejected) { throw "输出路径碰撞未被拒绝（Overwrite=$overwriteMode）" }
    }
    $checks++
    if (@(Get-ChildItem -LiteralPath $collisionOutputDir -Filter "*.mp4" -File -Recurse).Count -ne 0) { throw "碰撞批次在拒绝前已经开始编码并产生输出" }
    $collisionEvents = @(Get-ChildItem -LiteralPath (Join-Path $collisionOutputDir "_logs") -Filter "events-*.jsonl" -File | ForEach-Object { Get-Content -LiteralPath $_.FullName } | Where-Object { $_ -match '"output-path-collision"' })
    $checks++
    if ($collisionEvents.Count -lt 2) { throw "碰撞事件未按每次运行记录（实际 $($collisionEvents.Count) 条）" }

    Write-Host "[13/14] 验证 AMF 行的质量口径（CRF 列承载 QP 目标时必须显式标注 CQP）……"
    # A 10-bit source is refused by the AMF gate before any encoding, so this stays deterministic on
    # machines without an AMD GPU while still writing a full CSV row through the AMF code path.
    $amfOutputDir = Join-Path $WorkDirectory "output-amf-qp"
    $amfSourceDir = Join-Path $WorkDirectory "source-amf"
    New-Item -ItemType Directory -Force -Path $amfSourceDir,$amfOutputDir | Out-Null
    Copy-Item -LiteralPath (Join-Path $sourceDir "fixture-sdr-10bit.mp4") -Destination (Join-Path $amfSourceDir "fixture-sdr-10bit.mp4")
    & $compress -InputPath $amfSourceDir -OutputPath $amfOutputDir -LogDirectory (Join-Path $amfOutputDir '_logs') -Profile movie -Encoder amf-hevc -Preset ultrafast -NoProgress | Out-Null
    $amfRows = @(Get-ChildItem -LiteralPath (Join-Path $amfOutputDir "_logs") -Filter "report-*.csv" -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1 | ForEach-Object { Import-Csv -LiteralPath $_.FullName })
    $checks++
    if ($amfRows.Count -ne 1) { throw "AMF 报表行数异常：$($amfRows.Count)" }
    $amfRow = $amfRows[0]
    $checks++
    if ($amfRow.Status -ne "SKIPPED_AMF_10BIT") { throw "10-bit 源在 AMF 下应保护性跳过，实际 $($amfRow.Status)" }
    $checks++
    if ($amfRow.RateControl -ne "CQP") { throw "AMF 行的 RateControl 应为 CQP，实际 $($amfRow.RateControl)" }
    # V3.29.24：movie 的 AMF QP 由引擎自己给（22/24），不再落在参数默认 24/26。
    $checks++
    if ([int]$amfRow.QualityTarget -ne 22 -or [int]$amfRow.CRF -ne 21) { throw "AMF 行应记录独立 QP I=22（movie 档），同时保留兼容 CRF=21：QualityTarget=$($amfRow.QualityTarget) CRF=$($amfRow.CRF)" }
    $checks++
    if ([int]$amfRow.QpI -ne 22 -or [int]$amfRow.QpP -ne 24) { throw "AMF 行 QpI/QpP 应为 movie 档的 22/24，实际 $($amfRow.QpI)/$($amfRow.QpP)" }

    Write-Host "[14/14] 验证 Profile 定义在主脚本、Benchmark 与 profiles.json 三处一致……"
    & (Join-Path $PSScriptRoot "Test-Profile-Consistency.ps1")
    $checks++
    if (-not $?) { throw "Profile 一致性测试失败" }

    Write-Host "[全部通过] 回归测试通过（含碰撞预检、验证等级、续跑几何、色彩标签、AMF 质量口径、Profile 一致性与全跳过批次的安全汇总）。" -ForegroundColor Green
    $testSucceeded = $true
    Write-Host "测试目录：$WorkDirectory"
    Write-Host "首次 CSV：$($reports[0].FullName)"
    Write-Host "恢复 CSV：$($reportsAfterResume[0].FullName)"
    Write-Host "原分辨率 CSV：$($nativeReports[0].FullName)"
}
catch {
    Write-Error $_
    Write-Host "失败现场已保留：$WorkDirectory" -ForegroundColor Yellow
    throw
}
finally {
    # Never recursively delete a user-supplied path unless cleanup was explicitly requested.
    $mayCleanup = (-not $workDirectoryWasExplicit) -or [bool]$CleanupWorkDirectory
    if (-not $KeepWorkDirectory -and $testSucceeded -and $mayCleanup) {
        Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }
}



Write-Host ("断言数：{0}" -f $checks)
