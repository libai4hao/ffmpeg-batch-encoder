#Requires -Version 7.0
# 公共库 内部模块：CommonPublish.ps1（V3.29.125 Phase 1，自 lib\Fbe.Common.ps1 按职责拆出）。
# 由 lib\Fbe.Common.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Publish-FileAtomically {
    # 把已经验证过的临时产物发布到目标路径（V3.29.19：视频与音频共用这一份实现）。
    #
    # 目标不存在：直接移动（同目录临时文件 → 目标，同一卷，原子）。
    # 目标存在且允许覆盖：优先 [IO.File]::Replace —— 任意时刻目标都是完整文件。
    # 但 ReplaceFile 并非到处可用：exFAT/部分 SMB 共享、跨卷替换会直接拒绝，
    # 而输出到这类卷是预期用法（V3.29.123 实测：Windows 11 上 FAT32 卷的 Replace 实际会成功，
    # 不能假设"FAT 一律拒绝"；真实回退由 Test-Publish-RealVolume 的跨卷 → FAT 用例验证）。
    # Replace 不可用时回退到"旧文件先改名备份 → 移动新文件"：
    #   - 移动失败：删掉半截目标、把备份移回去（宁可留旧文件，也不让目录里什么都没有）；
    #   - 回滚也失败：保留备份路径并通过事件说清楚，绝不静默丢文件。
    # 事件回调（-OnEvent）拿到 (事件名, 级别, 一句话, 附加字段)，视频接 Write-Log、音频接 Write-Event。
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination,
        [switch]$Overwrite,
        [string]$BackupSuffix = '.fbe-bak-',
        [scriptblock]$OnEvent,
        # 测试缝：跳过 File.Replace 直接走回退路径（真实的 exFAT/SMB 环境没法在单测里造出来）。
        # 引擎永远不传这个开关。
        [switch]$ForceFallback
    )
    $emit = {
        param([string]$Name, [string]$Level, [string]$Message, [hashtable]$Data)
        if ($null -ne $OnEvent) { & $OnEvent $Name $Level $Message $Data }
    }

    if (-not (Test-Path -LiteralPath $Source -PathType Leaf)) { throw "要发布的临时文件不存在：$Source" }

    # V3.29.24：上一次回退发布若死在"旧文件已改名、新文件还没就位"这两步之间（掉电、强杀、
    # 蓝屏），目标会不存在而 .fbe-bak-* 备份还在原地，对用户表现为"文件凭空消失"，
    # 下一次续跑又会把它当缺失重压。这里先把最新的备份移回目标，再按正常流程发布。
    if (-not (Test-Path -LiteralPath $Destination)) {
        # 每次发布都多一次目录枚举，用 .NET 的 GetFiles（比 Get-ChildItem 轻）而不是管线。
        $backupPattern = [IO.Path]::GetFileName($Destination) + $BackupSuffix + '*'
        $backupDir = [IO.Path]::GetDirectoryName($Destination)
        if (-not [string]::IsNullOrEmpty($backupDir) -and (Test-Path -LiteralPath $backupDir -PathType Container)) {
            $orphanPath = $null
            $orphanTime = [DateTime]::MinValue
            foreach ($candidate in [IO.Directory]::GetFiles($backupDir, $backupPattern)) {
                $stamp = [IO.File]::GetLastWriteTimeUtc($candidate)
                if ($stamp -gt $orphanTime) { $orphanTime = $stamp; $orphanPath = $candidate }
            }
            if ($null -ne $orphanPath) {
                [IO.File]::Move($orphanPath, $Destination)
                & $emit 'publish-backup-recovered' 'WARN' `
                    ("发现上次发布遗留的旧文件备份，已移回目标再继续：{0}" -f $Destination) `
                    @{ output = $Destination; backup = $orphanPath }
            }
        }
    }

    # V3.29.139：跨卷/远端 SMB 发布的临时落点按目标路径哈希命名，并在每次发布前清理同一目标
    # 上次因断链/强杀遗留的 .fbe-stage-*。否则断链时 catch 里的删除也会失败，残留文件会在共享上
    # 永久占空间；按目标哈希隔离，不会误删其它文件或其它目标并发中的临时落点。
    $destFull = [IO.Path]::GetFullPath($Destination)
    $destDir = [IO.Path]::GetDirectoryName($destFull)
    $destKeyBytes = [Text.Encoding]::UTF8.GetBytes($destFull.ToLowerInvariant())
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $destKey = ([BitConverter]::ToString($sha.ComputeHash($destKeyBytes)) -replace '-', '').Substring(0, 12).ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
    $stagePrefix = ".fbe-stage-$destKey-"
    try {
        if (-not [string]::IsNullOrEmpty($destDir) -and [IO.Directory]::Exists($destDir)) {
            foreach ($staleStage in [IO.Directory]::GetFiles($destDir, $stagePrefix + '*')) {
                try {
                    [IO.File]::Delete($staleStage)
                    & $emit 'publish-stale-stage-removed' 'WARN' `
                        ("清理上次发布遗留的临时文件：{0}" -f $staleStage) `
                        @{ output = $Destination; staleStage = $staleStage }
                } catch { }
            }
        }
    } catch { }

    # V3.29.48：两端是否同卷，两条路径都要用——同卷 Move 是一次改名；跨卷 Move 是"复制 + 删源"，
    # 中途掉电会留下半截目标，而调用方以为已经原子发布完成（FAT32 U 盘实测确认了这一点）。
    $sourceRoot = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Source))
    $destRoot = [IO.Path]::GetPathRoot($destFull)
    $sameVolume = [string]::Equals($sourceRoot, $destRoot, [StringComparison]::OrdinalIgnoreCase)

    if (-not (Test-Path -LiteralPath $Destination)) {
        if ($sameVolume) {
            [IO.File]::Move($Source, $Destination)
        } else {
            # 新文件也先落到目标卷的临时名再改名：目标一旦出现就是完整的，不会暴露半截文件。
            $stageNew = Join-Path $destDir ($stagePrefix + [guid]::NewGuid().ToString('N') + [IO.Path]::GetExtension($Destination))
            try {
                [IO.File]::Copy($Source, $stageNew, $true)
                [IO.File]::Move($stageNew, $Destination)
            } catch {
                if ([IO.File]::Exists($stageNew)) { try { [IO.File]::Delete($stageNew) } catch { } }
                throw
            }
            try { [IO.File]::Delete($Source) } catch { }
        }
        return [pscustomobject]@{ Fallback = (-not $sameVolume); BackupPath = '' }
    }
    if (-not $Overwrite) { throw "目标文件已存在：$Destination" }

    $replaceException = $null
    if (-not $ForceFallback) {
        try {
            # 第三个参数必须是真正的 null：PowerShell 会把 $null 绑成空字符串，Replace 直接报 "path is empty"。
            [IO.File]::Replace($Source, $Destination, [NullString]::Value)
            return [pscustomobject]@{ Fallback = $false; BackupPath = '' }
        } catch [System.PlatformNotSupportedException], [System.IO.IOException], [System.UnauthorizedAccessException] {
            $replaceException = $_.Exception
        }
    } else {
        $replaceException = [System.PlatformNotSupportedException]::new('ForceFallback：跳过 File.Replace（测试缝）')
    }

    & $emit 'publish-replace-fallback' 'WARN' `
        ("原子替换不可用（{0}），改用带备份的覆盖式移动：{1}" -f $replaceException.GetType().Name, $Destination) `
        @{ output = $Destination; error = $replaceException.Message }

    # V3.29.24：先试"覆盖式移动"——同卷（含 exFAT/FAT32 移动硬盘与多数 SMB 共享）上它就是一次
    # 改名，目标不会出现"不存在"的窗口，以前的备份舞步只在跨卷时才真正必要。
    # V3.29.48（FAT32 U 盘实测）：Move(src,dst,true) 返回成功不代表它是同卷改名——两端不同卷时
    # Win32 内部是"复制 + 删源"，中途掉电会留下半截目标，而调用方以为已经原子发布完成。
    # 所以先明确判断两端根路径：跨卷就先把源复制到目标目录里的临时名（此时同卷），再改名；
    # 复制失败则删临时文件、按失败继续走备份舞步（源还在，最坏也是维持旧文件）。
    $stagedPath = ''
    $published = $false
    if ($sameVolume) {
        try {
            [IO.File]::Move($Source, $Destination, $true)
            $published = $true
        } catch {
            $overwriteException = $_.Exception
        }
    } else {
        try {
            $stagedPath = Join-Path $destDir ($stagePrefix + [guid]::NewGuid().ToString('N') + [IO.Path]::GetExtension($Destination))
            [IO.File]::Copy($Source, $stagedPath, $true)
            [IO.File]::Move($stagedPath, $Destination, $true)
            $published = $true
        } catch {
            $overwriteException = $_.Exception
            if (-not [string]::IsNullOrEmpty($stagedPath) -and [IO.File]::Exists($stagedPath)) {
                try { [IO.File]::Delete($stagedPath) } catch { }
            }
        }
    }
    if ($published) {
        if (-not $sameVolume) {
            # 源已经落到目标卷，删源只是清理；删不掉不算失败，调用方随后还会清自己的临时文件。
            try { [IO.File]::Delete($Source) } catch { }
        }
        return [pscustomobject]@{ Fallback = $true; BackupPath = '' }
    }
    & $emit 'publish-backup-dance' 'WARN' `
        ("覆盖式移动不可用（{0}），改用带备份的移动：{1}" -f $overwriteException.GetType().Name, $Destination) `
        @{ output = $Destination; error = $overwriteException.Message }

    $backup = $Destination + $BackupSuffix + (Get-Date -Format 'yyyyMMdd-HHmmss-fff')
    [IO.File]::Move($Destination, $backup)
    try {
        [IO.File]::Move($Source, $Destination)
    } catch {
        $moveException = $_.Exception
        try { if (Test-Path -LiteralPath $Destination) { [IO.File]::Delete($Destination) } } catch { }
        try {
            [IO.File]::Move($backup, $Destination)
            & $emit 'publish-rollback' 'ERROR' ("覆盖式发布失败，已回滚旧文件：{0}" -f $Destination) `
                @{ output = $Destination; backup = $backup; error = $moveException.Message }
        } catch {
            & $emit 'publish-rollback-failed' 'ERROR' `
                ("覆盖式发布失败且回滚失败，旧文件仍在 {0}" -f $backup) `
                @{ output = $Destination; backup = $backup; error = $moveException.Message; rollbackError = $_.Exception.Message }
        }
        throw
    }
    try { [IO.File]::Delete($backup) }
    catch { & $emit 'publish-backup-orphan' 'WARN' ("旧文件备份未能删除（不影响本次产物）：{0}" -f $backup) @{ backup = $backup } }
    return [pscustomobject]@{ Fallback = $true; BackupPath = '' }
}

