#Requires -Version 7.0
# TEST-COUNT: 35
# HDR10 直通 + 硬件解码参数装配测试。
# 三部分：① 把 ffprobe 的分数型 mastering-display 换算成 x265 整数串的纯函数；
# ② New-FfmpegArgs 的参数装配（HDR10 的 master-display/max-cll/hdr10/repeat-headers、
#    d3d11va 的 -hwaccel 必须出现在 -i 之前、零拷贝时 pix_fmt 必须是 d3d11、GPU 缩放用 vpp_amf）；
# ③ 真跑一遍主脚本，验证输出文件里 mastering/CLL 的 SEI 真的活下来了。
# 需要 FFmpeg；不需要 GPU 编码器（②③ 只用参数与 x265）。
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$compress = Join-Path $PSScriptRoot "Compress-Video.ps1"
if (-not (Test-Path -LiteralPath $compress -PathType Leaf)) { throw "找不到主程序：$compress" }
$common = Join-Path $PSScriptRoot "lib\Fbe.Common.ps1"
if (-not (Test-Path -LiteralPath $common -PathType Leaf)) { throw "找不到公共库：$common" }
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$ffprobe = (Get-Command ffprobe -ErrorAction Stop).Source

function Get-FunctionText([string]$Path, [string]$Name) {
    # V3.29.124：视频引擎实现按职责拆到 lib\video\*.ps1；入口脚本先找，找不到再按文件名去模块里找。
    # V3.29.125：公共库拆到 lib\common\*.ps1，同样回退查找。
    $candidates = @($Path)
    $leaf = Split-Path -Leaf $Path
    $moduleDir = if ($leaf -eq 'Compress-Video.ps1') { Join-Path (Split-Path -Parent $Path) 'lib\video' } elseif ($leaf -eq 'Fbe.Common.ps1') { Join-Path $PSScriptRoot 'lib\common' } else { $null }
    if ($null -ne $moduleDir) {
        if (Test-Path -LiteralPath $moduleDir -PathType Container) {
            $candidates += @(Get-ChildItem -LiteralPath $moduleDir -Filter '*.ps1' -File | Sort-Object Name | ForEach-Object { $_.FullName })
        }
    }
    foreach ($candidate in $candidates) {
        $tokens = $null; $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($candidate, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count -gt 0) { throw "$candidate 有语法错误：$($parseErrors[0].Message)" }
        $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name }, $true) | Select-Object -First 1
        if ($null -ne $fn) { return $fn.Extent.Text }
    }
    throw "找不到函数 $Name（$Path 与 lib\video\*.ps1）"
}

$passed = 0
$failures = New-Object System.Collections.Generic.List[string]
function Assert-That([bool]$Condition, [string]$Message) {
    if ($Condition) { $script:passed++ } else { $script:failures.Add($Message) }
}

# --- ① 纯函数：坐标换算与 SEI 字符串 ---
$stub = @'
function Write-Log { param($Message, $Level, $EventName, $Data) }
function Write-SwallowedException { param($Context, $Message) }
'@
Invoke-Expression $stub
. ([scriptblock]::Create((Get-FunctionText $common "Get-ObjectField")))
. ([scriptblock]::Create((Get-FunctionText $compress "ConvertTo-X265DisplayCoordinate")))
. ([scriptblock]::Create((Get-FunctionText $compress "Get-HdrSideDataSummary")))

Assert-That ((ConvertTo-X265DisplayCoordinate "13250/50000" 50000) -eq 13250) "0.265 的色度坐标在 1/50000 单位下应换算成 13250，实际 $((ConvertTo-X265DisplayCoordinate '13250/50000' 50000))"
Assert-That ((ConvertTo-X265DisplayCoordinate "10000000/10000") -eq 10000000) "1000 nits 应换算成 10000000，实际 $((ConvertTo-X265DisplayCoordinate '10000000/10000'))"
Assert-That ((ConvertTo-X265DisplayCoordinate "50") -eq 500000) "无分母的整数按 1/10000 单位处理（50 单位 = 500000）"
Assert-That ($null -eq (ConvertTo-X265DisplayCoordinate "bad/50")) "非数字应返回 null 而不是抛异常"
Assert-That ($null -eq (ConvertTo-X265DisplayCoordinate "1/0")) "分母为 0 应返回 null"

$mastering = [pscustomobject]@{
    side_data_type = "Mastering display metadata"
    red_x = "34000/50000"; red_y = "16000/50000"
    green_x = "13250/50000"; green_y = "34500/50000"
    blue_x = "7500/50000"; blue_y = "3000/50000"
    white_point_x = "15635/50000"; white_point_y = "16450/50000"
    min_luminance = "50/10000"; max_luminance = "10000000/10000"
}
$cll = [pscustomobject]@{ side_data_type = "Content light level metadata"; max_content = 1000; max_average = 400 }
$dovi = [pscustomobject]@{ side_data_type = "DOVI configuration record" }
$summary = Get-HdrSideDataSummary @($mastering, $cll)
Assert-That ($summary.HasMastering -and $summary.MasterDisplay -eq "G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,50)") "master-display 字符串应与 x265 语法一致，实际 $($summary.MasterDisplay)"
Assert-That ($summary.HasContentLight -and $summary.MaxCll -eq "1000,400") "max-cll 应为 max_content,max_average，实际 $($summary.MaxCll)"
Assert-That (-not $summary.HasDolbyVision) "普通 HDR10 不应标成 Dolby Vision"
$dvSummary = Get-HdrSideDataSummary @($mastering, $dovi)
Assert-That ($dvSummary.HasDolbyVision) "出现 DOVI 记录应标 HasDolbyVision（调用方据此继续跳过）"
$partial = Get-HdrSideDataSummary @([pscustomobject]@{ side_data_type = "Mastering display metadata"; red_x = "34000/50000" })
Assert-That (-not $partial.HasMastering -and $partial.MasterDisplay -eq "") "字段不全时不应拼出半截 master-display"
$empty = Get-HdrSideDataSummary @()
Assert-That (-not $empty.HasMastering -and -not $empty.HasContentLight -and $empty.MasterDisplay -eq "") "空 side_data 应返回全空结论"

# --- ② New-FfmpegArgs 参数装配 ---
$script:Profiles = @{ live = @{ CRF = 22; X265 = "aq-mode=3:aq-strength=1.0" } }
. ([scriptblock]::Create((Get-FunctionText $compress "New-FfmpegArgs")))

$fakeFile = [IO.FileInfo]::new("C:\media\sample.mp4")
$fakeVideo = [pscustomobject]@{ index = 0; color_range = "tv" }
function New-Plan {
    param([string]$Encoder, [string]$Master = "", [string]$Cll = "", [string]$Hw = "off", [bool]$HwScale = $false, [bool]$NeedScale = $false)
    New-FfmpegArgs -File $fakeFile -VideoStream $fakeVideo -AudioStreams @() -SubStreams @() -NeedScale $NeedScale `
        -ScaleFilter $(if ($NeedScale) { "scale=w=1280:h=720:flags=lanczos,setsar=1" } else { "" }) -ScaleWidth 1280 -ScaleHeight 720 `
        -Encoder $Encoder -Profile "live" -Preset "slow" -CRF 22 -OutputPixelFormat $(if ($Encoder -eq "x265") { "yuv420p10le" } else { "yuv420p" }) `
        -OutputProfile $(if ($Encoder -eq "x265") { "main10" } else { "main" }) -X265Pools 8 -X265FrameThreads 2 `
        -AmfRateControl "cqp" -AmfQuality "balanced" -AmfQpI 24 -AmfQpP 26 -AmfVbaq $false -AmfPreAnalysis $false `
        -DeinterlaceFilter "" -HdrMasterDisplay $Master -HdrMaxCll $Cll -HardwareDecode $Hw -HardwareScale $HwScale `
        -Primaries "bt2020" -Transfer "smpte2084" -ColorSpace "bt2020nc" -PixelFormat "yuv420p10le" `
        -ProgressRefreshSeconds 1 -Temp "C:\media\out.partial.mp4"
}

$hdrPlan = New-Plan -Encoder "x265" -Master $summary.MasterDisplay -Cll $summary.MaxCll
$hdrArgs = [string[]]$hdrPlan.Arguments
$hdrParams = [string]$hdrArgs[[array]::IndexOf($hdrArgs, "-x265-params") + 1]
Assert-That ($hdrParams -like "*master-display=G(13250,34500)*") "HDR10 参数应带 master-display，实际 $hdrParams"
Assert-That ($hdrParams -like "*max-cll=1000,400*") "HDR10 参数应带 max-cll"
Assert-That ($hdrParams -like "*hdr10=1*" -and $hdrParams -like "*repeat-headers=1*") "HDR10 参数应带 hdr10=1 与 repeat-headers=1"
$trcIndex = [array]::IndexOf($hdrArgs, "-color_trc:v:0")
Assert-That ($trcIndex -ge 0 -and $hdrArgs[$trcIndex + 1] -eq "smpte2084") "HDR10 输出必须显式写 -color_trc:v:0 smpte2084"
$plainPlan = New-Plan -Encoder "x265"
$plainParams = [string]([string[]]$plainPlan.Arguments)[[array]::IndexOf([string[]]$plainPlan.Arguments, "-x265-params") + 1]
Assert-That ($plainParams -notlike "*master-display*" -and $plainParams -notlike "*hdr10=1*") "非 HDR 文件不应写入 HDR10 参数"

$hwAmf = [string[]](New-Plan -Encoder "amf-hevc" -Hw "d3d11va").Arguments
$hwIndex = [array]::IndexOf($hwAmf, "-hwaccel")
$inputIndex = [array]::IndexOf($hwAmf, "-i")
Assert-That ($hwIndex -ge 0 -and $hwIndex -lt $inputIndex) "-hwaccel 必须在 -i 之前（它是输入选项），实际 $hwIndex vs $inputIndex"
Assert-That ($hwAmf[$hwIndex + 1] -eq "d3d11va") "-hwaccel 的值应为 d3d11va"
Assert-That ([array]::IndexOf($hwAmf, "-hwaccel_output_format") -ge 0 -and $hwAmf[[array]::IndexOf($hwAmf, "-hwaccel_output_format") + 1] -eq "d3d11") "AMF 零拷贝需要 -hwaccel_output_format d3d11"
$pixFmtIndex = [array]::IndexOf($hwAmf, "-pix_fmt:v:0")
Assert-That ($pixFmtIndex -ge 0 -and $hwAmf[$pixFmtIndex + 1] -eq "d3d11") "AMF 零拷贝时 -pix_fmt:v:0 必须是 d3d11（写 nv12 会被编码器拒绝）"

$hwScale = [string[]](New-Plan -Encoder "amf-hevc" -Hw "d3d11va" -HwScale $true -NeedScale $true).Arguments
$vfIndex = [array]::IndexOf($hwScale, "-filter:v:0")
Assert-That ($vfIndex -ge 0 -and $hwScale[$vfIndex + 1] -eq "vpp_amf=w=1280:h=720") "GPU 缩放应走 -filter:v:0 vpp_amf 且宽高完整，实际 $(if ($vfIndex -ge 0) { $hwScale[$vfIndex + 1] })"
Assert-That ([array]::IndexOf($hwScale, "-pix_fmt:v:0") -lt 0) "vpp_amf 路径不能显式给 -pix_fmt:v:0（会与 AMF 表面格式冲突）"

$swAmf = [string[]](New-Plan -Encoder "amf-hevc").Arguments
Assert-That ([array]::IndexOf($swAmf, "-hwaccel") -lt 0) "默认（软件解码）不应出现 -hwaccel"
Assert-That ($swAmf[[array]::IndexOf($swAmf, "-pix_fmt:v:0") + 1] -eq "nv12") "软件解码的 AMF 路径保持 -pix_fmt:v:0 nv12"

$hwX265 = [string[]](New-Plan -Encoder "x265" -Hw "d3d11va").Arguments
Assert-That ([array]::IndexOf($hwX265, "-hwaccel_output_format") -lt 0) "x265 路径不加 -hwaccel_output_format（帧要下载回软件）"

# --- ③ 端到端：mastering/CLL 必须真的写进输出 ---
$work = Join-Path ([System.IO.Path]::GetTempPath()) ("ffmpeg-batch-hdr-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))
New-Item -ItemType Directory -Path (Join-Path $work "in") -Force | Out-Null
try {
    $source = Join-Path $work "in\hdr10.mp4"
    & $ffmpeg -hide_banner -loglevel error -y -f lavfi -i "gradients=s=320x240:r=24:d=3:c0=#204080:c1=#c0a060:n=4:speed=0.02" -t 3 `
        -c:v libx265 -preset ultrafast -crf 28 -pix_fmt yuv420p10le -color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc `
        -x265-params "log-level=error:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:hdr10=1:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,50):max-cll=1000,400" `
        $source 2>&1 | Out-Null
    $outRoot = Join-Path $work "out"
    # V3.29.112：显式给 -LogDir，后面要读 CSV 与事件流（HDR 只读标注）。
    $logRoot = Join-Path $work "log"
    & pwsh -NoProfile -File $compress -InputPath (Join-Path $work "in") -OutputPath $outRoot -Preset ultrafast -MinGainPercent 0 -NoProgress -LogDir $logRoot 2>&1 | Out-Null
    $output = Join-Path $outRoot "hdr10.hevc.mp4"
    Assert-That (Test-Path -LiteralPath $output) "HDR10 源应产出输出文件（不是被跳过）"
    if (Test-Path -LiteralPath $output) {
        $streamJson = & $ffprobe -v error -select_streams v:0 -show_entries stream=color_primaries,color_transfer,color_space,pix_fmt -of json $output | ConvertFrom-Json
        $outStream = @($streamJson.streams)[0]
        Assert-That ($outStream.color_transfer -eq "smpte2084" -and $outStream.color_primaries -eq "bt2020") "输出 VUI 必须是 PQ + BT.2020，实际 $($outStream.color_transfer)/$($outStream.color_primaries)"
        Assert-That ($outStream.pix_fmt -eq "yuv420p10le") "HDR10 直通必须保持 10-bit，实际 $($outStream.pix_fmt)"
        $frameJson = & $ffprobe -v error -select_streams v:0 -show_frames -read_intervals "%+#1" -show_entries frame=side_data_list -of json $output | ConvertFrom-Json
        $sideData = @((@($frameJson.frames)[0]).side_data_list)
        $masteringOut = @($sideData | Where-Object { [string]$_.side_data_type -match "Mastering display metadata" })
        $cllOut = @($sideData | Where-Object { [string]$_.side_data_type -match "Content light level metadata" })
        Assert-That ($masteringOut.Count -eq 1) "输出应带且只带一份 mastering display SEI"
        Assert-That ($cllOut.Count -eq 1 -and [int]$cllOut[0].max_content -eq 1000 -and [int]$cllOut[0].max_average -eq 400) "输出 MaxCLL/MaxFALL 应等于源值 1000/400"
        if ($masteringOut.Count -eq 1) {
            Assert-That ([string]$masteringOut[0].green_x -eq "13250/50000" -and [string]$masteringOut[0].max_luminance -eq "10000000/10000") "mastering 坐标与最大亮度应逐值还原（Gx=13250/50000、Lmax=1000 nit）"
        }
        # --- ④ V3.29.112：只读标注落在 CSV / 清单 / 事件里，且不改画质判定 ---
        # 标注是"给运维看的"，所以三处都要能查到；同时 CSV 里必须还是 SUCCESS，不能因为多写三列改变结局。
        $report = Get-ChildItem -LiteralPath $logRoot -Filter "report-*.csv" -File -ErrorAction SilentlyContinue | Select-Object -First 1
        $row = $null
        if ($report) { $row = @(Import-Csv -LiteralPath $report.FullName | Where-Object { $_.Source -like "*hdr10.mp4" })[0] }
        Assert-That ($null -ne $row -and $row.HdrKind -eq "hdr10" -and $row.Status -eq "SUCCESS") "CSV 的 HdrKind 应为 hdr10 且结局仍是 SUCCESS，实际 $(if ($row) { "$($row.HdrKind)/$($row.Status)" } else { "没有行" })"
        Assert-That ($null -ne $row -and $row.HdrMaxCll -eq "1000,400" -and $row.HdrMasterDisplay -like "G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,*") "CSV 应带源的 max-cll=1000,400 与完整 mastering-display，实际 $(if ($row) { "$($row.HdrMaxCll) | $($row.HdrMasterDisplay)" } else { "没有行" })"
        $manifestPath = $output + ".ffmpeg-batch.json"
        $manifest = if (Test-Path -LiteralPath $manifestPath) { Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json } else { $null }
        Assert-That ($null -ne $manifest -and [string]$manifest.hdrKind -eq "hdr10" -and [string]$manifest.hdrMaxCll -eq "1000,400") "清单应记录 hdrKind/hdrMaxCll，实际 $(if ($manifest) { "$($manifest.hdrKind)/$($manifest.hdrMaxCll)" } else { "没有清单" })"
        $events = Get-ChildItem -LiteralPath $logRoot -Filter "events-*.jsonl" -File -ErrorAction SilentlyContinue | Select-Object -First 1
        $hdrEvent = @(if ($events) { Select-String -LiteralPath $events.FullName -Pattern '"event":"hdr-detected"' -SimpleMatch } else { @() })
        Assert-That ($hdrEvent.Count -ge 1) "事件流应有一条 hdr-detected（只读标注事件）"
    }
} finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

if ($failures.Count -gt 0) { throw ("断言失败：`n - " + ($failures -join "`n - ")) }
Write-Host "HDR10 与硬件解码测试通过：分数→整数换算、SEI 字符串拼装、New-FfmpegArgs 的 HDR/硬解参数位置与格式、以及输出文件里 mastering/CLL SEI 的端到端保真。（$passed 项断言）" -ForegroundColor Green



