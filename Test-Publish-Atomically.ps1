#Requires -Version 7.0
# TEST-COUNT: 23
# 单元回归：lib\Fbe.Common.ps1 的 Publish-FileAtomically（V3.29.19 起视频与音频共用这一份）
# 与清单事务三件套 Backup-ManifestBeforePublish / Restore-ManifestBackup / Complete-ManifestPublish（V3.29.121）。
# 背景：音频引擎以前只有裸 [IO.File]::Replace，exFAT/FAT32 移动硬盘与部分 SMB 共享不支持 ReplaceFile，
# 覆盖发布会直接失败；视频引擎有"备份 + 回退 + 回滚"，但两份实现各自维护。
# 覆盖：目标不存在直接移动；目标存在且未授权 → 拒绝；NTFS 原子替换；Replace 不可用 → 备份回退；
# 覆盖失败 → 回滚旧文件；回滚前提（备份旧文件）就失败时旧文件仍在、源文件不动。
# 不依赖 ffmpeg / libvips：临时文件与目标都是几字节文本。真实的 exFAT/SMB 不能在本机造出来，
# 回退路径用 -ForceFallback（明确的测试缝）触发；回滚用"源文件被独占打开"制造移动失败。
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'lib\Fbe.Common.ps1')

$root = Join-Path ([IO.Path]::GetTempPath()) ('fbe-publish-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $root -Force | Out-Null

$script:passed = 0
$script:failed = 0
function Check([string]$Name, [bool]$Pass, [string]$Detail) {
    $verdict = if ($Pass) { 'PASS' } else { 'FAIL' }
    Write-Host ("{0} {1}（{2}）" -f $verdict, $Name, $Detail)
    if ($Pass) { $script:passed++ } else { $script:failed++ }
}

function New-Text([string]$Path, [string]$Text) {
    [IO.File]::WriteAllText($Path, $Text, [Text.UTF8Encoding]::new($false))
}
function Get-FunctionText([string]$Path, [string]$Name) {
    # V3.29.124：视频引擎实现按职责拆到 lib\video\*.ps1；入口脚本先找，找不到再按文件名去模块里找。
    $candidates = @($Path)
    if ((Split-Path -Leaf $Path) -eq 'Compress-Video.ps1') {
        $moduleDir = Join-Path (Split-Path -Parent $Path) 'lib\video'
        if (Test-Path -LiteralPath $moduleDir -PathType Container) {
            $candidates += @(Get-ChildItem -LiteralPath $moduleDir -Filter '*.ps1' -File | Sort-Object Name | ForEach-Object { $_.FullName })
        }
    }
    foreach ($candidate in $candidates) {
        $tokens = $null; $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($candidate, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count -gt 0) { throw "$candidate 有语法错误：$($parseErrors[0].Message)" }
        $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name }, $true) | Select-Object -First 1
        if ($null -ne $fn) { return $fn.Extent.Text }
    }
    throw "找不到函数 $Name（$Path 与 lib\video\*.ps1）"
}
function Read-Text([string]$Path) { [IO.File]::ReadAllText($Path) }
function Get-Backups { @(Get-ChildItem -LiteralPath $root -Filter '*.fbe-bak-*' -Force -ErrorAction SilentlyContinue) }

try {
    # ---- 1. 目标不存在：直接移动 ----
    $src = Join-Path $root 'case1.partial.flac'
    $dst = Join-Path $root 'case1.flac'
    New-Text $src 'NEW-1'
    $result = Publish-FileAtomically -Source $src -Destination $dst
    Check '目标不存在：直接移动且不产生备份' `
        ((Read-Text $dst) -eq 'NEW-1' -and -not (Test-Path -LiteralPath $src) -and -not $result.Fallback -and @(Get-Backups).Count -eq 0) `
        "dest=$(Read-Text $dst) fallback=$($result.Fallback)"

    # ---- 2. 目标存在、没给 -Overwrite：拒绝，两份文件都不动 ----
    $src = Join-Path $root 'case2.partial.flac'
    $dst = Join-Path $root 'case2.flac'
    New-Text $src 'NEW-2'
    New-Text $dst 'OLD-2'
    $threw = $false
    $message = ''
    try { Publish-FileAtomically -Source $src -Destination $dst | Out-Null }
    catch { $threw = $true; $message = $_.Exception.Message }
    Check '目标存在且未授权：抛错且两份文件不变' `
        ($threw -and $message -like '*目标文件已存在*' -and (Read-Text $dst) -eq 'OLD-2' -and (Read-Text $src) -eq 'NEW-2') `
        "threw=$threw msg=$message"

    # ---- 3. -Overwrite：走 Replace（NTFS），新内容就位、无备份残留 ----
    New-Text $src 'NEW-3'
    $result = Publish-FileAtomically -Source $src -Destination $dst -Overwrite
    Check '-Overwrite：原子替换成功且无备份残留' `
        ((Read-Text $dst) -eq 'NEW-3' -and -not $result.Fallback -and @(Get-Backups).Count -eq 0) `
        "dest=$(Read-Text $dst) fallback=$($result.Fallback) bak=$(@(Get-Backups).Count)"

    # ---- 4. Replace 不可用（-ForceFallback）：备份旧文件后移动新文件 ----
    $src = Join-Path $root 'case4.partial.flac'
    $dst = Join-Path $root 'case4.flac'
    New-Text $src 'NEW-4'
    New-Text $dst 'OLD-4'
    $events = [System.Collections.Generic.List[object]]::new()
    $result = Publish-FileAtomically -Source $src -Destination $dst -Overwrite -ForceFallback -OnEvent {
        param([string]$Name, [string]$Level, [string]$Message, [hashtable]$Data)
        $events.Add([pscustomobject]@{ Name = $Name; Level = $Level; Message = $Message; Data = $Data })
    }
    $fallbackEvent = @($events | Where-Object Name -eq 'publish-replace-fallback')
    Check '回退：替换不可用时备份旧文件并完成发布' `
        ($result.Fallback -and (Read-Text $dst) -eq 'NEW-4' -and $fallbackEvent.Count -eq 1 -and @(Get-Backups).Count -eq 0) `
        "fallback=$($result.Fallback) dest=$(Read-Text $dst) 事件=$($fallbackEvent.Count) bak=$(@(Get-Backups).Count)"

    # ---- 5. 回滚：备份完成后移动新文件失败 → 旧文件必须回来 ----
    $src = Join-Path $root 'case5.partial.flac'
    $dst = Join-Path $root 'case5.flac'
    New-Text $src 'NEW-5'
    New-Text $dst 'OLD-5'
    $events = [System.Collections.Generic.List[object]]::new()
    $handle = [IO.File]::Open($src, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
    $threw = $false
    $message = ''
    try {
        Publish-FileAtomically -Source $src -Destination $dst -Overwrite -OnEvent {
            param([string]$Name, [string]$Level, [string]$Message, [hashtable]$Data)
            $events.Add([pscustomobject]@{ Name = $Name; Level = $Level; Message = $Message; Data = $Data })
        } | Out-Null
    } catch { $threw = $true; $message = $_.Exception.Message }
    finally { $handle.Dispose() }
    $rollbackEvent = @($events | Where-Object Name -eq 'publish-rollback')
    Check '回滚：发布失败后旧文件被放回、源文件仍在' `
        ($threw -and (Read-Text $dst) -eq 'OLD-5' -and (Test-Path -LiteralPath $src) -and
         $rollbackEvent.Count -eq 1 -and @(Get-Backups).Count -eq 0) `
        "threw=$threw dest=$(Read-Text $dst) 回滚事件=$($rollbackEvent.Count) bak=$(@(Get-Backups).Count) msg=$message"

    # ---- 6. 连备份都失败（目标被独占打开）：旧文件原地不动，源文件也不动 ----
    $src = Join-Path $root 'case6.partial.flac'
    $dst = Join-Path $root 'case6.flac'
    New-Text $src 'NEW-6'
    New-Text $dst 'OLD-6'
    $handle = [IO.File]::Open($dst, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    $threw = $false
    try { Publish-FileAtomically -Source $src -Destination $dst -Overwrite | Out-Null }
    catch { $threw = $true }
    finally { $handle.Dispose() }
    Check '备份失败：旧文件原地不动、源文件不被消耗' `
        ($threw -and (Read-Text $dst) -eq 'OLD-6' -and (Read-Text $src) -eq 'NEW-6' -and @(Get-Backups).Count -eq 0) `
        "threw=$threw dest=$(Read-Text $dst) src=$(Read-Text $src)"

    # ---- 8. 上次回退发布死在半路（目标已改名、新文件未就位）：先回收备份，别让文件"凭空消失" ----
    # V3.29.24：覆盖式移动之前就崩溃/掉电会留下"目标不存在 + `.fbe-bak-*` 还在"的现场。
    $crashDir = Join-Path $root 'case8'
    New-Item -ItemType Directory -Path $crashDir -Force | Out-Null
    $src = Join-Path $crashDir 'case8.partial.mp4'
    $dst = Join-Path $crashDir 'case8.mp4'
    New-Text $src 'NEW-8'
    New-Text ($dst + '.fbe-bak-20260101-000000-000') 'OLD-8'
    $events = [System.Collections.Generic.List[object]]::new()
    $threw = $false
    $message = ''
    try {
        Publish-FileAtomically -Source $src -Destination $dst -OnEvent {
            param([string]$Name, [string]$Level, [string]$Message, [hashtable]$Data)
            $events.Add([pscustomobject]@{ Name = $Name; Level = $Level; Message = $Message; Data = $Data })
        } | Out-Null
    } catch { $threw = $true; $message = $_.Exception.Message }
    $recoverEvent = @($events | Where-Object Name -eq 'publish-backup-recovered')
    $leftovers = @(Get-ChildItem -LiteralPath $crashDir -Filter '*.fbe-bak-*' -File -ErrorAction SilentlyContinue)
    Check '孤儿备份：目标缺失时先把旧文件移回，再按"目标已存在"拒绝覆盖' `
        ($threw -and $message -like '*目标文件已存在*' -and (Read-Text $dst) -eq 'OLD-8' -and
         $recoverEvent.Count -eq 1 -and $leftovers.Count -eq 0) `
        "threw=$threw dest=$(Read-Text $dst) 回收事件=$($recoverEvent.Count) 残留备份=$($leftovers.Count)"

    # ---- 9. 回收后再给 -Overwrite：新文件就位、不残留备份 ----
    New-Text $src 'NEW-9'
    Publish-FileAtomically -Source $src -Destination $dst -Overwrite | Out-Null
    Check '孤儿备份 + -Overwrite：恢复后正常覆盖，备份不残留' `
        ((Read-Text $dst) -eq 'NEW-9' -and
         @(Get-ChildItem -LiteralPath $crashDir -Filter '*.fbe-bak-*' -File -ErrorAction SilentlyContinue).Count -eq 0) `
        "dest=$(Read-Text $dst)"
    $missing = Join-Path $root 'case7.partial.flac'
    $dst = Join-Path $root 'case7.flac'
    New-Text $dst 'OLD-7'
    $threw = $false
    $message = ''
    try { Publish-FileAtomically -Source $missing -Destination $dst -Overwrite | Out-Null }
    catch { $threw = $true; $message = $_.Exception.Message }
    Check '源文件缺失：拒绝发布且目标不动' `
        ($threw -and $message -like '*临时文件不存在*' -and (Read-Text $dst) -eq 'OLD-7') `
        "threw=$threw msg=$message"

    # ---- 10. 跨卷发布（V3.29.48，FAT32 U 盘实测后补的用例）----
    # 真实场景是 U 盘/移动硬盘（exFAT/FAT32）或 SMB。要点：Move(src,dst,true) 跨卷时是"复制 + 删源"，
    # 返回成功不代表原子，中途掉电会留下半截目标；实现改成先复制到目标卷的 .fbe-stage-* 再改名。
    # 本机有第二个可用卷时真跑，没有就 SKIP（托管 Runner 常见单卷）。
    $tempRoot = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath([IO.Path]::GetTempPath()))
    $otherRoot = $null
    foreach ($drive in [IO.DriveInfo]::GetDrives()) {
        if (-not $drive.IsReady) { continue }
        if ($drive.DriveType -ne [IO.DriveType]::Fixed -and $drive.DriveType -ne [IO.DriveType]::Removable) { continue }
        if ([string]::Equals($drive.RootDirectory.FullName, $tempRoot, [StringComparison]::OrdinalIgnoreCase)) { continue }
        if ($drive.AvailableFreeSpace -lt 64MB) { continue }
        $otherRoot = $drive.RootDirectory.FullName
        break
    }
    if ($null -eq $otherRoot) {
        Write-Host ("SKIP 跨卷发布：本机只有 {0} 一个可用卷" -f $tempRoot)
    } else {
        $crossDir = Join-Path $otherRoot ('fbe-publish-cross-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        try {
            New-Item -ItemType Directory -Path $crossDir -Force | Out-Null

            # 10a. 覆盖已有文件
            $src = Join-Path $root 'case10.partial.mp4'
            $dst = Join-Path $crossDir 'case10.mp4'
            New-Text $src 'NEW-10'
            New-Text $dst 'OLD-10'
            $r = Publish-FileAtomically -Source $src -Destination $dst -Overwrite
            $stage = @(Get-ChildItem -LiteralPath $crossDir -Filter '.fbe-stage-*' -File -Force -ErrorAction SilentlyContinue)
            $bak = @(Get-ChildItem -LiteralPath $crossDir -Filter '*.fbe-bak-*' -File -Force -ErrorAction SilentlyContinue)
            Check '跨卷覆盖：先复制到目标卷的临时名再改名，内容正确且不留 stage/备份' `
                ((Read-Text $dst) -eq 'NEW-10' -and $r.Fallback -and -not (Test-Path -LiteralPath $src) -and
                 $stage.Count -eq 0 -and $bak.Count -eq 0) `
                "root=$otherRoot dest=$(Read-Text $dst) fallback=$($r.Fallback) stage=$($stage.Count) bak=$($bak.Count)"

            # 10b. 目标不存在：同样不能出现半截目标
            $src2 = Join-Path $root 'case10b.partial.mp4'
            $dst2 = Join-Path $crossDir 'case10b.mp4'
            New-Text $src2 'FRESH-10'
            $r2 = Publish-FileAtomically -Source $src2 -Destination $dst2
            $stage2 = @(Get-ChildItem -LiteralPath $crossDir -Filter '.fbe-stage-*' -File -Force -ErrorAction SilentlyContinue)
            Check '跨卷新建：目标出现即完整（stage 后改名），源被清理、无残留' `
                ((Read-Text $dst2) -eq 'FRESH-10' -and $r2.Fallback -and -not (Test-Path -LiteralPath $src2) -and
                 $stage2.Count -eq 0) `
                "root=$otherRoot dest=$(Read-Text $dst2) fallback=$($r2.Fallback) stage=$($stage2.Count)"
        }
        finally {
            Remove-Item -LiteralPath $crossDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    # ---- 11~18. 清单事务（V3.29.121）：发布失败不该丢掉旧产物的来源清单 ----
    # 背景：旧顺序是"先删旧清单 → 再发布"。发布失败、旧产物回滚成功时，产物还在而清单没了，
    # 下次续跑会把这份产物当成"无来源清单的文件"，只能人工处理。反过来也不能"失败就一律恢复"：
    # 目标位置可能已被别的实例换成新文件，把旧清单放回去就是拿它给陌生产物背书。
    # 判据只能有一个——目标里还是不是发布前那个文件（大小 + 修改时间）。
    $txDir = Join-Path $root 'manifest-tx'
    New-Item -ItemType Directory -Path $txDir -Force | Out-Null
    $txDest = Join-Path $txDir 'video.mp4'
    $txManifest = Join-Path $txDir 'video.mp4-abc123.ffmpeg-batch.json'
    $txLegacy = $txDest + '.ffmpeg-batch.json'
    $mbak = { @(Get-ChildItem -LiteralPath $txDir -Filter '*.fbe-mbak-*' -File -Force -ErrorAction SilentlyContinue) }

    # 11. 成功发布：旧清单先进备份、随发布成功一起清掉
    New-Text $txDest 'OLD-11'
    New-Text $txManifest '{"old":11}'
    $src = Join-Path $txDir 'video.partial.mp4'
    New-Text $src 'NEW-11'
    $tx = Backup-ManifestBeforePublish -Paths @($txManifest, $txLegacy) -Destination $txDest
    $movedOut = (-not (Test-Path -LiteralPath $txManifest)) -and @(& $mbak).Count -eq 1
    Publish-FileAtomically -Source $src -Destination $txDest -Overwrite | Out-Null
    Complete-ManifestPublish -Transaction $tx | Out-Null
    Check '清单事务：发布成功清掉旧清单备份（发布期间旧清单不在原位，成功后不留 .fbe-mbak-）' `
        ($movedOut -and (Read-Text $txDest) -eq 'NEW-11' -and -not (Test-Path -LiteralPath $txManifest) -and @(& $mbak).Count -eq 0) `
        "移出=$movedOut dest=$(Read-Text $txDest) 残留备份=$(@(& $mbak).Count)"

    # 12. 发布失败但旧产物回滚到位：两份旧清单都要原样回来
    New-Text $txDest 'OLD-12'
    New-Text $txManifest '{"old":12}'
    New-Text $txLegacy '{"legacy":12}'
    $src = Join-Path $txDir 'video.partial.mp4'
    New-Text $src 'NEW-12'
    $tx = Backup-ManifestBeforePublish -Paths @($txManifest, $txLegacy) -Destination $txDest
    $handle = [IO.File]::Open($src, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None)
    $threw = $false
    try { Publish-FileAtomically -Source $src -Destination $txDest -Overwrite | Out-Null }
    catch { $threw = $true }
    finally { $handle.Dispose() }
    $verdict = Restore-ManifestBackup -Transaction $tx
    Check '清单事务：发布失败、旧产物回滚到位时两份旧清单都放回原位' `
        ($threw -and $verdict -eq 'restored' -and (Read-Text $txDest) -eq 'OLD-12' -and
         (Read-Text $txManifest) -eq '{"old":12}' -and (Read-Text $txLegacy) -eq '{"legacy":12}' -and @(& $mbak).Count -eq 0) `
        "verdict=$verdict dest=$(Read-Text $txDest) 备份=$(@(& $mbak).Count)"

    # 13. 目标已被别的程序换成新文件（发布竞态）：旧清单不能放回去
    New-Text $txDest 'OLD-13'
    New-Text $txManifest '{"old":13}'
    $tx = Backup-ManifestBeforePublish -Paths @($txManifest) -Destination $txDest
    New-Text $txDest 'FOREIGN-13'
    $events = [System.Collections.Generic.List[object]]::new()
    $verdict = Restore-ManifestBackup -Transaction $tx -OnEvent {
        param([string]$Name, [string]$Level, [string]$Message, [hashtable]$Data)
        $events.Add([pscustomobject]@{ Name = $Name; Level = $Level; Message = $Message; Data = $Data })
    }
    $keptEvent = @($events | Where-Object Name -eq 'manifest-backup-kept')
    $keptCount = @(& $mbak).Count
    Check '清单事务：目标已换成别的文件时不恢复旧清单，备份留原处可追查' `
        ($verdict -eq 'kept' -and -not (Test-Path -LiteralPath $txManifest) -and $keptEvent.Count -eq 1 -and $keptCount -eq 1) `
        "verdict=$verdict kept事件=$($keptEvent.Count) 备份=$keptCount"
    & $mbak | Remove-Item -Force

    # 14. 目标不存在（回滚也失败，旧文件只剩备份）：不恢复清单，备份保留并留事件
    New-Text $txDest 'OLD-14'
    New-Text $txManifest '{"old":14}'
    $tx = Backup-ManifestBeforePublish -Paths @($txManifest) -Destination $txDest
    Remove-Item -LiteralPath $txDest -Force
    $verdict = Restore-ManifestBackup -Transaction $tx
    $keptCount = @(& $mbak).Count
    Check '清单事务：目标缺失时不恢复旧清单（它指向的文件已不在），备份保留' `
        ($verdict -eq 'kept' -and -not (Test-Path -LiteralPath $txManifest) -and $keptCount -eq 1) `
        "verdict=$verdict 备份=$keptCount"
    & $mbak | Remove-Item -Force

    # 15. 首次压这个产物（没有旧清单）：事务为空，成功/失败都不碰任何文件
    $freshDest = Join-Path $txDir 'fresh.mp4'
    $freshManifest = Join-Path $txDir 'fresh.mp4-abc123.ffmpeg-batch.json'
    $tx = Backup-ManifestBeforePublish -Paths @($freshManifest, ($freshDest + '.ffmpeg-batch.json')) -Destination $freshDest
    $verdict = Restore-ManifestBackup -Transaction $tx
    Check '清单事务：没有旧清单时事务为空，恢复动作是 none' `
        (@($tx.Entries).Count -eq 0 -and $verdict -eq 'none' -and -not $tx.DestinationExisted -and @(& $mbak).Count -eq 0) `
        "条目=$(@($tx.Entries).Count) verdict=$verdict existed=$($tx.DestinationExisted)"

    # 16. 同一份路径重复传、另一份不存在：只挪一次，不因为不存在的路径失败
    New-Text $txManifest '{"old":16}'
    $tx = Backup-ManifestBeforePublish -Paths @($txManifest, $txManifest, (Join-Path $txDir 'nope.json')) -Destination $txDest
    Check '清单事务：重复路径去重、缺失路径跳过（只挪真实存在的那一份）' `
        (@($tx.Entries).Count -eq 1 -and (Read-Text $tx.Entries[0].Backup) -eq '{"old":16}') `
        "条目=$(@($tx.Entries).Count)"
    & $mbak | Remove-Item -Force

    # 17~18. 接线：两个引擎的发布路径必须真的走事务，而不是又退回"发布前删清单"
    $videoText = Get-FunctionText (Join-Path $PSScriptRoot 'Compress-Video.ps1') 'Publish-Output'
    $backupAt = $videoText.IndexOf('Backup-ManifestBeforePublish')
    $publishAt = $videoText.IndexOf('Publish-FileAtomically')
    Check '清单事务：视频引擎在发布前备份清单、失败恢复、成功清理，且不再发布前直接删' `
        ($backupAt -gt 0 -and $publishAt -gt $backupAt -and
         $videoText.Contains('Restore-ManifestBackup') -and $videoText.Contains('Complete-ManifestPublish') -and
         -not $videoText.Contains('Remove-Item -LiteralPath $manifestPath')) `
        "备份@$backupAt 发布@$publishAt"

    # V3.29.125 Phase 1：图片引擎函数拆到 lib\image\*.ps1，接线检查按入口+模块合并文本。
    $imageEntry = Join-Path $PSScriptRoot 'Compress-Image.ps1'
    $imageSources = @($imageEntry) + @(Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'lib\image') -Filter '*.ps1' -File -ErrorAction SilentlyContinue | Sort-Object Name | ForEach-Object { $_.FullName })
    $imageText = (@($imageSources | ForEach-Object { [IO.File]::ReadAllText($_) }) -join "`n")
    $imageBackupAt = $imageText.IndexOf('Backup-ManifestBeforePublish')
    $imagePublishAt = $imageText.IndexOf('Publish-FileAtomically -Source $target.Partial')
    Check '清单事务：图片引擎同样在发布前备份、失败恢复、成功清理，不再发布前直接删' `
        ($imageBackupAt -gt 0 -and $imagePublishAt -gt $imageBackupAt -and
         $imageText.Contains('Restore-ManifestBackup') -and $imageText.Contains('Complete-ManifestPublish') -and
         -not $imageText.Contains('Remove-Item -LiteralPath $publishedManifest')) `
        "备份@$imageBackupAt 发布@$imagePublishAt"

    # 19. 跨卷/远端 SMB 断链遗留的 .fbe-stage-*：只清理同一目标哈希的残留，不碰其它目标
    $staleDir = Join-Path $root 'stale-stage'
    New-Item -ItemType Directory -Path $staleDir -Force | Out-Null
    $staleDest = Join-Path $staleDir 'target.mp4'
    $staleKey = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
        [Text.Encoding]::UTF8.GetBytes($staleDest.ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant()
    $otherKey = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
        [Text.Encoding]::UTF8.GetBytes(($staleDest + '.other').ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant()
    $staleFile = Join-Path $staleDir (".fbe-stage-$staleKey-deadbeef.mp4")
    $otherStage = Join-Path $staleDir (".fbe-stage-$otherKey-keep.mp4")
    New-Text $staleFile 'STALE-PARTIAL'
    New-Text $otherStage 'OTHER-PARTIAL'
    $src = Join-Path $staleDir 'target.partial.mp4'
    New-Text $src 'NEW-19'
    $events = [System.Collections.Generic.List[string]]::new()
    Publish-FileAtomically -Source $src -Destination $staleDest -OnEvent {
        param($name, $level, $message, $data)
        $events.Add([string]$name)
    } | Out-Null
    Check '断链遗留 stage：发布前按目标哈希清理自己的残留，不动其它目标' `
        ((Read-Text $staleDest) -eq 'NEW-19' -and -not (Test-Path -LiteralPath $staleFile) -and
         (Test-Path -LiteralPath $otherStage) -and $events.Contains('publish-stale-stage-removed')) `
        "stale存在=$(Test-Path -LiteralPath $staleFile) other存在=$(Test-Path -LiteralPath $otherStage) 事件=$($events -join ',')"
    # 20. 通用原子写（清单 / sidecar 走 Write-TextFileAtomically）：新建与覆盖都保留内容
    $atomPath = Join-Path $root 'atom.txt'
    Write-TextFileAtomically -Path $atomPath -Text 'v1'
    $okNew = (Test-Path -LiteralPath $atomPath) -and ((Read-Text $atomPath) -eq 'v1')
    Write-TextFileAtomically -Path $atomPath -Text 'v2-中文'
    $okOver = (Read-Text $atomPath) -eq 'v2-中文'
    Check '原子写：Write-TextFileAtomically 新建与覆盖都正确（回退分支不蒸发目标）' ($okNew -and $okOver) "new=$okNew over=$okOver"

    # 21. 音频发布接线：Publish-AudioFile 接收 -Overwrite，不再硬编码 -Overwrite:$true
    $audioOutText = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'lib\audio\AudioOutput.ps1'))
    Check '音频发布：Publish-AudioFile 接收 -Overwrite，不再硬编码 -Overwrite:$true' `
        ($audioOutText.Contains('[switch]$Overwrite') -and $audioOutText.Contains('-Overwrite:$Overwrite') -and -not $audioOutText.Contains('-Overwrite:$true')) `
        "含switch=$($audioOutText.Contains('[switch]$Overwrite'))"

    # 22. 音频发布接线：按续跑门禁传 -Overwrite:$allowReplace，竞态记 SKIPPED_UNTRACKED_EXISTING
    #（注释里保留"旧实现固定 -Overwrite:$true"的说明，故这里不否证 $true，只正证门禁传参与竞态分支）
    $audioMainText = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Compress-Audio.ps1'))
    Check '音频发布：按门禁传 -Overwrite:$allowReplace，竞态记 SKIPPED_UNTRACKED_EXISTING' `
        ($audioMainText.Contains('-Overwrite:$allowReplace') -and $audioMainText.Contains('SKIPPED_UNTRACKED_EXISTING')) `
        "allowReplace=$($audioMainText.Contains('-Overwrite:$allowReplace'))"
}
finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ("`nPublish-FileAtomically 单测：PASS {0} / FAIL {1}" -f $script:passed, $script:failed)
if ($script:failed -gt 0) { exit 1 }
exit 0
