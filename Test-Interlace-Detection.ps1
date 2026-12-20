#Requires -Version 7.0
# TEST-COUNT: 24
# 隔行探测测试：一部分是纯函数的判定阈值，一部分是真的用 FFmpeg 的 idet 跑出来的计数要能被
# Get-InterlaceReading 正确解析。前者防"阈值随手改"，后者防"idet 输出格式变了却没人发现"。
# 需要 FFmpeg；不需要 GPU、不需要 libvips。
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$compress = Join-Path $PSScriptRoot "Compress-Video.ps1"
if (-not (Test-Path -LiteralPath $compress -PathType Leaf)) { throw "找不到主程序：$compress" }
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$ffprobe = (Get-Command ffprobe -ErrorAction Stop).Source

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

$script:FFmpeg = $ffmpeg
$ProbeTimeoutSeconds = 60
function Write-SwallowedException([string]$Context, [string]$Message) { }
# 真实的进程封装：测试里用一份最小实现，行为对齐 Invoke-LoggedNative 的返回值形状。
function Invoke-LoggedNative {
    param([string]$FilePath, [string[]]$Arguments, [string]$LogPath, [int]$TimeoutSeconds = 0)
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $FilePath
    foreach ($a in $Arguments) { [void]$psi.ArgumentList.Add([string]$a) }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::new()
    $p.StartInfo = $psi
    [void]$p.Start()
    $out = $p.StandardOutput.ReadToEnd()
    $err = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    $code = $p.ExitCode
    $p.Dispose()
    return [pscustomobject]@{ ExitCode = $code; Output = $out; Error = $err; TimedOut = $false }
}
. ([scriptblock]::Create((Get-FunctionText $compress "Get-InterlaceVerdict")))
. ([scriptblock]::Create((Get-FunctionText $compress "Get-InterlaceProbeOffsets")))
. ([scriptblock]::Create((Get-FunctionText $compress "Get-InterlaceReading")))

$passed = 0
$failures = New-Object System.Collections.Generic.List[string]
function Assert-That([bool]$Condition, [string]$Message) {
    if ($Condition) { $script:passed++ } else { $script:failures.Add($Message) }
}

# --- 判定阈值 ---
$clearTff = Get-InterlaceVerdict -Tff 300 -Bff 0 -Progressive 10 -Undetermined 5
Assert-That ($clearTff.Interlaced -and $clearTff.FieldOrder -eq "tt") "TFF 占绝对多数应判 tt，实际 $($clearTff.FieldOrder)/$($clearTff.Interlaced)"
$clearBff = Get-InterlaceVerdict -Tff 0 -Bff 200 -Progressive 5 -Undetermined 0
Assert-That ($clearBff.Interlaced -and $clearBff.FieldOrder -eq "bb") "BFF 占绝对多数应判 bb，实际 $($clearBff.FieldOrder)"
$mixed = Get-InterlaceVerdict -Tff 100 -Bff 100 -Progressive 50 -Undetermined 0
Assert-That ($mixed.Interlaced -and $mixed.FieldOrder -eq "tb") "TFF/BFF 接近应判混合 tb（bwdif parity=auto 能处理），实际 $($mixed.FieldOrder)"
$progressive = Get-InterlaceVerdict -Tff 2 -Bff 1 -Progressive 500 -Undetermined 10
Assert-That (-not $progressive.Interlaced) "少量疑似帧不应触发 bwdif，实际 ratio=$($progressive.Ratio)"
# 片尾滚动字幕、移动台标会被 idet 记成少量"隔行帧"，19% 必须仍然算逐行。
$justUnder = Get-InterlaceVerdict -Tff 19 -Bff 0 -Progressive 81 -Undetermined 0
Assert-That (-not $justUnder.Interlaced) "隔行帧 19% 应判逐行（阈值 20%），实际 $($justUnder.Ratio)"
$justOver = Get-InterlaceVerdict -Tff 21 -Bff 0 -Progressive 79 -Undetermined 0
Assert-That ($justOver.Interlaced) "隔行帧 21% 应判隔行，实际 $($justOver.Ratio)"
$noEvidence = Get-InterlaceVerdict -Tff 1 -Bff 0 -Progressive 3 -Undetermined 0
Assert-That (-not $noEvidence.Interlaced -and $noEvidence.Verdict -eq "insufficient") "不足 20 帧证据应判 insufficient，实际 $($noEvidence.Verdict)"

# --- 取样位置 ---
$offsets = Get-InterlaceProbeOffsets -DurationSeconds 600 -WindowSeconds 2
Assert-That (@($offsets).Count -eq 3) "600 秒应取 3 个位置，实际 $($offsets.Count)"
Assert-That (($offsets | Sort-Object) -join "," -eq ($offsets -join ",")) "取样位置应递增"
foreach ($offset in $offsets) { Assert-That (($offset -ge 0) -and ($offset + 2 -le 600.001)) "取样窗口越界：offset=$offset" }
$shortOffsets = Get-InterlaceProbeOffsets -DurationSeconds 1 -WindowSeconds 2
Assert-That (($shortOffsets | Measure-Object).Count -eq 3) "短片也应给 3 个位置（窗口被夹到片长）"
foreach ($offset in $shortOffsets) { Assert-That ($offset -eq 0) "1 秒片的窗口只能落在 0，实际 $offset" }
Assert-That (@(Get-InterlaceProbeOffsets -DurationSeconds 0 -WindowSeconds 2).Count -eq 0) "时长 0 应返回空"
Assert-That (@(Get-InterlaceProbeOffsets -DurationSeconds 600 -WindowSeconds 0).Count -eq 0) "窗口 0 应返回空"

# --- 真实 idet 解析 ---
$work = Join-Path ([System.IO.Path]::GetTempPath()) ("ffmpeg-batch-interlace-probe-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))
New-Item -ItemType Directory -Path $work -Force | Out-Null
try {
    $interlacedSource = Join-Path $work "interlaced.mp4"
    $progressiveSource = Join-Path $work "progressive.mp4"
    & $ffmpeg -hide_banner -loglevel error -y -f lavfi -i "testsrc2=size=320x240:rate=25:duration=4" -vf "tinterlace=interleave_top" -c:v libx264 -preset ultrafast -flags "+ildct+ilme" -pix_fmt yuv420p $interlacedSource 2>&1 | Out-Null
    # 逐行样片用 gradients：testsrc2 的成片水平色条会让 idet 把平滑区域误读成重复场（实测 TFF=41），
    # 而 gradients 是连续斜向渐变，实测 Progressive=50，适合当"确定逐行"的对照。
    & $ffmpeg -hide_banner -loglevel error -y -f lavfi -i "gradients=s=320x240:r=25:d=4:c0=#204080:c1=#c0a060:n=4:speed=0.02" -t 4 -c:v libx264 -preset ultrafast -crf 18 -pix_fmt yuv420p $progressiveSource 2>&1 | Out-Null

    $log = Join-Path $work "idet.log"
    $interlacedReading = Get-InterlaceReading -Path $interlacedSource -OffsetSeconds 0 -WindowSeconds 2 -LogPath $log
    Assert-That ($null -ne $interlacedReading) "合成隔行样片应能解析出 idet 读数"
    if ($null -ne $interlacedReading) {
        $interlacedVerdict = Get-InterlaceVerdict -Tff $interlacedReading.Tff -Bff $interlacedReading.Bff -Progressive $interlacedReading.Progressive -Undetermined $interlacedReading.Undetermined
        Assert-That ($interlacedVerdict.Interlaced) "合成隔行样片应判为隔行（TFF=$($interlacedReading.Tff) BFF=$($interlacedReading.Bff) 逐行=$($interlacedReading.Progressive)）"
        $sum = $interlacedReading.Tff + $interlacedReading.Bff + $interlacedReading.Progressive + $interlacedReading.Undetermined
        Assert-That ($sum -gt 20) "2 秒 25fps 应有约 50 帧被判读，实际合计 $sum"
    }
    $progressiveReading = Get-InterlaceReading -Path $progressiveSource -OffsetSeconds 0 -WindowSeconds 2 -LogPath $log
    Assert-That ($null -ne $progressiveReading) "合成逐行样片应能解析出 idet 读数"
    if ($null -ne $progressiveReading) {
        $progressiveVerdict = Get-InterlaceVerdict -Tff $progressiveReading.Tff -Bff $progressiveReading.Bff -Progressive $progressiveReading.Progressive -Undetermined $progressiveReading.Undetermined
        Assert-That (-not $progressiveVerdict.Interlaced) "合成逐行样片不应判为隔行（逐行=$($progressiveReading.Progressive) TFF=$($progressiveReading.Tff) BFF=$($progressiveReading.Bff)）"
    }
    # 读取不存在的文件必须安静失败，由调用方退回"按逐行处理"，不能把整个文件判失败。
    $missing = Get-InterlaceReading -Path (Join-Path $work "nope.mp4") -OffsetSeconds 0 -WindowSeconds 2 -LogPath $log
    Assert-That ($null -eq $missing) "读不到源时应返回 null 而不是抛异常"
} finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

if ($failures.Count -gt 0) { throw ("断言失败：`n - " + ($failures -join "`n - ")) }
Write-Host "隔行探测测试通过：阈值边界（19% 逐行 / 21% 隔行）、三点取样不越界、真实 idet 计数可解析、读不到源时安静失败。（$passed 项断言）" -ForegroundColor Green

