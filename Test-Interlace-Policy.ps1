#Requires -Version 7.0
# TEST-COUNT: 16
# Interlace policy regression: field_order tt/bb/tb/bt must go through bwdif under the default
# -InterlacePolicy auto, must be skipped under skip, and progressive sources must not gain a filter.
# Requires PowerShell 7 and FFmpeg with libx264/libx265.
[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-interlace-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
    [switch]$KeepWorkDirectory
)
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$ffprobe = (Get-Command ffprobe -ErrorAction Stop).Source
$compress = Join-Path $PSScriptRoot "Compress-Video.ps1"
if (-not (Test-Path -LiteralPath $compress -PathType Leaf)) { throw "找不到主程序：$compress" }
if (Test-Path -LiteralPath $WorkDirectory) {
    if (@(Get-ChildItem -LiteralPath $WorkDirectory -Force).Count -gt 0) { throw "测试目录必须为空：$WorkDirectory" }
} else { New-Item -ItemType Directory -Force -Path $WorkDirectory | Out-Null }
$WorkDirectory = (Resolve-Path -LiteralPath $WorkDirectory).Path
$passed = 0
$failures = New-Object System.Collections.Generic.List[string]

function Assert-True([bool]$Condition, [string]$Message) {
    if ($Condition) { $script:passed++ } else { $script:failures.Add($Message) }
}

function Get-FieldOrder([string]$Path) {
    $value = (& $ffprobe -v error -select_streams v:0 -show_entries stream=field_order -of default=nw=1:nk=1 $Path 2>$null | Select-Object -First 1)
    if ($null -eq $value -or [string]::IsNullOrWhiteSpace([string]$value)) { return "unknown" }
    return ([string]$value).Trim()
}

function Get-Summary([object[]]$Output) {
    return ($Output | Where-Object { $null -ne $_ -and $_.PSObject.Properties["kind"] -and $_.kind -eq "batch-summary" } | Select-Object -Last 1)
}

$testOk = $false
try {
    $ttSource = Join-Path $WorkDirectory "interlaced-tt.mp4"
    $progSource = Join-Path $WorkDirectory "progressive.mp4"
    # tff=1 makes x264 emit field_order=tt, which is exactly what the auto policy keys on.
    & $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i "testsrc2=size=720x576:rate=25:duration=8" -f lavfi -i "sine=frequency=440:duration=8" -c:v libx264 -preset veryfast -crf 18 -flags +ildct+ilme -x264-params "tff=1" -c:a aac -b:a 96k $ttSource
    & $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i "testsrc2=size=720x576:rate=25:duration=8" -f lavfi -i "sine=frequency=440:duration=8" -c:v libx264 -preset veryfast -crf 18 -pix_fmt yuv420p -c:a aac -b:a 96k $progSource
    if ($LASTEXITCODE -ne 0) { throw "无法生成样片" }
    Assert-True ((Get-FieldOrder $ttSource) -eq "tt") "样片未标记为 tt 场序，无法验证隔行路径（实际 $(Get-FieldOrder $ttSource)）"

    # 1) auto (default): deinterlace instead of skipping.
    $autoDir = Join-Path $WorkDirectory "out-auto"
    $autoSummary = Get-Summary (& $compress -InputPath $ttSource -OutputPath $autoDir -LogDirectory (Join-Path $autoDir '_logs') -Profile movie -Encoder x265 -CRF 30 -Preset ultrafast -MinGainPercent 0 -EstimateSampleSeconds 0 -NoProgress)
    if (-not $autoSummary) { throw "auto 运行未返回 batch-summary" }
    $autoRow = Import-Csv -LiteralPath $autoSummary.report | Select-Object -Last 1
    Assert-True ($autoRow.Status -eq "SUCCESS") "隔行源在 auto 下应为 SUCCESS，实际 $($autoRow.Status) / $($autoRow.SkipReason)"
    $autoOutput = Join-Path $autoDir "interlaced-tt.hevc.mp4"
    Assert-True (Test-Path -LiteralPath $autoOutput) "auto 未产出 $autoOutput"
    $autoLog = Get-Content -LiteralPath (Join-Path $autoDir "_logs" (Split-Path -Leaf $autoSummary.log)) -Raw
    Assert-True ($autoLog -match '-filter:v:0 bwdif=mode=send_frame') "auto 的 ffmpeg 参数里没有 bwdif send_frame"
    Assert-True ($autoLog -match 'parity=auto') "bwdif 未按声明场序自动选 parity"
    if (Test-Path -LiteralPath $autoOutput) {
        $outField = Get-FieldOrder $autoOutput
        Assert-True ($outField -notin @("tt","bb","tb","bt")) "输出仍是隔行标记（$outField），去隔行没有生效"
        $outFrames = [int](& $ffprobe -v error -select_streams v:0 -count_frames -show_entries stream=nb_read_frames -of default=nw=1:nk=1 $autoOutput 2>$null | Select-Object -First 1)
        # send_frame keeps one output frame per input frame; send_field would double it.
        Assert-True ($outFrames -eq 200) "send_frame 应保持 200 帧（8 秒 × 25fps），实际 $outFrames"
    }

    # 2) skip: the old protective behaviour must still be reachable.
    $skipDir = Join-Path $WorkDirectory "out-skip"
    $skipSummary = Get-Summary (& $compress -InputPath $ttSource -OutputPath $skipDir -LogDirectory (Join-Path $skipDir '_logs') -Profile movie -Encoder x265 -InterlacePolicy skip -CRF 30 -Preset ultrafast -MinGainPercent 0 -EstimateSampleSeconds 0 -NoProgress)
    $skipRow = Import-Csv -LiteralPath $skipSummary.report | Select-Object -Last 1
    Assert-True ($skipRow.Status -eq "SKIPPED_INTERLACED") "InterlacePolicy=skip 应判 SKIPPED_INTERLACED，实际 $($skipRow.Status)"
    Assert-True ($skipRow.SkipReason -match 'field_order=tt') "跳过原因未写明场序：$($skipRow.SkipReason)"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $skipDir "interlaced-tt.hevc.mp4"))) "skip 模式仍然产出了文件"

    # 3) progressive must not be touched by the filter chain.
    $progDir = Join-Path $WorkDirectory "out-prog"
    $progSummary = Get-Summary (& $compress -InputPath $progSource -OutputPath $progDir -LogDirectory (Join-Path $progDir '_logs') -Profile movie -Encoder x265 -CRF 30 -Preset ultrafast -MinGainPercent 0 -EstimateSampleSeconds 0 -NoProgress)
    $progRow = Import-Csv -LiteralPath $progSummary.report | Select-Object -Last 1
    Assert-True ($progRow.Status -eq "SUCCESS") "逐行源应为 SUCCESS，实际 $($progRow.Status)"
    $progLog = Get-Content -LiteralPath (Join-Path $progDir "_logs" (Split-Path -Leaf $progSummary.log)) -Raw
    # Match the filter chain, not the word: the batch header line mentions "bwdif" as policy text.
    Assert-True ($progLog -notmatch '-filter:v:0 bwdif') "逐行源被加上了 bwdif（会损失垂直细节）"

    # 4) unknown field order warns and passes through instead of guessing.
    $unknownSource = Join-Path $WorkDirectory "unknown-field.mp4"
    & $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i "testsrc2=size=640x360:rate=25:duration=4" -c:v libx264 -preset veryfast -crf 20 -pix_fmt yuv420p $unknownSource
    $unknownDir = Join-Path $WorkDirectory "out-unknown"
    $unknownSummary = Get-Summary (& $compress -InputPath $unknownSource -OutputPath $unknownDir -LogDirectory (Join-Path $unknownDir '_logs') -Profile movie -Encoder x265 -CRF 30 -Preset ultrafast -MinGainPercent 0 -EstimateSampleSeconds 0 -NoProgress)
    $unknownRow = Import-Csv -LiteralPath $unknownSummary.report | Select-Object -Last 1
    Assert-True ($unknownRow.Status -eq "SUCCESS") "unknown 场序应按逐行处理，实际 $($unknownRow.Status)"

    # 5) V3.29.146：HEVC + unknown 场序 + -SkipExistingHEVC 时，HEVC 跳过判定必须先于 idet 探测。
    #    MPEG-TS 里的 HEVC 不声明 field_order（ffprobe 报 unknown），正是会触发 3 次 idet 解码的那类源；
    #    本来注定跳过的文件若先跑了探测，日志会留下 interlace-probe-* 与 *.idet.log。
    $hevcMp4 = Join-Path $WorkDirectory "hevc-unknown.mp4"
    $hevcTs = Join-Path $WorkDirectory "hevc-unknown.ts"
    & $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i "testsrc2=size=320x240:rate=10:duration=1" -an -c:v libx265 -preset ultrafast -pix_fmt yuv420p -x265-params log-level=error $hevcMp4
    & $ffmpeg -hide_banner -nostdin -y -v error -i $hevcMp4 -c copy $hevcTs
    if ($LASTEXITCODE -ne 0) { throw "无法生成 HEVC MPEG-TS 样片" }
    Assert-True ((Get-FieldOrder $hevcTs) -eq "unknown") "HEVC MPEG-TS 样片应报 unknown 场序，实际 $(Get-FieldOrder $hevcTs)（用例前提不成立）"
    $hevcDir = Join-Path $WorkDirectory "out-hevc-skip"
    $hevcSummary = Get-Summary (& $compress -InputPath $hevcTs -OutputPath $hevcDir -LogDirectory (Join-Path $hevcDir '_logs') -Profile movie -Encoder x265 -SkipExistingHEVC -InterlaceProbeSeconds 2 -CRF 30 -Preset ultrafast -MinGainPercent 0 -EstimateSampleSeconds 0 -NoProgress)
    $hevcRow = Import-Csv -LiteralPath $hevcSummary.report | Select-Object -Last 1
    Assert-True ($hevcRow.Status -eq "SKIPPED_EXISTING_HEVC") "unknown 场序 HEVC + -SkipExistingHEVC 应判 SKIPPED_EXISTING_HEVC，实际 $($hevcRow.Status) / $($hevcRow.SkipReason)"
    $hevcLogText = (@(Get-ChildItem -LiteralPath (Join-Path $hevcDir '_logs') -Recurse -File | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join "`n")
    Assert-True ($hevcLogText -notmatch 'interlace-probe-') "注定跳过的 HEVC 源仍跑了 idet 探测（日志出现 interlace-probe-）：跳过判定排在了探测之后"

    if ($failures.Count -gt 0) { throw ("断言失败：`n - " + ($failures -join "`n - ")) }
    $testOk = $true
    Write-Host "隔行策略回归通过：auto 走 bwdif send_frame 且输出帧数不变、skip 恢复保护性跳过、逐行源不加滤镜、unknown 场序按逐行处理、unknown 场序 HEVC 在 -SkipExistingHEVC 下先跳过不探测。（$passed 项断言）" -ForegroundColor Green
}
finally {
    if ($testOk -and -not $KeepWorkDirectory) { Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue }
    elseif (-not $testOk) { Write-Warning "测试失败，保留现场：$WorkDirectory" }
}
