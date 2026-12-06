using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Fbe.Queue.Core;

/// <summary>
/// 队列持久化：queue-v1.json 原子快照 + queue-events.jsonl 追加事件。
/// 只写 StateLocation（默认 %LOCALAPPDATA%\FFmpegBatchEncoder\queue），绝不写源目录。
/// </summary>
public sealed class QueueStore
{
    private readonly object _gate = new();

    public string StateDir { get; }
    public string SnapshotPath => Path.Combine(StateDir, "queue-v1.json");
    public string BackupPath => SnapshotPath + ".bak";
    public string EventsPath => Path.Combine(StateDir, "queue-events.jsonl");
    /// <summary>轮转出来的上一份事件日志（最多保留这一份，见 <see cref="EventsRotateBytes"/>）。</summary>
    public string RotatedEventsPath => Path.Combine(StateDir, "queue-events.1.jsonl");
    public string JobsDir => Path.Combine(StateDir, "jobs");

    /// <summary>
    /// 事件日志单个文件的上限（V3.25.2）。超过就把当前文件改名成 queue-events.1.jsonl（覆盖旧的），
    /// 于是磁盘上最多两个文件、总量有界；批次历史的清理由 Retention 负责，这里是事件流那头。
    /// </summary>
    public const long EventsRotateBytes = 8L * 1024 * 1024;

    public static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
        Converters = { new JsonStringEnumConverter() },
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    public QueueStore(string stateDir)
    {
        StateDir = Path.GetFullPath(stateDir);
        Directory.CreateDirectory(StateDir);
        Directory.CreateDirectory(JobsDir);
    }

    public static string DefaultStateDir => Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "FFmpegBatchEncoder", "queue");

    public QueueSnapshot Load()
    {
        lock (_gate)
        {
            foreach (var candidate in new[] { SnapshotPath, BackupPath })
            {
                if (!File.Exists(candidate)) continue;
                try
                {
                    var json = File.ReadAllText(candidate, Encoding.UTF8);
                    var snapshot = JsonSerializer.Deserialize<QueueSnapshot>(json, JsonOptions);
                    if (snapshot is not null) return snapshot;

                    // 反序列化成功但内容为 null：按损坏处理，退到 .bak
                    QuarantineLocked(candidate, "快照内容为 null");
                }
                catch (Exception ex) when (ex is JsonException or NotSupportedException or InvalidOperationException)
                {
                    // 坏快照不静默丢弃：改名留证，再退到 .bak
                    QuarantineLocked(candidate, ex.Message);
                }
                // 其余异常（UnauthorizedAccess / IOException / 安全策略）**不**当成"队列是空的"：
                // 那会让程序拿一份空快照覆盖掉真实队列。交给调用方明确报错（V3.29.13）。
            }

            return new QueueSnapshot();
        }
    }

    /// <summary>把读不动的快照改名留证并记一条事件；改名失败也不能盖住原始异常。</summary>
    private void QuarantineLocked(string candidate, string error)
    {
        var quarantine = candidate + ".corrupt-" + DateTime.UtcNow.ToString("yyyyMMddHHmmss");
        try { File.Move(candidate, quarantine, true); } catch { /* 尽力而为 */ }
        AppendEventLocked("snapshot-corrupt", new { path = candidate, error });
    }

    public void Save(QueueSnapshot snapshot)
    {
        lock (_gate)
        {
            snapshot.SavedUtc = DateTime.UtcNow;
            var tmp = SnapshotPath + ".tmp";
            var json = JsonSerializer.Serialize(snapshot, JsonOptions);
            // 先把内容刷到磁盘再改名：File.Replace 只保证换名原子，掉电后 queue-v1.json 可能是
            // 空文件或半截内容，Load 会隔离它并退到上一份 .bak，最近的进度就丢了。
            using (var stream = new FileStream(tmp, FileMode.Create, FileAccess.Write, FileShare.None))
            using (var writer = new StreamWriter(stream, new UTF8Encoding(false)))
            {
                writer.Write(json);
                writer.Flush();
                stream.Flush(flushToDisk: true);
            }

            if (File.Exists(SnapshotPath))
            {
                // Replace = 原子替换并把旧文件留成 .bak
                File.Replace(tmp, SnapshotPath, BackupPath, ignoreMetadataErrors: true);
            }
            else
            {
                File.Move(tmp, SnapshotPath);
            }
        }
    }

    public void AppendEvent(string type, object payload) => AppendEventLocked(type, payload);

    /// <summary>超过上限就把当前事件日志轮转成 .1（覆盖上一份），保证事件流不会无限长大。</summary>
    private void RotateEventsIfNeededLocked()
    {
        try
        {
            var info = new FileInfo(EventsPath);
            if (!info.Exists || info.Length < EventsRotateBytes) return;
            File.Move(EventsPath, RotatedEventsPath, overwrite: true);
        }
        catch
        {
            // 轮转失败不影响主流程：继续往原文件追加（下次再试）
        }
    }

    private void AppendEventLocked(string type, object payload)
    {
        lock (_gate)
        {
            RotateEventsIfNeededLocked();
            var line = JsonSerializer.Serialize(new
            {
                timestampUtc = DateTime.UtcNow.ToString("O"),
                type,
                payload
            }, JsonOptions);
            try
            {
                File.AppendAllText(EventsPath, line + Environment.NewLine, new UTF8Encoding(false));
            }
            catch
            {
                // 事件日志写失败不影响队列主流程（与引擎 progress 写失败降级同理）
            }
        }
    }
}
