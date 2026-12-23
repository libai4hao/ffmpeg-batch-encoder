# PRD：FFmpeg Batch Encoder V3.23.0 交互式媒体队列与输出管理

> 文档类型：Product Requirements Document（产品需求文档）
> 文档编号：PRD-FBE-3.23.0
> 版本：2.0
> 状态：**已实现**（V3.23.0 起分阶段交付，V3.29 收尾；2026-12-10 按仓库 V3.29.69 逐条核对）。哪些做了、哪些没做、哪些作废，见 **§0 现状对照**；本文其余章节保留的是**原始需求原文**，未随实现改动。
> 文档定位：本文是**总 PRD**（交互式队列与输出管理）。它之下有三个特性 PRD：`PRD-V3.26.0-MIXED-BATCH.md`（混合批次）、`PRD-V3.28.0-GUIDED-FLOW.md`（引导式流程）；`V3.23.0-MEDIA-QUEUE-DESKTOP-PLAN.md` 是当初的技术方案，属历史快照。
> 状态修订（V3.30）：**WPF 桌面端与 OLE 拖放部分作废**，前端只保留脚本 / CLI / TUI；见 `docs/ARCHITECTURE-V3.30.md` §1、`docs/ADR-V3.30.md`。
> 需求修订（V3.26 / V3.28）：原**单类型锁**（一个批次只处理一种媒体类型）已被混合批次取代——混合输入经预检卡确认后可建一个混合批次（R3'）；只有"已有活动批次绑定具体类型"时，才按类型锁拒绝其它类型。见 §0 与 `docs/GUIDED-FLOW.md` §2。
> 需求修订（2026-12-21，V3.29.127）：§6.3–6.5 的报告/复盘已由 Phase 3 交付——`fbe-queue report` / `bundle`、TUI `Ctrl+B`、`Reports/<RunId>/` 全套文件（`run-summary.*`、`jobs.csv`、`events.jsonl`、`environment.json`、`settings-snapshot.json`、`engine-versions.json`、`logs/`、`manifests/`）与不打包媒体、支持路径脱敏的 Review Bundle；§6.1 的 `ReportLocation` 已于 V3.29.129 补齐 SourceRoot 与持久化配置（Central + CLI `--report-dir`/`--report-location` Custom + `report-location.json` 持久化 `reportLocation`/`reportDirectory`）。见 §0。V3.29.128（2026-12-23）按代码评审批次 1 加固报告链路：脱敏覆盖正斜杠/`file:///`/机器名/用户名段、未完成批次保留队列事件、质量列按实际速率控制、跳过项单列统计、`jobs.csv` 带 BOM、重生成清理 `logs/` 与 `manifests/`。
> 产品基线：V3.29.69（PowerShell 7 + FFmpeg + libvips；前端为 TUI）
> 关联实现文档：`docs/CODE-MAP.md`（代码位置）、`docs/GUIDED-FLOW.md`（入口与确认）、`docs/MIXED-BATCH-FLOW.md`（建批之后）
> 关联输出规范：`OUTPUT-AND-REVIEW-ARTIFACTS.md`

---

## 0. 现状对照（V3.29.69 核对）

这张表是本文唯一"跟得上代码"的部分：左边是原始需求，右边是 2026-12-10 在 V3.29.69 上逐条核对的结果。**没做的就写没做**，不拿"接近"糊过去。

| 需求 | 现状 | 依据 / 备注 |
|---|---|---|
| §2.1 G-01 运行中追加同类型 | **已实现** | 追加为段；活动批次绑定了具体类型时，异类逐项拒绝 `TypeMismatch` |
| §2.1 G-02 Explorer 拖放 | **已作废** | WPF + OLE 拖放取消。替代入口：粘贴路径、`fbe 路径`、`--list` / `--stdin`（V3.29.57）、`fbe-queue-add.cmd`、TUI 拖入路径（V3.29.14/V3.29.20） |
| §2.1 G-03 暂停/继续/取消/重试/重排 | **重排未实现**，其余已实现 | F7 暂停继续、F8 取消当前、F9 取消整批、F3 重试；**等待段上移/下移没有做**，队首只由 `OrderPolicy`（`video-first` 默认）决定 |
| §2.1 G-04 三类输出到源目录 | **已实现** | 三引擎 `-OutputMode source`，队列 `source` / `external` 两种；V3.29.17 起"输出到源目录"与"覆盖源文件"是两个开关 |
| §2.1 G-05 外部目录保留相对结构 | **已实现** | `MirrorRoot` + 输入根标签；按类型记忆输出根（R13） |
| §2.1 G-06 处理前 ETA、随进度修正 | **部分实现** | 引擎进度给 `etaSeconds`，运行页显示 `ETA`；**没有置信度标签**，也没有"5 次样本才给 ETA"的门槛 |
| §2.1 G-07 每文件/每批可追溯 | **部分实现** | `queue-v1.json` 里的批次与段、`queue-events.jsonl` 事件流、引擎侧清单与 `report-*.csv`；**没有 RunId 报告包**（见 §6 行） |
| §2.1 G-08 兼容 CLI / 夜间批处理 | **已实现** | `Run-NightBatch.ps1` 等既有入口不变；队列是独立包（`Publish-Queue.ps1 -Bundle`，V3.29.61） |
| §2.1 G-09 单任务调度 | **已实现** | 队列单 Worker；调用图片引擎时强制 `-MaxWorkers 1`（`EngineRunner.cs`） |
| §5.1 三种输出模式 | **两种** | 实现是 `source` / `external`；原设计的 `CustomPerJob`（单任务自定义目录）**没做** |
| §5.2 命名规范 | **已实现** | `.hevc.mp4` / `.optimized.*` / `.archive.flac` / `.portable.m4a` / `.compact.opus` |
| §5.4 永不覆盖与递归排除 | **已实现** | 目标先预检、`--overwrite` 一次性（V3.29.18）、未登记产物需显式放行（V3.29.17）、发布前查源变化 |
| §6.1 四类路径分离 | **已实现** | 状态目录 `--state-dir`、日志目录 `--log-dir` 已实现（V3.29.11、V3.29.22）；报告 Central（默认）/ Custom / SourceRoot 三种模式与 `report-location.json` 持久化 `reportLocation`/`reportDirectory` 于 V3.29.129 全部交付（CLI `--report-location`、`--report-dir`） |
| §6.2 每 Job 保留的数据 | **已实现（核心字段）** | 段上有路径、类型、时间、编码器、参数与状态；V3.29.127 起 `settings-snapshot.json` 记录请求值 + 每条任务 `effectiveParameters`（从 sidecar manifest 解析 `actualEncoder` / `rateControl` / `effectiveCrf` / `amfQpI` / `amfQpP` / `preset` / 版本 / `encoderParamHash` 等） |
| §6.3 报告文件（`Reports/<RunId>/`） | **已实现** | V3.29.127：`RunReportWriter` 原子写出 `run-summary.json` / `run-summary.md` / `jobs.csv`（规范 45 列）/ `events.jsonl`（统一信封）/ `environment.json` / `settings-snapshot.json` / `engine-versions.json` + `logs/` + `manifests/`；批次收工/整批取消自动 best-effort 生成，`fbe-queue report` 可按需重生成；不复制媒体 |
| §6.5 Review Bundle | **已实现** | V3.29.127：`bundle` / TUI `Ctrl+B` 导出 `review-bundle-<RunId>.zip`，不打包媒体扩展名，`--sanitize` 脱敏绝对路径为 `<abs>/文件名`；V3.29.128 补齐正斜杠、`file:///` 内嵌路径、机器名 `<host>` 与用户名路径段 `<user>`；自检覆盖解压可读、无媒体、无盘符绝对路径（正反斜杠）、无机器名与用户名段 |
| §6.6 保留策略 | **已实现** | 历史批次上限 30，淘汰时连带删除该批 jobs 文件；不触碰非本工具生成的文件 |
| §7.1 状态机（18 个状态） | **实现 7 个段状态 + 5 个批次状态** | 段：`Pending` / `Running` / `Completed` / `Skipped` / `Failed` / `Cancelled` / `Interrupted`；批次：`Idle` / `Running` / `Paused` / `Completed` / `Cancelled`。原设计的 `Discovered/Probing/Estimating/Verifying/Publishing/OutputConflict/SourceChanged` 等**没有作为持久状态存在**，对应的信息落在事件与跳过原因里 |
| §7.2 单 Worker、类型锁、追加 | **已实现（类型锁语义已修订）** | 同 G-01；批次结束释放锁，混合批次例外 |
| §9 UI 信息架构（WPF 主窗口七块） | **改为 TUI 五页** | 待命页 / 预检卡 / 运行页 / 汇总页 / 设置页；键位 `[Enter/F2] 添加  [F6] 模式  [F10] 设置  [F5] 开始  [F7] 暂停继续  [F8] 取消当前  [F9] 取消整批  [F3] 重试  [F4] 清理  [Ctrl+R] 已处理  [Ctrl+L] 日志  [Ctrl+B] 复盘包  [Ctrl+Y] 复制视图  [F12] 退出` |
| §11 验收标准（勾选框） | **未逐条回填** | 勾选框保留原样。已交付的验收以 `queue/README.md` 的自检项数与仓库根的 `Test-*.ps1` 为准（具体数字不抄进本文，免得再漂） |
| §12 里程碑 M0–M6 | **已完成，除 WPF** | M5 的 WPF 分支作废；TUI 分支交付 |
| §14 产品决策记录 | **两条被推翻** | "桌面技术选 WPF"作废；"单类型锁"被混合批次修订。其余（拖放不动源文件、输出与报告分离、Central 报告默认值等）仍成立；Central 报告默认位置于 V3.29.127 实现，SourceRoot 与持久化 ReportLocation 配置于 V3.29.129 实现 |

**一句话总结**：队列主链路（入队 → 预检 → 确认建批 → 单 Worker 派发 → 逐文件结局 → 汇总 → 重试/取消 → 崩溃恢复）在 V3.29 系列里已完整交付并有用例；**V3.29.127 起报告/复盘也已交付**（§6.3 报告文件、§6.4 摘要口径核心、§6.5 Review Bundle）；仍未做的是等待段重排、逐任务自定义输出目录、ETA 置信度与 Phase 4 真实素材质量基准/真机矩阵。

---

## 1. 产品概述

### 1.1 背景

当前项目已经具备独立的视频压制和静态图片压缩能力，并逐步形成 GPU 优先视频编码、源文件保护、收益门槛、验证、manifest、CSV/JSONL/summary 和日志检索等基础设施。但主要使用方式仍是命令行批次：批次启动后，用户不能方便地把新文件追加到正在执行的处理队列；视频、图片和独立音频缺少统一的桌面任务入口；输出目录策略在不同媒体引擎间并不一致；批次报告与逐文件清单需要进一步统一，才能支持长期复盘和参数迭代。

V3.23.0 目标是增加一个可选的 Windows 桌面队列前端，并保持 CLI 引擎独立。用户可通过拖放或选择文件/文件夹添加媒体，在处理过程中继续追加任务，观察预计耗时和真实进度，选择把结果写到原媒体目录或指定归档目录，并在完成后导出可追溯的复盘材料。

### 1.2 产品定位

**本地优先、源文件安全、单任务稳定、输出可追溯的个人媒体归档工具。**

本产品不是媒体库管理器、播放器或转码农场。它负责把用户选定的媒体文件按可审计的策略处理成视频、图片或音频归档产物，并保留足够的数据解释“处理了什么、用什么参数、耗时多久、节省多少、质量验证结果如何”。

### 1.3 目标用户与典型场景

- Windows 用户，拥有本地视频、照片和音频文件，需要长期归档、节省空间。
- 需要一次处理大量文件，但处理期间还会不断发现并加入新文件。
- 希望输出放在原视频/图片目录旁边，方便逐个预览、比较和决定是否保留。
- 需要按批次或单文件回看编码器、参数、耗时、压缩收益、验证结果，以便调整 profile 和默认值。
- 不希望编码失败、程序崩溃或队列恢复操作破坏源文件。

### 1.4 核心价值

1. **不断流**：当前任务运行时仍可追加任务，不终止、不重启当前 FFmpeg。
2. **可选择输出位置**：视频、图片、音频分别可配置为源文件同目录或自定义输出目录。
3. **可复盘**：逐文件 manifest、批次 CSV/JSONL/summary/Markdown 报告和可导出的 Review Bundle 能解释每一次处理。
4. **安全发布**：任何输出先写临时文件，经过验证、收益和碰撞检查后才发布；源文件永不覆盖、永不删除。
5. **兼容现有引擎**：桌面端调用现有 PowerShell 引擎，不另写一套编码器参数。

---

## 2. 产品目标、指标与非目标

### 2.1 目标（Goals）

| ID | 目标 | 验收方向 |
|---|---|---|
| G-01 | 处理运行中可以继续添加与当前批次同类型的媒体 | 当前任务不受影响，新增项作为 Pending Segment 追加；其它类型直接拒绝 |
| G-02 | 支持 Explorer 文件/文件夹拖放 | 多选、目录递归可用；混合类型输入按单类型锁拒绝，不拆批 |
| G-03 | 队列可以暂停派发、继续、取消、重排、重试 | 状态机和事件日志准确，无任务丢失/重复 |
| G-04 | 视频/图片/音频均可选择输出到源目录 | 输出路径预览正确，源文件字节不变 |
| G-05 | 支持外部输出目录并保留相对路径结构 | 多源目录不发生文件名冲突 |
| G-06 | 给出处理前 ETA，并随真实进度修正 | 展示估算值和置信度，不承诺精确完成时间 |
| G-07 | 每个文件与每批任务均可追溯 | 结果可关联 JobId、RunId、源指纹、参数快照和引擎版本 |
| G-08 | 兼容原有 CLI / 夜间批处理 | 不依赖 GUI；既有入口保持可运行 |
| G-09 | 默认单任务调度 | 不因队列堆积而启动多个视频编码任务 |

> **现状注（V3.29.69）**：G-01 里"其它类型直接拒绝"只在活动批次已绑定具体类型时成立；空队列时混合输入经预检卡确认可建一个混合批次（R3'）。G-02 的拖放已随 WPF 作废，入口改为粘贴路径 / `fbe` / `--list` / `--stdin` / TUI 拖入路径。G-03 的"重排"未实现。逐条见 §0。

### 2.2 建议量化指标（首发验收目标，不是当前性能承诺）

- 追加任务可靠性：队列运行/暂停/任务结束竞态测试中，任务丢失数 = 0、重复执行数 = 0。
- 源文件保护：所有成功、失败、取消、低收益跳过场景中，源文件 SHA-256 均不改变。
- UI 响应：导入 100 个文件的过程中窗口保持可交互；耗时扫描在后台执行。
- 队列恢复：正常退出、强制结束、系统重启后，Pending 可恢复，Running 必须恢复为 Interrupted，不得误报 Completed。
- 报告完整度：每个终态 Job 均有状态、源路径、目标路径（若发布）、源/输出大小、策略快照、耗时、验证级别和错误/跳过原因。
- ETA：有至少 5 次同类历史样本后，按同媒体类别统计中位数误差；建议目标为中位绝对百分比误差不高于 25%，未达到前显示 Low/Medium confidence。
- 发布安全：未登记的同名输出不能被自动覆盖；输出路径与任何源路径相同必须阻止。

### 2.3 非目标（Non-goals）

- 不做播放器、媒体库刮削、自动整理电影/剧集目录、云同步、远程控制或多设备队列。
- 首发不做多个视频并行编码；队列任务默认串行。图片引擎内部并发继续由现有安全上限控制，但 Queue Worker 同一时间只调用一个媒体任务。
- 不自动将有损音频转成另一种有损格式；不自动 HDR→SDR。
- 不自动删除源文件或以新文件静默替换源文件。
- 不保证每个文件都能压小；质量门槛与显式格式转换规则必须透明。

---

## 3. 媒体类型和首发范围

### 3.1 首发任务类型

| MediaKind | 引擎 | 首发支持范围 | 处理策略 |
|---|---|---|---|
| Video | `Compress-Video.ps1` | 现有支持的视频容器及 codec 能力边界 | GPU 优先自动路由；保持视频内嵌音轨处理规则 |
| Image | `Compress-Image.ps1` | 当前 libvips 构建已验证的静态图片格式；动画/多页/不支持格式仍按现有策略跳过 | 复用 photo/graphics profile、格式/alpha/元数据策略和图片 manifest |
| Audio | 复用已交付的 `Compress-Audio.ps1` | FFprobe 能识别且 FFmpeg build 能解码的独立音频格式 | WAV/PCM/AIFF/ALAC 等无损源优先 FLAC；有损转换必须显式选择 |

视频容器内的音轨属于 Video Job，不拆成独立 Audio Job。只包含封面图 attached picture 的音频文件仍应识别为 Audio，不得误判为 Video。

### 3.2 图片范围边界

复用当前 `Compress-Image.ps1` 已实现的静态图片格式策略。动画 GIF/APNG/WebP、多页 TIFF、RAW、PDF、SVG、HEIC/HEIF 等不因加入队列而自动变成受支持格式；仍按 `docs/IMAGE-FORMAT-POLICY.md` 与图片项目方案中的实际构建能力处理。

### 3.3 音频首发边界

- `archive`：无损 PCM/WAV/AIFF 等可转 FLAC；ALAC 可在确认无损路径后转 FLAC。
- `preserve`：已压缩音频默认跳过或直通，不做无意义的有损再编码。
- `portable-aac`、`compact-opus`：必须由用户主动选择，并在 UI 明确提示有损转换。
- 标签、章节、封面图、多音轨保留能力必须以 FFmpeg 实测为准，报告中列明成功/丢失字段。`.flac` 是单轨容器：多音轨文件在 `archive` 预设下判 `FAILED` 并写明原因，不丢轨归档；需要保留全部音轨的请用 `preserve`。

---

## 4. 核心用户流程

> **现状注（V3.29.69）**：下面 4.1/4.2 写的是"桌面端 + 单类型锁"的原流程，实际入口已改为 TUI 引导式流程（预检卡确认后建批）与 `fbe` 命令行，混合批次允许一次装三类。逐步流程图见 `docs/GUIDED-FLOW.md`；建批之后的派发与回填见 `docs/MIXED-BATCH-FLOW.md`。

### 4.1 第一次使用

1. 启动桌面端，执行环境检测：PowerShell 7、FFmpeg、FFprobe、libvips、AMF 可用性及输出盘空间。
2. 用户设置视频、图片、音频各自的输出位置策略。
3. 用户选择报告保存策略和保留期限（默认不自动删除报告）。
4. 用户拖放文件/文件夹，系统后台探测并给出导入摘要；首次成功添加确定媒体类型并加锁。
5. 用户确认导入；队列显示 Pending Segment，其它类型在此时直接拒绝。
6. 点击“开始队列”，系统按单 Worker 顺序执行。

### 4.2 正在处理时追加任务

1. 当前批次状态为 Running，类型锁已绑定（例如视频）。
2. 用户继续添加文件：只有同类型文件被接受；音频、图片等其它类型直接拒绝并提示"当前批次是视频，请等批次完成或取消整批后切换"。
3. Import Service 在后台探测，不启动第二个编码器样本任务。
4. UI 显示新增、重复、不支持、探测失败、类型不符被拒绝的数量。
5. 同类型新任务作为 Pending Segment 追加到当前批次尾部；当前 FFmpeg 进程不被重启或打断。
6. 当前 Segment 完成后，Scheduler 读取最新队列快照并启动下一个 Pending Segment。
7. 批次所有 Segment 进入终态后释放类型锁，队列回到 Idle，才能添加另一类型。

### 4.3 源目录输出

1. 用户可全局选择“输出到源文件所在目录”，也可按 Video/Image/Audio 分别设置。
2. 导入阶段显示每个源文件对应的最终目标路径。
3. 系统进行全队列碰撞预检，包括源路径、已有文件、sidecar、partial 和其他待处理 Job 的目标路径。
4. 编码写入带 JobId 的 partial 文件。
5. 验证和收益策略通过后，原子发布到源文件同目录的不同文件名。
6. 原文件保持不变；下次扫描时生成物不会被再次当成源文件。

### 4.4 复盘与迭代

1. 每个 Job 完成后更新逐文件 sidecar manifest 和批次报告。
2. 用户可按 RunId、媒体类型、Profile、编码器、状态、收益区间和日期检索历史。
3. 用户可导出 Review Bundle，包含报告、参数快照、版本信息和基准数据，不包含媒体内容本身。
4. 后续修改 profile 时，可以对比不同 RunId 的压缩收益、耗时、质量评估与失败原因。

---

## 5. 输出位置与命名需求（重点）

### 5.1 输出位置必须可配置

UI 设置区提供三种位置：

| 模式 | 说明 | 适用场景 |
|---|---|---|
| `SourceDirectory`（源文件同目录） | 每个输出放在对应源文件父目录，使用独立后缀 | 边处理边检查，原素材旁边对比 |
| `MirrorDirectory`（镜像到指定根目录） | 输出到用户指定根目录，保留源目录相对结构 | 统一归档、源盘只读、集中存储 |
| `CustomPerJob`（单任务自定义） | 用户对个别 Job 指定目标目录/文件名 | 个别文件例外、临时测试 |

全局设置允许按媒体类型分别指定：

- `VideoOutputMode`
- `ImageOutputMode`
- `AudioOutputMode`
- `VideoOutputRoot` / `ImageOutputRoot` / `AudioOutputRoot`（仅镜像/自定义模式使用）

“输出到源目录”可以一键应用到全部媒体类型，也可以只对视频或图片开启。CLI 与桌面端应使用相同语义，不允许 GUI 展示一个 CLI 无法表达的隐藏行为。

### 5.2 文件命名规范

| 媒体 | 源目录输出建议 | 说明 |
|---|---|---|
| 视频 | `<base>.hevc.mp4` | 与 V3.17 视频源目录模式保持一致 |
| 图片 | `<base>.optimized.<ext>` | `TargetFormat=Source` 时保持源扩展名；显式转换时使用目标扩展名 |
| 无损音频 | `<base>.archive.flac` | 不覆盖 WAV/ALAC 源 |
| AAC 便携档 | `<base>.portable.m4a` | 显式有损预设 |
| Opus 体积档 | `<base>.compact.opus` | 显式有损预设 |

同目录下文件名冲突时，默认不自动覆盖、不静默加随机后缀；将该 Job 标记为 `OutputConflict`，UI 给出“改名 / 选其他目录 / 仅在已有输出确属本工具且指纹匹配时复用”的操作。

### 5.3 对当前引擎的复用要求

- **视频**：已有 `-OutputMode source`，V3.23 需将其接入前端设置、输出预览和 Queue Segment 参数快照。
- **图片**：`Compress-Image.ps1` 已支持 `-OutputMode source`（`Test-Image-Source-Output.ps1` 覆盖），产物落在源文件旁 `<base>.optimized.<ext>`；V3.23 直接复用，并按 Batch 做目标碰撞预检。
- **音频**：`Compress-Audio.ps1` 已支持 `source` 与 `external` 两种输出位置，直接复用。
- 各引擎必须使用同一套输出冲突语义，但保持媒体专属 sidecar 和验证规则，不合并为一个不透明 manifest。

### 5.4 永不覆盖与递归排除

1. 最终目标路径不得与任意输入源路径相同（大小写不敏感、规范化后的完整路径比较）。
2. 源目录模式输出必须使用不同文件名，不提供“原地覆盖源文件”选项。
3. 生成物命名后缀与 sidecar 双重识别：`.hevc.mp4`、`.optimized.*`、`.archive.flac`、`.portable.m4a`、`.compact.opus`；同时检查 manifest 与 JobId。
4. 递归扫描排除项目报告目录、队列元数据、partial、sample、临时文件和已确认的项目生成物。
5. 全部目标路径在任何正式编码之前完成预检；跨多输入根、不同媒体类型的碰撞也必须检查。
6. `Overwrite` 只允许覆盖本工具拥有、来源指纹和目标策略能够验证匹配的既有产物；绝不允许覆盖源文件或未登记文件。
7. 发布前再次检查源文件大小、mtime 和指纹；源发生变化则停止发布。

---

## 6. 复盘、报告与迭代需求

### 6.1 报告、日志与队列 JSON 的路径分离

媒体文件写入源目录，不代表所有日志/JSON 都必须散落在每个媒体文件夹。输出设置必须把四类产物分开：

- `MediaOutputLocation`：压制后的媒体文件放在哪里。
- `ReportLocation`：CSV、JSONL、summary、Markdown 和复盘报告放在哪里。
- `LogLocation`：队列运行日志、引擎文本日志和诊断日志放在哪里。
- `StateLocation`：`queue-v1.json`、`queue-events.jsonl`、队列锁等运行时 JSON 放在哪里。

| 路径 | 默认 | 可配置方式 |
|---|---|---|
| `StateLocation` | `%LOCALAPPDATA%\FFmpegBatchEncoder\queue` | 配置 `paths.stateDir` 或 CLI `--state-dir`；一个实例绑定一个 StateLocation |
| `LogLocation` | `%LOCALAPPDATA%\FFmpegBatchEncoder\logs`；CLI 默认保持各引擎 `_logs` | 配置 `paths.logDir` 或 CLI `--log-dir` |
| `ReportLocation` | `Central`（`%LOCALAPPDATA%\FFmpegBatchEncoder\Reports\<RunId>`） | `Central` / `SourceRoot` / `Custom`，或 CLI `--report-location` + `--report-dir` |
| 产物 sidecar | 与产物同目录 | **不可配置**：`.ffmpeg-batch.json` / `.image-batch.json` / `.audio-batch.json` 是续跑身份，移动会导致重压或误判 |

`ReportLocation` 三种模式：

| 模式 | 行为 |
|---|---|
| `Central` | 桌面端默认：`%LOCALAPPDATA%\FFmpegBatchEncoder\Reports\<RunId>`；集中管理、不污染媒体目录 |
| `SourceRoot` | 在每个输入根目录下写入专用 `_ffmpeg-reports\<RunId>`；适合报告与素材一起备份 |
| `Custom` | 用户指定报告根目录；按 RunId 分批次保存 |

优先级：**CLI 参数 > 配置文件 `paths.*` > 默认值**。相对路径按配置文件所在目录解析；支持环境变量展开。目录不存在时自动创建；不可写、盘符不存在或 UNC 断开时记 WARN 并回退默认目录，不因此中止编码。

CLI 现有 `_logs` 位置保持兼容；桌面队列优先使用 Central。源目录输出时，是否把报告复制到 SourceRoot 由用户明确开启，不能因为选择 SourceDirectory 就自动在每个目录创建报告目录。

配置文件示例：

```json
{
  "paths": {
    "stateDir": "D:\\FBE\\state",
    "logDir": "D:\\FBE\\logs",
    "reportLocation": "Custom",
    "reportDir": "D:\\FBE\\reports"
  }
}
```

### 6.2 每个 Job 必须保留的数据

- `RunId`、`QueueId`、`JobId`、attempt、开始/结束 UTC 时间。
- 源文件路径、媒体类型、大小、mtime、指纹模式和 SHA-256（依照现有引擎策略）。
- 目标文件路径、目标格式、目标位置模式；未发布时目标字段为空并保留计划目标。
- 实际引擎和版本：FFmpeg、FFprobe、libvips、AMF 驱动能力（可获取时）。
- Profile、配置快照、有效编码参数、参数签名；记录“请求值”和“实际生效值”。
- 预估 FPS / speed / 输出大小 / 节省比例 / 置信度；实际 FPS / speed / 输出大小 / 节省比例。
- 编码耗时、完整任务耗时、预估误差、验证耗时。
- 状态、跳过/失败原因码、ValidationLevel、是否回退编码器、温控事件摘要。

### 6.3 报告文件

每个 RunId 形成：

```text
Reports/<RunId>/
  run-summary.json
  run-summary.md
  jobs.csv
  events.jsonl
  environment.json
  settings-snapshot.json
  benchmark-summary.json        # 有基准数据时
  logs/                         # 按 JobId / 引擎保存的必要诊断日志
```

`Reports/` 是 `ReportLocation` 的根：默认 Central，可改 SourceRoot 或自定义目录。队列运行日志默认写 `LogLocation`（`%LOCALAPPDATA%\FFmpegBatchEncoder\logs`）；报告包内 `logs/` 只收集该 RunId 所需的诊断副本。队列运行时 JSON 不在 Reports 下，走 `StateLocation`。

逐文件输出旁仍保留媒体引擎自己的 sidecar：

- 视频：`<output>.ffmpeg-batch.json`
- 图片：`<output>.image-batch.json`
- 音频：`<output>.audio-batch.json`

队列本身的 `queue.json` / `queue-events.jsonl` 存放在 `%LOCALAPPDATA%`，不与媒体输出混合。

### 6.4 复盘报告至少包含

- 本次处理文件数：成功、失败、低收益跳过、已是最优格式跳过、冲突、取消、未支持格式。
- 源总字节数、输出总字节数、节省字节数、整体 ReductionPercent 和 CompressionRatio。
- 按媒体类型、Profile、编码器、源格式/分辨率、目标格式分组的结果。
- 预估 vs 实际：ETA 偏差、预计输出体积 vs 实际输出体积。
- 性能：FPS、实时倍速、单文件耗时分布、队列总耗时；CPU/GPU 温度和功耗只在传感器确实可用时记录。
- 质量和完整性：视频完整解码/结构验证等级；图片格式、尺寸、色彩/alpha/元数据验证；音频 codec、采样率、声道、位深、无损/有损策略。
- 所有失败和跳过项的稳定错误码及可定位日志。

### 6.5 Review Bundle

提供“导出复盘包”操作，按 RunId 打包上述报告、设置快照、环境信息和相关 manifest 副本。默认不包含原始媒体或压缩媒体内容；支持路径脱敏（只保留根标签/相对路径）后分享。报告包应能独立解释本次运行使用了什么参数和版本。

### 6.6 保留策略

- 默认不自动删除已生成报告和 manifest；用户可按日期或 RunId 清理。
- UI 清理“已完成队列项”只影响队列展示，不删除媒体文件、sidecar 或报告。
- 日志达到大小上限时轮转，保留轮转索引；不得静默覆盖旧 RunId 报告。

---

## 7. 队列与任务交互

### 7.1 状态

> **现状注（V3.29.69）**：下面这一串 18 个状态是设计稿。实现里持久化的只有 7 个段状态（`Pending` / `Running` / `Completed` / `Skipped` / `Failed` / `Cancelled` / `Interrupted`）与 5 个批次状态（`Idle` / `Running` / `Paused` / `Completed` / `Cancelled`）；"降温等待""疑似卡住"这类是显示层派生（`docs/GUIDED-FLOW.md` §6），不进快照。见 §0。

本文的 Job 指 Batch 内的 Segment；Batch 创建时绑定唯一 `MediaKind`，Batch 全部 Segment 终态后释放类型锁。

`Discovered → Probing → Ready → Pending → Estimating → Running → Verifying → Publishing → Completed`。

另有 `Paused`、`Cancelled`、`Interrupted`、`Failed`、`SkippedLowGain`、`SkippedExists`、`SkippedUnsupported`、`OutputConflict`、`SourceChanged`。

队列暂停只停止下一项派发；停止当前任务是协作取消，不能直接杀 UI 线程。正在运行的任务在应用崩溃后重启时必须标为 Interrupted。

### 7.2 调度

- 首发 `MaxActiveJobs=1`；Queue Worker 一次只服务一个 Batch，而每个 Batch 只绑定一种媒体类型。
- 同类型新任务作为 Pending Segment 追加到当前 Batch 尾部；其它类型在导入入口直接拒绝，不建 Batch、不入队。
- 等待 Segment 可上移/下移；Running 项不能重排。
- 图片引擎即使支持 `-MaxWorkers`，由 Queue Worker 调用时默认强制为 1；未来经过独立稳定性验证后才考虑启用受限图片并行。
- 当前任务运行时不再启动新的 GPU 试编码；新入队任务先使用历史基准给 ETA，轮到执行再校准。
- Batch 全部 Segment 进入终态后释放类型锁；释放前不允许切换媒体类型。

### 7.3 追加任务导入摘要

每次导入显示：新增数量、重复数量、已完成数量、不支持数量、探测失败数量、类型不符被拒绝数量、文件夹扫描进度。导入与探测必须异步，不冻结主窗口。

---

## 8. 设置与默认值

### 8.1 输出设置

| 设置 | 推荐初始值 | 说明 |
|---|---|---|
| 视频输出位置 | `MirrorDirectory`（兼容现有默认） | 用户可改为 SourceDirectory |
| 图片输出位置 | `MirrorDirectory`（兼容现有默认） | 已支持 SourceDirectory，直接复用 |
| 音频输出位置 | `MirrorDirectory` | 用户可按无损/便携预设覆盖 |
| 状态目录 `StateLocation` | `%LOCALAPPDATA%\FFmpegBatchEncoder\queue` | `queue-v1.json`、`queue-events.jsonl`、队列锁 |
| 日志目录 `LogLocation` | `%LOCALAPPDATA%\FFmpegBatchEncoder\logs` | 队列/引擎诊断日志；可指定任意可写目录 |
| 报告位置 | `Central` | CSV/JSONL/summary/Markdown/Review Bundle；可自定义 |
| 保留原文件 | 强制开启 | 不提供关闭选项 |
| 覆盖未登记目标 | 禁止 | 仅可复用本工具已验证的产物 |

### 8.2 队列设置

| 设置 | 推荐初始值 |
|---|---|
| `MaxActiveJobs` | 1，首发锁定 |
| `MediaTypeLock` | 单类型锁；Batch 结束前拒绝其它媒体类型 |
| `RecursiveFolderImport` | 开启 |
| `WaitForStableSource` | 开启 |
| `DuplicatePolicy` | Skip |
| `RetryAttempts` | 0，用户手动重试 |
| `EstimateSampleSeconds` | 8 秒（视频引擎基准；新增任务不抢占当前编码） |
| `ReportRetention` | NeverAutoDelete |

### 8.3 参数快照

每个任务进入 Ready/Pending 时锁定一份 settings snapshot。全局设置变更只影响之后新建的任务；等待中的任务允许显式“应用新设置”，并重新计算输出路径和冲突检查。

---

## 9. UI 信息架构

> **现状注（V3.29.69）**：本节是 WPF 主窗口的七块布局，**该前端已作废**。实际界面是 TUI 五页（待命页 / 预检卡 / 运行页 / 汇总页 / 设置页），信息项基本对应，但组织方式不同：批次配置与汇总在顶栏两行，当前任务一行，逐文件结局在列表，日志与"已处理"列表走 `Ctrl+R`。键位与各页细节见 `docs/CLI-AND-TUI-USAGE.md`。

主窗口分为：

1. 顶部环境状态：GPU/AMF 状态、FFmpeg/FFprobe/libvips 版本、输出磁盘空间、当前批次类型与类型锁状态。
2. 拖放区：只接受与当前批次同类型的文件/文件夹；队列为空时一次只能加入一类，混合输入整次拒绝并列出各类数量。
3. 队列控制：添加文件/目录、开始、暂停、继续、停止当前、取消整批、清理完成。
4. 队列表：按 Batch 分组（批次类型、状态），批次内按 Segment/文件显示源位置、目标位置、Profile、编码器/格式、进度、ETA、预计/实际收益、状态。
5. 当前任务详情：当前阶段、FPS/speed、温度/功耗可用情况、日志摘要。
6. 报告与历史：RunId、批次汇总、过滤、打开报告、导出 Review Bundle。
7. 设置：各媒体输出位置、状态目录、日志目录、报告位置/目录、递归、收益门槛、视频/图片/音频 profile；路径变更需校验可写，并在导入预览中显示实际落点。

拖放区只负责输入，不作为输出设置。输出路径必须在设置页和导入预览中均可见，避免用户以为文件会输出到某个目录。

---

## 10. 非功能需求

- **安全**：UI 使用 `ProcessStartInfo.ArgumentList`，禁止 `Invoke-Expression` / `cmd /c` 拼接用户路径；源文件只读；目标路径冲突 fail-closed。
- **不移动源文件**：导入只记录路径与元数据，不 Copy/Move/Rename/Delete；队列数据写 `StateLocation`（默认 `%LOCALAPPDATA%`），不写源目录。
- **路径可配置**：`StateLocation`、`LogLocation`、`ReportLocation` 可由配置/CLI 指定；启动时校验可写，失败回退默认并告警；sidecar manifest 固定在产物旁，不随路径设置移动。
- **单类型批次**：Batch 绑定 `MediaKind`；同类型可追加 Segment，其它类型在入口拒绝；批次结束前不切换类型。
- **稳定**：单实例锁、Windows Job Object 管理子进程树、原子队列快照、partial 清理、崩溃恢复。
- **兼容**：现有 CLI、`Run-NightBatch.ps1` 和已有 manifest 不因桌面队列而强制迁移；新参数可选。
- **可观测**：机器协议使用 Progress JSONL / Result JSON / CancelFile，不解析本地化控制台文本作为主要接口。
- **隐私**：本地运行，无云端上传；Review Bundle 提供路径脱敏；不把媒体内容打入日志。
- **资源**：队列默认一个活跃 Job；样本估时不可在当前任务期间额外占用 GPU；长任务展示温控数据缺失状态，不能声称实时保护已生效。
- **可维护**：媒体引擎独立；视频/图片/音频 manifest schema 分开；跨媒体共同字段通过契约测试保持一致。

---

## 11. 验收标准

### 11.1 动态队列

- [ ] 视频 A 运行中，拖入视频 B：A 不重启，B 作为 Pending Segment 追加。
- [ ] 视频 A 运行中，拖入图片 C、音频 D：直接拒绝，不建批次、不入队、不复制；提示当前类型锁。
- [ ] 视频批次全部完成后释放类型锁，才能添加图片 C 或音频 D。
- [ ] 混合输入（视频+图片+音频）在队列为空时整次拒绝，列出各类数量；已锁定时只接受同类型。
- [ ] 队列暂停时可继续追加同类型；Resume 后才派发。
- [ ] 取消当前任务后，后续 Pending Segment 不丢失；FFmpeg 进程树退出，JobId partial 清理。
- [ ] 取消整批后释放类型锁，可切换媒体类型。
- [ ] 应用在 Running 期间强退，重启后任务为 Interrupted，不能误标 Completed。
- [ ] 导入前后源文件 `Length/LastWriteTimeUtc/SHA-256` 不变；队列快照不写入源目录。
- [ ] 自定义 `StateLocation`：`queue-v1.json`、`queue-events.jsonl`、队列锁都落在指定目录；默认路径不生成副本。
- [ ] 自定义 `LogLocation` / `ReportLocation`：队列日志、引擎日志、CSV/JSONL/summary/Markdown 落在指定目录；产物 sidecar 仍在产物旁。
- [ ] 目录不存在时自动创建；不可写/UNC 断开时回退默认目录并记 WARN，编码不中断。
- [ ] 路径含空格、中文、`[]`、超长路径时可用；第二个实例不能抢占同一 `StateLocation`。

### 11.2 源目录与外部目录输出

- [ ] 视频 `OutputMode=source` 产物写在视频原目录，命名不覆盖源，旧行为兼容。
- [ ] 图片 `OutputMode=source` 产物写在图片原目录，支持 Source/JPEG/PNG/WebP 目标扩展映射。
- [ ] 图片源目录输出递归扫描不会把 `.optimized.*` 或其 sidecar 再次加入队列。
- [ ] 音频 source 输出使用 `.archive/.portable/.compact` 后缀。
- [ ] 任一输出目标与源文件相同，或与其他 Job 目标相撞，必须阻止。
- [ ] 已存在但无本工具 manifest 的目标不能自动覆盖。
- [ ] 多个源目录导入到外部目录时保留输入根标签和相对目录结构。
- [ ] 源文件在处理期间被修改，发布前检测并拒绝发布。

### 11.3 报告与复盘

- [ ] Central / SourceRoot / Custom 报告位置都能生成完整 RunId 报告。
- [ ] 每个终态任务在 CSV 和 JSONL 中有唯一 JobId、源/输出路径、参数快照、时间、字节、收益和验证字段。
- [ ] Run Summary 按当前 Batch 的媒体类型汇总；跨类型对比走历史报告，不混用单位和质量口径。
- [ ] Review Bundle 可解压并独立读取；包含环境、参数、报告，不含媒体数据。
- [ ] 路径脱敏选项生效；报告默认不自动清理。
- [ ] 改变会影响输出像素/字节的参数后，策略签名变化；只改报告路径/日志保留不导致重压。

### 11.4 回归与媒体质量

- [ ] 现有 `Test-Regression.ps1`、`Test-Image-Regression.ps1`、`Test-Media-Contract.ps1` 及相应专项测试全绿。
- [ ] 视频、图片、音频各至少选取一批真实素材完成端到端验收。
- [ ] 低收益/输出变大时，按各媒体策略决定跳过或显式格式转换，不误报成功压缩。
- [ ] 所有失败、取消和低收益路径均验证源文件指纹不变。

---

## 12. 里程碑与工作量估算

> **现状注（V3.29.69）**：M0–M6 均已发生，**只有 M5 的 WPF 分支作废**（改由 TUI 交付）；M4 的"报告/复盘"实际只做了持久化与历史查询，`Reports/<RunId>/` 与 Review Bundle 没做（§0 第 6 行）。下表保留原始估算，不作进度声明。

| 阶段 | 工作内容 | 主要交付 | 估计工作量 |
|---|---|---|---:|
| M0 PRD/接口冻结 | 输出路径、队列状态、报告 schema、音频策略 | PRD + 技术设计 + JSON 契约 | 1–1.5 人日 |
| M1 Queue.Core | 状态机、单 Worker、去重/重排、JSON 持久化 | 可单测队列核心 | 2–3 人日 |
| M2 引擎机器接口 | Video/Image/Audio 的 Progress/Result/Cancel 接口（已交付）；桌面侧适配器 | 引擎契约 + 适配器 | 0.5–1 人日 |
| M3 输出路径统一 | Image SourceDirectory（已交付）、Video GUI 参数映射、Audio 输出策略、碰撞预检 | 输出策略与源文件保护 | 1–1.5 人日 |
| M4 报告/复盘 | RunId 报告、Review Bundle、检索和路径脱敏 | CSV/JSONL/JSON/Markdown/ZIP | 1.5–2.5 人日 |
| M5 前端 UI | 拖放/路径输入、队列表、设置、历史报告、交互控制；WPF 或 TUI | 桌面前端 | WPF 2–3；TUI 1–1.5 |
| M6 恢复/验收/打包 | 崩溃恢复、真实素材回归、发布包 | Windows x64 发布版 | 2–3 人日 |

按 V3.24.0 基线重估：**核心队列 MVP（入队/追加/取消/恢复）TUI 4–6 人日、WPF 7–9 人日；含报告/Review Bundle/完整验收 TUI 8–12 人日、WPF 9–14 人日**。引擎接口、图片源目录输出、独立音频引擎已完成，不再重复计入。工作量为开发估算，不是承诺工期；质量取决于真实 Windows/AMF/libvips 回归。

---

## 13. 风险与控制

| 风险 | 后果 | 控制措施 |
|---|---|---|
| 图片输出在源目录内导致重复扫描 | 反复压缩、文件数膨胀 | 保留 `.optimized` 命名、sidecar、明确排除规则、回归测试 |
| 不同输入映射到同一目标 | 静默覆盖 | 所有队列项跨媒体类型预检目标，冲突 fail-closed |
| 输出盘空间不足 | 中途失败 | 估算、预留空间、partial 与源分离策略 |
| 新任务导入时启动样本编码 | 干扰正在运行的 GPU 任务 | 运行期间仅轻量探测，轮到任务才估时校准 |
| 队列快照与事件流不一致 | 恢复状态错误 | 原子快照 + JSONL 事件序号/校验，启动时修复到最后有效事件 |
| 报告带出绝对本地路径 | 隐私泄露 | Review Bundle 默认可选择路径脱敏，不包含媒体文件 |
| 把有损音频转码当无损归档 | 音质不可逆下降 | Archive 默认只做无损路径；有损预设二次确认 |
| 桌面端和 CLI 参数漂移 | 同一个 profile 产物不同 | 桌面端只调用现有引擎；参数快照、契约测试 |

---

## 14. 产品决策记录

| 决策 | 结论 | 原因 |
|---|---|---|
| 桌面技术 | .NET 10 WPF + Queue.Core；TUI 为轻量备选，共用 Queue.Core | 原生 Windows 拖放、后台进程和队列线程模型较直接；拖放非必须时 TUI 成本更低 |
| 媒体类型边界 | 单类型锁，一个 Batch 只处理一种类型；其它类型直接拒绝 | 避免混排导致参数/输出/进度口径混乱，行为可预期 |
| 拖放语义 | 只是入队入口，不移动/复制/改名源文件 | 源文件安全，队列只存引用 |
| 媒体输出与报告分离 | 必须 | 源目录可放媒体，但不应被迫散落大量日志 |
| 源目录输出 | Video/Image/Audio 分类型可选 | 便于边处理边复核，并保留原件 |
| Image 是否进入队列 | 纳入首发 | 项目已存在 `Compress-Image.ps1`，不应在桌面队列中人为缺席 |
| 报告默认位置 | Central | 防止多个源目录出现多份散乱批次日志 |
| Review Bundle | 首发包含 | 让用户可以对版本、参数与收益做可重复比较 |
| 并发 | 默认单 Worker | 优先系统稳定与 GPU 温度，而非并发吞吐 |
| 任务设置快照 | 入队时锁定 | 避免全局设置变化导致排队任务含义漂移 |

> **现状注（V3.29.69）**：上表"桌面技术选 WPF"已作废（只留脚本 / CLI / TUI）；"单类型锁"已被混合批次修订为"活动批次绑了具体类型时才锁"。其余决策仍成立，但"报告默认位置 Central"对应的 Central 报告目录本身未实现。见 §0。

---

## 15. 交付物清单

> **现状注（V3.29.69）**：下文是 V3.23.0 立项时列的交付物。实际交付口径以仓库为准——WPF 桌面端与安装包**不在其中**（前端为 TUI，发布走 `Publish-Queue.ps1 -Bundle`，V3.29.61）；`Reports/<RunId>/` 与 Review Bundle 的相关测试同样不存在。

V3.23.0 发布前必须交付：

- `docs/PRD-V3.23.0-MEDIA-QUEUE.md`（本文）
- `docs/V3.23.0-MEDIA-QUEUE-DESKTOP-PLAN.md`
- `docs/OUTPUT-AND-REVIEW-ARTIFACTS.md`
- Queue.Core 源码与单元测试
- WPF 桌面端源码、安装/便携包和使用文档
- 视频/图片/音频引擎机器接口与集成测试
- 图片 `OutputMode=source` 实现及专项回归
- 输出碰撞、递归排除、源文件不变、Review Bundle 测试
- `CHANGELOG.md`、`README.md`、版本与迁移说明

**发布判定：** PRD 和技术方案评审通过不等于功能已交付。只有代码、文档、真实 Windows 测试及回归矩阵全部完成，才能把本 PRD 状态从"待评审/未实现"改为"已实现/已验收"。

> **当前判定（2026-12-10，V3.29.69）**：队列主链路已实现并有用例支撑，状态改为**已实现**；但按上面这条判定，"全部完成"并不成立——§6 的报告/复盘（`Reports/<RunId>/`、`jobs.csv`、`settings-snapshot.json`、Review Bundle）整块未做，等待段重排、逐任务自定义输出、ETA 置信度也未做。所以本次标的是"主链路已实现、报告与复盘未实现"，不是"已验收"。逐条见 §0。
