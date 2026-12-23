# 项目方案 — ffmpeg-batch-encoder

本文是这套工具的**设计说明**：为什么这样切分、每条策略守什么底线、下一步往哪走。使用方式、参数、示例见根目录 `README.md`；分辨率数字见 `Resolution-Guide.md`；代码结构见 `docs/CODE-MAP.md`。

当前代码版本 V3.29.128（2026-12-23），配套 FFmpeg 2026-11-11 与 libvips 8.18.8 实测；本文只写架构约束与取舍，逐版变化见 `CHANGELOG.md`，V3.30 的方向与取舍见 `docs/ARCHITECTURE-V3.30.md` 与 `docs/ADR-V3.30.md`。**图片压缩子系统已交付到 Phase 5 的 TIFF/BMP/AVIF 输入 + 基准脚本 + 受限并发**：`Compress-Image.ps1` 支持静态图批量压缩、清单与五态续跑、完整解码验证、CSV/summary 报表，`-MaxWorkers` 默认 1（串行）可按需并发；`Benchmark-Image-Profile.ps1` 用真实流水线跑质量/体积/内存矩阵；实施规格见 `docs/IMAGE-COMPRESSION-PROJECT-PLAN.md`，本文 §10 只写架构约束。

## 1. 目标与边界

目标：把一个装满录屏、手机视频、番剧、MMD 的目录，收敛成"体积可控、能长期存、随时能播"的 HEVC MP4 归档，且**中断可续、失败不污染、源文件永不丢**。

扩展目标（Phase 1/2/3 与受限并发均已落地）：增加一条独立的图片压缩流水线，支持单张、单目录、多目录的静态 JPEG/PNG/WebP 压缩。视频与图片共享批处理约定（日志命名、状态风格、退出码、原子发布），**不共享编码流水线**；规格见 `docs/IMAGE-COMPRESSION-PROJECT-PLAN.md`。

明确的边界：

- 不做媒体库管理（不刮削、不整理剧集、不建索引），不做播放器。文件名与目录结构原样映射到输出。
- 不做转码农场：一次一批，不追求吞吐。视频侧单任务串行（x265 线程池吃满 CPU）；图片侧默认也是文件级串行，只在显式 `-MaxWorkers N` 时起受限的 worker 子进程，每 worker 单 libvips 线程。
- 图片与视频各有独立主脚本、独立清单、独立验证方式；首版不为复用抽公共模块（理由见 §10）。
- 图片首版不处理动图、多页图、RAW、PDF、SVG、HDR/UltraHDR，不自动清除 GPS，不自动缩放或转换格式。
- 不做 HDR→SDR：HDR / Dolby Vision / BT.2020 标签不全的源一律隔离，交人工。
- 不追求"最好画质"，追求"这批归档在十年后打开还能正常播、体积对得起内容"。CRF 与 preset 是经验值，不是竞赛参数。

## 2. 为什么是单文件批处理 + 旁路脚本

这套工具的使用频率是"每季度一次、跑一晚上"，不是常驻服务。因此：

- 编排核心放在 `Compress-Video.ps1` 一个文件里（V3.29.122 时约 5080 行），函数按阶段排列，读一遍就能跟完整条流水线；没有模块拆分、没有插件机制、没有配置中心。唯一的例外是 `lib/Fbe.Common.ps1`（约 730 行）：三个引擎共用的纯函数与发布/清单链工具（路径归一、SHA-256、清单原子写与事务备份、原子发布、原生进程执行器），由图片子系统按“约定对齐”沉淀出来后视频并入——边界是“纯函数可下沉公共库，策略仍各归各引擎”，不是“一切必须塞进主脚本”。
- 图片不挤进这条链路。图片的格式策略、元数据、像素管线、验证方式与视频全不同；往同一文件里加分支，等于同时抬高两边的审查与回归成本。图片单独一个 `Compress-Image.ps1`（约 2650 行），只在“日志/清单/续跑/发布”这些**约定**上与视频对齐，对齐落地的形式就是 `lib/Fbe.Common.ps1` 里的共享实现。
- 变更围绕"一个文件从源到归档"的顺序展开：探测 → 门禁 → 分辨率决策 → 组装 FFmpeg 参数 → 编码 → 校验 → 发布 → 记账。新增策略只在这条链上找落点。
- 旁路脚本各自独立：批量任务编排（`Run-NightBatch.ps1`）、编码器基准（`Benchmark-Profile.ps1`）、日志查询（`Search-Logs.ps1`）、回归与集成测试（`Test-*.ps1`）。它们都调用主脚本或只读日志，不反向依赖。
- 唯一的外部契约是三个产物：CSV 报表、JSONL 事件流、sidecar 清单。任何外部消费方只看这三样，主脚本内部可以自由重构。

被否掉的方向：引入 Python 策略模块、拆成任务调度器、加数据库、加 Web UI。理由一致——维护成本远超收益，且会让"策略只有一份"这个前提失效。

## 3. 归档策略

### 3.1 分辨率：两套口径，禁止混用

- `-MaxHeight`（旧口径）：只卡高度，不看方向。适合"我不在乎宽度，只要不超过 1080 高"的历史用法。
- `-MaxShortEdge`（V3.9，推荐给手机素材）：按旋转后显示尺寸的**短边**封顶，横屏 3840×2160 与竖屏 2160×3840 都落到约 207 万像素。`-MaxHeight` 对竖屏等价于卡长边，会把 4K 竖拍压成 606×1080。

不变的三条硬规则：不放大低分辨率源；奇数尺寸与 SAR≠1 归一到偶数方形像素；旋转 90°/270° 先按显示方向展开再算尺寸。

### 3.2 位深与色彩：能确定的才转

8-bit SDR 4:2:0 → Main / `yuv420p`；10-bit SDR 4:2:0 → Main10 / `yuv420p10le`；其余色度格式（4:2:2、4:4:4、12-bit）直接 `SKIPPED_UNSUPPORTED_FORMAT`。

HDR 的判定要有双重证据才放行：transfer 白名单 + `side_data_list`（mastering display / content light / DOVI）+ `dvhe/dvh1` codec tag。命中即 `SKIPPED_HDR`；BT.2020 primaries 但 transfer 不认识 → `SKIPPED_AMBIGUOUS_BT2020`。理由：HDR 转 SDR 一旦 tonemap 参数不对，画面会比不转更糟，且极难在批量里发现。

色彩标签（primaries / trc / colorspace / range）按源透传，不从 profile 猜。

### 3.3 音频与字幕：不丢，也不假装支持

- 音频：全部音频流逐条映射，按声道数分档兼容（AAC 直通 → ALAC → AAC 回退），不降混。
- 文本字幕：转 `mov_text` 保留内容，放弃 ASS 样式与字体附件。
- 位图字幕（PGS/VobSub）与附件：MP4 装不了，显式记录丢弃，不静默。
- 章节、全局元数据、流语言标签保留。

### 3.4 容器与元数据

MP4 + `+faststart`（网络盘/移动端播放在意首帧），`-map_metadata 0` 带章节与标签，`-fps_mode passthrough` 保 VFR（录屏尤其重要，不重采样时间戳）。

### 3.5 发布：先验证，再原子替换

输出写在 `*.partial.mp4`，全部校验通过后才 `Replace/Move` 到最终名。发布前校验源文件仍在原样（大小 + mtime + SHA-256），防止"编码期间源被移动/改写"导致账实不符。源文件从不删除、从不改写。

### 3.6 续跑与记账

每个输出旁边一份 `<输出名>.mp4.ffmpeg-batch.json` 清单，记录源指纹（大小 + mtime ticks + SHA-256）、编码参数哈希、输出结构、FFmpeg 版本、完成时间。指纹口径由 `-ResumeFingerprint` 决定（V3.15 起默认 `hash`，`metadata` 是"只信大小+mtime"的弱口径）：复制、同步、备份还原都可能让源"字节数相同、mtime 也被写回原值"，只有内容哈希能识别这类替换。重跑时按四态判定：`SKIPPED_EXISTS`（完全一致，零成本跳过）/ `SKIPPED_STALE_EXISTING`（参数或源变了）/ `SKIPPED_INVALID_EXISTING`（结构或解码不过）/ `SKIPPED_UNTRACKED_EXISTING`（有文件无清单，不认领）。

`kitVersion` 保持 `3.8` 不随包版本走：已有已验证输出在升级后仍应免检复用；只有真正影响输出的字段变化才让它失效（V3.9 的 `maxShortEdge` 缺省按 0 读，即为此设计）。

清单自 V3.10 起记录**验证等级**（`validationVersion`、`structureVerified`、`fullDecodeVerified`、`fullDecodeVerifiedAt`、`decodeVerifySkipped`），CSV 对应 `ValidationLevel` 列，只有三态：`FULL_DECODE`（本机确实完整解码过）/ `STRUCTURE_ONLY`（只用 `-NoDecodeVerify` 做了结构校验）/ `UNKNOWN`（旧清单没有这个字段）。续跑按"清单记录 + 本次是否 `-VerifyExistingDecode`"判定等级，`STRUCTURE_ONLY` 不会被续跑升格成 `FULL_DECODE`；summary 分开统计 `manifestMatchedFileCount`、`fullDecodeVerifiedFileCount`、`structureOnlyFileCount`、`unverifiedFileCount`，`verifiedFileCount` 只表示"清单与结构匹配"，不能读成"全部完整解码过"。

清单同时记录显示几何（`sourceSar`/`sourceRotation`/`sourceDisplayWidth`/`sourceDisplayHeight`/`sourceResolutionClass`），续跑直接复用，缺字段的旧清单重新探测源文件——绝不拿编码尺寸冒充显示尺寸，否则 SAR 2:1 的 1280×720 首次按 2560×720 归 QHD、续跑却掉到 HD。

输出路径只由一个函数（`Get-OutputTarget`）推导，批次在编码前做全批次冲突预检：`demo.mp4` 与 `demo。mp4` 都落到 `demo.hevc.mp4` 时整批拒绝，`-Overwrite` 也不放行，不自动改名。宁可让用户改一次文件名，也不能让一个源文件的输出覆盖另一个源文件的归档结果。

### 3.7 可观性

三件产物一次批次生成：CSV（一行一文件，供 Excel/脚本消费）、JSONL 事件（带 event 名与结构化 data，供排查）、summary JSON（批次汇总）。日志写入用 `-LiteralPath`，输出目录含 `[` `]` 全角标点也不会炸。

CSV 的质量参数必须能自我解释：`RateControl` 说明是 CRF 还是 CQP，`QualityTarget` 是喂进去的数值，`QpI`/`QpP` 是 AMF 真正使用的 QP；`CRF` 列只为兼容旧导出而保留。一个个人归档工具几年后再看报表时，不应该需要回忆"这列当年到底是 CRF 还是 QP"。

## 4. 质量门槛

三级验证，逐级加严，任一级失败都不发布：

1. **结构校验**：文件存在且大小合理、分辨率/编码/Profile/位深/色彩/range 与预期一致、时长在容差内、音轨数与字幕数与源一致。
2. **全解码**：`-xerror -f null` 把输出完整读一遍，捕获坏帧与截断。
3. **可选复核**：`-VerifyExistingDecode` 对"本可跳过"的既有输出再做一次全解码，防静默损坏（网盘/坏盘）。

三段超时各管一段，互不替代：`-ProbeTimeoutSeconds` 管 ffprobe 探测（默认 120 秒，坏盘/掉线网络共享不再卡住整批）、`-StallTimeoutSeconds` 管编码期 stdout 静默（默认 600 秒）、`-VerifyTimeoutSeconds` 管全解码（默认 0=关闭）。三者都可以设 0 关闭；Benchmark 有独立的 `-StallTimeoutSeconds`/`-ProbeTimeoutSeconds`。

## 5. 非功能约束

- **只支持 PowerShell 7**：5.1 在 `Stop` 下会把原生命令 stderr 变成终止性异常（已实测），所有脚本加 `#Requires -Version 7.0`；`.ps1` 统一 UTF-8 带 BOM，语法保持 5.1 可解析，便于排查。
- **输出根互斥 + 可选受限并发**：同机并发跑同一输出目录会互相踩清单，用命名 mutex 挡住，撞锁记 `SKIPPED_LOCKED`；互斥量在批次主体的 `finally` 里释放（空输入、`-WhatIf`、预检抛错都会走到），上一个实例被强杀留下的 abandoned 状态由下一个实例接管（`mutex-abandoned-adopted`），不会让输出根永久锁死。图片侧可显式 `-MaxWorkers N` 起 worker 子进程并发，父进程持锁、有效并发受 CPU/内存/文件数三层上限约束；视频侧仍串行。
- **低负载优先**：x265 `pools`/`frame-threads` 可调，默认 8/2；输出盘要求至少等于源大小的剩余空间（CRF 可能比源大，`+faststart` 还要重写一次）。
- **路径安全**：全程 `-LiteralPath`，中文、空格、`[]`、全角标点都走集成测试覆盖。

## 6. 里程碑

| 版本 | 主题 | 关键产出 |
|---|---|---|
| V3.0 | 可观测性 | 日志、进度条、日志检索 |
| V3.2 | 编码面扩展 | 多分辨率档位、10-bit SDR 适配 |
| V3.6 | 审查加固 | 多分辨率策略与安全边界收敛 |
| V3.7 | 几何修正 | 非方形像素缩放、审查问题修正 |
| V3.8 | 清单与续跑 | 清单版本 3.8、旧清单需显式重压、StrictMode 安全读取 |
| V3.8.5 | 路径兼容 | 中文标点/全角分隔符/`[]` 目录 |
| V3.8.7 | AMF 与报表 | AMF 实机验证、跳过行分类补齐 |
| V3.8.8 | 稳定性 | 挂起看门狗、磁盘预检、日志 `-LiteralPath` |
| V3.9.0 | 归档口径修正 | `-MaxShortEdge` 竖屏预算、HEVC 跳过顺序、解码验证超时 |
| V3.10.0 | 归档完整性收口 | 输出路径碰撞预检、清单验证等级、续跑显示几何、探测超时、Benchmark 看门狗 |
| V3.10.1 | 报表口径与一致性 | AMF 质量目标分列（`RateControl`/`QualityTarget`/`QpI`/`QpP`）、Profile 三处一致性测试 |
| V3.11.0 | 图片子系统落地 | 独立 `Compress-Image.ps1`（清单/五态续跑/完整解码验证/报表）、`Search-Logs -MediaType`、28 项静态契约、默认串行的 `-MaxWorkers` 受限并发 |
| V3.12.0 | 图片归档完整性 | `-RequireCompleteFile`、TIFF 输入（含灰度/CMYK/16-bit）、三个专项回归脚本 |
| V3.13.0 | 图片格式扩展 | BMP 与 AVIF 输入、派生目标格式的 alpha 门禁、HEIC 明确拒绝、回归扩到 8 个脚本 |
| V3.14.0 | 图片质量基准 | `Benchmark-Image-Profile.ps1`（PSNR/SSIM/峰值内存）、`Test-Image-Benchmark.ps1`、`docs/IMAGE-QUALITY-BENCHMARK.md` |
| V3.15.0 | 续跑源指纹与稳定性边界 | 默认 `-ResumeFingerprint hash`（视频清单补 `sourceSha256`、图片改按 ticks 比较时间戳）、异常出口统一回收（休眠请求/输出根互斥量/有界进程等待）、完整性门禁 fail-closed、`Test-Resume-Fingerprint.ps1` + `Test-Stability-Bounds.ps1` |
| **V3.15.1** | **旧清单补写工具** | `Repair-ResumeManifest.ps1`（只补同源条目、`-WhatIf`、备份与审计字段）、`Test-Manifest-Migration.ps1`（23 项） |
| V3.16.0 | 线程与温控 | `-DecoderThreads`/`-FilterThreads` 上限、AMF qvbr 档、夜间温控守护、基准矩阵冷却与档位自检 |
| V3.16.1 | 视频最小收益门槛 | `-MinGainPercent`（默认 5）与图片侧对齐，事后判定、产物未发布即删 |
| V3.16.2 | 补丁复核 | 基准测序、多路传感器温控、拒绝整文件覆盖的回归收口 |
| V3.17.0 | GPU 优先与编码前 ETA | `-Encoder auto` 路由（SDR 8-bit→AMF、10-bit→x265）、采样 ETA、`-OutputMode source`、源目录碰撞预检 |
| V3.17.1 | 日志与回退分类 | 关键决策行突出（`-Key`）、AMF 回退按失败原因分流、三条 P2 收口 |
| V3.18.0 | 多点采样与 AMF 画质审计 | 三点中位数体积预估、AMF QP 档 VMAF 与体积对照（`-EstimateSamplePoints`） |
| V3.18.1 | 代码-文档一致性修订 | 8 个脚本补 UTF-8 BOM、CODE-MAP 状态与参数表补齐 |
| V3.18.2 | 一致性固化为测试 | `Test-Docs-Consistency.ps1`（17 项静态契约）、`.gitignore` 补 `.review/` |
| V3.19.0 | 隔行探测、HDR10 直通、可选硬解 | `unknown` 场序三窗 `idet` 探测、HDR10 SEI 逐值重写、`-HardwareDecode d3d11va`/`-HardwareScale`（默认关）、`Performance-Estimates.md` 第 3/4 节实测重写 |
| V3.20.0 | 预估口径与内容类型 VMAF | 采样启动开销先量后扣、采样点数按预计编码耗时占比决定、课程录屏与高动态短视频 VMAF 复核 |
| V3.20.1 | 代码/文档一致性复核 | README/CODE-MAP/REVIEW-HISTORY 四处版本漂移修正、`PROJECT-PLAN` 补十个里程碑、`V3.17-OPTIMIZATION-PLAN` 追记落地情况 |
| V3.21.0 | GPU 引擎与温度采样 | 新 `Measure-Gpu-Counters.ps1`（动态引擎表 + `-ProcessName` + 显存/温度列）与 `Test-Gpu-Counters.ps1`（48 项）；软解/硬解/硬解+720p 三路实测，`vips` 进用户 PATH |
| V3.22.0 | HWiNFO 共享内存温度/功耗 | `Measure-Gpu-Counters.ps1` 增 `-ThermalSource`/`-HwInfoSharedMemoryName`，元素长度自动推导，CSV 追加四列，`Test-Gpu-Counters` 48→92 项（含自建 `Local\` 映射端到端） |
| V3.22.1 | HWiNFO 布局按真机修正 | 元素长度改为取头部值（本机 392/460，非教材 264/316/320）、只读打开（Read 权限）、`℃` 单位与 `GPU Temperature` 归档、值区偏移自洽推导；真机 12 秒采样拿到 Hot Spot 35–37℃ / CPU 封装功耗；测试 92→111 项 |
| V3.21.1 | 批次净值整数溢出 | `[math]::Max(0, <double>)` 绑到 Int32 重载，省下超 2 GiB 时崩溃；新增 `Get-VerifiedSavings`、同类加固四处、契约测试 51→54 项 |

更早的版本见 `CHANGELOG.md`；每个版本的验收都要求：`Test-Regression.ps1` 全过 + 相关单项测试 + 至少一次真实素材端到端（含中断续跑）。

**V3.11.0 交付**：图片压缩子系统（`Compress-Image.ps1` 起始的独立流水线）。方案于 2026-11-30 定稿并在 V3.10.1 基线上复核，Phase 0 引擎验证、Phase 1 核心流水线、Phase 2 清单与续跑、Phase 3 检索扩展与契约校验均已完成（2026-12-01），实施规格见 `docs/IMAGE-COMPRESSION-PROJECT-PLAN.md` §13。首版范围是静态 JPEG/PNG/WebP，不改变任何视频行为，不加公共模块。并发默认关闭（`-MaxWorkers 1`），显式开启后受 CPU/内存/文件数三层限流。当时未交付的基准脚本、格式扩展与自动化回归脚本已由 V3.12.0–V3.14.0 补齐（见上表），V3.15.0 再补上续跑指纹与稳定性边界。

## 7. 路线图（按价值排序，未排期）

1. **VMAF/SSIM 旁路脚本**：抽样算质量分，回答"CRF 20 与 22 差多少"，不回写主流程。**部分覆盖**：质量数据已由 `Performance-Estimates.md` 第 9/14 节手工实测（AMF QP 档、录屏/短视频），但仍是一次性命令，没做成可复用脚本。
2. ~~**图片子系统的 Phase 0（libvips 能力验证）**~~：**已完成（2026-11-30）**。8.18.8 上 28 项契约全部实测，产物是 `Test-Image-Environment.ps1` 与 `docs/IMAGE-FORMAT-POLICY.md`。
   - ~~**Phase 1（核心流水线）**~~：**已完成（2026-12-01）**。产物是 `Compress-Image.ps1` + `image-profiles.json`，支持单图/单目录/多目录/递归、photo/graphics 两档、JPEG/PNG/WebP 互转、autorot、长边缩放、alpha 摆平、编码前碰撞预检、`-WhatIf` 与单文件超时。Phase 2–5 的后续部分（清单与续跑、日志与 `Search-Logs`、基准、格式扩展）均已交付，见 §6 里程碑表。
3. **HDR 只读标注**：不改画面，只在 CSV/manifest 标出 HDR 类型与峰值亮度。**已被 V3.19.0 超越**：HDR10 不只是标注，而是直通编码并重写 SEI；CSV 里仍缺 HDR 类型列，属剩余小项。
4. **AMF 质量对齐**：CQP 与 x265 CRF 不可比，需要固定片源的质量-码率曲线。**基本完成**：V3.18.0 给了 5 个 QP 档的 VMAF/体积/码率，V3.20.0 补了课程录屏与高动态短视频两类内容，仍缺多片源统计曲线。
5. ~~**GPU 引擎/显存/温度采样**~~：**已交付（V3.21.0）**。`Measure-Gpu-Counters.ps1` 旁路采样 Engine 占用、专用显存与温度，实测回答"硬解更快却测不出"的疑问——AMD 驱动只报 `engtype_video`（编解码合并）+ `engtype_3d`，软解路径多出 12.7% 的 3D 上传开销，硬解零拷贝后归零，三条路径视频引擎都接近 100%。温度仍需外部探针（本机无 HWiNFO/LHM）。
6. **libvips 进 PATH**：**已完成（V3.21.0）**。已把 libvips 的 `bin` 目录追加到用户 PATH（原 PATH 已备份），图片脚本不再需要每次传 `-VipsPath`；新开进程即可解析 `vips.exe`/`vipsheader.exe`。
7. **GPU 采样器跟随编码进程自动停**：**队列侧已交付（V3.29.116）**——`Measure-Gpu-Counters.ps1` 新增 `-FollowProcessId`/`-FollowProcessName`（进程退出后再采 `-FollowGraceSeconds`，默认 3 秒，自动停），队列宿主经 `-StopFilePath` 哨兵优雅停止并回填成绩单（见 §6 里程碑）；**手工路径仍未交付**：`-UntilProcessId`（或 `-UntilProcessName`）参数还没有，手工估算时长时仍只能用固定 `-DurationSeconds`。
8. ~~**HWiNFO 共享内存适配**~~：**已交付（V3.22.0）**。`-ThermalSource auto` 默认读 `Global\HWiNFO_SENS_SM2`，按标签取 Hot Spot / Edge / CPU Package / CPU Package Power / GPU Power，CSV 追加 `ThermalHotspotC`/`ThermalEdgeC`/`CpuPowerW`/`GpuPowerW`，探针与 LHM 仍作回退。踩到的坑：元素长度与条数都是头部给的（本机 392/460，教材式 264/316/320 只是旧变体）、这块内存只授读权限、温度单位是 `℃` 而不是 `°C`、免费版共享内存只在启动后 12 小时内有效。
9. **长视频实时 GPU 负载/温控保护**：**温度侧已交付（V3.29.96），利用率限载引擎侧已交付（V3.29.99）**。V3.29.99 起 `-GpuUtilObserve` 只观测、`-GpuUtilWatchdog` 越线按占空比挂起：只算本进程 `videoencode`/`video` 占用，≥`-GpuUtilMaxPercent`（默认 90）连续两拍才越线、回落到阈值-10 才解除，挂起复用温控的 `NtSuspendProcess`（编码进度不丢），计数与事件和温度完全分开、挂起上限不共用。V3.29.96 起 `-ThermalWatchdog` 把温度传感器接进编码循环：每 `-ThermalWatchdogPollSeconds`（默认 30 秒）采一次，到 `-ThermalMaxC` 就 `NtSuspendProcess` 挂起 ffmpeg、回落到 `-ThermalResumeC` 用 `NtResumeProcess` 恢复，挂起超过 `-ThermalWatchdogMaxPauseSeconds`（默认 600 秒）才终止本次编码并判该文件 FAILED、留待续跑（故意抛异常，不走非零退出码，避免误触发 AMF→x265 回退）。挂起期间每个 tick 重置停摆计时器，否则 `-StallTimeoutSeconds` 会把保护当挂死杀掉。**仍是缺口**：① ~~GPU 利用率限载的队列侧透传~~ **V3.29.100 已补**：`BatchSettings` 增 `GpuUtilObserve`/`GpuUtilWatchdog`/`GpuUtilMaxPercent`/`GpuUtilPollSeconds`，`EngineRunner` 视频分支按需派发，TUI F10 第 10 项一点即成（关 / 只观测 / 越线节流），阈值与间隔留 0 走引擎默认；~~越线后对后续文件自动降档~~ **V3.29.103 已补**：`-GpuUtilDownshift`（默认关）在连续 `-GpuUtilDownshiftAfterFiles` 个文件都有越线时把后续文件 QP/CRF 抬一档（默认 QP+4 / CRF+2，最多 2 档），一个不越线的文件就清零重新数、已降的档不回收；降档在参数指纹之前落定，清单记实际用的值，凉机器重跑会按全画质重压；**V3.29.106 真机收尾**：4K 120 秒长片实测走通"占用 100.4% → 降档 → 后续文件 QP 24/26 → 28/30 → 32/34"，同时修掉两处只在真机才暴露的施加错误（偏移写在 `Downshifted` 分支里只在触发那次生效、按"现值 + 一档"算导致第 2 档起原地踏步），现在是"累计档数 × 每档步长、每个文件都从基线施加"的持久偏移；同时确认「连续两拍」是按单个文件累计的，短片段（几秒到十几秒编完）永远凑不出两拍，降档只在长视频上生效。**队列侧 V3.29.104 也补上了**：`BatchSettings` 增 `GpuUtilDownshift` 与四个档位字段（0 = 走引擎默认），`EngineRunner` 派发开关、观测/节流都没开时自动补 `-GpuUtilObserve`（否则引擎启动即拒），TUI F10 第 11 项「后续文件降档」。至此第 9 条功能面收尾；② ~~队列侧没有透传温控参数~~ **V3.29.98 已补**：`BatchSettings` 增 `ThermalMaxC`/`ThermalResumeC`/`ThermalRequireSensor`/`ThermalWatchdog`，`EngineRunner` 视频分支按需派发，TUI F10 一点即成（关 / 85℃ 仅文件之间 / 85℃ 加编码中挂起），设一次记住、无人值守入口一并继承。**温度保护与利用率限载是两件事，不能互相替代**；`README.md` 里「温控默认只在文件之间生效」这句话在没开 `-ThermalWatchdog` 时仍是边界。 **V3.29.109 / V3.29.110 收尾**：温控也补了命令行一次性开关（`--thermal-max-c` / `--thermal-resume-c` / `--thermal-watchdog` / `--thermal-require-sensor`），"缺阈值"与"回差挂反"两种组合在入队前拦；真机验过节流的占空比语义——4K 270 秒样片跑出 `gpu-util-high` 99.7% → 挂起 10 秒 → `gpu-util-duty-resume`「让 ffmpeg 跑 40 秒」（`DutyOn` 默认值路径），整片 2.66x 编完、FULL_DECODE 通过；采样读到无效样本的抖动已在 V3.29.108 用 3 次重试兜住。**组合矩阵 V3.29.122 已收官（唯一已知行为级开放风险清零）**：真机 6 场景（两单开对照 + 先节流后温控、先温控后节流、恢复时仍在 DutyOff、取消/异常退出）断言 25/25 全过——双守护计数独立、挂起上限互不重置、温度恢复后照常走占空比、取消路径记账完整且无 `.partial` 发布；矩阵还暴露并修复了一个引擎缺陷：点源 `Measure-Gpu-Counters.ps1 -LibraryOnly` 时库参数块默认值覆盖引擎侧温控探针参数（`ThermalProbeCommand`/`ThermalProbeArguments`/`ThermalJsonField`），双守护同开时探针被静默清空、温度保护失效，修复为点源前快照、点源后写回；回归沉淀进 `Test-Thermal-Guard.ps1`（36→41 项）。详见 CHANGELOG V3.29.122 与 `docs/ISSUES.md` P-003（已解决）。
10. **可靠性与可维护性专项（2026-12-20 重构评估，Phase 0–3 已交付、Phase 4 部分交付）**：按评估报告冻结基线并先修可靠性——六个 dotnet 桩测试的目标框架改为跟随项目声明 `net10.0`（不再看已装运行时）、`EngineContract` 拒绝带 `schemaVersion` 却缺 `engine` 的结果、`EngineRunner` 启动进程即进入统一 try/finally 所有权边界（含 `Assign` 异常注入自检）、新增真实卷发布回归（本机 NTFS 跨卷 + FAT32 可移动卷）。**V3.29.124–125 已落地 Phase 1 全部**：`Compress-Video.ps1` 拆为入口 + `lib\video\*.ps1` 11 个职责模块（78 个函数），随后 `Compress-Image.ps1`（50 个函数 / 11 模块）、`Compress-Audio.ps1`（24 个函数 / 6 模块）、`Measure-Gpu-Counters.ps1`（14 个顶层函数 / 2 模块）与 `lib\Fbe.Common.ps1` 兼容入口（25 个函数 / `lib\common` 6 模块）完成拆分，外部行为不变，见 `docs/ISSUES.md` P-005。**Phase 2 已交付（V3.29.126）**：队列服务/引擎运行器/自检拆分与 3.4 并发状态收敛。**Phase 3 已交付（V3.29.127）**：RunReport（`run-summary.*` / `jobs.csv` / `events.jsonl` / `environment.json` / `settings-snapshot.json` / `engine-versions.json` + 日志与清单副本）、Review Bundle（媒体永不打包 + 路径脱敏）与 Worker 自动归档，CLI `report`/`bundle`、TUI `Ctrl+B`。**Phase 4 部分**：报告把资源节流与主动降质分开统计；**V3.29.128（2026-12-23）** 完成代码评审批次 1 修复（脱敏覆盖正斜杠/`file:///`/机器名/用户名段、未完成批次保留队列事件、质量列按实际速率控制与清单验证级别解析、跳过项单列统计、`jobs.csv` 带 BOM、重生成清理 `logs/`/`manifests/`），批次 2/3 已在 V3.29.128 内处理；真实素材质量基准集（AMF CQP vs x265 CRF 实际质量/体积/速度）、图片内存曲线与真机矩阵仍待真实素材/设备，长期验证清单见 `docs/ENV-VERIFICATION-MATRIX.md`，完整复核记录见 `docs/REVIEW-HISTORY.md`。

图片子系统后续阶段（主流程 → 续跑与日志 → 批次编排 → 基准 → 格式扩展）不在此处重复，见 `docs/IMAGE-COMPRESSION-PROJECT-PLAN.md` §13。

~~ffprobe 超时~~：V3.10.0 已用 `-ProbeTimeoutSeconds` 关闭（探测、编码、全解码三段各有超时）。

~~AMF 报表字段~~：V3.10.1 已加 `RateControl`/`QualityTarget`/`QpI`/`QpP`，`CRF` 保留为兼容列。

~~Profile 单点定义~~：V3.10.1 用 `Test-Profile-Consistency.ps1` 保证三处一致，仍不抽公共模块（脚本要能单独拷走）。

已完成：三份历史审查（`CODE-REVIEW.md`、`REVIEW-V3.8.6.md`、`CONSISTENCY-AUDIT.md`）合并为 `docs/REVIEW-HISTORY.md`，仓库根目录只保留使用手册与策略说明。

明确不做：HDR→SDR 自动转码、转码农场式的多任务并发（图片侧只有显式 `-MaxWorkers` 的受限并发）、GUI、容器化。

## 8. 文档职责

| 文件 | 职责 | 读者 |
|---|---|---|
| `README.md` | 使用手册：参数、示例、已知限制、故障处理 | 使用者 |
| `Resolution-Guide.md` | 分辨率策略与档位换算 | 调参的人 |
| `docs/PROJECT-PLAN.md` | 本文：设计意图、边界、路线图 | 维护者 |
| `docs/CODE-MAP.md` | 视频代码结构、流水线落点、改动触点；§10 为图片流水线代码地图（Phase 2/3 + 并发 + 手工验证矩阵） | 改代码的人 |
| `docs/ENV-VERIFICATION-MATRIX.md` | 真实环境与长期验证矩阵：跨卷/FAT/SMB/异地打包机、图片大图与元数据、视频 HDR 与质量曲线、历史目录等真机验证的状态与证据 | 安排真机验证与发布前核对的人 |
| `docs/IMAGE-COMPRESSION-PROJECT-PLAN.md` | 图片子系统实施规格：引擎事实、CLI、格式策略、manifest、验证、阶段与验收 | 图片实现者 / Code Agent |
| `docs/REVIEW-HISTORY.md` | 审查记录合并版：V3.8 → V3.11.0 每轮发现、处理、仍开放的限制；§8 为图片方案复核与实现期自查 | 追溯决策的人 |
| `CHANGELOG.md` / `VERSION.txt` | 变更日志与一致性声明 | 升级前核对 |

## 9. 变更规则

1. 改行为必须同时动四处：代码、`CHANGELOG.md`、`README.md`（面向用户的描述）、受影响的测试。只改代码的 PR 视为未完成。
2. 影响输出字节的改动要评估 manifest 兼容性：能靠"缺省值"兼容就不动 `kitVersion`；必须失效旧输出时在 CHANGELOG 写明重压范围。
3. 新参数必须回答三个问题：与既有参数是否冲突（要显式报错）、是否进 manifest（影响续跑判定）、是否进 CSV/summary（影响事后核对）。
4. 回归门槛不变：`Test-Regression.ps1` 全绿 + 至少一个针对新行为的断言。
5. 跨媒体改动先问"另一条流水线会不会被带坏"：日志文件名、CSV 列、状态枚举、退出码语义一旦共享，就必须同时跑两条线的回归；`Search-Logs.ps1` 的改动尤其如此，它的状态与 Profile 白名单是硬编码的。

## 10. 图片扩展的架构约束（Phase 2/3 已落地）

1. **独立入口**：图片处理只放在新增的 `Compress-Image.ps1`，不得把 JPEG/PNG/WebP 的参数与元数据判断塞进视频 `Invoke-One`。✅ 已遵守。
2. **不抽公共模块**：首版不新增 `.psm1`；两边的行为一致性由 `Test-Media-Contract.ps1` 静态比对（同 `Test-Profile-Consistency.ps1` 的思路），而不是共享代码。✅ 已遵守（`Test-Media-Contract.ps1` 已交付，28 项）。
3. **引擎锁定**：libvips 8.18.8 Windows x64 的 `x64-all` 构建。版本、loader 能力、`vipsheader` 是否存在必须由 `Test-Image-Environment.ps1` 实测，不信文档、不自动下载。✅ 已遵守（不自动下载，缺失即失败）。
4. **格式保守**：首版只支持静态 JPEG/PNG/WebP；GIF/APNG/动画 WebP/多页 TIFF 显式跳过，绝不只取第一帧。✅ 已遵守（APNG 靠自扫 `acTL`）。
5. **默认不改像素语义**：保留源格式、原始尺寸、ICC 与 EXIF；转格式、缩放、清元数据都要显式参数。透明图转 JPEG 必须显式给背景色，且由 `flatten` 实现（`jpegsave` 会静默丢 alpha）。✅ 已遵守（`-AlphaBackground` 未给则启动即报错）。
6. **清单与策略版本独立**：`<output>.image-batch.json` + `schemaVersion`/`imagePolicyVersion`，绝不复用视频 `kitVersion=3.8`。✅ 已遵守（schemaVersion=1，`policySignature` 覆盖会改变产物字节的决策）。
7. **日志外形一致、内容分家**：`batch-image-*` / `events-image-*` / `report-image-*` / `summary-image-*` / `vips-*`；`Search-Logs` 用 `-MediaType` 同时容得下两类报告（图片 CSV 与视频 CSV 列模板分开）。✅ 已遵守。
8. **资源口径**：默认文件级串行；并发必须显式 `-MaxWorkers N`，且每 worker 单 libvips 线程、优先级 BelowNormal、有效并发受 `min(8, 逻辑核-1)` 与空闲内存 45% 限制（Phase 0 实测单图 1 vs 8 线程无收益）；不启用 GPU，不与视频夜间批次共用输出根。✅ 已遵守。
9. **先验证再实现**：Phase 0（方向、ICC、Alpha、页数、全解码）不通过，不写主脚本；细节以 `docs/IMAGE-COMPRESSION-PROJECT-PLAN.md` 为准。✅ 已遵守。
10. **不提前宣布支持**：只写已交付的能力。当前对外口径是"静态图批量压缩可用，清单/五态续跑/完整解码验证/报表、受限并发（默认串行）、基准脚本、TIFF/BMP/AVIF 输入与自动化回归均已交付；JXL 与 RAW 仍不支持"，`SKIPPED_EXISTS` 只在清单、源指纹、策略签名、产物结构全部对得上时才出现。✅ 已遵守。




