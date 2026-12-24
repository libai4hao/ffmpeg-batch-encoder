# 输出目录、产物清单与复盘报告规范

> 版本：V3.23.0 规划
> 状态：已实现（V3.29.129）：§2.3 图片 `-OutputMode external|source`（源目录输出、`<base>.optimized.<ext>`、冲突预检与扫描排除，`Test-Image-Source-Output.ps1` 27 项回归）、§3 报告目录（Central / SourceRoot / Custom 三模式 + `report-location.json` 持久化 `reportLocation`/`reportDirectory`）、§4 报告文件、CSV 45 列、统一事件信封、Run Summary 与 Review Bundle（含路径脱敏、媒体永不打包）已交付并在 `fbe-queue report` / `bundle` / TUI `Ctrl+B` 可用。2026-12-23 按 V3.29.128 复核（评审批次 1：脱敏覆盖正斜杠与 `file:///` 内嵌路径、机器名、用户名路径段；重生成清理 `logs/` 与 `manifests/`；`jobs.csv` 带 UTF-8 BOM；跳过项不计入体积与收益并单列 `skipped`；质量列按实际速率控制取值；视频清单验证级别按扁平布尔字段解析）。
> 基线校准：2026-12-04 按仓库 V3.22.1 复核更新；第一阶段（引擎层）实现计划见 docs/superpowers/plans/2026-12-04-v3.23.0-phase1-engine-layer.md。
> 关联：`PRD-V3.23.0-MEDIA-QUEUE.md`、`V3.23.0-MEDIA-QUEUE-DESKTOP-PLAN.md`

## 1. 设计原则

输出系统分成三层，不能把它们混为一个“输出目录”设置：

1. **媒体输出（Media Output）**：压制后的视频、图片、音频文件。
2. **逐文件清单（Sidecar Manifest）**：紧邻媒体输出，用于续跑、来源校验、参数追溯。
3. **批次复盘材料（Run Reports）**：CSV、JSONL、summary、日志、环境和 profile 快照。

用户可以选择把媒体文件写到原视频/图片目录，同时把报告统一放在中央报告目录；也可以选择把报告副本归档到源目录根下。选择源目录输出不自动意味着要把所有日志写入每个媒体子目录。

## 2. 媒体输出位置

### 2.1 可选模式

| 模式 | 行为 | 适用场景 |
|---|---|---|
| `source` / `SourceDirectory` | 每个产物放在各自源文件的父目录，文件名增加媒体专属后缀 | 原文件与处理结果并排比对 |
| `external` / `MirrorDirectory` | 输出到指定根目录，保留输入根标签和相对路径 | 集中归档、保护源盘只读 |
| `custom` / `CustomPerJob` | 某条任务覆盖全局目标路径 | 特例任务 |

CLI 的旧行为应保持兼容：视频 `external` 仍是默认；图片目前 `OutputPath` 行为不变，新增 source 模式必须显式启用；桌面端默认沿用外部镜像输出，用户可以分别调整 Video/Image/Audio。

### 2.2 源目录输出命名

| 类型 | 命名 | 示例 |
|---|---|---|
| 视频 | `<base>.hevc.mp4` | `Movie.hevc.mp4` |
| 图片 | `<base>.optimized.<target-ext>` | `photo.optimized.jpg` / `photo.optimized.webp` |
| 无损音频 | `<base>.archive.flac` | `recording.archive.flac` |
| AAC | `<base>.portable.m4a` | `track.portable.m4a` |
| Opus | `<base>.compact.opus` | `track.compact.opus` |

命名后缀是扫描排除规则的一部分，不能只靠 manifest 判断。原因是 manifest 可能在用户手动清理时被删除；即使 sidecar 不见了，也不应把输出再次当成源文件。

### 2.3 图片源目录输出的特殊要求

**实现现状（V3.29.133 核对）**：该能力已落地——`Compress-Image.ps1` 支持 `-OutputMode external|source`（默认 external 保持兼容），`Get-ImageOutputTarget` 作为唯一输出路径 resolver，source 模式按每个源文件父目录生成 `<base>.optimized.<ext>`，扫描排除 `.optimized.*` / `*.image-batch.json` / partial 与报告目录，跨输入根冲突预检、按 JobId 清理 partial 与清单字段 `outputMode/source/output/runId/jobId` 均由 `Test-Image-Source-Output.ps1`（27 项）覆盖。以下保留原设计要求供对照：

- 新增 `-OutputMode external|source`，默认 external 保持兼容。
- 将 `Get-ImageOutputTarget` 改为唯一输出路径 resolver：在 source 模式按每个文件的父目录生成 `<base>.optimized.<ext>`，在 external 模式继续镜像相对目录。
- 所有目标在任何编码前统一预检；跨多个输入根也必须检查目标路径冲突。
- source 模式扫描时排除 `.optimized.*`、`*.image-batch.json`、`*.partial.*` 和报告目录。
- 每个目标仍有独立 `<output>.image-batch.json`；清单中必须记录 `outputMode`、`source`、`output`、`runId`、`jobId`。
- 验证失败、收益不达标或取消时仅清理属于当前 JobId 的 partial，原图不动。
- 显式格式转换（例如 PNG→JPEG/WebP）保留当前图片策略：格式转换收益可以为负，但报表必须明确 `LargerThanSource=true`；同格式重压缩继续执行 `MinGainPercent` 门槛。

## 3. 报告保存位置

### 3.1 `ReportLocation`

| 模式 | 路径 | 说明 |
|---|---|---|
| `central` | `%LOCALAPPDATA%\FFmpegBatchEncoder\Reports\<RunId>` | 桌面端默认；集中管理、避免污染源目录 |
| `source-root` | 每个输入根下 `_ffmpeg-reports\<RunId>` | 用户明确要求与素材一起备份时使用 |
| `custom` | 用户指定路径下 `<RunId>` | 项目归档盘、NAS 或专用报告目录 |

多根目录任务始终保留一个中央 RunId Summary；SourceRoot 模式可以按源根输出分组报告副本，并在中央 Summary 中列出每个子报告的位置。

> **实现现状（V3.29.129）**：`central`（默认，`RunReportPaths.ResolveRoot` 取状态目录同级 `Reports`）、`source-root` 与 `custom` 均已交付。CLI：`--report-location central|source-root|custom` 与 `--report-dir <目录>`（仅 `report`/`bundle`）；持久化配置 `<stateDir>\report-location.json`（`reportLocation` / `reportDirectory`，独立文件，不动 `queue-v1.json`），显式 CLI 参数优先并写回配置，Worker 自动报告与 TUI `Ctrl+B` 按持久化值解析。`source-root` 先照常写中央报告（`run-summary.json` 的 `reportLocations` 列出全部位置），再把完整报告副本拷到源根 `_ffmpeg-reports\<RunId>`（源根取批次 `MirrorRoot`，空则取输入公共祖先目录）；写副本失败只进 `warnings` 不阻断。`custom` 无目录或目录非法时告警并回退 Central。

CLI 现有日志路径保持兼容。桌面端通过 Queue Core 选择中央报告目录，不应该为了同目录媒体输出而自动在每个源文件目录创建 `_logs`。

## 4. 报告文件规范

每个 RunId 至少生成：

```text
<ReportRoot>/<RunId>/
  run-summary.json
  run-summary.md
  jobs.csv
  events.jsonl
  environment.json
  settings-snapshot.json
  engine-versions.json
  logs/
  manifests/
```

可选：

```text
review-bundle-<RunId>.zip
```

Review Bundle 包含报告和必要 sidecar 的副本，不包含原始媒体、编码后媒体或音频数据。提供绝对路径脱敏选项。

### 4.1 CSV 建议字段

```text
RunId,QueueId,JobId,Attempt,MediaKind,SourcePath,OutputPath,
SourceBytes,OutputBytes,SavedBytes,ReductionPercent,CompressionRatio,
SourceFormat,OutputFormat,Width,Height,DurationSeconds,FrameRate,
Profile,RequestedEncoder,ActualEncoder,RateControl,QualityTarget,QpI,QpP,
Preset,TargetFormat,OutputMode,ReportLocation,
EstimatedSeconds,ActualSeconds,EstimateErrorPercent,EstimatedOutputBytes,
ActualFps,RealtimeFactor,ValidationLevel,Status,SkipReason,ErrorCode,
StartedUtc,CompletedUtc,EngineVersion,ConfigurationSignature,ManifestPath,LogPath
```

不同媒介不适用的列留空；不把图片的 PSNR/SSIM 填进视频字段或把音频 bitrate 与视频 bitrate 直接汇总。可另有按媒体类型拆分的质量表。

> **实现现状（V3.29.128）**：`jobs.csv` 为上述 45 列、UTF-8 带 BOM。`QpI/QpP` 仅在实际 `rateControl == CQP`（AMF CQP）时填写，`QualityTarget` 在 CQP 下取 `amfQpI`、其余取 `effectiveCrf/quality`；跳过行（`SKIPPED_*` / `IsSkipped` / `State=Skipped`）的 `SavedBytes` / `ReductionPercent` / `CompressionRatio` 留空；`ValidationLevel` 对视频清单按顶层 `structureVerified` / `fullDecodeVerified` / `decodeVerifySkipped` 解析。仍未实现：`EstimatedSeconds` / `EstimateErrorPercent` / `EstimatedOutputBytes` 恒为空、`FrameRate` 视频源与音频 `EngineVersion` 目前恒为空（P3 批次待办）。

### 4.2 JSONL 事件

每条事件都包含 `timestampUtc`、`runId`、`queueId`、`jobId`、`mediaKind`、`event` 和结构化 `data`。至少记录：

- `job-enqueued` / `job-deduplicated` / `job-reordered`
- `probe-start` / `probe-complete`
- `estimate-start` / `estimate-complete` / `eta-updated`
- `job-start` / `progress` / `job-paused` / `job-cancel-requested`
- `verify-start` / `verify-complete`
- `gain-check` / `output-conflict` / `publish-start` / `publish-complete`
- `job-complete` / `job-skipped` / `job-failed` / `job-interrupted`
- `queue-snapshot-saved` / `queue-restored`

> **实现现状（V3.29.128）**：当前 `events.jsonl` 由报告侧合成 `job-*` 生命周期事件（`job-enqueued` / `job-start` / `job-complete` / `job-skipped` / `job-failed` / `job-interrupted` 等），并归一化读取 `queue-events.jsonl` 的队列级事件（如 `add`、`segment-finish`）；引擎过程中的中间阶段事件只保存在 `logs/` 的诊断副本里，不进入 `events.jsonl`。未完成批次（仍有 Pending/Running 活动段，`HasActiveSegments()` 为真）生成报告时不设队列事件窗口上界，不会吞事件；全部段到终态后才按最后 `FinishedUtc + 5s` 收口。仍未实现：事件全局乱序整理与读取轮转文件 `queue-events.1.jsonl`（P3 批次待办）。

### 4.3 Run Summary

Summary 必须包含：

- RunId、运行时间、机器/OS/工具版本、Profile 配置快照签名。
- Video/Image/Audio 分项统计和全队列统计。
- 成功、失败、跳过、冲突、取消、Interrupted 数量。
- 源体积、产物体积、节省体积、收益率和压缩比（各媒体单独口径）。
- ETA 预估与实际耗时偏差、平均/中位 FPS、实时倍速（仅视频）。
- 完整性验证级别和质量指标的覆盖情况。
- 最差收益、最大收益、文件变大项、低收益跳过项及错误 Top N。

> **实现现状（V3.29.128）**：已实现计数、按媒体类型与全量体积/节省/压缩比、最差/最大收益、变大项、低收益跳过项、错误 Top N、视频平均/中位 FPS 与实时倍速、验证级别分布、GPU 采样摘要与资源节流/主动降质分开计数；V3.29.128 起跳过项不计入 `bytes`、收益极值与变大项（只在 `counts.skipped` / `bytesByKind.*.skipped` / `lowGainSkipped` 单列）。与规范仍有差距：ETA 预估与实际偏差未实现；质量指标覆盖仅到验证级别与编码器参数；`conflict` 计数目前恒为 0；`errors` 会收进取消批次（以消息兜底 `ErrorCode`）；正文之外缺少独立的「运行时间/工具版本」顶层区块（分散在 `environment.json` / `engine-versions.json` / `settings-snapshot.json`）。

## 5. Sidecar 与 Queue 数据边界

| 数据 | 放置位置 | 用途 |
|---|---|---|
| Video manifest | 视频输出旁 | 来源、参数签名、编码器、验证、续跑 |
| Image manifest | 图片输出旁 | 来源、imagePolicyVersion、目标格式、像素/元数据验证 |
| Audio manifest | 音频输出旁 | 来源、音频参数、codec、采样率、声道、验证 |
| Queue snapshot/events | `%LOCALAPPDATA%\FFmpegBatchEncoder\Queue` | 队列恢复和审计，不随媒体迁移 |
| Run reports | ReportLocation | 批次复盘、分析和参数迭代 |

队列记录与媒体 manifest 通过 `RunId`、`QueueId`、`JobId` 关联。Queue 清理不删除 sidecar；媒体移动后，manifest 仍应保留原始来源路径和可选的最后位置，不能伪造来源。

## 6. 碰撞、安全和恢复规则

1. 计算目标时使用规范化完整路径，Windows 路径比较不区分大小写。
2. 目标不能覆盖任何源路径、队列中其他任务的源路径或其他任务的目标路径。
3. 目标已有文件且无可验证 sidecar，判 `SKIPPED_UNTRACKED_EXISTING` / `OutputConflict`，不自动覆盖。
4. 同目录输出必须保证源与输出 basename 不同；`Overwrite` 不得绕过源保护。
5. partial 名包含 RunId/JobId/attempt，防止重试互相覆盖。
6. 递归扫描排除输出命名后缀、sidecar、partial/sample、`_logs`、`_ffmpeg-reports` 和队列数据库。
7. 发布顺序：partial → 结构/完整解码验证 → 媒体收益政策 → 再查源指纹 → 原子发布 → sidecar manifest → Job Completed。
8. 复盘报告采用原子写入或逐行 append；CSV 写入失败要切换 fallback 文件并记录事件，不影响媒体输出验证状态。

## 7. 面向后续迭代的数据分析

建议至少支持以下过滤/分组：

- 时间范围、RunId、MediaKind、源目录标签、Profile、Encoder、RateControl、输出模式。
- 收益区间：负收益、0–5%、5–10%、10–30%、30% 以上。
- 状态：Completed、SkippedLowGain、SkippedUnsupported、OutputConflict、Failed、Interrupted。
- 性能：FPS、实时倍速、估时偏差、每 GB 输入耗时。
- 视频：分辨率、源 codec、位深、帧率、AMF/x265 档位。
- 图片：源/目标格式、尺寸、alpha、质量参数、缩放比例。
- 音频：源/目标 codec、采样率、声道和 bitrate。

迭代原则：先从报告定位“哪个媒体类别/参数组合的收益最差”，再用 benchmark 小样本做参数矩阵；不要直接根据某一次单文件结果修改全局默认值。每次影响输出字节或像素的参数变更都更新对应策略签名，并通过旧 manifest 续跑兼容测试。

## 8. 验收用例

- 视频与图片分别选 source 模式，输出与源文件在同一目录，原文件 hash 不变。
- 图片递归输入目录包含已生成 `.optimized.*` 文件，第二次扫描不把它们当作源任务。
- Video/Image/Audio 三类同名源文件映射到同一目标时，跨类型碰撞预检阻止运行。
- 源目录模式 + Central 报告：媒体旁边有产物和 sidecar，报告只写 Central。
- [已实现 · V3.29.129] SourceRoot 报告：源根 `_ffmpeg-reports/<RunId>` 副本 + 中央报告 `reportLocations` 列出全部位置；递归扫描排除 `_ffmpeg-reports`。
- Review Bundle 解压后能查看 summary、CSV、JSONL、参数快照、引擎版本和 manifest 副本。
- Review Bundle 路径脱敏后不包含用户绝对路径（含正斜杠）、`file:///` 内嵌路径、本机机器名与用户名路径段；媒体内容不被打包。
- 低收益跳过和输出变大结果如实反映在 report，不能计为 Completed/压缩成功。
- 切换报告路径不改变媒体策略签名，不导致已有视频/图片重新编码。
