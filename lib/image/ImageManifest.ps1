#Requires -Version 7.0
# 图片引擎 内部模块：ImageManifest.ps1（V3.29.125 Phase 1，自 Compress-Image.ps1 按职责拆出）。
# 由 Compress-Image.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Get-PolicyDescriptor([string]$ResolvedTargetFormat) {
    # 只放"会改变产物字节"的决策；日志路径、并发等不影响产物的东西不进签名，
    # 否则换个输出目录就会让整库失效。
    return [ordered]@{
        imagePolicyVersion    = $script:ImagePolicyVersion
        profile               = $Profile
        targetFormat          = $ResolvedTargetFormat
        quality               = $(if ($Quality -gt 0) { $Quality } else { 0 })
        maxLongEdge           = $MaxLongEdge
        alphaBackground       = $AlphaBackground.Trim()
        keep                  = "all"
        vipsVersion           = $script:VipsVersion
    }
}

function Get-PolicySignature([string]$ResolvedTargetFormat) {
    $descriptor = Get-PolicyDescriptor $ResolvedTargetFormat
    $canonical = ($descriptor.GetEnumerator() | Sort-Object Key | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ";"
    return Get-StringSha256 $canonical
}

function Get-ManifestPath([string]$Dest) {
    # V3.29.20：与视频/音频同规则——默认 <产物>.image-batch.json；指定 -ManifestDirectory 时集中存放，
    # 文件名 = 产物名 + 产物绝对路径哈希（下一次运行仍能按产物路径找回来）。
    # V3.29.53：命名规则收进 lib\Fbe.Common.ps1（三引擎共用，含长名截断）。
    if ([string]::IsNullOrWhiteSpace($script:ManifestRoot)) { return ($Dest + ".image-batch.json") }
    return (Get-CentralManifestFilePath $script:ManifestRoot $Dest ".image-batch.json")
}

function Get-ExistingManifestPath([string]$Dest) {
    # 读的落点回退：主目录 → 历史主目录（<主目录>\.legacy-dirs.txt，V3.29.53）→ 产物旁旧清单。
    # 只影响"读"：写仍写 Get-ManifestPath 算出的规范位置，避免已有产物被当成无主。
    # V3.29.59：多份历史副本互相矛盾时按未托管处理（§4.5），返回规范位置（不存在）。
    $chain = Get-ManifestChain $script:ManifestRoot $Dest ".image-batch.json"
    $script:ManifestChainState = $chain.State
    $script:ManifestChainConflict = $chain.Detail
    if ($chain.State -eq 'conflict') { return (Get-ManifestPath $Dest) }
    return $chain.Path
}

function Read-ImageManifest([string]$Dest) {
    $path = Get-ExistingManifestPath $Dest
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    try {
        $document = (Get-Content -LiteralPath $path -Raw -Encoding UTF8) | ConvertFrom-Json
        if ($null -eq $document) { return $null }
        return $document
    } catch {
        # 清单读不动等同于没有清单：宁可当 untracked 让用户看见，也不要猜。
        return $null
    }
}

function Write-ImageManifest([string]$Dest, $Record) {
    # V3.29.20：清单原子写走公共实现（编码中崩溃不会留下半截 JSON）。
    Write-JsonFileAtomically -Path (Get-ManifestPath $Dest) -Object $Record -Depth 8
}

function Test-OutputStructure([string]$Path, [string]$ExpectFormat, [int]$ExpectWidth, [int]$ExpectHeight, [long]$ExpectLength) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return [pscustomobject]@{ Ok = $false; Reason = "产物不存在"; Probe = $null }
    }
    $length = (Get-Item -LiteralPath $Path).Length
    if ($length -le 0) { return [pscustomobject]@{ Ok = $false; Reason = "产物为 0 字节"; Probe = $null } }
    if ($ExpectLength -gt 0 -and $length -ne $ExpectLength) {
        return [pscustomobject]@{ Ok = $false; Reason = "产物字节数与清单不符（实际 $length，清单 $ExpectLength）"; Probe = $null }
    }
    $magic = Get-MagicFormat $Path
    if ($magic -ne $ExpectFormat) {
        return [pscustomobject]@{ Ok = $false; Reason = "产物容器格式不符（实际 $magic，期望 $ExpectFormat）"; Probe = $null }
    }
    $probe = Get-ImageProbe $Path
    if (-not $probe.Ok) { return [pscustomobject]@{ Ok = $false; Reason = "产物头不可读：$($probe.Error)"; Probe = $null } }
    if ($probe.Pages -gt 1) { return [pscustomobject]@{ Ok = $false; Reason = "产物变成多页（n-pages=$($probe.Pages)）"; Probe = $probe } }
    if ($ExpectWidth -gt 0 -and ($probe.Width -ne $ExpectWidth -or $probe.Height -ne $ExpectHeight)) {
        return [pscustomobject]@{ Ok = $false; Reason = "产物尺寸与清单不符（实际 $($probe.Width)x$($probe.Height)，清单 ${ExpectWidth}x${ExpectHeight}）"; Probe = $probe }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ""; Probe = $probe }
}

function Get-ResumeDecision([string]$Dest, [string]$SourcePath, [string]$PolicySignature) {
    # Phase 2 五态续跑：没有清单 → untracked；清单在但策略/源/产物对不上 → stale/invalid；
    # 全对上 → exists（复用）。只有 -Overwrite 才无条件重压，调用方负责。
    $manifest = Read-ImageManifest $Dest
    if ($null -eq $manifest) {
        if ($script:ManifestChainState -eq 'conflict') {
            # §4.5：多份旧清单互相矛盾 → 不采信任一份，按未托管处理并说清矛盾在哪。
            Write-Log "目标文件的多份来源清单互相矛盾：$($script:ManifestChainConflict)；按未托管处理：$Dest" 'WARN' 'file-skip-manifest-conflict' @{ output=$Dest; detail=$script:ManifestChainConflict }
            return [pscustomobject]@{ Status = "SKIPPED_UNTRACKED_EXISTING"; Reason = "目标已存在，多份旧清单互相矛盾（$($script:ManifestChainConflict)），不采信任一份；确认后加 -ReplaceUntracked"; Manifest = $null; ValidationLevel = "UNKNOWN" }
        }
        return [pscustomobject]@{ Status = "SKIPPED_UNTRACKED_EXISTING"; Reason = "目标已存在但没有清单，无法证明是本源的产物；源目录模式下 -Overwrite 也不覆盖，确认后加 -ReplaceUntracked"; Manifest = $null; ValidationLevel = "UNKNOWN" }
    }
    $schema = 0
    [void][int]::TryParse([string](Get-ObjectField $manifest "schemaVersion" 0), [ref]$schema)
    if ($schema -ne $script:ManifestSchemaVersion) {
        return [pscustomobject]@{ Status = "SKIPPED_UNTRACKED_EXISTING"; Reason = "清单 schemaVersion=$schema，当前版本是 $($script:ManifestSchemaVersion)；按未托管处理"; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
    }
    $recordedSignature = [string](Get-ObjectField $manifest "policySignature" "")
    if ($recordedSignature -ne $PolicySignature) {
        return [pscustomobject]@{ Status = "SKIPPED_STALE_EXISTING"; Reason = "策略、profile 或 vips 版本与清单不同（签名不匹配），需 -Overwrite 重压"; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
    }
    $sourceNode = Get-ObjectField $manifest "source" $null
    if ($null -eq $sourceNode) {
        return [pscustomobject]@{ Status = "SKIPPED_UNTRACKED_EXISTING"; Reason = "清单缺少 source 节点，按未托管处理"; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
    }
    $recordedLength = [long](Get-ObjectField $sourceNode "length" 0)
    $recordedSha = [string](Get-ObjectField $sourceNode "sha256" "")
    $recordedSample = [string](Get-ObjectField $sourceNode "sampleSha256" "")
    # ticks 优先；旧清单没有 ticks 时退回解析 lastWriteTimeUtc。两种都读不到就按"无法证明是本源的
    # 产物"处理——不能拿 [string] 的格式化结果去比 ISO 串，那既丢精度又随区域设置变化。
    $recordedTicks = ConvertTo-UtcTicks (Get-ObjectField $sourceNode "lastWriteUtcTicks" $null)
    if ($recordedTicks -lt 0) { $recordedTicks = ConvertTo-UtcTicks (Get-ObjectField $sourceNode "lastWriteTimeUtc" $null) }
    $info = Get-Item -LiteralPath $SourcePath
    if ($info.Length -ne $recordedLength) {
        return [pscustomobject]@{ Status = "SKIPPED_STALE_EXISTING"; Reason = "源文件大小与清单不符（$($info.Length) vs $recordedLength）"; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
    }
    if ($recordedTicks -lt 0) {
        return [pscustomobject]@{ Status = "SKIPPED_STALE_EXISTING"; Reason = "清单缺少可比较的源时间戳，无法证明是本源的产物；需 -Overwrite 重压"; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
    }
    $mtimeSame = ([long]$info.LastWriteTimeUtc.Ticks -eq [long]$recordedTicks)
    # hash 模式：大小与 mtime 都相同也要比内容——复制、同步、备份还原都能让"旧产物对应新内容"。
    # sample 模式（V3.29.147）：比抽样内容指纹（头/中/尾各 1 MiB）；清单只有全量 sha256（hash 口径产出，
    # 或图片自己的 metadata 口径产出——图片 metadata 仍会记全量 sha256）时退回全量哈希复核（至少同等强度，
    # 不为换口径重压整库）；两者都没有（如更早的无哈希清单）判 stale。
    # metadata 模式：只在 mtime 变了时才花一次指纹复核，用来区分"只是被 touch"与"内容真的改了"。
    if ($ResumeFingerprint -eq "hash") {
        if ([string]::IsNullOrEmpty($recordedSha)) {
            return [pscustomobject]@{ Status = "SKIPPED_STALE_EXISTING"; Reason = "清单没有记录源的 SHA-256，无法验证内容；需 -Overwrite 重压"; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
        }
        $currentSha = Get-FileSha256 $SourcePath
        if ($currentSha -ne $recordedSha) {
            $staleReason = if ($mtimeSame) { "源文件内容变了（大小与修改时间都没变，只有 SHA-256 不同）；旧产物已失效" } else { "源文件内容变了（mtime 与 SHA-256 均不同）；旧产物已失效" }
            return [pscustomobject]@{ Status = "SKIPPED_STALE_EXISTING"; Reason = $staleReason; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
        }
    } elseif ($ResumeFingerprint -eq "sample") {
        if (-not [string]::IsNullOrEmpty($recordedSample)) {
            if ((Get-SampledFileSha256 $SourcePath) -ne $recordedSample) {
                $staleReason = if ($mtimeSame) { "源文件内容变了（大小与修改时间都没变，只有抽样内容指纹不同）；旧产物已失效" } else { "源文件内容变了（mtime 与抽样内容指纹均不同）；旧产物已失效" }
                return [pscustomobject]@{ Status = "SKIPPED_STALE_EXISTING"; Reason = $staleReason; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
            }
        } elseif (-not [string]::IsNullOrEmpty($recordedSha)) {
            if ((Get-FileSha256 $SourcePath) -ne $recordedSha) {
                $staleReason = if ($mtimeSame) { "源文件内容变了（大小与修改时间都没变，只有 SHA-256 不同）；旧产物已失效" } else { "源文件内容变了（mtime 与 SHA-256 均不同）；旧产物已失效" }
                return [pscustomobject]@{ Status = "SKIPPED_STALE_EXISTING"; Reason = $staleReason; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
            }
        } else {
            return [pscustomobject]@{ Status = "SKIPPED_STALE_EXISTING"; Reason = "清单没有记录源的抽样内容指纹，无法验证内容；需 -Overwrite 重压"; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
        }
    } elseif (-not $mtimeSame) {
        if (-not [string]::IsNullOrEmpty($recordedSha)) {
            if ((Get-FileSha256 $SourcePath) -ne $recordedSha) {
                return [pscustomobject]@{ Status = "SKIPPED_STALE_EXISTING"; Reason = "源文件内容变了（mtime 与 SHA-256 均不同）；旧产物已失效"; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
            }
        } elseif (-not [string]::IsNullOrEmpty($recordedSample)) {
            if ((Get-SampledFileSha256 $SourcePath) -ne $recordedSample) {
                return [pscustomobject]@{ Status = "SKIPPED_STALE_EXISTING"; Reason = "源文件内容变了（mtime 与抽样内容指纹均不同）；旧产物已失效"; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
            }
        } else {
            return [pscustomobject]@{ Status = "SKIPPED_STALE_EXISTING"; Reason = "清单没有记录源的 SHA-256，无法验证内容；需 -Overwrite 重压"; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
        }
    }
    $outputNode = Get-ObjectField $manifest "output" $null
    if ($null -eq $outputNode) {
        return [pscustomobject]@{ Status = "SKIPPED_UNTRACKED_EXISTING"; Reason = "清单缺少 output 节点，按未托管处理"; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
    }
    $check = Test-OutputStructure $Dest ([string](Get-ObjectField $outputNode "format" "")) ([int](Get-ObjectField $outputNode "width" 0)) ([int](Get-ObjectField $outputNode "height" 0)) ([long](Get-ObjectField $outputNode "length" 0))
    if (-not $check.Ok) {
        return [pscustomobject]@{ Status = "SKIPPED_INVALID_EXISTING"; Reason = "既有产物结构校验不通过：$($check.Reason)"; Manifest = $manifest; ValidationLevel = "UNKNOWN" }
    }
    $verification = Get-ObjectField $manifest "verification" $null
    $fullDecode = [bool](Get-ObjectField $verification "fullDecodeVerified" $false)
    $level = if ($fullDecode) { "FULL_DECODE" } else { "STRUCTURE_ONLY" }
    return [pscustomobject]@{ Status = "SKIPPED_EXISTS"; Reason = "清单与源、策略、产物全部匹配，复用既有产物"; Manifest = $manifest; ValidationLevel = $level }
}

