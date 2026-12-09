namespace Fbe.Queue.Core;

/// <summary>
/// <see cref="QueueService"/> 的设置块（V3.29.62，ARCHITECTURE §4.2 第二行）：清单主目录、
/// 日志目录、"默认设置 → 当前批次"的同步，以及无人值守收尾时的默认值还原。
/// <para>
/// 拆出来是因为这一段有三个容易踩的点，放在 1300 多行的主文件里很难一眼看全：
/// 换目录要先探针再落（写不进去不许把队列带进去）、改默认值要照顾"还没开跑的批次"、
/// 而还原默认值又**不能**碰批次（否则"这一批实际按什么设置跑的"留档被改掉）。
/// 拆文件不拆语义：状态字段与 <c>_gate</c> 仍在同一个类型里，方法签名与调用点都没变。
/// </para>
/// </summary>
public sealed partial class QueueService
{
    public string ManifestDirectory => _runner.ManifestDirectory;

    /// <summary>
    /// 换清单主目录（V3.29.53，R3 读取链）：旧值进历史链、重写 &lt;新目录&gt;\.legacy-dirs.txt、
    /// 写回快照。换过之后旧位置里的清单仍然算数——否则等于当场宣告此前所有产物无主。
    /// </summary>
    public bool SetManifestDirectory(string dir, out string error)
    {
        error = "";
        string full;
        try { full = Path.GetFullPath(dir); }
        catch (Exception ex) { error = $"清单目录不是有效路径：{ex.Message}"; return false; }
        if (!CanWriteDirectory(full))
        {
            error = $"清单目录不可写：{full}（父目录不存在或没有写权限）";
            return false;
        }

        List<string> legacy;
        lock (_gate)
        {
            legacy = _snapshot.LegacyManifestDirectories ??= new List<string>();
            var current = _snapshot.ManifestDirectory;
            if (string.Equals(current, full, StringComparison.OrdinalIgnoreCase))
            {
                _runner.SetManifestDirectory(full);
                ManifestPaths.WriteLegacyList(full, legacy);
                return true;
            }

            if (!string.IsNullOrWhiteSpace(current)
                && !legacy.Any(d => string.Equals(d, full, StringComparison.OrdinalIgnoreCase)))
            {
                legacy.Add(current);
            }
            legacy.RemoveAll(d => string.IsNullOrWhiteSpace(d)
                || string.Equals(d, full, StringComparison.OrdinalIgnoreCase));
            _snapshot.ManifestDirectory = full;
            _runner.SetManifestDirectory(full);
            ManifestPaths.WriteLegacyList(full, legacy);
            try { _store.Save(_snapshot); } catch { /* 下一次写入会带上 */ }
        }

        return true;
    }

    /// <summary>
    /// 改日志保存目录并记住它（V3.29.11）。先探针再落：写不进去就拒绝，不把队列带进一个写不了的目录。
    /// 只影响之后派发的 job；已经在跑的那个 job 的日志留在原处。
    /// </summary>
    public bool TrySetLogDirectory(string dir, out string error)
    {
        error = "";
        if (string.IsNullOrWhiteSpace(dir))
        {
            error = "目录不能为空";
            return false;
        }

        string full;
        try
        {
            full = Path.GetFullPath(dir);
        }
        catch (Exception ex)
        {
            error = $"不是有效路径：{ex.Message}";
            return false;
        }

        if (!TryProbeDirectory(full, out var probeError))
        {
            error = $"目录不可写：{probeError}";
            return false;
        }

        lock (_gate)
        {
            _runner.SetLogDirectory(full);
            _snapshot.LogDirectory = full;
            try
            {
                _store.Save(_snapshot);
            }
            catch (Exception ex)
            {
                // 目录已经切过去了，只是没记住：本次会话照常写新目录，下次启动回默认位置。
                error = $"已切到新目录，但写回状态失败（下次启动会回默认位置）：{ex.Message}";
            }
        }

        return true;
    }

    public void UpdateDefaults(Action<BatchSettings> mutate)
    {
        lock (_gate)
        {
            mutate(_snapshot.Defaults);

            // 还没开跑的批次跟着走。批次设置是入队那一刻克隆的，如果只改 Defaults，
            // 用户先加文件、再用 F10 换输出方式，换的是"下次"，F5 仍然按旧设置派发——
            // 于是每个输出方式都"不可写"（V3.25.12）。
            var batch = _snapshot.CurrentBatch;
            if (batch is not null && batch.Segments.All(s => s.State == SegmentState.Pending))
            {
                // V3.29.62：整表搬，不再手写字段。手写那版漏了 VideoCoverPolicy /
                // VideoLowGainRetries / AudioFallback / Recursive——改完"看起来生效了"，
                // 实际 F5 还是按旧设置跑。三项例外（输出模式/输出根/镜像根）由下面显式处理。
                batch.Settings.CopyFrom(_snapshot.Defaults, includeOutput: !OutputSettings.IsUnset(_snapshot.Defaults));

                if (string.Equals(batch.Settings.OutputMode, "external", StringComparison.OrdinalIgnoreCase))
                {
                    var inputs = batch.Segments.SelectMany(s => s.Inputs).ToList();
                    batch.Settings.MirrorRoot = inputs.Count > 0 ? MediaKinds.CommonAncestor(inputs) : "";
                }
            }
            _store.Save(_snapshot);
        }
        NotifyChanged();
    }

    /// <summary>
    /// 只替换默认设置，**不**同步当前批次（V3.29.16）：无人值守的 -y 覆盖是"这一次"的，
    /// 收尾时把进门前那份默认设置原样还回去。走 <see cref="UpdateDefaults"/> 会把还回去的值
    /// 再刷给已经跑完的批次，把"这一批实际按什么设置跑的"留档也一起改掉。
    /// </summary>
    public void RestoreDefaults(BatchSettings settings)
    {
        lock (_gate)
        {
            _snapshot.Defaults = settings.Clone();
            _store.Save(_snapshot);
        }
        NotifyChanged();
    }
}
