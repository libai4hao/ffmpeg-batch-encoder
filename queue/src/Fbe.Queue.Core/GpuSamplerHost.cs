using System.Diagnostics;
using System.Text;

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
/// GPU 采样器的宿主（V3.29.115）：按开关起一个 <c>pwsh -File Measure-Gpu-Counters.ps1</c>，
/// 让它跟随**本进程**（队列自己）——队列退出它就停，不靠猜时长。
///
/// 三条红线：
/// 1. 采样是旁路。起不来、脚本不在、这台机器没有性能计数器、写盘失败，都只记一句原因然后返回，
///    绝不能把编码拖下水（所有失败都收敛成 <see cref="State"/> 里的一个状态值）。
/// 2. 只起一个。同一时刻最多一个采样器进程；换批次才换输出目录。
/// 3. 一定收得走。停止时先 Kill 再等，等不到也只记一句；进程句柄在 Dispose 里兜底。
/// </summary>
public sealed class GpuSamplerHost : IDisposable
{
    /// <summary>硬上限：跟随队列进程，这个值只是"跟丢了也别跑到天荒地老"的兜底（12 小时）。</summary>
    private const int DurationCapSeconds = 12 * 60 * 60;

    private const int IntervalSeconds = 2;
    private const int GraceSeconds = 3;

    private readonly object _gate = new();
    private readonly object _sinkGate = new();
    private readonly Action<string>? _log;

    private Process? _process;
    private StreamWriter? _sink;
    private string _state = "disabled";
    private string? _detail;
    private string? _outputDirectory;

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
            return false;
        }

        if (_process is { HasExited: false }) return true;

        // 上一次的残骸（已退出）先收干净，避免句柄攒着。
        CleanupLocked();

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

        var dir = string.IsNullOrWhiteSpace(outputDirectory)
            ? Path.Combine(logDir, "gpu-samples")
            : outputDirectory;

        try
        {
            Directory.CreateDirectory(dir);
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
                     "-FollowProcessId", Environment.ProcessId.ToString(),
                     "-FollowGraceSeconds", GraceSeconds.ToString(),
                     "-OutputDirectory", dir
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

    /// <summary>
    /// 停采样器。队列还在跑但批次已收工、或者进程要退出时调用。
    /// 采样器自己也会跟着队列进程退出，这里主动收是为了"批次结束就停"，不留空转的发呆样本。
    /// </summary>
    public void Stop(string reason)
    {
        lock (_gate)
        {
            if (_process is null)
            {
                if (Options.Enabled && _state == "running") _state = "stopped";
                return;
            }

            try
            {
                if (!_process.HasExited)
                {
                    try { _process.Kill(entireProcessTree: true); }
                    catch (Exception ex) when (ex is InvalidOperationException or NotSupportedException or System.ComponentModel.Win32Exception)
                    {
                        // 已经自己退了 / 权限不够：下面统一按"已收"处理，不把异常抛给调用方。
                        _detail = ex.Message;
                    }

                    try { _process.WaitForExit(5000); } catch { /* 忽略 */ }
                }
            }
            finally
            {
                CleanupLocked();
                _state = "stopped";
                _detail = reason;
            }
        }
    }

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
