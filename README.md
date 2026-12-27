# FFmpeg Multi-Resolution Batch Encoding Kit — V3.29.128

要求 PowerShell 7（`pwsh` 7.0+）；Windows PowerShell 5.1 不受支持。实测 5.1 在 `$ErrorActionPreference='Stop'` 下会把原生程序的 stderr 重定向变成终止性异常且日志为空，导致 ffprobe、解码校验和基准脚本中断，因此脚本已加 `#Requires -Version 7.0` 快速失败。所有 PowerShell 脚本使用 UTF-8 BOM。面向 Windows 10/11，重点覆盖 Intel Core i5-13400F + AMD Radeon RX 6650 XT。默认 `Encoder=auto`：SDR 8-bit 4:2:0 优先 AMD AMF HEVC 硬件编码，AMF 初始化/编码失败回退 x265；SDR 10-bit 4:2:0 走 x265 Main10；HDR10（PQ+BT.2020+10bit 4:2:0）走 x265 Main10 直通并重写 mastering/CLL SEI，HLG、Dolby Vision 与未确认色彩路径仍保护性跳过。默认至少缩减 5% 才发布，源文件绝不被覆盖；外部输出目录仍是默认，另可显式 `-OutputMode source` 将 `*.hevc.mp4` 写到源文件旁。正式编码前默认抽取短样本试编码，打印本文件 ETA、预估输出体积和批次完成时间，随后根据真实进度动态修正。
扫描扩展名包括 MP4/MKV/MOV/M4V/AVI/WMV/WEBM/TS/M2TS/M2T/MTS/MPEGTS/FLV/MPG/MPEG/MPE/M1V/M2V/3GP/3G2/VOB/OGV/MXF/ASF/F4V；扩展名识别不代表所有封装/编码都能无损映射到 MP4，实际仍按像素格式、色彩、交错和流映射策略执行保护性跳过或转换。`.ts`、`.mts`、`.mpe` 同时是源码/文本扩展名，`-Recursive` 扫到代码目录时会以 `FAILED` 收尾；加 `-ExcludeAmbiguousExtensions` 可在扫描阶段排除这三个（默认不排除，避免静默丢掉 AVCHD 录像；显式把单个文件传给 `-InputPath` 时不受影响）。

## 目录

- `Compress-Video.ps1`：批量编码、保护性跳过、验证、CSV 统计
- `lib/Fbe.Common.ps1`：三个引擎共用的纯函数与队列小工具（路径归一、公共祖先目录、安全取属性、时钟格式化、字符串/文件 SHA-256、源文件指纹复核、清单原子写、阶段超时换算、取消探测、队列临时产物登记、原子发布）；引擎启动时点源它，仓库里只此一份公开入口；V3.29.125 起实现拆到 `lib\common\*.ps1` 6 个职责模块，由该兼容入口顶层点源（保留 `$script:ManifestSignatureFields`/`$script:ManifestBackupSuffix` 与 26 个公共函数）
- `lib\video\*.ps1`：视频引擎职责模块（V3.29.124 Phase 1）——从 `Compress-Video.ps1` 拆出的 11 个内部模块（VideoHelpers / VideoLog / VideoThermal / VideoProbe / VideoFingerprint / VideoThumbnail / VideoPolicy / VideoEncoder / VideoVerify / VideoOutput / VideoRunner，共 91 个函数），由入口脚本在公共库之后顶层点源；外部 CLI、参数、编码参数、输出/清单与事件均未改变
- `lib\image\*.ps1`：图片引擎职责模块（V3.29.125 Phase 1）——从 `Compress-Image.ps1` 拆出的 11 个内部模块（ImageHelpers / ImageLog / ImageProbe / ImageOutput / ImagePolicy / ImageManifest / ImageMutex / ImageVips / ImageVerify / ImageReport / ImageWorker，共 50 个函数），由入口脚本在公共库之后顶层点源
- `lib\audio\*.ps1`：音频引擎职责模块（V3.29.125 Phase 1）——从 `Compress-Audio.ps1` 拆出的 6 个内部模块（AudioPolicy / AudioProbe / AudioOutput / AudioEncoder / AudioLog / AudioNative，共 24 个函数），由入口脚本在公共库之后顶层点源
- `lib\gpu\*.ps1`：GPU 计数器职责模块（V3.29.125 Phase 1）——从 `Measure-Gpu-Counters.ps1` 拆出的 2 个内部模块（GpuStats / GpuThermal，14 个顶层函数；`Get-ColumnStats` 留在 `Get-GpuRunStatistics` 体内），由入口脚本在 `$script:EngineOrder` 之后顶层点源
- `lib\common\*.ps1`：公共库职责模块（V3.29.125 Phase 1）——从 `lib\Fbe.Common.ps1` 拆出的 6 个内部模块（CommonCore / CommonHash / CommonAtomicFile / CommonManifest / CommonProcess / CommonPublish，共 26 个函数），由 `lib\Fbe.Common.ps1` 兼容入口顶层点源
- `TestKit.DotnetStub.ps1`：测试桩目标框架选择的公共函数（V3.29.123）——`Resolve-FbeStubTargetFramework` 读 `queue\src\Fbe.Queue.Core\Fbe.Queue.Core.csproj` 的 `<TargetFramework>`（缺项目文件时才回退 `global.json` 的 SDK 主版本），被六个用 dotnet 编译假 ffmpeg/ffprobe 桩的测试共用；已装 SDK 主版本低于项目目标框架时明确报错，不跟随已装运行时自动抬高 TFM。只被测试脚本点源，不参与引擎运行、不进发布包
- `Benchmark-Profile.ps1`：用你的真实素材测出实际 FPS、实时倍速和每小时源视频耗时
- `Measure-Gpu-Counters.ps1`：旁路 GPU 采样器（V3.21.0）——按时间间隔读 `\GPU Engine(*)\Utilization Percentage` 与 `\GPU Adapter Memory(*)\Dedicated Usage`，输出逐行 CSV + 汇总 JSON，可选 `-ProcessName` 只统计编码进程；温度/功耗优先读 HWiNFO 共享内存，其次探针命令、再回退 LHM（V3.22.0）；`-FollowProcessId`/`-FollowProcessName` 可让采样跟随编码进程，进程退出后再采 `-FollowGraceSeconds`（默认 3）秒即自动停（V3.29.114）
- `Measure-Quality.ps1`：质量分旁路（V3.29.111）——对「源 / 产物」一对文件算 VMAF（libvmaf，缺失时自动降级）+ SSIM + PSNR，写一行 CSV（22 列：体积/码率/压缩率/受益百分比 + 三个分数）；产物分辨率或位深与源不同时自动缩放到源尺寸再比，`-MaxSeconds` 只比前 N 秒，`-NoVmaf` 只算 SSIM/PSNR，`-LibraryOnly` 供其它脚本点源；不参与编码、只读两侧文件
- `Compare-Quality-Curve.ps1`：质量-码率曲线（V3.29.113）——同一片源上按 x265 CRF 阶梯与 AMF QP 阶梯各真编码一次，再用 `Measure-Quality.ps1` 算 VMAF/SSIM/PSNR，输出 `curve.csv` 与控制台曲线；因为 CQP 与 CRF 的数字本身不可比，脚本按「同一条源上的同质量点」把每个 AMF 点投影到 x265 曲线并给出体积差。x265 点显式钉住 `-Encoder x265`（`auto` 在 8-bit SDR 上会走 AMF，而 AMF 根本不看 CRF，会得到一条假的平线）；`-MaxSeconds` 先 `-c copy` 截样本再测，`-DryRun` 只打印计划
- `Test-Environment.ps1`：检查 FFmpeg、FFprobe、libx265、AMF、`-progress pipe:1`、`-fps_mode` 和 `-stats_period`
- `Test-Regression.ps1`：生成 720p/1080p/1440p/4K/竖屏 4K/4K HEVC/非方形 SAR/10-bit SDR/BT.2020 SDR/未知 transfer/HDR/gamma 2.2 标签样片，回归检查缩放、色彩识别与透传、Main10、解码、断点恢复、被跳过文件的分辨率分类、CSV BOM、清单参数哈希与验证等级、`-MaxShortEdge` 竖屏像素预算、`-SkipExistingHEVC` 不再吞掉缩放、FFmpeg 版本/输入目录变化后仍能复用已验证输出、续跑显示尺寸与首次编码一致、`-NoDecodeVerify` 不被伪装成完整解码、`demo.mp4` 与 `demo。mp4` 的输出路径冲突被整批拒绝、AMF 行把 CRF 列标注为 CQP 并列出真实 QP，以及 Profile 三处定义一致（覆盖 14 组回归场景），137 项断言
- `Test-Audio-Subtitles-Rotation.ps1`：回归检查音轨直拷/FLAC→ALAC/float PCM→AAC 的码率、SRT→mov_text、旋转 90° 的输出尺寸，21 项断言
- `Test-Filename-Punctuation.ps1`：回归检查中文标点/全角扩展名分隔符、MTS/MPEG/3GP 等扩展名，以及带空格/中文/标点（含 `[ ]`）的目录和嵌套目录能被扫描、正常输出、覆盖发布且不产生 `..mp4`，38 项断言
- `Test-Benchmark-Profile.ps1`：回归检查 Benchmark 的旋转显示尺寸、MaxHeight、短样片剩余时长、实际帧数/FPS、非 4:2:0 输入保护性拒绝，15 项断言
- `Test-Stall-Watchdog.ps1`：构建编码期只输出一条进度后挂起的 ffmpeg 桩，回归检查主脚本看门狗的超时终止、`FAILED` 记录、`ffmpeg-stalled` 事件与进程清理，10 项断言
- `Test-Stderr-Streaming.ps1`：构建写完一行 stderr 就挂起的 ffmpeg 桩，从外部强杀整棵 pwsh 进程树后回归检查 ffmpeg 日志里已经有那行 stderr（stderr 流式落盘，强杀或掉电不丢当前文件的诊断），4 项断言
- `Test-Source-Hash-Background.ps1`：把样片稀疏扩展到 4 GB 并起一个"一启动就挂起"的 ffmpeg 桩，回归检查 ffmpeg 启动后引擎仍在读源文件算 SHA-256（编码前哈希与编码并行，GPU 不空转）；V3.29.146 追加取消与失败收口用例（同步重载结果仍等于 Get-FileHash、8 GB 稀疏文件 `Cancel` 后 5 秒内落定且终态为 Canceled、桩 exit 1 模拟编码失败时记 `source-hash-cancel-requested` 且不出现 `source-hash-abandoned`、退出码仍为 1），11 项断言
- `Test-Watchdog-Cancel-Lock.ps1`：V3.29.131 性能评审复核回归（摆锤专用桩，不跑真编码）——(1) 每秒稳定输出进度的慢进度桩 + 温控探针计数：`-ThermalWatchdog` 采样不再被进度行饿死（定时时间片触发，探针被调 ≥5 次）、`-Quiet` 调用也武装看门狗、`Invoke-FfmpegWithProgress` 读循环结构断言（`Wait(250)` 且无 `Wait(1000)`）；(2) 完整解码校验/既有产物验证/预估采样挂起桩 + 队列取消：0.5 秒内收口、退出码 90、`result.json=cancelled`、CSV 为 ABORTED、不误记 `decode-verify-failed` / 不产出 `encode-time-estimate`、无 `.partial` 与产物残留；(3) 源文件读锁：编码中第三方写入被共享冲突挡住、成功后记 `source-lock-acquired` 与 `publish-source-rehash-skipped`、退出后源文件可写；源已被写占用时记 `source-lock-unavailable` 并按既有语义 `FAILED`、无产物残留；48 项断言（V3.29.132 复审新增 D1–D3：预取消不白起进程、采样单点成功后取消仍报失败、归因/兜底严格解码取消短路）
- `Test-Verify-Timeout.ps1`：构建"只挂起全解码、其余转发真实 FFmpeg"的桩，回归检查解码验证超时终止、`FAILED` 记录、超时事件、输出未发布与进程清理，10 项断言
- `Test-Probe-Timeout.ps1`：构建永不返回的 ffprobe 桩，回归检查探测超时终止、每个文件 `FAILED`/`probe-timeout`、批次继续处理其余文件、无输出残留，12 项断言
- `Test-Benchmark-Stall.ps1`：构建只输出一行进度后挂起的 ffmpeg 桩，回归检查 Benchmark 的阈值校验、超时终止、`benchmark-stalled` 事件、半成品与进程清理，9 项断言
- `Test-Profile-Consistency.ps1`：静态比对主脚本、`Benchmark-Profile.ps1` 与 `profiles.json` 三处的 profile 集合、CRF、x265 参数、描述与 `-Profile` 白名单，约 1 秒、不需要 FFmpeg，5 项断言
- `Test-NativeArgQuoting.ps1`：命令行引号回归（V3.29.31）——视频引擎的编码主路径已统一到 `ArgumentList`、手写 `Quote-WindowsArgument` 已删除（结构断言），另外两处仍必须手写拼串的 5.1 脚本（`Add-VideoThumbnail.ps1`、`Compress-AudioForUpload.ps1` 的 `ConvertTo-NativeArg`）用**真子进程**回读 argv：空格、`dir with space\file name.mp4`、结尾反斜杠、内嵌引号 `has"quote`、`& | < > ^ %`、`-flag=value with space`、空串、中文路径逐个比对，10 项断言、秒级完成；V3.29.95 追加两条：AST 扫全仓里 `Start-Process` 的 `ArgumentList` 参数不许出现裸路径元素（文件解析失败也算违规），再真起一个子进程做对照——路径含空格时加引号起得来、不加就该 exit≠0；V3.29.97 又补两条：`Invoke-Pipeline.ps1` 的 `Invoke-Child` 必须把子进程 stdout/stderr 解码显式钉成 UTF-8，并用一个真子进程回读「自检结果：PASS 7 / FAIL 0」验证全角冒号下汇总正则仍可解析
- `Test-Search-Logs.ps1`：日志检索的截断与计数回归（V3.29.35）——500 条合成事件下 `-Last 5` 只出最新 5 条且降序、计数行仍是“匹配 500 / 总收集 500”、缺省 `-Last` 100 条、`-Last 0` 全量、关键词过滤后截断仍只出 3 条、`-ExportCsv` 跟随 `-Last`（表头 + 7 行）、导出时公式注入中和覆盖整行所有字符串属性（`message` 的 `=` 与 `resolutionClass` 的 `+` 都加前导单引号）、旧版文本日志走流式读取后照样命中且中文不乱码，10 项断言、秒级完成
- `Run-NightBatch.ps1`：按实拍、电影、MMD 顺序运行整夜批次
- `START-NIGHT-BATCH.example.ps1`：夜间批次启动脚本模板
- `Search-Logs.ps1`：按文件名、关键词、级别、状态、预设、时间范围检索日志和 CSV
- `profiles.json`：多分辨率配置、速度和体积估算
- `Performance-Estimates.md`：720p/1080p/1440p/4K 速度与体积估算模型、换算公式和校准方法
- `Resolution-Guide.md`：分辨率自适应策略及下采样指南
- `Compress-Image.ps1`：图片批量压缩（需自备 libvips，与视频侧互不影响）——照相机/截图两档、JPEG/PNG/WebP 三格式、自动摆正、缩放、alpha 摆平、清单与五态续跑、完整解码验证、跳过而不是硬压
- `image-profiles.json`：图片两档 × 三格式参数，**这是图片侧的唯一运行时真值**（脚本每次启动直接读它，改 JSON 立即生效）
- `Compress-Audio.ps1`：音频批量压缩（V3.23.0）——FFprobe 探测 + 四预设路由（`archive` 无损归档 FLAC / `preserve` 只探测不产出 / `portable-aac` / `compact-opus`），有损源绝不二次有损，`-OutputMode external|source`；编码（FLAC `-compression_level 8` / AAC 192k / Opus 96k）、framemd5 无损验证、收益门槛 `-AudioMinGainPercent`（仅 archive）、`<base>.archive.flac` 等命名 + partial 原子发布 + sidecar；`-WhatIf` 计划模式、`-Overwrite` 重编码无主产物
- `Compress-AudioForUpload.ps1`：上传体积压缩（V3.23.2）——给 `-MaxSizeMB` 一个字节天花板，用**解码时长**反推码率（容器时长会被中插 ID3 撑大，实测虚高 21.9 s），能塞进一个文件就只降码率不切片，压到 `-MinBitrateKbps` 仍放不下才按时间等分切 `<base>.upload<码率>k.pNN.mp3`；源已达标判 `SKIPPED_WITHIN_LIMIT`（V3.29.30 起按真实 `-MaxSizeMB` 判，0.97 折扣只用于反推码率，落在 0.97×~1.0× 之间的文件不再白压一遍）、产物目录自动排除在扫描外、每片校验解码时长、逐文件 try/catch（单文件异常记 FAILED 不带走整批）、发布走 `Publish-UploadFile`（Replace → 备份换位 → 回滚，exFAT/SMB 上也能落盘）、多音轨源在控制台与报表里明说只压首条、`-TimeoutSeconds` 默认 120；`#Requires -Version 5.1`，5.1 与 7 均实跑通过
- `Upload-Size-Guide.md`：上传体积压缩指南——与 `Compress-Audio.ps1`／`01_归一化.ps1` 的分工、码率反推公式、为什么必须用解码时长、实测数据（三条真实录音 2047 MB → 409 MB）、参数与状态表、排查表、已知限制
- `Test-Upload-Fit.ps1`：上传压缩回归——36 项断言、约 25 秒；分两层：参数/结构/码率/规划层（合法码率对齐、按上限反推、切片片数与片长、`-SplitMode never`、退化输入、`-TimeoutSeconds` 默认 120、per-file 兜底与 `Publish-UploadFile` 在位）与端到端层（合成 320k 样片、未超限零产物、`-WhatIf` 零产物、切片每片不超上限且时长累加一致、幂等重跑、产物目录不进候选、CSV 列、0.97×~1.0× 之间不重压、多音轨告警且照常产出、`-Force` 原子覆盖无残留）
- `docs/PROJECT-PLAN.md`：项目方案——目标与边界、归档策略、质量门槛、里程碑与路线图
- `docs/V3.17-OPTIMIZATION-PLAN.md`：V3.17.0 完整改造说明——日志诊断、GPU 优先路由、短样本 ETA、源目录输出、收益门槛、隔行处理、测试矩阵与已知限制
- `docs/CODE-MAP.md`：代码地图——分区表、单文件流水线、数据结构、状态枚举、参数落点、测试地图与改动触点；§10 是图片流水线代码地图
- `docs/IMAGE-COMPRESSION-PROJECT-PLAN.md`：图片压缩子系统实施规格——方案已定稿、Phase 0/1/2 已落地（`Compress-Image.ps1` 清单、续跑、报表）
- `docs/IMAGE-FORMAT-POLICY.md`：libvips 8.18.8 能力矩阵与保存契约实测记录（丢 alpha、APNG 不可见、`--vips-fatal` 退出码等）
- `Test-Image-Environment.ps1`：图片子系统的环境门禁——实测 libvips 版本与保存契约（退出码 0/1），装/换 libvips 后先跑它
- `Test-Fault-Injection.ps1`：故障注入回归（V3.25.15）——输出目录 ACL 拒写、UNC 断链、目标文件被独占锁定后加 `-Overwrite`：断言引擎快速失败、退出码非 0、旧文件字节不变、不留 `.partial` 与 `.fbe-bak-*`、批次不挂死；脚本头显式列出"未覆盖"项，避免看起来全测过了。
- `Test-Media-Contract.ps1`：两条流水线与 `Search-Logs.ps1` 的静态契约校验（状态白名单、日志命名、报告列、退出码、profile 白名单、并发参数与限流、policy 参数随作业下发、发布门槛、线程预算/验证线程与既有产物超时、校验耗时统计链路、批次净值超过 2 GiB 不溢出、跳过判定顺序（HEVC 跳过先于 field_order 读取与 idet 探测）），71 项、秒级完成、不调用 ffmpeg/libvips
- `Test-Video-Source-Output.ps1`：源目录输出与编码前 ETA 端到端回归（原文件 SHA-256 不变、sidecar、二次扫描排除、CSV/JSONL 估时），198 项断言
- `Test-Interlace-Policy.ps1`：隔行策略回归（tt 样片 auto 下发出 `bwdif=…send_frame` 且输出 200 帧不变、`skip` 下 `SKIPPED_INTERLACED`、逐行源不加滤镜、unknown 场序按逐行处理、unknown 场序 HEVC（MPEG-TS）+ `-SkipExistingHEVC` 判 `SKIPPED_EXISTING_HEVC` 且不跑 idet 探测），16 项断言
- `Test-Interlace-Detection.ps1`：unknown 场序的 `idet` 探测单测——判据边界（19% 逐行 / 21% 隔行、<20 帧证据不足、TFF/BFF 悬殊定 `tt`/`bb`、接近定 `tb`）、三点取样位置递增且不越界、1 秒片窗口夹到 0、退化输入返回空，另有合成隔行/逐行样片跑真实 `idet` 验证计数可解析、方向正确、读不到源安静返回 `$null`，24 项断言
- `Test-Hdr-And-Hardware.ps1`：HDR10 直通与硬解参数——ffprobe 分数到 x265 整数（色度 1/50000、亮度 1/10000）的换算与 master-display/max-cll 拼装、`-hwaccel` 必须位于 `-i` 之前、AMF 零拷贝用 `-pix_fmt d3d11`、`vpp_amf` 路径不写 `-pix_fmt`，并用真实 x265 样片端到端验证输出 VUI 与 mastering/CLL SEI 逐值还原，并在 V3.29.112 追加 CSV/清单/事件三处只读标注（`HdrKind`/`HdrMasterDisplay`/`HdrMaxCll` 与 `hdr-detected`）的断言，35 项断言
- `Test-Encoder-Fallback.ps1`：AMF→x265 回退分类单测（磁盘满/写权限/源文件损坏不回退，编码器初始化失败与未知原因回退，IO 与编码器特征同时出现时以 IO 为准），22 项断言，不需要 FFmpeg
- `Test-Estimate-Sampling.ps1`：多点采样体积预估单测——中位数在单点异常（片头标题卡/动作戏）下不被带偏、1–5 点的取样百分比与偏移、窗口不越界、15% 媒体预算可收紧、10 分钟以下短片固定降为 1 点（含 599 秒边界与阈值可覆盖）、按编码耗时占比的成本闸门、退化输入，43 项断言，纯函数、不需要 FFmpeg
- `Test-Engine-PathLogic.ps1`：公共路径逻辑与装载契约回归——用 AST 取出真实实现（不执行引擎主体；实现只在 `lib\Fbe.Common.ps1`），先验三个引擎都在顶层把公共库赋给变量并点源它、且点源早于任何顶层公共函数调用（只认"文本里出现过文件名"会被引擎自己的注释骗过，所以解析赋值语句与点源语句本身），再验三个引擎解析到的是同一份实现，最后对这份实现跑同目录/兄弟目录/卷根/跨卷/同与不同 UNC 共享/单文件/大小写 8 个用例，共 12 项（3 装载契约 + 1 同一实现 + 8 用例），pwsh 7 与 5.1 均可跑
- `Test-Docs-Consistency.ps1`：文档与代码的一致性契约——根目录与 `lib\` 下的每个 `.ps1` 是否都带 UTF-8 BOM、`Compress-Video.ps1` 的每个参数是否都进了 `CODE-MAP` §6 参数表（且表里没有幽灵参数）、状态枚举与 §5 状态表双向对齐、每个 `Test-*.ps1` 是否都出现在 README 与 `CODE-MAP`、VERSION/README 标题/CHANGELOG 三处版本号是否一致、`Write-Log` 的事件名是否都是 kebab-case、文档里写成代码的事件标识是否真在源码里出现过（V3.29.76 起）、`CODE-MAP` / `ARCHITECTURE` 点名的 PowerShell 函数、C# 类型与成员是否都真有（V3.29.77 / 78 起）、图片侧 37 个参数是否都在 `CODE-MAP` §10.8 落点表里（V3.29.81 起）、测试脚本的 `# TEST-COUNT` 与 README/`CODE-MAP` 写的"N 项"是否一致（防止计数漂移），以及 `queue/` 那头：`SelfTest.cs` 的项数声明 ↔ `queue/README.md` 与 `CODE-MAP` §11 的 `queue-selftest` 标记 ↔ 正文数字、`queue/src` 的每个 `.cs` 都在 `CODE-MAP`、根 README 指向 `queue/README.md`、`queue/README` 的适用基线是否等于 VERSION，以及 `docs/QUICKSTART.md` 那头（V3.29.6 起）：三入口文档里的自检项数是否等于 `SelfTest` 声明、`video-anime` 的定性是否与 README 一致、文档一致性自身的项数是否与实际断言数一致、`Publish-Queue.ps1` 是否存在且被 README 收录、发布脚本的自检项数是否来自 `SelfTest`（不许写死）、`CODE-MAP` 的项数是否与 README 一致（V3.29.7 起），以及文档版本声明与结构那头（V3.29.19 起）：任何 `.md` 里以"适用版本 / 适用基线 / 行号基准"开头的版本是否等于 VERSION、关键文档里有没有"选项说明被误粘进正文"的缩进行与未闭合代码围栏、`queue/README` 选项表是否有解析器不认识的幽灵选项、解析器每个长选项是否都出现在 `fbe-queue help`、解析器每个长选项是否都在用户文档里出现过（V3.29.75 起，selftest 专用开关走白名单），以及（V3.30 起）`docs/PROJECT-PLAN.md` 的"当前代码版本"是否等于 VERSION、正文里《…》点名的文档是否真的在 `docs/` 下、`docs/CLI-AND-TUI-USAGE.md` 脚本参数表里写出的每个参数是否真能传（V3.29.64 起，认 `[Alias]`）、三个引擎的每个参数是否至少在现行文档里出现过一次（V3.29.66 起）、`ARCHITECTURE` §6-D 的测试脚本总数是否等于磁盘实数（V3.29.65 起）；文档里写死的耗时承诺（约 N 秒 / ≈ N 秒）统一登记在 `perf-claims.json`，由 9.23 双向校验，151 项断言、秒级完成
- `Test-Gpu-Counters.ps1`：GPU 采样器单测——计数器实例名解析（含下划线写法）、按引擎类型跨实例求和、未知引擎与 AMD 通用 `video` 引擎都保留、`-ProcessIds` 过滤、PID 不存在判为不可用、均值/P95/峰值、温度字段回退、HWiNFO 共享内存解析（头部给出的元素长度 392/460 与旧版 316/320、值区偏移自洽推导、℃ 单位、签名校验）与合成映射端到端，并覆盖 `-FollowProcessId` 跟随（纯判定七个分支 + 起一个 `cmd` 子进程看它退出后能否自动停）与 `-StopFilePath` 优雅停止（写哨兵后 20 秒内自己退、summary 里记 `stop-file`），另跑一次 6 秒真实采样（无计数器或 `-SkipLive` 时跳过），144 项断言（含真实采样；新增统计口径与采样文件命名两组）
- `Test-Resume-Fingerprint.ps1`：续跑源指纹回归——同长度同 mtime 的内容改写被 `hash` 模式识破、`metadata` 模式退回弱指纹、旧清单没有 `sourceSha256` 判 `SKIPPED_STALE_EXISTING`；V3.29.147 追加 `sample` 第三档（清单写 `sourceSampleSha256`/`source.sampleSha256`、不写全量哈希；sample 产物切回 hash 判 stale，hash 清单在 sample 口径下退回全量哈希复核）与图片引擎源文件读锁（`source-lock-acquired` + `publish-source-rehash-skipped`、只读占用不挡锁、读锁阻断外部写入；图片 metadata 清单仍记全量 sha256，在 sample/hash 口径下退回全量复核复用；视频 sample 首轮持源读锁并跳过发布前抽样复核），38 项，图片段需 libvips，缺库时退出码 2 而非失败
- `Test-Video-MinGain.ps1`：视频侧收益门槛端到端回归（真 FFmpeg、6 秒 720p 双源）——关闭时变大仍发布并告警、门槛 3 时零产物零清单且临时文件已清、事件与 summary 计数一致、真省 82% 仍发布、门槛关闭时预检不越权（只发 preflight-larger-output-estimate，不发 preflight-low-gain-risk、不跳过）、收益不足自动更激进重试（`-LowGainRetries`）链路与临时文件清理、重试救回来的产物同参数续跑必须判 `SKIPPED_EXISTS`（清单 `crf` 记请求值）/ 重试途中取消立即收口（退出码 90、`result.json=cancelled`、零残留），47 项断言
- `Test-Video-Qp-Grace.ps1`：QP 迁移宽限端到端回归（真 FFmpeg + AMF）——旧默认 24/26 的产物在电影 22/24 下复用为 `SKIPPED_EXISTS` 且 mtime 不变、只记一条 `existing-qp-migration-grace`、手工改成 30/32 仍判 `SKIPPED_STALE_EXISTING`（宽限不做通用放宽）；AMF 产物上改 `-Preset`/`-CRF` 仍复用为 `SKIPPED_EXISTS`（这两者不进 AMF CQP 码流，V3.29.32 起续跑按实际编码器决定比较项，只记一条 `existing-amf-knob-reuse`）；V3.29.44 追加产物级比对——QP 22/24 与 40/42 各压一遍，高 QP 产物体积必须降到 75% 以下（实测 20%），证明参数真进了码流；auto 回退 x265 时自报 SKIP，18 项断言
- `Test-Thermal-Guard.ps1`：温控守门回归——取值规则单测（两路传感器取最热、缺字段跳过、字符串数字、0 视为缺失）＋真实批次端到端（探针先报 95 ℃ 再报 45 ℃：`thermal-pause`→`thermal-resume`、两文件完成、退出码 0；探针不可读且 `-ThermalRequireSensor`：停机、零行、退出码 1）＋**编码中实时温控**（`-ThermalWatchdog`：开编后一直热 → 冻住 ffmpeg、超过挂起上限终止本文件且既不发布也不留 `.partial`；热一次再回落 → `thermal-encode-resume` 并正常发布；开编前读不到温度且硬保护 → 不盲跑；只给开关不给 `-ThermalMaxC` → 启动即拒绝）＋**与 GPU 利用率节流同开**（V3.29.122：双看门狗组合曾因点源 `Measure-Gpu-Counters.ps1` 时其参数块默认值覆盖温控参数而探针永不被调、批次级误报 `thermal-sensor-missing`，修复后探针桩驱动的组合回归确认探针被调、编码完成、事件流无 sensor-missing），41 项断言
- `Test-Gpu-Util-Guard.ps1`：利用率限载回归（V3.29.99，V3.29.103 增降档，V3.29.121 增恢复失败重试预算）——判定纯函数（首拍 95% 只观察、连续两拍才越线、正好 90 算越线、回落到 80 解除、81 保持、RequiredStreak 可调）＋降档纯函数（只越线一个不降、连续第二个降一档并重新计数、不越线清零但不回收已降档、顶到上限不再降、AfterFiles=3 第三个才降）＋降档确实接在逐文件流程且早于参数哈希＋偏移按"累计档数 × 每档步长"算、QP i/p 与 CRF 三处都施加、且挂在 Downshifted 分支之外（V3.29.106，真机暴露过"只生效一档、下个文件退回基线"）＋恢复失败重试预算纯函数（预算内 retry、用尽 abort、预算为 1 首次即 abort、进程已退出不重试）与"编码循环里接的是重试/终止、旧分支已拆"的接线断言＋读数不抛（已退出进程号与本进程都只给数字或 null）＋端到端（默认不装看门狗且事件流里没有 `gpu-util-watchdog-armed`、默认不降档、`-GpuUtilObserve` 下真编码跨过采样间隔采到数、只观测从不挂起、产物与退出码不受影响）＋参数越界与「只开降档」启动即拒，41 项断言
- `Test-Quality-Measure.ps1`：质量分旁路回归（V3.29.111）——现做 4 秒小片的高/低两档产物，断言退出码分层（缺参数与文件不存在 exit 2、无视频流 exit 3）、VMAF 随 CRF 单调下降且低档至少低 3 分、SSIM/PSNR/min/调和值都在、CSV 22 列且两次测量追加不覆盖、受益百分比与体积自洽、`-NoVmaf` 只留 SSIM、`-MaxSeconds` 真截断、跨分辨率产物缩放后仍出分并写进 Note、`-LibraryOnly` 点源不测量，外加曲线脚本的 DryRun 计划、逗号阶梯解析、越界拒绝与单点真跑，24 项断言、约 30 秒
- `Test-Thumbnail.ps1`：V3.24.0 封面回归（函数级 + 双流端到端）——取流入口（`Get-PrimaryVideoStream(s)` 跳过 `attached_pic`、`Get-CoverStream` 无封面返回 `$null`）、长边上限（16:9→640x360、9:16→360x640、4:3→640x480、小源不放大、变形像素按显示宽高比）、取帧位置夹取、`thumbnailParamHash` 源串（`none` 忽略全部、`source` 忽略百分比）、`Export-SourceCover`（PNG 重编成 mjpeg、超限缩放、合规 JPEG 直通、超 512 KB 直通图回退重编）、`New-ThumbnailImage`（横屏/竖屏）、`Test-ThumbnailImage`（截断图判失败、方图不比对画幅），再真跑一次引擎验证"恰 2 条视频流 / 封面 mjpeg+attached_pic / none 回到单流"，另有偏大封面（60~512 KB）与超硬上限端到端，以及发布出口 `Publish-LocalFile` 的四种终态（目标不存在直接移动、覆盖时原件落到备份名、不给备份名不留 `.publish-bak-`、源缺失抛错且目标不动），58 项断言，合成样本自建自清
- `Test-Image-Regression.ps1`：图片流水线端到端回归——15 组用例、49 项断言，样本现场合成（`gaussnoise` + `bandjoin`），不依赖 FFmpeg；覆盖报表字段、幂等续跑、源指纹、既有产物三态、graphics 直通、格式门禁、输出碰撞、`-WhatIf`、透明转 JPEG、缩放、16-bit 位深保持（同格式重压、`-MaxLongEdge` 缩放、TIFF→PNG）、验证等级、串行/并发逐字节一致、探测下放（作业文件不再下发像素信息、串/并发结论逐条相同、`-WhatIf` 仍由父进程探测）与峰值锚点 top-8（并校验 V3.29.135 校准公式）
- `Test-Image-Format-Safety.ps1`：动图/多页（GIF、动画 WebP、注入 acTL 的 APNG）整体跳过、零字节与截断不产半成品、尾部垃圾仍可完整解码、伪装扩展名在编码前拦下、APNG 判定无法确认时 fail-closed、输出卷磁盘预检，25 项断言（含 `-RequireCompleteFile` 的 5 项）
- `Test-Image-Filename.ps1`：中文/空格/`[]`/`%`/大写扩展名/嵌套中文目录/全角句点伪扩展名/超过 260 字符长路径，13 项断言（含怪文件名的幂等续跑）
- `Test-Image-Source-Output.ps1`：图片源目录输出回归——`-OutputMode external|source` 参数定义、external 行为不变（镜像结构 + `<base>.<ext>`）、source 产物落源文件父目录命名 `<base>.optimized.<ext>`、sidecar 记 `outputMode=source`、重跑 `.optimized.*` 不进候选且既有产物判 `SKIPPED_EXISTS` 字节不变、source 与 `-OutputPath` 同传被拒、`photo.jpg`/`photo.jpeg` 同映射冲突在编码前整批终止、显式传入 `.optimized.` 产物被拒绝、重叠输入根按完整路径去重、source 模式按输入根抢锁（被占用时整批 `SKIPPED_LOCKED` 且零产物、释放后恢复产出），27 项断言
- `Test-Image-Metadata.ps1`：灰度保持 1 band、CMYK 不自动转 sRGB、alpha 保留且报表标 `HasAlpha`、EXIF Orientation=6 被 autorot 摆正并归一为 1、重编码后相机标签（Make/Model/DateTime）原样保留、XMP/IPTC 元数据重编码不丢，CMYK 直通不记转换、显式换格式时 manifest/summary/事件记录 `naive-cmyk-to-srgb`，以及 GainMap JPEG 保护性跳过（`SKIPPED_POLICY_PASSTHROUGH` + `file-skipped-gainmap`、无产物、退出码 0），25 项断言
- `Test-Image-Timeout.ps1`：用 csc 现编 vips 桩模拟挂死，验证每文件超时终止、批次不中断、不留半成品与孤儿进程，8 项断言
- `Test-Image-Tiff.ps1`：TIFF 作为输入格式——单页 8 位/灰度/alpha/CMYK/16 位默认落 PNG 且位深与通道符合预期、多页整份跳过、显式 `-TargetFormat JPEG` 仍受 alpha 底色规则约束、`.TIFF` 大小写与"TIFF 扩展名 + JPEG 内容"的伪装，21 项断言
- `Test-Image-Bmp.ps1`：BMP 作为输入格式——手写 1/8/24/32 位 BITMAPINFOHEADER，验证默认落 PNG、正负高度两种行序产出逐字节相同、32 位 alpha 值与 `HasAlpha`、显式 JPEG 的底色约束与 `.BMP` 伪装，17 项断言
- `Test-Image-Heif-Avif.ps1`：AVIF 输入（默认落 JPEG 并如实记 `LargerThanSource`、带 alpha 不给底色时逐文件 `FAILED`、显式 PNG 保 4 band alpha）与 HEIC 的明确拒绝（`ftyp heic/heif` 容器保持 `SKIPPED_UNSUPPORTED_FORMAT`），并校验"产物比源大"写出了可检索的 `file-output-larger-than-source` 事件，16 项断言
- `Benchmark-Image-Profile.ps1`：图片侧基准——按 `Profile × TargetFormat × Quality × MaxLongEdge` 矩阵逐格跑真实流水线，量压缩率、耗时、vips 峰值内存、FFmpeg PSNR/SSIM，输出 CSV + JSON + Markdown（Phase 4 交付，用法见 §9）
- `Test-Image-Benchmark.ps1`：基准脚本自身的冒烟回归——报告行数/列名/压缩率自洽、`-NoQualityMetric` 降级、`run-*` 清理，14 项断言
- `Test-ConvertTo-UtcTicks.ps1`：用 AST 抽取 `Compress-Image.ps1` 的 `ConvertTo-UtcTicks` 做单测（null/ISO 串/DateTime/整数 ticks/空白串），6 项断言、秒级完成、不需要 FFmpeg 或 vips
- `Test-Publish-Atomically.ps1`：`lib\Fbe.Common.ps1` 的 `Publish-FileAtomically` 单测（V3.29.19 起视频与音频共用）——目标不存在直接移动、未授权覆盖拒绝且两份文件不动、NTFS 原子替换、Replace 不可用时备份回退、移动失败回滚旧文件、备份前提失败时旧文件原地不动、源缺失拒绝发布；V3.29.48 起再补跨卷覆盖与跨卷新建两条（先复制到目标卷的 `.fbe-stage-*` 再改名，断言内容正确、源已清、无 stage/备份残留），目标卷由 `[IO.DriveInfo]` 自动探测、单卷机器打印 SKIP；V3.29.121 再补清单事务三件套（`Backup-ManifestBeforePublish` / `Restore-ManifestBackup` / `Complete-ManifestPublish`）：成功发布清备份、失败且旧产物回滚到位时两份旧清单都放回、目标被换成别的文件时不恢复、目标缺失时备份保留、无旧清单时事务为空、重复/缺失路径去重跳过，以及两个引擎"发布前备份、失败恢复、成功清理、不再发布前直接删"的接线断言；V3.29.139 再补按目标哈希命名 stage、发布前清理同目标遗留 `.fbe-stage-*`（不碰其它目标）并写 `publish-stale-stage-removed` 事件，23 项断言、不需要 FFmpeg
- `Test-Publish-RealVolume.ps1`：真实卷发布回归（V3.29.123）——直接在两块真实卷上跑 `Publish-FileAtomically` 与清单事务（不开启强制回退）：另一块 NTFS 卷验证真实跨卷的新文件发布、覆盖自动回退与清单事务；FAT32/exFAT 卷验证同卷新文件、同卷覆盖、强制回退、真实跨卷 → FAT 回退与清单事务。可传 `-CrossVolumeRoot` / `-FatRoot` 指定卷；找不到对应卷（或非 Windows）时该节打印 SKIP 并跳过，不伪装通过；10 项断言
- `Test-Stub-TargetFramework.ps1`：测试桩目标框架选择回归（V3.29.123）——目标框架只跟项目声明的 `TargetFramework`（`net10.0`），不看已装运行时最高主版本（.NET 11 运行时 + SDK 10 不再生成 `net11.0` 桩）；覆盖 SDK 10 正常、只有 SDK 11 不自动抬高、SDK 9 明确失败、缺项目文件回退 `global.json`、带 OS 后缀 TFM 拒绝，以及六个桩脚本都改用公共函数的静态接线；10 项断言
- `Test-Video-Module-Split.ps1`：视频引擎职责模块拆分边界回归（V3.29.124，16 项）——入口零函数定义且顶层点源 `lib\video`；11 个模块文件清单、UTF-8 BOM、语法、顶层只有函数定义且无 `param()`；91 个函数职责归属不丢不重；真实点源后全部可从 `lib\video` 解析
- `Test-Overlap-Verify.ps1`：V3.29.134 编码/校验重叠流水线回归（41 项）——独立 runspace 异步校验成功/失败与日志事件回放、临时文件清理、`Complete-PendingOverlap` 注入与槽位清理、入口开关与 AMF 快编码门禁静态接线；V3.29.141 追加 QP 防延迟收口串值、收益门槛提前后的归因清零、共享取消标志杀子进程与 `Stop-PendingOverlap` 中断收口；V3.29.147 追加 `New-VideoJob` 保留 sample 指纹/锁内跳过标记/源读锁句柄断言；V3.29.142 改为显式任务对象 `New-VideoJob`（AST 校验字段表/makeJob 调用点一一对应）、编码循环提前发布非阻塞检查、队列 `VideoOverlapVerify` 开关静态接线
- `Test-Image-Module-Split.ps1`：图片引擎职责模块拆分边界回归（V3.29.125，14 项）——入口零函数定义且顶层点源 `lib\image`；11 个模块文件清单、UTF-8 BOM、语法、顶层只有函数定义且无 `param()`；51 个函数职责归属不丢不重；真实点源后全部可从 `lib\image` 解析
- `Test-Audio-Module-Split.ps1`：音频引擎职责模块拆分边界回归（V3.29.125，14 项）——入口零函数定义且顶层点源 `lib\audio`；6 个模块文件清单、UTF-8 BOM、语法、顶层只有函数定义且无 `param()`；24 个函数职责归属不丢不重；真实点源后全部可从 `lib\audio` 解析
- `Test-Gpu-Module-Split.ps1`：GPU 计数器职责模块拆分边界回归（V3.29.125，14 项）——入口零函数定义且顶层点源 `lib\gpu`；2 个模块文件清单、UTF-8 BOM、语法、顶层只有函数定义（仅允许 `Get-GpuRunStatistics` 内嵌 `Get-ColumnStats`）且无 `param()`；14 个顶层函数职责归属不丢不重；`-LibraryOnly` 装载后全部可从 `lib\gpu` 解析
- `Test-Common-Module-Split.ps1`：公共库职责模块拆分边界回归（V3.29.125，15 项）——`lib\Fbe.Common.ps1` 兼容入口零函数定义且顶层点源相对 `lib` 的 `common` 目录（不是错误的 `$PSScriptRoot "lib\common"`），保留 `$script:ManifestSignatureFields`/`$script:ManifestBackupSuffix`；6 个模块文件清单、UTF-8 BOM、语法、顶层只有函数定义且无 `param()`；25 个函数职责归属不丢不重；真实点源后全部可从 `lib\common` 解析
- `Test-RepairManifest-Roundtrip.ps1`：伪造 V3.14 图片清单跑 `Repair-ResumeManifest.ps1`，验证补写不改写既有 ISO 日期字段（`.0000000Z` 原样保留）、产物大小缺失时判 `SKIP_OUTPUT_SIZE_UNKNOWN` 且清单字节不变，11 项断言（V3.29.36 追加：崩溃残留的孤儿 `<清单>.<8 位十六进制>.partial` 超过 1 小时的下次修复即被清走、1 小时内的活文件不动）、不依赖 FFmpeg/vips
- `Test-Repair-LegacyDirs.ps1`：修复工具跟随历史清单目录的回归（V3.29.63，配合 ARCHITECTURE §4.5 读取链）——不加 `-FollowLegacyDirs` 时行为不变（只扫 `-Path` 给的目录）；加开关后沿 `<主目录>\.legacy-dirs.txt` 把链上三份清单都收进报告、控制台报出跟随了几个目录；`-WhatIf` 一份都不改；实跑给历史目录里的清单补 `sourceSha256`/`fingerprintMode`/`fingerprintBackfilledUtc` 并留 `.bak` 备份；链里写自身目录、大小写变体、尾随分隔符、重复行、空行、`#` 注释都不重复处理；列到的目录不存在只告警不中断；`-Path` 传单个清单文件时开关不起作用，13 项断言、不依赖 FFmpeg/vips
- `Test-Audio-Routing.ps1`：音频引擎探测与预设路由回归——参数块定义（`-OutputMode`/`-Preset` 白名单与默认值）、WAV→`PLANNED`/flac、有损 MP3→`SKIPPED_ALREADY_LOSSY`、裸 FLAC→`SKIPPED_ALREADY_OPTIMAL`、损坏文件→`SKIPPED_UNSUPPORTED` 且 Reason 带原因、attached_pic 封面 MP3 不算视频流、MKA 双 FLAC 轨→`PLANNED` 且 `AudioTracks=2`、本工具产物（`.archive.flac` 等）不进候选、`portable-aac`/`compact-opus`/`preserve` 路由、external 缺 `-OutputPath` 与 source+`-OutputPath` 同传均拒绝，15 项断言
- `Test-Audio-Encode.ps1`（34 项）：音频引擎编码/验证/发布回归——external archive 镜像目录产物 `<base>.archive.flac`、CSV 行 `COMPLETED` + `OutputBytes`/`GainPercent`、sidecar 字段齐全（`outputMode`/`preset`/`runId`/`validationLevel=FULL_DECODE` 等）、测试侧独立 framemd5 源/输出一致、CSV/JSONL/summary 三件套；原样重跑→`SKIPPED_EXISTS` 字节不变、删 sidecar 重跑→`SKIPPED_UNTRACKED_EXISTING` 不覆盖且 exit=1；`-Overwrite` 覆盖发布（产物内容更新、sidecar 跟着换、无备份残留）；source 模式产物落源目录；`-AudioMinGainPercent 99`→`SKIPPED_LOW_GAIN` 零产物、白噪声 FLAC 变大→`SKIPPED_LOW_GAIN`+`LargerThanSource=True`；1MHz WAV 编码失败→`FAILED` exit=1 且只清本 RunId 的 partial（decoy 幸存）；`portable-aac`→`<base>.portable.m4a` 发布；MKA 封面→输出 FLAC 保留 attached_pic；编码期间把源换成"同字节数、同 mtime"的另一段音频→`FAILED`（Reason 含"编码期间源文件已变化"）且零产物；源目录下无清单同名产物 `-Overwrite` 不覆盖、`-ReplaceUntracked` 才替换；`-ManifestDirectory` 集中清单且产物旁无 sidecar，V3.29.34 追加 `-ResumeFingerprint metadata` 续跑复用、sidecar 不记哈希、切回 `hash` 判 `SKIPPED_STALE_EXISTING`；批量首文件必失败→其余照常编码、报表 3 行（per-file 隔离）＋集中清单用例的首跑退出码必须为 0（V3.29.105：首跑失败时给出错误首行，而不是只报"旁车=False"），V3.29.147 追加 `-ResumeFingerprint sample` 续跑复用/同大小同 mtime 篡改 stale/切回 hash 判 stale/hash 清单在 sample 下复用，以及 hash 口径源读锁（持锁跳 `publish-source-rehash-skipped`、外部写入被挡、写占用记 `source-lock-unavailable`），34 项断言
- `Test-Manifest-Chain.ps1`：清单读取链回归（V3.29.53 起，V3.29.59 补冲突规则）——三个引擎各跑六遍：旧主目录压一次（清单落旧目录）→ 换新主目录并把旧目录写进 `<新主目录>\.legacy-dirs.txt`（必须 `SKIPPED_EXISTS`、产物字节不变、新目录不补写清单）→ 换成没有历史链的空目录（必须回到 `SKIPPED_UNTRACKED_EXISTING`）→ 历史链里两份副本互相矛盾（改一个判据字段：必须 `SKIPPED_UNTRACKED_EXISTING`、不得判成可复用、必须留下 `file-skip-manifest-conflict` 事件、产物字节不变）→ 两份副本逐字一致（仍要 `SKIPPED_EXISTS`，一致的副本不能被误报成冲突）→ 当前主目录里有清单（`SKIPPED_EXISTS` 且不报冲突，主目录优先），60 项断言，需要 FFmpeg + vips
- `Test-Engine-Contract.ps1`：引擎契约头回归（V3.29.54，R3/§4.6）——三个引擎各跑三遍：首跑（逐文件 `SUCCESS`/`COMPLETED`）、再跑（`SKIPPED_EXISTS`）、坏输入（不报成功），每次都要 `result.json` 带 `schemaVersion=1` + `engine`，且 `progress.jsonl` **每一行**都带这两项（跳过与失败路径同样要求，否则队列会把它们当旧引擎），42 项断言，需要 FFmpeg + vips
- `Test-Queue-Machine-Interface.ps1`：三引擎队列机器接口回归——视频/图片/音频各自传 `-QueueJobId` + `-QueueProgressPath` + `-QueueResultPath` + `-CancelFilePath`：progress JSONL 字段齐全且 percent 单调不减、result JSON `completed`/`exitCode=0`/`jobId` 一致；`QueueJobId` 为空时即使传了路径 + 预置取消文件也不写 progress/result、退出码与 CLI 完全一致；音频编码中途落 cancel 文件 → `exit=90` + `status=cancelled` + 0 个 `.partial.` + 源文件 SHA-256 不变；progress 目录不存在 → 退出码不受影响 + 事件流记 `queue-progress-write-failed`；result 目录不存在 → 真实退出码与产物不受影响；V3.25.0 追加 `-InputListPath` 列表模式（注释/空行/重复条目忽略、result `files[]` 给出逐文件结果）与 `-InputPath`/`-InputListPath` 互斥（同时给或都不给都在启动即报错退出）；V3.25.1 追加 `-MirrorRoot` 五项断言（同批含子目录的产物布局、单独跑子目录文件仍落同一相对路径、不给根时退回自动根作对照、根不是祖先时报错、目录模式传根报错），38 项断言。
- `Test-Queue-History.ps1`：已处理文件列表与检索回归（V3.29.50）——构造一份快照（当前批次 + 2 个历史批次、4 个终态段）后跑 `fbe-queue history`：只收终态段、当前批次与历史按 Id 去重、按完成时间新→旧、`--status skipped` 的前缀语义、路径关键字 / `--batch` / `--kind` / `--mode` / 时间窗、`--limit` 截断、`--json` 的 ratioPercent/seconds/inputs 字段口径、表格列与空结果提示、非法 `--since` 报用法错，14 项断言、秒级完成
- `Test-Publish-Bundle.ps1`：随包发布回归（V3.29.61，R4/§4.8）——在临时目录里真发一遍 `-Bundle -Zip`：`engine\` 里三引擎 + `Measure-Gpu-Counters.ps1` + `lib\Fbe.Common.ps1` + 两份 profile 表 + `VERSION.txt` 齐、`publish-info.txt` 记 `bundle: true` 且每个文件一行 SHA-256 对得上、不写 `fbe-repo.txt`（目标目录里上一版留下的旧指针要清掉）、分发件 `fbe-queue-add.cmd` 只在 exe 旁边不在 `engine\` 里；再把 zip 解到临时目录、清空 `FBE_REPO`、cwd 挪到仓库外跑 `selftest --engines`：必须 0 FAIL 且 PASS+SKIP 等于 `SelfTest.EngineCheckCount`（不传 `--repo`，只能靠 `<exe>\engine`）；负例把 `engine` 挪走，必须非 0 退出并说"找不到引擎脚本目录"；**再用解压出来的 exe 真跑一版**（ffmpeg 现造 1 秒 320x240 样片 → 无人值守 `video <目录> -y --here`，`--state-dir` 隔离，断言产物落盘且事件流里有 `segment-finish` + `completed`）；**并且用解压出来的 `engine\Compress-Video.ps1` 开 `-GpuUtilObserve` 真跑一版**（V3.29.119：漏打包 GPU 计数脚本会在这里现形）；最后验不带 `-Bundle` 的老行为不变（写指针、不建 `engine\`、`bundle: false` 且没有哈希行），23 项断言，需要 dotnet SDK 10
- `Verify-Bundle-OnNewMachine.ps1`：把 `-Bundle -Zip` 的产物拷到另一台 Windows 上跑的解压即用验证——前置条件（pwsh 7、PATH 里的 ffmpeg、zip 不是空壳，libvips 有就算通过、没有就记 SKIP）、解压到带空格与中文的目录、随包 `selftest --engines`、再真压一个 4 秒合成样片并检查产物/CSV/JSONL；22 项断言
- `Verify-RemoteSmb.ps1`：手动远端 SMB 回归（不随 `Test-*.ps1` 自动跑，`-ShareRoot` 指定可写 UNC）——基础读写、跨卷新建/覆盖、同卷覆盖（Replace 成功或回退均按事件自适应断言）、断链遗留 stage 清理只清同目标、孤儿备份恢复、远端清单事务，7 项检查；V3.29.139 在 Windows → WSL2 Samba 4.23 共享实测 7/7 PASS
- `LOGGING-AND-PROGRESS.md`：日志与进度操作速查
- `docs/QUICKSTART.md`：**快速使用（5 分钟）**——脚本直调 / CLI / TUI 三入口的最小命令、TUI 模式与输出根、按键表、跑完怎么自检
- `docs/USAGE.md`：**使用文档**——只讲怎么用（场景选型、干跑、按内容选档、结果查看、续跑、排错速查、验收清单），参数全表与设计取舍仍在本 README
- `docs/TROUBLESHOOTING.md`：**排障手册**——"某文件为什么没出产物"的固定定位顺序（队列 → 作业 → 引擎 → FFmpeg 四层证据链）、没进批次/跳过/失败三类判定树、状态码读法、预估与收益门槛的关系、标准复现动作，以及 4K60 源被判跳过的完整复盘
- `docs/CLI-AND-TUI-USAGE.md`：**CLI 与 TUI 使用文档**——按任务给命令、退出码约定、队列机器接口；引擎脚本本身无交互，交互前端是 `queue/` 下的 `fbe-queue`
- `queue/README.md`：**队列前端 `fbe-queue` 使用与设计说明**（`queue/`，.NET 10 + Terminal.Gui）——常驻队列、模式预设（含混合模式）与输出根、分块派发、镜像根、保留策略与自检命令；代码地图见 `docs/CODE-MAP.md` §11
- `docs/PRD-V3.26.0-MIXED-BATCH.md`：**混合模式 PRD**——一个批次同时装视频/图片/音频的目标、规则（R0/R1/R3/R5/R8）、数据模型、交互与验收
- `docs/MIXED-BATCH-FLOW.md`：**混合批次流程图**——入队判定、派发循环、段状态机、端到端时序（Mermaid）
- `CHANGELOG.md`：版本变更记录
- `docs/REVIEW-HISTORY.md`：审查记录合并版——V3.8 到 V3.11.0 的每轮发现、处理与仍然开放的已知限制；§8 是图片方案复核

## 0. 模式速选（该用哪个）

八种模式在 `queue/modes.json` 里是一份数据，改 JSON 就换 profile、收益门槛与 AMF QP，不必改代码。下表把"素材长什么样"直接对到模式和档位；数值取自 `modes.json`、`image-profiles.json` 与引擎默认值。

| 素材 / 目标 | 模式 | 要动的参数或档位 |
|---|---|---|
| 手机、相机实拍 | `video` | 默认即可（AMF CQP 24/26）；要压体积再加短边像素预算 |
| 影视剧、下载片 | `video-movie` | 默认即可（AMF CQP 22/24） |
| 动漫（常带 10-bit） | `video-anime` | 沿用 movie 的 profile 与 QP；别强制 AMF，10-bit 源会整片跳过 |
| 动漫归档（1080p 高码率源） | `video-anime-archive` | 钉 x265 + movie profile（CRF 21）；同质量比 AMF 省四成体积，代价是慢 5–10 倍（V3.29.117） |
| MMD、渲染动画 | `video-mmd` | 默认即可（AMF CQP 24/26） |
| 照片 | `image` | `-Profile photo`：JPEG Q85、WebP Q82，有损换体积 |
| 截图、UI、图表 | `image` | `-Profile graphics`：PNG compression 9、WebP 无损、JPEG 直通不重编码 |
| 无损归档 | `audio` | 默认 `archive`：FLAC compression_level 8，收益不到 2% 不发布 |
| 要播放器兼容 | `audio` | `-Preset portable-aac`（192k） |
| 追求最小体积 | `audio` | `-Preset compact-opus`（96k） |
| 视频、图片、音频混在一处 | `mixed` | 一条命令分派三引擎，输出镜像根钉死 |
| 先看会做什么 | 任意模式 | `-WhatIf` 只探测与路由；队列侧用 `fbe-queue preflight` |
## 1. 自动分辨率识别与默认编码标准

脚本通过 FFprobe 自动识别宽、高、帧率、像素格式、位深和色彩元数据，并结合旋转后的显示尺寸长边与短边，将 SD、720p、1080p、1440p、4K 归入五档（如 1920x800 电影裁切仍归入 1080p 档，1440x1080 非方形像素也不会误归为 720p）。**默认保留源分辨率**，不把 720p 放大、不自动把 4K 降为 1080p。各内容类型 CRF 维持一致，不因分辨率机械改变 CRF；分辨率越高，编码速度通常越慢、输出体积通常越大。

| 类型 | CRF | Preset | x265 参数 | 输出位深 |
|---|---:|---|---|---|
| 实拍 | 22 | slow | aq-mode=3 | 保留 SDR 源 8/10-bit |
| 电影 | 21 | slow | aq-mode=3 + psy-rd=1 | 保留 SDR 源 8/10-bit |
| MMD | 20 | slow | aq-mode=3 + psy-rd=1.5 + psy-rdoq=1 | 保留 SDR 源 8/10-bit |

AMF 默认 `balanced + CQP QP I/P=24/26`，这是速度/质量的初始配置，不等同于 x265 CRF 21。CQP 只认 QP：`-CRF`/`-Preset` 不进 AMF 码流，`-Profile` 通过 profile→QP 映射生效（`live`/`mmd` 24/26、`movie` 22/24）；显式传了 `-CRF` 却走 CQP 时，日志会记一条 `amf-crf-ignored` WARN（整批一次），要按 CRF 走请加 `-AmfRateControl qvbr` 或 `-Encoder x265`。`-AmfQuality speed|balanced|quality` 控制 AMF 编码偏好；`-AmfQpI/-AmfQpP` 独立控制 CQP。x265 回退仍默认 `pools=8:frame-threads=2`。硬件编码会减少软件编码耗时，但不保证每个视频都比源文件小，因此默认 `-MinGainPercent 5`：真实输出不足 5% 收益时不发布。

| 输入格式 | 默认路径 | 输出格式 | 行为 |
|---|---|---|---|
| SDR 8-bit 4:2:0 | AMD AMF `hevc_amf` | HEVC Main / NV12 或 YUV420P | GPU 硬件编码 |
| SDR 10-bit 4:2:0 | x265 | HEVC Main10 / yuv420p10le | 保留 10bit |
| SDR 4:2:2 / 4:4:4、12-bit 或未知像素格式 | — | — | 保护性跳过，避免隐式色度/位深损失 |
| HDR10（PQ + BT.2020 + 10-bit 4:2:0） | x265 Main10 | 同源位深 | **直通**：重写 VUI + mastering-display/MaxCLL SEI，不缩放不色调映射 |
| HLG / Dolby Vision / 只有 HDR 侧数据但无 PQ transfer | — | — | 保护性跳过（DV 需 RPU 直通、HLG 未实测） |
| BT.2020 + 明确 SDR transfer（例如 bt709） | 按源位深 x265 Main/Main10 | 同源位深 | 允许编码，保留 BT.2020 primaries / matrix / transfer VUI |
| BT.2020 + transfer 缺失/未知 | — | — | `SKIPPED_AMBIGUOUS_BT2020`，保护性跳过 |
| 隔行视频（field_order 为 tt/bb/tb/bt） | bwdif 软件滤镜 | 按场序去隔行后编码 | `-InterlacePolicy auto` 默认启用；`skip` 可恢复保护性跳过 |
| field_order 为 unknown/缺失 | 自动 `idet` 探测（默认开） | 判为隔行则 bwdif 去隔行，判为逐行则直通 | `-InterlaceProbeSeconds 2` 控制每窗时长；`0` 关闭探测并退回"按逐行 + 告警"；`-SkipExistingHEVC` 命中（已是 HEVC 且无需缩放）时直接跳过、不再探测（V3.29.146） |
| 扩展名像视频但 ffprobe 判定不是媒体（代码文件 `.ts`、截断下载的 `.mpe` 等） | — | — | `SKIPPED_NOT_MEDIA`，跳过但不计入失败，退出码不受影响 |

> V3.29.112 起，HDR 源（含被跳过的 HLG / DV / 只有侧数据）会在 CSV 的 `HdrKind`/`HdrMasterDisplay`/`HdrMaxCll` 三列、清单的 `hdrKind`/`hdrMasterDisplay`/`hdrMaxCll` 三字段、以及 `hdr-detected` 事件里留下只读标注。这三个值只用于报表与排查，不参与 `encoderParamHash`，不影响复用判定，也不改画面；SDR 源的 `HdrKind` 记 `sdr`、后两列为空。

### 估时与输出位置

- `-EstimateSampleSeconds 8`（默认）会在正式编码前用当前编码器/画面滤镜/流策略做短样本试编码，记录 `EstimatedEncodeSeconds`、预计文件大小、预计缩减比例、批次剩余时间与预计完成时间。
- `-EstimateSamplePoints 3`（默认）决定取几个窗口：600 秒及以上长片才用 3 点，分别落在 10% / 50% / 90% 处，体积取**中位数**外推，避免片头第一帧的静态标题卡（体积很小）或片头动作戏（体积很大）单独决定整部片的预估。实测同一批素材，单点预估是实测值的 0.50–1.49 倍，三点中位数把体积误差压到 −6.4% / +10.9%；5 分钟以内的短片仍可能偏 20% 以上，因为 6 秒窗口之间本身能差 5 倍（见 `Performance-Estimates.md` 第 15 节）。**V3.29.132 起 10 分钟（600 秒）以下短片固定降为 1 点**：几分钟的片子做 3 点 × 8 秒的固定开销占比仍可观，单点 + 0.5–1.5 倍体积误差带更划算；`event encode-time-estimate` 带 `shortClipCapped` 标明是否触发。
- 采样不会比编码还贵：媒体预算按片长的 15% 封顶，真正的闸门是**采样成本不超过本片预计编码耗时的一半**——用已测速度与启动开销判断，不够就提前收手（事件 `sampleStoppedEarly`）。长片因此能采多点，10 分钟以下短片固定单点；设 `-EstimateSamplePoints 1` 即单点，`-EstimateSampleSeconds 0` 关闭采样。同一批已有完成文件时，后续队列 ETA 优先采用本批实测吞吐量（`encode-time-estimate` 事件 `throughputSource=history`），只有首批文件才用当前样本外推。
- 耗时预估扣除启动开销：每个窗口是一次独立进程，固定成本（进程启动、解复用、编码器初始化）先用两次极短探针量出来（按编码器缓存，整批只量一次），再从耗时里扣掉。实测 AMF 路径偏差从 −31%～−44%（估得比实际慢）收敛到 +11%～+12%；x265 slow 仍偏乐观约 35%，按 ±40% 看待。
- `-OutputMode external`（默认）维持原有外部 `-OutputPath`；`-OutputMode source` 将每个输出写到源文件所在目录，统一命名为 `原名.hevc.mp4`，清单为 `原名.hevc.mp4.ffmpeg-batch.json`，日志/CSV/JSONL/summary 默认落在 `%LOCALAPPDATA%\FFmpegBatchEncoder\logs\video\<runId>`（V3.25.15 起，`-LogDirectory` 可改）。两种模式不能同时传 `-OutputPath`。
- 源目录模式默认排除 `*.hevc.mp4` 与残留的 `*.partial.mp4(.estimate.mp4)`，避免递归重跑时把自己的产物再次当成源；真实源文件若确实以 `.hevc.mp4` 结尾，可用 `-IncludeHevcNamedSources`。这条名字过滤只作用于源目录模式：外部输出模式里一个恰好叫 `xxx.partial.mp4` 的用户文件仍是正常源，不会被静默丢掉。两种模式下被排除的数量都会写一条 `已排除 N 个本工具产物或残留文件` 的关键行，避免"为什么扫到 0 个文件"没有答案。
- `-Plan` 与 `-OutputMode source` 同时使用时**不写源目录**：计划报表与日志落在 `%TEMP%\ffmpeg-batch-encoder-plan-<时间戳>`，启动时打印路径（干跑不该在片库里留下 `_logs`）。
- 预估收益提前跳过是可选的 `-SkipIfEstimatedGainBelowThreshold`，默认关闭，因为片头短样本不能代表整部电影。最终发布前的实际收益门槛默认 5%，与预估无关。

### 多分辨率预估

以下 FPS 是单任务 x265 Slow、默认线程池 8 的容量规划估算，不是实机实测承诺。竖屏与电影裁切素材按画面长边分类。具体区间、码率和每小时体积预算见 [Performance-Estimates.md](./Performance-Estimates.md)。

| 源分辨率 | 实拍 CRF22 | 电影 CRF21 | MMD CRF20 |
|---|---:|---:|---:|
| 720p | 35–70 FPS | 30–60 FPS | 32–65 FPS |
| 1080p | 22–45 FPS | 18–36 FPS | 20–40 FPS |
| 1440p | 12–27 FPS | 10–22 FPS | 11–24 FPS |
| 4K/2160p | 5–12 FPS | 4–9 FPS | 5–10 FPS |

CRF 是恒定质量目标，不是固定码率或固定压缩比。输出体积和压缩比例要以真实样片及 CSV 报告为准；颗粒电影、低照度噪点和复杂 MMD 可能明显超过估算。对已经很省的源（低码率 H.264、动画），重压后输出可能反而变大：本版本默认 `-MinGainPercent 5`，实测缩减不足 5%（包括变大）时状态为 `SKIPPED_NOT_SMALLER`，临时文件被删除、不发布，源文件保持原样。显式 `-MinGainPercent 0` 可恢复旧行为：有效文件即使更大也会发布并记录 `output-larger-than-source` 告警。

## 2. 速度估计与校准

速度表仅用于夜间任务容量规划，尤其 4K 与 60fps 素材误差会很大；当前工程默认限制 x265 线程池为 8 个工作线程、frame-threads 为 2，与不限制线程的公开跑分不能直接比较。`Benchmark-Profile.ps1` 默认使用与主脚本相同的 `pools=8:frame-threads=2`，因此它的结果可用于估算本工程夜间批次的实际速度。实际速度取决于 preset、分辨率、帧率、源编码解码成本、片源复杂度、温度、功耗和内存。必须用 `Benchmark-Profile.ps1` 在目标机器、目标素材上实测后再估算批次时间。

用自己的素材校准（建议每类取典型样片，选有代表性的片段；默认从 5 分钟处截取 180 秒）：

```powershell
.\Benchmark-Profile.ps1 -InputFile "D:\Videos\Live\sample.mp4" -Profile live -Encoder x265
.\Benchmark-Profile.ps1 -InputFile "D:\Videos\Movies\sample.mkv" -Profile movie -Encoder x265
.\Benchmark-Profile.ps1 -InputFile "D:\Videos\MMD\sample.mp4" -Profile mmd -Encoder x265
```

一次对比三组 CRF/配置：

```powershell
.\Benchmark-Profile.ps1 -InputFile "D:\Videos\sample.mp4" -Profile all -Encoder x265 -Start "00:05:00" -SampleSeconds 180
```

样片不足 8 分钟时，脚本会在未显式给 `-Start` 且默认 5 分钟起点无法截取完整样片时自动回退到 `00:00:00`；显式起点越界会报错，负起点会被拒绝。请求的 `-SampleSeconds` 若超过起点后的剩余片长，会自动截到文件结尾，并以实际样片时长计算进度/ETA。Benchmark 的旋转 90°/270°、SAR 显示尺寸、缩放尺寸和色彩标签与主脚本保持一致；`-MaxHeight` 仅允许 0/720/1080/1440/2160。`-KeepSamples` 保留测试片段（默认删除，只留日志和 CSV）。报告记录样片路径、Profile/CRF/Preset/Encoder、`RateControl`/`QualityTarget`/`QpI`/`QpP`、`X265Pools`/`X265FrameThreads`、旋转角度、请求/实际样片时长、实际编码帧数、FPS、实时倍速、每小时源视频预计耗时、测试片段体积、总码率和压缩比。x265 行的 `RateControl` 是 `CRF`、Qp 两列留空；AMF 行是 `CQP` 并把实际 `qp_i`/`qp_p` 写进 `QpI`/`QpP`，这样同一张表里不会把 AMF 的 QP 与 x265 的 CRF 当成同一单位。EncodeFPS 优先用 FFmpeg progress 的实际 frame 计数计算，缺失时才回退到输出时长×平均帧率。Benchmark 只接受 SDR 8-bit 4:2:0（`yuv420p`/`yuvj420p`/`nv12`）；10-bit、4:2:2、4:4:4、PQ/HLG、HDR side data、Dolby Vision，以及 BT.2020 transfer 缺失/未知的样片会被拒绝；BT.2020 primaries + 已知 SDR transfer 可以接受。full-range `yuvj420p` 会显式保留 full-range 标签。10-bit SDR 的实际速度请用主脚本 `Compress-Video.ps1` 的 Main10 路径实测。若 FFprobe 未提供源视频流码率，则不会伪造压缩比。用同一片段比较，才能比较不同 profile 的耗时。

AMF 快速模式基准：

```powershell
.\Benchmark-Profile.ps1 -InputFile "D:\Videos\sample.mp4" -Profile all -Encoder amf-hevc
```

AMF 估算速度约 60–150 FPS 仅作为试跑容量规划，实际依赖驱动、FFmpeg AMF 支持、解码瓶颈和质量参数。RX 6650 XT 实测（6 秒 640×360 SDR、QP 20–24）主脚本 441–455 FPS / 17.6–18.2× 实时，基准脚本 205–241 FPS / 8.2–9.6× 实时；小分辨率数字不能直接外推到 1080p/4K。AMF 的 QP 数字不等于 x265 CRF，不能用相同数字判断同质量或同体积。

基准脚本有自己的一套超时（与主脚本互不共享）：`-StallTimeoutSeconds`（默认 600，0=关闭，须 ≥3×`-ProgressRefreshSeconds`）管单组基准编码的进度静默，触发时记 `benchmark-stalled`、终止进程树并删掉半成品样片，不会留下 `bench-*.mp4`；`-ProbeTimeoutSeconds`（默认 120，0=关闭）管样片探测。报告、样片与日志直接写在 `-OutputDirectory`（默认 `.\benchmark-results`）下，可用该参数改到归档盘上，方便 `Search-Logs.ps1 -Root` 统一检索。

## 3. 获取代码、安装和环境检查

```powershell
git clone https://github.com/libai4hao/ffmpeg-batch-encoder.git
cd ffmpeg-batch-encoder
```

安装包含 `ffmpeg.exe`、`ffprobe.exe`、`libx265` 的 Windows FFmpeg 构建，将 `bin` 目录加入 PATH，重新打开 PowerShell。

三个引擎启动时会点源 `lib\Fbe.Common.ps1`（公共函数只此一份），所以**必须整个仓库目录一起拷贝**：只把 `Compress-Video.ps1` 之类的单个脚本拿到别处会在启动时直接抛"缺少公共库"。队列前端同样按"引擎 + `lib\Fbe.Common.ps1` 同时存在"判定仓库根。

```powershell
Set-ExecutionPolicy -Scope Process Bypass
ffmpeg -version
ffprobe -version
ffmpeg -hide_banner -encoders | findstr /i "libx265 hevc_amf"
.\Test-Environment.ps1
.\Test-Environment.ps1 -Sample "D:\Videos\sample.mp4"
```

必须装有 `libx265` 才能使用视频主流程。图片流程是另一套依赖，需要 libvips（见 §9）；不需要图片就别装，`Test-Environment.ps1` 也不检查它。环境检查会运行一段 64×64 的超短测试，验证 `-progress pipe:1`、`-fps_mode`（FFmpeg 5.1+）和 `-stats_period` 这些主脚本实际使用的参数；`hevc_amf` 是可选项，会用 320×240、3 帧实际初始化一次（64×64 会被 AMF 直接拒绝，用小帧探测会把可用显卡误报成不可用）。建议首次使用先运行 `Test-Regression.ps1`，它会在 TEMP 创建唯一测试目录，成功后自动清理；失败时保留现场。若传入自定义 `-WorkDirectory`，必须是空目录，默认不会自动删除；只有额外指定 `-CleanupWorkDirectory` 才会在成功后清理。`profiles.json` 是便于查看/版本管理的参数清单，目前不是运行时配置文件，修改 JSON 不会自动改变 PowerShell 脚本内的编码参数；但三者必须一致，`Test-Profile-Consistency.ps1` 会在不一致时报错。AMF 具体参数以当前 FFmpeg 编码器帮助为准：

```powershell
ffmpeg -hide_banner -h encoder=hevc_amf
```

V3.8.4 起 AMF 只传 `-qp_i`/`-qp_p`，不再传 `-qp_b`（hevc_amf 没有这个选项，旧版会让每个文件在参数解析/初始化阶段失败）；环境检查会实际初始化一次 `hevc_amf`，能区分“编码器存在”和“设备可用”。V3.8.7 起主脚本与基准脚本的 AMF 路径均已在 RX 6650 XT 上端到端验证（输出 HEVC Main、`hvc1`、8-bit 4:2:0，完整解码通过）。

首次部署建议执行自动回归：

```powershell
.\Test-Regression.ps1
# 保留失败/成功测试现场，便于检查：
.\Test-Regression.ps1 -KeepWorkDirectory
```

```powershell
# 音轨直拷/转码、字幕 mov_text、旋转输出尺寸：
.\Test-Audio-Subtitles-Rotation.ps1
```

```powershell
# 中文标点/全角扩展名文件名：
.\Test-Filename-Punctuation.ps1

# Benchmark 与主脚本几何/样片边界一致性：
.\Test-Benchmark-Profile.ps1

# 挂起看门狗（需要 dotnet SDK 编译挂起桩；仅有运行时时自动跳过）：
.\Test-Stall-Watchdog.ps1

# stderr 流式落盘（需要 dotnet SDK；强杀 pwsh 进程树后 ffmpeg 日志仍须保留已产生的 stderr）：
.\Test-Stderr-Streaming.ps1

# 编码前哈希后台化（需要 dotnet SDK；4 GB 稀疏源 + 挂起桩，断言 ffmpeg 启动后引擎仍在算哈希）：
.\Test-Source-Hash-Background.ps1

# 解码验证超时（V3.9，需要 dotnet SDK；桩只挂起 -f null 全解码，其余转给真实 FFmpeg）：
.\Test-Verify-Timeout.ps1

# 探测超时（V3.10，需要 dotnet SDK；桩是永不返回的 ffprobe）：
.\Test-Probe-Timeout.ps1

# Benchmark 挂起看门狗（V3.10，需要 dotnet SDK；桩只打一行进度就挂住）：
.\Test-Benchmark-Stall.ps1

# 日志/JSON 落点（V3.25.15：默认目录、显式 -LogDirectory、不可写降级）：
.\Test-Log-Directory.ps1

# 随包发布（V3.29.61：-Bundle 的形状与哈希、解压到干净目录跑 selftest --engines、缺 engine 不许静默通过）：
.\Test-Publish-Bundle.ps1

# 故障注入（V3.25.15：输出目录拒写、UNC 断链、目标文件被独占锁定）：
.\Test-Fault-Injection.ps1

# Profile 三处定义一致性（V3.10.1，静态解析，不需要 FFmpeg）：
.\Test-Profile-Consistency.ps1
```

测试会检查 720p/1080p 原尺寸保留、1440p/4K 限高缩放、1440×1080 SAR 规范化、full-range yuvj420p、SDR Main10、BT.2020 SDR/未知 transfer 处理、HDR PQ 保护性跳过、被跳过文件仍有 ResolutionClass、CSV UTF-8 BOM、新清单的 encoderParamHash/audioPolicyVersion、完整解码、第二次运行清单匹配，以及“FFmpeg 版本变化 + 输入目录移动”后仍识别 8 个已验证输出。`Test-Audio-Subtitles-Rotation.ps1` 另外覆盖 AAC/AC3 直拷、FLAC→ALAC、float PCM→AAC（立体声约 192k、单声道约 128k）、SRT→mov_text、旋转 90° 输出 240×320。`Test-Filename-Punctuation.ps1` 覆盖 `。mp4`/`．mp4`/中文标点 + 正常 `.mp4`、空格直接接 `mp4`、MTS/MPEG/3GP 扩展名、带 `[ ]` 的输入/输出/嵌套目录，以及 `-Overwrite` 二次发布，共 11 个文件。`Test-Benchmark-Profile.ps1` 覆盖旋转 90° 后限高到 1080p 的输出尺寸、短样片自动回退起点及按剩余时长截取、FFmpeg 实际帧数/FPS 报告、4:2:2 输入拒绝。V3.8.7 已在 RX 6650 XT 主机上把这四个集成测试和 AMF 主脚本/基准实跑全部执行通过；测试仍只代表当前 Windows/FFmpeg/驱动组合，换驱动或换 FFmpeg 构建后建议重跑。

### 一键流水线（`Invoke-Pipeline.ps1`，V3.29.10）

"改完代码"到"能发布"之间原来散着好几条命令（构建、跑自检、跑文档契约、跑 49 个测试、最后发布），漏一步就是"看起来没问题"。现在固定成一个入口，CI 也只调它：

```powershell
cd ffmpeg-batch-encoder
.\Invoke-Pipeline.ps1                      # 环境 → 构建 → 自检 → 文档契约 → 全量测试 → 发布到仓库同级 fbe-queue-dist\
.\Invoke-Pipeline.ps1 -SkipPublish         # CI 形状：不在 runner 上装东西、不出压缩包
.\Invoke-Pipeline.ps1 -Stages Build,SelfTest -WithEngines   # 只跑前两段，自检按含引擎的 323 项校验
.\Invoke-Pipeline.ps1 -TestFilter 'Test-Image-*.ps1' -SkipPublish   # 只跑图片侧测试
```

六个阶段（`-Stages` 可裁剪，默认全跑，顺序固定）：

1. **Environment**：pwsh 7 / .NET SDK 10 / git 缺一个就直接失败；ffmpeg、ffprobe、vips 只警告（缺了只有相关测试会红，测试脚本自己会探测安装路径）。
2. **Build**：`dotnet build` 队列工程（Release）。
3. **SelfTest**：源码态跑 `fbe-queue selftest`，`PASS` 必须等于 `SelfTest.cs` 里声明的 `CoreCheckCount`（`-WithEngines` 时等于 `EngineCheckCount`），数字不写死。
4. **Docs**：`Test-Docs-Consistency.ps1`，红了就停。
5. **Tests**：逐个跑 `Test-*.ps1`，每个都是独立 pwsh 子进程 + 1200 秒超时（`-TestTimeoutSeconds`），日志与 `summary.tsv` 落在 `-LogRoot`（默认 `%TEMP%\fbe-pipeline-<时间戳>`）。判定看输出里的 `[PASS]` / `[FAIL]` 与异常痕迹，**不看退出码**——多数测试脚本不调 `exit`，退出码是内部最后一次原生调用的（`Test-Thermal-Guard.ps1` 断言全绿也返回 64）。
6. **Publish**：`Publish-Queue.ps1`（文档契约 → publish → 冒烟自检 → 安装 → 安装后自检），固定带 `-Force`：流水线要能重复跑，而它的 `-Force` 只替换同名文件、不动安装目录里不认识的文件（例如 `.fbe-queue` 状态目录）。

默认 fail-fast（第一个失败阶段就停、退出码非 0），`-KeepGoing` 跑完所有阶段再汇总。CI 侧是 `.github/workflows/pipeline.yml`：push 到 `main` 与手动触发时，在**自托管 Windows runner** 上跑 `Invoke-Pipeline.ps1 -SkipPublish` 并上传日志。不用 GitHub 托管 runner 是因为测试依赖本机 vips / ffmpeg / .NET SDK 10；自托管机器也只接 `push` 与 `workflow_dispatch`，不接 `pull_request`（fork 的 PR 等于在你的机器上执行外部代码）。纯文档改动（`docs/**` 与任意目录下的 `*.md`）走 `paths-ignore` 不触发全量流水线，改由 `.github/workflows/docs.yml` 在 GitHub 托管 `windows-latest` 上只跑 `Test-Docs-Consistency.ps1`（几秒钟）；动到代码的 push 照常跑全量流水线（含文档契约），需要全量时也可手动触发。

**出包走另一条流水线**：`.github/workflows/release.yml`，托管 `windows-latest`。push 到 `main` / tag `v*` / 手动触发时跑 `Publish-Queue.ps1 -SelfContained -Zip -Force`，把 `fbe-queue-<版本>-win-x64.zip` 作为 Actions artifact 留存；tag 上再发一条 GitHub Release（同名 Release 已存在就只覆盖附件，重跑幂等）。tag 名必须等于 `v<VERSION.txt>`，对不上直接失败。纯文档 push（`docs/**`、`**/*.md`）不重新出包；路径过滤只作用于分支 push，tag push 照常触发。打包只依赖 .NET SDK 10，不碰 vips / ffmpeg，所以不必占自托管机器。

### 构建与发布队列前端（`Publish-Queue.ps1`，V3.29.6）

`queue/` 是独立的 .NET 10 前端，发布成"一个目录 + 一个指回仓库的指针"就能用。手工步骤容易漏（忘了 `modes.json`、忘了 `fbe-repo.txt`、拿旧 exe 冒烟），所以固定成一个入口：

```powershell
cd ffmpeg-batch-encoder
.\Publish-Queue.ps1                                   # 默认发布到当前仓库同级的 fbe-queue-dist\
.\Publish-Queue.ps1 -Destination 'D:\Tools\fbe'       # 目标目录非空时要加 -Force（同名替换，保留状态目录）
.\Publish-Queue.ps1 -Destination 'D:\Tools\fbe' -Force -Zip   # 另出 fbe-queue-<版本>-win-x64.zip
.\Publish-Queue.ps1 -Destination 'D:\Tools\fbe' -Bundle -Zip  # 引擎一起打进 engine\，解压到别的机器就能跑（V3.29.61）
```

它按顺序做六件事，任何一步失败就停，不会留下"看起来发布成功"的半成品：

1. 校验仓库：三个引擎、`lib\Fbe.Common.ps1`、`queue\src\Fbe.Tui\Fbe.Tui.csproj`、`queue\modes.json`、`VERSION.txt` 必须在位，`.NET SDK 10` 必须可用。
2. **文档契约当发布门禁**：跑 `Test-Docs-Consistency.ps1`，红了就拒绝发布（`-SkipTests` 可跳过，不建议）。
3. `dotnet publish -c Release -r win-x64` 到仓库内的 `.tmp-publish\`（已被 `.gitignore` 忽略）。
4. 组装：`fbe-queue.exe` + 依赖 + `modes.json` + `fbe-queue.cmd`（纯 ASCII 启动器，GBK 控制台不会乱码）+ `publish-info.txt`（版本、提交、RID、构建时间）；`-Bundle` 时再加 `engine\`（三引擎 + `lib\Fbe.Common.ps1` + `profiles.json` + `image-profiles.json` + `VERSION.txt`）。
5. **冒烟自检跑在发布产物上**：用 `.tmp-publish\` 里的 exe 跑 `selftest`，必须报出 `PASS` 等于 `SelfTest.CoreCheckCount`、`FAIL 0`——防止"源码是新的、发布的是旧的"。`-Bundle` 且本机有 FFmpeg + libvips 时，装好之后再对本机目标目录跑一次 `selftest --engines`（项数取自 `SelfTest.EngineCheckCount`），证明"它自己找得到随包引擎"。
6. 拷到 `-Destination`，写 `fbe-repo.txt` 指回引擎仓库；`-Zip` 时压缩包**不含**这个本机路径指针，换机器用 `FBE_REPO` 环境变量或 `--repo` 指定仓库。带 `-Bundle` 时**不写**指针（还把目标目录里旧指针清掉），改由 `<安装目录>\engine` 顶上——这样整个目录拷到别的机器就能跑，不需要仓库，也不需要改环境变量。

发布目录长这样（和手工装法完全一致）：

```text
<Destination>\
  fbe-queue.exe  fbe-queue.dll  *.dll  runtimes\   # 框架依赖发布，目标机需要 .NET 10 运行时
  modes.json                                       # 模式预设（数据，改它不用重新编译）
  fbe-queue.cmd                                    # 双击/直接敲 fbe-queue 的入口
  fbe-queue-add.cmd                                # 右键"发送到"入队（V3.29.57，快捷方式放进 shell:sendto）
  fbe-repo.txt                                     # 指向引擎仓库，队列靠它找到三个 .ps1（-Bundle 时没有这份，改用下面的 engine\）
  engine\                                          # -Bundle 时才有：三引擎 + lib\Fbe.Common.ps1 + 两份 profile 表 + VERSION.txt
  publish-info.txt                                 # 这份产物是哪版、哪个提交、什么时候打的（-Bundle 时还带每个随包文件的 SHA-256）
```

要点：

- **装到仓库外**。引擎脚本同目录能自动找到仓库根，但有些执行环境会给"跑在仓库目录里的程序"套写入限制，媒体目录全被拒；`fbe-repo.txt` 就是给这种装法准备的。脚本发现 `-Destination` 在仓库内会警告。
- 想直接敲 `fbe-queue`，把安装目录加进 `PATH`（或者用目录里的 `fbe-queue.cmd`）。仓库里的 `bin\Release\...` 只适合开发时直接跑。
- **升级 = 重新发布**：同一条命令加 `-Force`，`fbe-repo.txt` 会被重写成当前仓库路径，`.fbe-queue\` 之类的状态目录原样保留。状态与日志默认在 `%LOCALAPPDATA%\FFmpegBatchEncoder\`；那里不可写时程序按启动信息里打印的顺序回退（可能落到安装目录旁的 `.fbe-queue\`），换安装目录前先看一眼那行"状态目录"。
- 目标机没有 .NET 10 运行时：加 `-SelfContained`，产物会大几十 MB，但不依赖目标机装运行时。
- 发布只打前端，引擎仍在仓库里：仓库更新后队列无需重发（`fbe-repo.txt` 指着同一处），前端本身有改动才需要重新发布。
- **给别人一台机器用**：加 `-Bundle`（V3.29.61）。引擎进 `engine\`、不写指针，整个目录（或 zip）拷过去就能跑，目标机只需 PowerShell 7 + FFmpeg（+ libvips 处理图片）。引擎仓库解析顺序是 `--repo` / `FBE_REPO` > 从 exe 目录逐级上溯 > `fbe-repo.txt` > `<exe>\engine` > 当前目录，所以"本机指针"永远优先于随包引擎——同机开发时不会莫名其妙跑起包里的旧引擎。

## 4. 批量压制

省略 `-OutputPath` 时默认输出到输入路径上一级的 `encoded` 目录；输入是磁盘根目录时必须显式指定，且输出目录不能等于输入目录、也不能是输入目录的父目录。目录模式（`-InputPath` 指向文件夹）下输出也不能位于输入目录之内，启动时直接拒绝——否则每轮扫描都要完整遍历自己的产物树；单文件模式不递归扫描，输出到源文件同级的子目录仍然允许。

### 实拍

```powershell
.\Compress-Video.ps1 -InputPath "D:\Videos\Live" -OutputPath "D:\Encoded\Live" -Profile live -Recursive
```

### 电影

```powershell
.\Compress-Video.ps1 -InputPath "D:\Videos\Movies" -OutputPath "D:\Encoded\Movies" -Profile movie -Recursive
```

### MMD

```powershell
.\Compress-Video.ps1 -InputPath "D:\Videos\MMD" -OutputPath "D:\Encoded\MMD" -Profile mmd -Recursive
```

### 混合分辨率目录（默认保留源尺寸）

一个目录里同时有 720p、1080p、1440p、4K 视频时，无需拆分目录：

```powershell
.\Compress-Video.ps1 -InputPath "D:\Videos\Mixed" -OutputPath "D:\Encoded\Mixed" -Profile live -Recursive
```

### 可选：统一最高限制为 1080p

```powershell
.\Compress-Video.ps1 -InputPath "D:\Videos\Mixed" -OutputPath "D:\Encoded\Mixed-1080p" -Profile movie -MaxHeight 1080 -Recursive
```

720p 不会放大；1080p 保持；1440p 和 4K 会按比例缩小到最高 1080p。若你需要保留 4K 母版，不要设置 `-MaxHeight`。

注意 `-MaxHeight` 卡的是"高"，不看画面方向：手机竖拍的 4K（2160×3840）会被压到 606×1080，像素量只有横拍 1920×1080 的三分之一。竖屏素材占多数时改用 `-MaxShortEdge`（V3.9）。

### 可选：按短边统一像素预算（V3.9，推荐用于手机素材）

```powershell
.\Compress-Video.ps1 -InputPath "D:\Videos\Phone" -OutputPath "D:\Encoded\Phone-1080p" -Profile live -MaxShortEdge 1080 -Recursive
```

`-MaxShortEdge` 限制的是旋转后显示尺寸的**短边**，所以横屏 3840×2160 和竖屏 2160×3840 都得到同样约 207 万像素：前者 1920×1080，后者 1080×1920。旁边 1440×1080（4:3）会变成 1440×1080（短边 1080 已达标，不缩放），不放大低分辨率源。

`-MaxShortEdge` 与 `-MaxHeight` 语义不同，**不能同时指定**，同时给出会直接报错。取值同样只允许 0、720、1080、1440、2160。清单（`*.ffmpeg-batch.json`）会记录 `maxShortEdge`；旧清单没有该字段时按 0 处理，不会让你已有的输出失效。

### 可选：调整 x265 线程池

```powershell
# 默认 8 个 pool threads，适合先跑长任务
-X265Pools 8 -X265FrameThreads 2

# 实测（1080p 录屏，120 秒样段 ×2）：12 比 8 快约 12.6%，16 与 12 相同
-X265Pools 12 -X265FrameThreads 2
```

`-X265FrameThreads 1` 在同样条件下掉到约 40 FPS（比 2 低 25% 以上），`3` 与 `2` 无差别——详细数据见 `Performance-Estimates.md` 第 9 节。默认仍是 8：多这 12% 吞吐的代价是全核长期满载，这台机器有过高负载断电史，要不要换由使用场景决定。

### 解码、滤镜与验证的线程上限（V3.16.0；V3.29.130 起自动档按预算推导）

`pools` / `frame-threads` 只约束编码器。4K HEVC 源的解码和 Lanczos 缩放默认仍用满逻辑核，所以"8 线程档"的真实负载比名字高。要用一档参数划出确定的核数：

```powershell
-X265Pools 8 -X265FrameThreads 2 -DecoderThreads 6 -FilterThreads 4 -VerifyThreads 4
```

- `-DecoderThreads` / `-FilterThreads`：`-1`（默认，自动）由 `Get-VideoThreadBudgetPlan` 从同一份预算推导——解码 + 滤镜 ≤ 逻辑核数 − `X265Pools` − 1（下限 4、上限 16），解码占 60%，两者各自钳在 2..8；16 核且 pools=8 时自动 = 解码 4 / 滤镜 3（旧版是各自取半核 = 8/8，再加 pools 8 共 24 项上限 > 16 核）。`0` 交给 FFmpeg（全部核），`>0` 固定。`X265Pools` 默认 8 不动：它在 `encoderParamHash` 里，改默认会让存量 x265 归档判 `SKIPPED_STALE_EXISTING`。
- `-VerifyThreads`（V3.29.130）：完整解码验证与单流严格解码（`-VerifyExistingDecode`、解码失败归因、音频兜底复核、封面解码）的 `-threads` 上限。`-1`（默认，自动）= 逻辑核数 1/4 钳在 2..4（16 核 = 4），`0` = FFmpeg 全部核，`>0` 固定。默认验证在编码进程退出后才跑，与编码阶段互斥，不占编码期预算；开启 `-OverlapVerify` 时校验可在下一个文件编码期间后台运行（见下条）。 13400F 上 60 秒 4K HEVC 样片实测见 `docs/ENV-VERIFICATION-MATRIX.md` §3.1：自动档（4 线程）比 8 线程峰值工作集低约 47%、耗时多约 37%，默认保持资源优先。
- `-OverlapVerify`（V3.29.134，默认关）：编码/校验重叠流水线。开启后，只有实际编码器为 `amf-hevc`、启用完整解码校验且不是最后一个文件时才在编码结束后启动后台 runspace 校验并继续编下一个文件；单待校验槽位（下一个文件编码结束后先 join 并发布上一个，再启动自己的校验），入口循环在跳过/失败提前返回与批次末尾补收口。x265/CPU、auto 回退 x265、`-NoDecodeVerify` 与末文件仍走同步校验；输出、清单、CSV 列不变；异步校验日志/事件带 `verifySeconds` 语义合并回主文件，新增 `overlap-verify-start` / `overlap-verify-joined` 事件。V3.29.142 起队列/TUI/夜间批处理可显式开启（默认仍关闭，命令行逐字不变）：`BatchSettings.VideoOverlapVerify` 默认 false、开启才派发 `-OverlapVerify`，TUI `F10` 第 13 项「重叠校验」，`Run-NightBatch.ps1 -OverlapVerify` 透传。开启重叠时 CSV/事件按各文件收口（完成）顺序写出，跳过/失败文件可能先于前一个待校验文件落行；默认关闭时顺序与输入一致。V3.29.141 复核修复：固化 `CRF`/`AmfQpI`/`AmfQpP` 防延迟收口读到下一文件重试值；交接时冻结计时（`TotalElapsedSeconds` 只含本文件编码段）；收益门槛前移到校验之前（同步/重叠路径都不再对注定丢弃的产物做完整解码，低收益跳过行先清零 `DecodeDefect`/`AudioFallbackUsed`）；Ctrl+C/终止错误在入口 `finally` 经 `Stop-PendingOverlap` 停后台校验（共享取消标志让解码子进程树被正常杀掉）、补 `ABORTED/interrupted` 行并清理临时产物、源读锁与目标互斥量。V3.29.142：`Get-OneContext` 动态作用域快照替换为显式任务对象 `New-VideoJob`（调用点取值、收尾只读传入 Job，字段表由回归 AST 校验）；编码进度循环在下一文件编码期间轮询 `AsyncResult.IsCompleted`，校验完成即 join 发布上一文件（不再等下一文件编码/重试全部结束），队列 `publish/completed` 进度单调不回退。资源提示：重叠用内存/CPU 并发换时间（4K 校验峰值约 378 MB 叠加在编码进程上，`-VerifyThreads` 默认 4），要省资源保持关闭。2026-12-25 真实 4K60 60 秒 2 文件长片实测（默认 `-VerifyThreads 4`）：同步 126.93 s → 重叠 96.42 s（−24.0%），峰值工作集 538.9 → 696.3 MB（+29.2%），输出字节一致、2/2 SUCCESS；真实控制台 Ctrl+C 实测待校验槽位与当前编码文件均记 `ABORTED/interrupted`，无 partial/`verify-async`/ffmpeg 残留。2026-12-26 补测：11 分钟 1080p24 合成 2 文件长片同步 194.41 s → 重叠 156.88 s（−19.3%），峰值工作集 391.6 → 416.1 MB（+6.3%），输出一致；120 秒 4K60 HEVC 校验 `-VerifyThreads` 4/8/全核墙钟接近（31.8/31.4/33.3 s），峰值工作集 174.9/299.5/546.7 MB，默认 4 线程的资源优先取舍不变。
- 三个参数都**不进** `encoderParamHash`：切片线程数不改变像素结果，加上限不会让已验收的产物被判 `SKIPPED_STALE_EXISTING` 重压。

### 可选：资源优先配方（V3.29.130）

想把一次批次的额外编码与读盘压到最低、且能接受"预估变粗 / 低收益文件不再重试"：

```powershell
# 直调：关预估采样（不跑启动开销探针与采样编码），关低收益重试
.\Compress-Video.ps1 -InputPath "D:\Videos\In" -OutputPath "D:\Out" -EstimateSampleSeconds 0 -LowGainRetries 0 -Recursive
```

队列侧对应设置：`VideoEstimateSampleSeconds = 0`（TUI `F10` 第 12 项选「关」）、`VideoLowGainRetries = 0`（`F10` 低收益重试项）；重叠校验对应 `VideoOverlapVerify = false`（默认，`F10` 第 13 项选「关」）。

- **校验耗时占比可统计（V3.29.132，P2-2 前置）**：每个文件校验结束记 `validation-timing`（`verifySeconds` / `encodeSeconds` / `verifySharePercent`），清单补 `verifySeconds` / `verifySharePercent`，批次 summary 与 `batch-finish` 事件补 `totalVerifySeconds` / `verifySharePercent`；编码与校验是否值得重叠，先看真实批次日志里的占比再定（无新增 CSV 列，45 列契约不变）。本机 13400F 真实 ffmpeg 实测：x265（medium）9.7%，auto/AMF 52.8%（逐文件 46.1–55.8%，见 `docs/ENV-VERIFICATION-MATRIX.md` §3.4）；快编码批次重叠收益明确，纯 CPU 慢编码收益有限。
- **队列/引擎 GPU 采样互斥（V3.29.132，P2-3）**：开启 `--gpu-sample` 且批次只是纯观测（`-GpuUtilObserve`，未开看门狗/降档）时，引擎不再派发 `-GpuUtilObserve`，只保留队列侧采样；若批次启用了 `-GpuUtilWatchdog` / `-GpuUtilDownshift`，则本批不启动队列侧采样器、由引擎侧采样负责（控制优先）。

- `-EstimateSampleSeconds 0` 几乎无副作用：只影响 ETA 与输出体积预估的准确度，不改任何编码质量参数；折中是 `-EstimateSamplePoints 1`（单点，体积误差带 0.5–1.5 倍），默认 3 点中位数才把误差带收窄到 0.8–1.25 倍（V3.29.132 起 10 分钟以下短片引擎自动按单点，误差带同样为 0.5–1.5 倍）。
- `-LowGainRetries 0` 会改变低收益文件的最终处置：默认 2 时，压完比源大或省不到门槛会换更激进参数重试 1~2 次；关掉后首轮不达标直接 `SKIPPED_NOT_SMALLER` 跳过、不重试。它不是无副作用的性能开关，要保留重试机会就别动这一项。
- 长视频单任务本身已能占满资源，不建议为此再加并发 Worker；短视频/音频批次可加大分块（队列 `ChunkSize` 4/8）以减少引擎启动开销。

### 可选：AMF 质量档（V3.16.0）

```powershell
# 主压制脚本默认：CQP，独立 QP I/P=24/26；它们不是 x265 CRF
-Encoder amf-hevc -AmfRateControl cqp -AmfQpI 24 -AmfQpP 26

# 主压制脚本的 QVBR：-CRF 作为 qvbr_quality_level 输入
-Encoder amf-hevc -CRF 22 -AmfRateControl qvbr

# VBAQ / 预分析（在这套 FFmpeg + 6650 XT 上是空操作，见 Performance-Estimates.md 第 8 节）
-Encoder amf-hevc -CRF 22 -AmfRateControl qvbr -AmfVbaq -AmfPreAnalysis
```

`qvbr_quality_level` 与 `qp_i` 不是一个刻度，22 对 22 没有可比性；主压制脚本的 CQP 使用 `-AmfQpI/-AmfQpP`，默认 24/26，与 `-CRF` 无关。仓库旧版的 QVBR/CQP 实测仅代表当时的特定素材与参数，不能直接外推。换档会改变 `encoderParamHash`：同一输出目录从 CQP 切到 QVBR、或修改 AMF QP/quality 时，会按不同参数重新判断，避免不同档位被当作同一份产物。

#### AMF 档位的画质-体积实测（V3.18.0）

1080p 番剧 `04.mp4` 取 25 秒（第 5 分钟起，源 5.53 MB），同一段分别用 `hevc_amf -usage transcoding -quality balanced` 的三档 CQP 和 x265 `-preset medium` 两档 CRF 编码，再用 `libvmaf`（`vmaf_v0.6.1`，8 线程）对源片计算 VMAF：

| 配置 | 输出体积 | 平均 VMAF |
|---|---:|---:|
| AMF CQP 20/22 | 5.92 MB | 96.22 |
| AMF CQP 24/26（默认） | 3.33 MB | 94.18 |
| AMF CQP 28/30 | 1.82 MB | 90.35 |
| x265 CRF 20 / medium | 4.72 MB | 96.70 |
| x265 CRF 24 / medium | 2.99 MB | 95.77 |

结论：**默认 24/26 落在"明显可看但不透明"的位置**（VMAF≈94，约为源码率的 60%）；要归档级画质用 20/22，代价是体积翻近一倍；28/30 省 45% 体积但掉到 90 左右，动画渐变和大面积纯色最先崩。同画质下 AMF 比 x265 多花约三到四成码率——这是用显卡换时间的明确代价，需要"最小体积"时仍应显式 `-Encoder x265`。VMAF 只衡量与源片的结构相似度，不衡量色带、蚊噪这类硬件编码常见缺陷，判断"能不能接受"还得自己抽帧看。

内容类型的影响比 QP 微调大得多（V3.20.0 补测，同样 25 秒、同样默认档）：

| 素材 | 默认档输出 | 相对源 | VMAF | 说明 |
|---|---:|---:|---:|---|
| 课程录屏（小字/硬边缘） | 0.82 MB | −74% | 96.66 | 1:1 裁切比对文字仍可读；QP28/30 也只掉到 95.4 |
| 高动态短视频（1080p50，源 6.1 Mbps） | 25.55 MB | **+15.6%** | 91.16 | 已经压狠的源：默认档反而变大；拉到 28/30 省 38%，VMAF 掉到 85.6 |

所以按内容定型比调 QP 有用：录屏/文字交给默认档，已高码率的高动态短视频要么显式 x265，要么别压。

### 最小收益门槛（V3.17.0，默认启用）

```powershell
# 默认至少缩减 5% 才发布；收益不足时保留源文件并清理临时产物
.\Compress-Video.ps1 -InputPath "D:\Videos" -OutputPath "D:\Encoded" -Profile movie

# 显式恢复旧行为：只要输出有效就发布，即使文件变大
.\Compress-Video.ps1 -InputPath "D:\Videos" -OutputPath "D:\Encoded" -Profile movie -MinGainPercent 0
```

门槛按 `(源字节 - 产物字节) / 源字节` 计算，在成品临时文件完整性/解码校验通过之后、`Publish-Output` 之前判定。低于门槛的文件记 `SKIPPED_NOT_SMALLER`（CSV 保留实测产物大小，`Output` 为空，`Reason` 写明 `GAIN_BELOW_THRESHOLD` 与字节数），临时文件自动删除，源文件不动，下次运行仍会重试。事件 `file-skipped-low-gain` 和 summary 的 `lowGainSkipCount` 可检索/统计。该门槛是发布保护，不会节省已完成编码的时间。

可选 `-SkipIfEstimatedGainBelowThreshold` 会依据片头短样本预测提前跳过低收益视频，减少明显不划算的完整编码；由于电影片头不一定代表正片，默认关闭。无论是否启用预估跳过，最终仍必须执行实测收益门槛。门槛不进入编码参数哈希，修改门槛不会导致已有输出无谓重压；`SKIPPED_NOT_SMALLER` 是保护性跳过，不属于故障。

### 一键夜间顺序批次

把 `START-NIGHT-BATCH.example.ps1` 复制为 `START-NIGHT-BATCH.ps1`，修改三个输入目录和输出目录，再运行：

```powershell
.\START-NIGHT-BATCH.ps1
```

也可以直接运行（计划任务可加 `-NoProgress`）：

```powershell
.\Run-NightBatch.ps1 -LiveInput "D:\Videos\Live" -MovieInput "D:\Videos\Movies" -MmdInput "D:\Videos\MMD" -OutputRoot "D:\Encoded" -Recursive

.\Run-NightBatch.ps1 -LiveInput "D:\Videos\Live" -MovieInput "D:\Videos\Movies" -MmdInput "D:\Videos\MMD" -OutputRoot "D:\Encoded" -Recursive -NoProgress
```

任务列表也可以放进配置文件：把 `night-batch.example.json` 复制成 `night-batch.json`（与脚本同目录）并改路径，脚本会优先读它，只跑其中列出的批次（可以是任意子集，也可以多于三类）：

```json
{
  "outputRoot": "D:\\Encoded",
  "jobs": [
    { "name": "Movies", "input": "D:\\Videos\\Movies", "profile": "movie" },
    { "name": "Live",   "input": "D:\\Videos\\Live",   "profile": "live" }
  ]
}
```

每个任务必须有 `name`、`input`、`profile`；可选 `output` 覆盖该批次的输出目录（缺省是 `<outputRoot>\<name>`）。用 `-ConfigPath` 指向别的配置文件；配置文件不存在、又没有给 `-LiveInput/-MovieInput/-MmdInput` 时会直接报错，不会静默跑空批次。

该脚本按配置顺序串行处理，不会同时启动多个 x265 任务争抢 CPU；任一批次失败会在最后返回非零退出码。`-Preset`、`-CRF`、`-SkipExistingHEVC`、`-ExcludeAmbiguousExtensions`、`-MaxHeight`/`-MaxShortEdge`、`-X265Pools`/`-X265FrameThreads`、`-DecoderThreads`/`-FilterThreads`/`-VerifyThreads`、`-AmfRateControl`/`-AmfVbaq`/`-AmfPreAnalysis`、`-EstimateSampleSeconds`/`-EstimateSamplePoints`、`-MinGainPercent`、七个温控参数以及三个超时（`-StallTimeoutSeconds`/`-VerifyTimeoutSeconds`/`-ProbeTimeoutSeconds`）都会透传给每个子批次（例如 `-Preset medium -CRF 23 -SkipExistingHEVC`）；某个输入目录里没有视频文件时只记为空批次警告，不计为失败。计划任务必须调用 `pwsh.exe`（PowerShell 7），不要用 `powershell.exe`。

整批运行期间，主脚本会请求 `SetThreadExecutionState(ES_CONTINUOUS|ES_SYSTEM_REQUIRED)` 阻止系统空闲睡眠（只挡睡眠，不挡关屏），批次结束或进程退出时自动恢复；被系统拒绝时记 `keep-awake-failed` 警告。Windows 的空闲睡眠不看 CPU 负载，所以这一步对无人值守的整夜批次是必需的。图片流水线（`Compress-Image.ps1`）从 V3.15.2 起是同一实现、同一组事件名，worker 子进程不重复请求。

按 Ctrl+C 中断时，当前文件记为 `ABORTED`（不是 `FAILED`）、它的 `.partial` 临时文件会被删除、`summary-*.json` 仍会以 `aborted: true` 落盘并带上已处理行数；`ABORTED` 和 `SKIPPED_NOT_MEDIA` 都不计入"失败/需处理"。`-KeepFailedTemp` 只对真正的失败保留临时文件。

### 夜间温控守护（V3.16.0）

默认关闭。这台机器在高负载下出现过意外断电，夜批建议开硬保护：

```powershell
.\Run-NightBatch.ps1 -LiveInput "D:\Videos\Live" -OutputRoot "D:\Encoded" -Recursive -NoProgress `
    -ThermalMaxC 85 -ThermalRequireSensor `
    -ThermalProbeCommand "python" `
    -ThermalProbeArguments "<工具目录>\_温控传感器.py"
```

规则与取舍：

- 默认检查点在**文件之间**，不在编码中。40 分钟一个 4K 文件中途被杀是纯浪费；在文件边界停下，续跑从该文件继续。需要连编码中一起守时另开 `-ThermalWatchdog`（见下）。
- 超过 `-ThermalMaxC` 就暂停采样（`-ThermalPollSeconds`，默认 15 秒），读数回落到 `-ThermalResumeC`（默认 MaxC-8，留回差）以下才继续；等满 `-ThermalMaxWaitMinutes`（默认 30）仍不回落则停止本批次：摘要写 `thermalHalted: true`、退出码 1（引擎层）、`Run-NightBatch` 不再启动后续任务并以 75 收尾。
- 传感器两路：`-ThermalProbeCommand` 指定的外部命令（stdout 输出一个 JSON 对象，字段名由 `-ThermalJsonField` 指定，默认 `hotspot_c,cpu_c`——**可以写多个，取最热的那个**，缺的字段跳过而不是当 0 ℃；这样同一份 `/data.json` 里的 CPU 与热点不会只守住一个），以及 LibreHardwareMonitor 的 `http://127.0.0.1:8085/data.json`（优先取 GPU Hot Spot，其次 GPU Core / CPU Tctl）。
- x265 是纯 CPU 负载，真正该盯的是 `cpu_c`；`hotspot_c` 是 AMF/GPU 编码时才吃紧的那一路。默认两个都读、取最大值，避免"GPU 空着 → 视为凉快 → 停止保护"这种最坏的失效方式。
- 两路都读不到时默认**只告警一次并继续**（多数机器没装传感器）；`-ThermalRequireSensor` 改成直接停机。夜批用前者会把"传感器没开"变成"整夜没压"，所以硬保护场景一定要开这个开关。
- 事件：`thermal-pause` / `thermal-resume` / `thermal-sensor-missing` / `thermal-sensor-missing-halt` / `batch-thermal-halted`，`Search-Logs.ps1` 可直接按事件名检索。
- **`Run-NightBatch.ps1` 的退出码**（V3.29.40）：`0` 全部跑完；`1` 有批次失败或有输入目录缺失；`75` 温控提前结束、后面的任务没开始——冷却后重跑同一条命令即可续跑，自动化可以据此区分"该等"和"该查"。
- **QP 只在你显式传了的时候才下发**（V3.29.40）：不传 `-AmfQpI/-AmfQpP` 时，各任务按自身 profile 走引擎的映射（电影 22/24、实拍与 MMD 24/26）；以前脚本会把默认 24/26 一路传下去，把电影档映射整个盖掉。

### 编码中实时温控（V3.29.96）

文件之间的检查点挡不住"单个文件本身就过热"：一条 40 分钟的 4K 任务从第 5 分钟起就一直顶在 90 ℃。`-ThermalWatchdog` 把同一个传感器接进编码循环，默认关闭：

```powershell
.\Compress-Video.ps1 -InputPath "D:\Videos\Live" -OutputPath "D:\Encoded" -Profile live `
    -ThermalMaxC 85 -ThermalWatchdog
```

- 越线时**挂起 ffmpeg 进程**（`NtSuspendProcess`），不是杀掉：已编码的内容还在管道与临时文件里，温度回落就 `NtResumeProcess` 接着跑，进度不丢。暂停写"已挂起 ffmpeg（PID xxxx）"与事件 `thermal-encode-pause`，恢复写 `thermal-encode-resume`；队列模式下进度阶段显示 `thermal-wait`。
- 挂起期间 ffmpeg 不产生任何进度输出，所以每个 tick 都重置停摆计时器——否则 `-StallTimeoutSeconds` 会把"温控保护"当成"进程挂死"杀掉，保护反成凶手。
- 挂起超过 `-ThermalWatchdogMaxPauseSeconds`（默认 600 秒）仍不回落，才终止**本次编码**：该文件判 FAILED、不发布、不留 `.partial`，下次续跑重来，其余文件继续。这里故意抛异常而不是让退出码非零——AMF 自动回退只在非零退出码时触发，混进去就变成"因为太热所以换 x265 再跑一遍"，正是保护想避免的。
- 采样间隔 `-ThermalWatchdogPollSeconds` 默认 30 秒。单文件编码比这更短时看门狗来不及采第一拍，属预期行为。V3.29.131 起采样改由读取循环的 250 ms 时间片驱动，不再依赖"超过 1 秒没有新进度行"才进入看门狗分支——`-stats_period` 为 1 秒时旧循环里看门狗可能一直不触发；进度持续输出时同样按时采样。
- `-ThermalWatchdog` 必须配 `-ThermalMaxC`（阈值 0 等于关闭温控），缺了在扫盘之前就报错；叠加 `-ThermalRequireSensor` 时，开编前读不到温度就判该文件失败，不盲跑。挂起依赖 ntdll，加载不到就降级成"只告警、不做实时保护"，不会假装守住。
- 计数进 summary：`thermalWatchdog`、`thermalEncodePauseCount`、`thermalEncodeAbortCount`（批次汇总对象同名）。温度是滞后指标，GPU 利用率是先行指标，两者互补——见下一节。

### GPU 利用率限载（V3.29.99，自动降档 V3.29.103）

温度要等卡热起来才报警，可"卡已经被占满"这件事在温度爬升之前就发生了：短任务猝发时编码引擎打到 100%，温度还在 70 ℃ 附近；而风扇全速之后温度迟迟不落，温控又会挂得太久。这一版把 **Video Encode 引擎占用**接进同一个编码循环，默认关闭：

```powershell
# 只观测：记账、写事件，不改编码节奏（想先摸清自己机器的实际占用）
.\Compress-Video.ps1 -InputPath "D:\Videos\Live" -OutputPath "D:\Encoded" -Profile live `
    -GpuUtilObserve

# 真节流：越线就挂起 ffmpeg，停 20 秒跑 40 秒，直到占用回落
.\Compress-Video.ps1 -InputPath "D:\Videos\Live" -OutputPath "D:\Encoded" -Profile live `
    -GpuUtilWatchdog -GpuUtilMaxPercent 90
# 再进一步：越线不止当下挂起，还让后续文件按更省参数编码
.\Compress-Video.ps1 -InputPath "D:\Videos\Live" -OutputPath "D:\Encoded" -Profile live `
    -GpuUtilWatchdog -GpuUtilDownshift
```

- **只算本次 ffmpeg 进程的编码引擎**：`engtype_videoencode`（AMD 老驱动只有合并的 `video`，一并算上）。同机浏览器放视频、桌面合成吃的是 `3d`，算进来等于把别人的负载当成自己的过载。计数器集读得到、但本进程一个 GPU 引擎实例都没有（纯 CPU 跑 x265 就是这样）= 占用 0，不是"读不到"——两者混为一谈会让每晚的 CPU 编码刷一条假告警。
- **判定要连续两拍**：`-GpuUtilMaxPercent` 默认 90，`≥ 阈值` 且连续两拍才算越线（单拍抖动不算账），回落到 `阈值-10` 才解除，中间地带保持原状。判定是纯函数 `Get-GpuUtilVerdict`，所以能用固定序列测，不依赖真显卡。
- **越线后按占空比挂起**：复用温控的 `NtSuspendProcess` 机制，停 `-GpuUtilDutyOffSeconds`（默认 20）秒、跑 `-GpuUtilDutyOnSeconds`（默认 40）秒再重新采样，编码进度不丢。`-GpuUtilObserve` 只记账不挂起；两个开关同时开时以节流为准。**与温控同开**：两套挂起/恢复状态机交错场景已在 V3.29.122 真机矩阵验证（含修复点源覆盖温控探针参数的缺陷），同开受支持；此前版本请勿同开。**恢复失败不等于已经恢复**（V3.29.121）：`NtResumeProcess` 报错时保持"仍在挂起"状态（停摆计时器继续被重置），每 2 秒重试一次、最多 5 次；重试用尽才判该文件 `FAILED` 并终止进程，同时在 `gpu-util-resume-abort` 事件里留下 PID、重试次数与 stderr 日志路径。旧行为是记一句"放弃节流"就把状态清成已恢复，进程其实还冻着：默认配置下停摆看门狗终究会把它杀掉（等的是 `-StallTimeoutSeconds` 那一整段），把看门狗关掉则可能一直卡住。
- **越线后对后续文件降档（V3.29.103，默认关）**：节流只是把这一次的负载压下去，卡本身还是热的、风扇还没转够——同一批里的下一个文件一开编又会顶上去。`-GpuUtilDownshift` 让**连续 `-GpuUtilDownshiftAfterFiles`（默认 2）个文件**都有越线记录时，把后续文件的 QP/CRF 抬一档（AMF QP `+ -GpuUtilDownshiftQpStep`，默认 4；x265 CRF `+ -GpuUtilDownshiftCrfStep`，默认 2），最多 `-GpuUtilDownshiftMaxSteps`（默认 2）档；中间只要有**一个文件没越线**就清零从头数，但已经降下来的档不回收（回收等于同批产物质量忽高忽低）。降档在文件开始、参数指纹之前落定，所以清单里记的就是这一份产物真正用的值——下次在凉机器上重跑，指纹对不上会按全画质重压，这是想要的语义。**偏移是持久状态**（V3.29.106 修正）：一次降档之后，后续每个文件都按"累计档数 × 每档步长"从基线抬，直到批次结束；越不越线只决定还要不要再降，不会把已降的档退回去。它必须有占用数据才算得动，单独给 `-GpuUtilDownshift`（没开观测也没开节流）会在启动时直接拒。
- **实机口径（V3.29.106 真机验证）**：「连续两拍」是按**每个文件**累计的（采样流在文件边界重置），所以能不能越线取决于单个文件编多久：4K 两分钟素材单文件编码时长够得着两拍，实测 `VideoEncode` 打到 89.9–100.4%；而 1080p 20 秒这种几秒钟就编完的片段永远只有 0–1 拍，降档不会触发——这不是计数读不到，是样本不够。降档本来就是给长视频用的，别拿短视频验证它。
- **与温控互不干扰**：事件与计数分开（`gpu-util-*` / `thermal-encode-*`），挂起上限不共用——温度挂太久判该文件失败（散热真出问题），利用率只是节流，不该把文件搞成 FAILED。节流期间同样重置停摆计时器，`finally` 里也会解冻，异常路径不留在冻住的进程上。
- 采样间隔 `-GpuUtilPollSeconds` 默认 30 秒（单次 `\GPU Engine(*)\Utilization Percentage` 查询在这台机器上约 2 秒、近 700 个实例，间隔压到 15 秒以下自身就成了负载）。计数器偶发返回"样本数据无效"（实例表随进程起落变动，实测约 5%）时，`Get-GpuVideoEncodePercent` 会就地重试 3 次（V3.29.108），不让一个抖动拍废掉整文件的判定。计数进 summary：`gpuUtilObserve`、`gpuUtilWatchdog`、`gpuUtilMaxPercent`、`gpuUtilPollSeconds`、`gpuUtilHighCount`、`gpuUtilPauseCount`、`gpuUtilSampleCount`、`gpuUtilDownshift`、`gpuUtilDownshiftSteps`、`gpuUtilDownshiftCount`。
- 队列侧透传已补（V3.29.100）：`BatchSettings` 增四个字段、`EngineRunner` 按需派发、TUI F10 第 10 项「GPU 利用率」（关 / 只观测 / 越线节流）。降档（V3.29.104）也进了队列：`BatchSettings` 增 `GpuUtilDownshift` 与四个档位字段（留 0 = 引擎默认 2 / +4 / +2 / 最多 2 档），TUI F10 第 11 项「后续文件降档」；开它时若利用率是关的，界面与 `EngineRunner` 都会把「只观测」补上——降档没有占用数据就没有依据。
- **旁路时间线（V3.29.119）**：上面那套是实时保护，只看单文件编码窗口。想知道"整批跑下来 GPU 怎么被用"——批次之间的空档、整批温升、显存爬坡——用 `--gpu-sample`：队列起一个 `Measure-Gpu-Counters.ps1` 跟随自己的进程决定何时停，每 5 秒一拍（V3.29.130 起；一次通配查询本身约 2 秒，2 秒间隔等于查询完立刻再查、采样器成了持续负载），每次会话落独立子目录 `<-log-dir>\gpu-samples\<批次Id>\session-<会话Id>\`（`--gpu-sample-dir` 指定的根目录下同样按会话分）。**与引擎侧 GPU 采样互斥（V3.29.132）**：队列侧采样开启且批次只是纯观测时，引擎命令行不再带 `-GpuUtilObserve`；若批次启用 `-GpuUtilWatchdog` / `-GpuUtilDownshift`，则本批不启动队列侧采样器（引擎采样优先）。**引擎占用按整卡统计**（`-EngineScope all`）：编码在 ffmpeg 子进程里，按队列 PID 过滤只会得到空曲线；**统计口径分开**：`engines` 只覆盖有引擎负载的活跃行，显存/温度/功耗取全部有效读数行，所以编码结束后的温度回落/爬升不会被丢掉。收工时先写 `sampler.stop` 让它自己收尾，再按会话 ID 认领 `gpu-summary-*.json`，把编码峰值/通用 video 峰值/显存/温度回填到批次（TUI 批次行尾显示 `GPU 12 拍 / 编码 61.5% / 视频 19.7% / 显存 6.1 GB / 73℃`）；回填按**开跑时登记的批次 ID** 落（V3.29.121，当前批次或已归档的历史批次都认），停止采样要等采样器收尾的那十几秒里追加任务不会把旧批次的统计写进新批次。默认关、不写默认设置、不参与任何编码决策；起不来只记一句，编码照跑。
### 基准矩阵

`Invoke-Benchmark-Sweep.ps1` 把 pools × frame-threads（以及 AMF 档位）一次跑完，每组独立子进程、`-Repeat` 取中位数、可选 `-Vmaf`：

```powershell
.\Invoke-Benchmark-Sweep.ps1 -InputFile D:\samples\live-4k.mkv -Profile live `
    -Pools 8,10,12,16 -FrameThreads 1,2,3 -SampleSeconds 120 -Repeat 3 -CooldownSeconds 60 -OutputDirectory .\bench\4k
```

测序是**轮次在外、组合在内**（A B C，A B C），不是 A A、B B：矩阵一跑几十分钟，机器越跑越热，每个组合每轮各测一次才能把热漂移摊平；`-CooldownSeconds` 在两次之间留空档，且放在每轮开头，某组失败也不会连冷却一起跳过。

汇总表给 `MedianFPS`、`MinFPS`/`MaxFPS`、`FpsSpreadPct`、`MedianMB`，以及相对第一组（基线）的 `SpeedVsBasePct`/`SizeVsBasePct`。**同时看体积**是因为 frame-threads 会改变 x265 的码率控制依赖，同一 CRF 下体积能差几个百分点——快 3% 但大 3% 不算赢。某个组合自己最大/最小 FPS 相差超过 5% 时脚本会直接点出来：那是温度或后台负载，不是参数，该加 `-Repeat` 重测。

`-FFmpegDirectory` 可以指向另一份 FFmpeg（例如 9.1 正式版）只对子进程生效，用来做版本对比。方法学与判定口径见 `Performance-Estimates.md` 第 9 节。

### 旁路 GPU 采样：编码到底用了哪个引擎（V3.21.0）

`Compress-Video.ps1` 关心的是"多久压完、压到多大"，不回答"GPU 被谁占了"。要看引擎占用、显存和温度，单独开一个采样进程，跟编码并行跑：

```powershell
# 终端 1：只统计 ffmpeg 进程，10 分钟、每 3 秒一次
.\Measure-Gpu-Counters.ps1 -DurationSeconds 600 -IntervalSeconds 3 -ProcessName ffmpeg -OutputDirectory .\gpu-samples

# 终端 2：正常压片（采样器是旁路，不改编码参数）
.\Compress-Video.ps1 -InputPath D:\Videos -OutputPath D:\Encoded -Recursive
```

产物是逐行 CSV（`Timestamp,ProcessMatched,Engine3D,EngineVideo,EngineVideoDecode,EngineVideoEncode,EngineCopy,EngineOther,EngineTotal,GpuMemDedicatedMB,ThermalC,ThermalSource,SampleSeconds,ThermalHotspotC,ThermalEdgeC,CpuPowerW,GpuPowerW`）加一份汇总 JSON（均值、P95、峰值、有效样本数、各温度/功耗字段分列统计）。四个温度/功耗列是 V3.22.0 追加在末尾的，按列名读的老脚本不受影响。

三条必须知道的读法：

1. **一定要给 `-ProcessName`。** 不带过滤时读到的是全卡占用，桌面合成本身就有 5–10% 的 3D，会把"编码用了多少"淹没。带过滤时进程不存在的那几次采样记为 `ProcessMatched=0` 且不计入统计，所以开始采样早于编码、或编码提前结束都不会把均值算成 0。
2. **引擎类型是驱动决定的，不是固定四类。** NVIDIA 通常给 `3d / videodecode / videoencode / copy`；**AMD RX 6650 XT 只报 `engtype_video`（编解码合并）+ `engtype_3d`**，所以在这台机器上 `EngineVideoDecode`/`EngineVideoEncode` 永远是 0，看 `EngineVideo` 那一列。任何未知引擎名都会保留在 JSON 里并计入 `EngineOther`，不会被静默丢掉。
3. **温度默认直接读 HWiNFO。** 开了 HWiNFO 的"共享内存支持"就什么都不用加：脚本读 `\Global\HWiNFO_SENS_SM2`，按标签认出 Hot Spot / Edge / CPU Package / CPU Package Power / GPU Power，`-ThermalSource auto`（默认）就是"HWiNFO → 探针 → LHM"这条链。也可以强制单源：`-ThermalSource hwinfo|probe|lhm|off`。探针仍是 `-ThermalProbeCommand` + `-ThermalProbeArguments`（JSON 里按 `hotspot_c,edge_c,gpu_c,cpu_c` 取第一个有值的），LHM 回退 `127.0.0.1:8085`。三路都读不到就把温度列留空、在控制台和汇总 `thermalNote` 里说明原因，不会打印 0 ℃。

HWiNFO 这一路有三个门槛，都是在真机上撞出来的：设置里必须勾上**共享内存支持**（`HWiNFO64.INI` 里的 `SensorsSM=1`）；**免费版只在程序启动后的 12 小时内发布这块内存**，跑了半天的 HWiNFO 再去采样只会拿到"共享内存不可用"，重启即恢复（采样器不替你去拉进程，只把原因写进 `thermalNote`）；这块内存**只授读权限**，所以必须用 `MemoryMappedFileRights.Read` 打开——用默认的读写方式会直接 `Access denied`。

本机 120 秒 1080p24 番剧、AMF 默认档的实测（详细数据见 `Performance-Estimates.md` 第 16 节）：软解 383.87 FPS，`EngineVideo` 峰值 98.31% 且 `Engine3D` 12.74%（解码后的帧要上传 GPU）；`-HardwareDecode d3d11va` 286.47 FPS，`EngineVideo` 97.98% 均值 / 100.18% 峰值、`Engine3D` 归零（零拷贝）；`d3d11va + -HardwareScale` 到 720p 419.07 FPS，`EngineVideo` 99.74%，输出从 23.17 MB 降到 14.89 MB。三条路径上视频引擎都接近打满，**说明瓶颈在引擎本身，720p 硬件缩放赢在"少编一半像素"，不是因为引擎变快了**。采样器自身开销小于 2%（同一文件 383.87 vs 390.11 FPS）。

### 干跑：先看清会做什么（`-Plan`）

不确定一批素材会不会被缩放、会不会被跳过，先跑 `-Plan`。它走完扫描、续跑判定、探测和全部门禁，对每个文件只输出决策，不启动 ffmpeg、不写任何产物：

```powershell
.\Compress-Video.ps1 -InputPath "D:\Videos\Mixed" -OutputPath "D:\Encoded\Mixed-1080p" -Profile movie -MaxHeight 1080 -Recursive -Plan
```

每个文件记一行 `Status = PLANNED`，`SkipReason` 是 `ENCODE_WITH_SCALE` / `ENCODE_AS_IS`，事件流里有 `plan-decision`（含输出尺寸、分辨率类别、缩放表达式、音轨/字幕数）；原本就会跳过的文件（`SKIPPED_EXISTS`、HDR 等）照旧给真实状态。`PLANNED` 计入 `skipped`、不计入失败，退出码保持 0，summary 里 `plan: true`。可以把它当成"这批要跑多久/会不会改分辨率"的预演，也是启动向导里预览那一步的现成接口。

### 内嵌封面：没装 HEVC 扩展也能看缩略图（V3.24.0）

V3.23 及更早的 `.hevc.mp4` 在没装 HEVC 视频扩展的 Windows 上没有缩略图，资源管理器显示空白图标——和坏文件长得一样。V3.24.0 起每条产物默认写入一张 `attached_pic` 静帧（MP4 的 `covr`），外壳取封面即可，不需要解码视频。

```powershell
# 默认就是 auto：优先继承源封面，没有就取 10% 处一帧
.\Compress-Video.ps1 -InputPath "D:\Media\Anime" -OutputPath "D:\Encoded" -Profile live -Recursive

# 只继承源封面，源里没有就不出封面（不取帧）
.\Compress-Video.ps1 -InputPath "D:\Media\Anime" -OutputPath "D:\Encoded" -Recursive -Thumbnail source

# 完全关掉：不加封面流，输出流集合与 V3.23 相同；敏感素材也用它
.\Compress-Video.ps1 -InputPath "D:\Media\Anime" -OutputPath "D:\Encoded" -Recursive -Thumbnail none

# 换取帧位置 / 长边 / JPEG 质量（默认 10% / 640 / 4）
.\Compress-Video.ps1 ... -Thumbnail frame -ThumbnailPercent 25 -ThumbnailMaxEdge 480 -ThumbnailQuality 6
```

- **尺寸与体积**：长边上限 640，按封面自身宽高比缩放，竖屏落在高度上（360x640），小图不放大；目标 60 KB、硬上限 512 KB；超目标先降质量（q+3、q+6），第三档再把长边缩到 75%，每档都真解码通过才采用。单文件通常只加 11~43 KB（本机 9 集实测）。
- **失败不拖累编码**：取帧/继承失败一律 WARN `thumbnail-failed`、按无封面发布，文件本身仍 `SUCCESS`。
- **封面有自己的时间上限**：单步 10 秒、整个三档阶段 20 秒。封面在编码前、两条看门狗之外跑，若沿用 120 秒探测超时，一次挂起就会被三档放大成 6 分钟；超时按 `thumbnail-failed`（原因 `THUMBNAIL_TIMEOUT`）降级为无封面，批次继续。
- **老产物不重压**：V3.24.0 之前压出来的文件不会为了封面重跑。续跑时按其清单正常复用并 WARN `output-without-thumbnail`；要补封面用下面的回填脚本，或对该文件 `-Overwrite`。只改封面参数也只 WARN `thumbnail-params-changed`（remux 补写留 V3.24.1）。
- **怎么确认生效**：`ffprobe -show_entries stream=index,codec_name:stream_disposition=attached_pic <文件>` 应看到第二条 `mjpeg` 且 `attached_pic=1`；资源管理器里如果还是旧图/空白，是缩略图缓存——改个文件名或清 `thumbcache` 再看，不是没写进去。
- **隐私**：封面是画面内容，会出现在缩略图和预览里。默认取 10% 帧（不是首帧），敏感素材用 `-Thumbnail none`，或用 `-ThumbnailPercent` 换一个不敏感的位置。

### 自定义 CRF / preset

```powershell
.\Compress-Video.ps1 -InputPath "D:\Videos" -OutputPath "D:\Encoded" -Profile movie -CRF 22 -Preset medium -Recursive
```

### 进度显示控制

默认显示两级进度：批次文件进度、当前文件编码进度。当前文件面板展示百分比、已编码时长/总时长、FFmpeg FPS、实时倍速、码率、已耗时和预计剩余时间；编码后还会切换到容器/音轨/字幕校验和完整解码验证阶段；批次面板展示文件序号以及成功/失败/跳过数。批次百分比按文件数量加权；批次 ETA 按“当前文件剩余时间 + 剩余源字节 / 已实测编码吞吐”估算，跳过的文件不再计入平均值，因此断点续跑不会显示成“马上完成”。首个文件完成前没有吞吐样本，批次 ETA 显示为未知。

```powershell
# 默认每秒刷新一次 FFmpeg 进度
.\Compress-Video.ps1 -InputPath "D:\Videos" -OutputPath "D:\Encoded" -Profile live -Recursive

# 两秒刷新一次
.\Compress-Video.ps1 -InputPath "D:\Videos" -OutputPath "D:\Encoded" -Profile live -Recursive -ProgressRefreshSeconds 2

# 在计划任务/日志重定向环境关闭交互式进度条；结构化日志仍会每 30 秒记录进度
.\Compress-Video.ps1 -InputPath "D:\Videos" -OutputPath "D:\Encoded" -Profile live -Recursive -NoProgress
```

`Write-Progress` 需要正常的 PowerShell 控制台宿主；如果在计划任务或重定向输出中运行，建议使用 `-NoProgress`，然后通过 JSONL 事件检索进度。

### 关键信息突出显示（V3.17.1）

批次日志默认是一行一件事，几十个文件之后很难看出"这批到底用了什么编码器、赚了多少、哪些被拦下了"。V3.17.1 起，控制台上以 `◆` 开头的行就是这些关键信息，其余仍是普通 INFO/DEBUG：

- 批次级：本批任务（输入→输出、Profile、干跑与否）、编码策略（哪种源走哪个编码器）、保护策略（收益门槛/隔行/采样/温控/看门狗）、扫描结果（文件数 + 总字节）、本批净值（源 → 已验产物、减少多少、耗时、平均倍速）、批次结束、产物与报告位置。
- 文件级：`编码器：amf-hevc（SDR 8-bit 4:2:0 → GPU，pix_fmt=yuv420p）`、`检测到隔行场序 tt，启用 bwdif…`、处理前预估、`成功：… | 编码器=… | 估时 00:02:10（实际 00:01:22，偏差 -37%）`、低收益跳过、回退、温控暂停/恢复、跳过原因。
- 颜色只在交互式控制台启用：青=决策、绿=成功、黄=警告/跳过、红=失败、品红=批次边界。输出被重定向（计划任务、`> log.txt`）或指定 `-NoColor` 时自动退回纯文本；**日志文件、CSV、JSONL 里永远不写转义序列**，`◆` 会保留，JSONL 对应事件带 `"key": true`，可以直接筛关键事件：

```powershell
# 只看关键事件（V3.17.1 起）
Get-Content "$env:LOCALAPPDATA\FFmpegBatchEncoder\logs\video\*\events-*.jsonl" | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object key

# 控制台不想上色（例如把输出再转到工单系统）
.\Compress-Video.ps1 -InputPath "D:\Videos" -OutputPath "D:\Encoded" -Profile movie -NoColor
```

原来那条塞满所有参数的"批次开始"长行降级为 `DEBUG`（日志文件里仍可查，JSONL 的 `batch-start` 事件字段一个不少），控制台换成上面三行关键信息。

### 挂起看门狗（V3.8.8）

进度读取改为带超时的异步等待：FFmpeg 连续 `-StallTimeoutSeconds` 秒（默认 600，0=关闭）没有任何 stdout 进度输出时，判定为挂起（坏盘、网络盘断连、驱动卡死等），终止该 FFmpeg 进程并把文件记为 `FAILED`（事件 `ffmpeg-stalled`），批次继续处理后续文件，不再整晚卡死。阈值必须至少为 `-ProgressRefreshSeconds` 的 3 倍，否则启动时直接拒绝。注意 `+faststart` 在编码结束后重写 moov  atom 期间也没有进度输出，多 GB 输出在慢盘上可能静默数十秒到数分钟，默认 600 秒已覆盖常见场景；网络盘输出建议显式调大阈值或关闭看门狗。1 秒的等待切片同时让 Ctrl+C 能及时中断。

```powershell
# 默认 600 秒无进度即终止当前文件
.\Compress-Video.ps1 -InputPath "D:\Videos" -OutputPath "D:\Encoded" -Profile live -Recursive

# 慢盘/超大输出放宽到 30 分钟；0 关闭看门狗（恢复旧的无限等待行为）
.\Compress-Video.ps1 -InputPath "D:\Videos" -OutputPath "D:\Encoded" -StallTimeoutSeconds 1800
.\Compress-Video.ps1 -InputPath "D:\Videos" -OutputPath "D:\Encoded" -StallTimeoutSeconds 0
```

### 进程等待、休眠与互斥量（稳定性边界）

异常出口上的资源回收以前有三处缺口，现在统一收进 `try/finally`：

- **进程等待都有上限**：`Wait-ProcessExitBounded` 负责"进程该退却没退"——等待超时后强杀进程树、再给 10 秒收敛窗口，仍收不回来就记 `process-kill-timeout` / `process-kill-unreaped`，让该文件按 `FAILED` 记账，不再有裸 `WaitForExit()` 把整批挂死。唯一保留无上限等待的是 `TimeoutSeconds = 0` 的分支，那是调用方显式要求"不限时"（长解码验证）。
- **休眠请求成对**：`SetThreadExecutionState` 的请求改为在受保护区内发出，恢复只由 `finally` 调一次（`Exit-KeepAwake` 幂等）。空输入、输出碰撞预检抛错、Ctrl+C、终止性错误都不会再把机器钉在"禁止休眠"状态。
- **输出根互斥量**：图片流水线的 `ReleaseMutex` 从批次末尾挪进 `finally`，空输入 `return`、`-WhatIf`、预检抛错都不会再让那个输出根长期 `SKIPPED_LOCKED`。同时接管 `AbandonedMutexException`：上一个实例被强杀时互斥量是 abandoned 状态，`WaitOne` 抛异常但所有权已经转过来，现在按"已获得"继续并记 `mutex-abandoned-adopted`，不再整批判 `SKIPPED_LOCKED`。
- **source 模式的输入根锁**（V3.29.28）：source 没有集中输出根，以前完全不抢锁，两个实例跑同一源树会互相覆盖产物与清单。现在按每个输入根各抢一把命名互斥量（`D:\a` 与 `D:\a\sub` 必然在父根上撞车）；降级规则和输出根一致但方向不能反——Global 对象建不出来才退 Local，建得出来却抢不到就是确实有人在跑，整批 `SKIPPED_LOCKED`，不许退到 Local 蒙混。
- **发布不再"先判后动"**（V3.29.28）：以前 `Test-Path` 判完再 `Move -Force`，两步之间目标被别的实例或程序创建出来就会被静默覆盖，而"不覆盖无主产物"是 source 模式唯一的保命条款。现在发布走 `lib\Fbe.Common.ps1` 的 `Publish-FileAtomically`：默认只创建不覆盖（`File.Move` 在目标存在时直接失败），只有续跑门禁明确放行（`-Overwrite` 且不是无主产物）才走原子 Replace；最后一刻才出现的同名文件按竞态收口，写 `file-publish-race-existing` 并给出既有产物的判定。
- **探测不再串在父进程里**（V3.29.29）：以前每个候选都由父进程排队跑一次 `vipsheader -a`，`-MaxWorkers` 只加速编码、探测照旧串行，小文件多的时候并发几乎白给。现在除 `-WhatIf`（预检清单要真结果）外一律不探，交给真正处理该文件的一方——并发模式下就是各 worker 自己探，探测与编码一起并行；串行模式顺序与以前完全一致。依赖探测的三道门禁（读头失败 / 多帧多页 / 格式白名单）随之下移，判定文案不变；`-WhatIf` 仍走父进程探测。

对应的回归脚本是 `Test-Stability-Bounds.ps1`（空目录、强杀接管、截断源、静态无界等待检查共 12 项；缺 libvips 时图片相关用例自动跳过并以退出码 2 结束，可加 `-KeepWorkDirectory` 保留临时目录排查）。
### 旧清单补写（V3.15.1）

从 V3.14.0 升上来时，已有产物的清单没有内容指纹，`hash` 口径下第一次续跑会判 stale、整库重压一遍。`Repair-ResumeManifest.ps1` 把这一步变成显式的一次性操作：

```powershell
# 先看会改哪些：只报 WOULD_ADOPT，不落盘
.\Repair-ResumeManifest.ps1 -Path "D:\Encoded" -WhatIf

# 确认后实际补写；逐条结论另存 CSV
.\Repair-ResumeManifest.ps1 -Path "D:\Encoded" -ReportPath ".\manifest-repair.csv"
```

**清单主目录改过之后（V3.29.63）**：`-Path` 指到清单主目录时加 `-FollowLegacyDirs`，工具会顺带读该目录下的 `.legacy-dirs.txt`（队列每次启动按快照重写，一行一个绝对路径），把历史主目录里的清单也扫进来——引擎本来就跟这条链读清单，工具不跟的话，那些清单会变成"引擎认、工具看不见"，永远补不上指纹：

```powershell
.\Repair-ResumeManifest.ps1 -Path "$env:LOCALAPPDATA\FFmpegBatchEncoder\manifests" -FollowLegacyDirs -WhatIf
```

链可以继续往下跟（旧主目录自己也可能留着一份列表），按绝对路径去重；列表里写到的目录不存在只告警、不中断；`-Path` 传的是单个清单文件时这个开关不起作用。

它只处理"源大小 + 修改时间 + 产物大小三项都与清单一致"的条目，其余按 `SKIP_SOURCE_CHANGED` / `SKIP_OUTPUT_SIZE_MISMATCH` / `SKIP_OUTPUT_SIZE_UNKNOWN`（清单未记产物大小）/ `SKIP_SOURCE_CONTENT_CHANGED` 跳过并且不改清单（清单是整体重写，所以"没改"可以逐字节验证）。改写前留 `<清单>.bak-<时间戳>` 备份（`-NoBackup` 可关闭），并写入 `fingerprintBackfilledUtc` / `fingerprintBackfillSource` 两个审计字段。

真正需要它的是视频：V3.14 的视频清单没有 `sourceSha256`，不补就得重压。图片旧清单本来就带 `source.sha256` 和 ISO 时间串，实测用 `c14e584` 的脚本产出清单、再用 V3.15.1 续跑，直接 `SKIPPED_EXISTS`、0 字节重压；对图片而言补写只是把时间戳换成整数 ticks 并留下口径标记，可选。

边界：它无法分辨"同大小、同 mtime、内容被换过"的源——那正是 metadata 口径的信任级别，所以建议先 `-WhatIf`。对应回归是 `Test-Manifest-Migration.ps1`（28 项；缺 libvips 时图片侧用例跳过并以退出码 2 结束，视频侧照常断言）。

### 给已有产物补写封面（V3.23.1，V3.24.0 按事务重做）

HEVC 产物在**没装 HEVC 解码扩展**的 Windows 上没有缩略图：外壳要解一帧才知道画什么，而本机连 HEVC 扩展都没装（`0x8004B200`）。装扩展要花钱，重压一遍要几小时，第三条路是把一帧画面作为 `attached_pic` 写进 MP4 的 `covr` atom——外壳取封面即可，不解码视频。

```powershell
# 先看会改哪些
.\Add-VideoThumbnail.ps1 -Path "D:\Encoded\Movies" -Recurse -WhatIf

# 确认后补写；逐条结果另存 CSV
.\Add-VideoThumbnail.ps1 -Path "D:\Encoded\Movies" -Recurse -ReportPath ".\thumb-backfill.csv"

# 换个取帧位置/尺寸：25% 处、480 长边（旧名 -MaxWidth 仍可用）
.\Add-VideoThumbnail.ps1 -Path "D:\Encoded\Movies" -Percent 25 -MaxEdge 480
```

它是 `-c copy` 重封装，不解码视频、不重压，单文件 0.5~1.5 s；封面默认 640 长边、总时长 10% 处取帧、JPEG q=4，约 11~43 KB（本机 9 集实测；1 小时片源也只加这么多）。10% 而不是第 0 帧，是为了避开黑场和版权页；HDR 源会走 zscale+tonemap，否则封面发灰。默认只碰 `*.hevc.mp4`，`-Include "*.mp4"` 才处理全部 MP4。

**改的是用户唯一副本，所以按事务做**：每个目标先取引擎同款互斥 `Global\FFmpegBatch_<sha256(产物)>`（拿不到判 `SKIPPED_LOCKED`，不排队）；临时文件与备份都带本次运行的唯一后缀；旧版固定名 `.thumb.tmp.bak` 残留只改名让位，不删；`File.Replace` 成功后立即置 `published`，时间戳恢复、可选 `-DecodeVerify`、清单写回全部成功后才删备份；清单失败或发布后异常会把备份换回原处（换不回来才记 `FAILED_AFTER_PUBLISH` 并保留备份）。`-KeepBackup` 可无条件保留原件。

**清单必须一起改，否则白干**：`Test-ExistingOutput` 把 `outputBytes` 当复用键，回填后产物变大，清单不改，下次续跑直接判 stale、整批重压。脚本写回 `outputBytes`、`thumbnailBackfilledUtc` 与 V3.24.0 契约字段（`thumbnailMode/Source/Status=created`、`thumbnailWidth/Height/Bytes`、`thumbnailParamHash`、`outputVideoStreamCount`）；清单里的封面指纹与引擎算法一致，回填后续跑是干净的 `SKIPPED_EXISTS`，不会冒 `thumbnail-params-changed`。如果清单记录的字节数与回填前的产物本来就不一致，它不改清单，只报 `SIDECAR_SIZE_MISMATCH` 并保留备份；找不到清单则报 `NO_SIDECAR`。这两种情况都意味着**下一批会拒收该产物**：有清单但字节对不上判 `SKIPPED_INVALID_EXISTING`，完全没清单判 `SKIPPED_UNTRACKED_EXISTING`，引擎不会覆盖它。产物与清单分居两地时用 `-SidecarDirectory` 指过去，按文件名查找。

边界：已有封面默认跳过，`-Overwrite` 才替换（替换时先脱掉旧封面，产物里始终只有 1 份 `covr`）。替换是同一目录内的原子替换并恢复原创建/修改时间，但 **SHA-256 会变**——自己用哈希校验归档的，把这一步排在校验之后。资源管理器有缩略图缓存，补完还是旧图就改个名或清 `thumbcache` 再看。想关掉预览里的画面内容，用 `-Percent` 换个不敏感的位置，或者干脆别跑。

实测（本机 i5-13400F + RX 6650 XT）：20 s 切片 0.65 s 出封面，外壳从 `0x8004B200` 变成 `THUMB 640x360`；竖屏源得 360x640；10bit 源正常。脚本 `#Requires -Version 5.1`；事务化重做后在 5.1 上只实跑过 `-WhatIf`（参数解析、候选枚举、`WOULD_ADD` 判定），真实写入路径由 pwsh 7 验证——5.1 上互斥体与唯一后缀的用法本身没有 7 专属语法，但未再跑整批写盘。

### 探测超时（V3.10）

`-ProbeTimeoutSeconds`（默认 120，0=关闭）给编码前那次 ffprobe 探测加了上限。坏盘、休眠后没醒的移动硬盘、掉线的网络共享会让 ffprobe 永远不返回，以前整批在第一条日志之后就卡住；现在超过阈值即终止进程树，该文件记 `FAILED`、事件 `probe-timeout`，批次继续处理后面的文件。超时的文件不会再用一次探测去补分辨率分类，避免坏盘上每个文件交两倍等待时间。

```powershell
# 默认 120 秒；慢速网络盘放宽，或用 0 恢复无限等待
.\Compress-Video.ps1 -InputPath "\\NAS\Videos" -OutputPath "D:\Encoded" -ProbeTimeoutSeconds 600
```

### 输出路径冲突预检（V3.10）

因为中文输入法常把扩展名前的分隔符打成全角标点，脚本会把点号以外的分隔符也当成扩展名边界，于是 `demo.mp4` 与 `demo。mp4` 都会解析成 `demo`，都映射到同一个 `demo.hevc.mp4`。批次开始前会用与正式处理完全相同的路径生成函数做一次全批次预检（不区分大小写），发现冲突直接终止整批并写出 `output-path-collision` 事件，**不会自动改名，也不会用 `-Overwrite` 让两个源互相覆盖**。请重命名其中一个源文件后重跑。

### AMD AMF 快速编码

```powershell
.\Compress-Video.ps1 -InputPath "D:\Videos" -OutputPath "D:\Encoded-AMF" -Profile live -Encoder amf-hevc -Recursive
```

`-Encoder auto` 的回退规则在 V3.17.1 起区分失败原因：只有**编码器初始化/编码**失败才回退 x265 并重跑；磁盘写满、写权限被拒、源文件损坏或读不到这类 IO/源问题直接判 `FAILED`（错误信息带分类），不再白跑一遍 x265——一小时素材在 slow 档上重试要三小时，最后还是同一个错误。分类规则是纯函数 `Get-EncoderFallbackVerdict`，由 `Test-Encoder-Fallback.ps1` 单测覆盖。

### 跳过已经是 HEVC 的源

```powershell
.\Compress-Video.ps1 -InputPath "D:\Videos" -OutputPath "D:\Encoded" -Profile live -SkipExistingHEVC -Recursive
```

默认不启用 `-SkipExistingHEVC`，因为高码率 HEVC 有时仍有体积优化空间；但对低码率 HEVC 建议先试压，不要盲目二次编码。`-SkipExistingHEVC` 与 `-Overwrite` 同时给出时，前者仍然生效：`-Overwrite` 只跳过续跑判定，不改变"已是 HEVC 且无需缩放就跳过"这条规则；要强制重压请去掉 `-SkipExistingHEVC`。

V3.9 起该开关只在**确实无事可做**时生效：源已是 HEVC 且不需要缩放/SAR 归一才标记 `SKIPPED_EXISTING_HEVC`（原因 `SOURCE_ALREADY_HEVC_NO_SCALE`）。带 `-MaxHeight`/`-MaxShortEdge` 跑 4K HEVC 库时，需要下采样的文件会正常重压；此前跳过判定排在缩放计算之前，整个 4K HEVC 库会被原样跳过、一帧不缩。V3.29.146 起该判定也排在 `field_order`/`idet` 探测之前：未声明场序的 HEVC 源直接判 `SKIPPED_EXISTING_HEVC`，不再白跑最多 3 次 idet 解码；代价是 `InterlacePolicy=skip` 下的隔行 HEVC 源状态也变为 `SKIPPED_EXISTING_HEVC`（此前是 `SKIPPED_INTERLACED`，同为跳过）。

### 重新压制已有目标

```powershell
.\Compress-Video.ps1 -InputPath "D:\Videos" -OutputPath "D:\Encoded" -Profile live -Overwrite -Recursive
```

默认已有目标必须同时满足 FFprobe 可读、来源清单（旁置或在 `-ManifestDirectory` 集中）匹配、输出字节数/尺寸/位深/时长结构一致才会标记 `SKIPPED_EXISTS`。这里的“验证”是来源/清单/容器结构匹配，不代表每次续跑都会重新完整解码；完整解码只在新输出发布前默认执行，既有输出需加 `-VerifyExistingDecode` 才会重新完整读取。清单从 V3.10 起用 `validationVersion`/`structureVerified`/`fullDecodeVerified`/`fullDecodeVerifiedAt`/`decodeVerifySkipped` 记录**验证等级**，CSV 的 `ValidationLevel` 列为 `FULL_DECODE` / `STRUCTURE_ONLY` / `UNKNOWN`（旧清单没有这些字段即 `UNKNOWN`）；`-NoDecodeVerify` 产生的输出永远是 `STRUCTURE_ONLY`，续跑不会把它改写成完整解码通过。汇总里 `verifiedFileCount` 仍是“清单与结构匹配”的数量，另有 `fullDecodeVerifiedFileCount`、`structureOnlyFileCount`、`unverifiedFileCount` 与 `validationBreakdown` 分开计数。清单中的 FFmpeg 版本与源文件绝对路径只作为来源记录、不参与匹配：升级 FFmpeg、移动输入目录或改盘符/目录名都不会作废已验证输出（版本不一致会在批次日志里记录一次）；源文件用文件名、字节数、最后修改时间和 SHA-256 识别（改名源文件会被判为 stale）。新清单还会记录 `encoderParamHash`（x265 参数串或 AMF QP 组合的 SHA-256）和 `audioPolicyVersion`：以后修改 aq-mode/psy-rd 或音频回退策略会让旧输出变成 `SKIPPED_STALE_EXISTING`；V3.8.3 及更旧的清单没有这两个字段时按“未记录”兼容，不会被作废。V3.7 及更旧版本的清单会标记为过期，需要显式 `-Overwrite` 重新建立 V3.8 清单；没有清单的旧版输出会标记 `SKIPPED_UNTRACKED_EXISTING`；源/参数不匹配会标记 `SKIPPED_STALE_EXISTING`；损坏或结构与 V3.8 清单不一致会标记 `SKIPPED_INVALID_EXISTING`。这些需处理状态会使批次返回非零；使用 `-Overwrite` 明确重新压制。唯一的例外是源文件旁模式下的无清单同名产物：`-Overwrite` 也不覆盖（可能是真正的 `X.hevc.mp4` 源），默认只跳过那一个文件（`SKIPPED_UNTRACKED_EXISTING`，同批其它文件照常编）——要么删掉那一个文件后重跑，要么显式加 `-ReplaceUntracked` 让本工具替换它（只在 `-OutputMode source` 下有效：替换走临时文件 + 原子替换，失败回滚，替换后写回来源清单，源文件仍只读，事件 `file-replace-untracked`）。覆盖前先验证新临时文件，并在发布新输出前把旧清单**挪进事务备份**（V3.29.121，`<清单名>.fbe-mbak-<时间戳>`，同目录改名）：仍保证中断后旧清单不会错误绑定新文件，但发布失败、旧产物回滚到位时旧清单会原样放回，不会让旧产物变成"无来源清单的文件"；发布成功后备份即删，新清单随后写入。目标位置已被别的实例换成新文件时不恢复，备份留原处可人工追查。

**续跑指纹（`-ResumeFingerprint`）**：默认为 `hash`——续跑除比对文件名/字节数/mtime 外，还会重算源文件 SHA-256 并与清单里的 `sourceSha256` 比对。复制、同步、备份还原、批量替换都可能让源文件“字节数相同、mtime 也被写回原值”，只有内容哈希能识别这类替换；视频侧按 4 MB 分块流式读取，不会把数 GB 源整读进内存。开销对比：x265 编码是分钟到小时级，同盘哈希通常是秒级（4 GB ≈ 3 秒），所以默认打开。确实不会变的源（只读归档盘、一次性批次）可用 `-ResumeFingerprint metadata` 退回“只信 size+mtime”，此时 CSV 的 `FingerprintMode` 列与 summary 的 `resumeFingerprint` 会如实写 `metadata`，不要把它当成内容校验。升级注意：旧清单没有 `sourceSha256`，在 `hash` 口径下会判 `SKIPPED_STALE_EXISTING`（原因 `MANIFEST_HAS_NO_SOURCE_SHA256`），需要 `-Overwrite` 重压一次；暂时不想重压，可先用 `-ResumeFingerprint metadata` 跑一轮，新产出的清单才带哈希。V3.29.5 起第一次哈希与 ffmpeg 并发执行，所以 `sourceSha256` 的语义是"哈希开始读源那一刻的字节"（SSD 上数秒、机械归档盘上可能数分钟）；发布前的复核只把这个窗口收窄到发布为止，不能证明被编码的就是被哈希的那份字节，这一条是写明的取舍。

**第三档 `sample`（V3.29.147）**：`-ResumeFingerprint sample` = 大小 + mtime + 抽样内容指纹——对头（偏移 0）、中（`floor(len/2) - 512 KiB`，不足取 0）、尾（`max(0, len - 1 MiB)`）三段各 1 MiB 窗口按偏移升序去重后送进同一个 SHA-256（`lib\common\CommonHash.ps1` 的 `Get-SampledFileSha256`；按起始偏移去重，1–3 MiB 小文件的不同起点窗口区间重叠时重叠字节按各自偏移重复计入，结果确定且总读量仍封顶 3 MiB）。视频清单写 `sourceSampleSha256`、图片清单写 `source.sampleSha256`、音频 sidecar 写 `source.sampleSha256`，同时 `fingerprintMode` 记 `sample`，全量哈希字段按实留空。清单兼容规则：① 视频与音频的 `metadata` 产物（两种哈希都没有）在 `hash` 与 `sample` 口径下都判 `SKIPPED_STALE_EXISTING`（视频 `MANIFEST_HAS_NO_SOURCE_SHA256` / `MANIFEST_HAS_NO_SOURCE_SAMPLE_SHA256`，音频理由写明缺哪种指纹）；图片的 `metadata` 产物仍记全量 `source.sha256`（mtime 变化时靠它区分 touch 与改写），所以在 `hash` 与 `sample` 口径下都退回全量哈希复核、未改动可复用；② `sample` 产物切回 `hash` 判 stale（没有全量 `sourceSha256`），需 `-Overwrite` 或先用 `Repair-ResumeManifest.ps1` 补全量哈希（补写后 `fingerprintMode` 变 `hash`，清单里的抽样值保留但不再使用）；③ `hash` 产物或清单在 `sample` 口径下**退回全量哈希复核**（至少同等强度，不会为换口径把旧归档库重压一遍）——未改动可正常复用，被改写仍判 stale；④ 编码/处理期与 `hash` 一样先取源文件读锁，拿不到锁时发布前再新鲜抽一次三段窗口比对。盲区：只覆盖三段窗口，窗口之外的"同大小同 mtime"改写抓不到；怀疑时用 `-ResumeFingerprint hash` 复核。

## 5. 自动检测、分辨率策略与保护措施

脚本用 FFprobe 读取源编码、宽高、分辨率类别、帧率、时长、像素格式、位深、色彩元数据、交错标志、源码率、音轨和文本字幕数量。实拍/电影/MMD 属于内容语义分类，不能仅凭 FFprobe 元数据可靠判断，因此通过各自输入目录或 `-Profile` 明确选择。

默认不缩放，按源分辨率输出；不改变帧率/时间戳。可通过 `-MaxHeight` 设置最高输出高度，只有高于限制的源才会下采样，不会放大低分辨率源。缩放使用 Lanczos 并按源显示宽高比计算偶数宽度。

| 参数 | 行为 |
|---|---|
| 默认 `-MaxHeight 0` | 720p、1080p、1440p、4K 均保留原始宽高 |
| `-MaxHeight 1080` | 4K/1440p 降到最高 1080p；720p 保持 720p |
| `-MaxHeight 1440` | 所有显示高度超过 1440 的源按比例降到最高 1440p；低于 1440p 不变 |
| `-MaxHeight 2160` | 只限制源高度高于 2160 的视频，不做任何放大 |
| `-MaxShortEdge 1080` | 限制短边：横屏 4K→1920×1080，竖屏 4K→1080×1920，两者像素量一致 |
| `-MaxShortEdge 720` | 同上，横屏→1280×720，竖屏→720×1280 |

`-MaxHeight` 与 `-MaxShortEdge` 互斥，同时指定会在启动时直接报错。需要"同一像素预算、不分横竖"时用 `-MaxShortEdge`；需要"不管多宽，只限高度"时沿用 `-MaxHeight`。

当前可自动处理 SDR 8-bit 4:2:0 和 SDR 10-bit 4:2:0。`Encoder=auto` 对 SDR 8-bit 选择 AMF，对 SDR 10-bit 选择 x265 Main10；HDR10（PQ + BT.2020 + 10-bit 4:2:0）走 x265 Main10 直通并保留 mastering/CLL SEI；HLG、Dolby Vision（需 RPU 直通）和"只有 HDR 侧数据、没有 PQ transfer"的素材仍保护性跳过。BT.2020 primaries 单独出现不直接判 HDR，若 transfer 明确为 bt709 等 SDR 值则允许压制，并将已知色彩标签按编码器能力写入。若 HDR 元数据缺失或素材标签本身不可信，仅凭 FFprobe 无法百分之百识别 HDR；疑似 HDR 素材应人工核验。4:2:2、4:4:4、12-bit/更高或未知像素格式保护性跳过。`field_order` 为 tt/bb/tb/bt 时，默认 `-InterlacePolicy auto` 加入 bwdif 去隔行；显式 `-InterlacePolicy skip` 才会保护性跳过。`field_order` 为 unknown/缺失时，`-InterlaceProbeSeconds`（默认 2，0=关闭）驱动 `idet` 在 10%/50%/90% 三处各取一窗实测：隔行帧占比 ≥0.2 判隔行并按 TFF/BFF 比例定场序后去隔行，否则按逐行处理。gamma22/gamma28 的 SDR transfer 无法写入 HEVC VUI，会继续压制但输出 transfer 标记为 unknown 并记录警告。HDR10 直通的边界：不做色调映射、不做 HDR→SDR 降级，输出仍是 PQ；Dolby Vision 的 RPU 尚未直通，HLG 尚未实测，这两类继续跳过。

默认 x265 线程池为 8、frame-threads 为 2（参数可配置），目的是降低长时间满线程的概率，不是严格的 CPU 百分比限制。请监控温度、功耗和实际速度，不建议并行启动多个 x265 批次。

编码开始前会预检输出磁盘剩余空间（V3.8.8）：可用空间小于源文件大小时直接记为 `FAILED` 并提示清理空间或更换 `-OutputPath`，避免压了几小时才因磁盘写满失败。按源大小预留是保守口径——CRF 输出可能合法地大于源（见“输出比源大”告警），且 `+faststart` 还会再重写一遍文件。网络盘（UNC）输出无法取剩余空间，跳过该预检；剩余空间会记录在 `source-probe` 事件的 `outputDriveFreeBytes` 字段。

输出路径保留输入相对目录结构，减少递归批处理同名文件冲突。目录名中的空格、中文和标点（包括 `[ ]`）会按原样保留；`[ ]` 不会被当成 PowerShell 通配符。文件命名：非 MP4 输入为 `原名.源扩展名.mp4`；MP4 输入为 `原名.hevc.mp4`。中文输入法把扩展名分隔符打成全角标点时（如 `视频。mp4`、`视频．mp4`），按 MP4 处理并输出 `原名.hevc.mp4`，不会生成 `原名.mp4..mp4`。

## 6. 音频、字幕与兼容性

- AAC、MP3、AC3、E-AC3、ALAC 音轨：尝试直接复制，避免无意义的二次有损编码。
- FLAC 和常见 PCM 音轨：转成 ALAC，保持解码后的 PCM 无损；体积可能变大。
- 其他音频格式：转 AAC。回退码率按声道数：单声道 128k、立体声 192k、3–4 声道 256k、5.1 320k、7.1 448k；MP4/手机兼容性优先。
- MP4 文本字幕：转换为 `mov_text`。ASS/SSA 的字体、特效和复杂排版可能丢失；PGS/DVD 位图字幕不会写入 MP4。
- 不保留 MKV 附件、字体附件和封面图；只处理第一条非封面视频流。

HEVC Main 8-bit 兼顾现代 Windows/手机，但部分 Windows 设备可能仍需 HEVC 扩展；不能保证每一台旧设备都支持。若兼容范围扩展到老电视/老手机，另做 H.264 版本。

## 7. 日志、进度、检索与恢复

输出结构示例：

```text
D:\Encoded\Movies\
├── title.mkv.mp4
├── title.mkv.mp4.ffmpeg-batch.json   # 输出来源/设置清单，用于安全断点跳过
└── _logs\
    ├── batch-YYYYMMDD-HHMMSS-fff-{8位GUID}.log          # 人类可读主日志
    ├── events-YYYYMMDD-HHMMSS-fff-{8位GUID}.jsonl       # 结构化事件/进度日志
    ├── report-YYYYMMDD-HHMMSS-fff-{8位GUID}.csv         # 每个文件完成后立即检查点保存
    ├── summary-YYYYMMDD-HHMMSS-fff-{8位GUID}.json       # 批次总览
    └── ffmpeg-YYYYMMDD-HHMMSS-fff-{8位GUID}\           # 每个输入文件独立 stderr 日志
        ├── 00001_title.ffmpeg.log
        └── 00002_clip.ffmpeg.log
```

**日志落点（V3.25.15）**：三个引擎（视频/图片/音频）的日志、事件流、CSV、summary 默认写到
`%LOCALAPPDATA%\FFmpegBatchEncoder\logs\<video|image|audio>\<runId>\`，输出目录里不再生成 `_logs`——
镜像、备份、同步工具不会再把日志当数据搬走。显式 `-LogDirectory <路径>`（音频侧同义参数 `-LogDir`）
原样使用；队列会为每个 job 传 `<队列日志根>\jobs\<jobId>`，`queue-<jobId>.log` 与引擎日志放在相邻位置。
日志目录建不出来（权限、漫游配置、盘掉线）时降级到 `%TEMP%\ffmpeg-batch-encoder-<engine>-logs-<runId>`，
并在控制台与事件里留一条 `log-dir-fallback`，批次照常跑完；**降级只影响日志，清单仍读写 `-ManifestDirectory`**
（V3.29.60 起三引擎都这样，`Test-Log-Directory.ps1` 里有"日志降级 + 二次续跑仍 `SKIPPED_EXISTS`"的用例）。
`-Plan` / `-WhatIf` 仍走临时目录，不留默认目录。
`Search-Logs.ps1` 的默认检索根随之改成这个用户级日志根（旧的 `D:\Encoded\_logs` 仍可用 `-Root` 指过去）。

### 日志内容

- 主日志：批次开始、文件扫描、源媒体参数、跳过原因、错误、编码结果、批次汇总。
- JSONL 事件日志：每行一个 JSON 事件，含时间、级别、事件类型、源文件、输出文件、预设、CRF、状态；编码期间每 30 秒记录一次进度快照。
- CSV 报告：逐文件完成时间、源/输出精确字节数、MB、缩减百分比、压缩比、`LargerThanSource`、源报告码率及依据、输出视频/总码率、分辨率、帧率、源编码/像素格式、音轨/字幕数、EncodeFPS、实时倍速、每小时源视频预计耗时、编码耗时、总耗时、验证等级（`ValidationLevel`）、状态和独立 FFmpeg 日志路径。质量参数分列：`RateControl` 是实际码控模式（`CRF` 或 `CQP`）、`QualityTarget` 是质量目标值、`QpI`/`QpP` 是 AMF 实际用的 QP（x265 行为空），`CRF` 列保留兼容但只表示"质量目标参数"，AMF 下它等于 QP 基准而不是 CRF。CSV 使用 UTF-8 BOM，中文 Windows 的 Excel 可直接打开中文路径。每处理完一个文件就写入一次，异常中断也能保留已完成记录；`-Since` / `-Until` 对 CSV 记录按逐文件完成时间筛选。
- 批次 JSON 汇总：扫描文件数、成功/失败/跳过数、输入/输出总量、成功文件的整体缩减率、输出比源大的文件数、总编码时间，以及验证等级分布（`manifestMatchedFileCount`、`fullDecodeVerifiedFileCount`、`structureOnlyFileCount`、`unverifiedFileCount`、`validationBreakdown`）。
- 独立 FFmpeg 日志：保存该文件的 stderr 诊断输出；失败时主日志会附上最后 25 行摘要。

> 图片流水线的日志与视频侧同构，只是每类文件名都插了 `image` 标记：`batch-image-*.log`、`events-image-*.jsonl`、`report-image-*.csv`、`summary-image-*.json`、`vips-*.log`。`Search-Logs.ps1` 用 `-MediaType` 区分两条流水线（见下节）。

### 日志检索

```powershell
# 检索 D:\Encoded 下所有批次的最近 100 条事件和文件报告
.\Search-Logs.ps1 -Root "D:\Encoded"

# 只看逐文件失败结果，避免阶段事件重复
.\Search-Logs.ps1 -Root "D:\Encoded" -FailuresOnly -RecordType Report

# 检索电影配置成功记录
.\Search-Logs.ps1 -Root "D:\Encoded" -Status SUCCESS -Profile movie -Last 50

# 只看 4K/更高分辨率压制结果
.\Search-Logs.ps1 -Root "D:\Encoded" -ResolutionClass UHD_4K_PLUS_CLASS -RecordType Report -Last 0

# 只看 720p 类别源文件的失败记录
.\Search-Logs.ps1 -Root "D:\Encoded" -ResolutionClass HD_720P_CLASS -FailuresOnly -RecordType Report -Last 0

# 按源文件名或路径片段检索
.\Search-Logs.ps1 -Root "D:\Encoded" -Source "movie01"

# 检索每 30 秒写入的编码进度快照
.\Search-Logs.ps1 -Root "D:\Encoded" -Keyword "编码进度" -Level DEBUG -RecordType Event

# 搜索错误关键词，并进一步扫描 FFmpeg stderr 日志
.\Search-Logs.ps1 -Root "D:\Encoded" -Keyword "invalid data" -IncludeFFmpegLogs

# 检索最近一天的事件，0 表示不限制条数
.\Search-Logs.ps1 -Root "D:\Encoded" -Since (Get-Date).AddDays(-1) -Last 0

# 检索 Benchmark 的 MMD 测速结果（事件和 CSV 报告）
.\Search-Logs.ps1 -Root "D:\Encoded\benchmark-results" -Profile mmd -RecordType Report -Last 20

# 按 Benchmark 输入样片路径检索
.\Search-Logs.ps1 -Root "D:\Encoded\benchmark-results" -Source "sample_movie.mkv" -Last 0

# 导出检索结果
.\Search-Logs.ps1 -Root "D:\Encoded" -FailuresOnly -ExportCsv "D:\Encoded\failed-items.csv"
```

不传 `-Root` 时默认扫描 `%LOCALAPPDATA%\FFmpegBatchEncoder\logs`（V3.25.15 起的引擎默认日志根）；传了 `-Root` 就按你给的根递归扫描，例如 `D:\Encoded` 同时包含根级 `_logs`、`Live\_logs`、`Movies\_logs` 和 `MMD\_logs` 时不会漏掉任何一类。支持的过滤参数：

- `-Keyword`、`-Source`、`-Level INFO/WARN/ERROR/DEBUG`、`-Profile`、`-Since`/`-Until`、`-Last`（0 表示不限）、`-FailuresOnly`、`-IncludeFFmpegLogs`、`-ExportCsv`（UTF-8 BOM；整行任何字符串单元格以 `= + - @ \t \r` 开头都会加前导单引号，免得 Excel 把日志原文当公式执行，V3.29.37）
- `-MediaType all/video/image`：按文件名里的 `-image-` 标记分流两条流水线（`events-image-*`、`report-image-*`、`batch-image-*` 归图片，其余归视频）；逐文件诊断日志按后缀判定（`*.vips.log` 归图片、`*.ffmpeg.log` 归视频），所以 `-MediaType image -IncludeFFmpegLogs` 能查到 vips 报错。选具体类型时 `-Status` 与 `-Profile` 的可选值也收窄到那一条流水线
- `-Profile`：视频 `live/movie/mmd`，图片 `photo/graphics`（`-MediaType all` 时四值都可用）
- `-ResolutionClass`：SD_BELOW_720P / HD_720P_CLASS / FHD_1080P_CLASS / QHD_1440P_CLASS / UHD_4K_PLUS_CLASS；Report 读取 CSV 的 `ResolutionClass` 列，Event 读取 JSONL 的 `resolutionClass`，旧日志没有该字段时匹配不到（图片侧没有分辨率分档，这一项对图片记录恒不命中）
- `-Status`：视频侧 SUCCESS、FAILED、ABORTED、PLANNED、SKIPPED_EXISTS、SKIPPED_INVALID_EXISTING、SKIPPED_STALE_EXISTING、SKIPPED_UNTRACKED_EXISTING、SKIPPED_HDR、SKIPPED_AMBIGUOUS_BT2020、SKIPPED_UNSUPPORTED_FORMAT、SKIPPED_AMF_10BIT、SKIPPED_INTERLACED、SKIPPED_EXISTING_HEVC、SKIPPED_LOCKED、SKIPPED_NOT_MEDIA、SKIPPED_NOT_SMALLER、SKIPPED_ESTIMATED_LOW_GAIN（V3.17.0 视频低收益跳过；旧日志的 SKIPPED_HDR_OR_10BIT 仍可检索）；图片侧在此之外还有 SKIPPED_ANIMATED_OR_MULTIPAGE、SKIPPED_FORMAT_MISMATCH、SKIPPED_POLICY_PASSTHROUGH（SKIPPED_NOT_SMALLER 与 PLANNED 两侧都有）
- `-RecordType`：Event（JSONL 事件）、Report（CSV 逐文件报告）、TextLog（无 JSONL 的旧主日志）、FFmpegDiagnostic、VipsDiagnostic（libvips 每文件日志，随 `-IncludeFFmpegLogs` 一起扫）、MalformedEvent

`-FailuresOnly` 与两条流水线的“失败/需处理”口径一致：FAILED、SKIPPED_INVALID_EXISTING、SKIPPED_STALE_EXISTING、SKIPPED_UNTRACKED_EXISTING 都会命中。`SKIPPED_NOT_SMALLER`（收益不足）**不在**其中——它是保护性跳过，源文件完好，进"需处理"只会让每晚批次都报有失败；要看这类文件用 `-Status SKIPPED_NOT_SMALLER`，或 `-Keyword file-skipped-low-gain` 按事件名检索。JSONL 事件和 CSV 文件报告会以不同 `RecordType` 展示；旧版本没有 JSONL 的批次会回退检索旧 `.log`。图片 CSV 与视频 CSV 的列不同，`Search-Logs.ps1` 按文件名分流后用各自的模板拼 `Details`（视频是 codec/码率/速度，图片是目标格式/尺寸/验证等级）。

```powershell
# 只看图片批次，列出最近 50 条
.\Search-Logs.ps1 -Root "D:\Archive" -MediaType image -Last 50

# 图片侧真正需要动手的记录（产物失效/过期/未托管）
.\Search-Logs.ps1 -Root "D:\Archive" -MediaType image -FailuresOnly -RecordType Report -Last 0
```

### 失败恢复

- 先写 `.partial.mp4`，结构检查及完整解码检查通过才发布正式文件。
- 发布前会对源文件做一次“压制期间是否被改写”复核：大小与修改时间必查；`-ResumeFingerprint hash`（默认）时，正常路径在编码开始前用 `FileShare.Read` 打开并一直持有源文件只读句柄到发布结束——ffmpeg 照常能读，其它程序在压制期间写、删、改名这个源文件会收到共享冲突，发布前复核因此可直接采信后台哈希、不再重读一遍源文件（V3.29.131，事件 `source-lock-acquired` / `publish-source-rehash-skipped`）。拿不到句柄时（已有程序以写权限打开该文件）记 WARN `source-lock-unavailable`，发布前仍按原逻辑全新读一遍重算 SHA-256；这类被写入占用的源文件在后台哈希阶段同样会共享冲突并按既有语义 `FAILED`。`sample` 口径（V3.29.147）同样先取读锁再算抽样指纹，有锁时跳过发布前抽样复核（`publish-source-rehash-skipped`），没锁时发布前重新抽样比对；`metadata` 口径无这一读；大目录批次的耗时预算可少算这一遍重读。同一套"读锁 + 跳二次哈希"已扩到另外两个引擎（V3.29.147）：图片引擎在 `hash`/`sample` 口径下把源文件读锁从处理前持到发布完成，拿不到锁时发布前照旧重算一次哈希；音频引擎在 `hash`/`sample` 口径下先取锁再做编码前哈希，发布前 `Test-AudioSourceUnchanged` 只查长度/mtime——原来 hash 口径"编码前同步一次 + 发布前 `Test-FileFingerprint` 再全读一次"的双读因此消除（`SampleSha256` 则回退抽样复核）。后果与视频一致：这两个引擎在编码/处理期间对外部写入同样是共享冲突（写不进去），不再是"允许改写、发布前查出后 `FAILED`"；源已被别的程序以写权限占用时取锁失败，记 `source-lock-unavailable` 后按既有语义走（哈希那步读不动即 `FAILED`）。该读锁已在本地 NTFS 与本机 SMB 环回共享（`\\127.0.0.1\C$`）用同一回归验证通过，见 `docs/ENV-VERIFICATION-MATRIX.md` §3.2。文件提前收口（编码失败、低收益跳过、队列取消）时这份后台哈希会被取消（V3.29.146，事件 `source-hash-cancel-requested`），不再继续把整个大文件读完、和下一个文件的编码抢磁盘 IO；取消只在下一轮 4 MB 分块检查生效，5 秒等不到仍记 WARN `source-hash-abandoned` 兜底。
- 中断后，已经完成的输出会保留；重新运行时只有“输出可读且来源清单与源文件文件名/大小/最后修改时间、压制参数和输出字节数一致”的文件才会自动跳过。来源清单为旁置 `*.ffmpeg-batch.json` 文件（指定 `-ManifestDirectory` 时集中存到该目录、按产物绝对路径哈希命名，队列在源文件旁模式下自动这么做）；这是元数据指纹，不是源文件内容哈希。清单里的 FFmpeg 版本和绝对路径只记录不比对，升级 FFmpeg 或移动输入目录不会让已验证输出失效；但重命名源文件会被判为 stale。
- 旧版输出没有来源清单时会记为 `SKIPPED_UNTRACKED_EXISTING`，参数或源文件发生变化时记为 `SKIPPED_STALE_EXISTING`；损坏/结构不匹配记为 `SKIPPED_INVALID_EXISTING`。这些状态会让批次返回非零，避免把旧输出误认为本次任务成功。确认需要重压时：`SKIPPED_STALE_EXISTING` / `SKIPPED_INVALID_EXISTING` 用 `-Overwrite`；`SKIPPED_UNTRACKED_EXISTING` 在源文件旁模式下**给 `-Overwrite` 也不覆盖**（那个同名文件可能是真正的 `X.hevc.mp4` 源），只删掉这一个产物再跑，同批其它文件不受影响。恢复粒度是文件级：未完成的当前文件会从头重压，不支持从某一帧继续编码。
- 同一输出目标使用机器级（`Global\`）命名 Mutex 防止多个 PowerShell 实例同时写相同临时文件，任务计划程序与交互会话都能互斥；被另一实例占用的文件会记为 `SKIPPED_LOCKED`。没有 `SeCreateGlobalPrivilege` 的受限账号会退回登录会话级 `Local\` 并记录警告，此时跨会话仍不互斥，建议不要同时运行多个任务。
- 批次开始前会做输出路径冲突预检（V3.10）：两个不同源文件映射到同一个输出（例如 `demo.mp4` 与 `demo。mp4`）时整批拒绝执行，事件 `output-path-collision`，不加 `-Overwrite` 或加了都一样，不会自动改名。
- 失败时默认删除临时文件；`-KeepFailedTemp` 可保留排错现场。
- 源文件不会删除或覆盖。
- `-NoDecodeVerify` 可跳过新输出的完整解码验证，但不建议用于重要收藏素材。`-VerifyExistingDecode` 可在断点重跑时对已匹配的既有输出再做一次完整解码检查；它会额外读取所有跳过文件，耗时可能很长。

对已压制成果做完整复核：

```powershell
.\Compress-Video.ps1 -InputPath "D:\Videos\Movies" -OutputPath "D:\Encoded\Movies" -Profile movie -Recursive -VerifyExistingDecode
```

## 8. 回归验收

每类素材至少一段样片，确认：

- [ ] 输出宽高与源文件一致；帧率/时间戳未强制改写
- [ ] 时长误差不超过 min(2 秒, max(20 毫秒, 源视频 1 帧时长, 源时长 × 0.1%))；若源 FPS 未知则按 100 毫秒帧容差
- [ ] 音轨数量一致，完整解码通过
- [ ] MP4 在 VLC/MPC-BE 和目标手机播放正常
- [ ] 实拍检查运动、头发、暗部噪点；电影检查颗粒、暗部、渐变；MMD 检查轮廓、头发、粒子、透明效果和色带
- [ ] CSV 的 FPS、实时倍速、体积缩减和耗时合理
- [ ] 再次运行能根据旁置来源清单跳过已完成文件；变更源文件或参数能提示 stale/untracked
- [ ] 续跑行的 `DisplayWidth/DisplayHeight`、`ResolutionClass` 与首次编码一致（非方形 SAR / 旋转素材尤其要核）
- [ ] `-NoDecodeVerify` 的输出在 CSV 标 `STRUCTURE_ONLY`，summary 的 `fullDecodeVerifiedFileCount` 不计入它
- [ ] 输出目录里不存在两个源文件映射到同一个目标（碰撞预检会整批拒绝）
- [ ] 多个批处理进程不会同时写同一个输出目标；失败临时文件不会成为正式输出
- [ ] 混合跑 x265 与 AMF 时，看 `RateControl`/`QualityTarget` 而不是 `CRF` 列比较质量（两者单位不同）

建议 CRF 试压：实拍 21/22/23，电影 20/21/22，MMD 19/20/21。选肉眼不能稳定区分源片的最高 CRF，而不是机械追求最大的压缩比。


## 9. 图片批量压缩（Phase 3 + 受限并发）

这条流水线需要 **libvips 8.18.8**（`vips.exe` 与 `vipsheader.exe` 必须同目录），和使用 FFmpeg 的视频流水线互不影响：不共享编码流程，只共享命名、日志、退出码这些约定。装好或换版本后先过门禁：

```powershell
.\Test-Image-Environment.ps1 -VipsPath "<vips 解压目录>\bin"
```

`-VipsPath` 可以给 `bin` 目录，也可以直接给 `vips.exe`。查找顺序是 `-VipsPath` → 环境变量 `VIPS_HOME`（找 `<VIPS_HOME>\bin\vips.exe`，再找 `<VIPS_HOME>\vips.exe`）→ PATH；三处都没有就报错并提示怎么给。`vipsheader.exe` 必须与 `vips.exe` 同目录、版本一致，跨目录拼两个版本会被拒绝。门禁退出码 0 表示这台机器能按方案里的契约跑，1 表示版本或保存契约不符（会逐条说明哪项不符）。**若已把 libvips 的 `bin` 目录加入用户 PATH（V3.21.0 起支持），下面所有命令都可以省略 `-VipsPath`**；改完 PATH 需要新开一个进程才生效，当前终端仍是旧环境。

拍照素材重压、截图保真，分别用 `photo` 与 `graphics` 两档：

```powershell
.\Compress-Image.ps1 -InputPath "D:\Photos\2026-11" -OutputPath "D:\Archive\Photos\2026-11" -Profile photo
.\Compress-Image.ps1 -InputPath "D:\Shots" -OutputPath "D:\Archive\Shots" -Profile graphics -Recursive
```

参数都在 `image-profiles.json` 里，**改 JSON 立即生效**（这是图片侧唯一运行时真值，脚本里没有第二份副本）：

| 档位 | JPEG | PNG | WebP | 适用 |
|---|---|---|---|---|
| `photo` | Q85 重编码 | compression 6 | Q82 + effort 4 | 照片、实拍，追求体积 |
| `graphics` | 直通不重编码 | compression 9 | lossless + effort 6 | 截图、线稿、UI 图，避免色带与文字糊边 |

`-Quality` 只在命令行临时覆盖 JPEG 的 `Q` 与 WebP 的 `Q`（`0` = 用 profile 值）；PNG 没有 Q，只有 `compression`。要长期改就改 JSON。`graphics` 档的 JPEG 直通只在"完全不用动像素"时生效——一旦要摆正、缩放或合成透明区，就会正常重编码（此时 `-Quality` 生效，默认 Q92）。`-MinGainPercent` 管"值不值得发布"（默认 3%，`0` 退回"变小就发"），与 `-Quality` 互不替代：调 Q 决定压多狠，门槛决定省这么点要不要留下。

省略 `-OutputPath` 时输出到输入根的**同级目录** `encoded-images`（输入是磁盘根目录时必须显式给）。

几个常用组合：

```powershell
# 统一转 WebP，并把长边压到 1920（不放大）
.\Compress-Image.ps1 -InputPath "D:\Photos" -OutputPath "D:\Out" -TargetFormat WebP -MaxLongEdge 1920

# 透明 PNG 转 JPEG：必须给底色（三个 0-255 的整数），否则启动就报错（libvips 会静默丢 alpha）
.\Compress-Image.ps1 -InputPath "D:\Icons" -OutputPath "D:\Out" -TargetFormat JPEG -AlphaBackground "255 255 255"

# 多个来源一次跑，用 -InputName 指定各自的输出子目录名（不给就用源目录名）
.\Compress-Image.ps1 -InputPath "D:\A\2026", "D:\B\2026" -InputName "albumA", "albumB" -OutputPath "D:\Out"

# 覆盖已有产物 / 只看清单不动文件
.\Compress-Image.ps1 -InputPath "D:\Photos" -OutputPath "D:\Out" -Overwrite
.\Compress-Image.ps1 -InputPath "D:\Photos" -OutputPath "D:\Out" -WhatIf
```

处理规则（决定了它为什么"跳过"而不是"硬压"）：

- **格式靠魔数认，扩展名只做初筛**：扫描的白名单里除了 `jpg/jpeg/jpe/jfif/png/webp/tif/tiff/bmp/avif`，还包含 `gif/heic/heif/jxl/tga/psd/svg/pdf/dng`——后者这些"认识但不支持"的格式会得到明确的 `SKIPPED_UNSUPPORTED_FORMAT`，而不是被静默忽略；只有**本来会处理的格式**（上面 10 个有可靠魔数的）读不出文件头才记 `FAILED`（视为损坏）。`fake.jpg` 实际是 PNG 会被拦成 `SKIPPED_FORMAT_MISMATCH`。
- **动画一律整帧跳过**：GIF 按 `n-pages` 判断；APNG 必须自己扫 `acTL`，因为 libvips 完全看不见这个块，转存会静默丢帧且退出码是 0。状态 `SKIPPED_ANIMATED_OR_MULTIPAGE`。注意**单帧 GIF 也不处理**（GIF 不在首版支持矩阵里），会报 `SKIPPED_UNSUPPORTED_FORMAT`。
- **同格式重压不变小就不发布**：源已经很省时（截图转 PNG）产物可能更大，记 `SKIPPED_NOT_SMALLER` 并保留源文件；显式 `-TargetFormat` 换格式不受这条限制，但每个"产物比源大"的文件都会写一条 `file-output-larger-than-source` 的 WARN 事件（`LargerThanSource` 同时留在 CSV 列与清单里），用 `Search-Logs.ps1 -MediaType image` 能直接捞出来。
- **收益不足门槛 `-MinGainPercent`（默认 3，0=关闭）**：同格式重压即使变小，省下的不到 3% 也不发布——用一次有损重编码换 0.6% 的体积是亏的（实测一批已压到极限的 42 MP 人像，Q78 只省 0.62% 且 PSNR 55 dB）。这类文件同样记 `SKIPPED_NOT_SMALLER`，`Reason` 里带实际收益与门槛，并写一条 `file-skipped-low-gain` 事件（含 `gainPercent`/`minGainPercent`）。显式换格式不参与这个门槛。
- **旋转与缩放**：有 EXIF orientation 时先摆正（`autorot`），输出 orientation 归一为 1、像素已实际旋转；`-MaxLongEdge` 只缩不放；缩放走 vips `thumbnail`，固定带 `size=force`，所以短边可以超出限制、不被等比约束回推。
- **元数据保留**：保存用 `keep=all`，ICC 与 EXIF 随输出带走（实测 3144 字节 ICC 注入样本，产物仍带同长度 profile）。不做主动色彩管理转换；CMYK JPEG 同格式直通保持 4 band `cmyk`，显式换到 PNG/WebP 时由 libvips 朴素转 sRGB，并在 manifest 顶层记 `sourceInterpretation=cmyk` / `outputInterpretation=srgb` / `colorConversion=naive-cmyk-to-srgb`，summary 增加 `colorConversions` 计数、事件流写 `color-conversion-naive-cmyk`（V3.29.139）。**GainMap/UltraHDR JPEG 不重压**：V3.29.140 用两张真实 Adobe Camera Raw 增益图样片实测，libvips 8.18.8 即使 `keep=all` 也会丢掉追加的 MPF 增益图与 `hdrgm` 数值（只剩 `hdrgm:Version=1.0`）；现在探测到 `hdrgm` GainMap 标记即标 `SKIPPED_POLICY_PASSTHROUGH`、写 `file-skipped-gainmap` 事件并原样保留源文件，不产出普通 SDR 压缩件。
- **输出结构镜像输入**：`-Recursive` 时子目录原样重建；多根输入的叶子目录同名、或同一批里 `a.jpg` 与 `a.png` 都转 PNG 这类目标撞车，会在编码前整批拒绝（`-Overwrite` 也不放行）。
- **TIFF 只作为源支持**：`-TargetFormat Source` 时 TIFF 统一落 PNG（不做 `tiffsave`，无损且能保 alpha）；单页 8 位 RGB、灰度、带 alpha、CMYK 与 16 位都能读，alpha 保留（PNG 输出 4 band、报表 `HasAlpha=True`）、16 位仍写成 16 位 PNG；CMYK 会被 `pngsave` 自动转 sRGB（与 CMYK JPEG 保留 4 band 的行为不同，见已知限制）。多页 TIFF 按 `n-pages` 整份 `SKIPPED_ANIMATED_OR_MULTIPAGE`，绝不只取首页。要别的目标就显式给 `-TargetFormat JPEG|PNG|WebP`，带透明转 JPEG 仍必须 `-AlphaBackground`。
- **BMP 同样只作为源支持**：1 位调色板、8 位调色板、24 位真彩、32 位带 alpha 单页 BMP 默认全部落 PNG；输出统一 8 位 `srgb`（**BMP 没有 16 位路径**），32 位 BMP 的 alpha 会保留（PNG 4 band、报表 `HasAlpha=True`），正高度（bottom-up）与负高度（top-down）两种行序由加载器归一，产物逐字节相同。注意这个构建读 BMP 走的是 **`magickload`（ImageMagick 委托）而不是 `bmpload`**——换 libvips 时必须带 ImageMagick 支持，否则 BMP 会在探测阶段记 `FAILED`（原因含 `magickload`）。
- **AVIF 也作为源支持，但默认落 JPEG**：AVIF 是有损源且这条流水线没有无损写端（`heifsave` 默认的 HEVC 在本机构建直接 `Unsupported compression`），落 PNG 会把 95 KB 撑到 387 KB 却不增加信息，所以 `-TargetFormat Source` 对 AVIF 映射到 **JPEG**（报表照实记 `LargerThanSource`）。要保住解码后的像素就显式 `-TargetFormat PNG`，带 alpha 的 AVIF 这时保留 4 band。带 alpha 的 AVIF 走 JPEG 时必须给 `-AlphaBackground`——目标格式由源推导出来时启动期那条校验不会触发，改由**逐文件守卫**判 `FAILED`（原因写明缺底色），不会再让 `flatten` 悄悄退成黑底。
- **HEIC（HEVC 编码）在本机构建读不了**：`bin` 里只有 `libaom.dll`，没有 HEVC 解码插件 `libde265`——`vipsheader` 能读文件头（1280×854），但一旦解码像素就报 `Support for this compression format has not been built in: HEVC`，`magickload` 同样 `NoDecodeDelegateForThisImageFormat`。所以 HEIC 仍记 `SKIPPED_UNSUPPORTED_FORMAT`、不送进引擎；要处理 HEIC 得换带 `libde265` 的构建或先转码。实测证据在 `docs/IMAGE-FORMAT-POLICY.md` §3.1。
- **仍未支持 JXL / PDF / PSD / SVG / TGA / RAW 输入**（统一 `SKIPPED_UNSUPPORTED_FORMAT`，不送进 libvips）。要处理这些格式请先用别的工具转成 JPEG/PNG/WebP。
- **真机照片实测（16MP 手机 JPEG，2026-12-01）**：3 张 3456×4608 竖拍照片，`-Profile photo` 默认 Q85、串行 2.7 s，18.58 MB → 4.60 MB（−75.2%），PSNR 42.6–47.7 dB；收益按内容差异很大——人像 7.36 → 1.24 MB，而"告示牌 + 二维码"这类高频文字照片只到 4.78 → 2.26 MB。**Q75 已经肉眼无损地保住告示文字与二维码**，Q85 留了余量；`-TargetFormat PNG` 会把 16MP 照片撑到源的 3.3–5.6 倍（显式要求才会做，且逐文件写 `file-output-larger-than-source`）；WebP Q82 体积约为 JPEG Q85 的 40%、PSNR 甚至更高，但在文字/二维码上肉眼可见发糊，所以 `photo` profile 仍以 JPEG 为默认。EXIF 79 个字段重编码前后完全一致（Make/Model/DateTime/曝光参数都在），orientation 归一为 1。完整对照表见 `Performance-Estimates.md`。

日志与视频侧同构，每类文件名都插了 `image` 标记：

```text
%LOCALAPPDATA%\FFmpegBatchEncoder\logs\image\<runId>\batch-image-<runId>.log          文本日志
%LOCALAPPDATA%\FFmpegBatchEncoder\logs\image\<runId>\events-image-<runId>.jsonl       事件流
%LOCALAPPDATA%\FFmpegBatchEncoder\logs\image\<runId>\report-image-<runId>.csv         逐文件结果（23 列，UTF-8 BOM，边处理边写）
%LOCALAPPDATA%\FFmpegBatchEncoder\logs\image\<runId>\summary-image-<runId>.json       批次汇总（含 statusBreakdown / validationBreakdown）
%LOCALAPPDATA%\FFmpegBatchEncoder\logs\image\<runId>\vips-<runId>\<相对路径>.vips.log libvips 原生输出
```

**续跑**：每个产物旁边有一份 `<产物名>.image-batch.json`（例：`photo.jpg.image-batch.json`），记源文件大小/最后修改时间/SHA-256、策略签名、产物结构与宽高、验证等级、libvips 版本。重跑时按五态判定：

| 情况 | 状态 |
|---|---|
| 清单、源指纹、策略、产物全部对得上 | `SKIPPED_EXISTS`（复用，不重压） |
| 目标存在但没有清单 / 清单版本不认识 | `SKIPPED_UNTRACKED_EXISTING` |
| 源内容变了，或 profile/`-Quality`/`-TargetFormat`/libvips 版本变了 | `SKIPPED_STALE_EXISTING` |
| 既有产物结构校验不过（字节数、魔数、宽高不符） | `SKIPPED_INVALID_EXISTING` |
| 另一个实例正占着同一个输出根 | `SKIPPED_LOCKED`（整批不处理，退出码 0） |

源 mtime 变了但 SHA-256 没变（复制、touch、同步工具改时间戳）仍判 `SKIPPED_EXISTS`，不会白压一遍；`-ResumeFingerprint hash`（默认）下即使 mtime 没变也会重算 SHA-256，所以“字节数相同、mtime 被写回原值”的替换同样判 `SKIPPED_STALE_EXISTING`，理由会写明“大小与修改时间都没变，只有 SHA-256 不同”。`-ResumeFingerprint metadata` 退回弱口径（只信 size+mtime），CSV 的 `FingerprintMode` 列会写 `metadata`。V3.29.147 新增 `sample` 第三档：清单记 `source.sampleSha256` 与 `fingerprintMode=sample`、全量 `source.sha256` 留空，续跑只比头/中/尾各 1 MiB 的抽样指纹（篡改理由写明"只有抽样内容指纹不同"）；`sample` 产物切回 `hash` 判 stale，`hash` 清单在 `sample` 口径下退回全量哈希复核；图片自己的 `metadata` 清单仍记全量 `source.sha256`，`hash`/`sample` 口径下同样退回全量复核并复用。同时图片引擎在 `hash`/`sample` 口径下处理前就拿源文件 `FileShare.Read` 读锁并持到发布完成（`source-lock-acquired`），发布前因此跳过第二次整文件哈希（`publish-source-rehash-skipped`，事件在 worker 各自的 `events-image-*.jsonl` 里）；只读占用者（看图软件等）不挡这把锁，源被写占用时记 `source-lock-unavailable` 并按既有语义失败。三种 "EXISTING" 状态与 `FAILED` 一起算"需要处理"，退出码给 `1`；加 `-Overwrite` 才会无条件重压。

**完整解码验证**：产物先以 `.partial` 写着，结构回读 + 源指纹复核之后，再用 `vips --vips-fatal avg` 整幅解码一遍，通过才 rename 成正式文件——所以归档里不会出现"能读头、解不动"的图。`-NoDecodeVerify` 跳过这一步（清单记 `STRUCTURE_ONLY`，续跑不把它当已验证）；`-VerifyExistingDecode` 对**本次复用的每个产物**重做一次完整解码（即使清单里已记过 `FULL_DECODE`），解不动就判 `SKIPPED_INVALID_EXISTING`——用来给归档做定期体检，能发现"字节数没变但内容被就地改坏"的产物。

**源文件完整性**：默认不检查源文件是否被截断——libvips 会把截断的 JPEG 容错解码（缺的区域补灰），产物还能通过完整解码验证，于是归档里会出现"能读、但下半截是灰的"图。做归档时建议加 `-RequireCompleteFile`：编码前只看源文件尾部的结束标记（JPEG 的 `FF D9`、PNG 的 `IEND` 连同固定 CRC `AE 42 60 82` 共八字节、WebP 的 RIFF 声明长度），缺失就判 `FAILED` 且不产出；EOI 之后带厂商私有段或尾部垃圾的仍照常放行。**尾部读不动也判 `FAILED`**（权限、坏扇区、网络共享掉线），门禁打开时不产出不可信的源——以前这个分支会静默放行。GIF 的 `0x3B` 检查已删除：GIF 不在支持格式里，编码前就按 `SKIPPED_UNSUPPORTED_FORMAT` 拦下，那段代码从来执行不到。代价是每个候选多读一次文件尾部（最多 64 KB），大批量下可以忽略。

退出码：`0` 无失败/无"需处理"（各类明确跳过、`SKIPPED_LOCKED` 都算正常）、`1` 有 `FAILED` 或三种 "EXISTING" 状态、`2` 没有找到输入图片；默认写 `$global:ImageBatchExitCode`，加 `-ExitWithCode` 才真正 `exit`（便于在同一会话里串多个批次）。参数、依赖或路径错误属于启动期错误，表现为抛异常、退出码 `1`，不会走到 `2`。单文件超时由 `-FileTimeoutSeconds`（默认 600）控制，超时终止进程树、不发布半成品；失败时临时文件默认删除，加 `-KeepFailedTemp` 保留现场（日志会记 `failed-temp-kept`）。

同一输出根不允许两个实例同时写（命名互斥量 `Global\ffmpeg-batch-encoder-image-<路径哈希>`，权限不足时降级 `Local\`）：抢不到就把整批记 `SKIPPED_LOCKED`，不猜也不并发写；互斥量在脚本退出前必定释放（批次主体整体包在 `try/finally` 里），上一个实例被强杀留下 abandoned 状态时本次实例接管并记 `mutex-abandoned-adopted`。

**并发与限流**：默认严格串行（`-MaxWorkers 1`）。要提速时给 `-MaxWorkers N`，起的是**独立的 pwsh worker 子进程**，父进程只负责扫描、分片、合并与出报表——所以并发度是进程数，不是线程数。

```powershell
# 4 个 worker；实际生效数会被 CPU/内存/文件数三层上限削减，日志里会写明为什么被削
.\Compress-Image.ps1 -InputPath "D:\Photos\2026-11" -OutputPath "D:\Archive\2026-11" -Profile photo -MaxWorkers 4
```

- 子进程复用同一份脚本（内部参数 `-WorkerJobsFile`），不重扫目录、**不抢输出根互斥量**（抢了必然失败，会把整批误判成 `SKIPPED_LOCKED`）；V3.29.29 起 `vipsheader` 也归处理端做，作业文件里不再带像素信息，探测因此跟着编码一起并行；
- 每个 worker 只开 **1 个 libvips 线程**（Phase 0 实测单图多线程无收益，只会同时抬高内存峰值），进程优先级降到 **BelowNormal**，跑批时前台仍然可用；
- 三层限流，任何一层生效都记事件（`workers-cpu-capped` / `workers-memory-capped`）：CPU `min(8, 逻辑核 - 1)`；内存按"按源文件体积取前 8 个候选全部探测、取最大单 worker 峰值（宽×高×通道×样本字节×2 + 96 MB，V3.29.135 实测校准）"估单 worker 峰值，只允许吃掉空闲物理内存的 45%（V3.29.29 起父进程不再全批探测；V3.29.133 起改探体积前 8 候选取最大峰值当锚点，写 `workers-peak-anchored`）；并发数不超过真正要处理的张数；
- **所有进入 `policySignature` 的决策都随作业文件下发**（`profile` / `quality` / `maxLongEdge` / `alphaBackground`），worker 不重新取参数默认值。V3.15.2 之前 `quality` 漏传，`-MaxWorkers > 1` 时按 profile 默认 Q 产出、清单却记 `quality=0`，下一轮串行重跑会被判 `SKIPPED_STALE_EXISTING`；
- 8 张 24MP 图实测：串行 4.4 s，4 进程 3.3 s（含固定启动开销约 1.2 s），`-Quality 70` 下产物与串行**逐字节相同**、`policySignature` 与 `policy.quality` 也一致；
- 108MP JPEG 实测（V3.29.132）：8 张 12000×9000 3-band 图单 worker 整树峰值 306 MB，108MP 灰度 4/5 worker 峰值 741/967 MB；旧公式（2.51 GB/worker）曾把 `-MaxWorkers 4` 钳到 1。V3.29.135 补测 TIFF/PNG、EXIF 旋转、缩放、alpha flatten 与 24MP 16-bit 后校准为 `像素×通道×样本字节×2 + 96 MB`（实测最坏单 worker 约 1.1×原始栅格，留约 2 倍余量）：48MP RGB 估 370.7 MB、108MP RGB 估 714.0 MB，本机空闲约 10.4 GB 时 108MP RGB 请求 4 不再被内存钳制；完整表格见 `docs/ENV-VERIFICATION-MATRIX.md` §3.3。
- worker 崩溃或被杀时它那片文件不丢：缺失的行按 `FAILED` 记账、退出码 1，原因指向 `worker-image-<runId>-w<i>.console.log`；父进程被中断时子进程发现父 PID 消失会自行退出，不留孤儿进程。

并发时日志目录下会多出 `jobs-image-<runId>.json`（分片作业）、`worker-image-<runId>-w<i>.json`（分片结果）和 `...-w<i>.console.log`；worker 自己的日志/事件仍按 `-image-` 命名，`Search-Logs.ps1 -MediaType image` 照样搜得到。

**回归**：上面这些行为由九个脚本固化，样本全部现场合成，不需要 FFmpeg——`Test-Image-Regression.ps1`（主流程，15 组 / 49 项）、`Test-Image-Format-Safety.ps1`（动图、损坏、截断、伪装扩展名、APNG 无法确认、磁盘预检，25 项）、`Test-Image-Filename.ps1`（怪文件名与长路径，13 项）、`Test-Image-Metadata.ps1`（灰度/CMYK 直通与显式转换记账/alpha/方向/相机标签/XMP+IPTC/GainMap 跳过，25 项）、`Test-Image-Timeout.ps1`（悬挂 vips 桩，8 项）、`Test-Image-Tiff.ps1`（TIFF 输入，21 项）、`Test-Image-Bmp.ps1`（BMP 输入，17 项）、`Test-Image-Heif-Avif.ps1`（AVIF 输入 / HEIC 拒绝 / 变大事件，16 项）、`Test-Image-Benchmark.ps1`（基准报告，14 项）：

```powershell
.\Test-Image-Regression.ps1 -VipsPath "C:\vips\bin"
.\Test-Image-Format-Safety.ps1 -VipsPath "C:\vips\bin"
.\Test-Image-Filename.ps1 -VipsPath "C:\vips\bin"
.\Test-Image-Metadata.ps1 -VipsPath "C:\vips\bin"
.\Test-Image-Timeout.ps1
.\Test-Image-Tiff.ps1 -VipsPath "C:\vips\bin"
.\Test-Image-Bmp.ps1 -VipsPath "C:\vips\bin"
.\Test-Image-Heif-Avif.ps1 -VipsPath "C:\vips\bin"
.\Test-Image-Benchmark.ps1 -VipsPath "C:\vips\bin"
```

退出码 0 表示全 PASS（九个脚本合计 187 项，逐条打印期望值/实际值，两分钟内跑完），1 表示有 FAIL 或环境不可用。`-KeepArtifacts` 保留工作目录（默认成功后清理）；`Test-Image-Regression.ps1` 另有 `-SkipConcurrency` 跳过并发那一组。

**调参用基准，不要凭手感改默认值**：换 `image-profiles.json` 的 Q、或者想验证某个缩放档，先跑

```powershell
.\Benchmark-Image-Profile.ps1 -InputPath "D:\Photos\人物" -Quality 75,80,85,88,92 -MaxLongEdge 0,2560
.\Benchmark-Image-Profile.ps1 -InputPath "D:\Photos\人物" -TargetFormat Source,WebP -Quality 82
```

它按矩阵逐格跑真实流水线（格式推导、alpha 守卫、不变大不发布、完整解码验证全都生效），量压缩率、耗时、vips 峰值内存，有 FFmpeg 时再算 PSNR/SSIM，输出 CSV + JSON + Markdown 三份报告；`-SampleLimit` 控制样本数，`-NoQualityMetric` 只量体积与耗时，默认跑完清掉产物只留报告。2026-12-01 的实测结果与结论见 `docs/IMAGE-QUALITY-BENCHMARK.md`（首轮 3 张 16MP 手机照片 + 补跑的内容分类矩阵）。

两个使用限制：**一次只测一个输入根**（子进程用 `pwsh -File` 启动，多值数组参数传不进去，传多个时只测第一个并给 WARN，其余请分开调用，或把根目录合并到同一父目录配 `-Recursive`）；**目标格是 JPEG 时必须给 `-AlphaBackground`**（流水线在 `-TargetFormat JPEG` 下强制要求显式底色，不给的话该格 0 张、exit 1，报告里会如实标出）。

```powershell
.\Benchmark-Image-Profile.ps1 -InputPath "D:\Shots" -TargetFormat JPEG -AlphaBackground "255 255 255"
```

**还没做**：`Run-ImageBatch.ps1`（`-InputPath` 已支持多根，暂不做独立编排脚本）；显式 ICC 色彩管理转换（目前只保留 profile，不做像素转换）；GainMap 重压保留（真实 Adobe Camera Raw 增益图 JPEG 实测 libvips 8.18.8 重编码会丢掉 MPF 增益图与 hdrgm 数值，当前改为检测到即保护性跳过、不改源，不重写成普通 SDR）；1-bit PNG 已实测：libvips 读为 8-bit `b-w`、重压 PNG 变大按 `SKIPPED_NOT_SMALLER` 跳过，不承诺保留 1-bit 位深（XMP/IPTC、GainMap 跳过与 CMYK 转换记账已覆盖；16 位位深已由 `Test-Image-Tiff.ps1` 覆盖：16 位 TIFF → 16 位 PNG）。静态契约由 `Test-Media-Contract.ps1` 把关。

## 10. 音频批量压缩（V3.23.0）

`Compress-Audio.ps1` 是独立音频引擎，不依赖视频/图片脚本。它用 `ffprobe` 先探测再决定路由：**绝不做有损→有损**（MP3 不重压成 MP3），无损源默认转 FLAC 归档，已是裸 FLAC 的直接跳过。

```powershell
# 归档（默认）：无损源 → <base>.archive.flac，落在指定输出目录，保留相对结构
.\Compress-Audio.ps1 -InputPath "D:\Music" -OutputPath "D:\Archive" -Recursive

# 源目录模式：产物写到源文件旁边
.\Compress-Audio.ps1 -InputPath "D:\Music" -OutputMode source -Recursive

# 便携 AAC / 紧凑 Opus：必须显式选预设
.\Compress-Audio.ps1 -InputPath "D:\Music" -OutputMode source -Preset portable-aac -Recursive
.\Compress-Audio.ps1 -InputPath "D:\Music" -OutputPath "D:\Portable" -Preset compact-opus -Recursive

# 只看路由结果，不编码
.\Compress-Audio.ps1 -InputPath "D:\Music" -OutputMode source -WhatIf
```

| 参数 | 说明 |
| --- | --- |
| `-InputPath` | 必填。文件或目录（`-Recursive` 时递归）。候选扩展名 20 个（mp3/m4a/aac/flac/wav/wave/aiff/aif/ogg/oga/opus/wma/mka/ape/wv/caf/ac3/eac3/dts/amr）。 |
| `-OutputPath` | external 模式的输出根（缺省时 throw）；与 `-OutputMode source` 互斥。 |
| `-OutputMode` | `external`（默认，镜像结构）或 `source`（源文件旁，`<base>.archive.flac` / `.portable.m4a` / `.compact.opus`）。 |
| `-Preset` | `archive`（默认，无损→FLAC）、`preserve`（只探测不产出）、`portable-aac`、`compact-opus`。 |
| `-AudioMinGainPercent` | 默认 `2`。FLAC 产物比源小于此比例时判 `SKIPPED_LOW_GAIN` 不发布。 |
| `-Overwrite` | 允许无条件重压既有产物（含没有 sidecar 的裸产物）；不加时走三态保护。 |
| `-ResumeFingerprint` | `hash`（默认）、`sample`（V3.29.147）或 `metadata`（V3.29.34）。`hash` 续跑时把源整文件读一遍算 SHA-256，能识破“同长度同 mtime 的内容改写”；`sample` 只比头/中/尾各 1 MiB 抽样内容指纹（固定最多读 3 MiB，窗口外改写抓不到）；`metadata` 只比长度 + mtime，几十 GB 归档库续跑不再全盘读，代价是抓不到这类改写。sidecar 记 `fingerprintMode`，`metadata` 产物不写哈希、`sample` 产物只写 `source.sampleSha256`——切回 `hash` 会把它们判 `SKIPPED_STALE_EXISTING` 重编码，而不是拿错口径复用；`hash` 产物在 `sample` 口径下退回全量哈希复核。`hash`/`sample` 下编码前先取源文件 `FileShare.Read` 读锁并持到发布完成（V3.29.147），发布前不再把源整读一遍（`publish-source-rehash-skipped`），外部写入在处理期间会收到共享冲突。 |
| `-WhatIf` | 只探测与路由，不编码不发布。 |
| `-ExitWithCode` | 向调用进程返回真实退出码（0/1/2）。默认把退出码存入 `$global:AudioBatchExitCode` 并返回批次汇总对象。 |
| `-LogDir`（别名 `-LogDirectory`） | 日志目录本身。缺省 = `%LOCALAPPDATA%\FFmpegBatchEncoder\logs\audio\<runId>`（V3.25.15 起；`-WhatIf` 走临时目录，建不出来降级 `%TEMP%`）。 |

**三态判定**：每个候选先查既有产物 + sidecar（`*.audio-batch.json`），配对完整且源指纹一致 → `SKIPPED_EXISTS`；参数变化 → `SKIPPED_STALE_EXISTING`；没有 sidecar 的裸产物 → `SKIPPED_UNTRACKED_EXISTING`（不区分 `-Overwrite`，和视频 `source` 模式同款保护）。

**状态枚举**：`COMPLETED` / `SKIPPED_EXISTS` / `SKIPPED_STALE_EXISTING` / `SKIPPED_UNTRACKED_EXISTING` / `SKIPPED_ALREADY_OPTIMAL` / `SKIPPED_ALREADY_LOSSY` / `SKIPPED_UNSUPPORTED` / `SKIPPED_LOW_GAIN` / `FAILED`。报表 `report-audio-<UTC>.csv` 与事件 `events-audio-<UTC>.jsonl` 落在日志目录。

**退出码**：`0` 全部成功或跳过；`1` 有失败；`2` 没有候选音频。

## 11. 队列机器接口（V3.23.0）

三个引擎（`Compress-Video.ps1` / `Compress-Image.ps1` / `Compress-Audio.ps1`）都接受同一组四参数，供桌面队列按作业启动引擎；**不传 `-QueueJobId` 时行为与 V3.22.1 完全一致**，CLI 用户可以忽略。

| 参数 | 说明 |
| --- | --- |
| `-QueueJobId` | 作业标识；为空 = 普通批次。非空时才激活下面三个路径参数。 |
| `-QueueProgressPath` | 追加写 JSONL，每行 `stage` / `percent` / `fps` / `speed` / `etaSeconds` / `encoder` / `sourceBytes` / `outputBytes` / `timestampUtc` / `jobId`。 |
| `-QueueResultPath` | 批次结束时原子写 JSON：`exitCode` / `status` / `output` / `skipReason` / `manifestPath` / `validationLevel` / `jobId` / `runId`。 |
| `-CancelFilePath` | 该文件出现即取消：删 `.partial`、不发布、`exit 90`（即使没传 `-ExitWithCode`）。V3.29.131 起编码中（含 `-Quiet` 调用）、完整解码校验/既有产物验证、预估采样阶段也会在 250 ms 级时间片内响应取消并按取消收口（`decode-verify-cancelled` / `existing-decode-verify-cancelled`），不再等宽限期强杀或误记为校验失败。 |

**阶段**：`probe` → `encode` → `verify` → `publish`（每个文件一轮），收尾 `completed` / `cancelled`。`percent` 单调不减，跨文件累计（`(index-1 + fileFraction)/total × 100`）。写进度或写结果失败只记一条 WARN 事件（`queue-progress-write-failed` / `queue-result-write-failed`），**绝不中断编码**。图片引擎只在串行路径（`-MaxWorkers 1`，或请求的 worker 数被 CPU/内存/文件数削减到 1）上报进度，并行受限并发下只写 result。视频引擎的 `encode` 进度行与 `-NoProgress` 无关——`-NoProgress` 只关控制台进度条——只要给了 `-QueueProgressPath` 就照写。

## 退出码与计划任务

单独运行 `Compress-Video.ps1` 时，默认把批次退出状态保存在 `$global:FFmpegBatchExitCode`，同时在返回值里给出一个 `kind = "batch-summary"` 的结果对象（`runId`/`filesFound`/`success`/`failed`/`skipped`/`aborted`/`exitCode`/日志路径），调用方不必再读全局变量。若要让单文件批处理直接向调用进程返回真实退出码（0 成功、1 有失败/需处理输出、2 没有找到输入视频），增加 `-ExitWithCode`：

```powershell
.\Compress-Video.ps1 -InputPath "D:\Videos\Movies" -OutputPath "D:\Encoded\Movies" -Profile movie -Recursive -ExitWithCode
```

`Run-NightBatch.ps1` 已经负责聚合三个批次的退出状态，不要给它内部调用的主脚本传入 `-ExitWithCode`。
## 已知限制（V3.22.1）

- **GPU 采样看到的是驱动愿意报的东西**：AMD RX 6650 XT 只有一个 `engtype_video`（编解码合并）和一个 `engtype_3d`，没有独立的 VideoDecode/VideoEncode 计数器，所以这台机器上分不清"在解码"还是"在编码"，只能看视频引擎是否打满；换 NVIDIA 才会出现分开的四类。`Get-Counter` 全通配一次约 2 秒，采样间隔低于 3 秒意义不大；`typeperf` 虽快但实例集合在启动时固定，抓不到采样开始后才启动的 ffmpeg，因此没采用。
- **HWiNFO 温度有三个前提**：HWiNFO 必须在跑、设置里开了共享内存支持、且距离它启动不满 12 小时（免费版限制；Pro 版不受限）。三者缺一，`ThermalHotspotC`/`CpuPowerW` 等列就是空的，原因写在汇总的 `thermalNote` 与 `hwInfo.error` 里；这时可以退回 `-ThermalProbeCommand` 或 LHM。这块内存只授读权限，脚本用 `MemoryMappedFileRights.Read` 打开。**元素长度不写死**：本机 HWiNFO 8 给的是 392 字节传感器（8 + 3×128 名称）与 460 字节读数（12 + 3×128 + 16 单位 + 32 数值），教材式的 264/316/320 只是旧版变体，脚本直接取头部给出的长度与条数；值区起点在 284 与 288 之间用"Min ≤ Value ≤ Max 自洽"打分选，选错就是整片"像温度但不是温度"的数。温度单位在中文系统上写作 `℃`（U+2103），不是 `°C`，三种都要认。
- **温控默认只在文件之间生效**：不加 `-ThermalWatchdog` 时，批次只会停在文件边界，不会因为温度升高中断正在进行的编码——中断一个 40 分钟的 4K 文件是纯损失。加了 `-ThermalWatchdog`（V3.29.96）后编码中也会介入，但手段是**挂起**而不是杀进程，挂起超上限才终止本文件留给续跑。想从源头少发热仍要靠 `-DecoderThreads`/`-FilterThreads`/`-X265Pools` 降档。
- **温控没有内置传感器**：Linux 上没有 LHM、Windows 上没装 HWiNFO/LHM 时读不到温度。默认只告警一次并继续跑，夜批要硬保护必须显式 `-ThermalRequireSensor`，同时确保探针命令真的能输出 JSON。
- **`-vbaq` / `-preanalysis` 在本机是空操作**：两种 `-rc` 模式下输出逐字节相同（见 Performance-Estimates.md 第 8 节）。这不是本工程的 bug，是这套 FFmpeg + 6650 XT 的行为；换驱动或换 FFmpeg 版本后需要重测再用。
- **AMF 的 qvbr 与 cqp 不能互比**：`-qvbr_quality_level` 与 `qp_i` 不是同一刻度，22 对 22 不代表同一质量；换档会让 `encoderParamHash` 变化，存量产物判 `SKIPPED_STALE_EXISTING` 属预期。
- **AMF 编码不等于全程 GPU**：自动路由把 SDR 8-bit 4:2:0 交给 `hevc_amf`，但解码、`scale` 与 `bwdif` 默认仍走 CPU——V3.19.0 起可以显式开 `-HardwareDecode d3d11va`（AMF 零拷贝）并加 `-HardwareScale` 用 `vpp_amf` 缩放，但**本机实测更慢**（1080p 9.6x vs 软解 13.3x），所以默认关闭。需要 `bwdif` 的文件和 h264/hevc/av1/vp9 之外的编码会逐文件退回软解。
- **体积预估仍是外推**：三点中位数（10%/50%/90%）把长片误差压到 ±11%（V3.29.132 起 10 分钟以下短片固定单点，误差带 0.5–1.5 倍），但短片的 6 秒窗口彼此能差 5 倍（同一段番剧最静 0.23 MB、最动 1.16 MB），5 分钟以内仍可能偏 20% 以上。`-SkipIfEstimatedGainBelowThreshold` 因此保持默认关闭，最终以实测收益门槛为准。
- **耗时预估已扣启动开销，但 x265 slow 仍偏乐观**：每个采样窗口先量出并扣除固定开销（AMF 端口径实测偏差已收敛到 +11%～+12%），x265 slow 由于短窗口线程池表现好于整片，仍会低估约 35%，按 ±40% 看待。正式编码进度会持续修正。
- **`-Encoder auto` 不会重压已有的 x265 归档**：`auto` 是路由策略而不是强制重压策略，已按 x265 校验过的产物在 auto 下仍判 `SKIPPED_EXISTS`（否则 10-bit AMF 库会被反向重压）。要让整库改走 GPU，需要对该目录使用 `-Overwrite`；首次跨编码器复用时日志会写一条 `encoder-policy-reuse` 警告。
- **`-OutputMode source` 的"无清单产物"是逐文件跳过的（V3.29.16/17）**：源目录里若已有同名 `*.hevc.mp4` 且找不到本工具清单，就跳过这一个文件（`SKIPPED_UNTRACKED_EXISTING`，整批其它文件照常编），因为无法判断那是真源文件还是别处来的产物——`-Overwrite` 也不覆盖它。确认那不是源时，用 `-ReplaceUntracked` 显式放行（替换走临时文件 + 原子替换，失败回滚，源文件不动）。
- **基准与正式批次仍是两套代码路径**：`Invoke-Benchmark-Sweep.ps1` 调的是 `Benchmark-Profile.ps1`，音频/字幕/容器映射不参与，所以它给出的 FPS 与码率可以用于选档，但不能当作正式批次的吞吐保证。
- **收益门槛是事后判定，不能省钱只省文件**：`-MinGainPercent` 要在成品编完并解码校验之后才知道赚不赚，所以被跳过的文件已经花掉了整段编码时间；它拦住的是"白压 + 源被替换成更大的有损产物"，不是拦编码。要避免白跑，先用 `-CRF 30` 之类试一小批（见 Performance-Estimates.md 第 9 节的 CRF 阶梯）。
- **速度表是 2026-12-04 单机实测**：`Performance-Estimates.md` 第 3/4 节已用 V3.19.0 的 AMF 默认路径重测（番剧 16.2x / 网课 13.5x / 1080p50 实拍 8.1x），换散热、换驱动或换 FFmpeg 后需按第 10 节命令重测；同机温度与后台负载仍会带来 ±20% 波动。

## 已知限制（V3.15.1）

- **续跑默认读全量内容**：`-ResumeFingerprint hash`（默认）下每次续跑都会完整读一遍候选源算 SHA-256，本地盘是秒级（4 GB ≈ 3 秒，编码本身是分钟到小时级），但慢速网络盘上这一读会成为主要开销。V3.29.147 新增第三档 `-ResumeFingerprint sample`：大小 + mtime + 头/中/尾各 1 MiB 抽样内容指纹（固定最多 3 MiB 读量，与文件大小无关），慢盘归档库续跑可换它；代价是只看得到三个窗口——窗口以外的"同大小同 mtime 不同内容"改写抓不到，切回 `hash` 时 sample 产物会判 `SKIPPED_STALE_EXISTING`（清单没有全量 `sourceSha256`）。确实不会变的源仍可用 `metadata`（只信大小+mtime）。
- **旧视频清单要一次性补指纹（V3.15.1 给了工具）**：V3.14.0 的视频清单从来不记内容哈希，`hash` 口径下判 `SKIPPED_STALE_EXISTING` / `MANIFEST_HAS_NO_SOURCE_SHA256`。三条路：直接 `-Overwrite` 重压；跑一轮 `-ResumeFingerprint metadata`（新产出的清单才带哈希）；或用 `Repair-ResumeManifest.ps1` 把旧清单一次性补成 `hash` 口径而**不重压**。补写只认"源大小 + 修改时间 + 产物大小三项都与清单一致"的条目，其余跳过且不改清单；它分辨不出"同大小同 mtime 但内容被换过"的源，等同 metadata 信任级别，所以先 `-WhatIf` 看清单再实跑。**图片侧不需要补写**：V3.14 的图片清单本来就无条件写 `source.sha256`、也留着 `lastWriteTimeUtc` 的 ISO 串，升级后直接复用（实测 0 字节重压）；工具对图片只是补 `source.lastWriteUtcTicks` 和 `fingerprintMode` 口径标记。图片清单仍是 `schemaVersion=1`，缺 ticks 的旧清单回退解析 ISO 串。
- **完整性门禁仍有覆盖盲区**：`-RequireCompleteFile` 只认 JPEG/PNG/WebP 的尾部结束标记，TIFF/BMP/AVIF 没有统一样式的结束标记，截断与否仍只能靠解码验证兜底；而且该开关默认关闭。
- **进程"收不回来"按失败处理而不是重试**：所有进程等待都有上限（超时强杀、10 秒收敛），但若操作系统拒绝回收（不可中断状态），该文件按 `FAILED` 记账（事件 `process-kill-unreaped`），不会自动重试。
- **Windows PowerShell 5.1 不支持**：已实测 `2>`/`2>>` 在 `Stop` 下会把 FFmpeg/FFprobe 的 stderr 变成终止性异常并留下空日志，因此所有核心脚本加 `#Requires -Version 7.0`。如确实需要 5.1，必须先把所有原生命令改成 `ProcessStartInfo` 捕获（见 `docs/REVIEW-HISTORY.md` 的 V3.8.3 一节）。
- **三段超时各管一段，互不替代**：`-StallTimeoutSeconds`（默认 600）只覆盖编码阶段的 stdout 静默；`-VerifyTimeoutSeconds`（V3.9，默认 0=关闭）覆盖新输出发布前的完整解码，超时按 `FAILED` 记事件 `decode-verify-timeout` 且不提交输出；`-ProbeTimeoutSeconds`（V3.10，默认 120）覆盖 ffprobe 探测，超时记 `probe-timeout` 并继续后续文件。`+faststart` 重写大文件期间的静默仍需靠 `-StallTimeoutSeconds` 覆盖。
- **验证等级不等于“所有输出都完整解码过”**：`-NoDecodeVerify` 产生的输出、以及 V3.9 及更旧清单没有验证字段的输出，只有结构验证。报表用 CSV 的 `ValidationLevel` 与 summary 的 `unverifiedFileCount` 明确标出，需要补齐时加 `-VerifyExistingDecode` 复核。
- **硬件解码/GPU 缩放默认关闭**（`-HardwareDecode d3d11va` 才会开）：本机实测 D3D11VA 比软解慢 26–28%，`vpp_amf` 缩放比 CPU Lanczos 慢 30%（见 `Performance-Estimates.md` §13）。`-HardwareScale` 只对 AMF 生效，`scale_d3d11` 的输出无法被 x265/AMF 消费，其 10-bit 模式在本机驱动上直接失败。
- **隔行检测分两级**：`field_order` 明确为 tt/bb/tb/bt 时直接加入 bwdif（`send_frame`），显式 `-InterlacePolicy skip` 才跳过；`unknown` 时默认用 `idet` 在 10%/50%/90% 三处各取 `-InterlaceProbeSeconds`（默认 2 秒）窗口实测，隔行帧占比 ≥0.2 就按判定场序去隔行。判据靠重复场统计，不是逐帧梳状分析，因此低于 20 帧的窗口、极端低码率或全程静态画面可能判不准；`-InterlaceProbeSeconds 0` 可关掉探测退回"按逐行 + 告警"。
- **gamma22/gamma28 的 transfer 会丢失**：libx265 不接受这两个名称，V3.10 起脚本连 `-color_trc` 一起不传（此前只从 `-x265-params` 去掉，标签仍会经 `-color_trc` 传回），输出 VUI 标为 unknown 并告警。注意 ffprobe 通常把这两个值报告成等价名 `bt470m`/`bt470bg`，而这两个名称可以正常写入 VUI——真正会丢标签的只有少数仍按旧名报告的容器。
- **续跑 ETA 启动阶段偏保守**：批次开始时所有未访问文件都计入待处理字节，其中包含马上会被跳过的已验证输出；随着文件被访问会快速扣除，因此第一个文件阶段的 ETA 偏高，随后收敛。首个成功编码完成前仍显示未知。
- **AMF 已实机验证，但质量口径未对齐**：RX 6650 XT + FFmpeg `2026-11-11` 上 `-qp_i`/`-qp_p` 组合实跑通过（主脚本与基准脚本），6 秒 640×360 SDR 样片约 441–455 FPS。AMF 的 CQP 数值与 x265 CRF 不等价，同数字不代表同质量/同体积，按内容 A/B 才能定 QP。报表已把码控模式与质量目标分列（`RateControl`/`QualityTarget`/`QpI`/`QpP`），所以 CSV 里 AMF 行不会再被读成 x265 的 CRF。
- 真实 HDR 素材仍缺少实机验证；VFR 素材已在 V3.8.8 端到端验证（111 分钟 VFR 录屏，时间戳 passthrough、时长校验、完整解码与续跑均通过）。`profiles.json` 只是文档化参数清单，不是运行时配置；它与两处脚本定义的一致性由 `Test-Profile-Consistency.ps1` 保证（`Test-Regression.ps1` 第 14 步也会跑）。
- **截断/损坏源文件会被时长校验拒绝**：容器声明时长与实际可解码内容不符时（如下载不完整的 MP4），编码能完成但输出时长校验会判 FAILED，不发布截断输出；这是设计行为，请修复或重新获取源文件。
- **CMYK JPEG 不会被自动转成 sRGB**：4 band `cmyk` 的 JPEG 按原色彩空间输出（实测 `bands=4 / interpretation=cmyk`）。这样做不引入二次色彩转换损失，但很多手机看图软件对 CMYK JPEG 支持一般；需要 sRGB 的话显式加 `-TargetFormat PNG|WebP`，libvips 会做一次**朴素 CMYK→sRGB**（不经 ICC），V3.29.139 起 manifest 记 `sourceInterpretation` / `outputInterpretation` / `colorConversion=naive-cmyk-to-srgb`、summary 计 `colorConversions`、事件流写 `color-conversion-naive-cmyk`。**CMYK TIFF 是例外**：TIFF 默认落 PNG，而 `pngsave` 不接受 CMYK，libvips 会自动转 sRGB（实测 3 band `srgb`），同样按上面的字段记账，这意味着走 TIFF 路径时会做一次朴素色彩转换。
- **AVIF 转 JPEG 有代际损失**：AVIF 源是有损的，默认落 JPEG 会再编码一次（photo Q85），像素不是原样保留；要无损请显式 `-TargetFormat PNG`，代价是体积成倍上涨（实测 95 KB → 387 KB）。
- **HEIC 在本构建完全不可读**：头能读、像素读不出（缺 `libde265` HEVC 解码插件），HEIC 仍按 `SKIPPED_UNSUPPORTED_FORMAT` 拒绝而不是尝试后失败；换构建或先转码才能处理。
- **图片侧截断源默认被容错解码**：截断的 JPEG/PNG 在 libvips 里可能"能解"，产物会通过完整解码验证并正常发布；要拦这类源请加 `-RequireCompleteFile`（见 §9）。这不是解码器的缺陷，而是容错策略，默认关掉是为了不改变既有归档行为。
- **图片子系统已到 Phase 5（TIFF/BMP/AVIF 输入，并发可选、默认串行）**：`Compress-Image.ps1` 有清单与五态续跑、完整解码验证、CSV/summary 报表，`-MaxWorkers N` 可起 worker 子进程并发，默认 1 仍严格串行，有效并发被 CPU/内存/文件数三层上限约束（见 §9）。`Benchmark-Image-Profile.ps1` 把"换参数值不值"固化成一条命令，但结论只对测过的素材成立（见下一条）。图片侧 TIFF/BMP/AVIF 只作为源支持（TIFF、BMP 默认落 PNG，TIFF 多页整份跳过；AVIF 默认落 JPEG），HEIC 因构建缺 `libde265` 读不出像素、JXL/PDF/PSD/SVG/TGA/RAW 输入仍不支持。BMP 读入依赖构建里的 ImageMagick 委托（`magickload`）。清单里记了源与 libvips 的绝对路径（运行期需要），跨机器拷归档目录时这些字段只记录、不参与续跑判定。并发状态下 worker 被强杀会留下该片的 `.partial`/`.tmp` 临时文件（不会发布、也不会写清单），下次续跑按 `SKIPPED_UNTRACKED_EXISTING` 或重压处理。
- **按内容选档，不要一套参数吃所有素材**：`docs/IMAGE-QUALITY-BENCHMARK.md` 里有首轮 3 张 16MP 照片的曲线，也有 2026-12-01 补跑的"实拍 / 截图 / 噪点 / 半透明"四类矩阵。实测最直接的结论是格式比质量更关键：

  | 内容 | 建议 | 实测依据 |
  | --- | --- | --- |
  | 实拍照片（人像、风景、生活照） | `-Profile photo`（JPEG Q85）；想更小用 `-TargetFormat WebP -Quality 82` | Q80/Q85/Q92 = −64%/−57%/−16%，PSNR 43.9/44.6/49.3 dB；WebP Q82 只有 JPEG Q85 的 36% 体积，PSNR 差 0.75 dB，耗时 1.4 倍 |
  | 截图、UI、线稿、带文字海报 | `-Profile graphics`（PNG compression 9） | 合成 UI 截图：JPEG 反而**变大 51–118%**；PNG 无损且 −66%，WebP Q82 只剩 5.7 KB |
  | 需要透明 | `-Profile graphics` 保 PNG，或 `photo + WebP` | WebP 保 alpha、−58%、PSNR 53 dB；JPEG 必须先给 `-AlphaBackground`，画质指标失效 |
  | 高噪点夜景 | 提高质量档（Q90 以上）或干脆不压 | JPEG Q85 只省 68% 但 PSNR 掉到 29 dB，PNG 只省 15% |

  工具**不自动判断内容**：截图和照片的边界靠文件名猜不准，判错就是静默用错档，所以保持 photo/graphics 两档由你选。默认值仍是 Q85 不动；换自己的素材重跑 `Benchmark-Image-Profile.ps1` 得到的数字才是可用的。
- **WebP 的并发内存系数不需要单独提（原"低估"结论已实测推翻）**：早先只看"WebP 单进程 145 MB vs JPEG 46 MB"，据此推断并发估算会低估占用。2026-12-01 用同一张 15.9 MP 手机照片直接采样 `vips.exe` 工作集复核，结论相反——现行 `Get-EffectiveWorkerCount` 公式（V3.29.135 起 `像素×通道×样本字节×2 + 96 MB`）对两种格式都偏保守；下文测量与表格按当时旧 8× 口径记录：

  | 场景 | 实测单进程峰值 | 当时旧 8× 估算 |
  | --- | --- | --- |
  | 1 MP（948×996）JPEG | 15 MB | 118 MB |
  | 1 MP WebP | 52 MB | 118 MB |
  | 15.9 MP JPEG | 43–51 MB（Phase 4 实测） | 460 MB |
  | 15.9 MP WebP | 136 MB | 460 MB |
  | 15.9 MP WebP × 4 并发（合计） | 414 MB | 1842 MB |

  唯一可能偏紧的是"96 MB 固定开销"这一项对 WebP：1 MP 时实测 52 MB，仍在 96 MB 之内，像素项也无人超越。所以不需要按格式加系数，`-MaxWorkers` 跑 WebP 的安全边界不变（本机 32 GB、空闲 4.3 GB 时请求 4 直接放行，请求 8 会被内存上限削到 4 并写 `workers-memory-capped`）。真正的成本差异在**耗时**（约 2.6 倍），不在内存。
- **JXL 写端不支持透明**：`jxlsave` 对 1/3 band 正常（`--lossless` 回读与源逐像素一致），但 4 band 一律报 `JxlEncoderSetBasicInfo error`，所以将来即使放开 JXL 输出也不能承诺保 alpha；当前 JXL 既不作为输入也不作为输出。RAW 同理不在范围内——`dcrawload` 虽注册，但真机文件未验证，且去马赛克/白平衡/色彩矩阵由谁决定没有共识，建议外部转 16-bit TIFF（本工具已支持）再压。













