# V3.30 架构与方案（基于 V3.29.20 代码核对）

- 日期：2026-12-07（修订版；上一版基线 V3.29.15）
- 核对对象：工作区 `main` @ `d423e9f`，包版本 3.29.20（`VERSION.txt`）
- 取代：`FBE-V3.30-Architecture-Pack` 中与代码不符的部分（见 §2）；WPF 前端与 OLE 拖放接收端作废（§1）
- 版本漂移：本文核对于 3.29.20；之后到 3.29.128 的改动见 `CHANGELOG.md`，本文未逐条复核，引用前先对一下当前代码；截至 3.29.127 的路线图实际状态见下方 §0（只对有直接证据的条目下结论）。
- 方法与限制：静态阅读（`queue/src` 全部核心文件、三个引擎的清单与队列接口段、`Publish-Queue.ps1`、`Repair-ResumeManifest.ps1`、README/CHANGELOG）+ 实跑 `Test-Docs-Consistency.ps1`（PASS 38 / FAIL 0）。**未构建、未跑 `selftest` 与引擎自检**；"已验证"指读到了对应代码行。

## 0. 截至 V3.29.128 的实际状态（2026-12-13 补记、2026-12-14 组合矩阵收官、2026-12-20 Phase 0 可靠性修复与 Phase 1 全部拆分、2026-12-21 Phase 2 队列拆分与 Phase 3 报告/复盘后更新、2026-12-23 V3.29.128 报告加固）

补记方法：只对有直接证据（本文正文与 §6 批注、README 测试条目、CHANGELOG、代码阅读）的条目下结论，其余标“未逐条复核”。

- **R1 正确性**：①②③ 已交付（3.29.21/22/23，正文与 §6-A 批注）；④ 反射克隆自检未逐条复核。
- **R2 入口**：`fbe-queue-add.cmd` Send To 入口已交付（V3.29.57，README 收录）；`--list`/`--stdin` 与 Intake 拆分的落地版本未逐条复核（基线 3.29.20 后 100+ 补丁未对账）。
- **R3 契约**：已交付——schemaVersion/engine 三引擎 result/progress 必带、读取层按 v0 兼容 + 契约拒绝、PackVersion 主版本拒绝（`Test-Engine-Contract.ps1`，README 收录 V3.29.54；`EngineRunner.cs` 已读到对应实现）。
- **R4 发布**：已交付——`-Bundle`（V3.29.61 起，`Test-Publish-Bundle.ps1`），解压即用端到端 V3.29.80 起进回归，2026-12-10 笔记本实测全绿；**异地另一台 Windows 已验**（V3.29.137，2026-12-25 在 DESKTOP-B6LNKIE 实跑 `Verify-Bundle-OnNewMachine.ps1`：21 PASS / 1 SKIP / 0 FAIL，SKIP 为缺 libvips）。
- **R5 机会性**：图片发布清理旁车旧清单已交付（V3.29.24，`Compress-Image.ps1`）；§8 文档对齐第 1–5 条已闭环（含 V3.29.64 新增的 9.10 参数对账）；Settings/Dispatch partial 未逐条复核。
- **开放项收官（2026-12-14，V3.29.122）**：2026-12-13 review 提出的两项开放项均已解决——温控 × 利用率节流组合真机矩阵 6 场景跑完（PASS 25/0），并修复其暴露的引擎缺陷（点源覆盖温控探针参数，P-003 已解决）；QueueStore 隔离文件名同秒碰撞已修（P-004 已解决）。任务书见 `docs/ISSUES.md`。
- **Phase 0 可靠性修复（2026-12-20，V3.29.123）**：按 2026-12-20 重构评估报告的 Phase 0 落地——六个 dotnet 桩测试的目标框架改为跟随项目声明 `net10.0`（新增 `TestKit.DotnetStub.ps1` 的 `Resolve-FbeStubTargetFramework`，不再看已装运行时最高主版本）；`EngineContract` 拒绝带 `schemaVersion` 但缺/空白 `engine` 的结果；`EngineRunner` 从启动进程起进入统一 try/finally 所有权边界（`Assign` 异常注入自检）；新增真实卷发布回归 `Test-Publish-RealVolume.ps1`（本机 NTFS 跨卷 + FAT32 可移动卷均通过）。Phase 1–4 结构性拆分未动，登记在 `docs/ISSUES.md` P-005 与 `docs/ENV-VERIFICATION-MATRIX.md`。
- **Phase 1 视频引擎拆分（2026-12-20，V3.29.124）**：按 P-005 把 `Compress-Video.ps1`（5,076 行）拆成入口脚本（1,031 行，只留 `param`、环境/路径/运行态、批次主流程与顶层点源）+ `lib\video\*.ps1` 11 个职责模块（78 个函数逐字搬迁，共享脚本作用域）；外部 CLI/参数/编码参数/输出/清单/事件不变，同素材旧/新产物 SHA-256 相同。文档契约 145 项、`Test-*.ps1` 61 个（新增 `Test-Video-Module-Split.ps1` 16 项）。Phase 1 其余项随后在 V3.29.125 完成，见下条。
- **Phase 1 其余拆分（2026-12-20，V3.29.125）**：`Compress-Image.ps1` 2,819→1,165 行、50 个函数拆到 `lib\image\*.ps1` 11 个模块；`Compress-Audio.ps1` 1,028→526 行、24 个函数拆到 `lib\audio\*.ps1` 6 个模块；`Measure-Gpu-Counters.ps1` 963→406 行、14 个顶层函数拆到 `lib\gpu\*.ps1` 2 个模块（`Get-ColumnStats` 保留 `Get-GpuRunStatistics` 体内嵌套）；`lib\Fbe.Common.ps1` 782→42 行兼容入口，25 个函数拆到 `lib\common\*.ps1` 6 个模块（点源相对 lib 的 `common`）。同素材对照音频/图片产物 SHA-256 与拆分前一致；新增 4 个模块边界测试（14/14/14/15 项）。文档契约 149 项、`Test-*.ps1` 66 个。P-005 Phase 1 全部完成；评估报告 Phase 2–4 仍未动。
- **Phase 3 RunReport / Review Bundle（2026-12-21，V3.29.127）**：`Fbe.Queue.Core/RunReport.cs` 新增 `RunReportWriter` / `ReviewBundleExporter` / `EngineVersionProbe`，`QueueService.Reports.cs` 接入批次收工/整批取消自动生成与 CLI/TUI 按需生成/导出；每 RunId 落 `run-summary.json/.md`、`jobs.csv`（45 列）、`events.jsonl`（统一信封）、`environment.json`、`settings-snapshot.json`（请求设置 + 期望/实际编码器与有效参数 + `configurationSignature`）、`engine-versions.json` + `logs/`、`manifests/`，不复制媒体；`bundle` / TUI `Ctrl+B` 导出 zip 且支持 `--sanitize` 脱敏绝对路径并永不打包媒体。摘要把引擎事件里的资源节流（温控/GPU 占空比）与主动降质（`gpu-util-downshift` / `low-gain-retry`）分开计数，属 Phase 4 可代码化部分；真实片源质量基准、AMF CQP vs x265 CRF 对照与图片内存曲线仍待真实素材/真机。selftest 核心 299 / `--engines` 322，文档契约 150，`Test-*.ps1` 66 个。**V3.29.128 评审批次 1 加固（2026-12-23）**：脱敏补齐正斜杠路径/`file:///`/机器名/用户名段；未完成批次报告（仍有活动段时）不设事件窗口上界，不再因溢出或按已完成段提前收口吞队列事件；`QpI/QpP` 仅 AMF CQP 填写、`QualityTarget` 按速率控制取值、视频清单验证级别按扁平布尔字段解析；跳过项退出体积/收益汇总并单列 `skipped`；`jobs.csv` 带 UTF-8 BOM；重生成清空 `logs/`、`manifests/` 并只统计本次拷贝日志，manifest 同名副本加后缀；Worker 自动报告移到 `segment-finish` 之后。批次 2（导出/生成阻塞：复盘包两遍流式读写、`SafeReadLines` 逐行流式、三引擎并发探测、Worker/取消自动报告与 TUI `Ctrl+B` 后台执行）与批次 3（`conflict` 计数、cancelled 不进 errors、`events.jsonl` 按时间排序并读轮转文件、CSV 公式注入防护、`SafeRunId` 拒 `.`/`..`、签名排除 `VipsPath`、`--sanitize/--report-dir` 按命令校验、`LogPath` 不回退绝对路径、视频清单 `sourceFps` 与音频清单 `ffmpegVersion`、质量目标口径统一）均已在 V3.29.128 内处理。**V3.29.129**：`ReportLocation` 补齐 `source-root`（中央报告 + 源根 `_ffmpeg-reports\<RunId>` 副本，`run-summary.json` 增加 `reportLocation`/`reportLocations`）与 `<stateDir>\report-location.json` 持久化 `reportLocation`/`reportDirectory`（独立配置文件，不碰 `queue-v1.json`），CLI 新增 `--report-location central|source-root|custom`（仅 `report`/`bundle`，显式参数写回配置）。
- **Phase 2 队列系统内部拆分与 3.4 收敛（2026-12-21，V3.29.126）**：`QueueService.cs` 1,494→320 行，拆出 `QueueService.Lifecycle.cs`（510 行）/ `.Gpu.cs`（121）/ `.Worker.cs`（195）/ `.Outcome.cs`（283）/ `.Progress.cs`（98）；`EngineRunner.cs` 1,421→628 行，拆出 `BatchSettingsEngineAdapter.cs`（BatchSettings→引擎参数适配层）、`EngineArgumentBuilder.cs`、`EngineProgress.cs`（不可变 `EngineProgressUpdate` 记录）、`EngineResultReader.cs`、`EngineProcessSupervisor.cs`，SelfTest/Preflight 依赖的兼容转发入口保留；`SelfTest.cs` 5,263 行拆为 6 个 `partial` 文件（入口与共享设施 / Core / Runtime / Storage / Engine / Gpu），selftest 核心 299 / `--engines` 322。评估 3.4：公开 `CurrentBatch` / `Defaults` / `RunningSegment` / `SegmentsSnapshot` / `History` 一律返回深拷副本，新增 internal `LiveCurrentBatch` / `LiveDefaults` 仅自检注入；`EngineRunner.RunAsync` 增加 `progressSync`，`QueueService.Worker` 传 `_gate` 锁包装，引擎逐行进度解析（`EngineProgressUpdate.ApplyToGroup`）与 `OnGroupProgress` 全部收进队列锁内，不再有锁外进度写入。`Test-Docs-Consistency` 改为同时扫描 `EngineRunner.cs` 与 `EngineProgress.cs`（含 `Stage` 属性）；文档契约 149 项保持全过、`Test-*.ps1` 66 个不变。

## 1. 方向与边界

1. 前端只有三种：**脚本执行、CLI、TUI**。不做 WPF / 桌面 GUI。`queue/README.md:157` 的"需要 WPF 前端"、`:277` 的"真 OLE 拖放（需 WPF）"，以及 `docs/V3.23.0-MEDIA-QUEUE-DESKTOP-PLAN.md` 的 WPF 路线，按本文件作废（§8）。
2. "从 Everything 选中直接入队"用**命令行入口**解决（§4.4），不依赖 OLE 拖放。
3. 保持：三个 PowerShell 引擎、单 Worker、单写入者、JSON 原子快照 + JSONL 事件、批次设置冻结、源文件只读。这些在代码里已经成立。
4. 变更原则：每项独立提交；编码参数、产物命名、清单 `kitVersion` 不动；先修正确性，再加能力。

## 2. 基线核对：此前判断 vs V3.29.20 实情

| # | 此前的说法 | 代码实情（V3.29.20） | 结论 |
|---|---|---|---|
| 1 | 需要统一 `ImportService`、拆 Preview/Commit | `ImportService.Scan` 是唯一扫描入口；`QueueService.Add` 锁外扫描、锁内重新去重；没有"预览后等人确认"的前端 | 不拆（ADR-004） |
| 2 | 输出目录排除要按路径段 | `MediaKinds.IsUnder` 已按目录 + 分隔符比较，`D:\out2` 不命中 `D:\out`（`MediaKinds.cs:82-91`） | 已满足 |
| 3 | 稳定性采样逐文件，1000 个文件要几分钟 | 整批共用一个窗口，按 `StableSamples` 分轮采样，只采样 120 秒内写过的文件（`ImportService.cs:8-14,100-106`） | 撤回 |
| 4 | 单实例锁未定义 | `Global\FbeQueue-<状态目录哈希>` + 无权限退 `Local\` + `Abandoned` 接管（`Program.cs:984-987,1220-1223`；`QueueTui.cs:42-46`） | 已满足 |
| 5 | 临时文件要先登记后创建 | `Register-QueueTemp` 在创建 `.partial` 前登记（`lib\video\VideoRunner.ps1:107`），清单临时文件同样（`lib\video\VideoRunner.ps1:977`） | 已满足 |
| 6 | CLI 无非交互语义 | `-y` 已交付；`add` 的管道路径在 3.29.19 统一 | 已满足 |
| 7 | 管道 `add` 静默丢设置、退出码恒 0 | 3.29.19 已改结构化请求/回执：`QueueAddRequest` 10 个字段、先校验后应用、`ExitCodeFor` 0/1/2（`Program.cs:836,852,878`） | **已修**，只剩协议层缺口（§3 P2-2） |
| 8 | 集中清单"有 sidecar 回退" | 视频 3.29.16 已加（`lib\video\VideoOutput.ps1:63-78`）、图片 3.29.20 有（`lib\image\ImageManifest.ps1:34-43`）、**音频没有**（`lib\audio\AudioOutput.ps1:5-24,Compress-Audio.ps1:294-325`） | 部分成立；音频是新缺陷（§3 P1-1） |
| 9 | `Repair-ResumeManifest` 不认识集中清单 | 3.29.16 已按"源目录 + 产物路径哈希"定位，失配报 `SKIP_OUTPUT_NOT_FOUND`（`Repair-ResumeManifest.ps1:177-245`） | 已修，原文该条删除 |
| 10 | 快照 `SchemaVersion` 只写不读 | `Models.cs:632` 唯一定义；`QueueStore.Load` 只反序列化（`QueueStore.cs:49-59`） | 成立（§3 P2-3） |
| 11 | 应拆 Domain/Application/Infrastructure 目录 | `Fbe.Queue.Core` 10 个平铺文件，`QueueService.cs` 1773 行，每天多个补丁落在这里 | 不搬目录，按需拆 partial（§4.2） |
| 12 | 需要 Attempt / DispatchGroup / EngineRun 实体 | `Segment` 已是"每文件一段"，`Attempt` + `RunGroupId` 够用 | 不加 |
| 13 | 引擎协议无版本 | 三个引擎的 progress/result 都没有 `schemaVersion`（`lib\video\VideoLog.ps1:50-75`、`lib\video\VideoLog.ps1:99-124`） | 成立（§3 P3-4） |
| 14 | 队列与引擎版本偏差无检查；发布不含引擎 | 成立。但 `Program.AppVersion` 已读 `VERSION.txt`（`Program.cs:16-32`），比对只差几行 | 成立（§3 P3-6） |

## 3. 缺口（按严重度，已按 3.29.20 重排）

### P1-1　音频清单没有读回退（3.29.20 引入，3.29.21 已修）

**证据**
- `lib\audio\AudioOutput.ps1:5-12`：`Get-AudioManifestPath` 只算集中路径（`<ManifestRoot>\<名>-<哈希16>.audio-batch.json`）。
- `Compress-Audio.ps1:294-325`：判断"目标存在"时只 `Test-Path $target.Sidecar`，没有回退。
- 对照：视频 `lib\video\VideoOutput.ps1:63-78`、图片 `lib\image\ImageManifest.ps1:34-43` 都有旁车回退。
- 3.29.20 起队列对三种媒体都传 `-ManifestDirectory`（`EngineArgumentBuilder.cs:83-89`；`SelfTest.Runtime.cs:182-190`）。

**触发**：升级到 3.29.20 后第一次续跑（旧 sidecar 在产物旁）；或改日志目录、清理 `manifests\`、换机器。

**后果**：已编码音频全部变成 `SKIPPED_UNTRACKED_EXISTING`，计入失败、退出码 1；视频/图片同场景是 `SKIPPED_EXISTS`。用户只能 `-ReplaceUntracked` 重压，等于丢了续跑。

**修法（V3.29.21 已落地）**：`Get-ExistingAudioManifestPath` 沿"集中目录 → 产物旁"找；集中清单发布成功后清掉旁车旧 sidecar；`Test-Audio-Encode.ps1` 新增 Run M（升级形态 → `SKIPPED_EXISTS`）与 Run N（集中发布后旁车已清），23 项全绿。

### P1-2　中央清单仍绑定日志目录（3.29.22 已修）

**证据**
- `EngineArgumentBuilder.cs:83-89`：源目录模式传 `-ManifestDirectory`（V3.29.22 起取固定的清单主目录，不再按 `<日志>\manifests` 现算）。
- 快照里有 `LogDirectory`（`Models.cs:647`），没有清单目录字段；F10 改日志目录只换日志。
- 3.29.16 之后后果降级：`Assert-NoOutputCollision` 不再把"有产物没清单"算碰撞（`lib\video\VideoOutput.ps1:109-149`），改逐文件 `SKIPPED_UNTRACKED_EXISTING`。

**后果**：无数据丢失，但改日志目录 / 清 `manifests\` / 换机器后，对应文件不能续跑，按失败计入。

**修法（V3.29.22 已落地）**：§4.5。快照新增 `ManifestDirectory`，启动时用 `ManifestPaths.Resolve` 解析一次并写回；`EngineRunner` 不再按 `<日志>\manifests` 现算。`SelfTest.Runtime.cs:182-190` 的两条"清单落点"断言改成"落在固定主目录、改日志目录不变"，另加一条解析优先级断言。

### P2-2　管道服务端：单实例、串行、无读超时、无 ACL

`QueueTui.cs:2267-2300`：每轮新建一个 `NamedPipeServerStream(..., 1, Byte, Asynchronous)`；`ReadLineAsync(ct)` 的令牌是整个 TUI 运行期共用的 `pipeCts`（`:82`），没有单连接读超时，只连不发的客户端会卡住整个循环；没有 `PipeOptions.CurrentUserOnly`；`HandleAddRequest` 在循环里同步执行（稳定窗口 2 秒 × 3 轮）。

客户端侧：`Connect(1500)` + 5 秒总预算（`Program.cs:1288,1318`），拿不到就回退抢实例锁。

这条直接决定 Everything / Send To 入口能不能用：外部工具会连续、并发地调用 `add`。

### P2-3　快照 `SchemaVersion` 只写不读（3.29.23 已修）

`Models.cs:632` 定义 `SchemaVersion = 1`，`QueueStore.Load` 不检查（`QueueStore.cs:49-59`）。旧 exe 读到新快照会按旧模型反序列化，下次 `Save` 丢掉新字段。

**修法（V3.29.23 已落地）**：`QueueStore.CurrentSchemaVersion` 作单一来源；`Load` 读到更高版本抛 `QueueSchemaTooNewException`（不隔离原文件、不退 `.bak`、不返回空快照），`Program.Main` 在进 TUI 前就拦下并退出 2；低版本走 `MigrateLocked` 补版本号并落盘，旧文件由 `File.Replace` 留成 `.bak`。

### P3-4　队列 progress / result 没有版本字段

`Write-QueueProgress` / `Write-QueueResult`（`lib\video\VideoLog.ps1:50`、`lib\video\VideoLog.ps1:99`）的负载没有 `schemaVersion`、`engine`；`Test-Queue-Machine-Interface.ps1` 只覆盖字段齐全与原子写。

### P3-5　手写深拷贝

`Segment.Clone` / `Batch.DeepClone` / `BatchSettings.Clone`（`Models.cs:159-161,335,578-589`）注释自己写明"漏了不会报错，只会显示错"。可用一条反射自检消掉。

### P3-6　版本偏差无检查；发布不含引擎

`Publish-Queue.ps1` 只拷 exe、依赖、`modes.json`，再写 `fbe-repo.txt`（`:12-20,176,252`）；`-Zip` 不含指针。队列侧只把 `VERSION.txt` 读来显示（`Program.cs:16-32`），没有和引擎的比对。

### P3-7　图片发布不清理旁车旧清单

视频发布前会删 `<产物>.ffmpeg-batch.json`（`lib\video\VideoOutput.ps1:189-198`）；图片只在读时回退（`lib\image\ImageManifest.ps1:34-43`）。集中目录被清掉时，旧旁车会被当成现行记录。

### 文档漂移

- `docs/PROJECT-PLAN.md:5` 写"当前代码版本 V3.29.13"，实际 3.29.20。
- `queue/README.md:157` 仍写"需要 WPF 前端"并引用一份不存在的 WPF-vs-TUI 评估，`docs/` 下没有这份文件；`:277` 仍写"真 OLE 拖放（需 WPF）"。
- `docs/` 下 6 份含 WPF 表述：`2026-12-06-v3.27.0-review`、`CLI-AND-TUI-USAGE`、`DESIGN-UX`、`PRD-V3.23.0-MEDIA-QUEUE`、`PRD-V3.28.0-GUIDED-FLOW`、`V3.23.0-MEDIA-QUEUE-DESKTOP-PLAN`。
- `Test-Docs-Consistency.ps1` 38 项全绿，但没有覆盖"PROJECT-PLAN 版本"和"引用的文档名存在"。

## 4. 目标架构

### 4.1 总览

```text
 脚本 / 计划任务         终端（TUI）               Everything / Send To / 资源管理器
        │                    │                              │
        └── fbe-queue CLI ───┴──────── 命名管道 IPC v1 ──────┘   （一个 owner）
                                  │
                   ┌──────────────▼───────────────┐
                   │ Fbe.Queue.Core（同一程序集）   │
                   │  Intake（导入+入队 一条车道）  │
                   │  QueueService（状态/调度）     │
                   │  PreflightService（视频计划）  │
                   │  EngineRunner（进程/Job Object）│
                   │  QueueStore（快照 + 事件）     │
                   └──────────────┬───────────────┘
                                  │ 命令行参数 + progress.jsonl / result.json
              Compress-Video.ps1 · Compress-Image.ps1 · Compress-Audio.ps1
                                  │
                      产物 · 清单（Manifest 链，§4.5）· 日志
```

### 4.2 Queue.Core 内部边界：按需拆，不搬目录

不新建 Domain/Application/Infrastructure，不拆程序集（ADR-008）。`QueueService` 按职责拆 partial，每次只拆一块，且和该块的功能改动同一提交（V3.29.126 已完成全部拆分，主文件 320 行）：

| 拆出 | 内容 | 触发时机 |
|---|---|---|
| `QueueService.Intake.cs` | `Add`、`ApplyAddLocked`、混合确认、`KnownPaths` | 做 IPC v1 时 |
| `QueueService.Settings.cs` | `UpdateDefaults`、`TrySetLogDirectory`、清单目录 | 设置项再增加、需要单独测这段时 |
| `QueueService.Lifecycle.cs` / `.Gpu.cs` / `.Worker.cs` / `.Outcome.cs` / `.Progress.cs` | 生命周期/对账/重试、GPU 采样、Worker 循环、结果入账、进度落盘 | V3.29.126 Phase 2 已落地 |
| `QueueService.Reports.cs` | `GenerateReport` / `ExportReviewBundle` / `TryWriteRunReportBestEffort`，批次收工与整批取消自动落 RunReport | V3.29.127 Phase 3 已落地 |

同时加反射自检：`Segment` / `Batch` / `BatchSettings` 的每个可序列化属性都被对应 `Clone` 覆盖。

> **V3.29.58 已落地本节的第 1 行与反射自检**：`QueueService.Intake.cs`（`Add` / `ApplyAddLocked` / `ApplyMirrorRootLocked` / `KnownPaths(Locked)` / 四段文案），`QueueService` 主文件 1941 → 1492 行、类声明加 `partial`，调用点零改动（状态字段与 `_gate` 仍在同一个类型里，扫描在锁外、`ApplyAddLocked` 在锁内的顺序不变）。反射自检按"全部属性改成探测值 → 克隆 → 逐属性比对"做，列表/字典/嵌套设置/`List<Segment>` 按内容比且额外要求是新对象；反向验证过（删一行 `CancelRequestedUtc = CancelRequestedUtc` 立刻点名）。另两条：拆完 `Add` / `ApplyAddLocked` / `KnownPathsLocked` 仍在同一个类型上且没有另立 Intake 类型；每个 `RejectReason` 都有中文文案（当场补上漏掉的 `OutputRootLocked`）。`Settings.cs` 已落地；`Dispatch.cs` 的派发/取消/重试在 V3.29.126 按实际职责拆到 `Lifecycle` / `Worker` / `Outcome` / `Progress`，不再单设 `Dispatch.cs`。

> **V3.29.62 已落地第 2 行**（触发时机就是"设置项再增加、需要单独测这段时"）：`QueueService.Settings.cs` 收 `ManifestDirectory` / `SetManifestDirectory` / `TrySetLogDirectory` / `UpdateDefaults` / `RestoreDefaults`，主文件 1492 → 1350 行。同一提交里把 `UpdateDefaults` 那段手写二十多行的字段同步换成 `BatchSettings.CopyFrom`（按属性表搬）——手写那版**已经漏了** `VideoCoverPolicy` / `VideoLowGainRetries` / `AudioFallback` / `Recursive`，F10 里改封面策略或低收益重试，正在排队的批次照旧按老设置跑，界面上完全看不出来。三个例外仍由调用方显式处理：输出方式未选时不覆盖 `OutputMode` / `OutputRoot`、`MirrorRoot` 按本批次输入重算、批次里有终态段就整批冻结。自检 +4 项（`设置同步`：整表同步 / 未选不覆盖 / 字典深拷 / 终态冻结，231 → 235），反向验证过（在 `CopyFrom` 里跳过 `VideoCoverPolicy`，用例当场点名）。`Dispatch.cs` 仍等触发时机。

### 4.3 IPC v1（在 3.29.19 的信封上加，不重写）

3.29.19 已经有 `QueueAddRequest` / `QueueAddResponse` 与退出码。这一版只补协议层：

请求（UTF-8，单行 JSON，≤1 MiB）：

```json
{"v":1,"id":"<guid>","op":"add",
 "paths":["D:\\in\\a.mkv","D:\\in\\dir"],
 "overrides":{"mode":"video-movie","output":"D:\\Encoded","outputMode":"external",
              "chunkSize":1,"overwrite":false,"replaceUntracked":false,
              "order":"video-first","audioFallback":"off","forceUnstable":false}}
```

响应：

```json
{"v":1,"id":"<guid>","ok":true,"code":"accepted",
 "accepted":12,"rejected":[{"path":"…","reason":"ModeMismatch"}],
 "batchCreated":false,"mode":"video-movie","outputMode":"external","message":"…"}
```

- `op`：`hello`（回协议版本、包版本 `AppVersion`、引擎 `VERSION.txt`）、`add`、`status`。
- `code`：`accepted` / `partial` / `rejected` / `busy` / `bad-request` / `version-unsupported`。
- 退出码维持 3.29.19 的口径：有入队 → 0，全部被拒 → 1，请求本身失败/忙 → 2。
- `overrides` 与 CLI 的写默认设置项一一对应；覆盖类开关（`overwrite`、`replaceUntracked`）是**一次性**，不得写进默认设置（3.29.18 口径）。
- 服务端：`PipeOptions.CurrentUserOnly | Asynchronous`，允许多个监听实例（上限 4）；每连接 5 秒读超时与长度上限；`add` 进串行车道（`SemaphoreSlim(1)`），队列深度上限 16，超出回 `busy`，接受连接不再被扫描阻塞。
- 兼容：没有 `v` 的请求视为旧格式，按 3.29.19 语义处理并回旧结构；未知 `v` 回 `version-unsupported`，不猜。

> **V3.29.56 已落地本节**：`PipeProtocol.cs`（信封、`code`、`FromLegacy`、`ExitCodeFor`），`PipeServerHost`（4 个并行实例、`add` 一条 `SemaphoreSlim(1)` 车道、挂起上限 16 超出回 `busy`、每连接 5 秒读超时、单行 1 MiB），客户端 `Program.PipeCall`（信封请求 → 回执；连上旧 TUI 时把旧结构翻成同一形态）。`hello` 回 `queueVersion` / `engineVersion` / `packLevel`（顺带兑现 §4.6 的"hello 回包带两个版本值"）；`status` 回暂停、类型锁、批次计数与正在跑的段，`fbe-queue status` 有实例时先问它一句。`--manifest-dir` 能跟着信封过去，服务端在车道里切目录再入队——V3.29.53 那条"有实例在跑就拒绝"的限制随之解除。自检：`IPC v1` 6 项（hello / status / 未知版本 / 未知 op / 旧格式回旧结构 / manifest-dir 生效）+ 1 项真管道并发（4 实例 + 车道，两个并发 add 都拿到回执）。§4.4 的入口层已在 V3.29.57 落地；仍待 `Intake` 拆分。

### 4.4 Everything / Send To 入口（零 GUI）

- 新增 `add --list <文件>` 与 `--stdin`：UTF-8，每行一个路径，规避 CreateProcess 约 32767 字符上限。
- 提供 `fbe-queue-add.cmd` 薄包装，供 `shell:sendto` 快捷方式与 Everything 自定义命令调用。
- 需要实测：多选时是"一次启动带全部路径"还是"逐个启动"。逐个启动依赖 §4.3 的并发接入与串行车道，不会丢请求。
- 终端拖入（bracketed paste，3.29.20 起另有 90ms 整段路径兜底）保持不变，仍是 TUI 内第一入口。

> **V3.29.57 已落地本节前三项**：`Program.Parse` 新增 `--list <文件>` / `--stdin`（`ReadPathLines` 共用一个读取口径：UTF-8、每行一个路径、空行与 `#` 注释跳过），解析后不管有没有位置参数都先并入路径集合，`fbe-queue --list l.txt` 会带着这些路径进 TUI 而不是开空面板。**清单来源的路径先过 `Program.QuoteListPath` 补引号**再合并：下游 `MediaKinds.SplitInputLine` 为了处理拖拽粘贴还要按空格拆，实测不补引号时 `D:\in\不存在 的 文件.mkv` 会被拆成 3 条不存在的路径。`fbe-queue-add.cmd` 放在仓库根，与 exe 同级时直接调用、在仓库里退回 `bin\Release\net10.0`，无参数给用法并退出 2（不拉起等输入的 TUI），退出码透传；文件为 UTF-8 无 BOM + CRLF。自检 5 项（含 5000 路径不截断、中文/空格/方括号还原、cmd 无参数退出 2）。**本节最后一项（多选时一次启动还是逐个启动）仍未实测**；`Intake` 拆分也仍未做。

### 4.5 清单（Manifest）链

**原则**：清单位置与日志目录解耦；读取有链；写入只有一处；迁移工具只复制不删除。

- **主目录** `ManifestDirectory`（V3.29.22 已落地）：快照字段，启动时 `ManifestPaths.Resolve` 解析一次并写回。**升级种子**取当前 `LogDirectory\manifests`（存量中央清单就在这里），新装用 `%LOCALAPPDATA%\FFmpegBatchEncoder\manifests`；解析后持久化，不再随日志目录重算。不可写时整批不派发并把原因写进 `ErrorTail`，不静默降级。
- **读取链**（三引擎共用同一规则；三层都已实现）：
  1. 主目录 `<名>-<产物路径哈希前16位>.<后缀>.json`（视频/图片/音频都已实现）
  2. 快照里记录的历史中央目录（`QueueSnapshot.LegacyManifestDirectories`：主目录每改一次就把旧值追加进去，只增不减、去重、不含当前主目录）——**V3.29.53 已落地**。队列每次启动把它写成 `<主目录>\.legacy-dirs.txt`（一行一个绝对路径，UTF-8 无 BOM），引擎只读；`--manifest-dir` 是改主目录的唯一入口，有实例在跑时拒绝
  3. 紧挨产物的 `<产物>.<后缀>.json`（视频 3.29.16、图片 3.29.20、音频 3.29.21）
- **写入**只写主目录。命中旧位置的清单用于续跑判定；该产物下次成功发布时在主目录写新清单。视频/音频/图片在发布后都删掉该产物旁的旧 sidecar（`lib\video\VideoOutput.ps1:189-198`、音频 3.29.21、`lib\image\ImageWorker.ps1:312-345` 的 V3.29.24）——三引擎同口径，此项已完成。
- **音频先补回退**（P1-1）：与图片同形，8 行，含发布时清理旁车。**已完成（V3.29.21）**，Run M/N 盯着。
- **冲突**（**V3.29.59 已落地**）：主目录优先；否则以"清单记录的产物大小/源指纹与现状一致"者为准；两份旧清单互相矛盾 → 按未托管处理。落地口径：读取链收进 `lib\Fbe.Common.ps1` 的 `Get-ManifestChain`（三引擎只调用这一处），主目录有清单就直接用、不看副本；主目录没有时把历史目录与旁车的副本收齐两两比对**判据字段**（`$script:ManifestSignatureFields`：产物/源字节数与源指纹、编码参数散列、模式与预设等；**刻意不含** `completedAt` / `jobId` / `kitVersion`，它们一变就整份不同，会把同一份清单的副本误判成矛盾），只比两边都有的字段，一个共同字段都没有也算矛盾。矛盾时 `State=conflict`、返回一个不存在的规范路径（调用方自然走 `SKIPPED_UNTRACKED_EXISTING`），并记 `file-skip-manifest-conflict` 事件说明差在哪个字段；给了 `-Overwrite` 也不覆盖，仍要 `-ReplaceUntracked` 显式放行。
- **修复工具跟链**（**V3.29.63 已落地**）：`Repair-ResumeManifest.ps1 -FollowLegacyDirs`。读链落地后出现了新的不对称——引擎按 `Get-ManifestChain` 认历史目录里的清单，补写工具却只扫 `-Path` 给的目录，于是"改过清单目录"的用户手里那批最需要补指纹的清单，恰好是工具看不见的那批。开关打开后按 `<主目录>\.legacy-dirs.txt` 同一口径读列表（一行一个绝对路径、UTF-8 无 BOM、空行与 `#` 注释跳过），并继续往下跟（旧主目录自己也留着一份列表就说明改过两次目录），`visited` 防环、按绝对路径去重（大小写与尾随分隔符统一），列到的目录不存在只告警不中断。默认关闭：不加开关行为与之前逐字一致。回归 `Test-Repair-LegacyDirs.ps1` 13 项。
- 作用范围：三引擎 + 源文件旁模式（3.29.20 起三种媒体都走中央目录）；外部输出模式的清单仍在产物旁。
- 自检同步（V3.29.22 已落地）：`SelfTest` 断言"清单落在快照记录的 `ManifestDirectory`"与"改日志目录后仍不变"，并加解析优先级（种子 / 默认根 / 快照值）。

### 4.6 引擎契约：带版本，参数仍是唯一真值

- 三引擎 progress 每行、result 顶层加 `schemaVersion: 1`、`engine`（**V3.29.54 已落地**：`Compress-Video/Audio/Image.ps1` 的 `Write-QueueProgress` / `Write-QueueResult` 各写一次，脚本内以 `$script:QueueContractSchemaVersion` 与 `$script:QueueEngineName` 为单一来源；注意与清单里的 `schemaVersion`（视频 3.8）不是一回事）。
- C# `EngineContract` 读取层（**V3.29.54 已落地**，`queue/src/Fbe.Queue.Core/EngineContract.cs`）：缺版本按 v0 兼容并记 `contract-legacy`；主版本未知、带版本号但 `engine` 缺失/空白（V3.29.123 起，以前空 engine 会漏过）、或 `engine` 与组类型不符，让该段失败并写明原因（记 `engine-contract-rejected`，`files[]` 里写着 SUCCESS 也不采信）。
- 启动时比对 `<repo>\VERSION.txt` 与队列包版本（`AppVersion` 已存在）：次版本不同 → 状态行与预检警告；主版本不同 → 拒绝派发。`hello` 回包带这两个值。（**V3.29.55 已落地前两项**：`PackVersion.Compare` 出 Ok / Warn / Block / Unknown；Block 在 `EngineRunner` 派发前拦（TUI、CLI、无人值守同一卡点）、`Main` 对非只读命令直接退出 2、预检进 `Blocking`；Warn 进 TUI 状态行、`Main` 的 stderr 与预检 `Warnings`。`hello` 属 R2 的 IPC 信封，随 R2 一起做。）
- 不引入 `request.json`，参数仍由 `EngineRunner.BuildArguments` 生成。
- 图片/音频的机读预检推迟：只有能给出 GPU/CPU 分流或可信估时才有价值。

### 4.7 状态与恢复

- `QueueStore.Load` 读 `SchemaVersion`（V3.29.23 已落地）：高于当前 → 抛 `QueueSchemaTooNewException` 并给所需版本，不进入"空快照"、不隔离原文件；低于当前 → `MigrateLocked` 补版本后保存，迁移前的内容由 `File.Replace` 留成 `.bak`。现有 `Flush(flushToDisk:true)` + `File.Replace` + `.bak` 保留（`QueueStore.cs`）。
- 事件 JSONL 保持现状（轮转、写失败不影响主流程），不加 `seq`/`eventId`。

### 4.8 发布

- `Publish-Queue.ps1 -Bundle`（**3.29.61 已落地**）：把三个引擎、`lib\Fbe.Common.ps1`、`profiles.json`、`image-profiles.json`、`VERSION.txt` 拷到安装目录 `engine\`。`ResolveRepoRoot` 现顺序是 `--repo` > `FBE_REPO` > 从 exe 目录逐级上溯找到的仓库 > `fbe-repo.txt` > `<exe>\engine` > 当前目录（`Program.cs` 的 `ResolveRepoRoot`）；`<exe>\engine` 插在 `fbe-repo.txt` 之后、当前目录之前——指针优先是有意的，同机开发不会莫名跑起包里那份旧引擎。
- 带 `-Bundle` 的包写 `publish-info.txt` 记录哈希（`bundle: true` + 每个随包文件一行 `sha256 <相对路径> = <哈希>`）；`-Zip` 可在另一台机器解压即用（PowerShell 7、FFmpeg 仍是外部依赖）。
- 带 `-Bundle` 落地时**不写** `fbe-repo.txt`，并清掉目标目录里上一版留下的旧指针：解析顺序里指针在 `engine` 之前，留着它等于让随包引擎永远不生效。目标机没有 FFmpeg/libvips 时，发行脚本的引擎自检打 warning 跳过（不算包坏）。
- 回归：`Test-Publish-Bundle.ps1`（17 项）真发一遍包、把 zip 解到临时目录、清空 `FBE_REPO`、cwd 挪出仓库后跑 `selftest --engines`（不传 `--repo`），另验"挪走 `engine` 必须非 0 退出"这条负例。
- 不带 `-Bundle` 行为不变。不做安装器、不自动下载外部二进制。

## 5. 路线图

| 阶段 | 内容 | 版本 | 出口条件 |
|---|---|---|---|
| **R1 正确性** | ① 音频清单回退（P1-1，3.29.21 已完成）② 清单主目录固化（P1-2，3.29.22 已完成；历史目录链随 R3）③ `SchemaVersion` 加载校验（P2-3，3.29.23 已完成）④ 反射克隆自检 | 3.29.x 补丁 | §6-A；不改编码参数与产物命名 |
| **R2 入口** | IPC v1 信封 + 服务端并发/ACL/超时；`--list/--stdin`；`fbe-queue-add.cmd`；Intake 拆分 | 3.30.0 | §6-B |
| **R3 契约** | `schemaVersion`/`engine` + 读取层 + 版本偏差检查 | 3.30.x | §6-C |
| **R4 发布** | `-Bundle` | 3.30.x | 干净目录解压后 `selftest --engines` 通过，且解压出来的 exe 真跑完一个文件（V3.29.80 起进回归） |
| **R5 机会性** | Settings/Dispatch partial、文档对齐（§8）、图片清理旁车 | 随功能走 | 无行为变化 |
| 推迟 | 图片/音频机读预检；事件订阅；多前端状态同步；清单复制工具 | — | 出现使用方再议 |

顺序理由：R1 第一项修的是升级当天就会出的问题，且不依赖新能力；R2 的 Everything 入口会放大 P2-2，必须与 IPC v1 同时做。参数透传与退出码已在 3.29.19 交付，不占 R2。

## 6. 测试与验收增量

**A. 清单链（R1）**
1. 3.29.19 形态的音频（sidecar 在产物旁）+ 队列传中央目录：续跑判 `SKIPPED_EXISTS`，不重编码。
2. 源文件旁模式跑完一个视频 → 改日志目录 → 重跑：`SKIPPED_EXISTS`，产物不被重写。
3. 主目录与旧目录各一份且矛盾：按未托管处理，不覆盖。
4. 默认日志目录不可写导致回落：清单仍读写主目录。
5. 主目录不可写：整批不派发，消息给出改法。
6. 迁移不删除：旧清单文件的存在性与哈希不变（引擎只清"该产物旁"那一份）。
7. `SchemaVersion` 高于当前：拒绝加载，快照未被改动。

> 3.29.22 已覆盖：1（音频 Run M/N 的等价形态）、2（自检断言改日志目录后 `-ManifestDirectory` 不变）、5 的守卫代码（失败分支需实机验证）。3.29.23 已覆盖 7（`CoreSchemaChecks`：过高拒绝且原文件不动、过低迁移且留 `.bak`）。3.29.53 追加覆盖 6（迁移不删除：历史链只读、清单文件不搬不删；`Test-Manifest-Chain.ps1` 24 项三引擎）。3.29.59 覆盖 3（主目录没有清单、历史链里两份副本矛盾 → `SKIPPED_UNTRACKED_EXISTING` 且记 `file-skip-manifest-conflict`；同一文件的 60 项用例里另含"两份副本一致照旧复用"与"主目录优先，历史副本矛盾不影响"的反向面）。3.29.60 覆盖 4（`Test-Log-Directory.ps1` 47 项：`-LogDirectory` 指向"父级是文件"的路径 + 显式 `-ManifestDirectory`，三个引擎都断言日志确实降级到 `%TEMP%` 且留 `log-dir-fallback` 事件、降级目录里没有任何清单、清单在主目录里 1 份、二次运行仍 `SKIPPED_EXISTS` 且产物字节不变）。补这条用例时抓到两个真缺陷：视频的降级分支在 `Write-Log` 定义之前调用它（搞到整批 exit 1），音频用 `New-Item -Force` 判定降级（建不出来也不报错，永不降级）。

**B. IPC（R2）**
1. `add --overwrite --replace-untracked --order as-added --chunk-size 4 --audio-fallback reencode` 每项都生效（与直接路径逐项对齐）。
2. 退出码：全部被拒 → 1；部分被拒 → 0 且列出被拒项；队列满 → 2。
3. 同一路径并发 `add` 只产生一个 Segment。
4. 客户端只连不发：5 秒内断开，其它客户端不受影响。
5. 扫描大目录期间，第二个客户端连接成功并排队。
6. 新 CLI → 旧 TUI、旧 CLI → 新 TUI 各一次，行为符合 §4.3。
7. `--list` 含 5000 个路径、中文/空格/方括号。

> V3.29.56 覆盖 1 的前半（信封透传全部参数，含 `--manifest-dir`）、2 的"忙 → 2"、3（同一路径并发 add 只产生一个 Segment：第二条走"已在队列中"拒绝）、4（连接不发 → 5 秒断开）、5 与 6（4 实例 + 车道下两个并发 add 都拿到回执、旧格式回旧结构）。7 留到 §4.4 的多选实测（`--list` / `--stdin` 已在 V3.29.57 落地并有 5000 条用例）。真"扫描大目录期间第二个客户端排队"只有单车道的并发证据，没有构造大目录扫描。

**C. 契约（R3）**
1. 三引擎 success/skip/fail/cancel 结果都带 `schemaVersion`，契约测试断言。
2. 注入 `schemaVersion: 99`：该段失败并写明原因，其它段不受影响。
3. 引擎次版本不同 → 警告；主版本不同 → 拒绝派发。

> V3.29.54 覆盖 1、2：三引擎成功 / 跳过 / 坏输入三条路径的 result 与 progress 逐行带 `schemaVersion=1` + `engine`（`Test-Engine-Contract.ps1`；取消路径的 result 由 `SelfTest` E4 的取消用例间接覆盖）；`schemaVersion=99` 的注入断言走了真实派发链（假引擎写文件 → `EngineRunner` 读 → 段落 Failed + `engine-contract-rejected` 事件）。V3.29.123 再补 `schemaVersion=1` 但缺 `engine` 的同链路注入（同样段落失败 + `engine-contract-rejected`）。V3.29.55 覆盖 3：`PackVersion` 的四档判定各有自检项，Block 用假引擎验"marker 文件没出现"即真的没起进程。

**D. 既有回归**：`selftest`（核心 299，`SelfTest.cs` 的 `CoreCheckCount`）、`selftest --engines`（322）、`Test-Docs-Consistency.ps1`（151 项），`Test-Queue-Machine-Interface.ps1`（项数由脚本自计）、67 个 `Test-*.ps1` 全过；新增项同步更新计数与 `queue-selftest` 标记。

> R4 出口条件由 `Test-Publish-Bundle.ps1` 闭环：临时目录真打包 → 解 zip 到临时目录 → 清空 `FBE_REPO`、cwd 挪出仓库 → `selftest --engines` 0 FAIL 且 PASS+SKIP = 258；"挪走 `engine` 必须非 0 退出"的负例也在里面。V3.29.80 起再加一条端到端：用**解压出来的 exe** 无人值守跑一个 1 秒样片（`video <目录> -y --here --state-dir <临时>`），断言产物落盘、事件流有 `segment-finish` + `completed`——`selftest` 只证明"文件在、参数解析得动"，编码真跑通才算解压即用。2026-12-10 在笔记本（Windows 11 + .NET 10 + FFmpeg 外部依赖）实测 20 项全绿，单次约 6 分钟（含两轮 dotnet 发布）。异地另一台 Windows 仍属未验证项：本机与 CI 都覆盖不到"另一台机器的权限/路径差异"。

## 7. 不做

- 不做 WPF / 桌面 GUI、OLE 拖放、托盘、安装器、自动更新。
- 不拆程序集，不做 Domain/Application/Infrastructure 目录重排。
- 不引入 Preview/Commit 两段式导入、Attempt/EngineRun 实体、`request.json`。
- 不引入 SQLite；不默认启用多编码 Worker；导入阶段不跑 ffprobe。
- 迁移工具不自动删除、搬移、改写已有清单（引擎在重压单个产物时清理它旁边的旧 sidecar 属既有行为，保留）。

## 8. 文档对齐清单

1. `docs/PROJECT-PLAN.md:5`：版本改到 3.29.20，补指向本文件。
2. `queue/README.md`：删 `:157` 的"需要 WPF 前端"与那条指向不存在文档的评估引用，删 `:277` 的"真 OLE 拖放（需 WPF）"，改为指向 §4.4。
3. `docs/V3.23.0-MEDIA-QUEUE-DESKTOP-PLAN.md`、`docs/PRD-V3.23.0-MEDIA-QUEUE.md`：文首加状态行"WPF 部分已作废（见 ARCHITECTURE-V3.30 §1）"，不删历史内容。
4. `docs/DESIGN-UX.md`、`docs/PRD-V3.28.0-GUIDED-FLOW.md`、`docs/CLI-AND-TUI-USAGE.md`、`docs/2026-12-06-v3.27.0-review.md`：逐处核对 WPF 表述。
5. `Test-Docs-Consistency.ps1` 加两项：`PROJECT-PLAN.md` 的"当前代码版本"等于 `VERSION.txt`；文档里引用的《…》在 `docs/` 下存在。

> **第 1–5 条全部闭环**（1、5 见 9.8/9.9；2、3、4 由 V3.30 文档轮完成，`queue/README` 两处 WPF 表述已改指 §4.4，两份 V3.23.0 文档加"WPF 作废"状态行）。**V3.29.64 补上这张清单没列的一处**：`docs/CLI-AND-TUI-USAGE.md` 的"脚本参数一览"从来没有对账过，顺手查出一个挂了很久的幽灵参数——`Run-NightBatch.ps1` 那行写着 `-ExitWithCode`，而该脚本的 param 块里没有它（这个参数只在三个引擎与 `Add-VideoThumbnail.ps1` 上），照着敲就是"参数无法识别"。现在文档一致性 9.10 会解出这张表的 12 行、按脚本的 param 块（含 `[Alias]`）逐个对账：表里写出来的参数必须真能传，脚本必须真的存在且有 param 块，另外还要求这张表至少能解出 10 行（防止格式一变就静默变成"没检查"）。
