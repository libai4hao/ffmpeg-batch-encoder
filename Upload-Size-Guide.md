# 上传音源压缩指南 —— 给音频一个字节天花板

面向"某处只收 ≤ N MB 的文件"的场景（网盘、IM 附件、文档上传、第三方接口）。给一个上限，剩下的交给算术：能塞进一个文件就只降码率不切片，塞不进才按时间等分。

对应脚本：`Compress-AudioForUpload.ps1`（`#Requires -Version 5.1`，5.1 与 7 均实跑通过）。回归：`Test-Upload-Fit.ps1`（36 项断言）。

## 1. 它和另外两个工具的分工

| 工具 | 目标 | 输出 | 何时用 |
|---|---|---|---|
| `Compress-AudioForUpload.ps1` | 单文件 ≤ N MB | `<base>.upload<码率>k.mp3`，必要时 `<base>.upload<码率>k.pNN.mp3` | 有上传/传输体积上限 |
| `Compress-Audio.ps1`（本仓） | 质量预设：无损归档 / 便携 / 紧凑 | `.archive.flac` / `.portable.m4a` / `.compact.opus` | 长期归档或换便携格式，管"格式与质量"不管"体积" |
| `录音转纪要/01_归一化.ps1`（另一仓） | ASR 输入 | 16k 单声道 mp3 + 20 分钟分片 | 转写前归一化，切片由 ASR 需要决定 |

三者互不替代：`Compress-Audio.ps1` 明确拒绝"有损→有损"（`SKIPPED_ALREADY_LOSSY`），而本脚本的全部工作就是有损→有损，所以它是独立脚本而不是新预设。ASR 那条链路的 16k 归一化也不管体积，只按 ASR 的时长限制切。

## 2. 快速用法

```powershell
# 最常用：整个录音目录压到单文件 250MB 以下，产物落 <输入根>\压缩
.\Compress-AudioForUpload.ps1 -InputPath 'D:\Audio\Recordings'

# 先看打算怎么做，不产出（零文件：不建目录、不写报表）
.\Compress-AudioForUpload.ps1 -InputPath 'D:\Audio\Recordings' -WhatIf

# 上限更狠、码率更低
.\Compress-AudioForUpload.ps1 -InputPath 'D:\Audio\Recordings' -MaxSizeMB 100 -BitrateKbps 48 -MinBitrateKbps 24

# 只想要 64k 单声道，不许切片：塞不下就判 FAILED，让人来决策
.\Compress-AudioForUpload.ps1 -InputPath 'D:\Audio\Recordings' -SplitMode never -ExitWithCode
```

## 3. 判据：从字节反推码率

```
可用字节 = MaxSizeMB × 1MB × SizeSafetyRatio        # 默认 0.97，给容器开销与码率抖动留余量
需要码率 = 可用字节 × 8 ÷ 解码时长 ÷ 1000           # kbps
```

然后分三种情况：

1. **需要码率 ≥ `-BitrateKbps`（默认 64）** → 用 64k，一个文件，不为了凑数而降码率。
2. **`-MinBitrateKbps` ≤ 需要码率 < `-BitrateKbps`** → 用需要码率，向下对齐到 MP3 合法档位（8/16/24/32/40/48/56/64/80/96/112/128/160/192/224/256/320）。
3. **需要码率 < `-MinBitrateKbps`（默认 32）** → 压到 32k 也塞不下，按时间等分成 `ceil(32k 下的总字节 ÷ 可用字节)` 片。

真正的分水岭在 32k：250MB 大约对应 **17.4 小时**的录音；64k 对应 **8.7 小时**。所以日常的 1~7 小时会议录音永远落在情况 1，不会走到切片。

片长会向上取整并保证 `片数 × 片长 > 时长`：segment muxer 在 `pts ≥ k × 片长` 处下刀，只要 `片数 × 片长` 略小于时长，末尾就会多出一个只有一帧的尾片（实测 90.024 s 切两片时，45.01 出三片、45.02 才是两片，这个坑在 `Test-Upload-Fit.ps1` 里钉住了）。

## 4. 为什么用"解码时长"而不是容器时长

`ffprobe` 报的 `format.duration` 对 CBR MP3 是按码率估的。录音文件里常有中插的 ID3 标签块（手机录音 App 分段写入时常见），标签占掉的字节被算成音频，时长就虚高：

| 文件 | 容器估算时长 | 实际解码时长 | 虚高 |
|---|---|---|---|
| 工作会议纪要140.mp3 | 03:43:46（13426 s） | 13404.09 s | 21.9 s |

两个后果都能踩到：

- 拿容器时长反推码率 → 少算 21.9 s 的音频，白压一档；
- 拿容器时长当校验基准 → 正常产物被判成"丢了 22 秒"。

所以脚本对源和产物都走 `ffmpeg -f null -` 全解码取最后一个 `time=`，只比解码时长。代价是每个文件多一次全解码：实测约 **900x 实时**，6.7 小时的录音约 27 秒，本质上是"顺手做了完整性检查"。

同一件事还有第二面：源里有损坏帧时 ffmpeg 只打 `Header missing` 警告、**退出码仍是 0**。用 stderr 关键字判成败，两头都不准（有时误报，有时漏报），只能靠时长对账。

## 5. 实测数据

三条真实录音（320kbps 立体声 → 64kbps 单声道 24kHz）：

| 源 | 原始 | 压缩后 | 比例 | 时长 | 耗时 |
|---|---|---|---|---|---|
| 111111录音 1.mp3 | 920.25 MB | 184.05 MB | -80.0% | 6h42m | 约 70 s |
| 标准录音 1.mp3 | 614.85 MB | 122.97 MB | -80.0% | 4h28m | 约 46 s |
| 工作会议纪要140.mp3 | 512.16 MB | 102.27 MB | -80.0% | 3h43m | 约 38 s |
| 合计 | 2047.26 MB | 409.29 MB | -80.0% | 14h53m | 约 2.5 min |

三条的源解码时长与产物解码时长逐条比对：差 0.00 / -0.05 / 0.00 秒。

对同一个目录（25 个文件、25 条录音、约 7 GB）跑 `-WhatIf`：10 个超过 250MB 需要处理，15 个本来就在限内（`SKIPPED_WITHIN_LIMIT`），全部按 64k 单文件规划，无一需要切片。

编码速度约 **250~300x 实时**（单核 libmp3lame 64k 单声道），CPU 占用低，可与其它任务并行。

## 6. 参数

| 参数 | 默认 | 说明 |
|---|---|---|
| `-InputPath` | 必填 | 单个文件或目录（递归） |
| `-OutputPath` | `<输入根>\压缩` | 产物目录；该目录自动排除在扫描外 |
| `-MaxSizeMB` | 250 | 单文件体积上限 |
| `-BitrateKbps` | 64 | 码率上限；体积允许时不会超过它 |
| `-MinBitrateKbps` | 32 | 码率下限；压到它还超限才切片 |
| `-SampleRate` | 24000 | 输出采样率 |
| `-Channels` | 1 | 输出声道数（1 或 2） |
| `-SplitMode` | auto | auto = 必要时切片；never = 拒绝切片，判 FAILED |
| `-SizeSafetyRatio` | 0.97 | 体积预算折扣 |
| `-Force` | 关 | 重编码已有产物 |
| `-NoVerify` | 关 | 跳过解码时长核验（不推荐） |
| `-VerifyToleranceSeconds` | 1.0 | 时长容差，切片时每多一片加 0.5 s |
| `-WhatIf` | 关 | 只规划，零产物 |
| `-ExitWithCode` | 关 | 有 FAILED 时退出码 1 |
| `-LogDir` | `%LOCALAPPDATA%\FFmpegBatchEncoder\logs\upload`（V3.25.15 起；显式给出则原样使用） | 报表目录 |
| `-FFmpegPath` / `-FFprobePath` | PATH | 显式指定可执行文件 |
| `-TimeoutSeconds` | 120 | 单次 ffmpeg/ffprobe 超时（V3.29.30 起默认 120；显式给 0 才不超时） |

## 7. 状态与退出码

| 状态 | 含义 | 需要人工介入 |
|---|---|---|
| `COMPLETED` | 已发布（单文件或 N 片） | 否 |
| `PLANNED` | `-WhatIf` 计划行 | 否 |
| `SKIPPED_WITHIN_LIMIT` | 源本来就没超上限 | 否 |
| `SKIPPED_EXISTS` | 产物已存在（`-Force` 重编码） | 否 |
| `FAILED` | 探测/编码/校验/源变化失败 | 是 |

退出码：默认恒为 0（便于被其它脚本调用）；加 `-ExitWithCode` 后，有 `FAILED` 则 1。

## 8. 排查表

| 现象 | 原因 | 处置 |
|---|---|---|
| 全部 `SKIPPED_WITHIN_LIMIT` | 源本来就不超上限 | 正常，无需处理 |
| `ffmpeg 退出码 0，产物 2/3 片` | segment 片长取整不足，多出尾片 | 已由"片长向上取整"修正；若复现，报 `-WhatIf` 里的片长与片数 |
| `时长不符：源 X s，产物 Y s` | 源有整段损坏，或编码被截断 | 先 `ffmpeg -f null -` 看源能否完整解码；确认后可 `-NoVerify` 放行但要人工抽查 |
| `解码不出时长` | 源整体损坏或不是音频 | 换源或转封装后重试 |
| `编码期间源文件已变化` | 录音还在写入 | 等写完后重跑 |
| 产物比预期大 | 源已是低码率但文件长 | 调低 `-MinBitrateKbps` 或 `-MaxSizeMB` |
| 产物目录被反复扫描 | 自定义 `-OutputPath` 不在输入目录下 | 正常行为；扫描只排除当前 `-OutputPath` |

## 9. 已知限制

- **MP3 档位粒度粗**：40k 与 48k 之间没有档，反推码率会被向下对齐一档，实际产物可能比上限小 5%~15%。要更贴边就换 Opus，本脚本不做。
- **多音轨只取第一条**（`-map 0:a:0`）：MP3 是单音轨容器，双声道会议录音请用 `-Channels 2`。V3.29.30 起不再静默——控制台打印 `WARN 多音轨：源有 N 条音轨，只压首条 0:a:0`，该行 `Reason` 也带上同样的说明。
- **切片是帧边界下刀**：各片时长会有几十毫秒误差，累加与源一致（`Test-Upload-Fit.ps1` 允许 2 s 余量）；片间不重置时间戳以外的元信息，播放器按文件名顺序播放即可。
- **`-WhatIf` 也会全解码**：因为规划需要真实解码时长。目录很大时计划模式不比真跑快多少，这是有意的取舍。
- **不做视频**：只处理音频流；视频文件走 `Compress-Video.ps1`。
- **不做去噪/增益**：纯转码，不做语音增强，这属于 `录音转纪要` 的归一化职责。

## 10. 复现

```powershell
# 1. 规划
.\Compress-AudioForUpload.ps1 -InputPath 'D:\Audio\Recordings' -WhatIf

# 2. 执行（产物 D:\Audio\Recordings\压缩\*.upload64k.mp3；报表默认在 %LOCALAPPDATA%\FFmpegBatchEncoder\logs\upload\upload-*.csv）
.\Compress-AudioForUpload.ps1 -InputPath 'D:\Audio\Recordings' -ExitWithCode

# 3. 逐个核对大小与时长
Get-ChildItem 'D:\Audio\Recordings\压缩' -Filter '*.upload*.mp3' | ForEach-Object {
    $d = & ffprobe -v error -show_entries format=duration -of csv=p=0 $_.FullName
    '{0}  {1} MB  {2:N1} 分钟' -f $_.Name, [math]::Round($_.Length / 1MB, 2), ([double]$d / 60)
}

# 4. 回归
.\Test-Upload-Fit.ps1
```
