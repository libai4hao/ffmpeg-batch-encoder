using System.Text.Json;
using Fbe.Queue.Core;

namespace Fbe.Tui;

/// <summary>
/// IPC v1 协议层（V3.29.56，ARCHITECTURE §4.3）。V3.29.19 只定了"结构化请求 + 结构化回执 + 退出码"，
/// 但没有协议版本、没有操作名、连接是串行的：CLI 与 TUI 的每次交互都只能假设对面就是这一版。
///
/// 这一层只加"信封"，不重写请求/回执内容：
/// <list type="bullet">
/// <item>请求：<c>{"v":1,"id":"…","op":"add|hello|status","request":{…}}</c>；<b>没有 v 的按旧格式</b>处理。</item>
/// <item>回执：<c>{"v":1,"id":"…","op":"add","ok":true,"code":"accepted",…}</c>；旧格式请求回旧结构，
/// 这样旧 CLI 连新 TUI 也不会把回执读成"全都拒绝"。</item>
/// <item>code：<c>accepted / partial / rejected / busy / bad-request / version-unsupported</c>。</item>
/// </list>
/// </summary>
internal static class PipeProtocol
{
    /// <summary>本程序说的协议版本。加字段不 +1，删字段/改语义才 +1。</summary>
    public const int Version = 1;

    /// <summary>同时挂起的 add 请求上限（§4.3）：超出直接回 busy，不再往下排。</summary>
    public const int MaxAddQueueDepth = 16;

    /// <summary>并行监听实例数（§4.3）：一个客户端连上不发也不会让整条管道失守。</summary>
    public const int MaxInstances = 4;

    /// <summary>客户端 → 服务端。add 的请求体沿用 <see cref="Program.QueueAddRequest"/>，字段名不变。</summary>
    public sealed record Envelope(int V, string? Id, string? Op, Program.QueueAddRequest? Request);

    /// <summary>服务端 → 客户端（仅 v1 请求）。add 的统计字段与旧 <see cref="Program.QueueAddResponse"/> 对齐。</summary>
    public sealed record Reply
    {
        public int V { get; init; } = Version;
        public string? Id { get; init; }
        public string Op { get; init; } = "";
        public bool Ok { get; init; }
        public string Code { get; init; } = "";
        public string? Message { get; init; }
        public int Accepted { get; init; }
        public int Rejected { get; init; }
        public string[] Errors { get; init; } = Array.Empty<string>();
        public bool BatchCreated { get; init; }
        public bool Appended { get; init; }
        public string? Mode { get; init; }
        public string? OutputMode { get; init; }
        public Dictionary<string, object?>? Data { get; init; }

        public static Reply Fail(string? id, string op, string code, string message) =>
            new() { Id = id, Op = op, Ok = false, Code = code, Message = message };
    }

    public static string Serialize(Reply reply) => JsonSerializer.Serialize(reply, Program.PipeJson);

    /// <summary>
    /// 旧 <see cref="Program.QueueAddResponse"/> → v1 回执。只为"客户端统一按 Reply 处理"而存在：
    /// 连上旧 TUI 时它会回旧结构，客户端不该为此维护两套分支。
    /// </summary>
    public static Reply FromLegacy(Program.QueueAddResponse legacy, string? id = null) => new()
    {
        Id = id,
        Op = "add",
        Ok = legacy.Success,
        Code = !legacy.Success ? "bad-request"
            : legacy.AcceptedCount > 0 && legacy.RejectedCount == 0 ? "accepted"
            : legacy.AcceptedCount > 0 ? "partial"
            : legacy.RejectedCount > 0 ? "rejected"
            : "accepted",
        Message = string.IsNullOrWhiteSpace(legacy.Message) ? legacy.Error : legacy.Message,
        Accepted = legacy.AcceptedCount,
        Rejected = legacy.RejectedCount,
        Errors = legacy.Errors,
        BatchCreated = legacy.BatchCreated,
        Appended = legacy.Appended
    };

    /// <summary>
    /// 回执 → 退出码。与 3.29.19 同口径（有入队 0、全被拒 1、请求本身失败/忙 2），
    /// 新增的 code 只影响提示文案，不改变这三档。
    /// </summary>
    public static int ExitCodeFor(Reply reply)
    {
        if (!reply.Ok) return 2;
        return reply.Code switch
        {
            "rejected" => 1,
            _ => reply.Accepted > 0 || reply.Rejected == 0 ? 0 : 1
        };
    }

    /// <summary>add 请求里带 <c>--manifest-dir</c> 时，服务端先切目录再入队（V3.29.56）。</summary>
    public static string? ManifestDirOf(Program.QueueAddRequest? request) =>
        string.IsNullOrWhiteSpace(request?.ManifestDir) ? null : request.ManifestDir;
}
