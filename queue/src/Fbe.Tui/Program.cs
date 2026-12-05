using System.IO.Pipes;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Fbe.Queue.Core;
using Terminal.Gui.App;
using Terminal.Gui.Input;
using Terminal.Gui.ViewBase;
using Terminal.Gui.Views;

namespace Fbe.Tui;

public static class Program
{
    public static int Main(string[] args)
    {
        string? stateDir = null;
        string? repoRoot = null;
        string? logDir = null;
        int? chunkSize = null;
        var rest = new List<string>();

        for (var i = 0; i < args.Length; i++)
        {
            switch (args[i])
            {
                case "--state-dir":
                    if (i + 1 >= args.Length) return Usage("--state-dir 需要目录参数");
                    stateDir = args[++i];
                    break;
                case "--repo":
                    if (i + 1 >= args.Length) return Usage("--repo 需要目录参数");
                    repoRoot = args[++i];
                    break;
                case "--log-dir":
                    if (i + 1 >= args.Length) return Usage("--log-dir 需要目录参数");
                    logDir = args[++i];
                    break;
                case "--chunk-size":
                    if (i + 1 >= args.Length) return Usage("--chunk-size 需要整数参数");
                    if (!int.TryParse(args[++i], out var parsedChunk) || parsedChunk < 1 || parsedChunk > 500)
                    {
                        return Usage("--chunk-size 必须是 1~500 的整数");
                    }
                    chunkSize = parsedChunk;
                    break;
                default:
                    rest.Add(args[i]);
                    break;
            }
        }

        stateDir ??= QueueStore.DefaultStateDir;
        logDir ??= Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "FFmpegBatchEncoder", "logs");
        repoRoot ??= ResolveRepoRoot();

        if (repoRoot is null)
        {
            Console.Error.WriteLine("找不到引擎脚本目录（Compress-Video.ps1）。请用 --repo 指定 ffmpeg-batch-encoder 仓库根目录。");
            return 2;
        }

        var command = rest.Count == 0 ? "tui" : rest[0].ToLowerInvariant();

        switch (command)
        {
            case "help":
            case "--help":
            case "-h":
                return Usage();

            case "add":
                return AddCommand(stateDir, repoRoot, logDir, rest.Skip(1).ToList(), chunkSize);

            case "status":
                return StatusCommand(stateDir);

            case "selftest":
            {
                string? workRoot = null;
                var idx = rest.IndexOf("--work");
                if (idx >= 0 && idx + 1 < rest.Count) workRoot = rest[idx + 1];
                return SelfTest.Run(stateDir, repoRoot, logDir, rest.Contains("--engines"), rest.Contains("--keep"), workRoot);
            }

            case "tui":
                return QueueTui.Run(stateDir, repoRoot, logDir, chunkSize);

            default:
                return Usage($"未知命令：{command}");
        }
    }

    private static int Usage(string? error = null)
    {
        if (error is not null) Console.Error.WriteLine(error);
        Console.WriteLine("""
            fbe-queue — FFmpeg Batch Encoder 队列前端（TUI）

            用法：
              fbe-queue                          启动 TUI（常驻队列；把文件/文件夹拖到终端窗口即粘贴路径）
              fbe-queue add <路径...>            入队（已有实例时通过命名管道转交；未运行则直接写入队列快照）
              fbe-queue status                   打印队列快照摘要
              fbe-queue selftest [--engines]     验收自检（--engines 用真实引擎跑端到端）

            选项：
              --state-dir <目录>   队列状态目录（默认 %LOCALAPPDATA%\FFmpegBatchEncoder\queue）
              --log-dir <目录>     队列日志目录（默认 %LOCALAPPDATA%\FFmpegBatchEncoder\logs）
              --repo <目录>        引擎脚本所在仓库根目录（默认自动向上查找）
              --chunk-size <N>     视频/音频一次派发最多合并 N 个文件（默认 1 = 每文件一个进程）；
                                   只对之后新建的批次生效，已入队的批次设置已锁定

            TUI 按键（功能键为主，中文输入法会吞掉单字母）：
              Enter/F2 添加  F5 开始  F7 暂停/继续  F8 取消当前  F9 取消整批  F3 重试  F4 清理  F12 退出
              （英文输入下 a s p c C r x q 同样可用）
            """);
        return error is null ? 0 : 1;
    }

    private static string? ResolveRepoRoot()
    {
        var env = Environment.GetEnvironmentVariable("FBE_REPO");
        if (!string.IsNullOrWhiteSpace(env) && File.Exists(Path.Combine(env, "Compress-Video.ps1"))) return env;

        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        while (dir is not null)
        {
            if (File.Exists(Path.Combine(dir.FullName, "Compress-Video.ps1"))) return dir.FullName;
            dir = dir.Parent;
        }

        var cwd = Directory.GetCurrentDirectory();
        if (File.Exists(Path.Combine(cwd, "Compress-Video.ps1"))) return cwd;

        return null;
    }

    public static string PipeNameFor(string stateDir)
    {
        var normalized = Path.GetFullPath(stateDir).ToLowerInvariant();
        var hash = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(normalized)))[..12].ToLowerInvariant();
        return "FbeQueue-" + hash;
    }

    private static int AddCommand(string stateDir, string repoRoot, string logDir, List<string> paths, int? chunkSize)
    {
        var inputs = new List<string>();
        foreach (var p in paths) inputs.AddRange(MediaKinds.SplitInputLine(p));
        if (inputs.Count == 0)
        {
            Console.Error.WriteLine("add 需要至少一个文件或文件夹路径。");
            return 2;
        }

        // 已有实例 → 走命名管道，保证单写入者
        if (TrySendToRunningInstance(stateDir, inputs, out var response))
        {
            Console.WriteLine(response);
            return 0;
        }

        // 管道没连上不等于"没有实例"：TUI 可能正忙（一次导入要等稳定判定），此时它的服务端
        // 还没有可连接的实例。以前这里会直接开 QueueStore 写快照，于是 TUI 与 CLI 两个写入者
        // 互相覆盖（丢条目、已取消的段复活）。抢同一个实例锁，抢不到就明确让用户重试。
        var instanceKey = PipeNameFor(stateDir);
        Mutex? instanceMutex = null;
        var owned = false;
        try
        {
            try { instanceMutex = new Mutex(false, "Global\\" + instanceKey); }
            catch (UnauthorizedAccessException) { instanceMutex = new Mutex(false, "Local\\" + instanceKey); }
            try { owned = instanceMutex.WaitOne(TimeSpan.FromSeconds(2)); }
            catch (AbandonedMutexException) { owned = true; }
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine($"无法确认队列实例状态：{ex.Message}");
            instanceMutex?.Dispose();
            return 2;
        }

        if (!owned)
        {
            instanceMutex?.Dispose();
            Console.Error.WriteLine("队列实例正在处理上一个请求（可能在扫描目录），请稍后重试；本次未入队，避免两个写入者互相覆盖。");
            return 2;
        }

        try
        {
            var store = new QueueStore(stateDir);
            using var service = new QueueService(store, repoRoot, logDir);
            if (chunkSize is > 0) service.UpdateDefaults(d => d.ChunkSize = chunkSize.Value);
            var outcome = service.Add(inputs);
            Console.WriteLine(outcome.Message);
            Console.WriteLine($"队列状态目录：{store.StateDir}");
            return outcome.AcceptedCount > 0 || outcome.Import.Rejected.Count == 0 ? 0 : 1;
        }
        finally
        {
            try { instanceMutex.ReleaseMutex(); } catch { /* 忽略 */ }
            instanceMutex.Dispose();
        }
    }

    private static bool TrySendToRunningInstance(string stateDir, List<string> inputs, out string response)
    {
        response = "";
        var pipeName = PipeNameFor(stateDir);
        try
        {
            using var client = new NamedPipeClientStream(".", pipeName, PipeDirection.InOut);
            client.Connect(1500);
            var request = JsonSerializer.Serialize(new { paths = inputs });
            var writer = new StreamWriter(client, new UTF8Encoding(false)) { AutoFlush = true };
            writer.WriteLine(request);
            var reader = new StreamReader(client, Encoding.UTF8);
            response = reader.ReadLine() ?? "(空响应)";
            return true;
        }
        catch (TimeoutException)
        {
            return false;
        }
        catch (IOException)
        {
            return false;
        }
        catch (UnauthorizedAccessException)
        {
            return false;
        }
        catch (Exception)
        {
            // 管道另一端的形态不受我们控制（半开连接、协议不匹配等）。任何失败都按
            // "没有可用的运行实例"处理：调用方会去抢实例锁，不会造成双写入者。
            return false;
        }
    }

    private static int StatusCommand(string stateDir)
    {
        var store = new QueueStore(stateDir);
        var snapshot = store.Load();

        Console.WriteLine($"状态目录：{store.StateDir}");
        Console.WriteLine($"类型锁：{(snapshot.LockedMediaKind == MediaKind.None ? "无（Idle）" : MediaKinds.KindLabel(snapshot.LockedMediaKind))}");

        var batch = snapshot.CurrentBatch;
        if (batch is null)
        {
            Console.WriteLine("当前没有批次。");
        }
        else
        {
            Console.WriteLine($"当前批次：{MediaKinds.KindLabel(batch.MediaKind)} / {batch.State} / 段数 {batch.Segments.Count}");
            Console.WriteLine($"  完成 {batch.CountOf(SegmentState.Completed)} · 失败 {batch.CountOf(SegmentState.Failed)} · " +
                              $"取消 {batch.CountOf(SegmentState.Cancelled)} · 中断 {batch.CountOf(SegmentState.Interrupted)} · " +
                              $"等待 {batch.CountOf(SegmentState.Pending)} · 运行 {batch.CountOf(SegmentState.Running)}");
            foreach (var segment in batch.Segments.Take(20))
            {
                Console.WriteLine($"  [{segment.State}] {segment.DisplayName}" +
                                  (string.IsNullOrWhiteSpace(segment.Message) ? "" : $"  — {segment.Message}"));
            }
            if (batch.Segments.Count > 20) Console.WriteLine($"  …… 其余 {batch.Segments.Count - 20} 段");
        }

        if (snapshot.History.Count > 0) Console.WriteLine($"历史批次：{snapshot.History.Count}");
        return 0;
    }
}
