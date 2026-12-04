#Requires -Version 7.0

<#
.SYNOPSIS
    按矩阵跑 Benchmark-Profile.ps1，合并成一张可比较的表（FPS / 体积 / VMAF）。

.DESCRIPTION
    Benchmark-Profile.ps1 一次只测一组参数，而"pools 8/10/12、frame-threads 1/2/3 到底哪个好"
    本来就是一个矩阵问题；手工换参数跑十几遍，中途任何一个参数忘了改，结论就不可信。本脚本
    只做三件事：枚举矩阵、逐组调用基准脚本（每组独立子进程、独立输出目录）、把 CSV 合并并按
    组取中位数。

    为什么不直接在 Benchmark-Profile.ps1 里加循环：那个脚本的 finally 里管着挂起看门狗与进程树
    回收，把主循环改成嵌套循环，失败路径会变成"哪一组失败就整套退出"。子进程隔离让一组崩了
    其余继续，也让 -FFmpegDirectory 能换成另一份 FFmpeg 做版本对比。

    质量指标是可选项：-Vmaf 会给每组输出算一次 VMAF。参考片段与编码片段用同一个 -ss/-t 取，
    FFmpeg 的输入定位落在关键帧上，两边起点一致，但严格来说只是近似对齐——用于相对比较，
    不要当成绝对质量分。

    测序：轮次在外、组合在内（A B C，A B C），不是 A A、B B。矩阵一跑几十分钟，机器越跑越热，
    每个组合每轮各测一次，热漂移平均分摊；配合 -CooldownSeconds 在两次之间留空档。汇总同时给
    最小/最大 FPS 与相对基线的速度、体积差：自身离散度超过 5% 的组合说明测到的是温度和后台
    负载，不是参数，脚本会直接点出来。

.PARAMETER Pools
    x265 的 pools 取值列表（对 AMF 无意义，会被忽略）。

.PARAMETER FrameThreads
    x265 的 frame-threads 取值列表。frame-threads 会改变 x265 的码率控制依赖，同一 CRF 下体积
    可能差几个百分点，所以汇总里同时给体积与 SizeVsBasePct，别只看速度。

.PARAMETER AmfTiers
    AMF 档位，写法 cqp / qvbr / qvbr+vbaq+pa / cqp+vbaq。只对 -Encoder amf-hevc 生效。

.PARAMETER Repeat
    每组重复轮数，取中位数；方差大的机器至少 3 轮。

.PARAMETER FFmpegDirectory
    用另一份 FFmpeg 跑（例如新发布的正式版与当前 master 对比）。只影响子进程的 PATH。

.EXAMPLE
    .\Invoke-Benchmark-Sweep.ps1 -InputFile D:\samples\live-4k.mkv -Profile live `
        -Pools 8,10,12,16 -FrameThreads 1,2,3 -SampleSeconds 120 -Repeat 3

.EXAMPLE
    .\Invoke-Benchmark-Sweep.ps1 -InputFile D:\samples\live-1080p.mp4 -Encoder amf-hevc `
        -AmfTiers cqp,qvbr,qvbr+vbaq+pa -SampleSeconds 60 -Vmaf
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)][string]$InputFile,
    [ValidateSet("live","movie","mmd","all")][string]$Profile = "live",
    [ValidateSet("x265","amf-hevc")][string]$Encoder = "x265",
    [ValidateSet("ultrafast","superfast","veryfast","faster","fast","medium","slow","slower","veryslow")][string]$Preset = "slow",
    # Lists are strings and parsed here on purpose: `pwsh -File script.ps1 -Pools 8,10` hands the
    # whole "8,10" over as one string, and an [int[]] parameter then silently becomes 810.
    [string[]]$Pools = @("8","10","12"),
    [string[]]$FrameThreads = @("2"),
    [string[]]$AmfTiers = @("cqp"),
    [ValidateRange(1,86400)][int]$SampleSeconds = 60,
    [string]$Start = "00:05:00",
    [ValidateSet(0,720,1080,1440,2160)][int]$MaxHeight = 0,
    [ValidateRange(1,5)][int]$Repeat = 1,
    [string]$OutputDirectory = ".\benchmark-sweep",
    [ValidateRange(0,3600)][int]$CooldownSeconds = 0,
    [string]$FFmpegDirectory = "",
    [switch]$Vmaf,
    [switch]$KeepSamples
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$benchScript = Join-Path $here "Benchmark-Profile.ps1"
if (-not (Test-Path -LiteralPath $benchScript)) { throw "找不到基准脚本：$benchScript" }
if (-not (Test-Path -LiteralPath $InputFile -PathType Leaf)) { throw "样片不存在：$InputFile" }
$InputFile = (Resolve-Path -LiteralPath $InputFile).Path
[void][IO.Directory]::CreateDirectory($OutputDirectory)
$OutputDirectory = (Resolve-Path -LiteralPath $OutputDirectory).Path
$runId = (Get-Date -Format "yyyyMMdd-HHmmss")
$sweepLog = Join-Path $OutputDirectory "sweep-$runId.log"
$sweepCsv = Join-Path $OutputDirectory "sweep-$runId.csv"

function Write-SweepLog([string]$Message) {
    $line = "{0} {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Message
    Write-Host $line
    Add-Content -LiteralPath $sweepLog -Value $line -Encoding UTF8
}

function Get-Median([double[]]$Values) {
    # Median, not mean: one thermal-throttled run or one AV scan must not decide the default.
    $sorted = @($Values | Sort-Object)
    if ($sorted.Count -eq 0) { return 0 }
    $mid = [int][math]::Floor($sorted.Count / 2)
    if ($sorted.Count % 2 -eq 1) { return [double]$sorted[$mid] }
    return [double](($sorted[$mid - 1] + $sorted[$mid]) / 2)
}

# "qvbr+vbaq+pa" -> rate control + the two AMF feature switches.
function ConvertFrom-AmfTier([string]$Tier) {
    # pwsh -File hands `-AmfTiers cqp,qvbr` over with the quotes still attached ("cqp"), which silently
    # matched nothing and ran every tier as cqp — 318 FPS for all three tiers is what exposed it.
    $clean = $Tier.Trim().Trim('"').Trim("'")
    $parts = @($clean.ToLowerInvariant().Split("+") | ForEach-Object { $_.Trim().Trim('"').Trim("'") } | Where-Object { $_ })
    $rateControl = if ($parts -contains "qvbr") { "qvbr" } else { "cqp" }
    return [pscustomobject]@{
        Tier         = $clean
        RateControl  = $rateControl
        Vbaq         = ($parts -contains "vbaq")
        PreAnalysis  = ($parts -contains "pa") -or ($parts -contains "preanalysis")
    }
}

function Get-Vmaf([string]$Encoded, [string]$Reference, [int]$Seconds, [string]$Seek) {
    # Approximate alignment: the encoded sample already starts at the sample point, the reference is
    # cut to the same window. libvmaf requires identical dimensions, so a -MaxHeight run must scale the
    # reference down the same way first — comparing 720p output against a 1080p reference just errors.
    $probeJson = & (Get-Command ffprobe -ErrorAction Stop).Source -v error -select_streams v:0 -show_entries stream=width,height -of json $Encoded 2>$null
    if (-not $probeJson) { return -1 }
    $streamInfo = ($probeJson | ConvertFrom-Json).streams
    if ($null -eq $streamInfo -or $streamInfo.Count -eq 0) { return -1 }
    $refWidth = [int]$streamInfo[0].width
    $refHeight = [int]$streamInfo[0].height
    $filter = "[0:v]setpts=PTS-STARTPTS[a];[1:v]scale=${refWidth}:${refHeight}:flags=bicubic,setpts=PTS-STARTPTS[b];[a][b]libvmaf=model=version=vmaf_v0.6.1"
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = (Get-Command ffmpeg -ErrorAction Stop).Source
    foreach ($a in @("-hide_banner","-nostdin","-v","info","-i",$Encoded,
        "-ss",$Seek,"-t",[string]$Seconds,"-i",$Reference,
        "-lavfi",$filter,
        "-shortest","-f","null","NUL")) { [void]$psi.ArgumentList.Add([string]$a) }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $psi
    try {
        if (-not $process.Start()) { return -1 }
        $stderr = $process.StandardError.ReadToEndAsync()
        [void]$process.StandardOutput.ReadToEnd()
        if (-not $process.WaitForExit(600000)) { try { $process.Kill($true) } catch {}; return -1 }
        $text = $stderr.Result
        $match = [regex]::Match($text, 'VMAF score:\s*([0-9.]+)')
        if ($match.Success) { return [double]$match.Groups[1].Value }
        return -1
    } catch { return -1 } finally { $process.Dispose() }
}

$poolValues = @($Pools | ForEach-Object { $_ -split "," } | ForEach-Object { $_.Trim() } | Where-Object { $_ } | ForEach-Object { [int]$_ })
$threadValues = @($FrameThreads | ForEach-Object { $_ -split "," } | ForEach-Object { $_.Trim() } | Where-Object { $_ } | ForEach-Object { [int]$_ })
$tierValues = @($AmfTiers | ForEach-Object { $_ -split "," } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
if ($poolValues.Count -eq 0) { throw "-Pools 至少要有一个值" }
if ($threadValues.Count -eq 0) { throw "-FrameThreads 至少要有一个值" }
if ($tierValues.Count -eq 0) { throw "-AmfTiers 至少要有一个值" }

$combinations = New-Object System.Collections.Generic.List[object]
if ($Encoder -eq "x265") {
    foreach ($poolValue in $poolValues) {
        foreach ($threadValue in $threadValues) {
            $combinations.Add([pscustomobject]@{ Label="pools=$poolValue/ft=$threadValue"; Pools=[int]$poolValue; FrameThreads=[int]$threadValue; AmfTier=$null })
        }
    }
} else {
    foreach ($tier in $tierValues) {
        $parsedTier = ConvertFrom-AmfTier $tier
        $combinations.Add([pscustomobject]@{ Label="amf=$tier"; Pools=[int]$poolValues[0]; FrameThreads=[int]$threadValues[0]; AmfTier=$parsedTier })
    }
}

Write-SweepLog "矩阵开始 | 样片=$InputFile | Encoder=$Encoder | Preset=$Preset | Sample=${SampleSeconds}s | 组合=$($combinations.Count) | 每组重复=$Repeat | VMAF=$([bool]$Vmaf) | FFmpeg=$(if ($FFmpegDirectory) { $FFmpegDirectory } else { (Get-Command ffmpeg).Source })"

$allRows = New-Object System.Collections.Generic.List[object]
$originalPath = $env:PATH
try {
    if (-not [string]::IsNullOrWhiteSpace($FFmpegDirectory)) {
        # Child processes inherit PATH, so this only affects the benchmark runs (and their VMAF run).
        $env:PATH = "$FFmpegDirectory;$originalPath"
        Write-SweepLog "子进程 PATH 前置：$FFmpegDirectory"
    }
    $comboIndex = 0
    $totalRuns = $combinations.Count * $Repeat
    $runCounter = 0
    # Rounds outer, combinations inner: A B C, A B C — not A A, B B. A matrix pins every core for
    # tens of minutes, so the machine gets hotter as it goes; measuring each combination once per
    # round spreads that drift evenly instead of handing the last combination all of it.
    for ($round = 1; $round -le $Repeat; $round++) {
        $comboIndex = 0
        foreach ($combo in $combinations) {
            $comboIndex++
            $runCounter++
            # Cooldown sits at the top of the iteration, not the bottom, so a failed run does not
            # also skip the pause before the next one. Nothing follows the final run.
            if ($CooldownSeconds -gt 0 -and $runCounter -gt 1) {
                Write-SweepLog "  冷却 $CooldownSeconds 秒"
                Start-Sleep -Seconds $CooldownSeconds
            }
            $comboDir = Join-Path $OutputDirectory ("combo-{0:D2}-{1}-r{2}" -f $comboIndex, ($combo.Label -replace '[^A-Za-z0-9]+','-'), $round)
            [void][IO.Directory]::CreateDirectory($comboDir)
            $benchParams = @{
                InputFile = $InputFile
                Profile = $Profile
                Encoder = $Encoder
                Preset = $Preset
                SampleSeconds = $SampleSeconds
                Start = $Start
                OutputDirectory = $comboDir
                MaxHeight = $MaxHeight
                X265Pools = $combo.Pools
                X265FrameThreads = $combo.FrameThreads
                NoProgress = $true
            }
            if ($null -ne $combo.AmfTier) {
                $benchParams.AmfRateControl = $combo.AmfTier.RateControl
                if ($combo.AmfTier.Vbaq) { $benchParams.AmfVbaq = $true }
                if ($combo.AmfTier.PreAnalysis) { $benchParams.AmfPreAnalysis = $true }
            }
            # VMAF needs the encoded sample to still exist; the benchmark deletes it by default.
            if ($KeepSamples -or $Vmaf) { $benchParams.KeepSamples = $true }
            Write-SweepLog ("[{0}/{1}] {2} 第 {3}/{4} 轮" -f $comboIndex,$combinations.Count,$combo.Label,$round,$Repeat)
            try {
                & pwsh -NoProfile -File $benchScript @benchParams | Out-Host
            } catch {
                Write-SweepLog "  组合执行异常（$($combo.Label) 第 $round 轮）：$($_.Exception.Message)"
                continue
            }
            $report = Get-ChildItem -LiteralPath $comboDir -Filter "benchmark-report-*.csv" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1
            if ($null -eq $report) { Write-SweepLog "  未生成报告，跳过"; continue }
            foreach ($row in @(Import-Csv -LiteralPath $report.FullName)) {
                # The tier has to be visible in the row itself; a silently ignored -AmfRateControl turns
                # three "different" tiers into three identical cqp runs that look like a clean result.
                if ($null -ne $combo.AmfTier) {
                    $expectedRateControl = if ($combo.AmfTier.RateControl -eq "qvbr") { "QVBR" } else { "CQP" }
                    if ([string]$row.RateControl -ne $expectedRateControl) {
                        Write-SweepLog "  !! 档位未生效：期望 $expectedRateControl，实测 $($row.RateControl)（此行不可用于对比）"
                    }
                }
                $vmafScore = -1
                if ($Vmaf -and -not [string]::IsNullOrWhiteSpace([string]$row.File) -and (Test-Path -LiteralPath $row.File)) {
                    $vmafScore = Get-Vmaf -Encoded ([string]$row.File) -Reference $InputFile -Seconds $SampleSeconds -Seek $Start
                    Write-SweepLog ("  VMAF={0}" -f $(if ($vmafScore -ge 0) { "{0:N3}" -f $vmafScore } else { "不可用" }))
                    if (-not $KeepSamples) { Remove-Item -LiteralPath $row.File -Force -ErrorAction SilentlyContinue }
                }
                $allRows.Add([pscustomobject]@{
                    Combo        = $combo.Label
                    Round        = $round
                    Profile      = $row.Profile
                    Encoder      = $row.Encoder
                    RateControl  = $row.RateControl
                    AmfVbaq      = $row.AmfVbaq
                    AmfPreAnalysis = $row.AmfPreAnalysis
                    X265Pools    = $row.X265Pools
                    X265FrameThreads = $row.X265FrameThreads
                    DecoderThreads = $row.DecoderThreads
                    FilterThreads = $row.FilterThreads
                    EncodeFPS    = [double]$row.EncodeFPS
                    RealTimeFactor = [double]$row.RealTimeFactor
                    ProjectedMinutesPerSourceHour = [double]$row.ProjectedMinutesPerSourceHour
                    OutputMB     = [double]$row.OutputMB
                    OutputVideoBitrateMbps = [double]$row.OutputVideoBitrateMbps
                    CompressionRatio = [double]$row.CompressionRatio
                    VMAF         = $vmafScore
                    FFmpegLog    = $row.FFmpegLog
                })
            }
        }
    }
} finally {
    $env:PATH = $originalPath
}

if ($allRows.Count -eq 0) { Write-SweepLog "没有任何基准行产出；请检查上一行的错误。"; exit 1 }

$allRows | Export-Csv -LiteralPath $sweepCsv -NoTypeInformation -Encoding utf8BOM

# Aggregate: median per (Combo, Profile). Rate control is part of the label, so cqp/qvbr never merge.
# Min/Max are kept next to the median on purpose: if a combination's own spread exceeds ~5%, the
# number you are comparing is partly noise from temperature or a background task, and picking a
# default from it is picking a coin flip.
$aggregate = @(foreach ($group in ($allRows | Group-Object Combo,Profile)) {
    $first = $group.Group[0]
    $fps = [double[]]@($group.Group.EncodeFPS)
    $minFps = ($fps | Measure-Object -Minimum).Minimum
    $maxFps = ($fps | Measure-Object -Maximum).Maximum
    [pscustomobject]@{
        Combo     = $first.Combo
        Profile   = $first.Profile
        RateControl = $first.RateControl
        Runs      = $group.Count
        MedianFPS = [math]::Round((Get-Median $fps),2)
        MinFPS    = [math]::Round($minFps,2)
        MaxFPS    = [math]::Round($maxFps,2)
        FpsSpreadPct = if ($minFps -gt 0) { [math]::Round((($maxFps / $minFps) - 1) * 100,1) } else { "" }
        MedianRTF = [math]::Round((Get-Median ([double[]]@($group.Group.RealTimeFactor))),3)
        MedianMinPerHour = [math]::Round((Get-Median ([double[]]@($group.Group.ProjectedMinutesPerSourceHour))),1)
        MedianMB  = [math]::Round((Get-Median ([double[]]@($group.Group.OutputMB))),2)
        MedianBitrateMbps = [math]::Round((Get-Median ([double[]]@($group.Group.OutputVideoBitrateMbps))),3)
        MedianVMAF = if ($Vmaf) {
            $valid = @([double[]]@($group.Group.VMAF | Where-Object { $_ -ge 0 }))
            if ($valid.Count -gt 0) { [math]::Round((Get-Median $valid),3) } else { "" }
        } else { "" }
    }
})

# Baseline for the deltas is the first combination of each profile in matrix order — the same row
# the old single-run workflow would have used, so "12 is 12.6% faster" stays comparable.
$baselineByProfile = @{}
foreach ($row in $aggregate) {
    if (-not $baselineByProfile.ContainsKey($row.Profile)) { $baselineByProfile[$row.Profile] = $row }
}
# Size is reported beside speed because frame-threads changes x265's rate-control dependencies:
# the same CRF can land a few percent apart, and a combination that is faster but larger is not
# automatically the winner.
$aggregate = @($aggregate | ForEach-Object {
    $base = $baselineByProfile[$_.Profile]
    $_ | Add-Member -NotePropertyName SpeedVsBasePct -NotePropertyValue $(if ($base.MedianFPS -gt 0) { [math]::Round((($_.MedianFPS / $base.MedianFPS) - 1) * 100,1) } else { "" }) -PassThru |
         Add-Member -NotePropertyName SizeVsBasePct -NotePropertyValue $(if ($base.MedianMB -gt 0) { [math]::Round((($_.MedianMB / $base.MedianMB) - 1) * 100,2) } else { "" }) -PassThru |
         Add-Member -NotePropertyName BaselineCombo -NotePropertyValue ([string]$base.Combo) -PassThru
})

$aggregate | Sort-Object Profile,Combo | Format-Table Profile,Combo,Runs,MedianFPS,MinFPS,MaxFPS,FpsSpreadPct,MedianMB,SpeedVsBasePct,SizeVsBasePct -AutoSize

$noisy = @($aggregate | Where-Object { $_.FpsSpreadPct -ne "" -and [double]$_.FpsSpreadPct -gt 5 })
if ($noisy.Count -gt 0) {
    Write-Host ""
    Write-Host ("注意：{0} 个组合自身最大/最小 FPS 相差超过 5%（{1}）。这说明测的是温度或后台负载，不只是参数；先加 -Repeat 或 -CooldownSeconds 重测再定默认值。" -f $noisy.Count, (($noisy | ForEach-Object { "$($_.Combo) $($_.FpsSpreadPct)%" }) -join "、"))
}
foreach ($profile in ($aggregate.Profile | Select-Object -Unique)) {
    Write-Host ("基线（{0}）：{1}；速度/体积差均相对它计算。" -f $profile, $baselineByProfile[$profile].Combo)
}
Write-SweepLog "矩阵结束 | 明细=$sweepCsv | 日志=$sweepLog"
Write-Host "`n明细 CSV：$sweepCsv"
Write-Host "运行日志：$sweepLog"
