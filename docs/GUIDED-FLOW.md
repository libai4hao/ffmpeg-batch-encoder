# 引导式流程图

本文是 `docs/PRD-V3.28.0-GUIDED-FLOW.md` 与 `docs/DESIGN-UX.md` 的流程图，状态为**已实现**（V3.29.0 起；V3.29.13 起 `-y` 是无人值守执行），**基线 V3.29.69（2026-12-10 核对）**。

V3.29.14 → V3.29.69 之间，这张图**没有结构性变化**；补的是入口和外围，都已反映在下面：

- 入队入口多了 `fbe add --list` / `--stdin` 与 `fbe-queue-add.cmd`（V3.29.57），见 §8；
- 待命页能查"已处理"列表（V3.29.50）；日志目录可设、日志可检索（V3.29.11 / V3.29.35–V3.29.39）；
- 队列包与引擎包有版本偏差检查（V3.29.55）：跨版本混搭会在开跑前提示，而不是跑到一半才发现。

与 `docs/MIXED-BATCH-FLOW.md` 的分工：

- 本文管**入口与确认**：给路径之后怎么识别、预检、确认、建批次，以及运行中的显示状态和 CLI 决策。
- `MIXED-BATCH-FLOW.md` 管**建批之后**：派发循环、段状态机、结果回填。其中 §1 入队判定被本文 §2 取代，其余仍有效。

## 1. 端到端总览

```mermaid
flowchart LR
    A["给路径<br/>粘贴 / 拖入 / fbe 路径"] --> B["识别类型<br/>ImportService"]
    B --> C["预检<br/>只读，可取消"]
    C --> D{"预检卡<br/>确认?"}
    D -- "Enter / -y" --> E["建批次<br/>写快照"]
    D -- "Esc" --> A0["回到待命<br/>不建批次"]
    D -- "Tab / O 修改" --> C
    E --> F["派发循环<br/>单 Worker"]
    F --> G["运行页<br/>逐文件结局"]
    G --> H["汇总页"]
    H -- "F3 重试失败" --> F
    H -- "Enter" --> A0
```

## 2. 入队与预检判定（取代 MIXED-BATCH-FLOW §1）

```mermaid
flowchart TD
    A["用户给路径"] --> B["扫描与分类<br/>排除产物 / 重复 / 不稳定文件"]
    B --> C{"有可识别输入?"}
    C -- "否" --> X1["阻断：没有可识别文件<br/>CLI 退出码 2"]
    C -- "是" --> D{"已有活动批次?"}
    D -- "是，锁为具体类型" --> D1{"候选类型与锁一致?"}
    D1 -- "是" --> APP["追加为段"]
    D1 -- "否" --> D2["逐项拒绝 TypeMismatch<br/>提示等本批结束"]
    D -- "是，锁为混合" --> APP
    D -- "否" --> E["按类型取输出根<br/>R13：按类型记忆"]
    E --> F{"所需输出根都已有?"}
    F -- "否" --> F1["预检卡内要求选择输出<br/>源文件旁 / 指定目录"]
    F1 --> G
    F -- "是" --> G["预检<br/>引擎 Plan / WhatIf"]
    G --> H{"预检结果"}
    H -- "超时 / 失败" --> H1["卡内显示预检不可用<br/>仍可直接开始"]
    H -- "有阻断项" --> X2["阻断：输出不可写等<br/>卡内说明；CLI 退出码 2"]
    H -- "正常" --> I["渲染预检卡"]
    H1 --> I
    I --> J{"用户确认?"}
    J -- "Esc" --> Z["不建批次"]
    J -- "Enter 或 -y" --> K{"候选里有几种类型?"}
    K -- "一种" --> L["建单类型批次"]
    K -- "多种" --> M["建混合批次<br/>R3'：经确认才建"]
    L --> N["AddSegmentsLocked<br/>每段写 Kind 与 PlannedEncoder"]
    M --> N
    APP --> N
    N --> O["固定 MirrorRoot<br/>写快照 + 事件 add"]
```

要点：

- 预检在**入队之后、开跑之前**，且只读（R10）：队列先落盘，预检不碰队列；取消或失败都不启引擎，段留在 Pending（V3.29.13 统一口径，以前这里写"在建批之前"，与实现相反）。
- 追加到活动批次不再重复出预检卡：沿用该批的风格与输出，只做类型锁判定（保持 V3.26.0 的追加语义）。
- `-y` 等同于 Enter，但遇到阻断项直接退出码 2。

## 3. 视频文件的编码路由与预检提示

预检卡里"GPU / CPU / 跳过"的计数就来自这张图。路由规则取自 `Compress-Video.ps1` 现有逻辑（`-Encoder auto`），本版不改规则，只把结果提前展示。

```mermaid
flowchart TD
    A["视频文件"] --> B{"探测成功?"}
    B -- "否" --> S0["跳过 / 失败：探测失败<br/>计入跳过"]
    B -- "是" --> C{"HDR / DV / 4:2:2 等<br/>受保护格式?"}
    C -- "不支持，保护性跳过" --> S1["跳过<br/>计入跳过，注明原因"]
    C -- "HDR10 可直通" --> CPU1["CPU：x265 Main10<br/>直通 VUI 与 SEI"]
    C -- "否" --> D{"隔行?"}
    D -- "是，策略为 skip" --> S2["跳过：隔行"]
    D -- "否或自动处理" --> E{"位深"}
    E -- "8-bit SDR 4:2:0" --> GPU["GPU：hevc_amf CQP<br/>QP 来自风格"]
    E -- "10-bit SDR 4:2:0" --> CPU2["CPU：x265 Main10<br/>耗时长、负载高"]
    E -- "其它" --> S3["跳过：像素格式不支持"]
    GPU -. "运行时 AMF 失败" .-> CPU3["自动回退 x265<br/>不发布失败产物"]
    CPU1 --> W["预检卡：⚠ 计入 CPU 重负载时长"]
    CPU2 --> W
```

说明：

- 虚线是**运行期**回退，预检看不到；预检只能提示"该文件走 GPU"。
- 编码策略选 `cpu-only` 时，8-bit 也走 CPU，GPU 分支不出现。
- 命令行显式 `--encoder amf-hevc` 时，10-bit 分支改为跳过（`SKIPPED_AMF_10BIT`），预检卡列出数量。

## 4. 派发顺序（R16）

```mermaid
flowchart TD
    A["Pending 段集合"] --> B{"OrderPolicy"}
    B -- "as-added（备选）" --> C["取队首段的类型 K 与卷 V"]
    B -- "video-first（默认）" --> D["类型优先级<br/>视频 → 音频 → 图片"]
    D --> D2["视频内：plannedEncoder=amf-hevc 先于 x265<br/>同档内保持首次出现顺序"]
    D2 --> C
    C --> E{"K 是图片?"}
    E -- "是" --> E1["同卷所有图片段合成一组<br/>-InputListPath"]
    E -- "否" --> E2["同类型同卷段<br/>取前 ChunkSize 个"]
    E1 --> F["启动引擎，按 K 选脚本与参数"]
    E2 --> F
```

说明：组内规则沿用 R8，`PickGroup` 的行为不变（同类型同卷、不要求连续）；`OrderPolicy` 只决定"队首是哪一段"。
`light-first` 不实现：单 Worker 下它的唯一收益是"短任务先完成"，代价是多一套排序与测试面，用户已确认放弃。
V3.28.3 实现类型层级（`QueueService.OrderPending`），V3.28.4 补上段级结论：预检卡把 `plannedEncoder` 写进 `Segment.PlannedEncoder`（一段内结论一致才写，否则留空），同类内按 `amf-hevc → 未知 → x265` 排——GPU 先跑，CPU 段随后填进来而不抢同一张卡；没预检时各段同权，顺序与 V3.28.3 完全一致。

## 5. 界面状态机（显示层）

```mermaid
stateDiagram-v2
    [*] --> 待命
    待命 --> 预检: 给路径
    预检 --> 待命: Esc
    预检 --> 预检卡: 预检完成 / 失败 / 超时
    预检卡 --> 预检: Tab / O 修改后重算
    预检卡 --> 待命: Esc
    预检卡 --> 运行页: Enter 或 -y
    运行页 --> 运行页: 追加路径（沿用本批设置）
    运行页 --> 汇总页: 全部段终态
    汇总页 --> 运行页: F3 重试失败
    汇总页 --> 待命: Enter
    待命 --> 设置页: F10
    运行页 --> 设置页: F10
    设置页 --> 待命: Esc
    设置页 --> 运行页: Esc
```

界面状态是显示层，不进快照；快照里仍只有 `BatchState` 与 `SegmentState`（`MIXED-BATCH-FLOW` §3）。

## 6. 运行页的派生显示状态

```mermaid
stateDiagram-v2
    [*] --> 编码中
    编码中 --> 降温等待: 收到 thermal-wait
    降温等待 --> 编码中: 收到 thermal-resume
    降温等待 --> 已停止: thermal-halt，引擎退出
    编码中 --> 疑似卡住: 无进度超过 60 秒
    疑似卡住 --> 编码中: 收到进度记录
    疑似卡住 --> 已停止: 达到 StallTimeoutSeconds，引擎判定
    编码中 --> 取消中: F8 一次
    降温等待 --> 取消中: F8 一次
    疑似卡住 --> 取消中: F8 一次
    取消中 --> 已停止: 文件边界停止 或 F8 再按立即终止
    已停止 --> [*]
```

这些都是**显示派生**（R15）：来源是进度记录的到达时间与 `stage` 字段，不新增持久状态。

## 7. 取消语义

```mermaid
flowchart TD
    A["F8"] --> B{"3 秒内第二次 F8?"}
    B -- "否" --> C["写取消文件<br/>引擎在文件边界停止"]
    C --> D["状态行：取消中，再按 F8 立即终止"]
    B -- "是" --> E["立即终止进程树<br/>Job Object，失败则 Kill 进程树"]
    E --> F["清理已登记的临时文件<br/>jobs/jobId.temps.txt"]
    D --> G{"引擎退出?"}
    G -- "是" --> H["段标 Cancelled"]
    G -- "否，15 秒未退出" --> E
    F --> H
    P["F9 取消整批"] --> Q{"3 秒内第二次 F9?"}
    Q -- "是" --> R["所有 Pending 段标 Cancelled<br/>当前段按 F8 流程处理"]
    Q -- "否" --> Q1["提示：再按一次 F9 确认"]
```

预检阶段的 Esc 只终止预检进程，不触发上图。

## 8. CLI 决策流

```mermaid
flowchart TD
    A["fbe 路径 ... / fbe add --list / --stdin"] --> B{"已有 TUI 实例?"}
    B -- "是" --> B1["经命名管道交给该实例<br/>不起第二个写入者"]
    B -- "否" --> C["解析参数<br/>旧写法 movie / mixed / add 照常"]
    C --> D{"输出已定?<br/>--out / --here / 已记忆"}
    D -- "否" --> E{"交互终端且无 -y?"}
    E -- "是" --> E1["预检卡内询问输出"]
    E -- "否" --> X["退出码 2<br/>提示补 --out 或 --here"]
    D -- "是" --> F["预检"]
    E1 --> F
    F --> G{"有阻断项?"}
    G -- "是" --> X
    G -- "否" --> H{"带 -y?"}
    H -- "是" --> I["预检结果写日志<br/>直接建批次并开始"]
    H -- "否" --> J["渲染预检卡，等待 Enter"]
    J --> I
    P["fbe preflight 路径"] --> F2["同上预检，只输出卡"]
    F2 --> R["退出码 0 / 1 / 2"]
```

`--list` / `--stdin` 是批量入口（V3.29.57）：文件清单从文本或标准输入读，一行一个，`fbe-queue-add.cmd` 是它的 Windows 包装；`--yes` 与 `-y` 同义。

## 9. 关键代码位置（V3.29.69 核对）

这张表原来标着"（计划）"，写的是当年打算放哪；下面按 V3.29.69 的实际情况重写：**没落地的一律删掉**（例如原表里的 `StyleCatalog.cs` 从未新建，风格加载一直在 `Modes.cs`）。

| 环节 | 文件 | 实际成员 |
|---|---|---|
| 风格预设与 `modes.json` | `Fbe.Queue.Core/Modes.cs` | `ModePreset`、`Modes`、`Modes.Load`（加载失败的原因记在 `LoadError` 里） |
| 预检 | `Fbe.Queue.Core/PreflightService.cs` | `PreflightService.Run`、`PreflightReport`、`PreflightOptions`、`PreflightFile` |
| 预检引擎调用 | `EngineRunner.cs` | 以 plan 模式调引擎，解析 `files[]` 增量字段 |
| 参数透传 | `EngineRunner.cs` | `-Encoder`、`-AmfQpI`、`-AmfQpP`、`-Overwrite`、`-MaxWorkers 1`（图片强制单 Worker） |
| 输出记忆与落点 | `Models.cs`、`QueueService.Settings.cs` | 按类型的输出根、`OutputMode`（`source` / `external`）、`MirrorRoot` |
| 顺序策略 | `QueueService.cs` | `OrderPolicy`、`OrderPending`、`PickGroup` |
| 入队 | `QueueService.Intake.cs` | `AddSegmentsLocked`（每段写 `Kind` 与 `PlannedEncoder`） |
| 界面 | `Fbe.Tui/QueueTui.cs` | 待命页、预检卡、运行页、汇总页、设置页、宽度降级 |
| CLI | `Fbe.Tui/Program.cs` | `add` / `status` / `history` / `probe` / `preflight` / `selftest` / `tui`、`-y`、`--list`、`--stdin`、退出码 |
| IPC | `Fbe.Tui/PipeProtocol.cs` | IPC v1 信封（V3.29.56） |
| 引擎增量 | `Compress-Video.ps1` / `Compress-Image.ps1` / `Compress-Audio.ps1` | plan 的 `files[]` 增量字段；`thermal-wait` / `thermal-resume` 进度；`-Profile anime` |
| 自检 | `Fbe.Tui/SelfTest.cs` | PRD §10 的各组用例（分核心与引擎两组，项数见 `queue/README.md`） |
