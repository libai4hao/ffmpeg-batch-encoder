using System.Globalization;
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
    /// <summary>
    /// V3.29.20：TUI 里显示当前版本。VERSION.txt 是唯一版本源（打包时放在包根、构建时拷到输出目录），
    /// 从可执行文件所在目录逐级向上找；找不到就显示 dev，绝不因为缺文件影响启动。
    /// </summary>
    public static string AppVersion { get; } = ResolveVersion();

    private static string ResolveVersion()
    {
        try
        {
            var dir = new DirectoryInfo(AppContext.BaseDirectory);
            for (var depth = 0; dir is not null && depth < 6; depth++, dir = dir.Parent)
            {
                var candidate = Path.Combine(dir.FullName, "VERSION.txt");
                if (!File.Exists(candidate)) continue;
                foreach (var line in File.ReadLines(candidate))
                {
                    // VERSION.txt 的写法是 "Package version: 3.29.20"；只认形如 x.y.z 的版本号，
                    // 避免把 "Package:" 那行当版本。
                    var match = System.Text.RegularExpressions.Regex.Match(line, @"\b(\d+\.\d+\.\d+)\b");
                    if (match.Success) return "V" + match.Groups[1].Value;
                }
            }
        }
        catch
        {
            // 版本号只是显示用：读不到就 dev，不影响队列。
        }
        return "dev";
    }

    public static int Main(string[] args)
    {
        var parsed = Parse(args);
        if (parsed.Error is not null) return Usage(parsed.Error);
        if (parsed.Command == "help") return Usage();

        var stateDir = parsed.StateDir;
        var repoRoot = parsed.RepoRoot;
        var logDir = parsed.LogDir;

        var stateNote = "";
        var logNote = "";
        var stateFellBack = false;
        var logFellBack = false;
        stateDir ??= ResolveDefaultDir("queue", out stateNote, out stateFellBack);

        // V3.29.23：先验一次快照版本，再谈日志目录偏好与 TUI。版本高于本程序就立刻退出，
        // 而不是等 Terminal.Gui 接管终端之后再抛——那时错误信息会糊在备用屏上。
        try
        {
            // stateDir 上面已经 ??= 兜过默认值，这里用 ! 告诉编译器"确实非空"，
            // 而不是让 CS8604 挂在构建输出里（V3.29.25 起流水线用 -warnaserror）。
            _ = new QueueStore(stateDir!).Load();
        }
        catch (QueueSchemaTooNewException ex)
        {
            Console.Error.WriteLine(ex.Message);
            Console.Error.WriteLine($"当前状态目录：{stateDir}");
            return 2;
        }
        catch (UnauthorizedAccessException ex)
        {
            // QueueStore 的构造会建 jobs\：目录被策略挡住时与后面命令内的处理保持同一口径。
            Console.Error.WriteLine($"没有访问权限：{ex.Message}");
            Console.Error.WriteLine($"当前状态目录：{stateDir}");
            return 2;
        }
        catch (IOException ex)
        {
            Console.Error.WriteLine($"磁盘访问失败：{ex.Message}");
            return 2;
        }

        if (logDir is null && stateDir is not null)
        {
            // V3.29.11：在 TUI 设置页里改过的日志目录记在状态快照里；命令行没给 --log-dir 时沿用它。
            // 记的是"用户的选择"，所以这里仍然要过一遍写探针：盘掉了、权限改了，就退回默认位置而不是硬闯。
            try
            {
                var persisted = new QueueStore(stateDir).Load().LogDirectory;
                if (!string.IsNullOrWhiteSpace(persisted) && TryPrepareWritable(persisted))
                {
                    logDir = persisted;
                    logNote = persisted;
                }
            }
            catch (Exception ex) when (ex is not QueueSchemaTooNewException)
            {
                // 快照读不出来（损坏、被占用）就按默认位置走，不为一条偏好把队列拦在门外。
                // 但"版本高于本程序"必须冒到 Main 的 catch：那种状态不能继续用，更不能被这里吞掉。
            }
        }
        logDir ??= ResolveDefaultDir("logs", out logNote, out logFellBack);
        repoRoot ??= ResolveRepoRoot();
        if (repoRoot is not null && !IsRepoRoot(repoRoot))
        {
            Console.Error.WriteLine($"仓库目录不完整：{repoRoot}");
            Console.Error.WriteLine(@"  需要同时存在 Compress-Video.ps1 与 lib\Fbe.Common.ps1（三个引擎启动时点源公共库）。");
            Console.Error.WriteLine("  只拷走单个 .ps1 的目录不能当仓库根，请把整个仓库目录一起拷贝。");
            return 2;
        }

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
            Console.Error.WriteLine(@"找不到引擎脚本目录（需要 Compress-Video.ps1 与 lib\Fbe.Common.ps1）。请用 --repo 指定 ffmpeg-batch-encoder 仓库根目录。");
            return 2;
        }

        var command = parsed.Command;

        // V3.29.55（§4.6）：队列包与引擎包（<仓库>\VERSION.txt）的版本偏差。
        // 次版本不同只说一句；主版本不同则除了只读命令（看状态、查历史、自检）一律不派发——
        // 引擎的队列参数/结果字段可能已经改过，硬跑只会得到一堆对不上号的失败。
        var packVersion = PackVersion.Compare(repoRoot, AppVersion);
        if (packVersion.Level == PackVersionLevel.Warn)
        {
            Console.Error.WriteLine("注意：" + packVersion.Message);
        }
        else if (packVersion.Level == PackVersionLevel.Unknown)
        {
            Console.Error.WriteLine("注意：" + packVersion.Message);
        }
        else if (packVersion.BlocksDispatch)
        {
            var readOnly = command is "status" or "history" or "report" or "bundle" or "selftest" or "help" or "version";
            Console.Error.WriteLine(packVersion.Message);
            if (!readOnly) return 2;
        }

        try
        {
            switch (command)
            {
                case "add":
                    return AddCommand(stateDir, repoRoot, logDir, parsed.Paths, parsed.ChunkSize,
                        parsed.Mode, parsed.Output, parsed.OutputMode, parsed.Overwrite, parsed.Order,
                        forceUnstable: parsed.Flags.Contains("--force-unstable"), audioFallback: parsed.AudioFallback,
                        replaceUntracked: parsed.ReplaceUntracked, manifestDir: parsed.ManifestDir,
                        gpuUtil: parsed.GpuUtil, thermal: parsed.Thermal);

                case "status":
                    return StatusCommand(stateDir);

                case "history":
                    // V3.29.50：已处理文件列表（只聚合快照里的当前批次 + 最近 30 个历史批次）。
                    return HistoryCommand(stateDir, parsed);

                case "report":
                    // V3.29.127 Phase 3：按当前/指定批次生成 RunReport（摘要/CSV/事件/配置快照/引擎版本）。
                    return ReportCommand(stateDir, repoRoot, logDir, parsed);

                case "bundle":
                    // V3.29.127 Phase 3：导出复盘包 zip（默认不含媒体，--sanitize 脱敏绝对路径）。
                    return BundleCommand(stateDir, repoRoot, logDir, parsed);

                case "probe":
                    return ProbeCommand(parsed.Paths);

                case "preflight":
                    return PreflightCommand(stateDir, repoRoot, logDir, parsed.Paths, parsed.Mode,
                        parsed.Output, parsed.OutputMode, parsed.Flags.Contains("--json"));

                case "selftest":
                    // V3.29.16：CI 上 SKIP 等于没测。--strict-skip（或环境变量）把"判不了"当成失败。
                    return SelfTest.Run(stateDir, repoRoot, logDir, parsed.Flags.Contains("--engines"),
                        parsed.Flags.Contains("--keep"), parsed.WorkDir,
                        parsed.Flags.Contains("--strict-skip")
                        || string.Equals(Environment.GetEnvironmentVariable("FBE_SELFTEST_REQUIRE_NO_SKIP"), "1", StringComparison.Ordinal));

                case "tui":
                {
                    // V3.29.13：`fbe-queue <路径> -y` 是给计划任务用的，不能再开 TUI——
                    // 只要还需要人做一次选择（输出方式、混合确认、预检阻塞），面板就会一直挂在那儿等按键。
                    if (parsed.Yes && parsed.InitialPaths.Count > 0)
                    {
                        return RunHeadless(stateDir, repoRoot, logDir, parsed);
                    }

                    // `fbe-queue "D:\in"`（FR-11）：第一个词是路径 → 入队 + 弹预检卡，而不是"未知命令"。
                    // 已经有实例在跑时交给它（单写入者约定），否则自己开 TUI 并把路径带进去。
                    // V3.29.18：--overwrite / --replace-untracked 都是"这一次"的（不写默认设置），
                    // 所以带着路径起 TUI 时把它们做成一次性设置交给首次入队，而不是拒绝或静默忽略。
                    if ((parsed.Overwrite || parsed.ReplaceUntracked) && parsed.InitialPaths.Count == 0)
                    {
                        Console.Error.WriteLine("--overwrite / --replace-untracked 只作用于这一次入队建的批次：还没给路径，本次没有任何东西会被覆盖。");
                        Console.Error.WriteLine("要长期覆盖，请在 TUI 里按 F10 设置冲突策略；这里只是提示，TUI 仍会照常启动。");
                    }
                    if (parsed.GpuUtil is { IsEmpty: false } && parsed.InitialPaths.Count == 0)
                    {
                        // 与上面同口径：一次性开关必须有"这一次的入队"可挂，否则只是空转。
                        Console.Error.WriteLine("--gpu-util-* 只作用于这一次入队建的批次：还没给路径，本次没有任何东西会用到它。");
                        Console.Error.WriteLine("要长期开，请在 TUI 里按 F10 第 10/11 项设置。");
                    }
                    if (parsed.Thermal is { IsEmpty: false } && parsed.InitialPaths.Count == 0)
                    {
                        Console.Error.WriteLine("--thermal-* 只作用于这一次入队建的批次：还没给路径，本次没有任何东西会用到它。");
                        Console.Error.WriteLine("要长期开温控，请在 TUI 里按 F10 第 9 项设置。");
                    }
                    if (parsed.InitialPaths.Count > 0)
                    {
                        // V3.29.19：与 add 用同一份请求体，参数不再挑着传（以前 chunk/order/audio-fallback 会丢）。
                        var handoff = new QueueAddRequest(parsed.InitialPaths.ToArray(), parsed.Mode, parsed.Output,
                            parsed.OutputMode, parsed.ChunkSize, parsed.Overwrite, parsed.Order, parsed.AudioFallback,
                            parsed.Flags.Contains("--force-unstable"), parsed.ReplaceUntracked,
                            // V3.29.107：--gpu-util-* 也是"这一次"的，跟着信封一起交给运行中的实例
                            // （ManifestDir 保持原样不动：它有自己的切换口径）。
                            GpuUtil: parsed.GpuUtil,
                            // V3.29.109：--thermal-* 同样跟着信封过去
                            Thermal: parsed.Thermal);
                        if (TrySendToRunningInstance(stateDir, handoff) is { } remote)
                        {
                            Console.WriteLine(remote.Message);
                            WriteRemoteDiagnostics(remote);
                            if (parsed.GpuSample)
                            {
                                // 采样开关是"这一份进程"的，不能通过信封交给别人。
                                Console.Error.WriteLine("--gpu-sample 只对本次启动的实例生效：文件已交给正在运行的实例，那边没有开采样。");
                            }
                            Console.WriteLine(parsed.Yes
                                ? "已有队列实例在运行：文件已交给它；-y 只在本次新开的 TUI 里自动确认预检。"
                                : "已有队列实例在运行：文件已交给它（在那边的窗口里按 F5 开始）。");
                            return PipeProtocol.ExitCodeFor(remote);
                        }
                    }
                    return QueueTui.Run(stateDir, repoRoot, logDir, parsed.ChunkSize, parsed.Mode, parsed.Output, parsed.OutputMode,
                        parsed.Order, parsed.InitialPaths, parsed.Yes, parsed.AudioFallback,
                        new QueueTui.OneShotFlags(parsed.Overwrite, parsed.ReplaceUntracked), parsed.ManifestDir,
                        // V3.29.115：--gpu-sample 是"这一次会话"的，跟 TUI 一起进服务。
                        parsed.GpuSample ? GpuSamplerOptions.EnabledWith(parsed.GpuSampleDir) : null);
                }

                default:
                    return Usage($"未知命令：{command}");
            }
        }
        catch (QueueSchemaTooNewException ex)
        {
            // V3.29.23：更高版本的队列写的状态。降低版本读会把队列静默清空，所以直接拒绝并给出处置办法。
            Console.Error.WriteLine(ex.Message);
            Console.Error.WriteLine($"当前状态目录：{stateDir}");
            return 2;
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
    /// V3.29.107：`--gpu-util-*` 逐个解析时累加到同一个覆盖对象上（record 用 with 换新实例）。
    /// 抽成小函数是因为九个开关要共用"没给就先建一个空对象"这一步。
    /// </summary>
    private static void SetGpuUtil(ParsedArgs parsed, Func<GpuUtilOverride, GpuUtilOverride> mutate) =>
        parsed.GpuUtil = mutate(parsed.GpuUtil ?? GpuUtilOverride.None);

    /// <summary>V3.29.109：`--thermal-*` 的同类累加器。</summary>
    private static void SetThermal(ParsedArgs parsed, Func<ThermalOverride, ThermalOverride> mutate) =>
        parsed.Thermal = mutate(parsed.Thermal ?? ThermalOverride.None);

    /// <summary>
    /// 命令行解析（单独抽出来是为了自检能直接跑：不用起进程、不用建队列）。
    /// 设计目标是"三步就够"：
    ///   1. 干什么      —— 第一个词直接是模式名（video / movie / mmd / image / audio / mixed 及其别名）
    ///   2. 输出在哪    —— --out 目录，或 --here（输出到源目录，产物另起名）
    ///   3. 入队        —— fbe-queue movie "D:\in" --out "D:\Encoded"
    /// 第一个词是已存在的文件/目录时当路径处理，不会被误判成模式。
    /// </summary>
    public static ParsedArgs Parse(string[] args)
    {
        var parsed = new ParsedArgs();

        for (var i = 0; i < args.Length; i++)
        {
            var token = args[i];
            switch (token)
            {
                case "help":
                case "--help":
                case "-h":
                    parsed.Command = "help";
                    break;
                case "--state-dir":
                    if (i + 1 >= args.Length) return parsed.Fail("--state-dir 需要目录参数");
                    parsed.StateDir = args[++i];
                    break;
                case "--repo":
                    if (i + 1 >= args.Length) return parsed.Fail("--repo 需要目录参数");
                    parsed.RepoRoot = args[++i];
                    break;
                case "--log-dir":
                    if (i + 1 >= args.Length) return parsed.Fail("--log-dir 需要目录参数");
                    parsed.LogDir = args[++i];
                    break;
                case "--report-dir":
                {
                    // V3.29.127 Phase 3：RunReport 报告根（默认是状态目录同级 Reports）。
                    if (i + 1 >= args.Length) return parsed.Fail("--report-dir 需要目录参数");
                    try { parsed.ReportDir = Path.GetFullPath(args[++i]); }
                    catch (Exception ex) { return parsed.Fail($"--report-dir 不是有效路径：{ex.Message}"); }
                    break;
                }
                case "--report-location":
                {
                    // V3.29.129：报告位置模式 Central / SourceRoot / Custom（仅 report / bundle）。
                    if (i + 1 >= args.Length) return parsed.Fail("--report-location 需要模式参数：central / source-root / custom");
                    var locArg = args[++i];
                    var normalized = RunReportPaths.NormalizeLocation(locArg);
                    if (normalized is null) return parsed.Fail($"未知报告位置模式：{locArg}；可选 central / source-root / custom");
                    parsed.ReportLocation = normalized;
                    break;
                }
                case "--manifest-dir":
                {
                    // V3.29.53：换集中清单主目录。旧目录会进历史链（.legacy-dirs.txt），
                    // 换过之后旧位置里的清单仍然算数，不至于整批产物被判成无主。
                    if (i + 1 >= args.Length) return parsed.Fail("--manifest-dir 需要目录参数");
                    try { parsed.ManifestDir = Path.GetFullPath(args[++i]); }
                    catch (Exception ex) { return parsed.Fail($"--manifest-dir 不是有效路径：{ex.Message}"); }
                    break;
                }
                case "--mode":
                    if (i + 1 >= args.Length) return parsed.Fail("--mode 需要模式名");
                    var modeArg = args[++i];
                    if (Modes.Find(modeArg) is not { } presetArg)
                    {
                        return parsed.Fail($"未知模式：{modeArg}；可选 {Modes.Ids}");
                    }
                    parsed.Mode = presetArg.Id;
                    break;
                case "--output":
                case "--out":
                {
                    if (i + 1 >= args.Length) return parsed.Fail($"{token} 需要目录参数");
                    try
                    {
                        parsed.Output = Path.GetFullPath(args[++i]);
                    }
                    catch (Exception ex)
                    {
                        return parsed.Fail($"{token} 不是有效路径：{ex.Message}");
                    }
                    break;
                }
                case "--here":
                case "--same-dir":
                case "--source":
                    parsed.OutputMode = "source";
                    break;
                case "--overwrite":
                    // V3.29.18：一次性开关（见 OneShotOverrides）。以前它写默认设置，跑过一次就粘住。
                    parsed.Overwrite = true;
                    break;
                case "--replace-untracked":
                    // V3.29.17：替换"没有本工具清单的同名产物"。与 --overwrite 是两件事：
                    // --overwrite 只覆盖有清单的产物；这个开关才允许动"来路不明"的同名文件。
                    parsed.ReplaceUntracked = true;
                    break;
                case "--replace-source":
                case "--replace-original":
                    // 明确拒绝，而不是落到默认分支当未知参数吞掉：用户以为在替换原片，其实没有。
                    return parsed.Fail(
                        "--replace-source / --replace-original 不存在：本工具从不替换源文件。" +
                        "--here 是\"输出到源目录\"（产物另起名 <原名>.hevc.mp4，源文件只读）；" +
                        "--overwrite 只覆盖已有产物；--replace-untracked 也只替换没有清单的产物。" +
                        "真要替换原片，请自己处理源文件（本工具不提供这个动作）。");
                case "--yes":
                case "-y":
                    // 预检通过就直接开跑（有阻塞时仍然只弹卡，不绕过）。见 QueueTui 里的 autoYes。
                    parsed.Yes = true;
                    break;
                case "--audio-fallback":
                {
                    // P-001：只有"复制音频流不可解"时才有意义；默认 off，命令行不写就和以前一样。
                    if (i + 1 >= args.Length) return parsed.Fail("--audio-fallback 需要 off 或 reencode");
                    var fallbackArg = args[++i].Trim().ToLowerInvariant();
                    if (fallbackArg != "off" && fallbackArg != "reencode")
                    {
                        return parsed.Fail($"未知音频兜底取值：{fallbackArg}；可选 off / reencode");
                    }
                    parsed.AudioFallback = fallbackArg;
                    break;
                }
                // V3.29.107：GPU 利用率限载的一次性开关。范围与引擎的 ValidateRange 一一对应，
                // 越界在命令行就拒，而不是等派发时引擎 throw 让整批失败。
                case "--gpu-util-observe":
                    SetGpuUtil(parsed, g => g with { Observe = true });
                    break;
                case "--gpu-util-watchdog":
                    SetGpuUtil(parsed, g => g with { Watchdog = true });
                    break;
                case "--gpu-util-downshift":
                    SetGpuUtil(parsed, g => g with { Downshift = true });
                    break;
                case "--gpu-util-max-percent":
                case "--gpu-util-poll-seconds":
                case "--gpu-util-downshift-after-files":
                case "--gpu-util-downshift-qp-step":
                case "--gpu-util-downshift-crf-step":
                case "--gpu-util-downshift-max-steps":
                {
                    var (min, max, hint) = token switch
                    {
                        "--gpu-util-max-percent" => (50, 100, "越线阈值（百分比）"),
                        "--gpu-util-poll-seconds" => (15, 600, "采样间隔（秒）"),
                        "--gpu-util-downshift-after-files" => (1, 20, "连续多少个文件越线才降档"),
                        "--gpu-util-downshift-qp-step" => (1, 8, "每档 AMF QP 步长"),
                        "--gpu-util-downshift-crf-step" => (1, 8, "每档 x265 CRF 步长"),
                        _ => (1, 4, "最多降几档")
                    };
                    if (i + 1 >= args.Length) return parsed.Fail($"{token} 需要整数（{hint}，{min}~{max}）");
                    if (!int.TryParse(args[++i], out var gpuValue) || gpuValue < min || gpuValue > max)
                    {
                        return parsed.Fail($"{token} 必须是 {min}~{max} 的整数（{hint}），与引擎取值范围一致");
                    }
                    SetGpuUtil(parsed, g => token switch
                    {
                        "--gpu-util-max-percent" => g with { MaxPercent = gpuValue },
                        "--gpu-util-poll-seconds" => g with { PollSeconds = gpuValue },
                        "--gpu-util-downshift-after-files" => g with { AfterFiles = gpuValue },
                        "--gpu-util-downshift-qp-step" => g with { QpStep = gpuValue },
                        "--gpu-util-downshift-crf-step" => g with { CrfStep = gpuValue },
                        _ => g with { MaxSteps = gpuValue }
                    });
                    break;
                }
                // V3.29.109：温度保护的一次性开关。范围照引擎的 ValidateRange：MaxC/ResumeC 0~120
                // （0 在这里等于"不传"，要关就设默认设置或别开），1~120 对用户更有意义。
                case "--thermal-max-c":
                case "--thermal-resume-c":
                {
                    var (min, max, hint) = token == "--thermal-max-c"
                        ? (1, 120, "暂停阈值（℃）")
                        : (1, 120, "恢复温度（℃），低于阈值 5~10 ℃ 才不会来回抖");
                    if (i + 1 >= args.Length) return parsed.Fail($"{token} 需要整数（{hint}，{min}~{max}）");
                    if (!int.TryParse(args[++i], out var thermalC) || thermalC < min || thermalC > max)
                    {
                        return parsed.Fail($"{token} 必须是 {min}~{max} 的整数（{hint}），与引擎取值范围一致");
                    }
                    SetThermal(parsed, t => token == "--thermal-max-c" ? t with { MaxC = thermalC } : t with { ResumeC = thermalC });
                    break;
                }
                case "--thermal-watchdog":
                    SetThermal(parsed, t => t with { Watchdog = true });
                    break;
                case "--thermal-require-sensor":
                    SetThermal(parsed, t => t with { RequireSensor = true });
                    break;
                // V3.29.115：旁路 GPU 采样。与上面几组不同，这不是"本批的编码参数"，
                // 而是"这一次队列会话要不要记一条 GPU 时间线"，所以照样不写默认设置。
                case "--gpu-sample":
                    parsed.GpuSample = true;
                    break;
                case "--gpu-sample-dir":
                {
                    if (i + 1 >= args.Length) return parsed.Fail("--gpu-sample-dir 需要目录参数");
                    try
                    {
                        parsed.GpuSampleDir = Path.GetFullPath(args[++i]);
                    }
                    catch (Exception ex)
                    {
                        return parsed.Fail($"--gpu-sample-dir 不是有效路径：{ex.Message}");
                    }
                    // 给了目录就是明确要开：不要求用户再补一个 --gpu-sample（漏写就静默不采，很难发现）。
                    parsed.GpuSample = true;
                    break;
                }
                // history 的检索条件（V3.29.50）。时间按本地时间输入、这里换算成 UTC；
                // 只给日期的 --until 补到当天最后一刻，"截至 12-08"才真的包含 12-08 一整天。
                case "--status":
                    if (i + 1 >= args.Length) return parsed.Fail("--status 需要状态名，例如 SUCCESS 或 SKIPPED（逗号分隔多个；SKIPPED 命中所有 SKIPPED_*）");
                    parsed.HistoryStatus = args[++i];
                    break;
                case "--since":
                case "--until":
                {
                    if (i + 1 >= args.Length) return parsed.Fail($"{token} 需要时间，例如 2026-12-08 或 \"2026-12-08 18:30\"");
                    var rawTime = args[++i];
                    if (!TryParseHistoryTime(rawTime, out var utcTime, out var dateOnly))
                    {
                        return parsed.Fail($"看不懂的时间：{rawTime}；支持 yyyy-MM-dd、yyyy-MM-dd HH:mm、yyyy-MM-ddTHH:mm:ss（按本地时间理解）");
                    }
                    if (token == "--since") parsed.SinceUtc = utcTime;
                    else parsed.UntilUtc = dateOnly ? utcTime.AddDays(1).AddTicks(-1) : utcTime;
                    break;
                }
                case "--batch":
                    if (i + 1 >= args.Length) return parsed.Fail("--batch 需要批次 Id（可只给前几位）");
                    parsed.HistoryBatch = args[++i];
                    break;
                case "--kind":
                {
                    if (i + 1 >= args.Length) return parsed.Fail("--kind 需要 video / image / audio");
                    var kindArg = args[++i].Trim().ToLowerInvariant();
                    parsed.HistoryKind = kindArg switch
                    {
                        "video" or "视频" => MediaKind.Video,
                        "image" or "图片" => MediaKind.Image,
                        "audio" or "音频" => MediaKind.Audio,
                        _ => MediaKind.None
                    };
                    if (parsed.HistoryKind == MediaKind.None) return parsed.Fail($"未知媒体类型：{kindArg}；可选 video / image / audio");
                    break;
                }
                case "--limit":
                {
                    if (i + 1 >= args.Length) return parsed.Fail("--limit 需要条数");
                    if (!int.TryParse(args[++i], out var historyLimit) || historyLimit < 0)
                    {
                        return parsed.Fail("--limit 必须是不小于 0 的整数（0 = 不限）");
                    }
                    parsed.HistoryLimit = historyLimit;
                    break;
                }
                case "--order":
                {
                    if (i + 1 >= args.Length) return parsed.Fail("--order 需要 video-first 或 as-added");
                    var orderArg = args[++i].Trim().ToLowerInvariant();
                    if (orderArg != "video-first" && orderArg != "as-added")
                    {
                        return parsed.Fail($"未知顺序策略：{orderArg}；可选 video-first / as-added");
                    }
                    parsed.Order = orderArg;
                    break;
                }
                case "--chunk-size":
                {
                    if (i + 1 >= args.Length) return parsed.Fail("--chunk-size 需要整数参数");
                    if (!int.TryParse(args[++i], out var parsedChunk) || parsedChunk < 1 || parsedChunk > 500)
                    {
                        return parsed.Fail("--chunk-size 必须是 1~500 的整数");
                    }
                    parsed.ChunkSize = parsedChunk;
                    break;
                }
                case "--work":
                    if (i + 1 >= args.Length) return parsed.Fail("--work 需要目录参数");
                    parsed.WorkDir = args[++i];
                    break;
                // V3.29.57（§4.4）：Everything / 发送到菜单一次拖几百个文件时，命令行会被
                // CreateProcess 的 32767 字符上限截断。--list 从一个 UTF-8 文件读、--stdin 从管道读。
                case "--list":
                    if (i + 1 >= args.Length) return parsed.Fail("--list 需要文件参数（每行一个路径，UTF-8）");
                    parsed.ListFile = args[++i];
                    break;
                case "--stdin":
                    parsed.FromStdin = true;
                    break;
                // V3.29.19：只有这几个"纯开关"允许落进 Flags（以前任何带 - 的词都收，
                // `--overwite` 这种拼写错误会被静默吞掉，计划任务里就是"参数没生效但退出码 0"）。
                case "--force-unstable":
                case "--json":
                case "--engines":
                case "--keep":
                case "--strict-skip":
                case "--sanitize":
                    parsed.Flags.Add(token);
                    break;
                case "--":
                    // 之后的词一律当路径：这是"路径本身以 - 开头"的唯一可靠写法。
                    for (i++; i < args.Length; i++) parsed.Positional.Add(args[i]);
                    break;
                default:
                    if (token.StartsWith('-') && token.Length > 1)
                    {
                        return parsed.Fail(
                            $"未知选项：{token}；用 `fbe-queue help` 查看可用选项" +
                            "（路径以 - 开头时先写 -- 再接路径）。");
                    }
                    parsed.Positional.Add(token);
                    break;
            }
        }

        if (parsed.Error is not null) return parsed;
        if (parsed.Command == "help") return parsed;

        if (parsed.Output is not null && parsed.OutputMode == "source")
        {
            return parsed.Fail("--out 与 --here 只能选一个：要么指定输出根，要么输出到源目录（产物另起名）");
        }

        // V3.29.57：--list / --stdin 先读进 ExtraPaths，再走与位置参数同一套命令判定。
        // 顺序放在"位置参数为空 → tui"之前：`fbe-queue --list l.txt` 应当带着路径进 TUI，
        // 而不是开一个空面板。
        if (parsed.ListFile is not null)
        {
            if (!File.Exists(parsed.ListFile))
            {
                return parsed.Fail($"--list 的文件不存在：{parsed.ListFile}");
            }
            try
            {
                using var reader = new StreamReader(parsed.ListFile, Encoding.UTF8, detectEncodingFromByteOrderMarks: true);
                parsed.ExtraPaths.AddRange(ReadPathLines(reader));
            }
            catch (Exception ex)
            {
                return parsed.Fail($"读不了 --list 的文件：{parsed.ListFile}（{ex.Message}）");
            }
        }
        if (parsed.FromStdin)
        {
            parsed.ExtraPaths.AddRange(ReadPathLines(Console.In));
        }

        // V3.29.129：--report-dir / --sanitize 只属于 report / bundle；以前解析层全局接受，
// 其它命令会静默忽略它们（拼错命令也零提示）。在这里按最终命令拒绝。
        ParsedArgs ValidateReportOptions()
        {
            if (parsed.Error is not null) return parsed;
            if (parsed.ReportDir is not null && parsed.Command is not ("report" or "bundle"))
            {
                return parsed.Fail("--report-dir 只用于 report / bundle 命令");
            }
            if (parsed.ReportLocation is not null && parsed.Command is not ("report" or "bundle"))
            {
                return parsed.Fail("--report-location 只用于 report / bundle 命令");
            }
            if (parsed.ReportDir is not null && parsed.ReportLocation is not null and not "custom")
            {
                return parsed.Fail("--report-dir 只用于 --report-location custom");
            }
            if (parsed.Flags.Contains("--sanitize") && parsed.Command != "bundle")
            {
                return parsed.Fail("--sanitize 只用于 bundle 命令");
            }
            return parsed;
        }

        if (parsed.Positional.Count == 0)
        {
            parsed.Command = "tui";
            if (parsed.ExtraPaths.Count > 0)
            {
                parsed.InitialPaths.AddRange(parsed.ExtraPaths.Select(QuoteListPath));
            }
            return ValidateReportOptions();
        }

        var first = parsed.Positional[0];
        // V3.29.16：首词同时是模式名、后面还跟着别的参数时，模式优先。素材目录里叫 anime / movie /
        // photo / audio 的文件夹很常见，以前 File.Exists/Directory.Exists 抢在前面，`fbe-queue anime D:\x -y`
        // 会把模式丢掉、还把这个文件夹本身入队（计划任务里就是跑错东西）。
        // 只有一个词时仍是"已存在就是路径"（`fbe-queue video` 指那个文件夹），-y 的模式写法也要靠这里。
        var modePreset = Modes.Find(first);
        // 只有一个词时仍然是"已存在的路径优先"：`fbe-queue video` 指的就是当前目录里那个文件夹。
        if (modePreset is not null && parsed.Positional.Count <= 1 && (File.Exists(first) || Directory.Exists(first)))
        {
            modePreset = null;
        }
        // 第一个词是"已经存在的文件/目录" → 路径优先（FR-11）：入队、弹预检卡，由 TUI 接手。
        // 这一支以前会落到"未知命令"，用户拖进一个文件夹只能得到一句用法错误。
        // V3.29.127：report / bundle 是显式命令词，优先于"同名目录在场"（发布包解压目录里
        // 可能正好有个 bundle 目录，不能因此把 `fbe-queue bundle --sanitize` 吃成入队路径）。
        var firstLower = first.ToLowerInvariant();
        var explicitCommand = firstLower is "report" or "bundle";
        if (!explicitCommand && modePreset is null && (File.Exists(first) || Directory.Exists(first)))
        {
            parsed.Command = "tui";
            parsed.InitialPaths.AddRange(parsed.Positional);
            parsed.InitialPaths.AddRange(parsed.ExtraPaths.Select(QuoteListPath));
            return ValidateReportOptions();
        }

        if (modePreset is { } preset)
        {
            // 压制视频 → 模式 → 输出方式：第一个词就是模式
            parsed.Mode ??= preset.Id;
            // V3.29.15：模式在前的写法也要吃 -y。以前这里固定落到 add，`video <路径> -y`
            // 只建批次、打印一句"已新建"就退出 0，计划任务等于什么都没跑。
            // 有 -y 且有路径时并入"路径优先"那一支，由 tui 分支转 RunHeadless。
            if (parsed.Yes && parsed.Positional.Count > 1)
            {
                parsed.Command = "tui";
                parsed.InitialPaths.AddRange(parsed.Positional.Skip(1));
                parsed.InitialPaths.AddRange(parsed.ExtraPaths.Select(QuoteListPath));
                return ValidateReportOptions();
            }
            parsed.Command = "add";
            parsed.Paths.AddRange(parsed.Positional.Skip(1));
            parsed.Paths.AddRange(parsed.ExtraPaths.Select(QuoteListPath));
            return parsed;
        }

        parsed.Command = first.ToLowerInvariant();
        parsed.Paths.AddRange(parsed.Positional.Skip(1));
        parsed.Paths.AddRange(parsed.ExtraPaths.Select(QuoteListPath));
        return ValidateReportOptions();
    }

    /// <summary>
    /// 清单里的一行就是一条完整路径（V3.29.57）。下游每条通道（add / preflight / tui 首发）
    /// 都会先过 <see cref="MediaKinds.SplitInputLine(string)"/> —— 那一层为了处理拖进来的多路径
    /// 粘贴还要按空格拆，带空格或方括号的路径会被拆成几段不存在的路径。所以这里补上引号，
    /// 让它整段穿过去（SplitInputLine 的整行/引号分支都不会再动它）。
    /// </summary>
    internal static string QuoteListPath(string path)
    {
        var text = path.Trim();
        if (text.IndexOfAny(new[] { ' ', '\t' }) < 0) return text;
        return "\"" + text.Trim('"') + "\"";
    }

    /// <summary>
    /// 每行一个路径（V3.29.57，§4.4）：空行与 <c>#</c> 开头的行跳过，行尾多余空白去掉，
    /// 不加引号——Everything 的"复制完整路径"就是这个形状。认引号是粘贴那条通道的事。
    /// </summary>
    internal static List<string> ReadPathLines(TextReader reader)
    {
        var result = new List<string>();
        string? line;
        while ((line = reader.ReadLine()) is not null)
        {
            var text = line.Trim();
            if (text.Length == 0 || text[0] == '#') continue;
            result.Add(text);
        }
        return result;
    }

    /// <summary>命令行解析结果。Paths 只放命令参数，模式名已被摘出去。</summary>
    public sealed class ParsedArgs
    {
        public string? StateDir { get; set; }
        public string? RepoRoot { get; set; }
        public string? LogDir { get; set; }

        /// <summary>集中清单主目录（V3.29.53）；null = 沿用快照里解析过的那一个。</summary>
        public string? ManifestDir { get; set; }
        public string? Mode { get; set; }
        public string? Output { get; set; }

        /// <summary>V3.29.127 Phase 3：report / bundle 的报告根；null = 状态目录同级 Reports。</summary>
        public string? ReportDir { get; set; }

        /// <summary>V3.29.129：报告位置模式 central / source-root / custom；null = 用 report-location.json 持久化值或默认 central。</summary>
        public string? ReportLocation { get; set; }

        /// <summary>"source" = 产物写在源文件旁；null = 未指定（沿用默认设置）。</summary>
        public string? OutputMode { get; set; }

        public int? ChunkSize { get; set; }

        /// <summary>组间派发顺序（video-first / as-added）；null = 沿用默认设置。</summary>
        public string? Order { get; set; }
        public string? WorkDir { get; set; }
        public string Command { get; set; } = "tui";

        /// <summary>`fbe-queue "D:\in"` 这种"第一个词就是路径"的写法：路径带进 TUI 直接入队（FR-11）。</summary>
        public List<string> InitialPaths { get; } = new();

        /// <summary>--list / --stdin 读进来的路径（V3.29.57）：与位置参数合并后一起入队。</summary>
        public List<string> ExtraPaths { get; } = new();

        /// <summary>--list 的清单文件（每行一个路径，UTF-8）。</summary>
        public string? ListFile { get; set; }

        /// <summary>--stdin：从标准输入读路径列表。</summary>
        public bool FromStdin { get; set; }

        /// <summary>
        /// -y / --yes：无人值守执行（FR-14，V3.29.13 起有路径时不再开 TUI）。
        /// 入队 → 预检 → 开跑 → 等跑完，按结果给退出码；需要人做决定时直接失败退出。
        /// </summary>
        public bool Yes { get; set; }
        /// <summary>P-001：off（默认）/ reencode。只写默认设置，建批时冻结。</summary>
        public string? AudioFallback { get; set; }

        /// <summary>
        /// V3.29.17：--replace-untracked。源文件旁模式下允许替换"没有本工具清单的同名产物"。
        /// 一次性开关：不写默认设置，只影响这次 add / -y 建的批次。
        /// </summary>
        public bool ReplaceUntracked { get; set; }

        /// <summary>
        /// V3.29.18：--overwrite。同样是一次性开关：只进这次入队建的批次，不写默认设置
        /// （长期覆盖请在 TUI 里按 F10 设置冲突策略）。
        /// </summary>
        public bool Overwrite { get; set; }

        /// <summary>
        /// V3.29.107：GPU 利用率限载的一次性开关（`--gpu-util-*`）。以前只有 F10 能设，
        /// 计划任务/脚本想跑"只观测"或"越线降档"就得先有人在 TUI 里点一次。
        /// 与 --overwrite 同一口径：只进这次入队建的批次，不写默认设置。
        /// </summary>
        public GpuUtilOverride? GpuUtil { get; set; }

        /// <summary>
        /// V3.29.109：温度保护的一次性开关（`--thermal-*`）。与 GPU 利用率那组同一口径：
        /// 只进这次入队建的批次，不写默认设置；数值缺省一律"不传"，交给引擎默认。
        /// </summary>
        public ThermalOverride? Thermal { get; set; }

        /// <summary>
        /// V3.29.115：旁路 GPU 采样开关（`--gpu-sample`）。只活在这一次运行里：不写快照、
        /// 不进清单——它跟的是"整个队列会话"，不是某一份编码参数。
        /// </summary>
        public bool GpuSample { get; set; }

        /// <summary>V3.29.115：采样 CSV 落盘目录。给了目录就等于要开采样（不必再写 --gpu-sample）。</summary>
        public string? GpuSampleDir { get; set; }

        public List<string> Positional { get; } = new();
        public List<string> Paths { get; } = new();
        public List<string> Flags { get; } = new();
        public string? Error { get; set; }

        // history 检索条件（V3.29.50）：只在 history 命令里用，其它命令忽略。
        public string? HistoryStatus { get; set; }
        public string? HistoryBatch { get; set; }
        public MediaKind? HistoryKind { get; set; }
        public int? HistoryLimit { get; set; }
        public DateTime? SinceUtc { get; set; }
        public DateTime? UntilUtc { get; set; }

        internal ParsedArgs Fail(string message)
        {
            Error = message;
            return this;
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

    /// <summary>
    /// 预检（V3.29.0 FR-1）：先给"能不能跑、要跑多久、有几个会被跳过"，再决定要不要开跑。
    /// 退出码：0 可以跑 / 1 有阻塞 / 2 用法错。--json 给机读，TUI 与脚本读同一份。
    /// </summary>
    private static int PreflightCommand(string stateDir, string repoRoot, string logDir, List<string> paths,
        string? mode, string? output, string? outputMode, bool json)
    {
        var inputs = new List<string>();
        foreach (var p in paths) inputs.AddRange(MediaKinds.SplitInputLine(p));

        // "preflight movie <路径>"：第一个位置参数是模式名时当风格用（和 add 的写法一致）。
        var styleId = mode;
        if (styleId is null && inputs.Count > 1 && Modes.Find(inputs[0]) is { } preset
            && !File.Exists(inputs[0]) && !Directory.Exists(inputs[0]))
        {
            styleId = preset.Id;
            inputs.RemoveAt(0);
        }

        if (inputs.Count == 0)
        {
            Console.Error.WriteLine("用法：fbe-queue preflight [模式] <路径...> [--out <目录> | --here] [--json]");
            Console.Error.WriteLine($"可用模式：{Modes.Ids}");
            return 2;
        }

        var store = new QueueStore(stateDir);
        var settings = store.Load().Defaults.Clone();
        if (styleId is not null)
        {
            if (Modes.Find(styleId) is not { } chosen)
            {
                Console.Error.WriteLine($"未知模式：{styleId}；可选 {Modes.Ids}");
                return 2;
            }
            chosen.Apply(settings);
            styleId = chosen.Id;
        }

        if (outputMode == "source") OutputSettings.UseSource(settings);
        else if (output is not null) OutputSettings.UseExternal(settings, output);

        var service = new PreflightService(store, repoRoot, logDir)
        {
            // V3.29.55（§4.6）：主版本不同就不给"能跑"的计划，次版本不同进 Warnings。
            PackVersion = PackVersion.Compare(repoRoot, AppVersion)
        };
        var report = service.Run(inputs, new PreflightOptions
        {
            Settings = settings,
            StyleId = styleId ?? settings.Mode,
            Recursive = settings.Recursive
        });

        if (json) WritePreflightJson(settings, report);
        else WritePreflightText(settings, report);

        return report.Ok ? 0 : 1;
    }

    private static void WritePreflightText(BatchSettings settings, PreflightReport report)
    {
        Console.WriteLine($"预检 · {Modes.Describe(report.StyleId)}");
        Console.WriteLine($"  输出  {OutputModeText(settings)}");

        var counts = new List<string>();
        if (report.VideoCount > 0) counts.Add($"{report.VideoCount} 个视频");
        if (report.ImageCount > 0) counts.Add($"{report.ImageCount} 个图片（未预检）");
        if (report.AudioCount > 0) counts.Add($"{report.AudioCount} 个音频（未预检）");
        Console.WriteLine($"  文件  {(counts.Count == 0 ? "0 个可处理文件" : string.Join(" / ", counts))}");

        if (report.VideoCount > 0)
        {
            Console.WriteLine($"  编码  GPU(AMF) {report.GpuCount} · CPU(x265) {report.CpuCount} · 跳过 {report.SkipCount}"
                              + (report.UnknownEncoderCount > 0 ? $" · 未知 {report.UnknownEncoderCount}" : ""));
            Console.WriteLine($"  源大小 {FormatBytes(report.SourceBytes)}");
            if (report.EstimatedSeconds > 0)
            {
                Console.WriteLine($"  预计耗时 约 {FormatDuration(report.EstimatedSeconds)}（{report.EstimateBasis}）");
            }

            var skips = report.Files
                .Where(f => f.Kind == MediaKind.Video && f.PredictedSkip)
                .GroupBy(f => f.SkipReason ?? f.Status)
                .OrderByDescending(g => g.Count())
                .ToList();
            foreach (var skip in skips)
            {
                Console.WriteLine($"  跳过  {skip.Key} × {skip.Count()}");
            }
        }

        if (report.Rejected.Count > 0)
        {
            Console.WriteLine($"  未收  {report.Rejected.Count} 个（{string.Join("、", report.Rejected.Take(3).Select(ShortName))}"
                              + (report.Rejected.Count > 3 ? "…" : "") + "，明细见 --json）");
        }

        if (report.Warnings.Count > 0)
        {
            Console.WriteLine("  警告");
            foreach (var warning in report.Warnings.Take(6)) Console.WriteLine($"    - {warning}");
            if (report.Warnings.Count > 6) Console.WriteLine($"    … 另有 {report.Warnings.Count - 6} 条");
        }

        if (report.PlanUnavailable.Count > 0)
        {
            Console.WriteLine("  计划不可用（不阻断开始：统计与估时不完整）");
            foreach (var item in report.PlanUnavailable.Take(3)) Console.WriteLine($"    ! {item}");
            if (report.PlanUnavailable.Count > 3) Console.WriteLine($"    … 另有 {report.PlanUnavailable.Count - 3} 条");
        }

        if (report.Blocking.Count > 0)
        {
            Console.WriteLine("  阻塞");
            foreach (var blocking in report.Blocking) Console.WriteLine($"    ! {blocking}");
            Console.WriteLine("结论：先处理上面几项再开跑。");
            return;
        }

        Console.WriteLine(report.PlanComplete
            ? "结论：可以开跑（TUI 里 Enter / F5）。"
            : "结论：可以开跑，但预检计划不完整——编码器分流与耗时会按请求参数走，界面上的统计与估时不可信。");
    }

    private static void WritePreflightJson(BatchSettings settings, PreflightReport report)
    {
        var payload = new
        {
            ok = report.Ok,
            style = report.StyleId,
            outputMode = settings.OutputMode,
            outputRoot = settings.OutputRoot,
            counts = new
            {
                video = report.VideoCount,
                image = report.ImageCount,
                audio = report.AudioCount,
                gpu = report.GpuCount,
                cpu = report.CpuCount,
                skipped = report.SkipCount,
                unknownEncoder = report.UnknownEncoderCount
            },
            sourceBytes = report.SourceBytes,
            estimatedSeconds = Math.Round(report.EstimatedSeconds, 1),
            estimateBasis = report.EstimateBasis,
            rejectedCount = report.Rejected.Count,
            rejected = report.Rejected,
            warnings = report.Warnings,
            blocking = report.Blocking,
            planComplete = report.PlanComplete,
            planUnavailable = report.PlanUnavailable,
            files = report.Files.Select(f => new
            {
                path = f.Path,
                kind = f.Kind.ToString().ToLowerInvariant(),
                status = f.Status,
                skipReason = f.SkipReason,
                plannedEncoder = f.PlannedEncoder,
                sourceBytes = f.SourceBytes,
                durationSeconds = f.DurationSeconds,
                pixelFormat = f.PixelFormat,
                resolutionClass = f.ResolutionClass
            })
        };

        var options = new JsonSerializerOptions
        {
            WriteIndented = true,
            Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping
        };
        Console.WriteLine(JsonSerializer.Serialize(payload, options));
    }

    private static string ShortName(string path)
    {
        try { return Path.GetFileName(path.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar)); }
        catch { return path; }
    }

    private static string FormatBytes(long bytes)
    {
        if (bytes <= 0) return "0 B";
        string[] units = { "B", "KB", "MB", "GB", "TB" };
        double value = bytes;
        var unit = 0;
        while (value >= 1024 && unit < units.Length - 1) { value /= 1024; unit++; }
        return unit == 0 ? $"{bytes} B" : $"{value:0.##} {units[unit]}";
    }

    private static string FormatDuration(double seconds)
    {
        var span = TimeSpan.FromSeconds(Math.Max(0, seconds));
        if (span.TotalHours >= 1) return $"{(int)span.TotalHours} 小时 {span.Minutes} 分";
        if (span.TotalMinutes >= 1) return $"{(int)span.TotalMinutes} 分 {span.Seconds} 秒";
        return $"{span.Seconds} 秒";
    }

    /// <summary>
    /// history 命令（V3.29.50）：把快照摊成"已处理文件"列表，按条件过滤后打印表格或 JSON。
    /// 只读队列状态目录，不跑引擎、不碰媒体文件——批次正在跑时也能查（已完成的段已经在快照里）。
    /// </summary>
    private static int HistoryCommand(string stateDir, ParsedArgs parsed)
    {
        var store = new QueueStore(stateDir);
        var snapshot = store.Load();
        var query = new HistoryQuery
        {
            Keyword = parsed.Paths.Count > 0 ? string.Join(" ", parsed.Paths) : null,
            BatchId = parsed.HistoryBatch,
            Kind = parsed.HistoryKind,
            Mode = parsed.Mode,
            SinceUtc = parsed.SinceUtc,
            UntilUtc = parsed.UntilUtc,
            Limit = parsed.HistoryLimit ?? 300
        };
        foreach (var token in HistoryIndex.SplitStatuses(parsed.HistoryStatus)) query.Statuses.Add(token);

        var entries = HistoryIndex.Collect(snapshot, query);

        if (parsed.Flags.Contains("--json"))
        {
            // 机器接口：字段名 camelCase、时间 ISO-8601（UTC），缺的字节数就给 null，不填 0 冒充"量过"。
            var payload = entries.Select(e => new
            {
                batchId = e.BatchId,
                batchCreatedUtc = e.BatchCreatedUtc.ToString("O"),
                segmentId = e.SegmentId,
                attempt = e.Attempt,
                kind = e.Kind.ToString(),
                mode = e.Mode,
                status = e.Status,
                state = e.State.ToString(),
                inputs = e.Inputs,
                output = e.OutputPath,
                sourceBytes = e.SourceBytes,
                outputBytes = e.OutputBytes,
                ratioPercent = e.RatioPercent is { } ratio ? Math.Round(ratio, 1) : (double?)null,
                startedUtc = e.StartedUtc?.ToString("O"),
                finishedUtc = e.FinishedUtc?.ToString("O"),
                seconds = e.Seconds is { } seconds ? Math.Round(seconds, 1) : (double?)null,
                note = e.Note
            }).ToList();
            var options = new JsonSerializerOptions
            {
                WriteIndented = true,
                Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
                DefaultIgnoreCondition = System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull
            };
            Console.WriteLine(JsonSerializer.Serialize(payload, options));
            return 0;
        }

        if (entries.Count == 0)
        {
            Console.WriteLine("没有匹配的已处理文件。");
            Console.WriteLine("  范围：当前批次 + 最近 30 个历史批次（更早的批次连 jobs 文件都被保留策略清掉了）。");
            Console.WriteLine("  看全部：fbe-queue history    按状态：--status SKIPPED    按路径：fbe-queue history \"关键字\"");
            return 0;
        }

        // 窄终端先砍"批次/耗时"，再把文件列收窄；路径是这张表的主角，不能被挤没。
        var width = 120;
        try { if (Console.WindowWidth > 0) width = Console.WindowWidth; } catch { /* 重定向时拿不到宽度 */ }
        var showBatch = width >= 120;

        var header = showBatch
            ? $"{"时间",-19}  {"类型",-4}  {"状态",-20}  {"源 → 产物",-24}  {"耗时",-6}  {"批次",-8}  文件"
            : $"{"时间",-19}  {"类型",-4}  {"状态",-20}  {"源 → 产物",-24}  {"耗时",-6}  文件";
        Console.WriteLine(header);
        var used = showBatch ? 19 + 2 + 4 + 2 + 20 + 2 + 24 + 2 + 6 + 2 + 8 + 2 : 19 + 2 + 4 + 2 + 20 + 2 + 24 + 2 + 6 + 2;
        var nameWidth = Math.Max(12, width - used);

        foreach (var entry in entries)
        {
            var at = entry.EffectiveUtc.ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss");
            var kind = MediaKinds.KindLabel(entry.Kind);
            var status = Clip(entry.Status, 20);
            // 体积列用紧凑写法（去掉单位前的空格）：24 列里要同时放下"源 → 产物"和百分比。
            var size = entry.SourceBytes is { } src && entry.OutputBytes is { } dst
                ? $"{FormatBytesCompact(src)}→{FormatBytesCompact(dst)}" + (entry.RatioPercent is { } r ? $" {r:0}%" : "")
                : "—";
            var took = entry.Seconds is { } sec ? $"{sec:0}s" : "—";
            var name = entry.DisplayName;
            // 说明与状态重复时不再抄一遍（SKIPPED_* 的 SkipReason 往往就是状态本身）。
            if (!string.IsNullOrWhiteSpace(entry.Note)
                && !string.Equals(entry.Note.Trim(), entry.Status, StringComparison.OrdinalIgnoreCase))
            {
                name += $"  （{Clip(entry.Note.Trim(), 40)}）";
            }
            name = Clip(name, nameWidth);
            var row = showBatch
                ? $"{at,-19}  {kind,-4}  {status,-20}  {Clip(size, 24),-24}  {took,-6}  {entry.BatchId[..Math.Min(8, entry.BatchId.Length)],-8}  {name}"
                : $"{at,-19}  {kind,-4}  {status,-20}  {Clip(size, 24),-24}  {took,-6}  {name}";
            Console.WriteLine(row);
        }

        Console.WriteLine();
        Console.WriteLine($"共 {entries.Count} 条" + (entries.Count >= (parsed.HistoryLimit ?? 300) ? "（已达 --limit，可能还有更早的：加 --limit 0 看全部）" : "") +
                          "；范围 = 当前批次 + 最近 30 个历史批次。");
        return 0;
    }

    /// <summary>
    /// V3.29.127 Phase 3：report 命令。只读状态快照，不跑引擎；可在批次运行中或结束后按需重生成报告。
    /// </summary>
    private static int ReportCommand(string stateDir, string repoRoot, string logDir, ParsedArgs parsed)
    {
        var store = new QueueStore(stateDir);
        var snapshot = store.Load();
        var key = parsed.Paths.Count > 0 ? parsed.Paths[0] : null;
        var batch = ResolveReportBatch(snapshot, key);
        if (batch is null)
        {
            Console.Error.WriteLine(string.IsNullOrWhiteSpace(key) ? "没有可生成报告的批次。" : $"找不到批次：{key}");
            return 1;
        }
        var (reportMode, reportRoot, reportWarning) = ResolveAndPersistReportLocation(store, snapshot, stateDir, parsed);
        if (reportWarning is not null) Console.Error.WriteLine("提示：" + reportWarning);
        var options = new RunReportOptions
        {
            ReportRoot = reportRoot,
            ReportLocation = reportMode,
            QueueId = snapshot.QueueId,
            AppVersion = AppVersion,
            LogDirectory = logDir,
            EventsPath = store.EventsPath,
            JobsDirectory = store.JobsDir,
            StateDirectory = stateDir,
            ProbeEngines = true
        };
        var result = RunReportWriter.Write(snapshot, batch, options);
        if (!result.Ok)
        {
            Console.Error.WriteLine("生成报告失败：" + (result.Error ?? "未知错误"));
            return 1;
        }
        if (parsed.Flags.Contains("--json"))
        {
            WriteReportJson(new Dictionary<string, object?>
            {
                ["ok"] = true,
                ["runId"] = result.RunId,
                ["reportDirectory"] = result.ReportDirectory,
                ["files"] = result.Files,
                ["warnings"] = result.Warnings
            });
            return 0;
        }
        Console.WriteLine($"报告已生成：{result.ReportDirectory}");
        Console.WriteLine($"  RunId：{result.RunId}");
        Console.WriteLine($"  文件：{string.Join("、", result.Files)}" + "（另含 logs/ 与 manifests/ 副本）");
        if (result.Warnings.Count > 0)
        {
            Console.WriteLine($"  提示：{string.Join("；", result.Warnings)}");
        }
        Console.WriteLine($"  导出复盘包：fbe-queue bundle {result.RunId} --report-dir \"{reportRoot}\"");
        return 0;
    }

    /// <summary>
    /// V3.29.127 Phase 3：bundle 命令。先重生成报告到报告目录，再导出 Review Bundle zip；
    /// --sanitize 将报告/日志/清单中的绝对路径替换成 &lt;abs&gt;/文件名。
    /// </summary>
    private static int BundleCommand(string stateDir, string repoRoot, string logDir, ParsedArgs parsed)
    {
        var store = new QueueStore(stateDir);
        var snapshot = store.Load();
        var key = parsed.Paths.Count > 0 ? parsed.Paths[0] : null;
        var batch = ResolveReportBatch(snapshot, key);
        if (batch is null)
        {
            Console.Error.WriteLine(string.IsNullOrWhiteSpace(key) ? "没有可导出复盘包的批次。" : $"找不到批次：{key}");
            return 1;
        }
        var (reportMode, reportRoot, reportWarning) = ResolveAndPersistReportLocation(store, snapshot, stateDir, parsed);
        if (reportWarning is not null) Console.Error.WriteLine("提示：" + reportWarning);
        var options = new RunReportOptions
        {
            ReportRoot = reportRoot,
            ReportLocation = reportMode,
            QueueId = snapshot.QueueId,
            AppVersion = AppVersion,
            LogDirectory = logDir,
            EventsPath = store.EventsPath,
            JobsDirectory = store.JobsDir,
            StateDirectory = stateDir,
            ProbeEngines = true
        };
        var report = RunReportWriter.Write(snapshot, batch, options);
        if (!report.Ok)
        {
            Console.Error.WriteLine("生成报告失败：" + (report.Error ?? "未知错误"));
            return 1;
        }
        var defaultName = "review-bundle-" + RunReportPaths.SafeRunId(report.RunId) + ".zip";
        string zipPath;
        if (string.IsNullOrWhiteSpace(parsed.Output))
        {
            zipPath = Path.Combine(report.ReportDirectory, defaultName);
        }
        else if (!string.Equals(Path.GetExtension(parsed.Output), ".zip", StringComparison.OrdinalIgnoreCase))
        {
            zipPath = Path.Combine(parsed.Output!, defaultName);
        }
        else
        {
            zipPath = parsed.Output!;
        }
        var sanitize = parsed.Flags.Contains("--sanitize");
        var bundle = ReviewBundleExporter.Export(report.ReportDirectory, zipPath, sanitize);
        if (!bundle.Ok)
        {
            Console.Error.WriteLine("导出复盘包失败：" + (bundle.Error ?? "未知错误"));
            return 1;
        }
        if (parsed.Flags.Contains("--json"))
        {
            WriteReportJson(new Dictionary<string, object?>
            {
                ["ok"] = true,
                ["runId"] = report.RunId,
                ["reportDirectory"] = report.ReportDirectory,
                ["zipPath"] = bundle.ZipPath,
                ["bytes"] = bundle.Bytes,
                ["entryCount"] = bundle.EntryCount,
                ["sanitized"] = bundle.Sanitized,
                ["entries"] = bundle.Entries
            });
            return 0;
        }
        Console.WriteLine($"复盘包已导出：{bundle.ZipPath}");
        Console.WriteLine($"  RunId：{report.RunId}；条目：{bundle.EntryCount}；大小：{FormatBytes(bundle.Bytes)}；脱敏：{(bundle.Sanitized ? "是" : "否")}");
        Console.WriteLine($"  报告目录：{report.ReportDirectory}");
        return 0;
    }

    /// <summary>V3.29.129：解析 report/bundle 的报告位置；命令行显式给了 --report-location / --report-dir 时写入 report-location.json 持久化（不碰 queue-v1.json，避免与运行中实例抢写快照）。</summary>
    private static (string Mode, string Root, string? Warning) ResolveAndPersistReportLocation(
        QueueStore store, QueueSnapshot snapshot, string stateDir, ParsedArgs parsed)
    {
        var resolved = RunReportPaths.Resolve(stateDir, parsed.ReportLocation, parsed.ReportDir);
        if (parsed.ReportLocation is not null || parsed.ReportDir is not null)
        {
            var persisted = RunReportPaths.LoadConfig(stateDir);
            var changed = !string.Equals(persisted.ReportLocation, resolved.Mode, StringComparison.OrdinalIgnoreCase)
                || (resolved.Mode == "custom" && !string.Equals(persisted.ReportDirectory, resolved.Root, StringComparison.OrdinalIgnoreCase));
            if (changed)
            {
                try
                {
                    RunReportPaths.SaveConfig(stateDir, resolved.Mode, resolved.Mode == "custom" ? resolved.Root : persisted.ReportDirectory);
                }
                catch (Exception ex)
                {
                    resolved.Warning = $"保存报告位置设置失败（{ex.Message}）；本次仍按所选位置生成";
                }
            }
        }
        return resolved;
    }

    private static Batch? ResolveReportBatch(QueueSnapshot snapshot, string? key)
    {
        if (string.IsNullOrWhiteSpace(key))
        {
            return snapshot.CurrentBatch ?? snapshot.History.FirstOrDefault();
        }
        var trimmed = key.Trim();
        if (snapshot.CurrentBatch is { } current && current.Id.StartsWith(trimmed, StringComparison.OrdinalIgnoreCase))
        {
            return current;
        }
        return snapshot.History.FirstOrDefault(b => b.Id.StartsWith(trimmed, StringComparison.OrdinalIgnoreCase));
    }

    private static void WriteReportJson(Dictionary<string, object?> payload)
    {
        var options = new JsonSerializerOptions
        {
            WriteIndented = true,
            Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
            DefaultIgnoreCondition = System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull
        };
        Console.WriteLine(JsonSerializer.Serialize(payload, options));
    }

    /// <summary>紧凑体积：FormatBytes 的 "976.56 KB" → "976.56KB"，给窄表格省两列。</summary>
    private static string FormatBytesCompact(long bytes) => FormatBytes(bytes).Replace(" ", "");

    /// <summary>按显示宽度截断（中文按 2 列算不好精确，这里按字符数截，只求不撑破列）。</summary>
    private static string Clip(string text, int width)
    {
        if (width <= 1 || text.Length <= width) return text;
        return text[..(width - 1)] + "…";
    }

    /// <summary>
    /// history 的 --since / --until 解析（V3.29.50）：只认明确格式，认不出就报用法错——猜时间比报错更坏。
    /// 输入按本地时间理解，换 UTC 存进查询；只给日期的形态要告诉调用方，--until 好补到当天最后一刻。
    /// </summary>
    private static bool TryParseHistoryTime(string text, out DateTime utc, out bool dateOnly)
    {
        utc = default;
        dateOnly = false;
        var trimmed = text.Trim();
        var formats = new[]
        {
            "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd",
            "yyyy-MM-ddTHH:mm:ss", "yyyy-MM-ddTHH:mm"
        };
        if (!DateTime.TryParseExact(trimmed, formats, CultureInfo.InvariantCulture, DateTimeStyles.None, out var local))
        {
            return false;
        }
        dateOnly = trimmed.Length == 10;
        utc = DateTime.SpecifyKind(local, DateTimeKind.Local).ToUniversalTime();
        return true;
    }

    private static int Usage(string? error = null)
    {
        if (error is not null) Console.Error.WriteLine(error);
        Console.WriteLine($"""
            fbe-queue — FFmpeg Batch Encoder 队列前端 {Program.AppVersion}

            三步就够：干什么（模式）→ 输出在哪（输出方式）→ 入队
              fbe-queue movie "D:\in" --out "D:\Encoded"    视频·电影，产物镜像到输出根
              fbe-queue video "D:\in" --here                视频·实拍，输出到源目录（产物另起名，源文件不动）
              fbe-queue image "D:\pics" --out "D:\Out"      图片·照片
              fbe-queue "D:\in"                             第一个词是路径也行：入队 → 预检卡 → Enter 开跑
              fbe-queue "D:\in" -y                          无人值守：入队 → 预检 → 开跑 → 等跑完再退出（不弹界面）
              fbe-queue                                      启动 TUI：F6 选模式 → F10 选输出方式 → Enter 加文件

            命令：
              fbe-queue                          启动 TUI（常驻队列；把文件/文件夹拖到终端窗口即粘贴路径）
              fbe-queue <模式> <路径...>          等价于 add，并把模式一起定下（见下）
              fbe-queue add <路径...>             入队，沿用上次的模式与输出方式
              fbe-queue status                    队列摘要（含模式与输出方式）
              fbe-queue history [关键字] [--status 状态] [--since 时间] [--until 时间]
                                [--batch 前缀] [--kind video|image|audio] [--mode 模式] [--limit N] [--json]
                                                  已处理文件列表：当前批次 + 最近 30 个历史批次里的终态段，
                                                  一个段一行（图片分块会显示"首个 等 N 个文件"）；
                                                  关键字匹配输入/输出路径（不区分大小写）或批次号前缀
              fbe-queue report [批次前缀] [--report-location central|source-root|custom]
                                [--report-dir <目录>] [--json]
                                                  生成/重生成 RunReport（摘要、jobs.csv、events.jsonl、
                                                  配置快照、引擎版本、日志与清单副本）；默认输出到
                                                  状态目录同级 Reports\<RunId>\；--report-location
                                                  source-root 另在源根 _ffmpeg-reports\<RunId>\ 拷一份副本，
                                                  custom 用 --report-dir 作报告根；显式给的模式/目录会写回
                                                  写回 report-location.json 持久化；批次前缀省略=当前或最新批次
              fbe-queue bundle [批次前缀] [--out <zip或目录>] [--sanitize]
                                [--report-location central|source-root|custom] [--report-dir <目录>] [--json]
                                                  导出 Review Bundle 复盘包 zip（先重生成报告；不含媒体文件）；
                                                  --sanitize 把绝对路径替换成 <abs>/文件名
              fbe-queue preflight [模式] <路径...> [--out <目录> | --here] [--json]
                                                  预检：分流几个、跳过几个、源大小、预计耗时；
                                                  退出码 0 可跑 / 1 有阻塞 / 2 用法错
              fbe-queue probe <目录...>           只测这些目录能不能写（门禁用的同一套探针）
              fbe-queue selftest [--engines] [--keep] [--strict-skip] [--work <目录>]
                                                  验收自检（--engines 用真实引擎跑端到端；
                                                  --keep 保留工作目录，--strict-skip 把 SKIP 当失败）
              fbe-queue help                     打印本页（--help / -h 同义）

            模式（Id 与短名都能敲；TUI 里 F6 是列表选择，不再是盲循环）：
              video        （live / 实拍）    视频 · 实拍，收益门槛 5%
              video-movie  （movie / 电影）   视频 · 电影，AMF QP 22/24
              video-anime  （anime / 动漫）   视频 · 动漫，沿用 movie 的 profile 与 22/24（已由 VMAF 扫描定稿）
              video-anime-archive（anime-archive / 动漫归档）
                                              视频 · 动漫归档，钉 x265 + movie profile（高码率 1080p 源；慢 5~10 倍）
              video-mmd    （mmd）            视频 · MMD
              image        （photo / 照片）   图片 · 照片，目标格式 Source
              audio        （archive / 音频） 音频 · 归档，收益门槛 2%
              mixed        （mix / 混合）     一批可混装三类，各走各的引擎

            输出方式（二选一，默认沿用上次）：
              --out <目录>    指定输出根（别名 --output）：产物 = 输出根 + 源相对路径（external）
              --here          输出到源目录（别名 --same-dir / --source）：同目录、产物另起名 <原名>.hevc.mp4（source）；
                              源文件只读，这个参数不会覆盖或替换任何源文件
              TUI 里 F10 打开同样的二选一；选"指定目录"时才需要填路径。
              注意「输出到源目录」≠「覆盖源文件」：前者只是产物落在同一个目录里。

            其它选项：
              --state-dir <目录>   队列状态目录（默认 %LOCALAPPDATA%\FFmpegBatchEncoder\queue）
              --log-dir <目录>     队列日志目录（默认 %LOCALAPPDATA%\FFmpegBatchEncoder\logs）；
                                   TUI 里按 F10 也能改，改完会记住，下次启动沿用
              --manifest-dir <目录> 集中清单主目录（默认 %LOCALAPPDATA%\FFmpegBatchEncoder\manifests）；
                                   换目录时旧目录会进历史链（<新目录>\.legacy-dirs.txt），
                                   旧位置里的清单仍然算数；有实例在跑时也能改（它会在串行车道里切）
              --repo <目录>        引擎脚本所在仓库根目录（默认自动向上查找）
              --list <文件>        从文件读路径列表（UTF-8，每行一个；空行与 # 开头的行跳过）。
                                   给 Everything / 发送到菜单用：一次几百个路径不会撞命令行长度上限
              --stdin              从标准输入读路径列表（同上；`dir /b *.mkv | fbe-queue add --stdin --here`）
              --mode <模式名>      显式指定模式（与第一个位置参数等价）
              --overwrite          已有同名产物时重压并覆盖（默认跳过，交给引擎的三态保护）；
                                   只覆盖"本工具自己做出来的产物"，源文件永远不动。
                                   一次性：只作用于这次建的批次，不写默认设置（长期覆盖按 F10）
              --replace-untracked  输出到源目录时，连"没有本工具清单的同名产物"也替换（默认跳过：
                                   那个文件可能是真正的同名源）。同样一次性，不写默认设置；
                                   替换走临时文件 + 原子替换，失败回滚
              --replace-source / --replace-original
                                   不存在：本工具从不替换源文件（给了会直接报用法错误并解释三个概念）
              --order <策略>       组间派发顺序：video-first（默认，视频→音频→图片）/ as-added
              --audio-fallback <off|reencode>
                                   复制音频流不可解时是否重编码音频再发布（默认 off，行为与以前一致）；
                                   只写默认设置，对已入队的批次没有影响
              --chunk-size <N>     视频/音频一次派发最多合并 N 个文件（默认 1 = 每文件一个进程）；
                                   只对之后新建的批次生效，已入队的批次设置已锁定
              --gpu-util-observe   编码中只观测本进程 VideoEncode 占用并记账，不挂起（默认关）
              --gpu-util-watchdog  占用连续越线时按占空比挂起/恢复 ffmpeg（默认关；挂起上限同温控）
              --gpu-util-max-percent <N>
                                   越线阈值百分比，50~100（默认 90，与引擎一致）
              --gpu-util-poll-seconds <N>
                                   采样间隔秒，15~600（默认 30；一次计数器查询本身约 2 秒）
              --gpu-util-downshift 越线后对后续文件抬高 QP/CRF（默认关）；只给这一项会自动补 --gpu-util-observe
              --gpu-util-downshift-after-files <N>
                                   连续 N 个文件越线才降一档，1~20（默认 2）
              --gpu-util-downshift-qp-step <N>
                                   每档 AMF QP 步长，1~8（默认 4）
              --gpu-util-downshift-crf-step <N>
                                   每档 x265 CRF 步长，1~8（默认 2）
              --gpu-util-downshift-max-steps <N>
                                   最多降几档，1~4（默认 2）；降档是持久状态，越线只决定还要不要再降
                                   以上 --gpu-util-* 全部一次性：只作用于这次建的批次，不写默认设置（长期开按 F10 第 10/11 项）
              --thermal-max-c <N>  温度保护：到 N℃ 暂停、回落到回差以下再继续，1~120
                                   （默认关；要长期开按 F10 第 9 项）
              --thermal-resume-c <N>
                                   恢复温度，1~120；不给则由引擎按阈值 -8 ℃ 算，必须低于阈值
              --thermal-watchdog   编码中的实时温控：越线挂起 ffmpeg、回落恢复（默认只在文件之间）
                                   必须有阈值：一起给 --thermal-max-c
              --thermal-require-sensor
                                   读不到温度就不跑（默认只告警继续）；同样要求有阈值
                                   以上 --thermal-* 也是一次性：只作用于这次建的批次，不写默认设置
              --gpu-sample         旁路采样：整批跑的时候每 5 秒记一次 GPU 利用率/显存/温度/功耗，
                                   CSV 落在日志目录 gpu-samples\<批次Id>\（默认关，不影响编码）
              --gpu-sample-dir <目录>
                                   采样 CSV 落到指定目录；给了这个就等于打开了 --gpu-sample
                                   采样跟随队列进程：整批跑完自动停，不靠猜时长
              --status <状态>      history 过滤：SUCCESS / FAILED / SKIPPED / CANCELLED / INTERRUPTED，
                                   逗号分隔多个；SKIPPED 命中所有 SKIPPED_*（大小写不敏感）
              --since <时间>       history 过滤：只看这个时刻之后（含）处理的，本地时间
              --until <时间>       history 过滤：只看这个时刻之前（含）处理的；只给日期则包含当天整天
              --batch <Id>         history 过滤：按批次 Id 前缀
              --kind <类型>        history 过滤：video / image / audio
              --limit <N>          history 最多列 N 条（默认 300，0 = 不限；按时间从新到旧）
              --force-unstable     稳定判定没过（仍在写入）的文件也收进队列；会在消息里单独点名
              -y / --yes           无人值守执行：有路径时不开 TUI，入队 → 预检 → 开跑 → 等全部段终态；
                                   退出码 0 全成功/跳过，1 有失败，2 用法/配置/阻断（未开跑），130 被 Ctrl+C 取消
              除 --overwrite / --replace-untracked（一次性，只作用于这次建的批次）外，以上覆盖项都只写"默认设置"，
              对已在跑的批次没有影响。要长期覆盖，用 TUI 的 F10 设冲突策略。

            TUI 按键（功能键为主，中文输入法会吞掉单字母）：
              Enter/F2 添加  F5 开始  F7 暂停/继续  F8 取消当前  F9 取消整批  F3 重试  F4 清理
              F6 选模式  F10 选输出方式  Ctrl+R 已处理文件（可输入关键字过滤）  F12 退出
              （英文输入下 a s p c C r x m o q 同样可用）
            """);
        // 用法错统一 2（与 preflight、命名管道请求被拒同一口径），0 只留给 help。
        return error is null ? 0 : 2;
    }

    /// <summary>
    /// 仓库根必须同时有引擎与公共库：三个引擎启动时点源 lib\Fbe.Common.ps1，缺了它每个任务都会在
    /// 引擎启动处抛裸异常。只看 Compress-Video.ps1 会把"只拷了三个 .ps1"的目录认成合法仓库。
    /// </summary>
    private static bool IsRepoRoot(string dir) =>
        File.Exists(Path.Combine(dir, "Compress-Video.ps1")) &&
        File.Exists(Path.Combine(dir, "lib", "Fbe.Common.ps1"));

    private static string? ResolveRepoRoot()
    {
        var env = Environment.GetEnvironmentVariable("FBE_REPO");
        if (!string.IsNullOrWhiteSpace(env) && IsRepoRoot(env)) return env;

        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        while (dir is not null)
        {
            if (IsRepoRoot(dir.FullName)) return dir.FullName;
            dir = dir.Parent;
        }

        // 装到仓库外时（把构建产物拷到 D:\Tools\fbe 之类），旁边放一个 fbe-repo.txt 指回仓库就行。
        // 为什么要支持这种装法：有些执行环境会给"跑在仓库目录里的程序"套写入限制，
        // 只有仓库内可写、媒体目录全被拒——同一份 exe 挪到仓库外就正常（V3.25.12）。
        var pointer = Path.Combine(AppContext.BaseDirectory, "fbe-repo.txt");
        if (File.Exists(pointer))
        {
            var target = File.ReadAllLines(pointer).Select(l => l.Trim()).FirstOrDefault(l => l.Length > 0);
            if (!string.IsNullOrWhiteSpace(target) && IsRepoRoot(target)) return target;
        }

        // V3.29.61：-Bundle 发布的包里引擎装在 <exe>\engine，它不是 exe 的祖先目录，上面那段上溯找不到。
        // 顺序按 ARCHITECTURE §4.8：--repo / FBE_REPO > 上一级级上溯 > fbe-repo.txt > <exe>\engine > 当前目录。
        // 放在 fbe-repo.txt 之后是有意的：本机装了指针就听指针的（开发时用仓库里的引擎），
        // 指针不在才用随包的这一份（解压即用的机器上就只有这一份）。
        var bundled = Path.Combine(AppContext.BaseDirectory, "engine");
        if (IsRepoRoot(bundled)) return bundled;

        var cwd = Directory.GetCurrentDirectory();
        if (IsRepoRoot(cwd)) return cwd;

        return null;
    }

    public static string PipeNameFor(string stateDir)
    {
        var normalized = Path.GetFullPath(stateDir).ToLowerInvariant();
        var hash = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(normalized)))[..12].ToLowerInvariant();
        return "FbeQueue-" + hash;
    }

    /// <summary>
    /// V3.29.19：CLI → 运行中 TUI 的入队请求。以前是匿名对象，只带了 paths/mode/output/outputMode/
    /// forceUnstable（后来补了 overwrite/replaceUntracked），<c>--chunk-size</c> / <c>--order</c> /
    /// <c>--audio-fallback</c> 会被静默丢弃——同一条命令"有没有 TUI 在跑"结果不同。
    /// 请求体必须与 <see cref="ParsedArgs"/> 的每一项覆盖一一对应；加字段时两处一起改。
    /// </summary>
    public sealed record QueueAddRequest(
        string[] Paths,
        string? Mode,
        string? Output,
        string? OutputMode,
        int? ChunkSize,
        bool Overwrite,
        string? Order,
        string? AudioFallback,
        bool ForceUnstable,
        bool ReplaceUntracked,
        // V3.29.56：--manifest-dir 跟着信封一起过去（以前"给了它就不转发"，
        // 因为有实例在跑时改主目录会改到队列自己的状态；现在服务端在串行车道里改）。
        // V3.29.107：--gpu-util-* 同属一次性，一起过去。
        // V3.29.109：--thermal-* 同样。
        string? ManifestDir = null,
        GpuUtilOverride? GpuUtil = null,
        ThermalOverride? Thermal = null);

    /// <summary>
    /// V3.29.19：服务端回执。以前只回一行自由文本，客户端"连上管道就返回 0"——
    /// 连上不等于入队成功，脚本会把整批拒绝当成成功。退出码由 Accepted/Rejected 与 Error 决定。
    /// </summary>
    public sealed record QueueAddResponse(
        bool Success,
        string? Error,
        int AcceptedCount,
        int RejectedCount,
        bool BatchCreated,
        bool Appended,
        bool NeedsMixedConfirmation,
        string Message,
        string[] Errors)
    {
        public static QueueAddResponse Fail(string error, string message = "") =>
            new(false, error, 0, 0, false, false, false, message, Array.Empty<string>());
    }

    /// <summary>请求/回执共用的 JSON 设置：camelCase 与服务端解析一致，大小写不敏感免得握错。</summary>
    internal static readonly JsonSerializerOptions PipeJson = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        PropertyNameCaseInsensitive = true
    };

    /// <summary>
    /// 管道回执 → 退出码（V3.29.56 起按 IPC v1 的 code 判，三档口径与 3.29.19 一致：
    /// 请求本身失败/忙 2；已入队或有拒绝明细 0；全都拒绝 1）。旧回执先经
    /// <see cref="PipeProtocol.FromLegacy"/> 翻译，不会漏档。
    /// </summary>
    internal static int ExitCodeFor(QueueAddResponse response) => PipeProtocol.ExitCodeFor(PipeProtocol.FromLegacy(response));

    /// <summary>
    /// 把命令行覆盖项写进默认设置（模式 / 输出方式 / 输出根 / 分块大小 / 顺序 / 音频兜底）。
    /// 只在建批时被克隆走，所以对已在跑的批次没有影响——这一点在 usage 和文档里都写明。
    /// --out 与 --here 互斥（Parse 已拦），这里按"给了根就是 external、给了 source 就是源旁"落。
    /// 交互式入口（TUI / add）走这里：命令行定下的设置要留给这个会话后续建批用。
    /// **不含** `--overwrite` / `--replace-untracked`：V3.29.18 起危险开关一律一次性（见 OneShotOverrides）。
    /// </summary>
    public static void ApplyOverrides(QueueService service, string? mode, string? output, int? chunkSize,
        string? outputMode = null, string? order = null, string? audioFallback = null)
    {
        if (mode is null && output is null && chunkSize is null && string.IsNullOrWhiteSpace(outputMode) && order is null && string.IsNullOrWhiteSpace(audioFallback)) return;
        service.UpdateDefaults(d => ApplyOverridesTo(d, mode, output, chunkSize, outputMode, order, audioFallback));
    }

    /// <summary>
    /// 覆盖项落到某一份设置上。交互入口把它包进 <see cref="QueueService.UpdateDefaults"/>，
    /// 无人值守则在收尾时用快照把默认设置原样还回去（V3.29.16）。
    /// 危险开关（覆盖类）不在这里：它们只经 <see cref="OneShotOverrides"/> 进本次批次。
    /// </summary>
    public static void ApplyOverridesTo(BatchSettings d, string? mode, string? output, int? chunkSize,
        string? outputMode = null, string? order = null, string? audioFallback = null)
    {
        var modeChangesTarget = mode is not null && Modes.Find(mode) is not null
                                && string.IsNullOrWhiteSpace(output)
                                && !string.Equals(outputMode, "source", StringComparison.OrdinalIgnoreCase);
        if (chunkSize is > 0) d.ChunkSize = chunkSize.Value;
        // P-001：只写默认设置（建批时冻结），与 --order 同一口径。
        if (!string.IsNullOrWhiteSpace(audioFallback)) d.AudioFallback = audioFallback.ToLowerInvariant();
        if (!string.IsNullOrWhiteSpace(order)) d.OrderPolicy = order;
        // 命令行换模式与 TUI 的 F6 同一口径：走 ApplyForModeSwitch，也就是"套预设 + 回填该类型记过的输出位置"
        // （V3.28.6 起同类型沿用记忆；没记过才回到未选）。以前这里的注释还写着"换模式一律清空输出根"，
        // 那是 V3.25.16 的行为，早已不是现在的语义。
        if (modeChangesTarget) Modes.Find(mode!)!.ApplyForModeSwitch(d);
        else if (mode is not null && Modes.Find(mode) is { } preset) preset.Apply(d);
        // --out / --here 必须走 UseExternal / UseSource：直接赋 OutputMode/OutputRoot 会绕开
        // "按类型记忆"（V3.28.6），于是命令行定下的根在 TUI 里换个类型再换回来就丢了。
        if (!string.IsNullOrWhiteSpace(output))
        {
            OutputSettings.UseExternal(d, Path.GetFullPath(output));
        }
        if (string.Equals(outputMode, "source", StringComparison.OrdinalIgnoreCase))
        {
            OutputSettings.UseSource(d);
        }
    }

    /// <summary>
    /// V3.29.107：`--gpu-util-*` 的一次性覆盖。字段全可空/默认 false ——"没给"和"给了 0"必须区分开，
    /// 数值一律 <c>null = 不传</c>，交给引擎默认（阈值 90 / 采样 30 秒 / 2 个文件 / +4 / +2 / 最多 2 档）。
    /// 这样队列不抄引擎默认值，两边不会分叉。
    /// </summary>
    public sealed record GpuUtilOverride(
        bool Observe = false,
        bool Watchdog = false,
        int? MaxPercent = null,
        int? PollSeconds = null,
        bool Downshift = false,
        int? AfterFiles = null,
        int? QpStep = null,
        int? CrfStep = null,
        int? MaxSteps = null)
    {
        public static readonly GpuUtilOverride None = new();

        /// <summary>一个字段都没给：不必为它克隆设置、也不必往管道信封里塞东西。</summary>
        [System.Text.Json.Serialization.JsonIgnore]
        public bool IsEmpty => !Observe && !Watchdog && !Downshift
                               && MaxPercent is null && PollSeconds is null && AfterFiles is null
                               && QpStep is null && CrfStep is null && MaxSteps is null;

        /// <summary>一句话描述这一次要传什么（CLI 回显、TUI 提示共用）。</summary>
        public string Describe()
        {
            var parts = new List<string>();
            if (Watchdog) parts.Add("越线节流");
            else if (Observe) parts.Add("只观测");
            if (Downshift)
            {
                // 引擎只开降档会启动即拒：没有占用数据就永远数不出"连续越线"。这里替用户补上观测，
                // 与 EngineRunner 的无人值守口径保持一致。
                if (!Observe && !Watchdog) parts.Add("只观测（降档需要占用数据，已自动补上）");
                parts.Add($"降档 连续 {AfterFiles?.ToString() ?? "2"} 个文件后 QP+{QpStep?.ToString() ?? "4"} / CRF+{CrfStep?.ToString() ?? "2"}，最多 {MaxSteps?.ToString() ?? "2"} 档");
            }
            if (MaxPercent is { } mp) parts.Add($"阈值 {mp}%");
            if (PollSeconds is { } ps) parts.Add($"采样 {ps} 秒");
            return parts.Count == 0 ? "（未指定）" : string.Join(" · ", parts);
        }
    }

    /// <summary>把 <c>--gpu-util-*</c> 落进一份设置副本；一次性覆盖走这里，不碰默认设置。</summary>
    public static void ApplyGpuUtilOverride(BatchSettings settings, GpuUtilOverride gpu)
    {
        if (gpu.IsEmpty) return;
        if (gpu.Observe) settings.GpuUtilObserve = true;
        if (gpu.Watchdog) settings.GpuUtilWatchdog = true;
        if (gpu.Downshift)
        {
            settings.GpuUtilDownshift = true;
            if (!gpu.Observe && !gpu.Watchdog) settings.GpuUtilObserve = true;
        }
        if (gpu.MaxPercent is { } maxPercent) settings.GpuUtilMaxPercent = maxPercent;
        if (gpu.PollSeconds is { } pollSeconds) settings.GpuUtilPollSeconds = pollSeconds;
        if (gpu.AfterFiles is { } afterFiles) settings.GpuUtilDownshiftAfterFiles = afterFiles;
        if (gpu.QpStep is { } qpStep) settings.GpuUtilDownshiftQpStep = qpStep;
        if (gpu.CrfStep is { } crfStep) settings.GpuUtilDownshiftCrfStep = crfStep;
        if (gpu.MaxSteps is { } maxSteps) settings.GpuUtilDownshiftMaxSteps = maxSteps;
    }

    /// <summary>
    /// V3.29.109：`--thermal-*` 的一次性覆盖。与 <see cref="GpuUtilOverride"/> 同口径：字段可空、
    /// <c>null = 不传</c>，队列不抄引擎默认值（阈值无默认，回差由引擎按 MaxC-8 算）。
    /// </summary>
    public sealed record ThermalOverride(
        int? MaxC = null,
        int? ResumeC = null,
        bool Watchdog = false,
        bool RequireSensor = false)
    {
        public static readonly ThermalOverride None = new();

        [System.Text.Json.Serialization.JsonIgnore]
        public bool IsEmpty => MaxC is null && ResumeC is null && !Watchdog && !RequireSensor;

        /// <summary>一句话描述这一次要传什么（CLI 回显、TUI 提示共用，措辞对齐 F10 第 9 项）。</summary>
        public string Describe()
        {
            var parts = new List<string>();
            if (MaxC is { } maxC)
            {
                parts.Add($"{maxC}℃ 暂停 / 回落 {(ResumeC is { } r ? r : Math.Max(1, maxC - 8))}℃");
            }
            else if (ResumeC is { } resumeOnly)
            {
                parts.Add($"恢复 {resumeOnly}℃（阈值用当前设置）");
            }
            parts.Add(Watchdog ? "编码中也挂起" : "仅文件之间");
            if (RequireSensor) parts.Add("读不到温度就停");
            return string.Join(" · ", parts);
        }

        /// <summary>
        /// 落到批次之前的一次自洽检查。引擎那边会 throw（Watchdog 缺阈值、回差 ≥ 阈值），
        /// 而那已经是派发时——整批会失败，所以提前在入队前拦下来。
        /// 返回 null = 没问题；否则是一句给用户看的话。
        /// </summary>
        public string? Problem(BatchSettings defaults)
        {
            if (IsEmpty) return null;
            var maxC = MaxC ?? defaults.ThermalMaxC;
            var resumeC = ResumeC ?? defaults.ThermalResumeC;
            if (Watchdog && maxC <= 0)
            {
                return "--thermal-watchdog 是编码中的实时温控，必须有一个明确的暂停阈值：" +
                       "加 --thermal-max-c 85（或在 TUI 里按 F10 第 9 项设好）后重试。";
            }
            if (RequireSensor && maxC <= 0)
            {
                // 引擎在阈值 ≤ 0 时直接跳过整套温控，--thermal-require-sensor 会变成静默空转。
                return "--thermal-require-sensor 只在有阈值时才有意义：一起给 --thermal-max-c <N> 后重试。";
            }
            if (maxC > 0 && resumeC > 0 && resumeC >= maxC)
            {
                return $"恢复温度（{resumeC}℃）必须低于暂停阈值（{maxC}℃）：留 5~10 ℃ 的回差，" +
                       "否则温度刚过阈值就会立刻恢复，等于没保护。";
            }
            return null;
        }
    }

    /// <summary>把 <c>--thermal-*</c> 落进一份设置副本；一次性覆盖走这里，不碰默认设置。</summary>
    public static void ApplyThermalOverride(BatchSettings settings, ThermalOverride thermal)
    {
        if (thermal.IsEmpty) return;
        if (thermal.MaxC is { } maxC) settings.ThermalMaxC = maxC;
        if (thermal.ResumeC is { } resumeC) settings.ThermalResumeC = resumeC;
        if (thermal.Watchdog) settings.ThermalWatchdog = true;
        if (thermal.RequireSensor) settings.ThermalRequireSensor = true;
    }

    /// <summary>
    /// V3.29.17/18：危险开关（`--overwrite` 覆盖已有产物、`--replace-untracked` 覆盖无清单产物）
    /// 都只作用于**这一次建的批次**，绝不写默认设置。默认设置里一旦粘住，之后每次运行都会
    /// 悄悄覆盖别人/自己的产物，而没有任何地方会把它清零；要长期这么跑，用 TUI 的 F10 显式设置。
    /// 返回整份默认设置的克隆（只改这几面旗），交给 <see cref="QueueService.Add"/>；null = 不改变。
    /// V3.29.107：GPU 利用率开关同属一次性，一起并入这份克隆。
    /// </summary>
    public static BatchSettings? OneShotOverrides(QueueService service, bool overwrite, bool replaceUntracked,
        GpuUtilOverride? gpuUtil = null, ThermalOverride? thermal = null)
    {
        var gpu = gpuUtil ?? GpuUtilOverride.None;
        var heat = thermal ?? ThermalOverride.None;
        if (!overwrite && !replaceUntracked && gpu.IsEmpty && heat.IsEmpty) return null;
        var settings = service.ViewSnapshot().Defaults.Clone();
        if (overwrite) settings.ConflictPolicy = "overwrite";
        if (replaceUntracked) settings.VideoReplaceUntracked = true;
        ApplyGpuUtilOverride(settings, gpu);
        // V3.29.109：温度保护同属一次性；Watchdog/RequireSensor 都要求有阈值，调用方要先用
        // ThermalOverride.Problem(defaults) 拦一次，否则这里只能落一个引擎会拒的组合。
        ApplyThermalOverride(settings, heat);
        return settings;
    }

    /// <summary>
    /// 无人值守追加前的设置核对（V3.29.51）。当前批次还有待处理/运行中的段、且它冻结的
    /// 模式/输出方式/输出根与本次命令行给出的设置不一致时，返回一句说明；否则 null。
    /// 全部 Pending 的批次会被 UpdateDefaults 同步、已结束的批次会在下次 Add 时归档新建，
    /// 所以只有"跑到一半的批次"会走到这里——这一支以前悄悄按旧设置落盘。
    /// </summary>
    internal static string? HeadlessSettingsMismatch(Batch? existing, BatchSettings defaults)
    {
        if (existing is null || !existing.HasActiveSegments()) return null;

        static string Norm(string? value) => (value ?? "").Trim().TrimEnd('\\', '/');
        var s = existing.Settings;
        var same =
            string.Equals(Norm(s.OutputMode), Norm(defaults.OutputMode), StringComparison.OrdinalIgnoreCase) &&
            string.Equals(Norm(s.OutputRoot), Norm(defaults.OutputRoot), StringComparison.OrdinalIgnoreCase) &&
            string.Equals(Norm(s.Mode), Norm(defaults.Mode), StringComparison.OrdinalIgnoreCase);
        if (same) return null;

        return "当前批次还有没跑完的任务，且它的模式/输出方式与本次命令行不一致：新文件会按旧设置落盘，本次未入队。\n" +
               $"  现有批次：模式 {(string.IsNullOrWhiteSpace(s.Mode) ? "未设置" : s.Mode)} · 输出 {OutputModeText(s)}\n" +
               $"  本次命令：模式 {(string.IsNullOrWhiteSpace(defaults.Mode) ? "未设置" : defaults.Mode)} · 输出 {OutputModeText(defaults)}\n" +
               "先在 TUI 里处理完（或取消）那批任务，或把本次参数改成与它一致后重跑。";
    }

    /// <summary>输出方式的一句话（TUI 状态栏、CLI 回显、status 共用）。</summary>
    public static string OutputModeText(BatchSettings settings)
    {
        if (OutputSettings.IsUnset(settings)) return "未选择（F10，或 --out <目录> / --here）";
        // V3.29.17：叫"输出到源目录"而不是"源文件旁"——后者容易被读成"要覆盖源文件"。
        // 这一项只说明产物落在哪，源文件在任何参数下都只读。
        if (OutputSettings.IsSource(settings)) return "源目录（产物另起名）";
        return string.IsNullOrWhiteSpace(settings.OutputRoot) ? "指定目录（未设置）" : $"指定目录 {settings.OutputRoot}";
    }

    /// <summary>
    /// 无人值守执行（V3.29.13）：`fbe-queue &lt;路径...&gt; -y` 不再开 TUI。
    /// 契约：入队 → 预检 → 开跑 → 等全部段终态 → 按结果给退出码；
    /// 任何一步需要人做决定（输出方式没定、输出根不可写、预检有阻塞）就直接报错退出，绝不弹面板等人。
    /// 退出码：0 全部成功/跳过；1 有失败或中断；2 用法/配置/阻断（本次未开跑）；130 被 Ctrl+C 取消。
    /// </summary>
    private static int RunHeadless(string stateDir, string repoRoot, string logDir, ParsedArgs parsed)
    {
        var inputs = new List<string>();
        foreach (var p in parsed.InitialPaths) inputs.AddRange(MediaKinds.SplitInputLine(p));
        if (inputs.Count == 0)
        {
            Console.Error.WriteLine("用法：fbe-queue [模式] <路径...> -y [--out <目录> | --here]");
            return 2;
        }

        // 单写入者：抢不到实例锁就明确失败。无人值守不能"把任务交给正在跑的 TUI"——
        // 那边没人替它汇报结果，退出码会是假的 0。
        var instanceKey = PipeNameFor(stateDir);
        Mutex? instanceMutex = null;
        var owned = false;
        try
        {
            try { instanceMutex = new Mutex(false, "Global\\" + instanceKey); }
            catch (UnauthorizedAccessException) { instanceMutex = new Mutex(false, "Local\\" + instanceKey); }
            try { owned = instanceMutex.WaitOne(TimeSpan.Zero); }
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
            Console.Error.WriteLine("已有队列实例在运行：-y 是无人值守执行，不能把任务交给另一个实例（没人汇报结果）。");
            Console.Error.WriteLine("先关掉那个实例再重试；本次什么都没入队。");
            return 2;
        }

        var cancelFlag = 0;
        ConsoleCancelEventHandler onCancel = (_, e) =>
        {
            if (Interlocked.CompareExchange(ref cancelFlag, 1, 0) == 0)
            {
                // 第一次 Ctrl+C：请求取消整批，让引擎按文件边界收尾，收尾完按 130 退出。
                e.Cancel = true;
                Console.Error.WriteLine("收到 Ctrl+C：正在取消整批（再按一次直接退出）。");
            }
            else
            {
                e.Cancel = false;
            }
        };
        Console.CancelKeyPress += onCancel;

        QueueService? service = null;
        // V3.29.16：无人值守的模式/输出方式/输出根不留在持久默认值里——计划任务跑过一次 `--out`，
        // 之后不带该参数的交互式 TUI 也会继续往那个根写。这里先留一份快照，收尾（含取消、异常、
        // 预检阻断）时原样还回去。
        // V3.29.18：覆盖类开关（--overwrite / --replace-untracked）根本不走默认设置，见 OneShotOverrides。
        BatchSettings? defaultsBeforeOverrides = null;
        try
        {
            var store = new QueueStore(stateDir);
            service = new QueueService(store, repoRoot, logDir) { AppVersion = AppVersion };
            if (parsed.ManifestDir is { Length: > 0 } && !service.SetManifestDirectory(parsed.ManifestDir, out var manifestError))
            {
                Console.Error.WriteLine(manifestError);
                return 2;
            }
            service.StartWorker();
            // V3.29.115：无人值守也一样——采样器跟随本进程，整批跑完自动停。
            if (parsed.GpuSample)
            {
                service.GpuSamplerOptions = GpuSamplerOptions.EnabledWith(parsed.GpuSampleDir);
                Console.WriteLine($"GPU 采样：{service.GpuSamplerOptions.Describe()}");
            }
            defaultsBeforeOverrides = service.ViewSnapshot().Defaults.Clone();
            ApplyOverrides(service, parsed.Mode, parsed.Output, parsed.ChunkSize, parsed.OutputMode,
                parsed.Order, parsed.AudioFallback);

            var defaults = service.ViewSnapshot().Defaults;
            if (OutputSettings.NeedsDecision(defaults))
            {
                Console.Error.WriteLine("还没选输出方式：加 --out <目录> 或 --here 后重试（无人值守模式不会弹面板问）。");
                return 2;
            }

            // V3.29.51：上一次无人值守/TUI 留下了跑到一半的批次时，新文件会被追加进去，
            // 而批次设置是建批时冻结的（UpdateDefaults 只同步"全部 Pending"的批次）。
            // 这时下面打印的"模式 · 输出"是新参数，文件却按旧设置落盘——计划任务里没人看得见。
            // 设置对不上就明确失败，别悄悄把产物写到旧位置。
            var mismatch = HeadlessSettingsMismatch(service.ViewSnapshot().CurrentBatch, defaults);
            if (mismatch is not null)
            {
                Console.Error.WriteLine(mismatch);
                return 2;
            }

            if (OutputSettings.IsExternal(defaults) && !QueueService.CanWriteDirectory(defaults.OutputRoot!))
            {
                Console.Error.WriteLine($"输出根不可写：{defaults.OutputRoot}");
                return 2;
            }

            // 无人值守不会弹 F6：模式没设过就按引擎默认（live）走，并把这一点说清楚。
            var modeText = string.IsNullOrWhiteSpace(defaults.Mode) ? "未设置（引擎按 live 默认）" : Modes.Describe(defaults.Mode);
            Console.WriteLine($"模式 {modeText} · 输出 {OutputModeText(defaults)}");

            // -y 已经表示"按默认答案走"，所以混合输入不再拦：等价于在 TUI 的确认卡上按 Enter。
            // V3.29.18：覆盖类开关走"一次性设置"，与上面那份快照互不干扰（它们压根不写默认设置）。
            // V3.29.109：温控的自洽检查同样要在入队前做（引擎派发时才 throw 会让整批失败）。
            if (parsed.Thermal is { IsEmpty: false } && parsed.Thermal.Problem(defaults) is { } thermalProblem)
            {
                Console.Error.WriteLine(thermalProblem);
                return 2;
            }
            var outcome = service.Add(inputs, settings: OneShotOverrides(service, parsed.Overwrite, parsed.ReplaceUntracked, parsed.GpuUtil, parsed.Thermal),
                forceUnstable: parsed.Flags.Contains("--force-unstable"), allowMixedKinds: true);
            if (outcome.AcceptedCount == 0)
            {
                Console.Error.WriteLine(outcome.Message);
                return 2;
            }
            Console.WriteLine($"入队 {outcome.AcceptedCount} 个文件{(outcome.BatchCreated ? "（新建批次）" : "（追加到当前批次）")}");
            if (parsed.GpuUtil is { IsEmpty: false })
            {
                Console.WriteLine(outcome.BatchCreated
                    ? $"GPU 利用率（本批）：{parsed.GpuUtil.Describe()}"
                    : "GPU 利用率（本批）：未生效——本批设置在建批时就冻结了；要改请用 TUI 的 F10 第 10/11 项。");
            }
            if (parsed.Thermal is { IsEmpty: false })
            {
                Console.WriteLine(outcome.BatchCreated
                    ? $"温度保护（本批）：{parsed.Thermal.Describe()}"
                    : "温度保护（本批）：未生效——本批设置在建批时就冻结了；要改请用 TUI 的 F10 第 9 项。");
            }

            var batch = service.ViewSnapshot().CurrentBatch;
            if (batch is null)
            {
                Console.Error.WriteLine("入队后没有可处理的批次：本次未开跑。");
                return 2;
            }

            var pendingInputs = batch.Segments
                .Where(s => s.State == SegmentState.Pending)
                .SelectMany(s => s.Inputs)
                .Distinct(StringComparer.OrdinalIgnoreCase)
                .ToArray();

            var preflight = new PreflightService(store, repoRoot, logDir)
            {
                PackVersion = PackVersion.Compare(repoRoot, AppVersion)
            };
            PreflightReport report;
            try
            {
                report = preflight.Run(pendingInputs, new PreflightOptions
                {
                    Settings = batch.Settings,
                    StyleId = batch.Settings.Mode
                });
            }
            catch (Exception ex)
            {
                // 预检自己崩了（不是"计划不可用"）：按 PRD R10 也不能拦开始，降级成警告。
                Console.Error.WriteLine($"注意：预检自己失败了（{ex.Message}），按请求参数照常开跑。");
                report = new PreflightReport();
            }

            var map = new Dictionary<string, string?>(StringComparer.OrdinalIgnoreCase);
            foreach (var file in report.Files) map[file.Path] = file.PlannedEncoder;
            if (map.Count > 0) service.ApplyPlan(map);

            if (!report.Ok)
            {
                Console.Error.WriteLine("预检有启动阻断，本次未开跑：");
                foreach (var blocking in report.Blocking) Console.Error.WriteLine($"  ! {blocking}");
                Console.Error.WriteLine("文件仍留在待处理状态；修好后重跑同一条命令即可（重复路径会被去重）。");
                return 2;
            }
            if (!report.PlanComplete)
            {
                Console.Error.WriteLine("注意：预检计划不完整（引擎 -Plan 失败/超时），按请求参数照常开跑；");
                foreach (var item in report.PlanUnavailable.Take(3)) Console.Error.WriteLine($"  - {item}");
            }

            service.Start();
            Console.WriteLine($"开始处理 {pendingInputs.Length} 个文件…");

            var lastSignature = "";
            var cancelDeadline = 0L;
            while (true)
            {
                Thread.Sleep(500);
                if (Volatile.Read(ref cancelFlag) == 1)
                {
                    if (cancelDeadline == 0)
                    {
                        cancelDeadline = Environment.TickCount64 + 60000;
                        try { service.CancelBatch(); } catch { /* 已经停了 */ }
                    }
                    else if (Environment.TickCount64 >= cancelDeadline)
                    {
                        try { service.KillCurrent(); } catch { /* 已经退出 */ }
                        cancelDeadline = long.MaxValue;
                    }
                }

                var view = service.ViewSnapshot();
                var current = view.CurrentBatch;
                if (current is null) break;

                var pending = current.CountOf(SegmentState.Pending);
                var running = current.CountOf(SegmentState.Running);
                var completed = current.CountOf(SegmentState.Completed);
                var skipped = current.CountOf(SegmentState.Skipped);
                var failed = current.CountOf(SegmentState.Failed) + current.CountOf(SegmentState.Interrupted);
                var cancelledCount = current.CountOf(SegmentState.Cancelled);

                var signature = $"{completed}/{skipped}/{failed}/{cancelledCount}/{pending}/{running}";
                if (signature != lastSignature)
                {
                    lastSignature = signature;
                    Console.WriteLine($"进度：成功 {completed} · 跳过 {skipped} · 失败 {failed} · 取消 {cancelledCount} · 待处理 {pending} · 进行中 {running}");
                }

                if (pending == 0 && running == 0) break;
            }

            var final = service.ViewSnapshot().CurrentBatch;
            var okCount = final?.CountOf(SegmentState.Completed) ?? 0;
            var skipCount = final?.CountOf(SegmentState.Skipped) ?? 0;
            var failCount = (final?.CountOf(SegmentState.Failed) ?? 0) + (final?.CountOf(SegmentState.Interrupted) ?? 0);
            var cancelCount = final?.CountOf(SegmentState.Cancelled) ?? 0;
            Console.WriteLine($"结束：成功 {okCount} · 跳过 {skipCount} · 失败 {failCount} · 取消 {cancelCount}");
            Console.WriteLine($"日志目录：{service.LogDirectory}");

            if (Volatile.Read(ref cancelFlag) == 1 || cancelCount > 0) return 130;
            return failCount > 0 ? 1 : 0;
        }
        finally
        {
            Console.CancelKeyPress -= onCancel;
            if (service is not null)
            {
                if (defaultsBeforeOverrides is not null)
                {
                    // 还默认设置（只动 defaults，不回写这一批：批次设置在建批时就已经冻结并留档）。
                    try { service.RestoreDefaults(defaultsBeforeOverrides); }
                    catch (Exception ex) { Console.Error.WriteLine($"注意：默认设置没能还原（{ex.Message}），下次运行会沿用它。"); }
                }
                try
                {
                    if (!service.Shutdown(QueueService.ShutdownTimeout))
                    {
                        Console.Error.WriteLine("队列没在超时内收敛：进程退出时由 OS 带走引擎进程树。");
                    }
                }
                catch { /* 收尾失败不掩盖退出码 */ }
                service.Dispose();
            }
            try { instanceMutex?.ReleaseMutex(); } catch { /* 忽略 */ }
            instanceMutex?.Dispose();
        }
    }

    private static int AddCommand(string stateDir, string repoRoot, string logDir, List<string> paths,
        int? chunkSize, string? mode, string? output, string? outputMode, bool overwrite, string? order,
        bool forceUnstable = false, string? audioFallback = null, bool replaceUntracked = false,
        string? manifestDir = null, GpuUtilOverride? gpuUtil = null, ThermalOverride? thermal = null)
    {
        var inputs = new List<string>();
        foreach (var p in paths) inputs.AddRange(MediaKinds.SplitInputLine(p));
        if (inputs.Count == 0)
        {
            Console.Error.WriteLine("add 需要至少一个文件或文件夹路径。");
            return 2;
        }

        // 已有实例 → 走命名管道，保证单写入者；模式/输出方式/输出根/分块/顺序/音频兜底一起带过去。
        // V3.29.19：回执是结构化的，退出码按"真的入队了几个"给，而不是"管道连上了"。
        // V3.29.56：--manifest-dir 跟着信封一起过去——服务端在串行车道里切主目录再入队，
        // 不再"给了它就不转发、改为抢锁"（那时有实例在跑时会直接拒绝，用户只能先关 TUI）。
        // V3.29.107：--gpu-util-* 也一样跟着走，否则"有没有 TUI 在跑"会让同一条命令行为不同。
        var request = new QueueAddRequest(inputs.ToArray(), mode, output, outputMode, chunkSize, overwrite,
            order, audioFallback, forceUnstable, replaceUntracked, manifestDir, gpuUtil, thermal);
        if (TrySendToRunningInstance(stateDir, request) is { } remote)
        {
            Console.WriteLine(remote.Message);
            WriteRemoteDiagnostics(remote);
            return PipeProtocol.ExitCodeFor(remote);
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
            using var service = new QueueService(store, repoRoot, logDir) { AppVersion = AppVersion };
            if (!string.IsNullOrWhiteSpace(manifestDir) && !service.SetManifestDirectory(manifestDir, out var manifestError))
            {
                Console.Error.WriteLine(manifestError);
                return 2;
            }
            ApplyOverrides(service, mode, output, chunkSize, outputMode, order, audioFallback);
            // 换过模式（或从没设过）时输出方式是"未选"：命令行也要一次说清楚，别等派发才报错。
            // CLI 也是"读队列的一方"：统一走 ViewSnapshot，不直接拿内部可变的 Defaults 引用。
            var defaults = service.ViewSnapshot().Defaults;
            if (OutputSettings.NeedsDecision(defaults))
            {
                Console.Error.WriteLine("还没选输出方式：加 --out <目录>（镜像到指定目录）或 --here（输出到源目录、产物另起名）后重试。");
                return 2;
            }
            // V3.29.109：温控的自洽检查放在入队之前——引擎要到派发时才 throw，那时整批已经建好了。
            if (thermal is { IsEmpty: false } && thermal.Problem(defaults) is { } thermalProblem)
            {
                Console.Error.WriteLine(thermalProblem);
                return 2;
            }
            var outcome = service.Add(inputs, settings: OneShotOverrides(service, overwrite, replaceUntracked, gpuUtil, thermal), forceUnstable: forceUnstable);
            Console.WriteLine(outcome.Message);
            Console.WriteLine($"模式：{Modes.Describe(defaults.Mode)}");
            Console.WriteLine($"输出方式：{OutputModeText(defaults)}");
            if (gpuUtil is { IsEmpty: false })
            {
                // 一次性开关只在新批生效：Add 用的是批次的设置快照，已有批次不会被改动。
                Console.WriteLine(outcome.BatchCreated
                    ? $"GPU 利用率（本批）：{gpuUtil.Describe()}"
                    : $"GPU 利用率（本批）：未生效——这一批已经建好了，它的设置在建批时就冻结了。要改当前批次请用 TUI 的 F10 第 10/11 项。");
            }
            if (thermal is { IsEmpty: false })
            {
                Console.WriteLine(outcome.BatchCreated
                    ? $"温度保护（本批）：{thermal.Describe()}"
                    : "温度保护（本批）：未生效——这一批已经建好了，它的设置在建批时就冻结了。要改当前批次请用 TUI 的 F10 第 9 项。");
            }
            if (overwrite || replaceUntracked)
            {
                Console.WriteLine("覆盖：仅本批开启（" +
                    (overwrite ? "有清单的产物会被重压覆盖" : "") +
                    (overwrite && replaceUntracked ? "；" : "") +
                    (replaceUntracked ? "没有清单的同名产物也会被替换" : "") +
                    "；源文件不动、默认设置不变；要长期覆盖请用 TUI 的 F10）");
            }
            Console.WriteLine($"队列状态目录：{store.StateDir}");
            return outcome.AcceptedCount > 0 || outcome.Import.Rejected.Count == 0 ? 0 : 1;
        }
        finally
        {
            try { instanceMutex.ReleaseMutex(); } catch { /* 忽略 */ }
            instanceMutex.Dispose();
        }
    }

    /// <summary>
    /// 把一次请求交给已有实例（V3.29.56 起走 IPC v1 信封）。返回 null = 没有可连接的实例
    /// （调用方自己建队列）；返回回执 = 服务端已经处理过（无论成功失败），调用方按回执给退出码。
    /// 连上旧 TUI（只认旧结构）时，它的旧回执会被翻译成同一个 <see cref="PipeProtocol.Reply"/>。
    /// </summary>
    internal static PipeProtocol.Reply? PipeCall(string stateDir, string op, QueueAddRequest? request, int timeoutMs = 5000)
    {
        var pipeName = PipeNameFor(stateDir);
        var id = Guid.NewGuid().ToString("N");
        // 整段交换放后台线程，主线程只等到一个总预算：另一端接了连接却不回（TUI 正在导入、
        // 界面线程被占）时，同步 ReadLine 会把 CLI 永久挂住。超时即按"没有可用实例"处理，
        // 调用方去抢实例锁，不会造成双写入者。
        var exchange = Task.Run(() =>
        {
            try
            {
                using var client = new NamedPipeClientStream(".", pipeName, PipeDirection.InOut, PipeOptions.Asynchronous);
                client.Connect(1500);
                var writer = new StreamWriter(client, new UTF8Encoding(false)) { AutoFlush = true };
                writer.WriteLine(JsonSerializer.Serialize(new PipeProtocol.Envelope(PipeProtocol.Version, id, op, request), PipeJson));
                var reader = new StreamReader(client, Encoding.UTF8);
                var line = reader.ReadLine();
                if (string.IsNullOrWhiteSpace(line))
                {
                    return PipeProtocol.Reply.Fail(id, op, "bad-request", "运行中的队列实例返回了空响应；本次可能未入队，请到 TUI 里确认。");
                }

                using var doc = JsonDocument.Parse(line);
                var root = doc.RootElement;
                // 有 v = 新服务端；没有 v = V3.29.55 及更早的那一版（只回旧 QueueAddResponse）。
                if (root.ValueKind == JsonValueKind.Object && root.TryGetProperty("v", out var vEl)
                    && vEl.ValueKind == JsonValueKind.Number)
                {
                    return JsonSerializer.Deserialize<PipeProtocol.Reply>(line, PipeJson)
                           ?? PipeProtocol.Reply.Fail(id, op, "bad-request", "运行中的队列实例返回了空回执；本次可能未入队。");
                }

                var legacy = JsonSerializer.Deserialize<QueueAddResponse>(line, PipeJson);
                if (legacy is null)
                {
                    return PipeProtocol.Reply.Fail(id, op, "bad-request", "运行中的队列实例返回了空回执；本次可能未入队。");
                }
                return op == "add"
                    ? PipeProtocol.FromLegacy(legacy, id)
                    : PipeProtocol.Reply.Fail(id, op, "version-unsupported",
                        "运行中的队列实例还不支持这个请求（升级前的老版本）；请重启该实例后重试。");
            }
            catch (Exception)
            {
                // 管道另一端的形态不受我们控制（半开连接、协议不匹配等）。任何失败都按
                // "没有可用的运行实例"处理：调用方会去抢实例锁，不会造成双写入者。
                return null;
            }
        });
        return exchange.Wait(timeoutMs) ? exchange.Result : null;
    }

    /// <summary>add 的便捷入口：老调用方只关心"服务端处理过没有"与回执内容。</summary>
    internal static PipeProtocol.Reply? TrySendToRunningInstance(string stateDir, QueueAddRequest request) =>
        PipeCall(stateDir, "add", request);

    private static void WriteRemoteDiagnostics(PipeProtocol.Reply reply)
    {
        if (!string.IsNullOrWhiteSpace(reply.Message)) Console.Error.WriteLine(reply.Message);
        foreach (var item in reply.Errors) Console.Error.WriteLine("  " + item);
    }

    /// <summary>
    /// 只跑门禁用的那套探针：在当前进程里试建一个子目录再删掉。
    /// 为什么要有这个：同一个路径，从 A 进程能写、从 B 进程被拒是常有的事
    /// （安全软件的应用控制、按进程树下发的限制），所以"能不能写"必须由跑队列的那个进程自己回答。
    /// </summary>
    private static int ProbeCommand(List<string> dirs)
    {
        if (dirs.Count == 0)
        {
            Console.Error.WriteLine("用法：fbe-queue probe <目录...>");
            return 2;
        }

        var bad = 0;
        foreach (var raw in dirs)
        {
            var dir = Path.GetFullPath(raw);
            if (QueueService.TryProbeDirectory(dir, out var error))
            {
                Console.WriteLine($"[可写] {dir}");
            }
            else
            {
                bad++;
                Console.WriteLine($"[不可写] {dir}  — {error}");
            }
        }

        Console.WriteLine(bad == 0 ? "全部可写。" : $"{bad} 个目录不可写。");
        return bad == 0 ? 0 : 1;
    }

    private static int StatusCommand(string stateDir)
    {
        var store = new QueueStore(stateDir);

        // V3.29.56：有实例在跑就先问它一句（hello/status），把"暂停中 / 正在跑哪个文件"这类
        // 只在内存里的状态显示出来；连不上就照旧看快照文件，不因为一次 IPC 失败少打半张表。
        var live = PipeCall(stateDir, "status", null, 1500);
        if (live is { Ok: true })
        {
            var paused = live.Data?.TryGetValue("paused", out var p) == true && p is true;
            var running = live.Data?.TryGetValue("running", out var r) == true ? r as string : null;
            Console.WriteLine($"运行中的实例：{Program.AppVersion}（IPC v{PipeProtocol.Version}）· 握手正常 · 派发：{(paused ? "已暂停" : "继续")}"
                              + (running is null ? " · 当前没有运行中的段" : $" · 正在跑：{running}"));
        }

        var snapshot = store.Load();

        Console.WriteLine($"状态目录：{store.StateDir}");
        Console.WriteLine($"类型锁：{(snapshot.LockedMediaKind == MediaKind.None ? "无（Idle）" : MediaKinds.KindLabel(snapshot.LockedMediaKind))}");
        Console.WriteLine($"模式：{Modes.Describe(snapshot.Defaults.Mode)}");
        Console.WriteLine($"输出方式：{OutputModeText(snapshot.Defaults)}");

        var batch = snapshot.CurrentBatch;
        if (batch is null)
        {
            Console.WriteLine("当前没有批次。");
        }
        else
        {
            Console.WriteLine($"当前批次：{batch.KindSummary()} / {batch.State} / 段数 {batch.Segments.Count}");
            Console.WriteLine($"  完成 {batch.CountOf(SegmentState.Completed)} · 跳过 {batch.CountOf(SegmentState.Skipped)} · 失败 {batch.CountOf(SegmentState.Failed)} · " +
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
