#Requires -Version 7.0
<#
.SYNOPSIS
    真实远端 SMB 发布回归（手动执行，不依赖本机盘符）：跨卷发布、同卷覆盖、断链遗留清理、孤儿备份回收与清单事务。

.DESCRIPTION
    需要一个已可写的 SMB 共享目录（例如 Samba / NAS / 另一台 Windows 的共享），传入 UNC 路径：
      .\Verify-RemoteSmb.ps1 -ShareRoot '\\192.168.1.200\share\fbe-verify'
    脚本在 ShareRoot 下建独立临时子目录，全部文件由脚本创建并在 finally 清理；不保存任何凭据。
    与 Test-Publish-RealVolume.ps1 的互补点：那个脚本按本机盘符挑卷，本脚本直接打 UNC，覆盖
    SMB 重定向器上的跨卷/同卷 Replace、备份回收与清单事务；真实断链/重连需外部停启 SMB 服务端，
    复现方法见 docs/ENV-VERIFICATION-MATRIX.md §3.5。

.PARAMETER ShareRoot
    已授权的可写 SMB 目录 UNC 路径（不要直接给共享根，脚本会在其下建临时子目录）。

.EXAMPLE
    .\Verify-RemoteSmb.ps1 -ShareRoot '\\192.168.1.200\share\fbe-verify'
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ShareRoot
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

$ShareRoot = $ShareRoot.TrimEnd('\')
$work = Join-Path $ShareRoot ('fbe-remote-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$localRoot = Join-Path ([IO.Path]::GetTempPath()) ('fbe-remote-src-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
    if (-not [IO.Directory]::Exists($ShareRoot)) { [void][IO.Directory]::CreateDirectory($ShareRoot) }
    [void][IO.Directory]::CreateDirectory($work)
    [void][IO.Directory]::CreateDirectory($localRoot)

    # 1. 基础读写探测
    $probe = Join-Path $work 'probe.txt'
    New-Text $probe 'SMB-PROBE'
    $probeOk = (Read-Text $probe) -eq 'SMB-PROBE'
    [IO.File]::Delete($probe)
    Check 'SMB 基础读写' $probeOk '写入后回读一致并已删除'

    # 2. 跨卷新建：源在本地临时盘，目标是远端共享（模拟引擎在本地做临时产物后发布到 SMB）
    $src = Join-Path $localRoot 'new.partial.mp4'
    $dst = Join-Path $work 'new.mp4'
    $payload = 'NEW-REMOTE-' + ('x' * 2048)
    New-Text $src $payload
    $r = Publish-FileAtomically -Source $src -Destination $dst
    Check '跨卷新建到远端 SMB：源清理、无 stage/备份残留、标记 Fallback' `
        ((Read-Text $dst) -eq $payload -and -not (Test-Path -LiteralPath $src) -and $r.Fallback -and
         @(Get-Residue $work '.fbe-stage-*').Count -eq 0 -and @(Get-Residue $work '*.fbe-bak-*').Count -eq 0) `
        "fallback=$($r.Fallback) stage=$(@(Get-Residue $work '.fbe-stage-*').Count) bak=$(@(Get-Residue $work '*.fbe-bak-*').Count)"

    # 3. 同卷覆盖（临时文件也在远端共享上，模拟引擎在 SMB 输出目录直接落 .partial.mp4）：
    #    不同 SMB 服务端对 File.Replace 支持不同。这里不假设一定走哪条路，只断言“结果正确 + Fallback 与事件一致”。
    New-Text $dst 'OLD-SAME'
    $srcSame = Join-Path $work 'same.partial.mp4'
    $payloadSame = 'NEW-SAME-VOLUME-' + ('y' * 2048)
    New-Text $srcSame $payloadSame
    $events = [System.Collections.Generic.List[string]]::new()
    $rSame = Publish-FileAtomically -Source $srcSame -Destination $dst -Overwrite -OnEvent {
        param($name, $level, $message, $data)
        $events.Add([string]$name)
    }
    $samePath = if ($rSame.Fallback) { '回退改名' } else { 'Replace 直替' }
    Check '同卷覆盖远端 SMB：得到新文件且路径标志/事件一致、无残留' `
        ((Read-Text $dst) -eq $payloadSame -and -not (Test-Path -LiteralPath $srcSame) -and
         ($rSame.Fallback -eq $events.Contains('publish-replace-fallback')) -and
         @(Get-Residue $work '.fbe-bak-*').Count -eq 0 -and @(Get-Residue $work '.fbe-stage-*').Count -eq 0) `
        "实际路径=$samePath fallback=$($rSame.Fallback) 事件=$($events -join ',')"

    # 4. 跨卷覆盖到远端 SMB：Replace 跨卷不可用 → 先复制到目标卷 stage 再改名
    New-Text $dst 'OLD-CROSS'
    $srcCross = Join-Path $localRoot 'cross.partial.mp4'
    $payloadCross = 'NEW-CROSS-OVERWRITE-' + ('z' * 2048)
    New-Text $srcCross $payloadCross
    $eventsCross = [System.Collections.Generic.List[string]]::new()
    $rCross = Publish-FileAtomically -Source $srcCross -Destination $dst -Overwrite -OnEvent {
        param($name, $level, $message, $data)
        $eventsCross.Add([string]$name)
    }
    Check '跨卷覆盖远端 SMB：回退路径成功、旧文件被替换、无残留' `
        ((Read-Text $dst) -eq $payloadCross -and -not (Test-Path -LiteralPath $srcCross) -and $rCross.Fallback -and
         $eventsCross.Contains('publish-replace-fallback') -and
         @(Get-Residue $work '.fbe-stage-*').Count -eq 0 -and @(Get-Residue $work '*.fbe-bak-*').Count -eq 0) `
        "fallback=$($rCross.Fallback) 事件=$($eventsCross -join ',') stage=$(@(Get-Residue $work '.fbe-stage-*').Count)"

    # 5. 断链遗留 stage：同目标哈希的旧 stage 被清理，其它目标的不动
    $staleDest = Join-Path $work 'stale-target.mp4'
    $staleKey = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
        [Text.Encoding]::UTF8.GetBytes($staleDest.ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant()
    $otherKey = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
        [Text.Encoding]::UTF8.GetBytes(($staleDest + '.other').ToLowerInvariant()))).Substring(0, 12).ToLowerInvariant()
    $staleFile = Join-Path $work (".fbe-stage-$staleKey-deadbeef.mp4")
    $otherStage = Join-Path $work (".fbe-stage-$otherKey-keep.mp4")
    New-Text $staleFile 'STALE-PARTIAL'
    New-Text $otherStage 'OTHER-PARTIAL'
    $srcStale = Join-Path $work 'stale-target.partial.mp4'
    New-Text $srcStale 'NEW-STALE'
    $eventsStale = [System.Collections.Generic.List[string]]::new()
    Publish-FileAtomically -Source $srcStale -Destination $staleDest -OnEvent {
        param($name, $level, $message, $data)
        $eventsStale.Add([string]$name)
    } | Out-Null
    Check '远端 SMB 断链遗留 stage：按目标哈希清理自己的残留，不动其它目标' `
        ((Read-Text $staleDest) -eq 'NEW-STALE' -and -not (Test-Path -LiteralPath $staleFile) -and
         (Test-Path -LiteralPath $otherStage) -and $eventsStale.Contains('publish-stale-stage-removed')) `
        "stale存在=$(Test-Path -LiteralPath $staleFile) other存在=$(Test-Path -LiteralPath $otherStage) 事件=$($eventsStale -join ',')"

    # 6. 远端孤儿备份回收：目标缺失但 .fbe-bak-* 在 → 先把旧文件移回，再按目标已存在拒绝
    $orphanDest = Join-Path $work 'orphan.mp4'
    $orphanBak = $orphanDest + '.fbe-bak-20260101-000000-000'
    New-Text $orphanBak 'OLD-ORPHAN'
    $srcOrphan = Join-Path $localRoot 'orphan.partial.mp4'
    New-Text $srcOrphan 'NEW-ORPHAN'
    $eventsOrphan = [System.Collections.Generic.List[string]]::new()
    $threw = $false
    try {
        Publish-FileAtomically -Source $srcOrphan -Destination $orphanDest -OnEvent {
            param($name, $level, $message, $data)
            $eventsOrphan.Add([string]$name)
        } | Out-Null
    } catch { $threw = $true }
    Check '远端 SMB 孤儿备份：目标缺失时先恢复旧文件，不静默覆盖' `
        ($threw -and (Read-Text $orphanDest) -eq 'OLD-ORPHAN' -and -not (Test-Path -LiteralPath $orphanBak) -and
         $eventsOrphan.Contains('publish-backup-recovered')) `
        "threw=$threw 事件=$($eventsOrphan -join ',') bak存在=$(Test-Path -LiteralPath $orphanBak)"

    # 7. 远端清单事务：备份→发布→清理，无 .fbe-mbak-* 残留
    $txDest = Join-Path $work 'tx.mp4'
    $txManifest = Join-Path $work 'tx.mp4-abc123.ffmpeg-batch.json'
    New-Text $txDest 'OLD-TX'
    New-Text $txManifest '{"old":1}'
    $tx = Backup-ManifestBeforePublish -Paths @($txManifest) -Destination $txDest
    $movedOut = -not (Test-Path -LiteralPath $txManifest)
    $srcTx = Join-Path $work 'tx.partial.mp4'
    New-Text $srcTx 'NEW-TX'
    Publish-FileAtomically -Source $srcTx -Destination $txDest -Overwrite | Out-Null
    Complete-ManifestPublish -Transaction $tx | Out-Null
    Check '远端 SMB 清单事务：旧清单备份后清理、发布成功无 .fbe-mbak-* 残留' `
        ($movedOut -and (Read-Text $txDest) -eq 'NEW-TX' -and -not (Test-Path -LiteralPath $txManifest) -and
         @(Get-Residue $work '*.fbe-mbak-*').Count -eq 0) `
        "移出=$movedOut mbak=$(@(Get-Residue $work '*.fbe-mbak-*').Count)"
}
finally {
    try { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    try { Remove-Item -LiteralPath $localRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

Write-Host ("`n远端 SMB 发布回归：PASS {0} / FAIL {1}" -f $script:passed, $script:failed)
if ($script:failed -gt 0) { exit 1 }
exit 0