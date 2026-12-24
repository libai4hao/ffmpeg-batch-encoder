#Requires -Version 7.0
# TEST-COUNT: 58
# Compress-Video.ps1 的 V3.24.0 封面回归：本文件先覆盖函数级用例（Commit 1 口径）。
# 端到端用例（真的编码一条带封面流的产物）在 Commit 2 接入后追加，理由见
# docs/V3.24.0-THUMBNAIL-COVER-PLAN.md §8。
#
# 这里钉住三件事，它们都是"看起来能跑、实际会错"的地方：
#   1. 封面本身就是一条 video 流，任何"取第一条视频流"都会取到 mjpeg；
#   2. 取源封面必须用全局流索引（0:<index>），不能把全局索引当视频序号拼成 0:v:<n>；
#   3. 源封面不一定是 JPEG，-c copy 不会把它变成 JPEG，出口格式必须统一成 mjpeg。
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = $PSScriptRoot
$target = Join-Path $repo 'Compress-Video.ps1'
$common = Join-Path $repo 'lib\Fbe.Common.ps1'
if (-not (Test-Path -LiteralPath $target -PathType Leaf)) { throw "缺少被测脚本：$target" }
if (-not (Test-Path -LiteralPath $common -PathType Leaf)) { throw "缺少公共库：$common" }
foreach ($tool in @('ffmpeg', 'ffprobe')) {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { throw "PATH 里没有 $tool，无法跑封面用例" }
}

$passed = 0
$failures = New-Object System.Collections.Generic.List[string]

function Assert-That([bool]$Condition, [string]$Label, [string]$Detail) {
    if ($Condition) {
        $script:passed++
        Write-Host "[PASS] $Label"
    }
    else {
        $script:failures.Add("$Label：$Detail")
        Write-Host "[FAIL] $Label — $Detail"
    }
}

function Get-FunctionText([string]$Path, [string]$Name) {
    # V3.29.124：视频引擎实现按职责拆到 lib\video\*.ps1；入口脚本先找，找不到再按文件名去模块里找。
    $candidates = @($Path)
    if ((Split-Path -Leaf $Path) -eq 'Compress-Video.ps1') {
        $moduleDir = Join-Path (Split-Path -Parent $Path) 'lib\video'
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

# ---------------------------------------------------------------- 装载被测函数
# 日志函数换成空实现：本文件只验证封面逻辑，不写批处理日志、不碰 JSONL。
function Write-Log { param([string]$Message, [string]$Level = "INFO", [string]$Event = "log", [hashtable]$Data = $null, [switch]$Key, [string]$Tone = "") }
function Write-SwallowedException { param([string]$Context, [string]$Message) }
# lib 的 Register-QueueTemp 会读这两个脚本级变量；本测试不起队列，登记即空操作。
$script:QueueActive = $false

$script:FFmpeg = (Get-Command ffmpeg).Source
$script:FFprobe = (Get-Command ffprobe).Source
$script:ProbeTimeoutSeconds = 120
$script:LogFile = ""
$script:ThumbnailHardMaxBytes = 512 * 1024
$script:ThumbnailTargetBytes = 60 * 1024

$videoText = Get-Content -LiteralPath $target -Raw
Assert-That ($videoText -match '(?m)^\$script:ThumbnailHardMaxBytes\s*=\s*512\s*\*\s*1024\s*$') '常量 / 硬上限 512 KB 与脚本一致' 'Compress-Video.ps1 里找不到 $script:ThumbnailHardMaxBytes = 512 * 1024'
Assert-That ($videoText -match '(?m)^\$script:ThumbnailTargetBytes\s*=\s*60\s*\*\s*1024\s*$') '常量 / 软目标 60 KB 与脚本一致' 'Compress-Video.ps1 里找不到 $script:ThumbnailTargetBytes = 60 * 1024'

foreach ($name in @(
        'Get-ObjectField', 'Get-ResolutionClass', 'Get-DisplayGeometry', 'Wait-ProcessExitBounded',
        'Invoke-LoggedNative', 'Get-Probe', 'Get-DecodeVerifyThreadArgs',
        # V3.29.8 把捕获/强杀收进 lib 之后，Export-SourceCover 与 Get-Probe 都改用 Invoke-CapturedNative，
        # 而本脚本只按函数名逐个装载，没带上这两个实现——于是从 V3.29.8 起这个测试一直在
        # "Invoke-CapturedNative 不是 cmdlet" 上失败（V3.29.33 修）。
        'Invoke-CapturedNative', 'Stop-NativeProcessTree', 'Register-QueueTemp',
        'Get-EvenEdge', 'Get-ThumbnailTargetSize', 'Get-CoverSeekSeconds', 'Test-CoverHdrSource',
        'Get-ThumbnailParamSignature', 'Get-PrimaryVideoStreams', 'Get-PrimaryVideoStream', 'Get-CoverStream',
        'Export-SourceCover', 'New-ThumbnailImage', 'Test-ThumbnailImage')) {
    # 公共函数已抽进 lib\Fbe.Common.ps1：先在引擎里找，找不到再去公共库；两个都没有才报错，并把两个路径都写出来。
    $fnText = $null
    $lastError = $null
    # V3.29.125 Phase 1：Fbe.Common.ps1 拆成兼容入口 + lib\common\*.ps1。
    $commonCandidates = @($common)
    $commonModuleDir = Join-Path $PSScriptRoot 'lib\common'
    if (Test-Path -LiteralPath $commonModuleDir -PathType Container) {
        $commonCandidates += @(Get-ChildItem -LiteralPath $commonModuleDir -Filter '*.ps1' -File | Sort-Object Name | ForEach-Object { $_.FullName })
    }
    $allCandidates = @($target) + @($commonCandidates | Select-Object -Unique)
    foreach ($candidate in $allCandidates) {
        try { $fnText = Get-FunctionText $candidate $name; break }
        catch { $lastError = $_.Exception.Message }
    }
    if ($null -eq $fnText) { throw "找不到函数 $name（已查 $target、$common 与 lib\common\*.ps1）；最后一次错误：$lastError" }
    . ([scriptblock]::Create($fnText))
}

# ---------------------------------------------------------------- 1. 取流入口
$sampleStreams = @(
    [pscustomobject]@{ index = 0; codec_type = 'audio'; codec_name = 'aac'; disposition = [pscustomobject]@{ attached_pic = 0 } },
    [pscustomobject]@{ index = 1; codec_type = 'video'; codec_name = 'hevc'; width = 1920; height = 1080; disposition = [pscustomobject]@{ attached_pic = 0 } },
    [pscustomobject]@{ index = 2; codec_type = 'video'; codec_name = 'png'; width = 200; height = 200; disposition = [pscustomobject]@{ attached_pic = 1 } }
)
$primaryAll = @(Get-PrimaryVideoStreams $sampleStreams)
Assert-That ($primaryAll.Count -eq 1) '取流 / 只认主视频' "返回 $($primaryAll.Count) 条"
Assert-That ($primaryAll.Count -eq 1 -and [string]$primaryAll[0].codec_name -eq 'hevc') '取流 / 跳过音轨与 attached_pic' "首条=$($primaryAll[0].codec_name)"

$twoPrimary = @($sampleStreams) + [pscustomobject]@{ index = 3; codec_type = 'video'; codec_name = 'hevc'; disposition = [pscustomobject]@{ attached_pic = 0 } }
Assert-That (@(Get-PrimaryVideoStreams $twoPrimary).Count -eq 2) '取流 / 多条主视频全部返回' "返回 $((@(Get-PrimaryVideoStreams $twoPrimary)).Count) 条"
Assert-That ([string](Get-PrimaryVideoStream $twoPrimary).codec_name -eq 'hevc' -and (Get-PrimaryVideoStream $twoPrimary).index -eq 1) '取流 / 第一条主视频' '顺序不对'

$cover = Get-CoverStream $sampleStreams
Assert-That ($null -ne $cover -and [string]$cover.codec_name -eq 'png' -and $cover.index -eq 2) '取流 / 找到 attached_pic' "cover=$($cover.codec_name)"
Assert-That ($null -eq (Get-CoverStream @($sampleStreams[0], $sampleStreams[1]))) '取流 / 无封面返回 null' '没有封面却返回了对象'
Assert-That ($null -eq (Get-PrimaryVideoStream @($sampleStreams[2]))) '取流 / 只有封面时没有主视频' '把封面当成了主视频'

# ---------------------------------------------------------------- 2. 目标尺寸：长边上限
function New-Geometry([int]$W, [int]$H, [double]$Sar = 1.0) {
    # 与 Get-DisplayGeometry 同形状的最小对象，纯函数测试不需要真探测。
    $aspect = ($W * $Sar) / $H
    [pscustomobject]@{
        Width = $W; Height = $H; Rotation = 0.0; Sar = $Sar; DisplaySar = $Sar
        DisplayWidth = [int][math]::Round($H * $aspect); DisplayHeight = $H; DisplayAspect = $aspect
    }
}
$size = Get-ThumbnailTargetSize (New-Geometry 1920 1080) 640
Assert-That ($size.Width -eq 640 -and $size.Height -eq 360) '尺寸 / 16:9 → 640x360' "$($size.Width)x$($size.Height)"
$size = Get-ThumbnailTargetSize (New-Geometry 1080 1920) 640
Assert-That ($size.Width -eq 360 -and $size.Height -eq 640) '尺寸 / 9:16 → 360x640（长边是高度）' "$($size.Width)x$($size.Height)"
$size = Get-ThumbnailTargetSize (New-Geometry 640 480) 640
Assert-That ($size.Width -eq 640 -and $size.Height -eq 480) '尺寸 / 4:3 → 640x480' "$($size.Width)x$($size.Height)"
$size = Get-ThumbnailTargetSize (New-Geometry 320 180) 640
Assert-That ($size.Width -eq 320 -and $size.Height -eq 180) '尺寸 / 小源不放大' "$($size.Width)x$($size.Height)"
$size = Get-ThumbnailTargetSize (New-Geometry 1440 1080 (4.0 / 3.0)) 640
Assert-That ($size.Width -eq 640 -and $size.Height -eq 360) '尺寸 / 变形像素按显示宽高比' "$($size.Width)x$($size.Height)"
$size = Get-ThumbnailTargetSize (New-Geometry 1441 1080) 641
Assert-That (($size.Width % 2 -eq 0) -and ($size.Height % 2 -eq 0)) '尺寸 / 边取偶数' "$($size.Width)x$($size.Height)"
Assert-That ((Get-EvenEdge 3) -eq 4 -and (Get-EvenEdge 0) -eq 2 -and (Get-EvenEdge 6) -eq 6) '尺寸 / Get-EvenEdge 边界' "3→$(Get-EvenEdge 3) 0→$(Get-EvenEdge 0)"

# ---------------------------------------------------------------- 3. 取帧位置
Assert-That ((Get-CoverSeekSeconds 1000 10) -eq 100.0) '取帧 / 10%' "$(Get-CoverSeekSeconds 1000 10)"
Assert-That ((Get-CoverSeekSeconds 1000 0) -eq 0.0) '取帧 / 0%' "$(Get-CoverSeekSeconds 1000 0)"
Assert-That ((Get-CoverSeekSeconds 1000 95) -eq 950.0) '取帧 / 95%' "$(Get-CoverSeekSeconds 1000 95)"
Assert-That ((Get-CoverSeekSeconds 0 10) -eq 0.0) '取帧 / 时长未知时取首帧' "$(Get-CoverSeekSeconds 0 10)"
Assert-That ((Get-CoverSeekSeconds -5 10) -eq 0.0) '取帧 / 负时长不抛错' "$(Get-CoverSeekSeconds -5 10)"

# ---------------------------------------------------------------- 4. 封面参数指纹
$sigA = Get-ThumbnailParamSignature 'auto' 10 640 4
$sigB = Get-ThumbnailParamSignature 'auto' 10 640 4
Assert-That ($sigA -eq $sigB) '指纹 / 同参同串' "$sigA vs $sigB"
Assert-That ($sigA -ne (Get-ThumbnailParamSignature 'auto' 10 640 6)) '指纹 / 质量变化' $sigA
Assert-That ((Get-ThumbnailParamSignature 'source' 10 640 4) -eq (Get-ThumbnailParamSignature 'source' 25 640 4)) '指纹 / source 忽略取帧位置' '改百分比不该产生新指纹'
Assert-That ((Get-ThumbnailParamSignature 'frame' 10 640 4) -ne (Get-ThumbnailParamSignature 'frame' 25 640 4)) '指纹 / frame 认取帧位置' '改百分比必须产生新指纹'
Assert-That ((Get-ThumbnailParamSignature 'none' 10 640 4) -eq 'none' -and (Get-ThumbnailParamSignature 'none' 90 1920 31) -eq 'none') '指纹 / none 忽略全部参数' 'none 不应产生指纹差异'
Assert-That ((Test-CoverHdrSource ([pscustomobject]@{ color_transfer = 'smpte2084' })) -and -not (Test-CoverHdrSource ([pscustomobject]@{ color_transfer = 'bt709' }))) '指纹 / HDR 识别' 'PQ 没被识别为 HDR'

# ---------------------------------------------------------------- 5. 合成样本
$work = Join-Path ([IO.Path]::GetTempPath()) ("thumb-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $work | Out-Null

function Invoke-Ffmpeg([string[]]$Arguments) {
    $run = Invoke-LoggedNative $script:FFmpeg $Arguments "" -TimeoutSeconds 120
    if ($run.TimedOut -or $run.ExitCode -ne 0) { throw ("ffmpeg 失败（exit={0}）：{1}" -f $run.ExitCode, $run.Error) }
}

try {
    $landscape = Join-Path $work 'landscape.mp4'
    $portrait = Join-Path $work 'portrait.mp4'
    $coverPng = Join-Path $work 'cover.png'
    $coverJpgBig = Join-Path $work 'cover-big.jpg'
    $coverJpgSmall = Join-Path $work 'cover-small.jpg'
    Invoke-Ffmpeg @('-hide_banner','-nostdin','-y','-v','error','-f','lavfi','-i','testsrc=s=320x180:d=2:r=25','-f','lavfi','-i','sine=d=2','-map','0:v','-map','1:a','-c:v','libx264','-pix_fmt','yuv420p','-c:a','aac',$landscape)
    Invoke-Ffmpeg @('-hide_banner','-nostdin','-y','-v','error','-f','lavfi','-i','testsrc=s=180x320:d=2:r=25','-c:v','libx264','-pix_fmt','yuv420p',$portrait)
    Invoke-Ffmpeg @('-hide_banner','-nostdin','-y','-v','error','-f','lavfi','-i','color=c=red:s=200x200','-frames:v','1',$coverPng)
    Invoke-Ffmpeg @('-hide_banner','-nostdin','-y','-v','error','-f','lavfi','-i','color=c=blue:s=1280x720','-frames:v','1','-q:v','4',$coverJpgBig)
    Invoke-Ffmpeg @('-hide_banner','-nostdin','-y','-v','error','-f','lavfi','-i','color=c=green:s=320x180','-frames:v','1','-q:v','4',$coverJpgSmall)

    # 音轨在前、主视频在后、封面最后：正是全局索引与视频序号会分叉的流表。
    function New-WithCover([string]$VideoPath, [string]$CoverPath, [string]$OutPath) {
        Invoke-Ffmpeg @('-hide_banner','-nostdin','-y','-v','error','-i',$VideoPath,'-i',$CoverPath,'-map','0:a?','-map','0:v:0','-map','1:v:0','-c','copy','-disposition:v:1','attached_pic',$OutPath)
    }
    $withPngCover = Join-Path $work 'with-png-cover.mp4'
    $withBigJpg = Join-Path $work 'with-big-cover.mp4'
    $withSmallJpg = Join-Path $work 'with-small-cover.mp4'
    New-WithCover $landscape $coverPng $withPngCover
    New-WithCover $landscape $coverJpgBig $withBigJpg
    New-WithCover $landscape $coverJpgSmall $withSmallJpg

    # 5.1 源封面是 PNG：-c copy 只会搬 png 码流，出口必须被规范化成 mjpeg
    $streams = @(Get-ObjectField (Get-Probe $withPngCover) 'streams' @())
    $outCover = Join-Path $work 'from-png.jpg'
    $exported = Export-SourceCover $withPngCover (Get-CoverStream $streams) $outCover 640 4 ""
    Assert-That ($null -ne $exported -and $exported.Normalized) '源封面 / PNG 走重编码' "exported=$($null -ne $exported)"
    $checked = Test-ThumbnailImage $outCover 640 "" 0.0 $false
    Assert-That ($checked.Ok -and $checked.Codec -eq 'mjpeg') '源封面 / PNG 出口是 mjpeg' "Ok=$($checked.Ok) codec=$($checked.Codec) reason=$($checked.Reason)"

    # 5.2 源封面超长边：必须缩小到 640 长边以内
    $streams = @(Get-ObjectField (Get-Probe $withBigJpg) 'streams' @())
    $outCover = Join-Path $work 'from-big.jpg'
    $exported = Export-SourceCover $withBigJpg (Get-CoverStream $streams) $outCover 640 4 ""
    Assert-That ($null -ne $exported -and $exported.Normalized) '源封面 / 超限不直通' "normalized=$($exported.Normalized)"
    $checked = Test-ThumbnailImage $outCover 640 "" 0.0 $false
    Assert-That ($checked.Ok -and $checked.Width -le 642 -and $checked.Height -le 362) '源封面 / 超限缩到 640x360' "$($checked.Width)x$($checked.Height)"

    # 5.3 源封面已经是合规 mjpeg：直通，不重编
    $streams = @(Get-ObjectField (Get-Probe $withSmallJpg) 'streams' @())
    $outCover = Join-Path $work 'from-small.jpg'
    $exported = Export-SourceCover $withSmallJpg (Get-CoverStream $streams) $outCover 640 4 ""
    Assert-That ($null -ne $exported -and -not $exported.Normalized) '源封面 / 合规 JPEG 直通' "normalized=$($exported.Normalized)"
    $checked = Test-ThumbnailImage $outCover 640 "" 0.0 $false
    Assert-That ($checked.Ok -and $checked.Width -eq 320 -and $checked.Height -eq 180) '源封面 / 直通不改尺寸' "$($checked.Width)x$($checked.Height)"

    # 6. 取帧：横屏 / 竖屏
    $streams = @(Get-ObjectField (Get-Probe $landscape) 'streams' @())
    $outCover = Join-Path $work 'frame-landscape.jpg'
    $frame = New-ThumbnailImage $landscape 2.0 10 $outCover 640 4 (Get-PrimaryVideoStream $streams) 0 ""
    Assert-That ($null -ne $frame) '取帧 / 横屏出图' "frame=$($null -ne $frame)"
    $checked = Test-ThumbnailImage $outCover 640 "" (16.0 / 9.0) $true
    Assert-That ($checked.Ok -and $checked.Width -eq 320 -and $checked.Height -eq 180) '取帧 / 不放大且宽高比正确' "Ok=$($checked.Ok) $($checked.Width)x$($checked.Height) reason=$($checked.Reason)"

    $streams = @(Get-ObjectField (Get-Probe $portrait) 'streams' @())
    $outCover = Join-Path $work 'frame-portrait.jpg'
    $frame = New-ThumbnailImage $portrait 2.0 10 $outCover 640 4 (Get-PrimaryVideoStream $streams) 0 ""
    $checked = Test-ThumbnailImage $outCover 640 "" (9.0 / 16.0) $true
    Assert-That ($null -ne $frame -and $checked.Ok -and $checked.Height -gt $checked.Width) '取帧 / 竖屏保持竖版' "Ok=$($checked.Ok) $($checked.Width)x$($checked.Height)"

    # 7. 断言本身要能抓到坏图：截断文件不得判 Ok
    $broken = Join-Path $work 'broken.jpg'
    [IO.File]::WriteAllBytes($broken, [byte[]](0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46))
    $checked = Test-ThumbnailImage $broken 640 "" 0.0 $false
    Assert-That (-not $checked.Ok) '校验 / 截断图片判失败' "Reason=$($checked.Reason)"
    Assert-That (-not (Test-ThumbnailImage (Join-Path $work 'missing.jpg') 640 "" 0.0 $false).Ok) '校验 / 缺失文件判失败' 'missing 没被判失败'

    # 8. 宽高比只对 frame 来源强制：方图封面不该因为与视频画幅不同而失败
    $square = Join-Path $work 'square.jpg'
    Invoke-Ffmpeg @('-hide_banner','-nostdin','-y','-v','error','-f','lavfi','-i','color=c=yellow:s=400x400','-frames:v','1',$square)
    Assert-That ((Test-ThumbnailImage $square 640 "" (16.0 / 9.0) $false).Ok) '校验 / 方图不比对画幅' 'source 模式被画幅检查误杀'
    Assert-That (-not (Test-ThumbnailImage $square 640 "" (16.0 / 9.0) $true).Ok) '校验 / frame 模式仍比对画幅' 'frame 模式放过了明显不同的宽高比'

    # ---------------------------------------------------------------- 9. 双流端到端
    # 前面都是函数级断言：argv 拼错了、-map 顺序错了、-c:v 没限域，它们照样全绿。
    # 这里真的跑一次引擎，用 ffprobe 数流：封面必须是"第二条 video 流 + attached_pic=mjpeg"，
    # 主视频仍是唯一的非封面流；-Thumbnail none 必须回到单流。
    $engine = Join-Path $repo 'Compress-Video.ps1'
    $pwshExe = (Get-Process -Id $PID).Path
    $e2eIn = Join-Path $work 'e2e-in'
    New-Item -ItemType Directory -Path $e2eIn | Out-Null
    Copy-Item -LiteralPath $landscape -Destination (Join-Path $e2eIn 'clip.mp4')
    $e2eOut = Join-Path $work 'e2e-out'
    & $pwshExe -NoProfile -File $engine -InputPath $e2eIn -OutputPath $e2eOut -Encoder x265 -Preset ultrafast -CRF 34 -MinGainPercent 0 -EstimateSampleSeconds 0 -Thumbnail frame -NoProgress 2>&1 | Out-Null
    $engineExit = $LASTEXITCODE
    $e2eFile = Join-Path $e2eOut 'clip.hevc.mp4'
    Assert-That ($engineExit -eq 0 -and (Test-Path -LiteralPath $e2eFile)) '端到端 / 带封面编码成功' "exit=$engineExit"
    if (Test-Path -LiteralPath $e2eFile) {
        $e2eStreams = @(Get-ObjectField (Get-Probe $e2eFile) 'streams' @())
        $e2eVideos = @($e2eStreams | Where-Object { [string](Get-ObjectField $_ 'codec_type' '') -eq 'video' })
        $e2eCovers = @($e2eVideos | Where-Object { [int](Get-ObjectField (Get-ObjectField $_ 'disposition') 'attached_pic' 0) -eq 1 })
        $e2ePrimary = @($e2eVideos | Where-Object { [int](Get-ObjectField (Get-ObjectField $_ 'disposition') 'attached_pic' 0) -ne 1 })
        Assert-That ($e2eVideos.Count -eq 2 -and $e2ePrimary.Count -eq 1) '端到端 / 恰两条视频流（1 主 + 1 封面）' "video=$($e2eVideos.Count) primary=$($e2ePrimary.Count)"
        Assert-That ($e2eCovers.Count -eq 1 -and [string](Get-ObjectField $e2eCovers[0] 'codec_name' '') -eq 'mjpeg') '端到端 / 封面是 mjpeg attached_pic' "covers=$($e2eCovers.Count) codec=$([string](Get-ObjectField $e2eCovers[0] 'codec_name' ''))"
        if ($e2eCovers.Count -eq 1) {
            $coverLong = [math]::Max([int](Get-ObjectField $e2eCovers[0] 'width' 0), [int](Get-ObjectField $e2eCovers[0] 'height' 0))
            Assert-That ($coverLong -ge 160 -and $coverLong -le 642) '端到端 / 封面长边受控' "long=$coverLong"
        }
        Assert-That ([string](Get-ObjectField $e2ePrimary[0] 'codec_name' '') -eq 'hevc') '端到端 / 主视频没被封面顶掉' "primary=$([string](Get-ObjectField $e2ePrimary[0] 'codec_name' ''))"
    }

    $noneOut = Join-Path $work 'e2e-none'
    & $pwshExe -NoProfile -File $engine -InputPath $e2eIn -OutputPath $noneOut -Encoder x265 -Preset ultrafast -CRF 34 -MinGainPercent 0 -EstimateSampleSeconds 0 -Thumbnail none -NoProgress 2>&1 | Out-Null
    $noneFile = Join-Path $noneOut 'clip.hevc.mp4'
    Assert-That ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $noneFile)) '端到端 / none 模式编码成功' "exit=$LASTEXITCODE"
    if (Test-Path -LiteralPath $noneFile) {
        $noneStreams = @(Get-ObjectField (Get-Probe $noneFile) 'streams' @())
        $noneCovers = @($noneStreams | Where-Object { [string](Get-ObjectField $_ 'codec_type' '') -eq 'video' -and [int](Get-ObjectField (Get-ObjectField $_ 'disposition') 'attached_pic' 0) -eq 1 })
        Assert-That ($noneCovers.Count -eq 0) '端到端 / none 不写封面流' "covers=$($noneCovers.Count)"
    }

    # ---------------------------------------------------------------- 10. 偏大封面
    # "封面 60 KB~512 KB"走的是"偏大但可用"分支：这里曾给只读结果对象补 source 属性，
    # StrictMode 下直接抛异常，整条编码 FAILED。函数级断言永远碰不到，只能真跑引擎。
    $bigCover = Join-Path $work 'big-cover.jpg'
    Invoke-Ffmpeg @('-hide_banner','-nostdin','-y','-v','error','-f','lavfi','-i','testsrc2=size=1920x1080:rate=1','-frames:v','1','-q:v','1',$bigCover)
    $bigBytes = (Get-Item -LiteralPath $bigCover).Length
    Assert-That ($bigBytes -gt $script:ThumbnailTargetBytes -and $bigBytes -le $script:ThumbnailHardMaxBytes) '偏大封面 / 样本落在 60KB~512KB' ("{0:N0} KB" -f ($bigBytes / 1KB))

    $bigIn = Join-Path $work 'big-in'
    New-Item -ItemType Directory -Path $bigIn | Out-Null
    $bigSource = Join-Path $bigIn 'with-big-cover.mp4'
    Invoke-Ffmpeg @('-hide_banner','-nostdin','-y','-v','error','-i',$landscape,'-i',$bigCover,'-map','0:v','-map','1:v','-c','copy','-disposition:v:1','attached_pic',$bigSource)
    $bigOut = Join-Path $work 'big-out'
    & $pwshExe -NoProfile -File $engine -InputPath $bigIn -OutputPath $bigOut -Encoder x265 -Preset ultrafast -CRF 34 -MinGainPercent 0 -EstimateSampleSeconds 0 -Thumbnail source -ThumbnailMaxEdge 1920 -NoProgress 2>&1 | Out-Null
    $bigFile = Join-Path $bigOut 'with-big-cover.hevc.mp4'
    Assert-That ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $bigFile)) '偏大封面 / 文件仍成功' "exit=$LASTEXITCODE"
    if (Test-Path -LiteralPath $bigFile) {
        $bigStreams = @(Get-ObjectField (Get-Probe $bigFile) 'streams' @())
        $bigCovers = @($bigStreams | Where-Object { [int](Get-ObjectField (Get-ObjectField $_ 'disposition') 'attached_pic' 0) -eq 1 })
        Assert-That ($bigCovers.Count -eq 1) '偏大封面 / 封面没有丢' "covers=$($bigCovers.Count)"
    }

    # ---------------------------------------------------------------- 11. 发布出口（复审 D-115 遗留）
    # `File.Replace` 只在 NTFS/ReFS 上可用，exFAT/FAT32 移动硬盘与部分 SMB 共享直接抛
    # ERROR_NOT_SUPPORTED——"给移动硬盘上的片子补封面"正是本脚本的常见用法，以前必然失败。
    # 现在两个发布点都走 Publish-LocalFile；这里钉它的四种终态（真文件、真移动，不 mock）。
    $thumbScript = Join-Path $repo 'Add-VideoThumbnail.ps1'
    $thumbText = Get-Content -LiteralPath $thumbScript -Raw
    Assert-That (([regex]::Matches($thumbText, '\[IO\.File\]::Replace\(').Count -eq 2) -and ([regex]::Matches($thumbText, 'Publish-LocalFile -Source').Count -eq 2)) `
        '发布出口 / 两处发布都走 Publish-LocalFile' ("Replace 调用 {0} 处（应只剩 Publish-LocalFile 与 Restore-FromBackup 内部各一处）、Publish-LocalFile 调用 {1} 处" -f ([regex]::Matches($thumbText, '\[IO\.File\]::Replace\(').Count), ([regex]::Matches($thumbText, 'Publish-LocalFile -Source').Count))
    . ([scriptblock]::Create((Get-FunctionText $thumbScript 'Publish-LocalFile')))
    $pubDir = Join-Path $work 'publish'
    New-Item -ItemType Directory -Path $pubDir | Out-Null
    $pubNew = Join-Path $pubDir 'new.bin'
    [IO.File]::WriteAllText($pubNew, 'NEW')
    $pubTarget = Join-Path $pubDir 'target.bin'
    Publish-LocalFile -Source $pubNew -Target $pubTarget -BackupForReplace $null
    Assert-That ((-not (Test-Path -LiteralPath $pubNew)) -and ([IO.File]::ReadAllText($pubTarget) -eq 'NEW')) '发布出口 / 目标不存在时直接移动' ("new存在=$(Test-Path -LiteralPath $pubNew) 内容=$(if (Test-Path -LiteralPath $pubTarget) { [IO.File]::ReadAllText($pubTarget) } else { '缺失' })")
    $pubBackup = Join-Path $pubDir 'target.bak'
    [IO.File]::WriteAllText($pubNew, 'NEWER')
    Publish-LocalFile -Source $pubNew -Target $pubTarget -BackupForReplace $pubBackup
    Assert-That (([IO.File]::ReadAllText($pubTarget) -eq 'NEWER') -and ([IO.File]::ReadAllText($pubBackup) -eq 'NEW')) '发布出口 / 覆盖时原件落到备份名（回滚与 -KeepBackup 都靠它）' ("target=$(if (Test-Path -LiteralPath $pubTarget) { [IO.File]::ReadAllText($pubTarget) } else { '缺失' }) backup=$(if (Test-Path -LiteralPath $pubBackup) { [IO.File]::ReadAllText($pubBackup) } else { '缺失' })")
    $pubNull = Join-Path $pubDir 'nullbak.bin'
    [IO.File]::WriteAllText($pubNull, 'NULLBAK-TMP')
    [IO.File]::WriteAllText($pubNew, 'NULLBAK')
    Publish-LocalFile -Source $pubNew -Target $pubNull -BackupForReplace $null
    Assert-That (([IO.File]::ReadAllText($pubNull) -eq 'NULLBAK') -and (@(Get-ChildItem -LiteralPath $pubDir -Filter '*.publish-bak-*').Count -eq 0)) '发布出口 / 不传备份名时不残留 .publish-bak-' ("publish-bak 残留 $(@(Get-ChildItem -LiteralPath $pubDir -Filter '*.publish-bak-*').Count) 个")
    $pubMissing = Join-Path $pubDir 'missing.bin'
    $pubThrew = $false
    try { Publish-LocalFile -Source $pubMissing -Target $pubTarget -BackupForReplace $null } catch { $pubThrew = $true }
    Assert-That ($pubThrew -and [IO.File]::ReadAllText($pubTarget) -eq 'NEWER') '发布出口 / 源缺失时抛错且目标不动' ("threw=$pubThrew target=$(if (Test-Path -LiteralPath $pubTarget) { [IO.File]::ReadAllText($pubTarget) } else { '缺失' })")

    # 可直通的 JPEG 也可能超过 512 KB 硬上限：必须改走重编，而不是三档都复制同一张
    $hugeCover = Join-Path $work 'huge-cover.jpg'
    Invoke-Ffmpeg @('-hide_banner','-nostdin','-y','-v','error','-f','lavfi','-i','nullsrc=s=1920x1080,geq=random(1)*255:128:128','-frames:v','1','-q:v','1',$hugeCover)
    $hugeBytes = (Get-Item -LiteralPath $hugeCover).Length
    Assert-That ($hugeBytes -gt $script:ThumbnailHardMaxBytes) '超硬上限 / 样本确实超过 512KB' ("{0:N0} KB" -f ($hugeBytes / 1KB))
    $hugeSource = Join-Path $work 'with-huge-cover.mp4'
    Invoke-Ffmpeg @('-hide_banner','-nostdin','-y','-v','error','-i',$landscape,'-i',$hugeCover,'-map','0:v','-map','1:v','-c','copy','-disposition:v:1','attached_pic',$hugeSource)
    $hugeStream = Get-CoverStream @(Get-ObjectField (Get-Probe $hugeSource) 'streams' @())
    $hugeOutJpg = Join-Path $work 'huge-normalized.jpg'
    $hugeExported = Export-SourceCover -Path $hugeSource -CoverStream $hugeStream -OutJpg $hugeOutJpg -MaxEdge 1920 -Quality 4 -LogPath ''
    Assert-That ($null -ne $hugeExported -and $hugeExported.Normalized) '超硬上限 / 改走重编而不是直通' ("normalized=$(if ($null -ne $hugeExported) { $hugeExported.Normalized } else { 'null' })")
    Assert-That ($null -ne $hugeExported -and $hugeExported.Bytes -lt $hugeBytes) '超硬上限 / 重编后确实变小（体积由调用方三档阶梯兜底）' ("{0:N0} KB -> {1:N0} KB" -f ($hugeBytes / 1KB), $(if ($null -ne $hugeExported) { $hugeExported.Bytes / 1KB } else { 0 }))
}
finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

# ---------------------------------------------------------------- 汇总
Write-Host ""
if ($failures.Count -eq 0) {
    Write-Host ("全部通过：{0} 项" -f $passed) -ForegroundColor Green
    exit 0
}
foreach ($failure in $failures) { Write-Host ("FAILED  {0}" -f $failure) -ForegroundColor Red }
Write-Host ("通过 {0} 项，失败 {1} 项" -f $passed, $failures.Count) -ForegroundColor Red
exit 1
