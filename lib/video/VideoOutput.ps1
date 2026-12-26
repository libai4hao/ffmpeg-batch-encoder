#Requires -Version 7.0
# 视频引擎内部模块：VideoOutput.ps1（V3.29.124 Phase 1，自 Compress-Video.ps1 按职责拆出）。
# 由 Compress-Video.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Get-VideoFiles([string]$Path, [bool]$Recurse, [bool]$IsDirectory) {
    # An explicitly named file is always processed: -ExcludeAmbiguousExtensions is a scanning
    # filter for directory trees, not a veto on what the caller just pointed at.
    if (-not $IsDirectory) { return ,(Get-Item -LiteralPath $Path) }
    $items = New-Object System.Collections.Generic.List[object]
    $ambiguous = New-Object System.Collections.Generic.List[object]
    $ownProducts = New-Object System.Collections.Generic.List[object]
    foreach ($item in (Get-ChildItem -LiteralPath $Path -File -Recurse:$Recurse)) {
        $nameInfo = Get-VideoNameInfo $item.Name
        if ($null -eq $nameInfo) { continue }
        if ($ExcludeAmbiguousExtensions -and $nameInfo.Ambiguous) { $ambiguous.Add($item); continue }
        if (-not $script:SourceOutputMode -and (Is-UnderPath $item.FullName $script:OutputRoot)) { $ownProducts.Add($item); continue }
        if ($script:SourceOutputMode) {
            # Products and leftovers of this kit only ever sit beside the sources in source-output mode.
            # The filter is scoped to that mode: in external mode a user file that happens to be named
            # "xxx.partial.mp4" is a normal source and must not disappear from the scan without a word.
            if ($item.Name -match '(?i)\.partial(?:\.retry\d+)?\.mp4(?:\.estimate\.mp4)?$') { $ownProducts.Add($item); continue }
            if (Test-Path -LiteralPath ($item.FullName + ".ffmpeg-batch.json")) { $ownProducts.Add($item); continue }
            # V3.29.14：清单集中存放时，靠"产物旁边有没有 sidecar"认不出自己的产物了。
            # 产物自己就是清单的命名键（清单名 = 产物路径哈希），直接按这个文件算回去。
            if (-not [string]::IsNullOrWhiteSpace($script:ManifestRoot) -and
                (Test-Path -LiteralPath (Get-ManifestFilePath $item.FullName))) {
                $ownProducts.Add($item); continue
            }
            if (-not $IncludeHevcNamedSources -and $item.Name -match '(?i)\.hevc\.mp4$') { $ownProducts.Add($item); continue }
        }
        $items.Add($item)
    }
    if ($ownProducts.Count -gt 0) {
        # Previously silent. A source tree that suddenly scans "0 files" needs an explanation in the
        # log, not just an empty batch.
        $sample = (@($ownProducts | Select-Object -First 5 | ForEach-Object { $_.Name }) -join "、")
        Write-Log "已排除 $($ownProducts.Count) 个本工具产物或残留文件（sidecar 登记的 *.hevc.mp4、partial/estimate 临时文件、输出目录内的文件），不会当作源重复编码：$sample$(if ($ownProducts.Count -gt 5) { ' …' } else { '' })" "INFO" "own-products-excluded" @{ count=$ownProducts.Count; sample=$sample; sourceOutputMode=[bool]$script:SourceOutputMode } -Key -Tone note
    }
    if ($ambiguous.Count -gt 0) {
        $sample = (@($ambiguous | Select-Object -First 10 | ForEach-Object { $_.FullName }) -join "；")
        Write-Log "按 -ExcludeAmbiguousExtensions 跳过 $($ambiguous.Count) 个歧义扩展名文件（ts/mts/mpe，可能是 TypeScript 源码或 MPEG-TS）：$sample$(if ($ambiguous.Count -gt 10) { ' …' } else { '' })" "WARN" "ambiguous-extensions-excluded" @{ count=$ambiguous.Count; extensions="ts,mts,mpe"; sample=$sample }
    }
    return $items
}

function Get-RelativeFilePath([System.IO.FileInfo]$File) {
    $prefix = $script:InputRoot.TrimEnd('\','/') + [IO.Path]::DirectorySeparatorChar
    if ($File.FullName.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
        return $File.FullName.Substring($prefix.Length)
    }
    return $File.Name
}

function Get-ManifestFilePath([string]$Dest) {
    # V3.29.14：清单落点的唯一出口。默认仍是 <产物>.ffmpeg-batch.json（历史行为）；
    # 指定 -ManifestDirectory 时集中存放，文件名用"产物名 + 产物绝对路径哈希"，
    # 这样同一产物在下一次运行（甚至换了 job 目录）仍能按路径算回同一个清单。
    # V3.29.53：命名规则收进 lib\Fbe.Common.ps1（三引擎共用，含长名截断）。
    if ([string]::IsNullOrWhiteSpace($script:ManifestRoot)) { return ($Dest + ".ffmpeg-batch.json") }
    return (Get-CentralManifestFilePath $script:ManifestRoot $Dest ".ffmpeg-batch.json")
}

function Get-ExistingManifestPath([string]$Dest, [string]$CanonicalPath) {
    # V3.29.16：读清单时的落点回退。集中目录里找不到，依次看（V3.29.53 起中间多一层）：
    #   1. 主目录里按产物路径算出来的规范位置
    #   2. 历史主目录（<主目录>\.legacy-dirs.txt，由队列按快照重写）
    #   3. 产物旁的 sidecar（历史写法、手工搬回来的归档）
    # 写入口径不变，仍写 Get-ManifestFilePath 算出的规范位置；回退只影响"读"，
    # 避免已有产物被误判成无主而白压一遍。
    # V3.29.59：三层里出现"同一产物、多份副本且互相矛盾"时按未托管处理（§4.5 冲突规则）：
    # 主目录优先；主目录没有时，多份历史副本必须彼此一致才敢用，否则宁可让用户显式覆盖。
    # 返回的路径在 conflict 下等于规范位置（不存在），调用方照旧按"没有清单"走 SKIPPED_UNTRACKED_EXISTING。
    $chain = Get-ManifestChain $script:ManifestRoot $Dest ".ffmpeg-batch.json"
    $script:ManifestChainState = $chain.State
    $script:ManifestChainConflict = $chain.Detail
    if ($chain.State -eq 'conflict') { return $CanonicalPath }
    return $chain.Path
}

function Get-OutputTarget([System.IO.FileInfo]$File) {
    # Single source of truth for "which file does this source produce". The batch-level collision
    # preflight and Invoke-One must derive the destination through this same function: if the two
    # copies of the naming rule drift apart, the preflight silently stops protecting anything.
    $nameInfo = Get-VideoNameInfo $File.Name
    $base = if ($null -ne $nameInfo) { $nameInfo.Base } else { [IO.Path]::GetFileNameWithoutExtension($File.Name) }
    $relative = Get-RelativeFilePath $File
    $relativeDir = Split-Path -Parent $relative
    $destDir = if ($script:SourceOutputMode) { Split-Path -Parent $File.FullName }
        elseif ([string]::IsNullOrWhiteSpace($relativeDir)) { $script:OutputRoot }
        else { Join-Path $script:OutputRoot $relativeDir }
    $sourceExt = if ($null -ne $nameInfo) { $nameInfo.Extension } else { $File.Extension.TrimStart('.').ToLowerInvariant() }
    if ([string]::IsNullOrWhiteSpace($sourceExt)) { $sourceExt = "video" }
    # Source mode uses one stable marker for every container (MP4/MKV/MOV/etc.). This keeps
    # generated HEVC siblings out of a later recursive scan even if the provenance sidecar
    # was interrupted between publishing the media file and writing its manifest.
    $outputBase = if ($script:SourceOutputMode -or $sourceExt -eq "mp4") { $base + ".hevc" } else { $base + "." + $sourceExt }
    $dest = Join-Path $destDir ($outputBase + ".mp4")
    return [pscustomobject]@{
        Base = $base
        RelativePath = $relative
        DestDir = $destDir
        OutputBase = $outputBase
        Dest = $dest
        Temp = (Join-Path $destDir ($outputBase + ".partial.mp4"))
        Manifest = (Get-ManifestFilePath $dest)
    }
}

function Assert-NoOutputCollision {
    param([object[]]$Files)
    # Different sources can map to the same destination: Get-VideoNameInfo drops a non-alphanumeric
    # separator before the extension, so "demo.mp4" and "demo。mp4" (Chinese IME) both become
    # "demo.hevc.mp4". Without this check the second file either fails after the first output exists,
    # or - with -Overwrite - silently replaces it while both rows still report SUCCESS, leaving one
    # output for two "archived" sources. Refuse the whole batch instead of inventing a renaming
    # rule: the output tree must stay a 1:1 mirror of the input tree.
    # Windows paths are case-insensitive, so compare with OrdinalIgnoreCase.
    $seen = [System.Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
    $sourcePaths = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($sourceFile in $Files) { if ($null -ne $sourceFile) { [void]$sourcePaths.Add([IO.Path]::GetFullPath($sourceFile.FullName)) } }
    $collisions = New-Object System.Collections.Generic.List[object]
    foreach ($file in $Files) {
        if ($null -eq $file) { continue }
        $target = Get-OutputTarget $file
        $key = [IO.Path]::GetFullPath($target.Dest)
        if ($script:SourceOutputMode -and $sourcePaths.Contains($key)) {
            $collisions.Add([pscustomobject]@{ Output = $target.Dest; First = $file.FullName; Second = "现有源文件路径，拒绝覆盖" })
            continue
        }
        # V3.29.16：这里以前把"目标已存在但没有本工具清单"也算成碰撞并整批终止。它其实不是碰撞
        # （没有两个源写同一个目标），而是"这一个文件该不该跳过"——Invoke-One 的
        # SKIPPED_UNTRACKED_EXISTING 分支本来就在判这件事，提示语也写着"只删这一个输出文件后重跑"。
        # 整批终止把那条提示变成了死代码：清单集中存放后，换日志目录、清理过 manifests/、把素材挂到
        # 另一台机器重跑，都会让一批已有产物因为找不到清单而整批被拒，一个文件都不编。
        # 现在交给逐文件判定：不给 -Overwrite 走三态保护，给了 -Overwrite 也照样跳过（见 Invoke-One）。
        $first = $null
        if ($seen.TryGetValue($key, [ref]$first)) {
            $collisions.Add([pscustomobject]@{ Output = $target.Dest; First = $first.FullName; Second = $file.FullName })
        } else {
            $seen[$key] = $file
        }
    }
    if ($collisions.Count -eq 0) { return }
    foreach ($collision in $collisions) {
        Write-Log "输出路径冲突：$($collision.First) 与 $($collision.Second) 都会写到 $($collision.Output)" "ERROR" "output-path-collision" @{ output=$collision.Output; firstSource=$collision.First; secondSource=$collision.Second }
    }
    $details = ($collisions | Select-Object -First 10 | ForEach-Object { "$($_.First) / $($_.Second) -> $($_.Output)" }) -join "；"
    throw "发现 $($collisions.Count) 组输出路径冲突，批次在编码前终止（不会自动改名，也不会用 -Overwrite 互相覆盖）：$details。请先重命名其中一个源文件再重跑。"
}

function Publish-Output {
    # Re-checks the source immediately before publishing (another program may have rewritten it
    # mid-encode), drops the now-stale provenance sidecar, then replaces or moves the temp file.
    # Returns the published size so the caller can compute the compression metrics.
    [CmdletBinding()]
    param(
        [IO.FileInfo]$File,
        [string]$Temp,
        [string]$Dest,
        [string]$ManifestPath,
        [bool]$Overwrite,
        [long]$SourceBytes,
        [long]$SourceLastWriteUtcTicks,
        [string]$SourceSha256 = "",
        [bool]$SourceLockHeld = $false,
        [string]$SourceSampleSha256 = "",
        [bool]$SourceSampleLockHeld = $false
    )
    $temp = $Temp; $dest = $Dest; $manifestPath = $ManifestPath
    $sourceBytes = $SourceBytes; $sourceLastWriteUtcTicks = $SourceLastWriteUtcTicks
        # Remove old provenance before publishing a replacement. If the process is interrupted
        # between output publication and writing the new manifest, the next run must treat it as untracked.
        $File.Refresh()
        if (-not $File.Exists) { throw "源文件在压制期间被删除，拒绝发布输出：$($File.FullName)" }
        if ([long]$File.Length -ne [long]$sourceBytes -or [long]$File.LastWriteTimeUtc.Ticks -ne $sourceLastWriteUtcTicks) {
            throw "源文件在压制期间发生变化，拒绝发布可能不一致的输出：$($File.FullName)"
        }
        if (-not [string]::IsNullOrEmpty($SourceSha256)) {
            if ($SourceLockHeld) {
                # V3.29.131（复审 P1-3）：调用方在后台哈希之前就以 FileShare.Read 持有源文件直到
                # 发布完成——期间任何写入/删除/改名都会被共享模式拒绝，内容等同被钉住。此时跳过
                # 发布前再读一遍整个源文件算 SHA-256（这是编码之外的第二遍全量读，而且串行发生在
                # 校验之后）。锁拿不到时 SourceLockHeld=$false，仍走下面原来的新鲜哈希复核。
                Write-Log "源文件读锁自编码前持有至发布，跳过发布前二次 SHA-256 复核：$($File.FullName)" "DEBUG" "publish-source-rehash-skipped" @{ source=$File.FullName; output=$dest }
            } elseif ((Get-FileSha256 $File.FullName) -ne $SourceSha256) {
                # Size and mtime survive a rewrite; only a content hash catches a same-size rewrite.
                # Read fresh instead of using the run cache: the cached value was produced by the
                # background hash started just before ffmpeg (V3.29.5), so it describes the bytes read
                # at that moment - seconds before the encode on an SSD, up to minutes on a spinning
                # archive disk. This fresh read is what narrows the window down to the publish itself;
                # it does not prove "these are the bytes that were encoded", only "the source has not
                # changed since the background read until now".
                throw "源文件在压制期间内容发生变化（大小与修改时间未变），拒绝发布可能不一致的输出：$($File.FullName)"
            }
        }
        if (-not [string]::IsNullOrEmpty($SourceSampleSha256)) {
            # V3.29.147：sample 口径的发布前复核。抽样指纹只读 3 MiB，即使没有读锁也便宜；有锁时同样
            # 直接采信锁内/锁前取到的基准（锁期内容被钉住），不再读第二遍。
            if ($SourceSampleLockHeld) {
                Write-Log "源文件读锁自编码前持有至发布，跳过发布前二次抽样指纹复核：$($File.FullName)" "DEBUG" "publish-source-rehash-skipped" @{ source=$File.FullName; output=$dest; fingerprintMode="sample" }
            } elseif ((Get-SampledFileSha256 $File.FullName) -ne $SourceSampleSha256) {
                throw "源文件在压制期间内容发生变化（大小与修改时间未变，抽样内容指纹不同），拒绝发布可能不一致的输出：$($File.FullName)"
            }
        }
        # V3.29.16：读清单可能回退到产物旁的旧 sidecar（见 Get-ExistingManifestPath）。发布前两份
        # 都要从原位撤掉，否则被替换前的旧记录会留在原地，下次续跑读到的是"上一版产物"的指纹。
        $legacyManifest = $dest + ".ffmpeg-batch.json"
        $publishEvent = {
            param([string]$Name, [string]$Level, [string]$Message, [hashtable]$Data)
            Write-Log $Message $Level $Name $Data
        }
        # V3.29.121：旧清单不再"发布前直接删"。先挪进同目录的事务备份（旧的删除顺序在发布失败、
        # 旧产物回滚成功时会丢掉它的来源清单，下次续跑把这份产物当成无主，指纹复用失效）：
        # 发布失败且目标仍是旧产物就放回去，发布成功后清掉——新清单还没写的那段窗口里产物按
        # untracked 处理，这条保护不变。
        $manifestTx = Backup-ManifestBeforePublish -Paths @($manifestPath, $legacyManifest) -Destination $dest -OnEvent $publishEvent
        # V3.29.19：替换 / 回退 / 回滚统一走 lib\Fbe.Common.ps1 的 Publish-FileAtomically
        # （音频引擎同一份实现；以前这里和音频各写一套，音频那套没有回退）。
        try {
            Publish-FileAtomically -Source $temp -Destination $dest -Overwrite:$Overwrite -OnEvent $publishEvent | Out-Null
        } catch {
            Restore-ManifestBackup -Transaction $manifestTx -OnEvent $publishEvent | Out-Null
            throw
        }
        Complete-ManifestPublish -Transaction $manifestTx -OnEvent $publishEvent | Out-Null
        $outMB = Get-SizeMB $dest
        $outBytes = (Get-Item -LiteralPath $dest).Length
    return [pscustomobject]@{ OutputBytes = [long]$outBytes; OutputMB = [double]$outMB }
}

