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
    public static int Run(string stateDir, string repoRoot, string logDir, int? chunkSize = null)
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
        // 分块大小只影响之后新建的批次（设置在入队时锁定），改默认值不会动正在跑的批次。
        if (chunkSize is > 0) service.UpdateDefaults(d => d.ChunkSize = chunkSize.Value);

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
            var win = new Window { Title = "FFmpeg Batch Queue" };

            var status = new Label { X = 1, Y = 0, Width = Dim.Fill(1), Text = "" };
            var current = new Label { X = 1, Y = 1, Width = Dim.Fill(1), Text = "" };
            var bar = new ProgressBar { X = 1, Y = 2, Width = Dim.Fill(1), Height = 1, Fraction = 0f };
            var list = new ListView { X = 1, Y = 3, Width = Dim.Fill(1), Height = Dim.Fill(8), CanFocus = false };

            var batchInfo = new Label { X = 1, Y = Pos.AnchorEnd(7), Width = Dim.Fill(1), Text = "" };
            var messageBox = new Label { X = 1, Y = Pos.AnchorEnd(6), Width = Dim.Fill(1), Height = 4, Text = "" };

            var inputLabel = new Label { X = 1, Y = Pos.AnchorEnd(2), Text = "路径：", Visible = false };
            var input = new TextField { X = 7, Y = Pos.AnchorEnd(2), Width = Dim.Fill(1), Visible = false };
            var hint = new Label
            {
                X = 1,
                Y = Pos.AnchorEnd(1),
                Width = Dim.Fill(1),
                Text = "[Enter/F2] 添加  [F5] 开始  [F7] 暂停/继续  [F8] 取消当前  [F9] 取消整批  [F3] 重试  [F4] 清理  [F12] 退出   （英文输入下 a s p c C r x q 同样可用）"
            };

            win.Add(status, current, bar, list, batchInfo, messageBox, inputLabel, input, hint);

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
                status.Text = $"状态：{stateText}    {lockText}    段数 {segments.Length}    已暂停：{(paused ? "是" : "否")}";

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
                    batchInfo.Text = "批次：无（按 Enter 或 F2 添加文件或文件夹；把文件拖到本窗口可粘贴路径）";
                }

                string[] recent;
                lock (messages)
                {
                    recent = messages.TakeLast(4).ToArray();
                }
                messageBox.Text = string.Join("\n", recent);
            }

            void ShowInput()
            {
                inputLabel.Visible = true;
                input.Visible = true;
                input.Text = "";
                input.SetFocus();
            }

            void HideInput()
            {
                inputLabel.Visible = false;
                input.Visible = false;
                input.Text = "";
                win.SetFocus();
            }

            void SubmitInput()
            {
                var paths = MediaKinds.SplitInputLine(input.Text ?? "");
                HideInput();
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
                if (input.Visible) return;

                // 先判功能键/回车：中文输入法激活时单字母会被输入法拦截，功能键不会。
                if (key.Equals(Key.Enter) || key.Equals(Key.F2)) { ShowInput(); return; }
                if (key.Equals(Key.F5)) { service.Start(); return; }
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
                        ShowInput();
                        break;
                    case 's':
                    case 'S':
                        service.Start();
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

            Application.AddTimeout(TimeSpan.FromMilliseconds(500), () =>
            {
                Refresh();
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

    private static string ProfileText(Batch batch) => batch.MediaKind switch
    {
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
                    }
                    catch
                    {
                        // 非 JSON 请求按纯文本路径处理
                        paths.AddRange(MediaKinds.SplitInputLine(line));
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
