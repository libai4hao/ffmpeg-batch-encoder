# Code Review — FFmpeg Multi-Resolution Batch Kit V3.8.1

## 审查范围与结论

本轮审查覆盖 `Compress-Video.ps1`、`Benchmark-Profile.ps1`、`Search-Logs.ps1`、`Run-NightBatch.ps1`、`Test-Environment.ps1`、`Test-Regression.ps1`、FFmpeg/FFprobe 参数拼装、分辨率/SAR/旋转、位深和色彩元数据、音轨/字幕映射、覆盖与断点恢复、日志/进度和任务退出码。

**结论：** V3.8 已由用户在 Windows PowerShell 7.6.10 上执行环境检查和混合分辨率回归首轮；首轮 8 个成功、2 个预期跳过，文件级断点识别也工作，但第二次全跳过批次在汇总阶段暴露空集合 `Sum` 缺陷，导致该次回归未完成。V3.8.1 已修复该问题并新增回归断言，仍需用户在原 Windows 环境重新执行以确认补丁。

## 本轮发现并修复的问题

### V3.8 附加修订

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
| High | 旧输出仅因 FFprobe 可读取就被当成成功，不能证明源文件/参数/输出结构匹配 | 旁置 JSON 清单校验源路径、大小、修改时间、编码设置、FFmpeg 版本、输出 codec/Profile、分辨率、pix_fmt、时长、音轨/字幕数和输出字节数；不匹配不会自动覆盖 |
| High | `yuvj420p` full-range 输入可能被错误当作 limited range | 在 FFprobe 未给 `color_range` 时按 full range 处理；编码后核对 full-range 标记 |
| Medium | 搜索根目录存在根级 `_logs` 时，旧检索逻辑会缩窄到该目录，漏掉 `Live/Movies/MMD` 的嵌套日志 | V3.8.2 已实装：保留调用方根目录，递归检索所有下级 `_logs` |
| Medium | 空目录配合 `-ExitWithCode` 可能在设置全局状态后仍以进程码 0 返回 | 空批次显式 `exit 2` |
| Medium | 并行启动时同毫秒时间戳可能产生日志/报告文件名碰撞 | 批次 runId 增加短 GUID 后缀（Benchmark sidecar 未落地，见 V3.8.2） |
| Medium | AMF/FFmpeg 构建可能将 8-bit 4:2:0 输出报告为 NV12 或 planar 格式 | AMF 验证允许 `nv12` / `yuv420p` / `yuvj420p`，仍验证 Main、8-bit 4:2:0 和色彩范围；AMF 硬件路径尚待用户机器验证 |
| Medium | VFR 素材按默认帧同步可能重复/丢帧；Benchmark 估速按平均帧率推算不准确 | 主压制增加 `-fps_mode passthrough` 并按 progress 帧数计算 FPS；Benchmark 仍是平均帧率推算（见 V3.8.2） |
| Medium | 旋转/色彩元数据缺失时，StrictMode 或 finally 可能遮蔽原始异常 | 初始化报告字段并通过安全字段读取函数处理可选元数据 |
| Medium | 覆盖输出后保留旧清单可能让中断后的新输出错误匹配旧来源 | 发布新文件前删除旧清单；中断后无清单输出会被视为未跟踪文件 |
| Medium | 显式给出的回归目录可能被脚本在成功后误删 | 自定义目录必须为空；只有额外指定 `-CleanupWorkDirectory` 才在成功后清理 |

## 当前行为约定

- 默认保留源显示分辨率：不放大 720p、不自动把 4K 降为 1080p。
- `-MaxHeight 720|1080|1440|2160` 只下采样超过上限的素材；`0` 代表原分辨率。
- 8-bit SDR 4:2:0 使用 HEVC Main；10-bit SDR 4:2:0 使用 HEVC Main10。
- PQ/HLG、Dolby Vision 和明确 HDR mastering/content-light side data 保护性跳过；BT.2020 的判断遵循上面的 transfer 规则。
- 4:2:2、4:4:4、12-bit+、未知 pixel format 和隔行素材保护性跳过，不做隐式色度/位深转换或去隔行。
- AAC/MP3/AC3/E-AC3/ALAC 尝试直拷；FLAC/常见整数 PCM 转 ALAC；其他音频转 AAC。部分音频即使可封装进 MP4，也不保证所有手机都支持。
- MP4 文本字幕转 `mov_text`；位图字幕、MKV 附件、字体附件以及 ASS/SSA 的完整样式/特效不能完整保留。
- 只处理第一条非封面视频流。源文件不会被删除或覆盖。
- 断点恢复按文件进行；中断中的当前文件从头重压，不支持帧级续压。

## 尚存风险 / 不应夸大的能力

1. **Windows PowerShell 5.1 尚未实机执行。** 用户已在 PowerShell 7.6.10 上完成环境检查和首轮回归（见下方 V3.8.1 章节）；5.1 分支目前只有 UTF-8 BOM 与 AST/静态检查，仍需在 5.1 上跑一次 `Test-Environment.ps1` 和 `Test-Regression.ps1`。
2. **RX 6650 XT AMF 尚未实机验证。** 当前 FFmpeg 环境有 `libx265`，没有 `hevc_amf`；AMF 输出 pix_fmt 适配只是防御性处理，实际仍依赖用户的 FFmpeg build、AMD 驱动和 AMF runtime。
3. **源文件断点指纹不是 SHA-256。** 当前比较路径、文件大小和最后修改时间；若文件内容变化但路径、大小和时间戳完全相同，变更可能无法识别。内容哈希可增强可靠性，但会额外读取整份大文件。
4. **HDR 检测依赖元数据。** 若 HDR transfer/primaries/side data 被全部剥除或错误标记，FFprobe 无法百分之百推断真实 HDR；未知来源需要人工核对。
5. **Local Mutex 只跨同一 Windows 登录会话。** 不同账号/会话不要同时写相同输出目录。
6. **FFmpeg stderr 在进程结束后落盘。** JSONL 进度事件会边编码边保存；突然断电/强杀进程时，尚未读取完的 stderr 诊断日志可能不完整。
7. **MP4/HEVC 不等于所有设备绝对兼容。** 部分 Windows 安装可能需要 HEVC 扩展，部分旧设备不支持 Main10 或个别复制的音频编码；应在目标设备抽样播放。
8. **批次总进度按文件数量计权。** 当前文件进度按时间；总百分比与 ETA 在文件时长/分辨率差异很大时只作估算。
9. **内容类型不能靠 FFprobe 自动判断。** 实拍、电影、MMD 需要通过目录或 `-Profile` 指定。

## 当前环境完成的验证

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

## 首次在 Windows 上必须执行

```powershell
.\Test-Environment.ps1
.\Test-Regression.ps1 -KeepWorkDirectory
```

回归通过后，再用实拍/电影/MMD 各一段短样片运行完整压制，检查 CSV、JSONL、FFmpeg stderr、音轨/字幕和目标设备播放，再启动整夜批次。


## V3.8.1 — 基于用户 Windows 实机日志的增量 Code Review

### 用户提供的实机环境与测试证据（2026-11-28）

环境检查实际通过：PowerShell 7.6.10；FFmpeg/FFprobe `2026-11-11-git-23c4540053-full_build-www.gyan.dev`；`libx265`、`hevc_amf` 和 `-progress pipe:1` 均可用。

首次混合分辨率回归批次：发现 10 个样片，8 个编码及完整解码成功，2 个按设计保护性跳过（BT.2020 transfer 未知、HDR10）。日志还支持以下行为已在用户机器执行成功：720p/1080p 原尺寸保留；1440p/4K 限高 1080p；BT.2020 SDR 通过；SDR Main10 输出；full-range 输入输出；第二次运行识别了 8 个有匹配清单的现有产物。

### 用户日志暴露的缺陷

**High — 全跳过批次汇总崩溃。** 第二次运行中没有任何新编码 `SUCCESS` 项，`$successfulRows` 为空。代码对空集合调用 `Measure-Object -Property ... -Sum` 后直接访问 `.Sum`，在用户的 PowerShell 7.6.10 + `Set-StrictMode -Version Latest` 环境触发“找不到属性 Sum”，导致步骤 5 完成文件级跳过检查后，批次 JSON 汇总阶段崩溃。该缺陷不会破坏已经完成的 MP4，但会让第二次运行缺少完整 summary 并中止后续回归步骤。

**V3.8.1 修复：**

- 使用带 `[AllowEmptyCollection()]` 的 `Get-SafeSum` 显式累加，空列表返回 0，不再依赖空 `Measure-Object` 的输出对象结构。
- 所有汇总路径（扫描大小、全体源、成功编码源/输出、已验证源/输出、编码耗时、逐分辨率汇总）统一走 `Get-SafeSum`。
- `SKIPPED_EXISTS` 行重新读取已验证文件字节数，并填充输出路径/大小/缩减率/压缩比。
- 汇总分别记录新编码产物 (`outputTotalBytes`) 和整个本批已验证产物 (`verifiedOutputBytes`)。因此第二次运行可以正确报告“本次新编码 0 字节，但已有 8 个输出已验证”。
- 回归脚本新增第二次运行 summary JSON 和字节统计断言。

### 由日志观察到但不属于编码故障的现象

- 测试片段只有 1–2 秒且源码率很低；MP4 容器、音频/视频头、HEVC 参数集开销可能大于编码节省，因此 720p/1080p/1440p-SAR 的输出出现负缩减率。这不能用于推断实际电影/实拍/MMD 的压缩表现。应该用真实 1–3 分钟片段比较。
- 首轮总量显示 `0 GB` 是因为日志只按 GB 保留两位小数；V3.8.1 改为自适应 B/KB/MB/GB/TB 显示。
- 用户日志中 SAR 样片的显示几何此前打印为 1440×1080，但 SAR 4:3 对应 DAR 16:9。V3.8.1 修正 DisplayWidth 计算，并在回归中断言 1920×1080 的显示尺寸。

### 当前回归状态

用户提供的日志已验证首批步骤和二次运行的文件级恢复逻辑，但在步骤 5 的最终汇总处中断，因此 `[6/8]` 原分辨率保留、`[7/8]` anamorphic SAR 限高、`[8/8]` 完整结束尚未由该次日志证明。V3.8.1 已为上述三个阶段保留原测试，并增加全跳过批次汇总的断言；需要在用户 Windows 环境再次执行 `Test-Regression.ps1 -KeepWorkDirectory` 验证补丁。

### 保持不变的兼容性决策

本热修复不修改编码命令、CRF、Preset、分辨率缩放或输出流结构，因此来源清单 `kitVersion` 继续为 `3.8`，不会让已验证 V3.8 输出仅因日志统计修复而失效，也不要求重新压制。

## V3.8.2 — 代码与文档一致性校正

对 61 项可验证断言逐项比对（AST 提取参数 + 实现比对 + 行为实测），明细见 `CONSISTENCY-AUDIT.md`。

### 已修复（Search-Logs.ps1）

- 新增 `-ResolutionClass` 过滤（SD/HD/FHD/QHD/UHD 五档）：Report 行读取 CSV 的 `ResolutionClass` 列，Event 行读取 JSONL 的 `resolutionClass` 字段；旧日志无该字段时不匹配。
- 取消「根目录存在 `_logs` 就收窄到 `<root>\_logs`」的逻辑，保留调用方根目录；实测 `root\_logs` + `root\Live\_logs` 两组批次可同时检索到。
- `-Status` 白名单更新为当前全部状态（`SKIPPED_HDR`、`SKIPPED_AMBIGUOUS_BT2020`、`SKIPPED_UNSUPPORTED_FORMAT`、`SKIPPED_AMF_10BIT`、`SKIPPED_STALE_EXISTING`、`SKIPPED_UNTRACKED_EXISTING`、`SKIPPED_LOCKED` 等），旧 `SKIPPED_HDR_OR_10BIT` 仍保留兼容。
- `-FailuresOnly` 与主脚本“失败/需处理”口径统一：FAILED、SKIPPED_INVALID_EXISTING、SKIPPED_STALE_EXISTING、SKIPPED_UNTRACKED_EXISTING；CSV 行级别同步标为 ERROR。
- 实测：根目录+嵌套两批次检索 2/2、`-ResolutionClass FHD_1080P_CLASS` 精确命中、`-Status SKIPPED_STALE_EXISTING` 可检索、`-FailuresOnly` 覆盖 stale、非法类名按预期报错。

### 文档回写（暂不补代码）

以下声明与 `Benchmark-Profile.ps1` 现状不符，本次按现状修正文档，代码维持原样：

- 10-bit SDR 样片支持：README §2 改为“仅接受 SDR 8-bit 4:2:0”。
- 基准报告字段：README 改为实际列出的 InputFile/Profile/CRF/EncodeFPS/RealTimeFactor/体积/码率/压缩比。
- 样片输出名与 runId 的 GUID：仍未实现，相关声明已标注。
- 隔行拒绝、limited/full range 保留、`-fps_mode passthrough`、输出 Profile/pix_fmt/range 校验、测量后完整解码复核：仍未实现。
- FPS 仍为 `时长 × avg_frame_rate / 耗时`。

### 其他文档校正

- README 日志结构示例补上 runId 的 `-{8位GUID}` 后缀。
- README 补默认输出目录：省略 `-OutputPath` 时为输入路径上一级的 `encoded`。
- `profiles.json` 的 `code_review.version` 对齐到 `3.8.2`（`kit_version` 仍为 sidecar 版本 `3.8`）。

