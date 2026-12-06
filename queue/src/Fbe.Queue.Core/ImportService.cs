namespace Fbe.Queue.Core;

public sealed class ImportOptions
{
    public bool Recursive { get; init; } = true;

    /// <summary>稳定文件判定：最近写入的文件间隔这么多秒读两次大小/mtime，不一致则拒绝入队。0 = 关闭。</summary>
    public int StableSeconds { get; init; } = 2;

    /// <summary>
    /// 稳定窗口内的采样次数（含第 0 次）。只看两点的判断会被"拷贝中途刚好停顿"骗过，
    /// 默认 3 次：1 s 间隔下能抓住大多数"忽停忽续"的写入。
    /// </summary>
    public int StableSamples { get; init; } = 3;

    /// <summary>
    /// 仍然在变化的文件也收进队列（强制加入）。用在"确认它就是最终文件、只是 mtime 还没落定"的场合；
    /// 收进去的候选会记进 <see cref="ImportResult.UnstableAccepted"/>，和正常候选分开。
    /// </summary>
    public bool ForceUnstable { get; init; }

    /// <summary>输出根：其子树内的文件不再作为源导入（避免把产物当源）。</summary>
    public string? OutputRoot { get; init; }

    /// <summary>已在队列中的路径（Pending/Running），用于去重。</summary>
    public HashSet<string> KnownPaths { get; init; } = new(StringComparer.OrdinalIgnoreCase);
}

/// <summary>
/// 导入服务：只读枚举与分类。
/// 明确不做：Copy / Move / Rename / Delete、硬链接、符号链接；只读 FileInfo 元数据。
/// </summary>
public sealed class ImportService
{
    private static readonly HashSet<string> SkippedDirectoryNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "_logs", "_ffmpeg-reports", "$RECYCLE.BIN", "System Volume Information"
    };

    /// <summary>
    /// 属性读取入口。默认值直接读 <see cref="FileSystemInfo.Attributes"/>；自检可换成抛异常的版本，
    /// 用来验证"一个 entry 读不到属性只拒绝它自己、不终止整次扫描"。
    /// </summary>
    internal Func<FileSystemInfo, FileAttributes> AttributeReader { get; set; } = info => info.Attributes;

    /// <summary>
    /// 扫描并分类。取消时抛 <see cref="OperationCanceledException"/>：
    /// 管道请求可能在扫大目录，界面关闭时必须能打断，不能让关闭序列等一次完整扫描。
    /// </summary>
    public ImportResult Scan(IEnumerable<string> inputs, ImportOptions options, CancellationToken cancellationToken = default)
    {
        var result = new ImportResult();
        var seenInThisScan = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var recent = new List<ImportCandidate>();

        foreach (var raw in inputs)
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (string.IsNullOrWhiteSpace(raw)) continue;

            string full;
            try
            {
                full = MediaKinds.Normalize(raw.Trim().Trim('"'));
            }
            catch (Exception ex)
            {
                result.Rejected.Add(new ImportReject
                {
                    Path = raw,
                    Reason = RejectReason.NotFound,
                    Message = $"路径无效：{ex.Message}"
                });
                continue;
            }

            if (Directory.Exists(full))
            {
                ScanDirectory(full, options, result, seenInThisScan, recent, cancellationToken);
                continue;
            }

            if (File.Exists(full))
            {
                ConsiderFile(full, options, result, seenInThisScan, recent);
                continue;
            }

            result.Rejected.Add(new ImportReject
            {
                Path = full,
                Reason = RejectReason.NotFound,
                Message = "路径不存在"
            });
        }

        // 稳定文件判定（V3.25.1 → V3.25.14）：整批只等待一遍（不是每个文件各睡一次），
        // 但在窗口内多次采样，而不是只看两点。只看两点有一个真实误判：拷贝工具在两次采样之间
        // 刚好停顿（校验块、换盘、系统缓存刷盘）时，大小和 mtime 都没变，文件其实还在写。
        // 现在按 StableSeconds 均分成 StableSamples 次观测，任意一次变化就判不稳定；
        // 确实要收正在写的文件时，ForceUnstable 把它登记为"强制加入"，和正常候选分开记账。
        if (recent.Count > 0 && options.StableSeconds > 0)
        {
            var rounds = Math.Max(2, options.StableSamples);
            var intervalMs = Math.Max(100, options.StableSeconds * 1000 / (rounds - 1));
            var unstable = new List<(ImportCandidate Candidate, string Path, string Message)>();
            var seenUnstable = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

            for (var round = 1; round < rounds && recent.Count > 0; round++)
            {
                cancellationToken.ThrowIfCancellationRequested();
                // 用 WaitOne 而不是 Thread.Sleep：取消能在采样间隔里立刻打断，
                // 否则关闭队列要白等满一个稳定窗口。
                if (cancellationToken.WaitHandle.WaitOne(intervalMs)) cancellationToken.ThrowIfCancellationRequested();
                for (var i = recent.Count - 1; i >= 0; i--)
                {
                    var candidate = recent[i];
                    if (seenUnstable.Contains(candidate.Path)) { recent.RemoveAt(i); continue; }

                    FileInfo? again = null;
                    try { again = new FileInfo(candidate.Path); again.Refresh(); }
                    catch { again = null; }

                    if (again is null || !again.Exists)
                    {
                        unstable.Add((candidate, candidate.Path, "等待稳定期间文件消失"));
                        seenUnstable.Add(candidate.Path);
                        recent.RemoveAt(i);
                        continue;
                    }
                    if (again.Length != candidate.Length || again.LastWriteTimeUtc != candidate.LastWriteUtc)
                    {
                        unstable.Add((candidate, candidate.Path,
                            $"第 {round + 1} 次采样仍在变化（{candidate.Length} → {again.Length} 字节），稍后再加入"));
                        seenUnstable.Add(candidate.Path);
                        recent.RemoveAt(i);
                    }
                }
            }

            foreach (var item in unstable)
            {
                if (options.ForceUnstable)
                {
                    // 候选本来就在 Candidates 里：只是不再剔除，另外记一笔让人知道它是"强制收的"。
                    result.UnstableAccepted.Add(item.Candidate);
                    continue;
                }
                result.Candidates.Remove(item.Candidate);
                result.Rejected.Add(new ImportReject
                {
                    Path = item.Path,
                    Kind = item.Candidate.Kind,
                    Reason = RejectReason.Unstable,
                    Message = item.Message
                });
            }
        }

        foreach (var candidate in result.Candidates)
        {
            result.KindCounts[candidate.Kind] = result.CountOf(candidate.Kind) + 1;
        }

        return result;
    }

    private void ScanDirectory(string root, ImportOptions options, ImportResult result, HashSet<string> seen,
        List<ImportCandidate> recent, CancellationToken cancellationToken)
    {
        var stack = new Stack<string>();
        stack.Push(root);

        while (stack.Count > 0)
        {
            cancellationToken.ThrowIfCancellationRequested();
            var dir = stack.Pop();

            string[] entries;
            try
            {
                // 必须是急切求值：EnumerateFileSystemEntries 是惰性的，目录读取发生在 MoveNext，
                // 也就是下面的 foreach 里——放在 try 外，一个拒绝访问的子目录会让整个 Add 抛出。
                entries = Directory.GetFileSystemEntries(dir);
            }
            catch (Exception ex)
            {
                result.Rejected.Add(new ImportReject
                {
                    Path = dir,
                    Reason = RejectReason.NotFound,
                    Message = $"目录无法读取：{ex.Message}"
                });
                continue;
            }

            foreach (var entry in entries)
            {
                cancellationToken.ThrowIfCancellationRequested();
                FileSystemInfo info;
                try
                {
                    info = Directory.Exists(entry) ? new DirectoryInfo(entry) : new FileInfo(entry);
                }
                catch
                {
                    continue;
                }

                FileAttributes attrs;
                try
                {
                    // Attributes 本身会做文件系统访问：entry 枚举之后被删、ACL 变化、网络目录掉线都会在这里抛。
                    // 一个 entry 读不到属性只能拒绝它自己，不能终止整次扫描。
                    attrs = AttributeReader(info);
                }
                catch (Exception ex)
                {
                    result.Rejected.Add(new ImportReject
                    {
                        Path = entry,
                        Reason = RejectReason.NotFound,
                        Message = $"无法读取属性：{ex.Message}"
                    });
                    continue;
                }

                if (attrs.HasFlag(FileAttributes.ReparsePoint)) continue;      // 不跟随 junction / 符号链接
                if (attrs.HasFlag(FileAttributes.Hidden) || attrs.HasFlag(FileAttributes.System)) continue;

                if (info is DirectoryInfo sub)
                {
                    var name = sub.Name;
                    if (name.StartsWith('.')) continue;
                    if (SkippedDirectoryNames.Contains(name)) continue;
                    if (options.OutputRoot is not null && MediaKinds.IsUnder(sub.FullName, options.OutputRoot)) continue;
                    if (options.Recursive) stack.Push(sub.FullName);
                    continue;
                }

                if (options.OutputRoot is not null && MediaKinds.IsUnder(info.FullName, options.OutputRoot))
                {
                    result.Rejected.Add(new ImportReject
                    {
                        Path = info.FullName,
                        Reason = RejectReason.InOutputRoot,
                        Message = "位于输出根目录内，不作为源导入"
                    });
                    continue;
                }

                ConsiderFile(info.FullName, options, result, seen, recent);
            }
        }
    }

    private void ConsiderFile(string fullPath, ImportOptions options, ImportResult result, HashSet<string> seen,
        List<ImportCandidate> recent)
    {
        if (MediaKinds.IsToolOutput(fullPath))
        {
            result.Rejected.Add(new ImportReject
            {
                Path = fullPath,
                Reason = RejectReason.ToolOutput,
                Message = "本工具产物或 sidecar，不作为源导入"
            });
            return;
        }

        var kind = MediaKinds.Classify(fullPath);
        if (kind == MediaKind.None)
        {
            result.Rejected.Add(new ImportReject
            {
                Path = fullPath,
                Reason = RejectReason.Unsupported,
                Message = $"不支持的类型：{Path.GetExtension(fullPath)}"
            });
            return;
        }

        if (options.KnownPaths.Contains(fullPath) || !seen.Add(fullPath))
        {
            result.Rejected.Add(new ImportReject
            {
                Path = fullPath,
                Kind = kind,
                Reason = RejectReason.Duplicate,
                Message = "已在队列中（Pending/Running）"
            });
            return;
        }

        FileInfo info;
        try
        {
            info = new FileInfo(fullPath);
            if (!info.Exists) throw new FileNotFoundException(fullPath);
        }
        catch (Exception ex)
        {
            result.Rejected.Add(new ImportReject
            {
                Path = fullPath,
                Kind = kind,
                Reason = RejectReason.NotFound,
                Message = $"无法读取：{ex.Message}"
            });
            return;
        }

        // 刚写入的文件（下载/拷贝中）先记账，扫描结束后整批统一等待并复核一次（见 Scan）。
        var candidate = new ImportCandidate
        {
            Path = fullPath,
            Kind = kind,
            Length = info.Length,
            LastWriteUtc = info.LastWriteTimeUtc
        };
        result.Candidates.Add(candidate);
        if (options.StableSeconds > 0 && info.LastWriteTimeUtc > DateTime.UtcNow.AddSeconds(-120))
        {
            recent.Add(candidate);
        }
    }
}
