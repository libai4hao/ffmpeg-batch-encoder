using System.Collections.Concurrent;
using System.Diagnostics;
using System.Text;

namespace Fbe.Queue.Core;

/// <summary>一次引擎运行中的进程与作业对象状态（V3.29.126 从 <see cref="EngineRunner"/> 拆出）。</summary>
internal sealed class RunningJob
{
    public required Process Process { get; init; }
    public required IJobObject Job { get; init; }
    public required string CancelPath { get; init; }
    public required string LogPath { get; init; }

    /// <summary>AssignProcessToJobObject 是否成功。取消回退必须靠它选路，不能靠 Terminate 的返回值。</summary>
    public bool JobAssigned { get; set; }

    private long _cancelRequestedTicks;
    private int _killAttempted;

    /// <summary>
    /// 取消请求时间。UI 线程（RequestCancel）、引擎线程（宽限计时）、关闭流程会并发读写，
    /// 而 <c>Nullable&lt;DateTime&gt;</c> 是 16 字节结构，无同步读写可能读到撕裂值、让宽限计时错乱。
    /// V3.29.25 起改 ticks + Interlocked 读取；V3.29.26 起去掉 setter——唯一写法是
    /// <see cref="MarkCancelRequested"/>，"后写覆盖先写"会把宽限起点往后推。
    /// </summary>
    public DateTime? CancelRequestedUtc
    {
        get
        {
            var ticks = Interlocked.Read(ref _cancelRequestedTicks);
            return ticks == 0 ? null : new DateTime(ticks, DateTimeKind.Utc);
        }
    }

    /// <summary>只在还没记过时写入（等价 <c>??=</c>）：并发下保留最早一次取消时间。</summary>
    public bool MarkCancelRequested(DateTime utc) =>
        Interlocked.CompareExchange(ref _cancelRequestedTicks, utc.Ticks, 0) == 0;

    /// <summary>强杀是否已经发起过（日志/结果里读快照用）。</summary>
    public bool KillAttempted => Volatile.Read(ref _killAttempted) != 0;

    /// <summary>
    /// 抢占"这次强杀由我发起"。UI 手动强杀与 worker 宽限超时会同时进来，只有第一个返回 true；
    /// 以前是 <c>if (KillAttempted) return; KillAttempted = true;</c>，两个线程都能通过检查，
    /// 于是重复 TerminateJobObject / Kill 同一棵树（V3.29.25）。
    /// </summary>
    public bool TryMarkKillAttempted() => Interlocked.CompareExchange(ref _killAttempted, 1, 0) == 0;

    /// <summary>强杀走通的路（job / tree / job+tree / none）。</summary>
    public string? KillPath { get; set; }

    /// <summary>强杀后仍然收不回来，队列已放弃等待。</summary>
    public bool Abandoned { get; set; }
}

/// <summary>
/// 引擎进程监督器（V3.29.126，Phase 2 从 <see cref="EngineRunner"/> 拆出）：
/// 运行登记表、取消文件、强制终止、输出管道排空、日志串行化与强杀后临时产物清理。
/// 只管进程生命周期，不解析业务结果。
/// </summary>
internal sealed class EngineProcessSupervisor
{
    private readonly ConcurrentDictionary<string, RunningJob> _running = new();

    public void Register(string groupId, RunningJob job) => _running[groupId] = job;

    public void Unregister(string groupId) => _running.TryRemove(groupId, out _);

    /// <summary>该组是否已注册到调度器（自检与 UI 用来区分"还没起来"和"已经在跑"）。</summary>
    public bool HasRunning(string groupId) => !string.IsNullOrWhiteSpace(groupId) && _running.ContainsKey(groupId);

    public bool RequestCancel(RunGroup group)
    {
        if (!_running.TryGetValue(group.Id, out var job)) return false;
        job.MarkCancelRequested(DateTime.UtcNow);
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

    /// <summary>
    /// 立即终止当前任务（用户显式要求，不等文件边界）。
    /// 返回 true 只代表"终止动作至少有一条路走通了"，进程是否真的退出以 outcome.Killed/Abandoned 为准。
    /// </summary>
    public bool KillTree(RunGroup group)
    {
        if (!_running.TryGetValue(group.Id, out var job)) return false;
        ForceKill(job, "manual");
        return job.KillPath is not null and not "none";
    }

    /// <summary>
    /// 一次性强制终止。作业已绑定时优先 TerminateJobObject；未绑定或 API 失败时回退进程树强杀。
    ///
    /// 这里不用 TerminateJobObject 的返回值当判据：作业里一个进程都没有时它同样返回 TRUE，
    /// 绑定失败又去叫它，只会得到一句"成功"却什么都没杀。绑定状态才是唯一可靠的依据。
    /// </summary>
    internal static void ForceKill(RunningJob job, string reason)
    {
        if (!job.TryMarkKillAttempted()) return;

        var killedByJob = false;
        if (job.JobAssigned)
        {
            var ok = job.Job.Terminate(1);
            killedByJob = ok;
            LogLine(job.LogPath, ok
                ? $"[queue] 终止作业对象（{reason}）"
                : $"[queue] 警告：TerminateJobObject 失败（{reason}），回退进程树强杀。");
        }
        else
        {
            LogLine(job.LogPath, $"[queue] 作业对象未绑定（{reason}），直接进程树强杀。");
        }

        if (killedByJob)
        {
            job.KillPath = "job";
            return;
        }

        try
        {
            job.Process.Kill(entireProcessTree: true);
            job.KillPath = job.JobAssigned ? "job+tree" : "tree";
        }
        catch (Exception ex)
        {
            // 进程已经退出时会抛，这不算失败
            job.KillPath = job.Process.HasExited ? "job" : "none";
            if (job.KillPath == "none")
            {
                LogLine(job.LogPath, $"[queue] 强杀失败（{reason}）：{ex.GetType().Name}: {ex.Message}");
            }
        }
    }

    /// <summary>
    /// 管道排空超时后的收尾：只终止作业对象，让仍握着管道的残留子进程一起结束。
    /// 刻意不设置 <see cref="RunningJob.KillAttempted"/>：作业可能已经成功写出 result.json，
    /// 记成"已强杀"会被上层当作取消，把一个成功的文件算成 cancelled。
    /// </summary>
    internal static void TerminateJobOnly(RunningJob job, string reason)
    {
        if (job.JobAssigned)
        {
            var ok = job.Job.Terminate(1);
            LogLine(job.LogPath, ok
                ? $"[queue] 终止作业对象（{reason}）：残留子进程仍在持有输出管道。"
                : $"[queue] 警告：TerminateJobObject 失败（{reason}），残留子进程留给作业对象关闭时清理。");
            return;
        }
        try { job.Process.Kill(entireProcessTree: true); }
        catch { /* 进程已退出，子进程只能等作业对象关闭 */ }
        LogLine(job.LogPath, $"[queue] 作业对象未绑定（{reason}），残留子进程可能继续占用管道。");
    }

    /// <summary>
    /// 有上限地等一组排空任务。返回 false 表示超时（管道仍被别的进程持有），由调用方决定怎么收尾。
    /// 抽成 internal static 便于自检用一个永不完成的任务验证上限，而不必真去占管道。
    /// </summary>
    internal static async Task<bool> DrainWithinAsync(IEnumerable<Task> drains, TimeSpan limit)
    {
        var all = Task.WhenAll(drains);
        var finished = await Task.WhenAny(all, Task.Delay(limit)).ConfigureAwait(false);
        if (!ReferenceEquals(finished, all))
        {
            // 超时后不会再有人 await 它：把异常观察掉，避免"未观察的任务异常"。
            _ = all.ContinueWith(t => { _ = t.Exception; }, TaskScheduler.Default);
            return false;
        }
        await all.ConfigureAwait(false);
        return true;
    }

    internal static int SafeExitCode(Process process)
    {
        try { return process.ExitCode; }
        catch { return -1; }
    }

    internal static bool SafeWaitForExit(Process process, int milliseconds)
    {
        try { return process.WaitForExit(milliseconds); }
        catch { return true; }   // 句柄已经没了：当作已退出，别把它当成残留
    }

    internal static string SafePid(Process process)
    {
        try { return process.Id.ToString(); }
        catch { return "?"; }
    }

    /// <summary>
    /// 强杀之后清理引擎登记过的临时产物。清单由引擎自己写在 result.json 同目录的 &lt;jobId&gt;.temps.txt，
    /// 一行一个绝对路径。只删文件名里带 ".partial" 的路径——清单万一被写坏也不会波及真实产物。
    /// </summary>
    internal static async Task CleanupRegisteredTempsAsync(string jobId, string resultPath, string logPath)
    {
        try
        {
            var dir = Path.GetDirectoryName(Path.GetFullPath(resultPath));
            if (string.IsNullOrWhiteSpace(dir)) return;
            var registry = Path.Combine(dir, jobId + ".temps.txt");
            if (!File.Exists(registry)) return;

            var deleted = 0;
            var skipped = 0;
            foreach (var raw in File.ReadAllLines(registry))
            {
                var path = raw.Trim();
                if (path.Length == 0) continue;
                if (Path.GetFileName(path).IndexOf(".partial", StringComparison.OrdinalIgnoreCase) < 0)
                {
                    skipped++;
                    continue;
                }
                try
                {
                    if (!File.Exists(path)) continue;
                    File.Delete(path);
                    // Windows 语义：还有别的句柄（刚被杀掉的 ffmpeg、杀软扫描、索引器）时，
                    // Delete 会返回成功但文件进入"删除挂起"，要等最后一个句柄关闭才真消失。
                    // 这里短暂等一下再判，删不掉就如实算"未删"，不把没做到的事记成做到。
                    // V3.29.25：改 await Task.Delay——以前 Thread.Sleep(20)×100 同步阻塞最多 2 秒，
                    // 而这个方法跑在派发线程的 finally 里，会把整条队列的下一批一起拖住。
                    for (var i = 0; i < 100 && File.Exists(path); i++)
                    {
                        await Task.Delay(20).ConfigureAwait(false);
                    }
                    if (File.Exists(path))
                    {
                        skipped++;
                        LogLine(logPath, $"[queue] 临时产物已请求删除但仍在（句柄未释放）：{path}");
                        continue;
                    }
                    deleted++;
                }
                catch (Exception ex)
                {
                    LogLine(logPath, $"[queue] 临时产物清理失败：{path} — {ex.GetType().Name}: {ex.Message}");
                }
            }

            LogLine(logPath, $"[queue] 强杀后清理登记临时产物：删除 {deleted} 个，跳过 {skipped} 个非 partial 路径。");
        }
        catch (Exception ex)
        {
            LogLine(logPath, $"[queue] 读取临时产物清单失败：{ex.Message}");
        }
    }

    /// <summary>
    /// 只给日志看的近似引号（V3.29.39 从 Quote 改名）：含空格就加一对双引号，不含原样返回。
    /// 它不是真正的命令行转义——参数里带引号、或末尾是反斜杠时，渲染出来的串与真实 argv 不等价
    /// （真转义由 <see cref="System.Diagnostics.ProcessStartInfo.ArgumentList"/> 负责）。名字里带
    /// ForLog 就是为了别让人拿它去拼命令行，那等于把 V3.29.31 在 PowerShell 侧修掉的引号 bug 原样搬回 C#。
    /// </summary>
    internal static string QuoteForLog(string arg) => arg.Contains(' ') ? "\"" + arg + "\"" : arg;

    internal static async Task DrainAsync(StreamReader reader, string logPath)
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

    // V3.29.24：stdout / stderr 两条 DrainAsync 在同一进程里并发往同一个 queue-<jobId>.log 落行。
    // File.AppendAllText 打开的是独占写句柄（FileShare.Read），两个写者撞上就是 IOException，
    // 而外层的 catch 会把它吞掉 —— 引擎日志静默丢行，事后排障只能看到半截。改为进程内串行化，
    // 并放开 FileShare.ReadWrite，让日志查看器不再挡住写入；失败改为计数留痕，不再完全无声。
    private static readonly object LogGate = new();
    private static int _logWriteFailures;

    /// <summary>本进程内写引擎日志失败的次数（上层可据此提示"日志可能不完整"）。</summary>
    internal static int LogWriteFailures => Volatile.Read(ref _logWriteFailures);

    internal static void LogLine(string logPath, string line)
    {
        var bytes = new UTF8Encoding(false).GetBytes(line + Environment.NewLine);
        try
        {
            lock (LogGate)
            {
                using var stream = new FileStream(logPath, FileMode.Append, FileAccess.Write,
                    FileShare.ReadWrite, 4096, FileOptions.None);
                stream.Write(bytes, 0, bytes.Length);
            }
        }
        catch (Exception ex)
        {
            // 日志写失败不影响任务结果，但必须留下可查的痕迹。
            Interlocked.Increment(ref _logWriteFailures);
            System.Diagnostics.Debug.WriteLine($"queue-log-write-failed {logPath}: {ex.Message}");
        }
    }
}