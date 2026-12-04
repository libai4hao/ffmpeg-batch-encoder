# 多分辨率性能与压缩率估算 — V3.20.0

> **数据龄期（先看这里）**：第 3、4 节是 **2026-12-04 / V3.19.0 的实测**（AMF 默认路径 + x265 对照，真实素材样段），已经取代 V3.8 的 x265 规划区间；第 8、9 节是 AMF 档位与真实 1080p 录屏的细节实测；第 11 节是图片侧 V3.14.0；第 13 节是 V3.19.0 的 D3D11VA 硬解 / GPU 缩放实测（结论：本机不开更快）；第 14、15 节是 V3.20.0 的内容类型 VMAF 复核与预估采样路径（启动开销扣除、按编码耗时给点）。改机器、换散热或换 FFmpeg 后按第 10 节重跑，并把新数字贴回对应小节。
>
> 另：FFmpeg 9.1（2026-11-20 "Gauss"）以原生 AAC 重写为卖点（默认 coder 从 twoloop 换成 nmr、CBR 更贴目标码率、新增 `-aac_rc cbr|abr`）。**本机这份 2026-11-11 的 master 已经带了这两项**（`-aac_coder` 默认 `nmr`、`-aac_rc` 默认 `cbr`），实测 `-b:a 128k` 编 20 秒得 127.6 kbps，命中良好——所以从当前 master 升到 9.1，音频字节的变化应当远小于"从 7.x/8.x 升上来"的情形。真要确认，仍按第 9 节第 4 步用同一批样片比对码率命中率与体积。清单里的 `ffmpegVersion` 只是溯源字段，不参与续跑判定，升级不会让存量产物失效。

硬件：Intel Core i5-13400F（10 核 16 线程）+ AMD Radeon RX 6650 XT（VCN 3.0，不能编 AV1，10-bit 不走 AMF）。默认正式编码为 CPU `libx265`、`slow`、单任务；默认 `pools=8:frame-threads=2`，避免把 16 个逻辑线程全部交给编码器。以下是规划区间，不是本机实测保证值。

## 1. 分辨率处理策略

| 输入类别 | 检测规则 | 默认输出 | 是否放大 |
|---|---|---|---|
| SD_BELOW_720P | 显示长边<1280 且短边<720 | 保留源显示比例/尺寸 | 否 |
| HD_720P_CLASS | 显示长边≥1280 或短边≥720，且未达 FHD | 保留源显示比例/尺寸 | 否 |
| FHD_1080P_CLASS | 显示长边≥1920 或短边≥1080，且未达 QHD | 保留源显示比例/尺寸 | 否 |
| QHD_1440P_CLASS | 显示长边≥2560 或短边≥1440，且未达 UHD | 保留源显示比例/尺寸 | 否 |
| UHD_4K_PLUS_CLASS | 显示长边≥3840 或短边≥2160 | 保留源显示比例/尺寸 | 否 |

默认不把 720p 放大到 1080p，也不把 4K 自动压成 1080p。CRF 对应的是编码器的恒定质量目标，不是固定码率；因此同一内容预设在不同分辨率下继续使用相同 CRF，更容易维持一致的主观质量目标。4K 的输出文件通常会明显大于 1080p，编码速度也会明显下降。

可选下采样：

```powershell
# 4K / 1440p 统一限制到最高 1080p；720p 不放大
-MaxHeight 1080

# 4K 降到 1440p；1080p/720p 不变
-MaxHeight 1440

# 手机横拍+竖拍混排：按短边统一像素预算（V3.9），横竖屏得到同一像素量
-MaxShortEdge 1080
```

允许值为 0（默认原样保留）、720、1080、1440、2160。`-MaxShortEdge` 是 V3.9 增加的短边预算，与 `-MaxHeight` 互斥；上面第 3、4 节的 FPS/体积区间按 `-MaxHeight` 口径统计，换成短边预算后竖屏素材的实际编码像素会翻倍（2160×3840 从 606×1080 变成 1080×1920），耗时与体积按像素量等比上浮。缩放使用 Lanczos，按源显示宽高比计算偶数宽度，并设置 SAR=1；帧率不主动改变。明确指定 MaxHeight/MaxShortEdge 才会下采样。

## 2. 正式压制 CRF

| 内容 | 720p / 1080p / 1440p / 4K | Preset | 输出位深 |
|---|---:|---|---|
| 实拍 | CRF 22 | slow | 按源保留 8-bit 或 SDR 10-bit |
| 电影 | CRF 21 | slow | 按源保留 8-bit 或 SDR 10-bit |
| MMD | CRF 20 | slow | 按源保留 8-bit 或 SDR 10-bit |

这些 CRF 先作为基准值，不要只因为分辨率上升就机械地降低 CRF；高分辨率本身意味着更多编码像素和通常更大的输出码率。是否调整 CRF，应根据同一片源的 2–3 分钟样片对比。

## 3. 实测吞吐（2026-12-04，V3.19.0，默认路径）

本节取代 V3.8 那批规划区间。V3.17 起 `Encoder=auto` 对 SDR 8-bit 4:2:0 走 AMF，所以"默认路径"已经不是 x265；下面的数字都是 `Compress-Video.ps1` 跑出来的真实 `EncodeFPS` / `RealTimeFactor`（CSV 字段同名），不是抽样外推。样段取法：番剧与课程各截 120 秒，短视频用整片（152 秒），4K 由 1080p 上采样而来（噪点被放大，代表"最难的 4K"而不是普通实拍）。`-EstimateSampleSeconds 0` 关掉试编码，避免采样开销混进 FPS。

| 素材 | 分辨率 / 帧率 | 编码器 | EncodeFPS | 实时倍速 | 输出码率 | 体积变化 |
|---|---|---:|---:|---:|---:|---:|
| 番剧（动画，源 1.94 Mbps） | 1080p24 | amf-hevc QP24/26 | **389** | **16.2x** | 1.48 Mbps | −22.3% |
| 同上，限高 720p | 1280×720 | amf-hevc QP24/26 | **609** | **25.4x** | 0.94 Mbps | −48.4% |
| 同上，强制 x265 对照 | 1080p24 | x265 slow CRF22 | 20.0 | 0.83x | 1.87 Mbps | −3.9% |
| 网课录屏（msmpeg4v2，源 4.2 Mbps） | 1838×1372 30fps | amf-hevc QP24/26 | **339** | **13.5x** | 0.47 Mbps | −68.7% |
| 短视频（实拍，源 6.1 Mbps） | 1080p50 | amf-hevc QP24/26 | **405** | **8.1x** | 5.23 Mbps | −12.2% |
| 4K 上采样（8-bit） | 3840×2160 24fps | amf-hevc QP24/26 | 98.6 | 4.1x | 10.87 Mbps | 变大（源是 ultrafast） |
| 4K 上采样（10-bit） | 3840×2160 24fps | x265 slow CRF22 | **1.7** | **0.07x** | 11.24 Mbps | 变大（同上） |

读表要注意三件事：

- **AMF 与 x265 不是同一把尺**。AMF 的 QP24/26 在上一轮 VMAF 审计里对 1080p 番剧段得 94.18（x265 CRF24 95.77、CRF20 96.70），也就是"能看但不透明"。同一段 120 秒素材，默认 AMF 16.2x 出 23.17 MB，x265 slow CRF22 只有 0.83x 却出 28.66 MB——**更快、更小，但画质档位更低**，别把体积下降当成同质量下的胜利。
- 1080p 60/50fps 素材的实时倍速被帧数直接摊薄：同分辨率下 50fps 的 8.1x 与 24fps 的 16.2x 说明瓶颈主要在帧数，不在像素数。
- 4K 10-bit 落回 x265 后是分钟级而非秒级：1.7 FPS 意味着 1 小时 24fps 源片要跑 14 小时上下。4K 素材请先 `-MaxHeight 1080` 试一批，或接受过夜跑。

FPS 是编码处理帧率，不是实时倍速。实时倍速 = 源片段时长 / 编码耗时；上表 16.2x 表示 1 小时源片约 3.7 分钟编完。复杂度、噪点、HDR、HEVC/AV1 源解码、高帧率都会把结果往下拉，请以本机 `Benchmark-Profile.ps1` 的实测为准。

## 4. 输出码率与体积预算（同批实测）

上表同一批素材的实测码率可以直接当预算锚点，比 V3.8 的区间窄得多。按 1 Mbps 视频流约 0.45 GB/小时估算。

| 内容类型 | 实测输出码率 | 每小时视频体积 | 相对源的典型缩减 |
|---|---:|---:|---:|
| 动画 1080p24（AMF 默认） | 1.48 Mbps | 0.67 GB | −22% |
| 动画 720p（AMF 默认） | 0.94 Mbps | 0.42 GB | −48% |
| 网课/录屏 1372p30（AMF 默认） | 0.47 Mbps | 0.21 GB | −69% |
| 实拍 1080p50（AMF 默认） | 5.23 Mbps | 2.35 GB | −12% |
| 4K24 8-bit（AMF 默认） | 10.9 Mbps | 4.9 GB | 视源而定 |

结论：**体积收益主要由"源码率有多虚"决定，不由分辨率决定**。同一台机器、同一档 QP，网课省 69%、番剧省 22%、已经压过的实拍短视频只省 12%。给片库做容量规划时，先按内容类型分桶，再套上表的码率，不要用"统一省 50%"。

压缩比按文件体积：`源文件字节数 / 输出文件字节数`。缩减率：`(1 - 输出字节数/源文件字节数) × 100%`，包含音频、字幕与容器开销。源本来就是低码率 HEVC/AV1 时，重压可能几乎不省甚至变大——这时靠 `-MinGainPercent` 兜底，别靠估。

## 6. 像素格式与 HDR 安全策略

- 8-bit SDR 4:2:0（`yuv420p` / `yuvj420p`）：输出 HEVC Main 8-bit。
- 10-bit SDR 4:2:0（`yuv420p10le`）：输出 HEVC Main10 10-bit，不再因位深高而自动跳过。
- 4:2:2、4:4:4、12-bit/更高及未知像素格式：保护性跳过，避免隐式色度/位深转换。
- **HDR10 直通**（V3.19.0）：PQ + BT.2020 + 10-bit 4:2:0 不再跳过，走 x265 Main10 并原样重写 VUI 与 mastering-display / MaxCLL SEI（数值逐项还原，不缩放、不色调映射）。Dolby Vision（需要 RPU 直通）与 HLG（未实测）仍保护性跳过，分别记 `DOLBY_VISION_RPU_PASSTHROUGH_UNSUPPORTED` / `HLG_PASSTHROUGH_NOT_ENABLED`。
- BT.2020 primaries 单独出现不等于 HDR；显式 SDR transfer（如 bt709）的 BT.2020 SDR 可以压制，且 x265 VUI 会保留已知色彩标签。BT.2020 transfer 缺失或未知时记为 `SKIPPED_AMBIGUOUS_BT2020`。若 HDR 元数据缺失、primaries 也被剥离，自动识别仍有盲区。
- 隔行素材：`field_order` 明确时默认加 bwdif（`send_frame`）；未声明时用 `idet` 在 10%/50%/90% 三处各取 2 秒窗口判定，隔行帧占比 ≥0.2 才去隔行。`-InterlacePolicy skip` 仍可整体跳过。

10-bit SDR 的 Main10 兼容性略低于 8-bit Main；目标是较新的 Windows PC 和现代手机时可使用。面向旧设备的兼容副本应单独生成 H.264 8-bit。

## 7. 线程与资源

默认 `-X265Pools 8 -X265FrameThreads 2`，适合先验证长时间运行的 CPU 温度、频率和编码速度。可试 `-X265Pools 10` 或 `12` 提高吞吐，但会增加 CPU 占用/功耗；不要一开始就把所有线程打满。任务保持串行，不要同时启动多个 x265 压制批次。

`pools`/`frame-threads` 只约束**编码器**。V3.16.0 起另有 `-DecoderThreads` / `-FilterThreads`（默认 0 = FFmpeg 自己决定，即用满逻辑核）分别落到 `-threads`（解码，放在 `-i` 之前）与 `-filter_threads`（全局）：4K HEVC 源的解码 + Lanczos 缩放此前是在 8 个编码线程之外再吃满 16 线程，实际负载高于"8 线程档"的说法。要真正把一档压到可预期的核数，两个都要给，例如 `-X265Pools 8 -DecoderThreads 6 -FilterThreads 4`。这两个参数不进 `encoderParamHash`——切片线程数不改变像素结果，加上限不会让已验收的产物重压。

## 8. AMF 档位实测（2026-12-04，合成素材，只看相对开销）

样片：`testsrc2` 1920×1080@30 30 秒（不是真实素材，**不能用来判断画质**，只用来比较编码开销与模式差异）。FFmpeg 2026-11-11-git master，RX 6650 XT。

| 档位 | FPS | 实时倍速 | 输出 | 说明 |
|---|---:|---:|---:|---|
| x265 `slow` CRF26 | 25.4 | 0.85x | 22.61 MB | CPU 基准 |
| AMF `-rc cqp` 26 | 318.0 | 10.60x | 23.88 MB | 现有默认降级档 |
| AMF `-rc qvbr` 26 | 47.2 | 1.57x | 18.19 MB | 慢约 6.7 倍，体积小约 24% |
| AMF `qvbr` + `-vbaq 1` | 59.9 | 2.00x | 18.19 MB | 与纯 qvbr **逐字节相同** |
| AMF `qvbr` + `-vbaq 1` + `-preanalysis 1` | 62.7 | 2.09x | 18.19 MB | 同上，仍然逐字节相同 |

复现（10 秒片段，直接比 SHA-256）：`cqp` 1.10 s / 7.78 MB，`qvbr` 5.59 s / 5.85 MB，`qvbr+vbaq`、`qvbr+pa`、`cqp+vbaq`、`cqp+pa` 的 SHA-256 与不带开关时完全一致。

结论：

- **`-vbaq` 与 `-preanalysis` 在这套 FFmpeg + 6650 XT 组合下是空操作**（两种 `-rc` 模式都试过），开与不开只差命令行，不差产物。复核报告建议的"qvbr + vbaq + preanalysis 一档"当前等价于"qvbr 一档"。
- `qvbr` 的代价是**速度**：本机约 5–7 倍慢于 cqp。它是否值得，取决于真实素材的 VMAF 曲线，而不是 QP 数字——`qvbr_quality_level` 与 `qp_i` 不是同一刻度，26 对 26 没有可比性。
- 想定默认档，请用第 9 节的命令在**真实 4K / 1080p 素材**上跑一轮，看 `MedianVMAF` 与 `MedianMinPerHour` 的取舍，而不是看单次 FPS。

## 9. 真实素材实测（1080p 录屏，2026-12-04）

素材：`D:\KK_Movies` 三份 1080p H.264 录屏（VFR ≈15 fps，整片码率 0.23–0.33 Mbps，时长 49–164 分钟）。样段取 `kk 2024-06-06 20-21-26.mp4` 的 `00:10:00` 起，profile `live`（CRF22，preset slow）。这类素材是"已经压得很狠的文本/静态画面"，与实拍运动镜头不是一回事，结论别跨类套用。

**A. 线程矩阵（60 s 样段，每组 1 次）**

| 组合 | FPS | 组合 | FPS |
|---|---:|---|---:|
| pools=8 / ft=2 | 65.6 | pools=10 / ft=3 | 60.9 |
| pools=16 / ft=3 | 65.0 | pools=12 / ft=2 | 60.8 |
| pools=12 / ft=3 | 64.8 | pools=16 / ft=2 | 60.3 |
| pools=10 / ft=2 | 52.9 | pools=8 / ft=3 | 41.6 |
| pools=10 / ft=1 | 40.5 | pools=12 / ft=1 | 40.2 |
| pools=16 / ft=1 | 40.1 | pools=8 / ft=1 | 38.4 |

12 组的输出大小（2.91–2.92 MB）与 VMAF（97.03）完全一致——线程配置不改变产物，只改速度，符合预期。

**B. 复测（120 s 样段，每组合 2 次）**

| 组合 | FPS（两次） | 中位数 | min / 源小时 |
|---|---|---:|---:|
| pools=8 / ft=2 | 52.5 / 52.3 | 52.4 | 21.2 |
| pools=12 / ft=2 | 59.0 / 59.1 | 59.0 | 18.9 |
| pools=16 / ft=2 | 58.8 / 59.1 | 59.0 | 18.9 |

结论：

- **`frame-threads=1` 是纯亏**：无论 pools 多少都掉到约 40 FPS，比 `ft=2` 低 25% 以上。不要用。
- **`ft=2` 与 `ft=3` 无差别**（60.8 vs 64.8 属噪声），保持 2。
- **`pools=12` 比默认 8 快约 12.6%，`pools=16` 与 12 完全一样**（59.0 vs 59.0）。这台的甜点在 12；16 只是多烧功率。
- 60 s 样段的单次结果方差可达 ±20%（A 表里 8/2 是 65.6，B 表里 52.4），**做决定至少 120 s 样段 + 2 次以上取中位数**，这一条比上面的数字更重要。

**C. AMF 等质量点（60 s 样段，`qvbr_quality_level` 阶梯，VMAF 对源）**

| 档位 | Mbps | VMAF | 编码耗时 |
|---|---:|---:|---:|
| cqp（`-qp_i 22`） | 0.376 | **94.13** | 4.3 s |
| qvbr 22 | 0.134 | 81.37 | 18.6 s |
| qvbr 26 | 0.170 | 84.89 | 18.7 s |
| qvbr 30 | 0.200 | 86.75 | 18.7 s |
| qvbr 34 | 0.240 | 88.38 | 18.7 s |
| qvbr 42 | 0.310 | 91.22 | 18.7 s |
| qvbr 46 | 0.350 | 92.03 | 18.6 s |
| qvbr 50 | 0.390 | 92.77 | 18.6 s |

结论：在这类录屏上 **qvbr 全阶被 cqp 压制**——要接近 cqp 的 94.13 得把 level 拉到 50（上限），那时码率 0.39 Mbps 反而更高，耗时 4.3 倍。复核报告里"CQP 同码率通常不如 qvbr"的前提在这批素材上不成立。注意 `qvbr_quality_level` 是**越大越好**（22→81.4，50→92.8），与 QP/CRF 的直觉相反，写参数时容易搞反。实拍运动素材仍需单独测，不要据此否定 qvbr 在别的素材上的价值。

**D. CRF 阶梯（生产脚本 `Compress-Video.ps1`，120 s 切片，源 0.313 Mbps）**

| CRF | 输出 Mbps | 相对源 | VMAF | 耗时 |
|---|---:|---:|---:|---:|
| 22（live 默认） | 0.51 | **163%** | 97.02 | 44.3 s |
| 26 | 0.43 | 139% | 96.44 | 43.6 s |
| 28 | 0.40 | 128% | 95.96 | 43.4 s |

结论：这批素材已被压到 0.31 Mbps，**CRF 22–28 的重压一律变大 28–63%**，VMAF 96–97 说明它只是在忠实保留原有的压缩痕迹。要真的变小必须把 CRF 提到 30 以上（或直接不压）。V3.16.1 起视频侧有与图片侧对等的 `-MinGainPercent`（默认 **0 = 关闭**）：给出门槛后，省不到门槛的产物判 `SKIPPED_NOT_SMALLER`、不发布、源文件不动，只留 `file-skipped-low-gain` 事件；门槛关闭时仍是"照常发布 + `output-larger-than-source` 告警"。两条路都拦不住白跑的编码时间——给这类片库跑夜间批次前先 `-CRF 30` 试一批，再用门槛兜底，否则整库会膨胀。

## 10. 怎么重测（换散热、换 FFmpeg 之后照这个跑）

1. **线程矩阵**（x265，1080p 与 4K 各一轮；`-Repeat 3` 取中位数）：

```powershell
.\Invoke-Benchmark-Sweep.ps1 -InputFile D:\samples\live-1080p.mp4 -Profile live `
    -Pools 8,10,12,16 -FrameThreads 1,2,3 -SampleSeconds 120 -Repeat 3 -CooldownSeconds 60 `
    -OutputDirectory .\bench\1080p

.\Invoke-Benchmark-Sweep.ps1 -InputFile D:\samples\live-4k.mkv -Profile live `
    -Pools 8,10,12 -FrameThreads 2 -SampleSeconds 120 -Repeat 3 -CooldownSeconds 60 `
    -OutputDirectory .\bench\4k
```

测序按轮次交错（A B C，A B C），不是每组连跑——矩阵几十分钟下来机器越来越热，连跑会把漂移全算在最后一组头上。判定口径：看 `MedianMinPerHour` 最低、`SizeVsBasePct` 不为正、`MedianVMAF` 不掉（`-Vmaf` 同时打开）的那组；`FpsSpreadPct` 超过 5% 的行不能用来定默认值，那是温度和后台负载，先加 `-Repeat` 重测。若 16 组里 12/16 的中位数只差几个百分点，就留在 8/2——高载档位的风险（功耗、温度、断电感）远大于这点吞吐。

2. **AMF 与 x265 的质量对比**（同一段真实素材，同一目标段）：

```powershell
.\Invoke-Benchmark-Sweep.ps1 -InputFile D:\samples\live-1080p.mp4 -Encoder amf-hevc `
    -AmfTiers cqp,qvbr,qvbr+vbaq+pa -SampleSeconds 120 -Repeat 3 -Vmaf -OutputDirectory .\bench\amf
```

3. **FFmpeg 版本对比**（9.1 正式版 vs 当前 master，不解压覆盖现有安装）：

```powershell
.\Invoke-Benchmark-Sweep.ps1 -InputFile D:\samples\live-1080p.mp4 -Pools 8 -FrameThreads 2 `
    -SampleSeconds 120 -Repeat 3 -Vmaf -FFmpegDirectory D:\dev\ffmpeg-9.1\bin -OutputDirectory .\bench\ff91
```

4. **音频路径**：9.1 重写了 AAC。用同一批含 AAC 输出的样本各压一次，比较容器体积与 `-b:a` 实际命中率（`ffprobe -show_streams` 的 `bit_rate`）；若目标码率漂移超过 10%，再决定是否调整第 5 章之外的分档。

跑完把 `sweep-*.csv` 的中位数贴回本文第 3、4 节，并把标题上的版本号改成对应轮次。

5. **硬件解码 / GPU 缩放**（V3.19.0 新增，只在你想确认这笔账时跑）：

```powershell
# 同一段 120 秒样片，三组对照：软解、D3D11VA 零拷贝、D3D11VA + vpp_amf 缩放
.\Compress-Video.ps1 -InputPath .\bench\in -OutputPath .\bench\sw   -EstimateSampleSeconds 0 -NoProgress
.\Compress-Video.ps1 -InputPath .\bench\in -OutputPath .\bench\hw   -HardwareDecode d3d11va -EstimateSampleSeconds 0 -NoProgress
.\Compress-Video.ps1 -InputPath .\bench\in -OutputPath .\bench\hw720 -HardwareDecode d3d11va -HardwareScale -MaxHeight 720 -EstimateSampleSeconds 0 -NoProgress
```

比 CSV 的 `EncodeFPS` 与 `EncodeSeconds`。注意硬解白名单只有 h264/hevc/av1/vp9，且带 bwdif 的文件会自动退回软解（日志有 `hardware-decode-fallback`）。

## 11. 图片侧实测（16MP 手机照片，2026-12-01）

样本：3 张 Huawei 3456×4608 竖拍 JPEG（共 18.58 MB），一张人像、一张室内人物、一张"告示牌 + 二维码"。命令 `Compress-Image.ps1 -Profile photo -TargetFormat Source`，全部串行、整批 2.7 s（含启动开销）。质量用 FFmpeg `psnr` / `ssim` 对源逐像素比较；带缩放的档位先按 lanczos 把源缩到同一尺寸再比。

| 档位 | 总大小 | 占源 | PSNR（三张） | 说明 |
| --- | --- | --- | --- | --- |
| 源 | 18.58 MB | 100% | — | 7.36 / 6.44 / 4.78 MB |
| Q75 | 3.18 MB | 17.1% | 45.8 / 46.7 / 40.7 | 告示文字与二维码仍清晰可扫 |
| Q80 | 3.74 MB | 20.1% | 46.4 / 47.2 / 41.6 | |
| **Q85（默认）** | **4.60 MB** | **24.8%** | **47.0 / 47.7 / 42.6** | 留了余量，肉眼看不出差别 |
| Q88 | 5.90 MB | 31.8% | 47.6 / 48.3 / 43.6 | |
| Q92 | 9.21 MB | 49.5% | 51.3 / 51.9 / 47.9 | 近乎透明，体积只剩一半 |
| Q85 + 长边 2560 | 1.59 MB | 8.6% | 46.6 / 47.9 / 41.5（对缩放后源） | 1920×2560 |
| Q85 + 长边 1920 | 0.98 MB | 5.3% | 46.5 / 48.1 / 40.8（对缩放后源） | 1440×1920 |
| WebP Q82 | 1.85 MB | 9.9% | 46.0 / 46.7 / 43.3 | 体积约 JPEG Q85 的 40%，但文字/二维码肉眼发糊 |
| PNG（显式） | 74.3 MB | 400% | 58–62 | 16MP 照片转 PNG 必然暴涨，逐文件写 `file-output-larger-than-source` |

可操作结论：

- 体积收益与内容强相关，不要按"手机照片一律省 75%"做容量规划——高频文字照片只省 53%，人像能省 83%。
- Q85 对这个样本集偏保守；如果目标是"看图看不出来"，Q75–Q80 是更划算的区间（还能再省 20%–30% 体积）。真正需要保底的是文字类照片，那类素材建议单独目录、单独批次，必要时 Q90 以上。
- WebP 在 PSNR 上不输 JPEG，但文字边缘的观感更差；`photo` profile 默认 JPEG 是对的，只有纯人像/风景批次才值得试 WebP。
- 元数据不是估算项：真机照片重编码前后 `vipsheader -a` 的 79 个字段完全一致（Make/Model/DateTime/曝光参数/色彩），orientation 归一为 1。
- 复现方式：`Benchmark-Image-Profile.ps1 -InputPath <目录> -Quality 75,80,85,88,92 -MaxLongEdge 0,2560`，输出 CSV/JSON/Markdown 三份报告（V3.14.0 起脚本化，本节表格是同一批数据的早期手工版本）。

## 12. 自动恢复与审计（V3.8 起）

成功输出旁置 `*.ffmpeg-batch.json` 清单。断点重跑前比对源路径、源文件大小、源最后修改时间、预设、编码器、CRF、Preset、MaxHeight、x265 pools/frame-threads、FFmpeg 版本及输出字节数、编码、尺寸、pix_fmt、时长。它是低成本元数据指纹，不是内容哈希；若担心源文件在相同大小和时间戳下被替换，需要额外启用 SHA-256 源文件哈希（会增加大量 I/O）。旧版输出缺少清单时需人工核验或使用 `-Overwrite`。同一目标通过 Windows 命名 Mutex 互斥。

## 13. 硬件解码与 GPU 缩放实测（2026-12-04，V3.19.0）

`-HardwareDecode d3d11va` / `-HardwareScale` 是 V3.19.0 新增的可选路径，**默认关闭**。下面是决定"默认不开"的依据：同一段素材、背靠背交替跑，只改解码/缩放那一段。

**A. 1080p H.264 解码（20 秒样段，AMF QP24/26 编码，看整条流水线的实时倍速）**

| 解码 / 缩放 | 实时倍速 | 说明 |
|---|---:|---|
| 软解 + 无缩放（默认） | **13.3x** | 基准 |
| D3D11VA 零拷贝 → hevc_amf | 9.6x | 表面同步开销吃掉了收益 |
| 软解 + Lanczos 720p | **18.4x** | 720p 编码量小，反而更快 |
| D3D11VA + `vpp_amf` 720p | 12.6x | 全 GPU 但比 CPU 缩放慢 |

**B. 4K HEVC 10-bit 解码（15 秒样段，只解码到 null）**

| 路径 | 实时倍速 |
|---|---:|
| 软解 | **9.9x** |
| `-hwaccel d3d11va`（自动下载回内存） | 7.3x |
| `-hwaccel d3d11va -hwaccel_output_format d3d11` + 显式 `hwdownload` | 7.4x |

**C. 4K→1080p + x265 medium CRF24（5 秒样段）**

| 解码 / 缩放 | 耗时 | 结论 |
|---|---:|---|
| 软解 + Lanczos | 7.18 s | 基准 |
| D3D11VA + `hwdownload` + Lanczos | 6.92 s | 快 3.6%，在噪声范围内 |

结论：

- **在这台机器上（i5-13400F + RX 6650 XT），硬解一律更慢**：1080p H.264 慢 28%，4K HEVC 10-bit 慢 26%，只有在 x265 编码把 CPU 吃满时打平（+3.6%）。原因是软解根本没成为瓶颈，`d3d11` 表面的拷贝与同步是纯开销。
- GPU 缩放同理：`vpp_amf` 比 CPU Lanczos 慢 30%，因为瓶颈在编码器不在缩放。
- 因此默认 `off`，只有在"CPU 解码同时还要跑别的重活"或"更弱的 CPU + 4K 源"这类场景才值得手动打开。复现命令见第 10 节第 5 条。
- 两条硬约束写进了代码：`-HardwareScale` 必须配 `-HardwareDecode d3d11va`（否则启动即报错），且只对 AMF 编码生效——`scale_d3d11` 的输出不能被 `hevc_amf`/`libx265` 消费，它的 10-bit (p010) 模式在本机驱动上直接报 `Error reinitializing filters`。

## 14. 按内容类型的 VMAF 复核（2026-12-04，V3.20.0）

第 9 节的 AMF 档位表只有番剧一段。这里补两类最容易被误判的素材：课程录屏（小字、硬边缘、大片纯色）与高动态短视频。两段都截 25 秒、同一套 `hevc_amf -usage transcoding -quality balanced`，VMAF 对**同一段的源片**算（`libvmaf` `vmaf_v0.6.1`，8 线程）。

**A. 课程录屏（1838×1372@30，msmpeg4v2 源，25 秒参考 3.15 MB）**

| 配置 | 输出 | 相对源 | VMAF |
|---|---:|---:|---:|
| AMF QP 24/26（默认） | 0.82 MB | −74.0% | 96.66 |
| AMF QP 28/30 | 0.51 MB | −83.8% | 95.39 |

**B. 高动态短视频（1920×1080@50，源 6.1 Mbps，25 秒参考 22.1 MB）**

| 配置 | 输出 | 相对源 | VMAF |
|---|---:|---:|---:|
| AMF QP 24/26（默认） | 25.55 MB | +15.6% | 91.16 |
| AMF QP 28/30 | 13.77 MB | −37.7% | 85.61 |

结论：

- **录屏/文字类是最划算的一类**：默认档省 74% 体积、VMAF 仍 96.7；把 QP 提到 28/30 也只掉 1.3 分。VMAF 不衡量文字可读性，所以另外按 1:1 裁切代码区比对过——两档都能正常阅读，只是 QP28 略软。这类素材默认档可以直接用。
- **已经压狠的高动态短视频相反**：默认档输出比源还大 15.6%，VMAF 只有 91.2；要变小必须拉到 28/30，代价再掉 5.5 分（85.6）。这类素材应显式 `-Encoder x265`，或干脆不压——`-MinGainPercent 5` 会拦住"变大"，但拦不住"变小了却更难看了"，画质取舍得自己定。
- 两段的差值与第 9 节的番剧段一致：AMF 在同一画质下要多花三到四成码率，**内容类型对结果的影响远大于 QP 的微调**。

## 15. 耗时与体积预估的采样路径（2026-12-04，V3.20.0）

两处改动，都是为了把"预估"从上限变成近似值：

- **扣除每次采样的启动开销**。每个窗口都是一次独立的 ffmpeg 进程，带一次解复用探测、滤镜图与编码器初始化；窗口才几秒，这部分固定成本会直接把表观速度压低。现在用 0.2 s 与 0.4 s 两次极短探针解一条直线（截距=开销、斜率=媒体速率），结果按编码器缓存，整批只付一次。日志会写"已扣除采样启动开销 x.xxs/次"，事件里带 `sampleOverheadSeconds`。
- **按预计编码耗时而非片长决定采样点数**。原来的"采样总时长 ≤ 片长 5%"会让 8 分钟以下的片子一律单点；现在媒体预算放宽到 15%，真正的闸门是"采样成本不得超过本片预计编码耗时的一半"，用已测到的速度与开销判断，区间不够就提前收手（事件 `sampleStoppedEarly`）。5 分钟片从 1 点变成 3 点，30 秒片在极快编码器上仍会只采 1–2 点。

实测（同一台机器，默认 AMF 路径，`-MinGainPercent 0`）：

| 素材 | 时长 | 采样点 | 启动开销 | 估时 | 实际（编码+采样） | 偏差 |
|---|---:|---:|---:|---:|---:|---:|
| 番剧 1080p24 | 120 s | 3 | 0.35 s | 8 s | 9 s | +12% |
| 番剧（循环拼接）1080p24 | 300 s | 3 | 0.35 s | 17 s | 19 s | +11% |
| 番剧截取 | 30 s | 2 | 0.28 s | 2 s | 2 s | +25%（绝对值 0.4 s） |
| 同源 x265 slow CRF21 | 120 s | 3 | 0.35 s | 113 s | 155 s | +37% |

- AMF 路径的偏差从 V3.18 的 −31%～−44%（估得比实际慢）收敛到 +11%～+12%，方向也纠正了。
- **x265 slow 仍偏乐观约 35%**：6 秒窗口的线程池表现好于整片，且采样窗口未必包含最难的动作段。这一档继续按"估计值 ±40%"看待，别当承诺。
- 体积预估的方差来自内容本身，不是采样点数：同一段番剧的 6 秒窗口，最静的 0.23 MB、最动的 1.16 MB（5 倍差）。三点中位数把 120 秒素材的误差从单点可能的 5 倍收窄到 −19%～−29%，但**没有**进入 ±25% 以内。短片的体积预估仍应以 0.5–1.5 倍区间看，最终由实际收益门槛兜底。

## 16. GPU 引擎、显存与温度实测（2026-12-04，V3.21.0）

问题来自第 13 节：硬解在背靠背吞吐上更慢，但看不出 GPU 到底在做什么。用新的 `Measure-Gpu-Counters.ps1` 边压边采，就能把"慢在哪"定位到引擎。

方法：采样器独立进程读 PDH 计数器（`\GPU Engine(*)\Utilization Percentage` + `\GPU Adapter Memory(*)\Dedicated Usage`），间隔 1 s（`Get-Counter` 全通配一次约 2 s，实际不能更快），`-ProcessName ffmpeg` 只统计编码进程，桌面合成等无关实例不计入。素材是同一段 120 秒 1080p24 番剧，AMF 默认档（QP24/26，balanced），`-MinGainPercent 0`。

| 路径 | 吞吐 | 视频引擎 | 3D 引擎 | 专用显存峰值 | 输出 |
|---|---:|---:|---:|---:|---:|
| 软解 + AMF | 383.87 FPS / 16.02x | 峰值 98.31% | 12.74% | 2952 MB | 23.17 MB（−22.28%） |
| `-HardwareDecode d3d11va` | 286.47 FPS / 11.96x | 均值 97.98% / 峰值 100.18% | 0% | 3143 MB | 23.17 MB（−22.28%） |
| `d3d11va` + `-HardwareScale` 720p | 419.07 FPS / 17.49x | 均值 99.74% / 峰值 99.77% | 8.18% | 3140 MB | 14.89 MB（−50.07%） |

三条结论：

- **视频引擎在三条路径上都接近打满**（98%–100%），所以瓶颈是引擎吞吐本身，不是 CPU 供给。720p 硬件缩放比"硬解不缩放"快 46%（419 vs 286 FPS），是因为要编的像素少了一半，不是因为引擎变快。
- **软解路径多出 12.7% 的 3D 占用**：帧在 CPU 解出来后要上传成 GPU 纹理才能进 `hevc_amf`；硬解零拷贝直接给编码器，3D 归零。这也是"全卡口径不能用来判断编码负载"的直接证据——桌面合成本身就有 5–10% 的 3D。
- **显存差 190 MB 左右**（2952 → 3143 MB），来自 D3D11VA 的解码表面池，不是编码器本身。

采样器自身的代价小于 2%：同一文件同一参数，带采样 383.87 FPS、不带采样 390.11 FPS；日志里的"平均倍速"会明显更低（7–9x），因为那个数字把探测与采样 ETA 的独立进程开销算进了批次墙钟时间。

驱动的限制必须写清楚：**AMD RX 6650 XT 只暴露 `engtype_video`（编码与解码共用）与 `engtype_3d`**，没有独立的 VideoDecode/VideoEncode 计数器，所以 CSV 里 `EngineVideoDecode`/`EngineVideoEncode` 恒为 0，要看 `EngineVideo`。早期写死四类引擎的聚合会把主信号塞进 `EngineOther`，这正是改成动态引擎表的原因。温度列（Hot Spot / CPU）当时需要 `-ThermalProbeCommand` 有探针才填，本机那轮没装 HWiNFO，因此三组数据的 `ThermalC` 为空——留空而不是补 0。V3.22.0 起采样器直接读 HWiNFO 共享内存（`-ThermalSource auto`，无需探针），CSV 增 `ThermalHotspotC`/`ThermalEdgeC`/`CpuPowerW`/`GpuPowerW` 四列，在装有 HWiNFO 的机器上重跑本节命令即可补齐温度与功耗。

复现：

```powershell
.\Measure-Gpu-Counters.ps1 -DurationSeconds 600 -IntervalSeconds 3 -ProcessName ffmpeg -OutputDirectory .\gpu-samples
.\Compress-Video.ps1 -InputPath D:\samples\a.mp4 -OutputPath .\out -Encoder amf-hevc -HardwareDecode d3d11va -MinGainPercent 0
```



