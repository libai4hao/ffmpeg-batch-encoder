# 混合批次功能流程图（V3.26.0 设计、V3.29.0 起已实现；§1 已作废）

本文只讲"一批三类"这条链路：文件怎么进来、怎么组段、怎么派发、怎么回填。
配合 `docs/PRD-V3.26.0-MIXED-BATCH.md` 看规则，配合 `docs/CODE-MAP.md` §11 看代码位置。**基线 V3.29.69（2026-12-10 核对）**。

> **修订说明（2026-12-10 更新）**：V3.28.0 起"怎么进入混合批次"已经换了——不再需要先选 `mixed` 模式，混合输入经预检卡确认后直接建混合批次（R3'）。**本文 §1 的入队判定已作废**，现行判定只看 `GUIDED-FLOW.md` §2；§2 派发循环、§3 段状态机、§4 时序、§5 代码位置、§6 失败与回退在 V3.29.69 上逐条核对过，仍然有效（§4 的第一句"F6 选混合"已按现状改写）。
> 组间顺序由 `OrderPolicy` 决定（默认 `video-first`：视频 → 音频 → 图片），见 `GUIDED-FLOW.md` §4；组内规则（同类型同卷、不要求连续）不变。
> 本文 §1 保留原图，是因为它把"类型锁拒绝 `TypeMismatch`"的语义讲清楚了；但**别照它判断今天的行为**。

## 1. 入队（添加）判定（历史，已被取代）

> **现行判定（V3.29.69）**见 `GUIDED-FLOW.md` §2：扫描分类 → 有活动批次则按类型锁追加/拒绝 → 空队列先定输出根 → 预检 → 预检卡确认 → 按候选类型建单类型或混合批次。下面这张图是 V3.26.0 的实现，其中的"模式是 mixed?"分支已经不存在了（`mixed` 不再是必须显式选的模式）。

```mermaid
flowchart TD
    A[用户添加：目录 / 文件列表 / 拖放] --> B{输出方式已选?}
    B -- 未选 --> B1[拒绝并提示: F10 / --out / --here]
    B -- 已选 --> C[扫描 ImportService<br/>按扩展名分类 Kind<br/>排除工具产物 / 重复 / 不稳定]
    C --> D{当前有活动批次?<br/>锁 = 具体类型}
    D -- 是(具体类型) --> E{候选 Kind 与锁一致?}
    E -- 是 --> F[追加为段]
    E -- 否 --> E1[逐项拒绝 TypeMismatch<br/>提示等本批结束或取消]
    D -- 是(混合) --> G[任何类型都追加为段]
    D -- 否 --> H{候选里有几种类型?}
    H -- 一种 --> I[建单类型批次<br/>MediaKind = 该类型]
    H -- 多种 --> J{模式是 mixed?}
    J -- 否 --> J1[返回待确认<br/>NeedsMixedConfirmation<br/>不建批次、不上锁]
    J -- 是 --> K[建混合批次<br/>MediaKind = Mixed]
    I --> L[AddSegmentsLocked<br/>视频/图片/音频: 每文件一段<br/>每段写 Kind]
    K --> L
    F --> L
    G --> L
    L --> M[固定 MirrorRoot<br/>external = 全部输入的公共父目录]
    M --> N[写快照 + 事件 add]
```

要点：

- **是否混合要用户点头，不由输入猜**（V3.28.9 起）：没选 `mixed` 就混着拖进来，先给一张确认卡（Enter 建成 / Esc 不建），确认前不建批次、不上锁；命令行没有卡，仍然提示 `--mode mixed`。
- 混合批次一旦建立，锁就是 `Mixed`；之后追加什么类型都收（FR-5）。
- 段的类型在**建段时**写死，派发与回填都不再回看批次类型。

## 2. 派发循环（单 Worker）

```mermaid
flowchart TD
    S[Worker 等待信号 / 500ms 轮询] --> A{有活动批次且未暂停且已 Start?}
    A -- 否 --> S
    A -- 是 --> B[取 Pending 段列表]
    B --> C[PickGroup: 队首段类型 = K<br/>只取 K 类型的段]
    C --> D{K 是图片?}
    D -- 是 --> D1[同卷图片段全部取出<br/>一次 -InputListPath 调用]
    D -- 否 --> D2[同类型段取前 ChunkSize 个]
    D1 --> E[生成本组 jobId / progress / result / cancel]
    D2 --> E
    E --> F[EngineRunner.BuildArguments<br/>脚本与参数按 K 选]
    F --> G[启动 pwsh 引擎: Video / Image / Audio]
    G --> H[读 progress 回填当前段<br/>读 result.json 回填各段]
    H --> I{还有 Pending?}
    I -- 是 --> S
    I -- 否 --> J[批次 Completed<br/>释放类型锁]
```

要点：

- `PickGroup` 取"队首类型 + 同卷的所有同类型 Pending 段"，**不要求连续**：`[视频, 图片, 音频, 视频]` 在 `ChunkSize=4` 时第一组是两个视频（V3.26.0 PRD 的 FR-6 验收口径）。代码与 `BatchSettings.ChunkSize` 注释里"连续 Pending 段"的措辞与此不符，V3.28.0 顺手校准注释。
- `-ChunkSize` 只在**同类型内部**合并（R8）。混合批次里把图片和视频合成一次 `-InputListPath` 是错的：一次调用只对应一个引擎脚本。
- 图片一图一段，但派发时同卷图片段全部合并成一次调用（不受 `-ChunkSize` 限制）：批量启动开销不变，每张图的 result 仍能映射回自己的段。

## 3. 段状态机

```mermaid
stateDiagram-v2
    [*] --> Pending: 建段
    Pending --> Running: Worker 取组
    Running --> Completed: 引擎 SUCCESS / COMPLETED / PLANNED / SKIPPED_*
    Running --> Failed: FAILED / SKIPPED_INVALID|STALE|UNTRACKED_EXISTING / result 缺失
    Running --> Cancelled: 取消文件生效，引擎退出 90
    Running --> Interrupted: 强杀未收回 / 启动对账
    Failed --> Pending: F3 重试（不复用 partial）
    Cancelled --> Pending: F3 重试
    Interrupted --> Pending: F3 重试
    Completed --> [*]
```

混合批次不改变段状态机：状态仍是段级的，只是同一批次里不同段的 `Kind` 可能不同。

## 4. 一次混合批次的时序

```mermaid
sequenceDiagram
    participant U as 用户
    participant T as TUI / CLI
    participant Q as QueueService
    participant R as EngineRunner
    participant E as 引擎脚本

    U->>T: 拖入混合目录（不再需要先选「混合」模式）
    T->>Q: 扫描分类 + 预检
    T->>U: 预检卡：视频 1、图片 1、音频 1，确认建批？
    U->>T: Enter（或 -y 无人值守）
    T->>Q: Add(paths) → 建 Batch(MediaKind=Mixed) + 段(各带 Kind)
    Q-->>T: "已新建混合批次：1 个视频、1 个图片、1 个音频"
    U->>T: F5 开始
    T->>Q: Start()
    loop 每个分组（同类型）
        Q->>Q: PickGroup(同类型, ChunkSize)
        Q->>R: RunAsync(batch, group)
        R->>E: pwsh <按类型选的脚本> -InputListPath/-InputPath ...
        E-->>R: progress.jsonl / result.json
        R-->>Q: EngineOutcome(files[])
        Q->>Q: 回填段状态/产物/字节，Summarize
    end
    Q-->>T: 全部终态 → Completed，释放锁
```

## 5. 关键代码位置

| 环节 | 文件 | 关键成员 |
| --- | --- | --- |
| 类型枚举与批次模型 | `queue/src/Fbe.Queue.Core/Models.cs` | `MediaKind.Mixed`、`Segment.Kind`、`Batch.KindOf/KindsUsed/KindSummary` |
| 模式预设 | `queue/src/Fbe.Queue.Core/Modes.cs` | `Modes.All` 里的 `mixed`、`ModePreset.Apply` 的 Mixed 分支 |
| 入队判定 | `queue/src/Fbe.Queue.Core/QueueService.cs` | `ApplyAddLocked`、`AddSegmentsLocked` |
| 派发分组 | `queue/src/Fbe.Queue.Core/QueueService.cs` | `PickGroup`、`WorkerLoopAsync` |
| 引擎适配 | `queue/src/Fbe.Queue.Core/EngineRunner.cs` | `KindOfGroup`、`BuildArguments`（按 kind 选脚本与参数） |
| 结果回填 | `queue/src/Fbe.Queue.Core/QueueService.cs` | `ApplyGroupOutcomeLocked`、`HydrateMetricsLocked` |
| 界面与 CLI | `queue/src/Fbe.Tui/QueueTui.cs`、`Program.cs` | 状态行 `KindSummary()`、`status` 输出、`--mode mixed` |
| 自检 | `queue/src/Fbe.Tui/SelfTest.cs` | `CoreMixedBatchChecks`（8 项）、`EngineMixedChecks`（E2） |

## 6. 失败与回退

| 情况 | 结果 | 用户看到 |
| --- | --- | --- |
| 未确认就混着加（无 `-y`） | 预检卡等确认，不建批次；确认后建混合批次 | "这批混了视频 2、图片 5、音频 1：还没建成批次，等确认" |
| 混合批次里某个文件被引擎跳过 | 该段 Completed + `SKIPPED_*` 原因，汇总记"跳过" | 列表行显示 `SKIPPED_XXXX` 与原因 |
| 某个段的引擎失败 | 该段 Failed，其它段继续 | 失败行显示关键原因，`F3` 重试该段 |
| 输出根不可写 | Start 前门禁拦住整批，一个引擎都不起 | 列出不可写目录与处理建议 |
| 结果里没有某文件记录 | 单段组退回批次级判定；多段组记 Failed（"引擎结果里没有该文件的记录"） | 同上，附引擎日志路径 |
