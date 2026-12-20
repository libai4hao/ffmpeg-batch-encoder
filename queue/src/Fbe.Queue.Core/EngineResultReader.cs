using System.Text;
using System.Text.Json;

namespace Fbe.Queue.Core;

/// <summary>
/// 引擎结果读取器（V3.29.126，Phase 2 从 <see cref="EngineRunner"/> 拆出）：
/// result.json 的 DTO/解析与引擎日志尾部错误提取。纯读取，不做进程控制。
/// </summary>
internal static class EngineResultReader
{
    internal sealed class ResultDto
    {
        public int? SchemaVersion { get; init; }
        public string? Engine { get; init; }
        public string? Status { get; init; }
        public string? Output { get; init; }
        public string? SkipReason { get; init; }
        public string? ManifestPath { get; init; }
        public string? ValidationLevel { get; init; }
        public string? RunId { get; init; }
        public List<EngineFileResult> Files { get; init; } = new();
    }

    internal static ResultDto? ReadResult(string path)
    {
        for (var attempt = 0; attempt < 5; attempt++)
        {
            try
            {
                if (!File.Exists(path)) return null;
                var json = File.ReadAllText(path, Encoding.UTF8);
                if (string.IsNullOrWhiteSpace(json)) { Thread.Sleep(100); continue; }
                using var doc = JsonDocument.Parse(json);
                var root = doc.RootElement;
                string? Get(string name) => root.TryGetProperty(name, out var v) && v.ValueKind != JsonValueKind.Null
                    ? v.GetString()
                    : null;

                var files = new List<EngineFileResult>();
                if (root.TryGetProperty("files", out var filesElement) && filesElement.ValueKind == JsonValueKind.Array)
                {
                    foreach (var item in filesElement.EnumerateArray())
                    {
                        if (item.ValueKind != JsonValueKind.Object) continue;
                        string? Item(string name) => item.TryGetProperty(name, out var v) && v.ValueKind != JsonValueKind.Null
                            ? v.GetString()
                            : null;
                        long? ItemLong(string name) => item.TryGetProperty(name, out var v)
                                                       && v.ValueKind == JsonValueKind.Number
                                                       && v.TryGetInt64(out var n) ? n : null;
                        double? ItemDouble(string name) => item.TryGetProperty(name, out var v)
                                                           && v.ValueKind == JsonValueKind.Number
                                                           && v.TryGetDouble(out var d) ? d : null;
                        files.Add(new EngineFileResult
                        {
                            Path = Item("path") ?? "",
                            Status = Item("status") ?? "",
                            Output = Item("output"),
                            SkipReason = Item("skipReason"),
                            ValidationLevel = Item("validationLevel"),
                            PlannedEncoder = Item("plannedEncoder"),
                            SourceBytes = ItemLong("sourceBytes"),
                            DurationSeconds = ItemDouble("durationSeconds"),
                            PixelFormat = Item("pixelFormat"),
                            ResolutionClass = Item("resolutionClass")
                        });
                    }
                }

                return new ResultDto
                {
                    // V3.29.54（§4.6）：契约头只在 result 顶层。数值走 Number 判断，
                    // 字符串 "1" 或 null 都按"没写"处理——宁可按 v0 兼容，也不猜。
                    SchemaVersion = root.TryGetProperty("schemaVersion", out var svEl)
                                    && svEl.ValueKind == JsonValueKind.Number
                                    && svEl.TryGetInt32(out var sv) ? sv : null,
                    Engine = Get("engine"),
                    Status = Get("status"),
                    Output = Get("output"),
                    SkipReason = Get("skipReason"),
                    ManifestPath = Get("manifestPath"),
                    ValidationLevel = Get("validationLevel"),
                    RunId = Get("runId"),
                    Files = files
                };
            }
            catch
            {
                Thread.Sleep(100);
            }
        }
        return null;
    }

    /// <summary>
    /// 引擎没写 result.json 时，日志尾部通常已经有真实原因（权限、参数、脚本异常）。
    /// 取最后一条不是 [queue] 自己的行，去掉 ANSI，截断到 300 字符。
    /// </summary>
    internal static string? ReadErrorTail(string? logPath)
    {
        try
        {
            if (string.IsNullOrWhiteSpace(logPath) || !File.Exists(logPath)) return null;
            var lines = File.ReadLines(logPath).TakeLast(40).ToArray();
            for (var i = lines.Length - 1; i >= 0; i--)
            {
                var text = StripAnsi(lines[i]).Trim();
                if (text.Length == 0) continue;
                if (text.StartsWith("[queue]", StringComparison.Ordinal)) continue;
                return text.Length <= 300 ? text : text.Substring(0, 300) + "…";
            }
            return null;
        }
        catch
        {
            return null;
        }
    }

    private static string StripAnsi(string text)
    {
        if (text.IndexOf('\u001b') < 0) return text;
        return System.Text.RegularExpressions.Regex.Replace(text, "\u001b\\[[0-9;]*m", "");
    }
}