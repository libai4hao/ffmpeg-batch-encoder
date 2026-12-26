# 真实环境与长期验证矩阵

适用基线：V3.29.128（2026-12-23）；证据更新至 V3.29.145（2026-12-26）。

2026-12-20 的项目评估与优化重构方案（V3.29.122 快照静态审查）指出：项目的自动化测试数量不少，但"真实环境验证"长期混在普通 TODO 里，容易被误读成已经覆盖。本表把这些事项独立出来，作为长期跟踪的单一清单；每次真机验证后只改状态与证据，不改口径。

状态口径：

- **已验**：在真实设备/真实文件系统上跑过，有可复现的脚本与结果记录。
- **部分**：代码路径有测试缝覆盖，但真实环境只验了其中一部分。
- **待验**：没有真实环境证据；对应测试缝（如 `-ForceFallback`）**不等于**已验证。

## 1. 文件发布与存储

| 验证项 | 状态 | 证据 / 备注 |
|---|---|---|
| 真实跨卷 NTFS 发布（新文件 / 覆盖自动回退 / 清单事务） | 已验（V3.29.123） | `Test-Publish-RealVolume.ps1`：系统盘临时目录 → 另一块 NTFS 卷（本机 E:），3/3 PASS；覆盖发布真实触发 `publish-replace-fallback` 后落盘，无 `.fbe-stage-*` / `.fbe-bak-*` / `.fbe-mbak-*` 残留 |
| 真实 FAT32 同卷发布与回退（同卷新文件 / 同卷覆盖 / 强制回退 / 跨卷 → FAT / 清单事务） | 已验（V3.29.123） | `Test-Publish-RealVolume.ps1`：FAT32 可移动卷（本机 F:），5/5 PASS。实测修正：Windows 11 上 FAT32 的 `[IO.File]::Replace` 实际成功，同卷覆盖不走回退；真实回退由"同卷 + ForceFallback"与"跨卷 → FAT"两条用例覆盖 |
| 真实 exFAT 卷 | 待验（环境受限） | 需要 exFAT 移动盘或已格式化的 exFAT 卷；`Test-Publish-RealVolume.ps1` 已认 exFAT（`-FatRoot` 可指定）。V3.29.140 尝试用临时 exFAT VHDX 验证，但当前会话无管理员权限，无法创建/挂载虚拟盘；本机 F: 是存有用户数据的 FAT32 U 盘，未格式化。待接入空的 exFAT U 盘或由管理员预先挂载一个可写 exFAT 卷后复跑 |
| SMB / 网络共享（含断链与失败恢复） | 已验（V3.29.139，Windows → WSL2 Samba 4.23 真实远端共享；不同厂商 NAS 仍可复跑） | 见 §3.5：`Verify-RemoteSmb.ps1` 7/7 PASS（跨卷新建/覆盖、同卷 Replace、断链遗留 stage 清理、孤儿备份回收、清单事务）；512 MB 跨卷发布中途杀死 Samba（0.73 s 时命中 stage）→ 旧目标 18 B 完整、source 保留、无半截目标，失败耗时 33.8 s；重连后重跑触发 `publish-stale-stage-removed` 清掉 512 MB 残留并成功发布，无 stage/bak 残留；图片引擎端到端写 SMB 输出与 `-Overwrite` 2/2 SUCCESS。Samba 同卷 `File.Replace` 原生成功；跨卷（本地→SMB）真实走 `publish-replace-fallback` 并成功。不同 SMB 服务端不支持 Replace 时由自适应用例覆盖同卷回退 |
| 便携包异地另一台 Windows 实机 | 已验（V3.29.137，P0-08） | 2026-12-25 在笔记本 DESKTOP-B6LNKIE（i5-8300H / Windows 11 26300 / pwsh 7.6.4 / ffmpeg N-128790）解压 `Publish-Queue.ps1 -Destination <tmp> -SelfContained -Bundle -Zip` 产出的 37.6 MB 便携包，执行 `Verify-Bundle-OnNewMachine.ps1`：**21 PASS / 1 SKIP / 0 FAIL**；SKIP 为笔记本未装 libvips（视频/音频/队列路径全过，随包 `selftest --engines`、4 秒合成样片端到端编码、产物/CSV/JSONL 全部通过）；ffmpeg 通过进程 PATH 提供 |

## 2. 图片子系统

| 验证项 | 状态 | 证据 / 备注 |
|---|---|---|
| XMP / IPTC / GainMap 等元数据保留情况 | 部分（XMP/IPTC/ICC 已验；GainMap 已用真实素材验证并改为保护性跳过） | `Test-Image-Metadata.ps1`（V3.29.140 起 25 项全 PASS）覆盖合成样本 XMP APP1 + IPTC APP13 重编码保留，以及合成 hdrgm 标记的 GainMap 跳过；ICC 另做过 sRGB profile 手工复核（字节数保持 3144）。**GainMap 真实素材实测（V3.29.140）**：下载两张 Adobe Camera Raw 16.0 生成的真实公开增益图 JPEG（Greg Benz 样片，496 KB / 409 KB，均含 `hdrgm:GainMapMax`、`HDRCapacityMax` 与 MPF 增益图）；先把它们交给 libvips 8.18.8 `keep=all` 重存/现行流水线压缩，结果 MPF 增益图与 `hdrgm` 数值全部丢失（只剩 `hdrgm:Version="1.0"`），属于静默把 HDR 图压成 SDR；现已实现探测（JPEG 头部 XMP/ISO 标记）并在编码前保护性跳过：`SKIPPED_POLICY_PASSTHROUGH`、事件 `file-skipped-gainmap`、源文件不动、不产出普通 SDR 文件。真实样片复测 2/2 跳过、0 失败、0 产物，`-TargetFormat PNG` 与 `-WhatIf` 同样跳过。重编码保留增益图（重写 MPF/追加增益图）仍未实现 |
| CMYK 显式格式转换与色彩转换可见性 | 已验（V3.29.139；显式 ICC 色彩管理转换仍待） | CMYK JPEG 直通保持 4 band `cmyk` 且不记转换；显式 `-TargetFormat PNG/WebP` 时 libvips 自动朴素转 `srgb`，manifest 记 `sourceInterpretation=cmyk` / `outputInterpretation=srgb` / `colorConversion=naive-cmyk-to-srgb`，summary 计 `colorConversions.naive-cmyk-to-srgb`，事件流写 `color-conversion-naive-cmyk`；`Test-Image-Metadata.ps1` 新增 6 项（14→20）覆盖直通、manifest、summary、事件与退出码。非 sRGB ICC 仍只保留 profile、不自动做 ICC 色彩管理转换 |
| 超过 100MP 的超大图片 | 已验（V3.29.132 JPEG；V3.29.135 TIFF/PNG/缩放） | 见 §3.3：12000×9000（108MP）JPEG 8/8 SUCCESS + FULL_DECODE；V3.29.135 补测 108MP TIFF 直接写/缩放与 PNG→JPEG/缩放（2/2 SUCCESS）、48MP TIFF/PNG/EXIF 旋转/alpha flatten、24MP 16-bit、32-bit float 与 ICC 路径，均完成完整解码验证；大图仍以合成样本为主 |
| 长路径、UNC、索引色 PNG、1-bit PNG | 部分（长路径已修复并进回归；UNC 环回、索引色 PNG 与 1-bit PNG 已验） | 2026-12-25 V3.29.138：>260 字符路径原会因 libvips 报不存在而 `FAILED`，已对长路径参数加 `\\?\` 前缀修复，`Test-Image-Filename.ps1` 新增长路径用例（13 项全 PASS）；`\\localhost\C$` UNC 环回下压缩、输出、`-Overwrite` 替换均 SUCCESS；8-bit 索引色 PNG 解码为 8-bit sRGB，输出 truecolor PNG（产物不更小时安全跳过）。2026-12-26 V3.29.145：ffmpeg 生成 1200×800 `monob` 1-bit PNG（918 B），libvips 读为 8-bit `uchar b-w`（源 header `bits-per-sample: 1`），`pngsave --compression 6 --keep all` 输出 8-bit 灰度 PNG（8,086 B），引擎按 `SKIPPED_NOT_SMALLER` 跳过、不发布，不承诺保留 1-bit 位深。真实远端 UNC 断链仍归 SMB 项待验 |
| 大图片 × 多 Worker 内存曲线 | 已验（V3.29.135，JPEG/TIFF/PNG/旋转/缩放/16-bit） | 见 §3.3：V3.29.132 JPEG 曲线 48MP RGB 1/2/3 worker 整树峰值 251/532/621 MB；V3.29.135 按 TIFF/PNG/EXIF 旋转/缩放/16-bit 实测把公式从像素×8 校准为 `像素×通道×样本字节×2 + 96 MB`（最坏单 worker 约 1.1×原始栅格，留约 2 倍余量）：48MP RGB 估 370.7 MB、108MP RGB 估 714.0 MB（旧 2.51 GB 会把请求 4 钳到 1）、108MP 灰度 302.0 MB。本机约 10.4 GB 空闲下 108MP RGB 请求 4 不再被内存钳制；默认 `-MaxWorkers 1` 不变 |
| HEIC / JXL / AVIF 真实素材验证 | 待验 | HEIC/JXL 当前明确不支持；AVIF 只有合成样本回归 |

**V3.29.140 GainMap 真实素材验证结论**：真实素材（Adobe Camera Raw 16.0 公开增益图 JPEG，2 张）证明 libvips 8.18.8 的 JPEG saver 即使 `keep=all` 也不能保留 MPF 增益图与 `hdrgm` 参数，写出的文件只剩 `hdrgm:Version="1.0"` 的残缺 XMP；因此按 `IMAGE-COMPRESSION-PROJECT-PLAN.md §6.2` 的"首版跳过"策略，在 `Get-ImageProbe` 增加 `HasGainMap`（扫描 JPEG 头部 1 MB 内 `hdrgm:(GainMapMax|HDRCapacityMax)`、ISO `urn:iso:std:iso:ts:21496:-1` 或 UltraHDR `Item:Semantic="GainMap"`），`Invoke-OneImage` 与 `Compress-Image.ps1 -WhatIf` 在编码前直接标 `SKIPPED_POLICY_PASSTHROUGH` 并写 `file-skipped-gainmap` 事件，不改源文件、不产出普通 SDR 图。未实现的是"重编码同时重写 MPF 增益图"的 HDR 保留能力（需要自行拆装多图 JPEG）。

## 3. 视频子系统

| 验证项 | 状态 | 证据 / 备注 |
|---|---|---|
| 真实 HDR 素材验证 | 待验 | x265 HDR10 直通与 SEI 重写有合成样片端到端，缺真实 HDR 片源 |
| 多片源质量统计曲线（实拍/电影/动漫/MMD/HDR） | 待验 | `Compare-Quality-Curve.ps1` 单条源可用；AMF CQP 与 x265 CRF 不做数字映射，按真实质量指标、体积、速度与硬件负载比较 |
| GpuUtilDownshift 对输出质量的影响评估 | 部分 | V3.29.127 起 RunReport 已把资源节流（`thermal-*` / `gpu-util-pause|wait|duty*`）与主动降质（`gpu-util-downshift` / `low-gain-retry`）分开计数并落 `settings-snapshot.json`；用真实片源量化降档前后 VMAF/SSIM/体积/速度仍待验 |
| 完整解码校验线程三档对比（固定 4 / 固定 8 / 自动） | 已验（V3.29.132） | 见 §3.1：i5-13400F（16 逻辑核）上自动档归一化为 4 线程，峰值工作集 377.6 MB、耗时 13.38 s；固定 8 线程 554.0 MB / 9.82 s；FFmpeg 默认全核 849.6 MB / 9.06 s。默认保持资源优先，速度优先可显式 `-VerifyThreads 8` |
| 源文件读锁本地 NTFS 与 SMB 共享实测 | 已验（V3.29.132） | 见 §3.2：`Test-Watchdog-Cancel-Lock.ps1`（当时 45 项，现 48 项）在本地 NTFS 与 `\\127.0.0.1\C$` 映射的 SMB 共享均全过；编码期写/删/改名被共享冲突挡住、读取正常，发布跳过二次哈希，结束后释放；源被写占用时记 `source-lock-unavailable` 并走既有失败/回退路径 |
| `-OverlapVerify` 长片/多文件收益与资源开销 | 已验（V3.29.139 合成 1080p/4K 批；V3.29.143 4K60 60 s 长片；V3.29.144 11 分钟 1080p24 合成长片） | 见 §3.4 补充：4 文件 AMF 批 sync 54.46 s → overlap 37.78 s（−30.6%），峰值工作集 589.1→655.4 MB（+11.2%）；60 s 4K60 2 文件长片 sync 126.93 s → overlap 96.42 s（−24.0%），峰值工作集 538.9→696.3 MB（+29.2%）；11 分钟 1080p24 合成 2 文件长片 sync 194.41 s → overlap 156.88 s（−19.3%），峰值工作集 391.6→416.1 MB（+6.3%）；三次输出总字节均一致、全部 SUCCESS，重叠期临时盘需容纳两个最大 partial。11 分钟为 `testsrc2` 合成源，真实电影长片（>10 分钟）仍未抽样 |

### 3.1 完整解码校验线程三档实测（V3.29.132，2026-12-24）

**环境**：DESKTOP-QNJBKK8（Intel i5-13400F，16 逻辑核 / 10 物理核），Windows 11，`ffmpeg 2026-11-11-git-23c4540053-full_build`。验证命令与 `lib/video/VideoVerify.ps1` 完整解码校验一致：`ffmpeg -nostdin -v error -xerror [-threads N] -i <sample> -map 0:v:0 -map 0:a? -f null NUL`。

**样本**：60 秒 3840×2160 HEVC Main10 30 fps（`testsrc2` 合成画面 + AAC，CRF 28 / medium，约 126 MB）；合成样片用于可控放大分辨率与帧数，不代表实拍码流分布。每档 3 轮交错执行取中位数，进程工作集每 20 ms 采样一次并用 `PeakWorkingSet64` 复核。

| 模式 | `-VerifyThreads` 生效值 | 耗时中位数 | 进程 CPU 总时间 | 峰值工作集中位数 | 并行度（CPU/墙钟） |
|---|---:|---:|---:|---:|---:|
| 固定 4 线程 | 4 | 13.45 s | 48.30 s | 377.7 MB | 3.59 |
| 固定 8 线程 | 8 | 9.82 s | 61.91 s | 554.0 MB | 6.20 |
| 自动（默认） | 4（`-1` 在 16 逻辑核上归一化） | 13.38 s | 47.67 s | 377.6 MB | 3.58 |
| FFmpeg 默认（对照） | 0（不传 `-threads`） | 9.06 s | 70.53 s | 849.6 MB | 7.76 |

**结论**：当前默认自动档在 13400F 上等于 4 线程，峰值工作集比 8 线程低约 47%、比 FFmpeg 全核低约 56%，进程 CPU 总时间少约 28% / 46%，代价是耗时多约 37% / 48%。默认保持 4 线程符合资源优先定位；需要缩短校验停顿时可显式 `-VerifyThreads 8` 作折中，不建议默认使用 `-VerifyThreads 0`（全核）。

**V3.29.144 补充（120 秒 4K60 HEVC AMF 输出）**：对 `.tmp-matrix\run-ctl-gpu\heavy4k.hevc.mp4`（3840×2160 60 fps HEVC + AAC + mjpeg 封面，120.0 s，611,090,703 B，8-bit AMF 输出）按同一 `VideoVerify` 命令实测 `-threads 4` / `-threads 8` / 不传 `-threads`（FFmpeg 全核）：无采样轮墙钟 31.8 / 31.43 / 33.32 s，CPU 总时间 106.03 / 113.25 / 123.12 s；20 ms 采样轮墙钟 42.76 / 43.71 / 41.86 s，CPU 138.75 / 155.94 / 154.59 s，峰值工作集 174.9 / 299.5 / 546.7 MB（约 1.7× / 3.1×）。该 8-bit 4K60 样本上三档墙钟几乎无差异（采样轮约 42–44 s、无采样轮约 31–33 s），但 8 线程与全核峰值工作集成倍上升，默认保持 4 线程的资源优先取舍不变；本轮 `-v error` 未打印实际生效线程数，线程数仅由参数位置推定。

### 3.2 源文件读锁本地 NTFS 与 SMB 共享实测（V3.29.132，2026-12-24）

**环境**：DESKTOP-QNJBKK8，Windows 11；本地 NTFS 用 `C:\Users\li\AppData\Local\Temp\` 下的独立空目录；SMB 共享用 `net use X: \\127.0.0.1\C$ /persistent:no` 映射本机默认管理共享（Windows SMB 环回，走 SMB 重定向器与服务端共享模式检查；不是独立远端 NAS）。

**方法**：两边各跑一遍 `pwsh -NoProfile -File .\Test-Watchdog-Cancel-Lock.ps1 -WorkDirectory <独立空目录>`（SMB 侧用 `X:\...` 并 `-KeepWorkDirectory`），重点看 C1/C2 源文件读锁断言；另用独立探针对同一套 FileShare 语义做手动检查（写/删/改名、只读打开、释放后写入、已有写占用时能否取得读锁）。

| 检查项 | 本地 NTFS | SMB（`\\127.0.0.1\C$` 环回） |
|---|---|---|
| 45 项回归（P0/P1-1/P1-3） | 45/45 PASS（36.6 s） | 45/45 PASS（51.8 s） |
| C1 编码期间第二句柄写入 | 共享冲突被拒 | 共享冲突被拒 |
| C1 发布前跳过二次哈希（`publish-source-rehash-skipped`） | 有 | 有 |
| C1 批次结束后源文件重新可写 | 是 | 是 |
| C2 源被写占用时读锁获取 | 失败，记 `source-lock-unavailable` | 失败，记 `source-lock-unavailable` |
| C2 失败后无 partial/已发布残留 | 通过 | 通过 |
| 手动探测：删除 / 改名在读锁期间 | 均被拒（共享冲突） | 均被拒（共享冲突） |
| 手动探测：读锁期间只读打开 | 允许 | 允许 |
| 手动探测：已有写占用时尝试 FileShare.Read 读锁 | 被拒（共享冲突） | 被拒（共享冲突） |

**结论**：源文件读锁依赖的 Windows 共享模式语义在本地 NTFS 与 SMB 重定向器上表现一致，默认 `resumeFingerprint=hash` 路径可以按现状保留。后续 V3.29.139 已在 Windows 11 → WSL2 Samba 4.23.6 真实远端共享上完成断链/清理/重连实测（见 §3.5），矩阵 §1 的 SMB 项据此更新为“已验”；真实厂商 NAS、SMB 凭据过期后的自动重连，以及不支持同卷 `File.Replace` 的服务端实测仍是剩余缺口。
### 3.3 超大图片与多 Worker 内存曲线实测（V3.29.132，2026-12-24）

**环境**：DESKTOP-QNJBKK8（i5-13400F / 16 逻辑核 / 32 GB 内存，运行时空闲物理内存约 10.1–10.4 GB），Windows 11，libvips 8.18.8。**样本**：`vips sines` 合成 JPEG，均为 8 张同名内容副本；108MP RGB 为 12000×9000 3-band sRGB（1.90 MB/张），108MP 灰度为 12000×9000 1-band（1.45 MB/张），48MP RGB 为 8000×6000 3-band（0.91 MB/张）。**方法**：`Compress-Image.ps1 -Profile photo -Quality 70 -MinGainPercent 0 -MaxWorkers N`，每 ~10 ms 采样进程树（父 `pwsh`、worker `pwsh`、`vips.exe`）当前工作集之和取峰值，从 summary 读取 `effectiveWorkers`。

| 样本 | 请求 MaxWorkers | 有效 workers | 整树峰值 | 耗时 | 结果 |
|---|---:|---:|---:|---:|---|
| 48MP RGB | 1 | 1 | 251.3 MB | 5.88 s | 8/8 SUCCESS，FULL_DECODE |
| 48MP RGB | 2 | 2 | 531.6 MB | 5.63 s | 8/8 SUCCESS |
| 48MP RGB | 4 | 3（内存上限 1.17 GB/worker） | 621.1 MB | 5.35 s | 8/8 SUCCESS |
| 48MP RGB | 8 | 3 | 674.5 MB | 4.90 s | 8/8 SUCCESS |
| 108MP RGB | 1 | 1 | 306.1 MB | 7.85 s | 8/8 SUCCESS，FULL_DECODE |
| 108MP RGB | 4 | 1（内存上限 2.51 GB/worker） | 312.5 MB | 8.61 s | 8/8 SUCCESS |
| 108MP 灰度 | 1 | 1 | 233.3 MB | 5.96 s | 8/8 SUCCESS |
| 108MP 灰度 | 2 | 2 | 503.5 MB | 5.43 s | 8/8 SUCCESS |
| 108MP 灰度 | 4 | 4 | 741.4 MB | 4.50 s | 8/8 SUCCESS |
| 108MP 灰度 | 8 | 5（内存上限 0.90 GB/worker） | 967.3 MB | 4.45 s | 8/8 SUCCESS |

**结论（V3.29.132 当时结论，公式已于 V3.29.135 按补测校准，见下文）**：超过 100MP 的 108MP JPEG 在 16 逻辑核 / 32 GB 机器上可正常完成完整解码验证；多 worker 时整树峰值近似线性，扣除父进程约 180 MB 后单 worker 约 150–185 MB。当前 `Get-ImagePeakBytes`（像素×通道×样本字节×8 + 96 MB）对 JPEG 流式路径明显保守：公式给 48MP 1.17 GB、108MP RGB 2.51 GB、108MP 灰度 0.90 GB，实际整树峰值最高不到 1 GB；因此本机 108MP RGB 请求 4 worker 会被内存上限钳到 1。合成 sines 图只覆盖 JPEG 流式读写，不能代表 TIFF/PNG 全图、随机访问或其它解码器的最坏峰值；本轮不调整公式，后续若需放宽大图并发，应先按格式/访问路径补测后再校准。V3.29.133 起并发峰值锚点改为按源文件体积取前 8 个候选全部探测、取最大单 worker 峰值（`workers-peak-anchored` 事件补 `anchorCount`/`anchorLimit`），避免"字节最大不等于像素最多"造成内存上界低估。

**V3.29.135 校准补测（2026-12-25）**：沿用同机同采样方法（`Compress-Image.ps1 -Profile photo -Quality 70 -MinGainPercent 0 -MaxWorkers N`；约 10 ms 采样父 pwsh、worker pwsh 与全部 `vips.exe` 当前工作集），补测 JPEG 以外的访问路径。样本均由 `vips` 合成：48MP RGB 8-bit（JPEG 对照 / EXIF Orientation=6 旋转 / 旋转+缩放 4096；TIFF、PNG 直接写与缩放；RGBA PNG flatten 转 JPEG 与 flatten+缩放）、108MP RGB（TIFF/PNG 直接写或转 JPEG、缩放 4096）、24MP RGB 16-bit（TIFF/PNG 直接写与缩放 4096，样本字节=2）。`-TargetFormat JPEG` 均显式 `-AlphaBackground "255 255 255"`；48MP PNG 默认同格式产生 8×SKIPPED_NOT_SMALLER（0/8 SUCCESS），但仍走完解码/编码路径，仍计入峰值样本。耗时含进程启动/校验开销，只作参考。

| 路径（单 worker） | 结果 | 整树峰值 | workerOnly 峰值 |
|---|---|---:|---:|
| 48MP JPEG 对照（8-bit RGB） | 4/4 SUCCESS | 257.2 MB | 84.5 MB |
| 48MP JPEG Orientation=6 旋转 | 4/4 SUCCESS | 248.5 MB | 68.5 MB |
| 48MP JPEG 旋转 + 缩放 4096 | 4/4 SUCCESS | 267.4 MB | 84.0 MB |
| 48MP TIFF 直接写 | 8/8 SUCCESS | 278.0 MB | 95.5 MB |
| 48MP TIFF 缩放 4096 | 8/8 SUCCESS | 319.0 MB | 132.9 MB |
| 48MP PNG→JPEG | 8/8 SUCCESS | 252.7 MB | 78.0 MB |
| 48MP PNG 缩放 4096 | 8/8 SUCCESS | 331.7 MB | 133.4 MB |
| 48MP PNG 默认同格式 | 0/8 SUCCESS（8×SKIPPED_NOT_SMALLER） | 263.1 MB | 82.6 MB |
| 48MP RGBA PNG flatten→JPEG | 4/4 SUCCESS | 282.7 MB | 109.9 MB |
| 48MP RGBA PNG flatten + 缩放→JPEG | 4/4 SUCCESS | 295.0 MB | 123.4 MB |
| 108MP TIFF 直接写 | 2/2 SUCCESS | 280.3 MB | 102.2 MB |
| 108MP TIFF 缩放 4096 | 2/2 SUCCESS | 375.6 MB | 203.1 MB |
| 108MP PNG→JPEG | 2/2 SUCCESS | 270.9 MB | 99.0 MB |
| 108MP PNG 缩放 4096 | 2/2 SUCCESS | 369.4 MB | 196.9 MB |
| 24MP 16-bit TIFF 直接写 | 4/4 SUCCESS | 248.0 MB | 75.6 MB |
| 24MP 16-bit TIFF 缩放 4096 | 4/4 SUCCESS | 310.2 MB | 138.1 MB |
| 24MP 16-bit PNG→JPEG | 4/4 SUCCESS | 232.8 MB | 54.0 MB |
| 24MP 16-bit PNG 缩放 4096 | 4/4 SUCCESS | 220.5 MB | 42.8 MB |

| 多 worker 路径（8 张） | 有效 workers | 整树峰值 | workerOnly 峰值 | 结果 |
|---|---:|---:|---:|---|
| 48MP TIFF 直接写，请求 2 | 2 | 493.2 MB | 308.3 MB | 8/8 SUCCESS |
| 48MP TIFF 缩放 4096，请求 2 | 2 | 539.6 MB | 354.6 MB | 8/8 SUCCESS |
| 48MP TIFF 缩放 4096，请求 3 | 3 | 640.9 MB | 456.2 MB | 8/8 SUCCESS |
| 48MP PNG→JPEG，请求 2 | 2 | 490.6 MB | 305.1 MB | 8/8 SUCCESS |
| 48MP PNG 缩放 4096，请求 2 | 2 | 524.6 MB | 338.6 MB | 8/8 SUCCESS |

**公式校准结论（V3.29.135）**：按原始栅格字节 `P = 宽 × 高 × 通道 × 样本字节` 对照，实测最坏单 worker `workerOnly` 为 1.01–1.11×P（24MP 16-bit TIFF 缩放 138.1 / 137.3 = 1.01；48MP TIFF 缩放 3 worker 均摊 456.2 / 3 = 152.1 / 137.3 = 1.11；108MP TIFF 缩放 203.1 / 309.0 = 0.66）。原 `PeakBytesPerSampleFactor=8` 对 TIFF/PNG/旋转/缩放/16-bit 全部路径高估约 2.4–8 倍，公式给 48MP 1.17 GB、108MP RGB 2.51 GB、108MP 灰度 0.90 GB，明显高于实测。校准为 `width×height×bands×sampleBytes×2 + 96 MB`（`PeakBytesPerSampleFactor` 8→2；`PeakProcessOverheadBytes` / `PeakFloorBytes` / `DiskHeadroomRatio` 不变）：2 倍系数对应约 1.8 倍于实测最坏的余量，96 MB 覆盖进程与结构开销。新公式下 48MP RGB 估 370.7 MB、108MP RGB 估 714.0 MB、108MP 灰度估 302.0 MB、24MP 16-bit 估 370.7 MB；整树实测最高为 48MP TIFF 缩放 3 worker 的 640.9 MB（含父进程约 185 MB）和 108MP TIFF 缩放单 worker 的 375.6 MB（workerOnly 203.1 MB）。行为变化：按本机约 10.4 GB 空闲物理内存 × 45% 计，108MP RGB 的允许并发从旧公式 1 个（请求 4 被钳到 1）变为约 6 个（受 `-MaxWorkers` 与 CPU 上限约束，请求 4 时生效 4）；48MP RGB 从 3 个变为 CPU 上限 8 个；默认 `-MaxWorkers 1` 与 45% 内存上限不变，总占用仍由该预算兜底，因此会提高大图批次的并发与总吞吐，也会同步抬高实际总内存占用。当时未测的 32-bit float、>100MP 16-bit、ICC 路径已于同日补测（见下）：最坏单 worker 仍不超过 1.0×P，2 倍系数无需调整；仍未覆盖 CMYK/显式 ICC 色彩转换等路径，若后续实测单 worker 超过 2×P，再按 BandFormat 或 Loader 分档。校准同步 `Test-Image-Regression.ps1` 峰值锚点断言（9MP 灰度（1-band）= 3000×3000×1×1×2 + 96 MB = 118,663,296 B（113.2 MB），替换旧的 ≥160 MB 阈值；用例/断言数仍 14 组 / 44 项），并更新 `Compress-Image.ps1`、README、CODE-MAP、IMAGE-COMPRESSION-PROJECT-PLAN 的公式口径。

**补充实测：32-bit float / >100MP 16-bit / ICC（V3.29.135，2026-12-25）**：继续补测公式校准后标为“未测”的路径，环境与采样方法同上。样本：① 32-bit float TIFF（`vips cast ... float`，24MP 6000×4000 3-band 与 48MP 8000×6000 3-band，`BandFormat=float`，样本字节 4，原始栅格 P=274.7 MB / 549.3 MB）；② 108MP 16-bit（12000×9000 3-band `ushort` TIFF/PNG，样本字节 2，P=618.0 MB；PNG 用显式 `-TargetFormat JPEG` 走成功转换路径）；③ 48MP JPEG 注入系统 sRGB ICC（3144 B，`icc-profile-data` 确认，keep=all 不转换色彩）。

| 路径（单 worker，除非注明） | 结果 | 整树峰值 | workerOnly 峰值 | 占原始栅格 P |
|---|---|---:|---:|---:|
| 24MP 32-bit float TIFF 直接写 | 4/4 SUCCESS | 328.0 MB | 149.4 MB | 0.54× |
| 24MP 32-bit float TIFF 缩放 4096 | 4/4 SUCCESS | 379.7 MB | 199.1 MB | 0.72× |
| 48MP 32-bit float TIFF 直接写 | 4/4 SUCCESS | 421.6 MB | 249.4 MB | 0.45× |
| 48MP 32-bit float TIFF 缩放 4096 | 4/4 SUCCESS | 461.1 MB | 273.7 MB | 0.50× |
| 108MP 16-bit TIFF 直接写 | 2/2 SUCCESS | 363.1 MB | 182.9 MB | 0.30× |
| 108MP 16-bit TIFF 缩放 4096 | 2/2 SUCCESS | 464.6 MB | 291.6 MB | 0.47× |
| 108MP 16-bit PNG→JPEG | 2/2 SUCCESS | 331.4 MB | 153.2 MB | 0.25× |
| 108MP 16-bit PNG→JPEG 缩放 4096 | 2/2 SUCCESS | 469.6 MB | 296.1 MB | 0.48× |
| 48MP JPEG + ICC 直接写 | 4/4 SUCCESS | 252.5 MB | 82.2 MB | 0.60× |
| 48MP JPEG + ICC 缩放 4096 | 4/4 SUCCESS | 312.3 MB | 131.1 MB | 0.95× |
| 24MP 32-bit float TIFF 直接写，请求 2（有效 2） | 4/4 SUCCESS | 537.3 MB | 356.7 MB（均摊 178.4 MB） | 0.65× |

**补充结论（V3.29.135）**：新补测最坏单 worker 为 48MP ICC 缩放 131.1 MB（0.95×P），其余 0.25–0.72×P；多 worker 24MP float 均摊 178.4 MB（0.65×P）。均未超过此前最坏 1.11×P，`PeakBytesPerSampleFactor=2` 与 96 MB 开销无需调整。ICC 路径只保留 profile、不做色彩转换，内存与普通 JPEG 同量级。

**顺带发现与修复（V3.29.136）**：当时发现 `-MaxLongEdge` 缩放走 `vips thumbnail`，libvips 8.18.8 会把 `ushort` 源缩成 `uchar`；同容器 16-bit PNG 缩放会被位深校验判 `FAILED`，TIFF→PNG 因容器变化未被拦截而静默降为 8-bit；进一步复现还发现 `pngsave` 默认按 8-bit 写，16-bit PNG 不缩放直接重压同样会降位深。修复：16-bit 源（`short`/`ushort`）输出 PNG 时，缩放改用 `resize`（按目标宽高计算 `hscale`/`vscale`）保留位深，`pngsave` 显式加 `--bitdepth 16`；位深校验补“16-bit 源 → PNG 必须输出 ushort”（含 TIFF→PNG）。`Test-Image-Regression.ps1` 新增“16-bit 位深保持”用例（同格式重压、缩放、TIFF→PNG 共 5 项），15 组 / 49 项全部 PASS。

### 3.4 校验耗时占比实测（V3.29.132，2026-12-24）

**环境**：DESKTOP-QNJBKK8（i5-13400F / 16 逻辑核 / 32 GB），Windows 11，FFmpeg 2026-11-11 full build，`-VerifyThreads` 默认自动（4 线程）。**样本**：`testsrc2` + `sine` 合成 H.264/AAC（`-preset veryfast -crf 18`），4 个文件：1080p30 30 s（32.9 MB）、60 s（65.9 MB）、120 s（131.7 MB）、2160p30 20 s（79.2 MB）。**命令**：`Compress-Video.ps1 -InputPath <src> -OutputPath <out> -Profile movie -Encoder <x265|auto> -Preset medium -MinGainPercent 0 -LowGainRetries 0 -Thumbnail none -NoProgress -NoColor -ExitWithCode`；默认预估采样（8 s × 最多 3 点，<10 分钟短片按 V3.29.132 降为 1 点），完整解码校验开启。

| 编码器 | 结果 | 总耗时 | 编码合计 | 校验合计 | `verifySharePercent` | 逐文件 share |
|---|---|---:|---:|---:|---:|---|
| x265（medium） | 4/4 SUCCESS | 204.6 s | 171.7 s | 18.4 s | 9.7% | 9.9 / 9.3 / 9.4 / 10.6% |
| auto → amf-hevc | 4/4 SUCCESS | 51.0 s | 22.0 s | 24.6 s | 52.8% | 53.1 / 53.4 / 55.8 / 46.1% |

**结论**：CPU x265 慢编码时校验占比 9.7%（低于 15% 决策阈值）；硬件 AMF 快编码时校验 24.6 s 已超过编码 22.0 s，占比 52.8%（逐文件 46.1–55.8%），明显超过阈值。编码/校验重叠流水线（单待校验槽位）对 `auto/amf-hevc` 快编码批次的收益明确（粗略估算纯编码+校验墙钟可从 46.5 s 降到约 27 s，另加探针/哈希开销），对纯 x265 归档批次收益有限。建议下一步按“可选开关，快编码路径优先启用，或在观察到 verifySharePercent 持续 >15% 后开启”设计；峰值负载、临时盘占用和状态复杂度会上升，本轮不直接实现重叠。口径说明：`verifySharePercent` 只统计新编码文件的结构 + 完整解码验证，不含 `-VerifyExistingDecode` 对既有产物的复验时间。

**V3.29.139 `-OverlapVerify` 实测（2026-12-25）**：复用同批 4 个合成样片（1080p30 30/60/120 s + 2160p30 20 s），同一条命令分别跑 `-Encoder auto`（全 AMF HEVC）默认同步校验与追加 `-OverlapVerify`，输出到各自全新目录；每 100 ms 采样“被启动 pwsh 进程 + 所有 ffmpeg/ffprobe 进程”的当前工作集之和，以及输出目录中 `*partial*/*estimate*/*tmp*/*stage*` 临时文件字节数之和。

| 指标 | 同步校验（默认） | `-OverlapVerify` | 变化 |
|---|---:|---:|---:|
| 结果 | 4/4 SUCCESS | 4/4 SUCCESS | — |
| 批处理内部耗时 `elapsedSeconds` | 53.44 s | 36.84 s | **−31.1%** |
| 包装墙钟（含进程启动/尾清理） | 54.46 s | 37.78 s | **−30.6%** |
| 编码合计 `totalEncodeSeconds` | 22.98 s | 22.38 s | −0.60 s（正常波动） |
| 校验合计 `totalVerifySeconds` | 24.47 s | 25.57 s | +1.10 s（重叠时争用） |
| `verifySharePercent` | 51.6% | 53.3% | — |
| 峰值工作集（pwsh + ffmpeg 家族） | 589.1 MB | 655.4 MB | **+66.3 MB（+11.2%）** |
| 临时落盘峰值 | 141.1 MB（1 个 partial） | 239.6 MB（2 个 partial） | **+98.5 MB（+69.8%）** |
| 输出总字节 | 362,332,452 B | 362,332,452 B | 一致 |
| 结束残留 partial | 0 | 0 | 0 |

**结论**：4 文件批上重叠把校验时间基本藏进下一文件编码里，批耗时下降约三成（与 52.8% verifySharePercent 的理论上限一致）；代价是峰值工作集上升约一成、临时盘峰值约多出一个待校验文件的体积（本例 4K 文件约 98 MB），且同一时刻存在编码 + 校验两个 ffmpeg。4 文件批的增益已显著，文件数更多的同质长批会进一步接近“编码总和 + 末文件校验”；但临时盘需要至少容纳约两个最大待校验 partial，默认仍保持关闭，按任务显式开启。
**V3.29.143 真实 4K60 长片实测（2026-12-25）**：复用本机 `.tmp-matrix\src\heavy4k.mp4`（3840×2160 60 fps H.264/AAC 62.0 Mbps）截取前 60 s（465.3 MB）并用硬链接生成两个输入 `long-a.mp4`/`long-b.mp4`；按 §3.4 同一命令（`-Profile movie -Encoder auto -Preset medium -MinGainPercent 0 -LowGainRetries 0 -Thumbnail none -NoProgress -NoColor -ExitWithCode -VerifyThreads 4`）分别跑默认同步校验与 `-OverlapVerify`，每 100 ms 采样被启动 pwsh + 全部 ffmpeg/ffprobe 工作集。两文件编码均为 AMF HEVC（实际 QP 22/24、CRF 21），输出总字节逐字节一致（1,189,699,894 B，2/2 SUCCESS，无 partial 残留）。

| 指标 | 同步校验（默认） | `-OverlapVerify` | 变化 |
|---|---:|---:|---:|
| 包装墙钟 | 126.93 s | 96.42 s | **−24.0%** |
| 批内部耗时 `elapsedSeconds` | 126.08 s | 95.61 s | −24.2% |
| 编码合计 `totalEncodeSeconds` | 66.88 s | 65.80 s | −1.6%（正常波动） |
| 校验合计 `totalVerifySeconds` | 52.56 s | 53.19 s | +1.2%（重叠争用） |
| `verifySharePercent` | 44.0% | 44.7% | — |
| 峰值工作集（pwsh + ffmpeg 家族） | 538.9 MB（pwsh 263.5 + ffmpeg 275.4） | 696.3 MB（pwsh 228.6 + 编码 177.8 + 校验 289.8） | **+29.2%** |
| 输出总字节 | 1,189,699,894 B | 1,189,699,894 B | 一致 |

首文件 `verifySeconds` 29.44 s 藏进第二文件 32.92 s 编码期（提前发布在第二文件约第 30 s 触发）；第二文件自身校验 23.75 s 仍在编码后。结论：长片下重叠收益由“较短文件校验”变为 `min(上一文件校验, 下一文件编码)`，两文件批理论收益约 21–24%，文件数更多时趋近“编码总和 + 末文件校验”；峰值内存因编码 + 校验两进程并存上升约三成，临时盘需容纳两个最大 partial（本例约 2×567 MB）。默认仍保持关闭。

**真实控制台 Ctrl+C 收口实测（V3.29.143）**：用 `CREATE_NEW_CONSOLE` 启动真实控制台下的 `pwsh -File Compress-Video.ps1 ... -OverlapVerify`（2 个 4K60 60 s 文件）；收到 `overlap-verify-start` 后 3 s（此时同时存在编码 ffmpeg 176.6 MB 与校验 ffmpeg 289.2 MB）通过 `AttachConsole` + `GenerateConsoleCtrlEvent(CTRL_C_EVENT)` 发送真实控制台 Ctrl+C：52.9 s 内退出（exit 0），CSV 两行均为 `ABORTED/interrupted`（待校验 `ctrl-a.mp4` 一行存在、编码中 `ctrl-b.mp4` 一行存在），记录 `overlap-verify-aborted` / `batch-aborted`，summary `aborted=true`；输出目录为空，partial / `verify-async-*` 残留 0，ffmpeg/ffprobe 残留 0。

**11 分钟 1080p24 合成长片实测（V3.29.144，2026-12-26）**：用 `testsrc2` + `sine` 生成 `.tmp-long10\src\long10-a.mp4`（1920×1080 24 fps H.264/AAC，660.0 s，903,379,478 B；`libx264 -preset ultrafast -crf 28 -g 48`），硬链接为 2 个输入文件；命令同 §3.4（`-Profile movie -Encoder auto -Preset medium -MinGainPercent 0 -LowGainRetries 0 -Thumbnail none -NoProgress -NoColor -ExitWithCode -VerifyThreads 4`），每 100 ms 采样进程树工作集。同步与重叠两次运行均使用 AMF HEVC（`amf-hevc`），输出总字节逐字节一致（1,361,725,948 B，每份 680,862,974 B，2/2 SUCCESS，无 partial 残留）。

| 指标 | 同步校验（默认） | `-OverlapVerify` | 变化 |
|---|---:|---:|---:|
| 包装墙钟 | 194.41 s | 156.88 s | **−19.3%** |
| 批内部耗时 `elapsedSeconds` | 193.41 s | 155.97 s | −19.4% |
| 编码合计 `totalEncodeSeconds` | 83.68 s（41.76 / 41.92） | 97.95 s（49.15 / 48.80） | +17.1%（编码/校验争用） |
| 校验合计 `totalVerifySeconds` | 101.67 s | 101.16 s | −0.5% |
| `verifySharePercent` | 54.9% | 50.8% | — |
| 峰值工作集（pwsh + ffmpeg 家族） | 391.6 MB（pwsh 274.6 + ffmpeg 117.0） | 416.1 MB（pwsh 222.4 + 编码 ffmpeg 69.2 + 校验 ffmpeg 124.5） | **+6.3%** |
| 临时盘峰值（两个待校验/编码 partial） | — | 1,298.6 MB（约 2×650 MB） | 需两个最大输出空间 |
| 输出总字节 | 1,361,725,948 B | 1,361,725,948 B | 一致 |

超过 10 分钟的合成片已覆盖：重叠墙钟下降约 19.3%，接近两文件批 `min(首文件校验 50.8 s, 次文件编码 41.9 s)` 的理论收益；代价是编码阶段因与校验并行争用变慢约 17%，峰值工作集小幅上升 6.3%，临时盘同时存在两个约 650 MB partial。首次重叠尝试首文件在 10:17 处遇 `hevc_amf` `SubmitInput() failed with error 17` 自动回退 x265（已中止，未产出结果），同命令重试成功；该 AMF 报错仅出现一次、未定位根因。结论：合成长片（非真实电影码流）已验证重叠流水线在 >10 分钟文件上工作并保持输出一致、资源增量可控；真实电影长片仍待用户片源补测。

### 3.5 真实远端 SMB 发布、断链与恢复实测（V3.29.139，2026-12-25）

**环境**：Windows 11 客户端 → WSL2 `orca` 内的真实 Samba 4.23.6 独立服务端（共享 UNC 记为 `\\<samba-host>\share`，ext4 后端，非 Windows 环回管理共享、非本机盘符；实验用临时账号不记录）。`File.Replace` 实测：Samba 同卷原生成功；本地 NTFS 临时目录 → SMB 共享为跨卷，真实触发 `publish-replace-fallback`。

| 测试 | 结果 |
|---|---|
| `Verify-RemoteSmb.ps1 -ShareRoot \\<samba-host>\share\fbe-verify` | **7 PASS / 0 FAIL**：基础读写；跨卷新建；同卷覆盖（Samba 原生 Replace，`Fallback=False`，无回退事件）；跨卷覆盖（`publish-replace-fallback`，成功）；断链遗留 stage 清理（只清同目标哈希，保留其它目标 stage）；孤儿备份恢复（目标缺失时先移回旧文件）；远端清单事务（无 `.fbe-mbak-*` 残留） |
| 512 MB 跨卷发布中途断链 | 轮询到 `.fbe-stage-<destKey>-...mp4` 后 0.73 s 对 Samba `kill -9`；发布调用 33.8 s 后失败（`publish-replace-fallback` → `publish-backup-dance` → 目标不可达），**旧 `target.mp4` 仍为 18 B 原内容**、本地源保留、无半截目标；服务端遗留 512 MB 同目标 `.fbe-stage-*` |
| 服务端重启/重连后重跑 | 重连后同一发布调用成功：先发 `publish-stale-stage-removed` 清掉 512 MB 历史 stage，再 `publish-replace-fallback` 跨卷复制 + 改名；目标变为 512 MB 新内容、本地源删除、目录只剩 `target.mp4`，无 `.fbe-stage-*` / `.fbe-bak-*` 残留 |
| 图片引擎端到端写远端 SMB | 2 张 1600×1200 JPEG 输出到 `\\<samba-host>\share\fbe-engine-out`：首跑 2/2 SUCCESS + 完整解码校验；`-Overwrite -Quality 35` 重跑 2/2 SUCCESS，产物与 sidecar 清单仍在，无临时文件残留 |
| 修复 | `Publish-FileAtomically` 的跨卷/远端临时落点改为 `.fbe-stage-<目标路径SHA256前12位>-<guid><ext>`，每次发布前清理同目标哈希的遗留 stage（事件 `publish-stale-stage-removed`），不触碰其它目标；`Test-Publish-Atomically.ps1` 新增用例（19→20 项） |

**边界**：同卷 `File.Replace` 是否可用取决于 SMB 服务端实现；本实验的 Samba 支持原生 Replace，因此同卷回退分支未在本服务端触发（跨卷场景真实触发了 `publish-replace-fallback`，且 `Verify-RemoteSmb.ps1` 对不支持 Replace 的服务端会自适应验证回退结果与事件一致）。真实厂商 NAS、SMB 客户端凭据过期后的自动重连时间未覆盖；本次断链后经 Windows SMB 会话重置（`net use /delete` + 重新认证）重连成功。

## 4. 清单、历史目录与队列

| 验证项 | 状态 | 证据 / 备注 |
|---|---|---|
| 历史中央目录读取与旧目录迁移全链 | 部分 | 工作队列读取链已覆盖（`Test-Manifest-Chain.ps1`）；补写工具跟随历史目录有 `Test-Repair-LegacyDirs.ps1` |
| 真实外部文件系统上的失败恢复（发布中途掉电/强杀后的备份回收） | 部分 | 逻辑有单测与回退用例；真实外部卷上的掉电/强杀恢复未验 |

## 5. 回归入口对照

| 自动化入口 | 覆盖的真实环境 |
|---|---|
| `Test-Publish-RealVolume.ps1` | 仅 Windows；自动挑第二块 NTFS 卷与 FAT32/exFAT 卷（也可 `-CrossVolumeRoot` / `-FatRoot` 指定），找不到时该节 SKIP |
| `Verify-RemoteSmb.ps1` | 手动指定可写 UNC（`-ShareRoot`）；真实远端 SMB 的跨卷/同卷发布、断链遗留 stage 清理、孤儿备份回收与清单事务，不保存凭据 |
| `Test-Fault-Injection.ps1` | 输出目录 ACL 拒写、UNC 断链、目标被独占 |
| `Verify-Bundle-OnNewMachine.ps1` | 另一台 Windows 上的便携包解压即用 |
| `Invoke-Pipeline.ps1` / `selftest --engines` | 本机全量（单 Worker、本机文件系统） |