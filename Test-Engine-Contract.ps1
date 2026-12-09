#Requires -Version 7.0
# TEST-COUNT: 42
<#
.SYNOPSIS
    引擎机器接口契约头的回归（V3.29.54，R3/§4.6）：三个引擎的 progress 每行与 result 顶层都带
    schemaVersion 与 engine。

.DESCRIPTION
    队列要靠这两个字段判断"这份结果是谁给的、按哪版口径读"。缺了它们，队列只能猜：

      - 旧引擎（V3.29.53 及更早）没有这两个字段，队列按 v0 兼容（记 contract-legacy）；
      - 主版本更高或 engine 与组类型对不上，则这一段不入账（判失败并写明原因）。

    本脚本对三个引擎各跑三遍，直接从引擎写出的文件读字段，不经过队列：

      1. 首跑：result 必须是 SUCCESS 且带 schemaVersion=1 / engine=<名字>；
         progress 每一行都要带这两项（逐行检查，不是只看第一行）。
      2. 再跑一遍：result 判 SKIPPED_EXISTS —— 跳过路径也必须带契约头，
         否则"续跑复用"会被队列当成旧引擎。
      3. 坏输入（把文本改成媒体扩展名）：引擎报失败时写的 result 同样要带契约头，
         否则失败段会被当成"认不得的结果"再套一层失败原因。

    取消路径（退出码 90）只由队列写取消文件触发（SelfTest 的 E4 覆盖），不在本脚本里。

.PARAMETER WorkDirectory
    临时工作目录（默认在系统临时目录下新建，结束后删除）。

.EXAMPLE
    .\Test-Engine-Contract.ps1

.EXAMPLE
    .\Test-Engine-Contract.ps1 -KeepArtifacts
#>
[CmdletBinding()]
param(
    [string]$WorkDirectory = "",
    [switch]$KeepArtifacts
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$script:Failures = 0
function Assert-True([bool]$Condition, [string]$Message) {
    if ($Condition) {
        Write-Host "  [PASS] $Message"
    } else {
        Write-Host "  [FAIL] $Message" -ForegroundColor Red
        $script:Failures++
    }
}

$pwsh = (Get-Command pwsh -ErrorAction Stop).Source
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$vips = (Get-Command vips.exe -ErrorAction SilentlyContinue)
if (-not $vips) { throw "找不到 vips.exe：图片引擎用例需要它（见 docs/IMAGE-FORMAT-POLICY.md §1）。" }

if ([string]::IsNullOrWhiteSpace($WorkDirectory)) {
    $WorkDirectory = Join-Path ([IO.Path]::GetTempPath()) ("fbe-engine-contract-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + "-" + ([guid]::NewGuid().ToString('N').Substring(0, 6)))
}
New-Item -ItemType Directory -Path $WorkDirectory -Force | Out-Null
$WorkDirectory = (Resolve-Path -LiteralPath $WorkDirectory).Path

$expectedVersion = 1

function Invoke-Engine {
    param([string]$Script, [string[]]$EngineArgs)
    $all = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PSScriptRoot $Script)) + $EngineArgs
    $out = & $pwsh @all 2>&1 | Out-String
    return [pscustomobject]@{ Output = $out; ExitCode = $LASTEXITCODE }
}

# result.json 读成对象（读不到返回 $null，交给断言判失败并报出来）
function Read-Result([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try { return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json) } catch { return $null }
}

# progress.jsonl 逐行解析：返回 (行数, 坏行数, 第一行有无字段)
function Measure-Progress([string]$Path, [string]$EngineName) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return [pscustomobject]@{ Lines = 0; Bad = 0; Sample = '(文件不存在)' }
    }
    $lines = 0; $bad = 0; $sample = ''
    foreach ($raw in [IO.File]::ReadAllLines($Path)) {
        if ([string]::IsNullOrWhiteSpace($raw) -or -not $raw.TrimStart().StartsWith('{')) { continue }
        $lines++
        try { $o = $raw | ConvertFrom-Json } catch { $bad++; continue }
        $sv = $null; $en = $null
        if ($o.PSObject.Properties.Name -contains 'schemaVersion') { $sv = [int]$o.schemaVersion }
        if ($o.PSObject.Properties.Name -contains 'engine') { $en = [string]$o.engine }
        if ($sample -eq '') { $sample = "schemaVersion=$sv engine=$en" }
        if ($sv -ne $expectedVersion -or $en -ne $EngineName) { $bad++ }
    }
    return [pscustomobject]@{ Lines = $lines; Bad = $bad; Sample = $sample }
}

function Get-FirstFileStatus($Result) {
    # 批次 status 是 completed/failed 这种粗口径（跳过也算 completed，退出码 0）；
    # 每文件结局在 files[0].status。契约测试要断的是后者。
    if ($null -eq $Result) { return '' }
    if (-not ($Result.PSObject.Properties.Name -contains 'files')) { return '' }
    $files = @($Result.files)
    if ($files.Count -eq 0) { return '' }
    return [string]$files[0].status
}

function Test-EngineContract {
    param(
        [string]$Name,          # 显示名（视频 / 图片 / 音频）
        [string]$Script,
        [string]$EngineField,   # 引擎写进 result 的值：video / audio / image
        [string]$Product,       # 首跑应产出的产物路径
        [string]$ExpectedSkip,  # 第二次运行应给出的跳过状态
        [scriptblock]$ArgumentBuilder
    )

    Write-Host "== $Name =="
    $root = Join-Path $WorkDirectory ($EngineField + '-run')
    New-Item -ItemType Directory -Path $root -Force | Out-Null

    # 1) 首跑：成功路径
    $p1 = Join-Path $root 'run1.progress.jsonl'
    $r1 = Join-Path $root 'run1.result.json'
    $first = Invoke-Engine $Script (& $ArgumentBuilder $root $p1 $r1)
    $result1 = Read-Result $r1
    Assert-True (Test-Path -LiteralPath $Product -PathType Leaf) "$Name :: 首跑产出产物"
    Assert-True ($null -ne $result1) "$Name :: 首跑写出 result.json"
    if ($result1) {
        Assert-True ([int]$result1.schemaVersion -eq $expectedVersion) "$Name :: result.schemaVersion=$expectedVersion（实际 $($result1.schemaVersion)）"
        Assert-True ([string]$result1.engine -eq $EngineField) "$Name :: result.engine=$EngineField（实际 $($result1.engine)）"
        $status1 = Get-FirstFileStatus $result1
        # 音频引擎的逐文件成功口径是 COMPLETED（视频/图片是 SUCCESS），两者都算"成功"。
        Assert-True ($status1 -in @('SUCCESS', 'COMPLETED')) "$Name :: 首跑逐文件 status=SUCCESS/COMPLETED（实际 $status1，批次 $($result1.status)，exit=$($first.ExitCode)）"
    }
    $prog1 = Measure-Progress $p1 $EngineField
    Assert-True ($prog1.Lines -gt 0) "$Name :: 首跑写了 progress 行（$($prog1.Lines) 行）"
    Assert-True ($prog1.Bad -eq 0) "$Name :: 首跑 progress 每行都带 schemaVersion=1 / engine=$EngineField（坏 $($prog1.Bad) / 共 $($prog1.Lines)，首行 $($prog1.Sample)）"

    # 2) 再跑：跳过路径
    $p2 = Join-Path $root 'run2.progress.jsonl'
    $r2 = Join-Path $root 'run2.result.json'
    $second = Invoke-Engine $Script (& $ArgumentBuilder $root $p2 $r2)
    $result2 = Read-Result $r2
    Assert-True ($null -ne $result2) "$Name :: 第二次运行写出 result.json"
    if ($result2) {
        Assert-True ([int]$result2.schemaVersion -eq $expectedVersion -and [string]$result2.engine -eq $EngineField) `
            "$Name :: 跳过路径的 result 也带契约头（schemaVersion=$($result2.schemaVersion) engine=$($result2.engine)）"
        $status2 = Get-FirstFileStatus $result2
        Assert-True ($status2 -eq $ExpectedSkip) "$Name :: 第二次逐文件 status=$ExpectedSkip（实际 $status2）"
    }
    $prog2 = Measure-Progress $p2 $EngineField
    Assert-True ($prog2.Lines -gt 0 -and $prog2.Bad -eq 0) `
        "$Name :: 跳过路径的 progress 每行也带契约头（坏 $($prog2.Bad) / 共 $($prog2.Lines)）"

    # 3) 坏输入：失败路径
    $p3 = Join-Path $root 'run3.progress.jsonl'
    $r3 = Join-Path $root 'run3.result.json'
    $badDir = Join-Path $root 'bad-src'
    New-Item -ItemType Directory -Path $badDir -Force | Out-Null
    $third = Invoke-Engine $Script (& $ArgumentBuilder $root $p3 $r3 $badDir)
    $result3 = Read-Result $r3
    Assert-True ($null -ne $result3) "$Name :: 坏输入也写出 result.json（不是只在成功时写）"
    if ($result3) {
        Assert-True ([int]$result3.schemaVersion -eq $expectedVersion -and [string]$result3.engine -eq $EngineField) `
            "$Name :: 失败路径的 result 也带契约头（schemaVersion=$($result3.schemaVersion) engine=$($result3.engine)）"
        $status3 = Get-FirstFileStatus $result3
        Assert-True ($status3 -ne '' -and $status3 -ne 'SUCCESS') "$Name :: 坏输入不报 SUCCESS（实际 $($status3 -replace '^$','(无 files)')，批次 $($result3.status)，exit=$($third.ExitCode)）"
    }
}

try {
    # --- 视频 ---
    $videoSrc = Join-Path $WorkDirectory 'video-src'
    New-Item -ItemType Directory -Path $videoSrc -Force | Out-Null
    & $ffmpeg -v error -f lavfi -i 'testsrc2=size=320x240:rate=15' -t 2 -c:v libx264 -preset ultrafast -pix_fmt yuv420p (Join-Path $videoSrc 'a.mp4') -y
    $videoProduct = Join-Path $videoSrc 'a.hevc.mp4'
    Test-EngineContract -Name '视频' -Script 'Compress-Video.ps1' -EngineField 'video' -Product $videoProduct -ExpectedSkip 'SKIPPED_EXISTS' -ArgumentBuilder {
        param($root, $progress, $result, $badDir)
        # 坏输入走独立目录：把文本文件改成 .mp4，引擎应在探针阶段报失败而不是假装成功。
        $inputDir = if ($badDir) {
            Set-Content -LiteralPath (Join-Path $badDir 'broken.mp4') -Value 'not a video' -Encoding utf8NoBOM
            $badDir
        } else { $videoSrc }
        @('-InputPath', $inputDir, '-OutputMode', 'source', '-Encoder', 'x265', '-CRF', '34', '-Preset', 'ultrafast',
          '-MinGainPercent', '0', '-EstimateSampleSeconds', '0', '-NoProgress',
          '-LogDirectory', (Join-Path $root 'logs'), '-ManifestDirectory', (Join-Path $root 'manifests'),
          '-QueueJobId', ('contract-' + [guid]::NewGuid().ToString('N').Substring(0, 8)),
          '-QueueProgressPath', $progress, '-QueueResultPath', $result)
    }

    # --- 图片 ---
    $imageSrc = Join-Path $WorkDirectory 'image-src'
    New-Item -ItemType Directory -Path $imageSrc -Force | Out-Null
    & $ffmpeg -v error -f lavfi -i 'testsrc2=size=1200x900' -frames:v 1 -q:v 2 (Join-Path $imageSrc 'a.jpg') -y
    $imageProduct = Join-Path $WorkDirectory 'image-out\a.jpg'
    Test-EngineContract -Name '图片' -Script 'Compress-Image.ps1' -EngineField 'image' -Product $imageProduct -ExpectedSkip 'SKIPPED_EXISTS' -ArgumentBuilder {
        param($root, $progress, $result, $badDir)
        $inputDir = if ($badDir) {
            Set-Content -LiteralPath (Join-Path $badDir 'broken.png') -Value 'not an image' -Encoding utf8NoBOM
            $badDir
        } else { $imageSrc }
        @('-InputPath', $inputDir, '-OutputPath', (Join-Path $WorkDirectory 'image-out'), '-Profile', 'photo',
          '-VipsPath', 'D:\Tools\vips', '-LogDirectory', (Join-Path $root 'logs'),
          '-ManifestDirectory', (Join-Path $root 'manifests'),
          '-QueueJobId', ('contract-' + [guid]::NewGuid().ToString('N').Substring(0, 8)),
          '-QueueProgressPath', $progress, '-QueueResultPath', $result)
    }

    # --- 音频 ---
    $audioSrc = Join-Path $WorkDirectory 'audio-src'
    New-Item -ItemType Directory -Path $audioSrc -Force | Out-Null
    # 源用 WAV：archive 预设就是 FLAC，FLAC 源会被判 SKIPPED_ALREADY_OPTIMAL，跳过用例的 status 就不是 SKIPPED_EXISTS。
    & $ffmpeg -v error -f lavfi -i 'sine=frequency=440:duration=2' (Join-Path $audioSrc 'a.wav') -y
    $audioProduct = Join-Path $audioSrc 'a.archive.flac'
    Test-EngineContract -Name '音频' -Script 'Compress-Audio.ps1' -EngineField 'audio' -Product $audioProduct -ExpectedSkip 'SKIPPED_EXISTS' -ArgumentBuilder {
        param($root, $progress, $result, $badDir)
        $inputDir = if ($badDir) {
            Set-Content -LiteralPath (Join-Path $badDir 'broken.wav') -Value 'not audio' -Encoding utf8NoBOM
            $badDir
        } else { $audioSrc }
        @('-InputPath', $inputDir, '-OutputMode', 'source', '-Preset', 'archive',
          '-LogDir', (Join-Path $root 'logs'), '-ManifestDirectory', (Join-Path $root 'manifests'),
          '-QueueJobId', ('contract-' + [guid]::NewGuid().ToString('N').Substring(0, 8)),
          '-QueueProgressPath', $progress, '-QueueResultPath', $result)
    }

    if ($script:Failures -eq 0) {
        Write-Host ''
        Write-Host '引擎契约回归通过：三个引擎的成功 / 跳过 / 失败三条路径，result 与 progress 都带 schemaVersion=1 与 engine。' -ForegroundColor Green
    } else {
        Write-Host ''
        Write-Host "引擎契约回归失败：$($script:Failures) 项" -ForegroundColor Red
        exit 1
    }
} finally {
    if ($KeepArtifacts) {
        Write-Host "保留现场：$WorkDirectory"
    } else {
        Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }
}
