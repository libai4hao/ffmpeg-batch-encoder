# V3.30 架构决策记录（ADR）

- 日期：2026-12-07（修订版，基线 V3.29.20）
- 依据：`ARCHITECTURE-V3.30.md`（同目录，基于 `main` @ `d423e9f` 核对）
- 版本漂移：基线 3.29.20；之后到 3.29.121 的改动见 `CHANGELOG.md`，本文未逐条复核；已复核的状态更新见各条“状态”行内注记（2026-12-13 补记，只对有直接证据的条目改状态）。
- 状态取值：**Accepted**（已实现或已决定）/ **Proposed**（待实现后转 Accepted）/ **Superseded**（被取代）

---

## ADR-001：保留 PowerShell 三媒体引擎
- **状态：** Accepted
- **决定：** 视频、图片、音频继续由 `Compress-*.ps1` + FFmpeg / libvips 执行；队列只通过命令行参数、progress JSONL、result JSON、取消标记文件驱动。
- **原因：** 参数路由、保护性跳过、验证、清单与续跑都在脚本里，含 195 项引擎端到端自检；重写会同时放大两侧变更面。
- **后果：** 契约稳定性靠版本字段与契约测试保证（ADR-009）。
- **复审条件：** 某引擎维护成本明显高于迁移成本，且有等价回归基线。

## ADR-002：前端只有脚本、CLI、TUI；不做 WPF
- **状态：** Accepted（取代文档包 ADR-002、ADR-007）
- **决定：** 不开发桌面 GUI，不实现 OLE 拖放接收端。"从 Everything / 资源管理器入队"通过命令行入口（`add --list`、`--stdin`、Send To 包装）与终端拖入实现。
- **原因：** 两条零 GUI 路径已覆盖实际使用；GUI 会带来第二套前端、UAC 完整性级别下的拖放限制、事件订阅型 IPC。
- **后果：** IPC 保持请求/响应，不做事件订阅；相关文档表述同步更新（ARCHITECTURE §8）。
- **复审条件：** 出现命令行与 TUI 都无法满足的需求。

## ADR-003：单队列所有者、单写入者、单编码 Worker
- **状态：** Accepted（已实现）
- **决定：** 同一状态目录同一时刻只有一个 owner 写队列并运行 Worker；以状态目录哈希命名的 `Global\` Mutex 与同名管道实现，无权限退 `Local\`，崩溃遗弃锁按 Abandoned 接管；其它进程只做客户端。
- **后果：** IPC v1 只是客户端协议，不改变所有权模型。
- **复审条件：** 有真实吞吐数据证明多 Worker 值得。

## ADR-004：导入保持"同步扫描 + 锁内去重提交"，不拆 Preview/Commit
- **状态：** Accepted
- **决定：** `ImportService.Scan` 是唯一扫描入口；`QueueService.Add` 锁外扫描、锁内重新去重再落盘。TUI/CLI/管道/终端拖入全部经过它。
- **原因：** 没有"预览后等人确认"的前端；唯一需要确认的场景（混合类型）已通过重扫实现。
- **后果：** 保留整批共用的稳定窗口、只采样 120 秒内写过的文件、路径段级输出根排除；导入阶段不跑 ffprobe。
- **复审条件：** 出现"先看分类再决定"的交互式前端。

## ADR-005：保留 JSON 快照 + JSONL 事件，强制校验 SchemaVersion
- **状态：** Accepted（校验部分 3.29.23 已落地：`QueueStore.CurrentSchemaVersion` + `Load` 拒绝过高、迁移过低）
- **决定：** 不引入 SQLite。`QueueStore.Load` 读取 `SchemaVersion`：高于当前抛 `QueueSchemaTooNewException`、说明所需版本并在进 TUI 前退出 2；低于当前 `MigrateLocked` 迁移后加载，迁移前文件留 `.bak`。
- **原因：** 单用户、单机、单 Worker 规模足够；现在缺的是版本护栏（`QueueStore.cs:49-59` 完全不看版本），不是数据库。
- **后果：** 旧 exe 不会用旧模型读新快照再在保存时丢字段。

## ADR-006：清单位置与日志目录解耦；读取走链、写入单点
- **状态：** Accepted（2026-12-13 补记：读取链已落地——统一链 V3.29.53 起、矛盾判定 V3.29.59（`Test-Manifest-Chain.ps1` 60 项）；修复工具跟随历史目录 V3.29.63；图片重压清理旁车 V3.29.24；`SelfTest.cs` 断言同步未逐条复核）
- **决定：**
  1. 新增持久化 `ManifestDirectory`（3.29.22：`ManifestPaths.Resolve` 解析一次写回快照，改日志目录不再动它）。升级首跑以"当前 `LogDirectory\manifests` 里已有清单"为种子，新装用 `%LOCALAPPDATA%`。
  2. 三引擎统一读取链：主目录 → 历史中央目录（`LegacyManifestDirectories`，待 R3）→ 产物旁 sidecar。
  3. 只写主目录；命中旧位置只用于判定。
  4. 音频补 `Get-ExistingManifestPath`（V3.29.21 已落地：`Compress-Audio.ps1` 的 `Get-ExistingAudioManifestPath`，集中目录找不到就回退旁车；此前升级后已编码音频全变 `SKIPPED_UNTRACKED_EXISTING`）。
  5. 迁移工具只复制不删除；引擎重压单个产物时清理它旁边的旧 sidecar（视频已如此，`lib\video\VideoOutput.ps1:189-198`；图片补上）。
- **原因：** 中央清单随日志目录（P1-2），加上音频无回退（P1-1），会让续跑在升级、改日志目录、换机器三种场景下失效。
- **风险与约束：** 多份矛盾清单按未托管处理；任何路径不得因此触发 `-Overwrite` 或批量重压。自检 `SelfTest.cs:1367,1386` 必须同步改断言。

## ADR-007：IPC 协议层
- **状态：** 7a Accepted（已实现）；7b Proposed
- **7a（已实现，3.29.19，Accepted）：** `QueueAddRequest` / `QueueAddResponse` 结构化；10 个字段含 `overwrite`/`replaceUntracked`；先校验后应用；退出码 0/1/2；客户端 5 秒预算。
- **7b（Proposed）：** 加协议信封 `v`/`id`/`op`（`hello`/`add`/`status`）；逐条 `rejected{path,reason}`；服务端 `CurrentUserOnly`、多监听实例（上限 4）、每连接 5 秒读超时、串行 `add` 车道与深度上限、超出回 `busy`；未知 `v` 回 `version-unsupported`；无 `v` 视为旧格式兼容。
- **原因：** 3.29.19 只修了"参数蒸发/退出码恒 0"；服务端仍是单实例、无 ACL、无读超时，扫描期间第二个客户端连不上（`QueueTui.cs:2267-2300`）。Everything 入口会放大这些问题。
- **不做：** 事件订阅、状态推送、远程访问。

## ADR-008：不拆程序集，不做目录重排；按需拆 partial
- **状态：** Accepted
- **决定：** `Fbe.Queue.Core` 保持单程序集、平铺文件（现 10 个）。`QueueService`（1773 行）按职责拆 partial，每次只拆一块并与该块功能同一提交。加反射自检保证手写 `Clone` 覆盖全部属性。
- **原因：** 每天多个补丁集中在这几个文件上，大范围搬迁会与补丁冲突；没有第二个消费者需要独立程序集。

## ADR-009：引擎协议带版本，并检查队列与引擎的版本偏差
- **状态：** Accepted（2026-12-13 补记：核心已落地——schemaVersion/engine 三引擎必带 V3.29.54、读取层按 v0 兼容 + 契约拒绝、PackVersion 主版本拒绝派发；`Test-Engine-Contract.ps1` 守住。“hello 回包带两者”未逐条复核）
- **决定：** 三引擎 progress/result 加 `schemaVersion` 与 `engine`；读取层对缺失按 v0 兼容并记事件，未知主版本让该段失败。启动时比较 `<repo>\VERSION.txt` 与 `AppVersion`：次版本不同警告，主版本不同拒绝派发；`hello` 回包带两者。命令行参数仍是唯一真值。
- **原因：** 队列 exe 常装在仓库外、引擎通过指针指回仓库，两者独立升级；"队列传了引擎不认的参数"已发生过（V3.29.14 → 15）。`AppVersion` 已在读 `VERSION.txt`，只差比对。
- **与文档包差异：** 文档包要求 `request.json` 作为第二份真值，这里明确不做。

## ADR-010：发布提供 `-Bundle`，可携带引擎
- **状态：** Accepted（2026-12-13 补记：已落地 V3.29.61 起，`Test-Publish-Bundle.ps1` 收录进 README；2026-12-25 V3.29.137 在另一台 Windows 笔记本实测 `Verify-Bundle-OnNewMachine.ps1` 21 PASS / 1 SKIP / 0 FAIL，异地实跑已闭环）
- **决定：** `Publish-Queue.ps1 -Bundle` 把引擎、公共库、profile 与 `VERSION.txt` 拷入 `engine\`；`ResolveRepoRoot` 在 `fbe-repo.txt` 之后、当前目录之前加入 `<exe>\engine`；不带 `-Bundle` 行为不变；`publish-info.txt` 记录哈希防两份引擎漂移。
- **原因：** 现有 `-Zip` 不含引擎，换机器必须手工配 `--repo`。

---

## 与文档包 ADR 的对应

| 文档包 | 本文 | 处理 |
|---|---|---|
| ADR-001 保留 PowerShell 引擎 | ADR-001 | 接受 |
| ADR-002 WPF 为主前端 | ADR-002 | 改为不做 WPF |
| ADR-003 单 owner/Worker | ADR-003 | 接受（已实现） |
| ADR-004 统一 ImportService（Preview/Commit） | ADR-004 | 接受统一入口，不拆 Preview/Commit |
| ADR-005 JSON + JSONL | ADR-005 | 接受，加 SchemaVersion 校验 |
| ADR-006 Manifest 解耦（渐进迁移） | ADR-006 | 接受方向，改为先做读取链；三引擎；升级种子 |
| ADR-007 仅 FileDrop | — | 作废（无接收端） |
| ADR-008 不立即拆类库 | ADR-008 | 接受，收紧为"按需拆 partial" |
| — | ADR-007 / 009 / 010 | 新增 |
