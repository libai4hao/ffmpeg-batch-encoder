namespace Fbe.Queue.Core;

public sealed class ImportOptions
{
    public bool Recursive { get; init; } = true;

    /// <summary>稳定文件判定：最近写入的文件间隔这么多秒读两次大小/mtime，不一致则拒绝入队。0 = 关闭。</summary>
    public int StableSeconds { get; init; } = 2;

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

    public ImportResult Scan(IEnumerable<string> inputs, ImportOptions options)
    {
        var result = new ImportResult();
        var seenInThisScan = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var recent = new List<ImportCandidate>();

        foreach (var raw in inputs)
        {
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
                ScanDirectory(full, options, result, seenInThisScan, recent);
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

        // 稳定文件判定（V3.25.1）：原来是每个"刚写入"的文件各睡 StableSeconds —— 刚拷完一个目录
        // 20 个文件就是 40 秒无响应，TUI 主线程和管道线程全被拖住。现在整批只等一次，
        // 然后统一复核可疑文件；仍然是"两次观测不一致就拒绝"，语义不变。
        if (recent.Count > 0 && options.StableSeconds > 0)
        {
            Thread.Sleep(options.StableSeconds * 1000);
            foreach (var candidate in recent)
            {
                FileInfo? again = null;
                try { again = new FileInfo(candidate.Path); again.Refresh(); }
                catch { again = null; }
                if (again is null || !again.Exists)
                {
                    result.Candidates.Remove(candidate);
                    result.Rejected.Add(new ImportReject
                    {
                        Path = candidate.Path,
                        Kind = candidate.Kind,
                        Reason = RejectReason.NotFound,
                        Message = "等待稳定期间文件消失"
                    });
                    continue;
                }
                if (again.Length != candidate.Length || again.LastWriteTimeUtc != candidate.LastWriteUtc)
                {
                    result.Candidates.Remove(candidate);
                    result.Rejected.Add(new ImportReject
                    {
                        Path = candidate.Path,
                        Kind = candidate.Kind,
                        Reason = RejectReason.Unstable,
                        Message = "文件仍在写入（大小或修改时间变化），稍后再加入"
                    });
                }
            }
        }

        foreach (var candidate in result.Candidates)
        {
            result.KindCounts[candidate.Kind] = result.CountOf(candidate.Kind) + 1;
        }

        return result;
    }

    private void ScanDirectory(string root, ImportOptions options, ImportResult result, HashSet<string> seen,
        List<ImportCandidate> recent)
    {
        var stack = new Stack<string>();
        stack.Push(root);

        while (stack.Count > 0)
        {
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
                FileSystemInfo info;
                try
                {
                    info = Directory.Exists(entry) ? new DirectoryInfo(entry) : new FileInfo(entry);
                }
                catch
                {
                    continue;
                }

                var attrs = info.Attributes;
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
