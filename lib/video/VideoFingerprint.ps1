#Requires -Version 7.0
# 视频引擎内部模块：VideoFingerprint.ps1（V3.29.124 Phase 1，自 Compress-Video.ps1 按职责拆出）。
# 由 Compress-Video.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Initialize-HashProvider {
    # 源哈希必须在后台线程上跑（编码前开始、与 ffmpeg 重叠），而 PowerShell 的脚本块不能在没有
    # runspace 的线程池线程上执行，所以哈希实现放在这里编译一次，同步与异步共用同一份代码。
    if ($script:HashProviderState -ne 0) { return ($script:HashProviderState -gt 0) }
    if ("FbeNative.Hash" -as [type]) { $script:HashProviderState = 1; return $true }
    try {
        Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.CompilerServices;
using System.Security.Cryptography;
using System.Threading;
using System.Threading.Tasks;

namespace FbeNative {
    public static class Hash {
        // 进行中的异步哈希 → 可取消句柄（V3.29.146）。Task 读完或进入终态后可被回收。
        static readonly ConditionalWeakTable<Task<string>, CancellationTokenSource> Tokens =
            new ConditionalWeakTable<Task<string>, CancellationTokenSource>();

        // Streamed in 4 MB blocks: a multi-GB source must not be pulled into memory whole.
        public static string Sha256File(string path) {
            return Sha256File(path, CancellationToken.None);
        }

        public static string Sha256File(string path, CancellationToken token) {
            using (var sha = IncrementalHash.CreateHash(HashAlgorithmName.SHA256))
            using (var stream = File.OpenRead(path)) {
                var buffer = new byte[4 * 1024 * 1024];
                int read;
                while ((read = stream.Read(buffer, 0, buffer.Length)) > 0) {
                    token.ThrowIfCancellationRequested();
                    sha.AppendData(buffer, 0, read);
                }
                return BitConverter.ToString(sha.GetHashAndReset()).Replace("-", "");
            }
        }

        public static Task<string> Sha256FileAsync(string path) {
            var cts = new CancellationTokenSource();
            // 把同一个 token 传给 Task.Run：否则 ThrowIfCancellationRequested 抛出的 OCE 与任务
            // 不关联，终态会变成 Faulted 而不是 Canceled（调用方按 Canceled 判定取消生效）。
            var task = Task.Run(() => Sha256File(path, cts.Token), cts.Token);
            Tokens.Add(task, cts);
            return task;
        }

        public static void Cancel(Task<string> task) {
            // 只在下一轮 4 MB 分块检查生效：已阻塞在 Read 里的调用仍可能等不到，调用方要保留有界等待。
            if (task == null) { return; }
            CancellationTokenSource cts;
            if (!Tokens.TryGetValue(task, out cts)) { return; }
            try { cts.Cancel(); } catch (ObjectDisposedException) { return; }
            // 任务以 Canceled 终态结束而没人再取结果：挂个观察器，避免 UnobservedTaskException 噪声。
            task.ContinueWith(
                t => { var ignored = t.Exception; },
                CancellationToken.None,
                TaskContinuationOptions.ExecuteSynchronously,
                TaskScheduler.Default);
        }
    }
}
'@
        $script:HashProviderState = 1
        return $true
    } catch {
        Write-SwallowedException "hash-provider" $_.Exception.Message
        $script:HashProviderState = -1
        return $false
    }
}

function Get-FileSha256([string]$Path) {
    # 后台哈希不可用（Add-Type 被禁、没有编译器）时退回纯 PowerShell 实现：同步路径必须一直可用，
    # 否则 Start-SourceHashAsync 返回 $null 之后，Complete-SourceHashAsync 的"退回同步"会把整个文件判失败。
    if (Initialize-HashProvider) { return [FbeNative.Hash]::Sha256File($Path) }
    $sha = [Security.Cryptography.SHA256]::Create()
    $stream = $null
    try {
        $stream = [IO.File]::OpenRead($Path)
        $buffer = New-Object byte[] (4MB)
        while ($true) {
            $read = $stream.Read($buffer, 0, $buffer.Length)
            if ($read -le 0) { break }
            [void]$sha.TransformBlock($buffer, 0, $read, $null, 0)
        }
        [void]$sha.TransformFinalBlock([byte[]]::new(0), 0, 0)
        return ([BitConverter]::ToString($sha.Hash)).Replace("-","")
    } finally {
        if ($stream) { $stream.Dispose() }
        $sha.Dispose()
    }
}

function Start-SourceHashAsync([string]$Path) {
    # 返回 $null 表示后台哈希不可用，调用方在 join 处退回同步计算，语义不变。
    # 续跑判定已经为这份源算过指纹时直接复用：同一份源再全量读一遍纯属浪费，4 GB 要数秒、
    # 机械盘上的大归档要几分钟，而编码已经等着发布（V3.29.7 前这里会重复哈希）。
    $cached = Get-CachedSourceFingerprint $Path
    if ($null -ne $cached) { return [Threading.Tasks.Task]::FromResult($cached) }
    if (-not (Initialize-HashProvider)) { return $null }
    try { return [FbeNative.Hash]::Sha256FileAsync($Path) }
    catch { Write-SwallowedException "start-source-hash" $_.Exception.Message; return $null }
}

function Get-SourceFingerprintKey([IO.FileInfo]$File) {
    # 缓存键 = 路径 + 大小 + 修改时间：源被改写时键就变了，不会拿旧哈希冒充新内容。
    $File.Refresh()
    return ("{0}|{1}|{2}" -f $File.FullName, $File.Length, $File.LastWriteTimeUtc.Ticks)
}

function Get-CachedSourceFingerprint([string]$Path) {
    # 只读缓存、不算：调用方要的是"已经算过的值"，没算过返回 $null 由它自己决定怎么算。
    try {
        $file = [IO.FileInfo]::new($Path)
        if (-not $file.Exists) { return $null }
        $key = Get-SourceFingerprintKey $file
        if ($script:SourceFingerprintCache.ContainsKey($key)) { return $script:SourceFingerprintCache[$key] }
    } catch { Write-SwallowedException "source-fingerprint-cache-lookup" $_.Exception.Message }
    return $null
}

function Complete-SourceHashAsync($Task, [string]$Path) {
    if ($null -eq $Task) { return (Get-FileSha256 $Path) }
    return $Task.GetAwaiter().GetResult()
}

function Get-SourceFingerprint([IO.FileInfo]$File) {
    # One hash per (file, size, ticks) per run: the resume check and the pre-publish re-check both
    # ask for the same answer, and a 4 GB source must not be read twice. Keying on size + ticks
    # means a file modified underneath us is re-hashed instead of serving a stale value.
    $key = Get-SourceFingerprintKey $File
    if ($script:SourceFingerprintCache.ContainsKey($key)) { return $script:SourceFingerprintCache[$key] }
    $hash = Get-FileSha256 $File.FullName
    $script:SourceFingerprintCache[$key] = $hash
    return $hash
}

function Get-SampledSourceFingerprint([IO.FileInfo]$File) {
    # V3.29.147：-ResumeFingerprint sample 口径的抽样内容指纹（头/中/尾各 1 MiB，见 Get-SampledFileSha256）。
    # 与全量哈希分开缓存：两者的值不可互换，键仍是路径+大小+ticks，源被改写后不会拿旧抽样值冒充新内容。
    $key = Get-SourceFingerprintKey $File
    if ($script:SampleFingerprintCache.ContainsKey($key)) { return $script:SampleFingerprintCache[$key] }
    $sample = Get-SampledFileSha256 $File.FullName
    $script:SampleFingerprintCache[$key] = $sample
    return $sample
}

function Get-EncoderParamSignature(
    [string]$EncoderName, [int]$Pools, [int]$FrameThreads, [int]$Crf, [string]$ProfileName,
    [string]$AmfRateControl = "cqp", [bool]$AmfVbaq = $false, [bool]$AmfPreAnalysis = $false,
    [string]$AmfQuality = "balanced", [int]$AmfQpI = 24, [int]$AmfQpP = 26
) {
    # Fingerprint every parameter that changes encoded pixels/bitstream. auto stores one policy
    # signature so a given source can resume deterministically even when its actual codec is chosen
    # per-file (AMF for supported 8-bit, x265 for 10-bit / AMF fallback).
    $x265Signature = "x265|pools=$Pools|frame-threads=$FrameThreads|" + [string]$script:Profiles[$ProfileName].X265
    if ($EncoderName -eq "x265") { return $x265Signature }
    $amfParts = @("amf-hevc", "quality=$AmfQuality", "rc=$AmfRateControl")
    if ($AmfRateControl -eq "qvbr") { $amfParts += "qvbr_level=$Crf" } else { $amfParts += "qp_i=$AmfQpI"; $amfParts += "qp_p=$AmfQpP" }
    if ($AmfVbaq) { $amfParts += "vbaq=1" }
    if ($AmfPreAnalysis) { $amfParts += "pa=1" }
    $amfSignature = $amfParts -join "|"
    if ($EncoderName -eq "amf-hevc") { return $amfSignature }
    return "auto|$amfSignature|fallback=$x265Signature"
}

