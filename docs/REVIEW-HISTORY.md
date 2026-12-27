# 审查记录（合并版）

本文合并自原仓库根目录的 `CODE-REVIEW.md`、`REVIEW-V3.8.6.md`、`CONSISTENCY-AUDIT.md`，并补入 V3.9.0、V3.10.0 与 V3.10.1 三轮，按时间线排列。三份原文件已删除，需要逐字对照旧版时用 git 历史（例如 `git log --all -- CODE-REVIEW.md`）。正文里出现的「CODE-REVIEW」「CONSISTENCY-AUDIT」等旧名，指的就是本文对应章节。

阅读提示：原始记录中的行号、版本号、测试步骤编号都是当轮的实测快照，只用于说明当时的定位与结论，不要当现值用。当前行为以 `README.md` 和 `docs/CODE-MAP.md` 为准。

## 1. 索引

| 轮次 | 审查来源 | 主要结论 | 处理 |
|---|---|---|---|
| V3.8 | 内部复核 | 旧清单字段 StrictMode 安全读取、清单版本升到 3.8 | 已改代码 |
| V3.8.1 | 用户 Windows 实机日志 | 全跳过批次 summary 崩溃（空集合 `Measure-Object`）；字节统计不分层 | `Get-SafeSum` + 分层统计，已修 |
| V3.8.2 | 61 项断言一致性核验 | 12 项不一致，集中在 Search-Logs 与 Benchmark | Search-Logs 三处改代码，其余按代码回写文档 |
| V3.8.3 | 第三方报告 13 条 | 10 条成立：5.1 stderr 致命、Mutex 非跨会话、ETA 失真、AAC 码率单一、清单比较版本/路径 | 已修；`#Requires 7.0`、`Global\` Mutex、分档码率 |
| V3.8.4 | 第二轮只读审查 12 条 | `-qp_b` 阻断 AMF、输出变大仍 SUCCESS、CSV 无 BOM、清单缺参数哈希 | 已修；`encoderParamHash`、`audioPolicyVersion`、utf8BOM |
| V3.8.5 | 用户实机反馈 | 全角标点扩展名漏扫、`[ ]` 目录下 `2>>` 被当通配符 | `Get-VideoNameInfo` + `Invoke-LoggedNative` |
| V3.8.6 | 发布包复核 | Benchmark 与主脚本口径不一致、短片样片边界、时长容差过松 | 已修；新增 `Test-Benchmark-Profile.ps1` |
| V3.8.7 | 目标主机实机复核（Win11 + pwsh 7.6.4 + RX 6650 XT） | AMF 路径跑通、未探测源文件的跳过行几何缺失、Environment 误报 AMF | 已修；`Get-DisplayGeometry` 复用 |
| V3.9.0 | 第三方 review pack（设计级） | 6 项 P0/P1 全部已在源码实现，非缺陷；真正要修 3 项 | `-MaxShortEdge`、HEVC 跳过顺序、解码验证超时 |
| V3.10.0 | 第三方包审查 9 条（P1×2/P2×4/P3×3） + 本机实跑复核 | 9 条全部成立（P3-7/8 属结构性建议）；gamma22 前提有误 | 6 项 P1/P2 修复 + 2 个新测试；P3-7/8 顺延 |
| V3.10.1 | 上轮顺延项 | AMF 行把 QP 装在 CRF 列、Profile 三处副本无测试 | 报表四列 + `Test-Profile-Consistency.ps1`，回归 14 步 |
| 文档轮（无代码） | 第三方图片子系统方案包（基于 V3.9.0 快照） | 方案方向成立；16 处会导致实现错误或文档回退的问题 | 方案按 V3.10.1 重写；PROJECT-PLAN/CODE-MAP/README 增量更新，见 §8 |
| Phase 0（引擎实测） | 图片子系统开工前的 libvips 能力验证 | 28 项契约实测：2 条原有断言需改写，新发现 APNG 静默丢帧、HEIC 不可写、线程并发无收益 | 新增 `Test-Image-Environment.ps1` + `docs/IMAGE-FORMAT-POLICY.md`，见 §8.5 |
| Phase 1（实现自查） | `Compress-Image.ps1` 首轮实机跑批 | 3 个自引入缺陷（位深/容器格式混判、局部变量覆盖参数、门禁顺序）；批次汇总"源"口径易误读 | 提交前修复，见 §8.6 |
| V3.27.0 | 方案层复核（内部，静态审阅） | 模式仍是硬编码、编码器与 AMF QP 未下发、AMF 默认在 10-bit 上有陷阱、派发顺序与文档漂移 | 模式数据化与 QP 下发在 V3.28.0 落地；完整记录见 `docs/2026-12-06-v3.27.0-review.md` |
| V3.29.7 | 外部静态审计（v3.29.6）+ 本机编译/运行复核 | P1 派发线程可能静默死亡、P2 管道排空无上限、发布门禁写死项数等 13 条成立；stderr 全量缓存留待下一批 | 12 项已修（4 项新增自检断言、2 条新增门禁契约），`VERSION.txt` 瘦身，见文末 §V3.29.7 |
| V3.29.9 | 同一份审计（v3.29.6）剩余七项 + 本机编译/运行复核 | 界面直读内部可变对象、预检写回不在锁内、关闭时先放锁后等 worker、导入扫描不可取消等 | 七项全部落地（`ViewSnapshot` 只读入口 + 有界关闭序列），新增 7 项自检断言，见文末 §V3.29.9 |
| V3.29.10 | 本机全量回归（48 个 `Test-*.ps1`）暴露的两个既有失败 | 图片基准与上传回归都在读 V3.25.15 之前的报表落点；基准 CSV/JSON 的 `Quality` 列导出成 `System.Object[]` | 两处落点对齐 + 循环变量改名；新增 `Invoke-Pipeline.ps1` 与 GitHub Actions 工作流，见文末 §V3.29.10 |
| V3.29.11 | 用户实机反馈（一个 4K60 高码率源"直接被跳过"）+ 四项诉求 | 不是"没进批次"，而是完整编码 + 全解码校验 5 分 24 秒后产物比源还大（-12.65%），判 `SKIPPED_NOT_SMALLER` 整份丢弃；封面"保留/覆盖"无开关；日志只给状态码；队列日志落点不可设 | 新增 `-CoverPolicy` 与 `-LowGainRetries`（编码后先判体积、不达标先更激进重试）；引擎与 TUI 两层日志改成用户可读；队列 `--log-dir` / TUI F10 可设并记住，见文末 §V3.29.11 |
| V3.29.12 | 外部静态审阅（v3.29.11 新增代码及周边）+ 补丁 | 四条缺陷：重试救回来的产物同参数续跑被判 `SKIPPED_STALE_EXISTING`（x265 比 `crf`、auto 比重算指纹）、重试中取消白跑一整轮校验还记成"重试失败"、剩余空间检查用的是编码前快照、队列日志目录改设置只生效一部分；外带一条"未采用的重试参数没还原"的不变式风险 | 四项已修（清单 `crf`/`encoderParamHash` 记请求值，实际值进 `effectiveCrf`/`lowGainRetriesAdopted`），`Test-Video-MinGain` 加用例 7，队列日志目录契约不再锁变量名，见文末 §V3.29.12 |
| V3.29.13 | 外部全面审阅（方案 / PRD / 流程文档 / 三引擎 / 队列 Core+TUI / 预检 / 持久化 / CI；静态，无 pwsh/dotnet） | 3 个 P1：`-y` 不是真非交互（面板会等人）、预检不可取消且关闭后留 pwsh、`-Plan` 技术性失败被当硬阻断；6 个 P2：快照 `Load()` 异常范围过宽、预检临时文件累积、预检输出无界、文档版本与行为漂移、`as-added` 文案夸大、CI 无合并前检查 | P1 全部修（`RunHeadless` / `CancellationToken` / `Blocking` 与 `PlanUnavailable` 分离），P2 修前四项并统一"队列先落盘、预检只读"口径，CI 项只给建议（需仓库设置），见文末 §V3.29.13 |
| V3.30（方案复核） | 外部架构方案包（基于 V3.29.15）+ 本机静态复核（V3.29.20） | 方向成立；方案里有 3 条已被 3.29.16–20 修掉或过时；新发现音频集中清单没有读回退 | 按 V3.29.20 重写并落 `docs/ARCHITECTURE-V3.30.md` / `docs/ADR-V3.30.md`；文档契约 38→40，见文末 §V3.30 |
| V3.29.119 | 外部静态审计（v3.29.118）+ 本机编译/真机复核 | 三项成立：便携包漏 `Measure-Gpu-Counters.ps1`（开 GPU 观察会在编码前抛错）、显存/温度/功耗误用引擎活跃行、采样文件只到秒会互相覆盖 | 全部修复：随包清单、统计口径拆分、毫秒+会话标签+会话子目录；补便携 GPU 观察与统计口径回归，见 CHANGELOG V3.29.119 |
| V3.29.121 | 外部静态复审（v3.29.120）+ 本机 pwsh 7 / .NET 10 复核 | 三项 P2 成立：采样成绩单可能写进停止期间新建的批次、`NtResumeProcess` 失败后状态被标成已恢复、发布失败时旧产物的来源清单已被提前删除；另有一条温控×节流的组合验证缺口 | 三项全部修复（批次 ID 归属、重试预算 + 用尽终止、清单事务备份），采样归属新增 1 条自检、两个 PowerShell 回归补 6 与 8 项，见 CHANGELOG V3.29.121 |
| V3.29.130 | 外部性能评审（V3.29.128 源码静态审阅）+ 本机 pwsh 7 / .NET 10 / 真实 ffmpeg 复核 | 10 条全部成立；3 条建议修正（档位表超出 16 核且 `X265Pools` 进指纹会致存量归档判 stale；预估采样三档用现有参数即可、真缺口是队列不透传；hash-cache 与同大小同 mtime 威胁模型冲突等价 metadata），另补 5 条遗漏（N-2 既有产物验证超时误用未赋值 `$duration` 恒 120s、N-3 GPU 采样器整段休眠拖死停止哨兵等） | S1~S4 全部落地（验证线程 + 超时修复、线程预算函数、队列采样透传、GPU 采样器 5s + 分片休眠），S5 留观察，见文末 §V3.29.130 |
| V3.29.131 | 外部性能评审（V3.29.128 源码；6.1.1 单核复刻进度读取循环）+ 本机复核 | P0 成立：编码中温控/GPU 看门狗写在 `Wait(1000)` 无进度分支，`-stats_period` 默认 1 秒时依赖毫秒级时序才触发；P1 取消缺口（校验无 `-PollCancel`、预估采样带 `-Quiet` 不受检查）、默认 hash 双读成立；P1 校验线程已由 V3.29.130 落地；P2 三项留观察 | P0、P1-1、P1-3 落地（时间片读循环与 `-Quiet` 武装、校验/采样取消收口、源文件读锁省二次哈希），新增 `Test-Watchdog-Cancel-Lock.ps1` 45 项；P2 留待统计，见文末 §V3.29.131 |
| V3.29.132 | V3.29.131 复核 P2 可代码化项（用户选定范围） | P2-1 短片采样降档与历史吞吐量、P2-2 校验耗时占比统计前置、P2-3 队列/引擎 GPU 采样互斥；重叠流水线本身与真机实测仍待后续 | 三项代码化项全部落地，`Test-Estimate-Sampling` 43 项、`Test-Media-Contract` 70 项、`selftest` 核心 296 / 含引擎 319，见文末 §V3.29.132 |
| V3.29.132 复核实测 | 近期代码改动审阅（`557ac78` / `86302c5` / `eacbfd2`）+ 本机真实 ffmpeg 校验耗时统计 | 取消边界 3 处竞态/多余派发、纯 GPU 观测仍下发调参参数；AMF 校验占比 52.8% 远超 15% 阈值、x265 9.7% | 4 项修复 + 回归 45→48 项；实测写入 `docs/ENV-VERIFICATION-MATRIX.md` §3.4，重叠流水线留待按新证据立项 |
| V3.29.133 待办收尾 | 按评审推荐执行低成本项：图片峰值锚点 top-8、文档一致性修正 | 图片 anchor 只探字节最大一张可能低估大像素文件峰值；`OUTPUT-AND-REVIEW-ARTIFACTS` §2.3 仍称未实现 source 输出 | anchor 改探体积前 8 候选取最大峰值；`Test-Image-Regression` 41→44 项；文档陈旧/空行/BOM 修正，重叠流水线等后续项未动 |
| V3.29.134 | 按推荐落地“编码/校验重叠流水线”（AMF 52.8% 校验占比已过 15% 阈值） | 单待校验槽位、可选开关、AMF 快编码优先；x265/CPU、回退、`-NoDecodeVerify`、末文件仍同步；输出/清单/CSV 契约不变 | `VideoRunner` 拆出延迟完成链路 + `VideoVerify` 异步 runspace + 入口参数/收口；新增 `Test-Overlap-Verify.ps1` 20 项，模块函数 80→86；本机 AMF 双文件冒烟通过，见文末 §V3.29.134 |

## 2. 仍开放的问题（截至 V3.22.1）

尚未关闭，已进 `docs/PROJECT-PLAN.md` 路线图或列为已知限制：

1. **AMF 质量口径仍未成曲线**：V3.18.0 给了 5 个 QP 档的 VMAF/体积/码率，V3.20.0 补了课程录屏与高动态短视频两类内容，但仍是"几段样片"而不是多片源统计曲线。
2. **profile psy-rd 待确认**：live 走 x265 默认 2.0、movie 1.0、mmd 1.5，是否重排属调参决策（未动）。
3. **续跑 ETA 启动阶段偏高**：未访问的待处理文件先计入，其中包含马上会被跳过的已验证输出。
4. **HDR 判定依赖元数据**：HDR10 直通靠 VUI + frame 级 side data，被剥净或错标时无法识别，会按 SDR 处理。
5. **只支持 PowerShell 7**：5.1 明确不支持（见 V3.8.3 实测）。
6. **MP4/HEVC 非全设备兼容**：部分设备需 HEVC 扩展或不支持 Main10。
7. **Benchmark 口径**：仅代表 SDR 8-bit 4:2:0 视频通道，不代表 Main10、音频/字幕或整机吞吐。
8. **旧清单验证等级不可追溯**：V3.10 之前的输出永远是 `UNKNOWN`，要 `FULL_DECODE` 需重跑或 `-VerifyExistingDecode`。
9. **profile 仍是三处副本**：一致性由 `Test-Profile-Consistency.ps1` 保证，不是单一数据源；新增 profile 必须同步三处。
10. **HDR 只放行 HDR10 一种形态**：PQ + BT.2020 + 10-bit 4:2:0 直通；Dolby Vision（RPU 无法直通）与 HLG（未实测）仍 `SKIPPED_HDR`。
11. **硬解与 GPU 缩放默认关闭**：`-HardwareDecode d3d11va` / `-HardwareScale` 已实现，但本机背靠背实测全部慢于软解（见 `Performance-Estimates.md` §13），要等驱动或编码器改善后复测。
12. **短片体积预估仍有 20% 以上偏差**：同一段番剧的 6 秒窗口差 5 倍，120 秒素材三点中位数仍在 −19%～−29%，5 分钟以内按 0.5–1.5 倍看。
13. **x265 slow 的 ETA 偏乐观约 35%**：短窗口线程池表现好于整片，也可能不含最难场景；AMF 路径已收敛到 +11%～+12%。
14. **GPU 采样仍要手工估时长**：`Measure-Gpu-Counters.ps1` 只有 `-DurationSeconds`，编码提前结束时剩下的采样全是空行。待加 `-UntilProcessId`/`-UntilProcessName`（进程消失后再补一个尾样本收尾）。
15. **GPU 采样只看到驱动愿意报的引擎**：`Measure-Gpu-Counters.ps1` 在 AMD RX 6650 XT 上只能读到 `engtype_video`（编解码合并）+ `engtype_3d`，分不清解码与编码，判读只能看"视频引擎是否打满"；NVIDIA 才有分开的四类。
已关闭（历史记录里曾列为限制）：

- 进度读取无看门狗 → V3.8.8 用 `ReadLineAsync` + `-StallTimeoutSeconds` 解决。
- 全解码验证无超时 → V3.9.0 用 `-VerifyTimeoutSeconds` 解决。
- 隔行只按 `field_order` 判定 → V3.19.0 用 `unknown` 场序的三窗 `idet` 探测解决（`-InterlaceProbeSeconds`）。
- 源指纹非内容哈希 → V3.15.0 默认 `-ResumeFingerprint hash`（清单补 `sourceSha256`），`metadata` 模式仅保留给大库快速续跑。
- libvips 未进 PATH → V3.21.0 把 libvips 的 `bin` 目录追加到用户 PATH（原 PATH 已备份），新进程直接解析 `vips.exe`/`vipsheader.exe`，图片脚本不再必须传 `-VipsPath`。
- 批次净值在省下超过 2 GiB 时崩溃（`[math]::Max(0, <double>)` 绑到 Int32 重载，`2,928,952,063` 字节溢出）→ V3.21.1 用 `Get-VerifiedSavings` 修掉，并加契约断言。
- Hot Spot / CPU 功耗没有自动读数 → V3.22.0 让采样器直接读 HWiNFO 共享内存（`-ThermalSource auto`），CSV 追加 `ThermalHotspotC`/`ThermalEdgeC`/`CpuPowerW`/`GpuPowerW`，探针与 LHM 仍作回退。V3.22.1 按真机把读取器改对：元素长度/条数取头部值（本机 392/460）、只读打开、`℃` 单位、`GPU Temperature` 当边沿温度、值区偏移自洽推导；真机 12 秒采样拿到 Hot Spot 35–37℃ 与 CPU 封装功耗 44–65 W。免费版 12 小时窗口写进 README 的已知限制。

- GPU 引擎/显存/温度无独立采样 → V3.21.0 交付 `Measure-Gpu-Counters.ps1` + `Test-Gpu-Counters.ps1`（48 项），软解/硬解/硬解+720p 三路实测见 `Performance-Estimates.md` §16。
- 图片侧只到 Phase 1 → Phase 2（清单/五态续跑/CSV/summary）与 Phase 3（`Search-Logs -MediaType`/契约测试）已在 V3.11.0–V3.15.0 交付，13 个图片套件在 V3.20.0 复跑全绿。
- 竖屏素材被 `-MaxHeight` 压到 606×1080 → V3.9.0 新增 `-MaxShortEdge`。
- `-SkipExistingHEVC` 吞掉必需的下采样 → V3.9.0 调整判定顺序。
- ffprobe 探测无超时 → V3.10.0 用 `-ProbeTimeoutSeconds` 解决。
- 两个源文件映射到同一输出 → V3.10.0 批次级碰撞预检整批拒绝。
- 「已验证」被读成「都完整解码过」→ V3.10.0 验证等级三态 + 汇总拆分。
- 续跑显示尺寸归零、分类掉档 → V3.10.0 清单存显示几何并回填。
- Benchmark 无挂起看门狗 → V3.10.0 异步读 + `-StallTimeoutSeconds`。
- AMF 的 QP 装在 CRF 列里 → V3.10.1 报表分列 `RateControl`/`QualityTarget`/`QpI`/`QpP`。
- Profile 三处副本会悄悄漂移 → V3.10.1 `Test-Profile-Consistency.ps1`（含负向验证）。

## 3. V3.8 → V3.8.7（Code Review 原始记录）

### 审查范围与结论

本轮审查覆盖 `Compress-Video.ps1`、`Benchmark-Profile.ps1`、`Search-Logs.ps1`、`Run-NightBatch.ps1`、`Test-Environment.ps1`、`Test-Regression.ps1`、FFmpeg/FFprobe 参数拼装、分辨率/SAR/旋转、位深和色彩元数据、音轨/字幕映射、覆盖与断点恢复、日志/进度和任务退出码。

**结论：** V3.8.4 在 Windows 11 + PowerShell 7.6.4 + FFmpeg `2026-11-11` 上复核了第二轮只读代码审查，并跑完环境检查、字典回归（含新增断言）、音轨/字幕/旋转回归和基准冒烟。12 条发现中 10 条确认并修复，1 条（ETA 启动阶段保守）保留并写入已知限制，1 条（profile psy-rd）待确认；AMF 的 `-qp_b` 是确认的阻断性缺陷。Windows PowerShell 5.1 仍然不支持。V3.8.5 追加修复中文全角标点作为扩展名分隔符时的扫描漏检和输出双扩展名，详见末章。

### 本轮发现并修复的问题

#### V3.8 附加修订

- 旧版/不完整旁置清单现在所有可选字段均通过 `Get-ObjectField` 读取；避免 `Set-StrictMode -Version Latest` 下缺失属性异常把“旧版本清单”误分类成普通读取错误。缺失版本字段按旧版处理，要求显式 `-Overwrite`。
- 断点清单版本升级到 3.8；V3.7 及更旧清单不会被直接复用。
- Benchmark 样片文件名追加 GUID，避免并行运行或同毫秒重复测试互相覆盖。（**V3.8.2 校正：该修复并未落到 Benchmark-Profile.ps1，目前输出名仍为时间戳；主脚本 runId 已带 GUID。**）


| 严重度 | 问题 | 修复 |
|---|---|---|
| Critical | FFprobe 报告的 HEVC Profile 是 `Main` / `Main 10`，不是编码参数中的 `main` / `main10`；按选项值直接比较会导致每个完成的编码都被判失败 | 验证时映射为 FFprobe 的实际 Profile 名称；回归测试分别核验 Main 和 Main 10 |
| High | 1440×1080 SAR 4:3 源在 `-MaxHeight 720` 时，旧滤镜可能生成 960×720、DAR 4:3，破坏原始 16:9 显示比例 | 主压制和 Benchmark 均按显示宽高比预先计算偶数目标宽高，使用固定 `scale=w=1280:h=720,setsar=1`；新增该 SAR 限高回归测试 |
| High | 递归目录中同名文件可能覆盖；输出目录设为输入父目录可能将输出重新扫描 | 保留输入相对目录结构；规范化路径并限制输出目录边界；拒绝输出目录作为输入父目录 |
| High | 源文件扫描后消失、子目录不可写时，路径/源文件信息在 try 外读取可能中断整个批次 | 每个文件的快照、目录创建、编码和验证都在独立 try/catch/finally 中；失败仍写 CSV 行 |
| High | BT.2020 primaries 单独不等同 HDR；简单按 BT.2020 跳过会误伤 SDR，忽略未知 transfer 又可能误压 HDR | PQ/HLG、Dolby Vision、HDR mastering/content-light side data 保护性跳过；BT.2020 + 明确 SDR transfer 允许通过；未知/缺失 transfer 记为 `SKIPPED_AMBIGUOUS_BT2020` |
| High | 旧输出仅因 FFprobe 可读取就被当成成功，不能证明源文件/参数/输出结构匹配 | 旁置 JSON 清单校验源文件名、大小、修改时间、编码设置、输出 codec/Profile、分辨率、pix_fmt、时长、音轨/字幕数和输出字节数；FFmpeg 版本与绝对路径只记录不比较（V3.8.3 放宽，见末章）；不匹配不会自动覆盖 |
| High | `yuvj420p` full-range 输入可能被错误当作 limited range | 在 FFprobe 未给 `color_range` 时按 full range 处理；编码后核对 full-range 标记 |
| Medium | 搜索根目录存在根级 `_logs` 时，旧检索逻辑会缩窄到该目录，漏掉 `Live/Movies/MMD` 的嵌套日志 | V3.8.2 已实装：保留调用方根目录，递归检索所有下级 `_logs` |
| Medium | 空目录配合 `-ExitWithCode` 可能在设置全局状态后仍以进程码 0 返回 | 空批次显式 `exit 2` |
| Medium | 并行启动时同毫秒时间戳可能产生日志/报告文件名碰撞 | 批次 runId 增加短 GUID 后缀（Benchmark sidecar 未落地，见 V3.8.2） |
| Medium | AMF/FFmpeg 构建可能将 8-bit 4:2:0 输出报告为 NV12 或 planar 格式 | AMF 验证允许 `nv12` / `yuv420p` / `yuvj420p`，仍验证 Main、8-bit 4:2:0 和色彩范围；AMF 硬件路径尚待用户机器验证 |
| Medium | VFR 素材按默认帧同步可能重复/丢帧；Benchmark 估速按平均帧率推算不准确 | 主压制增加 `-fps_mode passthrough` 并按 progress 帧数计算 FPS；Benchmark 仍是平均帧率推算（见 V3.8.2） |
| Medium | 旋转/色彩元数据缺失时，StrictMode 或 finally 可能遮蔽原始异常 | 初始化报告字段并通过安全字段读取函数处理可选元数据 |
| Medium | 覆盖输出后保留旧清单可能让中断后的新输出错误匹配旧来源 | 发布新文件前删除旧清单；中断后无清单输出会被视为未跟踪文件 |
| Medium | 显式给出的回归目录可能被脚本在成功后误删 | 自定义目录必须为空；只有额外指定 `-CleanupWorkDirectory` 才在成功后清理 |

### 当前行为约定

- 默认保留源显示分辨率：不放大 720p、不自动把 4K 降为 1080p。
- `-MaxHeight 720|1080|1440|2160` 只下采样超过上限的素材；`0` 代表原分辨率。
- 8-bit SDR 4:2:0 使用 HEVC Main；10-bit SDR 4:2:0 使用 HEVC Main10。
- PQ/HLG、Dolby Vision 和明确 HDR mastering/content-light side data 保护性跳过；BT.2020 的判断遵循上面的 transfer 规则。
- 4:2:2、4:4:4、12-bit+、未知 pixel format 保护性跳过，不做隐式色度/位深转换。`field_order` 为 tt/bb/tb/bt 的隔行素材保护性跳过；`field_order` 为 unknown/缺失时按逐行处理并告警（V3.8.3）。
- AAC/MP3/AC3/E-AC3/ALAC 尝试直拷；FLAC/常见整数 PCM 转 ALAC；其他音频转 AAC。部分音频即使可封装进 MP4，也不保证所有手机都支持。
- MP4 文本字幕转 `mov_text`；位图字幕、MKV 附件、字体附件以及 ASS/SSA 的完整样式/特效不能完整保留。
- 只处理第一条非封面视频流。源文件不会被删除或覆盖。
- 断点恢复按文件进行；中断中的当前文件从头重压，不支持帧级续压。

### 尚存风险 / 不应夸大的能力

1. **Windows PowerShell 5.1 明确不支持（V3.8.3 实测定性）。** 在本机 5.1 上以 `$ErrorActionPreference='Stop'` 重定向原生命令 stderr，任意一行 stderr（如 ffprobe 的 `Invalid data found...`）都会变成终止性 `RemoteException`，且 `2>>` 目标日志为 0 字节；`>>` 还会写 UTF-16。因此核心脚本统一加 `#Requires -Version 7.0`，不再声称兼容 5.1。若必须回到 5.1，需把所有原生命令改走 `ProcessStartInfo` 捕获。
2. **RX 6650 XT AMF 仍缺硬件实测。** 当前 FFmpeg build 编译了 `hevc_amf`，但本机没有 AMD 设备/驱动可初始化（`Test-Environment` 会实际初始化并告警）。V3.8.4 已按 `ffmpeg -h encoder=hevc_amf` 和上游 `amfenc_hevc.c` 删掉不存在的 `-qp_b`；真实编码仍需在 RX 6650 XT 上验一次。
3. **源文件断点指纹不是 SHA-256。** 当前比较文件名、文件大小和最后修改时间；若文件内容变化但三者完全相同，变更可能无法识别。内容哈希可增强可靠性，但会额外读取整份大文件。
4. **HDR 检测依赖元数据。** 若 HDR transfer/primaries/side data 被全部剥除或错误标记，FFprobe 无法百分之百推断真实 HDR；未知来源需要人工核对。
5. **跨会话互斥依赖 `Global\`；受限账号会回退 `Local\`。** V3.8.3 改为机器级 Mutex，正常交互/任务计划程序可互斥；无 `SeCreateGlobalPrivilege` 时退回会话级并告警，此时不要跨会话并发写同一目标。
6. **FFmpeg stderr 在进程结束后落盘。** JSONL 进度事件会边编码边保存；突然断电/强杀进程时，尚未读取完的 stderr 诊断日志可能不完整。
7. **MP4/HEVC 不等于所有设备绝对兼容。** 部分 Windows 安装可能需要 HEVC 扩展，部分旧设备不支持 Main10 或个别复制的音频编码；应在目标设备抽样播放。
8. **批次总进度按文件数量计权；ETA 按源字节吞吐估算。** V3.8.3 改为“剩余源字节 / 实测编码吞吐 + 当前文件剩余”，不再是按文件数平均；首个文件完成前无吞吐样本，ETA 未知。V3.8.4 保留启动阶段保守估算：未访问的待跳过文件仍先计入 pending，访问后扣除，所以续跑开头 ETA 偏高、随后收敛。文件大小差异极大时仍属估算。
9. **内容类型不能靠 FFprobe 自动判断。** 实拍、电影、MMD 需要通过目录或 `-Profile` 指定。
10. **进度读取无看门狗（已知限制）。** 进度用阻塞 `ReadLine()`；FFmpeg 若卡死（典型是网络盘/坏盘），批次会一直停住，没有单文件超时或自动放弃。
11. **隔行深探测未做（已知限制）。** 仅按 `field_order` 判断；标错场序的真实素材仍可能被当逐行压出梳状条纹，需要人工 `idet` 复核。

### 当前环境完成的验证

环境：FFmpeg 7.1.5；`libx265` 可用；`hevc_amf` 不可用；无 `pwsh` / Windows PowerShell。

- 3840×2160 → 1920×1080 HEVC Main 8-bit 编码并完整解码成功。
- 1280×720 SDR 10-bit → HEVC Main10 `yuv420p10le` 编码并解码成功。
- BT.2020 primaries + BT.709 transfer + BT.2020 matrix 经 x265 VUI 输出并由 FFprobe 读取成功。
- 1440×1080 SAR 4:3 原尺寸显示规范化为 1920×1080 SAR 1:1。
- 新修复：1440×1080 SAR 4:3 限高 720 使用显式 1280×720 缩放，输出 SAR 1:1、DAR 16:9；旧滤镜实测会产生 960×720 DAR 4:3。
- full-range x264 `yuvj420p` → HEVC 后保留 `yuvj420p` / `color_range=pc`。
- FFmpeg `-progress pipe:1` 产生 `progress=end`。
- FFprobe Profile 实际显示为 `Main` / `Main 10`；V3.8 按该标签验证。
- MMD 的 x265 `psy-rd` / `psy-rdoq` 参数完成烟测并可解码。

未完成：Windows PowerShell 实际解析/运行、完整 `Test-Regression.ps1` 在 Windows 上执行、AMF 硬件编码、i5-13400F 实际 FPS 基准、目标手机/电视播放验证。

### 首次在 Windows 上必须执行

```powershell
.\Test-Environment.ps1
.\Test-Regression.ps1 -KeepWorkDirectory
```

回归通过后，再用实拍/电影/MMD 各一段短样片运行完整压制，检查 CSV、JSONL、FFmpeg stderr、音轨/字幕和目标设备播放，再启动整夜批次。


### V3.8.1 — 基于用户 Windows 实机日志的增量 Code Review

#### 用户提供的实机环境与测试证据（2026-11-28）

环境检查实际通过：PowerShell 7.6.10；FFmpeg/FFprobe `2026-11-11-git-23c4540053-full_build-www.gyan.dev`；`libx265` 与 `-progress pipe:1` 可用；`hevc_amf` 编码器存在，但本机无 AMD 设备可初始化（V3.8.4 的环境检查会明确告警）。

首次混合分辨率回归批次：发现 10 个样片，8 个编码及完整解码成功，2 个按设计保护性跳过（BT.2020 transfer 未知、HDR10）。日志还支持以下行为已在用户机器执行成功：720p/1080p 原尺寸保留；1440p/4K 限高 1080p；BT.2020 SDR 通过；SDR Main10 输出；full-range 输入输出；第二次运行识别了 8 个有匹配清单的现有产物。

#### 用户日志暴露的缺陷

**High — 全跳过批次汇总崩溃。** 第二次运行中没有任何新编码 `SUCCESS` 项，`$successfulRows` 为空。代码对空集合调用 `Measure-Object -Property ... -Sum` 后直接访问 `.Sum`，在用户的 PowerShell 7.6.10 + `Set-StrictMode -Version Latest` 环境触发“找不到属性 Sum”，导致步骤 5 完成文件级跳过检查后，批次 JSON 汇总阶段崩溃。该缺陷不会破坏已经完成的 MP4，但会让第二次运行缺少完整 summary 并中止后续回归步骤。

**V3.8.1 修复：**

- 使用带 `[AllowEmptyCollection()]` 的 `Get-SafeSum` 显式累加，空列表返回 0，不再依赖空 `Measure-Object` 的输出对象结构。
- 所有汇总路径（扫描大小、全体源、成功编码源/输出、已验证源/输出、编码耗时、逐分辨率汇总）统一走 `Get-SafeSum`。
- `SKIPPED_EXISTS` 行重新读取已验证文件字节数，并填充输出路径/大小/缩减率/压缩比。
- 汇总分别记录新编码产物 (`outputTotalBytes`) 和整个本批已验证产物 (`verifiedOutputBytes`)。因此第二次运行可以正确报告“本次新编码 0 字节，但已有 8 个输出已验证”。
- 回归脚本新增第二次运行 summary JSON 和字节统计断言。

#### 由日志观察到但不属于编码故障的现象

- 测试片段只有 1–2 秒且源码率很低；MP4 容器、音频/视频头、HEVC 参数集开销可能大于编码节省，因此 720p/1080p/1440p-SAR 的输出出现负缩减率。这不能用于推断实际电影/实拍/MMD 的压缩表现。应该用真实 1–3 分钟片段比较。
- 首轮总量显示 `0 GB` 是因为日志只按 GB 保留两位小数；V3.8.1 改为自适应 B/KB/MB/GB/TB 显示。
- 用户日志中 SAR 样片的显示几何此前打印为 1440×1080，但 SAR 4:3 对应 DAR 16:9。V3.8.1 修正 DisplayWidth 计算，并在回归中断言 1920×1080 的显示尺寸。

#### 当前回归状态

用户提供的日志已验证首批步骤和二次运行的文件级恢复逻辑，但在步骤 5 的最终汇总处中断，因此 `[6/8]` 原分辨率保留、`[7/8]` anamorphic SAR 限高、`[8/8]` 完整结束尚未由该次日志证明。V3.8.1 已为上述三个阶段保留原测试，并增加全跳过批次汇总的断言；需要在用户 Windows 环境再次执行 `Test-Regression.ps1 -KeepWorkDirectory` 验证补丁。

#### 保持不变的兼容性决策

本热修复不修改编码命令、CRF、Preset、分辨率缩放或输出流结构，因此来源清单 `kitVersion` 继续为 `3.8`，不会让已验证 V3.8 输出仅因日志统计修复而失效，也不要求重新压制。

### V3.8.2 — 代码与文档一致性校正

对 61 项可验证断言逐项比对（AST 提取参数 + 实现比对 + 行为实测），明细见 `CONSISTENCY-AUDIT.md`。

#### 已修复（Search-Logs.ps1）

- 新增 `-ResolutionClass` 过滤（SD/HD/FHD/QHD/UHD 五档）：Report 行读取 CSV 的 `ResolutionClass` 列，Event 行读取 JSONL 的 `resolutionClass` 字段；旧日志无该字段时不匹配。
- 取消「根目录存在 `_logs` 就收窄到 `<root>\_logs`」的逻辑，保留调用方根目录；实测 `root\_logs` + `root\Live\_logs` 两组批次可同时检索到。
- `-Status` 白名单更新为当前全部状态（`SKIPPED_HDR`、`SKIPPED_AMBIGUOUS_BT2020`、`SKIPPED_UNSUPPORTED_FORMAT`、`SKIPPED_AMF_10BIT`、`SKIPPED_STALE_EXISTING`、`SKIPPED_UNTRACKED_EXISTING`、`SKIPPED_LOCKED` 等），旧 `SKIPPED_HDR_OR_10BIT` 仍保留兼容。
- `-FailuresOnly` 与主脚本“失败/需处理”口径统一：FAILED、SKIPPED_INVALID_EXISTING、SKIPPED_STALE_EXISTING、SKIPPED_UNTRACKED_EXISTING；CSV 行级别同步标为 ERROR。
- 实测：根目录+嵌套两批次检索 2/2、`-ResolutionClass FHD_1080P_CLASS` 精确命中、`-Status SKIPPED_STALE_EXISTING` 可检索、`-FailuresOnly` 覆盖 stale、非法类名按预期报错。

#### 文档回写（暂不补代码）

以下声明与 `Benchmark-Profile.ps1` 现状不符，本次按现状修正文档，代码维持原样：

- 10-bit SDR 样片支持：README §2 改为“仅接受 SDR 8-bit 4:2:0”。
- 基准报告字段：README 改为实际列出的 InputFile/Profile/CRF/EncodeFPS/RealTimeFactor/体积/码率/压缩比。
- 样片输出名与 runId 的 GUID：仍未实现，相关声明已标注。
- 隔行拒绝、limited/full range 保留、`-fps_mode passthrough`、输出 Profile/pix_fmt/range 校验、测量后完整解码复核：仍未实现。
- FPS 仍为 `时长 × avg_frame_rate / 耗时`。

#### 其他文档校正

- README 日志结构示例补上 runId 的 `-{8位GUID}` 后缀。
- README 补默认输出目录：省略 `-OutputPath` 时为输入路径上一级的 `encoded`。
- `profiles.json` 的 `code_review.version` 对齐到 `3.8.2`（`kit_version` 仍为 sidecar 版本 `3.8`）。

### V3.8.3 — 第三方审查报告复核（Windows 实机）

#### 复核方法与环境

- 环境：Windows 11 + PowerShell **7.6.4**（`pwsh`）与 Windows PowerShell 5.1（仅用于验证 5.1 行为）；FFmpeg/FFprobe `2026-11-11-git-23c4540053-full_build-www.gyan.dev`（`libx265` 可用，`hevc_amf` 不可用）。
- 先跑基线 `Test-Regression.ps1`：8 成功、2 预期跳过、13.1 秒，确认测试环境可用；再逐条对照代码并做针对性实测。审查报告在 Linux pwsh 7.4.6 + FFmpeg 6.1.1 上完成，未覆盖 Windows/5.1。
- 报告称“未发现会破坏数据的 bug”，复核同意：原子发布、互斥、源变更拒绝发布、SAR/旋转、sidecar 设计没有数据破坏性缺陷。13 条问题中 10 条确认成立并修复，3 条确认为已知限制或文档问题。

#### 逐条结论

| # | 报告问题 | 复核结论 | 处理 |
|---|---|---|---|
| 1 | 清单比较 FFmpeg 版本与源绝对路径，升级/搬家后整批 `SKIPPED_STALE_EXISTING` | **成立**。原代码比较 `ffmpegVersion` 与 `source` 绝对路径；`cp -rp` 换目录后 5 个文件全部 STALE | 版本与绝对路径改为只记录不比较；源身份改文件名 + 字节数 + mtime；版本漂移每批记一次 INFO。回归 `[5b/8]` 实测 8 个 `SKIPPED_EXISTS`、0 新编码、exit 0 |
| 2 | Benchmark 没有 pools/frame-threads | **成立**。脚本里确实没有这两个词 | 新增 `-X265Pools`/`-X265FrameThreads`（默认 8/2），拼进 `-x265-params`、日志、CSV。报告说“README 明确说两者不可比”属误读：README 指与不限线程的公开跑分不可比；已补“基准默认与主脚本一致” |
| 3 | 原生命令 stderr 重定向在 5.1 有风险 | **成立且更严重**。5.1 实测 `Stop` 下任意 stderr 行变成终止性 `RemoteException`，日志 0 字节，`>>` 写 UTF-16 | 不重构重定向；所有核心脚本加 `#Requires -Version 7.0`，README 明示 5.1 不支持并给出证据 |
| 4 | 环境烟测没探测 `-fps_mode`/`-stats_period` | **成立** | 烟测命令补 `-fps_mode passthrough -stats_period 1`（及 `-x265-params pools=2:frame-threads=1`），实测通过 |
| 5 | 批次 ETA 把跳过文件算进均值、按文件数而非时长加权 | **成立**。续跑时跳过文件≈0 秒会把 ETA 压到几分钟 | 重写为“剩余源字节 / 实测编码吞吐 + 当前文件剩余”；仅成功且 encodeSeconds>0 计入吞吐；首个文件前未知。实测 3 文件场景 ETA 从 0 恢复为 166s/115s 递减 |
| 6 | Mutex 是 `Local\`，跨会话不互斥 | **成立** | 改 `Global\FFmpegBatch_<sha256>`，无权限回退 `Local\` 并告警。实测两个 pwsh 并发：一个 SUCCESS，一个 `SKIPPED_LOCKED` |
| 7 | `ReadLine()` 阻塞，无单文件超时/卡死检测 | **成立** | **本次不修**，保留为已知限制：需把进度读取改 `ReadLineAsync`+超时或加看门狗，改动面与回归成本大于收益；文档明示 |
| 8 | 直接访问 `$v.pix_fmt` 等绕过 `Get-ObjectField`，截断 MP4 报错误原因 | **成立**。StrictMode 下抛 `The property 'pix_fmt' cannot be found` | 主脚本/基准全量改为安全取属性（含 `$v.index`、字幕 index、输出 codec/profile/pix_fmt），新增局部变量承接。截断 MP4 现在报真实探测错误 |
| 9 | `bt470m`/`bt470bg` 不出现；gamma22/gamma28 不被 x265 接受 | **前半不成立，后半成立且更严重**。实测 x265 接受 `bt470m`/`bt470bg`，ffprobe 也能输出；`gamma22`/`gamma28` 报 `Invalid value for transfer` 且完全不写 VUI，ffprobe 读回 `unknown`，会触发色彩校验 FAILED（报告猜“影响很小”） | gamma22/28 移出 x265 白名单，改为丢弃标记 + WARN + 校验允许 unknown；`bt470m`/`bt470bg` 保留。ffmpeg 无法生成 gamma22 源样片（libx264 也拒绝该名称），该分支为代码审查 + 机制验证 |
| 10 | CRF/x265 参数在 3 处重复，`profiles.json` 无人读取 | **成立** | **不做结构性合并**；`profiles.json` 标注 `runtime_config: false` 与 note，README 明示它是文档清单，避免误改 JSON 期待生效 |
| 11 | Run-NightBatch 不能透传参数；空目录算失败 | **成立** | 新增 `-Preset`/`-CRF`/`-SkipExistingHEVC`；空批次改为警告不计失败。实测日志 `CRF=30 Preset=ultrafast`、两个空批次警告、exit 0 |
| 12 | AAC 回退单/立体声都 256k，7.1 只 320k | **成立** | 新增 `Get-FallbackAudioBitrate`：≤1ch 128k、2ch 192k、3–4ch 256k、5.1 320k、7.1 448k。实测输出 126k/177k |
| 13 | 隔行只看 `field_order`，unknown 静默当逐行 | **成立** | 加 `field-order-unknown` WARN，仍按逐行；tt/bb/tb/bt 仍跳过。**不做 idet 深探测**，列为已知限制 |

#### 复核中新增的覆盖与验证

- 自带回归样片全部 `-an`，音频/字幕/旋转零覆盖。新增 `Test-Audio-Subtitles-Rotation.ps1`：多音轨 mkv（AAC 2ch、AC3 5.1、FLAC、float PCM 2ch/1ch）+ SRT，以及 `-display_rotation 90` 旋转样片。断言音轨编码序列、声道数、码率区间、`mov_text`、输出 240×320 且无 rotation side data；实测通过。
- `-metadata rotate=90` 在 FFmpeg 8 不写 side data，测试改用 `-display_rotation 90 -i in -c copy`。
- 最终验证：`Test-Environment.ps1`、`Test-Regression.ps1`、`Test-Audio-Subtitles-Rotation.ps1` 全部通过；所有 `.ps1` 为 UTF-8 BOM。
- 未覆盖：AMF 硬件路径、真实 HDR 素材、VFR、Windows 5.1（已改为不支持）。

### V3.8.4 — 第二轮只读代码审查复核

审查方环境没有 pwsh 且不是 Windows，结论全部来自读代码；本轮在 Windows 11 + pwsh 7.6.4 + 同一 FFmpeg build 上逐条实测。

#### 逐条结论

| # | 发现 | 复核结论 | 处理 |
|---|---|---|---|
| 1 | `-qp_b` 不存在，AMF 路径必失败 | **成立且阻断**。`ffmpeg -h encoder=hevc_amf` 只有 `qp_i`/`qp_p`；上游 `amfenc_hevc.c` 同样没有 `qp_b`（该选项只在 `amfenc_h264.c`） | 主脚本和基准删除 `-qp_b` 与 `CRF+4`；环境检查实际初始化 AMF，区分“编译进来”和“设备可用” |
| 2 | 输出可能比源文件大，仍标 SUCCESS | **成立**。回归样片 10 个里 7 个输出更大，缩减率为负；真实低码率/动画素材同样会发生 | 保持 SUCCESS（输出有效），新增 `output-larger-than-source` WARN、CSV `LargerThanSource`、summary `largerOutputCount` |
| 3 | 无清单时提示 `-Overwrite` 会导致整批重压 | **成立**。`SKIPPED_UNTRACKED_EXISTING` 的恢复成本被高估 | 提示改为“只删除该输出后重跑”；不自动 `-AdoptUntracked`，因为无清单无法证明 CRF/参数/源未变，静默采纳会把未知输出当已验证 |
| 4 | 跳过文件的 ResolutionClass 为空 | **成立**。分类原来在 HDR/BT.2020/格式/隔行/HEVC 跳过之后 | 把 SAR/显示尺寸/分类前移到所有保护性跳过之前；回归新增断言，HDR 与 ambiguous BT.2020 行均有分类 |
| 5 | 清单没记录实际 x265 参数/滤镜/音频策略 | **成立**（部分）。标量参数已记录，但 aq-mode/psy-rd 等参数串和音频策略不在清单 | 新增 `encoderParamHash`（参数串 SHA-256）和 `audioPolicyVersion`；旧清单缺字段按“未记录”兼容，不作废既有输出 |
| 6 | CSV 无 BOM，Excel 中文乱码 | **成立**。PowerShell 7 的 `UTF8` 不带 BOM | 主报告和基准报告改 `utf8BOM`；回归断言前 3 字节为 BOM，重复追加未在中间插入 BOM |
| 7 | 中文路径的 stderr 日志可能乱码 | **机制成立，未在中文 5.1 复现**（5.1 已不支持）。PS7 原生命令输出按 `[Console]::OutputEncoding` 解码 | 两个跑 FFmpeg 的脚本设置 UTF-8 输出编码；不改变文件内容编码 |
| 8 | 续跑 ETA 把待跳过文件算进 pending | **成立但影响短暂**。未访问文件先计入，访问后立即扣除 | 保留保守行为，README/已知限制写明“启动阶段偏高、随后收敛”；不引入预扫描，避免重复路径逻辑和 stale 误判 |
| 9 | 丢弃流没有运行时提示 | **成立**。额外视频、位图字幕、data、附件只写在文档 | 新增 `streams-dropped` INFO，统计四类丢弃数；封面图单独计数 |
| 10 | Benchmark 默认 5 分钟起点、拒绝 BT.2020 SDR、样片不清理、不缩放 | **全部成立** | 短样片未显式 `-Start` 时自动改 0 秒；显式越界报错；BT.2020+SDR transfer 放行；新增 `-MaxHeight` 与主脚本同逻辑缩放；默认删样片，`-KeepSamples` 保留 |
| 11 | Search-Logs 缺 `#Requires` | **成立** | 补 `#Requires -Version 7.0` |
| 12 | live 未写 psy-rd（默认 2.0），movie=1.0，实拍反而最强 | **成立，属调参而非 bug** | 本次不改；`profiles.json` 记录待 A/B 确认，避免未经确认改变画质基线 |

#### 实测记录

- `Test-Environment.ps1`：通过；`hevc_amf` 编码器存在但设备初始化失败，正确告警而非误报可用。
- `Test-Regression.ps1`：8 成功、2 跳过；新增“跳过文件非空 ResolutionClass”“至少一个 LargerThanSource”“CSV BOM”“清单 encoderParamHash/audioPolicyVersion”断言全部通过；`[5b/8]` 仍通过。
- `Test-Audio-Subtitles-Rotation.ps1`：通过；新清单哈希不影响断点匹配。
- `Benchmark-Profile.ps1` 冒烟：8 秒 720p 样片、默认 `-Start` 自动改 0 秒、`-MaxHeight 360` 输出 640×360、三 profile CSV 均有 BOM、样片默认删除；显式 `-Start 00:10:00` 对 6 秒样片给出明确错误。
- 专项日志验证：中文名损坏源 `中文素材.mp4` 的 ffprobe 错误行完整写入日志，无替换字符；双视频轨 + 附件的 MKV 触发 `将丢弃未映射流：额外视频 1、附件 1`，随后正常 SUCCESS。
- 未覆盖：真实 AMD 设备上的 AMF 编码、真实 HDR/VFR、中文系统 stderr 的实际乱码复现（已从机制上统一 UTF-8）。

### V3.8.5 — 中文标点文件名/目录名与路径兼容修复

用户实测反馈：文件名带中文标点的视频“能正常发现”，进入处理时又提示找不到文件并失败退出。复现确认有两层根因：第一层是**扫描阶段的扩展名判定**；第二层是**目录名含 `[ ]` 时 PowerShell 原生 stderr 重定向把日志路径当通配符**。15 个带正常 `.mp4` 的中文标点名直接执行 `ffprobe` 全部退出码 0，说明不是 FFprobe/参数传递问题。

#### 根因

- Windows/.NET 只把 ASCII `.` 当扩展名分隔符。`测试，视频。mp4` 在“视频”和 `mp4` 之间只有全角句号 `。`，`[IO.Path]::GetExtension()` / `FileInfo.Extension` 返回空。
- 旧版 `Get-VideoFiles` 用 `$_.Extension.ToLowerInvariant()` 与白名单比较，于是把这类文件当“无扩展名”直接过滤；目录批次变成“没有找到支持的视频文件”，若显式传入单文件则继续处理，但 `$base` 退化为带 `.mp4` 的整名，输出名成为 `测试，视频。mp4..mp4`。
- **处理阶段“找不到文件”**：`Get-Probe` 用 `2>> $script:LogFile` 把 ffprobe stderr 重定向到输出目录。PowerShell 的 `2>>` 把目标解析成通配符路径；当输出目录名含 `[ ]`（例如 `输出 目录[四]`）时，PowerShell 直接报 `wildcard path ... did not resolve to a file` / `Unable to find the specified file`，文件在扫描后立刻 FAILED。`Invoke-FfmpegWithProgress` 的编码本身已用 `[IO.File]::WriteAllText`，不受影响；受影响的是 Get-Probe 和两处完整解码校验。
- 复现中 5 个首批名字只有 `测试，视频。mp4` 漏扫，其余（`测试【片段】！.mp4`、`测试：片段；二.mp4`、`测试（一）、二.mp4`、`测试？问号.mp4`）均成功；后续 15 个带正常 `.mp4` 的弯引号/省略号/间隔号/破折号/全角标点/`&%#+$`/反引号/方括号/空格/`~` 也全部扫描并 SUCCESS。
- 另一个本轮实测暴露的回归：`New-Item` 在 PowerShell 7 不支持 `-LiteralPath`；改为 `[IO.Directory]::CreateDirectory()`，同时避免 `-Path` 对 `[ ]` 的通配符解释。
- `-Overwrite` 的 `[IO.File]::Replace($temp, $dest, $null)` 在 PowerShell 下把 `$null` 绑成空备份路径，报 `Exception calling "Replace" ... The path is empty`；改用 `[NullString]::Value`。

#### 修复

- 新增 `Get-VideoNameInfo(Name)`：先匹配正常 ASCII 点号后缀（`.m2ts`/`.webm`/`.mp4`/`.mkv`/...），再匹配“已知后缀紧跟在任意非 ASCII 标点/符号之后”（如 `。mp4`、`．mp4`、`，mp4`、`！mp4`）。返回 `Base` 与 `Extension`；`Get-VideoFiles`、`Invoke-One` 的基名和源扩展名统一使用它。
- `测试，视频。mp4` 现在输出 `测试，视频.hevc.mp4`；无扩展名的显式单文件回退为 `原名.video.mp4`，不再出现空扩展名或双点。
- 新增 `Invoke-LoggedNative(FilePath, Arguments, LogPath)`：用 `ProcessStartInfo.ArgumentList` 启动子进程，异步读取 stdout/stderr，再用 `Add-Content -LiteralPath` 追加 stderr；替换主脚本的 ffprobe 与两处完整解码校验，以及基准脚本的探针和编码 stderr 重定向。
- 输出根目录、`_logs`、FFmpeg 日志目录、`Run-NightBatch`/`Benchmark`/`Search-Logs` 导出目录统一使用 `[IO.Directory]::CreateDirectory()`；`-Overwrite` 使用 `[NullString]::Value`。
- 新增/扩展 `Test-Filename-Punctuation.ps1`：8 个文件覆盖普通名、全角句号、全角点、中文冒号/分号/感叹号/顿号/圆括号/方头括号、ASCII 方括号、空格直接接 `mp4`、带 `[ ]` 的输入/输出目录和嵌套目录；执行一次 `-Overwrite` 二次运行；断言 8/8 SUCCESS、嵌套目录输出存在、无 `..mp4`。

#### 实测

- `Test-Filename-Punctuation.ps1`：8/8 成功；`测试，视频。mp4` 与 `测试，片段．mp4` 均进入处理，输出分别为 `测试，视频.hevc.mp4`、`测试，片段.hevc.mp4`；`测试 空格 mp4` 输出 `测试 空格.hevc.mp4`；嵌套目录输出为 `输出 目录，标点【三】[四]\子[目录] 空格，中文\嵌套 视频【测试】[一].hevc.mp4`。
- 独立目录复现：输入 `源 目录，标点【一】[二]`、输出 `输出 目录，标点【三】[四]`，含嵌套 `子[目录] 空格，中文`；修复前首个文件报 `Unable to find the specified file`，修复后 2/2 SUCCESS，`-Overwrite` 二次运行同样 2/2。
- 34 个中文标点/全角符号名字的混合目录：扫描 34、成功 34、失败 0，无 `..mp4`。
- `Test-Regression.ps1`：8 成功、2 跳过，`[5b/8]` 通过，原有断言不受影响。
- `Benchmark-Profile.ps1` 在 `%TEMP%\bench 输出[一]，中文` 冒烟通过；`Search-Logs.ps1 -ExportCsv` 导出到 `导出 目录[五]，中文\报告 结果.csv` 通过；`Run-NightBatch.ps1` 输出根 `夜间 输出[六]，中文` 下 Live 7/7 成功、两个空批次按空告警处理。
- 未覆盖：文件名含真实 ASCII 通配符 `*`/`?`（Windows 不允许）；含全角斜杠/反斜杠等极端符号已单独直探 FFprobe 通过，但未纳入自动回归。



### V3.8.6 — Benchmark/主脚本一致性复核与批处理边界收紧

本轮基于发布 ZIP 的完整脚本、README、配置与历史审查文档复核。重点检查 Benchmark 是否能代表正式批处理路径，以及短片、非标准输入格式、旋转/SAR 与回归失败现场的处理。

#### 本轮发现与处理

| 优先级 | 发现 | 风险/结论 | 处理 |
|---|---|---|---|
| P1 | Benchmark 原来没有完整复刻正式脚本的旋转矩阵 + SAR 显示几何 | 对带 90°/270° 显示矩阵或非 1:1 SAR 的片源，测速尺寸可能与正式压制不一致，导致 FPS/批次耗时估算失真 | Benchmark 按正式脚本逻辑交换旋转后宽高、旋转时反转 SAR，再计算显示宽高比和 MaxHeight 偶数尺寸；记录旋转角度和计算后输出尺寸 |
| P1 | Benchmark 对 4:2:2/4:4:4/10-bit 等输入缺少严格拒绝 | 把不受支持输入送入 Main/8-bit 4:2:0 速度测试，可能转码或失败，结果不再是同口径对比 | 仅放行 `yuv420p`/`yuvj420p`/`nv12`；拒绝 HDR mastering/content-light side data、PQ/HLG、Dolby Vision，以及 BT.2020 primaries 但无法确认 SDR transfer 的素材 |
| P1 | 短片默认从 00:05:00 截取，且请求时长可能超过起点后的剩余片长 | 测试片段可能为空/过短，进度百分比和预计耗时分母也可能错误 | 默认起点无法取得完整请求样片时回退 00:00:00；显式越界起点报错；编码时长取请求时长与起点后剩余片长的较小值，并用该实际时长计算进度/ETA |
| P1 | Benchmark FPS 主要由输出时长×平均帧率推算 | 对 VFR、截断或时间戳舍入片段，推算值与实际编码帧数可能不符 | 优先使用 FFmpeg `-progress` 最终 `frame` 计数除以实测耗时；缺失时才回退到输出时长×平均帧率；CSV 增加帧数、起点和请求/实际样片时长 |
| P2 | 旧 Benchmark run ID 仅时间戳，快速重复/并发可能碰撞 | 报告、日志或样片可能覆盖 | run ID 追加短 GUID；同一轮各 profile 共用唯一 run ID，各自文件名前缀仍区分 profile |
| P2 | Benchmark 进程读流/日志异常或中断时可能留下 FFmpeg 子进程；stderr 写入异常也可能阻止 Dispose | 长时间测速取消后仍占用 CPU/GPU 或句柄 | `finally` 检查并终止子进程，等待退出；stderr 追加失败时仍通过嵌套 `finally` Dispose 进程并停止计时器 |
| P2 | 正式脚本对输出时长采用固定至少 2 秒或 1% 的容差 | 对短片段，1–2 秒截断可能被误判为合格输出 | 改为 `min(2s, max(20ms, 源帧时长, 源时长×0.1%))；源 FPS 未知时帧容差回退 100ms`；容差至少覆盖封装舍入/一帧误差，长片上限 2 秒 |
| P2 | 文件扫描扩展名集合较窄 | 常见 MPEG/移动端/摄录机封装可能在扫描阶段直接漏掉 | 补 `.m2t/.mts/.mpegts/.mpg/.mpeg/.mpe/.m1v/.m2v/.3gp/.3g2/.vob/.ogv/.mxf/.asf/.f4v` 等后缀；扩展名命中不承诺封装或流映射一定可编码 |
| P2 | 文件名回归失败时 finally 可能删除用户需要的证据 | 失败原因与生成样片被清理，增加定位成本 | 与主回归保持一致：失败现场默认保留；显式传入测试目录时只有指定 `-CleanupWorkDirectory` 才在成功后清理；增加 MTS/MPEG/3GP 名称样例 |
| P2 | Benchmark/主脚本一致性缺乏独立回归 | 后续改滤镜/几何容易只改一侧 | 新增 `Test-Benchmark-Profile.ps1`，覆盖旋转 90° + 限高、短样片时长/帧数统计、拒绝 4:2:2；README 加入运行指令 |

#### 验证范围与结果

- 本容器有 FFmpeg/FFprobe 7.1.5 与 libx265。命令级烟测生成 1920×1080、10fps、4 秒 SDR 片源，写入 90° display-matrix，FFprobe 读回 `rotation=90`；按主脚本相同的旋转/SAR/限高计算值编码后，输出经 FFprobe 确认是 **606×1080、yuv420p、4.000 秒、40 帧**。对应基准回归断言已据此固定为 606×1080。
- 命令级烟测另生成 `yuv422p` 样片，FFprobe 确认其像素格式为 `yuv422p`；Benchmark 代码路径在该像素格式下会在启动编码前明确拒绝。
- `.mts`、`.mpeg`、`.3gp` 后缀的 MP4 探针烟测均能由 FFprobe 自动识别为 MOV/MP4 家族容器；这验证的是扫描输入名的可探测性，不代表真正的 MPEG-TS、MPEG Program Stream 或 3GP 编码流在 MP4 输出端都能无损映射。
- 静态检查确认主脚本时长容差使用已探测 FPS，并确认 Benchmark 几何公式与主脚本 90°/270° + SAR 逻辑一致；脚本和文档的版本号更新为 3.8.6。
- **未执行** `Test-Regression.ps1`、`Test-Audio-Subtitles-Rotation.ps1`、`Test-Filename-Punctuation.ps1`、`Test-Benchmark-Profile.ps1` 等 PowerShell 集成测试：当前审查容器没有 `pwsh`/Windows PowerShell。上述 FFmpeg 命令级烟测不能替代 PowerShell 运行时测试。AMD RX 6650 XT 的 `hevc_amf` 实机初始化、长时间编码、温度/功耗与速度仍需在目标 Windows 11 主机实测。

#### 保持不变的编码基线

本轮不改 `profiles.json` 中的 CRF、preset、x265 AQ/psy-rd、pools/frame-threads，不改 AMF QP 组合，不改音频复制/回退策略、输出映射和 sidecar `kitVersion=3.8`。目的为修复测试口径与边界验证，不以未经 A/B 的参数变化改变画质/速度基线。Benchmark 仍是 **SDR 8-bit 4:2:0 视频通道测速**，不能用来代表 Main10、音频/字幕流处理或 AMF GPU 的最终吞吐。

### V3.8.7 — 实机复核（Windows 11 + pwsh 7.6.4 + RX 6650 XT）

上一轮审查机没有 pwsh、也不是 Windows，结论全部来自读代码，并把“AMF 需真机验证”写进已知限制。本轮换到目标主机逐条复跑：四个 PowerShell 集成测试全部真实执行，`-Encoder amf-hevc` 在主脚本和基准脚本上都跑通，上一轮报告的 12 项结论首次在运行时核对。

#### 本轮新发现并修复的问题

| 优先级 | 发现 | 风险/结论 | 处理 |
|---|---|---|---|
| P1 | V3.8.4 只把分辨率分类前移到 HDR/BT.2020/格式/隔行/HEVC 跳过之前；仍有一批跳过在**探测源文件之前**就返回：无清单 `SKIPPED_UNTRACKED_EXISTING`、旧清单 `SKIPPED_STALE_EXISTING`、清单损坏 `SKIPPED_INVALID_EXISTING`、既有输出解码复核失败、被其它实例锁定 | 这些行的 CSV `ResolutionClass`、`Width/Height`、`DisplayWidth/Height`、`DurationSeconds`、`FPS` 全为空，`summary.resolutionBreakdown.found` 少计，`Search-Logs -ResolutionClass` 搜不到；上一轮修复只覆盖了“已探测源文件之后”的跳过 | 把旋转/SAR/显示尺寸计算抽成 `Get-DisplayGeometry`，编码路径和 `finally` 里的迟到分类共用同一实现；分类为空且源文件存在时补做一次最小探测。实测五类跳过行均带完整几何与分类 |
| P1 | `Test-Environment.ps1` 用 64×64 单帧探 AMF | AMF 在该尺寸 `encoder->Init() failed with error 5`，RX 6650 XT 正常也会被判“AMF 不可用”，与实际能力相反，属于误报（诊断比功能更误导） | 改 320×240、3 帧，并把 FFmpeg stderr 一并输出；本机由告警改为 `[OK] hevc_amf 可用` |
| P2 | `file-skip-interlaced`、`file-skip-existing-hevc` 事件的 Data 里没有 `resolutionClass` | CSV 有该列但 JSONL 事件没有，按事件检索分辨率时漏这两类 | 补 `resolutionClass`（以及 `fieldOrder`/`codec`/`pixelFormat`） |
| P2 | V3.8.6 提交在 `Compress-Video.ps1` 每一行后插入了一个空行（1246 → 2495 行） | 不影响执行，但使后续 diff 失效、代码审查成本翻倍 | 清除伪空行；非空行序列逐行比对一致（1203 行），语法解析 0 错误，随后才做本轮功能修改 |

#### 上一轮报告各项的运行时复核

| # | 上一轮结论 | 本轮实测 | 结果 |
|---|---|---|---|
| 1 | `hevc_amf` 没有 `-qp_b`，AMF 路径必失败 | `ffmpeg -h encoder=hevc_amf` 确认只有 `qp_i`/`qp_p`；主脚本 `-Encoder amf-hevc` 实跑 SUCCESS，输出 HEVC Main、`hvc1`、`yuv420p`，完整解码通过 | 已修复且实机可用 |
| 2 | 输出可能比源文件大仍标 SUCCESS | 5 秒极低码率样片（2.7 KB）重压后 5.6 KB：写 `output-larger-than-source` WARN，CSV `LargerThanSource=True`，summary `largerOutputCount=1`，状态仍 SUCCESS、退出码 0 | 行为符合预期 |
| 3 | 无清单输出的恢复提示会误导用户整批 `-Overwrite` | 删 sidecar 后：`SKIPPED_UNTRACKED_EXISTING`、退出码 1、日志提示“可只删除这一个输出文件后重跑”；按提示只删该输出后重跑 SUCCESS；`-Overwrite` 同样恢复 | 提示可执行 |
| 4 | 跳过文件 ResolutionClass 为空 | HDR、ambiguous BT.2020、已是 HEVC、无清单、旧清单、清单损坏六类行均有分类；本轮补齐后五类“未探测源”的跳过也有分类、宽高与时长 | 完整覆盖 |
| 5 | 清单没记录实际编码参数 | 清单含 `encoderParamHash`（参数串 SHA-256）与 `audioPolicyVersion`；改 kitVersion 模拟旧清单会判 stale 而非复用 | 有效 |
| 6 | CSV 无 BOM | 主报告与基准报告前 3 字节均为 BOM，重复追加不在中间插入 BOM | 有效 |
| 7 | 中文日志可能乱码 | 两个跑 FFmpeg 的脚本设置 UTF-8 输出编码、stdout/stderr 走 `ProcessStartInfo` 解码；本轮中文路径批量（含 `输出 目录，标点【三】[四]`）日志无替换字符 | 机制已闭环 |
| 8 | 续跑 ETA 启动阶段偏高 | 文件被访问时立即扣除字节；首文件阶段仍保守，属已记录限制 | 保留 |
| 9 | 丢弃流无运行时提示 | 回归与实跑可见 `streams-dropped` 统计 | 有效 |
| 10 | Benchmark 起点/BT.2020/样片清理/缩放 | 6 秒样片默认 `-Start` 自动回退 0 秒；`-MaxHeight` 与主脚本同几何；样片默认删除；BT.2020 SDR 放行 | 有效 |
| 11 | Search-Logs 缺 `#Requires` | 已补，全部脚本统一 7.0 | 有效 |
| 12 | profile psy-rd 差异属调参 | 未改；`profiles.json` 保留待确认 | 待用户确认 |

#### 实测记录

- `Test-Environment.ps1`：通过；`libx265`、`hevc_amf`（实机初始化）、`-progress pipe:1` 全部 OK。
- `Test-Regression.ps1`：`[8/8]` 通过，8 成功 / 2 保护性跳过；含 1440p/4K 限高、1440×1080 SAR 显示几何（验证 `Get-DisplayGeometry` 重构与旧内联逻辑等价）、SDR Main10、full-range、BT.2020 SDR/unknown、HDR 跳过分类、`LargerThanSource`、CSV BOM、清单哈希、续跑与“FFmpeg 版本变化 + 输入目录移动”识别。
- `Test-Audio-Subtitles-Rotation.ps1`：`[5/5]` 通过；AAC/AC3 直拷、FLAC→ALAC、float PCM→AAC（立体声≈192k、单声道≈128k）、SRT→mov_text、旋转 90° 输出 240×320。
- `Test-Benchmark-Profile.ps1`：通过；旋转 90° 限高 1080p 输出 606×1080、短样片起点回退与实际时长、帧数/FPS 统计、4:2:2 输入在编码前拒绝。
- `Test-Filename-Punctuation.ps1`：11/11 成功；含全角句号/全角点、空格直接接 `mp4`、MTS/MPEG/3GP、带 `[ ]` 的输入/输出/嵌套目录，以及 `-Overwrite` 二次发布。
- AMF 主脚本：640×360、25 fps、6 秒 SDR 样片 → SUCCESS，1.02 MB→0.86 MB（15.22%），441–455 FPS、17.6–18.2× 实时。
- AMF 基准：`-Encoder amf-hevc -Profile all` 三行全部成功，约 205–241 FPS、8.2–9.6× 实时；同一 QP 下体积几乎不降（ratio≈1.0），说明 AMF CQP 与 x265 CRF 不可按数字互换。
- 断点/恢复场景矩阵：`SKIPPED_EXISTS`（退出码 0）→ 删 sidecar（`SKIPPED_UNTRACKED_EXISTING`，退出码 1）→ 只删该输出重跑（SUCCESS）→ 改 `kitVersion=3.6`（`SKIPPED_STALE_EXISTING`）→ 写坏 JSON 清单（`SKIPPED_INVALID_EXISTING`）→ `-Overwrite`（SUCCESS，清单重建）。

#### 仍然保留的已知限制

- **AMF 质量口径未对齐**：只验证了正确性和速度，CQP 与 x265 CRF 不等价，同体积/同质量的对比仍需按内容 A/B。
- **进度读取无看门狗**：阻塞 `ReadLine()`，FFmpeg 卡死时批次会停住。
- **隔行只看 `field_order`**：未做 `idet` 深探测，标错场序的素材仍可能被当逐行处理。
- **续跑 ETA 启动阶段偏保守**：未访问文件先计入待处理字节。
- **profile psy-rd 待确认**：live 用 x265 默认 2.0，movie 1.0，mmd 1.5，是否重排属调参决策，本次未改。
- **Benchmark 口径**：仍是 SDR 8-bit 4:2:0 视频通道测速，不代表 Main10、音频/字幕流程或整机吞吐。

## 4. V3.8.6 复核补充（口径与边界）

### 总体结论

项目整体结构完整，已经具备多分辨率处理、HDR/格式保护、断点清单、逐文件报告、进度/ETA、日志检索和音频/字幕/旋转专项回归。本轮没有发现需要推翻编码架构的理由；发现的主要问题集中在 **Benchmark 与正式压制口径不一致、短样片统计边界、输出时长校验过松、回归失败现场清理**。这些问题已在 V3.8.6 修订。

本轮刻意不改变 CRF、preset、x265 AQ/psy-rd、线程池、AMF QP、音频策略或 sidecar 版本，避免在缺少主机 A/B 画质/速度数据时引入新的质量基线。

### 实际验证

**已完成（当前容器）**

- FFmpeg/FFprobe 7.1.5 + libx265 命令级烟测。
- 生成 1920×1080、10fps、4 秒 SDR 片源并写入 90° display-matrix；FFprobe 读回 rotation=90。
- 按与主脚本相同的 90° 旋转/SAR/MaxHeight 几何计算编码，输出经 FFprobe 确认为 **606×1080、yuv420p、4.000 秒、40 帧**。
- 生成 `yuv422p` 输入，FFprobe 确认其像素格式，Benchmark 实现会在编码启动前拒绝此类输入。
- 将 MP4 测试字节流分别改名为 `.mts`、`.mpeg`、`.3gp`，FFprobe 均可探测到容器；这只验证扫描后探针可识别，不代表这些扩展名对应的所有实际容器都可无损压成 MP4。
- 检查了 PowerShell 文件编码/换行及关键实现与 README 的一致性。

**尚未完成（需要 Windows 11 + PowerShell 7）**

当前审查容器没有 `pwsh` 或 Windows PowerShell，因此不能声称 PowerShell 集成回归已通过。需要在目标 Windows 主机执行：

```powershell
.\Test-Environment.ps1
.\Test-Regression.ps1
.\Test-Audio-Subtitles-Rotation.ps1
.\Test-Filename-Punctuation.ps1
.\Test-Benchmark-Profile.ps1
```

RX 6650 XT 的 AMF 设备初始化与实际编码、长时间负载、温度/功耗及吞吐仍需在目标主机验证；当前命令级烟测只验证 libx265 处理链。

### 需要保留的已知限制

1. Benchmark 仅测 SDR 8-bit 4:2:0 视频编码，不代表 Main10、音轨/字幕处理或 AMF 实际性能。
2. 源文件身份指纹基于文件名、大小和修改时间，不是完整内容 SHA-256；极少数“内容变了但大小与时间戳保持不变”的源可能无法被识别。
3. Benchmark/正式脚本进度读取仍为同步逐行读取，未加入单文件超时 watchdog；异常中断时现在会尝试终止 Benchmark 子进程，但正式主脚本的卡死检测仍是后续改进项。
4. `field_order=unknown` 仍按逐行处理并记录警告，没有对全部素材执行昂贵的 `idet` 深探测。
5. 被扩展名识别不等于该封装/内部流一定支持 MP4 输出；额外视频轨、位图字幕、data、附件等按项目既有策略会被丢弃并记日志，重要素材需先核对报告。
6. 新增扩展名只扩大扫描范围，不会改变当前 HEVC Main/Main10 与 HDR/隔行/像素格式保护策略。

### 与用户机器的建议

针对 i5-13400F + RX 6650 XT，先用目标机器在相同片段上分别跑 x265 Benchmark 和 AMF Benchmark，再跑整套 PowerShell 回归。不要直接拿本容器的 libx265 帧率外推 RX 6650 XT AMF 性能。实际夜间批次估算应按 Live/Movie/MMD、分辨率、帧率和编码器分别取样；主机确认 AMF 设备稳定后再决定是否将 AMF 作为默认路径。

## 5. V3.9.0 归档口径审查（第三方 review pack 复核）

第三方交付了一套 Personal Video Archive V1.1 方案与补丁包，其中列出 6 项 P0/P1。逐条对照本地源码的结果是：**6 项全部已实现**，报告本身也写明属"未取得源码的设计级复核"，因此不构成本仓库缺陷；补丁只新增文件、不接编码链路，未合入。

| 编号 | 报告结论 | 源码实况 | 判定 |
|---|---|---|---|
| D-01 | 8-bit 强制转 Main10 | 8-bit 4:2:0 → `main`/`yuv420p`，10-bit → `main10`/`yuv420p10le`，其余格式保护性跳过；编码后回验 Profile 与 pix_fmt | 不成立 |
| D-02 | 只保留第一条音轨 | 循环映射全部音频流并按轨指定编码；发布前校验输出音轨数等于源音轨数 | 不成立 |
| D-03 | 无条件 `-ac 2` | 全脚本无 `-ac`；AAC 回退按源声道数分档给码率 | 不成立 |
| D-04 | HDR/DV 进入普通转码 | transfer 白名单 + `side_data_list` + `dvhe/dvh1` 三重判定，命中即 `SKIPPED_HDR`；BT.2020 标签不全走 `SKIPPED_AMBIGUOUS_BT2020` | 不成立 |
| D-05 | 固定 1920×1080 缩放框 | 按显示尺寸与宽高比计算，仅当超过上限才缩，永不放大；奇数尺寸与 SAR 归一到偶数方形像素 | 不成立（但竖屏语义有坑） |
| D-06 | 仅用文件存在判断成功 | 结构逐项比对 + 全解码 + 时长容差，通过后才原子发布 | 不成立 |
| D-07 | 编码结束直接删源 | 源文件全程只读；`Remove-Item` 只作用于 temp、旧清单、失败 temp | 不成立 |

补丁本身的问题（未合入的理由）：Python 策略模块与 PowerShell 单栈并行，形成第二份规则源；HDR 判定只读 `color_transfer`，弱于现状；编码参数缺 `-x265-params`、色彩标签、`+faststart` 等；分辨率口径与 `-MaxHeight` 冲突；18 个单测只测自身模块。

本轮的 3 项实质修复：

1. **`-MaxShortEdge`**：按旋转后短边封顶，竖屏 2160×3840 → 1080×1920，横屏 3840×2160 → 1920×1080；`-MaxHeight` 语义不变，两者互斥。
2. **`-SkipExistingHEVC` 顺序**：跳过判定移到缩放计算之后，只在下采样/归一都不需要时跳过。
3. **`-VerifyTimeoutSeconds`**：全解码验证支持超时，超时杀进程树、记 `decode-verify-timeout`、不发布。

实测：竖屏短边 1080 输出 1080×1920（DAR 9:16、SAR 1:1）；4K HEVC + 限高 1080 + `-SkipExistingHEVC` 重压到 1920×1080；无缩放时仍跳过；旧清单删掉 `maxShortEdge` 字段仍判 `SKIPPED_EXISTS`；全解码挂起桩 5 秒被终止、无输出发布、无残留进程。`Test-Regression.ps1` 9 步全过，新增 `Test-Verify-Timeout.ps1`。

## 6. V3.10.0 归档完整性复核（第三方报告 9 条的核对与落地）

第三份第三方报告（针对 V3.9.0 的 ZIP 包）给出 1 项 P1×2、P2×4、P3×3，并建议下一轮只做"P1/P2 缺陷修复 + 回归测试"。报告自称"审查环境没有 PowerShell 7，未执行任何测试"——本机有 pwsh 7.6.4 与 FFmpeg `2026-11-11`，因此这一轮的定位是：先核对报告结论，再**在本机实跑**把结论和修复一起验掉。

| 编号 | 报告结论 | 源码核对 | 处理 |
|---|---|---|---|
| P1-1 | `demo.mp4` 与 `demo。mp4` 输出同名，`-Overwrite` 会互相覆盖且都记 SUCCESS | 成立。`Get-VideoNameInfo` 剥掉扩展名前的非字母数字分隔符，原代码无批次级预检 | 已修（`Get-OutputTarget` + `Assert-NoOutputCollision`） |
| P1-2 | 未记录是否做过完整解码，`verifiedFileCount` 把两类混计 | 成立。清单无 validation 字段 | 已修（验证等级五字段 + `ValidationLevel` + 汇总拆分） |
| P2-3 | `gamma22/gamma28` 声称丢弃标签，却仍无条件加 `-color_trc` | 成立（主脚本与 Benchmark 都有） | 已修；同时推翻报告的隐含前提，见下 |
| P2-4 | 续跑只读 `sourceWidth/Height` 算分类，显示尺寸为 0 | 成立。清单不存 SAR/旋转/显示尺寸 | 已修（几何五字段 + 旧清单重探测） |
| P2-5 | Benchmark 用阻塞 `ReadLine()`，无看门狗 | 成立 | 已修（异步读 + `-StallTimeoutSeconds`） |
| P2-6 | `Get-Probe` 未传 `-TimeoutSeconds` | 成立 | 已修（`-ProbeTimeoutSeconds`，默认 120） |
| P3-7 | Profile 参数在主脚本、Benchmark、profiles.json 三处 | 成立，属重复而非错误 | 未改代码，写入路线图（优先加一致性测试，不拆单文件） |
| P3-8 | AMF 行用 CRF 列承载 QP 目标 | 成立，文档已说明不可比 | 未改字段（兼容性优先），写入路线图 |
| P3-9 | 看门狗用 `Kill()` 而非 `Kill($true)` | 成立 | 已修 |

### 报告前提有误的一处：gamma22/gamma28

实测结论与报告的假设不同，值得记下来，免得下一轮又被"补一次 transfer"绕回去：

- `ffprobe` 从不输出字面 `gamma22`/`gamma28`。FFmpeg 把 transfer 值 4 命名为 `bt470m`（gamma 2.2）、5 命名为 `bt470bg`（gamma 2.8）。
- `-color_trc gamma22` 会被 libx264/libx265 静默丢弃（输出 `color_transfer=unknown`）；`-vf setparams=color_trc=gamma22` 直接报 `Undefined constant`；只有数值写法 `setparams=…:color_trc=4` 能写出 `bt470m`，libx265 也接受 `transfer=bt470m`、`colorprim=bt470bg`，端到端可以完整透传。
- 因此原来的 `gamma22/gamma28` 分支是**防御性代码**（只对仍按旧名报告的容器生效），"声称丢弃却仍传回"的矛盾真实存在但影响面比报告描述的小。修复方式是把 `-color_trc` 一并跳过，而不是反过来去掉 x265 的白名单。

### 本轮 6 项代码修复

1. **输出路径碰撞预检**：单文件命名规则收敛到 `Get-OutputTarget`，`Invoke-One` 与预检共用；扫描后、编码前用 `OrdinalIgnoreCase` 查重，冲突即写 `output-path-collision` 并终止整批，不自动改名、`-Overwrite` 也不放行。
2. **清单验证等级**：`validationVersion=1`、`structureVerified`、`fullDecodeVerified`、`fullDecodeVerifiedAt`、`decodeVerifySkipped`；CSV 加 `ValidationLevel`；summary 加 `manifestMatchedFileCount`/`fullDecodeVerifiedFileCount`/`structureOnlyFileCount`/`unverifiedFileCount`/`validationBreakdown`；`batch-finish` 与事件同步。`kitVersion` 仍 `3.8`，旧清单缺字段判 `UNKNOWN`。
3. **续跑显示几何**：清单加 `sourceSar`/`sourceRotation`/`sourceDisplayWidth`/`sourceDisplayHeight`/`sourceResolutionClass`；续跑优先读，缺字段则重新 `Get-Probe` 源文件并 `Get-DisplayGeometry` 回填，探测失败记 `resume-geometry-probe-failed` 后回落编码尺寸。分类改用显示尺寸。
4. **gamma 参数一致**：`transferTagDropped` 时不再添加 `-color_trc`（主脚本与 Benchmark 同步）。
5. **探测超时**：`-ProbeTimeoutSeconds`（默认 120，0=关闭）经 `Invoke-LoggedNative -TimeoutSeconds` 生效；超时杀进程树、记 `probe-timeout`、本文件 FAILED、批次继续；已超时的文件不再在收尾分类阶段重复探测（坏盘实测把 2 文件用例从 13 秒降到 6.7 秒）。
6. **Benchmark 看门狗与清理**：`ReadLineAsync()` + 1 秒切片 + `-StallTimeoutSeconds`（默认 600，须 ≥3×刷新周期）；超时杀进程树、记 `benchmark-stalled`、删半成品样片并抛出；`Invoke-BenchCaptured` 也支持超时，失败分支清理残留。主脚本看门狗一并改为 `Kill($true)`。

### 本机实测（Windows 11 + pwsh 7.6.4 + FFmpeg 2026-11-11）

- `Test-Regression.ps1` 12 步全过（`[全部通过] …`）。关键新断言：SAR 2:1 的 1280×720 首次编码显示 2560×720/QHD，续跑 CSV 的 `DisplayWidth/DisplayHeight`、`ResolutionClass`、`OutputWidth` 与首次逐字段一致，删掉清单几何五字段后仍算 2560/QHD；`-NoDecodeVerify` 批次清单 `fullDecodeVerified=false`/`decodeVerifySkipped=true`，summary `full=0/structure=2/unverified=2`，续跑仍为 `STRUCTURE_ONLY`；`demo.mp4` + `demo。mp4` 在带与不带 `-Overwrite` 时都被整批拒绝、输出目录 0 个 mp4、事件里两条 `output-path-collision`；gamma 2.2 素材（`bt470m`）端到端输出 `color_transfer=bt470m`。
- `Test-Probe-Timeout.ps1`：永不返回的 `ffprobe` 桩，`-ProbeTimeoutSeconds 3` 下每文件 FAILED、`probe-timeout`、无输出、无残留进程（6.7 秒）。
- `Test-Benchmark-Stall.ps1`：只打一行进度就挂起的 `ffmpeg` 桩，约 3 秒终止、`benchmark-stalled`、无 `bench-*.mp4`、无残留进程（3.5 秒）。
- 全量 `.ps1` 通过 `Parser::ParseFile` 语法检查（0 错误）、UTF-8 BOM 检查。FFmpeg `-color_trc gamma22` 与 `setparams=color_trc=gamma22` 两种写法的失败、以及 `setparams=color_trc=4` 的成功，都是本轮在真实 FFmpeg 上跑出来的，不是推断。

### 仍未做

报告 P3-7、P3-8 已在 V3.10.1 补上（见第 7 节）。仍在开放的是报告未提、但维护时该记住的一条：`validationVersion=1` 不会追溯升级旧清单，旧输出永远是 `UNKNOWN`——想要 `FULL_DECODE` 必须重跑一次或显式 `-VerifyExistingDecode`。

## 7. V3.10.1 剩余两项（P3-7 Profile 副本、P3-8 AMF 报表字段）

V3.10.0 收官时按报告建议把 P3-7/P3-8 留到下一轮。这两项都不改变编码行为，只影响"报表能不能被正确解读"和"改参数会不会漏改一处"。

**P3-8 AMF 报表字段。** 问题不在数值错，而在列名说谎：AMF 走 `-rc cqp -qp_i CRF -qp_p CRF+2`，`CRF` 列装的其实是 QP 基准，把 AMF 行和 x265 行放进同一张表排序就会得出"AMF 的 21 比 x265 的 21 更省"这类无法成立的结论。现在 CSV 与 Benchmark 报表都多四列：

| 编码器 | RateControl | QualityTarget | QpI | QpP | 兼容列 CRF |
|---|---|---|---|---|---|
| x265 | `CRF` | CRF 值 | 空 | 空 | 同 QualityTarget |
| AMF | `CQP` | QP 基准 | `Min(51,CRF)` | `Min(51,CRF+2)` | 同 QualityTarget |

`QpI`/`QpP` 不是新算的，就是拼进 `-qp_i`/`-qp_p` 的那两个数（含 51 上限截断），所以报表与实际命令不可能分叉。日志同步：AMF 下 `batch-start` 打 `QP(目标)=`、`file-start` 打 `QP=`；事件与 summary 也带上这四个值。保留 `CRF` 列是为了不让既有导出脚本一夜失效。

**P3-7 Profile 副本。** 三个 profile 的 CRF 与 x265 参数存在三处：`Compress-Video.ps1` 的 `$script:Profiles`、`Benchmark-Profile.ps1` 的 `$profiles`、`profiles.json`。改 movie 的 psy-rd 只改一处，基准测出来的就不是归档实际用的编码器，而报表上看不出任何异常。这里仍然不抽公共模块——单文件流水线能单独拷走是刻意保留的性质。替代方案是 `Test-Profile-Consistency.ps1`：用 AST 读出两处字面量哈希表（不执行脚本、不启动 FFmpeg，约 1 秒），与 `profiles.json` 比对集合、CRF、x265 参数、Description，再校验两处 `-Profile` 的 ValidateSet 与表键一致。

**实测。** `Test-Profile-Consistency.ps1` 通过（`live=CRF22，mmd=CRF20，movie=CRF21`）；把它复制到临时目录、把 `profiles.json` 里 mmd 的 `psy-rd=1.5` 改成 `1.6`，测试以 exit 1 失败并指出具体哪一项、期望值是什么——负向验证过，不是只测了顺利路径。`Test-Regression.ps1` 扩到 14 步并全过，新增第 13 步（10-bit 源 + `-Encoder amf-hevc` 触发 `SKIPPED_AMF_10BIT`，仍然写出完整 CSV 行，断言 `RateControl=CQP`、`QualityTarget=21`、`QpI=21`、`QpP=23`——在没有 AMD 显卡的机器上也确定性通过）与第 14 步（调用 Profile 一致性测试）。

**顺带做的小事。** `file-start`/`batch-start` 的 `CRF=` 文案在 AMF 下改成 `QP(目标)=`/`QP=`，避免日志正文与 CSV 含义相反；`docs/CODE-MAP.md` 把 `-CRF` 标为双语义参数。

**仍未做：** VMAF/SSIM、HDR 只读标注、AMF 质量曲线（需要固定片源做质量-码率 A/B，不是代码问题）。

## 8. 图片子系统方案复核（第三方方案包，V3.10.1 基线）

第三方交付了一个图片压缩子系统的方案包（`docs/IMAGE-COMPRESSION-PROJECT-PLAN.md` + 改写的 `PROJECT-PLAN.md`/`CODE-MAP.md`/`REVIEW-HISTORY.md`），基线与源码快照是 **V3.9.0**。本轮不复核"方案好不好"这种口味问题，只复核三类可判定的问题：**补丁会不会把仓库改坏**、**技术断言是否成立**、**契约是否与现有代码对得上**。

复核手段：`git diff --no-index` 逐文件比对；读 `Compress-Video.ps1`/`Search-Logs.ps1` 源码核实行号与参数；查 libvips 官方 GitHub Releases API 与 8.18 API 文档；下载 `libvips v8.18.8` 的 `tools/vips.c`、`libvips/iofuncs/init.c`、`threadpool.c` 核对命令行选项与环境变量。

### 8.1 补丁本身：三份文档里有两份是回退

| 文件 | 结论 |
|---|---|
| `docs/IMAGE-COMPRESSION-PROJECT-PLAN.md` | 唯一有新增价值的部分，方向成立；但技术事实有 16 处需要修（§8.2） |
| `docs/PROJECT-PLAN.md` | **回退**。基于 V3.9.0 重写，会删掉 V3.10.0/3.10.1 的验证等级、碰撞预检、探测超时、显示几何、里程碑与路线图更新 |
| `docs/CODE-MAP.md` | **回退**。行号基准回到 1435 行，§2 分区表与 §3 流水线表整体倒退，新增的图片地图混在正文里容易被读成"已存在" |
| `docs/REVIEW-HISTORY.md` | **过期副本**。559 行，缺 V3.10.0 与 V3.10.1 两节（现为 634 行），且未新增任何图片相关内容 |

处理：不整包覆盖。以当前 V3.10.1 文档为底，把图片内容**增量**并入（`PROJECT-PLAN.md` §10、`CODE-MAP.md` §10），方案文档按 V3.10.1 重写。

顺带修掉一处本来就存在的文档漂移：`PROJECT-PLAN.md` 表头写着"当前版本 V3.9.0"，而代码与 `VERSION.txt` 已是 V3.10.1。

### 8.2 技术断言：16 处，按后果排序

完整清单在方案 §0，这里只记会直接产生坏数据的几条。

| # | 断言 | 核对结果 | 后果 |
|---|---|---|---|
| 1 | "转 JPEG 未指定背景色必须拒绝"（方案写对了，但没写怎么实现） | `jpegsave` 文档："The image is automatically converted to RGB, Monochrome or CMYK before saving" —— **四通道输入会被静默丢 alpha**，不报错 | 透明素材压成黑底且无人察觉。必须在保存前显式 `flatten` |
| 2 | "通过 `--vips-concurrency` 或 `VIPS_CONCURRENCY` 控制线程" | `VIPS_CONCURRENCY` 在 v8.18.8 的 `tools/vips.c`、`iofuncs/init.c`、`threadpool.c` 里都不存在；实际是全局选项 `--vips-concurrency`（注册于 `init.c` 的 `option_entries`）与上限环境变量 `VIPS_MAX_THREADS` | 线程限制静默失效，低负载承诺变成空话 |
| 3 | "完整解码可评估 `vips avg`" | 读全图 ≠ 解码错误会让进程失败；libvips 默认把损坏数据当 warning 继续 | 截断 JPEG 被当"验证通过"。需配 `--vips-fatal`（官方语义 "abort on first error or warning"）并用截断样本验证 |
| 4 | Profile JSON 里 `"png": {"lossless": true}` | `pngsave` 无 `lossless` 参数（PNG 恒无损）；`palette=true` 还要求编译时启用 libimagequant | 实现者会去找一个不存在的开关 |
| 5 | "8.18.8 是最新稳定版，8.19.0-rc4 是预发布" | Releases API：**v8.19.0 已于 2026-11-30 11:41 UTC 转正式版**，rc4 于 11-28 | 定稿当天就过期。改为锁 8.18.8 + 升级条件，不写"最新" |
| 6 | 编码一次 `vips` 调用直接产出 `*.partial.webp` | `vips` CLI 无管道；转正 + 合成 + 缩放 + 保存需要多段，中间 `.v` 文件会落在同目录 | 临时文件无人清理、磁盘被吃满、预检漏判残留 |
| 7 | 默认"不变大才发布" | 与显式 `-TargetFormat PNG`（JPEG→PNG 必然变大）直接冲突 | 用户明确要求换格式，工具却拒绝发布 |
| 8 | 空批次退出码"实现前再定" | 视频侧早已是 `batch-empty` → exit 2，`Run-NightBatch` 视为不计失败 | 编排脚本要写两套判断 |
| 9 | `-FileTimeoutSeconds` 默认 0 | 视频侧对可能永不返回的原生进程一律给默认超时 | 一个卡住的 vips 挂死整批 |
| 10 | manifest 提到 `imagePolicyVersion`，schema 里没有 | 键缺失 | 实现者各写各的，续跑签名不可比 |
| 11 | 只写"禁止视频与图片共用输出目录" | 没规定图片自己的互斥 | 两个图片批次并发互相覆盖清单 |
| 12 | "通过契约测试保持行为一致" | 文件规划里没有这个测试 | 约定必然漂移 |
| 13 | `Search-Logs` "按字段存在性处理" | 三处硬编码：状态白名单、`-Profile` 只认 live/movie/mmd、CSV 详情串是视频专用模板 | `-Profile photo` 直接 `throw`，图片行渲染成空字段 |

其余 3 处（`vipsheader -a` 可能倒出 MB 级 blob、web/all 构建选择、"archive"档与两档方案的重叠）在方案里写成了 Phase 0 的验证项或直接决策，不再单列。

上表是**文档与源码级核对**的产物。随后的 Phase 0 实测又追加了 8 条（方案 §0 第 17–24 条），其中第 17 条（APNG 对 libvips 不可见）是纯文档核对不可能发现的，只能靠跑样本撞出来，见 §8.5。

### 8.3 本机验证状态的变化

复核当时的记录是：本机（Win11 + pwsh 7.6.4）**没有安装 libvips**，`vips`/`vipsheader` 均不在 PATH，因此方案里的 libvips 行为都是文档与源码级核对，不是实测结论。

随后经用户同意，从上游 release 下载 `vips-dev-x64-all-8.18.8.zip` 到临时目录（不入 PATH、不改环境变量）完成了 Phase 0 实测，§8.2 的 13 条断言逐条复现，其中 2 条被实测修正（`autorot` 的标签处理、`copy` 的 `keep` 语法），并新发现 APNG 缺口。本轮仍**不产出任何图片流水线代码**，只交付一个可重复执行的门禁脚本 `Test-Image-Environment.ps1` 与能力矩阵 `docs/IMAGE-FORMAT-POLICY.md`。

视频侧无任何代码改动，`Test-Environment.ps1`、`Test-Regression.ps1` 等既有回归不受影响。

### 8.4 结论

方案值得做，架构判断（两条流水线共享约定、不共享编码、不先抽公共模块）与本仓库 V3.10.1 的实际取舍一致，可以作为实施依据；但必须按 V3.10.1 重写文档、修掉 §8.2 的断言，并从 Phase 0 的实测开始，而不是直接写 `Compress-Image.ps1`。

### 8.5 Phase 0 实测结果（libvips 8.18.8，2026-11-30）

工具：`Test-Image-Environment.ps1`（本仓库新增，退出码 0/1）→ 28 项 PASS、1 项 WARN、0 项 FAIL。完整矩阵与证据命令见 `docs/IMAGE-FORMAT-POLICY.md`。

| 断言 | 文档/源码核对时的判断 | 实测结果 | 结论 |
|---|---|---|---|
| `jpegsave` 丢 alpha | 会（据官方文档） | exit=0、stderr 空、4 band → 3 band | 成立，且确实无声 |
| `keep=all` 保留 ICC/EXIF | 应保留 | 保留；`keep=none` 清除；**默认也是 all** | 成立，默认值需显式化 |
| `--vips-fatal` 使失败可见 | 会非零退出 | 退出码 `0xC0000409`（崩溃码），不留产物、不误杀尾随垃圾 | 成立，但判据必须是"≠0" |
| `autorot` 防二次旋转 | 文档称"移除标签" | **实测归一到 1，标签仍在**，1–8 全档尺寸正确 | 机制成立，断言写法要改 |
| `copy … --keep` | 方案示例这么写 | `Unknown option --keep`，直接失败 | 方案示例已修 |
| `n-pages` 可判动画 | 假定通用 | GIF/WebP/多页 TIFF 可判；**APNG 字段缺失、转存静默丢帧** | 新增"自扫 `acTL`"要求 |
| `--vips-concurrency` 控线程 | 唯一入口 | 语法正确，但 1 vs 8 线程耗时无差异；4 进程并行 2.81x | 并发模型改为进程级 |
| 构建可选格式 | 未细化 | AVIF/JXL 可写；**HEIC 写不了**（`Unsupported compression`） | 输出能力表已标注 |

**这次实测最有价值的产出不是"都通过了"，而是三条"通过得很危险"的项**：丢 alpha、APNG 丢帧、截断文件 exit=0 —— 三者都不会报错，只能靠实现里写死的前置动作（flatten / 扫 acTL / `--vips-fatal`）拦住。

**Phase 0 门禁已过。** 后续每次升级 libvips 版本或更换 Windows 构建，都必须重跑 `Test-Image-Environment.ps1` 并记录差异。

### 8.6 Phase 1 实现期自查（2026-12-01）

`Compress-Image.ps1` 写完后的第一轮实机跑批暴露了三个自己引入的缺陷，都在提交前修掉，记录在此避免重犯：

| 缺陷 | 现象 | 根因 | 修法 |
|---|---|---|---|
| 所有文件都判"类型不符" | 每个候选都 `SKIPPED_FORMAT_MISMATCH` | `$probe.Format` 同时被当成"位深"（uchar/ushort）和"容器格式"比较 | 拆成 `BandFormat` 与独立来自魔数的 `ContainerFormat`；位深只在同格式重压缩时断言不变 |
| 整批输出成 PNG | `photo.jpg` 738 KB → 1.84 MB PNG | 局部变量 `$targetFormat` 与参数 `$TargetFormat` **大小写不敏感同名**，首次赋值把参数改成了 "PNG" | 改名 `$resolvedTargetFormat`；结论写进 `CODE-MAP` §10.2 提醒 |
| 动画 GIF 报"不支持格式" | 状态不精确，用户看不出是动画被跳过 | 格式门禁顺序把支持矩阵判在页数判断之前 | 顺序改为：魔数不匹配 → 探测 → `n-pages`/`acTL` → 支持矩阵 |

另外修正一处报表口径：批次汇总的"源"原本只累加成功项，全部失败时显示 `源 0 B`，容易被读成"没读源文件"。现在明确写成"成功项源"，与压缩率口径（只算成功项）一致。

同时确认了三条设计判断在本机成立：单进程多段（autorot → flatten → thumbnail → save）比多进程串联省一次整文件读写；一次 `vipsheader -a` 的探测足以支撑全部门禁与回读校验；`-FileTimeoutSeconds` 用"8000×6000 PNG + 1 秒阈值"能真实触发 kill 且不留半成品（约 1.2 s 终止，exit=1）。

### 8.7 Phase 2/3 实现期自查（2026-12-01）

README 里写的"续跑"很容易做成"看起来跳过、实际没验证"。这轮把续跑五态逐条实机跑了一遍，抓到三个会静默出错的缺陷：

| 缺陷 | 现象 | 根因 | 修法 |
|---|---|---|---|
| 输出根互斥形同虚设 | 另一进程持有同名 `Global\` mutex 时，本实例照样处理了整批 | 抢 `Global\` 失败后降级去抢 `Local\`——两个命名空间互不影响，于是永远抢得到 | 只有"创建 Global 对象本身失败"才降级；创建成功但 `WaitOne` 拿不到 → `SKIPPED_LOCKED`。用独立进程持有 mutex 复测，整批 10 项全 `SKIPPED_LOCKED`、exit 0，释放后恢复正常 |
| `-VerifyExistingDecode` 挡不住同长度损坏 | 把产物的中段 20% 写零（字节数不变、头与尺寸都对），清单记过 `FULL_DECODE` 就直接复用，报告 SUCCESS/SKIPPED | 最初语义是"只对 `STRUCTURE_ONLY` 的复用产物补做解码"，已验证过的不再复核 | 语义改为"对本次复用的每个产物强制重做完整解码"。同一损坏样本：加开关判 `SKIPPED_INVALID_EXISTING`（exit=-1073740791），不加开关仍判 `SKIPPED_EXISTS`——两种行为都是有意的，开关是"归档体检" |
| 检索入口引用了不存在的列 | 视频行 `bitrateBasis` 恒为空 | `Search-Logs.ps1` 模板写 `RatioBasis`，视频 CSV 实际列是 `SourceBitrateBasis` | 模板改用 `SourceBitrateBasis`；并在 `Test-Media-Contract.ps1` 里把"检索所需列必须真实存在"固化成断言，防止再次漂移 |

`Test-Media-Contract.ps1` 自己也有两个实现陷阱，记下来避免后人重写：① 赋值右侧的 AST 是 `CommandExpressionAst → ArrayExpressionAst → PipelineAst → CommandExpressionAst → ArrayLiteralAst` 五层，只判 `ArrayLiteralAst` 会一条都取不到；② 在 `FindAll` 的 predicate 里引用 `$script:` 作用域的变量取不到值，必须用函数参数（局部变量）。

Phase 2 实机矩阵（12 个场景）见 `docs/CODE-MAP.md` §10.7；契约测试结果 PASS 20 / WARN 1（`SKIPPED_HDR_OR_10BIT` 是历史状态）/ FAIL 0。

### 8.8 并发（`-MaxWorkers`）实现期自查（2026-12-01）

用户的要求是"并发要做限制，防止卡死卡掉系统"，所以这轮的验收标准不是"跑得更快"，而是"**并发永远不越过上限、失败永远不丢行**"。落地过程中踩到四个问题，其中前两个是 PowerShell 层面的坑，与业务无关，但都会以"整批全灭"的形式出现：

| 问题 | 现象 | 根因 | 修法 |
|---|---|---|---|
| 参数绑定崩在启动瞬间 | `& script -MaxWorkers 4` 立刻抛 `System.ArgumentException: Argument types do not match`，堆栈指向 `PSEnumerableBinder` / `PSToObjectArrayBinder` | PowerShell 把 `List[object]`（元素是 `PSCustomObject` 或 `OrderedDictionary`）绑到 `[object[]]` 参数、或对这类 list 用 `@()` 包一层时，`MaybeDebase` 会构造类型不匹配的条件表达式而抛错。`-Work @($work)` 与 payload 里 `entries = @($jobEntries)`、`rows = @($script:Rows)` 都中招 | 一律改为 `.ToArray()`；实测改用后立即正常。判据：凡是把泛型 List 交给参数或塞进哈希表字面量，都用 `ToArray()` |
| worker 结果全部对不上号 | 8 个文件 8 行 `FAILED`，但 4 份 `worker-*.json` 里全是 SUCCESS | 用 `$row.Sequence` 做主键，但 `New-Row` 产出的行里没有 `Sequence` 字段，`$rows[[int]$null]` 全落到 0 号键 | 父进程建 `源全路径 → 序号` 映射，按 `row.Source` 回查；查不到的行记 `worker-row-unknown` 事件而不是静默丢弃 |
| 子进程找不到 vips | worker 一启动就抛"找不到 vips.exe" | `-VipsPath` 是父进程参数，子进程不继承 | 拉子进程时显式续传 `-VipsPath`；同理校验其它路径类参数都要显式传 |
| 契约脚本在 5.1 上解析 JSON 失败 | `ConvertFrom-Json` 抛 `ArgumentException`，只在 Windows PowerShell 5.1 出现 | `image-profiles.json` 有意无 BOM，`Get-Content -Raw` 在 5.1 默认按 ANSI 解码，中文 `note` 变乱码后 JSON 解析失败；7 默认 UTF-8，故只在 5.1 暴露 | 显式 `-Encoding UTF8`；这条顺便说明"两个运行时都要跑"不是形式主义 |

并发侧的验收矩阵（8 项）见 `docs/CODE-MAP.md` §10.7 末表，关键结论：

- **产物一致性**：8 张 24 MP 图，串行与 4 workers 的 8 份产物 SHA-256 逐字节相同、CSV 行序一致。并发不改变编码结果，只改变调度。
- **限流生效且可解释**：16 逻辑核、9.78 GB 空闲，`-MaxWorkers 16` 先被 CPU 上限削到 8、再被内存折算削到 6；事件里带 `requested/effective/peakBytes/freeBytes`，summary 记 `maxWorkers`/`effectiveWorkers`。
- **不丢行**：强杀一个 worker → 它那片的 4 行按 `FAILED` 记账（原因指向 `worker-image-*-w<i>.console.log`），另 4 行 SUCCESS，exit 1；不会出现"少了几行没人知道"。
- **不留孤儿**：强杀父进程 → 6 s 内 worker 全部退出（每个文件前比对 `-WorkerParentPid`）；父进程 `finally` 里还会对存活子进程 `Kill($true)`。
- **锁语义不变**：并发期间对同一输出根再起一批，第二批整批 `SKIPPED_LOCKED`、exit 0——worker 不参与抢锁，所以不会被自己的父进程误判。

契约测试同步扩到 28 项（新增 7 条并发断言），pwsh 7 与 5.1 都是 PASS 27 / WARN 1 / FAIL 0。

## 附录 A：V3.8.1 一致性核验（61 项断言）

核验日期：2026-11-28
范围：`Compress-Video.ps1`、`Benchmark-Profile.ps1`、`Search-Logs.ps1`、`Run-NightBatch.ps1`、`Test-Environment.ps1`、`Test-Regression.ps1`、`profiles.json` 与 README / CHANGELOG / CODE-REVIEW / Resolution-Guide / Performance-Estimates 的描述逐项比对。
方法：PowerShell AST 提取全部参数与默认值；grep 关键实现；对可执行行为做实测（Search-Logs 两种场景）。

### 结论

**主压制链路（Compress-Video.ps1）与文档高度一致；不一致集中在 Search-Logs 与 Benchmark-Profile 两个辅助脚本。**

共核对 61 个可验证断言：49 项一致、12 项不一致（P1 6 项、P2 5 项、P3 1 项）。P1 均为「文档/变更日志声称已实现，代码里没有或行为相反」。

### 一、已确认一致的关键项（抽样）

| 项目 | 代码事实 | 文档 |
|---|---|---|
| CRF / x265 参数 | live 22 `aq-mode=3`、movie 21 `+psy-rd=1.0`、mmd 20 `+psy-rd=1.5:psy-rdoq=1.0` | README 表格、profiles.json 完全一致 |
| 线程默认 | `pools=8:frame-threads=2` | 一致 |
| MaxHeight | 仅允许 0/720/1080/1440/2160，不放大，Lanczos + setsar=1 | 一致 |
| 保护性跳过状态 | `SKIPPED_HDR`、`SKIPPED_AMBIGUOUS_BT2020`、`SKIPPED_UNSUPPORTED_FORMAT`、`SKIPPED_AMF_10BIT`、`SKIPPED_INTERLACED`、`SKIPPED_EXISTING_HEVC`、`SKIPPED_LOCKED` 等 | README §5 一致 |
| 断点清单 | `.ffmpeg-batch.json`、`kitVersion=3.8`、比对源路径/大小/mtime/参数/FFmpeg 版本/输出结构/字节数 | README §4、profiles.json 一致 |
| 日志命名 | `batch-*.log`、`events-*.jsonl`、`report-*.csv`、`summary-*.json`、`ffmpeg-*/`，runId 带 8 位 GUID | 除示例缺 GUID 外一致 |
| CSV 列 | 与 README 列举的字段逐项对应 | 一致 |
| 退出码 | 0 / 1 / 2（空批次 `exit 2`） | 一致 |
| 其他 | Mutex、`-fps_mode passthrough`、自适应字节单位、批次 ETA、耗时/体积统计 | 一致 |

### 二、不一致清单

#### P1-1 Search-Logs 不存在 `-ResolutionClass` 参数

- 文档：README 第 295、298、322 行示例与参数列表；CHANGELOG 第 78 行「日志检索增加 `-ResolutionClass`」。
- 代码：`Search-Logs.ps1` param 块无此参数，全文无 `Resolution` 过滤逻辑。
- 实测：`-ResolutionClass FHD_1080P_CLASS` → `A parameter cannot be found that matches parameter name 'ResolutionClass'`。
- README 中两条示例命令当前必然报错。

#### P1-2 Search-Logs 仍会把根目录收窄到 `<root>\_logs`，嵌套日志漏检

- 文档：README 第 322 行「递归扫描其所有下级 `_logs`，不会漏掉任何一类」；CHANGELOG 第 28 行、CODE-REVIEW 第 27 行均称「保留调用方根目录」。
- 代码：`Search-Logs.ps1` 第 28-30 行，只要 `<root>\_logs` 存在就把 `$resolvedRoot` 指向它。
- 实测：构造 `root\_logs\report-root.csv` 与 `root\Live\_logs\report-live.csv`，`-Root root -RecordType Report` 只返回 1 条（root 级），`Live` 批次被漏掉。
- 与 CODE-REVIEW 自己描述的「旧逻辑缺陷」完全一致，说明该修复未落地。

#### P1-3 Search-Logs 的 `-Status` 白名单过期，新状态无法检索

- 代码：`Search-Logs.ps1` 第 22 行只接受 `SUCCESS / FAILED / SKIPPED_EXISTS / SKIPPED_INVALID_EXISTING / SKIPPED_HDR_OR_10BIT / SKIPPED_INTERLACED / SKIPPED_EXISTING_HEVC`。
- 现状：主脚本已不产生 `SKIPPED_HDR_OR_10BIT`；`SKIPPED_HDR`、`SKIPPED_AMBIGUOUS_BT2020`、`SKIPPED_UNSUPPORTED_FORMAT`、`SKIPPED_AMF_10BIT`、`SKIPPED_STALE_EXISTING`、`SKIPPED_UNTRACKED_EXISTING`、`SKIPPED_LOCKED` 全部被参数校验拒绝。
- 影响：README §4/§7 引导用户按需处理状态排查，但这些状态检索不了。属于代码缺陷，不是纯文档问题。

#### P1-4 Benchmark 输出名与 runId 未加 GUID

- 文档：CHANGELOG 第 18 行、CODE-REVIEW 第 15、29 行称 benchmark 样片名/runId 追加 GUID。
- 代码：`Benchmark-Profile.ps1` 第 22 行 `runId = yyyyMMdd-HHmmss-fff`；第 98-100 行输出名 `bench-<profile>-<encoder>-<timestamp>.mp4`，无 GUID。
- 主脚本第 71 行已加 8 位 GUID，说明该修复只做了一半。

#### P1-5 Benchmark 拒绝 10-bit SDR 输入

- 文档：README 第 74 行「支持 SDR 8-bit/10-bit 4:2:0，HDR 仍跳过」。
- 代码：`Benchmark-Profile.ps1` 第 85 行，`pix_fmt` 匹配 10/12/14/16 位即直接 throw「疑似 HDR/高位深」。
- 结果：SDR Main10 样片无法基准测速，与 README 描述相反。主脚本支持 10-bit，仅 Benchmark 不支持。

#### P1-6 Benchmark 缺少 V3.6 声称的多项校验

- 文档：CHANGELOG 第 37 行「Benchmark now rejects interlaced samples, preserves limited/full range, uses passthrough timestamps, validates output profile/pixel format/range, and runs a post-measurement full decode check」。
- 代码（第 102-108 行参数、153-168 行输出统计）：无 `field_order` 隔行拒绝、无 `-color_range` 传递、无 `-fps_mode passthrough`、无输出 Profile/pix_fmt/range 校验、测量后无完整解码检查。
- 单条声称里 5 个子项全部未实现。

#### P2-7 Benchmark 报告字段少于文档描述

- 文档：README 第 74 行「基准报告记录源分辨率类别、位深……」。
- 代码：CSV 行字段（第 170-177 行）无分辨率类别、无位深，仅有 InputFile/Profile/CRF/EncodeFPS/RealTimeFactor/码率/体积等。

#### P2-8 Benchmark 的 FPS 仍按平均帧率推算

- 文档：CODE-REVIEW 第 31 行、Resolution-Guide 第 79 行「FPS 优先按 FFmpeg progress 的帧数/编码耗时」。
- 代码：主脚本第 864 行符合；Benchmark 第 158 行仍是 `duration × avg_frame_rate / elapsed`，未使用 progress `frame` 计数。

#### P2-9 README 日志结构示例缺 GUID 后缀

- README 第 260-266 行示例只有 `YYYYMMDD-HHMMSS-fff`；实际 runId 追加 `-<8位GUID>`（`Compress-Video.ps1` 第 71 行），CHANGELOG 也说明加了短 GUID。

#### P2-10 README 未说明 `-OutputPath` 的默认值

- 代码：省略 `-OutputPath` 时默认输出到 `<输入父目录>\encoded`，输入为磁盘根目录则强制要求显式指定（第 52-58 行）。
- README/Resolution-Guide 只提到磁盘根目录限制，未写默认值，用户会误以为参数必填。

#### P2-11 profiles.json 的 code_review 版本滞后

- `profiles.json` `code_review.version = "3.8"`，而包版本与 CODE-REVIEW 标题已是 3.8.1；`kit_version` 保持 3.8 是 purposely 的 sidecar 版本，不在此列。

#### P3-12 Test-Environment 的提示未按 CHANGELOG 分开

- CHANGELOG 第 3.8.1 节称「将 BT.2020 SDR、未知 transfer 与 HDR 分开提示」；`Test-Environment.ps1` 第 45-46 行把 HDR 与 ambiguous BT.2020 合并成同一条 WARNING（SDR 候选另有 INFO 分支）。

### 三、修复选项

**A. 以代码为准修文档（零功能风险，约 30 分钟）**
改写 README 第 74、295、298、322 行，CHANGELOG/CODE-REVIEW 中未落地的 5 处声称改为「计划/未实现」，补默认输出目录与 runId 说明，profiles.json 版本号对齐。

**B. 以文档为准补代码（需要实现与回归，约半天）**
1. Search-Logs：增加 `-ResolutionClass` 过滤（CSV 已有 `ResolutionClass` 列）、不再收窄根目录、`-Status` 白名单改为当前状态集；
2. Benchmark：runId/输出名加 GUID、放开 10-bit SDR、补隔行拒绝/色彩范围/passthrough/输出校验/解码复核、CSV 增加分辨率类别与位深、FPS 改用 progress 帧数。

建议先做 B 的 1（Search-Logs 三处是用户天天用的检索入口，且 CSV 已有字段），再视需要补 Benchmark；文档侧同步按 A 校准无法立刻实现的部分。

### 四、处理结果（V3.8.2）

| 编号 | 处理方式 | 说明 |
|---|---|---|
| P1-1 | 已修代码 | Search-Logs 新增 `-ResolutionClass`，Report 读 CSV 列、Event 读 JSONL 字段 |
| P1-2 | 已修代码 | 不再收窄根目录，实测根级 + 嵌套两批次检索 2/2 |
| P1-3 | 已修代码 | Status 白名单更新为当前 13 个状态 + 旧状态兼容 |
| P1-4 | 文档回写 | Benchmark 仍未加 GUID，CHANGELOG/CODE-REVIEW 已标注 |
| P1-5 | 文档回写 | README §2 改为「仅接受 SDR 8-bit 4:2:0」 |
| P1-6 | 文档回写 | CHANGELOG V3.6 该句已标注 Benchmark 侧未实现 |
| P2-7 | 文档回写 | README 基准报告字段改为实际列表 |
| P2-8 | 文档回写 | 标注 Benchmark 仍用平均帧率推算 |
| P2-9 | 已修文档 | README 日志示例补 `-{8位GUID}` |
| P2-10 | 已修文档 | README §4 补默认 `encoded` 输出目录 |
| P2-11 | 已修文档 | profiles.json `code_review.version` → 3.8.2 |
| P3-12 | 已修代码 | Test-Environment 将 HDR 与 BT.2020 unknown 拆成两条提示 |

另：`-FailuresOnly` 已与主脚本失败口径统一（含 stale/untracked/invalid 既有输出），CSV 行级别同步标为 ERROR；`VERSION.txt`、`CHANGELOG`、`CODE-REVIEW`、`CONSISTENCY-AUDIT` 均已同步到 3.8.2。编码参数、输出流结构与 sidecar `kitVersion=3.8` 未变，不需要重压已验证输出。





## V3.29.7 复核（外部静态审计 v3.29.6 的落地）

**来源**：外部只读审计报告（审计侧没有 pwsh 与 dotnet，只静态读代码；本机复核补上了编译与运行）。
**范围**：V3.29.2～V3.29.6 新增内容（`lib\Fbe.Common.ps1`、后台哈希、stderr 流式、QueueStore、工作进程与终止逻辑、`Publish-Queue.ps1`、严格解码、`Invoke-AudioNative`）；4300 行的视频流水线未重读。

### 一、逐条核对结果

| 报告条目 | 复核结论 | 处理 |
|---|---|---|
| P1 派发线程异常后停止调度、无追踪日志（`QueueService.cs` 1079/1200/1435/195） | 成立。`WorkerLoopAsync` 无外层 try/catch，`Changed?.Invoke()` 无防护，`TrySaveWithRetry` 只重试 IO/未授权，`_worker ??=` 从不复位，`IsWorkerRunning` 只看非空 | 已修代码：每轮 try/catch + `worker-loop-error` 事件 + 2s 退避；`HandleWorkerLoopFault` 把 Running 标 Interrupted 并落盘；`Changed` 统一走 `NotifyChanged`；`IsWorkerRunning` 看 `IsCompleted`，`StartWorker` 可重启 |
| P2 进程退出后 `await Task.WhenAll(outTask, errTask)` 无上限（`EngineRunner.cs` 533） | 成立。pwsh 退出、ffmpeg 仍握着继承句柄时永不返回，取消循环已退出 | 已修代码：`DrainWithinAsync`（`PipeDrainSeconds`=5）+ `TerminateJobOnly`；不置 `KillAttempted`，避免成功文件被记成 cancelled |
| `Publish-Queue.ps1` 写死 135（13/188/195 行）与 `SelfTest.CoreCheckCount` 双源 | 成立（行号一致） | 已修代码：项数从 `SelfTest.cs` 正则读取，冒烟与安装后自检都按该值判 `PASS/FAIL`；新增文档契约 9.6 防回退 |
| 哈希只去掉两处全量读中的一处，`Publish-Output` 仍全读，窗口语义没写清 | 成立 | 已改注释（`Publish-Output`）＋ README 续跑指纹段落写明"哈希读源那一刻的字节"这一取舍 |
| 三个引擎 `ReadToEndAsync` 仍全量缓存 stderr；建议在 `Fbe.Common` 统一带超时运行器 | 成立（音频/视频/图片各有自己的等待与强杀辅助） | **V3.29.8 已落地**：`Invoke-CapturedNative` + `Stop-NativeProcessTree` 进公共库，`Wait-ProcessExitBounded` 两份副本合一，三个引擎改为薄包装（详见下节与 `CHANGELOG` V3.29.8） |
| `VERSION.txt` 55 KB、两段重复（V3.29.3/3.29.4、V3.28.0/3.28.1） | 成立：27 行长段，重复段逐字确认；`CHANGELOG.md` 无重复且历史完整 | 已改文档：`VERSION.txt` 收缩为版本信息 + 本版一句；历史只留 `CHANGELOG.md` |
| P3 `Initialize-HashProvider` 失败后每次都重跑 `Add-Type` | 成立 | 已修：`$script:HashProviderState` 缓存失败 |
| P3 续跑指纹已算过、后台又哈希一次（2888 行） | 成立 | 已修：`Start-SourceHashAsync` 先查 `SourceFingerprintCache`（路径+大小+ticks） |
| P3 进度保存失败后 `_progressTerminalSeen` 已前移、不再重试（1461） | 成立 | 已修：`TrySaveSnapshot` 返回 bool，只有真落盘才推进计数与节流窗口 |
| P3 `process.Start()` 抛异常时作业对象/进程泄漏（454） | 成立 | 已修：try/catch 释放两者，并把原因写进 `ErrorTail` |
| P3 安装用 `Copy-Item -Force` 覆盖运行中的程序、装完不自检 | 成立 | 已修：逐文件 `<目标>.fbe-new` + `File.Move` 覆盖，占用时明确报错；装好后对目标目录再跑一次 selftest |
| P3 `Publish-Queue` 注释称预发布目录会写 `fbe-repo.txt`，代码没写 | 成立 | 已改注释与代码一致（临时目录不写指针，`-Zip` 因此不带本机路径） |
| P3 `Resolve-DecodeDefect` 视频失败一律判产物，音频分支才校验源 | 成立 | 已修：视频失败时也解源视频流；事件新增 `sourceVideoDecodable`，`sourceAudioDecodable` 只在音频分支填 |
| 审计自查的四项"没问题"（`QueueStore.Save` 顺序、隔离加载与 .bak 回退、取消中断语义、无锁终态变更、`_progressTerminalSeen` 无竞态） | 复核同意 | 未动 |

### 二、验证

- `dotnet build` Release：0 警告 0 错误。
- `fbe-queue selftest`：139/139（新增 4 项：异常后段标中断、线程仍可继续、`Changed` 处理器异常不外泄、管道排空有上限）。
- `fbe-queue selftest --engines`：161/161。
- `Test-Docs-Consistency.ps1`：34/34（新增 9.6 发布脚本项数来源、9.7 CODE-MAP 项数对齐）。
- `Test-Engine-PathLogic.ps1` 12/12、`Test-Source-Hash-Background.ps1` 通过、`Test-Resume-Fingerprint.ps1` 全部通过。

### 三、备注

- 审计报告里的行号与 v3.29.6 逐条对得上，没有"行号漂移导致误判"的情况。
- `CODE-MAP` 里 `Test-Docs-Consistency` 的项数长期停在 27（实际 32）而无人发现，因为旧契约只对齐 README 与 QUICKSTART；这一条是本次新增 9.7 的直接原因。

### 四、V3.29.8：最后一条（统一原生进程运行器）的落地取舍

- **为什么当时标"接口契约改动"**：三个引擎的调用方都直接读 `Error` 文本——AMF 回退分类、严格解码取"第一条错误行"、图片失败原因都依赖它。把 `ReadToEndAsync` 换成"只留尾部"会改变这些判定，所以上一批没动。
- **这次怎么绕开**：stderr 改成 `CopyToAsync` 边跑边写临时文件，进程退出后**整份读回**赋给 `Error`，文本语义与以前逐字一致；收益是运行期间不占内存、不阻塞在管道上、被强杀也留得下已产生的行，并且排空有 5 秒上限。
- **强杀与等待**：`Stop-NativeProcessTree` 统一"杀树 + 10 秒收敛"，`Wait-ProcessExitBounded` 从视频/图片两份副本合成一份（事件名不变），音频保留"杀不掉就抛"的口径。`-Stage`、`-PollCancel`、`-TimeoutSeconds` 三个音频参数原样保留。
- **验证**：`Invoke-CapturedNative` 单独跑了两组用例（正常退出码/stdout/stderr 捕获；超时强杀后已写出的 stderr 仍在、临时文件无残留），再跑 `Test-Stderr-Streaming`、`Test-Regression`、`Test-Media-Contract`、`Test-Audio-Encode`、`Test-Image-Regression`、`Test-Verify-Timeout`、`Test-Probe-Timeout`、`Test-Stall-Watchdog`、`Test-Image-Timeout`、`Test-Engine-PathLogic` 与两档自检。
- **踩到的一个坑（已修）**：第一版把临时文件放在 `%TEMP%` 且没有兜底，结果在受管环境里 `selftest --engines` 从 161/161 掉到 149/161——`fbe-queue` 及其子进程写 `%TEMP%` 被拒（`fbe-queue probe` 直接报 `UnauthorizedAccessException`），三个引擎全部以 `exit=1` 起不来。教训是"日志载体"不能成为任务的单点依赖：现在临时文件打不开就退回 `ReadToEndAsync`，返回体用 `ErrorCapture=memory` 标明降级，`selftest --engines` 回到 161/161。
- **同轮自查评审又修四处（P1/P2 各一，P3 两处）**：
  - 等待循环原本 `Start-Sleep -Milliseconds 250`，进程 10 毫秒退出也要睡满；视频/图片在父提交里用的是 `WaitForExit(ms)`，统一时等于给它们加了固定延迟。实测 `cmd /c exit 0` 299 ms → 改成"事件等待一个切片"后 66 ms（父提交 40 ms）。
  - `stdout` 同样受 5 秒排空上限，取不全时返回空串且 `ExitCode` 可能为 0——ffprobe JSON、`framemd5`、`vipsheader` 都会把"没读到"当成"没有内容"。现在返回 `OutputComplete`，包装层记 `native-stdout-truncated`。
  - 临时文件改名 `.partial` 并 `Register-QueueTemp` 登记，否则引擎被强杀后 `%TEMP%` 里的 `fbe-stderr-*.tmp` 无人清理（队列只删登记过且含 `.partial` 的路径）。
  - 排空改并行（原来 stdout 5 秒 + stderr 5 秒串行），强杀日志恢复毫秒数与 `*-timeout-kill` 关键词，音频"疑似驱动/内核态阻塞"回到超时/取消路径。

## V3.29.9 复核（v3.29.6 审计剩余七项的落地）

**来源**：同一份外部静态审计报告（v3.29.6）的剩余条目；本机补上编译、两档自检与文档契约。
**范围**：`queue/src` 的界面与队列服务层；引擎脚本只动了 `Compress-Video.ps1` 的一个进度字段名。

### 一、逐条处理

| 条目 | 结论 | 处理 |
|---|---|---|
| 界面直接读 `CurrentBatch` / `Defaults` / `RunningSegment` 的可变引用 | 成立：管道线程 Add 时枚举会抛"集合已修改"，在 Terminal.Gui 的定时器回调里就是一次崩溃 | `ViewSnapshot()` 在 `_gate` 内深拷；新增 `Segment.Clone` / `Batch.DeepClone` / `QueueViewSnapshot`；TUI 与 CLI 读点全部迁到快照 |
| 预检结论在 UI 线程直接写段 | 成立：派发线程同时在读同一批段，UI 的写入是跨线程写 | `QueueService.ApplyPlan()` 加锁写回，只写 Pending 段；界面只提交"路径 → 编码器"映射 |
| 关闭时先 `mutex.Dispose()`，`service` 靠 `using` 到方法退出才 Dispose | 成立：worker 可能还在写快照时锁已经没了 | `QueueTui.ShutdownSequence`：停收管道 → 等在途请求 → 等 worker 收敛 → 收敛了才由持锁线程 `ReleaseMutex` |
| `Dispose()` 只等 5 秒 | 成立：覆盖不了 30 秒取消宽限 + 15 秒强杀收敛 | `Shutdown(timeout)` 有界等待并返回是否收敛（幂等）；未收敛则保留锁直接退出 |
| 导入扫描不可取消 | 成立：管道请求在扫大目录时，关闭要白等一次完整扫描 | `Scan` / `ScanDirectory` 接受 `CancellationToken`，稳定采样改 `WaitOne`；`Add` 透传，管道请求带 token |
| 导入读 `Attributes` 失败终止整次扫描 | 成立 | 只拒绝该 entry |
| ETA 分辨率档位用后缀匹配 | 成立：3.5 档是死代码，SD 被误命中 720p | 改完整类名精确匹配，估时标注为粗估 |
| 混合批次输出记忆"先剔除空值再 Distinct" | 成立：只有视频记过时会静默沿用视频根，违反 FR-12 | 三类都记过且一致才回填；PRD R13 与 §11-4 措辞同步 |
| 进度协议 source 失配时回退整组 | 成立 | 整行丢弃并记 `progress-source-unmatched` |
| 派发顺序注释称"并行" | 表述错误（单 Worker 严格串行） | 注释更正 |
| 温控读数接入 TUI | 本轮范围外 | 明确不做 |

### 二、验证

- `dotnet build` Release：0 错误。
- `fbe-queue selftest`：154/154（新增 7 项：视图快照 3、退出生命周期 4）。
- `fbe-queue selftest --engines`：176/176。
- `Test-Docs-Consistency.ps1`：34/34。

### 三、取舍与已知边界

- **快照不是不可变类型**：`QueueViewSnapshot` 里的 `Batch` / `Segment` 仍可变，只是不再与队列内部共享引用；界面不写它，写入一律走加锁入口。这样避开了"每次刷新深拷一份不可变对象"的额外复杂度，代价是纪律靠注释与自检守。
- **快照的字段一致性**：引擎进度由 `EngineRunner` 在锁外写到段上，快照可能取到不同时刻的字段组合，只影响显示。要彻底消除得把进度写也搬进 `_gate`，本版没做。
- **60 秒是上限不是期望**：正常关闭在毫秒级收敛；只有引擎不配合（不读取消文件）才会走到 30 秒宽限 + 15 秒强杀。超时后保留锁直接退出，句柄与引擎进程树由 OS / JobObject 回收。
- **锁的两条自检是成对的**：未收敛时另一线程抢锁必须失败、收敛后必须抢得到——只测一边的话，"永远不放锁"和"永远放锁"都会绿。
- **两处 BOM 回归**：`Compress-Video.ps1` 与 `QueueService.cs` 被编辑工具抹掉 UTF-8 BOM，已补回；文档契约的 BOM 覆盖项会红，以后用编辑工具改这两类文件要复查首字节。

## V3.29.10 复核（两个既有失败测试的根因 + 一键流水线）

**来源**：V3.29.9 发布后的全量回归（48 个 `Test-*.ps1`，46 通过 / 2 失败）；两个失败在基线提交 `1312374`（V3.29.8）上逐条复现，判定为既有问题、与 V3.29.9 的改动无关。
**范围**：`Benchmark-Image-Profile.ps1`、`Test-Upload-Fit.ps1`；新增 `Invoke-Pipeline.ps1`、`.github/workflows/pipeline.yml`、`.gitignore` 一行。队列 C# 与三个引擎的行为未变。

### 一、逐条处理

| 条目 | 结论 | 处理 |
|---|---|---|
| `Test-Image-Benchmark.ps1` 11/14：压缩率与字节数自洽、每格文件数、FFmpeg 画质有值三条红 | 根因不在断言：基准的 `Get-ReportRows` 读 `<输出根>\_logs\report-image-*.csv`，而 `Compress-Image.ps1` 自 V3.25.15（`05db1a7`）起把报表默认写到用户级日志根，基准又没传 `-LogDirectory` → 每格 0 行，`Files=0`、字节与压缩率全 0、PSNR 空，`QualityStatus` 停在初始 `OK` | 基准逐格显式传 `-LogDirectory <out>\_logs`：读得到报表，也不再往用户真实日志根堆 `run-*` |
| `Test-Upload-Fit.ps1` 29/30：端到端 / 写出 CSV 报表 | 同样是落点：脚本自 V3.25.15 起报表默认落 `%LOCALAPPDATA%\FFmpegBatchEncoder\logs\upload`，测试（V3.23.2 写的）还在 `<切片输出>\_logs` 找 `upload-*.csv` 且没传 `-LogDir` | 测试侧每次运行显式传 `-LogDir`（各自输出目录下的 `_logs`），断言口径与脚本对齐，测试也不再写用户真实日志根 |
| 基准 CSV/JSON 的 `Quality` 列是 `System.Object[]` | 矩阵循环变量 `$quality` 与 `[object[]]$Quality` 参数同名（PowerShell 变量名大小写不敏感），带类型约束的赋值把 int 包成单元素 `object[]`；`[string]` 转换与插值仍是 70/90，所以流水线参数没受影响、只有报告列坏了 | 循环变量改名 `$qualityValue` |
| "改完到发布"没有固定入口 | 手工步骤散落（构建 / 自检 / 文档契约 / 全量测试 / 发布），CI 也没有 | 新增 `Invoke-Pipeline.ps1`（六阶段、可裁剪、fail-fast）；`.github/workflows/pipeline.yml` 只调它 |

### 二、验证

- `Test-Image-Benchmark.ps1`：14/14（修前 11/14）。
- `Test-Upload-Fit.ps1`：31/31（修前 29/30）。
- 全量 48 个 `Test-*.ps1`：48 通过 / 0 失败（修前 46 / 2）。
- `Test-Docs-Consistency.ps1`：34/34。
- 队列自检未变：154 核心 / 176 含引擎（`SelfTest.cs` 未动）。

### 三、取舍与已知边界

- **改的是消费方，不是生产方**：两处都是"读报表的一方没跟上 V3.25.15 的落点变更"，所以没动 `Compress-Image.ps1` / `Compress-AudioForUpload.ps1` 的默认落点——那是显式决策，改回去等于让用户日志根重新被输出目录污染。
- **基准把日志钉在本格工作目录**：`-LogDirectory` 指向 `<out>\_logs` 后，日志随 `run-*` 一起被基准清理，不会残留；代价是基准跑的时候看不到用户日志根里的历史，而基准本来也不需要。
- **流水线的测试阶段不看退出码**：与全量回归同一口径。代价是"脚本静默不输出"会被判 `EMPTY` 失败，而不是被退出码放过。
- **CI 用自托管 runner 且不接 `pull_request`**：测试依赖本机 vips / ffmpeg / .NET SDK 10，托管 runner 装依赖成本高；而在自托管机器上跑 fork 的 PR 等于执行外部代码，所以只接 `push` 到 `main` 与手动触发。

## V3.29.11 复核（封面策略、低收益自动重试、用户可读日志、可设日志路径）

**来源**：用户实机反馈——`D:\games\Steam\steamapps\workshop\content\431960\2916845495\羽川翼_1.mp4` 在队列里"直接被跳过"，同时提出四项诉求（封面按配置保留/覆盖、日志要用户友好且成功给压缩率、可设日志保存路径、修这个跳过）。
**范围**：`Compress-Video.ps1`、`Test-Video-MinGain.ps1`、队列 C# 六个文件、文档七份。编码参数与输出结构未动。

### 一、逐条处理

| 条目 | 结论 | 处理 |
|---|---|---|
| "这个视频被直接跳过了" | 不是没进批次：队列 jobId `7a451ce68d6d41b09cd63765c6259b8e`（video-movie、`-OutputMode source`、`-AmfQpI 22 -AmfQpP 24`）完整编码 + 完整解码校验共 5 分 24 秒，产物 1,960.35 MB 比源 1,740.18 MB 还大（-12.65%，门槛 5%）→ `SKIPPED_NOT_SMALLER`，不发布、源原样。编码前预估已 WARN"预计缩减 4.62% / 门槛 5%"，但 `skipIfEstimatedGainBelowThreshold=false`，于是照旧白跑 | 新增 `-LowGainRetries`（默认 2）：编码结束后、全解码校验之前先按真实体积判一次，不达标就 AMF QP +4 / x265 CRF +3 重编到另一个保留原扩展名的临时文件，只有真的更小才替换；用尽仍不达标才跳过，原因里带 `retries=N` |
| 源有封面时没有开关 | `-Thumbnail auto` 的行为写死为"有封面就沿用"，想覆盖只能改用 `frame`（连带改指纹与清单口径） | 新增 `-CoverPolicy keep|overwrite`（默认 keep）；`overwrite` 在 `auto` 下等价把有效模式改成 `frame`；`Get-ThumbnailParamSignature` 签名不动，避免与 `Add-VideoThumbnail.ps1` 漂移 |
| 日志只给状态码 | 跳过行只有 `GAIN_BELOW_THRESHOLD: source=… output=…`，成功行没有压缩率，失败行不给原因 | 引擎成功/跳过/失败三行改写（成功给压缩率与压缩比、跳过给体积与门槛和重试轨迹、失败给原因与日志路径）；队列 TUI 把 15 种 `SKIPPED_*` 翻成人话，完成行由 `比率 {ratio}%` 改 `压缩率 {100-ratio}%` |
| 日志保存路径不可设 | 引擎早有 `-LogDirectory`，队列只有每次命令带 `--log-dir`，没有记住的地方 | 队列 `LogDirectory` 设置写进状态快照：CLI 不给 `--log-dir` 时读记住的值，TUI F10 第 9 项可改 |

### 二、验证

- **用户点名的那个文件实跑（新逻辑，输出到临时目录，不碰 Steam 目录）**：首轮 1,960.35 MB（-12.65%）→ 自动重试 1/2（AMF QP 22/24 → 26/28）→ 841.28 MB（收益 51.66%）→ 替换当前产物 → 完整解码校验通过 → 发布。日志行：`成功：羽川翼_1.hevc.mp4 | 压缩率 51.66%（1,740.18 MB → 841.28 MB，压缩比 2.068:1）| …`；封面 `来源=抽帧（源无封面）| 封面策略=keep`。源文件 mtime 仍是 2023-10-07、字节未变；输出目录无 `.retry*` / `.partial*` 残留（只有一条重试的 ffmpeg stderr 日志留在日志目录）。
- `Test-Video-MinGain.ps1`：32/32（新增低收益重试用例；"门槛丢弃"用例显式 `-LowGainRetries 0` 保住旧断言）。
- `dotnet build` Release：0 警告 0 错误；`fbe-queue selftest`：155/155（新增 1 项"收益不足的跳过行说人话"）；`--engines` 177 项按流水线口径校验。
- `Test-Docs-Consistency.ps1`：34/34。
- 全量 48 个 `Test-*.ps1`：47 个直接通过；`Test-Source-Hash-Background.ps1` 在流水线里失败，原因是环境而非代码——它在 `%TEMP%`（C:）造 4 GB 稀疏源，而当时 C: 只剩 3.86 GB，引擎的"输出盘空间不足"预检直接判 `FAILED`（新日志格式把这条原因打得很清楚）。指定 `-WorkDirectory` 到 D: 重跑即通过：`编码前哈希后台化回归通过`。

### 三、取舍与已知边界

- **默认开启重试意味着"注定丢弃的文件"最多多编 2 次**：对这种 4K60 高码率源就是多花约 5 分钟换一次"真的能压小"的机会。要旧行为显式 `-LowGainRetries 0`。
- **重试临时文件必须保留原扩展名**：第一次实现写成 `xxx.partial.mp4.retry1`，ffmpeg 认不出输出格式（退出码 -22）。现在是 `<无扩展名>.retryN<原扩展名>`。
- **重试只调 QP / CRF，不换编码器、不降分辨率**：越界（QP 到 40/42、CRF 到 40）就放弃并照常按门槛判定，不做"为了达标把画质压烂"的事。
- **日志友好化只改引擎日志/控制台与 TUI 展示**：CSV 报表列与事件名、`GAIN_BELOW_THRESHOLD: source=` 前缀都没动，机器可读口径保持不变。
- **"保留原有封面"是"沿用源封面"而不是"原样 `-c copy` 完全不规范化"**：超限的源封面仍会规范化到 mjpeg 硬上限内，这是既有 `Export-SourceCover` 行为，未改。
- **该机 `fbe-queue.exe` 写 `%LOCALAPPDATA%` 与 `%TEMP%` 被拒（pwsh 正常）**的现象本轮未查明，与本次跳过无因果关系；用户交互环境下真实运行日志是写进 `%LOCALAPPDATA%` 的。

## V3.29.12 复核（低收益重试的续跑缺陷、重试期取消、队列日志目录一致性）

**来源**：外部静态审阅——审阅方沙箱里没有 pwsh 也没有 dotnet，只做静态阅读（V3.29.11 新增的低增益重试、封面策略、日志目录及其周边），没跑 selftest 与任何 `Test-*.ps1`；随后按审阅结论出补丁（`Compress-Video.ps1`、`Test-Video-MinGain.ps1`、`EngineRunner.cs`、`QueueTui.cs`），落地在本机验证。
**范围**：四个文件 + 本机新增的一处契约测试调整（`Test-Media-Contract.ps1`）。编码参数、输出结构、清单 `kitVersion`、退出码未动。

### 一、逐条处理

| 条目 | 结论 | 处理 |
|---|---|---|
| 1. 重试过的输出在下一次运行被当成过期文件 | 成立，且比审阅描述的更容易触发：重试就地抬高 `$CRF`/`$AmfQpI`/`$AmfQpP`，清单跟着写抬高后的值；续跑比的是请求值。x265（显式或 auto 回退）在 `crf` 上对不上；`-Encoder auto` 走 AMF 时重算的 `encoderParamHash` 对不上；只有显式 `-Encoder amf-hevc` 侥幸正常 | 编码前捕获 `$requestedCrf`/`$requestedAmfQpI`/`$requestedAmfQpP`，清单 `crf` 与 `encoderParamHash` 记请求值；实际生效值进新字段 `effectiveCrf`/`lowGainRetriesAdopted`（可选，`kitVersion` 不动） |
| 2. 重试中取消白费一轮校验 | 成立：取消只在循环开头检查，重试中被取消会先记一条 `low-gain-retry-failed`（误导），再跑完整解码校验，才在发布前丢弃 | 循环结束立刻按 `queue-cancelled`（`phase="post-retry"`）丢弃临时文件返回；重试失败分支先还原参数再判取消 |
| 3. 剩余空间检查用的是过期数值 | 成立：`$outputDriveFreeBytes` 是编码前快照，第一份产物已占用 `$currentBytes` | 每次重试前对目标盘根现量 `DriveInfo.AvailableFreeSpace`；读不到就跳过检查，回到"只按体积判" |
| 4. 日志目录设置只生效一部分 | 成立：F10 改目录后，"打开日志目录"与 `preflight -Plan` 仍用启动时捕获的 `logDir`；`EngineRunner` 在一次派发里两次读 `_logDir`，中途改目录会让 `queue-<id>.log` 与引擎日志分家 | `BuildArguments` 加可选参数 `logDir`，派发时取一次传下去；TUI 打开日志目录先找 job 目录实际所在（当前目录 → 旧目录 → 当前 `jobs` 根）；预检改用 `service.LogDirectory` |
| 5. 被改动的变量依赖一个未言明的不变式 | 成立（潜在）：重试失败/没增益时 `$AmfQpI`/`$CRF` 已与 `$temp` 里的产物不对应，只因这些路径最终都走 `SKIPPED_NOT_SMALLER` 才没出事 | 引入 `$artifactQpI`/`$artifactQpP`/`$artifactCrf`（永远等于"当前 `$temp` 这份产物实际用的参数"），未采用时立即还原 |

### 二、验证（本机 Windows + pwsh 7.6.4 + FFmpeg 2026-11-11 + dotnet SDK 10.0.404）

- 补丁在 `git pull` 后的 `ea88063`（V3.29.11）上 `git apply --check` 干净通过，四个文件 73 增 16 删。
- `dotnet build` Release：0 警告 0 错误（`BuildArguments` 的 `string? logDir = null` 调用方不传即沿用旧行为，自检全部照旧）。
- `fbe-queue selftest`：155/155；`--engines`：177 项按流水线口径校验。
- `Test-Video-MinGain.ps1`：37/37，用真 FFmpeg。用例 7 现场：`rich.mp4`（6.13 MB）+ 门槛 31%，首轮 CRF 16 → 28.73% 不达标 → 重试 1/2（CRF 19）→ 40.84% 被采用 → 清单 `crf=16`、`effectiveCrf=19`、`lowGainRetriesAdopted=1` → 同参数续跑 `SKIPPED_EXISTS`。补丁作者在 V3.29.11 代码上跑同一用例，失败于"清单 crf 记请求值 16（实际 19）"。
- `Test-Media-Contract.ps1`：64 PASS / 1 WARN / 0 FAIL（WARN 是既有的"白名单无陈旧条目"）。它原先按字面锁 `Path.Combine(_logDir, "jobs", jobId)`，补丁把变量换成局部 `jobLogDir` 后即报"未接线"——判定改成锁"落 `<logDir>\jobs\<jobId>`"+"调用方把这次派发的目录传进 `BuildArguments`"，比只锁变量名更贴近要保的不变式。
- `Test-Docs-Consistency.ps1`：34/34。
- 全量 48 个 `Test-*.ps1`：48/48 通过（`Invoke-Pipeline.ps1 -Stages Tests -KeepGoing`，491 秒，summary 在 `.pipeline-logs\v32912`）。

### 三、取舍与已知边界

- **不追溯旧清单**：V3.29.11 已写出、CRF/QP 被抬高的清单不会被自动修正，这类文件续跑仍判 `SKIPPED_STALE_EXISTING`，要 `-Overwrite` 重压或手工把清单 `crf` 改回请求值。追溯改写清单等于在没有重编的情况下改参数记录，风险大于收益。
- **movie 档继续默认 `-LowGainRetries 2`**：审阅建议"movie 下改为可选、batch/bulk 默认开"，但默认值改动会影响已有批次的耗时预期，本轮不动。
- **预估驱动的首次 QP 不做**：审阅指出可以用现成的采样预估决定第一个 QP 步长，省掉一次白编。这属于策略改动而非缺陷修复，等实际使用中仍常出现"白编一遍再丢弃"再补。
- **`Test-Media-Contract` 的改动是"锁不变式"不是"放松"**：从锁变量名改成同时锁落点形状与调用方传参，变量名以后再改不会假失败，但"引擎日志进 `<logDir>\jobs\<jobId>`"仍然会被抓到。
- **`Test-Docs-Consistency.ps1` 的一条断言补了续行**：`queue/README` 适用基线那条 `Assert-That` 原本写成三行独立语句，label/detail 没绑进参数，失败时打印空标签（本轮排查因此多绕一次）。收尾提交单独修，判定与项数（34）不变，失败信息现在给得出"README 基线=… VERSION=…"。



## V3.29.13 复核（无人值守执行、预检取消与降级、快照读取分类）

**来源**：外部全面审阅——覆盖项目方案、PRD、流程文档、视频/音频/图片引擎、C# Queue Core/TUI、预检、队列持久化、进程管理、测试与 CI；审阅方环境没有 pwsh 和 dotnet，只做源码静态审查与调用链分析，没有声称构建或测试通过。基线 V3.29.11（本仓库受理时已到 V3.29.12）。
**范围**：队列侧（`PreflightService`、`QueueStore`、`QueueTui`、`Program`、`SelfTest`）+ 文档口径。引擎脚本、输出结构、清单格式未动。

### 一、P1 逐条

| # | 审阅结论 | 复核 | 处理 |
|---|---|---|---|
| 1 | `-y` 不是真正的非交互模式 | 成立。`-y` 只在预检干净时省掉卡上那一次 Enter（`QueueTui` 的 `autoYes`），输出方式没定 / 混合输入 / 预检有阻塞时仍弹面板，等一个永远不来的按键 | 新增 `Program.RunHeadless`：抢实例锁 → 校验输出方式与输出根 → 入队（混合按确认处理）→ 预检 → `ApplyPlan` → `Start` → 轮询终态 → 汇总。退出码 0/1/2/130；已有实例直接失败（不把任务交给没人汇报的 TUI） |
| 2 | 预检不可取消，关闭 TUI 后进程仍在 | 成立。取消只在预检"开跑前"没有入口；`ShutdownSequence` 只停管道与 worker，预检任务不在其中，`-Plan` 默认每卷 900 秒 | `Run` / `RunPlanForVolume` / `RunProcess` 收 `CancellationToken`，取消即 `Kill(entireProcessTree)` + 有界等待；TUI 预检期间 `Esc` = 取消；关窗口先取消预检并有界等 10 秒再走 `ShutdownSequence` |
| 3 | `-Plan` 技术性失败被当硬阻断 | 成立。`RunPlanForVolume` 把"没拿到结果 / 退出码非 0 且 files 为空 / 构不出命令"全塞进 `Blocking`，与 PRD R10"预检失败不阻断开始"直接冲突 | 报告拆 `Blocking`（启动阻断）与 `PlanUnavailable`（计划不可用）：`Ok` 只看 `Blocking`，`PlanComplete` 看结论完整性；卡片与 `--json` 都分开展示，`Enter` 照常开跑并提示统计/估时不可信 |

### 二、P2 逐条

| # | 审阅结论 | 处理 |
|---|---|---|
| 1 | `QueueStore.Load()` 异常范围过宽 | 已修：JSON/结构异常 → 隔离 `.corrupt-*` 并退 `.bak`；`UnauthorizedAccess` / `IO` 原样抛出，由 `Program` 的既有 catch 报错退出 2。不再"读不出来就当空队列"（旧行为下一次 `Save` 会覆盖真实队列） |
| 2 | 预检临时文件累积 | 已修：成功即删 `preflight-*` 目录；失败保留（含 `pwsh-console.log`）；`jobs/` 下整体只留最近 20 份且不超过 7 天（常量，未做成参数） |
| 3 | 预检 stdout/stderr 内存累积 | 已修：内存只留末尾 8 KB 摘要，完整输出追加落盘（8 MB 上限，超出写"已截断"） |
| 4 | 文档与实际版本、行为不一致 | 已修：`PROJECT-PLAN` 版本指针、"`PreflightService` 尚未实现"、`DESIGN-UX` / `GUIDED-FLOW` 的"设计稿/待实现"、`CLI-AND-TUI` 里"混合输入整批拒绝"（V3.28.9 已是确认卡）、缺失的 `-y` 说明；`PRD` R10 与流程图统一成"入队之后、开跑之前，预检只读" |
| 5 | `as-added` 标签容易误解 | 已修：界面文案改成"按类型首次出现顺序（同类同卷可合并）"。调度本来就只按类型首次出现定组序，组内 `PickGroup` 还会挑同类型同卷的段合并 |
| 6 | CI 缺少合并前检查 | **未做**，只留建议：现有流水线是自托管 Windows runner，刻意不接 `pull_request`（不让 fork 的 PR 在自有机器上跑）。要加合并前检查得配一个 GitHub 托管 job（`dotnet build` + 不依赖媒体的纯逻辑自检）加分支保护，属仓库设置，本轮不动 |

### 三、方案设计层面的口径

审阅指出流程文档写"预检 → 建批 → 存队列"，而实现是"建批（落盘）→ 预检 → 开跑"，并建议保留实现方向、统一产品语义。采纳：**队列先落盘、预检只读**；"取消预检"= 段留在 Pending 不启动引擎，而不是"什么都没创建"。PRD R10 与 `GUIDED-FLOW` 已按此改写，并标注这是 V3.29.13 的口径修正。

### 四、验证（本机 pwsh 7.6.4 / dotnet SDK 10.0.404 / FFmpeg 2026-11-11 / libvips）

- `dotnet build` Release：0 警告 0 错误。
- `fbe-queue selftest`：157/157（新增"计划不可用不阻断开始"、"取消预检抛取消异常且不留临时目录"）；`--engines` 179/179。
- 无人值守冒烟（真 FFmpeg，`--state-dir` / `--log-dir` 指到临时目录）：6 秒 720p 4:2:0 源 + `-y --here` → 入队 1 → 预检 → 编码成功（`clip.hevc.mp4`）→ 退出码 0；去掉 `--here` 重跑 → 明确报错"还没选输出方式…" → 退出码 2，全程无面板。
- `Test-Docs-Consistency` 34/34；`Test-Video-MinGain` 37/37；全量 48 个 `Test-*.ps1` 全绿。

### 五、取舍

- **没有把 `-y` 拆成"只入队"和"执行到完成"两个开关**：审阅建议明确区分。现在 `-y` = 执行到完成；"只入队"用 `add`（它本来就不启动）。再加一个 `--no-wait` 会让退出码语义变复杂，先不做。
- **模式未设置时无人值守按引擎默认（live）走**，只打印"未设置（引擎按 live 默认）"，不报错——审阅没把"模式"列进需要人决策的清单，引擎本身也有默认档。
- **预检失败不重试**：`-Plan` 失败多是环境问题（引擎/脚本/权限），重试只会把等待时间翻倍，降级继续更符合"不阻断"。

## V3.29.14 复核（重复补丁的核对 + 两条缺失回归 + 队列体验）

**来源**：另一份针对 v3.29.11 的外部静态审阅与补丁（`ffmpeg-batch-encoder-v3.29.12.patch`，11 个文件）。本机复核时仓库已在 V3.29.13。

### 一、补丁核对

| 条目 | 结论 |
|---|---|
| 补丁能否应用 | 在 `ea88063`（V3.29.11）上 `git apply --check` 干净通过 |
| 是否还需要合入 | 不需要：V3.29.12 已用另一套等效实现修完四条（取消收口、续跑键、现量剩余空间、`service.LogDirectory`），补丁与 `8f8e8f3` 差 81 行，硬合会回退 |
| 补丁独有的资产 | 队列日志目录切换的 `SelfTest` 断言——仓库此前没有，已移植（核心 157 → 161） |

### 二、补的回归

- `SelfTest`：改日志目录后新派发走新目录、显式传入优先；源文件旁模式 `-ManifestDirectory` 落在 `<日志目录>\manifests`；拖入路径按当前模式过滤；空闲行"最近完成"的内容。核心 157 → 161，含引擎 179 → 183。
- `Test-Video-MinGain.ps1`：用例 8"重试途中取消"——在 `low-gain-retry` 事件出现时置取消标志，断言 `queue-cancelled/phase=post-retry`、退出码 90、`result.json=cancelled`、无 `low-gain-retry-failed`/`file-skipped-low-gain`、无 `*.retry*`/`*.partial*`、零发布。37 → 47 项。

### 三、队列体验（V3.29.14）

- TUI 订阅 `Paste`：Everything/资源管理器拖入或粘贴的路径整段入队，按当前模式过滤，目录照收，重复去重；解析不出路径的文本仍交给输入框。
- 每个段结束往消息区追加一行"状态 · 耗时 · 压缩率 · 本批总节省"；空闲时"当前"行显示最近完成任务，不再只写"无运行任务"。
- `Compress-Video.ps1` 新增 `-ManifestDirectory`；队列在源文件旁模式传 `<日志目录>\manifests`，清单按产物绝对路径哈希命名，续跑仍能识别，素材目录只留产物。

### 四、验证（本机 pwsh 7.6.4 / dotnet 10.0.404 / FFmpeg 2026-11-11）

- `dotnet build` 0 警告 0 错误；`fbe-queue selftest` 161/161，`--engines` 183/183。
- `Test-Video-MinGain` 47/47（真 FFmpeg）；`Test-Docs-Consistency` 34/34；`Test-Video-Source-Output`、`Test-Media-Contract`、`Test-Resume-Fingerprint`、`Test-Manifest-Migration` 全部退出码 0。
- 手工复现"重试中取消"：5.1 秒收口，无解码校验、无 `file-skipped-low-gain`。
- `-ManifestDirectory` 端到端：产物旁无 JSON，清单进集中目录，同参数二跑 `SKIPPED_EXISTS`；`fbe-queue <路径> -y --here` 走队列同样落位。

### 五、边界

- 集中清单不在 `Repair-ResumeManifest.ps1` 的扫描范围（它只认产物旁的 sidecar）。
- 终端若不发 bracketed paste（老 conhost），拖入仍表现为"粘贴进输入行 + 回车"，行为与以前一致。

## V3.29.15 一致性核对（V3.29.14 的两处"写了没做到"）

**来源**：V3.29.14 交付后按"代码 ↔ 文档"复核，先跑契约再逐条对文档描述。

### 一、怎么发现的

- `Test-Docs-Consistency` 34/34、`dotnet build` 0/0 都绿，但 `fbe-queue selftest` 出现 1 项 FAIL（`取消回退 :: 强杀清理只删登记的 partial`）。
- 往下查发现失败不是产品缺陷：工作目录日志写"已请求删除但仍在（句柄未释放）"，但独立 .NET 进程里 `File.Delete` 不抛错、文件仍在，P/Invoke `DeleteFileW` 同样返回 TRUE——当前执行环境的文件系统把删除虚拟化了。同一断言在 `79f7af7`（V3.29.13）上同样失败（156/157），不是 V3.29.14 引入。

### 二、修的两个真问题

| 问题 | 现象 | 修法 |
|---|---|---|
| `-y` 的模式在前写法 | 文档写 `fbe-queue [模式] <路径...> -y`，实际解析落 `add`：打印"已新建"、退出 0、零派发；`fbe-queue video <路径> -y --here` 实测零产物 | 模式分支带 `-y` 且有路径时并入路径优先那一支（`Command=tui` + `InitialPaths`），由 `tui` 分支转 `RunHeadless` |
| 清单目录不看媒体类型 | 源文件旁模式下音频/图片批次也收到 `-ManifestDirectory`，脚本没声明该参数，job 以 `A parameter cannot be found` 起不来（exit=1、零产物） | 追加条件限定 `batch.MediaKind == MediaKind.Video`；音频/图片回到 V3.29.13 的参数集 |

### 三、自检调整

- 新增 3 项：模式在前 `-y` 解析成无人值守、模式在前不带 `-y` 仍是 `add`、音频源文件旁不传 `-ManifestDirectory`。核心 161 → 164，含引擎 183 → 186。
- 新增 `SKIP` 档：删除被虚拟化的环境里"登记 partial 已删除"无从判定，降级并写明原因；"产物与用户 partial 不被误删"仍照判。`自检结果` 行改为 `PASS / FAIL / SKIP` 三段。

### 四、验证（本机 pwsh 7.6.4 / dotnet 10.0.404 / FFmpeg 2026-11-11）

- `dotnet build` 0 警告 0 错误；`fbe-queue selftest` 163 PASS / 0 FAIL / 1 SKIP（164）；`--engines` 同口径 185 / 0 / 1（186）。
- `Test-Docs-Consistency` 34/34；`Test-Video-MinGain`、`Test-Video-Source-Output`、`Test-Media-Contract`、`Test-Resume-Fingerprint`、`Test-Manifest-Migration` 退出码 0（本轮未改动引擎）。
- 端到端：`fbe-queue audio <wav> -y --here` 成功（`a.archive.flac` + 旁 sidecar，退出码 0），修复前同一命令 exit=1 且零产物；`fbe-queue video <路径> -y --here` 能进入编码（本机低收益重试因删除被虚拟化而失败，属环境限制）。

### 五、仍未做

- 集中清单不在 `Repair-ResumeManifest.ps1` 的扫描范围（文档已写明，工具未扩展）。
- TUI 拖入/粘贴仍无自动化用例，只有 `SelectDropPaths` 的纯逻辑断言；老 conhost 无 bracketed paste 的退化路径未真机验证。
- "覆盖源文件模式"仍按 `OutputMode=source` 理解（产物写源文件旁），与"冲突策略=overwrite / 替换源文件"不是一回事，口径待确认。

## V3.29.16 复核（V3.29.15 静态审阅的 5 条）

**来源**：外部静态审阅只读了 V3.29.14/15 的增量（`-ManifestDirectory`、`Parse`/`RunHeadless`、TUI 拖入粘贴、`EngineRunner.BuildArguments`），指出 2 处设计 + 3 处实现问题。本机把每条都对回源码复核了一遍，全部成立，按 D1 → D2 → C1 → D3 → C2 的顺序修。

### 一、逐条核对

| 编号 | 审阅结论 | 复核结果 |
|---|---|---|
| D1（P1） | 清单集中在 `<日志目录>\manifests`，`Assert-NoOutputCollision` 对"目标存在但无清单"整批抛错，源文件旁模式的整批重跑会被拒 | 成立。`Invoke-One` 的 `SKIPPED_UNTRACKED_EXISTING` 分支确实走不到（整批在预检就抛出） |
| D2（P2） | `ApplyOverrides` 走 `UpdateDefaults`，`-y --overwrite` 把 `ConflictPolicy` 持久改成 overwrite，代码里没有清零 | 成立。全仓只有自检与 TUI 开关会写回 `skip` |
| D3（P2） | `Parse` 先判 `File.Exists/Directory.Exists` 再判模式，同名文件夹会让模式丢失、文件夹本身入队 | 成立。`queue/README` 里还把这条当既定行为写着 |
| C1（P2） | `SplitInputLine` 只按空格/tab 拆，不按换行拆；Everything 的无引号多行粘贴会全碎 | 成立。自检只覆盖引号写法，所以一直是绿的 |
| C2（P3） | 集中清单文件名比历史写法多 17 个字符，长文件名逼近 255 | 成立（`-` + 16 位哈希） |
| C3（P3） | SKIP 不影响退出码 | 成立；不过 `Invoke-Pipeline` 的 `PASS != 声明项数` 检查会间接红掉，只是报错看不出是 SKIP |

### 二、修法与取舍

- **D1**：碰撞预检只保留"两个源写同一个目标"。无清单的既有产物改由逐文件判定，且**给不给 `-Overwrite` 都跳过**——同目录的 `X.hevc.mp4` 可能是用户真正的源，整批重压时被顺手换掉是不可逆的数据丢失。审阅建议"降为逐文件跳过"，这里按"跳过而不是覆盖"落地，与音频侧一直是"不区分 `-Overwrite`"的口径对齐。
- **D1 回退**：读清单走 `Get-ExistingManifestPath`（集中目录 → 产物旁 sidecar），写仍写规范位置；发布前两份旧清单都删，避免回退读到被替换前的旧指纹。
- **D1 连带**：`Repair-ResumeManifest.ps1` 认集中清单——产物名拼不回来（还会被 C2 截断），所以按"源目录 + 产物绝对路径哈希"定位，哈希不符报 `SKIP_OUTPUT_NOT_FOUND`；新状态补进输出顺序（否则"跳过 1"一条都不打印）。
- **D2**：进门前留默认设置快照，`finally` 里用 `QueueService.RestoreDefaults` 原样还原；它只写 defaults、不回写批次（批次设置建批时已冻结留档）。审阅的"改成一次性覆盖"要动 `Add` 的签名与多条调用路径，收益不抵风险。
- **D3**：首词是模式名且后面还有参数时模式优先；单词仍"已存在即路径"。`.\anime` 这类写法永远是路径。
- **C1**：先拆行 → 整行（去引号）是现存路径就整行收下 → 否则回退引号/空格拆分。
- **C2**：产物名 > 150 字符时头尾各留一段（`~` 连接），实测 169 字符产物名 → 185 字符清单名。
- **C3**：`--strict-skip` + `FBE_SELFTEST_REQUIRE_NO_SKIP=1`；`Invoke-Pipeline` 的 SelfTest 段默认带上。

### 三、自检与回归

- 自检新增 3 项：多行粘贴整行收下、同名词文件夹在场时模式优先、`-y` 覆盖后默认设置还原。核心 164 → 167，含引擎 186 → 189。
- `Test-Video-Source-Output.ps1`：加"集中清单可续跑 / 清单目录丢失时逐文件跳过且产物字节不变 / 无清单目标不被 `-Overwrite` 覆盖、同批其它文件照常编"。
- `Test-RepairManifest-Roundtrip.ps1`：加集中清单定位（补写成功）与哈希不符（`SKIP_OUTPUT_NOT_FOUND`）。
- `Test-Media-Contract.ps1`：源目录保护的静态断言改为盯 `file-skip-untracked-overwrite` 事件。

### 四、验证（本机 pwsh 7.6.4 / dotnet 10.0.404 / FFmpeg 2026-11-11）

- `selftest --strict-skip`：167 PASS / 0 FAIL / 0 SKIP；`dotnet build` 0 警告 0 错误。
- `Test-Video-Source-Output`、`Test-RepairManifest-Roundtrip`、`Test-Media-Contract`（64 PASS / 1 WARN）、`Test-Docs-Consistency` 全过。
- 长文件名实测：160 字中文名 + 3 秒样片，清单名 185 字符，第二次运行 `SKIPPED_EXISTS`。
- 真机：`fbe-queue video <目录> -y --here --overwrite` 跑完后 `queue-v1.json` 的 defaults 仍是 `skip`/`external`，批次设置 `overwrite`/`source`。

### 五、仍未做

- `add` 的 `--overwrite` 仍会写进默认设置（那是"命令行定下的会话设置"口径）；只有 `-y` 改成一次性。要统一得先定"`add` 到底算不算会话设置"。
- 老 conhost 无 bracketed paste 的退化路径仍未真机验证。
- "覆盖源文件"与 `OutputMode=source` 的命名口径仍未定，文档已补一句"`--here` 不是替换原片"兜住误读。

## V3.29.17 口径落地（用户确认的 3 条 + 复核/打包）

V3.29.16 交付后做了一轮"代码 ↔ 文档"一致性检验并列出剩余待办与未定项，用户逐条拍了口径。这一轮的输入不是静态审阅报告，而是五条判断：

1. 命令与文案要能区分「输出到源目录」和「覆盖源文件」；
2. `add` 的 `--overwrite` 口径要写清（它到底动什么）；
3. 要新增"显式覆盖无清单产物"的开关；
4. 清单集中目录维持默认随日志目录；
5. 上面处理完再做一轮复核，跑通测试与打包验证，最后更新安装目录。

### 一、W1：命名区分（不动语义，只拆概念）

- 问题在措辞而不是代码：`--here` 的 help 写"写在源文件旁（不覆盖）"、F10 面板写"源文件旁"、`--overwrite` 只写"覆盖"。把「产物落在源目录」和「覆盖源文件」放在同一句话里，用户很容易读成后者，而这套工具里源文件**永远只读**（自检还有"批次前后源 SHA-256 不变"的断言）。
- 修法：输出方式统一叫「输出到源目录（产物另起名）」，落点是 `OutputModeText`（TUI 状态栏、`status` 回显共用）、F10 两项、预检与队列的"还没选输出方式"提示。`--here` 与 `--overwrite` 的 help 各自写明作用对象是产物。
- 新增 `--replace-source` / `--replace-original` 的**明确拒绝**。这两个名字以前会落进 `Parse` 的 default 分支变成 `Flags` 里的一条，静默无效——用户以为在替换原片，实际什么都没发生。现在直接报用法错，并把三个概念一次讲清（输出到源目录 / 覆盖已有产物 / 覆盖无清单产物）。
- 取舍：没有把 `--overwrite` 改名或加"替换原片"的能力。引擎有"源永远只读"不变量与源哈希断言，真替换会同时破掉碰撞预检、续跑指纹与自检断言；用户要的是"能区分"，不是"能替换"。

### 二、W2：`-ReplaceUntracked` / `--replace-untracked`

- 引擎侧：`-ReplaceUntracked`（`Compress-Video.ps1` 参数表）。V3.29.16 把"无清单同名产物"降成逐文件跳过，但只留了"删掉那一个文件"一条出路；这个开关是第二条，也是唯一能让工具自己动手的入口。
- 实现要点：`Invoke-One` 里把"目标存在且无清单"抽成 `$untrackedExisting`，`$replaceUntrackedHere = $untrackedExisting -and $ReplaceUntracked`，再用 `$overwriteThisFile = $Overwrite -or $replaceUntrackedHere` 同时喂给四态判定与 `Publish-Output`。发布仍走原有路径（临时文件 → `File.Replace` → 失败回退到带备份的覆盖移动并回滚），所以"替换"不会退化成"先删后写"。
- 替换后照常写回来源清单：下次运行就是普通的 `SKIPPED_EXISTS`，不会又掉回"无清单"。事件 `file-replace-untracked`（WARN，带 source/output/index/total）。
- 外部输出下给这个参数不静默：`Write-Warning` 说明"只在源目录输出下有意义"，然后按未指定处理（外部输出本来就没有"无清单产物"这回事）。这里用 `Write-Warning` 而不是 `Write-Log`，是因为该判断发生在日志系统初始化之前（`Write-Log` 定义在脚本更后面，提前调用会 `CommandNotFoundException`）。
- 队列侧：`BatchSettings.VideoReplaceUntracked`（默认 false，缺失字段的旧快照反序列化即 false）；`EngineRunner.BuildArguments` 只在"视频 + `OutputMode=source` + 开关打开"时追加 `-ReplaceUntracked`，其它组合命令行逐字不变。
- `--replace-untracked` 是**一次性**开关：`Program.OneShotReplaceUntracked` 返回"默认设置的克隆 + 这一位"，只交给 `QueueService.Add` 建这一批，不写默认设置。理由与 V3.29.16 给 `-y --overwrite` 的理由一致——这种授权一旦粘进 `queue-v1.json`，之后每次运行都会悄悄替换来路不明的同名文件，而没有任何地方会把它清零。
- 交互式 TUI 拒绝这个参数（`fbe-queue --replace-untracked` 不带 `-y`、也不是 `add` 时报用法错）。TUI 里没有"这一次"的入口，收下后不生效比直接拒绝更糟。
- 管道路径：`add` 在已有实例运行时把 `replaceUntracked` 一起发过去，服务端同样用克隆设置建批（单写入者约定不破，默认设置由持有实例独占写入）。

### 三、W3：清单集中目录维持随日志目录

代码未改（`EngineRunner` 依旧传 `<日志目录>\manifests`，`Retention` 也依旧不碰它），只把"在哪、为什么不能清、清了会怎样"补进 queue/README、CLI 文档与 README。用户口径是"维持默认"，所以没有加 `--manifest-dir` 之类的入口：多一个能改的地方，就多一处"续跑凭什么找得到清单"的疑问。

### 四、自检与回归

- 自检新增 3 项（都在核心段，不需要真跑引擎）：`--replace-source` 明确拒绝且 `--replace-untracked` 不落进 `Flags`；`OneShotReplaceUntracked` 只产出批次设置、默认设置一位不变；`-ReplaceUntracked` 只在"视频 · 源目录输出 · 开关打开"三个条件同时成立时派发。核心 167 → 170，含引擎 189 不变。
- `Test-Video-Source-Output.ps1` 在原有"无清单目标不被 `-Overwrite` 覆盖"用例后面接着跑一次 `-ReplaceUntracked`：断言 `SUCCESS`、产物哈希真的变了、来源清单被写回、源文件 SHA-256 不变、退出码 0。
- 文档同步：VERSION/README 标题/CHANGELOG 升 V3.29.17；CODE-MAP §6 参数表补 `-ReplaceUntracked`（docs 契约要求每个 `param` 都进表）、§4.4 事件表补 `file-replace-untracked`、§3 步 3 与状态表补一句；queue/README 选项表加两行（`--replace-untracked`、`--replace-source` 拒绝）、`queue-selftest` 标记与"核心 N 项"改 170；QUICKSTART/USAGE/TROUBLESHOOTING/CLI 文档的"源文件旁"改成"输出到源目录"，并统一注明"不等于覆盖源文件"。

### 五、验证（本机 pwsh 7.6.4 / dotnet 10.0.404 / FFmpeg 2026-11-11）

- `dotnet build queue\src\Fbe.Tui\Fbe.Tui.csproj -c Release --no-incremental`：0 警告 0 错误。
- `selftest --strict-skip`：170 PASS / 0 FAIL / 0 SKIP（发布产物与 `D:\Tools\fbe` 安装后的那份各跑一次，均 170/0/0）。
- 打包：`Publish-Queue.ps1 -Destination D:\Tools\fbe -Force`（win-x64、框架依赖）——冒烟自检与安装后自检都 170 PASS；`publish-info.txt` 记录 `version: 3.29.17` 与本次构建的 HEAD 提交（供以后对账，不写死在文档里）。安装后实敲 `--replace-source` 得到明确的用法错误（不是静默无效）。
- 全量门禁：`Invoke-Pipeline.ps1 -SkipPublish` 的 Environment/Build/SelfTest/Docs 全绿，Tests 阶段 47/48 通过，唯一失败是 `Test-Source-Hash-Background.ps1`——它要把 1 秒样片稀疏扩展到 4 GB，而本机 C: 只剩 3.2 GB，`SetLength` 报"磁盘空间不足"。把 `TEMP` 指到 D: 重跑 Tests 阶段：48 个测试脚本全部通过（`Test-Source-Hash-Background` 6.5s OK）。这条是环境限制，不是代码回归，但下次在这台机器上跑全量门禁要先把 TEMP 挪到 D:。

### 六、仍未做（沿用上一轮的账，本轮未碰）

- `add` 的 `--overwrite` 仍写默认设置（"命令行定下的会话设置"口径），只有 `-y` 是一次性；`--replace-untracked` 则一律一次性。三种写法的差异现在只在文档里说明，没有统一成一条规则。
- `PreflightService` 与图片/音频引擎尚未逐行重读，不能按"全仓已核"理解。
- 清单没有批量认领工具：清过 `manifests\` 之后只能逐文件删产物或显式 `-ReplaceUntracked`。
- MAX_PATH 前提、TUI 拖入的自动化用例、`ISSUES.md` 的 P-002（本机 HEVC 缩略图，环境问题）都仍未收口。

## V3.29.18 危险开关统一（收口 V3.29.17 的"三种写法"）

上一节第六点写的"`add` 的 `--overwrite` 仍写默认设置、`-y` 一次性、`--replace-untracked` 一次性，三种写法只在文档里说明"——用户口径：统一。这一节收掉它，正文保持按时间线记录，不改写上文。

- 统一规则：**覆盖类开关只作用于这次命令建的批次，一律不写默认设置**。`ApplyOverrides` / `ApplyOverridesTo` 里删掉了 `overwrite` 参数（它只负责模式、输出方式/根、分块、顺序、音频兜底这些"位置类"设置），覆盖语义集中到 `OneShotOverrides(service, overwrite, replaceUntracked)`。
- 四条入口同一口径：`add`（本机开队列）、`add` 命中已有实例（命名管道请求体带 `overwrite` + `replaceUntracked`）、`-y` 无人值守、交互式 TUI 带路径启动（`QueueTui.OneShotFlags`，在"这次建出第一个批次"时生效，建成即作废）。
- 为什么不再让 `add --overwrite` 写默认设置：`add` 与 `-y` 的区别只是"要不要弹界面"，不是"这次算不算会话"。让同一个开关在两条入口上留下不同的持久后果，用户没法凭命令本身推断"下一次还会不会覆盖"。而这两个开关的效果都是不可逆替换已有文件，"粘住"比"每次显式写"危险得多。
- 一处刻意的软着陆：带 `--overwrite` / `--replace-untracked` 但**没给路径**地起 TUI，打一条"本次没有任何东西会被覆盖；要长期覆盖请按 F10"，然后照常启动。以前这种组合会写进默认设置、下一次悄悄生效；现在既不生效也不静默，只提示。
- 自检：两条断言重写（`-y` 只还原位置/模式；`一次性覆盖` 断言 `OneShotOverrides` 同时给出 overwrite + replace-untracked 而默认设置一位不变），`--overwrite` 的解析并进现有命令行断言；计数仍 170 / 189。
- 边界（实测确认，不是"仍未做"）：没有清单的同名文件即使"不是有效 HEVC"，`-ReplaceUntracked` 也照样能替换它——判断顺序是"先看有没有来源清单，再看内容是否有效"，所以无效+无清单排在无清单这一侧。只有"有清单但内容损坏"才必须用 `-Overwrite`。引擎那条 `SKIPPED_INVALID_EXISTING` 的提示词已改成分两句说清这两个出口。

## V3.29.19 复核（V3.29.15 的另一份静态审阅：IPC、音频发布/指纹、CLI、文档）

**来源**：外部静态审阅只读了 3.29.15 的压缩包（C# 队列核心、TUI、三个引擎、测试与文档），给 1 条 P1 + 2 条 P2 + 2 条 P3。审阅环境有 FFmpeg 但没有 pwsh/.NET，结论是静态的。本机在 3.29.18 上把每条都对回源码复核，**全部仍成立**（其中 `--overwrite` / `--replace-untracked` 已在 3.29.17/18 补过透传，但 `--chunk-size` / `--order` / `--audio-fallback` 一直在管道里蒸发）。

### 一、逐条核对

| 编号 | 审阅结论 | 复核结果 |
|---|---|---|
| P1 | CLI 转发到运行中 TUI 丢参数、回执是自由文本、退出码恒 0 | 成立。请求体只有 `paths/mode/output/outputMode/forceUnstable/overwrite/replaceUntracked`；`ApplyOverrides(..., null, ...)` 不给分块；服务端只回一行 `outcome.Message`；`add` 连上就 `return 0` |
| P2 | 音频覆盖发布没有跨文件系统回退 | 成立。`Publish-AudioFile` 只有裸 `File.Replace` / `File.Move`；视频已有备份+回退+回滚 |
| P2 | 音频源指纹弱于视频/图片 | 成立。复核只比长度+mtime；`sidecar.source.sha256` 在发布后用 `Get-FileHash` 现算 |
| P3 | CLI 接受未知选项 | 成立。`default: if ($token.StartsWith('-')) $parsed.Flags.Add($token)` |
| P3 | 文档版本与内容不同步、契约测试没覆盖 | 成立。CLI 文档写 V3.29.13；queue/README 导入过滤段里粘进了 `--audio-fallback` 的选项表说明；`Test-Docs-Consistency` 只对账了 queue/README 的适用基线 |

### 二、修法与取舍

- **P1**：新增 `Program.QueueAddRequest` / `QueueAddResponse`（`System.Text.Json`，camelCase、大小写不敏感），请求体与 `ParsedArgs` 的覆盖项一一对应。服务端把解析/校验/应用/入队收进 `QueueTui.HandleAddRequest`（自检可直接调用，不必起界面），先校验（未知模式、`--chunk-size` 1–500、`--order`/`--audio-fallback` 取值、`--out` 与 `--here` 互斥）再应用，应用失败或输出方式未定就整批拒绝；不再"记日志继续用旧设置"。客户端按回执给退出码（0 入队/1 全拒/2 请求失败），`-y` 与交互式 TUI 带路径的转发也走同一份请求体。
- **P1 兼容**：非 JSON 请求仍按纯文本路径收下（老客户端/手工 echo 的退化路径）；回执解析失败（另一端版本不一致）按"请求失败"处理并提示重启实例，不回显原文。
- **P2 发布**：抽 `Publish-FileAtomically` 到 `lib\Fbe.Common.ps1`，视频与音频共用：目标不存在直接移动；存在优先 `File.Replace`（第三个参数必须 `[NullString]::Value`，`$null` 会被绑成空串）；`PlatformNotSupported`/`IOException`/`UnauthorizedAccess` 时备份→移动，失败删半截目标并回滚，回滚失败保留备份并写 `publish-rollback-failed`。视频那段重复实现删掉，事件名保持不变。音频发布失败不再整批抛死：本文件记 `FAILED`、清 partial，继续下一个。
- **P2 指纹**：编码前取 `length/mtime/SHA-256` 三项基准，发布前三项一起复核；sidecar 写基准值（`Write-AudioSidecar` 新增 `-SourceSha256/-SourceLength/-SourceLastWriteUtcTicks`）。哈希是同步算的：音频文件量级远小于视频，视频那套后台哈希的复杂度不值当；基准必须在编码开始前取得，这一点比"省几秒"重要。
- **P3 解析**：只允许 5 个纯开关落进 `Flags`，其余 `-` 开头一律报错并提示 `fbe-queue help`；新增 `--` 分隔符（路径本身以 `-` 开头）。help 补齐 `--audio-fallback`、`selftest` 的 `--keep/--strict-skip/--work`、`--output/--same-dir/--source/--replace-original` 别名。
- **P3 文档**：CLI 文档版本追到 V3.29.19，CODE-MAP 行号基准同步；queue/README 删掉误粘的选项说明、补"已有 TUI 在跑时 add 的请求体与退出码"一段；文档契约 34→38 项（版本声明、缩进选项行/代码围栏、幽灵选项、help 覆盖）。

### 三、自检与回归

- 自检新增 6 项：未知选项报错、真实命名管道一来一回（stub 服务端回显请求体并回协议回执）、回执→退出码口径、另一端接了连接不回时 5 秒内放弃并交回本机抢锁（同步 ReadLine 曾把 CLI 永久挂住，这条是补测出来的）、服务端先应用后入队、非法参数/输出方式未定即拒绝且不建批。核心 170→176，含引擎 189→195。
- `Test-Publish-Atomically.ps1`（新增，7 项）：直接移动、未授权拒绝、原子替换、`-ForceFallback` 回退、移动失败回滚、备份前提失败不动旧文件、源缺失拒绝。
- `Test-Audio-Encode.ps1`（15→19 项）：`-Overwrite` 覆盖发布（产物哈希变化、sidecar 换新源、无 `.fbe-bak-` 残留）；编码期间用"同字节数、同 mtime"的另一段音频覆盖源 → `FAILED`（"编码期间源文件已变化"）且零产物。第一版用 `archive` 预设时被 framemd5 先拦住（无损验证会拿当前源比对），改用 `portable-aac` 才真正走到发布前的哈希复核。
- `Test-Video-Source-Output.ps1` 全过（发布路径换成公共实现后行为不变）。

### 四、验证（本机 pwsh 7.6.4 / dotnet 10.0.404 / FFmpeg 2026-11-11）

- `dotnet build` 0 警告 0 错误；`selftest --strict-skip` 176 PASS / 0 FAIL。
- `Test-Publish-Atomically` 7/7；`Test-Audio-Encode` 19/19；`Test-Video-Source-Output` 通过；`Test-Docs-Consistency` 38/38。
- 手工：3 秒 WAV `archive` 首发 + `-Overwrite` 换内容重发，产物哈希变化、sidecar 等于新源哈希、无备份残留。

### 五、仍未做

- **公共能力只抽了"原子发布"这一项**。源文件指纹、sidecar 原子写入、临时文件注册、取消检查点仍是三份实现；抽的时候得先证明"行为一致"，图片的验证策略与视频/音频差别不小，不适合为了减行数硬合并。
- **音频 `-Overwrite` 仍会覆盖"没有 sidecar"的同名产物**（视频自 3.29.16 起不区分 `-Overwrite` 一律跳过）。这是行为差异，不是缺陷，但混批时用户容易以为两侧一致；要统一得先定"无主产物在音频侧算不算可覆盖"。
- **CI 仍没有 PR 阶段**。自托管 Windows Runner 不该执行不可信 PR 代码，这个取舍保留；要补就用托管 Runner 跑构建/核心自检/文档契约/静态检查，真实引擎与发布仍留在合并后。
- 混合批次的清单目录规则仍未定义（源目录模式下集中清单目前只对纯视频批次生效）。

## V3.29.20 收尾（V3.29.19 的四条开放项 + 两条用户反馈）

### 一、处理范围与决定

| 开放项 | 决定 | 依据 |
|---|---|---|
| 音频无主产物是否可被 `-Overwrite` 覆盖 | **统一为"不可"**：源目录模式下没有本工具清单的同名文件，`-Overwrite` 一律不覆盖，只有 `-ReplaceUntracked` 放行；音频/图片新增该开关 | 视频自 V3.29.17 已这么做；混批时两侧行为不一致比"多一个开关"更难解释。外部输出目录归本工具，仍由 `-Overwrite` 直接覆盖 |
| 集中清单目录是否只服务视频 | **扩到三类媒体** | 混合批次里"视频集中、音频/图片散落"没有可解释的规则；统一落 `<日志根>\manifests`，后缀区分即可 |
| 公共能力继续抽取 | 抽**指纹判定**与**清单原子写**；发布已在 V3.29.19 抽出 | 这三项在三个引擎里语义完全相同；取消检查点各引擎阶段不同（视频解码验证前后、音频发布前、图片每图边界），强行合并会掩盖阶段差异，保留 |
| CI 增加 PR 阶段 | 新增 `pr.yml`，托管 Windows Runner 跑构建/核心自检/文档契约/脚本语法解析 | 自托管 Runner 仍不接不可信 PR；合并前的可见性由托管 Runner 提供 |

两条用户反馈：TUI 显示版本号；拖入 Everything 选中的文件/文件夹无效。

### 二、修法与取舍

- **无主产物**：音频/图片的 `elseif (存在 && -not $Overwrite)` 改成"存在 &&（未给 Overwrite || 源目录模式 && 无清单 && 未给 ReplaceUntracked）"，走原来的三态判定；给出 `ReplaceUntracked` 时落回编码分支。队列派发条件去掉 `MediaKind.Video` 限制。`BatchSettings.VideoReplaceUntracked` 不改名（已持久化的状态文件里就是这个字段），注释改为三类通用。
- **集中清单**：音频新增 `Get-AudioManifestPath`、图片新增 `Get-ManifestPath` 的集中分支与 `Get-ExistingManifestPath` 读回退，规则与视频 `Get-ManifestFilePath` 逐字对齐（产物绝对路径小写哈希前 16 位，长名头尾截断）。图片 worker 通过作业文件的 `manifestDirectory` / `replaceUntracked` 继承父进程设置——否则并发模式下 worker 会把清单写回素材目录。
- **公共库**：新增 `Get-FileSha256`（文件哈希）、`Test-FileFingerprint`（长度+mtime+可选 SHA-256）、`Write-TextFileAtomically` / `Write-JsonFileAtomically`（同目录临时文件 + `Move(overwrite)`，exFAT/SMB 上退化为删除后移动）。音频的 `Test-AudioSourceUnchanged` / `Write-AudioSidecar`、图片的 `Write-ImageManifest` / `Get-FileSha256` 改为调用；视频保留 `FbeNative.Hash` 加速实现（同契约，性能优先），发布前的三项复核逻辑本来就在。
- **TUI 版本号**：`Program.AppVersion` 从 `VERSION.txt` 读（构建时拷贝到输出目录，向上最多 6 级；用 `\d+\.\d+\.\d+` 取版本，避免把 `Package:` 行当版本），标题、F1 帮助第一行、`help` 页头三处显示。
- **拖入路径**：Windows 终端把拖放的文件当逐键输入送入（不带 Enter），此前路径里第一个能映射的字母会触发取消/退出，其余字符被丢弃。现在主界面把可打印字符先收进缓冲，90ms 无后续才结算：整段能解析成现存路径就走 `TryHandleDroppedText`（与粘贴同一套过滤/混合确认），否则按原字母热键逐个执行；功能键到达前先结算缓冲，避免"拖入 + F5"串味。bracketed paste 通道不变。

### 三、测试与验证

- `Test-Audio-Encode.ps1` 19→21：Run K（无主产物 `-Overwrite` 跳过且文件未动、`-ReplaceUntracked` 替换成功）、Run L（`-ManifestDirectory` 集中一份清单、产物旁 0 份）。
- `Test-Image-Source-Output.ps1` 新增 3 项断言（集中清单 1 份/旁路 0 份、`-Overwrite` 跳过无主产物、`-ReplaceUntracked` 替换），21 项全过。
- `SelfTest.cs` 两条断言改口径（三类媒体都派发 `-ManifestDirectory` / `-ReplaceUntracked`），计数保持 176 / 195。
- `dotnet build` 0 警告 0 错误；`Test-Audio-Encode` 21/21；`Test-Image-Source-Output` 21/21；`Test-Image-Metadata` 11/11。
- `pr.yml` 未在本机执行（workflow 只能在 GitHub 上跑）；其步骤与本机已验证的命令一致（构建、`selftest --strict-skip`、`Test-Docs-Consistency`、`.ps1` 语法解析）。

### 四、仍未做

- 取消检查点、sidecar 之外的临时文件注册（`Register-QueueTemp` 已在库里）仍是各引擎自己调用；取消语义差异如上，不强行合并。
- 图片引擎的"无主产物"测试只覆盖 source 模式；external 模式沿用 `-Overwrite` 覆盖，未新增断言（行为未变）。

## V3.30 方案复核（外部架构包 vs V3.29.20）

### 一、结论

- 方向成立：前端只留脚本 / CLI / TUI，不做 WPF 与 OLE 拖放；单 owner、单写入者、JSON 快照 + JSONL 事件、不拆程序集、清单只迁不搬。
- 方案基于 V3.29.15。3.29.16–20 已修掉其中两条（管道参数透传与退出码、清单旁车回退与整批终止），一条建议（Repair 脚本不认集中清单）已过时；原 P1 的"整批终止"要改写成单文件跳过。
- 新发现：3.29.20 把集中清单扩到音频，但音频没有读回退。升级后已编码音频会全部变成 `SKIPPED_UNTRACKED_EXISTING`（exit 1），视频/图片同场景是 `SKIPPED_EXISTS`。

### 二、文档落地

- 新增 `docs/ARCHITECTURE-V3.30.md`、`docs/ADR-V3.30.md`，基线 V3.29.20：ADR-002 明确不做 WPF；ADR-007 拆成 7a（3.29.19 已实现）/ 7b（协议信封与并发）；ADR-006 改为"升级种子 + 三引擎读取链"。
- `docs/PROJECT-PLAN.md` 版本 3.29.13 → 3.29.20，并指向新文档；`queue/README.md` 删两处 WPF 表述与两条死引用（改指 ARCHITECTURE §4.4）；两份 V3.23.0 文档加"WPF 作废"状态行，历史内容保留。
- `Test-Docs-Consistency.ps1` 38 → 40：PROJECT-PLAN 的"当前代码版本"必须等于 VERSION；正文《…》点名的文档必须在 `docs/` 下存在。

### 三、验证

- `Test-Docs-Consistency.ps1` PASS 40 / FAIL 0。
- 本轮只改文档与文档契约，未构建、未跑 `selftest` 与引擎自检。

### 四、仍未做

- 历史中央目录读取链、反射克隆自检、IPC 信封与服务端并发/ACL、发布 `-Bundle`，按 ARCHITECTURE §5 的 R1（余下一项）–R4 排期。
- 音频读回退已在 V3.29.21 落地（`Get-ExistingAudioManifestPath` + 发布后清旁车，Run M/N 两条回归），不再列为待办。
- 清单主目录固化已在 V3.29.22 落地（`QueueSnapshot.ManifestDirectory` + `ManifestPaths.Resolve` + 派发前可写守卫；自检 179 项，新增解析优先级与"改日志目录不变"三条断言）。
- `SchemaVersion` 加载校验已在 V3.29.23 落地（过高拒绝加载并退出 2、过低迁移后加载并留 `.bak`；自检 181 项，新增两条快照版本断言）。

## V3.29.41 复审清账（D–H 段，V3.29.24–V3.29.40）

外部静态审计的 D/E/F/G/H 五段共 41 条，前几批已陆续落地。本轮做一次性对账，把"清单看着还有一大堆"和"下一轮又从头查一遍"两件事一起收掉。下表是最终状态，落点列给的是可复核的位置，不写规划。

### 一、D 段（视频编码路径）

| 编号 | 主题 | 状态 | 落点 |
|---|---|---|---|
| D-111 | AMF 下 `-CRF`/`-Profile` 对产物零影响 | 已落地 | profile→QP 映射（`Compress-Video.ps1:304-313`，V3.29.40 让夜批不再盖掉它）+ CQP 下显式 `-CRF` 记 `amf-crf-ignored` WARN（V3.29.41） |
| D-112 | 续跑无条件比对 profile/crf/preset | 已落地 | V3.29.32：按 `actualEncoder` 分流 + `existing-amf-knob-reuse` 事件（`:2900-2950`） |
| D-113 | 重试临时文件未登记、会被当新源 | 已落地 | 正则 `\.partial(?:\.retry\d+)?\.mp4(?:\\.estimate\\.mp4)?$` + `Register-QueueTemp` |
| D-114 | 显式 AMF + 10-bit 整片跳过无汇总 | 已落地 | 批次汇总单列 `SKIPPED_AMF_10BIT` |
| D-115 | 编码主路径手拼引号、与探测双轨 | 已落地 | V3.29.31 改走 `ArgumentList` |
| D-116 | finally 里裸 `catch {}` | 已落地 | V3.29.33 改 `Write-SwallowedException` |

### 二、E 段（图片）

| 编号 | 主题 | 状态 | 落点 |
|---|---|---|---|
| E-120 | `-WhatIf` 仍创建输出目录 | 已落地 | V3.29.24：`Compress-Image.ps1:462` 包 `if (-not $WhatIf)` |
| E-121 | 换 `-ManifestDirectory` 后旧 sidecar 残留 | 已落地 | V3.29.24：发布前清两份旧清单（`:2158-2172`） |
| E-122 | source 模式跳过输出根互斥、`Test-Path`→`Move` TOCTOU | 仍开放 | 只在"手动 + 队列同时压同一输出根"时触发；要求是跨进程互斥，代价大于收益，暂记 |
| E-123 | 重叠输入同一物理文件被枚举两次 | 已落地 | V3.29.27：扫描期按 FullName 去重（`:1319-1329`） |
| E-124 | 无输出卷磁盘剩余预检 | 已落地 | V3.29.27 |
| E-125 | PNG 动图探测 `catch { return $false }` | 已落地 | V3.29.27：三态 fail-closed（`:1005-1038`） |
| E-126 | 探测在父进程串行，`-MaxWorkers` 不加速 | 仍开放 | 纯性能项；下沉到 worker 要连错误回流一起改，单独一批做 |
| E-127 | 跳过行构造重复 4 处、资源系数 magic number | 仍开放 | 纯可读性；等这几行下次因功能改动必须动时顺手收 |

### 三、F 段（音频与封面）

| 编号 | 主题 | 状态 | 落点 |
|---|---|---|---|
| F-131 | 音频主循环无 per-file try | 已落地 | V3.29.24：`Compress-Audio.ps1:754-761` |
| F-132 | 上传脚本发布无 exFAT/SMB 回退 | 已落地 | V3.29.30：复用 `Publish-FileAtomically` |
| F-133 | M4A/Opus 丢 attached_pic | 已落地 | `Compress-Audio.ps1:405-412` 补 `-map 0:v? -c:v copy -disposition:v:0 attached_pic` |
| F-134 | 无损白名单缺 tak/als/shn | 已落地 | `:216-223` |
| F-135 | "已达标跳过"用含折扣的 `$MaxBytes` | 已落地 | 改判 `$script:HardMaxBytes`（`Compress-AudioForUpload.ps1:122-125,489-490`） |
| F-136 | 多音轨源静默丢轨 | 已落地 | `:484-486` 出 WARN |
| F-137 | `-TimeoutSeconds` 默认 0 = 无上限 | 已落地 | 默认 120 |
| F-138 | `Add-VideoThumbnail` 原地 `File.Replace` 无回退 | 已落地 | V3.29.33：发布回退 |
| F-139 | 续跑判定对源整文件重算 SHA-256 | 已落地 | V3.29.34：`-ResumeFingerprint` 走 metadata 口径 |

### 四、G 段（共享库与支撑脚本）

| 编号 | 主题 | 状态 | 落点 |
|---|---|---|---|
| G-143 | 回退路径下目标短暂不存在 | 已落地 | V3.29.24：`lib/Fbe.Common.ps1:391-448` 先收孤儿备份 + 覆盖式移动优先 + 备份舞步兜底 |
| G-144 | CSV 导出公式注入 | 已落地 | V3.29.25 补 8 列；V3.29.37 扩到整行遍历（`Search-Logs.ps1:372-386`） |
| G-145 | `Invoke-Child` 无超时 | 已落地 | V3.29.25 |
| G-146 | 测试判定只看文本、静默 `exit 1` 记 OK | 已落地 | 判定补 `exitCode` 分支 |
| G-147 | 温控提前结束 `exit 1`；Movies 不传 QP | 已落地 | V3.29.40：`exit 75` + QP 只显式才转发（Movies 改由 profile 映射拿到 22/24） |
| G-148 | Repair 固定临时名 + 非原子 `Move -Force` | 已落地 | V3.29.25 唯一临时名；V3.29.36 补孤儿 `.partial` 清理（1 小时前才动） |
| G-149 | 检索先全量入内存 | 已落地 | V3.29.35 倒序早停；V3.29.39 三处改 `[IO.File]::ReadLines` 流式 |
| G-150 | 库头"唯一一份"与编码主路径不符 | 已落地 | V3.29.41：`lib/Fbe.Common.ps1` 头部写明边界（编码主路径自建 `ProcessStartInfo`，转义由 `Test-NativeArgQuoting` 与逐字断言盯） |

### 五、H 段（测试 / CI / 文档）

| 编号 | 主题 | 状态 | 落点 |
|---|---|---|---|
| H-154 | 主流水线 Build 无 `-warnaserror` | 已落地 | V3.29.25：`Invoke-Pipeline.ps1:198` |
| H-155 | `pr.yml` 不跑任何 `Test-*.ps1` 与引擎自检 | 已落地 + 真机跑通 | V3.29.26 加 engines 作业（真实 FFmpeg/libvips 端到端）；V3.29.47 按用户拍板删掉 `continue-on-error`，转硬门禁（该作业只在 `pull_request` 触发、本仓库没有 PR 流程，"观察一轮"永远不会发生）；V3.29.49 手动 dispatch 第一次真实运行就红了——`choco install ffmpeg vips` 里的 `vips` 包在社区源不存在，从 V3.29.26 起就没成功过，只是被 `continue-on-error` 盖着。改取 `build-win64-mxe` 官方 x64 构建后复跑（run 48029228362）verify/engines 双绿，`selftest --engines` 212/212 |
| H-156 | 文档契约不含 `queue/modes.json` 的 QP | 已落地 | `Test-Docs-Consistency.ps1` 已断言"电影 QP 是 22/24" |
| H-157 | CODE-MAP "向导"表述、V3.30 文档版本漂移 | 已落地 | 改成"两步引导（不是独立的向导类）"；ARCHITECTURE/ADR 加版本漂移声明 |

### 六、仍开放（不打算"顺手"做的）

- ~~**E-122 输出根互斥**~~、~~**E-126 探测并行**~~、~~**E-127 跳过行去重**~~：V3.29.43 复核时三条都已在前几批落地，见下节"第二轮对账"。这条清单在 V3.29.41 抄写时没有复查，属于同一类"清单过期"问题。
- **零覆盖 5 条，其中两条已经消掉**（V3.29.42 复核时发现清单本身过期了，这里改正）：schema 嵌套 null/越界枚举早在 V3.29.24 就进了 `SelfTest.CoreSchemaChecks`——显式 `"History": null` 归一化成空集合、`"State": 99` 按损坏隔离；音频 per-file 隔离本轮补上 `Test-Audio-Encode` Run P（必失败文件排最前，后两个照常 `COMPLETED`、报表 3 行、产物 2 个）。V3.29.45 把管道服务端也补上了：服务端早有 10 秒读超时与 32K 单行上限（V3.29.24），但只测了客户端——自检新增两条，直接喂"只连不写"的连接验证 200ms 内抛 `TimeoutException`，再喂 200 字符无换行验证超限抛 `InvalidDataException`（`ReadBoundedLineAsync` 由 private 改 internal，只为自检能直接调）。剩一条真环境：真实 FAT/SMB 跨卷回退（只靠 `-ForceFallback` 测试缝）。

V3.29.44 补上 AMF QP 的产物级证据：`Test-Video-Qp-Grace.ps1` 第 6 步把同一源片按 22/24 与 40/42 各压一遍，断言高 QP 产物体积必须降到 22/24 的 75% 以下（实测 1111176 → 224412 字节，20%），清单 QP 也从 22/24 变成 40/42。这一条关心的不是"清单写了什么"，而是"码流有没有变"——QP 差 18 档还压不出体积差，只能是参数没进编码器。

### 七、验证

- `Test-Docs-Consistency.ps1` PASS 43 / FAIL 0。
- `Test-Media-Contract.ps1` 67 项：新增"cqp 下显式 `-CRF` 要说出来"，并用 `git show HEAD:Compress-Video.ps1` 回测旧文件判 False（非空断言）。
- 真机双向手测：`-CRF 22` + `profile live` 产出 `amf-crf-ignored` 一条（`crf`/`amfQpI`/`amfQpP` 齐全）；不传 `-CRF` 零条。
- V3.29.42 追加：`Test-Audio-Encode` Run P（批量首文件必失败 → 其余照常、报表 3 行），24 → 25 项全绿。

### 八、第二轮对账（V3.29.43）：E 段三条其实早就关了

V3.29.42 改正了"零覆盖 5 条"，但"仍开放"里还留着 E-122/E-126/E-127。写下一批时按清单复查，发现三条都已在 V3.29.27–V3.29.29 落地，清单本身又过期了一次。留档在这里，免得下次再抄：

| 编号 | 复核结论 | 证据 |
|---|---|---|
| E-122 | 已落地 | 输出根命名互斥量（`Compress-Image.ps1:528-563`，abandoned 自动接管并记 `mutex-abandoned-adopted`）；source 模式按输入根逐个加锁（`Initialize-SourceRootMutexes`，`:752`、调用点 `:1486`），抢不到的实例按 `SKIPPED_LOCKED` 出行，不再有"两边各写一半"的窗口 |
| E-126 | 已落地 | V3.29.29 探测下放：扫描期不算探测，真正处理该文件的一方（并发时即某个 worker）才 `vipsheader` 一次（`Invoke-OneImage` 内 `:1871`），worker 子进程明确"不扫描、不探测"（`:291`）；峰值锚点改用"最大的那个源文件"补探一次（`:2337`） |
| E-127 | 已落地 + 本轮收尾 | 行构造统一到 `New-Row`（`:1716`，9 个调用点）；4 个资源系数（8 / 96MB / 512MB / 0.45）原先散在三个函数体里，V3.29.43 集中成 `$script:PeakBytesPerSampleFactor` 等 5 个具名常量并就地注释 |

写完这一节时还剩 H-155 与三条零覆盖；到 V3.29.47，H-155 已按用户拍板转成硬门禁，零覆盖只剩真实 FAT/SMB 跨卷回退（要真硬件，已记为待办）。这一节的意义就是：以后翻复审清单，先假设它过期，再逐条核。

### 九、零覆盖清零（V3.29.48）：真实 FAT/SMB 跨卷回退

最后一条“要真硬件”的零覆盖，用一只 FAT32 U 盘（`F:`，可移动，105.2 GB 可用）做实了。做的过程中查出一个真缺陷，而不是补一条测试：

- **缺陷**：`Publish-FileAtomically` 的跨卷回退原来直接 `[IO.File]::Move($src,$dst,$true)`。Win32 在两端不同卷时把它实现成“复制 + 删源”——返回成功、内容也对，但目标在半路只是写了一半的文件，掉电就留下半截产物，而调用方以为原子发布已经完成。跨卷且“目标不存在”的 `Move` 同理。原来的 `Test-Publish-Atomically` 没有跨卷用例，所以 9 项全绿也发现不了。
- **改法**：见 `lib/Fbe.Common.ps1` 的 `$sameVolume` 判断与 `.fbe-stage-<guid><ext>` 分支（同卷一次改名；跨卷先复制到目标目录的临时名再改名，失败删 stage 回落备份舞步；目标不存在也先 stage，目标一旦出现就是完整的）。
- **证据**：
  - `Test-Publish-Atomically.ps1` 9 → 11 项，新增跨卷覆盖、跨卷新建（内容、源已删、无 `.fbe-stage-*`、无 `.fbe-bak-*`），目标卷由 `[IO.DriveInfo]` 自动探测、单卷机器 SKIP；本机 `C: → D:` 两组 PASS。
  - U 盘三情形手测：同卷覆盖 `File.Replace` 直接成功（`Fallback=False`）；跨卷覆盖与跨卷新建均 `Fallback=True`、内容正确、源已清、stage/备份残留为 0，事件只有一条 `publish-replace-fallback|WARN`。
  - `Compress-Video.ps1` 向 `F:\fbe-e2e-out` 连压两遍（第二遍 `-Overwrite`）产物 432526 → 238141 字节、`ffmpeg -f null` 解码零错。引擎的 `.partial` 本来就在目标目录，所以端到端走同卷路径，跨卷分支靠单测覆盖——这一点写在 CHANGELOG 里，免得下次误以为端到端验过跨卷。
- **仍未真机覆盖的只有 SMB 共享**（本机无可用共享）。但 SMB 与 FAT32 走同一条“Replace 不可用 → 跨卷 stage”分支，差异只在网络错误码，不再单列为零覆盖；真要验，借一台机器开个临时共享即可，不必再当作“新发现”。

至此，复审“高风险零覆盖”清单为零：5 条里 2 条在 V3.29.42 改正（schema、音频隔离早已落地），1 条管道服务端在 V3.29.45 补齐，AMF QP 在 V3.29.44 补产物级证据，跨卷回退在本版做掉。仍开放的外部依赖只剩 Task：`pr.yml` engines 硬门禁首次真实运行确认（要 PR 或 GitHub API 触发，本机做不了）。

## V3.29.51 复核（12-09 的 V3.29.15 静态审阅，连同它自带的 V3.29.16 补丁）

**来源**：外部静态审阅，读的是 12-07 上传的 v3.29.15 包（`-ManifestDirectory`、headless `-y`、拖入入队三条新路径），环境里没有 pwsh/dotnet，结论全是读代码得出；同一份材料还带了一个自称 V3.29.16 的补丁与整包 zip。到货时仓库已经是 3.29.50。

### 一、补丁：不能落地

- 版本号 `3.29.16` 在 12-07 就已被真正的 V3.29.16（清单不再是整批开关、`-y` 覆盖不写默认设置）占用；自检计数写 `167/189`，现状是 `199/221`。
- 14 个文件里 6 个是 CHANGELOG/README/VERSION/CLI/CODE-MAP/QUICKSTART 的版本与计数改动，全部与现状冲突；`git apply --check -p2` 逐块失败（`patch does not apply`），zip 里是 3.29.15 的整棵树。
- 补丁的 P2 方案（清单目录固定在 `<日志目录>\manifests`）也与 V3.29.22 的结论相反：那里已经判定"清单不能跟日志走"，主目录搬到 `%LOCALAPPDATA%\FFmpegBatchEncoder\manifests`。

### 二、逐条核对

| 审阅条目 | 现状态 | 证据 |
|---|---|---|
| P1 旧旁车 + `-ManifestDirectory` → 整批预检拒绝 | **已修，且比补丁彻底** | V3.29.16 把"目标存在但没有清单"从整批 `throw` 降成逐文件 `SKIPPED_UNTRACKED_EXISTING`（`Assert-NoOutputCollision` 只留"两个源写同一个目标"）；读清单走 `Get-ExistingManifestPath`（主目录 → 产物旁 sidecar）；V3.29.17 另给 `-ReplaceUntracked` 一条显式放行 |
| P2 集中清单挂在日志目录下 | **已修，方案不同** | V3.29.22：`ManifestPaths.Resolve`（快照 → `<日志>\manifests` 有存量清单则作升级种子 → `%LOCALAPPDATA%\FFmpegBatchEncoder\manifests`）+ 快照 `ManifestDirectory`，改日志目录不再带走清单 |
| P2 这条功能没有回归用例 | **部分已补** | `Test-Video-Source-Output` 有"集中清单续跑 / 清单目录丢失逐文件跳过"；音频侧有 Run M/N。**旧旁车 + `-ManifestDirectory` 的视频用例确实一直缺**，本版补上 |
| P3 无人值守追加到跑到一半的批次按旧设置落盘 | **仍成立** | `QueueService.Add` 用 `CurrentBatch.Settings`，`UpdateDefaults` 只同步"全部 Pending"的批次；`RunHeadless` 打印的是本次参数 → 计划任务里产物落到旧位置、退出码仍 0。本版修 |
| P3 清单文件名可能超 255、截断可能切代理对 | **长度已封顶，代理对仍会切** | V3.29.16 起产物名 >150 时头尾各留一段，但按 UTF-16 单元切；边界正好落在 emoji 上会写出半个代理对。本版把截断搬进 `Format-ManifestNamePart` 并加边界保护 |
| 无人值守退出码、实例锁、Ctrl+C 两段式、预检崩溃降级 | 审阅判定"没问题" | 与现状一致，未改 |

### 三、本版做了什么

- `Program.HeadlessSettingsMismatch`：当前批次还有 Pending/Running 段、且模式/输出方式/输出根与本次命令不一致 → 打印两边设置、退出码 2、不入队（忽略大小写与末尾分隔符）。全部 Pending 的批次由 `UpdateDefaults` 同步、已结束的批次在下次 `Add` 时归档新建，所以只拦"跑到一半"。
- `lib\Fbe.Common.ps1` 新增 `Format-ManifestNamePart`，视频/音频/图片三处内联截断改为调用；边界落在代理对上时向内让一格（正常情况结果与旧实现逐字相同，已存在的清单名不受影响）。
- `SelfTest` 199→201（两条：跑到一半设置不一致被拦且说明带两边设置、一致/已结束/无批次不拦），`--engines` 221→223。
- `Test-Video-Source-Output`：旧旁车 + `-ManifestDirectory` 二跑 `SKIPPED_EXISTS`、产物字节不变、集中目录不补写；三条 `Format-ManifestNamePart` 断言（头边界、尾边界、纯 ASCII 超长）。

### 四、验证（本机 pwsh 7.6.4 / dotnet 10.0.404 / FFmpeg 2026-11-11）

- `dotnet build -c Release -warnaserror`：0 警告 0 错误。
- `selftest --strict-skip`：201 PASS / 0 FAIL / 0 SKIP。
- `Test-Video-Source-Output.ps1`：通过（含新增三组；日志里 `旧片` 一跑成功、二跑 `SKIPPED_EXISTS` 且集中目录为空）。

### 五、仍未做

- **历史中央目录读取链**（`LegacyManifestDirectories`：主目录换过一次之后，旧位置的清单仍然读不到）随 R3 与契约读取层一起加，当前读取链仍是"主目录 → 产物旁 sidecar"，三引擎一致。
- 审阅建议把"清单丢失"再降级成"静默继续"——这两条已经是逐文件跳过（`SKIPPED_UNTRACKED_EXISTING`，计入 exit 1），不再整批拒绝，不再往下改。

## V3.29.121 复审落地（三项 P2 + 一条验证缺口）

审查来源：外部对 v3.29.120 的静态复审（当前环境缺 pwsh/dotnet，未实跑）。本轮在本机 pwsh 7.6.4 / .NET 10 上复核并修复，结论与处置如下。

| 项 | 审查结论 | 核对与处置 |
|---|---|---|
| P2 采样成绩单写错批次 | 成立 | `StopGpuSampler` 停止后再读 `CurrentBatch`，而停止期间追加任务会归档旧批次、新建当前批次。改为开跑时钉住批次 ID（`_gpuSampleBatchId`），按 ID 在当前批次/历史里找，找不到不写。 |
| P2 节流恢复失败被标成已恢复 | 成立 | `NtResumeProcess` 失败后旧代码清 `Throttling` 并继续，进程可能仍挂起：默认 ~600 秒后被停摆看门狗杀掉，关掉看门狗则永久卡住。改为保留挂起状态 + 每 2 秒重试（最多 5 次），决策抽成 `Get-GpuSuspendResumeAction`，用尽才终止本文件并留诊断。 |
| P2 发布失败丢旧清单 | 成立 | 视频/图片原本"先删旧清单再发布"，失败回滚后产物在、清单没了，续跑判成无主。改为事务备份三件套（备份 → 成功清理 / 失败按"目标是否仍是旧产物"恢复）。音频顺序不同，无此问题，未改。 |
| 温控 × 节流组合验证 | 仍开放 | 两套状态机各自调用挂起/恢复 API，代码允许挂起重叠；本轮不改编码路径，缺口仍在（需 Windows 真机矩阵），已写进 CHANGELOG 的"仍未做"。 |

验证：`dotnet build` 0 错误；`selftest` 271/271；`Test-Gpu-Util-Guard.ps1` 41/41（含真 FFmpeg 端到端）；`Test-Publish-Atomically.ps1` 19/19。

## V3.29.123 重构评估复核与 Phase 0 落地（2026-12-20）

**审查来源**：用户转来的 2026-12-20 报告“ffmpeg-batch-encoder V3.29.122 项目评估与优化重构方案”（基于当天上传的项目快照，静态代码 + 项目记录审查；报告明确声明未在本地重编译复跑）。

**复核方式**：对快照即 HEAD（V3.29.122 工作区）逐条核对行数、测试数、git 提交/标签距离，并在本机（Windows 11 + pwsh 7.6.4 + SDK 10.0.405 + 运行时 11.0.1）复现六个失败测试的 `dotnet build` 失败。

### 逐条核对

| 报告论断 | 核对结果 | 本轮处理 |
|---|---|---|
| 3.1 九个核心文件 1,028–5,134 行、职责混杂 | 成立：`Compress-Video.ps1` 5,076、`Compress-Image.ps1` 2,819、`Compress-Audio.ps1` 1,028、`lib\Fbe.Common.ps1` 780、`QueueService.cs` 1,494、`EngineRunner.cs` 1,421、`Program.cs` 2,201、`QueueTui.cs` 3,015、`SelfTest.cs` 5,134 | Phase 1 方向采纳；视频引擎拆分立任务书 P-005，本轮未动代码结构 |
| 3.2 三引擎未统一生命周期（Plan/Execute/Verify/Publish/Record） | 方向成立；三引擎确有相似但差异明显的发布/验证/清单链 | 采纳"统一契约、保留各自策略、不强行合并"的方向；未动 |
| 3.3 `schemaVersion` 有值但 `engine` 为空仍通过验证 | 成立（`EngineContract.Inspect` 只查版本、不校验 engine） | **已修**（P0-02）：带版本缺/空白/错型 engine → 协议错误；无版本仍走 legacy |
| 3.4 `CurrentBatch` / `RunningSegment` / `SegmentsSnapshot` 暴露可变对象、进度字段在队列锁外更新 | 成立：公开属性直接返回可变实体，`EngineRunner` 在 worker 线程写 `Segment` 字段 | 记录在案，本轮未改（Phase 2）；需配合不可变 `ProgressUpdate` 与统一状态入口 |
| 3.5 `jobObject.Assign` 在 try/finally 之外，异常会漏清理 | 成立 | **已修**（P0-03/P0-05）：启动即进入统一所有权范围，注入 `Assign` 异常自检 |
| 3.6 `Fbe.Common.ps1` 无节制增长、`Measure-Gpu-Counters.ps1` 双用点源污染 | 方向成立（V3.29.122 的 P-003 正是点源默认值吞参数的实例） | 采纳拆 `.psm1` + CLI 包装的方向；Phase 1 一并排期，未动 |
| 4.1 六个测试失败根因是 TFM 由运行时决定 | 成立并复现：`dotnet --list-runtimes` 最高 11.0.1 → 生成 `net11.0` 桩，SDK 10 拒绝编译 | **已修**（P0-01）：公共函数读项目 TFM（net10.0），SDK 不足明确报错；六脚本真正跑到断言，另加 TFM 回归矩阵测试 |
| 4.2 多项真实环境未验证（跨卷/FAT/SMB、HDR、大图、便携包等） | 部分成立：逻辑层与回退缝已有测试；真实卷跨卷与 FAT 此前无真机回归 | **部分关闭**（P0-06）：新增真实卷发布回归，本机 NTFS 跨卷 + FAT32 可移动卷通过；其余全部登记 `docs/ENV-VERIFICATION-MATRIX.md`。实测显示 Win11 FAT32 上 `File.Replace` 实际可用，报告的"FAT 一律回退"假设不成立 |
| 4.3 版本号 3.29.122 与最新标签 v3.29.50 之间有 78 个提交、72 个版本未打标签 | 成立（`git rev-list --count v3.29.50..HEAD` = 78） | 本轮不自动打标签；发布闭环（RC → 流水线 → 便携包验证 → 标签）写入 CHANGELOG"仍未做" |
| 5.1 建议的目录结构（拆 C# 类、拆 `.psm1`、独立测试项目） | 方向采纳 | 作为 Phase 1/2 参考，不一次性搬目录；外部入口/参数/JSON 契约保持兼容 |
| "不从已装 Runtime 推 TFM 而是跟项目/兼容基线"（4.1 建议） | 采纳且验证可行 | 实现为 `Get-FbeProjectTargetFramework` + `Resolve-FbeStubTargetFramework` |

### 仍未做（明确留待后续）

- Phase 1：拆分 `Compress-Video.ps1`（P-005）、图片/音频引擎、`Fbe.Common.ps1` 模块化、`Measure-Gpu-Counters.ps1` 模块 + CLI 包装。
- Phase 2：`QueueService` / `EngineRunner` 内部拆类，`BatchSettings` 适配层，`SelfTest.cs` 纯逻辑迁出；3.4 的并发状态收敛。
- Phase 3：RunReport / Review Bundle 与配置快照（记录最终实际编码器与参数）。
- Phase 4：真实片源质量基准集、AMF CQP 与 x265 CRF 对比、图片内存曲线；资源节流与主动降质分离。
- 真机矩阵：便携包异地 Windows（P0-08）、SMB / exFAT、图片 XMP/IPTC/GainMap、>100MP、长路径/UNC、视频 HDR 真素材、历史目录迁移。

### 验证

- `dotnet build -c Release` 0 警告 0 错误。
- `fbe-queue selftest` 276 PASS / 0 FAIL（原 272 + 4 条新增）；`selftest --engines` 299 PASS / 0 FAIL。
- 原六个失败测试全部通过并运行到断言（日志在 `%TEMP%\fbe-six-tests`；本轮实测耗时仅作记录、不构成耗时承诺：Probe-Timeout 11s、Benchmark-Stall 7s、Source-Hash-Background 11s、Stall-Watchdog 27s、Stderr-Streaming 9s、Verify-Timeout 31s）。
- `Test-Stub-TargetFramework.ps1` 10/10；`Test-Publish-RealVolume.ps1` 10/10（本机 NTFS 跨卷 3 段 + FAT32 5 段 + 卷探测/路径安全 2 段）。
- `Test-Docs-Consistency.ps1` 144/144。
- 全量 `Test-*.ps1` 60/60 OK；`Invoke-Pipeline.ps1 -SkipPublish -WithEngines` 全绿（Build 0 警告 0 错误、SelfTest 核心 276 / 引擎 299、Docs 144、Tests 60 个脚本全 OK）。
## V3.29.124 Phase 1 视频引擎拆分落地（2026-12-20）

**来源**：2026-12-20 评估报告 Phase 1 / `docs/ISSUES.md` P-005；用户在 Phase 0 验收后选择继续 Phase 1（并计划 Phase 2–4）。

**设计取舍**：
- 先用临时目录实测三种装载方式：`. psm1` 找不到命令、`Import-Module` 丢调用方 `$script:`/参数变量、普通 `.ps1` 顶层点源正常（共享脚本作用域）。选定第三种：`lib\video\*.ps1` 纯函数模块 + 入口排序点源。
- 函数体用 AST extent 逐字复制并断言 78 个函数无漏无重、全部顶层、入口剩余 0 个函数定义；不顺手改函数体，不同时改行为。
- 模块不放 `param()`、不放顶层可执行语句（`Test-Video-Module-Split.ps1` 钉住），规避 V3.29.122 点源覆盖引擎参数那类坑。

**落地中发现的连带问题**：
- 文档契约原先只读入口脚本文本/AST，拆分后状态/事件/函数/stage 检查看不到模块 → 合并 `lib\video` 文本与 AST、递归扫 `lib`、行号引用正则允许子目录路径，并同步 docs 里的 8+ 处行号引用。
- 8 个 AST 抽函数测试的 `Get-FunctionText` 只解析单个文件 → 找不到时回退 `lib\video\*.ps1`。
- `Test-Media-Contract.ps1` 的文本/AST 静态契约同样只看入口 → 改为入口+模块合并文本与多文件 AST（`Get-StatusLiterals`、`Get-HashtableKeySets` 支持路径数组），67/67。
- `Test-NativeArgQuoting.ps1` 改合并文本后暴露其静态扫描两处潜伏缺陷（`@("x")` 单表达式数组访问 `.Elements` 在严格模式抛错；`@(..., $var, ...)` 把动态变量当裸路径）→ 一并修正。该测试 10/10。
- 随包发布清单、解压存在性校验同步纳入 `lib\video\*.ps1`。

**验证**：
- 新增 `Test-Video-Module-Split.ps1` 16/16；`Test-Docs-Consistency.ps1` 145/145。
- 行为对照：同一 4 秒 720p 样片，拆分前/后产物字节数 2,345,583 且 SHA-256 同为 `99CDFE50…3DB10`；清单仅两个时间戳字段不同。
- 全量回归：`Invoke-Pipeline.ps1 -SkipPublish -WithEngines` 全绿（Build 0 警告 0 错误、核心 276、含引擎 299、文档契约 145、`Test-*.ps1` 61/61 OK）。

**仍未做**：P-005 其余（图片/音频/Fbe.Common/Measure-Gpu-Counters）与 Phase 2–4，见 CHANGELOG V3.29.124 与 `docs/ISSUES.md` P-005 进度段。
## V3.29.125 Phase 1 其余引擎/公共库拆分落地（2026-12-20）

**来源**：2026-12-20 评估报告 Phase 1 / `docs/ISSUES.md` P-005；延续 V3.29.124 视频引擎拆分。

**落地**：
- `Compress-Image.ps1` 2,819→1,165 行，50 个函数逐字搬入 `lib\image\*.ps1` 11 个模块（原 `try` 块内 21 个嵌套函数一并移出到顶层）；`Compress-Audio.ps1` 1,028→526 行，24 个函数到 `lib\audio\*.ps1` 6 个模块；`Measure-Gpu-Counters.ps1` 963→406 行，14 个顶层函数到 `lib\gpu\*.ps1` 2 个模块（`Get-ColumnStats` 保留 `Get-GpuRunStatistics` 体内嵌套）；`lib\Fbe.Common.ps1` 782→42 行兼容入口，25 个函数到 `lib\common\*.ps1` 6 个模块。
- 入口顶层排序点源；发现并修正公共库点源目录初版误写 `lib\common`（Fbe.Common.ps1 位于 `lib` 下，应为相对 lib 的 `common`）——由 `Test-Common-Module-Split.ps1` 钉住。
- 测试适配：`Test-Engine-PathLogic.ps1`、`Test-Gpu-Counters.ps1`、`Test-ConvertTo-UtcTicks.ps1`、`Test-Publish-Atomically.ps1`、`Test-Thumbnail.ps1`、`Test-Hdr-And-Hardware.ps1`、`Test-Media-Contract.ps1`；`docs/ARCHITECTURE-V3.30.md` 6 处行号引用改指新模块。
- 随包发布：`Publish-Queue.ps1` / `Test-Publish-Bundle.ps1` / `Verify-Bundle-OnNewMachine.ps1` 覆盖 `lib\video|image|audio|gpu|common\*.ps1`（目录缺失或为空抛错）。
- 首批全量流水线只有 `Test-Image-Regression.ps1` 失败（35/41）：`Invoke-ImageWorkerBatch` 搬进 `lib\image\ImageWorker.ps1` 后 `$PSCommandPath`/`$PSScriptRoot` 指向模块文件，worker 被拉成模块脚本而非入口，并发分片全部失败。改为回推入口 `Compress-Image.ps1` 并回到入口目录为工作目录，重跑 41/41 通过。

**验证**：
- 新增 `Test-Image-Module-Split.ps1` 14/14、`Test-Audio-Module-Split.ps1` 14/14、`Test-Gpu-Module-Split.ps1` 14/14、`Test-Common-Module-Split.ps1` 15/15；`Test-Docs-Consistency.ps1` 149/149。
- 行为对照：1 秒 440Hz WAV → `clip.archive.flac` 20,440 字节、SHA-256 `C6B44FB9…E99765` 前后相同；640×480 带噪 PNG → `noisy.png` 554,956 字节、SHA-256 `CA38AC55…6267D8` 前后相同。
- 全量回归：`Invoke-Pipeline.ps1 -SkipPublish -WithEngines` 全绿（Build 0 警告 0 错误、核心 276、含引擎 299、文档契约 149、`Test-*.ps1` 65/65 OK）。

**仍未做**：评估报告 Phase 2–4，见 CHANGELOG V3.29.125 与 `docs/ISSUES.md` P-005 进度段。
## V3.29.126 Phase 2 队列系统内部拆分与 3.4 并发状态收敛落地（2026-12-21）

**来源**：2026-12-20 评估报告 Phase 2 / `docs/ISSUES.md` P-005；评估 3.4 原文要求"不可变 `ProgressUpdate` 与统一状态入口"。

**落地**：
- `QueueService.cs` 1,494→320 行，按职责拆出 `QueueService.Lifecycle.cs`（510）/ `.Gpu.cs`（121）/ `.Worker.cs`（195）/ `.Outcome.cs`（283）/ `.Progress.cs`（98）5 个 partial；原有 `Intake.cs` / `Settings.cs` 不动，状态字段与 `_gate` 仍只在 `QueueService`。
- `EngineRunner.cs` 1,421→628 行，拆出 `BatchSettingsEngineAdapter.cs`、`EngineArgumentBuilder.cs`、`EngineProgress.cs`、`EngineResultReader.cs`、`EngineProcessSupervisor.cs`；SelfTest / Preflight 依赖的兼容转发入口保留。
- `SelfTest.cs` 5,263 行拆为 6 个 `partial` 文件（入口与共享设施 / Core / Runtime / Storage / Engine / Gpu），检查调用顺序与核心 276 / `--engines` 299 计数不变。
- 评估 3.4：`CurrentBatch` / `Defaults` / `RunningSegment` / `SegmentsSnapshot` / `History` 公开入口全部返回深拷副本，新增 internal `LiveCurrentBatch` / `LiveDefaults` 仅自检注入使用；`EngineRunner.RunAsync` 增加 `progressSync`，`QueueService.Worker` 传 `_gate` 锁包装，引擎逐行进度解析（`EngineProgressUpdate.ApplyToGroup`）与 `OnGroupProgress` 全部收进队列锁内；`SelfTest` 中设置同步、镜像根追加、重试清理、视图快照四处活引用断言改走 internal live 访问器。
- 契约与文档适配：`Test-Docs-Consistency.ps1` 的 stage 对账同时扫描 `EngineRunner.cs` 与 `EngineProgress.cs`（接受 `Stage` 属性）；`Test-Media-Contract.ps1` 的「队列按 job 指定引擎日志目录」改为合并读取 `EngineRunner.cs` + `EngineArgumentBuilder.cs`；`CODE-MAP.md` 补齐 15 个新源码条目并更新职责表；`ARCHITECTURE-V3.30.md` 更新 §0 / §4.2 / 3 处行号引用；VERSION / README / CHANGELOG / 各适用基线同步到 V3.29.126。

**验证**：
- `dotnet build` 0 警告 0 错误；`selftest --strict-skip` 276 PASS / 0 FAIL / 0 SKIP；`selftest --engines` 299 PASS / 0 FAIL / 0 SKIP；`Test-Docs-Consistency.ps1` 149/149。
- 定向回归全过：`Test-Queue-Machine-Interface.ps1` 38/38、`Test-Fault-Injection.ps1` 15/15（2 项标注未覆盖）、`Test-Queue-History.ps1` 14/14、`Test-Engine-Contract.ps1` 42/42、`Test-Media-Contract.ps1` 67/67、`Test-NativeArgQuoting.ps1` 10/10、`Test-Engine-PathLogic.ps1` 12 项、`Test-Stability-Bounds.ps1` 12/12。
- 全量流水线：`Invoke-Pipeline.ps1 -SkipPublish -WithEngines -KeepGoing`（日志 `%TEMP%\fbe-pipeline-v329126b`）全绿——Environment / Build（0 警告 0 错误）/ SelfTest（299 PASS / 0 FAIL）/ Docs（149 PASS）/ Tests（65/65）均 OK；首次全量仅 `Test-Media-Contract.ps1` 的日志目录静态条因 `-LogDirectory` 搬进 `EngineArgumentBuilder.cs` 未扫描到，已改为合并读取两份源码（67/67），复跑全绿。

**仍未做**：评估报告 Phase 3–4，见 CHANGELOG V3.29.126 与 `docs/ISSUES.md` P-005 进度段。

## V3.29.127 Phase 3 批次复盘报告 RunReport / Review Bundle / 配置快照落地（2026-12-21）

**来源**：2026-12-20 评估报告 Phase 3（`docs/OUTPUT-AND-REVIEW-ARTIFACTS.md`、`docs/PRD-V3.23.0-MEDIA-QUEUE.md` §6.3–6.5）与 Phase 4 可代码化部分（资源节流 vs 主动降质分离）。

**落地**：
- 新增 `queue/src/Fbe.Queue.Core/RunReport.cs`：`RunReportWriter.Write` 原子写 `run-summary.json` / `run-summary.md` / `jobs.csv`（规范 45 列）/ `events.jsonl`（统一 `timestampUtc`/`runId`/`queueId`/`jobId`/`mediaKind`/`event`/`data` 信封，合成 job-* 生命周期事件并归一化队列事件流，丢弃非本批 job 的事件）/ `environment.json` / `settings-snapshot.json` / `engine-versions.json`，复制 `logs/<jobId>/` 与 `manifests/`；不复制媒体。摘要含计数（完成不含跳过）、按媒体类型字节/节省/压缩比、最差/最大收益、变大项、低收益跳过项、错误 Top N、视频平均/中位 FPS 与实时倍速、验证级别分布、GPU 采样摘要。
- 配置快照：`settings-snapshot.json` 记录请求设置、`configurationSignature`（排除 `OutputMode`/`OutputRoot`/`OutputRoots`/`MirrorRoot` 后按属性名排序的 SHA-256，换报告或输出位置不改签名）与逐任务 `effectiveParameters`（从视频/图片 sidecar manifest 解析 `actualEncoder`、`rateControl`、`effectiveCrf`/`amfQuality`、`amfQpI`、`amfQpP`、`preset`、`profile`、`outputCodec`、`outputPixelFormat`、`bitDepth`、`ffmpegVersion`、`vipsVersion`、`imagePolicyVersion`、`audioPolicyVersion`、`encoderParamHash`、`validationLevel`，缺失回退段字段）。
- Review Bundle：`ReviewBundleExporter.Export(reportDir, zipPath, sanitizePaths)` 用 `ZipArchive` 打包（排除 `.zip`/`.tmp` 与媒体扩展名）；`--sanitize` 对 JSON/JSONL 递归、对 CSV/Markdown/日志/清单做绝对路径替换（`<abs>/<文件名>`）并正则兜底，自检断言不含盘符路径与本机临时根目录。
- 队列接入：新增 `QueueService.Reports.cs`（`GenerateReport` / `ExportReviewBundle` / `TryWriteRunReportBestEffort`）；`WorkerIterationAsync` 在 `StopGpuSampler("batch-done")` 后 best-effort 自动生成，`CancelBatch` 在无活动段时生成，失败只记 `run-report-failed` 事件；默认报告根是状态目录同级 `Reports`，`AppVersion` 由 `Program` 注入。
- CLI/TUI：`Program` 加 `report` / `bundle` 命令、`--report-dir`、`--sanitize`（`--out` 可给 zip 或目录），`report` / `bundle` 归入只读命令；`QueueTui` 加 `Ctrl+B`（`IsReportBundleShortcut`）导出复盘包并推消息。
- Phase 4 部分：报告扫描引擎事件日志，把温控/GPU 占空比节流事件计入 `resources.throttling`，把 `gpu-util-downshift` / `low-gain-retry` 计入 `resources.qualityReduction`；真实片源质量基准集、AMF CQP vs x265 CRF 对照、图片内存曲线仍留在 `docs/ENV-VERIFICATION-MATRIX.md` 待真实素材/真机。
- 自检与文档：新增 `SelfTest.Report.cs` 9 项，`CoreCheckCount` 276→285、`EngineCheckCount` 299→308；`OUTPUT-AND-REVIEW-ARTIFACTS.md`、PRD §0、ARCHITECTURE §0/§4.2、CODE-MAP、queue/README、CLI-AND-TUI-USAGE、VERSION、README、CHANGELOG、ISSUES、PROJECT-PLAN、REVIEW-HISTORY、ENV-VERIFICATION-MATRIX 同步 V3.29.127。

**验证**：`dotnet build` 0 警告 0 错误；`selftest --strict-skip` 285 PASS / 0 FAIL / 0 SKIP；`selftest --engines` 308 PASS / 0 FAIL / 0 SKIP；`Test-Docs-Consistency.ps1` 149/149；全量流水线（`Invoke-Pipeline.ps1 -SkipPublish -WithEngines -KeepGoing`，日志 `%TEMP%\fbe-pipeline-v329127b`）64/65 通过，唯一 `Test-Publish-Bundle.ps1` 失败是解压目录同名 `bundle` 目录把 `bundle` 命令吃成入队路径；已在 `Program.Parse` 让 `report` / `bundle` 显式命令优先于路径判定，修复后单独复跑 `Test-Publish-Bundle.ps1` 全绿（退出码 0）。

**仍未做**：Phase 4 真实素材质量基准/真机矩阵项；`ReportLocation` 的 SourceRoot 模式与持久化配置。

## V3.29.128 评审批次 1：RunReport / Review Bundle 加固（2026-12-23）

**来源**：2026-12-22 对 V3.29.127 报告链路的代码评审（1 P1 / 6 P2 / 12 P3）与 2026-12-23 复核（全部成立、零撤回；原 P3-2 报告目录不清理升级为 P2-7，P2-2 扩展到非 AMF 行也填 QpI/QpP，新增 P3-13~P3-15）。本次执行批次 1（V3.29.128）。

**落地**：
- **P1-1 脱敏**：`ReviewBundleExporter` 扫描正则覆盖 `C:/...` 正斜杠盘符路径（带字母数字前界）与 `file:///C:/...`，JSON 字符串内嵌绝对路径同样收集替换；`SanitizeString` 末尾新增 `RedactHostAndUser`：本机 `Environment.MachineName`（长度 ≥3，字母数字边界）→ `<host>`，`\Users\<本机用户名>\` 路径段 → `\Users\<user>\`。
- **P2-1 未完成批次事件**：`BuildEventsJsonl` 只要批次还有活动段（Pending/Running，`HasActiveSegments()`）就不设事件窗口上界；仅全部段到终态时取最后 `FinishedUtc + 5s`。同时修复无 `finish` 时 `DateTime.MaxValue.AddSeconds(5)` 溢出吞事件，以及"部分段已完成、后续段仍在跑/仍可追加"时按已完成段提前收口丢掉后续 `add`/`segment-finish` 事件（2026-12-23 对本次提交复核时补修）；自检未完成批次用例扩为"一段 Completed + 一段 Pending + 晚到 add 事件"。
- **P2-2 / P2-3 质量列与验证级别**：`ReadManifest` 仅在 `rateControl` 为 `CQP`（忽略大小写）时读 `amfQpI/amfQpP` 为 `QpI/QpP` 并让 `QualityTarget` 取 `amfQpI`，非 CQP 行 `QpI/QpP` 留空、`QualityTarget` 走 `effectiveCrf/quality/...`；`BuildJobRow` 删除 QpI/QpP 向批次设置的回退；视频清单验证级别改按顶层 `structureVerified/fullDecodeVerified/decodeVerifySkipped` 推导 `STRUCTURE_ONLY/FULL_DECODE`（`validationVersion` 是数字，不再走 String 分支）。
- **P2-4 统计口径**：`BuildJobRow` 统一 `isSkipped`（`segment.IsSkipped` / `SKIPPED*` / `State=Skipped`），跳过或缺字节时 `SavedBytes/ReductionPercent/CompressionRatio` 为空；`bytes` 汇总、`bestGain`/`worstGain`/`largerThanSource` 排除跳过项；`bytesByKind[kind]` 增 `skipped` 计数；Markdown 体积段写明口径、显示 `跳过 N`，新增 `Mdy` 用 invariant 格式化并转义 `|`/换行。
- **P2-5 CSV BOM**：`WriteFile` 对 `.csv` 使用 `UTF8Encoding(true)`（带 BOM），其余文件保持无 BOM；临时文件名加 GUID 后缀。
- **P2-7 重生成清理与日志作用域**：`Write` 开头重建 `reportDir/logs`、`reportDir/manifests`（删除失败仅 warning）；`CopyLogs` 收集本次实际拷贝文件，`ClassifyResourceEvents` 只扫这些文件；`CopyManifests` 同名副本冲突时按 `-2/-3` 加后缀。
- **P3-1 顺手项**：`QueueService.Worker` 的自动报告移到 `AppendEvent("segment-finish", ...)` 之后；`BuildEngineVersionsDocument`、`QueueElapsedSeconds`、`BuildJobRow` 去掉未用参数。
- **自检与文档**：`SelfTest.Report.cs` 9→13 项（夹具换真实视频清单字段；新增 CRF 质量列/验证级别、跳过项统计、重生成清理与 BOM、未完成批次事件 4 项；脱敏断言扩到正斜杠/`file:///`/机器名/用户名段）；`CoreCheckCount` 285→289、`EngineCheckCount` 308→312；`OUTPUT-AND-REVIEW-ARTIFACTS.md`、`CLI-AND-TUI-USAGE.md`、`queue/README.md`、`CODE-MAP.md`、`ARCHITECTURE-V3.30.md`、`QUICKSTART.md`、`README.md`、`VERSION.txt`、`PROJECT-PLAN.md`、`ENV-VERIFICATION-MATRIX.md`、`PRD-V3.23.0-MEDIA-QUEUE.md`、`ISSUES.md` 同步 V3.29.128。

**验证**：`dotnet build` 0 警告 0 错误；`selftest --strict-skip` 289 PASS / 0 FAIL / 0 SKIP；`selftest --engines` 312 PASS / 0 FAIL / 0 SKIP；`Test-Docs-Consistency.ps1` 149/149。

**待办更新**：批次 2（P2-6）与批次 3（P3-3~P3-15）已在 V3.29.128 内处理（流式导出/后台报告/并发探测；conflict 计数、cancelled 不进 errors、events 排序+轮转、CSV 防注入、SafeRunId、签名去 VipsPath、CLI 选项按命令校验、LogPath 去绝对回退、sourceFps/音频 ffmpegVersion、质量列统一）；`ReportLocation` 的 SourceRoot/持久化配置已于 V3.29.129 交付；仍未做：Phase 4 真实素材/真机项。

## V3.29.130 性能优化与资源预算：外部性能评审复核与落地（2026-12-24）

**来源**：2026-12-24 外部性能评审报告 FFmpeg Batch Encoder V3.29.128 性能优化与 Code Review（2026-12-24）（P1 三条：CPU 线程预算分散、完整解码验证无线程上限、预估采样默认开启；P2 四条：GPU 监控轮询、默认 SHA-256 指纹、图片多阶段中间文件、低收益自动重试；P3 两条：队列默认 ChunkSize、进度轮询与队列锁耦合）。

**复核结论**：在仓库 main `d13d07a`（V3.29.128 + V3.29.129）逐条对源码核实——原报告 10 条问题全部成立，但 3 条建议需修正、并补 5 条遗漏：

- 修正 1（F-01 档位表）：原表 Quiet 8+4+2=14、Balanced 8+6+4=18、Throughput 12+6+4=22 超出 16 核，不是预算；验证与编码互斥不应相加；`X265Pools` 进了 `encoderParamHash`（`VideoFingerprint.ps1`、`VideoVerify.ps1`），默认 8→12 会让存量 x265 归档判 `SKIPPED_STALE_EXISTING`。故只推导不进指纹的解码/滤镜/验证线程，`X265Pools` 默认保持 8。
- 修正 2（F-03 预估采样）：引擎已有 `-EstimateSampleSeconds`（0 = 关）与 `-EstimateSamplePoints`（1..5），无需新枚举三档；真缺口是队列配置与命令行完全不透传这两个参数。
- 修正 3（F-05 哈希缓存）：path + size + mtime 键抓不到同大小同 mtime 替换，与哈希模式威胁模型冲突（等价退回 metadata 判定），且 manifest 本身已承担缓存职责——不实现，只保留"不要直接取消 SHA-256"的结论。
- 遗漏 N-1：同 pools 指纹（并入修正 1）。N-2（真 bug）：`VideoVerify.ps1` 的 `Test-ExistingOutput` 用了尚未赋值的 `$duration`，既有产物解码验证超时恒 120s。N-3：GPU 采样器只在循环顶部看哨兵、整段 `Start-Sleep`，只把间隔 2→5s 不改休眠会让 `StopWaitSeconds=12` 超时转 Kill 丢 summary。N-4：队列无采样字段（并入修正 2）。N-5：采样另有每编码器每批 2 次启动开销探针且每窗走完整后缀，本批不动，只在文档与报告写明成本上限。

**落地（S1~S4）**：

- **S4 GPU 旁路采样器降载**：`GpuSamplerHost.IntervalSeconds` 2→5（源码文档载明通配计数器单次查询约 2s，原间隔等于无休眠连打）；`StopWaitSeconds` 保持 12；`Measure-Gpu-Counters.ps1` 的 `Start-Sleep` 改为 ≤250ms 分片循环，每片检查 `$StopFilePath`，命中即 `followReason="stop-file"` 收尾写汇总；帮助与 docs 文案"每 2 秒"→"每 5 秒"。
- **S2 线程预算**：`lib/video/VideoPolicy.ps1` 新增纯函数 `Get-VideoThreadBudgetPlan`（`$budget = clamp(cores - pools - 1, 4, 16)`；`decoder = clamp(round(budget*0.6), 2, 8)`；`filter = clamp(budget - decoder, 2, 8)`）。16 核 pools=8 → budget 7 → 解码 4 / 滤镜 3；8 核 2/2、12 核 2/2、24 核 8/7、32 核 8/8。
- **S1 验证线程上限 + 超时修复**：`Compress-Video.ps1` 新增 `-VerifyThreads`（默认 -1 → max(2, min(4, ⌈核数/4⌉))；≤0 → 不传参交 FFmpeg 默认）；`lib/video/VideoProbe.ps1` 新增 `Get-DecodeVerifyThreadArgs`，接线到 `Test-StrictDecode`、`VideoVerify.ps1` 的 `Test-OutputMatchesPlan` / `Test-ExistingOutput`、`VideoThumbnail.ps1` 的 `Test-ThumbnailImage`（`-threads` 在 `-i` 之前）；清单 `verifyThreads`、summary、`batch-start` 事件、`Run-NightBatch.ps1` 透传同步；`Test-ExistingOutput` 的 `-DurationSeconds` 改用 `$existingDuration`，修复既有产物验证超时恒 120s。
- **S3 队列透传预估采样**：`Models.cs` 新增 `VideoEstimateSampleSeconds`（默认 8）与 `VideoEstimateSamplePoints`（默认 3）；`BatchSettingsEngineAdapter.AppendVideoArguments` 仅在偏离默认时派发（秒钳 0..60，点数钳 1..5，0 秒不派发点数）；TUI `F10` 新增第 12 项「预估采样」（关 / 快 8s×1 / 准 8s×3），日志目录、关闭项顺延 13 / 14；`SelfTest.Runtime.cs` 新增 5 条断言（默认不派发、0 秒只派发 0、8/1 只派发点数 1、越界 99/9 钳成 60/3）。
- **S5 观察项**：图片阶段中间文件早删、低收益重试文档配方、队列进度锁拆分与轮询降频于同日追加落地（见下「S5 追加」）；哈希缓存不实现；图片 anchor top-K 与 `-LowGainRetries 0` 真实素材评估留待后续；低收益自动重试默认行为不变。

**验证（本机 pwsh 7.6.4 / .NET SDK 10.0.405 / ffmpeg + vips）**：

- `dotnet build queue\src\Fbe.Tui\Fbe.Tui.csproj -c Release -warnaserror`：0 警告 0 错误。
- `fbe-queue selftest --strict-skip`：**294 PASS / 0 FAIL / 0 SKIP**；`fbe-queue selftest --engines --strict-skip`：**317 PASS / 0 FAIL / 0 SKIP**。
- `Test-Docs-Consistency.ps1`：**149/149**；`Test-Media-Contract.ps1`：**69/69**（WARN 0）；`Test-Video-Module-Split.ps1`：16/16；`Test-Verify-Timeout.ps1`：10 断言 exit 0；`Test-Estimate-Sampling.ps1`：42 断言 exit 0；`Test-Gpu-Counters.ps1`：144 断言 exit 0；`Test-Queue-Machine-Interface.ps1`：38/38；`Test-Regression.ps1`（真实 ffmpeg 端到端）：137 断言全通过。
- 未重跑：其余 `Test-*.ps1`（图片/音频/发布包类，本批未触及对应源码路径）；真实素材质量/功耗/GPU 负载 A/B 需目标机 16 核以上素材验证，见复核报告验证矩阵。

**S5 追加（同日）**：

- **图片阶段文件早删**：`lib/image/ImageWorker.ps1` 的 autorot / flatten / thumbnail 成功后，确认新 `.v` 存在且上一阶段不是源文件再删上一阶段文件；`$stages` 保留供异常/收尾清理。`Test-Image-Module-Split.ps1` 14/14、`Test-Image-Timeout.ps1` 8/8、`Test-Image-Metadata.ps1` 11/11、`Test-Image-Regression.ps1` 41/41。
- **队列进度锁拆分 + 降频**：`EngineRunner.ReadProgress` 文件读取 / 切行 / `EngineProgressUpdate.TryParse` 移出锁外，`progressSync` 锁内只做 `ApplyToGroup` + `onProgress`；`internal static` 重载签名与截断重读 / 半行 remainder / 协议错误语义不变；轮询 200ms→400ms；`SelfTest.Storage.cs` 新增「进度锁」断言（`CoreCheckCount` 293→294、`EngineCheckCount` 316→317）。
- **文档配方**：`README.md` 新增「可选：资源优先配方（V3.29.130）」；`queue/README.md` 知识库条目补 `VideoLowGainRetries=0` / `VideoEstimateSampleSeconds=0` 与 400 ms 轮询说明。
- **仍未做**：图片 anchor top-K 探测（留到 100MP / 多 Worker 真机测量）；真实素材的 `-LowGainRetries 0` 收益损失评估。

**仍未做**：图片 anchor top-K 与 -LowGainRetries 0 真实素材评估；真实 100MP 图片与多 Worker 峰值曲线；`-LowGainRetries 0` 的真实素材收益损失评估；`X265Pools` 若未来要进预算须先解耦指纹（改默认值或版本化指纹）。

**复核待办收尾（P3-2 / P3-3，2026-12-24 追加）**：

- **P3-2 线程日志单侧自动文案**：`Compress-Video.ps1` 的 `$threadBudgetNote` 按自动侧分三种：双侧自动「（自动:预算N=d+f）」；仅解码自动「（自动:预算N，仅解码=d；滤镜为显式值）」；仅滤镜自动「（自动:预算N，仅滤镜=f；解码为显式值）」。未自动一侧可能是固定值或 0（交给 FFmpeg 全核），不再被预算推导值冒充实测口径；不改任何传给 FFmpeg 的参数。`Test-Media-Contract.ps1` 的 `$threadAutoLog` 断言同步要求「仅解码=/仅滤镜=」标注存在（69 项不变），`docs/CODE-MAP.md` 参数表备注同步。
- **P3-3 F10 低收益重试补 3 次档**：`QueueTui.cs` 的 `set-retry` 选择器由 3 项扩为 4 项（0 / 1 / 2 / 3 次），回显 `Math.Clamp(..., 0, 3)`，`set-retry` 接受 `index 0..3`；与引擎 `-LowGainRetries` `ValidateRange(0,3)` 及 README/queue README「0~3」一致。
- **验证**：Release 构建 0 警告 0 错误；`selftest --strict-skip` 294 PASS；`Test-Docs-Consistency.ps1` 149/149；`Test-Media-Contract.ps1` 69/69；`Test-Queue-Machine-Interface.ps1` 38/38；`Test-Queue-History.ps1` 14/14；`Test-Video-Module-Split.ps1` 16/16。

## V3.29.131 性能评审复核：看门狗时间片、取消响应与源文件读锁（2026-12-24）

**来源**：2026-12-24 外部性能评审报告（基于 V3.29.128 源码；在 Linux / ffmpeg 6.1.1 / 单核上复刻进度读取循环，实测 `-stats_period` 默认 1 秒时旧 `while (-not $readTask.Wait(1000))` 分支进入次数随每块处理耗时在 26/23/0/0 间跳变）。

**复核结论**：P0（编码中 `-ThermalWatchdog` / `-GpuUtilObserve` / `-GpuUtilWatchdog` 及依赖越线计数的自动降档可能不执行）成立；P1-1（完整解码校验与既有产物验证未传 `-PollCancel`、预估采样 `-Quiet` 不检查取消）成立；P1-2（校验解码线程）已由 V3.29.130 `-VerifyThreads` / `Get-DecodeVerifyThreadArgs` 落地；P1-3（默认 hash 模式源文件读两遍）成立。补充发现：`-Quiet` 调用原来同样会武装看门狗，应一并补条件；源文件若已被其他程序以写权限打开，读锁拿不到且后台哈希本身也会共享冲突，现有语义按 `FAILED` 收口（不会"退回双读并成功"）。P2（短片降采样点、编码/校验重叠、队列与引擎 GPU 采样去重）留观察。

**落地**：

- **P0 读循环**：`lib/video/VideoEncoder.ps1` 的 `Invoke-FfmpegWithProgress` 改为 `$readTask.Wait(250)` 时间片循环；每片执行队列取消、温控、GPU 采样与停摆判定（停摆在无新行的时间片），两个采样本有 `NextSampleUtc` 节流；`-ThermalWatchdog` 与 `-GpuUtilObserve/-GpuUtilWatchdog` 武装条件补 `-not $Quiet`。
- **P1-1 取消**：`VideoProbe.ps1` `Invoke-LoggedNative` 新增 `-PollCancel` 并返回 `Cancelled`，`Test-StrictDecode` 接线；`VideoVerify.ps1` 的 `Test-OutputMatchesPlan`（完整解码、归因、音频兜底）与 `Test-ExistingOutput` 接线并在取消时返回 `Cancelled=$true`（事件 `decode-verify-cancelled` / `existing-decode-verify-cancelled`，不进失败归因）；`VideoRunner.ps1` 取消后记 `queue-cancelled` 收口，`Invoke-FfmpegSampleEstimate` / `Measure-EstimateStartupOverhead` 与 AMF 预估回退分支检测队列取消。
- **P1-3 源文件读锁**：`VideoRunner.ps1` 在 hash 模式且无缓存指纹时以 `FileShare.Read` 打开源文件并持有至发布结束（`source-lock-acquired` / WARN `source-lock-unavailable`，`finally` 释放）；`VideoOutput.ps1` `Publish-Output` 新增 `-SourceLockHeld`，为真且 `SourceSha256` 非空时跳过二次重读（`publish-source-rehash-skipped`），否则照旧重读。
- **测试与文档**：新增 `Test-Watchdog-Cancel-Lock.ps1` 45 项（慢进度桩探针计数 ≥5、`-Quiet` 武装、结构断言、三类取消 0.5 秒收口/exit 90/ABORTED/无残留、源读锁生效与写占用回退）；`Test-Thumbnail.ps1` 补 `Get-DecodeVerifyThreadArgs` 装载；`Test-Docs-Consistency.ps1` 登记新测试；README / CODE-MAP / ARCHITECTURE（65→66 个测试脚本） / CHANGELOG / VERSION / 本文同步。既有 `Test-Verify-Timeout`、`Test-Source-Hash-Background`、`Test-Thermal-Guard`、`Test-Gpu-Util-Guard`、`Test-Publish-Atomically`、`Test-Estimate-Sampling`、`Test-Media-Contract` 等回归通过。

**仍未做**：P2-1 短片预估采样降档/历史吞吐量估时、P2-2 编码与校验重叠（需先统计校验耗时占比）、P2-3 队列与引擎 GPU 采样二选一；校验线程 4/8/自动三档在 13400F 的实测对比；本次未新增 Windows 真机矩阵项。

## V3.29.132 P2 可代码化项：短片采样降档、校验耗时统计与 GPU 采样互斥（2026-12-24）

**来源**：用户要求处理 V3.29.131 复核对留下的 P2 项，并在范围澄清中选择「本轮 P2 可代码化项」。

**落地**：

- **P2-1 短片预估采样降档 + 历史吞吐量**：`lib/video/VideoEncoder.ps1` 的 `Get-EstimateSampleOffsets` 增加 `-ShortClipThresholdSeconds`（默认 600 秒），时长低于 600 秒且有效点数大于 1 时固定降为 1 点并返回 `ShortClipCapped`；`Invoke-FfmpegSampleEstimate` 的 empty/cancelled/failed/success 返回对象补齐该字段。`lib/video/VideoRunner.ps1` 在首批完成有 `EncodedSecondsTotal / EncodedSourceBytesTotal` 后改用历史吞吐量估算队列 ETA（`throughputSource=history|sample`），`encode-time-estimate` 事件与 AMF 回退事件补 `shortClipCapped` / `throughputSource` / `queueThroughputBytesPerSecond`。
- **P2-2 校验耗时占比统计（重叠流水前置）**：`VideoRunner.ps1` 用 `Stopwatch` 包住 `Test-OutputMatchesPlan`，写 DEBUG 事件 `validation-timing`（`verifySeconds` / `encodeSeconds` / `verifySharePercent`），manifest 补 `verifySeconds` / `verifySharePercent`，`file-success` 事件同步；`Compress-Video.ps1` 汇总 `totalVerifySeconds` / `verifySharePercent` 到 summary 与 `batch-finish`，不新增 CSV 列（保持 45 列契约）。
- **P2-3 队列/引擎 GPU 采样互斥**：`BatchSettingsEngineAdapter` 新增 `IsPureGpuObserve` / `RequiresEngineGpuControlSampling`；`EngineArgumentBuilder` 与 `EngineRunner` 支持 `suppressPureGpuObserve`（队列侧采样活跃且仅纯观测时不派发 `-GpuUtilObserve`）；`QueueService.Gpu.cs` 在引擎控制采样（watchdog/downshift）批次跳过队列侧采样器、纯观测队列采样时提示引擎不再派发 observe，`StopGpuSampler` 复位状态。
- **测试与文档**：`Test-Estimate-Sampling.ps1` 改短片断言并扩到 43 项；`Test-Media-Contract.ps1` 增加校验耗时统计链路静态契约到 70 项；`SelfTest.Runtime.cs` 新增 GPU 采样互斥 2 项，`SelfTest.cs` 计数核心 296 / 含引擎 319；README、queue README、CODE-MAP、QUICKSTART、ARCHITECTURE、CLI 文档、VERSION、CHANGELOG 同步。
- **实测补充（校验线程三档）**：在 DESKTOP-QNJBKK8（i5-13400F / 16 逻辑核）上用 60 秒 4K HEVC Main10 合成样片按 `VideoVerify.ps1` 完整解码命令各跑 3 轮：自动（`-1` → 4 线程）13.38 s / 47.67 CPU·s / 377.6 MB，固定 4 线程 13.45 s / 48.30 CPU·s / 377.7 MB，固定 8 线程 9.82 s / 61.91 CPU·s / 554.0 MB，FFmpeg 默认全核（`-VerifyThreads 0`）9.06 s / 70.53 CPU·s / 849.6 MB；数据与复现命令写入 `docs/ENV-VERIFICATION-MATRIX.md` §3.1。
- **实测补充（源文件读锁 NTFS/SMB）**：同一套 45 项回归在本机 NTFS 临时目录 45/45 PASS（36.6 s），在 `net use X: \\127.0.0.1\C$` 映射的 SMB 环回共享 45/45 PASS（51.8 s）；C1 写/删/改名被共享冲突拦截、发布跳过二次哈希、结束释放，C2 源被写占用时记 `source-lock-unavailable` 且无残留；独立 FileShare 探针两边语义一致。结果回填 `docs/ENV-VERIFICATION-MATRIX.md` §3.2，真实远端共享断链/重连仍待验。
- **实测补充（100MP 大图与多 Worker 内存曲线）**：用 `vips 8.18.8` 合成 48MP RGB（8000×6000，3-band）、108MP RGB（12000×9000，3-band）、108MP 灰度（12000×9000，1-band）JPEG 各 8 张，在 DESKTOP-QNJBKK8（i5-13400F / 16 逻辑核 / 32 GB，空闲约 10.1–10.4 GB）用 `Compress-Image.ps1 -Profile photo -Quality 70 -MinGainPercent 0 -MaxWorkers N` 实测并把每 ~10 ms 采样的进程树峰值写成 §3.3：48MP RGB 有效 1/2/3 worker 整树 251.3/531.6/621.1–674.5 MB；108MP RGB 有效 1 worker 306.1 MB（请求 4 被 2.51 GB 估算钳到 1），8/8 SUCCESS + FULL_DECODE；108MP 灰度有效 1/2/4/5 worker 233.3/503.5/741.4/967.3 MB，单 worker 增量约 150–185 MB。当前公式（像素×通道×样本×8 + 96 MB）对 JPEG 流式路径明显保守（公式 48MP 1.17 GB、108MP RGB 2.51 GB、108MP 灰度 0.90 GB/worker），本轮不改公式，TIFF/PNG/旋转缩放等路径留待补测后再决定是否校准；验证矩阵第 28/30 行改为已验（V3.29.132）。

**仍未做**：编码与校验重叠流水线实现（本轮实测 AMF 占比 52.8% 已过阈值，待用户确认是否按单槽位方案立项）；真实远端 SMB 共享断链/重连及 Replace 回退；超过 100MP 的非 JPEG 路径（TIFF/PNG/EXIF 旋转/缩放）内存峰值与公式校准；V3.29.130 图片 anchor top-K 等遗留项。

## V3.29.132 复核实测：近期代码审阅修正与校验耗时占比收集（2026-12-24）

**范围**：审阅 V3.29.131（`557ac78`）与 V3.29.132（`86302c5`）的代码改动（含 `eacbfd2` 测试加固），并用真实 ffmpeg 批次采集 `validation-timing` / `verifySharePercent`。

**审阅发现与修复**：

- **P1 取消竞态（`lib/common/CommonProcess.ps1`）**：`Invoke-CapturedNative -PollCancel` 只在 `while (-not $process.HasExited)` 循环顶部检查取消；若取消请求在进程启动前已存在、或快速命令在轮询切片外退出，会白起进程/把已请求取消的命令当正常成功。修复为启动前预检查直接返回 `Cancelled=true, Killed=false`，并在排空后、返回前再做一次“取消优先”检查。
- **P1 预估采样取消语义（`lib/video/VideoEncoder.ps1`）**：`Invoke-FfmpegSampleEstimate` 在一个采样点成功后才收到取消时会走 `$succeeded -gt 0` 分支返回 `Success=$true`（还带 `failed=cancelled`），调用方会记 `encode-time-estimate` 并更新吞吐量。修复为循环后先检查 `Test-QueueCancelled`，命中则返回 `Success=$false; Reason="cancelled"; Points=0`。
- **P2 取消后继续派发探针（`lib/video/VideoProbe.ps1`、`lib/video/VideoVerify.ps1`）**：`Resolve-DecodeDefect` 在产物视频/音频严格解码已取消后仍会继续启动源严格解码；音频兜底路径在 `$fixVideo` 已取消后仍会启动 `$fixAudio`。修复为每步严格解码后立即检查 `Cancelled` 并短路，避免取消后白白再起进程或误归因。
- **P2 纯 GPU 观测残留调参参数（`queue/src/Fbe.Queue.Core/BatchSettingsEngineAdapter.cs`）**：队列侧采样接管纯观测而抑制 `-GpuUtilObserve` 时，仍会向引擎派发 `-GpuUtilMaxPercent` / `-GpuUtilPollSeconds`，形成没有采样通道的调参参数。修复为这两个参数只在引擎侧真正有 GPU 采样通道（observe 未被抑制 / watchdog / downshift）时派发；`SelfTest.Runtime.cs` 用非默认 85/20 值把断言加强为“抑制时两者都不派发、恢复后都派发”。
- **复核未发现新阻塞项**：P0 250 ms 时间片采样与 `-Quiet` 条件、校验 `-PollCancel`、源文件读锁与发布跳过二次哈希、短片采样降档、历史吞吐量估算、`validation-timing` 计时链路。

**回归**：`Test-Watchdog-Cancel-Lock.ps1` 45→48 项（新增 D1 预取消不白起进程、D2 采样单点成功后取消仍报失败、D3 归因/音频兜底取消短路），本机 48/48 PASS（37.5 s）；`dotnet build` 0 警告 0 错误；`selftest --strict-skip` 296 PASS / 0 FAIL。

**校验耗时占比实测（真实 ffmpeg，DESKTOP-QNJBKK8）**：4 个合成 H.264/AAC 样片（1080p30 30/60/120 s + 2160p30 20 s），`-Profile movie -Preset medium -MinGainPercent 0 -LowGainRetries 0 -Thumbnail none`，默认 4 线程校验。x265：编码 171.7 s / 校验 18.4 s / 批次 204.6 s，`verifySharePercent=9.7%`（逐文件 9.3–10.6%）；auto（全部走 amf-hevc）：编码 22.0 s / 校验 24.6 s / 批次 51.0 s，`verifySharePercent=52.8%`（逐文件 46.1–55.8%）。数据与复现命令写入 `docs/ENV-VERIFICATION-MATRIX.md` §3.4。**决策**：AMF 快编码批次明显超过 15% 阈值，单待校验槽位重叠流水线有明确收益（纯编码+校验理想墙钟约 46.5→27 s）；纯 x265 归档批次收益有限，下一步可按“可选开关 + 快编码优先”设计，本轮不实现。`verifySharePercent` 不含 `-VerifyExistingDecode` 既有产物复验时间。
## V3.29.133 待办收尾：图片峰值锚点 top-8 与文档一致性修正（2026-12-24）

按 2026-12-24 待办评估推荐，先落地两项低成本高确定性工作；编码/校验重叠流水线、图片公式校准与真机矩阵项不在本轮。

**改动**：

- **图片峰值锚点 top-8（`lib/image/ImageWorker.ps1`）**：`Get-EffectiveWorkerCount` 在整批 `Probe` 为空时不再只探源文件字节最大的一张，而是按 `File.Length` 取前 8 个候选全部 `Get-ImageProbe`，取其中最大的单 worker 峰值；`workers-peak-anchored` 事件补 `anchorCount` / `anchorLimit`，`anchor` 记实际取得最大峰值的候选。原因：压缩率高的噪声 JPEG 可能字节很大但像素较少，纯黑/低压缩大图反而字节小像素多，单锚点会低估内存上界。`Compress-Image.ps1` 注释同步。
- **回归（`Test-Image-Regression.ps1`）**：新增“峰值锚点”用例，合成 900×900 Q100 噪声 JPEG（约 1.3 MB、0.81 MP）与 3000×3000 纯黑 JPEG（约 106 KB、9 MP），`-MaxWorkers 2` 跑真实批次并断言 `anchor=big.jpg`、`anchorCount=2`、`peakBytes ≥ 160 MB`；13→14 组、41→44 项，本机 44/44 PASS。
- **文档一致性修正**：`docs/OUTPUT-AND-REVIEW-ARTIFACTS.md` §2.3 状态改为已实现 `-OutputMode external|source` 并保留原设计要求对照；`docs/ENV-VERIFICATION-MATRIX.md` §3.3 补锚点说明、标题空行、§3.2 45 项标注为当时值（现 48）；`docs/REVIEW-HISTORY.md` 标题空行；`VERSION.txt` 去掉上一轮误加的 UTF-8 BOM；README/CODE-MAP 同步图片回归计数与锚点描述。

**仍未做**：编码/校验重叠流水线实现（AMF 52.8% 已过阈值，待按单校验槽位做完整设计/实现）；超过 100MP 非 JPEG 路径补测与图片内存公式校准；真实远端 SMB 断链、exFAT、便携包异地 Windows 等真机矩阵项；真实素材质量基准与 `-LowGainRetries 0` 评估；`X265Pools` 线程预算指纹解耦；ISSUES P-002 本机 HEVC 缩略图。
## V3.29.134 编码/校验重叠流水线（2026-12-25）

按 V3.29.132 复核实测（AMF 编码批次 `verifySharePercent=52.8%` 超过 15% 阈值）与推荐方案落地可选的编码/校验重叠流水线。

**设计**：

- **可选开关**：`Compress-Video.ps1` 新增 `[switch]$OverlapVerify`（默认关），初始化 `$script:OverlapVerifyRequested = [bool]$OverlapVerify`、`$script:PendingOverlap = $null`、`$script:SuppressLogConsole = $false`。
- **单待校验槽位**：`Invoke-One` 编码（含回退 x265 与低收益重试）结束后先排空上一文件 `PendingOverlap`，再判是否 defer：仅当显式开关、实际编码器为 `amf-hevc`、未启用 `-NoDecodeVerify` 且 `Index < Total` 时，用 `Get-OneContext` 快照局部变量、`Start-VideoVerifyAsync` 在独立 PowerShell runspace 执行 `Test-OutputMatchesPlan` 并提前返回；编码前仍在主线程完成源指纹/读锁/预估。下一文件编码结束后 `Complete-PendingOverlap` join 异步校验，把 `Verify`/`Seconds`/`DecodeDefect`/`AudioFallbackUsed` 或错误注入上下文，再交给 `Complete-OneVerify` 走原校验后段（收益门、取消检查、发布、清单/CSV、失败清理）；主循环在跳过/失败提前返回与批次末尾补收口。
- **同步路径不变**：`Invoke-One` 拆出 `Get-OneContext`/`Invoke-OneEpilogue`/`Complete-OneVerify`/`Complete-PendingOverlap`，默认关闭时仍走原同步校验与同一收尾函数；x265/CPU、auto 回退 x265、`-NoDecodeVerify`、最后一个文件不 defer。
- **后台隔离**：`Start-VideoVerifyAsync` 把脚本级变量快照到 worker（排除只读/Constant/AllScope 自动变量与 worker 参数名），日志/事件写到每任务临时文件，`$script:SuppressLogConsole` 抑制后台 `Write-Host`；`Wait-VideoVerifyAsync` 回收 runspace 后按字节追加主日志/事件并清理临时文件；异常返回 `Ok=$false`，由 `Complete-OneVerify` 记 FAILED，不残留临时产物。
- **未改范围**：队列/引擎设置未暴露该开关（仅引擎 CLI 可选）；不做多待校验槽位；不改变 CSV 列、manifest 字段、输出路径与默认行为。

**回归**：

- 新增 `Test-Overlap-Verify.ps1` 20 项：真实 ffmpeg 合成 HEVC 临时产物跑异步校验成功（结果/耗时/日志与事件回放/临时文件清理）、缺失产物失败路径、`Complete-PendingOverlap` 结果与错误注入/槽位清理/空操作，以及入口参数与门禁静态接线；本机 20/20 PASS。
- `Test-Video-Module-Split.ps1` 预期模块函数清单同步 5→8 个函数（`VideoRunner` 5 + `VideoVerify` 4），总函数 80→86，16/16 PASS。
- 本机 AMF 双文件端到端冒烟：`-Encoder auto -OverlapVerify` 两文件均 `SUCCESS`；事件顺序 `v1 overlap-verify-start` → 编码 `v2` → `v1 overlap-verify-joined (ok)` → `validation-timing` → `file-success v1` → `v2 validation-start` → `file-success v2`，无临时文件残留。
- 文档契约 `Test-Docs-Consistency.ps1` 151 项、模块拆分与既有视频回归通过；`Test-*.ps1` 66→67 个。

**未做/后续**：x265 高质量归档路径仍以同步校验为主；多槽位/队列侧开关暂不开放；真实长片重叠收益与峰值负载/临时盘占用需用真实素材继续测量。


## V3.29.135 图片内存公式校准（2026-12-25）

按 V3.29.132 验证矩阵 §3.3 留下的“补测 TIFF/PNG 后再校准”待办，补测 JPEG 以外路径并校准图片并发内存估算。

**实测（DESKTOP-QNJBKK8，i5-13400F / 16 逻辑核 / 32 GB，libvips 8.18.8）**：沿用 `Compress-Image.ps1 -Profile photo -Quality 70 -MinGainPercent 0 -MaxWorkers N`，约 10 ms 采样父 pwsh、worker pwsh 与全部 `vips.exe` 当前工作集。新增合成样本：48MP 8-bit JPEG（对照 / EXIF Orientation=6 旋转 / 旋转+缩放 4096）、48MP TIFF/PNG（直接写 / 缩放 4096 / PNG→JPEG / RGBA flatten+缩放）、108MP TIFF/PNG（直接写或转 JPEG / 缩放 4096）、24MP 16-bit RGB TIFF/PNG（直接写 / 缩放 4096）。

- 单 worker 最坏 `workerOnly`：24MP 16-bit TIFF 缩放 138.1 MB（=1.01×原始栅格 137.3 MB）；48MP TIFF 缩放 132.9 MB（0.97×）；108MP TIFF 缩放 203.1 MB（0.66×）；48MP TIFF 缩放 3 worker 均摊 456.2/3=152.1 MB（1.11×）。整树峰值最高 640.9 MB（48MP TIFF 缩放 3 worker，含父进程 185.4 MB）。
- 旧公式（像素×通道×样本字节×8 + 96 MB）给 48MP 1.17 GB、108MP RGB 2.51 GB、108MP 灰度 0.90 GB，对全部补测路径高估约 2.4–8 倍；108MP RGB 请求 4 被内存上限钳到 1。
- **决策**：`Compress-Image.ps1` 的 `$script:PeakBytesPerSampleFactor` 由 8 改为 2；`PeakProcessOverheadBytes=96MB`、`PeakFloorBytes=512MB`、`DiskHeadroomRatio=0.45` 不变。新公式 `width×height×bands×sampleBytes×2 + 96 MB`：48MP RGB 370.7 MB、108MP RGB 714.0 MB、108MP 灰度 302.0 MB、24MP 16-bit 370.7 MB；相对实测最坏单 worker 约 1.1×原始栅格留约 1.8 倍余量。本机约 10.4 GB 空闲 ×45% 下，108MP RGB 允许并发约 6 个（旧 1 个，请求 4 时生效 4），48MP RGB 从 3 个提升到 CPU 上限 8 个；默认 `-MaxWorkers 1` 与 45% 总预算不变，大图批次并发与总吞吐提高，同时实际总内存占用会相应升高。未测的 32-bit float、>100MP 16-bit、ICC 色彩转换保留 2 倍余量；若后续实测单 worker 超过 2×P 再按 BandFormat/Loader 分档。

**测试与文档**：`Test-Image-Regression.ps1` 峰值锚点断言从 `peakBytes ≥ 160 MB` 改为精确核对 `3000×3000×1×1×2 + 96 MB = 118,663,296 B（113.2 MB）`，保持 14 组 / 44 项；`docs/ENV-VERIFICATION-MATRIX.md` §3.3 追加单 worker 与多 worker 全表及校准结论并更新 §2 状态行；`Compress-Image.ps1`、README、`docs/CODE-MAP.md`、`docs/IMAGE-COMPRESSION-PROJECT-PLAN.md`、`VERSION.txt`、`CHANGELOG.md` 同步公式口径与版本说明。本机 `Test-Image-Regression.ps1`、`Test-Docs-Consistency.ps1` 与全量流水线通过后推送。

**补充实测（同日）**：32-bit float（24/48MP TIFF 直接写与缩放）、108MP 16-bit（TIFF/PNG 直接写与转 JPEG/缩放）、48MP JPEG + sRGB ICC（直接写与缩放）与 24MP float 2 worker：最坏单 worker 为 48MP ICC 缩放 131.1 MB（0.95×原始栅格），多 worker float 均摊 178.4 MB（0.65×），其余 0.25–0.72×，全部未超过此前 1.11×；`PeakBytesPerSampleFactor=2` 无需调整，表格写入 `docs/ENV-VERIFICATION-MATRIX.md` §3.3。**顺带发现**：`-MaxLongEdge` 走 `vips thumbnail` 会把 `ushort` 源输出成 `uchar`，16-bit PNG 同容器缩放被现有位深校验判 FAILED，TIFF→PNG 容器变化则静默降为 8-bit；属独立行为问题，本轮只记录未改代码。**未做**：按 Loader 或 BandFormat 细分系数；16-bit + `-MaxLongEdge` 位深保持修复与回归；CMYK/显式 ICC 色彩转换路径与其他真机矩阵项仍按原待办保留。


## V3.29.136 16-bit 位深保持（2026-12-25）

处理 V3.29.135 复核发现的 16-bit 输出降位深问题，并清理现行文档中的旧内存公式口径。

**根因（libvips 8.18.8）**：

- `vips thumbnail` 会把 `ushort` 源缩成 `uchar`，导致 16-bit PNG 同容器缩放被位深校验判 FAILED、TIFF→PNG 因容器变化未被拦截而静默降为 8-bit。
- `pngsave` 默认按 8-bit 写；16-bit PNG 即使不缩放，直接重压也会被降成 8-bit。

**修复**：

- `lib/image/ImageWorker.ps1`：目标为 PNG 且源 `BandFormat` 为 `short`/`ushort` 时，缩放改用 `vips resize`，按目标宽高分别计算 `hscale`/`vscale`（兼容 autorot 后的宽高交换），保留位深；`Get-SaveArguments` 调用透传源 `BandFormat`；位深校验补“源 ushort → 目标 PNG 必须输出 ushort”（同时覆盖同格式与 TIFF→PNG）。
- `lib/image/ImagePolicy.ps1`：`Get-SaveArguments` 新增可选 `-BandFormat` 参数；PNG 在 `short`/`ushort` 输入时显式加 `--bitdepth 16`，8-bit 输出命令不变。

**验证**：

- `Test-Image-Regression.ps1` 新增“16-bit 位深保持”用例（同格式 PNG 重压、16-bit PNG `-MaxLongEdge` 缩放、TIFF→PNG 缩放共 5 项），15 组 / 49 项本机 49/49 PASS。
- 108MP 16-bit PNG 缩放 4096 复测 SUCCESS、输出 `format=ushort / bits-per-sample=16`，单 worker 峰值 361.7 MB（估算 1.39 GB，未抬高峰值口径）。
- `Test-Docs-Consistency.ps1`、`Test-Image-Module-Split.ps1` 与全量流水线见提交前验证记录。

**文档**：

- `docs/IMAGE-FORMAT-POLICY.md`：PNG 写出改为显式 `--bitdepth 16`，补 16-bit + `-MaxLongEdge` 行。
- `docs/IMAGE-QUALITY-BENCHMARK.md`、`README.md`：旧 8× 内存复核段标注为历史口径，并指向 V3.29.135 现行 2× 公式。
- `docs/ENV-VERIFICATION-MATRIX.md`、`CHANGELOG.md`、`VERSION.txt`、`docs/CODE-MAP.md` 同步。

**后续**：真实 16-bit 素材、按 Loader/BandFormat 细分系数、CMYK/显式 ICC 及真机矩阵项仍按原待办保留。


## V3.29.137 便携包异地 Windows 实测（P0-08，2026-12-25）

在另一台 Windows 实机验证“解压即用”，关闭验证矩阵 P0-08 待验项。

**产物**：`Publish-Queue.ps1 -Destination <tmp> -SelfContained -Bundle -Zip -Force`，得到 `fbe-queue-3.29.128-win-x64.zip`（37.6 MB，随包 `engine\` 44 个文件；`selftest` 296/296、`selftest --engines` 319/319 通过）。

**目标机**：笔记本 DESKTOP-B6LNKIE，Intel i5-8300H，Windows 11 专业版 Build 26300，pwsh 7.6.4 x64，ffmpeg N-128790-g9bee1e603c-20261111（位于 `C:\Tools\ffmpeg\bin`，测试时加入进程 PATH）；未安装 libvips。

**结果**：`Verify-Bundle-OnNewMachine.ps1` **21 PASS / 1 SKIP / 0 FAIL**，退出码 0。

- 前置条件、zip 非空壳、pwsh >= 7、ffmpeg 在 PATH：PASS；libvips：SKIP（未安装，不影响视频/音频/队列路径）。
- 解压到含空格与中文的临时目录、随包 `engine\` 四件套存在：PASS。
- 随包 `selftest --engines` 退出码 0、无 FAIL：PASS。
- 4 秒合成样片端到端编码：退出码 0、mp4 产物非空、report CSV 与 JSONL 事件流存在、无路径错误：PASS。

**文档**：`docs/ENV-VERIFICATION-MATRIX.md` §1 标为已验（V3.29.137），`docs/ARCHITECTURE-V3.30.md` §0 R4 与 `docs/ADR-V3.30.md` ADR-010 状态同步，`CHANGELOG.md` / `VERSION.txt` 记 V3.29.137。图片链路真机验证仍需在目标机有 libvips 时单独跑；exFAT、真实远端 SMB 等其它矩阵项仍待验。


## V3.29.138 图片长路径修复与元数据/路径补测（2026-12-25）

处理图片验证矩阵中的长路径、UNC、索引色 PNG 与 XMP/IPTC 缺口，并修复实测发现的长路径 bug。

**实测发现与修复**：

- **长路径 bug**：349 字符路径（含中文目录 + 8 层嵌套）下 `Compress-Image.ps1` 报 `FAILED 无法读取图片头：vipsheader.exe ... does not exist`。根因是 libvips 8.18 Windows 原生接口不自动支持 >MAX_PATH 路径；手工给绝对路径加 `\\?\` 前缀后 `vipsheader`/`vips` 均可正常读写。
- `lib/image/ImageVips.ps1` 新增 `ConvertTo-VipsNativePath`：对长度 ≥240 的绝对路径参数加 `\\?\`（UNC 为 `\\?\UNC\`）前缀，短路径保持不变；`Invoke-VipsNative` 与 `Invoke-VipsHeader` 统一经它转换参数。修复后同一 349 字符路径样本 `SUCCESS`，产物落盘。

**新增回归**：

- `Test-Image-Filename.ps1` 新增“长路径（>260 字符）”用例（源路径长度、SUCCESS、产物落盘 3 项），10→13 项全 PASS。
- `Test-Image-Metadata.ps1` 新增“XMP/IPTC 元数据”用例（样本带两类元数据、重编码后 XMP 标题 / IPTC 标题与说明仍在、退出码 3 项），11→14 项全 PASS；手工注入 APP1 XMP 与 APP13 Photoshop IPTC 资源块，重编码后 `xmp-data` / `iptc-data` 字节数与内容保持。
- `Test-Image-Module-Split.ps1` 基线更新为 51 个函数（新增 `ConvertTo-VipsNativePath`），14/14 PASS。
- 图片九脚本合计 171→177 项；`Test-Docs-Consistency.ps1` 151/151 PASS。

**手工实测（暂未固化）**：

- ICC：带 Windows sRGB profile 的 JPEG 重压后 `icc-profile-data` 保持 3144 字节。
- UNC 环回：`\\localhost\C$` 路径下压缩 `SUCCESS`，再带 `-Overwrite` 重跑成功替换既有产物。
- 索引色 PNG：libvips 把 8-bit palette PNG 解码为 8-bit sRGB 3/4 band，输出为 truecolor PNG（不保留调色板）；产物不更小时安全记 `SKIPPED_NOT_SMALLER`。

**文档**：`docs/IMAGE-FORMAT-POLICY.md` §7、`docs/ENV-VERIFICATION-MATRIX.md` §1（XMP/IPTC 与长路径/UNC/索引色 PNG 改为部分已验）、`docs/IMAGE-COMPRESSION-PROJECT-PLAN.md`、`docs/CODE-MAP.md`、`README.md`、`CHANGELOG.md`、`VERSION.txt` 同步。

**仍待验**：GainMap 元数据、1-bit PNG、真实远端 SMB 断链/重连与 Replace 不支持回退。
## V3.29.139 高价值待办：SMB 断链恢复 / CMYK 转换可见性 / 重叠校验实测（2026-12-25）

处理上一轮筛出的三项高价值待办（真实远端 SMB、CMYK/显式 ICC 色彩转换可见性、`-OverlapVerify` 长片收益与资源测量），只动必要代码并补回归/实测证据。

### 一、真实远端 SMB 发布与断链修复

- **环境**：Windows 11（DESKTOP-QNJBKK8）→ WSL2 内 Samba 4.23.6 独立共享（ext4 后端，非 Windows 环回管理共享）。
- **实测发现**：512 MB 本地源跨卷发布到远端 SMB，在远端 `.fbe-stage-*` 出现（0.73 s）后 `kill -9 smbd`；发布调用 33.8 s 后失败（`publish-replace-fallback` → `publish-backup-dance`），旧目标 18 B 完整、源保留、无半截目标，但 catch 中删除 stage 同样失败，远端永久遗留 512 MB 同目标 stage。旧命名是全局 `.fbe-stage-<guid>`，后续发布无法识别归属。
- **修复**（`lib/common/CommonPublish.ps1`）：
  - 临时文件改为 `.fbe-stage-<目标路径(SHA256前12位)>-<guid><ext>`，同目标可识别、不同目标互不干扰。
  - 每次发布开始时（目标目录存在）枚举并删除同目标哈希的遗留 stage，逐个写 WARN 事件 `publish-stale-stage-removed`（含 `output` / `staleStage`）；删除失败吞掉，不影响正常发布。
  - 回退点（`publish-replace-fallback` → 备份/复制/改名）行为不变。
- **回归**：`Test-Publish-Atomically.ps1` 19→20 项（旧同目标 stage 被清、其它目标 stage 保留、事件存在），全 PASS；新增根脚本 `Verify-RemoteSmb.ps1`（手动，`-ShareRoot`，7 项检查）在 Samba 4.23 实测 7/7 PASS：基础读写、跨卷新建、同卷覆盖（Samba 原生 Replace，`Fallback=False`）、跨卷覆盖（真实 `publish-replace-fallback`）、断链遗留 stage 清理、孤儿备份恢复、远端清单事务。服务端重启并重新建立 SMB 会话后重跑，先 `publish-stale-stage-removed` 清掉 512 MB 残留，再成功发布且目录无 `.fbe-stage-*` / `.fbe-bak-*` 残留。
- **边界**：Samba 同卷 `File.Replace` 原生成功，因此同卷 Replace 不支持回退未在 Samba 触发；跨卷真实走了回退分支，`Verify-RemoteSmb.ps1` 同卷断言自适应（Replace 成功或 fallback 成功且事件一致）。不同厂商 NAS 与 SMB 凭据过期后的自动重连仍需真机复跑。
- **图片引擎端到端**：2 张 1600×1200 JPEG 输出到远端 SMB `fbe-engine-out`，首跑与 `-Overwrite` 复跑均 2/2 SUCCESS、有完整解码校验与 sidecar 清单；日志仅提示 UNC 无法读取剩余空间而跳过磁盘预检。

### 二、CMYK 显式转换的可见性记账

- **策略延续**：不做自动 ICC 色彩管理转换；CMYK JPEG 同格式直通保持 4 band `cmyk`；仅当用户显式换格式（如 PNG/WebP）导致 libvips 自动朴素转 sRGB 时记录事实。
- **代码**：
  - `lib/image/ImageReport.ps1`：行 schema 增加 `SourceInterpretation` / `OutputInterpretation` / `ColorConversion` 默认空串，探测行写 `SourceInterpretation`（CSV 45 列不变）。
  - `lib/image/ImageWorker.ps1`：回读产物后判断源 `Interpretation` 属于 `cmyk|cmykq` 且产物不在其中时记 `colorConversion=naive-cmyk-to-srgb`；manifest 顶层写三字段；`file-success` 事件数据补齐；成功且发生转换时写 WARN 事件 `color-conversion-naive-cmyk`（明确“朴素转换、未经 ICC”）。
  - `Compress-Image.ps1`：从成功行聚合 `colorConversions`（有序计数对象）写入 summary 与 `batch-finish` 事件，控制台黄色提示。
- **测试**：`Test-Image-Metadata.ps1` 14→20 项（CMYK JPEG 直通 `cmyk → cmyk` 且 `colorConversion=""`；CMYK JPEG → PNG 输出 3 band srgb、manifest 三字段、summary `naive-cmyk-to-srgb=1`、事件流含 `color-conversion-naive-cmyk`、退出码 0），20/20 PASS；图片九脚本合计 177→182 项。

### 三、`-OverlapVerify` 收益与资源测量

- **样本与命令**：4 个合成 H.264/AAC（1080p30 30/60/120 s + 2160p30 20 s），`Compress-Video.ps1 -Profile movie -Encoder auto -Preset medium -MinGainPercent 0 -LowGainRetries 0 -Thumbnail none -NoProgress -NoColor -ExitWithCode`，分别在默认同步校验与追加 `-OverlapVerify` 下跑；每 100 ms 采样 pwsh 主进程 + ffmpeg/ffprobe 工作集之和及输出目录临时文件字节。
- **结果（均 4/4 SUCCESS、0 残留、输出总字节一致 362,332,452 B）**：

| 指标 | 同步 | 重叠 | 变化 |
|---|---:|---:|---:|
| 批内部耗时 | 53.44 s | 36.84 s | −31.1% |
| 包装墙钟 | 54.46 s | 37.78 s | −30.6% |
| 编码合计 | 22.98 s | 22.38 s | −0.60 s |
| 校验合计 | 24.47 s | 25.57 s | +1.10 s |
| `verifySharePercent` | 51.6% | 53.3% | — |
| 峰值工作集 | 589.1 MB | 655.4 MB | +11.2% |
| 临时落盘峰值 | 141.1 MB（1 partial） | 239.6 MB（2 partial） | +69.8% |

- **决定**：收益明确但代价是约多一个待校验文件的临时盘和约一成内存峰值，且仅 AMF 快编码路径生效（x265 仍同步）；默认保持关闭，按任务显式启用；长时间多文件 AMF 批收益会更高。

### 四、文档

- `docs/ENV-VERIFICATION-MATRIX.md`：§1 SMB 项改为已验并新增 CMYK 转换行、视频补充行；§3.4 追加 `-OverlapVerify` 实测；新增 §3.5 SMB 实测；§5 增加 `Verify-RemoteSmb.ps1`。
- `docs/IMAGE-FORMAT-POLICY.md` §4.7/§7、`docs/IMAGE-COMPRESSION-PROJECT-PLAN.md` §6.2、`docs/CODE-MAP.md`、`README.md`、`CHANGELOG.md`、`VERSION.txt` 同步；`Test-Docs-Consistency.ps1` 复验。

**仍未做/未验**：显式 ICC 色彩管理转换（仅保留 profile）；真实厂商 NAS / SMB 凭据过期重连；真实长片/长电影的重叠校验抽样；GainMap、1-bit PNG、HEIC/JXL/AVIF 真实素材、exFAT、多片源质量曲线等其余矩阵项。
## V3.29.140 GainMap 真实 HDR 素材验证与保护性跳过（2026-12-25）

本轮处理剩余高价值项里的 GainMap 真实素材验证；exFAT 真机尝试受环境权限限制未能执行。

### 一、GainMap 真实素材验证

- **素材来源**：两张公开的真实 Adobe Photoshop Camera Raw 16.0 生成的 HDR GainMap JPEG（Greg Benz Photography 公开 HDR Gain Map Gallery 样片 `7007688-Edit-2_1000x667_100_3x2__benz8GainMap.jpg` 与 `DSC0538-Edit_1000x667_100_3x2_benz10GainMap.jpg`，本地 496 KB / 409 KB；仅作本地手工验证，未入库、不再分发）。源文件均含 `hdrgm:Version="1.0"`、`hdrgm:BaseRenditionIsHDR="False"`、`hdrgm:OffsetSDR/HDR`、`hdrgm:HDRCapacityMax`、`GainMapMin/Max/Gamma` 以及 MPF 标记和追加的增益图 JPEG。
- **复现的缺陷**：用 libvips 8.18.8 直接 `copy in out[keep=all,Q=80]` 重存，或直接跑旧版 `Compress-Image.ps1`，产物都报告 `SUCCESS`，但产物里 `MPF=0`、`GainMap*` 与 `HDRCapacityMax` 全部消失，只剩 `hdrgm:Version="1.0"` 的残缺 XMP——HDR 信息被静默剥离，等于把 HDR 照片压成普通 SDR。`vips` 的 `keep=all` 在 JPEG saver 上并不可靠地保留 gainmap 类别。
- **策略与实现**：按 `IMAGE-COMPRESSION-PROJECT-PLAN.md §6.2` 首版"跳过 HDR/UltraHDR/gain-map/CICP 输入"：
  - `lib/image/ImageProbe.ps1`：`Get-ImageProbe` 新增 `HasGainMap`，对 JPEG 扫描文件头 1 MB（APP 段都在 SOS 前），命中 `hdrgm:(GainMapMax|HDRCapacityMax)`、ISO 21496-1 `urn:iso:std:iso:ts:21496:-1` 或 UltraHDR `Item:Semantic="GainMap"` 即置真。
  - `lib/image/ImageWorker.ps1`：探测后、续跑/策略判断前检查 `$probe.HasGainMap`；命中时不改源、不重编码，行状态 `SKIPPED_POLICY_PASSTHROUGH`，原因说明"libvips 重编码会丢失增益图，首版保护性跳过"，事件 `file-skipped-gainmap`。
  - `Compress-Image.ps1 -WhatIf`：预检同样识别并标 `SKIPPED_POLICY_PASSTHROUGH`，避免预检说"计划处理"实际却跳过。
- **真实样片复验**：两张真实样片单独成批跑 `Compress-Image.ps1 -Profile photo -MinGainPercent 0 -ExitWithCode`，输出"候选 2，成功 0，跳过 2，失败 0"，退出码 0；输出目录无产物；事件流两条 `file-skipped-gainmap`；再加 `-TargetFormat PNG` 与 `-WhatIf` 验证也全部判跳过（计划处理 0、预检排除 2）。
- **自动回归**：`Test-Image-Metadata.ps1` 新增用例 5 "GainMap JPEG 保护性跳过"（合成 XMP 标记样本）：检测到标记、状态 `SKIPPED_POLICY_PASSTHROUGH`、无产物、事件 `file-skipped-gainmap`、退出码 0，共 5 项；总计 20→25 项，25/25 PASS；图片九脚本合计 182→187 项。
- **边界**：未实现"重压同时重写 MPF 与追加增益图"的 HDR 保留能力；当前策略是保护性跳过。ISO/UltraHDR 标记的检测逻辑已覆盖，但本轮只手工实测了 Adobe ACR 样片；Apple/Android UltraHDR 真实样片仍可补一份手工验证。

### 二、exFAT 真机

- **现状**：本机唯一可移动盘 F:（aigo U350，128GB）是存有用户数据的 FAT32 卷，未改动；当前会话无管理员权限，无法挂载/创建临时 VHDX 来提供 exFAT 卷，因此 exFAT 真机回归未能执行，验证矩阵 §1 标为"待验（环境受限）"。
- **后续**：接入空的 exFAT U 盘，或由管理员预先挂载好可写 exFAT 卷后，运行 `Test-Publish-RealVolume.ps1 -FatRoot <盘符>` 即可补上；脚本与文档无需再改。

### 三、文档

- `README.md`（测试计数 25 / 187、元数据保留与还没做）、`docs/CODE-MAP.md`（20→25、182→187、测试项描述）、`docs/ENV-VERIFICATION-MATRIX.md` §1（exFAT 受限说明）与 §2（GainMap 真实样片证据与结论）、`docs/IMAGE-FORMAT-POLICY.md` §7、`docs/IMAGE-COMPRESSION-PROJECT-PLAN.md` §6.2 与待办、`CHANGELOG.md`、`VERSION.txt`、`docs/REVIEW-HISTORY.md` 同步。

## V3.29.141 -OverlapVerify 复核修复与 Ctrl+C 中断收口（2026-12-25）

复核外部报告与补丁 `fbe-overlap-verify-fix.patch`：补丁只改 `lib/video/VideoRunner.ps1`（QP 快照、交接冻结计时、收益门槛前移），本机 `git apply --check` 严格模式通过；复核确认三项修复成立，同时发现并补上两处遗漏（门槛前移后的归因串值、Ctrl+C 中断收口）并统一收益取整口径。

### 一、复核结论与实现

- **QP 串值（P1，补丁已修）**：`Get-OneContext` 只枚举 `Invoke-One` 局部作用域；A 未走降档/重试时 `CRF/AmfQpI/AmfQpP` 不在快照里，延迟收口发生在 B 的 `Invoke-One` 调用栈里时沿动态作用域读到 B 重试后的值。补丁在 `Get-OneContext` 显式 `Get-Variable -Name CRF/AmfQpI/AmfQpP -ValueOnly`；复核用动态作用域最小复现确认补丁前 A 读到 B 的 25/32/34，补丁后读回 A 的 26/24/26（A 自身重试时读回 23/28/30）。AST 扫描确认当前收尾读取的其余变量均在 `Invoke-One` 入口统一初始化或由 A 自己赋值，当前只漏这三个；影响限于清单 `amfQpI/amfQpP/effectiveCrf` 与 CSV 质量列，续跑比对仍用 `encoderParamHash`（由请求值计算），不会误判 STALE。
- **单文件耗时（P2，补丁已修，影响面修正）**：`$timer.Stop()` 放在 handoff 前，`TotalElapsedSeconds` 不再包含 B 的编码时间；但复核全仓消费方，`CompletedFileElapsedSeconds` 当前没有读取方，ETA 实际使用 `EncodedSourceBytesTotal / EncodedSecondsTotal`（来自 `encodeSeconds`），报告"ETA 依赖的累计值随之偏大"不成立。另注明重叠行（仅编码段）与同步行（编码+校验+发布）口径不同。
- **收益门槛前移（P2 性能，补丁已修并补漏）**：同步路径不再对注定丢弃的产物跑 `Test-OutputMatchesPlan`；重叠路径在启动后台校验前用同一门槛预判。补丁把门槛放在 `DecodeDefect` 重置之前，低收益跳过行会继承上一文件的 `DecodeDefect`/`AudioFallbackUsed`；已在 `Complete-OneVerify` 进入 `try` 后先清零两个脚本级归因变量，并新增 `Get-GainPercent` 让重试循环、重叠预判、门槛三处使用同一两位小数取整口径。
- **Ctrl+C 中断收口（P1，未修项已补）**：`Compress-Video.ps1` 的 `finally` 原先不处理 `$script:PendingOverlap`；并且仅 `PowerShell.Stop()` 不会杀掉 `Invoke-CapturedNative` 的解码子进程树（它只在轮询到取消时杀进程，`Stop()` 只走 `finally` 释放 `Process` 对象）。实现：`Start-VideoVerifyAsync` 共享表新增 `CancelRequested`/`ChildPid`，worker 脚本作用域挂 `$script:VerifyAbortFlag`；`Invoke-CapturedNative` 三处轮询同时检查该标志并在命中后走 `Stop-NativeProcessTree` 返回 `Cancelled`；新增 `Stop-VideoVerifyAsync`（置标志有界等待，超时停管线并按 `ChildPid` 兜底杀进程树，仍走 `Wait-VideoVerifyAsync` 回收 runspace 与临时日志）；`Complete-PendingOverlap` 等 join 完成后才清槽位；新增 `Stop-PendingOverlap`（置 `ABORTED/interrupted` 走统一 epilogue 记账并清理临时产物、源读锁、目标互斥量），由入口 `finally` 在 aborted summary 前调用。
- **已核实的资源/接入边界**：队列/TUI/夜间批处理均未传 `-OverlapVerify`，保持默认关闭；`VerifyThreads` 默认 4（本机 16 逻辑核）；join 发生在 B 编码结束后时，A 的 `publish/completed` 百分比低于 B 当前进度，接入队列前需处理进度单调；显式任务对象重构与"校验完成即发布"未在本次实施。

### 二、回归与验证

- `Test-Overlap-Verify.ps1` 20→33 项全 PASS：新增 QP 快照防串值 5 项（含延迟收口在下一文件作用域内读到 A 值）、门槛提前后低收益跳过记 `SKIPPED_NOT_SMALLER` 且归因清零/不发布 3 项、`Stop-VideoVerifyAsync`/`Stop-PendingOverlap`/`Invoke-CapturedNative` 共享取消标志杀长跑子进程（真实 30 s 子进程 <10 s 被杀）5 项。
- `Test-Video-Module-Split.ps1` 函数基线 86→89，16/16 PASS；本机复跑 `Test-Watchdog-Cancel-Lock` 48 项、`Test-Video-MinGain` 47 项、`Test-Video-Qp-Grace`、`Test-Estimate-Sampling` 43 项均 PASS。
- 2 文件短样 AMF 冒烟：因 2 s 短片 AMF 预估回退 x265，未进入重叠路径（2/2 SUCCESS，无回归）；重叠路径的异步解码与门禁由 `Test-Overlap-Verify` 真实 ffmpeg 异步校验用例覆盖。
- 未做：交互式 Ctrl+C 真机手工复测、Windows 全量 `Invoke-Pipeline.ps1 -Stages Tests`（合入/CI 时执行）、Unix PowerShell 环境复跑。

### 三、文档

- `README.md`（模块函数 89、测试 33 项、`-OverlapVerify` 说明）、`docs/CODE-MAP.md`（模块函数清单与计数、测试项）、`CHANGELOG.md`、`VERSION.txt`、`docs/REVIEW-HISTORY.md` 同步；`Test-Docs-Consistency.ps1` 复验。

## V3.29.142 -OverlapVerify 阶段3/阶段4：显式任务对象、校验完成即发布与队列接入（2026-12-25）

按用户确认的「阶段3 + 阶段4 全做」落地：去掉 `-OverlapVerify` 的动态作用域快照依赖，把上一文件校验完成后的发布提前到下一文件编码循环中，并接入队列/TUI/夜间批处理（默认仍关闭）。

### 一、实现

- **阶段3 显式任务对象**：删除 `Get-OneContext`（`Get-Variable -Scope 1` 快照），新增 `New-VideoJob` 显式参数表（覆盖收尾函数引用的 Invoke-One 变量与脚本参数）与 `Invoke-One` 内 `$makeJob`；`Invoke-OneEpilogue`/`Complete-OneVerify` 参数改为 `[hashtable]$Job`，`Complete-OneVerify` 只读传入 Job，并在 `finally` 把结果字段写回同一 Job 再调 epilogue；`PendingOverlap` 由 `Context` 改为 `Job`；`Invoke-One` 顶部为 `encodeResult`/`lowGainRetryCount`/`lowGainRetryTrail`/`overwriteThisFile`/`v` 补默认初始化，防止提前返回路径的 finally 在 StrictMode 下报未赋值。
- **阶段4 校验完成即发布**：`Complete-PendingOverlapIfReady` 只查 `Handle.AsyncResult.IsCompleted`，未完成立即返回；`Invoke-FfmpegWithProgress` 的 250 ms 时间片/行处理循环每轮调用，完成即 `Complete-PendingOverlap` join、发布、记账；`EngineProgress.ApplyToGroup` 对 `publish`/`completed` 百分比加单调保护，防止迟到边界百分比把队列进度拉回。低收益/取消路径仍按既有语义收口。
- **队列/TUI/夜间批处理接入**：`BatchSettings.VideoOverlapVerify`（默认 false）→ `BatchSettingsEngineAdapter.AppendVideoArguments` 仅 true 时加 `-OverlapVerify`；TUI `F10` 新增第 13 项「重叠校验」（日志第 14、关闭第 15）；`Run-NightBatch.ps1` 新增 `-OverlapVerify`；`SelfTest.Runtime.cs` 新增 3 项透传断言（296→299、319→322）。
- **资源与验证边界**：仍以内存/CPU 并发换时间（历史实测 4K 校验峰值约 378 MB、`VerifyThreads` 默认 4、全核 8 线程约 850 MB；4 文件 AMF 实测墙钟 −30.6%、峰值工作集 +11.2%）；长片收益与资源曲线、Windows 交互式 Ctrl+C 真机手工复测仍待补。

### 二、回归

- `Test-Overlap-Verify.ps1` 33→40 项全 PASS（新增显式任务对象 QP/重试值、低收益归因清零、提前发布非阻塞/完成即清槽、队列开关静态接线、New-VideoJob 字段表与 makeJob 调用点 AST 一致性校验）。
- `Test-Video-Module-Split.ps1` 89→90；`Test-Docs-Consistency.ps1` 151/151；队列 `dotnet build` 与 `selftest` 核心/含引擎按更新后的 299/322 断言。

### 三、文档

- `README.md`、`queue/README.md`、`docs/CODE-MAP.md`、`docs/CLI-AND-TUI-USAGE.md`、`docs/QUICKSTART.md`、`docs/TROUBLESHOOTING.md`、`CHANGELOG.md`、`VERSION.txt`、`docs/REVIEW-HISTORY.md` 同步。

## V3.29.143 -OverlapVerify 长片实测与真实控制台 Ctrl+C 收口验证（2026-12-25）

补齐 V3.29.142 留下的两项实机验证，不动代码。

### 一、4K60 长片实测

- **样本**：本机 `.tmp-matrix\src\heavy4k.mp4`（3840×2160 60 fps H.264/AAC 62.0 Mbps）截取前 60 s（465.3 MB），硬链接为 2 个输入文件，AMF HEVC，`-VerifyThreads 4`，其余参数同 §3.4。
- **结果**：同步校验包装墙钟 126.93 s → `-OverlapVerify` 96.42 s（−24.0%）；批内部耗时 126.08 → 95.61 s；编码合计 66.88 → 65.80 s（正常波动）；校验合计 52.56 → 53.19 s（重叠争用 +1.2%）；`verifySharePercent` 44.0% / 44.7%；峰值工作集 538.9 → 696.3 MB（+29.2%，编码 177.8 MB + 校验 289.8 MB 并存）；输出总字节均为 1,189,699,894 B，2/2 SUCCESS，无 partial 残留。临时盘重叠期同时存在两个约 567 MB partial，需要约 2× 最大输出体积的空余空间。
- **机理核对**：首文件后台校验 29.44 s 在第二文件 32.92 s 编码期间完成，提前发布于第二文件约第 30 s 触发；第二文件自身校验 23.75 s 仍在编码结束后。长片收益为 `min(上一文件校验, 下一文件编码)`，两文件批约 24%，文件数更多时趋近“编码总和 + 末文件校验”。超过 10 分钟的电影长片与 `-VerifyThreads` 非默认档未测。

### 二、真实控制台 Ctrl+C

- 通过 `CreateProcessW(CREATE_NEW_CONSOLE)` 在真实控制台启动 `pwsh -File Compress-Video.ps1 ... -OverlapVerify`（2 个 4K60 60 s 文件）；等 `overlap-verify-start` 事件后 3 s（确认编码 ffmpeg 176.6 MB 与校验 ffmpeg 289.2 MB 并存），由独立 helper `FreeConsole → AttachConsole(targetPid) → SetConsoleCtrlHandler → GenerateConsoleCtrlEvent(CTRL_C_EVENT)` 注入真实控制台 Ctrl+C。
- **结果**：52.9 s 内退出（exit 0），CSV 两行均 `ABORTED/interrupted`（待校验 `ctrl-a.mp4` 与编码中 `ctrl-b.mp4` 各一行，未漏行），事件 `overlap-verify-aborted` / `batch-aborted`，summary `aborted=true`；输出目录为空，partial / `verify-async-*` 残留 0，ffmpeg/ffprobe 残留 0。验证了 PowerShell 真实控制台中断路径会走入口 `finally → Stop-PendingOverlap`。

### 三、文档

- `docs/ENV-VERIFICATION-MATRIX.md` §3.4 与状态行、`README.md`、`CHANGELOG.md`、`VERSION.txt`、`docs/REVIEW-HISTORY.md` 同步；实测临时目录经回收站清理。

## V3.29.144 -OverlapVerify 11 分钟合成片与 -VerifyThreads 非默认档补测（2026-12-26）

补齐 V3.29.143 留下的“>10 分钟长片”和“`-VerifyThreads` 非默认档”两项实测，不动代码。

### 一、11 分钟 1080p24 合成长片

- **样本**：`testsrc2` + `sine` 生成 `.tmp-long10\src\long10-a.mp4`（1920×1080 24 fps H.264/AAC，660.0 s，903,379,478 B，`libx264 -preset ultrafast -crf 28 -g 48`），硬链接为 2 个输入文件；命令同 §3.4（`-Profile movie -Encoder auto -Preset medium -MinGainPercent 0 -LowGainRetries 0 -Thumbnail none -NoProgress -NoColor -ExitWithCode -VerifyThreads 4`）。
- **结果**：同步 vs `-OverlapVerify` 包装墙钟 194.41 → 156.88 s（−19.3%），批内部耗时 193.41 → 155.97 s，编码合计 83.68 → 97.95 s（+17.1%，编码/校验争用），校验合计 101.67 → 101.16 s（−0.5%），`verifySharePercent` 54.9% / 50.8%，峰值工作集 391.6 → 416.1 MB（+6.3%，重叠时 pwsh 222.4 + 编码 ffmpeg 69.2 + 校验 ffmpeg 124.5），临时盘重叠峰值 1,298.6 MB（约 2×650 MB partial）；输出总字节均 1,361,725,948 B（每份 680,862,974 B），2/2 SUCCESS，无 partial 残留。
- **收益解释**：两文件批理论上限约 `min(首文件校验 50.8 s, 次文件编码 41.9 s)≈41.9 s`，实测省 37.53 s，接近上限；与 60 s 4K60 长片的 −24.0% 相比，11 分钟样本编码/校验都变长，编码受并行争用 +17%，因此相对收益回落到 −19.3%，但绝对值节省更大。
- **异常说明**：首次重叠尝试首文件在 10:17 处遇 `hevc_amf` `SubmitInput() failed with error 17`，按既有策略自动回退 x265（已中止，未产出结果）；同命令重试成功。该 AMF 报错仅出现一次、未定位根因，与重叠逻辑无直接证据关联。

### 二、`-VerifyThreads` 非默认档 120 秒 4K60 曲线

- **样本**：`.tmp-matrix\run-ctl-gpu\heavy4k.hevc.mp4`（3840×2160 60 fps HEVC + AAC + mjpeg 封面，120.0 s，611,090,703 B，8-bit AMF 输出），按 `VideoVerify` 同命令 `ffmpeg -nostdin -v error -xerror [-threads N] -i sample -map 0:v:0 -map 0:a? -f null NUL` 分别测 4 / 8 / 不传 `-threads`（FFmpeg 全核）。
- **结果**：无采样轮墙钟 31.8 / 31.43 / 33.32 s，CPU 总时间 106.03 / 113.25 / 123.12 s；20 ms 采样轮墙钟 42.76 / 43.71 / 41.86 s，CPU 138.75 / 155.94 / 154.59 s，峰值工作集 174.9 / 299.5 / 546.7 MB（约 1.7× / 3.1×）。
- **结论**：该 8-bit 4K60 样本上三档墙钟几乎无差异（采样轮约 42–44 s、无采样轮约 31–33 s），8 线程与全核只增加内存/CPU 开销，默认 4 线程的资源优先取舍不变；`-v error` 未打印实际生效线程数，线程数仅由参数位置推定。

### 三、文档

- `docs/ENV-VERIFICATION-MATRIX.md` §3.1/§3.4 与状态行、`README.md`、`CHANGELOG.md`、`VERSION.txt`、`docs/REVIEW-HISTORY.md` 同步；无代码/测试契约变更；`.tmp-long10` 实测临时目录经回收站清理，`.tmp-matrix` 保留。

## V3.29.145 1-bit PNG 实测与文档一致性收尾（2026-12-26）

### 一、1-bit PNG 实测

- **样本**：ffmpeg 生成 1200×800 `monob` 条纹 PNG（`src1bit.png`，918 B）；`vipsheader -a` 显示 `bands: 1 / format: uchar / interpretation: b-w / bits-per-sample: 1`。
- **引擎实测**：`Compress-Image.ps1 -Profile photo -TargetFormat PNG -MinGainPercent 0 -Overwrite` 对单文件输出 `SKIPPED_NOT_SMALLER`（918 B → 7.90 KB）；`vips` 日志为 `vips pngsave ... --compression 6 --keep all`。
- **直接复核**：用同一 `pngsave` 参数落盘，输出为 `bands: 1 / format: uchar / interpretation: b-w / bits-per-sample: 8`，文件 8,086 B。结论：libvips 8.18.8 将 1-bit PNG 读为 8-bit 灰度，重压 PNG 会变大并安全跳过，当前不承诺保留 1-bit 位深。
- **文档**：`docs/ENV-VERIFICATION-MATRIX.md` 证据更新至 V3.29.145 并补该行证据；`IMAGE-FORMAT-POLICY.md` §7 第 4 条更新、第 6 条按 V3.29.135 多 Worker 实测修正；`IMAGE-COMPRESSION-PROJECT-PLAN.md` 进展补记；`README.md` 图片“还没做”同步。

### 二、文档一致性小修

- `docs/ENV-VERIFICATION-MATRIX.md` §3.2 结论改为引用 V3.29.139 真实远端 SMB 实测（§3.5），剩余缺口限定为真实厂商 NAS、凭据过期重连与不支持同卷 Replace 的服务端。
- `docs/IMAGE-COMPRESSION-PROJECT-PLAN.md` 将 TIFF/BMP/AVIF 从“认识但不支持”清单移出，明确按已支持输入处理，仅 `gif/heic/heif/jxl/tga/psd/svg/pdf/dng` 记 `SKIPPED_UNSUPPORTED_FORMAT`。
- `docs/ISSUES.md` P-003 历史任务书前加“已归档、仅供追溯”提示。

### 三、验证

- `pwsh -NoProfile -File .\Test-Docs-Consistency.ps1`：PASS 151 / FAIL 0。
- 无代码/测试契约变更；测试样本与输出只放 `%TEMP%\fbe-1bit-20261226`。

---

## V3.29.146（2026-12-27）视频链路外部复核落地：源哈希可取消 + HEVC 跳过判定前移

**背景**：外部复核报告（仅静态阅读，未跑测试；收益估算均为理论值）对 V3.29.145 给出 3 条配置建议（AMF 批开 `-OverlapVerify`、批量大时留意续跑全量哈希 / `-ResumeFingerprint metadata`、`-EstimateSamplePoints 1`）与 3 条代码项（P2 后台哈希不可取消、P3 idet 探测排在 HEVC 跳过之前、P3 图片源文件哈希两次）。复核逐条对照当前代码与文档，6 条全部成立（行号、默认值、实测数字一致）；按确认范围只落地 **P2（源哈希取消）** 与 **视频侧 P3（HEVC 跳过顺序）**，配置项维持手动开启、不改默认值。

### 一、P2：提前收口时取消后台源哈希

- **问题**：`Invoke-OneEpilogue` 对未完成的 `$sourceShaTask` 只做 `Wait(5000)` 后记 WARN `source-hash-abandoned` 并放弃；`FbeNative.Hash` 的 `Sha256File` 没有取消机制，编码失败 / 低收益跳过 / 队列取消等走不到发布前 join 的路径上，后台线程会继续把整个大文件读完，与下一个文件的编码抢磁盘 IO，并一直持有 `FileShare.Read` 源句柄。
- **实现**：`lib\video\VideoFingerprint.ps1` 的 `FbeNative.Hash` 增加带 `CancellationToken` 的 `Sha256File` 重载（4 MB 分块循环首行 `ThrowIfCancellationRequested`）、`ConditionalWeakTable<Task<string>, CancellationTokenSource>` 登记进行中的异步任务、`public static void Cancel(Task<string>)`（取消后挂 `ContinueWith` 观察异常；`Sha256FileAsync` 把同一 token 传给 `Task.Run`，否则终态是 Faulted 而非 Canceled）。`lib\video\VideoRunner.ps1` 的 `Invoke-OneEpilogue`：任务未完成时先记 DEBUG `source-hash-cancel-requested` 并 `Cancel`，再 `Wait(5000)`（捕获 `AggregateException` 视为已收口），仍等不到照旧记 WARN `source-hash-abandoned` 兜底（阻塞在 4 MB `Read` 里的烂 SMB 调用取消不即时生效，必须保留有界等待）。`Start-SourceHashAsync` 返回 `Task<string>` 的契约不变，`New-VideoJob` 字段表与 90 个模块函数基线不动（用 C# 静态方法而不是新增 PowerShell 函数）。
- **取舍**：文档里的实测 `-OverlapVerify` 收益（−19.3%–−31.1%）与 error 17 回退 x265 的未定位根因维持现状；不改默认值。

### 二、P3：HEVC 跳过判定前移到 idet 探测之前

- **问题**：未声明 `field_order` 的源在 `Invoke-One` 里先跑最多 3 次 `idet` 解码（每次 2 秒窗口），之后才判断 `-SkipExistingHEVC`；注定跳过的 HEVC 源白解码。
- **实现**：把参数完整性校验、缩放计算（`-MaxShortEdge` / `-MaxHeight` / 奇偶与 SAR 归一）、`-SkipExistingHEVC` 判定、`outputResolutionClass` 与 `scaleFilter` 整块移到 `$fieldOrder = ...` 与 idet 探测循环之前（这组计算只依赖 `Get-DisplayGeometry` 之后已就绪的 `$displayWidth/$displayHeight/$displayAspect/$sar`，不依赖场序结果）。
- **行为变化**：`InterlacePolicy=skip` 下的隔行 HEVC 源状态由 `SKIPPED_INTERLACED` 变为 `SKIPPED_EXISTING_HEVC`（两者都按 skipped 计、不影响退出码）；`-SkipExistingHEVC` 与 `-MaxHeight`/`-MaxShortEdge` 同用时「需要缩放仍重压」的既有语义保持不变（判定仍带 `-not $needScale`）。

### 三、评估后不做（留待后续）

- **清单指纹 `sample` 第三档（大小 + mtime + 头/中/尾抽样哈希）**：报告自述需要清单兼容设计、未给补丁。现有 `Repair-ResumeManifest.ps1` 已能把 `metadata` 模式下产生的无哈希清单补写回 `hash`（先 `-WhatIf` 再实跑，信任级与 metadata 相同），且新造指纹档要同时改三引擎 `ValidateSet`、清单/CSV/summary/契约和队列适配，成本远大于收益，不做。
- **图片引擎每张源哈希两次**（`ImageWorker.ps1` 首次哈希与发布前二次复核）：`Invoke-OneImage` 已有 try/finally 可挂读锁，但现有图片测试没有「处理期间源被改写」用例，加锁后该语义从「检测到改动 → FAILED」变成「对方写不进去」，需要补测试与文档；收益只在大图 / NAS 场景，本轮不做。
- **音频 hash 模式双读（报告漏项）**：`Compress-Audio.ps1` 编码前同步哈希一次、发布前 `Test-FileFingerprint` 再整读一次，且首读串行挡在编码前，优先级应高于图片双哈希；改动会触碰音频指纹口径，留待后续单独评估。
- **配置建议（不改代码、不改默认值）**：真实长片基线后按批次手动开 `-OverlapVerify`（TUI F10 第 13 项 / `Run-NightBatch -OverlapVerify`）；不用 `-SkipIfEstimatedGainBelowThreshold` 的批可设 `-EstimateSamplePoints 1`（TUI 预估采样「快」档）；只读归档批可临时 `-ResumeFingerprint metadata`，1 TB 级归档按 150 MB/s 机械盘顺序读粗估全量哈希约 2 小时，续跑哈希较慢的问题仍在。

### 四、验证

- `Test-Source-Hash-Background.ps1`：4→11 项（同步重载对照 Get-FileHash、8 GB 稀疏文件 `Cancel` 后 5 秒内落定且终态 Canceled、桩 exit 1 集成断言退出码 1 + 出现 `source-hash-cancel-requested` + 无 `source-hash-abandoned`），本机 11/11 PASS。
- `Test-Interlace-Policy.ps1`：13→16 项（unknown 场序 HEVC MPEG-TS + `-SkipExistingHEVC` 行为用例）；旧版 `VideoRunner.ps1` 负对照失败（日志出现 idet 探测），新代码 16/16 PASS。
- `Test-Media-Contract.ps1`：70→71 项（`Invoke-One` 函数体 AST 顺序断言：HEVC 跳过判定带 `-not $needScale` 且先于 `$fieldOrder` 赋值与 idet 循环），本机 71/71 PASS。
- `Test-Video-Module-Split.ps1` 16/16 PASS（函数基线 90 不变）；`Test-Docs-Consistency.ps1` 151/151 PASS。
## V3.29.147（2026-12-27）V3.29.146 评估后不做的三项落地：sample 第三档 / 图片读锁 / 音频双读消除

**背景**：V3.29.146 §三 把三件事留待后续——清单指纹 `sample` 第三档、图片引擎源文件哈希两次、音频 hash 模式双读；用户指示处理后本轮全部落地（默认口径不变：`-ResumeFingerprint` 默认仍是 `hash`）。

### 一、清单指纹 `sample` 第三档（大小 + mtime + 头/中/尾抽样内容指纹）

- **算法**：`lib\common\CommonHash.ps1` 新增 `Get-SampledFileSha256`——取三段 1 MiB 窗口：头（偏移 0）、中（`max(0, floor(len/2) - 512 KiB)`）、尾（`max(0, len - 1 MiB)`），偏移去重后按升序把实际读到的字节依次送进同一个 SHA-256（小文件窗口重叠只读一次，总读量封顶 3 MiB，与文件大小无关）。`Test-FileFingerprint` 增可选 `-SampleSha256`。
- **模式与清单**：三个引擎 `-ResumeFingerprint` `ValidateSet` 扩为 `metadata,sample,hash`（默认仍 `hash`）。`sample` 口径下：视频清单写 `sourceSampleSha256`、图片清单写 `source.sampleSha256`、音频 sidecar 写 `source.sampleSha256`，`fingerprintMode` 记 `sample`，全量哈希字段按实留空（`sourceSha256` / `source.sha256` 为空）。视频新增 `Get-SampledSourceFingerprint`（独立缓存 `$script:SampleFingerprintCache`，与全量缓存不混用）、`Publish-Output -SourceSampleSha256/-SourceSampleLockHeld`；重叠校验的显式任务对象（`New-VideoJob` / `$makeJob`）同步补齐 `sourceSampleSha256` 与 `sourceSampleLockCanSkipRehash` 两个字段（首轮 CI 的 `Test-Overlap-Verify` 完整性断言发现漏传，已修）；`Invoke-One` sample 口径同样先取 `FileShare.Read` 源读锁再取抽样指纹，锁内取得则发布前跳过抽样复核（`publish-source-rehash-skipped`），锁为缓存或未取得时发布前新鲜抽样比对；`VideoVerify.ps1` `Test-ExistingOutput` 新增 sample 分支与新原因 `MANIFEST_HAS_NO_SOURCE_SAMPLE_SHA256`（内容不符沿用 `SOURCE_CONTENT_CHANGED_SAME_SIZE_SAME_MTIME`，hint 注明只覆盖三段窗口、怀疑时可 `-ResumeFingerprint hash` 复核）。
- **兼容规则**：① 视频与音频的 `metadata` 产物（两种哈希都没有）在 `hash` 与 `sample` 口径下都判 `SKIPPED_STALE_EXISTING`（视频 `MANIFEST_HAS_NO_SOURCE_SHA256` / `MANIFEST_HAS_NO_SOURCE_SAMPLE_SHA256`，音频理由写明缺指纹）；图片的 `metadata` 产物仍记全量 `source.sha256`（V3.29.34 起 mtime 变化时靠它区分 touch 与改写），在 `hash` / `sample` 口径下都退回全量哈希复核、未改动可复用；② `sample` 产物切回 `hash` 判 stale（没有全量 `sourceSha256`，视频原因 `MANIFEST_HAS_NO_SOURCE_SHA256`，图片/音频理由写明缺全量指纹），可用 `-Overwrite` 重压，或 `Repair-ResumeManifest.ps1` 补全量 `sourceSha256`（工具行为不变：对 sample/metadata 清单会补齐并写 `fingerprintMode=hash`）；③ `hash` 清单在 `sample` 口径下**退回全量哈希复核**（至少同等强度，旧归档库不必重压就能换口径续跑）——未改动复用，被改写仍判 stale；④ 图片 `metadata` 口径 mtime 变了时按清单里实际有的指纹类型复核（全量优先，其次抽样），都没有则 stale。
- **盲区（明确写出）**：只覆盖头/中/尾三段窗口，窗口之外的"同大小同 mtime 改写"抓不到；换口径不改变默认值。

### 二、图片引擎读锁跳二次哈希

- `lib\image\ImageWorker.ps1` 的 `Invoke-OneImage`：在 `hash`/`sample` 口径下，取内容指纹**之前**先用 `FileShare.Read` 打开源文件并持有到发布完成（`source-lock-acquired`）；期间 libvips 照常读，其它程序写/删/改名会遇到共享冲突。长度/mtime 检查仍保留，内容哈希不再重算，记 DEBUG `publish-source-rehash-skipped`。拿不到句柄时记 WARN `source-lock-unavailable` 并退回原有发布前二次哈希；`metadata` 口径不加锁；图片沿用旧行为，处理前算一次全量 `source.sha256` 写进清单（供 mtime 变化时区分 touch 与改写），发布前不复核。`finally` 中释放读锁。`lib\image\ImageManifest.ps1` 的 `Get-ResumeDecision` 增加 sample 分支与 `source.sampleSha256`，manifest `source` 节点新增 `sampleSha256`。
- **语义变化**：处理期间源被外部改写从"允许改写、发布前复核发现后 `FAILED`"变为"写不进去，处理照常完成"——与视频侧源读锁取舍一致；已补文档与测试（只读占用不挡锁、读锁阻断外部写入）。

### 三、音频 hash 模式双读消除

- `Compress-Audio.ps1`：`hash`/`sample` 口径下编码前先取源文件 `FileShare.Read` 读锁，per-file 的 `try` 增加 `finally` 释放（编码成功、失败、低收益跳过与取消 `break` 都覆盖）。`hash` 口径仍同步读一次全量哈希，但发布前 `Test-AudioSourceUnchanged` 在持锁时只查长度/mtime 并记 `publish-source-rehash-skipped`，不再整读第二遍——原来"编码前同步一次 + 发布前 `Test-FileFingerprint` 再全读一次"的双读消除；`sample` 口径只算 3 MiB 抽样指纹，无锁时发布前新鲜抽样比对。
- `lib\audio\AudioOutput.ps1`：`Write-AudioSidecar` 增 `-SourceSampleSha256` 并写 `source.sampleSha256`（`metadata`/`sample` 下 `source.sha256` 留空）；`Test-SidecarMatches` 按三档判定（`sample` 对 hash sidecar 退回全量哈希复核，`hash` 对 sample/metadata sidecar 判 stale）。
- **语义变化与测试适配**：编码期间外部改写源文件同样变为共享冲突；`Test-Audio-Encode.ps1` Run J 改为断言"外部同长同 mtime 覆盖被源读锁挡住、源哈希不变、照常 `COMPLETED`、无残留"。拿不到锁（源已被别的程序以读写占用）时记 `source-lock-unavailable` 后哈希步骤读不动源按既有语义 `FAILED`，且不记 `publish-source-rehash-skipped`（Run T 覆盖）。

### 四、验证与文档

- `Test-Resume-Fingerprint.ps1`：16→38 项（视频 9 项：sample 首轮/报告列/清单 `sourceSampleSha256`/不写全量/续跑复用/篡改 stale/切回 hash 判 `MANIFEST_HAS_NO_SOURCE_SHA256`/hash 清单未改动复用/篡改 stale；图片 10 项：sample 首轮/清单字段/读锁两事件/续跑复用/篡改理由指名抽样指纹/切回 hash stale/hash 清单兼容 2 项/只读占用不挡锁/读锁阻断写入；原 16 项保留；另 2 项图片 metadata 清单兼容：清单记全量 sha256 64 位且 `sampleSha256` 空、`sample`/`hash` 口径下退回全量复核均 `SKIPPED_EXISTS`；1 项视频 sample 首轮锁事件：`source-lock-acquired` 带 `fingerprintMode=sample`、`publish-source-rehash-skipped` 出现、无 `source-lock-unavailable`），本机 38/38 PASS。
- `Test-Audio-Encode.ps1`：26→34 项（Run S 五项、Run T 三项，Run J 改为读锁挡改写语义），本机 34/34 PASS。
- `Test-Common-Module-Split.ps1` 公共库函数基线 25→26（`Get-SampledFileSha256`）、`Test-Video-Module-Split.ps1` 90→91（`Get-SampledSourceFingerprint`）；`Test-Image-Module-Split.ps1` 14、`Test-Audio-Module-Split.ps1` 14 不变；`Test-Media-Contract.ps1` 71、`Test-Docs-Consistency.ps1` 151。文档：`README.md`、`docs\CODE-MAP.md`、`CHANGELOG.md`、`VERSION.txt`、`docs\REVIEW-HISTORY.md` 同步；默认值未改。
### 五、复核修正（2026-12-27，V3.29.147 相关提交 review）

- **P3-1 文档与实现不一致（图片 `metadata` 清单）**：`README.md` 等把 `metadata` 产物一概描述为“两种哈希都没有、切 `sample` 判 stale”，但图片引擎的 `metadata` 口径（V3.29.34 起）处理前仍算全量 `source.sha256` 并写进清单（用于 mtime 变化时区分 touch 与改写），实测 `metadata` 产出的图片清单在 `-ResumeFingerprint sample` 与 `hash` 续跑均判 `SKIPPED_EXISTS`。已修正文档与 `ImageManifest.ps1` 注释，并在 `Test-Resume-Fingerprint.ps1` 补 3 项断言（35→38：图片 metadata 兼容 2 项 + 视频 sample 首轮锁事件 1 项）钉住该兼容；视频/音频的 `metadata` 清单确无任何内容指纹，行为与原文一致。
- **P3-2 事件字段名**：`Invoke-One` sample 分支 `source-lock-acquired` 事件的 `cachedHash` 字段语义是“抽样指纹缓存是否命中”，改为 `cachedSample`（该字段无文档/测试契约）。
- **P3-3 文档措辞**：`Get-SampledFileSha256` 的“小文件窗口重叠时只算一次”不准确——实现按起始偏移去重（0/中/尾相同起点只读一次），1–3 MiB 文件不同起点窗口区间重叠时重叠字节按各自偏移重复计入，结果确定、总读量仍封顶 3 MiB；修正 `README.md`、`CommonHash.ps1` 注释与 `CHANGELOG.md`。
- **P3-4 过期口径**：`VERSION.txt` 的 V3.29.147 行把 selftest 写成 296/319（实为 299/322，本轮未改队列 C#），已改为 299/322。
- **验证**：`Test-Resume-Fingerprint.ps1` 38/38、`Test-Overlap-Verify.ps1` 41 项、`Test-Docs-Consistency.ps1` 151/151、`Test-Media-Contract.ps1` 71/71、`Test-Video-Module-Split.ps1` 16/16、`Test-Common-Module-Split.ps1` 15/15 均通过；复核报告归档于 `D:\Project\doc\vibe-coding-review\ffmpeg-batch-encoder\2026-12-27-ffmpeg-batch-encoder-V3.29.147-相关提交review.md`。

## V3.29.148（2026-12-28）代码 review 落地四处：音频发布覆盖 / 跨卷发布原子性 / 队列多根折叠 / runner 凭据权限

**背景**：对 V3.29.147 相关提交做全仓代码审计（runner 安装 + ffmpeg-batch-encoder 仓库），确认 4 处可修项后落地，保持 CLI/清单/CSV 契约不变。

### 一、修复项

- **音频发布覆盖策略（`Compress-Audio.ps1` / `lib\audio\AudioOutput.ps1`）**：原 `Publish-AudioFile -Overwrite:$true` 恒定覆盖，绕过“存在即跳过 / 无 sidecar 不覆盖 / `-ReplaceUntracked`”保护；改为按计划计算 `$allowReplace` 传入，并发竞态下发布瞬间目标已存在（无 sidecar 且未 `-ReplaceUntracked`）记 `SKIPPED_UNTRACKED_EXISTING` 并计入需人工处理（exit 1），其余失败按 `FAILED`。
- **跨卷发布原子性（`lib\common\CommonAtomicFile.ps1`）**：`Publish-FileAtomically` 跨卷回退由“先删目标再移动”改为备份舞步（目标→`.fbe-bak-<8hex>`→移入→成功删备份/失败恢复），避免中断后目标与新文件双失。
- **队列多根折叠（`queue/src/Fbe.Queue.Core/MediaKinds.cs`）**：`keep==0` 分支 `break`→`continue`，同名文件位于多个源根时不再丢同级。
- **runner 凭据权限（`actions-runner/protect-runner-credentials.ps1`，仓库外脚本）**：`.credentials` / `.credentials_rsaparams` ACL 去继承、仅留 owner/SYSTEM/Administrators。

### 二、验证

- `dotnet build` 0 警 0 错；`selftest` 核心 300/0/0（新增多源根同名折叠用例）；`Test-Docs-Consistency.ps1` 151/0；`Test-Publish-Atomically.ps1` 23/0（新增 3 项）；受影响 10 个回归脚本（Publish-RealVolume / Audio-Encode / Audio-Module-Split / Audio-Routing / Audio-Subtitles-Rotation / Common-Module-Split / Media-Contract / Manifest-Chain / Upload-Fit / Resume-Fingerprint）全部 PASS。
- runner 凭据脚本 `-WhatIf` 干跑通过；实测 `.credentials` 的 `Authenticated Users` 为 Modify、`Users` 为 ReadAndExecute（确认问题存在）。

### 三、未处理（留待后续）

- 其余审计发现（workflow 权限最小化与 actions 固定 SHA、QUEUE 日志轮转与 queue_lock 进程识别、README 208 KB 拆分、`run_hidden.vbs` 绕过 restart-on-error 监督恢复等）本轮不处理。