#Requires -Version 7.0
# TEST-COUNT: 11
# 单元回归：lib\Fbe.Common.ps1 的 Publish-FileAtomically（V3.29.19 起视频与音频共用这一份）。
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
}
finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ("`nPublish-FileAtomically 单测：PASS {0} / FAIL {1}" -f $script:passed, $script:failed)
if ($script:failed -gt 0) { exit 1 }
exit 0
