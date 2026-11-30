#Requires -Version 7.0

[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-regression-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
    [switch]$KeepWorkDirectory,
    [switch]$CleanupWorkDirectory
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$ffprobe = (Get-Command ffprobe -ErrorAction Stop).Source
$compress = Join-Path $PSScriptRoot "Compress-Video.ps1"
if (-not (Test-Path -LiteralPath $compress -PathType Leaf)) { throw "找不到主程序：$compress" }
if (Test-Path -LiteralPath $WorkDirectory) {
    $existingItems = @(Get-ChildItem -LiteralPath $WorkDirectory -Force -ErrorAction Stop)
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
    if ($LASTEXITCODE -ne 0) { throw "生成回归样片失败：$Name；详见 $ffmpegLog" }
}
function Get-VideoProbe([string]$Path) {
    $json = & $ffprobe -v error -show_streams -show_format -of json $Path 2>> $ffmpegLog
    if ($LASTEXITCODE -ne 0 -or -not $json) { throw "FFprobe 读取失败：$Path" }
    return ($json | ConvertFrom-Json)
}

try {
    Write-Host "[1/9] 生成 720p、1080p、1440p、4K、1440x1080 SAR、full-range、SDR Main10、BT.2020 SDR/未知 transfer、HDR 保护样片……"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=1280x720:rate=2","-t","2","-an","-c:v","libx264","-preset","ultrafast","-crf","35","-pix_fmt","yuv420p",(Join-Path $sourceDir "fixture-720p.mp4")) "720p"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=1920x1080:rate=2","-t","2","-an","-c:v","libx264","-preset","ultrafast","-crf","35","-pix_fmt","yuv420p",(Join-Path $sourceDir "fixture-1080p.mp4")) "1080p"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=2560x1440:rate=1","-t","1","-an","-c:v","libx264","-preset","ultrafast","-crf","38","-pix_fmt","yuv420p",(Join-Path $sourceDir "fixture-1440p.mp4")) "1440p"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=3840x2160:rate=1","-t","1","-an","-c:v","libx264","-preset","ultrafast","-crf","38","-pix_fmt","yuv420p",(Join-Path $sourceDir "fixture-4k.mp4")) "4K"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=1440x1080:rate=2,setsar=4/3","-t","2","-an","-c:v","libx264","-preset","ultrafast","-crf","35","-pix_fmt","yuv420p",(Join-Path $sourceDir "fixture-1440x1080-sar.mp4")) "1440x1080 SAR 4:3"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=640x360:rate=1,format=yuvj420p","-frames:v","1","-an","-c:v","libx264","-preset","ultrafast","-pix_fmt","yuvj420p","-color_range","pc",(Join-Path $sourceDir "fixture-fullrange.mp4")) "full-range yuvj420p"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=1280x720:rate=2,format=yuv420p10le","-t","2","-an","-c:v","libx265","-preset","ultrafast","-pix_fmt","yuv420p10le","-profile:v","main10","-x265-params","pools=2:frame-threads=1:log-level=error",(Join-Path $sourceDir "fixture-sdr-10bit.mp4")) "SDR Main10"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=1280x720:rate=2,format=yuv420p","-t","2","-an","-c:v","libx265","-preset","ultrafast","-pix_fmt","yuv420p","-profile:v","main","-color_primaries","bt2020","-color_trc","bt709","-colorspace","bt2020nc","-x265-params","pools=2:frame-threads=1:log-level=error:colorprim=bt2020:transfer=bt709:colormatrix=bt2020nc",(Join-Path $sourceDir "fixture-bt2020-sdr.mp4")) "BT.2020 SDR tagged"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=1280x720:rate=2,format=yuv420p","-t","2","-an","-c:v","libx265","-preset","ultrafast","-pix_fmt","yuv420p","-profile:v","main","-color_primaries","bt2020","-colorspace","bt2020nc","-x265-params","pools=2:frame-threads=1:log-level=error:colorprim=bt2020:colormatrix=bt2020nc",(Join-Path $sourceDir "fixture-bt2020-unknown.mp4")) "BT.2020 unknown transfer"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=1280x720:rate=2,format=yuv420p10le","-t","2","-an","-c:v","libx265","-preset","ultrafast","-pix_fmt","yuv420p10le","-profile:v","main10","-color_primaries","bt2020","-color_trc","smpte2084","-colorspace","bt2020nc","-x265-params","pools=2:frame-threads=1:log-level=error:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc",(Join-Path $sourceDir "fixture-hdr10.mp4")) "HDR10 tagged"

    Write-Host "[2/9] 执行混合分辨率批量压制（1440p/4K 最高限制 1080p）……"
    $global:FFmpegBatchExitCode = 0
    & $compress -InputPath $sourceDir -OutputPath $outputDir -Profile movie -MaxHeight 1080 -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -NoProgress
    if ($global:FFmpegBatchExitCode -ne 0) { throw "回归批次返回非零退出码：$global:FFmpegBatchExitCode" }

    Write-Host "[3/9] 检查 CSV 状态和分辨率……"
    $reports = Get-ChildItem -LiteralPath (Join-Path $outputDir "_logs") -Filter "report-*.csv" -File
    if (-not $reports) { throw "未生成 CSV 报告" }
    $rows = @(Import-Csv -LiteralPath $reports[0].FullName)
    if ($rows.Count -ne 10) { throw "预期 10 条处理结果，实际 $($rows.Count) 条" }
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
    if ($r720.Status -ne "SUCCESS" -or [int]$r720.OutputWidth -ne 1280 -or [int]$r720.OutputHeight -ne 720) { throw "720p 原分辨率保留测试失败" }
    if ($r1080.Status -ne "SUCCESS" -or [int]$r1080.OutputWidth -ne 1920 -or [int]$r1080.OutputHeight -ne 1080) { throw "1080p 原分辨率保留测试失败" }
    if ($r1440.Status -ne "SUCCESS" -or [int]$r1440.OutputWidth -ne 1920 -or [int]$r1440.OutputHeight -ne 1080 -or $r1440.ResolutionClass -ne "QHD_1440P_CLASS") { throw "1440p 下采样/分类测试失败" }
    if ($r4k.Status -ne "SUCCESS" -or [int]$r4k.OutputWidth -ne 1920 -or [int]$r4k.OutputHeight -ne 1080) { throw "4K 下采样至 1080p 测试失败" }
    if ($rSar.Status -ne "SUCCESS" -or [int]$rSar.OutputWidth -ne 1920 -or [int]$rSar.OutputHeight -ne 1080 -or [int]$rSar.DisplayWidth -ne 1920 -or [int]$rSar.DisplayHeight -ne 1080 -or $rSar.ResolutionClass -ne "FHD_1080P_CLASS") { throw "非方形像素 SAR 显示尺寸/规范化/分类测试失败" }
    if ($rFullRange.Status -ne "SUCCESS") { throw "full-range yuvj420p 输入测试失败：$($rFullRange.Status)" }
    if ($r10.Status -ne "SUCCESS" -or [int]$r10.BitDepth -ne 10) { throw "SDR 10-bit Main10 输入测试失败" }
    if ($rBt2020Sdr.Status -ne "SUCCESS") { throw "BT.2020 SDR 不应仅因色域标签而被误判 HDR；实际状态=$($rBt2020Sdr.Status)" }
    if ($rBt2020Unknown.Status -ne "SKIPPED_AMBIGUOUS_BT2020") { throw "BT.2020 未知 transfer 应保护性跳过；实际状态=$($rBt2020Unknown.Status)" }
    if ($rHdr.Status -ne "SKIPPED_HDR") { throw "HDR 保护性跳过测试失败；实际状态=$($rHdr.Status)" }
    foreach ($skippedRow in @($rBt2020Unknown,$rHdr)) {
        if ([string]::IsNullOrWhiteSpace([string]$skippedRow.ResolutionClass)) { throw "被跳过文件的 ResolutionClass 不应为空：$($skippedRow.Source)" }
    }
    if (@($rows | Where-Object { $_.LargerThanSource -eq "True" }).Count -eq 0) { throw "测试样片应至少有一个输出大于源文件，用于验证 larger-than-source 标记" }
    $csvHead = [byte[]](Get-Content -LiteralPath $reports[0].FullName -AsByteStream -TotalCount 3)
    if (($csvHead -join ',') -ne '239,187,191') { throw "CSV 报告缺少 UTF-8 BOM，Excel 打开中文路径可能乱码" }
    $manifestSample = Get-ChildItem -LiteralPath $outputDir -Recurse -Filter "*.ffmpeg-batch.json" -File | Select-Object -First 1
    $manifestObject = Get-Content -LiteralPath $manifestSample.FullName -Raw | ConvertFrom-Json
    if ([string]::IsNullOrWhiteSpace([string]$manifestObject.encoderParamHash) -or [string]::IsNullOrWhiteSpace([string]$manifestObject.audioPolicyVersion)) { throw "新清单缺少 encoderParamHash/audioPolicyVersion" }

    Write-Host "[4/9] 验证输出 Main/Main10 与完整解码……"
    foreach ($row in @($r720,$r1080,$r1440,$r4k,$rSar,$rFullRange,$r10,$rBt2020Sdr)) {
        $probe = Get-VideoProbe $row.Output
        $v = @($probe.streams | Where-Object codec_type -eq "video" | Select-Object -First 1)[0]
        if ($v.codec_name -ne "hevc") { throw "输出不是 HEVC：$($row.Output)" }
        if ($row.Source -ne $r10.Source -and $v.profile -ne "Main") { throw "8-bit 输出 HEVC Profile 不是 Main：$($v.profile)" }
        if ($row.Source -eq $r10.Source -and ($v.pix_fmt -ne "yuv420p10le" -or $v.profile -ne "Main 10")) { throw "10-bit Main10 输出像素格式/Profile 错误：$($v.pix_fmt) / $($v.profile)" }
        if ($row.Source -eq $rFullRange.Source -and ($v.pix_fmt -ne "yuvj420p" -or $v.color_range -ne "pc")) { throw "full-range 输出标签/像素格式错误：$($v.pix_fmt) range=$($v.color_range)" }
        & $ffmpeg -nostdin -v error -xerror -i $row.Output -map "0:v:0" -f null NUL 2>> $ffmpegLog
        if ($LASTEXITCODE -ne 0) { throw "输出完整解码检查失败：$($row.Output)" }
    }

    Write-Host "[5/9] 验证断点恢复/重复运行……"
    $global:FFmpegBatchExitCode = 0
    & $compress -InputPath $sourceDir -OutputPath $outputDir -Profile movie -MaxHeight 1080 -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -NoProgress -VerifyExistingDecode
    if ($global:FFmpegBatchExitCode -ne 0) { throw "第二次运行返回非零退出码：$global:FFmpegBatchExitCode" }
    $reportsAfterResume = Get-ChildItem -LiteralPath (Join-Path $outputDir "_logs") -Filter "report-*.csv" -File | Sort-Object LastWriteTime -Descending
    $resumeRows = @(Import-Csv -LiteralPath $reportsAfterResume[0].FullName)
    $resumeSuccessfulSkips = @($resumeRows | Where-Object Status -eq "SKIPPED_EXISTS").Count
    if ($resumeSuccessfulSkips -ne 8) { throw "重复运行应识别 8 个有清单且匹配的成功输出，实际 $resumeSuccessfulSkips" }
    $resumeSummaries = Get-ChildItem -LiteralPath (Join-Path $outputDir "_logs") -Filter "summary-*.json" -File | Sort-Object LastWriteTime -Descending
    if (-not $resumeSummaries) { throw "重复运行未生成 summary JSON；空 SUCCESS 集合可能触发汇总错误" }
    $resumeSummary = Get-Content -LiteralPath $resumeSummaries[0].FullName -Raw | ConvertFrom-Json
    if ([int]$resumeSummary.success -ne 0 -or [int]$resumeSummary.verifiedFileCount -ne 8) { throw "重复运行汇总计数错误：success=$($resumeSummary.success), verifiedFileCount=$($resumeSummary.verifiedFileCount)" }
    if ([double]$resumeSummary.verifiedOutputBytes -le 0) { throw "重复运行汇总未统计已验证的既有输出字节数" }
    if ([double]$resumeSummary.outputTotalBytes -ne 0) { throw "重复运行不应将未重新编码的文件计入本次新编码输出" }
    Write-Host "[5b/9] 验证 FFmpeg 版本变化与输入目录移动不会使已验证输出失效……"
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
    & $compress -InputPath $movedSourceDir -OutputPath $outputDir -Profile movie -MaxHeight 1080 -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -NoProgress
    if ($global:FFmpegBatchExitCode -ne 0) { throw "FFmpeg 版本/目录变化后的续跑返回非零退出码：$global:FFmpegBatchExitCode" }
    $driftReport = Get-ChildItem -LiteralPath (Join-Path $outputDir "_logs") -Filter "report-*.csv" -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    $driftSkips = @(Import-Csv -LiteralPath $driftReport.FullName | Where-Object Status -eq "SKIPPED_EXISTS").Count
    if ($driftSkips -ne 8) { throw "FFmpeg 版本变化 + 输入目录移动后应仍识别 8 个有效输出，实际 $driftSkips" }

    Write-Host "[6/9] 验证默认模式保留 1440p / 4K 源分辨率……"
    $nativeOutputDir = Join-Path $WorkDirectory "output-native"
    New-Item -ItemType Directory -Force -Path $nativeOutputDir | Out-Null
    $global:FFmpegBatchExitCode = 0
    & $compress -InputPath $sourceDir -OutputPath $nativeOutputDir -Profile movie -MaxHeight 0 -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -NoProgress
    if ($global:FFmpegBatchExitCode -ne 0) { throw "原分辨率保留测试批次返回非零退出码：$global:FFmpegBatchExitCode" }
    $nativeReports = Get-ChildItem -LiteralPath (Join-Path $nativeOutputDir "_logs") -Filter "report-*.csv" -File
    $nativeRows = @(Import-Csv -LiteralPath $nativeReports[0].FullName)
    $native1440 = $nativeRows | Where-Object { $_.Source -like "*fixture-1440p.mp4" }
    $native4k = $nativeRows | Where-Object { $_.Source -like "*fixture-4k.mp4" }
    if ($native1440.Status -ne "SUCCESS" -or [int]$native1440.OutputWidth -ne 2560 -or [int]$native1440.OutputHeight -ne 1440) { throw "默认模式未保留 1440p 原始分辨率" }
    if ($native4k.Status -ne "SUCCESS" -or [int]$native4k.OutputWidth -ne 3840 -or [int]$native4k.OutputHeight -ne 2160) { throw "默认模式未保留 4K 原始分辨率" }

    Write-Host "[7/9] 验证 anamorphic SAR 4:3 源限高到 720 时仍保持 16:9 显示比例……"
    $sarCapOutputDir = Join-Path $WorkDirectory "output-sar-cap"
    New-Item -ItemType Directory -Force -Path $sarCapOutputDir | Out-Null
    $global:FFmpegBatchExitCode = 0
    & $compress -InputPath (Join-Path $sourceDir "fixture-1440x1080-sar.mp4") -OutputPath $sarCapOutputDir -Profile movie -MaxHeight 720 -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -NoProgress
    if ($global:FFmpegBatchExitCode -ne 0) { throw "anamorphic SAR 限高测试批次返回非零退出码：$global:FFmpegBatchExitCode" }
    $sarCapReports = Get-ChildItem -LiteralPath (Join-Path $sarCapOutputDir "_logs") -Filter "report-*.csv" -File
    $sarCapRows = @(Import-Csv -LiteralPath $sarCapReports[0].FullName)
    $sarCapRow = $sarCapRows | Where-Object { $_.Source -like "*fixture-1440x1080-sar.mp4" }
    if ($sarCapRow.Status -ne "SUCCESS" -or [int]$sarCapRow.OutputWidth -ne 1280 -or [int]$sarCapRow.OutputHeight -ne 720) { throw "anamorphic SAR 限高后尺寸错误：$($sarCapRow.OutputWidth)x$($sarCapRow.OutputHeight)" }
    $sarCapProbe = Get-VideoProbe $sarCapRow.Output
    $sarCapVideo = @($sarCapProbe.streams | Where-Object codec_type -eq "video" | Select-Object -First 1)[0]
    if ($sarCapVideo.sample_aspect_ratio -ne "1:1" -or $sarCapVideo.display_aspect_ratio -ne "16:9") { throw "anamorphic SAR 限高后显示比例错误：SAR=$($sarCapVideo.sample_aspect_ratio) DAR=$($sarCapVideo.display_aspect_ratio)" }

    Write-Host "[8/9] 验证竖屏短边限制与 HEVC 跳过顺序……"
    $extraSourceDir = Join-Path $WorkDirectory "source-extra"
    New-Item -ItemType Directory -Force -Path $extraSourceDir | Out-Null
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=2160x3840:rate=1","-t","1","-an","-c:v","libx264","-preset","ultrafast","-crf","38","-pix_fmt","yuv420p",(Join-Path $extraSourceDir "fixture-portrait-4k.mp4")) "portrait 4K"
    Invoke-FixtureFFmpeg @("-hide_banner","-y","-f","lavfi","-i","testsrc2=size=3840x2160:rate=1","-t","1","-an","-c:v","libx265","-preset","ultrafast","-crf","38","-pix_fmt","yuv420p","-x265-params","pools=2:frame-threads=1:log-level=error",(Join-Path $extraSourceDir "fixture-4k-hevc.mp4")) "4K HEVC"
    # 3840x2160 -> 1920x1080 and 2160x3840 -> 1080x1920: the same pixel budget regardless of
    # orientation. Capping the height instead reduced the portrait clip to 606x1080.
    $portraitOutputDir = Join-Path $WorkDirectory "output-portrait"
    New-Item -ItemType Directory -Force -Path $portraitOutputDir | Out-Null
    $global:FFmpegBatchExitCode = 0
    & $compress -InputPath (Join-Path $extraSourceDir "fixture-portrait-4k.mp4") -OutputPath $portraitOutputDir -Profile movie -MaxShortEdge 1080 -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -NoProgress
    if ($global:FFmpegBatchExitCode -ne 0) { throw "竖屏短边限制批次返回非零退出码：$global:FFmpegBatchExitCode" }
    $portraitRows = @(Import-Csv -LiteralPath (Get-ChildItem -LiteralPath (Join-Path $portraitOutputDir "_logs") -Filter "report-*.csv" -File)[0].FullName)
    $portraitRow = $portraitRows | Where-Object { $_.Source -like "*fixture-portrait-4k.mp4" }
    if ($portraitRow.Status -ne "SUCCESS" -or [int]$portraitRow.OutputWidth -ne 1080 -or [int]$portraitRow.OutputHeight -ne 1920) { throw "竖屏 4K 限短边 1080 后尺寸错误：$($portraitRow.OutputWidth)x$($portraitRow.OutputHeight)" }
    $portraitProbe = Get-VideoProbe $portraitRow.Output
    $portraitVideo = @($portraitProbe.streams | Where-Object codec_type -eq "video" | Select-Object -First 1)[0]
    if ($portraitVideo.sample_aspect_ratio -ne "1:1" -or $portraitVideo.display_aspect_ratio -ne "9:16") { throw "竖屏短边限制后显示比例错误：SAR=$($portraitVideo.sample_aspect_ratio) DAR=$($portraitVideo.display_aspect_ratio)" }
    # -SkipExistingHEVC must not hide a required downscale: 4K HEVC under -MaxHeight 1080 has work to do.
    $hevcScaleDir = Join-Path $WorkDirectory "output-hevc-scale"
    New-Item -ItemType Directory -Force -Path $hevcScaleDir | Out-Null
    $global:FFmpegBatchExitCode = 0
    & $compress -InputPath (Join-Path $extraSourceDir "fixture-4k-hevc.mp4") -OutputPath $hevcScaleDir -Profile movie -MaxHeight 1080 -SkipExistingHEVC -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -NoProgress
    if ($global:FFmpegBatchExitCode -ne 0) { throw "HEVC 缩放批次返回非零退出码：$global:FFmpegBatchExitCode" }
    $hevcScaleRows = @(Import-Csv -LiteralPath (Get-ChildItem -LiteralPath (Join-Path $hevcScaleDir "_logs") -Filter "report-*.csv" -File)[0].FullName)
    $hevcScaleRow = $hevcScaleRows | Where-Object { $_.Source -like "*fixture-4k-hevc.mp4" }
    if ($hevcScaleRow.Status -ne "SUCCESS" -or [int]$hevcScaleRow.OutputWidth -ne 1920 -or [int]$hevcScaleRow.OutputHeight -ne 1080) { throw "4K HEVC 在限高 1080 + -SkipExistingHEVC 下应重压到 1920x1080，实际状态=$($hevcScaleRow.Status) 尺寸=$($hevcScaleRow.OutputWidth)x$($hevcScaleRow.OutputHeight)" }
    # Without a downscale the same flag must still skip, otherwise it would re-encode every HEVC file.
    $hevcNoopDir = Join-Path $WorkDirectory "output-hevc-noop"
    New-Item -ItemType Directory -Force -Path $hevcNoopDir | Out-Null
    $global:FFmpegBatchExitCode = 0
    & $compress -InputPath (Join-Path $extraSourceDir "fixture-4k-hevc.mp4") -OutputPath $hevcNoopDir -Profile movie -SkipExistingHEVC -Preset ultrafast -X265Pools 2 -X265FrameThreads 1 -NoProgress
    if ($global:FFmpegBatchExitCode -ne 0) { throw "HEVC 无缩放跳过批次返回非零退出码：$global:FFmpegBatchExitCode" }
    $hevcNoopRow = @(Import-Csv -LiteralPath (Get-ChildItem -LiteralPath (Join-Path $hevcNoopDir "_logs") -Filter "report-*.csv" -File)[0].FullName) | Where-Object { $_.Source -like "*fixture-4k-hevc.mp4" }
    if ($hevcNoopRow.Status -ne "SKIPPED_EXISTING_HEVC") { throw "无需缩放的 HEVC 源应保持跳过，实际状态=$($hevcNoopRow.Status)" }
    # The two caps describe different geometry and must not be combined silently.
    $mixedCapsRejected = $false
    try {
        & $compress -InputPath (Join-Path $extraSourceDir "fixture-portrait-4k.mp4") -OutputPath (Join-Path $WorkDirectory "output-mixed-caps") -MaxHeight 1080 -MaxShortEdge 1080 -NoProgress | Out-Null
    } catch {
        if ($_.Exception.Message -match "不能同时指定") { $mixedCapsRejected = $true }
    }
    if (-not $mixedCapsRejected) { throw "-MaxHeight 与 -MaxShortEdge 同时指定时未被拒绝" }

    Write-Host "[9/9] 全部回归测试通过（含全跳过批次的安全汇总）。" -ForegroundColor Green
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
