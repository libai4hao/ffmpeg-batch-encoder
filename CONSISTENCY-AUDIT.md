# 代码与文档一致性核验 — V3.8.1

核验日期：2026-11-28
范围：`Compress-Video.ps1`、`Benchmark-Profile.ps1`、`Search-Logs.ps1`、`Run-NightBatch.ps1`、`Test-Environment.ps1`、`Test-Regression.ps1`、`profiles.json` 与 README / CHANGELOG / CODE-REVIEW / Resolution-Guide / Performance-Estimates 的描述逐项比对。
方法：PowerShell AST 提取全部参数与默认值；grep 关键实现；对可执行行为做实测（Search-Logs 两种场景）。

## 结论

**主压制链路（Compress-Video.ps1）与文档高度一致；不一致集中在 Search-Logs 与 Benchmark-Profile 两个辅助脚本。**

共核对 61 个可验证断言：49 项一致、12 项不一致（P1 6 项、P2 5 项、P3 1 项）。P1 均为「文档/变更日志声称已实现，代码里没有或行为相反」。

## 一、已确认一致的关键项（抽样）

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

## 二、不一致清单

### P1-1 Search-Logs 不存在 `-ResolutionClass` 参数

- 文档：README 第 295、298、322 行示例与参数列表；CHANGELOG 第 78 行「日志检索增加 `-ResolutionClass`」。
- 代码：`Search-Logs.ps1` param 块无此参数，全文无 `Resolution` 过滤逻辑。
- 实测：`-ResolutionClass FHD_1080P_CLASS` → `A parameter cannot be found that matches parameter name 'ResolutionClass'`。
- README 中两条示例命令当前必然报错。

### P1-2 Search-Logs 仍会把根目录收窄到 `<root>\_logs`，嵌套日志漏检

- 文档：README 第 322 行「递归扫描其所有下级 `_logs`，不会漏掉任何一类」；CHANGELOG 第 28 行、CODE-REVIEW 第 27 行均称「保留调用方根目录」。
- 代码：`Search-Logs.ps1` 第 28-30 行，只要 `<root>\_logs` 存在就把 `$resolvedRoot` 指向它。
- 实测：构造 `root\_logs\report-root.csv` 与 `root\Live\_logs\report-live.csv`，`-Root root -RecordType Report` 只返回 1 条（root 级），`Live` 批次被漏掉。
- 与 CODE-REVIEW 自己描述的「旧逻辑缺陷」完全一致，说明该修复未落地。

### P1-3 Search-Logs 的 `-Status` 白名单过期，新状态无法检索

- 代码：`Search-Logs.ps1` 第 22 行只接受 `SUCCESS / FAILED / SKIPPED_EXISTS / SKIPPED_INVALID_EXISTING / SKIPPED_HDR_OR_10BIT / SKIPPED_INTERLACED / SKIPPED_EXISTING_HEVC`。
- 现状：主脚本已不产生 `SKIPPED_HDR_OR_10BIT`；`SKIPPED_HDR`、`SKIPPED_AMBIGUOUS_BT2020`、`SKIPPED_UNSUPPORTED_FORMAT`、`SKIPPED_AMF_10BIT`、`SKIPPED_STALE_EXISTING`、`SKIPPED_UNTRACKED_EXISTING`、`SKIPPED_LOCKED` 全部被参数校验拒绝。
- 影响：README §4/§7 引导用户按需处理状态排查，但这些状态检索不了。属于代码缺陷，不是纯文档问题。

### P1-4 Benchmark 输出名与 runId 未加 GUID

- 文档：CHANGELOG 第 18 行、CODE-REVIEW 第 15、29 行称 benchmark 样片名/runId 追加 GUID。
- 代码：`Benchmark-Profile.ps1` 第 22 行 `runId = yyyyMMdd-HHmmss-fff`；第 98-100 行输出名 `bench-<profile>-<encoder>-<timestamp>.mp4`，无 GUID。
- 主脚本第 71 行已加 8 位 GUID，说明该修复只做了一半。

### P1-5 Benchmark 拒绝 10-bit SDR 输入

- 文档：README 第 74 行「支持 SDR 8-bit/10-bit 4:2:0，HDR 仍跳过」。
- 代码：`Benchmark-Profile.ps1` 第 85 行，`pix_fmt` 匹配 10/12/14/16 位即直接 throw「疑似 HDR/高位深」。
- 结果：SDR Main10 样片无法基准测速，与 README 描述相反。主脚本支持 10-bit，仅 Benchmark 不支持。

### P1-6 Benchmark 缺少 V3.6 声称的多项校验

- 文档：CHANGELOG 第 37 行「Benchmark now rejects interlaced samples, preserves limited/full range, uses passthrough timestamps, validates output profile/pixel format/range, and runs a post-measurement full decode check」。
- 代码（第 102-108 行参数、153-168 行输出统计）：无 `field_order` 隔行拒绝、无 `-color_range` 传递、无 `-fps_mode passthrough`、无输出 Profile/pix_fmt/range 校验、测量后无完整解码检查。
- 单条声称里 5 个子项全部未实现。

### P2-7 Benchmark 报告字段少于文档描述

- 文档：README 第 74 行「基准报告记录源分辨率类别、位深……」。
- 代码：CSV 行字段（第 170-177 行）无分辨率类别、无位深，仅有 InputFile/Profile/CRF/EncodeFPS/RealTimeFactor/码率/体积等。

### P2-8 Benchmark 的 FPS 仍按平均帧率推算

- 文档：CODE-REVIEW 第 31 行、Resolution-Guide 第 79 行「FPS 优先按 FFmpeg progress 的帧数/编码耗时」。
- 代码：主脚本第 864 行符合；Benchmark 第 158 行仍是 `duration × avg_frame_rate / elapsed`，未使用 progress `frame` 计数。

### P2-9 README 日志结构示例缺 GUID 后缀

- README 第 260-266 行示例只有 `YYYYMMDD-HHMMSS-fff`；实际 runId 追加 `-<8位GUID>`（`Compress-Video.ps1` 第 71 行），CHANGELOG 也说明加了短 GUID。

### P2-10 README 未说明 `-OutputPath` 的默认值

- 代码：省略 `-OutputPath` 时默认输出到 `<输入父目录>\encoded`，输入为磁盘根目录则强制要求显式指定（第 52-58 行）。
- README/Resolution-Guide 只提到磁盘根目录限制，未写默认值，用户会误以为参数必填。

### P2-11 profiles.json 的 code_review 版本滞后

- `profiles.json` `code_review.version = "3.8"`，而包版本与 CODE-REVIEW 标题已是 3.8.1；`kit_version` 保持 3.8 是 purposely 的 sidecar 版本，不在此列。

### P3-12 Test-Environment 的提示未按 CHANGELOG 分开

- CHANGELOG 第 3.8.1 节称「将 BT.2020 SDR、未知 transfer 与 HDR 分开提示」；`Test-Environment.ps1` 第 45-46 行把 HDR 与 ambiguous BT.2020 合并成同一条 WARNING（SDR 候选另有 INFO 分支）。

## 三、修复选项

**A. 以代码为准修文档（零功能风险，约 30 分钟）**
改写 README 第 74、295、298、322 行，CHANGELOG/CODE-REVIEW 中未落地的 5 处声称改为「计划/未实现」，补默认输出目录与 runId 说明，profiles.json 版本号对齐。

**B. 以文档为准补代码（需要实现与回归，约半天）**
1. Search-Logs：增加 `-ResolutionClass` 过滤（CSV 已有 `ResolutionClass` 列）、不再收窄根目录、`-Status` 白名单改为当前状态集；
2. Benchmark：runId/输出名加 GUID、放开 10-bit SDR、补隔行拒绝/色彩范围/passthrough/输出校验/解码复核、CSV 增加分辨率类别与位深、FPS 改用 progress 帧数。

建议先做 B 的 1（Search-Logs 三处是用户天天用的检索入口，且 CSV 已有字段），再视需要补 Benchmark；文档侧同步按 A 校准无法立刻实现的部分。

## 四、处理结果（V3.8.2）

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
