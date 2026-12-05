using System.Collections.Concurrent;
using System.Diagnostics;
using System.Text;
using System.Text.Json;

namespace Fbe.Queue.Core;

public sealed class EngineFileResult
{
    public string Path { get; init; } = "";
    public string Status { get; init; } = "";
    public string? Output { get; init; }
    public string? SkipReason { get; init; }
    public string? ValidationLevel { get; init; }
}

/// <summary>
/// 一次引擎进程调用。V3.24 之前恒为 1 个 Segment；V3.25.0 起视频/音频可按 BatchSettings.ChunkSize
/// 把多个连续 Pending 段合成一次调用（引擎 -InputListPath），所有段共享 jobId 与三个队列文件路径。
/// </summary>
public sealed class RunGroup
{
    public string Id { get; init; } = Guid.NewGuid().ToString("N");
    public required IReadOnlyList<Segment> Segments { get; init; }
    public string JobId { get; set; } = "";
    public string ProgressPath { get; set; } = "";
    public string ResultPath { get; set; } = "";
    public string CancelPath { get; set; } = "";
}

public sealed class EngineOutcome
{
    public int ExitCode { get; init; }
    public string? Status { get; init; }
    public string? Output { get; init; }
    public string? SkipReason { get; init; }
    public string? ManifestPath { get; init; }
    public string? ValidationLevel { get; init; }
    public string? RunId { get; init; }
    public bool ResultMissing { get; init; }
    public bool Killed { get; init; }
    public string? LogPath { get; init; }

    /// <summary>result.json 缺失时引擎自己喊的最后一句（从队列日志尾部提取），用来代替"result.json 缺失"这种空话。</summary>
    public string? ErrorTail { get; init; }

    /// <summary>引擎 result.json 的 files[]（V3.25.0）：每个输入文件一行结果。单文件运行也可能带。</summary>
    public IReadOnlyList<EngineFileResult> Files { get; init; } = Array.Empty<EngineFileResult>();
}

/// <summary>
/// 引擎适配器：pwsh -NoProfile -File &lt;引擎&gt; + 队列四参数
/// （-QueueJobId / -QueueProgressPath / -QueueResultPath / -CancelFilePath）+ -ExitWithCode。
/// 只读源文件；不解析本地化控制台文本作为主接口，进度与结果都走 JSON。
/// </summary>
public sealed class EngineRunner
{
    private readonly QueueStore _store;
    private readonly string _repoRoot;
    private readonly string _logDir;
    private readonly string _pwsh;

    private readonly ConcurrentDictionary<string, RunningJob> _running = new();

    /// <summary>写取消文件后等待引擎在阶段边界退出的宽限秒数，超时则终止进程树。</summary>
    public int CancelGraceSeconds { get; set; } = 30;

    public EngineRunner(QueueStore store, string repoRoot, string logDir, string? pwshPath = null)
    {
        _store = store;
        _repoRoot = Path.GetFullPath(repoRoot);
        _logDir = Path.GetFullPath(logDir);
        Directory.CreateDirectory(_logDir);
        _pwsh = ResolvePwsh(pwshPath);
    }

    public string PwshPath => _pwsh;
    public string RepoRoot => _repoRoot;
    public string LogDir => _logDir;

    private static string ResolvePwsh(string? explicitPath)
    {
        if (!string.IsNullOrWhiteSpace(explicitPath) && File.Exists(explicitPath)) return explicitPath;

        var pathEnv = Environment.GetEnvironmentVariable("PATH") ?? "";
        foreach (var dir in pathEnv.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
        {
            var candidate = Path.Combine(dir.Trim(), OperatingSystem.IsWindows() ? "pwsh.exe" : "pwsh");
            if (File.Exists(candidate)) return candidate;
        }

        throw new InvalidOperationException("找不到 pwsh（PowerShell 7）。引擎脚本要求 PowerShell 7。");
    }

    public string ScriptFor(MediaKind kind) => kind switch
    {
        MediaKind.Video => Path.Combine(_repoRoot, "Compress-Video.ps1"),
        MediaKind.Image => Path.Combine(_repoRoot, "Compress-Image.ps1"),
        MediaKind.Audio => Path.Combine(_repoRoot, "Compress-Audio.ps1"),
        _ => throw new InvalidOperationException("未知的媒体类型")
    };

    public List<string> BuildArguments(Batch batch, RunGroup group, string jobId, string progressPath, string resultPath, string cancelPath)
    {
        var settings = batch.Settings;
        var args = new List<string>
        {
            "-NoProfile", "-NonInteractive", "-File", ScriptFor(batch.MediaKind)
        };

        var inputs = group.Segments.SelectMany(s => s.Inputs).ToList();
        var sourceMode = string.Equals(settings.OutputMode, "source", StringComparison.OrdinalIgnoreCase);
        // external 模式且已固定镜像根时，单个文件也走 -InputListPath：-InputPath 的镜像根是
        // "该文件的父目录"，于是 sub\b.mp4 单独跑会落 out\b.hevc.mp4、和别的文件同组却落
        // out\sub\b.hevc.mp4——同一批的产物路径又跟分组绑上了。统一走列表 + 显式根才真正解耦。
        var useInputList = inputs.Count > 1 || (!sourceMode && !string.IsNullOrWhiteSpace(settings.MirrorRoot));

        if (useInputList)
        {
            // 一次跑多个文件（视频/音频的 -ChunkSize>1，图片把一个 Segment 的全部文件），
            // 或 external 模式固定镜像根后的单文件。
            // 列表文件放在队列自己的 jobs 目录，不写源目录（源目录只读是硬规则）；
            // 引擎按行读取，绝对路径一行一个。
            var listPath = Path.Combine(_store.JobsDir, jobId + ".inputlist.txt");
            File.WriteAllText(listPath, string.Join(Environment.NewLine, inputs) + Environment.NewLine, new UTF8Encoding(false));
            args.Add("-InputListPath");
            args.Add(listPath);
        }
        else
        {
            if (inputs.Count != 1)
            {
                throw new InvalidOperationException($"{MediaKinds.KindLabel(batch.MediaKind)} 分组里没有输入文件。");
            }
            args.Add("-InputPath");
            args.Add(inputs[0]);
        }

        if (sourceMode)
        {
            args.Add("-OutputMode");
            args.Add("source");
        }
        else
        {
            if (string.IsNullOrWhiteSpace(settings.OutputRoot))
            {
                throw new InvalidOperationException("external 输出模式必须先设置输出根目录（OutputRoot）。");
            }
            args.Add("-OutputPath");
            args.Add(settings.OutputRoot);
            if (useInputList && !string.IsNullOrWhiteSpace(settings.MirrorRoot))
            {
                // 镜像根在建批时固定：分块怎么分都不会改变某个文件的产物路径。
                // 只在列表模式下传（引擎对 -InputPath + -MirrorRoot 会直接报错拒绝）。
                args.Add("-MirrorRoot");
                args.Add(settings.MirrorRoot);
            }
        }

        switch (batch.MediaKind)
        {
            case MediaKind.Video:
                args.Add("-Profile");
                args.Add(settings.VideoProfile);
                args.Add("-MinGainPercent");
                args.Add(settings.VideoMinGainPercent.ToString());
                args.Add("-NoProgress");
                break;

            case MediaKind.Image:
                args.Add("-Profile");
                args.Add(settings.ImageProfile);
                args.Add("-TargetFormat");
                args.Add(settings.ImageTargetFormat);
                if (settings.ImageQuality > 0)
                {
                    args.Add("-Quality");
                    args.Add(settings.ImageQuality.ToString());
                }
                if (string.Equals(settings.ImageTargetFormat, "JPEG", StringComparison.OrdinalIgnoreCase))
                {
                    // 透明图转 JPEG 必须给底色，否则引擎启动即报错（docs/CLI-AND-TUI-USAGE.md §3.4）
                    args.Add("-AlphaBackground");
                    args.Add("255 255 255");
                }
                args.Add("-MaxWorkers");
                args.Add("1"); // 队列强制单 Worker
                if (!string.IsNullOrWhiteSpace(settings.VipsPath))
                {
                    args.Add("-VipsPath");
                    args.Add(settings.VipsPath);
                }
                break;

            case MediaKind.Audio:
                args.Add("-Preset");
                args.Add(settings.AudioPreset);
                args.Add("-AudioMinGainPercent");
                args.Add(settings.AudioMinGainPercent.ToString(System.Globalization.CultureInfo.InvariantCulture));
                break;
        }

        args.Add("-ExitWithCode");
        args.Add("-QueueJobId");
        args.Add(jobId);
        args.Add("-QueueProgressPath");
        args.Add(progressPath);
        args.Add("-QueueResultPath");
        args.Add(resultPath);
        args.Add("-CancelFilePath");
        args.Add(cancelPath);

        return args;
    }

    private sealed class RunningJob
    {
        public required Process Process { get; init; }
        public required JobObject Job { get; init; }
        public required string CancelPath { get; init; }
        public DateTime? CancelRequestedUtc { get; set; }
        public bool Killed { get; set; }
    }

    public bool RequestCancel(RunGroup group)
    {
        if (!_running.TryGetValue(group.Id, out var job)) return false;
        job.CancelRequestedUtc ??= DateTime.UtcNow;
        try
        {
            // 引擎在文件边界检查取消文件，退出码 90
            File.WriteAllText(job.CancelPath, "cancel");
            return true;
        }
        catch
        {
            return false;
        }
    }

    public bool KillTree(RunGroup group)
    {
        if (!_running.TryGetValue(group.Id, out var job)) return false;
        job.Killed = true;
        try
        {
            job.Job.Terminate(1);
            return true;
        }
        catch
        {
            return false;
        }
    }

    public async Task<EngineOutcome> RunAsync(Batch batch, RunGroup group, Action<Segment> onProgress, CancellationToken ct)
    {
        var jobId = string.IsNullOrWhiteSpace(group.JobId) ? Guid.NewGuid().ToString("N") : group.JobId;
        var jobsDir = _store.JobsDir;
        var progressPath = string.IsNullOrWhiteSpace(group.ProgressPath) ? Path.Combine(jobsDir, jobId + ".progress.jsonl") : group.ProgressPath;
        var resultPath = string.IsNullOrWhiteSpace(group.ResultPath) ? Path.Combine(jobsDir, jobId + ".result.json") : group.ResultPath;
        var cancelPath = string.IsNullOrWhiteSpace(group.CancelPath) ? Path.Combine(jobsDir, jobId + ".cancel") : group.CancelPath;
        var logPath = Path.Combine(_logDir, $"queue-{jobId}.log");

        group.JobId = jobId;
        group.ProgressPath = progressPath;
        group.ResultPath = resultPath;
        group.CancelPath = cancelPath;

        var args = BuildArguments(batch, group, jobId, progressPath, resultPath, cancelPath);

        var psi = new ProcessStartInfo
        {
            FileName = _pwsh,
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            CreateNoWindow = true,
            WorkingDirectory = _repoRoot,
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8
        };
        foreach (var arg in args) psi.ArgumentList.Add(arg);

        var process = new Process { StartInfo = psi };
        var jobObject = new JobObject();

        if (!process.Start())
        {
            jobObject.Dispose();
            return new EngineOutcome { ExitCode = -1, Status = "failed", ResultMissing = true, LogPath = logPath };
        }

        var job = new RunningJob { Process = process, Job = jobObject, CancelPath = cancelPath };
        _running[group.Id] = job;

        // 取消可能在进程启动前就已写入取消文件（QueueService 直接写文件）：
        // 这里补记取消时间，宽限超时后仍能终止进程树。
        if (File.Exists(cancelPath)) job.CancelRequestedUtc = DateTime.UtcNow;

        if (!jobObject.Assign(process.Handle))
        {
            // 嵌套作业不可用时降级：仍可取消，但强杀只能杀直接子进程
            LogLine(logPath, "[queue] 警告：AssignProcessToJobObject 失败，进程树保护降级。");
        }

        LogLine(logPath, $"[queue] 启动 {batch.MediaKind} job={jobId}");
        LogLine(logPath, "[queue] 参数：" + string.Join(" ", args.Select(Quote)));

        var outTask = DrainAsync(process.StandardOutput, logPath);
        var errTask = DrainAsync(process.StandardError, logPath);

        long progressOffset = 0;
        var remainder = new StringBuilder();
        int exitCode;
        ResultDto? result;

        try
        {
            while (true)
            {
                if (ct.IsCancellationRequested && job.CancelRequestedUtc is null)
                {
                    job.CancelRequestedUtc = DateTime.UtcNow;
                    try { File.WriteAllText(cancelPath, "cancel"); } catch { /* 忽略 */ }
                }

                progressOffset = ReadProgress(progressPath, progressOffset, remainder, group, onProgress);

                if (job.CancelRequestedUtc is not null &&
                    DateTime.UtcNow - job.CancelRequestedUtc.Value > TimeSpan.FromSeconds(CancelGraceSeconds))
                {
                    LogLine(logPath, $"[queue] 取消宽限 {CancelGraceSeconds}s 超时，终止进程树。");
                    job.Killed = true;
                    jobObject.Terminate(1);
                }

                if (process.HasExited) break;
                // 取消后 ct 已废弃，Task.Delay(200, ct) 会立刻抛异常，循环退化成"读进度文件 +
                // 查进程"的满负荷空转（最长 CancelGraceSeconds 秒）。给退避用一个永远不取消的 token。
                try
                {
                    var waitToken = ct.IsCancellationRequested ? CancellationToken.None : ct;
                    await Task.Delay(200, waitToken).ConfigureAwait(false);
                }
                catch (OperationCanceledException) { /* 下一轮写取消文件 */ }
            }

            await Task.WhenAll(outTask, errTask).ConfigureAwait(false);
            // 收尾再读一次进度，拿到最终 publish 阶段
            ReadProgress(progressPath, progressOffset, remainder, group, onProgress);

            // 必须在 Dispose 之前取：Dispose 之后 ExitCode 读不到
            exitCode = SafeExitCode(process);
            result = ReadResult(resultPath);
        }
        finally
        {
            _running.TryRemove(group.Id, out _);
            try { if (!process.HasExited) process.Kill(entireProcessTree: true); } catch { /* 忽略 */ }
            jobObject.Dispose();   // KILL_ON_JOB_CLOSE：残留 ffmpeg 一并终止
            process.Dispose();
        }

        LogLine(logPath, $"[queue] 结束 exit={exitCode} status={result?.Status ?? "(无 result)"} files={result?.Files.Count ?? 0}");

        return new EngineOutcome
        {
            ExitCode = exitCode,
            Status = result?.Status,
            Output = result?.Output,
            SkipReason = result?.SkipReason,
            ManifestPath = result?.ManifestPath,
            ValidationLevel = result?.ValidationLevel,
            RunId = result?.RunId,
            ResultMissing = result is null,
            Killed = job.Killed,
            LogPath = logPath,
            ErrorTail = result is null ? ReadErrorTail(logPath) : null,
            Files = result is null ? Array.Empty<EngineFileResult>() : result.Files
        };
    }

    /// <summary>
    /// 引擎没写 result.json 时，日志尾部通常已经有真实原因（权限、参数、脚本异常）。
    /// 取最后一条不是 [queue] 自己的行，去掉 ANSI，截断到 300 字符。
    /// </summary>
    public static string? ReadErrorTail(string logPath)
    {
        try
        {
            if (!File.Exists(logPath)) return null;
            var lines = File.ReadLines(logPath).TakeLast(40).ToArray();
            for (var i = lines.Length - 1; i >= 0; i--)
            {
                var text = StripAnsi(lines[i]).Trim();
                if (text.Length == 0) continue;
                if (text.StartsWith("[queue]", StringComparison.Ordinal)) continue;
                return text.Length <= 300 ? text : text.Substring(0, 300) + "…";
            }
            return null;
        }
        catch
        {
            return null;
        }
    }

    private static string StripAnsi(string text)
    {
        if (text.IndexOf('\u001b') < 0) return text;
        return System.Text.RegularExpressions.Regex.Replace(text, "\u001b\\[[0-9;]*m", "");
    }

    private static int SafeExitCode(Process process)
    {
        try { return process.ExitCode; }
        catch { return -1; }
    }

    private static string Quote(string arg) => arg.Contains(' ') ? "\"" + arg + "\"" : arg;

    private static async Task DrainAsync(StreamReader reader, string logPath)
    {
        try
        {
            string? line;
            while ((line = await reader.ReadLineAsync().ConfigureAwait(false)) is not null)
            {
                LogLine(logPath, line);
            }
        }
        catch
        {
            // 日志写失败不影响任务结果
        }
    }

    private static void LogLine(string logPath, string line)
    {
        try
        {
            File.AppendAllText(logPath, line + Environment.NewLine, new UTF8Encoding(false));
        }
        catch
        {
            // 忽略
        }
    }

    private sealed class ResultDto
    {
        public string? Status { get; init; }
        public string? Output { get; init; }
        public string? SkipReason { get; init; }
        public string? ManifestPath { get; init; }
        public string? ValidationLevel { get; init; }
        public string? RunId { get; init; }
        public List<EngineFileResult> Files { get; init; } = new();
    }

    private static ResultDto? ReadResult(string path)
    {
        for (var attempt = 0; attempt < 5; attempt++)
        {
            try
            {
                if (!File.Exists(path)) return null;
                var json = File.ReadAllText(path, Encoding.UTF8);
                if (string.IsNullOrWhiteSpace(json)) { Thread.Sleep(100); continue; }
                using var doc = JsonDocument.Parse(json);
                var root = doc.RootElement;
                string? Get(string name) => root.TryGetProperty(name, out var v) && v.ValueKind != JsonValueKind.Null
                    ? v.GetString()
                    : null;

                var files = new List<EngineFileResult>();
                if (root.TryGetProperty("files", out var filesElement) && filesElement.ValueKind == JsonValueKind.Array)
                {
                    foreach (var item in filesElement.EnumerateArray())
                    {
                        if (item.ValueKind != JsonValueKind.Object) continue;
                        string? Item(string name) => item.TryGetProperty(name, out var v) && v.ValueKind != JsonValueKind.Null
                            ? v.GetString()
                            : null;
                        files.Add(new EngineFileResult
                        {
                            Path = Item("path") ?? "",
                            Status = Item("status") ?? "",
                            Output = Item("output"),
                            SkipReason = Item("skipReason"),
                            ValidationLevel = Item("validationLevel")
                        });
                    }
                }

                return new ResultDto
                {
                    Status = Get("status"),
                    Output = Get("output"),
                    SkipReason = Get("skipReason"),
                    ManifestPath = Get("manifestPath"),
                    ValidationLevel = Get("validationLevel"),
                    RunId = Get("runId"),
                    Files = files
                };
            }
            catch
            {
                Thread.Sleep(100);
            }
        }
        return null;
    }

    /// <summary>增量读取 progress JSONL，只取最后一行渲染；percent 由引擎保证单调不减。分组内各段共享同一进度。</summary>
    private static long ReadProgress(string path, long offset, StringBuilder remainder, RunGroup group, Action<Segment> onProgress)
    {
        if (!File.Exists(path)) return offset;

        try
        {
            using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            if (stream.Length <= offset) return offset;
            stream.Seek(offset, SeekOrigin.Begin);

            var buffer = new byte[stream.Length - offset];
            var read = stream.Read(buffer, 0, buffer.Length);
            if (read <= 0) return offset;

            var text = Encoding.UTF8.GetString(buffer, 0, read);
            var combined = remainder + text;
            remainder.Clear();

            var lastNewline = combined.LastIndexOf('\n');
            if (lastNewline < 0)
            {
                remainder.Append(combined);
                return offset + read;
            }

            var complete = combined[..lastNewline];
            remainder.Append(combined[(lastNewline + 1)..]);

            foreach (var line in complete.Split('\n', StringSplitOptions.RemoveEmptyEntries))
            {
                ApplyProgressLine(line.Trim(), group);
            }

            foreach (var segment in group.Segments) onProgress(segment);
            return offset + read;
        }
        catch
        {
            return offset;
        }
    }

    private static void ApplyProgressLine(string line, RunGroup group)
    {
        if (line.Length == 0 || line[0] != '{') return;
        try
        {
            using var doc = JsonDocument.Parse(line);
            var root = doc.RootElement;

            string? stage = null;
            double? percent = null, fps = null, speed = null, eta = null;
            string? encoder = null;
            long? sourceBytes = null, outputBytes = null;

            if (root.TryGetProperty("stage", out var stageEl) && stageEl.ValueKind == JsonValueKind.String)
                stage = stageEl.GetString();
            if (root.TryGetProperty("percent", out var percentEl) && percentEl.ValueKind == JsonValueKind.Number)
                percent = percentEl.GetDouble();
            if (root.TryGetProperty("fps", out var fpsEl) && fpsEl.ValueKind == JsonValueKind.Number)
                fps = fpsEl.GetDouble();
            if (root.TryGetProperty("speed", out var speedEl) && speedEl.ValueKind == JsonValueKind.Number)
                speed = speedEl.GetDouble();
            if (root.TryGetProperty("etaSeconds", out var etaEl) && etaEl.ValueKind == JsonValueKind.Number)
                eta = etaEl.GetDouble();
            if (root.TryGetProperty("encoder", out var encoderEl) && encoderEl.ValueKind == JsonValueKind.String)
                encoder = encoderEl.GetString();
            if (root.TryGetProperty("sourceBytes", out var sb) && sb.ValueKind == JsonValueKind.Number)
                sourceBytes = sb.GetInt64();
            if (root.TryGetProperty("outputBytes", out var ob) && ob.ValueKind == JsonValueKind.Number)
                outputBytes = ob.GetInt64();

            foreach (var segment in group.Segments)
            {
                if (stage is not null) segment.Stage = stage;
                if (percent.HasValue) segment.Percent = percent.Value;
                if (fps.HasValue) segment.Fps = fps.Value;
                if (speed.HasValue) segment.Speed = speed.Value;
                if (eta.HasValue) segment.EtaSeconds = eta.Value;
                if (encoder is not null) segment.Encoder = encoder;
                if (sourceBytes.HasValue) segment.SourceBytes = sourceBytes.Value;
                if (outputBytes.HasValue) segment.OutputBytes = outputBytes.Value;
            }
        }
        catch
        {
            // 进度行损坏只影响显示，不影响任务
        }
    }
}
