# 代码地图 — ffmpeg-batch-encoder

行号基准：**V3.9.0**，`Compress-Video.ps1` 共 1435 行。改代码后行号会漂移，定位时以函数名和注释标记为准，不要直接跳行。

设计意图与边界见 `docs/PROJECT-PLAN.md`，使用方式见根目录 `README.md`。

## 1. 仓库结构与调用关系

```
Compress-Video.ps1        主脚本：一个文件 = 一条流水线（1435 行，唯一有编码逻辑的地方）
Run-NightBatch.ps1        批次编排：live / movie / mmd 三组任务，串行调用主脚本
Benchmark-Profile.ps1     编码器基准：切片 → 多组参数压 → 比速度/体积，不改归档产物
Search-Logs.ps1           日志查询：读 JSONL 事件与 CSV，按状态/事件名/文件过滤
profiles.json             参数参考（CRF/AQ/psy 的说明性副本，运行时以脚本内 $script:Profiles 为准）
Test-*.ps1                6 个集成/回归测试，见 §7
docs/                     方案、代码地图与审查记录（PROJECT-PLAN / CODE-MAP / REVIEW-HISTORY）
```

调用关系是单向的：

```
Run-NightBatch ──► Compress-Video ──► ffmpeg / ffprobe
                       │
                       ├─► 输出：*.mp4 + *.mp4.ffmpeg-batch.json
                       └─► _logs/：report-*.csv、events-*.jsonl、summary-*.json、ffmpeg-*.log

Benchmark-Profile ──► ffmpeg / ffprobe（独立，不写归档目录）
Search-Logs       ──► 只读 _logs/
Test-*            ──► 调 Compress-Video / Benchmark-Profile 或自建 FFmpeg 桩
```

## 2. `Compress-Video.ps1` 分区表

| 行 | 区块 | 作用 |
|---|---|---|
| 1–31 | `param` | 全部 CLI 参数，含 `-MaxShortEdge`、`-VerifyTimeoutSeconds` |
| 34–61 | 环境与校验 | StrictMode、UTF-8 控制台、ffmpeg/ffprobe 解析、profile 表（live/movie/mmd）、尺寸参数互斥与看门狗阈值校验 |
| 64–118 | 路径与运行态 | `Normalize-FullPath`、`$script:RunId`、CSV 行容器、ETA 状态 |
| 120–155 | 记账 | `Write-Log`（JSONL 事件）、`Save-Report`（CSV，UTF-8 BOM，原子写） |
| 157–187 | 格式化 | `Format-Clock`、`Quote-WindowsArgument`（含空格/引号参数的 Windows 规则） |
| 188–321 | 编码执行 | `Invoke-FfmpegWithProgress`：异步读 `-progress`、看门狗、ETA、Ctrl+C |
| 323–365 | 通用进程 | `Invoke-LoggedNative`：`ProcessStartInfo` 捕获双流、`-TimeoutSeconds`、`TimedOut` 标记 |
| 366–453 | 探测与指纹 | `Get-Probe`、`Get-ObjectField`、SHA256、`Get-EncoderParamSignature`、尺寸/字节格式化、AAC 回退码率 |
| 454–512 | 分辨率几何 | `Get-ResolutionClass`、`Get-DisplayGeometry`（旋转/SAR/显示尺寸） |
| 513–589 | 路径与文件枚举 | `Convert-Fraction`、`Is-UnderPath`、`Get-VideoNameInfo`、`Get-VideoFiles`、相对路径、大小 |
| 590–1275 | **`Invoke-One`** | 单文件全流程，见 §3 |
| 1277–1434 | 批次主流程 | 输出根校验 → `ffmpeg -version` → `batch-start` → 扫描 → `for` 循环 → 汇总 → 退出码 |

## 3. `Invoke-One` 流水线（单文件 12 步）

| 步 | 行 | 做什么 | 失败/跳过出口 |
|---|---|---|---|
| 1 | 595–655 | 算 `dest` / `temp` / `manifestPath`，输出基名（`x.mp4`→`x.hevc.mp4`），源指纹（大小 + mtime ticks） | 源在扫描后消失 → `FAILED` |
| 2 | 656–690 | 取输出目录命名 mutex，读已有清单与结构 | 撞锁 → `SKIPPED_LOCKED` |
| 3 | 690–812 | 既有输出四态判定，可按 `-VerifyExistingDecode` 复核 | `SKIPPED_EXISTS` / `SKIPPED_STALE_EXISTING` / `SKIPPED_INVALID_EXISTING` / `SKIPPED_UNTRACKED_EXISTING` |
| 4 | 813–834 | `Get-Probe`，取主视频流与格式时长 | 探测失败 → `FAILED` |
| 5 | 835–890 | 流分类：音频、文本字幕、位图字幕、附件、data；逐类记录丢弃原因 | 仅记录，不中断 |
| 6 | 891–910 | HDR / DV / BT.2020 门禁 | `SKIPPED_HDR` / `SKIPPED_AMBIGUOUS_BT2020` |
| 7 | 911–934 | 位深与像素格式 → Main/Main10/AMF 门禁 | `SKIPPED_UNSUPPORTED_FORMAT` / `SKIPPED_AMF_10BIT` |
| 8 | 935–950 | `field_order` 检查 | `SKIPPED_INTERLACED`，unknown 仅告警 |
| 9 | 952–1000 | **分辨率决策**：`-MaxShortEdge` → `-MaxHeight` → 奇偶/SAR 归一；随后 `-SkipExistingHEVC` 判定；算输出分辨率类别 | `SKIPPED_EXISTING_HEVC` |
| 10 | 1001–1092 | 组装 `ffargs`（`-map` 视频/音频/字幕、metadata/chapters、色彩标签、x265/AMF 参数、faststart、progress）并编码到 `temp` | 非零退出 → `FAILED`（详见 ffmpeg-*.log） |
| 11 | 1093–1186 | 三级校验：结构比对（分辨率/编码/Profile/位深/色彩/range/时长/音轨数/字幕数）→ 全解码（受 `-VerifyTimeoutSeconds` 约束） | `FAILED`，temp 删除或按 `-KeepFailedTemp` 保留 |
| 12 | 1179–1275 | 源未变校验 → 原子发布（`Replace`/`Move`）→ 写清单 → 追加 CSV 行 → 释放 mutex | 发布失败 → `FAILED` |

关键不变量：**`temp` 是唯一写入目标**，发布前任何异常都不会产生最终文件名；**源文件只读**，全程没有 `Remove-Item` 指向源。

## 4. 数据结构

### 4.1 清单 `*.mp4.ffmpeg-batch.json`（行 1214–1243）

`kitVersion`（固定 `3.8`）、`source`、`sourceBytes`、`sourceLastWriteUtcTicks`、`profile`、`encoder`、`crf`、`preset`、`maxHeight`、`maxShortEdge`、`outputDurationSeconds`、`outputCodec`、`outputProfile`、`outputPixelFormat`、`outputAudioCount`、`outputSubtitleCount`、`x265Pools`、`x265FrameThreads`、`encoderParamHash`、`audioPolicyVersion`、`sourceWidth/Height`、`outputWidth/Height`、`bitDepth`、`outputBytes`、`ffmpegVersion`、`completedAt`。

续跑判定读的就是这份文件；新增字段必须给缺省值，否则旧输出会被判 `SKIPPED_STALE_EXISTING`。

### 4.2 CSV 列（行 1296–1312）

`CompletedAt`、`Source`、`Output`、`Profile`、`Encoder`、`CRF`、`Preset`、`SourceCodec`、`SourcePixelFormat`、`BitDepth`、`ChromaSubsampling`、`Width/Height`、`DisplayWidth/Height`、`OutputWidth/Height`、`ResolutionClass`、`OutputResolutionClass`、`MaxHeight`、`MaxShortEdge`、`ScaleFilter`、`FPS`、`DurationSeconds`、`AudioTracks`、`TextSubtitleTracks`、`SourceReportedBitrateMbps`、`SourceBitrateBasis`、`SourceBytes`、`OutputBytes`、`SourceMB`、`OutputMB`、`OutputVideoBitrateMbps`、`OutputTotalBitrateMbps`、`ReductionPercent`、`CompressionRatio`、`LargerThanSource`、`FramesEncoded`、`EncodeFPS`、`RealTimeFactor`、`EncodeSeconds`、`TotalElapsedSeconds`、`ProjectedMinutesPerSourceHour`、`Status`、`SkipReason`、`Error`、`FFmpegLog`。

`Output` 只在 `SUCCESS` / `SKIPPED_EXISTS` 时填值，其余为空。

### 4.3 summary JSON（行 1385–1425）

批次级：`runId`、起止时间、`elapsedSeconds`、输入输出根、编码参数（含 `maxShortEdge`、`verifyTimeoutSeconds`）、`filesFound/success/failed/skipped`、字节汇总、`verifiedFileCount`（真正验证过的输出数）、`resolutionBreakdown`、`report/log/events` 三个产物路径。

### 4.4 事件流（JSONL，行 120–139）

每行 `{ timestamp, runId, level, event, message, profile, encoder, crf, preset, …data }`（`data` 的键直接平铺到对象顶层）。排查时先按 `event` 过滤：`batch-start` → `batch-scan` → `source-probe` → `file-start` → `file-skip*` / `validation-start` → `decode-verify-*` → `file-success` / `file-failed` → `file-finish` → `batch-finish`。

## 5. 状态与跳过原因

| Status | SkipReason | 触发点 | 含义 |
|---|---|---|---|
| `SUCCESS` | — | 1249 | 已发布并通过三级校验 |
| `SKIPPED_EXISTS` | `SOURCE_AND_ENCODING_MANIFEST_MATCH`（加 `-VerifyExistingDecode` 时为 `SOURCE_MANIFEST_AND_FULL_DECODE_MATCH`） | 790–791 | 源指纹 + 参数 + 结构全一致，零成本复用 |
| `SKIPPED_STALE_EXISTING` | `SOURCE_OR_ENCODING_SETTINGS_CHANGED` | 799–800 | 参数或源变了，需 `-Overwrite` |
| `SKIPPED_STALE_EXISTING` | `OUTPUT_MANIFEST_VERSION_REQUIRES_REVALIDATION` | 746–747 | 清单版本需重新验证 |
| `SKIPPED_INVALID_EXISTING` | `OUTPUT_STRUCTURE_DOES_NOT_MATCH_PROVENANCE_SIDECAR` | 750–751 | 文件与清单对不上 |
| `SKIPPED_INVALID_EXISTING` | `EXISTING_OUTPUT_FULL_DECODE_FAILED` | 794–795 | 复核解码失败 |
| `SKIPPED_INVALID_EXISTING` | `EXISTING_OUTPUT_DECODE_VERIFY_TIMEOUT` | 794–795 | V3.9：复核解码超时 |
| `SKIPPED_INVALID_EXISTING` | `EXISTING_OUTPUT_IS_NOT_VALID_HEVC` | 680 | 目标文件不是合法 HEVC |
| `SKIPPED_INVALID_EXISTING` | `EXISTING_OUTPUT_UNREADABLE_OR_MANIFEST_INVALID: …` | 805 | 读不了或清单坏 |
| `SKIPPED_UNTRACKED_EXISTING` | `EXISTING_OUTPUT_HAS_NO_PROVENANCE_SIDECAR` | 684 | 有文件无清单，不认领 |
| `SKIPPED_LOCKED` | `OUTPUT_IS_BEING_PROCESSED_BY_ANOTHER_INSTANCE` | 666 | 另一个实例在写同目录 |
| `SKIPPED_HDR` | `HDR_OR_DOLBY_VISION: …` | 898 | HDR/DV 隔离 |
| `SKIPPED_AMBIGUOUS_BT2020` | `BT2020_PRIMARIES_WITH_UNKNOWN_OR_UNSUPPORTED_TRANSFER` | 904 | BT.2020 标签不全 |
| `SKIPPED_AMF_10BIT` | `AMF_10BIT_PATH_NOT_ENABLED_IN_THIS_KIT` | 921 | AMF 不支持 10-bit 路径 |
| `SKIPPED_UNSUPPORTED_FORMAT` | `UNSUPPORTED_PIXEL_FORMAT_OR_CHROMA` | 929 | 4:2:2 / 4:4:4 / 12-bit |
| `SKIPPED_INTERLACED` | `INTERLACED_SOURCE: field_order=…` | 936 | 隔行源 |
| `SKIPPED_EXISTING_HEVC` | `SOURCE_ALREADY_HEVC_NO_SCALE` | 983 | V3.9：已是 HEVC 且无需缩放 |
| `FAILED` | — | 1252 | 任何异常；`Error` 列给原因 |

退出码：`0` 全成功，`1` 有失败或需处理项，`2` 输入/输出根等前置校验失败（`-ExitWithCode` 才真正 `exit`）。

## 6. 参数落点

| 参数 | 校验 | 生效点 | 进清单 | 进 CSV/summary |
|---|---|---|---|---|
| `-Profile` / `-Encoder` / `-CRF` / `-Preset` | 内置表 / ValidateSet | 1001–1092 参数装配 | 是 | 是 |
| `-MaxHeight` | 52 | 968–972 | 是（`maxHeight`） | 是 |
| `-MaxShortEdge` | 53–56（与 MaxHeight 互斥） | 955–967 | 是（`maxShortEdge`） | 是 |
| `-SkipExistingHEVC` | — | 981–988 | 否 | 否 |
| `-X265Pools` / `-X265FrameThreads` | ValidateRange | `-x265-params`，并入 `encoderParamHash` | 是 | 是 |
| `-StallTimeoutSeconds` | 59–61 | 229–236（`Invoke-FfmpegWithProgress` 内的看门狗判定） | 否 | summary |
| `-VerifyTimeoutSeconds` | ValidateRange | 758（既有复核）、1167（新输出） | 否 | summary + 事件 |
| `-VerifyExistingDecode` | switch | 754–770 | 否 | summary 字段 `verifyExistingDecode` |
| `-Overwrite` / `-KeepFailedTemp` | switch | 700–790 / 1255 | 否 | 否 |
| `-Recursive` / `-NoProgress` / `-NoDecodeVerify` | switch | 扫描 / 进度 / 1164 | 否 | 是 |

## 7. 测试地图

| 测试 | 覆盖 | 触发条件 |
|---|---|---|
| `Test-Environment.ps1` | ffmpeg/ffprobe 可用、libx265、hevc_amf（可选）、`-progress pipe:1` | 装完先跑 |
| `Test-Regression.ps1`（9 步） | 生成 720p/1080p/1440p/4K/竖屏 4K/4K HEVC/非方形 SAR/10-bit SDR/BT.2020/未知 transfer/HDR 样片；覆盖缩放、色彩识别、Main10、断点续跑、跳过分类、CSV BOM、参数哈希、竖屏短边、HEVC 缩放顺序、参数互斥 | 每次改代码 |
| `Test-Audio-Subtitles-Rotation.ps1` | 多音轨直通 / ALAC / AAC 回退、字幕转换、旋转 90° 尺寸 | 改音频/字幕/几何 |
| `Test-Filename-Punctuation.ps1` | 中文、空格、`[]`、全角标点路径与输出结构（11 个文件） | 改路径处理 |
| `Test-Stall-Watchdog.ps1` | 构建永久挂起的 ffmpeg 桩，验证阈值校验、约 3 秒杀进程、`FAILED`/事件、进程清理 | 改 `Invoke-FfmpegWithProgress` |
| `Test-Verify-Timeout.ps1`（V3.9） | 构建"只把 `-f null` 挂起、其余转发真实 FFmpeg"的桩，验证约 5 秒超时、`FAILED`、`decode-verify-timeout`、输出未发布、无残留 | 改 `Invoke-LoggedNative` / 校验段 |
| `Test-Benchmark-Profile.ps1` | 基准脚本的旋转/SAR 几何、限高、样片长度、帧数统计、4:2:2 安全拒绝 | 改 `Benchmark-Profile.ps1` |

两条测试自己会造 FFmpeg 桩（`Test-Stall-Watchdog`、`Test-Verify-Timeout`），需要 dotnet SDK；只有运行时会自动跳过并告警。

## 8. 改代码的触点清单

V3.9 加 `-MaxShortEdge` 实际改了 8 处，可作为模板：

1. `param` 块加参数（含 `ValidateRange`）。
2. 参数校验区加取值白名单 + 与 `-MaxHeight` 互斥。
3. 分辨率决策区加分枝（注意别破坏"不放大"和奇偶/SAR 归一）。
4. manifest 写入加字段；`manifestMatches` 读取时给缺省值。
5. CSV 行加列；summary 加键；`batch-start` 事件加 data。
6. `Run-NightBatch.ps1` 加参数、校验、banner、透传。
7. `README.md` / `Resolution-Guide.md` 补用户可见描述；`CHANGELOG.md` 记行为变化（尤其是会改变既有产物的）。
8. `Test-Regression.ps1` 加断言（几何 + 互斥 + 兼容性各一条）。

漏掉第 4 步会让所有旧输出被判失效；漏掉第 5 步会让事后核对缺依据；漏掉第 6 步夜里批处理拿不到新参数。

## 9. 阅读顺序建议

第一次读这份代码，按这个顺序最省力：

1. `Invoke-FfmpegWithProgress`（188）—— 先搞清一次编码怎么跑、进度和看门狗怎么工作。
2. `Invoke-One` 的 4→10 步（813–1092）—— 一条视频怎么被判定、被缩放、被压。
3. 11→12 步（1093–1275）—— 为什么不会产出坏文件。
4. 主流程（1277–1434）—— 批次怎么记账。
5. `Get-DisplayGeometry`（466）—— 只有遇到旋转/非方形像素时再回来读。
