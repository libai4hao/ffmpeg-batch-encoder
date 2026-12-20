#Requires -Version 7.0
# 音频引擎 内部模块：AudioEncoder.ps1（V3.29.125 Phase 1，自 Compress-Audio.ps1 按职责拆出）。
# 由 Compress-Audio.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Invoke-AudioEncode {
    param([System.IO.FileInfo]$File, [hashtable]$Target, [object]$Probe, [string]$PlanName)
    $encArgs = [System.Collections.Generic.List[string]]::new()
    $encArgs.Add('-hide_banner'); $encArgs.Add('-nostdin'); $encArgs.Add('-y'); $encArgs.Add('-v'); $encArgs.Add('error')
    $encArgs.Add('-i'); $encArgs.Add($File.FullName)
    switch ($PlanName) {
        'flac' {
            $encArgs.Add('-map'); $encArgs.Add('0:a'); $encArgs.Add('-map_metadata'); $encArgs.Add('0')
            # 封面尽力保留（attached_pic → FLAC METADATA_BLOCK_PICTURE）
            if ($Probe.HasAttachedPic) {
                $encArgs.Add('-map'); $encArgs.Add('0:v'); $encArgs.Add('-c:v'); $encArgs.Add('copy')
                $encArgs.Add('-disposition:v:0'); $encArgs.Add('attached_pic')
            }
            $encArgs.Add('-c:a'); $encArgs.Add('flac'); $encArgs.Add('-compression_level'); $encArgs.Add('8')
        }
        'aac' {
            $encArgs.Add('-map'); $encArgs.Add('0:a'); $encArgs.Add('-map_metadata'); $encArgs.Add('0')
            # V3.29.25：M4A/MP4 用 covr 携带封面，补 attached_pic 映射。以前只转音频流，
            # portable-aac 出来的 M4A 静默丢封面（与文件头"封面尽力保留"的承诺不符）。
            if ($Probe.HasAttachedPic) {
                $encArgs.Add('-map'); $encArgs.Add('0:v'); $encArgs.Add('-c:v'); $encArgs.Add('copy')
                $encArgs.Add('-disposition:v:0'); $encArgs.Add('attached_pic')
            }
            $encArgs.Add('-c:a'); $encArgs.Add('aac'); $encArgs.Add('-b:a'); $encArgs.Add('192k')
        }
        'opus' {
            # Ogg 容器不接收独立视频流（attached_pic 走 METADATA_BLOCK_PICTURE，ffmpeg 的 ogg 封装
            # 不支持从视频流搬运），所以这里刻意不映射封面——与 aac 的差异是容器能力，不是漏写。
            $encArgs.Add('-map'); $encArgs.Add('0:a'); $encArgs.Add('-map_metadata'); $encArgs.Add('0')
            $encArgs.Add('-c:a'); $encArgs.Add('libopus'); $encArgs.Add('-b:a'); $encArgs.Add('96k')
        }
    }
    $encArgs.Add($Target.Partial)

    # 编码前先登记临时产物：被强杀时引擎的 finally 不会执行，只有登记过的路径能被队列安全清掉。
    Register-QueueTemp -Path $Target.Partial

    # 6 倍实时对音频编码非常宽松（flac/opus/aac 通常远快于实时），但能兜住卡死的进程。
    $encLimit = Resolve-StageTimeout -Configured $EncodeTimeoutSeconds -DurationSeconds ([double]$Probe.DurationSeconds) -Factor 6 -Minimum 600
    # -PollCancel：编码期间就响应取消文件。以前只在 ffmpeg 返回后检查，卡死时按取消完全没用。
    $result = Invoke-AudioNative -FilePath $script:FFmpeg -Arguments $encArgs -TimeoutSeconds $encLimit -Stage 'encode' -PollCancel

    if ($result.Cancelled) {
        if (Test-Path -LiteralPath $Target.Partial) { Remove-Item -LiteralPath $Target.Partial -Force -ErrorAction SilentlyContinue }
        return @{ Ok = $false; Cancelled = $true; Reason = '编码期间收到取消' }
    }
    if ($result.TimedOut) {
        if (Test-Path -LiteralPath $Target.Partial) { Remove-Item -LiteralPath $Target.Partial -Force -ErrorAction SilentlyContinue }
        return @{ Ok = $false; Cancelled = $false; Reason = "编码超时（$encLimit 秒）：疑似坏盘、网盘断连或编码器卡死；-EncodeTimeoutSeconds 0 可关闭、-1 为按时长自动" }
    }

    $err = $result.Error
    if ($result.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $Target.Partial)) {
        if (Test-Path -LiteralPath $Target.Partial) { Remove-Item -LiteralPath $Target.Partial -Force }
        $first = @($err -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
        return @{ Ok = $false; Cancelled = $false; Reason = "ffmpeg 退出码 $($result.ExitCode)$(if ($first) { '：' + $first } else { '' })" }
    }
    return @{ Ok = $true; Cancelled = $false; Bytes = (Get-Item -LiteralPath $Target.Partial).Length }
}

function Get-FrameMd5Hash {
    # framemd5 的数据行形如 "0, 0, 0, 1024, 4096, <32位hash>"；表头行（# 开头）返回 $null。
    param([string]$Line)
    if ([string]::IsNullOrWhiteSpace($Line) -or $Line.StartsWith('#')) { return $null }
    $m = [regex]::Match($Line, '([0-9a-fA-F]{32})\s*$')
    if (-not $m.Success) { return $null }
    return $m.Groups[1].Value.ToLowerInvariant()
}

function Test-AudioMd5Equal {
    # 两个 framemd5 流式逐帧比对：任何时刻只持有一行，内存不随帧数增长。
    # 不一致立刻收工并杀两个进程；帧数不同（多帧/缺帧）也算不一致。
    param([string]$SourcePath, [string]$OutputPath, [double]$DurationSeconds = 0)
    $limit = Resolve-StageTimeout -Configured $VerifyTimeoutSeconds -DurationSeconds $DurationSeconds -Factor 3 -Minimum 180

    # 必须统一分帧再算哈希：WAV 解码常给 4096 样本/帧，FLAC 解码按编码块大小（可能 1024），
    # 逐帧比对前先 asetnsamples 成固定 4096，否则同一段音频会因为帧边界不同被判成不一致。
    $args1 = @('-v', 'error', '-i', $SourcePath, '-map', '0:a', '-af', 'asetnsamples=n=4096:p=1', '-f', 'framemd5', '-')
    $args2 = @('-v', 'error', '-i', $OutputPath, '-map', '0:a', '-af', 'asetnsamples=n=4096:p=1', '-f', 'framemd5', '-')

    $p1 = [Diagnostics.Process]::new()
    $p2 = [Diagnostics.Process]::new()
    foreach ($pair in @(@($p1, $args1), @($p2, $args2))) {
        $psi = [System.Diagnostics.ProcessStartInfo]::new()
        $psi.FileName = $script:FFmpeg
        foreach ($a in $pair[1]) { $psi.ArgumentList.Add([string]$a) }
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        try { $psi.StandardOutputEncoding = [Text.Encoding]::UTF8 } catch { }
        $pair[0].StartInfo = $psi
    }

    $frames = 0
    $reason = ''
    $timedOut = $false
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        if (-not $p1.Start()) { return @{ Ok = $false; Reason = '无法启动源文件 framemd5 校验进程'; Frames = 0 } }
        if (-not $p2.Start()) { Stop-AudioProcessTree -Process $p1 -Context 'verify-md5-start'; return @{ Ok = $false; Reason = '无法启动输出文件 framemd5 校验进程'; Frames = 0 } }
        try { $p1.PriorityClass = 'BelowNormal' } catch { }
        try { $p2.PriorityClass = 'BelowNormal' } catch { }

        $err1 = $p1.StandardError.ReadToEndAsync()
        $err2 = $p2.StandardError.ReadToEndAsync()
        $r1 = $p1.StandardOutput
        $r2 = $p2.StandardOutput
        $t1 = $null
        $t2 = $null

        while ($true) {
            if ($null -eq $t1) { $t1 = $r1.ReadLineAsync() }
            if ($null -eq $t2) { $t2 = $r2.ReadLineAsync() }

            if (-not [System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($t1, $t2), 250)) {
                # 两个进程都在等 IO 时也不能无限等：超时就双双掐掉。
                if ($sw.Elapsed.TotalSeconds -ge $limit) { $timedOut = $true; $reason = "framemd5 校验超时（$limit 秒）"; break }
                if (Test-QueueCancelled) { $reason = '校验期间收到取消'; break }
                continue
            }

            $line1 = $null; $line2 = $null
            try { $line1 = $t1.GetAwaiter().GetResult(); $line2 = $t2.GetAwaiter().GetResult() } catch { $reason = "读取 framemd5 输出失败：$($_.Exception.Message)"; break }
            $t1 = $null; $t2 = $null

            if ($null -eq $line1 -and $null -eq $line2) { break }              # 两边同时结束
            if ($null -eq $line1 -or $null -eq $line2) {
                $reason = "帧数不一致（源=$(if ($null -eq $line1) { '已结束' } else { '还有帧' })，输出=$(if ($null -eq $line2) { '已结束' } else { '还有帧' })，第 $($frames + 1) 帧处）"
                break
            }

            $h1 = Get-FrameMd5Hash $line1
            $h2 = Get-FrameMd5Hash $line2
            if ($null -eq $h1 -or $null -eq $h2) { continue }                   # 表头/空行不计帧

            $frames++
            if ($h1 -ne $h2) { $reason = "第 $frames 帧哈希不一致（源 $h1 / 输出 $h2）"; break }
        }
    } finally {
        $sw.Stop()
        foreach ($p in @($p1, $p2)) {
            try { if (-not $p.HasExited) { $p.Kill($true) } } catch { }
            $p.Dispose()
        }
    }

    if ($timedOut) {
        Write-Event -Event 'audio-verify-md5-timeout' -File $OutputPath -Extra @{ level = 'error'; timeoutSeconds = $limit }
        return @{ Ok = $false; Reason = $reason; Frames = $frames }
    }
    if ($reason) {
        Write-Event -Event 'audio-verify-md5-mismatch' -File $OutputPath -Extra @{ level = 'error'; frames = $frames; reason = $reason }
        return @{ Ok = $false; Reason = $reason; Frames = $frames }
    }
    if ($frames -eq 0) { return @{ Ok = $false; Reason = 'framemd5 没有产生任何帧，无法证明无损'; Frames = 0 } }
    return @{ Ok = $true; Reason = ''; Frames = $frames }
}

function Test-AudioDecodable {
    param([string]$Path, [double]$DurationSeconds = 0)
    $limit = Resolve-StageTimeout -Configured $VerifyTimeoutSeconds -DurationSeconds $DurationSeconds -Factor 3 -Minimum 180
    $result = Invoke-AudioNative -FilePath $script:FFmpeg -TimeoutSeconds $limit -Stage 'verify-decode' -Arguments @(
        '-v', 'error', '-i', $Path, '-map', '0:a', '-f', 'null', '-')
    if ($result.TimedOut) {
        Write-Event -Event 'audio-verify-decode-timeout' -File $Path -Extra @{ level = 'error'; timeoutSeconds = $limit }
        return @{ Ok = $false; Reason = "解码验证超时（$limit 秒）：疑似坏盘、网盘断连或解码器卡死" }
    }
    $err = $result.Error
    if ($result.ExitCode -ne 0 -or $err.Trim()) {
        return @{ Ok = $false; Reason = "解码验证失败$(if ($err.Trim()) { '：' + ($err -split "`n")[0] } else { '' })" }
    }
    return @{ Ok = $true; Reason = '' }
}

function Test-AudioVerified {
    param([System.IO.FileInfo]$File, [hashtable]$Target, [string]$PlanName, [double]$DurationSeconds = 0)
    if ($PlanName -eq 'flac') {
        $cmp = Test-AudioMd5Equal -SourcePath $File.FullName -OutputPath $Target.Partial -DurationSeconds $DurationSeconds
        if (-not $cmp.Ok) {
            return @{ Ok = $false; Reason = "framemd5 逐流比对未通过（输出非无损）：$($cmp.Reason)" }
        }
        return @{ Ok = $true; Reason = '' }
    }
    return Test-AudioDecodable -Path $Target.Partial -DurationSeconds $DurationSeconds
}

