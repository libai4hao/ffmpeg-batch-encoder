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
    /// V3.29.115：旁路 GPU 采样。两件事分开测——
    /// 参数解析（`--gpu-sample` / `--gpu-sample-dir`）与宿主行为（关着不起进程、脚本缺失只记状态、
    /// 开着按当前进程起一个、停得掉、停掉还能再起）。
    /// 宿主用例用桩脚本，不依赖真引擎与真实性能计数器：真计数器在 CI/无独显机器上可能没有。
    /// </summary>
    private static void CoreGpuSamplerChecks(string work, string repoRoot, string logs)
    {
        var parseOn = Program.Parse(new[] { "add", work, "--gpu-sample" });
        Add("GPU 采样", "--gpu-sample 打开开关且不要求目录",
            parseOn.Error is null && parseOn.GpuSample && parseOn.GpuSampleDir is null,
            parseOn.Error ?? $"enabled={parseOn.GpuSample} dir={parseOn.GpuSampleDir ?? "<null>"}");

        var explicitDir = Path.Combine(work, "gpu-samples-explicit");
        var parseDir = Program.Parse(new[] { "add", work, "--gpu-sample-dir", explicitDir });
        Add("GPU 采样", "--gpu-sample-dir 顺手打开开关并解析成绝对路径",
            parseDir.Error is null && parseDir.GpuSample
            && string.Equals(parseDir.GpuSampleDir, Path.GetFullPath(explicitDir), StringComparison.OrdinalIgnoreCase),
            parseDir.Error ?? parseDir.GpuSampleDir ?? "<null>");

        var parseMissing = Program.Parse(new[] { "add", work, "--gpu-sample-dir" });
        Add("GPU 采样", "--gpu-sample-dir 缺参数在解析阶段就拒",
            parseMissing.Error is not null && parseMissing.Error.Contains("--gpu-sample-dir"),
            parseMissing.Error ?? "<没有报错>");

        var runner = new EngineRunner(new QueueStore(Path.Combine(work, "gpu-sampler-state")), repoRoot, logs);
        using var host = new GpuSamplerHost();

        var disabledDir = Path.Combine(work, "gpu-disabled");
        var disabledStarted = host.EnsureStarted(repoRoot, runner.PwshPath, logs, disabledDir);
        Add("GPU 采样", "开关关着时不启进程、也不建目录",
            !disabledStarted && host.State == "disabled" && !Directory.Exists(disabledDir),
            $"started={disabledStarted} state={host.State}");

        var emptyRepo = Path.Combine(work, "gpu-empty-repo");
        Directory.CreateDirectory(emptyRepo);
        host.Options = GpuSamplerOptions.EnabledWith(null);
        var missingStarted = host.EnsureStarted(emptyRepo, runner.PwshPath, logs, Path.Combine(work, "gpu-missing"));
        Add("GPU 采样", "仓库里没有采样脚本时判 script-missing，不抛异常",
            !missingStarted && host.State == "script-missing",
            $"started={missingStarted} state={host.State} detail={host.Detail}");

        var stubRepo = Path.Combine(work, "gpu-stub-repo");
        Directory.CreateDirectory(stubRepo);
        File.WriteAllText(Path.Combine(stubRepo, "Measure-Gpu-Counters.ps1"), """
            param(
                [int]$DurationSeconds = 10,
                [int]$IntervalSeconds = 1,
                [int]$FollowProcessId = 0,
                [int]$FollowGraceSeconds = 3,
                [string]$EngineScope = 'followed',
                [string]$SessionId = '',
                [string]$OutputDirectory = '',
                [string]$StopFilePath = ''
            )
            # V3.29.116 桩：跟真脚本一样看哨兵文件收尾，收尾时写一份 summary，
            # 这样自检验的是"优雅停止 → 读到成绩单"的真链路，而不是喂一段假 JSON。
            # V3.29.118：把宿主传进来的 PID/范围/会话号落盘，自检据此确认"跟随"和"统计"已经分开。
            Set-Content -LiteralPath (Join-Path $OutputDirectory 'invocation.txt') -Value @(
                "pid=$FollowProcessId", "scope=$EngineScope", "session=$SessionId")
            $i = 0
            while ($i -lt $DurationSeconds) {
                if ($StopFilePath -and (Test-Path -LiteralPath $StopFilePath)) { break }
                Start-Sleep -Milliseconds 300
                $i++
            }
            @{
                sampleCount = 2
                durationSeconds = 1.2
                sessionId = $SessionId
                engineScope = $EngineScope
                engines = @{
                    videoencode = @{ Count = 2; Mean = 40; P95 = 60; Max = 61.5 }
                    video = @{ Count = 2; Mean = 12; P95 = 18; Max = 19.7 }
                }
                gpuMemoryMb = @{ Count = 2; Mean = 5000; P95 = 6000; Max = 6144 }
                thermal = @{ hotspotC = @{ Count = 0; Mean = $null; P95 = $null; Max = $null } }
                follow = @{ stopReason = 'stop-file' }
                csv = (Join-Path $OutputDirectory 'samples.csv')
            } | ConvertTo-Json -Depth 5 |
                Set-Content -LiteralPath (Join-Path $OutputDirectory 'gpu-summary-20260101-000000.json')
            """);
        var stubDir = Path.Combine(work, "gpu-stub-out");
        var started = host.EnsureStarted(stubRepo, runner.PwshPath, logs, stubDir);
        var firstSessionDir = host.OutputDirectory;
        Add("GPU 采样", "开着开关时按当前进程起一个采样器并建会话目录",
            started && host.State == "running"
            && firstSessionDir is not null && Directory.Exists(firstSessionDir)
            && firstSessionDir.StartsWith(Path.Combine(stubDir, "session-"), StringComparison.OrdinalIgnoreCase)
            && File.Exists(Path.Combine(firstSessionDir, "sampler.log")),
            $"started={started} state={host.State} dir={firstSessionDir}");

        // V3.29.118：队列跟的是自己的 PID（判断何时停），引擎统计必须整卡（-EngineScope all），
        // 两者不能再共用一个 PID——编码在 ffmpeg 子进程里，按队列 PID 过滤会把编码负载滤光。
        var invocationPath = Path.Combine(firstSessionDir ?? stubDir, "invocation.txt");
        // 桩脚本用 Set-Content 写 invocation.txt，写入时持有句柄；直接 ReadAllLines 会在两者撞上时
        // 抛共享冲突 IOException（GitHub 托管 runner 上已偶发两次：289 项自检中途异常收敛成 267 项）。
        // 改用 FileShare.ReadWrite 读并短重试，等到 pid/scope/session 三行都齐再判定。
        var invocation = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        for (var wait = 0; wait < 40; wait++)
        {
            if (File.Exists(invocationPath))
            {
                try
                {
                    var parsed = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                    using (var stream = new FileStream(invocationPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                    using (var reader = new StreamReader(stream))
                    {
                        string? line;
                        while ((line = reader.ReadLine()) is not null)
                        {
                            var at = line.IndexOf('=');
                            if (at > 0) parsed[line[..at].Trim()] = line[(at + 1)..].Trim();
                        }
                    }
                    if (parsed.ContainsKey("pid") && parsed.ContainsKey("scope") && parsed.ContainsKey("session"))
                    {
                        invocation = parsed;
                        break;
                    }
                }
                catch (IOException)
                {
                    // 桩还在写，下一轮再读
                }
            }
            Thread.Sleep(50);
        }
        invocation.TryGetValue("pid", out var pidArg);
        invocation.TryGetValue("scope", out var scopeArg);
        invocation.TryGetValue("session", out var sessionArg);
        Add("GPU 采样", "跟随 PID 只用于存活判定，GPU 引擎统计按整卡（-EngineScope all + 每次会话 ID）",
            pidArg == Environment.ProcessId.ToString()
            && scopeArg == "all"
            && !string.IsNullOrEmpty(sessionArg) && sessionArg.Length >= 8,
            invocation.Count == 0 ? "<没有 invocation.txt>" :
                $"pid={pidArg} scope={scopeArg} session={sessionArg} hostPid={Environment.ProcessId}");

        var stoppedReport = host.Stop("selftest");
        Add("GPU 采样", "停止后状态落 stopped 且进程已退出",
            host.State == "stopped" && !host.IsRunning,
            $"state={host.State} detail={host.Detail}");

        Add("GPU 采样", "优雅停止后读回 summary（拍数/编码峰值/通用 video 峰值/显存/停止原因），Max 为 null 也不整份作废",
            stoppedReport is not null && stoppedReport.SampleCount == 2
            && Math.Abs((stoppedReport.PeakEncodePercent ?? 0) - 61.5) < 0.01
            && Math.Abs((stoppedReport.PeakVideoPercent ?? 0) - 19.7) < 0.01
            && Math.Abs((stoppedReport.PeakMemoryMb ?? 0) - 6144) < 0.01
            && stoppedReport.MaxTempC is null
            && stoppedReport.StopReason == "stop-file",
            stoppedReport is null
                ? "<没有成绩单>"
                : $"拍={stoppedReport.SampleCount} 编码={stoppedReport.PeakEncodePercent} 视频={stoppedReport.PeakVideoPercent} 显存={stoppedReport.PeakMemoryMb} 温度={stoppedReport.MaxTempC?.ToString() ?? "<null>"} 原因={stoppedReport.StopReason}");

        var sampleSuffix = QueueTui.GpuSampleSuffix(new GpuSampleSummary
        {
            SampleCount = 12,
            PeakEncodePercent = 61.5,
            PeakVideoPercent = 19.7,
            PeakMemoryMb = 6144,
            MaxTempC = 73.5
        });
        Add("GPU 采样", "批次行摘要按拍数/编码/视频/显存/温度顺序拼，缺的读数不占位",
            sampleSuffix.Contains("12 拍") && sampleSuffix.Contains("编码 61.5%")
            && sampleSuffix.Contains("视频 19.7%")
            && sampleSuffix.Contains("显存 6.0 GB") && sampleSuffix.Contains("73.5℃")
            && QueueTui.GpuSampleSuffix(null) == ""
            && QueueTui.GpuSampleSuffix(new GpuSampleSummary { SampleCount = 1, PeakMemoryMb = 2048 })
                == "    GPU 1 拍 / 显存 2.0 GB",
            sampleSuffix.Trim());

        // V3.29.118：第一批成功、第二批启动失败（输出路径是个文件）——第二批绝不能捡第一批的成绩单。
        var blockedDir = Path.Combine(work, "gpu-blocked-dir");
        File.WriteAllText(blockedDir, "not a directory");
        var blockedStarted = host.EnsureStarted(stubRepo, runner.PwshPath, logs, blockedDir);
        var staleReport = host.Stop("batch-2");
        Add("GPU 采样", "上一批成功、这一批启动失败时 Stop 返回 null，不回填旧成绩单",
            !blockedStarted && host.State == "start-failed" && staleReport is null
            && host.Report is null,
            $"started={blockedStarted} state={host.State} report={(staleReport is null ? "<null>" : staleReport.SampleCount.ToString())}");
        File.Delete(blockedDir);

        // V3.29.118：固定 --gpu-sample-dir 时目录会复用。别人（上一批/外部）写的 summary 即使更新，
        // 只要 sessionId 对不上就不能当本次成绩。
        var foreignRepo = Path.Combine(work, "gpu-foreign-repo");
        Directory.CreateDirectory(foreignRepo);
        File.WriteAllText(Path.Combine(foreignRepo, "Measure-Gpu-Counters.ps1"), """
            param(
                [int]$DurationSeconds = 10,
                [int]$IntervalSeconds = 1,
                [int]$FollowProcessId = 0,
                [int]$FollowGraceSeconds = 3,
                [string]$EngineScope = 'followed',
                [string]$SessionId = '',
                [string]$OutputDirectory = '',
                [string]$StopFilePath = ''
            )
            while (-not ($StopFilePath -and (Test-Path -LiteralPath $StopFilePath))) { Start-Sleep -Milliseconds 200 }
            @{
                sampleCount = 99
                durationSeconds = 1
                sessionId = 'foreign-session'
                engines = @{ video = @{ Count = 1; Mean = 99; P95 = 99; Max = 99 } }
                follow = @{ stopReason = 'stop-file' }
            } | ConvertTo-Json -Depth 5 |
                Set-Content -LiteralPath (Join-Path $OutputDirectory 'gpu-summary-20260101-000001.json')
            """);
        var foreignDir = Path.Combine(work, "gpu-foreign-out");
        var foreignStarted = host.EnsureStarted(foreignRepo, runner.PwshPath, logs, foreignDir);
        var foreignReport = host.Stop("batch-3");
        Add("GPU 采样", "目录复用时会话 ID 对不上的 summary 不被当成本批成绩",
            foreignStarted && foreignReport is null,
            $"started={foreignStarted} report={(foreignReport is null ? "<null>" : foreignReport.SampleCount.ToString())}");

        // V3.29.118：AMD 通用 video 指标从成绩单 → 回填对象 → 快照落盘 → TUI 全链路都要在。
        var videoReport = new GpuSamplerReport(12, 60, null, 19.7, 2.1, 6144, null, "batch-done", null, null);
        var videoSummary = GpuSampleSummary.FromReport(videoReport);
        var store = new QueueStore(Path.Combine(work, "gpu-persist"));
        var persistSnapshot = new QueueSnapshot { SchemaVersion = QueueStore.CurrentSchemaVersion };
        persistSnapshot.History.Add(new Batch { GpuSample = videoSummary });
        store.Save(persistSnapshot);
        var persisted = store.Load().History.Single().GpuSample;
        var videoSuffix = QueueTui.GpuSampleSuffix(persisted);
        Add("GPU 采样", "AMD 通用 video 从成绩单回填、落快照到 TUI 都保留为独立指标",
            videoSummary.PeakEncodePercent is null
            && Math.Abs((videoSummary.PeakVideoPercent ?? 0) - 19.7) < 0.01
            && persisted is not null
            && Math.Abs((persisted.PeakVideoPercent ?? 0) - 19.7) < 0.01
            && videoSuffix.Contains("视频 19.7%") && !videoSuffix.Contains("编码"),
            persisted is null
                ? "<没有落盘>"
                : $"编码={persisted.PeakEncodePercent?.ToString() ?? "<null>"} 视频={persisted.PeakVideoPercent} 行={videoSuffix.Trim()}");

        // V3.29.121：成绩单必须回填到"开跑时登记的那个批次"。停止采样要等采样器自己收尾（最多十几秒），
        // 这期间用户追加任务会先把已完成批次归档进历史、再让新批次成为 CurrentBatch；旧实现回填时读
        // CurrentBatch，旧批次的统计就被写进了新批次（历史记录污染）。
        var backfillStore = new QueueStore(Path.Combine(work, "gpu-backfill"));
        var archivedBatch = new Batch { Id = "gpubackfill0001", MediaKind = MediaKind.Video };
        archivedBatch.Segments.Add(new Segment { Inputs = { @"D:\in\a.mp4" }, State = SegmentState.Completed });
        var freshBatch = new Batch { Id = "gpubackfill0002", MediaKind = MediaKind.Video };
        freshBatch.Segments.Add(new Segment { Inputs = { @"D:\in\b.mp4" }, State = SegmentState.Pending });
        backfillStore.Save(new QueueSnapshot
        {
            CurrentBatch = freshBatch,
            History = new List<Batch> { archivedBatch }
        });
        using (var backfillService = new QueueService(backfillStore, repoRoot, logs))
        {
            var originWritten = backfillService.BackfillGpuSample(archivedBatch.Id,
                new GpuSampleSummary { SampleCount = 7, PeakEncodePercent = 61.5 }, out var originDetail);
            var unknownWritten = backfillService.BackfillGpuSample("nosuchbatch0000",
                new GpuSampleSummary { SampleCount = 3 }, out var unknownDetail);
            var noIdWritten = backfillService.BackfillGpuSample(null,
                new GpuSampleSummary { SampleCount = 3 }, out _);
            var reloaded = backfillStore.Load();
            var reloadedArchived = reloaded.History.Single(b => b.Id == archivedBatch.Id).GpuSample;
            Add("GPU 采样", "成绩单按开跑时登记的批次 ID 回填：归档批次拿到数据，停止期间新建的当前批次不被写",
                originWritten && originDetail is null
                && reloadedArchived is not null && reloadedArchived.SampleCount == 7
                && reloaded.CurrentBatch?.GpuSample is null
                && !unknownWritten && unknownDetail is not null
                && !noIdWritten,
                $"归档={(reloadedArchived is null ? "<null>" : reloadedArchived.SampleCount.ToString())}" +
                $" 当前={(reloaded.CurrentBatch?.GpuSample is null ? "<null>" : "有数据")}" +
                $" 未知ID={unknownDetail ?? "<null>"}");
        }

        var restarted = host.EnsureStarted(stubRepo, runner.PwshPath, logs, stubDir);
        Add("GPU 采样", "停掉之后还能为下一批重新起一个（新会话用独立子目录，不覆盖上一批文件）",
            restarted && host.State == "running"
            && host.OutputDirectory is not null && host.OutputDirectory != firstSessionDir,
            $"started={restarted} state={host.State} dir1={firstSessionDir} dir2={host.OutputDirectory}");
        host.Stop("selftest-cleanup");
    }

}
