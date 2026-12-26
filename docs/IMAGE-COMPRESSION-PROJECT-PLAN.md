# 图片压缩子系统工程方案

> 状态：**方案已定稿；Phase 0（引擎能力验证）、Phase 1（核心流水线）、Phase 2（清单/续跑/验证/报表）、Phase 3（检索扩展与契约校验）、受限并发（`-MaxWorkers`）、Phase 4（基准脚本 `Benchmark-Image-Profile.ps1` + `docs/IMAGE-QUALITY-BENCHMARK.md`）、Phase 5 的 TIFF/BMP/AVIF 输入已完成、HEIC 判定为构建阻断（2026-12-01），已随 **V3.13.0** 定版，Phase 4 随 **V3.14.0** 定版（2026-12-01）**。已存在：`Test-Image-Environment.ps1`、`Compress-Image.ps1`、`image-profiles.json`、`Test-Media-Contract.ps1`、`Benchmark-Image-Profile.ps1`，`Search-Logs.ps1` 已支持 `-MediaType`。JXL 与 RAW 的能力边界已实测并记录在 `docs/IMAGE-FORMAT-POLICY.md` §4.9（JXL 写端不支持 alpha，RAW 未验证且不计划实现）。本文其余章节是 Phase 5 剩余格式与编排脚本的目标规格，**不要因为写了就以为已经实现**。
> 基线代码：定稿时的 `ffmpeg-batch-encoder` **V3.10.1**（`Compress-Video.ps1` 1595 行；`kitVersion=3.8`）。**复核基准（2026-12-04）**：仓库已到 **V3.20.0**，视频侧新增 GPU 优先路由、编码前 ETA、HDR10 直通、隔行探测与可选硬解；图片侧代码与清单 schema 未变（`schemaVersion=1`），13 个图片/混合套件在 V3.20.0 复跑全绿（`Test-Stability-Bounds`、`Test-Manifest-Migration`、`Test-Resume-Fingerprint` 含在内）。`kitVersion` 仍是 3.8，两条流水线的清单版本互不复用。
> 目标平台：Windows 11 x64、PowerShell 7（5.1 明确不支持）。
> 主引擎：libvips **8.18.8** Windows x64 预编译包（版本策略见 §3.1）。
> Phase 0 实测结果见 `docs/IMAGE-FORMAT-POLICY.md`（28 项契约全部实机复现，含 5 条会被写错的关键事实）；Phase 1 的实际形态与偏差见 §13 的 Phase 1 小节。
> 本文读者：实现者、Code Agent、代码审查者、项目维护者。

视频侧的边界、里程碑见 `docs/PROJECT-PLAN.md`；现有视频代码结构见 `docs/CODE-MAP.md`；本方案与历次审查的关系见 `docs/REVIEW-HISTORY.md` §8。

---

## 0. 本版修订（相对基于 V3.9.0 的初稿）

初稿写于 V3.9.0 快照（`Compress-Video.ps1` 1435 行），本版按 V3.10.1 逐条复核后重写；第 17–24 条是 Phase 0 在 8.18.8 上实测后追加的修正。修订点全部是"会让实现走错路"的，不是措辞润色。

| # | 初稿内容 | 问题 | 本版处理 |
|---|---|---|---|
| 1 | 基线写 V3.9.0，`Compress-Video.ps1` 1435 行 | 仓库已到 V3.10.1（1595 行），且 V3.10 新增碰撞预检、验证等级、探测超时、Benchmark 看门狗 | 全文按 V3.10.1 重述；视频侧新增能力一律视为"图片必须对齐"的既有约定（§2.1、§9） |
| 2 | "截至 2026-11-30，8.18.8 是最新稳定版，8.19.0-rc4 是预发布" | **8.19.0 正式版已于 2026-11-30 11:41 UTC 发布**（非预发布），该断言在定稿当天即已过期 | 改为"锁定 8.18.8 + 明确的复核与升级条件"，不再声称"最新"（§3.1） |
| 3 | 只说"选择适合常用格式的构建，web 构建更精简" | Windows 包有 `x64-all`（19.0 MB）与 `x64-web`（10.9 MB）两种组合，选错会缺 loader | 首版固定 `vips-dev-x64-all-8.18.8.zip`；`web` 构建仅在环境测试逐格式通过后才可替换（§3.2） |
| 4 | "转 JPEG 未指定 `-AlphaBackground` 必须拒绝" | 方向对，但没写实现路径。libvips 文档明确 `jpegsave` 保存前**自动转换为 RGB/Monochrome/CMYK**，四通道输入会被静默丢 alpha，不会报错 | 必须显式 `flatten` 后再保存；禁止依赖 jpegsave 的隐式转换（§6.4） |
| 5 | Profile JSON 里 `"png": { "lossless": true }` | PNG 恒无损，`pngsave` 没有 `lossless` 参数，该键只会误导实现者 | 删除；改为记录 `compression`（0–9，默认 6）与 `palette`（需 libimagequant，见 §3.3）（§5.2） |
| 6 | "通过 `--vips-concurrency` 或 `VIPS_CONCURRENCY` 等官方方式控制线程" | `VIPS_CONCURRENCY` 在 v8.18.8 的 `tools/vips.c`、`iofuncs/init.c`、`threadpool.c` 中均不存在；真正的上限开关是 `VIPS_MAX_THREADS` | 只认 `--vips-concurrency N`（全局选项，注册于 `iofuncs/init.c`），并用 `VIPS_MAX_THREADS` 兜底上限（§3.4） |
| 7 | 完整解码验证"可以评估 `vips avg`……需实际验证会强制读全图" | 漏掉更关键的一半：读全图不等于**解码错误会让进程失败**。libvips 默认把损坏数据当 warning 继续 | 增加 `--vips-fatal`（官方语义："abort on first error or warning"）作为失败开关，并用截断样本验证退出码（§10.1） |
| 8 | 编码只写一次 `vips` 调用，直接产出 `photo.partial.webp` | 方向规范化 + 透明合成 + 缩放 + 保存不是一条命令能完成的（`vips` CLI 无管道），中间 `.v` 文件必须纳入临时文件、清理与磁盘预算 | 明确两段式调用链与 `*.partial.*.v` 中间产物规则（§7.3） |
| 9 | `SKIPPED_NOT_SMALLER` 默认拒绝发布变大输出 | 与"显式 `-TargetFormat PNG`"直接冲突：JPEG→PNG 必然变大，用户明确要求却被工具拒绝 | 显式目标格式时豁免体积门槛，只记 `LargerThanSource=true`（§5.5） |
| 10 | 空批次退出码"需在实现前统一确定" | 视频侧早已定：0 个候选 → `batch-empty` → exit 2，`Run-NightBatch` 视为"不计失败" | 直接照抄同一口径，不再留开放项（§9） |
| 11 | §16 提到 `imagePolicyVersion` | §8.1 的 manifest schema 里没有这个键，实现者会猜测放哪儿 | manifest 顶层增加 `imagePolicyVersion`，与 `schemaVersion` 分开（§8.1） |
| 12 | 只在 §11.1 写"禁止视频与图片共用输出目录" | 没规定自己的互斥实现，两个图片批次并发仍会互相覆盖清单 | 批次级命名 mutex（`Global\` + 输出根哈希，`Local\` 回退）（§11.2） |
| 13 | "通过契约测试保持行为一致" | 文件规划里没有这个测试，等于没有落地手段 | 新增 `Test-Media-Contract.ps1`，比照 `Test-Profile-Consistency.ps1` 的做法（§12、§14） |
| 14 | `-FileTimeoutSeconds` 默认 0（关闭） | 视频侧对"可能永不返回的原生进程"一律给默认超时（探测 120 s、挂起 600 s）；图片单文件同样会挂死整批 | 默认 600，0=关闭（§5.3） |
| 15 | Phase 0 交付物写成"`IMAGE-FORMAT-POLICY.md` 或本方案记录" | 两种交付物会导致 Phase 0 结束后没有可引用的能力矩阵 | Phase 0 固定交付 `docs/IMAGE-FORMAT-POLICY.md`（§13） |
| 16 | §8.5 只说 Search-Logs"按字段存在性处理" | 现实现还有两处硬编码白名单（`-Profile` 只认 live/movie/mmd、`-Status` 只认 13 个视频状态），不改会直接 `throw` | 明确列出三处必改点 + 报告命名（§8.5） |
| 17 | 把 `n-pages` 当作检测动画的通用手段 | **APNG 的 `n-pages` 根本不存在**：源文件有 `acTL`，libvips 只读第一帧且 exit=0，转存后动画静默消失。GIF/WebP/多页 TIFF 则正常 | APNG 改为"自扫 PNG chunk 里的 `acTL`"，单列必拦输入（§7.1、§9） |
| 18 | §7.3 示例写 `vips copy … --keep=all --Q 85` | `copy` 不接受 `--keep`，实测直接 `Unknown option --keep`、exit=1 | 改为 `vips copy in "out.jpg[keep=all,Q=90]"` 或直接用 `jpegsave`（§7.3） |
| 19 | "`--vips-fatal` 会非零退出" | 退出码是崩溃码 `0xC0000409`（有符号 -1073740791），不是 1；且不误杀带尾随垃圾的合法文件 | §10.1 只判"≠0"并记录原始码，禁止写"!=1 才算失败"（§10.1） |
| 20 | 并发靠 `--vips-concurrency`，文件级串行 | 24 MP 单图 1 线程 475 ms、8 线程 477 ms；4 进程并行 2.81x。线程数只抬高内存（32→51 MB） | 改为进程级并发 `-MaxWorkers` + 每子进程 `--vips-concurrency 1`（§11.1） |
| 21 | "`autorot` 移除 orientation 标签" | 实测为**归一到 1**（字段仍在），8/8 方向档正确 | 验证断言改为"值必须为 1"，不写"字段不存在"（§6.3、§10.1） |
| 22 | `n-pages` 视作普通字段 | 单页文件上字段不存在且 `vipsheader` exit=1，与"读坏了"共用同一退出码 | 按"字段缺失=1 页"处理，用 stderr 文本区分真错误（§10.1） |
| 23 | 未讨论 HEIC 输出 | 该构建 `heifsave` 写 `.heic` 直接 `Unsupported compression`；写 AVIF/ JXL 正常 | 输出能力表标注 HEIC 不可写，需求直接拒绝而非留 TODO（§4.2） |
| 24 | 未讨论 CMYK 转换精度 | CMYK JPEG 转 PNG 自动变 sRGB，且是朴素换算（与显式 `colourspace` 同值，不经 ICC） | 只做直通或显式转换，并记录 `colorConversion=naive-cmyk-to-srgb`（§6.2） |

---

## 1. 目标与非目标

### 1.1 目标

在不改变现有视频行为的前提下，增加一条**独立**的图片压缩流水线：

- 支持单张图片、单目录、递归目录、多目录批量。
- 首版支持静态 JPEG、PNG、WebP；默认保留源格式、原始分辨率、重要元数据。
- 只有显式参数才转格式、缩放、清除元数据。
- 输出目录映射、全批次碰撞预检、断点续跑、覆盖控制、临时文件、验证后原子发布。
- 逐文件记录耗时、源/输出字节、节省比例、验证等级。
- 复用视频侧的操作约定：PowerShell 7、串行批次、CSV + JSONL + Summary、sidecar 清单、明确状态与退出码。
- 图片走 CPU、文件级串行、内部线程受限，不与视频编码争抢资源。

### 1.2 非目标（首版不做）

- 不做 GUI、相册管理、去重、人脸识别、标签、索引。
- 不做云端处理、网络 API、自动上传。
- 不做文件级并发（libvips 内部线程单独限制）。
- 不做 GIF/APNG/动画 WebP 重编码；不允许静默只保留第一帧。
- 不做多页 TIFF、RAW/DNG、PDF、SVG、PSD。
- 不自动转 WebP/AVIF，不自动降分辨率。
- 不做 HDR/UltraHDR/gain-map 的色调映射。
- 不承诺不同格式的 Quality 数值视觉等价。
- 不引入 Python、数据库、GUI 框架、常驻服务、插件系统。
- 不为复用先重构 `Compress-Video.ps1`。

---

## 2. 架构决策

### 2.1 当前视频侧事实（V3.10.1，图片必须对齐的既有约定）

- `Compress-Video.ps1` 1595 行，单文件一条流水线；`Invoke-One` 12 步；源文件只读。
- 输出先写 `*.partial.mp4`，结构 + 全解码校验通过、且源指纹未变才 `Replace/Move`。
- 每个输出旁一份 `<输出>.ffmpeg-batch.json` 清单，`kitVersion=3.8` 固定不随包版本走。
- 续跑四态：`SKIPPED_EXISTS` / `SKIPPED_STALE_EXISTING` / `SKIPPED_INVALID_EXISTING` / `SKIPPED_UNTRACKED_EXISTING`。
- 自 V3.10 起清单记录**验证等级**（`validationVersion`/`structureVerified`/`fullDecodeVerified`/`fullDecodeVerifiedAt`/`decodeVerifySkipped`），CSV 有 `ValidationLevel` 三态（`FULL_DECODE`/`STRUCTURE_ONLY`/`UNKNOWN`），summary 拆分四个计数。
- 自 V3.10 起批次在编码前做**输出路径碰撞预检**（`Get-OutputTarget` + `Assert-NoOutputCollision`），冲突整批拒绝，`-Overwrite` 不豁免。
- 三段超时互不替代：`-ProbeTimeoutSeconds`（120）、`-StallTimeoutSeconds`（600）、`-VerifyTimeoutSeconds`（0=关）。
- 日志产物：`_logs/report-<runId>.csv`、`events-<runId>.jsonl`、`summary-<runId>.json`、`ffmpeg-<runId>.log`。
- Profile 参数存在三处（主脚本、Benchmark、`profiles.json`），靠 `Test-Profile-Consistency.ps1` 静态比对，不抽公共模块。

### 2.2 决策：两条独立流水线，共享契约，不先抽公共模块

```text
Media Batch Encoder（仓库现有定位的扩展）
│
├── 视频流水线（现状，不改）
│   ├── Compress-Video.ps1 / Run-NightBatch.ps1 / Benchmark-Profile.ps1
│   └── ffmpeg · ffprobe · HEVC MP4 · kitVersion 3.8
│
├── 图片流水线（Phase 2 已落地）
│   ├── Compress-Image.ps1（已交付） / Benchmark-Image-Profile.ps1（Phase 4 已交付） / Run-ImageBatch.ps1（暂不做，多根已由 -InputPath 支持）
│   └── vips · vipsheader · JPEG/PNG/WebP · imagePolicyVersion 1 · manifest schemaVersion 1
│
└── 共享约定（先统一契约，不先统一代码）
    ├── PowerShell 7 / -LiteralPath / 串行执行 / 命名 mutex
    ├── CSV + JSONL + Summary + sidecar 清单（图片侧已对齐）
    ├── 源只读 / 临时文件 / 验证后原子发布 / 五态续跑（图片侧已对齐）
    ├── 状态枚举与退出码语义
    └── 文档、版本、回归规范
```

**不新增 `Common.psm1`、`Image-Helpers.psm1` 或模块框架。** 理由与 V3.10.1 的 Profile 决策同源：每个脚本必须能单独拷走使用；抽公共模块会同时改变视频侧的作用域、StrictMode、原生命令调用、异常处理和清单逻辑，风险远高于少量重复。

代价是"两份约定会漂移"，控制手段是**契约测试**而不是共享代码——与 `Test-Profile-Consistency.ps1` 同一思路：静态读取两边脚本的状态枚举、CSV 必需列、日志文件命名、退出码语义，不一致即失败。

### 2.3 项目名称

保留仓库名 `ffmpeg-batch-encoder`，避免变更 URL、clone 路径和既有文档链接。文档中用"Media Batch Encoder（扩展定位）"描述整体能力。真的加入音频流水线后再讨论改名。

---

## 3. 引擎选型

### 3.1 libvips 版本策略

首选 **libvips 8.18.8**（Windows x64 预编译包）。

已核对的事实（2026-11-30 21:23 CST，GitHub Releases API）：

| 版本 | 发布时间（UTC） | 性质 |
|---|---|---|
| v8.19.0 | 2026-11-30 11:41 | 正式版，发布不足 12 小时 |
| v8.18.8 | 2026-11-27 15:23 | 上一稳定维护版（含多个 loader 安全修复） |
| v8.19.0-rc4 | 2026-11-28 14:50 | 预发布 |

**结论：锁 8.18.8。** 8.19.0 是当前正式版，但发布不到半天、未经过任何实机验证；本项目的历史做法是"锁定已实测的版本，而不是锁最新的版本"。文档不写"最新稳定版"这类会过期的话，只写"锁定版本 + 复核入口"。

升级条件（写进变更规则，避免下次又靠印象判断）：

1. 目标版本正式发布 ≥ 2 周，且 `build-win64-mxe` 有同版本 x64 资产。
2. `Test-Image-Environment.ps1` 在目标版本上全格式通过。
3. `Test-Image-Regression.ps1`（现 15 组 / 49 项）+ `Test-Image-Metadata.ps1`（已交付，现 25 项）全绿，且抽样比对新旧版本输出字节/像素差异（记录到 `docs/IMAGE-QUALITY-BENCHMARK.md`）。
4. manifest 里 `engine.version` 变化不自动让旧输出失效——只有像素或字节口径改变才升 `imagePolicyVersion`。

官方资料：<https://www.libvips.org/install.html> · <https://github.com/libvips/libvips/releases/tag/v8.18.8> · <https://github.com/libvips/build-win64-mxe/releases/tag/v8.18.8>

### 3.2 Windows 包选择

同一版本提供多个组合，**首版固定 `vips-dev-x64-all-8.18.8.zip`（19.0 MB）**：

| 资产 | 大小 | 首版用途 |
|---|---|---|
| `vips-dev-x64-all-8.18.8.zip` | 19.0 MB | **唯一支持包**：格式最全 |
| `vips-dev-x64-web-8.18.8.zip` | 10.9 MB | 可选：先由环境测试逐格式验证，缺 loader 则不得替换 |
| `vips-dev-x64-web-8.18.8-static*.zip` | 9.1 MB | 不使用（静态链接变体，排查困难） |

选择原则：**格式能力优先于体积**。web 构建省下的 8 MB 换来的是"某天遇到 HEIC/PDF loader 缺失"，与本项目"不静默降级"的取向冲突。

安装由用户手动下载解压，项目不内置第三方二进制、不自动下载执行远程文件。

### 3.3 已核实的保存契约（写代码前必须知道）

以下均来自 libvips 8.18 官方 API 文档，实现时不要再凭印象：

| 操作 | 参数 | 语义与默认值 | 对方案的影响 |
|---|---|---|---|
| `jpegsave` | `Q` | 0–100，**默认 75** | 必须显式传 Q，否则"Q=85"这个 profile 只是文档里的愿望 |
| `jpegsave` | 色度抽样 | Q ≥ 90 时自动禁用色度抽样；`subsample_mode` 可强制 | 照片档 Q=85 仍走 4:2:0，属预期 |
| `jpegsave` | 通道 | **保存前自动转换为 RGB / Monochrome / CMYK** | 四通道输入会静默丢 alpha → 见 §6.4 |
| `jpegsave` | `optimize_coding` / `interlace` | Huffman 优化 / 渐进式 | 首版不开（体积差很小，耗时可观） |
| `pngsave` | `compression` | 0–9，**默认 6**；PNG 恒无损，无 `lossless` 参数 | profile 只描述"压缩努力"，不描述"质量" |
| `pngsave` | `palette` | 需 libvips 编译时启用 libimagequant | 首版 `palette=false`，是否可用由环境测试探测 |
| `pngsave` | 位深 | >1 字节/样本写 16-bit PNG | 16-bit 源不会被砍成 8-bit |
| `webpsave` | `Q` | 0–100，**默认 75**；默认有损 | 同 jpegsave，必须显式 |
| `webpsave` | `effort` | **0–6，默认 4** | profile 里的 4/6 合法 |
| `webpsave` | `lossless` / `alpha_q` | 无损开关 / alpha 质量 1–100，默认 100 | graphics 档用 lossless |
| `webpsave` | `exact` | 保留透明像素的 RGB 值 | 归档向场景应开；否则"alpha 保留了，但透明区颜色被改写" |
| 全部 saver | `keep` | `VipsForeignKeep` 位标志：none/exif/xmp/iptc/icc/other/**gainmap**，`ALL=63` | PreserveAll 必须**显式** `keep=all`；8.18.8 实测默认就是 all，但不依赖默认值（§6.1） |
| 全部 saver | `keep` 的写法 | `jpegsave … --keep all` 可用；**`copy` 不接受 `--keep`**，只能写进输出名 `out.jpg[keep=all,Q=90]` | 实现里两个入口的参数字面量不同，共用同一份"选项拼装"函数时必须区分（§7.3） |
| `autorot` | — | 按 EXIF Orientation 旋转/镜像；实测把 orientation **归一到 1**（字段仍存在，非删除） | 方向策略的实现基础；验证断言"值为 1"而非"字段不存在"，见 §6.3 |

以上"实测"列均来自 `Test-Image-Environment.ps1` 在 8.18.8 上的运行结果，逐条证据见 `docs/IMAGE-FORMAT-POLICY.md` §4。

### 3.4 全局选项与并发

`vips` CLI 的全局选项由 libvips 初始化时注册（`iofuncs/init.c`），必须写在操作名之前：

- `--vips-concurrency N`：本次求值的线程数。**语法入口唯一**，但见下方实测：它在单图上几乎没有收益。
- `--vips-fatal`：遇到第一个 error 或 warning 即中止（图片验证的失败开关，见 §10.1）。注意它不在 `vips --help` 的选项列表里，但确实有效；失败时进程以 `0xC0000409` 中止。
- `--vips-progress`：进度反馈（仅诊断用，不解析为百分比）。
- `--vips-info` / `--vips-profile`：诊断与计时（Phase 0 测性能时用）。
- `VIPS_MAX_THREADS`：环境变量上限。实现里固定写入子进程环境，防止用户机器上残留的配置把线程数放大。

**不要使用 `VIPS_CONCURRENCY`**：v8.18.8 的 CLI 与线程池代码里没有这个变量名，写了也不会生效，只会让"我明明限制了线程"变成一句空话。

**线程数的实测结论（8.18.8 / 16 逻辑核）**：24 MP 图 `jpegsave Q85`，1 线程 475 ms、8 线程 477 ms；`gaussblur` 545 ms / 552 ms；6 MP 图 152 ms / 148 ms。即**单图耗时对线程数不敏感**，线程数只影响内存（24 MP 峰值 32.3 MB → 51.5 MB）。吞吐只能靠多进程：4 个 vips 进程并行 2.81x（578 ms → 206 ms）。因此首版固定"每子进程 `--vips-concurrency 1` + 进程级 `-MaxWorkers`"（§11.1）。

### 3.5 不引入的工具

| 工具 | 首版决策 | 原因 |
|---|---|---|
| ImageMagick | 不用 | 第二套主引擎 = 第二套参数、行为、回归矩阵；libvips 覆盖不足时再评估 |
| ExifTool | 不用 | 只做 EXIF/IPTC/XMP 精细改写；首版不提供"仅删 GPS"（§6.1） |
| FFmpeg | 不用于图片 | 能读写静态图，但不作为图片质量/元数据策略的主执行器 |
| Python/Pillow | 不引入 | 现有工程以 PowerShell 为主，用户不该为图片功能维护 Python 环境 |

### 3.6 依赖发现

需要 `vips.exe` 与 `vipsheader.exe`（同包提供）。发现顺序：

1. 显式 `-VipsPath`：接受 `vips.exe` 完整路径**或**工具目录（实现只支持其中一种，并在 `-Help` 里写清；建议支持两种并归一化）。
2. 环境变量 `VIPS_HOME` 指向解压目录。
3. `PATH` 中的 `vips.exe`。

找到主程序后，必须在**同一目录**解析 `vipsheader.exe`；找不到即失败，不允许跨目录拼凑两个版本。不要求用户改 FFmpeg 相关环境变量，不静默下载或升级依赖。日志记录：版本、两个工具的绝对路径、格式能力探测结果。

---

## 4. 支持矩阵

### 4.1 输入

| 格式 | 首版 | 说明 |
|---|---|---|
| JPEG/JPG | 支持 | 静态单帧；photo 有损重编码，graphics 直通 |
| PNG | 支持 | 静态单帧；默认无损路径，8/16-bit 均支持 |
| WebP | 支持 | 静态单帧；lossy/lossless 由 profile 决定 |
| GIF | **显式跳过** | 动画风险；不得只取第一帧 |
| APNG | **显式跳过** | 同上 |
| 动画 WebP | **显式跳过** | 多帧必须整体处理，首版不做 |
| TIFF | **支持输入（Phase 5 已交付）** | 单页 8/16-bit、灰度、alpha、CMYK 均支持，`-TargetFormat Source` 统一落 PNG（不做 `tiffsave`）；多页按 `n-pages` 整份 `SKIPPED_ANIMATED_OR_MULTIPAGE`，绝不只取第一页 |
| BMP | **支持输入（Phase 5 已交付）** | 1/8/24/32 位单页；`-TargetFormat Source` 落 PNG，32 位 alpha 保留，正负 `biHeight` 行序归一；本机走 `magickload`，构建需带 ImageMagick |
| AVIF | **支持输入（Phase 5 已交付）** | 与 HEIC 同容器族但用 AV1：`heifload` 可读、带 alpha 读到 4 band；`-TargetFormat Source` 默认落 **JPEG**（有损源没有无损写端，落 PNG 会暴涨），显式 `-TargetFormat PNG` 保留 alpha |
| HEIC/HEIF | **不支持的构建能力** | 本机构建 `bin` 只有 `libaom.dll`：`heifload` 缺 `libde265` 解不出 HEVC 像素（`Support for this compression format has not been built in: HEVC`），`heifsave` 写 HEIC 直接 `Unsupported compression`；保持 `SKIPPED_UNSUPPORTED_FORMAT`，证据见 `docs/IMAGE-FORMAT-POLICY.md` §4 |
| RAW/DNG | 暂不支持 | 相机 RAW 需独立色彩与输出策略 |
| SVG/PDF/PSD | 暂不支持 | 含矢量/页面/图层语义 |

**扩展名只用于初筛，实际格式以 libvips 识别结果为准。** 扩展名与内容不一致 → `SKIPPED_FORMAT_MISMATCH`，不得按后缀改名输出。

**"认识但不支持"必须有明确状态**：扫描白名单同时包含已支持输入（`tif/tiff/bmp/avif`，按上表各自路径处理）和“认识但不支持”集合（`gif/heic/heif/jxl/tga/psd/svg/pdf/dng`）。后者统一记 `SKIPPED_UNSUPPORTED_FORMAT`，并且**不送进 libvips**（PDF 会去调 ghostscript、DNG 会去调 dcraw，引擎报错对用户没有意义）。只有本来会处理的扩展名读不出文件头时才记 `FAILED`（视为损坏）。Phase 1 实测修正过这一点：早期版本把 `.psd/.svg/.tga` 报成"可能已损坏"，把 `.pdf/.dng` 报成引擎错误。

**多页/动画门禁**：libvips 对多页文件存在"只加载首页"的默认行为。扫描阶段必须读页数/动画属性；页数 ≠ 1、无法确认页数、或解码器无法证明是静态图时，一律不压缩并记录明确原因。不允许用"只保留第一页"假装成功。

**APNG 是特例，必须自检**：Phase 0 实测 APNG 在 libvips 里连页数字段都没有（`acTL` 存在但 `n-pages` 报 not found），`vips copy` 转存后动画帧静默消失、退出码 0。只靠 `n-pages` 会把 APNG 当普通 PNG 压掉，因此 PNG 输入必须额外扫文件头的 `acTL` chunk（判据见 `docs/IMAGE-FORMAT-POLICY.md` §4.5）。

### 4.2 输出

`-TargetFormat` 默认 `Source`（保持源格式）。允许显式指定 `JPEG`、`PNG`、`WebP`。

- 目标扩展名必须与实际编码格式一致（真实 WebP 不得带 `.jpg`）。
- 源含 Alpha 且目标为 JPEG：必须显式 `-AlphaBackground`，否则拒绝。
- 目标格式无法表达源特性（透明度、位深、色彩配置、关键元数据）：默认拒绝并说明，不静默降级。
- PNG→JPEG 这类有损转换必须由用户显式触发，并写入 manifest 与报表。
- 首版不输出 AVIF/HEIC。实测补充：该构建**能写 AVIF/JXL，但写 HEIC 直接 `Unsupported compression`**，所以"以后支持 HEIC 输出"不是加个开关的事，别在代码里留半截路径。

---

## 5. Profile 与参数

### 5.1 首版两个 Profile

不设"archive"档：无损与否由 profile × 目标格式共同决定，多加一档只会让三档职责重叠（初稿的三档版本已在讨论中收敛）。需要"完全不改像素、只校验并记账"的诉求，用 `-WhatIf` 先看清单，或直接不处理该目录——首版不做 `-VerifyOnly`。

| Profile | JPEG | PNG | WebP | 典型场景 |
|---|---|---|---|---|
| `photo`（默认） | 有损重编码，初始 Q=85 | 无损优化，`compression=6`，不量化调色板 | 有损，初始 Q=82，`effort=4` | 人像、风景、日常照片、手机拍摄 |
| `graphics` | **不二次有损**（直通，记 `SKIPPED_POLICY_PASSTHROUGH`） | 无损优化，`compression=9` | 无损，`effort=6`，`exact=true` | 截图、文字、线稿、流程图、界面素材 |

初始值是**基准测试起点**，不是跨编码器等价质量：JPEG Q=85 与 WebP Q=82 不可比；PNG `compression` 是"压缩努力"，不是质量。

### 5.2 `image-profiles.json`（唯一运行时真值）

与视频侧 `profiles.json`（说明性副本）不同，图片配置**只有这一份**运行时来源，Benchmark 也必须读它，避免"基准测的参数不是正式压缩用的参数"。

```json
{
  "schemaVersion": 1,
  "imagePolicyVersion": 1,
  "profiles": {
    "photo": {
      "jpeg": { "quality": 85 },
      "png": { "compression": 6, "palette": false },
      "webp": { "quality": 82, "lossless": false, "effort": 4, "exact": false }
    },
    "graphics": {
      "jpeg": { "mode": "copy" },
      "png": { "compression": 9, "palette": false },
      "webp": { "lossless": true, "effort": 6, "exact": true }
    }
  }
}
```

约束：

- 键名必须与 §3.3 的实际参数一致（`quality`→`Q`、`compression`→`compression`、`effort`→`effort`），加载时白名单校验，出现未知键直接失败——**不允许静默忽略拼错的选项**。
- 文件内容哈希进入 manifest 的 `policy.signature`。
- `imagePolicyVersion` 只在"会改变输出像素或字节"的规则变化时 +1；日志格式变化不动它。

### 5.3 CLI

```powershell
.\Compress-Image.ps1 -InputPath "D:\Photos" -OutputPath "D:\Compressed" -Profile photo -Recursive
.\Compress-Image.ps1 -InputPath "D:\Photos\a.jpg" -OutputPath "D:\Compressed" -MaxLongEdge 2560
.\Compress-Image.ps1 -InputPath "D:\Photos","D:\Camera" -InputName Portrait,"Camera" `
    -OutputPath "D:\Compressed" -TargetFormat WebP -WebPQuality 84 -Recursive
```

| 参数 | 默认 | 作用 | 进续跑签名 |
|---|---|---|---|
| `-InputPath` | 必填 `string[]` | 文件/目录，可多个 | 否（进源指纹） |
| `-InputName` | 空 | 多输入根的稳定输出标签；数量须与 `-InputPath` 相同 | 是 |
| `-OutputPath` | 空 | 单输入时按规则推导；多输入时必填 | 是 |
| `-Profile` | `photo` | `photo` / `graphics` | 是 |
| `-TargetFormat` | `Source` | `Source`/`JPEG`/`PNG`/`WebP` | 是 |
| `-JpegQuality` | 0=profile | 1–100 | 是 |
| `-WebPQuality` | 0=profile | 1–100 | 是 |
| `-PngCompression` | 0=profile | 0–9 | 是 |
| `-MaxLongEdge` | 0=不缩放 | 最大长边像素，禁止放大 | 是 |
| `-MetadataPolicy` | `PreserveAll` | `PreserveAll` / `StripAll` | 是 |
| `-AlphaBackground` | 空 | 转 JPEG 时的合成底色，如 `#FFFFFF` | 是 |
| `-VipsConcurrency` | 4 | 1–8 | 否（记录，不影响像素） |
| `-Recursive` | false | 递归扫描 | 否（影响输入集合） |
| `-Overwrite` | false | 显式允许替换既有目标 | 否 |
| `-AcceptLargerOutput` | false | 允许发布比源更大的输出 | 是 |
| `-HashSource` | false | 追加 SHA-256 源指纹 | 是 |
| `-FileTimeoutSeconds` | 600 | 单文件进程总时限，0=关闭 | 否（记入 summary） |
| `-NoProgress` | false | 关闭交互进度 | 否 |
| `-VipsPath` | 自动发现 | vips 程序或目录 | 否（记入 manifest） |
| `-ExitWithCode` | false | 面向计划任务返回进程退出码 | 否 |

参数校验：

- `[CmdletBinding(SupportsShouldProcess)]`，内建 `-WhatIf`。`-WhatIf` 不建目录、不写临时文件、不写 manifest、不动源文件，只输出：将处理的文件数、目标路径、目标格式、profile、预估冲突。
- `-TargetFormat JPEG` 且输入含 Alpha 时必须给 `-AlphaBackground`（**逐文件判定**，不是全局）。
- `-MaxLongEdge` 正整数且有上限（建议 1–20000），缩小按比例、禁止放大。
- `-InputName` 数量必须等于 `-InputPath`，处理后必须唯一（Windows 大小写不敏感）。
- `-VipsConcurrency` 1–8，默认 4；不提供"占满全部 CPU"的默认值。
- `-AcceptLargerOutput` 只改发布策略，不得把变大的输出记成"节省"。

### 5.4 尺寸口径（与视频不同，需显式说明）

视频侧是 `-MaxHeight` / `-MaxShortEdge`（按显示方向的短边/高度）。图片侧用 `-MaxLongEdge`（长边），因为照片横竖混排且没有"播放器视口"概念。

- 默认不缩放；只有给了 `-MaxLongEdge` 才缩。
- 按 EXIF Orientation 计算**显示方向**的长边，再等比缩放。
- 输出宽高、缩放比例、原始方向写入 CSV / 事件 / manifest。
- 小图不放大；Orientation 5–8 的竖拍图必须有回归样例。
- PowerShell 里用整数除法取整，缩放后用 `vips` 实际输出尺寸回读校验，不做二次猜测。

### 5.5 输出变大的规则

两条规则必须分开，否则会互相打架：

1. **同格式重压缩**（`-TargetFormat Source`）：输出 ≥ 源 且未给 `-AcceptLargerOutput` → 删除临时文件，记 `SKIPPED_NOT_SMALLER`，不发布。理由：用户要的是"压缩"，变大的产物是负收益。
2. **显式格式转换**（`-TargetFormat` ≠ `Source`）：**不受体积门槛约束**，发布并记 `LargerThanSource=true`、负的 `ReductionPercent`。理由：用户明确要求的是"换格式"，PNG→JPEG→PNG、JPEG→PNG 天然变大，拒绝发布等于工具否定用户意图。

`batch-start` 事件与终端 banner 必须写明当前批次走的是哪条规则；CSV 的 `LargerThanSource` 永远如实填，不钳制为 0。

---

## 6. 元数据、方向、色彩、透明

### 6.1 元数据

首版只提供两种策略：

- `PreserveAll`（默认）：显式 `keep=all`（`VIPS_FOREIGN_KEEP_ALL=63`，含 EXIF/XMP/IPTC/ICC/OTHER/GAINMAP）。目标格式无法表达的字段由 libvips 丢弃，必须在验证/日志里体现"丢了什么"，而不是默认"应该还在"。
- `StripAll`：显式 `keep=none`。会改变色彩显示（ICC 一起没了），必须告警并记录。

**不提供"只删 GPS"**：那需要可靠解析与重写 EXIF 子字段，用 `StripAll` 冒充隐私清理是把风险留给用户。后续要做得引入 ExifTool 并单独回归。

### 6.2 ICC / 色彩 / 位深

- 不猜测源色彩空间；不把未知 ICC 自动转 sRGB。
- `PreserveAll` 下，源有 ICC 则输出必须能回读到 ICC；不能保留时明说（目标格式限制/引擎限制），不许沉默。
- 不为了减体积去 strip ICC。
- CMYK、灰度、16-bit、1-bit 图先探测再决定：能原样保留就保留，需要改变像素解释时拒绝或显式记录，**不假定 sRGB RGB**。
- CMYK 的实测事实：存 JPEG 可原样保留 4 bands cmyk；一旦转成 PNG/WebP，libvips 会自动做**朴素 CMYK→sRGB**（与显式 `colourspace … srgb` 同像素值，不经 ICC）。所以首版对 CMYK 只允许"直通"或"用户显式转换"，转换时在 manifest 记 `sourceInterpretation=cmyk` 与 `colorConversion=naive-cmyk-to-srgb`，并在 summary 里计数，让色彩偏移是可见的。**V3.29.139 已落地**：manifest 顶层补 `sourceInterpretation` / `outputInterpretation` / `colorConversion`，成功转换写 WARN 事件 `color-conversion-naive-cmyk`，summary 增加 `colorConversions` 计数与控制台提示；`Test-Image-Metadata.ps1` 14→20 项覆盖直通与显式转换。显式 ICC 色彩管理转换仍未实现，当前仅保留 profile。
- HDR/UltraHDR/gain-map/CICP 输入首版跳过（`keep` 里的 gainmap 类别只是"别把增益图弄丢"，不等于支持 HDR 处理）。**V3.29.140 已落地保护性跳过**：两张真实 Adobe Camera Raw 16.0 公开增益图 JPEG 实测证明 libvips 8.18.8 重编码会丢掉 MPF 增益图与 `hdrgm` 参数（只剩 `hdrgm:Version=1.0`）；`Get-ImageProbe` 增加 `HasGainMap`（识别 `hdrgm:GainMapMax/HDRCapacityMax`、ISO 21496-1 与 UltraHDR `Item:Semantic="GainMap"`），探测到即标 `SKIPPED_POLICY_PASSTHROUGH`、写 `file-skipped-gainmap` 事件并保持源文件不动，`-WhatIf` 同样跳过；`Test-Image-Metadata.ps1` 20→25 项（合成标记用例）全 PASS，真实样片 2/2 跳过。重写 MPF/增益图以支持重压保留仍未实现。

### 6.3 EXIF Orientation

策略：**规范化像素方向**。读 Orientation → `vips autorot` 应用旋转/镜像 → 保存。实测 1–8 全档：1–4 尺寸不变、5–8 交换宽高，orientation **被归一为 1**（字段仍存在）。标签为 1 等价于"不旋转"，因此不会出现二次旋转；但验证代码要断言"值为 1"，不能断言"字段不存在"。

必须写清代价：这一步会重编码像素（对 JPEG 是有损链的一环）。替代方案（保留标签、不转像素）在浏览器里同样正确，但对不读 EXIF 的老工具会显示成横躺。本项目选前者，因为归档目标是"十年后打开还对"。

需要 1–8 全档测试图；若选定构建上 `autorot` 行为不可靠，**不得默认开启自动旋转**，应把它列为阻断问题或改为显式开关。

### 6.4 Alpha / 透明

- 源有 Alpha → 目标 PNG/WebP 必须保留。
- 目标 JPEG：**保存前显式 `flatten`**（`vips flatten --background`），底色来自 `-AlphaBackground`。禁止依赖 `jpegsave` 的隐式通道转换——它会直接丢 alpha（§3.3），既不报错也不可恢复。
- WebP 有损时 `alpha_q` 用默认 100；`exact=true` 才保证透明像素的 RGB 不被改写（graphics/归档向必须开）。
- 验证阶段比对源/输出 Alpha 存在性；无损路径额外做像素一致性校验。
- 不得默认白底/黑底/阈值抠图。

### 6.5 元数据策略与验证的关系

`PreserveAll` 的验收不是"命令行里写了 keep=all"，而是**从输出重新读取**：ICC 存在性、orientation 值、EXIF 主字段可解析。命令行参数只证明意图，不证明结果。

---

## 7. 流水线

```text
输入（单文件 / 单目录 / 多目录）
  → 规范化路径、扫描、（可选）递归
  → 格式与页数/动画预检
  → 输出映射 + 全批次碰撞预检
  → 读既有输出与 manifest
  → 源指纹 + 参数签名匹配？ ── 是且输出有效 → SKIPPED_EXISTS
                              └ 否 ↓
  → 源探测（尺寸/方向/Alpha/ICC/页数）
  → profile × 目标格式 × 缩放决策
  → 写 <name>.partial.<ext>（必要时经 .partial.v 中间态）
  → 回读输出：格式/尺寸/页数/Alpha/ICC/方向
  → 完整解码（--vips-fatal）
  → 源指纹未变？
  → 原子发布 → 写 manifest → CSV / JSONL / summary
```

### 7.1 扫描与映射

- `-InputPath` 接受多个文件/目录。
- 单目录：保留其下相对路径。单文件：落到 `-OutputPath` 下，保持文件名（扩展名按目标格式变）。
- 多输入根：`-OutputPath/<InputName>/<relative-path>`；未给 `-InputName` 时用目录叶名/文件基名，标签重复即报错，不自动去重覆盖。
- 默认不跟随 junction/symlink/reparse point（Windows 上循环与重复扫描的常见来源）。
- 输出根不得等于输入目录，也不得位于任何递归输入目录之内；违反直接拒绝（否则下一轮会把输出当输入再压一遍）。
- 扫描过滤：忽略 `_logs`、`*.partial.*`、`*.image-batch.json`。
- 动画/多页预检的两条腿缺一不可：`vipsheader -f n-pages`（GIF、动画 WebP、多页 TIFF）+ **自扫 PNG 头部 `acTL`**（APNG）。后者 libvips 检测不到，会静默只取第一帧；见 `docs/IMAGE-FORMAT-POLICY.md` §4.5。
- 候选文件数为 0 → `batch-empty` → exit 2（与视频一致）。

### 7.2 输出路径与碰撞预检

- 全批次目标路径在**任何编码之前**算完：`Get-ImageOutputTarget` 是唯一推导入口（含最终路径、partial 路径、manifest 路径），预检与正式处理必须调用同一个函数。
- 路径比较用 `StringComparer.OrdinalIgnoreCase`（Windows 默认大小写不敏感）。
- 两个源映射到同一目标 → 整批拒绝，写 `output-path-collision` 事件，`-Overwrite` 不豁免，不自动改名。
- 预检范围包含：最终目标、已存在的 sidecar、同目录同名的 `*.partial.*` 残留。

### 7.3 临时文件与发布（两段式）

`vips` CLI 没有管道，方向规范化 + 透明合成 + 缩放 + 保存通常需要两段：

```text
0) 探测 → 决定需要哪几步（有方向？有 alpha 且转 JPEG？要缩放？）
1) vips autorot <src> <out>.partial.v                                   # 仅当 orientation ≠ 1
2) vips flatten <stage.v> <out>.partial.flat.v --background <r,g,b>     # 仅 JPEG + 有 alpha
3) vips jpegsave <stage.v> <out>.partial.jpg --keep all --Q 85          # 保存；要缩放则先 resize/thumbnail
```

第 3 步如果改用 `vips copy`（例如同参数写多格式时复用），选项必须写进输出名：

```text
3') vips copy <stage.v> "<out>.partial.jpg[keep=all,Q=90]"              # copy 不接受 --keep
```

规则：

- 只执行确实需要的步骤。无方向、无 alpha、不缩放、同格式时，仍然要经过一次带质量参数的保存——不能直接拷文件冒充"压缩"。
- 中间 `.v` 文件与最终 partial 都写在目标目录（同卷），文件名统一由 `Get-ImageOutputTarget` 生成，便于清理与预检。
- 失败、超时、Ctrl+C 一律清理本文件产生的所有临时产物；`-KeepFailedTemp` 才保留，且必须改名标记为非正式产物。
- 只有全部校验通过、且源指纹未变，才 `Move`/`Replace` 到最终名。既有旧输出在替换前始终完整。
- manifest 先写 `.partial`，再原子替换，避免断电留下半截 JSON。

### 7.4 源文件变化检测

处理开始记录：路径、`Length`、`LastWriteTimeUtc.Ticks`；发布前重读比对，不符即中止并记 `FAILED_SOURCE_CHANGED_DURING_PROCESSING`。`-HashSource` 追加 SHA-256（大库默认不开，避免整库读两遍）；manifest 记 `fingerprintMode`，续跑时两种指纹不得混用。

### 7.5 续跑五态

| 情形 | 结果 |
|---|---|
| 源指纹 + 策略签名一致，输出结构与解码校验通过 | `SKIPPED_EXISTS` |
| 目标存在但没有 manifest | `SKIPPED_UNTRACKED_EXISTING`（不认领） |
| 源或策略变了 | `SKIPPED_STALE_EXISTING`（需显式 `-Overwrite`） |
| 目标存在但结构/解码不通过 | `SKIPPED_INVALID_EXISTING`（不得静默复用） |
| 旧 manifest 缺字段 | 按"不满足严格匹配"处理，禁止伪造已验证状态 |

`-Overwrite` 的新输出同样先写 partial、验证通过后再替换，编码中断不得毁掉旧的有效输出。

---

## 8. Manifest、CSV、JSONL、Summary

### 8.1 图片 manifest

文件名：`<output-file>.image-batch.json`（例如 `portrait.jpg.image-batch.json`）。不复用视频的 `.ffmpeg-batch.json`，不复用 `kitVersion=3.8`。

```json
{
  "schemaVersion": 1,
  "mediaType": "image",
  "imagePolicyVersion": 1,
  "source": "D:/Photos/Portrait/photo01.jpg",
  "output": "D:/Compressed/Portrait/photo01.jpg",
  "sourceFingerprint": {
    "mode": "size-mtime",
    "bytes": 5242880,
    "lastWriteUtcTicks": 639000000000000000
  },
  "engine": {
    "name": "libvips",
    "version": "8.18.8",
    "vipsPath": "D:/Tools/vips/bin/vips.exe",
    "formats": ["jpeg", "png", "webp"]
  },
  "policy": {
    "profile": "photo",
    "targetFormat": "Source",
    "jpegQuality": 85,
    "webpQuality": 82,
    "pngCompression": 6,
    "maxLongEdge": 0,
    "metadataPolicy": "PreserveAll",
    "alphaBackground": null,
    "exact": false,
    "concurrency": 4,
    "signature": "<sha256>"
  },
  "sourceInfo": { "format": "jpeg", "width": 4000, "height": 6000, "displayWidth": 4000, "displayHeight": 6000, "orientation": 1, "pages": 1, "hasAlpha": false, "hasIcc": true, "bitDepth": 8 },
  "outputInfo": { "format": "jpeg", "width": 4000, "height": 6000, "pages": 1, "hasAlpha": false, "hasIcc": true, "orientation": 0, "bitDepth": 8 },
  "outputBytes": 1835000,
  "validation": {
    "headerVerified": true,
    "formatVerified": true,
    "dimensionsVerified": true,
    "pagesVerified": true,
    "alphaVerified": true,
    "iccVerified": true,
    "orientationVerified": true,
    "fullDecodeVerified": true
  },
  "completedAt": "2026-11-30T20:00:00+08:00"
}
```

规则：

- `signature` 至少覆盖：profile 配置内容哈希、`imagePolicyVersion`、目标格式、质量参数、缩放、元数据策略、Alpha 背景、`exact`。
- 线程数只进运行记录，不进像素签名（除非基准证明它改变输出）。
- 验证项逐条保存，不允许只存一个 `verified=true`。
- **失败文件不写 manifest**（与视频一致），失败信息进 CSV/JSONL；否则下次会被误判为"有清单可续跑"。
- manifest 与 `image-profiles.json` 的键统一小写（`webpQuality`），CLI 参数按格式名写（`-WebPQuality`）；同一个值不要起第三个名字。
- 旧 manifest 缺字段时按 §7.5 处理，不推断"应该通过"。

### 8.2 CSV

文件名：`_logs/report-image-<runId>.csv`（`Search-Logs` 的 `report-*.csv` 通配仍能命中，但文件名自体可读）。逐文件追加写入，UTF-8 BOM，每个文件处理完立即落盘——断电不该丢掉整批记录。

必需列（首版即固定，后续只增不改义）：

```text
CompletedAt, RunId, MediaType, Source, Output, Profile, Engine, EngineVersion,
SourceFormat, OutputFormat, Width, Height, DisplayWidth, DisplayHeight,
OutputWidth, OutputHeight, Pages, BitDepth, HasAlpha, HasIcc, MetadataPolicy,
ExplicitFormatChange, SourceBytes, OutputBytes, SavedBytes, ReductionPercent,
CompressionRatio, LargerThanSource, EncodeSeconds, TotalElapsedSeconds,
VipsConcurrency, Status, SkipReason, Validation, Error, ImageLog
```

口径：

- `ReductionPercent = (SourceBytes-OutputBytes)/SourceBytes*100`；`CompressionRatio = SourceBytes/OutputBytes`（`OutputBytes=0` 时留空，不除零）。
- 变大就是负数 + `LargerThanSource=True`，不钳制成 0、不四舍五入成 0.0%。
- `Output` 只在确实有可复用有效输出的状态（`SUCCESS`/`SKIPPED_EXISTS`）填值。
- `Validation` 用与视频相同的三态：`FULL_DECODE` / `STRUCTURE_ONLY` / `UNKNOWN`。图片没有 `-NoDecodeVerify` 之前，`SUCCESS` 恒为 `FULL_DECODE`；预留给"跳过大图"的场景。

### 8.3 JSONL

文件名：`_logs/events-image-<runId>.jsonl`。每行至少：`timestamp, runId, mediaType, level, event, message, source, output, profile, status`，其余字段平铺。

事件序列（V3.29.76 按 `Compress-Image.ps1` 逐个核对后改写）：`batch-start` →（`batch-input-duplicates-merged` / `batch-empty` / `batch-disk-space-insufficient`）→ `file-start`（走 `Write-QueueProgress` 的 stage，不是 `Write-Log` 事件）→（`output-path-collision` / `file-skipped-*` / `file-failed-*`）→（`file-output-larger-than-source`）→ `file-success` / `file-failed` → `batch-finish`；并行模式下另见 `worker-started` / `worker-finished` / `worker-row-*`。

> 原先这里照抄了视频引擎的那一串（`batch-scan`、`source-probe`，以及 `transform-*` / `validation-*` 两组），图片引擎一个都没发出过。`Test-Docs-Consistency.ps1` 现在拦这一类：文档里写成代码的事件标识，源码里查不到就报红——所以这里用通配写法引述旧名，不再逐字复刻。

原生进程调用必须用 `ProcessStartInfo.ArgumentList`（逐参数传递），stdout/stderr 分开异步读取；**禁止**拼字符串交给 `Invoke-Expression` / `cmd /c`。中文、空格、`[]`、全角标点的路径只走 `-LiteralPath` 与 `ArgumentList`。

### 8.4 Summary

文件名：`_logs/summary-image-<runId>.json`。记录：版本、RunId、起止时间、输入/输出根、profile、目标格式、引擎版本与路径、并发数、`filesFound/success/failed/skipped`、`sourceBytes/outputBytes/savedBytes`、`largerOutputCount`、`averageReductionPercent`、`totalElapsedSeconds`、`batchEmpty`、`report/summary/events/log` 路径。

`averageReductionPercent` 只在有 `SUCCESS` 行时计算，并同时给出样本数——一个文件的平均值和一个 3000 文件批次的平均值不该长成同一个字段。

### 8.5 `Search-Logs.ps1` 的改动点

现状（V3.10.1，234 行）有三处硬编码，不改会导致图片日志**直接报错或被过滤掉**：

1. `$script:StatusChoices`：13 个视频状态组成的白名单，`-Status` 传入图片状态会 `throw`。→ 改为"视频状态 + 图片状态"并集，或按 `-MediaType` 分支校验。
2. `-Profile` 校验：硬编码 `live/movie/mmd`，`-Profile photo` 会 `throw`。→ 加入 `photo/graphics`。
3. CSV 行详情串：目前是一整条视频专用模板（`codec=… pix_fmt=… fps=… CRF=…`），图片报告会被渲染成一片空字段。→ 先读 `MediaType` 列（缺失按 `video`），再选模板。

另加：

- `-MediaType video|image`（不指定 = 两类都查），事件里 `mediaType` 缺失按 `video` 处理，历史日志不能被判成 malformed。
- `-IncludeFFmpegLogs` 同时匹配 `*.vips.log`，否则图片的原生 stderr 永远不会出现在检索结果里。
- CSV 解析按字段存在性渲染，任何一侧新增列都不得让另一侧搜索结果崩掉。

---

## 9. 状态与退出码

| 状态 | 含义 |
|---|---|
| `SUCCESS` | 已发布并通过全部必需验证 |
| `SKIPPED_EXISTS` | 源 + 策略 + 有效输出全一致 |
| `SKIPPED_UNTRACKED_EXISTING` | 目标存在但无清单，不认领 |
| `SKIPPED_STALE_EXISTING` | 源或策略变了 |
| `SKIPPED_INVALID_EXISTING` | 既有输出结构/解码不通过 |
| `SKIPPED_UNSUPPORTED_FORMAT` | 不在支持矩阵 |
| `SKIPPED_ANIMATED_OR_MULTIPAGE` | 动画/多页，首版不处理 |
| `SKIPPED_FORMAT_MISMATCH` | 扩展名与实际格式不符 |
| `SKIPPED_POLICY_PASSTHROUGH` | 当前策略要求不重编码（如 graphics 下的 JPEG） |
| `SKIPPED_NOT_SMALLER` | 同格式重压缩后没变小，且未允许更大输出 |
| `SKIPPED_LOCKED` | 输出根被另一个实例占用 |
| `FAILED_SOURCE_CHANGED_DURING_PROCESSING` | 处理期间源发生变化 |
| `FAILED` | 其他文件级异常 |

**实际实现 12 个**（Phase 2 后）：`SUCCESS`、`FAILED`、`SKIPPED_EXISTS`、`SKIPPED_UNTRACKED_EXISTING`、`SKIPPED_STALE_EXISTING`、`SKIPPED_INVALID_EXISTING`、`SKIPPED_LOCKED`、`SKIPPED_UNSUPPORTED_FORMAT`、`SKIPPED_ANIMATED_OR_MULTIPAGE`、`SKIPPED_FORMAT_MISMATCH`、`SKIPPED_POLICY_PASSTHROUGH`、`SKIPPED_NOT_SMALLER`。`SKIPPED_EXISTS` 的语义已收紧为"清单、源指纹、策略签名、产物结构全部对得上"，不再是"目标文件存在就算"。`FAILED_SOURCE_CHANGED_DURING_PROCESSING` 仍只以事件形式记录（状态统一归 `FAILED`），没有独立的终态字符串。

退出码（与视频同语义，便于计划任务统一判断）：

- `0`：没有需要人工处理的项（`SUCCESS`、各类"明确的跳过"都算）。
- `1`：存在 `FAILED` / `SKIPPED_INVALID_EXISTING` / `SKIPPED_STALE_EXISTING` / `SKIPPED_UNTRACKED_EXISTING`。
- `2`：候选文件数为 0（`batch-empty`，日志与事件照写，不建产物）。
- 参数、依赖、输入根、输出根无效属于启动期错误：**直接抛异常**，`-ExitWithCode` 下进程退出码是 `1`，不是 `2`（Phase 1 的实测行为，与视频侧一致）。
- 只有 `-ExitWithCode` 才真正 `exit`；被其他脚本调用时只写 `$global:ImageBatchExitCode`。

状态字符串在脚本、CSV、JSONL、summary、`Search-Logs` 与测试里必须一致，集中成一张常量表。

---

## 10. 验证策略

图片验证**不复用**视频的结构校验，也不能只看文件存在或 `vipsheader` 能读头部。

### 10.1 必需验证

1. **文件**：存在、非零、可读；实际格式与扩展名一致。
2. **结构**：宽高符合决策（缩放后按整数规则回读校验）；`pages=1`（字段缺失=1 页，见下）；Alpha 存在性符合策略；位深未被意外降级；输出不得含 `acTL`。
3. **元数据**：从输出**重新读取** ICC 存在性、orientation 结果（断言值为 1，不是"字段消失"）、EXIF 可解析性。
4. **完整解码**：`vips --vips-fatal avg <output>`（全局选项必须写在操作名之前，见 §3.4），或等价的"强制全图求值 + 首错即停"路径。两个条件缺一不可：必须遍历全部像素，且解码错误/警告必须变成非零退出。用截断样本验证"确实会失败"，而不是假设。

   已实测的判据细节（照抄，别自己发明）：

   - 普通 `vips avg` 对 60% 截断的 JPEG **退出码 0**，只在 stderr 留 WARNING，算出的均值看起来完全正常 → 不能当验证手段。
   - `--vips-fatal` 失败时退出码是 **`0xC0000409`（有符号 -1073740791）**，无输出文件、无弹窗、无 dump。判定只能写"退出码 ≠ 0"，禁止写"≠ 1 才算失败"。
   - 带 200 字节尾随垃圾的合法 JPEG 在 `--vips-fatal` 下仍 exit=0，不会误杀。
   - `n-pages` 在单页文件上不存在且 `vipsheader` 退出码为 1，与"文件读坏"共用退出码；必须匹配 stderr 的 `field "n-pages" not found` 才能判定为"1 页"，其余错误一律按失败处理。
5. **源稳定**：发布前复查大小与 mtime；`-HashSource` 时比对 SHA-256。
6. **体积策略**：按 §5.5 的两条规则判定是否发布。

### 10.2 质量边界

- "完整解码通过"只证明文件可读，不证明有损画质可接受。
- 无损路径（PNG、WebP lossless、graphics）要求源/输出解码像素完全一致，用固定样本做自动化断言。
- 有损路径的 Q 值必须靠固定样本集人眼并排验收；首版不把未校准的 SSIM/PSNR 阈值包装成"画质标准"。
- ICC/CMYK/16-bit/Alpha/Orientation 各需独立样本，不能只用一张 sRGB JPEG 交差。

---

## 11. 资源、稳定性与互斥

### 11.1 并发模型

Phase 0 实测推翻了两条初稿假设，这里是修正后的模型：

| 实测 | 数字 | 结论 |
|---|---|---|
| 24 MP 单图 `jpegsave`，1 线程 vs 8 线程 | 475 ms vs 477 ms | 线程数对单图耗时**无收益** |
| `gaussblur` 1 vs 8 线程 | 545 ms vs 552 ms | 同上，不是个别操作的问题 |
| 4 个 vips 进程并行 vs 串行 | 206 ms vs 578 ms（**2.81x**） | 吞吐只能靠多进程 |
| 单进程峰值内存 6 MP / 24 MP | 24.6 MB / 32.3 MB（c=1） | 内存占用低，多进程可行 |
| 单次 `vips.exe` 启动开销 | 28.6 ms | 两段式每文件固定成本 60–90 ms |

模型（**已按此实现**，落地细节以 `README.md` §9 为准）：

- **进程级并发**：`-MaxWorkers` 控制同时运行的 worker 子进程数（每个 worker 一次只处理一个文件、只起一个 `vips.exe`）。**默认 1，即原串行语义**——并发是显式选择的加速手段，不是默认行为。
- **三层限流，先削后用**：① CPU 上限 `min(8, 逻辑核 - 1)`，给系统和父进程留余量（16 核机器最多 8）；② 内存上限按"本批最大一张图 宽×高×通道×样本字节×2 + 96 MB"（V3.29.135 实测校准，原经验系数 8）估单 worker 峰值，只允许吃掉空闲物理内存的 45%；③ 并发数不超过候选张数。任何一层生效都写 `workers-cpu-capped` / `workers-memory-capped` 事件，summary 记 `maxWorkers` 与 `effectiveWorkers`，让"为什么只跑了 6 个"事后可查。
- **每 worker `--vips-concurrency 1`**：既然线程无收益，就不必让它抢核，也把单进程峰值内存压到最低。
- **worker 优先级 `BelowNormal`**：跑批时前台仍可用；不采用"每 N 个文件留空档"（低负载取向靠限流与优先级实现，空档会让批次时长不可预测）。
- 文件内的两段/三段调用保持串行（阶段之间有数据依赖），并发发生在文件之间。
- 进度显示不伪造像素百分比：只报"已完成/总数、当前文件、已耗时、批次 ETA"；单张大图只有开始/结束阶段事件。并发时进度与行记录由父进程按原始顺序合并输出，worker 不写 CSV/summary。

### 11.2 互斥

- 批次开始时取**输出根**级命名 mutex：`Global\ffmpeg-batch-encoder-image-<输出根规范化路径的 SHA-256 前 32 位>`，只有"创建 Global 对象本身失败"才回落 `Local\`（抢不到 ≠ 创建失败，降级会让锁形同虚设）。
- 撞锁 → 整批拒绝（`SKIPPED_LOCKED` + exit 0：这是"没做事"，不是"做错了"），不逐文件重试。并发时锁由父进程持有，worker 子进程不参与抢锁（否则会被自己的父进程判成 `SKIPPED_LOCKED`）。
- 与视频的差异要写清：视频是"逐输出目录"加锁（单文件可能跑几小时，锁粒度必须细），图片单文件是秒级，批次级锁更简单且不会留下半锁状态。
- 禁止图片批次与视频批次共用同一输出根：manifest 语义不同，混放会让两边的续跑判断都变脏。预检阶段发现输出根下已有 `*.ffmpeg-batch.json` → 直接拒绝并提示换目录。

### 11.3 磁盘与内存

- 编码前检查输出卷可用空间，预留口径取 `max(源大小, 预计输出) × 2`（中间 `.v` + 最终文件 + 替换时的旧文件）。UNC 路径取不到 `DriveInfo` 时跳过检查并告警。
- 图像数据始终由 libvips 处理，不把整图读进 PowerShell。
- 大图（>100 MP）、16-bit PNG、CMYK 单独监控峰值内存与耗时；超限即该文件失败，不拖垮整批。

---

## 12. 目录与文件规划

```text
ffmpeg-batch-encoder/
├── Compress-Video.ps1                 现有：不动
├── Run-NightBatch.ps1                 现有：不动
├── Benchmark-Profile.ps1              现有：不动
├── Search-Logs.ps1                    已扩展（Phase 3）：-MediaType / 图片状态与 Profile 白名单 / 图片 CSV 模板 / vips 日志
│
├── Compress-Image.ps1                 已交付（Phase 2）：单图 / 批量 / 多目录 / 清单 / 五态续跑 / 完整解码验证 / 报表
├── Run-ImageBatch.ps1                 暂不做：`-InputPath` 已支持多根，独立编排脚本冗余，等真有跨根策略再说
├── image-profiles.json                已交付：唯一运行时图片 Profile
├── Test-Image-Environment.ps1         已交付：vips/vipsheader 版本与格式能力（Phase 0 门禁）
├── Test-Image-Regression.ps1          已交付：12 组 / 35 项端到端回归（报表、续跑五态、源指纹、格式门禁、碰撞、WhatIf、alpha、缩放、验证等级、并发一致）
├── Test-Image-Metadata.ps1            已交付：灰度/CMYK/alpha/EXIF 方向/相机标签保留（11 项；ICC/16-bit 待素材）
├── Test-Image-Format-Safety.ps1       已交付：动画/多页/伪装扩展名/损坏与截断/完整性开关（16 项）
├── Test-Image-Filename.ps1            已交付：中文/空格/[]/%/大写扩展名/全角伪扩展名（10 项）
├── Test-Image-Timeout.ps1             已交付：csc 现编 vips 桩 + 每文件超时（8 项）
├── Test-Image-Tiff.ps1                已交付：TIFF 输入（单页位深/通道、多页跳过、显式目标、伪装扩展名，21 项）
├── Test-Image-Bmp.ps1                 已交付：BMP 输入（1/8/24/32 位、行序等价、alpha 保留、伪装扩展名，17 项）
├── Test-Image-Heif-Avif.ps1           已交付：AVIF 输入（默认 JPEG、alpha 守卫、显式 PNG）+ HEIC 明确拒绝 + 变大事件（16 项）
├── Test-Image-Benchmark.ps1           已交付：基准报告自洽（行数/列名/压缩率/降级/清理，14 项）
├── Test-Media-Contract.ps1            已交付（Phase 3）：两条流水线与检索入口的静态契约（28 项，含并发 7 项）
├── Benchmark-Image-Profile.ps1        已交付（Phase 4）：Profile×格式×质量×长边矩阵 → 压缩率/耗时/峰值内存/PSNR/SSIM → CSV+JSON+MD
│
└── docs/
    ├── PROJECT-PLAN.md                已更新：媒体范围与图片边界
    ├── CODE-MAP.md                    已更新：视频地图 + 图片代码地图（§10）
    ├── IMAGE-COMPRESSION-PROJECT-PLAN.md   本文
    ├── IMAGE-FORMAT-POLICY.md         已交付：Phase 0 能力矩阵与实测记录
    ├── IMAGE-QUALITY-BENCHMARK.md     已交付（Phase 4）：16MP 手机照片实测（质量扫描、格式对比、六条结论）
    └── REVIEW-HISTORY.md              追加实现期审查记录
```

首版不新增任何 `.psm1`。

---

## 13. 实施阶段

### Phase 0：libvips 能力验证（阻断性）— **已完成（2026-11-30）**

产物：`Test-Image-Environment.ps1`（可重复执行的门禁，退出码 0/1）+ `docs/IMAGE-FORMAT-POLICY.md`（能力矩阵、实测证据、未验证清单）。在 8.18.8 / `x64-all` 构建上 28 项契约全部复现，0 FAIL。

已确认的项（细节见 POLICY §4）：

1. 两个工具同目录、版本一致（`vips-8.18.8`）。
2. `jpegsave` 对四通道静默丢 alpha；`flatten` 后正常。
3. `keep=all` / `keep=none` 对 EXIF + ICC 生效；默认值为 all；`copy` 不接受 `--keep`。
4. `autorot` 1–8 全档正确，orientation 归一到 1。
5. `n-pages`：GIF/动画 WebP/多页 TIFF 可识别；**APNG 不可见**；单页文件该字段缺失。
6. `--vips-fatal` 对截断文件必然失败（退出码 `0xC0000409`）、不产生产物、不误杀尾随垃圾。
7. `--vips-concurrency` 无耗时收益，进程并行 2.81x。
8. 16-bit PNG 不降位；CMYK JPEG 可读可存，转 RGB 为朴素换算。

未覆盖、需在 Phase 1–2 补做的（不要当成已验证）：XMP/IPTC 重编码保留与 GainMap 保护性跳过已有回归（GainMap 重压保留未实现）、HEIC/JXL/AVIF 的解码质量、>100 MP 与 16-bit CMYK 的内存曲线、长路径与 UNC、`resize` 内核质量。
> 后续进展：V3.29.136–138 已补 16-bit 缩放/输出位深、XMP/IPTC 合成保留用例、>260 字符长路径修复与回归，以及 UNC 环回/8-bit 索引色 PNG 实测；V3.29.139 补真实远端 SMB 断链/清理与 CMYK 转换可见性；V3.29.140 用真实 Adobe Camera Raw GainMap 样片验证并落地保护性跳过；V3.29.145 补 1-bit PNG 实测（libvips 读为 8-bit b-w，重压 PNG 变大按 `SKIPPED_NOT_SMALLER` 跳过）；exFAT 真实卷与 >100MP 真实素材仍在待办（GainMap 重压保留未实现）。

**Phase 0 门禁已过，可以开始写主脚本。** 每次换版本或换构建都必须重跑 `Test-Image-Environment.ps1`。

### Phase 1：核心流水线 — **已完成（2026-12-01）**

计划范围：参数与校验 → 路径规范化与扫描 → 输入根标签与相对映射 → 全批次碰撞预检 → 静态格式识别与动画/多页拒绝 → photo/graphics × 三种目标格式 → 两段式 vips 调用（ArgumentList、双流日志、超时、进程树终止）→ partial 与失败清理。

实际交付（`Compress-Image.ps1` 约 1130 行 + `image-profiles.json`）：

| 计划项 | 实际形态 |
|---|---|
| 参数与校验 | `-InputPath[]`、`-OutputPath`、`-Profile photo|graphics`、`-TargetFormat Source|JPEG|PNG|WebP`、`-Quality`、`-MaxLongEdge`、`-AlphaBackground`、`-InputName[]`、`-Recursive`、`-Overwrite`、`-KeepFailedTemp`、`-WhatIf`、`-VipsPath`、`-FileTimeoutSeconds 600`、`-ExitWithCode` |
| 扫描 | 扩展名白名单只做初筛（含 `.gif/.tif/.heic/.avif` 等"认识但不支持"的），真实格式靠文件头魔数判；`_logs` 与 `*.image-batch.json` 不进候选 |
| 输入根标签 | 省略 `-InputName` 时取目录叶名；多根同叶名或标签重复在扫描后立即抛错 |
| 碰撞预检 | 编码前对全部目标路径 `OrdinalIgnoreCase` 查重，冲突抛错终止整批，`-Overwrite` 不豁免 |
| 格式门禁顺序 | 魔数不匹配 → `vipsheader -a` 探测 → `n-pages`/`acTL` → 支持矩阵，这样动画 GIF 报 `SKIPPED_ANIMATED_OR_MULTIPAGE` 而不是笼统的"不支持" |
| 变换 | 单进程多段：`autorot`（orientation≠1 时）→ `flatten`（目标 JPEG 且有 alpha）→ `thumbnail --size force --no-rotate`（缩放）→ 保存（`--keep all`） |
| 验证 | 回读容器魔数、同格式时位深不变、尺寸符合缩放预期、页数为 1、alpha 与目标格式一致；随后比对源文件未变，再 `Move-Item -Force` 发布 |
| 失败清理 | 临时名与中间 `.v` 文件同目录，失败即删；`-KeepFailedTemp` 保留现场 |
| 日志 | `_logs/batch-image-<runId>.log`、`events-image-<runId>.jsonl`、`vips-<runId>/<相对路径>.vips.log` |

**与本文规格的偏差（有意，且已在此登记）**：

1. **没有两段式 `*.partial.<ext>` 命名**：改成"同目录临时名 + 校验通过后 Move"，语义等价（校验前不碰最终目标），但省掉一次整文件复制。
2. **没有 `Get-ImagePolicy` 签名合并**：Phase 1 不做 manifest，签名无处落地；`imagePolicyVersion` 只作为常量与 `batch-start` 事件字段存在。（**Phase 2 已补**：`Get-PolicyDescriptor` / `Get-PolicySignature` 落地，见下。）
3. **没有 `--vips-fatal` 全图求值**：Phase 1 的验证只到结构层。（**Phase 2 已补**：发布前 `Invoke-FullDecodeVerify` 整幅解码，失败整份不落地。）
4. **`-AlphaBackground` 语法是 `"R G B"`**（三个 0–255 整数），不是十六进制；`-TargetFormat JPEG` 且未给底色时**启动即抛错**，比规格要求的"运行到该文件才拒绝"更早。
5. **并发保持 1**：规格 §11.1 的进程级并发（`-MaxWorkers`）未实现，`--vips-concurrency` 也不传——Phase 0 实测单图多线程无收益，Phase 1 先保证正确性。（**后来的并发实现已补**：见本节之后「并发（`-MaxWorkers`）」；默认仍是 1，串行语义不变。）

验收结果：单图/单目录/多目录/递归/碰撞/续跑语义（`SKIPPED_EXISTS` + `-Overwrite`）/透明转 JPEG/缩放/graphics 三格式/ICC 与 EXIF 保留/超时终止/空输入 exit 2 全部实机通过；结果逐项记在 `docs/CODE-MAP.md` §10.7。

### Phase 2：归档安全与可观测性（已完成）

manifest schema 1（含签名与验证分项）→ 五态续跑与 `-Overwrite` → 源未变检查 → 结构/元数据/完整解码验证 → 原子发布与 manifest 原子写 → CSV/JSONL/summary。

交付：可重复运行、可中断续跑的首个可用版本。**实际形态**：

- 清单 `<产物>.image-batch.json`：`schemaVersion=1`、`imagePolicyVersion`、`policySignature`、`profile`、`policy`、`source{fullPath,length,lastWriteTimeUtc,sha256}`、`output{fileName,length,width,height,format,bandFormat,hasAlpha,pages}`、`verification{...}`、`tool{vipsVersion,vipsPath}`、`runId`、`createdAt`；写 `.tmp` 后 `Move`。
- 五态判定顺序：清单缺失/版本不认识 → untracked；策略签名不等 → stale；源大小不等 → stale；mtime 变了再比 SHA-256 → stale；产物结构不符 → invalid；全对上 → exists。
- 发布链路：`.partial` 写完 → 结构回读 → 源指纹复核 → 完整解码（`--vips-fatal avg`，判"≠0"）→ `Move` 发布 → 写清单 → 记 CSV 行。
- 互斥：输出根级命名互斥量；`Global\` 创建成功但抢不到 → 整批 `SKIPPED_LOCKED`（**不降级到 `Local\`**，那是锁形同虚设的写法）。只有创建 Global 对象本身失败才降级。
- 报表：`report-image-<runId>.csv`（23 列，UTF-8 BOM，逐文件追加）、`summary-image-<runId>.json`（含 `statusBreakdown`/`validationBreakdown`）。

**Phase 2 的偏差（有意，已登记）**：

1. **`-VerifyExistingDecode` 语义比"补做"更强**：对本次复用的每个产物强制重做完整解码（即使清单里已记 `FULL_DECODE`）。原因：只补 `STRUCTURE_ONLY` 挡不住"字节数没变但内容被就地改坏"，实测同长度写零的产物会被当作已验证复用。
2. **源指纹是"两级"而不是每次全量哈希**：大小不等直接 stale；只有 mtime 变了才去算 SHA-256。这样复制/touch 触发的 mtime 变化不会导致整批重压。
3. **`SKIPPED_LOCKED` 归 0 而不是 1**：它不是"需要人处理的数据问题"，而是"这次没跑，请稍后重试"，与视频侧的 `SKIPPED_LOCKED` 口径一致。

### Phase 3：编排、文档与契约（已完成，编排脚本取消）

`Search-Logs.ps1 -MediaType` → `Test-Media-Contract.ps1` → README/CHANGELOG/VERSION 同步 → PROJECT-PLAN 与 CODE-MAP 标注实际状态 → 升级与回滚说明。

`Run-ImageBatch.ps1` **决定不做**：`-InputPath` 已接受多根、`-InputName` 已能分层，独立编排脚本只会把参数透传一遍再多一层失败面。真需要跨根策略（不同 profile 跑不同根）时再按需加，而不是先占个文件名。

`Test-Media-Contract.ps1` 用 AST 静态读取三份脚本 + 两份 profile JSON，断言 28 项契约（日志命名、状态白名单、需处理集合、退出码、清单后缀、报告列、profile 三方一致，以及并发参数与三层限流）。当前 PASS 27 / WARN 1（`SKIPPED_HDR_OR_10BIT` 是历史状态）/ FAIL 0。

顺带修掉契约脚本在 Windows PowerShell 5.1 上的一个真缺陷：读 `image-profiles.json` 用 `Get-Content -Raw` 未指定编码，而该文件有意无 BOM，5.1 按 ANSI 解码后中文 `note` 变乱码、`ConvertFrom-Json` 直接抛错（7 默认 UTF-8，只在 5.1 暴露）。现显式 `-Encoding UTF8`，两个运行时都是 28 项、exit 0。

### 并发（`-MaxWorkers`）— **已完成（2026-12-01）**

规格 §11.1 落地形态，按"先限流再并发"实现：

| 设计点 | 实际形态 |
|---|---|
| 并发载体 | 父进程扫描/预检后写 `jobs-image-<runId>.json`，起 N 个 `pwsh -File Compress-Image.ps1 -WorkerJobsFile ...` 子进程；每个 worker 只处理 `(序号-1) % N -eq i` 的切片，回写 `worker-image-<runId>-w<i>.json` |
| 默认值 | `-MaxWorkers 1`（ValidateRange 1..16），默认严格串行，行为与之前完全一致 |
| 三层限流 | CPU `min(8, 逻辑核-1)`；内存按"最大图峰值 ≈ 宽×高×通道×样本字节×2 + 96 MB"（V3.29.135 实测校准）占空闲物理内存 45%；不超过候选张数。削减记 `workers-cpu-capped` / `workers-memory-capped` / `workers-memory-unknown` |
| 资源隔离 | 每 worker `--vips-concurrency=1`（`$script:VipsConcurrency=1`）、进程优先级 `BelowNormal`、`CreateNoWindow`、stdout/stderr 落 `worker-image-<runId>-w<i>.console.log` |
| 锁与账本 | 父进程整批持有输出根互斥量；worker 不抢锁、不写 CSV/summary、不做续跑判定（判定仍在父进程），只写自己的日志/事件/结果 JSON |
| 失败处理 | worker 无结果 → 其切片按 `FAILED` 记账（原因指向 console log）；父进程 `finally` 对残留子进程 `Kill($true)`；worker 每个文件前查 `-WorkerParentPid`，父进程消失即 `exit 1`，不留孤儿写输出根 |

实测：8 张 24 MP 图串行 4.4 s / 4 进程 3.3 s，产物 SHA-256 与串行逐字节相同；16 核 9.78 GB 空闲机器上 `-MaxWorkers 16` 被削到 6；强杀 worker → 该片 FAILED、exit 1；强杀父进程 → 6 s 内无残留 worker；并发期间第二实例整批 `SKIPPED_LOCKED`、exit 0。

### Phase 4：基准与调参

**已交付（2026-12-01）**：`Benchmark-Image-Profile.ps1` 读同一份 `image-profiles.json`，按 `Profile × TargetFormat × Quality × MaxLongEdge` 矩阵逐格跑真实流水线，量压缩率、整格耗时、逐文件耗时、vips 峰值内存（80 ms 采样）、FFmpeg PSNR/SSIM，输出 CSV + JSON + Markdown；`Test-Image-Benchmark.ps1`（14 项）把报告本身当成被测对象。首轮用三张 16MP 手机照片实测：Q85 默认 −75.2%、Q80 −79.9%、Q75 −82.9%；WebP Q82 体积只有 JPEG Q82 的 46%，但耗时 2.6 倍、峰值内存 3.3 倍，且文字/二维码肉眼发糊。结论与数据在 `docs/IMAGE-QUALITY-BENCHMARK.md`，人眼并排评估仍是改默认值前的最后一步。

### Phase 5：格式扩展（可选，独立 PR）

TIFF → BMP → HEIC/HEIF → AVIF → RAW。每种格式都要"Windows 构建能力检查 + 格式策略 + 样本 + 回归"，不能因为上游支持就认为当前构建支持。

**TIFF 已交付（2026-12-01）**：`SupportedSourceFormats` 加 `TIFF`；`Get-ImageTargetFormat` 在 `-TargetFormat Source` 时把 TIFF 映射到 PNG（无损、保 alpha，且不用为生成端再验一遍 `tiffsave`）；`-TargetFormat JPEG|PNG|WebP` 仍可显式指定。8.18.8 实测：8 位 RGB → `uchar/srgb`、灰度 → 1 band `b-w`、带 alpha → 4 band `srgb`（报表 `HasAlpha=True`）、16 位 → `ushort/rgb16`（位深未截断）、CMYK → 3 band `srgb`（`pngsave` 不收 CMYK，libvips 自动转，已记入 README 已知限制）、两页 TIFF → 整份跳过。回归见 `Test-Image-Tiff.ps1`（21 项）。

**BMP 已交付（2026-12-01）**：`SupportedSourceFormats` 加 `BMP`、从 `DefinitelyUnsupportedFormats` 移除，`Get-ImageTargetFormat` 与 TIFF 同一条映射（`Source` → PNG）。实测 8.18.8：24 位真彩 → 3 band `uchar/srgb`、8 位调色板 → 3 band `srgb`、1 位调色板 → 3 band `srgb`、32 位带 alpha → 4 band `srgb` 且 `HasAlpha=True`（alpha 均值与源一致）、负 `biHeight`（top-down）与正 `biHeight`（bottom-up）存同一张图产出**逐字节相同**的 PNG。**读 BMP 走 `magickload` 而不是 `bmpload`**（本机构建两者都没有 `bmpsave`），换 libvips 时必须检查 ImageMagick 委托是否存在。回归见 `Test-Image-Bmp.ps1`（17 项）。

**AVIF 已交付、HEIC 判定为阻断（2026-12-01）**：`SupportedSourceFormats` 加 `AVIF` 并从 `DefinitelyUnsupportedFormats` 移除；`Get-ImageTargetFormat` 对 AVIF 走独立分支——`Source` 默认落 JPEG（AVIF 是有损源，写 PNG 会把 95 KB 撑到 387 KB 且不增加信息），要保住解码像素就显式 `-TargetFormat PNG`（带 alpha 时 PNG 保留 4 band）。同时补了一条逐文件守卫：目标格式由源推导成 JPEG、源又带 alpha、却没给 `-AlphaBackground` 时，记 `FAILED` 而不是让 `flatten` 退成 libvips 默认黑底——这是"不替用户决定底色"这条既有原则在推导路径上的补漏。HEIC 用 libheif 官方样本实测：头能读、像素读不出（缺 `libde265`），`magickload` 也没有 HEIC 解码器，因此不放开、不假装支持。回归见 `Test-Image-Heif-Avif.ps1`（15 项）。

---

## 14. 测试与验收矩阵

| 组 | 场景 | 关键断言 |
|---|---|---|
| Environment | vips 缺失、版本不符、缺 loader | 快速失败并指明缺什么，不自动下载 |
| Single | 单张 JPEG/PNG/WebP | 目标正确、报表完整、源未变 |
| Batch | 平铺、递归、空目录 | 文件数与相对路径正确；空目录 → `batch-empty` / exit 2 |
| Multi-root | 两个根、同名文件、重复标签 | 输出隔离；标签重复或映射碰撞 → 预检失败 |
| Collision | `A.jpg`/`A.JPG`、归一后同名 | 整批拒绝，`-Overwrite` 也不放行 |
| Path | 中文、空格、`[]`、全角标点、UNC、长路径 | 全部走 `-LiteralPath` / `ArgumentList` |
| Format | 伪装扩展名、损坏、零字节、不支持格式 | 按实际格式判定，状态与原因可诊断 |
| Animation | GIF、APNG、动画 WebP、多页 TIFF | `SKIPPED_ANIMATED_OR_MULTIPAGE`，绝不只输出首帧 |
| Orientation | 1–8 | 视觉方向正确、尺寸正确、只旋转一次 |
| Alpha | 有/无 alpha；透明 PNG→JPEG 未给背景 | 保留 alpha；未给背景必须拒绝；给了背景结果可预期 |
| ICC | sRGB / Display P3 / CMYK / 无 ICC | PreserveAll 下一致，或明确拒绝并记录 |
| Metadata | EXIF/XMP/IPTC/GPS/StripAll | 行为与策略一致；不声称"只删 GPS" |
| Geometry | `-MaxLongEdge` 0 / 指定 / 小图 | 默认不变；缩放保持比例；不放大；整数回读一致 |
| Profile | photo/graphics × 3 格式 | 实际参数与 `image-profiles.json` 逐项一致 |
| Larger | 噪点图、已优化小图、JPEG→PNG | 同格式不发布变大；显式转换发布并如实记负数 |
| Resume | 二次运行、源变、参数变 | `SKIPPED_EXISTS` / `SKIPPED_STALE_EXISTING`，不误认旧清单 |
| Untracked | 手工放置输出无 manifest | 不认领、不覆盖 |
| Overwrite | 编码中途失败 | 旧输出完整，partial 清理干净 |
| Source mutation | 处理中改源 | 发布前拒绝，`FAILED_SOURCE_CHANGED_DURING_PROCESSING` |
| Full decode | 截断/损坏输出 | 验证失败，不发布 |
| Timeout | 假 vips 永不退出 | 超时杀进程树、记事件、清理临时文件 |
| Disk | 空间不足、写失败 | 文件级失败、批次继续、源与旧输出不变 |
| Lock | 两个实例同输出根 | 后启动者整批 `SKIPPED_LOCKED` |
| Logs | 两类媒体共用 `Search-Logs` | 老视频日志仍可检索；图片行渲染正确；`-Profile photo` 不报错 |
| Contract | 两个主脚本的状态/列名/命名/退出码 | `Test-Media-Contract.ps1` 静态比对通过 |

首版验收门槛：

1. `Test-Image-Environment.ps1` 通过，`docs/IMAGE-FORMAT-POLICY.md` 已产出。
2. 上表全部通过；`Test-Regression.ps1` 与现有视频专项测试无回归。
3. Windows 11 真实样本端到端：单图、多目录、失败恢复、二次续跑。
4. 运行前后对源目录做清单/指纹比对：零修改、零删除。
5. 至少一组人像/风景/截图完成人眼并排检查。

---

## 15. 风险

| 风险 | 后果 | 控制 |
|---|---|---|
| 构建缺格式插件 | 装上了但个别格式运行期失败 | 环境测试逐格式探测；锁版本 |
| 动图/多页只读首页 | 静默丢帧 | 页数/动画门禁；不确定就跳过 |
| jpegsave 隐式丢 alpha | 透明素材变黑底 | 保存前显式 flatten；未给背景直接拒绝 |
| Orientation 二次旋转 | 照片方向错 | 1–8 样本；autorot 后回读标签 |
| ICC 丢失或误转 | 色彩偏差 | keep=all；回读 ICC；不自动转 sRGB |
| 多步中间态残留 | 目录里出现 `.v` 垃圾、磁盘被吃满 | 命名统一、失败必清、预检含残留 |
| 解码警告被当成功 | 损坏文件被认领 | `--vips-fatal` + 截断样本负向测试 |
| 输出变大 | 批次反而更占空间 | 同格式不发布；显式转换如实记录 |
| 目标名碰撞 | 覆盖别的图 | 全批次预检，`-Overwrite` 不豁免 |
| manifest 不完整 | 错误续跑 | 版本、签名、逐项验证；旧清单降级处理 |
| 线程默认拉满 | 长时间高负载、机器不稳 | 默认 4，可降到 2，环境变量封顶 |
| 与视频共用输出根 | 两边续跑互相污染 | 预检拒绝 + 独立 mutex |
| 日志检索被硬编码拦住 | 图片日志查不到 | 三处白名单/模板改造 + 双媒体回归 |
| 第三方二进制供应链 | 运行未审的二进制 | 官方 release、固定版本、手动安装 |

---

## 16. 版本与变更管理

- 图片用独立 `schemaVersion`（manifest）与 `imagePolicyVersion`（压缩策略），不复用 `kitVersion=3.8`。
- 加图片功能不重压任何视频：视频 manifest 与参数签名保持不变。
- 影响输出字节/像素的配置变化必须升 `imagePolicyVersion`；只改日志格式不动版本。
- 行为变化同步五处：代码、`CHANGELOG.md`、`README.md`、受影响的测试、受影响的 docs。
- 图片首次发布前才确定版本号；方案阶段不改 `VERSION.txt`，不在 README 写"已支持图片"。
- 新增格式必须同时更新：格式矩阵、环境探测、样本、CLI 文档、失败状态说明。

---

## 17. 参考

- 安装：<https://www.libvips.org/install.html>
- 8.18.8 发布：<https://github.com/libvips/libvips/releases/tag/v8.18.8>
- Windows 构建：<https://github.com/libvips/build-win64-mxe/releases/tag/v8.18.8>
- 8.18 API 索引：<https://www.libvips.org/API/8.18/>
- `VipsForeignKeep`：<https://www.libvips.org/API/8.18/flags.ForeignKeep.html>
- `jpegsave`：<https://www.libvips.org/API/8.18/method.Image.jpegsave.html>
- `pngsave`：<https://www.libvips.org/API/8.18/method.Image.pngsave.html>
- `webpsave`：<https://www.libvips.org/API/8.18/method.Image.webpsave.html>
- `autorot`：<https://www.libvips.org/API/8.18/method.Image.autorot.html>

---

**实施原则：先证明 libvips 在当前 Windows 构建上能正确处理方向、ICC、Alpha、页数与全解码，再写批处理主脚本；先保证不丢图、不覆盖、不误续跑，再追求更高压缩率。**

