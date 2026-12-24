using System.Text;

namespace Fbe.Queue.Core;

/// <summary>
/// 引擎命令行拼装器（V3.29.126，Phase 2 从 <see cref="EngineRunner"/> 拆出）。
/// 负责“输入/输出落点 + 队列四参数 + 公共库参数”的固定骨架；媒体设置映射委托给
/// <see cref="BatchSettingsEngineAdapter"/>。保持纯拼装 + 写 inputlist 文件，不启动进程。
/// </summary>
internal sealed class EngineArgumentBuilder
{
    private readonly string _jobsDir;
    private readonly Func<MediaKind, string> _scriptFor;
    private readonly Func<string> _manifestDirectory;

    public EngineArgumentBuilder(string jobsDir, Func<MediaKind, string> scriptFor, Func<string> manifestDirectory)
    {
        _jobsDir = jobsDir;
        _scriptFor = scriptFor;
        _manifestDirectory = manifestDirectory;
    }

    public List<string> Build(Batch batch, RunGroup group, string jobId, string progressPath, string resultPath,
        string cancelPath, string jobLogDir, bool suppressPureGpuObserve = false)
    {
        var settings = batch.Settings;
        // 引擎按"这一组的类型"选（V3.26.0）：混合批次里组内段全是同一类型，
        // 图片段走 Compress-Image、音频段走 Compress-Audio，互不串味。
        var kind = EngineRunner.KindOfGroup(batch, group);
        var args = new List<string>
        {
            "-NoProfile", "-NonInteractive", "-File", _scriptFor(kind)
        };

        var inputs = group.Segments.SelectMany(s => s.Inputs).ToList();
        var sourceMode = BatchSettingsEngineAdapter.IsSourceMode(settings);
        // external 模式且已固定镜像根时，单个文件也走 -InputListPath：-InputPath 的镜像根是
        // "该文件的父目录"，于是 sub\b.mp4 单独跑会落 out\b.hevc.mp4、和别的文件同组却落
        // out\sub\b.hevc.mp4——同一批的产物路径又跟分组绑上了。统一走列表 + 显式根才真正解耦。
        var useInputList = inputs.Count > 1 || (!sourceMode && !string.IsNullOrWhiteSpace(settings.MirrorRoot));

        if (useInputList)
        {
            // 一次跑多个文件（视频/音频的 -ChunkSize>1，图片把一个 Segment 的全部文件），
            // 或 external 模式固定镜像根后的单文件。
            // 列表文件放在队列自己的 jobs 目录，不写源目录（源目录只读是硬规则）；
            // 引擎按行读取，绝对路径一行一个。
            var listPath = Path.Combine(_jobsDir, jobId + ".inputlist.txt");
            File.WriteAllText(listPath, string.Join(Environment.NewLine, inputs) + Environment.NewLine, new UTF8Encoding(false));
            args.Add("-InputListPath");
            args.Add(listPath);
        }
        else
        {
            if (inputs.Count != 1)
            {
                throw new InvalidOperationException($"{MediaKinds.KindLabel(kind)} 分组里没有输入文件。");
            }
            args.Add("-InputPath");
            args.Add(inputs[0]);
        }

        BatchSettingsEngineAdapter.AppendOutputArguments(args, settings, useInputList);
        BatchSettingsEngineAdapter.AppendKindArguments(args, settings, kind, suppressPureGpuObserve);
        BatchSettingsEngineAdapter.AppendPolicyArguments(args, batch);

        args.Add("-ExitWithCode");
        args.Add("-QueueJobId");
        args.Add(jobId);
        args.Add("-QueueProgressPath");
        args.Add(progressPath);
        args.Add("-QueueResultPath");
        args.Add(resultPath);
        args.Add("-CancelFilePath");
        args.Add(cancelPath);

        // 引擎自己的日志/CSV/summary 由队列指定落点（V3.25.15）：一个 job 一个子目录，与
        // queue-<jobId>.log 相邻。不指定的话引擎会按 runId 往 %LOCALAPPDATA% 默认日志根加目录，
        // 排队跑一夜就是几十个互不关联的 runId，排障时对不上号。
        args.Add("-LogDirectory");
        args.Add(Path.Combine(jobLogDir, "jobs", jobId));

        // V3.29.22：清单主目录与日志目录解耦。这里给的是启动时解析、写进快照的那一个：
        // 换日志目录（F10）只换日志，不再把清单一起搬走——搬走会让下一次续跑按无主处理。
        if (sourceMode)
        {
            args.Add("-ManifestDirectory");
            args.Add(_manifestDirectory());
        }

        return args;
    }
}