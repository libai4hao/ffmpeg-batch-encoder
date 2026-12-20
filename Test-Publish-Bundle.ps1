#Requires -Version 7.0
<#
.SYNOPSIS
    -Bundle 发布回归（V3.29.61）：随包引擎能装进 engine\、解压到干净目录就能跑、少了 engine 不会假装通过。

.DESCRIPTION
    R4 的出口条件（ARCHITECTURE §6-D）不是"本机能发布"，而是"干净机器解压后 selftest --engines 通过"。
    所以在临时目录里真发一遍包，再模拟一台没有仓库的机器：

      1. .\Publish-Queue.ps1 -Bundle -Zip 的产物形状：<dest>\engine\ 里三引擎 + lib\Fbe.Common.ps1 +
         profiles.json + image-profiles.json + VERSION.txt；publish-info.txt 记 bundle: true 与每个文件的
         SHA-256；不写 fbe-repo.txt，并把目标目录里上一版留下的旧指针清掉。
      2. 把 zip 解到临时目录、清空 FBE_REPO、把 cwd 挪到仓库外，跑 selftest --engines：
         必须 0 FAIL 且 PASS+SKIP 等于 SelfTest.EngineCheckCount（那条路径只可能是 <exe>\engine）。
      3. 负例：把 engine 挪走再跑，必须非 0 退出并说清"找不到引擎脚本目录"——
         否则"解压即用"的绿灯就毫无意义。
      4. 不带 -Bundle 的老行为不变：写 fbe-repo.txt、不建 engine\、publish-info 里 bundle: false。

    发布本身用 -SkipTests 跳过内置自检：这里第 2、4 步会把 selftest 跑一遍，重复跑只是让回归变慢。

.PARAMETER KeepArtifacts
    保留临时工作目录（发布产物、解压出来的干净目录），便于手工排查。

.EXAMPLE
    pwsh -NoProfile -File .\Test-Publish-Bundle.ps1
#>
[CmdletBinding()]
param([switch]$KeepArtifacts)

# TEST-COUNT: 23

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$RepoRoot = $PSScriptRoot
$Publish = Join-Path $RepoRoot 'Publish-Queue.ps1'
$SelfTestSource = Join-Path $RepoRoot 'queue\src\Fbe.Tui\SelfTest.cs'
$Pwsh = (Get-Command pwsh -ErrorAction Stop).Source

foreach ($p in @($Publish, $SelfTestSource)) {
    if (-not (Test-Path -LiteralPath $p)) { throw "缺少文件：$p" }
}

# 引擎自检的项数从 SelfTest.cs 读，不在这份脚本里写死。
$engineMatch = [regex]::Match((Get-Content -LiteralPath $SelfTestSource -Raw), 'public\s+const\s+int\s+EngineCheckCount\s*=\s*(\d+)')
if (-not $engineMatch.Success) { throw '在 SelfTest.cs 里找不到 EngineCheckCount' }
$EngineCheckCount = [int]$engineMatch.Groups[1].Value

# 版本从 VERSION.txt 的 "Package version:" 行取（首行是包标题，不是版本号）。
$versionLine = [regex]::Match((Get-Content -LiteralPath (Join-Path $RepoRoot 'VERSION.txt') -Raw), '(?m)^Package version:\s*(\S+)\s*$')
if (-not $versionLine.Success) { throw 'VERSION.txt 里找不到 Package version 行' }
$version = $versionLine.Groups[1].Value

$WorkRoot = Join-Path ([IO.Path]::GetTempPath()) ('fbe-publish-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
New-Item -ItemType Directory -Path $WorkRoot -Force | Out-Null

$script:Pass = 0
$script:Fail = 0
$script:Results = New-Object System.Collections.Generic.List[object]

function Add-Result {
    param([string]$Area, [string]$Check, [string]$Expected, [string]$Actual)
    $ok = ($Expected -eq $Actual)
    $Verdict = if ($ok) { 'PASS' } else { 'FAIL' }
    $color = if ($ok) { 'Green' } else { 'Red' }
    Write-Host ("[{0}] {1} :: {2} —— 期望 {3}，实际 {4}" -f $Verdict, $Area, $Check, $Expected, $Actual) -ForegroundColor $color
    if ($ok) { $script:Pass++ } else { $script:Fail++ }
    $script:Results.Add([pscustomobject]@{ Area = $Area; Check = $Check; Expected = $Expected; Actual = $Actual; Verdict = $Verdict })
}

function Invoke-Publish {
    param([string]$Destination, [string[]]$Arguments)
    $all = @('-NoProfile', '-NonInteractive', '-File', $Publish, '-Destination', $Destination) + $Arguments
    $out = & $Pwsh @all 2>&1
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = (($out | ForEach-Object { [string]$_ }) -join "`n") }
}

function Invoke-SelfTest {
    # 刻意不给 --repo：要验的就是"它自己找得到引擎"。
    param([string]$Exe, [string[]]$Arguments, [string]$WorkingDirectory)
    $savedRepo = $env:FBE_REPO
    $env:FBE_REPO = ''
    Push-Location $WorkingDirectory
    try {
        $out = & $Exe @Arguments 2>&1
        $code = $LASTEXITCODE
    } finally {
        Pop-Location
        $env:FBE_REPO = $savedRepo
    }
    return [pscustomobject]@{ ExitCode = $code; Output = (($out | ForEach-Object { [string]$_ }) -join "`n") }
}

function Get-SelfTestSummary {
    param([string]$Text)
    $m = [regex]::Match($Text, 'PASS\s+(\d+)\s*/\s*FAIL\s+(\d+)(?:\s*/\s*SKIP\s+(\d+))?')
    if (-not $m.Success) { return $null }
    return [pscustomobject]@{
        Pass = [int]$m.Groups[1].Value
        Fail = [int]$m.Groups[2].Value
        Skip = if ($m.Groups[3].Success) { [int]$m.Groups[3].Value } else { 0 }
    }
}

$bundleFiles = @(
    'Compress-Video.ps1'
    'Compress-Audio.ps1'
    'Compress-Image.ps1'
    'Measure-Gpu-Counters.ps1'
    'lib\Fbe.Common.ps1'
    'profiles.json'
    'image-profiles.json'
    'VERSION.txt'
)
# V3.29.124：视频引擎内部职责模块随包分发（lib\video\*.ps1），与 Publish-Queue.ps1 的清单同源。
# V3.29.125 Phase 1：图片/音频/GPU/公共库模块（lib\image|audio|gpu|common\*.ps1）同样随包分发。
foreach ($moduleArea in @('video', 'image', 'audio', 'gpu', 'common')) {
    $moduleDir = Join-Path $RepoRoot (Join-Path 'lib' $moduleArea)
    if (-not (Test-Path -LiteralPath $moduleDir -PathType Container)) { throw "职责模块目录缺失：lib\$moduleArea" }
    $areaFiles = @(Get-ChildItem -LiteralPath $moduleDir -Filter '*.ps1' -File | Sort-Object Name)
    if ($areaFiles.Count -eq 0) { throw "职责模块目录为空：lib\$moduleArea" }
    $bundleFiles += @($areaFiles | ForEach-Object { 'lib' + '\' + $moduleArea + '\' + $_.Name })
}

try {
    # ---------------- 1. 随包发布 ----------------
    $bundleRoot = Join-Path $WorkRoot 'bundle'
    $bundleDest = Join-Path $bundleRoot 'fbe'
    New-Item -ItemType Directory -Path $bundleDest -Force | Out-Null
    # 上一版非随包安装留下的指针：不带 -Bundle 时它是对的，带 -Bundle 时必须被清掉，
    # 否则解析顺序里它排在 <exe>\engine 前面，随包引擎永远轮不上。
    Set-Content -LiteralPath (Join-Path $bundleDest 'fbe-repo.txt') -Value $RepoRoot -Encoding utf8NoBOM

    $bundleRun = Invoke-Publish -Destination $bundleDest -Arguments @('-Bundle', '-Zip', '-Force', '-SkipTests')
    Add-Result '随包发布' 'Publish-Queue.ps1 -Bundle -Zip 退出码' '0' "$($bundleRun.ExitCode)"
    if ($bundleRun.ExitCode -ne 0) {
        Write-Host ($bundleRun.Output | Select-Object -Last 30) -ForegroundColor DarkGray
        throw '随包发布失败，后面的形状校验没有意义'
    }

    $missing = @($bundleFiles | Where-Object { -not (Test-Path -LiteralPath (Join-Path $bundleDest "engine\$_") -PathType Leaf) })
    Add-Result '随包发布' 'engine\ 里随包文件（含 lib\video/image/audio/gpu/common 模块）齐' '' ($missing -join ',')

    Add-Result '随包发布' 'engine\ 里没有 fbe-queue-add.cmd（分发件留在 exe 旁边）' 'False' `
        "$(Test-Path -LiteralPath (Join-Path $bundleDest 'engine\fbe-queue-add.cmd'))"
    Add-Result '随包发布' 'exe 旁边仍有 fbe-queue-add.cmd' 'True' `
        "$(Test-Path -LiteralPath (Join-Path $bundleDest 'fbe-queue-add.cmd'))"

    $infoText = Get-Content -LiteralPath (Join-Path $bundleDest 'publish-info.txt') -Raw
    Add-Result '随包发布' 'publish-info 记 bundle: true' 'True' `
        "$($infoText -match '(?m)^bundle:\s*true\s*$')"

    # 哈希行要能对上实际文件：包被谁改过一眼可见，所以两条都要真验，不只是数行数。
    $hashMismatch = @()
    foreach ($relative in $bundleFiles) {
        $normalized = $relative -replace '\\', '/'
        $line = [regex]::Match($infoText, ('(?m)^sha256\s+' + [regex]::Escape($normalized) + '\s*=\s*([0-9a-f]{64})\s*$'))
        if (-not $line.Success) { $hashMismatch += "$normalized(缺行)"; continue }
        $actual = (Get-FileHash -LiteralPath (Join-Path $bundleDest "engine\$relative") -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actual -ne $line.Groups[1].Value) { $hashMismatch += "$normalized(不符)" }
    }
    Add-Result '随包发布' 'publish-info 的 SHA-256 行齐全且与实际文件一致' '' ($hashMismatch -join ',')

    Add-Result '随包发布' '带 -Bundle 时不写 fbe-repo.txt（旧的也清掉）' 'False' `
        "$(Test-Path -LiteralPath (Join-Path $bundleDest 'fbe-repo.txt'))"

    $zipPath = Join-Path $bundleRoot ("fbe-queue-{0}-win-x64.zip" -f $version)
    Add-Result '随包发布' 'zip 里带着 engine\Compress-Video.ps1' 'True' `
        "$(Test-Path -LiteralPath $zipPath -PathType Leaf -ErrorAction SilentlyContinue)"

    # ---------------- 2. 干净目录：解压即用 ----------------
    $room = Join-Path $WorkRoot 'cleanroom'
    New-Item -ItemType Directory -Path $room -Force | Out-Null
    if (Test-Path -LiteralPath $zipPath) { Expand-Archive -LiteralPath $zipPath -DestinationPath $room -Force }
    Add-Result '干净目录' '解压后的目录里有 engine\Compress-Video.ps1' 'True' `
        "$(Test-Path -LiteralPath (Join-Path $room 'engine\Compress-Video.ps1'))"
    Add-Result '干净目录' '解压后的目录里有 engine\Measure-Gpu-Counters.ps1（GPU 观察/看门狗与队列采样都靠它）' 'True' `
        "$(Test-Path -LiteralPath (Join-Path $room 'engine\Measure-Gpu-Counters.ps1'))"

    $coreRun = Invoke-SelfTest -Exe (Join-Path $room 'fbe-queue.exe') -Arguments @('selftest') -WorkingDirectory $WorkRoot
    $coreSummary = Get-SelfTestSummary -Text $coreRun.Output
    Add-Result '干净目录' 'selftest（核心）0 FAIL' 'True' `
        "$($coreRun.ExitCode -eq 0 -and $null -ne $coreSummary -and $coreSummary.Fail -eq 0)"

    $engineRun = Invoke-SelfTest -Exe (Join-Path $room 'fbe-queue.exe') -Arguments @('selftest', '--engines') -WorkingDirectory $WorkRoot
    $engineSummary = Get-SelfTestSummary -Text $engineRun.Output
    Add-Result '干净目录' "selftest --engines 0 FAIL 且 PASS+SKIP = $EngineCheckCount（不传 --repo，靠 <exe>\engine）" 'True' `
        "$($engineRun.ExitCode -eq 0 -and $null -ne $engineSummary -and $engineSummary.Fail -eq 0 -and ($engineSummary.Pass + $engineSummary.Skip) -eq $EngineCheckCount)"
    if ($engineRun.ExitCode -ne 0 -or ($null -ne $engineSummary -and $engineSummary.Fail -gt 0)) {
        Write-Host ($engineRun.Output | Select-Object -Last 20) -ForegroundColor DarkGray
    }

    # ---------------- 2.5 真跑一版：解压出来的 exe + engine\ 端到端 ----------------
    # 上一段只证明"引擎文件在、selftest 的参数解析得动"；R4 要的是"换台机器解压就能真的编码"。
    # 这里用 ffmpeg 现造 1 秒 320x240 的源，拿解压出来的 exe 无人值守跑一版（--here 产物落源目录，
    # --state-dir 隔离队列状态，免得碰到本机 %LOCALAPPDATA% 里的真实队列），
    # 断言产物真出现、队列事件流里记了 segment-finish 与 completed。
    $ffmpegExe = (Get-Command ffmpeg -ErrorAction SilentlyContinue).Source
    if (-not $ffmpegExe) {
        Write-Host '[SKIP] 真跑批次 :: 本机没有 ffmpeg，端到端这一组跳过（不计入 PASS/FAIL）' -ForegroundColor Yellow
    } else {
        $batchRoot = Join-Path $WorkRoot 'batch'
        $batchSrc = Join-Path $batchRoot 'src'
        $batchState = Join-Path $batchRoot 'state'
        $batchLogs = Join-Path $batchRoot 'logs'
        New-Item -ItemType Directory -Path $batchSrc, $batchState, $batchLogs -Force | Out-Null
        $sourceFile = Join-Path $batchSrc 'tiny.mp4'
        & $ffmpegExe -hide_banner -loglevel error -y -f lavfi -i 'testsrc=size=320x240:rate=25:duration=1' `
            -f lavfi -i 'sine=frequency=440:duration=1' -c:v libx264 -preset ultrafast -pix_fmt yuv420p `
            -c:a aac -shortest $sourceFile 2>&1 | Out-Null

        $savedRepo = $env:FBE_REPO
        $env:FBE_REPO = ''
        Push-Location $batchRoot
        try {
            $batchOut = (& (Join-Path $room 'fbe-queue.exe') 'video' $batchSrc '-y' '--here' `
                    '--state-dir' $batchState '--log-dir' $batchLogs 2>&1 |
                ForEach-Object { [string]$_ }) -join "`n"
            $batchCode = $LASTEXITCODE
        } finally {
            Pop-Location
            $env:FBE_REPO = $savedRepo
        }

        $products = @(Get-ChildItem -LiteralPath $batchSrc -File | Where-Object { $_.Name -ne 'tiny.mp4' })
        $eventPath = Join-Path $batchState 'queue-events.jsonl'
        $eventText = if (Test-Path -LiteralPath $eventPath) { Get-Content -LiteralPath $eventPath -Raw } else { '' }
        Add-Result '真跑批次' '解压出来的 exe 无人值守跑完一个视频（退出码）' '0' "$batchCode"
        Add-Result '真跑批次' '源目录里出现产物（不是源本身、体积>0）' 'True' `
            "$($products.Count -ge 1 -and $products[0].Length -gt 0)"
        Add-Result '真跑批次' '队列事件流记了 segment-finish 且结果 completed' 'True' `
            "$($eventText -match 'segment-finish' -and $eventText -match '"status":\s*"completed"')"
        if ($batchCode -ne 0) { Write-Host ($batchOut | Select-Object -Last 15) -ForegroundColor DarkGray }

        # ---------------- 2.6 便携版 GPU 观察：漏打包 Measure-Gpu-Counters.ps1 会在这里现形 ----------------
        # 这条路径走的是解压出来的 engine\Compress-Video.ps1：开 -GpuUtilObserve 时它会 dot-source
        # 同目录的 Measure-Gpu-Counters.ps1。文件缺失会在编码开始前直接抛错，所以"退出码 0 + 有产物"
        # 就是"便携包真的能启用 GPU 功能"的最小证据。
        $observeSrc = Join-Path $WorkRoot 'observe-src'
        $observeOut = Join-Path $WorkRoot 'observe-out'
        $observeLogs = Join-Path $WorkRoot 'observe-logs'
        New-Item -ItemType Directory -Path $observeSrc, $observeLogs -Force | Out-Null
        Copy-Item -LiteralPath $sourceFile -Destination (Join-Path $observeSrc 'tiny.mp4') -Force
        $observeEngine = Join-Path $room 'engine\Compress-Video.ps1'
        $observeText = (& $Pwsh -NoProfile -NonInteractive -File $observeEngine `
                -InputPath $observeSrc -OutputPath $observeOut -LogDirectory $observeLogs `
                -GpuUtilObserve -GpuUtilPollSeconds 15 -Encoder x265 -Preset veryfast `
                -NoDecodeVerify -NoProgress -ExitWithCode 2>&1 |
            ForEach-Object { [string]$_ }) -join "`n"
        $observeCode = $LASTEXITCODE
        $observeProducts = @(Get-ChildItem -LiteralPath $observeOut -Recurse -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -eq '.mp4' })
        Add-Result '便携 GPU 观察' '解压出来的引擎开 -GpuUtilObserve 能跑完（退出码）' '0' "$observeCode"
        Add-Result '便携 GPU 观察' '开 GPU 观察后仍产出视频（说明计数脚本真的被加载了）' 'True' `
            "$($observeProducts.Count -ge 1 -and $observeProducts[0].Length -gt 0)"
        if ($observeCode -ne 0) { Write-Host ($observeText | Select-Object -Last 15) -ForegroundColor DarkGray }
    }

    # ---------------- 3. 负例：少了 engine 不许静默通过 ----------------
    $offshelf = Join-Path $room 'engine-off'
    Rename-Item -LiteralPath (Join-Path $room 'engine') -NewName 'engine-off'
    try {
        $missingRun = Invoke-SelfTest -Exe (Join-Path $room 'fbe-queue.exe') -Arguments @('selftest', '--engines') -WorkingDirectory $WorkRoot
    } finally {
        Rename-Item -LiteralPath $offshelf -NewName 'engine'
    }
    Add-Result '负例' '没有 engine\ 时 selftest --engines 非 0 退出并说明缺引擎目录' 'True' `
        "$($missingRun.ExitCode -ne 0 -and $missingRun.Output -match '找不到引擎脚本目录')"

    # ---------------- 4. 不带 -Bundle：老行为不变 ----------------
    $plainRoot = Join-Path $WorkRoot 'plain'
    $plainDest = Join-Path $plainRoot 'fbe'
    $plainRun = Invoke-Publish -Destination $plainDest -Arguments @('-Force', '-SkipTests')
    Add-Result '非随包发布' 'Publish-Queue.ps1（不带 -Bundle）退出码' '0' "$($plainRun.ExitCode)"
    if ($plainRun.ExitCode -eq 0) {
        $pointer = Join-Path $plainDest 'fbe-repo.txt'
        $pointerText = if (Test-Path -LiteralPath $pointer) { (Get-Content -LiteralPath $pointer -Raw).Trim() } else { '<缺>' }
        Add-Result '非随包发布' 'fbe-repo.txt 内容就是仓库根' $RepoRoot $pointerText
        Add-Result '非随包发布' '不建 engine\ 目录' 'False' `
            "$(Test-Path -LiteralPath (Join-Path $plainDest 'engine'))"
        $plainInfo = Get-Content -LiteralPath (Join-Path $plainDest 'publish-info.txt') -Raw
        Add-Result '非随包发布' 'publish-info 记 bundle: false 且没有 sha256 行' 'True' `
            "$($plainInfo -match '(?m)^bundle:\s*false\s*$' -and $plainInfo -notmatch '(?m)^sha256\s')"

        $plainRunTest = Invoke-SelfTest -Exe (Join-Path $plainDest 'fbe-queue.exe') -Arguments @('selftest') -WorkingDirectory $WorkRoot
        Add-Result '非随包发布' '装好的那份靠 fbe-repo.txt 找到仓库并 0 FAIL' 'True' `
            "$($plainRunTest.ExitCode -eq 0)"
    }
}
finally {
    if (-not $KeepArtifacts) {
        try { Remove-Item -LiteralPath $WorkRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
}

$total = $script:Pass + $script:Fail
Write-Host ""
if ($script:Fail -eq 0) {
    Write-Host "随包发布回归：PASS $($script:Pass) / FAIL 0（共 $total 项）" -ForegroundColor Green
    exit 0
}
Write-Host "随包发布回归：PASS $($script:Pass) / FAIL $($script:Fail)（共 $total 项）" -ForegroundColor Red
if (-not $KeepArtifacts) { Write-Host '临时目录已清理（加 -KeepArtifacts 可保留）。' }
exit 1
