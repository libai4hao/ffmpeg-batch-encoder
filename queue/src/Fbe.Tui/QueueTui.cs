using System.IO.Pipes;
using System.Text;
using System.Text.Json;
using Fbe.Queue.Core;
using Terminal.Gui.App;
using Terminal.Gui.Input;
using Terminal.Gui.ViewBase;
using Terminal.Gui.Views;

namespace Fbe.Tui;

/// <summary>
/// TUI 队列前端（Terminal.Gui）。顶部常显类型锁，避免"为什么加不进去"。
/// 入队入口：按 a 输入/粘贴路径；把文件或文件夹拖到终端窗口，终端会粘贴路径，回车即入队。
/// </summary>
public static class QueueTui
{
    public static int Run(string stateDir, string repoRoot, string logDir, int? chunkSize = null,
        string? mode = null, string? output = null, string? outputMode = null)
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
        using var service = new QueueService(store, repoRoot, logDir);
        // 模式/输出根/分块大小只影响之后新建的批次（设置在入队时锁定），改默认值不会动正在跑的批次。
        Program.ApplyOverrides(service, mode, output, chunkSize, outputMode);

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

        Application.Init();
        try
        {
            // 状态目录写进标题：多开/换 --state-dir 时能一眼看出在看哪个队列。
            var win = new Window { Title = $"FFmpeg Batch Queue — 状态 {stateDir}" };

            var status = new Label { X = 1, Y = 0, Width = Dim.Fill(1), Text = "" };
            var current = new Label { X = 1, Y = 1, Width = Dim.Fill(1), Text = "" };
            var bar = new ProgressBar { X = 1, Y = 2, Width = Dim.Fill(1), Height = 1, Fraction = 0f };
            var list = new ListView { X = 1, Y = 3, Width = Dim.Fill(1), Height = Dim.Fill(8), CanFocus = false };

            var batchInfo = new Label { X = 1, Y = Pos.AnchorEnd(7), Width = Dim.Fill(1), Text = "" };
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

            var hint = new Label
            {
                X = 1,
                Y = Pos.AnchorEnd(1),
                Width = Dim.Fill(1),
                Text = "[Enter/F2] 添加  [F6] 模式  [F10] 输出方式  [F5] 开始  [F7] 暂停/继续  [F8] 取消当前  [F9] 取消整批  [F3] 重试  [F4] 清理  [F12] 退出"
            };

            win.Add(status, current, bar, list, batchInfo, messageBox, inputLabel, input, pickerLabel, pickerList, hint);

            var lastListSignature = "";

            void Refresh()
            {
                var batch = service.CurrentBatch;
                var segments = service.SegmentsSnapshot();
                var locked = service.LockedMediaKind;
                var paused = service.IsPaused;

                var lockText = locked == MediaKind.None ? "锁：无（Idle）" : $"锁：{MediaKinds.KindLabel(locked)}";
                var stateText = batch is null
                    ? "队列为空"
                    : $"{MediaKinds.KindLabel(batch.MediaKind)}批次 {StateLabel(batch.State, paused)}";
                var defaults = service.Defaults;
                var modeLabel = Modes.Find(defaults.Mode)?.Label ?? "未设置";
                var outputLabel = Program.OutputModeText(defaults);
                status.Text = $"状态：{stateText}    {lockText}    模式 {modeLabel}    输出 {outputLabel}    " +
                              $"段数 {segments.Length}    已暂停：{(paused ? "是" : "否")}";

                var running = service.RunningSegment;
                if (running is null)
                {
                    current.Text = "当前：无运行任务";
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
                    var lines = new List<string>(segments.Length);
                    foreach (var segment in segments)
                    {
                        var extra = segment.State switch
                        {
                            SegmentState.Running => $"{segment.Percent:0.0}% {segment.Stage}",
                            SegmentState.Completed => "完成",
                            SegmentState.Failed => $"失败 exit={segment.ExitCode}",
                            SegmentState.Cancelled => "已取消",
                            SegmentState.Interrupted => "中断（未确认完成）",
                            _ => "等待"
                        };
                        lines.Add($"[{StateIcon(segment.State)}] {segment.DisplayName}  {extra}");
                    }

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
                        ? "源文件旁"
                        : (string.IsNullOrWhiteSpace(s.OutputRoot) ? "(未设置输出根)" : s.OutputRoot);
                    int Count(SegmentState state) => segments.Count(x => x.State == state);
                    batchInfo.Text =
                        $"批次：{MediaKinds.KindLabel(batch.MediaKind)} / {ProfileText(batch)} / 输出 {output} / 已追加 {batch.AppendedCount}    " +
                        $"完成 {Count(SegmentState.Completed)} · 失败 {Count(SegmentState.Failed)} · " +
                        $"取消 {Count(SegmentState.Cancelled)} · 中断 {Count(SegmentState.Interrupted)} · " +
                        $"等待 {Count(SegmentState.Pending)}";
                }
                else
                {
                    if (lastListSignature.Length > 0)
                    {
                        lastListSignature = "";
                        list.Source = new ListWrapper<string>(new System.Collections.ObjectModel.ObservableCollection<string>());
                    }
                    batchInfo.Text = "批次：无（Enter/F2 添加文件或文件夹；F6 换模式；F10 设输出目录；可把文件拖到本窗口粘贴路径）";
                }

                string[] recent;
                lock (messages)
                {
                    recent = messages.TakeLast(4).ToArray();
                }
                messageBox.Text = string.Join("\n", recent);
            }

            // 同一行输入框两用：add = 入队路径；output = 设置输出根。靠 purpose 区分，避免再堆一套控件。
            var inputPurpose = "add";

            void ShowInput(string purpose)
            {
                inputPurpose = purpose;
                inputLabel.Text = purpose == "output" ? "输出目录：" : "路径：";
                inputLabel.X = 1;
                input.X = purpose == "output" ? 13 : 7;
                inputLabel.Visible = true;
                input.Visible = true;
                input.Text = purpose == "output"
                    ? (string.IsNullOrWhiteSpace(service.Defaults.OutputRoot) ? "" : service.Defaults.OutputRoot)
                    : "";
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

            bool NeedsOutputRoot() =>
                string.Equals(service.Defaults.OutputMode, "external", StringComparison.OrdinalIgnoreCase)
                && string.IsNullOrWhiteSpace(service.Defaults.OutputRoot);

            // ---------------- 选择面板（模式 / 输出方式） ----------------
            var pickerPurpose = "";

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
                var current = Modes.Find(service.Defaults.Mode) is { } preset ? Modes.All.ToList().IndexOf(preset) : -1;
                OpenPicker("mode", "模式（干什么）：", items, current < 0 ? 0 : current);
            }

            void OpenOutputPicker()
            {
                var items = new[]
                {
                    "1. 源文件旁（同目录、换文件名，绝不覆盖源）",
                    "2. 指定目录…（产物镜像到输出根）",
                    "3. 取消"
                };
                var selected = string.Equals(service.Defaults.OutputMode, "source", StringComparison.OrdinalIgnoreCase) ? 0 : 1;
                OpenPicker("output", "输出方式（产物放哪）：", items, selected);
            }

            void ApplyPicker()
            {
                var purpose = pickerPurpose;
                var index = pickerList.SelectedItem ?? -1;

                if (purpose == "mode")
                {
                    if (index < 0 || index >= Modes.All.Count) { ClosePicker(); return; }
                    var preset = Modes.All[index];
                    service.UpdateDefaults(d => preset.Apply(d));
                    PushMessage($"模式 → {preset.Label}（{preset.Summary}）" +
                                (service.CurrentBatch is null ? "" : "；当前批次设置已锁定，只影响之后新建的批次"));
                    ClosePicker();
                    // 第二步：模式定了但还没说产物放哪，直接接着问，省掉"按 F5 才发现在派发时报错"
                    if (NeedsOutputRoot()) OpenOutputPicker();
                    return;
                }

                if (purpose == "output")
                {
                    if (index == 0)
                    {
                        service.UpdateDefaults(d => d.OutputMode = "source");
                        PushMessage("输出方式 → 源文件旁（同目录、换文件名，不覆盖源）");
                        ClosePicker();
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
                }
            }

            bool HandlePickerKey(Key key)
            {
                if (!pickerList.Visible) return false;
                if (key.Equals(Key.Esc)) { ClosePicker(); return true; }
                if (key.Equals(Key.Enter) || key.AsRune.Value is '\r' or '\n') { ApplyPicker(); return true; }
                var digit = key.AsRune.Value;
                if (digit is >= '1' and <= '9')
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

            /// <summary>开始前拦住"没输出根"：引擎会在派发那一刻抛错，那时用户只看到失败段。</summary>
            void StartIfReady()
            {
                if (pickerList.Visible) return;   // 面板的键处理会再调进来，别重复弹

                var batch = service.CurrentBatch;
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

                if (NeedsOutputRoot())
                {
                    PushMessage("还没说产物放哪：选「源文件旁」或「指定目录」（F10），再按 F5。");
                    OpenOutputPicker();
                    return;
                }

                service.Start();
                PushMessage($"开始派发：{pending} 个待处理段。");
                Refresh();
            }

            void SubmitInput()
            {
                var text = input.Text?.ToString() ?? "";
                var purpose = inputPurpose;
                HideInput();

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
                    service.UpdateDefaults(d =>
                    {
                        d.OutputMode = "external";
                        d.OutputRoot = full;
                    });
                    PushMessage($"输出根 → {full}");
                    Refresh();
                    return;
                }

                var paths = MediaKinds.SplitInputLine(text);
                if (paths.Count == 0)
                {
                    PushMessage("未输入路径。");
                    return;
                }
                service.Add(paths);
                Refresh();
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

            win.KeyDown += (_, key) =>
            {
                // 输入行开着时，过去是一律 return：于是「路径：」框还在屏幕上按 F5 就完全没反应
                // （用户看到的就是"按 F5 不动"）。改成：功能键照常生效，F5 顺便把已输入的路径提交掉。
                if (input.Visible)
                {
                    if (!IsFunctionKey(key)) return;
                    if (key.Equals(Key.F5))
                    {
                        SubmitInput();
                        StartIfReady();
                        key.Handled = true;
                        return;
                    }
                    HideInput();
                }

                // 选择面板开着时，功能键不许穿透去触发开始/取消
                if (pickerList.Visible)
                {
                    if (HandlePickerKey(key))
                    {
                        key.Handled = true;
                        return;
                    }
                    // F5 = 确认当前这一项再继续；其它功能键先收起面板再照常执行
                    if (key.Equals(Key.F5))
                    {
                        ApplyPicker();
                        StartIfReady();
                        key.Handled = true;
                        return;
                    }
                    ClosePicker();
                }

                // 先判功能键/回车：中文输入法激活时单字母会被输入法拦截，功能键不会。
                if (key.Equals(Key.Enter) || key.Equals(Key.F2)) { ShowInput("add"); return; }
                if (key.Equals(Key.F6)) { OpenModePicker(); return; }
                if (key.Equals(Key.F10)) { OpenOutputPicker(); return; }
                if (key.Equals(Key.F5)) { StartIfReady(); return; }
                if (key.Equals(Key.F7)) { if (service.IsPaused) service.Start(); else service.Pause(); return; }
                if (key.Equals(Key.F8)) { service.CancelCurrent(); return; }
                if (key.Equals(Key.F9)) { service.CancelBatch(); return; }
                if (key.Equals(Key.F3)) { service.RetryFailed(); return; }
                if (key.Equals(Key.F4)) { service.ClearFinished(); return; }
                if (key.Equals(Key.F12)) { Application.RequestStop(win); return; }

                var ch = key.AsRune.Value;
                switch (ch)
                {
                    case 'a':
                    case 'A':
                        ShowInput("add");
                        break;
                    case 'm':
                    case 'M':
                        OpenModePicker();
                        break;
                    case 'o':
                    case 'O':
                        OpenOutputPicker();
                        break;
                    case 's':
                    case 'S':
                        StartIfReady();
                        break;
                    case 'p':
                    case 'P':
                        if (service.IsPaused) service.Start(); else service.Pause();
                        break;
                    case 'c':
                        service.CancelCurrent();
                        break;
                    case 'C':
                        service.CancelBatch();
                        break;
                    case 'r':
                    case 'R':
                        service.RetryFailed();
                        break;
                    case 'x':
                    case 'X':
                        service.ClearFinished();
                        break;
                    case 'q':
                    case 'Q':
                        Application.RequestStop(win);
                        break;
                }
            };

            var startupPrompted = false;
            Application.AddTimeout(TimeSpan.FromMilliseconds(500), () =>
            {
                Refresh();
                if (!startupPrompted)
                {
                    startupPrompted = true;
                    // 首次启动按"模式 → 输出方式"两步问，问完直接 Enter 加文件就能跑
                    if (string.IsNullOrWhiteSpace(service.Defaults.Mode))
                    {
                        PushMessage("第一次用：先选模式（↑↓ + Enter，Esc 跳过）。");
                        OpenModePicker();
                    }
                    else if (NeedsOutputRoot())
                    {
                        PushMessage("还没说产物放哪：选「源文件旁」或「指定目录」。");
                        OpenOutputPicker();
                    }
                }
                return true;
            });

            Refresh();
            Application.Run(win);
        }
        finally
        {
            Application.Shutdown();
            pipeCts.Cancel();
            try { pipeTask.Wait(TimeSpan.FromSeconds(2)); } catch { /* 忽略 */ }
            mutex.Dispose();
        }

        return 0;
    }

    /// <summary>F1–F12。输入行开着时只有功能键还要能被窗口接住（字母必须留给输入框）。</summary>
    private static bool IsFunctionKey(Key key) =>
        key.Equals(Key.F1) || key.Equals(Key.F2) || key.Equals(Key.F3) || key.Equals(Key.F4)
        || key.Equals(Key.F5) || key.Equals(Key.F6) || key.Equals(Key.F7) || key.Equals(Key.F8)
        || key.Equals(Key.F9) || key.Equals(Key.F10) || key.Equals(Key.F11) || key.Equals(Key.F12);

    private static string ProfileText(Batch batch) => batch.MediaKind switch    {
        MediaKind.Video => batch.Settings.VideoProfile,
        MediaKind.Image => $"{batch.Settings.ImageProfile}/{batch.Settings.ImageTargetFormat}",
        MediaKind.Audio => batch.Settings.AudioPreset,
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

    private static string StateIcon(SegmentState state) => state switch
    {
        SegmentState.Pending => "…",
        SegmentState.Running => "▶",
        SegmentState.Completed => "✓",
        SegmentState.Failed => "✗",
        SegmentState.Cancelled => "■",
        SegmentState.Interrupted => "!",
        _ => "?"
    };

    private static string FormatEta(double seconds)
    {
        if (seconds < 0) return "--";
        var span = TimeSpan.FromSeconds(seconds);
        return span.TotalHours >= 1 ? $"{(int)span.TotalHours}:{span:mm\\:ss}" : $"{span:mm\\:ss}";
    }

    private static async Task PipeServerLoop(string pipeName, QueueService service, Action<string> log, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            try
            {
                using var server = new NamedPipeServerStream(pipeName, PipeDirection.InOut, 1, PipeTransmissionMode.Byte, PipeOptions.Asynchronous);
                await server.WaitForConnectionAsync(ct).ConfigureAwait(false);

                var reader = new StreamReader(server, Encoding.UTF8);
                var writer = new StreamWriter(server, new UTF8Encoding(false)) { AutoFlush = true };

                var line = await reader.ReadLineAsync(ct).ConfigureAwait(false);
                if (!string.IsNullOrWhiteSpace(line))
                {
                    var paths = new List<string>();
                    string? mode = null;
                    string? output = null;
                    string? outputMode = null;
                    try
                    {
                        using var doc = JsonDocument.Parse(line);
                        if (doc.RootElement.TryGetProperty("paths", out var arr) && arr.ValueKind == JsonValueKind.Array)
                        {
                            foreach (var item in arr.EnumerateArray())
                            {
                                var value = item.GetString();
                                if (!string.IsNullOrWhiteSpace(value)) paths.Add(value);
                            }
                        }
                        // 命令行带 --mode / --output 时由持有队列的实例写默认设置：单写入者约定不能破。
                        if (doc.RootElement.TryGetProperty("mode", out var modeElement) && modeElement.ValueKind == JsonValueKind.String)
                        {
                            mode = modeElement.GetString();
                        }
                        if (doc.RootElement.TryGetProperty("output", out var outputElement) && outputElement.ValueKind == JsonValueKind.String)
                        {
                            output = outputElement.GetString();
                        }
                        if (doc.RootElement.TryGetProperty("outputMode", out var outputModeElement) && outputModeElement.ValueKind == JsonValueKind.String)
                        {
                            outputMode = outputModeElement.GetString();
                        }
                    }
                    catch
                    {
                        // 非 JSON 请求按纯文本路径处理
                        paths.AddRange(MediaKinds.SplitInputLine(line));
                    }

                    if (mode is not null || output is not null || outputMode is not null)
                    {
                        try
                        {
                            Program.ApplyOverrides(service, mode, output, null, outputMode);
                        }
                        catch (Exception ex)
                        {
                            log($"应用 --mode/--out/--here 失败：{ex.Message}");
                        }
                    }

                    var outcome = service.Add(paths);
                    await writer.WriteLineAsync(outcome.Message.Replace("\n", " | ")).ConfigureAwait(false);
                }

                server.Disconnect();
            }
            catch (OperationCanceledException)
            {
                break;
            }
            catch (Exception ex)
            {
                log($"命名管道异常：{ex.Message}");
                try { await Task.Delay(500, ct).ConfigureAwait(false); } catch { break; }
            }
        }
    }
}
