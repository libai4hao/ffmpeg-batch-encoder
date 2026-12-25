using System.IO.Pipes;
using System.Text;
using System.Text.Json;
using Fbe.Queue.Core;
using Terminal.Gui.App;
using Terminal.Gui.Drivers;
using Terminal.Gui.Drawing;
using Attribute = Terminal.Gui.Drawing.Attribute;
using Terminal.Gui.Input;
using Terminal.Gui.ViewBase;
using Terminal.Gui.Views;

namespace Fbe.Tui;

// Terminal.Gui 2.x 把静态 Application 标记为过时（推荐 IApplication 实例 API）。整套界面——
// 初始化、窗口循环、500ms 定时器、剪贴板、Shutdown——都挂在静态 API 上，迁移是一次独立改造，
// 不该混在引导式流程里做。这里显式记账：构建保持 0 警告，7 条同样的提示不会长期淹没真正的新警告。
#pragma warning disable CS0618

/// <summary>
/// TUI 队列前端（Terminal.Gui）。顶部常显类型锁，避免"为什么加不进去"。
/// 入队入口：按 a 输入/粘贴路径；把文件或文件夹拖到终端窗口，终端会粘贴路径，回车即入队。
/// </summary>
public static class QueueTui
{
    /// <summary>
    /// V3.29.18：命令行带来的"一次性危险开关"。它们不写默认设置，只作用于这次命令建的批次
    /// （`--overwrite` 覆盖有清单的产物、`--replace-untracked` 覆盖无清单产物）。
    /// </summary>
    public readonly record struct OneShotFlags(bool Overwrite, bool ReplaceUntracked);

    public static int Run(string stateDir, string repoRoot, string logDir, int? chunkSize = null,
        string? mode = null, string? output = null, string? outputMode = null, string? order = null,
        IReadOnlyList<string>? initialPaths = null, bool yes = false, string? audioFallback = null,
        OneShotFlags oneShot = default, string? manifestDir = null, GpuSamplerOptions? gpuSampler = null)
    {
        var instanceKey = Program.PipeNameFor(stateDir);
        Mutex mutex;
        bool createdNew;
        try
        {
            mutex = new Mutex(true, "Global\\" + instanceKey, out createdNew);
        }
        catch (UnauthorizedAccessException)
        {
            mutex = new Mutex(true, "Local\\" + instanceKey, out createdNew);
        }

        if (!createdNew)
        {
            Console.WriteLine("已有队列实例在运行；请用 `fbe-queue add <路径>` 入队。");
            mutex.Dispose();
            return 1;
        }

        var store = new QueueStore(stateDir);
        QueueService service;
        try
        {
            service = CreateService(store, repoRoot, logDir, manifestDir, gpuSampler);
        }
        catch (ArgumentException ex)
        {
            // --manifest-dir 不可用：起 TUI 之前就说清楚，别等派发才报错。
            Console.Error.WriteLine(ex.Message);
            mutex.Dispose();
            return 2;
        }
        using var serviceScope = service;
        // 模式/输出根/分块大小只影响之后新建的批次（设置在入队时锁定），改默认值不会动正在跑的批次。
        Program.ApplyOverrides(service, mode, output, chunkSize, outputMode, order, audioFallback);

        // V3.29.18：覆盖类开关是"这一次"的——先备着，交给这次命令建的第一个批次，建成后作废。
        // 不写默认设置：交互式 TUI 里要长期覆盖，按 F10 设冲突策略。
        var pendingOneShot = oneShot.Overwrite || oneShot.ReplaceUntracked;
        BatchSettings? TakeOneShot()
        {
            if (!pendingOneShot) return null;
            return Program.OneShotOverrides(service, oneShot.Overwrite, oneShot.ReplaceUntracked);
        }

        var messages = new List<string>();
        void PushMessage(string m)
        {
            lock (messages)
            {
                messages.Add($"[{DateTime.Now:HH:mm:ss}] {m}");
                while (messages.Count > 200) messages.RemoveAt(0);
            }
        }
        service.Message += PushMessage;

        using var pipeCts = new CancellationTokenSource();
        var pipeTask = Task.Run(() => PipeServerLoop(instanceKey, service, PushMessage, pipeCts.Token));

        // 关掉鼠标捕获（V3.25.16）：这套界面没有任何鼠标交互，开着只会让终端把拖选当成
        // TUI 事件，"选中→复制"就永远不生效。关掉之后 Windows Terminal / conhost 都能原生拖选；
        // 想整屏抄走也可以按 F11（复制当前视图）。
        Application.IsMouseDisabled = true;
        Application.Init();

        // V3.29.13：预检的取消源放在 try 外——try 块里声明的局部量在 finally 里不可见，
        // 而关闭序列必须能取消预检并等它收尾（否则 -Plan 的 pwsh 会变成孤儿）。
        CancellationTokenSource? preflightCts = null;
        Task? preflightTask = null;

        /// <summary>退窗口时用：取消预检并有界等它收尾（不让 pwsh 变成孤儿进程）。</summary>
        void CancelPreflightAndWait(TimeSpan timeout)
        {
            try { preflightCts?.Cancel(); } catch { /* 忽略 */ }
            if (preflightTask is not null)
            {
                try { preflightTask.Wait(timeout); } catch { /* 取消/异常都算收尾 */ }
            }
        }

        try
        {
            // 状态目录写进标题：多开/换 --state-dir 时能一眼看出在看哪个队列；版本号跟着标题走（V3.29.20）。
            var win = new Window { Title = $"FFmpeg Batch Queue {Program.AppVersion} — 状态 {stateDir}" };

            // 与列表行一一对应的段状态（颜色一重用）；列表为空时是空数组。
            SegmentState[] visibleStates = Array.Empty<SegmentState>();

            var status = new Label { X = 1, Y = 0, Width = Dim.Fill(1), Text = "" };
            var current = new Label { X = 1, Y = 1, Width = Dim.Fill(1), Text = "" };
            var bar = new ProgressBar { X = 1, Y = 2, Width = Dim.Fill(1), Height = 1, Fraction = 0f };
            var list = new ListView { X = 1, Y = 3, Width = Dim.Fill(1), Height = Dim.Fill(9), CanFocus = false };
            // FR-7 颜色一重：行前景色按状态给（图标与文字已在行文本里）。着色纯属增强——
            // NO_COLOR 置位、或终端本来就不吃 16 色时，图标 + 文字仍然把状态说清楚。
            var colorEnabled = ColorEnabled(Environment.GetEnvironmentVariable("NO_COLOR"));
            list.RowRender += (_, e) =>
            {
                if (!colorEnabled || e.Row < 0 || e.Row >= visibleStates.Length) return;
                e.RowAttribute = new Attribute(StateColor(visibleStates[e.Row]), Color.Black);
            };

            // 两行：批次配置 + 汇总（总耗时 / 成功·跳过·失败 / 总节省）。AnchorEnd(8) 让出两行且不压住 messageBox。
            var batchInfo = new Label { X = 1, Y = Pos.AnchorEnd(8), Width = Dim.Fill(1), Height = 2, Text = "" };
            var messageBox = new Label { X = 1, Y = Pos.AnchorEnd(6), Width = Dim.Fill(1), Height = 4, Text = "" };

            var inputLabel = new Label { X = 1, Y = Pos.AnchorEnd(2), Text = "路径：", Visible = false };
            var input = new TextField { X = 7, Y = Pos.AnchorEnd(2), Width = Dim.Fill(1), Visible = false };

            // 选择面板：覆盖在列表上的一块，不需要嵌套 Application.Run（嵌套跑窗口在 TUI 里最容易出问题）。
            // 模式 / 输出方式都用它——比原来 F6 盲循环好，用户看得见全部选项和自己正在选什么。
            var pickerLabel = new Label { X = 3, Y = 3, Width = Dim.Fill(4), Text = "", Visible = false };
            var pickerList = new ListView
            {
                X = 3, Y = 4, Width = Dim.Fill(4), Height = 10, Visible = false, CanFocus = true
            };

            // V3.29.50：已处理文件面板（Ctrl+R）。数据只来自队列快照：当前批次 + 最近 30 个历史批次里的终态段。
            // 用覆盖层而不是嵌套窗口：这套 TUI 里嵌套 Application.Run 已经踩过坑（见上面选择面板的注释）。
            var historyFrame = new FrameView
            {
                Title = "已处理文件",
                X = 1, Y = 3, Width = Dim.Fill(1), Height = Dim.Fill(6),
                Visible = false, CanFocus = true
            };
            var historyFilter = new TextField { X = 8, Y = 0, Width = Dim.Fill(1) };
            var historySummary = new Label { X = 1, Y = 1, Width = Dim.Fill(1), Text = "" };
            var historyList = new ListView { X = 1, Y = 2, Width = Dim.Fill(1), Height = Dim.Fill(2), CanFocus = true };
            var historyFoot = new Label
            {
                X = 1, Y = Pos.AnchorEnd(1), Width = Dim.Fill(1),
                Text = "输入即过滤（路径/批次号前缀）  ↑↓ 浏览  Enter 详情进消息区  Esc 关闭"
            };
            historyFrame.Add(new Label { X = 1, Y = 0, Text = "过滤：" }, historyFilter, historySummary, historyList, historyFoot);

            var historyEntries = new List<HistoryEntry>();

            void ReloadHistory()
            {
                var keyword = historyFilter.Text?.ToString();
                var entries = service.QueryHistory(new HistoryQuery
                {
                    Keyword = string.IsNullOrWhiteSpace(keyword) ? null : keyword.Trim(),
                    Limit = 500
                });
                historyEntries = entries.ToList();
                var width = win.Frame.Width > 0 ? win.Frame.Width - 4 : 100;
                var lines = historyEntries.Select(e => BuildHistoryLine(e, width)).ToList();
                historyList.Source = new ListWrapper<string>(
                    new System.Collections.ObjectModel.ObservableCollection<string>(lines));
                // 空列表不能选 -1：Terminal.Gui 2.6 的 ListView 只接受 null 或 [0, Count)。
                historyList.SelectedItem = HistorySelectionFor(lines.Count);
                var total = service.QueryHistory(new HistoryQuery { Limit = 0 }).Count;
                historySummary.Text =
                    $"命中 {lines.Count} 条 / 共 {total} 条（当前批次 + 最近 30 个历史批次，只含终态段）";
            }

            // 不在这里调 Refresh()：它捕获的局部量（hint / announcedFinishes…）在下面才声明，
            // 提前调用会 CS0165；面板的可见性与提示行由 500ms 的周期刷新接手，最多滞后半秒。
            void OpenHistory()
            {
                historyFrame.Visible = true;
                historyFilter.Text = "";
                ReloadHistory();
                historyFilter.SetFocus();
            }

            void CloseHistory()
            {
                historyFrame.Visible = false;
                historyFilter.Text = "";
                win.SetFocus();
            }

            void ToggleHistory()
            {
                if (historyFrame.Visible) CloseHistory(); else OpenHistory();
            }

            void ShowHistoryDetail()
            {
                var index = historyList.SelectedItem ?? -1;
                if (index < 0 || index >= historyEntries.Count) return;
                var entry = historyEntries[index];
                var output = string.IsNullOrWhiteSpace(entry.OutputPath) ? "（无产物路径）" : entry.OutputPath;
                PushMessage($"已处理 · {entry.Status} · {string.Join(" ; ", entry.Inputs)} → {output}");
            }

            // 过滤框输入即筛（TextField 拿到焦点，字符事件在这里落地）；Esc 关闭、↓ 进列表、Enter 看详情。
            historyFilter.TextChanged += (_, _) => { if (historyFrame.Visible) ReloadHistory(); };
            historyFilter.KeyDown += (_, key) =>
            {
                if (key.Equals(Key.Esc)) { CloseHistory(); key.Handled = true; return; }
                if (key.Equals(Key.Enter)) { ShowHistoryDetail(); key.Handled = true; return; }
                if (key.Equals(Key.CursorDown)) { historyList.SetFocus(); key.Handled = true; }
            };
            historyList.KeyDown += (_, key) =>
            {
                if (key.Equals(Key.Esc)) { CloseHistory(); key.Handled = true; return; }
                if (key.Equals(Key.Enter)) { ShowHistoryDetail(); key.Handled = true; }
            };

            var hint = new Label
            {
                X = 1,
                Y = Pos.AnchorEnd(1),
                Width = Dim.Fill(1),
                Text = "[Enter/F2] 添加  [F6] 模式  [F10] 设置  [F5] 开始  [F7] 暂停/继续  [F8] 取消当前  [F9] 取消整批  [F3] 重试  [F4] 清理  [Ctrl+R] 已处理  [Ctrl+L] 日志  [Ctrl+B] 复盘包  [Ctrl+Y] 复制视图  [F12] 退出"
            };

            win.Add(status, current, bar, list, batchInfo, messageBox, inputLabel, input, pickerLabel, pickerList,
                historyFrame, hint);

            var lastListSignature = "";
            // -y / --yes（FR-14）：预检无阻塞就自动开跑，不再等人按一下 Enter。一次性：用掉就置 false。
            var autoYes = yes;
            // 当前可见的段行（F11 复制用）：Refresh 时同步，保证"复制到的就是看到的"。
            string[] visibleLines = Array.Empty<string>();
            // V3.29.14：每个段只播报一次"完成/跳过/失败"（按 输入+完成时刻 认身）。
            // 队列连着跑时"最近完成"行会被下一个任务立刻顶掉，消息区这行才是能回看的记录。
            var announcedFinishes = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var announcedReady = false;

            /// <summary>段结束只播报一次：键 = 输入路径 + 完成时刻（重试后同一段完成会是新键）。</summary>
            void AnnounceFinishes(Batch? batchNow, Segment[] segmentsNow)
            {
                if (batchNow is null) return;
                if (!announcedReady)
                {
                    // 启动/重载时已有的终态段不重复播报，只记账。
                    foreach (var s in segmentsNow)
                    {
                        if (s.FinishedUtc is not null) announcedFinishes.Add(FinishKey(s));
                    }
                    announcedReady = true;
                    return;
                }
                foreach (var s in segmentsNow)
                {
                    if (s.FinishedUtc is null) continue;
                    if (s.State is SegmentState.Pending or SegmentState.Running) continue;
                    if (!announcedFinishes.Add(FinishKey(s))) continue;
                    PushMessage(BuildDoneMessage(s, batchNow, DateTime.UtcNow));
                }
            }

            void Refresh()
            {
                // 界面只读这份深拷快照：管道线程 Add、派发线程改段都不会让它抛"集合已修改"。
                var view = service.ViewSnapshot();
                var batch = view.CurrentBatch;
                var segments = batch is null ? Array.Empty<Segment>() : batch.Segments.ToArray();
                var locked = view.LockedMediaKind;
                var paused = view.IsPaused;
                AnnounceFinishes(batch, segments);

                var lockText = locked == MediaKind.None ? "锁：无（Idle）" : $"锁：{MediaKinds.KindLabel(locked)}";
                var stateText = batch is null
                    ? "队列为空"
                    : $"{batch.KindSummary()}批次 {StateLabel(batch.State, paused)}";
                var defaults = view.Defaults;
                var modeLabel = Modes.Find(defaults.Mode)?.Label ?? "未设置";
                var outputLabel = Program.OutputModeText(defaults);
                // V3.29.55（§4.6）：包版本偏差放在状态行末尾。次版本不同/没比对成都看得见；
                // 主版本不同这里也会显示——那种情况下派发本身已经被 EngineRunner 拒了。
                var pack = service.Runner.PackVersion;
                var packNote = pack switch
                {
                    null or { Level: PackVersionLevel.Ok } => "",
                    { Level: PackVersionLevel.Warn } => $"    ⚠ 引擎包 {pack.RepoVersion}（次版本不同）",
                    { Level: PackVersionLevel.Block } => $"    ⚠ 引擎包 {pack.RepoVersion} 主版本不同：不会派发",
                    _ => $"    ⚠ 引擎包版本未能比对（{pack.RepoVersion ?? "未读到"}）"
                };
                status.Text = $"状态：{stateText}    {lockText}    模式 {modeLabel}    输出 {outputLabel}    " +
                              $"段数 {segments.Length}    已暂停：{(paused ? "是" : "否")}{packNote}";

                var running = view.Running;
                if (running is null)
                {
                    // V3.29.14：空闲时不再只写"无运行任务"——把刚完成那个任务的状态、耗时、
                    // 压缩率和本批累计节省摆在同一行，一眼能看到上一个文件的处理结果。
                    current.Text = batch is null ? "当前：无运行任务" : BuildLastDoneLine(batch, DateTime.UtcNow);
                    bar.Fraction = 0f;
                }
                else
                {
                    var eta = running.EtaSeconds is null ? "" : $"  ETA {FormatEta(running.EtaSeconds.Value)}";
                    var speed = running.Speed is null ? "" : $"  {running.Speed.Value:0.0}x";
                    current.Text = $"当前：{running.DisplayName}  {running.Stage}  {running.Percent:0.0}%{speed}{eta}  {running.Encoder}";
                    bar.Fraction = (float)Math.Clamp(running.Percent / 100.0, 0, 1);
                }

                if (batch is not null)
                {
                    var now = DateTime.UtcNow;
                    var lines = new List<string>(segments.Length);
                    var states = new List<SegmentState>(segments.Length);
                    // FR-7 宽度降级：列表列宽跟着窗口走（≥100 全列 / 80 去 fps / 60 去编码器与 ETA / <60 单行）
                    var width = win.Frame.Width > 0 ? win.Frame.Width : 100;
                    foreach (var segment in segments)
                    {
                        lines.Add(BuildSegmentLine(segment, now, batch.Settings.StallTimeoutSeconds, width));
                        states.Add(segment.State);
                    }
                    visibleStates = states.ToArray();

                    var signature = string.Join("\n", lines);
                    if (signature != lastListSignature)
                    {
                        lastListSignature = signature;
                        var selected = list.SelectedItem;
                        list.Source = new ListWrapper<string>(new System.Collections.ObjectModel.ObservableCollection<string>(lines));
                        if (selected >= 0 && selected < lines.Count) list.SelectedItem = selected;
                    }

                    var s = batch.Settings;
                    var output = string.Equals(s.OutputMode, "source", StringComparison.OrdinalIgnoreCase)
                        ? "源目录（产物另起名）"
                        : (string.IsNullOrWhiteSpace(s.OutputRoot) ? "(未设置输出根)" : s.OutputRoot);
                    batchInfo.Text =
                        $"批次：{batch.KindSummary()} / {ProfileText(batch)} / 输出 {output} / 已追加 {batch.AppendedCount}\n" +
                        BuildSummaryLine(batch.Summarize(now)) + GpuSampleSuffix(batch.GpuSample);
                    visibleLines = lines.ToArray();
                }
                else
                {
                    if (lastListSignature.Length > 0)
                    {
                        lastListSignature = "";
                        list.Source = new ListWrapper<string>(new System.Collections.ObjectModel.ObservableCollection<string>());
                    }
                    visibleLines = Array.Empty<string>();
                    visibleStates = Array.Empty<SegmentState>();
                    batchInfo.Text = "批次：无（Enter/F2 添加文件或文件夹；F6 换模式；F10 设置页；可把文件拖到本窗口粘贴路径）";
                }

                string[] recent;
                lock (messages)
                {
                    recent = messages.TakeLast(4).ToArray();
                }
                messageBox.Text = string.Join("\n", recent);

                // FR-6：底部只列"此刻真能用的键"，不是一张永远不变的完整清单。
                var anyActive = batch is not null && batch.Segments.Any(s => s.State == SegmentState.Running);
                var canceling = batch is not null && batch.Segments.Any(s => s.State == SegmentState.Running && s.CancelRequestedUtc is not null);
                var hasFailed = batch is not null && batch.Segments.Any(s => s.State is SegmentState.Failed or SegmentState.Interrupted);
                hint.Text = historyFrame.Visible
                    ? "[过滤框] 输入关键字即筛选  ·  ↑↓/PgUp/PgDn 浏览  ·  Enter 详情  ·  Esc 关闭"
                    : BuildHintLine(batch is null, paused, canceling, hasFailed, anyActive);
            }

            // 同一行输入框两用：add = 入队路径；output = 设置输出根。靠 purpose 区分，避免再堆一套控件。
            var inputPurpose = "add";
            // 因为"还没选输出方式"被打回的路径：选完输出方式后自动接着入队，不用用户重敲一遍。
            var pendingAddText = "";
            // 混合输入待确认（FR-13 / R3'）：卡上 Enter 才真的建批，Esc 就什么都不建。
            var pendingMixedPaths = new List<string>();

            void ShowInput(string purpose)
            {
                inputPurpose = purpose;
                inputLabel.Text = purpose switch
                {
                    "output" => "输出目录：",
                    "logdir" => "日志目录：",
                    _ => "路径："
                };
                inputLabel.X = 1;
                input.X = purpose is "output" or "logdir" ? 13 : 7;
                inputLabel.Visible = true;
                input.Visible = true;
                input.Text = purpose switch
                {
                    "output" => (string.IsNullOrWhiteSpace(service.ViewSnapshot().Defaults.OutputRoot) ? "" : service.ViewSnapshot().Defaults.OutputRoot),
                    "logdir" => service.LogDirectory,
                    _ => ""
                };
                input.SetFocus();
            }

            void HideInput()
            {
                inputLabel.Visible = false;
                input.Visible = false;
                input.Text = "";
                inputPurpose = "add";
                win.SetFocus();
            }

            bool NeedsOutputDecision() => OutputSettings.NeedsDecision(service.ViewSnapshot().Defaults);

            // ---------------- 选择面板（模式 / 输出方式 / 帮助） ----------------
            var pickerPurpose = "";
            // 输出选择是从哪儿进来的："" = 正常（字母 o / 启动引导），
            // "preflight" = 预检卡按 O，"settings" = F10 设置页第一行。
            // 后两种都要在选完之后作废旧预检——否则 F5 会因为"报告还有效"直接开跑，
            // 而报告算的是旧输出根（新根不可写也拦不住）。设置页这一路以前恰恰漏了这次作废（V3.28.7）。
            var outputContext = "";
            // 取消整批的二次确认窗口：第一次按只发提示，3 秒内再按才真的取消
            var cancelBatchArmedUntil = DateTime.MinValue;
            // 取消当前 → 立即终止的升级窗口：第一次按是"文件边界停"，3 秒内再按才是强杀
            var killCurrentArmedUntil = DateTime.MinValue;

            // ---------------- 预检（V3.28.4） ----------------
            // F5 不再"按了就跑"：先对当前待处理段跑一次引擎 -Plan，把结论摆到卡上，Enter 才是开跑。
            // 三个字段都由后台线程写、UI 线程读，统一走 preflightLock。
            // 卡片本身复用上面的选择面板（pickerPurpose = "preflight"），不另造一套焦点与键处理。
            var preflightLock = new object();
            PreflightReport? preflightReport = null;
            var preflightFor = "";        // 报告对应的批次签名（批次 id + 待处理段 id 列表）
            var preflightError = "";
            var preflightRunning = false;
            var preflightShown = false;
            // V3.29.13：预检要能取消。以前只有"跑完"一条路，关窗口时既不取消也不等，
            // 后台 pwsh 还在读时长、TUI 已经退了（计划任务场景下就是孤儿进程）。
            var preflightCancelled = false;
            // 汇总页（FR-8）：每个批次只自动弹一次；重试后再跑完会再弹一次（重试时清空）。
            var summaryShownFor = "";

            static string SegmentKey(Batch batch)
            {
                var ids = batch.Segments
                    .Where(s => s.State is SegmentState.Pending)
                    .Select(s => s.Id)
                    .OrderBy(id => id, StringComparer.Ordinal);
                return batch.Id + "|" + string.Join(",", ids);
            }

            /// <summary>预检报告作废（改了输出或队列变了）：下次 F5 重跑，旧卡不能再被 Enter 用掉。</summary>
            void InvalidatePreflight()
            {
                lock (preflightLock)
                {
                    preflightReport = null;
                    preflightFor = "";
                    preflightShown = false;
                }
            }

            void ClosePicker()
            {
                pickerPurpose = "";
                pickerLabel.Visible = false;
                pickerList.Visible = false;
                win.SetFocus();
                Refresh();
            }

            void OpenPicker(string purpose, string title, string[] items, int selected)
            {
                pickerPurpose = purpose;
                pickerLabel.Text = $"{title}   ↑↓ 选择 · Enter 确认 · Esc 取消（也可直接按数字）";
                pickerList.Source = new ListWrapper<string>(
                    new System.Collections.ObjectModel.ObservableCollection<string>(items));
                pickerList.SelectedItem = Math.Clamp(selected, 0, Math.Max(0, items.Length - 1));
                pickerLabel.Visible = true;
                pickerList.Visible = true;
                pickerList.SetFocus();
                Refresh();
            }

            void OpenModePicker()
            {
                var items = Modes.All.Select((m, i) => $"{i + 1}. {m.MenuLine}").ToArray();
                var current = Modes.Find(service.ViewSnapshot().Defaults.Mode) is { } preset ? Modes.All.ToList().IndexOf(preset) : -1;
                OpenPicker("mode", "模式（干什么）：", items, current < 0 ? 0 : current);
            }

            void OpenOutputPicker()
            {
                var items = new[]
                {
                    "1. 输出到源目录（同目录、产物另起名；源文件只读，不覆盖也不替换）",
                    "2. 指定目录…（产物镜像到输出根）",
                    "3. 取消"
                };
                var selected = string.Equals(service.ViewSnapshot().Defaults.OutputMode, "source", StringComparison.OrdinalIgnoreCase) ? 0 : 1;
                OpenPicker("output", "输出方式（产物放哪）：", items, selected);
            }

            // ---------------- 设置页（V3.28.5，F10） ----------------
            // 只放"会被派发读到、又不能在中途改"的四类：输出位置、冲突策略、顺序策略、线程与超时。
            // 值都落在 Defaults（之后新建的批次），未开跑的当前批次由 UpdateDefaults 一并同步。
            static string ConflictText(string policy) =>
                string.Equals(policy, "overwrite", StringComparison.OrdinalIgnoreCase)
                    ? "覆盖已有产物（-Overwrite：只动本工具的产物，失败有备份回滚；源文件不动）"
                    : "跳过已有产物（默认，一个字节都不动）";

            // F10 里"温度保护"这一项的当前档位：0 关闭 / 1 只在文件之间 / 2 再加编码中挂起。
            static int ThermalPresetIndex(BatchSettings s) =>
                s.ThermalMaxC <= 0 ? 0 : (s.ThermalWatchdog ? 2 : 1);
            static string OrderText(string policy) =>
                string.Equals(policy, "as-added", StringComparison.OrdinalIgnoreCase)
                    // V3.29.13：原来写"按添加顺序"，但调度只按类型首次出现定组序，组内还会把同类型
                    // 同卷的段挑出来合并（PickGroup），不是严格逐文件 FIFO。文案别承诺做不到的事。
                    ? "按类型首次出现顺序（同类同卷可合并）"
                    : "视频优先（视频 → 音频 → 图片）";

            static string ThreadText(int threads) => threads switch
            {
                // V3.29.130：自动不再是"各自半核"，改为引擎按同一份预算函数推导（16 核 = 解码 4 / 滤镜 3）。
                < 0 => "自动（预算推导：16 核 = 解码 4 / 滤镜 3；编码池不在内）",
                0 => "交给 ffmpeg（全部核）",
                _ => $"固定 {threads}"
            };

            // V3.29.130：F10 里"预估采样"这一项的当前档位。0 关 / 1 快（单点）/ 2 准（三点，默认）。
            static int EstimatePresetIndex(BatchSettings s) =>
                s.VideoEstimateSampleSeconds <= 0 ? 0 : (s.VideoEstimateSamplePoints == 1 ? 1 : 2);
            static string EstimateText(BatchSettings s)
            {
                if (s.VideoEstimateSampleSeconds <= 0) { return "关（正式编码前不跑采样编码，ETA 由实时进度接管）"; }
                return s.VideoEstimateSamplePoints == 1
                    ? $"快（{s.VideoEstimateSampleSeconds} 秒 × 1 点，体积误差带 0.5–1.5 倍）"
                    : $"准（{s.VideoEstimateSampleSeconds} 秒 × {Math.Clamp(s.VideoEstimateSamplePoints, 1, 5)} 点，体积误差带 0.8–1.25 倍）";
            }

            static string OverlapText(BatchSettings s) =>
                s.VideoOverlapVerify
                    ? "开（仅 AMF + 完整校验 + 非末文件异步重叠；校验内存/CPU 叠加在编码上）"
                    : "关（默认：编码完成后再校验，资源占用较低）";

            static string TimeoutText(int seconds) => seconds switch
            {
                < 0 => "自动（按时长推导）",
                0 => "不限时",
                _ => seconds >= 60 ? $"{seconds / 60} 分钟" : $"{seconds} 秒"
            };

            static string CoverText(string policy) =>
                string.Equals(policy, "overwrite", StringComparison.OrdinalIgnoreCase)
                    ? "覆盖（源有封面也用抽帧封面替换）"
                    : "保留原有（默认：沿用源封面，超限才规范化）";

            static string RetryText(int retries) => retries switch
            {
                <= 0 => "关闭（编完不达标直接丢弃）",
                _ => $"{retries} 次（AMF QP +4 / x265 CRF +3）"
            };
            static string ThermalText(BatchSettings s) => s.ThermalMaxC <= 0
                ? "关闭（默认：不做温度保护）"
                : $"{s.ThermalMaxC}℃ 暂停 / 回落 {(s.ThermalResumeC > 0 ? s.ThermalResumeC : s.ThermalMaxC - 8)}℃" +
                  (s.ThermalWatchdog ? " · 编码中也挂起" : " · 仅文件之间") +
                  (s.ThermalRequireSensor ? " · 读不到温度就停" : "");

            // F10 里"GPU 利用率"这一项的当前档位（V3.29.100）：0 关闭 / 1 只观测 / 2 越线节流。
            static int GpuUtilPresetIndex(BatchSettings s) =>
                s.GpuUtilWatchdog ? 2 : (s.GpuUtilObserve ? 1 : 0);
            static string GpuUtilText(BatchSettings s)
            {
                static int Max(BatchSettings x) => x.GpuUtilMaxPercent > 0 ? x.GpuUtilMaxPercent : 90;
                static int Poll(BatchSettings x) => x.GpuUtilPollSeconds > 0 ? x.GpuUtilPollSeconds : 30;
                if (s.GpuUtilWatchdog)
                {
                    return $"节流 ≥{Max(s)}%（每 {Poll(s)} 秒采样，停 20 / 跑 40 秒）";
                }
                return s.GpuUtilObserve
                    ? $"只观测 ≥{Max(s)}%（每 {Poll(s)} 秒采样，不改编码节奏）"
                    : "关闭（默认：不做利用率限载）";
            }

            // F10 里"后续文件降档"这一项（V3.29.104）。数值留 0 时按引擎默认显示——队列不抄默认值，
            // 两边一旦改就会悄悄分叉（阈值与采样间隔也是这个口径）。
            static string DownshiftText(BatchSettings s)
            {
                static int After(BatchSettings x) => x.GpuUtilDownshiftAfterFiles > 0 ? x.GpuUtilDownshiftAfterFiles : 2;
                static int Qp(BatchSettings x) => x.GpuUtilDownshiftQpStep > 0 ? x.GpuUtilDownshiftQpStep : 4;
                static int Crf(BatchSettings x) => x.GpuUtilDownshiftCrfStep > 0 ? x.GpuUtilDownshiftCrfStep : 2;
                static int Steps(BatchSettings x) => x.GpuUtilDownshiftMaxSteps > 0 ? x.GpuUtilDownshiftMaxSteps : 2;
                return s.GpuUtilDownshift
                    ? $"开（连续 {After(s)} 个文件越线后 QP+{Qp(s)} / CRF+{Crf(s)}，最多 {Steps(s)} 档）"
                    : "关（默认：越线只影响当前文件）";
            }

            void OpenSettings()
            {
                var view = service.ViewSnapshot();
                var d = view.Defaults;
                var batch = view.CurrentBatch;
                var scope = batch is null
                    ? "之后新建的批次"
                    : batch.Segments.All(s => s.State == SegmentState.Pending)
                        ? "当前批次 + 之后的批次"
                        : "只影响之后的批次（当前批次已在跑或已有结果）";
                var items = new[]
                {
                    $"1. 输出位置：{Program.OutputModeText(d)}",
                    $"2. 冲突策略：{ConflictText(d.ConflictPolicy)}",
                    $"3. 顺序策略：{OrderText(d.OrderPolicy)}",
                    $"4. 分块大小：{d.ChunkSize}（1 = 每文件一个进程）",
                    $"5. 解码线程：{ThreadText(d.DecoderThreads)}",
                    $"6. 验证超时：{TimeoutText(d.VerifyTimeoutSeconds)}",
                    $"7. 封面策略：{CoverText(d.VideoCoverPolicy)}",
                    $"8. 低收益重试：{RetryText(d.VideoLowGainRetries)}",
                    $"9. 温度保护：{ThermalText(d)}",
                    $"10. GPU 利用率：{GpuUtilText(d)}",
                    $"11. 后续文件降档：{DownshiftText(d)}",
                    $"12. 预估采样：{EstimateText(d)}",
                    $"13. 重叠校验：{OverlapText(d)}",
                    $"14. 日志保存路径：{service.LogDirectory}",
                    "15. 关闭"
                };
                OpenPicker("settings", $"设置（{scope}）：", items, 0);
            }

            void ReopenSettings(string note)
            {
                PushMessage(note);
                OpenSettings();
            }

            void ApplyPicker()
            {
                var purpose = pickerPurpose;
                var index = pickerList.SelectedItem ?? -1;

                if (purpose == "help")
                {
                    ClosePicker();
                    return;
                }

                if (purpose == "preflight")
                {
                    PreflightReport? report;
                    lock (preflightLock) { report = preflightReport; }
                    var batch = service.ViewSnapshot().CurrentBatch;
                    ClosePicker();
                    if (batch is null || report is null)
                    {
                        PushMessage("预检结果已失效：按 F5 重新预检。");
                        Refresh();
                        return;
                    }
                    if (!report.Ok)
                    {
                        PushMessage($"预检有 {report.Blocking.Count} 项阻塞：先按 Esc 处理（上面的卡/消息行有原因），别开跑。");
                        Refresh();
                        return;
                    }
                    var pending = batch.CountOf(SegmentState.Pending);
                    service.Start();
                    PushMessage($"开始派发：{pending} 个待处理段（预检已确认）。");
                    Refresh();
                    return;
                }

                if (purpose == "summary")
                {
                    // Enter = 返回待命（底部提示里的 L / F3 / Ctrl+Y 走别的分支，不会到这儿）
                    ClosePicker();
                    ShowInput("add");
                    return;
                }

                if (purpose == "mixed-confirm")
                {
                    var paths = pendingMixedPaths.ToList();
                    pendingMixedPaths.Clear();
                    ClosePicker();
                    if (paths.Count == 0)
                    {
                        PushMessage("混合确认已失效：请重新添加。");
                        Refresh();
                        return;
                    }
                    // 确认之后重建一次（allowMixedKinds）：这次才真的建混合批次，然后照常进预检卡。
                    var confirmed = service.Add(paths, settings: TakeOneShot(), allowMixedKinds: true);
                if (confirmed.BatchCreated) pendingOneShot = false;
                    PushMessage(confirmed.Message);
                    if (confirmed.AcceptedCount > 0) StartIfReady();
                    else Refresh();
                    return;
                }

                if (purpose == "mode")
                {
                    if (index < 0 || index >= Modes.All.Count) { ClosePicker(); return; }
                    var preset = Modes.All[index];
                    // 换模式 = 换了一类产物。V3.28.6 起先查该类型记过的输出位置：
                    // 记过就直接沿用（不再每次换模式都逼着选一遍），没记过才问。
                    // 已存在批次的设置入队时已锁定，不会被这一步改掉（UpdateDefaults 会跳过空输出方式）。
                    service.UpdateDefaults(d => preset.ApplyForModeSwitch(d));
                    pendingAddText = "";
                    ClosePicker();
                    if (!NeedsOutputDecision())
                    {
                        var view = service.ViewSnapshot();
                        PushMessage($"模式 → {preset.Label}（{preset.Summary}）；输出沿用 {Program.OutputModeText(view.Defaults)}" +
                                    (view.CurrentBatch is null ? "" : "（当前批次设置已锁定，只影响之后新建的批次）"));
                        FinishOutputSetup();
                        return;
                    }
                    PushMessage($"模式 → {preset.Label}（{preset.Summary}）；这类还没定过输出位置，请选一次" +
                                (service.ViewSnapshot().CurrentBatch is null ? "" : "（当前批次设置已锁定，只影响之后新建的批次）"));
                    OpenOutputPicker();
                    return;
                }

                if (purpose == "output")
                {
                    if (index == 0)
                    {
                        service.UpdateDefaults(d => OutputSettings.UseSource(d));
                        PushMessage("输出方式 → 输出到源目录（产物另起名，源文件只读）");
                        ClosePicker();
                        FinishOutputSetup();
                        return;
                    }
                    if (index == 1)
                    {
                        ClosePicker();
                        PushMessage("输出方式 → 指定目录：填输出根，回车确认；Esc 取消。");
                        ShowInput("output");
                        return;
                    }
                    ClosePicker();
                    outputContext = "";
                    PushMessage("输出方式仍未选：添加文件或按 F5 前会再问一次。");
                    return;
                }

                if (purpose == "settings")
                {
                    switch (index)
                    {
                        case 0:
                            ClosePicker();
                            // 记下来源：选完之后要作废旧预检（P1-1），否则 F5 会拿旧输出根的报告直接开跑
                            outputContext = "settings";
                            OpenOutputPicker();
                            return;
                        case 1:
                            OpenPicker("set-conflict", "已有同名产物怎么办：", new[]
                            {
                                "1. 跳过（默认：复用已有产物，一个字节都不动）",
                                "2. 覆盖（-Overwrite：重压，失败有备份回滚）"
                            }, string.Equals(service.ViewSnapshot().Defaults.ConflictPolicy, "overwrite", StringComparison.OrdinalIgnoreCase) ? 1 : 0);
                            return;
                        case 2:
                            OpenPicker("set-order", "先跑哪一类：", new[]
                            {
                                "1. 视频优先（视频 → 音频 → 图片）",
                                "2. 按添加顺序"
                            }, string.Equals(service.ViewSnapshot().Defaults.OrderPolicy, "as-added", StringComparison.OrdinalIgnoreCase) ? 1 : 0);
                            return;
                        case 3:
                            OpenPicker("set-chunk", "一次派发最多合并几个文件：", new[]
                            {
                                "1. 1（每文件一个进程，取消/重试粒度最细）",
                                "2. 2",
                                "3. 4",
                                "4. 8"
                            }, 0);
                            return;
                        case 4:
                            OpenPicker("set-threads", "解码线程（自动 = 引擎按预算推导，解码 + 滤镜 ≤ 核数 - pools - 1）：", new[]
                            {
                                "1. 自动（预算推导：16 核 = 解码 4 / 滤镜 3）",
                                "2. 交给 ffmpeg（全部核，满载更烫）",
                                "3. 固定 4",
                                "4. 固定 8"
                            }, 0);
                            return;
                        case 5:
                            OpenPicker("set-timeout", "全解码验证超时：", new[]
                            {
                                "1. 自动（按时长推导）",
                                "2. 不限时",
                                "3. 10 分钟",
                                "4. 30 分钟"
                            }, 0);
                            return;
                        case 6:
                            OpenPicker("set-cover", "源视频自带封面时怎么办：", new[]
                            {
                                "1. 保留原有（默认：沿用源封面，超限才规范化）",
                                "2. 覆盖（源有封面也用抽帧封面替换）"
                            }, string.Equals(service.ViewSnapshot().Defaults.VideoCoverPolicy, "overwrite", StringComparison.OrdinalIgnoreCase) ? 1 : 0);
                            return;
                        case 7:
                            // V3.29.130（复核 P3-3）：引擎 -LowGainRetries 是 ValidateRange(0,3)，README 与队列说明也写 0~3，
                            // 这里此前只给到 2 次，配置成 3 的用户在 F10 里看不到、也选不到第 4 项。
                            OpenPicker("set-retry", "收益不足时自动更激进重试几次：", new[]
                            {
                                "1. 0 次（关闭：编完不达标直接丢弃）",
                                "2. 1 次",
                                "3. 2 次（默认：AMF QP +4 / x265 CRF +3）",
                                "4. 3 次"
                            }, Math.Clamp(service.ViewSnapshot().Defaults.VideoLowGainRetries, 0, 3));
                            return;
                        case 8:
                            OpenPicker("set-thermal", "温度保护（长批次过热时暂停，而不是硬跑到底）：", new[]
                            {
                                "1. 关闭（默认：不做温度保护）",
                                "2. 85℃ 仅在文件之间暂停（读不到温度就停）",
                                "3. 85℃ + 编码中挂起（挂起超过 600 秒才终止本文件）"
                            }, ThermalPresetIndex(service.ViewSnapshot().Defaults));
                            return;
                        case 9:
                            OpenPicker("set-gpuutil", "GPU 利用率限载（编码引擎被占满时让路，与温度保护互补）：", new[]
                            {
                                "1. 关闭（默认：不做利用率限载）",
                                "2. 只观测（≥90%，每 30 秒采样，只记账不改节奏）",
                                "3. 越线节流（≥90%，挂起 ffmpeg 停 20 秒再跑 40 秒）"
                            }, GpuUtilPresetIndex(service.ViewSnapshot().Defaults));
                            return;
                        case 10:
                            OpenPicker("set-downshift", "后续文件降档（越线后让后面的文件按更省参数编码，改产物画质）：", new[]
                            {
                                "1. 关（默认：越线只影响当前文件）",
                                "2. 开（连续 2 个文件越线后 QP+4 / CRF+2，最多 2 档）"
                            }, service.ViewSnapshot().Defaults.GpuUtilDownshift ? 1 : 0);
                            return;
                        case 11:
                            OpenPicker("set-estimate", "编码前预估采样（只影响 ETA 与输出体积预估，不改编码质量参数）：", new[]
                            {
                                "1. 关（0 秒：正式编码前不跑采样编码，ETA 由实时进度接管）",
                                "2. 快（8 秒 × 1 点，体积误差带 0.5–1.5 倍）",
                                "3. 准（默认：8 秒 × 3 点，体积误差带 0.8–1.25 倍）"
                            }, EstimatePresetIndex(service.ViewSnapshot().Defaults));
                            return;
                        case 12:
                            OpenPicker("set-overlap", "重叠校验（编码与完整解码校验并行：省时间，但校验解码内存/CPU 叠加在编码上）：", new[]
                            {
                                "1. 关（默认：编码完成后再校验，资源占用较低）",
                                "2. 开（仅 AMF + 完整解码校验且非末文件生效；x265/无校验/末文件仍同步）"
                            }, service.ViewSnapshot().Defaults.VideoOverlapVerify ? 1 : 0);
                            return;
                        case 13:
                            ClosePicker();
                            PushMessage("日志保存路径：填目录后回车确认，Esc 取消。改完会记住，下次启动沿用。");
                            ShowInput("logdir");
                            return;
                        default:
                            ClosePicker();
                            return;
                    }
                }

                if (purpose == "set-conflict")
                {
                    if (index is 0 or 1)
                    {
                        var policy = index == 1 ? "overwrite" : "skip";
                        service.UpdateDefaults(d => d.ConflictPolicy = policy);
                        ReopenSettings($"冲突策略 → {ConflictText(policy)}");
                        return;
                    }
                    ClosePicker();
                    return;
                }

                if (purpose == "set-order")
                {
                    if (index is 0 or 1)
                    {
                        var policy = index == 1 ? "as-added" : "video-first";
                        service.UpdateDefaults(d => d.OrderPolicy = policy);
                        ReopenSettings($"顺序策略 → {OrderText(policy)}");
                        return;
                    }
                    ClosePicker();
                    return;
                }

                if (purpose == "set-chunk")
                {
                    var chunk = index switch { 0 => 1, 1 => 2, 2 => 4, 3 => 8, _ => 0 };
                    if (chunk > 0)
                    {
                        service.UpdateDefaults(d => d.ChunkSize = chunk);
                        ReopenSettings($"分块大小 → {chunk}");
                        return;
                    }
                    ClosePicker();
                    return;
                }

                if (purpose == "set-thermal")
                {
                    // 0 = 关闭；1 = 只在文件之间；2 = 再加编码中挂起。回差留给引擎按 MaxC-8 自动算，
                    // 读不到温度一律判失败（无人值守时"看起来有温控"比没有更危险）。
                    if (index is 0 or 1 or 2)
                    {
                        service.UpdateDefaults(d =>
                        {
                            d.ThermalMaxC = index == 0 ? 0 : 85;
                            d.ThermalResumeC = 0;
                            d.ThermalRequireSensor = index != 0;
                            d.ThermalWatchdog = index == 2;
                        });
                        ReopenSettings($"温度保护 → {ThermalText(service.ViewSnapshot().Defaults)}");
                        return;
                    }
                    ClosePicker();
                    return;
                }

                if (purpose == "set-gpuutil")
                {
                    // 0 = 关闭；1 = 只观测；2 = 越线节流。阈值与采样间隔都留 0，交给引擎默认
                    // （90% / 30 秒）——队列再抄一份默认值，两边一旦改就会悄悄分叉。
                    if (index is 0 or 1 or 2)
                    {
                        service.UpdateDefaults(d =>
                        {
                            d.GpuUtilObserve = index == 1;
                            d.GpuUtilWatchdog = index == 2;
                            d.GpuUtilMaxPercent = 0;
                            d.GpuUtilPollSeconds = 0;
                        });
                        ReopenSettings($"GPU 利用率 → {GpuUtilText(service.ViewSnapshot().Defaults)}");
                        return;
                    }
                    ClosePicker();
                    return;
                }

                if (purpose == "set-downshift")
                {
                    // 0 = 关；1 = 开（数值全留 0，走引擎默认 2 / +4 / +2 / 最多 2 档）。
                    // 降档没有占用数据就没有依据，所以开它的时候顺手把利用率置成"只观测"——
                    // EngineRunner 也会补这个开关，但界面先把话说清楚，别让人以为设了没生效。
                    if (index is 0 or 1)
                    {
                        var forcedObserve = false;
                        service.UpdateDefaults(d =>
                        {
                            d.GpuUtilDownshift = index == 1;
                            d.GpuUtilDownshiftAfterFiles = 0;
                            d.GpuUtilDownshiftQpStep = 0;
                            d.GpuUtilDownshiftCrfStep = 0;
                            d.GpuUtilDownshiftMaxSteps = 0;
                            if (index == 1 && !d.GpuUtilObserve && !d.GpuUtilWatchdog)
                            {
                                d.GpuUtilObserve = true;
                                forcedObserve = true;
                            }
                        });
                        ReopenSettings($"后续文件降档 → {DownshiftText(service.ViewSnapshot().Defaults)}" +
                                       (forcedObserve ? "（利用率同时置为只观测：降档要看占用才知道该不该降）" : ""));
                        return;
                    }
                    ClosePicker();
                    return;
                }

                if (purpose == "set-estimate")
                {
                    // 0 = 关（0 秒）；1 = 快（8 秒 × 1 点）；2 = 准（8 秒 × 3 点，引擎默认）。
                    // 秒数固定 8，只有关的时候才写 0——引擎默认就是 8，不另设别的数字。
                    if (index is 0 or 1 or 2)
                    {
                        service.UpdateDefaults(d =>
                        {
                            d.VideoEstimateSampleSeconds = index == 0 ? 0 : 8;
                            d.VideoEstimateSamplePoints = index == 1 ? 1 : 3;
                        });
                        ReopenSettings($"预估采样 → {EstimateText(service.ViewSnapshot().Defaults)}");
                        return;
                    }
                    ClosePicker();
                    return;
                }

                if (purpose == "set-overlap")
                {
                    if (index is 0 or 1)
                    {
                        service.UpdateDefaults(d => d.VideoOverlapVerify = index == 1);
                        ReopenSettings($"重叠校验 → {OverlapText(service.ViewSnapshot().Defaults)}");
                        return;
                    }
                    ClosePicker();
                    return;
                }

                if (purpose == "set-threads")
                {
                    var threads = index switch { 0 => -1, 1 => 0, 2 => 4, 3 => 8, _ => int.MinValue };
                    if (threads != int.MinValue)
                    {
                        service.UpdateDefaults(d =>
                        {
                            d.DecoderThreads = threads;
                            d.FilterThreads = threads;
                        });
                        ReopenSettings($"解码/滤镜线程 → {ThreadText(threads)}");
                        return;
                    }
                    ClosePicker();
                    return;
                }

                if (purpose == "set-timeout")
                {
                    var seconds = index switch { 0 => -1, 1 => 0, 2 => 600, 3 => 1800, _ => int.MinValue };
                    if (seconds != int.MinValue)
                    {
                        service.UpdateDefaults(d => d.VerifyTimeoutSeconds = seconds);
                        ReopenSettings($"验证超时 → {TimeoutText(seconds)}");
                        return;
                    }
                    ClosePicker();
                    return;
                }

                if (purpose == "set-cover")
                {
                    if (index is 0 or 1)
                    {
                        var policy = index == 1 ? "overwrite" : "keep";
                        service.UpdateDefaults(d => d.VideoCoverPolicy = policy);
                        ReopenSettings($"封面策略 → {CoverText(policy)}");
                        return;
                    }
                    ClosePicker();
                    return;
                }

                if (purpose == "set-retry")
                {
                    if (index is >= 0 and <= 3)
                    {
                        // 选项顺序就是次数本身（0 / 1 / 2 / 3），省掉一张对照表。
                        service.UpdateDefaults(d => d.VideoLowGainRetries = index);
                        ReopenSettings($"低收益重试 → {RetryText(index)}");
                        return;
                    }
                    ClosePicker();
                    return;
                }
            }

            bool HandlePickerKey(Key key)
            {
                if (!pickerList.Visible) return false;
                // 预检卡上的 O：就地换输出位置（DESIGN-UX §4.2 "卡内 O 改输出"，不是功能键改含义）
                if (pickerPurpose == "preflight" && (key.AsRune.Value is 'o' or 'O'))
                {
                    ClosePicker();
                    PushMessage("改输出位置：选「输出到源目录」或「指定目录」，选完自动重新预检。");
                    outputContext = "preflight";
                    OpenOutputPicker();
                    return true;
                }
                // Ctrl+L 是主快捷键：中文输入法会吞掉单字母 L，控制键不会。
                if (IsLogDirectoryShortcut(key))
                {
                    OpenLogDirectory();
                    return true;
                }
                if (pickerPurpose == "summary" && (key.AsRune.Value is 'l' or 'L'))
                {
                    OpenLogDirectory();
                    return true;
                }
                if (key.Equals(Key.Esc))
                {
                    if (pickerPurpose == "output") outputContext = "";
                    // 混合确认卡按 Esc = 不建：什么都不落盘，文件留在原处
                    if (pickerPurpose == "mixed-confirm")
                    {
                        pendingMixedPaths.Clear();
                        PushMessage("没有建混合批次：这些文件没有入队。");
                    }
                    ClosePicker();
                    return true;
                }
                if (key.Equals(Key.Enter) || key.AsRune.Value is '\r' or '\n') { ApplyPicker(); return true; }
                var digit = key.AsRune.Value;
                // 预检卡与混合确认卡都是"读的东西"，不是选项表：数字键不该把它当成"第 N 项"确认掉
                if (pickerPurpose is not ("preflight" or "mixed-confirm") && digit is >= '1' and <= '9')
                {
                    var index = digit - '1';
                    if (pickerList.Source is { } source && index < source.Count)
                    {
                        pickerList.SelectedItem = index;
                        ApplyPicker();
                    }
                    return true;
                }
                return false;
            }

            pickerList.KeyDown += (_, key) =>
            {
                // 必须标 Handled：否则同一个 Enter 会继续冒泡到窗口，确认模式后顺手把路径输入行打开
                if (HandlePickerKey(key)) key.Handled = true;
            };

            /// <summary>卡片正文：先给结论，再给计数/估时，最后警告与阻塞。</summary>
            string[] BuildPreflightLines(PreflightReport report, BatchSettings settings)
            {
                var preset = Modes.Find(settings.Mode);
                var modeText = preset is null ? settings.Mode : $"{preset.Label}{(preset.Temporary ? "（参数临时）" : "")}";
                var outputText = string.Equals(settings.OutputMode, "source", StringComparison.OrdinalIgnoreCase)
                    ? "源目录（产物另起名）"
                    : (string.IsNullOrWhiteSpace(settings.OutputRoot) ? "(未设置输出根)" : settings.OutputRoot);

                var lines = new List<string>
                {
                    $"模式 {modeText} · 输出 {outputText}",
                    $"文件：视频 {report.VideoCount} · 图片 {report.ImageCount} · 音频 {report.AudioCount}" +
                    $"（图片/音频只报数量，不预检）· 收下 {report.Files.Count} / 拒收 {report.Rejected.Count}",
                    $"编码：GPU {report.GpuCount} · CPU {report.CpuCount} · 跳过 {report.SkipCount}" +
                    (report.UnknownEncoderCount > 0 ? $" · 未知 {report.UnknownEncoderCount}" : ""),
                    $"源体积 {FormatBytes(report.SourceBytes)} · 预计耗时 约 {FormatEta(report.EstimatedSeconds)}" +
                    (string.IsNullOrWhiteSpace(report.EstimateBasis) ? "" : $"（{report.EstimateBasis}）")
                };

                foreach (var warning in report.Warnings.Take(3)) lines.Add($"警告 · {warning}");
                if (report.Warnings.Count > 3) lines.Add($"警告 · 另有 {report.Warnings.Count - 3} 条，Esc 关闭后看消息行");
                // 计划不可用只影响统计与估时，不拦开始（V3.29.13，PRD R10）。
                foreach (var item in report.PlanUnavailable.Take(2)) lines.Add($"计划不可用 · {item}");
                if (report.PlanUnavailable.Count > 2) lines.Add($"计划不可用 · 另有 {report.PlanUnavailable.Count - 2} 条");
                foreach (var block in report.Blocking.Take(3)) lines.Add($"阻塞 · {block}");
                if (report.Blocking.Count > 3) lines.Add($"阻塞 · 另有 {report.Blocking.Count - 3} 条");

                lines.Add("");
                if (!report.Ok)
                {
                    lines.Add("有阻塞项：Enter 不会开跑，先按 Esc 处理；只是输出位置不对可以按 O 改");
                }
                else if (!report.PlanComplete)
                {
                    lines.Add("计划不可用：不影响开跑，编码器分流与耗时会按请求参数走，上面的统计/估时不可信");
                    lines.Add("Enter 照常开跑 · O 改输出 · Esc 返回（想重跑预检就按 F5）");
                }
                else
                {
                    lines.Add("Enter 开跑 · O 改输出 · Esc 返回（改了别的设置重新按 F5 预检）");
                }
                return lines.ToArray();
            }

            /// <summary>混合确认卡（FR-13 / R3'）：先看清单，再决定建不建。这一支什么都没落盘。</summary>
            void OpenMixedConfirmCard(AddOutcome outcome)
            {
                var lines = new[]
                {
                    $"这批文件混了不止一类：{outcome.MixedSummary}",
                    "建成一个混合批次：各走各的引擎，一批跑完；输出位置只有一个根。",
                    "不建：文件不入队，什么都不会变（可以按类型分别添加）。",
                    "",
                    "Enter 建成混合批次 · Esc 不建",
                    "以后想省这一步：F6 选「混合 · 视频+图片+音频」模式，或命令行 --mode mixed"
                };
                OpenPicker("mixed-confirm", "混合输入（Enter 建成 · Esc 不建）", lines, 0);
                pickerLabel.Text = "混合输入   Enter 建成混合批次 · Esc 不建（文件不入队）";
            }

            /// <summary>汇总页（FR-8）：全部终态后自动出现；数字全部来自 Batch.Summarize。</summary>
            void OpenSummaryPage(Batch batch)
            {
                OpenPicker("summary", "批次汇总（Enter 返回待命）", BuildSummaryPage(batch, DateTime.UtcNow), 0);
                pickerLabel.Text = "批次汇总   Enter 返回待命 · F3 重试失败 · Ctrl+L 日志目录 · Ctrl+Y 复制本页";
            }

            /// <summary>批次全部终态且没被别的面板占着时，自动把汇总页摆出来（每批一次）。</summary>
            void PumpSummary()
            {
                if (pickerList.Visible || input.Visible) return;
                var batch = service.ViewSnapshot().CurrentBatch;
                if (batch is null || batch.Segments.Count == 0) return;
                if (batch.Segments.Any(s => s.State.IsActive())) return;
                if (summaryShownFor == batch.Id) return;
                summaryShownFor = batch.Id;
                OpenSummaryPage(batch);
            }

            /// <summary>Ctrl+B（V3.29.127 Phase 3）：按当前/最新批次生成 RunReport 并导出 Review Bundle。</summary>
            /// <remarks>V3.29.129：生成报告 + 打包 zip 放到线程池，不阻塞 TUI 输入线程；完成后把结果写进消息区。</remarks>
            Task? exportBundleTask = null;
            void ExportReviewBundle()
            {
                if (exportBundleTask is { IsCompleted: false })
                {
                    PushMessage("复盘包还在生成中，请稍候…");
                    return;
                }
                PushMessage("正在生成复盘报告并导出复盘包…");
                exportBundleTask = Task.Run(() =>
                {
                    try
                    {
                        var result = service.ExportReviewBundle();
                        PushMessage(result.Ok
                            ? $"复盘包已导出：{result.ZipPath}（{result.EntryCount} 个文件）"
                            : $"导出复盘包失败：{result.Error}");
                    }
                    catch (Exception ex)
                    {
                        PushMessage($"导出复盘包失败：{ex.Message}");
                    }
                });
            }

            /// <summary>Ctrl+L（汇总页也可按 L）：打开本批的引擎日志目录（jobId 那层），没有就退到 jobs/ 根。</summary>
            void OpenLogDirectory()
            {
                try
                {
                    var jobId = service.ViewSnapshot().CurrentBatch?.Segments.Select(s => s.JobId).FirstOrDefault(id => !string.IsNullOrWhiteSpace(id));
                    // V3.29.12：F10 改过日志目录后，新旧两处都可能有这个 job 的日志——先找 job 目录实际在哪，
                    // 都没有再退到当前目录的 jobs 根。
                    var currentLogDir = service.LogDirectory;
                    string? dir = null;
                    if (!string.IsNullOrWhiteSpace(jobId))
                    {
                        foreach (var root in new[] { currentLogDir, logDir })
                        {
                            var candidate = Path.Combine(root, "jobs", jobId!);
                            if (Directory.Exists(candidate)) { dir = candidate; break; }
                        }
                    }
                    dir ??= Path.Combine(currentLogDir, "jobs");
                    Directory.CreateDirectory(dir);
                    System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo("explorer.exe", $"\"{dir}\"")
                    {
                        UseShellExecute = true
                    });
                    PushMessage($"已打开日志目录：{dir}");
                }
                catch (Exception ex)
                {
                    PushMessage($"打不开日志目录：{ex.Message}");
                }
            }

            void OpenPreflightCard(PreflightReport report, BatchSettings settings)
            {
                OpenPicker("preflight", "预检结果（Enter 开跑 · Esc 返回）", BuildPreflightLines(report, settings), 0);
                // 计划不可用（引擎 -Plan 起不来/超时）不拦开始，但卡头要直说"统计与估时不可信"，
                // 免得用户把 0 个 GPU/CPU 当成"这批全是跳过"。
                pickerLabel.Text = report.Ok
                    ? (report.PlanComplete
                        ? "预检结果   Enter 开跑 · Esc 返回"
                        : "预检结果   计划不可用（不拦开始）· Enter 照常开跑 · Esc 返回")
                    : "预检结果   Enter 不开跑（有阻塞）· Esc 返回";
            }

            /// <summary>
            /// 把预检结论交给队列写回：UI 只提交 路径 → 编码器 的映射，
            /// 真正的写入在 <see cref="QueueService.ApplyPlan"/> 的锁内做（以前是 UI 线程直接改段）。
            /// </summary>
            void ApplyPlanToSegments(PreflightReport report)
            {
                var map = new Dictionary<string, string?>(StringComparer.OrdinalIgnoreCase);
                foreach (var file in report.Files) map[file.Path] = file.PlannedEncoder;
                service.ApplyPlan(map);
            }

            bool PreflightReady(Batch batch)
            {
                lock (preflightLock)
                {
                    return !preflightRunning && preflightReport is { Ok: true } && preflightFor == SegmentKey(batch);
                }
            }

            bool IsPreflightRunning()
            {
                lock (preflightLock) return preflightRunning;
            }

            /// <summary>
            /// 取消正在跑的预检（V3.29.13）。只置取消位：真正的收尾（杀引擎进程树、丢临时目录、
            /// 写回状态）在预检线程的 finally 里做，UI 线程不碰进程。
            /// </summary>
            void CancelPreflight()
            {
                CancellationTokenSource? cts;
                lock (preflightLock) { cts = preflightCts; }
                if (cts is null) return;
                try { cts.Cancel(); } catch { /* 已经释放 */ }
                PushMessage("正在取消预检：会终止引擎 -Plan 进程，稍等一两秒。");
                Refresh();
            }

            void BeginPreflight(Batch batch)
            {
                lock (preflightLock)
                {
                    if (preflightRunning)
                    {
                        PushMessage("预检还在跑（引擎 -Plan 要读一遍时长/像素格式），Esc 可取消。");
                        return;
                    }
                    preflightRunning = true;
                    preflightError = "";
                    preflightReport = null;
                    preflightFor = "";
                    preflightCancelled = false;
                    preflightCts?.Dispose();
                    preflightCts = new CancellationTokenSource();
                }

                var token = preflightCts!.Token;
                var inputs = batch.Segments
                    .Where(s => s.State is SegmentState.Pending)
                    .SelectMany(s => s.Inputs)
                    .Distinct(StringComparer.OrdinalIgnoreCase)
                    .ToArray();
                var settings = batch.Settings;
                var style = string.IsNullOrWhiteSpace(settings.Mode) ? "video" : settings.Mode;

                PushMessage($"预检中：{inputs.Length} 个文件（跑一次引擎 -Plan，通常几秒；Esc 取消）。");
                Refresh();

                preflightTask = Task.Run(() =>
                {
                    PreflightReport? report = null;
                    var error = "";
                    var cancelled = false;
                    try
                    {
                        var preflight = new PreflightService(store, repoRoot, service.LogDirectory)
                        {
                            PackVersion = PackVersion.Compare(repoRoot, Program.AppVersion)
                        };
                        report = preflight.Run(inputs, new PreflightOptions
                        {
                            Settings = settings,
                            StyleId = style,
                            StableSeconds = 0
                        }, token);
                    }
                    catch (OperationCanceledException) { cancelled = true; }
                    catch (Exception ex) { error = ex.Message; }

                    // 后台线程只写字段；开卡片、刷界面都在 UI 线程的定时器里做（PumpPreflight）
                    lock (preflightLock)
                    {
                        preflightRunning = false;
                        preflightError = error;
                        preflightReport = report;
                        preflightCancelled = cancelled;
                        preflightFor = report is null ? "" : SegmentKey(batch);
                        preflightShown = false;
                    }
                });
            }

            /// <summary>UI 线程上的收口：预检跑完 → 写段 → 弹卡。每 500ms 被定时器叫一次。</summary>
            void PumpPreflight()
            {
                PreflightReport? ready = null;
                BatchSettings? readySettings = null;
                var error = "";

                lock (preflightLock)
                {
                    if (preflightRunning || preflightShown) return;
                    if (preflightReport is null)
                    {
                        if (preflightError.Length == 0) return;
                        error = preflightError;
                        preflightError = "";
                    }
                    else
                    {
                        var batch = service.ViewSnapshot().CurrentBatch;
                        // 队列在这期间变了（又追加了文件）：结果作废，等下次 F5 重跑
                        if (batch is null || preflightFor != SegmentKey(batch)) return;
                        ready = preflightReport;
                        readySettings = batch.Settings;
                        preflightShown = true;
                    }
                }

                if (ready is null)
                {
                    PushMessage(preflightCancelled
                        ? "预检已取消：队列没动，改完设置再按 F5。"
                        : $"预检没跑成：{error}");
                    Refresh();
                    return;
                }

                ApplyPlanToSegments(ready);

                // -y：报告干净就直接开跑（等价于用户在卡上按了 Enter）。有阻塞时照样只弹卡——
                // 自动确认不是"替用户跳过检查"，只省掉那一次按键。
                if (autoYes && ready.Ok)
                {
                    autoYes = false;
                    service.Start();
                    PushMessage($"预检通过（{ready.Files.Count} 个文件结论，阻塞 0）：-y 已确认开跑。");
                    Refresh();
                    return;
                }

                PushMessage("预检完成：Enter 开跑，Esc 先改设置。");
                OpenPreflightCard(ready, readySettings!);
            }

            /// <summary>开始前拦住"没输出根"：引擎会在派发那一刻抛错，那时用户只看到失败段。</summary>
            void StartIfReady()
            {
                if (pickerList.Visible) return;   // 面板的键处理会再调进来，别重复弹

                var batch = service.ViewSnapshot().CurrentBatch;
                var pending = batch?.CountOf(SegmentState.Pending) ?? 0;
                var running = batch?.CountOf(SegmentState.Running) ?? 0;

                // 任何一次 F5 都要有回音：空队列时以前是"什么都没发生"
                if (batch is null || (pending == 0 && running == 0))
                {
                    PushMessage(batch is null
                        ? "队列是空的：先按 Enter/F2 添加文件或文件夹（把文件拖进本窗口也行），再按 F5。"
                        : "当前批次没有待处理的段：Enter 追加文件，或 F4 清理已完成项后重新入队。");
                    Refresh();
                    return;
                }

                if (NeedsOutputDecision())
                {
                    PushMessage("还没说产物放哪：先选「输出到源目录」或「指定目录」，选完自动回到添加状态。");
                    OpenOutputPicker();
                    return;
                }

                // V3.28.4：F5 = 先预检。没跑过、或队列变了，就先跑预检并把卡摆出来；
                // 卡上 Enter 才是真的开跑（ApplyPicker 里）。预检有阻塞时 PreflightReady 永假，
                // 所以不会出现"按两次 F5 绕过阻塞"。
                if (!PreflightReady(batch))
                {
                    BeginPreflight(batch);
                    return;
                }

                service.Start();
                PushMessage($"开始派发：{pending} 个待处理段。");
                Refresh();
            }

            /// <summary>
            /// F11：把"现在屏幕上的这些字"整段送进系统剪贴板。TUI 开着时终端把回车/方向键当成界面操作，
            /// 想抄一段失败原因只能靠鼠标拖选；鼠标捕获又会让拖选失效，于是以前只能截图。
            /// </summary>
            void CopyVisibleText()
            {
                string[] recent;
                lock (messages)
                {
                    recent = messages.TakeLast(4).ToArray();
                }

                var text = BuildSnapshotText(DateTime.Now,
                    status.Text?.ToString() ?? "",
                    current.Text?.ToString() ?? "",
                    batchInfo.Text?.ToString() ?? "",
                    visibleLines,
                    recent);

                // 先走 clip.exe：Windows 自带、行为确定；Terminal.Gui 的 Clipboard 在部分驱动下
                // 会"返回成功但剪贴板没变"，所以只把它当兜底。
                var copied = TryCopyViaClipExe(text);
                if (!copied)
                {
                    try
                    {
                        if (Application.Clipboard is { } clipboard) copied = clipboard.TrySetClipboardData(text);
                    }
                    catch (Exception ex) { PushMessage($"剪贴板接口不可用：{ex.Message}"); }
                }

                if (copied)
                {
                    PushMessage($"已复制当前视图（{text.Split('\n').Length} 行）到剪贴板。");
                }
                else
                {
                    PushMessage("剪贴板不可用：可直接用鼠标拖选文字（本版已关闭鼠标捕获），或按住 Shift 拖选。");
                }
                Refresh();
            }

            void SubmitInput()
            {
                var text = input.Text?.ToString() ?? "";
                var purpose = inputPurpose;
                HideInput();
                SubmitText(text, purpose);
            }

            /// <summary>输出方式定下来之后的收尾：直接进入"添加"状态（不再让用户多按一次 Enter）。</summary>
            void FinishOutputSetup()
            {
                // 卡内 O 的回路：输出变了，旧预检结论（含估时、可写性）就作废，重跑一遍再把卡摆回来。
                if (outputContext == "preflight")
                {
                    outputContext = "";
                    InvalidatePreflight();
                    if (service.ViewSnapshot().CurrentBatch is { } batch && batch.CountOf(SegmentState.Pending) > 0)
                    {
                        BeginPreflight(batch);
                        return;
                    }
                }

                // 设置页改输出：同样要让旧报告失效，但不擅自重跑（F10 是来改设置的，不是来跑预检的）。
                // 以前这里只处理了卡内 O，于是"设置页换了输出根 → F5"会拿着旧报告直接开跑（P1-1）。
                if (outputContext == "settings")
                {
                    outputContext = "";
                    InvalidatePreflight();
                    PushMessage("输出位置已改：旧预检结论作废，按 F5 重新预检。");
                }

                ShowInput("add");
                if (pendingAddText.Length > 0)
                {
                    var text = pendingAddText;
                    pendingAddText = "";
                    SubmitText(text, "add");
                    // -y 跟着这条"补交"路径一起走下去，否则"命令行给了路径 + 现场才选输出"会卡在队列里
                    if (autoYes) StartIfReady();
                }
            }

            void EnqueuePaths(List<string> paths, string pendingText)
            {
                // 输入行提交与"从 Everything 拖进来"共用同一条入队路径：输出方式未定时先留着重试，
                // 混合输入先弹确认卡——两条前置条件和手动输入完全一致。
                if (paths.Count == 0) return;
                if (NeedsOutputDecision())
                {
                    pendingAddText = pendingText;
                    PushMessage("先定输出方式：选完会把刚拿到的路径直接加入。");
                    OpenOutputPicker();
                    return;
                }
                var outcome = service.Add(paths, settings: TakeOneShot());
                if (outcome.BatchCreated) pendingOneShot = false;
                if (outcome.NeedsMixedConfirmation)
                {
                    pendingMixedPaths.Clear();
                    pendingMixedPaths.AddRange(paths);
                    OpenMixedConfirmCard(outcome);
                    return;
                }
                Refresh();
            }

            /// <summary>
            /// V3.29.14：终端把拖放/粘贴的路径原样交进来（Windows Terminal 与新版 conhost 走 bracketed paste）。
            /// 只有"至少一个路径真实存在"才当拖入处理，否则返回 false 让输入框照常接住普通文本。
            /// 当前模式只收自己那一类：视频批次里拖进来的图片/音频会被点名跳过，而不是混进批次。
            /// </summary>
            bool TryHandleDroppedText(string text)
            {
                var raw = MediaKinds.SplitInputLine(text);
                if (raw.Count == 0) return false;

                var defaults = service.ViewSnapshot().Defaults;
                var preset = Modes.Find(defaults.Mode);
                var modeKind = preset?.Kind ?? MediaKind.None;
                var accepted = SelectDropPaths(raw, modeKind, out var nonMedia, out var otherKind, out var missing);
                if (accepted.Count == 0 && missing == raw.Count) return false;

                var modeText = preset?.Label ?? "未设置";
                if (accepted.Count == 0)
                {
                    var why = new List<string>();
                    if (otherKind > 0) why.Add($"{otherKind} 个不属于当前模式");
                    if (nonMedia > 0) why.Add($"{nonMedia} 个不是可处理的媒体文件");
                    if (missing > 0) why.Add($"{missing} 个路径不存在");
                    PushMessage($"拖入 {raw.Count} 个路径，一个都没收（{string.Join("、", why)}；当前模式 {modeText}）。");
                    Refresh();
                    return true;
                }

                if (otherKind + nonMedia + missing > 0)
                {
                    var why = new List<string>();
                    if (otherKind > 0) why.Add($"{otherKind} 个不属于当前模式");
                    if (nonMedia > 0) why.Add($"{nonMedia} 个不是可处理的媒体文件");
                    if (missing > 0) why.Add($"{missing} 个路径不存在");
                    PushMessage($"拖入 {raw.Count} 个路径：收下 {accepted.Count} 个，跳过 {otherKind + nonMedia + missing} 个（{string.Join("、", why)}；当前模式 {modeText}）。");
                }
                else
                {
                    PushMessage($"拖入 {raw.Count} 个路径：收下 {accepted.Count} 个（当前模式 {modeText}）。");
                }

                EnqueuePaths(accepted, string.Join("\n", accepted));
                return true;
            }

            void SubmitText(string text, string purpose)
            {
                if (purpose == "logdir")
                {
                    var rawLog = text.Trim().Trim('"');
                    if (rawLog.Length == 0)
                    {
                        PushMessage("未输入日志目录，已取消。");
                        return;
                    }
                    if (service.TrySetLogDirectory(rawLog, out var logError))
                    {
                        PushMessage(string.IsNullOrEmpty(logError)
                            ? $"日志保存路径 → {service.LogDirectory}（已记住，下次启动沿用；正在跑的 job 仍写原目录）"
                            : $"日志保存路径 → {service.LogDirectory}（{logError}）");
                    }
                    else
                    {
                        PushMessage($"日志目录没改成：{logError}");
                    }
                    Refresh();
                    return;
                }

                if (purpose == "output")
                {
                    var raw = text.Trim().Trim('"');
                    if (raw.Length == 0)
                    {
                        PushMessage("未输入输出目录，已取消。");
                        return;
                    }
                    string full;
                    try
                    {
                        full = Path.GetFullPath(raw);
                    }
                    catch (Exception ex)
                    {
                        PushMessage($"路径无效：{ex.Message}");
                        return;
                    }
                    try
                    {
                        Directory.CreateDirectory(full);
                    }
                    catch (Exception ex)
                    {
                        PushMessage($"无法创建输出目录：{ex.Message}");
                        return;
                    }
                    service.UpdateDefaults(d => OutputSettings.UseExternal(d, full));
                    PushMessage($"输出根 → {full}");
                    FinishOutputSetup();
                    Refresh();
                    return;
                }

                var paths = MediaKinds.SplitInputLine(text);
                if (paths.Count == 0)
                {
                    PushMessage("未输入路径。");
                    return;
                }
                if (NeedsOutputDecision())
                {
                    // 先留着重试：输出方式一定下来就自动入队，不让用户把路径再敲一遍。
                    pendingAddText = text;
                    PushMessage("先定输出方式：选完会把刚输入的路径直接加入。");
                    OpenOutputPicker();
                    return;
                }
                // FR-13 / R3'：混合输入不再整次拒绝，先问一句"要建成混合批次吗"。
                // 确认前什么都不落盘，所以 Esc 相当于没发生过。
                EnqueuePaths(paths, text);
            }
            input.KeyDown += (_, key) =>
            {
                if (key.Equals(Key.Enter) || key.AsRune.Value is '\r' or '\n')
                {
                    SubmitInput();
                }
                else if (key.Equals(Key.Esc))
                {
                    HideInput();
                }
            };

            // V3.29.20：拖入路径的兜底识别。Windows 终端把"拖进窗口的文件"当成逐键输入送进来
            // （一整串字符，没有 Enter），而 TUI 平时把字母当热键——于是路径里第一个能映射的字母
            // 可能直接触发取消/退出，其余字符被丢掉，表现就是"拖进去没反应"。
            // 这里把没有输入框时的可打印字符先收进缓冲：90ms 内没有新字符才算一段输完，
            // 整段能解析成现存路径就按拖入处理，否则按原来的按键语义逐个执行（字母热键、空格暂停）。
            var dropBuffer = new System.Text.StringBuilder();
            var dropLastUtc = DateTime.MinValue;

            void FlushDropBuffer()
            {
                if (dropBuffer.Length == 0) return;
                var text = dropBuffer.ToString();
                dropBuffer.Clear();
                if (TryHandleDroppedText(text)) return;
                foreach (var ch in text)
                {
                    if (ch == ' ') { ExecuteCommand(UiCommand.TogglePause); continue; }
                    var asCommand = MapLetter(ch);
                    if (asCommand != UiCommand.None) ExecuteCommand(asCommand);
                }
            }

            win.KeyDown += (_, key) =>
            {
                var isFunction = IsFunctionKey(key);
                var command = MapFunctionKey(key);

                // 拖入缓冲优先：功能键先结算掉前面那段字符，字符本身只入缓冲不立即执行。
                if (input.Visible || pickerList.Visible || historyFrame.Visible)
                {
                    if (dropBuffer.Length > 0) FlushDropBuffer();
                }
                else if (!isFunction && key.AsRune.Value is >= 0x20 and < 0x10000 and not 0x7f)
                {
                    dropBuffer.Append((char)key.AsRune.Value);
                    dropLastUtc = DateTime.UtcNow;
                    key.Handled = true;
                    return;
                }
                else if (dropBuffer.Length > 0)
                {
                    FlushDropBuffer();
                    // 缓冲里的字符可能已经打开了输入行/面板；后续按键按新状态重新判定。
                    if (pickerList.Visible) { key.Handled = true; return; }
                }

                // V3.29.50：Ctrl+R = 已处理文件面板。Ctrl 组合不受中文输入法影响，而 F1–F12 已经排满。
                if (IsHistoryShortcut(key))
                {
                    ToggleHistory();
                    key.Handled = true;
                    return;
                }

                if (historyFrame.Visible)
                {
                    // Esc 关闭；字符留给过滤框（它持有焦点），功能键先收起面板再照常执行。
                    if (key.Equals(Key.Esc))
                    {
                        CloseHistory();
                        key.Handled = true;
                        return;
                    }
                    if (!isFunction) return;
                    CloseHistory();
                }

                // Ctrl+Y = 复制当前视图。F11 在 conhost 里会被终端的"全屏"抢走（实测按下去应用收不到），
                // 所以复制必须再给一个终端不会拦的组合键；Ctrl 组合也不受中文输入法影响。
                // Ctrl+Y 的 rune 在 Windows 驱动里是控制字符 0x19，三种形态都认。
                if (IsCopyShortcut(key))
                {
                    CopyVisibleText();
                    key.Handled = true;
                    return;
                }

                // Ctrl+L = 打开本批日志目录（V3.29.120）：单字母 L 只在汇总页有效，且会被中文输入法吞掉。
                if (IsLogDirectoryShortcut(key))
                {
                    OpenLogDirectory();
                    key.Handled = true;
                    return;
                }

                // Ctrl+B = 导出复盘包（V3.29.127 Phase 3）：生成 RunReport 并打包 zip。
                if (IsReportBundleShortcut(key))
                {
                    ExportReviewBundle();
                    key.Handled = true;
                    return;
                }

                // V3.29.13：预检跑着的时候 Esc = 取消预检。以前这个键只关面板/输入行，
                // 结果"取消预检"根本办不到，只能等 -Plan 跑完或直接关窗口（留下孤儿 pwsh）。
                if (key.Equals(Key.Esc) && !pickerList.Visible && !input.Visible && IsPreflightRunning())
                {
                    CancelPreflight();
                    key.Handled = true;
                    return;
                }

                // 输入行开着：字符留给输入框，功能键照常生效
                // （V3.25.8 之前这里是一律 return，于是"路径："框一开着按 F5 就完全没反应）
                if (input.Visible)
                {
                    if (!isFunction) return;
                    if (command == UiCommand.Start)
                    {
                        SubmitInput();        // 先把框里的路径提交掉，再开始
                        StartIfReady();
                        key.Handled = true;
                        return;
                    }
                    var hadText = !string.IsNullOrWhiteSpace(input.Text?.ToString());
                    // 从预检卡按 O 进来、却在填输出根时放弃了：这条回路就此作废，别让下一次
                    // 正常选输出也被当成"卡内改输出"去重跑预检。
                    if (inputPurpose == "output") outputContext = "";
                    HideInput();
                    if (hadText) PushMessage("已放弃输入行里未提交的内容。");
                }
                else if (pickerList.Visible)
                {
                    if (HandlePickerKey(key))
                    {
                        key.Handled = true;
                        return;
                    }
                    // 面板开着时字母不穿透：否则按 c 会直接取消当前任务、按 q 直接退出
                    if (!isFunction)
                    {
                        key.Handled = true;
                        return;
                    }
                    // F5 = 确认当前这一项再继续；其它功能键先收起面板再照常执行
                    if (command == UiCommand.Start)
                    {
                        ApplyPicker();
                        StartIfReady();
                        key.Handled = true;
                        return;
                    }
                    ClosePicker();
                }
                else if (command == UiCommand.None && !isFunction)
                {
                    // Space = 暂停/继续（DESIGN-UX §5）。只在输入行和面板都没开时生效，否则空格是打字。
                    if (key.Equals(Key.Space))
                    {
                        ExecuteCommand(UiCommand.TogglePause);
                        key.Handled = true;
                        return;
                    }
                    command = MapLetter((char)key.AsRune.Value);
                }

                ExecuteCommand(command);
            };

            void ExecuteCommand(UiCommand command)
            {
                switch (command)
                {
                    case UiCommand.AddInput:
                        ShowInput("add");
                        break;
                    case UiCommand.ModePicker:
                        OpenModePicker();
                        break;
                    case UiCommand.OutputPicker:
                        OpenOutputPicker();
                        break;
                    case UiCommand.Settings:
                        OpenSettings();
                        break;
                    case UiCommand.Start:
                        summaryShownFor = "";
                        StartIfReady();
                        break;
                    case UiCommand.TogglePause:
                        if (service.IsPaused) service.Start(); else service.Pause();
                        break;
                    case UiCommand.CancelCurrent:
                        // 三档行为必须分清：单按 = 当前文件做完就停；3 秒内再按 = 立即强杀（当前文件不完成）
                        if (QueueTui.ResolveCancelCurrent(DateTime.UtcNow, killCurrentArmedUntil) == QueueTui.CancelCurrentAction.Kill)
                        {
                            killCurrentArmedUntil = DateTime.MinValue;
                            service.KillCurrent();
                        }
                        else
                        {
                            service.CancelCurrent();
                            killCurrentArmedUntil = DateTime.UtcNow.AddSeconds(3);
                            PushMessage("再按一次 F8 立即强制终止（3 秒内有效，当前文件不会完成）。");
                            Refresh();
                        }
                        break;
                    case UiCommand.CancelBatch:
                        // 取消整批会把所有 Pending 标成取消，要求 3 秒内再按一次
                        if (DateTime.UtcNow < cancelBatchArmedUntil)
                        {
                            cancelBatchArmedUntil = DateTime.MinValue;
                            service.CancelBatch();
                        }
                        else
                        {
                            cancelBatchArmedUntil = DateTime.UtcNow.AddSeconds(3);
                            PushMessage("再按一次 F9（或 C）确认取消整批，3 秒内有效。");
                            Refresh();
                        }
                        break;
                    case UiCommand.Retry:
                        summaryShownFor = "";
                        service.RetryFailed();
                        break;
                    case UiCommand.Clear:
                        service.ClearFinished();
                        break;
                    case UiCommand.Help:
                        OpenPicker("help", "按键（Esc 关闭）：", KeyHelpLines, 0);
                        break;
                    case UiCommand.CopyView:
                        CopyVisibleText();
                        break;
                    case UiCommand.Quit:
                        Application.RequestStop(win);
                        break;
                }
            }

            var startupPrompted = false;
            Application.AddTimeout(TimeSpan.FromMilliseconds(500), () =>
            {
                Refresh();
                PumpPreflight();
                PumpSummary();
                if (!startupPrompted)
                {
                    startupPrompted = true;
                    // FR-11：命令行已经把路径给了（`fbe-queue "D:\in"`）→ 直接入队，然后顺着
                    // "输出方式 → 预检卡"这条既有链往下走。-y 再省掉卡上那一次 Enter。
                    if (initialPaths is { Count: > 0 })
                    {
                        SubmitText(string.Join("\n", initialPaths), "add");
                        if (autoYes) StartIfReady();
                        return true;
                    }
                    // 启动时按"模式 → 输出方式 → 添加"走完一条链；都齐了就直接站在添加状态，
                    // 打开窗口就能拖/粘路径（Esc 随时收起输入行）。
                    if (string.IsNullOrWhiteSpace(service.ViewSnapshot().Defaults.Mode))
                    {
                        PushMessage("第一次用：先选模式（↑↓ + Enter，Esc 跳过）。");
                        OpenModePicker();
                    }
                    else if (NeedsOutputDecision())
                    {
                        PushMessage("还没说产物放哪（换过模式或第一次用）：选「输出到源目录」或「指定目录」。");
                        OpenOutputPicker();
                    }
                    else
                    {
                        ShowInput("add");
                    }
                }
                return true;
            });

            // V3.29.14：把 Everything / 资源管理器拖进终端窗口的文件列表直接塞进队列。
            // 终端走 bracketed paste 时交上来的是整段文本（引号、换行都在），不是逐键输入；
            // 只有真能解析出现存路径才拦截，普通文本粘贴仍留给当前控件。
            if (Application.Instance is { } app)
            {
                app.Paste += (_, e) =>
                {
                    if (pickerList.Visible) return;
                    if (e.Text is { Length: > 0 } pasted && TryHandleDroppedText(pasted)) e.Handled = true;
                };
            }

            // 拖入缓冲的空闲结算：一段字符 90ms 没有后续就当作输完，交给 TryHandleDroppedText 判定。
            Application.AddTimeout(TimeSpan.FromMilliseconds(120), () =>
            {
                if (dropBuffer.Length > 0 && (DateTime.UtcNow - dropLastUtc).TotalMilliseconds > 90) FlushDropBuffer();
                return true;
            });

            Refresh();
            Application.Run(win);
        }
        finally
        {
            Application.Shutdown();
            // V3.29.13：预检也要收尾。以前它既不在关闭序列里取消、也不被等待，
            // 关窗口后 -Plan 的 pwsh 还在读时长（默认每卷 900 秒），退出码看着是 0。
            CancelPreflightAndWait(TimeSpan.FromSeconds(10));
            // 顺序不能反：先让队列收敛（含引擎进程树），再决定放不放单实例锁。
            // 以前是先 mutex.Dispose()，而 service 的 Dispose 靠 using 在方法退出才跑，
            // 于是 worker 可能还在写快照、锁却已经没了——第二个实例能进来一起写。
            var converged = ShutdownSequence(service, pipeCts, pipeTask, mutex, QueueService.ShutdownTimeout);
            if (!converged)
            {
                Console.Error.WriteLine("队列没在 60 秒内收敛：保留单实例锁直接退出（引擎进程树随进程结束被带走）。");
            }
        }

        return 0;
    }

    /// <summary>
    /// TUI 用的队列服务：建好后立刻起派发线程。
    /// 这一步曾经漏掉——Start() 只释放一次信号量，没有线程在等它，于是队列永远 Idle、
    /// 按 F5 有提示却什么都不跑（自检因为自己调了 StartWorker，反而一直是绿的）。
    /// </summary>
    public static QueueService CreateService(QueueStore store, string repoRoot, string logDir, string? manifestDir = null,
        GpuSamplerOptions? gpuSampler = null)
    {
        var service = new QueueService(store, repoRoot, logDir) { AppVersion = Program.AppVersion };
        // V3.29.115：旁路 GPU 采样是"这一次运行"的开关，落进服务就要在 StartWorker 之前定好，
        // 否则第一组派发时读到的还是默认的 Disabled。
        if (gpuSampler is { Enabled: true }) service.GpuSamplerOptions = gpuSampler;
        // V3.29.55（§4.6）：包版本偏差随服务一起落地——派发前 EngineRunner 会看一眼，
        // 主版本不同直接拒绝，TUI / CLI / 无人值守都绕不过这一处。
        service.Runner.PackVersion = PackVersion.Compare(repoRoot, Program.AppVersion);
        // V3.29.53：--manifest-dir 给的目录在起派发线程之前落定，旧目录进历史链。
        if (!string.IsNullOrWhiteSpace(manifestDir) && !service.SetManifestDirectory(manifestDir, out var error))
        {
            throw new ArgumentException(error);
        }
        service.StartWorker();
        return service;
    }

    /// <summary>
    /// 关闭序列（抽出来是为了自检能直接调用）：
    /// 停收管道 → 等在途管道请求 → 等 worker 收敛（有界）→ 收敛了才由持锁线程放锁。
    /// 返回 worker 是否收敛；未收敛时**保留**单实例锁（不 Release、不 Dispose），
    /// 让进程退出时由 OS 回收句柄——否则另一个实例会在 worker 还在写快照时启动，两个写入者互相覆盖。
    /// 必须在创建 mutex 的那个线程上调用：Mutex 的 Release 是线程亲和的。
    /// </summary>
    internal static bool ShutdownSequence(QueueService service, CancellationTokenSource? pipeCts, Task? pipeTask,
        Mutex? mutex, TimeSpan workerTimeout)
    {
        try { pipeCts?.Cancel(); } catch { /* 忽略 */ }
        if (pipeTask is not null)
        {
            try { pipeTask.Wait(TimeSpan.FromSeconds(5)); } catch { /* 忽略 */ }
        }

        var converged = service.Shutdown(workerTimeout);
        if (converged && mutex is not null)
        {
            try { mutex.ReleaseMutex(); } catch { /* 忽略 */ }
            mutex.Dispose();
        }
        return converged;
    }

    /// <summary>F1 帮助面板里的按键表（也是这份 TUI 的按键契约，改键要一起改这里和文档）。</summary>
    private static readonly string[] KeyHelpLines =
    {
        $"版本 {Program.AppVersion}（VERSION.txt；标题栏同款）",
        "Enter / F2      添加文件或文件夹（可一次多行；把文件拖进窗口等于粘贴路径）",
        "F5              开始派发（输入行开着时：先提交框里的路径再开始）",
        "F7              暂停 / 继续派发（正在编码的那个任务不会被打断）",
        "F8              取消当前段（按一次=文件边界停，3 秒内再按=立即强杀）",
        "F9              取消整批（要按两次，3 秒内有效）",
        "F3              重试失败 / 中断 / 取消的段（不复用旧 partial）",
        "F4              清理已完成项（只影响队列展示，不删媒体）",
        "F6              选模式：实拍 / 电影 / 动漫 / 动漫归档 / MMD / 图片 / 音频 / 混合",
        "F10             设置页：输出位置 / 冲突策略 / 顺序策略 / 分块与线程超时（字母 o 仍直接开输出）",
        "Ctrl+R          已处理文件列表（当前批次 + 最近 30 个历史批次；输入关键字即过滤，Esc 关闭）",
        "Ctrl+L          打开本批日志目录（汇总页也可按字母 L；中文输入法下请用 Ctrl+L）",
        "Ctrl+B          导出复盘包 Review Bundle（重生成 RunReport 后打包 zip，不含媒体文件）",
        "Ctrl+Y          复制当前视图（状态、批次、队列、最近消息）到系统剪贴板",
        "F11             同上；Windows Terminal 里 F11 是全屏，会被终端抢走",
        "F1              本帮助",
        "F12             退出（队列快照已落盘，重开即恢复）",
        "Esc             关闭面板 / 放弃输入行",
        "鼠标            本版关掉了 TUI 鼠标捕获：拖选即终端原生选择，Ctrl+C / 右键复制都可用",
        "字母（英文输入）a 添加  m 模式  o 输出  s 开始  p 暂停  c 取消当前  C 取消整批  r 重试  x 清理  q 退出",
        "注意：中文输入法会吞掉单字母；面板开着时字母不生效，避免误触取消"
    };

    /// <summary>
    /// F11 复制出来的文本（V3.25.16）。抽成纯函数是为了自检能直接断言"状态、批次、列表、消息都在"，
    /// 不必真去读剪贴板——剪贴板在 CI/无人值守环境里本来就不该被依赖。
    /// 只产出纯文本：不带 ANSI 转义、不带框线，粘到聊天窗口/issue 里能直接读。
    /// </summary>
    internal static string BuildSnapshotText(DateTime now, string status, string current, string batchInfo,
        IReadOnlyList<string> items, IReadOnlyList<string> messages)
    {
        var sb = new StringBuilder();
        sb.AppendLine($"FFmpeg Batch Queue 视图快照  {now:yyyy-MM-dd HH:mm:ss}");
        if (!string.IsNullOrWhiteSpace(status)) sb.AppendLine(status.Trim());
        if (!string.IsNullOrWhiteSpace(current)) sb.AppendLine(current.Trim());

        foreach (var line in batchInfo.Split('\n', StringSplitOptions.RemoveEmptyEntries))
        {
            sb.AppendLine(line.TrimEnd());
        }

        if (items.Count > 0)
        {
            sb.AppendLine("--- 队列 ---");
            for (var i = 0; i < items.Count; i++) sb.AppendLine($"{i + 1}. {items[i]}");
        }

        if (messages.Count > 0)
        {
            sb.AppendLine("--- 消息 ---");
            foreach (var message in messages) sb.AppendLine(message);
        }

        return sb.ToString().Replace("\r\n", "\n").TrimEnd();
    }

    /// <summary>F1 帮助文本（自检直接断言键位契约，避免帮助与映射悄悄脱节）。</summary>
    internal static string KeyHelpText => string.Join("\n", KeyHelpLines);

    /// <summary>
    /// clip.exe 兜底：Windows 自带，把 stdin 原样放进剪贴板。Terminal.Gui 的 Clipboard 在
    /// 部分驱动 / 无交互会话下会返回 false 或直接抛异常，而用户要的只是"这段字能粘出去"。
    /// </summary>
    internal static bool TryCopyViaClipExe(string text)
    {
        try
        {
            var psi = new System.Diagnostics.ProcessStartInfo("clip.exe")
            {
                RedirectStandardInput = true,
                UseShellExecute = false,
                CreateNoWindow = true
            };
            using var process = System.Diagnostics.Process.Start(psi);
            if (process is null) return false;
            process.StandardInput.Write(text);
            process.StandardInput.Close();
            return process.WaitForExit(3000) && process.ExitCode == 0;
        }
        catch
        {
            return false;
        }
    }

    /// <summary>一个按键想干的事。抽成枚举是为了能在自检里直接断言映射，不靠人手点。</summary>
    public enum UiCommand
    {
        None,
        AddInput,
        ModePicker,
        OutputPicker,
        Settings,
        Start,
        TogglePause,
        CancelCurrent,
        CancelBatch,
        Retry,
        Clear,
        Help,
        CopyView,
        Quit
    }

    /// <summary>F8 两次按键的两档语义：文件边界停 vs 立即强杀。</summary>
    public enum CancelCurrentAction
    {
        Cancel,
        Kill
    }

    /// <summary>
    /// F8 的升级判定。抽成纯函数是为了能在自检里断言"第一次=取消、3 秒内再按=强杀"，
    /// 而不是靠人手点两遍验证——这条边界正是 P1-02 里"三种取消语义不清"的落点。
    /// </summary>
    public static CancelCurrentAction ResolveCancelCurrent(DateTime utcNow, DateTime killArmedUntil)
        => utcNow < killArmedUntil ? CancelCurrentAction.Kill : CancelCurrentAction.Cancel;

    /// <summary>功能键/回车的映射。功能键不吃输入法，是日常主路径。</summary>
    public static UiCommand MapFunctionKey(Key key)
    {
        if (key.Equals(Key.Enter) || key.Equals(Key.F2)) return UiCommand.AddInput;
        if (key.Equals(Key.F1)) return UiCommand.Help;
        if (key.Equals(Key.F3)) return UiCommand.Retry;
        if (key.Equals(Key.F4)) return UiCommand.Clear;
        if (key.Equals(Key.F5)) return UiCommand.Start;
        if (key.Equals(Key.F6)) return UiCommand.ModePicker;
        if (key.Equals(Key.F7)) return UiCommand.TogglePause;
        if (key.Equals(Key.F8)) return UiCommand.CancelCurrent;
        if (key.Equals(Key.F9)) return UiCommand.CancelBatch;
        if (key.Equals(Key.F10)) return UiCommand.Settings;
        if (key.Equals(Key.F11)) return UiCommand.CopyView;
        if (key.Equals(Key.F12)) return UiCommand.Quit;
        return UiCommand.None;
    }

    /// <summary>字母回退（英文输入下可用；中文输入法会吞掉）。大小写都认，'C' 与 'c' 语义不同。</summary>
    public static UiCommand MapLetter(char ch) => ch switch
    {
        'a' or 'A' => UiCommand.AddInput,
        'm' or 'M' => UiCommand.ModePicker,
        'o' or 'O' => UiCommand.OutputPicker,
        's' or 'S' => UiCommand.Start,
        'p' or 'P' => UiCommand.TogglePause,
        'c' => UiCommand.CancelCurrent,
        'C' => UiCommand.CancelBatch,
        'r' or 'R' => UiCommand.Retry,
        'x' or 'X' => UiCommand.Clear,
        'q' or 'Q' => UiCommand.Quit,
        _ => UiCommand.None
    };

    /// <summary>F1–F12。输入行开着时只有功能键还要能被窗口接住（字母必须留给输入框）。</summary>
    /// <summary>
    /// Ctrl+Y = 复制当前视图。F11 在 Windows Terminal / 部分 conhost 配置里会被终端的"全屏"抢走，
    /// 所以再给一个终端不常用的组合键；Ctrl 组合也不受中文输入法影响。
    /// 只看 KeyCode：TG 2.6 里带 Ctrl 的 Key，`AsRune` 一律是 0（控制字符不映射成 rune），
    /// 早期版本按 rune 判 'y' 永远不成立，键等于没绑。控制字符形态 0x19 也认。
    /// </summary>
    internal static bool IsCopyShortcut(Key key)
    {
        if (!key.IsCtrl) return false;
        var code = key.KeyCode & ~(KeyCode.CtrlMask | KeyCode.ShiftMask | KeyCode.AltMask);
        return code == KeyCode.Y || (int)code == 0x19;
    }

    /// <summary>Ctrl+R = 已处理文件列表（V3.29.50）。与 Ctrl+Y 同理只看 KeyCode：Ctrl+R 的 rune 是 0x12。</summary>
    internal static bool IsHistoryShortcut(Key key)
    {
        if (!key.IsCtrl) return false;
        var code = key.KeyCode & ~(KeyCode.CtrlMask | KeyCode.ShiftMask | KeyCode.AltMask);
        return code == KeyCode.R || (int)code == 0x12;
    }

    /// <summary>
    /// Ctrl+L = 打开本批日志目录（V3.29.120）。汇总页的单字母 L 在中文输入法下会被吞掉，
    /// 控制键组合可以稳定送达；与 Ctrl+R / Ctrl+Y 同理只看 KeyCode。
    /// </summary>
    internal static bool IsLogDirectoryShortcut(Key key)
    {
        if (!key.IsCtrl) return false;
        var code = key.KeyCode & ~(KeyCode.CtrlMask | KeyCode.ShiftMask | KeyCode.AltMask);
        return code == KeyCode.L || (int)code == 0x0C;
    }

    /// <summary>Ctrl+B = 导出复盘包（V3.29.127 Phase 3）。Ctrl+B 的控制字符为 0x02。</summary>
    internal static bool IsReportBundleShortcut(Key key)
    {
        if (!key.IsCtrl) return false;
        var code = key.KeyCode & ~(KeyCode.CtrlMask | KeyCode.ShiftMask | KeyCode.AltMask);
        return code == KeyCode.B || (int)code == 0x02;
    }

    /// <summary>Ctrl+R 列表的选中项：空列表必须给 null；Terminal.Gui 2.6 的 ListView 不接受 -1。</summary>
    internal static int? HistorySelectionFor(int lineCount) => lineCount > 0 ? 0 : null;

    /// <summary>
    /// 已处理列表的一行（V3.29.50）：时间 · 类型 · 状态 · 文件（单文件带产物/源百分比）。
    /// 抽成纯函数是为了自检直接断言这几段都在，不靠人眼看界面。
    /// </summary>
    internal static string BuildHistoryLine(HistoryEntry entry, int width = 100)
    {
        var at = entry.EffectiveUtc.ToLocalTime().ToString("MM-dd HH:mm:ss");
        var status = entry.Status.Length > 20 ? entry.Status[..19] + "…" : entry.Status;
        var ratio = entry.RatioPercent is { } percent ? $" {percent:0}%" : "";
        var line = $"{at}  {MediaKinds.KindLabel(entry.Kind)}  {status,-20}  {entry.DisplayName}{ratio}";
        return width > 4 && line.Length > width ? line[..(width - 1)] + "…" : line;
    }

    private static bool IsFunctionKey(Key key) =>
        key.Equals(Key.F1) || key.Equals(Key.F2) || key.Equals(Key.F3) || key.Equals(Key.F4)
        || key.Equals(Key.F5) || key.Equals(Key.F6) || key.Equals(Key.F7) || key.Equals(Key.F8)
        || key.Equals(Key.F9) || key.Equals(Key.F10) || key.Equals(Key.F11) || key.Equals(Key.F12);

    private static string ProfileText(Batch batch) => batch.MediaKind switch    {
        MediaKind.Video => batch.Settings.VideoProfile,
        MediaKind.Image => $"{batch.Settings.ImageProfile}/{batch.Settings.ImageTargetFormat}",
        MediaKind.Audio => batch.Settings.AudioPreset,
        MediaKind.Mixed => $"视频 {batch.Settings.VideoProfile} · 图片 {batch.Settings.ImageProfile} · 音频 {batch.Settings.AudioPreset}",
        _ => "-"
    };

    private static string StateLabel(BatchState state, bool paused) =>
        paused ? "已暂停" : state switch
        {
            BatchState.Idle => "待开始",
            BatchState.Running => "运行中",
            BatchState.Paused => "已暂停",
            BatchState.Completed => "已完成",
            BatchState.Cancelled => "已取消",
            _ => state.ToString()
        };

    /// <summary>无色终端 / 显式要求时用 ASCII 图标（FR-7：图标这一重编码不能是唯一的重编码）。</summary>
    internal static bool UseAsciiIcons =>
        Environment.GetEnvironmentVariable("FBE_ASCII_ICONS") is "1" or "true"
        || !string.IsNullOrEmpty(Environment.GetEnvironmentVariable("NO_COLOR"));

    /// <summary>颜色一重是否开着：NO_COLOR 非空即关（与 UseAsciiIcons 同一开关，保持"无色"只留一处理解）。</summary>
    internal static bool ColorEnabled(string? noColorValue) => string.IsNullOrEmpty(noColorValue);

    /// <summary>状态 → 前景色。纯映射，便于自检；真正着色在 RowRender 里做。</summary>
    internal static Color StateColor(SegmentState state) => state switch
    {
        SegmentState.Pending => Color.Gray,
        SegmentState.Running => Color.BrightCyan,
        SegmentState.Completed => Color.Green,
        SegmentState.Skipped => Color.DarkGray,
        SegmentState.Failed => Color.BrightRed,
        SegmentState.Cancelled => Color.Yellow,
        SegmentState.Interrupted => Color.Magenta,
        _ => Color.Gray
    };

    internal static string StateColorName(SegmentState state) => StateColor(state).ToString();

    private static string StateIcon(SegmentState state, bool ascii = false) => ascii
        ? state switch
        {
            SegmentState.Pending => ".",
            SegmentState.Running => ">",
            SegmentState.Completed => "+",
            SegmentState.Skipped => "~",
            SegmentState.Failed => "x",
            SegmentState.Cancelled => "-",
            SegmentState.Interrupted => "!",
            _ => "?"
        }
        : state switch
        {
            SegmentState.Pending => "…",
            SegmentState.Running => "▶",
            SegmentState.Completed => "✓",
            SegmentState.Skipped => "↷",
            SegmentState.Failed => "✗",
            SegmentState.Cancelled => "■",
            SegmentState.Interrupted => "!",
            _ => "?"
        };

    /// <summary>耗时的短写法：秒级不补零，分钟级补两位秒，小时级省掉秒。</summary>
    internal static string FormatSpan(TimeSpan span)
    {
        if (span < TimeSpan.Zero) span = TimeSpan.Zero;
        if (span.TotalSeconds < 1) return "<1s";
        if (span.TotalMinutes < 1) return $"{span.TotalSeconds:0}s";
        if (span.TotalHours < 1) return $"{span.Minutes}m{span.Seconds:00}s";
        return $"{(int)span.TotalHours}h{span.Minutes:00}m";
    }

    /// <summary>字节的短写法：按人习惯的 MB/GB，负值保留符号（输出变大时会用到）。</summary>
    internal static string FormatBytes(long bytes)
    {
        const double kb = 1024.0, mb = kb * 1024, gb = mb * 1024;
        var abs = Math.Abs(bytes);
        if (abs >= gb) return $"{bytes / gb:0.00} GB";
        if (abs >= mb) return $"{bytes / mb:0.0} MB";
        if (abs >= kb) return $"{bytes / kb:0} KB";
        return $"{bytes} B";
    }

    /// <summary>
    /// 单行渲染。完成的文件给出"比率 + 耗时"，失败的给出"关键原因"，运行中给出进度/等待/取消中。
    /// 抽成纯函数是为了自检能直接断言这几个分支（含宽度降级与等待态），不必真跑一遍界面。
    /// width 只影响列数取舍：≥100 全列 / 80–99 去 fps / 60–79 去编码器与 ETA / &lt;60 单行文本。
    /// </summary>
    internal static string BuildSegmentLine(Segment segment, DateTime nowUtc, int stallTimeoutSeconds = 600, int width = 120)
    {
        var icon = StateIcon(segment.State, UseAsciiIcons);
        var name = segment.DisplayName;

        switch (segment.State)
        {
            case SegmentState.Running:
            {
                var parts = new List<string>();
                // FR-9：取消中 > 降温等待 > 无进度 > 正常进度。都是"显示派生"状态，不改段本身。
                if (segment.CancelRequestedUtc is not null)
                {
                    parts.Add("■ 取消中…再按 F8 立即终止");
                }
                else if (segment.WaitingFor is { Length: > 0 } waiting)
                {
                    parts.Add($"⏸ {waiting}");
                }
                else if (SegmentStall(segment, nowUtc) is { } stalled && stalled.TotalSeconds >= 60)
                {
                    var remain = Math.Max(0, stallTimeoutSeconds - (int)stalled.TotalSeconds);
                    parts.Add($"⏸ 无进度 {FormatSpan(stalled)}" + (stallTimeoutSeconds > 0 ? $"，约 {FormatSpan(TimeSpan.FromSeconds(remain))} 后判定卡住" : ""));
                }

                if (width >= 100)
                {
                    if (parts.Count == 0) parts.Add(ProgressBarText(segment.Percent));
                    parts.Add($"{segment.Percent:0}%");
                    if (segment.Fps is { } fps) parts.Add($"{fps:0}fps");
                    if (segment.EtaSeconds is { } eta) parts.Add($"ETA {FormatEta(eta)}");
                    if (!string.IsNullOrWhiteSpace(segment.Encoder)) parts.Add(segment.Encoder);
                }
                else if (width >= 80)
                {
                    if (parts.Count == 0) parts.Add(ProgressBarText(segment.Percent));
                    parts.Add($"{segment.Percent:0}%");
                    if (segment.EtaSeconds is { } eta) parts.Add($"ETA {FormatEta(eta)}");
                    if (!string.IsNullOrWhiteSpace(segment.Encoder)) parts.Add(segment.Encoder);
                }
                else if (width >= 60)
                {
                    if (parts.Count == 0) parts.Add(ProgressBarText(segment.Percent));
                    parts.Add($"{segment.Percent:0}%");
                }
                else
                {
                    parts.Add($"{segment.Percent:0}%");
                }

                return $"[{icon}] {name}  {string.Join("  ", parts)}".TrimEnd();
            }

            case SegmentState.Completed when segment.IsSkipped:
            case SegmentState.Skipped:
                return $"[{icon}] {name}  跳过：{HumanizeSkipReason(segment)}".TrimEnd();

            case SegmentState.Completed:
            {
                var parts = new List<string>();
                if (segment.RatioPercent is { } ratio)
                {
                    // 比率是"产物占源多少"，用户想看的是"省了多少"：换算成压缩率，紧跟文件名。
                    parts.Add($"压缩率 {100 - ratio:0}%");
                    if (width >= 100 && segment.SourceBytes is > 0 && segment.OutputBytes is > 0)
                    {
                        parts.Add($"{FormatBytes(segment.SourceBytes.Value)} → {FormatBytes(segment.OutputBytes.Value)}");
                    }
                }
                if (segment.Elapsed(nowUtc) is { } elapsed) parts.Add(FormatSpan(elapsed));
                return parts.Count == 0 ? $"[{icon}] {name}  完成" : $"[{icon}] {name}  {string.Join(" · ", parts)}";
            }

            case SegmentState.Failed:
            {
                var reason = Shorten(segment.FailureReason, 72);
                return string.IsNullOrWhiteSpace(reason)
                    ? $"[{icon}] {name}  失败 exit={segment.ExitCode}"
                    : $"[{icon}] {name}  失败：{reason}";
            }

            case SegmentState.Cancelled:
                return $"[{icon}] {name}  已取消";

            case SegmentState.Interrupted:
                return $"[{icon}] {name}  中断（未确认完成）";

            default:
                return $"[{icon}] {name}  等待";
        }
    }

    /// <summary>
    /// V3.29.11：把引擎的 SKIPPED_* 状态翻译成人话。界面以前直接甩 SkipReason 原文
    /// （"GAIN_BELOW_THRESHOLD: source=1824705793 outpu…"），用户只看到一串代码，
    /// 就以为"莫名其妙被跳过"。未知状态仍回落到原文，不吞信息。
    /// </summary>
    internal static string HumanizeSkipReason(Segment segment)
    {
        // 机器口径是逐文件 FileStatus（V3.26.1）；老快照没有它就退回 EngineStatus，再不行才回落原文。
        var status = !string.IsNullOrWhiteSpace(segment.FileStatus) ? segment.FileStatus! : (segment.EngineStatus ?? "");
        var reason = segment.SkipReason ?? "";
        var text = status switch
        {
            "SKIPPED_EXISTS" => "已有产物且参数一致，直接复用",
            "SKIPPED_STALE_EXISTING" => "已有产物但源或参数变了，需要重压（可加 --overwrite）",
            "SKIPPED_INVALID_EXISTING" => "已有产物校验不过（解码失败或与清单不符），需要重压",
            "SKIPPED_UNTRACKED_EXISTING" => "同名产物不是本工具压的，不会动它（改名或删掉再跑）",
            "SKIPPED_LOCKED" => "另一个队列实例正在处理同一目标",
            "SKIPPED_HDR" => "HDR 源（10-bit / 广色域）不压，避免破坏色彩",
            "SKIPPED_AMBIGUOUS_BT2020" => "BT.2020 标记不明确，无法安全判定色彩，不压",
            "SKIPPED_AMF_10BIT" => "10-bit 源不能用 AMF 硬件编码，不压",
            "SKIPPED_UNSUPPORTED_FORMAT" => "源格式或像素格式不支持",
            "SKIPPED_INTERLACED" => "隔行源，按隔行策略跳过",
            "SKIPPED_ESTIMATED_LOW_GAIN" => "编码前预估压不动，直接跳过（省掉整段编码）",
            "SKIPPED_NOT_SMALLER" => DescribeLowGain(segment, reason),
            "SKIPPED_EXISTING_HEVC" => "源已经是 HEVC，再压没有收益",
            "SKIPPED_NOT_MEDIA" => "不是可处理的媒体文件",
            _ => ""
        };
        if (!string.IsNullOrWhiteSpace(text)) return text;
        return string.IsNullOrWhiteSpace(reason) ? "原因未记录（详见日志）" : Shorten(reason, 48);
    }

    /// <summary>收益不足的具体说法：给体积变化与"已经自动重试过几次"，让"为什么被跳过"一眼可读。</summary>
    private static string DescribeLowGain(Segment segment, string reason)
    {
        var retries = 0;
        var match = System.Text.RegularExpressions.Regex.Match(reason ?? "", @"retries=(\d+)");
        if (match.Success) int.TryParse(match.Groups[1].Value, out retries);

        var head = segment.OutputBytes is > 0 && segment.SourceBytes is > 0 && segment.OutputBytes > segment.SourceBytes
            ? "压完反而比源大"
            : "压完几乎没省";
        var size = segment.SourceBytes is > 0 && segment.OutputBytes is > 0
            ? $"（{FormatBytes(segment.SourceBytes.Value)} → {FormatBytes(segment.OutputBytes.Value)}）"
            : "";
        var tail = retries > 0 ? $"，已自动更激进重试 {retries} 次仍不达标" : "";
        return head + size + tail;
    }

    /// <summary>距最近一条进度记录多久没动了；没记录（老快照/刚起）返回 null，不猜。</summary>
    internal static TimeSpan? SegmentStall(Segment segment, DateTime nowUtc)
    {
        if (segment.LastProgressUtc is not { } last) return null;
        var span = nowUtc - last;
        return span < TimeSpan.Zero ? TimeSpan.Zero : span;
    }

    /// <summary>文本进度条（10 格）。无色终端只靠它和百分比读进度，所以它本身不能省。</summary>
    internal static string ProgressBarText(double percent, int cells = 10)
    {
        var filled = (int)Math.Round(Math.Clamp(percent, 0, 100) / 100.0 * cells);
        return new string('#', filled) + new string('-', Math.Max(0, cells - filled));
    }

    /// <summary>
    /// 底部提示行（FR-6）：只列"此刻真能用的键"。全部终态时是汇总页的键，取消中时只有取消。
    /// 纯函数，自检按状态断言集合。
    /// </summary>
    internal static string BuildHintLine(bool noBatch, bool paused, bool canceling, bool hasFailed, bool running)
    {
        if (canceling) return "取消中…再按 F8 立即终止  ·  Ctrl+R 已处理  ·  Ctrl+L 日志";
        if (noBatch) return "Enter/F2 添加  ·  F6 模式  ·  F10 设置  ·  Ctrl+R 已处理  ·  Ctrl+L 日志  ·  F1 帮助  ·  F12 退出";
        if (paused) return "Space 继续  ·  F9 取消整批  ·  F10 设置  ·  Ctrl+R 已处理  ·  Ctrl+L 日志  ·  F1 帮助  ·  F12 退出";
        if (running) return "Space 暂停  ·  F8 停当前  ·  F9 取消整批" + (hasFailed ? "  ·  F3 重试失败" : "") + "  ·  Ctrl+R 已处理  ·  Ctrl+L 日志";
        return "Enter/F2 添加  ·  F5 开始（先预检）  ·  F6 模式  ·  F10 设置  ·  F4 清理"
               + (hasFailed ? "  ·  F3 重试失败" : "") + "  ·  Ctrl+R 已处理  ·  Ctrl+L 日志  ·  F12 退出";
    }

    /// <summary>汇总页正文（FR-8）。数字全部来自 Batch.Summarize，失败列表按段序取前 8 条。</summary>
    internal static string[] BuildSummaryPage(Batch batch, DateTime nowUtc)
    {
        var summary = batch.Summarize(nowUtc);
        var sourceBytes = batch.Segments.Sum(s => s.State == SegmentState.Completed ? s.SourceBytes ?? 0 : 0);
        var outputBytes = batch.Segments.Sum(s => s.State == SegmentState.Completed ? s.OutputBytes ?? 0 : 0);
        var ratio = sourceBytes > 0 ? outputBytes * 100.0 / sourceBytes : (double?)null;

        var lines = new List<string>
        {
            $"{batch.KindSummary()} · {batch.Settings.Mode}    用时 {FormatSpan(summary.Elapsed)}",
            $"成功 {summary.Ok}   跳过 {summary.Skipped}   失败 {summary.Failed}   取消 {summary.Cancelled}   中断 {summary.Interrupted}",
            sourceBytes > 0
                ? $"节省 {FormatBytes(summary.SavedBytes)}（原 {FormatBytes(sourceBytes)} → {FormatBytes(outputBytes)}" +
                  (ratio is { } r ? $"，{r:0}%）" : "）")
                : "节省 —（还没有双端字节数）"
        };

        var failures = batch.Segments
            .Where(s => s.State is SegmentState.Failed or SegmentState.Interrupted)
            .Take(8)
            .ToList();
        if (failures.Count > 0)
        {
            lines.Add("");
            lines.Add("失败");
            foreach (var segment in failures)
            {
                var reason = Shorten(segment.FailureReason ?? segment.Message, 60);
                lines.Add($"  {StateIcon(segment.State, UseAsciiIcons)} {segment.DisplayName}" +
                          (string.IsNullOrWhiteSpace(reason) ? "" : $"   {reason}"));
            }
            var more = batch.Segments.Count(s => s.State is SegmentState.Failed or SegmentState.Interrupted) - failures.Count;
            if (more > 0) lines.Add($"  … 另有 {more} 个");
        }

        lines.Add("");
        lines.Add("Enter 返回待命 · F3 重试失败 · Ctrl+L 打开日志目录 · Ctrl+Y 复制本页");
        return lines.ToArray();
    }

    /// <summary>
    /// V3.29.14：空闲时"当前"行的内容——最近结束的那个任务 + 本批累计节省。
    /// 抽成纯函数给自检断言，不用真跑界面。没有结束过的段时退回"无运行任务"。
    /// </summary>
    internal static string BuildLastDoneLine(Batch batch, DateTime nowUtc)
    {
        var last = batch.Segments
            .Where(s => s.FinishedUtc is not null)
            .OrderByDescending(s => s.FinishedUtc)
            .FirstOrDefault();
        if (last is null) return "当前：无运行任务";
        return $"最近完成：{last.DisplayName}  {BuildDoneDetails(last, batch, nowUtc)}";
    }

    /// <summary>
    /// V3.29.14：段一结束就往消息区追加一行——队列连着跑时"当前"行马上被下一个任务顶掉，
    /// 这一行才是能回看的完成记录：状态 · 耗时 · 压缩率 · 本批累计节省（跳过/失败带原因）。
    /// </summary>
    internal static string BuildDoneMessage(Segment segment, Batch batch, DateTime nowUtc) =>
        $"{SegmentStateText(segment)}：{segment.DisplayName}  {BuildDoneDetails(segment, batch, nowUtc)}";

    private static string FinishKey(Segment segment) =>
        string.Join("\u0001", segment.Inputs) + "\u0001" + (segment.FinishedUtc?.Ticks.ToString() ?? "");

    private static string BuildDoneDetails(Segment segment, Batch batch, DateTime nowUtc)
    {
        var parts = new List<string>();
        if (segment.Elapsed(nowUtc) is { } elapsed) parts.Add(FormatSpan(elapsed));
        if (segment.IsSkipped)
        {
            parts.Add(HumanizeSkipReason(segment));
        }
        else if (segment.RatioPercent is { } ratio)
        {
            parts.Add($"压缩率 {100 - ratio:0}%");
        }
        if (segment.State == SegmentState.Failed && !string.IsNullOrWhiteSpace(segment.FailureReason))
        {
            parts.Add(Shorten(segment.FailureReason, 40));
        }
        parts.Add($"本批总节省 {FormatBytes(batch.Summarize(nowUtc).SavedBytes)}");
        return string.Join(" · ", parts);
    }

    /// <summary>BuildLastDoneLine 用的状态词：完成 / 跳过 / 失败 / 取消 / 中断。</summary>
    private static string SegmentStateText(Segment segment)
    {
        if (segment.State == SegmentState.Completed) return segment.IsSkipped ? "跳过" : "完成";
        return segment.State switch
        {
            SegmentState.Skipped => "跳过",
            SegmentState.Failed => "失败",
            SegmentState.Cancelled => "取消",
            SegmentState.Interrupted => "中断",
            _ => "等待"
        };
    }

    /// <summary>
    /// V3.29.14：拖入/粘贴的路径先过一遍当前模式。目录一律收（由引擎按自己的候选表递归），
    /// 文件按扩展名判类型：不是当前模式的、不是媒体、本工具产物、路径不存在都分别计数，
    /// 让界面能说清"为什么只收了这几个"。抽成纯函数给自检断言。
    /// </summary>
    internal static List<string> SelectDropPaths(IEnumerable<string> paths, MediaKind modeKind,
        out int nonMedia, out int otherKind, out int missing)
    {
        nonMedia = 0; otherKind = 0; missing = 0;
        var accepted = new List<string>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var raw in paths)
        {
            if (string.IsNullOrWhiteSpace(raw)) continue;
            string full;
            try { full = Path.GetFullPath(raw.Trim().Trim('"')); }
            catch { missing++; continue; }
            if (!seen.Add(full)) continue;

            if (Directory.Exists(full)) { accepted.Add(full); continue; }
            if (!File.Exists(full)) { missing++; continue; }
            if (MediaKinds.IsToolOutput(full)) { nonMedia++; continue; }

            var kind = MediaKinds.Classify(full);
            if (kind == MediaKind.None) { nonMedia++; continue; }
            if (modeKind is not (MediaKind.None or MediaKind.Mixed) && kind != modeKind) { otherKind++; continue; }
            accepted.Add(full);
        }
        return accepted;
    }

    /// <summary>底部汇总：总耗时、成功/跳过/失败/取消/待处理与总数、总节省空间。</summary>
    /// <summary>
    /// 批次行尾的 GPU 采样摘要（V3.29.116 / V3.29.118）。没有成绩单时返回空串——这一行本来就是两行卡死的高度，
    /// 不能为了"没有数据"多占位。读数缺哪个就不写哪个：AMD 常只报 video 不报 videoencode，很多机器没温度探针。
    /// 编码引擎与通用 video 引擎分开展示：AMD 的 video 把解码也算在内，标成"编码"会误导。
    /// </summary>
    internal static string GpuSampleSuffix(GpuSampleSummary? sample)
    {
        if (sample is null || sample.SampleCount <= 0) return "";

        var parts = new List<string>();
        if (sample.PeakEncodePercent is { } encode) parts.Add($"编码 {encode:0.#}%");
        if (sample.PeakVideoPercent is { } video) parts.Add($"视频 {video:0.#}%");
        if (sample.PeakMemoryMb is { } mem) parts.Add($"显存 {mem / 1024:0.0} GB");
        if (sample.MaxTempC is { } temp) parts.Add($"{temp:0.#}℃");

        return parts.Count == 0
            ? $"    GPU {sample.SampleCount} 拍（无读数）"
            : $"    GPU {sample.SampleCount} 拍 / " + string.Join(" / ", parts);
    }

    internal static string BuildSummaryLine(BatchSummary summary)
    {
        var saved = summary.SavedBytes >= 0
            ? $"总节省 {FormatBytes(summary.SavedBytes)}"
            : $"总体积增加 {FormatBytes(-summary.SavedBytes)}";
        return $"耗时 {FormatSpan(summary.Elapsed)}    成功 {summary.Ok} · 跳过 {summary.Skipped} · " +
               $"失败 {summary.Failed} · 取消 {summary.Cancelled} · 待处理 {summary.Pending} / 共 {summary.Total}    {saved}";
    }

    /// <summary>
    /// 自检接缝（V3.29.56）：不起界面、不连管道，直接让宿主处理一行请求。
    /// 信封解析、各 op 的回执、未知版本的拒绝都靠它验，比起一个 TUI 再连管道稳。
    /// </summary>
    internal static string? HandlePipeLineForSelfTest(QueueService service, string line, CancellationToken ct) =>
        new PipeServerHost(service, _ => { }).HandleLine(line, ct);

    /// <summary>
    /// 自检接缝（V3.29.56）：把真的管道宿主起来（多实例 + 串行车道），让自检用真客户端连它。
    /// HandleLine 只能验"解析与回执"，验不了"4 个实例 + 一次扫描不挡住第二个客户端"。
    /// </summary>
    internal static Task StartPipeServerForSelfTest(QueueService service, string pipeName, CancellationToken ct) =>
        PipeServerLoop(pipeName, service, _ => { }, ct);

    private static string Shorten(string? text, int max)
    {
        if (string.IsNullOrWhiteSpace(text)) return "";
        var flat = text.Replace('\r', ' ').Replace('\n', ' ').Trim();
        return flat.Length <= max ? flat : flat[..max] + "…";
    }

    private static string FormatEta(double seconds)
    {
        if (seconds < 0) return "--";
        var span = TimeSpan.FromSeconds(seconds);
        return span.TotalHours >= 1 ? $"{(int)span.TotalHours}:{span:mm\\:ss}" : $"{span:mm\\:ss}";
    }

    /// <summary>
    /// 单连接读超时（V3.29.24，V3.29.56 收到 §4.3 的 5 秒）。以前 ReadLineAsync 只挂会话级 CT，
    /// 一个"连上但不发"的客户端就能永久占住管道实例，后续 fbe-queue add 全部失败。
    /// 5 秒远高于本机 CLI 写入一行 JSON 的时间，正常入队不会撞上。
    /// </summary>
    private static readonly TimeSpan PipeReadTimeout = TimeSpan.FromSeconds(5);

    /// <summary>单个请求的行长度上限（V3.29.56，§4.3 的 1 MiB）：粘贴超长路径列表也不该把内存读爆。</summary>
    private const int PipeMaxRequestChars = 1024 * 1024;

    private static Task PipeServerLoop(string pipeName, QueueService service, Action<string> log, CancellationToken ct) =>
        new PipeServerHost(service, log).RunAsync(pipeName, ct);

    /// <summary>
    /// 管道服务端（V3.29.56，§4.3）：<see cref="PipeProtocol.MaxInstances"/> 个并行监听实例，
    /// add 走一条串行车道（改默认设置 + 写快照必须串行），超出 <see cref="PipeProtocol.MaxAddQueueDepth"/>
    /// 直接回 busy。以前是单实例 + 同步处理：一次大目录扫描就能让后续所有 add 连不上。
    /// </summary>
    private sealed class PipeServerHost
    {
        private readonly QueueService _service;
        private readonly Action<string> _log;
        private readonly SemaphoreSlim _addLane = new(1, 1);
        private int _addWaiting;

        public PipeServerHost(QueueService service, Action<string> log)
        {
            _service = service;
            _log = log;
        }

        public async Task RunAsync(string pipeName, CancellationToken ct)
        {
            // 仅当前用户可连接（Windows）：以前用默认 DACL，本机任意进程都能提交路径，
            // 让 TUI 以当前用户权限去编码任意文件。
            var options = PipeOptions.Asynchronous;
            if (OperatingSystem.IsWindows()) options |= PipeOptions.CurrentUserOnly;

            var loops = new Task[PipeProtocol.MaxInstances];
            for (var i = 0; i < loops.Length; i++) loops[i] = AcceptLoopAsync(pipeName, options, ct);
            await Task.WhenAll(loops).ConfigureAwait(false);
        }

        private async Task AcceptLoopAsync(string pipeName, PipeOptions options, CancellationToken ct)
        {
            while (!ct.IsCancellationRequested)
            {
                try
                {
                    await using var server = new NamedPipeServerStream(pipeName, PipeDirection.InOut,
                        PipeProtocol.MaxInstances, PipeTransmissionMode.Byte, options);
                    await server.WaitForConnectionAsync(ct).ConfigureAwait(false);

                    var reader = new StreamReader(server, Encoding.UTF8);
                    var writer = new StreamWriter(server, new UTF8Encoding(false)) { AutoFlush = true };

                    var line = await ReadBoundedLineAsync(reader, PipeMaxRequestChars, PipeReadTimeout, ct).ConfigureAwait(false);
                    if (!string.IsNullOrWhiteSpace(line))
                    {
                        var reply = HandleLine(line, ct);
                        if (reply is not null) await writer.WriteLineAsync(reply).ConfigureAwait(false);
                    }

                    server.Disconnect();
                }
                catch (OperationCanceledException)
                {
                    break;
                }
                catch (TimeoutException)
                {
                    _log($"命名管道连接 {PipeReadTimeout.TotalSeconds:0} 秒内没有发来请求，已断开（不阻塞后续入队）。");
                }
                catch (InvalidDataException ex)
                {
                    _log($"命名管道请求被拒绝：{ex.Message}");
                }
                catch (Exception ex)
                {
                    _log($"命名管道异常：{ex.Message}");
                    try { await Task.Delay(500, ct).ConfigureAwait(false); } catch { break; }
                }
            }
        }

        /// <summary>
        /// 一行请求 → 一行回执。带 <c>v</c> 的走 v1 信封；没有 <c>v</c> 的按 V3.29.55 及更早的旧格式
        /// （纯文本路径或裸 QueueAddRequest）处理，并回旧结构——旧 CLI 连新 TUI 不会把回执读成"全拒绝"。
        /// </summary>
        internal string? HandleLine(string line, CancellationToken ct)
        {
            JsonDocument? doc = null;
            try { doc = JsonDocument.Parse(line); }
            catch (JsonException) { /* 纯文本路径：旧格式的兼容路径 */ }

            using (doc)
            {
                if (doc is not null && doc.RootElement.ValueKind == JsonValueKind.Object
                    && doc.RootElement.TryGetProperty("v", out var vEl) && vEl.ValueKind == JsonValueKind.Number)
                {
                    var version = vEl.GetInt32();
                    var id = StringField(doc.RootElement, "id");
                    var op = StringField(doc.RootElement, "op") ?? "";

                    if (version != PipeProtocol.Version)
                    {
                        return PipeProtocol.Serialize(PipeProtocol.Reply.Fail(id, op, "version-unsupported",
                            $"不支持的 IPC 协议版本 {version}；本程序说 v{PipeProtocol.Version}。请把两边换成同一个发布包。"));
                    }

                    var reply = op switch
                    {
                        "hello" => HandleHello(id),
                        "status" => HandleStatus(id),
                        "add" => HandleAdd(id, doc.RootElement, ct),
                        _ => PipeProtocol.Reply.Fail(id, op, "bad-request", $"未知操作：{op}；可选 hello / status / add。")
                    };
                    return PipeProtocol.Serialize(reply);
                }

                // 旧格式：结构体或纯文本路径，回旧结构。
                var legacy = HandleAddRequest(_service, line, ct);
                return JsonSerializer.Serialize(legacy, Program.PipeJson);
            }
        }

        private static string? StringField(JsonElement root, string name) =>
            root.TryGetProperty(name, out var el) && el.ValueKind == JsonValueKind.String ? el.GetString() : null;

        private PipeProtocol.Reply HandleHello(string? id)
        {
            var pack = _service.Runner.PackVersion;
            return new PipeProtocol.Reply
            {
                Id = id,
                Op = "hello",
                Ok = true,
                Code = "accepted",
                Message = $"fbe-queue {Program.AppVersion}（IPC v{PipeProtocol.Version}）",
                Data = new Dictionary<string, object?>
                {
                    ["protocol"] = PipeProtocol.Version,
                    // §4.6：hello 回包带两边版本，客户端不用自己再读 VERSION.txt。
                    ["queueVersion"] = Program.AppVersion,
                    ["engineVersion"] = pack?.RepoVersion,
                    ["packLevel"] = pack?.Level.ToString().ToLowerInvariant() ?? "unknown"
                }
            };
        }

        private PipeProtocol.Reply HandleStatus(string? id)
        {
            var view = _service.ViewSnapshot();
            var batch = view.CurrentBatch;
            var summary = batch?.Summarize(DateTime.UtcNow);
            return new PipeProtocol.Reply
            {
                Id = id,
                Op = "status",
                Ok = true,
                Code = "accepted",
                Message = "队列实例在运行。",
                Mode = view.Defaults.Mode,
                Data = new Dictionary<string, object?>
                {
                    ["paused"] = view.IsPaused,
                    ["locked"] = view.LockedMediaKind.ToString(),
                    ["running"] = view.Running?.Inputs.FirstOrDefault(),
                    ["batch"] = batch is null ? null : new Dictionary<string, object?>
                    {
                        ["id"] = batch.Id,
                        ["kind"] = batch.MediaKind.ToString(),
                        ["state"] = batch.State.ToString(),
                        ["total"] = summary?.Total ?? batch.Segments.Count,
                        ["done"] = summary?.Done ?? 0,
                        ["ok"] = summary?.Ok ?? 0,
                        ["skipped"] = summary?.Skipped ?? 0,
                        ["failed"] = summary?.Failed ?? 0,
                        ["pending"] = summary?.Pending ?? 0
                    }
                }
            };
        }

        private PipeProtocol.Reply HandleAdd(string? id, JsonElement root, CancellationToken ct)
        {
            // §4.3：add 进串行车道，队列深度上限 16；超了回 busy，client 按 2 退出、可重试。
            // 深度与等待都不设无限：一个卡住的导入不能把后续请求全拖死。
            var depth = Interlocked.Increment(ref _addWaiting);
            try
            {
                if (depth > PipeProtocol.MaxAddQueueDepth)
                {
                    return PipeProtocol.Reply.Fail(id, "add", "busy",
                        $"队列正忙（已排 {PipeProtocol.MaxAddQueueDepth} 个入队请求），本次未入队，请稍后重试。");
                }

                if (!_addLane.Wait(TimeSpan.FromSeconds(120)))
                {
                    return PipeProtocol.Reply.Fail(id, "add", "busy", "队列正忙（等待车道超过 120 秒），本次未入队，请稍后重试。");
                }

                try
                {
                    Program.QueueAddRequest? request = null;
                    if (root.TryGetProperty("request", out var reqEl) && reqEl.ValueKind == JsonValueKind.Object)
                    {
                        request = JsonSerializer.Deserialize<Program.QueueAddRequest>(reqEl.GetRawText(), Program.PipeJson);
                    }
                    // 也接受把 add 字段平铺在信封上：手写调试（echo 一行 JSON）时省一层缩进。
                    request ??= JsonSerializer.Deserialize<Program.QueueAddRequest>(root.GetRawText(), Program.PipeJson);
                    if (request is null)
                    {
                        return PipeProtocol.Reply.Fail(id, "add", "bad-request", "入队请求是空的。");
                    }

                    var legacy = HandleAddRequest(_service, request, ct);
                    var reply = PipeProtocol.FromLegacy(legacy, id);
                    return reply with
                    {
                        Ok = legacy.Success,
                        Message = string.IsNullOrWhiteSpace(legacy.Message) ? legacy.Error : legacy.Message
                    };
                }
                finally
                {
                    _addLane.Release();
                }
            }
            finally
            {
                Interlocked.Decrement(ref _addWaiting);
            }
        }
    }

    /// <summary>
    /// 读一行，带长度上限与单行超时（V3.29.24）。StreamReader.ReadLineAsync 既没有行长上限，
    /// 也只认会话级 CT；这里改成按块读并自己找换行。
    /// </summary>
    // internal 而不是 private：自检要直接喂一个"连上但不发"的管道来验证超时与行长上限，
    // 起一整个 TUI 只为测这两条不值得。
    internal static async Task<string?> ReadBoundedLineAsync(StreamReader reader, int maxChars, TimeSpan timeout, CancellationToken ct)
    {
        var builder = new StringBuilder();
        var buffer = new char[4096];
        while (true)
        {
            var read = await reader.ReadAsync(buffer.AsMemory(), ct).AsTask().WaitAsync(timeout, ct).ConfigureAwait(false);
            if (read <= 0) return builder.Length == 0 ? null : builder.ToString();
            for (var i = 0; i < read; i++)
            {
                if (buffer[i] == '\n') return builder.ToString().TrimEnd('\r');
                builder.Append(buffer[i]);
                if (builder.Length > maxChars)
                {
                    throw new InvalidDataException($"入队请求超过 {maxChars} 字符上限，已断开该连接。");
                }
            }
        }
    }

    /// <summary>
    /// 处理一条入队请求。单独抽出来是为了让自检能直接调用（不用起界面、不用真连管道）。
    /// V3.29.19 的契约：
    ///   1. 请求里的每一项覆盖（模式/输出方式/输出根/分块/顺序/音频兜底）都必须应用——以前只应用前三项；
    ///   2. 参数校验或应用失败时整批拒绝（Success=false），不能记一条日志后拿旧设置继续入队；
    ///   3. 回执带 Accepted/Rejected 与逐条拒绝原因，退出码由调用方按它算。
    /// 非 JSON 请求仍按纯文本路径收下（老客户端/手工 echo 的兼容路径）。
    /// </summary>
    internal static Program.QueueAddResponse HandleAddRequest(QueueService service, string line, CancellationToken cancellationToken)
    {
        Program.QueueAddRequest request;
        try
        {
            request = JsonSerializer.Deserialize<Program.QueueAddRequest>(line, Program.PipeJson)
                      ?? throw new JsonException("空请求");
        }
        catch (JsonException)
        {
            request = new Program.QueueAddRequest(MediaKinds.SplitInputLine(line).ToArray(), null, null, null,
                null, false, null, null, false, false);
        }

        return HandleAddRequest(service, request, cancellationToken);
    }

    /// <summary>
    /// 已经解析成对象的入口（V3.29.56：IPC v1 的 <c>request</c> 直接交到这里，不再序列化一遍）。
    /// </summary>
    internal static Program.QueueAddResponse HandleAddRequest(QueueService service, Program.QueueAddRequest request,
        CancellationToken cancellationToken)
    {
        var paths = (request.Paths ?? Array.Empty<string>()).Where(p => !string.IsNullOrWhiteSpace(p)).ToList();
        if (paths.Count == 0)
        {
            return Program.QueueAddResponse.Fail("入队请求里没有路径。");
        }

        // 先校验再应用：拼错的模式/顺序/兜底值静默忽略，比直接报错难查得多。
        if (request.Mode is not null && Modes.Find(request.Mode) is null)
        {
            return Program.QueueAddResponse.Fail($"未知模式：{request.Mode}；可选 {Modes.Ids}。");
        }
        if (request.ChunkSize is < 1 or > 500)
        {
            return Program.QueueAddResponse.Fail($"--chunk-size 必须是 1~500 的整数（收到 {request.ChunkSize}）。");
        }
        if (request.Order is not null && request.Order is not ("video-first" or "as-added"))
        {
            return Program.QueueAddResponse.Fail($"未知顺序策略：{request.Order}；可选 video-first / as-added。");
        }
        if (request.AudioFallback is not null && request.AudioFallback is not ("off" or "reencode"))
        {
            return Program.QueueAddResponse.Fail($"未知音频兜底取值：{request.AudioFallback}；可选 off / reencode。");
        }
        if (!string.IsNullOrWhiteSpace(request.Output)
            && string.Equals(request.OutputMode, "source", StringComparison.OrdinalIgnoreCase))
        {
            return Program.QueueAddResponse.Fail("--out 与 --here 只能选一个：要么指定输出根，要么输出到源目录（产物另起名）。");
        }

        try
        {
            Program.ApplyOverrides(service, request.Mode, request.Output, request.ChunkSize, request.OutputMode,
                request.Order, request.AudioFallback);
        }
        catch (Exception ex)
        {
            return Program.QueueAddResponse.Fail($"应用本次参数失败，整批未入队：{ex.Message}");
        }

        // V3.29.56：--manifest-dir 现在能跟着信封过来。切目录会改写历史链并落盘，所以只在这里
        // （串行车道内、参数校验之后、真正入队之前）做；失败就整批不入队，不静默沿用旧目录。
        if (!string.IsNullOrWhiteSpace(request.ManifestDir)
            && !service.SetManifestDirectory(request.ManifestDir, out var manifestError))
        {
            return Program.QueueAddResponse.Fail(manifestError);
        }

        // 与 CLI 本机入队同口径：还没选输出方式时不把文件塞进一个派发不出去的批次。
        if (OutputSettings.NeedsDecision(service.ViewSnapshot().Defaults))
        {
            return Program.QueueAddResponse.Fail(
                "还没选输出方式：加 --out <目录>（镜像到指定目录）或 --here（输出到源目录、产物另起名）后重试。");
        }

        AddOutcome outcome;
        try
        {
            // 传 ct：界面关闭时这次扫描必须能被取消，否则关闭序列要白等一次完整的大目录扫描。
            // V3.29.107：--gpu-util-* 跟着请求体过来，和 CLI 本机入队走同一条一次性覆盖。
            // V3.29.109：--thermal-* 同样；它的自洽检查（阈值/回差）必须在这里先做，
            // 否则要等派发时引擎 throw，整批已经建好了。
            if (request.Thermal is { IsEmpty: false }
                && request.Thermal.Problem(service.ViewSnapshot().Defaults) is { } thermalProblem)
            {
                return Program.QueueAddResponse.Fail(thermalProblem);
            }
            outcome = service.Add(paths, settings: Program.OneShotOverrides(service, request.Overwrite, request.ReplaceUntracked, request.GpuUtil, request.Thermal),
                forceUnstable: request.ForceUnstable, cancellationToken: cancellationToken);
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (Exception ex)
        {
            return Program.QueueAddResponse.Fail($"入队失败：{ex.Message}");
        }

        var errors = outcome.Import.Rejected
            .Select(r => $"{r.Path}：{r.Message}")
            .ToArray();
        return new Program.QueueAddResponse(
            Success: true,
            Error: null,
            AcceptedCount: outcome.AcceptedCount,
            RejectedCount: outcome.Import.Rejected.Count,
            BatchCreated: outcome.BatchCreated,
            Appended: outcome.Appended,
            NeedsMixedConfirmation: outcome.NeedsMixedConfirmation,
            Message: outcome.Message,
            Errors: errors);
    }
}
