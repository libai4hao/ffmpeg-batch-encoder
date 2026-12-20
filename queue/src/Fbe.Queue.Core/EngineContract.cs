namespace Fbe.Queue.Core;

/// <summary>
/// 引擎机器接口的契约版本（V3.29.54，文档 §4.6）。三个引擎的 progress 每行、result 顶层都带
/// <c>schemaVersion</c> 与 <c>engine</c>；队列按"缺 schemaVersion = v0 兼容、主版本过高 = 这一段失败、
/// 带版本号但缺 engine 或 engine 对不上 = 协议错误这一段失败"处理（V3.29.123 起空 engine 不再放行）。
///
/// 这里只认主版本：加字段不改版本（旧读取方按未知键忽略），删字段/改语义才 +1。
/// 注意与清单里的 <c>schemaVersion</c> 不是一回事——那个是 <c>.ffmpeg-batch.json</c> 的 3.x 版本号。
/// </summary>
public static class EngineContract
{
    /// <summary>本程序认识的主版本。引擎写 1（三引擎同一口径）。</summary>
    public const int SupportedSchemaVersion = 1;

    /// <summary>
    /// engine 字段的取值，与三个脚本里写死的字符串一致。用它反查"这一组该由谁产出"，
    /// 结果里的 engine 与组类型对不上，说明派发了错的脚本或结果文件被换过。
    /// </summary>
    public static string NameOf(MediaKind kind) => kind switch
    {
        MediaKind.Video => "video",
        MediaKind.Audio => "audio",
        MediaKind.Image => "image",
        _ => "unknown"
    };

    /// <param name="Ok">false 表示这一组的结果不可入账（段一律判失败）。</param>
    /// <param name="Legacy">true 表示结果来自 V3.29.53 及更早的引擎（没有版本字段），按 v0 兼容。</param>
    /// <param name="Reason">给人看的原因；Ok 且非 Legacy 时为 null。</param>
    public sealed record Verdict(bool Ok, bool Legacy, string? Reason);

    /// <summary>
    /// 判一份 result.json 的契约头。留成 internal 便于自检直接喂值，不必造引擎进程。
    /// </summary>
    internal static Verdict Inspect(int? schemaVersion, string? engine, MediaKind expected)
    {
        // 缺 schemaVersion = V3.29.53 及更早的引擎。旧引擎跑得好好的，不能因为升级了队列
        // 就把它的每一批判失败；兼容但留痕（调用方记 contract-legacy 事件）。
        if (schemaVersion is null) return new Verdict(true, true, null);
        if (schemaVersion < 1) return new Verdict(true, true, $"引擎契约 schemaVersion={schemaVersion}，按 v0 兼容");

        if (schemaVersion > SupportedSchemaVersion)
        {
            return new Verdict(false, false,
                $"引擎契约 schemaVersion={schemaVersion} 高于本程序支持的 {SupportedSchemaVersion}：结果字段口径未必认得，先升级队列再跑这一段。");
        }

        // V3.29.123（报告 3.3）：带版本号的新协议结果必须有合法的 engine。以前空 engine 会从
        // 这个检查下面漏过去——一份 schemaVersion=1 但连"来自哪个引擎"都缺的结果被当成有效入账。
        // 三种情况必须分开判：没版本号 = v0 兼容；有版本号且有 engine = 正常校验；
        // 有版本号但缺 engine / engine 对不上 = 协议错误，拒绝。
        if (string.IsNullOrWhiteSpace(engine))
        {
            return new Verdict(false, false,
                $"引擎契约 schemaVersion={schemaVersion} 但缺少 engine 字段（协议错误）：无法确认结果来自{MediaKinds.KindLabel(expected)}引擎，拒绝入账。");
        }

        if (!string.Equals(engine, NameOf(expected), StringComparison.OrdinalIgnoreCase))
        {
            return new Verdict(false, false,
                $"结果来自 {engine} 引擎，这一组是{MediaKinds.KindLabel(expected)}：拒绝按该类型入账（脚本选错或结果文件被换过）。");
        }

        return new Verdict(true, false, null);
    }
}
