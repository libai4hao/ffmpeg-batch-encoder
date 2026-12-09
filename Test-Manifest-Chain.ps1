<#
.SYNOPSIS
    清单读取链的回归（V3.29.53 起，V3.29.59 补冲突规则）：历史主目录里的清单仍要算数，互相矛盾则按未托管。

.DESCRIPTION
    队列每次启动把"历史清单主目录"写成 <主目录>\.legacy-dirs.txt（一行一个绝对路径），
    三个引擎读清单的顺序是：主目录 → 历史主目录 → 产物旁 sidecar。

    这一层缺了会怎样：用户换过一次集中清单目录（或搬过机器），此前所有产物的清单都留在
    旧目录里，新主目录里一份也没有 —— 整批产物被判 SKIPPED_UNTRACKED_EXISTING，看起来像
    "这批文件不是本工具做的"。

    三个引擎各跑六遍：
      1. 用旧主目录压一次，确认清单落在旧目录；
      2. 换到新主目录、并把旧目录写进 .legacy-dirs.txt → 必须 SKIPPED_EXISTS、产物字节不变、新目录不补写清单；
      3. 换成没有历史链的空目录 → 必须回到 SKIPPED_UNTRACKED_EXISTING（证明第 2 步读到的是历史链本身）；
      4. 历史链里两份副本互相矛盾（改过一个判据字段）→ 必须按未托管处理、不能复用、并记一条
         file-skip-manifest-conflict 事件（§4.5 冲突规则，V3.29.59）；
      5. 两份副本逐字一致 → 仍要复用（同一份清单的两个副本不是矛盾，不能把正常情况误判成冲突）；
      6. 当前主目录里有清单 → 直接用，历史里的矛盾副本不影响（主目录优先）。

.PARAMETER WorkDirectory
    临时工作目录（默认在系统临时目录下新建，结束后删除）。

.EXAMPLE
    .\Test-Manifest-Chain.ps1

.EXAMPLE
    .\Test-Manifest-Chain.ps1 -KeepArtifacts
#>
[CmdletBinding()]
param(
    [string]$WorkDirectory = "",
    [switch]$KeepArtifacts
)

# TEST-COUNT: 60
# 三个引擎各 20 项：断言写在 Test-Chain 函数里、每个引擎调用一次，静态行数（20）不等于运行数。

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
if (-not $vips) { throw "找不到 vips.exe：图片链用例需要它（见 docs/IMAGE-FORMAT-POLICY.md §1）。" }
# 清单文件名规则只在 lib\Fbe.Common.ps1 里有一份；测试按同一函数造副本，才不会和引擎写到两处。
. (Join-Path $PSScriptRoot 'lib\Fbe.Common.ps1')

if ([string]::IsNullOrWhiteSpace($WorkDirectory)) {
    $WorkDirectory = Join-Path ([IO.Path]::GetTempPath()) ("fbe-manifest-chain-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + "-" + ([guid]::NewGuid().ToString('N').Substring(0, 6)))
}
New-Item -ItemType Directory -Path $WorkDirectory -Force | Out-Null
$WorkDirectory = (Resolve-Path -LiteralPath $WorkDirectory).Path

function Invoke-Engine {
    param([string]$Script, [string[]]$EngineArgs)
    $all = @('-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PSScriptRoot $Script)) + $EngineArgs
    $out = & $pwsh @all 2>&1 | Out-String
    return $out
}

function New-CentralDirs([string]$Root) {
    $old = Join-Path $Root 'm-old'
    $new = Join-Path $Root 'm-new'
    $bare = Join-Path $Root 'm-bare'
    $twin = Join-Path $Root 'm-twin'
    $fork = Join-Path $Root 'm-fork'
    foreach ($d in @($old, $new, $bare, $twin, $fork)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    return [pscustomobject]@{ Old = $old; New = $new; Bare = $bare; Twin = $twin; Fork = $fork }
}

function Get-CentralName([string]$Root, [string]$Dest, [string]$Suffix) {
    return (Get-CentralManifestFilePath $Root $Dest $Suffix)
}

function Get-ConflictCount {
    # 事件是按追加写进同一个 events-*.jsonl 的：文件时间是新的，但里面的冲突行可能是上一步的。
    # 所以判"这一步有没有报冲突"要看条数增减，不能看文件时间。
    $hits = Get-ChildItem -LiteralPath $WorkDirectory -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Extension -in @('.log', '.jsonl', '.csv', '.txt') } |
        Select-String -Pattern 'file-skip-manifest-conflict' -ErrorAction SilentlyContinue
    if ($null -eq $hits) { return 0 }
    return @($hits).Count
}

function Test-SawConflict([string]$Output, [int]$Baseline) {
    # 引擎可能把说明写进控制台，也可能只写进事件/日志（音频只进 events-*.jsonl）；两处都认。
    if ($Output -match '矛盾') { return $true }
    return ((Get-ConflictCount) -gt $Baseline)
}

function Write-ManifestVariant([string]$Source, [string]$Target, [switch]$Corrupt) {
    # 造第二份"历史主目录里的清单"：-Corrupt 时改掉一个"判据字段"，制造互相矛盾的两份。
    # 必须改两边都有的字段（改别的等于只在一份里出现，比对时会跳过）；值的类型保持不变。
    # 优先改数值字段（引擎对数值只做比对，不会当语义用），没有数值字段才动字符串。
    $document = (Get-Content -LiteralPath $Source -Raw -Encoding UTF8) | ConvertFrom-Json
    if ($Corrupt) {
        $order = @('outputBytes', 'sourceBytes', 'outputDurationSeconds', 'outputWidth', 'outputHeight',
                   'sourceSha256', 'sourceLastWriteUtcTicks', 'preset', 'profile', 'encoder', 'crf', 'quality',
                   'targetFormat', 'fingerprintMode', 'encoderParamHash')
        $touched = $false
        foreach ($name in $order) {
            $property = $document.PSObject.Properties[$name]
            if ($null -eq $property -or $null -eq $property.Value) { continue }
            if ($property.Value -is [ValueType] -and -not ($property.Value -is [bool])) {
                $property.Value = $property.Value + 1
            } elseif ($property.Value -is [string]) {
                $text = [string]$property.Value
                $property.Value = if ($text.Length -gt 0) { $text.Substring(0, $text.Length - 1) + 'X' } else { 'X' }
            } else { continue }
            $touched = $true
            break
        }
        if (-not $touched) { throw "清单里没有任何判据字段可改，无法造矛盾副本：$Source" }
    }
    $document | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $Target -Encoding utf8NoBOM
    return $Target
}

function Test-Chain {
    param(
        [string]$Name,
        [string]$Script,
        [string]$Product,
        [string]$Suffix,
        [scriptblock]$ArgumentBuilder
    )

    Write-Host "== $Name =="
    $root = Join-Path $WorkDirectory ($Name.Replace(' ', '-'))
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    $dirs = New-CentralDirs $root

    # 1) 旧主目录：清单落在这里
    $out1 = Invoke-Engine $Script (& $ArgumentBuilder $dirs.Old)
    Assert-True (Test-Path -LiteralPath $Product -PathType Leaf) "$Name :: 首跑产出产物"
    $oldManifests = @(Get-ChildItem -LiteralPath $dirs.Old -File -Filter '*.json' -ErrorAction SilentlyContinue)
    Assert-True ($oldManifests.Count -eq 1) "$Name :: 首跑把清单写进旧主目录（实际 $($oldManifests.Count) 份）"
    $hash = (Get-FileHash -LiteralPath $Product -Algorithm SHA256).Hash

    # 2) 换新主目录 + 历史链：必须续跑复用
    Set-Content -LiteralPath (Join-Path $dirs.New '.legacy-dirs.txt') -Value $dirs.Old -Encoding utf8NoBOM
    $out2 = Invoke-Engine $Script (& $ArgumentBuilder $dirs.New)
    Assert-True ($out2 -match 'SKIPPED_EXISTS') "$Name :: 历史主目录里的清单被读到（SKIPPED_EXISTS）"
    Assert-True (-not ($out2 -match 'SKIPPED_UNTRACKED_EXISTING')) "$Name :: 不应判成无主"
    Assert-True ((Get-FileHash -LiteralPath $Product -Algorithm SHA256).Hash -eq $hash) "$Name :: 复用时不重写产物"
    $newManifests = @(Get-ChildItem -LiteralPath $dirs.New -File -Filter '*.json' -ErrorAction SilentlyContinue)
    Assert-True ($newManifests.Count -eq 0) "$Name :: 续跑判定不往新主目录补写清单（实际 $($newManifests.Count) 份）"

    # 3) 没有历史链的空目录：回到无主判定
    $out3 = Invoke-Engine $Script (& $ArgumentBuilder $dirs.Bare)
    Assert-True ($out3 -match 'SKIPPED_UNTRACKED_EXISTING') "$Name :: 没有历史链时按无主处理"
    Assert-True ((Get-FileHash -LiteralPath $Product -Algorithm SHA256).Hash -eq $hash) "$Name :: 无主判定下产物不动"

    # 4) 两份历史副本互相矛盾 → 按未托管处理（V3.29.59，§4.5 冲突规则）
    $source = Get-CentralName $dirs.Old $Product $Suffix
    $conflicting = Write-ManifestVariant -Source $source -Target (Get-CentralName $dirs.Fork $Product $Suffix) -Corrupt
    Assert-True (Test-Path -LiteralPath $conflicting -PathType Leaf) "$Name :: 先造出第二份矛盾清单（改过一个判据字段）"
    Set-Content -LiteralPath (Join-Path $dirs.New '.legacy-dirs.txt') -Value @($dirs.Old, $dirs.Fork) -Encoding utf8NoBOM
    $forkBase = Get-ConflictCount
    $out4 = Invoke-Engine $Script (& $ArgumentBuilder $dirs.New)
    Assert-True ($out4 -match 'SKIPPED_UNTRACKED_EXISTING') "$Name :: 两份历史清单矛盾时按未托管（SKIPPED_UNTRACKED_EXISTING）"
    Assert-True (-not ($out4 -match 'SKIPPED_EXISTS')) "$Name :: 矛盾时不得判成可复用"
    Assert-True (Test-SawConflict $out4 $forkBase) "$Name :: 矛盾要说明在哪（矛盾原文或 file-skip-manifest-conflict 事件）"
    Assert-True ((Get-FileHash -LiteralPath $Product -Algorithm SHA256).Hash -eq $hash) "$Name :: 矛盾判定下产物不动"

    # 5) 两份历史副本内容一致 → 仍可复用（同一份清单的两个副本不是矛盾）
    $twin = Write-ManifestVariant -Source $source -Target (Get-CentralName $dirs.Twin $Product $Suffix)
    Assert-True (Test-Path -LiteralPath $twin -PathType Leaf) "$Name :: 再造一份逐字相同的副本"
    Set-Content -LiteralPath (Join-Path $dirs.New '.legacy-dirs.txt') -Value @($dirs.Old, $dirs.Twin) -Encoding utf8NoBOM
    $twinBase = Get-ConflictCount
    $out5 = Invoke-Engine $Script (& $ArgumentBuilder $dirs.New)
    Assert-True ($out5 -match 'SKIPPED_EXISTS') "$Name :: 两份副本一致时照旧复用（SKIPPED_EXISTS）"
    Assert-True (-not (Test-SawConflict $out5 $twinBase)) "$Name :: 一致的副本不应被报成矛盾"

    # 6) 主目录里有清单：历史里的矛盾副本不影响（主目录优先）
    $mainCopy = Write-ManifestVariant -Source $source -Target (Get-CentralName $dirs.New $Product $Suffix)
    Assert-True (Test-Path -LiteralPath $mainCopy -PathType Leaf) "$Name :: 把清单放进当前主目录"
    Set-Content -LiteralPath (Join-Path $dirs.New '.legacy-dirs.txt') -Value @($dirs.Old, $dirs.Fork) -Encoding utf8NoBOM
    $mainBase = Get-ConflictCount
    $out6 = Invoke-Engine $Script (& $ArgumentBuilder $dirs.New)
    Assert-True ($out6 -match 'SKIPPED_EXISTS') "$Name :: 主目录有清单时直接用（主目录优先），不看历史副本"
    Assert-True (-not (Test-SawConflict $out6 $mainBase)) "$Name :: 主目录优先时不应报矛盾"
    Assert-True ((Get-FileHash -LiteralPath $Product -Algorithm SHA256).Hash -eq $hash) "$Name :: 主目录优先时产物不动"
}

try {
    # --- 视频 ---
    $videoSrc = Join-Path $WorkDirectory 'video-src'
    New-Item -ItemType Directory -Path $videoSrc -Force | Out-Null
    & $ffmpeg -v error -f lavfi -i 'testsrc2=size=320x240:rate=15' -t 2 -c:v libx264 -preset ultrafast -pix_fmt yuv420p (Join-Path $videoSrc 'chain.mp4') -y
    $videoProduct = Join-Path $videoSrc 'chain.hevc.mp4'
    Test-Chain -Name 'video chain' -Script 'Compress-Video.ps1' -Product $videoProduct -Suffix '.ffmpeg-batch.json' -ArgumentBuilder {
        param($manifest)
        @('-InputPath', $videoSrc, '-OutputMode', 'source', '-Encoder', 'x265', '-CRF', '34', '-Preset', 'ultrafast',
          '-MinGainPercent', '0', '-EstimateSampleSeconds', '0', '-NoProgress', '-LogDirectory', (Join-Path $videoSrc '_logs'),
          '-ManifestDirectory', $manifest)
    }

    # --- 图片 ---
    $imageSrc = Join-Path $WorkDirectory 'image-src'
    New-Item -ItemType Directory -Path $imageSrc -Force | Out-Null
    & $ffmpeg -v error -f lavfi -i 'testsrc2=size=1200x900' -frames:v 1 -q:v 2 (Join-Path $imageSrc 'chain.jpg') -y
    $imageProduct = Join-Path $WorkDirectory 'image-out\chain.jpg'
    Test-Chain -Name 'image chain' -Script 'Compress-Image.ps1' -Product $imageProduct -Suffix '.image-batch.json' -ArgumentBuilder {
        param($manifest)
        @('-InputPath', $imageSrc, '-OutputPath', (Join-Path $WorkDirectory 'image-out'), '-Profile', 'photo',
          '-VipsPath', (Split-Path -Parent $vips.Source), '-ManifestDirectory', $manifest)
    }

    # --- 音频 ---
    $audioSrc = Join-Path $WorkDirectory 'audio-src'
    New-Item -ItemType Directory -Path $audioSrc -Force | Out-Null
    # 源用 WAV：archive 预设就是 FLAC，FLAC 源会被判 SKIPPED_ALREADY_OPTIMAL，链路上的清单根本不会写。
    & $ffmpeg -v error -f lavfi -i 'sine=frequency=440:duration=2' (Join-Path $audioSrc 'chain.wav') -y
    $audioProduct = Join-Path $audioSrc 'chain.archive.flac'
    Test-Chain -Name 'audio chain' -Script 'Compress-Audio.ps1' -Product $audioProduct -Suffix '.audio-batch.json' -ArgumentBuilder {
        param($manifest)
        @('-InputPath', $audioSrc, '-OutputMode', 'source', '-Preset', 'archive',
          '-LogDir', (Join-Path $audioSrc '_logs'), '-ManifestDirectory', $manifest)
    }

    if ($script:Failures -eq 0) {
        Write-Host ''
        Write-Host '清单读取链回归通过：三个引擎都能从历史主目录读回清单（续跑复用、不重写产物、不补写新目录），没有历史链时仍按无主处理；多份副本一致照旧复用，互相矛盾则按未托管并记冲突事件，主目录优先不受历史副本影响。' -ForegroundColor Green
    } else {
        Write-Host ''
        Write-Host "清单读取链回归失败：$($script:Failures) 项" -ForegroundColor Red
        exit 1
    }
} finally {
    if ($KeepArtifacts) {
        Write-Host "保留现场：$WorkDirectory"
    } else {
        Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }
}
