using System.Collections.Concurrent;
using System.Diagnostics;
using System.Text;
using System.Text.Json;

namespace Fbe.Queue.Core;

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

    public List<string> BuildArguments(Batch batch, Segment segment, string jobId, string progressPath, string resultPath, string cancelPath)
    {
        var settings = batch.Settings;
        var args = new List<string>
        {
            "-NoProfile", "-NonInteractive", "-File", ScriptFor(batch.MediaKind)
        };

        if (batch.MediaKind == MediaKind.Image)
        {
            // 图片引擎 -InputPath 是 string[]：一个 Segment 带多个路径
            args.Add("-InputPath");
            args.AddRange(segment.Inputs);
        }
        else
        {
            if (segment.Inputs.Count != 1)
            {
                throw new InvalidOperationException($"{MediaKinds.KindLabel(batch.MediaKind)} Segment 只能带一个输入文件。");
            }
            args.Add("-InputPath");
            args.Add(segment.Inputs[0]);
        }

        if (string.Equals(settings.OutputMode, "source", StringComparison.OrdinalIgnoreCase))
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

    public bool RequestCancel(Segment segment)
    {
        if (!_running.TryGetValue(segment.Id, out var job)) return false;
        job.CancelRequestedUtc ??= DateTime.UtcNow;
        try
        {
            // 引擎在阶段边界检查取消文件，退出码 90
            File.WriteAllText(job.CancelPath, "cancel");
            return true;
        }
        catch
        {
            return false;
        }
    }

    public bool KillTree(Segment segment)
    {
        if (!_running.TryGetValue(segment.Id, out var job)) return false;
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

    public async Task<EngineOutcome> RunAsync(Batch batch, Segment segment, Action<Segment> onProgress, CancellationToken ct)
    {
        var jobId = segment.JobId ?? Guid.NewGuid().ToString("N");
        var jobsDir = _store.JobsDir;
        var progressPath = Path.Combine(jobsDir, jobId + ".progress.jsonl");
        var resultPath = Path.Combine(jobsDir, jobId + ".result.json");
        var cancelPath = Path.Combine(jobsDir, jobId + ".cancel");
        var logPath = Path.Combine(_logDir, $"queue-{jobId}.log");

        var args = BuildArguments(batch, segment, jobId, progressPath, resultPath, cancelPath);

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
        _running[segment.Id] = job;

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

                progressOffset = ReadProgress(progressPath, progressOffset, remainder, segment, onProgress);

                if (job.CancelRequestedUtc is not null &&
                    DateTime.UtcNow - job.CancelRequestedUtc.Value > TimeSpan.FromSeconds(CancelGraceSeconds))
                {
                    LogLine(logPath, $"[queue] 取消宽限 {CancelGraceSeconds}s 超时，终止进程树。");
                    job.Killed = true;
                    jobObject.Terminate(1);
                }

                if (process.HasExited) break;
                try { await Task.Delay(200, ct).ConfigureAwait(false); }
                catch (OperationCanceledException) { /* 下一轮写取消文件 */ }
            }

            await Task.WhenAll(outTask, errTask).ConfigureAwait(false);
            // 收尾再读一次进度，拿到最终 publish 阶段
            ReadProgress(progressPath, progressOffset, remainder, segment, onProgress);

            // 必须在 Dispose 之前取：Dispose 之后 ExitCode 读不到
            exitCode = SafeExitCode(process);
            result = ReadResult(resultPath);
        }
        finally
        {
            _running.TryRemove(segment.Id, out _);
            try { if (!process.HasExited) process.Kill(entireProcessTree: true); } catch { /* 忽略 */ }
            jobObject.Dispose();   // KILL_ON_JOB_CLOSE：残留 ffmpeg 一并终止
            process.Dispose();
        }

        LogLine(logPath, $"[queue] 结束 exit={exitCode} status={result?.Status ?? "(无 result)"}");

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
            LogPath = logPath
        };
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
                return new ResultDto
                {
                    Status = Get("status"),
                    Output = Get("output"),
                    SkipReason = Get("skipReason"),
                    ManifestPath = Get("manifestPath"),
                    ValidationLevel = Get("validationLevel"),
                    RunId = Get("runId")
                };
            }
            catch
            {
                Thread.Sleep(100);
            }
        }
        return null;
    }

    /// <summary>增量读取 progress JSONL，只取最后一行渲染；percent 由引擎保证单调不减。</summary>
    private static long ReadProgress(string path, long offset, StringBuilder remainder, Segment segment, Action<Segment> onProgress)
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
                ApplyProgressLine(line.Trim(), segment);
            }

            onProgress(segment);
            return offset + read;
        }
        catch
        {
            return offset;
        }
    }

    private static void ApplyProgressLine(string line, Segment segment)
    {
        if (line.Length == 0 || line[0] != '{') return;
        try
        {
            using var doc = JsonDocument.Parse(line);
            var root = doc.RootElement;

            if (root.TryGetProperty("stage", out var stage) && stage.ValueKind == JsonValueKind.String)
                segment.Stage = stage.GetString() ?? "";
            if (root.TryGetProperty("percent", out var percent) && percent.ValueKind == JsonValueKind.Number)
                segment.Percent = percent.GetDouble();
            if (root.TryGetProperty("fps", out var fps) && fps.ValueKind == JsonValueKind.Number)
                segment.Fps = fps.GetDouble();
            if (root.TryGetProperty("speed", out var speed) && speed.ValueKind == JsonValueKind.Number)
                segment.Speed = speed.GetDouble();
            if (root.TryGetProperty("etaSeconds", out var eta) && eta.ValueKind == JsonValueKind.Number)
                segment.EtaSeconds = eta.GetDouble();
            if (root.TryGetProperty("encoder", out var encoder) && encoder.ValueKind == JsonValueKind.String)
                segment.Encoder = encoder.GetString();
            if (root.TryGetProperty("sourceBytes", out var sb) && sb.ValueKind == JsonValueKind.Number)
                segment.SourceBytes = sb.GetInt64();
            if (root.TryGetProperty("outputBytes", out var ob) && ob.ValueKind == JsonValueKind.Number)
                segment.OutputBytes = ob.GetInt64();
        }
        catch
        {
            // 进度行损坏只影响显示，不影响任务
        }
    }
}
