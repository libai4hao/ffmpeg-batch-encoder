#Requires -Version 7.0
# TEST-COUNT: 38
<#
.SYNOPSIS
    Test-Queue-Machine-Interface.ps1 — V3.23.0 三引擎机器接口测试（Task 5）。
.DESCRIPTION
    断言 -QueueJobId / -QueueProgressPath / -QueueResultPath / -CancelFilePath 契约（技术方案 §8.4）：
    QueueJobId 为空 = CLI 行为零改动（不写 progress/result、不检查 cancel）；
    progress JSONL 只追加且 percent 单调不减、字段齐全；
    result JSON 原子写、status/exitCode 一致；取消退出码 90 + status=cancelled + 无半正式文件；
    progress 写失败降级继续编码；result 写失败不影响真实退出码。
    V3.25.0 起追加：-InputListPath 列表模式（注释/空行/重复条目忽略）与 result.files[] 逐文件结果，
    以及 -InputPath / -InputListPath 的互斥校验（同时给或都不给都必须报错退出）。
.EXAMPLE
    .\Test-Queue-Machine-Interface.ps1 -VipsPath "C:\vips\bin"
#>
[CmdletBinding()]
param(
    [string]$VipsPath = "",
    [string]$WorkRoot = "",
    [switch]$KeepArtifacts
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = "Stop"

$script:Pwsh = (Get-Process -Id $PID).Path
$script:Root = Split-Path -Parent $PSCommandPath
$script:VideoScript = Join-Path $script:Root "Compress-Video.ps1"
$script:ImageScript = Join-Path $script:Root "Compress-Image.ps1"
$script:AudioScript = Join-Path $script:Root "Compress-Audio.ps1"
$script:Results = New-Object System.Collections.Generic.List[object]
$script:Vips = ""
$script:VipsHeader = ""

# ---------------------------------------------------------------------------
# 断言骨架
# ---------------------------------------------------------------------------
function Add-Result {
    param([string]$Area, [string]$Check, [string]$Expected, [string]$Actual, [string]$Verdict)
    $script:Results.Add([pscustomobject]@{ Area = $Area; Check = $Check; Expected = $Expected; Actual = $Actual; Verdict = $Verdict })
    Write-Host ("  [{0}] {1} :: {2}（期望『{3}』实际『{4}』）" -f $Verdict, $Area, $Check, $Expected, $Actual)
}

function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    Write-Host ""
    Write-Host "== 用例：$Name"
    try { & $Body } catch { Add-Result $Name "执行" "不抛异常" $_.Exception.Message "FAIL" }
}

# ---------------------------------------------------------------------------
# vips 工具（图片素材）
# ---------------------------------------------------------------------------
function Resolve-VipsTool {
    param([string]$ExplicitPath)

    $candidate = $null
    if ($ExplicitPath) {
        if (Test-Path -LiteralPath $ExplicitPath -PathType Container) {
            $candidate = Join-Path $ExplicitPath "vips.exe"
        } else {
            $candidate = $ExplicitPath
        }
    } elseif (-not [string]::IsNullOrWhiteSpace($env:VIPS_HOME)) {
        foreach ($relative in @("bin\vips.exe", "vips.exe")) {
            $probe = Join-Path $env:VIPS_HOME $relative
            if (Test-Path -LiteralPath $probe -PathType Leaf) { $candidate = $probe; break }
        }
    }
    if (-not $candidate) {
        $command = Get-Command "vips.exe" -ErrorAction SilentlyContinue
        if ($command) { $candidate = $command.Source }
    }
    if (-not $candidate -or -not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
        throw "找不到 vips.exe。请用 -VipsPath 指定 bin 目录或 vips.exe。"
    }
    $header = Join-Path (Split-Path -Parent $candidate) "vipsheader.exe"
    if (-not (Test-Path -LiteralPath $header -PathType Leaf)) { throw "vipsheader.exe 必须与 vips.exe 同目录：$header" }

    $script:Vips = (Resolve-Path -LiteralPath $candidate).ProviderPath
    $script:VipsHeader = (Resolve-Path -LiteralPath $header).ProviderPath
}

function Invoke-Vips {
    param([string[]]$Arguments, [switch]$AllowFailure)

    $text = & $script:Vips @Arguments 2>&1
    $code = $LASTEXITCODE
    if ($code -ne 0 -and -not $AllowFailure) {
        throw ("vips {0} 失败（退出码 {1}）：{2}" -f ($Arguments -join ' '), $code, ((@($text) -join "`n").Trim()))
    }
    return [pscustomobject]@{ ExitCode = $code; Text = (@($text) -join "`n").Trim() }
}

function ConvertTo-VipsPath([string]$Path) {
    return ($Path -replace '\\', '/')
}

function Remove-TempFile([string]$Path) {
    $windowsPath = $Path -replace '/', '\'
    if (Test-Path -LiteralPath $windowsPath) { Remove-Item -LiteralPath $windowsPath -Force }
}

function New-RgbJpeg {
    # 轻噪声 + Q100：重压到 Q85 一定变小，能稳定走到 SUCCESS 而不是 SKIPPED_NOT_SMALLER。
    param([string]$Path, [int]$Width = 800, [int]$Height = 600)

    $gray = ConvertTo-VipsPath ($Path + ".gray.v")
    $rgb = ConvertTo-VipsPath ($Path + ".rgb.v")
    Invoke-Vips @("gaussnoise", $gray, "$Width", "$Height", "--mean", "128", "--sigma", "18") | Out-Null
    Invoke-Vips @("bandjoin", "$gray $gray $gray", $rgb) | Out-Null
    Invoke-Vips @("jpegsave", $rgb, (ConvertTo-VipsPath $Path), "--Q", "100") | Out-Null
    Remove-TempFile $gray
    Remove-TempFile $rgb
}

# ---------------------------------------------------------------------------
# 引擎调用
# ---------------------------------------------------------------------------
function New-EngineProcess {
    param([string]$Script, [string[]]$Arguments)

    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $script:Pwsh
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    foreach ($argument in (@("-NoProfile", "-NonInteractive", "-File", $Script) + $Arguments)) {
        [void]$psi.ArgumentList.Add([string]$argument)
    }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $psi
    return $process
}

function Invoke-Engine {
    param([string]$Script, [string[]]$Arguments)

    $process = New-EngineProcess -Script $Script -Arguments $Arguments
    [void]$process.Start()
    $outTask = $process.StandardOutput.ReadToEndAsync()
    $errTask = $process.StandardError.ReadToEndAsync()
    $process.WaitForExit()
    $text = ($outTask.GetAwaiter().GetResult() + $errTask.GetAwaiter().GetResult())
    # 必须在 Dispose 之前取：Dispose 之后 ExitCode 读不到。
    $code = $process.ExitCode
    $process.Dispose()
    return [pscustomobject]@{ ExitCode = $code; Output = $text }
}

function Get-ProgressLines {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    $lines = @(Get-Content -LiteralPath $Path | Where-Object { $_.Trim().Length -gt 0 })
    $parsed = @()
    foreach ($line in $lines) { $parsed += ($line | ConvertFrom-Json) }
    return $parsed
}

# V3.27.0 起 percent 是「单个文件内」的进度：file-start 让新文件从 0 开始，
# 跨文件回退因此是契约的一部分，单调性只能在同一个 source 内部断言。
function Test-PercentMonotonic {
    param($Lines)
    $prev = -1.0
    $curKey = $null
    foreach ($line in $Lines) {
        $key = ''
        if ($line.PSObject.Properties.Name -contains 'source' -and $line.source) { $key = "$($line.source)" }
        elseif ($line.PSObject.Properties.Name -contains 'index') { $key = "index:$($line.index)" }
        if ($key -ne $curKey) { $curKey = $key; $prev = -1.0 }
        $p = 0.0
        if ($line.PSObject.Properties.Name -contains 'percent') { $p = [double]$line.percent }
        if ($p -lt $prev) { return @{ Ok = $false; At = $prev; File = $curKey } }
        $prev = $p
    }
    return @{ Ok = $true; At = $prev; File = $curKey }
}

function Get-ResultJson {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json)
}

function Get-FileSha256 {
    param([string]$Path)
    $stream = [IO.File]::OpenRead($Path)
    try {
        $sha = [Security.Cryptography.SHA256]::Create()
        try { return ([BitConverter]::ToString($sha.ComputeHash($stream)) -replace '-', '').ToLowerInvariant() }
        finally { $sha.Dispose() }
    } finally { $stream.Dispose() }
}

# ---------------------------------------------------------------------------
# 素材
# ---------------------------------------------------------------------------
function New-VideoMaterial {
    param([string]$Dir)

    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
    foreach ($name in @("v1.mp4", "v2.mp4")) {
        $path = Join-Path $Dir $name
        & ffmpeg -y -hide_banner -loglevel error -f lavfi -i "testsrc=duration=2:size=160x120:rate=10" `
            -f lavfi -i "sine=frequency=440:duration=2" -c:v libx264 -preset ultrafast -pix_fmt yuv420p `
            -c:a aac -shortest $path 2>$null
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $path)) { throw "生成视频素材失败：$path" }
    }
}

function New-ImageMaterial {
    param([string]$Dir)

    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
    $first = Join-Path $Dir "i1.jpg"
    New-RgbJpeg -Path $first
    Copy-Item -LiteralPath $first -Destination (Join-Path $Dir "i2.jpg") -Force
}

function New-AudioMaterial {
    param([string]$Dir, [int]$Count, [double]$Seconds)

    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
    for ($n = 1; $n -le $Count; $n++) {
        $path = Join-Path $Dir ("a$n.wav")
        & ffmpeg -y -hide_banner -loglevel error -f lavfi -i ("sine=frequency={0}:duration={1}:sample_rate=44100" -f (400 + $n * 20), $Seconds) $path 2>$null
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $path)) { throw "生成音频素材失败：$path" }
    }
}

# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------
$work = if ($WorkRoot) { $WorkRoot } else { Join-Path ([IO.Path]::GetTempPath()) ("qmi-" + [guid]::NewGuid().ToString("N").Substring(0, 8)) }
New-Item -ItemType Directory -Force -Path $work | Out-Null

$inVideo = Join-Path $work "in-video"
$inImage = Join-Path $work "in-image"
$inAudio = Join-Path $work "in-audio"
$inCancel = Join-Path $work "in-cancel"

try {
    Resolve-VipsTool $VipsPath
    New-VideoMaterial -Dir $inVideo
    New-ImageMaterial -Dir $inImage
    New-AudioMaterial -Dir $inAudio -Count 2 -Seconds 1
    New-AudioMaterial -Dir $inCancel -Count 4 -Seconds 3

    $progressFields = @("stage", "percent", "fps", "speed", "etaSeconds", "encoder", "sourceBytes", "outputBytes", "timestampUtc")
    $resultFields = @("exitCode", "status", "output", "skipReason", "manifestPath", "validationLevel", "jobId", "runId")

    # ------------------------------------------------------------------ Run 1
    Test-Case "Run 1：视频引擎四参数" {
        $job = [guid]::NewGuid().ToString("N")
        $outDir = Join-Path $work "out-video-1"
        $prog = Join-Path $work "v1-progress.jsonl"
        $res = Join-Path $work "v1-result.json"
        $cancel = Join-Path $work "v1-cancel.flag"
        $run = Invoke-Engine $script:VideoScript @(
            "-InputPath", $inVideo, "-OutputPath", $outDir, "-LogDirectory", (Join-Path $outDir "_logs"), "-ExitWithCode",
            "-QueueJobId", $job, "-QueueProgressPath", $prog, "-QueueResultPath", $res, "-CancelFilePath", $cancel)
        Add-Result "Run 1" "退出码" "exit=0" "exit=$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })

        $lines = Get-ProgressLines -Path $prog
        Add-Result "Run 1" "progress JSONL" "存在且 ≥1 行" "$(@($lines).Count) 行" $(if (@($lines).Count -ge 1) { "PASS" } else { "FAIL" })

        $missing = @($lines | Where-Object {
            $line = $_
            @($progressFields | Where-Object { -not ($line.PSObject.Properties.Name -contains $_) }).Count -gt 0 })
        Add-Result "Run 1" "progress 字段齐全" "全部含 $($progressFields.Count) 个字段" "$(@($missing).Count) 行缺字段" $(if (@($missing).Count -eq 0) { "PASS" } else { "FAIL" })

        $mono = Test-PercentMonotonic -Lines $lines
        Add-Result "Run 1" "percent 单文件内单调不减" "单调" $(if ($mono.Ok) { "单调（末值 $($mono.At)）" } else { "在 $($mono.At) 处回退（$($mono.File)）" }) $(if ($mono.Ok) { "PASS" } else { "FAIL" })

        $r = Get-ResultJson -Path $res
        $ok = $null -ne $r -and "$($r.status)" -eq "completed" -and [int]$r.exitCode -eq 0 -and "$($r.jobId)" -eq $job
        Add-Result "Run 1" "result JSON" "status=completed exitCode=0 jobId 一致" $(if ($r) { "status=$($r.status) exitCode=$($r.exitCode) jobId=$($r.jobId)" } else { "(不存在)" }) $(if ($ok) { "PASS" } else { "FAIL" })
    }

    # ------------------------------------------------------------------ Run 2
    Test-Case "Run 2：图片引擎四参数" {
        $job = [guid]::NewGuid().ToString("N")
        $outDir = Join-Path $work "out-image-2"
        $prog = Join-Path $work "i2-progress.jsonl"
        $res = Join-Path $work "i2-result.json"
        $cancel = Join-Path $work "i2-cancel.flag"
        $run = Invoke-Engine $script:ImageScript @(
            "-InputPath", $inImage, "-OutputPath", $outDir, "-LogDirectory", (Join-Path $outDir "_logs"), "-Profile", "photo", "-Recursive",
            "-VipsPath", $script:Vips, "-ExitWithCode",
            "-QueueJobId", $job, "-QueueProgressPath", $prog, "-QueueResultPath", $res, "-CancelFilePath", $cancel)
        Add-Result "Run 2" "退出码" "exit=0" "exit=$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })

        $lines = Get-ProgressLines -Path $prog
        Add-Result "Run 2" "progress JSONL" "存在且 ≥1 行" "$(@($lines).Count) 行" $(if (@($lines).Count -ge 1) { "PASS" } else { "FAIL" })

        $stages = @($lines | ForEach-Object { "$($_.stage)" } | Sort-Object -Unique)
        $needStages = @("encode", "publish")
        $absent = @($needStages | Where-Object { $stages -notcontains $_ })
        Add-Result "Run 2" "stage 覆盖 encode/publish" "含 encode、publish" "stages=$($stages -join ',')" $(if (@($absent).Count -eq 0) { "PASS" } else { "FAIL" })

        $mono = Test-PercentMonotonic -Lines $lines
        Add-Result "Run 2" "percent 单文件内单调不减" "单调" $(if ($mono.Ok) { "单调（末值 $($mono.At)）" } else { "在 $($mono.At) 处回退（$($mono.File)）" }) $(if ($mono.Ok) { "PASS" } else { "FAIL" })

        $r = Get-ResultJson -Path $res
        $ok = $null -ne $r -and "$($r.status)" -eq "completed" -and [int]$r.exitCode -eq 0 -and "$($r.jobId)" -eq $job
        Add-Result "Run 2" "result JSON" "status=completed exitCode=0 jobId 一致" $(if ($r) { "status=$($r.status) exitCode=$($r.exitCode)" } else { "(不存在)" }) $(if ($ok) { "PASS" } else { "FAIL" })
    }

    # ------------------------------------------------------------------ Run 3
    Test-Case "Run 3：音频引擎四参数" {
        $job = [guid]::NewGuid().ToString("N")
        $outDir = Join-Path $work "out-audio-3"
        $prog = Join-Path $work "a3-progress.jsonl"
        $res = Join-Path $work "a3-result.json"
        $cancel = Join-Path $work "a3-cancel.flag"
        $run = Invoke-Engine $script:AudioScript @(
            "-InputPath", $inAudio, "-OutputPath", $outDir, "-ExitWithCode",
            "-QueueJobId", $job, "-QueueProgressPath", $prog, "-QueueResultPath", $res, "-CancelFilePath", $cancel)
        Add-Result "Run 3" "退出码" "exit=0" "exit=$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })

        $lines = Get-ProgressLines -Path $prog
        Add-Result "Run 3" "progress JSONL" "存在且 ≥1 行" "$(@($lines).Count) 行" $(if (@($lines).Count -ge 1) { "PASS" } else { "FAIL" })

        $stages = @($lines | ForEach-Object { "$($_.stage)" } | Sort-Object -Unique)
        $needStages = @("probe", "encode", "verify", "publish")
        $absent = @($needStages | Where-Object { $stages -notcontains $_ })
        Add-Result "Run 3" "stage 覆盖 probe/encode/verify/publish" "四阶段齐全" "stages=$($stages -join ',')" $(if (@($absent).Count -eq 0) { "PASS" } else { "FAIL" })

        $r = Get-ResultJson -Path $res
        $ok = $null -ne $r -and "$($r.status)" -eq "completed" -and [int]$r.exitCode -eq 0 -and "$($r.jobId)" -eq $job
        Add-Result "Run 3" "result JSON" "status=completed exitCode=0 jobId 一致" $(if ($r) { "status=$($r.status) exitCode=$($r.exitCode)" } else { "(不存在)" }) $(if ($ok) { "PASS" } else { "FAIL" })
    }

    # ------------------------------------------------------------------ Run 4
    Test-Case "Run 4：CLI 回归（不传 QueueJobId 行为零改动）" {
        $outDir = Join-Path $work "out-audio-4"
        $prog = Join-Path $work "a4-progress.jsonl"
        $res = Join-Path $work "a4-result.json"
        $cancel = Join-Path $work "a4-cancel.flag"
        Set-Content -LiteralPath $cancel -Value "cancel"   # 预置取消文件：无 QueueJobId 必须被忽略
        $run = Invoke-Engine $script:AudioScript @(
            "-InputPath", $inAudio, "-OutputPath", $outDir, "-ExitWithCode",
            "-QueueProgressPath", $prog, "-QueueResultPath", $res, "-CancelFilePath", $cancel)
        Add-Result "Run 4" "退出码（取消被忽略）" "exit=0" "exit=$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })

        $noProgress = -not (Test-Path -LiteralPath $prog)
        $noResult = -not (Test-Path -LiteralPath $res)
        Add-Result "Run 4" "不写 progress/result" "两文件都不存在" "progress=$(-not $noProgress) result=$(-not $noResult)" $(if ($noProgress -and $noResult) { "PASS" } else { "FAIL" })

        $outputs = @(Get-ChildItem -LiteralPath $outDir -Recurse -Filter "*.flac" -ErrorAction SilentlyContinue)
        Add-Result "Run 4" "正常完成编码" "2 个输出" "$($outputs.Count) 个输出" $(if ($outputs.Count -eq 2) { "PASS" } else { "FAIL" })
    }

    # ------------------------------------------------------------------ Run 5
    Test-Case "Run 5：编码中途取消 → exit=90 + cancelled + 无半正式文件" {
        $job = [guid]::NewGuid().ToString("N")
        $outDir = Join-Path $work "out-audio-5"
        $prog = Join-Path $work "a5-progress.jsonl"
        $res = Join-Path $work "a5-result.json"
        $cancel = Join-Path $work "a5-cancel.flag"
        $srcSha = Get-FileSha256 -Path (Join-Path $inCancel "a1.wav")

        $process = New-EngineProcess -Script $script:AudioScript -Arguments @(
            "-InputPath", $inCancel, "-OutputPath", $outDir, "-ExitWithCode",
            "-QueueJobId", $job, "-QueueProgressPath", $prog, "-QueueResultPath", $res, "-CancelFilePath", $cancel)
        [void]$process.Start()
        $outTask = $process.StandardOutput.ReadToEndAsync()
        $errTask = $process.StandardError.ReadToEndAsync()

        # 等 progress 首行出现（第一文件 probe 阶段），再创建取消文件
        $deadline = [DateTime]::UtcNow.AddSeconds(30)
        while ([DateTime]::UtcNow -lt $deadline -and -not (Test-Path -LiteralPath $prog)) {
            Start-Sleep -Milliseconds 100
        }
        Set-Content -LiteralPath $cancel -Value "cancel"
        $process.WaitForExit()
        $code = $process.ExitCode
        $process.Dispose()

        Add-Result "Run 5" "取消退出码" "exit=90" "exit=$code" $(if ($code -eq 90) { "PASS" } else { "FAIL" })

        $r = Get-ResultJson -Path $res
        $ok = $null -ne $r -and "$($r.status)" -eq "cancelled" -and [int]$r.exitCode -eq 90
        Add-Result "Run 5" "result status=cancelled" "status=cancelled exitCode=90" $(if ($r) { "status=$($r.status) exitCode=$($r.exitCode)" } else { "(不存在)" }) $(if ($ok) { "PASS" } else { "FAIL" })

        $partials = @(Get-ChildItem -LiteralPath $outDir -Recurse -Filter "*.partial.*" -ErrorAction SilentlyContinue)
        Add-Result "Run 5" "无半正式文件" "0 个 partial" "$($partials.Count) 个 partial" $(if ($partials.Count -eq 0) { "PASS" } else { "FAIL" })

        $shaAfter = Get-FileSha256 -Path (Join-Path $inCancel "a1.wav")
        Add-Result "Run 5" "源文件不动" "SHA-256 不变" $(if ($shaAfter -eq $srcSha) { "不变" } else { "已改变" }) $(if ($shaAfter -eq $srcSha) { "PASS" } else { "FAIL" })
    }

    # ------------------------------------------------------------------ Run 6
    Test-Case "Run 6：progress 指向不存在目录 → 警告后降级继续" {
        $job = [guid]::NewGuid().ToString("N")
        $outDir = Join-Path $work "out-image-6"
        $badProg = Join-Path $work "no-such-dir-6" "progress.jsonl"
        $res = Join-Path $work "i6-result.json"
        $cancel = Join-Path $work "i6-cancel.flag"
        $run = Invoke-Engine $script:ImageScript @(
            "-InputPath", $inImage, "-OutputPath", $outDir, "-LogDirectory", (Join-Path $outDir "_logs"), "-Profile", "photo", "-Recursive",
            "-VipsPath", $script:Vips, "-ExitWithCode",
            "-QueueJobId", $job, "-QueueProgressPath", $badProg, "-QueueResultPath", $res, "-CancelFilePath", $cancel)
        Add-Result "Run 6" "降级继续退出码" "exit=0" "exit=$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })

        $r = Get-ResultJson -Path $res
        $ok = $null -ne $r -and "$($r.status)" -eq "completed"
        Add-Result "Run 6" "result 正常写出" "status=completed" $(if ($r) { "status=$($r.status)" } else { "(不存在)" }) $(if ($ok) { "PASS" } else { "FAIL" })

        $logDir = Join-Path $outDir "_logs"
        $events = @(Get-ChildItem -LiteralPath $logDir -Filter "events-image-*.jsonl" -ErrorAction SilentlyContinue)
        $text = ""
        foreach ($f in $events) { $text += (Get-Content -LiteralPath $f.FullName -Raw) }
        Add-Result "Run 6" "警告事件 queue-progress-write-failed" "事件存在" $(if ($text -match "queue-progress-write-failed") { "存在" } else { "缺失" }) $(if ($text -match "queue-progress-write-failed") { "PASS" } else { "FAIL" })
    }

    # ------------------------------------------------------------------ Run 7
    Test-Case "Run 7：result 写失败 → 退出码仍反映真实结果" {
        $job = [guid]::NewGuid().ToString("N")
        $outDir = Join-Path $work "out-video-7"
        $prog = Join-Path $work "v7-progress.jsonl"
        $badRes = Join-Path $work "no-such-dir-7" "result.json"
        $cancel = Join-Path $work "v7-cancel.flag"
        $run = Invoke-Engine $script:VideoScript @(
            "-InputPath", $inVideo, "-OutputPath", $outDir, "-LogDirectory", (Join-Path $outDir "_logs"), "-ExitWithCode",
            "-QueueJobId", $job, "-QueueProgressPath", $prog, "-QueueResultPath", $badRes, "-CancelFilePath", $cancel)
        Add-Result "Run 7" "真实退出码不受影响" "exit=0" "exit=$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })

        $outputs = @(Get-ChildItem -LiteralPath $outDir -Recurse -Filter "*.mp4" -ErrorAction SilentlyContinue | Where-Object Name -like "*.hevc.*")
        Add-Result "Run 7" "产物正常发布" "2 个输出" "$($outputs.Count) 个输出" $(if ($outputs.Count -eq 2) { "PASS" } else { "FAIL" })

        # result 写失败必须留痕：视频批次事件落在 <OutputPath>\_logs\events-*.jsonl
        $evFiles = @(Get-ChildItem -LiteralPath (Join-Path $outDir "_logs") -Filter "events-*.jsonl" -ErrorAction SilentlyContinue)
        $evText = if ($evFiles.Count -gt 0) { [IO.File]::ReadAllText($evFiles[0].FullName) } else { "" }
        Add-Result "Run 7" "result 写失败事件留痕" "含 queue-result-write-failed" $(if ($evText -match "queue-result-write-failed") { "已记录" } else { "未记录（事件文件 $($evFiles.Count) 个）" }) $(if ($evText -match "queue-result-write-failed") { "PASS" } else { "FAIL" })
    }

    # ------------------------------------------------------------------ Run 8
    Test-Case "Run 8：音频引擎 -InputListPath（V3.25.0 列表模式 + result files[]）" {
        $job = [guid]::NewGuid().ToString("N")
        $outDir = Join-Path $work "out-audio-8"
        $prog = Join-Path $work "a8-progress.jsonl"
        $res = Join-Path $work "a8-result.json"
        $cancel = Join-Path $work "a8-cancel.flag"
        $list = Join-Path $work "a8-inputlist.txt"
        $first = Join-Path $inAudio "a1.wav"
        $second = Join-Path $inAudio "a2.wav"
        # 注释行、空行与重复条目都必须被忽略：最终仍然只处理 2 个文件。
        [IO.File]::WriteAllText($list, ("# 注释行`n" + $first + "`n`n" + $second + "`n" + $first + "`n"), [Text.UTF8Encoding]::new($false))
        $run = Invoke-Engine $script:AudioScript @(
            "-InputListPath", $list, "-OutputPath", $outDir, "-ExitWithCode",
            "-QueueJobId", $job, "-QueueProgressPath", $prog, "-QueueResultPath", $res, "-CancelFilePath", $cancel)
        Add-Result "Run 8" "退出码" "exit=0" "exit=$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })

        $r = Get-ResultJson -Path $res
        $ok = $null -ne $r -and "$($r.status)" -eq "completed" -and [int]$r.exitCode -eq 0 -and "$($r.jobId)" -eq $job
        Add-Result "Run 8" "result JSON" "status=completed exitCode=0 jobId 一致" $(if ($r) { "status=$($r.status) exitCode=$($r.exitCode)" } else { "(不存在)" }) $(if ($ok) { "PASS" } else { "FAIL" })

        $files = if ($null -ne $r -and $r.PSObject.Properties.Name -contains "files") { @($r.files) } else { @() }
        $badFiles = @($files | Where-Object { "$($_.status)" -notin @("COMPLETED", "SUCCESS", "PLANNED") })
        $filesOk = $files.Count -eq 2 -and $badFiles.Count -eq 0
        Add-Result "Run 8" "result files[] 逐文件结果" "2 条且均为完成类状态" "$($files.Count) 条：$((@($files) | ForEach-Object { $_.status }) -join ',')" $(if ($filesOk) { "PASS" } else { "FAIL" })

        $outputs = @(Get-ChildItem -LiteralPath $outDir -Recurse -Filter "*.flac" -ErrorAction SilentlyContinue)
        Add-Result "Run 8" "列表模式产物" "2 个输出" "$($outputs.Count) 个输出" $(if ($outputs.Count -eq 2) { "PASS" } else { "FAIL" })
    }

    # ------------------------------------------------------------------ Run 9
    Test-Case "Run 9：-InputPath 与 -InputListPath 互斥（V3.25.0）" {
        $list = Join-Path $work "a9-inputlist.txt"
        [IO.File]::WriteAllText($list, ((Join-Path $inAudio "a1.wav") + "`n"), [Text.UTF8Encoding]::new($false))

        $both = Invoke-Engine $script:AudioScript @(
            "-InputPath", $inAudio, "-InputListPath", $list, "-OutputPath", (Join-Path $work "out-audio-9"), "-ExitWithCode")
        $bothOk = $both.ExitCode -ne 0 -and $both.Output -match "必须且只能"
        Add-Result "Run 9" "两个参数同时给" "非 0 退出 + 报『必须且只能』" "exit=$($both.ExitCode)" $(if ($bothOk) { "PASS" } else { "FAIL" })

        $none = Invoke-Engine $script:AudioScript @("-OutputPath", (Join-Path $work "out-audio-9b"), "-ExitWithCode")
        $noneOk = $none.ExitCode -ne 0 -and $none.Output -match "必须且只能"
        Add-Result "Run 9" "两个参数都不给" "非 0 退出 + 报『必须且只能』" "exit=$($none.ExitCode)" $(if ($noneOk) { "PASS" } else { "FAIL" })
    }

    # ------------------------------------------------------------------ Run 10
    Test-Case "Run 10：-MirrorRoot 钉住镜像根（V3.25.1，产物路径与分组无关）" {
        # 目录结构：in-mirror\a1.wav 与 in-mirror\sub\b1.wav —— 只把 sub\b1.wav 单独跑会落到
        # out\b1.archive.flac；有 -MirrorRoot 时必须落到 out\sub\b1.archive.flac，与同批跑等其他文件时一致。
        $mirrorIn = Join-Path $work "in-mirror"
        New-AudioMaterial -Dir $mirrorIn -Count 1 -Seconds 1
        $subDir = Join-Path $mirrorIn "sub"
        New-AudioMaterial -Dir $subDir -Count 1 -Seconds 1
        $subWav = Join-Path $subDir "a1.wav"
        $rootWav = Join-Path $mirrorIn "a1.wav"

        $listBoth = Join-Path $work "m10-both.txt"
        [IO.File]::WriteAllText($listBoth, ($rootWav + "`n" + $subWav + "`n"), [Text.UTF8Encoding]::new($false))
        $listSub = Join-Path $work "m10-sub.txt"
        [IO.File]::WriteAllText($listSub, ($subWav + "`n"), [Text.UTF8Encoding]::new($false))

        $outBoth = Join-Path $work "out-mirror-both"
        $both = Invoke-Engine $script:AudioScript @(
            "-InputListPath", $listBoth, "-MirrorRoot", $mirrorIn, "-OutputPath", $outBoth, "-ExitWithCode")
        $nestedOut = Join-Path $outBoth "sub\a1.archive.flac"
        $rootOut = Join-Path $outBoth "a1.archive.flac"
        $bothOk = $both.ExitCode -eq 0 -and (Test-Path -LiteralPath $nestedOut) -and (Test-Path -LiteralPath $rootOut)
        Add-Result "Run 10" "同批两个文件（含子目录）" "out\a1.archive.flac + out\sub\a1.archive.flac" "exit=$($both.ExitCode) 嵌套产物=$(Test-Path -LiteralPath $nestedOut)" $(if ($bothOk) { "PASS" } else { "FAIL" })

        $outSub = Join-Path $work "out-mirror-sub"
        $single = Invoke-Engine $script:AudioScript @(
            "-InputListPath", $listSub, "-MirrorRoot", $mirrorIn, "-OutputPath", $outSub, "-ExitWithCode")
        $singleNested = Join-Path $outSub "sub\a1.archive.flac"
        $singleOk = $single.ExitCode -eq 0 -and (Test-Path -LiteralPath $singleNested)
        Add-Result "Run 10" "单独跑子目录文件" "仍落 out\sub\a1.archive.flac（不落到 out 根）" "exit=$($single.ExitCode) 路径=$(if ($singleOk) { 'sub\a1.archive.flac' } else { (Get-ChildItem -LiteralPath $outSub -Recurse -Filter '*.flac' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName.Substring($outSub.Length + 1) }) -join ',' })" $(if ($singleOk) { "PASS" } else { "FAIL" })

        $outAuto = Join-Path $work "out-mirror-auto"
        $auto = Invoke-Engine $script:AudioScript @(
            "-InputListPath", $listSub, "-OutputPath", $outAuto, "-ExitWithCode")
        $autoFlat = Join-Path $outAuto "a1.archive.flac"
        $autoOk = $auto.ExitCode -eq 0 -and (Test-Path -LiteralPath $autoFlat) -and -not (Test-Path -LiteralPath (Join-Path $outAuto "sub\a1.archive.flac"))
        Add-Result "Run 10" "不给 -MirrorRoot 时仍按自动根" "单文件自动根 -> out\a1.archive.flac（对照组）" "exit=$($auto.ExitCode) 扁平产物=$(Test-Path -LiteralPath $autoFlat)" $(if ($autoOk) { "PASS" } else { "FAIL" })

        $badRoot = Invoke-Engine $script:AudioScript @(
            "-InputListPath", $listBoth, "-MirrorRoot", (Join-Path $work "not-an-ancestor"), "-OutputPath", (Join-Path $work "out-mirror-bad"), "-ExitWithCode")
        $badOk = $badRoot.ExitCode -ne 0 -and $badRoot.Output -match "必须是列表里每个条目的父目录"
        Add-Result "Run 10" "根不是条目的祖先" "非 0 退出 + 报『必须是列表里每个条目的父目录』" "exit=$($badRoot.ExitCode)" $(if ($badOk) { "PASS" } else { "FAIL" })

        $dirMode = Invoke-Engine $script:AudioScript @(
            "-InputPath", $mirrorIn, "-MirrorRoot", $mirrorIn, "-OutputPath", (Join-Path $work "out-mirror-dir"), "-ExitWithCode")
        $dirOk = $dirMode.ExitCode -ne 0 -and $dirMode.Output -match "只在 -InputListPath 下生效"
        Add-Result "Run 10" "目录模式传 -MirrorRoot" "非 0 退出 + 报『只在 -InputListPath 下生效』" "exit=$($dirMode.ExitCode)" $(if ($dirOk) { "PASS" } else { "FAIL" })
    }
}
finally {
    $pass = @($script:Results | Where-Object Verdict -eq "PASS").Count
    $fail = @($script:Results | Where-Object Verdict -eq "FAIL").Count
    Write-Host ""
    Write-Host ("队列机器接口测试：PASS {0} / FAIL {1}（共 {2} 项）" -f $pass, $fail, $script:Results.Count)
    if (-not $KeepArtifacts -and (Test-Path -LiteralPath $work)) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($fail -gt 0) { exit 1 } else { exit 0 }
}
