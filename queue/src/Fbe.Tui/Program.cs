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
        string? mode = null;
        string? output = null;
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
                case "--mode":
                    if (i + 1 >= args.Length) return Usage("--mode 需要模式名");
                    mode = args[++i];
                    if (Modes.Find(mode) is null) return Usage($"未知模式：{mode}；可选 {Modes.Ids}");
                    break;
                case "--output":
                    if (i + 1 >= args.Length) return Usage("--output 需要目录参数");
                    try
                    {
                        output = Path.GetFullPath(args[++i]);
                    }
                    catch (Exception ex)
                    {
                        return Usage($"--output 不是有效路径：{ex.Message}");
                    }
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

        var stateNote = "";
        var logNote = "";
        var stateFellBack = false;
        var logFellBack = false;
        stateDir ??= ResolveDefaultDir("queue", out stateNote, out stateFellBack);
        logDir ??= ResolveDefaultDir("logs", out logNote, out logFellBack);
        repoRoot ??= ResolveRepoRoot();

        if (stateDir is null || logDir is null)
        {
            Console.Error.WriteLine("无法准备队列的可写目录：");
            Console.Error.WriteLine($"  状态目录：{stateNote}");
            Console.Error.WriteLine($"  日志目录：{logNote}");
            Console.Error.WriteLine("请用 --state-dir <可写目录> --log-dir <可写目录> 指定，例如：");
            Console.Error.WriteLine(@"  fbe-queue --state-dir D:\fbe-state --log-dir D:\fbe-logs");
            return 2;
        }

        if (stateFellBack || logFellBack)
        {
            Console.Error.WriteLine($"注意：默认位置（%LOCALAPPDATA%\\FFmpegBatchEncoder）不可写，已改用：");
            Console.Error.WriteLine($"  状态目录：{stateDir}");
            Console.Error.WriteLine($"  日志目录：{logDir}");
            Console.Error.WriteLine("想换位置请用 --state-dir / --log-dir。");
        }

        if (repoRoot is null)
        {
            Console.Error.WriteLine("找不到引擎脚本目录（Compress-Video.ps1）。请用 --repo 指定 ffmpeg-batch-encoder 仓库根目录。");
            return 2;
        }

        var command = rest.Count == 0 ? "tui" : rest[0].ToLowerInvariant();

        try
        {
            switch (command)
            {
                case "help":
                case "--help":
                case "-h":
                    return Usage();

                case "add":
                    return AddCommand(stateDir, repoRoot, logDir, rest.Skip(1).ToList(), chunkSize, mode, output);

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
                    return QueueTui.Run(stateDir, repoRoot, logDir, chunkSize, mode, output);

                default:
                    return Usage($"未知命令：{command}");
            }
        }
        catch (UnauthorizedAccessException ex)
        {
            // 目录被策略/ACL 挡住时不要甩堆栈（用户会看到一串 "at System.IO..."，终端还可能把续行当命令执行）
            Console.Error.WriteLine($"没有访问权限：{ex.Message}");
            Console.Error.WriteLine($"当前状态目录：{stateDir}");
            Console.Error.WriteLine($"当前日志目录：{logDir}");
            Console.Error.WriteLine("请用 --state-dir / --log-dir 指到可写目录后重试。");
            return 2;
        }
        catch (IOException ex)
        {
            Console.Error.WriteLine($"磁盘访问失败：{ex.Message}");
            return 2;
        }
    }

    /// <summary>
    /// 默认状态/日志目录：优先 %LOCALAPPDATA%，不可写时依次退到 %APPDATA%、用户目录、Temp，
    /// 最后退到程序目录旁的 .fbe-queue（bin/ 已被 queue/.gitignore 忽略）。
    /// 受管环境里常见"整个用户目录都不可建，只有项目盘可写"，这一步把崩溃换成一条能照做的提示。
    /// </summary>
    private static string? ResolveDefaultDir(string leaf, out string note, out bool fellBack)
    {
        var primary = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        var bases = new[]
        {
            primary,
            Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
            Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
            Path.GetTempPath(),
            Path.Combine(AppContext.BaseDirectory, ".fbe-queue")
        };

        var tried = new List<string>();
        var index = 0;
        foreach (var baseDir in bases)
        {
            if (string.IsNullOrWhiteSpace(baseDir)) { index++; continue; }
            // 最后一项本身就是落点，不再拼一层 FFmpegBatchEncoder
            var candidate = index == bases.Length - 1
                ? Path.Combine(baseDir, leaf)
                : Path.Combine(baseDir, "FFmpegBatchEncoder", leaf);
            tried.Add(candidate);
            if (TryPrepareWritable(candidate))
            {
                note = candidate;
                fellBack = index > 0;
                return candidate;
            }
            index++;
        }

        fellBack = false;
        note = tried.Count == 0 ? "(没有可用的默认位置)" : "都不可写：" + string.Join("；", tried);
        return null;
    }

    private static bool TryPrepareWritable(string dir)
    {
        try
        {
            Directory.CreateDirectory(dir);
            var probe = Path.Combine(dir, ".fbe-write-probe");
            File.WriteAllText(probe, "x");
            try { File.Delete(probe); } catch { /* 删不掉不影响"可写"的判定 */ }
            return true;
        }
        catch
        {
            return false;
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

            模式（预设，--mode 或 TUI 里按 F6 循环）：
              video          视频 · 实拍（live，收益门槛 5%）
              video-movie    视频 · 电影（movie）
              video-mmd      视频 · MMD（mmd）
              image          图片 · 照片（photo，目标格式 Source）
              audio          音频 · 归档（archive，收益门槛 2%）
              模式只决定用哪个引擎和哪套 profile/门槛；输出位置仍由 --output 决定。

            选项：
              --state-dir <目录>   队列状态目录（默认 %LOCALAPPDATA%\FFmpegBatchEncoder\queue）
              --log-dir <目录>     队列日志目录（默认 %LOCALAPPDATA%\FFmpegBatchEncoder\logs）
              --repo <目录>        引擎脚本所在仓库根目录（默认自动向上查找）
              --mode <模式名>      设置模式（写入默认设置，只对之后新建的批次生效；见上）
              --output <目录>      设置输出根目录（external 模式必需：产物 = 输出根 + 源相对路径）
              --chunk-size <N>     视频/音频一次派发最多合并 N 个文件（默认 1 = 每文件一个进程）；
                                   只对之后新建的批次生效，已入队的批次设置已锁定

            TUI 按键（功能键为主，中文输入法会吞掉单字母）：
              Enter/F2 添加  F5 开始  F7 暂停/继续  F8 取消当前  F9 取消整批  F3 重试  F4 清理
              F6 切换模式  F10 设置输出目录  F12 退出
              （英文输入下 a s p c C r x m o q 同样可用）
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

    /// <summary>
    /// 把命令行覆盖项写进默认设置（模式 / 输出根 / 分块大小）。只在建批时被克隆走，
    /// 所以对已在跑的批次没有影响——这一点在 usage 和文档里都写明。
    /// </summary>
    public static void ApplyOverrides(QueueService service, string? mode, string? output, int? chunkSize)
    {
        if (mode is null && output is null && chunkSize is null) return;
        service.UpdateDefaults(d =>
        {
            if (chunkSize is > 0) d.ChunkSize = chunkSize.Value;
            if (mode is not null && Modes.Find(mode) is { } preset) preset.Apply(d);
            if (!string.IsNullOrWhiteSpace(output)) d.OutputRoot = Path.GetFullPath(output);
        });
    }

    private static int AddCommand(string stateDir, string repoRoot, string logDir, List<string> paths,
        int? chunkSize, string? mode, string? output)
    {
        var inputs = new List<string>();
        foreach (var p in paths) inputs.AddRange(MediaKinds.SplitInputLine(p));
        if (inputs.Count == 0)
        {
            Console.Error.WriteLine("add 需要至少一个文件或文件夹路径。");
            return 2;
        }

        // 已有实例 → 走命名管道，保证单写入者；模式和输出根一起带过去，由持有队列的实例写入默认设置
        if (TrySendToRunningInstance(stateDir, inputs, mode, output, out var response))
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
            ApplyOverrides(service, mode, output, chunkSize);
            var outcome = service.Add(inputs);
            Console.WriteLine(outcome.Message);
            Console.WriteLine($"模式：{Modes.Describe(service.Defaults.Mode)}");
            Console.WriteLine($"输出根：{(string.IsNullOrWhiteSpace(service.Defaults.OutputRoot) ? "(未设置)" : service.Defaults.OutputRoot)}");
            Console.WriteLine($"队列状态目录：{store.StateDir}");
            return outcome.AcceptedCount > 0 || outcome.Import.Rejected.Count == 0 ? 0 : 1;
        }
        finally
        {
            try { instanceMutex.ReleaseMutex(); } catch { /* 忽略 */ }
            instanceMutex.Dispose();
        }
    }

    private static bool TrySendToRunningInstance(string stateDir, List<string> inputs, string? mode, string? output, out string response)
    {
        response = "";
        var pipeName = PipeNameFor(stateDir);
        try
        {
            using var client = new NamedPipeClientStream(".", pipeName, PipeDirection.InOut);
            client.Connect(1500);
            var request = JsonSerializer.Serialize(new { paths = inputs, mode, output });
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
        Console.WriteLine($"模式：{Modes.Describe(snapshot.Defaults.Mode)}");
        Console.WriteLine($"输出根：{(string.IsNullOrWhiteSpace(snapshot.Defaults.OutputRoot) ? "(未设置，external 模式无法派发)" : snapshot.Defaults.OutputRoot)}");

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
