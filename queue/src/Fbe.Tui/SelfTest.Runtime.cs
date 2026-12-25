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
    /// <summary>
    /// 线程预算（V3.25.14）：引擎 -1=自动半核、0=交给 ffmpeg 默认、&gt;0=固定；队列必须原样透传。
    /// 以前两处默认都是"全部核"、队列还不传，解码 + 滤镜 + 硬件编码同时满载会把长批次推过高温保护。
    /// </summary>
    private static void CoreThreadChecks(string state, string repoRoot, string logs, string work)
    {
        static string ValueOf(List<string> args, string name)
        {
            var i = args.IndexOf(name);
            return i >= 0 && i + 1 < args.Count ? args[i + 1] : "<missing>";
        }

        var defaults = new BatchSettings();
        Add("线程预算", "解码/滤镜线程默认 -1（自动：引擎按预算函数推导，不默认吃满全部核）",
            defaults.DecoderThreads == -1 && defaults.FilterThreads == -1,
            $"decoder={defaults.DecoderThreads} filter={defaults.FilterThreads}");

        var store = new QueueStore(Path.Combine(state, "thread"));
        var runner = new EngineRunner(store, repoRoot, logs);
        var outRoot = Path.Combine(work, "out-thread-core");
        Directory.CreateDirectory(outRoot);
        var batch = new Batch
        {
            MediaKind = MediaKind.Video,
            Settings = new BatchSettings
            {
                OutputMode = "external",
                OutputRoot = outRoot,
                VideoProfile = "live",
                VideoMinGainPercent = 0
            }
        };
        var seg = new Segment { Inputs = { Path.Combine(work, "t.mp4") } };
        batch.Segments.Add(seg);
        var group = new RunGroup { Segments = new[] { seg } };

        var defArgs = runner.BuildArguments(batch, group, "job-thread-1", "p.json", "r.json", "c.flag");
        var defDecoder = ValueOf(defArgs, "-DecoderThreads");
        var defFilter = ValueOf(defArgs, "-FilterThreads");
        Add("线程预算", "队列显式透传 -DecoderThreads/-FilterThreads（口径与引擎一致）",
            defDecoder == "-1" && defFilter == "-1", $"decoder={defDecoder} filter={defFilter}");

        batch.Settings.DecoderThreads = 3;
        batch.Settings.FilterThreads = 2;
        var setArgs = runner.BuildArguments(batch, group, "job-thread-2", "p.json", "r.json", "c.flag");
        var setDecoder = ValueOf(setArgs, "-DecoderThreads");
        var setFilter = ValueOf(setArgs, "-FilterThreads");
        Add("线程预算", "自定义线程数原样透传（不缩放、不改写）",
            setDecoder == "3" && setFilter == "2", $"decoder={setDecoder} filter={setFilter}");

        // V3.29.130：预估采样透传。默认（8 秒 / 3 点 = 引擎默认）必须一个参数都不多；0 = 关闭；
        // 只有点数偏离 3 才派发 -EstimateSamplePoints，且 0 秒时不再派发点数。范围越界钳到引擎合法区间。
        Add("预估采样", "默认 8 秒 / 3 点，且默认命令行不带任何采样参数（逐字不变）",
            defaults.VideoEstimateSampleSeconds == 8 && defaults.VideoEstimateSamplePoints == 3
            && ValueOf(defArgs, "-EstimateSampleSeconds") == "<missing>"
            && ValueOf(defArgs, "-EstimateSamplePoints") == "<missing>",
            $"seconds={defaults.VideoEstimateSampleSeconds} points={defaults.VideoEstimateSamplePoints} arg={ValueOf(defArgs, "-EstimateSampleSeconds")}");
        batch.Settings.VideoEstimateSampleSeconds = 0;
        batch.Settings.VideoEstimateSamplePoints = 1;
        var estOffArgs = runner.BuildArguments(batch, group, "job-est-1", "p.json", "r.json", "c.flag");
        Add("预估采样", "关（0 秒）派发 -EstimateSampleSeconds 0，且不再派发点数",
            ValueOf(estOffArgs, "-EstimateSampleSeconds") == "0" && ValueOf(estOffArgs, "-EstimateSamplePoints") == "<missing>",
            $"seconds={ValueOf(estOffArgs, "-EstimateSampleSeconds")} points={ValueOf(estOffArgs, "-EstimateSamplePoints")}");
        batch.Settings.VideoEstimateSampleSeconds = 8;
        batch.Settings.VideoEstimateSamplePoints = 1;
        var estFastArgs = runner.BuildArguments(batch, group, "job-est-2", "p.json", "r.json", "c.flag");
        Add("预估采样", "快（8 秒 / 1 点）只派发 -EstimateSamplePoints 1（秒数等于默认不传）",
            ValueOf(estFastArgs, "-EstimateSamplePoints") == "1" && ValueOf(estFastArgs, "-EstimateSampleSeconds") == "<missing>",
            $"seconds={ValueOf(estFastArgs, "-EstimateSampleSeconds")} points={ValueOf(estFastArgs, "-EstimateSamplePoints")}");
        batch.Settings.VideoEstimateSampleSeconds = 99;
        batch.Settings.VideoEstimateSamplePoints = 9;
        var estClampArgs = runner.BuildArguments(batch, group, "job-est-3", "p.json", "r.json", "c.flag");
        Add("预估采样", "越界值钳到引擎合法区间（秒 ≤60，点 ≤5）",
            ValueOf(estClampArgs, "-EstimateSampleSeconds") == "60" && ValueOf(estClampArgs, "-EstimateSamplePoints") == "5",
            $"seconds={ValueOf(estClampArgs, "-EstimateSampleSeconds")} points={ValueOf(estClampArgs, "-EstimateSamplePoints")}");
        batch.Settings.VideoEstimateSampleSeconds = 8;
        batch.Settings.VideoEstimateSamplePoints = 3;
        // V3.29.142：重叠校验默认关闭（命令行不出现 -OverlapVerify）；显式开启才派发，关回去又消失。
        Add("重叠校验", "默认关闭，命令行不出现 -OverlapVerify（逐字不变）",
            !defaults.VideoOverlapVerify && !defArgs.Contains("-OverlapVerify") && ValueOf(defArgs, "-OverlapVerify") == "<missing>",
            $"default={defaults.VideoOverlapVerify} arg={ValueOf(defArgs, "-OverlapVerify")}");
        batch.Settings.VideoOverlapVerify = true;
        var overlapArgs = runner.BuildArguments(batch, group, "job-overlap-1", "p.json", "r.json", "c.flag");
        Add("重叠校验", "开启时派发 -OverlapVerify（不附带其他实验参数）",
            overlapArgs.Contains("-OverlapVerify"),
            $"arg={ValueOf(overlapArgs, "-OverlapVerify")}");
        batch.Settings.VideoOverlapVerify = false;
        var overlapOffArgs = runner.BuildArguments(batch, group, "job-overlap-2", "p.json", "r.json", "c.flag");
        Add("重叠校验", "关回默认后不再派发 -OverlapVerify",
            !overlapOffArgs.Contains("-OverlapVerify"),
            $"arg={ValueOf(overlapOffArgs, "-OverlapVerify")}");
        // V3.29.98：温度保护透传。默认 0 时必须一个参数都不多（对照旧日志逐字不变），
        // 开了就必须把阈值/硬保护/编码中挂起都带上——否则队列里的长批次还是"看着有温控、其实没开"。
        var thermalOff = ValueOf(defArgs, "-ThermalMaxC");
        Add("温度保护", "默认（0）不派发任何温控参数，命令行逐字不变",
            thermalOff == "<missing>" && !defArgs.Contains("-ThermalRequireSensor") && !defArgs.Contains("-ThermalWatchdog"),
            $"maxC={thermalOff}");
        batch.Settings.ThermalMaxC = 85;
        batch.Settings.ThermalRequireSensor = true;
        batch.Settings.ThermalWatchdog = true;
        var thermalArgs = runner.BuildArguments(batch, group, "job-thermal-1", "p.json", "r.json", "c.flag");
        Add("温度保护", "开到 85℃ 时派发阈值 + 硬保护 + 编码中挂起（回差 0 不传，交给引擎按 MaxC-8 算）",
            ValueOf(thermalArgs, "-ThermalMaxC") == "85"
            && thermalArgs.Contains("-ThermalRequireSensor")
            && thermalArgs.Contains("-ThermalWatchdog")
            && !thermalArgs.Contains("-ThermalResumeC"),
            $"maxC={ValueOf(thermalArgs, "-ThermalMaxC")} require={thermalArgs.Contains("-ThermalRequireSensor")} watchdog={thermalArgs.Contains("-ThermalWatchdog")}");
        batch.Settings.ThermalResumeC = 70;
        var thermalResumeArgs = runner.BuildArguments(batch, group, "job-thermal-2", "p.json", "r.json", "c.flag");
        Add("温度保护", "自定义回差原样透传（-ThermalResumeC）",
            ValueOf(thermalResumeArgs, "-ThermalResumeC") == "70", $"resume={ValueOf(thermalResumeArgs, "-ThermalResumeC")}");
        batch.Settings.ThermalMaxC = 0;
        batch.Settings.ThermalResumeC = 0;
        batch.Settings.ThermalRequireSensor = false;
        batch.Settings.ThermalWatchdog = false;

        // V3.29.100：利用率限载透传。同样先钉"默认一个参数不多"，再钉开关与阈值的各自独立——
        // 只观测不节流是正当用法（先量清楚机器），写成"开了 watchdog 才传 observe"就把它弄丢了。
        Add("GPU 利用率", "默认不派发任何利用率参数，命令行逐字不变",
            ValueOf(defArgs, "-GpuUtilMaxPercent") == "<missing>"
            && !defArgs.Contains("-GpuUtilObserve")
            && !defArgs.Contains("-GpuUtilWatchdog")
            && !defArgs.Contains("-GpuUtilPollSeconds"),
            $"max={ValueOf(defArgs, "-GpuUtilMaxPercent")}");
        batch.Settings.GpuUtilObserve = true;
        var gpuObserveArgs = runner.BuildArguments(batch, group, "job-gpu-1", "p.json", "r.json", "c.flag");
        Add("GPU 利用率", "只观测时只派发 -GpuUtilObserve（阈值/间隔留空走引擎默认 90% / 30 秒）",
            gpuObserveArgs.Contains("-GpuUtilObserve")
            && !gpuObserveArgs.Contains("-GpuUtilWatchdog")
            && ValueOf(gpuObserveArgs, "-GpuUtilMaxPercent") == "<missing>"
            && ValueOf(gpuObserveArgs, "-GpuUtilPollSeconds") == "<missing>",
            $"observe={gpuObserveArgs.Contains("-GpuUtilObserve")} max={ValueOf(gpuObserveArgs, "-GpuUtilMaxPercent")}");
        batch.Settings.GpuUtilObserve = false;
        batch.Settings.GpuUtilWatchdog = true;
        batch.Settings.GpuUtilMaxPercent = 80;
        batch.Settings.GpuUtilPollSeconds = 60;
        var gpuWatchArgs = runner.BuildArguments(batch, group, "job-gpu-2", "p.json", "r.json", "c.flag");
        Add("GPU 利用率", "节流模式派发开关 + 阈值 80 + 间隔 60（不传 -GpuUtilObserve）",
            gpuWatchArgs.Contains("-GpuUtilWatchdog")
            && !gpuWatchArgs.Contains("-GpuUtilObserve")
            && ValueOf(gpuWatchArgs, "-GpuUtilMaxPercent") == "80"
            && ValueOf(gpuWatchArgs, "-GpuUtilPollSeconds") == "60",
            $"watchdog={gpuWatchArgs.Contains("-GpuUtilWatchdog")} max={ValueOf(gpuWatchArgs, "-GpuUtilMaxPercent")} poll={ValueOf(gpuWatchArgs, "-GpuUtilPollSeconds")}");
        batch.Settings.GpuUtilObserve = false;
        batch.Settings.GpuUtilWatchdog = false;
        batch.Settings.GpuUtilMaxPercent = 0;
        batch.Settings.GpuUtilPollSeconds = 0;

        // V3.29.104：越线后对后续文件降档。三件事要钉住：默认一个参数不多、开着时数值留空走引擎默认、
        // 以及"只开降档"会自动补一个 -GpuUtilObserve（引擎那边只开降档会直接 throw）。
        Add("后续文件降档", "默认不派发降档参数",
            !defArgs.Contains("-GpuUtilDownshift"), $"downshift={defArgs.Contains("-GpuUtilDownshift")}");
        batch.Settings.GpuUtilObserve = true;
        batch.Settings.GpuUtilDownshift = true;
        var gpuShiftArgs = runner.BuildArguments(batch, group, "job-gpu-3", "p.json", "r.json", "c.flag");
        Add("后续文件降档", "开着时派发 -GpuUtilDownshift，档位数值留空走引擎默认（2 / +4 / +2 / 2 档）",
            gpuShiftArgs.Contains("-GpuUtilDownshift")
            && ValueOf(gpuShiftArgs, "-GpuUtilDownshiftAfterFiles") == "<missing>"
            && ValueOf(gpuShiftArgs, "-GpuUtilDownshiftQpStep") == "<missing>"
            && ValueOf(gpuShiftArgs, "-GpuUtilDownshiftCrfStep") == "<missing>"
            && ValueOf(gpuShiftArgs, "-GpuUtilDownshiftMaxSteps") == "<missing>",
            $"downshift={gpuShiftArgs.Contains("-GpuUtilDownshift")} after={ValueOf(gpuShiftArgs, "-GpuUtilDownshiftAfterFiles")}");
        batch.Settings.GpuUtilObserve = false;
        var gpuShiftOnlyArgs = runner.BuildArguments(batch, group, "job-gpu-4", "p.json", "r.json", "c.flag");
        Add("后续文件降档", "只开降档时自动补 -GpuUtilObserve（否则引擎启动即拒）",
            gpuShiftOnlyArgs.Contains("-GpuUtilDownshift") && gpuShiftOnlyArgs.Contains("-GpuUtilObserve"),
            $"downshift={gpuShiftOnlyArgs.Contains("-GpuUtilDownshift")} observe={gpuShiftOnlyArgs.Contains("-GpuUtilObserve")}");
        batch.Settings.GpuUtilDownshift = false;

        // V3.29.132（P2-3）：队列侧 --gpu-sample 与引擎侧 GPU 采样同一时间只留一个来源。
        // 纯观测：队列侧采样开启时不再向引擎传 -GpuUtilObserve，关掉队列侧后恢复；
        // 节流/降档：必须由引擎自己采样，判定为控制采样（队列侧让位），不能当纯观测抑制。
        batch.Settings.GpuUtilObserve = true;
        batch.Settings.GpuUtilMaxPercent = 85;
        batch.Settings.GpuUtilPollSeconds = 20;
        runner.QueueGpuSamplerActive = true;
        var gpuQueueOnlyArgs = runner.BuildArguments(batch, group, "job-gpu-5", "p.json", "r.json", "c.flag");
        runner.QueueGpuSamplerActive = false;
        var gpuEngineOnlyArgs = runner.BuildArguments(batch, group, "job-gpu-6", "p.json", "r.json", "c.flag");
        Add("GPU 采样互斥", "队列侧采样开启时纯观测不再向引擎派发 -GpuUtilObserve；队列侧关闭后恢复",
            !gpuQueueOnlyArgs.Contains("-GpuUtilObserve")
            && !gpuQueueOnlyArgs.Contains("-GpuUtilPollSeconds")
            && !gpuQueueOnlyArgs.Contains("-GpuUtilMaxPercent")
            && gpuEngineOnlyArgs.Contains("-GpuUtilObserve")
            && gpuEngineOnlyArgs.Contains("-GpuUtilPollSeconds")
            && gpuEngineOnlyArgs.Contains("-GpuUtilMaxPercent")
            && BatchSettingsEngineAdapter.IsPureGpuObserve(batch.Settings)
            && !BatchSettingsEngineAdapter.RequiresEngineGpuControlSampling(batch.Settings),
            $"queueOnlyObserve={gpuQueueOnlyArgs.Contains("-GpuUtilObserve")} engineOnlyObserve={gpuEngineOnlyArgs.Contains("-GpuUtilObserve")}");
        batch.Settings.GpuUtilMaxPercent = 0;
        batch.Settings.GpuUtilPollSeconds = 0;
        batch.Settings.GpuUtilWatchdog = true;
        var gpuControlArgs = runner.BuildArguments(batch, group, "job-gpu-7", "p.json", "r.json", "c.flag");
        var watchdogNeedsEngine = BatchSettingsEngineAdapter.RequiresEngineGpuControlSampling(batch.Settings)
            && !BatchSettingsEngineAdapter.IsPureGpuObserve(batch.Settings)
            && gpuControlArgs.Contains("-GpuUtilWatchdog");
        batch.Settings.GpuUtilWatchdog = false;
        batch.Settings.GpuUtilDownshift = true;
        var downshiftNeedsEngine = BatchSettingsEngineAdapter.RequiresEngineGpuControlSampling(batch.Settings)
            && !BatchSettingsEngineAdapter.IsPureGpuObserve(batch.Settings);
        batch.Settings.GpuUtilDownshift = false;
        batch.Settings.GpuUtilObserve = false;
        Add("GPU 采样互斥", "引擎侧节流/降档判定为控制采样（队列侧采样器让位），不当作纯观测抑制",
            watchdogNeedsEngine && downshiftNeedsEngine,
            $"watchdogNeedsEngine={watchdogNeedsEngine} downshiftNeedsEngine={downshiftNeedsEngine}");

        // V3.29.14：F10 改日志目录之后，新派发要走新目录；显式传入的目录优先（一次派发内只读一次，
        // 不会把同一个 job 的 -LogDirectory 与 queue-<jobId>.log 劈到两个目录）。
        var originalLogDir = runner.LogDir;
        var logA = Path.Combine(work, "logdir-a");
        var logB = Path.Combine(work, "logdir-b");
        runner.SetLogDirectory(logA);
        var logArgsA = runner.BuildArguments(batch, group, "job-log-1", "p.json", "r.json", "c.flag");
        runner.SetLogDirectory(logB);
        var logArgsB = runner.BuildArguments(batch, group, "job-log-2", "p.json", "r.json", "c.flag");
        var logArgsPinned = runner.BuildArguments(batch, group, "job-log-3", "p.json", "r.json", "c.flag", logA);
        runner.SetLogDirectory(originalLogDir);
        Add("日志目录", "改目录后新派发走新目录；显式传入的目录优先",
            ValueOf(logArgsA, "-LogDirectory") == Path.Combine(logA, "jobs", "job-log-1") &&
            ValueOf(logArgsB, "-LogDirectory") == Path.Combine(logB, "jobs", "job-log-2") &&
            ValueOf(logArgsPinned, "-LogDirectory") == Path.Combine(logA, "jobs", "job-log-3"),
            $"a={ValueOf(logArgsA, "-LogDirectory")} b={ValueOf(logArgsB, "-LogDirectory")} pinned={ValueOf(logArgsPinned, "-LogDirectory")}");

        // V3.29.22：清单主目录与日志目录解耦。解析只看磁盘：快照里记的 > <日志>\manifests 有清单 > 默认根。
        var seedRoot = Path.Combine(work, "seed-log");
        Directory.CreateDirectory(Path.Combine(seedRoot, "manifests"));
        File.WriteAllText(Path.Combine(seedRoot, "manifests", "seed.ffmpeg-batch.json"), "{}");
        var seededDir = ManifestPaths.Resolve("", seedRoot);
        var freshDir = ManifestPaths.Resolve("", Path.Combine(work, "empty-log"));
        var configuredDir = ManifestPaths.Resolve(Path.Combine(work, "cfg-manifests"), seedRoot);
        Add("清单主目录", "升级种子取 <日志>\\manifests，新装落 LOCALAPPDATA，快照里记的优先",
            seededDir == Path.Combine(seedRoot, "manifests")
            && freshDir == ManifestPaths.DefaultRoot
            && configuredDir == Path.GetFullPath(Path.Combine(work, "cfg-manifests")),
            $"seeded={seededDir} fresh={freshDir} configured={configuredDir}");

        // V3.29.14/3.29.22：源文件旁模式把侧车清单写进固定的主目录，素材目录只留产物；
        // 引擎按产物绝对路径算清单名，所以下一次运行仍能找回同一份清单续跑。
        var manifestRootA = Path.Combine(work, "manifest-root-a");
        var originalManifestDir = runner.ManifestDirectory;
        runner.SetManifestDirectory(manifestRootA);
        var sourceBatch = new Batch
        {
            MediaKind = MediaKind.Video,
            Settings = new BatchSettings { OutputMode = "source" }
        };
        var sourceGroup = new RunGroup { Segments = new[] { new Segment { Inputs = { Path.Combine(work, "s.mp4") } } } };
        var sourceArgs = runner.BuildArguments(sourceBatch, sourceGroup, "job-src-1", "p.json", "r.json", "c.flag", logA);
        var manifestArg = ValueOf(sourceArgs, "-ManifestDirectory");
        Add("清单落点", "源文件旁模式把清单写进固定的主目录（不再跟日志目录走）",
            manifestArg == manifestRootA, $"manifestDir={manifestArg}");

        // 换日志目录后清单落点不变：F10 只换日志，不打断续跑。
        var sourceArgsB = runner.BuildArguments(sourceBatch, sourceGroup, "job-src-2", "p.json", "r.json", "c.flag", logB);
        Add("清单落点", "改日志目录后清单主目录不变",
            ValueOf(sourceArgsB, "-ManifestDirectory") == manifestRootA,
            $"logA→{manifestArg} logB→{ValueOf(sourceArgsB, "-ManifestDirectory")}");

        // 服务层：解析后写回快照；之后改日志目录只换日志，快照里的清单主目录不动。
        var mfState = new QueueStore(Path.Combine(state, "manifest-dir"));
        var mfLogA = Path.Combine(work, "mf-log-a");
        var mfLogB = Path.Combine(work, "mf-log-b");
        using (var mfService = new QueueService(mfState, repoRoot, mfLogA))
        {
            var resolvedDir = mfService.ManifestDirectory;
            var persistedDir = mfState.Load().ManifestDirectory;
            mfService.TrySetLogDirectory(mfLogB, out _);
            Add("清单主目录", "QueueService 解析后写回快照，改日志目录后主目录不变",
                resolvedDir.Length > 0
                && string.Equals(persistedDir, resolvedDir, StringComparison.OrdinalIgnoreCase)
                && string.Equals(mfService.ManifestDirectory, resolvedDir, StringComparison.OrdinalIgnoreCase)
                && string.Equals(mfService.LogDirectory, Path.GetFullPath(mfLogB), StringComparison.OrdinalIgnoreCase),
                $"resolved={resolvedDir} snapshot={persistedDir} after={mfService.ManifestDirectory} log={mfService.LogDirectory}");
        }

        // V3.29.53（R3 读取链第 2 层）：换主目录时旧值要进历史链，并写成 <新主目录>\.legacy-dirs.txt
        // 给引擎读。当前主目录自己不能出现在这份列表里，重复启动不能重复追加。
        var lcState = new QueueStore(Path.Combine(state, "legacy-dirs"));
        var lcA = Path.Combine(work, "mf-legacy-a");
        var lcB = Path.Combine(work, "mf-legacy-b");
        var lcLog = Path.Combine(work, "mf-legacy-log");
        Directory.CreateDirectory(lcA);
        Directory.CreateDirectory(lcB);

        using (var lcService = new QueueService(lcState, repoRoot, lcLog))
        {
            var initial = lcService.ManifestDirectory;   // 自检把默认根钉在临时目录，起手就有值
            var okA = lcService.SetManifestDirectory(lcA, out var errA);
            var afterA = lcState.Load();
            var okB = lcService.SetManifestDirectory(lcB, out var errB);
            var afterB = lcState.Load();
            var fileB = Path.Combine(lcB, ".legacy-dirs.txt");
            var lines = File.Exists(fileB) ? File.ReadAllLines(fileB) : Array.Empty<string>();

            using (var lcAgain = new QueueService(lcState, repoRoot, lcLog))
            {
                var after = lcState.Load().LegacyManifestDirectories;
                Add("清单主目录", "换主目录后旧值进历史链、写成 .legacy-dirs.txt、重复启动不重复追加",
                    okA && okB && errA.Length == 0 && errB.Length == 0
                    && string.Equals(afterA.ManifestDirectory, Path.GetFullPath(lcA), StringComparison.OrdinalIgnoreCase)
                    && afterA.LegacyManifestDirectories.Count == 1
                    && string.Equals(afterA.LegacyManifestDirectories[0], initial, StringComparison.OrdinalIgnoreCase)
                    && string.Equals(afterB.ManifestDirectory, Path.GetFullPath(lcB), StringComparison.OrdinalIgnoreCase)
                    && afterB.LegacyManifestDirectories.Count == 2
                    && afterB.LegacyManifestDirectories.Count(d => string.Equals(d, Path.GetFullPath(lcA), StringComparison.OrdinalIgnoreCase)) == 1
                    && !afterB.LegacyManifestDirectories.Any(d => string.Equals(d, Path.GetFullPath(lcB), StringComparison.OrdinalIgnoreCase))
                    && lines.Count(l => string.Equals(l.TrimEnd('\\', '/'), lcA.TrimEnd('\\', '/'), StringComparison.OrdinalIgnoreCase)) == 1
                    && string.Equals(lcAgain.ManifestDirectory, Path.GetFullPath(lcB), StringComparison.OrdinalIgnoreCase)
                    && after.Count == 2
                    && after.Count(d => string.Equals(d, Path.GetFullPath(lcA), StringComparison.OrdinalIgnoreCase)) == 1,
                    $"initial={initial} A=[{string.Join(",", afterA.LegacyManifestDirectories)}] " +
                    $"B=[{string.Join(",", afterB.LegacyManifestDirectories)}] file={lines.Length}行 restart=[{string.Join(",", after)}] err={errA}{errB}");
            }
        }

        // V3.29.20：三个引擎都声明了 -ManifestDirectory，源文件旁模式一律集中清单（混合批次同规则）。
        var audioSourceBatch = new Batch
        {
            MediaKind = MediaKind.Audio,
            Settings = new BatchSettings { OutputMode = "source" }
        };
        var audioSourceGroup = new RunGroup { Segments = new[] { new Segment { Inputs = { Path.Combine(work, "s.wav") } } } };
        var audioSourceArgs = runner.BuildArguments(audioSourceBatch, audioSourceGroup, "job-src-a", "p.json", "r.json", "c.flag", logA);
        var imageSourceBatch = new Batch
        {
            MediaKind = MediaKind.Image,
            Settings = new BatchSettings { OutputMode = "source" }
        };
        var imageSourceGroup = new RunGroup { Segments = new[] { new Segment { Inputs = { Path.Combine(work, "s.jpg") } } } };
        var imageSourceArgs = runner.BuildArguments(imageSourceBatch, imageSourceGroup, "job-src-i", "p.json", "r.json", "c.flag", logA);
        Add("清单落点", "源文件旁模式三个引擎都传 -ManifestDirectory（混合批次同一条规则）",
            ValueOf(audioSourceArgs, "-ManifestDirectory") == manifestRootA
            && ValueOf(imageSourceArgs, "-ManifestDirectory") == manifestRootA,
            $"audio={ValueOf(audioSourceArgs, "-ManifestDirectory")} image={ValueOf(imageSourceArgs, "-ManifestDirectory")}");
        runner.SetManifestDirectory(originalManifestDir);

        // V3.29.20：-ReplaceUntracked 是"替换没有清单的同名产物"的唯一放行，三种媒体同一口径：
        // 源目录输出 + 开关打开才派发；外部输出没有"无清单产物"这回事。
        // 默认关闭时命令行必须逐字不变——否则老批次的指纹/行为都会被这次改动带偏。
        var replaceBatch = new Batch
        {
            MediaKind = MediaKind.Video,
            Settings = new BatchSettings { OutputMode = "source", VideoReplaceUntracked = true }
        };
        var replaceArgs = runner.BuildArguments(replaceBatch, sourceGroup, "job-rep-1", "p.json", "r.json", "c.flag", logA);
        var keepBatch = new Batch { MediaKind = MediaKind.Video, Settings = new BatchSettings { OutputMode = "source" } };
        var keepArgs = runner.BuildArguments(keepBatch, sourceGroup, "job-rep-2", "p.json", "r.json", "c.flag", logA);
        var extBatch = new Batch
        {
            MediaKind = MediaKind.Video,
            Settings = new BatchSettings { OutputMode = "external", OutputRoot = Path.Combine(work, "rep-out"), VideoReplaceUntracked = true }
        };
        var extArgs = runner.BuildArguments(extBatch, sourceGroup, "job-rep-3", "p.json", "r.json", "c.flag", logA);
        var audioReplaceBatch = new Batch
        {
            MediaKind = MediaKind.Audio,
            Settings = new BatchSettings { OutputMode = "source", VideoReplaceUntracked = true }
        };
        var audioReplaceArgs = runner.BuildArguments(audioReplaceBatch, audioSourceGroup, "job-rep-4", "p.json", "r.json", "c.flag", logA);
        var imageReplaceBatch = new Batch
        {
            MediaKind = MediaKind.Image,
            Settings = new BatchSettings { OutputMode = "source", VideoReplaceUntracked = true }
        };
        var imageReplaceArgs = runner.BuildArguments(imageReplaceBatch, imageSourceGroup, "job-rep-5", "p.json", "r.json", "c.flag", logA);
        Add("覆盖无清单", "-ReplaceUntracked 只在 源目录输出 · 开关打开 时派发（视频/音频/图片一致）",
            replaceArgs.Contains("-ReplaceUntracked")
            && audioReplaceArgs.Contains("-ReplaceUntracked")
            && imageReplaceArgs.Contains("-ReplaceUntracked")
            && !keepArgs.Contains("-ReplaceUntracked")
            && !extArgs.Contains("-ReplaceUntracked"),
            $"视频={replaceArgs.Contains("-ReplaceUntracked")} 音频={audioReplaceArgs.Contains("-ReplaceUntracked")} " +
            $"图片={imageReplaceArgs.Contains("-ReplaceUntracked")} 开关关={keepArgs.Contains("-ReplaceUntracked")} " +
            $"外部输出={extArgs.Contains("-ReplaceUntracked")}");

        // V3.29.14：拖入/粘贴的路径按当前模式过滤：视频批次只收视频（目录照收），
        // 图片、非媒体、不存在的路径分别计数且不重复入队。
        var dropDir = Path.Combine(work, "drop-core");
        Directory.CreateDirectory(dropDir);
        var dropVideo = Path.Combine(dropDir, "a.mp4");
        var dropImage = Path.Combine(dropDir, "b.jpg");
        var dropText = Path.Combine(dropDir, "c.txt");
        File.WriteAllText(dropVideo, "v");
        File.WriteAllText(dropImage, "i");
        File.WriteAllText(dropText, "t");
        var dropped = QueueTui.SelectDropPaths(
            new[] { dropVideo, dropImage, dropText, dropVideo, Path.Combine(dropDir, "nope.mp4"), dropDir },
            MediaKind.Video, out var dropNonMedia, out var dropOtherKind, out var dropMissing);
        Add("拖入", "按当前模式过滤（视频批次收视频与目录，图片/非媒体/缺失分别计数，重复路径去重）",
            dropped.Count == 2 && dropped.Contains(dropVideo) && dropped.Contains(dropDir)
            && dropOtherKind == 1 && dropNonMedia == 1 && dropMissing == 1,
            $"accepted={dropped.Count} other={dropOtherKind} nonMedia={dropNonMedia} missing={dropMissing}");

        // V3.29.14：空闲行显示刚完成那个任务的状态、耗时、压缩率与本批累计节省。
        var doneBatch = new Batch
        {
            MediaKind = MediaKind.Video,
            Settings = new BatchSettings { OutputMode = "external", OutputRoot = outRoot, VideoProfile = "live" }
        };
        var startedUtc = DateTime.UtcNow.AddSeconds(-20);
        doneBatch.Segments.Add(new Segment
        {
            Inputs = { Path.Combine(work, "done.mp4") },
            State = SegmentState.Completed,
            SourceBytes = 1000,
            OutputBytes = 600,
            StartedUtc = startedUtc,
            FinishedUtc = startedUtc.AddSeconds(12),
            FileStatus = "SUCCESS"
        });
        var lastDoneLine = QueueTui.BuildLastDoneLine(doneBatch, DateTime.UtcNow);
        Add("完成显示", "空闲行给出最近完成任务的 状态/耗时/压缩率/本批总节省",
            lastDoneLine.Contains("最近完成") && lastDoneLine.Contains("完成")
            && lastDoneLine.Contains("12s") && lastDoneLine.Contains("压缩率 40%")
            && lastDoneLine.Contains("总节省 400 B"),
            lastDoneLine);
    }

    /// <summary>
    /// 稳定文件判定（V3.25.14）：窗口内多次采样，抓"拷贝中途停顿"；--force-unstable 可以强行收下。
    /// </summary>
    private static void CoreStableChecks(string work)
    {
        var dir = Path.Combine(work, "stable-core");
        Directory.CreateDirectory(dir);
        var mover = new ImportService();
        var options = new ImportOptions
        {
            StableSeconds = 1,
            StableSamples = 3,
            KnownPaths = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        };

        static string MakeGrowing(DirectoryInfo d, string name, int writeMilliseconds)
        {
            var path = Path.Combine(d.FullName, name);
            File.WriteAllBytes(path, new byte[1024]);
            var stop = DateTime.UtcNow.AddMilliseconds(writeMilliseconds);
            Task.Run(() =>
            {
                while (DateTime.UtcNow < stop)
                {
                    try
                    {
                        using var fs = new FileStream(path, FileMode.Append, FileAccess.Write, FileShare.ReadWrite);
                        fs.Write(new byte[256]);
                        fs.Flush();
                    }
                    catch { /* 采样期间被删/被锁都算"不稳定" */ }
                    Thread.Sleep(100);
                }
            });
            return path;
        }

        var growing = MakeGrowing(new DirectoryInfo(dir), "growing.mp4", 1600);

        var strict = mover.Scan(new[] { growing }, options);
        Add("稳定判定", "多次采样抓住仍在写入的文件（不再只比两个点）",
            strict.Candidates.Count == 0
            && strict.Rejected.Any(r => r.Reason == RejectReason.Unstable
                                        && r.Message.Contains("次采样", StringComparison.Ordinal)),
            strict.Rejected.Count == 0 ? "没有拒绝项" : strict.Rejected[0].Message);

        var growingForce = MakeGrowing(new DirectoryInfo(dir), "growing-force.mp4", 4000);
        var forced = mover.Scan(new[] { growingForce }, new ImportOptions
        {
            StableSeconds = 1,
            StableSamples = 3,
            ForceUnstable = true,
            KnownPaths = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        });
        Add("稳定判定", "ForceUnstable 强行收下并单独记账（与正常候选分开）",
            forced.Candidates.Count == 1 && forced.UnstableAccepted.Count == 1
            && forced.Candidates[0].Path.Equals(growingForce, StringComparison.OrdinalIgnoreCase),
            $"候选={forced.Candidates.Count} 强制={forced.UnstableAccepted.Count}");

        var settled = Path.Combine(dir, "settled.mp4");
        File.WriteAllBytes(settled, new byte[2048]);
        File.SetLastWriteTimeUtc(settled, DateTime.UtcNow.AddMinutes(-5));
        var pass = mover.Scan(new[] { settled }, options);
        Add("稳定判定", "已经定下来的文件正常通过（不误判）",
            pass.Candidates.Count == 1 && pass.UnstableAccepted.Count == 0,
            $"候选={pass.Candidates.Count} 拒绝={pass.Rejected.Count}");
    }

    /// <summary>
    /// 派发线程接线：TUI 必须用 QueueTui.CreateService（自带 StartWorker）。
    /// V3.25.10 之前的 TUI 漏了这一步，F5 有提示但队列永远 Idle；自检因为手动调 StartWorker 没抓到。
    /// </summary>
    private static void CoreDispatchWiringCheck(string state, string repoRoot, string logs)
    {
        var plainStore = new QueueStore(Path.Combine(state, "wiring-plain"));
        using var plain = new QueueService(plainStore, repoRoot, logs);
        var plainHasWorker = plain.IsWorkerRunning;

        var tuiStore = new QueueStore(Path.Combine(state, "wiring-tui"));
        using var tui = QueueTui.CreateService(tuiStore, repoRoot, logs);

        Add("队列", "TUI 建的服务自带派发线程（漏掉就是永远 Idle）",
            !plainHasWorker && tui.IsWorkerRunning,
            $"裸服务 worker={plainHasWorker}，TUI 服务 worker={tui.IsWorkerRunning}");
    }

    /// <summary>
    /// 压制门禁：派发前先验输出目录可写，失败时把引擎自己喊的那句话透出来。
    /// V3.25.11 之前 8 个段各起一次 pwsh、各报一次 Access denied，界面上只剩"result.json 缺失"。
    /// </summary>
    private static void CoreGateChecks(string state, string repoRoot, string logs)
    {
        var dir = Path.Combine(state, "gate");
        Directory.CreateDirectory(dir);

        Add("门禁", "可写目录探针通过", QueueService.CanWriteDirectory(dir), dir);

        var blocker = Path.Combine(dir, "not-a-dir");
        File.WriteAllText(blocker, "x");
        var blocked = Path.Combine(blocker, "child");
        Add("门禁", "父路径是文件时探针判为不可写", !QueueService.CanWriteDirectory(blocked), blocked);

        var log = Path.Combine(dir, "engine-fail.log");
        File.WriteAllLines(log, new[]
        {
            "[queue] 启动 Video job=abc",
            "\u001b[31;1mCompress-Video.ps1: 调用“CreateDirectory”时发生异常：“Access to the path 'D:\\x\\_logs' is denied.”\u001b[0m",
            ""
        });
        var tail = EngineRunner.ReadErrorTail(log);
        Add("门禁", "失败原因从引擎日志尾部提取（去 ANSI、跳过 [queue] 行）",
            tail is not null && tail.Contains("Access to the path") && !tail.Contains("[queue]"),
            tail ?? "(null)");

        // Start() 拒绝启动：输出根本落不下去时，段必须留在 Pending，并给一条能照着做的提示。
        var inDir = Path.Combine(state, "gate-in");
        Directory.CreateDirectory(inDir);
        var input = Path.Combine(inDir, "a.mp4");
        File.WriteAllBytes(input, Encoding.UTF8.GetBytes("fbe-selftest gate"));
        var gateStore = new QueueStore(Path.Combine(state, "gate-start"));
        using var gateService = QueueTui.CreateService(gateStore, repoRoot, logs);
        var messages = new List<string>();
        gateService.Message += m => { lock (messages) messages.Add(m); };
        gateService.Add(new[] { input }, new BatchSettings
        {
            OutputMode = "external",
            OutputRoot = blocked,          // 父路径是文件：CreateDirectory 必然失败
            VideoProfile = "live",
            VideoMinGainPercent = 0
        });
        gateService.Start();
        Thread.Sleep(300);
        var stillPending = gateService.CurrentBatch?.Segments.All(s => s.State == SegmentState.Pending) ?? false;
        var gateSaid = false;
        lock (messages) gateSaid = messages.Any(m => m.Contains("不可写") && m.Contains("--out"));
        Add("门禁", "输出目录不可写时 Start 拒绝派发并给出改法",
            stillPending && gateSaid,
            $"段数={gateService.CurrentBatch?.Segments.Count ?? -1} 状态={string.Join(",", gateService.CurrentBatch?.Segments.Select(s => s.State) ?? Array.Empty<SegmentState>())} 批次={gateService.CurrentBatch?.State} / 提示含改法={gateSaid}");

        // 加了文件再换输出方式：批次必须跟着改，否则 F5 永远按入队时的旧设置派发，
        // 用户看到的就是"每种输出方式都不可写"。
        var propIn = Path.Combine(state, "prop-in");
        Directory.CreateDirectory(propIn);
        var propFile = Path.Combine(propIn, "p.mp4");
        File.WriteAllBytes(propFile, Encoding.UTF8.GetBytes("fbe-selftest prop"));
        var propStore = new QueueStore(Path.Combine(state, "prop"));
        using var propService = QueueTui.CreateService(propStore, repoRoot, logs);
        propService.Add(new[] { propFile }, new BatchSettings
        {
            OutputMode = "source",
            VideoProfile = "live",
            VideoMinGainPercent = 0
        });
        var propOut = Path.Combine(state, "prop-out");
        Directory.CreateDirectory(propOut);
        Program.ApplyOverrides(propService, null, propOut, null, null);
        var propBatch = propService.CurrentBatch;
        var propOk = propBatch is not null
                     && string.Equals(propBatch.Settings.OutputMode, "external", StringComparison.OrdinalIgnoreCase)
                     && string.Equals(propBatch.Settings.OutputRoot, Path.GetFullPath(propOut), StringComparison.OrdinalIgnoreCase);
        Add("门禁", "加了文件再改输出方式，未开跑的批次跟着改",
            propOk,
            $"批次 OutputMode={propBatch?.Settings.OutputMode} / root={propBatch?.Settings.OutputRoot}");
    }

    private static void CoreChunkChecks(string state, string repoRoot, string logs, string work, string videoDir)
    {
        Add("分块派发", "默认 ChunkSize = 1（保持每文件一个进程）",
            new BatchSettings().ChunkSize == 1, $"ChunkSize={new BatchSettings().ChunkSize}");

        var store = new QueueStore(Path.Combine(state, "chunk"));
        var runner = new EngineRunner(store, repoRoot, logs);
        var outRoot = Path.Combine(work, "out-chunk-core");
        Directory.CreateDirectory(outRoot);

        var batch = new Batch
        {
            MediaKind = MediaKind.Video,
            Settings = new BatchSettings
            {
                OutputMode = "external",
                OutputRoot = outRoot,
                VideoProfile = "live",
                VideoMinGainPercent = 0
            }
        };
        var s1 = new Segment { Inputs = { Path.Combine(videoDir, "v1.mp4") } };
        var s2 = new Segment { Inputs = { Path.Combine(videoDir, "v2.mkv") } };
        batch.Segments.Add(s1);
        batch.Segments.Add(s2);

        var singleArgs = runner.BuildArguments(batch, new RunGroup { Segments = new[] { s1 } },
            "job-single", "p.json", "r.json", "c.flag");
        Add("分块派发", "单文件分组仍走 -InputPath（不产生列表文件）",
            singleArgs.Contains("-InputPath") && !singleArgs.Contains("-InputListPath"),
            string.Join(" ", singleArgs.Take(8)) + " …");

        var groupArgs = runner.BuildArguments(batch, new RunGroup { Segments = new[] { s1, s2 } },
            "job-chunk", "p.json", "r.json", "c.flag");
        var listIdx = groupArgs.IndexOf("-InputListPath");
        var listPath = listIdx >= 0 && listIdx + 1 < groupArgs.Count ? groupArgs[listIdx + 1] : "";
        var lines = listIdx >= 0 && File.Exists(listPath) ? File.ReadAllLines(listPath) : Array.Empty<string>();
        var bytes = listIdx >= 0 && File.Exists(listPath) ? File.ReadAllBytes(listPath) : Array.Empty<byte>();
        var noBom = bytes.Length < 3 || !(bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF);
        var inJobsDir = listPath.StartsWith(Path.GetFullPath(store.JobsDir), StringComparison.OrdinalIgnoreCase);
        Add("分块派发", "多文件分组改用 -InputListPath（列表落在队列 jobs 目录、UTF-8 无 BOM）",
            listIdx >= 0 && lines.Length == 2 && noBom && inJobsDir && !groupArgs.Contains("-InputPath"),
            $"列表 {lines.Length} 行 / BOM={!noBom} / 在 jobs 目录={inJobsDir}");
    }

    // ---------------- Intake 拆分与模型克隆（V3.29.58，ARCHITECTURE §4.2） ----------------

    /// <summary>
    /// §4.2 把 <c>QueueService</c> 按职责拆 partial 时配的两件事：拆完还是同一个类型（拆文件不拆语义）、
    /// 以及 <c>Segment</c> / <c>BatchSettings</c> / <c>Batch</c> 的每个可写属性都被对应 Clone 覆盖。
    /// 后者是"漏一个不报错、只在界面上显示错值"的那类缺陷——注释里写了三遍"新增字段要补 Clone"，
    /// 靠人记不住，这里用反射逐个属性改一遍再比。
    /// </summary>
    private static void CoreIntakeChecks()
    {
        // 只拆文件：Add / ApplyAddLocked 仍在 QueueService 上（partial 合并后是同一个类型），
        // 并且没有为了拆分另立一个 Intake 类型把状态掰成两半。
        var type = typeof(QueueService);
        var applyAdd = type.GetMethod("ApplyAddLocked", BindingFlags.Instance | BindingFlags.NonPublic);
        var knownPaths = type.GetMethod("KnownPathsLocked", BindingFlags.Instance | BindingFlags.NonPublic);
        var strayIntake = type.Assembly.GetTypes().Any(t => t.Name is "Intake" or "QueueIntake" or "IntakeService");
        Add("Intake 拆分", "拆 partial 后仍是同一个 QueueService：Add / ApplyAddLocked / KnownPathsLocked 都在它上面，没有另立 Intake 类型",
            typeof(QueueService).GetMethod("Add") is not null && applyAdd is not null && knownPaths is not null
            && !strayIntake && type.IsSealed && !type.IsAbstract,
            $"Add={(type.GetMethod("Add") is not null)} ApplyAddLocked={(applyAdd is not null)} KnownPathsLocked={(knownPaths is not null)} 多余的 Intake 类型={strayIntake}");

        // 每个拒绝理由都要有中文文案：漏一个只会在"没有可入队的文件"里冒出英文枚举名。
        var missingLabels = Enum.GetValues<RejectReason>()
            .Where(reason => QueueService.ReasonLabel(reason) == reason.ToString())
            .Select(reason => reason.ToString())
            .ToList();
        Add("Intake 拆分", "每个 RejectReason 都有中文文案（不会把枚举名漏给用户）",
            missingLabels.Count == 0,
            missingLabels.Count == 0
                ? $"{Enum.GetValues<RejectReason>().Length} 个理由全部有文案"
                : $"缺文案：{string.Join(", ", missingLabels)}");

        // Clone 覆盖：把每个可写属性都改成探测值，再克隆，逐个对比。
        var segment = new Segment { Id = "seg-probe", Inputs = { @"D:\probe\a.mkv" } };
        MutateAllWritable(segment, "seg");
        var segmentMiss = FirstPropertyNotCopied(segment, segment.Clone(), "Segment");
        Add("模型克隆", "Segment.Clone 覆盖每个可写属性（Inputs 还是独立列表，不是共用同一个 List）",
            segmentMiss is null && !ReferenceEquals(segment.Inputs, segment.Clone().Inputs),
            segmentMiss ?? "全部属性都被复制");

        var settings = new BatchSettings();
        MutateAllWritable(settings, "set");
        var settingsMiss = FirstPropertyNotCopied(settings, settings.Clone(), "BatchSettings");
        Add("模型克隆", "BatchSettings.Clone 覆盖每个可写属性（含 OutputRoots 字典是副本）",
            settingsMiss is null && !ReferenceEquals(settings.OutputRoots, settings.Clone().OutputRoots),
            settingsMiss ?? "全部属性都被复制");

        var batch = new Batch { Id = "batch-probe" };
        batch.Segments.Add(new Segment { Id = "inner", Inputs = { @"D:\probe\b.mp4" } });
        MutateAllWritable(batch, "batch");
        var batchClone = batch.DeepClone();
        var batchMiss = FirstPropertyNotCopied(batch, batchClone, "Batch");
        Add("模型克隆", "Batch.DeepClone 覆盖每个可写属性，且 Settings 与 Segments 都是深拷贝",
            batchMiss is null
            && !ReferenceEquals(batch.Settings, batchClone.Settings)
            && !ReferenceEquals(batch.Segments, batchClone.Segments)
            && batch.Segments.Count == batchClone.Segments.Count
            && !ReferenceEquals(batch.Segments[0], batchClone.Segments[0]),
            batchMiss ?? "全部属性都被复制，嵌套设置与段都是新对象");
    }

    // ---------------- 设置块与默认值同步（V3.29.62，ARCHITECTURE §4.2 第二行） ----------------

    /// <summary>
    /// <c>QueueService.Settings.cs</c> 拆出来之后要钉住的两类东西：
    /// 一是"默认值改了对未开跑批次生效"必须是**整表**生效（以前手写字段，漏了四个）；
    /// 二是那三个例外不能被整表搬移冲掉（输出未选时不许覆盖、镜像根按本批次重算、
    /// 已开跑的批次一律不许动）。漏一处都不报错，只在界面上表现为"改了没用"或"位置丢了"。
    /// </summary>
    private static void CoreSettingsChecks(string state, string repoRoot, string logs, string videoDir)
    {
        var batchRoot = Path.Combine(state, "settings-batch");
        using var service = new QueueService(new QueueStore(batchRoot), repoRoot, logs);

        var outDir = Path.Combine(state, "settings-out");
        Directory.CreateDirectory(outDir);
        var added = service.Add(new[] { Path.Combine(videoDir, "v1.mp4") }, new BatchSettings
        {
            OutputMode = "external",
            OutputRoot = outDir
        });
        if (!added.BatchCreated || service.CurrentBatch is null)
        {
            Add("设置同步", "能建出一个未开跑的视频批次（后续断言的载体）", false,
                $"BatchCreated={added.BatchCreated} 批次={(service.CurrentBatch is null ? "无" : "有")}");
            return;
        }

        // 1) 整表同步：把默认值的每个属性都改成探测值，再调一次空的 UpdateDefaults。
        var defaults = service.LiveDefaults;
        MutateAllWritable(defaults, "defaults");
        service.UpdateDefaults(_ => { });

        var batchSettings = service.LiveCurrentBatch!.Settings;
        var missed = new List<string>();
        foreach (var prop in typeof(BatchSettings).GetProperties(BindingFlags.Public | BindingFlags.Instance))
        {
            if (!prop.CanRead || prop.GetIndexParameters().Length > 0) continue;
            // 镜像根是例外：它按该批次自己的输入重算，不从默认值搬（空值会毁掉镜像布局）。
            if (prop.Name == nameof(BatchSettings.MirrorRoot)) continue;

            var mine = prop.GetValue(defaults);
            var copy = prop.GetValue(batchSettings);
            if (prop.PropertyType == typeof(Dictionary<string, string>))
            {
                var left = (Dictionary<string, string>)mine!;
                var right = (Dictionary<string, string>)copy!;
                if (ReferenceEquals(left, right)
                    || left.Count != right.Count
                    || left.Any(kv => !right.TryGetValue(kv.Key, out var v) || v != kv.Value))
                {
                    missed.Add(prop.Name);
                }
                continue;
            }
            if (!Equals(mine, copy)) missed.Add(prop.Name);
        }
        Add("设置同步", "未开跑批次跟随默认值的每个属性（整表同步，不靠手写字段）",
            missed.Count == 0,
            missed.Count == 0 ? "全部属性一致（OutputRoots 是副本）" : $"没跟上：{string.Join(", ", missed)}");

        // 2) 输出方式为空（刚换过模式、还没重新选）时不许覆盖已建批次的位置。
        var keepMode = batchSettings.OutputMode;
        var keepRoot = batchSettings.OutputRoot;
        service.UpdateDefaults(d => OutputSettings.Clear(d));
        Add("设置同步", "输出方式未选时不覆盖已建批次的输出方式/输出根",
            batchSettings.OutputMode == keepMode && batchSettings.OutputRoot == keepRoot,
            $"mode={batchSettings.OutputMode}（应 {keepMode}）root={batchSettings.OutputRoot}（应 {keepRoot}）");

        // 3) 按类型记忆表是深拷：批次那一份改了不许回头改默认值。
        service.UpdateDefaults(d => OutputSettings.UseExternal(d, outDir));
        var defaultsBefore = service.Defaults.OutputRoots.Count;
        batchSettings.OutputRoots["probe-only-in-batch"] = "x";
        Add("设置同步", "默认值与批次的 OutputRoots 是两份（改批次不动默认值）",
            service.Defaults.OutputRoots.Count == defaultsBefore
            && !service.Defaults.OutputRoots.ContainsKey("probe-only-in-batch"),
            $"默认值 {service.Defaults.OutputRoots.Count} 项（改前 {defaultsBefore}），默认值里含探针键={service.Defaults.OutputRoots.ContainsKey("probe-only-in-batch")}");

        // 4) 已有终态段 = 这一批早就派发过了：默认值再怎么改都不许碰它。
        batchSettings.VideoCoverPolicy = "keep";
        service.LiveCurrentBatch!.Segments[0].State = SegmentState.Completed;
        service.UpdateDefaults(d => d.VideoCoverPolicy = "embed");
        var frozen = batchSettings.VideoCoverPolicy;
        service.LiveCurrentBatch!.Segments[0].State = SegmentState.Pending;
        Add("设置同步", "批次里有终态段后默认值不再改它（入队即锁定）",
            frozen == "keep", $"coverPolicy={frozen}（应为 keep）");
    }

    /// <summary>把每个可写属性改成"肯定不是默认值"的探测值（按类型造，造不出来就跳过）。</summary>
    private static void MutateAllWritable(object target, string tag)
    {
        foreach (var prop in target.GetType().GetProperties(BindingFlags.Public | BindingFlags.Instance))
        {
            if (!prop.CanWrite || prop.GetIndexParameters().Length > 0) continue;
            var current = prop.CanRead ? prop.GetValue(target) : null;
            var probe = ProbeValue(prop.PropertyType, tag, current);
            try { prop.SetValue(target, probe); } catch { /* init/只读接缝：跳过，对比阶段会暴露 */ }
        }
    }

    private static object? ProbeValue(Type type, string tag, object? current)
    {
        if (type == typeof(string)) return "probe-" + tag + "-" + Guid.NewGuid().ToString("N")[..4];
        if (type == typeof(int) || type == typeof(int?)) return 4242;
        if (type == typeof(long) || type == typeof(long?)) return 4242L;
        if (type == typeof(double) || type == typeof(double?)) return 42.5;
        if (type == typeof(bool)) return current is true ? false : true;
        var stamp = new DateTime(2020, 1, 2, 3, 4, 5, DateTimeKind.Utc);
        if (type == typeof(DateTime) || type == typeof(DateTime?)) return stamp;
        if (type == typeof(TimeSpan) || type == typeof(TimeSpan?)) return TimeSpan.FromSeconds(42);
        if (type.IsEnum)
        {
            var currentText = current?.ToString();
            foreach (var value in Enum.GetValues(type))
            {
                if (value.ToString() != currentText) return value;
            }
            return current;
        }
        if (type == typeof(List<string>)) return new List<string> { "probe-a", "probe-b" };
        if (type == typeof(Dictionary<string, string>))
            return new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase) { ["probe"] = "1" };
        if (type == typeof(BatchSettings)) return new BatchSettings { Mode = "probe-mode" };
        if (type == typeof(List<Segment>))
            return new List<Segment> { new() { Id = "probe-seg", Inputs = { @"D:\probe\c.mkv" } } };
        return current;
    }

    /// <summary>返回第一个"原对象改了、副本没跟上"的属性；全部覆盖时返回 null。</summary>
    private static string? FirstPropertyNotCopied(object original, object clone, string path)
    {
        foreach (var prop in original.GetType().GetProperties(BindingFlags.Public | BindingFlags.Instance))
        {
            if (!prop.CanRead || prop.GetIndexParameters().Length > 0) continue;
            var mine = prop.GetValue(original);
            var copy = prop.GetValue(clone);
            var label = path + "." + prop.Name;
            if (mine is null && copy is null) continue;
            if (mine is null || copy is null) return $"{label}：一边是 null（原 {mine ?? "null"} / 副本 {copy ?? "null"}）";

            if (prop.PropertyType == typeof(List<Segment>))
            {
                var left = (List<Segment>)mine;
                var right = (List<Segment>)copy;
                if (ReferenceEquals(left, right)) return $"{label}：列表共用同一对象";
                if (left.Count != right.Count) return $"{label}：长度 {left.Count} → {right.Count}";
                for (var i = 0; i < left.Count; i++)
                {
                    if (ReferenceEquals(left[i], right[i])) return $"{label}[{i}]：段共用同一对象";
                    var inner = FirstPropertyNotCopied(left[i], right[i], $"{label}[{i}]");
                    if (inner is not null) return inner;
                }
                continue;
            }

            if (prop.PropertyType == typeof(BatchSettings))
            {
                if (ReferenceEquals(mine, copy)) return $"{label}：设置共用同一对象";
                var inner = FirstPropertyNotCopied(mine, copy, label);
                if (inner is not null) return inner;
                continue;
            }

            if (prop.PropertyType == typeof(List<string>))
            {
                var left = (List<string>)mine;
                var right = (List<string>)copy;
                if (ReferenceEquals(left, right)) return $"{label}：列表共用同一对象";
                if (!left.SequenceEqual(right, StringComparer.Ordinal))
                    return $"{label}：[{string.Join(" | ", left)}] → [{string.Join(" | ", right)}]";
                continue;
            }

            if (prop.PropertyType == typeof(Dictionary<string, string>))
            {
                var left = (Dictionary<string, string>)mine;
                var right = (Dictionary<string, string>)copy;
                if (ReferenceEquals(left, right)) return $"{label}：字典共用同一对象";
                if (left.Count != right.Count) return $"{label}：条目 {left.Count} → {right.Count}";
                foreach (var pair in left)
                {
                    if (!right.TryGetValue(pair.Key, out var value) || value != pair.Value)
                        return $"{label}：键 {pair.Key} 没复制过去";
                }
                continue;
            }

            if (!Equals(mine, copy)) return $"{label}：原 {mine} / 副本 {copy}";
        }
        return null;
    }

    // ---------------- 路径列表入口（V3.29.57，ARCHITECTURE §4.4） ----------------

    /// <summary>
    /// `--list` / `--stdin`：Everything 与"发送到"菜单一次拖几百个文件时，命令行会撞
    /// CreateProcess 的 32767 字符上限；改成从文件或管道读，每行一个路径。
    /// </summary>
    private static void CorePathListChecks(string work, string repoRoot)
    {
        // 文件的形状按 Everything"复制完整路径"来：一行一个、不加引号，路径里可以有空格。
        // 空行与 # 开头的行跳过（手写清单时常用它写注释）。
        var listFile = Path.Combine(work, "paths.txt");
        File.WriteAllLines(listFile, new[]
        {
            @"D:\素材 库\第一 集.mkv",
            "",
            "# 这一行是注释，不该进队列",
            @"D:\in\第二集.mkv",
            "  ",
            @"D:\in\带[方括号] 的 名字.mp4"
        }, new UTF8Encoding(false));

        var parsed = Program.Parse(new[] { "add", "--list", listFile, "--here" });
        // 关键不是"数对了"，而是这些路径要能整段穿过后面的拆分层（拖拽粘贴那条通道还要按空格拆）。
        var expanded = parsed.Paths.SelectMany(MediaKinds.SplitInputLine).ToList();
        Add("路径列表", "--list：每行一个路径，空行与 # 注释跳过，带空格/方括号的路径原样保留",
            parsed.Error is null && parsed.Command == "add" && expanded.Count == 3
            && expanded[0] == @"D:\素材 库\第一 集.mkv"
            && expanded[2] == @"D:\in\带[方括号] 的 名字.mp4",
            $"命令={parsed.Command} 拆分后={expanded.Count} 首个={expanded.FirstOrDefault()} 错误={parsed.Error ?? "无"}");

        var fromStdin = Program.ReadPathLines(new StringReader("D:\\a.mkv\r\n\r\n# 注释\r\nD:\\b c.mp4\r\n"));
        Add("路径列表", "--stdin：同一个读取口径（换行统一、注释与空行跳过）",
            fromStdin.Count == 2 && fromStdin[1].EndsWith("b c.mp4", StringComparison.Ordinal),
            $"读到 {fromStdin.Count} 条：{string.Join(" | ", fromStdin)}");

        // 5000 条是 §6-B 的验收口径：不能让"路径太多"变成静默截断。
        var bigFile = Path.Combine(work, "paths-5000.txt");
        File.WriteAllLines(bigFile, Enumerable.Range(0, 5000).Select(i => $@"D:\in\{i:D4}.mkv"), new UTF8Encoding(false));
        var big = Program.Parse(new[] { "add", "--list", bigFile, "--here" });
        var bigExpanded = big.Paths.SelectMany(MediaKinds.SplitInputLine).ToList();
        Add("路径列表", "5000 个路径：一条不少地进队列（不截断、不吞行）",
            big.Error is null && bigExpanded.Count == 5000
            && bigExpanded[4999] == @"D:\in\4999.mkv",
            $"路径={bigExpanded.Count} 末尾={bigExpanded.LastOrDefault()} 错误={big.Error ?? "无"}");

        var missing = Program.Parse(new[] { "add", "--list", Path.Combine(work, "不存在.txt"), "--here" });
        Add("路径列表", "--list 文件不存在：用法错退出（2），并说明是哪个文件",
            missing.Error is not null && missing.Error.Contains("不存在.txt"),
            $"错误={missing.Error ?? "无"}");

        // fbe-queue-add.cmd："发送到"菜单的入口。没参数时不能把 exe 当 TUI 拉起来（看着像卡住），
        // 要给用法并退出 2；这里只验这一条，真拖文件需要交互。
        // 这个 .cmd 是跟着 exe 走的分发件：安装目录里就摆在 exe 旁边，开发时在仓库根。
        // 所以先看 exe 目录，再退回 repoRoot——-Bundle 安装的 repoRoot 是 <exe>\engine，
        // 那里只放引擎，没有这个 .cmd（V3.29.61 打随包时就是在这里红的）。
        var cmdCandidates = new[]
        {
            Path.Combine(AppContext.BaseDirectory, "fbe-queue-add.cmd"),
            Path.Combine(repoRoot, "fbe-queue-add.cmd")
        };
        var repoCmd = cmdCandidates.FirstOrDefault(File.Exists) ?? cmdCandidates[0];
        var rc = -1;
        var output = "";
        if (OperatingSystem.IsWindows() && File.Exists(repoCmd))
        {
            var psi = new System.Diagnostics.ProcessStartInfo("cmd.exe", $"/c \"\"{repoCmd}\"\"")
            {
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                StandardOutputEncoding = new UTF8Encoding(false),
                UseShellExecute = false,
                CreateNoWindow = true
            };
            using var proc = System.Diagnostics.Process.Start(psi)!;
            output = proc.StandardOutput.ReadToEnd();
            proc.WaitForExit(10000);
            rc = proc.ExitCode;
        }
        Add("路径列表", "fbe-queue-add.cmd 无参数：给用法并退出 2，不拉起 TUI",
            !OperatingSystem.IsWindows() || (File.Exists(repoCmd) && rc == 2 && output.Contains("Usage")),
            $"脚本={repoCmd} 退出码={rc} 输出={(output.Length > 40 ? output[..40] + "…" : output)}");
    }

    // ---------------- IPC v1 信封（V3.29.56，ARCHITECTURE §4.3） ----------------

    /// <summary>
    /// 信封层：hello / status / add 三个 op、未知版本与未知 op 的拒绝、旧格式兼容、以及
    /// <c>--manifest-dir</c> 能跟着信封过来。全部走服务端的 HandleLine（不起界面、不连管道）。
    /// </summary>
    private static void CorePipeV1Checks(string state, string repoRoot, string logs, string work, string videoDir)
    {
        var pipeState = Path.Combine(state, "pipe-v1");
        var store = new QueueStore(pipeState);
        using var service = QueueTui.CreateService(store, repoRoot, logs);
        var ct = CancellationToken.None;

        string? Call(object payload) =>
            QueueTui.HandlePipeLineForSelfTest(service, JsonSerializer.Serialize(payload, Program.PipeJson), ct);

        // hello：回协议版本与两边包版本（§4.6 的 hello 回包），客户端不必自己读 VERSION.txt。
        var helloLine = Call(new PipeProtocol.Envelope(PipeProtocol.Version, "h1", "hello", null));
        PipeProtocol.Reply? hello = null;
        try { hello = helloLine is null ? null : JsonSerializer.Deserialize<PipeProtocol.Reply>(helloLine, Program.PipeJson); }
        catch (JsonException) { }
        Add("IPC v1", "hello：回 v1 信封、队列版本、引擎版本与包版本等级",
            hello is { Ok: true, Op: "hello", V: PipeProtocol.Version }
            && hello.Data?.ContainsKey("queueVersion") == true
            && hello.Data.ContainsKey("engineVersion")
            && hello.Data.ContainsKey("packLevel"),
            $"op={hello?.Op} code={hello?.Code} data={string.Join(",", hello?.Data?.Keys.Select(k => k) ?? Enumerable.Empty<string>())}");

        // status：只在内存里的状态（暂停 / 类型锁 / 当前批次计数）能拿到，CLI 不必等快照落盘。
        var statusLine = Call(new PipeProtocol.Envelope(PipeProtocol.Version, "s1", "status", null));
        PipeProtocol.Reply? status = null;
        try { status = statusLine is null ? null : JsonSerializer.Deserialize<PipeProtocol.Reply>(statusLine, Program.PipeJson); }
        catch (JsonException) { }
        Add("IPC v1", "status：回暂停/类型锁/当前批次计数",
            status is { Ok: true, Op: "status" }
            && status.Data?.ContainsKey("paused") == true
            && status.Data.ContainsKey("locked"),
            $"op={status?.Op} code={status?.Code} data={string.Join(",", status?.Data?.Keys.Select(k => k) ?? Enumerable.Empty<string>())}");

        // 未知主版本：不猜语义，直接 version-unsupported（退出码 2）。
        var futureLine = Call(new PipeProtocol.Envelope(PipeProtocol.Version + 1, "f1", "add", null));
        PipeProtocol.Reply? future = null;
        try { future = futureLine is null ? null : JsonSerializer.Deserialize<PipeProtocol.Reply>(futureLine, Program.PipeJson); }
        catch (JsonException) { }
        Add("IPC v1", "未知协议版本：回 version-unsupported，不当成 add 硬解",
            future is { Ok: false, Code: "version-unsupported" } && PipeProtocol.ExitCodeFor(future) == 2,
            $"code={future?.Code} 退出码={(future is null ? "-" : PipeProtocol.ExitCodeFor(future))}");

        var unknownOpLine = Call(new PipeProtocol.Envelope(PipeProtocol.Version, "u1", "drop", null));
        PipeProtocol.Reply? unknownOp = null;
        try { unknownOp = unknownOpLine is null ? null : JsonSerializer.Deserialize<PipeProtocol.Reply>(unknownOpLine, Program.PipeJson); }
        catch (JsonException) { }
        Add("IPC v1", "未知 op：回 bad-request 并列出可用操作",
            unknownOp is { Ok: false, Code: "bad-request" } && (unknownOp.Message?.Contains("hello") ?? false),
            $"code={unknownOp?.Code} 消息={unknownOp?.Message}");

        // 旧格式（V3.29.55 及更早的裸 QueueAddRequest）仍要回旧结构：旧 CLI 不认信封，
        // 若这里回 v1 结构，它会读到 success=false → 把成功入队报成失败。
        var legacyLine = QueueTui.HandlePipeLineForSelfTest(service,
            JsonSerializer.Serialize(new Program.QueueAddRequest(Array.Empty<string>(), null, null, null, null,
                false, null, null, false, false), Program.PipeJson), ct);
        var legacyHasV = false;
        var legacyHasSuccess = false;
        try
        {
            using var doc = JsonDocument.Parse(legacyLine ?? "{}");
            legacyHasV = doc.RootElement.TryGetProperty("v", out _);
            legacyHasSuccess = doc.RootElement.TryGetProperty("success", out _);
        }
        catch (JsonException) { }
        Add("IPC v1", "旧格式请求回旧结构（不带 v、带 success），旧 CLI 不会把成功读成失败",
            legacyLine is not null && !legacyHasV && legacyHasSuccess,
            $"回执带 v={legacyHasV} success={legacyHasSuccess}");

        // --manifest-dir 现在跟着信封过来：服务端在车道里切主目录再入队（V3.29.53 那时有实例在跑会直接拒）。
        var manifestDir = Path.Combine(work, "pipe-v1-manifests");
        var addLine = Call(new PipeProtocol.Envelope(PipeProtocol.Version, "a1", "add",
            new Program.QueueAddRequest(new[] { videoDir }, "video", null, "source", null,
                false, null, null, false, false, manifestDir)));
        PipeProtocol.Reply? add = null;
        try { add = addLine is null ? null : JsonSerializer.Deserialize<PipeProtocol.Reply>(addLine, Program.PipeJson); }
        catch (JsonException) { }
        var snapshotManifest = service.ViewSnapshot();
        var manifestApplied = string.Equals(store.Load().ManifestDirectory, Path.GetFullPath(manifestDir),
            StringComparison.OrdinalIgnoreCase);
        Add("IPC v1", "add 带 --manifest-dir：服务端切主目录再入队，快照里记的是新目录",
            add is { Ok: true } && manifestApplied,
            $"回执 ok={add?.Ok} code={add?.Code}；快照主目录={store.Load().ManifestDirectory}");

        // 真管道（不只是 HandleLine）：4 个监听实例 + add 串行车道。两个并发 add 都必须拿到回执，
        // 不能像以前那样"第二个连不上、报没有实例"。
        var realState = Path.Combine(state, "pipe-v1-real");
        Directory.CreateDirectory(realState);
        var realStore = new QueueStore(realState);
        using var realService = QueueTui.CreateService(realStore, repoRoot, logs);
        using var realCts = new CancellationTokenSource();
        var serverTask = QueueTui.StartPipeServerForSelfTest(realService, Program.PipeNameFor(realState), realCts.Token);
        PipeProtocol.Reply? helloReal = null;
        var listenWatch = System.Diagnostics.Stopwatch.StartNew();
        while (listenWatch.ElapsedMilliseconds < 5000 && helloReal is null)
        {
            helloReal = Program.PipeCall(realState, "hello", null, 800);
            if (helloReal is null) Thread.Sleep(120);
        }

        Program.QueueAddRequest RealRequest() => new(new[] { videoDir }, "video", null, "source", null,
            false, null, null, false, false);

        var addA = Task.Run(() => Program.TrySendToRunningInstance(realState, RealRequest()));
        var addB = Task.Run(() => Program.TrySendToRunningInstance(realState, RealRequest()));
        var bothDone = Task.WaitAll(new Task[] { addA, addB }, 20000);
        var replyA = bothDone ? addA.Result : null;
        var replyB = bothDone ? addB.Result : null;

        realCts.Cancel();
        try { serverTask.Wait(TimeSpan.FromSeconds(5)); } catch { /* 关停期间中断是正常的 */ }

        Add("IPC v1", "真实管道：hello 有回执；两个并发 add 都拿到回执（4 实例 + 串行车道）",
            helloReal is { Ok: true, Op: "hello" }
            && replyA is not null && replyA.Ok
            && replyB is not null && replyB.Ok,
            $"hello={(helloReal?.Op ?? "无")} addA={(replyA?.Code ?? "无")} addB={(replyB?.Code ?? "无")} 用时={listenWatch.ElapsedMilliseconds}ms");
    }

    // ---------------- 包版本偏差（V3.29.55，ARCHITECTURE §4.6） ----------------

    /// <summary>
    /// 队列包与引擎包（仓库 VERSION.txt）的比对规则：同代放行、次版本只警告、主版本拒绝派发、
    /// 读不到不阻断。最后一条用假引擎验"拒绝"发生在真的起进程之前——不能等引擎跑完再看结果。
    /// </summary>
    private static void CorePackVersionChecks(string state, string repoRoot, string logs, string work, string videoDir)
    {
        var repo = Path.Combine(state, "pack-version-repo");
        Directory.CreateDirectory(repo);

        void WriteVersion(string text) =>
            File.WriteAllText(Path.Combine(repo, "VERSION.txt"),
                "Package: FFmpeg Multi-Resolution Batch Encoding Kit" + Environment.NewLine +
                "Package version: " + text + Environment.NewLine, new UTF8Encoding(false));

        // 同代：补丁号不同也算一致——同一代的补丁不改机器接口，不必每打一个补丁就提示。
        WriteVersion("3.29.9");
        var same = PackVersion.Compare(repo, "V3.29.55");
        Add("包版本", "同一代（主次版本相同、补丁不同）：Ok 且不阻断",
            same.Level == PackVersionLevel.Ok && !same.BlocksDispatch && same.RepoVersion == "3.29.9",
            $"等级={same.Level} 读到的引擎版本={same.RepoVersion ?? "(空)"}");

        WriteVersion("3.30.0");
        var minor = PackVersion.Compare(repo, "V3.29.55");
        Add("包版本", "次版本不同：Warn 且照常派发，原因说得清",
            minor.Level == PackVersionLevel.Warn && !minor.BlocksDispatch && minor.Message.Contains("次版本"),
            $"等级={minor.Level} 消息={minor.Message}");

        WriteVersion("4.0.0");
        var major = PackVersion.Compare(repo, "V3.29.55");
        Add("包版本", "主版本不同：Block 且原因里点名两边",
            major.Level == PackVersionLevel.Block && major.BlocksDispatch
            && major.Message.Contains("主版本") && major.Message.Contains("V3.29.55") && major.Message.Contains("V4.0.0"),
            $"等级={major.Level} 消息={major.Message}");

        // 读不到版本（新装的开发树、或 VERSION.txt 被删）：不阻断，但必须说"没比对成"，
        // 不能静默当成"同代"——那等于假装检查过。
        // 用"另建一个空仓库目录"造这个场景，不靠 File.Delete：受管环境里 DeleteFile 会返回成功而文件仍在
        // （同 ProbeDeleteWorks 那条注释），拿"删了还在"去判会把它记成缺陷。
        var missingRepo = Path.Combine(state, "pack-version-repo-missing");
        Directory.CreateDirectory(missingRepo);
        var unknown = PackVersion.Compare(missingRepo, "dev");
        Add("包版本", "读不到版本（无 VERSION.txt / dev 构建）：Unknown 且不阻断",
            unknown.Level == PackVersionLevel.Unknown && !unknown.BlocksDispatch && unknown.RepoVersion is null,
            $"等级={unknown.Level} 消息={unknown.Message}");

        // 拒绝必须发生在起进程之前：假引擎一旦被派发就会写 marker 文件，marker 存在即说明没拦住。
        var marker = Path.Combine(work, "pack-block-marker.txt");
        var blocker = Path.Combine(work, "fake-engine-pack-block.ps1");
        File.WriteAllText(blocker,
            "Set-Content -LiteralPath '" + marker + "' -Value 'ran' -Encoding utf8NoBOM" + Environment.NewLine +
            "exit 0" + Environment.NewLine,
            new UTF8Encoding(false));

        var blockStore = new QueueStore(Path.Combine(state, "pack-block"));
        using (var service = QueueTui.CreateService(blockStore, repoRoot, logs))
        {
            service.Runner.ScriptResolver = _ => blocker;
            service.Runner.PackVersion = major;
            service.Add(new[] { Path.Combine(videoDir, "v1.mp4") }, new BatchSettings
            {
                OutputMode = "source",
                VideoProfile = "live",
                VideoMinGainPercent = 0
            });
            service.Start();
            WaitForIdle(service, TimeSpan.FromSeconds(30));
            var seg = service.SegmentsSnapshot().FirstOrDefault();
            Add("包版本", "主版本不同：段在起进程之前就被拒（假引擎没有运行痕迹）",
                seg?.State == SegmentState.Failed
                && !File.Exists(marker)
                && (seg.Message?.Contains("主版本") ?? false),
                $"状态={seg?.State.ToString() ?? "(无)"} 引擎已运行={File.Exists(marker)} 消息={seg?.Message}");
        }
    }

    // ---------------- 引擎契约（V3.29.54，ARCHITECTURE §4.6） ----------------

    /// <summary>
    /// 引擎 result / progress 的契约头（schemaVersion + engine）怎么判：当前版入账、缺字段按 v0 兼容、
    /// 主版本过高或 engine 对不上则整组不入账。这里只喂值，不造引擎进程；"引擎真的写了这两行"
    /// 由 --engines 的 EngineChecks 在真实产物上验。
    /// </summary>
    private static void CoreContractChecks(string state, string repoRoot, string logs, string work, string videoDir)
    {
        var current = EngineContract.Inspect(EngineContract.SupportedSchemaVersion, "video", MediaKind.Video);
        Add("引擎契约", "schemaVersion=1 且 engine 与组类型一致：结果入账",
            current.Ok && !current.Legacy && current.Reason is null,
            $"ok={current.Ok} legacy={current.Legacy} 原因={current.Reason ?? "(无)"}");

        // V3.29.53 及更早的引擎一个字段都没有。队列升级不能把它们的每一批判失败——
        // 那是"升级当天整库续跑全红"，比不检查更糟。
        var legacy = EngineContract.Inspect(null, null, MediaKind.Audio);
        Add("引擎契约", "缺 schemaVersion（V3.29.53 及更早的引擎）：按 v0 兼容且标 legacy",
            legacy.Ok && legacy.Legacy,
            $"ok={legacy.Ok} legacy={legacy.Legacy}");

        var tooNew = EngineContract.SupportedSchemaVersion + 1;
        var future = EngineContract.Inspect(tooNew, "image", MediaKind.Image);
        Add("引擎契约", "schemaVersion 高于支持：拒绝入账，原因里带两边版本",
            !future.Ok && !future.Legacy
            && future.Reason is not null
            && future.Reason.Contains($"schemaVersion={tooNew}")
            && future.Reason.Contains(EngineContract.SupportedSchemaVersion.ToString()),
            $"ok={future.Ok} 原因={future.Reason ?? "(空)"}");

        var wrongEngine = EngineContract.Inspect(1, "audio", MediaKind.Video);
        Add("引擎契约", "engine 与组类型不符：拒绝入账（脚本选错 / 结果被换过）",
            !wrongEngine.Ok && wrongEngine.Reason is not null && wrongEngine.Reason.Contains("audio"),
            $"ok={wrongEngine.Ok} 原因={wrongEngine.Reason ?? "(空)"}");

        // V3.29.123（报告 3.3）：带 schemaVersion 但缺 engine 的结果以前会从检查下面漏过去。
        var missingEngine = EngineContract.Inspect(EngineContract.SupportedSchemaVersion, null, MediaKind.Video);
        Add("引擎契约", "有 schemaVersion 但缺 engine：拒绝入账（协议错误，不按 legacy 放行）",
            !missingEngine.Ok && !missingEngine.Legacy
            && missingEngine.Reason is not null
            && missingEngine.Reason.Contains("engine"),
            $"ok={missingEngine.Ok} legacy={missingEngine.Legacy} 原因={missingEngine.Reason ?? "(空)"}");

        var blankEngine = EngineContract.Inspect(EngineContract.SupportedSchemaVersion, "   ", MediaKind.Image);
        Add("引擎契约", "有 schemaVersion 但 engine 为空白：拒绝入账",
            !blankEngine.Ok && !blankEngine.Legacy
            && blankEngine.Reason is not null
            && blankEngine.Reason.Contains("engine"),
            $"ok={blankEngine.Ok} legacy={blankEngine.Legacy} 原因={blankEngine.Reason ?? "(空)"}");

        // 判定层的作用点：哪怕 result 里 files[] 写着 SUCCESS，契约不兼容也必须判失败——
        // 一份自己认不得的结果被当成"完成"，下次续跑就会按不可信的产物跳过。
        var rejected = new Segment { Inputs = { Path.Combine(state, "contract", "a.mp4") } };
        var rejectedGroup = new RunGroup
        {
            Segments = new[] { rejected },
            Id = "contract-rejected"
        };
        QueueService.ApplyGroupOutcomeLocked(rejectedGroup, new EngineOutcome
        {
            ExitCode = 0,
            Status = "success",
            Files = new[] { new EngineFileResult { Path = rejected.Inputs[0], Status = "SUCCESS" } },
            ContractError = $"引擎契约 schemaVersion={tooNew} 高于本程序支持的 1",
            ContractSchemaVersion = tooNew
        });
        Add("引擎契约", "契约不兼容：files[] 里的 SUCCESS 不被采信，段判失败并写原因",
            rejected.State == SegmentState.Failed
            && (rejected.Message?.Contains("契约不兼容") ?? false)
            && rejected.FailureReason is not null,
            $"状态={rejected.State} 消息={rejected.Message}");

        // 对照：同一份 files[]，只是契约头兼容（v0 legacy），就该照常判完成。
        var accepted = new Segment { Inputs = { Path.Combine(state, "contract", "b.mp4") } };
        var acceptedGroup = new RunGroup
        {
            Segments = new[] { accepted },
            Id = "contract-legacy"
        };
        QueueService.ApplyGroupOutcomeLocked(acceptedGroup, new EngineOutcome
        {
            ExitCode = 0,
            Status = "success",
            Files = new[] { new EngineFileResult { Path = accepted.Inputs[0], Status = "SUCCESS" } },
            ContractLegacy = true
        });
        Add("引擎契约", "v0 兼容（legacy）路段照常判完成",
            accepted.State == SegmentState.Completed,
            $"状态={accepted.State} 消息={accepted.Message}");

        // 注意：脚本里不能碰 $input —— 它是 PowerShell 的自动变量（管道输入枚举器）。
        // 派发时子进程继承了父进程的 stdin 句柄，脚本一旦引用它就会去读管道并挂住，
        // 队列只能在取消宽限 30s 后强杀（自检里就变成一条 30 秒的假超时）。
        var injectEngine = Path.Combine(work, "fake-engine-contract-99.ps1");
        File.WriteAllText(injectEngine,
            "# 假引擎：写出 schemaVersion=99 的 result.json（模拟引擎比队列新）" + Environment.NewLine +
            "$result = $null; $inPath = $null" + Environment.NewLine +
            "for ($i = 0; $i -lt ($args.Count - 1); $i++) {" + Environment.NewLine +
            "    if ($args[$i] -eq '-QueueResultPath') { $result = $args[$i + 1] }" + Environment.NewLine +
            "    if ($args[$i] -eq '-InputPath') { $inPath = $args[$i + 1] }" + Environment.NewLine +
            "}" + Environment.NewLine +
            "$o = [ordered]@{ schemaVersion = 99; engine = 'video'; exitCode = 0; status = 'completed'; files = @([ordered]@{ path = $inPath; status = 'SUCCESS' }) }" + Environment.NewLine +
            "Set-Content -LiteralPath $result -Value ($o | ConvertTo-Json -Depth 5 -Compress) -Encoding utf8NoBOM" + Environment.NewLine +
            "exit 0" + Environment.NewLine,
            new UTF8Encoding(false));

        var injectStore = new QueueStore(Path.Combine(state, "contract-inject"));
        using (var service = QueueTui.CreateService(injectStore, repoRoot, logs))
        {
            service.Runner.ScriptResolver = _ => injectEngine;
            service.Add(new[] { Path.Combine(videoDir, "v1.mp4") }, new BatchSettings
            {
                OutputMode = "source",
                VideoProfile = "live",
                VideoMinGainPercent = 0
            });
            service.Start();
            WaitForIdle(service, TimeSpan.FromSeconds(30));
            var seg = service.SegmentsSnapshot().FirstOrDefault();
            var events = File.Exists(injectStore.EventsPath)
                ? File.ReadAllText(injectStore.EventsPath, Encoding.UTF8)
                : "";
            Add("引擎契约", "注入 schemaVersion=99：真实派发链上该段判失败、原因写明、事件留下 engine-contract-rejected",
                seg?.State == SegmentState.Failed
                && (seg.Message?.Contains("契约不兼容") ?? false)
                && events.Contains("engine-contract-rejected"),
                $"状态={seg?.State.ToString() ?? "(无)"} 事件={(events.Contains("engine-contract-rejected") ? "有" : "无")} 消息={seg?.Message}");
        }

        // V3.29.123（报告 3.3）：schemaVersion=1 但结果里没写 engine 的不完整头部，
        // 以前会被当作有效结果入账。现在必须走拒绝路径并留下 engine-contract-rejected。
        var noEngineFile = Path.Combine(work, "fake-engine-contract-noengine.ps1");
        File.WriteAllText(noEngineFile,
            "# 假引擎：写出 schemaVersion=1 但缺 engine 的 result.json（协议错误）" + Environment.NewLine +
            "$result = $null; $inPath = $null" + Environment.NewLine +
            "for ($i = 0; $i -lt ($args.Count - 1); $i++) {" + Environment.NewLine +
            "    if ($args[$i] -eq '-QueueResultPath') { $result = $args[$i + 1] }" + Environment.NewLine +
            "    if ($args[$i] -eq '-InputPath') { $inPath = $args[$i + 1] }" + Environment.NewLine +
            "}" + Environment.NewLine +
            "$o = [ordered]@{ schemaVersion = 1; exitCode = 0; status = 'completed'; files = @([ordered]@{ path = $inPath; status = 'SUCCESS' }) }" + Environment.NewLine +
            "Set-Content -LiteralPath $result -Value ($o | ConvertTo-Json -Depth 5 -Compress) -Encoding utf8NoBOM" + Environment.NewLine +
            "exit 0" + Environment.NewLine,
            new UTF8Encoding(false));

        var noEngineStore = new QueueStore(Path.Combine(state, "contract-inject-noengine"));
        using (var service = QueueTui.CreateService(noEngineStore, repoRoot, logs))
        {
            service.Runner.ScriptResolver = _ => noEngineFile;
            service.Add(new[] { Path.Combine(videoDir, "v1.mp4") }, new BatchSettings
            {
                OutputMode = "source",
                VideoProfile = "live",
                VideoMinGainPercent = 0
            });
            service.Start();
            WaitForIdle(service, TimeSpan.FromSeconds(30));
            var seg = service.SegmentsSnapshot().FirstOrDefault();
            var events = File.Exists(noEngineStore.EventsPath)
                ? File.ReadAllText(noEngineStore.EventsPath, Encoding.UTF8)
                : "";
            Add("引擎契约", "注入 schemaVersion=1 但缺 engine：真实派发链上该段判失败、事件留下 engine-contract-rejected",
                seg?.State == SegmentState.Failed
                && (seg.Message?.Contains("契约不兼容") ?? false)
                && (seg.Message?.Contains("engine") ?? false)
                && events.Contains("engine-contract-rejected"),
                $"状态={seg?.State.ToString() ?? "(无)"} 事件={(events.Contains("engine-contract-rejected") ? "有" : "无")} 消息={seg?.Message}");
        }
    }

    // ---------------- 快照版本（V3.29.23） ----------------

    /// <summary>
    /// 快照的 SchemaVersion 必须被读：更高的拒绝加载（不降级、不清空），更低的迁移后加载并留 .bak。
    /// 以前版本号只写不读，换代时旧程序会把新快照当"空队列"直接覆盖。
    /// </summary>
    private static void CoreSchemaChecks(string state)
    {
        var tooNewDir = Path.Combine(state, "schema-too-new");
        var tooNewStore = new QueueStore(tooNewDir);
        var futureVersion = QueueStore.CurrentSchemaVersion + 1;
        var tooNewJson = "{\"SchemaVersion\": " + futureVersion + ", \"QueueId\": \"from-future\"}";
        File.WriteAllText(tooNewStore.SnapshotPath, tooNewJson);
        Exception? tooNewError = null;
        QueueSnapshot? tooNewLoaded = null;
        try { tooNewLoaded = tooNewStore.Load(); } catch (Exception ex) { tooNewError = ex; }
        var quarantined = Directory.GetFiles(tooNewDir, "*.corrupt-*").Length;
        Add("快照版本", "SchemaVersion 高于当前：拒绝加载、不当空队列、不隔离原文件",
            tooNewError is QueueSchemaTooNewException e
            && e.FileVersion == futureVersion
            && e.SupportedVersion == QueueStore.CurrentSchemaVersion
            && e.Message.Contains($"schemaVersion={futureVersion}")
            && tooNewLoaded is null
            && quarantined == 0
            && File.Exists(tooNewStore.SnapshotPath)
            && File.ReadAllText(tooNewStore.SnapshotPath) == tooNewJson,
            $"异常={tooNewError?.GetType().Name ?? "(无)"} 载入={tooNewLoaded?.QueueId ?? "(空)"} 隔离={quarantined}");

        var oldStore = new QueueStore(Path.Combine(state, "schema-old"));
        File.WriteAllText(oldStore.SnapshotPath, "{\"SchemaVersion\": 0, \"QueueId\": \"legacy-queue\"}");
        QueueSnapshot? migrated = null;
        Exception? migrateError = null;
        try { migrated = oldStore.Load(); } catch (Exception ex) { migrateError = ex; }
        QueueSnapshot? onDisk = null;
        try
        {
            onDisk = JsonSerializer.Deserialize<QueueSnapshot>(
                File.ReadAllText(oldStore.SnapshotPath), QueueStore.JsonOptions);
        }
        catch { /* 下面按 null 判失败 */ }
        Add("快照版本", "SchemaVersion 低于当前：迁移后加载，旧文件留 .bak，数据不丢",
            migrateError is null
            && migrated?.SchemaVersion == QueueStore.CurrentSchemaVersion
            && migrated.QueueId == "legacy-queue"
            && onDisk?.SchemaVersion == QueueStore.CurrentSchemaVersion
            && onDisk.QueueId == "legacy-queue"
            && File.Exists(oldStore.BackupPath),
            $"异常={migrateError?.GetType().Name ?? "(无)"} 内存={migrated?.SchemaVersion} 磁盘={onDisk?.SchemaVersion} 队列={migrated?.QueueId} bak={File.Exists(oldStore.BackupPath)}");

        // V3.29.24：反序列化"能解析"不等于"合法"。JSON 里显式的 null 集合会被属性初始化器覆盖，
        // 越界整数枚举会被 JsonStringEnumConverter 静默收下——两者都会在后续 NRE 或 switch 里
        // 变成"看起来像真的"坏状态。这里分别断言：null 归一化成空集合、越界枚举按损坏隔离。
        var nullStore = new QueueStore(Path.Combine(state, "schema-null-collections"));
        File.WriteAllText(nullStore.SnapshotPath,
            "{\"SchemaVersion\": " + QueueStore.CurrentSchemaVersion + ", \"QueueId\": \"null-collections\", " +
            "\"History\": null, \"Defaults\": null, \"LockedMediaKind\": \"None\", \"CurrentBatch\": null}");
        QueueSnapshot? nullLoaded = null;
        Exception? nullError = null;
        try { nullLoaded = nullStore.Load(); } catch (Exception ex) { nullError = ex; }
        Add("快照健壮性", "显式 null 的集合被归一化成空集合，不抛 NRE 也不隔离文件",
            nullError is null
            && nullLoaded?.QueueId == "null-collections"
            && nullLoaded.History is { Count: 0 }
            && nullLoaded.Defaults is not null
            && Directory.GetFiles(nullStore.StateDir, "*.corrupt-*").Length == 0,
            $"异常={nullError?.GetType().Name ?? "(无)"} 历史={nullLoaded?.History?.Count.ToString() ?? "(null)"} 默认设置={(nullLoaded?.Defaults is null ? "null" : "ok")}");

        var badEnumDir = Path.Combine(state, "schema-bad-enum");
        var badEnumStore = new QueueStore(badEnumDir);
        File.WriteAllText(badEnumStore.SnapshotPath,
            "{\"SchemaVersion\": " + QueueStore.CurrentSchemaVersion + ", \"QueueId\": \"bad-enum\", " +
            "\"LockedMediaKind\": \"None\", \"CurrentBatch\": {\"State\": 99, \"Segments\": null}}");
        QueueSnapshot? badEnumLoaded = null;
        Exception? badEnumError = null;
        try { badEnumLoaded = badEnumStore.Load(); } catch (Exception ex) { badEnumError = ex; }
        Add("快照健壮性", "越界整数枚举按损坏处理：隔离原文件并退回空快照，不把未知状态当 Pending",
            badEnumError is null
            && badEnumLoaded?.QueueId != "bad-enum"
            && Directory.GetFiles(badEnumDir, "*.corrupt-*").Length == 1,
            $"异常={badEnumError?.GetType().Name ?? "(无)"} 载入={badEnumLoaded?.QueueId ?? "(空)"} 隔离={Directory.GetFiles(badEnumDir, "*.corrupt-*").Length}");

        // V3.29.122（P-004）：隔离文件名带毫秒（17 位时间戳），重名追加序号且绝不覆盖已有隔离件。
        // 旧实现（秒级 + overwrite:true）在同一 UTC 秒内第二次隔离会覆盖第一份隔离件，丢证据。
        // 这里连续两次隔离同一坏快照：断言两份证据都在、内容一致、时间戳部分是 17 位。
        var twiceDir = Path.Combine(state, "schema-corrupt-twice");
        var twiceStore = new QueueStore(twiceDir);
        var corruptJson = "{\"SchemaVersion\": " + QueueStore.CurrentSchemaVersion + ", \"QueueId\": \"corrupt-twice\", " +
            "\"LockedMediaKind\": \"None\", \"CurrentBatch\": {\"State\": 99, \"Segments\": null}}";
        File.WriteAllText(twiceStore.SnapshotPath, corruptJson);
        try { twiceStore.Load(); } catch { /* 坏快照在 Load 内部按隔离处理 */ }
        File.WriteAllText(twiceStore.SnapshotPath, corruptJson);
        try { twiceStore.Load(); } catch { /* 同上 */ }
        var twiceFiles = Directory.GetFiles(twiceDir, "*.corrupt-*");
        var twiceOk = twiceFiles.Length == 2;
        foreach (var f in twiceFiles)
        {
            twiceOk = twiceOk
                && System.Text.RegularExpressions.Regex.IsMatch(f, @"\.corrupt-\d{17}(-\d+)?$")
                && File.ReadAllText(f) == corruptJson;
        }
        Add("快照健壮性", "连续两次坏快照隔离互不覆盖，文件名带毫秒时间戳（P-004）",
            twiceOk,
            $"隔离数={twiceFiles.Length} 名称={string.Join("|", twiceFiles.Select(Path.GetFileName))}");
    }

    // ---------------- 取消回退（P1-02） ----------------

    /// <summary>假作业对象：把"绑定成功/终止成功"变成可注入的布尔值。</summary>
    private sealed class FakeJobObject : IJobObject
    {
        private readonly bool _assignSucceeds;
        private readonly bool _terminateSucceeds;
        private readonly bool _assignThrows;
        private readonly string? _waitForFile;

        public FakeJobObject(bool assignSucceeds, bool terminateSucceeds, bool assignThrows = false, string? waitForFile = null)
        {
            _assignSucceeds = assignSucceeds;
            _terminateSucceeds = terminateSucceeds;
            _assignThrows = assignThrows;
            _waitForFile = waitForFile;
        }

        public int AssignCalls { get; private set; }
        public int TerminateCalls { get; private set; }
        public int DisposeCalls { get; private set; }

        public bool Available => true;

        public bool Assign(IntPtr processHandle)
        {
            AssignCalls++;
            if (_waitForFile is not null)
            {
                // 等假引擎把 PID 写出来再抛：保证"进程已经真正跑起来"，检验的是回收而不是启动竞态。
                var waited = System.Diagnostics.Stopwatch.StartNew();
                while (waited.Elapsed < TimeSpan.FromSeconds(10)
                       && !(File.Exists(_waitForFile) && new FileInfo(_waitForFile).Length > 0))
                {
                    System.Threading.Thread.Sleep(50);
                }
            }
            // V3.29.123：模拟 AssignProcessToJobObject 抛异常（而不是返回 false）。
            if (_assignThrows) throw new InvalidOperationException("injected: Assign failed");
            return _assignSucceeds;
        }

        public bool Terminate(uint exitCode)
        {
            TerminateCalls++;
            return _terminateSucceeds;
        }

        public void Dispose() { DisposeCalls++; }
    }

    /// <summary>
    /// P1-02 的回归：作业对象绑不上时，取消超时必须真的把进程收走，而且只杀一次、只记一条。
    /// 用假引擎（只 sleep、不读取消文件）复现"引擎不配合"的场景——真引擎收到取消文件会在文件边界退出，
    /// 那样永远走不到强杀分支。
    /// </summary>
    private static void CoreCancelFallbackChecks(string state, string repoRoot, string logs, string work, string videoDir)
    {
        var fakeEngine = Path.Combine(work, "fake-engine.ps1");
        // 不带 param 块：必须容忍 EngineRunner 传的一长串命名参数（-Profile / -QueueJobId …）
        File.WriteAllText(fakeEngine,
            "# 假引擎：只睡，不读取消文件，用来验证队列的强杀回退" + Environment.NewLine +
            "Start-Sleep -Seconds 600" + Environment.NewLine +
            "exit 0" + Environment.NewLine);

        var cases = new[]
        {
            new { Name = "绑定失败→进程树强杀", Assign = false, Terminate = true, ExpectPath = "tree" },
            new { Name = "绑定成功但 Terminate 失败→回退进程树", Assign = true, Terminate = false, ExpectPath = "job+tree" }
        };

        foreach (var item in cases)
        {
            var caseState = Path.Combine(state, "cancel-" + (item.Assign ? "assign-ok" : "assign-fail"));
            var caseLogs = Path.Combine(logs, "cancel-" + (item.Assign ? "assign-ok" : "assign-fail"));
            var store = new QueueStore(caseState);
            var fake = new FakeJobObject(item.Assign, item.Terminate);
            var runner = new EngineRunner(store, repoRoot, caseLogs, null, () => fake)
            {
                ScriptResolver = _ => fakeEngine,
                CancelGraceSeconds = 2,
                KillSettleSeconds = 5
            };

            var batch = new Batch
            {
                MediaKind = MediaKind.Video,
                Settings = new BatchSettings { OutputMode = "source", VideoMinGainPercent = 0 }
            };
            var segment = new Segment { Inputs = { Path.Combine(videoDir, "v1.mp4") } };
            batch.Segments.Add(segment);
            var group = new RunGroup { Segments = new[] { segment } };

            var sw = System.Diagnostics.Stopwatch.StartNew();
            var task = runner.RunAsync(batch, group, _ => { }, CancellationToken.None);
            var registered = WaitUntil(() => runner.HasRunning(group.Id), TimeSpan.FromSeconds(10));
            runner.RequestCancel(group);
            var finished = task.Wait(TimeSpan.FromSeconds(30));
            sw.Stop();

            EngineOutcome outcome = finished ? task.Result : new EngineOutcome();
            var logPath = Path.Combine(Path.GetFullPath(caseLogs), $"queue-{group.JobId}.log");
            var killLines = File.Exists(logPath)
                ? File.ReadAllLines(logPath).Count(l => l.Contains("取消宽限", StringComparison.Ordinal))
                : 0;

            Add("取消回退", $"{item.Name}：进程确实退出", registered && finished && !outcome.Abandoned,
                $"注册={registered} 完成={finished} 耗时={sw.Elapsed.TotalSeconds:0.0}s 放弃={outcome.Abandoned}");
            Add("取消回退", $"{item.Name}：走了预期路径", outcome.KillPath == item.ExpectPath,
                $"killPath={outcome.KillPath ?? "(null)"}（期望 {item.ExpectPath}）");
            Add("取消回退", $"{item.Name}：强杀只做一次（日志只有一条）", killLines == 1, $"{killLines} 条取消宽限日志");
        }

        // 未注册的组不能假装杀成功
        var strayRunner = new EngineRunner(new QueueStore(Path.Combine(state, "cancel-stray")), repoRoot,
            Path.Combine(logs, "cancel-stray"));
        Add("取消回退", "未注册的组调用 KillTree 返回 false",
            !strayRunner.KillTree(new RunGroup { Segments = Array.Empty<Segment>() }), "返回 true 说明入口会谎报成功");

        // V3.29.123（报告 3.5 / P0-03、P0-05）：Assign 抛异常时进程与资源也必须被回收。
        // 假引擎先把 PID 写进文件再长睡；FakeJobObject.Assign 等到 PID 文件出现后抛异常，
        // 复现"进程已启动、绑定到一半炸了"——以前这一步在主 try/finally 之外，进程会成为孤儿。
        var throwPidFile = Path.Combine(work, "assign-throw.pid");
        if (File.Exists(throwPidFile)) File.Delete(throwPidFile);
        var throwEngine = Path.Combine(work, "fake-engine-assign-throw.ps1");
        File.WriteAllText(throwEngine,
            "# 假引擎：写下 PID 再长睡，用来验证 Assign 抛异常时进程被统一所有权边界回收" + Environment.NewLine +
            "$PID | Set-Content -LiteralPath '" + throwPidFile.Replace("'", "''") + "' -Encoding ascii" + Environment.NewLine +
            "Start-Sleep -Seconds 600" + Environment.NewLine +
            "exit 0" + Environment.NewLine);
        var throwStore = new QueueStore(Path.Combine(state, "cancel-assign-throw"));
        var throwLogs = Path.Combine(logs, "cancel-assign-throw");
        var throwFake = new FakeJobObject(true, true, assignThrows: true, waitForFile: throwPidFile);
        var throwRunner = new EngineRunner(throwStore, repoRoot, throwLogs, null, () => throwFake)
        {
            ScriptResolver = _ => throwEngine,
            CancelGraceSeconds = 2,
            KillSettleSeconds = 5
        };
        var throwBatch = new Batch
        {
            MediaKind = MediaKind.Video,
            Settings = new BatchSettings { OutputMode = "source", VideoMinGainPercent = 0 }
        };
        var throwSegment = new Segment { Inputs = { Path.Combine(videoDir, "v1.mp4") } };
        throwBatch.Segments.Add(throwSegment);
        var throwGroup = new RunGroup { Segments = new[] { throwSegment } };
        var throwWatch = System.Diagnostics.Stopwatch.StartNew();
        var throwTask = throwRunner.RunAsync(throwBatch, throwGroup, _ => { }, CancellationToken.None);
        var throwFinished = throwTask.Wait(TimeSpan.FromSeconds(30));
        throwWatch.Stop();
        var throwOutcome = throwFinished ? throwTask.Result : new EngineOutcome();
        var throwPid = 0;
        var pidFileSeen = WaitUntil(() =>
        {
            if (!File.Exists(throwPidFile)) return false;
            return int.TryParse(File.ReadAllText(throwPidFile).Trim(), out throwPid) && throwPid > 0;
        }, TimeSpan.FromSeconds(3));
        var pidStillAlive = false;
        if (pidFileSeen)
        {
            try
            {
                using var leftover = System.Diagnostics.Process.GetProcessById(throwPid);
                pidStillAlive = !leftover.HasExited;
            }
            catch (ArgumentException) { pidStillAlive = false; }
            catch (InvalidOperationException) { pidStillAlive = false; }
        }
        Add("进程所有权", "Assign 抛异常：收敛为失败结果，进程被回收，作业对象释放且运行登记清空",
            throwFinished && throwOutcome.Status == "failed" && throwOutcome.ResultMissing
            && (throwOutcome.ErrorTail?.Contains("作业对象绑定异常") ?? false)
            && throwFake.AssignCalls == 1 && throwFake.DisposeCalls == 1
            && pidFileSeen && !pidStillAlive && !throwRunner.HasRunning(throwGroup.Id)
            && throwWatch.Elapsed < TimeSpan.FromSeconds(25),
            $"完成={throwFinished} 状态={throwOutcome.Status} 尾部={throwOutcome.ErrorTail ?? "(空)"} pid已见={pidFileSeen} pid仍活={pidStillAlive} 处置={throwFake.DisposeCalls} 耗时={throwWatch.Elapsed.TotalSeconds:0.0}s");

        // 强杀后的临时产物清理：只删登记过的且文件名含 .partial 的路径，用户自己的同名风格文件不能被误删
        var cleanDir = Path.Combine(work, "cancel-temps");
        Directory.CreateDirectory(cleanDir);
        var ownedPartial = Path.Combine(cleanDir, "film.partial.mp4");
        var userPartial = Path.Combine(cleanDir, "user.partial.mp4");
        var realOutput = Path.Combine(cleanDir, "film.hevc.mp4");
        var missingPartial = Path.Combine(cleanDir, "gone.partial.mp4");
        File.WriteAllText(ownedPartial, "x");
        File.WriteAllText(userPartial, "x");
        File.WriteAllText(realOutput, "x");

        var registryRoot = Path.Combine(state, "cancel-temps");
        Directory.CreateDirectory(registryRoot);
        var resultPath = Path.Combine(registryRoot, "job-temps.result.json");
        // 清单里故意混进一个真实产物：即使登记了，文件名不带 .partial 也不能删。
        // 用户自己的 user.partial.mp4 不在清单里，靠"只删登记过的"这一条天然保住。
        File.WriteAllLines(Path.Combine(registryRoot, "job-temps.temps.txt"),
            new[] { ownedPartial, realOutput, missingPartial });
        var tempLog = Path.Combine(logs, "cancel-temps.log");
        EngineRunner.CleanupRegisteredTempsAsync("job-temps", resultPath, tempLog).GetAwaiter().GetResult();

        // 删掉的判定给一点宽限：Windows 上删除可能因外部句柄"挂起"，等一会儿才真消失
        var partialGone = !File.Exists(ownedPartial);
        for (var i = 0; i < 100 && !partialGone; i++)
        {
            System.Threading.Thread.Sleep(20);
            partialGone = !File.Exists(ownedPartial);
        }

        // 先确认这台机器的删除是不是真生效：受管环境里 DeleteFile 会"报成功但不删"，
        // 那种情况下"已删掉"无从判定，只能降级成 SKIP；"没误删产物"这半仍然要判。
        var deletesWork = ProbeDeleteWorks(cleanDir);
        var keptOk = File.Exists(realOutput) && File.Exists(userPartial);
        if (!keptOk)
        {
            Add("取消回退", "强杀清理只删登记的 partial（真实产物与未登记的用户 partial 都保留）", false,
                $"误删：产物保留={File.Exists(realOutput)} 用户 partial 保留={File.Exists(userPartial)}");
        }
        else if (!deletesWork)
        {
            AddSkipped("取消回退", "强杀清理只删登记的 partial（真实产物与未登记的用户 partial 都保留）",
                "本机删除被虚拟化（File.Delete 不抛错但文件仍在），跳过“登记 partial 已删除”判定；产物与用户 partial 均保留");
        }
        else
        {
            Add("取消回退", "强杀清理只删登记的 partial（真实产物与未登记的用户 partial 都保留）",
                partialGone && keptOk,
                $"登记 partial 已删={partialGone} 产物保留={File.Exists(realOutput)} 用户 partial 保留={File.Exists(userPartial)}");
        }
    }

    // ---------------- 逐文件进度落盘 ----------------

    /// <summary>
    /// 组内某个文件已经 file-done、引擎进程还在跑的时候，这个结局必须已经写进快照。
    /// 否则中途崩溃或掉电会把已完成的文件记成中断，重跑时每个都要重新哈希一遍源文件。
    /// 假引擎写完一条 file-done 就继续睡，断言因此发生在"进程仍在跑"的窗口里。
    /// </summary>
    private static void CoreProgressPersistChecks(string state, string repoRoot, string logs, string work, string videoDir)
    {
        var fakeEngine = Path.Combine(work, "fake-engine-filedone.ps1");
        // 不带 param 块：必须容忍 EngineRunner 传的一长串命名参数（-Profile / -QueueJobId …）
        File.WriteAllText(fakeEngine,
            "# 假引擎：写一条 file-done 后继续睡，模拟组内文件已完成、进程仍在跑" + Environment.NewLine +
            "$progress = $null" + Environment.NewLine +
            "for ($i = 0; $i -lt $args.Count - 1; $i++) { if ($args[$i] -eq '-QueueProgressPath') { $progress = $args[$i + 1] } }" + Environment.NewLine +
            "$line = '{\"stage\":\"file-done\",\"status\":\"SUCCESS\",\"index\":1,\"total\":1,\"percent\":100}'" + Environment.NewLine +
            "[IO.File]::AppendAllText($progress, $line + \"`n\", [Text.UTF8Encoding]::new($false))" + Environment.NewLine +
            "Start-Sleep -Seconds 30" + Environment.NewLine +
            "exit 0" + Environment.NewLine);

        var progStore = new QueueStore(Path.Combine(state, "progress-persist"));
        using var service = QueueTui.CreateService(progStore, repoRoot, logs);
        service.Runner.ScriptResolver = _ => fakeEngine;
        service.ProgressSaveThrottleSeconds = 0;

        service.Add(new[] { Path.Combine(videoDir, "v1.mp4") }, new BatchSettings
        {
            OutputMode = "source",
            VideoProfile = "live",
            VideoMinGainPercent = 0
        });
        service.Start();

        var persisted = WaitUntil(
            () => IsTerminalStateText(SnapshotSegmentState(progStore.SnapshotPath)) && service.RunningSegment is not null,
            TimeSpan.FromSeconds(12));
        var onDisk = SnapshotSegmentState(progStore.SnapshotPath);
        var groupStillRunning = service.RunningSegment is not null;

        Add("进度落盘", "file-done 在引擎仍在运行时写进快照", persisted && groupStillRunning,
            $"快照终态={onDisk ?? "(无)"} 引擎仍在跑={groupStillRunning}");

        Add("进度落盘", "落盘的终态就是 file-done 给的结局（不是别的状态）",
            onDisk == nameof(SegmentState.Completed),
            $"磁盘={onDisk ?? "(无)"} 期望={nameof(SegmentState.Completed)}");

        service.KillCurrent();
        WaitForIdle(service, TimeSpan.FromSeconds(30));

        // 节流窗口内不能写：进度回调是每轮轮询都触发的，不节流的话几百张小图会每张序列化一次整份快照。
        var throttleStore = new QueueStore(Path.Combine(state, "progress-throttle"));
        using var throttled = QueueTui.CreateService(throttleStore, repoRoot, logs);
        throttled.Runner.ScriptResolver = _ => fakeEngine;
        throttled.ProgressSaveThrottleSeconds = 30;
        throttled.Add(new[] { Path.Combine(videoDir, "v1.mp4") }, new BatchSettings
        {
            OutputMode = "source",
            VideoProfile = "live",
            VideoMinGainPercent = 0
        });
        throttled.Start();

        var fileDoneSeen = WaitUntil(() => throttled.RunningSegment?.State.IsTerminal() == true, TimeSpan.FromSeconds(12));
        var throttledOnDisk = SnapshotSegmentState(throttleStore.SnapshotPath);
        var throttledStillRunning = throttled.RunningSegment is not null;

        Add("进度落盘", "节流窗口内 file-done 只改内存、不落盘（磁盘仍是 Running）",
            fileDoneSeen && throttledStillRunning && throttledOnDisk == nameof(SegmentState.Running),
            $"内存终态={fileDoneSeen} 引擎仍在跑={throttledStillRunning} 磁盘={throttledOnDisk ?? "(无)"}");

        throttled.KillCurrent();
        WaitForIdle(throttled, TimeSpan.FromSeconds(30));

        // 进度回调里的落盘一旦外泄，EngineRunner.ReadProgress 会返回旧 offset 并无限重放同一段，
        // 进度解析就永久停在那里、后面的 file-done 再也读不到——所以这里直接灌异常确认两层都不外泄。
        Exception? captured = null;
        var leaked = false;
        try
        {
            QueueService.RunProgressSave(
                () => throw new InvalidOperationException("进度落盘炸了"),
                ex => captured = ex);
        }
        catch { leaked = true; }
        Add("进度落盘", "进度回调里的落盘异常不外泄（外泄会让进度解析永久卡住）",
            !leaked && captured is InvalidOperationException,
            $"外泄={leaked} 捕获={captured?.GetType().Name ?? "(null)"}");

        var leakedFromHandler = false;
        try
        {
            QueueService.RunProgressSave(
                () => throw new IOException("快照写不进去"),
                _ => throw new InvalidOperationException("记事件也炸了"));
        }
        catch { leakedFromHandler = true; }
        Add("进度落盘", "记录失败（onFailure 自己再抛）同样不外泄", !leakedFromHandler,
            $"外泄={leakedFromHandler}");

        using (var defaults = QueueTui.CreateService(new QueueStore(Path.Combine(state, "progress-defaults")), repoRoot, logs))
        {
            Add("进度落盘", "默认节流间隔是 10 秒",
                defaults.ProgressSaveThrottleSeconds == 10,
                $"实际={defaults.ProgressSaveThrottleSeconds}");
        }
    }

    // ---------------- 退出生命周期（P1） ----------------

    /// <summary>
    /// 关闭序列的三条底线：
    /// 1) 导入扫描能被取消——否则界面关闭要白等一次完整的大目录扫描（稳定窗口 2 秒）；
    /// 2) worker 没收敛时不能放单实例锁——另一个实例会在 worker 还在写快照时启动，两个写入者互相覆盖；
    /// 3) worker 收敛后必须放锁——否则第二次启动会被自己留下的锁拦住。
    /// 抢锁一律在另一个线程上做：Mutex 对同一线程是可重入的，同线程 WaitOne(0) 永远成功，测不出问题。
    /// </summary>
    private static void CoreShutdownLifecycleChecks(string state, string repoRoot, string logs, string work, string videoDir)
    {
        static bool TryAcquireFromOtherThread(string name)
        {
            var acquired = false;
            var probe = Task.Run(() =>
            {
                using var other = new Mutex(false, name, out _);
                if (other.WaitOne(0))
                {
                    acquired = true;
                    other.ReleaseMutex();
                }
            });
            probe.Wait(TimeSpan.FromSeconds(5));
            return acquired;
        }

        // 1) 扫描取消：刚写过的文件要等稳定窗口（2 秒），取消必须能在窗口里打断。
        var cancelDir = Path.Combine(work, "cancel-scan");
        Directory.CreateDirectory(cancelDir);
        for (var i = 0; i < 3; i++) WriteDummy(cancelDir, $"c{i}.mp4");

        var importer = new ImportService();
        using (var cts = new CancellationTokenSource())
        {
            var sw = System.Diagnostics.Stopwatch.StartNew();
            Exception? thrown = null;
            var scan = Task.Run(() =>
            {
                try
                {
                    importer.Scan(new[] { cancelDir },
                        new ImportOptions { StableSeconds = 2, StableSamples = 3 }, cts.Token);
                }
                catch (Exception ex) { thrown = ex; }
            });
            Thread.Sleep(200);
            cts.Cancel();
            scan.Wait(TimeSpan.FromSeconds(10));
            sw.Stop();

            Add("退出生命周期", "导入扫描在稳定窗口内可取消（不等满 2 秒）",
                thrown is OperationCanceledException && sw.Elapsed.TotalSeconds < 1.8,
                $"耗时={sw.Elapsed.TotalSeconds:0.00}s 异常={thrown?.GetType().Name ?? "(无)"}");
        }

        // 管道侧同样可取消：Add 必须把 token 传进扫描。
        var addStore = new QueueStore(Path.Combine(state, "shutdown-add"));
        using (var service = QueueTui.CreateService(addStore, repoRoot, logs))
        using (var cts = new CancellationTokenSource())
        {
            var settings = new BatchSettings { OutputMode = "source", VideoProfile = "live", VideoMinGainPercent = 0 };
            Exception? thrown = null;
            var add = Task.Run(() =>
            {
                try { service.Add(new[] { cancelDir }, settings, cancellationToken: cts.Token); }
                catch (Exception ex) { thrown = ex; }
            });
            Thread.Sleep(200);
            cts.Cancel();
            add.Wait(TimeSpan.FromSeconds(10));

            Add("退出生命周期", "入队（管道侧）同样能被取消",
                thrown is OperationCanceledException,
                $"异常={thrown?.GetType().Name ?? "(无)"}");
        }

        // 2) 引擎不配合（假引擎不读取消文件）+ 1 秒上限：worker 收不敛，锁必须留着。
        var fakeEngine = Path.Combine(work, "fake-engine-shutdown.ps1");
        // 不带 param 块：必须容忍 EngineRunner 传的一长串命名参数（-Profile / -QueueJobId …）
        File.WriteAllText(fakeEngine,
            "# 假引擎：只睡，不读取消文件，模拟引擎不配合" + Environment.NewLine +
            "Start-Sleep -Seconds 600" + Environment.NewLine +
            "exit 0" + Environment.NewLine);

        var heldName = "fbe-selftest-shutdown-held-" + Guid.NewGuid().ToString("N");
        var heldMutex = new Mutex(true, heldName);
        var heldStore = new QueueStore(Path.Combine(state, "shutdown-held"));
        var held = QueueTui.CreateService(heldStore, repoRoot, logs);
        held.Runner.ScriptResolver = _ => fakeEngine;
        held.Add(new[] { Path.Combine(videoDir, "v1.mp4") }, new BatchSettings
        {
            OutputMode = "source",
            VideoProfile = "live",
            VideoMinGainPercent = 0
        });
        held.Start();
        var running = WaitUntil(() => held.RunningSegment is not null, TimeSpan.FromSeconds(15));

        var converged = QueueTui.ShutdownSequence(held, null, null, heldMutex, TimeSpan.FromSeconds(1));
        var stolen = TryAcquireFromOtherThread(heldName);
        Add("退出生命周期", "worker 未收敛时保留单实例锁（另一线程抢锁失败）",
            running && !converged && !stolen,
            $"进入运行中={running} 收敛={converged} 被别的线程抢到={stolen}");

        // 收尾：强制终止假引擎让 worker 自己落地（Shutdown 幂等，不会再等一轮）。
        held.KillCurrent();
        WaitForIdle(held, TimeSpan.FromSeconds(60));
        try { heldMutex.ReleaseMutex(); } catch { /* 忽略 */ }
        heldMutex.Dispose();

        // 3) 引擎配合（假引擎立刻退出）：worker 收敛，锁必须放掉。
        var quickEngine = Path.Combine(work, "fake-engine-quick.ps1");
        File.WriteAllText(quickEngine,
            "# 假引擎：立刻退出，让 worker 正常收敛" + Environment.NewLine +
            "exit 0" + Environment.NewLine);

        var freeName = "fbe-selftest-shutdown-free-" + Guid.NewGuid().ToString("N");
        var freeMutex = new Mutex(true, freeName);
        var freeStore = new QueueStore(Path.Combine(state, "shutdown-free"));
        var free = QueueTui.CreateService(freeStore, repoRoot, logs);
        free.Runner.ScriptResolver = _ => quickEngine;
        free.Add(new[] { Path.Combine(videoDir, "v1.mp4") }, new BatchSettings
        {
            OutputMode = "source",
            VideoProfile = "live",
            VideoMinGainPercent = 0
        });
        free.Start();
        WaitForIdle(free, TimeSpan.FromSeconds(30));

        var freeConverged = QueueTui.ShutdownSequence(free, null, null, freeMutex, TimeSpan.FromSeconds(10));
        var acquired = TryAcquireFromOtherThread(freeName);
        Add("退出生命周期", "worker 收敛后放掉单实例锁（另一线程能抢到）",
            freeConverged && acquired,
            $"收敛={freeConverged} 另一线程抢到={acquired}");
    }

    // ---------------- 派发线程与管道收尾（V3.29.7） ----------------

    private static void CoreWorkerResilienceChecks(string state, string repoRoot, string logs, string work, string videoDir)
    {
        // 假引擎只挂 2 秒：既足够让段进入 Running，又不会让 runner 的停滞看门狗
        // （默认 600 秒没有进度就判停滞）把整轮自检拖成十分钟。
        var fakeEngine = Path.Combine(work, "fake-engine-hang.ps1");
        File.WriteAllText(fakeEngine,
            "# 假引擎：什么都不写，只是挂着，让段停在 Running" + Environment.NewLine +
            "Start-Sleep -Seconds 2" + Environment.NewLine +
            "exit 0" + Environment.NewLine);

        // 1) 派发线程抛异常后：线程继续活着，运行中的段不能永远停在 Running。
        var faultStore = new QueueStore(Path.Combine(state, "worker-fault"));
        using (var service = QueueTui.CreateService(faultStore, repoRoot, logs))
        {
            service.Runner.ScriptResolver = _ => fakeEngine;
            service.Add(new[] { Path.Combine(videoDir, "v1.mp4") }, new BatchSettings
            {
                OutputMode = "source",
                VideoProfile = "live",
                VideoMinGainPercent = 0
            });
            service.Start();

            var running = WaitUntil(() => service.RunningSegment is not null, TimeSpan.FromSeconds(15));
            var messageCount = 0;
            service.Message += _ => messageCount++;
            service.HandleWorkerLoopFault(new InvalidOperationException("自检注入：派发线程炸了"));
            var afterFault = service.SegmentsSnapshot().FirstOrDefault()?.State;

            Add("派发线程", "注入异常后运行中的段被标为中断（不会永远停在 Running）",
                running && afterFault == SegmentState.Interrupted,
                $"先进入运行中={running}；异常后状态={afterFault?.ToString() ?? "(无)"}");

            Add("派发线程", "注入异常后线程仍可继续派发（IsWorkerRunning 为真，且有对外提示）",
                service.IsWorkerRunning && messageCount > 0,
                $"IsWorkerRunning={service.IsWorkerRunning} 提示条数={messageCount}");

            // 不调 KillCurrent：收尾已经把运行组摘掉了（这正是"界面不再显示运行中"的效果），
            // 假引擎 2 秒后自己退出，等它落地即可。
            WaitForIdle(service, TimeSpan.FromSeconds(30));
        }

        // 2) 事件处理器是前端代码：它抛异常时，入队这次调用本身不能失败。
        var throwStore = new QueueStore(Path.Combine(state, "changed-throw"));
        using (var service = QueueTui.CreateService(throwStore, repoRoot, logs))
        {
            service.Changed += () => throw new InvalidOperationException("自检注入：UI 处理器炸了");
            AddOutcome? outcome = null;
            var leaked = false;
            try
            {
                outcome = service.Add(new[] { Path.Combine(videoDir, "v1.mp4") }, new BatchSettings
                {
                    OutputMode = "source",
                    VideoProfile = "live",
                    VideoMinGainPercent = 0
                });
            }
            catch { leaked = true; }

            Add("派发线程", "Changed 处理器抛异常不会让入队失败",
                !leaked && outcome?.AcceptedCount == 1,
                $"外泄={leaked} 接受={outcome?.AcceptedCount.ToString() ?? "(null)"}");
        }

        // 3) 进程退出后的管道排空必须有上限：永不完成的管道要按超时返回，不能让收尾一起挂住。
        var never = new TaskCompletionSource<bool>();
        var stopwatch = System.Diagnostics.Stopwatch.StartNew();
        var drainedNever = EngineRunner.DrainWithinAsync(new[] { never.Task }, TimeSpan.FromMilliseconds(80))
            .GetAwaiter().GetResult();
        stopwatch.Stop();
        var drainedDone = EngineRunner.DrainWithinAsync(new[] { Task.CompletedTask }, TimeSpan.FromSeconds(5))
            .GetAwaiter().GetResult();

        Add("管道收尾", "排空等待有上限：未完成的管道按超时返回，已完成的立即返回",
            !drainedNever && drainedDone && stopwatch.Elapsed < TimeSpan.FromSeconds(5),
            $"未完成→{drainedNever}（{stopwatch.ElapsedMilliseconds}ms）已完成→{drainedDone}");
    }

    /// <summary>读快照里第一个段的状态文本；快照不存在、还在写或没有当前批次时返回 null。</summary>
    private static string? SnapshotSegmentState(string snapshotPath)
    {
        try
        {
            if (!File.Exists(snapshotPath)) return null;
            using var doc = JsonDocument.Parse(File.ReadAllText(snapshotPath, Encoding.UTF8));
            if (!doc.RootElement.TryGetProperty("CurrentBatch", out var batch) || batch.ValueKind != JsonValueKind.Object) return null;
            if (!batch.TryGetProperty("Segments", out var segments) || segments.ValueKind != JsonValueKind.Array) return null;
            foreach (var segment in segments.EnumerateArray())
            {
                if (segment.TryGetProperty("State", out var state) && state.ValueKind == JsonValueKind.String)
                {
                    return state.GetString();
                }
            }
            return null;
        }
        catch
        {
            return null;
        }
    }

    /// <summary>快照里的状态文本是不是终态（Pending/Running 之外的都算）。</summary>
    private static bool IsTerminalStateText(string? state) =>
        state is nameof(SegmentState.Completed) or nameof(SegmentState.Skipped) or nameof(SegmentState.Failed)
            or nameof(SegmentState.Cancelled) or nameof(SegmentState.Interrupted);

    // ---------------- 镜像根与图片批（V3.25.1） ----------------

    private static void CoreMirrorRootChecks(string state, string repoRoot, string logs, string work)
    {
        var inRoot = Path.Combine(work, "in-mirror");
        var sub = Path.Combine(inRoot, "sub");
        Directory.CreateDirectory(sub);
        WriteDummy(inRoot, "m1.mp4");
        WriteDummy(sub, "m2.mp4");
        var outRoot = Path.Combine(work, "out-mirror");
        Directory.CreateDirectory(outRoot);

        var store = new QueueStore(Path.Combine(state, "mirror"));
        using var service = new QueueService(store, repoRoot, logs);
        var settings = new BatchSettings
        {
            OutputMode = "external",
            OutputRoot = outRoot,
            VideoProfile = "live",
            VideoMinGainPercent = 0,
            ChunkSize = 2
        };
        service.Add(new[] { inRoot }, settings);

        var batch = service.LiveCurrentBatch;
        var expected = MediaKinds.Normalize(inRoot);
        Add("镜像根", "建批时把批次根固定成入队集合的公共父目录",
            batch is not null && string.Equals(batch.Settings.MirrorRoot, expected, StringComparison.OrdinalIgnoreCase),
            $"MirrorRoot={batch?.Settings.MirrorRoot}（期望 {expected}）");

        var runner = new EngineRunner(store, repoRoot, logs);
        string ArgAfter(List<string> args, string name)
        {
            var idx = args.IndexOf(name);
            return idx >= 0 && idx + 1 < args.Count ? args[idx + 1] : "";
        }

        if (batch is not null && batch.Segments.Count == 2)
        {
            var one = runner.BuildArguments(batch, new RunGroup { Segments = new[] { batch.Segments[0] } },
                "mirror-one", "p.json", "r.json", "c.flag");
            var two = runner.BuildArguments(batch, new RunGroup { Segments = batch.Segments.ToArray() },
                "mirror-two", "p.json", "r.json", "c.flag");
            var rootOne = ArgAfter(one, "-MirrorRoot");
            var rootTwo = ArgAfter(two, "-MirrorRoot");
            Add("镜像根", "单文件与合并派发都走列表且 -MirrorRoot 相同（产物路径与分组无关）",
                one.Contains("-InputListPath") && two.Contains("-InputListPath")
                && rootOne.Length > 0 && string.Equals(rootOne, rootTwo, StringComparison.OrdinalIgnoreCase),
                $"{rootOne} / {rootTwo}");
        }
        else
        {
            Add("镜像根", "单文件与合并派发都走列表且 -MirrorRoot 相同（产物路径与分组无关）", false,
                $"段数={batch?.Segments.Count}（期望 2）");
        }

        // 批次已开始（模拟第一段已完成）后，加入根外的文件：根扩展（只增不减），不拒绝、不重复产出
        if (batch is not null && batch.Segments.Count > 0)
        {
            batch.Segments[0].State = SegmentState.Completed;
            var outside = Path.Combine(work, "in-mirror-outside");
            Directory.CreateDirectory(outside);
            WriteDummy(outside, "m9.mp4");
            var appended = service.Add(new[] { outside });
            var widenedRoot = batch.Settings.MirrorRoot;
            Add("镜像根", "批次开始后追加根外文件：根扩展到公共父目录（不拒绝已有能力）",
                appended.AcceptedCount == 1
                && appended.Import.Rejected.All(r => r.Reason != RejectReason.OutputRootLocked)
                && string.Equals(widenedRoot, MediaKinds.Normalize(work), StringComparison.OrdinalIgnoreCase),
                $"接受 {appended.AcceptedCount} / 新根={widenedRoot}");
        }

        // 图片：一次 Add 的多张图（含同名）必须走 -InputListPath，而不是 N 个 -InputPath 根
        var imgState = new QueueStore(Path.Combine(state, "mirror-img"));
        using var imgService = new QueueService(imgState, repoRoot, logs);
        var dirA = Path.Combine(work, "in-img-a");
        var dirB = Path.Combine(work, "in-img-b");
        Directory.CreateDirectory(dirA);
        Directory.CreateDirectory(dirB);
        WriteDummy(dirA, "IMG_0001.jpg");
        WriteDummy(dirB, "IMG_0001.jpg");
        var imgOut = Path.Combine(work, "out-mirror-img");
        Directory.CreateDirectory(imgOut);
        imgService.Add(new[] { Path.Combine(dirA, "IMG_0001.jpg"), Path.Combine(dirB, "IMG_0001.jpg") },
            new BatchSettings { OutputMode = "external", OutputRoot = imgOut, ImageProfile = "photo" });
        var imgBatch = imgService.CurrentBatch;
        if (imgBatch is not null)
        {
            var imgRunner = new EngineRunner(imgState, repoRoot, logs);
            var imgArgs = imgRunner.BuildArguments(imgBatch,
                new RunGroup { Segments = imgBatch.Segments.ToArray() }, "mirror-img", "p.json", "r.json", "c.flag");
            var imgInputs = imgBatch.Segments.Sum(s => s.Inputs.Count);
            Add("图片批", "一图一段，但派发仍合成一个 -InputListPath（不再每图一个输入根）",
                imgBatch.Segments.Count == 2 && imgBatch.Segments.All(s => s.Inputs.Count == 1) && imgInputs == 2
                && imgArgs.Contains("-InputListPath") && !imgArgs.Contains("-InputPath"),
                $"段数={imgBatch.Segments.Count} / 文件={imgInputs} / 列表={imgArgs.Contains("-InputListPath")}");
            var imgRoot = MediaKinds.CommonAncestor(new[] { Path.Combine(dirA, "IMG_0001.jpg"), Path.Combine(dirB, "IMG_0001.jpg") });
            Add("图片批", "同名图的镜像根是父目录（产物按相对路径落盘，不撞名）",
                string.Equals(imgRoot, MediaKinds.Normalize(work), StringComparison.OrdinalIgnoreCase)
                && string.Equals(imgBatch.Settings.MirrorRoot, imgRoot, StringComparison.OrdinalIgnoreCase),
                $"根={imgBatch.Settings.MirrorRoot}");
        }

        // 稳定判定：N 个刚写入的文件只等一轮窗口，而不是每个文件各睡一次
        var stableDir = Path.Combine(work, "in-stable");
        Directory.CreateDirectory(stableDir);
        WriteDummy(stableDir, "s1.mp4");
        WriteDummy(stableDir, "s2.mp4");
        WriteDummy(stableDir, "s3.mp4");
        var stableStore = new QueueStore(Path.Combine(state, "stable"));
        using var stableService = new QueueService(stableStore, repoRoot, logs);
        var sw = System.Diagnostics.Stopwatch.StartNew();
        stableService.Add(new[] { stableDir });
        sw.Stop();
        Add("稳定判定", "一次 Add 只等一轮稳定窗口（3 个新文件 ≈ 2 秒，不是 6 秒）",
            sw.Elapsed < TimeSpan.FromSeconds(4.5), $"{sw.Elapsed.TotalSeconds:0.0}s");

        CoreRetentionChecks(state, repoRoot, logs);
        CoreHistoryChecks();
    }

}
