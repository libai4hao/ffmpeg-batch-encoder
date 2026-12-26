#Requires -Version 7.0
# 图片引擎 内部模块：ImageWorker.ps1（V3.29.125 Phase 1，自 Compress-Image.ps1 按职责拆出）。
# 由 Compress-Image.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Invoke-OneImage([object]$Entry, [int]$Index, [int]$Total) {
    $item = $Entry.Item
    $probe = $Entry.Probe
    if ($null -eq $probe) {
        # V3.29.29：探测下放。扫描阶段只做魔数/扩展名/APNG/完整性这类不花钱的判定，
        # 真正处理这个文件的一方（并发模式下是某个 worker）才 vipsheader 一次，于是探测也跟着并行。
        # 依赖探测的三道门禁在这里收口，顺序与文案与下放前的父进程逐字一致：
        # 先"读头失败"，再"多帧多页"（动画 GIF 应该报多帧，而不是笼统的不支持），最后才是格式白名单。
        $probe = Get-ImageProbe $item.File.FullName
        $gateStatus = ""
        $gateReason = ""
        if (-not $probe.Ok) {
            $gateStatus = "FAILED"
            $gateReason = "无法读取图片头：$($probe.Error)"
        } elseif ($probe.Pages -gt 1) {
            $gateStatus = "SKIPPED_ANIMATED_OR_MULTIPAGE"
            $gateReason = "多帧/多页（n-pages=$($probe.Pages)），首版整体跳过"
        } elseif ($script:SupportedSourceFormats -notcontains [string]$Entry.ContainerFormat) {
            $gateStatus = "SKIPPED_UNSUPPORTED_FORMAT"
            $gateReason = "首版不支持 $($Entry.ContainerFormat) 输入（见方案 §4.1）"
        }
        if (-not [string]::IsNullOrEmpty($gateStatus)) {
            $gateRow = New-ProbeGateRow -Item $item -Probe $probe -Status $gateStatus -Reason $gateReason -TargetFormat $Entry.TargetFormat
            if ($gateStatus -eq "FAILED") {
                Write-Log "失败 | $($item.RelativePath)：$gateReason" "ERROR" "file-failed" @{ source = $item.File.FullName; reason = $gateReason }
            } else {
                Write-Log ("跳过 {0}：{1}" -f $item.RelativePath, $gateReason) "WARN" "file-skipped" @{ source = $item.File.FullName; status = $gateStatus }
            }
            return $gateRow
        }
    }
    # V3.29.140：GainMap/UltraHDR JPEG 保护性跳过（策略见方案 §6.2）。
    # 真实 Adobe Camera Raw 样本实测：libvips 8.18.8 用 --keep all 重编码后会丢掉 MPF 增益图
    # 与 hdrgm 数值，只留 hdrgm:Version=1.0；不如不改源，明确标 SKIPPED_POLICY_PASSTHROUGH。
    if ($probe.HasGainMap) {
        $gainMapReason = "检测到 HDR GainMap 元数据（hdrgm/MPF 或 ISO 21496-1）；libvips 重编码会丢失增益图，首版保护性跳过（源文件不动）"
        $gainMapRow = New-ProbeGateRow -Item $item -Probe $probe -Status "SKIPPED_POLICY_PASSTHROUGH" -Reason $gainMapReason -TargetFormat $Entry.TargetFormat
        Write-Log "跳过（GainMap）：$($item.RelativePath)：$gainMapReason" "WARN" "file-skipped-gainmap" @{
            source = $item.File.FullName
            status = "SKIPPED_POLICY_PASSTHROUGH"
            reason = $gainMapReason
        }
        return $gainMapRow
    }
    $target = Get-ImageOutputTarget $item
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $row = New-Row $item "FAILED" ""
    $row.SourceWidth = $probe.Width
    $row.SourceHeight = $probe.Height
    $row.HasAlpha = $probe.HasAlpha
    $row.Orientation = $probe.Orientation
    $row.TargetFormat = $Entry.TargetFormat
    $fileLog = Join-Path $script:VipsLogDir (($item.RelativePath -replace '[\\/]','_') + ".vips.log")
    $row.VipsLog = $fileLog
    $stages = New-Object System.Collections.Generic.List[string]
    $status = "FAILED"
    $reason = ""
    $dest = $target.Dest
    $row.Dest = $dest
    $row.Manifest = Get-ManifestPath $dest
    $policySignature = Get-PolicySignature $Entry.TargetFormat
    # V3.29.147：hash/sample 口径下处理前持有的源文件只读排他句柄（FileShare.Read），在 finally 释放。
    $sourceReadLock = $null
    $sourceLockSkipReverify = $false
    $sourceSha = ""
    $sourceSampleSha = ""

    try {
        [void][IO.Directory]::CreateDirectory($target.DestDir)

        # 续跑：五态判定（untracked / stale / invalid / exists / 继续处理）。
        # V3.29.20：源目录模式下的无主同名图片即使给了 -Overwrite 也不覆盖（与视频/音频统一），
        # 只有 -ReplaceUntracked 显式放行才进入重新编码分支。
        if ((Test-Path -LiteralPath $dest) -and (
                -not $Overwrite -or
                ($OutputMode -eq "source" -and
                 -not (Test-Path -LiteralPath (Get-ManifestPath $dest)) -and
                 -not $ReplaceUntracked))) {
            $decision = Get-ResumeDecision $dest $item.File.FullName $policySignature
            if ($decision.Status -eq "SKIPPED_EXISTS" -and $VerifyExistingDecode) {
                # -VerifyExistingDecode：对复用的产物强制重做完整解码（不是只补 STRUCTURE_ONLY）。
                # 这样能发现"长度没变但内容被就地改坏"的产物；通过则刷新清单里的验证等级与时间戳。
                $wasFullDecode = ($decision.ValidationLevel -eq "FULL_DECODE")
                $upgrade = Invoke-FullDecodeVerify $dest $fileLog $FileTimeoutSeconds
                if (-not $upgrade.Ok) {
                    $decision = [pscustomobject]@{ Status = "SKIPPED_INVALID_EXISTING"; Reason = "既有产物完整解码失败：$($upgrade.Reason)"; Manifest = $decision.Manifest; ValidationLevel = "STRUCTURE_ONLY" }
                } else {
                    $doc = $decision.Manifest
                    $verification = Get-ObjectField $doc "verification" $null
                    if ($null -ne $verification) {
                        $verification | Add-Member -NotePropertyName fullDecodeVerified -NotePropertyValue $true -Force
                        $verification | Add-Member -NotePropertyName fullDecodeVerifiedAt -NotePropertyValue (Get-Date).ToString("o") -Force
                        $verification | Add-Member -NotePropertyName decodeVerifySkipped -NotePropertyValue $false -Force
                        try { Write-ImageManifest $dest $doc } catch { Write-Log "清单升级写入失败：$($_.Exception.Message)" "WARN" "manifest-upgrade-failed" @{ dest = $dest } }
                    }
                    $upgradeReason = if ($wasFullDecode) { "复用既有产物，本次按 -VerifyExistingDecode 重做完整解码并通过" } else { "复用既有产物，本次补做了完整解码验证并已写入清单" }
                    $decision = [pscustomobject]@{ Status = "SKIPPED_EXISTS"; Reason = $upgradeReason; Manifest = $doc; ValidationLevel = "FULL_DECODE" }
                }
            }
            if ($null -ne $decision) {
                $row.Status = $decision.Status
                $row.Reason = $decision.Reason
                $row.ValidationLevel = $decision.ValidationLevel
                if ($decision.Status -eq "SKIPPED_EXISTS") {
                    $outputNode = Get-ObjectField $decision.Manifest "output" $null
                    if ($null -ne $outputNode) {
                        $row.OutputBytes = [long](Get-ObjectField $outputNode "length" 0)
                        $row.OutputWidth = [int](Get-ObjectField $outputNode "width" 0)
                        $row.OutputHeight = [int](Get-ObjectField $outputNode "height" 0)
                        if ($row.SourceBytes -gt 0 -and $row.OutputBytes -gt 0) {
                            $row.ReductionPercent = [math]::Round((1 - ($row.OutputBytes / [double]$row.SourceBytes)) * 100, 2)
                        }
                    }
                    Write-Log "跳过（已验证复用）：$($item.RelativePath) [$($row.ValidationLevel)]" "INFO" "file-skipped-exists" @{ source=$item.File.FullName; dest=$dest; validationLevel=$row.ValidationLevel }
                } else {
                    Write-Log "跳过（$($decision.Status)）：$($item.RelativePath)：$($decision.Reason)" "WARN" "file-skipped-existing-state" @{ source=$item.File.FullName; dest=$dest; status=$decision.Status }
                }
                return $row
            }
        }

        # graphics + JPEG + 无像素变更 → 直通，不做无意义的重编码
        $needsRotate = ($probe.Orientation -ne 1)
        $resize = $null
        if ($MaxLongEdge -gt 0) {
            $longEdge = Get-LongEdge $probe.Width $probe.Height
            if ($longEdge -gt $MaxLongEdge) {
                $scale = $MaxLongEdge / [double]$longEdge
                $resize = [pscustomobject]@{
                    Width = [int][math]::Max([double]1.0, [math]::Round($probe.Width * $scale))
                    Height = [int][math]::Max([double]1.0, [math]::Round($probe.Height * $scale))
                }
            }
        }
        $needsFlatten = ($Entry.TargetFormat -eq "JPEG" -and $probe.HasAlpha)

        if ((Get-JpegPassthrough $Entry.TargetFormat) -and $Entry.ContainerFormat -eq "JPEG" -and -not $needsRotate -and -not $needsFlatten -and $null -eq $resize) {
            $row.Status = "SKIPPED_POLICY_PASSTHROUGH"
            $row.Reason = "graphics 档的 JPEG 直通策略：不改像素、不重编码，因此不产出新文件"
            Write-Log "跳过（JPEG 直通）：$($item.RelativePath)" "INFO" "file-skipped-passthrough" @{ source=$item.File.FullName }
            return $row
        }

        # 目标格式是"由源推导"出来的 JPEG（例如 AVIF 默认落 JPEG）时，启动期那条
        # "-TargetFormat JPEG 必须给 -AlphaBackground" 的校验不会触发，而 flatten 拿空
        # 底色会退成 libvips 默认黑底——正是工具明确拒绝的隐性决策。这里按文件拦下。
        if ($Entry.TargetFormat -eq "JPEG" -and $probe.HasAlpha -and [string]::IsNullOrWhiteSpace($AlphaBackground)) {
            $row.Status = "FAILED"
            $row.Reason = "源带透明区且目标为 JPEG，但未给 -AlphaBackground：合成底色不能由工具默认决定"
            Write-Log "失败（缺 -AlphaBackground）：$($item.RelativePath)" "ERROR" "file-failed-alpha-background" @{ source=$item.File.FullName; targetFormat=$Entry.TargetFormat }
            return $row
        }

        $sourceLengthBefore = $item.File.Length
        $sourceWriteBefore = $item.File.LastWriteTimeUtc.Ticks
        # V3.29.147：先拿源文件只读排他句柄（FileShare.Read）再取内容指纹——libvips 照常能读，其它程序在
        # 处理/验证/发布期间写、删、改名这个源会收到共享冲突；内容被钉住后发布前就不必把整文件再读一遍算哈希。
        # hash 与 sample 口径都加锁（二者都以"基准指纹 == 发布时内容"为前提）；metadata 口径不加锁——图片沿用旧行为，
    # 处理前仍算一次全量 source.sha256 写进清单（mtime 变化时用来区分 touch 与改写），发布前不复核。
        # 拿不到句柄（已有程序以写权限打开，或网络共享不支持共享模式）记 WARN 后退回原有的发布前二次复核。
        if ($ResumeFingerprint -eq "hash" -or $ResumeFingerprint -eq "sample") {
            try {
                $sourceReadLock = [IO.FileStream]::new($item.File.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read, 1, [IO.FileOptions]::None)
                $sourceLockSkipReverify = $true
                Write-Log "已持有源文件读锁（处理/验证/发布期间阻止写入与改名）：$($item.RelativePath)" "DEBUG" "source-lock-acquired" @{ source=$item.File.FullName; relativePath=$item.RelativePath; skipPublishRehash=$true; fingerprintMode=[string]$ResumeFingerprint }
            } catch {
                Write-Log "无法取得源文件读锁（可能有程序正打开写入），退回发布前二次哈希复核：$($item.File.FullName) | $($_.Exception.Message)" "WARN" "source-lock-unavailable" @{ source=$item.File.FullName; relativePath=$item.RelativePath; reason=$_.Exception.Message; fingerprintMode=[string]$ResumeFingerprint }
            }
        }
        # 源内容指纹：写进清单，续跑时用来区分"只是 mtime 变了"与"内容真的改了"。
        # V3.29.147：sample 口径只取头/中/尾各 1 MiB 的抽样指纹，不写全量 sha256（列与清单字段都如实留空）。
        if ($ResumeFingerprint -eq "sample") {
            $sourceSampleSha = Get-SampledFileSha256 $item.File.FullName
        } else {
            $sourceSha = Get-FileSha256 $item.File.FullName
            $row.SourceSha256 = $sourceSha
        }

        $current = $item.File.FullName
        $stageIndex = 0

        # V3.29.130（S5-1）：每个阶段成功后，确认新阶段文件存在，就删掉上一阶段的中间文件（源文件永不删），
        # 不必等发布；$stages 仍保留全部阶段名供异常路径与收尾清理（删过的文件 Test-Path 为假自然跳过）。
        $dropPreviousStage = {
            param([string]$Previous, [string]$Next)
            # 源文件（第一阶段前的 $current）永远不删：只有上一阶段是 .v 中间文件时才清理。
            if ($Next -ne $item.File.FullName -and $Previous -ne $item.File.FullName -and (Test-Path -LiteralPath $Next) -and (Test-Path -LiteralPath $Previous)) {
                Remove-Item -LiteralPath $Previous -Force -ErrorAction SilentlyContinue
            }
        }

        if ($needsRotate) {
            $stageIndex++
            $rotated = "$($target.TempPrefix).$stageIndex.v"
            $stages.Add($rotated)
            $previous = $current
            $result = Invoke-VipsNative @("autorot", $current, $rotated) $fileLog $FileTimeoutSeconds
            if ($result.TimedOut) { throw "autorot 超时（$FileTimeoutSeconds 秒），已终止进程" }
            if ($result.ExitCode -ne 0) { throw "autorot 失败（exit=$($result.ExitCode)）：$(($result.Error -split "`n")[0])" }
            $current = $rotated
            & $dropPreviousStage $previous $rotated
        }
        if ($needsFlatten) {
            $stageIndex++
            $flattened = "$($target.TempPrefix).$stageIndex.v"
            $stages.Add($flattened)
            $previous = $current
            $result = Invoke-VipsNative @("flatten", $current, $flattened, "--background", $AlphaBackground.Trim()) $fileLog $FileTimeoutSeconds
            if ($result.TimedOut) { throw "flatten 超时（$FileTimeoutSeconds 秒），已终止进程" }
            if ($result.ExitCode -ne 0) { throw "flatten 失败（exit=$($result.ExitCode)）：$(($result.Error -split "`n")[0])" }
            $current = $flattened
            & $dropPreviousStage $previous $flattened
        }
        if ($null -ne $resize) {
            $stageIndex++
            $resized = "$($target.TempPrefix).$stageIndex.v"
            $stages.Add($resized)
            # 已经 autorot 过，禁止 thumbnail 再按 EXIF 自转一次（--no-rotate）；
            # size=force 才能保证回读尺寸与这里算的像素完全一致。
            $previous = $current
            if ($Entry.TargetFormat -eq "PNG" -and $probe.BandFormat -in @("short", "ushort")) {
                # libvips 8.18 的 thumbnail 会把 16-bit 源缩成 uchar；改用 resize 保留位深，
                # 按目标宽高分别给 hscale/vscale，等价于 thumbnail 的 size=force。
                $sourceWidth = if ($needsRotate) { $probe.Height } else { $probe.Width }
                $sourceHeight = if ($needsRotate) { $probe.Width } else { $probe.Height }
                $hscale = $resize.Width / [double]$sourceWidth
                $vscale = $resize.Height / [double]$sourceHeight
                $result = Invoke-VipsNative @("resize", $current, $resized, [string]$hscale, "--vscale", [string]$vscale) $fileLog $FileTimeoutSeconds
                if ($result.TimedOut) { throw "resize 超时（$FileTimeoutSeconds 秒），已终止进程" }
                if ($result.ExitCode -ne 0) { throw "resize 失败（exit=$($result.ExitCode)）：$(($result.Error -split "`n")[0])" }
            } else {
                $result = Invoke-VipsNative @("thumbnail", $current, $resized, [string]$resize.Width, "--height", [string]$resize.Height, "--size", "force", "--no-rotate") $fileLog $FileTimeoutSeconds
                if ($result.TimedOut) { throw "thumbnail 超时（$FileTimeoutSeconds 秒），已终止进程" }
                if ($result.ExitCode -ne 0) { throw "thumbnail 失败（exit=$($result.ExitCode)）：$(($result.Error -split "`n")[0])" }
            }
            $current = $resized
            & $dropPreviousStage $previous $resized
        }

        $saveArguments = Get-SaveArguments $Entry.TargetFormat $current $target.Partial $probe.BandFormat
        # 队列进度按"文件起点 + 文件内固定阶段偏移"计算，同一文件内严格递增，跨文件也递增。
        if ($script:QueueActive) {
            $fileBase = (($Index - 1) / [math]::Max(1, $Total)) * 100.0
            $fileSpan = 100.0 / [math]::Max(1, $Total)
            Write-QueueProgress "encode" ($fileBase + $fileSpan * 0.05) @{ encoder = "libvips"; source = [string]$item.File.FullName; index = [int]$Index; total = [int]$Total; sourceBytes = [long]$sourceLengthBefore }
        }
        $saveResult = Invoke-VipsNative $saveArguments $fileLog $FileTimeoutSeconds
        if ($saveResult.TimedOut) { throw "保存超时（$FileTimeoutSeconds 秒），已终止进程" }
        if ($saveResult.ExitCode -ne 0) { throw "保存失败（exit=$($saveResult.ExitCode)）：$(($saveResult.Error -split "`n")[0])" }
        if (-not (Test-Path -LiteralPath $target.Partial)) { throw "保存命令退出码为 0 但没有产物：$($target.Partial)" }

        # 回读验证：结构（尺寸/页数/格式/alpha）必须与决策一致
        $verify = Get-ImageProbe $target.Partial
        if (-not $verify.Ok) { throw "回读产物失败：$($verify.Error)" }
        if ($verify.Pages -gt 1) { throw "产物变成多页（n-pages=$($verify.Pages)），拒绝发布" }
        if ($null -ne $resize) {
            if ($verify.Width -ne $resize.Width -or $verify.Height -ne $resize.Height) {
                throw "缩放尺寸不符：期望 $($resize.Width)x$($resize.Height)，实际 $($verify.Width)x$($verify.Height)"
            }
        } elseif ($verify.Width -ne $probe.Width -or $verify.Height -ne $probe.Height) {
            # 未要求缩放时尺寸必须与源一致：autorot 会交换宽高，所以这里比较"旋转后应有的尺寸"
            $expectedWidth = if ($needsRotate) { $probe.Height } else { $probe.Width }
            $expectedHeight = if ($needsRotate) { $probe.Width } else { $probe.Height }
            if ($verify.Width -ne $expectedWidth -or $verify.Height -ne $expectedHeight) {
                throw "尺寸不符：期望 ${expectedWidth}x${expectedHeight}，实际 $($verify.Width)x$($verify.Height)"
            }
        }
        $expectedFormatLower = $Entry.TargetFormat.ToLowerInvariant()
        # 容器格式与位深分开验证：位深类型（uchar/ushort）和容器（JPEG/PNG）是两个概念，
        # 早期版本混为一谈，导致每个文件都被判"类型不符"。
        $partialMagic = Get-MagicFormat $target.Partial
        if ($partialMagic -ne $Entry.TargetFormat) {
            throw "产物容器格式不符：期望 $($Entry.TargetFormat)，实际 $partialMagic"
        }
        $sameFormat = ($Entry.TargetFormat -eq $Entry.ContainerFormat)
        if ($sameFormat -and $verify.BandFormat -ne $probe.BandFormat) {
            # 同格式重压缩不得改位深（16-bit PNG 被降成 8-bit 是不可接受的静默降级）；
            # 换格式时位深变化是预期行为（例如 16-bit PNG → JPEG 必然是 8-bit）。
            throw "位深被意外改变：源 $($probe.BandFormat)，产物 $($verify.BandFormat)"
        }
        if ($Entry.TargetFormat -eq "PNG" -and $probe.BandFormat -eq "ushort" -and $verify.BandFormat -ne "ushort") {
            # PNG 支持 16-bit；即使源容器不同（如 16-bit TIFF → PNG），也不得静默砍成 8-bit。
            throw "位深被意外改变：16-bit 源 ushort，PNG 产物 $($verify.BandFormat)"
        }
        if ($Entry.TargetFormat -in @("PNG","WebP") -and $probe.HasAlpha -and -not $verify.HasAlpha) {
            throw "alpha 丢失：源有透明区，$($Entry.TargetFormat) 产物没有"
        }
        if ($Entry.TargetFormat -eq "JPEG" -and $verify.HasAlpha) {
            throw "产物仍是四通道：JPEG 不应保留 alpha，说明 flatten 没有生效"
        }

        $outputLength = (Get-Item -LiteralPath $target.Partial).Length
        $row.OutputWidth = $verify.Width
        $row.OutputHeight = $verify.Height
        $row.SourceInterpretation = [string]$probe.Interpretation
        $row.OutputInterpretation = [string]$verify.Interpretation
        # CMYK 源只有在目标容器不接受 4 band cmyk 时才会被 libvips 自动写成 sRGB（如 CMYK JPEG/TIFF -> PNG/WebP）。
        # 这是不经 ICC 的朴素换算，必须留在清单与批次汇总里，不能静默发生。
        $colorConversion = ""
        if ([string]$probe.Interpretation -in @("cmyk", "cmykq") -and [string]$verify.Interpretation -notin @("cmyk", "cmykq")) {
            $colorConversion = "naive-cmyk-to-srgb"
        }
        $row.ColorConversion = $colorConversion

        # 体积规则（方案 §5.5）：同格式重压缩时才要求"不变大"；显式换格式豁免，但要如实记录。
        $row.LargerThanSource = ($outputLength -gt $sourceLengthBefore)
        $gainPercent = if ($sourceLengthBefore -gt 0) { [math]::Round((1 - ($outputLength / [double]$sourceLengthBefore)) * 100, 2) } else { 0.0 }
        if ($sameFormat -and $outputLength -ge $sourceLengthBefore) {
            Remove-TempArtifacts $item $target
            $row.Status = "SKIPPED_NOT_SMALLER"
            $row.Reason = "同格式重压缩后没有变小（源 $(Format-ByteSize $sourceLengthBefore)，产物 $(Format-ByteSize $outputLength)），不发布"
            Write-Log "跳过（未变小）：$($item.RelativePath) $(Format-ByteSize $sourceLengthBefore) -> $(Format-ByteSize $outputLength)" "WARN" "file-skipped-not-smaller" @{ source=$item.File.FullName; sourceBytes=$sourceLengthBefore; outputBytes=$outputLength }
            return $row
        }
        # 收益门槛：0.5% 的"变小"要用一代有损重编码去换，不划算。默认 3%，-MinGainPercent 0 关闭。
        # 只约束同格式重压缩；显式换格式是用户主动的格式决策，不参与这个账。
        if ($sameFormat -and $MinGainPercent -gt 0 -and $gainPercent -lt $MinGainPercent) {
            Remove-TempArtifacts $item $target
            $row.Status = "SKIPPED_NOT_SMALLER"
            $row.Reason = "同格式重压缩收益不足（源 $(Format-ByteSize $sourceLengthBefore)，产物 $(Format-ByteSize $outputLength)，仅省 $gainPercent%，低于门槛 $MinGainPercent%），不发布"
            Write-Log "跳过（收益不足）：$($item.RelativePath) 仅省 $gainPercent%（门槛 $MinGainPercent%）" "WARN" "file-skipped-low-gain" @{ source=$item.File.FullName; sourceBytes=$sourceLengthBefore; outputBytes=$outputLength; gainPercent=$gainPercent; minGainPercent=$MinGainPercent }
            return $row
        }
        if ($row.LargerThanSource) {
            # 显式换格式时比源大是允许的（例如 16MP JPEG 转 PNG 会到 3-4 倍），但必须有可检索的事件，
            # 否则一批"转 PNG"能把归档目录撑大几倍而只有 CSV 里一个布尔列能看出来。
            Write-Log "产物比源大：$($item.RelativePath) $(Format-ByteSize $sourceLengthBefore) -> $(Format-ByteSize $outputLength)（显式格式转换，已发布）" "WARN" "file-output-larger-than-source" @{ source=$item.File.FullName; sourceBytes=$sourceLengthBefore; outputBytes=$outputLength }
        }

        # 源在编码期间被改动 → 不发布。长度/mtime 先查（便宜）；hash/sample 口径再比一次内容指纹，
        # 因为"同大小、同 mtime、内容已换"正是 mtime 检查看不见的那一类。
        # V3.29.147：处理前拿到的源文件读锁一直持有到发布完成，期间写入/删除/改名都会因共享冲突失败，
        # 内容等同被钉住——此时跳过第二次内容哈希（事件 publish-source-rehash-skipped）；拿不到锁时照旧复核。
        $item.File.Refresh()
        $sourceChangedReason = ""
        if ($item.File.Length -ne $sourceLengthBefore -or $item.File.LastWriteTimeUtc.Ticks -ne $sourceWriteBefore) {
            $sourceChangedReason = "源文件在处理期间被修改（大小或修改时间变了），已丢弃产物"
        } elseif ($sourceLockSkipReverify -and ($ResumeFingerprint -eq "hash" -or $ResumeFingerprint -eq "sample")) {
            Write-Log "源文件读锁自处理前持有至发布，跳过发布前二次内容哈希复核：$($item.RelativePath)" "DEBUG" "publish-source-rehash-skipped" @{ source=$item.File.FullName; relativePath=$item.RelativePath; fingerprintMode=[string]$ResumeFingerprint }
        } elseif ($ResumeFingerprint -eq "hash" -and -not [string]::IsNullOrEmpty($sourceSha)) {
            if ((Get-FileSha256 $item.File.FullName) -ne $sourceSha) {
                $sourceChangedReason = "源文件在处理期间被修改（大小与修改时间没变，内容变了），已丢弃产物"
            }
        } elseif ($ResumeFingerprint -eq "sample" -and -not [string]::IsNullOrEmpty($sourceSampleSha)) {
            if ((Get-SampledFileSha256 $item.File.FullName) -ne $sourceSampleSha) {
                $sourceChangedReason = "源文件在处理期间被修改（大小与修改时间没变，抽样内容指纹不同），已丢弃产物"
            }
        }
        if (-not [string]::IsNullOrEmpty($sourceChangedReason)) {
            Remove-TempArtifacts $item $target
            $row.Status = "FAILED"
            $row.Reason = $sourceChangedReason
            Write-Log "源文件在处理期间变化：$($item.File.FullName)" "ERROR" "source-changed" @{ source=$item.File.FullName; reason=$sourceChangedReason }
            return $row
        }
        $fullDecodeVerified = $false
        if ($script:QueueActive) {
            # 编码已完成但尚未验证：队列此时取消，丢弃 partial，不留半成品。
            if (Test-QueueCancelled) {
                Remove-TempArtifacts $item $target
                $script:QueueCancelRequested = $true
                Write-Log "队列请求取消，丢弃已编码未验证的产物：$($item.RelativePath)" "WARN" "queue-cancelled" @{ source=$item.File.FullName; phase = "pre-verify" }
                $row.Reason = "队列请求取消"
                return $row
            }
            $fileBase = (($Index - 1) / [math]::Max(1, $Total)) * 100.0
            $fileSpan = 100.0 / [math]::Max(1, $Total)
            Write-QueueProgress "verify" ($fileBase + $fileSpan * 0.5) @{ encoder = "libvips"; source = [string]$item.File.FullName; index = [int]$Index; total = [int]$Total; sourceBytes = [long]$sourceLengthBefore; outputBytes = [long]$outputLength }
        }
        if ($NoDecodeVerify) {
            $row.ValidationLevel = "STRUCTURE_ONLY"
        } else {
            $fullDecode = Invoke-FullDecodeVerify $target.Partial $fileLog $FileTimeoutSeconds
            if (-not $fullDecode.Ok) { throw $fullDecode.Reason }
            $fullDecodeVerified = $true
            $row.ValidationLevel = "FULL_DECODE"
        }

        if ($script:QueueActive -and (Test-QueueCancelled)) {
            # 发布前最后一道检查点：产物已通过完整解码，但队列要停，就不落地（partial 由 finally 清理）。
            Remove-TempArtifacts $item $target
            $script:QueueCancelRequested = $true
            Write-Log "队列请求取消，丢弃已验证未发布的产物：$($item.RelativePath)" "WARN" "queue-cancelled" @{ source=$item.File.FullName; phase = "pre-publish" }
            $row.Reason = "队列请求取消"
            return $row
        }
        $fileBase = (($Index - 1) / [math]::Max(1, $Total)) * 100.0
        $fileSpan = 100.0 / [math]::Max(1, $Total)
        if ($script:QueueActive) { Write-QueueProgress "publish" ($fileBase + $fileSpan * 0.75) @{ encoder = "libvips"; source = [string]$item.File.FullName; index = [int]$Index; total = [int]$Total; sourceBytes = [long]$sourceLengthBefore; outputBytes = [long]$outputLength } }
        # V3.29.24：发布前先把两份旧清单（规范落点 + 产物旁的历史 sidecar）从原位撤掉，对齐视频引擎
        # Compress-Video.ps1 的发布口径。读清单会回退到 legacy sidecar（见 Get-ExistingManifestPath），
        # 不撤的话换过 -ManifestDirectory 之后，续跑可能读到"上一版产物"的指纹，把不合格的旧件
        # 误判成合格归档（复审 P3-7）。
        $publishedManifest = Get-ManifestPath $dest
        # 是否允许覆盖已存在的产物：与续跑门禁同一口径。**必须在挪清单之前算**——
        # 清单一撤，Test-Path 只会回答"没有清单"，把"有清单可覆盖"误判成"无主产物"。
        $allowReplace = $Overwrite -and -not ($OutputMode -eq "source" -and -not (Test-Path -LiteralPath $publishedManifest) -and -not $ReplaceUntracked)
        $legacyImageManifest = $dest + ".image-batch.json"
        $publishEvent = { param($name, $level, $message, $data) Write-Log $message $level $name $data }
        # V3.29.121：旧清单挪进事务备份而不是直接删——发布失败、旧产物回滚到位时把它放回去，
        # 旧产物的续跑指纹才不会凭空消失（与视频引擎同一份实现，见 lib\Fbe.Common.ps1）。
        $manifestTx = Backup-ManifestBeforePublish -Paths @($publishedManifest, $legacyImageManifest) -Destination $dest -OnEvent $publishEvent
        # V3.29.28：发布改走 lib\Fbe.Common.ps1 的原子发布。以前是"Test-Path 判不存在 → Move -Force"，
        # 两步之间目标被别的实例/别的程序创建出来就会被静默覆盖，而"不覆盖无主产物"是 source 模式
        # 唯一的保命条款。现在默认只创建不覆盖（File.Move 在目标存在时直接失败），只有续跑门禁
        # 明确放行（-Overwrite 且不是无主产物）才走 Replace；目标在最后一刻出现时按竞态给结论、不覆盖。
        try {
            $null = Publish-FileAtomically -Source $target.Partial -Destination $dest -Overwrite:$allowReplace -OnEvent $publishEvent
        } catch {
            # 目标还是旧产物就恢复旧清单；已经是别人的新文件（或根本没落地）就留在备份里，不拿旧记录背书。
            Restore-ManifestBackup -Transaction $manifestTx -OnEvent $publishEvent | Out-Null
            $raceError = $_.Exception.Message
            if (-not (Test-Path -LiteralPath $dest)) { throw }
            Remove-TempArtifacts $item $target
            $raceDecision = Get-ResumeDecision $dest $item.File.FullName $policySignature
            $raceStatus = if ($null -ne $raceDecision) { [string]$raceDecision.Status } else { "SKIPPED_UNTRACKED_EXISTING" }
            $row.Status = $raceStatus
            $row.Reason = "发布瞬间目标已存在（另一个实例或程序刚创建），未覆盖；按既有产物判定：$raceError"
            Write-Log "发布竞态：$($item.RelativePath) 目标已存在，未覆盖（$raceStatus）" "WARN" "file-publish-race-existing" @{ source = $item.File.FullName; dest = $dest; status = $raceStatus }
            return $row
        }
        Complete-ManifestPublish -Transaction $manifestTx -OnEvent $publishEvent | Out-Null
        foreach ($stage in $stages) {
            if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Force -ErrorAction SilentlyContinue }
        }

        # 清单最后写：产物已落地，写清单失败只会让下次判成 untracked（可重压），不会丢产物。
        $manifestRecord = [ordered]@{
            schemaVersion      = $script:ManifestSchemaVersion
            outputMode         = $OutputMode
            # 本清单的源指纹口径，便于续跑时审阅："hash" 表示 source.sha256 是本次真实内容哈希。
            fingerprintMode    = [string]$ResumeFingerprint
            imagePolicyVersion = $script:ImagePolicyVersion
            policySignature    = $policySignature
            profile            = $Profile
            policy             = Get-PolicyDescriptor $Entry.TargetFormat
            sourceInterpretation = [string]$probe.Interpretation
            outputInterpretation = [string]$verify.Interpretation
            colorConversion    = $colorConversion
            source             = [ordered]@{
                fullPath         = $item.File.FullName
                length           = $sourceLengthBefore
                lastWriteTimeUtc = $item.File.LastWriteTimeUtc.ToString("o")
                # ticks 是续跑比较用的权威值：ISO 串会被 ConvertFrom-Json 按版本转成 DateTime，
                # 读回来再格式化就成了随区域设置变化的短格式，不能用来做相等比较。
                lastWriteUtcTicks = [long]$sourceWriteBefore
                sha256           = $sourceSha
                # V3.29.147：sample 口径的抽样内容指纹（头/中/尾各 1 MiB）；hash/metadata 口径为空串。
                sampleSha256     = $sourceSampleSha
            }
            output             = [ordered]@{
                fileName   = [IO.Path]::GetFileName($dest)
                length     = $outputLength
                width      = $verify.Width
                height     = $verify.Height
                format     = $Entry.TargetFormat
                bandFormat = $verify.BandFormat
                hasAlpha   = $verify.HasAlpha
                pages      = $verify.Pages
            }
            verification       = [ordered]@{
                structureVerified    = $true
                fullDecodeVerified   = $fullDecodeVerified
                fullDecodeVerifiedAt = $(if ($fullDecodeVerified) { (Get-Date).ToString("o") } else { "" })
                decodeVerifySkipped  = [bool]$NoDecodeVerify
            }
            tool               = [ordered]@{ vipsVersion = $script:VipsVersion; vipsPath = $script:Vips }
            runId              = $script:RunId
            createdAt          = (Get-Date).ToString("o")
        }
        try {
            Write-ImageManifest $dest $manifestRecord
        } catch {
            Write-Log "清单写入失败（产物已发布，下次会判为 untracked）：$($_.Exception.Message)" "WARN" "manifest-write-failed" @{ dest = $dest }
        }

        $row.Status = "SUCCESS"
        $row.OutputBytes = $outputLength
        $script:QueueLastDest = $dest
        if ($script:QueueActive) { Write-QueueProgress "completed" ((($Index) / [math]::Max(1, $Total)) * 100.0) @{ encoder = "libvips"; source = [string]$item.File.FullName; index = [int]$Index; total = [int]$Total; sourceBytes = [long]$sourceLengthBefore; outputBytes = [long]$outputLength } }
        $row.ReductionPercent = if ($sourceLengthBefore -gt 0) { [math]::Round((1 - ($outputLength / $sourceLengthBefore)) * 100, 2) } else { 0 }
        $row.Reason = if ($row.LargerThanSource) { "显式格式转换：产物比源大（已如实记录）" } else { "" }
        if (-not [string]::IsNullOrEmpty($colorConversion)) {
            Write-Log ("色彩空间朴素转换：{0} {1} -> {2}（未经 ICC，目标 {3}）" -f $item.RelativePath, $probe.Interpretation, $verify.Interpretation, $Entry.TargetFormat) "WARN" "color-conversion-naive-cmyk" @{
                source = $item.File.FullName
                sourceInterpretation = [string]$probe.Interpretation
                outputInterpretation = [string]$verify.Interpretation
                colorConversion = $colorConversion
                targetFormat = $Entry.TargetFormat
            }
        }
        $ratio = if ($sourceLengthBefore -gt 0) { [math]::Round((1 - ($outputLength / $sourceLengthBefore)) * 100, 1) } else { 0 }
        Write-Log ("完成 | {0} | {1} -> {2} | {3} -> {4} | 压缩率 {5}% | 验证 {6}" -f $item.RelativePath, (Format-ByteSize $sourceLengthBefore), (Format-ByteSize $outputLength), "$($probe.Width)x$($probe.Height)", "$($verify.Width)x$($verify.Height)", $ratio, $row.ValidationLevel) "INFO" "file-success" @{
            source = $item.File.FullName
            dest = $dest
            sourceBytes = $sourceLengthBefore
            outputBytes = $outputLength
            sourceWidth = $probe.Width
            sourceHeight = $probe.Height
            outputWidth = $verify.Width
            outputHeight = $verify.Height
            hasAlpha = $probe.HasAlpha
            orientation = $probe.Orientation
            targetFormat = $Entry.TargetFormat
            sourceInterpretation = [string]$probe.Interpretation
            outputInterpretation = [string]$verify.Interpretation
            colorConversion = $colorConversion
            largerThanSource = $row.LargerThanSource
            validationLevel = $row.ValidationLevel
            sourceSha256 = $sourceSha
            manifest = $row.Manifest
        }
        return $row
    } catch {
        $status = "FAILED"
        $reason = $_.Exception.Message
        $row.Status = "FAILED"
        $row.Reason = $reason
        Write-Log "失败 | $($item.RelativePath)：$reason" "ERROR" "file-failed" @{ source=$item.File.FullName; reason=$reason }
        if (-not $KeepFailedTemp) {
            Remove-TempArtifacts $item $target
        } else {
            Write-Log "已保留失败产物（-KeepFailedTemp）：$($target.TempPrefix)*" "WARN" "failed-temp-kept" @{ prefix = $target.TempPrefix }
        }
        return $row
    } finally {
        if ($null -ne $sourceReadLock) {
            try { $sourceReadLock.Dispose() } catch { }
            $sourceReadLock = $null
        }
        $timer.Stop()
        $row.ElapsedSeconds = [math]::Round($timer.Elapsed.TotalSeconds, 2)
    }
}

function Get-ImagePeakBytes([object]$Probe) {
    if ($null -eq $Probe -or -not $Probe.Ok) { return 0L }
    $pixels = [double]$Probe.Width * [double]$Probe.Height
    if ($pixels -le 0) { return 0L }
    $bands = if ($Probe.Bands -gt 0) { [int]$Probe.Bands } else { 4 }
    $sampleBytes = switch ([string]$Probe.BandFormat) {
        "ushort" { 2 } "short" { 2 }
        "uint" { 4 } "int" { 4 } "float" { 4 }
        "double" { 8 }
        default { 1 }
    }
    return [long]($pixels * $bands * $sampleBytes * $script:PeakBytesPerSampleFactor) + [long]$script:PeakProcessOverheadBytes
}

function Get-EffectiveWorkerCount([int]$Requested, [object[]]$Entries) {
    $cores = [Environment]::ProcessorCount
    $coreCap = [math]::Max(1, [math]::Min(8, $cores - 1))
    $count = [math]::Min($Requested, $coreCap)
    if ($count -lt $Requested) {
        Write-Log "并发数被 CPU 上限削减：请求 $Requested，实际 $count（逻辑核 $cores，硬上限 $coreCap）" "WARN" "workers-cpu-capped" @{ requested = $Requested; effective = $count; cores = $cores }
    }

    $maxPeak = 0L
    foreach ($entry in $Entries) {
        $peak = Get-ImagePeakBytes $entry.Probe
        if ($peak -gt $maxPeak) { $maxPeak = $peak }
    }
    if ($maxPeak -le 0 -and $Entries.Count -gt 0) {
        # V3.29.29：探测已下放到处理环节，整批都还没有 Probe，上面这轮算不出峰值。
        # 直接退回 512MB 定值会让"整批大图"被明显高估并发（一个 1 亿像素的 TIFF 峰值远超定值）。
        # 折中：按源文件体积取前 8 个候选全部探一次，取其中最大的单 worker 峰值当上界
        # （V3.29.133）。只探体积最大的一张不够稳：无损/低压缩格式与高压缩 JPEG 混批时，
        # 字节最大的未必是像素最多的那一张；多探几次 vipsheader 只花毫秒级，上界仍由
        # "空闲内存 45%"兜住。
        $anchorLimit = 8
        $anchorCandidates = @($Entries | Where-Object { $null -ne $_.Item -and $null -ne $_.Item.File } | Sort-Object @{ Expression = { [long]$_.Item.File.Length }; Descending = $true } | Select-Object -First $anchorLimit)
        $anchorCount = 0
        $anchorPeak = $null
        $anchorPeakBytes = 0L
        foreach ($candidate in $anchorCandidates) {
            $anchorCount++
            $candidateProbe = Get-ImageProbe $candidate.Item.File.FullName
            $candidatePeak = Get-ImagePeakBytes $candidateProbe
            if ($candidatePeak -gt $anchorPeakBytes) {
                $anchorPeakBytes = $candidatePeak
                $anchorPeak = $candidate
            }
        }
        if ($anchorPeakBytes -gt 0 -and $null -ne $anchorPeak) {
            $maxPeak = $anchorPeakBytes
            Write-Log ("单 worker 峰值按体积前 {0} 候选探测：{1}（{2}）" -f $anchorCount, $anchorPeak.Item.RelativePath, (Format-ByteSize $maxPeak)) "INFO" "workers-peak-anchored" @{ anchor = $anchorPeak.Item.File.FullName; peakBytes = $maxPeak; anchorCount = $anchorCount; anchorLimit = $anchorLimit }
        }
    }
    if ($maxPeak -le 0) { $maxPeak = [long]$script:PeakFloorBytes }

    $freeBytes = 0L
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $freeBytes = [long]$os.FreePhysicalMemory * 1024L
    } catch {
        Write-Log "读不到空闲物理内存（$($_.Exception.Message)），并发数按 CPU 上限 $count 执行" "WARN" "workers-memory-unknown" @{ effective = $count }
    }
    if ($freeBytes -gt 0) {
        # 只允许用掉 45% 空闲内存：留出系统、杀毒扫描和其它程序的余量。
        $allowed = [int][math]::Floor(([double]$freeBytes * $script:DiskHeadroomRatio) / [double]$maxPeak)
        if ($allowed -lt 1) { $allowed = 1 }
        if ($allowed -lt $count) {
            Write-Log ("并发数被内存上限削减：{0} -> {1}（单 worker 峰值约 {2}，空闲 {3}）" -f $count, $allowed, (Format-ByteSize $maxPeak), (Format-ByteSize $freeBytes)) "WARN" "workers-memory-capped" @{ requested = $count; effective = $allowed; peakBytes = $maxPeak; freeBytes = $freeBytes }
            $count = $allowed
        }
    }
    return [math]::Max(1, $count)
}

function Invoke-ImageWorkerBatch {
    param(
        [object[]]$Work,
        [int]$WorkerCount,
        [string]$LogDir
    )

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $selfExe = (Get-Process -Id $PID).Path
    $jobFile = Join-Path $LogDir ("jobs-image-" + $script:RunId + ".json")

    # 只有"真的要做"的条目才进作业文件；预检已排除的由父进程就地出行，省一次进程调度。
    $jobEntries = New-Object System.Collections.Generic.List[object]
    $sequenceOf = @{}
    $index = 0
    foreach ($entry in $Work) {
        $index++
        $sequenceOf[[string]$entry.Item.File.FullName] = $index
        if (-not [string]::IsNullOrEmpty($entry.Status)) { continue }
        $jobEntries.Add([ordered]@{
            sequence        = $index
            source          = $entry.Item.File.FullName
            relativePath    = $entry.Item.RelativePath
            label           = $entry.Item.Label
            rootPath        = $entry.Item.RootPath
            targetFormat    = [string]$entry.TargetFormat
            containerFormat = [string]$entry.ContainerFormat
            status          = ""
            reason          = ""
            probe           = $entry.Probe
        })
    }

    $payload = [ordered]@{
        schemaVersion = 1
        runId         = $script:RunId
        settings      = [ordered]@{
            outputMode         = $OutputMode
            outputRoot         = $script:OutputRoot
            profile            = $Profile
            # 凡是进入 policySignature 的决策都必须随作业文件下发；漏一个就会出现
            # "串行与并发产物不同、清单签名也对不上"的静默分叉（-Quality 曾经就是这样丢的）。
            quality            = [int]$Quality
            maxLongEdge        = $MaxLongEdge
            minGainPercent     = [int]$MinGainPercent
            alphaBackground    = $AlphaBackground
            overwrite          = [bool]$Overwrite
            replaceUntracked   = [bool]$ReplaceUntracked
            manifestDirectory  = [string]$script:ManifestRoot
            keepFailedTemp     = [bool]$KeepFailedTemp
            noDecodeVerify     = [bool]$NoDecodeVerify
            verifyExistingDecode = [bool]$VerifyExistingDecode
            fileTimeoutSeconds = $FileTimeoutSeconds
        }
        # 必须 ToArray：对 List[object]（元素是字典/PSCustomObject）用 @() 会在
        # PSEnumerableBinder 里抛 Argument types do not match，这是 PowerShell 的绑定缺陷。
        entries       = $jobEntries.ToArray()
    }
    [IO.File]::WriteAllText($jobFile, ($payload | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))

    $processes = New-Object System.Collections.Generic.List[object]
    try {
        for ($i = 0; $i -lt $WorkerCount; $i++) {
            $resultFile = Join-Path $LogDir ("worker-image-" + $script:RunId + "-w$i.json")
            if (Test-Path -LiteralPath $resultFile) { Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue }
            $psi = [Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = $selfExe
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            # V3.29.125 Phase 1：本函数已搬到 lib\image\ImageWorker.ps1，$PSScriptRoot/$PSCommandPath 指向模块文件；
            # worker 必须重新拉起入口脚本，工作目录也回到入口所在目录（拆分前即如此）。
            $entryScriptPath = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) "Compress-Image.ps1"
            $psi.WorkingDirectory = Split-Path -Parent $entryScriptPath
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            # source 模式不能把 -OutputPath 传给 worker（会触发 source+OutputPath 互斥校验）；
            # worker 从作业文件恢复 outputMode=source 后自己推导各源文件的父目录。
            $workerArgs = [System.Collections.Generic.List[string]]::new()
            foreach ($argument in @(
                "-NoLogo", "-NoProfile", "-NonInteractive",
                "-ExecutionPolicy", "Bypass",
                "-File", $entryScriptPath,
                "-InputPath", $script:InputSpecs[0].Path,
                "-WorkerJobsFile", $jobFile,
                "-WorkerIndex", $i,
                "-WorkerCount", $WorkerCount,
                "-WorkerResultFile", $resultFile,
                "-WorkerParentPid", $PID,
                "-RunIdOverride", ($script:RunId + "-w$i"),
                # 日志目录必须显式下传：父进程可能用了 -LogDirectory，worker 自己按 RunId 推导会算到别处，
                # 而且每个 worker 都会在默认日志根下多建一个空目录。
                "-LogDirectory", $LogDir
            )) { [void]$workerArgs.Add([string]$argument) }
            if ($OutputMode -eq "source") {
                [void]$workerArgs.Add("-OutputMode"); [void]$workerArgs.Add("source")
            } else {
                [void]$workerArgs.Add("-OutputPath"); [void]$workerArgs.Add($script:OutputRoot)
            }
            # 子进程不继承父进程的 -VipsPath，必须显式传下去（否则会去默认路径找不到 vips）。
            if (-not [string]::IsNullOrWhiteSpace($VipsPath)) {
                [void]$workerArgs.Add("-VipsPath")
                [void]$workerArgs.Add($VipsPath)
            }
            if ($ExitWithCode) { [void]$workerArgs.Add("-ExitWithCode") }
            # 指纹口径必须与父进程一致：否则并发批次里 worker 会按另一种口径判定续跑并写清单。
            [void]$workerArgs.Add("-ResumeFingerprint")
            [void]$workerArgs.Add($ResumeFingerprint)
            foreach ($argument in $workerArgs) { [void]$psi.ArgumentList.Add([string]$argument) }

            $process = [Diagnostics.Process]::new()
            $process.StartInfo = $psi
            [void]$process.Start()
            try { $process.PriorityClass = [Diagnostics.ProcessPriorityClass]::BelowNormal } catch {}
            Write-Log "worker $i 已启动（PID $($process.Id)，优先级 BelowNormal）" "INFO" "worker-started" @{ workerIndex = $i; pid = $process.Id }
            $processes.Add([pscustomobject]@{
                Index      = $i
                Process    = $process
                ResultFile = $resultFile
                StdOut     = $process.StandardOutput.ReadToEndAsync()
                StdErr     = $process.StandardError.ReadToEndAsync()
            })
        }

        $rows = @{}
        # 每个 worker 只分到 jobEntries 的一份；用分片大小（而非含预检跳过的 $Work 总数）推上限，
        # 否则 MaxWorkers 倍地放大等待时长，卡死的 worker 要空等很久才被杀。
        $perWorkerJobs = [int][math]::Ceiling($jobEntries.Count / [double][math]::Max(1, $WorkerCount))
        foreach ($slot in $processes) {
            # worker 自己按 -FileTimeoutSeconds 收尾，但卡在不可中断状态时同样收不回来：父进程给一个
            # 由"单文件超时 × 本分片候选数"推出的上限，超了就强杀并让该分片按 FAILED 记账。
            $slotCeiling = [int][math]::Min([int]::MaxValue, ([double]$FileTimeoutSeconds * [double][math]::Max(1, $perWorkerJobs) + 600) * 1000)
            [void](Wait-ProcessExitBounded -Process $slot.Process -WaitMilliseconds $slotCeiling -Context "image-worker" -Data @{ workerIndex = $slot.Index; waitSeconds = [math]::Round($slotCeiling / 1000.0, 1) })
            # 收不回来的进程读 ExitCode 会抛异常，用一个哨兵值让下面的日志/记账继续走完。
            $slotExitCode = if ($slot.Process.HasExited) { $slot.Process.ExitCode } else { -1 }
            $outText = ""
            $errText = ""
            try { $outText = $slot.StdOut.GetAwaiter().GetResult() } catch {}
            try { $errText = $slot.StdErr.GetAwaiter().GetResult() } catch {}
            $consoleFile = Join-Path $LogDir ("worker-image-" + $script:RunId + "-w$($slot.Index).console.log")
            [IO.File]::WriteAllText($consoleFile, ($outText + $errText), [Text.UTF8Encoding]::new($true))

            if (Test-Path -LiteralPath $slot.ResultFile) {
                try {
                    $result = [IO.File]::ReadAllText($slot.ResultFile, [Text.UTF8Encoding]::new($false)) | ConvertFrom-Json
                    $adopted = 0
                    foreach ($row in $result.rows) {
                        # 行本身不带序号（New-Row 不知道自己在第几个），按源路径回查父进程的序号。
                        $key = [string]$row.Source
                        if ($sequenceOf.ContainsKey($key)) { $rows[[int]$sequenceOf[$key]] = $row; $adopted++ }
                        else { Write-Log "worker $($slot.Index) 回传了未知文件的行：$key" "WARN" "worker-row-unknown" @{ workerIndex = $slot.Index; source = $key; status = $row.Status } }
                    }
                    Write-Log "worker $($slot.Index) 完成：$($result.rowCount) 行，采纳 $adopted（退出码 $slotExitCode）" "INFO" "worker-finished" @{ workerIndex = $slot.Index; rowCount = $result.rowCount; adopted = $adopted; exitCode = $slotExitCode }
                } catch {
                    Write-Log "worker $($slot.Index) 结果文件无法解析：$($_.Exception.Message)" "ERROR" "worker-result-unreadable" @{ workerIndex = $slot.Index; resultFile = $slot.ResultFile }
                }
            } else {
                Write-Log "worker $($slot.Index) 没有产出结果文件（退出码 $slotExitCode），其分片按 FAILED 记账：$consoleFile" "ERROR" "worker-no-result" @{ workerIndex = $slot.Index; exitCode = $slotExitCode; consoleLog = $consoleFile }
            }
        }
    } finally {
        foreach ($slot in $processes) {
            if (-not $slot.Process.HasExited) {
                try { $slot.Process.Kill($true) } catch {}
                Write-Log "worker $($slot.Index) 未正常退出，已强制结束" "WARN" "worker-killed" @{ workerIndex = $slot.Index }
            }
            $slot.Process.Dispose()
        }
    }

    # 按原始顺序出行：预检跳过的父进程本地生成，其余取 worker 结果，缺的补 FAILED（绝不丢行）。
    $ordered = New-Object System.Collections.Generic.List[object]
    $index = 0
    foreach ($entry in $Work) {
        $index++
        if (-not [string]::IsNullOrEmpty($entry.Status)) {
            $row = New-Row $entry.Item $entry.Status $entry.Reason
            if ($null -ne $entry.Probe) {
                $row.SourceWidth = $entry.Probe.Width
                $row.SourceHeight = $entry.Probe.Height
                $row.HasAlpha = $entry.Probe.HasAlpha
                $row.Orientation = $entry.Probe.Orientation
            }
            $row.CompletedAt = (Get-Date).ToString("o")
            $ordered.Add($row)
            Write-Log ("跳过 [{0}/{1}] {2}：{3}" -f $index, $Work.Count, $entry.Item.RelativePath, $entry.Reason) "WARN" "file-skipped" @{ source = $entry.Item.File.FullName; status = $entry.Status }
            continue
        }
        if ($rows.ContainsKey($index)) {
            $ordered.Add($rows[$index])
            continue
        }
        $row = New-Row $entry.Item "FAILED" "worker 进程未产出该文件的结果（可能被强制结束或崩溃），详见批次日志 _logs\worker-image-*.console.log"
        if ($null -ne $entry.Probe) {
            $row.SourceWidth = $entry.Probe.Width
            $row.SourceHeight = $entry.Probe.Height
            $row.HasAlpha = $entry.Probe.HasAlpha
            $row.Orientation = $entry.Probe.Orientation
        }
        $row.CompletedAt = (Get-Date).ToString("o")
        $ordered.Add($row)
        Write-Log "worker 未回传结果，按 FAILED 记账：$($entry.Item.File.FullName)" "ERROR" "worker-row-missing" @{ source = $entry.Item.File.FullName }
    }

    Write-Log ("并发批结束：worker {0}，文件 {1}，耗时 {2:N1}s" -f $WorkerCount, $Work.Count, $sw.Elapsed.TotalSeconds) "INFO" "worker-batch-finished" @{ workers = $WorkerCount; files = $Work.Count; elapsedSeconds = [math]::Round($sw.Elapsed.TotalSeconds, 1) }
    return $ordered.ToArray()
}

