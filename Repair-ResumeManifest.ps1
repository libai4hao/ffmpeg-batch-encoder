#Requires -Version 5.1
<#
.SYNOPSIS
给 V3.14.0 及更早的产物清单补写内容指纹，让 V3.15.0 的 hash 续跑不必把已有产物重压一遍。

.DESCRIPTION
V3.15.0 起两条流水线默认 -ResumeFingerprint hash。旧清单里没有 sourceSha256（图片清单还没有
lastWriteUtcTicks），升级后第一次续跑会判 MANIFEST_HAS_NO_SOURCE_SHA256 / "清单缺少可比较的源
时间戳"，把已经验收过的产物整体重压一次。本脚本只做这一件事：为清单补上缺的指纹字段。

只有下面四条全部成立才写，任一条不符就跳过并给出理由：

  1. 源的当前大小与清单记录一致；
  2. 源的当前修改时间与清单记录一致（视频比 sourceLastWriteUtcTicks；图片 ticks 优先，旧清单回退
     解析 source.lastWriteTimeUtc 的 ISO 串）；
  3. 产物文件仍存在，且大小与清单记录一致；
  4. 清单版本仍是当前脚本读得懂的版本（视频 kitVersion=3.8、图片 schemaVersion=1）。

风险边界（务必先读）：大小与修改时间都没变、内容却被换过的源，本脚本分辨不出来——它会按"当前内容"
重算 SHA-256 写进清单，等于把旧产物认成新内容的产物。这正是 -ResumeFingerprint metadata 的信任级别，
只是显式做一次并留下审计字段。要绝对安全就不要跑本脚本，让续跑重压。所以默认建议先 -WhatIf 看清单。

写入前会留 <清单>.bak-<时间戳> 备份（-NoBackup 可关）；新增字段 fingerprintBackfilledUtc 与
fingerprintBackfillSource 记录"这个哈希是补写来的"，脚本本身不会去读它们。

.PARAMETER Path
要扫描的目录（递归）或单个清单文件。可传多个。

.PARAMETER Kind
Auto 按文件名后缀识别；Video 只处理 *.ffmpeg-batch.json；Image 只处理 *.image-batch.json。

.PARAMETER NoBackup
改写前不写备份文件。

.PARAMETER FollowLegacyDirs
V3.29.63：`-Path` 里的目录如果是清单主目录，顺带按 `<目录>\.legacy-dirs.txt` 把历史主目录也扫一遍。
队列每次启动会按快照写这份列表（一行一个绝对路径，UTF-8 无 BOM，只增不减），引擎读清单本来就跟着它
走；改过清单目录之后，旧目录里的清单照样算数，修复工具不跟这条链就等于"引擎认、工具看不见"。
链可以继续往下跟（旧目录自己也可能留着一份），按绝对路径去重；列到的目录不存在只告警、不中断。

.PARAMETER ReportPath
把逐条结果另存 CSV（UTF-8 带 BOM，Excel 直接打开）。

.EXAMPLE
pwsh -NoProfile -File .\Repair-ResumeManifest.ps1 -Path D:\archive\out -WhatIf

.EXAMPLE
pwsh -NoProfile -File .\Repair-ResumeManifest.ps1 -Path D:\archive\out -ReportPath .\manifest-repair.csv

.EXAMPLE
pwsh -NoProfile -File .\Repair-ResumeManifest.ps1 -Path "$env:LOCALAPPDATA\FFmpegBatchEncoder\manifests" -FollowLegacyDirs -WhatIf
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string[]]$Path,

    [ValidateSet("Auto", "Video", "Image")]
    [string]$Kind = "Auto",

    [switch]$NoBackup,

    [string]$ReportPath = "",

    [switch]$FollowLegacyDirs
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$videoSuffix = ".ffmpeg-batch.json"
$imageSuffix = ".image-batch.json"
$videoSchemaVersion = "3.8"
$imageSchemaVersion = 1
$stampUtc = (Get-Date).ToUniversalTime().ToString("o")
$stampTag = Get-Date -Format "yyyyMMdd-HHmmss"

function Get-FileSha256([string]$FilePath) {
    # 与两个主脚本同一实现：4 MB 分块流式哈希，多 GB 的源不会整个读进内存。
    $sha = [Security.Cryptography.SHA256]::Create()
    $stream = $null
    try {
        $stream = [IO.File]::OpenRead($FilePath)
        $buffer = New-Object byte[] (4MB)
        $read = 0
        while ($true) {
            $read = $stream.Read($buffer, 0, $buffer.Length)
            if ($read -le 0) { break }
            [void]$sha.TransformBlock($buffer, 0, $read, $null, 0)
        }
        [void]$sha.TransformFinalBlock((New-Object byte[] 0), 0, 0)
        return ([BitConverter]::ToString($sha.Hash)).Replace("-", "")
    } finally {
        if ($stream) { $stream.Dispose() }
        $sha.Dispose()
    }
}

function ConvertTo-UtcTicks($Value) {
    # -1 = 读不出可比时间。ISO 串在 PowerShell 7.5+ 读回来是 DateTime，5.1/7.0-7.4 是字符串，
    # 两条路都要认，否则同一个清单在不同版本下结论不一致。
    if ($null -eq $Value) { return [long]-1 }
    if ($Value -is [datetime]) {
        $dt = [datetime]$Value
        if ($dt.Kind -eq [System.DateTimeKind]::Unspecified) { $dt = [datetime]::SpecifyKind($dt, [System.DateTimeKind]::Utc) }
        return [long]$dt.ToUniversalTime().Ticks
    }
    if ($Value -is [long] -or $Value -is [int] -or $Value -is [double]) {
        $number = [long]$Value
        if ($number -gt 0) { return $number }
        return [long]-1
    }
    $text = ([string]$Value).Trim()
    if ([string]::IsNullOrWhiteSpace($text)) { return [long]-1 }
    $parsed = [datetime]::MinValue
    $styles = [Globalization.DateTimeStyles]::RoundtripKind
    if ([datetime]::TryParse($text, [Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) {
        return [long]$parsed.ToUniversalTime().Ticks
    }
    return [long]-1
}

function Get-ObjectField($Object, [string]$Name, $Default = $null) {
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $Default }
    return $property.Value
}

function Set-ManifestField($Object, [string]$Name, $Value) {
    if ($null -eq $Object.PSObject.Properties[$Name]) {
        $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
    } else {
        $Object.PSObject.Properties[$Name].Value = $Value
    }
}

function Read-ManifestJson([string]$ManifestPath) {
    # 保留原始字符串：PowerShell 7.5+ 的 ConvertFrom-Json 默认把 ISO 时间转成 DateTime，
    # 再 ConvertTo-Json 会丢掉 .0000000 这类小数秒，等于擅自改写了清单里的无关字段。
    # 用 -DateKind String（7.5+）让时间保持原串；7.4 及以下本来就返回字符串。
    $raw = Get-Content -LiteralPath $ManifestPath -Raw
    if ($PSVersionTable.PSVersion -ge [version]"7.5") {
        return ($raw | ConvertFrom-Json -DateKind String)
    }
    return ($raw | ConvertFrom-Json)
}

$script:SweptTempDirs = @{}

function Remove-StaleManifestTemps([string]$ManifestPath) {
    # V3.29.36：随机临时名（V3.29.25 为并发安全引入）在进程被杀 / 掉电时会留成孤儿
    # "<清单>.<8 位十六进制>.partial"，每崩一次多一个，没人收。这里按目录扫一遍，只删 1 小时前的：
    # 正在写的临时文件是秒级，1 小时足够宽松，绝不会误删另一个并发修复的活文件。
    $dir = [IO.Path]::GetDirectoryName($ManifestPath)
    if ([string]::IsNullOrEmpty($dir)) { $dir = "." }
    if ($script:SweptTempDirs.ContainsKey($dir)) { return }
    $script:SweptTempDirs[$dir] = $true
    $cutoff = [datetime]::UtcNow.AddHours(-1)
    try {
        Get-ChildItem -LiteralPath $dir -File -Filter "*.partial" -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTimeUtc -lt $cutoff -and $_.Name -match '\.(ffmpeg-batch|image-batch|audio-batch)\.json\.[0-9a-f]{8}\.partial$' } |
            ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
    }
    catch { /* 清不动不影响修复本身 */ }
}

function Write-ManifestFile([string]$ManifestPath, [object]$Record, [int]$Depth) {
    # 与主脚本写清单的口径保持一致：无 BOM、CRLF、缩进由 ConvertTo-Json 决定。
    $json = ($Record | ConvertTo-Json -Depth $Depth)
    $json = [regex]::Replace($json, "(?<!\r)\n", "`r`n")
    if (-not $json.EndsWith("`r`n")) { $json += "`r`n" }
    # 先写临时文件再原子替换：与两个主脚本一致，避免中途崩溃留下半截清单。
    # V3.29.25：临时名带随机后缀。以前固定叫 "<清单>.partial"，两个修复同时跑（批处理 + 手工）
    # 会互相覆盖对方的临时文件，再各自 Move -Force，结果是一份"内容来自 A、时间戳来自 B"的清单。
    $tempPath = "$ManifestPath." + [guid]::NewGuid().ToString('N').Substring(0, 8) + ".partial"
    [IO.File]::WriteAllText($tempPath, $json, (New-Object Text.UTF8Encoding($false)))
    try {
        [IO.File]::Move($tempPath, $ManifestPath, $true)
    }
    catch {
        try { [IO.File]::Delete($tempPath) } catch { /* 清理失败不掩盖原始异常 */ }
        throw
    }
}

function New-Row([string]$KindName, [string]$ManifestPath) {
    return [ordered]@{
        Kind       = $KindName
        Status     = ""
        Detail     = ""
        Manifest   = $ManifestPath
        Source     = ""
        Output     = ""
        Sha256     = ""
        Adopted    = $false
    }
}

function Complete-Row($Row, [string]$Status, [string]$Detail) {
    $Row.Status = $Status
    $Row.Detail = $Detail
    return [pscustomobject]$Row
}

function Save-Backup([string]$ManifestPath) {
    if ($NoBackup) { return "" }
    $backup = "$ManifestPath.bak-$stampTag"
    Copy-Item -LiteralPath $ManifestPath -Destination $backup -Force
    return $backup
}

function Get-PathKey([string]$FilePath) {
    # 与 Compress-Video.ps1 的 Get-ManifestFilePath 同一算法：产物绝对路径小写后的 SHA-256 前 16 位。
    $full = [IO.Path]::GetFullPath($FilePath).ToLowerInvariant()
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($full)))).Replace("-", "").Substring(0, 16)
    } finally {
        $sha.Dispose()
    }
}

function Get-CentralManifestParts([string]$ManifestPath) {
    # 集中清单（V3.29.14 起）= <产物名（长名会被截断）>-<16 位哈希>.ffmpeg-batch.json。
    # 返回 $null 就是历史写法——清单躺在产物旁边，去掉后缀即产物路径。
    $name = [IO.Path]::GetFileName($ManifestPath)
    if (-not $name.EndsWith($videoSuffix, [StringComparison]::OrdinalIgnoreCase)) { return $null }
    $stem = $name.Substring(0, $name.Length - $videoSuffix.Length)
    $match = [regex]::Match($stem, '^(?<base>.+)-(?<key>[0-9A-Fa-f]{16})$')
    if (-not $match.Success) { return $null }
    return [pscustomobject]@{
        Base = $match.Groups['base'].Value
        Key  = $match.Groups['key'].Value.ToUpperInvariant()
    }
}

function Find-CentralOutput([string]$SourcePath, $Parts) {
    # source 模式下产物一定与源同目录。先按清单名里的 base 直取（截断过的名字会落空），
    # 再用路径哈希在源目录里核对一遍；都对不上才算找不到，不靠文件名猜。
    $dir = Split-Path -Parent $SourcePath
    if ([string]::IsNullOrWhiteSpace($dir) -or -not (Test-Path -LiteralPath $dir -PathType Container)) { return "" }
    $direct = Join-Path $dir $Parts.Base
    if (Test-Path -LiteralPath $direct -PathType Leaf) {
        if ((Get-PathKey $direct) -eq $Parts.Key) { return $direct }
    }
    foreach ($candidate in (Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue)) {
        if ((Get-PathKey $candidate.FullName) -eq $Parts.Key) { return $candidate.FullName }
    }
    return ""
}

function Repair-VideoManifest([string]$ManifestPath) {
    $row = New-Row "Video" $ManifestPath
    # V3.29.16：集中清单（<产物名>-<16 位哈希>.ffmpeg-batch.json）的产物路径不能靠"去掉后缀"还原，
    # 先按历史写法算出候选；集中清单等读到 source 之后按"源目录 + 路径哈希"定位。
    $central = Get-CentralManifestParts $ManifestPath
    $dest = ""
    if ($null -eq $central) {
        $dest = $ManifestPath.Substring(0, $ManifestPath.Length - $videoSuffix.Length)
        $row.Output = $dest
        if (-not (Test-Path -LiteralPath $dest -PathType Leaf)) {
            return Complete-Row $row "SKIP_OUTPUT_MISSING" "清单在，但产物文件不存在"
        }
    }

    $record = Read-ManifestJson $ManifestPath
    $schema = [string](Get-ObjectField $record "kitVersion" "")
    if ($schema -ne $videoSchemaVersion) {
        return Complete-Row $row "SKIP_OLD_SCHEMA" "清单 kitVersion=$schema，续跑本来就按旧版本重压"
    }

    $sourcePath = [string](Get-ObjectField $record "source" "")
    $row.Source = $sourcePath
    if ([string]::IsNullOrWhiteSpace($sourcePath) -or -not (Test-Path -LiteralPath $sourcePath -PathType Leaf)) {
        # 集中清单的产物在源文件旁边：源不在了，连该扫哪个目录都不知道，只能明说定位不了。
        return Complete-Row $row "SKIP_SOURCE_MISSING" $(if ($null -ne $central) { "集中清单记录的源文件不存在，无法按源目录定位产物" } else { "清单记录的源文件不存在" })
    }

    if ($null -ne $central) {
        $dest = Find-CentralOutput $sourcePath $central
        if ([string]::IsNullOrWhiteSpace($dest)) {
            return Complete-Row $row "SKIP_OUTPUT_NOT_FOUND" "集中清单在源目录里按路径哈希找不到对应产物"
        }
        $row.Output = $dest
    }

    $source = Get-Item -LiteralPath $sourcePath
    $recordedBytes = [long](Get-ObjectField $record "sourceBytes" -1)
    $recordedTicks = [long](Get-ObjectField $record "sourceLastWriteUtcTicks" -1)
    if ($source.Length -ne $recordedBytes) {
        return Complete-Row $row "SKIP_SOURCE_CHANGED" "源大小不符（现在 $($source.Length)，清单 $recordedBytes）"
    }
    if ($recordedTicks -lt 0 -or $source.LastWriteTimeUtc.Ticks -ne $recordedTicks) {
        return Complete-Row $row "SKIP_SOURCE_CHANGED" "源修改时间不符（现在 $($source.LastWriteTimeUtc.Ticks)，清单 $recordedTicks）"
    }

    $recordedOutputBytesRaw = Get-ObjectField $record "outputBytes" $null
    # ConvertFrom-Json 把 JSON null 读成 $null，[long]$null 会变成 0，从而被误判成"大小不符"。
    # 缺字段和 null 都应当落到 SIZE_UNKNOWN（跳过），只有真实的负数才用同一个分支。
    $recordedOutputBytes = if ($null -eq $recordedOutputBytesRaw -or [string]::IsNullOrWhiteSpace([string]$recordedOutputBytesRaw)) { -1 } else { [long]$recordedOutputBytesRaw }
    $outputInfo = Get-Item -LiteralPath $dest
    if ($recordedOutputBytes -lt 0) {
        return Complete-Row $row "SKIP_OUTPUT_SIZE_UNKNOWN" "清单未记录产物大小，无法确认产物未被改动，不补写"
    }
    if ($outputInfo.Length -ne $recordedOutputBytes) {
        return Complete-Row $row "SKIP_OUTPUT_SIZE_MISMATCH" "产物大小不符（现在 $($outputInfo.Length)，清单 $recordedOutputBytes）"
    }

    $hash = Get-FileSha256 $sourcePath
    $row.Sha256 = $hash
    $recordedSha = [string](Get-ObjectField $record "sourceSha256" "")
    $recordedMode = [string](Get-ObjectField $record "fingerprintMode" "")
    if (-not [string]::IsNullOrEmpty($recordedSha)) {
        if ($recordedSha -ne $hash) {
            return Complete-Row $row "SKIP_SOURCE_CONTENT_CHANGED" "清单已有 SHA-256 且与当前源不同；旧产物确实失效，应重压"
        }
        if ($recordedMode -eq "hash") {
            return Complete-Row $row "ALREADY_OK" "已记录内容指纹，无需改写"
        }
    }

    if (-not $PSCmdlet.ShouldProcess($ManifestPath, "补写 sourceSha256/fingerprintMode")) {
        return Complete-Row $row "WOULD_ADOPT" "符合补写条件（-WhatIf 未执行）"
    }

    $backup = Save-Backup $ManifestPath
    Set-ManifestField $record "sourceSha256" $hash
    Set-ManifestField $record "fingerprintMode" "hash"
    Set-ManifestField $record "fingerprintBackfilledUtc" $stampUtc
    Set-ManifestField $record "fingerprintBackfillSource" "Repair-ResumeManifest.ps1（按大小+修改时间认定同源）"
    Write-ManifestFile $ManifestPath $record 5
    $row.Adopted = $true
    $detail = "已补写内容指纹"
    if ($backup) { $detail += "；备份 $([IO.Path]::GetFileName($backup))" }
    return Complete-Row $row "ADOPTED" $detail
}

function Repair-ImageManifest([string]$ManifestPath) {
    $row = New-Row "Image" $ManifestPath
    $dest = $ManifestPath.Substring(0, $ManifestPath.Length - $imageSuffix.Length)
    $row.Output = $dest
    if (-not (Test-Path -LiteralPath $dest -PathType Leaf)) {
        return Complete-Row $row "SKIP_OUTPUT_MISSING" "清单在，但产物文件不存在"
    }

    $record = Read-ManifestJson $ManifestPath
    $schema = 0
    [void][int]::TryParse([string](Get-ObjectField $record "schemaVersion" 0), [ref]$schema)
    if ($schema -ne $imageSchemaVersion) {
        return Complete-Row $row "SKIP_OLD_SCHEMA" "清单 schemaVersion=$schema，续跑本来就按未托管重压"
    }

    $sourceNode = Get-ObjectField $record "source" $null
    if ($null -eq $sourceNode) {
        return Complete-Row $row "SKIP_NO_SOURCE_NODE" "清单缺少 source 节点"
    }
    $sourcePath = [string](Get-ObjectField $sourceNode "fullPath" "")
    $row.Source = $sourcePath
    if ([string]::IsNullOrWhiteSpace($sourcePath) -or -not (Test-Path -LiteralPath $sourcePath -PathType Leaf)) {
        return Complete-Row $row "SKIP_SOURCE_MISSING" "清单记录的源文件不存在"
    }

    $source = Get-Item -LiteralPath $sourcePath
    $recordedLength = [long](Get-ObjectField $sourceNode "length" -1)
    if ($source.Length -ne $recordedLength) {
        return Complete-Row $row "SKIP_SOURCE_CHANGED" "源大小不符（现在 $($source.Length)，清单 $recordedLength）"
    }
    $recordedTicks = ConvertTo-UtcTicks (Get-ObjectField $sourceNode "lastWriteUtcTicks" $null)
    $ticksSource = "ticks"
    if ($recordedTicks -lt 0) {
        $recordedTicks = ConvertTo-UtcTicks (Get-ObjectField $sourceNode "lastWriteTimeUtc" $null)
        $ticksSource = "ISO"
    }
    if ($recordedTicks -lt 0) {
        return Complete-Row $row "SKIP_NO_MTIME" "清单没有可比较的源时间戳"
    }
    if ($source.LastWriteTimeUtc.Ticks -ne $recordedTicks) {
        return Complete-Row $row "SKIP_SOURCE_CHANGED" "源修改时间不符（现在 $($source.LastWriteTimeUtc.Ticks)，清单 $recordedTicks）"
    }

    $outputNode = Get-ObjectField $record "output" $null
    $recordedOutputLengthRaw = Get-ObjectField $outputNode "length" $null
    # 同视频侧：JSON null 经 [long] 会变 0，不能让它伪装成"大小不符"。
    $recordedOutputLength = if ($null -eq $recordedOutputLengthRaw -or [string]::IsNullOrWhiteSpace([string]$recordedOutputLengthRaw)) { -1 } else { [long]$recordedOutputLengthRaw }
    $outputInfo = Get-Item -LiteralPath $dest
    if ($recordedOutputLength -lt 0) {
        return Complete-Row $row "SKIP_OUTPUT_SIZE_UNKNOWN" "清单未记录产物大小，无法确认产物未被改动，不补写"
    }
    if ($outputInfo.Length -ne $recordedOutputLength) {
        return Complete-Row $row "SKIP_OUTPUT_SIZE_MISMATCH" "产物大小不符（现在 $($outputInfo.Length)，清单 $recordedOutputLength）"
    }

    $hash = Get-FileSha256 $sourcePath
    $row.Sha256 = $hash
    $recordedSha = [string](Get-ObjectField $sourceNode "sha256" "")
    $recordedMode = [string](Get-ObjectField $record "fingerprintMode" "")
    if (-not [string]::IsNullOrEmpty($recordedSha)) {
        if ($recordedSha -ne $hash) {
            return Complete-Row $row "SKIP_SOURCE_CONTENT_CHANGED" "清单已有 SHA-256 且与当前源不同；旧产物确实失效，应重压"
        }
        if ($recordedMode -eq "hash" -and (Get-ObjectField $sourceNode "lastWriteUtcTicks" $null) -ne $null) {
            return Complete-Row $row "ALREADY_OK" "已记录内容指纹与 ticks，无需改写"
        }
    }

    if (-not $PSCmdlet.ShouldProcess($ManifestPath, "补写 source.lastWriteUtcTicks/sha256 与 fingerprintMode")) {
        return Complete-Row $row "WOULD_ADOPT" "符合补写条件（-WhatIf 未执行）"
    }

    $backup = Save-Backup $ManifestPath
    Set-ManifestField $sourceNode "lastWriteUtcTicks" ([long]$source.LastWriteTimeUtc.Ticks)
    Set-ManifestField $sourceNode "sha256" $hash
    Set-ManifestField $record "fingerprintMode" "hash"
    Set-ManifestField $record "fingerprintBackfilledUtc" $stampUtc
    Set-ManifestField $record "fingerprintBackfillSource" "Repair-ResumeManifest.ps1（按大小+修改时间认定同源，时间取自 $ticksSource）"
    Write-ManifestFile $ManifestPath $record 8
    $row.Adopted = $true
    $detail = "已补写内容指纹（时间戳来源 $ticksSource）"
    if ($backup) { $detail += "；备份 $([IO.Path]::GetFileName($backup))" }
    return Complete-Row $row "ADOPTED" $detail
}

# ---------------------------------------------------------------------------
# 入口：收集清单 -> 逐条判定 -> 汇总
# ---------------------------------------------------------------------------
$targets = New-Object System.Collections.Generic.List[string]
# V3.29.63：同一份清单可能既被主目录扫到、又被历史目录扫到（用户把旧目录当 -Path，同时又跟了链），
# 按绝对路径去重，避免同一条被补写两次、报告里出现两行。
$targetSeen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)

function Add-ManifestTarget([string]$FilePath) {
    $full = [IO.Path]::GetFullPath($FilePath)
    if ($targetSeen.Add($full)) { $targets.Add($full) }
}

function Add-ManifestsUnderDirectory([string]$Directory) {
    foreach ($file in Get-ChildItem -LiteralPath $Directory -Recurse -File -ErrorAction SilentlyContinue) {
        $name = $file.Name
        if ($name.EndsWith($videoSuffix, [StringComparison]::OrdinalIgnoreCase)) {
            if ($Kind -ne "Image") { Add-ManifestTarget $file.FullName }
        } elseif ($name.EndsWith($imageSuffix, [StringComparison]::OrdinalIgnoreCase)) {
            if ($Kind -ne "Video") { Add-ManifestTarget $file.FullName }
        }
    }
}

function Get-LegacyManifestDirectories([string]$Root) {
    # 队列把历史主目录写成 <主目录>\.legacy-dirs.txt，一行一个绝对路径、UTF-8 无 BOM、只增不减
    # （ManifestPaths.WriteLegacyList）；引擎侧读清单已按这条链走（3.29.53），这里用同一口径读。
    # 继续往下跟是因为旧主目录自己也可能留着一份列表（改过两次目录）；visited 防环，不设深度上限。
    $found = New-Object System.Collections.Generic.List[string]
    $visited = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $pending = New-Object 'System.Collections.Generic.Queue[string]'
    $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd([char]92, [char]47)
    [void]$visited.Add($rootFull)
    $pending.Enqueue($rootFull)
    while ($pending.Count -gt 0) {
        $current = $pending.Dequeue()
        $listFile = Join-Path $current ".legacy-dirs.txt"
        if (-not (Test-Path -LiteralPath $listFile -PathType Leaf)) { continue }
        foreach ($rawLine in @(Get-Content -LiteralPath $listFile -ErrorAction SilentlyContinue)) {
            $line = ([string]$rawLine).Trim()
            if ([string]::IsNullOrWhiteSpace($line) -or $line.StartsWith("#")) { continue }
            $full = ""
            try {
                $expanded = [Environment]::ExpandEnvironmentVariables($line)
                $full = [IO.Path]::GetFullPath($expanded).TrimEnd([char]92, [char]47)
            } catch {
                Write-Warning "历史清单目录写法读不懂，已跳过：$line"
                continue
            }
            if (-not $visited.Add($full)) { continue }
            if (-not (Test-Path -LiteralPath $full -PathType Container)) {
                # 目录被删/盘没挂上都在这里：只是"这份链少一段"，不影响主目录该做的活。
                Write-Warning "历史清单目录不存在，已跳过：$full（来自 $listFile）"
                continue
            }
            $found.Add($full)
            $pending.Enqueue($full)
        }
    }
    return $found
}

foreach ($entry in $Path) {
    if (-not (Test-Path -LiteralPath $entry)) { throw "路径不存在：$entry" }
    $item = Get-Item -LiteralPath $entry
    if ($item.PSIsContainer) {
        Add-ManifestsUnderDirectory $item.FullName
        if ($FollowLegacyDirs) {
            $legacyDirs = @(Get-LegacyManifestDirectories $item.FullName)
            if ($legacyDirs.Count -gt 0) {
                Write-Host ("跟随历史清单目录 {0} 个：{1}" -f $legacyDirs.Count, ($legacyDirs -join "；"))
            } else {
                Write-Verbose "这条路径下没有 .legacy-dirs.txt，或列表是空的：$($item.FullName)"
            }
            foreach ($legacyDir in $legacyDirs) { Add-ManifestsUnderDirectory $legacyDir }
        }
    } elseif ($item.Name.EndsWith($videoSuffix, [StringComparison]::OrdinalIgnoreCase)) {
        if ($Kind -ne "Image") { Add-ManifestTarget $item.FullName }
    } elseif ($item.Name.EndsWith($imageSuffix, [StringComparison]::OrdinalIgnoreCase)) {
        if ($Kind -ne "Video") { Add-ManifestTarget $item.FullName }
    } else {
        throw "不是本工具认识的清单文件（应以 $videoSuffix 或 $imageSuffix 结尾）：$($item.FullName)"
    }
}

if ($targets.Count -eq 0) {
    Write-Host "没有找到清单文件，什么都没做。" -ForegroundColor Yellow
    return
}

$results = New-Object System.Collections.Generic.List[object]
foreach ($manifestPath in $targets) {
    # V3.29.36：先收走这个目录里上几次崩溃留下的孤儿临时文件（同一目录本进程只扫一次）。
    # 放在扫描循环里而不是写入路径上：这次没有清单需要补写时，孤儿也得被清掉。
    Remove-StaleManifestTemps -ManifestPath $manifestPath
    try {
        if ($manifestPath.EndsWith($videoSuffix, [StringComparison]::OrdinalIgnoreCase)) {
            $results.Add((Repair-VideoManifest $manifestPath))
        } else {
            $results.Add((Repair-ImageManifest $manifestPath))
        }
    } catch {
        $row = New-Row "Unknown" $manifestPath
        $results.Add((Complete-Row $row "FAILED" $_.Exception.Message))
    }
}

$order = @("ADOPTED", "WOULD_ADOPT", "ALREADY_OK", "SKIP_SOURCE_CONTENT_CHANGED", "SKIP_SOURCE_CHANGED", "SKIP_OUTPUT_SIZE_MISMATCH", "SKIP_OUTPUT_SIZE_UNKNOWN", "SKIP_OUTPUT_MISSING", "SKIP_OUTPUT_NOT_FOUND", "SKIP_SOURCE_MISSING", "SKIP_NO_MTIME", "SKIP_NO_SOURCE_NODE", "SKIP_OLD_SCHEMA", "FAILED")
foreach ($status in $order) {
    $group = @($results | Where-Object { $_.Status -eq $status })
    if ($group.Count -eq 0) { continue }
    foreach ($result in $group) {
        $color = switch ($status) {
            "ADOPTED" { "Green" }
            "WOULD_ADOPT" { "Cyan" }
            "FAILED" { "Red" }
            default { if ($status -eq "ALREADY_OK") { "DarkGray" } else { "Yellow" } }
        }
        Write-Host ("[{0}] {1} | {2}" -f $status, $result.Manifest, $result.Detail) -ForegroundColor $color
    }
}

$adopted = @($results | Where-Object { $_.Status -eq "ADOPTED" }).Count
$would = @($results | Where-Object { $_.Status -eq "WOULD_ADOPT" }).Count
$ok = @($results | Where-Object { $_.Status -eq "ALREADY_OK" }).Count
$skipped = @($results | Where-Object { $_.Status -like "SKIP_*" }).Count
$failed = @($results | Where-Object { $_.Status -eq "FAILED" }).Count
Write-Host ""
Write-Host ("清单 {0} 个：补写 {1}，-WhatIf 待补写 {2}，无需改动 {3}，跳过 {4}，失败 {5}" -f $results.Count, $adopted, $would, $ok, $skipped, $failed)

if (-not [string]::IsNullOrWhiteSpace($ReportPath)) {
    $csv = ($results | ConvertTo-Csv -NoTypeInformation) -join "`r`n"
    [IO.File]::WriteAllText($ReportPath, $csv + "`r`n", (New-Object Text.UTF8Encoding($true)))
    Write-Host "逐条结果：$ReportPath"
}

if ($failed -gt 0) { exit 1 }
