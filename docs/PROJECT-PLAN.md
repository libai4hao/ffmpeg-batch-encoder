# 项目方案 — ffmpeg-batch-encoder

本文是这套工具的**设计说明**：为什么这样切分、每条策略守什么底线、下一步往哪走。使用方式、参数、示例见根目录 `README.md`；分辨率数字见 `Resolution-Guide.md`；代码结构见 `docs/CODE-MAP.md`。

当前版本 V3.9.0，配套 FFmpeg 2026-11-11 实测。

## 1. 目标与边界

目标：把一个装满录屏、手机视频、番剧、MMD 的目录，收敛成"体积可控、能长期存、随时能播"的 HEVC MP4 归档，且**中断可续、失败不污染、源文件永不丢**。

明确的边界：

- 不做媒体库管理（不刮削、不整理剧集、不建索引），不做播放器。文件名与目录结构原样映射到输出。
- 不做转码农场：一次一批、单任务串行，不追求吞吐。
- 不做 HDR→SDR：HDR / Dolby Vision / BT.2020 标签不全的源一律隔离，交人工。
- 不追求"最好画质"，追求"这批归档在十年后打开还能正常播、体积对得起内容"。CRF 与 preset 是经验值，不是竞赛参数。

## 2. 为什么是单文件批处理 + 旁路脚本

这套工具的使用频率是"每季度一次、跑一晚上"，不是常驻服务。因此：

- 全部编排放在 `Compress-Video.ps1` 一个文件里，函数按阶段排列，读一遍就能跟完整条流水线；没有模块拆分、没有插件机制、没有配置中心。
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

输出写在 `*.partial.mp4`，全部校验通过后才 `Replace/Move` 到最终名。发布前校验源文件仍在原样（大小 + mtime），防止"编码期间源被移动/改写"导致账实不符。源文件从不删除、从不改写。

### 3.6 续跑与记账

每个输出旁边一份 `<输出名>.mp4.ffmpeg-batch.json` 清单，记录源指纹（大小 + mtime ticks）、编码参数哈希、输出结构、FFmpeg 版本、完成时间。重跑时按四态判定：`SKIPPED_EXISTS`（完全一致，零成本跳过）/ `SKIPPED_STALE_EXISTING`（参数或源变了）/ `SKIPPED_INVALID_EXISTING`（结构或解码不过）/ `SKIPPED_UNTRACKED_EXISTING`（有文件无清单，不认领）。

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
- **单任务串行 + 输出目录互斥锁**：同机并发跑同一输出目录会互相踩清单，用命名 mutex 挡住，撞锁记 `SKIPPED_LOCKED`。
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
| **V3.10.1** | **报表口径与一致性** | AMF 质量目标分列（`RateControl`/`QualityTarget`/`QpI`/`QpP`）、Profile 三处一致性测试 |

更早的版本见 `CHANGELOG.md`；每个版本的验收都要求：`Test-Regression.ps1` 全过 + 相关单项测试 + 至少一次真实素材端到端（含中断续跑）。

## 7. 路线图（按价值排序，未排期）

1. **VMAF/SSIM 旁路脚本**：抽样算质量分，回答"CRF 20 与 22 差多少"，不回写主流程。（V3.9 方案里的 3.4，未实施）
2. **HDR 只读标注**：不改画面，只在 CSV/manifest 标出 HDR 类型与峰值亮度，便于后续人工挑选工具链。
3. **AMF 质量对齐**：CQP 与 x265 CRF 目前不可比，需要固定片源做质量-码率曲线（报表字段已在 V3.10.1 分列，缺的是曲线本身）。

~~ffprobe 超时~~：V3.10.0 已用 `-ProbeTimeoutSeconds` 关闭（探测、编码、全解码三段各有超时）。

~~AMF 报表字段~~：V3.10.1 已加 `RateControl`/`QualityTarget`/`QpI`/`QpP`，`CRF` 保留为兼容列。

~~Profile 单点定义~~：V3.10.1 用 `Test-Profile-Consistency.ps1` 保证三处一致，仍不抽公共模块（脚本要能单独拷走）。

已完成：三份历史审查（`CODE-REVIEW.md`、`REVIEW-V3.8.6.md`、`CONSISTENCY-AUDIT.md`）合并为 `docs/REVIEW-HISTORY.md`，仓库根目录只保留使用手册与策略说明。

明确不做：HDR→SDR 自动转码、多任务并发、GUI、容器化。

## 8. 文档职责

| 文件 | 职责 | 读者 |
|---|---|---|
| `README.md` | 使用手册：参数、示例、已知限制、故障处理 | 使用者 |
| `Resolution-Guide.md` | 分辨率策略与档位换算 | 调参的人 |
| `docs/PROJECT-PLAN.md` | 本文：设计意图、边界、路线图 | 维护者 |
| `docs/CODE-MAP.md` | 代码结构、流水线落点、改动触点 | 改代码的人 |
| `docs/REVIEW-HISTORY.md` | 审查记录合并版：V3.8 → V3.9.0 每轮发现、处理、仍开放的限制 | 追溯决策的人 |
| `CHANGELOG.md` / `VERSION.txt` | 变更日志与一致性声明 | 升级前核对 |

## 9. 变更规则

1. 改行为必须同时动四处：代码、`CHANGELOG.md`、`README.md`（面向用户的描述）、受影响的测试。只改代码的 PR 视为未完成。
2. 影响输出字节的改动要评估 manifest 兼容性：能靠"缺省值"兼容就不动 `kitVersion`；必须失效旧输出时在 CHANGELOG 写明重压范围。
3. 新参数必须回答三个问题：与既有参数是否冲突（要显式报错）、是否进 manifest（影响续跑判定）、是否进 CSV/summary（影响事后核对）。
4. 回归门槛不变：`Test-Regression.ps1` 全绿 + 至少一个针对新行为的断言。
