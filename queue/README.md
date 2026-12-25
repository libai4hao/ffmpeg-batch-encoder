# fbe-queue：媒体队列 TUI 前端（MVP）

适用基线：仓库 V3.29.128（引擎层队列机器接口 + Phase 3 RunReport/Review Bundle 已交付，评审批次 1 加固）。
设计依据：`docs/PRD-V3.23.0-MEDIA-QUEUE.md`、`docs/V3.23.0-MEDIA-QUEUE-DESKTOP-PLAN.md`，
以及 2026-12-05 定下的 TUI 单类型批次口径（单类型锁、拖放只入队、不移动源文件）。

本目录是**独立于 PowerShell 引擎的 .NET 10 前端**：

```text
queue/
  src/Fbe.Queue.Core/    队列核心（前端无关）：模型、原子快照、导入、类型锁、调度、引擎适配、崩溃对账
  src/Fbe.Tui/           Terminal.Gui 2.6 前端 + 命令行入口（fbe-queue）
```

引擎脚本（`Compress-Video.ps1` / `Compress-Image.ps1` / `Compress-Audio.ps1`）**不参与队列调度逻辑**，
前端只通过已交付的四个队列参数驱动它们；V3.25.1 起三个引擎另加 `-InputListPath`（图片从本版开始支持）
与 `-MirrorRoot` 两个参数，专供队列钉住整批的输出镜像根——没有它们，分块派发会改变产物路径。

## 1. 构建与运行

```powershell
dotnet build .\queue\src\Fbe.Tui\Fbe.Tui.csproj -c Release
.\queue\src\Fbe.Tui\bin\Release\net10.0\fbe-queue.exe movie D:\Videos\2026 --out D:\Encoded   # 视频·电影 → 输出根
.\queue\src\Fbe.Tui\bin\Release\net10.0\fbe-queue.exe video D:\Videos\2026 --here              # 视频·实拍 → 输出到源目录（产物另起名）
.\queue\src\Fbe.Tui\bin\Release\net10.0\fbe-queue.exe                                         # 启动 TUI
.\queue\src\Fbe.Tui\bin\Release\net10.0\fbe-queue.exe add D:\Videos\2026                      # 沿用上次模式/输出方式
.\queue\src\Fbe.Tui\bin\Release\net10.0\fbe-queue.exe status
.\queue\src\Fbe.Tui\bin\Release\net10.0\fbe-queue.exe preflight movie E:\番剧 --out D:\Encoded  # 开跑前先看分流/跳过/估时
.\queue\src\Fbe.Tui\bin\Release\net10.0\fbe-queue.exe history                                  # 已处理文件（当前批次 + 最近 30 个历史批次）
.\queue\src\Fbe.Tui\bin\Release\net10.0\fbe-queue.exe history --status skipped --since 2026-12-01   # 按状态/时间检索
.\queue\src\Fbe.Tui\bin\Release\net10.0\fbe-queue.exe report                                 # 生成/重生成 RunReport（默认状态目录同级 Reports）
.\queue\src\Fbe.Tui\bin\Release\net10.0\fbe-queue.exe bundle --sanitize                    # 导出脱敏 Review Bundle zip
.\queue\src\Fbe.Tui\bin\Release\net10.0\fbe-queue.exe selftest          # 299 项核心
.\queue\src\Fbe.Tui\bin\Release\net10.0\fbe-queue.exe selftest --engines  # 追加真实引擎端到端（共 322 项）
```

需要：.NET SDK 10、PowerShell 7（`pwsh` 在 PATH）、FFmpeg/FFprobe；图片任务需要 libvips。
引擎仓库根目录自动向上查找，也可用 `--repo <目录>` 指定；两种方式都要求该目录同时存在 `Compress-Video.ps1` 与 `lib\Fbe.Common.ps1`（三个引擎启动时点源公共库），只有引擎脚本的目录会被直接拒绝。

**发布（不是开发）用根目录的 `Publish-Queue.ps1`**：`.\Publish-Queue.ps1 -Destination <安装目录>`（升级已有安装时加 `-Force`）。
它跑文档契约、`dotnet publish`、组装 `modes.json` / `fbe-queue.cmd` / `publish-info.txt`、用发布出来的 exe 跑一遍 `selftest`（项数读 `SelfTest.CoreCheckCount`），装好后再对目标目录那份跑一次自检，最后写 `fbe-repo.txt` 指回仓库；装到仓库外是推荐装法（仓库内运行可能被写入策略拦掉媒体目录）。`-SelfContained` 打自带运行时，`-Zip` 另出压缩包（不含本机指针）。

| 选项 | 含义 | 默认 |
|---|---|---|
| `--state-dir` | 队列状态目录（`queue-v1.json`、`queue-events.jsonl`、`jobs/`） | `%LOCALAPPDATA%\FFmpegBatchEncoder\queue` |
| `--log-dir` | 队列日志目录（每任务 `queue-<jobId>.log`；引擎日志在 `<--log-dir>\jobs\<jobId>\`）。不给时读状态里记住的值（V3.29.11，TUI 按 `F10` 第 14 项也能改，改完记住），仍过一遍写探针，不可用就回落默认位置 | `%LOCALAPPDATA%\FFmpegBatchEncoder\logs` |
| `--repo` | 引擎脚本所在仓库根目录 | 自动查找 |
| `--mode` | 模式预设：`video` / `video-movie` / `video-anime` / `video-anime-archive` / `video-mmd` / `image` / `audio` / `mixed`，也认 `movie` / `电影` / `anime` / `动漫` / `mmd` / `photo` / `archive` / `mix` / `混合` 等短名 | 未设置（沿用字段默认） |
| `--json` | 对 `preflight` / `report` / `bundle` 生效：输出机读 JSON（preflight 计数/逐文件字段/警告/阻塞；report/bundle 的路径与文件清单） | 关 |
| `--out` / `--output` | 队列 `add`：输出根目录（external：产物 = 输出根 + 源相对路径）；`bundle`：复盘包 zip 文件或落目录（扩展名非 `.zip` 当作目录） | 空 |
| `--here` / `--same-dir` / `--source` | 输出方式改 `source`：**输出到源目录**——同目录、产物另起名 `<原名>.hevc.mp4`，源文件只读（这个参数不覆盖、也不替换源文件），不需要输出根 | external |
| `--chunk-size` | 视频/音频一次派发最多合并 N 个文件（1~500） | 1（每文件一个进程） |
| `--audio-fallback` | P-001：`off` / `reencode`，复制音频流不可解时是否重编码音频再发布（默认与以前一致） | `off` |
| `--force-unstable` | 稳定判定没过（仍在写入）的文件也收进队列，记进 `UnstableAccepted` 并单独提示 | 关 |
| `--overwrite` | 已有同名产物时带 `-Overwrite` 重压（引擎 ReplaceFile，失败有备份回滚）；只覆盖"本工具自己做出来的产物"，源文件不动；不给则交给引擎三态保护。**一次性**（V3.29.18，不写默认设置，长期覆盖按 F10） | 跳过 |
| `--replace-untracked` | **一次性**（不写默认设置）：源目录输出下，连"没有本工具清单的同名产物"也替换（引擎 `-ReplaceUntracked`，视频/音频/图片同一口径；临时文件 + 原子替换，失败回滚，替换后写回清单）。默认跳过，因为那个文件可能是真正的同名源 | 关 |
| `--replace-source` / `--replace-original` | 不存在：本工具从不替换源文件，给了会直接报用法错误并解释三个概念（输出到源目录 / 覆盖产物 / 覆盖无清单产物） | — |
| `--order` | 组间派发顺序：`video-first`（视频 → 音频 → 图片）或 `as-added` | `video-first` |
| `--status` | 只对 `history` 生效：状态过滤，逗号/分号/空格分隔；`SKIPPED` 命中所有 `SKIPPED_*`，而 `SKIP` 不命中（不做纯前缀匹配） | 不过滤 |
| `--since` / `--until` | 只对 `history` 生效：时间窗，按**本地时间**理解再换算 UTC；认 `yyyy-MM-dd`、`yyyy-MM-dd HH:mm[:ss]`、`yyyy-MM-ddTHH:mm[:ss]`，只给日期的 `--until` 含当天最后一刻 | 不限 |
| `--batch` | 只对 `history` 生效：批次 Id 前缀 | 不限 |
| `--kind` | 只对 `history` 生效：媒体类型 `video` / `image` / `audio` | 不限 |
| `--limit` | 只对 `history` 生效：最多返回多少条（新→旧），`0` = 不限 | 300 |
| `--list` | 从文件读路径列表（V3.29.57）：UTF-8、每行一个路径、空行与 `#` 开头的行跳过；与位置参数等价，可和 `add` / 模式名 / `-y` / `--here` 混用 | 无 |
| `--stdin` | 从标准输入读同样的列表（`dir /b *.mkv \| fbe-queue add --stdin --here`） | 关 |
| `--yes` | 与 `-y` 同义：预检通过就直接开跑、不开 TUI（有阻断项仍然只弹卡，不绕过） | 关 |
| `--gpu-sample` / `--gpu-sample-dir <目录>` | 旁路 GPU 采样（V3.29.119）：整批跑的时候每 5 秒记一次占用/显存/温度/功耗（V3.29.130 起；2 秒间隔时查询完没有空档，采样器变成满速轮询），每次会话落独立子目录 `gpu-samples\<批次Id>\session-<会话Id>\`（或指定根目录下按会话分）。跟随队列进程只用于"整批跑完自动停"，引擎占用按**整卡**统计（`-EngineScope all`）——编码在 ffmpeg 子进程里，按队列 PID 过滤会得到一条空曲线；引擎统计只覆盖活跃行，显存/温度/功耗覆盖全部有效读数行。收工时先写 `sampler.stop` 让它自己收尾，再按会话 ID 认领 summary，把编码峰值/通用 video 峰值/显存/温度回填到批次行尾；不写默认设置、不影响编码；V3.29.132 起与引擎侧采样互斥：纯观测时引擎不再带 `-GpuUtilObserve`，启用看门狗/降档时跳过队列侧采样器（引擎侧优先） | 关 |
| `--report-dir` | `report` / `bundle` 的报告根目录（V3.29.129 起用于配置 `reportLocation=custom` 或省略 `--report-location` 时隐含 custom）；不给时用状态目录同级的 `Reports`（默认 `%LOCALAPPDATA%\FFmpegBatchEncoder\Reports`） | 状态目录同级 `Reports` |
| `--report-location` | 报告位置模式 `central` / `source-root` / `custom`，只用于 `report` / `bundle`（V3.29.129）；`source-root` 在中央报告之外再往源根 `_ffmpeg-reports\<RunId>` 拷一份完整副本；用 `<stateDir>\report-location.json`（`reportLocation`/`reportDirectory`）作持久化报告位置配置，显式 CLI 优先并写回该文件；`custom` 缺目录或非法时告警回退 Central。 | `central` |
| `--sanitize` | 只对 `bundle` 生效（其他命令接受但忽略）：复盘包路径脱敏，把报告/日志/清单中的绝对路径（含正斜杠与 `file:///` 内嵌）替换为 `<abs>/文件名`，机器名替换为 `<host>`、`Users\<用户名>` 段替换为 `<user>` | 关 |
| `--help` / `-h` | 打印用法并退出（`fbe-queue help` 同义）。`selftest` 专用开关 `--keep` / `--work` 只在 `fbe-queue selftest` 的用法行里列出 | — |

**第一个位置参数可以直接是模式名**：`fbe-queue movie D:\in --out D:\Encoded` 等价于
`fbe-queue add D:\in --mode video-movie --output D:\Encoded`。判据是这个词不是已存在的文件/目录，
所以真的有个叫 `video` 的目录、又只给了这一个词时照旧当路径。
**首词既是模式名、后面还跟着别的参数时模式优先（V3.29.16）**：素材目录里叫 `anime` / `movie` / `photo` /
`audio` 的文件夹很常见，以前"已存在"抢在前面，`fbe-queue anime D:\x -y` 会把模式丢掉、还把这个文件夹本身
入队（计划任务里就是跑错东西）；确实要入队这种同名文件夹时写 `.\anime`。`--out` 与 `--here` 互斥，同时给会被拒。

`--mode` / `--out` / `--here` / `--chunk-size` 都写进**默认设置**，只对之后新建的批次生效；已入队的批次设置在建批时冻结。
**覆盖类开关一律一次性（V3.29.16 / V3.29.18）**：`--overwrite` 与 `--replace-untracked` 都只作用于这次命令建的批次、都不写默认设置，`-y` 收尾还会把模式/输出位置原样还回去。
计划任务里跑过一次 `--overwrite` 不会让之后不带它的运行继续覆盖；要长期覆盖，只能在 TUI 里按 F10 设冲突策略（界面上看得见、随时能改回）。`--here` 指"输出到源目录、产物另起文件名"，不是"覆盖源文件"；带这两个开关起交互式 TUI 时，它们只作用于这次命令建的第一个批次（建成即作废），没带路径时会明确提示"本次没有任何东西会被覆盖"。
`--mode` 单独给出（同一条命令里没带 `--out` / `--here`）时会把输出方式清成"未选"，要求重新确认落点（V3.25.16，和 TUI 的 F6 同一口径）；`fbe-queue add` 沿用上次设置则不受影响。
**已有 TUI 在跑时（V3.29.19，V3.29.56 起带协议信封）**：`add` 走命名管道交给那个实例，请求体带本次命令的**全部**参数（模式/输出方式/输出根/分块/顺序/音频兜底/`--overwrite`/`--replace-untracked`/`--force-unstable`/`--manifest-dir`），所以"有没有 TUI 在跑"不再改变同一条命令的效果——`--manifest-dir` 也不再是例外：服务端在串行车道里切主目录再入队。服务端先应用参数再入队；参数不合法或应用失败时整批拒绝。退出码按回执给：`0` 已入队（或有拒绝明细但收下了文件）、`1` 全部被拒、`2` 请求本身失败（参数被拒、输出方式未定、实例正忙、协议版本不认识）。以前是"连上管道就返回 0"，脚本会把整批拒绝当成成功。
协议（`queue/src/Fbe.Tui/PipeProtocol.cs`，单行 JSON）：请求 `{"v":1,"id":"…","op":"add|hello|status","request":{…}}`，回执 `{"v":1,"id":"…","op":"add","ok":true,"code":"accepted|partial|rejected|busy|bad-request|version-unsupported",…}`；`hello` 回协议版本与两边包版本（`queueVersion` / `engineVersion` / `packLevel`），`status` 回暂停、类型锁、当前批次计数与正在跑的段。**没有 `v` 的请求按旧格式处理并回旧结构**，所以旧 CLI 连新 TUI 不会把成功读成失败；未知 `v` 直接 `version-unsupported`，不猜语义。服务端 4 个并行监听实例、`add` 一条串行车道（挂起上限 16，超出回 `busy`）、每连接 5 秒读超时、单行 1 MiB 上限——一次大目录扫描不再让后续 `add` 连不上。
`add` 的退出码（两种情况同一口径）：`0` 已入队、`1` 全部被拒或没有可入队的新文件、`2` 用法错（未知选项、`--out`/`--here` 同给、参数取值非法、输出方式未定）。
**TUI 里能看到版本（V3.29.20）**：窗口标题是 `FFmpeg Batch Queue V3.29.x — 状态 <目录>`，F1 帮助第一行同款。版本来自 `VERSION.txt`（构建时拷到可执行文件旁，找不到显示 `dev`），不再需要去翻安装目录。
**拖入路径（V3.29.20）**：把文件/文件夹从资源管理器或 Everything 拖进终端窗口时，终端多数情况下是把路径当**逐键输入**送进来（没有 Enter）。TUI 现在先把没有输入框时的可打印字符收进 90ms 的缓冲：整段能解析成现存路径就按拖入入队（与粘贴同一条路径过滤），否则按原来的字母热键逐个执行。所以"拖进去没反应、还顺手触发了取消/退出"不会再出现。若终端本身把拖放转成了 bracketed paste，仍走原来的粘贴通道。
**混合模式（V3.26.0）**：`--mode mixed`（别名 `mix` / `混合`）允许一个批次同时装视频、图片、音频；
没选它时，空队列拖进混合目录不再整次拒绝：先弹一张确认卡（`Enter` 建成 / `Esc` 不建，V3.28.9 的 R3'），确认后建的仍是普通混合批次。选它之后追加任意类型都收，状态行显示「混合（视频 2 / 图片 5 / 音频 1）」，
派发时按段的类型各走各的引擎（`-ChunkSize` 只在同类型内合并）。规则、数据模型与已知限制见
`docs/PRD-V3.26.0-MIXED-BATCH.md`，流程图见 `docs/MIXED-BATCH-FLOW.md`。
**跨卷分块（V3.26.1）**：分块按「类型 + 卷根」分组，`D:` 与 `E:`、`\\nas\share1` 与 `\\nas\share2` 不会合进同一组；
跨卷批次没有公共镜像根，外部输出模式下每段各自 `-InputPath`。图片一图一段：同卷图片在派发时仍合并成一次调用，跨卷不会合并；逐文件状态、产物与失败原因各自独立（V3.26.2）。

**模式是数据（V3.28.0）**：模式表在 `queue/modes.json`，一个模式 = `id/label/kind/aliases` + 各类型 profile、
收益门槛、`encoder`（`auto` / `x265`）与 `amfQpI/amfQpP`。改 JSON 就能调模式，不用改 C#、不用重编译。
加载顺序是「可执行文件旁边 → 上溯 6 层 → 环境变量 `FBE_MODES_PATH`」。四种结局各自的口径
（V3.29.38 补齐后两条的落点）：

| 情况 | 生效的模式表 | 诊断字段 | 事件流 |
|---|---|---|---|
| 哪里都找不到文件 | `Modes.BuiltIn`（内置 7 项） | `LoadError` 为空（正常装法，不算错） | 无 |
| 文件在但读不动 / JSON 坏 | `Modes.BuiltIn` | `LoadError` = 路径 + 异常类型与消息，带"已回退内置默认" | `modes-file-rejected` |
| JSON 能读但**一条都收不下**（逐条校验全拒） | `Modes.BuiltIn` | `LoadError` = 路径 + 每条的拒绝原因，带"已回退内置默认" | `modes-file-rejected` |
| 只坏了部分条目 | 文件里**其余条目** | `LoadWarning` =「谁、为什么」 | `modes-entries-skipped` |

第三种代价最大：用户自定义的 QP、收益门槛、自定义模式全被内置 7 项顶掉，而界面上模式列表照常是 7 项，
看不出少了什么——所以要去事件流里看 `modes-file-rejected`。V3.29.26 的**逐条拒收**正是为了让"坏一个"
不再掉进第三种：坏条目只丢自己，其余照常生效。
`amf-hevc` 仍按条目拒收：强制 AMF 让 10-bit 源整片 `SKIPPED_AMF_10BIT`，而电影/动漫素材里 10-bit 很常见。
`video-movie` 携带 AMF QP 22/24，实拍/MMD/混合仍是 24/26；x265 路径的质量仍由 profile 的 CRF 决定。
队列只在模式声明非 `auto` 编码器时传 `-Encoder`、在 QP 成对时传 `-AmfQpI/-AmfQpP`，
所以 V3.27.0 及更早批次的命令行逐字不变。

**预检字段（V3.28.1）**：`Compress-Video.ps1 -Plan -QueueResultPath <路径>` 的 `files[]` 现在带
`plannedEncoder` / `sourceBytes` / `durationSeconds` / `pixelFormat` / `resolutionClass`，
一次计划跑完就能算出「GPU 几个 / CPU 几个 / 跳过几个」和估时，不用再逐文件 ffprobe。
`-Plan` 与 `-QueueResultPath`、`-QueueJobId` 可同用（V3.28.1 实测）；不加 `-Plan` 时输出与 V3.28.0 逐字一致。
图片与音频引擎的 `-WhatIf` 仍是 `Write-Host` 文本、没有机器可读结果，预检只覆盖视频。

**冲突与顺序（V3.28.3）**：`BatchSettings.ConflictPolicy` 默认 `skip`——不给 `-Overwrite`，已有产物走引擎自己的三态保护
（`SKIPPED_EXISTS` 复用 / `SKIPPED_STALE_EXISTING` / `SKIPPED_UNTRACKED_EXISTING`），一个字节都不动；显式 `overwrite` 才传 `-Overwrite`。例外是源文件旁模式下的 `SKIPPED_UNTRACKED_EXISTING`：那个同名文件可能是真正的 `X.hevc.mp4` 源，给了 `-Overwrite` 也跳过（V3.29.16）。两条出路：删掉那一个产物后重跑，或用 `--replace-untracked`（V3.29.17，`BatchSettings.VideoReplaceUntracked`，一次性）让引擎带 `-ReplaceUntracked` 替换它（临时文件 + 原子替换，失败回滚，替换后写回清单）。
没有"加序号"：续跑靠清单认同一个产物，加序号会让每次重跑都生成新文件。
`BatchSettings.OrderPolicy` 默认 `video-first`：只改"谁先当队首"，视频最慢所以排前面，组内规则（同类型同卷、不要求连续）不变；
`as-added` 保持首次出现顺序。两项都在建批时冻结；`--order` 写默认设置，`--overwrite` 不写（一次性，V3.29.18）。

**TUI 预检卡（V3.28.4）**：`F5` 先预检再问——没有当前批次的有效报告就后台跑一次 `PreflightService`，
结果摆成一张卡（模式 / 输出 / 各类计数 / GPU·CPU·跳过 / 源体积 / 估时 + 口径 / 警告 / 阻塞），
`Enter` 才派发、`Esc` 返回；有阻塞时 `Enter` 不开跑，连按两次 `F5` 也绕不过去。
卡上的 `plannedEncoder` 会写进 `Segment.PlannedEncoder`（一段内结论一致才写），
`OrderPending` 因此在同类内按 `amf-hevc → 未知 → x265` 排：GPU 先跑，CPU 段随后填进来。

**预检可取消、失败不拦开始（V3.29.13）**：预检跑着的时候 `Esc` 就是取消——引擎 `-Plan` 的进程树被终止、
`preflight-*` 临时目录丢掉、状态回到"没跑过"；关窗口时也会先取消并有界等它收尾（不再留孤儿 `pwsh`）。
引擎 `-Plan` 的技术性失败（起不来 / 超时 / 没吐 `result.json`）只降级成报告里的"计划不可用"，
**不阻断开始**（PRD R10）：卡头会写"计划不可用（不拦开始）"，`Enter` 照常派发，只是 GPU/CPU 统计与估时不可信。
真正的启动阻断仍只有三种：输出方式没定 / 输出根不可写 / 没有可处理的媒体文件。

**无人值守（V3.29.13）**：`fbe-queue [模式] <路径...> -y [--out <目录> | --here]` 不再开 TUI——
入队 → 预检 → 开跑 → 等全部段终态 → 打印汇总并退出，适合计划任务。
退出码 `0` 全成功/跳过、`1` 有失败或中断、`2` 用法/配置/启动阻断（本次未开跑）、`130` 被 `Ctrl+C` 取消
（第一次是取消整批、引擎按文件边界收尾；再按一次直接退出）。已有实例在跑时直接报错退出，不会把任务交给它。
需要人做决定的那一步（输出方式没定、输出根不可写、预检有启动阻断）一律报错退出，绝不弹面板等按键。
模式在前、路径在前两种写法等价（V3.29.15）：`fbe-queue video D:\in -y --here` 与 `fbe-queue D:\in -y --here` 都进同一条无人值守路径；
不带 `-y` 时保持旧语义（`video <路径>` = 建批次，`<路径>` = 开 TUI）。
跑到一半的批次（上次崩溃 / 取消 / 预检阻断留下的）设置是冻结的，新文件会按它落盘，而回显读的是本次参数——
V3.29.51 起这种不一致在入队前就报错退出 `2`，并同时打印"现有批次"和"本次命令"的模式与输出位置（`D:\out` 与 `D:\out\` 视为同一处）。

**预检（V3.28.2）**：`fbe-queue preflight [模式] <路径...> --out <目录> [--json]` 在开跑前给结论——
扫描、校验输出方式与输出根可写、按卷对视频跑一次引擎 `-Plan`（命令行走 `EngineRunner.BuildArguments`，
与真正派发同一条），汇总「GPU 几个 / CPU 几个 / 跳过几个 / 源大小 / 预计耗时」。
退出码 `0` 可跑、`1` 有启动阻断（未选输出方式、输出根不可写、没有可处理文件）、`2` 用法错；
`-Plan` 的技术性失败不算 `1`，只在报告里进 `planUnavailable`（`--json` 里同时给 `planComplete`）。
只覆盖视频：图片与音频引擎的 `-WhatIf` 是 `Write-Host` 文本、没有机读结果，报告里只给数量并标「未预检」。
估时是经验倍速（AMF 3.0x / x265 0.5x，按分辨率档位折算），`estimateBasis` 一起显示，别当 benchmark；
产物体积不预估——没有码率模型就不该编一个数。注意 `-Plan` 的 `skipReason` 在计划态是动作标签
（`ENCODE_AS_IS` / `ENCODE_WITH_SCALE`），只有 `SKIPPED_*` 才算"会被跳过"。

**已处理文件（V3.29.50）**：`fbe-queue history [关键字] [--status …] [--since …] [--until …] [--batch …] [--kind …] [--limit N]`
查"刚才那个文件处理成什么样了"——数据只聚合队列快照里现成的批次（当前批次 + `Retention.HistoryLimit = 30` 个历史批次），
不新建台账、不读 `jobs/*.result.json`、不碰文件系统；粒度是段（图片分块一段带多个文件时显示"首个 等 N 个"），只收终态段
（完成/跳过/失败/取消/中断）。四个检索维度：路径关键字（输入或输出路径，也认批次号前缀）、`--status`（前缀语义）、
`--since` / `--until`（本地时间换算 UTC）、`--batch` / `--kind` / `--mode`。`--json` 给机读（camelCase、ISO-8601 UTC、
缺字节数给 null 而不是 0）。TUI 侧是 `Ctrl+R` 面板，同一份数据、输入即过滤。超过 30 个批次要追溯，用引擎按批次写的 `report-*.csv`。

**批次复盘报告（V3.29.127 Phase 3，ReportLocation V3.29.129 补齐）**：`fbe-queue report [批次前缀] [--report-location central|source-root|custom] [--report-dir <目录>] [--json]` 按当前批次（或指定 Id 前缀/最近历史批次）生成 RunReport 目录；`fbe-queue bundle [批次前缀] [--out <zip或目录>] [--sanitize] [--report-location central|source-root|custom] [--report-dir <目录>] [--json]` 先重生成报告再导出 Review Bundle zip。`ReportLocation` 三模式：`central`（默认，状态目录同级 `Reports\<RunId>`）、`custom`（`--report-dir` / 配置 `reportDirectory` 作报告根）、`source-root`（中央报告照常生成，另把完整副本拷到源根 `_ffmpeg-reports\<RunId>`；源根取批次 `MirrorRoot`，空则取输入公共祖先；`run-summary.json` 的 `reportLocation`/`reportLocations` 列出模式与全部位置）。显式 `--report-location`/`--report-dir` 写入 `<stateDir>\report-location.json` 持久化 `reportLocation`/`reportDirectory`（独立配置文件，不改 `queue-v1.json`；Worker 自动报告与 TUI `Ctrl+B` 沿用）；`custom` 缺目录或非法时告警回退 Central，写源根副本失败只记 warning 不阻断中央报告。每份报告含 `run-summary.json` / `run-summary.md` / `jobs.csv`（45 列）/ `events.jsonl`（统一信封）/ `environment.json` / `settings-snapshot.json`（请求设置 + 配置签名 + 每条任务实际编码器与有效参数）/ `engine-versions.json`，以及 `logs/`（队列与引擎诊断副本）和 `manifests/`（sidecar 副本）；不复制媒体正文。批次自然收工或整批取消（无活动段）时 Worker 自动 best-effort 生成，失败只记 `run-report-failed` 事件。Review Bundle 永不打包媒体扩展名，`--sanitize` 后不含盘符绝对路径（含正斜杠）、`file:///` 内嵌路径、本机机器名与用户名路径段；摘要里的 `resources.throttling`（温控/GPU 节流挂起）与 `resources.qualityReduction`（`gpu-util-downshift` / `low-gain-retry`）分开统计，用于把资源节流与主动降质分开复盘。V3.29.128 加固：重生成会重建 `logs/` 与 `manifests/`（旧尝试残留不再污染资源计数；manifest 同名副本自动加 `-2/-3` 后缀）；`jobs.csv` 带 UTF-8 BOM；跳过项不计入体积/收益最值与逐行收益列，只在 `counts.skipped` / `bytesByKind.*.skipped` / `lowGainSkipped` 单列；`QpI/QpP` 仅 AMF CQP 行填写，`QualityTarget` 对 CQP 取 `amfQpI`、对 CRF 取 `effectiveCrf`；未完成批次（仍有活动段时）生成报告不设事件窗口上界、同样保留队列事件（全部段终态才按最后 FinishedUtc + 5s 收口）。

**动漫参数已定稿（V3.29.4，此前 V3.28.2–V3.29.3 标临时）**：`video-anime`（别名 `anime` / `动漫`）沿用 `movie` 的 profile 与 AMF QP 22/24。
0.46 Mbps 与 3.47 Mbps 两档码率、各两轮带 VMAF 的扫描都指向 movie 是平衡档，所以 `temporary` 已摘，
预检与界面不再提示"参数临时"；证据见 `docs/2026-12-06-anime-params.md`。

**QP 迁移只对新批次生效（V3.28.0）**：QP 进参数指纹，换默认值本来会把存量电影产物从 `SKIPPED_EXISTS`
打成 `SKIPPED_STALE_EXISTING` 并整库重压。`Compress-Video.ps1` 另算一份「按旧默认 24/26」的签名，
只有本次 QP 偏离默认且清单与该旧签名逐字相同才复用，并每批记一次 `existing-qp-migration-grace`；
按新 QP 重压过的产物写的是新 QP，宽限不会再命中。
三个引擎的逐文件进度都按 `source` 只更新对应段；编码中收到取消会立即杀掉 ffmpeg 进程树并丢弃未发布临时文件。
`-ChunkSize > 1` 只建议用于大量小文件，电影/动漫保持 1（省下的是每文件一次 pwsh 启动与估时探针）。
TUI 正在运行时，`add --mode … --out …` 通过命名管道把这些值交给持有队列的实例写入，仍然是单写入者。

默认目录（V3.25.6）：`%LOCALAPPDATA%\FFmpegBatchEncoder\…` 建不出来时，依次退到 `%APPDATA%`、用户目录、`%TEMP%`，
最后退到程序目录旁的 `.fbe-queue\`（`bin/` 已被忽略），并把实际路径打在启动信息里——受管环境里整个用户目录都可能不可写。
自检的临时工作目录走同一套回退，所以不必先改 `$env:TEMP`。

## 2. 入队方式（拖动 = 粘贴路径）

| 入口 | 用法 |
|---|---|
| TUI 内 | 按 `Enter` 或 `F2`，输入或粘贴路径，回车；可一次多行/多路径 |
| 终端拖入 | 把文件或文件夹从 Everything / 资源管理器拖到 Windows Terminal 窗口即入队，不用再按回车（V3.29.14） |
| 命令行 | `fbe-queue add <路径...>` 或 `fbe-queue <模式> <路径...>`；已有实例时通过命名管道转交，不会启动第二个实例 |
| 清单文件 | `fbe-queue add --list paths.txt`（V3.29.57）：Everything 里选一批 → "复制完整路径" → 存成文件。几百个路径不会撞命令行 32767 字符上限 |
| 管道 | `dir /b *.mkv \| fbe-queue add --stdin --here`（V3.29.57）：同一个读法，直接从标准输入拿 |
| "发送到"菜单 | 把 `fbe-queue-add.cmd` 的快捷方式放进 `shell:sendto`，选中文件后右键"发送到 → 队列"（V3.29.57；脚本与 `fbe-queue.exe` 同级时直接调它，退出码原样透传） |

说明：终端拖入是"拖到终端 = 粘贴路径"，不是 OLE 拖放；多文件时终端会粘贴多个带引号路径，
`MediaKinds.SplitInputLine` 负责解析。V3.29.14 起 TUI 订阅 bracketed paste，整段路径直接进队列：
只收当前模式那一类（视频批次里的图片/音频、非媒体、本工具产物、不存在的路径分别计数并在消息行点名），
目录照收，重复路径去重；解析不出任何现存路径的普通文本粘贴仍交给输入框。**真正的资源管理器
松手入队不做 OLE 拖放接收端**，改用命令入口 `fbe-queue add` 与 Send To 包装，见
`docs/ARCHITECTURE-V3.30.md` §4.4。

## 3. TUI 按键

功能键为主，字母为辅：**中文输入法激活时，单字母会被输入法候选栏吞掉**（实测按 `a` 只会弹出
候选栏、命令不进应用），功能键和回车不受影响。日常建议用功能键；字母键在英文输入下同样可用。

| 功能键 | 字母 | 作用 |
|---|---|---|
| `Enter` / `F2` | `a` | 添加文件/文件夹（入队） |
| `F6` | `m` | 选模式（列表按 `modes.json` 生成：实拍 / 电影 / 动漫 / 动漫归档 / MMD / 图片 / 音频 / 混合；↑↓ + Enter，数字键直选，Esc 取消） |
| `F10` | `o` | 设置页（V3.28.5，V3.29.11 扩到 9 项，V3.29.98 扩到 11 项，V3.29.100 扩到 12 项，V3.29.104 扩到 13 项，V3.29.130 扩到 14 项，V3.29.142 扩到 15 项）：输出位置 / 冲突策略 / 顺序策略 / 分块大小 / 解码·滤镜线程（自动 = 引擎按预算函数推导：16 核 = 解码 4 / 滤镜 3） / 验证超时 / **封面策略（保留原有 `keep` / 覆盖 `overwrite`）** / **低收益重试次数（0~3，默认 2）** / **温度保护（关闭 / 85℃ 仅文件之间 / 85℃ 加编码中挂起）** / **GPU 利用率（关闭 / 只观测 ≥90% / 越线节流）** / **后续文件降档（关 / 开：连续 2 个文件越线后 QP+4 / CRF+2，最多 2 档）** / **预估采样（关 / 快 8 秒×1 点 / 准 8 秒×3 点，V3.29.130）** / **重叠校验（关 / 开：仅 AMF + 完整校验 + 非末文件异步重叠，V3.29.142）** / **日志保存路径** / 关闭。改动落在默认值，**未开跑的当前批次一起同步**；当前批次已开跑则只影响之后新建的批次。日志保存路径写进状态文件记住，之后不给 `--log-dir` 也按它走。字母 `o` 仍直接打开输出方式 |
| `F5` | `s` | 预检本批并弹卡（V3.28.4：卡上 `Enter` 才派发、`Esc` 返回；输入行开着也有效：先提交框里的路径再预检；空队列/已跑完会给提示；有阻塞项或目标目录不可写会拦住并给出改法） |
| F7 / Space | p | 暂停 / 继续（只停止派发下一段，当前 FFmpeg 不受影响）。Space 只在输入行与面板都没开时生效。**开了 `--gpu-sample` 时暂停也会继续采样**：采样器跟整批时间线走，直到批次没有活动段才收尾，暂停期间的空闲读数别当成编码活动 |
| `F8` | `c` | 取消当前段：按一次=文件边界停（写取消文件，引擎做完当前文件退出 90）；3 秒内再按=立即强杀（当前文件不完成，见下方「三种取消」） |
| `F9` | `C` | 取消整批（当前段取消 + 其余 Pending 标记取消，批次结束释放类型锁）；要按两次，3 秒内有效 |
| `F3` | `r` | 重试失败/中断/取消的段（新 attempt，不复用旧 partial） |
| `F4` | `x` | 清理完成项（只影响队列展示，不删媒体、sidecar 或报告） |
| `F11` / `Ctrl+Y` | — | 复制当前视图（状态、批次、队列、最近消息）到系统剪贴板 |
| `Ctrl+R` | — | 已处理文件面板（V3.29.50）：当前批次 + 最近 30 个历史批次的终态段；顶部过滤框输入即筛（路径/批次号前缀），↑↓ 浏览，Enter 把完整路径放进消息区，Esc 关闭 |
| `Ctrl+L` | — | 打开本批日志目录（同汇总页的 `L`，但控制键不受中文输入法影响） |
| `Ctrl+B` | — | 生成 RunReport 并导出 Review Bundle zip（V3.29.127 Phase 3），消息区显示 zip 路径 |
| `F1` | — | 按键帮助（键位表 + 当前状态下的注意事项） |
| F12 | q | 退出 |

批次全部终态后自动弹**汇总页**（V3.29.0，FR-8）：成功/跳过/失败/取消/中断计数、总节省与占比、失败原因逐条列（最多 8 条 + 另有 N 个）。卡上 Enter 返回待命、F3 只重跑失败段、Ctrl+L 打开本批日志目录、Ctrl+Y 复制本页。单字母 L 仍可用，但中文输入法会吞掉，建议记 Ctrl+L。

列表行的列数随窗口宽度降级（FR-7）：≥100 列给全列（进度条 + 百分比 + fps + ETA + 编码器），80–99 去 fps，60–79 去编码器与 ETA，<60 只留「图标 + 文件名 + 百分比」。底部提示行只列当前状态真能用的键（FR-6）；段在降温等待时显示 ⏸ 降温等待 78.4℃（引擎 	hermal-wait 进度记录），超过 60 秒没有进度显示 ⏸ 无进度，F8 按下后显示「取消中」。(V3.29.0)

路径输入行里同样建议切到英文输入，或直接拖入/粘贴路径（粘贴不受输入法影响）。输入行开着时功能键仍生效（`F5` 先提交框里的路径再开始）；选择面板开着时字母键不穿透，避免误触 `c`（取消当前）或 `q`（退出）。

**复制（V3.25.16）**：TUI 启动时不再开启鼠标捕获，Windows Terminal / conhost 里可以直接拖选、`Ctrl+C` 或右键复制；整套界面（含失败原因）也可以按 `Ctrl+Y`（或 `F11`）一次性进剪贴板，文本无 ANSI、无框线。以前开着鼠标捕获，拖选会被当成界面事件，"选中→复制"永远不生效。写剪贴板先走 Windows 自带的 `clip.exe`，Terminal.Gui 的接口只作兜底——它在部分驱动下会返回成功却没真写。注意 Windows Terminal 把 `F11` 当全屏，那里请用 `Ctrl+Y` 或直接拖选。

### GPU 利用率限载的一次性开关（V3.29.107）

F10 第 10/11 项适合"设一次长期用"，计划任务和脚本则不该为此去点界面。命令行给了九个开关，
全部**一次性**（只进这次入队建的批次，不写默认设置），取值范围与引擎 `ValidateRange` 一致，
越界在命令行就拒，不留给引擎启动时 throw：

| 开关 | 取值 | 作用 |
|---|---|---|
| `--gpu-util-observe` | 开关 | 只观测本进程 VideoEncode 占用并记账，不挂起 |
| `--gpu-util-watchdog` | 开关 | 越线按占空比挂起/恢复 ffmpeg（挂起上限同温控） |
| `--gpu-util-max-percent` | 50~100 | 越线阈值（引擎默认 90） |
| `--gpu-util-poll-seconds` | 15~600 | 采样间隔（引擎默认 30；单次计数器查询本身约 2 秒） |
| `--gpu-util-downshift` | 开关 | 越线后对后续文件抬 QP/CRF；只给这一项会自动补观测 |
| `--gpu-util-downshift-after-files` | 1~20 | 连续 N 个文件越线才降一档（默认 2） |
| `--gpu-util-downshift-qp-step` | 1~8 | 每档 AMF QP 步长（默认 4） |
| `--gpu-util-downshift-crf-step` | 1~8 | 每档 x265 CRF 步长（默认 2） |
| `--gpu-util-downshift-max-steps` | 1~4 | 最多降几档（默认 2） |

有两处口径与引擎侧保持一致：只给降档会自动补 `--gpu-util-observe`（没占用数据就永远数不出
"连续越线"）；批次已经建好时开关不生效，命令会明说一句而不是静默丢弃。

### 温度保护的一次性开关（V3.29.109）

同一套思路补到 F10 第 9 项（温度保护）。四个开关，同样只进这次入队建的批次：

| 开关 | 取值 | 作用 |
|---|---|---|
| `--thermal-max-c` | 1~120 | 到这条线就暂停/挂起，回落到回差以下再继续（不给 = 沿用设置里的阈值，默认关） |
| `--thermal-resume-c` | 1~120 | 恢复温度；不给则由引擎按阈值 -8 ℃ 算，且必须低于阈值 |
| `--thermal-watchdog` | 开关 | 编码中的实时温控：越线挂起 ffmpeg、回落恢复（默认只在文件之间停） |
| `--thermal-require-sensor` | 开关 | 读不到温度就不跑（默认只告警继续） |

**`--thermal-watchdog` / `--thermal-require-sensor` 必须有阈值**，所以给它们时通常要一起给
`--thermal-max-c 85`。这不是形式主义：引擎在阈值 ≤ 0 时整套温控直接跳过，两个开关会变成静默空转；
而只给 `--thermal-watchdog` 不给阈值时，引擎要到派发那一刻才 throw，整批已经建好、只能看着它失败。
所以这条组合在入队之前就被拦下来，回差倒挂（`--thermal-resume-c 85 --thermal-max-c 85`）也一样。

## 4. 核心规则（与推荐方案一致）
- **R0 模式与输出方式**（V3.25.5 / V3.25.7 / V3.25.16）：模式只决定引擎与 profile/门槛（`BatchSettings.Mode` + 对应字段），
  输出方式单独定（`OutputMode=external` + `OutputRoot`，或 `OutputMode=source` 写源文件旁）。选了模式后，
  其它类型的输入按项拒绝（`RejectReason.ModeMismatch`）并提示切模式，不会触发 R3 的「整批打回」——
  用户拖一个混合目录进来时，该进队列的照进。**换模式先查该类型记过的输出位置**（V3.28.6）：记过就沿用，首次使用或混合根不一致才回到"未选"要求选一次
  （视频根里塞图片、图片根里塞音频，事后是看不出来的）；清空只作用于"下一批"，已入队批次的输出根不动。
  输出方式"未选"时 `Add` 直接拒绝并说明怎么设（TUI 按 `F10` 设置页第一项或 `o`，命令行 `--out` / `--here`），不再"加进去了却派发不出来"。
  选完输出方式后直接回到添加状态，不用再按一次 `Enter`。
- **R1 锁**（V3.26.0 起分两种）：单类型批次首次成功添加决定类型并加锁，锁未释放前其它类型在入口直接拒绝、不入队、不建批次；
- **R2 同类型追加**：追加为批次尾部的新 Pending Segment；当前 Segment 的 FFmpeg 不重启、不注入。
- **R3 混合输入**（V3.28.9 起为 R3'）：队列为空且没选混合模式时，混合类型先返回"待确认"、什么都不落盘（不建批次、不上锁）；确认卡 `Enter` 才带 `allowMixedKinds` 重建，`Esc` 相当于没发生过。命令行没有确认卡，仍按老路提示 `--mode mixed`；
- **R4 不移动源文件**：导入只读 `FileInfo` 元数据，不 Copy/Move/Rename/Delete，不建硬链接或符号链接；
  队列状态只写状态目录；引擎只读源文件。
- **R5 一个活动批次**：单 Worker，一次一个 Segment；批次全部终态后释放类型锁，可切换类型。
- **R6 派发门禁**（V3.25.11）：加文件只排队，批次由 `Start`（TUI 的 `F5`）放行——新批次与重启后的批次
  都停在待处理。`Start` 之前先实测目标目录：external 验输出根，`OutputMode=source` 验每个待处理段的源目录，
  办法是在里面建一个探针子目录再删掉（和引擎建 `_logs` 同一类操作）。任何一处不可写就**整批不派发**、
  段保持 Pending，并把不可写路径与改法打出来（换 `--out <可写目录>`）。
  引擎没写 `result.json` 时，段的说明带引擎自己喊的最后一句（去 ANSI、跳过 `[queue]` 行、截 300 字）。

- **R7 装在哪**（V3.25.12）：把构建产物装到**仓库外**（本机用 `D:\Tools\fbe\`，旁边放 `fbe-repo.txt`
  写仓库绝对路径，`ResolveRepoRoot` 会读；`--repo` 仍然优先）。原因：这台机器上，跑在仓库目录里的 exe
  只能写仓库内，媒体目录一律 `UnauthorizedAccessException`；同一份 exe 放到仓库外就正常。
  拿不准就先跑 `fbe-queue probe <目录...>`——它和门禁用的是同一套探针，会逐个目录告诉你可写/不可写和系统原文。
  改了输出方式之后，**还没开跑**的批次会跟着改（`UpdateDefaults` 同步到全 Pending 的当前批次）；已经跑过的批次不动。

## 5. 实现要点

- **按职责拆 partial（V3.29.58）**：`QueueService` 仍是**一个类型**，入队那一块（`Add` / `ApplyAddLocked` / 划镜像根 / `KnownPaths` / 拒绝理由文案）在 `QueueService.Intake.cs` 里，主文件 1941 → 1492 行。状态字段与 `_gate` 没搬，"扫描在锁外、`ApplyAddLocked` 在锁内"的顺序不变。自检用反射盯着 `Segment` / `BatchSettings` / `Batch` 的每个可写属性都被 Clone 覆盖（漏一个会点名），并检查每个 `RejectReason` 都有中文文案。
- **快照原子写**：`queue-v1.json.tmp` → `File.Replace`（旧文件留成 `.bak`）；坏快照改名留证后回退 `.bak`。
- **快照版本（V3.29.23）**：`SchemaVersion` 不只是写。读到高于 `QueueStore.CurrentSchemaVersion` 的快照直接拒绝（退出 2，原文件不动、不当空队列）；低于当前则迁移补版本并落盘，旧内容留 `.bak`，事件 `snapshot-migrated`。
- **事件日志**：`queue-events.jsonl` 追加（add / segment-start / segment-finish / cancel-* / retry / reconcile）。
- **导入过滤**：跳过 reparse point、隐藏/系统、`.` 开头目录、`_logs`、`_ffmpeg-reports`、输出根子树，
  以及本工具产物（`*.hevc.mp4`、`*.optimized.*`、`*.archive.flac`、`*.portable.m4a`、`*.compact.opus`、
  `*.partial.*`）与 sidecar；最近写入的文件做稳定判定（2 秒窗口内按 `StableSamples`=3 次采样，任一次大小/mtime 变化就拒绝；`--force-unstable` 可强行收下，单独记 `UnstableAccepted`）。
- **去重**：规范化完整路径 + 大小写不敏感，仅与当前批次 Pending/Running 段比较。
- **引擎调用**：`pwsh -NoProfile -NonInteractive -File <引擎> … -ExitWithCode -QueueJobId … -QueueProgressPath …
  -QueueResultPath … -CancelFilePath …`；参数用 `ArgumentList` 传递，不拼 shell。
- **进程树**：Windows Job Object（`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`），取消超时或应用退出不留孤儿 ffmpeg。
  绑定失败（嵌套作业、受限环境）会记一条降级警告，并把 `JobAssigned=false` 留在 `RunningJob` 上——
  取消回退靠这个状态选路，不靠 `TerminateJobObject` 的返回值（作业为空时它同样返回 TRUE）。
- **进度**：增量 tail progress JSONL，只更新内存，不每次重写快照。
- **线程口径**：视频任务显式带 `-DecoderThreads` / `-FilterThreads`（`BatchSettings`，默认 -1 = 引擎自动；V3.29.130 起自动由引擎的预算函数推导：解码 + 滤镜 ≤ 核数 − `X265Pools` − 1，16 核且 pools=8 时 = 解码 4 / 滤镜 3），不再让引擎吃满全部核。完整解码验证由引擎 `-VerifyThreads` 自动档限线程（核数 1/4 钳 2..4），队列不单独透传。
- **清单落点（V3.29.14 起，V3.29.20 覆盖三类媒体，V3.29.22 与日志目录解耦）**：`OutputMode=source`（源文件旁）时，队列对所有媒体类型都传
  `-ManifestDirectory <清单主目录>`：视频 `.ffmpeg-batch.json`、音频 `.audio-batch.json`、图片 `.image-batch.json`
  都不再散进素材目录；引擎按"产物绝对路径哈希"命名并查找，续跑判定与以前一致。**混合批次同一条规则**——
  按媒体类型分组派发，各组写同一个 `manifests\`，靠后缀区分，互不误读；不存在"只有纯视频批次才集中"的例外。
  `manifests\` 是续跑依据，**不要清理**；清理了也不会重压——没有清单的同名产物逐文件跳过
  （`SKIPPED_UNTRACKED_EXISTING`，源目录模式下给不给 `-Overwrite` 都一样，那个文件可能是真正的同名源），
  只影响那一个文件，同批其它文件照常编；确认不是源就用 `--replace-untracked` 显式放行（V3.29.20 起三种媒体一致）。
  主目录在启动时解析一次并写进状态文件：升级首跑沿用 `<--log-dir>\manifests` 里的存量清单，新装落
  `%LOCALAPPDATA%\FFmpegBatchEncoder\manifests`；**改日志目录只换日志，清单不动**。主目录建不出来时整批不派发并写明原因。
  读清单时主目录找不到会回退产物旁的 sidecar。
  `Repair-ResumeManifest.ps1` 也认集中清单（按"源目录 + 路径哈希"定位，哈希不符报 `SKIP_OUTPUT_NOT_FOUND`）。
- **崩溃对账**：启动时 `Running` 段一律标 `Interrupted`（绝不静默标 Completed），`Pending` 保留。

### 列表行与汇总行（V3.25.14）

列表每行 = 状态标记 + 文件名 + 结果。压完就带数字，不用再翻日志：

| 段状态 | 行尾显示 | 例 |
|---|---|---|
| 跑着 | 进度百分比 + 当前阶段 | `a.mp4  62%  encode` |
| 完成 | 压制比率 + 耗时 | `a.mp4  比率 38% · 12s` |
| 跳过 | 跳过原因（`SKIPPED_*`） | `b.mp4  跳过 SKIPPED_ALREADY_HEVC` |
| 失败 | 关键原因，截到 72 字符 | `c.mp4  失败：ffprobe 探测超时（120 秒）…` |
| 取消 / 中断 | 各自文案 | `d.mp4  已取消` |

列表下方第二行是批次汇总：`耗时 9s  成功 1 · 跳过 1 · 失败 1 · 取消 0 · 待处理 1 / 共 4  总节省 620 MB`。
跳过单独计数，不并进成功；节省按"已完成且源/产物都读到长度"的段累加，整批变大时写"总体积增加 X"。
口径来自 `Batch.Summarize`（纯函数）与 `Segment.RatioPercent` / `Elapsed`；产物长度用发布后的真实文件补，
失败原因按 跳过原因 → 引擎日志尾 → 段消息 取值。空闲时"当前"行不写"无运行任务"，而是最近结束那个任务的
`状态 · 耗时 · 压缩率 · 本批总节省`（V3.29.14，`BuildLastDoneLine`），跳过/失败也带原因。
### 三种取消，边界要分清

| 动作 | 入口 | 当前文件 | 临时产物 | 用户可见结果 |
|---|---|---|---|---|
| 取消当前文件 | `F8` 按一次 | 做完才停（引擎在文件边界检查取消文件，exit 90） | 引擎自己清理 | 段 `Cancelled`，产物正常落地 |
| 立即终止 | `F8` 3 秒内再按一次 | 立刻中断，**不会完成** | 队列按引擎登记清单删 `*.partial*` | 段 `Cancelled`，日志记 `kill=job/tree` |
| 取消超时强杀 | 自动（宽限 30s） | 引擎不配合时强杀 | 同上 | 段 `Cancelled`；杀不掉则 `Interrupted` |

强杀后还有 **15 秒收敛窗口**（`KillSettleSeconds`）：进程仍不退出就放弃等待，标 `Interrupted` 并把原因写进段消息。
没有这条上限时，不可终止状态会让派发循环永远空转，`finally` 里的兜底永远执行不到。

强杀清理只删**引擎登记过的路径**（`jobs/<jobId>.temps.txt`，一行一个），并且再校验文件名含 `.partial`。
不按 `*.partial.*` 通配扫描——`xxx.partial.mp4` 在本引擎里是合法源文件，通配会误删用户文件。

## 6. MVP 范围与已知限制

做：单实例 TUI、路径/命令行/终端拖入入队、目录递归、锁（单类型 / 混合）与拒绝提示、开始/暂停/取消/重试/清理、
原子快照、事件日志、崩溃恢复、源文件只读。

不做：真 OLE 拖放（没有接收端，改用 §2 的命令行入口）、跨类型排队（按决策直接拒绝）。
未做（后续）：多 Worker 并发、精确 ETA。

分块派发（V3.25.0，V3.26.2 调整图片）：`--chunk-size N`（或 `BatchSettings.ChunkSize`）>1 时，视频/音频把连续的 Pending 段
合成一次引擎调用——列表写到队列自己的 `jobs/<jobId>.inputlist.txt`（UTF-8 无 BOM，不写源目录）并传
`-InputListPath`，同时把建批时固定下来的批次根作为 `-MirrorRoot`，引擎 result 的 `files[]` 再按路径映射回
每个 Segment。默认 1，即每文件一个进程，与 V3.24 行为一致。图片一图一段，同卷图片在派发时全部合并成一次调用，不受此设置影响。

批次镜像根（V3.25.1）：`BatchSettings.MirrorRoot` 在建批时算成整批输入的公共父目录并随快照持久化，
追加文件时**只增不减**地扩展（批次已开始也接受：已完成项产物位置不变，未开始的段按新根落盘）。
于是同一个文件不论被分到哪个 chunk，产物路径都与单文件跑一次完全相同。

保留策略（V3.25.2）：**历史批次只留最近 30 个**（`Retention.HistoryLimit`），被淘汰批次与崩溃孤儿在
`jobs/` 里留下的文件一并删除——只删队列自己写的四种后缀（`.inputlist.txt` / `.progress.jsonl` /
`.result.json` / `.cancel`），媒体、sidecar、报告和任何未知文件名都不碰。收敛时机是启动时一次 +
每次批次归档；有动作就写一条 `history-pruned` 事件（`limit` / `droppedBatches` / `deletedJobFiles`）。
`queue-events.jsonl` 超过 8 MiB 轮转成 `queue-events.1.jsonl`（只留一份旧档），事件流同样有界。
删不掉的（被占用）跳过，下次再试。

已知限制：

- `ChunkSize` 在入队时随批次设置锁定，只对之后新建的批次生效；已入队的批次不会因为改了默认值而变化。
- 保留数量写死 30（`Retention.HistoryLimit`），暂不提供 `--history N` 之类的配置项。
- 取消是协作式的：引擎在阶段边界检查取消文件；超时后前端终止进程树，此时引擎来不及清理的
  `*.partial.*` 不会被前端删除（partial 不带 jobId，前端不做猜测性删除），只记日志。
- 图片转 JPEG 时前端自动传 `-AlphaBackground "255 255 255"`（引擎要求，否则启动即报错）。
- 图片任务由队列强制 `-MaxWorkers 1`。
- 引擎日志由队列按 job 指定落点：`<--log-dir>\jobs\<jobId>\`（V3.25.15 起，引擎不再往输出目录写 `_logs`）；队列自己的 `queue-<jobId>.log` 在 `<--log-dir>` 根下。V3.29.11 起落点可在 TUI 的 `F10` 第 14 项里改并记住（写进状态文件），命令行不给 `--log-dir` 时就读这份记住的值。
- 视频侧两项新设置（V3.29.11）：**封面策略** `keep`（默认，源有封面就沿用）/ `overwrite`（源有封面也抽帧替换）与**低收益重试** `0~3`（默认 2：压完比源大或省不到门槛时，自动把 AMF QP +4 / x265 CRF +3 再编，仍不达标才跳过并写明重试次数）。只在偏离引擎默认时才会往引擎命令行里加 `-CoverPolicy` / `-LowGainRetries`，所以默认命令行与 V3.29.10 逐字相同。
- **资源优先配方**（V3.29.130）：`VideoEstimateSampleSeconds = 0`（或 TUI `F10` 第 12 项「关」）关掉视频预估采样；`VideoLowGainRetries = 0` 关掉低收益自动重试（原本可能靠更激进参数重试救回来的文件现在直接 `SKIPPED_NOT_SMALLER`，属语义变化，不是无副作用开关）。队列进度轮询间隔为 400 ms（V3.29.130 由 200 ms 放宽），文件读取与 JSON 解析在队列锁外完成。
- **预估采样**（V3.29.130）：`BatchSettings.VideoEstimateSampleSeconds`（默认 8，0 = 关）与 `VideoEstimateSamplePoints`（默认 3，1 = 单点快速）；只影响 ETA 与输出体积预估，不改编码质量参数。只在偏离默认（8 / 3）时才往引擎命令行加 `-EstimateSampleSeconds` / `-EstimateSamplePoints`（0 秒时不带点数；越界钳到 60 / 1..5），默认命令行逐字不变。TUI `F10` 第 12 项「预估采样」：关（0 秒）/ 快（8 秒 × 1 点，误差带 0.5–1.5 倍）/ 准（默认 8 秒 × 3 点，误差带 0.8–1.25 倍）。 V3.29.132 起引擎在 10 分钟以下短片自动降为 1 点（`ShortClipCapped`，误差带 0.5–1.5 倍）；本批已有完成文件后 ETA 改用历史吞吐量（`throughputSource=history`）。
- **重叠校验**（V3.29.142）：`BatchSettings.VideoOverlapVerify`（默认 false = 不传，命令行逐字不变；true 才派发 `-OverlapVerify`），TUI `F10` 第 13 项「重叠校验」，`Run-NightBatch.ps1 -OverlapVerify` 透传。仅实际编码器 `amf-hevc`、启用完整解码校验且非末文件走后台异步校验；x265/`-NoDecodeVerify`/末文件仍同步。V3.29.142 起编码循环在下一文件编码期间轮询 `AsyncResult.IsCompleted`，完成即 join 发布上一个文件；队列 `publish/completed` 百分比单调不回退。代价是内存/CPU 并发：4K 校验峰值约 378 MB 叠加在编码进程上，`-VerifyThreads` 默认 4（全核 8 线程约 850 MB）；无收益或低收益产物不会起校验。要省资源保持关闭。
- **校验耗时占比统计**（V3.29.132，P2-2 前置）：每个文件校验结束记 `validation-timing`（`verifySeconds` / `encodeSeconds` / `verifySharePercent`），清单补 `verifySeconds` / `verifySharePercent`，批次 summary 与 `batch-finish` 事件补 `totalVerifySeconds` / `verifySharePercent`；编码/校验重叠流水线先以日志占比（是否超过 15%）为决策依据。
- **队列侧与引擎侧 GPU 采样互斥**（V3.29.132，P2-3）：`--gpu-sample` 与引擎 `-GpuUtilObserve` 不再同时枚举 `\GPU Engine(*)`；纯观测时队列采样优先、引擎命令行不派发 `-GpuUtilObserve`，启用 `-GpuUtilWatchdog` / `-GpuUtilDownshift` 时引擎控制采样优先、本批不启动队列采样器。
- Terminal.Gui 仍用静态 `Application` API：当前锁的 2.6.0 编译 0 警告，但升级到把该 API 标记过时的版本会冒出 CS0618，迁移到 `IApplication` 属后续重构（V3.29.16 复核：这句话以前的"6 条警告"已不符合现状）。
- 自检里「淘汰批次的 jobs 文件删除」这一条：受管沙箱/安全软件可能把 `File.Delete` 变成"返回成功但文件仍在"
  （重命名、复制正常），此时该项改按事件里 `deletedJobFiles` 计数对账，并在详情里标 `删除生效=False`。
  真实环境（用户自己双击/终端运行）不受影响。

## 7. 自检覆盖

<!-- queue-selftest: core=299 engines=322 -->

`fbe-queue selftest`（299 项核心）与 `fbe-queue selftest --engines`（共 322 项）覆盖：
导入分类与产物排除、空队列混合拒绝、类型锁与切换、去重、快照重载、取消整批释放锁、
崩溃对账、路径解析、混合批次（一批三类、追加任意类型、派发分组不跨类型、按段选引擎、快照往返）、模式预设（只写自己那类参数、短名/别名解析、混合目录按项拒绝、未选输出方式时拒绝入队并给出设置办法、模式随默认设置持久化）、
命令行三步化（第一个词是模式即 add、同名词文件夹在场时模式优先、`--out` / `--here` 决定输出方式、二者互斥、`--here` 落 source / `--out` 落 external、未知选项直接报错、`--` 之后的词当路径）、命名管道（请求体透传 `--chunk-size` / `--order` / `--audio-fallback` / 两个一次性开关、回执按 Accepted/Rejected 算退出码、参数非法时服务端整批拒绝）、按键映射（Enter/F1–F12 全表、字母回退且 `c`/`C` 不同义、未绑定键不动作）、
分块派发（默认 `ChunkSize=1`、单文件分组仍走 `-InputPath`、多文件分组改用
`-InputListPath` 且列表落在 jobs 目录/无 BOM）、音频/视频/图片真实引擎端到端、运行中追加、
运行中拒绝其它类型、取消当前段（exit 90 / Cancelled）、取消后无 partial 残留、
取消回退（作业对象绑定失败仍能强杀、绑定成功但 Terminate 失败时回退进程树、强杀只执行一次、未注册组不谎报成功、
强杀清理只删登记的 `*.partial*` 而不碰真实产物与未登记文件）、
`ChunkSize=2` 合成一次调用并把逐文件结果映射回各段、镜像根（建批固定、单文件与合并派发同根、批次开始后追加根外文件时根扩展）、同名图合成一个 `-InputListPath`、稳定判定（整批只等一个窗口 + 多次采样抓住仍在写入的文件 + ForceUnstable 收下并单独记账）、展示口径（完成行比率/耗时、失败行关键原因、跳过单独计数、汇总行总耗时与成功/跳过/失败/待处理/共 N/总节省、输出变大写体积增加、字节按 MB 或 GB 格式化、收益不足的跳过行说人话——给体积变化与重试次数而不甩状态码原文）、已处理文件（只收终态、当前批次与历史去重、状态前缀语义、四维过滤、上限截断与列表行口径）、批次报告（report/bundle CLI 解析与 Ctrl+B、RunReport 文件齐全、摘要计数/字节/变大项/错误、CSV 转义与 settings-snapshot 实际编码器参数、配置签名不随输出/报告路径变化、引擎版本、复盘包不含媒体且脱敏无绝对路径/正斜杠/机器名/用户名段、质量列口径（AMF CQP vs CRF）与视频清单验证级别、跳过项不进收益极值与体积且单列 skipped、重生成清旧 logs/manifests 且 jobs.csv 带 BOM、未完成批次仍保留队列事件、QueueService 按批次前缀生成/导出）、线程口径（默认 -1 自动预算推导、队列显式透传、自定义值不改写）、重叠校验透传（默认关不派发、开启派发 `-OverlapVerify`，V3.29.142）与预估采样透传（默认 8/3 不派发、0 = 关、点数偏离 3 才传、越界钳到 60 / 1..5，V3.29.130）、保留策略（裁到 30 个批次 / 只删已知后缀的陈旧 jobs 文件 / 启动收敛 / `history-pruned` 留痕）、
多行粘贴（每行一个、路径带空格、带不带引号）、无人值守覆盖只作用于本次、全程源文件 SHA-256 不变、
队列快照不写入源目录。

**CI 上必须零 SKIP（V3.29.16）**：`selftest --strict-skip`（或环境变量 `FBE_SELFTEST_REQUIRE_NO_SKIP=1`）
把"本机判不了"当失败并列出是哪几条。删除被虚拟化的环境里，"取消回退删除 partial"会降级成 SKIP，
不加这个开关那条回归在 CI 里等于没跑；`Invoke-Pipeline.ps1` 的 SelfTest 段默认带上它。
导入分类与产物排除、空队列混合拒绝、类型锁与切换、去重、快照重载、取消整批释放锁、
崩溃对账、路径解析、混合批次（一批三类、追加任意类型、派发分组不跨类型、按段选引擎、快照往返）、模式预设（只写自己那类参数、短名/别名解析、混合目录按项拒绝、未选输出方式时拒绝入队并给出设置办法、模式随默认设置持久化）、
命令行三步化（第一个词是模式即 add、`--out` / `--here` 决定输出方式、二者互斥、`--here` 落 source / `--out` 落 external）、按键映射（Enter/F1–F12 全表、字母回退且 `c`/`C` 不同义、未绑定键不动作）、
分块派发（默认 `ChunkSize=1`、单文件分组仍走 `-InputPath`、多文件分组改用
`-InputListPath` 且列表落在 jobs 目录/无 BOM）、音频/视频/图片真实引擎端到端、运行中追加、
运行中拒绝其它类型、取消当前段（exit 90 / Cancelled）、取消后无 partial 残留、
取消回退（作业对象绑定失败仍能强杀、绑定成功但 Terminate 失败时回退进程树、强杀只执行一次、未注册组不谎报成功、
强杀清理只删登记的 `*.partial*` 而不碰真实产物与未登记文件）、
`ChunkSize=2` 合成一次调用并把逐文件结果映射回各段、镜像根（建批固定、单文件与合并派发同根、批次开始后追加根外文件时根扩展）、同名图合成一个 `-InputListPath`、稳定判定（整批只等一个窗口 + 多次采样抓住仍在写入的文件 + ForceUnstable 收下并单独记账）、展示口径（完成行比率/耗时、失败行关键原因、跳过单独计数、汇总行总耗时与成功/跳过/失败/待处理/共 N/总节省、输出变大写体积增加、字节按 MB 或 GB 格式化、收益不足的跳过行说人话——给体积变化与重试次数而不甩状态码原文）、已处理文件（只收终态、当前批次与历史去重、状态前缀语义、四维过滤、上限截断与列表行口径）、批次报告（report/bundle CLI 解析与 Ctrl+B、RunReport 文件齐全、摘要计数/字节/变大项/错误、CSV 转义与 settings-snapshot 实际编码器参数、配置签名不随输出/报告路径变化、引擎版本、复盘包不含媒体且脱敏无绝对路径/正斜杠/机器名/用户名段、质量列口径（AMF CQP vs CRF）与视频清单验证级别、跳过项不进收益极值与体积且单列 skipped、重生成清旧 logs/manifests 且 jobs.csv 带 BOM、未完成批次仍保留队列事件、QueueService 按批次前缀生成/导出）、线程口径（默认 -1 自动预算推导、队列显式透传、自定义值不改写）、重叠校验透传（默认关不派发、开启派发 `-OverlapVerify`，V3.29.142）与预估采样透传（默认 8/3 不派发、0 = 关、点数偏离 3 才传、越界钳到 60 / 1..5，V3.29.130）、保留策略（裁到 30 个批次 / 只删已知后缀的陈旧 jobs 文件 / 启动收敛 / `history-pruned` 留痕）、全程源文件 SHA-256 不变、
队列快照不写入源目录。
