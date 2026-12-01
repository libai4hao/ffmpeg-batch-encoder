# 多分辨率编码策略 — V3.14.0（竖屏短边预算沿用 V3.9）

## 默认原则

1. 用 FFprobe 自动读取编码流的实际宽高、旋转、SAR、帧率、像素格式、位深和色彩标签。
2. 默认保留源显示分辨率：不把 720p 放大，不把 4K 自动缩为 1080p。
3. 允许显式指定 `-MaxHeight 720|1080|1440|2160`；只在源显示高度超过上限时下采样，不做上采样。
4. 允许显式指定 `-MaxShortEdge 720|1080|1440|2160`（V3.9）；按旋转后显示尺寸的**短边**限制，横屏与竖屏得到同一像素预算。与 `-MaxHeight` 互斥，同时指定直接报错。
5. 不强制修改帧率；不添加 `-r` 或帧率转换滤镜。
6. 实拍、电影、MMD 是内容语义分类，必须由目录或 `-Profile` 指定，不能仅凭分辨率/FFprobe 自动猜测。
7. 8-bit SDR 4:2:0 使用 HEVC Main；10-bit SDR 4:2:0 使用 HEVC Main10；HDR/Dolby Vision 和其他色度格式保护性跳过。

## 分辨率档位

档位综合旋转后的显示长边和短边判断，属于统计分组，不代表精确垂直像素规格。这样 1440×1080 非方形像素/传统 4:3 源不会因长边只有 1440 而误判为 720p：

| Class | 显示长边 | 例子 |
|---|---:|---|
| SD_BELOW_720P | 长边<1280 且短边<720 | 854×480 |
| HD_720P_CLASS | 长边≥1280 或短边≥720 | 1280×720、1600×900 |
| FHD_1080P_CLASS | 长边≥1920 或短边≥1080 | 1920×1080、1920×800、1440×1080 |
| QHD_1440P_CLASS | 长边≥2560 或短边≥1440 | 2560×1440、2560×1080 |
| UHD_4K_PLUS_CLASS | 长边≥3840 或短边≥2160 | 3840×2160、4096×2160 |

竖屏视频按旋转后的显示尺寸分类。例如编码存储尺寸 1920×1080、旋转 90°，显示尺寸按 1080×1920 计算。

## 使用示例

```powershell
# 混合目录：720p/1080p/1440p/4K 全部保留源尺寸
.\Compress-Video.ps1 -InputPath "D:\Videos\Mixed" -OutputPath "D:\Encoded\Mixed" -Profile live -Recursive

# 仅将高于 1080 显示高度的视频缩到最高 1080；720p 不放大
.\Compress-Video.ps1 -InputPath "D:\Videos\Mixed" -OutputPath "D:\Encoded\Mixed-1080p" -Profile movie -MaxHeight 1080 -Recursive

# 仅将 4K 缩到最高 1440；720p/1080p 保持
.\Compress-Video.ps1 -InputPath "D:\Videos\Mixed" -OutputPath "D:\Encoded\Mixed-1440p" -Profile mmd -MaxHeight 1440 -Recursive

# 手机素材（横拍+竖拍混合）：按短边统一到 1080 级像素预算
.\Compress-Video.ps1 -InputPath "D:\Videos\Phone" -OutputPath "D:\Encoded\Phone-1080p" -Profile live -MaxShortEdge 1080 -Recursive

# 夜间三类目录串行执行
.\Run-NightBatch.ps1 -LiveInput "D:\Videos\Live" -MovieInput "D:\Videos\Movies" -MmdInput "D:\Videos\MMD" -OutputRoot "D:\Encoded" -Recursive -MaxHeight 0 -X265Pools 8 -X265FrameThreads 2
```

`MaxHeight=0` 默认不缩放。缩放使用 Lanczos、按显示宽高比和偶数尺寸输出，并将 SAR 规范为 1:1。遇到非标准 SAR、旋转元数据时，应使用回归样片确认播放方向和画面比例。

## 竖屏与短边预算（V3.9）

`-MaxHeight` 卡的是高度，与画面方向无关。对竖屏素材这等于卡长边：

| 源 | `-MaxHeight 1080` | `-MaxShortEdge 1080` |
|---|---|---|
| 3840×2160 横屏 | 1920×1080（2.07 MP） | 1920×1080（2.07 MP） |
| 2160×3840 竖屏 | 606×1080（0.65 MP） | 1080×1920（2.07 MP） |
| 1920×1440 4:3 | 1440×1080（1.55 MP） | 1440×1080（短边已达标，不缩放） |
| 1280×720 | 1280×720（不放大） | 1280×720（不放大） |

同一台手机横拍、竖拍的素材混在一个目录时，用 `-MaxShortEdge` 才能保证归档后像素预算一致；只关心"高度不超过 N"的历史用法继续用 `-MaxHeight`。两者互斥，同时给出会在启动时直接报错。

## 位深与色彩安全策略

| 输入 | 处理 |
|---|---|
| SDR 8-bit 4:2:0：yuv420p/yuvj420p/nv12 | x265 Main / yuv420p |
| SDR 10-bit 4:2:0：yuv420p10le/be、p010le/be | x265 Main10 / yuv420p10le |
| PQ、HLG、Dolby Vision、明确 HDR mastering/content-light side data | 跳过，需独立 HDR 工作流 |
| BT.2020 primaries + 明确 SDR transfer（如 bt709） | 按源位深编码并保留 VUI |
| BT.2020 primaries + transfer 缺失/未知/不在 SDR 白名单 | `SKIPPED_AMBIGUOUS_BT2020`，人工确认后单独处理 |
| 4:2:2、4:4:4、12-bit+、灰度或未知像素格式 | 跳过，避免静默降低色度/位深 |
| 隔行源 | 跳过，需单独制定去隔行策略 |

注意：BT.2020 primaries 本身不等于 HDR。代码在 PQ/HLG transfer、Dolby Vision 信号或 mastering/content-light HDR side data 明确时保护性跳过；明确 BT.2020 SDR 会继续处理。BT.2020 primaries 存在但 transfer 缺失/未知时，标记 `SKIPPED_AMBIGUOUS_BT2020`，避免把元数据被剥离的 HDR 误当 SDR。若 HDR 元数据缺失或被错误标记，任何仅依赖 FFprobe 的自动检测都无法保证识别全部 HDR 源，疑似 HDR 文件仍需人工确认。

## x265 线程设置

默认 `-X265Pools 8 -X265FrameThreads 2`。这是线程池配置，不是 50% CPU 占用保证。建议先保持默认，监控 CPU 温度、功耗、频率和编码 FPS；需要提高吞吐时再逐步测试 pools 10/12。夜间批次串行，不要同时启动多个 x265 任务。

## 验证约束

程序将输出分辨率与预期尺寸（考虑旋转、MaxHeight、SAR 和偶数尺寸）比较，容差 2 像素；验证输出 HEVC codec、时长、音轨/文本字幕数量，并可执行完整解码验证。色彩和主观画质仍需在目标设备上抽样检查。

## V3.10 续跑与验证口径

- 清单从 V3.10 起保存 `sourceSar`、`sourceRotation`、`sourceDisplayWidth/Height`、`sourceResolutionClass`。续跑直接复用这些显示几何，因此非方形像素或带旋转的素材第二次运行时，CSV 的 `DisplayWidth/Height` 与 `ResolutionClass` 与首次编码一致；旧清单缺字段时会重新探测源文件，而不是拿编码尺寸顶替显示尺寸。
- 清单同时保存验证等级（`structureVerified`、`fullDecodeVerified`、`decodeVerifySkipped`）。CSV 的 `ValidationLevel` 只有 `FULL_DECODE` / `STRUCTURE_ONLY` / `UNKNOWN` 三态：`-NoDecodeVerify` 产生的输出、以及 V3.10 之前没有该字段的旧清单，都不会被当作"完整解码通过"。
- 分辨率分类（`ResolutionClass`）按**显示尺寸**计算，所以 1280×720 SAR 2:1 的素材显示为 2560×720，归 `QHD_1440P_CLASS`，而不是 `HD_720P_CLASS`。

## V3.4 额外保护

- 每条视频的报告变量在文件处理前初始化，避免 StrictMode 下提前失败后 `finally` 再因未定义字段覆盖原始异常。
- 同一目标输出使用命名 Mutex 防止不同 PowerShell 实例争用同一个临时文件。
- 成功输出生成旁置 `*.ffmpeg-batch.json`，记录源路径、源文件大小/最后修改时间、预设、CRF、Preset、MaxHeight、线程数、FFmpeg 版本及输出尺寸、位深/像素格式、时长和输出大小；V3.10 起另记显示几何（SAR/旋转/显示宽高/分类）与验证等级（`structureVerified`/`fullDecodeVerified`/`decodeVerifySkipped`）。重复运行会先核对输出结构与清单，再决定是否跳过。
- BT.2020 SDR 的 primaries/transfer/matrix 通过受限白名单进入 x265 VUI，避免将 BT.2020 标签直接当作 HDR。


## V3.8 代码审查补充

- 使用 root-aware 路径归一化；如果输入根目录是 `C:\` 等磁盘根目录，必须显式指定 `-OutputPath`，以避免路径默认值落入不确定工作目录。
- 输出验证除分辨率/HEVC/pix_fmt 外，还检查 FFprobe 报告的 `Main` / `Main 10` Profile 与已知色彩标签。
- 增加 `-fps_mode passthrough`，目标是保留源帧时间戳，特别是 VFR 视频；仍需对带异常/非单调时间戳的 TS/MTS 等容器做样片验证。
- VFR 源的最终编码 FPS 优先使用 FFmpeg progress 中的实际 frame 计数除以编码耗时；平均帧率字段只作为 fallback。


## V3.8 anamorphic 缩放修正

- 下采样/方形像素规范化不再使用依赖输入 SAR 的 `scale=-2:h=...` 通用表达式；改为按显示宽高比预先计算偶数目标宽高，并使用固定 `scale=w=目标宽:h=目标高,setsar=1`。
- 修复 1440×1080 SAR 4:3 源限高 720 时可能生成 960×720（4:3）而不是正确 1280×720（16:9）的问题。


## V3.8.1 SAR 显示尺寸报告修正

对于 1440×1080、SAR 4:3 的 anamorphic 视频，编码尺寸为 1440×1080，但显示宽高比为 16:9，等效显示尺寸为 1920×1080。日志中的 `DisplayWidth/DisplayHeight` 现在记录等效显示尺寸；`Width/Height` 仍记录源文件编码尺寸。输出为方形像素时会规范化为 1920×1080；设置 `-MaxHeight 720` 时输出 1280×720。此修正只影响显示几何报告/分类，不改变 V3.8 已有的 SAR 输出编码方案。
