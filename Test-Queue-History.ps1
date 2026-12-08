#Requires -Version 7.0
# TEST-COUNT: 14
<#
.SYNOPSIS
    Test-Queue-History.ps1 — V3.29.50 已处理文件列表与检索（fbe-queue history）。
.DESCRIPTION
    用一份构造快照（当前批次 3 段 + 2 个历史批次，共 4 个终态段）校验：
    只聚合终态、当前批次与历史按 Id 去重、状态/路径/批次/类型/模式/时间窗六种筛法、
    --limit 截断与提示、--json 字段口径（ratioPercent / seconds / inputs）、
    表格列与空结果提示，以及非法 --since 必须报用法错而不是猜时间。
.EXAMPLE
    .\Test-Queue-History.ps1
#>
[CmdletBinding()]
param(
    [string]$WorkRoot = "",
    [switch]$KeepArtifacts
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = "Stop"

$script:Root = Split-Path -Parent $PSCommandPath
$script:Exe = Join-Path $script:Root "queue\src\Fbe.Tui\bin\Release\net10.0\fbe-queue.exe"
$script:Results = New-Object System.Collections.Generic.List[object]

# ---------------------------------------------------------------------------
# 断言骨架
# ---------------------------------------------------------------------------
function Add-Result {
    param([string]$Area, [string]$Check, [string]$Expected, [string]$Actual, [string]$Verdict)
    $script:Results.Add([pscustomobject]@{ Area = $Area; Check = $Check; Expected = $Expected; Actual = $Actual; Verdict = $Verdict })
    Write-Host ("  [{0}] {1} :: {2}（期望『{3}』实际『{4}』）" -f $Verdict, $Area, $Check, $Expected, $Actual)
}

function Assert-That {
    param([string]$Area, [string]$Check, [bool]$Condition, [string]$Detail)
    $verdict = if ($Condition) { "PASS" } else { "FAIL" }
    Add-Result $Area $Check "成立" $Detail $verdict
}

# ---------------------------------------------------------------------------
# 夹具与调用
# ---------------------------------------------------------------------------
function New-Fixture {
    param([string]$StateDir)

    $current = [ordered]@{
        Id            = "cur00000aaaa1111"
        MediaKind     = "Video"
        State         = "Idle"
        CreatedUtc    = "2026-12-07T08:00:00Z"
        AppendedCount = 0
        Settings      = [ordered]@{ Mode = "video-movie" }
        Segments      = @(
            [ordered]@{
                Id = "seg-pending"; Inputs = @("D:\in\pending.mp4"); State = "Pending"
            },
            [ordered]@{
                Id = "seg-done"; Inputs = @("D:\in\done.mp4"); State = "Completed"
                OutputPath = "D:\out\done.mp4"; SourceBytes = 1000; OutputBytes = 400
                StartedUtc = "2026-12-07T08:01:00Z"; FinishedUtc = "2026-12-07T08:02:00Z"
            },
            [ordered]@{
                Id = "seg-small"; Inputs = @("D:\in\small.mp4"); State = "Completed"
                FileStatus = "SKIPPED_NOT_SMALLER"; SkipReason = "输出不会更小"
                StartedUtc = "2026-12-07T08:02:00Z"; FinishedUtc = "2026-12-07T08:03:00Z"
            }
        )
    }

    $image = [ordered]@{
        Id         = "hist1111bbbb2222"
        MediaKind  = "Mixed"
        State      = "Completed"
        CreatedUtc = "2026-12-07T07:30:00Z"
        Settings   = [ordered]@{ Mode = "image-batch" }
        Segments   = @(
            [ordered]@{
                Id = "seg-img"; Kind = "Image"; Inputs = @("D:\pics\img1.jpg", "D:\pics\img2.jpg")
                State = "Skipped"; FileStatus = "SKIPPED_HDR_OR_10BIT"
                SourceBytes = 2048; OutputBytes = 512
                StartedUtc = "2026-12-07T08:00:00Z"; FinishedUtc = "2026-12-07T08:05:00Z"
            }
        )
    }

    $failed = [ordered]@{
        Id         = "hist3333cccc4444"
        MediaKind  = "Audio"
        State      = "Completed"
        CreatedUtc = "2026-12-07T07:00:00Z"
        Settings   = [ordered]@{ Mode = "audio-lossy" }
        Segments   = @(
            [ordered]@{
                Id = "seg-bad"; Inputs = @("D:\in\bad.flac"); State = "Failed"
                FailureReason = "解码失败"; FinishedUtc = "2026-12-07T08:06:00Z"
            }
        )
    }

    # 当前批次同时出现在 History 里（建批即入历史），用来验证按 Id 去重
    $snapshot = [ordered]@{
        SchemaVersion     = 1
        QueueId           = "fbe-history-test"
        LockedMediaKind   = "None"
        CurrentBatch      = $current
        History           = @($current, $image, $failed)
        Defaults          = [ordered]@{}
        LogDirectory      = ""
        ManifestDirectory = ""
        SavedUtc          = "2026-12-07T09:00:00Z"
    }

    $path = Join-Path $StateDir "queue-v1.json"
    Set-Content -LiteralPath $path -Value ($snapshot | ConvertTo-Json -Depth 12) -Encoding utf8
    $path
}

function Invoke-Queue {
    param([string]$StateDir, [string[]]$Arguments)
    $text = (& $script:Exe --state-dir $StateDir @Arguments 2>&1 | Out-String)
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Text = $text }
}

function Get-HistoryJson {
    param([string]$StateDir, [string[]]$Arguments)
    $run = Invoke-Queue -StateDir $StateDir -Arguments (@("history", "--json") + $Arguments)
    # 跑在不允许写 %LOCALAPPDATA% 的环境（CI、受限沙箱）时，程序会先打几行"已改用…"的提示到 stdout，
    # 解析前先切到第一个 JSON 起始符，别把提示当正文。
    $jsonText = $run.Text
    $start = $jsonText.IndexOfAny([char[]]@('[', '{'))
    if ($start -gt 0) { $jsonText = $jsonText.Substring($start) }
    $parsed = $jsonText | ConvertFrom-Json
    @($parsed)
}

# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------
Write-Host "== fbe-queue history（V3.29.50）"

if (-not (Test-Path -LiteralPath $script:Exe -PathType Leaf)) {
    Write-Host "未找到已构建的 exe，先构建 Fbe.Tui（Release）…"
    & dotnet build (Join-Path $script:Root "queue\src\Fbe.Tui\Fbe.Tui.csproj") -c Release --nologo | Out-Null
}
Assert-That "准备" "fbe-queue.exe 可用" (Test-Path -LiteralPath $script:Exe -PathType Leaf) $script:Exe
if (-not (Test-Path -LiteralPath $script:Exe -PathType Leaf)) {
    Write-Host ""
    Write-Host "构建失败，后续用例无法执行。"
    exit 1
}

if ([string]::IsNullOrWhiteSpace($WorkRoot)) {
    # 不用 %TEMP%：受限环境里它不可写（exe 建 jobs 目录会被拒），夹具放仓库内的临时目录，跑完删掉。
    $WorkRoot = Join-Path $script:Root (".tmp-queue-history-" + (Get-Date -Format "HHmmss"))
}
$stateDir = Join-Path $WorkRoot "state"
New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
New-Fixture -StateDir $stateDir | Out-Null

# 1) 全量：4 个终态段，待处理段不进列表
$all = Get-HistoryJson -StateDir $stateDir -Arguments @("--limit", "0")
Assert-That "聚合" "只收终态段且当前批次与历史按 Id 去重" `
    ($all.Count -eq 4 -and @($all | Where-Object { $_.state -eq "Pending" }).Count -eq 0) `
    ("{0} 条 / 状态 {1}" -f $all.Count, (($all | ForEach-Object { $_.status }) -join ","))

# 2) 不传 --limit 走默认 300，结果一致
$default = Get-HistoryJson -StateDir $stateDir -Arguments @()
Assert-That "聚合" "不传 --limit 时默认上限 300 不截断这批数据" ($default.Count -eq 4) ("{0} 条" -f $default.Count)

# 3) 排序：从新到旧（失败 08:06 → 图片 08:05 → 跳过 08:03 → 完成 08:02）
Assert-That "排序" "按完成时间从新到旧" `
    ($all[0].status -eq "FAILED" -and $all[1].status -eq "SKIPPED_HDR_OR_10BIT" -and $all[2].status -eq "SKIPPED_NOT_SMALLER" -and $all[3].status -eq "SUCCESS") `
    (($all | ForEach-Object { "{0}@{1}" -f $_.status, $_.finishedUtc }) -join " | ")

# 4) 状态过滤：SKIPPED 命中两条 SKIPPED_*
$skipped = Get-HistoryJson -StateDir $stateDir -Arguments @("--status", "skipped")
Assert-That "检索" "--status skipped 命中两条 SKIPPED_*（前缀语义，不区分大小写）" `
    ($skipped.Count -eq 2 -and @($skipped | Where-Object { $_.status -notlike "SKIPPED_*" }).Count -eq 0) `
    ("{0} 条：{1}" -f $skipped.Count, (($skipped | ForEach-Object { $_.status }) -join ","))

# 5) 路径关键字：pics 命中图片段
$pics = Get-HistoryJson -StateDir $stateDir -Arguments @("pics")
Assert-That "检索" "路径关键字 pics 命中图片段且类型是 Image" `
    ($pics.Count -eq 1 -and $pics[0].kind -eq "Image") `
    ("{0} 条 / kind={1}" -f $pics.Count, $pics[0].kind)

# 6) 批次前缀
$batch = Get-HistoryJson -StateDir $stateDir -Arguments @("--batch", "hist3333")
Assert-That "检索" "--batch 前缀命中音频失败批次" `
    ($batch.Count -eq 1 -and $batch[0].status -eq "FAILED" -and $batch[0].kind -eq "Audio") `
    ("{0} 条 / {1}" -f $batch.Count, $batch[0].status)

# 7) 类型 + 模式叠加
$videoMode = Get-HistoryJson -StateDir $stateDir -Arguments @("--kind", "video", "--mode", "video-movie")
$imageKind = Get-HistoryJson -StateDir $stateDir -Arguments @("--kind", "image")
Assert-That "检索" "--kind video --mode video-movie 只留当前批次两条；--kind image 只留图片" `
    ($videoMode.Count -eq 2 -and $imageKind.Count -eq 1) `
    ("video-movie={0} 条 / image={1} 条" -f $videoMode.Count, $imageKind.Count)

# 8) 时间窗（本地时间 → UTC 换算）
# --since/--until 按本地时间理解，夹具里的时间是 UTC，先换算成机器本地时间再传
$sinceLocal = ([datetimeoffset]::Parse("2026-12-07T08:03:00Z")).LocalDateTime.ToString("yyyy-MM-dd HH:mm")
$untilLocal = ([datetimeoffset]::Parse("2026-12-07T08:05:00Z")).LocalDateTime.ToString("yyyy-MM-dd HH:mm")
$window = Get-HistoryJson -StateDir $stateDir -Arguments @("--since", $sinceLocal, "--until", $untilLocal)
Assert-That "检索" "--since/--until 闭区间只留 08:03 与 08:05 两条" `
    ($window.Count -eq 2 -and $window[0].status -eq "SKIPPED_HDR_OR_10BIT" -and $window[1].status -eq "SKIPPED_NOT_SMALLER") `
    ("{0} 条：{1}" -f $window.Count, (($window | ForEach-Object { $_.status }) -join ","))

# 9) --limit 截断：取最新两条
$limited = Get-HistoryJson -StateDir $stateDir -Arguments @("--limit", "2")
Assert-That "上限" "--limit 2 只给最新两条" `
    ($limited.Count -eq 2 -and $limited[0].status -eq "FAILED") `
    ("{0} 条 / 首条 {1}" -f $limited.Count, $limited[0].status)

# 10) --json 字段口径
$img = $all | Where-Object { $_.status -eq "SKIPPED_HDR_OR_10BIT" } | Select-Object -First 1
$jsonOk = ($null -ne $img.batchId) -and ($null -ne $img.segmentId) -and ($img.mode -eq "image-batch") -and ([math]::Abs([double]$img.ratioPercent - 25.0) -lt 0.01) -and ([math]::Abs([double]$img.seconds - 300.0) -lt 0.5) -and (@($img.inputs).Count -eq 2)
Assert-That "JSON" "字段口径：camelCase、ratioPercent 25、seconds 300、多文件 inputs 两条" `
    $jsonOk `
    ("ratio={0} seconds={1} inputs={2}" -f $img.ratioPercent, $img.seconds, @($img.inputs).Count)

# 11) 表格：表头 + 文件名 + 批次前 8 位
$table = Invoke-Queue -StateDir $stateDir -Arguments @("history", "--limit", "0")
Assert-That "表格" "含表头、文件名与批次短号" `
    ($table.ExitCode -eq 0 -and $table.Text -match "状态" -and $table.Text -match "img1\.jpg" -and $table.Text -match "hist3333" -and $table.Text -match "共 4 条") `
    (($table.Text -split "`n" | Select-Object -First 2) -join " / ")

# 12) 空结果：提示范围而不是报错
$empty = Invoke-Queue -StateDir $stateDir -Arguments @("history", "nomatch")
Assert-That "空结果" "无匹配时退出码 0 并提示聚合范围" `
    ($empty.ExitCode -eq 0 -and $empty.Text -match "没有匹配的已处理文件") `
    ("exit={0}" -f $empty.ExitCode)

# 13) 非法时间：必须报用法错（不猜）
$bad = Invoke-Queue -StateDir $stateDir -Arguments @("history", "--since", "2026/13/40")
Assert-That "参数校验" "非法 --since 退出码非 0 且明确指出格式" `
    ($bad.ExitCode -ne 0 -and $bad.Text -match "--since") `
    ("exit={0} / {1}" -f $bad.ExitCode, (($bad.Text -split "`n" | Select-Object -First 1)))

# ---------------------------------------------------------------------------
# 汇总
# ---------------------------------------------------------------------------
$pass = @($script:Results | Where-Object { $_.Verdict -eq "PASS" }).Count
$fail = @($script:Results | Where-Object { $_.Verdict -eq "FAIL" }).Count
Write-Host ""
Write-Host ("结果：PASS {0} / FAIL {1}（共 {2} 项）" -f $pass, $fail, $script:Results.Count)

if (-not $KeepArtifacts -and (Test-Path -LiteralPath $WorkRoot)) {
    Remove-Item -LiteralPath $WorkRoot -Recurse -Force -ErrorAction SilentlyContinue
}

if ($fail -gt 0) { exit 1 }
exit 0
