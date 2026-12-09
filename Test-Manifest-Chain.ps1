<#
.SYNOPSIS
    清单读取链第 2 层的回归（V3.29.53，R3）：换过主目录之后，历史主目录里的清单仍要算数。

.DESCRIPTION
    队列每次启动把"历史清单主目录"写成 <主目录>\.legacy-dirs.txt（一行一个绝对路径），
    三个引擎读清单的顺序是：主目录 → 历史主目录 → 产物旁 sidecar。

    这一层缺了会怎样：用户换过一次集中清单目录（或搬过机器），此前所有产物的清单都留在
    旧目录里，新主目录里一份也没有 —— 整批产物被判 SKIPPED_UNTRACKED_EXISTING，看起来像
    "这批文件不是本工具做的"。

    三个引擎各跑三遍：
      1. 用旧主目录压一次，确认清单落在旧目录；
      2. 换到新主目录、并把旧目录写进 .legacy-dirs.txt → 必须 SKIPPED_EXISTS、产物字节不变、新目录不补写清单；
      3. 换成没有历史链的空目录 → 必须回到 SKIPPED_UNTRACKED_EXISTING（证明第 2 步读到的是历史链本身）。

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
    foreach ($d in @($old, $new, $bare)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    return [pscustomobject]@{ Old = $old; New = $new; Bare = $bare }
}

function Test-Chain {
    param(
        [string]$Name,
        [string]$Script,
        [string]$Product,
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
}

try {
    # --- 视频 ---
    $videoSrc = Join-Path $WorkDirectory 'video-src'
    New-Item -ItemType Directory -Path $videoSrc -Force | Out-Null
    & $ffmpeg -v error -f lavfi -i 'testsrc2=size=320x240:rate=15' -t 2 -c:v libx264 -preset ultrafast -pix_fmt yuv420p (Join-Path $videoSrc 'chain.mp4') -y
    $videoProduct = Join-Path $videoSrc 'chain.hevc.mp4'
    Test-Chain -Name 'video chain' -Script 'Compress-Video.ps1' -Product $videoProduct -ArgumentBuilder {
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
    Test-Chain -Name 'image chain' -Script 'Compress-Image.ps1' -Product $imageProduct -ArgumentBuilder {
        param($manifest)
        @('-InputPath', $imageSrc, '-OutputPath', (Join-Path $WorkDirectory 'image-out'), '-Profile', 'photo',
          '-VipsPath', 'D:\Tools\vips', '-ManifestDirectory', $manifest)
    }

    # --- 音频 ---
    $audioSrc = Join-Path $WorkDirectory 'audio-src'
    New-Item -ItemType Directory -Path $audioSrc -Force | Out-Null
    # 源用 WAV：archive 预设就是 FLAC，FLAC 源会被判 SKIPPED_ALREADY_OPTIMAL，链路上的清单根本不会写。
    & $ffmpeg -v error -f lavfi -i 'sine=frequency=440:duration=2' (Join-Path $audioSrc 'chain.wav') -y
    $audioProduct = Join-Path $audioSrc 'chain.archive.flac'
    Test-Chain -Name 'audio chain' -Script 'Compress-Audio.ps1' -Product $audioProduct -ArgumentBuilder {
        param($manifest)
        @('-InputPath', $audioSrc, '-OutputMode', 'source', '-Preset', 'archive',
          '-LogDir', (Join-Path $audioSrc '_logs'), '-ManifestDirectory', $manifest)
    }

    if ($script:Failures -eq 0) {
        Write-Host ''
        Write-Host '清单读取链回归通过：三个引擎都能从历史主目录读回清单（续跑复用、不重写产物、不补写新目录），没有历史链时仍按无主处理。' -ForegroundColor Green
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
