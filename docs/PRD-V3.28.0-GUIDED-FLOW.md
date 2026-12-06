# PRD · V3.28.0 引导式流程（预检 · 风格 · 编码透传 · 运行体验）

- 状态：**已定稿（2026-12-06，PRD §11 六项与两项补充均已确认）**；实现进展——V3.28.2 预检核心与 `fbe preflight`，V3.28.3 冲突/顺序策略，V3.28.4 TUI 预检卡（含段级 `PlannedEncoder`），V3.28.5 F10 设置页与卡内 `O`，V3.28.6 输出位置按类型记忆与混合根问一次（FR-12、R7 的输出根部分）；V3.28.8 修掉复核的四处偏差并交付 `fbe <路径>` 与 `-y`（FR-11、FR-14），V3.28.9 交付 FR-13 混合输入经确认建批；V3.29.0 交付汇总页（FR-8）、`thermal-wait` 可见化（FR-9）、按状态的提示行（FR-6）与宽度降级、颜色编码（FR-7）；V3.29.1 跑通动漫三档扫描并记录（结论：沿用 movie 参数，`temporary` 保留，见 `docs/2026-12-06-anime-params.md`）；V3.29.2 关闭 P-001（复制音频流归因与 `-AudioFallback`），V3.29.3 补齐 FR-7 的颜色一重；V3.29.4 用 EP06 高码率样本两轮扫描给动漫参数定稿并摘掉 `temporary`（FR-4 第二段）
- 基线：V3.29.4 代码
- 影响范围：`queue/src/Fbe.Queue.Core`（模型、风格、预检、派发顺序、引擎适配）、`queue/src/Fbe.Tui`（界面、CLI、自检）；引擎脚本只增加**可选**机器接口字段与一个视频 profile
- 关联文档：`docs/DESIGN-UX.md`（交互设计）、`docs/GUIDED-FLOW.md`（流程图）、`docs/PRD-V3.26.0-MIXED-BATCH.md`（混合批次，本 PRD 修订其 R3）、`docs/PRD-V3.23.0-MEDIA-QUEUE.md`（总 PRD）

## 1. 背景与问题

V3.25.16 到 V3.27.0 三个版本把队列做得更稳（混合批次、逐文件结局、取消与超时），但用户面对的流程没有变简单，且有三处与"用户想要什么"错位：

1. **流程偏重**：先选模式（F6）、再选输出（F10）、才能加文件、再 F5 开始；换模式还要重选输出。
2. **模式在 GPU 路径上不起作用**：AMF 走 CQP，只读 `-AmfQpI/-AmfQpP`（默认 24/26）；`live / movie / mmd` 只影响 x265 的 CRF 与参数。8-bit 源在 `auto` 下三种模式产物完全一样。队列也从不传 `-Encoder`、`-AmfQpI`、`-AmfQpP`，模式无法携带编码器与 QP。
3. **开跑前看不到后果**：引擎 `auto` 会把 8-bit 送 GPU、10-bit 送 CPU（x265 Main10），后者耗时长、负载高；强制 `amf-hevc` 则 10-bit 整片 `SKIPPED_AMF_10BIT`。这些在 F5 之前完全不可见。

另有若干体验缺口：降温等待只写日志、界面像卡死；没有汇总页；`mixed` 预设把视频风格写死为 `live`。证据与逐条编号见 `DESIGN-UX.md` §2。

## 2. 目标与非目标

### 2.1 目标

- G1 从"给路径"到"开始跑"最多 2 次按键，其间只有一个确认点（预检卡）。
- G2 开跑前给出可信的分流与跳过汇总：GPU 几个、CPU 几个、跳过几个及原因。
- G3 风格（实拍 / 电影 / 动漫 / MMD）真正决定编码参数，包括 GPU 路径的 QP。
- G4 编码策略默认"GPU 优先"（引擎 `auto`），不让用户落入"强制 AMF 跳过 10-bit"的陷阱。
- G5 等待类状态（降温、无进度、取消中）在界面可见。
- G6 默认行为兼容：不使用新入口时，与 V3.27.0 的批次结果一致。

### 2.2 非目标

- N1 不做图形界面（WPF 等）。
- N2 不做并行多引擎（R5 不变）。
- N3 不改引擎参数含义与产物命名；只增加可选字段。
- N4 不做"同名产物加序号"（会破坏续跑幂等，见 `DESIGN-UX.md` §9）。
- N5 不做编码采样式的预检（耗时且重负载）。

## 3. 用户故事

- US1 我把一个混合文件夹粘进来，看一张卡就知道会发生什么，回车开始。
- US2 我选"电影"，8-bit 的片子真的按 QP 22/24 走 GPU，而不是和"实拍"一样。
- US3 我夜里挂一批，早上看汇总页：成功、跳过、失败各多少，省了多少，失败的一键重试。
- US4 机器过热停下时，我在界面上看到"降温等待 78℃→70℃"，而不是以为卡死。
- US5 计划任务里用 `fbe D:\素材 -y`，遇到缺输出位置时直接退出码 2 并说明，而不是挂着等输入。

## 4. 名词

| 名词 | 含义 |
|---|---|
| 风格（Style） | 一组"画质意图"的命名预设：视频 4 个（实拍 / 电影 / 动漫 / MMD），图片 / 音频各沿用现有 profile / preset。取代"模式"作为用户面对的概念 |
| 编码策略 | `gpu-first`（引擎 `-Encoder auto`）或 `cpu-only`（引擎 `-Encoder x265`） |
| 预检（Preflight） | 开跑前对输入做一次只读判定，产出 `PreflightReport`，不编码、不写产物、不建批次 |
| 预检卡 | 预检结果的界面 / 文本呈现 |
| 冲突策略 | 目标位置已有同名产物时的行为：`skip`（默认）/ `overwrite` |
| 顺序策略 | 派发时类型与编码器的先后：`light-first` / `as-added` |

## 5. 功能需求

| 编号 | 优先级 | 需求 | 验收口径 |
|---|---|---|---|
| FR-1 | P0 | **预检**：粘贴 / 拖入 / CLI 给路径后先出预检卡，含类型计数、风格、编码分流、跳过原因、输出位置、冲突策略、耗时粗估、节省估算 | 给 12 视频 + 340 图 + 3 音频，卡中类型计数与扫描一致；分流计数 = GPU + CPU + 跳过 = 视频总数 |
| FR-2 | P0 | **风格数据化**：`modes.json` 定义风格；内置默认编译在程序里，文件缺失或损坏时回退内置并提示一次 | 删除 / 写坏 `modes.json` 后启动成功，状态栏提示一次，风格列表为内置 |
| FR-3 | P0 | **编码参数透传**：队列视频分支传 `-Encoder`、`-AmfQpI`、`-AmfQpP`（QP 为空则不传，由引擎默认） | `BuildArguments` 在电影风格下含 `-AmfQpI 22 -AmfQpP 24`；实拍风格下不含 `-AmfQp*` |
| FR-4 | P0 | **动漫风格**：新增视频风格 `anime`。分两段上线——① 风格存在、解析到 `videoProfile=movie` 与 QP 22/24，预检卡标注"临时参数"；② 样片扫描定稿。**实际落地（V3.29.4）**：两档码率各两轮的 VMAF 扫描都指向"沿用 movie 是平衡档"，因此第二段不新增引擎 `-Profile anime`，只摘 `temporary` 并把结论写进记录 | ① `modes.json` 里 `anime.videoProfile=movie`，`BuildArguments` 对动漫风格含 `-AmfQpI 22 -AmfQpP 24`；② `temporary` 已摘、预检不再出现"参数临时"告警，证据见 `docs/2026-12-06-anime-params.md` |
| FR-5 | P1 | **冲突策略**：`skip`（默认）/ `overwrite`（传引擎 `-Overwrite`）；批次创建时锁定 | `overwrite` 批次重跑同一文件重新产出；`skip` 批次得到 `SKIPPED_EXISTS` |
| FR-6 | P1 | **待命页与运行页重排**：待命页含输入框与最近路径；运行页含双行进度（当前文件 + 总体）；底部提示行只列当前可用的键 | 各状态下底部提示集合与 `DESIGN-UX.md` §4.3 一致（自检按状态断言） |
| FR-7 | P1 | **视觉规范**：状态图标 + 颜色 + 文字三重编码；宽度降级四档；无色终端用 ASCII 图标 | 宽度 100 / 80 / 60 / 50 的渲染快照分别含 / 不含对应列（`BuildSnapshotText` 纯函数断言）；`StateColorName` 六种状态各异且 `NO_COLOR` 置位时关闭着色 |
| FR-8 | P1 | **汇总页**：全部终态后自动出现，含成功 / 跳过 / 失败 / 取消计数、总节省、失败列表、重试 / 打开日志 / 复制 | 批次终态时汇总数字与 `Batch.Summarize` 一致；`F3` 只重跑失败段 |
| FR-9 | P1 | **等待状态可见化**：引擎新增 `thermal-wait` / `thermal-resume` 进度记录；队列据此显示"降温等待"；无进度超过 60 秒显示"无进度 + 倒计时"；取消中显示提示 | 注入 `thermal-wait` 记录后状态行出现"降温等待"；`thermal-resume` 后恢复 |
| FR-10 | P2 | **顺序策略与设置页**：`light-first` / `as-added`；F2 设置页收纳线程、超时、ChunkSize、顺序、冲突策略 | `light-first` 下 `[视频, 图片, 音频]` 的派发顺序为 音频 → 图片 → 视频 |
| FR-11 | P0 | **CLI**：`fbe <路径>`（识别 + 预检 + 确认）、`fbe preflight <路径>`、`-y`；`-y` 遇阻断条件退出码 2 | 缺输出位置 + `-y` → 退出码 2 且含 `--out` / `--here` 提示；`preflight` 退出码 0 / 1 / 2 见 §6.2 |
| FR-12 | P0 | **输出位置按类型记忆**：视频 / 图片 / 音频各记一份根；换类型或首次使用才询问；取代 V3.25.16 的"换模式清空" | 先视频后图片：图片首次询问输出，视频根保持；再回到视频不询问 |
| FR-13 | P0 | **混合批次确认**：混合输入经预检卡确认后建混合批次，不再要求先选 `mixed` 模式；`-y` 视为确认 | 未选任何模式，混合输入 + Enter → `Batch.MediaKind=Mixed`；Esc → 不建批次 |
| FR-14 | P0 | **兼容**：旧模式 Id / 别名（`video`、`video-movie`、`video-mmd`、`image`、`audio`、`mixed`、`movie`、`电影` 等）继续被接受并映射到风格；旧 F 键全部保留为别名（F2 除外，见 §9）；旧快照可读 | 旧快照加载后段状态与结果不变；旧命令行写法退出码与输出位置不变 |

## 6. 交互设计

完整界面与键位见 `DESIGN-UX.md`。此处只列与需求直接相关的契约。

### 6.1 预检卡字段

| 字段 | 来源 | 缺失时 |
|---|---|---|
| 类型计数 | `ImportService` 扫描分类 | 必有 |
| 风格 | 用户选择；默认取上次同类型的风格，没有则取该类型的第一个 | 必有 |
| 编码分流 | 引擎 plan 结果的 `plannedEncoder` | 预检不可用时整行显示"未知" |
| 跳过原因 | 引擎 plan 结果的 `status` / `skipReason`（HDR、隔行、已是目标格式等） | 同上 |
| 输出 | `OutputSettings` + 按类型记忆的根 | 未设置则必须在此处要求选择 |
| 耗时粗估 | 时长 × 分辨率档位吞吐表 | 缺时长则不显示该行 |
| 节省估算 | 同风格历史成功记录的压缩比中位数 | 无历史显示"—"，**不编造** |

### 6.2 `fbe preflight` 退出码

| 退出码 | 含义 |
|---|---|
| 0 | 可以开始，无警告 |
| 1 | 可以开始，有警告（存在 CPU 重负载文件、有跳过项） |
| 2 | 有阻断问题（输出未设置 / 不可写、没有可识别输入） |

## 7. 数据模型

```
BatchSettings（新增，均为可缺省字段）
  Style            string   // live | movie | anime | mmd；图片 / 音频沿用 ImageProfile / AudioPreset
  ConflictPolicy   string   // skip（默认）| overwrite
  OrderPolicy      string   // video-first（默认）| as-added
  Mode             string   // 保留，旧快照与旧版本读取用；由 Style 派生写回
  // 编码器与 QP 不新增字段：V3.28.0 已有
  //   VideoEncoder（auto|x265|amf-hevc）、VideoAmfQpI、VideoAmfQpP（int?，null=不传）
  // 预检与派发直接复用这三项，避免同名两套字段。

QueueSnapshot.Defaults（新增）
  OutputRoots      { video, image, audio }   // 按类型记忆；迁移自单一 OutputRoot

Segment（新增，可缺省）
  PlannedEncoder   string?  // 预检写入：amf-hevc | x265 | ""（用于显示与 video-first 组内排序）

PreflightReport（新增，不落快照）
  Kinds            { video, image, audio } 计数
  Files[]          { path, kind, plannedEncoder, status, skipReason, sourceBytes, durationSeconds, pixelFormat, resolutionClass }
  Totals           { gpu, cpu, skipped, estimatedSeconds, estimatedSavingBytes? }
  Warnings[]       string
  Blocking[]       string
```

- 快照 schema 只多可缺省字段；V3.27.0 及更早快照读回后 `Style` 为空，按 `Mode` 与各 profile 字段还原，行为不变。
- `Style` → 引擎参数的解析优先级（R11）：命令行显式参数 > 批次设置里的覆盖 > 风格预设 > 引擎默认。

### 7.1 `modes.json` 结构（示意）

```json
{
  "schema": 1,
  "styles": [
    { "id": "live",  "label": "实拍", "kind": "video", "aliases": ["video", "实拍"],
      "videoProfile": "live",  "encoder": "auto", "amfQpI": null, "amfQpP": null, "minGainPercent": 5 },
    { "id": "movie", "label": "电影", "kind": "video", "aliases": ["video-movie", "电影"],
      "videoProfile": "movie", "encoder": "auto", "amfQpI": 22,   "amfQpP": 24,   "minGainPercent": 5 },
    { "id": "anime", "label": "动漫", "kind": "video", "aliases": ["动漫"],
      "videoProfile": "anime", "encoder": "auto", "amfQpI": null, "amfQpP": null, "minGainPercent": 5 },
    { "id": "mmd",   "label": "MMD",  "kind": "video", "aliases": ["video-mmd"],
      "videoProfile": "mmd",   "encoder": "auto", "amfQpI": null, "amfQpP": null, "minGainPercent": 5 }
  ]
}
```

- 查找顺序：`%LOCALAPPDATA%\FFmpegBatchEncoder\modes.json`（用户覆盖）→ 程序目录旁 → 内置。
- **与 V3.28.0 的兼容（实现约束）**：V3.28.0 已发布 `queue/modes.json`，顶层键是 `modes`、字段是 `videoMinGainPercent`。
  读取时 `styles` 优先、`modes` 兼容；`minGainPercent` 与 `videoMinGainPercent` 都认；写回与新建文件统一用 `styles`。
  这样刚发布的文件与自检断言都不用改名，样式语义也能落地。
- 校验：未知字段忽略；`videoProfile` 必须在引擎 `ValidateSet` 内；`amfQpI/amfQpP` 在 0–51；不合法的风格项整项丢弃并提示，其余照常加载。
- `anime` 的 QP 与 profile 参数在样片扫描前解析为 `movie` 的一档（见 §11 第 2 项）。

### 7.2 引擎机器接口的增量（均为可选字段，旧读取方忽略）

| 位置 | 增量 | 用途 |
|---|---|---|
| plan 模式的 `result.files[]` | `plannedEncoder`、`sourceBytes`、`durationSeconds`、`pixelFormat`、`resolutionClass` | 预检分流与耗时粗估 |
| 进度记录 | `stage = "thermal-wait"`（带 `celsius`、`resumeC`）与 `stage = "thermal-resume"` | 降温等待可见化 |
| `Compress-Video.ps1` | `-Profile` 的 `ValidateSet` 追加 `anime` | FR-4 |

前置验证项（动手第一步）：确认 `-Plan` 能与队列机器接口（`-QueueResultPath`）同用。若不能，退路是解析 `-LogDirectory` 下 `plan-decision` 事件的 JSONL，字段已含 `encoder`、`status`、`planAction`。图片与音频对应 `-WhatIf`。

## 8. 规则

| 规则 | 内容 |
|---|---|
| R3'（修订 V3.26.0 的 R3） | 混合输入经预检卡确认（或 `-y`）后建混合批次；未经确认不建批次。原 R3"不静默替用户挑一类"的本意保留：混合输入不丢任何文件 |
| R10 预检只读 | 预检不编码、不写产物、不改队列；可随时取消；失败不阻断开始。**V3.29.13 口径修正**：入队先落盘、预检在其后（保住崩溃后续跑），所以"取消预检"= 段留在 Pending 不启动引擎，不是"没建批次" |
| R11 参数优先级 | 命令行显式 > 批次设置覆盖 > 风格预设 > 引擎默认 |
| R12 编码策略 | 默认 `gpu-first` = 引擎 `-Encoder auto`。界面不提供强制 `amf-hevc`；命令行 `--encoder amf-hevc` 保留，预检卡列出将被 `SKIPPED_AMF_10BIT` 的文件数 |
| R13 输出记忆 | 按类型各记一份输出根；混合批次沿用 R7（一批一个根）：**视频 / 图片 / 音频三类都记过、且记得完全一致**才自动沿用；任一类未记过或根不一致都问一次。缺格不算一致——只有视频记过时不得静默沿用视频根（FR-12「换类型或首次使用才询问」） |
| R14 阻断条件 | 输出未设置、输出不可写、没有任何可识别输入。阻断时 TUI 在卡内说明并停留；CLI（含 `-y`）退出码 2 |
| R15 派生状态不落盘 | 降温等待、无进度、取消中只是显示层，不进快照 |
| R16 派发顺序 | 组内规则沿用 R8（同类型同卷）。组间由 `OrderPolicy` 决定：`video-first`（**默认**）= **视频 → 音频 → 图片**；`as-added` = 按首次出现顺序。`light-first` 不实现（单 Worker 下多一套没人用的排序只会多一份测试面）。**V3.28.3 实现类型层级，V3.28.4 落段级**：预检卡把 `plannedEncoder` 写进 `Segment.PlannedEncoder`（一段的所有输入结论一致才写），同类内按 `amf-hevc → 未知 → x265` 排；没预检时各段同权，顺序与 V3.28.3 一致 |

## 9. 边界与已知限制

1. **耗时是粗估**：吞吐表来自 `Performance-Estimates.md`，不是实测；卡内一律标"粗估"。
2. **节省估算依赖历史**：新风格或新机器首次使用显示"—"。
3. **预检的探测成本**：每个视频文件一次 ffprobe（受 `ProbeTimeoutSeconds` 约束），含隔行探测；大目录预检可能需要数秒到数十秒，必须可取消并显示进度。
4. **F2 含义变更**：旧版 F2 是"添加"别名，新版 F2 是设置页。添加仍用 Enter。需要在 `CHANGELOG` 与 F1 帮助里写明。
5. **`light-first` 改变先来先服务**：只在混合批次中有可见影响；单类型批次顺序不变。
6. **冲突策略 `overwrite`** 会替换已有产物，批次创建时在预检卡里显示，且需要在该卡内二次确认一次。
7. **进程级崩溃**仍会使当前与未开始的文件失败（V3.27.0 已知限制，不在本版处理）。
8. **`ChunkSize` 派发的取巧说明**：`PickGroup` 取"队首类型 + 同卷所有同类型 Pending 段"，并不要求连续；`BatchSettings.ChunkSize` 与派发注释里"连续 Pending 段"的措辞与代码行为不一致，本版顺手校准注释。

## 10. 验收

在现有 `selftest` / `selftest --engines` 基础上追加，下列用例全绿：

- **风格与透传**：`modes.json` 缺失 / 损坏回退；电影风格 `BuildArguments` 含 `-AmfQpI 22 -AmfQpP 24`；实拍风格不含；旧模式 Id / 别名解析到新风格；R11 优先级四层各一例。
- **预检**：分流计数守恒（GPU + CPU + 跳过 = 视频总数）；预检失败不阻断开始；预检取消不启引擎（段留在 Pending，V3.29.13）；混合输入确认建混合批次。
- **输出记忆**：先视频后图片的询问次数；旧快照的 `OutputMode` 不被新逻辑清空。
- **顺序**：`video-first` 在 `[图片, 视频, 音频, 视频]` 上的派发序列为 `视频, 视频, 音频, 图片`（视频内 GPU 先于 CPU）；`as-added` 保持首次出现顺序。
- **显示**：四档宽度的快照文本；无色模式的 ASCII 图标；各状态底部提示集合。
- **等待状态**：`thermal-wait` / `thermal-resume` 注入；60 秒无进度判定；取消中提示。
- **CLI**：`-y` 缺输出 → 退出码 2；`preflight` 的 0 / 1 / 2；旧写法 `movie <路径> --out` 的结果与 V3.27.0 一致。
- **引擎侧**：`Test-Engine-PathLogic`、`Test-Queue-Machine-Interface`、`Test-Profile-Consistency` 在新增字段与 `anime` profile 后仍通过；`Test-Docs-Consistency` 补入新文档与基线版本。
- **实机**：电影风格 + 8-bit 样片，日志中 `amfQpI=22 amfQpP=24`；混合目录一次预检 + 开始，汇总页数字与列表一致。

## 11. 已定稿（2026-12-06）

六项已于 2026-12-06 逐项确认，实现按"决定"列执行，不再走"临时取值"：

| # | 事项 | 决定 |
|---|---|---|
| 1 | 顺序策略默认值 | **`video-first`：视频 → 音频 → 图片**；视频内 GPU 先于 CPU。不实现 `light-first`，只留 `as-added` 作为显式备选 |
| 2 | 动漫风格扫描前的取值 | **沿用** `movie` 的 profile 与 QP 22/24，先上线；扫描结论出来后按实际情况优化（分段曲线、生动度阈值等），届时只改 `modes.json` 与引擎 `Profiles` 两处 |
| 3 | 冲突策略默认值 | **`skip`**（与今天一致）；确认界面提供"覆盖" |
| 4 | 混合批次各类型记忆根不一致时 | **问一次**（含某类型尚未记过的情况），给出"共用本批根 / 各用各的记忆根"，并把答案写回该批 `BatchSettings` |
| 5 | F2 由"添加"改为"设置" | **不接受**：设置页改用 **F10**，F2 恢复为纯"添加"别名；改输出方式不占功能键（卡内 `O` / `Tab`，以及 F10 设置页） |
| 6 | 动漫风格的 QP 与 x265 参数 | **按推荐**：用 `Invoke-Benchmark-Sweep.ps1` 在两档代表性样片上扫描，VMAF 复核后定稿 |
| 补充 a | 是否补 `light-first` | 不补 |
| 补充 b | 动漫风格是否等扫描完成再上线 | 不等：照样上线，但只在显式选"动漫"时使用，预检卡标注"临时参数"（V3.29.4 扫描定稿后该标注已撤） |

### 11.1 六项决定带来的设计增量（相对本 PRD 首版）

- **D1** 顺序策略收成两个值 `video-first`/`as-added`，默认前者；`QueueService.OrderPending` 只改"谁先当队首"，`PickGroup` 的组内规则不动（V3.28.3 已落地类型层级）。视频组内按 `plannedEncoder` 排 GPU/CPU 已在 V3.28.4 落地（`Segment.PlannedEncoder` + `OrderPending` 同类内排序）。
- **D2** 动漫分两段上线（FR-4 已改）：第一段纯数据，第二段才是引擎新增 profile。
- **D3** F10 接管设置页；输出方式改为卡内切换，功能键表按 `DESIGN-UX.md` 修订（F2 = 添加别名）。
- **D4** `styles`/`modes` 兼容读取（§7.1），V3.28.0 刚发布的 `modes.json` 不改名。
- **D5** 编码器与 AMF QP 复用 V3.28.0 已落地的 `VideoEncoder`/`VideoAmfQpI`/`VideoAmfQpP`，不再新增 `Encoder`/`AmfQpI`/`AmfQpP` 三字段。
- **D6** 预检只覆盖视频。图片/音频引擎的 `-WhatIf` 是 `Write-Host` 文本、没有结构化输出，不改引擎就取不到机读结果；预检卡里这两类只显示文件数与目标目录，写明"未预检"。
- **D7** 引导只问检测到的类型；全批同类型时不出现"混合"选项。
- **D8** `PickGroup` 现在会越过中间类型段取同类 `Pending`（`QueueService.cs:978-990`），与 `MIXED-BATCH-FLOW.md` 的"只取队首同类型"不一致。按 R16 定 `OrderPolicy` 后同步改文档，注释一并校准。

## 12. 发布与回滚

- 版本：设计基线 V3.28.0 文档，**实现版本 V3.29.0**；分六步按 `DESIGN-UX.md` §10 推进，每步可独立发布。
- 快照 schema 只增可缺省字段，V3.27.0 / V3.28.0 快照可直接读。
- 回滚：新字段应被旧版本忽略（发布前用旧版 selftest 加载新快照验证）；旧版会按 `Mode` 与 profile 字段运行，丢失风格分档、QP 透传与冲突策略，行为退回 V3.28.0。
- 引擎侧增量全部可选；`-Profile anime` 只在显式指定时生效。
