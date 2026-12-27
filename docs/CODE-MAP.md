# 代码地图 — ffmpeg-batch-encoder

行号基准：**V3.29.128（2026-12-23）**。脚本行数和函数数随补丁变化，不再维护易过期的数字；定位时以函数名和注释标记为准。

设计意图与边界见 `docs/PROJECT-PLAN.md`，使用方式见根目录 `README.md`。

§1–§9 描述**视频代码**，§10 是图片流水线代码地图（Phase 5 部分格式已交付，状态见 §10.1），实施规格在 `docs/IMAGE-COMPRESSION-PROJECT-PLAN.md`。

## 1. 仓库结构与调用关系

```
Compress-Video.ps1        视频引擎入口：param、环境校验、主流程（V3.29.124 起函数实现拆到 lib\video\*.ps1，入口只负责装载与批次主循环）
lib/video/*.ps1           视频引擎职责模块（V3.29.124 Phase 1，11 个文件 / 91 个函数）：VideoHelpers / VideoLog / VideoThermal / VideoProbe / VideoFingerprint / VideoThumbnail / VideoPolicy / VideoEncoder / VideoVerify / VideoOutput / VideoRunner；入口在 . $commonLib 之后顶层点源
Compress-Audio.ps1        音频引擎入口：param、参数校验与批次主流程（V3.29.125 起函数实现拆到 lib\audio\*.ps1）
lib/audio/*.ps1           音频引擎职责模块（V3.29.125 Phase 1，6 个文件 / 24 个函数）：AudioPolicy / AudioProbe / AudioOutput / AudioEncoder / AudioLog / AudioNative；入口在 . $commonLib 之后顶层点源
Compress-Image.ps1        图片引擎入口：param、互斥量与批次主流程（V3.29.125 起函数实现拆到 lib\image\*.ps1）
lib/image/*.ps1           图片引擎职责模块（V3.29.125 Phase 1，11 个文件 / 51 个函数）：ImageHelpers / ImageLog / ImageProbe / ImageOutput / ImagePolicy / ImageManifest / ImageMutex / ImageVips / ImageVerify / ImageReport / ImageWorker；入口在 . $commonLib 之后顶层点源
Measure-Gpu-Counters.ps1  GPU 采样入口：param、CLI 主流程与 -LibraryOnly（V3.29.125 起函数实现拆到 lib\gpu\*.ps1）
lib/gpu/*.ps1             GPU 计数器职责模块（V3.29.125 Phase 1，2 个文件 / 14 个顶层函数）：GpuStats（含 Get-GpuRunStatistics 体内嵌套辅助 Get-ColumnStats）/ GpuThermal；入口在 $script:EngineOrder 之后顶层点源
lib/common/*.ps1          公共库职责模块（V3.29.125 Phase 1，6 个文件 / 26 个函数）：CommonCore / CommonHash / CommonAtomicFile / CommonManifest / CommonProcess / CommonPublish；由 lib/Fbe.Common.ps1 兼容入口顶层点源
lib/Fbe.Common.ps1        三个引擎共用的公共库兼容入口（V3.29.125 Phase 1：782→42 行，保留脚本级变量与顶层点源 lib\common\*.ps1）；公开函数、队列小工具与原生进程执行器（`Normalize-FullPath`/`Get-CommonAncestorDir`/`Get-ObjectField`/`Format-Clock`/`Get-StringSha256`/`Format-ManifestNamePart`（V3.29.51，集中清单的长名头尾截断，不切代理对）/`Resolve-StageTimeout`/`Test-QueueCancelled`/`Register-QueueTemp`/`Stop-NativeProcessTree`/`Wait-ProcessExitBounded`/`Invoke-CapturedNative`）；引擎在 `Set-StrictMode` 之后点源它，实现只此一份。清单读取链也只有这一份（V3.29.59）：`Get-ManifestChain`（主目录 → `.legacy-dirs.txt` 里的历史主目录 → 产物旁 sidecar；主目录优先，多份副本则两两比对判据字段，矛盾返回 `State=conflict` 与一个不存在的规范路径）+ `Get-ManifestSignature` / `Compare-ManifestProvenance` / `$script:ManifestSignatureFields`（判据字段表，刻意不含 `completedAt`/`jobId`/`kitVersion`）、`Get-CentralManifestFilePath` / `Get-LegacyManifestRoots`（V3.29.53）。清单事务三件套（V3.29.121）也在这里：`Backup-ManifestBeforePublish`（发布前把旧清单挪到 `<名>.fbe-mbak-<时间戳>` 并记下目标文件指纹）、`Restore-ManifestBackup`（发布失败时只在"目标还是发布前那个文件"才放回，否则留在备份并记 `manifest-backup-kept`）、`Complete-ManifestPublish`（发布成功清备份）；视频与图片引擎共用，音频不需要（它先发布、后删旁车）。`Invoke-CapturedNative`（V3.29.8）是三个引擎唯一的原生进程入口：stderr 边跑边落盘（临时文件打不开则退回内存捕获并标 `ErrorCapture=memory`）、排空有上限（两流并行等同一预算）、stdout 用 `OutputComplete` 交回完整性、超时/取消只有一处强杀实现用点源而不是模块，是因为后两个函数要读引擎自己的 `$script:QueueActive`/`$QueueResultPath`/`$CancelFilePath`
Run-NightBatch.ps1        批次编排：读 night-batch.json（或三个 -XxxInput 参数）串行调用主脚本，透传线程/AMF/温控参数；V3.29.40 起 QP 只在调用方显式传时才下发（否则按各任务 profile 走引擎映射），温控提前结束用退出码 75
Benchmark-Profile.ps1     编码器基准：切片 → 多组参数压 → 比速度/体积，不改归档产物
Measure-Gpu-Counters.ps1  旁路 GPU 采样（V3.22.1）：按间隔读 GPU Engine / Adapter Memory 计数器，输出逐行 CSV + 汇总 JSON，-ProcessName 只看编码进程；-FollowProcessId/-FollowProcessName 跟随编码进程，退出后再采 -FollowGraceSeconds 秒自动停（V3.29.114）；-StopFilePath 给宿主一个优雅停止的哨兵文件，看到即收尾并照常写 summary（V3.29.116）；-EngineScope followed|all 把"跟随谁判存活"与"统计哪些进程的引擎"分开，-SessionId 写进 summary 供宿主认领（V3.29.118）；温度/功耗优先读 HWiNFO 共享内存（\Global\HWiNFO_SENS_SM2），其次 -ThermalProbeCommand，再回退 LHM；不参与编码
Measure-Quality.ps1       质量分旁路（V3.29.111）：源/产物一对文件算 VMAF（libvmaf，缺滤镜自动降级）+ SSIM + PSNR，22 列 CSV 一行；产物尺寸/位深不同先缩放到源再比，不参与编码
Compare-Quality-Curve.ps1 质量-码率曲线（V3.29.113）：同一源上跑 x265 CRF / AMF QP 阶梯（每个点真调 Compress-Video，x265 点显式 -Encoder x265），再用 Measure-Quality 算分，出 curve.csv 与等质量投影；-MaxSeconds 先 -c copy 截样本，-DryRun 只出计划
Invoke-Benchmark-Sweep.ps1 基准矩阵：pools × frame-threads（× AMF 档位）按轮次交错调 Benchmark-Profile 子进程，中位数/离散度/相对基线的速度与体积差 + 可选 VMAF
Search-Logs.ps1           日志查询：读 JSONL 事件与 CSV，按状态/事件名/文件过滤（V3.29.39 起日志按行流式枚举，不再整份读进数组）
Repair-ResumeManifest.ps1 旧清单补写：给 V3.14 及更早清单补 sourceSha256 / lastWriteUtcTicks（支持 -WhatIf，改写前留备份）；V3.29.63 起 `-FollowLegacyDirs` 按 `.legacy-dirs.txt` 连带扫历史清单目录
Add-VideoThumbnail.ps1    存量补封面（V3.23.1，V3.24.0 事务化）：-c copy 重封装现有 MP4，追加 attached_pic 封面流（默认 640 长边 / 10% 取帧），目标互斥 + 唯一临时名 + 发布后失败回滚，回写 sidecar 的封面契约字段以免续跑判 stale（支持 -WhatIf / -Overwrite）
Publish-Queue.ps1         队列前端发布（V3.29.6）：文档契约当门禁 → dotnet publish 到 .tmp-publish\ → 组装 exe/依赖/modes.json/fbe-queue.cmd/publish-info.txt → 用发布产物跑 selftest（PASS 必须等于 SelfTest.CoreCheckCount、FAIL 0）→ 逐文件 File.Move 装到 -Destination，装好后再跑一次 selftest 并写 fbe-repo.txt；-Bundle（V3.29.61）时引擎随包进 engine\、不写指针（并清掉旧的）、publish-info 记每个随包文件的 SHA-256、有 FFmpeg + libvips 时再跑一次 selftest --engines（项数取 EngineCheckCount）；-SelfContained / -Zip / -SkipTests / -Force
Invoke-Pipeline.ps1        一键流水线（V3.29.10）：环境 → dotnet build → 源码态 selftest（PASS 必须等于 SelfTest.CoreCheckCount，-WithEngines 时等于 EngineCheckCount）→ Test-Docs-Consistency → 逐个跑 Test-*.ps1（独立 pwsh 子进程 + 超时 + summary.tsv，判定看 [PASS]/[FAIL] 与异常痕迹、不看退出码）→ Publish-Queue.ps1 -Force；-Stages / -SkipTests / -SkipPublish / -TestFilter / -KeepGoing / -LogRoot；.github/workflows/pipeline.yml 只调它，不复制判定逻辑；出包在 .github/workflows/release.yml（托管 windows-latest，push main 出 zip artifact，tag v* 发 Release，tag 必须等于 v<VERSION.txt>）
profiles.json             参数参考（CRF/AQ/psy 的说明性副本，运行时以脚本内 $script:Profiles 为准；与两处脚本定义的一致性由 Test-Profile-Consistency.ps1 检查）
fbe-queue-add.cmd          "发送到"菜单薄包装（V3.29.57）：转发到同级或构建输出的 fbe-queue.exe 并透传退出码；UTF-8 无 BOM + CRLF
Test-*.ps1                视频/图片/契约/稳定性/清单迁移等集成与回归测试，见 §7 与 §10.5
docs/                     方案、代码地图与审查记录（PROJECT-PLAN / CODE-MAP / REVIEW-HISTORY / PRD-* / DESIGN-UX / GUIDED-FLOW / MIXED-BATCH-FLOW）

[图片流水线 —— 详细地图见 §10]
Compress-Image.ps1            图片主脚本：单图 / 单目录 / 多目录（已交付）
Benchmark-Image-Profile.ps1   图片基准：矩阵跑真实流水线 + PSNR/SSIM + 峰值内存（已交付；一次只测一个输入根，JPEG 格需 -AlphaBackground）
Run-ImageBatch.ps1            图片批次编排（暂不做，-InputPath 已支持多根）
image-profiles.json           图片 Profile 唯一运行时配置（不是说明副本）
Test-Image-*.ps1              图片环境/回归/元数据/格式安全/路径/超时/TIFF/BMP/AVIF/基准 测试
```

调用关系是单向的：

```
Run-NightBatch ──► Compress-Video ──► ffmpeg / ffprobe
                       │
                       ├─► 输出：*.mp4 + *.mp4.ffmpeg-batch.json
                       └─► logs/（%LOCALAPPDATA%\FFmpegBatchEncoder\logs\video\<runId>）：report-*.csv、events-*.jsonl、summary-*.json、ffmpeg-*.log

Benchmark-Profile ──► ffmpeg / ffprobe（独立，不写归档目录）
Search-Logs       ──► 只读日志根（默认 %LOCALAPPDATA%\FFmpegBatchEncoder\logs）
Add-VideoThumbnail ──► ffmpeg / ffprobe（独立，就地重封装产物，不参与编码）
Test-*            ──► 调 Compress-Video / Benchmark-Profile 或自建 FFmpeg 桩

[图片流水线]
Run-ImageBatch ─ ─► Compress-Image ─ ─► vips / vipsheader
                                      ├─► 输出：源格式或显式目标格式 + *.image-batch.json
                                      └─► logs/（%LOCALAPPDATA%\FFmpegBatchEncoder\logs\image\<runId>）：report-image-*.csv、events-image-*.jsonl、summary-image-*.json、vips-*.log
Test-Image-*   ─ ─► 图片主脚本 / vips 桩 / 固定图片样本
```

## 2. `Compress-Video.ps1` 分区表

下表**不写行号**：脚本每次改动都会整体移位，用「起始锚点」列的原文去搜比记数字可靠；§3 的步骤号同理。

> V3.29.124 Phase 1：表中函数的实现已逐字搬到 `lib\video\*.ps1`，入口脚本只保留 `param`、环境/路径/运行态、批次主流程与顶层点源。下表「起始锚点」仍是原文，直接在全仓搜即可（函数在对应模块里）；职责归属：
>
> | 模块（`lib\video\`） | 函数（89 个） |
> |---|---|
> | `VideoHelpers.ps1` | `Get-SafeSum`、`Get-VerifiedSavings`、`Format-ByteSize`、`Convert-ToInvariantDouble`、`Get-ResolutionClass`、`Get-DisplayGeometry`、`Convert-Fraction`、`Is-UnderPath`、`Get-SizeMB` |
> | `VideoLog.ps1` | `Write-Log`、`Write-SwallowedException`、`Write-QueueProgress`、`Get-QueueFileResults`、`Write-QueueResult`、`Enter-KeepAwake`、`Exit-KeepAwake`、`Save-Report` |
> | `VideoThermal.ps1` | `Find-LhmTemperature`、`Get-HottestTemperatureField`、`Get-ThermalReading`、`Wait-ThermalHeadroom`、`Initialize-ProcessSuspendSupport`、`Set-EncodeProcessSuspended`、`Get-GpuUtilVerdict`、`Get-GpuSuspendResumeAction`、`Get-GpuVideoEncodePercent`、`Get-GpuDownshiftUpdate` |
> | `VideoProbe.ps1` | `Invoke-LoggedNative`、`Get-Probe`、`Test-StrictDecode`、`Format-ApproxTimestamp`、`Resolve-DecodeDefect`、`ConvertTo-X265DisplayCoordinate`、`Get-HdrSideDataSummary`、`Get-HdrSideData`、`Get-InterlaceVerdict`、`Get-InterlaceProbeOffsets`、`Get-InterlaceReading` |
> | `VideoFingerprint.ps1` | `Initialize-HashProvider`、`Get-FileSha256`、`Start-SourceHashAsync`、`Get-SourceFingerprintKey`、`Get-CachedSourceFingerprint`、`Complete-SourceHashAsync`、`Get-SourceFingerprint`、`Get-SampledSourceFingerprint`（V3.29.147，抽样指纹缓存）、`Get-EncoderParamSignature` |
> | `VideoThumbnail.ps1` | `Get-PrimaryVideoStreams`、`Get-PrimaryVideoStream`、`Get-CoverStream`、`Get-EvenEdge`、`Get-ThumbnailTargetSize`、`Get-CoverSeekSeconds`、`Test-CoverHdrSource`、`Get-ThumbnailParamSignature`、`Export-SourceCover`、`New-ThumbnailImage`、`Test-ThumbnailImage` |
> | `VideoPolicy.ps1` | `Test-VideoFileName`、`Get-FallbackAudioBitrate`、`Get-VideoNameInfo`、`Get-EncoderFallbackVerdict`、`New-FfmpegArgs` |
> | `VideoEncoder.ps1` | `Get-MedianValue`、`Get-EstimateSampleOffsets`、`Measure-EstimateStartupOverhead`、`Test-EstimateSampleCostBudget`、`Invoke-FfmpegSampleEstimate`、`Invoke-FfmpegWithProgress` |
> | `VideoVerify.ps1` | `Test-OutputMatchesPlan`、`Test-ExistingOutput`、`Start-VideoVerifyAsync`、`Wait-VideoVerifyAsync`、`Stop-VideoVerifyAsync` |
> | `VideoOutput.ps1` | `Get-VideoFiles`、`Get-RelativeFilePath`、`Get-ManifestFilePath`、`Get-ExistingManifestPath`、`Get-OutputTarget`、`Assert-NoOutputCollision`、`Publish-Output` |
> | `VideoRunner.ps1` | `New-VideoJob`、`Invoke-OneEpilogue`、`Get-GainPercent`、`Complete-OneVerify`、`Complete-PendingOverlap`、`Complete-PendingOverlapIfReady`、`Stop-PendingOverlap`、`Invoke-One` |
>
> 模块由入口顶层点源（共享脚本作用域，`$script:` 变量与参数动态解析与拆分前一致）；模块内不写 `param()`、不放顶层可执行语句。

| 区块 | 起始锚点（搜这段原文） | 作用 |
|---|---|---|
| `param` | `[CmdletBinding()]` | 全部 CLI 参数，含 `-MaxShortEdge`、`-StallTimeoutSeconds`、`-VerifyTimeoutSeconds`、`-ProbeTimeoutSeconds`、`-ExcludeAmbiguousExtensions`、`-DecoderThreads`/`-FilterThreads`、`-VerifyThreads`（V3.29.130）、`-OverlapVerify`（V3.29.134）、`-AmfRateControl`/`-AmfQuality`/`-AmfQpI`/`-AmfQpP`/`-AmfVbaq`/`-AmfPreAnalysis`、`-OutputMode`、`-EstimateSampleSeconds`、`-SkipIfEstimatedGainBelowThreshold`、`-InterlacePolicy`/`-InterlaceProbeSeconds`、`-HardwareDecode`/`-HardwareScale`、`-MinGainPercent`、`-LowGainRetries`（V3.29.11）、`-CoverPolicy`（V3.29.11）、`-ManifestDirectory`（V3.29.14）、`-AudioFallback`（off|reencode，P-001）、温控七参数（`-ThermalMaxC`/`-ThermalResumeC`/`-ThermalPollSeconds`/`-ThermalMaxWaitMinutes`/`-ThermalProbeCommand`/`-ThermalProbeArguments`/`-ThermalRequireSensor`）、编码中实时温控三参数（`-ThermalWatchdog`/`-ThermalWatchdogPollSeconds`/`-ThermalWatchdogMaxPauseSeconds`，V3.29.96） |
| 环境与校验 | `Set-StrictMode -Version Latest` | StrictMode、UTF-8 控制台、ffmpeg/ffprobe 解析、profile 表（live/movie/mmd）、尺寸参数互斥、三段超时阈值校验与温控回差校验（`ThermalResumeC < ThermalMaxC`）、`-ThermalWatchdog` 缺 `-ThermalMaxC` 的启动即拒、`$script:ProbeTimeoutSeconds` |
| 路径与运行态 | `$script:VideoExtensions = @(` | `$script:VideoExtensions`/`Test-VideoFileName`、`$script:RunId`、CSV 行容器、ETA 状态（`Normalize-FullPath` 已抽到 `lib\Fbe.Common.ps1`） |
| 记账 | `function Write-Log` | `Write-Log`（JSONL 事件）、`Write-SwallowedException`（把 `catch {}` 里的清理失败记成 DEBUG，自身不会抛）、`Save-Report`（CSV，UTF-8 BOM，原子写） |
| 电源 | `function Enter-KeepAwake` | `Enter-KeepAwake`/`Exit-KeepAwake`：P/Invoke `SetThreadExecutionState(ES_CONTINUOUS\|ES_SYSTEM_REQUIRED)`，批次结束或中断时恢复 |
| 温控 | `function Find-LhmTemperature` | `Find-LhmTemperature`（LHM `data.json` 树内取 GPU Hot Spot > GPU Core / CPU Tctl）、`Get-ThermalReading`（外部探针 JSON → LHM 两路，读不到返回 `$null`）、`Wait-ThermalHeadroom`（**文件之间**检查；超阈值暂停采样、回落到回差以下继续、等满窗口则停机；`-ThermalRequireSensor` 决定读不到时是否停）、`Initialize-ProcessSuspendSupport`（P/Invoke ntdll `NtSuspendProcess`/`NtResumeProcess`，加载结果缓存）、`Set-EncodeProcessSuspended`（返回 NTSTATUS 是否为 0）、`Invoke-FfmpegWithProgress` 内的编码中 tick（V3.29.96：越线挂起、回落恢复、挂起期间重置停摆计时器、超 `ThermalWatchdogMaxPauseSeconds` 终止本文件） |
| 格式化 | （原 `function Quote-WindowsArgument`，V3.29.31 已删除） | 手写引号拼 `$psi.Arguments` 的二义路径整条移除，全仓改走 `ProcessStartInfo.ArgumentList` 逐参数传递；`Test-NativeArgQuoting.ps1` 断言"仍有定义或调用"即失败。`Format-Clock` 在 `lib\Fbe.Common.ps1` |
| 参数装配 | `function New-FfmpegArgs` | `New-FfmpegArgs`：流映射、音轨/字幕策略、色彩标签、线程上限、AMF balanced/speed/quality + QP I/P、x265 Main/Main10、缩放/去隔行滤镜 → 返回参数表与色彩元数据；不调用 ffmpeg |
| 续跑判定 | `function Test-ExistingOutput` | `Test-ExistingOutput`：既有输出四态 + 可复用指标（清单里的几何/体积/验证等级），返回 `Status`/`SkipReason`/`Metrics` |
| 输出校验 | `function Test-OutputMatchesPlan` | `Test-OutputMatchesPlan`：结构比对 + 全解码验证，不符即抛；返回输出探测结果 |
| 发布 | `function Publish-Output` | `Publish-Output`：发布前复查源未变 → 删旧清单 → `Replace`/`Move` → 返回发布后体积；`-SourceLockHeld`（V3.29.131）为真时源文件已被引擎的只读锁钉住到发布结束，`SourceSha256` 非空时跳过重算直接采信后台哈希并记 `publish-source-rehash-skipped`（拿不到锁则照旧全新重读比对）；`-SourceSampleSha256`/`-SourceSampleLockHeld`（V3.29.147）是 sample 口径的同款分支：持锁跳过，无锁时重新抽取样三段窗口比对 |
| 编码执行 | `function Invoke-FfmpegWithProgress` | `Invoke-FfmpegWithProgress`：异步读 `-progress`、看门狗（`Kill($true)` 终止进程树）、编码中 ETA、Ctrl+C；读循环按 250 ms 时间片驱动（V3.29.131：每片检查取消/温控/GPU 采样，不再等"超过 1 秒没有进度行"才进看门狗分支；`-Quiet` 调用同样武装采样与取消）；`Invoke-FfmpegSampleEstimate` 逐点短样本估算速度/输出体积，位置由纯函数 `Get-EstimateSampleOffsets` 给出，逐点耗时用 `Measure-EstimateStartupOverhead` 量出的启动开销校正，是否继续采点由纯函数 `Test-EstimateSampleCostBudget` 决定，汇总用纯函数 `Get-MedianValue`（中位数抗单点异常）；V3.29.131 起采样循环每步响应队列取消并以 `Reason="cancelled"` 提前收口 |
| 通用进程 | `function Invoke-LoggedNative` | `Invoke-LoggedNative`：薄包装，捕获/超时/强杀走 `lib\Fbe.Common.ps1` 的 `Invoke-CapturedNative`（V3.29.8），本函数只负责把 stderr 追加到 `-LogPath` 并给出 `TimedOut` |
| 探测与指纹 | `function Get-Probe` | `Get-Probe`（带探测超时）、SHA256、`Get-EncoderParamSignature`、尺寸/字节格式化、AAC 回退码率；`Get-ObjectField` 已抽到 `lib\Fbe.Common.ps1` |
| HDR 元数据 | `function ConvertTo-X265DisplayCoordinate` | `ConvertTo-X265DisplayCoordinate`（ffprobe 分数 → x265 整数，色度 1/50000、亮度 1/10000）、`Get-HdrSideDataSummary`（纯函数，拼 master-display / max-cll）、`Get-HdrSideData`（解码首帧取 SEI，失败返回 `$null`） |
| 隔行判定 | `function Get-InterlaceVerdict` | `Get-InterlaceVerdict`（阈值判定与场序推断）、`Get-InterlaceProbeOffsets`（10%/50%/90% 窗口）、`Get-InterlaceReading`（跑 `idet` 解析计数，取帧数最多的一条 summary） |
| 分辨率几何 | `function Get-ResolutionClass` | `Get-ResolutionClass`、`Get-DisplayGeometry`（旋转/SAR/显示尺寸） |
| 路径与文件枚举 | `function Convert-Fraction` | `Convert-Fraction`、`Is-UnderPath`、`Get-VideoNameInfo`、`Get-VideoFiles`（仅 source 模式排除 `.hevc.mp4`、sidecar 与 partial/sample 临时文件；两种模式都统计"已排除 N 个本工具产物"）、相对路径、`Get-OutputTarget`（external/source 输出路径唯一真源）、`Assert-NoOutputCollision`（批次级冲突预检：只查"一对源映到同一目标"与"目标就是本批源"）、大小 |
| 回退分类 | `function Get-EncoderFallbackVerdict` | 纯函数：AMF 失败是否值得重试 x265。IO（磁盘满/权限/写失败）与源文件（损坏/缺失/截断）返回 `Allowed=$false`，编码器错误与空 stderr 返回 `Allowed=$true`；`Class`/`Why` 进日志 |
| **`Invoke-One`** | `function Invoke-One` | 单文件全流程，见 §3 |
| 批次主流程 | `$ffmpegVersion = (& $script:FFmpeg -version` | 输出根校验 → `ffmpeg -version` → `batch-start` → 扫描（此时还不持休眠请求）→ **碰撞预检**（`Assert-NoOutputCollision` 调用）→ `try { 取防休眠锁（`Enter-KeepAwake`）→ for 循环（每个文件前 `Wait-ThermalHeadroom`，不通过则 break 并置 `thermalHalted`）→ 分等级汇总 → 写 summary } finally { `Exit-KeepAwake`（唯一恢复点，幂等）→ 未写 summary 时按 `aborted: true` 补写 }` → 退出码（`thermalHalted` 也算 1）→ 返回 `kind="batch-summary"` 结果对象（含 `thermalHalted`/`thermalPauseCount`） |

## 3. `Invoke-One` 流水线（单文件 12 步）

| 步 | 起始锚点（搜这段原文） | 做什么 | 失败/跳过出口 |
|---|---|---|---|
| 1 | `$sourceLastWriteUtcTicks = [long]$File.LastWriteTimeUtc.Ticks` | `Get-OutputTarget` 一次算齐 `dest` / `temp` / `manifestPath`（与碰撞预检同一个函数，不再有第二份命名规则），源指纹（大小 + mtime ticks + SHA-256；`-ResumeFingerprint` 默认 `hash`，V3.29.147 增加 `sample` 抽样指纹） | 源在扫描后消失 → `FAILED` |
| 2 | `$mutexName = "Global\FFmpegBatch_" + $destHash` | 取输出目录命名 mutex（创建失败退 `Local\`），读已有清单与结构 | 撞锁 → `SKIPPED_LOCKED` |
| 3 | `# V3.29.16：没有清单的同名产物不再让整批终止` | 既有输出判定。源文件旁模式下 `-Overwrite` 遇到无清单的同名产物直接跳过、不覆盖（可能是真正的 `X.hevc.mp4` 源，事件 `file-skip-untracked-overwrite`）；只有显式 `-ReplaceUntracked` 才替换那一个文件（事件 `file-replace-untracked`，源文件仍只读）；其余情况进四态判定（`hash` 口径下清单缺 `sourceSha256` 判 `MANIFEST_HAS_NO_SOURCE_SHA256`、同长同 mtime 但内容变了判 `SOURCE_CONTENT_CHANGED_SAME_SIZE_SAME_MTIME`）；续跑几何优先读清单的 `sourceDisplayWidth/Height`，旧清单缺字段则 `Get-Probe` 重新算显示尺寸（`$resumeProbe`），`-VerifyExistingDecode` 可复核全解码 | `SKIPPED_EXISTS` / `SKIPPED_STALE_EXISTING` / `SKIPPED_INVALID_EXISTING` / `SKIPPED_UNTRACKED_EXISTING` |
| 4 | `$probe = Get-Probe $File.FullName` | `Get-Probe`（受 `-ProbeTimeoutSeconds` 约束），取主视频流与格式时长 | 探测超时/读不了 → `FAILED`（事件 `probe-timeout`）；ffprobe 报不是媒体 → `SKIPPED_NOT_MEDIA` |
| 5 | `$textSubtitleCodecs = @(` | 流分类：音频、文本字幕、位图字幕、附件、data；逐类记录丢弃原因 | 仅记录，不中断 |
| 6 | `$looksHDR = $hdrFormat -ne ""` | HDR / DV / BT.2020 门禁：HDR10（PQ+BT.2020+10bit 4:2:0）放行并取 SEI 做直通，DV/HLG/仅侧数据一律跳过 | `SKIPPED_HDR`（带 `hdrSkipReason`）/ `SKIPPED_AMBIGUOUS_BT2020` |
| 7 | `if ($pixelFormat -in @("yuv420p","yuvj420p","nv12")) {` | 位深与像素格式 → Main/Main10/AMF 门禁 | `SKIPPED_UNSUPPORTED_FORMAT` / `SKIPPED_AMF_10BIT` |
| 8 | `$outputWidth = $displayWidth` | **分辨率决策**：`-MaxShortEdge` → `-MaxHeight` → 奇偶/SAR 归一；随后 `-SkipExistingHEVC` 判定；按显示尺寸算类别（V3.29.146 起整体前移到 `$fieldOrder`/`idet` 探测之前：注定跳过的 HEVC 源不再白跑探测） | `SKIPPED_EXISTING_HEVC` |
| 9 | `$fieldOrder = [string](Get-ObjectField $v "field_order" "unknown")` | `field_order` 检查；unknown 时走 `Get-InterlaceProbeOffsets` + `Get-InterlaceReading`（10%/50%/90% 三窗 `idet`）+ `Get-InterlaceVerdict`（V3.29.146 起排在第 8 步分辨率决策与 HEVC 跳过之后） | 默认 `-InterlacePolicy auto` 对 ffprobe 明确标记的场序应用 bwdif；`skip` 才返回 `SKIPPED_INTERLACED`；unknown 经探测确认为隔行则按判定场序去隔行，判为逐行或探测失败按逐行路径继续 |
| 10 | `$ffArgs = New-Object System.Collections.Generic.List[string]` | 组装 `ffargs`（`-map` 视频/音频/字幕、metadata/chapters、色彩标签——`transferTagDropped` 时不加 `-color_trc`、x265/AMF 参数、faststart、progress）并编码到 `temp` | 非零退出 → `FAILED`（详见 ffmpeg-*.log） |
| 11 | `$outProbe = Get-Probe $temp` | 三级校验：结构比对（分辨率/编码/Profile/位深/色彩/range/时长/音轨数/字幕数）→ 全解码（受 `-VerifyTimeoutSeconds` 约束）；V3.29.131 完整解码与既有产物验证带 `-PollCancel`，取消返回 `Cancelled=$true` 并记 `decode-verify-cancelled` / `existing-decode-verify-cancelled`（不进解码失败归因） | `FAILED`，temp 删除或按 `-KeepFailedTemp` 保留；取消则清理 temp 后按队列取消收口（exit 90） |
| 12 | `$File.Length -ne [long]$sourceBytes` | 源未变校验（大小/mtime + 发布前复核 SHA-256；V3.29.131 编码前以只读共享方式（`FileShare` 的 `Read`）持有源文件读锁至发布完成，`-SourceLockHeld` 时跳过二次重算、否则照旧全新重读；拿不到锁记 `source-lock-unavailable` 并退回原逻辑；V3.29.147 `sample` 口径同款持有读锁、`-SourceSampleLockHeld` 时跳过抽样复核）→ 原子发布（`Replace`/`Move`）→ 写清单（`$manifest`，含几何、验证等级与指纹）→ 追加 CSV 行（`$script:Rows.Add`，含 `ValidationLevel`）→ 释放 mutex | 发布失败 → `FAILED` |

关键不变量：**`temp` 是唯一写入目标**，发布前任何异常都不会产生最终文件名；**源文件只读**，全程没有 `Remove-Item` 指向源。

## 4. 数据结构

### 4.1 清单 `*.mp4.ffmpeg-batch.json`（§3 步 12 的 `$manifest`）

`kitVersion`（固定 `3.8`）、`source`、`sourceBytes`、`sourceLastWriteUtcTicks`、**`sourceSha256`、`sourceSampleSha256`（V3.29.147，仅 sample 口径非空）、`fingerprintMode`**、`profile`、`encoder`、`actualEncoder`、`outputMode`、`interlacePolicy`、`crf`、`preset`、`maxHeight`、`maxShortEdge`、`outputDurationSeconds`、`outputCodec`、`outputProfile`、`outputPixelFormat`、`outputAudioCount`、`outputSubtitleCount`、`x265Pools`、`x265FrameThreads`、`encoderParamHash`、`audioPolicyVersion`、`sourceWidth/Height`、**`sourceSar`、`sourceRotation`、`sourceDisplayWidth/Height`、`sourceResolutionClass`**、`outputWidth/Height`、`bitDepth`、`outputBytes`、`ffmpegVersion`、`completedAt`、**`validationVersion`（=1）、`structureVerified`、`fullDecodeVerified`、`fullDecodeVerifiedAt`、`decodeVerifySkipped`**。

续跑判定读的就是这份文件；新增字段必须给缺省值，否则旧输出会被判 `SKIPPED_STALE_EXISTING`。验证相关的五个键全部是可选的：旧清单缺 `fullDecodeVerified` 时判 `UNKNOWN`，**不得**当成"完整解码通过"。几何五字段缺失时重新探测源文件（§3 步 3 的 `$resumeProbe`），而不是拿 `sourceWidth/Height` 冒充显示尺寸。

V3.24.0 追加 8 个**全部可选**的封面字段：`thumbnailMode`（用户请求的 `none/auto/frame/source`）、`thumbnailSource`（实际来源 `source/frame/none`）、`thumbnailStatus`（`created/failed/none`）、`thumbnailWidth/Height`、`thumbnailBytes`、`thumbnailParamHash`（封面参数指纹，**不进** `encoderParamHash`）、`outputVideoStreamCount`（含 `attached_pic` 的视频流总数）。`kitVersion` 仍是 `3.8`：判断走字段存在性，升级不应把旧清单打成 stale。`thumbnailStatus=failed` 时 `thumbnailMode` 仍写用户请求的模式（如 `auto`），否则下次无法区分"本来要 none"和"auto 失败过"。

V3.29.12 追加 2 个**全部可选**的低收益重试字段：`effectiveCrf`（重试被采用后**实际**用的 CRF）与 `lowGainRetriesAdopted`（采用的重试次数）。**`crf` 与 `encoderParamHash` 永远记请求值**：重试是就地抬高 `$CRF`/`$AmfQpI`/`$AmfQpP` 后重编的，清单若记抬高后的值，同参数续跑会在 `crf` 比对（§3 步 6）与 auto 重算指纹处对不上，把产物判成 `SKIPPED_STALE_EXISTING`。`amfQpI`/`amfQpP` 仍记实际生效值（不参与续跑比对）。

### 4.2 CSV 列（`$script:Rows.Add`）

`CompletedAt`、`Source`、`Output`、`Profile`、`Encoder`、`RequestedEncoder`、`OutputMode`、`CRF`、`Preset`、**`RateControl`、`QualityTarget`、`QpI`、`QpP`**、`SourceCodec`、`SourcePixelFormat`、`BitDepth`、`ChromaSubsampling`、`Width/Height`、`DisplayWidth/Height`、`OutputWidth/Height`、`ResolutionClass`、`OutputResolutionClass`、`MaxHeight`、`MaxShortEdge`、`ScaleFilter`、`FPS`、`DurationSeconds`、`AudioTracks`、`TextSubtitleTracks`、`SourceReportedBitrateMbps`、`SourceBitrateBasis`、`SourceBytes`、`OutputBytes`、**`FingerprintMode`**、`SourceMB`、`OutputMB`、`OutputVideoBitrateMbps`、`OutputTotalBitrateMbps`、`ReductionPercent`、`CompressionRatio`、`LargerThanSource`、`FramesEncoded`、`EncodeFPS`、`RealTimeFactor`、`EncodeSeconds`、`TotalElapsedSeconds`、`ProjectedMinutesPerSourceHour`、`EstimateSampleSeconds`、`EstimateSampleElapsedSeconds`、`EstimateRealtimeFactor`、`EstimatedEncodeSeconds`、`EstimatedOutputMB`、`EstimatedReductionPercent`、`EstimatedBatchRemainingSeconds`、`EstimatedBatchFinishAt`、`Status`、`SkipReason`、`Error`、**`ValidationLevel`**、`FFmpegLog`、**`ThumbnailMode`、`ThumbnailSource`、`ThumbnailBytes`**（V3.24.0 追加，固定在末尾；复用行填清单里的实际值）。 V3.29.112 追加 `HdrKind`、`HdrMasterDisplay`、`HdrMaxCll`（同样固定末尾，只读标注：`hdr10`/`hlg`/`dolby-vision`/`hdr-side-data-only`/`sdr`，SDR 行后两列为空）。

`Output` 只在 `SUCCESS` / `SKIPPED_EXISTS` 时填值，其余为空。`ValidationLevel` 只有 `FULL_DECODE` / `STRUCTURE_ONLY` / `UNKNOWN` 三值，`SUCCESS` 行也可以是 `STRUCTURE_ONLY`（`-NoDecodeVerify`），别按 `Status` 推断验证强度。

质量口径：`RateControl` 为 `CRF`（x265）或 `CQP`（AMF）；`QualityTarget` 是喂给 `-crf` 或 QP 基准的数值；`QpI`/`QpP` 只在 AMF 行有值，等于 `Min(51,CRF)` 与 `Min(51,CRF+2)`，也就是实际传给 `-qp_i`/`-qp_p` 的数字。`CRF` 列是兼容列，AMF 下它不是 CRF，别拿它和 x265 行比较。

### 4.3 summary JSON（`$summary`）

批次级：`runId`、起止时间、`elapsedSeconds`、输入输出根、编码参数（含 `rateControl`、`qualityTarget`、`maxShortEdge`、`stallTimeoutSeconds`、`verifyTimeoutSeconds`、`probeTimeoutSeconds`、`resumeFingerprint`）、`filesFound/success/failed/skipped`、字节汇总、**`verifiedFileCount`（清单与结构匹配数，不是"完整解码数"）**、`manifestMatchedFileCount`、`fullDecodeVerifiedFileCount`、`structureOnlyFileCount`、`unverifiedFileCount`、`validationBreakdown{fullDecode,structureOnly,unknown}`、`resolutionBreakdown`、**`thumbnailCreated` / `thumbnailReused` / `thumbnailFailed`**（V3.24.0：本批新生成 / 复用已有产物 / 尝试失败后按无封面发布）、`thumbnailMissing`（V3.24.0：复用的旧产物本身没有封面流的数量；逐文件只记 INFO，批次末尾汇总一条 WARN）、`report/log/events` 三个产物路径。

`fullDecodeVerifiedFileCount` 才是"这台机器真的把输出完整解码过一遍"的数量；`verifiedFileCount` 与它不相等是正常现象。

### 4.4 事件流（JSONL，`Write-Log`）

每行 `{ timestamp, runId, level, event, message, profile, encoder, crf, preset, …data }`（`data` 的键直接平铺到对象顶层）。排查时先按 `event` 过滤：`batch-start` → `batch-scan` → **`output-path-collision`**（批次被拒）→ `source-probe` → `file-start` → `file-skip*` / `validation-start` → `decode-verify-*` → `file-success` / `file-failed` → `file-finish` → `batch-finish`。

V3.10 新增/常用事件：`probe-timeout`（ffprobe 超时，本文件 `FAILED`）、`output-path-collision`（一对源文件映射到同一输出）、`file-skip-untracked-overwrite`（V3.29.16：源文件旁模式下无清单的同名产物，`-Overwrite` 也不覆盖）、`file-replace-untracked`（V3.29.17：显式给了 `-ReplaceUntracked`，这个无清单同名产物被替换，源文件不动）、`resume-geometry-probe-failed`（旧清单缺几何字段且重新探测失败，回落编码尺寸并告警）、`ambiguous-extensions-excluded`（开了 `-ExcludeAmbiguousExtensions`，扫描阶段跳过了 ts/mts/mpe，payload 带 `count` 与前 10 个 `sample`）、`file-success`/`file-skip` 的 `validationLevel` 字段。Benchmark 侧有 `benchmark-stalled`（定义在 `Benchmark-Profile.ps1`）。V3.25.15 起新增 `log-dir-fallback`：日志目录建不出来时退到 `%TEMP%\ffmpeg-batch-encoder-<engine>-logs-<runId>`，payload 带 requested/fallback/error。

V3.15 新增：`keep-awake-on` / `keep-awake-off`（防休眠请求与恢复）、`keep-awake-failed`（系统拒绝，批次仍会跑但可能被空闲睡眠挂起）、`file-skip-not-media`（ffprobe 判定不是媒体，`SKIPPED_NOT_MEDIA`）、`file-aborted`（Ctrl+C 中断本文件）、`batch-aborted`（批次被中断，补写的 summary 带 `aborted: true`）、`swallowed-exception`（原先裸 `catch {}` 吞掉的清理异常，DEBUG 级，payload 带 `context` / `error`）、`plan-decision`（`-Plan` 干跑的单文件决策：输出尺寸、类别、缩放表达式、音轨/字幕数）。

V3.15 续跑与稳定性追加：`file-skip-content-changed`（`hash` 口径判 stale 的 WARN，payload 带 `reason`）、`process-kill-timeout`（进程等待到上限后强杀，`context` 说明是哪一处等待）、`process-kill-unreaped`（强杀后 10 秒仍未退出，该文件按 `FAILED` 记账）、`mutex-abandoned-adopted`（图片侧接管被强杀实例留下的 abandoned 输出根互斥量）。

V3.24.0 封面事件：`thumbnail-created`（成功出图，payload 带 `thumbnailSource`、`width/height`、`thumbnailBytes`、`seekSeconds`、`mode`）、`thumbnail-failed`（WARN，按无封面发布，文件状态不变）、`thumbnail-skipped-no-source-cover`（`-Thumbnail source` 且源里没有封面，属正常结果）、`output-without-thumbnail`（INFO，旧清单没封面字段，本次请求了封面但只复用不重压；逐文件一条，批次末尾另有 `thumbnail-missing-summary` WARN 汇总，payload 带 `count`）、`thumbnail-params-changed`（WARN，封面指纹与清单不同，V3.24.0 只记录不重压）、`thumbnail-failed-existing`（WARN，清单记录上次失败，复用时不再自动重试）。
V3.29.112 只读标注事件：`hdr-detected`（INFO，每个 HDR 源一条，payload 带 `hdrKind`、`pixelFormat`、`transfer`、`primaries`、`masterDisplay`、`maxCll`、`hasMastering`、`hasContentLight`；SDR 不发）。

## 5. 状态与跳过原因

| Status | SkipReason | 触发步骤（§3） | 含义 |
|---|---|---|---|
| `SUCCESS` | — | 步 12 | 已发布并通过三级校验 |
| `SKIPPED_EXISTS` | `SOURCE_AND_ENCODING_MANIFEST_MATCH`（加 `-VerifyExistingDecode` 时为 `SOURCE_MANIFEST_AND_FULL_DECODE_MATCH`） | 步 3 | 源指纹 + 参数 + 结构全一致，零成本复用 |
| `SKIPPED_STALE_EXISTING` | `SOURCE_OR_ENCODING_SETTINGS_CHANGED` | 步 3 | 参数或源变了，需 `-Overwrite` |
| `SKIPPED_STALE_EXISTING` | `OUTPUT_MANIFEST_VERSION_REQUIRES_REVALIDATION` | 步 3 | 清单版本需重新验证 |
| `SKIPPED_STALE_EXISTING` | `MANIFEST_HAS_NO_SOURCE_SHA256` | 步 3 | V3.15：`hash` 口径下旧清单没有 `sourceSha256`，需 `-Overwrite`，或先跑一轮 `-ResumeFingerprint metadata`（sample 产物也落这一条，需 `-Overwrite` 或 `Repair-ResumeManifest.ps1` 补全量哈希） |
| `SKIPPED_STALE_EXISTING` | `MANIFEST_HAS_NO_SOURCE_SAMPLE_SHA256` | 步 3 | V3.29.147：`sample` 口径下清单既没有 `sourceSampleSha256` 也没有全量 `sourceSha256`（视频的 `metadata` 口径产物；图片 `metadata` 仍记全量 sha256 走全量复核，音频 `metadata` 无哈希在自身理由里写明），无法验证内容，需 `-Overwrite` |
| `SKIPPED_STALE_EXISTING` | `SOURCE_CONTENT_CHANGED_SAME_SIZE_SAME_MTIME` | 步 3 | V3.15：大小与 mtime 都没变但 SHA-256 变了，旧产物不可复用 |
| `SKIPPED_INVALID_EXISTING` | `OUTPUT_STRUCTURE_DOES_NOT_MATCH_PROVENANCE_SIDECAR` | 步 3 | 文件与清单对不上 |
| `SKIPPED_INVALID_EXISTING` | `EXISTING_OUTPUT_FULL_DECODE_FAILED` | 步 3 | 复核解码失败 |
| `SKIPPED_INVALID_EXISTING` | `EXISTING_OUTPUT_DECODE_VERIFY_TIMEOUT` | 步 3 | V3.9：复核解码超时 |
| `SKIPPED_INVALID_EXISTING` | `EXISTING_OUTPUT_IS_NOT_VALID_HEVC` | 步 2 | 目标文件不是合法 HEVC |
| `SKIPPED_INVALID_EXISTING` | `EXISTING_OUTPUT_UNREADABLE_OR_MANIFEST_INVALID: …` | 步 2 | 读不了或清单坏 |
| `SKIPPED_UNTRACKED_EXISTING` | `EXISTING_OUTPUT_HAS_NO_PROVENANCE_SIDECAR` | 步 3 | 有文件无清单，不认领；源文件旁模式下 `-Overwrite` 也不覆盖，只有 `-ReplaceUntracked` 才替换 |
| `SKIPPED_LOCKED` | `OUTPUT_IS_BEING_PROCESSED_BY_ANOTHER_INSTANCE` | 步 2 | 另一个实例在写同目录 |
| `SKIPPED_HDR` | `HDR_OR_DOLBY_VISION: …` | 步 6 | HDR/DV 隔离 |
| `SKIPPED_AMBIGUOUS_BT2020` | `BT2020_PRIMARIES_WITH_UNKNOWN_OR_UNSUPPORTED_TRANSFER` | 步 6 | BT.2020 标签不全 |
| `SKIPPED_AMF_10BIT` | `AMF_10BIT_PATH_NOT_ENABLED_IN_THIS_KIT` | 步 7 | AMF 不支持 10-bit 路径 |
| `SKIPPED_UNSUPPORTED_FORMAT` | `UNSUPPORTED_PIXEL_FORMAT_OR_CHROMA` | 步 7 | 4:2:2 / 4:4:4 / 12-bit |
| `SKIPPED_INTERLACED` | `INTERLACED_SOURCE: field_order=…` | 步 9 | 仅 `-InterlacePolicy skip` 时跳过；默认 auto 使用 bwdif |
| `SKIPPED_ESTIMATED_LOW_GAIN` | `SAMPLE_ESTIMATED_GAIN_BELOW_THRESHOLD: estimated=…% threshold=…%` | 步 8 之后（采样预估段） | V3.17.0：仅显式 `-SkipIfEstimatedGainBelowThreshold` 时，采样预告低于门槛就不启动完整编码 |
| `SKIPPED_NOT_SMALLER` | `GAIN_BELOW_THRESHOLD: source=… output=… gain=…% threshold=…%[ retries=N]` | 编码之后、全解码校验之前先判体积（不达标先按 `-LowGainRetries` 重试），最终在发布之前落状态 | V3.16.1：实测收益低于 `-MinGainPercent`（含变大），不发布、源文件字节不变；属保护性跳过，不进需处理状态；V3.29.11 起原因里带重试次数 |
| `SKIPPED_EXISTING_HEVC` | `SOURCE_ALREADY_HEVC_NO_SCALE` | 步 8 | V3.9：已是 HEVC 且无需缩放；V3.29.146 起排在 field_order/idet 探测之前 |
| `SKIPPED_NOT_MEDIA` | `not-media` | 步 4 | 扩展名像视频但 ffprobe 判定不是媒体；跳过不计失败 |
| `PLANNED` | `ENCODE_WITH_SCALE` / `ENCODE_AS_IS` | 步 8 之后 | `-Plan` 干跑：只出决策不编码；计入 skipped，不计失败 |
| `ABORTED` | `interrupted` | finally | Ctrl+C 中断本文件：未提交输出、临时文件已删；不是编码失败 |
| `FAILED` | — | 任意步 | 任何异常；`Error` 列给原因 |

行号故意不写：`Invoke-One` 每次改动都会移位，步骤号与 §3 表一一对应，比行号耐用。

V3.29.134：开启 `-OverlapVerify` 且满足 AMF 快编码条件时，编码结束先排空上一文件待校验槽位，再把本文件临时产物交给后台 runspace 校验并提前返回；下一文件编码结束后由 `Complete-PendingOverlap` join 并把结果注入 `Complete-OneVerify` 完成发布/收尾，最后一个文件或非 AMF 文件仍走同步路径；开启后 CSV/事件按收口顺序落盘（跳过/失败项可能先于前一个待校验文件）。

V3.20.0 现状：默认仍是 AMF 硬件编码 + CPU 解码/`scale`/`bwdif`；`-HardwareDecode d3d11va` 与 `-HardwareScale`（`vpp_amf`）已并入主管线但默认关闭——本机实测零拷贝与 GPU 缩放都慢于软解。需要 `bwdif` 的文件、h264/hevc/av1/vp9 之外的编码会逐文件退回软解（`hardware-decode-fallback`）。HDR10（PQ+BT.2020+10bit 4:2:0）直通 x265 Main10 并重写 mastering/CLL；HLG 与 Dolby Vision 仍保护性跳过。编码前 ETA 已扣除每次采样的启动开销，AMF 口径偏差约 +11%，x265 slow 仍偏乐观约 35%。

退出码：`0` 全成功，`1` 有失败或需处理项（`FAILED` / `SKIPPED_INVALID_EXISTING` / `SKIPPED_STALE_EXISTING` / `SKIPPED_UNTRACKED_EXISTING` 都计入；`ABORTED`、`SKIPPED_NOT_MEDIA` 及其他 `SKIPPED_*` 不计入），`2` 没找到输入视频（`batch-empty`）；路径/参数前置校验是直接抛异常终止，不走退出码。只有 `-ExitWithCode` 才真正 `exit`（例外：队列取消以 `90` 退出，见下）。正常结束还会 `return` 一个 `kind = "batch-summary"` 的结果对象（`runId`/`filesFound`/`success`/`failed`/`skipped`/`aborted`/`exitCode`/日志路径），`$global:FFmpegBatchExitCode` 仍然照常写，供旧调用方使用。
队列机器接口（V3.23.0，三引擎一致）：`-QueueJobId` 非空时激活 `-QueueProgressPath`（JSONL 追加写，每行 `stage`/`percent`/`fps`/`speed`/`etaSeconds`/`encoder`/`sourceBytes`/`outputBytes`/`timestampUtc`/`jobId`，`percent` 在整个批次内单调不减；stage 为 `probe`/`encode`/`verify`/`publish`/`completed`/`cancelled`）与 `-QueueResultPath`（结束时原子写一次 `{ exitCode, status, output, skipReason, manifestPath, validationLevel, jobId, runId }`，status 为 `completed`/`failed`/`cancelled`）。`-CancelFilePath` 指向的文件一旦出现，引擎在下一个文件边界或编码结束点停止：丢弃 `.partial.` 产物、源文件不动、以 `90` 退出并写 `cancelled`——`90` 不受 `-ExitWithCode` 闸门控制。`QueueJobId` 为空时四个参数全部失效，CLI 行为与 V3.22.1 完全一致。progress/result 目录写不进去只记 `queue-progress-write-failed`/`queue-result-write-failed` WARN 事件，不影响真实退出码。

两条与状态正交的信息：

- `ValidationLevel`（`FULL_DECODE` / `STRUCTURE_ONLY` / `UNKNOWN`）与 `Status` 是两条轴：`SUCCESS`、`SKIPPED_EXISTS` 都可能是 `STRUCTURE_ONLY`（用了 `-NoDecodeVerify`）或 `UNKNOWN`（旧清单）。判定归档质量要看这条轴，不要只看 `Status`。
- 输出碰撞不是某个文件的状态，而是**整批不进循环**：`Assert-NoOutputCollision` 抛异常后，每个冲突源文件各写一条 `output-path-collision`，报告与汇总都不产生，退出码非 0。

音频引擎（`Compress-Audio.ps1`，V3.23.0）使用独立状态枚举，不与上表混用：`PLANNED`（`-WhatIf` 计划模式，只出计划行不出产物）、`COMPLETED`（编码→验证→门槛→原子发布→sidecar 完成）、`SKIPPED_ALREADY_OPTIMAL`（archive 遇裸 `.flac`，或 preserve 预设——只探测不产出）、`SKIPPED_ALREADY_LOSSY`（有损源，绝无有损→有损）、`SKIPPED_UNSUPPORTED`（DSD 或 ffprobe 读不了，Reason 列带原因）、`SKIPPED_LOW_GAIN`（仅 archive：收益低于 `-AudioMinGainPercent` 或输出变大 `LargerThanSource=True`，不发布）、`SKIPPED_EXISTS`（sidecar 匹配复用）、`SKIPPED_UNTRACKED_EXISTING`（有产物无 sidecar，不覆盖，需 `-Overwrite`）、`SKIPPED_STALE_EXISTING`（sidecar 不匹配，需 `-Overwrite`）、`FAILED`（探测异常或编码失败，如多音频轨无法归档 FLAC 单轨容器）。编码参数：FLAC `-compression_level 8`、AAC `-b:a 192k`、Opus `-b:a 96k`；无损验证 framemd5 逐流比对，有损验证解码无错（`validationLevel=FULL_DECODE`）。
外部进程一律走 `Invoke-AudioNative`（V3.25.13；V3.29.8 起捕获与强杀委托 `Invoke-CapturedNative`，只保留 `-Stage`/取消轮询与"杀不掉就抛"的口径）：探测、编码、framemd5、全解码四处都有超时，
配置为 `-ProbeTimeoutSeconds`（默认 120）/`-EncodeTimeoutSeconds`（默认 -1=时长×6）/`-VerifyTimeoutSeconds`（默认 -1=时长×3），
超时与取消都强杀进程树，卡死不再等于整批停住。
FLAC 无损验证（V3.25.14）改成 `Test-AudioMd5Equal`：两个 ffmpeg 逐帧读 `framemd5`、一次只持有一行，
第一帧不一致就收工并杀两个进程；比对前两侧都加 `-af asetnsamples=n=4096:p=1` 统一分帧
（WAV 解码 4096 样本/帧、FLAC 按编码块默认 1024，不统一会把同内容判成不一致）。
帧数不同（多帧/缺帧）同样算失败；0 帧也算失败，不能"空输出=无损"。

## 6. 参数落点

| 参数 | 校验 | 生效点 | 进清单 | 进 CSV/summary |
|---|---|---|---|---|
| `-InputPath` / `-OutputPath` / `-OutputMode` | `OutputMode=external` 默认保持外部目录；`source` 输出到每个源文件同目录，且不允许同时指定 `-OutputPath` | 路径解析、`Get-OutputTarget`、碰撞预检 | 否 | summary、CSV、事件 |
| `-ManifestDirectory` | 目录，默认空（V3.29.14） | 空 = 清单仍写 `<产物>.ffmpeg-batch.json`；给定时清单集中到该目录，文件名 = 产物名 + 产物绝对路径哈希，读取、写入与产物排除扫描都走同一落点，续跑仍能按路径找回；队列在视频批次 + `OutputMode=source` 时传 `<日志目录>\manifests`（音频/图片脚本没有该参数，不传） | `Get-ManifestFilePath`、`Get-OutputTarget`、`Get-VideoFiles` | 否 | `manifestPath` 记录实际路径 |
| `-InputListPath`（V3.25.0 视频/音频，V3.25.1 图片） | 与 `-InputPath` 互斥：两者必须且只能给一个（同时给或都不给都在启动即抛错）；UTF-8 文本、一行一个文件路径，空行与 `#` 开头行忽略、条目去重，缺失或扩展名不符的条目跳过并记一条 WARN `input-list-entries-skipped`；条目跨盘且非 `-OutputMode source` 时抛错 | 列表装载（视频在 `Test-VideoFileName` 定义之后、音频在 `Test-AudioCandidate` 定义之后、图片在装载 `$script:InputSpecs`（`Compress-Image.ps1` 的"输入规格"段）之前）、`Get-CommonAncestorDir` 求所有条目的公共父目录作镜像根；列表模式不扫描目录，故跳过「输出目录不能位于输入目录之内」检查；图片列表模式整批共用一个镜像根、`Label` 留空、按相对根路径落盘（`100\IMG_0001.jpg` → `out\100\IMG_0001.jpg`），并跳过 `.optimized.` 产物 | 否 | 队列 result JSON 的 `files[]`（`Get-QueueFileResults`：path/status/output/skipReason/validationLevel，与 CSV 报表同源；V3.28.1 起 `-Plan` 模式再加 plannedEncoder/sourceBytes/durationSeconds/pixelFormat/resolutionClass，供队列预检直接汇总） |
| `-MirrorRoot`（V3.25.1，视频/音频/图片） | 只在 `-InputListPath` 下有效（配合 `-InputPath` 或都不给列表都抛错，措辞「-MirrorRoot 只在 -InputListPath 下生效」）；必须是绝对路径，且必须是列表里每个条目的父目录或更上层，越界条目在启动时报错并列出前 3 个 | 取代 `Get-CommonAncestorDir` 的自动求根，作为整批的镜像根 → `Get-RelativeFilePath` → `Get-OutputTarget` / `Get-ImageOutputTarget`；同一个文件无论和谁分到一组，落到同一个产物路径（队列分块派发靠它保证布局稳定） | 否 | 不写入；产物路径体现在 CSV `Output`、summary、`files[].output` |
| `-Encoder` | 默认 `auto`：支持的 SDR 8-bit 4:2:0 优先 AMF；其他已支持路径按能力回退 x265；显式 `x265`/`amf-hevc` 可固定 | 逐文件编码器路由与 AMF 初始化回退 | 是（编码参数签名） | CSV、summary、batch-start、事件 |
| `-EstimateSampleSeconds` | 默认 8 秒；0 关闭编码前试样估时 | 正式编码前试编码，并在主编码进度中持续修正 ETA | 否 | CSV 估时字段、`encode-time-estimate` 事件 |
| `-AmfRateControl` / `-AmfQuality` / `-AmfQpI` / `-AmfQpP` / `-AmfVbaq` / `-AmfPreAnalysis` | `cqp`（默认）/`qvbr`；`balanced`（默认）/`speed`/`quality`；QP 24/26（`ValidateRange(0,51)`；movie 档由引擎映射为 22/24）；两个开关在本机是空操作 | `New-FfmpegArgs` 的 AMF 分支 → `-rc`/`-qp_i`/`-qp_p`/`-quality` | 是（`encoderParamHash`） | CSV `RateControl`/`QpI`/`QpP`、`batch-start` |
| `-ThermalMaxC` / `-ThermalResumeC` / `-ThermalPollSeconds` / `-ThermalMaxWaitMinutes` / `-ThermalProbeCommand` / `-ThermalProbeArguments` / `-ThermalJsonField` / `-ThermalRequireSensor` | 默认全关（`ThermalMaxC=0`）；回差默认 MaxC-8；字段默认 `hotspot_c,cpu_c` | `Wait-ThermalHeadroom`：只在文件之间暂停/恢复/停机 | 否 | summary `thermalHalted`、`thermal-pause`/`thermal-resume` 事件 |
| `-ThermalWatchdog` / `-ThermalWatchdogPollSeconds` / `-ThermalWatchdogMaxPauseSeconds`（V3.29.96） | 默认关；采样 `ValidateRange(1,600)` 默认 30 秒；挂起上限 `ValidateRange(5,86400)` 默认 600 秒；`-ThermalWatchdog` 必须有 `-ThermalMaxC > 0` | `Invoke-FfmpegWithProgress` 的编码循环：每 N 秒 `Get-ThermalReading`，≥`ThermalMaxC` 用 `NtSuspendProcess` 冻住 ffmpeg、<`ThermalResumeC` 用 `NtResumeProcess` 恢复，挂起超过上限才 `Kill` 并抛异常（不走非零退出码，避免触发 AMF→x265 回退）；挂起期间每个 tick 重置停摆计时器 | 否 | summary `thermalWatchdog`/`thermalWatchdogPollSeconds`/`thermalWatchdogMaxPauseSeconds`/`thermalEncodePauseCount`/`thermalEncodeAbortCount`、事件 `thermal-encode-watchdog-armed`/`thermal-encode-pause`/`thermal-encode-resume`/`thermal-encode-abort`/`thermal-encode-suspend-failed`/`thermal-encode-sensor-missing(-halt)` |
| `-GpuUtilObserve` / `-GpuUtilWatchdog` / `-GpuUtilMaxPercent` / `-GpuUtilPollSeconds` / `-GpuUtilDutyOffSeconds` / `-GpuUtilDutyOnSeconds`（V3.29.99） | 两个开关默认关；阈值 `ValidateRange(50,100)` 默认 90；采样 `ValidateRange(15,600)` 默认 30 秒；占空 `ValidateRange(5,600)`，停 20 / 跑 40 秒 | `Get-GpuVideoEncodePercent` 经 `Get-GpuEngineAggregate` 只取本进程 `videoencode`/`video` 占用（无实例=0，不是读不到）；`Get-GpuUtilVerdict` 纯判定：≥阈值且连续两拍 high、≤阈值-10 clear、其余 hold；越线且开了 `-GpuUtilWatchdog` 才 `NtSuspendProcess` 挂起占空，节流期间同样重置停摆计时器，`finally` 里解冻；V3.29.121 起恢复失败不再当成"已恢复"：`Get-GpuSuspendResumeAction` 纯函数决定 retry/abort/exited，retry 保持挂起状态并每 2 秒重试（最多 5 次），用尽则终止该文件并留 `gpu-util-resume-abort` 诊断 | 否 | summary `gpuUtilObserve`/`gpuUtilWatchdog`/`gpuUtilMaxPercent`/`gpuUtilPollSeconds`/`gpuUtilHighCount`/`gpuUtilPauseCount`/`gpuUtilSampleCount`/`gpuUtilDownshift`/`gpuUtilDownshiftSteps`/`gpuUtilDownshiftCount`、事件 `gpu-util-watchdog-armed`/`gpu-util-high`/`gpu-util-pause`/`gpu-util-duty-resume`/`gpu-util-resume-retry`/`gpu-util-resume-abort`/`gpu-util-resume-process-exited`/`gpu-util-suspend-failed`/`gpu-util-unavailable`/`gpu-util-downshift` |
| `-GpuUtilDownshift` / `-GpuUtilDownshiftAfterFiles` / `-GpuUtilDownshiftQpStep` / `-GpuUtilDownshiftCrfStep` / `-GpuUtilDownshiftMaxSteps`（V3.29.103） | 降档默认关；`AfterFiles` `ValidateRange(1,20)` 默认 2，`QpStep`/`CrfStep` `ValidateRange(1,8)` 默认 4 / 2，`MaxSteps` `ValidateRange(1,4)` 默认 2 | 开关打开时 `Invoke-One` 在每个文件开头用 `Get-GpuDownshiftUpdate` 按"上一个文件的越线次数差"推进状态机（连续 AfterFiles 个文件越线才降一档，不越线清零但不回收已降档），在 `$currentEncoderParamHash` 之前把偏移加到 `$AmfQpI`/`$AmfQpP`/`$CRF`（局部变量，不回写脚本级基线），越线降档写事件 `gpu-util-downshift`；只开降档而没开 `-GpuUtilObserve`/`-GpuUtilWatchdog` 启动即 throw | 否 | summary `gpuUtilDownshift`/`gpuUtilDownshiftSteps`/`gpuUtilDownshiftCount`、事件 `gpu-util-downshift` |
| `-EstimateSamplePoints` | 默认 3（10%/50%/90% 取中位数；10 分钟以下短片引擎自动降为 1 点）；媒体预算为片长 15%，上限 5；采样成本超过本片预计编码耗时一半时提前收手 | `Get-EstimateSampleOffsets` 决定取样位置，`Invoke-FfmpegSampleEstimate` 逐点 `-ss` 试编码并扣除 `Measure-EstimateStartupOverhead` 量出的启动开销，`Test-EstimateSampleCostBudget` 决定是否再采一点，`Get-MedianValue` 汇总体积与倍速 | 否 | `encode-time-estimate` 的 `samplePoints`/`sampleOffsetsPercent`/`sampleSpeeds`/`sampleOverheadSeconds`/`sampleStoppedEarly`/`sampleBasis`/`shortClipCapped`/`throughputSource` |
| `-InterlacePolicy` | `auto` 默认；`skip` 保留旧保护性跳过 | 声明隔行源默认加入 bwdif | 是（处理参数签名） | CSV、事件 |
| `-InterlaceProbeSeconds` | `ValidateRange(0,10)`，默认 2；0 关闭探测（unknown 场序退回直接按逐行并告警） | unknown 场序分支：三点各取一窗跑 `idet`，隔行帧占比 ≥0.2 判隔行并按 TFF/BFF 比例定场序（`tt`/`bb`/`tb`），总帧 <20 判证据不足按逐行 | 否 | `interlace-probe-interlaced`/`-progressive`/`-failed` 关键行、`interlace-deinterlace-enabled` 的 `detectedBy` |
| `-Thumbnail` / `-ThumbnailPercent` / `-ThumbnailMaxEdge` / `-ThumbnailQuality`（V3.24.0） | `auto`（默认；`none` 恢复 V3.23 输出）/`frame`/`source`；百分比 `ValidateRange(0,95)` 默认 10；长边 `ValidateRange(160,1920)` 默认 640；质量 `ValidateRange(2,31)` 默认 4 | `Export-SourceCover`（源封面规范化到 mjpeg）与 `New-ThumbnailImage`（取帧，HDR 走 zscale+tonemap）生成 `<temp>.cover.jpg`，`New-FfmpegArgs` 追加第二输入、`-c:v:1 copy -disposition:v:1 attached_pic`，主视频参数一律限域到 `:v:0`；`Test-OutputMatchesPlan` 断言封面流；取流只走 `Get-PrimaryVideoStream`/`Get-CoverStream` | **是 `thumbnailParamHash`，不是 `encoderParamHash`**（改封面不得触发重压） | 清单 `thumbnailMode`/`thumbnailSource`/`thumbnailStatus`/`thumbnailWidth`/`thumbnailHeight`/`thumbnailBytes`/`thumbnailParamHash`/`outputVideoStreamCount`、CSV `ThumbnailMode`/`ThumbnailSource`/`ThumbnailBytes`、summary `thumbnailCreated`/`thumbnailReused`/`thumbnailFailed`、事件 `thumbnail-created`/`thumbnail-failed`/`thumbnail-params-changed` |
| `-HardwareDecode` | `off`（默认）/`d3d11va`；本机实测硬解更慢，故默认关 | `New-FfmpegArgs` 在 `-i` 之前插 `-hwaccel d3d11va`；AMF 路径再加 `-hwaccel_output_format d3d11` 并令 `-pix_fmt d3d11`；带 bwdif 或非 h264/hevc/av1/vp9 源按文件退回软解（`hardware-decode-fallback`） | 否 | 关键行 `hardware-decode-enabled`、`batch-start` 的 `hardwareDecode` |
| `-HardwareScale` | switch；必须同时 `-HardwareDecode d3d11va`，且不能配 `-Encoder x265`（启动即抛错） | AMF 路径把缩放滤镜换成 `vpp_amf=w=..:h=..`（全 GPU，且不再写 `-pix_fmt`）；x265 路径忽略此开关、仍用 CPU Lanczos | 否 | 关键行 `hardware-decode-enabled` 的 `hardwareScale` |
| `-AudioFallback`（V3.29.2，P-001） | `off`（默认）/`reencode`；只影响"全解码失败且判定为复制音频流不可解"这一种情况；off 时产物、事件与命令行都与之前一致 | `Test-OutputMatchesPlan` 解码校验段：先单独严格解码产物视频流、再解音频流，音频失败再解源音频，判 `source`/`output`；reencode 时视频复制、音频重编码 AAC 128k 后重解两条流并重 probe | 否 | CSV 末尾追加 `DecodeDefect`/`AudioFallbackUsed`；事件 `decode-verify-failed`、`decode-audio-fallback-ok` |
| `-NoColor` | switch，默认关；另外输出被重定向（`[Console]::IsOutputRedirected`）时也自动关闭 | `Write-Log` 控制台着色（`$script:UseAnsi`/`$script:ToneColor`），关键行加 `◆` 与 `key=$true` | 否 | 日志、JSONL |
| `-LogDirectory`（V3.25.15；音频侧叫 `LogDir`，两个名字互为别名） | 留空 = `%LOCALAPPDATA%\FFmpegBatchEncoder\logs\<video|image|audio>\<runId>`；显式值原样使用（队列传 `<队列日志根>\jobs\<jobId>`）；`-Plan` / `-WhatIf` 走 `%TEMP%`；目录建不出来降级 `%TEMP%\ffmpeg-batch-encoder-<engine>-logs-<runId>`（**降级不影响清单落点**，清单仍走 `-ManifestDirectory` / 产物旁 sidecar） | 参数解析之后、`$script:RunId` 确定之后解析日志目录；`batch-*.log`、`events-*.jsonl`、`report-*.csv`、`summary-*.json`、ffmpeg/vips 诊断日志全部落在该目录，输出目录不再生成 `_logs`；降级判定必须核验目录真的建出来了（V3.29.60：`New-Item -Force` 在建不出来时不报错，音频曾因此不降级） | 否 | 视频 summary 与关键行带 `logDir`；降级时三引擎都写 `log-dir-fallback` 事件 |
| `-Profile` / `-Encoder` / `-CRF` / `-Preset` | 内置表 / ValidateSet / `ValidateRange(0,51)`（0=用 profile 值） | 参数装配段 | 是 | 是 |
| `-MaxHeight` | `[ValidateSet(0,720,1080,1440,2160)]`（绑定期即拒绝其他值） | 分辨率决策 | 是（`maxHeight`） | 是 |
| `-MaxShortEdge` | 同上；与 `-MaxHeight` 互斥（互相冲突时抛错） | 分辨率决策 | 是（`maxShortEdge`） | 是 |
| `-SkipExistingHEVC` | switch | 分辨率决策之后 | 否 | 否 |
| `-Plan` | switch | 分辨率决策之后、磁盘预检之前：打印决策并 `return`，不建临时文件、不调 ffmpeg | 否 | 否（summary `plan`、事件 `plan-decision`） |
| `-ExcludeAmbiguousExtensions` | switch，默认关 | 扫描（`Get-VideoFiles`）：排除 ts/mts/mpe；显式单文件不走该过滤 | 否 | 事件 `ambiguous-extensions-excluded` |
| `-X265Pools` / `-X265FrameThreads` | `ValidateRange(1,32)` / `(1,16)` | `-x265-params`，并入 `encoderParamHash` | 是 | 是 |
| `-DecoderThreads` / `-FilterThreads` | `ValidateRange(-1,64)`，默认 -1=自动（V3.29.130 起由 `Get-VideoThreadBudgetPlan` 从同一预算推导：解码 + 滤镜 ≤ 核数 − `X265Pools` − 1，下限 4、上限 16，解码 60% / 滤镜余量，各自钳在 2..8；16 核且 pools=8 时 = 解码 4 / 滤镜 3），0=交给 FFmpeg（全部逻辑核），>0=固定 | `-threads`（`-i` 之前）/ `-filter_threads`（滤镜图之前）；不进 `encoderParamHash`；队列用 `BatchSettings.DecoderThreads/FilterThreads` 透传 | 否 | summary、`batch-start`（双侧自动标注「自动:预算N=d+f」；单侧自动标注「自动:预算N，仅解码=…/仅滤镜=…；另一侧为显式值」） |
| `-VerifyThreads`（V3.29.130） | `ValidateRange(-1,64)`，默认 -1=自动（`max(2, min(4, ceil(核数/4)))`，16 核 = 4），0=交给 FFmpeg（全部逻辑核），>0=固定 | 所有 decode-only 验证命令的 `-threads`（`-i` 之前，经 `Get-DecodeVerifyThreadArgs` 构造）：`VideoVerify.ps1` 新产物完整解码 / `-VerifyExistingDecode`、`VideoProbe.ps1` `Test-StrictDecode`（失败归因、音频兜底复核）、`VideoThumbnail.ps1` 封面解码；验证在编码进程退出后才跑，与编码阶段互斥、不占编码期预算；不进 `encoderParamHash`；队列未单独透传（引擎默认自动） | 否 | summary、清单 `verifyThreads`、`decode-verify-start` / `existing-decode-verify-start` 事件（`verifyThreads`） |
| `-OverlapVerify`（V3.29.134） | switch，默认关 | 编码/校验重叠流水线：仅显式开启 + 实际编码器 `amf-hevc` + 完整解码验证 + 非末文件时，编码结束后启动后台 runspace 校验并继续编码下一个文件；单待校验槽位，上一文件在下一文件编码结束后 join/发布，入口在跳过/失败提前返回与批次末尾补收口；x265/CPU、回退 x265、`-NoDecodeVerify`、末文件仍同步；输出/清单/CSV 列不变 | 否 | `overlap-verify-start` / `overlap-verify-joined` 事件；`validation-timing` 标「重叠异步」 |
| `-IncludeHevcNamedSources` | switch，默认关；只在 `-OutputMode source` 有意义 | `Get-VideoFiles` 的名字过滤：真实源若确实叫 `*.hevc.mp4` 需显式包含 | 否 | 关键行「已排除 N 个本工具产物或残留文件」 |
| `-SkipIfEstimatedGainBelowThreshold` | switch，默认关 | 采样预估之后、完整编码之前：预估收益不足就跳过并写 `SKIPPED_ESTIMATED_LOW_GAIN` | 否 | `preflight-low-gain-risk`、`file-skipped-estimated-low-gain` |
| `-ProgressRefreshSeconds` | `ValidateRange(1,60)` | 进度刷新；同时决定看门狗下限 | 否 | 否 |
| `-StallTimeoutSeconds` | `ValidateRange(0,86400)`，须为 0 或 ≥3×`ProgressRefreshSeconds` | `Invoke-FfmpegWithProgress` 内的看门狗判定 | 否 | summary + `batch-start` |
| `-ProbeTimeoutSeconds` | `ValidateRange(0,86400)`，默认 120 | `Get-Probe` → `Invoke-LoggedNative -TimeoutSeconds` | 否 | summary + `batch-start` + `probe-timeout` 事件 |
| `-VerifyTimeoutSeconds` | `ValidateRange(-1,86400)`，默认 -1=按时长自动（`max(120, 时长×1.5)`），0=关闭，>0=固定 | 既有复核、新输出全解码 | 否 | summary + 事件 |
| `-VerifyExistingDecode` | switch | 既有输出复核段 | 否 | summary 字段 `verifyExistingDecode` |
| `-Overwrite` / `-KeepFailedTemp` | switch | 四态判定 / 失败清理；**不绕过输出碰撞预检** | 否 | 否 |
| `-ReplaceUntracked`（V3.29.17） | switch | 源目录输出下替换"没有本工具清单的同名产物"（`-Overwrite` 只覆盖有清单的产物，这是唯一放行口）；外部输出下给 `Write-Warning` 后按未指定处理；替换走临时文件 + `File.Replace`（失败回退带备份的覆盖移动并回滚），替换后照常写回来源清单 | 否 | 是（事件 `file-replace-untracked`） |
| `-MinGainPercent` | `ValidateRange(0,100)`，默认 5；显式 0 关闭（**与图片侧默认 3 不同**） | 编码结束之后、全解码校验之前先按真实体积判一次：不达标且 `-LowGainRetries` 还有额度就先重试；重试用尽仍不达标（或关闭重试）才在发布之前落 `SKIPPED_NOT_SMALLER`，不发布临时输出 | 否 | 是（CSV、summary、batch-start、`file-skipped-low-gain`） |
| `-LowGainRetries`（V3.29.11） | `ValidateRange(0,3)`，默认 2；0 = 关闭（V3.29.10 及以前的行为：完整编码 + 全解码校验跑完才发现不达标，然后整份丢弃） | 编码结束、全解码校验之前：实测收益不足就换更激进的参数再编一次——AMF cqp 的 QP +4（上限 40/42）、x265 的 CRF +3（上限 40）；重试产物写 `<无扩展名>.retryN<原扩展名>`（**必须保留原扩展名**，否则 ffmpeg 认不出输出格式），只有真的更小才替换当前产物；重试失败 / 输出盘空间不够 / 参数到顶 / 队列取消都放弃并保留原产物，照常按门槛判定；`finally` 无条件清理 `.retry*` | 否 | 是（`batch-start` 的 `lowGainRetries`、保护策略行、跳过原因追加 `retries=N`、事件 `low-gain-retry`/`-adopted`/`-failed`/`-no-gain`/`-exhausted`/`-unsupported`/`-no-space`） |
| `-CoverPolicy`（V3.29.11） | `keep`（默认，保留原有）/`overwrite`；只在 `-Thumbnail auto` 下生效，`overwrite` 等价把有效模式改成 `frame`（源有封面也抽帧替换） | 有效模式落 `$effectiveThumbnail`，贯穿指纹、既有产物判定、清单 `thumbnailMode`、封面决策与日志；`Get-ThumbnailParamSignature` 的签名与实现不变（与 `Add-VideoThumbnail.ps1` 的副本对齐） | 否（`thumbnailParamHash` 口径不变，改封面策略不触发重压） | 是（封面日志 `来源=`/`封面策略=`、`thumbnail-created` 的 `coverPolicy`/`sourceHadCover`、保护策略行、`batch-start`） |
| `-ResumeFingerprint` | `ValidateSet(metadata, sample, hash)`，默认 `hash` | 续跑源指纹口径：`hash` 比对 `sourceSha256`，`sample`（V3.29.147）比对 `sourceSampleSha256`（头/中/尾各 1 MiB 抽样，清单只有全量哈希时退回全量复核），`metadata` 退回只信大小+mtime | 是（`fingerprintMode`） | 是（CSV `FingerprintMode`、summary `resumeFingerprint`、`batch-start` 事件） |
| `-Recursive` / `-NoProgress` / `-NoDecodeVerify` | switch | 扫描 / 进度 / 结构校验（`NoDecodeVerify` 决定清单的 `fullDecodeVerified`） | `NoDecodeVerify` 结果进清单 | 是（`ValidationLevel`） |
| `-ExitWithCode` | switch | 末尾 `exit`；默认只写 `$global:FFmpegBatchExitCode` | 否 | 否 |
| `-QueueJobId` / `-QueueProgressPath` / `-QueueResultPath` / `-CancelFilePath` | string，默认空 | 队列机器接口（V3.23.0）：`QueueJobId` 非空才激活其余三个；progress JSONL 追加写（`Write-QueueProgress`，`probe`/`encode`/`verify`/`publish`/`completed`/`cancelled` 阶段，percent 批次内单调不减）、result JSON 结束时原子写一次（`Write-QueueResult`）、`CancelFilePath` 出现即在下一个检查点以 `90` 退出 | 否 | 否（progress/result 写失败只记 WARN 事件） |

`-CRF` 对 x265 是 CRF；AMF CQP 使用独立的 `-AmfQpI`/`-AmfQpP`（参数默认 24/26；V3.29.24 起引擎内按 profile 映射，movie=22/24，调用方显式传值优先），不能将 AMF QP 与 x265 CRF 视为等价质量刻度。AMF `-quality` 由 `-AmfQuality` 控制。profile 的 CRF/x265 参数同时存在于主脚本 `$script:Profiles`、`Benchmark-Profile.ps1` 的 `$profiles` 与 `profiles.json`，改一处就要跑 `Test-Profile-Consistency.ps1`。

## 7. 测试地图

| 测试 | 覆盖 | 触发条件 |
|---|---|---|
| `Test-Environment.ps1` | ffmpeg/ffprobe 可用、libx265、hevc_amf（可选）、`-progress pipe:1` | 装完先跑 |
| `Test-Regression.ps1`（14 步） | 生成 720p/1080p/1440p/4K/竖屏 4K/4K HEVC/非方形 SAR/10-bit SDR/BT.2020/未知 transfer/HDR/gamma 2.2/SAR 2:1 样片；覆盖缩放、色彩识别与透传、Main10、断点续跑、跳过分类、CSV BOM、参数哈希、竖屏短边、HEVC 缩放顺序、参数互斥、续跑显示几何与首次一致、旧清单缺几何字段重探测、`-NoDecodeVerify` 的 `STRUCTURE_ONLY` 口径、`demo.mp4`×`demo。mp4` 碰撞整批拒绝（含 `-Overwrite`）、AMF 行 `RateControl=CQP` 且 QpI/QpP 与编码参数一致、Profile 三处一致 | 每次改代码 |
| `Test-Audio-Subtitles-Rotation.ps1` | 多音轨直通 / ALAC / AAC 回退、字幕转换、旋转 90° 尺寸 | 改音频/字幕/几何 |
| `Test-Filename-Punctuation.ps1` | 中文、空格、`[]`、全角标点路径与输出结构（11 个文件） | 改路径处理 |
| `Test-Stall-Watchdog.ps1` | 构建永久挂起的 ffmpeg 桩，验证阈值校验、约 3 秒杀进程、`FAILED`/事件、进程清理 | 改 `Invoke-FfmpegWithProgress` |
| `Test-Stderr-Streaming.ps1` | 构建写完一行 stderr 就挂起的 ffmpeg 桩，从外部强杀整棵 pwsh 进程树后断言 ffmpeg 日志仍含那行 stderr | 改 `Invoke-FfmpegWithProgress` 的 stderr 落盘 |
| `Test-Source-Hash-Background.ps1` | 样片稀疏扩展到 4 GB + 一启动就挂起的 ffmpeg 桩，断言 ffmpeg 启动后源文件仍被引擎占用（编码前哈希与编码并行）；V3.29.146 起追加直测 FbeNative.Hash 取消（8 GB 稀疏文件 Cancel 后 5 秒内 Canceled、同步重载不变）与失败收口集成（桩 exit 1 → 记 `source-hash-cancel-requested`、无 `source-hash-abandoned`、退出码 1） | 改编码前源哈希的调度、原生哈希的取消接口或 `Invoke-OneEpilogue` 的哈希收口 |
| `Test-Verify-Timeout.ps1`（V3.9） | 构建"只把 `-f null` 挂起、其余转发真实 FFmpeg"的桩，验证约 5 秒超时、`FAILED`、`decode-verify-timeout`、输出未发布、无残留 | 改 `Invoke-LoggedNative` / 校验段 |
| `Test-Watchdog-Cancel-Lock.ps1`（V3.29.131，V3.29.132 复审后 48 项） | 性能评审复核回归（自建 FFmpeg 桩）：慢进度桩 + 探针计数验证看门狗按时间片采样不被进度行饿死、`-Quiet` 也武装、读循环 `Wait(250)` 结构；挂起解码校验/既有产物验证/预估采样 + 队列取消 0.5 秒内收口、退出码 90、`result.json=cancelled`、CSV ABORTED、不误记 `decode-verify-failed`、无 `encode-time-estimate`、无残留；源文件读锁阻止压制期间写入并记 `source-lock-acquired`/`publish-source-rehash-skipped`、源已被写占用时记 `source-lock-unavailable` 并按既有语义 `FAILED`、退出后源文件可写 | 改 `Invoke-FfmpegWithProgress` 读循环/采样、`Test-OutputMatchesPlan` / `Test-ExistingOutput` 取消返回、`Invoke-One` 的源文件锁或发布前复核 |
| `Test-Benchmark-Profile.ps1` | 基准脚本的旋转/SAR 几何、限高、样片长度、帧数统计、4:2:2 安全拒绝 | 改 `Benchmark-Profile.ps1` |
| `Test-Probe-Timeout.ps1`（V3.10） | 编译一个永不返回的 `ffprobe` 桩，验证 `-ProbeTimeoutSeconds 3` 时每文件 `FAILED` + `probe-timeout`、无输出、无残留进程 | 改 `Get-Probe` / `Invoke-LoggedNative` |
| `Test-Benchmark-Stall.ps1`（V3.10） | `ffmpeg` 桩只打一行进度后挂起，验证阈值校验、约 3 秒终止、`benchmark-stalled`、无 `bench-*.mp4` 残留、无残留进程 | 改 `Benchmark-Profile.ps1` 的进度读取 |
| `Test-Resume-Fingerprint.ps1`（V3.15，V3.29.147 扩为 38 项） | 视频：同大小同 mtime 翻转内容必须 `SKIPPED_STALE_EXISTING`、清单含 64 位 `sourceSha256`、`metadata` 口径复用并写 `FingerprintMode`、旧清单判 `MANIFEST_HAS_NO_SOURCE_SHA256`；V3.29.147：`sample` 首轮/清单字段（`sourceSampleSha256` 有值、`sourceSha256` 空）/持源读锁并跳过发布前抽样复核事件/续跑复用/同大小同 mtime 篡改 stale/切回 hash 判 `MANIFEST_HAS_NO_SOURCE_SHA256`、hash 清单在 sample 口径下未改动复用与篡改 stale；图片：同场景 stale 且理由写明"只有 SHA-256 不同"、`sample` 三项与 hash 清单兼容、处理期源读锁事件（`source-lock-acquired` + `publish-source-rehash-skipped`）、只读占用不挡锁、读锁阻止外部写入、图片 `metadata` 清单记全量 sha256 并在 sample/hash 口径下退回全量复核复用、旧清单无 `lastWriteUtcTicks` 仍复用 | 改续跑判定 |
| `Test-Stability-Bounds.ps1`（V3.15） | 视频空目录不留悬空休眠请求、正常批次 `keep-awake-on/off` 成对；图片空目录后同根批次不 `SKIPPED_LOCKED`、强杀后接管 abandoned 互斥量并记 `mutex-abandoned-adopted`；`-RequireCompleteFile` 放行有效 JPEG/PNG/WebP、拦下截断 JPEG/PNG；两脚本静态无无界 `WaitForExit()` | 改互斥量/休眠/进程等待/完整性门禁 |
| `Test-Manifest-Migration.ps1`（V3.15.1） | 旧清单补写：`-WhatIf` 不落盘、补写后 hash 续跑真复用（产物 mtime 不变）、二次运行幂等、源变大 / mtime 变化 / 哈希不符全部拒绝且清单逐字节未变、图片侧同流程 | 改补写工具或清单指纹字段 |
| `Test-ConvertTo-UtcTicks.ps1`（V3.15.1） | 图片续跑时间戳解析单测（AST 抽取 `ConvertTo-UtcTicks`）：`null`→-1、ISO 串、DateTime、整数 ticks、空白串 | 改 `ConvertTo-UtcTicks` |
| `Test-Publish-Atomically.ps1`（V3.29.19 / V3.29.48 / V3.29.121 / V3.29.139 起 20 项） | `Publish-FileAtomically` 单测（视频/音频共用，直接点源 `lib\Fbe.Common.ps1`）：目标不存在直接移动、未授权覆盖拒绝、NTFS 原子替换、`-ForceFallback` 走备份回退、源被独占导致移动失败时回滚旧文件、目标被独占导致备份失败时旧文件原地不动、源缺失拒绝、跨卷覆盖与跨卷新建（`.fbe-stage-<目标哈希>-*` 先复制后改名；单卷机器 SKIP）；清单事务三件套（`Backup-ManifestBeforePublish` / `Restore-ManifestBackup` / `Complete-ManifestPublish`）：成功发布清备份、失败且旧产物回滚到位时两份旧清单放回、目标被换成别的文件时不恢复、目标缺失时备份保留、无旧清单时事务为空、重复与缺失路径去重跳过、两个引擎的接线（发布前备份/失败恢复/成功清理/不再发布前直接删）；V3.29.139 新增发布前清理同目标哈希遗留 stage（保留其它目标 stage，写 `publish-stale-stage-removed`），不调 FFmpeg | 改发布/回退/回滚策略、改旧清单处置顺序，或新增需要原子发布的引擎 |
| `Test-Publish-RealVolume.ps1`（V3.29.123，10 项） | 真实卷发布回归（不传 `-ForceFallback`）：另一块 NTFS 卷上真实跨卷新文件 / 覆盖自动回退 / 清单事务；FAT32/exFAT 卷上同卷新文件、同卷覆盖（断言结果正确且 Fallback 标志与事件一致）、强制回退、真实跨卷 → FAT 回退、清单事务；找不到对应卷时打印 SKIP，不伪装通过 | 改 `Publish-FileAtomically`、清单事务或发布策略时 |
| `Test-Video-Module-Split.ps1`（V3.29.124，16 项） | 视频引擎职责模块拆分边界：入口零函数定义且顶层点源 `lib\video`；11 个模块文件清单、UTF-8 BOM、语法零错误、顶层只有函数定义、无 `param()`；91 个函数职责归属不丢不重；真实点源后全部可从 `lib\video` 解析 |
| `Test-Overlap-Verify.ps1`（V3.29.134，41 项） | 编码/校验重叠流水线回归：V3.29.147 追加 `New-VideoJob` 保留 sample 指纹/锁内跳过标记/源读锁句柄断言；独立 runspace 异步校验成功/失败、日志与事件回放、临时文件清理、`Complete-PendingOverlap` 结果/错误注入与槽位清理、入口开关/AMF 快编码门禁/收口路径静态接线；V3.29.141 追加 QP 防串值、收益门槛提前后的归因清零、`Stop-VideoVerifyAsync`/`Stop-PendingOverlap` 中断收口与共享取消标志杀子进程；V3.29.142 追加显式任务对象 `New-VideoJob` 字段完整性与 `makeJob` 调用点 AST 校验、编码循环提前发布、队列 `VideoOverlapVerify` 开关接线 |
| `Test-Image-Module-Split.ps1`（V3.29.125，14 项） | 图片引擎职责模块拆分边界：入口零函数定义且顶层点源 `lib\image`；11 个模块文件清单、UTF-8 BOM、语法零错误、顶层只有函数定义、无 `param()`；51 个函数职责归属不丢不重；真实点源后全部可从 `lib\image` 解析 |
| `Test-Audio-Module-Split.ps1`（V3.29.125，14 项） | 音频引擎职责模块拆分边界：入口零函数定义且顶层点源 `lib\audio`；6 个模块文件清单、UTF-8 BOM、语法零错误、顶层只有函数定义、无 `param()`；24 个函数职责归属不丢不重；真实点源后全部可从 `lib\audio` 解析 |
| `Test-Gpu-Module-Split.ps1`（V3.29.125，14 项） | GPU 计数器职责模块拆分边界：入口零函数定义且顶层点源 `lib\gpu`；2 个模块文件清单、UTF-8 BOM、语法零错误、顶层只有函数定义（仅允许 `Get-GpuRunStatistics` 内嵌 `Get-ColumnStats`）、无 `param()`；14 个顶层函数职责归属不丢不重；`-LibraryOnly` 装载后全部可从 `lib\gpu` 解析 |
| `Test-Common-Module-Split.ps1`（V3.29.125，15 项） | 公共库职责模块拆分边界：`lib\Fbe.Common.ps1` 兼容入口零函数定义且顶层点源相对 `lib` 的 `common`、保留 `$script:ManifestSignatureFields`/`$script:ManifestBackupSuffix`；6 个模块文件清单、UTF-8 BOM、语法零错误、顶层只有函数定义、无 `param()`；26 个函数职责归属不丢不重；真实点源后全部可从 `lib\common` 解析 |
| `Test-Stub-TargetFramework.ps1`（V3.29.123，10 项） | 测试桩目标框架选择：只跟项目 `TargetFramework`（net10.0），不看已装运行时；SDK 9 明确失败、只有 SDK 11 不自动抬高、缺项目文件回退 global.json、带 OS 后缀 TFM 拒绝、六个桩脚本改用 `Resolve-FbeStubTargetFramework` 的静态接线 | 改项目 TFM、`global.json`、六个 dotnet 桩测试或 `TestKit.DotnetStub.ps1` 时 |
| `Test-Manifest-Chain.ps1`（V3.29.53，V3.29.59 起 60 项） | 清单读取链：旧主目录 → 新主目录 + `.legacy-dirs.txt` → 空目录 三态（`SKIPPED_EXISTS` / 产物字节不变 / 新目录不补写 / 无链时 `SKIPPED_UNTRACKED_EXISTING`）+ 冲突三态（两份副本矛盾 → 未托管且记 `file-skip-manifest-conflict`；两份副本一致 → 仍 `SKIPPED_EXISTS`；主目录有清单 → 主目录优先、历史矛盾副本不影响），三个引擎各六遍，60 项 | 改清单读取链、判据字段或历史链写法 |
| `Test-Engine-Contract.ps1`（V3.29.54） | 引擎契约头：三个引擎 × 成功 / 跳过 / 坏输入三条路径，`result.json` 顶层与 `progress.jsonl` **每行**都要 `schemaVersion=1` + `engine`（跳过与失败也算），42 项 | 改 `Write-QueueProgress` / `Write-QueueResult` 或契约版本 |
| `Test-Video-Source-Output.ps1`（V3.17.0） | 源目录输出、源 SHA-256 不变、sidecar、ETA CSV/JSONL、重跑识别、参数冲突、未登记同名目标防覆盖；集中清单可续跑、清单目录丢失时逐文件跳过；V3.29.51 加"旧旁车 + `-ManifestDirectory` 仍判 `SKIPPED_EXISTS`（且不往集中目录补写、产物字节不变）"与三条 `Format-ManifestNamePart` 断言（头/尾边界切代理对、纯 ASCII 超长） | 改输出模式、估时或清单落点 |
| `Test-Interlace-Policy.ps1`（V3.17.1） | tt 样片 auto 下发出 `bwdif=…send_frame` 且输出 200 帧不变、`skip` 下 `SKIPPED_INTERLACED` 且零产物、逐行源不加滤镜、unknown 场序按逐行、16 项断言（V3.29.146 追加 unknown 场序 HEVC MPEG-TS + `-SkipExistingHEVC` 行为用例） | 改 `-InterlacePolicy`/滤镜链 |
| `Test-Interlace-Detection.ps1`（V3.19.0） | 场序判定与取样单测（AST 抽取 `Get-InterlaceVerdict`/`Get-InterlaceProbeOffsets`）：清一色 TFF→`tt`、BFF→`bb`、接近→`tb`、19% 逐行 vs 21% 隔行、<20 帧 insufficient、三点位置递增不越界、1 秒片窗口夹到 0、退化输入空；再合成隔行/逐行样片跑真实 `idet` 验证计数可解析、方向正确、读不到源安静返回 `$null`，24 项断言 | 改 `-InterlaceProbeSeconds`/场序判定/`Get-InterlaceReading` |
| `Test-Hdr-And-Hardware.ps1`（V3.19.0） | HDR10 直通与硬解参数：分数→整数换算（色度 1/50000、亮度 1/10000）、master-display/max-cll 拼装与字段缺失、`New-FfmpegArgs` 的 `-hwaccel` 必须在 `-i` 之前、AMF 零拷贝 `-pix_fmt d3d11`、`vpp_amf` 路径不写 `-pix_fmt`、x265 不加 `-hwaccel_output_format`；再用真实 x265 样片端到端验证输出 VUI 与 mastering/CLL SEI 逐值还原，V3.29.112 再补四条只读标注断言（CSV `HdrKind=hdr10` 且仍 `SUCCESS`、`HdrMaxCll=1000,400` 与完整 mastering-display 落 CSV、清单 `hdrKind/hdrMaxCll` 一致、事件流有 `hdr-detected`），35 项断言 | 改 HDR 分类、SEI 解析或硬解参数装配 |
| `Test-Encoder-Fallback.ps1`（V3.17.1） | `Get-EncoderFallbackVerdict` 七类 stderr 的 Allowed/Class、IO 与 amf 特征同时出现时以 IO 为准、22 项断言、不调 FFmpeg | 改 AMF 回退条件 |
| `Test-Estimate-Sampling.ps1`（V3.18.0 / V3.20.0） | `Get-MedianValue`（奇数/偶数/空/含 0 与负数/单点异常）、`Get-EstimateSampleOffsets`（1/2/3/4/5 点的百分比与偏移、窗口不越界、15% 媒体预算与可调收紧、10 分钟以下短片固定降为 1 点（含 599 秒边界与阈值可覆盖）、退化输入）与 `Test-EstimateSampleCostBudget`（快编码器短片收手、长片继续、慢编码器采满、速度未知不阻塞）、43 项断言、不调 FFmpeg | 改采样点位置、媒体预算、启动开销校正或成本闸门 |
| `Test-Engine-PathLogic.ps1`（V3.27.0） | 公共路径逻辑与装载契约：逐引擎用 AST 验"顶层把 `lib\Fbe.Common.ps1` 赋给变量并点源、且早于任何顶层公共函数调用"（解析赋值与点源语句本身，不靠文本匹配），再验三个引擎解析到同一份实现，最后对该实现跑 8 个用例（同目录/兄弟/卷根/跨卷/同与不同 UNC/单文件/大小写），不执行引擎主体，共 12 项（3+1+8） | 改公共祖先、UNC 归一、点源接入或新增引擎时 |
| `Test-Docs-Consistency.ps1`（V3.18.2） | 文档与代码一致性契约：BOM 覆盖、§6 参数表双向、§5 状态表双向、测试清单三处对齐、版本号三处一致、事件名 kebab-case、文档里写成代码的事件标识是否在源码里存在（V3.29.76 起）、文档点名的 PowerShell 函数是否都真有 `function` 定义、C# 侧「类型.成员」引用的类型与成员是否都在 `queue/src`（V3.29.77 / 78 起）、测试脚本 `# TEST-COUNT` 与 README/CODE-MAP 的"N 项"一致（Test-Media-Contract 因断言在分支/循环里，只比文档与标记、不比静态行数），校验 queue/ 的自检项数标记、源码清单与适用基线，并把 QUICKSTART 的计数、Publish-Queue 的自检项数来源（必须读 `SelfTest.CoreCheckCount`，不许写死）、CODE-MAP 自身的项数都钉在单一事实源上，以及（V3.29.19 起）任何 `.md` 的"适用版本 / 适用基线 / 行号基准"声明、关键文档里"选项说明被误粘进正文"的缩进行与未闭合围栏、`queue/README` 选项表的幽灵选项、解析器选项是否都进了 `fbe-queue help` 且都在用户文档里出现过（V3.29.75 起）、`PROJECT-PLAN` 的"当前代码版本"是否等于 VERSION、正文《…》点名的文档是否都在 `docs/` 下、`docs/CLI-AND-TUI-USAGE.md` 脚本参数表的每个参数是否真能传（V3.29.64 起）、`ARCHITECTURE` §6-D 的测试脚本总数是否等于磁盘实数（V3.29.65 起）、三个引擎的每个参数是否都在现行文档里出现过（V3.29.66 起，只查"提没提"，落点语义仍靠 §6）、测试脚本的 `# TEST-COUNT` 与文档"N 项"对账（V3.29.67 起扩充覆盖面；具体名单在脚本的 `$countedTests` 里，不在这里写数字免得又漂）、`queue/modes.json` 的模式与短名是否等于 QUICKSTART 模式对照与 queue/README 的 --mode 行（V3.29.68 起）；队列进度 stage 是否两头对得上（引擎写 / 队列认，V3.29.69 起）、CHANGELOG 段落是否递减连号且都有正文（V3.29.71 起）、文档承诺过的默认值是否还与 param 块一致（V3.29.72 起）、方案文档的核对基线是不是真发布过的版本（V3.29.73 起）、文档里的「文件:行号」引用是否越界（V3.29.74 起），151 项断言、不调 FFmpeg/libvips | 加参数、加状态、加测试、改版本号、改 Write-Log 事件名或改断言行数之后 |
| `Test-Video-MinGain.ps1`（V3.16.1，V3.29.11 加低收益重试，V3.29.12 加续跑断言） | 视频侧收益门槛：关闭时变大仍发布并写 `output-larger-than-source`；门槛 3 时 `SKIPPED_NOT_SMALLER`、0 产物、0 清单、临时文件已清、`file-skipped-low-gain` 带 `gainPercent`/`minGainPercent`、summary `lowGainSkipCount=1`、退出码 0（该用例显式 `-LowGainRetries 0` 保住旧口径）；真省 82% 的源照常发布；门槛关闭（`-MinGainPercent 0`）时预检不越权——只发 `preflight-larger-output-estimate`，不发 `preflight-low-gain-risk`、不因 `-SkipIfEstimatedGainBelowThreshold` 跳过；低收益重试链路：`low-gain-retry` 事件 ≥1、无 `low-gain-retry-exhausted`、非 `_logs` 目录无 `*.retry*` 残留、成功与仍跳过两条分支自洽；重试被采用的产物清单 `crf` 是请求值、`effectiveCrf`/`lowGainRetriesAdopted` 记实际值，同参数续跑判 `SKIPPED_EXISTS`；重试途中取消：`queue-cancelled` 带 `phase=post-retry`、退出码 90、`result.json=cancelled`、无 `low-gain-retry-failed`/`file-skipped-low-gain`、零残留零发布。47 项断言，用真 FFmpeg，不建桩 | 改门槛判定、发布顺序或重试策略 |
| `Test-Video-Qp-Grace.ps1`（V3.28.0） | QP 迁移宽限：旧默认 24/26 的产物在 `-Profile movie -AmfQpI 22 -AmfQpP 24` 下复用（`SKIPPED_EXISTS`、mtime 不变、`existing-qp-migration-grace` 恰好 1 条）；改成 30/32 仍 `SKIPPED_STALE_EXISTING` + `SOURCE_OR_ENCODING_SETTINGS_CHANGED`；auto 回退 x265 时自报 SKIP（QP 不进 x265 指纹）；V3.29.32 追加：AMF 产物在 `-Preset slow -CRF 32` 下仍 `SKIPPED_EXISTS`、mtime 不变、`existing-amf-knob-reuse` 恰好 1 条（续跑按清单里的 `actualEncoder` 决定比哪些键）；V3.29.44 追加产物级比对：同源 QP 40/42 重压后体积 < 22/24 产物的 75%（门槛留余量，实测 20%），钉住"参数真进码流" | 改 `Test-ExistingOutput` 的参数指纹/宽限判定/比较键 |
| `Test-Thermal-Guard.ps1`（V3.16.2，V3.29.96 加编码中实时温控） | 取值规则单测（AST 抽取 `Get-HottestTemperatureField`：两路取最热、只点名一路、字符串数字、缺字段、读 0、空列表）＋真实批次端到端（探针先 95 ℃ 后 45 ℃ → `thermal-pause`/`thermal-resume`、两文件完成、退出码 0；探针不可读 + `-ThermalRequireSensor` → 停机、零行、退出码 1）＋编码中（`-ThermalWatchdog`）：开编后一直热 → 冻住 ffmpeg、超时终止、FAILED、零产物零 `.partial`；热一次再回落 → `thermal-encode-resume` 并正常发布；开编前读不到温度 + 硬保护 → `thermal-encode-sensor-missing-halt` 且不启动编码；只给开关不给阈值 → 扫盘前拒绝。判据是结果不是日志措辞（10 秒 720p 样片否则会在上限前编完）＋双守护同开（`-ThermalWatchdog` + `-GpuUtilWatchdog`，V3.29.122：探针恒返凉温桩，断言探针真被调用、文件完成、退出码 0、事件流无 sensor-missing、无 `.partial`——修复前点源覆盖温控参数、此组合必失败）。41 项断言 | 改 `Get-ThermalReading` / `Wait-ThermalHeadroom` / `Set-EncodeProcessSuspended` / `Invoke-FfmpegWithProgress` 的温控 tick |
| `Test-Gpu-Util-Guard.ps1`（V3.29.99 / V3.29.103 / V3.29.106 / V3.29.121） | 利用率判定纯函数（`Get-GpuUtilVerdict`：连拍/回差/RequiredStreak）、恢复失败预算纯函数（`Get-GpuSuspendResumeAction`：预算内 retry、用尽 abort、预算 1 首次即 abort、进程已退出不重试）与「编码循环接的是重试/终止、旧分支已拆」的接线断言、降档纯函数（`Get-GpuDownshiftUpdate`：连拍计数、降档后归零重数、不越线清零不回收、顶到上限不再降）与「降档在逐文件流程且早于参数哈希」的接线断言、V3.29.106 追加的偏移施加断言（按「累计档数 × 每档步长」算、QP i/p 与 CRF 三处都施加、且挂在 `if ($script:GpuDownshiftSteps -gt 0)` 上而不是 `Downshifted` 分支里）、读数不抛（已退出 pid 与无 GPU 实例进程都只给数字或 null）、端到端（默认不装看门狗且不降档、`-GpuUtilObserve` 真编码跨过采样间隔、只观测不挂起、参数越界与只开降档启动即拒），41 项断言 |
| `Test-Thumbnail.ps1`（V3.24.0） | 封面回归（函数级 AST 抽取 17 个函数 + 双流端到端）：`Get-PrimaryVideoStream(s)` 跳过 `attached_pic`、`Get-CoverStream` 无封面返回 `$null`、长边上限（16:9→640x360 / 9:16→360x640 / 4:3→640x480 / 小源不放大 / 变形像素按显示宽高比 / 偶数边）、取帧位置夹取、`thumbnailParamHash` 源串（`none` 忽略全部、`source` 忽略百分比）、`Export-SourceCover`（PNG 重编成 mjpeg、超限缩放、合规 JPEG 直通不再编码）、`New-ThumbnailImage`（横屏/竖屏）、`Test-ThumbnailImage`（截断图判失败、方图不比对画幅、frame 模式仍比对画幅）、`Export-SourceCover` 的 512 KB 硬上限回退（超限直通图删除后重编、不再三档复制同一张）、旧产物缺封面只汇总一条 WARN，发布出口 `Publish-LocalFile` 四态（目标不存在直接移动、覆盖时原件落备份、无备份不残留 `.publish-bak-`、源缺失抛错且目标不动），58 项断言（含真跑引擎的双流端到端与偏大封面 60~512 KB 用例）、合成样本自建自清 | 改取流入口、封面几何、规范化、指纹、校验或发布出口 |
| `Test-RepairManifest-Roundtrip.ps1`（V3.15.1） | 补写工具的日期保真、产物大小缺失边界与临时文件收尾：`.0000000Z` 字段不被改写、`SKIP_OUTPUT_SIZE_UNKNOWN` 时清单字节不变、崩溃残留的孤儿 `*.partial`（>1 小时）在下次修复时被清走而 1 小时内的活文件不动 | 改 `Repair-ResumeManifest.ps1` |
| `Test-Repair-LegacyDirs.ps1`（V3.29.63） | 补写工具跟随历史清单目录（ARCHITECTURE §4.5 读取链）：不加 `-FollowLegacyDirs` 只扫 `-Path`；开了以后沿 `.legacy-dirs.txt` 把链上三份清单都收进报告、控制台报跟随目录数；`-WhatIf` 不改历史清单；实跑补 `sourceSha256`/`fingerprintMode`/`fingerprintBackfilledUtc` 并留 `.bak`；链里写自身目录、大小写变体、尾随分隔符、重复行、空行、`#` 注释都不重复处理；目录不存在只告警不中断；`-Path` 传单个文件时开关不起作用。13 项断言 | 改 `Repair-ResumeManifest.ps1` 的入口或 `.legacy-dirs.txt` 口径 |
| `Test-Profile-Consistency.ps1`（V3.10.1） | AST 静态提取 `$script:Profiles`（主脚本）与 `$profiles`（Benchmark），与 `profiles.json` 比对集合/CRF/x265 参数/描述，并校验两处 `-Profile` ValidateSet；无需 FFmpeg，约 1 秒 | 改任一 profile 定义 |
| `Test-NativeArgQuoting.ps1`（V3.29.31） | 命令行引号回归：`Compress-Video.ps1` 不再有 `$psi.Arguments` 拼串、`Quote-WindowsArgument` 定义/调用已删（结构断言）；`Add-VideoThumbnail.ps1` 与 `Compress-AudioForUpload.ps1` 的 `ConvertTo-NativeArg`（AST 抽取后装载）各起一个真 `pwsh` 子进程回读 argv，11 个刁钻参数逐个等值（空格、结尾反斜杠、内嵌引号、shell 元字符、空串、中文路径），另断言简单参数不加引号、含空格才加，另加 V3.29.95 两条——全仓 `Start-Process` 的 `-ArgumentList` 不许有裸路径元素（解析失败即算违规）、空格路径子进程加引号/不加引号的对照；V3.29.97 再加两条——`Invoke-Child` 的 stdout/stderr 解码必须显式钉成 UTF-8，并用真子进程验证全角冒号后汇总正则仍可解析，10 项断言、无需 FFmpeg | 改任一处引号函数或进程启动方式 |
| `Test-Search-Logs.ps1`（V3.29.35） | 检索截断与计数：500 条合成事件下 `-Last 5` 取最新 5 条且降序、计数仍为 500/500、缺省 100 条、`-Last 0` 全量、`-Keyword` 后截断只出 3 条、`-ExportCsv` 跟随 `-Last`；V3.29.37 追加导出中和范围：`message` 以 `=` 开头、`resolutionClass` 以 `+` 开头都加前导单引号（遍历整行字符串属性，不再点名 8 列）；V3.29.39 追加旧版文本日志用例：`[IO.File]::ReadLines` 流式读取后关键字仍命中、中文不乱码，10 项断言、不依赖引擎 | 改 `Add-Record` 的有界缓冲、收尾排序或 `-ExportCsv` 的中和口径 |
| `Test-Quality-Measure.ps1`（V3.29.111） | `Measure-Quality.ps1` 旁路度量：现做 4 秒小片的高（CRF 18）/低（CRF 40）两档，断言退出码分层（缺参数与文件不存在 exit 2、纯音频无视频流 exit 3）、VMAF 随 CRF 单调下降且低档至少低 3 分、SSIM/PSNR/VMAF min/调和值都在、CSV 22 列且追加不覆盖、受益百分比与体积自洽、时间戳格式、`-NoVmaf` 只留 SSIM、`-MaxSeconds` 真截断、160×120 产物缩放回 320×240 后仍出分且写 Note、控制台摘要、`-LibraryOnly` 点源不测量；外加曲线脚本的 DryRun 计划、逗号阶梯解析、越界拒绝、单点真跑与列数固定，24 项断言 | 改度量口径、CSV 列或缩放策略 |
| `Test-Gpu-Counters.ps1`（V3.22.1） | `Measure-Gpu-Counters.ps1` 的纯函数（AST 抽取）：实例名解析（`engtype_3d`/`video_decode`/`video_encode`/`copy`/下划线写法/非引擎行）、跨实例求和、未知引擎保留原名、AMD 通用 `video` 引擎不被折叠成 Other、`-ProcessIds` 过滤与"PID 不存在即不可用"、均值/P95/最近秩/峰值、温度字段回退、HWiNFO 共享内存解析（头部给出的元素长度 392/460 与旧版 316/320、值区偏移自洽推导、℃ 单位、签名与截断校验、GPU Fan 不得冒充 GPU 温度）与一条自建 `Local\` 映射的端到端用例；再跑一次 6 秒真实采样验证 CSV 表头、`ProcessMatched`、summary 计数与显存段；`Get-FollowVerdict` 纯判定七分支加一段真跟随（`cmd /c ping` 退出后自动停），再加 `-StopFilePath` 优雅停止（写哨兵后 20 秒内自退、summary 记 `stop-file`），`-EngineScope all` 不产生 PID 过滤、summary 带回 `sessionId`（V3.29.118）；`Get-GpuRunStatistics` 把引擎（活跃行）与设备（全部有效行）统计口径拆开，`Get-GpuRunFileNames` 用毫秒+会话标签命名（V3.29.119），144 项断言（含真实采样） | 改 `Measure-Gpu-Counters.ps1` 的解析/聚合/统计/温探 |

| `Test-Log-Directory.ps1`（V3.25.15，V3.29.60 起 47 项） | 日志落点：三个引擎不传参数时落 `%LOCALAPPDATA%\FFmpegBatchEncoder\logs\<video|image|audio>\<runId>`、输出目录不再有 `_logs`、显式 `-LogDirectory` 原样生效、日志目录建不出来时降级 `%TEMP%` 并给出提示；V3.29.60 加"降级时清单仍落在 `-ManifestDirectory`、降级目录里没有清单、二次运行仍 `SKIPPED_EXISTS` 且产物字节不变"（三引擎各一遍），47 项断言 | 改日志落点、`-LogDirectory`、降级分支或清单目录解析 |
| `Test-Fault-Injection.ps1`（V3.25.15） | 故障注入：输出目录 ACL 拒写（逐文件 FAILED、退出码 1、无产物无 partial、秒级返回）、UNC 断链（快速失败、报错带路径）、目标文件被独占锁定（旧文件 SHA-256 不变、无 `.fbe-bak-*`、无 `.partial`）；ENOSPC 与跨卷回滚全链路显式标注未覆盖，15 项判定 + 2 处 SKIP | 改发布事务、错误路径或日志降级 |
| `Test-Publish-Bundle.ps1`（V3.29.61） | 随包发布（ARCHITECTURE §4.8 / §6-D）：临时目录真跑 `-Bundle -Zip` 验 `engine\` 八个文件齐（含 `Measure-Gpu-Counters.ps1`，V3.29.119）、`publish-info.txt` 的 `bundle: true` 与逐文件 SHA-256 对得上、不写 `fbe-repo.txt` 且清掉旧指针、`fbe-queue-add.cmd` 只在 exe 旁边；把 zip 解到临时目录、清空 `FBE_REPO`、cwd 挪到仓库外跑 `selftest --engines`（不传 `--repo`），必须 0 FAIL 且 PASS+SKIP = `EngineCheckCount`；负例挪走 `engine` 必须非 0 退出并报"找不到引擎脚本目录"；解压后的 exe 还要真跑一版（ffmpeg 造 1 秒样片 → `video <目录> -y --here`，断言产物落盘 + `segment-finish`/`completed`，V3.29.80 起）；解压出来的 `Compress-Video.ps1` 再开 `-GpuUtilObserve` 真跑一版，证明 GPU 计数脚本随包可用（V3.29.119）；不带 `-Bundle` 的老行为（写指针、不建 `engine\`、`bundle: false`）不变，23 项断言，需要 dotnet SDK 10 | 改 `Publish-Queue.ps1` 的组装/落地、`Program.ResolveRepoRoot`、`publish-info.txt` 字段 |
| `Verify-Bundle-OnNewMachine.ps1`（V3.29.94） | 新机器解压即用验证：前置条件（pwsh 7 / ffmpeg 在 PATH / zip 大小；libvips 可选，缺了记 SKIP）、解压到含空格与中文的目录、随包 `selftest --engines`、真压 4 秒合成样片并校验产物与日志；22 项断言 | 改发布包内容或引擎入口 |
| `Verify-RemoteSmb.ps1`（V3.29.139，手动） | 远端 SMB 回归（`-ShareRoot` 可写 UNC，不保存凭据）：基础读写、跨卷新建/覆盖、同卷覆盖（Replace 或回退自适应断言）、断链遗留 stage 清理只清同目标、孤儿备份恢复、远端清单事务；7 项检查，Windows → WSL2 Samba 4.23 共享实测 7/7 PASS | 改 `Publish-FileAtomically` / 清单事务接线，或在真实 SMB 共享上回归 |
七条测试自己会造 FFmpeg 桩（`Test-Stall-Watchdog`、`Test-Stderr-Streaming`、`Test-Source-Hash-Background`、`Test-Verify-Timeout`、`Test-Probe-Timeout`、`Test-Benchmark-Stall`、`Test-Watchdog-Cancel-Lock`），需要 dotnet SDK；目标框架统一由 `TestKit.DotnetStub.ps1` 的 `Resolve-FbeStubTargetFramework` 跟随项目 `TargetFramework`（V3.29.123 起，不再看已装运行时），缺 SDK 时自动跳过并告警。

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

V3.10 的两类改动可以作为另外两个模板：

- **加一个跨批次的前置校验**（碰撞预检）：先抽一个纯函数算目标路径（`Get-OutputTarget`），再让原处理流程改用它（删掉重复规则），然后加校验函数（`Assert-NoOutputCollision`），最后在主流程扫描之后、任何编码之前调用。关键是**预检和正式处理必须调用同一个函数**，否则预检保护的是另一套规则。
- **加一个"记录在清单里的状态"**（验证等级）：manifest 写入 → 续跑读取时给缺省值（缺字段 = `UNKNOWN`，不是"通过"）→ CSV 加列 → summary 加计数 → `batch-finish` 与事件带上 → 测试里断言"跳过之后仍不升格"。这条链路上最容易漏的是"续跑把未知当已知"，那会让清单比不做还危险。

## 9. 阅读顺序建议

第一次读这份代码，按这个顺序最省力：

1. `Invoke-FfmpegWithProgress` —— 先搞清一次编码怎么跑、进度和看门狗怎么工作。
2. `Invoke-One` 的 3→10 步（§3 表里的锚点，从既有四态判定到 `$ffArgs` 组装）—— 一条视频怎么被判定、被缩放、被压。
3. 11→12 步（`$outProbe` 到 `$File.Length -ne [long]$sourceBytes`）—— 为什么不会产出坏文件。
4. 批次主流程（`$ffmpegVersion = (& $script:FFmpeg -version` 之后的段落）—— 批次怎么记账、碰撞预检在哪一步。
5. `Get-DisplayGeometry` 与 `Get-OutputTarget` —— 只有遇到旋转/非方形像素、或要改输出命名时再回来读。

## 10. 图片流水线代码地图

完整规格见 `docs/IMAGE-COMPRESSION-PROJECT-PLAN.md`。本节只定模块边界与落点：函数名可以调，**安全不变量不能调**。基准事实（V3.10.1）：不扩 `Compress-Video.ps1`、日志外形与视频一致但文件名分家；"不抽公共模块"这条在抽公共库之后只对编码/清单逻辑成立，纯函数与队列小工具已统一到 `lib\Fbe.Common.ps1`。

**实现状态（Phase 2 / Phase 3 / Phase 4 / 受限并发 / Phase 5 部分均已交付）**：`Compress-Image.ps1`（按函数名定位，行数与函数数随补丁变化），覆盖 10.1 全部条目——清单、五态续跑、源指纹、完整解码验证、CSV/summary、输出根命名互斥量、`-MaxWorkers` 进程级并发、与视频侧一致的防休眠都在。`Search-Logs.ps1` 已经有 `-MediaType`，`Test-Media-Contract.ps1` 已交付 71 项断言并把 10.4 的触点、并发限流与 policy 参数透传变成可执行断言。`Test-Image-Regression.ps1`（15 组 / 49 项）、`Test-Image-Format-Safety.ps1`（25 项）、`Test-Image-Filename.ps1`（13 项）、`Test-Image-Metadata.ps1`（25 项）、`Test-Image-Timeout.ps1`（8 项）、`Test-Image-Tiff.ps1`（21 项）、`Test-Image-Bmp.ps1`（17 项）、`Test-Image-Heif-Avif.ps1`（16 项）、`Test-Image-Benchmark.ps1`（14 项）均于 2026-12-01 交付，首轮全绿；V3.29.133 图片九脚本合计 166 项，V3.29.136 增至 171 项，V3.29.138 增至 177 项，V3.29.139 增至 182 项，V3.29.140 增至 187 项。Phase 4 已交付：`Benchmark-Image-Profile.ps1`（矩阵跑真实流水线 + PSNR/SSIM + 峰值内存采样，输出 CSV/JSON/Markdown），首轮结果在 `docs/IMAGE-QUALITY-BENCHMARK.md`。Phase 5 已开工：TIFF/BMP/AVIF 作为输入格式落地（`SupportedSourceFormats` 含三者；`Source` 时 TIFF/BMP → PNG、AVIF → JPEG），HEIC 因构建缺 `libde265` 无解而保持拒绝。仍未做的是 `Run-ImageBatch.ps1`（`-InputPath` 已支持多根，暂不做独立编排脚本）。

### 10.1 `Compress-Image.ps1` 分区

| 分区 | 现状 | 关键要求 |
|---|---|---|
| 参数与环境 | 已交付 | `param`、`#Requires -Version 7.0`、StrictMode、`Resolve-VipsTools` 解析 vips/vipsheader（必须同目录、版本一致）；依赖缺失立即失败，不自动下载 |
| 配置 | 已交付 | 读同目录 `image-profiles.json`；profile 或格式键缺失直接失败，不静默忽略。**这是图片侧唯一运行时真值**（与视频 `profiles.json` 的"文档副本"性质相反） |
| 路径与输入 | 已交付 | 多输入根规范化、枚举、相对路径、`-InputName` 标签（数量必须与 `-InputPath` 一致）；重叠输入根（如 `D:\a` 与 `D:\a\sub`）按完整路径去重，同一物理文件只处理一次，丢弃数写 `batch-input-duplicates-merged`（V3.29.27）；递归用 `Get-ChildItem -File` 不穿符号链接目录；扫描时排除 `_logs`、`*.partial.*`、`*.image-batch.json`、`*.optimized.*`；`-OutputMode external`（默认，行为不变）输出根与输入根互相嵌套时启动即拒绝，`source` 产物落各源文件父目录命名 `<base>.optimized.<target-ext>`、与 `-OutputPath` 互斥；V3.29.28 起 source 模式按**输入根**逐个抢命名互斥量（`Initialize-SourceRootMutexes`，重叠根在父根上撞车），抢不到整批 `SKIPPED_LOCKED`，不再「跳过一切锁」 |
| 目标预检 | 已交付 | `Get-ImageOutputTarget` 一次算齐最终/临时路径；`Assert-NoOutputCollision` 编码前全批次查重（`OrdinalIgnoreCase`，`-Overwrite` 不豁免）；V3.29.27 起再加一道输出卷磁盘预检：需求 = max(512 MB, 源总量 × 60%)，不够整批 `batch-disk-space-insufficient` + exit 2，读不到可用空间降级为 `image-disk-space-unknown` 并继续 |
| 进程执行 | 已交付 | `ProcessStartInfo.ArgumentList`、`-FileTimeoutSeconds`、超时 `Kill($true)`（V3.29.8 起捕获与强杀委托 `lib\Fbe.Common.ps1` 的 `Invoke-CapturedNative`：stderr 边跑边落盘、排空有上限）；禁止 `Invoke-Expression` / `cmd /c` 拼串 |
| 探测 | 已交付 | 门禁顺序：魔数 → "明确不支持"清单（HEIC/ISOBMFF/JXL/PDF/PSD/SVG/TGA 与 RAW 扩展名，不送引擎；TIFF/BMP/AVIF 已改为支持输入）→ `acTL` →（`-RequireCompleteFile` 时）尾部结束标记 →（`-WhatIf`）`vipsheader -a` 拿全字段 → `n-pages` → 支持矩阵。**V3.29.29 起 `vipsheader` 只由真正处理该文件的一方执行**（并发模式是 worker、串行模式是主循环），父进程不再代劳，`n-pages` 与格式白名单两道门禁随之在 `Invoke-OneImage` 里收口；`-WhatIf` 例外，预览仍全探。容器格式由 `Get-MagicFormat` 判（含 PSD、SVG 文本嗅探、TGA 尾部签名），扩展名只做初筛 |
| 策略 | 已交付 | photo/graphics × 目标格式 × 缩放 × 元数据 × 背景色；不默认缩放/转格式/去元数据；特殊输入拒绝而非降级 |
| 编码 | 已交付 | 单进程多段：autorot →（flatten）→（thumbnail 缩放）→ 保存到 `.partial`；中间文件同目录、失败必清 |
| 校验 | 已交付 | 结构层：回读容器魔数、位深（同格式时）、尺寸、页数、alpha；完整层：`vips --vips-fatal avg` 整幅解码（发布前，`-NoDecodeVerify` 可跳）；续跑复用另有结构复核与可选的 `-VerifyExistingDecode` |
| 续跑 | 已交付 | `Get-ResumeDecision` 五态：untracked / stale / invalid / exists / 继续处理；判定依据 = 清单 schemaVersion → 策略签名 → 源长度 + mtime ticks（清单写 `source.lastWriteUtcTicks`；旧清单回退解析 ISO 串）+ SHA-256（`-ResumeFingerprint hash` 默认、`metadata` 为弱口径；V3.29.147 `sample` 比 `source.sampleSha256`，清单只有全量哈希时退回全量复核）→ 产物结构 |
| 发布与记账 | 已交付 | 完整解码通过后发布 → 写清单（`.tmp` → `Move`）→ 文本日志 + JSONL 事件 + CSV 行 + summary；V3.29.28 起发布走 `lib\Fbe.Common.ps1` 的 `Publish-FileAtomically`：默认只创建不覆盖（目标已存在即失败），`-Overwrite` 明确放行时才原子 Replace；V3.29.48 起先判两端卷根，跨卷（U 盘/移动硬盘/SMB）改成复制到目标目录的 `.fbe-stage-*` 再改名，不再把 `Move(src,dst,$true)` 的“复制 + 删源”当原子；最后一刻出现的同名文件写 `file-publish-race-existing` 并按既有产物判定；V3.29.121 起发布前的旧清单处置改成事务备份（`Backup-ManifestBeforePublish` / `Restore-ManifestBackup` / `Complete-ManifestPublish`），发布失败且旧产物回滚到位时旧清单会放回，不再"先删后发布" |
| 并发 | 已交付（默认串行） | 两层含义分开看：① **互斥**——输出根级命名互斥量防"两个实例互相踩"，抢不到整批 `SKIPPED_LOCKED`，`ReleaseMutex` 在批次主体的 `finally` 里执行（空输入、`-WhatIf`、预检抛错都会释放），并接管 `AbandonedMutexException`；② **并发**——`-MaxWorkers N` 起 worker 子进程处理切片，默认 1 即原串行语义。父进程持锁、只做扫描/分片/合并/出报表；子进程不扫目录、不抢互斥量、每进程单线程 vips、优先级 `BelowNormal`；V3.29.29 起探测也下放，作业文件不再带 `probe`，各 worker 自己 `vipsheader`；source 模式没有集中输出根，改为按输入根逐个抢锁（V3.29.28）：Global 建不出来才降级 Local，建得出来却抢不到就是有人在跑；有效并发受 `min(8, 逻辑核-1)`、空闲内存 45%、候选张数三层约束，削减写 `workers-*` 事件；峰值锚点取自"源文件最大的那一张"（`workers-peak-anchored`） |

### 10.2 关键函数边界（实际函数名）

- `Resolve-VipsTools`：发现并校验 `vips.exe` / `vipsheader.exe`（同目录、版本一致），返回两者绝对路径。`-VipsPath` 三种写法都认：`vips.exe` 完整路径、它所在目录、安装根（V3.29.52，向内找一层 `bin\vips.exe`，与 `VIPS_HOME` 同口径）。
- `Invoke-VipsNative` / `Invoke-VipsHeader`：所有 vips 调用的唯一入口，禁止拼接命令行。V3.29.8 起捕获/超时/强杀走 `lib\Fbe.Common.ps1` 的 `Invoke-CapturedNative`，本函数只拼并发前缀、写 `--- vips <args>` 日志头并按"头→stdout→stderr"追加。
- `Get-MagicFormat`：按文件头魔数判容器格式（JPEG/PNG/WebP/GIF/TIFF/HEIF 族），扩展名只做初筛。
- `Get-MagicFormat`：按文件头魔数判容器（JPEG/PNG/GIF/BMP/TIFF/WebP/JXL/ISO-BMFF(HEIC·AVIF)/PDF/PSD），外加 SVG 文本嗅探与 TGA 尾部 `TRUEVISION-XFILE` 签名；认不出来返回 `UNKNOWN`，由调用方区分"损坏"与"不支持"。
- `Test-PngHasAnimationControl`：自己扫 PNG 的 `acTL` 块——libvips 对 APNG 完全不可见，这是唯一能拦住"静默丢帧"的手段。V3.29.27 起返回 `animated`/`static`/`unknown` 三态并 fail-closed：签名不符、块头读不满、`length` 越界、前 1 MB 内走不到 IDAT、任何异常都判 `unknown`（按动图跳过），只有确认无 `acTL` 才放行。
- `Test-SourceFileComplete`：`-RequireCompleteFile` 的落地实现，只读文件尾部（最多 64 KB）判结束标记：JPEG `FF D9`、PNG `IEND` 连同固定 CRC `AE 42 60 82`（八个字节，避免 IDAT 里恰好出现 `IEND` 四字节）、WebP RIFF 声明长度与实际一致。尾部读不动按 fail-closed 判不完整（V3.15 之前是 fail-open）；GIF 的 `0x3B` 分支在 V3.15 删除（GIF 在格式白名单之前就被拦下，从来执行不到）。存在原因：截断的 JPEG 会被 libvips 容错解码（补灰）并通过完整解码验证。默认不调用，保持历史行为。
- `Get-ImageProbe`：一次 `vipsheader -a` 解析全字段（宽高/页数/orientation/bands/interpretation/BandFormat/ICC），`-a` 对 blob 只写"N bytes of binary data"。V3.29.29 起调用点只有两处：`-WhatIf` 的预检，以及 `Invoke-OneImage` 进门时按需探；`Get-ImagePeakBytes` 把"峰值 = 像素×通道×样本字节×2 + 96 MB"收敛成一份公式（V3.29.135 按 JPEG/TIFF/PNG/旋转/缩放/16-bit 实测校准，旧系数 8）。
- `Get-AlphaFromHeader`：由 interpretation + bands 判 alpha（该版本无 `srgba`，4 band + srgb 即带 alpha）。
- `Convert-EnumToken`：把 `((VipsBandFormat) VIPS_FORMAT_USHORT)` 归一成 `ushort`。
- `Get-ImageTargetFormat` / `Get-OutputExtension`：源格式 + `-TargetFormat` → 实际输出格式与扩展名。`-TargetFormat Source` 时 TIFF/BMP 例外地映射到 PNG（不做 `tiffsave`/`bmpsave`）、AVIF 映射到 JPEG（有损源，落 PNG 会暴涨），其余格式原样返回（**不要把结果赋值给与参数同名的变量**，PowerShell 大小写不敏感，会覆盖参数）。
- `Get-ImageOutputTarget`：最终路径与临时路径的唯一推导入口。
- `Assert-NoOutputCollision`：编码前全批次 `OrdinalIgnoreCase` 查重，冲突即终止整批。
- `Get-SaveArguments`：按格式产出保存器参数（`--keep all`、Q/compression/effort/lossless/exact）。
- `Get-JpegPassthrough`：读 `image-profiles.json` 的 `jpeg.passthrough`（graphics 档用）。
- Phase 2 新增件：`Get-FileSha256`、`Get-PolicyDescriptor` / `Get-PolicySignature`（对"会改变产物字节"的决策做规范串哈希）、`Get-ManifestPath` / `Read-ImageManifest` / `Write-ImageManifest`、`Test-OutputStructure`、`Invoke-FullDecodeVerify`、`ConvertTo-CsvField` / `Add-CsvRow`、`Get-ResumeDecision`。
- `New-Row` / `Remove-TempArtifacts` / `Invoke-OneImage`：行记录、临时文件清理、单文件流水线。V3.29.29 起 `Invoke-OneImage` 在 `Entry.Probe` 为空时先探一次再判"读头失败/多帧多页/格式白名单"，跳过行由 `New-ProbeGateRow` 生成（宽高/alpha/方向照样记账，串行与并发的 CSV 字段因此不会分叉）。
- 并发新增件：`Get-EffectiveWorkerCount`（三层限流，返回真正生效的 worker 数，削减时写 `workers-cpu-capped`/`workers-memory-capped`）、`Invoke-ImageWorkerBatch`（写 `jobs-image-*.json` → 起 N 个 `pwsh -File` 子进程 → 收集 `worker-image-*-w<i>.json` → 按原顺序合并行，缺行补 `FAILED`）。内部参数 `-WorkerJobsFile`/`-WorkerIndex`/`-WorkerCount`/`-WorkerResultFile`/`-RunIdOverride`/`-WorkerParentPid` 只由父进程传，不供手工调用；`$script:WorkerMode` 与全局开关 `if (-not $script:WorkerMode)` 决定是否抢互斥量、是否写 CSV/summary。
- `Write-Log`：文本日志 + JSONL 事件双写，事件名与视频侧同风格（`batch-start`/`file-success`/`file-skipped`/`file-skipped-exists`/`file-skipped-existing-state`/`file-skipped-locked`/`file-failed`/`file-skipped-not-smaller`/`file-output-larger-than-source`/`file-failed-alpha-background`/`batch-finish`；V3.29.27 追加 `batch-input-duplicates-merged`/`image-disk-space-ok`/`image-disk-space-unknown`/`batch-disk-space-insufficient`；V3.29.28 追加 `file-publish-race-existing`/`mutex-unavailable`；V3.29.29 追加 `workers-peak-anchored`）。

清单字段（`<产物>.image-batch.json`，`schemaVersion=1`）：`imagePolicyVersion`、`policySignature`、`profile`、`policy{...}`、`source{fullPath,length,lastWriteTimeUtc,lastWriteUtcTicks,sha256,sampleSha256}`（`sampleSha256` V3.29.147，仅 sample 口径非空）、顶层 `fingerprintMode`、`output{fileName,length,width,height,format,bandFormat,hasAlpha,pages}`、`verification{structureVerified,fullDecodeVerified,fullDecodeVerifiedAt,decodeVerifySkipped}`、`tool{vipsVersion,vipsPath}`、`runId`、`createdAt`。**改动这里要同时改 `Get-ResumeDecision` 与 `Read-ImageManifest`，否则旧清单会被当成 untracked。**

### 10.3 与视频的一致项 / 差异项（按 Phase 2 实际形态）

| 项 | 视频 | 图片（Phase 2） | 是否一致 |
|---|---|---|---|
| 入口 | `Compress-Video.ps1` | `Compress-Image.ps1` | 各自独立 |
| 日志 | `report-*.csv` / `events-*.jsonl` / `summary-*.json` / `ffmpeg-*.log` | `batch-image-*.log` / `events-image-*.jsonl` / `report-image-*.csv` / `summary-image-*.json` / `vips-*.log` | 外形一致、前缀分家 |
| 清单 | `<out>.ffmpeg-batch.json`，`kitVersion=3.8` | `<out>.image-batch.json`，`schemaVersion=1` | 后缀与版本字段都不共用，互不误读 |
| 状态 | 11 个 `SKIPPED_*` + `SUCCESS` + `FAILED` | 12 个：`SUCCESS`、`FAILED`、`SKIPPED_EXISTS`、`SKIPPED_UNTRACKED_EXISTING`、`SKIPPED_STALE_EXISTING`、`SKIPPED_INVALID_EXISTING`、`SKIPPED_LOCKED`、`SKIPPED_UNSUPPORTED_FORMAT`、`SKIPPED_ANIMATED_OR_MULTIPAGE`、`SKIPPED_FORMAT_MISMATCH`、`SKIPPED_POLICY_PASSTHROUGH`、`SKIPPED_NOT_SMALLER` | 命名风格一致，枚举独立 |
| 需处理状态 | `FAILED` + 三种 EXISTING | 同左 | 一致（`Test-Media-Contract.ps1` 断言） |
| 退出码 | 0 / 1 / 2（2 = 无输入）/ 90（队列取消） | 0 / 1 / 2（2 = 无候选；参数/依赖/路径错误是抛错，退出码 1）/ 90（队列取消） | 一致 |
| 退出变量 | `$global:FFmpegBatchExitCode` / `-ExitWithCode` | `$global:ImageBatchExitCode` / `-ExitWithCode` | 同机制、不同变量名，可同会话串跑 |
| 超时 | 探测 120 / 挂起 600 / 全解码 0 | 单文件 600（`-FileTimeoutSeconds`，一个进程管全部阶段） | 语义一致、粒度不同 |
| 互斥 | 逐输出目录 | 输出根级命名互斥量（`Global\` 抢不到 → `SKIPPED_LOCKED`；仅创建失败才降级 `Local\`） | 粒度不同，语义一致 |
| 并发 | 无（一次一个文件，靠 x265 线程池吃满 CPU） | `-MaxWorkers N` 起 worker 子进程，默认 1 = 串行；每 worker 单 vips 线程、`BelowNormal` | 图片侧独有（x265 已是多线程，再加进程并发收益低且峰值内存不可控） |
| Profile 真值 | 三处副本 + 一致性测试 | `image-profiles.json` 单点，脚本启动即读 | 图片更严 |
| 验证等级 | `FULL_DECODE` / `STRUCTURE_ONLY` / `UNKNOWN` | 同三档，字段名也相同 | 一致 |

### 10.4 `Search-Logs.ps1` 的触点（Phase 3 已落地）

三处硬编码已按媒体分流，改动时不要退回"一份模板走两条流水线"：

1. 状态白名单拆成 `$script:VideoStatuses` / `$script:ImageStatuses`，`$script:StatusChoices` 按 `-MediaType` 取并集或单边。
2. `-Profile` 校验拆成 `$script:VideoProfiles` / `$script:ImageProfiles`，同样按 `-MediaType` 收窄。
3. CSV 行详情串先判媒体（文件名 `-image-` 标记 + `Manifest` 列），再选视频模板或图片模板；视频模板用的是 `SourceBitrateBasis`（曾误写成不存在的 `RatioBasis`）。

媒体判定规则：文件名含 `-image-` → image，含 `-benchmark-` → video，其余历史日志一律 video。`-IncludeFFmpegLogs` 同时扫 `*.vips.log`（`RecordType=VipsDiagnostic`）。

### 10.5 图片测试地图

> `Test-Image-Environment.ps1`（Phase 0）、`Test-Media-Contract.ps1`（Phase 3）与八个专项脚本（Regression / Format-Safety / Filename / Metadata / Timeout / Tiff / Bmp / Heif-Avif）以及 `Test-Image-Benchmark.ps1`（Phase 4）均已交付；`Compress-Image.ps1` 的 Phase 2/3 行为既由回归脚本覆盖，也在 10.7 有手工矩阵。Phase 4 的基准脚本已交付（结果见 `docs/IMAGE-QUALITY-BENCHMARK.md`）；Phase 5 只剩 JXL（写端不支持 alpha，见 FORMAT-POLICY §4.9）与 RAW（未验证、不计划实现）。

| 测试 | 边界 | 状态 |
|---|---|---|
| `Test-Image-Environment.ps1` | 版本与路径同目录、逐格式 loader/saver、`jpegsave` 丢 alpha、`flatten`、`keep=all/none/默认`、`copy` 的 keep 语法、`autorot` 1–8、`n-pages` 三态与 APNG、`--vips-fatal` 退出码、尾随垃圾不误杀、CMYK、16-bit、线程 vs 进程并发、峰值内存 | 已交付 |
| `Test-Image-Regression.ps1` | 批量与报表、幂等续跑、源指纹（只改 mtime / 同长度篡改）、既有产物三态、graphics 直通、格式门禁（TIFF、伪装扩展名）、输出碰撞整批拒绝、空目录与 `-WhatIf`、透明转 JPEG、`-MaxLongEdge`、16-bit 位深保持（同格式重压、缩放、TIFF→PNG）、验证等级升级、峰值锚点 top-8（按体积前 8 候选探测取最大峰值，9 MP 纯黑压过字节更大的 0.81 MP 噪声图；V3.29.135 断言改为核对校准公式 `像素×通道×样本×2 + 96 MB`）、串行 vs `-MaxWorkers 2` 逐字节一致、探测下放（作业文件 `probe` 全为 null、多帧 GIF 在 worker 里被判跳、串/并发状态与宽高一致、`-WhatIf` 仍由父进程探） | 已交付（15 组 / 49 项，2026-12-08 在 pwsh 7.6.4 + libvips 8.18.8 上 41 PASS / 0 FAIL；V3.29.29 追加「探测下放」5 项；V3.29.133 追加「峰值锚点」3 项；V3.29.136 追加「16-bit 位深保持」5 项并修复 16-bit PNG 位深降级） |
| `Test-Image-Metadata.ps1` | 灰度保持 1 band `b-w`、CMYK 保持 4 band（不自动转 sRGB）、alpha 保留且报表 `HasAlpha=True`、EXIF Orientation=6 被 autorot 摆正（宽高互换）并归一为 1、重编码后 IFD0 的 Make/Model/DateTime 原样保留、XMP APP1 与 IPTC APP13 经 `--keep all` 重编码后内容不丢；V3.29.139 新增 CMYK 显式转 PNG 记账（manifest 三字段 `sourceInterpretation`/`outputInterpretation`/`colorConversion=naive-cmyk-to-srgb`、summary `colorConversions`、事件 `color-conversion-naive-cmyk`、退出码 0）；V3.29.140 新增合成 XMP GainMap 标记样本保护性跳过（`SKIPPED_POLICY_PASSTHROUGH`、无产物、事件 `file-skipped-gainmap`、退出码 0） | 已交付（25 项，2026-12-25 全绿；真实 Adobe Camera Raw GainMap 样片另做过手工实测，见验证矩阵 §2；1-bit 仍待验；ICC 已手工复核保留字节数、16-bit 由 Image Regression 覆盖） |
| `Test-Image-Format-Safety.ps1` | GIF/APNG/动画 WebP 整体跳过、零字节判 FAILED 且无产物、截断文件结论与产物一致、尾部垃圾仍 `FULL_DECODE`、伪装扩展名判 `SKIPPED_FORMAT_MISMATCH`、`-RequireCompleteFile` 打开后截断源 `FAILED` 且无产物 | 已交付（25 项，2026-12-08 全绿；V3.29.27 追加 APNG 无法确认与磁盘预检） |
| `Test-Image-Filename.ps1` | 中文/空格/`[]`/`%`/大写扩展名/嵌套中文目录均 `SUCCESS` 且基名不变形、大写扩展名落小写、全角句点伪扩展名不算候选（exit 2）、怪文件名幂等续跑、超过 260 字符长路径 `SUCCESS` 且产物落盘 | 已交付（13 项，2026-12-25 全绿；长路径由 V3.29.138 修复） |
| `Test-Image-Source-Output.ps1` | `-OutputMode` 参数定义（ValidateSet + 默认 external）、external 回归（镜像结构 + `<base>.<ext>` 不变）、source 产物落源文件父目录 `<base>.optimized.<ext>`、sidecar `outputMode=source`、重跑 `.optimized.*` 排除且 `SKIPPED_EXISTS` 字节不变、source+`-OutputPath` 同传拒绝、`photo.jpg`/`photo.jpeg` 同映射冲突编码前终止、显式 `.optimized.` 输入拒绝；V3.29.20 追加集中清单（`-ManifestDirectory` 1 份/旁路 0 份）与无主产物规则（`-Overwrite` 跳过、`-ReplaceUntracked` 替换） | 已交付（27 项，2026-12-08 全绿；V3.29.27 追加重叠输入去重，V3.29.28 追加 source 模式输入根锁 3 条） |
| `Test-Image-Timeout.ps1` | 用 csc 现编 vips/vipsheader 桩（非 `--version` 调用睡 10 分钟）：每文件超时、批次不中断、无产物、无 `.partial`、无孤儿进程、总耗时按 `-FileTimeoutSeconds` | 已交付（8 项，2026-12-01 全绿） |
| `Test-Image-Tiff.ps1` | 单页 TIFF（8 位 RGB / 灰度 / alpha / CMYK / 16 位）默认落 PNG 且位深·通道·interpretation 符合预期、不回写 `.tif`、多页 `SKIPPED_ANIMATED_OR_MULTIPAGE` 且不出首页、显式 `-TargetFormat JPEG` 受 alpha 底色规则约束、`.TIFF` 大小写与 TIFF 扩展名伪装 JPEG | 已交付（21 项，2026-12-01 全绿） |
| `Test-Image-Bmp.ps1` | 手写 1/8/24/32 位 BITMAPINFOHEADER：默认落 PNG 且统一 8 位 srgb、正负 `biHeight` 两种行序产出 SHA-256 相同、32 位 alpha 保留（4 band + `HasAlpha` + alpha 均值 159.5）、1 位调色板展开为 RGB、显式 `-TargetFormat JPEG` 受 alpha 底色规则约束、`.BMP` 大小写与 BMP 扩展名伪装 JPEG | 已交付（17 项，2026-12-01 全绿） |
| `Test-Image-Heif-Avif.ps1` | AVIF 默认落 JPEG（含 `LargerThanSource` 如实记录与 `file-output-larger-than-source` WARN 事件）、带 alpha 不给底色时逐文件 `FAILED` 且 0 产物、给白底转 JPEG、显式 PNG 保 4 band alpha、`ftyp heic/heif` 容器保持 `SKIPPED_UNSUPPORTED_FORMAT`、PNG 内容伪装 `.avif` | 已交付（16 项，2026-12-01 全绿） |
| `Test-Image-Benchmark.ps1` | 基准脚本冒烟：三份报告落地、CSV 行数=格数、必需列齐全、压缩率与字节数自洽（±0.02）、每格文件数、JSON 汇总字段、Markdown 表头与变体行、FFmpeg 缺失时降级 SKIP、`-NoQualityMetric` 全 SKIP 且不写画质值、`run-*` 默认清理而报告保留 | 已交付（14 项，2026-12-01 全绿） |
| `Test-Resume-Fingerprint.ps1` | 视频与图片两侧的续跑指纹口径（同长同 mtime 篡改、`metadata` 弱口径、旧清单兼容；V3.29.147 追加 `sample` 第三档、hash↔sample 清单兼容、图片 metadata 清单兼容、图片源读锁） | 已交付（38 项，2026-12-27 全绿） |
| `Test-Stability-Bounds.ps1` | 空输入不悬空、强杀接管互斥量、完整性门禁 fail-closed、静态无界等待检查（跨两条流水线） | 已交付（12 项，2026-12-03 全绿） |
| `Test-Manifest-Migration.ps1` | 旧清单指纹补写工具的安全边界（只补同源条目、拒绝时零改动、补写后真复用） | 已交付（28 项，2026-12-05 全绿） |
| `Test-Media-Contract.ps1` | 两个主脚本与 `Search-Logs.ps1` 的状态枚举/报告列/日志命名/退出码/清单后缀/profile 白名单一致 + 并发参数与三层限流 + policy 参数随作业下发 + 跳过判定顺序（HEVC 跳过先于 field_order 读取与 idet 探测）（AST 静态校验，无需 FFmpeg 或 vips） | 已交付（71 项，2026-12-27） |
| `Test-Audio-Routing.ps1` | 音频引擎探测与预设路由：参数块 AST（`-OutputMode`/`-Preset` ValidateSet 与默认值）、WAV→`PLANNED`/flac、有损 MP3→`SKIPPED_ALREADY_LOSSY`、裸 FLAC→`SKIPPED_ALREADY_OPTIMAL`、损坏文件→`SKIPPED_UNSUPPORTED` 且 Reason 带原因、attached_pic 封面 MP3 不算视频流、MKA 双 FLAC 轨→`PLANNED` 且 `AudioTracks=2`、本工具产物（`.archive.flac` 等）不进候选、`portable-aac`/`compact-opus`/`preserve` 路由、external 缺 `-OutputPath` 与 source+`-OutputPath` 同传均拒绝 | 已交付（15 项，2026-12-05 全绿） |
| `Test-Audio-Encode.ps1`（34 项） | 音频引擎编码/验证/发布：external archive 镜像产物 + CSV 行 `COMPLETED`/`OutputBytes`/`GainPercent`、sidecar 字段齐全、测试侧独立 framemd5 一致、CSV/JSONL/summary 三件套；重跑 `SKIPPED_EXISTS`、删 sidecar `SKIPPED_UNTRACKED_EXISTING` 不覆盖 exit=1；`-Overwrite` 覆盖发布（产物内容更新、sidecar 换新源、无备份残留）；source 模式；`-AudioMinGainPercent 99` 与白噪声变大→`SKIPPED_LOW_GAIN`/`LargerThanSource=True` 零产物；1MHz WAV 失败→`FAILED` 只清本 RunId partial；`portable-aac` 发布；MKA 封面保留 attached_pic；编码期间同字节数同 mtime 改写源→`FAILED` 零产物（V3.29.19 源指纹）；V3.29.20 追加无主产物 `-Overwrite` 跳过/`-ReplaceUntracked` 替换、`-ManifestDirectory` 集中清单；V3.29.21 追加升级形态读回退（旧旁车 + 空集中目录 → `SKIPPED_EXISTS`）与集中发布后清理旁车旧清单；V3.29.34 追加 `-ResumeFingerprint metadata` 续跑复用（sidecar `fingerprintMode=metadata`、无哈希）与切回 `hash` 判 stale；批量首文件必失败→`FAILED` 不中断、其余 `COMPLETED`、报表 3 行（V3.29.42 per-file 隔离用例）；V3.29.105 起集中清单用例断言首跑退出码为 0 并在失败时给出错误首行；V3.29.147 追加 `-ResumeFingerprint sample`（sidecar `fingerprintMode=sample`/`source.sampleSha256` 64 位/`source.sha256` 留空、未改动复用、同大小同 mtime 篡改 stale、切回 hash 判 stale、hash 清单在 sample 下复用）与 hash/sample 源读锁（`source-lock-acquired` + `publish-source-rehash-skipped`、外部改写被共享冲突挡住且源哈希不变照常发布、写占用记 `source-lock-unavailable` 且不记 skipped），Run J 改为"读锁挡住外部改写"语义 | 已交付（34 项，2026-12-27 全绿） |
| `Test-Queue-Machine-Interface.ps1` | 三引擎队列机器接口：`-QueueJobId`/`-QueueProgressPath`/`-QueueResultPath`/`-CancelFilePath` 四参数——progress JSONL（stage/percent/fps/speed/etaSeconds/encoder/sourceBytes/outputBytes/timestampUtc/jobId）字段齐全且 percent 单调不减、result JSON（exitCode/status/output/skipReason/manifestPath/validationLevel/jobId/runId）`completed`/`exitCode=0`、`QueueJobId` 为空时路径参数全部失效（CLI 行为不变）、编码中途 cancel → `exit=90` + `cancelled` + 0 个 `.partial.` + 源不变、progress/result 目录写入失败只记 WARN 事件不影响真实退出码；V3.25.0 追加 `-InputListPath` 列表模式（注释/空行/重复条目忽略、`files[]` 两条逐文件结果）与 `-InputPath`/`-InputListPath` 互斥（同时给或都不给都报错退出）；V3.25.1 追加 Run 10 `-MirrorRoot`（同批含子目录时 `out\a1.archive.flac` + `out\sub\a1.archive.flac`、单独跑子目录文件仍落 `out\sub\a1.archive.flac`、不给根时退回自动根、根不是祖先报错、目录模式传根报错） | 已交付（38 项，2026-12-05 全绿） |
| `Test-Queue-History.ps1` | 已处理文件列表与检索（V3.29.50）：构造一份快照（当前批次 + 2 个历史批次、4 个终态段）后跑 `fbe-queue history`，验证只收终态段、当前批次与历史按 Id 去重、按完成时间新→旧、`--status` 的前缀语义（`SKIPPED` 命中 `SKIPPED_*`、`SKIP` 不命中）、路径关键字 / `--batch` / `--kind` / `--mode` / `--since` / `--until`、`--limit` 截断、`--json` 的 ratioPercent/seconds/inputs 字段口径、表格列与空结果提示、非法时间报用法错 | 已交付（14 项，2026-12-08 全绿） |
| `Test-Upload-Fit.ps1` | 上传体积压缩 `Compress-AudioForUpload.ps1`：AST 抽取 `Get-NearestMp3Kbps`/`Get-UploadPlan` 纯函数单测（码率档位与脚本声明一致、64→64 / 50→48 / 7→8 / 400→320、6.7 小时录音单文件 64k、按上限反推更低码率且落在合法档、下限放不下时切片且片数足够、`-SplitMode never` 判不可行、时长/上限为 0 与上下限倒挂不可行）；端到端（合成 90 s 320k 样片、未超上限零产物、`-WhatIf` 零产物、切片每片不超上限且各片时长累加≈90 s、重跑 `SKIPPED_EXISTS`、默认落 `<输入根>\压缩`、产物目录不进候选、CSV 报表列齐全）；V3.29.30 追加（`-TimeoutSeconds` 默认 120、per-file 兜底与 `Publish-UploadFile` 结构在位、源体积落在 0.97×~1.0× 上限之间不重压、多音轨源告警且照常产出、`-Force` 覆盖走原子发布且无备份/临时残留） | 已交付（36 项，2026-12-10 实测重跑全绿） |

### 10.6 实现顺序与红线

顺序：Phase 0 能力验证（完成）→ 单图（完成）→ 批量/多根/预检（完成）→ 续跑与验证（Phase 2，完成）→ 日志与 `Search-Logs`（Phase 3，完成）→ 编排与文档 → 基准。

红线（违反任一条即不算完成）：

1. 源文件不写、不删、不改名；没有任何 `Remove-Item`/`Move-Item` 指向源。
2. 最终目标只在验证通过后被替换；失败只留临时文件（或按开关保留并标记）。Phase 1 的做法是先写同目录临时名，回读校验通过后 `Move-Item -Force` 落位。
3. 预检与正式处理必须调用同一个路径推导函数。
4. 动画/多页不确定时跳过，不"取第一帧"。
5. 未指定背景色的透明图转 JPEG 必须拒绝。
6. 图片 manifest 不复用 `kitVersion=3.8`，不冒充"已完整解码"：图片侧独享 `schemaVersion` + `imagePolicyVersion`，验证等级按 `verification.fullDecodeVerified` 单独记，`STRUCTURE_ONLY` 不会因为续跑升级成 `FULL_DECODE`（只有 `-VerifyExistingDecode` 真跑过才升级）。

### 10.7 手工验证矩阵（Phase 1 + Phase 2）

图片侧自动化回归现已覆盖本表绝大部分场景（见 §10.5）；下表是 2026-12-01 在 Windows + pwsh 7.6.4 + libvips 8.18.8 上逐项实跑的手工基线，改代码后仍用于人工抽查：

| 场景 | 样本 | 期望 / 实测 |
|---|---|---|
| 单目录 photo 档 | 10 个混合样本 | 4 成功、5 跳过、1 失败（`trash.jpg`），exit=1 |
| 体积效果 | Q95 738 KB 照片 / WebP 288 KB | 177.73 KB（75.9%）/ 100.70 KB（65.1%） |
| EXIF orientation=6 | 1200×800 rot6 | 输出 800×1200，orientation 归一为 1 |
| 动画 | `anim.gif`（5 帧）、`anim.png`（APNG） | 均 `SKIPPED_ANIMATED_OR_MULTIPAGE`，APNG 靠自扫 `acTL` 拦下 |
| 伪装扩展名 | `fake.jpg`（实为 PNG） | `SKIPPED_FORMAT_MISMATCH` |
| 垃圾字节 | `trash.jpg`（500 B） | `FAILED`，不喂 vips |
| 不支持格式 | `scan.psd` | `SKIPPED_UNSUPPORTED_FORMAT` |
| 认识但不支持的扩展名 | `.psd` / `.svg` / `.tga` / `.dng` / `.pdf` | 全部 `SKIPPED_UNSUPPORTED_FORMAT`，**不送进 libvips**（不再误报"可能已损坏"） |
| 目标撞车 | `photo.jpg` + `photo.png` 都转 PNG | 编码前整批抛错，`-Overwrite` 也不放行 |
| 多根同叶名 | 两个 `2026` 目录 | 不给 `-InputName` 时抛错；给了则按标签分层 |
| 续跑/覆盖 | 同输出目录再跑一次 | `SKIPPED_EXISTS` 并带验证等级；加 `-Overwrite` 覆盖 |
| 递归 | `sub\nested.jpg` | 不带 `-Recursive` 10 个候选，带上 11 个并镜像子目录 |
| 透明转 JPEG | `icon.png` RGBA | 不给 `-AlphaBackground` 启动即 throw；给 `"255 255 255"` 后 1.85 MB→148 KB、3 band |
| 缩放 | `-MaxLongEdge 800` | 2400×1600 → 800×533 |
| graphics 档 | 同批样本 | JPEG `SKIPPED_POLICY_PASSTHROUGH`；PNG c9；WebP lossless 变大 → `SKIPPED_NOT_SMALLER` |
| 元数据 | 注入 3144 B ICC、EXIF | 产物 ICC 仍 3144 B，EXIF 保留 |
| 空目录 | 空输入 | exit=2 |
| 超时 | 8000×6000 PNG + `-FileTimeoutSeconds 1` | 约 1.2 s 终止进程、`FAILED`、无残留产物、exit=1 |
| `-WhatIf` | 任意目录 | 只列清单，不建输出目录、不写文件 |

Phase 2 追加的续跑与记账项：

| 场景 | 操作 | 期望 / 实测 |
|---|---|---|
| 首次运行 | 10 个样本跑到空输出根 | 4 份产物各有 `.image-batch.json`；CSV 表头 + 行、summary 含 `statusBreakdown`/`validationBreakdown` |
| 原样重跑 | 不删任何文件 | 4 个成功项全 `SKIPPED_EXISTS`，验证等级 `FULL_DECODE` |
| 只改源 mtime | 内容不变，改 `LastWriteTimeUtc` | 仍 `SKIPPED_EXISTS`（走 SHA-256 相等路径） |
| 源内容变了 | 源文件中间一字节取反（长度不变） | `SKIPPED_STALE_EXISTING`，Reason 指出 mtime 与 SHA-256 均不同 |
| 策略变了 | `-Profile graphics` 去复用 photo 产物 | `SKIPPED_STALE_EXISTING`（签名不匹配） |
| 删清单 | 删掉 `.image-batch.json` 留产物 | `SKIPPED_UNTRACKED_EXISTING` |
| 产物截断 | 把 6 MB 产物截到 1000 B | `SKIPPED_INVALID_EXISTING`（字节数与清单不符），exit=1 |
| 产物同长度损坏 | 中段写零、字节数不变 | 不加开关 → `SKIPPED_EXISTS`（只做结构校验）；加 `-VerifyExistingDecode` → `SKIPPED_INVALID_EXISTING`（解码失败退出码 -1073740791） |
| `-NoDecodeVerify` | 新输出根 + 该开关 | 成功但清单 `STRUCTURE_ONLY`、`decodeVerifySkipped=true` |
| 升级验证等级 | 对上一行加 `-VerifyExistingDecode` | `SKIPPED_EXISTS`，清单升为 `FULL_DECODE` 并刷新时间戳 |
| `-Overwrite` | 已有产物 + 该开关 | 无条件重压，`SUCCESS` 并刷新清单 |
| 输出根被占 | 另一进程持有同名 Global 互斥量 | 整批 `SKIPPED_LOCKED`、exit=0，不写任何产物 |
| 互斥量释放后 | 占用进程退出后再跑 | 正常处理（验证过不会"降级 Local 蒙混过去"） |

并发（`-MaxWorkers`）追加项：

| 场景 | 操作 | 期望 / 实测 |
|---|---|---|
| 串行 vs 并行一致性 | 8 张 24MP JPEG，`-MaxWorkers 1` 与 `4` 各跑一次（不同输出根） | 耗时 4.4 s / 3.3 s；8 份产物 SHA-256 逐字节相同；CSV 行序与串行一致 |
| 三层限流 | 16 逻辑核、9.78 GB 空闲，`-MaxWorkers 16` | 先被 CPU 削到 8（`workers-cpu-capped`），再被内存削到 6（`workers-memory-capped`）；summary 记 `maxWorkers=16`、`effectiveWorkers=6` |
| 多根 + 标签并发 | `-InputPath A,B -InputName albumA,albumB -MaxWorkers 2` | 按标签落 `albumA\`/`albumB\`，两 worker 各自处理的文件不串位 |
| 预检跳过项 | 混入 `photo.bmp`（不支持） | 由父进程就地出行 `SKIPPED_UNSUPPORTED_FORMAT`，不占 worker |
| 并发续跑 | 对并发产物原样重跑 | 全部 `SKIPPED_EXISTS`、exit=0（父进程只做扫描、预检与格式推导，续跑判定在 worker 内逐文件执行） |
| worker 被强杀 | 运行中 `Stop-Process` 杀掉一个 worker | 该片 4 行按 `FAILED` 记账（原因指向 `worker-image-*-w<i>.console.log`）、其余 4 行 SUCCESS、exit=1 |
| 父进程被强杀 | 运行中杀掉父 pwsh | 6 s 后无残留 worker（子进程每文件前查父 PID，消失即 `exit 1`） |
| 并发期间第二实例 | 第一批并发运行中，对同一输出根再起一批 | 第二批整批 `SKIPPED_LOCKED`、exit=0（父进程持锁，worker 不参与抢锁） |

### 10.8 参数落点（图片侧，V3.29.81 逐参数核对）

与 §6 的视频侧同口径：每个参数写清「校验/默认 → 生效点 → 进不进清单 → 进不进 CSV」。图片侧的清单是 `<产物>.ffmpeg-batch.json`（`Write-ImageManifest`），CSV 列由 `New-Row` 一张表定义（`Source`…`CompletedAt` 共 24 列）。

| 参数 | 校验 / 默认 | 生效点 | 进清单 | 进 CSV |
|---|---|---|---|---|
| `-InputPath` | `string[]`，默认空；与 `-InputListPath` 二选一，都给或都不给启动即抛错 | 顶层输入规格段：单文件 / 扫目录（`-Recursive` 决定深度）→ `$script:InputSpecs`；`Assert-NoOutputCollision` 做输出碰撞预检 | 否 | `Source`、`RelativePath` |
| `-InputListPath` | `string`，默认空；UTF-8 一行一个路径，空行与 `#` 跳过，条目去重 | 顶层列表装载段（在输入规格装配之前）：不扫目录，整批共用一个镜像根，`Label` 留空 | 否 | `Source`、`RelativePath` |
| `-MirrorRoot` | `string`，默认空；只在 `-InputListPath` 下有效，必须是绝对路径且是每条目的父目录或更上层 | 顶层镜像根解析 → `Get-ImageOutputTarget`：决定产物相对路径，队列分块派发靠它保证布局稳定 | 否 | `Dest` |
| `-OutputPath` | `string`，默认空（`OutputMode=external` 时的输出根） | 顶层输出目标 → `Get-ImageOutputTarget`；`Assert-NoOutputCollision` 预检 | 否 | `Dest` |
| `-OutputMode` | `ValidateSet`：`external`（默认）/ `source`；`source` 下不允许同时给 `-OutputPath` | 顶层输出目标 → `Get-ImageOutputTarget`；`Invoke-OneImage` 与 `Invoke-ImageWorkerBatch` 各自处理发布落点；清单 `outputMode` | 是（`outputMode`） | `Dest` |
| `-Profile` | `ValidateSet`：`photo`（默认）/ `graphics` | 顶层 profile 表 → `Get-SaveArguments`（Q/effort/lossless/exact）与 `Get-PolicyDescriptor`；子进程按 `-Profile` 透传 | 是（`profile`） | `Profile` |
| `-TargetFormat` | `ValidateSet`：`Source`（默认）/ `JPEG` / `PNG` / `WebP` | `Get-ImageTargetFormat` 先定有效格式 → `Get-PolicyDescriptor` / `Get-PolicySignature`（会改变产物字节的决策）→ `Get-SaveArguments` | 是（`output.format`、`policySignature`） | `TargetFormat` |
| `-Quality` | `ValidateRange(0,100)`，默认 `0` = 用 profile 值 | `Get-SaveArguments`（Q 与 compression/effort 的组合）＋ `Get-PolicyDescriptor` | 是（经 `policySignature`） | 否 |
| `-MaxLongEdge` | `ValidateRange(0,10000)`，默认 `0` = 不缩 | `Invoke-OneImage` 的缩放决策（只缩不放，长边为准）＋ `Get-PolicyDescriptor` | 是（经 `policySignature`） | `OutputWidth`、`OutputHeight`（实际值） |
| `-MinGainPercent` | `ValidateRange(0,100)`，默认 `3`（**与视频侧默认 5 不同**）；显式 `0` 关闭 | `Invoke-OneImage`：发布前按真实体积判收益，不达标落 `SKIPPED_NOT_SMALLER` 且不发布临时产物 | 否 | `Status`、`Reason`、`ReductionPercent` |
| `-AlphaBackground` | `string`，默认空（如 `#FFFFFF`）；目标不支持 alpha 又读到透明区时必填 | `Invoke-OneImage` 合成底色（不给就按策略拒绝，fail-closed）＋ `Get-PolicyDescriptor` | 是（经 `policySignature`） | `HasAlpha`（源侧实况） |
| `-InputName` | `string[]`，默认空；给了就必须与 `-InputPath` 数量一致（数量不等启动即抛错） | 顶层输入规格段：逐条覆盖 `Label`（CSV 的显示名来源） | 否 | `RelativePath`（间接） |
| `-Recursive` | switch | 顶层扫目录的深度开关（`InputListPath` 模式下无效） | 否 | 否 |
| `-Overwrite` | switch；只覆盖"本工具自己做出来的产物" | `Invoke-OneImage` 的既有产物判定与发布段（`Get-ResumeDecision` 的上游） | 否 | `Status`（`SKIPPED_EXISTS` 与否） |
| `-ReplaceUntracked` | switch；源目录输出下才有效（`-OutputMode source`） | `Invoke-OneImage` 发布段：替换"没有本工具清单的同名产物"（临时文件 + 原子替换，失败回滚） | 否 | `Status` |
| `-KeepFailedTemp` | switch | `Invoke-OneImage` 失败清理段：保留临时产物便于排查（默认清理） | 否 | 否 |
| `-WhatIf` | switch | 顶层：只打印决策、不写产物；`Assert-NoOutputCollision` 仍照跑 | 否 | 否 |
| `-NoDecodeVerify` | switch | `Invoke-OneImage`：跳过全解码校验，清单只记结构校验 | 是（`verification.decodeVerifySkipped`） | `ValidationLevel` |
| `-VerifyExistingDecode` | switch | `Invoke-OneImage`：对既有产物也做一次全解码校验 | 是（`verification.fullDecodeVerified`） | `ValidationLevel` |
| `-RequireCompleteFile` | switch | 顶层稳定判定：源还在被写入就不收（不指定时按窗口等） | 否 | `Status`（`SKIPPED_*`） |
| `-ResumeFingerprint` | `ValidateSet`：`hash`（默认）/ `sample`（V3.29.147）/ `metadata` | `Get-ResumeDecision` 的源指纹口径（`hash` 比 `source.sha256`，`sample` 比 `source.sampleSha256` 或对 hash 清单退回全量复核，`metadata` 退回大小+mtime（图片 `metadata` 清单仍写全量 `source.sha256`，只在 mtime 变了时拿它复核；不加锁、发布前不复核））；`New-Row` 记进行；`hash`/`sample` 口径下处理前在 Invoke-OneImage 取源文件 `FileShare` 的 `Read` 读锁并持到发布完成（V3.29.147，`source-lock-acquired` / `publish-source-rehash-skipped`；`source-lock-unavailable` 回退二次复核） | 是（`fingerprintMode`） | `FingerprintMode`、`SourceSha256` |
| `-MaxWorkers` | `ValidateRange(1,16)`，默认 `1`（串行） | 顶层 → `Get-EffectiveWorkerCount`（三层限流：CPU/内存/上限）→ `Invoke-ImageWorkerBatch` 起 N 个子进程 | 否 | 否（`workers-*` 事件记削减原因） |
| `-VipsPath` | `string`，默认空（按 `VIPS_HOME` 与 PATH 查） | `Resolve-VipsTools`：定位 `vips.exe` 与版本；子进程按 `-VipsPath` 透传 | 是（`tool.vipsPath`、`tool.vipsVersion`） | 否 |
| `-FileTimeoutSeconds` | `ValidateRange(1,1800)`，默认 `600` | `Invoke-OneImage`：每次 `vips` 调用与全解码校验的单文件超时（超时判 `FAILED` 并落 `file-exception`） | 否 | `Status`、`Reason` |
| `-ExitWithCode` | switch | 顶层末尾：按汇总结果 `exit`（默认只写 `$global:` 退出码） | 否 | 否 |
| `-QueueJobId` | `string`，默认空；非空才激活下面三个队列参数 | `Write-QueueProgress` / `Write-QueueResult` / 取消检查点；队列靠它把进度与队列侧 jobId 对上 | 否 | 否 |
| `-QueueProgressPath` | `string`，默认空 | `Write-QueueProgress`：progress JSONL 追加写（`probe`/`encode`/`verify`/`publish`/`completed`/`cancelled`，percent 单调不减） | 否 | 否 |
| `-QueueResultPath` | `string`，默认空 | `Write-QueueResult`：结束时原子写一次 result JSON（`files[]` 与 CSV 同源） | 否 | 否（result JSON 里的 `files[]`） |
| `-CancelFilePath` | `string`，默认空 | 顶层取消检查点：文件出现即在下一个检查点以 `90` 退出，已发布产物保留 | 否 | `Status`（`Cancelled`） |
| `-WorkerJobsFile` | `string`，默认空；**内部参数**，只由父进程传给 `-File` 子进程 | `Invoke-ImageWorkerBatch`：父进程写作业清单，子进程据此取自己的那一片 | 否 | 否 |
| `-WorkerIndex` | `ValidateRange(0,63)`，默认 `-1`；内部参数 | `Invoke-ImageWorkerBatch`：当前子进程的序号（决定合并顺序） | 否 | 否 |
| `-WorkerCount` | `ValidateRange(0,64)`，默认 `0`；内部参数 | `Invoke-ImageWorkerBatch`：并发总数，用于进度百分比与合并校验 | 否 | 否 |
| `-WorkerResultFile` | `string`，默认空；内部参数 | `Invoke-ImageWorkerBatch`：子进程写回自己那几行，父进程按原顺序合并，缺行补 `FAILED` | 否 | 否 |
| `-RunIdOverride` | `string`，默认空；内部参数 | 顶层 RunId 装配：子进程沿用父进程的 RunId，保证日志/清单同一批 | 是（`runId`） | 否 |
| `-WorkerParentPid` | `ValidateRange(0,2147483647)`，默认 `0`；内部参数 | `Invoke-ImageWorkerBatch`：子进程 watchdog 盯父进程，父进程没了就收尾退出（`worker-parent-gone`） | 否 | 否 |
| `-LogDirectory` | `string`，默认空（`%LOCALAPPDATA%\FFmpegBatchEncoder\logs\image\<runId>`；队列传 `<队列日志根>\jobs\<jobId>`） | 顶层日志目录解析（`batch-*.log`、`events-*.jsonl`、`report-*.csv`、`summary-*.json` 全落这里；建不出来降级 `%TEMP%` 并写 `log-dir-fallback`） | 否 | 否 |
| `-ManifestDirectory` | `string`，默认空（V3.29.14 起） | 空 = 清单写 `<产物>.ffmpeg-batch.json`；给定时集中到该目录、文件名带产物路径哈希；读、写、产物排除扫描走同一落点（`Get-ManifestPath`） | 是（清单文件本身的位置） | `Manifest` |

图片侧的 `policySignature` 覆盖"会改变产物字节"的决策：`Profile`、`Quality`、`MaxLongEdge`、`TargetFormat`、`AlphaBackground`（见 `Get-PolicyDescriptor`）。改这些值会让既有清单失配、下次按新策略重判；改发布策略（`-Overwrite` / `-ReplaceUntracked`）不影响签名。

## 11. 队列前端（`queue/`，C#，V3.25.0 起）

引擎之外的第二套代码：常驻队列（默认单类型，可选混合模式），源码在 `queue/`，使用说明见 `queue/README.md`。
混合模式的需求边界见 `docs/PRD-V3.26.0-MIXED-BATCH.md`，流程图与关键代码位置表见 `docs/MIXED-BATCH-FLOW.md`。引导式流程的需求、界面与流程图见 `docs/PRD-V3.28.0-GUIDED-FLOW.md`、`docs/DESIGN-UX.md`、`docs/GUIDED-FLOW.md`；`PreflightService` / `fbe preflight` 自 V3.29.0 起已实现，V3.29.13 补"计划失败不阻断开始"与取消。
它是**前端**，只通过三个引擎的队列参数（`-QueueJobId` / `-QueueProgressPath` / `-QueueResultPath` /
`-CancelFilePath`，V3.25.0 起加 `-InputListPath` / `-MirrorRoot`）驱动引擎，不改引擎的编码行为。

<!-- queue-selftest: core=299 engines=322 -->

| 文件 | 职责 | 改动时的连带面 |
|---|---|---|
| `Fbe.Queue.Core/QueueService.cs` | 队列门面与只读入口（V3.29.126 Phase 2 拆分后本文件 320 行）：保留字段 / 构造 / GPU 属性 / Runner / LogDirectory / ProgressSaveThrottleSeconds、只读视图与 `QueryHistory` / `ApplyPlan` / `StartWorker` / `IsWorkerRunning` / `Shutdown` / `Dispose`；其余职责拆到 partial：`QueueService.Lifecycle.cs`（状态机/对账/取消/重试/保留/排序分组）、`QueueService.Gpu.cs`（GPU 采样宿主接管）、`QueueService.Worker.cs`（单 Worker 循环与迭代）、`QueueService.Outcome.cs`（组结果入账/字段回填/快照落盘重试）、`QueueService.Progress.cs`（逐文件进度落盘与汇总重算）、`QueueService.Intake.cs`（入队车道）、`QueueService.Settings.cs`（设置块）。评估 3.4 收敛：公开 `CurrentBatch` / `Defaults` / `RunningSegment` / `SegmentsSnapshot` / `History` 一律返回深拷副本（改返回值不影响队列内部），内部 live 引用 `LiveCurrentBatch` / `LiveDefaults` 仅 `SelfTest` 注入状态使用；`ViewSnapshot()` 深拷路径不变 | 任何状态机改动都要跑 `fbe-queue selftest`（核心 299 项）；公开访问器禁止再返回内部可变对象（自检有脱钩断言）；拆 partial 时状态字段与 `_gate` 必须留在本文件；`Add(..., cancellationToken)` 把取消传进导入扫描；`LogDirectory` / `TrySetLogDirectory` / 清单目录解析 / 构造期 `modes-file-rejected` 逻辑保持原位 |
| `Fbe.Queue.Core/QueueService.Intake.cs` | 入队车道（V3.29.58，ARCHITECTURE §4.2 第 1 行）：`Add`（未选输出方式就拒绝 → 锁外扫描 → 锁内 `ApplyAddLocked` → 写快照/事件/信号）、`ApplyAddLocked`（二次去重、按模式筛类型、混合确认、建批/追加）、`ApplyMirrorRootLocked`（划镜像根，不在根下逐项拒绝）、`KnownPaths(Locked)`、`DescribeRejectedKinds` / `RejectTail` / `BuildNoCandidateMessage` / `ReasonLabel`（10 个 `RejectReason` 全有中文文案，V3.29.58 补 `OutputRootLocked`） | 只拆文件不拆类型：状态字段与 `_gate` 仍在 `QueueService` 上，扫描必须在锁外、`ApplyAddLocked` 必须在锁内；新增 `RejectReason` 要同步 `ReasonLabel`（自检会红） |
| `Fbe.Queue.Core/QueueService.Lifecycle.cs` | 队列生命周期与选择策略（V3.29.126 从 `QueueService.cs` 拆出，约 510 行）：`Reconcile` 崩溃对账、`Start` 放行、`CanWriteDirectory` / `TryProbeDirectory` 写探针、`Pause` / `KillCurrent` / `CancelCurrent` / `DescribeGroup` / `WriteCancelFile` / `CancelBatch` / `RetryFailed` / `ClearFinished` / `ArchiveIfFinishedLocked`、排序与分组 `OrderPending`（`OrderPolicy`）/ `EncoderRank` / `KindRank` / `PickGroup`（同类型同卷）/ `SegmentVolume`、`FindBatchByIdLocked` / `ApplyRetentionLocked` / `MigrateMirrorRoot` | 状态转换必须持 `_gate`；与 `QueueService.Worker` / `Outcome` 共享状态字段，改语义要跑核心 299 项自检 |
| `Fbe.Queue.Core/QueueService.Gpu.cs` | 旁路 GPU 采样接管（V3.29.126 从 `QueueService.cs` 拆出，约 121 行）：`StartGpuSampler` / `StopGpuSampler` / `BackfillGpuSample`；V3.29.132 起与引擎侧采样互斥（控制采样优先跳过队列采样，纯观测时抑制引擎 `-GpuUtilObserve`） | 任何改动不能影响编码派发；涉及 `GpuSamplerHost` 生命周期的 `selftest`「GPU 采样」组必须全绿 |
| `Fbe.Queue.Core/QueueService.Worker.cs` | 单 Worker 循环（V3.29.126 从 `QueueService.cs` 拆出，约 195 行）：`WorkerLoopAsync` / `HandleWorkerLoopFault` / `WorkerIterationAsync`；V3.29.126 起调用 `EngineRunner.RunAsync(..., progressSync: work => { lock (_gate) work(); })`，把引擎逐行进度解析与 `OnGroupProgress` 统一收进 `_gate` | 迭代内状态读写必须持 `_gate` 或通过锁内入口；故障注入/Worker 韧性自检必须通过 |
| `Fbe.Queue.Core/QueueService.Outcome.cs` | 派发结果入账与落盘（V3.29.126 从 `QueueService.cs` 拆出，约 283 行）：`ApplyGroupOutcomeLocked` / `ClassifyFileStatus` / `SafeFullPath` / `FillFailureReasonsLocked` / `HydrateMetricsLocked` / `TryFileLength` / `MarkRejected` / `ApplyOutcomeLocked` / `TrySaveWithRetry` / `RunProgressSave` | `MarkRejected` 的整组不入账语义不能改成降级入账；快照保存重试与终态字段回填由自检直接断言 |
| `Fbe.Queue.Core/QueueService.Progress.cs` | 进度落盘与汇总刷新（V3.29.126 从 `QueueService.cs` 拆出，约 98 行）：`SaveSnapshotSafe` / `TrySaveSnapshot` / `OnGroupProgress`（终态段出现即落快照）/ `RecomputeLocked` / `Raise` / `NotifyChanged`；V3.29.126 起 `EngineRunner` 的 `progressSync` 保证进度字段与 `OnGroupProgress` 都在 `_gate` 内 | 进度持久化必须保持节流语义（`ProgressSaveThrottleSeconds`）；不能绕过 `RecomputeLocked` / `NotifyChanged` 改汇总字段 |
| `Fbe.Queue.Core/QueueService.Settings.cs` | 设置块（V3.29.62，ARCHITECTURE §4.2 第 2 行）：`ManifestDirectory` / `SetManifestDirectory`（旧目录进历史链、重写 `.legacy-dirs.txt`、写回快照）、`TrySetLogDirectory`（先探针再落，写不进去就拒绝）、`UpdateDefaults`（改默认值并把整表同步给"还没开跑的批次"）、`RestoreDefaults`（无人值守收尾只还默认值、不碰批次） | 三个例外不能动：输出方式未选时不许覆盖批次的 `OutputMode` / `OutputRoot`、`MirrorRoot` 按本批次输入重算、批次里一旦有终态段就整批冻结；`UpdateDefaults` 的同步走 `BatchSettings.CopyFrom`，漏字段由自检的反射用例点名 |
| `Fbe.Queue.Core/Modes.cs` | 模式（预设）：`video` / `video-movie` / `video-anime` / `video-anime-archive`（钉 x265，V3.29.117）/ `video-mmd` / `image` / `audio` / `mixed` → 引擎 + profile + 收益门槛 + 编码器策略 + AMF QP（V3.28.0 起从 `queue/modes.json` 读，`Modes.BuiltIn` 是同一份默认值的兜底）；`Apply` 只写自己那类字段（视频那几项走 `ApplyVideo`，混合模式复用同一段）；`SourceLabel` / `LoadError` / `LoadWarning` 报告数据文件来源、整份失败原因与被逐条跳过的条目（V3.29.26 起逐条拒收：坏条目只丢自己，其余照常生效）；V3.29.38 把四种结局写进 `Load` 的文档注释、并在 `LoadError` 里标明「已回退内置默认」——文件缺失（LoadError 空）、读不动/JSON 坏、一条都收不下都落 `BuiltIn`，后两者由 `QueueService` 写 `modes-file-rejected` 事件；`Aliases` 供命令行短名（movie / 电影 / photo / archive），`MenuLine` 供 TUI 选择列表 | 增删模式优先改 `queue/modes.json`，并同步 `Modes.BuiltIn`、`Program.Usage` 的模式表、`queue/README.md` 与 `docs/QUICKSTART.md`；`encoder` 只接受 auto / x265；profile 取值必须仍在引擎 `ValidateSet` 里 |
| `Fbe.Queue.Core/QueueStore.cs` | `queue-v1.json` 原子快照（Replace + `.bak`）、`queue-events.jsonl` 追加与 8 MiB 轮转、`jobs/` 目录；V3.29.13 起 `Load()` 区分两类失败：JSON 损坏 → 改名隔离 + 退 `.bak`，磁盘/权限/占用等 IO 失败 → 原样抛出（上层报错退出 2），**不当成"队列是空的"**；V3.29.23 起 `CurrentSchemaVersion` 是唯一版本源：更高抛 `QueueSchemaTooNewException`（不隔离、不退 `.bak`、不返回空快照），更低走 `MigrateLocked` 补版本后保存并记 `snapshot-migrated`；V3.29.24 起反序列化后做语义校验：显式 null 的集合归一化成空集合、越界整数枚举与超过 64 MiB 的快照按损坏处理（隔离 + 退 `.bak`），`SchemaVersion` 缺省为 0 不再等于"已是当前版"，写入口统一盖当前版本 | 改快照结构要兼容旧文件并在 `MigrateLocked` 里补迁移；改后缀要同步 `Retention.JobFileSuffixes`；`Load()` 的 catch 不许再包住 IO 异常，也不许把版本过新当损坏 |
| `Fbe.Queue.Core/Retention.cs` | 保留策略纯函数：`HistoryLimit = 30` 裁剪、jobs 文件删除计划 | 只认四种队列后缀，别扩成"删目录里的东西" |
| `Fbe.Queue.Core/History.cs` | 已处理文件索引（V3.29.50）：`HistoryEntry`（段粒度；`DisplayName` 多文件写"首个 等 N 个"；`RatioPercent`/`Seconds` 缺一端给 null；`Note` 取 SkipReason→FailureReason→Message；`EffectiveUtc` 完成→开始→建批）、`HistoryQuery`（Keyword/Statuses/SinceUtc/UntilUtc/BatchId/Kind/Mode/Limit，默认 300、0=不限）、`HistoryIndex.Collect`（当前批次 + 历史按 Id 去重、只收终态、按 `EffectiveUtc` 新→旧、截断）、`NormalizeStatus`（引擎 `FileStatus` 优先，否则按段状态映射）、`MatchesStatus`（完全相等或"前缀+下划线"：`SKIPPED` 命中 `SKIPPED_*`，`SKIP` 不命中）、`SplitStatuses` | 数据只来自快照，不新增持久台账、不读 `jobs/*.result.json`、不碰文件系统；新增筛法要同步 `Program.Usage`、`queue/README` 选项表与 `Test-Queue-History.ps1` |
| `Fbe.Queue.Core/ImportService.cs` | 路径/目录导入、类型识别、产物排除、稳定判定（整批一次窗口 + `StableSamples` 多次采样 + `ForceUnstable` 强制收）、可取消（`Scan(..., CancellationToken)` 在目录遍历与稳定采样间隔里都会打断） | 改排除规则要对照 `MediaKinds.IsToolOutput`；强制收的条目记在 `ImportResult.UnstableAccepted`，不能混进正常候选；取消以 `OperationCanceledException` 抛出，调用方（管道 / 界面）负责收尾 |
| `Fbe.Queue.Core/EngineRunner.cs` | 引擎运行编排器（V3.29.126 Phase 2 拆为约 628 行 + 5 个协作类）：保留 `EngineFileResult` / `RunGroup` / `EngineOutcome`、启动 pwsh 子进程、读 progress/result、取消与进程树终止（V3.29.123 统一 try/finally 所有权边界）；`RunAsync(..., progressSync)` 把整批进度解析（`EngineProgressUpdate.ApplyToGroup`）与 `onProgress` 回调包进调用方给的锁（`QueueService.Worker` 传 `lock(_gate)`），消除锁外进度写入；保留 SelfTest/Preflight 依赖的转发入口（`BuildArguments` / `ScriptResolver` / `ScriptFor` / `KindOfGroup` / `HasRunning` / `RequestCancel` / `KillTree` / `DrainWithinAsync` / `ReadErrorTail` / `ReadResult` / `CleanupRegisteredTempsAsync` / `ApplyProgressLine` / `ReadProgress` / 各超时常量）；参数拼装、结果读取、进程监督、进度模型分别见下方协作类 | 参数拼装是引擎契约的唯一出口（见 §6）；`progressSync` 必须由队列传 `_gate` 锁包装；兼容转发入口被自检与预检直接调用，删除前先改调用方；`ConflictPolicy=overwrite` → `-Overwrite`、`VideoReplaceUntracked` + 视频源目录 → `-ReplaceUntracked`、视频仅在偏离默认时追加 `-CoverPolicy` / `-LowGainRetries` 等命令行逐字兼容约束仍然成立 |
| `Fbe.Queue.Core/BatchSettingsEngineAdapter.cs` | `BatchSettings` → 引擎参数适配层（V3.29.126，从 `EngineRunner.BuildArguments` 拆出）：`IsSourceMode`、`AppendOutputArguments`、`AppendKindArguments`、`AppendPolicyArguments` 及私有视频/图片/音频参数块 | 引擎参数拼装仍以 `EngineRunner.BuildArguments` 为唯一出口；改这里必须对照 `docs/CODE-MAP.md` §6 参数落点与 `Test-NativeArgQuoting` / 引擎契约测试 |
| `Fbe.Queue.Core/EngineArgumentBuilder.cs` | 引擎命令行拼装器（V3.29.126，从 `EngineRunner.BuildArguments` 拆出）：`Build(...)` 负责输入列表文件、输出参数、调用 `BatchSettingsEngineAdapter`、队列四参数 / `-LogDirectory` / `-ManifestDirectory` | 与 `BatchSettingsEngineAdapter` 一起保持默认命令行逐字不变（自检的预检/派发/镜像根断言依赖）；不要绕过它单独拼参数 |
| `Fbe.Queue.Core/EngineProgress.cs` | 引擎进度模型与解析（V3.29.126，从 `EngineRunner` 拆出）：不可变记录 `EngineProgressUpdate`（17 个可空字段）、`TryParse`（纯 JSONL 解析）、`IsFileScopedStage`、`ApplyToGroup(RunGroup, Action<string,string>?)`（在调用方锁内应用到段，`file-start` / `file-done` / `thermal-*` / `gpu-util-*` 分支）、`NormalizeForCompare`；`Percent` 在应用时走局部变量避免改 init-only 属性 | 进度 stage 名称与引擎 `Write-QueueProgress` 对账（`Test-Docs-Consistency` 同时扫本文件与 `EngineRunner.cs`）；新增/改 stage 要同步引擎与白名单；不能在此处绕过队列锁直接改段 |
| `Fbe.Queue.Core/EngineResultReader.cs` | 引擎结果文件读取（V3.29.126，从 `EngineRunner` 拆出）：嵌套 `ResultDto`、`ReadResult`（含 `-Plan` 的 `plannedEncoder` / `sourceBytes` / `durationSeconds` / `pixelFormat` / `resolutionClass`）、`ReadErrorTail`、`StripAnsi` | 结果字段变化同步 `EngineContract` 与三个引擎脚本的 `$script:QueueContractSchemaVersion`；解析失败必须保留可读错误尾部 |
| `Fbe.Queue.Core/EngineProcessSupervisor.cs` | 引擎子进程监督（V3.29.126，从 `EngineRunner` 拆出）：`RunningJob`（改 internal）、`_running` 运行登记、`Register` / `Unregister` / `HasRunning` / `RequestCancel` / `KillTree`、静态 `ForceKill` / `TerminateJobOnly` / `DrainWithinAsync` / `SafeExitCode` / `SafeWaitForExit` / `SafePid` / `CleanupRegisteredTempsAsync` / `QuoteForLog` / `DrainAsync` / 日志串行化 `LogLine` / `LogWriteFailures` | 进程树所有权边界（启动即登记、finally 回收）不能破坏；取消/强杀/清理临时文件的断言必须通过 |
| `Fbe.Queue.Core/QueueService.Reports.cs` | 队列侧报告入口（V3.29.127 Phase 3）：`GenerateReport(batchId?, reportRoot?, probeEngines)` 按当前/批次 Id 前缀/最近历史批次生成 RunReport（输出 `AppVersion` 来自 `Program.AppVersion` 或 `PackVersion.ReadRepoVersion`），`ExportReviewBundle` 先重生成再导出（默认落 `<报告目录>/review-bundle-<RunId>.zip`），`TryWriteRunReportBestEffort` 在 Worker 整批收工与整批取消（无活动段）时 best-effort 写报告，失败只记 `run-report-failed` 事件 | 报告写入在队列锁外基于 `Batch.DeepClone()` 进行，不能改成持 `_gate` 写盘；自动生成失败绝不能影响入账/快照/释放类型锁；`batchId` 前缀解析规则与 `ResolveReportBatchLocked` 保持一致 |
| `Fbe.Queue.Core/RunReport.cs` | 批次复盘报告（V3.29.127 Phase 3，V3.29.128 批次 1 加固）：`RunReportOptions` / `RunReportResult` / `RunReportPaths.ResolveRoot`（状态目录同级 `Reports`，默认状态目录下即 `%LOCALAPPDATA%\FFmpegBatchEncoder\Reports`）、`RunReportWriter.Write`（原子写 `run-summary.json/.md`、`jobs.csv` 45 列且带 UTF-8 BOM、`events.jsonl` 统一信封、`environment.json`、`settings-snapshot.json`、`engine-versions.json`，重生成前重建 `logs/` 与 `manifests/` 并只统计本次拷入日志，manifest 同名副本加 `-2/-3` 后缀；摘要含计数/字节/收益/变大项/低收益跳过/错误 Top N/视频 FPS 与实时倍速/验证级别/GPU 采样，跳过项不计入体积与收益并单列 `skipped`；`QpI/QpP` 仅 AMF CQP 行填写，`QualityTarget` 按速率控制取值）、`ComputeSettingsSignature`（去掉输出方式/输出根/镜像根后的媒体策略 SHA-256，换报告或输出位置不改签名）、`ReviewBundleExporter.Export`（zip 排除媒体扩展名；`sanitizePaths` 把 JSON/JSONL/CSV/MD/日志/清单中的绝对路径（含正斜杠与 `file:///` 内嵌）替换为 `<abs>/文件名`，机器名 → `<host>`、`Users\<用户名>` → `<user>`） | 报告不复制媒体；改 `jobs.csv` 列或 `events.jsonl` 信封要同步 `SelfTest.Report.cs` 与 `docs/OUTPUT-AND-REVIEW-ARTIFACTS.md`；`settings-snapshot.json` 的实际编码器/参数解析字段要与三个引擎 sidecar manifest 对账；复盘包脱敏后不得出现盘符（正反斜杠）、本机绝对路径、机器名或用户名路径段；重生成清理失败只 warning 不能中断报告生成 |
| `Fbe.Queue.Core/EngineContract.cs` | 引擎机器接口的契约头（V3.29.54，§4.6）：`SupportedSchemaVersion = 1`、`NameOf(kind)`（video/audio/image，与脚本里写死的值一致）、`Inspect(schemaVersion, engine, expected)` 返回 `Verdict(Ok, Legacy, Reason)`——缺 schemaVersion 按 v0 兼容（Legacy）；带版本号但 `engine` 缺失/空白（V3.29.123 起不再放行）、主版本过高或 `engine` 与组类型不符则 `Ok=false` 并给出人话原因；同一文件里也写着"加字段不改版本，删字段/改语义才 +1" | 改引擎的 progress/result 字段就要同时改这里与三个脚本的 `$script:QueueContractSchemaVersion`；`Ok=false` 的语义是"整组不入账"（`QueueService.MarkRejected`），不许改成"降级入账" |
| `Fbe.Queue.Core/PackVersion.cs` | 包版本偏差（V3.29.55，§4.6）：`ReadRepoVersion(repoRoot)` 读 `<仓库>\VERSION.txt` 的 `Package version: x.y.z`、`Parse` 认 `V3.29.55`/`3.29`/`dev`（认不出返回 null）、`Compare` 出 `PackVersionCheck(Level=Ok/Warn/Block/Unknown)`——主次版本都同 → Ok（补丁号不同也算同代）、次版本不同 → Warn（照跑，状态行与预检警告提示）、主版本不同 → Block（派发前拒绝）、读不到 → Unknown（不阻断但说清"没比对成"） | 等级语义决定"能不能跑"：Block 必须在起进程前拦（`EngineRunner` 的单一卡点 + `Main` 对非只读命令退出 2），Warn 绝不能悄悄升级成 Block——两边同代补丁不同是常态 |
| `Fbe.Queue.Core/PreflightService.cs` | 预检（V3.29.0）：扫描 → 校验输出方式与输出根可写 → 按卷对视频跑一次 `-Plan`（复用 `EngineRunner.BuildArguments`，与派发同一条命令行）→ `PreflightReport` 汇总 GPU/CPU/跳过、源大小、估时；图片/音频只报数量（引擎 `-WhatIf` 无机器可读结果） | 命令行必须走 `BuildArguments`，否则"预检说能跑、派发跑不动"；估时是经验倍速（`EstimateBasis` 必须一起显示）；`-Plan` 的 `skipReason` 在计划态是动作标签（`ENCODE_AS_IS`/`ENCODE_WITH_SCALE`），只有 `SKIPPED_*` 才算跳过；V3.29.13 起 `-Plan` 技术性失败进 `PlanUnavailable`（不阻断开始，`Ok` 只看 `Blocking`、`PlanComplete` 看结论是否完整），全链路收 `CancellationToken`（取消即杀进程树、丢临时目录），stdout/stderr 只留末尾 8 KB 摘要 + 8 MB 落盘日志，`preflight-*` 目录留最近 20 份且不超过 7 天；V3.29.36 起降级只对可恢复故障（建目录/进程起不来）生效——`OutOfMemoryException` / `AccessViolationException` 原样上抛，不伪装成“预检不可用”；降级前把 `ex.ToString()`（带栈）追加到 `<日志根>/preflight-errors.log`（best-effort，因为紧接着的 `DiscardJobDir` 会删掉 jobDir） |
| `Fbe.Queue.Core/MediaKinds.cs` | 扩展名分类、工具产物判定、`IsUnder` / `CommonAncestor` 路径工具 | 盘根/UNC 边界都有自检盯着 |
| `Fbe.Queue.Core/Models.cs` | 快照模型（`QueueSnapshot` / `Batch` / `Segment`，段自带 `Kind`、批次可用 `MediaKind.Mixed`；`Batch.KindOf/KindsUsed/KindSummary`）、`SegmentState.Skipped` 与 `Segment.IsSkipped`（独立终态；旧快照按 `SKIPPED` 前缀回退）、拒绝原因枚举、展示口径（`Batch.Summarize` + `BatchSummary`、`Segment.RatioPercent` / `Elapsed` / `IsSkipped` / `FailureReason`）、界面只读快照 `QueueViewSnapshot` 与 `Segment.Clone` / `Batch.DeepClone`；V3.29.11 起 `BatchSettings` 加 `VideoCoverPolicy`（默认 keep）与 `VideoLowGainRetries`（默认 2）、`QueueSnapshot` 加 `LogDirectory`（空 = 默认位置）；V3.29.22 起 `QueueSnapshot` 加 `ManifestDirectory`（空 = 启动时解析一次，之后与日志目录无关）；V3.29.100 起 `BatchSettings` 加 `GpuUtilObserve`/`GpuUtilWatchdog`/`GpuUtilMaxPercent`/`GpuUtilPollSeconds`，V3.29.104 再加 `GpuUtilDownshift` 与四个档位字段 `GpuUtilDownshiftAfterFiles`/`QpStep`/`CrfStep`/`MaxSteps`（数值 0 = 不传，走引擎默认） | 加字段走 `DefaultIgnoreCondition`，旧快照缺字段要有缺省；`Summarize` 是纯函数，改口径要同步 `SelfTest` 的展示断言；给 `Segment` 加字段必须同步 `Segment.Clone`，否则界面快照会读到默认值；V3.29.62 起 `BatchSettings.CopyFrom` 按属性表整表搬（输出方式/输出根/镜像根三个例外由调用方处理），加设置字段不必再补同步代码 |
| `Fbe.Queue.Core/ManifestPaths.cs` | 集中清单主目录解析（V3.29.22）：`Resolve(configured, logRoot)` 只看磁盘不改磁盘，优先级为快照里记的 → `<logRoot>\manifests` 已有 `*.json`（升级种子）→ `DefaultRoot`（`%LOCALAPPDATA%\FFmpegBatchEncoder\manifests`）；`RootOverride` 是自检接缝，把默认根钉到临时目录 | 改优先级等于改"升级后能不能续跑"：种子这一层是给 3.29.21 及更早的存量清单留的路，不能删；新装默认根要和默认日志根同级 |
| `Fbe.Queue.Core/GpuSamplerHost.cs` | 旁路 GPU 采样宿主（V3.29.118）：`GpuSamplerOptions`（运行时开关，不进快照/清单）＋`EnsureStarted`（按 `-FollowProcessId <本进程>` 起 `pwsh -File Measure-Gpu-Counters.ps1`，同时固定 `-EngineScope all`：跟随 PID 只判存活、引擎统计整卡；输出重定向到 `sampler.log`）＋`Stop(reason)`（先写 `sampler.stop` 哨兵让它自己收尾、最多等 12 秒，超时才 Kill；然后只认带回本会话 `sessionId` 的 `gpu-summary-*.json`；没有活动会话直接返回 null）＋`HasActiveSession`＋`State`（disabled / running / stopped / script-missing / unsupported-platform / start-failed）；所有失败收敛成状态值，绝不抛给编码路径；`GpuSamplerHost` 每次会话用 `session-<id>` 子目录（V3.29.119：CSV/summary/stop/log 全隔离）；`GpuSampleSummary`（含独立的 `PeakVideoPercent`）落在 `Batch.GpuSample`，TUI 用 `QueueTui.GpuSampleSuffix` 拼批次行尾 | 这是旁路：任何改动都不能让它影响派发；`QueueService` 在首次派发起、批次收工、`Shutdown` 三处收放，改这三处要跑 `selftest` 的「GPU 采样」组 |
| `Fbe.Queue.Core/JobObject.cs` | 进程 Job Object 绑定，父进程消失时带走子进程树 | 改这里会影响"取消后无残留"的断言 |
| `Fbe.Tui/Program.cs` | 命令行入口（`tui` / `add` / `status` / `preflight` / `probe` / `selftest` / `history` / `report` / `bundle` / `help`，第一个位置参数是模式时等价 `add`）、`Parse` 解析（`--mode` / `--out` / `--here` / `--force-unstable` / `--json` / `--log-dir`（V3.29.11；不给时读状态快照里记住的 `LogDirectory`，仍过写探针，不可用回落默认位置） / `--report-dir` / `--report-location`（V3.29.129：`central|source-root|custom`，显式值写回 `report-location.json` 配置）/ `--sanitize`（V3.29.127））；V3.29.127 加 `report`（生成/重生成 RunReport）与 `bundle`（导出 Review Bundle zip，`--out` 接 zip 或目录、`--sanitize` 脱敏），`report` / `bundle` 归入只读命令；`RunHeadless` 等构造 `QueueService` 时注入 `AppVersion`、`ApplyOverrides` 写默认设置、`OutputModeText` 统一文案、单实例 Mutex + 命名管道（V3.29.19 起请求/回执是 `QueueAddRequest`/`QueueAddResponse` 记录，全部覆盖参数透传，回执给 Accepted/Rejected 与逐条原因，退出码 0/1/2 由回执决定）；V3.29.50 加 `history` 命令（`--status` / `--since` / `--until` / `--batch` / `--kind` / `--limit`，时间按本地时间解析后换 UTC，`--json` 与表格两种输出）；V3.29.51 加 `HeadlessSettingsMismatch`（无人值守追加到"跑到一半"的批次前核对模式/输出方式/输出根，不一致退出 2）；V3.29.57 加 `--list <文件>` / `--stdin`（`ReadPathLines` 共用口径：UTF-8、每行一个路径、空行与 `#` 注释跳过）与 `QuoteListPath`（清单来源的路径先补引号，免得被 `MediaKinds.SplitInputLine` 按空格拆碎），`ParsedArgs.ExtraPaths` / `ListFile` / `FromStdin` 合并进 `InitialPaths` / `Paths`；V3.29.61 在 `ResolveRepoRoot` 里补 `<exe>\engine` 探测（顺序：`--repo` / `FBE_REPO` > 从 exe 目录逐级上溯 > `fbe-repo.txt` > `<exe>\engine` > 当前目录），让 `-Bundle` 的包解压即用 | `add` 的"抢不到实例就退出 2"是单写入者约定，别绕过；新增选项要同步 `Program.Usage` 与 `queue/README.md` 选项表；`preflight` 退出码 0/1/2 是脚本契约，别改；V3.29.13 起 `-y` 带路径 = 无人值守（`RunHeadless`：入队 → 预检 → 开跑 → 等终态，退出码 0/1/2/130），需要人决策的一律报错退出、绝不弹 TUI；清单来源的路径不要绕过 `QuoteListPath` 直接塞进 `Paths`（带空格的路径会被拆成几条不存在的路径） |
| `Fbe.Tui/QueueTui.cs` | Terminal.Gui 界面、功能键（键位表 `MapFunctionKey` / `MapLetter` 驱动，F1 帮助、F6 模式面板、F10 输出方式面板；输入行开着时功能键仍生效，面板开着时字母不穿透）、首次启动的两步引导（模式面板 → 输出方式面板，随后落到添加状态；不是独立的向导类）、F11 / Ctrl+Y 复制当前视图（`BuildSnapshotText`，纯文本先走 `clip.exe`、`Application.Clipboard` 兜底）、V3.29.50 起 `Ctrl+R` 打开「已处理文件」覆盖层（`historyFrame`：过滤框输入即筛、↑↓ 浏览、Enter 把完整路径推进消息区、Esc 关闭；行渲染走纯函数 `BuildHistoryLine`，快捷键判定 `IsHistoryShortcut` 只看 KeyCode）、V3.29.127 起 `Ctrl+B` 生成 RunReport 并导出 Review Bundle（`IsReportBundleShortcut`，`ExportReviewBundle` 后把 zip 路径推进消息区）、启动时关闭鼠标捕获、定时刷新（从 `ViewSnapshot()` 取数）、列表行与汇总行（`BuildSegmentLine` / `BuildSummaryLine` / `FormatSpan` / `FormatBytes`）、关闭序列 `ShutdownSequence`（停收管道 → 等在途请求 → 等 worker 收敛 → 收敛了才由持锁线程 `ReleaseMutex`）；V3.29.11 起 F10 设置页 9 项 + 关闭（新增封面策略 / 低收益重试 / 日志保存路径，`set-cover` / `set-retry` 选择器与 `logdir` 文本输入，改完写状态文件记住），跳过行改为 `跳过：{HumanizeSkipReason(segment)}`（15 种 `SKIPPED_*` 映射成人话，`SKIPPED_NOT_SMALLER` 走 `DescribeLowGain` 给体积变化与重试次数），完成行由 `比率 {ratio}%` 改成 `压缩率 {100-ratio}%`；V3.29.12 起"打开日志目录"先找当前 job 目录实际所在（当前 `LogDirectory` → 启动时捕获的旧目录 → 当前 `jobs` 根），预检按当前 `service.LogDirectory` 构造；V3.29.13 起预检可取消（`Esc` 置取消位 → 引擎进程树被终止 → 状态回"没跑过"），关闭窗口时先取消预检并有界等待（10 秒）再走 `ShutdownSequence`，`-y` 不再在 TUI 里"省一次回车" | 服务一律经 `QueueTui.CreateService` 创建（内部 `StartWorker()`，漏了队列就永远 Idle）；批次只由 `Start` 放行（`_released`），加文件不会自动开跑；界面只读 `ViewSnapshot()` 的深拷副本，不要直接读 `CurrentBatch` / `Defaults` / `RunningSegment`，预检结论写回走 `QueueService.ApplyPlan`；开始派发前必须过 `OutputSettings.IsUnset` 守卫；`OutputSettings.NeedsDecision` 是 TUI/CLI 的"要不要问一次"口径；关闭顺序不能颠倒——先放锁再等 worker 会让第二个实例和仍在写快照的 worker 撞车 |
| `Fbe.Tui/SelfTest.cs` | 自检入口与共享设施（V3.29.126 拆为 `partial`）：`Run` 编排、工作目录与计数（`CoreCheckCount` / `EngineCheckCount`）、`Add` / `AddSkipped` / `ProbeDeleteWorks`、`WaitForIdle` / `WaitUntil` / `MakeDir` / `WriteDummy` / `MakeTempUnsupported` / `SnapshotHashes` / `ProbeVips` / `RunFfmpeg`；检查按域拆到 `SelfTest.Core.cs`（入队/类型锁/模式/对账/契约/schema/路径/键位/指标/视图快照等纯逻辑）、`SelfTest.Runtime.cs`（线程/门禁/取消回退/进度/Worker 韧性/关闭/分块/镜像根/稳定判定）、`SelfTest.Storage.cs`（跨卷/保留/历史/预检/策略）、`SelfTest.Engine.cs`（真实引擎端到端）、`SelfTest.Gpu.cs`（旁路 GPU 采样）、`SelfTest.Report.cs`（RunReport / Review Bundle / 配置快照，V3.29.127）；项数单一事实源仍在本文件 | 加断言必须同步 `CoreCheckCount` / `EngineCheckCount`、`queue/README.md` 与本文的 `queue-selftest` 标记；`SelfTest` 只通过 `QueueService` 公开只读访问器读取状态，需要注入状态时用 internal `LiveCurrentBatch` / `LiveDefaults`；`Run` 中的检查调用顺序与计数口径保持不变 |
| `Fbe.Tui/SelfTest.Report.cs` | 报告与复盘包自检（V3.29.127 起 9 项，V3.29.128 起 13 项）：report/bundle CLI 解析与 `Ctrl+B` 键位、RunReport 文件齐全、摘要计数/字节/变大项/错误、CSV 表头/转义与 `settings-snapshot` 实际编码器参数、配置签名不随输出/报告路径变化、`engine-versions.json` 汇总、Review Bundle 不含媒体且脱敏无绝对路径/正斜杠/机器名/用户名段、质量列口径（AMF CQP vs CRF）与视频清单验证级别、跳过项不进收益极值与体积且单列 skipped、重生成清旧 logs/manifests 且 `jobs.csv` 带 BOM、未完成批次仍保留队列事件、`QueueService.GenerateReport`/`ExportReviewBundle` 按批次前缀生成/导出 | 新增报告字段或调整 `jobs.csv` 列时同步这里的断言与 `SelfTest.cs` 的 `CoreCheckCount`/`EngineCheckCount`（293/316）以及 `queue/README.md`、本文 `queue-selftest` 标记 |
| `Fbe.Tui/PipeProtocol.cs` | IPC v1 信封（V3.29.56，§4.3）：`Version = 1`、`MaxInstances = 4`、`MaxAddQueueDepth = 16`、`Envelope(v,id,op,request)`、`Reply(v,id,op,ok,code,message,accepted,rejected,errors,batchCreated,appended,mode,outputMode,data)`、`FromLegacy(QueueAddResponse)`（旧服务端回执 → 同一形态）、`ExitCodeFor(reply)`（accepted/partial 0、rejected 1、其余 2）、`ManifestDirOf` | 加字段不 +1、删字段/改语义才 +1；`code` 是脚本的判据，别把 busy 归进 rejected；旧格式请求必须继续回旧结构（`success` 字段），否则旧 CLI 会把成功读成失败 |
| `fbe-queue-add.cmd`（仓库根） | §4.4 的"发送到"薄包装（V3.29.57）：优先调同级 `fbe-queue.exe`，没有则退回 `queue\src\Fbe.Tui\bin\Release\net10.0\fbe-queue.exe`；`chcp 65001` + `add %*` + 透传退出码；无参数打印用法并退出 2 | 存 UTF-8 **无 BOM** + CRLF（cmd.exe 读到 BOM 会把首行当命令）；不要把逻辑写进来——这里只做转发，参数与语义都归 `fbe-queue` |

不变量（改动前先读）：单写入者（TUI 持 Mutex，`add` 只通过管道投递）；快照原子替换，绝不写源目录；
批次设置在建批时冻结；保留最近 30 个批次、只删队列自己的 jobs 文件；事件流两文件封顶 8 MiB。

## 12. 参数落点（音频侧，V3.29.82 逐参数核对）

与 §6 / §10.8 同口径：每个参数写清「校验/默认 → 生效点 → 进不进清单 → 进不进 CSV」。音频侧清单是产物旁的 sidecar `<产物>.audio-batch.json`（`Write-AudioSidecar`，`-ManifestDirectory` 时集中存放，文件名 = 产物名 + 产物绝对路径哈希）；CSV 是 `report-audio-*.csv`，列由 L940 的 `$rows.Add([pscustomobject]@...)` 一张表定义（`File`…`OutputPath` 共 19 列），另有 `summary-audio-*.json` 汇总。

| 参数 | 校验 / 默认 | 生效点 | 进清单 | 进 CSV |
|---|---|---|---|---|
| `-InputPath` | `string[]`，默认空；与 `-InputListPath` 二选一，都给或都不给启动即抛错 | 顶层候选收集：单文件 / 扫目录 → `Get-AudioCandidates` → `Test-AudioCandidate` 过滤 | 否 | `File`、`FullPath`、`SourceBytes` |
| `-InputListPath` | `string`，默认空；UTF-8 一行一个路径，空行与 `#` 跳过；给列表时不扫目录 | 顶层列表装载段（在参数校验里与 `-MirrorRoot` 互斥） | 否 | `File`、`FullPath`、`SourceBytes` |
| `-MirrorRoot` | `string`，默认空；给了列表文件时不允许再给 | 顶层镜像段：把源相对路径投影到镜像根，决定 `Get-AudioOutputTarget` 的基准 | 否 | 间接：`OutputPath` |
| `-OutputPath` | `string`，默认空；与 `-MirrorRoot` 互斥 | 顶层 + `Get-AudioOutputTarget`：单文件直指目标文件，多文件按目录处理 | 否 | `OutputPath` |
| `-OutputMode` | `Set: external` / `source`，默认 `external` | `Get-AudioOutputTarget` 选落点；`Assert-AudioNoOutputCollision` 预检碰撞；`Write-AudioSidecar` 记 `outputMode` | 是：`outputMode` | 否 |
| `-Preset` | `Set: archive` / `preserve` / `portable-aac` / `compact-opus`，默认 `archive` | `Get-AudioPlan` 定编不编与编法；`Invoke-AudioEncode` 拼 ffmpeg 参数；`Write-AudioSidecar` / `Test-SidecarMatches` 参与复用判定 | 是：`preset` | 是：`Preset` |
| `-AudioMinGainPercent` | `double`，默认 2；只在 `archive` 档生效 | 顶层判定：收益低于门槛 → `SKIPPED_LOW_GAIN`，不发布 | 否 | 间接：`Status`、`GainPercent` |
| `-Overwrite` | switch，默认关 | 既有产物保护：关时走 MD5 三态判定（`Test-AudioMd5Equal`），相同判 `SKIPPED_EXISTS` | 否 | 间接：`Status`、`Reason` |
| `-ReplaceUntracked` | switch，默认关；只在 `-OutputMode source` 下有意义，其余组合打警告忽略 | 顶层（`OutputMode` 判定之后）：允许覆盖没有 sidecar 的既有产物 | 否 | 间接：`Status` |
| `-WhatIf` | switch，默认关 | 编码入口：只探测与路由，不编码、不发布、不写 sidecar；汇总写 `whatIf = true` | 否（不写） | 间接：`Status`、`Plan` |
| `-ExitWithCode` | switch，默认关 | 收尾：本批有失败则 `exit 1`（队列调用不带此开关，退出码只由 `Write-QueueResult` 表达） | 否 | 否 |
| `-LogDir` | `string`，默认空 → 仓库 `logs/` | 报表段：`report-audio-*.csv` 与 `summary-audio-*.json` 的落点，`Write-QueueResult` 把 CSV 路径当 `ManifestPath` 上报 | 否 | 否 |
| `-ManifestDirectory` | `string`，默认空 → 与产物同目录 | 顶层：解析/创建目录后置 `$script:ManifestRoot`，`Get-AudioManifestPath` 据此改成集中存放 | 否（决定清单放哪，不入字段） | 否 |
| `-QueueJobId` | `string`，默认空；非空即 `$script:QueueActive = $true`，四参数齐全才走机器接口 | 顶层开门；`Write-QueueProgress` / `Write-QueueResult` 每行携带（`jobId`） | 否 | 否 |
| `-QueueProgressPath` | `string`，默认空 | `Write-QueueProgress`：追加 `progress` JSON 行 | 否 | 否 |
| `-QueueResultPath` | `string`，默认空 | `Write-QueueResult`：批末写 `result`，逐文件结局来自 `Get-QueueFileResults` | 否 | 否 |
| `-CancelFilePath` | `string`，默认空；文件出现 = 协作取消，退出码 90 | 取消轮询（每文件前后各查一次） | 否 | 否 |
| `-VerifyTimeoutSeconds` | `int`，`ValidateRange(-1, 86400)`，默认 -1（不额外限制） | `Test-AudioMd5Equal` / `Test-AudioDecodable` 的子进程超时 | 是：`validationLevel` | 是：`ValidationLevel` |
| `-EncodeTimeoutSeconds` | `int`，`ValidateRange(-1, 86400)`，默认 -1 | `Invoke-AudioEncode`：超时后 `Stop-AudioProcessTree` 收尾 | 否 | 间接：`Status` |
| `-ProbeTimeoutSeconds` | `int`，`ValidateRange(0, 86400)`，默认 120 | `Get-AudioProbe`：ffprobe 超时即整文件判失败 | 否 | 间接：`Status`、`Codec`、`SampleRate`、`Channels`、`BitDepth` |
| `-ResumeFingerprint` | `Set: metadata` / `sample` / `hash`，默认 `hash` | 顶层透传给 `Write-AudioSidecar` 的 `-FingerprintMode`；`Test-SidecarMatches` 按口径判 stale（`sample` 比 `source.sampleSha256`，hash sidecar 退回全量复核）；`hash`/`sample` 口径下编码前取源文件 `FileShare` 的 `Read` 读锁并持到收口（V3.29.147，`source-lock-acquired` / `publish-source-rehash-skipped`），发布前不再二次全读源 | 是：`fingerprintMode`（`metadata` 下 `source.sha256` 明确留空；`sample` 只写 `source.sampleSha256`） | 否 |

两点与图片侧不同、值得单记：① 音频没有 `policySignature` 这类聚合指纹，复用判定是 sidecar 逐字段比对（`Test-SidecarMatches` 看 `outputMode` / `preset` / `fingerprintMode` / 源三要素）；② `-Preset` 是唯一同时进清单和 CSV 的产物语义参数，改 `-AudioMinGainPercent`、`-Overwrite` 这类发布策略不改变产物字节，因此不进清单。
