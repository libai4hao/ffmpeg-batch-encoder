namespace Fbe.Queue.Core;

/// <summary>
/// 入队（Intake）这一块的 partial 实现（V3.29.58，ARCHITECTURE §4.2 第 1 行）：
/// <c>Add</c> / <c>ApplyAddLocked</c>（建批、混合确认、类型筛选）、划一根镜像根（<c>ApplyMirrorRootLocked</c>）、
/// 去重用的 <c>KnownPaths</c>，以及给用户看的三段文案（认不出的理由、跳过尾巴、一条都没有时的说明）。
/// 只拆文件、不拆类型：状态仍在 <c>QueueService</c> 的字段里，锁仍是同一把 <c>_gate</c>，
/// 所以调用顺序与并发约束不变（扫描在锁外、<c>ApplyAddLocked</c> 必须在锁内）。
/// </summary>
public sealed partial class QueueService
{
    // ---------------- 入队（追加） ----------------

    /// <summary>
    /// 入队（追加）。扫描在锁外做，所以取消只会打断扫描、不会留下半截状态；
    /// 取消时抛 <see cref="OperationCanceledException"/>，调用方（管道/界面）负责收尾。
    /// </summary>
    public AddOutcome Add(IEnumerable<string> inputs, BatchSettings? settings = null, bool forceUnstable = false,
        bool allowMixedKinds = false, CancellationToken cancellationToken = default)
    {
        var inputList = inputs.Where(i => !string.IsNullOrWhiteSpace(i)).ToList();

        // 换模式后输出方式会被清成"未选"（V3.25.16）。"未选"不是"默认 external"：
        // 没有位置就不入队，免得加进去、按 F5 才发现整批派不出去。
        // （external 已选但根为空的旧路径保持原样：仍然入队并在结果里提示，见下面。）
        var targetSettings = CurrentBatch?.Settings ?? settings ?? _snapshot.Defaults;
        if (OutputSettings.IsUnset(targetSettings))
        {
            return new AddOutcome
            {
                Message = "还没选输出方式：先定「输出到源目录」或「指定目录」（TUI 按 F10；命令行用 --out <目录> 或 --here），再添加文件。"
            };
        }

        var known = KnownPaths();
        var outputRoot = CurrentBatch?.Settings.OutputRoot ?? Defaults.OutputRoot;

        // 扫描在锁外进行，避免大目录导入卡住界面
        var scan = _importer.Scan(inputList, new ImportOptions
        {
            Recursive = settings?.Recursive ?? Defaults.Recursive,
            StableSeconds = 2,
            StableSamples = 3,
            ForceUnstable = forceUnstable,
            OutputRoot = string.IsNullOrWhiteSpace(outputRoot) ? null : outputRoot,
            KnownPaths = known
        }, cancellationToken);

        AddOutcome outcome;
        lock (_gate)
        {
            outcome = ApplyAddLocked(scan, settings, allowMixedKinds);
            RecomputeLocked();
            _store.Save(_snapshot);
        }

        // external 模式没有输出根时，引擎会在派发那一刻才抛错（EngineRunner 的守卫）。
        // 入队这一步就先说清楚，别让用户以为"加进去了就等结果"。
        var effectiveOutputMode = settings?.OutputMode ?? _snapshot.Defaults.OutputMode;
        var effectiveOutputRoot = CurrentBatch?.Settings.OutputRoot ?? settings?.OutputRoot ?? _snapshot.Defaults.OutputRoot;
        if (outcome.AcceptedCount > 0
            && string.Equals(effectiveOutputMode, "external", StringComparison.OrdinalIgnoreCase)
            && string.IsNullOrWhiteSpace(effectiveOutputRoot))
        {
            outcome = new AddOutcome
            {
                Import = outcome.Import,
                BatchCreated = outcome.BatchCreated,
                Appended = outcome.Appended,
                WholeRejected = outcome.WholeRejected,
                AcceptedCount = outcome.AcceptedCount,
                Message = outcome.Message +
                          "\n⚠ 还没有设置输出目录：external 模式在派发时会直接报错。请先设置（TUI 按 F10，或 `fbe-queue add --output <目录>`）。"
            };
        }

        _store.AppendEvent("add", new
        {
            accepted = outcome.AcceptedCount,
            rejected = outcome.Import.Rejected.Count,
            unstableAccepted = outcome.Import.UnstableAccepted.Count,
            batchCreated = outcome.BatchCreated,
            appended = outcome.Appended,
            wholeRejected = outcome.WholeRejected,
            lockedMediaKind = _snapshot.LockedMediaKind.ToString()
        });

        // 强制收的条目必须在场（用户是按 F8/--force-unstable 明确要求的），但不能悄悄混进正常候选里。
        if (outcome.Import.UnstableAccepted.Count > 0)
        {
            var names = string.Join("、", outcome.Import.UnstableAccepted.Take(3).Select(c => Path.GetFileName(c.Path)));
            var more = outcome.Import.UnstableAccepted.Count > 3 ? $" 等 {outcome.Import.UnstableAccepted.Count} 个" : "";
            _store.AppendEvent("add-unstable-accepted", new { count = outcome.Import.UnstableAccepted.Count });
            Raise($"强制加入了仍在写入的文件：{names}{more}（未等稳定判定，可能在压制时仍在变化）");
        }

        Raise(outcome.Message);
        NotifyChanged();
        if (outcome.AcceptedCount > 0) _signal.Release();
        return outcome;
    }

    private AddOutcome ApplyAddLocked(ImportResult scan, BatchSettings? settings, bool allowMixedKinds = false)
    {
        // 扫描期间队列可能变化：再做一次去重
        var knownNow = KnownPathsLocked();
        foreach (var candidate in scan.Candidates.Where(c => knownNow.Contains(c.Path)).ToList())
        {
            scan.Candidates.Remove(candidate);
            scan.Rejected.Add(new ImportReject
            {
                Path = candidate.Path,
                Kind = candidate.Kind,
                Reason = RejectReason.Duplicate,
                Message = "已在队列中（Pending/Running）"
            });
            scan.KindCounts[candidate.Kind] = Math.Max(0, scan.CountOf(candidate.Kind) - 1);
        }

        // 模式（预设）先筛一遍：选了"视频"模式又拖进图片时，按项拒绝并点名，
        // 而不是让后面的 R3 混合整次拒绝把视频也一起打回去。
        // 混合模式（V3.26.0）不筛：它存在的意义就是三类一起装。
        var mode = Modes.Find(settings?.Mode ?? _snapshot.Defaults.Mode);
        if (mode is not null && mode.Kind is not (MediaKind.None or MediaKind.Mixed))
        {
            foreach (var candidate in scan.Candidates.Where(c => c.Kind != mode.Kind).ToList())
            {
                scan.Candidates.Remove(candidate);
                scan.KindCounts[candidate.Kind] = Math.Max(0, scan.CountOf(candidate.Kind) - 1);
                scan.Rejected.Add(new ImportReject
                {
                    Path = candidate.Path,
                    Kind = candidate.Kind,
                    Reason = RejectReason.ModeMismatch,
                    Message = $"当前模式是「{mode.Label}」，{MediaKinds.KindLabel(candidate.Kind)}不入队；请切到{MediaKinds.KindLabel(candidate.Kind)}模式后单独添加"
                });
            }
        }

        if (scan.Candidates.Count == 0)
        {
            return new AddOutcome
            {
                Import = scan,
                Message = BuildNoCandidateMessage(scan)
            };
        }

        var kinds = scan.KindCounts.Where(kv => kv.Value > 0).Select(kv => kv.Key).ToList();
        var locked = _snapshot.LockedMediaKind;

        if (locked == MediaKind.None)
        {
            // 混合模式（V3.26.0）：显式选了 mixed 才允许一次装多类。
            // 没选模式却混着拖进来时仍按 R3 整次拒绝——那是"用户没想清楚"，不是"用户要混合"。
            var mixedRequested = mode?.Kind == MediaKind.Mixed;
            // FR-13 / R3'：用户确认过"就建成混合批次"（预检卡上按了 Enter），效果与选了混合模式一致。
            // 注意只影响"队列为空时建批"这一支：已锁定的单类型批次仍然不接受别的类型。
            if (allowMixedKinds && kinds.Count > 1) mixedRequested = true;
            // 选了混合模式就建混合批次，哪怕这次只拖进来一类（V3.26.1）：
            // 先加视频、后加图片是最常见的用法，按"首次输入有几类"决定批次类型会让第二次添加被锁拒绝。
            var batchKind = mixedRequested ? MediaKind.Mixed : kinds[0];

            if (kinds.Count > 1 && !mixedRequested)
            {
                // R3（V3.28.9 修订）：不再整次拒绝，而是把"要不要建成混合批次"交回给用户——
                // 预检卡上 Enter 确认后调用方带 allowMixedKinds 再来一次，Esc 就什么都不建。
                // 这一支不落任何状态：批次、锁、计数都不动，用户可以放心地拒绝。
                var rejectedKinds = scan.DescribeKinds();
                foreach (var candidate in scan.Candidates)
                {
                    scan.Rejected.Add(new ImportReject
                    {
                        Path = candidate.Path,
                        Kind = candidate.Kind,
                        Reason = RejectReason.MixedKinds,
                        Message = "混合类型输入：等待确认是否建成混合批次"
                    });
                }
                scan.Candidates.Clear();
                scan.KindCounts.Clear();
                return new AddOutcome
                {
                    Import = scan,
                    WholeRejected = true,
                    NeedsMixedConfirmation = true,
                    MixedSummary = rejectedKinds,
                    Message = $"这批混了 {rejectedKinds}：还没建成批次，等确认（Enter 建成混合批次 / Esc 不建）。\n" +
                              "命令行请显式写 --mode mixed（或 `fbe-queue mixed <路径>`）。"
                };
            }

            ArchiveIfFinishedLocked();
            var batch = new Batch
            {
                MediaKind = batchKind,
                State = BatchState.Idle,
                Settings = settings?.Clone() ?? Defaults.Clone()
            };
            // 批次根在入队这一刻固定：之后无论 -ChunkSize 怎么分组、分几趟跑，
            // 每个文件的产物路径都是 OutputRoot + 相对这个根的路径。
            if (string.Equals(batch.Settings.OutputMode, "external", StringComparison.OrdinalIgnoreCase)) {
                batch.Settings.MirrorRoot = MediaKinds.CommonAncestor(scan.Candidates.Select(c => c.Path));
            }
            _snapshot.CurrentBatch = batch;
            _released = false;      // 新批次默认不放行，等 F5（Start）确认模式与输出方式后再跑
            AddSegmentsLocked(batch, scan.Candidates);

            var described = scan.DescribeKinds();
            return new AddOutcome
            {
                Import = scan,
                BatchCreated = true,
                AcceptedCount = scan.Candidates.Count,
                Message = batchKind == MediaKind.Mixed
                    ? $"已新建混合批次：{described}，派发时各走各的引擎。" + RejectTail(scan)
                    : $"已新建{MediaKinds.KindLabel(batchKind)}批次：{described}。" + RejectTail(scan)
            };
        }

        // 已锁定：混合批次什么类型都收；单类型批次只收同类型，其它逐项拒绝并汇总
        var accepted = new List<ImportCandidate>();
        foreach (var candidate in scan.Candidates)
        {
            if (locked == MediaKind.Mixed || candidate.Kind == locked)
            {
                accepted.Add(candidate);
            }
            else
            {
                scan.Rejected.Add(new ImportReject
                {
                    Path = candidate.Path,
                    Kind = candidate.Kind,
                    Reason = RejectReason.TypeMismatch,
                    Message = $"当前批次是{MediaKinds.KindLabel(locked)}，不能加入{MediaKinds.KindLabel(candidate.Kind)}"
                });
            }
        }

        var rejectedSummary = DescribeRejectedKinds(scan);
        scan.Candidates.Clear();
        scan.KindCounts.Clear();
        foreach (var candidate in accepted)
        {
            scan.Candidates.Add(candidate);
            scan.KindCounts[candidate.Kind] = scan.CountOf(candidate.Kind) + 1;
        }

        var current = _snapshot.CurrentBatch;
        if (accepted.Count == 0 || current is null)
        {
            return new AddOutcome
            {
                Import = scan,
                WholeRejected = accepted.Count == 0,
                Message = $"当前批次是「{MediaKinds.KindLabel(locked)}」，不能加入其它类型。\n" +
                          $"请等{MediaKinds.KindLabel(locked)}批次完成，或取消整个批次后再切换类型。\n" +
                          $"本次已拒绝：{rejectedSummary}。"
            };
        }

        var rootNote = ApplyMirrorRootLocked(current, accepted, scan);
        if (accepted.Count == 0)
        {
            return new AddOutcome
            {
                Import = scan,
                WholeRejected = true,
                Message = rootNote
            };
        }

        current.AppendedCount++;
        AddSegmentsLocked(current, accepted);

        return new AddOutcome
        {
            Import = scan,
            Appended = true,
            AcceptedCount = accepted.Count,
            Message = $"已追加 {accepted.Count} 个{DescribeAcceptedKinds(accepted)}到当前批次尾部（当前任务不受影响）。" +
                      rootNote +
                      (rejectedSummary.Length > 0 || scan.Rejected.Count > 0 ? $"\n本次已拒绝：{rejectedSummary}。" : string.Empty)
        };
    }

    /// <summary>追加结果里"追加了什么类型"的一句话：混合批次里一次可能同时追加两类。</summary>
    private static string DescribeAcceptedKinds(List<ImportCandidate> accepted)
    {
        var parts = new List<string>();
        foreach (var kind in new[] { MediaKind.Video, MediaKind.Image, MediaKind.Audio })
        {
            var n = accepted.Count(c => c.Kind == kind);
            if (n > 0) parts.Add($"{MediaKinds.KindLabel(kind)} {n}");
        }
        return parts.Count <= 1
            ? MediaKinds.KindLabel(accepted.FirstOrDefault()?.Kind ?? MediaKind.None)
            : $"文件（{string.Join("、", parts)}）";
    }

    /// <summary>
    /// 追加时的镜像根处理（V3.25.1）：根取"本批全部输入"的公共父目录，只增不减。
    /// 入队阶段（还没有段开始）追加文件时，根自然扩展到覆盖全部文件，早建/晚建批次得到同一个根；
    /// 批次已开始后追加别处的文件，根同样扩展——已完成项的产物已经落盘、位置不变，
    /// 未开始的段按新根落盘（多出几层子目录），既不会重复产出，也不用拒绝用户的追加。
    /// 唯一拒绝的情况是"跨盘根"：连公共父目录都不存在，无法给整批一个镜像根。
    /// 返回给用户的补充说明（空字符串 = 无需提示）。
    /// </summary>
    private string ApplyMirrorRootLocked(Batch batch, List<ImportCandidate> accepted, ImportResult scan)
    {
        if (!string.Equals(batch.Settings.OutputMode, "external", StringComparison.OrdinalIgnoreCase)) return "";

        var all = batch.Segments.SelectMany(s => s.Inputs).Concat(accepted.Select(c => c.Path)).ToList();
        var widened = MediaKinds.CommonAncestor(all);
        if (string.IsNullOrWhiteSpace(widened))
        {
            RejectAll(accepted, scan, RejectReason.OutputRootLocked,
                "与本批已有文件不在同一个盘根下，无法共用输出镜像根；请先完成本批，或改用 source 输出模式");
            accepted.Clear();   // 只从 scan.Candidates 移除不够：调用方按 accepted.Count 判断整次拒绝
            return "新加入的文件与本批不在同一个盘根下，已全部拒绝。";
        }

        var previous = batch.Settings.MirrorRoot;
        if (string.Equals(widened, previous, StringComparison.OrdinalIgnoreCase)) return "";

        batch.Settings.MirrorRoot = widened;
        return string.IsNullOrWhiteSpace(previous)
            ? ""
            : $"\n输出镜像根已从 {previous} 扩展到 {widened}：已完成项的产物位置不变，未开始的段按新根落盘。";
    }

    private static void RejectAll(List<ImportCandidate> candidates, ImportResult scan, RejectReason reason, string message)
    {
        foreach (var candidate in candidates)
        {
            scan.Candidates.Remove(candidate);
            scan.KindCounts[candidate.Kind] = Math.Max(0, scan.CountOf(candidate.Kind) - 1);
            scan.Rejected.Add(new ImportReject
            {
                Path = candidate.Path,
                Kind = candidate.Kind,
                Reason = reason,
                Message = message
            });
        }
    }

    private void AddSegmentsLocked(Batch batch, List<ImportCandidate> candidates)
    {
        // 按类型 + 卷根分组建段（V3.26.1）：混合批次里一次添加可能同时有视频、图片、音频；
        // 跨盘/跨共享的图片绝不能塞进同一个段——图片引擎在 -InputListPath 下要推导一个镜像根，
        // 跨卷时推导不出来，整段失败（V3.26.0 的典型症状：外部输出 + 不同目录的图片一起压）。
        // 类型与卷的首次出现顺序保持用户拖入顺序，不再把所有图片挪到视频之后。
        var buckets = new List<(MediaKind Kind, string Volume, List<ImportCandidate> Items)>();
        foreach (var candidate in candidates)
        {
            var volume = MediaKinds.VolumeKey(candidate.Path);
            var index = buckets.FindIndex(b => b.Kind == candidate.Kind
                                               && string.Equals(b.Volume, volume, StringComparison.OrdinalIgnoreCase));
            if (index < 0)
            {
                buckets.Add((candidate.Kind, volume, new List<ImportCandidate> { candidate }));
            }
            else
            {
                buckets[index].Items.Add(candidate);
            }
        }

        foreach (var bucket in buckets)
        {
            // 视频/音频/图片统一一文件一段（V3.26.2）：图片以前"一个段带本次全部图片"，
            // 一次调用里某张失败/跳过只能记在整段上，前端就无法说清是哪张。现在一图一段、
            // 调度时再把同卷的图片段合成一次 -InputListPath 调用（PickGroup），既保住批量
            // 启动开销，又让每个文件的结果、重试和状态各自独立。
            foreach (var candidate in bucket.Items)
            {
                batch.Segments.Add(new Segment
                {
                    Kind = bucket.Kind,
                    Inputs = new List<string> { candidate.Path }
                });
            }
        }
    }

    private static string DescribeRejectedKinds(ImportResult scan)
    {
        var video = scan.Rejected.Count(r => r.Reason == RejectReason.TypeMismatch && r.Kind == MediaKind.Video);
        var image = scan.Rejected.Count(r => r.Reason == RejectReason.TypeMismatch && r.Kind == MediaKind.Image);
        var audio = scan.Rejected.Count(r => r.Reason == RejectReason.TypeMismatch && r.Kind == MediaKind.Audio);
        var parts = new List<string>();
        if (video > 0) parts.Add($"{video} 个视频");
        if (image > 0) parts.Add($"{image} 个图片");
        if (audio > 0) parts.Add($"{audio} 个音频");
        var other = scan.Rejected.Count(r => r.Reason != RejectReason.TypeMismatch);
        if (other > 0) parts.Add($"{other} 个其它（不支持/重复/工具产物）");
        return parts.Count == 0 ? "0 个" : string.Join("、", parts);
    }

    private static string RejectTail(ImportResult scan)
    {
        if (scan.Rejected.Count == 0) return string.Empty;
        var unsupported = scan.Rejected.Count(r => r.Reason == RejectReason.Unsupported);
        var duplicate = scan.Rejected.Count(r => r.Reason == RejectReason.Duplicate);
        var toolOutput = scan.Rejected.Count(r => r.Reason == RejectReason.ToolOutput);
        var unstable = scan.Rejected.Count(r => r.Reason == RejectReason.Unstable);
        var parts = new List<string>();
        if (unsupported > 0) parts.Add($"不支持 {unsupported}");
        if (duplicate > 0) parts.Add($"重复 {duplicate}");
        if (toolOutput > 0) parts.Add($"工具产物 {toolOutput}");
        if (unstable > 0) parts.Add($"写入中 {unstable}");
        var rest = scan.Rejected.Count - unsupported - duplicate - toolOutput - unstable;
        if (rest > 0) parts.Add($"其它 {rest}");
        return $"\n已跳过：{string.Join("、", parts)}。";
    }

    private static string BuildNoCandidateMessage(ImportResult scan)
    {
        if (scan.Rejected.Count == 0) return "没有可入队的文件。";
        var lines = new List<string> { "没有可入队的文件。" };
        foreach (var group in scan.Rejected.GroupBy(r => r.Reason))
        {
            lines.Add($"- {ReasonLabel(group.Key)}：{group.Count()} 个（例：{Path.GetFileName(group.First().Path)}）");
        }
        return string.Join("\n", lines);
    }

    /// <summary>
    /// 拒绝理由的中文文案（V3.29.58 起 <c>internal</c>，自检直接断言"每个枚举值都有文案"）。
    /// 漏一个不会报错，只会在"没有可入队的文件"里露出英文枚举名——补 <c>OutputRootLocked</c> 就是这种情况。
    /// </summary>
    internal static string ReasonLabel(RejectReason reason) => reason switch
    {
        RejectReason.NotFound => "路径不存在或无法读取",
        RejectReason.Unsupported => "不支持的类型",
        RejectReason.ToolOutput => "本工具产物/sidecar",
        RejectReason.Duplicate => "已在队列中",
        RejectReason.Unstable => "文件仍在写入",
        RejectReason.InOutputRoot => "位于输出根内",
        RejectReason.OutputRootLocked => "不在批次锁定的输出根内",
        RejectReason.TypeMismatch => "类型与当前批次不符",
        RejectReason.MixedKinds => "混合类型",
        RejectReason.ModeMismatch => "与当前模式不符",
        _ => reason.ToString()
    };

    private HashSet<string> KnownPaths()
    {
        lock (_gate) return KnownPathsLocked();
    }

    private HashSet<string> KnownPathsLocked()
    {
        var set = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var batch = _snapshot.CurrentBatch;
        if (batch is null) return set;
        foreach (var segment in batch.Segments.Where(s => s.State.IsActive()))
        {
            foreach (var input in segment.Inputs) set.Add(input);
        }
        return set;
    }
}
