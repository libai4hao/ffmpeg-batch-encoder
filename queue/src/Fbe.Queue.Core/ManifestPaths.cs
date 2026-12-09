using System;
using System.IO;
using System.Linq;

namespace Fbe.Queue.Core;

/// <summary>
/// 集中清单主目录的解析（V3.29.22）。清单与日志目录解耦：解析一次、写进快照，
/// 之后 F10 改日志目录不再把清单一起搬走（搬走就等于下一次续跑全部判成无主）。
/// </summary>
public static class ManifestPaths
{
    /// <summary>
    /// 自检接缝：把"新装默认根"钉到临时目录。自检不该依赖用户 profile 的
    /// %LOCALAPPDATA%\FFmpegBatchEncoder 是否可写——那里出问题会让整锅核心自检连锁变红。
    /// </summary>
    internal static string? RootOverride { get; set; }

    /// <summary>新装默认：%LOCALAPPDATA%\FFmpegBatchEncoder\manifests（与默认日志根同级）。</summary>
    public static string DefaultRoot => RootOverride ?? Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "FFmpegBatchEncoder",
        "manifests");

    /// <summary>
    /// 解析主目录，只看磁盘不改磁盘。优先级：快照里记的 &gt; &lt;logRoot&gt;\manifests 已有清单
    /// （升级种子：3.29.21 及更早把清单写在这里）&gt; <see cref="DefaultRoot"/>。
    /// </summary>
    public static string Resolve(string? configured, string logRoot)
    {
        if (!string.IsNullOrWhiteSpace(configured))
        {
            try { return Path.GetFullPath(configured); }
            catch { /* 坏路径按未配置处理：这次用种子/默认，下次启动用户能改回来 */ }
        }

        if (!string.IsNullOrWhiteSpace(logRoot))
        {
            try
            {
                var seeded = Path.Combine(Path.GetFullPath(logRoot), "manifests");
                if (Directory.Exists(seeded) && Directory.EnumerateFiles(seeded, "*.json").Any())
                {
                    return seeded;
                }
            }
            catch { /* 枚举失败按"没有存量清单"处理 */ }
        }

        return DefaultRoot;
    }

    /// <summary>
    /// 把历史主目录写给引擎看（V3.29.53）：<c>&lt;root&gt;\.legacy-dirs.txt</c>，一行一个绝对路径，
    /// UTF-8 无 BOM。队列每次启动按快照重写；列表为空就删掉这份文件。
    /// 主目录不可写 / 磁盘出错一律吞掉：这只是"让旧清单继续算数"的加成，不该让队列起不来。
    /// </summary>
    internal static bool WriteLegacyList(string root, IEnumerable<string> legacyDirs)
    {
        if (string.IsNullOrWhiteSpace(root)) return false;
        var file = Path.Combine(root, ".legacy-dirs.txt");
        try
        {
            var dirs = legacyDirs
                .Where(d => !string.IsNullOrWhiteSpace(d))
                .Select(d => { try { return Path.GetFullPath(d).TrimEnd('\\', '/'); } catch { return null; } })
                .Where(d => d is not null)
                .Select(d => d!)
                .Distinct(StringComparer.OrdinalIgnoreCase)
                .ToList();

            if (dirs.Count == 0)
            {
                if (File.Exists(file)) File.Delete(file);
                return true;
            }

            Directory.CreateDirectory(root);
            var temp = file + ".tmp";
            File.WriteAllLines(temp, dirs, new System.Text.UTF8Encoding(false));
            File.Move(temp, file, overwrite: true);
            return true;
        }
        catch { return false; }
    }
}
