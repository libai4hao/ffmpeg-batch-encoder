# Changelog

## V3.8.2 — 代码与文档一致性校正

- Search-Logs 新增 `-ResolutionClass`（SD/HD/FHD/QHD/UHD 五档）过滤：Report 读 CSV 的 `ResolutionClass` 列，Event 读 JSONL 的 `resolutionClass`。
- Search-Logs 不再把根目录收窄到 `<root>\_logs`，保留调用方根目录并递归所有下级 `_logs`；修复根级 `_logs` 与 `Live/Movies/MMD\_logs` 共存时漏检。
- Search-Logs `-Status` 白名单更新为当前全部状态（含 `SKIPPED_HDR`、`SKIPPED_AMBIGUOUS_BT2020`、`SKIPPED_UNSUPPORTED_FORMAT`、`SKIPPED_AMF_10BIT`、`SKIPPED_STALE_EXISTING`、`SKIPPED_UNTRACKED_EXISTING`、`SKIPPED_LOCKED`），旧 `SKIPPED_HDR_OR_10BIT` 仍兼容。
- `-FailuresOnly` 与主脚本“失败/需处理”口径统一，覆盖 stale/untracked/invalid 既有输出。
- 文档回写：Benchmark 仅支持 SDR 8-bit 4:2:0；其报告字段、FPS 算法与 GUID 命名按现状描述；README 补 runId GUID 示例与默认输出目录说明。
- 不改变编码参数、输出流结构和 sidecar `kitVersion`（仍为 3.8），无需重压已验证输出。

## V3.8.1 — Windows 回归日志热修复

- 修复全跳过/空成功集时 `Measure-Object -Sum` 在 StrictMode 下缺失 `Sum` 属性导致的批次末尾崩溃；所有汇总统一使用空集合安全累加函数。
- 第二次运行已验证输出时，将输出路径/字节数/体积和压缩统计写入 CSV；汇总新增 `verifiedFileCount`、`verifiedSourceBytes`、`verifiedOutputBytes`、`verifiedReductionPercent`，与本次新编码统计分开。
- 新增回归断言：重复运行应得到 0 个新编码成功、8 个已验证的现有输出、非零 `verifiedOutputBytes` 和 0 `outputTotalBytes`，且必须成功生成 summary JSON。
- 扫描与批次日志的字节单位改为自适应，避免小样片显示 `0 GB`。
- 修正 anamorphic SAR 源的 `DisplayWidth` 报告：先应用 SAR 计算显示几何，再分类；1440×1080 SAR 4:3 显示为 1920×1080。
- Test-Environment 不再把 BT.2020 primaries 单独等同 HDR；将 BT.2020 SDR、未知 transfer 与 HDR 分开提示。
- 不改变编码输出参数和 V3.8 sidecar 格式；不强制重编码已验证的 V3.8 输出。


## V3.8

- 旧版/损坏来源清单的可选字段统一通过安全字段读取函数访问，避免 PowerShell StrictMode 因属性缺失遮蔽原始状态判断。
- 断点清单版本升级为 3.8；V3.7 及更旧清单需显式 `-Overwrite` 重压后建立新清单。
- Benchmark 的每个样片输出名追加 GUID，避免并发/快速重复测试时同毫秒文件名冲突。（V3.8.2 校正：实际未落地，当前仍为时间戳命名。）
- 保留 V3.7 的多分辨率、SAR、Main/Main10、色彩安全、进度/日志与检索修复。

## V3.7 — Anamorphic scaling and additional code-review fixes

- Fixed a real aspect-ratio bug when downscaling non-square-pixel/anamorphic sources with `-MaxHeight`: both main encoding and benchmark now use exact even output dimensions computed from display aspect ratio before setting SAR=1.
- Added regression coverage for 1440×1080 SAR 4:3 capped at 720p; expected output is 1280×720, SAR 1:1, DAR 16:9.
- AMF 8-bit HEVC output validation now accepts `nv12`, `yuv420p`, or `yuvj420p` as reported by different FFmpeg/AMF builds, while still validating HEVC Main profile, 8-bit 4:2:0, and color range.
- Benchmark FFprobe optional color fields use safe access; an absent output video stream now produces a targeted error.
- Empty input batches correctly return exit code 2 when `-ExitWithCode` is requested; source size/timestamp snapshots happen before mirrored output-folder creation so path permission failures still retain useful source statistics.
- Search-Logs preserves the caller's search root and recursively indexes all nested `_logs` folders; run IDs include a short GUID suffix to avoid same-millisecond collisions.（V3.8.2 实现根目录保留；GUID 仅主脚本 runId 具备，Benchmark 未加。）
- Resume sidecar version updated to 3.7; V3.6 outputs are treated as stale and require explicit `-Overwrite` to rebuild under the corrected scaling behavior.

## V3.6 — Multi-resolution code-review hardening

- Added root-aware path normalization, including drive-root protection and parent/child output safety checks.
- Moved source file existence/length/timestamp snapshot inside the per-file try/catch so a disappearing source is recorded as a file failure rather than terminating the whole batch.
- Added `-fps_mode passthrough` to preserve VFR/source timestamps instead of relying on FFmpeg output sync defaults.
- Strengthened output verification with expected HEVC Main/Main10 profile and known color primaries/transfer/matrix checks; added robust output-duration fallback.
- Benchmark now rejects interlaced samples, preserves limited/full range, uses passthrough timestamps, validates output profile/pixel format/range, and runs a post-measurement full decode check.（V3.8.2 校正：以上 Benchmark 侧能力实际未实现，仅主压制脚本具备。）
- Regression test now verifies both capped 1080p downscaling and default native 1440p/4K preservation.
- Resume sidecars are versioned 3.6; prior 3.5 outputs are treated as stale and require explicit `-Overwrite` to rebuild with the new timestamp policy and validation.

# 更新记录

## V3.5 — Code review hardening

- 分辨率分类同时检查显示长边/短边，修正 1440×1080、旋转视频和 anamorphic 源的档位误判。
- `yuvj420p` 在缺少 color_range 时按 full range 处理，避免 JPEG-range 视频被错误标记为 limited range。
- 对 BT.2020 primaries 但 transfer 缺失/未知的源增加 `SKIPPED_AMBIGUOUS_BT2020` 保护状态。
- 断点跳过增加输出结构清单检查：HEVC、尺寸、像素格式、时长、文件字节数。
- 覆盖发布前移除旧 sidecar，避免中断后旧清单错误对应新输出。
- 增加 `-ExitWithCode`，使单个批处理脚本可向计划任务/外层进程返回真实退出码。
- 进度状态增加按已完成文件均值估算的批次 ETA（早期样本不足时显示未知）。
- 回归测试增加 1440p、anamorphic SAR 和第二次运行清单恢复验证；不再默认删除用户显式指定的测试目录。


## V3.4 — Code Review 与多分辨率安全修订

- 修复 StrictMode 下旋转/色彩元数据或早期失败路径可能引用未初始化变量的问题，确保 `finally` 报告不覆盖原始异常。
- 修复 `$MaxHeight:` 插值边界问题，明确限制值与错误文本一致。
- HDR 判定不再把 BT.2020 primaries 单独视为 HDR；按 PQ/HLG transfer、Dolby Vision 标记及 HDR mastering/content-light side data 检测。BT.2020 SDR 显式色彩标签通过白名单写入 x265 VUI。
- 输出端增加 Main/Main10 像素格式验证；回归样片增加 BT.2020 SDR 与 HDR PQ 两种标签用例。
- 增加旁置来源清单，验证源路径/大小/修改时间、编码参数、FFmpeg 版本与输出大小后才自动跳过；旧版无清单输出标为 untracked。
- 增加 Windows 命名 Mutex，避免两个 PowerShell 进程同时写同一个目标/临时文件。
- 无效、过期、未跟踪输出计入需处理失败并返回非零退出码；搜索脚本同步识别状态。
- 拒绝将输出根目录设为输入目录的父目录；修正 4K、720p/1080p 混合处理的回归覆盖。
- Benchmark 的 HDR 识别、SAR、旋转和 x265 VUI 参数与正式压制保持一致。
- 增加 `Test-Regression.ps1`，覆盖分辨率保留/限高、Main10、BT.2020 SDR、HDR 保护、完整解码和来源清单幂等运行。

## V3.2 — 多分辨率与 10-bit SDR 适配

- 自动按画面长边识别 SD、720p、1080p、1440p、4K/更高分辨率，兼容 1920x800 电影裁切画面及竖屏视频；默认严格保留源宽高，不放大、不自动降到 1080p。
- 新增 `-MaxHeight`，可选最高输出高度 720/1080/1440/2160，只下采样、不上采样，Lanczos 缩放并按显示宽高比计算输出尺寸。
- 保留源帧率/时间戳，不主动执行 60fps 到 30fps 等帧率转换。
- 支持 SDR 8-bit 4:2:0 输出 HEVC Main；支持 SDR 10-bit 4:2:0 输出 HEVC Main10，不再把所有 10-bit 素材一律跳过。
- HDR10/PQ、HLG、BT.2020、Dolby Vision、非 4:2:0/12-bit+ 和隔行视频仍保护性跳过。
- 报告和 JSON 汇总增加分辨率档、位深、输出尺寸、缩放策略、逐分辨率成功/失败/跳过数量及体积统计。
- 默认 x265 pools=8、frame-threads=2；夜间批次脚本可传递线程与 MaxHeight 参数。
- Benchmark 支持 8-bit/10-bit SDR 4:2:0，并记录源分辨率档与位深。
- 日志检索增加 `-ResolutionClass`，可单独检索 720p/1080p/1440p/4K 结果。
- 增加 `Resolution-Guide.md` 与多分辨率速度/体积估算。

## V3.1 — 检索覆盖面修正

- 日志检索同时覆盖批量压制与 Benchmark 的 JSONL、CSV、文本日志。
- JSONL 的附加字段进入可检索详情，便于按 FPS、ETA、路径和参数筛选。
- 关键词改为大小写不敏感的字面子串匹配，避免通配符字符误匹配。
- 可选过滤器允许空值表示不筛选，并校验筛选值及时间范围。
- CSV 增加逐文件完成时间，`-Since` / `-Until` 可以精确筛选单文件记录；搜索结果增加事件名称。


## V3.0 — 日志、进度与检索增强

- 将 FFmpeg 的 `-progress pipe:1` 接入 PowerShell，显示当前文件进度、时间、FPS、速度、码率和 ETA。
- 增加批次级文件计数进度和输出验证阶段提示。
- 增加逐文件 stderr 日志、结构化 JSONL 事件日志、批次 JSON 汇总。
- CSV 报告改为逐文件追加检查点，异常中断后保留已完成结果。
- 新增 `Search-Logs.ps1`，按关键词、源文件、级别、状态、预设、时间和记录类型检索。
- 增加 `-NoProgress` 与 `-ProgressRefreshSeconds`，适配计划任务和交互终端。
- FFmpeg 启动参数增加 `-nostdin`，避免长时间批处理被标准输入意外干扰。

## V2.0

- 增加基准测试、源媒体保护性检测、压缩率统计和相对目录保留。

