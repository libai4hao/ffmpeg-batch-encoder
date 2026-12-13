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

    /// <summary>
    /// 本程序支持的快照版本（V3.29.23）。读到的版本更高时拒绝加载（<see cref="QueueSchemaTooNewException"/>），
    /// 更低时先迁移再加载；不用 "1" 字面量，<see cref="QueueSnapshot.SchemaVersion"/> 的默认值也取这里。
    /// </summary>
    public const int CurrentSchemaVersion = 1;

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

    /// <summary>
    /// 单个快照文件的大小上限（V3.29.24）。正常快照是几十 KB；读到几十 MB 的文件只可能是写坏的
    /// 巨型 JSON，一次性 ReadAllText 会把它整个读进内存。超限按损坏处理（隔离 + 退 .bak）。
    /// </summary>
    public const long MaxSnapshotBytes = 64L * 1024 * 1024;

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
                    var length = new FileInfo(candidate).Length;
                    if (length > MaxSnapshotBytes)
                    {
                        QuarantineLocked(candidate, $"快照文件过大（{length} 字节，上限 {MaxSnapshotBytes}）");
                        continue;
                    }
                    var json = File.ReadAllText(candidate, Encoding.UTF8);
                    var snapshot = JsonSerializer.Deserialize<QueueSnapshot>(json, JsonOptions);
                    if (snapshot is not null)
                    {
                        // V3.29.24："能解析"不等于"合法"。显式 null 的集合、越界整数枚举都会被
                        // System.Text.Json 照单全收，随后 History.Count / foreach(Segments) 直接 NRE，
                        // 或让未知状态在 switch 里落成 Pending。归一化 + 校验失败一律当损坏处理。
                        NormalizeAndValidate(snapshot);
                        // V3.29.23：版本高于当前就拒绝，不退 .bak、不当空队列——那会把真实队列
                        // 降级成"什么都没了"。低版本先迁移再返回（迁移前的文件由 Save 的 Replace 留成 .bak）。
                        // 0 / 负数 = 文件里没写版本（旧格式），同样走迁移而不是当成当前版。
                        if (snapshot.SchemaVersion > CurrentSchemaVersion)
                        {
                            throw new QueueSchemaTooNewException(snapshot.SchemaVersion, CurrentSchemaVersion, candidate);
                        }
                        if (snapshot.SchemaVersion < CurrentSchemaVersion)
                        {
                            MigrateLocked(snapshot, candidate);
                        }
                        return snapshot;
                    }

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

            return new QueueSnapshot { SchemaVersion = CurrentSchemaVersion };
        }
    }

    /// <summary>
    /// 低版本快照的迁移入口（V3.29.23）：把版本号补到当前并落盘，迁移前的文件由
    /// <see cref="Save"/> 的 File.Replace 自动留成 .bak。以后加版本时在这里按 from 逐级补字段，只加不减。
    /// </summary>
    private void MigrateLocked(QueueSnapshot snapshot, string candidate)
    {
        var from = snapshot.SchemaVersion;
        snapshot.SchemaVersion = CurrentSchemaVersion;
        Save(snapshot);
        AppendEventLocked("snapshot-migrated", new { path = candidate, from, to = CurrentSchemaVersion });
    }

    /// <summary>把读不动的快照改名留证并记一条事件；改名失败也不能盖住原始异常。</summary>
    private void QuarantineLocked(string candidate, string error)
    {
        // V3.29.122（P-004）：毫秒级时间戳，重名时追加序号，绝不覆盖已有隔离件。
        // 秒级时间戳 + overwrite:true 会让同一 UTC 秒内的第二次隔离覆盖第一份隔离件，丢证据。
        var stamp = DateTime.UtcNow.ToString("yyyyMMddHHmmssfff", System.Globalization.CultureInfo.InvariantCulture);
        var baseName = candidate + ".corrupt-" + stamp;
        var quarantine = baseName;
        try
        {
            for (var n = 2; File.Exists(quarantine); n++)
            {
                quarantine = baseName + "-" + n.ToString(System.Globalization.CultureInfo.InvariantCulture);
            }
            File.Move(candidate, quarantine, false);
        }
        catch { /* 尽力而为 */ }
        AppendEventLocked("snapshot-corrupt", new { path = candidate, error });
    }

    /// <summary>
    /// 反序列化后的语义校验（V3.29.24）。属性初始化器（<c>= new()</c>）挡不住 JSON 里显式的
    /// <c>"history": null</c>：System.Text.Json 会把集合覆盖成 null。枚举同理——JsonStringEnumConverter
    /// 默认允许整数，<c>"state": 99</c> 会被静默接受成未定义值。这里把 null 归一化成空集合，
    /// 越界枚举直接判非法（抛 <see cref="JsonException"/>，由 Load 走隔离 + 退 .bak）。
    /// </summary>
    private static void NormalizeAndValidate(QueueSnapshot snapshot)
    {
        snapshot.History ??= new List<Batch>();
        snapshot.Defaults ??= new BatchSettings();
        RequireDefined(snapshot.LockedMediaKind, nameof(QueueSnapshot.LockedMediaKind));
        foreach (var batch in snapshot.History)
        {
            NormalizeAndValidate(batch);
        }
        if (snapshot.CurrentBatch is not null)
        {
            NormalizeAndValidate(snapshot.CurrentBatch);
        }
    }

    private static void NormalizeAndValidate(Batch batch)
    {
        batch.Segments ??= new List<Segment>();
        batch.Settings ??= new BatchSettings();
        RequireDefined(batch.MediaKind, nameof(Batch.MediaKind));
        RequireDefined(batch.State, nameof(Batch.State));
        foreach (var segment in batch.Segments)
        {
            segment.Inputs ??= new List<string>();
            RequireDefined(segment.State, nameof(Segment.State));
            RequireDefined(segment.Kind, nameof(Segment.Kind));
        }
    }

    private static void RequireDefined<TEnum>(TEnum value, string field) where TEnum : struct, Enum
    {
        if (!Enum.IsDefined(value))
        {
            throw new JsonException($"{field} 的取值 {(int)(object)value} 不是已定义的枚举值");
        }
    }

    public void Save(QueueSnapshot snapshot)
    {
        lock (_gate)
        {
            snapshot.SavedUtc = DateTime.UtcNow;
            // V3.29.24：版本号由写入口统一盖，不依赖调用方是否记得设；新快照默认 0（"没写过版本"）
            // 也不会被原样写回磁盘、逼下一次运行再迁移一遍。
            snapshot.SchemaVersion = CurrentSchemaVersion;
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
                try
                {
                    // Replace = 原子替换并把旧文件留成 .bak
                    File.Replace(tmp, SnapshotPath, BackupPath, ignoreMetadataErrors: true);
                }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or PlatformNotSupportedException)
                {
                    // V3.29.25：ReplaceFile 在文件系统不支持（网络盘、ReFS 某些配置）时会失败，
                    // 回退成"旧文件改 .bak + 临时文件改名"，语义上仍然是旧快照留在 .bak。
                    // 注意这条回退治不了"目标被占用"（杀软/索引器/另一个查看器）：同一把锁会拦住
                    // Move，兜底也失败——那种情况仍是保存失败，只是 .tmp 会被清掉，旧快照留在 .bak，
                    // 下次 Load 会从 .bak 读回（丢的只是这一次保存的增量，不是整个队列）。
                    try
                    {
                        File.Move(SnapshotPath, BackupPath, overwrite: true);
                        File.Move(tmp, SnapshotPath);
                    }
                    catch
                    {
                        // 兜底也失败：清掉 .tmp，别把半成品留给下一次 Load（它会被当损坏快照隔离）
                        try { File.Delete(tmp); } catch { /* 尽力而为 */ }
                        throw;
                    }
                }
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

/// <summary>
/// 快照由更高版本的队列写入（V3.29.23）：加载方必须先升级，不能把它当空队列或损坏文件处理。
/// </summary>
public sealed class QueueSchemaTooNewException : Exception
{
    public int FileVersion { get; }
    public int SupportedVersion { get; }
    public string SnapshotPath { get; }

    public QueueSchemaTooNewException(int fileVersion, int supportedVersion, string snapshotPath)
        : base($"队列快照的 schemaVersion={fileVersion} 高于本程序支持的 {supportedVersion}（{snapshotPath}）。" +
               "这是更高版本的队列写的状态，本程序不降级加载。请换用对应版本的程序；" +
               "或先备份、再移走该文件，从空队列开始（历史批次将不可见）。")
    {
        FileVersion = fileVersion;
        SupportedVersion = supportedVersion;
        SnapshotPath = snapshotPath;
    }
}
