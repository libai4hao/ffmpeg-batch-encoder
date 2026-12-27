## V3.29.128 — 批次 1：RunReport / Review Bundle 评审批次 1 修复（2026-12-23）

按 2026-12-22 代码评审与 2026-12-23 复核结论落地第一批修复（P1-1、P2-1~P2-5、P2-7 与顺手的 P3-1 等），保持报告目录结构、`jobs.csv` 45 列与事件信封不变。

- **V3.29.132（2026-12-24，P2 可代码化项）**：
  - **P2-1 短片预估采样降档 + 历史吞吐量**：`Get-EstimateSampleOffsets` 新增 `-ShortClipThresholdSeconds`（默认 600 秒），时长不足 600 秒且有效点数 >1 时固定降为 1 点并返回 `ShortClipCapped`；`Invoke-FfmpegSampleEstimate` 各返回对象补该字段；`VideoRunner.ps1` 首批完成后用 `EncodedSecondsTotal / EncodedSourceBytesTotal` 算历史吞吐量，`queueThroughputBytesPerSecond` 优先历史值（`throughputSource=history|sample`），`encode-time-estimate` 事件补 `shortClipCapped`/`throughputSource`/`queueThroughputBytesPerSecond`。
  - **P2-2 校验耗时占比统计（重叠流水前置观测）**：`VideoRunner.ps1` 用 `Stopwatch` 包住 `Test-OutputMatchesPlan`，写 DEBUG 事件 `validation-timing`（`verifySeconds`/`encodeSeconds`/`verifySharePercent`），manifest 补 `verifySeconds`/`verifySharePercent`，`file-success` 事件同步；`Compress-Video.ps1` 汇总 `totalVerifySeconds`/`verifySharePercent` 进 summary 与 `batch-finish`，不新增 CSV 列。
  - **P2-3 队列/引擎 GPU 采样互斥**：`BatchSettingsEngineAdapter` 新增 `IsPureGpuObserve` / `RequiresEngineGpuControlSampling`，`EngineArgumentBuilder` / `EngineRunner` 支持 `suppressPureGpuObserve`（纯观测且队列采样活跃时不派发 `-GpuUtilObserve`）；`QueueService.Gpu.cs` 在控制采样批次跳过队列侧采样器并提示，纯观测队列采样时提示引擎不再派发 observe。
  - **测试与文档**：`Test-Estimate-Sampling.ps1` 42→43 项（短片降档/599 秒边界/阈值覆盖/600 秒不降）；`Test-Media-Contract.ps1` 69→70 项（校验耗时统计链路静态契约）；`selftest` 核心 294→296（GPU 采样互斥 2 项）、含引擎 317→319；README / queue README / CODE-MAP / QUICKSTART / ARCHITECTURE / CLI 文档 / VERSION / REVIEW-HISTORY 同步。
  - **校验线程实测回填**：13400F（16 逻辑核）上以 60 秒 4K HEVC Main10 样片实测完整解码校验三档，自动（`-1` → 4 线程）13.38 s / 峰值工作集 377.6 MB，固定 4 线程 13.45 s / 377.7 MB，固定 8 线程 9.82 s / 554.0 MB，FFmpeg 默认全核（`-VerifyThreads 0`）9.06 s / 849.6 MB；默认保持 4 线程，速度优先可显式 8 线程，结果回填 `docs/ENV-VERIFICATION-MATRIX.md` §3.1。
  - **源文件读锁实测回填**：`Test-Watchdog-Cancel-Lock.ps1` 45 项在本机 NTFS 与 `net use X: \\127.0.0.1\C$` 映射的 SMB 环回共享均 45/45 PASS；编码期写/删/改名被共享冲突拦截、只读读取正常、发布跳过二次哈希、批次结束释放，源被写占用时记 `source-lock-unavailable` 走既有路径；结果回填 `docs/ENV-VERIFICATION-MATRIX.md` §3.2，真实远端共享断链/重连仍待验。
  - **100MP 大图与多 Worker 内存曲线实测回填**：用 `vips 8.18.8` 合成 48MP RGB、108MP RGB、108MP 灰度 JPEG 各 8 张，在 DESKTOP-QNJBKK8（i5-13400F / 16 逻辑核 / 32 GB，空闲约 10.4 GB）跑 `Compress-Image.ps1 -Profile photo -Quality 70 -MinGainPercent 0 -MaxWorkers N` 并采样进程树峰值：108MP JPEG 全部 8/8 SUCCESS + FULL_DECODE（单 worker 整树 306 MB）；48MP RGB 有效 1/2/3 worker 峰值 251/532/621 MB；108MP 灰度有效 1/2/4/5 worker 峰值 233/504/741/967 MB；公式给 48MP 1.17 GB、108MP RGB 2.51 GB、108MP 灰度 0.90 GB/worker，远高于 JPEG 流式路径实测，`-MaxWorkers 4` 的 108MP RGB 被内存上限钳到 1；本轮不调整估算公式（TIFF/PNG/旋转缩放等路径未测），结果回填 `docs/ENV-VERIFICATION-MATRIX.md` §3.3 并同步 README/VERSION/REVIEW-HISTORY。
  - **V3.29.132 复审修正（近期代码改动 review）**：`Invoke-CapturedNative -PollCancel` 增加启动前预取消与退出后“取消优先”复查（不再白起进程/漏报取消）；`Invoke-FfmpegSampleEstimate` 在采样点部分成功后收到取消不再返回 `Success=$true`；`Resolve-DecodeDefect` 与音频兜底严格解码遇取消立即短路，不再额外派发探针；队列纯 GPU 观测被采样器接管时连同 `-GpuUtilMaxPercent` / `-GpuUtilPollSeconds` 一并抑制（`SelfTest.Runtime.cs` 以 85/20 非默认值强化断言）；`Test-Watchdog-Cancel-Lock.ps1` 45→48 项。
  - **校验耗时占比实测回填**：真实 ffmpeg 4 文件合成批次（1080p30 30/60/120 s + 2160p30 20 s，`-Profile movie -Preset medium -MinGainPercent 0 -LowGainRetries 0 -Thumbnail none`，默认 4 线程校验）：x265 编码 171.7 s / 校验 18.4 s / 批次 204.6 s，`verifySharePercent=9.7%`；auto 全部 AMF：编码 22.0 s / 校验 24.6 s / 批次 51.0 s，`verifySharePercent=52.8%`（逐文件 46.1–55.8%）。AMF 快编码批次已明显超过 15% 阈值，重叠流水线有明确收益（理想纯编码+校验约 46.5→27 s），纯 x265 收益有限；结果写入 `docs/ENV-VERIFICATION-MATRIX.md` §3.4，本轮不实现重叠。
  - **V3.29.134（2026-12-25，编码/校验重叠流水线）**：新增 `-OverlapVerify`（默认关，仅引擎 CLI 可选）——只在显式开关 + 实际编码器 `amf-hevc` + 启用完整解码校验 + 非末文件时，编码结束后启动独立 runspace 异步校验并让主线程继续编码下一文件；单待校验槽位，下一文件编码结束先 join 并发布上一文件再启动本文件校验，入口循环在跳过/失败提前返回与批次末尾补收口；x265/CPU、回退 x265、`-NoDecodeVerify`、末文件仍同步，输出/清单/CSV 列不变。`VideoRunner.ps1` 拆出 `Get-OneContext`/`Invoke-OneEpilogue`/`Complete-OneVerify`/`Complete-PendingOverlap`，`VideoVerify.ps1` 新增 `Start-VideoVerifyAsync`/`Wait-VideoVerifyAsync`（日志/事件临时文件在 join 时回放，后台抑制控制台并过滤只读/AllScope 自动变量；快照排除 worker 参数名防覆盖）；`VideoLog.ps1` 支持 `SuppressLogConsole`。新增 `Test-Overlap-Verify.ps1` 20 项，`Test-Video-Module-Split.ps1` 函数基线 80→86，本机 2 文件 AMF 重叠冒烟通过（`overlap-verify-start/joined` 顺序正确、双文件 SUCCESS）；`Test-*.ps1` 66→67 个。
  - **V3.29.133 待办收尾**：图片并发峰值锚点从“只探源文件字节最大一张”改为按体积取前 8 个候选全部 `vipsheader` 探测并取最大单 worker 峰值（`ImageWorker.ps1`，`workers-peak-anchored` 事件补 `anchorCount`/`anchorLimit`），避免无损/低压缩与大字节噪声 JPEG 混批时字节最大但像素更少导致内存上界被低估；`Test-Image-Regression.ps1` 新增“峰值锚点”用例（9 MP 纯黑 JPEG 105 KB 对 0.81 MP 噪声 JPEG 1.3 MB），13→14 组、41→44 项，图片九脚本合计 163→166 项；同步修正 `docs/OUTPUT-AND-REVIEW-ARTIFACTS.md` §2.3 仍称图片不支持 `-OutputMode source` 的陈旧表述、验证矩阵/复盘史 Markdown 标题空行与 §3.2 测试项数说明，并去掉 `VERSION.txt` 的 UTF-8 BOM。
  - **V3.29.135（2026-12-25，图片内存公式校准）**：按 `docs/ENV-VERIFICATION-MATRIX.md` §3.3 补测结果将 `Compress-Image.ps1` 的 `PeakBytesPerSampleFactor` 8→2，单 worker 峰值口径改为 `像素×通道×样本字节×2 + 96 MB`（`PeakProcessOverheadBytes` / `PeakFloorBytes` / `DiskHeadroomRatio` 不变）。补测覆盖 48MP TIFF/PNG、EXIF Orientation=6 旋转、缩放 4096、RGBA flatten、108MP TIFF/PNG 与 24MP 16-bit：实测最坏单 worker `workerOnly` 约 1.01–1.11×原始栅格（48MP TIFF 缩放 3 worker 均摊 152.1 MB、108MP TIFF 缩放单 worker 203.1 MB、24MP 16-bit TIFF 缩放 138.1 MB），旧系数 8 高估约 2.4–8 倍；新公式留约 2 倍余量：48MP RGB 估 370.7 MB、108MP RGB 估 714.0 MB（旧 2.51 GB 会把请求 4 钳到 1）、108MP 灰度 302.0 MB。`Test-Image-Regression.ps1` 峰值锚点断言改为精确核对校准公式（9MP 灰度=113.2 MB，原 ≥160 MB 阈值），用例/断言数仍 14 组 / 44 项；同步 `docs/ENV-VERIFICATION-MATRIX.md` §3.3 与状态表、README、CODE-MAP、IMAGE-COMPRESSION-PROJECT-PLAN、VERSION、REVIEW-HISTORY。同日补充实测 32-bit float（24/48MP TIFF）、>100MP 16-bit（108MP TIFF/PNG）与 ICC（48MP JPEG + sRGB profile）：最坏单 worker 0.95×原始栅格、多 worker float 均摊 0.65×，均未超过 1.11×，2 倍系数维持不变；顺带发现 `vips thumbnail` 会把 16-bit 缩成 8-bit，列为独立待办。
  - **V3.29.136（2026-12-25，16-bit 位深保持）**：修复 16-bit 源输出 PNG 被静默降为 8-bit——`vips thumbnail` 会把 `ushort` 缩成 `uchar`，且 `pngsave` 默认按 8-bit 写。`lib/image/ImageWorker.ps1` 在目标 PNG 且源 `BandFormat` 为 `short`/`ushort` 时缩放改用 `resize`（按目标宽高计算 `hscale`/`vscale`，保留位深），保存参数透传源位深；`lib/image/ImagePolicy.ps1` 的 `Get-SaveArguments` 对 16-bit PNG 显式加 `--bitdepth 16`；位深校验补“16-bit 源 → PNG 必须输出 ushort”（含 TIFF→PNG）。`Test-Image-Regression.ps1` 新增“16-bit 位深保持”用例（同格式重压、`-MaxLongEdge` 缩放、TIFF→PNG 共 5 项），15 组 / 49 项本机全 PASS；108MP 16-bit PNG 缩放 4096 复测 SUCCESS、输出 `ushort`，单 worker 峰值 361.7 MB（远低于估算 1.39 GB）。同步 `docs/IMAGE-FORMAT-POLICY.md`、`docs/ENV-VERIFICATION-MATRIX.md`、`README.md`、`docs/CODE-MAP.md`；并给 `docs/IMAGE-QUALITY-BENCHMARK.md` 与 `README.md` 的旧 8× 内存复核段补历史口径标注。
  - **V3.29.137（2026-12-25，便携包异地 Windows 实测）**：P0-08 闭环——用 `Publish-Queue.ps1 -SelfContained -Bundle -Zip` 打出自包含便携包（37.6 MB，含随包 `engine\` 44 个文件），在另一台 Windows 笔记本 DESKTOP-B6LNKIE（i5-8300H / Windows 11 26300 / pwsh 7.6.4 / ffmpeg N-128790）运行 `Verify-Bundle-OnNewMachine.ps1`：**21 PASS / 1 SKIP / 0 FAIL**；唯一 SKIP 是笔记本未装 libvips（视频/音频/队列路径全过：随包 `selftest --engines`、4 秒合成样片端到端编码、产物/CSV/JSONL 均通过）。验证矩阵 §1、`docs/ARCHITECTURE-V3.30.md` §0 R4、`docs/ADR-V3.30.md` ADR-010 与 `docs/REVIEW-HISTORY.md` 同步为已验。
  - **V3.29.138（2026-12-25，图片长路径修复与元数据/路径补测）**：修复 >260 字符路径下图片引擎 `FAILED`（libvips 报文件不存在）——`lib/image/ImageVips.ps1` 新增 `ConvertTo-VipsNativePath`，对长度 ≥240 的绝对路径参数加 `\\?\`（UNC 用 `\\?\UNC\`）前缀，统一覆盖 `vips` 与 `vipsheader` 调用；`Test-Image-Filename.ps1` 新增“长路径（>260 字符）”3 项断言（10→13 项）。`Test-Image-Metadata.ps1` 新增合成 XMP APP1 + IPTC APP13 重编码保留用例 3 项（11→14 项），确认 `--keep all` 不丢两类元数据；另手工复核 ICC profile 3144 字节保持不变、`\\localhost\C$` UNC 环回下压缩与 `-Overwrite` 替换通过、8-bit 索引色 PNG 解码为 8-bit sRGB 且产物不更小时安全跳过。图片九脚本合计 171→177 项；`docs/IMAGE-FORMAT-POLICY.md` §7、`docs/ENV-VERIFICATION-MATRIX.md` §1、`docs/IMAGE-COMPRESSION-PROJECT-PLAN.md`、`docs/CODE-MAP.md`、`README.md` 同步；GainMap、1-bit PNG、真实远端 SMB 断链仍待验。
  - **V3.29.139（2026-12-25，高价值待办：SMB 断链恢复 / CMYK 转换可见性 / 重叠校验实测）**：
    - **真实远端 SMB 修复与回归**：`Publish-FileAtomically` 的跨卷/远端临时落点由全局 `.fbe-stage-<guid>` 改为按目标路径哈希命名 `.fbe-stage-<目标SHA256前12位>-<guid><ext>`，每次发布前枚举目标目录并清理同目标哈希遗留 stage（写 `publish-stale-stage-removed` 事件，清理失败吞掉不影响发布；不触碰其它目标 stage），解决发布中途断链时 catch 删除 stage 也失败导致远端永久遗留大文件的问题。新增手动远端回归 `Verify-RemoteSmb.ps1`（`-ShareRoot` 可写 UNC，7 项检查）；`Test-Publish-Atomically.ps1` 19→20 项。Windows 11 → WSL2 Samba 4.23.6 真实远端共享实测 `Verify-RemoteSmb.ps1` 7/7 PASS；512 MB 跨卷发布中途 `kill -9` Samba 后旧目标 18 B 完整、source 保留、失败耗时约 33.8 s，重连后重跑先触发 `publish-stale-stage-removed` 清掉 512 MB 遗留 stage 再成功发布、无 stage/bak 残留；图片引擎端到端写远端 SMB 输出及 `-Overwrite` 2/2 SUCCESS。Samba 同卷 `File.Replace` 原生成功，本地→SMB 跨卷真实走 `publish-replace-fallback`。
    - **CMYK 色彩转换可见性**：`lib/image/ImageReport.ps1` 行 schema 增加 `SourceInterpretation`/`OutputInterpretation`/`ColorConversion`（CSV 仍 45 列）；`lib/image/ImageWorker.ps1` 在源为 `cmyk` 或 `cmykq` 且产物解释不在其中时记 `colorConversion=naive-cmyk-to-srgb`，逐文件 manifest 顶层写 `sourceInterpretation`/`outputInterpretation`/`colorConversion`，成功转换写 WARN 事件 `color-conversion-naive-cmyk`；`Compress-Image.ps1` 汇总 `colorConversions` 进 summary 与 `batch-finish` 并在控制台黄色提示。仍不做显式 ICC 色彩管理转换（仅保留 profile）；`Test-Image-Metadata.ps1` 14→20 项（直通不记转换、显式转 PNG 记账）全 PASS，图片九脚本合计 177→182 项。
    - **`-OverlapVerify` 实测回填**：4 个合成样片（1080p30 30/60/120 s + 2160p30 20 s，4/4 AMF HEVC）实测同步 vs 重叠：批内部耗时 53.44→36.84 s（−31.1%），墙钟 54.46→37.78 s（−30.6%），峰值工作集 589.1→655.4 MB（+11.2%），临时落盘峰值 141.1→239.6 MB（+69.8%，1→2 个 partial），输出总字节一致（362,332,452 B）、0 残留。默认仍关闭，按任务显式开启。
    - **文档**：`docs/ENV-VERIFICATION-MATRIX.md` §1 / §3.4 / 新增 §3.5 / §5、`docs/IMAGE-FORMAT-POLICY.md` §4.7 / §7、`docs/IMAGE-COMPRESSION-PROJECT-PLAN.md` §6.2、`docs/CODE-MAP.md`、`README.md`、`CHANGELOG.md`、`VERSION.txt`、`docs/REVIEW-HISTORY.md` 同步；`Test-Docs-Consistency.ps1` 复验。
  - **V3.29.140（2026-12-25，GainMap 真实 HDR 素材验证与保护性跳过）**：
    - **真实素材**：使用两张公开真实 Adobe Photoshop Camera Raw 16.0 增益图 JPEG（Greg Benz 样片，含 `hdrgm:GainMapMax`/`HDRCapacityMax` 与 MPF 追加增益图），实测 libvips 8.18.8 `keep=all` 重存或现行流水线压缩会丢掉 MPF 增益图与全部 `hdrgm` 数值（只剩 `hdrgm:Version="1.0"`），等于静默把 HDR 图压成 SDR。
    - **保护性跳过**：`lib/image/ImageProbe.ps1` 的 `Get-ImageProbe` 新增 `HasGainMap`（仅 JPEG，扫描头部 1 MB 的 `hdrgm:(GainMapMax|HDRCapacityMax)`、ISO `urn:iso:std:iso:ts:21496:-1` 或 `Item:Semantic="GainMap"`）；`lib/image/ImageWorker.ps1` 与 `Compress-Image.ps1 -WhatIf` 在编码前直接标 `SKIPPED_POLICY_PASSTHROUGH`、写 `file-skipped-gainmap` 事件并保留源文件不动，不产出普通 SDR 文件。真实样片复验 2/2 跳过、0 失败、0 产物；`-TargetFormat PNG` 与 `-WhatIf` 同样跳过。
    - **回归**：`Test-Image-Metadata.ps1` 新增“GainMap JPEG 保护性跳过”5 项（20→25 项）全 PASS，图片九脚本合计 182→187 项。
    - **exFAT**：尝试用临时 exFAT VHDX 做真机验证，但当前会话无管理员权限，无法创建/挂载临时 VHDX；本机 F: 是存有用户数据的 FAT32 U 盘，未格式化，exFAT 真实卷继续待验（验证矩阵 §1 记为环境受限）。
    - **文档**：`README.md`、`docs/CODE-MAP.md`、`docs/ENV-VERIFICATION-MATRIX.md` §1/§2、`docs/IMAGE-FORMAT-POLICY.md` §7、`docs/IMAGE-COMPRESSION-PROJECT-PLAN.md` §6.1/§6.2、`VERSION.txt`、`docs/REVIEW-HISTORY.md` 同步。
  - **V3.29.141（2026-12-25，-OverlapVerify 复核修复与 Ctrl+C 中断收口）**：
    - **复核补丁落地**（外部 `fbe-overlap-verify-fix.patch` + 复核小修）：`lib/video/VideoRunner.ps1` 的 `Get-OneContext` 显式固化脚本作用域 `CRF`/`AmfQpI`/`AmfQpP`，避免延迟收口在下一文件 `Invoke-One` 调用栈里沿动态作用域读到下一文件重试后的 QP（清单 `amfQpI/amfQpP/effectiveCrf` 与 CSV 质量列不再串值；续跑参数哈希取请求值，不受影响）；重叠交接时冻结 `$timer`，`TotalElapsedSeconds` 不再把下一文件编码时间算进来（只影响 CSV 该列与未被消费的 `CompletedFileElapsedSeconds`，ETA 实际用 `EncodedSourceBytesTotal/EncodedSecondsTotal`）；收益门槛前移到完整解码校验之前（同步路径不再对注定丢弃的产物跑 `Test-OutputMatchesPlan`，重叠路径预判不足直接走同步路径），门槛判断前先清零 `$script:DecodeDefect`/`$script:DecodeAudioFallbackUsed`，低收益跳过行不再继承上一文件归因；新增 `Get-GainPercent` 统一重试循环/重叠预判/门槛三处取整口径。
    - **Ctrl+C / 终止错误中断收口**：`Start-VideoVerifyAsync` 共享表新增 `CancelRequested`/`ChildPid`，worker 在脚本作用域挂 `$script:VerifyAbortFlag`；`lib/common/CommonProcess.ps1` 的 `Invoke-CapturedNative` 轮询（预取消/循环/退出后）同时检查该标志，命中后走正常路径 `Stop-NativeProcessTree` 杀掉解码子进程树并返回 `Cancelled`；`VideoVerify.ps1` 新增 `Stop-VideoVerifyAsync`（先置取消标志有界等待，超时再停管线并按 `ChildPid` 兜底杀进程树，最后仍走 `Wait-VideoVerifyAsync` 回收 runspace 并合并/清理 `verify-async-*` 临时文件）；`Complete-PendingOverlap` 改为 join 完成后才清空槽位；`VideoRunner.ps1` 新增 `Stop-PendingOverlap`，由 `Compress-Video.ps1` 的 `finally` 在重算 aborted summary 前调用：停后台校验、把待校验文件按 `ABORTED/interrupted` 走统一 epilogue 记账并清理临时产物/源读锁/目标互斥量。中断路径由单测与真实子进程取消验证，交互式 Ctrl+C 尚未手工复测。
    - **回归**：`Test-Overlap-Verify.ps1` 20→33 项（QP 快照防串值 5 项、门槛提前后归因清零/不发布 3 项、`Stop-VideoVerifyAsync`/`Stop-PendingOverlap`/`Invoke-CapturedNative` 共享取消标志杀长跑子进程 5 项），本机 33/33 PASS；`Test-Video-Module-Split.ps1` 函数基线 86→89；本机复核 `Test-Video-Module-Split` 16/16、`Test-Watchdog-Cancel-Lock` 48 项、`Test-Video-MinGain` 47 项、`Test-Video-Qp-Grace`、`Test-Estimate-Sampling` 43 项均 PASS；2 文件短样 AMF 冒烟因 2 s 短片 AMF 预估回退 x265，未覆盖重叠路径（异步解码与门禁由自动回归覆盖）。
    - **文档**：`README.md`、`docs/CODE-MAP.md`、`docs/REVIEW-HISTORY.md`、`VERSION.txt`、`CHANGELOG.md` 同步。
  - **V3.29.142（2026-12-25，-OverlapVerify 阶段3/阶段4：显式任务对象、校验完成即发布与队列接入）**：
    - **阶段3 显式任务对象**：删除 `Get-OneContext` 动态作用域/局部变量快照，新增 `New-VideoJob`（显式参数表）与 `Invoke-One` 内的 `$makeJob` 启动块：调用点逐个传入收尾段（`Complete-OneVerify` / `Invoke-OneEpilogue` / `Stop-PendingOverlap`）会读的全部局部变量与脚本参数，收尾函数只读传入的 `$Job`；`Complete-OneVerify` 的 `finally` 把改写后的 status/skipReason/outBytes 等写回任务对象再交 epilogue。`Invoke-One` 顶部为 `encodeResult`/`lowGainRetryCount`/`lowGainRetryTrail`/`overwriteThisFile`/`v` 补默认初始化，避免提前返回路径的 finally 在 StrictMode 下报未赋值。`PendingOverlap` 存 `Job` 取代 `Context`。
    - **阶段4 校验完成即发布**：`VideoRunner.ps1` 新增 `Complete-PendingOverlapIfReady`（只读 `AsyncResult.IsCompleted`，不阻塞）；`VideoEncoder.ps1` 的编码进度循环每个时间片检查待校验槽位，异步校验完成立即 join + 发布上一个文件，不再等下一个文件编码与低收益重试全部结束；`EngineProgress.ApplyToGroup` 对 `publish`/`completed` 边界百分比加单调保护，迟到的整批百分比不会让队列进度回退。
    - **队列/TUI/夜间批处理接入（默认仍关闭）**：`BatchSettings.VideoOverlapVerify` 默认 false，`BatchSettingsEngineAdapter.AppendVideoArguments` 仅在 true 时追加 `-OverlapVerify`（默认命令行逐字不变）；TUI `F10` 新增第 13 项「重叠校验」，日志保存路径顺延第 14 项、关闭第 15 项；`Run-NightBatch.ps1` 新增 `-OverlapVerify` 并透传；`SelfTest.Runtime.cs` 新增 3 项断言（默认不派发、开启派发、关回消失），队列核心自检 296→299、含引擎 319→322。
    - **测试**：`Test-Overlap-Verify.ps1` 33→40 项（显式任务对象 QP/重试回归、低收益任务对象归因清零、`Complete-PendingOverlapIfReady` 非阻塞/完成即发布、队列开关静态接线、`New-VideoJob` 字段表与 `$makeJob` 调用点 AST 完整性校验），本机 40/40 PASS；`Test-Video-Module-Split.ps1` 函数基线 89→90（`Get-OneContext`→`New-VideoJob` + `Complete-PendingOverlapIfReady`）；同步 `README.md`、`queue/README.md`、`docs/CODE-MAP.md`、`docs/CLI-AND-TUI-USAGE.md`、`docs/QUICKSTART.md`、`docs/TROUBLESHOOTING.md`、`docs/REVIEW-HISTORY.md`、`VERSION.txt`。资源取舍不变：重叠以内存/CPU 并发换时间（4K 校验峰值约 378 MB 叠加在编码进程上，`-VerifyThreads` 默认 4），默认关闭；长片收益/资源实测与 Windows 交互式 Ctrl+C 手工复测仍待补。  - **V3.29.143（2026-12-25，-OverlapVerify 长片实测与真实控制台 Ctrl+C 收口验证）**：
    - **4K60 60 s 长片实测**：从 `heavy4k.mp4` 截取前 60 s（465.3 MB）硬链接成 2 文件，AMF HEVC 固定 `-VerifyThreads 4` 对比默认同步校验与 `-OverlapVerify`：包装墙钟 126.93 → 96.42 s（−24.0%），批内部耗时 126.08 → 95.61 s，编码合计 66.88 → 65.80 s，校验合计 52.56 → 53.19 s（`verifySharePercent` 44.0% / 44.7%），峰值工作集 538.9 → 696.3 MB（+29.2%，编码 177.8 MB 与校验 289.8 MB 并存），输出总字节 1,189,699,894 B 一致、2/2 SUCCESS、无 partial 残留；临时盘重叠期需容纳两个约 567 MB partial。首文件校验 29.44 s 藏进第二文件 32.92 s 编码期（提前发布在第二文件约第 30 s 触发）。
    - **真实控制台 Ctrl+C**：`CREATE_NEW_CONSOLE` 启动真实控制台下 `Compress-Video.ps1 ... -OverlapVerify`（2 个 4K60 60 s 文件），在 `overlap-verify-start` 后 3 s 通过 `AttachConsole` + `GenerateConsoleCtrlEvent(CTRL_C_EVENT)` 注入 Ctrl+C：52.9 s 内退出（exit 0），CSV 两行均 `ABORTED/interrupted`（待校验文件与编码中文件各一行），记录 `overlap-verify-aborted` / `batch-aborted`，summary `aborted=true`，输出目录为空、partial/`verify-async-*` 残留 0、ffmpeg/ffprobe 残留 0。
    - **文档**：`docs/ENV-VERIFICATION-MATRIX.md` §3.4、`README.md`、`VERSION.txt`、`docs/REVIEW-HISTORY.md` 同步；无代码/测试契约变更。真实电影长片（>10 分钟）与 `-VerifyThreads` 非默认档长片曲线仍待补测。
  - **V3.29.144（2026-12-26，-OverlapVerify 11 分钟合成片与校验线程非默认档补测）**：
    - **11 分钟 1080p24 合成长片**：`.tmp-long10` 用 `testsrc2` + `sine` 生成 660.0 s、1920×1080 24 fps H.264/AAC（903,379,478 B）并硬链接成 2 文件，`-Profile movie -Encoder auto -Preset medium -MinGainPercent 0 -LowGainRetries 0 -Thumbnail none -NoProgress -NoColor -ExitWithCode -VerifyThreads 4`。同步 vs `-OverlapVerify`：包装墙钟 194.41 → 156.88 s（−19.3%），批内部耗时 193.41 → 155.97 s，编码合计 83.68 → 97.95 s（+17.1%，编码/校验争用），校验合计 101.67 → 101.16 s，`verifySharePercent` 54.9% / 50.8%，峰值工作集 391.6 → 416.1 MB（+6.3%），临时盘重叠峰值 1,298.6 MB（约 2×650 MB partial）；输出总字节均 1,361,725,948 B、2/2 SUCCESS、无 partial 残留。首次重叠尝试首文件在 10:17 处遇 `hevc_amf` `SubmitInput() failed with error 17` 自动回退 x265，已中止；同命令重试成功，报错原因未定位。覆盖 >10 分钟合成长片，真实电影长片仍未抽样。
    - **`-VerifyThreads` 非默认档 120 秒 4K60 曲线**：对 120 s 3840×2160 60 fps HEVC AMF 输出样本按 `VideoVerify` 同命令测 4 / 8 / FFmpeg 全核：无采样轮墙钟 31.8 / 31.43 / 33.32 s，CPU 106.03 / 113.25 / 123.12 s；20 ms 采样轮峰值工作集 174.9 / 299.5 / 546.7 MB（约 1.7× / 3.1×）。三档墙钟接近，8 线程/全核内存成倍上升，维持默认 4 线程；`-v error` 未打印实际线程数，线程数由参数位置推定。
    - **文档**：`docs/ENV-VERIFICATION-MATRIX.md` §3.1/§3.4 与状态行、`README.md`、`VERSION.txt`、`docs/REVIEW-HISTORY.md` 同步；无代码/测试契约变更，实测临时目录经回收站清理。
  - **V3.29.145（2026-12-26，1-bit PNG 实测与文档一致性收尾）**：用 ffmpeg 生成 1200×800 `monob` 1-bit PNG（918 B），跑 `Compress-Image.ps1 -Profile photo -TargetFormat PNG -MinGainPercent 0` 并用 libvips 8.18.8 `pngsave --compression 6 --keep all` 复核：libvips 读为 8-bit `uchar b-w`（源 header `bits-per-sample: 1`），输出 8-bit 灰度 PNG（8,086 B），引擎按 `SKIPPED_NOT_SMALLER` 跳过、不发布，不承诺保留 1-bit 位深；同步修正 `ENV-VERIFICATION-MATRIX.md` 证据版本至 V3.29.145、§3.2 SMB 结论、长路径/索引色/1-bit PNG 行，`IMAGE-FORMAT-POLICY.md` §7 的 1-bit PNG 与并发内存曲线口径，`IMAGE-COMPRESSION-PROJECT-PLAN.md` 的 TIFF/BMP/AVIF 支持清单与 1-bit 进展，`README.md` 图片“还没做”，`docs/ISSUES.md` P-003 归档提示；无代码/测试契约变更，文档契约 151 项。
  - **V3.29.147（2026-12-27，V3.29.146 评估后不做的三项落地：sample 第三档 / 图片读锁 / 音频双读消除）**：
    - **清单指纹 `sample` 第三档**：`lib\common\CommonHash.ps1` 新增 `Get-SampledFileSha256`（头偏移 0、中 `floor(len/2)-512 KiB`、尾 `max(0,len-1 MiB)` 三段各 1 MiB 窗口，偏移去重升序送进同一个 SHA-256，读量封顶 3 MiB）；`Test-FileFingerprint` 增可选 `-SampleSha256`。三个引擎的 `-ResumeFingerprint` `ValidateSet` 均扩为 `metadata,sample,hash`（默认仍 `hash`）。清单兼容规则：视频清单写 `sourceSampleSha256`、图片 `source.sampleSha256`、音频 `source.sampleSha256`，`fingerprintMode=sample`，全量哈希留空；`sample` 产物切回 `hash` 判 `SKIPPED_STALE_EXISTING`（视频复用 `MANIFEST_HAS_NO_SOURCE_SHA256`，需 `-Overwrite` 或 `Repair-ResumeManifest.ps1` 补全量哈希）；`hash` 清单在 `sample` 口径下**退回全量哈希复核**（未改动复用、篡改仍 stale）；视频与音频的 `metadata` 产物（两种哈希都没有）在 `sample` 口径下判 stale（视频新原因 `MANIFEST_HAS_NO_SOURCE_SAMPLE_SHA256`，音频理由写明缺指纹）；图片的 `metadata` 产物仍记全量 `source.sha256`（供 mtime 变化时区分 touch 与改写），在 `sample` 口径下退回全量哈希复核、未改动可复用；图片 `metadata` 口径 mtime 变了时按清单里有的指纹类型（全量或抽样）复核。视频 `Get-SampledSourceFingerprint`（独立缓存 `$script:SampleFingerprintCache`）与 `Publish-Output -SourceSampleSha256/-SourceSampleLockHeld`；`Invoke-One` sample 口径同样先取 `FileShare.Read` 源读锁再取抽样指纹，持锁跳发布前抽样复核、无锁时新鲜抽样比对。
    - **图片引擎读锁跳二次哈希**：`lib\image\ImageWorker.ps1` 在 `hash`/`sample` 口径下处理前先以 `FileShare.Read` 打开源文件并持到发布完成（`source-lock-acquired`），发布前只查长度/mtime 并记 `publish-source-rehash-skipped`，不再把整文件读第二遍；拿不到句柄记 `source-lock-unavailable` 退回原有发布前二次哈希；`metadata` 口径不加锁；图片沿用旧行为，处理前仍算一次全量 `source.sha256` 写进清单（供 mtime 变化时区分 touch 与改写），发布前不复核。`lib\image\ImageManifest.ps1` 的 `Get-ResumeDecision` 按 `hash`/`sample`/`metadata` 三分支判定并记录 `source.sampleSha256`。
    - **音频 hash 模式双读消除**：`Compress-Audio.ps1` 在 `hash`/`sample` 口径下编码前先取源文件 `FileShare.Read` 读锁（per-file `try/finally` 释放，编码失败/低收益/取消 `break` 都释放在内），`hash` 第 1 次全读后发布前不再经 `Test-AudioSourceUnchanged` 整读第二遍（持锁 + 长度/mtime + `publish-source-rehash-skipped`）；`sample` 口径只读 3 MiB 抽样指纹，无锁时发布前新鲜抽样比对。`lib\audio\AudioOutput.ps1` 的 `Write-AudioSidecar` 增 `-SourceSampleSha256` 并写 `source.sampleSha256`，`Test-SidecarMatches` 按三档判定（`sample` 对 hash sidecar 退回全量哈希复核，`hash` 对 sample/metadata sidecar 判 stale）。行为变化：编码期间外部写/删/改源文件与视频侧一致改为共享冲突（写不进去），`Test-Audio-Encode.ps1` Run J 改为断言"被源读锁挡住、源哈希不变、照常 COMPLETED"；拿不到锁时（源已被写占用）记 `source-lock-unavailable` 后仍按既有语义失败且不记 skipped。
    - **测试**：`Test-Resume-Fingerprint.ps1` 16→38 项（视频/图片 sample 首轮、清单字段、视频 sample 首轮持源读锁并跳过发布前抽样复核事件、续跑复用、同大小同 mtime 篡改 stale、切回 hash 判 stale、hash 清单在 sample 下复用与篡改 stale；图片 metadata 清单记全量 sha256 并在 sample/hash 口径下退回全量复核复用；图片读锁事件、只读占用不挡锁、读锁阻断外部写入）；`Test-Audio-Encode.ps1` 26→34 项（Run S sample 五项；Run T 源读锁跳二次哈希、外部写入被挡、写占用记 unavailable 且不记 skipped）；`Test-Common-Module-Split.ps1` 公共库函数基线 25→26（`Get-SampledFileSha256`）；`Test-Video-Module-Split.ps1` 视频模块函数基线 90→91（`Get-SampledSourceFingerprint`）；`Test-Media-Contract.ps1` 71 项、`Test-Docs-Consistency.ps1` 151 项。
    - **文档**：`README.md`、`docs\CODE-MAP.md`（流程步 1/3/12、Publish-Output、清单字段、状态原因表、三引擎参数表与测试登记）、`CHANGELOG.md`、`VERSION.txt`、`docs\REVIEW-HISTORY.md` 同步；`Repair-ResumeManifest.ps1` 行为不变（对 sample/metadata 清单会补全量 `sourceSha256` 并改写 `fingerprintMode=hash`，作为切回 hash 的兼容路径）。
  - **复核修正（2026-12-27，相关提交 review）**：复核发现文档把 `metadata` 产物一概写成“两种哈希都没有、切 `sample` 判 stale”，但图片 `metadata` 清单实际记全量 `source.sha256`（`Get-ResumeDecision` 在 `hash`/`sample` 口径下走全量复核并复用，实测确认），已修正 `README.md` / `docs\CODE-MAP.md` / `CHANGELOG.md` / `VERSION.txt` / `docs\REVIEW-HISTORY.md` 与 `ImageManifest.ps1` 注释，并在 `Test-Resume-Fingerprint.ps1` 补 3 项断言（35→38：图片 metadata 兼容 2 项 + 视频 sample 首轮持源读锁/跳过发布前抽样复核事件 1 项）；同时修正 `Get-SampledFileSha256` 窗口重叠的措辞（按起始偏移去重，重叠字节按各自偏移重复计入）、`source-lock-acquired` 在 sample 分支的事件字段 `cachedHash`→`cachedSample`、`VERSION.txt` 里过期的 selftest 口径（299/322）。`Test-Overlap-Verify.ps1` 40→41 项（`New-VideoJob` 显式任务对象保留 `sourceSampleSha256`/`sourceSampleLockCanSkipRehash`/`sourceReadLock` 断言）；`.github\workflows\pipeline.yml` 上传 `.pipeline-logs`（隐藏目录）补 `include-hidden-files: true`，修复 `upload-artifact` 报 `No files were found` 且不产 artifact 的既有 warning。
  - **V3.29.148（2026-12-28，代码 review 落地四处：音频发布覆盖策略 / 跨卷发布回退原子性 / 队列多根折叠误丢 / runner 凭据权限）**：
    - **音频发布覆盖策略口径对齐**：`Compress-Audio.ps1` 原先任何模式都以 `-Overwrite:$true` 调 `Publish-AudioFile`，绕过“存在即跳过 / 无 sidecar 不覆盖 / `-ReplaceUntracked`”保护；改为按计划计算 `$allowReplace = $Overwrite -and -not ($OutputMode -eq 'source' -and -not (Test-Path -LiteralPath $existingSidecar) -and -not $ReplaceUntracked)` 传入，发布瞬间目标被并发创建且无 sidecar/未 `-ReplaceUntracked` 时记 `SKIPPED_UNTRACKED_EXISTING` 并计入需人工处理（exit 1），其余失败仍按 `FAILED`。`lib\audio\AudioOutput.ps1` 的 `Publish-AudioFile` 增 `-Overwrite` 开关。
    - **跨卷发布回退原子化**：`lib\common\CommonAtomicFile.ps1` 的 `Publish-FileAtomically` 跨卷回退路径由“先删目标再移动”改为备份舞步（目标→`.fbe-bak-<8hex>`→移入新文件→成功删备份 / 失败恢复备份），消除“目标已消失且新文件未到位”的丢数据窗口。
    - **队列多根折叠误丢同级修复**：`queue/src/Fbe.Queue.Core/MediaKinds.cs` 根折叠在“该根输出已覆盖到目标盘”时由 `break` 改 `continue`——原 `break` 会在同名文件分布在多个源根时把其余同级文件一并丢弃、只排 1 个，现只跳过该文件。
    - **runner 凭据权限收紧**：`actions-runner/.credentials` 与 `.credentials_rsaparams` 的 ACL 未受保护（`Authenticated Users` 可改、`Users` 可读），新增管理员脚本 `actions-runner/protect-runner-credentials.ps1`（`icacls /inheritance:r` + 仅 owner/SYSTEM/Administrators）。
    - **测试与文档**：`Test-Publish-Atomically.ps1` 20→23 项（文本原子写、音频发布覆盖开关、跨卷回退保护静态契约）；`SelfTest` 核心 299→300、含引擎 322→323（新增“多源根同名折叠”用例）；`README.md` / `queue/README.md` / `docs/CODE-MAP.md` / `docs/QUICKSTART.md` / `docs/ARCHITECTURE-V3.30.md` 同步计数与 23 项文案。`dotnet build` 0 警 0 错，`selftest` 300/0/0，`Test-Docs-Consistency` 151/0，`Test-Publish-Atomically` 23/0，受影响 10 个回归脚本全 PASS。
  - **V3.29.146（2026-12-27，视频链路复核落地：源哈希可取消 + HEVC 跳过判定前移）**：
    - **P2 源哈希可取消**：`FbeNative.Hash` 增带 `CancellationToken` 的 `Sha256File` 重载、用 `ConditionalWeakTable<Task<string>, CancellationTokenSource>` 登记进行中的异步哈希并提供 `Cancel(Task<string>)`（取消后挂观察器；`Sha256FileAsync` 把同一 token 传给 `Task.Run`，终态为 Canceled 而不是 Faulted）。`Invoke-OneEpilogue` 在源哈希未完成时先 `Cancel` 再 `Wait(5000)`，记 DEBUG `source-hash-cancel-requested`；等不到仍记 WARN `source-hash-abandoned` 兜底；`Wait` 抛 `AggregateException`（取消/异常终态）按已收口处理。`Start-SourceHashAsync` 返回 `Task<string>` 的契约不变，`New-VideoJob` 字段表与 90 个模块函数基线不动。
    - **P3 HEVC 跳过判定前移**：`Invoke-One` 把参数完整性校验、缩放计算（`-MaxShortEdge`/`-MaxHeight`/奇偶与 SAR 归一）、`-SkipExistingHEVC` 判定、`outputResolutionClass`/`scaleFilter` 整块移到 `$fieldOrder` 与 `idet` 探测之前——未声明 `field_order` 的 HEVC 源在 `-SkipExistingHEVC` 下不再白跑最多 3 次 `idet` 解码；行为变化：`InterlacePolicy=skip` 下的隔行 HEVC 源状态由 `SKIPPED_INTERLACED` 变为 `SKIPPED_EXISTING_HEVC`（同为跳过，不影响退出码）。
    - **测试**：`Test-Source-Hash-Background.ps1` 4→11 项（同步重载对照 Get-FileHash、8 GB 稀疏文件 Cancel 后 5 秒内落定且终态 Canceled、桩 exit 1 集成断言退出码 1 + 出现 `source-hash-cancel-requested` + 无 `source-hash-abandoned`）；`Test-Interlace-Policy.ps1` 13→16 项（unknown 场序 HEVC MPEG-TS + `-SkipExistingHEVC` 行为用例，旧代码负对照失败）；`Test-Media-Contract.ps1` 70→71 项（`Invoke-One` 函数体顺序 AST 断言，HEVC 跳过须带 `-not $needScale`）。
    - **文档**：`README.md`、`docs/CODE-MAP.md`（流程步 8/9 对调、状态表步号与 3 处测试登记）、`docs/REVIEW-HISTORY.md`、`VERSION.txt`、`CHANGELOG.md` 同步；配置项（`-OverlapVerify`、`-EstimateSamplePoints 1`、`-ResumeFingerprint metadata`）维持手动开启、默认值不变。
  - **CI 触发收敛（2026-12-25）**：`.github/workflows/pipeline.yml` 与 `release.yml` 的 `push` 增加 `paths-ignore`（`docs/**`、`**/*.md`），纯文档提交不再触发约 20 分钟的自托管全量流水线（近 30 天 159 次运行里 135 次被下一次 push 的 `cancel-in-progress` 取消，连续改文档是主要来源），也不再重新出包；`pipeline.yml` 的 `cancel-in-progress` 保留，动到代码的 push 仍跑全量（含 `Test-Docs-Consistency`）。纯文档 push 的文档契约由新增 `.github/workflows/docs.yml` 补跑：GitHub 托管 `windows-latest` 上只执行 `Test-Docs-Consistency.ps1`，不占自托管机器；`release.yml` 的路径过滤不作用于 tag push，`v*` tag 照常发 Release。

### 交付

- **脱敏加固（P1-1）**：`ReviewBundleExporter` 路径候选扫描扩到正斜杠盘符路径 `C:/...` 与 `file:///C:/...`，JSON 字符串内嵌绝对路径也纳入替换；脱敏末尾再按本机 `Environment.MachineName`（边界匹配）替换为 `<host>`，并把 `\Users\<本机用户名>\` 路径段中的用户名替换为 `<user>`。
- **未完成批次事件（P2-1）**：`BuildEventsJsonl` 只要批次还有活动段（Pending/Running，`HasActiveSegments()`）就不设事件窗口上界；仅全部段到终态时按最后 `FinishedUtc + 5s` 收口。既修复无 `finish` 时 `DateTime.MaxValue.AddSeconds(5)` 溢出被逐行 catch 吞掉全部队列事件，也修复"部分段已完成、后续段仍在跑/仍可追加"时按已完成段提前收口丢掉后续 `add` / `segment-finish` 事件（2026-12-23 复核修正）；自检未完成批次用例补"一段已完成 + 一段 Pending + 晚到 add 事件"覆盖。
- **质量列口径（P2-2 / P2-3）**：`jobs.csv` 与 `settings-snapshot.json` 的 `QpI/QpP` 仅在实际 `rateControl == CQP`（AMF CQP）时取 `amfQpI/amfQpP`，其余行留空；`QualityTarget` 在 AMF CQP 下取 `amfQpI`，非 CQP 走 `effectiveCrf/quality/...`。视频清单验证级别改按顶层扁平字段 `structureVerified` / `fullDecodeVerified` / `decodeVerifySkipped` 解析，不再把数字型 `validationVersion` 当字符串读。
- **统计口径（P2-4）**：跳过项（`SKIPPED_*` / `IsSkipped` / `State=Skipped`）不再计入 `bytes` 汇总、`bestGain` / `worstGain` / `largerThanSource` 及逐行 `SavedBytes/ReductionPercent/CompressionRatio`；`bytesByKind.<kind>` 增加 `skipped` 单列；Markdown 体积段写明口径并显示 `跳过 N`，表格数值按 invariant 格式化并转义 `|` 与换行。
- **CSV BOM（P2-5）**：`jobs.csv` 写 UTF-8 BOM（与引擎侧 `utf8BOM` 输出一致），其余报告文件仍无 BOM；`WriteFile` 临时文件名加 GUID 后缀，避免并发/重入撞名。
- **重生成清理与日志作用域（P2-7）**：`RunReportWriter.Write` 重生成前清空 `reportDir/logs` 与 `reportDir/manifests`（失败只加 warning），`manifests/` 同名副本冲突时自动加 `-2/-3` 后缀；`ClassifyResourceEvents` 只扫描本次实际拷贝的日志文件，旧尝试残留日志不再污染 `resources.throttling` / `resources.qualityReduction`。
- **顺手项**：Worker 自动报告移到 `segment-finish` 事件之后（P3-1），保证报告包含本批最后一条队列事件；`BuildEngineVersionsDocument` / `QueueElapsedSeconds` / `BuildJobRow` 清理未用参数。
- **ReportLocation 完整落地（V3.29.129）**：`ReportLocation` 三模式齐全——`central`（默认，状态目录同级 `Reports`）、`custom`（`--report-dir` / 配置 `reportDirectory`）、`source-root`（中央报告照常生成，另把完整副本拷到源根 `_ffmpeg-reports\<RunId>`；源根取批次 `MirrorRoot`，空则取输入公共祖先；`run-summary.json` 的 `reportLocation`/`reportLocations` 列出模式与全部位置）；`--report-location central|source-root|custom` 仅 `report`/`bundle` 可用；独立配置文件 `<stateDir>\report-location.json`（`reportLocation` / `reportDirectory`，不动 `queue-v1.json`，避免只读命令与运行中实例抢写快照）；显式 CLI 参数优先并写回该配置；Worker 自动报告与 TUI `Ctrl+B` 按持久化值解析；`custom` 无目录或路径非法时告警回退 Central；`--report-dir` 与显式非 custom 模式同时给出时直接报错。
- **评审批次 3（P3-3~P3-15，V3.29.128 内处理）**：`conflict` 计数改按 `Status`/`SkipReason`/`ErrorCode` 中的 `CONFLICT` 统计（此前只看 status 列恒 0）；取消段不再填 `ErrorCode`，不再进汇总 `errors`；`events.jsonl` 合并合成事件与队列事件后按时间戳排序，并同时读轮转的 `queue-events.1.jsonl`（不再漏前半段事件）；`jobs.csv` 文本单元格以 `= + - @` 或制表符开头加 `'` 前缀防公式注入；`RunReportPaths.SafeRunId` 拒绝 `.`/`..` 与尾部点（防跳出报告根）；配置签名排除 `VipsPath`；`--sanitize` 仅 `bundle` 可用、`--report-dir` 仅 `report`/`bundle` 可用（其它命令报错而非静默忽略）；拷贝失败时 `LogPath` 不再回退成日志目录绝对路径；视频清单补 `sourceFps`、`ReadManifest` 兼容读取，音频清单与 `Compress-Audio.ps1` 补记 `ffmpegVersion`（`FrameRate` 与音频 `EngineVersion` 不再恒空）；`jobs.csv` 与 `settings-snapshot.json` 的质量目标统一走 `QualityTargetFor`（含 CRF 回退），不再各算一套。
- **报告生成/导出非阻塞（P2-6，批次 2）**：`ReviewBundleExporter.Export` 去掉“全量 `File.ReadAllBytes` 进字典”的做法，改为两遍流式：脱敏时逐文本文件读入收集路径后丢弃，打包时逐文件读/改写或 `CopyTo` 流式写 zip，峰值内存只与最大单文件相当；`RunReportWriter.SafeReadLines` 改为 `FileShare.ReadWrite | Delete` 的流式逐行读（不再 `ReadLines().ToArray()` 整份进内存）；`EngineVersionProbe` 三个工具并发探测（最坏等待 3×3s → 1×3s，输出顺序不变）；Worker/取消批次的自动报告改到线程池后台执行（`Task.Run`，异常仍只记 `run-report-failed`），TUI `Ctrl+B` 导出复盘包改后台执行并在完成后写消息区（生成中重复按会提示稍候）。
- **自检稳定性**：`CoreGpuSamplerChecks` 等桩脚本写 `invocation.txt` 改为以 `FileShare.ReadWrite` 读并短重试，消除桩写入与自检读取撞车时的共享冲突异常（此前在托管 runner 上偶发把 289 项自检截断成 267 项）。
- **性能与资源预算（V3.29.130，2026-12-24）**：按 2026-12-24 外部性能评审报告 V3.29.128 性能优化与 Code Review 的复核结论落地——(1) **线程预算**：`lib/video/VideoPolicy.ps1` 新增 `Get-VideoThreadBudgetPlan`（预算 = clamp(核数 − 编码池 − 1, 4, 16)，解码取预算 × 0.6、滤镜取余量，各钳 2..8），`Compress-Video.ps1` 的 `-DecoderThreads` / `-FilterThreads` 仍默认 -1，但自动档由"各自半核"改为按预算推导（16 核 pools=8 → 解码 4 / 滤镜 3；8 核 2/2、12 核 2/2、24 核 8/7、32 核 8/8），日志与批次事件标注「自动:预算N=d+f」；`-X265Pools` 默认仍为 8，不进 `encoderParamHash`，存量 x265 归档不会因本次变更判 `SKIPPED_STALE_EXISTING`。(2) **验证线程上限 + 超时修复**：新增 `-VerifyThreads`（默认 -1 = max(2, min(4, ⌈核数/4⌉))，≤0 逃生口交 FFmpeg 默认），`lib/video/VideoProbe.ps1` 新增 `Get-DecodeVerifyThreadArgs` 并接线到 `Test-StrictDecode`、`Test-OutputMatchesPlan`、`Test-ExistingOutput` 与封面解码 `Test-ThumbnailImage`（`-threads` 置于 `-i` 之前，只约束解码器）；清单 / summary / 事件 / `Run-NightBatch.ps1` 透传同步；同时修复既有产物验证 `Test-ExistingOutput` 超时参数误用尚未赋值的 `$duration` 导致恒按 120s 生效的问题（改用 `$existingDuration`）。(3) **队列透传预估采样**：`BatchSettings` 新增 `VideoEstimateSampleSeconds`（默认 8，0 = 关，钳 0..60）与 `VideoEstimateSamplePoints`（默认 3，钳 1..5），`BatchSettingsEngineAdapter` 仅在偏离默认时向引擎派发 `-EstimateSampleSeconds` / `-EstimateSamplePoints`；TUI `F10` 新增第 12 项「预估采样」（关 / 快 8s×1 / 准 8s×3），日志目录、关闭项顺延为 13 / 14。(4) **GPU 旁路采样器**：`GpuSamplerHost.IntervalSeconds` 2→5（通配计数器单次查询约 2s，原间隔等于无休眠连打）；`Measure-Gpu-Counters.ps1` 等待改为 ≤250ms 分片并逐片检查停止哨兵，修正长 `Start-Sleep` 拖满 `StopWaitSeconds=12` 被强杀丢汇总的问题。(5) **自检与文档**：`SelfTest.Runtime.cs` 新增 5 条预估采样断言，`CoreCheckCount` 289→293、`EngineCheckCount` 312→316；`Test-Media-Contract.ps1` 67→69 项（三参数默认 -1、预算推导与日志、验证线程 helper 接线 ≥3 处、既有验证超时回归断言）；`Test-Video-Module-Split.ps1` 16 项（函数 78→80）；`README.md`、`queue/README.md`、`docs/{CLI-AND-TUI-USAGE,QUICKSTART,ARCHITECTURE-V3.30,CODE-MAP,TROUBLESHOOTING}.md` 同步；复核报告另记 S5 观察项（图片中间文件早删、低收益重试文档、哈希缓存不实现）留待后续。
- **性能评审复核：看门狗采样循环、取消响应与源文件读锁（V3.29.131，2026-12-24）**：按 2026-12-24 性能评审报告（P0 编码中温控/GPU 看门狗可能一直不执行；P1 取消缺口、校验线程、默认 hash 双读）复核并落地——(1) **P0 采样循环**：`lib/video/VideoEncoder.ps1` 的 `Invoke-FfmpegWithProgress` 原来把温控与 GPU 采样写在 `while (-not $readTask.Wait(1000))` 的"无进度行"分支里，`-stats_period` 默认 1 秒时只有毫秒级时序错位才进得去；改为 `$readTask.Wait(250)` 时间片：每片都做停摆判定（仅超时片）、队列取消检查（不再只限非 `-Quiet`）、温控与 GPU 采样（沿用各自 `NextSampleUtc` 节流），有新行再消费进度并继续，进度持续输出时看门狗照常触发；`-ThermalWatchdog` / `-GpuUtilObserve` / `-GpuUtilWatchdog` 的武装条件补 `-not $Quiet`（`-Quiet` 调用同样武装采样与取消）。(2) **P1 取消响应**：`lib/video/VideoProbe.ps1` 的 `Invoke-LoggedNative` 新增 `-PollCancel`（透传 `Invoke-CapturedNative`，返回对象带 `Cancelled`），`Test-StrictDecode` 接线并返回 `Cancelled`；`lib/video/VideoVerify.ps1` 的 `Test-OutputMatchesPlan`（完整解码、失败归因、音频兜底复核）与 `Test-ExistingOutput`（既有产物验证）均接线 `-PollCancel`，取消时返回 `Cancelled=$true` 并记 `decode-verify-cancelled` / `existing-decode-verify-cancelled`（不进入超时/归因/失败分支）；`lib/video/VideoRunner.ps1` 收到取消后置队列取消、清理临时产物并记 `queue-cancelled` 收口；`Invoke-FfmpegSampleEstimate` 与 `Measure-EstimateStartupOverhead` 在采样前后检测队列取消，取消即 `Reason="cancelled"` 提前收口；AMF 预估失败回退条件补 `-not (Test-QueueCancelled)`。(3) **P1 源文件读锁**：`VideoRunner.ps1` 默认 `-ResumeFingerprint hash` 且源无缓存指纹时，编码前以 `FileShare.Read` 打开源文件并持有句柄至发布完成（记 `source-lock-acquired`；拿不到记 WARN `source-lock-unavailable` 继续原有流程），`finally` 释放；`lib/video/VideoOutput.ps1` 的 `Publish-Output` 新增 `-SourceLockHeld`，为真且 `SourceSha256` 非空时跳过发布前二次重读、记 `publish-source-rehash-skipped`，否则照旧全新读一遍比对。压制期间同步工具写/删/改名源文件会收到共享占用错误；已以写占用打开的源文件在后台哈希阶段按既有语义 `FAILED`。(4) **回归测试与文档**：新增 `Test-Watchdog-Cancel-Lock.ps1`（自建 FFmpeg 桩，45 项断言：慢进度桩探针计数、`-Quiet` 武装与循环结构、解码/既有验证/预估采样取消 0.5 秒收口与 ABORTED/exit 90/无残留、源读锁生效与占用回退）；`Test-Thumbnail.ps1` 手工装载清单补 `Get-DecodeVerifyThreadArgs`（V3.29.130 拆分遗留）；`Test-Docs-Consistency.ps1` 登记新测试；`README.md`、`docs/CODE-MAP.md`、`docs/ARCHITECTURE-V3.30.md`（测试脚本 65→66）、`docs/REVIEW-HISTORY.md`、`VERSION.txt` 同步。P2 建议（短片降采样点、编码/校验重叠、队列/引擎 GPU 采样去重）留待日志统计；校验解码线程上限已由 V3.29.130 `-VerifyThreads` 落地。
- **自检与文档**：`SelfTest.Report.cs` 夹具改用真实视频清单字段（CQP 视频清单、CRF 视频清单），新增 4 项断言（CRF 清单质量列与验证级别、跳过高收益项不进极值/体积且 `byKind.skipped` 计数、重生成清旧日志且 `jobs.csv` 带 BOM、未完成批次仍保留队列事件），脱敏断言扩到正斜杠、`file:///`、机器名与用户名段；`CoreCheckCount` 285→**289**、`EngineCheckCount` 308→**312**。`OUTPUT-AND-REVIEW-ARTIFACTS.md`、`CLI-AND-TUI-USAGE.md`、`queue/README.md`、`CODE-MAP.md`、`ARCHITECTURE-V3.30.md`、`QUICKSTART.md`、`README.md`、`VERSION.txt`、`REVIEW-HISTORY.md`、`PROJECT-PLAN.md`、`ENV-VERIFICATION-MATRIX.md`、`PRD-V3.23.0-MEDIA-QUEUE.md`、`ISSUES.md` 同步到 V3.29.128。
- **S5 观察项（V3.29.130 同批，2026-12-24）**：(1) **图片阶段文件早删**：`lib/image/ImageWorker.ps1` 的 autorot / flatten / thumbnail 三阶段成功后，确认新 `.v` 阶段文件存在、且上一阶段是中间文件（`$current` 初始值为源文件，源文件永不删）再删掉上一阶段临时文件；`$stages` 仍保留全部阶段名供异常路径与发布后收尾清理（已删的文件 `Test-Path` 为假自然跳过），多阶段大图不再全程同时占着所有中间文件。(2) **队列进度锁拆分 + 降频**：`EngineRunner.ReadProgress` 把文件读取、切行与 `EngineProgressUpdate.TryParse` 全部挪到队列锁外，`progressSync` 锁内只剩 `ApplyToGroup` + `onProgress`；保留 `internal static` 重载签名与 offset / 截断重读 / 半行 remainder / 协议错误审计语义；轮询间隔 200ms→400ms。`SelfTest.Storage.cs` 新增「进度锁」断言（多行只进一次 sync、坏行跳过、进锁时本批进度已应用到段），`CoreCheckCount` 293→**294**、`EngineCheckCount` 316→**317**。(3) **文档配方**：`README.md` 新增「可选：资源优先配方（V3.29.130）」（`-EstimateSampleSeconds 0` / `-EstimateSamplePoints 1` / `-LowGainRetries 0` 的直调与队列 `VideoEstimateSampleSeconds=0` / `VideoLowGainRetries=0` 对应设置，并写明 `-LowGainRetries 0` 会改变低收益文件的最终处置）；`queue/README.md` 知识库条目同步。(4) 仍留待后续：图片 anchor 改按体积取前 K=8 候选探测（等 100MP / 多 Worker 真机测量时一起做）。
- **复核待办收尾（V3.29.130 同批，2026-12-24）**：(1) **P3-2 线程日志单侧自动文案**：`Compress-Video.ps1` 的 `$threadBudgetNote` 在只有一侧是自动档时不再把整份预算推导值（d+f）当实际值打印——双侧自动保持「自动:预算N=d+f」，仅解码自动写「自动:预算N，仅解码=d；滤镜为显式值」，仅滤镜自动写「自动:预算N，仅滤镜=f；解码为显式值」（日志/批次事件可读性修正，不改任何传给 FFmpeg 的参数）；`Test-Media-Contract.ps1` 日志断言同步要求两种单侧标注都存在（仍 69 项）。(2) **P3-3 F10 低收益重试补 3 次档**：`QueueTui.cs` 的 `set-retry` 选择器从 3 项扩为 4 项（0 / 1 / 2 / 3 次，与引擎 `-LowGainRetries` `ValidateRange(0,3)` 及 README「0~3」一致），选中值同前直接写入 `VideoLowGainRetries`，当前值回显钳制 0..2→0..3。

### 验证

- `dotnet build queue\src\Fbe.Tui\Fbe.Tui.csproj -c Release -warnaserror`：0 警告 0 错误。
- `fbe-queue selftest --strict-skip`：**293 PASS / 0 FAIL / 0 SKIP**；`fbe-queue selftest --engines`：**316 PASS / 0 FAIL / 0 SKIP**。
- `Test-Docs-Consistency.ps1`：**149/149**。

### 仍未做（批次 2/3 与历史遗留）

- 批次 2 其余：无（P2-6 已在 V3.29.128 内处理）。
- 批次 3：无（P3-3~P3-15 已在 V3.29.128 内处理）。
- Phase 4 真实素材质量基准与真机矩阵项（见 `docs/ENV-VERIFICATION-MATRIX.md`）。

## V3.29.127 — Phase 3：批次复盘报告 RunReport、Review Bundle 与配置快照（2026-12-21）

按 2026-12-20 评估报告 Phase 3，补齐"批次跑完可复盘"的落盘链路：每个 RunId（批次 Id）生成完整报告目录与可分享的复盘包；同时把 Phase 4 里"资源节流 vs 主动降质"的记录分离落到报告统计。

### 交付

- **RunReport 生成器**：新增 `queue/src/Fbe.Queue.Core/RunReport.cs`。`RunReportWriter.Write(snapshot, batch, options)` 原子写出 `run-summary.json` / `run-summary.md` / `jobs.csv`（规范 45 列）/ `events.jsonl`（统一 `timestampUtc` / `runId` / `queueId` / `jobId` / `mediaKind` / `event` / `data` 信封，合成 job-* 生命周期事件并归一化队列事件流）/ `environment.json` / `settings-snapshot.json` / `engine-versions.json`，并复制 `logs/<jobId>/`（队列日志、引擎 job 日志、result.json）与 `manifests/`（不复制媒体文件）。摘要含计数、按媒体类型字节/节省/压缩比、最差/最大收益、变大项、低收益跳过项、错误 Top N、视频 FPS/实时倍速、验证级别分布与 GPU 采样摘要。
- **配置快照**：`settings-snapshot.json` 记录请求设置、`configurationSignature`（去掉输出方式/输出根/镜像根后的媒体策略签名，换报告或输出位置不改签名）与每条任务的 `effectiveParameters`（从引擎 sidecar manifest 解析 `actualEncoder` / `rateControl` / `effectiveCrf` / `amfQpI` / `amfQpP` / `preset` / 版本 / `encoderParamHash` 等，缺失时回退段字段）。
- **Review Bundle**：`ReviewBundleExporter.Export(reportDir, zipPath, sanitizePaths)` 把报告目录打成 zip（排除 `.zip/.tmp` 与媒体扩展名，媒体正文永不打包）；`--sanitize` / `sanitizePaths: true` 对 JSON/JSONL/CSV/Markdown/日志/清单做路径脱敏（绝对路径映射为 `<abs>/<文件名>` 并正则兜底），脱敏后不含盘符或用户名绝对路径。
- **队列自动报告与 CLI/TUI 入口**：新增 `QueueService.Reports.cs`（`GenerateReport` / `ExportReviewBundle` / `TryWriteRunReportBestEffort`），Worker 整批收工与整批取消（无活动段）时 best-effort 自动生成，失败只记 `run-report-failed` 事件；CLI 加 `report [批次前缀] [--report-dir <目录>] [--json]` 与 `bundle [批次前缀] [--out <zip或目录>] [--sanitize] [--report-dir <目录>] [--json]`；TUI 加 `Ctrl+B` 导出复盘包并在消息区显示 zip 路径。`report` / `bundle` 归入只读命令（不受包主版本偏差阻断派发）。默认报告根为状态目录同级 `Reports`（`%LOCALAPPDATA%\FFmpegBatchEncoder\Reports`）。
- **Phase 4 部分（资源节流 vs 主动降质分离）**：报告扫描引擎事件日志，把 `thermal-pause` / `thermal-wait` / `thermal-encode-pause` / `gpu-util-pause` / `gpu-util-wait` / `gpu-util-duty*` / `thermal-sensor-missing` 计入 `resources.throttling`，把 `gpu-util-downshift` / `low-gain-retry` 计入 `resources.qualityReduction`，两者分别计数互不混淆；真实片源质量基准集、AMF CQP vs x265 CRF 对照与图片内存曲线仍需真实素材/真机，留在 `docs/ENV-VERIFICATION-MATRIX.md`。
- **自检与文档**：新增 `SelfTest.Report.cs` 9 项（CLI 解析、`Ctrl+B` 键位、报告文件齐全、摘要计数/字节/变大项/错误、CSV 转义与 `settings-snapshot` 实际编码器参数、配置签名不随输出/报告路径变化、引擎版本、复盘包不含媒体且脱敏无绝对路径、`QueueService` 包装按批次前缀生成/导出）；`CoreCheckCount` 276→**285**、`EngineCheckCount` 299→**308**。`OUTPUT-AND-REVIEW-ARTIFACTS.md` 状态改为 Phase 3 已实现（Central + Custom，SourceRoot 与持久化 `ReportLocation` 设置仍待后续）；PRD §0、ARCHITECTURE、CODE-MAP、queue/README、CLI-AND-TUI-USAGE、VERSION、README、CHANGELOG、ISSUES、PROJECT-PLAN、REVIEW-HISTORY、ENV-VERIFICATION-MATRIX 同步到 V3.29.127。
- **S5 观察项（V3.29.130 同批，2026-12-24）**：(1) **图片阶段文件早删**：`lib/image/ImageWorker.ps1` 的 autorot / flatten / thumbnail 三阶段成功后，确认新 `.v` 阶段文件存在、且上一阶段是中间文件（`$current` 初始值为源文件，源文件永不删）再删掉上一阶段临时文件；`$stages` 仍保留全部阶段名供异常路径与发布后收尾清理（已删的文件 `Test-Path` 为假自然跳过），多阶段大图不再全程同时占着所有中间文件。(2) **队列进度锁拆分 + 降频**：`EngineRunner.ReadProgress` 把文件读取、切行与 `EngineProgressUpdate.TryParse` 全部挪到队列锁外，`progressSync` 锁内只剩 `ApplyToGroup` + `onProgress`；保留 `internal static` 重载签名与 offset / 截断重读 / 半行 remainder / 协议错误审计语义；轮询间隔 200ms→400ms。`SelfTest.Storage.cs` 新增「进度锁」断言（多行只进一次 sync、坏行跳过、进锁时本批进度已应用到段），`CoreCheckCount` 293→**294**、`EngineCheckCount` 316→**317**。(3) **文档配方**：`README.md` 新增「可选：资源优先配方（V3.29.130）」（`-EstimateSampleSeconds 0` / `-EstimateSamplePoints 1` / `-LowGainRetries 0` 的直调与队列 `VideoEstimateSampleSeconds=0` / `VideoLowGainRetries=0` 对应设置，并写明 `-LowGainRetries 0` 会改变低收益文件的最终处置）；`queue/README.md` 知识库条目同步。(4) 仍留待后续：图片 anchor 改按体积取前 K=8 候选探测（等 100MP / 多 Worker 真机测量时一起做）。

### 验证

- `dotnet build queue\src\Fbe.Tui\Fbe.Tui.csproj -c Release -warnaserror`：0 警告 0 错误。
- `fbe-queue selftest --strict-skip`：**285 PASS / 0 FAIL / 0 SKIP**；`fbe-queue selftest --engines`：**308 PASS / 0 FAIL / 0 SKIP**。
- `Test-Docs-Consistency.ps1`：**149/149**；全量流水线（`Invoke-Pipeline.ps1 -SkipPublish -WithEngines -KeepGoing`，日志 `%TEMP%\fbe-pipeline-v329127b`）64/65 通过，唯一 `Test-Publish-Bundle.ps1` 失败是解压目录同名 `bundle` 目录把 `bundle` 命令吃成入队路径；已在 `Program.Parse` 让 `report` / `bundle` 显式命令优先于路径判定，修复后单独复跑 `Test-Publish-Bundle.ps1` 全绿（退出码 0）。

### 仍未做（Phase 4 真机/真实素材项）

- 真实片源质量基准集、AMF CQP 与 x265 CRF 真实质量/体积/速度/硬件负载对照、大图片 × 多 Worker 内存曲线、GpuUtilDownshift 真实素材质量影响评估；便携包异地 Windows（P0-08）、SMB/exFAT、XMP/IPTC/GainMap、>100MP、长路径/UNC、HDR 真素材等真机矩阵项。涉及资产/设备，当前自动化环境不能替代实测，已在 `docs/ENV-VERIFICATION-MATRIX.md` 如实标注待验。
## V3.29.126 — Phase 2：拆分队列服务与引擎运行器，收敛可变状态与进度锁边界（2026-12-21）

按 2026-12-20 评估报告 Phase 2 对 `queue/src` 做内部重构，外部命令行、TUI、引擎参数、输出与清单行为不变；同时落地评估 3.4：公开入口不再暴露内部可变对象、引擎进度写入统一收进队列锁。

### 拆了什么

- **QueueService partial 拆分**：`QueueService.cs` 1,494 → **320 行**（保留字段/构造/GPU 属性/Runner/LogDirectory/只读视图/`QueryHistory`/`ApplyPlan`/`StartWorker`/`IsWorkerRunning`/`Shutdown`/`Dispose`），按职责拆出 `QueueService.Lifecycle.cs`（510 行：对账/启动/写探针/取消/重试/保留/排序分组/`PickGroup`）、`QueueService.Gpu.cs`（121 行：GPU 采样启停与回填）、`QueueService.Worker.cs`（195 行：Worker 循环与迭代）、`QueueService.Outcome.cs`（283 行：组结果入账/字段回填/快照保存重试）、`QueueService.Progress.cs`（98 行：逐文件进度落盘/汇总重算/事件通知）；状态字段与 `_gate` 仍只在 `QueueService` 上，原有 `Intake` / `Settings` partial 不动。
- **EngineRunner 拆类**：`EngineRunner.cs` 1,421 → **628 行** 编排器，拆出 `BatchSettingsEngineAdapter.cs`（`BatchSettings` → 引擎参数适配层：`IsSourceMode` / `AppendOutputArguments` / `AppendKindArguments` / `AppendPolicyArguments` 及视频/图片/音频参数块）、`EngineArgumentBuilder.cs`（输入列表、输出参数、队列四参数、日志/清单目录等命令行拼装）、`EngineProgress.cs`（不可变 `EngineProgressUpdate` 记录、纯 `TryParse`、`IsFileScopedStage`、`ApplyToGroup`、`NormalizeForCompare`）、`EngineResultReader.cs`（`ResultDto` / `ReadResult` / `ReadErrorTail` / `StripAnsi`）、`EngineProcessSupervisor.cs`（`RunningJob` 改 internal、运行登记、取消/强杀/进程树终止、临时文件清理与日志串行化）。SelfTest / Preflight 依赖的 `BuildArguments` / `ScriptResolver` / `ReadResult` / `ApplyProgressLine` / `DrainWithinAsync` 等兼容转发入口全部保留。
- **SelfTest 纯逻辑迁出**：`SelfTest.cs` 5,263 行改为 `partial` 并拆为 6 个文件——`SelfTest.cs`（343 行：`Run` 编排、计数、`Add`/`AddSkipped`/`ProbeDeleteWorks` 与等待/建目录/哈希/探针/FFmpeg 运行共享 helper）、`SelfTest.Core.cs`（1,212 行：入队/类型锁/模式/对账/契约/schema/路径/键位/指标/视图快照等纯逻辑）、`SelfTest.Runtime.cs`（2,076 行：线程/门禁/取消回退/进度/Worker 韧性/关闭/分块/镜像根/稳定判定）、`SelfTest.Storage.cs`（998 行：跨卷/保留/历史/预检/策略）、`SelfTest.Engine.cs`（433 行：真实引擎端到端）、`SelfTest.Gpu.cs`（265 行：旁路 GPU 采样）；`Run` 的检查调用顺序与 `CoreCheckCount` / `EngineCheckCount` 不变。

### 评估 3.4：可变对象与锁外进度收敛

- **公开访问器只返回副本**：`QueueService.CurrentBatch` 返回 `DeepClone()`，`Defaults` 返回 `Clone()`，`RunningSegment` 返回 `Clone()`，`SegmentsSnapshot()` 与 `History` 的元素全部深拷（改返回值不再能回写队列内部）；新增 internal `LiveCurrentBatch` / `LiveDefaults` 仅供 `SelfTest` 注入"已完成段/整表同步"状态，生产与界面路径走 `ViewSnapshot()`。
- **进度写入进锁**：`EngineRunner.RunAsync` 增加可选 `Action<Action>? progressSync`，`ReadProgress` 把逐行 `ApplyProgressLine` 与 `onProgress` 回调包进该同步包装；`QueueService.Worker.cs` 的 `WorkerIterationAsync` 传 `work => { lock (_gate) work(); }`，引擎进度解析（`EngineProgressUpdate.ApplyToGroup`）与 `OnGroupProgress` 的节流落盘/汇总重算全部在 `_gate` 内执行；`ViewSnapshot()` 注释里"进度字段来自不同时刻"的残留边界删除。`SelfTest` 中依赖活引用的几处断言改走 `LiveCurrentBatch` / `LiveDefaults`（设置同步、镜像根追加、重试清理、视图快照），其余读取仍走公开访问器。

### 测试与文档适配

- `Test-Docs-Consistency.ps1`：进度 stage 对账改为同时扫描 `EngineRunner.cs` 与 `EngineProgress.cs`，正则接受记录的 `Stage` 属性；文档契约保持 **149/149**。`Test-Media-Contract.ps1` 的「队列按 job 指定引擎日志目录」改为合并读取 `EngineRunner.cs` + `EngineArgumentBuilder.cs`（67/67）。`CODE-MAP.md` 补齐 15 个新源码条目并更新 QueueService / EngineRunner / SelfTest 职责行；`ARCHITECTURE-V3.30.md` 更新 §0 Phase 2 状态、§4.2 partial 拆分表与 3 处行号引用；VERSION / README 标题 / CHANGELOG / REVIEW-HISTORY / PROJECT-PLAN / ISSUES P-005 / ENV-VERIFICATION-MATRIX / CLI-AND-TUI-USAGE / queue README 版本同步到 V3.29.126。
- `selftest` 项数保持核心 **276** / `--engines` **299**，`Test-*.ps1` 65 个不变。
- **S5 观察项（V3.29.130 同批，2026-12-24）**：(1) **图片阶段文件早删**：`lib/image/ImageWorker.ps1` 的 autorot / flatten / thumbnail 三阶段成功后，确认新 `.v` 阶段文件存在、且上一阶段是中间文件（`$current` 初始值为源文件，源文件永不删）再删掉上一阶段临时文件；`$stages` 仍保留全部阶段名供异常路径与发布后收尾清理（已删的文件 `Test-Path` 为假自然跳过），多阶段大图不再全程同时占着所有中间文件。(2) **队列进度锁拆分 + 降频**：`EngineRunner.ReadProgress` 把文件读取、切行与 `EngineProgressUpdate.TryParse` 全部挪到队列锁外，`progressSync` 锁内只剩 `ApplyToGroup` + `onProgress`；保留 `internal static` 重载签名与 offset / 截断重读 / 半行 remainder / 协议错误审计语义；轮询间隔 200ms→400ms。`SelfTest.Storage.cs` 新增「进度锁」断言（多行只进一次 sync、坏行跳过、进锁时本批进度已应用到段），`CoreCheckCount` 293→**294**、`EngineCheckCount` 316→**317**。(3) **文档配方**：`README.md` 新增「可选：资源优先配方（V3.29.130）」（`-EstimateSampleSeconds 0` / `-EstimateSamplePoints 1` / `-LowGainRetries 0` 的直调与队列 `VideoEstimateSampleSeconds=0` / `VideoLowGainRetries=0` 对应设置，并写明 `-LowGainRetries 0` 会改变低收益文件的最终处置）；`queue/README.md` 知识库条目同步。(4) 仍留待后续：图片 anchor 改按体积取前 K=8 候选探测（等 100MP / 多 Worker 真机测量时一起做）。

### 验证

- `dotnet build queue\src\Fbe.Tui\Fbe.Tui.csproj -c Release -warnaserror`：0 警告 0 错误；`fbe-queue selftest --strict-skip`：276 PASS / 0 FAIL / 0 SKIP；`fbe-queue selftest --engines`：299 PASS / 0 FAIL / 0 SKIP。
- 定向回归：`Test-Docs-Consistency.ps1` 149/149；`Test-Queue-Machine-Interface.ps1` 38/38；`Test-Fault-Injection.ps1` 15/15（2 项标注未覆盖）；`Test-Queue-History.ps1` 14/14；`Test-Engine-Contract.ps1` 42/42；`Test-Media-Contract.ps1` 67/67；`Test-NativeArgQuoting.ps1` 10/10；`Test-Engine-PathLogic.ps1` 12 项全过；`Test-Stability-Bounds.ps1` 12/12。
- 全量流水线：`Invoke-Pipeline.ps1 -SkipPublish -WithEngines -KeepGoing`（日志 `%TEMP%\fbe-pipeline-v329126b`）全绿——Environment / Build（0 警告 0 错误）/ SelfTest（299 PASS / 0 FAIL）/ Docs（149 PASS）/ Tests（65/65）均 OK；首次全量仅 `Test-Media-Contract.ps1` 的日志目录静态条因 `-LogDirectory` 搬进 `EngineArgumentBuilder.cs` 未扫描到，已改为合并读取两份源码（67/67），复跑全绿。

### 仍未做（Phase 3–4）

- Phase 3–4：RunReport / Review Bundle、真实素材基准集、资源节流 vs 主动降质、P0-08 等，见 `docs/ISSUES.md` 与 `docs/ENV-VERIFICATION-MATRIX.md`。
## V3.29.125 — Phase 1：拆分图片/音频/GPU 计数器与公共库为职责模块（2026-12-20）

按 2026-12-20 评估报告 Phase 1 / `docs/ISSUES.md` P-005，把 Phase 1 其余单体脚本全部拆成「入口 + 职责模块」，函数体逐字搬迁、外部行为不变；视频引擎已在 V3.29.124 拆分。评估报告 Phase 2–4 本轮未动。

### 拆了什么

- **图片引擎**：`Compress-Image.ps1` 2,819→**1,165 行**，50 个函数拆到 `lib\image\*.ps1` 11 个模块：`ImageHelpers`（5）、`ImageLog`（7）、`ImageProbe`（7）、`ImageOutput`（5）、`ImagePolicy`（2）、`ImageManifest`（8）、`ImageMutex`（3）、`ImageVips`（3）、`ImageVerify`（1）、`ImageReport`（5）、`ImageWorker`（4）。原脚本 `try` 块内嵌套的 21 个函数也一并移出到顶层模块，入口不再保留函数定义。
- **音频引擎**：`Compress-Audio.ps1` 1,028→**526 行**，24 个函数拆到 `lib\audio\*.ps1` 6 个模块：`AudioPolicy`（3）、`AudioProbe`（1）、`AudioOutput`（9）、`AudioEncoder`（5）、`AudioLog`（4）、`AudioNative`（2）。
- **GPU 计数器**：`Measure-Gpu-Counters.ps1` 963→**406 行**，14 个顶层函数拆到 `lib\gpu\*.ps1` 2 个模块：`GpuStats`（7）、`GpuThermal`（7）；`Get-ColumnStats` 是其调用方 `Get-GpuRunStatistics` 的体内辅助函数，按设计保留嵌套在 `GpuStats.ps1`。入口保留 `-LibraryOnly` 与 CLI 主流程。
- **公共库**：`lib\Fbe.Common.ps1` 782→**42 行**兼容入口，保留头注释、`$script:ManifestSignatureFields` / `$script:ManifestBackupSuffix` 赋值与顶层点源；25 个函数拆到 `lib\common\*.ps1` 6 个模块：`CommonCore`（4）、`CommonHash`（3）、`CommonAtomicFile`（2）、`CommonManifest`（9）、`CommonProcess`（6）、`CommonPublish`（1）。点源目录相对 `lib` 是 `common`（不是 `lib\common`）。
- **装载方式**：四个入口都在顶层按文件名排序点源对应 `lib\<area>\*.ps1`（共享脚本作用域）；模块内无顶层可执行语句、无 `param()`。图片/音频在 `. $commonLib` 之后点源；GPU 计数器在 `$script:EngineOrder` 之后点源；公共库由兼容入口点源 `lib\common\*.ps1`。

### 连带适配与修复

- `Test-Engine-PathLogic.ps1` 跨 `lib\common\*.ps1` 查找 `Get-CommonAncestorDir`；`Test-Gpu-Counters.ps1` 的 `Get-FunctionText` 回退 `lib\gpu\*.ps1`；`Test-ConvertTo-UtcTicks.ps1` 回退 `lib\image\*.ps1`；`Test-Publish-Atomically.ps1` 的图片引擎接线检查改为入口+`lib\image\*.ps1` 合并文本；`Test-Thumbnail.ps1` 与 `Test-Hdr-And-Hardware.ps1` 的公共函数查找回退 `lib\common\*.ps1`。
- `Test-Media-Contract.ps1` 增加 `Get-MergedScriptText`，图片/公共库/音频静态契约改为入口+模块合并文本，图片列扫描传入口+模块路径数组，67/67 通过。`Test-Docs-Consistency.ps1` 仅同步 `ARCHITECTURE-V3.30.md` 中越过新文件行数的 6 处行号引用，仍 145→149 项全过。
- 随包发布：`Publish-Queue.ps1`、`Test-Publish-Bundle.ps1`、`Verify-Bundle-OnNewMachine.ps1` 的随包清单/存在性校验覆盖 `lib\video|image|audio|gpu|common\*.ps1`，目录缺失或为空直接抛错。
- 图片并发 worker 修复：`Invoke-ImageWorkerBatch` 搬到 `lib\image\ImageWorker.ps1` 后，`$PSCommandPath`/`$PSScriptRoot` 指向模块文件，导致 worker 拉起 `lib\image\ImageWorker.ps1` 而不是入口脚本、并发分片全部 `FAILED`（`Test-Image-Regression.ps1` 首批流水线 6 项失败暴露）。改为按模块位置回推入口 `Compress-Image.ps1` 并以其目录为工作目录，重跑 41/41 通过。

### 测试与行为一致性

- 新增 4 个模块边界回归：`Test-Image-Module-Split.ps1`（14 项）、`Test-Audio-Module-Split.ps1`（14 项）、`Test-Gpu-Module-Split.ps1`（14 项，允许 `Get-GpuRunStatistics` 内嵌 `Get-ColumnStats`）、`Test-Common-Module-Split.ps1`（15 项，另断言点源目录为 `common` 且保留脚本级变量）；均校验入口零函数定义、模块清单/BOM/语法/顶层结构/函数归属不丢不重与真实装载来源。
- 行为对照：同一 1 秒 440Hz WAV 经拆分前/后 `Compress-Audio.ps1` 输出 `clip.archive.flac`，同为 20,440 字节、SHA-256 `C6B44FB9…E99765` 相同；同一 640×480 带噪 PNG 经拆分前/后 `Compress-Image.ps1` 输出 `noisy.png`，同为 554,956 字节、SHA-256 `CA38AC55…6267D8` 相同。视频引擎对照见 V3.29.124。
- 文档契约 145→**149**（`countedTests` 登记 4 个新测试）；`Test-*.ps1` 61→**65**；`selftest` 核心 276 / `--engines` 299 不变。

### 仍未做（Phase 2–4 与真机项）

- Phase 2：`QueueService` partial 拆分、`EngineRunner` 拆类、`BatchSettings` 适配层、`SelfTest.cs` 纯逻辑迁出、3.4 可变对象/锁外进度收敛。
- Phase 3：RunReport / Review Bundle；Phase 4：真实素材基准集、资源节流 vs 主动降质分离；P0-08 异地 Windows 便携包、SMB/exFAT、图片 XMP/IPTC/GainMap 与 >100MP、HDR 真素材等见 `docs/ENV-VERIFICATION-MATRIX.md`。

## V3.29.124 — Phase 1：拆分 Compress-Video.ps1 为职责模块（2026-12-20）

按 2026-12-20 评估报告 Phase 1 / `docs/ISSUES.md` P-005，把视频引擎从单体脚本拆成「入口 + 职责模块」，外部行为不变；图片/音频引擎、`Fbe.Common.ps1`/`Measure-Gpu-Counters.ps1` 模块化与 Phase 2–4 本轮未动。

### 拆了什么

- **入口与模块**：`Compress-Video.ps1` 从 5,076 行降到 **1,031 行**，只保留 `param`、环境/路径/运行态、批次主流程与模块装载；**78 个函数逐字搬迁**（按 AST extent 原样复制，不改函数体）到 `lib\video\*.ps1` 11 个职责模块：`VideoHelpers`（9）、`VideoLog`（8）、`VideoThermal`（10）、`VideoProbe`（11）、`VideoFingerprint`（8）、`VideoThumbnail`（11）、`VideoPolicy`（5）、`VideoEncoder`（6）、`VideoVerify`（2）、`VideoOutput`（7）、`VideoRunner`（1，`Invoke-One`）。
- **装载方式**：普通 `.ps1` 内部模块，由入口在 `. $commonLib` 之后顶层按文件名排序点源（共享脚本作用域，`$script:` 变量与参数动态解析与拆分前一致）。实测 `.psm1` 点源找不到命令、`Import-Module` 会丢调用方 `$script:`/参数变量，故不采用。模块内无顶层可执行语句、无 `param()`（避免 V3.29.122 那类点源覆盖参数问题）。
- **外部契约零变化**：唯一对外入口仍是 `Compress-Video.ps1`，参数表、默认值、退出码、编码参数、CRF/QP、收益门槛、输出命名、Manifest 与事件均未动。

### 连带适配与修复

- `Test-Docs-Consistency.ps1`：状态/事件/函数/stage 检查改为合并 `lib\video\*.ps1` 文本与 AST；BOM、函数定义、README 参数池等递归扫 `lib`；行号引用正则允许子目录路径；`ARCHITECTURE-V3.30.md` / `ADR-V3.30.md` / `REVIEW-HISTORY.md` 的 8+ 处行号引用改指模块文件。
- 8 个 AST 抽函数测试（`Test-Encoder-Fallback`、`Test-Estimate-Sampling`、`Test-Gpu-Util-Guard`、`Test-Hdr-And-Hardware`、`Test-Interlace-Detection`、`Test-Publish-Atomically`、`Test-Thermal-Guard`、`Test-Thumbnail`）的 `Get-FunctionText` 入口找不到函数时回退搜索 `lib\video\*.ps1`。
- `Test-Media-Contract.ps1`：原本只读 `Compress-Video.ps1` 文本与 AST 的 20 条静态契约（状态字面量、报表列、线程/AMF/预估/收益门槛/发布/温控/封面作用域）改为按入口+`lib\video\*.ps1` 合并文本与多文件 AST 检查，67/67 通过。
- `Test-NativeArgQuoting.ps1`：全文检查合并入口与模块文本；静态扫描修掉两处潜伏缺陷——`@("x")` 这类单表达式数组的 `Expression` 不是 `ArrayLiteralAst`（没有 `.Elements`，严格模式下直接抛错），以及 `-ArgumentList @(... $变量 ...)` 里的动态变量元素不应按裸路径字面量报错。
- 随包发布：`Publish-Queue.ps1` 的 `$bundleFiles` 追加 `lib\video\*.ps1`（缺目录抛错）；`Test-Publish-Bundle.ps1` 期望清单/哈希校验与 `Verify-Bundle-OnNewMachine.ps1` 存在性检查同步合并模块列表。

### 测试与行为一致性

- 新增 `Test-Video-Module-Split.ps1`（16 项）：入口零函数定义且顶层点源 `lib\video`；11 个模块文件清单、UTF-8 BOM、语法零错误、顶层只有函数定义且无 `param()`；78 个函数职责归属不丢不重；真实点源后 78 个函数全部可从 `lib\video` 解析。
- `selftest` 核心 276 / `--engines` 299 不变；文档契约 144→**145**（`countedTests` 登记新测试）；`Test-*.ps1` 60→**61**。
- 行为对照：同一 4 秒 720p 样片（`testsrc2` + 440Hz 正弦 AAC）分别用拆分前（`HEAD` 工作树）与拆分后入口编码，产物 `sample.hevc.mp4` 为 2,345,583 字节、**SHA-256 完全相同**；sidecar 清单逐字段比对只有 `completedAt` / `fullDecodeVerifiedAt` 两个时间戳不同。
- 本机全量回归：`Invoke-Pipeline.ps1 -SkipPublish -WithEngines` 全绿（Build 0 警告 0 错误；核心 selftest 276 PASS；含引擎 299 PASS；文档契约 145 PASS；`Test-*.ps1` 61/61 OK）。

### 仍未做（P-005 其余与 Phase 2–4）

- P-005 其余：图片/音频引擎拆分、`lib\Fbe.Common.ps1` 按职责拆分（保留兼容入口）、`Measure-Gpu-Counters.ps1` 模块 + CLI 包装。
- Phase 2：`QueueService` partial 拆分、`EngineRunner` 拆类、`BatchSettings` 适配层、`SelfTest.cs` 纯逻辑迁出、3.4 可变对象/锁外进度收敛。
- Phase 3：RunReport / Review Bundle；Phase 4：真实素材基准集、资源节流 vs 主动降质分离；P0-08 与 `docs/ENV-VERIFICATION-MATRIX.md` 其余真机项。
## V3.29.123 — 重构评估复核 + Phase 0 可靠性修复（2026-12-20）

对照 2026-12-20《ffmpeg-batch-encoder V3.29.122 项目评估与优化重构方案》逐条复核并落地其 Phase 0（P0-01/02/03/05/06/07）；Phase 1–4 结构性拆分本轮不动，登记为 `docs/ISSUES.md` P-005 与 `docs/ENV-VERIFICATION-MATRIX.md`。

### 修了什么

- **P0-01 六个 dotnet 桩测试的 TFM 根因**：原探测逻辑用 `dotnet --list-runtimes` 取已装运行时最高主版本拼出 `net11.0` 桩项目，而机器上只有 SDK 10.0.405 + 运行时 11.0.1，SDK 10 编译 `net11.0` 失败。新增 `TestKit.DotnetStub.ps1`（`Resolve-FbeStubTargetFramework` 读项目 `TargetFramework`，缺项目文件时回退 `global.json` 的 SDK 基线，SDK 不足或带 OS 后缀 TFM 明确报错）；`Test-Benchmark-Stall.ps1`、`Test-Probe-Timeout.ps1`、`Test-Source-Hash-Background.ps1`、`Test-Stall-Watchdog.ps1`、`Test-Stderr-Streaming.ps1`、`Test-Verify-Timeout.ps1` 全部改用该函数。
- **P0-02 引擎契约缺 `engine` 拒绝**：`EngineContract.Inspect` 对"带了 `schemaVersion` 但 `engine` 缺失/空白/与组类型不匹配"返回协议错误（`Ok=false, Legacy=false`），不再放行；无 `schemaVersion` 仍按 v0 legacy 兼容。
- **P0-03 / P0-05 进程所有权边界**：`EngineRunner` 从 `process.Start()` 起进入统一 try/finally；`_running` 登记与 `jobObject.Assign` 移入 try，`Assign` 抛异常收敛为 failed/ResultMissing 结果并完整回收进程树、释放 Job 对象。自检新增"Assign 抛异常：收敛为失败结果，进程被回收，作业对象释放且运行登记清空"。
- **P0-06 真实卷发布回归**：新增 `Test-Publish-RealVolume.ps1`（不传 `-ForceFallback`）：另一块 NTFS 卷（本机 E:）验证跨卷新文件、覆盖自动回退（事件 `publish-replace-fallback`）与清单事务；FAT32 可移动卷（本机 F:）验证同卷新文件、同卷覆盖（断言结果正确且 Fallback 标志与事件一致）、强制回退、跨卷 → FAT 回退与清单事务。**实测修正**：Windows 11 上 FAT32 的 `[IO.File]::Replace` 实际可用，同卷覆盖不走回退，`lib\Fbe.Common.ps1` 注释已同步更正。
- **P0-07 文档与基线**：版本升到 3.29.123；新增 `docs/ENV-VERIFICATION-MATRIX.md`（真实环境长期验证矩阵）；`docs/REVIEW-HISTORY.md` 补复核记录；`docs/ISSUES.md` 增 P-005（Phase 1 拆分 `Compress-Video.ps1` 任务书）；README / QUICKSTART / queue/README / ARCHITECTURE / CODE-MAP 同步计数与说明。

### 测试计数

- `selftest` 核心 272→276（新增 2 条契约纯断言 + 1 条派发链拒绝 + 1 条 Assign 异常注入），`selftest --engines` 295→299（本机 Windows 真机复跑：核心 276 PASS / 0 FAIL，含引擎 299 PASS / 0 FAIL）。
- 新增 `Test-Stub-TargetFramework.ps1`（10 项，覆盖真实 net10.0、SDK 10/11/9 矩阵、六脚本静态接线、缺项目文件回退与双重缺失报错）与 `Test-Publish-RealVolume.ps1`（10 项，找不到对应卷时该节 SKIP）；`Test-*.ps1` 共 60 个。
- 文档契约 142→144（`Test-Docs-Consistency.ps1` 计数表新增两项）。
- 本机全量回归：`Invoke-Pipeline.ps1 -SkipPublish -WithEngines` 全绿（Build 0 警告 0 错误；核心 selftest 276 PASS；含引擎 299 PASS；文档契约 144 PASS；`Test-*.ps1` 60/60 OK，含 `Test-Publish-RealVolume.ps1` 10/10 与 `Test-Stub-TargetFramework.ps1` 10/10）。

### 仍未做（评估报告 Phase 1–4 与 P0-04/P0-08）

- 未拆分 `Compress-Video.ps1` 等巨型文件，未统一三引擎生命周期，未把 `QueueService` / `EngineRunner` 内部拆类，未改 `CurrentBatch` / `RunningSegment` 可变对象与锁外进度更新；未建 RunReport 与质量基准集。
- 便携包异地 Windows 实机（P0-08）、SMB / exFAT、图片 XMP/IPTC/GainMap 与 >100MP、视频 HDR 真素材等真机验证仍待完成，逐项见 `docs/ENV-VERIFICATION-MATRIX.md`。
- 版本标签仍停在 `v3.29.50`，后续需按"RC → 全量 Windows 流水线 → 便携包验证 → 打标签 → Release Notes"的发布闭环补齐。

## V3.29.122 — P-003 真机矩阵收尾：修“双看门狗同开温控探针被吞”，P-004 隔离件防同秒覆盖（2026-12-14）

上轮 review 留下的两项悬置（`docs/ISSUES.md` P-003 / P-004）本轮全部闭环：一项是真机矩阵跑出来的**真实引擎缺陷**，一项是静态 review 发现的小修。

- **P1 双看门狗同开时温控探针从未被调用（已修）**：`Compress-Video.ps1` 启用 `-GpuUtilObserve` / `-GpuUtilWatchdog` 时会点源 `Measure-Gpu-Counters.ps1 -LibraryOnly` 取函数，而采样器自己的参数块也声明了 `ThermalProbeCommand` / `ThermalProbeArguments` / `ThermalJsonField`（它 CLI 记温度用）——PowerShell 点源会执行参数块，把这三个默认值写进引擎作用域，**覆盖刚绑定好的引擎温控参数**。后果：温控开关挂着但探针永远为空，一次都调不到，批次级检查直接报 `thermal-sensor-missing`（`-ThermalRequireSensor` 下整批停机）。判别实验锁死触发条件：单独温控正常、加任意 GpuUtil 参数（哪怕只传开关）必现；与参数顺序无关（绑定在前、点源在后）。修复：点源前快照三个值、点源后原样写回；采样器 CLI 参数名不动（改名会破坏既有命令行）。真机 6 场景矩阵（单开对照 A/B + 四交错场景 S1–S4，真 4K 负载、温度侧探针桩）全部通过：S2 里温控挂起 1 次 + 节流挂起 2 次同时发生、互不干扰，S4 取消路径进程树回收、无 `.partial` 发布。
- **P2 QueueStore 坏快照隔离件同秒覆盖（已修）**：`QuarantineLocked` 原用秒级时间戳 + `File.Move(overwrite: true)`，同一 UTC 秒内第二次读到坏快照会覆盖第一份隔离件、丢证据。改毫秒时间戳 + 重名追加 `-2`/`-3` 序号、`overwrite: false`，文件名仍按时间排序友好。
- **测试**：`Test-Thermal-Guard` 36 → **41**（新增“双守护同开”用例：探针恒返凉温 + `GpuUtilWatchdog` 开关，断言探针真被调用、文件完成、退出码 0、事件流无 sensor-missing、无 `.partial`——修复前此组合必失败）；队列 `selftest` 核心 **271 → 272**、`--engines` **294 → 295**（同秒两次隔离互不覆盖断言）。本机已跑：真机 6 场景矩阵（PASS 25 / FAIL 0，`matrix-results-run6.json`）、`Test-Thermal-Guard` 41 项全过、`dotnet build` + `selftest` 272/295、引擎语法解析。
- **文档**：P-003 / P-004 任务书标记完成并回填结果；`PROJECT-PLAN.md` §7 第 9 条组合矩阵缺口关闭（唯一已知行为级开放风险清零）；`ARCHITECTURE-V3.30.md` §0 开放项同步；README 温控节补“双开关同开”边界说明。

## V3.29.121 — 三项 P2 可靠性修复：采样归属、节流恢复、清单事务（2026-12-12）

V3.29.120 复审确认的三项 P2，全部落在异常路径上：正常压制产物不变，改的是"出岔子之后状态还对不对"。

- **P2 GPU 采样成绩单写错批次（已修）**：`StopGpuSampler` 原来在停止之后再读"当前批次"来回填。停止要等采样器自己收尾（最多十几秒），这期间用户追加任务会先把已完成批次归档进历史、再建新的当前批次，旧批次的 GPU 统计就写进了新批次。现在归属在 `StartGpuSampler` 开跑那一刻钉住（`_gpuSampleBatchId`），停止时按 ID 回填：`BackfillGpuSample` / `FindBatchByIdLocked` 先认当前批次、再认历史记录（历史里存的是同一批对象的引用，改它就是改快照）；找不到（已被保留策略淘汰）或没登记归属就不写，只记一句原因。`selftest` 新增一条断言：归档批次拿到成绩单、停止期间新建的当前批次不受牵连、未知 ID 与空 ID 都不写。
- **P2 利用率节流恢复失败却标成"已恢复"（已修）**：`NtResumeProcess` 返回失败时旧代码把 `Throttling` 清成 `false` 并记"放弃节流并继续编码"，可 ffmpeg 很可能还冻着——停摆计时器随即接管、不再重试，默认看门狗约 600 秒后杀掉它，关掉看门狗则可能永久卡住。现在失败保持"仍挂起"状态（停摆计时器继续被重置），每 2 秒重试、最多 5 次；决策抽成纯函数 `Get-GpuSuspendResumeAction`（`retry` / `abort` / `exited`），用尽预算才终止本文件并抛错（该文件 `FAILED`、不发布），事件 `gpu-util-resume-retry` 逐次留次数、`gpu-util-resume-abort` 留 PID、重试次数与 stderr 日志路径。进程已退出则停止重试、不判失败。`Test-Gpu-Util-Guard` 35 → **41**（纯函数 5 条 + 接线 1 条）。
- **P2 发布失败时旧产物的来源清单被提前删除（已修）**：视频与图片原本都是"发布前先删旧清单，再 `Publish-FileAtomically`"。发布失败、旧产物回滚成功时产物还在而清单没了，下次续跑会把它当成"无来源清单的文件"，只能人工处理。现在改成事务备份：`Backup-ManifestBeforePublish` 先把规范清单与产物旁旧 sidecar 同目录改名为 `<名>.fbe-mbak-<时间戳>`，并记下目标文件的大小与修改时间；`Restore-ManifestBackup` 只在"目标里还是发布前那个文件"时放回（目标缺失＝回滚也失败、目标被别的实例换成新文件，都不放，备份留在原处并记 `manifest-backup-kept`）；`Complete-ManifestPublish` 在发布成功后清备份。三条函数放在 `lib\Fbe.Common.ps1`，视频 `Publish-Output` 与图片发布段共用。音频没有这个顺序问题（先发布、成功后才删旁车），未改。`Test-Publish-Atomically` 11 → **19**（成功清备份、失败恢复两份清单、目标被换不恢复、目标缺失保留、无旧清单不动作、去重跳过缺失、两个引擎的接线）。
- **测试**：`selftest` 核心 **270 → 271**、`--engines` **293 → 294**（新增 1 条采样归属断言）；`Test-Gpu-Util-Guard` 35 → **41**；`Test-Publish-Atomically` 11 → **19**；文档契约 142 项不变。本机已跑：`dotnet build`、`selftest`、两个 PowerShell 回归（真 FFmpeg 端到端编码仍正常）。
- **仍未做**：温控与利用率节流同时启用时的挂起/恢复组合行为（两套状态机各自调用 `NtSuspendProcess` / `NtResumeProcess`）仍缺 Windows 真机长跑矩阵——需要覆盖"先温控后节流、先节流后温控、温度恢复时仍在节流、取消/异常退出"四种交错，本轮没有改这条路径。

## V3.29.120 — TUI 日志目录改为 Ctrl+L，绕开中文输入法吞键（2026-12-12）

- **问题**：日志目录入口原先只绑在汇总页的单字母 `L` 上。中文输入法会吞掉单字母，用户按 `L` 没有反应；主界面按 `L` 本来也不处理，必须等批次全部结束后汇总页自动弹出才有机会触发。
- **修复**：新增 `Ctrl+L` 打开本批引擎日志目录（`jobs\<jobId>`，找不到退到 `jobs\`），在汇总页和主界面都生效；汇总页仍保留单字母 `L`，供英文输入环境使用。键位判断沿用 `IsHistoryShortcut` / `IsCopyShortcut` 的 KeyCode 方案，同时识别 `Ctrl+L`、`Ctrl+Shift+L` 与 Windows 驱动送来的控制字符 `0x0C`，裸 `L` 和 `Ctrl+Z` 不误触。
- **同时修复按键实测发现的崩溃**：`Ctrl+R` 在没有任何历史记录时把 `ListView.SelectedItem` 设为 `-1`，Terminal.Gui 2.6 会抛 `ArgumentException` 并结束进程。现在空列表给 `null`、非空给 `0`，抽出 `HistorySelectionFor` 并把空列表/非空列表两种情况并入原快捷键断言。
- **提示与文档**：F1 帮助新增 `Ctrl+L` 一行，顶部按键条、底部状态提示、汇总页页脚与 `queue/README.md` 的快捷键表同步；`docs/DESIGN-UX.md` 注明单字母 `L` 只在英文输入下可用。
- **自检**：核心仍 **270 项**（扩展现有 `Ctrl+R` 快捷键断言，覆盖 `Ctrl+L` 的三种键形和两个负例，不新增检查项）；`--engines` 293 项、文档契约 142 项不变。

## V3.29.119 — 便携包补齐 GPU 计数脚本、统计口径拆分、采样会话文件隔离（2026-12-11）

- **P1 便携版漏打包 `Measure-Gpu-Counters.ps1`（已修）**：`-Bundle` 的 `$bundleFiles` 只有三引擎 + 公共库 + 两份 profile + VERSION，漏了这个脚本。后果不是"少一个可选功能"：`Compress-Video.ps1` 在 `-GpuUtilObserve` / `-GpuUtilWatchdog` 下会 `dot-source $PSScriptRoot\Measure-Gpu-Counters.ps1`，文件缺失会在编码开始前直接抛错；队列采样则退化成 `script-missing`。已加入随包清单，`Test-Publish-Bundle.ps1` 同步校验 8 个文件、SHA-256，并新增一条**用解压出来的引擎开 `-GpuUtilObserve` 真跑一版**（退出码 0 + 有产物），不再只验普通编码。
- **P2 温度/显存/功耗被"活跃行"过滤（已修）**：原来先选 `EngineTotal>0` 的 `$activeRows`，再把同一个 `$statRows` 用于引擎、显存、温度、热点、边缘、功耗。结果是：本批只要出现过一次 GPU 活跃样本，编码结束后温度继续爬、显存维持高位的那几拍就全部被排除，汇总峰值低于 CSV。现在 `Get-GpuRunStatistics` 拆成两个口径——引擎仍只覆盖活跃行（避免空行稀释利用率），设备读数覆盖完整 `rows` 里所有有效读数（显存只取正值行，全 0 时回退全部行）；summary 用 `engineStatisticsOverRows` / `deviceStatisticsOverRows` 分别声明，替换旧的单值 `statisticsOverRows`。回归用合成行验证：活跃行 80%/60℃/2 GB，空闲行 0%/78℃/6 GB → 引擎峰值 80、温度峰值 78、显存峰值 6000。
- **P3 同一秒两会话覆盖文件（已修）**：文件名原来只到秒（`gpu-samples-yyyyMMdd-HHmmss.csv`），同一 `--gpu-sample-dir` 同秒启动会互相覆盖。现在 `Get-GpuRunFileNames` 用毫秒时间戳 + 运行标签（队列的 `SessionId`，手工运行生成 8 位随机）命名；队列宿主还会为每次会话建 `session-<id>` 子目录，`CSV` / `summary` / `sampler.stop` / `sampler.log` 全部隔离。真机同时起两个会话（同目录、同一秒）产出 2 个 CSV + 2 个 summary；端到端队列批次仍能正常回填（`PeakVideoPercent=89.45`）。
- **文档**：`queue/README.md` 与 README 补充"暂停队列只停派发，当前编码和采样会持续到批次结束"，避免把暂停期间的空闲采样误读成编码活动；目录布局改为 `gpu-samples\<批次Id>\session-<id>\`。
- **测试**：`Test-Gpu-Counters.ps1` 132 → **144**（统计口径 7 条 + 文件命名 3 条 + 真实采样口径字段 2 条）；`Test-Publish-Bundle.ps1` 20 → **23**（8 个随包文件 + 解压后脚本存在 + 便携 GPU 观察真跑 2 条）；`selftest` 核心 270 / `--engines` 293 不变；文档契约 142 项不变。
- **仍未做**：温控与 GPU 限载同时启用时的 `NtSuspendProcess` / `NtResumeProcess` 组合行为仍需 Windows 真机长跑验证，本轮没有改编码路径。

## V3.29.118 — GPU 采样三处校正：跟随不参与过滤、AMD video 单独回填、成绩单不跨批（2026-12-11）

- **P1 真机复现**：AMF 1080p 实时编码（ffmpeg 进程的 `engtype_video codec 0` ≈19.7%）时同时跑两个采样器——`-FollowProcessId <空闲 shell>`（队列原来的用法）summary 里 `engines` 为空、`activeSampleCount=0`；不跟随的整卡采样在同一时刻 `video` 峰值 **19.74%**。本机 `Get-Counter` 能枚举 659 个引擎实例，所以 V3.29.117 记的"本机 GPU Engine 计数器不可用"其实是按队列 PID 过滤造成的：连桌面合成器的 3d/copy 都滤掉了，界面上只剩拍数和显存。队列的编码器是 ffmpeg 子进程，队列宿主自己几乎不碰 GPU，两者 PID 天然不同。
- **`-EngineScope followed|all`（采样器新增）**：`-FollowProcessId` 只负责"宿主还活着吗"的停止判定，引擎统计范围独立。队列固定传 `all`（整卡）；单文件直接跟 ffmpeg 的场景仍用默认 `followed` + `-ProcessName`，行为不变。过滤逻辑抽成 `Get-GpuEnginePidFilter`，`all` 返回空集合、不产生任何 PID 过滤。
- **AMD 通用 video 不再冒充编码**：`GpuSampleSummary` 增 `PeakVideoPercent`，`FromReport` 把编码与 video 各自保留；TUI 批次行从 `峰值 61.5%` 改为 `编码 61.5% / 视频 19.7%`，日志同口径。旧快照缺该字段按 null 处理，复用判定与编码参数一位不动。
- **成绩单不跨批**：每次启动新会话先生成 `SessionId`、清空 `Report` 与 `OutputDirectory`；summary 带回 `sessionId`；`Stop` 没有活动进程直接返回 `null`，读 summary 只认本会话 id。`--gpu-sample-dir` 固定目录复用时，上一批或外部写的 JSON 即使更新也会被拒。新增 `HasActiveSession`，`Shutdown` 的兜底不再重复提示"没读到 summary"，也不改已回填的批次。
- **自检**：`selftest` 核心 **266 → 270**、`--engines` **289 → 293**（新增：宿主传 `-EngineScope all` 且跟随 PID 等于自身、启动失败不回填旧成绩单、目录复用拒收外来会话、AMD video 从报告→快照→TUI 全链路）；`Test-Gpu-Counters.ps1` 实际 **125 → 132 项**（过滤范围纯函数 4 条 + 真实采样记录 `engineScope`/`sessionId` 3 条；此前文档写 117 是漏算了 8 条真实采样，本次一并改正）。契约 142 项不变。
- **没做的事**：温控与 GPU 限载同时启用时的挂起/恢复组合行为（`NtSuspendProcess` / `NtResumeProcess`）仍需 Windows 真机长跑验证；本轮只做采样链路修复，没有据此改编码路径。`docs/ARCHITECTURE-V3.30.md` 的核对基线仍是 V3.29.20，本轮只同步了它引用的自检项数，没有把旧基线的内容当成现行缺陷。

## V3.29.117 — 新增模式「视频 · 动漫归档」：高码率 1080p 番剧钉 x265（2026-12-11）

- **为什么是"新模式"而不是"改默认"**：2026-12-11 的四点取样曲线（1080p 2.2–2.4 Mbps 与 720p 0.88 Mbps 各取静/动两段，8 点阶梯全真编码）显示——1080p 高码率源上 x265 同码率高 1.4–2 分、AMF 连 x265 阶梯下限都够不到；720p 低码率源上两者打平（±0.3 分）。所以"番剧一律钉 x265"不成立，改成可选档：要高码率 1080p 归档画质就选它，日常仍走 `video-anime` 的 auto（AMF，快 5–10 倍）。
- **`video-anime-archive`（新增）**：短名 `anime-archive` / `动漫归档`；`encoder: x265`、`videoProfile: movie`（CRF 由 profile 给，不传 AMF QP）、收益门槛 5%。出现在 `queue/modes.json` 与 `Modes.BuiltIn` 两份数据里，顺序排在 `video-anime` 之后，`Modes.Next` 循环随之更新。
- **自检**：`selftest` 核心 **265 → 266 项**（新增"动漫归档钉 x265、沿用 movie profile、不写 AMF QP"，并把循环顺序断言改成 `anime → 动漫归档 → image`），`--engines` 288 → 289。契约 141 项不变（README 速选表、QUICKSTART 对照、queue/README 的 `--mode` 行三处都按新模式补齐，双向一致由 9.13 / 9.20 咬住）。
- **文档**：README §0 速选表新增一行（"七种模式"改"八种"）、QUICKSTART 模式对照新增一行、CODE-MAP 的 Modes 行补齐模式列举；`modes.json` 的 `_notes` 写明这个模式的依据与"只在显式选择时生效"。
- 已知边界：钉 x265 后 10-bit 源反而更安全（x265 本来就吃 10-bit，不存在 AMF 的 `SKIPPED_AMF_10BIT`）；代价是同一批的耗时约为 AMF 的 5–10 倍，长片请按夜间任务安排。
- **真机验收（2026-12-11）**：`无神明世界` 第 02 集 1080p（428.5 MB / 1414.84 s / 2540 kbps）整集跑 `anime-archive`：35m19s（preflight 估 47m09s，实际 0.67x 实时），产物 265.2 MB / 1572 kbps，省 163.3 MB（38%），`FULL_DECODE` 校验通过，`压缩率 38%` 与"省四成体积"的预期吻合。同机 TUI 真终端目验：F6 列表 8 项（第 5 项即 `视频 · 动漫归档`）、预检卡显示 `模式 视频 · 动漫归档 · CPU 1`、批次行尾渲染出 `GPU 437 拍 / 显存 5.2 GB`（本机 GPU Engine 计数器不可用、无温度探针，所以只有拍数与显存，符合可空设计）。
- **顺手补的一致性洞**：`fbe-queue --help` 的模式表漏了新 id（文档三处都齐、帮助里没有），TUI 的 F1 帮助与 queue/README 的 F6 行也还写着旧的 5 个模式名——三处一起补齐，并新增契约 9.26（帮助的模式清单必须列全 `modes.json` 的 id）把这类漏项钉住，契约从 141 项变 142 项。

## V3.29.116 — 采样成绩回填批次：批次行尾直接显示峰值占用/显存/温度（2026-12-11）

- **要解决的问题**：V3.29.115 只把采样器挂上去，CSV 是写出来了，但结果"在磁盘上，界面里看不见"；面板上算的那个峰值得事后去翻 CSV。而采样器只在**正常收尾**时写 `gpu-summary-*.json`，宿主此前是直接 `Kill`——summary 永远拿不到。
- **`-StopFilePath <文件>`（采样器新增）**：每拍开头先看这个哨兵在不在，在就跳出循环、照常写 summary，`follow.stopReason` 记 `stop-file`。这是"优雅停止"的唯一通道，也是宿主拿得到成绩单的前提。
- **`GpuSamplerHost.Stop` 改优雅停止**：先写 `sampler.stop`，最多等 12 秒让它自己走完当前这一拍；超时才 Kill 兜底（此时只剩 CSV、没有成绩单）。收尾后读最新的 `gpu-summary-*.json` 得到 `GpuSamplerReport`（拍数、编码引擎峰值、显存峰值、最高温度、停止原因、CSV 路径）。启动前顺手删掉上一轮残留的哨兵，免得新采样器一起来就收工。
- **回填到批次**：`Batch` 新增可空 `GpuSample`（`GpuSampleSummary`），随快照一起持久化；`QueueService.StopGpuSampler` 在批次收工时写回并发一句 `GPU 采样：12 拍 · GPU 峰值 87% · 显存 6.1 GB · 73℃`。回填失败、保存失败都不动批次——这是旁路。
- **TUI**：`QueueTui.GpuSampleSuffix` 把摘要拼在批次行第二行末尾（`GPU 12 拍 / 峰值 61.5% / 显存 6.0 GB / 73.5℃`）。仍只占两行；没成绩单就空着。读数缺哪个写哪个——AMD 老驱动只报 `video`、多数机器没有温度探针，缺的数不显示成 0。
- **自检**：`selftest` 核心 **263 → 265 项**（新增「优雅停止后读回 summary」「批次行摘要按序拼、缺读数不占位」；桩脚本改成跟真脚本一样看哨兵再写 summary，验的是真链路），`--engines` 286 → 288。`Test-Gpu-Counters.ps1` 114 → **117 项**（真起子进程、写哨兵、20 秒内自退、summary 记 `stop-file`）。契约 141 项不变。
- **实测**（台式机）：真采样器起一个 60 秒上限的会话，3 秒后写哨兵 → 约 1 秒内退出，summary 里 `stopReason=stop-file`，CSV 与拍数不丢。
- **踩到的坑**：`JsonElement.TryGetDouble` / `TryGetInt32` 在 `Null` 元素上不是返回 `false`，而是抛 `InvalidOperationException`——没有温度探针时 `thermal.hotspotC.Max` 就是 `null`，整份成绩单直接读不出来（真机上先是"回填永远是 null"，日志里才看到这条）。改成先判 `ValueKind == Number` 再取值；自检桩脚本也把 `Max` 写成 `$null`，把这条坑钉住。
- 已知边界：批次跑得很短（<5 秒，首拍还没落地）时成绩单里 `sampleCount` 可能是 0，批次行不显示这一段；`sampler.stop` 是文件哨兵，同一目录重复使用时靠启动前清理保证不复用旧哨兵。

## V3.29.115 — 队列侧旁路 GPU 采样：跑批的时候顺手记一条时间线（2026-12-11）

- **两块拼上但不重叠**：引擎里的 `-GpuUtilObserve` / `-GpuUtilWatchdog` 是**实时保护**，只看单个文件的编码窗口；独立采样器写的是**整批时间线**（批次之间的空档、整批温升、显存爬坡）。以前要复盘就得另开一个窗口敲命令、还得猜时长或抄 PID。
- **`--gpu-sample` / `--gpu-sample-dir <目录>`（新增，默认关）**：队列起一个 `Measure-Gpu-Counters.ps1`，用上一版的 `-FollowProcessId` 跟随**队列自己的进程**——整批收工或队列退出自动停，`-DurationSeconds 12h` 只是兜底。CSV 默认落 `<-log-dir>\gpu-samples\<批次Id>\`，`--gpu-sample-dir` 可改落点（给了它就等于打开开关）。
- **`GpuSamplerHost`（新增）**：`EnsureStarted` / `Stop` / `State`（disabled / running / stopped / script-missing / unsupported-platform / start-failed）。所有失败都收敛成状态值，`QueueService` 只把它翻成一句消息，绝不抛进派发路径——采样是旁路，起不来编码照跑。
- **接线三处**：首次派发前起、批次没有活动段时停（下一批重新起）、`Shutdown` 里兜底停。运行时开关：不写快照、不进清单、不参与 `encoderParamHash`。
- **自检**：`selftest` 核心 **255 → 263 项**（新增「GPU 采样」8 条：解析两条、缺参数拒绝、关着不起进程、脚本缺失判 `script-missing`、按当前进程起并建目录、停得掉、停掉还能再起；宿主用例用桩脚本，不依赖真显卡），`--engines` 同步 278 → 286。契约 141 项不变。
- **实测**（台式机）：24.8 MB / 25 秒的 720p 片源，11.6 秒跑完，`gpu-samples-*.csv` 有表头与样本；4 秒的小批次只有 0 字节 CSV——首拍要 ~5 秒（首次查询性能计数器本身慢），这一点已写进文档，不算缺陷。
- 已知边界：采样器被停时 `sampler.log` 可能为空（CSV 是逐行落盘的，数据不丢）；`--gpu-sample` 不能通过命名管道交给已在跑的实例（那是另一个进程），命令行会明说。
## V3.29.114 — GPU 采样器跟随编码进程：编码一停，采样自己收工（2026-12-11）

- **要解决的问题**：采样器此前只有 `-DurationSeconds`，跑长片得猜时长——猜短了缺尾段，猜长了守在空转的 GPU 上白等十几分钟；接在队列后面时更是没法知道这一批什么时候真的结束。
- **新增三个参数**：`-FollowProcessId <pid>`（钉一个进程）、`-FollowProcessName`（配合 `-ProcessName` 按名字跟）、`-FollowGraceSeconds`（默认 3，0–3600）。两种跟随方式互斥，`-FollowProcessName` 不给 `-ProcessName` 会在启动即报错。`-DurationSeconds` 仍保留，作为"最长守候"上限。
- **停止判定抽成纯函数 `Get-FollowVerdict`**：输入 Armed / Followed / Seen / ExitedSeconds / GraceSeconds / LoopSeconds / DurationSeconds，输出 `{Stop, Reason}`，七个分支——`not-armed`、`running`、`duration-limit`、`waiting`（还没看见这个 PID）、`never-seen`、`exited-grace`（退出后还在宽限里）、`process-exited`。所以"为什么停"是能断言的，不是埋在循环里的一句 `break`。
- **summary 增 `follow` 块**（armed / processId / processName / graceSeconds / stopReason），控制台补一行"跟随：PID x，停止原因 y（宽限 z s）"。循环结束后残留的 `running`/`waiting` 归一成 `duration-limit`/`never-seen`，不把内部状态漏进报表。
- **测试**：`Test-Gpu-Counters.ps1` 111 → **114 项**：纯判定七分支各断言一次（含"正好等于宽限值不停"），再起一个 `cmd /c ping` 真跟随——上限给 60 秒、宽限 1 秒，断言 `follow.armed=true`、`stopReason=process-exited`、总耗时 <30 秒（真的提前停了，不是撞满上限）。
- **踩到的坑**：在测试脚本里用 `& $sampler` 同进程调用会串味——测试先把采样器的函数点源进当前会话，采样器再跑就继承了测试的桩，报 `The property 'Count' cannot be found`；同一条命令在脚本外手工跑三次都正常。真跟随这条例改成 `pwsh -File` 起子进程，问题消失。
- **实测**（台式机）：跟一个 5 秒 `cmd /c ping` → 7.5 秒停、`reason=process-exited`；跟一个瞬时 `ffmpeg` → 撞满上限、`reason` 归一为 `never-seen`。
- `selftest` 核心 255 / `--engines` 278、契约 141 项不变。
## V3.29.113 — 质量-码率曲线：AMF 的 QP 26 到底相当于 x265 的 CRF 几（2026-12-11）

- **问题本身不可比**：AMF 是 CQP（恒定 QP），x265 是 CRF（恒定质量因子）。同一组 22/24 在两种速率控制下不是同一件事，所以"AMF 用 24 就等于 CRF 22"这种换算没有依据。唯一能比的是——同一条源上，两条曲线在某个 VMAF 处各自的体积。
- **`Compare-Quality-Curve.ps1`（新增）**：按阶梯逐点调 `Compress-Video.ps1` 真编码（`-MinGainPercent 0`、`-NoDecodeVerify`，只要真实体积），再点源 `Measure-Quality.ps1` 算 VMAF/SSIM/PSNR，输出 `curve.csv`（10 列）+ 控制台曲线 + 等质量投影（每个 AMF 点找 VMAF 最近的 x265 点，报体积差）。`AMF` 不可用时整组留 `SKIPPED_NO_AMF` 行说明原因，不静默少点；`-MaxSeconds` 先 `-c copy` 截样本再测（引擎是批量引擎，没有单文件时长参数）；`-DryRun` 只打印 8 点计划、不建目录。
- **踩到的真坑（已写进代码注释与测试）**：`-Encoder auto` 在 8-bit SDR 上会选 AMF，而 AMF 根本不看 `-CRF`——第一次跑出来的"曲线"是 CRF 20 与 28 体积完全相同、VMAF 都是 100 的平线。x265 点必须显式钉 `-Encoder x265`。第二个坑：`pwsh -File ... -CrfValues 20,28` 会把 `20,28` 折成整数 **2028**，所以阶梯参数按字符串收、自己按逗号/空格拆并在计划阶段校验 0~51。
- **测试**：`Test-Quality-Measure.ps1` 17 → **24 项**（曲线脚本存在与 BOM、DryRun 8 点且不建目录、逗号阶梯解析成两个点而非 2022、越界 52 在计划阶段就拒、源不存在 exit 2、单点真跑产出 `OK` 行且 VMAF 有值、`curve.csv` 10 列）。
- **实测**（320×240 合成片截 3 秒）：x265 CRF 20 → 0.16 MB / VMAF 99.58；CRF 28 → 0.09 MB / VMAF 98.51；AMF QP 24 → 0.16 MB / VMAF 100.00。等质量投影给出"AMF QP 24 ≈ x265 CRF 20，体积基本持平"——合成片只有纹理与色块，这组数字只用来验证流程，真实素材的曲线要在真片上重跑。
- `selftest` 核心 255 / `--engines` 278、契约 141 项不变。
## V3.29.112 — HDR 只读标注：CSV / 清单 / 事件里能看到"这是什么 HDR、峰值多亮"（2026-12-11）

- **补的是可观测性**：引擎一直能从 SEI 里读 mastering-display 与 MaxCLL（HDR10 直通就靠它重写 SEI），但这些值只在直通分支里用到，看过就丢——报表上只有一个 `BitDepth=10`，看不出是 HDR 还是 10-bit SDR，更看不出峰值亮度。
- **只读、三处落点**：HDR 源一律取一次 SEI（直通的、被跳过的都取，SDR 不探），把 `HdrKind`（`hdr10`/`hlg`/`dolby-vision`/`hdr-side-data-only`/`sdr`）、`HdrMasterDisplay`、`HdrMaxCll` 写进 CSV 末尾三列；清单记同名驼峰三字段；事件流发一条 `hdr-detected`（带 transfer/primaries/masterDisplay/maxCll/hasMastering/hasContentLight）。
- **红线**：三个值不进 `encoderParamHash`，旧清单缺字段按空处理，产物复用判定与画质路径一位不变——标注只给报表和排查用。DV 配置藏在 SEI 里时（transfer 是 PQ 但带 dovi configuration），`HdrKind` 按 `dolby-vision` 记。
- **测试**：`Test-Hdr-And-Hardware.ps1` 31 → **35 项**：真实 x265 HDR10 样片端到端跑完，断言 CSV 的 `HdrKind=hdr10` 且结局仍 `SUCCESS`、`HdrMaxCll=1000,400` 与完整 mastering-display 落进 CSV、清单 `hdrKind/hdrMaxCll` 一致、事件流有 `hdr-detected`。
- **实测**（台式机，320×180 3 秒 HDR10 + SDR 各一条）：CSV 两行分别是 `hdr10 / G(13250,34500)…L(10000000,50) / 1000,400` 与 `sdr / 空 / 空`；清单 `hdrKind=hdr10`；`encoderParamHash` 与上一版同一组参数一致，续跑仍复用。
- `selftest` 核心 255 / `--engines` 278、契约 141 项不变。
## V3.29.111 — 质量分旁路：CRF 差一档到底差多少，现在有数（2026-12-11）

- **补的是判断依据的缺口**：仓库里能量速度、量体积、量 GPU 利用率与温度，唯独"画质到底降了多少"一直靠肉眼。路线图第 9 条收尾后，剩下的待办里这一条最影响后续所有档位取舍（尤其 AMF 的 CQP 与 x265 的 CRF 之间根本不可比）。
- **`Measure-Quality.ps1`（新增，旁路、只读两侧文件）**：一次解码比对出 VMAF（均值/最低/调和）、SSIM、PSNR，连同体积、码率、压缩率、受益百分比写成一行 22 列 CSV。
  - 比对口径写死在代码里：两端 `setpts` 归零、按最短流截断；产物与源分辨率/位深不同时先 `scale` 回到源尺寸再比，并把"已缩放"记进 `Note` 列——4K 产物和 1080p 源混比不会直接报错，也不会悄悄按产物尺寸比。
  - 构建里没有 `libvmaf` 时自动降级成只算 SSIM/PSNR（`Note` 写明原因），不会因为缺一个滤镜整条命令失败；`-NoVmaf` 可显式跳过。
  - 退出码分层：缺参数/文件不存在 = 2（批处理里能区分"敲错路径"），比对本身失败 = 3。
  - `-MaxSeconds` 只比前 N 秒（快速回答"大概差多少"），`-LibraryOnly` 只定义函数供其它脚本点源。
- **实测（4 秒 320×240 合成片，源 CRF 12）**：CRF 18 → VMAF 99.47 / SSIM 0.9975 / 受益 32.1%；CRF 40 → VMAF 82.73 / SSIM 0.9347 / 受益 82.1%。"省 50 个百分点体积换 17 分 VMAF"这种账，以前只能估。
- **踩坑写进代码**：ffmpeg 滤镜参数用 `:` 分隔，Windows 绝对路径的盘符会被当成参数分隔符（`No option name near ...`）；`log_path` 必须写成"正斜杠 + 盘符冒号转义 + 整体单引号"才不断句。相对路径不受影响，但绝对路径是常态，所以统一走一个 `ConvertTo-FilterPath`。
- **测试**：`Test-Quality-Measure.ps1`（新增，17 项）——退出码分层、VMAF 随 CRF 单调下降且低档至少低 3 分、SSIM/PSNR/min/调和值都在、CSV 22 列且追加不覆盖、受益百分比与体积自洽、`-NoVmaf` 只留 SSIM、`-MaxSeconds` 真截断、160×120 产物缩放后仍出分并写 Note、控制台摘要、`-LibraryOnly` 不测量。`selftest` 核心 255 / `--engines` 278；契约 140 → **141 项**（新增「磁盘上的 Test-*.ps1 必须登记进 countedTests」这条自检，自身计入断言数）。
# Changelog

## V3.29.110 — 文档收尾：那条"C: 上建目录被拒"的坑与节流占空比口径（2026-12-11）

- **TROUBLESHOOTING 新增第 10 节**：新 `dotnet build` 出来的 exe 跑任何命令都报 `没有访问权限 … is denied`（exit 2），同一个 shell 里 `New-Item` 建同一个路径正常。排查过 ACL、磁盘余量、完整性级别、UAC 虚拟化、Defender 受控文件夹访问，都不成立；决定性对照是——
  同一 shell 的 `pwsh` 能写、`ffmpeg` 能写、**旧发布版 exe 能写、当天新构建的 exe 不能写**，两者大小与源码完全一致，差别只有文件哈希。结论落到杀软按"哈希 + 信誉"做的应用程序控制（本机装的是卡巴斯基）上，新编译的未签名 exe 落进受限组，写系统盘被拦；D 盘不受影响。
  处置写成三条：实验目录一律放 D 盘、需要写 C 就把该 exe 加进受信任列表、判断"策略还是代码"只看那四行对照表。
- **PROJECT-PLAN 第 9 条补真机口径**：节流的占空比语义用 4K 270 秒样片验过——`gpu-util-high` 99.7% → 挂起 10 秒 → `gpu-util-duty-resume`「让 ffmpeg 跑 40 秒」（`DutyOn` 默认值这条路径首次独立跑通），整片 2.66x 编完、FULL_DECODE 通过。
- **代码零改动**：这一版只有文档与实验记录，`selftest` 核心 255 / `--engines` 278、契约 140 项都不变。

## V3.29.109 — 温度保护也补上命令行一次性开关（2026-12-11）

- **补的是缺口**：温度保护（F10 第 9 项）以前只有界面上能设，计划任务/脚本想开一趟长批次，得先有人在 TUI 里点一次。GPU 利用率那组在 V3.29.107 已经有了，这版把同一套口径补到温控。
- **四个开关**：`--thermal-max-c <1~120>`、`--thermal-resume-c <1~120>`、`--thermal-watchdog`、`--thermal-require-sensor`。全部一次性：只进这次入队建的批次、不写默认设置；批次已经建好时命令会明确回"未生效"，不静默丢弃。
- **两处组合在入队前就拦**（否则引擎要到派发才 throw，那时整批已经建好了）：
  - `--thermal-watchdog` / `--thermal-require-sensor` 没有阈值。引擎在阈值 ≤ 0 时整套温控直接跳过，这两个开关会变成静默空转——这是"看起来有保护"最危险的一种。
  - 回差挂反：恢复温度必须低于暂停阈值，留 5~10 ℃。
- **管道一并透传**：`QueueAddRequest` 多一个 `Thermal` 字段，`add` / `-y` / 交互式 TUI 交接 / `QueueTui.HandleAddRequest` 四条路径都带，运行中的实例收到后同样先校验再入队。
- **测试**：`selftest` 核心 250 → **255 项**（解析、越界在命令行就拒、默认设置一位不动、三处组合拦截、管道 JSON 往返不丢字段）；`--engines` 含核心，所以同步 273 → 278。反向验证：把"施加阈值"删掉后新断言立刻判红。
- **文档**：`fbe-queue help` 补四个开关、`docs/CLI-AND-TUI-USAGE.md` 新增 §3.11c、`queue/README.md` 新增"温度保护的一次性开关"表格；`--engines`（含核心）273 → **278 项**，契约 140 项不变。

## V3.29.108 — 采样读数重试：一次 PDH 抖动不该废掉整文件的判定（2026-12-10）

- **由头**：真机验节流链路时，队列侧两个作业里有一个直接放弃利用率判定——`gpu-util-unavailable`：`其中一个性能计数器样本中的数据无效`。这不是环境故障，是 `Get-Counter '\GPU Engine(*)\Utilization Percentage'` 的固有抖动：这台机器常年 460~700 个实例，实例表随进程起落不断变动，PDH 偶尔就返回无效样本。
- **代价**：那一拍直接作废，而节流需要"连续两拍"才算越线——一个 40 秒的文件总共才两三拍，废掉一拍基本等于这个文件不设防。
- **改法**：`Get-GpuVideoEncodePercent` 内部对 `Get-Counter` 重试 3 次、每次间隔 200ms，全失败才把最后一次异常抛给调用方（调用方仍是只记一次 WARN、不中断编码）。参数与 summary 字段都不变。
- **实测**（同一段 4K 编码期间）：裸 `Get-Counter` 连打 20 次失败 1 次（5%）；带重试的函数连打 20 次 0 失败。
- **测试**：`Test-Gpu-Util-Guard.ps1` 33 → **35 项**（瞬时无效样本在第 3 次成功即返回且只调用 3 次；连续三次失败才抛、抛的是原始异常）。这两条用同名函数盖住 cmdlet 注入，放在脚本最后——引擎在同一进程里跑，盖住会影响它。
- **影响**：`selftest` 250 / `--engines` 273、契约 140 项不变；全量三段流水线复跑。

## V3.29.107 — GPU 利用率限载终于能一条命令开（2026-12-10）

- **由头**：温控和利用率限载都进了 F10，但"设一次长期用"和"这次就想只观测"是两种需求。计划任务、CI、成批脚本没法为了开一个开关去点界面；而直接手写引擎参数又会绕过队列的设置快照（结果字段、日志、进度全对不上）。这是 V3.29.100/103/104 之后唯一缺的入口。
- **九个开关**：`--gpu-util-observe`、`--gpu-util-watchdog`、`--gpu-util-max-percent`、`--gpu-util-poll-seconds`、`--gpu-util-downshift`、`--gpu-util-downshift-after-files`、`--gpu-util-downshift-qp-step`、`--gpu-util-downshift-crf-step`、`--gpu-util-downshift-max-steps`。取值域与引擎的 `ValidateRange` 逐一对应（50~100 / 15~600 / 1~20 / 1~8 / 1~8 / 1~4），越界在解析阶段就拒，不让它变成"派发时引擎 throw、整批失败"。
- **全部一次性**：走 `OneShotOverrides`，只进这次入队建的批次，`Defaults` 一位都不改——和 `--overwrite` / `--replace-untracked` 同一条理由：粘在默认设置里没人会清零。批次已经建好时仍然入队，但会明说"GPU 利用率开关未生效"，而不是静默丢弃。
- **只给降档自动补观测**：没有占用数据就永远数不出"连续越线"，引擎那边只开降档会启动即拒；队列替用户补上 `GpuUtilObserve`，与 `EngineRunner` 的无人值守口径一致。
- **三条入口一致**：`add` 本机入队、`-y` 无人值守、`<路径>` 起交互式 TUI（含"已有实例在跑"走管道那一支）都带同一份 `GpuUtilOverride`；管道请求体 `QueueAddRequest` 加了一个可空字段，旧 CLI 连新 TUI 不受影响。
- **实测**（台式机）：`selftest` 245 → **250**（+5：解析出九项、阈值 40/档数 9 在命令行被拒、只进批次不污染默认、只给降档自动补观测、管道 JSON 往返），`selftest --engines` 268 → **273**；契约 140/140。
- **仍未做**：引擎侧一次性的温控开关（`--thermal-*`）没跟着补，F10 之外仍只能改状态文件。

## V3.29.106 — 真机收尾：降档偏移改成持久状态（2026-12-10）

- **由头**：V3.29.103/104 的降档只有纯函数和注入式断言，没有一次"真的把 GPU 压到越线、真的看到后续文件参数抬高"的实机证据。补真机实验时先撞了一堵墙：1080p 20 秒、4K 60 秒的样片跑多少批都是 `gpuUtilHighCount=0`，但外部直接起 `hevc_amf` 4K 编码时采样序列是 `49.9 / 89.9 / 100.1 / 72.8 / 0 / 0`——计数器能到 100%，不是读不到。
- **第一处结论（口径）**：`Get-GpuUtilVerdict` 要**连续两拍** ≥ 阈值（`RequiredStreak` 默认 2），而采样流 `$gpuWatch.Stream` 在每个文件边界重置。4K 120 秒素材单文件编码约 50 秒、15 秒采样刚好凑两拍才越线；几秒钟就编完的短片段永远只有 0–1 拍，从原理上不可能触发。降档本来就只对长视频有统计意义，已写进 README 的「实机口径」。
- **第二处结论（真 bug ①）**：`$AmfQpI`/`$AmfQpP`/`$CRF` 在 `Invoke-One` 里是局部变量，每调用一次都从脚本级基线重读。原来的写法是"在现值上再加一档"，等于每次都从基线加一档，第 2 档起原地踏步——实测 file3 仍是 QP 28/30、CRF 24。
- **第三处结论（真 bug ②）**：偏移写在 `if ($downshiftState.Downshifted)` 里面，只有触发降档的那一个文件生效，下一个文件直接退回基线——实测 file3 干脆回到 QP 24/26，比 file2 还高。这版把它挪成"累计档数 > 0 就施加"，降档成为持久状态。
- **改法**：`$downshiftQpOffset = $script:GpuDownshiftSteps * $GpuUtilDownshiftQpStep`、CRF 同理，`if ($script:GpuDownshiftSteps -gt 0)` 下每个文件都从基线施加；`Downshifted` 分支只留计数与 `gpu-util-downshift` 日志。参数、事件名、summary 字段都不变。
- **真机验证**（台式机，4K 3840×2160 120s ×3、`-AmfQuality balanced`、`-GpuUtilObserve -GpuUtilMaxPercent 50 -GpuUtilPollSeconds 15 -GpuUtilDownshift -GpuUtilDownshiftAfterFiles 1`）：`gpu-util-high` 两次（100.4% / 91.1%），`gpu-util-downshift` 两次，三个文件依次是 QP 24/26 → 28/30 → 32/34、CRF 22 → 24 → 26，体积 519.1 → 374.5 → 172.6 MB，`gpuUtilDownshiftSteps=2`（顶到 MaxSteps 不再降）。批次 177 秒、退出码 0。
- **影响**：`Test-Gpu-Util-Guard.ps1` 29 → **33 项**（QP/CRF 偏移乘累计档数 2 项、QP i/p 与 CRF 三处都施加 1 项、偏移在 `Downshifted` 分支之外 1 项），33/33 全绿；反向验证把乘数删掉能立刻判红。`selftest` 245 / `--engines` 268 与契约 140 项不变。

## V3.29.105 — 让那次"旁车=False"下次能被查清（2026-12-10）

- **由头**：V3.29.104 的全量 Tests 里 `Test-Audio-Encode.ps1` 的 Run N 失败过一次，`首发旁车=False`。单跑整脚本两次、再单跑该场景 12 次全部通过，说明是个偶发；但**当时的断言根本没记下首跑为什么失败**——那行写的是 `$null = Invoke-Engine ...`，退出码与输出全丢。
- **改法**：接住首跑返回值，新增一条断言「首跑落地产物与旁车清单（退出码 0）」，`Expected` 写 `exit=0 旁车=True`，`Actual` 里带上退出码、产物是否存在、以及 stdout/stderr 的第一行非空内容。第二条断言也补上 `r1.ExitCode -eq 0`，避免首跑失败时只在"旁车=False"上打转。
- **反向验证**：故意指向不存在的输入目录跑一次引擎，拿到 `exit=1` 且首行是具体报错位置——说明这条断言在真失败时给得出原因，而不是又一个布尔。
- **影响**：只动测试，无产品行为变化；`Test-Audio-Encode` 25 → **26 项**（实测 26/26）。`selftest` 245 / `--engines` 268 与契约 140 项不变。
## V3.29.104 — 队列侧透传「越线后对后续文件降档」（2026-12-10）

- **动机**：V3.29.103 的降档只在引擎命令行上，队列这条主路径（无人值守批次、F10 设一次记住）用不到。长批次恰恰是它最该生效的地方。
- **设置**：`BatchSettings` 增 `GpuUtilDownshift`（默认关）与四个档位字段 `GpuUtilDownshiftAfterFiles` / `QpStep` / `CrfStep` / `MaxSteps`。数值一律 **0 = 不传**，走引擎默认（2 个文件 / QP+4 / CRF+2 / 最多 2 档）——队列不抄引擎默认值，两边一旦各改一次就会悄悄分叉（阈值与采样间隔也是这个口径）。
- **派发**：`EngineRunner` 视频分支按需加 `-GpuUtilDownshift` 与档位参数；观测与节流都没开时**自动补 `-GpuUtilObserve`**。理由是引擎那边"只开降档"会启动即 throw：无人值守批次不该因为一个前置条件整票失败，而用户要的是降档，观测只是手段。
- **界面**：F10 第 11 项「后续文件降档」（关 / 开：连续 2 个文件越线后 QP+4 / CRF+2，最多 2 档），日志保存路径顺延到第 12 项、设置页 13 项。开降档时若利用率是关的，界面顺手把「只观测」置上并在提示里说明，不让人以为设了没生效。
- **顺带修的项号漂移**：日志保存路径的"第 N 项"在 `queue/README.md`（两处）与 `TROUBLESHOOTING.md`（两处）还停在 V3.29.11 时的第 9 项，这次一并改成第 12 项。
- **实测**（台式机，dotnet 10.0.405）：`selftest` 242 → **245**（+3：默认不派发降档、开着时数值留空走引擎默认、只开降档自动补观测），`selftest --engines` 265 → **268**，均 0 FAIL / 0 SKIP；构建 0 警告 0 错误；契约 140 项不变。
## V3.29.103 — 越线后对后续文件自动降档（第 9 条收尾）（2026-12-10）

- **缺口**：节流（V3.29.99）只把**当前**这一次的负载压下去。卡还是热的、风扇还没转够，同一批里的下一个文件一开编又顶到 100%，于是整批就在"顶上去 → 挂 20 秒 → 再顶上去"之间来回。对长视频批次来说这是常态，不是偶发。
- **改法**：`-GpuUtilDownshift`（默认关）。连续 `-GpuUtilDownshiftAfterFiles`（默认 2）个文件都有越线记录时，后续文件的参数抬一档：AMF QP `+ -GpuUtilDownshiftQpStep`（默认 4）、x265 CRF `+ -GpuUtilDownshiftCrfStep`（默认 2），最多 `-GpuUtilDownshiftMaxSteps`（默认 2）档；中间只要有一个文件没越线就清零重新数，但**已降的档不回收**——同批产物质量忽高忽低比整体差一档更难接受。
- **落在哪**：每个文件开头、`$currentEncoderParamHash` 之前。"上一个文件越线了几次"用计数器差值算（`$script:GpuUtilHighCount` 减文件开始时的快照），所以不需要动主循环的形状。规则抽成纯函数 `Get-GpuDownshiftUpdate`，理由和 `Get-GpuUtilVerdict` 一样：真显卡上凑不出"连续两个文件都越线"的剧本。
- **清单语义**：降档值就是本文件的**请求参数**（清单、CSV、ffmpeg 参数三处一致）。所以在凉机器上重跑时指纹对不上，会按全画质重压——这是想要的：降档是当时负载的妥协，不该固化成永久画质损失。
- **不许假开**：只给 `-GpuUtilDownshift` 而没开 `-GpuUtilObserve`/`-GpuUtilWatchdog` 时一个计数器都不会读，连续越线数永远是 0，开关会静默失效——启动即 throw。
- **实测**（台式机）：`Test-Gpu-Util-Guard.ps1` 19 → **29 项**（新增降档纯函数 6 项、默认不降档 1 项、"只开降档被拒" 1 项、"降档接在逐文件流程且早于参数哈希"的接线断言 1 项），29/29 通过；`selftest` 242 / `--engines` 265 不变，契约 140 项不变。
## V3.29.102 — 依赖维护：把带高危告警的 System.Text.Json 抬到修补版（2026-12-10）

- **现象**：每次 `dotnet build` 都刷两条 `NU1903: 包 "System.Text.Json" 11.0.0 具有已知的高严重性漏洞`。它不是本仓直接引用，而是 `Terminal.Gui` 2.6.0 传递带进来的，所以升 Terminal.Gui 之前它一直在。
- **改法**：在 `Fbe.Tui.csproj` 直接引用 `System.Text.Json` 11.0.1（同一条线的修补版）。比起压版本或 fork 依赖，显式抬一次最干净：传递依赖被显式引用覆盖，`objs` 里的版本随之变化，构建回到 **0 警告 / 0 错误**。
- **影响**：纯依赖维护，没有代码与行为变化。`selftest` 242、`selftest --engines` 265 与上一版一致。
- **实测**（台式机，dotnet 10.0.405）：`dotnet build queue/src/Fbe.Tui` 0 警告 0 错误（此前每次两条 NU1903）。
## V3.29.101 — 节流时界面不再静默：多一格「利用率等待」（2026-12-10）

- **缺口**：V3.29.99/100 让利用率节流真能跑，但引擎挂起 ffmpeg 时不写任何进度记录。队列界面于是静默几十秒（`dutyOff` 默认 20 秒起、越线密集时更久），而 FR-9 的"60 秒无进度判定卡住"随时可能把它当成挂死——保护自己成了故障。
- **改动**：引擎在节流挂起时写 `gpu-util-wait`、恢复时写 `gpu-util-resume`；占用百分比走**独立的 `util` 字段**，`percent` 留空。这条很关键：`percent` 是"本文件编码到几成"，拿 94% 的 GPU 占用去填它，进度条会从 20% 跳到 94% 再掉回来。
- `Write-QueueProgress` 的 `Percent` 由 `[double]` 改成可空：值为空就写 `percent: null`，队列侧 `percent.HasValue` 为假、不动段进度。温控与文件边界那些调用照旧传数字，行为不变。
- **队列**：`EngineRunner` 认这两个 stage——`gpu-util-wait` 置 `WaitingFor = "利用率等待 94.5%"` 并刷新 `LastProgressUtc`（无进度计时归零），`gpu-util-resume` 清空。文案与"降温等待"分开：一个是散热，一个是显卡被占满，混成一句就分不清该怪谁。
- **回归**：`selftest` 241 → **242**、`--engines` 264 → **265**，新增一条：注入 `gpu-util-wait`（`util=94.5`、不带 `percent`）后状态行出现「利用率等待 94.5%」且段进度仍是 62%（不被打回 0），`gpu-util-resume` 后等待态清空。
- **实测**（台式机，pwsh 7.6.4 / dotnet 10.0.405）：`selftest` 242 项（241 PASS / 1 SKIP，SKIP 为需引擎段）、`--engines` 265 项（264 PASS / 1 SKIP）、文档一致性 140/140。
- **仍未做**：越线后对**后续文件**自动降档。
## V3.29.100 — 利用率限载接进队列：F10 多一格，夜里 F5 也能节流（2026-12-10）

- **缺口**：V3.29.99 给引擎做了利用率看门狗，但队列一个参数都不传。于是最常见的用法（TUI 里加文件、F5 跑一整夜）仍然只有温度保护——温度是滞后指标，短任务猝发时它压根反应不过来。
- **改动**：`BatchSettings` 增 `GpuUtilObserve` / `GpuUtilWatchdog` / `GpuUtilMaxPercent` / `GpuUtilPollSeconds`，默认全关；`EngineRunner` 视频分支按需派发 `-GpuUtilObserve` / `-GpuUtilWatchdog` / `-GpuUtilMaxPercent` / `-GpuUtilPollSeconds`。阈值与间隔留 0 就不传，交给引擎默认（90% / 30 秒）——队列再抄一份默认值，两边一改就悄悄分叉。
- **两个开关独立派发**：只观测不节流是正当用法（先量清楚这台机器），所以不能写成"开了 watchdog 才传 observe"。自检专门钉了这条。
- **TUI**：F10 设置页从 11 项扩到 12 项，新增第 10 项「GPU 利用率」：关闭（默认）/ 只观测（≥90%，每 30 秒采样）/ 越线节流（≥90%，挂起 ffmpeg 停 20 秒再跑 40 秒）；日志保存路径项号 10 → 11，`--log-dir` 指向的文档同步。
- **回归**：`selftest` 238 → **241**，`--engines` 261 → **264**，三条新断言：默认不派发任何利用率参数（命令行逐字不变）、只观测只派发 `-GpuUtilObserve`、节流模式派发开关 + 阈值 80 + 间隔 60 且不传 observe。文档里 queue-selftest 标记与 F10 项数五处同步。
- **实测**（台式机，dotnet 10.0.405 / pwsh 7.6.4）：`selftest` 241/241、`selftest --engines` 264/264。
- **仍未做**：越线后对**后续文件**自动降档（改产物参数，单独一版）。
## V3.29.99 — 温度之外补一条利用率线：GPU 被占满时先让路，而不是等它热起来（2026-12-10）

- **缺口**：V3.29.96 的实时温控只认温度。温度是滞后指标——短任务猝发把 GPU 编码引擎打满时，温度还没爬到阈值，卡已经被挤住；反过来风扇转起来之后温度迟迟不落，挂起又挂得太久。利用率是先行指标，两者互补而不是替代。
- **改动**：`Compress-Video.ps1` 增 `-GpuUtilObserve`（只观测、只记账）、`-GpuUtilWatchdog`（越线后按占空比挂起）、`-GpuUtilMaxPercent`（50..100，默认 90）、`-GpuUtilPollSeconds`（15..600，默认 30）、`-GpuUtilDutyOffSeconds`（5..600，默认 20）、`-GpuUtilDutyOnSeconds`（5..600，默认 40）。两个开关默认都关，命令行与 summary 之外的产物逐字不变。
- **读数口径**：只算**本次 ffmpeg 进程**的 `engtype_videoencode`（AMD 老驱动只有合并的 `video`，一并算上）占用之和；同机浏览器放视频、桌面合成吃的是 3D，算进来就会把"别人的负载"当成自己的过载。计数器集读得到、但进程一个 GPU 引擎实例都没有（纯 CPU 跑 x265 就是这样）= 占用 0，不是"读不到"——两者混为一谈会让每晚的 CPU 编码刷一条假告警。
- **判定**：抽成纯函数 `Get-GpuUtilVerdict`：`≥ 阈值` 且连续两拍才算越线（单拍 95% 只是观察，显卡本来就会有一拍的抖动），回落到 `阈值-10` 才解除，中间地带保持原状。真正的动作是 `NtSuspendProcess` 挂起 ffmpeg（与温控共用挂起机制，编码进度不丢），停 `DutyOff` 秒再恢复、跑 `DutyOn` 秒后重新采样。
- **与温控共存**：事件与计数完全分开（`gpu-util-*` vs `thermal-encode-*`），挂起上限不共用——温度挂太久要判该文件失败（散热真出问题），利用率只是节流，不该把文件搞成 FAILED。节流期间同样重置停摆计时器，否则 `-StallTimeoutSeconds` 会把"故意停住"当成挂死杀掉。`finally` 里也要恢复：异常路径停在冻住的进程上同样要解冻。
- **报告**：summary / batch-summary 增 `gpuUtilObserve` / `gpuUtilWatchdog` / `gpuUtilMaxPercent` / `gpuUtilPollSeconds` / `gpuUtilHighCount` / `gpuUtilPauseCount` / `gpuUtilSampleCount`，启动日志的「保护策略」行补一段利用率状态；事件 `gpu-util-watchdog-armed` / `-high` / `-pause` / `-duty-resume` / `-resume-failed` / `-suspend-failed` / `-unavailable`。
- **回归**：新增 `Test-Gpu-Util-Guard.ps1` 19 项。判定规则 6 项（含边界 90 算越线、80 解除、81 保持）、读数不抛 4 项、端到端 5 项（默认不装看门狗且事件流里没有 armed、观测模式**真编码跨过第一拍**采到数、只观测从不挂起、产物与退出码不受影响）、参数越界 2 项。跨拍那一条必须有：只看 armed 事件的话，把 tick 整段删掉测试照样全绿；实测把间隔改成 1 小时，这一项立刻红（"采到了数（0 次）"）。
- **实测**（台式机，pwsh 7.6.4 / ffmpeg 2026-11-11）：`Test-Gpu-Util-Guard` 19/19（45 秒）；反向验证按上述变异确认能红。
- **仍未做**：队列侧透传（`BatchSettings` + F10 第 12 项 + `EngineRunner`），以及越线后对**后续文件**自动降档（会改产物参数，留作单独一版）。
## V3.29.98 — 队列终于能开温控：F10 一项开关，把 V3.29.96 的保护接到队列派发链上（2026-12-10）

- **缺口**：V3.29.96 给引擎做了编码中实时温控，但队列一个温控参数都不传——`EngineRunner` 只拼 Profile/线程/超时那几样。于是最常见的用法（TUI 里加文件、F5 跑一整夜）永远没有温度保护，只有手工调 `Compress-Video.ps1` 或用 `Run-NightBatch.ps1` 才享受得到。
- **改动**：`BatchSettings` 增 `ThermalMaxC` / `ThermalResumeC` / `ThermalRequireSensor` / `ThermalWatchdog` 四项，默认全关；`EngineRunner` 在视频分支按需派发（阈值 > 0 才传，回差 0 不传、交给引擎按 MaxC-8 算）。默认设置下命令行逐字不变——与 Encoder / AMF QP / CoverPolicy 同一口径。
- **TUI**：F10 设置页从 10 项扩到 11 项，新增「温度保护」：关闭（默认）/ 85℃ 仅在文件之间暂停 / 85℃ 加编码中挂起（挂起超过引擎的 600 秒才终止本文件）。后两档同时打开「读不到温度就停」——无人值守时"看着有温控、其实没开"比没有更危险。
- **命令行**：没有新增 flag。温控是安全设置而非一次性覆盖，按"写默认设置"处理更合理；TUI 里设一次就记进状态文件，之后 `fbe-queue run --yes` 这类无人值守入口也会继承。真要一次性，可以先用 `--state-dir` 指向临时状态。
- **回归**：`selftest` 235 → **238**（`--engines` 258 → 261），新增三条：默认 0 时一个温控参数都不多、开到 85℃ 时阈值 + 硬保护 + 编码中挂起都到位（回差 0 不传）、自定义回差 70 原样透传。文档里五处项数（README / QUICKSTART / CODE-MAP 标记 / queue/README / ARCHITECTURE §6-D）同步。
- **实测**（台式机，pwsh 7.6.4 / dotnet 10.0.405）：`selftest` 238/238、`selftest --engines` 261/261；文档一致性 139/139。
- **仍未做**：GPU **利用率**限载（Video Encode 引擎占用采集 + 自动降档）——温度排队不等于利用率排队，这条仍是 `docs/PROJECT-PLAN.md` §7 第 9 条的剩余部分。
## V3.29.97 — 流水线读自己的子进程读错了码：中文冒号把「PASS」的 P 吃掉（2026-12-10）

- **现象**：本机重跑六阶段，`SelfTest` 阶段报「自检输出里没有 PASS/FAIL 汇总（exit 0）」，可同一份 `selftest.log` 里明明写着「自检结果：PASS 235 / FAIL 0（共 235 项）」，直接跑 `fbe-queue.exe selftest` 也是 exit 0。
- **根因**：`Invoke-Child` 用 `ProcessStartInfo` 抓子进程 stdout 时没设解码口径，默认按当前控制台代码页（中文 Windows 是 936）解；而 `fbe-queue` 写的是 UTF-8。全角冒号的 UTF-8 是 `EF BC 9A`，末尾那个 `9A` 和紧随其后的 `P`（0x50）被凑成一个 GBK 双字节字符，于是「：PASS」变成「锛歅ASS」，汇总正则 `PASS\s+(\d+)\s*/\s*FAIL\s+(\d+)` 再也匹配不到。落盘的日志也跟着成了双重编码的乱码——这也是为什么第一次在受限 shell 里看到它时，误判成了环境没权限。
- **改法**：`Invoke-Child` 显式把 `StandardOutputEncoding` / `StandardErrorEncoding` 钉成 UTF-8（no BOM）。解码口径不再随运行环境的控制台代码页漂移。
- **回归**：`Test-NativeArgQuoting.ps1` 8 → 10 项。① 文本断言 `Invoke-Pipeline.ps1` 的 `Invoke-Child` 必须同时声明两个 UTF-8 解码；② 控制组真起一个输出「自检结果：PASS 7 / FAIL 0」的子进程，按同一套口径读回必须解析出 7/0——证明第一条不是空转。
- **顺带修掉自己写测试时的两处错**：最初把两条断言写成 `Assert-That $x …`（没加括号），文档契约的静态计行只认 `Assert-That (`，于是「TEST-COUNT=10 静态=8」；另外 README 同一行前半句还留着旧的「8 项断言」，而契约取「脚本名之后第一个 N 项」，两个数字打架。都改好后 139/139。
- **实测**：四阶段（Environment / Build / SelfTest / Publish）复跑——`SelfTest` 从 FAIL 变 **OK**（92.7 秒，PASS 235 / FAIL 0 / SKIP 0）；Tests 阶段此前已 56/56、1010 条断言全过（含 `Test-Thermal-Guard` 36 项）；文档一致性 139/139。
## V3.29.96 — 编码中的实时温控：热到越线就冻住 ffmpeg，而不是把它杀掉（2026-12-10）

- **缺口**：上一轮复核结论里唯一明确「未实现」的那条。`-ThermalMaxC` 只在文件之间生效，一个 40 分钟的 4K 文件从第 5 分钟起顶在 90 ℃ 也只能干看着；AMF→x265 的回退又要等非零退出码，救不了这种情况。
- **为什么是挂起不是杀**：已经编码的内容在管道与 `.partial` 里，挂起 → 回落 → 恢复，进度不丢；杀掉等于把已跑的几十分钟扔掉重来。`NtSuspendProcess`/`NtResumeProcess` 一次冻住整个进程，比逐线程 `SuspendThread` 干净（x265 有线程池）。
- **实现**：`Invoke-FfmpegWithProgress` 的编码循环里每 `-ThermalWatchdogPollSeconds`（默认 30 秒）采一次读数；`Add-Type` 声明 ntdll 两个入口，加载结果缓存，加载不到就降级成「只告警、不做实时保护」，绝不假装守住；挂起期间每个 tick 重置停摆计时器——否则 `-StallTimeoutSeconds` 会把温控保护当成进程挂死杀掉，保护反成凶手；挂起超过 `-ThermalWatchdogMaxPauseSeconds`（默认 600 秒）才 `Kill` 并**抛异常**，故意不走非零退出码，避免触发 AMF→x265 自动回退（「因为太热所以换 x265 再跑一遍」）。
- **边界**：`-ThermalWatchdog` 必须配 `-ThermalMaxC`（阈值 0 等于关闭温控），缺了在扫盘之前就报错；叠加 `-ThermalRequireSensor` 时，开编前读不到温度就判该文件失败、不启动 ffmpeg，不盲跑长任务。计数器进 summary：`thermalWatchdog`/`thermalWatchdogPollSeconds`/`thermalWatchdogMaxPauseSeconds`/`thermalEncodePauseCount`/`thermalEncodeAbortCount`（批次汇总同名）；事件 `thermal-encode-watchdog-armed`/`thermal-encode-pause`/`thermal-encode-resume`/`thermal-encode-abort`/`thermal-encode-suspend-failed`/`thermal-encode-sensor-missing(-halt)`。
- **回归**：`Test-Thermal-Guard.ps1` 17 → 36 项。新增四条端到端：开编后一直热 → 挂起、超时终止、FAILED、零产物零 `.partial`；热一次再回落 → `thermal-encode-resume` 且正常发布；开编前读不到温度 + 硬保护 → 不启动编码；只给开关不给阈值 → 启动即拒绝。判据是结果而不是日志措辞：3 秒 640x360 的样片单次编码不到 1 秒，看门狗连第一拍都来不及采，所以这一段改用 10 秒 720p（编码 6~8 秒），而「没真冻住就会 SUCCESS」本身就是断言。
- **写测试时踩的两个坑**：`(Get-Products $dir).Count` 在空结果上是 `$null`，StrictMode 下直接抛 `property 'Count' cannot be found`，得写成 `@(...).Count`；前置检查抛出的路径上 `$process` 从未启动，`finally` 里的 `HasExited` 会抛 `No process is associated with this object`，改用 `$processStarted` 守卫，顺带把这条 DEBUG 噪音也消掉。
- **实测**：`Test-Thermal-Guard` 36/36（约 35 秒，含真实挂起与真实中止）；手工冒烟两条路径都对得上——中止那次 12 秒 720p 样片挂起 6 秒后终止，`exitCode=1`、`pause=1 abort=1`、产物与 `.partial` 皆空；回落那次 `thermal-encode-pause`/`thermal-encode-resume` 齐全并正常发布。
- **仍未做**：GPU **利用率**限载（Video Encode 引擎占用采集 + 自动降档）没实现；队列侧（`EngineRunner`/`QueueService.Settings`/TUI 设置页）没透传 `-ThermalMaxC`/`-ThermalRequireSensor`/`-ThermalWatchdog`，从队列发起的长任务仍开不了实时保护——都写进 `docs/PROJECT-PLAN.md` §7 第 9 条，不假装覆盖。
## V3.29.95 — 复审报告里唯一还活着的那条：空格路径把测试流水线打歪（2026-12-10）

- **复核结论（对 V3.29.15 报告的五项）**：① P1 清单目录依赖日志目录——V3.29.22 已解耦，集中在 `%LOCALAPPDATA%\FFmpegBatchEncoder\manifests`，`SelfTest` 有解析优先级用例、`Test-Log-Directory` 有降级与二次跑 `SKIPPED_EXISTS` 的回归；② P2 混合批次漏传清单目录——V3.29.20 起三引擎都收 `-ManifestDirectory`，按 `kind == Video` 门控反而是回退，未采纳；③ P2 长视频实时 GPU 负载保护——确实没实现，`ThermalMaxC` 只在文件之间生效、AMF 回退要等非零退出码，本轮只登记路线图，不伪装完成；④ P3 文档版本漂移——契约已有六处版本与 `CLI-AND-TUI-USAGE`/`PROJECT-PLAN` 的检查；⑤ P2 测试脚本空格路径——仍然存在，本轮修掉。
- **改法**：`Start-Process -ArgumentList` 是把数组拼成一个命令行字符串，元素里的路径不会自动加引号。全仓 5 个脚本、13 处裸路径改成 `('"{0}"' -f $x)` 显式引用：`Invoke-Pipeline.ps1`（Tests 阶段派发每个 `Test-*.ps1`）、`Test-Stability-Bounds.ps1`（witness / holder 两个子进程）、`Test-Source-Hash-Background.ps1` 与 `Test-Stderr-Streaming.ps1`（引擎子进程的 `-File`、`-InputPath`、`-OutputPath`、`-LogDirectory`）、`Test-Image-Environment.ps1`（vips `jpegsave` 的输入输出）。
- **回归**：`Test-NativeArgQuoting.ps1` 6 → 8 项。① AST 扫全仓 `Start-Process` 的 `-ArgumentList`，出现裸变量/表达式即失败；文件解析失败也算失败——扫不到不等于没有。② 真起子进程做对照：`<tmp>\fbe quoting xxxx\带 空格\probe.ps1` 加引号 exit 0 且落标记，不加引号 exit 64、不落标记。
- **顺带抓到自己的错**：这条 AST 断言在写的过程中报红过一次——改 `('"{0}"' -f …)` 时漏了收尾单引号，`Invoke-Pipeline.ps1` 与 `Test-Stability-Bounds.ps1` 落盘后成了「能解析但语义错」，正是「解析失败即违规」这条兜住的。
- **实测**：`Test-NativeArgQuoting` 8/8、`Test-Stability-Bounds` 12/12、`Test-Source-Hash-Background` 4/4、`Test-Stderr-Streaming` 4/4、`Test-Docs-Consistency` 139/139；反向验证把那行改回裸写法 → 立刻报 `Invoke-Pipeline.ps1:258 $script.FullName`；`Invoke-Pipeline.ps1` 六阶段（Environment / Build / SelfTest / Docs / Tests / Publish）全绿，56 个测试脚本 1230 秒全过。

## V3.29.94 — 新机器上"缺 libvips"不再报红：图片链路降级成 SKIP（2026-12-10）

- **缺口是笔记本实测撞出来的**：只装了 ffmpeg 的机器上跑随包 `selftest --engines`，结果是 PASS 256 / FAIL 2——`引擎 E6 图片批次正常结束`（exit=1）和 `混合模式 E2`（图片段 Failed）。原因是图片引擎启动即抛"找不到 vips.exe"，而自检把"缺一个可选外部依赖"当成"自检有 2 项失败"。ffmpeg 是硬依赖，libvips 只有图片链路要，这两件事在自检里被混成了一件。
- **`SelfTest` 加 `ProbeVips` 探针**：口径与 `Compress-Image.ps1` 的 `Resolve-VipsTools` 对齐——`VIPS_HOME`（含"安装根"写法，会自动找 `<根>\bin\vips.exe`）与 `PATH` 两个来源，且 `vipsheader.exe` 必须与 `vips.exe` 同目录（引擎在两处不一致时直接拒绝，不跨目录拼版本）。
- **缺 vips 时的降级**：`引擎 E6` 与`源文件保护 / 图片压缩前后源 SHA-256 不变` 改为 `AddSkipped`（项数不变，明细写清"图片链路没跑：…"）；`混合模式 E2` 不放图片样本进去，收成"视频 + 音频两类各自落盘"，明细里写"本机无 libvips，图片未参与"——不假装验过图片，也不让缺依赖掩盖视频/音频那两段的真实覆盖。
- **`Verify-Bundle-OnNewMachine.ps1`（21 → 22 项）**：加一条 `libvips 可选` 前置项——装了要验 `vipsheader.exe` 同目录，没装就打 `[SKIP]` 并说明图片链路的自检项会 SKIP；`Check` / `Skip` 分开计 PASS、SKIP、FAIL，汇总行在有 SKIP 时报 `PASS x / SKIP y / FAIL z`，有失败时按红字并单独提示。
- **反向验证**：把 `VIPS_HOME` 指向只有 `vips.exe`、没有 `vipsheader.exe` 的目录 → 新前置项报红"找到 …\fakevips\vips.exe，缺 …\vipsheader.exe"（说明它不是在空转）；台式机抽掉 PATH 里的 vips 再跑 `selftest --engines`：PASS 256 / FAIL 0 / SKIP 2（退出码 0），E2 明细写"接受 2/2（本机无 libvips，图片未参与）| image=未参与"。
- **实测**：笔记本（Windows 11 Build 26300、i5-8300H、无 libvips）跑 `Verify-Bundle-OnNewMachine.ps1`：PASS 21 / SKIP 1 / FAIL 0（共 22 项，154 秒，zip 37.4 MB 自包含）；台式机（libvips 8.18.8）22/22 全绿、199 秒；两侧 `selftest --engines` 都是 0 FAIL。
- 文档一致性维持 139 项（本轮只改自检与验证脚本，没加契约断言）；版本六处与 VERSION.txt 说明整行替换。
## V3.29.93 — 环境基线：这些数字是在什么工具上量的（2026-12-10）

- **缺口**：文档里到处写着"libvips 8.18.8""FFmpeg 2026-11-11 实测"，但没有任何检查保证这些说法彼此一致——换一次 libvips 小版本，性能与画质结论的适用前提就变了，读者却看不出来。
- **新增 `tool-baseline.json`**：记两个工具（FFmpeg 构建日期、libvips 版本）、每条的核对方式，以及**被扫文档清单**（九份；`REVIEW-HISTORY.md` 故意排除——它记录各次评审当时的现场，允许旧版本）。
- **9.25 两条**：九份文档里出现的 libvips 版本 / FFmpeg 构建日期必须等于基线；反过来，基线里的工具在被扫文档里一处都没出现也算失败（"绑了个空气"）。
- **首跑修正**：`libvips 8.18` 这种指的是 API 系列号（`libvips 8.18 官方 API 文档`、`API/8.18/`），不是基线版本；正则收紧为只认三段式 `\d+\.\d+\.\d+`，并在注释里写明这个取舍。
- **反向验证**：README 的 `libvips 8.18.8` 改成 `8.18.9` → 9.25 报红"README.md 写 libvips 8.18.9，基线是 8.18.8"（两处都报）；按原字节还原后 139/139 全绿。
- 文档一致性 137 → 139 项，四处计数同步；版本六处与 VERSION.txt 说明整行替换。


## V3.29.92 — 自检项数的其余写法也钉回源码（2026-12-10）

- **缺口**：§8 已经把"单一事实源"钉在 `SelfTest.cs` 的 `CoreCheckCount` / `EngineCheckCount` 上，但只校验 queue/README 与 CODE-MAP 的标记和正文。README、QUICKSTART、ARCHITECTURE 里还散着"235 项核心""258""（258）""含引擎的 258 项""`--engines` … 共 258 项"这些自由文本——加一条自检断言，它们会悄悄过期。
- **9.24 的做法**：把这五种已知写法各给一个正则，扫 README、QUICKSTART、ARCHITECTURE、queue/README、CODE-MAP 五份文档，每处数字都必须等于源码声明。
- **写明的取舍**："共 N 项"原来收得太宽，README 里"共 12 项"这种无关表述会被误判，改成必须紧跟 `--engines`（同一行 30 字以内）。仍然**收不到不认识的写法**——宁可漏也不乱猜，这条写在断言上方的注释里。
- **反向验证**：把 ARCHITECTURE 的"核心 235"改成"核心 236" → 9.24 报红"docs/ARCHITECTURE-V3.30.md 写「核心 N」= 236，SelfTest.cs 声明 235"；按原字节还原后 137/137 全绿。
- 文档一致性 136 → 137 项，四处计数同步；版本六处与 VERSION.txt 说明整行替换。


## V3.29.91 — 新机器解压即用：一条能在别人电脑上跑的验证（2026-12-10）

- **缺口**：`Test-Publish-Bundle.ps1` 验了"本机发的包能解压、能跑 `selftest --engines`"，但它跑在开发机上——仓库在、pwsh 7 在、ffmpeg 在 PATH 里、路径全是 ASCII。R4 的出口条件是"干净机器解压后能跑"，一直缺一个能在目标机上执行的检查。
- **新增 `Verify-Bundle-OnNewMachine.ps1`（21 项）**：只要 zip、PowerShell 与 ffmpeg，不需要仓库。逐条把"另一台机器"的差异当断言：
  - 前置条件：zip 存在且不是空壳、`pwsh` 在且主版本 ≥ 7（引擎 `#Requires -Version 7.0`，Windows 自带的 5.1 不够）、`ffmpeg` 在 PATH（随包不带 ffmpeg）；顺手清掉 `FBE_REPO` / `FBE_HOME` / `FBE_QUEUE_REPO`，避免被指回开发机的仓库；
  - 解压到同时含空格与中文的目录（`%TEMP%\fbe 新机 验证 <时间戳>\zip 解压 出来的包`），再找 exe 与 `engine\` 四个随包文件；
  - 随包 `selftest --engines` 退出码 0、汇总无 FAIL；
  - 端到端：用 PATH 里的 ffmpeg 造 4 秒 320×180 样片（没有 libx264 时退回 mpeg4），跑随包 `Compress-Video.ps1 -Profile live -NoProgress`，检查 mp4 产物非 0 字节、`report-*.csv`、JSONL 事件流，且输出里没有"找不到引擎/主程序"。
- **本机真跑**：21/21 通过、退出码 0、约 147 秒（含一包 4 秒样片的真编码）。首次跑抓到两个可读性问题——ffmpeg 版本行把整段 configure 全打出来、以及"自检走 <exe>\engine"这条其实是弱证据（只匹配了 `engine` 字样），已收窄并在断言名里写明"旁证"。
- **登记**：脚本带 `# TEST-COUNT: 21` 并进 `$countedTests`（`StaticReliable = $false`），README 索引与 CODE-MAP 各一条，9.7c 覆盖检查通过。
- 文档一致性 135 → 136 项，四处计数同步；版本六处与 VERSION.txt 说明整行替换。


## V3.29.90 — 耗时承诺进契约：9 处数字各有出处（2026-12-10）

- **为什么要管**：耗时是最容易腐烂的承诺。换机器、换 FFmpeg、改批大小都会变，文档里的"约 25 秒"照旧——它不会让任何检查报红，只会让读文档的人算错等待时间。
- **做法**：文档里写死的耗时（`约 N 秒` / `≈ N 秒`）全部登记进新增的 `perf-claims.json`，每条记：文档、引文原句、数值与单位、量的是什么、在哪台机器、日期、测法（含"历史实测、本版未复测"这种如实标注）。契约 9.23 双向比对：
  - 文档里有、表里没登记 → 报红（防止新写一个没出处的耗时）；
  - 表里有、文档已经改没 → 报红（防止记录变成僵尸）；
  - 引文里的数字与表里的 `Value`/`Unit` 不一致 → 报红（防止只改一边）。
- **首批 9 条**：README 5 条（Profile-Consistency 约 1 秒、Upload-Fit 约 25 秒、4 GB 哈希 ≈ 3 秒两处、`Get-Counter` 约 2 秒）、CODE-MAP 4 条（看门狗约 3 秒杀进程、解码验证约 5 秒超时、基准挂起约 3 秒终止、静态比对约 1 秒）。本版真跑过的三条（Profile-Consistency 1.2 秒、Stall-Watchdog、Verify-Timeout、Benchmark-Stall）在 `How` 里写了实测耗时，其余如实标"历史实测"。
- **踩到的一个坑**：`-like` 的匹配串里反引号是转义符，引文 `\`Get-Counter\` 全通配一次约 2 秒` 怎么都匹配不上；改用 `IndexOf(..., Ordinal)` 精确子串比对才对。这类"引文含反引号"的匹配一律不要用 `-like`。
- **反向验证**：把 README 的"约 25 秒"改成"约 26 秒" → 9.23 报红"表里 25 秒、引文 26 秒"+"文档有、表里没登记 README.md|秒|26"；按原字节还原后 135/135 全绿。
- 文档一致性 134 → 135 项，四处计数同步；版本六处与 VERSION.txt 说明整行替换。


## V3.29.89 — 9.7c 覆盖完整性：抓到一个从没被查过的脚本（2026-12-10）

- **缺口**：9.7 只遍历 `$countedTests` 登记的脚本。没登记的脚本即使写了 `# TEST-COUNT`，契约也一声不响——标记和文档数字对不对，全靠人记得去登记。
- **补的那条**：9.7c 除三个白名单（`Test-Docs-Consistency.ps1` 自身、`Test-Environment.ps1`、`Test-Image-Environment.ps1` 两个环境体检脚本）外，根目录每个 `Test-*.ps1` 都必须已在 `$countedTests` 里；漏登记就报红，不再靠自觉。
- **立刻抓到一个真漏**：`Test-Engine-PathLogic.ps1` 从 V3.29.x 就写着自己的 `# TEST-COUNT: 12`，汇总行也打印"12 项"，但从来没登记，9.7 一次都没查过它。补登记后 9.7 立刻校验通过（README 与 CODE-MAP 的 12 项都对得上）。
- **反向验证**：临时把 `Test-Engine-PathLogic.ps1` 从 `$countedTests` 摘掉 → 9.7c 报红"既没标记也没进白名单：Test-Engine-PathLogic.ps1"；还原后 134/134 全绿。
- 文档一致性 132 → 134 项（9.7c 一条 + PathLogic 登记一条），四处计数同步；版本六处与 VERSION.txt 说明整行替换。


## V3.29.88 — 剩余 18 个测试脚本补齐 TEST-COUNT（2026-12-10）

- **收尾**：V3.29.86 只收了 6 个，仍有 20 个 `Test-*.ps1` 说不清自己多少项。这批处理 18 个，剩下 2 个是环境体检脚本（`Test-Environment` 只打印版本、`Test-Image-Environment` 574 行全在 try 里铺环境，两者没有任何断言），排除并在契约注释里写明理由。
- **数字怎么来的**：没有计数器的脚本补了常驻计数点（每个断言前 `$checks++`，文件末尾打印"断言数：N"），插桩留在代码里，以后改断言跑一遍就能自报；自带计数器的（`Test-Interlace-Policy` 的 `$passed`、`Test-Image-Source-Output` 的汇总行）直接用脚本自报；`Test-Video-MinGain` / `Test-Thermal-Guard` / `Test-Fault-Injection` 本来就在汇总行打印项数，读出来即可。
- **真值**（全部真跑，`exit 0`）：`Test-Video-Source-Output` 198（45 个检查点在多文件循环里反复执行）、`Test-Regression` 137、`Test-Filename-Punctuation` 38、`Test-Image-Source-Output` 27、`Test-Audio-Subtitles-Rotation` 21、`Test-Video-Qp-Grace` 18、`Test-Thermal-Guard` 17、`Test-Benchmark-Profile` 15、`Test-Fault-Injection` 15（另有 2 处 SKIP 未覆盖）、`Test-Interlace-Policy` 13、`Test-Probe-Timeout` 12、`Test-Stall-Watchdog` 10、`Test-Verify-Timeout` 10、`Test-Benchmark-Stall` 9、`Test-Profile-Consistency` 5、`Test-Stderr-Streaming` 4、`Test-Source-Hash-Background` 4、`Test-Video-MinGain` 47。
- **口径**：18 个全标 `StaticReliable = $false`——断言写在循环或分支里，静态 `Assert-That` 行数不等于运行数，契约只比"标记唯一 + 文档同一行第一次出现的 N 项等于标记"。
- **顺带修两处同行多数字**：`CODE-MAP` 里 `Test-Fault-Injection` 的"15 项判定 + 2 项 SKIP"、`Test-Image-Source-Output` 的"27 项…输入根锁 3 项"都会让 9.7 判成自相矛盾，改成"2 处 / 3 条"。
- **反向验证**：把 `Test-Probe-Timeout.ps1` 标记临时改成 13 → "计数 / Test-Probe-Timeout.ps1" 报红（README 写 12）；还原后 132/132 全绿。
- 文档一致性 114 → 132 项（每个脚本一条），四处计数同步；版本六处与 VERSION.txt 说明整行替换。


## V3.29.87 — 文件名校验扩到五份文档（2026-12-10）

- **9.22 的口径**：9.21 只管 README。QUICKSTART、CLI 用法、图片方案、CODE-MAP、ARCHITECTURE 里同样大量出现脚本名与文档名，改个名这些地方照样指向不存在的文件——现在一起查，共核对 100 多处 `.ps1` / `.md` 引用。
- **顺带修掉 9.21 的一处误报源**：`Compress-Video/Audio/Image.ps1` 这种斜杠简写原来会被切成 `Image.ps1` 单独查，从而误报"文件不存在"；现在紧贴斜杠的名字不算引用。
- **现状盘点**（全部为真跑）：QUICKSTART 11 处、CLI-AND-TUI-USAGE 24 处、图片方案 29 处、CODE-MAP 85 处、ARCHITECTURE 26 处，除 `Run-ImageBatch.ps1` 外全部命中真实文件。`Run-ImageBatch.ps1` 在三份文档里都明确写着"暂不做 / 决定不做"，进白名单并注明理由。
- **反向验证**：把 QUICKSTART 里 `Test-Docs-Consistency.ps1` 改成 `Test-Docs-ConsistencyX.ps1` → 9.22 报红；还原后 114/114 全绿。
- 文档一致性 113 → 114 项，四处计数同步；版本六处与 VERSION.txt 说明整行替换。

## V3.29.86 — 第二批 TEST-COUNT：6 个脚本、真跑取真值（2026-12-10）

- **补的是"文档写不了项数"的根**：56 个 `Test-*.ps1` 里只有 30 个带 `# TEST-COUNT`，剩下 26 个连自己多少项都说不清，9.7 那条"标记 ↔ 文档 N 项"对它们完全不生效。这批先收 6 个离线、能真跑、汇总行里本来就有项数的。
- **数字全部真跑一遍取回**：`Test-Engine-Contract` 42（42 条 `[PASS]`）、`Test-Audio-Routing` 15（脚本自报 PASS 15）、`Test-Audio-Encode` 25、`Test-Hdr-And-Hardware` 31、`Test-Interlace-Detection` 24、`Test-Gpu-Counters` 111（含 8 条真实采样）。没有一个是从 README 抄的。
- **两个副产品**：① `Test-Engine-Contract.ps1` 此前**没有** `#Requires -Version 7.0`，补上（仓库其他脚本都有）；② `Test-Gpu-Counters` 的 README 条目写"111 项断言（其中 8 项来自真实采样）"，两个"项"会被契约判成自相矛盾，改成"8 条…不占额"。
- **口径**：6 个都标 `StaticReliable = $false`——断言写在循环与分支里，静态行数不等于运行数，只比"标记唯一"与"文档数字等于标记"。
- **反向验证**：把 `Test-Audio-Routing.ps1` 的标记改成 16 → "计数 / Test-Audio-Routing.ps1" 报红（README 写 15、标记 16）；还原后 113/113 全绿。
- 文档一致性 107 → 113 项（每个脚本一条断言），四处计数同步；版本六处与 VERSION.txt 说明整行替换。剩 20 个测试脚本待补。

## V3.29.85 — README 文件索引双向：漏了一个脚本（2026-12-10）

- **缺口**：README 的脚本索引是"仓库里有什么"的唯一入口，但契约从没查过它——脚本改名删除后条目留着，用户照着敲就是找不到文件；新加脚本没进索引，用户根本不知道它存在。
- **9.21 两条**：① README 里出现的 `.ps1` / `.md` 名字必须在仓库里找得到；② 根目录每个 `.ps1` 必须在 README 出现。只查脚本与 md，不查 json——json 在 README 里大多是产物与示例（sidecar 清单、`result.json`），混进来只剩噪声。
- **白名单两条都写明理由**：`Run-ImageBatch.ps1` 出现在"**还没做**"那句里（有意不存在）；`START-NIGHT-BATCH.ps1` 是文档教用户从 `START-NIGHT-BATCH.example.ps1` 复制出来的本地文件。
- **首个真错**：`Test-Fault-Injection.ps1` 只在 §3 的命令块里出现过，目录索引没有它——已按脚本头补条目（ACL 拒写 / UNC 断链 / 独占锁定 + `-Overwrite`，断言快速失败、旧文件字节不变、不留 `.partial` 与 `.fbe-bak-*`，并注明脚本头列了"未覆盖"项）。
- **反向验证**：把 README 里 `Test-Image-Tiff.ps1` 改成 `Test-Image-TiffX.ps1` → 报红"找不到 Test-Image-TiffX.ps1"；还原后 107/107 全绿。
- 文档一致性 105 → 107 项，四处计数同步；版本六处与 VERSION.txt 说明整行替换。

## V3.29.84 — README §0 模式速选表，并钉进契约（2026-12-10）

- **补的是入口**：`modes.json` 有七种模式、`image-profiles.json` 有两档、音频四预设，但新手要翻三份文档才知道"我这堆素材该选哪个"。README 开头加 §0：素材长什么样 → 模式 → 要动的档位，一张表看完。
- **表里的数值都取自真值**：视频 AMF CQP 24/26（live、mmd）与 22/24（movie、anime）来自 `modes.json`；图片 `photo` = JPEG Q85 / WebP Q82，`graphics` = PNG compression 9 / WebP 无损 / JPEG 直通，来自 `image-profiles.json`；音频 `archive` = FLAC compression_level 8 且门槛 2%，`portable-aac` 192k，`compact-opus` 96k。
- **两条断言防漂**：① 表里每行的模式名必须是 `modes.json` 的真 id 或别名，且每个模式至少出现一行——模式改名或新加模式而漏改表都会报红；② 表里出现的 `-Profile` / `-Preset` 值必须真的存在，图片档直接读 `image-profiles.json` 的键、音频档读 `Compress-Audio.ps1` 里 `-Preset` 的 `ValidateSet`。
- **反向验证**：把表里 `video-movie` 改成 `movie-hd`（不存在）→ 模式断言报红；还原后 105/105 全绿。
- 文档一致性 103 → 105 项，四处计数同步；版本六处与 VERSION.txt 说明整行替换。

## V3.29.83 — 契约反向查 README：4 个写错的开关名（2026-12-10）

- **补的方向是反的**：9.12 只保证"代码里的参数被文档提过"，README 里写错一个开关名、或者把内部开关当 CLI 参数，契约全绿、用户照着敲就报参数错误。README 是唯一给人抄命令的地方，这个方向一直没人查。
- **9.19 的口径**：README 里每个 `-PascalCase` 必须落在某个 `.ps1` 的**脚本级** `param` 块或该参数的 `[Alias]` 上；函数级参数不收，否则内部实现会把文档的错洗白（这正是 `-Event`、`-Quiet` 藏得住的原因）。白名单只留 4 个并写清理由：`#Requires -Version`、`pwsh -File`、`Set-ExecutionPolicy -Scope`、`Measure-Gpu-Counters` 的函数参数 `-ProcessIds`。
- **首次跑出 4 个真错，全部已改**：
  - `-ImageConcurrency 1`（§11 队列接口）——全仓没有这个参数，图片串行路径的真身是 `-MaxWorkers 1`（或有效 worker 数被 CPU/内存/文件数削减到 1）。
  - `-Event file-skipped-low-gain`（§7 检索）——`Search-Logs.ps1` 没有 `-Event`，事件名要靠 `-Keyword` 做整词检索。
  - `-Size force`（§9 图片）——那是 vips `thumbnail` 的选项，不是引擎参数；改写为"缩放固定带 `size=force`"。
  - `-Quiet`（§11）——视频引擎里它只是 `Invoke-FfmpegWithProgress` 的函数级开关，任何调用点都没传过 `$true`，用户根本给不了；真实行为是 `encode` 进度行不受 `-NoProgress` 影响（后者只关控制台进度条）。
- **反向验证**：把 README 里 `-MaxWorkers 1` 改成 `-MaxWorkersX 1`，断言报红（幽灵 MaxWorkersX）；按原字节还原后 103/103 全绿。
- 文档一致性 102 → 103 项，四处计数同步；版本六处与 VERSION.txt 说明整行替换。

## V3.29.82 — 音频侧参数落点表：21 个参数逐个写清落点（2026-12-10）

- **收尾"三引擎同口径"**：视频侧 §6 一直有逐参数落点，图片侧 V3.29.81 补上 §10.8，音频侧这版补 §12——21 个参数逐行写 `校验/默认 → 生效点 → 进清单 → 进 CSV`。
- **核对方式与图片侧一致**：默认值与 `ValidateSet`/`ValidateRange` 用 AST 取；生效点按"参数使用行落在哪个 function 行区间"归因；CSV 列来自 `$rows.Add([pscustomobject]@...)` 那张 19 列表，sidecar 字段来自 `Write-AudioSidecar` 的 `$record`。
- **核对中确认的三件事**：① 音频没有 `policySignature` 这类聚合指纹，复用判定是 `Test-SidecarMatches` 逐字段比对（`outputMode` / `preset` / `fingerprintMode` / 源三要素）；② `-Preset` 是唯一同时进清单和 CSV 的产物语义参数；③ `-ReplaceUntracked` 只在 `-OutputMode source` 下有语义，其余组合是警告后忽略，不是抛错——表里按实际行为写。
- **断言 9.12.2**：与 9.12.1 同形双向（防幽灵 / 防漏写）。反向验证：把 `-Preset` 行改成 `-PresetX`，两条同时报红，按原字节还原后全绿。
- 文档一致性 100 → 102 项，四处计数同步；版本六处与 VERSION.txt 说明整行替换。

## V3.29.81 — 图片侧参数落点表：37 个参数逐个写清落点（2026-12-10）

- **补的是同一类缺口**：`CODE-MAP` §6 的逐参数落点只有视频侧；图片 37 个参数只被 9.12 保到"名字在某句话里出现过"——加个参数在任意一句里提一嘴就能过，落点（改什么行为、进不进清单、进不进 CSV）没人管。
- **§10.8 按 §6 的口径立表**：37 行，每行写 `校验/默认 → 生效点 → 进清单 → 进 CSV`。默认值与 `ValidateSet`/`ValidateRange` 用 AST 取，生效点用"每个参数的使用行落在哪个 function 范围里"归因得出，不是凭印象写；CSV 列来自 `New-Row` 那张 24 列定义，清单键来自 `$manifestRecord`（`outputMode` / `fingerprintMode` / `policySignature` / `source.*` / `output.*` / `verification.*` / `tool.*` / `runId`）。
- **核对中确认的三个事实**：① `policySignature` 只覆盖"会改变产物字节"的五个参数（`-Profile`、`-Quality`、`-MaxLongEdge`、`-TargetFormat`、`-AlphaBackground`），改发布策略不触发重判；② 六个 `-Worker*` / `-RunIdOverride` 是父进程专用内部参数，不进 CSV 只影响合并顺序与 RunId 归属；③ `-MinGainPercent` 图片默认 3、视频默认 5，同一名字两套默认值，表里明确标出。
- **两条断言钉双向**：表里每行都得是脚本真认识的参数（防幽灵）、脚本每个参数都得在表里有一行（防漏写）。反向验证：把 `-Quality` 行改成 `-QualityX`，两条同时报红（幽灵 `QualityX` / 漏写 `Quality`），按原字节还原后全绿。
- 文档一致性 98 → 100 项。音频 21 个参数留到下一版（同表结构，`CODE-MAP` 再加 §12 一节）。

## V3.29.80 — 解压即用补上「真编码」：解压出来的 exe 真跑一个文件（2026-12-10）

- **原来的 R4 回归只到 `selftest --engines`**：它证明 `engine\` 七个文件齐、参数解析得动，不证明"解压到别处能真的编码"。这一段差距正是"解压即用"最要紧的部分。
- **`Test-Publish-Bundle.ps1` 加一组端到端**：ffmpeg 现造 1 秒 320x240 样片（`testsrc` + `sine`，libx264/aac）→ 用**解压出来**的 `fbe-queue.exe` 无人值守跑 `video <目录> -y --here --state-dir <临时> --log-dir <临时>` → 断言三件事：退出码 0、源目录里出现非源产物且体积 > 0、`queue-events.jsonl` 里有 `segment-finish` 且有 `"status": "completed"`。`--state-dir` 隔离，不会碰本机 `%LOCALAPPDATA%` 里的真实队列。
- **本机没有 ffmpeg 时打 `[SKIP]` 不计入 PASS/FAIL**：这条回归的前提是真编码，缺 ffmpeg 的 CI 跑不了就不该假绿，也不该假红。
- **笔记本实测（2026-12-10）**：Windows 11 + .NET 10，`随包发布回归：PASS 20 / FAIL 0（共 20 项）`，单次约 6 分钟（不含两轮 dotnet 发布约 1 分钟）。产物 `tiny.hevc.mp4` 经 `ffprobe` 确认 hevc 320x240 + aac + mjpeg 封面，说明走的是真 AMF 路径。
- 顺带把 `ARCHITECTURE` 的 R4 出口条件从"`selftest --engines` 通过"改成"通过 **且真跑完一个文件**"，并写明异地另一台 Windows 仍未验证（本机与 CI 都覆盖不到另一台机器的权限/路径差异）。
- 项数 17 → 20，README / CODE-MAP §10.5 同步。

## V3.29.79 — 11 个「文档写了项数但没人校验」的脚本全部纳入契约（2026-12-10）

- **先跑再写**：本机 `ffmpeg` 与 `libvips` 都在 PATH 上，逐个真跑一遍取运行时总数，不从文档抄：Image-Benchmark 14、Image-Bmp 17、Image-Format-Safety 25、Image-Heif-Avif 16、Image-Metadata 11、Image-Regression 41、Image-Tiff 21、Image-Timeout 8、Log-Directory 47、Stability-Bounds 12、Upload-Fit 36。全部 `FAIL 0`。
- **抓到一处真错**：`Test-Upload-Fit.ps1` 的文档写"17 项纯函数断言 ＋ 14 项端到端 ＋ V3.29.30 新增 5 项"，三个时代的数字叠在一句里（17+14+5=36 是巧合对上了总数，拆分数却是错的）。实测是 19 层 + 17 端到端 = 36。README 与 CODE-MAP §10.5 都已改成真实分层。
- **11 个脚本补 `# TEST-COUNT: N` 标记**（紧跟 `#Requires` 行，与既有约定一致），`$countedTests` 从 17 条扩到 28 条。`StaticReliable` 只给"断言一行一个、没有分支与循环"的三个（Image-Bmp、Image-Format-Safety、Upload-Fit），其余只比文档与标记、不比静态行数——静态行数在循环里本来就不等于运行数，硬判必假红。
- **计数**：循环里每个脚本一条断言，总数 87 → 98，四处计数同版同步。契约自身耗时仍在 5 秒内（这些测试本身不跑，只读标记）。
- **反向验证**：把 Image-Tiff 的标记从 21 改成 20，报"TEST-COUNT=20 静态=20 文档=21"并逐条列出 README/CODE-MAP 的两处 21；按原字节还原后重新跑 `Test-Image-Timeout.ps1` 仍 8/8 绿，全量 98/98。

## V3.29.78 — 文档点名的 C# 类型与成员必须真在源码里（2026-12-10）

- **上一版只盖住了 PowerShell 侧**：`Verb-Noun` 形态的函数名查了，`CODE-MAP` §11 里 `QueueService.ApplyPlan`、`SelfTest.CoreCheckCount`、`Modes.BuiltIn` 这类 C# 引用没人管——而 V3.29.70 手查发现 `PreflightService.RunAsync` 不存在，正是这一类。
- **新增一项**：`Type.Member` 形态（31 个候选）的前缀类型要在 `queue/src` 里声明过（`class`/`record`/`struct`/`enum`/`interface`），成员名要在 C# 源码里出现过（整词匹配）。只查存在性、不查签名——签名要编译期才说得清，静态硬判必假红。
- **4 个前缀走白名单，理由写在断言里**：`File`、`ProcessStartInfo`（BCL）、`Application`（WPF 剪贴板）、`Entry`（引擎 worker 作业里的 JSON 字段，不是类）。
- **实测 31 个引用全部存在**，这一版不修文档，纯粹是"下一次改名"的护栏：`queue/src` 里 65 个类型都进了集合，任何一个被改名而文档没跟上，报红。
- 文档一致性 86 → 87 项。反向验证同上一版的手法（改坏一个成员名），列表里会点名。

## V3.29.77 — 文档点名的函数必须真有定义（2026-12-10）

- **一类最难自查的失效**：`CODE-MAP` 与 `ARCHITECTURE` 里到处是 `Get-OutputTarget` 这种定位（§2 分区表、§10.2 函数边界、§11 队列成员）。函数一改名或删掉，文档里的名字就变成空气，读文档的人照着找不到；写文档的人不会回头改。人工核对靠运气，V3.29.70 那次就是手查才发现 `StyleCatalog.cs` 与 `PreflightService.RunAsync` 根本不存在。
- **新增一项**：两份文档里反引号包的 PowerShell 形态标识（`Verb-Noun`，共 118 个候选）都要在全仓 `.ps1` 里有 `function` 定义。三条排除规则写在断言里而不是散在数据里——(a) 文档明确标"已删/已移除"的行不算（讲历史的那行本来就该留）；(b) 同名 `<名字>.ps1` 存在时按"脚本名"理解（`Search-Logs` 指 `Search-Logs.ps1`）；(c) 真 PowerShell 命令（`Move-Item`、`Stop-Process`、`Write-Warning` 等 31 个）进白名单。
- **实测抓出 3 个，都改了**：`Get-InputSpecs`（图片侧从来没有这个名字，实际是装载 `$script:InputSpecs` 列表）、`Test-ImageSourceUnchanged`（从未存在，"源是否变了"的判定在 `Get-ResumeDecision` 里）、`Quote-WindowsArgument`（V3.29.31 就删了，`Test-NativeArgQuoting.ps1` 还在断言它不许出现，文档却把它当现役分区写）。
- **只查这一侧**：C# 成员（`Xxx.Method()`）暂不纳入——`CODE-MAP` §11 的成员名与类型/属性名混在一起，静态区分会造出假红；真正的跨语言校验要等 `queue` 侧有自己的成员清单。
- 文档一致性 85 → 86 项。反向验证：把 `CODE-MAP` 里的 `Get-OutputTarget` 改成 `Get-OutputTargetX`，报"找不到定义：Get-OutputTargetX"，按原字节还原后全绿。

## V3.29.76 — 文档里的事件标识必须在源码里存在（2026-12-10）

- **原来的 §6 只查格式**：`Write-Log` 的事件标识是不是 kebab-case。格式对、名字假，一样过。图片方案文档里那条"事件序列"就是从视频侧整段照抄的——`transform-start`、`validation-start`、`validation-passed`、`validation-failed` 图片引擎从未发出过一个（`Compress-Image.ps1` 里 0 命中），`batch-scan`、`source-probe` 也只存在于视频引擎。
- **新增一项（文档 → 代码）**：README、`queue/README.md`、`docs/*.md` 里凡是含"事件"字样的行，反引号包的整词 kebab 串都要在源码里作为字面量存在。代码侧取"字面量出现过"而不是按调用形态抓——发事件至少有四种写法（`Write-Log` 的第三/四位置参数、`Write-QueueProgress -Stage`、`AppendEvent("x")`、由变量传名），按形态抓必漏，漏了就是假红。
- **反向（代码 → 文档）刻意不做**：三个引擎加队列共 150 多个事件标识，一大半是内部诊断（`worker-row-*`、`swallowed-exception`、`native-stdout-truncated`），逐个写进文档只会把文档变成日志字典。要挡的是"文档里讲的序列别是编的"。
- **实测抓出 3 个幽灵**，已按 `Compress-Image.ps1` 的真实序列改写 `docs/IMAGE-COMPRESSION-PROJECT-PLAN.md` §8.3：`batch-start` →（重复合并 / 空批 / 磁盘不足）→ `file-start`（走 `Write-QueueProgress` 的 stage，不是 `Write-Log` 事件）→（冲突 / 跳过 / 失败类）→（输出比源大）→ `file-success` / `file-failed` → `batch-finish`，并行模式另有 `worker-started` / `worker-finished` / `worker-row-*`。旧名改用 `transform-*` / `validation-*` 通配引述，不再逐字复刻（否则新断言自己会红）。
- **性能**：源码侧一次性抽成 `HashSet` 再比对；只读根与 `lib` 的 `.ps1`、`queue/src` 的 `.cs`、`.json`——整仓 `-Recurse` 会把 `queue/bin` 的构建产物和 `out-probe/` 的测试现场扫进来（1923 个文件、8 秒），限定源后 18 秒降到 4 秒。
- 文档一致性 84 → 85 项，四处计数同步。反向验证：往 README 里塞一行"事件 `probe-ghost-event` 测试。"，报"幽灵：probe-ghost-event"，按原字节还原后全绿。

## V3.29.75 — 队列选项的第三向：解析器 ⊆ 用户文档（2026-12-10）

- **缺的那一向最要命**：契约原来只查两头——`queue/README` 选项表里不许有解析器不认识的幽灵项、解析器每个长选项都要进 `fbe-queue help`。两头都过，用户仍然可能看不到某个选项：新的长选项在 help 里写了、在 README 和 QUICKSTART 里没写，只有翻源码或者试 `help` 才知道。补齐第三向：解析器认识的 33 个长选项，每个都要在 `queue/README.md` / `docs/CLI-AND-TUI-USAGE.md` / `docs/QUICKSTART.md` / `README.md` 任一出现（整词匹配，前后不许接 `[a-z-]`，防 `--out` 被 `--output` 蒙过）。
- **实测缺口 5 个，逐个定性**：`--help`（`-h` 同义）、`--source`（等价 `--here` / `--same-dir`）、`--yes`（`-y` 同义）是用户真会用到的，补进 `queue/README.md` 选项表——`--source` 并进 `--here` 那行作别名，`--yes` 与 `--help` 各起一行；`--keep`、`--work` 只对 `fbe-queue selftest` 有意义（保留自检工作目录、指定自检工作目录），走白名单，并在断言上方注释里写明"加一条等于承认这个选项只对开发者有意义"。
- **项数**：文档一致性 83 → 84 项。四处计数（README / QUICKSTART / CODE-MAP / ARCHITECTURE §6-D）同版同步。
- **反向验证**：给解析器临时插一个 `case "--probe-undocumented":`，`每个选项都出现在 fbe-queue help` 与新增的"都在用户文档里出现过"同时报红（PASS 81 / FAIL 3），按原字节还原后 `git diff --quiet` 干净。
- 只查"提没提"，不查写得对不对——语义仍靠 `docs/CLI-AND-TUI-USAGE.md` 与 `queue/README` 的正文；这条断言能挡住"新选项上线却对用户隐身"这一整类。

## V3.29.74 — 文档里的"文件:行号"引用进契约（2026-12-10）

ARCHITECTURE 里有十几处 `Compress-Image.ps1:2167-2181` 这种定位。行号每改一次代码就会漂，而没人会为了一个行号回头改文档。最难看的一种失效不是"偏了几行"，是**引用越过文件末尾**——那指向的是空气，读者照它去翻只会以为文档是编的。

**新检查 9.18（2 项）：** 引用数可解析（≥5，防正则坏）；每处指向的文件存在、且行号区间（含末端）不超过该文件行数。

只查"在范围内"，不查语义——`2167-2181` 里到底是不是那段代码，静态判不了，硬判就是造假设。但文件改名、脚本被删、区间越界这三类失效全盖住，而它们正是最常见的三种。

反向验证：把 `Compress-Image.ps1:2167-2181` 改成 `2167-99999` → 报"该文件只有 2819 行"。按原字节还原。

**回归**：`Test-Docs-Consistency` 83/83；零代码改动。

## V3.29.73 — 方案文档的核对基线进契约（2026-12-10）

总 PRD 与两张流程图各带一句"按仓库 Vx.y.z 核对"。这是读者判断"这份文档有多新"的唯一锚点——指向一个不存在的版本号、或者复制粘贴改错成未来版本，这句话就白写了。

**新检查 9.17（2 项）：** 三份文档都写得出基线；基线必须真在 CHANGELOG 里存在，且不高于 VERSION。

**刻意不要求基线等于 VERSION。** 逼着每版都改这句的后果很明确：人只改数字不改内容，"核对过"就成了谎。落后是允许的，前提是它核对的那个版本真的存在——这样"落后多少"至少是可查的，而不是编的。

反向验证：把 `GUIDED-FLOW.md` 的基线改成 `V9.99.0` → 报"CHANGELOG 里没有这一版"。按原字节还原。

**回归**：`Test-Docs-Consistency` 81/81；零代码改动。

## V3.29.72 — 文档承诺的默认值开始对账（2026-12-10）

9.12 只保证"参数名被文档提过"，管不到"文档写的默认值还是不是代码里那个"。而这恰恰是用户最容易踩的：文档说"默认 5%"，代码改成 3%，没人会去翻 param 块——用户只会觉得工具坏了。

**新检查 9.16（3 项）：**

1. 表里的参数都还在、且带默认值（防"删了参数表还留着"）；
2. 代码默认值 == 表里承诺的值（这是漂移主闸）；
3. 指定文档里还写着这句承诺。

表只钉 8 条，全是文档真写成句子的：视频 `-MinGainPercent 5`、`-ProbeTimeoutSeconds 120`、`-EstimateSampleSeconds 8`、`-ThermalMaxWaitMinutes 30`、`-ThermalPollSeconds 15`；图片 `-MinGainPercent 3`、`-FileTimeoutSeconds 600`；音频 `-AudioMinGainPercent 2`。

**两个刻意的取舍：**

- **不做"全参数默认值自动比对"**。文档里"默认关闭""默认成功后清理""默认 -1=时长×6"这些不是值，靠正则猜必然误伤；假红比漏检更坏，因为它会训练人忽略红。
- **每条带 `Doc` 字段，只查那一个文档**。视频与图片的 `-MinGainPercent` 同名不同值（5 / 3），全仓扫会让改错的那处被另一处的正确声明盖住。

**反向验证，第一次就露了破绽**：把 `docs/USAGE.md` 的"默认 5"改成"默认 6"，断言居然还是 PASS——因为同一行后面还有一句"实际输出至少小 5%"，被"同行有这个名字 + 有默认 + 有这个数"的宽松规则蒙过去了。改成"值必须紧挨着'默认'、窗口 6 个字符"，两种句式（`默认 5` / `-Param 8`（默认））分别匹配，才算咬住。另一侧（代码默认值 5→3）一次就红。

**回归**：`Test-Docs-Consistency` 79/79；零代码改动（只加断言，参数与默认值一个没动）。

## V3.29.71 — CHANGELOG 自己的结构进契约（2026-12-10）

之前对 CHANGELOG 只有一条断言：顶部版本号 == VERSION。这条管不住"这一版到底有没有段"——漏写一段、两段撞同一个号、段落顺序被打乱、标题忘了日期、标题底下空着，全都不响。而 CHANGELOG 是这个仓库唯一的版本事实来源，它坏了没人知道。

**新检查 9.15（5 项）：**

1. 段数可解析（≥30，防呆：正则写坏了不至于 0 段就算过）；
2. V3.29.0 起每段标题必须带 `（YYYY-MM-DD）`。更早的 17 段当年确实没写日期，不追溯改——这类"历史不完美"用起始版本线划开，比事后补一堆假日期诚实；
3. 版本严格递减且无重复（两段撞号、顺序乱了都报）；
4. 同一 minor 内 patch 连号：这是真正抓"改了代码忘了写段"的那条。豁免表只放 `3.28.7`——这个号从未发布过，加一条就等于承认"这一版故意不做"；
5. 每段正文非空。

**反向验证（三次，都真红）：**

- 把 `3.29.68` 段撞成 `3.29.60` → 报"重复：3.29.60；顺序不对：3.29.60 → 3.29.67"，附带"缺段：3.29.61…3.29.68"；
- 去掉顶段标题里的日期 → 报"缺（YYYY-MM-DD）：3.29.70"；
- 在文件头塞一个只有标题的空段 → 报"空段：3.29.71"（同时顶部版本断言也红）。

三次都按原字节还原，`git diff` 确认与 HEAD 一致。

**回归**：`Test-Docs-Consistency` 76/76；零代码改动。

## V3.29.70 — 总 PRD 与两张流程图校准到现状（2026-12-10）

纯文档，不动一行代码。这三份文档一直停在"设计稿"口径，读者照它们理解产品会得到错的图景：

- **总 PRD**（`docs/PRD-V3.23.0-MEDIA-QUEUE.md`）状态还写着"待评审 / 未实现"，把单类型锁、WPF 七块界面、`Reports/<RunId>/` 报告包当现状；
- **`docs/GUIDED-FLOW.md`** 基线停在 V3.29.13，§9 的表标着"计划"，里面 `StyleCatalog.cs` 从未新建、`PreflightService.RunAsync` 实际叫 `Run`；
- **`docs/MIXED-BATCH-FLOW.md`** 说 §1 在 V3.29.0 之前仍有效，而它早就被 `GUIDED-FLOW` §2 取代。

**做了什么：**

1. 总 PRD 加 **§0 现状对照**（V3.29.69 逐条核对）：G-01…G-09 与 §5/§6/§7/§9/§11/§12/§14 每行标"已实现 / 部分实现 / 未实现 / 已作废"。**没做的直接写没做**——等待段重排、`CustomPerJob`、`ReportLocation` 三模式、`Reports/<RunId>/`、`jobs.csv`、`settings-snapshot.json`、Review Bundle、ETA 置信度，都在"没做"那一栏。正文各节保留原需求原文，只加"现状注"块，不偷改历史。
2. 总 PRD 状态改为**已实现（主链路）**，并在末尾说清楚：按它自己的发布判定，报告/复盘整块未做，所以是"主链路已实现、报告与复盘未实现"，不是"已验收"。
3. `GUIDED-FLOW` 头部补 V3.29.14 → V3.29.69 的增量（`--list` / `--stdin` / `fbe-queue-add.cmd`、已处理列表、日志目录与检索、包版本偏差检查），§8 CLI 决策流加上批量入口，§9 代码位置表按实际成员重写。
4. `MIXED-BATCH-FLOW` 标题与修订说明改成"V3.29.0 起已实现；§1 已作废"，§1 保留原图但明确标注"别照它判断今天的行为"，§4 时序把"F6 选混合"改成"预检卡确认"，§6 第一行同步。

**核对方式**：状态枚举、`OutputMode`、`MaxWorkers`、`OrderPolicy`、`PickGroup`、`PreflightService.Run`、`Modes.Load`、`AddSegmentsLocked`、`ApplyGroupOutcomeLocked` 等都在 V3.29.69 代码里逐项 grep 过；`run-summary` / `jobs.csv` / `ReviewBundle` / `settings-snapshot` / `DuplicatePolicy` 在队列代码里 0 命中，才敢写"未实现"。

**回归**：零代码改动，`Test-Docs-Consistency` 71/71（这三份文档不在 9.12 的现行文档白名单里，本轮也不新增断言）。

## V3.29.69 — 队列进度 stage 两头对账（2026-12-10）

队列界面判断"这个文件开始了/结束了/在等散热"，靠的是引擎写进 progress JSONL 里的 `stage` 字符串——纯字符串匹配，跨语言（PowerShell 写、C# 读）、跨进程。改个名，C# 不会编译报错，没有任何测试会红，界面只会永远停在"编码中"，或者永远显示"等待散热"。这是全仓最容易漂、也最没人管的一处契约。

**新检查 9.14（5 项）：**

1. 队列认领的 stage 必须都是引擎真会写的——认领集合从 `EngineRunner` 里对 `stage` 变量的等值比较里数出来（只数 `string.Equals(stage, "...")`，不把 `Program.cs` 的 CLI 动词、`History` 的状态串误算进来）；
2. 引擎写的每个 stage 必须被认领，或显式归进"通用进度阶段"白名单。白名单是明确记录，不是偷懒：`probe` / `encode` / `verify` / `publish` / `completed` / `cancelled` 这六个队列只按 `percent` 和 `source` 消费、不按名分支。往白名单加一个名字，等于承认"又有一个没人看的 stage"；
3. 写 `thermal-wait` 的引擎必须也写 `thermal-resume`——只 wait 不 resume，`segment.WaitingFor` 会永久挂着；
4. stage 命名小写连字符（`FileStart` 这种一眼看不出是 bug，但日志侧 grep 全废）；
5. 两头都数得出来（防呆：解析逻辑坏了不至于 0 个就算通过）。

当前实况：引擎三个（视频/图片/音频）写出 10 个 stage，队列认领 4 个（`file-start` / `file-done` / `thermal-wait` / `thermal-resume`），其余 6 个正好落在白名单里——两块拼起来刚好等于引擎那 10 个，没有剩下没人管的。

**反向验证（三次，都真红了）：**

- 把队列的 `thermal-resume` 改成 `thermal-resumed` → 报"队列在等、引擎从不写：thermal-resumed"，同时报"没人认：thermal-resume"；
- 往音频引擎塞一句 `Write-QueueProgress "warming" 0` → 报"没人认、也没进白名单：warming"；
- 把视频引擎的 `thermal-resume` 改成 `thermal-wake` → 报"只写 wait 不写 resume：Compress-Video.ps1"。

三次都按原字节还原，`git diff` 确认与 HEAD 一致。

**回归**：`Test-Docs-Consistency` 71/71；零改动引擎与队列代码（只加断言），`selftest` 235 / `--engines` 258 不受影响。

## V3.29.68 — 模式表进契约（2026-12-09）

模式是"数据"不是代码：改 `queue/modes.json` 就换了 profile、收益门槛、编码器与 AMF QP，不用动 C#。而用户是照 `docs/QUICKSTART.md` 那张"模式（预设）对照"敲的——此前只有电影 QP 一条被断言咬住（9.5），模式本身的增删、短名的改动全靠人盯。

**新检查 9.13（3 项）：**

1. `modes.json` 的 `id` 集合 ↔ QUICKSTART 模式对照的 id 列，双向一致：表里少一个（用户找不到那个模式）、多一个（敲了报错）都报红；
2. 每一行的短名 ↔ 该模式的 `aliases`，双向一致：少写 `电影`、或表里写了个 `modes.json` 里没有的别名，都报红；
3. `queue/README` 的 `--mode` 选项行必须列全所有模式（漏一个就等于文档里没有它）。

反向验证过：把 QUICKSTART 的 `mixed` 行删掉，当场报 `解析 6 行；表里缺 mixed`，按原字节还原。

**顺带说个坑。** 这轮改 CODE-MAP 时用双引号字符串拼文档片段，把 `$countedTests` 当成变量吃掉了，写成两个孤零零的反引号——是靠"反引号计数 + 逐段打印"发现的，已改回。写文档里的反引号代码片段，用 `[char]0x60` 拼或用单引号，别丢进双引号。

**回归**：`Test-Docs-Consistency` 66/66（新 3 项）；零代码与数据改动（`modes.json` 没动，只是开始对账），`selftest` 235 / `--engines` 258 不受影响。

## V3.29.67 — `TEST-COUNT` 覆盖从 9 个脚本扩到 17 个（2026-12-09）

"断言数"这条契约此前只钉了 9 个脚本（`Test-Thumbnail`、`Test-Manifest-Migration`、`Test-Resume-Fingerprint`、`Test-Media-Contract`、`Test-Queue-Machine-Interface`、`Test-Queue-History`、`Test-Manifest-Chain`、`Test-Publish-Bundle`、`Test-Repair-LegacyDirs`）。剩下 47 个脚本改了断言数、文档没跟上，没人会发现。

这一轮先收"离线、秒级、判定确定"的一批，8 个：

| 脚本 | 断言数 | `StaticReliable` |
|---|---|---|
| `Test-ConvertTo-UtcTicks.ps1` | 6 | 否（`Check` 写法，静态取不到） |
| `Test-Encoder-Fallback.ps1` | 22 | 否（断言在循环里，静态 4 行） |
| `Test-Estimate-Sampling.ps1` | 42 | 否（静态 32 行） |
| `Test-Image-Filename.ps1` | 10 | **是**（静态 10 行 = 运行 10 项） |
| `Test-NativeArgQuoting.ps1` | 6 | 否（静态 4 行） |
| `Test-Publish-Atomically.ps1` | 11 | 否（`Check` 写法） |
| `Test-RepairManifest-Roundtrip.ps1` | 11 | 否（`Check` 写法） |
| `Test-Search-Logs.ps1` | 10 | **是**（静态 10 行 = 运行 10 项） |

**数字是跑出来的，不是抄文档的。** 每个脚本都实跑一遍，按它自己的汇总行（`PASS 10 / FAIL 0（共 10 项）`）或断言调用数点数，再写进 `# TEST-COUNT`。这一步立刻抓到一个真漂移：`Test-RepairManifest-Roundtrip.ps1` 的 README 条目还停在"9 项断言"，实际 11 项（V3.29.36 加的两条孤儿临时文件用例没同步），已改成 11。

**`StaticReliable` 只给真可靠的两个。** 其余脚本的断言写在循环/分支里，静态行数本来就少于运行数；强行标 `$true` 只会逼后来的人写假数字。契约对它们只做"脚本标记 ↔ README/CODE-MAP 的 N 项"对账——两边一起改才会绿。

**没做完的部分。** 还剩 39 个脚本没进契约（多数需要 FFmpeg/libvips 或整批端到端，跑一轮成本高），后续按同样方式一批批收，不在这一版硬塞。

**回归**：`Test-Docs-Consistency` 63/63（新增 8 条计数对账）；8 个脚本改前改后各跑一遍，全部通过（`Test-ConvertTo-UtcTicks` 6/6、`Test-Encoder-Fallback` 22、`Test-Estimate-Sampling` 42、`Test-Image-Filename` 10/10、`Test-NativeArgQuoting` 6/6、`Test-Publish-Atomically` 11/11、`Test-RepairManifest-Roundtrip` 11/11、`Test-Search-Logs` 10/10）；零引擎/C# 改动。

## V3.29.66 — 引擎参数不许"加了没人知道"（2026-12-09）

参数契约一直只覆盖视频：§2 把 `Compress-Video.ps1` 与 CODE-MAP §6 双向对账、逐条查幽灵与漏项；`Compress-Image.ps1`（37 个参数）和 `Compress-Audio.ps1`（21 个）没有任何契约——给它们加一个参数、忘记写文档，全仓不会有一句提示。

**新检查 9.12（3 项）：三个引擎的每个参数，至少要在现行文档里出现过一次。**

- 现行文档 = `README.md`、`docs/USAGE.md`、`docs/CODE-MAP.md`、`docs/CLI-AND-TUI-USAGE.md`、`docs/QUICKSTART.md`、`queue/README.md`；`CHANGELOG`、`REVIEW-HISTORY` 与评审记录算历史快照，不算（否则随手一个旧条目就能让参数"算写过"）。
- 匹配认 `-Xxx` 与裸 `Xxx` 两种写法（文档里有的地方不带横线），但仍要求前后不是字母数字下划线，避免 `Pools` 命中 `X265Pools` 这种糊弄。
- 今天三者都是 0 缺失（视频 68 / 图片 37 / 音频 21 全都在文档里出现过），所以这条能直接立住、不夹带补文档的私货。
- 反向验证过：往 `Compress-Audio.ps1` 的 param 块塞一个 `[switch]$ProbeUndocumentedParam`，当场报 `没写：ProbeUndocumentedParam`；跑完按原字节还原（`git status` 只剩契约脚本一处改动）。

**这条检查管到哪、不管到哪。** 只保证"参数名被提过"，不保证"提得对"：参数的行为语义仍由 CODE-MAP §6 的落点表管，而那张表目前只写视频。图片/音频要不要也建落点表，得跟各自引擎一起审，不适合拿自动断言糊上去——所以这里只钉"提没提"这一层。

**回归**：`Test-Docs-Consistency` 55/55（新 3 项）；零代码改动（临时塞的探针参数已还原），`selftest` 235 / `--engines` 258 不受影响。

## V3.29.65 — 能数出来的数字改成数出来（2026-12-09）

上一版收尾时顺手写了一句"54 个 `Test-*.ps1` 全过"，改成 55——而磁盘上当时已经是 56。这种"数得出来却靠手写"的数是漂移的温床：加一个测试脚本要记着改五个地方，其中至少有一处没人看。

**新检查 9.11（2 项）：**

- `docs/ARCHITECTURE-V3.30.md` §6-D 必须写得出参测脚本总数（找不到就报错，而不是静默跳过）；
- 这个数必须等于仓库根目录 `Test-*.ps1` 的实数。反向验证过：把 56 改成 57，当场报"文档写 57，磁盘上是 56（加删 Test-*.ps1 要同步这句）"。

**同时修掉实数：** §6-D 的 55 → **56**（本轮之前就落后一位，是本轮新加的断言把它点出来的）。

**为什么只钉这一处。** 同类手写数字还有几处，但都有源头可查、且已被别的断言咬住：`selftest` 核心/含引擎项数来自 `SelfTest.cs` 的两个常量（9.1 对 QUICKSTART、8.1 对 `queue-selftest` 标记），文档一致性自身项数由 9.6 自计数、9.3/9.7 三处对账。§6-D 那一句是唯一"只能靠人数"的，所以给它一条从磁盘推导的断言。剩下的（`REVIEW-HISTORY` 里"48 个"这种）是历史快照，不该被钉住。

**回归**：`Test-Docs-Consistency` 52/52（新 2 项）；本轮零代码改动，`selftest` 235 / `--engines` 258 与引擎行为不受影响。

## V3.29.64 — R5 文档对齐收尾：脚本参数表进契约，抓到一个幽灵参数（2026-12-09）

§8 的文档对齐清单（5 条）此前已逐条闭环，但"文档里写的参数"一直没人管：`docs/CLI-AND-TUI-USAGE.md` 那张"脚本参数一览"是用户照抄的东西，改脚本时少改一行、多写一个参数，全仓没有任何断言会响。

**新检查 9.10：脚本参数表 ↔ 脚本 param 块。** 解出这张表里 `| \`X.ps1\` | \`-A -B\` |` 形式的行，逐脚本 AST 取 param 块，对账三件事：

- 表里的脚本必须在仓库里真实存在，且能解析出 param 块（纯 cmd 包装器不该出现在这张表里）；
- 表里写出的每个 `-参数` 必须是该脚本真实能传的（`[Alias]` 也算：`[Alias('LogDirectory')]$LogDir` 这种写法下用户写 `-LogDirectory` 确实能跑）；
- 这张表至少要能解出 10 行——格式一变（换列、去反引号）就静默变成"0 行、全部通过"，这条防呆让那种退化直接报红。

**当场抓到的一处：** `Run-NightBatch.ps1` 那行写着 `-ExitWithCode`，但这个包装脚本的 param 块里没有它——`-ExitWithCode` 只在 `Compress-Video.ps1` / `Compress-Image.ps1` / `Compress-Audio.ps1` / `Compress-AudioForUpload.ps1` / `Add-VideoThumbnail.ps1` 上。照着表敲 `.\Run-NightBatch.ps1 -ExitWithCode` 会直接"参数无法识别"。已从表里删掉，并在表下补一句：包装脚本没有这个开关，退出码一律按批次结果给（见上文退出码表）。

**只查单向。** 这张表刻意只列常用参数（`Compress-Video.ps1` 的真实参数有 50 个、表里列 22 个），所以"没列到"不算错，只有"写出来但传不了"才是错。要全量表请去 README 的参数表。

**回归**：`Test-Docs-Consistency` 50/50（新 3 项：能解析出行 / 每个脚本都在且有 param 块 / 写出的每个参数都能真传）；`selftest` 235、`--engines` 258 不动（本轮无代码改动）。

## V3.29.63 — R3/§4.5 收尾：补写工具跟上清单读取链（2026-12-09）

清单读取链从 V3.29.53 起就是"主目录 → 历史主目录 → 产物旁 sidecar"，引擎按 `Get-ManifestChain` 认历史目录里的清单；而 `Repair-ResumeManifest.ps1` 只扫 `-Path` 给的目录。这两件事各做各的时候看不出来，合在一起就是个说不通的状态：用户换过一次清单主目录（或搬过机器），旧目录里那批清单**引擎认、工具看不见**——最需要补指纹的那些，恰好补不到。

**`-FollowLegacyDirs`。** `-Path` 指到清单主目录时，工具顺带读该目录下的 `.legacy-dirs.txt`（队列每次启动按快照重写：一行一个绝对路径、UTF-8 无 BOM、只增不减；见 `ManifestPaths.WriteLegacyList`），把历史主目录里的清单也扫进来：

- **继续往下跟链**：旧主目录自己也留着一份列表，就说明改过两次目录，跟着走到底；`visited` 集合防环，不设深度上限。
- **去重**：按绝对路径比对（大小写不敏感、去掉尾随分隔符），列表里写自身目录、大小写变体、重复行都不会让同一份清单被补写两次。
- **脏条目不致命**：空行与 `#` 注释跳过；列到的目录不存在（删了、盘没挂上、路径写错）只 `Write-Warning`，其余照常做。
- **默认关闭**：不加开关时入口逻辑与之前逐字等价——`Test-RepairManifest-Roundtrip.ps1` 的 9 项原样通过，老用法不受影响。

顺带补一句口径：跟链只影响"扫哪些目录"，不改变每条清单的补写前提（源大小 + mtime + 产物大小 + 清单版本四项全对才写），也不改变"迁移工具只复制不删除"的边界——历史目录里的清单被补写后仍在原处，引擎照旧读得到。

**回归**：新增 `Test-Repair-LegacyDirs.ps1`（13 项，`# TEST-COUNT: 13`，已注册进 `Test-Docs-Consistency` 的 `$countedTests`，`StaticReliable=$true`）：不加开关只扫主目录 → 加开关后链上三份都进报告且控制台报出跟随 2 个目录 → `-WhatIf` 一份不改（历史清单字节逐字比对）→ 实跑三份都 `ADOPTED` 且历史目录里的清单补上 `sourceSha256` / `fingerprintMode=hash` / `fingerprintBackfilledUtc` 并留 `.bak` → 去重（自身目录、大小写变体、尾随分隔符、重复行、空行、注释）仍只处理三份 → 目录不存在只告警、退出码 0 → `-Path` 传单个清单文件时开关不起作用。反向验证过：把跟链那行短路成 `$false -and`，9 项当场报红。

**其余回归**：`selftest` 235、`--engines` 258、`Test-Docs-Consistency` 47/47、`Test-RepairManifest-Roundtrip` 9、`Test-Repair-LegacyDirs` 13，其余既往脚本不动。

## V3.29.62 — R5 第一项：设置块拆 partial，默认值同步去手写（2026-12-09）

ARCHITECTURE §4.2 第二行的触发时机写的是"设置项再增加、需要单独测这段时"。这一版就是那个时机：`UpdateDefaults` 里手写的二十多行字段同步**已经漏了四个**。

**拆。** `QueueService.Settings.cs` 收走 `ManifestDirectory`、`SetManifestDirectory`、`TrySetLogDirectory`、`UpdateDefaults`、`RestoreDefaults`，主文件 1492 → 1350 行。拆文件不拆语义：状态字段与 `_gate` 仍在同一个类型上，方法签名与调用点零改动；这三个方法各自的坑（换目录要先探针、改默认值要照顾未开跑批次、还原默认值又**不能**碰批次）现在都在一个文件里，不用在 1300 行里翻。

**手写同步漏了四个字段。** 原来 `UpdateDefaults` 逐行 `settings.X = _snapshot.Defaults.X` 抄一遍，抄了 24 个属性，漏掉 `VideoCoverPolicy`、`VideoLowGainRetries`、`AudioFallback`、`Recursive`。后果不是报错，而是"F10 里把封面策略从保留改成嵌入、按 F5 跑出来还是保留"——界面上没有任何地方显示这个差异。改成 `BatchSettings.CopyFrom`（反射按属性表搬），加字段自动跟随。

三个例外仍由调用方显式处理，没有塞进 `CopyFrom`：

- 输出方式为空（刚换过模式、还没重新选）时不许覆盖批次的 `OutputMode` / `OutputRoot`，否则"换模式"会变成"正在排队的批次输出位置丢了"；
- `MirrorRoot` 按该批次自己的输入重算，从默认值搬空串会毁掉镜像布局（同一文件重跑落到别处，产生第二份产物）；
- 批次里一旦有终态段，整批冻结——那些参数早就进了引擎命令行。

**自检 +4 项**（`设置同步`，核心 231 → 235、含引擎 254 → 258）：

1. 把默认值的**每个**属性都改成探测值，再调一次空的 `UpdateDefaults`，逐属性比对当前批次——以后新增设置项忘了同步，用例直接点名（反向验证过：在 `CopyFrom` 里跳过 `VideoCoverPolicy`，报 `没跟上：VideoCoverPolicy`）；
2. 输出方式改成"未选"时，批次原有的 `OutputMode` / `OutputRoot` 不变；
3. `OutputRoots` 是两份：改批次那一份不会漏回默认值；
4. 批次里出现终态段后，默认值再改也不动它。

**回归**：`selftest` 235、`--engines` 258、`Test-Docs-Consistency` 46/46、`Test-Queue-Machine-Interface` 38、`Test-Queue-History`、`Test-Publish-Bundle` 17、`Test-Log-Directory` 47、`Test-Manifest-Chain` 60、`Test-Media-Contract` 67、`Test-Audio-Encode` 25、`Test-Image-Source-Output` 27、`Test-Video-Source-Output`、`Test-Engine-Contract` 42。

## V3.29.61 — R4 发布项：`Publish-Queue.ps1 -Bundle`，解压即用（2026-12-09）

§4.8 的发布设计一直停在纸面：队列发布出来只是"一个目录 + 一个指回仓库的 `fbe-repo.txt`"，拿到别的机器上必须再拷一份引擎仓库，或者设 `FBE_REPO`、敲 `--repo`。R4 的出口条件（§6-D）写的是"干净机器解压后 `selftest --engines` 通过"，这一版把这条打通。

**`-Bundle`：引擎随包。** `Publish-Queue.ps1` 在组装阶段多建 `<staging>\engine\`，拷入三引擎、`lib\Fbe.Common.ps1`、`profiles.json`、`image-profiles.json`、`VERSION.txt`（路径形状与仓库一致，引擎靠相对位置点源公共库；`Program.IsRepoRoot` 只认"有 `Compress-Video.ps1` 且有 `lib\Fbe.Common.ps1`"，少一份都不算合法仓库）。`publish-info.txt` 记 `bundle: true`，并给每个随包文件写一行 `sha256 <相对路径> = <哈希>`——包被谁改过一眼可见。

**解析顺序补一格。** `Program.ResolveRepoRoot` 增加 `<exe>\engine` 探测，顺序为 `--repo` / `FBE_REPO` > 从 exe 目录逐级上溯 > `fbe-repo.txt` > `<exe>\engine` > 当前目录。放在指针之后是有意的：本机装了指针就听指针的，开发时不会莫名跑起包里那份旧引擎；解压到别的机器上只有 `engine\`，自然落到它。

**两个立刻被自己抓到的问题。**

1. `-Bundle` 安装时目标目录若残留上一版非随包安装的 `fbe-repo.txt`，因为指针优先，随包引擎**永远不生效**——引擎还是开发仓库那一份，"解压到别的机器"的绿灯毫无意义。所以带 `-Bundle` 不写指针，并显式清掉旧的（`publish-info.txt` 里也没有别的本机路径了，只有 `engine-repo:` 这个元数据字段）。
2. 第一次真打包，安装后自检立刻 1 项红：`SelfTest` 里 `fbe-queue-add.cmd` 那条用例按"仓库根"找脚本，而随包安装的仓库根现在是 `engine\`，里面只放引擎。改成先看 `AppContext.BaseDirectory`（安装目录里这个 `.cmd` 就在 exe 旁边）、再退回仓库根——开发时仍然从仓库根取。

**安装后自检也管引擎。** 装好之后除了 `selftest`，`-Bundle` 且本机有 `ffmpeg` / `vips.exe` 时再跑一次 `selftest --engines`（刻意不传 `--repo`，要验的就是"它自己找得到"），项数从 `SelfTest.cs` 的 `EngineCheckCount` 读；`Assert-SelfTestLog` 因此加了"期望项数"参数（默认仍是 `CoreCheckCount`），SKIP 照旧允许、FAIL 照旧必须为 0。目标机没装 FFmpeg 时打一条 warning 跳过，不把"工具没装"算成"包坏了"。

**新回归**（`Test-Publish-Bundle.ps1`，17 项）：临时目录里真发一遍 `-Bundle -Zip`，验 `engine\` 七个文件齐、`publish-info.txt` 的哈希逐条对得上、指针不写且旧指针被清、`fbe-queue-add.cmd` 只在 exe 旁边；再把 zip 解到临时目录、清空 `FBE_REPO`、cwd 挪到仓库外跑 `selftest --engines`，必须 0 FAIL 且 PASS+SKIP = 254；负例把 `engine` 挪走，必须非 0 退出并说"找不到引擎脚本目录"（否则这个绿灯毫无意义）；最后验不带 `-Bundle` 的老行为不变（写指针、不建 `engine\`、`bundle: false` 且没有哈希行）。发布自身用 `-SkipTests` 跳过内置自检，避免重复跑同一批断言。

**回归**：`Test-Publish-Bundle` 17/17、`selftest` 231 / `--engines` 254（本机 0 SKIP）、`Test-Log-Directory` 47、`Test-Manifest-Chain` 60、`Test-Media-Contract` 67、`Test-Audio-Encode` 25、`Test-Image-Source-Output` 27、`Test-Video-Source-Output`、`Test-Engine-Contract` 42、`Test-Queue-Machine-Interface` 38、`Test-Docs-Consistency` 46/46（新增 `Test-Publish-Bundle.ps1` 的 `# TEST-COUNT: 17` 进计数契约）。

## V3.29.60 — R3 验收第 2 项：日志目录降级时清单仍走主目录（2026-12-09）

§6-A 第 4 条"默认日志目录不可写导致回落：清单仍读写主目录"一直只有"降级能跑完"的用例，没有"清单没跟着搬走"的用例。补这条用例时先撞出两个真缺陷——也就是说，**在这之前视频和音频的降级分支根本救不了场**。

**视频**：降级发生在脚本第 490 行附近，而 `Write-Log` 定义在第 543 行。降级分支里直接调 `Write-Log` 写那条"已退到临时目录"，PowerShell 报 `Write-Log 不是 cmdlet`，整批以 exit 1 结束——日志目录一不可写，这批文件就一个都压不出来。改成先记 `$script:LogDirFallbackPending`，等 `Write-Log` 定义之后再补一条 WARN + `log-dir-fallback` 事件（与图片引擎的 `mutex-abandoned-adopted` 同一个套路）。顺带补 `$script:LogDirFallbackPending = $false` 的初始化：StrictMode 下读未定义变量会直接抛。

**音频**：降级分支用 `New-Item -ItemType Directory -Force`。父级是个文件时它**既不抛错也不建目录**（实测：无异常、无返回、`Test-Path` 为假），于是降级永远不触发，`$LogDir` 还是那个坏路径，直到写 `events-*.jsonl` 才炸在 `Add-Content` 上。改成 `[IO.Directory]::CreateDirectory` + `Test-Path` 核验，建不出来才走降级。

**图片**：之前降级只打一行 `Write-Host`，事件流里没有落点，`docs/TROUBLESHOOTING.md` 却写着"三引擎都写 `log-dir-fallback`"。改成同样延后到 `Write-Log` 定义之后补记，控制台/日志/事件三处一致。

**新用例**（`Test-Log-Directory.ps1` 20 → 47 项，三引擎各 9 项）：把 `-LogDirectory` 指到"父级是文件"的路径（`CreateDirectory` 必失败，且不需要 ACL/管理员权限）+ 显式 `-ManifestDirectory`，断言：批次 `exit=0`、产物照常产出、日志确实进了 `%TEMP%` 的降级目录、降级目录里有 `log-dir-fallback` 事件、**降级目录里没有任何清单**、清单在主目录里有且只有 1 份；再跑第二遍（日志仍不可写）必须 `SKIPPED_EXISTS`、产物字节不变、主目录不补写第二份清单——这条正是"清单跟着日志搬走"会挂掉的地方。

**回归**：`Test-Log-Directory` 47/47（修之前 15 项红）、`Test-Media-Contract`、`Test-Manifest-Chain` 60、`Test-Audio-Encode` 25、`Test-Image-Source-Output` 27、`Test-Video-Source-Output`、`Test-Engine-Contract` 42、`Test-Queue-Machine-Interface` 38、`selftest` 231 / `--engines` 254、`Test-Docs-Consistency` 45/45。

## V3.29.59 — R3 验收第 1 项：清单冲突按未托管（2026-12-09）

§4.5 最后一句"两份旧清单互相矛盾 → 按未托管处理"之前只有文档，没有代码。读取链有主目录、历史主目录、产物旁三层，用户的清单目录换过几次、机器搬过之后，同一个产物可能在三层里各留一份副本；这几份副本如果指向不同的压制（上次压坏的一半、另一份源的记录、手改过的清单），拿其中任意一份去判"可以复用"就是拿错依据。

**做法：读取链收成一份实现。** `lib\Fbe.Common.ps1` 新增 `Get-ManifestChain`，三引擎的 `Get-ExistingManifestPath` / `Get-ExistingAudioManifestPath` 从"自己按顺序找第一份"改成调用它。规则：

- 主目录里有清单 → 直接用，副本再多也不看（主目录优先）；
- 主目录没有、历史目录与旁车只有一份 → 用那一份（V3.29.53 的语义不变）；
- 有多份 → 两两比对**判据字段**（`outputBytes` / `sourceBytes` / `sourceSha256` / `sourceLastWriteUtcTicks` / `fingerprintMode` / `encoderParamHash` / `profile` / `encoder` / `crf` / `preset` / `targetFormat` / `quality` / 输出宽高与时长）。这里刻意排除 `completedAt` / `jobId` / `kitVersion`：它们一变整份就不同，同一份清单的两个副本会被冤枉成矛盾。只比两边都有的字段（旧版清单缺字段很常见），一个共同字段都没有也算矛盾——那等于没有任何证据说明是同一份产物。

矛盾时 `State=conflict`，返回一个**不存在的规范路径**，调用方自然落到原来的"目标存在但没清单"分支（`SKIPPED_UNTRACKED_EXISTING`）：不给 `-Overwrite` 也不给 `-ReplaceUntracked` 时一律不覆盖，出路与以前一致（只删这一个产物后重跑，或显式 `-ReplaceUntracked`）。三引擎各在自己的无主分支前加一条说明，并记 `file-skip-manifest-conflict` 事件，`detail` 里写着差在哪个字段、哪两份文件。

**回归。** `Test-Manifest-Chain.ps1` 24 → 60 项：每个引擎增加三步——两份副本矛盾（改一个判据字段）→ 必须 `SKIPPED_UNTRACKED_EXISTING`、不能判成可复用、必须留下冲突事件、产物字节不变；两份副本逐字一致 → 仍要 `SKIPPED_EXISTS`（防止把正常情况误判成冲突）；主目录里放一份 → `SKIPPED_EXISTS` 且不报冲突（主目录优先）。顺手把测试里写死的 `-VipsPath` 改成按 `vips.exe` 实际位置推导。其余回归：`Test-Audio-Encode` 25、`Test-Image-Source-Output` 27、`Test-Video-Source-Output`、`Test-Engine-Contract` 42、`Test-Queue-Machine-Interface` 38、`selftest` 231 / `--engines` 254、`Test-Docs-Consistency` 45/45（新增 `Test-Manifest-Chain.ps1` 的 `# TEST-COUNT: 60` 进计数契约）。

**过程中抓到的两个真问题**：音频引擎的日志入口不叫 `Write-Log`（它只有 `Write-Event` + 报告 CSV），第一版冲突分支直接把它写成 `FAILED：The term 'Write-Log' is not recognized`——测试立刻点名，改成 `Write-Event` + 一行黄色控制台提示。另一个是"冲突事件按文件修改时间判"不成立：事件是按追加写进同一个 `events-*.jsonl` 的，文件时间是新的，里面的冲突行却是上一步的；改成比对条数基线。

**顺带修掉一条与删除语义绑定的自检**：`包版本 :: 读不到版本` 原来靠 `File.Delete(VERSION.txt)` 造场景，在"删除被虚拟化的受管环境"里会变成假失败（`File.Delete` 不抛错、文件仍在，于是读到的还是 4.0.0）。改成另建一个空仓库目录，不依赖删除；自检项数仍是 231 / 254。

**未做**：R3 另一个验收（默认日志目录不可写时回落到主目录）仍未做（V3.29.60 已补）；`Repair-ResumeManifest.ps1` 还不会扫历史目录（V3.29.63 已补 `-FollowLegacyDirs`）。

## V3.29.58 — §4.4 另一半：`QueueService` 按职责拆 partial + 克隆覆盖自检（2026-12-09）

入口层（`--list` / `--stdin` / 发送到）做完之后，§4.4 只剩"入队这条车道自己还压在一个 1900 行的类里"。ARCHITECTURE §4.2 早就定了做法：**不拆程序集、不拆类型，只按职责拆 partial，每次拆一块**。

**拆出 `QueueService.Intake.cs`**：`Add`、`ApplyAddLocked`（建批、混合确认、类型筛选）、`ApplyMirrorRootLocked`（划镜像根）、`KnownPaths` / `KnownPathsLocked`，以及四段给用户看的文案（`DescribeRejectedKinds` / `RejectTail` / `BuildNoCandidateMessage` / `ReasonLabel`）。`QueueService` 主文件 1941 → 1492 行，类声明加 `partial`。**只拆文件不拆语义**：状态还在原来那批字段里，锁还是同一把 `_gate`，"扫描在锁外、`ApplyAddLocked` 在锁内"的顺序没变，所有调用点一行没改。

**反射自检（§4.2 要求的第二句）**：`Segment` / `BatchSettings` / `Batch` 的每个可写属性先改成"肯定不是默认值"的探测值，再克隆，然后逐属性比对；列表、字典、嵌套设置、`List<Segment>` 都按内容比并额外交代"必须是新对象而不是共用引用"。注释里写了三遍"新增字段必须补 Clone"，靠人记不住——漏一个不会报错，只在界面上显示默认值。

反向验证过这套断言不是摆设：把 `Segment.Clone` 里 `CancelRequestedUtc = CancelRequestedUtc` 删掉，自检立刻红成 `Segment.CancelRequestedUtc：一边是 null（原 2020/1/2 3:04:05 / 副本 null）`，恢复后回绿。

**另外两条**：

- 拆完 `Add` / `ApplyAddLocked` / `KnownPathsLocked` 仍在同一个 `QueueService` 类型上（partial 合并后是一个类型），程序集里没有另立的 `Intake` 类型——防止下次"拆分"顺手把状态掰成两半。
- 每个 `RejectReason` 都有中文文案。这条当场抓到一个：`OutputRootLocked`（文件不在批次锁定的镜像根下）一直没有映射，会以英文枚举名出现在"没有可入队的文件"里。补文案后 10 个理由全覆盖。

**回归。** `SelfTest` 226→231（+5：Intake 类型边界、拒绝理由文案、三个 Clone 覆盖）、`--engines` 249→254、`Test-Docs-Consistency.ps1` 44/44；`selftest` 全绿即等于入队路径（建批 / 追加 / 混合 / 类型锁 / 镜像根 / 去重）行为未变。

**未做**：多选时"一次启动带全部路径还是逐个启动"仍未实测；§4.2 的 `Settings.cs` / `Dispatch.cs` 两块按表继续等触发时机；R3 的两个验收（清单矛盾按未托管、日志目录不可写回落）与 R4 的 `Publish-Queue.ps1 -Bundle` 仍在队列里。

## V3.29.57 — §4.4 入口层：`--list` / `--stdin` / `fbe-queue-add.cmd`（2026-12-09）

V3.29.56 之后剩下的 §4.4 是"怎么把一大批路径交给队列"。以前只能写在命令行上：Everything 里选 500 个文件再"复制完整路径"，粘进命令行就撞 CreateProcess 的 32767 字符上限；"发送到"菜单更是要用户自己把 exe 拖进去当程序用。

**`--list <文件>`**：每行一个路径（UTF-8，BOM 可有可无），空行与 `#` 开头的行跳过——手写清单时可以写注释。跟位置参数等价，能和 `add` / 模式名 / `-y` / `--here` 混用。

**`--stdin`**：同一个读取口径，改从标准输入读，`dir /b *.mkv | fbe-queue add --stdin --here` 这种管道直接可用。两个开关都能出现在任意位置，且与位置参数合并后统一走原有的命令判定（`fbe-queue --list l.txt` 会带着这些路径进 TUI，而不是开一个空面板）。

**带空白路径的保护**：清单是"一行一条完整路径"，但下游每条通道（add / preflight / TUI 首发）都会先过 `MediaKinds.SplitInputLine` —— 那一层为了处理"拖进来一串文件"还要按空格拆。实测 `D:\in\不存在 的 文件.mkv` 会被拆成 3 条不存在的路径（提示"路径不存在 3 个"，例：不存在）。现在清单来源的路径在合并时先补引号（`Program.QuoteListPath`），整段穿过后面的拆分层；自检按"拆完之后与原始行逐字相等"断言，不只看条数。

**`fbe-queue-add.cmd`**（仓库根）：给 `shell:sendto` 用的薄包装。与 `fbe-queue.exe` 同级时直接调它，在仓库里则退回 `queue\src\Fbe.Tui\bin\Release\net10.0\fbe-queue.exe`（方便本机试）；无参数时打印用法并退出 2，而不是拉起一个等输入的 TUI（从"发送到"里误点会看着像卡住）；退出码原样透传，计划任务和脚本照旧按 0/1/2 判断。文件存 UTF-8 无 BOM + CRLF（cmd.exe 对 BOM 不友好），开头 `chcp 65001` 让中文提示不乱码。

**帮助文本**：补 `--list` / `--stdin` 两行；顺手删掉 `--manifest-dir` 那句"有实例在跑时不能改"——V3.29.56 起它能跟着信封过去，在车道里切。

**回归。** `SelfTest` 221→226（+5：`--list` 读法与中国路径还原、`--stdin` 同一口径、5000 路径不截断、文件不存在时退出 2 并点名、cmd 无参数退出 2）、`--engines` 244→249、`Test-Docs-Consistency.ps1` 44/44。手测：`add --list` 指向真实清单时"路径不存在 1 个"（以前是 3 个），`--stdin` 管道同样入队。

**未做**：§4.4 的另一半 `QueueService.Intake` 拆分（入队判定的扫描/去重/建段还在一个方法里）。

## V3.29.56 — R2：IPC v1 信封与服务端并发（2026-12-09）

V3.29.19 定了"结构化请求 + 结构化回执 + 退出码"，但管道没有协议版本、没有操作名，连接是串行的：一次大目录扫描就能让后续所有 `add` 连不上；CLI 与 TUI 只能假设对面就是这一版；`--manifest-dir` 因为要改队列自己的状态，干脆被排除在管道之外。

**信封（`queue/src/Fbe.Tui/PipeProtocol.cs`）**：请求 `{"v":1,"id":"…","op":"add|hello|status","request":{…}}`，回执 `{"v":1,"id":"…","op":"…","ok":true,"code":"accepted|partial|rejected|busy|bad-request|version-unsupported",…}`。

- `hello` 回协议版本与两边包版本（`queueVersion` / `engineVersion` / `packLevel`）——顺带兑现了 §4.6 剩下的"hello 回包带两个版本值"。
- `status` 回暂停、类型锁、批次计数与正在跑的段；`fbe-queue status` 有实例在跑时先问它一句，再照旧打快照表。
- **旧格式兼容**：没有 `v` 的请求按 V3.29.55 及更早的语义处理并回**旧结构**——旧 CLI 连新 TUI 不会把成功读成失败；新 CLI 连旧 TUI 时把旧回执翻成同一形态。未知 `v` 回 `version-unsupported`，不猜语义。

**服务端并发**：4 个并行监听实例，`add` 走一条 `SemaphoreSlim(1)` 串行车道（挂起上限 16，超出回 `busy`，退出码 2），每连接 5 秒读超时，单行 1 MiB 上限，Windows 上仍 `CurrentUserOnly`。以前是单实例 + 同步处理。

**`--manifest-dir` 解除限制**：现在跟着信封过去，服务端在车道里 `SetManifestDirectory` 再入队。以前"给了它就不转发、改为抢锁"，有实例在跑时会直接拒绝，用户只能先关 TUI。

**回归。** `SelfTest` 221（+7）：hello / status / 未知版本 / 未知 op / 旧格式回旧结构 / `--manifest-dir` 经服务端生效 / 真管道上 hello + 两个并发 add 都拿到回执（4 实例 + 车道）。`--engines` 244。原有的通道用例（信封透传全部参数、连接后不发 5 秒断开、单行超限、服务端先应用参数再入队）随之改成按信封断言。

**未做**：§4.4 的 `add --list` / `--stdin` 与 `fbe-queue-add.cmd`、`Intake` 拆分；"扫描大目录期间第二个客户端排队"只有单车道并发证据，没有构造大目录扫描。这些做完才谈 3.30.0。

## V3.29.55 — R3：队列包与引擎包的版本偏差检查（2026-12-09）

R3 的第三件，§4.6 的另一半。队列与引擎现在能分开发布，但"哪一边换了代"以前没人看：队列 V3.29 的 exe 配 V4 的引擎脚本也能起，引擎删了参数、改了结果字段，队列只会得到一堆对不上号的失败，或者更糟——安静地少读一段。

**新 `PackVersion`（`queue/src/Fbe.Queue.Core/PackVersion.cs`）**：读 `<仓库>\VERSION.txt` 的 `Package version: x.y.z`，与队列的 `AppVersion` 比，四档：

- 主次版本都同 → **Ok**（补丁号不同也算同代：同一代的补丁不改机器接口）。
- 次版本不同 → **Warn**：照跑，但 TUI 状态行尾、CLI 的 stderr、预检的 `Warnings` 各说一句。
- 主版本不同 → **Block**：拒绝派发。卡点在 `EngineRunner.RunAsync` 起进程之前（TUI / CLI / 无人值守同一处），`Main` 另对非只读命令直接退出 2，预检把它当 `Blocking`。
- 读不到（`VERSION.txt` 缺失、队列是 dev 构建）→ **Unknown**：不阻断，但明说"没比对成"——不能静默当成同代。

被拒的段走 `EngineOutcome.DispatchRefused`，报的是"队列包 Vx 与引擎包 Vy 主版本不同：拒绝派发……"，而不是含糊的"result.json 缺失"：这种情况下进程根本没起，没有作业日志可翻。

**回归。** `SelfTest` 214（+5）：四档判定各一项（同代补丁不同 / 次版本 Warn / 主版本 Block 且原因点名两边 / 读不到 Unknown），加一项"主版本不同时段在起进程之前就被拒"——用假引擎验 marker 文件没出现，证明真的没派发。`--engines` 237。

**未做**：`hello` 回包带这两个版本值——`hello` 属于 R2 的 IPC 信封，随 R2 一起做。

## V3.29.54 — R3：引擎契约头（schemaVersion / engine）与读取层（2026-12-09）

R3 的第二件：把"这份结果是哪个引擎、按哪版字段口径给的"写进文件，队列读的时候能判。以前 progress 与 result 都是无版本的自由 JSON——队列只能假设对面就是它认识的那一版；引擎删字段或换语义时，队列会把"没有字段"读成"值就是空"，然后安静地记成 SUCCESS 或一个空状态。

**引擎侧**：三个引擎的 `Write-QueueProgress`（每行）与 `Write-QueueResult`（顶层）都写 `schemaVersion: 1` 与 `engine: video|audio|image`。加字段不改版本，删字段/改语义才 +1。注意这与清单里的 `schemaVersion`（视频是 3.8）不是一回事。

**队列侧**（新 `EngineContract`，`queue/src/Fbe.Queue.Core/EngineContract.cs`）：

- 缺 `schemaVersion` → 按 v0 兼容并记 `contract-legacy` 事件。V3.29.53 及更早的引擎一个字段都没有，队列升级当天不能把它们的每一批判失败。
- 主版本高于本程序 → 这一段的结果**不入账**：判失败、原因写成"引擎契约 schemaVersion=N 高于本程序支持的 1"，并记 `engine-contract-rejected`。
- `engine` 与组内媒体类型对不上 → 同样不入账（脚本选错或结果文件被换过）。
- 判定点在 `EngineRunner.RunAsync` 收尾读 result 之后、`QueueService.ApplyGroupOutcomeLocked` / `ApplyOutcomeLocked` 落地之前；不兼容时**即使 `files[]` 写着 SUCCESS 也不采信**，整组判失败。

**回归。**

- `SelfTest` 新增 7 项（核心 202→209，含引擎 224→232）：当前版入账 / 缺字段按 legacy / 版本过高拒绝且原因带两边版本 / engine 不匹配 / 契约不兼容时 SUCCESS 不被采信 / legacy 段照常完成 / **注入 `schemaVersion=99` 的真实派发链**（假引擎写文件 → `EngineRunner` 读 → 段落 Failed + 事件留痕）。
- `--engines` 新增 1 项：真实音频批次的每份 result 与每条 progress 都带 `schemaVersion=1` / `engine=audio`（result 4 份、progress 32 行，逐行检查）。
- 新增 `Test-Engine-Contract.ps1`：三个引擎各跑三遍（成功 / 跳过 / 坏输入），从引擎自己写出的文件读字段——跳过与失败路径也必须带契约头，否则"续跑复用"和"失败原因"会被队列当成旧引擎或又套一层失败。

**仍未做。** 版本偏差检查（`VERSION.txt` 与队列包版本：次版本不同只警告、主版本不同拒绝派发）与 `hello` 回包带这两个值——同一节 §4.6 的另一半，留到 V3.29.55。取消路径（退出码 90）的契约头由 `SelfTest` E4 的取消用例间接覆盖，`Test-Engine-Contract.ps1` 里没有单独跑。

## V3.29.53 — R3：清单读取链第 2 层（历史主目录）（2026-12-09）

§4.5 一直写着"读取链有三层"，但中间那层只有设计没有代码：快照里只存当前主目录。后果不是理论问题——换机器、搬盘、换一次清单目录，旧位置里的清单就谁都读不到，整批已在的产物被判 `SKIPPED_UNTRACKED_EXISTING`，日志上看起来像"这些文件不是本工具做的"。

**现在的读法**：主目录 → 历史主目录 → 产物旁 sidecar（写仍只写主目录）。

- `QueueSnapshot.LegacyManifestDirectories`：主目录每换一次就把旧值追加进去，只增不减、去重、不含当前主目录；`QueueService.SetManifestDirectory` 与启动时的解析共用这条规则。
- 队列每次启动把列表写成 `<主目录>\.legacy-dirs.txt`（一行一个绝对路径，UTF-8 无 BOM）；列表为空就删掉这份文件。引擎**只读**它，不写、不搬、不删任何旧清单（§4.5"迁移工具不删除"那条保持一致）。
- 三个引擎的读取顺序统一，命名规则收进 `lib\Fbe.Common.ps1` 的 `Get-CentralManifestFilePath`（与 `Format-ManifestNamePart` 相邻，三个引擎同一份实现）：`Get-Existing*ManifestPath` 现在只剩"按顺序试"。

**改主目录的入口**：`--manifest-dir <目录>`。`add`、`video|audio|image`、以及 TUI 启动都认；`add` 在有实例在跑时直接拒绝——它改的是队列自己的状态，不塞进管道请求（那是 R2 的 IPC 信封）。目标目录不可写时在入队前退出 2。

**回归。**

- `SelfTest` 新增 1 项：换主目录后旧值进历史链、写成 `.legacy-dirs.txt`、重复启动不重复追加、当前主目录不进列表（核心 201→202、含引擎 223→224）。
- 新增 `Test-Manifest-Chain.ps1`（24 项）：三个引擎各跑三遍——旧主目录压一次 → 换新主目录并把旧目录写进历史链（必须 `SKIPPED_EXISTS`、产物字节不变、新目录不补写清单）→ 换成没有历史链的空目录（必须回到 `SKIPPED_UNTRACKED_EXISTING`，证明前一步读到的是历史链本身）。
- `Test-Video-Source-Output.ps1` 追加同一条链路（含"无历史链的空目录"对照）。

**仍未做。** 两处旧清单互相矛盾时"按未托管处理"（§4.5 冲突规则）还没有专门用例（V3.29.59 已补）；`Repair-ResumeManifest.ps1` 也不扫历史目录——两者等 R3 的契约读取层一起做（前者 V3.29.59、后者 V3.29.63 已补）。

## V3.29.52 — `-VipsPath` 接受安装根；方案文档回到现状（2026-12-09）

由一致性检验带出来的两处：一处是活文档的口径落后于代码，一处是"用户给的路径形状"与实现的假设不一致。

**修：`-VipsPath` 给安装根会等到派发才炸。**

- 官方 Windows 包解压出来是 `<根>\bin\vips.exe`，人给的往往是 `<根>`（例如 `D:\Tools\vips`）。旧实现只认 `vips.exe` 的完整路径或它所在目录，拿到安装根就抛"找不到 vips.exe"——在 TUI 设置页填了这个路径、或计划任务里固定这个参数时，整批图片零产出而视频/音频照跑，很容易被当成"今天没有要压的图"。
- 现在给容器目录时先找 `<目录>\vips.exe`，没有再向内找一层 `bin\vips.exe`，与 `$env:VIPS_HOME` 的既有解析口径一致；`vips.exe` 与 `vipsheader.exe` 仍必须同目录、版本一致。`Test-Image-Environment.ps1` 里同一段解析同步改，文档里的复现命令与非它入口行为不再分叉。

**文档：`docs/ARCHITECTURE-V3.30.md` 三处口径订正。**

- §4.5 的"图片待补：发布后删产物旁旧 sidecar"是过期的——V3.29.24 已做（`Compress-Image.ps1:2167-2181`），三引擎同口径；同节"音频先补回退（P1-1）"标为 V3.29.21 完成。
- §6-D 引用的既有回归计数（核心 176 / 引擎 195 / 契约 38 / 49 个测试脚本）改为现状 201 / 223 / 44 / 52，并把"49"这种手写数字的来源指明为脚本自计。
- 仍开着的只有 R3 的清单读取链第 2 层（`LegacyManifestDirectories`）与 §6-A 的 3/4/6 三条验收，这一节不动。

验证：`Test-Image-Environment.ps1 -VipsPath D:\Tools\vips` 28 PASS / 1 WARN / 0 FAIL（WARN 是单线程收益，属预期）；`-VipsPath` 三种写法（安装根 / `bin` 目录 / `vips.exe`）各跑一次真实压缩，安装根那张 126.44 KB → 102.57 KB `SUCCESS` 且 sidecar 落位，改动前同一命令直接抛错；`Test-Image-Source-Output` 27/27、`Test-Docs-Consistency` 44/44，`selftest` 201 / `--engines` 223 不变（本版不碰队列代码）。

## V3.29.51 — 复核 12-09 的 V3.29.15 静态审阅：无人值守追加的设置核对（2026-12-09）

另一份外部静态审阅（照旧只读代码、没有 pwsh/dotnet）连同它自带的 V3.29.16 补丁一起送来。审阅对象是 12-07 的 v3.29.15 包，到货时仓库已是 3.29.50：**补丁不能落地**（版本号已被真正的 V3.29.16 占用、自检计数 167/189 与现状 199/221 差一大截、14 个文件的上下文全部过期，`git apply --check` 逐块失败）。审阅列的五条里四条已被其后的版本做到、且比补丁的方案更彻底，剩一条仍成立，本版修掉；另外把补丁里唯一做得比现状细致的一处（截断不切代理对）搬到公共库。

**修：跑到一半的批次按旧设置落盘，回显却是本次参数。**

- 批次设置在建批时冻结，`UpdateDefaults` 只同步"全部 Pending"的批次；已结束的批次会在下一次 `Add` 时归档新建。所以只有"上一次崩溃 / 被取消 / 预检阻塞留下的半跑批次"这一支会把新文件收进旧设置——而 `RunHeadless` 在入队前打印的"模式 · 输出"读的是本次参数。计划任务里这表现为产物悄悄落到上一次的目录，退出码还是 0。
- `Program.HeadlessSettingsMismatch`：当前批次还有 Pending/Running 段、且它的模式 / 输出方式 / 输出根与本次命令不一致时，打印两边设置并退出码 2，一个文件都不入队。比较时忽略大小写与末尾分隔符（`D:\out` 与 `D:\out\` 是同一处）。交互式 TUI 不受影响——那里批次设置就摆在界面上。

**顺手：清单长名截断不再切在代理对中间。**

- 三个引擎各自一份 `Substring(0,110) + "~" + Substring(len-39)`，按 UTF-16 单元切，边界正好落在 emoji 之类的代理对上就会写出半个代理对；之后按产物路径拼回来的名字与磁盘上的对不上，续跑认不出自己的产物。现在统一走 `lib\Fbe.Common.ps1` 的 `Format-ManifestNamePart`：超 150 现行头尾截断（结果长度不变，已存在的清单名不受影响），边界落在代理对上时向内让一格。

**回归。**

- `SelfTest` 新增 2 项（跑到一半且设置不一致被拦、说明里带两边设置；设置一致 / 批次已结束 / 没有批次都不拦），核心 199→201，含引擎 221→223。
- `Test-Video-Source-Output.ps1` 新增：旧旁车（V3.29.13 及更早写在产物旁）+ `-ManifestDirectory` 二跑仍是 `SKIPPED_EXISTS` 且产物字节不变、集中目录不补写清单——这条以前只有音频侧 Run M 盯着；另加三条 `Format-ManifestNamePart` 断言（头边界切代理对、尾边界切代理对、纯 ASCII 超长），短名字保持不变。

**未做。** 审阅建议的"历史中央目录读取链"（`LegacyManifestDirectories`，主目录换过一次之后的旧位置）仍未做，随 R3 与契约读取层一起加；当前读取链仍是"主目录 → 产物旁 sidecar"。

## V3.29.50 — 已处理文件列表：能查、能筛，但不新增台账（2026-12-08）

队列以前只能看批次摘要，"刚才那个文件到底处理成什么样了"要么翻 TUI 列表（跑完就滚走），要么去日志目录找按批次落盘的 `report-*.csv`。这版补上一条只读的检索通道：CLI 的 `fbe-queue history` 和 TUI 的 `Ctrl+R` 面板，两者同一份数据。

- **数据来源刻意收窄**：只聚合快照里现成的批次（当前批次 + `Retention.HistoryLimit = 30` 个历史批次），不新建持久台账、不解析 `jobs/*.result.json`、不读文件系统。`Batch.Segments[]` 已经带 `Inputs / Kind / State / FileStatus / SkipReason / FailureReason / OutputPath / SourceBytes / OutputBytes / StartedUtc / FinishedUtc / Attempt`，摊开就是"已处理文件"，再存一份就要自己清理，而 30 个之外的批次连 jobs 文件都被保留策略删了；真要跨月追溯用引擎的 `report-*.csv`。
- **`Fbe.Queue.Core/History.cs`**：`HistoryEntry`（段粒度，`DisplayName` 多文件写"首个 等 N 个"，`RatioPercent`/`Seconds` 缺一端给 null，`Note` 取 SkipReason→FailureReason→Message，`EffectiveUtc` 完成→开始→建批）、`HistoryQuery`（Keyword / Statuses / SinceUtc / UntilUtc / BatchId / Kind / Mode / Limit，默认 300、0 = 不限）、`HistoryIndex.Collect`（当前批次 + 历史按 Id 去重、只收终态、按 `EffectiveUtc` 新→旧再截断）、`NormalizeStatus`（引擎 `FileStatus` 优先，否则 Completed→SUCCESS / Skipped→SKIPPED / Failed→FAILED…）、`MatchesStatus`（完全相等或"前缀 + 下划线"：`SKIPPED` 命中 `SKIPPED_*`，而 `SKIP` 不命中——少打一个字母也算就是灾难）、`SplitStatuses`。`QueueService.QueryHistory` 在 `_gate` 内取快照，命令行与界面共用一份过滤逻辑。
- **CLI `history`**：位置参数是路径关键字，`--status` / `--since` / `--until` / `--batch` / `--kind` / `--limit`（`--mode` 复用原选项），`--json` 给机读（camelCase、ISO-8601 UTC、缺字节数给 null 而不是 0）。时间只认 `yyyy-MM-dd`、`yyyy-MM-dd HH:mm[:ss]`、`yyyy-MM-ddTHH:mm[:ss]`，按本地时间换算 UTC，纯日期的 `--until` 补到当天最后一刻；认不出来就报用法错，绝不猜。表格宽度 <120 时先砍批次列，路径是主角。
- **TUI `Ctrl+R`**：覆盖层（FrameView）而不是嵌套窗口——这套 TUI 里嵌套 `Application.Run` 已经踩过坑。顶部过滤框输入即筛（路径/批次号前缀），↑↓ 浏览、Enter 把完整路径推进消息区、Esc 关闭；功能键先收起面板再照常执行，字符留给过滤框。选 `Ctrl+R` 是因为中文输入法会吞单字母热键，而 F1–F12 已经排满（F11 还被 Windows Terminal 当全屏）。
- **验证**：`selftest` 190→199（9 项新断言：终态聚合与批次去重、时间排序、状态归一、前缀语义、四个关键字维度、类型/模式/时间窗叠加、上限截断、列表行口径、`Ctrl+R` 判定）；`--engines` 212→221；新增 `Test-Queue-History.ps1` 14 项（构造快照 → 真 exe 跑表格/JSON/空结果/非法 `--since`）；`Test-Docs-Consistency` 44/44。

## V3.29.49 — pr.yml engines 首次真实运行：vips 包根本不存在（2026-12-08）

V3.29.47 删掉 `continue-on-error` 之后，第一件事不是等 PR，而是手动 dispatch 一次（`workflow_dispatch` 本来就在触发器里）。第一次运行（run 48028672349）就红了，红在环境而不是代码：verify 绿，engines 挂在 `choco install ffmpeg vips` 这步——社区源里没有名为 `vips` 的包，而这行从 V3.29.26 加进 workflow 起就没成功过，一直被 `continue-on-error` 盖着。**这就是"PR 绿 ≠ 引擎通过"的具体样子：门禁看起来在，实际每一步都在失败，只是没人看结论。**

- **`.github/workflows/pr.yml`**：FFmpeg 继续 `choco install ffmpeg`（实测 v9.1.0，装得干净）；libvips 改成取 `libvips/build-win64-mxe` 最新 release 的 `vips-dev-x64-all-*.zip`，解压到 `$env:RUNNER_TEMP\vips`，找到 `vips.exe` 所在目录写进 `GITHUB_PATH`，后续步骤直接可用；装完打印 `ffmpeg`/`vips` 的落点和 `vips --version`，环境问题不用翻日志猜。
- **复跑（run 48029228362）**：verify success、engines success。engines 实测 `libvips v8.19.0`（`vips-8.19.0`）、`selftest --engines` **PASS 212 / FAIL 0 / SKIP 0**，脚本打印"引擎自检通过：0 FAIL"。
- **`docs/REVIEW-HISTORY.md`**：H-155 从"配置已改"升级为"在真实托管 Runner 上跑通"，并记下这次失败的原因与修法，避免以后有人看到 `choco install ... vips` 又加回去。
- **回归**：`Test-Docs-Consistency` 43/43；`selftest` 190/190、`selftest --engines` 212/212；PyYAML 复核 `jobs` 仍为 verify/engines，engines 步骤名完整。

## V3.29.48 — 跨卷发布不再把“复制 + 删源”当原子（2026-12-08）

在 FAT32 U 盘（`F:`，可移动卷，105.2 GB 可用）上把复审“零覆盖”最后一条做掉了，并查出一个真缺陷：`Publish-FileAtomically` 的跨卷回退原来直接 `[IO.File]::Move($src,$dst,$true)`，而 Win32 在两端不同卷时把它实现成“复制 + 删源”——调用成功、内容也对，但目标在半路只是一个写了一半的文件，掉电就留下半截产物，调用方却以为原子发布已经完成。跨卷且“目标不存在”的 `Move` 同理。

- **`lib/Fbe.Common.ps1`**：`Publish-FileAtomically` 先把两端卷根算出来（`GetPathRoot` + `OrdinalIgnoreCase`）。同卷保持一次改名；跨卷改成“复制到目标目录的 `.fbe-stage-<guid><ext>` → 改名（覆盖时 `Move($stage,$dst,$true)`）→ 成功再删源”，复制或改名失败就删 stage、继续走原有备份舞步（源还在，最坏是维持旧文件）。目标不存在的那条路径同样先 stage 再改名，目标一旦出现就是完整的。跨卷时返回的 `Fallback` 恒为 `$true`，与“Replace 不可用”的语义对齐。
- **`Test-Publish-Atomically.ps1`（9 → 11 项）**：新增“跨卷覆盖”和“跨卷新建”两组断言——内容正确、源已删、无 `.fbe-stage-*`、无 `.fbe-bak-*`。目标卷用 `[IO.DriveInfo]` 自动探测（跳过系统临时目录所在卷、要求 ≥64MB 可用），单卷机器打印 SKIP 而不是假装通过。本机命中 `D:`，两组 PASS。
- **`Test-Media-Contract.ps1`**：状态白名单的“陈旧条目”判定改为读 `Search-Logs.ps1` 里带 `# legacy` 注释的条目并豁免。`SKIPPED_HDR_OR_10BIT` 是给旧日志留的检索词，脚本早已不再产出，之前这条永远挂 WARN，真的陈旧条目反而被噪声盖住。现 67 项全 PASS、0 WARN，计数不变。
- **真机验证**：改前三情形复现了缺陷；改后同卷覆盖 `File.Replace` 直接成功（`Fallback=False`）、跨卷覆盖与跨卷新建均 `Fallback=True`、内容正确、源已清、stage/备份残留为 0，事件只有一条 `publish-replace-fallback|WARN`。端到端再用 `Compress-Video.ps1` 往 `F:\fbe-e2e-out` 连压两遍（第二遍 `-Overwrite` 换 QP），产物 432526 → 238141 字节、`ffmpeg -f null` 解码零错、目录里只剩产物与 sidecar——注意引擎的 `.partial` 本来就在目标目录，所以端到端走的是同卷路径，跨卷分支由单测覆盖。
- **文档**：`docs/REVIEW-HISTORY.md` 新增第九节，零覆盖清单清零；`README.md`、`docs/CODE-MAP.md` 的 `Test-Publish-Atomically` 描述与发布行同步为跨卷 stage 语义。
- **回归**：`selftest` 190/190、`--engines` 212/212、`Test-Docs-Consistency` 43/43、`Test-Media-Contract` 67/67、`Test-Publish-Atomically` 11/11、`Test-Audio-Encode` 25/25、`Test-Upload-Fit` 36/36，`dotnet build -warnaserror` 零警告零错误。

## V3.29.47 — pr.yml engines 作业转为硬门禁（2026-12-08）

### CI
- **删掉 `continue-on-error: true`**（用户拍板）：该作业只在 `pull_request` 触发，而本仓库没有 PR 流程，"先观察一轮"永远不会发生，观察期跑不出数据——等于这条门禁从未生效。理由与"若因 choco 装 FFmpeg/vips 抽风变红，先看日志再重跑，不要恢复 continue-on-error"都写进了 workflow 注释。托管 Runner 无 AMF，硬件项自行 SKIP，门禁只认 FAIL 数，行为保持。
- 用 PyYAML 复核结构：`jobs` 仍为 verify/engines，engines 已无 `continue-on-error` 键。

### 文档
- `docs/REVIEW-HISTORY.md`：H-155 由"部分"改为"已落地"并从"仍开放"移除；第八节结论同步为零覆盖只剩真实 FAT/SMB 跨卷回退（已记为待办）。

**验证**：`Test-Docs-Consistency` 43/43；`selftest` 190/190、`selftest --engines` 212/212；`pr.yml` YAML 解析通过。


## V3.29.46 — 修 V3.29.41 的 StrictMode 回归：AMF 开关不再依赖脚本体赋值（2026-12-08）

### 修正
- **`Test-Hdr-And-Hardware` 被 V3.29.41 打红**：该测试用 AST 把 `New-FfmpegArgs` 单独抽出来定义，脚本体一行不跑，于是 `$script:CrfExplicit` 从未赋值，StrictMode 下直接引用即抛"变量未设置"。现在 cqp 分支改用 `Get-Variable -Name … -Scope Script -ErrorAction SilentlyContinue` 读、`Set-Variable` 写；脚本体没跑时按"未显式传 CRF、未记过"处理，语义与整体运行一致。单跑 `Test-Media-Contract` 与真机手测都发现不了，只有全量 Tests 清扫会撞上。
- **`Test-Media-Contract` 第 67 项判据同步**：由"直接引用 `$script:xxx`"改为"读开关 + 用开关 + 置位"，仍要求提示出现在 `-rc cqp` 之后。

### 经验
- 改函数体时，凡是要读脚本体里赋的值，先确认这个函数会不会被测试单独抽出来跑（本仓库有 AST 抽取型测试）。

**验证**：`dotnet build -warnaserror` 0 警告 0 错误；`selftest` 190/190；`selftest --engines` 212/212；`Test-Docs-Consistency` 43/43；`Test-Hdr-And-Hardware` 31 项通过；`Test-Media-Contract` 67 项（66 PASS / 1 WARN）；真机 `-CRF 22` 仍只出 1 条 `amf-crf-ignored`。


## V3.29.45 — 管道服务端读超时与行长上限补自检（2026-12-08）

### 测试
- **`SelfTest` 新增两条服务端用例（核心 188 → 190，含引擎 210 → 212）**：一是"只连不写"的半开连接必须在 200ms 内抛 `TimeoutException`（实测 217ms 断开）；二是 200 个字符不带换行必须在上限 32 字符处抛 `InvalidDataException`。此前服务端的 `PipeReadTimeout`/`PipeMaxRequestChars` 有代码、无用例——自检只覆盖客户端"对端忙时放弃"。半开连接的真实后果是占住唯一管道实例，之后所有入队都表现为"没有可用实例"，用户只看到队列没反应。
- `QueueTui.ReadBoundedLineAsync` 由 `private` 改 `internal`，注释写明只为自检可直接调用（不为产品行为服务）。
- 计数同步：`SelfTest.CoreCheckCount=190`、`EngineCheckCount=212`，`queue/README.md`（命令注释、`queue-selftest` 标记、正文）、`docs/CODE-MAP.md`（标记与 QueueService 行）、`docs/QUICKSTART.md`（三处）、根 `README.md`（Pipeline 示例）全部对齐。

### 文档
- `docs/REVIEW-HISTORY.md` 零覆盖清单：管道服务端一条改为已补，只剩真实 FAT/SMB 跨卷回退。

**验证**：`dotnet build -warnaserror` 0 警告 0 错误；`selftest` 190/190；`selftest --engines` 212/212；`Test-Docs-Consistency` 43/43。


## V3.29.44 — QP 产物级比对：AMF 参数真的进码流（2026-12-08）

### 测试
- **`Test-Video-Qp-Grace.ps1` 5 → 6 步，补上复审"零覆盖"第 2 条**：同一 8 秒 testsrc2 源片，先按 QP 22/24 压一遍并记体积，再按 40/42 `-Overwrite` 压一遍；断言清单 QP 落到 40/42、且产物体积 < 22/24 的 75%。实测 1111176 → 224412 字节（20%）。以前只有"清单字段写了 22/24"和"源码里有 `-qp_i`"两处证据，都无法排除"参数没进编码器"——V3.29.40 的夜批 QP 事故正是这个盲区的现实版本。行状态 `SUCCESS` 同时意味着经过了引擎的完整解码验证；无 AMD 的机器在原脚本的 auto→x265 判定处整体 SKIP，不会误报。

### 文档
- `docs/REVIEW-HISTORY.md` 零覆盖清单再减一条（AMF QP 产物级比对 → 已补），只剩服务端管道半开与真实 FAT/SMB 回退。
- `README.md` / `docs/CODE-MAP.md` 的 QP 宽限条目补第 6 步判据与实测数字。

**验证**：`dotnet build -warnaserror` 0 警告 0 错误；`selftest` 188/188、`selftest --engines` 210/210；`Test-Docs-Consistency` 43/43；`Test-Video-Qp-Grace` 6/6。


## V3.29.43 — 图片资源系数收成具名常量，E 段三条复审项对账归档（2026-12-08）

### 可维护性
- **`Compress-Image.ps1` 资源估算系数集中**：`8`（单 worker 峰值 ≈ 像素 × 通道 × 样本字节 × 该系数）、`96MB`（进程开销）、`512MB`（算不出峰值时的兜底，也是输出卷预检下限）、`0.45`（只允许吃掉空闲内存的比例）、`0.6`（输出卷按源体积估算产物的比例）原本散在 `Get-RequiredOutputBytes` / `Get-ImagePeakBytes` / `Get-EffectiveWorkerCount` 三处，现在提成 `$script:PeakBytesPerSampleFactor` 等 5 个具名常量并就地注释，行为逐字不变（改的只是取值来源）。

### 文档
- **`docs/REVIEW-HISTORY.md` 第八节"第二轮对账"**：E-122（输出根命名互斥量 + source 模式按根加锁 + `SKIPPED_LOCKED`）、E-126（V3.29.29 探测下放，worker 自己 `vipsheader`，并发即并行探测）、E-127（`New-Row` 收口行构造 + 本轮常量）三条其实早已落地，逐条给了行号/函数名证据；"仍开放"改成只剩 H-155 与三条真环境零覆盖。上一版刚写过"清单过期比没清单更坏"，这一版就是照这句话执行的。

**验证**：`dotnet build -warnaserror` 0 警告 0 错误；`selftest` 188/188、`selftest --engines` 210/210；`Test-Docs-Consistency` 43/43；`Test-Image-Format-Safety` 25/25、`Test-Image-Source-Output` 27/27。


## V3.29.42 — 音频 per-file 隔离补真用例，零覆盖清单改正（2026-12-08）

### 测试
- **`Test-Audio-Encode` 24 → 25 项，新增 Run P**：批量里放一个必失败的文件（1MHz WAV），按名称排在最前，后面两个正常源。判据 `exit=1` + 报表 3 行 + 两个 `COMPLETED`（`OutputBytes>0`）+ 产物 2 个。没有 per-file 隔离时后两个文件轮不到、报表不落盘，三处同时报红，不是空断言。第一次落成 `Run K` 踩了重名——旧 `Run K` 正好也用 `$inK`，把它的输入目录抢了，旧用例立刻判红；改名 `Run P`、变量换 `inP/outP/logP` 后 25/25 全绿。

### 文档
- `docs/REVIEW-HISTORY.md` 改正"零覆盖 5 条"：其中 schema 嵌套 null/越界枚举（V3.29.24 已在 `SelfTest.CoreSchemaChecks`）与音频 per-file 隔离（本轮 Run P）已消，只剩管道**服务端**半开/无读超时、AMF QP 产物级比对、真实 FAT/SMB 跨卷回退三条。清单过期会让人以为"这批还要另开一摊"，比没清单更坏。
- `README.md` / `docs/CODE-MAP.md` 的音频测试条目同步 25 项与 Run P 判据。

**验证**：`dotnet build -warnaserror` 0 警告 0 错误；`selftest` 188/188、`selftest --engines` 210/210；`Test-Docs-Consistency` 43/43；`Test-Audio-Encode` 25/25；`Test-Media-Contract` 67 项不变。


## V3.29.41 — AMF cqp 不再对 -CRF 装聋，库头边界写清，D–H 段复审清账（2026-12-08）

### 修正
- **cqp 下显式 `-CRF` 要说话**（`Compress-Video.ps1`）：CQP 只认 QP，`-CRF`/`-Preset` 不进 AMF 码流。以前显式传 `-CRF 22` 走 AMF 时毫无变化也无提示，是"画质调了没反应"最典型的误判来源。现在在脚本作用域先记 `$script:CrfExplicit`（AMF 分支在嵌套函数里，那层的 `$PSBoundParameters` 永远不含 CRF），CQP 分支整批记一条 `amf-crf-ignored` WARN，附 `crf`/`profile`/`amfQpI`/`amfQpP`，并指出 `-AmfRateControl qvbr` 与 `-Encoder x265` 两条出路。
- **`lib/Fbe.Common.ps1` 头部补边界**：原文"这里的实现是唯一一份"容易被读成"全仓只有一处起子进程"。实际视频编码主路径自建 `ProcessStartInfo` + `ArgumentList`（要边跑边读进度、超时与看门狗），不走 `Invoke-CapturedNative`。现在把这条例外写进库头，并指明该路径的转义由 `Test-NativeArgQuoting` 与逐字参数断言盯。

### 文档
- `docs/REVIEW-HISTORY.md` 追加"V3.29.41 复审清账（D–H 段）"：41 条逐条给状态与落点，另列 5 条明确不"顺手"做的（E-122/E-126/E-127/H-155 与零覆盖 5 条），说明理由。
- `README.md` AMF 段落补"cqp 只认 QP、`-CRF` 不生效但有 WARN、profile→QP 映射"的口径。

### 测试
- `Test-Media-Contract.ps1` 66 → 67 项：新增"cqp 下显式 `-CRF` 要说出来"，四条判据（脚本作用域记显式性、提示落在 CQP 分支之后、整批只记一次、事件名稳定）。已用 `git show HEAD:Compress-Video.ps1` 回测旧文件判 False。
- 真机双向手测：`-CRF 22` + `-Profile live` → 事件 `amf-crf-ignored` 一条；同命令去掉 `-CRF` → 零条。

**验证**：`dotnet build -warnaserror` 0 警告 0 错误；`selftest` 188/188、`selftest --engines` 210/210；`Test-Docs-Consistency` 43/43；`Test-Media-Contract` 66 PASS / 1 WARN / 0 FAIL（共 67 项）；真实编码手测两轮（带/不带 `-CRF`）。

## V3.29.40 — 夜间批次不再盖掉 profile 的 QP，温控提前结束改用退出码 75（2026-12-08）

### 修正
- **QP 只显式传才下发**（`Run-NightBatch.ps1`）：以前无条件把脚本默认 `AmfQpI/AmfQpP` 塞进 `$params`，而引擎的 profile→QP 映射只在"没收到 QP"时生效——夜间批次的电影任务一直在跑 24/26，与文档写的 22/24 不符，banner 还印着 24/26 看上去很正常。现在不传就按各任务 profile 的映射走，banner 印"QP=按 profile 映射"。
- **温控提前结束用 75**：以前与真失败共用 `exit 1`，计划任务分不清"冷却后续跑"和"有文件要人看"。`75`（EX_TEMPFAIL）已同步 README、CLI 退出码表、CODE-MAP。

### 测试
- `Test-Media-Contract.ps1` 65 → 66 项：新增"夜间批次不盖 profile QP，温控用独立退出码"——哈希表里不许有整行 `AmfQpI = $AmfQpI`、必须有 `ContainsKey("AmfQpI")` 守卫、必须有 `exit 75`。用 `git show HEAD:` 的旧文件回测过，旧代码判红。

**验证**：`dotnet build -warnaserror` 0 警告 0 错误；`selftest` 188/188、`selftest --engines` 210/210；`Test-Docs-Consistency` 43/43；`Test-Media-Contract` 65 PASS / 1 WARN / 0 FAIL（共 66 项）；空目录手测一次夜批：banner 正确、退出码 0。


## V3.29.39 — 日志检索改流式读取；EngineRunner 的日志引号函数改名并说明用途（2026-12-08）

### 修正
- **`Search-Logs.ps1` 三处整读改流式**：`Get-Content`（整份读成数组）→ `[IO.File]::ReadLines`（惰性枚举，`foreach` 一次一行）。V3.29.35 把累加器改成有界后，入口又把内存按文件大小还回去了；打不开时当空内容，不中断整次检索。
- **`EngineRunner.Quote` → `QuoteForLog`**：补注释说明它只用于 `[queue] 参数：…` 日志的近似渲染，不是命令行转义（带引号或末尾反斜杠的参数与真实 argv 不等价）；改名防止被拿去拼命令行。

### 测试
- `Test-Search-Logs.ps1` 8 → 10 项：旧版文本日志（无配对 JSONL 的 `batch-video-*.log`）流式读取后 `-Keyword` 仍命中、中文不乱码。

**验证**：`dotnet build -warnaserror` 0 警告 0 错误；`selftest` 188/188、`selftest --engines` 210/210；`Test-Docs-Consistency` 43/43；`Test-Search-Logs` 10/10；`Test-Media-Contract` 基线不变。


## V3.29.38 — 模式表「一条都收不下」的回退口径写进文档、补事件落点（2026-12-08）

### 修正
- **`Modes.Load` 的四种结局写进文档注释**：文件缺失（`LoadError` 空，正常装法）、读不动/JSON 坏、一条都收不下、只坏部分（`LoadWarning` + `modes-entries-skipped`）；`LoadError` 两处赋值补「已回退内置默认」。
- **新增 `modes-file-rejected` 事件**（`QueueService` 构造时 `LoadError` 非空即写）：整份回退以前只在静态字段里留字，事件流与界面都看不见——用户自定义的 QP 与收益门槛被内置 7 项顶掉，界面却照常显示 7 项。
- `queue/README` 模式段补四行对照表：哪种情况用哪张表、看哪个诊断字段、有没有事件。

### 测试
- `SelfTest` 加一条：两条坏条目（漏 `videoMinGainPercent` / `kind` 为 `"999"`）同时进来时返回 0 条且原因逐条点名——这是 `Load` 判「整份失败」的判据。核心自检 187 → 188。

**验证**：`dotnet build -warnaserror` 0 警告 0 错误；`selftest` 188/188、`selftest --engines` 210/210；`Test-Docs-Consistency` 43/43；`Test-Media-Contract` 基线不变。


## V3.29.37 — 日志导出 CSV 的公式注入中和改为覆盖整行所有字符串属性（2026-12-08）

### 修正
- **`Search-Logs.ps1 -ExportCsv`**：不再点名 `RecordType/Event/Level/Status/Profile/Source/Message/Details` 这 8 列，改为遍历整行 `PSObject.Properties`，字符串属性以 `= + - @ \t \r` 开头就加前导单引号。原实现漏掉 `ResolutionClass` / `LogFile` / `MediaType`，且新增列永远不会被覆盖；`\t`、`\r` 也是这次补进前导字符集的。

### 测试
- `Test-Search-Logs.ps1` 6 → 8 项：新检索根下一条事件（`message`=`=cmd| calc!A0`、`resolutionClass`=`+42`、`profile`=`-1`）导出后，CSV 里必须是 `'=cmd| calc` 与 `'+42`；后者在旧实现下必红。

**验证**：`dotnet build -warnaserror` 0 警告 0 错误；`selftest` 187/187、`selftest --engines` 209/209；`Test-Docs-Consistency` 43/43；`Test-Search-Logs` 8/8；`Test-Media-Contract` 基线不变。


## V3.29.36 — 预检降级不再吞 OOM、降级留栈；顺手修掉一直在红的 CS8601（2026-12-08）

### 修正
- **`PreflightService` 降级条件收紧**：`catch (Exception)` → `catch (Exception ex) when (IsRecoverablePlanFailure(ex))`。只有可恢复故障（目录建不出来、pwsh 起不来）才降级成 `PlanUnavailable`；`OutOfMemoryException` / `AccessViolationException` 原样上抛——进程已经不可信时，把它伪装成“预检不可用”再整批按错误参数跑下去是最坏的结果。
- **降级路径补栈**：新增 `TracePlanFailure(jobId, ex)`，把 UTC 时间戳 + `ex.ToString()`（含栈）追加到 `<日志根>/preflight-errors.log`，best-effort。写 jobDir 不行——紧接着的 `DiscardJobDir` 会把那个目录删掉。
- **`Modes.cs` 的 `CS8601`**：`Id` / `Label` 用 `dto.Id!`（上面已按“缺 id”拦过），不用 `?? ""`，免得把校验被绕过变成一条静默的空 id 模式。这条一直是真红灯，此前每批第一次 build 报的“2 个错误”被误判成文件占用抖动——增量构建没重编 `Fbe.Queue.Core`，重跑才会显示 0/0；本版用 `--no-incremental` 复验确认。
- **`Repair-ResumeManifest.ps1` 收尾孤儿临时文件**：新增 `Remove-StaleManifestTemps`，按清单目录扫一次，只删 1 小时前、文件名严格匹配 `.(ffmpeg|image|audio)-batch.json.<8 位十六进制>.partial` 的残留；1 小时内的活文件不动（并发修复安全）。

### 测试
- `Test-RepairManifest-Roundtrip.ps1` 7 → 9 项：3 小时前的孤儿 `.partial` 被清走、刚写入的 `.partial` 原样保留。

**验证**：`dotnet build -warnaserror --no-incremental` 0 警告 0 错误；`selftest` 187/187、`selftest --engines` 209/209；`Test-Docs-Consistency` 43/43；`Test-RepairManifest-Roundtrip` 9/9；`Test-Media-Contract` 基线不变。


## V3.29.35 — 日志检索改在入库时过滤，命中结果有界（不再先全量入内存）（2026-12-08）

### 修正
- **`Search-Logs.ps1` 累加器重构**：五个记录产生点统一走 `Add-Record`，过滤条件搬进 `Test-RecordMatch`（判定逻辑与 UTC 换算原样保留），命中项进有界缓冲（涨到 `4×Last` 排一次序截掉尾巴）；`-Last 0` 才全留。内存占用不再跟日志总量成正比。
- 输出不变：`匹配记录` = 命中计数、`总收集记录` = 扫描计数，两者都不因截断变化。

### 测试
- 新增 `Test-Search-Logs.ps1`（6 项）：`-Last 5` 取最新 5 条且降序、计数 500/500、缺省 100 条、`-Last 0` 全量、`-Keyword` 后截断只出 3 条、`-ExportCsv` 跟随 `-Last`（表头 + 7 行）。

**验证**：`dotnet build -warnaserror` 0 警告 0 错误；`selftest` 187/187、`selftest --engines` 209/209；`Test-Docs-Consistency` 43/43；`Test-Search-Logs` 6/6；`Test-Media-Contract` 基线不变。


## V3.29.34 — 音频归档引擎补 -ResumeFingerprint：续跑可选只比长度+mtime（2026-12-08）

复审音频侧「续跑每次整文件重算 SHA-256」那条。

### 新增
- **`Compress-Audio.ps1 -ResumeFingerprint hash|metadata`**（默认 `hash`，与视频引擎同名同义）：`metadata` 只比长度 + mtime，几十 GB 归档库续跑不再全盘读；代价是抓不到"同长度、同 mtime 的内容改写"。
- `Test-SidecarMatches` 先比长度/mtime 再按口径决定是否算哈希；`hash` 口径下遇到 `metadata` 产出的清单（无 `source.sha256`）判不匹配，与视频侧 `MANIFEST_HAS_NO_SOURCE_SHA256` 同义。
- 编码前基准哈希在 `metadata` 口径下不再计算，`Test-AudioSourceUnchanged` 退到长度 + mtime；sidecar 新增 `fingerprintMode`，`metadata` 产物不写哈希。

### 测试
- `Test-Audio-Encode.ps1` 23 → 24 项：新增「`metadata` 首跑 COMPLETED + `fingerprintMode=metadata` + 无哈希 → 二次跑 `SKIPPED_EXISTS` 且 mtime 不变 → 默认 hash 跑判 `SKIPPED_STALE_EXISTING`」。

**验证**：`dotnet build -warnaserror` 0 警告 0 错误；`selftest` 187/187、`selftest --engines` 209/209；`Test-Docs-Consistency` 43/43；`Test-Audio-Encode` 24/24；`Test-Audio-Routing` 15/15；`Test-Media-Contract` 基线不变。


## V3.29.33 — 补封面在 exFAT/SMB 上不再必然失败，静默异常开口，修好一直红着的 Test-Thumbnail（2026-12-08）

### 修正
- **`Add-VideoThumbnail.ps1` 的发布出口**（复审 D-115 遗留）：换视频本体与换 sidecar 两处原直连 `[IO.File]::Replace`，该 API 在 exFAT/FAT32 与部分 SMB 上抛 ERROR_NOT_SUPPORTED，导致移动硬盘上的素材永远补不上封面。新增 `Publish-LocalFile`：目标不存在直接移动；Replace 不可用时"原件改名让位（用调用方给的备份名）→ 新文件就位 → 删让位件"，失败回滚；与 `Publish-FileAtomically` / `Publish-UploadFile` 同一套语义（5.1 脚本无法点源 lib，故留最小实现，三处要一起改）。
- **补分辨率归类失败不再静默**（复审 D-116）：`finally` 里裸 `} catch {}` 改 `Write-SwallowedException "late-geometry-probe"`，CSV `ResolutionClass` 缺失时能在日志里定位。

### 测试
- **`Test-Thumbnail.ps1` 自 V3.29.8 起一直失败**（不是本版引入）：捕获/强杀收进 lib 后 `Export-SourceCover`、`Get-Probe` 依赖 `Invoke-CapturedNative`，而测试的 AST 装载清单没跟上，每次运行都在"不是 cmdlet"上退出。补进 `Invoke-CapturedNative`、`Stop-NativeProcessTree`、`Register-QueueTemp`，并置 `$script:QueueActive = $false`；现在 58 项全绿。
- 新增 5 项发布出口断言：两处发布都走 `Publish-LocalFile`（结构）、目标不存在直接移动、覆盖时原件落到备份名、不给备份名不留 `.publish-bak-`、源缺失抛错且目标不动。

**验证**：`dotnet build -warnaserror` 0 警告 0 错误；`selftest` 187/187、`selftest --engines` 209/209；`Test-Docs-Consistency` 43/43；`Test-Thumbnail` 58/58；`Test-Media-Contract` 基线不变。


## V3.29.32 — 续跑按实际编码器决定比较项：AMF 库不再被 -Preset/-CRF 整批重压（2026-12-08）

复审 D 段第 112 条（Must fix）。

### 修正
- **比较键按 `actualEncoder` 分流**：`profile` / `crf` / `preset` / `x265Pools` / `x265FrameThreads` 只对 x265 产物比对；AMF 产物改由 `encoderParamHash`（quality / rc / qp_i / qp_p / vbaq / pa，qvbr 时 CRF 作为 level）+ 几何 + 结构校验判定。以前无条件比对，动一下 `-Preset` 就把整个 AMF 库判 `SKIPPED_STALE_EXISTING` 重压，产出与旧件没有差别。
- **忽略要能被看见**：命中时记 `existing-amf-knob-reuse`（INFO / decision，每批一次），写明清单与本次的 profile/crf/preset 差异，以及"要按这些设置重压请用 `-Overwrite`"。
- 空白录音带（无产物）不受影响：判定仍在 `$outputStructureMatches` 之后的同一出口。

### 测试
- `Test-Video-Qp-Grace.ps1` 4 → 5 例：新增「AMF 产物改 `-Preset slow -CRF 32` 仍复用为 `SKIPPED_EXISTS`、mtime 不变、`existing-amf-knob-reuse` 恰好 1 条」，真 FFmpeg + AMF 端到端。
- 手测 x265 侧未被放宽：改 `-Preset`、改 `-CRF` 仍判 `SKIPPED_STALE_EXISTING` + `SOURCE_OR_ENCODING_SETTINGS_CHANGED`。

**验证**：`dotnet build -warnaserror` 0 警告 0 错误；`selftest` 187 项、`selftest --engines` 209 项；`Test-Docs-Consistency` 43/43；`Test-Video-Qp-Grace` 5/5 全绿。


## V3.29.31 — 视频编码主路径统一 ArgumentList，手写引号函数删除并给 5.1 侧补端到端测试（2026-12-08）

复审 D 段第 115 条：`Compress-Video.ps1` 的编码主路径拼字符串，探测/校验走 `ArgumentList`，双轨且引号函数无测试。

### 修正
- **编码主路径改走 `ArgumentList`**（D-115）：`Invoke-FfmpegWithProgress` 不再拼 `$psi.Arguments`，逐项 `$psi.ArgumentList.Add(...)`，与探测/校验（`lib\Fbe.Common.ps1` 的 `Invoke-CapturedNative`）同一条 .NET 转义路径；路径里的引号、结尾反斜杠、`& | >` 都不再由本仓库代码负责转义。
- **删除 `Quote-WindowsArgument`**：全仓只有它自己的定义与那一处调用，改完后成为死代码；留着就是"下次有人顺手拿它拼串"的入口。注释里保留为什么改、改成什么的说明。
- **5.1 侧的两份实现保留**：`Add-VideoThumbnail.ps1`、`Compress-AudioForUpload.ps1` 都声明 `#Requires -Version 5.1`，5.1 没有 `ArgumentList`，拼串是硬约束——原来"无测试"才是真问题，这轮补上。

### 测试
- 新增 `Test-NativeArgQuoting.ps1`（6 项）：① 结构断言——`Compress-Video.ps1` 里没有 `$psi.Arguments =`、有 `ArgumentList.Add`，且 `Quote-WindowsArgument` 的定义与调用都消失；② 两份 `ConvertTo-NativeArg`（AST 抽取函数文本后装载）各自拼出 `Arguments` 起一个真 `pwsh` 子进程，把 argv 按 UTF-8 落盘回读，与 11 个刁钻参数逐个等值——空格、`C:\dir with space\file name.mp4`、`trailing\`、`C:\path with space\`、`has"quote`、`a\"b`、`meta& | < > ^ %`、`-flag=value with space`、空串、中文路径；③ 简单参数不加引号、含空格才加。
- 回归：`Test-Regression.ps1` 等视频侧脚本按基线重跑；真实批次手测一条"输入目录与输出目录都带空格"的样片，退出码 0、产物与 sidecar 正常。

### CI
- **新增 `.github/workflows/release.yml`**：托管 `windows-latest` 上跑 `Publish-Queue.ps1 -Destination "$env:RUNNER_TEMP\fbe-queue-dist" -SelfContained -Zip -Force`。push 到 `main` 把 zip 作为 Actions artifact 留存；tag `v*` 再发 GitHub Release（同名 Release 已存在走 `gh release upload --clobber`，重跑幂等）；tag 名必须等于 `v<VERSION.txt>`，对不上直接失败。`pipeline.yml` 仍是"只验证不发布"，两条流水线的分工写在 workflow 顶部。
- **托管 Runner 的 SDK 版本钉死**：镜像已预装 11.0.100，没有 `global.json` 时 `dotnet --version` 选最高版，而 `Publish-Queue` 明确要求 SDK 10。job 里写一份临时 `global.json`（`10.0.100` + `latestFeature`），不入库、不影响本地。
- **release 不重复 `-warnaserror` 构建**：`Modes.cs#282/283` 在 SDK 10 下报 `Possible null reference assignment`，该门禁归 `pr.yml` / `pipeline.yml`（两处都已经是 `-warnaserror`），release 只关心能不能打出可用的包；这两条警告本身另案处理。
- **`Publish-Queue.ps1` 的自检门禁改为 `FAIL=0 且 PASS+SKIP=声明项数`**：原来要求 `PASS` 等于声明项数，任何一项降级成 SKIP 都会让打包失败——实测本机"取消回退"那条因删除探针在刚写完就删时被外部句柄挡住而降级，PASS 186 / SKIP 1 就发不出去。现在 SKIP 不算通过，但也不当成"产物坏了"，并把 SKIP 的项与原因单独打印；`FAIL` 为非 0 或项数对不上仍然失败。

**验证**：`dotnet build -warnaserror` 0 警告 0 错误；`selftest` 187/187、`selftest --engines` 209/209；`Test-Docs-Consistency` 43/43；`Test-NativeArgQuoting` 6/6；改动的 `.ps1` 在 pwsh 7.6 下解析 0 错误、BOM 与 CRLF 保留。CI 侧首次真实运行（run 47992777683）PASS 187 / FAIL 0 / SKIP 0，产出 `fbe-queue-3.29.30-win-x64.zip`（37.2 MB，sha256 `6017CF47…BD99289D`）并上传 artifact。


## V3.29.30 — 上传音源压缩脚本整改：逐文件兜底、原子发布、真实上限、多音轨告警、默认超时（2026-12-08）

复审 F 段 `Compress-AudioForUpload.ps1` 的四条落在同一段主循环里，一起改。

### 修正
- **逐文件 try/catch**（F-132）：`New-Item` / `Remove-Item` / `Get-Item` / 发布任一处抛异常都不再冒出循环——该文件记 `FAILED`（`处理异常：…`）、临时目录清掉、继续下一个，CSV 报表照常落盘。
- **发布改走 `Publish-UploadFile`**（F-132）：不再直连 `[IO.File]::Replace/Move`。目标不存在直接移动；允许覆盖时先试 `File.Replace`，在 exFAT/FAT32/SMB 上失败则退到"旧文件改名备份 → 新文件就位 → 删备份"，失败回滚；开工前先把上次崩溃遗留的 `.upload-bak-*` 备份移回目标。发布中途失败会记 `发布第 i/n 片失败（前 k 片已落盘）`，不静默吞掉半批产物。
- **跳过判定用真实上限**（F-135）：0.97 折扣只用于规划码率；源体积 ≤ `-MaxSizeMB` 即 `SKIPPED_WITHIN_LIMIT`，落在 0.97×~1.0× 之间的文件不再被无谓重压。
- **多音轨告警**（F-136）：源有多条音轨时打印 `WARN 多音轨：…`，并在该行 `Reason` 里写明"只压首条（0:a:0），其余音轨不进产物"。
- **`-TimeoutSeconds` 默认 120**（F-137）：仍保留显式 `0` = 不限时；坏盘/掉线 SMB 不再能把整批挂死。

### 测试
- `Test-Upload-Fit.ps1` 31 → 36 项：新增「`-TimeoutSeconds` 默认 120」「per-file 兜底 + `Publish-UploadFile` 在位（结构断言）」「源体积落在 0.97×~1.0× 之间不重压且零产物」「双音轨 `.mka` 告警且照常 `COMPLETED`」「`-Force` 覆盖走原子发布、无 `.upload-bak-` 与 `.upload-*.tmp` 残留」。
- 其余回归未受影响：`Test-Audio-Routing`、`Test-Audio-Encode`、`Test-Image-*` 与队列自检均按上一版基线全绿。

**验证**：`dotnet build -warnaserror` 0 警告 0 错误；`selftest` 186 PASS / 1 SKIP、`selftest --engines` 208 PASS / 1 SKIP（SKIP 仍是本机 `File.Delete` 被虚拟化，与本次改动无关）；`Test-Docs-Consistency` 43/43；`Test-Upload-Fit` 36/36、`Test-Audio-Routing` 15/15；改动的 `.ps1` 在 pwsh 7.6 下解析 0 错误、BOM 与 CRLF 保留。


## V3.29.29 — 图片并发面收尾：探测下放到 worker（2026-12-08）

复审第 ⑤ 条：`vipsheader -a` 以前全在父进程串行跑，`-MaxWorkers` 只加速编码，探测这段等待不受并发影响。

### 修正
- `Compress-Image.ps1` 扫描阶段的探测改为按需：非 `-WhatIf` 一律不探，`Entry.Probe` 置空，作业文件里的 `probe` 字段随之不再带像素信息；`-WhatIf` 仍旧在父进程探（预检清单要真结果）。
- 依赖探测的三道门禁（读头失败 / 多帧多页 / 格式白名单）下移到 `Invoke-OneImage` 进门处，顺序与文案与下放前逐字一致；APNG 自扫 `acTL` 与 `-RequireCompleteFile` 的尾部标记不需要 vips，留在父进程并提到探测之前。
- 新增 `New-ProbeGateRow`：跳过行统一由它生成，宽高/alpha/方向照样记账，避免"串行与并发在被跳过的行上字段不同"。
- 新增 `Get-ImagePeakBytes`：把单 worker 峰值公式（像素×通道×样本字节×8 + 96 MB）收敛成一份；`Get-EffectiveWorkerCount` 在整批都没有 `Probe` 时改为探"源文件最大的那一张"当锚点（`workers-peak-anchored`），探不出来才退回 512 MB 定值。

### 测试
- `Test-Image-Regression.ps1` 36 → 41 项：新增「探测下放」用例（3 个候选 = 2 张噪声 JPEG + 1 个双帧 GIF）——断言作业文件 3/3 条 `probe=null`、多帧 GIF 在 worker 侧被判 `SKIPPED_ANIMATED_OR_MULTIPAGE`、串行与并发逐条状态/原因相同且宽高仍是 320x240、`-WhatIf` 预览仍能把该 GIF 标成多帧跳过。
- 回归：`Test-Image-Regression` 41、`Test-Image-Format-Safety` 25、`Test-Image-Source-Output` 27、`Test-Image-Metadata` 11、`Test-Image-Tiff` 21、`Test-Image-Bmp` 17、`Test-Image-Heif-Avif` 16、`Test-Image-Filename` 10、`Test-Image-Timeout` 8、`Test-Image-Benchmark` 14、`Test-Publish-Atomically` 9 全绿。

**验证**：`dotnet build -warnaserror` 0 警告 0 错误；`selftest` 187/187、`selftest --engines` 209/209（本机 `File.Delete` 虚拟化导致的偶发 SKIP 这次没出现）；`Test-Docs-Consistency` 43/43；改动的 `.ps1` 在 pwsh 7.6 下解析 0 错误、BOM 保留。


## V3.29.28 — 图片并发面后半：source 模式输入根锁、发布 TOCTOU（2026-12-08）

复审第 ① 条的两个口子都在 source 模式：没有集中输出根，于是既不抢锁，发布也不设防。

### 修正
- `Compress-Image.ps1` 新增 `Initialize-SourceRootMutexes` / `Get-SourceRootMutexSuffix`：source 模式按**每个输入根**各抢一把命名互斥量（`Global` → `Local` 只在"对象建不出来"时降级；建得出来却抢不到就是有人在跑，整批 `SKIPPED_LOCKED`，不许降级蒙混）。重叠根（`D:\a` 与 `D:\a\sub`）在父根那把锁上撞车。锁在 `Release-OutputMutex` 里统一释放，与输出根互斥量共用 `finally`。LOCKED 文案按模式区分（"输出根"/"源目录"）。
- 发布改走 `lib\Fbe.Common.ps1` 的 `Publish-FileAtomically`：默认只创建不覆盖（`File.Move` 目标存在即失败，天然原子），`-Overwrite` 且非无主产物时才原子 Replace；目标在"判完不存在"之后被创建出来时按竞态收口——丢弃 partial、按既有产物重新判定、写 `file-publish-race-existing`，绝不覆盖。
- `$allowReplace` 的计算挪到删清单之前：清单刚被删掉时 `Test-Path` 只会说"没有清单"，会把"有清单可覆盖"误判成"无主产物"（这一版改发布时才暴露出来的顺序依赖）。

### 测试
- `Test-Image-Source-Output.ps1` 24 → 27 项：新增「source 模式输入根锁」用例——测试进程先占住同名互斥量（Global，失败则 Local），断言整批 `SKIPPED_LOCKED`、源目录零产物；释放后再跑同一批必须 `SUCCESS` 且产出 1 个产物，证明拦下来的是锁而不是别的副作用。
- 回归：`Test-Image-Regression` 36、`Test-Image-Format-Safety` 25、`Test-Image-Metadata` 11、`Test-Image-Tiff` 21、`Test-Image-Bmp` 17、`Test-Image-Heif-Avif` 16、`Test-Image-Filename` 10、`Test-Image-Timeout` 8、`Test-Image-Environment`、`Test-Publish-Atomically` 9、`Test-Queue-Machine-Interface` 38 全绿。

**验证**：`dotnet build -warnaserror` 0 警告 0 错误；`selftest` 187/187、`selftest --engines` 209/209；`Test-Docs-Consistency` 43/43；改动的 `.ps1` 在 pwsh 7.6 下解析 0 错误、BOM 保留。


## V3.29.27 — 图片并发面前半：重叠输入去重、输出卷预检、APNG fail-closed（2026-12-08）

复审清单里图片并发面的前三条（后半是输出根互斥与探测下放 worker，另开一版）。三条都指向同一类问题：**失败发生在不该发生的地方，而且失败理由与真实原因无关**。

### 修正
- 重叠输入按完整路径去重（`Compress-Image.ps1`）。`-InputPath a,a\sub -Recursive` 会让 `sub` 下的文件被枚举两次；worker 按源 `FullName` 认领切片、序号却按条目顺序分配，后一条覆盖前一条的序号，收尾时缺行补成 `FAILED`。现在扫描过滤之后用 `HashSet[string]`（`OrdinalIgnoreCase`）按 `FullName` 去重、保留首次出现的根标签与相对路径，丢弃数写 `batch-input-duplicates-merged`（WARN，payload `dropped` / `remaining`）。
- 输出卷磁盘预检。编码前按去重后的计划估算需求：`max(512 MB, 源总量 × 60%)`（`Get-RequiredOutputBytes`），用 `[IO.DriveInfo]` 读目标卷可用空间（`Get-OutputFreeBytes`，UNC 与无盘符返回 `$null`）。不够：`batch-disk-space-insufficient`（ERROR，带 `freeBytes`/`requiredBytes`/`outputDir`/`plannedCount`/`sourceBytes`）+ 控制台两行红字 + `exit 2`；够用：`image-disk-space-ok`（DEBUG）；读不到：`image-disk-space-unknown`（WARN）并继续。只在父进程（非 worker）且确有产物计划时执行。
- APNG 判定 fail-closed。`Test-PngHasAnimationControl` 改为三态 `animated` / `static` / `unknown`：读不满 8 字节、签名不是 PNG、chunk 头读不满、`length` 越界（<0 或 >8 MB）、1 MB 窗口内走不到 IDAT、`catch` 全部判 `unknown`；调用点改成 `if ($apngState -ne 'static')` 就 `SKIPPED_ANIMATED_OR_MULTIPAGE`，reason 分「含 `acTL`」与「无法确认是否 APNG」两种。以前异常路径 `return $false`，读不动的 PNG 会被当静态图编码，APNG 静默丢帧。

### 测试
- `Test-Image-Format-Safety.ps1` 16 → 25 项：新增用例「APNG 无法确认」（构造 IHDR 后塞 >1 MB `tEXt`、首个 IDAT 落在 1 MB 之外的**合法** PNG，断言判 `SKIPPED_ANIMATED_OR_MULTIPAGE`、reason 含「无法确认」、零产物、exit 0）与「磁盘预检」（断言 `image-disk-space-ok` 的 `requiredBytes` 恰为 512 MB 下限、`freeBytes > 0`、不出现失败事件、exit 0）。
- `Test-Image-Source-Output.ps1` 21 → 24 项：新增「重叠输入去重」用例（两个重叠输入根 + `-Recursive`，断言报表恰 2 行、`batch-input-duplicates-merged` 存在、exit 0）。该用例经一层临时启动脚本传数组参数——`pwsh -File` 不能把多个 token 绑到 `[string[]]`，测试辅助函数因此加了 `-ScriptPath`。
- 回归：`Test-Image-Regression` 36、`Test-Image-Metadata` 11、`Test-Image-Tiff` 21、`Test-Image-Bmp` 17、`Test-Image-Heif-Avif` 16、`Test-Image-Filename` 10、`Test-Image-Environment` 均 exit 0。

**验证**：`dotnet build -warnaserror` 0 警告 0 错误；`selftest` 186 PASS / 1 SKIP、`selftest --engines` 208 PASS / 1 SKIP——两项 SKIP 都来自本机 `File.Delete` 被虚拟化（`--strict-skip` 因此不通过，与本次改动无关，`ProbeDeleteWorks` 按设计降级）；`Test-Docs-Consistency` 43/43；改动的 `.ps1` 在 pwsh 7.6 下解析 0 错误、BOM 保留。


## V3.29.26 — 自我复核的四条修正（2026-12-08）

V3.29.25 落地后把那份 diff 当外部提交重新审了一遍，发现四处"改对了方向但没收干净"的地方。

### 修正
- `RunningJob.CancelRequestedUtc` 去掉 setter（`EngineRunner.cs`）。上一版只把类型换成 ticks + Interlocked，写点却有三处：`RequestCancel` 用 `MarkCancelRequested`，而"启动时取消文件已存在"和"循环里 ct 取消"仍是赋值。`Interlocked.Exchange` 的赋值语义是覆盖，并发下会把宽限起点往后推、延迟强杀。现在三处统一，setter 删除，"后写覆盖先写"写不出来。
- `Invoke-Pipeline.ps1` 的 `Invoke-Child` 读流加界。上一版只给 `WaitForExit` 超时，读流仍是裸 `GetResult()`；进程不可终止时 `Kill` 之后管道不关闭，读流会把超时重新变成永久挂起。改成 `[Task]::WaitAll(10s)`，按 `RanToCompletion` 取结果，未读完时在日志头注明"输出可能不完整"。
- `Modes` 改成逐条拒收 + 告警。坏条目只丢自己，`Modes.LoadWarning` 汇总"谁、为什么"，`QueueService` 构造时写 `modes-entries-skipped` 事件；一条都收不下才退回 `Modes.BuiltIn`。`docs/CODE-MAP` §11、`queue/README` 同步说明。
- `docs/CODE-MAP.md` 版本归属：`movie = @{ I = 22; P = 24 }` 实际由 V3.29.24（`3d74d4e`）引入，文档错写成 V3.29.25。
- `QueueStore.Save` 回退分支注释改成实话：能治"文件系统不支持 Replace"，治不了"目标被占用"（同一把锁会拦住后面的 `Move`）。被占用时仍是保存失败，`.tmp` 已清、旧快照留在 `.bak`、下次 `Load` 从 `.bak` 读回。
- `.github/workflows/pr.yml` 新增 `engines` 作业：`choco install ffmpeg` 后跑 `selftest --engines`（不要求零 SKIP，硬件相关项按 SKIP 处理），PR 阶段就能挡住引擎侧回归。

### 自检
- 新增一条"坏条目逐条拒收、好条目保留（并说明跳过了谁）"，186/208 → 187/209；`queue/README`、`CODE-MAP`、`QUICKSTART`、根 `README` 计数同步。

**验证**：`dotnet build -warnaserror` 0 警告 0 错误；`selftest` 187/187、`selftest --engines --strict-skip` 209/209；`Test-Docs-Consistency` 43/43；`Test-Queue-Machine-Interface`、`Test-Publish-Atomically`、`Test-RepairManifest-Roundtrip`、`Test-Audio-Encode`、`Test-Regression`、`Test-Media-Contract` 全通过；改动的 `.ps1` 在 pwsh 7.6 与 5.1 下解析 0 错误、BOM 保留。


## V3.29.25 — 复审 Should fix 第二批（2026-12-08）

同一轮只读复审里除 8 条 Must fix 之外的剩余项，按"并发正确性 → 数据校验 → 引擎 → 门禁"分四组落地。

### C# 并发（A 组）
- `EngineRunner.ForceKill`：`KillAttempted` 的"检查再置位"改 `Interlocked.CompareExchange`。UI 手动强杀与 worker 宽限超时会同时进来，以前两个线程都能通过检查，重复 `TerminateJobObject`/`Kill` 同一棵树。
- `RunningJob.CancelRequestedUtc`：`DateTime?` 是 16 字节结构，跨线程读写可能读到撕裂值。改 `long` ticks + `Interlocked`，并补 `MarkCancelRequested`（等价 `??=`，并发下保留最早一次）。
- 作业对象工厂移进 `try`：`new Process{}` 之后才调工厂，工厂抛异常时 Process 句柄无人释放。
- 强杀后清理临时产物：`Thread.Sleep(20)×100` 改 `await Task.Delay`。它跑在派发线程的 `finally` 里，原来最多把下一批拖住 2 秒。
- `QueueService.CancelBatch` / `Shutdown`：读 `_runningGroup` 进 `_gate`（写点在锁内），消除与 worker 收尾置空的竞态。
- `CleanupRegisteredTemps` 相应改为 `CleanupRegisteredTempsAsync`，自检调用点走 `GetAwaiter().GetResult()`。

### 数据层（B 组）
- `modes.json` 的 `videoMinGainPercent` / `audioMinGainPercent` 改可空 + 按 `kind` 必填校验：漏写不再静默变 0（0% 门槛 = 几乎不跳过、整批重编码），并校验 0..100。
- `kind` 解析后加 `Enum.IsDefined(kind) && kind != MediaKind.None`：`Enum.TryParse` 会把 `"999"` 收成未定义值、`"None"` 本身是合法枚举。
- `QueueStore.Save`：`File.Replace` 遇 `IOException`/`UnauthorizedAccessException`/`PlatformNotSupportedException` 时回退"旧文件 → `.bak` + 临时文件 → 目标"，兜底失败则删 `.tmp` 再抛（以前整次 Save 失败且 `.tmp` 残留）。
- `PreflightService`：建目录与 `RunProcess` 进 `try`，技术性失败降级为 `Unavailable`（契约是"预检失败只降级不阻断"），取消仍原样冒上去。

### 视频引擎（D 组）
- 低收益重试的 `<base>.partial.retryN.mp4`：`Register-QueueTemp` 登记 + 两处源扫描排除正则补 `(?:\.retry\d+)?`。以前只登记主临时文件，强杀/掉电后重试残留会被下次当新源重压。
- `SKIPPED_AMF_10BIT` 进 summary（`amf10BitSkipCount`）并单独留 WARN：显式 `-Encoder amf-hevc` 遇 10-bit 源整片跳过，以前汇总上完全看不出来。

### 音频引擎（F 组）
- `portable-aac` 补 `-map 0:v -c:v copy -disposition:v:0 attached_pic`：M4A 用 covr 携带封面，以前静默丢掉。`compact-opus` 不映射并在注释里写明原因（Ogg 容器不接收独立视频流）。
- 无损白名单补 `tak`/`als`/`shn`：这三个以前被判"有损源"，`archive` 预设直接 `SKIPPED_ALREADY_LOSSY`。

### 脚本与门禁（G/H 组）
- `Search-Logs -ExportCsv`：`Source`/`Message`/`Details` 等列以 `= + - @` 开头时加前导单引号（Excel 公式注入）。
- `Invoke-Pipeline.Invoke-Child`：加 30 分钟有界等待，超时强杀并返回 `-1`（原来 Build/SelfTest/Docs/Publish 任一卡死就永久挂起）。
- 测试判定补"零断言 + 非零退出 = FAIL"：堵"脚本静默 `exit 1` 但没打 `[FAIL]`"被记成 OK 的假绿；有 `[PASS]` 行的脚本仍按文本判定，避免误伤"最后一次原生调用退出码"。
- `Repair-ResumeManifest`：临时文件改唯一名 + `File.Move(overwrite)`，并发修复不再互相覆盖同一份 `<清单>.partial`。
- 主流水线 Build 开 `-warnaserror`，同时消掉 `Program.cs` 的 CS8604（`stateDir!`）。
- `Test-Docs-Consistency` 新增 3 条"设计对齐"断言：`queue/modes.json` 电影 QP 是 22/24、引擎内存在 `movie = @{ I = 22; P = 24 }` 映射、三份文档都写了 22/24。40 项 → 43 项。

### 自检
- 新增三条模式数据断言（合法对照组、漏写门槛必填项、`kind=999`/`None`），`SelfTest` 声明 183/205 → 186/208，`queue/README`、`CODE-MAP`、`QUICKSTART`、根 `README` 的计数同步。

**仍未做**：review 里的图片并发面（source 模式 TOCTOU、重叠输入 FullName 去重）、`Compress-AudioForUpload` 整段重构（per-file try + 原子发布 + 超时 + 多音轨告警）、`Compress-Video` 编码路径统一走 `ArgumentList`、AMF 续跑按 `actualEncoder` 决定比较项、`Search-Logs` 内存口径、`pr.yml` 纳入引擎测试。这些改动面更大，留待下一轮单独做。

**验证**：`dotnet build -warnaserror` 0 警告 0 错误；`fbe-queue selftest` 186/186、`selftest --engines --strict-skip` 208/208；`Test-Docs-Consistency` 43/43；`Test-Publish-Atomically` 9/9；`Test-Regression` 全通过；`Test-Audio-Encode` 23/23、`Test-Audio-Routing` 15/15；`Test-Image-Source-Output` 21/21；`Test-Media-Contract` 64/65（1 条既有 WARN）；`Test-Queue-Machine-Interface` 38/38；`Test-RepairManifest-Roundtrip` 7/7；改动的 `.ps1` 在 pwsh 7.6 与 5.1 下语法解析 0 错误。


## V3.29.24 — 复审 8 条 Must fix 落地（2026-12-08）

一轮只读全仓复审（设计 + 实现 + 五轴 code review）挑出的 8 条 Must fix，逐条修掉。改动集中在跨线程/跨进程边界、反序列化合法性、以及"文档说做了、实际只在一个入口做"的漂移。

- **入队管道（安全）**：`QueueTui.PipeServerLoop` 在 Windows 上带 `PipeOptions.CurrentUserOnly`，单连接读超时 10 s、单行长上限 32 KiB（`ReadBoundedLineAsync`）。以前默认 DACL 下本机任意进程都能提交路径；`maxInstances=1` 时一个只连不发的客户端会把后续 `fbe-queue add` 全部卡死。
- **引擎日志（正确性）**：`EngineRunner.LogLine` 改进程内 `lock` 串行 + `FileShare.ReadWrite`，写失败累计 `LogWriteFailures` 并留 Debug 痕迹。以前 stdout/stderr 两路 `DrainAsync` 并发 `File.AppendAllText`，撞 `IOException` 后被 `catch {}` 吞掉，日志静默丢行。
- **快照反序列化（正确性）**：`QueueStore.Load` 反序列化后走 `NormalizeAndValidate`：显式 `null` 集合归一化成空集合，越界整数枚举与超过 64 MiB 的快照判损坏并隔离退 `.bak`；`QueueSnapshot.SchemaVersion` 默认值从"当前版"改成 0（缺字段的旧快照走迁移，不再被判成已是最新），`Save` 统一盖当前版本。
- **图片引擎（正确性/完整性）**：`-WhatIf` 不再无条件建输出目录（`Compress-Image.ps1` 的输出根解析分成 dry-run 与真实两条路）；发布前删规范清单与产物旁 `<dest>.image-batch.json`，对齐视频引擎，避免换过 `-ManifestDirectory` 后 `Get-ExistingManifestPath` 回退读到上一版指纹。
- **音频引擎（正确性）**：主循环加 per-file `try/catch`：建目录、删 partial、取文件、写 sidecar、写事件的异常只把本文件记 `FAILED`（新增 `file-exception` 事件），循环继续，报表与 summary 照写。视频有 `Invoke-One` 这一层，音频以前没有。
- **原子发布（完整性）**：`Publish-FileAtomically` 的回退路径先试 `[IO.File]::Move(src,dst,$true)`（同卷含 exFAT/SMB 上就是一次改名，不存在"目标短暂消失"的窗口），不支持时才走备份舞步；目标缺失且发现 `.fbe-bak-*` 时先把备份移回并记 `publish-backup-recovered`。
- **电影 QP 对齐（设计↔实现）**：`Compress-Video.ps1` 补 profile→AMF QP 映射（movie=22/24，live/mmd=24/26），仅在调用方未显式传 `-AmfQpI/-AmfQpP` 时生效。以前 22/24 只由 `queue/modes.json`→`EngineRunner` 传入，直调 `-Profile movie` 与 `Run-NightBatch.ps1` 实际跑 24/26；已有 24/26 电影产物由既有的 `isQpMigrationTarget` 宽限放行，不会整库重压。
- **自检**：新增两条"快照健壮性"断言（null 集合归一化、越界枚举隔离），181/203 → 183/205；`queue/README`、`CODE-MAP` 的 `queue-selftest` 标记与正文数字、`QUICKSTART`/根 `README` 的计数同步。

**未包含**：review 里的 Should fix（ForceKill 非原子守卫、图片 TOCTOU/旧清单以外的并发面、`Search-Logs` 导出公式注入、`-warnaserror` 门禁、`Search-Logs` 内存口径等）留待下一轮；本清单只落在 Must fix。

**验证**（本机真机跑）：`dotnet build` 0 错误（仅 `Program.cs` 既有 CS8604 警告）；`fbe-queue selftest` 183/183、`selftest --engines --strict-skip` 205/205；`Test-Docs-Consistency` 40/40；`Test-Publish-Atomically` 9/9（新增孤儿备份回收两条）；`Test-Video-Qp-Grace` 4/4（新增"movie 默认真的产出 22/24"）；`Test-Regression` 全通过；`Test-Image-Source-Output` 21/21；`Test-Audio-Routing` 15/15、`Test-Audio-Encode` 23/23；`Test-Media-Contract` 64/65（1 条既有 WARN）；`Test-Queue-Machine-Interface` 38/38。手动核过两处副作用：`-WhatIf` 不再建输出目录；换 `-ManifestDirectory` 覆盖发布后产物旁 legacy 清单被清掉。改动的 `.ps1` 在 pwsh 7.6 与 5.1 下语法解析均 0 错误。

## V3.29.23 — 快照 SchemaVersion 参与加载判定（2026-12-07）

`QueueSnapshot.SchemaVersion` 一直只写不读。旧版 exe 碰上新版队列写的快照时，会按旧模型反序列化（未知字段丢掉），下一次 `Save` 把新字段永久写没——队列看起来"空了"或历史批次缺字段，且没有任何提示。

- `QueueStore.CurrentSchemaVersion` 作单一来源，`QueueSnapshot.SchemaVersion` 默认值改为引用它。
- `Load` 读到更高版本：抛 `QueueSchemaTooNewException`，消息带文件版本与所需版本；**不**隔离原文件、**不**退 `.bak`、**不**返回空快照。`Program.Main` 在解析完状态目录后立刻验一次，进 TUI / 入队之前就退出 2。
- 读到低版本：`MigrateLocked` 补版本号并保存，迁移前内容由 `File.Replace` 自动留成 `.bak`，同时记 `snapshot-migrated` 事件。以后升版在这一个函数里逐级补字段。
- `SelfTest` 新增两条"快照版本"断言：过高拒绝且原文件字节不变、无 `.corrupt-*`；过低迁移后内存与磁盘版本都是当前值、`QueueId` 保留、`.bak` 存在。179/201 → 181/203。

**验证**：`dotnet build` 0 警告 0 错误；`selftest --strict-skip` 181/181；`selftest --engines --strict-skip` 203/203；`Test-Docs-Consistency.ps1` 40/40；手工用 schemaVersion=9 的快照跑 `fbe-queue status` → 退出 2、原文件保留。

## V3.29.22 — 清单主目录与日志目录解耦（2026-12-07）

以前集中清单按"派发那一刻的日志目录\manifests"现算。F10 改一次日志目录，清单就跟着搬家：旧位置的清单留在原地、新 job 找不到，整批产物判 `SKIPPED_UNTRACKED_EXISTING`，续跑等于丢了。

- `QueueSnapshot` 新增 `ManifestDirectory`；新文件 `ManifestPaths` 负责解析：快照里记的 → `<日志>\manifests` 已有 `*.json`（升级种子，存量清单就在这）→ `%LOCALAPPDATA%\FFmpegBatchEncoder\manifests`。启动时解析一次写回快照，之后与日志目录无关。
- `EngineRunner` 源目录模式的 `-ManifestDirectory` 改传这个固定目录；派发前先建目录，建不出来整批不派发并把原因写进 `ErrorTail`（不静默降级）。
- `QueueService` 构造时解析并持久化；新增只读属性 `ManifestDirectory`。
- `SelfTest`：改写两条"清单落点"断言（固定主目录、改日志目录后不变），新增"解析优先级"一条；176/195 → 179/201。自检把默认根钉到临时目录（`ManifestPaths.RootOverride`），不再依赖用户 `%LOCALAPPDATA%` 是否可写。
- 顺带修掉一处陈旧计数：`EngineCheckCount` 在 3.29.21 时声明 195，实测 198（三条引擎侧断言只在特定批次状态下才加），现按本机实测 200 对齐。
- 历史中央目录读取链（`LegacyManifestDirectories`）仍未做，随 R3 与契约读取层一起加；当前读取链是"主目录 → 产物旁 sidecar"，三引擎一致。

**验证**：`dotnet build` 0 警告 0 错误；`selftest --strict-skip` 179/179；`selftest --engines --strict-skip` 201/201；`Test-Docs-Consistency.ps1` 40/40；媒体契约 64 PASS / 1 WARN / 0 FAIL。

## V3.29.21 — 音频清单读回退（2026-12-07）

V3.29.20 把集中清单扩到音频时漏了读回退：升级后第一次续跑，产物旁的旧 `.audio-batch.json` 不被读，已编码音频全部变成 `SKIPPED_UNTRACKED_EXISTING`（exit 1）；视频/图片同场景是 `SKIPPED_EXISTS`。

- 音频引擎新增 `Get-ExistingAudioManifestPath`：集中目录找不到就回退产物旁的旧 sidecar（与视频 `Get-ManifestFilePath`、图片 `Get-ManifestPath` 同形）。三态判定改用它，"有没有本工具清单"不再只看规范位置。
- 集中清单发布成功后清掉旁车旧 sidecar（与视频引擎同口径）；否则集中目录被清空后，回退会读到上一版产物的指纹，把新产物判成 `SKIPPED_STALE_EXISTING`。
- 编码参数、产物命名、清单格式与 `kitVersion` 均未变；外部输出模式行为不变（清单本来就在产物旁）。
- `Test-Audio-Encode.ps1` 21 → 23：Run M（旧旁车 + 空集中目录 → `SKIPPED_EXISTS`、产物字节不变）、Run N（`-ManifestDirectory` + `-Overwrite` 发布后旁车旧清单已清、集中 1 份）。
- `VERSION.txt`、README、QUICKSTART、CODE-MAP、CLI 文档、`queue/README`、PROJECT-PLAN 同步；`ARCHITECTURE-V3.30` 的 P1-1 标记为已修。

**验证**：`Test-Audio-Encode.ps1` 23/23；`Test-Docs-Consistency.ps1` 40/40。本轮只改引擎脚本与文档，未重跑 `dotnet build` / `selftest`。

## V3.29.20 — 收掉四类遗留项 + TUI 版本号与拖入路径（2026-12-07）

V3.29.19 交付时列了四条"仍未做"的开放项，这版把它们做完；另外处理两条用户反馈。编码参数与队列状态机不动。

**无主同名产物规则三引擎统一（原开放项 ②）。**

- 音频/图片引擎新增 `-ReplaceUntracked`。源目录模式下，目标已存在但没有本工具清单时，`-Overwrite` 不再覆盖（与视频 V3.29.17 一致），只有 `-ReplaceUntracked` 放行；外部输出目录仍归本工具，`-Overwrite` 直接覆盖。
- 队列 `EngineRunner` 对三种媒体都在 `source` 模式派发 `-ReplaceUntracked`；`BatchSettings.VideoReplaceUntracked` 保留原名（不破坏已持久化状态），语义改为三类通用。

**集中清单目录扩到三引擎（原开放项 ④）。**

- 音频/图片新增 `-ManifestDirectory`：源目录模式下清单集中到 `<日志根>\manifests`，文件名 = 产物名 + 产物绝对路径哈希，后缀各自保留（`.audio-batch.json` / `.image-batch.json`）；读清单时集中目录找不到会回退产物旁的旧 sidecar。
- 队列对所有媒体在 `source` 模式都传该参数。**混合批次同一条规则**：按类型分组派发、共用同一个 `manifests\`，靠后缀区分；不再有"只有纯视频批次才集中"的例外。
- 图片并发 worker 通过作业文件继承 `manifestDirectory` / `replaceUntracked`，避免 worker 把清单写回素材目录。

**公共能力继续抽取（原开放项 ①）。**

- `lib\Fbe.Common.ps1` 新增 `Get-FileSha256`、`Test-FileFingerprint`、`Write-TextFileAtomically`、`Write-JsonFileAtomically`。
- 音频的指纹复核与 sidecar 写入、图片的清单写入改为调用公共实现；视频保留任务内的原生加速哈希（同一契约，性能优先）。取消检查点仍按各引擎阶段语义保留（视频有解码验证前后两个点、音频在发布前、图片在每图边界），没有强行合并。

**CI 分层（原开放项 ③）。**

- 新增 `.github/workflows/pr.yml`：PR 在 GitHub 托管 Windows Runner 上跑构建（`-warnaserror`）、核心自检、文档契约、全脚本语法解析；不执行 FFmpeg/libvips 集成测试，也不碰自托管机器。`pipeline.yml` 仍只在 main 与手动触发。

**TUI 显示版本号。**

- `Program.AppVersion` 从 `VERSION.txt` 读取（构建时拷到输出目录，向上最多找 6 级，找不到显示 `dev`），标题为 `FFmpeg Batch Queue V3.29.20 — 状态 <目录>`，F1 帮助第一行同款，`help` 页头也带版本。

**拖入路径兜底。**

- 终端把拖入的文件当逐键输入送入时（没有 Enter），TUI 先缓冲可打印字符，90ms 无后续才结算：整段能解析成现存路径就按拖入入队，否则按原来的字母热键逐个执行。此前路径里第一个能映射的字母可能直接触发取消/退出，其余字符被丢弃，表现为"拖进去没反应"。

**测试与文档。**

- `Test-Audio-Encode.ps1` 19 → 21 项（无主产物 `-Overwrite` 跳过 / `-ReplaceUntracked` 替换；`-ManifestDirectory` 集中清单）。
- `Test-Image-Source-Output.ps1` 新增"集中清单与无主产物"3 项断言（21 项）。
- `SelfTest.cs` 两条既有断言改写为三类媒体口径（计数仍 176 / 195）。
- `VERSION.txt`、README、QUICKSTART、CODE-MAP、CLI 文档、`queue/README` 同步；`REVIEW-HISTORY` 记录本轮取舍。

**验证**：`dotnet build` 0 警告 0 错误；`fbe-queue selftest --strict-skip` 176 PASS；`Test-Docs-Consistency.ps1` 38/38；音频 21/21、图片源目录 21/21、图片元数据 11/11。

## V3.29.19 — 修掉 V3.29.15 静态审阅的五条：IPC 协议、音频发布/指纹、CLI 参数、文档契约（2026-12-07）

5 条发现全部在当前代码上复核成立（其中 `--overwrite` / `--replace-untracked` 已在 3.29.17/18 补过透传，但 `--chunk-size` / `--order` / `--audio-fallback` 一直在管道里蒸发）。这版只修接口边界，不动编码参数、不动队列状态机。

**P1：CLI → 运行中 TUI 的命名管道改成显式请求/回执。**

- 新增 `Program.QueueAddRequest` / `QueueAddResponse` 两个记录，替换匿名对象与"回一行自由文本"。请求体带全 `paths/mode/output/outputMode/chunkSize/overwrite/order/audioFallback/forceUnstable/replaceUntracked`——同一条 `add` 命令，有没有 TUI 在跑结果一致。
- 服务端 `QueueTui.HandleAddRequest` 先校验再应用：未知模式、非法 `--chunk-size`/`--order`/`--audio-fallback`、`--out` 与 `--here` 同给、输出方式未定——任一命中都整批拒绝（`Success=false`），不再"记一条日志后拿旧设置继续入队"。
- 回执带 `AcceptedCount`/`RejectedCount`/`BatchCreated`/`Appended`/`Errors`。CLI 退出码按回执给：`0` 有入队（或有拒绝明细）、`1` 全部被拒、`2` 请求本身失败——"连上管道"不再等于成功。
- 自检新增 6 项：未知选项报错、真实命名管道一来一回（回显请求体 + 解析回执）、回执→退出码口径、另一端忙时 5 秒内放弃（不能永久挂住）、服务端先应用后入队、非法参数/输出方式未定即拒绝且不建批。

**P2：音频发布与视频共用 `Publish-FileAtomically`（`lib\Fbe.Common.ps1`）。**

- 目标不存在：同目录移动；目标存在：优先 `File.Replace`（任意时刻目标完整）；`PlatformNotSupported`/`IOException`/`UnauthorizedAccess`：备份旧文件 → 移动新文件，失败则删半截目标并回滚备份，回滚也失败就保留备份路径并写 `publish-rollback-failed`。
- 视频的 `Publish-Output` 换成同一份实现（`publish-replace-fallback` / `publish-rollback` / `publish-backup-orphan` 事件名不变），删掉那段重复实现。音频以前只有裸 `File.Replace`——exFAT/FAT32 移动硬盘与部分 SMB 共享上的覆盖发布会直接失败。
- 新增 `Test-Publish-Atomically.ps1`（7 项）：直接、拒绝、原子替换、`-ForceFallback` 回退、移动失败回滚、备份前提失败不动旧文件、源缺失拒绝。真实的 exFAT/SMB 造不出来，回退用显式测试缝触发。

**P2：音频源指纹补到与视频/图片同强度。**

- 编码开始前取基准长度/mtime/**SHA-256**；发布前三者一起复核（以前只比前两项，"同字节数、同 mtime"的改写完全隐形）。
- sidecar 的 `source.sha256/length/lastWriteUtcTicks` 记**编码前基准**，不再在发布后重算——否则源在编码期间被改写时，产物来自旧内容而 sidecar 为新内容背书，下次续跑会把不一致的产物判成 `SKIPPED_EXISTS`。
- `Test-Audio-Encode.ps1` 新增两项：`-Overwrite` 覆盖发布（产物内容更新、sidecar 换新源、无备份残留）；编码期间把源换成同字节数、同 mtime 的另一段音频 → `FAILED`（"编码期间源文件已变化"）且零产物。19 项全绿。

**P3：CLI 未知选项直接报错。**

- 只有 `--force-unstable` / `--json` / `--engines` / `--keep` / `--strict-skip` 这几个纯开关允许落进 `Flags`，其余以 `-` 开头的词一律报"未知选项"并提示 `fbe-queue help`；新增 `--` 分隔符，路径本身以 `-` 开头时先写 `--`。
- `help` 补齐 `--audio-fallback`、`--keep`/`--strict-skip`/`--work`、`--output`/`--same-dir`/`--source`/`--replace-original` 别名——以前 `--audio-fallback` 能解析但帮助里查不到。

**P3：文档同步与文档契约。**

- `docs/CLI-AND-TUI-USAGE.md` 的适用版本从 V3.29.13 追到 V3.29.19；`CODE-MAP` 行号基准同步。
- `queue/README.md` 导入过滤段落里误粘进去的音频兜底选项说明已删（那段把一行正文撑成两行、语义断裂）；补一段"已有 TUI 在跑时 add 的请求体与退出码"。
- `Test-Docs-Consistency.ps1` 34→38 项：任何 `.md` 的"适用版本/适用基线/行号基准"必须等于 VERSION；关键文档不许出现"选项说明被缩进粘进正文"的行、代码围栏必须成对；`queue/README` 选项表不许有解析器不认识的幽灵选项；解析器每个长选项都必须出现在 `fbe-queue help`。

自检计数 170/189 → 176/195；测试脚本 48 → 49 个。

## V3.29.18 — 危险开关统一成一次性：`--overwrite` 不再粘住（2026-12-07）

V3.29.17 之后剩下一条不自洽：`-y --overwrite` 是一次性的、`--replace-untracked` 是一次性的，而 `add --overwrite` 会写默认设置。用户口径：统一。现在**覆盖类开关一律只作用于这次建的批次**。

- `ApplyOverrides` / `ApplyOverridesTo` 不再接受 `overwrite`：它只负责模式、输出方式/根、分块、顺序、音频兜底这些"位置类"覆盖。覆盖语义挪到新增的 `OneShotOverrides(service, overwrite, replaceUntracked)`，返回"整份默认设置 + 这几面旗"的克隆，只交给本次 `QueueService.Add`。
- 四条入口行为一致：`add`（本机开队列 / 走命名管道）、`-y` 无人值守、交互式 TUI 带路径启动（`QueueTui.OneShotFlags`，只在"这次建出第一个批次"时生效，建成即作废；`add` 走管道时请求体同时带 `overwrite` 与 `replaceUntracked`）。
- `--overwrite` 现在是显式的解析结果（`ParsedArgs.Overwrite`），不再混在 `Flags` 里。
- 带 `--overwrite` / `--replace-untracked` 但没给路径地启动 TUI：打出"只作用于这次入队建的批次，本次没有任何东西会被覆盖；要长期覆盖请按 F10"，TUI 照常启动——不静默、也不拦。
- 为什么这么统一：这两个开关的效果都是**不可逆地替换别人/自己已有的文件**。粘在默认设置里，之后每一次运行（包括计划任务、包括别人接手这台机器）都会继续覆盖，而没有任何入口会把它清零；"位置类"设置粘住顶多写错目录，覆盖类粘住是丢数据。要长期覆盖，走 TUI 的 F10 显式设置——它在界面上看得见，也随时能改回来。
- 自检：重写两条断言（`-y` 只还原位置/模式；`一次性覆盖` 断言 `OneShotOverrides` 同时给出 `overwrite` + `replace-untracked` 而默认设置一位不变），计数仍是 170 / 189；`--overwrite` 的解析也并进现有那条命令行断言。

## V3.29.17 — 「输出到源目录」与「覆盖源文件」分开，并给无清单产物一个显式放行（2026-12-07）

按用户确认的三条口径补的：命名要能区分「输出到源目录」和「覆盖源文件」，无清单产物要有一个显式覆盖开关，清单集中目录维持随日志目录。编码参数、产物命名、清单 `kitVersion` 与清单格式都没动。

**W1（命名）三个概念在命令与文案上分开。**

- 以前的说法混在一起：`--here` 的 help 写"写在源文件旁（不覆盖）"，F10 面板写"源文件旁"，`--overwrite` 只写"覆盖"。用户看到"源文件旁 + 覆盖"很容易读成"覆盖源文件"，而这套工具里源文件**永远只读**。
- 修法：输出方式一律叫「输出到源目录（产物另起名 `<原名>.hevc.mp4`）」（`OutputModeText`、TUI 状态栏、F10 两项、预检/队列的"还没选输出方式"提示、`status` 回显同步）；`--here` 与 `--overwrite` 的 help 各自写明作用对象是产物。`--overwrite` 的语义没变，只是不再含糊。
- 新增 `--replace-source` / `--replace-original`：**明确拒绝**并解释三个概念。以前这种参数会落进"未知参数"分支被静默吞掉——用户以为在替换原片，实际什么都没发生，是最糟的一种"看着成功"。

**W2（新开关）显式覆盖"没有本工具清单的同名产物"。**

- 引擎新增 `-ReplaceUntracked`（只有源目录输出下有定义，外部输出下给 `Write-Warning` 说明后按未指定处理）。它是 V3.29.16 那条"里外都不覆盖"规则的唯一出口：`-Overwrite` 只覆盖有清单的产物，`.hevc.mp4` 旁边那个没有清单的同名文件默认继续逐文件跳过（它可能是真正的源）。
- 替换走原有发布路径（临时文件 → `File.Replace`，失败回退到"先备份再移动"并回滚），替换后照常写回来源清单，下次续跑就是普通的 `SKIPPED_EXISTS`。事件 `file-replace-untracked`（WARN）。
- 队列新增 `--replace-untracked`：**一次性**，不写默认设置（`OneShotReplaceUntracked` 返回"默认设置的克隆 + 这一位"，只交给 `Add` 建这一批）。理由和 `-y` 的 `--overwrite` 一样：这种授权一旦粘住，之后每次运行都会悄悄替换来路不明的同名文件。只在视频 + 源目录输出下派发 `-ReplaceUntracked`，其它组合命令行逐字不变。交互式 TUI 没有"这一次"的入口，所以带这个参数启动 TUI 会直接报用法错，而不是收下后不用。

**W3（口径确认）清单集中目录仍默认随日志目录。** 代码不动，只在文档里把"`manifests\` 在哪、为什么不能随手清、清了会怎样"写成一句能查到的话。

**回归与验证。** 新增 3 项自检（`--replace-source` 明确拒绝 / `--replace-untracked` 只进本次批次设置 / `-ReplaceUntracked` 只在视频 + 源目录 + 开关打开时派发），核心 167 → 170、含引擎 189 不变。`Test-Video-Source-Output.ps1` 加"给了 `-ReplaceUntracked` 才替换无清单产物、替换后写回清单、源文件 SHA-256 不变、退出码 0"。实跑：`selftest --strict-skip` 170 PASS / 0 FAIL / 0 SKIP。

## V3.29.16 — 复核 V3.29.15：清单不再是整批开关、无人值守不再改默认设置（2026-12-07）

按 V3.29.15 的静态审阅逐条复核后修的 5 处（2 处设计、3 处实现）。编码参数、产物命名、清单 `kitVersion` 与清单格式都没动，改的只有队列侧的落点判定和引擎的碰撞/跳过判定。

**D1（P1）清单集中存放不再让源文件旁模式的整批重跑被拒。**

- `Assert-NoOutputCollision` 把"目标已存在但没有本工具清单"当成碰撞整批抛错。换了日志目录、清理过 `manifests\`、换机器或用另一台机器挂载素材重跑，同一批素材会因为一个已有产物找不到清单而整批被拒，一个文件都不编；`Invoke-One` 里本来写好的 `SKIPPED_UNTRACKED_EXISTING` 分支和"只删这一个输出文件后重跑"的提示永远走不到。
- 修法：碰撞预检只留"两个源写同一个目标"（那才是真的 1:1 破坏）。"目标存在但没清单"降为逐文件判定，且**给不给 `-Overwrite` 都跳过**——那个同名文件可能是用户真正的 `X.hevc.mp4` 源，`-Overwrite` 也不该替人做这个决定（此前是整批拒绝：保护在，可用性没了）。
- 读清单时集中目录找不到就回退产物旁的 sidecar；发布前把两份旧清单一起删掉，避免回退读到的旧记录留在原地。
- `Repair-ResumeManifest.ps1` 同步认集中清单：产物名拼不回来时按"源目录 + 产物绝对路径哈希"定位，哈希不符报 `SKIP_OUTPUT_NOT_FOUND`，不靠文件名猜。新状态补进 `-WhatIf`/报告的输出顺序（否则统计里"跳过 1"但一条都不打印）。

**D2（P2）`-y` 的覆盖不再写进持久默认值。**

- `RunHeadless` 走 `ApplyOverrides` → `service.UpdateDefaults`，`--overwrite` / `--out` / `--here` / 模式都会落到默认设置里，而代码里只有"设为 overwrite"没有清零。计划任务跑过一次 `--overwrite`，之后不带它的运行和交互式 TUI 都会继续覆盖已验收的产物。
- 修法：进门前留一份默认设置快照，收尾（正常结束、取消、预检阻断、异常）用新增的 `QueueService.RestoreDefaults` 原样还回去。它只写 defaults、不回写批次：批次设置在建批时已冻结留档，这一批实际按什么跑的不能被收尾改掉。

**D3（P2）模式词与"已存在的路径"的优先级。**

- 以前先判 `File.Exists/Directory.Exists` 再判模式。素材目录里恰好有 `anime` / `movie` / `photo` / `audio` 文件夹时，`fbe-queue anime D:\x -y` 会把模式丢掉，还把这个文件夹本身入队。
- 修法：首词是模式名、后面还跟着参数时模式优先；只有一个词时仍是"已存在就是路径"（`fbe-queue video` 指那个文件夹）。要入队同名文件夹写 `.\anime`。文档同时写明 `--here` 是"产物写在源旁、另起文件名"，不是"替换原片"。

**C1（P2）多行粘贴按行拆。**

- `SplitInputLine` 只把空格和 tab 当分隔符，`TryHandleDroppedText` 把整段粘贴原样交给它。Everything 的"复制完整路径"每行一个、不带引号，路径带空格会被拆碎、换行符会被粘进路径，整次粘贴判成"路径不存在"。自检只测了引号加空格的写法，所以一直是绿的。
- 修法：先按 `\r\n` / `\n` / `\r` 拆行；整行（去引号后）是现存路径就整行收下；否则回退到引号/空格拆分。

**C2（P3）集中清单的文件名封顶。**

- 集中写法比历史写法多 17 个字符，动漫的长文件名更容易顶到单路径组件 255 的上限。产物名超过 150 字符时头尾各留一段（`~` 连接），唯一性仍由哈希保证。实测 160 字的中文名 + 3 秒样片：清单名 185 字符，续跑仍判 `SKIPPED_EXISTS`。

**C3（P3）CI 上 SKIP 不再算通过。**

- `selftest` 新增 `--strict-skip`（或环境变量 `FBE_SELFTEST_REQUIRE_NO_SKIP=1`）：SKIP > 0 直接退出 1 并列出是哪几条。删除被虚拟化的环境里"取消回退删除 partial"会降级成 SKIP，不加这个开关那条回归在 CI 里等于没跑；`Invoke-Pipeline.ps1` 的 SelfTest 段默认带上它。

**回归与验证。** 新增 3 项自检（多行粘贴整行收下、同名词文件夹在场时模式优先、`-y` 覆盖后默认设置还原），核心 164 → 167、含引擎 186 → 189。`Test-Video-Source-Output.ps1` 加"集中清单可续跑 / 清单目录丢失时逐文件跳过 / 无清单目标不被 `-Overwrite` 覆盖且同批其它文件照常编"，`Test-RepairManifest-Roundtrip.ps1` 加集中清单定位与哈希不符两条，`Test-Media-Contract.ps1` 的源目录保护断言改为盯新的跳过事件。实跑：`selftest --strict-skip` 167 PASS / 0 FAIL / 0 SKIP；`Test-Video-Source-Output`、`Test-RepairManifest-Roundtrip`、`Test-Media-Contract`（64 PASS / 1 WARN）、`Test-Docs-Consistency` 全过；真机验证 `-y --overwrite --here` 跑完后 `queue-v1.json` 的 defaults 仍是 `skip`/`external`，批次设置是 `overwrite`/`source`。

**文档同步。** 自检计数 167/189、`queue-selftest` 标记、VERSION/README 标题、queue/README 的适用基线；queue/README 与 CLI 文档写明 `manifests\` 不能清、清了会逐文件跳过而不是整批拒绝，以及 `Repair-ResumeManifest.ps1` 现在认集中清单。

## V3.29.15 — 修 `-y` 的模式在前写法与源文件旁模式的非视频批次（2026-12-07）

V3.29.14 交付后按"代码 ↔ 文档"逐项复核，发现两处说的是做了、实际没做到。这一版只修这两个缺口，编码参数、产物命名与清单 `kitVersion` 不变。

**`-y` 的模式在前写法现在真的会跑。**

- `fbe-queue [模式] <路径...> -y` 是 V3.29.13 CHANGELOG 与 queue/README 写明的用法，但解析器一遇到首词是模式就固定落 `add`：打印"已新建视频批次"、退出 0，从头到尾没派发过一个文件，计划任务里等于空跑。实测 `fbe-queue video <路径> -y --here` 只建批次、零产物。
- 修法：模式分支里带 `-y` 且有路径时并入"路径优先"那一支（`Command=tui` + `InitialPaths`），由 `tui` 分支转 `RunHeadless`，与 `fbe-queue <路径> -y` 完全同一条路。不带 `-y` 仍是 `add`（只建批），`video -y` 这种没有路径的写法也不改语义。

**源文件旁模式的清单目录只给视频。**

- V3.29.14 的 `EngineRunner.BuildArguments` 只看 `OutputMode=source` 就追加 `-ManifestDirectory`，但只有 `Compress-Video.ps1` 声明了这个参数。音频/图片批次在源文件旁模式下直接以 `A parameter cannot be found that matches parameter name 'ManifestDirectory'` 起不来（exit=1、零产物）。实测 `fbe-queue audio <wav> -y --here` 复现。
- 修法：追加条件加上 `batch.MediaKind == MediaKind.Video`。视频行为不变，音频/图片回到 V3.29.13 的参数集。

**自检。**

- 新增 3 项：模式在前的 `-y` 解析成无人值守、模式在前不带 `-y` 仍是 `add`、音频源文件旁不传 `-ManifestDirectory`。核心 161 → 164，含引擎 183 → 186。
- `SelfTest` 增加 `SKIP` 档：本机文件系统把删除虚拟化时（`File.Delete` 不抛错、文件仍在，独立进程里 `DeleteFileW` 也返回 TRUE），`取消回退` 的"登记 partial 已删除"无从判定，降级为 SKIP 并写明原因；"产物与用户 partial 不被误删"仍照判。这类环境里真实编码的重试也会因此失败，属于环境限制，不是清理逻辑的缺陷。

**文档同步。** 自检计数 164/186、`queue-selftest` 标记与正文数字、VERSION/README 标题/CHANGELOG 三处版本号；queue/README 与 CLI 文档写明清单目录只对视频传、`-y` 两种写法等价。

## V3.29.14 — 拖入即入队、清单与日志同根、重试中取消的回归（2026-12-07）

承接 V3.29.12/13 的外部审阅：把两条"没有自动化用例"的缺口补成回归，另加三项队列体验改动。编码参数、产物命名、清单 `kitVersion` 与既有 CLI 行为不变。

**测试缺口收口。**

- `SelfTest` 新增"改日志目录后新派发走新目录、显式传入的目录优先"（V3.29.12 的修复此前只有人工验证），核心 157 → 161 项、含引擎 179 → 183 项。
- `Test-Video-MinGain.ps1` 新增"重试途中取消"用例：在 `low-gain-retry` 事件出现时置 `-CancelFilePath`，断言立刻收口为 `queue-cancelled`（`phase=post-retry`）、退出码 90、`result.json` 为 `cancelled`、不记 `low-gain-retry-failed` / `file-skipped-low-gain`、无 `*.retry*` / `*.partial*` 残留、零发布。37 → 47 项断言。

**TUI：从 Everything 拖入/粘贴即入队。**

- 终端（Windows Terminal / 新版 conhost）把拖放与粘贴都走 bracketed paste，TUI 订阅 `Paste` 事件，用 `MediaKinds.SplitInputLine` 拆出引号、换行分隔的路径列表，直接进入与手动输入相同的入队链（输出方式未定先补，混合输入先确认）。
- 只收当前模式那一类：视频批次里混进来的图片/音频、非媒体文件、本工具产物、不存在的路径分别计数并在消息行点名；目录照收（由引擎按自己的候选表递归）。重复路径去重。普通文本粘贴（解析不出任何现存路径）仍交给输入框。

**TUI：完成一个任务就给出结果行。**

- 空闲时"当前"行改为最近结束的那个任务：`状态 · 耗时 · 压缩率 · 本批总节省`；批次行继续显示全部段的累计节省。跳过/失败也带原因，不再只写"无运行任务"。

**源文件旁模式：清单与日志同根。**

- `Compress-Video.ps1` 新增 `-ManifestDirectory`：清单写到该目录，文件名 = `产物名 + 产物绝对路径哈希`，同一个产物下次运行按路径算回同一份清单，续跑判定不变；`-Overwrite` 的碰撞预检、产物排除扫描同样走这个落点。不传时行为与历史完全一致。
- 队列在 `OutputMode=source` 时自动传 `<日志目录>\manifests`，素材目录里只留产物；`Repair-ResumeManifest.ps1` 仍按"产物旁 sidecar"工作，集中存放的清单不在它的扫描范围内（手工修复需直接改对应 JSON）。

**文档同步。** 自检计数 161/183、`Test-Video-MinGain` 47 项、VERSION/README 标题/CHANGELOG 三处版本号、`queue-selftest` 标记与正文数字。

## V3.29.13 — 无人值守执行、预检取消与降级、快照读取分类（2026-12-07）

外部审阅（覆盖方案、PRD、流程文档、三个引擎、队列 Core/TUI、预检、持久化、CI；静态审阅，沙箱无 pwsh/dotnet）给出 3 个 P1 与 6 个 P2。这一版收口 P1-1 ~ P1-3 与 P2-1 ~ P2-4，并统一了"队列先落盘、预检只读"的产品口径。编码参数、输出结构、清单 `kitVersion` 都没动。

**P1-1 `-y` 不再是"省一次回车"。**

- 以前 `-y` 只表示"预检无阻塞就自动开跑"，但输出方式没定、混合输入、预检有阻塞时照样弹面板等人按键——计划任务里就是挂住。
- 现在 `fbe-queue [模式] <路径...> -y [--out ... | --here]` 走 `RunHeadless`：抢实例锁 → 校验输出方式与输出根 → 入队（混合输入按确认处理）→ 预检 → 应用 `plannedEncoder` → 开跑 → 轮询到全部段终态 → 打印汇总。退出码 `0` 全成功/跳过、`1` 有失败或中断、`2` 用法/配置/启动阻断（本次未开跑）、`130` 被 `Ctrl+C` 取消（首次取消整批、引擎按文件边界收尾，再按直接退出）。已有实例在跑时直接报错退出——不能把任务交给一个没人汇报结果的 TUI。
- 无 `-y` 时行为不变（仍开 TUI）。

**P1-2 预检可取消，且不再留孤儿进程。**

- `PreflightService.Run` / `RunPlanForVolume` / `RunProcess` 全链路收 `CancellationToken`；取消即 `Kill(entireProcessTree)` + 有界等待，临时目录丢掉。
- TUI：预检期间 `Esc` = 取消（消息行说明"正在取消预检"），完成后状态回"没跑过"，不弹"预检没跑成"；关窗口时先 `Cancel` 并有界等 10 秒，再走原有的 `ShutdownSequence`（worker 收敛 → 放锁）。
- 取消不会被当成"预检没跑成"（消息行只说"预检已取消"），也不再先跑一轮完整解码校验。

**P1-3 `-Plan` 技术性失败不再硬阻断。**

- `PreflightReport` 拆成 `Blocking`（真正的启动阻断：输出方式没定 / 输出根不可写 / 没有可处理媒体）与 `PlanUnavailable`（引擎 `-Plan` 起不来、超时、没吐 `result.json`）；`Ok` 只看前者，`PlanComplete` 看结论是否完整。
- 预检卡：计划不可用时卡头写"计划不可用（不拦开始）"，`Enter` 照常开跑，并明说"统计与估时不可信"；`preflight --json` 增加 `planComplete` / `planUnavailable`。
- 命令行 `preflight` 的退出码契约不变（`0` 可跑 / `1` 有启动阻断 / `2` 用法错），`-Plan` 失败不再算 `1`。

**P2 项。**

- `QueueStore.Load()` 区分失败类型：JSON 损坏仍隔离成 `.corrupt-*` 并退 `.bak`；`UnauthorizedAccessException` / `IOException` 原样抛给上层（`Program` 的既有 catch 打印"没有访问权限/磁盘访问失败"并退出 2）。以前这两类会被当成"队列是空的"，下一次保存就把真实队列覆盖掉。
- 预检输出：内存只留末尾 8 KB 做报错摘要，完整输出追加到 `<jobDir>\pwsh-console.log`（8 MB 上限）；`preflight-*` 目录成功即删、失败保留，整体留最近 20 份且不超过 7 天。
- `as-added` 的界面文案从"按添加顺序"改成"按类型首次出现顺序（同类同卷可合并）"——调度只按类型首次出现定组序，组内还会把同类型同卷的段挑出来合并，不是逐文件 FIFO。
- 文档对齐：`PROJECT-PLAN` 的版本指针、"`PreflightService` 尚未实现"、`DESIGN-UX` / `GUIDED-FLOW` 的"设计稿/待实现"状态、"混合输入整批拒绝"（V3.28.9 已改成确认卡）、缺失的 `-y` 说明全部更新；PRD R10 与流程图里"预检在建批之前"改成"入队之后、开跑之前，预检只读"，与实现一致。

**没做（本轮）。**

- CI 的 PR 检查：现有 `pipeline.yml` 只在 push main / 手动触发跑，且刻意用自托管 Windows runner（不接 `pull_request`，避免 fork 的 PR 在自有机器上执行外部代码）。要加"合并前检查"需要 GitHub 托管的轻量 job（`dotnet build` + 纯逻辑自检）并配合分支保护，属于仓库设置，未在本轮改动。
- 预检日志的保留份数/天数目前是常量（20 份 / 7 天），没有做成可配：先按"够用且不会无限长"定，真有需求再加参数。

**验证（本机 pwsh 7.6.4 / dotnet SDK 10.0.404 / FFmpeg 2026-11-11）。**

- `dotnet build` Release：0 警告 0 错误；`fbe-queue selftest` 157/157（新增 2 项：计划不可用不阻断开始、取消预检不留目录）。
- 无人值守冒烟（真 FFmpeg）：6 秒 720p 源 + `-y --here` → `模式 未设置（引擎按 live 默认）` → 入队 1 → 预检 → 编码成功 → 退出码 0；删掉 `--here` 再跑 → "还没选输出方式…" + 退出码 2（不弹面板）。
- `Test-Docs-Consistency` 34/34；`Test-Video-MinGain` 37/37；全量 48 个 `Test-*.ps1` 全绿。

## V3.29.12 — 低收益重试的续跑缺陷、重试期取消、队列日志目录一致性（2026-12-07）

编码参数、输出结构、清单 `kitVersion`、退出码都没动，已压好的产物不需要重压。这一版来自一次静态审阅（沙箱里没有 pwsh/dotnet，只读 V3.29.11 的新增代码及周边）加一份补丁：四条缺陷 + 一条未言明的不变式。

**bug fix：重试救回来的产物，同参数续跑被判过期。**

- 现象：V3.29.11 的低收益重试会把 `$AmfQpI`/`$AmfQpP`/`$CRF` 就地抬高再编一遍，清单也是用抬高后的值写的；而续跑比对的是"请求值"。x265（显式或 auto 回退）在 `crf` 上对不上，`-Encoder auto` 走 AMF 时重算的 `encoderParamHash` 也对不上，于是下一次同参数运行报 `SKIPPED_STALE_EXISTING` 并要求 `-Overwrite`。只有显式 `-Encoder amf-hevc` 因为清单哈希本来就是请求值而侥幸正常。
- 修法：编码前捕获 `$requestedCrf`/`$requestedAmfQpI`/`$requestedAmfQpP`，清单的 `crf` 与 `encoderParamHash` 改记**请求值**；重试实际生效的 CRF 与采用次数另记新字段 `effectiveCrf`、`lowGainRetriesAdopted`（都可选，不影响旧清单，`kitVersion` 仍是 `3.8`）。实际生效的 AMF QP 仍在 `amfQpI`/`amfQpP`，该字段不参与续跑比对。
- 边界：V3.29.11 已经写出、CRF/QP 被抬高的清单不会被追溯修正，这类文件续跑仍判过期，需要 `-Overwrite` 重压或手工把清单里的 `crf` 改回请求值。

**bug fix：重试途中取消不再记成"重试失败"，也不再白跑一轮校验。**

- 原逻辑只在循环开头检查取消：重试中被取消 → ffmpeg 被杀 → 记成 `low-gain-retry-failed`（误导性日志），随后照旧跑按分钟计的完整解码校验，直到发布前的取消检查才丢弃。现在循环一结束就按 `queue-cancelled`（`phase="post-retry"`）丢弃临时文件返回；重试失败分支也先还原参数、再判一次取消，不把"被取消"写成"重试失败"。

**bug fix：重试前的剩余空间改成现量。**

- 原先用编码前（第 3449 行附近）的 `$outputDriveFreeBytes` 快照判断，那时第一份产物还没落盘，等于把 `$currentBytes` 又算成可用空间。现在每次重试前对目标盘根做一次 `DriveInfo.AvailableFreeSpace`；读不到就跳过检查，回到"只按体积判"的旧行为。

**不变式：没被采用的重试参数必须还原。**

- 重试失败、重试后没有更小、或被取消时，立即把 `$AmfQpI`/`$AmfQpP`/`$CRF` 还原成当前 `$temp` 这份产物真正用的值。CSV、`ffmpeg-args` 日志与清单不会再记一份没被采用的参数（之前不出事，只是因为这些路径最终都走到 `SKIPPED_NOT_SMALLER`）。

**队列：一次派发只用一份日志目录。**

- `EngineRunner.BuildArguments` 增加可选参数 `logDir`；`StartJob` 在派发时取一次 `_logDir` 存进局部变量，同时用于 `queue-<jobId>.log` 与引擎的 `-LogDirectory`，中途改目录不会让同一个 job 的两份日志分家。
- TUI"打开日志目录"先找 job 目录实际所在（当前目录，再找启动时捕获的旧目录），都没有才退到当前目录的 `jobs` 根；F10 改过日志目录后，`PreflightService` 也按当前 `service.LogDirectory` 构造，`preflight -Plan` 的日志不再落到旧目录。

**测试与文档同步。**

- `Test-Video-MinGain.ps1` 新增用例 7：宽源 + 门槛取"实测收益 + 3"，强制走"重试被采用"分支，断言清单 `crf` 是请求值、`effectiveCrf` 已抬高、`lowGainRetriesAdopted >= 1`，再同参数续跑必须 `SKIPPED_EXISTS`；32 → 37 项断言。该用例在 V3.29.11 代码上失败于"清单 crf 记请求值 16（实际 19）"。顺手把 `*\_logs\*` 改成 `*_logs*`，否则非 Windows 路径下过滤不掉日志目录里的重试 stderr，会误报"临时文件残留"。
- `Test-Media-Contract.ps1` 的"队列按 job 指定引擎日志目录"不再锁变量名 `_logDir`，改为锁"落 `<logDir>\jobs\<jobId>`"与"调用方把这次派发的目录传进 `BuildArguments`"。
- CODE-MAP §4.1 补 `effectiveCrf`/`lowGainRetriesAdopted` 与"`crf`/`encoderParamHash` 记请求值"这条不变式。

自检 155 核心 / 177 含引擎，`Test-Video-MinGain` 37 项，文档一致性 34/34，全量 48 个 `Test-*.ps1` 全绿（`Invoke-Pipeline.ps1 -Stages Tests -KeepGoing`，491 秒）。

**本轮没做**：预估驱动的首次 QP（用采样预估直接定第一个 QP 步长，而不是盲目 +4 再白编一遍）——等实际使用中仍常出现"白编一遍再丢弃"再补；movie 档继续默认 `-LowGainRetries 2`，默认值不变。

## V3.29.11 — 封面策略、收益不足自动重试、用户可读日志、可设日志路径（2026-12-07）

编码参数、输出结构、清单字段、退出码都没动，已压好的产物不需要重压。这一版来自一次实际使用反馈：一个 4K60 高码率源"直接被跳过"，日志只有一句状态码；顺手把封面、日志可读性和日志落点一起补上。

**封面：源有封面时怎么办，变成一个显式选项。**

- 新增 `-CoverPolicy keep|overwrite`，默认 `keep`（保留原有）。只在 `-Thumbnail auto` 下生效：`overwrite` 等价于把有效模式改成 `frame`，即源里已有封面也抽帧替换；`keep` 沿用源封面（能直通就直通，超限才规范化）。
- 有效模式落在一个 `$effectiveThumbnail` 上，贯穿指纹、既有产物判定、清单 `thumbnailMode`、封面决策与日志；`Get-ThumbnailParamSignature` 的签名与实现保持不变，避免与 `Add-VideoThumbnail.ps1` 里的副本漂移（`Test-Thumbnail.ps1` 会比对）。
- 封面日志改成能看出封面从哪来：`来源=沿用源封面 / 抽帧（源无封面）/ 抽帧（已按 -CoverPolicy overwrite 覆盖源封面）`，并带 `封面策略=`。批次保护策略行与 `batch-start` 数据都加了 `coverPolicy`。

**bug fix：压完比源还大时，不再白跑一遍再整份丢弃。**

- 现象：`羽川翼_1.mp4`（H.264 Main 4096×2160@59.94、52 Mbps、276.79 s）按 movie 档 AMF CQP 22/24 压完是 1,960.35 MB，比源 1,740.18 MB 还大（收益 -12.65%，门槛 5%），完整编码 + 全解码校验跑完 5 分 24 秒才判 `SKIPPED_NOT_SMALLER`。编码前预估其实已经 WARN 过"预计缩减 4.62% / 门槛 5%"，但默认不因预估跳过，于是照旧白跑。
- 修法：新增 `-LowGainRetries`（`ValidateRange(0,3)`，默认 2，0 = 关闭）。编码结束后、全解码校验之前先按真实体积判一次；不达标且还有额度时，AMF cqp 的 QP +4（上限 40/42）、x265 的 CRF +3（上限 40），重编到另一个保留原扩展名的临时文件（`<无扩展名>.retryN<原扩展名>`），只有真的更小才替换当前产物。
- 重试失败、输出盘空间不够、参数已到顶、队列取消都会放弃并保留原产物，照常按门槛判定；跳过原因追加 `retries=N`，跳过日志写明重试轨迹；`finally` 无条件清理 `.retry*` 临时文件。新增事件 `low-gain-retry`、`low-gain-retry-adopted`、`low-gain-retry-failed`、`low-gain-retry-no-gain`、`low-gain-retry-exhausted`、`low-gain-retry-unsupported`、`low-gain-retry-no-space`。
- 代价说明：默认开启后，一个注定要被丢弃的文件最多多编 2 次。要旧行为就显式 `-LowGainRetries 0`；`Test-Video-MinGain.ps1` 的"门槛丢弃"用例就是显式关掉重试来保住原断言。

**日志：给人看，不是给状态码看。**

- 引擎成功行：`成功：{文件名} | 压缩率 {reduction}%（{源} MB → {产物} MB，压缩比 {ratio}:1）| … | 输出={dest}`。
- 引擎跳过行：`跳过（收益不足）：{文件名} | 原因：压完反而比源大 / 只省了 x%（源 → 产物，gain%，门槛 N%）[；已自动更激进重试 N 次（轨迹）仍不达标] | 不发布，源文件保持原样`；失败行：`失败：{文件名} | 原因：{errorText} | 日志：{fileLogPath}`；`文件结束状态` 行补 `| 原因：{skipReason}`。事件名与 `GAIN_BELOW_THRESHOLD: source=` 前缀一律不变（契约测试依赖）。
- 队列 TUI：跳过行改成 `跳过：{中文原因}`——15 种 `SKIPPED_*` 映射成人话，`SKIPPED_NOT_SMALLER` 走 `DescribeLowGain` 给出"压完反而比源大 / 压完几乎没省（源→产物），已自动更激进重试 N 次仍不达标"；完成行由 `比率 {ratio}%` 改成 `压缩率 {100-ratio}%`（宽度够时再补 `源 → 产物`）。CSV 报表列没动。

**日志保存路径：可设，并且记住。**

- 队列新增日志目录设置：`fbe-queue --log-dir <目录>`，不给时读状态快照里记住的值（仍过一遍写探针，不可用就回落默认位置）；TUI 的 F10 设置页从 6 项扩到 9 项 + 关闭，新增"封面策略 / 低收益重试 / 日志保存路径"，改完写进状态文件。引擎侧 `-LogDirectory` 早已支持，本次只把它接到队列上。

**测试与文档同步。**

- `Test-Video-MinGain.ps1` 新增重试用例（断言 `low-gain-retry` 事件 ≥1、无 `low-gain-retry-exhausted`、非 `_logs` 目录无 `*.retry*` 残留、成功/仍跳过两条分支自洽），26 → 32 项断言。
- 队列自检新增 1 项"收益不足的跳过行说人话"：核心 154 → 155、含引擎 176 → 177；`queue/README.md`、`docs/CODE-MAP.md`、`docs/QUICKSTART.md` 的 `queue-selftest` 标记与正文数字同步。
- CODE-MAP §6 补 `-LowGainRetries` 与 `-CoverPolicy` 两行参数落点，`-MinGainPercent` 的生效点改成"编码后先按真实体积判、不达标先重试，再做全解码校验与发布判定"。

自检 155 核心 / 177 含引擎，文档一致性 34/34，全量 48 个 `Test-*.ps1` 全绿。

## V3.29.10 — 两个既有失败测试的根因修复 + 一键流水线（2026-12-07）

编码参数、输出结构、清单字段、退出码都没动，已压好的产物不需要重压。这一版只做两件事：把全量回归里长期红着的两个脚本修绿，并给"改完到发布"加一条固定入口。

**两个既有失败的根因都是"报表落点"在 V3.25.15 变过，而读报表的一方没跟着改。**

- `Benchmark-Image-Profile.ps1` 逐格读回流水线 CSV 的 `Get-ReportRows` 还在读 `<输出根>\_logs\report-image-*.csv`，而 `Compress-Image.ps1` 自 V3.25.15 起把日志/CSV/summary 默认落到用户级日志根（`-LogDirectory` 可指定）。基准又没往下传 `-LogDirectory`，于是每格读到 0 行：`Files=0`、字节与压缩率全 0、PSNR 空，`QualityStatus` 还停在初始的 `OK`。`Test-Image-Benchmark.ps1` 的"压缩率与字节数自洽 / 每格文件数 / FFmpeg 画质有值"三条断言就是这么红的。现在基准把 `-LogDirectory` 显式钉在本格的 `<out>\_logs`：既读得到报表，也不再往用户真实日志根里堆 `run-*` 目录。
- `Test-Upload-Fit.ps1` 的 4.6 断言在 `<切片输出>\_logs` 找 `upload-*.csv`，而 `Compress-AudioForUpload.ps1` 的报表默认落 `%LOCALAPPDATA%\FFmpegBatchEncoder\logs\upload`，测试又没传 `-LogDir`。测试侧补上每次运行的 `-LogDir`（都指到各自输出目录下的 `_logs`），断言口径与脚本对齐，顺带让整个测试不再往用户真实日志根写文件。
- 排查时顺带发现并修掉一处报告缺陷：基准 CSV/JSON 的 `Quality` 列导出成 `System.Object[]`。原因是矩阵循环变量 `$quality` 与 `[object[]]$Quality` 参数同名（PowerShell 变量名大小写不敏感），带类型约束的赋值把 int 包成了单元素 `object[]`；循环变量改名后列值回到 70 / 90。

**一键流水线：`Invoke-Pipeline.ps1` + `.github/workflows/pipeline.yml`。**

- 本地一条命令跑完 环境 → 构建 → 队列自检 → 文档契约 → 全量测试 → 打包发布；`-Stages` / `-SkipTests` / `-SkipPublish` / `-TestFilter` / `-KeepGoing` / `-LogRoot` 可裁剪与改落点。
- 自检项数仍然只从 `SelfTest.cs` 读（`CoreCheckCount` / `EngineCheckCount`），不写死数字；测试阶段每个脚本独立子进程 + 超时，判定看 `[PASS]` / `[FAIL]` 与异常痕迹、不看退出码（`Test-Thermal-Guard.ps1` 断言全绿也返回 64）。
- CI 只做 checkout + 调本脚本（`-SkipPublish`）并上传日志，不复制任何判定逻辑，避免本地与线上两套口径漂移。runner 用自托管 Windows（测试依赖 vips / ffmpeg / .NET SDK 10），触发只接 `push` 到 `main` 与 `workflow_dispatch`，不接 `pull_request`。
- `.gitignore` 加 `.pipeline-logs/`（CI 把 `-LogRoot` 指到工作区以便上传 artifact）。

自检 154 核心 / 176 含引擎，文档一致性 34/34，全量 48 个 `Test-*.ps1` 全绿（此前 46 通过 / 2 失败）。

## V3.29.9 — v3.29.6 审计收口：界面只读快照与退出生命周期（2026-12-07）

承接 V3.29.7 / V3.29.8：把外部静态审计 v3.29.6 剩下的七项一次落地。编码参数、输出结构、清单字段、退出码都没动，已压好的产物不需要重压。

**界面不再直接读队列内部对象。**

- `Models` 新增 `Segment.Clone` / `Batch.DeepClone` / `QueueViewSnapshot`；`QueueService.ViewSnapshot()` 在 `_gate` 内把当前批次、运行中的段、默认设置一次性深拷出来。
- TUI 的定时刷新、汇总页、日志目录、模式 / 输出 / 设置面板，以及 CLI 的 `add` 都改读快照；`CurrentBatch` / `Defaults` / `RunningSegment` 保留给自检与内部流程，注释标明界面禁止使用。
- 预检结论的写回从界面线程移到 `QueueService.ApplyPlan()`：界面只提交"路径 → 编码器"映射，写入在锁内做且只写 Pending 段（原来 UI 线程直接改段，而派发线程同时在读同一批对象）。
- 已知残留边界：引擎进度由 `EngineRunner` 在锁外写到段上，快照可能取到"字段来自不同时刻"的组合，只影响显示、不抛异常；要彻底消除得让进度写也进锁，本版没做。

**退出顺序改成"先收敛、再放锁"。**

- `QueueService.Shutdown(timeout)`：请求取消 → 有界等 worker 收敛 → 返回是否收敛（幂等）；`Dispose()` 只是它的 60 秒版本（覆盖 30 秒取消宽限 + 15 秒强杀收敛）。
- `QueueTui.ShutdownSequence`：停收管道 → 等在途请求 → 等 worker 收敛 → 收敛了才由持锁线程 `ReleaseMutex`；没收敛就保留锁直接退出（句柄由 OS 回收），避免第二个实例在 worker 还在写快照时启动。
- 导入扫描可取消：`ImportService.Scan` / `ScanDirectory` 接受 `CancellationToken`，稳定采样从 `Thread.Sleep` 改成 `WaitOne`；`QueueService.Add` 透传，管道请求带上 token——否则界面关闭要白等一次完整的大目录扫描。

**同一批里落地的其余审计项。**

- 导入扫描读取 `Attributes` 失败只拒绝该 entry，不再终止整次扫描。
- 预检 ETA 的分辨率档位改按引擎完整类名精确匹配（3.5 档此前是死代码，SD 被误命中 720p），估时在界面上标注为粗估。
- 混合批次的输出记忆改为"视频 / 图片 / 音频三类都记过且完全一致"才自动回填，缺格不再静默沿用视频根；`docs/PRD-V3.28.0-GUIDED-FLOW.md` 的 R13 与 §11-4 措辞同步。
- 进度协议里 `file-start` / `file-done` 带 source 却匹配不到任何段时整行丢弃并记 `progress-source-unmatched`，不再回退整组；`Compress-Video.ps1` 的 thermal-wait 改用 `sensorSource`。
- 派发顺序注释更正：AMF 优先只是队首顺序，单 Worker 严格串行，不存在并行。
- 温控读数接入 TUI 明确不做（本轮范围外）。

**测试与文档同步。**

- 自检新增"视图快照"3 项（写回只碰 Pending 段、快照与内部脱钩、管道追加与界面读取并发）与"退出生命周期"4 项（扫描可取消、入队可取消、未收敛保留锁、收敛后放锁）：核心 139 → 154、含引擎 161 → 176。
- `queue/README.md`、`docs/CODE-MAP.md`、`docs/QUICKSTART.md` 的 `queue-selftest` 标记与正文数字同步；CODE-MAP 的 `QueueService` / `Models` / `ImportService` / `QueueTui` 四行补上新增入口与"界面禁止直接读内部对象"的连带面。
- 补回 `Compress-Video.ps1` 与 `QueueService.cs` 被编辑工具抹掉的 UTF-8 BOM（文档契约的 BOM 覆盖项会红）。
- 清掉关闭序列重构后遗留的未使用字段（`QueueService._disposed`），`dotnet build` 回到 0 警告 0 错误。

自检 154 核心 / 176 含引擎，文档一致性 34/34。

## V3.29.8 — 三个引擎共用一份原生进程运行器（2026-12-06）

补齐 v3.29.6 审计的最后一条：三个引擎都在用 `ReadToEndAsync` 把全部标准错误缓存到进程退出，等待与强杀辅助各写一套。这次统一到公共库，编码参数、输出结构、清单字段、退出码都没动，已压好的产物不需要重压。

**`lib\Fbe.Common.ps1` 新增统一执行器。**

- `Invoke-CapturedNative`：`ArgumentList` 起进程 → stderr 用 `CopyToAsync` 直接写临时文件（不再攒在内存里）→ 按 `-TimeoutSeconds` / 取消文件轮询 → 超时或取消就强杀进程树并给 10 秒收敛窗口 → 进程退出后把 stderr 读回给调用方做归因。返回 `ExitCode/Output/Error/ErrorCapture/TimedOut/Cancelled/Killed/KilledSettled`。
- `Stop-NativeProcessTree`：强杀 + 收敛等待只有这一份；收不回来返回 `$false`，由调用方决定记什么失败。
- `Wait-ProcessExitBounded` 从视频、图片两个引擎各抄一份的状态并入公共库（两份副本删除），签名与事件名（`process-kill-timeout` / `process-kill-unreaped`）不变，现有调用点（视频编码进度、图片 worker 槽位）无需改动。
- 排空有上限（默认 5 秒）：子进程继承了 stdout/stderr 句柄时，不再出现"进程已退出但收尾永远等管道末尾"。
- 临时文件打不开就降级：受管环境里 `%TEMP%` 常被拒写（`fbe-queue probe` 会直接报 `UnauthorizedAccessException`，队列本身也已退化到程序目录）。这种情况改回 `ReadToEndAsync` 全量缓存，返回体里 `ErrorCapture=memory` 标明走的是降级路径——诊断能力回到旧水平，但整批文件不会因为一个临时目录权限而全部失败。

**同轮自查评审后的四处修正（V3.29.8 收尾）。**

- 等待从"傻睡 250 ms"改成"内核事件等一个不超过轮询间隔的切片"：进程 10 毫秒退出时不再陪睡到 250 毫秒。实测 `cmd /c exit 0` 单次从 299 ms 回到 66 ms（父提交 40 ms）。视频、图片原来用 `WaitForExit(ms)`，这次统一时差点给它们加了固定延迟——图片每文件 3~5 次 vips 调用，500 张批次就是好几分钟。
- `stdout` 的排空上限不再静默：返回体新增 `OutputComplete`，取不全时视频/图片各记一条 `native-stdout-truncated` WARN。以前 `GetAwaiter().GetResult()` 是无上限等到底，改成有上限后"空串"会被下游当成"没有流/读不到尺寸"。
- 临时文件改名 `fbe-stderr-*.partial.tmp` 并调 `Register-QueueTemp` 登记：引擎被强杀（F8 连按两次、掉电、崩溃）时 finally 走不到，队列收尾只删"登记过且文件名含 `.partial`"的路径；顺带每个进程只扫一次 24 小时前的同类残留。
- 排空改为两个流并行等同一个预算（原来串行，病态路径单次最多 10 秒）；强杀日志恢复了毫秒数与 `native-timeout-kill` / `vips-timeout-kill` 这类关键词，音频"疑似驱动/内核态阻塞"那句也回到超时/取消路径上。

**三个引擎改为薄包装，各自保留自己的口径。**

- 视频 `Invoke-LoggedNative`：捕获交给公共库，`Error` 仍是这次调用的完整 stderr，日志仍用 `Add-Content -LiteralPath` 追加（`[ ]` 目录的老坑不变）。
- 音频 `Invoke-AudioNative`：保留 `-Stage` / `-PollCancel`（等待期间轮询取消文件）与 `TimeoutSeconds` 字段；`Stop-AudioProcessTree` 改为委托公共库，杀不掉时仍抛原来那句"疑似驱动/内核态阻塞"。
- 图片 `Invoke-VipsNative` / `Invoke-VipsHeader`：并发参数前缀、`--- vips <args>` 日志头、stdout/stderr 追加顺序都保持原样。
- 三处都不再自己 `ReadToEndAsync`，也不再各自实现超时强杀。

**测试与文档同步。**

- `Test-Engine-PathLogic` 的"公共库函数清单"补上三个新函数：点源必须早于它们的任何顶层调用，否则装载契约直接红。
- `CODE-MAP` 的 `lib/Fbe.Common.ps1`、`Invoke-LoggedNative`、`Invoke-VipsNative` 三处描述改为"薄包装 + 统一执行器"。
- `REVIEW-HISTORY` 里 v3.29.7 那条"未做"改为已落地并记录取舍。

自检 139 核心 / 161 含引擎，文档一致性 34/34。

## V3.29.7 — 派发线程容错 / 管道收尾上限 / 发布门禁不再写死项数（2026-12-06）

本次是 V3.29.6 静态审计的落地版：两条高/中优先级缺陷、六条低优先级加固，以及三处"代码与说明各说各话"。编码参数、输出结构、清单字段都没变，已压好的产物不需要重压。

**P1：派发线程抛异常后不再整条队列停摆。**

- `WorkerLoopAsync` 每轮包 `try/catch`：异常记 `worker-loop-error` 事件、退避 2 秒后继续，而不是让任务结束、线程消失——线程一消失，`Start()` 放行的信号没人接，分段永远停在 Running，界面上只看到"运行中"。
- 新增 `HandleWorkerLoopFault`：把仍挂在 Running 的段标成 Interrupted 并写原因，重算批次状态、立即落盘，同时给出对外提示。以前这类异常只会以"未观察的任务异常"消失。
- `IsWorkerRunning` 改为看任务是否真的还在跑（`IsCompleted`），`StartWorker` 允许在线程退出后重新拉起；以前 `_worker ??=` 让字段一直非空，界面无法察觉线程已死。
- `Changed` 事件统一走 `NotifyChanged`，与 `Raise` 一样吞掉 UI 异常：事件处理器是前端代码，它抛异常不该让入队、派发、保存一起失败。

**P2：进程退出后的管道排空有上限。**

- `EngineRunner` 的 `await Task.WhenAll(outTask, errTask)` 改为 `DrainWithinAsync`，默认 5 秒（`PipeDrainSeconds`）。pwsh 已退出、但它拉起的 ffmpeg 还握着继承来的句柄时，`ReadLineAsync` 不会返回；无限等下去会把收尾一起挂住，而取消循环此时已经退出，没有任何逻辑能救回来。
- 超时后记 `pipe-drain-abandoned` 事件并**只**终止作业对象。刻意不设 `KillAttempted`：作业可能已经写出 `result.json`，记成"已强杀"会被上层当成取消，把成功的文件算成 cancelled。
- `process.Start()` 抛异常时释放作业对象与 `Process`。以前只处理"返回 false"，启动失败会漏两份句柄。

**逐文件落盘：保存失败不再推进"已落盘"计数。**

- `OnGroupProgress` 以前先写 `_progressTerminalSeen` 再保存，保存失败后除非下一次状态变更或线程结束，这批已完成文件不会再重试落盘；现在只有 `TrySaveSnapshot` 真返回 true 才推进计数与节流窗口。

**脚本侧加固（P3）。**

- `Initialize-HashProvider` 缓存失败状态（`$script:HashProviderState`）：`Add-Type` 被禁的机器上不再每个文件重编一次。
- `Start-SourceHashAsync` 先查 `Get-SourceFingerprint` 的缓存（路径+大小+修改时间），续跑判定已经算过的源不再全量哈希一遍。
- `Resolve-DecodeDefect` 视频解码失败时也校验源视频流，`defect=source|output` 与音频分支口径一致；事件里新增 `sourceVideoDecodable`，`sourceAudioDecodable` 只在音频分支填。
- `Publish-Output` 的注释改写为实际语义：V3.29.5 起第一次哈希与 ffmpeg 并发，`sourceSha256` 描述的是"哈希读源那一刻"的字节（SSD 数秒、机械盘数分钟），发布前的复核只把窗口收窄到发布为止。
- `Publish-Queue.ps1`：核心自检项数改为从 `SelfTest.CoreCheckCount` 读，不再写死（写死后下一条断言就会让门禁假失败）；安装改为"逐个文件拷到 `<目标>.fbe-new` 再 `File.Move` 覆盖"，正在运行的 exe 会给出明确报错而不是半截安装；装好后对目标目录那份再跑一次 selftest（临时目录能跑不等于装好能跑）；"临时目录里会写 `fbe-repo.txt`"的注释与代码对齐。

**文档：VERSION.txt 瘦身、CODE-MAP 计数归位。**

- `VERSION.txt` 从 27 段完整发布说明（55 KB，V3.29.3/3.29.4 与 V3.28.0/3.28.1 各重复一段）收缩到版本信息 + 本版一句话；完整历史只在 `CHANGELOG.md`。
- `CODE-MAP` 里 `Test-Docs-Consistency` 的项数还停在 27（实际 32），本次归位，并新增两条契约：发布脚本的自检项数必须来自 `SelfTest`（不许写死）、`CODE-MAP` 的项数也要与 README 一致。

**没做（有意留到下一批）：** 三个引擎的 `ReadToEndAsync` 仍把 stderr 全量缓存在内存里直到进程退出。统一到 `lib\Fbe.Common.ps1` 的带超时运行器要同时改三处调用方对 `Error` 文本的依赖（错误归因、AMF 回退分类、图片失败原因都要那段文本），属于接口契约改动，不适合混在这次的容错补丁里。

自检 139 核心 / 161 含引擎，文档一致性 34/34，队列机器接口 38/38。

## V3.29.6 — 自检 TEMP 回退 / 快速使用文档归位 / 队列前端发布流程（2026-12-06）

本次是"代码↔文档一致性检验"的修复版：一处自检硬崩、四处文档漂移，外加把手工发布步骤固化成脚本。编码行为不变。

**自检：`%TEMP%` 不可写时不再中断。**

- `SelfTest.cs` 的"进度截断"用例原先直接写 `Path.GetTempPath()`，绕开了 `CreateWorkDir` 已经准备好的回退目录。在 exe 被拒写 `%TEMP%` 的机器上（本机火绒 HIPS：同目录 pwsh 能写、`fbe-queue.exe` 不能），整轮自检在第 98 项抛 `UnauthorizedAccessException` 退出，文档承诺的"不用先改 `$env:TEMP`"在最需要它的地方恰好不成立。
- 用例产物改放自检工作目录（`CreateWorkDir` 的落点：`%TEMP%` → 程序目录旁 `.fbe-queue\`）。实测：`%TEMP%` 被拒时 135/135，重定向到可写目录同样 135/135。

**文档：`docs/QUICKSTART.md` 归位，并纳入契约。**

- 计数从 `25 / 49 / 69` 改为实际的 `32 / 135 / 157`；`video-anime` 从"**临时**"改为"**已定稿（V3.29.4）**"，与 README、`queue/modes.json`、`--help` 一致。
- 三入口那节改成用 `Publish-Queue.ps1` 发布后再运行，源码直跑保留为开发路径。
- `Test-Docs-Consistency.ps1` 新增第 9 节：QUICKSTART 的自检项数必须等于 `CoreCheckCount` / `EngineCheckCount`、动漫行不得在 README 已定稿时仍写"临时"、QUICKSTART 的文档一致性项数必须等于 README 的数字、`Publish-Queue.ps1` 必须存在且被 README 收录；最后一条把 README 自己写的"N 项断言"与实际断言数对账，加断言忘了改文档就会红。`27 → 32` 项。
- `queue/README.md` 的选项表有两个选项挤进同一行（`--audio-fallback` 与 `--force-unstable`），拆回两行；适用基线随版本更新为 V3.29.6。

**发布：`Publish-Queue.ps1`（新）。**

- 一条命令完成六步：校验仓库与 SDK → 跑文档契约（门禁）→ `dotnet publish` 到 `.tmp-publish\` → 组装 `fbe-queue.exe` / 依赖 / `modes.json` / `fbe-queue.cmd` / `publish-info.txt` → **用发布产物跑 `selftest`（必须 `PASS 135 / FAIL 0`）** → 安装到 `-Destination` 并写 `fbe-repo.txt`。
- 参数：`-Destination`（默认仓库同级 `fbe-queue-dist\`）、`-SelfContained`、`-Zip`（压缩包不含本机路径指针）、`-SkipTests`（仅排错用）、`-Force`（覆盖已有安装：同名替换，不删除 `.fbe-queue\` 之类的状态目录）。
- 为什么要有这一步：上一轮仓库已到 V3.29.5，`D:\Tools\fbe` 里还是 12-05 的构建（`1.0.0+5e4dca9`），手工拷贝没有任何环节会拦住"源码是新的、发布的是旧的"。冒烟自检跑在发布出来的 exe 上，这类漂移现在发布时就会失败。
- 启动器保持纯 ASCII：`cmd` 的注释按控制台代码页解码，写中文在 GBK 控制台里会变乱码（旧启动器就是这样）。
- 验收：`selftest` 135 核心 / 157 含引擎、`Test-Docs-Consistency` 32/32、`Test-Queue-Machine-Interface` 38/38。

## V3.29.5 — 抽公共库 / 落盘与可诊断性 / 编码前哈希后台化（2026-12-06）

**批次 C：抽公共库。** 八个函数从三个引擎各自的副本收敛到 `lib\Fbe.Common.ps1` 一份，引擎启动时点源它。

- 迁移的函数：`Normalize-FullPath`、`Get-CommonAncestorDir`、`Get-ObjectField`、`Format-Clock`、`Get-StringSha256`、`Resolve-StageTimeout`、`Test-QueueCancelled`、`Register-QueueTemp`；视频引擎少 8 个本地函数（78→70），音频少 4 个（26→22），图片少 6 个（51→45）。
- 用点源而不是 `Import-Module`：`Test-QueueCancelled` / `Register-QueueTemp` 要读引擎自己的 `$script:QueueActive`、`$QueueResultPath`、`$QueueJobId`、`$CancelFilePath`，模块会把函数关进自己的会话状态，点源才会顺着调用方作用域解析。
- 等价性：8 个函数与原实现逐字一致，只有 3 处有意差异——`Register-QueueTemp` 的注释合并了 mp4/flac 两种说法；音频 `Resolve-StageTimeout` 改用多行排版；音频 `Test-QueueCancelled` 的真值判断统一成 `-not [string]::IsNullOrEmpty(...)`（实测对 `$null`、空串、纯空格、数组都等价）。
- 迁移提示：`lib\Fbe.Common.ps1` 必须与引擎同目录，只拷单个 `.ps1` 会在启动时抛"缺少公共库"；队列前端现在按"引擎 + 公共库同时存在"判定仓库根（`--repo` 与自动查找都一样），只有引擎脚本的目录会被直接拒绝。
- 守卫：`Test-Engine-PathLogic` 从"3 引擎 × 8 用例 = 24 项"改成"3 装载契约 + 1 同一实现 + 8 用例 = 12 项"。装载契约解析赋值语句与点源语句本身——必须以 `$PSScriptRoot` 为基、点源在顶层且在赋值之后、早于任何顶层公共函数调用；旧的文本匹配判据会被引擎自己的注释骗过（实测路径写错、点源写进永不调用的函数、点源包在 `if` 里都能通过），新判据对变量改名与 `Join-Path` 的等价写法不误伤。pwsh 7 与 Windows PowerShell 5.1 均通过。

**批次 A：落盘与可诊断性。** 三处"出事了才想起要留证据"的地方补上证据。

- 逐文件进度落盘：组里有段进了终态（file-done）就把快照写下去，不等 worker-finish，中途崩溃或掉电不会把已完成的文件记成中断。节流默认 10 秒（`ProgressSaveThrottleSeconds`，0 = 每次终态变化都写），几百张小图的批次不必每张都序列化整份快照。
- 落盘异常不外泄：进度回调从空 lambda 变成真落盘以后，异常一旦抛出去，`EngineRunner.ReadProgress` 会返回旧 offset 并无限重放同一段，进度解析永久停在那儿、后面的 file-done 再也读不到。`RunProgressSave` 把落盘与"记一条 `progress-save-failed` 事件"两层都包在 try 里，两层都不外泄。
- 快照先落盘再换名：`QueueStore.Save` 以前只靠 `File.Replace` 的原子换名，掉电后 `queue-v1.json` 可能是空文件或半截内容，`Load` 会隔离它并退到上一份 `.bak`，最近的进度就丢了；现在先 `Flush(flushToDisk: true)` 再替换。
- ffmpeg stderr 流式落盘：`ReadToEndAsync` 把整份日志留在内存、进程退出才写，强杀（F8 连按两次）或掉电会扔掉正在编码那个文件唯一的诊断。改成 `BaseStream.CopyToAsync` 直接写文件（`bufferSize: 1` 关掉 FileStream 自己的缓冲，每一块都已经在 OS 文件里）。日志文件在 `$process.Start()` 之前开，开不起来（目录不可写、磁盘满）就降级丢进 `Stream.Null` 并记 `ffmpeg-stderr-log-unavailable`——stderr 必须有人读，管道写满会把 ffmpeg 卡死。finally 里先等任务再 dispose，顺序反了会把还在路上的那一段连同日志一起丢掉。新增 `Test-Stderr-Streaming.ps1`：桩 ffmpeg 写一行 stderr 标记后永久挂起，从外部强杀整个 pwsh 进程树，断言日志里已经有那行标记。
- 自检：批次 A2 的 2 项（file-done 落盘、落盘的就是 file-done 的结局）加本批 4 项（落盘异常不外泄、`onFailure` 自己再抛也不外泄、默认节流 10 秒、节流窗口内只改内存不落盘），`CoreCheckCount` 129→135、`EngineCheckCount` 151→157——新增检查时容易只改 `CoreCheckCount`，`--engines` 那次就会红；`queue/README` 与 `docs/CODE-MAP` 的标记与正文数字同步，两处 `SpinWait.SpinUntil` 换成 50ms 轮询。
- 文档契约：`Test-Docs-Consistency` 的正文数字从只查 `queue/README` 扩到 `CODE-MAP`（只认提到 selftest 的行，别的脚本的"共 N 项"不算；`\s` 改成 `[ \t]`，否则"核心"在行尾、数字在下一行会跨行误报）。

**批次 B：编码前哈希后台化。** 源文件的全量 SHA-256 以前串行卡在 ffmpeg 启动之前（4 GB 约 3 秒，机械盘上的大归档要几分钟），这段时间 GPU 空转。

- 调度：`Start-SourceHashAsync` 在 ffmpeg 启动前开跑，`Complete-SourceHashAsync` 在发布前 join，清单与 `Publish-Output` 的复核拿到的仍是同一个值。哈希实现编译成 `FbeNative.Hash`（`Add-Type`），因为 PowerShell 的脚本块不能在没有 runspace 的线程池线程上执行。
- 兜底是真的兜底：`Initialize-HashProvider` 失败时 `Start-SourceHashAsync` 返回 `$null`，`Complete-SourceHashAsync` 退回同步计算；`Get-FileSha256` 保留纯 PowerShell 实现（`SHA256.Create()` + `TransformBlock`），否则 provider 初始化失败会让"退回同步"变成死路、把整个文件判失败。两条路径对同一份 5 MB 随机数据实测摘要一致。
- 所有退出路径收口：`Invoke-One` 的 finally 对 `$sourceShaTask` 做 5 秒有界等待，等不到就记 `source-hash-abandoned`。提前 return（取消）或 throw 以前会跳过发布前的 join，任务握着源文件的读句柄、异常也没人观察；无界等待又会把一次取消拖成几分钟。
- 已知权衡（写在代码注释里）：哈希现在与 ffmpeg 并发读源，源在编码期间被改写时 `sourceSha256` 描述的可能不是被编码的那份字节；`File.OpenRead` 不带 `FileShare.Delete`。
- 测试：`Test-Source-Hash-Background.ps1` 的独占探测只认共享冲突（HResult 0x20），并在起引擎之前先确认源文件没人占用——否则"被占用"证明不了是引擎的哈希任务在读它。

## V3.29.4 — 动漫参数定稿（2026-12-06）

FR-4 第二段收尾：`EP06` 高码率样本两轮扫描完成，结论与低码率样本一致——**沿用 movie 的 profile 与 QP 22/24，摘掉 `temporary`**。

- 样本 `EP06.mp4`（1920×1080、3.469 Mbps、657 MB），120 秒、`-Repeat 2`、带 VMAF：live 20.26 MB / VMAF 95.392；movie 23.07 MB / 95.544；mmd 28.49 MB / 95.754（两轮产物与 VMAF 完全一致）。
- 判读：movie 比 live 多 14% 体积换 +0.15 VMAF；mmd 再多 23% 体积只换 +0.21 VMAF，FPS 还从 15.3 掉到 12.8。与 0.46 Mbps 样本（+9% → +0.26、再 +12% → +0.22）同形，两个码率档都指向 movie 是平衡档。
- `queue/modes.json` 去掉 `"temporary": true`，`Modes.BuiltIn` 同步；`Modes.Temporary` 字段保留（留给下一个还没量过的模式）。
- 用户可见变化：预检卡与状态行不再提示"（参数临时）"，`fbe-queue --help` 的模式说明改成"已由 VMAF 扫描定稿"。
- 记录：`docs/2026-12-06-anime-params.md` 增 EP06 一节与"定稿"结论；原始数据 `docs/benchmarks/anime-sweep-20261206-ep06.csv`（已去本机路径）。
- **顺带修掉一个 V3.29.2 的回归**：视频预检（引擎 `-Plan`）会因 `$script:DecodeAudioFallbackUsed` 只在"每文件开始"初始化而在 `Set-StrictMode` 下抛"变量未设置"，整条预检以 exit=1 失败、预检卡只剩一条阻塞。变量移到批次初始化处，并新增引擎自检 E0（真起引擎跑 `-Plan`，断言 `ok` 且拿到 `plannedEncoder`）——这条路径此前没有端到端覆盖。
- 自检 129/129，含引擎 151/151；文档一致性 27/27；机读接口 38/38。
## V3.29.3 — FR-7 颜色一重（2026-12-06）

FR-7 的"图标 + 颜色 + 文字"三重编码补齐最后一重。**着色只是增强**：`NO_COLOR` 非空、或终端不吃 16 色时，图标与文字已经能说明状态。

- 列表行按段状态给前景色：运行亮青、完成绿、跳过暗灰、失败亮红、取消黄、中断品红、待命灰。
- 实现走 `ListView.RowRender` 的 `RowAttribute`，不改数据源、不换控件；行与段一一对应，`visibleStates` 与 `visibleLines` 同步刷新。
- `QueueTui.StateColorName(state)` 是纯映射、`QueueTui.ColorEnabled(noColorValue)` 是纯判断，两条都能在自检里断言。
- 新增自检"颜色编码"：六种状态颜色各异、运行/完成/失败互不相同、`NO_COLOR` 置位时不着色。
- 自检 129/129，含引擎 150/150；文档一致性 27/27；机读接口 38/38。
## V3.29.2 — P-001 复制音频流归因与 -AudioFallback（2026-12-06）

ISSUES P-001 关闭。**默认值选 off：不加参数时行为与以前逐字一致**（同样的 FAILED、同样的事件、同样的命令行）。

- **归因**：全解码失败时先单独严格解码产物视频流，再单独解产物音频流；音频解不了再解一遍源音频——源也失败记 `decodeDefect=source`（坏包是被 `-c:a copy` 搬进来的），否则记 `output`。报错带首条 ffmpeg 文本与近似时间点（`-progress pipe:1` 取最后一次 `out_time_us`），例如"音频约 00:04 …（defect=source）"。
- **`-AudioFallback off|reencode`**：reencode 时视频复制、音频重编码为 AAC 128k，重新严格解码两条流并重 probe，通过才发布；仍失败则删临时文件照旧判 FAILED。
- **审计**：事件 `decode-verify-failed`（stream/defect/approximateSeconds/errorLines/firstError/sourceAudioDecodable）、`decode-audio-fallback-ok`；CSV 末尾追加 `DecodeDefect`、`AudioFallbackUsed` 两列，既有列序不变。
- **端到端验证**（合成复现，不依赖缺失的 `D:\Media\Anime` 样本）：坏 400 字节 AAC 载荷、容器可封装、严格解码退出码 -1094995529；默认跑 FAILED 并给出 `defect=source`，加 `reencode` 后成功发布且产物音频严格解码通过。
- 队列侧：`BatchSettings.AudioFallback`（建批冻结）、`--audio-fallback off|reencode`（off 时不传给引擎）。
- 自检 128/128，含引擎 149/149；文档一致性 27/27；机读接口 38/38。
## V3.29.1 — 动漫参数扫描记录（2026-12-06）

PRD §11 第 2 项 / FR-4 第二段：`video-anime` 继续沿用 movie 的 profile 与 QP，**代码不改**，只补证据与记录。

- 低负载档（x265 slow、`Pools 4` / `FrameThreads 2`）在 60 秒动漫样本上扫 live / movie / mmd 三档，带 VMAF：
  live 5.99 MB · VMAF 96.42；movie 6.50 MB · 96.68；mmd 7.27 MB · 96.90。
- 结论一：这类 0.46 Mbps 的 bilibili 源三档都"压不动"（产物比源大 81%–120%），拦住它的是 `-MinGainPercent`，不是参数。
- 结论二：movie 是平衡档（比 live 多 9% 体积换 +0.26 VMAF；mmd 再多 12% 只换 +0.22），所以沿用 movie。
- `temporary: true` 保留：一个样本不足以证明"最优"，摘标记前需在 `EP06`/`EP10` 高码率源上 `-Repeat 2` 复跑。
- 记录：`docs/2026-12-06-anime-params.md`；原始数据 `docs/benchmarks/anime-sweep-20261206{,-profiles}.csv`（已去本机路径）。
- 自检 127/127，含引擎 148/148；文档一致性 27/27；机读接口 38/38。
## V3.29.0 — 汇总页 · 等待可见 · 宽度降级（2026-12-06）

引导式流程最后四件交互。**没有新增持久状态**：等待、取消中、汇总都是显示派生。

- **汇总页**（FR-8）：批次全部终态后自动弹出（每批一次，`F3` 重试会重置）。计数/耗时/节省取自 `Batch.Summarize`，另给原体积→产物体积与占比，失败段逐条列（最多 8 条 + 另有 N 个）。`Enter` 返回待命、`F3` 只重跑失败段、`L` 打开本批日志目录、`Ctrl+Y` 复制本页。
- **降温等待可见**（FR-9）：`Compress-Video.ps1` 在文件边界写 `thermal-wait` 进度记录（读数变化时续写），恢复时写 `thermal-resume`。队列显示 `⏸ 降温等待 78.4℃`；超过 60 秒没有进度显示"无进度 + 按 `StallTimeoutSeconds` 推算的判定倒计时"；F8 之后显示"取消中…再按 F8 立即终止"。
- **提示行按状态**（FR-6）：待命/运行/暂停/取消中/有失败各列自己的键；`Space` 绑定暂停/继续（只在输入行与面板都关着时生效）。
- **宽度降级**（FR-7）：≥100 全列 / 80–99 去 fps / 60–79 去编码器与 ETA / <60 单行；`NO_COLOR` 或 `FBE_ASCII_ICONS=1` 时图标换 ASCII。**没做的一重**：颜色——列表仍是单色文本，状态靠图标 + 文字。
- 自检 127/127，含引擎 148/148；文档一致性 27/27；机读接口 38/38。
## V3.28.9 — 混合输入经确认建批（2026-12-06）

FR-13 / R3' 落地：空队列拖进"视频+图片+音频"，不再整次打回。

- **待确认，不是拒绝**：`QueueService.Add` 新增 `allowMixedKinds`。没带它且扫描出多类时返回 `AddOutcome.NeedsMixedConfirmation` + 各类计数，**不建批次、不上锁、不落段**——拒绝与"从没拖过"完全等价。
- **确认后建的仍是普通混合批次**：带 `allowMixedKinds: true` 再调一次，得到的批次与"先选 mixed 模式"一模一样，类型依旧不由输入猜。
- **TUI 确认卡**：显示"视频 2 / 图片 5 / 音频 1"、建成意味着什么（各走各的引擎、一个输出根）、不建意味着什么（文件不入队）。Enter 重建并直接接预检卡，Esc 清空待确认路径并说明没有入队；数字键不当作选项确认。
- **有意不动的部分**：已锁定单类型批次仍拒绝别的类型（R1）；显式选过 video/movie/image/audio 时仍按模式逐项拒绝；命令行没有确认卡，只打印计数并指向 `--mode mixed`（管道请求没法问问题）。
- 文档同步：`queue/README` 的 R3 行、`docs/MIXED-BATCH-FLOW.md`（流程图/不变量/对照表）、`docs/PRD-V3.26.0-MIXED-BATCH.md` 的 G3/R3 行改为"先问再建"。
- 自检 123/123，含引擎 144/144；文档一致性 27/27；机读接口 38/38。
## V3.28.8 — 复核偏差修复 + 一步到位入口（2026-12-06）

无新行为：把 V3.28.6 复核列出的四处偏差修掉，其中两处是用户真能碰到的洞。

- **设置页改输出会让旧预检作废**（P1-1）：以前只有"预检卡按 O"这条路径会 `InvalidatePreflight()`；F10 → 输出位置 → 新根 → F5 会拿着描述旧根的报告直接开跑，新根不可写也不会被拦住。现在两个入口共用一个来源值（`""` / `preflight` / `settings`）：设置页这条作废报告并提示按 F5 重跑，卡内 O 仍自动重跑。
- **`--out` / `--here` 写进按类型记忆**（P2-2）：以前直接赋 `OutputMode` / `OutputRoot`，绕开 `UseExternal` / `UseSource`，命令行定下的根在 TUI 里换个类型再换回来就丢了；现在走与选择面板同一套 helper，并加了一条往返断言。
- **过期注释**（P2-3）：`ApplyOverrides` 里"换模式一律清空输出根（V3.25.16）"早已不是现在的语义（V3.28.6 起同类型回填记忆），注释改正。
- **PRD 状态行**（P2-4）：`docs/PRD-V3.28.0-GUIDED-FLOW.md:3` 把 R3' 记成了 V3.28.6 已交付；实际做的是 R7 的输出根部分，FR-13 未实现，状态行改回如实描述。
- **警告清零**：`SelfTest.cs` 的 CS8619（`List<string>` vs `List<string?>`）修掉；7 条 Terminal.Gui 旧静态 `Application` 的 CS0618 改为 `QueueTui.cs` 顶部一段带说明的 `#pragma`，构建恢复 0 警告。
- **`out-probe/` 进忽略**：那是自检在这台机器上必须用的 TEMP 落点，`git add -A` 会把几十 MB 探针产物带进仓库。
- **`fbe-queue <路径>` 与 `-y`**（FR-11 / FR-14）：第一个词是已存在的文件/目录时不再报"未知命令"，而是开 TUI 并把路径带进去入队，下一屏就是预检卡；已有实例在跑时通过命名管道交给它（单写入者约定）。`-y` / `--yes` 只在预检无阻塞时自动确认开跑（等价于卡上 Enter），有阻塞项仍然只弹卡。解析层优先认路径，再认模式——名字叫 video 的文件夹不会被当成模式。
- 自检 122/122，含引擎 143/143；文档一致性 27/27；机读接口 38/38。
## V3.28.6 — 输出位置按类型记忆（2026-12-06）

第十五批：换模式不再每次都问一遍输出位置；混合输入各类型记的根不一致时只问一次。

- **按类型各记一份**：`BatchSettings.OutputRoots` 存 video / image / audio / mixed → `source` 或 `external|<根>`。`UseSource` / `UseExternal` 顺手记账，`Clone` 深拷贝（浅拷贝会让批次改到默认值）。
- **换模式先查记忆**：`Modes.ApplyForModeSwitch` 套完预设再 `OutputSettings.ApplyRemembered`——记过就沿用，没记过才回到"未选"让界面问。V3.25.16 的防串根本意保留：各类型各一格，视频不会拿到图片的根。
- **混合输入问一次**（R7）：三类记的根相同就直接用；不同或缺失就问一次，答完同一个根写进四格，下一批混合不再问。
- **界面不再强制弹输出选择**：换模式后直接说明沿用了哪个位置并回到添加状态，只有确实没得沿用才打开选择面板。
- **自检逮到一个短路 bug**：`TryGetValue(...) && ApplySpec(...)` 在没记过时直接返回 false 却没清空，上一类的根留在了新类型里；已修，并把它写成了一条注释。
- 自检 120/120，含引擎 143/143；用例增 2 项（按类型回填、混合根不一致问一次）。

## V3.28.5 — F10 设置页（2026-12-06）

第十四批：把已经存在、却没有任何入口能碰到的设置接出来；顺带修掉一个"批次带着上一个模式的 QP 跑"的真 bug。

- **F10 = 设置页**：输出位置 / 冲突策略 / 顺序策略 / 分块大小 / 解码·滤镜线程 / 验证超时，每行显示当前值与一句解释，选中后进子列表，选完回到设置页看结果。页头写明作用范围：批次全是 Pending 时是"当前批次 + 之后的批次"，一旦有段开跑或出结果就只剩"之后的批次"。字母 `o` 仍直接开输出，F2 仍是添加别名——没有任何键丢掉原来的作用。
- **卡内 `O` 改输出**（DESIGN-UX §4.2）：关掉卡、以"从卡进来"的模式打开输出选择；选完作废旧报告并自动重跑预检，把新卡摆回来。选「取消」或从路径输入行 Esc 退出会清掉这个模式，之后正常选输出不会被误当成卡内修改。
- **未开跑批次跟随设置**：`QueueService.UpdateDefaults` 现在把冲突/顺序/线程/四类超时一起同步给未开跑的批次；有段不再 Pending 就不动（入队即锁定，有断言）。
- **修 bug**：以前只同步 `Mode`，不同步 `VideoEncoder` / `VideoAmfQpI` / `VideoAmfQpP`——从电影切到实拍后，批次自称实拍却仍带 22/24，命令行看着完全正常、产物是错的。
- 自检 118/118，含引擎 139/139；用例增 2 项（未开跑批次跟随默认值；有完成段后默认值不再改批次）。

## V3.28.4 — TUI 预检卡（2026-12-06）

第十三批：预检从"命令行能问"变成"按 F5 必看"，并顺手修掉一项从写下那天起就红着的自检。

- **F5 = 先预检，卡上 Enter 才开跑**：没有当前批次的有效报告（没跑过，或预检后又追加了文件）就先在后台跑 `PreflightService`，结果回到 UI 线程再弹卡。卡复用现有选择面板（`pickerPurpose="preflight"`），不另建一套焦点与键处理；数字键在卡上不再当"确认第 N 项"。后台任务只写字段，`PumpPreflight` 由 500ms 定时器在 UI 线程上落段并开卡，不跨线程碰控件。
- **卡上写什么**：模式（动漫标"参数临时"）、输出位置、视频/图片/音频计数（后两者标"未预检"）、GPU/CPU/跳过、源体积、预计耗时与口径，最多 3 条警告 + 3 条阻塞，末行说明 Enter 会不会开跑。
- **阻塞绕不过去**：`PreflightReady` 同时要求 `report.Ok`，有阻塞时连按两次 F5 也不会派发。
- **段级结论**：`Segment.PlannedEncoder` 由报告写入（一段内所有输入结论一致才写，否则留空），`OrderPending` 同类内按 `amf-hevc → 未知 → x265` 排；没预检时各段同权，顺序与 V3.28.3 完全一致。
- **修红项**：「取消回退 :: 强杀清理只删登记的 partial」一直是红的。复现到根因：Windows 上 `File.Delete` 可以返回成功而文件进入"删除挂起"（外部句柄未释放），随后 `File.Exists` 仍为真。`CleanupRegisteredTemps` 现在最多等 2 秒，只有文件真的消失才计入"已删除"，仍被占用的如实写日志；断言同样给这段宽限，不再要求瞬时消失。
- 自检 116/116，含引擎 137/137；用例增 1 项（同类内 AMF 提前、未知居中、CPU 收尾）。

## V3.28.3 — 冲突策略与顺序策略（2026-12-06）

第十二批：把两个 P1 的"决定"落成开关。都只在建批时冻结，命令行只写默认设置。

- **冲突策略 `ConflictPolicy`**：默认 `skip` 不传任何参数，已有同名产物仍走引擎自己的三态保护
  （`SKIPPED_EXISTS` 复用 / `SKIPPED_STALE_EXISTING` / `SKIPPED_UNTRACKED_EXISTING`），一个字节都不动；
  显式 `overwrite` 才在派发时加 `-Overwrite`（视频 `ReplaceFile`、失败有备份回滚；图片/音频同一开关）。
  命令行 `--overwrite`。**没有"加序号"**：续跑靠清单认同一个产物，加序号会让每次重跑都生成新文件。
- **顺序策略 `OrderPolicy`**：默认 `video-first`，`QueueService.OrderPending` 只决定"谁先当队首"
  （视频 → 音频 → 图片，稳定的 `OrderBy`，同类型内部顺序不变），`PickGroup` 的组内规则完全不动；
  `as-added` 保持首次出现顺序。`light-first` 按已确认口径不实现。命令行 `--order`。
- **口径说明**：两项都是批次设置，`--overwrite` / `--order` 与 `--mode` / `--chunk-size` 一样只写默认设置，对已入队批次无效。
- **回归**：`selftest` 115/115、`selftest --engines` 136/136。新增两项核心断言：
  `BuildArguments` 默认不含 `-Overwrite`、overwrite 才含；`video-first` 把 `[图片, 视频, 音频, 视频]` 的队首变成视频且不改动原列表，
  `as-added` 保持首次出现顺序。
- **仍未做**：TUI 预检卡（以及段级 GPU/CPU 排序所需的 `Segment.PlannedEncoder`）、F10 设置页。

## V3.28.2 — 预检落地（`PreflightService` + `fbe preflight`）、动漫模式数据上线（2026-12-06）

第十一批：V3.29.0 引导式流程的第一刀。开跑前先回答"能不能跑 / 分流几个 / 要多久"，
并把动漫作为数据层先上线。

- **`PreflightService`**：扫描 → 校验输出方式与输出根可写（由跑队列的这个进程亲自试建，跨进程能写不算数）→
  按卷对视频跑一次引擎 `-Plan`。命令行不是手抄的，直接调 `EngineRunner.BuildArguments`（与真正派发同一条），
  所以"预检说能跑、派发跑不动"这类偏差在构造上就不存在。
- **`fbe preflight [模式] <路径...> --out <目录> [--json]`**：退出码 `0` 可跑 / `1` 有阻塞 / `2` 用法错；
  `--json` 给机读报告（计数、逐文件 `plannedEncoder/sourceBytes/durationSeconds/pixelFormat/resolutionClass`、警告、阻塞）。
  实测 `E:\番剧\青春猪头少年不会梦到兔女郎学姐`（10 个视频、2.57 GB）：3 秒出结论，GPU 10 · CPU 0 · 跳过 0。
- **汇总口径**：GPU / CPU / 跳过三桶互斥（`SKIPPED_*` 不进编码器统计），图片与音频只报数量并标「未预检」——
  这两类引擎的 `-WhatIf` 是 `Write-Host` 文本，没有机读结果，预检不替它们编数字（PRD D6）。
  估时按 AMF 3.0x / x265 0.5x 与分辨率档位折算，`estimateBasis` 必须一起显示；**产物体积不预估**。
- **"未收"与"警告"分开**：动漫目录里十几个 `.torrent`/`.url` 会把真正该看的提醒挤出屏幕，现在未收项只报数量与前三个，
  明细进 `--json`；「参数是临时的」这类提醒排在最前。
- **动漫模式（数据层）**：`queue/modes.json` 与 `Modes.BuiltIn` 增加 `video-anime`（别名 `anime` / `动漫`），
  暂时沿用 `movie` 的 profile 与 AMF QP 22/24，并带 `temporary: true`，预检报告与后续界面据此标注"临时参数"。
  样片扫描定稿后只改 `modes.json` 与 `Compress-Video.ps1` 的 `Profiles` 两处。
- **引擎读取侧**：`EngineFileResult` 增加 `plannedEncoder/sourceBytes/durationSeconds/pixelFormat/resolutionClass`，
  由 `-Plan` 的 `files[]` 读入；普通编码的 `files[]` 没有这些键，保持 `null`。
- **回归**：`selftest` 113/113、`selftest --engines` 134/134、`Test-Docs-Consistency` 27/27、
  `Test-Queue-Machine-Interface` 38/38。新增三项核心断言：分流计数与估时口径、动漫模式存在且标临时、
  未选输出方式时给阻塞且不起引擎（模式循环顺序断言随之更新为 7 个模式）。
- **仍未做**：TUI 预检卡（命令行先通）、冲突策略、顺序策略、F10 设置页——这些留给 V3.29.0。

## V3.28.1 — 引导式流程设计定稿、引擎预检字段（2026-12-06）

第十批：把 V3.29.0「引导式流程」的设计从评审包落进仓库并定稿，同时先补齐预检要读的引擎字段。
这一步只有文档 + 可选字段，行为与 V3.28.0 一致。

- **设计文档落地**：`docs/PRD-V3.28.0-GUIDED-FLOW.md`、`docs/DESIGN-UX.md`、`docs/GUIDED-FLOW.md`、
  `docs/MIXED-BATCH-FLOW.md` 进入仓库；PRD §11 由"待确认"改为"已定稿"，写入 2026-12-06 确认的六项与两项补充，
  并补 §11.1 的八条设计增量（D1–D8）。
- **六项定稿**：顺序策略默认 `video-first`（视频 → 音频 → 图片，视频内 GPU 先于 CPU，`light-first` 不实现）；
  动漫先沿用 `movie` 的 profile 与 QP 22/24 上线、扫描后再优化；冲突默认 `skip`；混合批次各类型记忆根不一致问一次；
  设置页用 `F10`、`F2` 保持"添加"别名（**没有键的既有含义被改变**）；动漫参数用 `Invoke-Benchmark-Sweep.ps1` + VMAF 定稿。
- **键位表校准**：`DESIGN-UX.md` 里 F2 设置改为 F10，`O` 改为卡内专用（不再有 F10 别名），失败详情展开改用选中行 `v`，
  并删掉"F2 含义变化需在 CHANGELOG 说明"的告警——这个变化被取消了。
- **引擎预检字段**：`Compress-Video.ps1` 的 `Get-QueueFileResults` 在 `-Plan` 模式下为 `files[]` 增加
  `plannedEncoder` / `sourceBytes` / `durationSeconds` / `pixelFormat` / `resolutionClass`，
  预检不必再为每个文件单独跑 ffprobe。增量字段，未加 `-Plan` 时输出不变。
- **已验证**：`-Plan` 可与 `-QueueResultPath`、`-QueueJobId` 同用（实测 1080×606 AVC 8-bit 样片：
  `plannedEncoder=amf-hevc`、`sourceBytes=153392305`、`durationSeconds=1504.16`、`pixelFormat=yuv420p`）。
- **`Test-Queue-Machine-Interface` 从 36/38 修到 38/38**：自 V3.27.0 把 `percent` 改成「单文件内进度」后，
  该测试仍要求跨文件全局单调，`file-start` 归零被当成回退；这两个用例从那时起就是红的，只是它不在发布清单里。
  现在断言改为「同一个 `source` 内单调不减」，跨文件归零是契约的一部分。顺带说明：发布检查要把它加进去。
- **本版不含**：`PreflightService`、`fbe preflight`、TUI 预检卡、冲突策略、顺序策略、F10 设置页——这些是 V3.29.0。

## V3.28.0 — 模式数据化、编码器与 AMF QP 随模式下发（2026-12-06）

第九批：复核 V3.27.0 后，收口方案层两处"说了没落地"——模式从代码里的硬编码变成数据，
编码器与 AMF QP 真正随模式派发到引擎，电影模式在 GPU 路径上第一次有了实际差别。

- **`queue/modes.json`**：模式配置集中在 `queue/modes.json`（`id/label/kind/aliases` + 各类型 profile、收益门槛、`encoder`、`amfQpI/amfQpP`），
  `Modes` 启动时按"可执行文件旁边 → 上溯 6 层 → `FBE_MODES_PATH`"顺序查找，文件缺失或内容不合法时回退 `Modes.BuiltIn`（同一份默认值），
  不会因为数据文件写坏而启动失败。`Modes.SourceLabel` / `Modes.LoadError` 暴露来源与错误，
  状态栏和自检可以直接看出文件到底有没有被读到。
- **数据校验**：`id` 唯一、`kind` 可识别、`amfQpI/amfQpP` 必须成对且落在 0..51；`encoder` 只接受 `auto` / `x265`——
  写成 `amf-hevc` 整份文件被拒收，因为强制 AMF 会让 10-bit 源整片 `SKIPPED_AMF_10BIT`，这不是"选项不好"而是"数据写错"。
  任何一条不合法都整份拒收并回退内置默认，半份模式表比坏值更难排查。
- **派发**：`EngineRunner` 视频分支在模式声明非 `auto` 编码器时传 `-Encoder`，QP 成对时传 `-AmfQpI/-AmfQpP`。
  `auto` 与"没有 QP"都不传，V3.27.0 及更早批次的命令行逐字不变。
- **电影 22/24 落地**：`video-movie` 携带 QP 22/24，实拍/MMD/混合仍是 24/26。此前 AMF 走 CQP 只用引擎默认值，
  三档 profile 只改 x265 的 CRF 与参数，8-bit 源在 auto 下实拍/电影/MMD 的产物完全相同；这一步才让"电影模式"在 GPU 路径上有意义。
- **迁移宽限（只对新批次生效）**：QP 进了参数指纹，直接改默认值会把存量电影产物从 `SKIPPED_EXISTS` 打到 `SKIPPED_STALE_EXISTING`、整库重压。
  `Compress-Video.ps1` 现在额外计算一份"按旧默认 24/26"的签名，只有"本次 QP 偏离默认 **且** 清单与该旧签名逐字相同"才放行，
  并每批记一次 `existing-qp-migration-grace`；其它任何差异（CRF/profile/滤镜/尺寸）仍判 stale，
  一旦以新模式重压，清单里就是新 QP，宽限分支自然不再命中。
- **有意不做**：`动漫` 模式没有加——它的 QP 与 x265 参数尚未用样片扫描确定，套 MMD 的数值等于编数据；
  数据文件已就位，参数定了加一行即可。预检汇总暂不覆盖图片与音频（用户选择先不做），视频侧 `-Plan` 已有能力未接进队列。
- **回归**：`selftest` 110/110、`selftest --engines` 131/131、`Test-Docs-Consistency` 27/27、
  新增 `Test-Video-Qp-Grace.ps1`（旧 QP 产物复用 + 30/32 不被误放行）、`Compress-Video.ps1` AST 解析通过。

## V3.27.0 — 逐文件结局、Skipped 状态、跨卷 Add 修复（2026-12-06）

第八批：把分块组从"整组一个结局"推进到逐文件结局，并清掉 P2 的几处边界。

- **逐文件事件**：三个引擎在每文件开始/结束时写 `file-start` / `file-done`（`source/index/total/status/skipReason/output/validationLevel`）。
  `EngineRunner.ApplyProgressLine` 在 `file-done` 时立即落段状态；`ApplyGroupOutcomeLocked` 对已经是终态的段不再改判——
  同组后一个文件崩了，前一个已完成的文件不会跟着变成 Failed/Interrupted。进程级崩溃时当前/未跑文件仍会失败，这是已知限制。
- **`SegmentState.Skipped`**：普通 `SKIPPED_*`（不含 `INVALID/STALE/UNTRACKED_EXISTING`、`LOCKED`）成为独立终态，
  列表用 `↷`，汇总单独计"跳过"；旧快照只有 `Completed + FileStatus` 时仍由 `IsSkipped` 识别，不需要迁移。
- **跨卷 Add 修复**：`ApplyMirrorRootLocked` 拒绝候选时只清了 `scan.Candidates`，本地 `accepted` 仍非空，调用方于是照样追加了一段。
  现在 `accepted.Clear()`，整次追加真正变成 no-op；新增服务级自检（本批已有 E 盘段 + 新加 C 盘文件）。
- **进度截断保护**：progress 文件变短（轮转/截断）时 `ReadProgress` 归零 offset 并丢弃半行，不再卡在旧长度之后。
- **快照重试故障注入**：`SaveSnapshotSafe` 的 4 次退避重试抽成 `TrySaveWithRetry`；自检注入 IO 异常，验证第 3 次成功、连续 4 次只回报一次且不抛出。
- **引擎路径逻辑自动测试**：新增 `Test-Engine-PathLogic.ps1`，用 AST 从三个引擎里取出真实的 `Get-CommonAncestorDir`，
  各跑 8 个用例（同目录、兄弟目录、卷根、跨卷、同/不同 UNC 共享、单文件、大小写），不执行引擎主体；pwsh 7 与 5.1 均通过。
- **5.1 解析**：移除 `Compress-Audio.ps1` 里剩余的 `??`，5.1 至少能解析；引擎仍按 README 要求用 pwsh 7 运行。
- **回归**：`selftest` 110/110、`selftest --engines` 131/131、`Test-Docs-Consistency` 27/27、`Test-Engine-PathLogic` 3×8。

## V3.26.2 — 图片逐文件结果、一图一段（2026-12-06）

第七批：把图片从"整批一个状态"改成逐文件可见，并修掉由此暴露的图片进度字节串段。

- **图片 `files[]`**：`Compress-Image.ps1` 的 `Write-QueueResult` 增加 `-Files`，逐文件写
  `path/status/output/skipReason/validationLevel`，与 CSV 同源。`SKIPPED_NOT_SMALLER` 不再显示成完成；
  `output` 只在真正发布（`SUCCESS`）或复用已有产物（`SKIPPED_EXISTS`）时给出，跳过行不再报一个不存在的计划路径。
- **一图一段**：图片入队从"一次添加合成一段"改为一图一段；`PickGroup` 仍把同卷图片段合并成一次
  `-InputListPath` 调用，批量启动开销不变，但每张图各有状态/产物/失败原因，坏图只失败自己，
  `RetryFailed` 也只重跑那一张。
- **进度归属**：图片逐文件进度补 `source/index/total`。此前组内最后一张图的 `sourceBytes/outputBytes`
  会广播给所有图片段，实际省 11 KB 的批次可能报成 -660 KB；现在字节数与百分比都只落对应段。
- **状态口径**：`SKIPPED_LOCKED`（输出根被另一实例占用）归入失败/需处理，不再算完成。
- **回归**：`selftest` 106/106（+3：图片同卷/跨卷分组 1、状态映射 1、进度归属 1）、
  `selftest --engines` 127/127、`Test-Docs-Consistency` 27/27。
- **已知限制**：同一次引擎调用发生进程级崩溃时，该组图片仍会一起失败；分块组内的段在整组结束前保持 `Running`。

## V3.26.1 — 盘根/UNC 公共祖先、跨卷分块、编码中取消（2026-12-06）

第六批：复核外部 Code Review 的 P0/P1/P2。三条硬问题都在这版收口，另外补了图片跨卷分段与一批可观测性修复。

- **P0 公共祖先**：三个引擎的 `Get-CommonAncestorDir` 与 C# `MediaKinds.CommonAncestor` 统一改成
  `[IO.Path]::GetPathRoot` + 相对段比较。`D:\Movies + D:\Anime` 返回 `D:\`（不再拼出 `D:\D:`），
  UNC 保留 `\\server\share`（不再退化成 `nas\share`），不同共享/跨盘返回 `$null`/空串。
  新自检还抓出第一版 C# 重写的第二个 bug：同卷但相对段无交集时被误判为跨卷，返回空串。
- **P0 队列跨卷**：`AddSegmentsLocked` 按（类型, 卷根）分桶并保持首次出现顺序，`PickGroup` 只在同卷内合并；
  跨卷批次没有镜像根，外部模式下每段各自 `-InputPath`，不会再出现整组因 `result.json` 缺失而失败、
  重试分组不变而永久失败。图片跨卷也会拆成多段，不再"一张失败整段失败"。
- **P1-1 编码中取消**：`Compress-Video.ps1` 的 `Invoke-FfmpegWithProgress` 在 1 秒等待切片与每行进度后
  检查取消文件，命中即杀 ffmpeg 进程树；调用方随后删掉未发布的临时文件。两小时的电影按 F8 不再编完才停。
- **P1-2 进度归属**：`ReadProgress` 改为按字节缓冲、按换行切行后再解码，跨读截断的多字节字符不再毁掉整行；
  三个引擎的逐文件进度行补上 `source/index/total`，队列按 `source` 只更新对应段，并把整批百分比换算回本文件百分比。
- **P2/可观测性**：worker 的快照保存改走 `SaveSnapshotSafe`（IO 占用重试 4 次后记事件并提示），
  结果回填异常时把仍在 Running 的段标 `Interrupted`，不再让 worker 静默死亡；
  `IsSkipped` 以 `result.json` 的逐文件 `status` 为准（旧快照才退回 reason 前缀）；
  `RetryFailed` 清掉上一轮的验证级别/清单/RunId/FPS/速度/ETA/编码器/字节数。
- **文档契约**：`Test-Docs-Consistency` 新增一项，比对 `MediaKinds.VideoExtensions` 与
  `Compress-Video.ps1` 的 `$script:VideoExtensions`，两份 25 个扩展名必须一致。
- **回归**：`selftest` 103/103（+15 项：公共根 6、卷根 2、跨卷分组 3、混合单类首建 1、进度解码 1、跳过口径 1、重试清理 1）、
  `selftest --engines` 124/124、`Test-Docs-Consistency` 27/27。
- **口径**：`-ChunkSize > 1` 只建议用于大量小文件；电影/动漫保持 1。图片段仍是"一段多图 + 批次级状态"，
  分块组内的段在整组结束前保持 Running——两条作为已知限制保留。
## V3.26.0 — 一个批次同时装视频、图片、音频（2026-12-06）

第五批：混合模式。以前"第一次添加决定整批类型"，一个混合文件夹得拆三批、切三次模式、选三次输出位置。

- **新增「混合 · 视频+图片+音频」模式**（`--mode mixed`，别名 `mix` / `混合`）：只有显式选它，空队列的混合输入才会建混合批次；
  没选时仍按 R3 整次拒绝，提示里给出"切混合模式"这条路——不静默替用户挑一类。
- **类型下移到段**：`Segment.Kind` 记录每段类型，批次用 `MediaKind.Mixed` 哨兵，类型锁跟着批次走「混合」。
  于是混合批次跑起来之后**追加任何类型都收**，不再被"单类型锁"挡回。老快照的段没有 `Kind`，读回 `None` 后回退批次类型，行为与 V3.25 一致。
- **派发不跨类型**：`PickGroup` 只取队首同类型的段，`-ChunkSize` 合并不越类型，图片段永远单独一组；
  `EngineRunner` 按这一组的类型选脚本与参数——同一批里图片段跑 `Compress-Image.ps1 -MaxWorkers 1`，音频段跑 `Compress-Audio.ps1 -Preset archive`。
- **状态展示按类型汇总**：状态行与 `fbe-queue status` 输出「混合（视频 2 / 图片 5 / 音频 1）」，由段统计而来。
- **顺手修一个统计口径**：音频引擎成功后把原因写成"已发布"，队列以前把任何非空 reason 都算"跳过"，
  于是一整批成功的音频在汇总里全显示成跳过。`IsSkipped` 现在只认 `SKIPPED` 前缀。
- **文档**：新增 `docs/PRD-V3.26.0-MIXED-BATCH.md` 与 `docs/MIXED-BATCH-FLOW.md`
  （入队判定、派发循环、段状态机、端到端时序四张 Mermaid 图 + 关键代码位置表）。
- **回归**：`selftest` 88/88（+8 项混合断言）、`selftest --engines` 109/109（E2：真起三个引擎跑完混合批次）、
  `Test-Docs-Consistency` 26/26。
- **已知限制**：图片引擎只回批次级状态，被 `SKIPPED_NOT_SMALLER` 跳过的图在队列里仍记 Completed；已在 PRD §9 写明。

## V3.25.16 — 换模式就得重新选落点、屏幕上的字终于能复制（2026-12-05）

第四批（TUI 操作优化）。三件事：模式确认后直接进添加状态、换模式强制重设输出、TUI 内容可复制。

- **输出方式变三态**：`source` / `external` / **未选**（空串）。以前 `external` + 空根和"已选"分不开，
  换模式后还沿用上一类的输出目录，图片和音频悄悄混进视频根里也没人看得出来。
- **换模式（F6）清空输出并强制重选**：套完预设把输出方式清成"未选"，立刻弹输出方式面板。
  清空只作用于下一批——已入队批次的设置入队时已冻结，`UpdateDefaults` 遇到空输出方式会跳过，
  不会把在排队文件的落点改掉。
- **未选输出方式不再"先加进去再说"**：`QueueService.Add` 直接返回"还没选输出方式"及设置方法，
  `Start` 同样拦住，命令行 `fbe-queue add` 退出 2 并提示 `--out` / `--here`。
  （`external` 已选但根为空的旧路径保持原行为：照旧入队并提示。）
- **选完模式/输出直接进入添加状态**：路径输入行自动打开并聚焦，不用再按一次 `Enter`。
  如果用户先敲了路径才被要求选输出，路径会被记住，选完自动入队，不用重敲。
- **复制（这次的两个修法）**：TUI 从来没有鼠标交互却在开着鼠标捕获，拖选被终端当成界面事件吞掉，
  于是"选中→复制"永远不生效。启动时改为 `Application.IsMouseDisabled = true`，
  Windows Terminal / conhost 都能原生拖选、`Ctrl+C` 复制。
- **F11 / `Ctrl+Y` 复制当前视图**：把状态行、当前文件、批次行、队列列表、最近 4 条消息整段送进系统剪贴板，
  纯文本（无 ANSI、无框线），粘进聊天窗口就能读。文本由纯函数 `BuildSnapshotText` 生成，自检直接断言格式。
  落地方式先 `clip.exe` 再把 Terminal.Gui 的 `Application.Clipboard` 当兜底——后者在部分驱动下会
  "返回成功但剪贴板没变"，只认它等于没复制。Windows Terminal 把 `F11` 当全屏，那里用 `Ctrl+Y` 或直接拖选。
- **自检与文档**：`fbe-queue selftest` 80 项（原 72）、`--engines` 100 项；`Test-Docs-Consistency` 26/26。
  README、queue/README、QUICKSTART、CLI-AND-TUI-USAGE、CODE-MAP 同步键位表（F11/Ctrl+Y、换模式必重选）与
  `queue-selftest: core=80` 标记。
## V3.25.15 — 日志不再住进片库、坏环境有据可查（2026-12-05）

第三批：用户提的"日志和 JSON 默认写到默认目录"，外加故障注入回归。

- **日志/JSON 默认目录**（用户需求）：三个引擎不再把 `_logs` 写在输出根（`-OutputMode source` 时
  甚至写在源目录里）。默认落点统一为
  `%LOCALAPPDATA%\FFmpegBatchEncoder\logs\<video|image|audio>\<runId>\`，
  `batch-*.log`、`events-*.jsonl`、`report-*.csv`、`summary-*.json`、ffmpeg/vips 诊断日志全在里面。
  输出目录只剩产物与 sidecar，镜像、备份、同步工具不会再把日志当数据搬走。
- **`-LogDirectory` 三个引擎统一**：显式值原样使用（音频侧保留 `-LogDir` 并加同名别名，老命令不改）；
  `-Plan` / `-WhatIf` 仍走 `%TEMP%`，干跑不留目录。图片侧的 worker 子进程由父进程显式下传同一个目录，
  不再按自己的 runId 各建一个空日志目录。
- **建不出来就降级**：权限、漫游配置、盘掉线导致日志目录无法创建时，退到
  `%TEMP%\ffmpeg-batch-encoder-<engine>-logs-<runId>`，写 `log-dir-fallback` 事件、控制台给一行提示，
  批次照常跑完——丢报表不该等于丢编码。
- **队列按 job 归置**：`EngineRunner` 给每个 job 传 `<队列日志根>\jobs\<jobId>`，`queue-<jobId>.log`
  与引擎报表相邻；不再让每夜几十个 job 在默认日志根里散成互不关联的 runId。
- **跟随改动**：`Search-Logs.ps1` 默认检索根改成用户级日志根（`-Root` 仍可指旧 `_logs`）；
  `Run-NightBatch.ps1` 失败提示不再让人"检查各输出目录的 _logs"；`Compress-AudioForUpload.ps1`
  报表默认落 `...\logs\upload`。
- **新回归 `Test-Log-Directory.ps1`**（20 项）：三引擎默认落点、输出目录无 `_logs`、
  显式 `-LogDirectory` 生效、不可写时降级并留提示。
- **新回归 `Test-Fault-Injection.ps1`**（15 项判定 + 2 项 SKIP）：输出目录 ACL 拒写（逐文件 `FAILED`、
  退出码 1、无产物、无 partial、秒级返回）、UNC 断链（快速失败且报错带路径）、目标文件被独占锁定
  （旧文件 SHA-256 不变、无 `.fbe-bak-*`、无 `.partial`）。**磁盘写满（ENOSPC）与跨卷回滚全链路
  显式标注未覆盖**：前者需要容量受限的卷，后者需要能精确控制 `ReplaceFile` 失败的卷，本机造不出来，
  不写"假通过"。
- **既有测试适配**：26 个测试脚本里 50 + 43 处引擎调用改为显式传 `-LogDirectory <输出>\_logs`，
  断言口径不变（它们测的是编码行为，不是日志位置）；另有 3 处 splat 与 6 处参数数组同步。

回归：`selftest` 72/72、`selftest --engines` 92/92、`Test-Log-Directory` 20/20、
`Test-Fault-Injection` 15/15（+2 SKIP）、`Test-Media-Contract` 65 项、`Test-Docs-Consistency` 全绿、
`Test-Regression` 全绿、图片 9 个测试全绿、音频 17/17 与 15/15。

## V3.25.14 — 列表看得懂、承诺落到引擎（2026-12-05）

第一批把"停"修住了；这一批补"看得见"和复核报告里的四条 P2。

- **TUI 展示**（用户需求）：文件压完就在名字旁给结果——`比率 38% · 12s`；失败直接写关键原因
  （截到 72 字符，一个坏文件不至于把屏幕刷满）；跳过写 `SKIPPED_XXXX`，不再冒充成功。
  列表下方一行变两行：第一行仍是批次配置，第二行是汇总——`耗时 9s  成功 1 · 跳过 1 · 失败 1 ·
  取消 0 · 待处理 1 / 共 4  总节省 620 MB`；整批变大时写"总体积增加 2.0 MB"而不是负节省。
  口径全部抽成纯函数（`Batch.Summarize` / `Segment.RatioPercent` / `Segment.Elapsed`），
  断言不依赖界面；`QueueService` 用发布后的真实文件长度补 `OutputBytes`，
  失败原因按 跳过原因 → 引擎日志尾 → 消息 取值。
- **音频 framemd5 流式比对**（P2-01）：原来把两份 framemd5 全量读进内存、正则抠出所有哈希、
  拼成两个大字符串再比。现在两个 ffmpeg 逐帧读、一次只持有一行，第一帧不一致就收工并杀两个进程。
  比对前先 `asetnsamples=n=4096:p=1` 统一分帧——WAV 解码是 4096 样本/帧、FLAC 按编码块
  （默认 1024），不统一的话同一段音频会因为帧边界不同被判成"输出非无损"。
- **解码/滤镜线程默认半核**（P2-02）：`-DecoderThreads` / `-FilterThreads` 默认由 0（= 全部核）
  改为 -1（= 自动：逻辑核数一半，落在 2..8），队列也逐项透传；0 仍是"交给 ffmpeg 决定"，>0 固定。
  `batch-start` 日志标注 `（自动:半核）`。解码 + 滤镜 + 硬件编码同时吃满是长批次掉电的典型组合。
- **稳定判定多次采样 + 强制加入**（P2-04）：窗口内按 `StableSamples`（默认 3）多次采样，
  不再只比两个点——拷贝工具恰好在两次采样间停顿就会被误判"已稳定"。`fbe-queue add --force-unstable`
  （命名管道请求同样携带）把仍在写入的文件也收下，并单独记进 `UnstableAccepted`、单独提示。
- **覆盖发布带备份事务**（P2-05）：`ReplaceFile` 不可用时的回退不再是裸 `Move-Item -Force`。
  先把旧文件改名成 `<dest>.fbe-bak-<时间戳>`，再移动新文件；成功删备份，失败把备份移回去
  （`publish-rollback` / `publish-rollback-failed`）。以前磁盘写满正好卡在这一步，就是旧文件没了、
  新文件也不完整。
- **文档基线纳入契约**（P3）：`Test-Docs-Consistency` 新增"queue/README 适用基线 = VERSION.txt"。
  这一行以前没有任何断言，所以写着 V3.24.0 时 25/25 照样全绿。

回归：`selftest` 72/72、`selftest --engines` 92/92、`Test-Media-Contract` 60 项 0 失败、
`Test-Docs-Consistency` 全绿、`Test-Audio-Encode` 17/17、`Test-Audio-Routing` 15/15。
## V3.25.13 — 取消停下来得及、超时兜得住（2026-12-05）

三处都在"停"这条路上：取消停不住、超时不存在、强杀后留垃圾。

- **队列取消回退**（P1-02）：`AssignProcessToJobObject` 失败以前只写一行警告，绑定结果没人记；
  宽限到点后去叫 `TerminateJobObject`，而**空作业也返回 TRUE**，于是"终止成功"却什么都没杀。
  更糟的是超时分支每 200ms 重进：日志按 5 行/秒无限膨胀，`while` 又没有出口，
  `finally` 里的 `process.Kill` 与 `Dispose`（`KILL_ON_JOB_CLOSE`）这两道兜底永远走不到。
  现在 `RunningJob` 记 `JobAssigned` / `KillAttempted`，宽限分支只执行一次；未绑定直接进程树强杀，
  `TerminateJobObject` 返回失败也回退强杀；强杀后再给 15 秒收敛窗口（`KillSettleSeconds`），
  仍不退出就放弃等待、标 `Interrupted` 并把原因写进段消息。`KillTree` 不再无条件返回 true。
- **超时参数**（P1-03 视频侧）：队列从来没给引擎传过超时，`-VerifyTimeoutSeconds` 默认 0 = 不限时，
  所以队列派发的视频任务在解码验证阶段一直是"永久等"。现在 `-1` 表示按媒体时长推导
  （`max(120, 时长×1.5)`），0 = 关闭，>0 = 固定；`BatchSettings` 的
  `VerifyTimeoutSeconds` / `ProbeTimeoutSeconds` / `StallTimeoutSeconds` 逐项透传。
- **音频进程执行器**（P1-03 音频侧）：探测、编码、framemd5、全解码四处裸 `WaitForExit()` 全部换成
  `Invoke-AudioNative`——异步读双流（顺手修掉 stdout/stderr 顺序读的死锁风险）、超时强杀进程树、
  杀不掉就抛错。新增 `-ProbeTimeoutSeconds 120` / `-EncodeTimeoutSeconds`（-1 = 时长×6）/
  `-VerifyTimeoutSeconds`（-1 = 时长×3）。编码期间**每 250ms 轮询取消文件**：
  以前取消检查在 `Invoke-AudioEncode` 返回之后，ffmpeg 卡死时按取消完全无效。
- **强杀后的临时产物**：引擎被 `TerminateProcess` 杀掉时它的 `finally` 不会执行，`.partial` 会留在磁盘上。
  引擎现在把创建的临时路径登记到 `jobs/<jobId>.temps.txt`，队列只在强杀后删这些登记路径，
  并再校验文件名含 `.partial`——不按 `*.partial.*` 通配，因为 `xxx.partial.mp4` 在本引擎里是合法源文件。
- **三种取消语义**：`F8` 一次 = 文件边界停（引擎做完当前文件退出 90）；3 秒内再按 = 立即强杀
  （当前文件不完成）；宽限 30 秒到点 = 自动强杀。`queue/README.md` 补了对照表，`F8` 的升级判定抽成
  `QueueTui.ResolveCancelCurrent` 纯函数，自检直接断言两档边界。
- **测试**：`fbe-queue selftest` 核心 49 → **58**（新增取消回退 7 项 + 强杀清理 1 项 + F8 两档 1 项），
  `--engines` 69 → **78**；`Test-Audio-Encode` 17/17、`Test-Audio-Routing` 15/15、
  `Test-Verify-Timeout` 与 `Test-Probe-Timeout` 全绿。`queue/README.md` 的"适用基线"从 V3.24.0 更到 V3.25.13。
## V3.25.12 — 每种输出方式都报不可写（2026-12-05）

两件事叠在一起，一个是我们自己的 bug，一个是本机对进程的写入拦截。

- **改了输出方式等于没改**：`ApplyOverrides` 只写 `Defaults`，而批次是在入队那一刻克隆的设置。
  先加文件、再按 F10 换输出目录，换的只是"下次"，`F5` 仍然拿旧目标去验——于是每个输出方式都"不可写"。
  现在 `UpdateDefaults` 会把改动同步到**还没开跑**（全部 Pending）的当前批次，切到 external 时重算镜像根；
  已经有完成/失败段的老批次不动。
- **拒绝时带上证据**：门禁消息里每个目录后缀系统原文（`UnauthorizedAccessException: ...`），
  同时往事件流写一条 `preflight-failed`；新增 `fbe-queue probe <目录...>`，用的就是门禁同一套探针，
  可以单独问"这个目录到底能不能写、为什么不能"。
- **本机真因**：同一个 exe，放在仓库里只能写仓库内，挪到 `%USERPROFILE%\Documents\` 或 `D:\Tools\fbe\`
  就能正常写媒体目录（explorer 启动、WMI 启动、终端启动三种方式都试过）。也就是说这套执行环境会给
  "跑在仓库目录里的程序"套一层写入范围限制，跟文件 ACL、跟账号权限都无关。
  因此把构建产物装到仓库外：`D:\Tools\fbe\`，旁边放 `fbe-repo.txt` 指回仓库，`Program.ResolveRepoRoot`
  会读它（`--repo` 仍然优先）。装好后 `probe` 三个媒体目录全部可写，`selftest --engines` 69/69 通过。
- 自检 49 核心 / 69 含引擎；文档一致性 25/25。

---
## V3.25.11 — 压制门禁：输出目录不可写就别开跑（2026-12-05）

「任务全部失败」+「有一条输出是源文件的 2.x 倍」——查下来是两件事。

- **8 个段各失败 1 秒**，日志里都是同一句：`CreateDirectory` 建 `<源目录>\_logs` 被拒。
  源文件旁模式要在源目录里写报告，那个目录当时对子进程不可写；队列还是照常起了 8 个 pwsh，
  界面上只留下「result.json 缺失」，真正的报错埋在 `queue-*.log`。
- **门禁**：`Start()` 现在先验目标目录——external 验输出根，源文件旁验每个待处理段的源目录，
  用「建一个探针子目录再删掉」实测（和引擎建 `_logs` 是同一类操作）。任何一个不可写就**不派发**，
  直接把不可写路径和改法打出来（换 `--out <可写目录>`），段保持 Pending。
- **失败原因透传**：引擎没写 result.json 时，段的说明里带引擎自己喊的最后一句
  （去 ANSI、跳过 `[queue]` 行、截 300 字），不再只有「result.json 缺失」。
- **加文件不再自动开跑**：worker 接线之后，`add` 会释放唤醒信号、`_paused` 默认 false，
  于是文件一加就开压，用户还没确认模式和输出方式。现在批次只由 `Start`（F5）放行，
  加文件、重启都停在待处理。
- 自检 44 → 48 核心 / 64 → 68 含引擎，新增 4 项覆盖探针判定、报错提取、以及「不可写时 Start 拒绝派发」。

---
## V3.25.10 — 队列从来没有派发线程（2026-12-05）

报的是「已开始任务，查看进度」，查下去发现根本没开始。

- **现象**：`status` 一直是 `批次 Idle / 完成 0 · 等待 8 · 运行 0`，`jobs/` 下没有 `.progress.jsonl`，
  也没有 ffmpeg 进程；`F5` 的消息（`开始派发队列。`）倒是正常打出来了。
- **根因**：`QueueService.Start()` 只做三件事——清 `_paused`、存快照、`_signal.Release()`。
  真正在 `_signal.Wait` 上等信号、然后挑段派发的是 `StartWorker()` 起的线程，而 `StartWorker()`
  全仓只有 `SelfTest.cs` 的两处调用，TUI 侧一处都没有。于是信号放出去了，没人接。
- **为什么自检一直是绿的**：自检自己在断言派发前调了 `StartWorker()`，把接线漏洞绕过去了。
- **修法**：TUI 改用 `QueueTui.CreateService(store, repoRoot, logDir)`，里面建完服务立刻
  `StartWorker()`；新增 `QueueService.IsWorkerRunning` 让「有没有人在驱动队列」变成可观测状态；
  新增核心自检并排构造裸服务与 TUI 服务，断言 `worker=False` / `worker=True`，以后再漏掉就红。

---
## V3.25.9 — 逐个按键复核（2026-12-05）

修完 F5 之后把其余键位整体过了一遍，不是只看被报的那个。

- **键位改成表驱动**：`UiCommand` + `MapFunctionKey` / `MapLetter`，自检直接断言 `Enter` / `F1`–`F12` 与全部字母回退。
  以后改错一个键、或把 `c`（取消当前段）和 `C`（取消整批）弄反，自检会红。
- **面板开着时字母不再穿透**：以前模式/输出面板开着按 `c` 会先收起面板再取消当前任务，按 `q` 直接退出；
  现在面板开着只认 `↑↓` / 数字 / `Enter` / `Esc`。
- **输入行被功能键打断会说一声**：以前 F6/F10 等会静默丢掉框里的文字，现在提示「已放弃输入行里未提交的内容」；
  `F5` 仍然先提交再开始。
- **`F9` 取消整批要按两次**（3 秒内），第一次只提示不动手——这是唯一一个一次误触就废掉整批的键。
- **`F1` 打开按键帮助面板**（14 行，`Esc` 关闭）；`F11` 明确留给终端全屏，不抢。
- 开始/暂停/取消/重试/清理本来就会通过 `QueueService` 的消息回显，这部分不变。
- 自检 41 → 43 核心 / 59 → 61 含引擎；`QUICKSTART` 与 `queue/README.md` 的按键表补上 `F1`、两按 `F9`、面板不穿透字母。

## V3.25.8 — 路径输入行开着时 F5 不再失联（2026-12-05）

现象：TUI 里按 `F5` 完全没反应，队列明明有 8 个待处理段、模式与输出方式都已就绪。

根因：窗口按键处理的第一行是 `if (input.Visible) return;`。只要「路径：」输入行在屏幕上（Enter/F2 打开过，
空回车提交后又会再打开），**所有**按键——包括全部功能键——都被这一行吞掉，界面看着像死机；唯一的痕迹是消息区
连着几条「未输入路径。」。

- 输入行开着时只有普通字符留给输入框：`F1`–`F12` 仍然进窗口处理，其中 `F5` 先把已输入的路径提交，再开始。
- 同类问题也修在选择面板上：之前面板一开，所有功能键都被吃掉。现在 `F5` = 确认当前项并继续，
  其余功能键先收起面板再照常执行（`↑↓` / 数字 / `Enter` / `Esc` 行为不变）。
- `StartIfReady` 一定有回音：空队列提示先加文件，批次已跑完提示追加或清理，缺输出方式就弹输出方式面板，
  真正开始时打印「开始派发：N 个待处理段」。以前空队列或已跑完时按 F5 是静默无操作。
- 引擎、快照格式、命令行参数都没动；自检仍是 41 核心 / 59 含引擎。

## V3.25.7 — CLI 与 TUI 归到「任务 → 模式 → 输出方式」（2026-12-05）

V3.25.5 给了模式预设和输出根，但两个入口都还要用户自己搬管道：CLI 要写 `add <路径> --mode video-movie --output <目录>`；
TUI 的 F6 是五个模式**盲循环**，选项看不见；而且**两边都没有办法选「产物写在源文件旁」**（`OutputMode=source`），
只能手改 `queue-v1.json`。

- **模式短名**：`live` / `实拍`、`movie` / `电影`、`mmd`、`photo` / `照片`、`archive` / `音频`，Id 与短名都认，大小写不敏感。
- **第一个位置参数就是模式**：`fbe-queue movie "D:\in" --out "D:\Encoded"`，等价于
  `add "D:\in" --mode video-movie --output "D:\Encoded"`；这个词是磁盘上真实存在的文件/目录时仍按路径处理。
- **输出方式二选一**：`--out`（=`--output`）镜像到输出根，`--here`（=`--same-dir`）写在源文件旁；同时给会被明确拒绝。
  `status`、`add` 回显、TUI 状态栏统一用同一句话（`源文件旁` / `指定目录 X`）。
- **TUI 改成选择面板**：F6 列出五个模式（↑↓ + Enter，数字键直选），F10 问「源文件旁 / 指定目录… / 取消」，
  只有选「指定目录」才落到路径输入行。首次启动按「模式 → 输出方式」两问走一遍；F5 的守卫改成弹出输出方式面板，
  不再把人丢进一个输入框。选择面板的按键标了 Handled，避免同一个 Enter 继续冒泡把路径输入行顶出来。
- **自检** 38 → 41 核心 / 56 → 59（别名解析、模式优先的命令行解析、`--out` 与 `--here` 互斥、`--here` 落 source 再 `--out` 落 external 且不冲掉模式）。
- **文档**：`docs/QUICKSTART.md` 按三步重写（原文的段落和表格被空行割断了），`queue/README.md` 选项表与按键表、
  `docs/CLI-AND-TUI-USAGE.md` §4.1、`docs/CODE-MAP.md` §11 同步。

## V3.25.6 — 默认目录不可写时不再崩在启动（2026-12-05）

`fbe-queue --mode video --output "D:\Encoded"` 启动即抛未处理异常：

```text
Unhandled exception. System.UnauthorizedAccessException: Access to the path '%LOCALAPPDATA%\FFmpegBatchEncoder\queue' is denied.
   at Fbe.Queue.Core.QueueStore..ctor(String stateDir) … QueueTui.Run … Program.Main
```

控制台把堆栈的续行当成命令继续执行（`Unhandled: 术语 'Unhandled' 不会被识别…`）。根因：默认状态/日志目录只是字符串拼接，
没验证过可写；用户目录对进程只读时（受管沙箱、受限令牌、重定向 profile）在建目录这一步就死，界面根本没起来。

- **默认目录回退**：依次探测 `%LOCALAPPDATA%` → `%APPDATA%` → 用户目录 → `%TEMP%` → **程序目录旁的 `.fbe-queue\`**
  （`queue/.gitignore` 已忽略），用「建目录 + 写探针文件」实际验证，回退时把最终路径打在启动信息里。
- **全都不可写**：退出码 2，列出尝试过的路径和可直接复制的 `--state-dir` / `--log-dir` 示例，不再甩堆栈。
- **入口统一兜底**：`Main` 的命令分发包了 `UnauthorizedAccessException` / `IOException`，只输出一行原因 + 当前两个目录。
- **自检临时目录同样回退**：`fbe-queue selftest` 不再需要先改 `$env:TEMP`（实测默认不可写时退到 `.fbe-queue`，38/38）。
- **TUI 标题带状态目录**：两个 `--state-dir` 不同的实例一眼能区分。

## V3.25.5 — 队列模式预设 + 输出根，快速使用文档（2026-12-05）

修掉「TUI 开箱跑不了一批」：原来只有 `--state-dir / --repo / --log-dir / --chunk-size` 四个选项，
界面没有设置输出目录与 profile 的入口，`EngineRunner` 在 external 模式遇到空 `OutputRoot` 直接抛
`external 输出模式必须先设置输出根目录（OutputRoot）`，唯一能跑的办法是手改 `queue-v1.json`。

- **模式（预设）**：新增 `Fbe.Queue.Core/Modes.cs`，一个名字打包「引擎 + profile + 收益门槛」——
  `video`（live，5%）、`video-movie`（movie）、`video-mmd`（mmd）、`image`（photo + Source）、`audio`（archive，2%）。
  `Apply` 只写自己那类的字段，不碰输出位置；`BatchSettings.Mode` 为空时行为与旧版本一致，旧快照照常加载。
- **按模式筛选**：选了视频模式又拖进图片，图片逐项拒绝（新 `RejectReason.ModeMismatch`，提示切模式），
  不再触发 R3「混合整批打回」——该进队列的视频照进。
- **未设输出根先提示**：`Add` 返回消息里直接说明，不再等到派发时让某个段失败。
- **CLI**：`--mode` / `--output`（`--mode` 校验取值），`add` 通过命名管道把两者交给持有队列的实例写入，
  单写入者约定不变；`status` 打印模式与输出根。
- **TUI**：`F6` 循环模式、`F10` 设置输出根（复用同一输入行，带用途标记）、首次启动直接落到输出根输入行、
  `F5` 在没设输出根时拦下并跳到输入行；状态栏显示模式与输出。字母回退 `m` / `o`。
- **文档**：新增 `docs/QUICKSTART.md`（脚本 / CLI / TUI 五分钟上手）；根 README 文档清单、`queue/README.md`
  选项与按键表、`docs/CODE-MAP.md` §11 同步（含 `Modes.cs` 一行）。
- **自检**：核心 33 → 38、含真实引擎 51 → 56（模式只写自己那类字段、F6 循环与大小写、混合目录按项拒绝、
  未设输出根时入队提示且设好后静默、模式随默认设置重载）。
- **保留策略那条自检改为「删除是否真生效」探测**：在受管沙箱里 `File.Delete` 会返回成功但文件仍在
  （重命名/复制正常），基线代码同样红；现在改为探测不可用时按 `history-pruned` 事件的 `deletedJobFiles` 对账，
  并在详情里标 `删除生效=False`，不假装删掉了。

## V3.25.4 — 预检不再越过已关闭的收益门槛（2026-12-05）

修 `[WARN] 预估压缩收益低于门槛（预计 -36.08% / 门槛 5%）；实际输出仍会经过完整收益校验。` 这条预检的逻辑漏洞。

- **漏洞**：预检拿"预计缩减%"跟 `-MinGainPercent` 比，却没先问门槛开没开。`-MinGainPercent 0` 的语义是"关闭门槛，变大也发布"，但预计 -36% 依然 `< 0`，于是照样告警；再配上 `-SkipIfEstimatedGainBelowThreshold`，就会在预检阶段直接 `SKIPPED_ESTIMATED_LOW_GAIN`——把"变大也发布"变成"变大就跳过"，且 `threshold=0` 的跳过理由自相矛盾。
- **文案**：旧文案在两条分支上都不成立——真要跳过时不会有"完整收益校验"，门槛关闭时真实闸门也从不参与判定。
- **现在**：比较先判 `-MinGainPercent -gt 0`；门槛关闭且预计变大时只发提示事件 `preflight-larger-output-estimate`（"预计输出比源大 N%，仍会编码并按实际结果发布"），不发 `preflight-low-gain-risk`、不跳过。门槛开启时文案分两种：会跳过的说"不产出任何文件"，只提示的说"仍会完整编码，按真实体积再判一次，并注明采样体积误差实测 0.8–1.25 倍"。
- **负值不再冒充缩减**：预检与 `encode-time-estimate` 行都改成"预计增大 N%"而不是"预计缩减 -N%"。
- **测试**：`Test-Video-MinGain.ps1` 20 → 26 项断言，新增"门槛关闭 + 预计变大 → 照常发布、无 `preflight-low-gain-risk`、恰一条 `preflight-larger-output-estimate`"与"门槛开启 + 显式跳过 → `SKIPPED_ESTIMATED_LOW_GAIN` 且零产物"两组。

## V3.25.3 — 一致性契约扩到队列（2026-12-05）

`Test-Docs-Consistency.ps1` 过去只看 PowerShell 那一半：`queue/`（约 2600 行 C# 加自己的 README）怎么漂都不报警，自检项数也只能靠人工核对。这一版把队列纳入契约，代码行为与引擎行为都没改。

- **自检项数的单一事实源**：`SelfTest.cs` 声明 `CoreCheckCount = 33` / `EngineCheckCount = 51`；运行时若实际执行项数与声明不符，直接返回 2 并提示"加断言后同步更新常量、queue/README 与 CODE-MAP 标记"——忘了同步，自检本身就会失败。
- **标记对账**：`queue/README.md` 与 `CODE-MAP` §11 各有一条 `<!-- queue-selftest: core=33 engines=51 -->`，`Test-Docs-Consistency.ps1` 拿它跟上面两个常量、以及正文里的"核心逻辑 N 项 / 共 M 项"逐一对齐；正文写死也照样校验数值。
- **`queue/` 进代码地图**：`CODE-MAP` 新增 §11「队列前端（`queue/`，C#）」——每个源文件一行（职责 + 改动时的连带面）+ 不变量（单写入者、原子快照、批次设置冻结、保留 30 个批次、事件流封顶 8 MiB）。断言会检查 `queue/src` 下每个 `.cs` 都在 `CODE-MAP` 里，新增文件不许脱离地图。
- **根 README 加入口**：文档清单指向 `queue/README.md`（以前只能靠自己摸到 `queue/`）。
- **测试**：`Test-Docs-Consistency.ps1` 22 → **25** 项断言（队列项数一致、源码在地图、README 有入口）；故意把 `queue/README.md` 的标记改成 `core=34` 验证过确实会红。`fbe-queue selftest` 33/33 与 `--engines`（51 项）不变。

## V3.25.2 — 队列保留策略：只留最近 30 个批次（2026-12-05）

补齐 V3.25.0 复核剩下的最后一条 P2-6（jobs / 事件 / 快照没有清理策略）。取舍按用户决定：**保留最近 30 个批次**。

- **历史批次上限 20 → 30，且只在一处定义**：新 `Retention.Trim()` 按 `CreatedUtc` 从新到旧裁到 `Retention.HistoryLimit = 30`，返回被淘汰的批次；原来 `ClearFinished` 与 `ArchiveIfFinishedLocked` 各自硬编码的 `> 20` 循环都删掉。
- **jobs 目录跟着批次一起收**：`Retention.PlanJobFileDeletions()` 删掉"已不被当前批次或任何一个保留批次引用"的 jobs 文件，且**只认队列自己写的四种后缀**（`.inputlist.txt` / `.progress.jsonl` / `.result.json` / `.cancel`）——媒体、sidecar、报告、以及任何未知文件名一律不碰。孤儿文件（崩溃留下的、快照里已无引用）同样回收。
- **什么时候收敛**：`QueueService.ApplyRetentionLocked()` 在启动时跑一次（旧快照首次启动就收敛），以及每次批次归档时再跑；有淘汰或删除时写一条 `history-pruned` 事件（`limit` / `droppedBatches` / `deletedJobFiles`）并保存快照。删除失败（文件被占用）只跳过，下次再试，不影响主流程。
- **事件日志也有界**：`queue-events.jsonl` 超过 8 MiB 就轮转成 `queue-events.1.jsonl`（只保留一份旧档，下次覆盖），不再无限增长。
- **测试**：`fbe-queue selftest` 核心 29 → **33**（新增保留策略 4 项：裁剪保留最新的 30 个且顺序新到旧、删除计划只碰淘汰批次与孤儿的已知后缀、旧快照 32 批次 + 32 个 jobs 文件 + 1 孤儿 + 1 个用户文件启动后收敛、`history-pruned` 事件留痕），`--engines` 47 → **51** 项全绿。
- **未做**：保留数量暂不可配（写死 30），后续要按前端需要再加 `--history N`。

## V3.25.1 — V3.25.0 复核修复：输出布局与分组无关（2026-12-05）

V3.25.0 的四个 P1 都指向同一个根子：**同一个源文件，跟着不同的"同行者"走，会落到不同的产物路径**。本版把这条路钉死，并顺手关掉复核里能直接验证的 P2。

- **P1-1 分块改变输出布局 + 跨分块同名互相占位**：`in\a.mp4` + `in\sub\b.mp4` 同跑落 `out\a.hevc.mp4` + `out\sub\b.hevc.mp4`，单跑 `b.mp4` 却落 `out\b.hevc.mp4`；反过来先落 `out\a.hevc.mp4` 的 `sub\a.mp4` 会让随后单独跑的 `a.mp4` 撞成 `SKIPPED_STALE_EXISTING`（闸门有效，但提示语误导）。修法：三个引擎新增 **`-MirrorRoot`**（只在 `-InputListPath` 下有效，必须是绝对路径且是每个条目的祖先，否则启动即报错并列出前 3 个越界条目），队列在**建批时**把 `BatchSettings.MirrorRoot` 钉成整批的公共父目录，`EngineRunner.BuildArguments` 统一"多文件或 external+有根 → `-InputListPath`"，于是**任何分组下的产物路径都等于单文件模式下的路径**。追加新文件时根**只增不减**地扩展（批次已开始也照样接受，已完成项位置不变、未开始的段跟着新根走），只有跨盘求不出公共根才拒绝（`OutputRootLocked`）。
- **P1-2 图片批整批失败**：队列把整批图片塞进一个 Segment，`-InputPath a\IMG_0001.jpg,b\IMG_0001.jpg` 直接抛"输入根标签重复"、连 result.json 都不写；不同名时又是每图一层目录。修法：图片引擎新增 **`-InputListPath`**（与 `-InputPath` 互斥，列表模式整批一个镜像根、`Label` 留空、按相对根路径落盘），队列按媒体根分组，同名图变成 `out\100\IMG_0001.jpg` / `out\101\IMG_0001.jpg`，与"加一个目录"的布局一致；列表模式跳过 `.optimized.` 产物并补一条 `input-list-entries-skipped` WARN。
- **P1-3 界面冻结**：`ImportService` 原来对每个文件 `Thread.Sleep(2s)` 判断稳定性。改成扫描时记账"最近写入"，整批只 Sleep 一次再复核（`ConsiderFile` 增加 `recent` 参数），并改用急切枚举 `Directory.GetFileSystemEntries`。
- **P1-4 双写快照**：`fbe-queue add` 在管道超时后直接写快照，绕过了单写入者约定。现在先抢实例 Mutex（`Global\`/`Local\` + `PipeNameFor`），2 秒抢不到就报"队列实例正在处理上一个请求"并退出 2；管道 Connect 600→1500ms，`TrySendToRunningInstance` 加 catch-all。
- **P2 收口**：`RecomputeLocked` 让 `Cancelled` 保持粘性（不再被后续 Completed 覆盖）；取消后退避用 `CancellationToken.None`（不再 30 秒空转），`Dispose` 先请求取消再等 worker、未停则不 Dispose CTS/Semaphore；`QueueTui.Refresh` 改从 `SegmentsSnapshot()` 计数，消除与管道线程 `List.Add` 的枚举竞态；`Get-CommonAncestorDir` 修掉"只剩盘符"与 `$keep -eq 0` 两个边界（不再产出 `D:\D:`）；`IsToolOutput` 的 `.partial.` 改为只匹配文件名；列表模式过滤掉落在输出目录里的自身产物；旧快照经 `MigrateMirrorRoot()` 补根。
- **测试**：`fbe-queue selftest` 核心 23 → **29**（新增镜像根 3 项：建批固定根、单文件与合并派发同根、批次开始后追加根外文件时根扩展；图片同名图合成一个 `-InputListPath`；图片镜像根；稳定判定耗时 < 4.5s），`--engines` 41 → **47** 项全绿；`Test-Queue-Machine-Interface.ps1` 33 → **38** 项（新增 Run 10 `-MirrorRoot`：同批含子目录的产物布局、单独跑子目录文件仍落同一相对路径、不给根时退回自动根作对照、根不是祖先/目录模式传根都在启动报错）；`Test-Docs-Consistency.ps1` 22 项全绿（`CODE-MAP` §6 收录 `-MirrorRoot`，图片 `-InputListPath` 并入同一行）。
- **未做**：job/事件/快照的保留清理策略（P2-6）需要产品取舍，留待下一轮。

## V3.25.0 — 队列前端与引擎列表输入（2026-12-05）

给三个引擎配了一个常驻队列前端 `fbe-queue`（.NET 10 + Terminal.Gui 2.6，源码在 `queue/`），并为它补上"一次进程处理多个散落文件"的能力：视频/音频引擎新增 `-InputListPath`，队列按 `ChunkSize` 把连续的 Pending 段合成一次调用。默认 `ChunkSize=1`，即每文件一个进程，V3.24 的行为完全不变。

- **队列前端 MVP**（`queue/`，`fbe-queue.exe`）：把文件/文件夹拖进终端窗口即粘贴路径入队；子命令 `tui`（默认）/ `add` / `status` / `selftest` / `help`，选项 `--state-dir` / `--log-dir` / `--repo` / `--chunk-size`。队列规则：R1 单类型锁、R2 同类型追加为新 Pending 段、R3 混合输入（空队列整次拒绝、有锁只接受同类型）、R4 不移动源文件、R5 单活动批次单 Worker。**按键以功能键为主**（Enter/F2 添加、F5 开始、F7 暂停/继续、F8 取消当前、F9 取消整批、F3 重试、F4 清理、F12 退出）：实测中文输入法会吞掉单字母热键，字母键只在英文输入下可用。
- **引擎 `-InputListPath`（视频/音频）**：与 `-InputPath` 互斥，两者必须且只能给一个（同时给或都不给都在启动即抛错）。列表为 UTF-8 文本、一行一个路径，空行与 `#` 开头行忽略、条目去重，缺失或扩展名不符的条目跳过并记一条 WARN `input-list-entries-skipped`；镜像根取所有条目的公共父目录（`Get-CommonAncestorDir`），跨盘且非 `-OutputMode source` 时抛错。列表模式不扫描目录，所以"输出目录不能位于输入目录之内"的检查在列表模式下跳过。视频侧扩展名集合只定义一次（`$script:VideoExtensions` + `Test-VideoFileName`），`Get-VideoNameInfo` 复用同一份，避免两处漂移。
- **逐文件结果 `files[]`**：队列把多个文件合成一次运行时，批次级 `exitCode`/`status` 只能说明"这一趟跑得怎么样"，每个文件成功/跳过/失败必须单独给，否则前端无法映射回每个 Segment。`Write-QueueResult` 新增 `-Files`（`Get-QueueFileResults`，与 CSV 报表同源，字段 `path/status/output/skipReason/validationLevel`），取消与正常结束两条路径都写。
- **队列按 chunk 分组派发**：`BatchSettings.ChunkSize`（默认 1；>1 时视频/音频把连续 Pending 段合成一次调用，图片忽略）、`Segment.RunGroupId`；`EngineRunner` 新增 `RunGroup` / `EngineFileResult` / `EngineOutcome.Files`，`BuildArguments` 在非图片且输入 >1 时把列表写到队列自己的 `jobs/<jobId>.inputlist.txt`（UTF-8 无 BOM，**不写源目录**）并传 `-InputListPath`；`QueueService` 用 `_runningGroup` 取代 `_runningSegment`，组内共享 jobId 与三个队列文件路径，`ApplyGroupOutcomeLocked` 按 `files[]` 的路径映射回各段（无 `files[]` 且单段时退回旧的批次级判定）。
- **测试**：`fbe-queue selftest` 核心 23 项（新增分块派发 3 项：默认 `ChunkSize=1`、单文件分组仍走 `-InputPath`、多文件分组改用 `-InputListPath` 且列表落在 jobs 目录/无 BOM）、`--engines` 真实引擎端到端 41 项（新增 E7：`ChunkSize=2` 合成一次调用、共享 jobId、逐文件结果映射回各段、两个文件各自产出）；`Test-Queue-Machine-Interface.ps1` 27 → 33 项（新增 Run 8 列表模式 + `files[]`、Run 9 互斥校验）；`Test-Docs-Consistency.ps1` 22 项全绿（`CODE-MAP` §6 已收录 `-InputListPath`）。
- **踩坑**：视频引擎里 `$files = if ($script:ListMode) { @($script:ListFiles) } else { @(Get-VideoFiles … | Sort-Object FullName) }` 会抛 `Argument types do not match`（if 表达式赋值与管道展开的组合），改成显式 `if/else` 两段赋值后通过。

**已知限制**：`ChunkSize` 只对之后新建的批次生效（设置在入队时锁定）；列表模式不做目录扫描，因此 `-Recursive` / `-ExcludeAmbiguousExtensions` 对列表条目无效；WPF 真拖放前端仍是方案阶段，未实现（评估与推荐见仓库外的评审文档）。

## V3.24.0 — 内嵌封面默认开启（2026-12-05）

没装 HEVC 视频扩展的 Windows 上，本工具压出来的 `.hevc.mp4` 在资源管理器里是"空白图标"，和坏文件长得一样：外壳要解一帧才知道画什么，而它解不了 HEVC。V3.24.0 让每条产物自带一张 `attached_pic` 静帧，外壳直接取封面，不解码视频。

- **默认 `-Thumbnail auto`**：优先继承源文件自己的封面（PNG 也会被规范成 mjpeg；超长边才重编），源里没有或读不出来就回退到 10% 处取帧。`frame` 强制取帧，`source` 只继承（源没封面就不出封面，不报错），`none` 不加封面流、输出流集合与 V3.23 相同（未做跨版本字节比对）。长边 640（竖屏落在高度上，不拉横），JPEG q=4，目标 60 KB、硬上限 512 KB；超目标先降 q（+3、+6），第三档再把长边缩到 75%，每一档都要真解码通过才采用；失败只记 WARN 并按无封面发布，不让一张图拖垮一条本来能成功的编码。
- **参数作用域是硬要求，不是风格**：封面是第二条视频流，主视频的 `-vf`/`-c:v`/`-pix_fmt`/`profile`/`tag`/颜色/帧率全部限域到 `:v:0`，封面 `-map` 排在音频/字幕之后、`-c:v:1 copy -disposition:v:1 attached_pic`。实测两个只读参数看不出来的坑：封面 `-i` 排在主视频 `-map` 之后会被解析成该 `-map` 的选项（`Error parsing options`）；AMF 分支漏了不限流的 `-c:v` 会把封面重编成 hevc，mp4 直接拒绝（`Could not find tag for codec hevc`），而端到端一直在悄悄回退 x265。
- **升级不重压**：清单加 8 个可选字段（`thumbnailMode/Source/Status`、`Width/Height/Bytes`、`thumbnailParamHash`、`outputVideoStreamCount`），`kitVersion` 保持 3.8；封面参数只进独立的 `thumbnailParamHash`，绝不进 `encoderParamHash`。旧清单缺封面字段时照常复用，逐文件只记 INFO `output-without-thumbnail`、批次末尾汇总一条 WARN `thumbnail-missing-summary`（避免升级首跑刷屏）；只改封面参数只记 `thumbnail-params-changed`（remux 补写留 V3.24.1）；上次失败不自动重试。`auto` 失败时 `thumbnailMode` 仍写 `auto` + `thumbnailStatus=failed`，否则下次分不清"本来就要 none"。
- **报表**：CSV 末尾追加 `ThumbnailMode/ThumbnailSource/ThumbnailBytes`（既有列序不动），summary 加 `thumbnailCreated/Reused/Failed` 与 `thumbnailMissing`，控制台 `file-success` 行尾带 `| 封面=640x360/38KB`，队列 progress/result 带可选 `thumbnail` 对象。
- **回填脚本按事务重做** `Add-VideoThumbnail.ps1`：临时文件带本次运行唯一后缀；取引擎同款 `Global\FFmpegBatch_<sha256(产物)>` 互斥（拿不到判 `SKIPPED_LOCKED`）；不再静默删旧备份（旧固定名 `.thumb.tmp.bak` 只改名让位）；`published` 紧跟 `File.Replace`；时间戳、可选全解码、清单写回全部成功后才删备份；清单失败/发布后异常会把备份换回原处（换不回来才记 `FAILED_AFTER_PUBLISH` 并保留备份）；清单补齐 `thumbnailMode/Source/Status`、`thumbnailParamHash`、`outputVideoStreamCount`。`-MaxWidth` 更名 `-MaxEdge`（保留别名），与引擎的长边语义一致。
- **测试**：`Test-Thumbnail.ps1` 53 项（新增真跑引擎的双流端到端：恰 2 条视频流、封面 mjpeg+attached_pic、`none` 回到单流；偏大封面 60~512 KB 端到端、超 512 KB 直通图回退重编）；`Test-Manifest-Migration` 覆盖"旧清单无封面字段仍复用"与"封面指纹变化不重压"；`Test-Resume-Fingerprint` 覆盖 `none→auto` 不重压；`Test-Media-Contract` 第 14 节锁"不限流的视频选项为 0"。
- **复核修复（同日 code review）**：
  - P1：`-Thumbnail source` 遇到 60~512 KB 的源封面会在 `$oversize.source` 上抛 `Exception setting "source"`，整条文件判 `FAILED`、0 产物（`Test-ThumbnailImage` 的成功对象没有 `source` 属性，StrictMode 下赋值即炸）。改为独立变量 `$oversizeSource`/`$acceptedSource`，并补 114 KB 源封面端到端用例。
  - P2：`Export-SourceCover` 只看长边/旋转/SAR 就直通，超 512 KB 的 JPEG 三档都复制同一张、稳定无封面；现在复制后超硬上限即删除并改走重编。`-Thumbnail source` 源封面读不出时不再重复导出三档（`break`）。回填脚本在 `NO_SIDECAR`/`SIDECAR_SIZE_MISMATCH` 时明说下一批会判 `SKIPPED_UNTRACKED_EXISTING`/`SKIPPED_INVALID_EXISTING` 拒收。
  - 超时收敛：封面在编码前、挂起/验证看门狗之外，原来单步沿用 `-ProbeTimeoutSeconds`（120 秒），三档叠加后源封面读不出或封面解码校验被卡住会给单文件加约 6 分钟。现在封面单步 10 秒、整个三档阶段 20 秒预算，超时按 `thumbnail-failed`（原因 `THUMBNAIL_TIMEOUT`）降级为无封面；`Test-Stall-Watchdog` 394 s→24 s、`Test-Verify-Timeout` 408 s→37 s。
  - 文档：测试计数（Thumbnail 53 / Manifest-Migration 28 / Resume-Fingerprint 16 / Media-Contract 57 / Queue 27）、示例路径去本机真实目录、封面体积实测 11~43 KB、5.1 只跑过 `-WhatIf` 的表述、`FingerprintMode` CSV 列序、`thumbnailMissing` 与 `thumbnail-missing-summary` 入表。

**已知限制**：封面参数变化不会补写已有产物（V3.24.1 的 remux 路径，当前用 `-Overwrite` 或回填脚本）；资源管理器有缩略图缓存，验收时改名或清 `thumbcache` 再看；封面是画面内容，敏感素材用 `-Thumbnail none` 或 `-ThumbnailPercent` 换位置。

## V3.23.2 — 上传体积压缩脚本与指南（2026-12-05）

需求不是"归档"也不是"给 ASR 用"：某个上传口只收 ≤250 MB 的文件，而手机录音是 320 kbps 立体声，一条 6.7 小时的会议录音就 920 MB。`Compress-Audio.ps1` 明确拒绝有损→有损，ASR 侧的 16k 归一化只管时长不管体积，所以单开一个引擎而不是加预设。

- **新脚本 `Compress-AudioForUpload.ps1`**：给 `-MaxSizeMB`，用**解码时长**反推码率（`kbps = 可用字节 × 8 ÷ 解码时长 ÷ 1000`），夹进 `[-MinBitrateKbps 32, -BitrateKbps 64]` 并对齐 MP3 合法档；体积允许时不为了凑上限而降码率，压到下限仍塞不下才按时间等分切 `<base>.upload<码率>k.pNN.mp3`。源已达标判 `SKIPPED_WITHIN_LIMIT`；产物目录自动排除在扫描外，重跑幂等；每片全解码校验时长，partial 原子发布；CSV 报表落 `_logs`。`#Requires -Version 5.1`，5.1 与 7 均实跑通过（5.1 没有 `ProcessStartInfo.ArgumentList`，命令行自行拼引用）。
- **改动理由（两处踩坑）**：① 容器时长不可信——`ffprobe` 对 CBR MP3 是按码率估时长，录音里中插的 ID3 标签块被算成音频，实测 `工作会议纪要140.mp3` 报 03:43:46 而实际解码 13404 s，虚高 21.9 s；拿它反推码率会白压一档，拿它校验会把正常产物判成"丢了 22 秒"，所以源与产物都走 `ffmpeg -f null -` 取最后一个 `time=` 只比解码时长。② `-segment_time` 取整方向会决定片数——muxer 在 `pts ≥ k×片长` 处下刀，`片数×片长` 略小于时长时末尾会多出只有一帧的尾片（90.024 s 切两片：45.01 出三片、45.02 才是两片），因此片长向上取整并强制 `片数×片长 > 时长`。
- **新文档 `Upload-Size-Guide.md`**：与 `Compress-Audio.ps1`、`录音转纪要/01_归一化.ps1` 的分工表、码率反推公式与 32k/64k 对应的时长分水岭（250 MB ≈ 17.4 h / 8.7 h）、为什么必须用解码时长、参数与状态表、排查表、已知限制（MP3 档位粒度、多音轨只取第一条、切片帧边界误差、`-WhatIf` 也全解码、不做去噪）。
- **实测**：三条真实录音 320k 立体声 → 64k 单声道 24 kHz，920.25/614.85/512.16 MB → 184.05/122.97/102.27 MB（合计 2047.26 → 409.29 MB，-80.0%），源与产物的解码时长逐条差 0.00/-0.05/0.00 秒，编码约 250~300x 实时。对同目录 25 个文件跑 `-WhatIf`：10 个超限需处理、15 个本来就在限内，全部单文件 64k，无一需要切片。
- **新测试 `Test-Upload-Fit.ps1`**（31 项）：17 项纯函数断言走 AST 抽取（码率档位与脚本声明一致、反推码率落在合法档、切片片数与片长、`-SplitMode never`、退化输入），14 项端到端（合成 90 s 320k 样片、未超限与 `-WhatIf` 均零产物、切片每片不超上限且时长累加≈90 s、重跑 `SKIPPED_EXISTS`、默认落 `<输入根>\压缩`、产物目录不进候选、CSV 列齐全）。
- **不变**：`Compress-Video.ps1`、`Compress-Image.ps1`、`Compress-Audio.ps1` 均未改动，视频/图片/音频三个引擎的参数、状态枚举、清单结构全部不变。

## V3.23.1 — 已有产物补写封面（2026-12-05）

HEVC 产物在没装 HEVC 解码扩展的 Windows 上没有缩略图（外壳要解一帧，`IShellItemImageFactory` 直接返回 `0x8004B200`）。本版只交付**存量回填工具**，编码期写封面（`-Thumbnail`）留给 V3.24.0，完整方案见 `docs/V3.24.0-THUMBNAIL-COVER-PLAN.md`。

- **新脚本 `Add-VideoThumbnail.ps1`**：`-c copy` 重封装现有 MP4，追加一条 mjpeg `attached_pic` 流（默认 640 宽、总时长 10% 处取帧、q=4，约 35~45 KB）。不解码视频、不重压，单文件 0.5~1.5 s；HDR 源走 zscale+tonemap。同一目录内原子替换并恢复原创建/修改时间。参数：`-WhatIf` / `-Overwrite` / `-DecodeVerify` / `-Recurse` / `-Include` / `-Percent` / `-MaxWidth` / `-Quality` / `-SidecarDirectory` / `-ReportPath` / `-KeepTemp` / `-TimeoutSeconds`。
- **清单一致性**：`Test-ExistingOutput` 把 `outputBytes` 当复用键，回填后产物大 30~50 KB，清单不改下次续跑就判 stale 重压。脚本在替换成功后把 `outputBytes` 与 `thumbnailBackfilledUtc/thumbnailWidth/thumbnailHeight/thumbnailBytes` 写回 sidecar（改写前留 `<清单>.bak-<时间戳>`，其余字段原样保留）；清单记录的字节数与回填前产物本就不符时不改，只报 `SIDECAR_SIZE_MISMATCH`。产物与清单分居两地时用 `-SidecarDirectory`。
- **实测**（i5-13400F + RX 6650 XT，FFmpeg 2026-11-11）：真实 V3.23.0 产物 20 s 切片 0.65 s 出封面；同一文件外壳从 `0x8004B200` 变为 `THUMB 640x360`，缩略图内容即封面（片头字卡）；竖屏源得 360x640；10bit 源正常；已有封面默认跳过，`-Overwrite` 后 `covr` 仍只有 1 份；清单回写后 `outputBytes` 与实际一致、其他字段保留。
- **兼容**：脚本 `#Requires -Version 5.1`，PowerShell 5.1 与 7 均实跑通过；CSV 输出 UTF-8 带 BOM。
- **不变**：`Compress-Video.ps1` 一行业务代码未改，视频编码参数、`encoderParamHash`、清单 `kitVersion`（3.8）、状态枚举全部不变。

## V3.23.0 — 图片源目录输出、独立音频引擎、队列机器接口（2026-12-05）

V3.23.0 媒体队列计划的第一阶段：只做引擎层，CLI 立即可用；Queue.Core / WPF 桌面队列 / 复盘系统留到第二阶段。三件事：

- **图片 `-OutputMode source`**：`Compress-Image.ps1` 新增 `-OutputMode external|source`，默认 `external` 与 V3.22.1 完全一致。`source` 把 `<base>.optimized.<ext>` 写到源文件旁，沿用视频引擎的裁定——没有集中输出根，所以跳过输出根位置检查与根级互斥量，碰撞预检与 partial 原子发布照旧兜底；目录扫描排除 `*.optimized.*` 保证重跑幂等；显式传入 `.optimized.` 文件直接拒绝；manifest 与 worker 作业文件都记 `outputMode`；source 模式不给 worker 传 `-OutputPath`。
- **独立音频引擎 `Compress-Audio.ps1`**：`ffprobe` 先探测再路由，`-Preset archive|preserve|portable-aac|compact-opus`。**绝不做有损→有损**（`SKIPPED_ALREADY_LOSSY`），裸 FLAC 判 `SKIPPED_ALREADY_OPTIMAL`，DSD 与解不开的文件判 `SKIPPED_UNSUPPORTED`，MKA/WAV 容器里的 FLAC/PCM 轨照样归档。无损产物按流做 framemd5 比对后才发布；`-AudioMinGainPercent`（默认 2）不够省的判 `SKIPPED_LOW_GAIN`；比源大的产物绝不发布；不加 `-Overwrite` 时不覆盖没有 sidecar 的裸产物。
- **队列机器接口**：三个引擎都接受 `-QueueJobId` / `-QueueProgressPath` / `-QueueResultPath` / `-CancelFilePath`；`QueueJobId` 为空时行为与 V3.22.1 完全一致。进度按阶段写 JSONL（`probe`→`encode`→`verify`→`publish`，收尾 `completed`/`cancelled`），`percent` 单调不减；结果原子写；取消删 `.partial` 并以 90 退出（即使没传 `-ExitWithCode`）；进度/结果写失败只记 `queue-progress-write-failed` / `queue-result-write-failed` WARN，绝不中断编码。
- **测试**：新增 `Test-Image-Source-Output.ps1`（18 项）、`Test-Audio-Routing.ps1`（15 项）、`Test-Audio-Encode.ps1`（17 项）、`Test-Queue-Machine-Interface.ps1`（26 项）；既有套件全部保持全绿。
- **不变**：视频编码参数、`encoderParamHash` 输入、视频 manifest `schemaVersion`、`kitVersion`、视频状态枚举均未改动。
## V3.22.1 — HWiNFO 适配按真机布局修正（2026-12-04）

V3.22.0 的读取器是按公开文档里的教科书布局写的，真机一接就露馅：HWiNFO 8 的共享内存既不是 264/316/320，头部第 24/36 个字段也不是"整段长度"。三处硬修：

- **头部含义**：本机实测 20/24/28 = 传感器段偏移 48、传感器元素长度 392、传感器数 18；32/36/40 = 读数段偏移 7104、读数元素长度 460、读数数 389。元素是 `8 + 3×128` 与 `12 + 3×128 + 16 + 32`（比教材多一个 128 字节名称段），长度和条数都从头部取；只有"字段值恰好等于 条数 × 经典元素长度"时才按整段长度回退，兼容旧实现。
- **只读打开**：这块内存只授读权限，`OpenExisting` 默认按读写打开，真机上直接 `Access to the path is denied`。改成 `MemoryMappedFileRights.Read`。
- **温度单位与标签**：中文系统写的是 `℃`（U+2103），既不是 `°C` 也不是 `C`，原来的单位过滤把全部温度读数挡在门外（功耗却正常，所以更容易误判成"标签没匹配上"）。另外 AMD 的 HWiNFO 没有 "edge" 字样，边沿温度就叫 `GPU Temperature`，`edge_c` 增加该精确匹配。
- **值区偏移不写死**：packed 布局从 +284 起、aligned 布局要补到 +288，改成用"Min ≤ Value ≤ Max 自洽"给两个候选打分，取命中多的那个，选错会整片失配。
- **真机验证**：12 秒采样 4 个样本，`ThermalSource` 均为 `hwinfo:hotspot_c`，Hot Spot 35–37℃、Edge 35–36℃、CPU 封装功耗 44–65 W、GPU ASIC 功耗 4–19 W；`hwInfo` 段记录 `elementSize=460`、18 个传感器、389 条读数。
- **测试**：`Test-Gpu-Counters.ps1` 92 → 111 项，合成镜像覆盖 392/460（真机形状）、316 packed、320 aligned 三种布局与"头部给整段长度"的旧口径，逐布局断言值区偏移、`℃` 解码、`GPU Fan` 的 RPM 不得冒充温度。
## V3.22.0 — GPU 采样器直接读 HWiNFO 共享内存（温度/功耗，2026-12-04）

- **新增温度源：HWiNFO 共享内存**。`-ThermalSource auto|hwinfo|probe|lhm|off`，默认 `auto` = HWiNFO → 探针 → LHM。开一次映射（`\Global\HWiNFO_SENS_SM2`）保留整个采样期，每轮重读内容，不拉子进程，也不占用编码线程。
- **读数元素长度自动推导**。HWiNFO 的元素布局有 316（packed）与 320（aligned）两种历史版本，头部只给段字节数；脚本按整除关系推导元素长度，再由 `元素长度 - 32` 得值偏移。写死一种时值会整体偏 4 字节，读出来是"像温度但不是温度"的数。
- **字段映射带单位与量程校验**：标签认 Hot Spot / Edge / GPU / CPU Package / CPU Package Power / GPU Power，温度必须单位含 `°C`、功耗必须 `W`，再做量程过滤，所以 `GPU Fan`（RPM）不会被当成 GPU 温度。标签按系统 ANSI 代码页解码，中文标签不会变乱码。
- **CSV 追加四列**：`ThermalHotspotC`、`ThermalEdgeC`、`CpuPowerW`、`GpuPowerW` 追加在 `SampleSeconds` 之后（按列名读的老脚本不受影响）；读不到的字段留空而不是 0。汇总 JSON 增 `thermal`（四字段各自的均值/P95/峰值）与 `hwInfo`（共享内存名、是否可用、元素长度、传感器/读数条数、错误原因）。
- **失败要能看到原因**：HWiNFO 没跑、没开共享内存支持、或免费版启动满 12 小时自动关闭时，`thermalNote` 与 `hwInfo.error` 写明是哪一种，采样继续、不中断、不伪造读数；也可以退回 `-ThermalProbeCommand` 或 LHM。
- **测试**：`Test-Gpu-Counters.ps1` 从 48 项增到 92 项——合成缓冲区解析（316/320 两种元素长度、ANSI 单位、签名校验、截断与空缓冲）、字段映射（GPU Fan 的 RPM 不能冒充 GPU 温度）、以及"自己发布一块 `Local\` 同名共享内存让采样器真跑一遍"的端到端用例（不需要装 HWiNFO）。
- **未改变**：编码参数、`encoderParamHash`、清单 schema、`kitVersion`、状态枚举；采样器依旧不参与编码。
## V3.21.1 — 修复批次净值在省下超过 2 GiB 时崩溃（2026-12-04）

- **现象**：单文件批次 `3,399.57 MB → 606.30 MB`（省下 `2,928,952,063` 字节），编码、完整解码校验、发布全部成功之后，打印"本批净值"那一行抛 `Cannot convert argument "val2", with value: "2928952063", for "Max" to type "System.Int32"`。日志停在"文件处理完成"，终端看起来像整批失败，实际上产物已经落盘。
- **根因**：`[math]::Max(0, <double>)` 在 PowerShell 里会被绑到 **Int32 重载**——只要第二个参数是 `[double]` 且超过 2^31 就溢出；把字面量写成 `0.0` 或先转 `[double]` 就走 double 重载。这与数据类型无关，只与重载解析有关，所以小批次永远测不出来。
- **修复**：新增纯函数 `Get-VerifiedSavings([double]$SourceBytes, [double]$OutputBytes)`，两侧都是 double 字面量，输出比源大时照样钳到 0；"本批净值"行与 `batch-net` 事件复用同一个 `$verifiedSavingsBytes`，不再各算一次减法。
- **同类加固**：进度行的剩余秒数、`Get-EstimateSampleOffsets` 的 `Floor` 点数上限、Benchmark 的百分比与 ETA、图片侧核心数比例，四处都是"int 字面量 + double 值"，一并改成 double 字面量；纯 int 的调用点（文件计数、QP、温度）不动。
- **回归**：`Test-Media-Contract.ps1` 从 51 项增到 54 项——`2,928,952,063` 字节必须不抛异常、输出变大必须钳到 0、`Compress-Video.ps1` 不得退回 `[math]::Max(0,$verified…`。修完后重跑同一批次：退出码 0，`本批净值：源 3.32 GB → 606.30 MB，减少 2.73 GB（82.17%）`。
- **未改变**：编码参数、`encoderParamHash`、清单 schema、`kitVersion`、状态枚举。

## V3.21.0 — GPU 引擎/显存/温度旁路采样与 libvips 入 PATH（2026-12-04）

- **新脚本 `Measure-Gpu-Counters.ps1`**：独立进程按间隔读 `\GPU Engine(*)\Utilization Percentage` 与 `\GPU Adapter Memory(*)\Dedicated Usage`，写逐行 CSV + 汇总 JSON（均值/P95/峰值/有效样本数），默认 30 秒、间隔 3 秒。不参与编码，不改任何编码参数。
- **引擎聚合改为动态表**：原设计写死 `3d / videodecode / videoencode / copy` 四类，实测发现 **AMD RX 6650 XT 只报 `engtype_video`（编解码合并）+ `engtype_3d`**，主信号会被折进 `EngineOther`。现在任何 `engtype_*` 都按原名保留，CSV 增列 `EngineVideo`，未知引擎仍进 `EngineOther` 并保留在 JSON 里。
- **新增 `-ProcessName` 与 `ProcessMatched` 列**：不带过滤读到的是全卡占用，桌面合成本身就有 5–10% 3D。带过滤时进程不存在的那几次采样记为 `ProcessMatched=0`、不计入统计；统计只覆盖 `EngineTotal>0` 的有效行，避免启动/收尾的空样本把均值拉成 0。汇总里给出 `matchedSampleCount`/`activeSampleCount`/`statisticsOverRows`。
- **`Get-Counter` 失败重试一次**：编码进程退出瞬间，PDH 会抛 "the data in one of the performance counter samples is not valid"；一次重试后仍失败就记空样本继续，不中断采样。
- **温度走外部探针**：`-ThermalProbeCommand`/`-ThermalProbeArguments`/`-ThermalJsonField`（默认 `hotspot_c,edge_c,gpu_c,cpu_c`）读任何输出 JSON 的命令，回退 LibreHardwareMonitor `127.0.0.1:8085`；都没有时列留空并在控制台说明，不打印 0 ℃。
- **真机三路对照（120 s 1080p24 番剧，AMF QP24/26，PID 过滤）**：软解 383.87 FPS / 16.02x，视频引擎峰值 98.31%、3D 12.74%、显存 2952 MB；`-HardwareDecode d3d11va` 286.47 FPS / 11.96x，视频引擎均值 97.98% / 峰值 100.18%、3D 归零、显存 3143 MB；`d3d11va` + `-HardwareScale` 720p 419.07 FPS / 17.49x，视频引擎 99.74%、3D 8.18%、显存 3140 MB、输出 14.89 MB（−50.07%）。**三条路径视频引擎都接近 100%，720p 赢在少编一半像素；软解多出的 12.7% 3D 是 CPU→GPU 上传，硬解零拷贝后消失。**采样器自身开销 <2%（383.87 vs 390.11 FPS 基线）。
- **新测试 `Test-Gpu-Counters.ps1`**：48 项断言——实例名解析（含 `engtype_video_decode` 下划线写法）、跨实例求和、未知引擎与通用 `video` 引擎都保留、`-ProcessIds` 过滤、给定 PID 无实例判不可用、均值/P95/峰值、温度字段回退，另跑一次 6 秒真实采样校验 CSV 表头、`ProcessMatched`、summary 计数与显存段（无计数器或 `-SkipLive` 时跳过后半段）。
- **libvips 进用户 PATH**：已把 libvips 的 `bin` 目录追加到用户 PATH（原 PATH 已备份），图片脚本不再必须传 `-VipsPath`；新开进程可直接解析 `vips.exe`/`vipsheader.exe`（8.18.8）。
- **文档**：README 新增"旁路 GPU 采样"小节与两条已知限制（驱动只报合并 video 引擎、温度必须自带探针）；CODE-MAP §1/§7 收录新脚本与新测试；`Performance-Estimates.md` 新增第 16 节；PROJECT-PLAN §6/§7 与 `V3.17-OPTIMIZATION-PLAN` §4.3 第 5 条、REVIEW-HISTORY §2 把该项从"未做"改为已交付。
- **未改变**：任何编码参数与默认值、`encoderParamHash` 输入、清单 `schemaVersion`（3.8）、`kitVersion`（3.8）、状态枚举。新脚本不进主管线，`auto` 路由保持不变。

## V3.20.1 — 代码/文档一致性与方案文档复核（2026-12-04，仅文档）

- **README 首段 HDR 口径修正**：V3.19.0 起 HDR10 是直通，首段却还写着"HDR/Dolby Vision 仍保护性跳过"。改为"HDR10 走 x265 Main10 直通并重写 mastering/CLL SEI，HLG/DV 与未确认色彩路径仍跳过"，与输入格式表、`SKIPPED_HDR` 的 SkipReason 对齐。
- **README 已知限制两条过期结论**：①"AMF 编码不等于全程 GPU"原文说 D3D11VA 硬解与 `vpp_amf`"仍需后续开发"，实际 V3.19.0 已实现为 `-HardwareDecode`/`-HardwareScale`，只是实测更慢而默认关闭；②"视频速度区间仍是 V3.8 数据"已过期，第 3/4 节在 V3.19.0 用 2026-12-04 实测重写过。
- **CODE-MAP §5 结尾的"V3.17.0 限制"改写为 V3.20.0 现状**：硬解/GPU 缩放已并入主管线但默认关、逐文件退回软解的条件、HDR10 直通与 HLG/DV 跳过、ETA 开销已扣除与 x265 的 35% 余量。
- **`docs/PROJECT-PLAN.md` 补齐里程碑**：§6 补 V3.16.0–V3.20.0 十行（线程与温控、最小收益门槛、补丁复核、GPU 优先与 ETA、日志与回退分类、多点采样与 AMF 画质审计、一致性修订、一致性固化为测试、隔行/HDR/可选硬解、预估口径与内容类型 VMAF）；§7 路线图三条按实际状态改写（VMAF 旁路"部分覆盖"、HDR 标注"已被直通超越"、AMF 质量对齐"基本完成"）。
- **`docs/V3.17-OPTIMIZATION-PLAN.md` 加落地追记**：文首写明哪些"后续路线"已交付且都不改默认行为；§4.3 全 GPU 管线逐条对照（1–4 已实现为显式开关、实测更慢、`scale_d3d11` 不通、第 5 条未做）；§5.3 记录多位置采样与启动开销扣除已落地，本地基准表未做。
- **`docs/REVIEW-HISTORY.md` §2 从"截至 V3.10.1"更新到"截至 V3.20.0"**：新列 14 项仍开放问题（含 HDR 只放行一种形态、硬解默认关、短片体积预估偏差、x265 ETA 余量、libvips 未进 PATH）；"已关闭"补四条（隔行只按 field_order、源指纹非内容哈希、图片侧只到 Phase 1 等）。
- **`docs/IMAGE-COMPRESSION-PROJECT-PLAN.md` 基线注记**：区分"定稿时基线 V3.10.1"与"复核基准 V3.20.0"，并注明图片侧代码与 `schemaVersion=1` 未变、13 个图片/混合套件在 V3.20.0 复跑全绿。
- **复核结论**：`Test-Docs-Consistency.ps1` 17 项仍全绿；参数默认值与文档逐项比对一致（采样 8 秒/3 点、idet 2 秒、硬解 off、收益门槛 5、AMF 24/26 balanced、看门狗 600、探测 120、CRF 0、preset slow、`-InterlacePolicy auto`），17 个状态枚举与 `SKIPPED_AMBIGUOUS_BT2020` 等分支均在代码中存在。
- **未改变**：任何代码行为、编码参数、清单 schema、`kitVersion`。


## V3.20.0 — 预估路径量化、短片多点采样与内容类型 VMAF（2026-12-04）

- **采样启动开销先量后扣**：每个预估窗口是一次独立 ffmpeg，进程启动、解复用探测、编码器初始化这些固定成本此前全算进几秒的窗口里，导致表观速度偏低、ETA 只能当上限。新增 `Measure-EstimateStartupOverhead`：用 0.2 s 与 0.4 s 两次极短探针解直线（截距=开销、斜率=媒体速率），按编码器缓存，整批只量一次；每点速度改为 `窗口/(实耗-开销)`。默认 AMF 路径实测偏差从 V3.18 的 −31%～−44%（估得比实际慢）收敛到 +11%～+12%；x265 slow 因短窗口线程池表现更好、且未必含最难场景，仍偏乐观约 35%，文档按 ±40% 标注。
- **采样点数不再按片长掐死**：旧规则"采样总时长 ≤ 片长 5%"会把 8 分钟以下一律压成单点。媒体预算放宽到 15%，真正的闸门换成纯函数 `Test-EstimateSampleCostBudget`——再采一点会不会让采样成本超过本片预计编码耗时的一半（用已测速度 + 启动开销算）。5 分钟片从 1 点变 3 点，30 秒片在极快编码器上仍只 1–2 点并在 `Reason` 里写 `stopped-early-by-cost-guard`；`encode-time-estimate` 事件新增 `sampleOverheadSeconds` / `sampleStoppedEarly`，日志打印实测开销。
- **体积预估的方差如实写出来**：同一段番剧的 6 秒窗口差异达 5 倍（最静 0.23 MB、最动 1.16 MB），三点中位数把 120 秒素材的误差收在 −19%～−29%，但**没有**进入 ±25%；短片仍按 0.5–1.5 倍看，最终由实际收益门槛兜底。README 与 `Performance-Estimates.md` 第 15 节都改成这个口径，不再宣称三点必进 ±11%。
- **内容类型 VMAF 复核**（`Performance-Estimates.md` 第 14 节，25 秒样段、默认 AMF 档、`libvmaf vmaf_v0.6.1`）：课程录屏 3.15 MB → 0.82 MB（−74%）VMAF 96.66，QP 28/30 仍有 95.39，1:1 裁切代码区两档都可读；高动态 1080p50 短视频 22.1 MB → 25.55 MB（**+15.6%**）只有 VMAF 91.16，压到 28/30 才省 38% 但掉到 85.61。结论：录屏/文字类是默认档的最佳场景，已压狠的高动态短视频应显式 `-Encoder x265` 或干脆不压。
- **`Test-Estimate-Sampling.ps1` 从 31 项扩到 42 项**：新增 15% 媒体预算与可调收紧、以及成本闸门的四类场景（快编码器短片收手、长片继续、慢编码器采满、速度未知不阻塞）；仍是纯函数、不调 FFmpeg。
- **图片侧复验**：libvips 8.18.8 补进 PATH 后 13 个图片/混合套件全部通过（回归 36、格式安全 16、文件名 10、元数据 11、超时 8、TIFF 21、BMP 17、HEIF/AVIF 16、基准 14、稳定性边界 12、清单补写、续跑指纹；环境检查一条需人工确认的 WARN）。
- **未改变**：编码参数、`encoderParamHash` 输入、清单 schema（3.8）、`kitVersion`、状态枚举。


## V3.19.0 — 未声明场序的 idet 探测、HDR10 直通、可选硬解路径与实测重写（2026-12-04）

- **`unknown` 场序不再靠猜**（新参数 `-InterlaceProbeSeconds`，默认 2、0=关闭）：`field_order` 缺失或为 `unknown` 时，用 `idet` 在 10%/50%/90% 三处各取一窗统计重复场，隔行帧占比 ≥0.2 才判隔行，并按 TFF/BFF 比例定 `tt`/`bb`/`tb` 后交给 bwdif；判为逐行或探测失败仍按逐行处理。窗口总帧 <20 记"证据不足"。关键行 `interlace-probe-interlaced` / `-progressive` / `-failed`，事件 `interlace-deinterlace-enabled` 增加 `detectedBy`。
- **HDR10 直通**：PQ + BT.2020 + 10-bit 4:2:0 从"保护性跳过"改为 x265 Main10 直通——VUI 保持 `bt2020/smpte2084/bt2020nc`，并用源 SEI 重写 `master-display` 与 `max-cll`（同开 `hdr10=1:repeat-headers=1`）。Dolby Vision（需 RPU 直通）与 HLG（未实测）继续跳过，`SKIPPED_HDR` 的 `SkipReason` 现在带具体原因（`DOLBY_VISION_RPU_PASSTHROUGH_UNSUPPORTED` / `HLG_PASSTHROUGH_NOT_ENABLED` / `HDR10_NOT_10BIT_420_OR_NOT_BT2020` / `HDR_SIDE_DATA_WITHOUT_PQ_TRANSFER`）。实测：输出帧的 mastering 坐标与最大亮度逐值还原（`G(13250,34500)…L(10000000,50)`），MaxCLL/MaxFALL 为 `1000/400`。
- **`-HardwareDecode d3d11va` / `-HardwareScale`（默认关闭）**：新增 D3D11VA 解码与 GPU 缩放路径。AMF 走 `-hwaccel_output_format d3d11` 零拷贝（`-pix_fmt d3d11`），缩放改用 `vpp_amf`；x265 只加 `-hwaccel`（帧自动下载，仍用 CPU 缩放）。带 bwdif 的文件、白名单外编码（h264/hevc/av1/vp9 之外）按文件退回软解并记 `hardware-decode-fallback`。**默认关闭的理由是实测**：本机 1080p H.264 硬解 9.6x vs 软解 13.3x，4K HEVC 10-bit 7.3x vs 9.9x，`vpp_amf` 12.6x vs CPU Lanczos 18.4x；只有 x265 把 CPU 吃满时打平。
- **`Performance-Estimates.md` 重写第 3、4 节**：删掉 V3.8 的 x265 规划区间，换成 2026-12-04 / V3.19.0 的真实实测（AMF 默认 + x265 对照）：番剧 1080p24 389 FPS / 16.2x / 1.48 Mbps（−22.3%），720p 限高 609 FPS / 25.4x（−48.4%），同段 x265 slow CRF22 只有 20 FPS / 0.83x，网课录屏 339 FPS / 13.5x（−68.7%），实拍 1080p50 405 FPS / 8.1x（−12.2%），4K 10-bit 落回 x265 后 1.7 FPS。新增第 13 节记录硬解/GPU 缩放的三组对照。
- **新增 `Test-Hdr-And-Hardware.ps1`（31 项断言）**：`ConvertTo-X265DisplayCoordinate` 的分数换算（色度 1/50000、亮度 1/10000、坏输入返回 `$null`）、`Get-HdrSideDataSummary` 的拼装与字段缺失、`New-FfmpegArgs` 的 `-hwaccel` 位置/`-pix_fmt d3d11`/`vpp_amf` 无 `-pix_fmt`，以及真实 x265 样片端到端验证 SEI 保真。
- **新增 `Test-Interlace-Detection.ps1`（24 项断言）**：阈值边界（19% 逐行 / 21% 隔行）、场序推断、三点取样不越界、短片与退化输入，外加合成隔行/逐行样片跑真实 `idet` 验证计数可解析。
- **已知取舍**：`idet` 的 `Multi frame detection` 在一次运行里可能打印多条（seek 会重建滤镜图，第一条常为全 0），解析取"帧数最多"的那条；`testsrc2` 的成片色条会被 idet 误判为 TFF，测试改用 `gradients` 作逐行对照。
## V3.18.2 — 文档一致性固化成测试、忽略规则补全（2026-12-04）

- **新增 `Test-Docs-Consistency.ps1`（17 项断言）**：把上一轮靠人眼做的一致性审计变成静态契约——41 个 `.ps1` 是否都带 UTF-8 BOM；`Compress-Video.ps1` 的每个参数是否都进了 `CODE-MAP` §6 参数表，且表里没有幽灵参数；状态枚举与 §5 状态表双向对齐；每个 `Test-*.ps1` 是否都出现在 README 与 `CODE-MAP`；VERSION/README 标题/CHANGELOG 三处版本号是否一致且 `VERSION.txt` 有当前版本说明段；`Write-Log` 的事件名是否都是 kebab-case。首次运行就抓到四条真实缺口：`-DecoderThreads`/`-FilterThreads`/`-IncludeHevcNamedSources`/`-SkipIfEstimatedGainBelowThreshold` 在参数表里没有落点（已补）。
- **`.gitignore` 补 `.review/` 与 `encoded/`**：本地审查资料此前每次提交都要手动 `':!.review'` 排除，漏一次就会把外部补丁副本带进仓库。
- **README 示例去掉本机绝对路径**：`-VipsPath "C:\vips\bin"` 改成占位符，公开仓库不写某台机器的盘符路径。
- **图片侧实测澄清**：libvips 8.18.8 已装在本机 `C:\vips\bin`，此前"本机没装 libvips、图片测试跑不了"的结论是错的——真实原因是它不在 `PATH` 上，而测试既支持 `-VipsPath` 也支持 `VIPS_HOME`。补上 PATH 后 13 个图片/混合测试全部通过：图片回归 36、格式安全 16、文件名 10、元数据 11、超时 8、TIFF 21、BMP 17、HEIF/AVIF 16、基准 14、稳定性边界 12、清单补写与续跑指纹各通过。
- **未改变**：任何编码行为、参数默认值、清单 schema。

## V3.18.1 — 代码与文档一致性修订（2026-12-04）

- **BOM 与文档声明对齐**：41 个 `.ps1` 里有 8 个没带 UTF-8 BOM，而 README 写着"所有 PowerShell 脚本使用 UTF-8 BOM"。已全部补齐并复核（41/41 带 BOM、0 个解析错误），无内容改动。
- **CODE-MAP 状态表补两条**：`SKIPPED_NOT_SMALLER`（实测收益低于 `-MinGainPercent`，保护性跳过、不计失败）与 `SKIPPED_ESTIMATED_LOW_GAIN`（仅 `-SkipIfEstimatedGainBelowThreshold`）此前只在 README/CHANGELOG 说明，代码地图里查不到。
- **CODE-MAP 参数表补两组**：AMF 档位（`-AmfRateControl`/`-AmfQuality`/`-AmfQpI`/`-AmfQpP`/`-AmfVbaq`/`-AmfPreAnalysis`）与温控八参数，含默认值、"是否进 `encoderParamHash`"和产出字段。
- **README 测试清单补两个**：`Test-Estimate-Sampling.ps1`（31 项）、`Test-Resume-Fingerprint.ps1`。
- **审计确认已一致的部分**：代码默认值与文档一致（收益门槛 5、采样 8 秒 / 3 点、AMF QP 24/26 balanced、看门狗 600、探测超时 120、温控默认关）；17 个状态枚举、三处版本号、32 个测试脚本与磁盘一一对应。
- **未改变**：任何行为、编码参数、清单 schema。

## V3.18.0 — 多点采样体积预估与 AMF 档位画质审计（2026-12-04）

- **三点采样替代片头单点**：新增 `-EstimateSamplePoints`（默认 3，范围 1–5）。窗口落在 10% / 50% / 90%，体积和倍速都取中位数——一个静态标题卡或一段动作戏不再单独决定整部片的预估。实测同一批素材：单元预估是实测值的 0.50–1.49 倍且方向可能反，三点中位数收到 −6.4%（番剧预估 233.49 / 实际 249.52 MB）与 +10.9%（课程 295.83 / 266.71 MB）。
- **采样不会比编码还贵**：所有窗口的总时长限制在片长的 5% 以内，短于约 8 分钟自动退回单点并在日志里写明"片头单点样本线性外推"，不假装做了三点；`-EstimateSamplePoints 1` 恢复旧行为。
- **耗时预估如实标注偏保守**：每个窗口都要付一次进程与编码器启动开销，实测实际比预估快 1.2–1.8 倍（番剧 −31%、课程 −44%），日志从"耗时误差 <30%"改成实话。
- **透明性**：`encode-time-estimate` 事件新增 `samplePoints`、`sampleOffsetsPercent`、`sampleSpeeds`、`sampleBasis`（`median-of-3` / `head`）、`sizeErrorBand`，事后能复算预估是怎么来的。
- **AMF 档位画质审计（libvmaf）**：25 秒 1080p 番剧片段（源 5.53 MB）上 QP 20/22 = 5.92 MB / VMAF 96.22，QP 24/26（默认）= 3.33 MB / 94.18，QP 28/30 = 1.82 MB / 90.35；同段 x265 medium CRF 20 = 4.72 MB / 96.70、CRF 24 = 2.99 MB / 95.77。结论写进 README：默认档是"能看但不透明"，同画质 AMF 要多花三到四成码率，要最小体积仍应显式 `-Encoder x265`。
- **测试**：新增 `Test-Estimate-Sampling.ps1`（31 项：中位数奇数/偶数/空/含 0 与负值/单点异常、1–5 点位置、窗口不越界、短片降级、退化输入），纯函数、不需要 FFmpeg。
- **未改变**：编码参数、AMF QP 默认值、CRF、preset、清单 schemaVersion（3.8）、CSV 列集合与状态枚举；`-EstimateSamplePoints` 不进 `encoderParamHash`，只改采样密度不会让已有归档重压。

## V3.17.1 — 关键日志、回退分类与三条 P2 收口（2026-12-04）

- **关键信息突出显示**：`Write-Log` 增加 `-Key`/`-Tone`，控制台上以 `◆` 标出真正需要看决策的行——本批任务、编码策略、保护策略、扫描结果、逐文件的编码器选择与理由、处理前预估、成功（含 `编码器=` 与"估时 vs 实际偏差"）、跳过原因、回退、温控暂停/恢复、本批净值、批次结束、产物与报告位置。青色=决策、绿色=成功、黄色=警告/跳过、红色=失败、品红=批次边界。
- **颜色只属于控制台**：新增 `-NoColor`，并在输出被重定向（计划任务、`> log.txt`）时自动关闭着色；日志文件、CSV、JSONL 永远不含转义序列，`◆` 保留，JSONL 对应事件带 `"key": true`，可以一次筛出所有关键事件。
- **参数墙降级**：原先塞满全部参数的"批次开始"长行改成 `DEBUG`（日志文件里仍可查，`batch-start` 事件字段不变），控制台换成三行关键信息；批次结束新增 `本批净值`（源 → 已验产物、减少多少、耗时、平均倍速）与 `产物与报告` 汇总行。
- **AMF 回退只认编码器错误**：新增纯函数 `Get-EncoderFallbackVerdict`。磁盘满、写权限被拒、源文件损坏/缺失/截断直接 `FAILED` 并写明分类，不再重试 x265——一小时素材在 slow 档重试要三小时，最后还是同一个错误。空 stderr 保守按编码器失败处理。
- **`*.partial.mp4` 过滤只在源目录模式生效**：外部输出模式下，用户自己的 `xxx.partial.mp4` 不再被静默跳过。两种模式下被排除的产物/残留都会写一条 `已排除 N 个本工具产物或残留文件` 的关键行，"为什么扫到 0 个文件"有答案。
- **`-Plan` 不再污染片库**：`-Plan` 与 `-OutputMode source` 同时使用时，计划报表与日志写到 `%TEMP%\ffmpeg-batch-encoder-plan-<时间戳>` 并在启动时打印路径，源目录里不再出现 `_logs`。
- **测试**：新增 `Test-Interlace-Policy.ps1`（13 项：bwdif send_frame 与帧数不变、`skip` 零产物、逐行不加滤镜、unknown 场序按逐行）与 `Test-Encoder-Fallback.ps1`（22 项：IO/源文件不回退、编码器错误回退、混合特征以 IO 为准）。回归：`Test-Media-Contract` 50 项 PASS 49/WARN 1、`Test-Regression` 14/14、`Test-Video-MinGain` 20/20、`Test-Video-Source-Output` 通过，两个新测试全绿。
- **未改变**：编码参数、CRF/QP、清单 schemaVersion（3.8）、CSV 列集合与状态枚举；日志行内文本对既有检索保持兼容（新增的只是 `◆` 前缀与 `key` 字段）。

## V3.17.0 — GPU 优先、编码前 ETA 与源目录输出（2026-12-04）

- **默认编码策略改为 `-Encoder auto`**：SDR 8-bit 4:2:0 优先 AMD `hevc_amf`；SDR 10-bit 4:2:0 使用 x265 Main10；AMF 预估/实际编码失败时自动回退 x265 并记录事件。显式 `x265` / `amf-hevc` 仍可固定编码路径。
- **AMF 参数独立化**：默认 `balanced + CQP QP I/P=24/26`，新增/透传 `-AmfQuality`、`-AmfQpI`、`-AmfQpP`；AMF QP 不再与 x265 CRF 混用，编码签名包含实际 AMF 档位。
- **处理前 ETA**：默认使用 8 秒片头短样本试编码，输出当前文件预计耗时、速度倍数、预计输出大小/收益、批次剩余时间与预计完成时间；正式编码进度持续修正 ETA。估算是近似值，不是完成时限承诺。
- **可选源目录输出**：新增 `-OutputMode source`，输出 `<base>.hevc.mp4` 到每个源文件旁，写入 provenance sidecar；递归扫描排除生成物和 partial/sample 文件，批次碰撞预检防止覆盖源文件或未登记的同名目标。外部 `-OutputPath` 模式仍是默认。
- **实际收益保护默认 5%**：`-MinGainPercent 5`，不足 5%（包含输出变大）不发布，清理 partial 并保留源文件；显式 `-MinGainPercent 0` 可关闭。另有基于片头样本的预估提前跳过开关，默认关闭以避免误跳。
- **隔行处理默认 auto**：ffprobe 声明 `tt/bb/tb/bt` 时使用 `bwdif=mode=send_frame:parity=auto:deint=all`；`-InterlacePolicy skip` 可恢复旧的保护性跳过。未声明场序时告警并按逐行路径处理，本版还没有多位置 `idet` 检测。
- **批处理、报表和文档同步**：Run-NightBatch 透传新选项；CSV 增加估时字段；JSONL 记录 estimate/fallback；Search-Logs 加入估算收益跳过状态；增加源目录输出与 ETA 端到端测试，以及 V3.17 优化方案文档。
- **已知边界**：本版是 GPU 硬件编码优先，并非完整 GPU 解码/缩放管线；D3D11VA/AMF 解码、`vpp_amf`、编码过程实时温控调整、多位置 `idet`、HDR/Dolby Vision 管线仍属后续阶段。当前处理滤镜/解码仍可能占用 CPU。
- **验证状态**：在目标机（pwsh 7.6.4 + FFmpeg 2026-11-11 + i5-13400F / RX 6650 XT）执行：`Test-Media-Contract` 49 PASS / 1 WARN / 0 FAIL（50 项，WARN 是既有的未使用状态条目）、`Test-Video-Source-Output` 通过、`Test-Video-MinGain` 20/20、`Test-Regression` 14/14；隔行 tt 样片在 auto 下确实发出 bwdif 并 `SUCCESS`、skip 下 `SKIPPED_INTERLACED`，逐行样片不加滤镜，10-bit SDR 走 x265 Main10。
- **真实素材实测（默认参数）**：1080p 番剧 330.00 → 249.52 MB（缩减 24.39%，17.30×，GPU `video codec` 引擎采样约 98%）；58 分钟 1838×1372 课程录屏 814.70 → 266.71 MB（缩减 67.26%，15.08×）；1080p60 短视频 110.85 → 97.29 MB（缩减 12.23%，8.19×）。两条已压到极限的短视频（16.5 / 19.8 MB）输出反而膨胀 85% / 42%，被 5% 门槛拦下且源文件字节不变——这正是门槛要挡的情况。
- **实测到的边界**：`EstimatedOutputMB` 是实测值的 0.50–1.49 倍（课程高估、番剧与短视频几乎只估到一半），预估缩减比例甚至可能与实际方向相反；耗时预估则误差 <30%。因此片头样本的体积数字只能当方向参考，`-SkipIfEstimatedGainBelowThreshold` 保持默认关闭，日志与 `encode-time-estimate` 事件现在带上误差区间（`sampleBasis`/`sizeErrorBand`）。
- **复核修正**：批次开始行原先重复打印 AMF 档位（`AMF=… QP=…` 与 `AMF速率控制=…` 两份），已去重；`-Encoder auto` 复用已有 x265 产物时新增一次性 `encoder-policy-reuse` 警告（auto 是路由策略，不会把已归档产物改成 GPU 重压，需要 `-Overwrite`），避免整库静默留在 CPU 路径；README 格式表的列数与重复 HDR 行已修正。

## V3.16.2 — 补丁复核：基准测序与多路传感器温控（2026-12-04）

来源是一份外部补丁（`Sweep-X265Threads.ps1` + `Wait-Thermal.ps1` + 两个入口脚本的 `-BeforeFileScript` 钩子）。它基于 V3.15.2 的树，与 V3.16.0 已经落地的温控守护、V3.16.1 的收益门槛整片重叠，所以**没有整文件覆盖**（那会删掉 `-DecoderThreads`/`-FilterThreads`、AMF qvbr 档、内置温控与 `-MinGainPercent`）。下面是吸收与拒绝的逐条结果。

- **吸收：基准测序改为"轮次在外、组合在内"（A B C，A B C）**。原来的实现是每组连跑 `-Repeat` 次（A A、B B），矩阵一跑几十分钟，机器越跑越热，热漂移几乎全落在最后一组头上，结论会被顺序骗。现在每轮把每个组合各测一次；冷却从循环末尾挪到每次迭代开头，附带修掉"某组失败连带跳过冷却"的问题（`continue` 恰好在冷却之前）。
- **吸收：汇总给离散度与体积差**。新增 `MinFPS`/`MaxFPS`/`FpsSpreadPct`、`SpeedVsBasePct`/`SizeVsBasePct`（基线是每个 profile 的第一个组合，与旧的单跑口径可比）。同一组合自身最大/最小 FPS 相差超过 5% 时脚本直接点出来——那不是参数差异，是温度或后台负载，先加 `-Repeat` 重测。体积与速度并列，是因为 frame-threads 改变 x265 的码率控制依赖，同一 CRF 下体积能差几个百分点。
- **吸收：温控读数支持多路传感器取最热**。`-ThermalJsonField` 默认从 `hotspot_c` 改成 `hotspot_c,cpu_c`，可写多个（逗号/分号/空格分隔），由新增的纯函数 `Get-HottestTemperatureField` 取**存在的最热值**。修的是一个真实失效方式：探针同时输出 cpu_c 与 hotspot_c 时，旧实现按名字顺序取第一个，于是 GPU 空着 35 ℃、CPU 95 ℃，保护读到"凉快"什么也不做。缺字段跳过而不是当成 0 ℃；读数为 0 也视为缺失（探针失败时普遍返回 0）。
- **拒绝：`-BeforeFileScript` 通用钩子**。每文件起一个外部进程、只认最后一个输出为 `$false`、异常一律放行——对温控这种"出错等于没保护"的用途，fail-open 是反的（脚本路径打错一次，整夜裸奔）。内置守护已经覆盖同一需求，且 `-ThermalRequireSensor` 是 fail-closed。
- **拒绝：`Wait-Thermal.ps1` / `Sweep-X265Threads.ps1` 两个文件**。功能分别是内置温控与 `Invoke-Benchmark-Sweep.ps1` 的子集，两套并存意味着两条温控路径和两种扫描方法学各自漂移，而这个仓库的契约测试正是为了防这种漂移。
- **拒绝：整文件替换两个入口脚本**。补丁版缺 V3.16.0 的 `-DecoderThreads`/`-FilterThreads`、AMF `qvbr` 档、温控守护与 V3.16.1 的 `-MinGainPercent`，替换即回退。
- **补丁自身的两个问题（未进入本仓库，记录备查）**：① 钩子停下批次用的是 `break`，之后退出码仍按"没有失败"算 0，计划任务会以为整夜跑完了；本仓库的停机路径是 `thermalHalted` + 退出码 1，`Run-NightBatch` 也不再启动后续任务。② 它的 `Test-Media-Contract` 基线是 28 项（V3.15.2），本仓库现在是 47 项，说明补丁没有对当前 main 跑过测试。
- **回归**：`Test-Media-Contract` 46 PASS / 1 WARN / 0 FAIL（47 项，新增 4 项：多路传感器取最热、守门测试在册、轮次在外、汇总带离散度与体积差）；新增 `Test-Thermal-Guard.ps1`（17 项：取值规则 6 项 + 端到端 11 项，含"CPU 95 ℃ / hotspot 30 ℃ 时必须按 95 判热"这条本次修复的核心）；`Test-Regression` 14/14、`Test-Profile-Consistency`、`Test-Video-MinGain` 20/20 全绿；扫描冒烟（2 组合 × 2 轮）确认交错顺序、冷却位置、离散度告警与基线差值。
- **不改变**：编码参数、CRF、preset、x265 默认 pools/frame-threads、清单 schemaVersion（仍 1）与 kitVersion（仍 3.8）。

## V3.16.1 — 视频最小收益门槛（2026-12-04）

来源是 V3.16.0 的真实素材实测：`D:\Media\Recordings` 那批 1080p 录屏已被压到 0.23–0.33 Mbps，生产脚本 CRF 22/26/28 分别产出源体积的 163%/139%/128%。原实现对"产物比源大"只写一条 `output-larger-than-source` 告警、然后照常发布——也就是花一代有损重编码，把文件变大。

- **新增 `-MinGainPercent`（默认 0 = 关闭）**：产物相对源省下的比例低于门槛就判 `SKIPPED_NOT_SMALLER`、不发布、源文件逐字节不动。默认关是因为视频侧的历史行为是"变大也发布"，且很多片库（高码率母版）确实该压；图片侧 V3.15.3 的默认值 3 不受影响，两侧默认值不同是刻意的，都在文档里写明。要对付上面那类片库就 `-MinGainPercent 3`（或先 `-CRF 30` 试一批）。
- **判定在发布之前**：成品临时文件已经落盘、完整解码校验通过之后才量体积，门槛块严格位于 `Publish-Output` 之前——发布之后再想撤回只能靠 `-Overwrite`，而那时清单和产物都已经是新的了。跳过路径复用 `finally` 里的临时文件清理，不新增清理分支。
- **跳过行留下的证据**：CSV 里保留实测体积（`OutputBytes`/`ReductionPercent`）但 `Output` 为空，`SkipReason` 写成 `GAIN_BELOW_THRESHOLD: source=… output=… gain=…% threshold=…%`；事件 `file-skipped-low-gain` 带 `sourceBytes`/`outputBytes`/`gainPercent`/`minGainPercent`，与图片侧同名同字段，`Search-Logs.ps1 -MediaType all` 一次就能捞出两条流水线的低收益文件。`summary` 增 `lowGainSkipCount` 与 `minGainPercent`，批次开始行打印 `收益门槛=`。
- **不计入需处理状态**：`SKIPPED_NOT_SMALLER` 不进 `$failed` 聚合、不进 `Search-Logs -FailuresOnly`，也不进图片侧那套需处理集合——低收益跳过是保护性决定，不是故障，进了会让每晚批次都报"有失败"，逼用户去处理一个本来就正确的判断。`Search-Logs` 的视频侧状态白名单登记了它，所以仍可按状态检索。
- **不进 `encoderParamHash`**：门槛只决定"发不发布"，不改变像素，打开它不会让存量产物被判 `SKIPPED_STALE_EXISTING`。`Run-NightBatch` 透传该参数。
- **实测与回归**：新增 `Test-Video-MinGain.ps1`（20 项断言，真 FFmpeg、不建桩）：门槛关闭时变大照样发布且留 `output-larger-than-source`；门槛 3 时 `SKIPPED_NOT_SMALLER`、零产物、零清单、临时文件已清、事件与 summary 计数一致、退出码 0（下次运行会重试而不是判 `SKIPPED_EXISTS`）；真省 82% 的源照常发布。`Test-Media-Contract` 42 PASS / 1 WARN / 0 FAIL（43 项，新增 7 项：默认关闭、门槛在发布之前、两侧状态与事件同名、不计入需处理、summary/日志痕迹、SkipReason 带实测值、回归脚本在册）。
- **不改变**：编码参数、CRF、preset、x265 pools/threads、AMF 档位、清单 schemaVersion（仍 1）与 kitVersion（仍 3.8）。

## V3.16.0 — 线程上限、AMF 质量档与夜间温控（2026-12-04）

来源是 2026-12-04 的外部复核（同时复核了录音转纪要），四条建议逐条落地：AMF 参数偏保守、x265 线程没有实测依据、夜间批次没有温控、性能估算表过期。本轮全部是"新增开关 + 默认值等于历史行为"，不做任何默认参数调优——调优要靠实测，代码只负责让实测可执行。

- **新增 `-DecoderThreads` / `-FilterThreads`（默认 0 = 不限制）**：原先只有 `pools`/`frame-threads` 约束编码器，4K HEVC 源的解码与 lanczos 缩放仍在全部逻辑核上跑，"8 线程档"实际负载高于文档所说的档位。现在两者分别落到 `-threads`（解码，放在 `-i` 之前）与 `-filter_threads`（全局，滤镜图构建之前），并且**不进 `encoderParamHash`**：切片线程数不改变像素结果，加个上限不该把已验收的产物重压一遍。
- **新增 `-AmfRateControl cqp|qvbr`、`-AmfVbaq`、`-AmfPreAnalysis`（默认 cqp、关闭）**：qvbr 走 `-rc qvbr -qvbr_quality_level <CRF>`，cqp 保持 `qp_i=CRF / qp_p=CRF+2`。**cqp 默认档的签名串逐字节保留**（`amf-hevc|cqp|qp_i=…|qp_p=…`），否则整库 AMF 产物会被判 `SKIPPED_STALE_EXISTING`；切到 qvbr 或打开 vbaq/pa 才生成新串（`amf-hevc|rc=qvbr|qvbr_level=…|vbaq=1|pa=1`），换档后续跑按新参数重压，不会把不同档位的产物当成同一个。
- **实测（本机 i5-13400F + RX 6650 XT，FFmpeg 2026-11-11 master，1080p 合成素材）**：`-rc qvbr` 比 cqp 慢约 5 倍（10 秒片段 5.59 s vs 1.10 s），码率低约 25%（5.85 MB vs 7.78 MB，同为"26"但两个刻度不可比）。更重要的是 **`-vbaq 1` 与 `-preanalysis 1` 在这套组合下输出逐字节相同**——cqp 与 qvbr 两种模式都试过，SHA-256 完全一致，即这两个开关在本机是空操作。所以复核报告建议的"qvbr+vbaq+preanalysis 一档"目前等价于"qvbr 一档"，开不开都不改变产物，只可能改变耗时。
- **新增夜间温控守护（默认关闭）**：`-ThermalMaxC` / `-ThermalResumeC`（默认 MaxC-8 回差）/ `-ThermalPollSeconds` / `-ThermalMaxWaitMinutes` / `-ThermalProbeCommand` / `-ThermalProbeArguments` / `-ThermalJsonField` / `-ThermalRequireSensor`。检查点在**文件之间**，不在编码中：40 分钟一个 4K 文件中途被杀是纯浪费，而在文件边界停下只是让续跑从该文件继续。超过阈值就暂停采样，回落到回差以下继续；等满 `-ThermalMaxWaitMinutes` 仍不回落则停止本批次，摘要写 `thermalHalted`、退出码 1，`Run-NightBatch` 不再启动后续任务并明确提示"已完成文件均已落盘，冷却后重跑即可续跑"。传感器两路：外部探针命令（本机用录音转纪要的 `_温控传感器.py`，自带时间戳证明新鲜度）与 LibreHardwareMonitor 的 `127.0.0.1:8085/data.json`（无时间戳，按"能不能答"判活）。两路都读不到时默认只告警一次并继续（多数机器没装传感器），`-ThermalRequireSensor` 改成停机——这台机器有过高负载意外断电，夜批应当用硬保护。LHM 连接被拒只记一次 DEBUG，否则 500 个文件的批次会把日志刷满。
- **新增 `Invoke-Benchmark-Sweep.ps1`**：把"pools 8/10/12/16 × frame-threads 1/2/3"从手工换参数变成一次矩阵跑。每组独立子进程 + 独立输出目录（一组崩了不影响其余），`-Repeat` 取中位数（一次降频或一次杀毒扫描不该决定默认值），`-Vmaf` 顺带算质量分（参考片段按编码输出的实际尺寸缩放，否则 720p 输出对 1080p 参考会直接报维度不符），`-FFmpegDirectory` 可换另一份 FFmpeg 做版本对比，`-CooldownSeconds` 在组合之间插空档。`-AmfTiers` 会剥掉 `pwsh -File` 带进来的引号（`"cqp,qvbr"` 曾被解析成一个含引号的整串，导致三档实际都按 cqp 跑），并且每一行都会核对 CSV 里的 `RateControl` 与请求的档位是否一致，不一致直接打 `!! 档位未生效`。`Benchmark-Profile.ps1` 同步补齐 `-DecoderThreads` / `-FilterThreads` / `-AmfRateControl` / `-AmfVbaq` / `-AmfPreAnalysis`，CSV 增加对应列，基准行可直接复现成一条真实批次命令。
- **`-Plan` 以外新增 DEBUG 事件 `ffmpeg-args`**：完整参数向量落盘。"线程上限/AMF 档位到底有没有到 ffmpeg"是性能复盘第一个问题，而 ffmpeg 的 stderr 日志里没有命令行。
- **文档**：`Performance-Estimates.md` 顶部标注数据版本（视频区间仍是 V3.8，图片是 V3.14.0），新增"如何重测"与"AMF 档位实测"两节；README 补三组新参数与温控用法。
- **真实素材实测（1080p 录屏，2026-12-04）**：用 3 份 0.23–0.33 Mbps 的 H.264 录屏（VFR ≈15 fps）补上第 8 节缺失的那一半。线程：`pools=12` 比默认 8 快 12.6%（59.0 vs 52.4 FPS，120 s 样段 ×2），`16` 与 `12` 完全相同，`frame-threads=1` 一律掉到 ~40 FPS。AMF：`qvbr` 在等质量点上全阶劣于 `cqp`——level 22/34/50 分别 0.134/0.240/0.390 Mbps、VMAF 81.4/88.4/92.8，而 `cqp qp22` 是 0.376 Mbps / VMAF 94.1 且快 4.3 倍，且 `qvbr_quality_level` 是越大越好（与 QP 直觉相反）。CRF：这批素材已被压到 0.313 Mbps，生产脚本 CRF22/26/28 分别产出 163%/139%/128% 的源体积（VMAF 97.0/96.4/96.0），也就是说对这类片库重压会膨胀，必须先试 `-CRF 30`。方法论：60 s 样段单次结果方差可达 ±20%，定性至少 120 s + 2 次取中位数。默认值未改（8/2、cqp），只把结论写进 `Performance-Estimates.md` 第 9 节。
- **回归**：`Test-Media-Contract` 35 PASS / 1 WARN / 0 FAIL（36 项，新增 7 项：线程默认值、线程真的进命令行、AMF 默认 cqp、档位进签名且兼容旧串、温控默认关闭、文件间检查点、夜间批次透传）；`Test-Regression` 14/14；`Test-Profile-Consistency`、`Test-ConvertTo-UtcTicks` 6/6、`Test-RepairManifest-Roundtrip` 7/7 全绿。端到端（6 秒 720p）：cqp 首跑 `SUCCESS` → 重跑 `SKIPPED_EXISTS` → 切 qvbr `SKIPPED_STALE_EXISTING` → `-Overwrite` 后 `SUCCESS` → 再跑 `SKIPPED_EXISTS`；加 `-DecoderThreads 3 -FilterThreads 2` 后命令行确认为 `-filter_threads 2 -threads 3 -rc qvbr -qvbr_quality_level 26 -vbaq 1 -preanalysis 1`；温控探针 45℃ 触发 `thermal-pause`，回落 30℃ 后 `thermal-resume` 继续；无传感器 + `-ThermalRequireSensor` 时 `thermal-sensor-missing-halt` + 退出码 1。编码参数、CRF、preset、x265 默认 pools/threads、清单 schemaVersion（仍 1）与 kitVersion（仍 3.8）不变。

## V3.15.3 — 图片最小收益门槛（2026-12-04）

来源是 libvips 8.18.8 环境落地后对两批真实素材的实测：一批已压到极限的 42 MP 人像，28 张在默认 Q85 下全部 `SKIPPED_NOT_SMALLER`，压到 Q78 也只省 0.62%（PSNR 55 dB）——重编码换来的是一代有损损失，体积几乎没动。原实现只判"必须变小"，0.62% 也算赢，于是这种产物照样发布。

- **新增 `-MinGainPercent`（默认 3，`0` 关闭）**：同格式重压缩即使变小，收益低于门槛也判 `SKIPPED_NOT_SMALLER` 并保留源文件。收益按 `(源字节 - 产物字节) / 源字节` 计算，写进 `Reason` 文本；同时发一条 `file-skipped-low-gain` 事件，带 `gainPercent` / `minGainPercent`，`Search-Logs.ps1 -MediaType image` 可直接捞出。
- **只约束同格式重压缩**：显式 `-TargetFormat` 换格式是用户主动的格式决策，不受门槛限制，仍按原规则记 `LargerThanSource` 与 `file-output-larger-than-source`。
- **并发同样生效**：作业文件新增 `settings.minGainPercent`，worker 恢复该值。漏下发就会重演 V3.15.2 的 `-Quality` 问题——父子进程按不同门槛判同一批，CSV 里同一策略出现两种状态。旧作业文件没有该键时保留脚本默认值，不把 `[int]$null = 0` 当成"关闭"。
- **实测基线**：截图/图表样本（31 文件）默认档 26 成功 / 4 未变小 / 1 PDF 不支持，29.26 → 13.02 MB（55.5%），5 秒，4 worker 峰值 130 MB；libvips 单图线程 1 vs 8 为 0.98x，4 进程串并行 3.30x，印证"进程级并发、单 worker 1 线程"的既有设计。
- **不改变**：编码参数、`image-profiles.json`、清单 schemaVersion（仍 1）与 kitVersion（仍 3.8）。产物字节完全由 `-Quality` / `-MaxLongEdge` / profile 决定，门槛只决定"发不发布"，因此不进 `policySignature`，不会让存量产物被判 `SKIPPED_STALE_EXISTING`。

## V3.15.2 — 并发质量参数与检索时间修正（2026-12-04）

本轮来源是 2026-12-04 的整仓代码评审（报告见仓库外的评审目录），修的是"参数在并发路径上丢失"和"7.5+ 的 JSON 时间类型"两类静默问题。

- **P1 · 图片并发丢失 `-Quality`**：`Invoke-ImageWorkerBatch` 的作业文件只带 9 个 `settings` 键，`quality` 不在其中，worker 也没有对应命令行参数，于是 `-MaxWorkers > 1` 时按 profile 默认 Q（JPEG 85 / WebP 82）产出，清单 `policy.quality` 却记 0。后果有三层：产物质量与命令行不符、清单自述与实际不符、下一轮串行重跑同一 `-Quality` 被全部判 `SKIPPED_STALE_EXISTING`。现在 `settings` 带 `quality`、worker 恢复该参数；`Test-Media-Contract` 新增"policy 参数随作业下发"断言（28→29 项中新增的一项），`Test-Image-Regression` 的串行/并发对比改用 `-Quality 70`，并新增 `policySignature` 与 `policy.quality` 一致性断言。
- **P2 · `Search-Logs` 时间过滤偏 8 小时**：PowerShell 7.5 起 `ConvertFrom-Json` 把 ISO 串转成 `[datetime]`，旧实现再 `[string]` 化后用 InvariantCulture/RoundtripKind 解析，`Kind=Utc` 丢失，`-Since/-Until` 按本地时间比较。实测（UTC+8）两分钟前的事件被过滤掉；中文区域主机上解析直接失败、全部回退到文件 mtime。现在 `Convert-SearchTimestamp` 先识别 `[datetime]`，所有时间戳统一成 UTC 参与比较与排序，输出时 `ToLocalTime()` 显示本地时间；CSV 的 `CompletedAt` 同口径。
- **P2 · vips 诊断日志被归为 video**：`*.vips.log` 文件名不含 `-image-`，`Get-LogMediaType` 落到默认值，`-MediaType image -IncludeFFmpegLogs` 查不到图片侧报错。现在按 `.vips.log` / `.ffmpeg.log` 后缀先行分流。
- **P2 · 图片流水线补防休眠**：视频侧一直有 `SetThreadExecutionState`，图片侧没有，数万张的夜间批次会被 Windows 空闲睡眠挂起。现在两条流水线同一实现、同一事件名（`keep-awake-on/off/failed`），worker 子进程不重复请求，释放点统一在 `finally`。
- **P2 · 视频目录模式禁止输出位于输入之内**：与图片侧对齐。单文件模式不递归扫描，仍允许输出到源文件同级的子目录；目录模式在启动时就拒绝，避免每轮完整遍历自己的产物树。
- **P2 · 非 NTFS 覆盖回退**：`-Overwrite` 的 `[IO.File]::Replace` 在 exFAT/FAT32 移动硬盘与部分 SMB 共享上会抛 `PlatformNotSupportedException`。现在捕获后回退到 `Move-Item -Force` 覆盖，并记 `publish-replace-fallback`（回退路径非原子，事件里写明）。
- **P3 清理**：`Get-SaveArguments` 删除从未使用的 `$HasAlpha`；APNG 判定改为解析 PNG chunk 头（不再在 8 KB 文本里 `Contains("acTL")`，`tEXt` 里出现这四个字符会误判）；CSV 被 Excel 独占时自动切到 `<csv>.fallback.csv` 并记 `csv-write-fallback`，不再中断整批；`Repair-ResumeManifest` 把 JSON `null` 的 `outputBytes` / `output.length` 判为 `SKIP_OUTPUT_SIZE_UNKNOWN`（原先 `[long]$null` = 0，会误报大小不符）；`Run-NightBatch` 默认输出根改为脚本同级 `.\encoded`，不再写死盘符；`-Plan` 不再创建输出子目录；图片 `-WhatIf` 文案改为"不产出图片、不改已有产物（`_logs` 照写）"。
- **回归**：`Test-Media-Contract` 28 PASS / 1 WARN / 0 FAIL（29 项，WARN 仍是历史状态 `SKIPPED_HDR_OR_10BIT`）、`Test-ConvertTo-UtcTicks` 6/6、`Test-Profile-Consistency`、`Test-RepairManifest-Roundtrip` 7/7、`Test-Resume-Fingerprint` 视频段全绿（无 vips，图片段跳过、退出码 2）；2 秒 MP4 端到端实跑：首轮 `SUCCESS` 产出 + 清单，次轮 `SKIPPED_EXISTS`。编码参数、CRF、preset、清单 schemaVersion（仍 1）与 kitVersion（仍 3.8）不变。

## V3.15.1 — 旧清单指纹补写工具（2026-12-03）

- **新增 `Repair-ResumeManifest.ps1`**：为 V3.14.0 及更早的清单补上缺失的指纹字段。真正需要它的是视频——旧视频清单从来不记内容哈希，`hash` 口径下必判 `MANIFEST_HAS_NO_SOURCE_SHA256` 重压，工具写 `sourceSha256`。图片旧清单本来就无条件记 `source.sha256`、也保留 ISO 时间串，实测用 `c14e584` 的脚本产出清单后由 V3.15.1 续跑即 `SKIPPED_EXISTS`、0 字节重压，工具对图片只补 `source.lastWriteUtcTicks` 与 `fingerprintMode` 口径标记。支持 `-WhatIf`、`-ReportPath` 逐条 CSV、`<清单>.bak-<时间戳>` 备份，并写入 `fingerprintBackfilledUtc` / `fingerprintBackfillSource` 审计字段。
- **只补能证明同源的条目**：源大小、源 mtime（视频 ticks；图片 ticks 优先、旧清单回退 ISO 串）、产物大小三项必须都与清单一致，否则按 `SKIP_SOURCE_CHANGED` / `SKIP_OUTPUT_SIZE_MISMATCH` / `SKIP_OUTPUT_SIZE_UNKNOWN`（清单未记产物大小）/ `SKIP_SOURCE_CONTENT_CHANGED` 跳过且不改清单。清单是整体重写，所以"没改"能逐字节验证（测试里就是这么断言的）。"同大小同 mtime 但内容被换过"的源分辨不出来，等同 metadata 信任级别，文档明确要求先 `-WhatIf`。
- **回归（补写）**：新增 `Test-Manifest-Migration.ps1`（23 项，真机 ffmpeg + libvips 8.18.8）：`-WhatIf` 不落盘、`-NoBackup` 仍补写但不落备份、补写后 `SKIPPED_EXISTS` 且产物 mtime 不变、二次运行 `ALREADY_OK`、源变大 / mtime 变化 / 哈希不符三类拒绝且清单逐字节未变、图片侧同流程。`Test-Media-Contract`、`Test-Regression`、`Test-Image-Regression`、`Test-Resume-Fingerprint`、`Test-Stability-Bounds`、`Test-Profile-Consistency` 全部仍通过（无 vips 时图片侧用例自动跳过并以退出码 2 结束）。编码参数、CRF、preset、清单 schemaVersion（仍 1）与 kitVersion（仍 3.8）不变。

### V3.15.1 修复（2026-12-03 代码评审，同版本追加）

- **图片续跑时间戳真正按 ticks 读取**：`ConvertTo-UtcTicks` 原先缺数字分支，清单里 JSON 整数（`source.lastWriteUtcTicks`）读回成 Int64 后 `TryParse` 失败、被当缺省值丢弃，实际一直退回 ISO 串比较——注释宣称的"ticks 优先"并未生效。补上 `[long]`/`[int]` 直接返回。
- **`-Plan` 不再对每个源整读哈希**：dry-run 不实际编码，`Get-FileSha256` 只在非 `-Plan` 且 hash 口径时执行，避免干跑也扫全部大文件。
- **补写工具更安全**：`Repair-ResumeManifest.ps1` 改用 JSON 字符串读取（PowerShell 7.5+ 上不再把 ISO 日期转成 `DateTime` 又被 `ConvertTo-Json` 改写掉 `.0000000Z` 尾巴），改写走临时文件 + 原子 `Move-Item`，且产物大小缺失（`outputBytes`/`output.length` = -1）时判 `SKIP_OUTPUT_SIZE_UNKNOWN` 不再补写。
- **无 libvips 时图片回归退出码 2**：`Test-Resume-Fingerprint.ps1` 与 `Test-Manifest-Migration.ps1` 在缺 vips、图片段被跳过时以退出码 2 结束，不再静默 exit 0。
- **图片 worker 强杀上限按分片计算**：并发批次的上限改用本 worker 实际分片数（`ceil(候选数 / worker 数)`）而非全部候选数，避免上限虚高。
- **视频 stale 日志按原因分文案**："内容指纹不一致"日志区分"清单缺 SHA-256"与"大小/mtime 相同但 SHA-256 不同"。
- **`Test-Stability-Bounds.ps1`**：Case A 断言收紧为 on=0 且 off=0；新增 `-KeepWorkDirectory` 保留临时目录便于排查。
- 新增 `Test-ConvertTo-UtcTicks.ps1`（6 项）与 `Test-RepairManifest-Roundtrip.ps1`（7 项）。

## V3.15.0 — 续跑源指纹与稳定性边界（2026-12-03）

- **进程等待有界**：新增 `Wait-ProcessExitBounded`（等待超时 → 强杀进程树 → 10 秒收敛窗口 → 记 `process-kill-timeout` / `process-kill-unreaped` 并返回失败）。视频侧 3 处、图片侧 3 处裸 `WaitForExit()` 全部收口，只保留 `TimeoutSeconds = 0`（调用方显式不限时）分支的无上限等待；`Invoke-LoggedNative` / `Invoke-VipsNative` / `Invoke-VipsHeader` 在强杀后仍收不回来时直接抛错交给调用方，而不是去读一个会抛异常的 `ExitCode`。图片并发批次等待 worker 也加了由"单文件超时 × 候选数"推出的上限。
- **视频防休眠**：`Enter-KeepAwake` 移进 `try`、恢复只在 `finally` 调一次（`Exit-KeepAwake` 幂等，删掉异常分支与正常分支里两处散落调用）。空输入时不再发出请求（on/off 都是 0，不留悬空状态），碰撞预检抛错、Ctrl+C、终止性错误都会走到恢复。
- **图片输出根互斥量**：`ReleaseMutex` 从批次末尾挪进 `finally`，覆盖空输入 `return`、`-WhatIf`、预检/探测抛错、worker 的 `exit 0`；并接管 `AbandonedMutexException`（上一个实例被强杀时 `WaitOne` 抛异常但所有权已转移），记 `mutex-abandoned-adopted` 后按正常批次继续，不再让整个输出根长期 `SKIPPED_LOCKED`。
- **完整性门禁 fail-closed**：`-RequireCompleteFile` 下源文件尾部读不动（权限、坏扇区、共享掉线）改判 `FAILED`，不再静默放行；PNG 从"尾部含 ASCII IEND"改为"IEND 连同固定 CRC `AE 42 60 82`"八字节匹配（IDAT 压缩流里出现 `IEND` 四字节不会再误判）；删除不可达的 GIF `0x3B` 分支（GIF 在格式白名单之前就被 `SKIPPED_UNSUPPORTED_FORMAT` 拦下）；TIFF/BMP/AVIF 无统一尾部标记，明确为已知边界。
- **回归（稳定性）**：新增 `Test-Stability-Bounds.ps1`（12 项：空目录不悬空、正常批次成对、同根续跑不 LOCKED、强杀后接管、有效源放行 / 截断源拦截、两脚本静态无界等待检查），全部通过；`Test-Media-Contract` 27/28（1 条既有 WARN）、`Test-Resume-Fingerprint` 11/11、`Test-Regression`、`Test-Image-Regression` 35/35 仍全绿。

- **续跑指纹 · 视频**：清单新增 `sourceSha256`（4 MB 分块流式读取），续跑新增 `-ResumeFingerprint hash|metadata`（默认 `hash`）。此前只比文件名/字节数/mtime，源被复制、同步或备份还原成"同大小、同 mtime、不同内容"时会被判 `SKIPPED_EXISTS` 并复用旧产物；实机复现：翻转源 MP4 的内容字节、保持 175448 字节并还原 mtime，改前 `SKIPPED_EXISTS`，改后 `SKIPPED_STALE_EXISTING`。`Publish-Output` 发布前增加内容哈希复核，压到一半被同大小同 mtime 换掉也会拒绝发布。CSV 新增 `FingerprintMode` 列，summary 与 `batch-start` 事件新增 `resumeFingerprint`，清单写入 `fingerprintMode`。旧清单（无 `sourceSha256`）在 `hash` 口径下判 `SKIPPED_STALE_EXISTING` / `MANIFEST_HAS_NO_SOURCE_SHA256`，不静默复用；暂不重压可先用 `-ResumeFingerprint metadata` 跑一轮，新产物才带哈希。
- **续跑指纹 · 图片**：续跑的时间戳比较原先用 `[string]` 的格式化结果去比 ISO 串，而 PowerShell 7.5 起 `ConvertFrom-Json` 会把 ISO 串转成 `DateTime`（7.0–7.4 不会）。后果是 7.5+ 上比较恒不成立、每次续跑都对全部源重算 SHA-256，且日志把"mtime 完全相同"写成"mtime 与 SHA-256 均不同"；7.0–7.4 上比较成立，报告描述的风险（同大小同 mtime 的内容变化被复用）真实存在。现在清单写 `source.lastWriteUtcTicks`（ISO 串仍保留给人和旧代码），读回时 `DateTime`/字符串两种形态都还原成 ticks；`-ResumeFingerprint hash`（默认）下大小与 mtime 相同也要比哈希，`metadata` 下保持"只在 mtime 变化时才哈希"。旧清单没有 ticks 时按 ISO 解析回退，不会被整体作废。stale 理由区分"只有 SHA-256 不同"与"mtime 与 SHA-256 均不同"。
- **续跑指纹 · 并发**：worker 子进程显式继承 `-ResumeFingerprint`，避免父子口径不一致。
- **回归（指纹）**：新增 `Test-Resume-Fingerprint.ps1`（11 项断言，真机 ffmpeg + libvips 8.18.8）：视频 hash 模式同大小同 mtime 篡改必须 stale、metadata 模式复用、旧清单必须重压、图片同场景 stale 且理由指名内容、图片旧清单无 ticks 仍复用。`Test-Media-Contract` 27/28（1 条既有 WARN，与本次无关）、`Test-Image-Regression` 35/35、`Test-Regression` 全部通过。

## 未发布 — 图片内容分类复核与基准脚本两处可用性修复（2026-12-01）

- **内容分类实测（实拍 / UI 截图 / 噪点 / 半透明四类）**：`Benchmark-Image-Profile.ps1` 逐类跑 JPEG Q80/85/92、WebP Q82、PNG(photo vs graphics)。关键数字：UI 截图转 JPEG **体积反而涨 51–118%**（PSNR 却有 57–69 dB，说明不是画质问题是格式选错），同图 `graphics` PNG 无损 −66%、WebP Q82 只剩 5.7 KB；噪点类 JPEG Q85 只到 3.41 MB 且 PSNR 29.4 dB，PNG 只省 15%；半透明源 WebP −58%、PSNR 53 dB，JPEG 需底色且画质指标失效；实拍 Q80/Q85/Q92 = −64%/−57%/−16%，与首轮一致。**决定：不新增 profile、不做内容自动侦测**（自动判"截图还是照片"属隐性决策，判错就静默用错档），改为在 README 给"按内容选 Profile/格式"的指引表。完整表格与口径见 `docs/IMAGE-QUALITY-BENCHMARK.md` 新增的「内容分类复核」节。
- **`Benchmark-Image-Profile.ps1` 新增 `-AlphaBackground` 并透传**：流水线在 `-TargetFormat JPEG` 下强制要求显式底色，基准脚本原先不传，导致所有 JPEG 格必然 0 张 / exit 1（首轮报告因此只有 Source/WebP 格）。现在 `-AlphaBackground "255 255 255"` 可让 JPEG 格正常测。
- **`Benchmark-Image-Profile.ps1` 明确"一次只测一个输入根"**：子进程用 `pwsh -File` 启动，`-File` 不做参数解析，多值数组参数只吃第一个值，其余会被当成位置参数硬绑到后面的参数（实测绑到 `-MaxLongEdge` 抛类型转换）；拼成逗号串也不行（`-File` 不拆逗号，整个串被当成一个不存在的路径）。现在传多个根时只测第一个并给 WARN。要测多个根就分开调用，或合并到同一父目录配 `-Recursive`。
- 回归：`Test-Image-Benchmark.ps1` 14/14 通过。
- **新增 `docs/USAGE.md`（使用文档）**：面向使用者的操作手册——环境门禁（含"vips 不在 PATH 时 `-VipsPath` 连 `-WhatIf` 都要给"、用 `VIPS_HOME` 一次配好）、视频干跑与分辨率选型、夜间批次配置优先级、图片按内容选 Profile/格式的指引表、结果查看与 `Search-Logs` 常用查询、状态含义表（哪些要动手）、中断与续跑、退出码与计划任务、排错速查表、改默认值的正确姿势、交付前验收清单。所有示例命令均在本机实跑核对过（`-WhatIf` 输出 `PLANNED`、检索命中、基准脚本参数）。README 目录已加索引。

## 未发布 — 图片侧待办复核：WebP 并发内存系数（2026-12-01）

- **推翻「WebP 并发内存被低估约 2 倍」的结论**：原判断是从"WebP 单进程 145.6 MB vs JPEG 43.5 MB"的编码器占用比推出来的，没有和估算公式本身对比。用同一张 15.9 MP 手机照片直接采样 `vips.exe` 工作集复核，`Get-EffectiveWorkerCount` 的"8 × 像素字节 + 96 MB"口径对两种格式都偏保守 2.3–7.9 倍：1 MP JPEG 15 MB / 1 MP WebP 52 MB / 15.9 MP WebP 136 MB（估算分别 118、118、460 MB）；15.9 MP WebP 4 并发合计峰值 414 MB（估算 1842 MB），且合计仅单进程的 3 倍，说明 worker 之间有共享页、不线性叠加。"96 MB 固定开销"对 WebP 也够（1 MP 实测 52 MB 在 96 MB 之内）。**结论：不加 per-worker 系数、不改公式**；WebP 的真实代价是耗时（约 2.6 倍）和文字边缘发糊，不是内存。
- 文档同步：README 的并发内存条目改写为实测表 + 结论；`docs/IMAGE-QUALITY-BENCHMARK.md` 结论 6 修正 WebP 峰值为 136 MB，删掉该条待办，新增「复核记录」小节（含可复现的测量方法与 `pwsh -File` 传 `-AlphaBackground` 会被重新分词这个坑）。
- 顺带说明：`-MaxWorkers 4` 跑 WebP 时未触发 `workers-memory-capped`（本机 32 GB、空闲 4.3 GB，allowed=4），请求 8 会被削到 4 并写 WARN，行为符合预期。

## 未发布 — 扫描阶段的歧义扩展名开关（2026-12-01）

- **新增 `-ExcludeAmbiguousExtensions`（switch，默认关闭）**：`.ts`、`.mts`、`.mpe` 同时是 TypeScript/文本扩展名，`-Recursive` 扫代码目录时这些文件会走到 ffprobe 并以 `FAILED` 收尾，把批次退出码拖到 1。开关打开后在扫描阶段直接排除这三个，并写一条 `ambiguous-extensions-excluded` WARN 事件（数量 + 前 10 个路径）。默认关闭是为了不静默丢掉真实录像（AVCHD 的 `.mts`），显式把单个文件传给 `-InputPath` 时不受开关影响。`Run-NightBatch.ps1` 同步透传。
- 实现位置：`$script:AmbiguousExtensions`（单一真值）+ `Get-VideoNameInfo` 返回 `Ambiguous` 标记 + `Get-VideoFiles` 过滤。实测：320×180 样片配 `app.ts`/`mod.mts`/`notes.mpe` 三个文本文件，默认 4 个文件全部进入处理、3 个 `FAILED`、exit 1；加开关后只处理 `clip.mp4`、exit 0；显式指定 `app.ts` 仍按显式意图处理。`Test-Filename-Punctuation.ps1` 11/11 通过（该回归本来就覆盖 `.mts`）。
- **文档：`docs/CODE-MAP.md` 的 §2/§3/§4/§9 不再写行号**，改为「起始锚点」（可直接搜索的代码原文，27 个锚点已逐个校验存在于 `Compress-Video.ps1`），只保留 `Compress-Video.ps1` 当前 1615 行这一个数字。起因：本次改动净增 20 行，§2/§3/§4/§9 约 30 处数字全部失效，而每改一次代码都会重演。同时同步 README §Run-NightBatch 透传列表补 `-ExcludeAmbiguousExtensions`、§4.4 事件清单补 `ambiguous-extensions-excluded`、§10.2 的 `Compress-Image.ps1` 行数（1979 → 1996）。

## 未发布 — 审查 P1/P2/P3 落地：防休眠、中断状态、非媒体识别、任务配置化（2026-12-01）

- **P1 防休眠**：新增 `Enter-KeepAwake`/`Exit-KeepAwake`（`Add-Type` 调 `SetThreadExecutionState(ES_CONTINUOUS|ES_SYSTEM_REQUIRED)`），在主流程 `batch-start` 之后取得、正常结束与中断路径各自恢复；`SetThreadExecutionState` 返回 0 时写 `keep-awake-failed` WARN 但不中断批次。放在引擎而不是 `Run-NightBatch.ps1`：计划任务、单文件、包装脚本三条入口都被覆盖。只挡系统睡眠，不挡关屏，进程退出即失效。
- **P1 中断路径**：`Invoke-One` 的 `finally` 现在能把「状态仍是初始 `FAILED` 且没进过 `catch`」识别为 Ctrl+C 中断，改记 `ABORTED`（`skipReason = interrupted`），写 `file-aborted` WARN；`.partial` 临时文件清理从 `catch` 移到 `finally`（条件 `$status -ne 'SUCCESS'` 且未给 `-KeepFailedTemp`），中断时用 `[IO.File]::Delete` 而不是 cmdlet；中断时跳过晚期探测，不再白等一个 `ProbeTimeoutSeconds`。批处理主循环与汇总包进 `try/finally`，中断时补写 `aborted: true` 的 summary 并写 `batch-aborted`，退出码置 1。实测（`[powershell]::Create()` + `.Stop()` 模拟）：CSV 行 `ABORTED`、`.partial` 残留 0、summary `aborted=true interrupted=1`、无残留 ffmpeg 进程。
- **P2 非媒体识别**：`Get-Probe` 在 ffprobe 报 `Invalid data found…`/`moov atom not found`/`Unknown input format`/`does not contain any stream` 时抛「不是媒体文件」，`Invoke-One` 据此记 `SKIPPED_NOT_MEDIA`（`not-media`）而不是 `FAILED`；`Search-Logs.ps1` 状态集同步。实测：目录里放 `app.ts` + 截断的 `broken.mpe` + 一个正常 mp4，逐个 `SKIPPED_NOT_MEDIA`，批次 exit 0。
- **P2 结果对象 + 任务配置化**：`Compress-Video.ps1` 正常结束 `return` 一个 `kind="batch-summary"` 的对象（含 `success`/`failed`/`skipped`/`aborted`/`exitCode`/日志路径），`$global:FFmpegBatchExitCode` 照旧写；`Run-NightBatch.ps1` 改为读 `night-batch.json`（`-ConfigPath`，示例见 `night-batch.example.json`），支持任意任务子集与逐任务 `output`，三个 `-XxxInput` 参数保留为回退路径（显式参数优先于默认配置文件，避免旧快捷方式被静默改变）。
- **P3 小项**：`MaxHeight`/`MaxShortEdge` 在 `Compress-Video.ps1`、`Run-NightBatch.ps1`、`Benchmark-Profile.ps1` 统一改为 `[ValidateSet(0,720,1080,1440,2160)]`，删掉三处手写 `-notin` 校验；清单版本字面量集中到 `$script:ManifestSchemaVersion`（4 处）；编码进程与 ffprobe/验证进程启动后设 `BelowNormal` 优先级；11 处裸 `catch {}` 收敛为 `Write-SwallowedException`（DEBUG 事件 `swallowed-exception`，自身不会抛），仅启动阶段设置控制台编码那处保留（那时 `Write-Log` 还未定义）。
- 回归：`Test-Regression.ps1` 14/14、`Test-Media-Contract.ps1` 27 PASS/1 WARN（唯一 WARN 仍是历史状态 `SKIPPED_HDR_OR_10BIT`）、`Test-Filename-Punctuation.ps1` 11/11、`Test-Audio-Subtitles-Rotation.ps1` 5/5、`Test-Profile-Consistency.ps1`、`Test-Stall-Watchdog.ps1`、`Test-Verify-Timeout.ps1`、`Test-Probe-Timeout.ps1`、`Test-Benchmark-Stall.ps1` 全部通过。
- **重构：`Invoke-One` 拆出四个函数**（806 行 → 约 300 行）。`New-FfmpegArgs`（参数装配 + 色彩标签丢弃判定）、`Test-ExistingOutput`（续跑四态 + 可复用指标）、`Test-OutputMatchesPlan`（结构校验 + 全解码验证）、`Publish-Output`（源未变复查 → 删旧清单 → 替换/移动）。都是纯搬移，行为不变，回归 14/14 保持通过。调用方用 `Set-Variable` 回填原有 22 个指标变量，避免同时改上百处引用。
- **新增 `-Plan` 干跑**：扫描、续跑判定、探测、门禁全部照跑，到分辨率决策后早返回：每个文件记 `Status = PLANNED`（`skipReason` 为 `ENCODE_WITH_SCALE` / `ENCODE_AS_IS`），写 `plan-decision` 事件（输出尺寸、类别、缩放表达式、音轨/字幕数），不启动 ffmpeg、不建 `.partial`、不写清单。`PLANNED` 计入 `skipped` 不计失败，退出码 0，summary 带 `plan: true`；`Search-Logs.ps1` 两侧状态集与契约测试的状态字面量正则同步（图片侧本来就有 `PLANNED` 预检状态，这次一并登记）。实测：6 秒 720p 样片 `-MaxHeight 720 -Plan`，输出目录 0 文件、CSV 一行 `PLANNED`、exit 0。
- 说明：报告里第 5 个待拆函数 `Get-EncodePlan` 未抽。`-Plan` 现在直接复用 `Invoke-One` 里已经算好的决策变量早返回，不再需要独立入口；真抽出它会连带 6 个早退出口和那 22 个指标快照一起搬，收益低、风险高，等做状态文件/TUI 时再按那时的产出契约拆。

## V3.14.0 — Phase 4 基准脚本、真机照片实测与 JXL/RAW 探测（2026-12-01，视频代码无变更）

- **新增 `Benchmark-Image-Profile.ps1`（Phase 4 交付）**：把"换参数值不值"从手工跑批固化成一条命令。按 `Profile × TargetFormat × Quality × MaxLongEdge` 矩阵逐格调用真实 `Compress-Image.ps1`（格式推导、alpha 守卫、不变大不发布、完整解码验证全部生效），读回流水线自己的 CSV，再用 FFmpeg `psnr`/`ssim` 算画质（尺寸不同时先 lanczos 缩到产物尺寸），同时每 80 ms 采样 `vips.exe` 工作集取峰值。输出 CSV（逐格）+ JSON（汇总）+ Markdown（可直接贴文档）。矩阵维度接受 `-Quality 75,85` 与 `-Quality 75 85` 两种写法——pwsh `-File` 会把 "75,85" 解析成整数 7585，必须自己拆。默认跑完删掉 `run-*` 产物只留报告。踩到两个 PowerShell 坑：局部 `$rows` 会覆盖 `$script:Rows`（大小写不敏感，报 "Collection was of a fixed size"）；`[ordered]@{}` 里不能直接塞 `if` 表达式或 `List[T]`（报 "Argument types do not match"），要先算成变量 / `.ToArray()`。
- **新增 `Test-Image-Benchmark.ps1`（14 项）**：把基准报告本身当被测对象——三份报告落地、CSV 行数=格数、必需列齐全、压缩率与字节数自洽（±0.02）、每格文件数、JSON 汇总字段、Markdown 表头与变体行、FFmpeg 缺失时降级 SKIP、`-NoQualityMetric` 全 SKIP 且不写画质值、`run-*` 默认清理而报告保留。
- **新增 `docs/IMAGE-QUALITY-BENCHMARK.md`（Phase 4 产出）**：3 张 16MP 手机照片跑 10 格质量/缩放矩阵 + 3 格格式对比，含测量口径、数据表和六条结论。关键数字：Q85 默认 −75.2%（4.60 MB）、Q80 −79.9%、Q75 −82.9%；Q92 原尺寸 9.21 MB 但 PSNR 50.38 dB；WebP Q82 体积 1.85 MB（JPEG Q82 的 46%）而 PSNR 打平，代价是耗时 2.6 倍、峰值内存 3.3 倍且文字/二维码肉眼发糊；显式 PNG 74.35 MB（源的 4 倍）。另一条实测：原尺寸 16 MP 单进程峰值 46–51 MB，缩放档 69–74 MB，WebP 编码器 145 MB——现有并发内存估算对 WebP 会低估约 2 倍，已记为待办。
- **JXL 能力探测（结论：写端可用但不支持 alpha）**：`jxlsave` 对 1/3 band 正常，`--Q`、`--Q 90`、`--lossless` 都通过；`--lossless` 回读与源 **逐像素一致**（FFmpeg PSNR=∞）；**4 band 一律 `jxlsave: JxlEncoderSetBasicInfo error`、exit=1**（有损无损相同），所以将来放开 JXL 输出时，带透明源只能走 PNG 或显式拒绝，不能声称"JXL 保 alpha"。`jxlload` 自产自读正常。记入 `docs/IMAGE-FORMAT-POLICY.md` §3.1/§3.2/§4.9。
- **RAW 能力探测（结论：不实现）**：`dcrawload` 已注册且扩展名覆盖 3fr/arw/cr2/cr3/dng/nef/orf/raf/rw2 等，但本机无真实相机文件，**能否解出像素未验证**；即便能解，RAW 还要求决定去马赛克位深、色彩矩阵、白平衡与曝光补偿由谁定、落 16-bit 还是 8-bit——这些都会改像素值，和"不替用户做隐性决策"的原则冲突。建议路径是外部转 16-bit TIFF（本工具已支持作为输入）再压。
- **文档**：README 文件清单与 §9 增加基准脚本用法与九脚本 148 项；`docs/CODE-MAP.md` 文件清单、§10.5 表（新增 Benchmark 行）、项数与实现状态同步；`docs/IMAGE-COMPRESSION-PROJECT-PLAN.md` 状态行、§13 目录树、Phase 4 段改为已交付。

### 真机照片实测反馈：变大事件 + 相机标签断言（2026-12-01，视频代码无变更）

- **新增 `file-output-larger-than-source` WARN 事件（产品代码变更）**：显式 `-TargetFormat` 换格式时产物可以比源大（同格式重压有 `SKIPPED_NOT_SMALLER` 拦着，换格式则是设计允许），此前只有 CSV 的 `LargerThanSource` 布尔列和清单字段，控制台那句"已记录在事件流"其实只写在 `file-success` 的 payload 里，没法按事件名筛。现在每个比源大的产物单独写一条事件（带 `source/sourceBytes/outputBytes`），`Search-Logs.ps1 -MediaType image` 能直接捞。起因：3 张 16MP 手机 JPEG 走 `-TargetFormat PNG` 后从 18.58 MB 涨到 74.3 MB（400%），而整批退出码仍是 0，只有一处黄色提示。
- **`Test-Image-Metadata.ps1` 增加"重编码保留相机标签"（9 → 11 项）**：真机照片实测 `vipsheader -a` 的 79 个字段在重编码前后完全一致，这个行为此前没有任何断言保护——换个 `jpegsave` 参数（例如将来的 `--strip`）就会静默丢掉 Make/Model/DateTime。现在 `Add-ExifOrientation` 增加 `-WithCameraTags`，手工写一个 4 条目的 IFD0（Make `0x010F` / Model `0x0110` / Orientation `0x0112` / DateTime `0x0132`，按 tag 升序、ASCII 走数据区偏移），断言源样本带这三项、产物原样保留。踩到一个坑：`vipsheader -a` 的字符串字段带注解（`HUAWEI (HUAWEI, ASCII, 7 components, 7 bytes)`），直接 `-eq "HUAWEI"` 会假失败，新增 `Get-FieldValue` 在第一个 `" ("` 前截断后再比。
- **`Test-Image-Heif-Avif.ps1` 增加"变大事件可检索"（15 → 16 项）**：AVIF 默认落 JPEG 的用例本来就断言 `LargerThanSource=True`，现在再断言事件流里 `file-output-larger-than-source` 恰好出现 1 次（新增 `Get-EventNames` 读最新 `events-image-*.jsonl`）。
- **真机照片实测（3 张 Huawei 3456×4608 竖拍，共 18.58 MB）**：`-Profile photo` 默认 Q85 串行整批 2.7 s，落到 4.60 MB（−75.2%），PSNR 47.0 / 47.7 / 42.6 dB；Q75 3.18 MB（−82.9%，告示文字与二维码仍清晰可扫）、Q80 3.74 MB、Q88 5.90 MB、Q92 9.21 MB（PSNR 51–52 dB）、`-MaxLongEdge 2560` 1.59 MB（1920×2560）、`-MaxLongEdge 1920` 0.98 MB、WebP Q82 1.85 MB（PSNR 不输 JPEG，但文字/二维码肉眼发糊）。元数据零损失：79 个字段全等，orientation 0（无效值）→ 1。数据与结论文进 `Performance-Estimates.md` §8，README §9 加一条实测条目。
- **当时仍未做（已在本次发布补齐）**：Phase 4 的 `Benchmark-Image-Profile.ps1` 与 Phase 5 的 JXL 已在本期交付/探测完毕，见上。

## V3.13.0 — BMP 与 AVIF 输入 + alpha 推导守卫（2026-12-01，视频代码无变更）

- **BMP 作为输入格式**：`SupportedSourceFormats` 加 `BMP`并从 `DefinitelyUnsupportedFormats` 移除；`Get-ImageTargetFormat` 与 TIFF 共用同一条映射（`-TargetFormat Source` → PNG，不加 `bmpsave` 写端）。8.18.8 实测：24 位真彩 → 3 band `uchar/srgb`、8 位调色板 → 3 band `srgb`、1 位调色板 → 3 band `srgb`、32 位带 alpha → 4 band `srgb` 且报表 `HasAlpha=True`（左半 255 / 右半 64，产物 alpha 均值 159.5）、负 `biHeight` 与正 `biHeight` 存同一张图产出逐字节相同的 PNG（行序由加载器归一）。**注意实现前提**：本机读 BMP 走 `magickload`（ImageMagick 委托），既没有 `bmpload` 也没有 `bmpsave`；换 libvips 构建时若不带 ImageMagick，BMP 会在探测阶段记 `FAILED`，原因里能看到 `magickload`。
- **AVIF 作为输入格式**：`SupportedSourceFormats` 加 `AVIF`、从 `DefinitelyUnsupportedFormats` 移除；`Get-ImageTargetFormat` 给 AVIF 单独一条分支——`-TargetFormat Source` 落 **JPEG**（有损源、本流水线没有无损写端，落 PNG 会把 95 KB 撑到 387 KB 而不增加信息），显式 `-TargetFormat PNG` 时保留 alpha（4 band）。报表对"转格式后变大"照实记 `LargerThanSource=True`。
- **补上"推导目标格式"路径上的 alpha 守卫（产品代码变更）**：`-TargetFormat JPEG` 显式传入时，启动期就要求 `-AlphaBackground`；但目标格式由源推导成 JPEG（AVIF → JPEG）时这条校验不触发，`flatten` 会拿到空底色退成 libvips 默认黑底——正是工具明确拒绝的隐性决策。现在逐文件判 `FAILED`（原因"源带透明区且目标为 JPEG，但未给 -AlphaBackground"）并记事件 `file-failed-alpha-background`，不产出任何文件。实测：`alpha.avif` 默认 → exit 1 / 0 产物；加 `-AlphaBackground "255 255 255"` → `SUCCESS`。
- **HEIC 判定为构建阻断（推翻了早先"HEIC 只读"的假设）**：本机 `bin` 只有 `libaom.dll`，没有 HEVC 解码插件 `libde265`。用 libheif 官方 `examples/example.heic`（1280×854）实测：`vipsheader` 能读头，`vips copy` 解码即报 `Support for this compression format has not been built in: HEVC (a suitable decoder plugin is libde265)`、exit 1；`vips magickload` 报 `NoDecodeDelegateForThisImageFormat`。所以 HEIC 不放开、继续按 `SKIPPED_UNSUPPORTED_FORMAT` 拒绝（不送引擎、不产半成品），证据写进 `docs/IMAGE-FORMAT-POLICY.md` §3.1。
- **新增 `Test-Image-Heif-Avif.ps1`**（15 项断言，4 组用例）：AVIF 默认落 JPEG（状态、目标格式、产物名、3 band srgb、`LargerThanSource=True`、exit 0）、带 alpha（不给底色 `FAILED` + 原因含 `AlphaBackground` + 0 产物 + exit 1；给白底 `SUCCESS`；显式 PNG 4 band 保 alpha）、HEIC/HEIF 容器（`ftyp heic`/`heif` 均 `SKIPPED_UNSUPPORTED_FORMAT`、0 产物、exit 0）、PNG 内容伪装 `.avif` → `SKIPPED_FORMAT_MISMATCH`。首轮 10 项里 1 项因 `$rgba` 在 `-Alpha` 未传时未定义（StrictMode 抛错），补 `$rgba = $null` 后 15/15 全绿。AVIF 样本用 `heifsave --compression av1 --Q 60` 现场合成，构建没有 AV1 编码器时用例记 SKIP 而不是假通过。
- **新增 `Test-Image-Bmp.ps1`**（17 项断言，3 组用例）：单页落 PNG（5 个样本全 `SUCCESS`、`TargetFormat` 全 `PNG`、5 个 `.png` 产物、不回写 `.bmp`、top-down 与 bottom-up 产物 SHA-256 相同、24 位 3 band srgb、1 位展开 3 band、32 位 4 band + `HasAlpha`、alpha 均值 159.5、exit 0）、显式目标格式（不给底色 exit 1 且 0 产物 + 输出含 `-AlphaBackground`、给白底 `SUCCESS` 且 JPEG 3 band srgb）、扩展名与魔数（`upper.BMP` → `upper.png`、BMP 扩展名装 JPEG 内容 → `SKIPPED_FORMAT_MISMATCH`）。首轮 15 PASS / 1 FAIL，成因是测试里局部变量 `$band` 与 `[int]$Band` 参数同名（PowerShell 大小写不敏感）导致路径被写进整型参数，改名 `$bandFile` 后 17/17 全绿。
- **`Test-Image-Regression.ps1` 的不支持格式样本再从 BMP 换成 PSD**：BMP 升级为支持输入后 `scan.bmp` 的 `SKIPPED_UNSUPPORTED_FORMAT` 断言失效；改用只有魔数 `8BPS` 的最小 PSD 文件（256 字节，version=1），继续覆盖"认识但不支持"这条路径。回归仍是 12 组 / 35 项全绿。
- **文档同步**：README 文件清单与 §9 增加 BMP 段落（位深矩阵、alpha、行序、`magickload` 依赖）与七个回归脚本入口（合计 116 项）；`docs/CODE-MAP.md` §10.2/§10.5/§10.7 同步；`docs/IMAGE-COMPRESSION-PROJECT-PLAN.md` §4.1 矩阵 BMP 改"支持输入"、§13 目录树与 Phase 5 段标为已交付。
## V3.12.0 — 图片完整性开关 + TIFF 输入 + 回归脚本六件套（2026-12-01，视频代码无变更）

- **新增 `-RequireCompleteFile`（默认关，产品代码变更）**：编码前检查源文件的结构完整性——只读文件尾部（最多 64 KB）找结束标记：JPEG `FF D9`、PNG `IEND`、WebP 的 RIFF 声明长度必须与实际一致、GIF `0x3B`；缺失即判 `FAILED`（原因写明"文件被截断"）、不产出、计入退出码 1。起因是 `Test-Image-Format-Safety.ps1` 实测发现：截断到 60% 的 JPEG 会被 libvips 容错解码（缺的区域补灰），产物还能通过 `--vips-fatal avg` 完整解码验证，归档里就会静默出现"能读但下半截是灰的"图。默认保持关闭是为了不改变既有归档行为；做归档建议常开。已实测：`trunc.jpg`/`trunc.png` 判 `FAILED` 且无产物，EOI 之后追加 300 字节垃圾的 `tail.jpg` 仍 `SUCCESS`，`-MaxWorkers 2` 下行为与串行一致（检查在父进程预检阶段完成，分片不受影响）。新增 5 项断言（`Test-Image-Format-Safety.ps1` 11 → 16 项）。
- **新增 TIFF 输入支持（Phase 5 首个格式，产品代码变更）**：`SupportedSourceFormats` 加入 `TIFF`；`Get-ImageTargetFormat` 改为先在 `-TargetFormat` 非 `Source` 时直接返回显式值，只有 `Source` + TIFF 才映射到 `PNG`——不做 `tiffsave`，PNG 无损且能保 alpha，也避免为第二个写端再验一遍契约。8.18.8 实测（6 个现场合成样本，`-Profile photo`）：8 位 RGB → `uchar/srgb`、灰度 → 1 band `b-w`、带 alpha → 4 band `srgb` 且报表 `HasAlpha=True`、16 位 → `ushort/rgb16`（位深未截断，8.18.8 的 `pngsave` 在 TIFF 路径下确实写得出 16 位 PNG）、CMYK → 3 band `srgb`（`pngsave` 不收 CMYK，libvips 自动转，已记入 README 已知限制）、两页 TIFF → `SKIPPED_ANIMATED_OR_MULTIPAGE` 且 0 产物。显式 `-TargetFormat JPEG` 仍走原有的"带透明必须给 `-AlphaBackground`"硬规则（不给我 → exit 1、无产物；给 `"255 255 255"` → `SUCCESS`、3 band `srgb`）。
- **新增 `Test-Image-Tiff.ps1`**（21 项断言）：4 组用例——单页落 PNG（5 个 TIFF 全 `SUCCESS`、`TargetFormat` 全为 `PNG`、产物 5 个且全是 `.png`、不产 `.tif`、逐个校验位深/通道/interpretation）、多页跳过（状态 + 原因含 `n-pages`、不出首页、exit 0）、显式目标格式（不给底色 → exit 1 且 0 产物、输出含 `-AlphaBackground` 提示、给白底 → `SUCCESS` 且 JPEG 3 band `srgb`）、扩展名与魔数（`upper.TIFF` 大写扩展 `SUCCESS` 且落 `upper.png`、TIFF 扩展名装 JPEG 内容 → `SKIPPED_FORMAT_MISMATCH`）。首轮 15 PASS / 6 FAIL，唯一成因是 `Get-HeaderFields` 用 `^(\d+)x` 匹配 `vipsheader` 输出，而带路径调用时会打 `C:/dir/a.png: 640x480 uchar, ...` 前缀，改 `^.*?(\d+)x` 后 21/21 全绿。
- **`Test-Image-Regression.ps1` 的"不支持格式"样本从 TIFF 换成 BMP**：TIFF 升级为支持输入后，原来的 `scan.tif = SKIPPED_UNSUPPORTED_FORMAT` 与"scan.tif 无输出"两条断言必然冲突。本机 libvips 构建没有 `bmpsave`，改为手写 24 位 BMP 文件头（`BM` + BITMAPINFOHEADER + 像素行按 4 字节对齐），仍然覆盖"认识但不支持"这条路径。回归仍是 12 组 / 35 项全绿。
- **新增 `Test-Image-Metadata.ps1`**（9 项断言）：灰度 JPEG 输出仍是 1 band `b-w`（不被悄悄转 RGB）；CMYK JPEG 输出仍是 4 band `cmyk`——当前策略不自动转 sRGB，这条已写进 README 已知限制；带 alpha 的 PNG 输出 4 band `srgb` 且报表 `HasAlpha=True`；EXIF 方向用"手工往 SOI 后插 APP1/Exif 段"构造（libvips 命令行没有写 EXIF 的入口），Orientation=6 的 640×480 源被 autorot 摆成 480×640，报表记 `Orientation=6`，产物 orientation 归一为 1。不覆盖 ICC/XMP/IPTC 与 16-bit：本机 8.18.8 的 `pngsave` 会把 ushort 写成 uchar，造不出 16-bit PNG 样本。
- **新增 `Test-Image-Timeout.ps1`**（8 项断言）：用 .NET Framework 的 `csc.exe` 现编两个小 exe 冒充 libvips——`vips.exe` 除 `--version` 外一律睡 10 分钟，`vipsheader.exe` 打印一组合法头字段让预检通过。断言两个文件各自按 `-FileTimeoutSeconds 3` 超时、状态 `FAILED`、原因含"超时"（实测文案是"保存超时（3 秒），已终止进程"）、批次不中断、0 产物、无 `.partial`/`.tmp` 残留、无孤儿 vips 进程、总耗时 7.4 秒（不是默认 600 秒）。
- **新增 `Test-Image-Regression.ps1`**（约 590 行，`#Requires -Version 7.0`，UTF-8 BOM + CRLF）：把 `docs/CODE-MAP.md` §10.7 的手工验证矩阵固化成 12 组、35 项断言的可重跑用例，全部使用现场合成的样本（`gaussnoise` + `bandjoin`），不依赖 FFmpeg、不碰视频侧。覆盖：批量与报表（产物/清单 6 件、summary 计数、`OutputBytes<SourceBytes` + `FULL_DECODE`）、幂等续跑（全 `SKIPPED_EXISTS` 且产物字节不变）、源指纹（只改 mtime 仍复用；同长度中段改字节判 `SKIPPED_STALE_EXISTING` 且 exit 1）、既有产物三态（删清单 `UNTRACKED`、截断产物 `INVALID`、exit 1）、graphics 直通（`SKIPPED_POLICY_PASSTHROUGH`、0 产物、exit 0）、格式门禁（`scan.bmp` → `UNSUPPORTED`、内容与扩展名不符 → `FORMAT_MISMATCH`、正常 jpg/png 处理）、输出碰撞（`same.jpg`+`same.png` 同转 PNG → 整批拒绝且无产物）、空目录 exit 2 与 `-WhatIf` 不产图片、透明 PNG 转 JPEG（不给 `-AlphaBackground` 拒绝、给了成功且 `bands=3`）、`-MaxLongEdge 800`（2400×1600 → 800×533，600×400 不放大）、验证等级（`-NoDecodeVerify` → CSV `STRUCTURE_ONLY`、`-VerifyExistingDecode` 后升 `FULL_DECODE`）、并发一致性（串行 vs `-MaxWorkers 2` 产物 SHA-256 相同、CSV 行序 c1..c4、`effectiveWorkers>=2`、worker console 日志落盘）。
- **首轮实跑 18 PASS / 12 FAIL，四处成因已修**：① `Invoke-Compress` 在 `Dispose()` 之后读 `$process.ExitCode`，拿到的全是空值（约 7 条退出码断言假失败）——改为 Dispose 前取；② `pngsave` 不接受 `[interpretation=srgb]`（`no property named 'interpretation'`），生成带 alpha 的 PNG 改为 `bandjoin_const` → `colourspace ... srgb` → `copy` 不带上限属性；③ `-WhatIf` 会照常建 `_logs` 并写日志/CSV，断言从"0 个文件"改成"0 个图片产物 + 0 个非日志文件"；④ 噪声 PNG 在 compression 6 下可能压不小，`really.png` 的期望从 `SUCCESS` 放宽为 `SUCCESS` / `SKIPPED_NOT_SMALLER`（这条管线本来就允许"不变大才发布"）。修后 35 项全 PASS、exit 0，临时工作目录成功即删。
- **新增 `Test-Image-Format-Safety.ps1`**（11 项断言）：动画 GIF、动画 WebP、APNG 一律记 `SKIPPED_ANIMATED_OR_MULTIPAGE` 且不产任何图片（APNG 用"往正常 PNG 的 IHDR 后注入带正确 CRC 的 acTL 块"构造——8.18.8 的 `pngsave --page-height` 只会存成一张高图，不写 acTL）；零字节 `.jpg` 判 `FAILED`（魔数不符）且不落产物；截断到 60% 的 JPEG 不写死状态，只要求"SUCCESS 必有产物、FAILED 必无产物"（实测 libvips 容错解码成 SUCCESS）；尾部追加 512 字节垃圾的 JPEG 仍 `SUCCESS` + `FULL_DECODE`；JPEG 内容命名为 `.webp`、GIF 内容命名为 `.png` 均判 `SKIPPED_FORMAT_MISMATCH`、0 产物、exit 0。
- **新增 `Test-Image-Filename.ps1`**（10 项断言）：`测试 图片[1].jpg`、`全角（括号）· 副本.jpg`、`图片 100%.jpg`、`UPPER.JPG`、`照片 2026\子目录\图 2 (副本).jpg` 全部 `SUCCESS`、产物基名不变形、清单齐备、嵌套中文目录结构保留、`UPPER.JPG` 落成 `UPPER.jpg` 且无大写扩展名产物；用全角句号代替点号的 `全角（括号）。jpg`（`[IO.Path]::GetExtension` 返回空）不进候选、CSV 0 行、0 产物、exit 2（无候选，不是失败）；再跑一次全部 `SKIPPED_EXISTS` 且产物 SHA-256 不变。
- **写脚本时踩到的两个坑**：① `Set-StrictMode -Version Latest` 下对空数组取 `.Name` 会抛"属性不存在"（格式安全用例的 0 产物断言因此假失败），改为先判 Count 再拼名字；② 文件名用例最初复用同一 `src`，`*全角*` 把合法的 `全角（括号）· 副本.jpg` 也统计进去导致假失败，改为给伪扩展名用例独立的输入目录。静态契约由 `Test-Media-Contract.ps1` 把关。
- **文档同步**：README 文件清单与 §9 增加六个回归脚本的入口与用法、`-RequireCompleteFile` 段落、TIFF 作为输入格式的说明与已知限制条目（CMYK TIFF 会自动转 sRGB、多页整份跳过）；`docs/CODE-MAP.md` §10.5 测试地图把六个脚本标为"已交付"并写明边界（合计 99 项）、§10.7 手工矩阵的不支持格式样本改为 `scan.bmp`；`docs/IMAGE-COMPRESSION-PROJECT-PLAN.md` §3 状态行、§4.1 格式矩阵（TIFF 改为"支持输入"）、§13 目录树与 Phase 5 段同步为"TIFF 已交付"。仍未做：`Benchmark-Image-Profile.ps1`（Phase 4）、Phase 5 其余格式（BMP/HEIC/AVIF/RAW）、ICC/XMP 保真。

## V3.11.0 — 图片子系统：Phase 2 清单与五态续跑 + Phase 3 检索扩展与契约校验 + 受限并发（2026-12-01，视频代码无变更）

- **新增 `-MaxWorkers`：进程级并发，默认 1 保持不变（严格串行）**。`Compress-Image.ps1` 1527 → 约 1870 行。父进程照旧扫描/探测/预检，然后把"真正要处理"的条目写成 `jobs-image-<runId>.json`，起 N 个 `pwsh -File Compress-Image.ps1 -WorkerJobsFile ... -WorkerIndex i -WorkerCount n -WorkerResultFile ... -RunIdOverride <runId>-w<i>` 子进程，各自只处理 `(序号-1) % N -eq i` 的切片，回写 `worker-image-<runId>-w<i>.json`；父进程合并行、按原始顺序写权威 CSV/summary 并算退出码。子进程不写 CSV/summary（否则 `Search-Logs` 会把同一文件统计两遍）。
- **三层限流，任一层生效都记事件**：CPU 上限 `min(8, 逻辑核 - 1)`（`workers-cpu-capped`）；内存上限按"本批最大一张图 宽×高×通道×位深×8 + 96 MB"估单 worker 峰值，只允许吃掉空闲物理内存的 45%（`workers-memory-capped`，读不到空闲内存时记 `workers-memory-unknown` 并只按 CPU 上限走）；并发数不超过候选张数。实测在 16 逻辑核、9.78 GB 空闲的机器上 `-MaxWorkers 16` 被削到 8（CPU）再削到 6（内存），summary 与事件都写明原因。
- **worker 的隔离与降噪**：每个 worker 只给 libvips 1 个线程（Phase 0 实测单图多线程无收益，只会同时抬高峰值内存）、进程优先级 `BelowNormal`、`CreateNoWindow`，stdout/stderr 落到 `worker-image-<runId>-w<i>.console.log`；worker 不扫描目录、不重新探测、**不抢输出根互斥量**（父进程整批期间持锁，子进程去抢必然失败，会把整批误判成 `SKIPPED_LOCKED`）。worker 自己的文本日志/事件仍按 `batch-image-<runId>-w<i>.log` / `events-image-<runId>-w<i>.jsonl` 命名，`Search-Logs.ps1 -MediaType image` 能正常检索。
- **并发下的失败语义不放宽**：worker 崩溃或被杀时，它那片没回传的行按 `FAILED` 记账（原因指向对应的 `.console.log`），不再连带其它 worker 的行；父进程被 Ctrl+C 或被杀时，worker 在下一个文件前发现父 PID 消失会自行 `exit 1`，不留孤儿进程继续写输出根；父进程 `finally` 里对仍存活的子进程 `Kill($true)`。
- **实机矩阵**：8 张 24MP 图串行 4.4 s、4 进程 3.3 s（含固定启动开销约 1.2 s），产物与串行**逐字节相同**（8/8 SHA-256 一致）、CSV 行序与串行一致；两个来源根 + `-InputName` 并发时各自落 `A\`/`B\` 子目录、文件被分到不同 worker 也不串；`-MaxWorkers` 与 `-WhatIf`、`-Overwrite`、五态续跑、`-NoDecodeVerify`/`-VerifyExistingDecode` 组合均按原语义；并发期间再用另一实例跑同一输出根仍整批 `SKIPPED_LOCKED`（exit 0）；强杀一个 worker → 12 行里 4 行 FAILED、exit 1；强杀父进程 → 6 s 后无残留 worker。
- **`Test-Media-Contract.ps1` 从 21 项扩到 28 项**：新增 7 条并发契约（`-MaxWorkers` 默认串行、6 个 worker 内部参数齐全、CPU 硬上限、内存折算、`BelowNormal` + `--vips-concurrency`、worker 不抢互斥量、父进程消失自停）。当前 PASS 27 / WARN 1（历史状态 `SKIPPED_HDR_OR_10BIT`）/ FAIL 0，pwsh 7 与 Windows PowerShell 5.1 都是 exit 0。
- **修掉契约脚本在 5.1 上的一个真缺陷**：读 `image-profiles.json` 用的是 `Get-Content -Raw` 且未指定编码——该文件有意不带 BOM，5.1 会按 ANSI 解码，中文 `note` 变乱码后 `ConvertFrom-Json` 直接抛 `ArgumentException`（7 默认 UTF-8，所以只在 5.1 暴露）。现显式 `-Encoding UTF8`。

- **Phase 2 完成：`Compress-Image.ps1` 加清单与五态续跑**（1130 → 约 1520 行）。每个产物旁写 `<产物名>.image-batch.json`：`schemaVersion=1`、`imagePolicyVersion`、`policySignature`、profile、`source{fullPath,length,lastWriteTimeUtc,sha256}`、`output{fileName,length,width,height,format,bandFormat,hasAlpha,pages}`、`verification{structureVerified,fullDecodeVerified,fullDecodeVerifiedAt,decodeVerifySkipped}`、`tool{vipsVersion,vipsPath}`、`runId`、`createdAt`。先写 `.tmp` 再 `Move`，半截清单不会留在归档里。
- **状态枚举从 8 个扩到 12 个**：新增 `SKIPPED_UNTRACKED_EXISTING`（有产物没清单）、`SKIPPED_STALE_EXISTING`（源或策略变了）、`SKIPPED_INVALID_EXISTING`（既有产物结构/解码不过）、`SKIPPED_LOCKED`（输出根被另一个实例占用）。新增 `$script:NeedsAttentionStatuses`（`FAILED` + 三种 EXISTING）决定退出码 1；`SUCCESS`、各类明确跳过与 `SKIPPED_LOCKED` 都是 0。
- **加上"策略签名"而不是逐字段比对**：`policySignature` 是对"会改变产物字节"的决策（`imagePolicyVersion`/profile/targetFormat/quality/maxLongEdge/alphaBackground/keep/vipsVersion）做规范串 SHA-256。改 `image-profiles.json`、改 `-Quality`、换 libvips 版本都会让旧产物变 `SKIPPED_STALE_EXISTING`，而不是悄悄复用旧参数压出来的文件。
- **源指纹分两级**：大小不等直接 stale；大小相等但 mtime 变了才去算 SHA-256——复制、touch、同步工具改时间戳不会触发白压。已验证：只改 mtime 仍判 `SKIPPED_EXISTS`；把源文件中间一个字节取反（长度不变）判 `SKIPPED_STALE_EXISTING`。
- **完整解码验证落在发布前**：产物先以 `.partial` 存在，结构回读 + 源指纹复核之后，用 `vips --vips-fatal avg` 整幅解码一遍，通过才 rename 成正式文件——归档里不会出现"能读头、解不动"的图。`-NoDecodeVerify` 时清单记 `STRUCTURE_ONLY`（续跑不会把它当已验证）。
- **`-VerifyExistingDecode` 的语义在实现中修正**：最初写成"只对 STRUCTURE_ONLY 的复用产物补做解码"，实测发现它挡不住"字节数没变但内容被就地改坏"的产物（清单记过 FULL_DECODE 就直接跳过）。现在是对**本次复用的每个产物**强制重做一次完整解码，失败判 `SKIPPED_INVALID_EXISTING`，通过则刷新清单时间戳。用同长度写零破坏产物的样本验证过：加开关判 INVALID，不加开关判 EXISTS 复用。
- **输出根互斥量修正**：原实现在 `Global\` 抢不到时会降级到 `Local\` 并抢到，等于锁形同虚设（实测另一进程占着 Global 时仍然处理了整批）。现在只有"创建 Global 对象本身失败"才降级 `Local\`，创建成功但 `WaitOne` 拿不到就判 `SKIPPED_LOCKED`，整批不处理、退出码 0。
- **报表**：新增 `_logs\report-image-<runId>.csv`（23 列，UTF-8 BOM，逐文件追加）与 `_logs\summary-image-<runId>.json`（含 `statusBreakdown`、`validationBreakdown`）。CSV 的 `ValidationLevel`、`SourceSha256`、`Manifest`、`ElapsedSeconds`、`LargerThanSource` 让"哪一行是续跑复用、哪一行真压过"可以事后核对。
- **Phase 3 完成：`Search-Logs.ps1` 加 `-MediaType all/video/image`**。按文件名里的 `-image-` 标记分流（`events-image-*`/`report-image-*`/`batch-image-*`/`summary-image-*` 归图片，其余归视频，历史日志不带标记一律按视频）。三处硬编码全部改为按媒体分流：状态白名单（图片独有 `SKIPPED_ANIMATED_OR_MULTIPAGE`/`SKIPPED_FORMAT_MISMATCH`/`SKIPPED_POLICY_PASSTHROUGH`/`SKIPPED_NOT_SMALLER`）、profile 白名单（图片 `photo/graphics`，选具体媒体时收窄）、CSV 行模板（视频按 codec/码率/速度拼 `Details`，图片按目标格式/尺寸/验证等级拼）。`-IncludeFFmpegLogs` 顺带覆盖 `*.vips.log`（`RecordType=VipsDiagnostic`）。顺带修掉视频模板引用了 CSV 里不存在的 `RatioBasis` 列（实际列名是 `SourceBitrateBasis`）。
- **Phase 3 完成：新增 `Test-Media-Contract.ps1`**（约 350 行，5.1 与 7 均可运行，不调用 ffmpeg/libvips，秒级）。用 AST 静态读取两份压缩脚本与 `Search-Logs.ps1`，断言 28 项契约：四个日志文件名的一致性、状态字面量 ⊆ 检索白名单、白名单无陈旧条目（WARN）、两条流水线的"需处理"集合一致、`-ExitWithCode`/空候选 2、清单后缀不冲突（`.image-batch.json` vs `.ffmpeg-batch.json`）、报告列覆盖检索所需列、`-Profile` 与 `image-profiles.json` 及检索白名单三方一致、并发参数与限流（见本节顶部）。
- **不变项**：`Compress-Video.ps1`、`Benchmark-Profile.ps1`、`Run-NightBatch.ps1`、`profiles.json`、全部视频测试与 `VERSION.txt` 均未改动；`kitVersion=3.8`、编码参数、视频报表字段与退出码语义不变。`Search-Logs.ps1` 的视频侧检索行为不变（不带 `-MediaType` 时默认 `all`，视频记录只是多一列 `Media`）。


### 上一轮（已推送）：方案定稿 + Phase 0 引擎验证 + Phase 1 核心流水线

- **新增 `docs/IMAGE-COMPRESSION-PROJECT-PLAN.md`**：图片压缩子系统的实施规格（独立 `Compress-Image.ps1`、libvips 8.18.8、静态 JPEG/PNG/WebP、photo/graphics 两档、五态续跑、独立 `imagePolicyVersion`）。**当时**文档标注"尚未实施"、仓库内无图片脚本；这两个状态已由本节的 Phase 0/Phase 1 条目取代。
- **方案按 V3.10.1 基线复核**：初稿基于 V3.9.0 快照（1435 行主脚本），会漏掉 V3.10 的碰撞预检、验证等级、三段超时与 Benchmark 看门狗。修订点共 16 项，逐条记在方案 §0，其中会直接导致实现错误的几条：`jpegsave` 保存前自动转 RGB/Mono/CMYK 会**静默丢 alpha**（必须显式 `flatten`）；`VIPS_CONCURRENCY` 环境变量不存在（实际是 `--vips-concurrency` 与 `VIPS_MAX_THREADS`）；`pngsave` 没有 `lossless` 参数；`vips avg` 读全图不等于解码错误会让进程失败（要配 `--vips-fatal`）；显式 `-TargetFormat` 与"不变大才发布"的规则冲突。
- **版本事实更正**：libvips v8.19.0 已于 2026-11-30 11:41 UTC 转为正式版，初稿"8.18.8 是最新稳定版"当天即失效。方案改为锁定 8.18.8（发布不到 12 小时的正式版不进锁），并写清升级条件与复核入口，不再写"最新稳定版"这类会过期的断言。
- **`docs/PROJECT-PLAN.md`**：改为"媒体归档压缩"的双流水线边界（新增 §10 架构约束），补图片路线图与文档职责；同时修正表头遗留的"当前版本 V3.9.0"（代码早已是 V3.10.1）。
- **`docs/CODE-MAP.md`**：新增 §10 图片目标代码地图（分区、函数边界、与视频的一致项/差异项、`Search-Logs.ps1` 三处硬编码触点、测试地图、红线），§1–§9 视频内容不动。
- **`docs/REVIEW-HISTORY.md`**：新增 §8，记录本轮对第三方方案包的复核结论与处理。
- **`README.md`**：目录补两份文档；已知限制当时写"本版本不含图片压缩"，避免用户误以为主脚本能顺带处理图片（Phase 1 后该条已改写为"图片子系统只到 Phase 1"，并新增 §9 使用说明）。
- **Phase 0 完成：新增 `Test-Image-Environment.ps1`**（约 550 行，UTF-8 BOM、5.1 与 7 均可运行、无第三方依赖）。对指定 libvips 构建实测 29 项契约：两工具同目录与版本一致、必需 loader/saver、`jpegsave` 丢 alpha、`flatten`、`keep=all/none/默认`、`copy` 的 `keep` 语法、`autorot` 1–8、`n-pages` 三态、APNG 可见性、截断文件在两种模式下的退出码、尾随垃圾不误杀、CMYK、16-bit、线程/进程并发与峰值内存。退出码 0/1，可直接作为换版本时的门禁。
- **新增 `docs/IMAGE-FORMAT-POLICY.md`**：Phase 0 能力矩阵与实测证据（格式 × loader/saver、逐条契约的期望/实测/判定、未验证清单、复现命令）。
- **实测改写了方案的两处断言**：`autorot` 不是"移除 orientation 标签"而是**归一到 1**（验证要断言"值为 1"）；`vips copy` **不接受** `--keep`，只能写进输出名 `out.jpg[keep=all,Q=90]`，方案 §7.3 的示例原本是错的。
- **实测新增三条实现约束**：① **APNG 对 libvips 不可见**（源有 `acTL`、`n-pages` 报 not found、转存后动画静默消失且 exit=0），必须自己扫 `acTL` 拦截；② `--vips-fatal` 的失败退出码是崩溃码 `0xC0000409`，判定只能写"≠0"；③ `--vips-concurrency` 对单图耗时无收益（1 vs 8 线程 475/477 ms），4 进程并行 2.81x，并发模型改为进程级 + 每进程单线程。
- **构建能力澄清**：该 `x64-all` 构建能写 AVIF/JXL，但**写 HEIC 直接 `Unsupported compression`**；HEIC 只能读。首版输出能力表已据此标注，不留 TODO。
- **Phase 1 完成：新增 `Compress-Image.ps1`**（约 1130 行，pwsh 7、UTF-8 BOM、CRLF）。首版图片流水线：参数校验 → 扫描（扩展名只做初筛，格式靠文件头魔数确认）→ 输出映射 → **编码前全批次碰撞预检** → 动画/格式拒绝 → 多段 libvips 调用 → 回读验证 → 原子发布。状态沿用视频侧风格并扩到 8 个：`SUCCESS`/`SKIPPED_EXISTS`/`SKIPPED_UNSUPPORTED_FORMAT`/`SKIPPED_ANIMATED_OR_MULTIPAGE`/`SKIPPED_FORMAT_MISMATCH`/`SKIPPED_POLICY_PASSTHROUGH`/`SKIPPED_NOT_SMALLER`/`FAILED`；退出码 `0/1/2`（2=没找到输入图片），默认写 `$global:ImageBatchExitCode`，`-ExitWithCode` 才真 `exit`。
- **新增 `image-profiles.json`**：photo（JPEG Q85 / PNG compression 6 / WebP Q82 effort4）与 graphics（JPEG 直通 / PNG compression 9 / WebP lossless effort6 exact）两档。与视频侧 `profiles.json` 的性质**故意不同**——这是图片侧唯一运行时真值，脚本每次启动直接读它，改 JSON 立即生效；方案 §7.2 的"两处副本靠测试同步"在图片侧不适用。
- **把 Phase 0 的四条实测结论落成代码约束**：① 目标 JPEG 且有 alpha 时先 `flatten`（否则 libvips 静默丢 alpha），底色必须由 `-AlphaBackground` 显式给出，`-TargetFormat JPEG` 却不给底色时**启动即抛错**，不替用户决定白底还是黑底；② APNG 自己扫 `acTL` 拦下（libvips 看不见这个块，转存会丢帧且 exit=0），GIF 走 `n-pages`；③ 保存器选项用 `--option` 形式，不用 `vips copy --keep`；④ 位深/容器格式分开判定（`vipsheader -f format` 返回 GObject 枚举文本，`-a` 才是 `uchar`/`ushort`）。
- **体积规则分两类**：同格式重压缩时产物不比源小就不发布（`SKIPPED_NOT_SMALLER`，源文件保留）；显式 `-TargetFormat` 换格式豁免该规则并在事件里记 `LargerThanSource`。`graphics` 档的 JPEG 直通记 `SKIPPED_POLICY_PASSTHROUGH`，不产出任何文件。
- **一次 `vipsheader -a` 拿全部字段**：`-a` 对 blob 字段只输出"3144 bytes of binary data"，不会把 ICC 内容倒进日志；逐字段 `-f` 需要 6–7 次进程启动，在批量场景下是纯浪费。
- **Phase 1 时明确不做**（当时留给 Phase 2/3）：manifest 与 `imagePolicyVersion` 落盘、五态续跑、源 SHA-256 指纹复用、`--vips-fatal` 完整解码验证、CSV/summary 报表、`Search-Logs.ps1 -MediaType` 扩展、`Test-Media-Contract.ps1`、进程级 `-MaxWorkers` 并发。其中除并发外，其余已由本节顶部的 Phase 2/3 条目完成。
- **Phase 1 实机验证**（Windows 11 + pwsh 7.6.4 + libvips 8.18.8）：单文件、单目录、多目录、`-Recursive`、目标撞车整批拒绝、`-InputName` 分层、`-WhatIf`、`SKIPPED_EXISTS` 与 `-Overwrite`、空目录 exit 2、透明 PNG 转 JPEG 的底色强制、`-MaxLongEdge`、graphics 三格式、ICC/EXIF 保留、`-FileTimeoutSeconds` 超时终止且不留半成品，全部按预期。典型结果：738 KB 的 Q95 照片 → 178 KB（75.9%）；EXIF orientation=6 的 1200×800 → 800×1200 且 orientation 归一为 1；注入的 3144 字节 ICC 在产物里仍为 3144 字节。
- **一致性复核修正（同日）**：① **"认识但不支持"被报成"已损坏"** —— `.psd/.svg/.tga` 因无魔数被判 `FAILED`，`.pdf/.dng` 则把 ghostscript/dcraw 的报错写进 Reason。现在 `Get-MagicFormat` 增加 PSD（`8BPS`）、SVG（文本嗅探 `<svg`）、TGA（尾部 `TRUEVISION-XFILE`）识别，并新增"明确不支持"前置门禁（BMP/HEIC/AVIF/JXL/PDF/PSD/SVG/TGA 与 RAW 扩展名），统一 `SKIPPED_UNSUPPORTED_FORMAT` 且不启动 libvips；只有本来会处理的 10 个有魔数扩展名读不出文件头才记 `FAILED`。② 文档补齐三处实现细节：`-VipsPath` 的查找顺序（`-VipsPath` → `VIPS_HOME` → PATH）、省略 `-OutputPath` 时落到输入根同级的 `encoded-images`、`-Quality` 只覆盖 JPEG/WebP 的 Q（PNG 只有 `compression`）。③ 明确 `graphics` 的 JPEG 直通只在"无旋转、无缩放、无需合成底色"时生效，否则正常重编码。④ 修正方案 §9 的退出码描述：参数/依赖/路径错误是抛错（退出码 1），`2` 仅表示候选为 0。
- **不变项**：`Compress-Video.ps1`、`Benchmark-Profile.ps1`、`Run-NightBatch.ps1`、`Search-Logs.ps1`、`profiles.json`、全部视频测试与 `VERSION.txt` 均未改动；`kitVersion=3.8`、编码参数、报表字段、退出码语义不变。不需要重压任何已验证输出。图片侧只新增文件，不触碰任何既有脚本与清单。

## V3.10.1 — 质量口径分列与 Profile 一致性

- **AMF 报表字段（P3-8）**：CSV 新增 `RateControl`、`QualityTarget`、`QpI`、`QpP`。x265 行是 `RateControl=CRF`、`QualityTarget` 等于 CRF 值、`QpI/QpP` 为空；AMF 行是 `RateControl=CQP`、`QualityTarget` 等于 QP 基准、`QpI/QpP` 是实际传给 `-qp_i`/`-qp_p` 的值（`Min(51,CRF)` 与 `Min(51,CRF+2)`）。`CRF` 列保留为兼容列，语义收窄为"质量目标参数"，不再暗示 AMF 的 QP 与 x265 的 CRF 可比。
- **日志与汇总同步**：AMF 下 `batch-start` 写 `QP(目标)=`、`file-start` 写 `QP=`，不再写 `CRF=`；事件 `file-start`/`benchmark-profile-start`/`benchmark-profile-success` 带 `rateControl`/`qualityTarget`/`qpI`/`qpP`；summary 增 `rateControl`、`qualityTarget`。Benchmark CSV 同样新增四列，终端摘要改为显示 `RateControl/QualityTarget/QpI/QpP`。
- **Profile 一致性测试（P3-7）**：新增 `Test-Profile-Consistency.ps1`，用 AST 静态提取主脚本 `$script:Profiles` 与 `Benchmark-Profile.ps1` 的 `$profiles`，与 `profiles.json` 三方比对 profile 集合、CRF、x265 参数、描述，并校验两处 `-Profile` 的 ValidateSet 与表键一致。约 1 秒、不需要 FFmpeg；故意改坏 `profiles.json` 验证过它会以 exit 1 失败。`Test-Regression.ps1` 扩到 14 步（新增 AMF 质量口径、Profile 一致性两步）。
- **仍不拆文件**：保留"单主脚本 + 旁路工具 + sidecar"结构，两处 Profile 定义靠测试保持同步，而不是抽公共模块——共享模块会让每个脚本都不能单独拷走使用。
- **不变项**：编码参数、CRF/preset 取值、x265 pools/threads、AMF QP 计算、清单字段与 `kitVersion=3.8`、续跑口径、验证等级判定均未改动。

## V3.10.0 — 归档完整性收口（输出碰撞、验证等级、探测超时、基准看门狗）

- **输出路径碰撞预检（P1）**：`demo.mp4` 与 `demo。mp4`（中文输入法全角句点）都会解析成 `demo`，都映射到 `demo.hevc.mp4`。此前第二个文件要么在已有目标后失败，要么在 `-Overwrite` 下把第一个输出覆盖掉，而两行记录都可能是 SUCCESS。现在抽出 `Get-OutputTarget` 作为唯一的输出路径推导入口，批次扫描后、编码前用 `OrdinalIgnoreCase` 做全批次冲突预检（`Assert-NoOutputCollision`）：发现冲突即写 `output-path-collision` 事件并终止整批，**不自动改名、`-Overwrite` 也不放行**。输出目录与输入目录保持 1:1 镜像。
- **清单验证等级（P1）**：新清单写入 `validationVersion`/`structureVerified`/`fullDecodeVerified`/`fullDecodeVerifiedAt`/`decodeVerifySkipped`，CSV 增 `ValidationLevel` 列（`FULL_DECODE` / `STRUCTURE_ONLY` / `UNKNOWN`），续跑时按“清单记录 + 本次 `-VerifyExistingDecode`”判定等级；`-NoDecodeVerify` 产生的输出永远是 `STRUCTURE_ONLY`，续跑不会把它升级成“完整解码通过”。`kitVersion` 仍为 `3.8`，旧清单缺字段按 `UNKNOWN` 兼容。
- **汇总统计拆分（P1）**：summary 新增 `manifestMatchedFileCount`、`fullDecodeVerifiedFileCount`、`structureOnlyFileCount`、`unverifiedFileCount`、`validationBreakdown`；`verifiedFileCount` 保留原语义（清单与结构匹配数），不再被误读为“全部完整解码过”。`batch-finish` 日志与事件同步记录三个等级的数量。
- **续跑显示尺寸（P2）**：清单新增 `sourceSar`/`sourceRotation`/`sourceDisplayWidth`/`sourceDisplayHeight`/`sourceResolutionClass`。续跑优先读显示尺寸，旧清单缺字段时重新探测源文件而不是拿编码尺寸顶替——1280×720 SAR 2:1 首次编码归 QHD 档，续跑现在也归 QHD 档，CSV 的 `DisplayWidth/DisplayHeight` 不再为 0；探测失败时退回编码尺寸并记 `resume-geometry-probe-failed`。
- **gamma22/gamma28 参数一致（P2）**：主脚本与 Benchmark 在 `transferTagDropped` 时不再添加 `-color_trc`。此前只从 `-x265-params` 里去掉了 transfer，FFmpeg 仍会把 `AVCodecContext.color_trc` 交给 x265 VUI，与“丢弃标签”的声明矛盾，且依赖编码器自行拒绝。实测 ffprobe 把这两个值报告为等价名 `bt470m`/`bt470bg`（libx265 接受），因此正常素材的标签照常透传，只有按旧名报告的容器才走丢弃分支。
- **`-ProbeTimeoutSeconds`（P2，默认 120，0=关闭）**：ffprobe 探测从此有超时，坏盘/休眠移动硬盘/掉线网络共享不会再让整批卡在第一步。超时终止进程树，该文件记 `FAILED`、事件 `probe-timeout`，批次继续；探测已超时的文件不再在收尾阶段重复探测一次（坏盘上每文件少等一个阈值）。`Run-NightBatch.ps1` 透传到三个子批次。
- **Benchmark 挂起看门狗（P2）**：基准脚本的进度读取从阻塞 `ReadLine()` 改为 `ReadLineAsync()` + 1 秒切片，新增 `-StallTimeoutSeconds`（默认 600，0=关闭，必须 ≥3×刷新周期）。挂起时终止进程树、记 `benchmark-stalled`、删除半成品样片并抛出；`Invoke-BenchCaptured` 也支持超时（用于探测），失败时清理残留样片。
- **其他**：主脚本看门狗改用 `Kill($true)` 终止进程树，与 `Invoke-LoggedNative` 的清理策略一致；`batch-start` 事件与 summary 记录 `probeTimeoutSeconds`。
- **测试**：`Test-Regression.ps1` 扩到 12 步（V3.10.1 又加了 AMF 质量口径与 Profile 一致性两步，现为 14 步），新增 gamma 2.2（bt470m）标签端到端透传、SAR 2:1 显示尺寸、续跑与首次编码的显示尺寸/分类/输出尺寸/验证等级一致、旧清单缺显示字段时重新探测、`-NoDecodeVerify` 的等级与汇总口径、`demo.mp4` 与 `demo。mp4` 在带/不带 `-Overwrite` 时都被整批拒绝；新增 `Test-Probe-Timeout.ps1`（永不返回的 ffprobe 桩）与 `Test-Benchmark-Stall.ps1`（只输出一行进度后挂起的 ffmpeg 桩）。本轮在 Windows 11 + pwsh 7.6.4 + FFmpeg 2026-11-11 上实跑通过：`Test-Regression`、`Test-Probe-Timeout`、`Test-Benchmark-Stall`。
- **不变项**：CRF、preset、x265 AQ/psy-rd、pools/frame-threads、AMF QP、音频/字幕映射、HDR 保护性跳过、原子发布、`kitVersion=3.8`、`-MaxHeight`/`-MaxShortEdge` 语义均未改动。

## V3.9.0 — 竖屏短边预算、HEVC 跳过顺序与解码验证超时

- **新增 `-MaxShortEdge 720|1080|1440|2160`**：按旋转后显示尺寸的短边限制缩放，横屏与竖屏得到同一像素预算。此前只有 `-MaxHeight`，卡的是高度，手机竖拍 4K（2160×3840）会被压成 606×1080（0.65 MP），而横拍 4K 得到 1920×1080（2.07 MP），同一批素材像素量差 3 倍。现在竖屏 4K 得到 1080×1920。与 `-MaxHeight` 互斥，同时给出启动即报错；不放大低分辨率源、奇数尺寸与 SAR 归一规则不变。`Run-NightBatch.ps1` 透传该参数。
- **修复 `-SkipExistingHEVC` 吞掉缩放**：跳过判定此前排在缩放计算之前，带 `-MaxHeight 1080` 跑 4K HEVC 库会整批 `SKIPPED_EXISTING_HEVC`，一帧不缩。现在只在“已是 HEVC 且无需缩放/SAR 归一”时跳过，原因记为 `SOURCE_ALREADY_HEVC_NO_SCALE`；需要下采样的 HEVC 正常重压。行为变更已在 README 显式提示，不需要缩放的 HEVC 源仍按原样跳过。
- **新增 `-VerifyTimeoutSeconds`（默认 0=关闭）**：完整解码验证此前是无超时等待，坏盘/网盘断连/解码器卡死会永久挂住。现在 `Invoke-LoggedNative` 支持超时：超时即杀掉进程树、按 `FAILED` 记事件 `decode-verify-timeout`（`-VerifyExistingDecode` 路径为 `existing-decode-verify-timeout`）、输出不提交、临时文件清理。0 保持历史行为；ffprobe 探测仍无超时（已在已知限制中写明）。
- **清单新增 `maxShortEdge`**：旧清单缺该字段时按 0 读取，`kitVersion` 仍为 `3.8`，既有已验证输出不会因升级失效；用 `-MaxShortEdge` 与非 0 值的旧输出会被判 `SKIPPED_STALE_EXISTING` 并提示 `-Overwrite`。
- **CSV/summary 字段**：CSV 增 `MaxShortEdge` 列，summary 增 `maxShortEdge`、`verifyTimeoutSeconds`，`batch-start` 事件同步记录。
- **新增 `Test-Verify-Timeout.ps1`**：编译“只把 `-f null` 全解码挂起、其余转发真实 FFmpeg”的桩，验证约 5 秒超时终止、`FAILED`、超时事件、输出未发布、无 partial 与残留进程；仅运行时环境自动跳过。
- **`Test-Regression.ps1` 扩到 9 步**：新增竖屏 4K 限短边、4K HEVC 限高重压、HEVC 无缩放仍跳过、两个参数互斥拒绝四组断言。
- **新增 `docs/PROJECT-PLAN.md` 与 `docs/CODE-MAP.md`**：前者写设计意图、边界、归档策略、质量门槛、里程碑与路线图；后者给分区表、`Invoke-One` 十二步流水线、清单/CSV/summary 字段、状态与跳过原因枚举、参数落点、测试地图和改动触点清单。`README.md` 目录同步收录。
- **审查记录收口**：根目录 `CODE-REVIEW.md`、`REVIEW-V3.8.6.md`、`CONSISTENCY-AUDIT.md` 合并为 `docs/REVIEW-HISTORY.md`（索引 + 仍开放问题 + 逐轮原始记录 + V3.9.0 复核 + 附录），三份原文件删除，逐字版本保留在 git 历史；`README.md` 目录、`Compress-Video.ps1` 头部注释与已知限制的引用同步改指新文件。
- **不变项**：CRF、preset、x265 AQ/psy-rd、pools/frame-threads、AMF QP、音频/字幕映射、色彩标签透传、原子发布逻辑与 `kitVersion=3.8` 均未改动；`-MaxHeight` 语义保持原样。

## V3.8.8 — 编码挂起看门狗与输出磁盘预检

- **单文件挂起看门狗（关闭 V3.8.3 起的已知限制）**：进度读取从阻塞 `ReadLine()` 改为 `ReadLineAsync()` + 1 秒切片等待。新增 `-StallTimeoutSeconds`（默认 600，0=关闭）：FFmpeg 连续超过阈值没有任何 stdout 进度输出即判定挂起，终止子进程、保留 stderr 日志、该文件记 `FAILED`（事件 `ffmpeg-stalled`），批次继续处理后续文件。阈值必须 ≥ 3×`-ProgressRefreshSeconds`，否则启动时拒绝。1 秒等待切片同时让 Ctrl+C 及时响应。`Run-NightBatch.ps1` 透传该参数；`batch-start` 事件与 summary 记录 `stallTimeoutSeconds`。
- **输出磁盘空间预检**：编码开始前检查输出卷可用空间，小于源文件大小时直接记 `FAILED` 并提示清理/换盘，避免数小时编码后才发现磁盘写满。按源大小预留是保守口径（CRF 输出可能大于源、`+faststart` 还要重写一遍）。UNC 网络路径取不到 `DriveInfo` 时跳过预检；可用空间记入 `source-probe` 事件 `outputDriveFreeBytes`。
- **新增 `Test-Stall-Watchdog.ps1`**：用 dotnet SDK 编译"输出一行进度后永久挂起"的 ffmpeg 桩并置于 PATH 首位，验证阈值校验、约 3 秒超时终止、`FAILED`/`ffmpeg-stalled` 记录、无残留进程与 partial 文件；仅有 .NET 运行时时自动跳过。
- **实机回归（Windows 11 + pwsh 7.6.4 + FFmpeg 2026-11-11，i5-13400F/RX 6650 XT）**：Test-Environment、Test-Regression（10 样片混合分辨率/续跑/目录移动）、Test-Filename-Punctuation（11/11）、Test-Audio-Subtitles-Rotation、Test-Benchmark-Profile、Test-Stall-Watchdog 全部通过。
- **真实素材端到端验证（V3.8.8）**：111 分钟 VFR 录屏（1200×1152，平均 26.36 fps，175343 帧，4923 MB H.264+AAC）默认 live/slow 档 SUCCESS：输出 222.31 MB（缩减 95.48%，22.1:1），71.4 FPS / 2.71× 实时，VFR 时间戳 passthrough 保留（时长差 0.03 s），AAC 直拷，完整解码通过，重跑正确 `SKIPPED_EXISTS`。16 分钟 1080p 短视频（音频流在前）实测发现**源文件本身截断**（容器声明 977 s，实际数据仅 618 s，FFmpeg 报 partial file/Invalid NAL unit size），时长校验正确拒绝发布截断输出（FAILED），独立 `-xerror` 解码复核确认源损坏——保护机制按设计生效。
- **不变项**：CRF、preset、x265 AQ/psy-rd、pools/frame-threads、AMF QP、音频策略、输出映射与 sidecar `kitVersion=3.8` 均未改动；新参数不影响输出内容，既有已验证输出继续有效，无需重压。

## V3.8.7 — AMF 实机验证与跳过行分类补齐

- **AMF 首次实机验证**：RX 6650 XT + FFmpeg `2026-11-11` 上 `-Encoder amf-hevc` 端到端跑通（主脚本 SUCCESS、输出 HEVC Main/hvc1/yuv420p、完整解码校验通过，6 秒 640×360 SDR 样片约 441–455 FPS、17.6–18.2× 实时），`Benchmark-Profile.ps1 -Encoder amf-hevc -Profile all` 三个 profile 也全部跑通（约 205–241 FPS、8.2–9.6× 实时）。AMF 的 CQP 数值不与 x265 CRF 等价，本轮只验证正确性与速度，未做同质量对比。
- **环境检查 AMF 探针修正**：原探针用 64×64 单帧，AMF 在该尺寸直接 `encoder->Init() failed with error 5`，即使显卡正常也会被误报“AMF 不可用”。改为 320×240、3 帧，并保留 FFmpeg stderr 供诊断；本机由“告警不可用”变为 `[OK] hevc_amf 可用`。
- **跳过行的分辨率分类补齐**：无清单（`SKIPPED_UNTRACKED_EXISTING`）、旧清单（`SKIPPED_STALE_EXISTING`）、清单损坏（`SKIPPED_INVALID_EXISTING`）、解码复核失败、被其它实例锁定这几类在探测源文件之前就返回，CSV 的 `ResolutionClass`/`Width`/`Height`/`DisplayWidth`/`DisplayHeight`/`DurationSeconds`/`FPS` 全为空。现在把旋转/SAR/显示尺寸计算抽成 `Get-DisplayGeometry`，编码路径与 `finally` 的迟到分类共用同一套逻辑，这五类跳过也会带完整几何与分类，`summary.resolutionBreakdown.found` 与 `Search-Logs -ResolutionClass` 不再漏计。
- **跳过事件字段补齐**：`file-skip-interlaced`、`file-skip-existing-hevc` 事件补 `resolutionClass`（此前只有 CSV 有，JSONL 事件没有，事件检索搜不到）。
- **源码格式修复**：V3.8.6 提交把 `Compress-Video.ps1` 每一行后面都插入了一个空行（1246 行变 2495 行）。本轮清除这些伪空行，非空行序列逐行比对完全一致（1203 行），语法解析 0 错误。
- **不变项**：CRF、preset、x265 AQ/psy-rd、pools/frame-threads、AMF QP 组合、音频复制/回退策略、输出映射与 sidecar `kitVersion=3.8` 均未改动，既有已验证输出继续有效。

## V3.8.6 — Benchmark 与正式脚本一致性、校验阈值和回归可靠性

- **输出时长校验收紧**：正式脚本不再对所有素材固定允许至少 2 秒或 1% 偏差；改为按源帧时长和片长计算，已知 FPS 时以 20 ms 为时间戳舍入下限、未知 FPS 时回退 100 ms，最高 2 秒，减少短片多帧截断仍被标为成功的风险。
- **Benchmark 旋转/SAR 对齐**：按主脚本读取 FFprobe display-matrix rotation，90°/270° 交换显示宽高并反向换算 SAR；Benchmark 限高时的目标尺寸因此与正式批处理一致。
- **Benchmark 输入保护**：只接受 `yuv420p`/`yuvj420p`/`nv12` SDR 8-bit 4:2:0；拒绝 4:2:2、4:4:4、10-bit、高位深、PQ/HLG、HDR mastering/content-light side data、Dolby Vision，以及 BT.2020 transfer 不明确的样片。明确的 BT.2020 SDR 保持可测。
- **Benchmark 色彩标签对齐**：x265 参数与输出 range/primaries/transfer/matrix 标签按正式脚本白名单传递；`yuvj420p` 缺少 range 标签时按 full-range `pc` 处理。
- **Benchmark 实际时长和 FPS**：起点后剩余时长小于请求样片长度时，`-t` 自动按剩余时长截取，进度/ETA 使用实际时长；`EncodeFPS` 优先按 FFmpeg progress 最终 frame 计数计算，回退算法只用于未提供 frame 字段的情况。CSV 新增 RunId、旋转、样片请求/实际时长、FramesEncoded。
- **Benchmark 可靠性**：校验 `MaxHeight` 与正式脚本使用相同枚举，拒绝负起点；日志/输出文件名使用时间戳 + GUID，降低并发重名；进程被中断或读取进度异常时终止 FFmpeg 子进程。
- **回归脚本保护**：`Test-Filename-Punctuation.ps1` 失败时保留现场，不再反向删除失败证据；新增 MTS/MPEG/3GP 文件名覆盖。新增 `Test-Benchmark-Profile.ps1` 覆盖旋转限高、短样片时长、FPS 计数和非 4:2:0 拒绝。
- **编码策略不变**：未擅自调整 x265 CRF、preset、AQ/psy-rd、线程数、AMF QP、音频策略及 sidecar `kitVersion=3.8`；既有 V3.8 清单兼容规则不变。

## V3.8.5 — 中文标点文件名/目录名与路径兼容修复

- **全角标点被当作扩展名分隔符**：Windows/.NET 只把 ASCII `.` 当扩展名分隔符。中文输入法常用全角 `。`/`．`/`，` 等直接接 `mp4`（例如 `测试，视频。mp4`），`FileInfo.Extension` 为空，旧版 `Get-VideoFiles` 会直接过滤掉；单独指定该文件时又会生成 `原名.mp4..mp4` 的怪异输出名。现在统一用 `Get-VideoNameInfo` 识别“已知视频后缀 + 任意非 ASCII 标点/符号”结尾，扫描、基名、源扩展名三处共用同一结果。
- **输出基名规范化**：`测试，视频。mp4` 输出 `测试，视频.hevc.mp4`，不再把原 `.mp4` 留在基名里。
- **目录名带空格/中文/标点（含 `[ ]`）**：PowerShell 原生 stderr 重定向 `2>> <日志路径>` 会把目标当通配符路径；输出目录含 `[ ]` 时直接报 `wildcard path ... did not resolve to a file`，处理阶段表现为“找不到文件”。新增 `Invoke-LoggedNative`，用 `ProcessStartInfo.ArgumentList` 捕获 stdout/stderr，再以 `Add-Content -LiteralPath` 落日志；主脚本的 ffprobe、完整解码校验，以及基准脚本的输入/输出探测和编码 stderr 全部改走该路径。
- **目录创建与覆盖发布**：输出根目录、`_logs`、FFmpeg 日志目录、`Run-NightBatch`/`Benchmark`/`Search-Logs` 导出目录统一改用 `[IO.Directory]::CreateDirectory()`，避免 `New-Item -Path` 通配符解释；`-Overwrite` 的 `[IO.File]::Replace(..., $null)` 在 PowerShell 下会把 `$null` 绑成空备份路径并报 `The path is empty`，改用 `[NullString]::Value`。
- **回归覆盖**：`Test-Filename-Punctuation.ps1` 现在 8 个文件，包含 `源 目录，标点【一】[二]` / `输出 目录，标点【三】[四]` / 嵌套 `子[目录] 空格，中文`，覆盖全角 `。`/`．`、ASCII 空格直接接 `mp4`，并执行一次 `-Overwrite` 二次运行；断言 8/8 SUCCESS、嵌套目录输出存在、无 `..mp4`。
- 不改变编码参数、输出流结构和 sidecar `kitVersion`（仍为 3.8），已验证输出无需重压。

## V3.8.4 — 第二轮代码审查复核（AMF/报表/恢复体验）

- **AMF 参数修正**：`hevc_amf` 没有 `-qp_b`（当前编码器帮助与上游 `amfenc_hevc.c` 均只有 `qp_i`/`qp_p`），主脚本和基准脚本都删除 `-qp_b` 与 `CRF+4`；否则 `-Encoder amf-hevc` 每个文件都会失败。环境检查改为实际初始化一次 AMF，区分“编码器存在”和“设备可用”。
- **输出大于源文件可见**：对低码率 H.264/动画等 CRF 重压反而变大的文件，保持 SUCCESS（文件本身有效），但写 `output-larger-than-source` WARN，CSV 增加 `LargerThanSource`，summary 增加 `largerOutputCount`。
- **无清单输出提示修正**：`SKIPPED_UNTRACKED_EXISTING` 现在提示“只删除这一个输出后重跑”，不再默认建议 `-Overwrite` 重压整批；不自动采纳无清单输出，避免把未知参数的文件当已验证。
- **跳过文件补 ResolutionClass**：分辨率分类提前到 HDR/BT.2020/格式/隔行/已是 HEVC 跳过之前，CSV 和 `resolutionBreakdown.found` 不再漏计这些文件，`Search-Logs -ResolutionClass` 也能搜到。
- **清单记录参数指纹**：新增 `encoderParamHash`（x265 参数串/AMF QP 组合的 SHA-256）和 `audioPolicyVersion`；修改 aq-mode/psy-rd 或音频回退策略会让新输出变 stale。旧清单缺字段时按未记录兼容，不作废。
- **CSV 加 UTF-8 BOM**：主报告和基准报告改用 `utf8BOM`，中文路径在 Excel 中不再乱码；重复追加不会在中间插入 BOM。
- **原生命令输出按 UTF-8 解码**：两个跑 FFmpeg 的脚本设置 `[Console]::OutputEncoding`，降低中文系统上 stderr 日志乱码风险。
- **未映射流有运行时提示**：额外视频流、位图/非文本字幕、data 流、附件被丢弃时写 `streams-dropped` INFO，不再只写在 README。
- **Benchmark 可用性**：短样片在未显式指定 `-Start` 时自动改用 0 秒起点；显式起点越界给出明确错误；BT.2020 + SDR transfer 不再被误拒；新增 `-MaxHeight` 与主脚本同样的限高缩放；默认删除测试 mp4（`-KeepSamples` 保留）；CSV 加 BOM。
- **Search-Logs 统一要求 PowerShell 7**：补 `#Requires -Version 7.0`。
- 回归新增断言：被跳过文件非空 ResolutionClass、`LargerThanSource` 标记、CSV BOM、清单参数哈希字段。
- 未改：批次 ETA 启动阶段仍偏保守（未访问的待跳过文件先计入，访问后扣除）；profile 的 psy-rd 差异未调整，等待确认是否有意。

## V3.8.3 — 第三方审查复核与夜间批次稳健性

- **要求 PowerShell 7**：所有核心脚本加 `#Requires -Version 7.0`。本机实测 Windows PowerShell 5.1 在 `$ErrorActionPreference='Stop'` 下把 FFmpeg/FFprobe 的任意 stderr 行转成终止性 `RemoteException`，且 `2>>` 目标日志为 0 字节，会中断 FFprobe、解码校验和基准脚本；README 明示 5.1 不受支持。
- **断点清单不再因 FFmpeg 升级或搬家作废**：`ffmpegVersion` 与源文件绝对路径改为“只记录不比较”，源身份用文件名 + 字节数 + 最后修改时间；sidecar 自身位置已编码源相对路径。版本漂移每批只记一次 INFO。升级 FFmpeg、改输入目录名/盘符后不再产生整批 `SKIPPED_STALE_EXISTING`。
- **批次 ETA 重写**：不再按“已完成文件均值 × 剩余文件数”（跳过的 0 秒文件会把 ETA 压到几分钟）。改用剩余源字节 / 实测编码吞吐 + 当前文件剩余时间；首个文件完成前显示未知。实测断点续跑场景不再出现“马上完成”。
- **输出互斥改为机器级**：`Global\` 命名 Mutex，任务计划程序与交互会话互斥；无 `SeCreateGlobalPrivilege` 时回退 `Local\` 并告警。实测两个 pwsh 实例并发压同一目标：一个成功，另一个 `SKIPPED_LOCKED`。
- **StrictMode 不再掩盖真实失败原因**：主脚本/基准脚本全量改用 `Get-ObjectField` 安全取属性（含 `$v.index`、字幕流 index、输出 codec/profile/pix_fmt）。截断 MP4 实测：以前报 `property 'pix_fmt' cannot be found`，现在报真实探测失败原因。
- **AAC 回退码率按声道分级**：≤1ch 128k、2ch 192k、3–4ch 256k、5.1 320k、7.1 448k；直拷路径不变。实测单声道 126k、立体声 177k、AC3 直拷 384k、ALAC 164k。
- **gamma22/gamma28 不再让文件失败**：libx265 实测拒绝这两个 transfer（输出 VUI 变 unknown，主脚本色彩校验会判 FAILED）。现从 x265 白名单移除，丢弃该标记并 WARN，色彩校验允许 unknown；`bt470m`/`bt470bg` 实测被 x265 接受，保留。
- **隔行 unknown 告警**：`field_order` 为空/unknown 时按逐行处理并记 `file-field-order-unknown` WARN；tt/bb/tb/bt 仍跳过。不做 idet 深度探测（已知限制）。
- **Benchmark 与主脚本线程一致**：新增 `-X265Pools`/`-X265FrameThreads`，默认 8/2，写入 `-x265-params`、日志和 CSV；此前基准用 x265 默认全线程，会系统性高估夜间速度。
- **环境烟测补参数**：`Test-Environment.ps1` 验证主脚本真正依赖的 `-fps_mode`（FFmpeg 5.1+）和 `-stats_period`，避免旧版 FFmpeg 整晚秒失败。
- **Run-NightBatch 透传与空批次**：新增 `-Preset`/`-CRF`/`-SkipExistingHEVC`；输入目录无视频只记空批次警告，不再让整晚返回失败。实测透传生效、exit 0。
- **新增 `Test-Audio-Subtitles-Rotation.ps1`**：覆盖 AAC/AC3 直拷、FLAC→ALAC、float PCM→AAC（立体声/单声道码率区间）、SRT→mov_text、旋转 90° 输出 240×320 且不残留 rotation side data；自带回归此前全是 `-an`，音频/字幕/旋转零覆盖。
- **回归补“版本升级 + 目录搬家”步骤**：`Test-Regression.ps1` 新增 `[5b/8]`，改写 manifest 版本并把源复制到新目录后重跑，断言 8 个 `SKIPPED_EXISTS`、0 新编码、exit 0。
- 文档回写：README 的隔行表、ETA、断点清单、音频码率、Mutex、Benchmark 线程、已知限制；`profiles.json` 标注 `runtime_config: false` 并补音频/清单/Mutex 说明。
- 保持 sidecar `kitVersion = "3.8"`，不改变编码输出参数，已验证的 V3.8 输出无需重压。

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








