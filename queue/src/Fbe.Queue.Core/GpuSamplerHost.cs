using System.Diagnostics;
using System.Text;
using System.Text.Json;

namespace Fbe.Queue.Core;

/// <summary>
/// 旁路 GPU 采样的开关（V3.29.115）。只活在这一次运行里：不进队列快照、不进清单、
/// 不影响 <c>encoderParamHash</c>——它不参与任何编码决策，只往磁盘写一份时间线。
/// </summary>
public sealed record GpuSamplerOptions(bool Enabled, string? OutputDirectory)
{
    public static readonly GpuSamplerOptions Disabled = new(false, null);

    public static GpuSamplerOptions EnabledWith(string? outputDirectory) => new(true, outputDirectory);

    public string Describe()
    {
        if (!Enabled) return "关闭";
        return string.IsNullOrWhiteSpace(OutputDirectory)
            ? "开（CSV 落在日志目录的 gpu-samples/ 下）"
            : $"开（CSV 落在 {OutputDirectory}）";
    }
}

/// <summary>
/// 一次采样跑完后的成绩单（V3.29.116）。字段直接取自采样器的 summary JSON，
/// 缺失一律留 null——这台机器的驱动可能只报 video 不报 videoencode，也可能没有温度探针。
/// </summary>
public sealed record GpuSamplerReport(
    int SampleCount,
    double DurationSeconds,
    double? PeakEncodePercent,
    double? PeakVideoPercent,
    double? Peak3dPercent,
    double? PeakMemoryMb,
    double? MaxTempC,
    string? StopReason,
    string? CsvPath,
    string? SummaryPath)
{
    /// <summary>给 TUI/日志用的一句话；一个数都没有时返回 null（调用方就不显示）。</summary>
    public string? Describe()
    {
        var parts = new List<string> { $"{SampleCount} 拍" };
        // V3.29.118：编码引擎与通用 video 引擎分开报。AMD 只报 video（编解码合并），
        // 把 19.7% 写成"编码峰值"会把解码负载也算到编码头上；两个都有且不同就各写各的。
        if (PeakEncodePercent is { } encode && PeakVideoPercent is { } video
            && Math.Abs(encode - video) > 0.05)
        {
            parts.Add($"编码 {encode:0.#}%");
            parts.Add($"视频 {video:0.#}%");
        }
        else if ((PeakEncodePercent ?? PeakVideoPercent) is { } peak)
        {
            parts.Add($"GPU 峰值 {peak:0.#}%");
        }
        if (PeakMemoryMb is not null) parts.Add($"显存 {PeakMemoryMb.Value / 1024:0.0} GB");
        if (MaxTempC is not null) parts.Add($"{MaxTempC.Value:0.#}℃");
        return parts.Count <= 1 ? null : string.Join(" · ", parts);
    }
}

/// <summary>
/// GPU 采样器的宿主（V3.29.115）：按开关起一个 <c>pwsh -File Measure-Gpu-Counters.ps1</c>，
/// 让它跟随**本进程**（队列自己）——队列退出它就停，不靠猜时长。
///
/// 三条红线：
/// 1. 采样是旁路。起不来、脚本不在、这台机器没有性能计数器、写盘失败，都只记一句原因然后返回，
///    绝不能把编码拖下水（所有失败都收敛成 <see cref="State"/> 里的一个状态值）。
/// 2. 只起一个。同一时刻最多一个采样器进程；换批次才换输出目录。
/// 3. 一定收得走。停止时先写哨兵文件求它自己收尾（V3.29.116），才拿得到 summary；超时才 Kill 兜底。
/// </summary>
public sealed class GpuSamplerHost : IDisposable
{
    /// <summary>硬上限：跟随队列进程，这个值只是"跟丢了也别跑到天荒地老"的兜底（12 小时）。</summary>
    private const int DurationCapSeconds = 12 * 60 * 60;

    // V3.29.130：2 → 5 秒。一次通配计数器查询本身约 2 秒（\GPU Engine(*)\Utilization Percentage
    // 枚举约 700 个实例），间隔 2 秒时每拍查询完 remaining ≤ 0，实际是"打完立刻再打"的满速轮询，
    // 旁路采样自己成了持续负载。5 秒一拍把采样占空降到约 40%，时间线精度对"整批 GPU 怎么被用"仍足够。
    private const int IntervalSeconds = 5;
    private const int GraceSeconds = 3;

    /// <summary>
    /// 优雅停止的最长等待。一拍 ≈ 间隔 5 秒 + 一次计数器查询 2~4 秒；采样器休眠按 250 ms 分片检查哨兵，
    /// 停止延迟主要剩当前这一次查询的尾巴（约 2~4 秒），12 秒留足了余量。
    /// </summary>
    private const int StopWaitSeconds = 12;

    /// <summary>优雅停止的哨兵文件名（采样器每拍开头看它在不在）。</summary>
    private const string StopFileName = "sampler.stop";

    private readonly object _gate = new();
    private readonly object _sinkGate = new();
    private readonly Action<string>? _log;

    private Process? _process;
    private StreamWriter? _sink;
    private string _state = "disabled";
    private string? _detail;
    private string? _outputDirectory;
    /// <summary>当前采样会话的标签（V3.29.118）：写进 summary，读回时必须对得上。</summary>
    private string? _sessionId;

    public GpuSamplerHost(Action<string>? log = null)
    {
        _log = log;
    }

    public GpuSamplerOptions Options { get; set; } = GpuSamplerOptions.Disabled;

    /// <summary>disabled / running / stopped / script-missing / unsupported-platform / start-failed。</summary>
    public string State
    {
        get { lock (_gate) return _state; }
    }

    public string? Detail
    {
        get { lock (_gate) return _detail; }
    }

    public string? OutputDirectory
    {
        get { lock (_gate) return _outputDirectory; }
    }

    public bool IsRunning
    {
        get
        {
            lock (_gate) return _process is { HasExited: false };
        }
    }

    /// <summary>
    /// 确认采样器在跑。已开则什么都不做（返回 true）；没开则按当前 <see cref="Options"/> 起一个。
    /// 返回 false = 没跑起来，原因看 <see cref="State"/> / <see cref="Detail"/>——调用方据此只记日志，不改变批次状态。
    /// </summary>
    public bool EnsureStarted(string repoRoot, string pwshPath, string logDir, string outputDirectory)
    {
        // 日志回调放在锁外：它是 UI 的消息口，回调里再碰队列就会自己锁自己。
        string? message;
        bool started;
        lock (_gate) started = EnsureStartedLocked(repoRoot, pwshPath, logDir, outputDirectory, out message);
        if (message is not null) _log?.Invoke(message);
        return started;
    }

    private bool EnsureStartedLocked(string repoRoot, string pwshPath, string logDir, string outputDirectory,
        out string? message)
    {
        message = null;

        if (!Options.Enabled)
        {
            _state = "disabled";
            _detail = null;
            // 关掉功能也不能把上一轮的成绩单留着：Stop 一旦回填就会串批。
            Report = null;
            _sessionId = null;
            _outputDirectory = null;
            return false;
        }

        if (_process is { HasExited: false }) return true;

        // 上一次的残骸（已退出）先收干净，避免句柄攒着。
        CleanupLocked();

        // V3.29.118：新会话开始前清空旧成绩单。启动失败（目录不可写、脚本缺失）时
        // Report 保持 null，Stop 才不会把上一批的报告写进这一批。
        Report = null;
        _sessionId = null;
        _outputDirectory = null;

        if (!OperatingSystem.IsWindows())
        {
            _state = "unsupported-platform";
            _detail = "GPU 采样依赖 Windows 性能计数器";
            return false;
        }

        var script = Path.Combine(repoRoot, "Measure-Gpu-Counters.ps1");
        if (!File.Exists(script))
        {
            _state = "script-missing";
            _detail = $"找不到 {script}";
            return false;
        }

        // 会话标签在真正启动前生成；summary 里必须带回它，Stop 才认这份成绩单。
        var sessionId = Guid.NewGuid().ToString("N")[..12];

        // V3.29.119：每次会话独立子目录。--gpu-sample-dir 固定目录时，CSV/summary/sampler.log/
        // sampler.stop 都不能和别的会话共用——两个会话同一秒启动曾会覆盖同名文件。
        var baseDir = string.IsNullOrWhiteSpace(outputDirectory)
            ? Path.Combine(logDir, "gpu-samples")
            : outputDirectory;
        var dir = Path.Combine(baseDir, $"session-{sessionId}");

        try
        {
            Directory.CreateDirectory(dir);
            // 上一轮留下的哨兵会让新采样器立刻收工（空 CSV + 空 summary），起之前先清掉。
            var staleStop = Path.Combine(dir, StopFileName);
            if (File.Exists(staleStop)) File.Delete(staleStop);
        }
        catch (Exception ex)
        {
            _state = "start-failed";
            _detail = $"采样目录不可写：{ex.GetType().Name}: {ex.Message}";
            return false;
        }

        var psi = new ProcessStartInfo
        {
            FileName = pwshPath,
            UseShellExecute = false,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            CreateNoWindow = true,
            WorkingDirectory = repoRoot,
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8
        };
        foreach (var arg in new[]
                 {
                     "-NoProfile", "-File", script,
                     "-DurationSeconds", DurationCapSeconds.ToString(),
                     "-IntervalSeconds", IntervalSeconds.ToString(),
                     // 这个 PID 只用于"队列还活着吗"的停止判定；不能同时拿去过滤 GPU Engine。
                     // 编码发生在 ffmpeg 子进程里，按队列 PID 过滤会把编码负载整条丢掉（V3.29.118）。
                     "-FollowProcessId", Environment.ProcessId.ToString(),
                     "-FollowGraceSeconds", GraceSeconds.ToString(),
                     "-EngineScope", "all",
                     "-SessionId", sessionId,
                     "-OutputDirectory", dir,
                     "-StopFilePath", Path.Combine(dir, StopFileName)
                 })
        {
            psi.ArgumentList.Add(arg);
        }

        var process = new Process { StartInfo = psi };
        StreamWriter? sink = null;
        try
        {
            // 采样器的输出不占控制台：转进同目录的 sampler.log，出问题时有据可查。
            var logPath = Path.Combine(dir, "sampler.log");
            sink = new StreamWriter(new FileStream(logPath, FileMode.Append, FileAccess.Write, FileShare.ReadWrite),
                new UTF8Encoding(false)) { AutoFlush = true };
            process.OutputDataReceived += (_, e) => WriteSink(sink, e.Data);
            process.ErrorDataReceived += (_, e) => WriteSink(sink, e.Data);

            if (!process.Start())
            {
                sink.Dispose();
                process.Dispose();
                _state = "start-failed";
                _detail = "pwsh 返回 false（未启动）";
                return false;
            }

            process.BeginOutputReadLine();
            process.BeginErrorReadLine();

            _process = process;
            _sink = sink;
            _outputDirectory = dir;
            _sessionId = sessionId;
            _state = "running";
            _detail = null;
        }
        catch (Exception ex)
        {
            try { sink?.Dispose(); } catch { /* 忽略 */ }
            try { process.Dispose(); } catch { /* 忽略 */ }
            _state = "start-failed";
            _detail = $"{ex.GetType().Name}: {ex.Message}";
            return false;
        }

        message = $"GPU 采样已开：跟随本进程（每 {IntervalSeconds} 秒一拍，CSV 落 {dir}）";
        return true;
    }

    /// <summary>最近一次 <see cref="Stop"/> 读回来的成绩单（没读到就是 null）。</summary>
    public GpuSamplerReport? Report { get; private set; }

    /// <summary>当前是否有一次采样会话在跑（进程已起、还没 Stop）。队列用它决定"没读到 summary"要不要提示。</summary>
    public bool HasActiveSession
    {
        get { lock (_gate) return _process is not null; }
    }

    /// <summary>
    /// 停采样器。队列还在跑但批次已收工、或者进程要退出时调用。
    /// V3.29.116 起先写哨兵文件让它**自己收尾**：强杀的进程不会写 summary，那个 JSON 是回填的唯一来源。
    /// 一次采样最长约 IntervalSeconds + 一次计数器查询，所以最多等 <see cref="StopWaitSeconds"/> 秒；
    /// 还没退才 Kill——此时只剩 CSV，成绩单为空，调用方按"这次没采样数据"处理。
    /// V3.29.118：没有活动会话时返回 null，绝不把上一批的 <see cref="Report"/> 再交出去；
    /// 读 summary 时还要求 sessionId 与本次启动的一致，复用的目录里旧 JSON 不会被当成这一批的。
    /// </summary>
    public GpuSamplerReport? Stop(string reason)
    {
        string? dir;
        string? sessionId;
        lock (_gate)
        {
            if (_process is null)
            {
                if (Options.Enabled && _state == "running") _state = "stopped";
                Report = null;
                return null;
            }

            dir = _outputDirectory;
            sessionId = _sessionId;
        }

        if (!string.IsNullOrWhiteSpace(dir))
        {
            try { File.WriteAllText(Path.Combine(dir, StopFileName), reason); }
            catch { /* 写不进去就退回超时 Kill，不影响退出 */ }

            // 等它自己走完当前这一拍。HasExited 在进程刚退出、句柄已关的瞬间可能抛
            // Win32Exception，这里绝不能让它打断收尾——抛了就直接进下面的兜底 Kill。
            try
            {
                var deadline = DateTime.UtcNow.AddSeconds(StopWaitSeconds);
                while (DateTime.UtcNow < deadline && IsRunning) Thread.Sleep(200);
            }
            catch { /* 按"已经不动了"处理 */ }
        }

        lock (_gate)
        {
            if (_process is { HasExited: false })
            {
                try { _process.Kill(entireProcessTree: true); } catch { /* 已退出或权限不够都按已收处理 */ }
                try { _process.WaitForExit(5000); } catch { /* 忽略 */ }
            }

            CleanupLocked();
            _state = "stopped";
            _detail = reason;
        }

        if (string.IsNullOrWhiteSpace(dir))
        {
            Report = null;
            return null;
        }

        // summary 是进程正常退出前写的；文件系统偶尔会晚一拍可见，给最多 2 秒的重试窗口。
        GpuSamplerReport? report = null;
        for (var attempt = 0; attempt < 10 && report is null; attempt++)
        {
            report = TryReadSummary(dir, sessionId);
            if (report is null) Thread.Sleep(200);
        }

        Report = report;
        lock (_gate) _sessionId = null;
        return report;
    }

    /// <summary>
    /// 读采样目录里属于本次会话的 summary JSON。采样器正常收尾才写这个文件，所以读不到就是 null。
    /// V3.29.118：给了 <paramref name="sessionId"/> 就只认带回同一个 id 的文件——同一目录重复使用
    /// （<c>--gpu-sample-dir</c> 固定目录）时，上一批的 summary 不会被当成本批成绩。
    /// 字段名大小写以脚本的 <c>[ordered]@{}</c> 为准（camelCase 外壳 + Count/Mean/P95/Max 内层），
    /// 这里统一按不区分大小写取，免得脚本改一处大小写就静默失效。
    /// </summary>
    internal static GpuSamplerReport? TryReadSummary(string directory, string? sessionId = null)
    {
        try
        {
            var files = new DirectoryInfo(directory)
                .GetFiles("gpu-summary-*.json")
                .OrderByDescending(f => f.LastWriteTimeUtc);

            foreach (var file in files)
            {
                try
                {
                    using var doc = JsonDocument.Parse(File.ReadAllText(file.FullName));
                    var root = doc.RootElement;
                    var found = Text(Prop(root, "sessionId"));
                    if (!string.IsNullOrEmpty(sessionId)
                        && !string.Equals(found, sessionId, StringComparison.Ordinal))
                    {
                        continue;
                    }

                    return BuildReport(file, root);
                }
                catch
                {
                    // 这一份读不动（半截文件、字段类型变了）就看下一份，不让一份坏文件废掉整次采样。
                }
            }

            return null;
        }
        catch
        {
            return null;
        }
    }

    private static GpuSamplerReport BuildReport(FileInfo file, JsonElement root)
    {
        var engines = Prop(root, "engines");
        double? peakEncode = StatsMax(engines, "videoencode");
        double? peakVideo = StatsMax(engines, "video");
        double? peak3d = StatsMax(engines, "3d");

        double? maxTemp = StatsMax(Prop(root, "thermal"), "hotspotC")
                          ?? StatsMax(Prop(root, "thermal"), "edgeC")
                          ?? StatsMax(root, "thermalC");

        return new GpuSamplerReport(
            SampleCount: Number(Prop(root, "sampleCount")) is { } n ? (int)n : 0,
            DurationSeconds: Number(Prop(root, "durationSeconds")) ?? 0,
            PeakEncodePercent: peakEncode,
            PeakVideoPercent: peakVideo,
            Peak3dPercent: peak3d,
            PeakMemoryMb: StatsMax(root, "gpuMemoryMb"),
            MaxTempC: maxTemp,
            StopReason: Text(Prop(Prop(root, "follow"), "stopReason")),
            CsvPath: Text(Prop(root, "csv")),
            SummaryPath: file.FullName);
    }

    private static JsonElement? Prop(JsonElement? parent, string name)
    {
        if (parent is not { ValueKind: JsonValueKind.Object } obj) return null;
        foreach (var p in obj.EnumerateObject())
        {
            if (string.Equals(p.Name, name, StringComparison.OrdinalIgnoreCase)) return p.Value;
        }
        return null;
    }

    /// <summary>
    /// 取数字。必须先看 ValueKind：JsonElement 的 TryGetDouble/TryGetInt32 在 Null/字符串上
    /// 不是"返回 false"而是抛 InvalidOperationException——温度探针缺失时 Max 就是 null，
    /// 直接 TryGet 会让整份成绩单读不出来（V3.29.116 首次真机验证踩到）。
    /// </summary>
    private static double? Number(JsonElement? node) =>
        node is { ValueKind: JsonValueKind.Number } e && e.TryGetDouble(out var v) ? v : null;

    private static string? Text(JsonElement? node) =>
        node is { ValueKind: JsonValueKind.String } e ? e.GetString() : null;

    /// <summary>统计对象里的峰值（Max）；没有该键、Max 为 null 或样本为 0 时返回 null。</summary>
    private static double? StatsMax(JsonElement? node, string name) =>
        Number(Prop(Prop(node, name), "max"));

    private void CleanupLocked()
    {
        var process = _process;
        _process = null;
        if (process is not null)
        {
            try
            {
                if (!process.HasExited) process.Kill(entireProcessTree: true);
            }
            catch { /* 忽略 */ }
            try { process.Dispose(); } catch { /* 忽略 */ }
        }

        var sink = _sink;
        _sink = null;
        try { sink?.Dispose(); } catch { /* 忽略 */ }
    }

    private void WriteSink(StreamWriter sink, string? line)
    {
        if (line is null) return;
        try
        {
            lock (_sinkGate) sink.WriteLine(line);
        }
        catch { /* 采样器的日志写不进去不影响任何事 */ }
    }

    public void Dispose()
    {
        try { Stop("dispose"); } catch { /* 忽略 */ }
    }
}
