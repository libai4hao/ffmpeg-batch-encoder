#Requires -Version 7.0
# 公共库 内部模块：CommonManifest.ps1（V3.29.125 Phase 1，自 lib\Fbe.Common.ps1 按职责拆出）。
# 由 lib\Fbe.Common.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Get-CentralManifestFilePath([string]$Root, [string]$Dest, [string]$Suffix) {
    # 集中清单的规范路径：<根>\<产物名>-<产物绝对路径哈希前16位><后缀>。
    # 三个引擎同一条规则（V3.29.53 收进公共库）：按绝对路径算哈希，所以下一次运行、
    # 哪怕换了 job 目录或换了主目录，都还能按产物路径算回同一个文件名。
    $full = [IO.Path]::GetFullPath($Dest)
    $hash = Get-StringSha256 ($full.ToLowerInvariant())
    $name = Format-ManifestNamePart ([IO.Path]::GetFileName($full))
    return (Join-Path $Root ($name + "-" + $hash.Substring(0, 16) + $Suffix))
}

function Get-LegacyManifestRoots([string]$Root) {
    # R3 清单读取链第 2 层（V3.29.53）：<主目录>\.legacy-dirs.txt 里是"历史主目录"，
    # 一行一个绝对路径。队列每次启动按快照重写这份文件，引擎只读不写。
    # 主目录换过一次之后，旧位置里那些清单仍然要算数——否则整批产物会被当成无主。
    # 读不动 / 目录已不存在 → 当作没有历史目录，不影响主目录与旁车两层。
    if ([string]::IsNullOrWhiteSpace($Root)) { return @() }
    $file = Join-Path $Root ".legacy-dirs.txt"
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return @() }
    try {
        return @([IO.File]::ReadAllLines($file) |
            ForEach-Object { $_.Trim() } |
            Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Container) })
    } catch { return @() }
}

function Format-ManifestNamePart([string]$Name) {
    # 集中清单名 = 产物名 + "-" + 16 位哈希 + 后缀，比历史写法多 17 个字符；单个路径组件上限 255。
    # 产物名超过 150 就头尾各留一段（唯一性由哈希保证，产物名只是给人看的）。
    # 截断点不能落在代理对中间（V3.29.51）：半个代理对写进文件名，之后按名字拼回来就是另一个串。
    if ([string]::IsNullOrEmpty($Name) -or $Name.Length -le 150) { return $Name }
    $head = 110
    if ($head -gt 0 -and [char]::IsHighSurrogate($Name[$head - 1])) { $head-- }
    $tail = $Name.Length - 39
    if ($tail -lt $Name.Length -and [char]::IsLowSurrogate($Name[$tail])) { $tail++ }
    return ($Name.Substring(0, $head) + "~" + $Name.Substring($tail))
}

function Get-ManifestSignature([string]$Path) {
    # 读一份清单的判据字段；读不动/不是 JSON 返回 $null（调用方按"矛盾"处理：无法证明同源）。
    try {
        $text = [IO.File]::ReadAllText($Path)
        $document = $text | ConvertFrom-Json
    } catch { return $null }
    $fields = @{}
    foreach ($name in $script:ManifestSignatureFields) {
        $property = $document.PSObject.Properties[$name]
        if ($null -ne $property -and $null -ne $property.Value) { $fields[$name] = $property.Value }
    }
    return $fields
}

function Compare-ManifestProvenance([string]$Left, [string]$Right) {
    # 两份清单是否互相矛盾：返回 $null = 不矛盾（可能字段各不相同但共同字段一致），否则返回一句说明。
    # 只有两边都有的字段才比；一个共同字段都没有时按矛盾处理 —— 那等于"没有任何证据说明是同一份产物"。
    $leftFields = Get-ManifestSignature $Left
    $rightFields = Get-ManifestSignature $Right
    if ($null -eq $leftFields) { return "读不动或不是清单：$Left" }
    if ($null -eq $rightFields) { return "读不动或不是清单：$Right" }
    $common = 0
    foreach ($name in $script:ManifestSignatureFields) {
        if (-not $leftFields.ContainsKey($name) -or -not $rightFields.ContainsKey($name)) { continue }
        $common++
        if ([string]$leftFields[$name] -ne [string]$rightFields[$name]) {
            return ("{0}：{1} vs {2}（{3} / {4}）" -f $name, $leftFields[$name], $rightFields[$name],
                (Split-Path -Leaf $Left), (Split-Path -Leaf $Right))
        }
    }
    if ($common -eq 0) {
        return ("两份清单没有可比的字段（{0} / {1}）" -f (Split-Path -Leaf $Left), (Split-Path -Leaf $Right))
    }
    return $null
}

function Get-ManifestChain([string]$Root, [string]$Dest, [string]$Suffix) {
    # 清单读取链的唯一实现（V3.29.59，§4.5）：主目录 → 历史主目录 → 产物旁 sidecar。
    # 三层里可能同时存在同一份清单的多个副本（换过主目录、搬过机器、升级时留下的 sidecar）。
    # 规则：
    #   * 主目录里有 → 直接用（主目录优先，副本再多也不影响）；
    #   * 主目录没有、历史/sidecar 只有一份 → 用那一份；
    #   * 主目录没有、历史/sidecar 有多份且互相矛盾 → State=conflict、Path 指向一个不存在的规范位置，
    #     调用方按"未托管"处理（宁可让用户显式 -Overwrite / -ReplaceUntracked，也不拿一份对不上的清单
    #     去判"可以复用"——那会把上次压坏或另一份源的记录当成这次的依据）。
    # 返回 { Path, State = main|legacy|conflict|none, Copied, Detail }。
    $canonical = if ([string]::IsNullOrWhiteSpace($Root)) { $Dest + $Suffix } else { Get-CentralManifestFilePath $Root $Dest $Suffix }
    if (Test-Path -LiteralPath $canonical -PathType Leaf) {
        return [pscustomobject]@{ Path = $canonical; State = 'main'; Copied = @(); Detail = '' }
    }
    $older = New-Object System.Collections.Generic.List[string]
    foreach ($legacyRoot in (Get-LegacyManifestRoots $Root)) {
        $candidate = Get-CentralManifestFilePath $legacyRoot $Dest $Suffix
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $older.Add($candidate) }
    }
    $sidecar = $Dest + $Suffix
    if ($sidecar -ne $canonical -and (Test-Path -LiteralPath $sidecar -PathType Leaf)) { $older.Add($sidecar) }
    if ($older.Count -eq 0) {
        return [pscustomobject]@{ Path = $canonical; State = 'none'; Copied = @(); Detail = '' }
    }
    for ($i = 0; $i -lt $older.Count; $i++) {
        for ($j = $i + 1; $j -lt $older.Count; $j++) {
            $difference = Compare-ManifestProvenance $older[$i] $older[$j]
            if ($null -ne $difference) {
                return [pscustomobject]@{ Path = $canonical; State = 'conflict'; Copied = $older.ToArray(); Detail = $difference }
            }
        }
    }
    return [pscustomobject]@{ Path = $older[0]; State = 'legacy'; Copied = $older.ToArray(); Detail = '' }
}

function Backup-ManifestBeforePublish {
    # 把"即将被替换的旧清单"挪到同目录的备份名（同卷改名，原子）。返回一份事务对象：
    # 发布成功后交给 Complete-ManifestPublish 清理，失败后交给 Restore-ManifestBackup 判定恢复。
    # 目标文件的指纹一并记下，恢复与否全看"目标里还是不是原来那个文件"。
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()][string[]]$Paths = @(),
        [Parameter(Mandatory)][string]$Destination,
        [scriptblock]$OnEvent
    )
    $emit = {
        param([string]$Name, [string]$Level, [string]$Message, [hashtable]$Data)
        if ($null -ne $OnEvent) { & $OnEvent $Name $Level $Message $Data }
    }

    $existed = [IO.File]::Exists($Destination)
    $length = 0L
    $ticks = 0L
    if ($existed) {
        $info = [IO.FileInfo]::new($Destination)
        $length = $info.Length
        $ticks = $info.LastWriteTimeUtc.Ticks
    }

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
    $entries = New-Object 'System.Collections.Generic.List[object]'
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    try {
        foreach ($candidate in @($Paths)) {
            if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
            $full = [IO.Path]::GetFullPath($candidate)
            if (-not $seen.Add($full)) { continue }
            if (-not [IO.File]::Exists($full)) { continue }
            $backup = $full + $script:ManifestBackupSuffix + $stamp
            [IO.File]::Move($full, $backup)
            $entries.Add([pscustomobject]@{ Original = $full; Backup = $backup })
        }
    } catch {
        # 挪第二份时失败：把已经挪走的那几份放回去，别让一半清单停在备份名上。
        $moveError = $_.Exception.Message
        foreach ($entry in $entries) {
            try { [IO.File]::Move($entry.Backup, $entry.Original) }
            catch {
                & $emit 'manifest-backup-rollback-failed' 'ERROR' `
                    ("旧清单挪进备份后无法移回原位：{0}" -f $entry.Backup) `
                    @{ original = $entry.Original; backup = $entry.Backup; error = $_.Exception.Message }
            }
        }
        throw ("旧清单挪进事务备份失败（{0}）：{1}" -f $Destination, $moveError)
    }

    return [pscustomobject]@{
        Destination              = [IO.Path]::GetFullPath($Destination)
        DestinationExisted       = $existed
        DestinationLength        = $length
        DestinationWriteUtcTicks = $ticks
        Entries                  = $entries.ToArray()
    }
}

function Complete-ManifestPublish {
    # 新产物已经就位（发布返回成功）：旧清单的备份可以清了。此刻起"产物没有清单"是预期状态
    # （新清单随后才写），中途被打断只会退化成 untracked 可重压，不会让旧清单给新产物背书。
    # 返回没删掉的备份路径，调用方只用来记日志。
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Transaction, [scriptblock]$OnEvent)
    $emit = {
        param([string]$Name, [string]$Level, [string]$Message, [hashtable]$Data)
        if ($null -ne $OnEvent) { & $OnEvent $Name $Level $Message $Data }
    }

    $kept = New-Object 'System.Collections.Generic.List[string]'
    foreach ($entry in @($Transaction.Entries)) {
        try {
            if ([IO.File]::Exists($entry.Backup)) { [IO.File]::Delete($entry.Backup) }
        } catch {
            $kept.Add($entry.Backup)
            & $emit 'manifest-backup-orphan' 'WARN' `
                ("旧清单备份未能删除（不影响本次产物）：{0}" -f $entry.Backup) @{ backup = $entry.Backup }
        }
    }
    return $kept.ToArray()
}

function Restore-ManifestBackup {
    # 发布失败后的清单处置：只有当目标位置还是发布前那个文件（大小 + 修改时间都对得上）才把旧清单放回去。
    # 目标不存在（回滚也失败、旧文件只剩备份）或已经换成别的文件（另一个实例抢先发布）都不放——
    # 旧清单对不上它们，放回去就是拿它给别的产物背书。返回 restored / kept / none。
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Transaction, [scriptblock]$OnEvent)
    $emit = {
        param([string]$Name, [string]$Level, [string]$Message, [hashtable]$Data)
        if ($null -ne $OnEvent) { & $OnEvent $Name $Level $Message $Data }
    }

    $entries = @($Transaction.Entries)
    if ($entries.Count -eq 0) { return 'none' }

    $sameArtifact = $false
    if ($Transaction.DestinationExisted -and [IO.File]::Exists($Transaction.Destination)) {
        $info = [IO.FileInfo]::new($Transaction.Destination)
        $sameArtifact = ($info.Length -eq [long]$Transaction.DestinationLength) -and
                        ($info.LastWriteTimeUtc.Ticks -eq [long]$Transaction.DestinationWriteUtcTicks)
    }
    if (-not $sameArtifact) {
        foreach ($entry in $entries) {
            & $emit 'manifest-backup-kept' 'WARN' `
                ("发布失败，目标已不是发布前的产物，旧清单留在备份里未恢复：{0}" -f $entry.Backup) `
                @{ original = $entry.Original; backup = $entry.Backup }
        }
        return 'kept'
    }

    $restored = 0
    foreach ($entry in $entries) {
        try {
            [IO.File]::Move($entry.Backup, $entry.Original)
            $restored++
        } catch {
            & $emit 'manifest-restore-failed' 'ERROR' `
                ("旧清单未能移回原位（仍在 {0}）：{1}" -f $entry.Backup, $_.Exception.Message) `
                @{ original = $entry.Original; backup = $entry.Backup }
        }
    }
    if ($restored -gt 0) {
        & $emit 'manifest-restored' 'WARN' `
            ("发布失败，已把 {0} 份旧清单放回原位（产物仍是旧文件）" -f $restored) @{ restored = $restored }
    }
    return $(if ($restored -eq $entries.Count) { 'restored' } else { 'kept' })
}

