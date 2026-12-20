#Requires -Version 7.0
# TEST-COUNT: 10
# 真实卷回归（V3.29.123 / P0-06）：Publish-FileAtomically 与清单事务在"真实跨卷 NTFS"与"真实 FAT32/exFAT 卷"上的行为。
# 背景：Test-Publish-Atomically 只在同卷 NTFS 临时目录里用 -ForceFallback 测试缝模拟回退；测试缝能测代码路径，
# 不等于真实的 FAT32/exFAT 行为已经被证明。本脚本直接在两块真实卷上跑，不传 -ForceFallback：
#   - 另一块 NTFS 卷（默认自动挑一块非系统 NTFS 卷，也可 -CrossVolumeRoot 指定）：源在系统盘临时目录 → 目标在该卷 = 真实跨卷；
#   - FAT32/exFAT 卷（默认自动挑，也可 -FatRoot 指定）：源与目标同在该卷 = 真实触发 File.Replace 不支持 → 回退；
#     源在系统盘 → 目标在该卷 = 真实"跨卷 + FAT 回退"。
# 找不到对应卷（或非 Windows）时该节打印 SKIP 并跳过，不伪装通过；退出码只反映已运行的断言。

[CmdletBinding()]
param(
    [string]$CrossVolumeRoot = '',
    [string]$FatRoot = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'lib\Fbe.Common.ps1')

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
function Get-Residue([string]$Dir, [string]$Pattern) {
    @(Get-ChildItem -LiteralPath $Dir -Force -Filter $Pattern -ErrorAction SilentlyContinue)
}

$tempRoot = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath([IO.Path]::GetTempPath()))
$onWindows = [System.Runtime.InteropServices.RuntimeInformation]::IsOSPlatform([System.Runtime.InteropServices.OSPlatform]::Windows)

if ($onWindows -and (Get-Command Get-Volume -ErrorAction SilentlyContinue)) {
    $volumes = @(Get-Volume | Where-Object { $_.DriveLetter -and $_.SizeRemaining -gt 64MB })
    if (-not $CrossVolumeRoot) {
        $pick = $volumes | Where-Object {
            $_.FileSystemType -eq 'NTFS' -and ([string]$_.DriveLetter + ':\') -ne $tempRoot
        } | Sort-Object SizeRemaining -Descending | Select-Object -First 1
        if ($pick) { $CrossVolumeRoot = ([string]$pick.DriveLetter) + ':\' }
    }
    if (-not $FatRoot) {
        $pick = $volumes | Where-Object { $_.FileSystemType -in @('FAT32', 'FAT', 'exFAT') } |
            Sort-Object SizeRemaining -Descending | Select-Object -First 1
        if ($pick) { $FatRoot = ([string]$pick.DriveLetter) + ':\' }
    }
}

# ---------------- 真实跨卷 NTFS ----------------
if (-not $CrossVolumeRoot -or -not $onWindows) {
    Write-Host 'SKIP 未找到第二块可写 NTFS 卷（或非 Windows），跳过真实跨卷用例。'
} else {
    $crossVol = Get-Volume -DriveLetter $CrossVolumeRoot.Substring(0, 1)
    Check '跨卷节：目标卷确实是另一块 NTFS 卷（不是系统盘、不是测试缝）' `
        ($crossVol.FileSystemType -eq 'NTFS' -and $CrossVolumeRoot -ne $tempRoot) `
        "目标=$CrossVolumeRoot 文件系统=$($crossVol.FileSystemType) 临时根=$tempRoot"

    $crossWork = Join-Path $CrossVolumeRoot ('fbe-realvol-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $crossSrc = Join-Path ([IO.Path]::GetTempPath()) ('fbe-realvol-src-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $crossWork, $crossSrc -Force | Out-Null
    try {
        # 1) 跨卷、目标不存在：源在系统盘 → 目标在另一块 NTFS 卷；目标出现即完整，源清掉，不残留 .fbe-stage-*
        $src = Join-Path $crossSrc 'new.partial.mkv'
        $dst = Join-Path $crossWork 'new.mkv'
        $payload = 'NEW-CROSS-' + ('x' * 4096)
        New-Text $src $payload
        $result = Publish-FileAtomically -Source $src -Destination $dst
        Check '真实跨卷 NTFS：新文件发布成功、源已清理、无中间残留、标记 Fallback' `
            ((Read-Text $dst) -eq $payload -and -not (Test-Path -LiteralPath $src) -and
             @(Get-Residue $crossWork '.fbe-stage-*').Count -eq 0 -and
             @(Get-Residue $crossWork '.fbe-bak-*').Count -eq 0 -and $result.Fallback) `
            "fallback=$($result.Fallback) 残留=$(@(Get-Residue $crossWork '.fbe-stage-*').Count)"

        # 2) 跨卷、目标已存在（无 -ForceFallback）：Replace 跨卷不可用 → 回退到目标卷内临时名再改名覆盖
        New-Text $dst 'OLD-CROSS'
        $src2 = Join-Path $crossSrc 'overwrite.partial.mkv'
        $payload2 = 'NEW-CROSS-OVERWRITE-' + ('y' * 4096)
        New-Text $src2 $payload2
        $events = New-Object 'System.Collections.Generic.List[string]'
        $result2 = Publish-FileAtomically -Source $src2 -Destination $dst -Overwrite -OnEvent {
            param($name, $level, $message, $data)
            $events.Add([string]$name)
        }
        Check '真实跨卷 NTFS：覆盖发布自动回退（Replace 跨卷不可用）、旧文件被替换、无备份/临时残留' `
            ((Read-Text $dst) -eq $payload2 -and -not (Test-Path -LiteralPath $src2) -and $result2.Fallback -and
             $events.Contains('publish-replace-fallback') -and
             @(Get-Residue $crossWork '.fbe-stage-*').Count -eq 0 -and
             @(Get-Residue $crossWork '.fbe-bak-*').Count -eq 0) `
            "fallback=$($result2.Fallback) 事件=$($events -join ',') 残留=$(@(Get-Residue $crossWork '.fbe-*').Count)"

        # 3) 跨卷目标目录上的清单事务：备份 → 发布 → 清理
        $manifest = Join-Path $crossWork 'new.mkv.manifest.json'
        New-Text $manifest '{"old":1}'
        $tx = Backup-ManifestBeforePublish -Paths @($manifest) -Destination $manifest
        $backedUp = -not (Test-Path -LiteralPath $manifest)
        $src3 = Join-Path $crossSrc 'tx.partial.mkv'
        New-Text $src3 'TX-NEW'
        $null = Publish-FileAtomically -Source $src3 -Destination $dst -Overwrite
        $kept = @(Complete-ManifestPublish -Transaction $tx)
        Check '真实跨卷 NTFS：清单事务备份→发布→清理全通，无 .fbe-mbak-* 残留' `
            ($backedUp -and @($tx.Entries).Count -eq 1 -and $kept.Count -eq 0 -and
             @(Get-Residue $crossWork '.fbe-mbak-*').Count -eq 0 -and
             (Read-Text $dst) -eq 'TX-NEW') `
            "已备份=$backedUp 条目=$(@($tx.Entries).Count) 未删=$($kept.Count)"
    }
    finally {
        Remove-Item -LiteralPath $crossWork -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $crossSrc -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ---------------- 真实 FAT32 / exFAT 卷 ----------------
if (-not $FatRoot -or -not $onWindows) {
    Write-Host 'SKIP 未找到可写的 FAT32/exFAT 卷（或非 Windows），跳过真实 FAT 回退用例。'
} else {
    $fatVol = Get-Volume -DriveLetter $FatRoot.Substring(0, 1)
    Check 'FAT 节：目标卷确实是 FAT32/FAT/exFAT（真实非 NTFS 文件系统）' `
        ($fatVol.FileSystemType -in @('FAT32', 'FAT', 'exFAT') -and $FatRoot -ne $tempRoot) `
        "目标=$FatRoot 文件系统=$($fatVol.FileSystemType)"

    $fatWork = Join-Path $FatRoot ('fbe-realvol-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $fatSrc = Join-Path ([IO.Path]::GetTempPath()) ('fbe-realvol-fat-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $fatWork, $fatSrc -Force | Out-Null
    try {
        # 4) 同卷 FAT：新文件直接改名，不走回退
        $src = Join-Path $fatWork 'local-new.partial.mp4'
        $dst = Join-Path $fatWork 'local-new.mp4'
        $payload = 'FAT-NEW-' + ('a' * 2048)
        New-Text $src $payload
        $r4 = Publish-FileAtomically -Source $src -Destination $dst
        Check '真实 FAT：同卷新文件直接改名，Fallback=False，源已不在' `
            ((Read-Text $dst) -eq $payload -and -not (Test-Path -LiteralPath $src) -and -not $r4.Fallback) `
            "fallback=$($r4.Fallback)"

        # 5) 同卷 FAT 覆盖（不传 -ForceFallback）：记录 Replace 的真实结果。
        # V3.29.123 实测：Windows 11 上 FAT32 卷的 [IO.File]::Replace 实际会成功（不像注释假设的"FAT 一律拒绝"），
        # 所以这里不硬性要求走回退，只要求结果正确、且 Fallback 标志与事件口径一致（不能"没回退却报回退"或反过来）。
        New-Text $dst 'FAT-OLD'
        $src5 = Join-Path $fatWork 'local-overwrite.partial.mp4'
        $payload5 = 'FAT-NEW-OVERWRITE-' + ('b' * 2048)
        New-Text $src5 $payload5
        $events5 = New-Object 'System.Collections.Generic.List[string]'
        $r5 = Publish-FileAtomically -Source $src5 -Destination $dst -Overwrite -OnEvent {
            param($name, $level, $message, $data)
            $events5.Add([string]$name)
        }
        $branch5 = if ($r5.Fallback) { '回退改名' } else { 'Replace 直替' }
        Check '真实 FAT：同卷覆盖发布不传测试缝也得到新文件，且路径标志与事件一致' `
            ((Read-Text $dst) -eq $payload5 -and -not (Test-Path -LiteralPath $src5) -and
             ($r5.Fallback -eq $events5.Contains('publish-replace-fallback')) -and
             @(Get-Residue $fatWork '.fbe-bak-*').Count -eq 0 -and
             @(Get-Residue $fatWork '.fbe-stage-*').Count -eq 0) `
            "实际路径=$branch5 fallback=$($r5.Fallback) 事件=$($events5 -join ',')"

        # 6) 同卷 FAT 覆盖 + ForceFallback（明确的测试缝）：强制走回退，验证 FAT 卷上的真实覆盖式移动与回滚前提
        New-Text $dst 'FAT-OLD-2'
        $src6 = Join-Path $fatWork 'local-forced-fallback.partial.mp4'
        $payload6 = 'FAT-FORCED-FALLBACK-' + ('d' * 2048)
        New-Text $src6 $payload6
        $events6 = New-Object 'System.Collections.Generic.List[string]'
        $r6 = Publish-FileAtomically -Source $src6 -Destination $dst -Overwrite -ForceFallback -OnEvent {
            param($name, $level, $message, $data)
            $events6.Add([string]$name)
        }
        Check '真实 FAT + ForceFallback：回退路径在 FAT32 上覆盖成功、无备份/临时残留、事件有回退记录' `
            ((Read-Text $dst) -eq $payload6 -and -not (Test-Path -LiteralPath $src6) -and $r6.Fallback -and
             $events6.Contains('publish-replace-fallback') -and
             @(Get-Residue $fatWork '.fbe-bak-*').Count -eq 0 -and
             @(Get-Residue $fatWork '.fbe-stage-*').Count -eq 0 -and
             $events6.Contains('publish-backup-dance') -eq $false) `
            "fallback=$($r6.Fallback) 事件=$($events6 -join ',') 残留=$(@(Get-Residue $fatWork '.fbe-*').Count)"

        # 7) 跨卷 → FAT 覆盖：源在系统盘 NTFS → 目标在 FAT 卷；真实触发 Replace 跨卷不可用 → 先复制到目标卷临时名再改名
        $src7 = Join-Path $fatSrc 'cross-fat.partial.mp4'
        $payload7 = 'CROSS-TO-FAT-' + ('c' * 2048)
        New-Text $src7 $payload7
        $events7 = New-Object 'System.Collections.Generic.List[string]'
        $r7 = Publish-FileAtomically -Source $src7 -Destination $dst -Overwrite -OnEvent {
            param($name, $level, $message, $data)
            $events7.Add([string]$name)
        }
        Check '真实跨卷 → FAT：覆盖发布走目标卷临时名再改名，源已清理、无临时残留' `
            ((Read-Text $dst) -eq $payload7 -and -not (Test-Path -LiteralPath $src7) -and $r7.Fallback -and
             $events7.Contains('publish-replace-fallback') -and
             @(Get-Residue $fatWork '.fbe-stage-*').Count -eq 0 -and
             @(Get-Residue $fatWork '.fbe-bak-*').Count -eq 0) `
            "fallback=$($r7.Fallback) 事件=$($events7 -join ',') 残留=$(@(Get-Residue $fatWork '.fbe-*').Count)"

        # 8) FAT 卷上的清单事务：备份 → 发布 → 清理；全部是同目录改名
        $manifest = Join-Path $fatWork 'local-new.mp4.manifest.json'
        New-Text $manifest '{"old":2}'
        $tx = Backup-ManifestBeforePublish -Paths @($manifest) -Destination $manifest
        $backedUp = -not (Test-Path -LiteralPath $manifest)
        $src8 = Join-Path $fatSrc 'tx-fat.partial.mp4'
        New-Text $src8 'TX-FAT-NEW'
        $null = Publish-FileAtomically -Source $src8 -Destination $dst -Overwrite
        $kept = @(Complete-ManifestPublish -Transaction $tx)
        Check '真实 FAT：清单事务备份→发布→清理全通，无 .fbe-mbak-* 残留' `
            ($backedUp -and @($tx.Entries).Count -eq 1 -and $kept.Count -eq 0 -and
             @(Get-Residue $fatWork '.fbe-mbak-*').Count -eq 0 -and
             (Read-Text $dst) -eq 'TX-FAT-NEW') `
            "已备份=$backedUp 条目=$(@($tx.Entries).Count) 未删=$($kept.Count)"
    }
    finally {
        Remove-Item -LiteralPath $fatWork -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $fatSrc -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host ("`n真实卷发布回归：PASS {0} / FAIL {1}" -f $script:passed, $script:failed)
if ($script:failed -gt 0) { exit 1 }
exit 0