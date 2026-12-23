using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Fbe.Queue.Core;
using Terminal.Gui.Drivers;
using Terminal.Gui.Input;

namespace Fbe.Tui;

public static partial class SelfTest
{
    private sealed class Check
    {
        public string Area { get; init; } = "";
        public string Name { get; init; } = "";
        public bool Pass { get; init; }
        /// <summary>本机不具备判定条件（例如文件系统把删除虚拟化）时置位：不算通过，也不算失败。</summary>
        public bool Skipped { get; init; }
        public string Detail { get; init; } = "";
    }

    private static readonly List<Check> Results = new();

    /// <param name="requireNoSkip">
    /// V3.29.16：SKIP 只能说明"本机判不了"，不能当通过。CI 上必须每一项都真的判过，
    /// 否则"取消回退删除 partial"这种回归在虚拟化了删除的环境里会静默变成零覆盖。
    /// </param>
    public static int Run(string stateDir, string repoRoot, string logDir, bool withEngines, bool keep, string? workRoot = null,
        bool requireNoSkip = false)
    {
        var work = string.IsNullOrWhiteSpace(workRoot)
            ? CreateWorkDir(Path.GetTempPath())
            : CreateWorkDir(Path.GetFullPath(workRoot));
        var state = Path.Combine(work, "state");
        var logs = Path.Combine(work, "logs");
        var inputs = Path.Combine(work, "in");
        Directory.CreateDirectory(inputs);

        Console.WriteLine($"自检工作目录：{work}");
        Console.WriteLine($"引擎仓库：{repoRoot}");
        Console.WriteLine(withEngines ? "模式：核心 + 真实引擎端到端" : "模式：仅核心逻辑（加 --engines 跑真实引擎）");
        Console.WriteLine();

        try
        {
            // 自检把"新装默认清单根"钉到工作目录：不依赖用户 profile 是否可写（V3.29.22）。
            ManifestPaths.RootOverride = Path.Combine(work, "manifest-root-default");
            var videoDir = MakeDir(inputs, "video");
            var imageDir = MakeDir(inputs, "image");
            var audioDir = MakeDir(inputs, "audio");
            var mixedDir = MakeDir(inputs, "mixed");
            var outputDir = MakeDir(inputs, "outputs");

            WriteDummy(videoDir, "v1.mp4");
            WriteDummy(videoDir, "v2.mkv");
            WriteDummy(imageDir, "i1.jpg");
            WriteDummy(imageDir, "i2.png");
            WriteDummy(audioDir, "a1.wav");
            WriteDummy(mixedDir, "m1.mp4");
            WriteDummy(mixedDir, "m2.jpg");
            WriteDummy(mixedDir, "m3.wav");
            WriteDummy(outputDir, "x.hevc.mp4");
            WriteDummy(outputDir, "y.optimized.jpg");
            WriteDummy(outputDir, "z.ffmpeg-batch.json");
            WriteDummy(outputDir, "real.jpg");

            var before = SnapshotHashes(inputs);

            CoreImportChecks(videoDir, imageDir, audioDir, outputDir);
            CoreTypeLockChecks(state, repoRoot, logs, videoDir, imageDir, audioDir, mixedDir);
            CoreReconcileChecks(state, repoRoot, logs, videoDir);
            CoreSchemaChecks(state);
            CoreContractChecks(state, repoRoot, logs, work, videoDir);
            CorePackVersionChecks(state, repoRoot, logs, work, videoDir);
            CorePipeV1Checks(state, repoRoot, logs, work, videoDir);
            CorePathListChecks(work, repoRoot);
            CoreIntakeChecks();
            CoreSettingsChecks(state, repoRoot, logs, videoDir);
            CorePathParsingChecks(work);
            CoreKeyChecks();
            CoreMetricsChecks();
            CoreThreadChecks(state, repoRoot, logs, work);
            CoreViewSnapshotChecks(state, repoRoot, logs, work);
            CoreStableChecks(work);
            CoreDispatchWiringCheck(state, repoRoot, logs);
            CoreGateChecks(state, repoRoot, logs);
            CoreCancelFallbackChecks(state, repoRoot, logs, work, videoDir);
            CoreProgressPersistChecks(state, repoRoot, logs, work, videoDir);
            CoreWorkerResilienceChecks(state, repoRoot, logs, work, videoDir);
            CoreShutdownLifecycleChecks(state, repoRoot, logs, work, videoDir);
            CoreChunkChecks(state, repoRoot, logs, work, videoDir);
            CoreMirrorRootChecks(state, repoRoot, logs, work);
            CoreVolumeAndSkipChecks(state, repoRoot, logs, work);
            CoreModeChecks(state, repoRoot, logs, videoDir, mixedDir);
            CoreMixedBatchChecks(state, repoRoot, logs, videoDir, mixedDir);
            CorePreflightChecks(state, repoRoot, logs, videoDir);
            CorePolicyChecks(state, repoRoot, logs);
            CoreGpuSamplerChecks(work, repoRoot, logs);
            CoreReportChecks(work, repoRoot, logs);

            if (withEngines)
            {
                EngineChecks(state, repoRoot, logs, work, inputs, before);
                EngineMixedChecks(state, repoRoot, logs, work);
            }

            var after = SnapshotHashes(inputs);
            var changed = before.Keys.Where(k => !after.TryGetValue(k, out var v) || v != before[k]).ToList();
            Add("源文件保护", "全部自检前后源文件 SHA-256 不变", changed.Count == 0,
                changed.Count == 0 ? $"{before.Count} 个文件全部一致" : $"变化：{string.Join(", ", changed.Take(5))}");
        }
        catch (Exception ex)
        {
            Add("自检", "执行未抛异常", false, ex.ToString());
        }
        finally
        {
            ManifestPaths.RootOverride = null;
            if (!keep && Directory.Exists(work))
            {
                try { Directory.Delete(work, true); } catch { /* 忽略 */ }
            }
            else if (Directory.Exists(work))
            {
                Console.WriteLine($"保留工作目录：{work}");
            }
        }

        Console.WriteLine();
        foreach (var check in Results)
        {
            var tag = check.Skipped ? "SKIP" : check.Pass ? "PASS" : "FAIL";
            Console.WriteLine($"  [{tag}] {check.Area} :: {check.Name}（{check.Detail}）");
        }

        var pass = Results.Count(c => c.Pass && !c.Skipped);
        var fail = Results.Count(c => !c.Pass && !c.Skipped);
        var skip = Results.Count(c => c.Skipped);
        Console.WriteLine();
        Console.WriteLine($"自检结果：PASS {pass} / FAIL {fail} / SKIP {skip}（共 {Results.Count} 项）");

        // 项数的单一事实源（Test-Docs-Consistency 会拿它跟 queue/README 与 CODE-MAP 对账）。
        // 加/删断言时同步改这两个常量，忘了就会在这里红。
        var expected = withEngines ? EngineCheckCount : CoreCheckCount;
        if (Results.Count != expected)
        {
            Console.WriteLine($"自检项数与声明不符：实际 {Results.Count} 项，声明 {expected} 项" +
                              "（改断言后同步更新 SelfTest.CoreCheckCount / EngineCheckCount，以及 queue/README 与 CODE-MAP 的 queue-selftest 标记）");
            return 2;
        }

        // SKIP 不是通过：--strict-skip 下只要有一项判不了就红，并把"为什么判不了"再打一遍。
        if (requireNoSkip && skip > 0)
        {
            Console.WriteLine();
            Console.WriteLine($"自检要求零 SKIP（--strict-skip），实际 {skip} 项判不了：");
            foreach (var check in Results.Where(c => c.Skipped))
            {
                Console.WriteLine($"  [SKIP] {check.Area} :: {check.Name}（{check.Detail}）");
            }
            return 1;
        }

        return fail == 0 ? 0 : 1;
    }

    /// <summary>
    /// 自检工作目录：优先 baseDir；不可写（受管环境里 %TEMP% 常被拒）就退到程序目录旁的 .fbe-queue，
    /// 这样 `fbe-queue selftest` 不用先手动改 $env:TEMP 也能跑。
    /// </summary>
    private static string CreateWorkDir(string baseDir)
    {
        var name = "fbe-selftest-" + Guid.NewGuid().ToString("N")[..8];
        var primary = Path.Combine(baseDir, name);
        try
        {
            Directory.CreateDirectory(primary);
            return primary;
        }
        catch (Exception ex) when (ex is UnauthorizedAccessException or IOException)
        {
            var fallback = Path.Combine(AppContext.BaseDirectory, ".fbe-queue", name);
            Directory.CreateDirectory(fallback);
            Console.WriteLine($"自检：{baseDir} 不可写（{ex.GetType().Name}），改用 {fallback}");
            return fallback;
        }
    }

    /// <summary>核心自检项数（不含真实引擎）。与 queue/README、CODE-MAP 的标记对账。</summary>
    public const int CoreCheckCount = 294;

    /// <summary>含真实引擎端到端的项数。</summary>
    public const int EngineCheckCount = 317;

    private static void Add(string area, string name, bool pass, string detail) =>
        Results.Add(new Check { Area = area, Name = name, Pass = pass, Detail = detail });

    /// <summary>本机不具备判定条件时的降级：既不算通过也不算失败，明细里必须写清为什么。</summary>
    private static void AddSkipped(string area, string name, string detail) =>
        Results.Add(new Check { Area = area, Name = name, Skipped = true, Detail = detail });

    /// <summary>
    /// 探针：这台机器上的删除是不是真的生效。某些受管环境（文件系统过滤驱动/快照沙箱）里
    /// DeleteFile 返回成功、文件却仍在——那就无法判定“已删掉”，只能降级成 SKIP。
    /// </summary>
    private static bool ProbeDeleteWorks(string dir)
    {
        var probe = Path.Combine(dir, ".delete-probe-" + Guid.NewGuid().ToString("N")[..8] + ".tmp");
        try
        {
            File.WriteAllText(probe, "x");
            File.Delete(probe);
            return !File.Exists(probe);
        }
        catch
        {
            return false;
        }
    }


    private static void WaitForIdle(QueueService service, TimeSpan timeout)
    {
        var deadline = DateTime.UtcNow + timeout;
        while (DateTime.UtcNow < deadline)
        {
            var batch = service.CurrentBatch;
            if (batch is null || !batch.HasActiveSegments()) return;
            Thread.Sleep(300);
        }
    }

    /// <summary>50ms 一跳地等条件成立；SpinWait.SpinUntil 在等进程启动这类长等待上会空转烧 CPU。</summary>
    private static bool WaitUntil(Func<bool> predicate, TimeSpan timeout)
    {
        var deadline = DateTime.UtcNow + timeout;
        while (DateTime.UtcNow < deadline)
        {
            if (predicate()) return true;
            Thread.Sleep(50);
        }
        return predicate();
    }

    // ---------------- 工具 ----------------

    private static string MakeDir(string root, string name)
    {
        var dir = Path.Combine(root, name);
        Directory.CreateDirectory(dir);
        return dir;
    }

    private static void WriteDummy(string dir, string name)
    {
        var path = Path.Combine(dir, name);
        File.WriteAllBytes(path, Encoding.UTF8.GetBytes("fbe-selftest " + name));
    }

    private static string MakeTempUnsupported(string dir)
    {
        var path = Path.Combine(dir, "note.pdf");
        File.WriteAllBytes(path, Encoding.UTF8.GetBytes("%PDF-1.4 fbe-selftest"));
        return path;
    }

    private static Dictionary<string, string> SnapshotHashes(string root)
    {
        var map = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        if (!Directory.Exists(root)) return map;
        foreach (var file in Directory.GetFiles(root, "*", SearchOption.AllDirectories))
        {
            using var stream = File.OpenRead(file);
            map[file] = Convert.ToHexString(SHA256.HashData(stream));
        }
        return map;
    }

    /// <summary>
    /// 这台机器上有没有可用的 libvips（V3.29.94）。
    /// 口径与 `Compress-Image.ps1` 的 `Resolve-VipsTools` 对齐：`VIPS_HOME`（含"安装根"写法）
    /// 与 PATH 两个来源，且 `vipsheader.exe` 必须与 `vips.exe` 同目录——引擎在两处不一致时是
    /// 直接拒绝，不跨目录拼版本。
    /// 为什么需要这个探针：`selftest --engines` 在只装了 ffmpeg 的新机器上会把图片链路判成
    /// FAIL（引擎起不来），把"缺一个可选依赖"报成"自检有 2 项失败"。缺 libvips 时判不了，
    /// 如实降级成 SKIP 才是对的。
    /// </summary>
    private static (bool Ok, string Detail) ProbeVips()
    {
        var candidates = new List<string>();
        var home = Environment.GetEnvironmentVariable("VIPS_HOME");
        if (!string.IsNullOrWhiteSpace(home))
        {
            candidates.Add(Path.Combine(home, "bin", "vips.exe"));
            candidates.Add(Path.Combine(home, "vips.exe"));
        }
        var pathVar = Environment.GetEnvironmentVariable("PATH") ?? "";
        foreach (var dir in pathVar.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
        {
            var trimmed = dir.Trim().Trim('"');
            if (trimmed.Length == 0) continue;
            candidates.Add(Path.Combine(trimmed, "vips.exe"));
        }

        foreach (var candidate in candidates)
        {
            bool exists;
            try { exists = File.Exists(candidate); }
            catch (Exception ex) when (ex is ArgumentException or IOException or UnauthorizedAccessException) { continue; }
            if (!exists) continue;
            var toolDir = Path.GetDirectoryName(candidate) ?? "";
            var header = Path.Combine(toolDir, "vipsheader.exe");
            if (!File.Exists(header))
            {
                return (false, $"找到 {candidate}，但同目录没有 vipsheader.exe（引擎拒绝跨目录拼版本）");
            }
            return (true, candidate);
        }
        return (false, "VIPS_HOME 与 PATH 都找不到 vips.exe（libvips 是图片链路的可选外部依赖，需单独安装）");
    }

    private static void RunFfmpeg(string arguments)    {
        var psi = new System.Diagnostics.ProcessStartInfo
        {
            FileName = "ffmpeg",
            Arguments = arguments,
            UseShellExecute = false,
            RedirectStandardError = true,
            RedirectStandardOutput = true,
            CreateNoWindow = true
        };
        using var process = System.Diagnostics.Process.Start(psi)!;
        process.StandardOutput.ReadToEnd();
        var err = process.StandardError.ReadToEnd();
        process.WaitForExit();
        if (process.ExitCode != 0)
        {
            throw new InvalidOperationException($"ffmpeg 生成素材失败（exit={process.ExitCode}）：{err}");
        }
    }


}
