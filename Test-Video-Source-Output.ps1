#Requires -Version 7.0
# TEST-COUNT: 198
# Source-directory output + pre-encode ETA regression. Requires PowerShell 7 and FFmpeg with libx265.
[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("ffmpeg-batch-source-output-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
    [switch]$KeepWorkDirectory
)
Set-StrictMode -Version Latest
$checks = 0
$ErrorActionPreference = "Stop"
$ffmpeg = (Get-Command ffmpeg -ErrorAction Stop).Source
$ffprobe = (Get-Command ffprobe -ErrorAction Stop).Source
$compress = Join-Path $PSScriptRoot "Compress-Video.ps1"
if (-not (Test-Path -LiteralPath $compress -PathType Leaf)) { throw "找不到主程序：$compress" }
if (Test-Path -LiteralPath $WorkDirectory) {
    $checks++
    if (@(Get-ChildItem -LiteralPath $WorkDirectory -Force).Count -gt 0) { throw "测试目录必须为空：$WorkDirectory" }
} else { New-Item -ItemType Directory -Force -Path $WorkDirectory | Out-Null }
$WorkDirectory = (Resolve-Path -LiteralPath $WorkDirectory).Path
$sourceDir = Join-Path $WorkDirectory "source"
New-Item -ItemType Directory -Force -Path $sourceDir | Out-Null
$source = Join-Path $sourceDir "源视频.mp4"
$output = Join-Path $sourceDir "源视频.hevc.mp4"
$testOk = $false
try {
    # High-detail H.264 source should shrink substantially under HEVC CRF 34.
    & $ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i "testsrc2=size=640x360:rate=25:duration=12" -f lavfi -i "sine=frequency=440:duration=12" -c:v libx264 -preset veryfast -crf 12 -pix_fmt yuv420p -c:a aac -b:a 128k $source
    $checks++
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $source)) { throw "无法生成源样片" }
    $sourceHashBefore = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash
    $sourceBytesBefore = (Get-Item -LiteralPath $source).Length

    $summary = & $compress -InputPath $sourceDir -LogDirectory (Join-Path $sourceDir '_logs') -OutputMode source -Profile movie -Encoder x265 -CRF 34 -Preset ultrafast -MinGainPercent 0 -EstimateSampleSeconds 2 -NoProgress |
        Where-Object { $null -ne $_ -and $_.PSObject.Properties["kind"] -and $_.kind -eq "batch-summary" } | Select-Object -Last 1
    $checks++
    if (-not $summary) { throw "未返回 batch-summary" }
    $checks++
    if (-not (Test-Path -LiteralPath $output -PathType Leaf)) { throw "源目录输出文件不存在：$output" }
    $checks++
    if ((Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash -ne $sourceHashBefore) { throw "源文件内容被改动" }
    $checks++
    if ((Get-Item -LiteralPath $source).Length -ne $sourceBytesBefore) { throw "源文件大小被改动" }
    $checks++
    if (-not (Test-Path -LiteralPath ($output + ".ffmpeg-batch.json"))) { throw "输出清单 sidecar 不存在" }

    $report = Import-Csv -LiteralPath $summary.report | Select-Object -Last 1
    foreach ($column in @("EstimateSampleSeconds","EstimateSampleElapsedSeconds","EstimateRealtimeFactor","EstimatedEncodeSeconds","EstimatedOutputMB","EstimatedReductionPercent","EstimatedBatchRemainingSeconds","EstimatedBatchFinishAt")) {
        $checks++
        if ($null -eq $report.PSObject.Properties[$column]) { throw "CSV 缺少估时列：$column" }
    }
    $events = @(Get-Content -LiteralPath $summary.events | ForEach-Object { $_ | ConvertFrom-Json })
    $estimateEvent = @($events | Where-Object event -eq "encode-time-estimate")
    $checks++
    if ($estimateEvent.Count -lt 1) { throw "缺少 encode-time-estimate 事件" }
    $checks++
    if ([double]$report.EstimatedEncodeSeconds -le 0 -or [double]$report.EstimateRealtimeFactor -le 0) { throw "估时/倍速结果不合理" }

    # Second directory scan must not treat the generated *.hevc.mp4 file as a source.
    $summary2 = & $compress -InputPath $sourceDir -LogDirectory (Join-Path $sourceDir '_logs') -OutputMode source -Profile movie -Encoder x265 -CRF 34 -Preset ultrafast -MinGainPercent 0 -EstimateSampleSeconds 0 -NoProgress |
        Where-Object { $null -ne $_ -and $_.PSObject.Properties["kind"] -and $_.kind -eq "batch-summary" } | Select-Object -Last 1
    $checks++
    if ([int]$summary2.filesFound -ne 1) { throw "重复扫描把生成输出当成源文件，filesFound=$($summary2.filesFound)" }
    $rows2 = @(Import-Csv -LiteralPath $summary2.report)
    $checks++
    if ($rows2.Count -ne 1 -or $rows2[0].Status -ne "SKIPPED_EXISTS") { throw "第二次运行未正确识别现有输出：$($rows2[0].Status)" }

    # Explicit external output behaviour remains compatible, but source mode must reject an OutputPath.
    $reject = $false
    try { & $compress -InputPath $source -OutputMode source -OutputPath (Join-Path $WorkDirectory "external") -LogDirectory (Join-Path (Join-Path $WorkDirectory "external") '_logs') -Encoder x265 -NoProgress | Out-Null }
    catch { $reject = $_.Exception.Message -match "OutputMode source 与 -OutputPath 不能同时指定" }
    $checks++
    if (-not $reject) { throw "源目录模式未拒绝冲突的 OutputPath" }

    # An untracked existing sibling could be a genuine source named *.hevc.mp4, so source mode never
    # overwrites it — not even with -Overwrite. But it must be a per-file skip, not a batch veto
    # (V3.29.16): the rest of the batch still has to run.
    $collisionDir = Join-Path $WorkDirectory "source-collision"
    New-Item -ItemType Directory -Force -Path $collisionDir | Out-Null
    Copy-Item -LiteralPath $source -Destination (Join-Path $collisionDir "aaa.mp4")
    Copy-Item -LiteralPath $source -Destination (Join-Path $collisionDir "bbb.mp4")
    $collisionTarget = Join-Path $collisionDir "bbb.hevc.mp4"
    Copy-Item -LiteralPath $source -Destination $collisionTarget
    $collisionHash = (Get-FileHash -LiteralPath $collisionTarget -Algorithm SHA256).Hash
    $collisionSummary = & $compress -InputPath $collisionDir -LogDirectory (Join-Path $collisionDir '_logs') -OutputMode source -Encoder x265 -CRF 34 -Preset ultrafast -MinGainPercent 0 -EstimateSampleSeconds 0 -Overwrite -NoProgress |
        Where-Object { $null -ne $_ -and $_.PSObject.Properties["kind"] -and $_.kind -eq "batch-summary" } | Select-Object -Last 1
    $checks++
    if (-not $collisionSummary) { throw "无清单同名目标的批次没有返回 batch-summary（整批被拒了）" }
    $collisionRows = @(Import-Csv -LiteralPath $collisionSummary.report)
    $skippedRow = @($collisionRows | Where-Object { $_.Source -like "*bbb.mp4" })
    $encodedRow = @($collisionRows | Where-Object { $_.Source -like "*aaa.mp4" })
    $checks++
    if ($skippedRow.Count -ne 1 -or $skippedRow[0].Status -ne "SKIPPED_UNTRACKED_EXISTING") {
        throw "无清单的同名目标没有逐文件跳过：$($skippedRow[0].Status)"
    }
    $checks++
    if ($encodedRow.Count -ne 1 -or $encodedRow[0].Status -ne "SUCCESS") {
        throw "同批的其它文件被无清单目标拖住没编：$($encodedRow[0].Status)"
    }
    $checks++
    if ([int]$collisionSummary.exitCode -ne 1) { throw "无清单的同名目标应计入需处理（exitCode=1），实际 $($collisionSummary.exitCode)" }
    $checks++
    if ((Get-FileHash -LiteralPath $collisionTarget -Algorithm SHA256).Hash -ne $collisionHash) { throw "源目录模式覆盖了没有清单的既有文件" }

    # V3.29.17: -ReplaceUntracked is the explicit way past that skip — and the only one. It replaces the
    # untracked sibling through the normal temp-file + atomic replace path, writes a fresh provenance
    # manifest so the next run sees a tracked output, and never touches the source itself.
    $replaceSummary = & $compress -InputPath $collisionDir -LogDirectory (Join-Path $collisionDir '_logs') -OutputMode source -Encoder x265 -CRF 34 -Preset ultrafast -MinGainPercent 0 -EstimateSampleSeconds 0 -ReplaceUntracked -NoProgress |
        Where-Object { $null -ne $_ -and $_.PSObject.Properties["kind"] -and $_.kind -eq "batch-summary" } | Select-Object -Last 1
    $replaceRows = @(Import-Csv -LiteralPath $replaceSummary.report)
    $bbbRow = @($replaceRows | Where-Object { $_.Source -like "*bbb.mp4" })
    $checks++
    if ($bbbRow.Count -ne 1 -or $bbbRow[0].Status -ne "SUCCESS") {
        throw "-ReplaceUntracked 没有替换无清单产物：$($bbbRow[0].Status)"
    }
    $checks++
    if ((Get-FileHash -LiteralPath $collisionTarget -Algorithm SHA256).Hash -eq $collisionHash) { throw "-ReplaceUntracked 报成功但产物没变" }
    $checks++
    if (-not (Test-Path -LiteralPath ($collisionTarget + ".ffmpeg-batch.json") -PathType Leaf)) {
        throw "-ReplaceUntracked 替换后没有写回来源清单（下次会又变成无清单产物）"
    }
    $bbbSourceHash = (Get-FileHash -LiteralPath (Join-Path $collisionDir "bbb.mp4") -Algorithm SHA256).Hash
    $checks++
    if ($bbbSourceHash -ne (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash) { throw "-ReplaceUntracked 动了源文件" }
    $checks++
    if ([int]$replaceSummary.exitCode -ne 0) { throw "-ReplaceUntracked 全部成功后退出码应为 0，实际 $($replaceSummary.exitCode)" }

    # V3.29.16: a centralized manifest must be found by the next run (nothing is written beside the
    # product), and a lost / rotated manifest directory must degrade to a per-file skip instead of
    # "the whole batch is refused" — that was the failure mode when manifests moved under the log root.
    $centralDir = Join-Path $WorkDirectory "source-central"
    New-Item -ItemType Directory -Force -Path $centralDir | Out-Null
    Copy-Item -LiteralPath $source -Destination (Join-Path $centralDir "ccc.mp4")
    $centralProduct = Join-Path $centralDir "ccc.hevc.mp4"
    $manifestA = Join-Path $WorkDirectory "manifests-a"
    $manifestB = Join-Path $WorkDirectory "manifests-b"
    $centralCommon = @{
        InputPath = $centralDir; OutputMode = "source"; Encoder = "x265"; CRF = 34; Preset = "ultrafast"
        MinGainPercent = 0; EstimateSampleSeconds = 0; NoProgress = $true; LogDirectory = (Join-Path $centralDir '_logs')
    }
    function Get-BatchSummary($run) { $run | Where-Object { $null -ne $_ -and $_.PSObject.Properties["kind"] -and $_.kind -eq "batch-summary" } | Select-Object -Last 1 }
    $central1 = Get-BatchSummary (& $compress @centralCommon -ManifestDirectory $manifestA)
    $checks++
    if (-not (Test-Path -LiteralPath $centralProduct -PathType Leaf)) { throw "集中清单模式没有产出：$centralProduct" }
    $checks++
    if (Test-Path -LiteralPath ($centralProduct + ".ffmpeg-batch.json")) { throw "集中清单模式仍在产物旁写了 sidecar" }
    $centralManifests = @(Get-ChildItem -LiteralPath $manifestA -Filter "*.ffmpeg-batch.json" -File -ErrorAction SilentlyContinue)
    $checks++
    if ($centralManifests.Count -ne 1) { throw "集中清单目录应有 1 份清单，实际 $($centralManifests.Count)" }
    $centralHash = (Get-FileHash -LiteralPath $centralProduct -Algorithm SHA256).Hash

    $central2 = Get-BatchSummary (& $compress @centralCommon -ManifestDirectory $manifestA)
    $centralRow2 = @(Import-Csv -LiteralPath $central2.report)[0]
    $checks++
    if ($centralRow2.Status -ne "SKIPPED_EXISTS") { throw "集中清单没能按产物路径找回，续跑判 $($centralRow2.Status)" }

    $central3 = Get-BatchSummary (& $compress @centralCommon -ManifestDirectory $manifestB)
    $centralRow3 = @(Import-Csv -LiteralPath $central3.report)[0]
    $checks++
    if ($centralRow3.Status -ne "SKIPPED_UNTRACKED_EXISTING") { throw "换了清单目录后应逐文件跳过，实际 $($centralRow3.Status)" }
    $checks++
    if ([int]$central3.exitCode -ne 1) { throw "无清单的既有产物应计入需处理（exitCode=1），实际 $($central3.exitCode)" }
    $checks++
    if ((Get-FileHash -LiteralPath $centralProduct -Algorithm SHA256).Hash -ne $centralHash) { throw "换了清单目录后产物被重写" }

    # V3.29.51: 升级场景。V3.29.13 及更早把 sidecar 写在产物旁，队列升级后一律带 -ManifestDirectory。
    # 集中目录里没有这份清单时必须回退认产物旁的旧 sidecar，而不是把已有产物判成"无主"
    # （音频侧有 Run M 盯着，视频侧一直没有用例）。
    $legacyDir = Join-Path $WorkDirectory "manifest-legacy"
    New-Item -ItemType Directory -Force -Path $legacyDir | Out-Null
    Copy-Item -LiteralPath $source -Destination (Join-Path $legacyDir "旧片.mp4")
    $legacyProduct = Join-Path $legacyDir "旧片.hevc.mp4"
    $legacyCommon = @{
        InputPath = $legacyDir; OutputMode = "source"; Encoder = "x265"; CRF = 34; Preset = "ultrafast"
        MinGainPercent = 0; EstimateSampleSeconds = 0; NoProgress = $true; LogDirectory = (Join-Path $legacyDir '_logs')
    }
    $legacy1 = Get-BatchSummary (& $compress @legacyCommon)
    $checks++
    if ($null -eq $legacy1 -or -not (Test-Path -LiteralPath ($legacyProduct + ".ffmpeg-batch.json") -PathType Leaf)) {
        throw "旧写法没有在产物旁写 sidecar，升级场景无从复现"
    }
    $legacyHash = (Get-FileHash -LiteralPath $legacyProduct -Algorithm SHA256).Hash
    $legacyCentral = Join-Path $WorkDirectory "manifests-legacy"
    $legacy2 = Get-BatchSummary (& $compress @legacyCommon -ManifestDirectory $legacyCentral)
    $legacyRow = @(Import-Csv -LiteralPath $legacy2.report)[0]
    $checks++
    if ($legacyRow.Status -ne "SKIPPED_EXISTS") { throw "旧 sidecar + -ManifestDirectory 没被认成本工具产物：$($legacyRow.Status)" }
    $checks++
    if ((Get-FileHash -LiteralPath $legacyProduct -Algorithm SHA256).Hash -ne $legacyHash) { throw "识别旧 sidecar 时重写了产物" }
    $legacyCentralFiles = @(Get-ChildItem -LiteralPath $legacyCentral -File -ErrorAction SilentlyContinue)
    $checks++
    if ($legacyCentralFiles.Count -ne 0) { throw "续跑判定不该往集中目录补写清单，实际 $($legacyCentralFiles.Count) 份" }

    # V3.29.53（R3 读取链第 2 层）：主目录换过一次之后，旧位置里的清单仍要算数。
    # 队列每次启动把历史主目录写进 <主目录>\.legacy-dirs.txt（一行一个绝对路径），引擎只读。
    $chainSrc = Join-Path $WorkDirectory "manifest-chain"
    New-Item -ItemType Directory -Force -Path $chainSrc | Out-Null
    Copy-Item -LiteralPath $source -Destination (Join-Path $chainSrc "换目录.mp4")
    $chainProduct = Join-Path $chainSrc "换目录.hevc.mp4"
    $chainOld = Join-Path $WorkDirectory "manifests-old"
    $chainNew = Join-Path $WorkDirectory "manifests-new"
    $chainBare = Join-Path $WorkDirectory "manifests-bare"
    $chainCommon = @{
        InputPath = $chainSrc; OutputMode = "source"; Encoder = "x265"; CRF = 34; Preset = "ultrafast"
        MinGainPercent = 0; EstimateSampleSeconds = 0; NoProgress = $true; LogDirectory = (Join-Path $chainSrc '_logs')
    }
    $chain1 = Get-BatchSummary (& $compress @chainCommon -ManifestDirectory $chainOld)
    $oldCount = @(Get-ChildItem -LiteralPath $chainOld -File -Filter '*.json' -ErrorAction SilentlyContinue).Count
    $checks++
    if ($oldCount -ne 1) { throw "旧主目录里应有一份清单，实际 $oldCount" }
    $chainHash = (Get-FileHash -LiteralPath $chainProduct -Algorithm SHA256).Hash

    # 换到新主目录，并把旧目录写进历史链：应续跑复用，产物不动、新目录不写清单。
    New-Item -ItemType Directory -Force -Path $chainNew | Out-Null
    Set-Content -LiteralPath (Join-Path $chainNew ".legacy-dirs.txt") -Value $chainOld -Encoding utf8NoBOM
    $chain2 = Get-BatchSummary (& $compress @chainCommon -ManifestDirectory $chainNew)
    $chainRow2 = @(Import-Csv -LiteralPath $chain2.report)[0]
    $checks++
    if ($chainRow2.Status -ne "SKIPPED_EXISTS") { throw "历史主目录里的清单没被读到：$($chainRow2.Status)" }
    $checks++
    if ((Get-FileHash -LiteralPath $chainProduct -Algorithm SHA256).Hash -ne $chainHash) { throw "按历史主目录续跑时重写了产物" }
    $checks++
    if (@(Get-ChildItem -LiteralPath $chainNew -File -Filter '*.json' -ErrorAction SilentlyContinue).Count -ne 0) { throw "续跑判定不该往新主目录补写清单" }

    # 同一份产物，换成没有历史链的空目录：必须回到"无主"判定——证明上面读到的是历史链，不是别的原因。
    New-Item -ItemType Directory -Force -Path $chainBare | Out-Null
    $chain3 = Get-BatchSummary (& $compress @chainCommon -ManifestDirectory $chainBare)
    $chainRow3 = @(Import-Csv -LiteralPath $chain3.report)[0]
    $checks++
    if ($chainRow3.Status -ne "SKIPPED_UNTRACKED_EXISTING") { throw "没有历史链时应判无主，实际 $($chainRow3.Status)" }
    $checks++
    if ((Get-FileHash -LiteralPath $chainProduct -Algorithm SHA256).Hash -ne $chainHash) { throw "无主判定下产物被改动了" }

    # V3.29.51: 清单名的头尾截断（产物名超过 150 个 UTF-16 单元时）不能切在代理对中间：
    # 半个代理对写进文件名，之后按产物路径拼回来就是另一个串，续跑认不出自己的产物。
    . (Join-Path $PSScriptRoot 'lib\Fbe.Common.ps1')
    $emoji = [char]::ConvertFromUtf32(0x1F600)
    foreach ($case in @((('a' * 109) + $emoji + ('b' * 60)), ($emoji * 80), ('x' * 151))) {
        $trimmed = Format-ManifestNamePart $case
        $checks++
        if ($trimmed.Length -gt 150) { throw "清单名截断后仍有 $($trimmed.Length) 个单元" }
        for ($i = 0; $i -lt $trimmed.Length; $i++) {
            if ([char]::IsHighSurrogate($trimmed[$i])) {
                $checks++
                if ($i + 1 -ge $trimmed.Length -or -not [char]::IsLowSurrogate($trimmed[$i + 1])) { throw "清单名截断切在代理对中间（保留了半个头）" }
            } elseif ([char]::IsLowSurrogate($trimmed[$i])) {
                $checks++
                if ($i -eq 0 -or -not [char]::IsHighSurrogate($trimmed[$i - 1])) { throw "清单名截断切在代理对中间（保留了半个尾）" }
            }
        }
    }
    $checks++
    if ((Format-ManifestNamePart '短名字.mp4') -ne '短名字.mp4') { throw "短名字不该被截断" }

    $testOk = $true
    Write-Host "源目录输出与处理前估时回归通过：输出不覆盖源文件、sidecar 存在、ETA 写入 CSV/JSONL、重复扫描不把产物作为输入；集中清单可续跑、清单目录丢失时逐文件跳过；旧 sidecar 在 -ManifestDirectory 下仍被认成本工具产物；换过主目录后历史链（.legacy-dirs.txt）里的清单仍算数、无历史链时回到无主判定；清单名截断不切代理对；-ReplaceUntracked 才替换无清单产物（源只读、替换后写回清单）。"
    Write-Host "输出：$output"
    Write-Host "报告：$($summary.report)"
}
finally {
    if ($testOk -and -not $KeepWorkDirectory) { Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue }
    elseif (-not $testOk) { Write-Warning "测试失败，保留现场：$WorkDirectory" }
}

Write-Host ("断言数：{0}" -f $checks)
