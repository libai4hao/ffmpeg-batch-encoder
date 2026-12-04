# 多分辨率性能与压缩率估算 — V3.16.0

> **数据龄期（先看这里）**：第 3 节的 FPS 区间来自 V3.8 那批实测，第 4 节的码率/体积区间同批；图片侧是 V3.14.0（2026-12-01）实测。2026-12 这台机器换了塔式散热、FFmpeg 也从 11-11 的 master 走到了 9.1 正式版，**视频区间已经不能当作当前机器的保证值**，只能当量级参考。第 8、9 节是本轮新增的实测与方法，第 9 节给出重测命令。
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

## 3. i5-13400F x265 Slow 速度规划

假设：SDR 4:2:0、单任务、没有复杂滤镜、源解码不成为明显瓶颈、线程池默认 8，机器散热和功耗正常。

| 源分辨率 | 实拍 CRF22 | 电影 CRF21 | MMD CRF20 |
|---|---:|---:|---:|
| 720p | 35–70 FPS | 30–60 FPS | 32–65 FPS |
| 1080p | 22–45 FPS | 18–36 FPS | 20–40 FPS |
| 1440p | 12–27 FPS | 10–22 FPS | 11–24 FPS |
| 4K/2160p | 5–12 FPS | 4–9 FPS | 5–10 FPS |

FPS 是编码处理帧率，不是实时倍速。V3.8 报告优先使用 FFmpeg 实际 frame 计数 / 编码耗时；实时倍速 = 源片段时长 / 编码耗时。举例：4K 24fps 源若实际编码为 8fps，则实时倍速约 0.33x，一小时源片约需要 180 分钟；4K 60fps 源同样 8fps，则一小时源片约需要 450 分钟。60fps 素材对总处理时间的影响远大于同分辨率 24fps 素材。

4K 速度受复杂度和解码路径影响非常大，颗粒、噪点、HDR 解码、HEVC/AV1 源解码、高帧率会使结果偏离区间。请以 `Benchmark-Profile.ps1` 的实际 FPS、RealTimeFactor 和 ProjectedMinutesPerSourceHour 为准。

## 4. 输出码率和每小时文件体积预算

下表是常见 SDR 素材的预算范围，不是 CRF 保证输出码率。按 1 Mbps 视频流约 0.45 GB/小时估算，再加音频开销（AAC 256 kbps 约 0.115 GB/小时；复制原音频时以源音轨为准）。

| 分辨率 | 实拍视频码率 | 电影视频码率 | MMD 视频码率 |
|---|---:|---:|---:|
| 720p | 0.8–2.5 Mbps | 1.0–3 Mbps | 1.2–3.5 Mbps |
| 1080p | 1.8–4.5 Mbps | 2–5 Mbps | 2.5–6 Mbps |
| 1440p | 3–7 Mbps | 3.5–8 Mbps | 4–10 Mbps |
| 4K/2160p | 6–16 Mbps | 7–18 Mbps | 8–22 Mbps |

对应的视频部分每小时体积约为：

| 分辨率 | 实拍 | 电影 | MMD |
|---|---:|---:|---:|
| 720p | 0.36–1.13 GB | 0.45–1.35 GB | 0.54–1.58 GB |
| 1080p | 0.81–2.03 GB | 0.90–2.25 GB | 1.13–2.70 GB |
| 1440p | 1.35–3.15 GB | 1.58–3.60 GB | 1.80–4.50 GB |
| 4K/2160p | 2.70–7.20 GB | 3.15–8.10 GB | 3.60–9.90 GB |

对电影颗粒、实拍低照度噪点、MMD 粒子/毛发/透明特效，实际码率可高于表格。动画/纯色画面可能明显低于表格。

## 5. 压缩比的正确计算

压缩比按文件体积：`源文件字节数 / 输出文件字节数`。缩减率：`(1 - 输出字节数/源文件字节数) × 100%`。它包含音频、字幕及 MP4 容器的影响。只有 ffprobe 返回可信的源视频流码率时，才适合比较视频流码率压缩比；源码率缺失或使用容器总码率回退时，不要将其当成视频流码率。

按分辨率给固定压缩比是不可靠的。源视频如果本来就是低码率 HEVC、AV1，重新编码可能几乎不省空间甚至变大。建议先用 Benchmark 测样片，并根据输出文件真实大小校准。

## 6. 像素格式与 HDR 安全策略

- 8-bit SDR 4:2:0（`yuv420p` / `yuvj420p`）：输出 HEVC Main 8-bit。
- 10-bit SDR 4:2:0（`yuv420p10le`）：输出 HEVC Main10 10-bit，不再因位深高而自动跳过。
- 4:2:2、4:4:4、12-bit/更高及未知像素格式：保护性跳过，避免隐式色度/位深转换。
- PQ、HLG、Dolby Vision 和明确 HDR mastering/content-light side data：保护性跳过。BT.2020 primaries 单独出现不等于 HDR；显式 SDR transfer（如 bt709）的 BT.2020 SDR 可以压制，且 x265 VUI 会保留已知色彩标签。BT.2020 transfer 缺失或未知时记为 `SKIPPED_AMBIGUOUS_BT2020`。若 HDR 元数据缺失、primaries 也被剥离，自动识别仍有盲区。
- 隔行素材保护性跳过；需要另外决定是否去隔行。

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

## 9. 怎么重测（换散热、换 FFmpeg 之后照这个跑）

1. **线程矩阵**（x265，1080p 与 4K 各一轮；`-Repeat 3` 取中位数）：

```powershell
.\Invoke-Benchmark-Sweep.ps1 -InputFile D:\samples\live-1080p.mp4 -Profile live `
    -Pools 8,10,12,16 -FrameThreads 1,2,3 -SampleSeconds 120 -Repeat 3 `
    -OutputDirectory .\bench\1080p

.\Invoke-Benchmark-Sweep.ps1 -InputFile D:\samples\live-4k.mkv -Profile live `
    -Pools 8,10,12 -FrameThreads 2 -SampleSeconds 120 -Repeat 3 `
    -OutputDirectory .\bench\4k
```

判定口径：取 `MedianMinPerHour` 最低且 `MedianVMAF` 不掉的那组（VMAF 用 `-Vmaf` 同时打开）。若 16 组里 12/16 的中位数只差几个百分点，就留在 8/2——高载档位的风险（功耗、温度、断电感）远大于这点吞吐。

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

跑完把 `sweep-*.csv` 的中位数贴回本文第 3、4 节，替换 V3.8 的旧区间，并把标题上的版本号改成对应轮次。

## 10. 图片侧实测（16MP 手机照片，2026-12-01）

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

## 11. 自动恢复与审计（V3.8 起）

成功输出旁置 `*.ffmpeg-batch.json` 清单。断点重跑前比对源路径、源文件大小、源最后修改时间、预设、编码器、CRF、Preset、MaxHeight、x265 pools/frame-threads、FFmpeg 版本及输出字节数、编码、尺寸、pix_fmt、时长。它是低成本元数据指纹，不是内容哈希；若担心源文件在相同大小和时间戳下被替换，需要额外启用 SHA-256 源文件哈希（会增加大量 I/O）。旧版输出缺少清单时需人工核验或使用 `-Overwrite`。同一目标通过 Windows 命名 Mutex 互斥。
