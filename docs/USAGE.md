# 使用文档

完整设计、估时逻辑、输出安全边界、已知限制与回归矩阵见 [V3.17.0 完整改造方案](./V3.17-OPTIMIZATION-PLAN.md)。

这份文档只讲**怎么用**：什么素材该给什么参数、跑完去哪看结果、出问题先查哪里。设计取舍、实现细节、参数全表和已知限制在 `README.md`；函数与流程定位在 `docs/CODE-MAP.md`；实测数字在 `docs/IMAGE-QUALITY-BENCHMARK.md` 和 `Performance-Estimates.md`。

两条流水线互不依赖：视频走 FFmpeg + x265，图片走 libvips。可以只装其中一个，脚本会各自报缺什么。

## 一、先确认环境

```powershell
# 视频侧：ffmpeg/ffprobe 必须在 PATH 里（脚本从 PATH 找，不接路径参数）
.\Test-Environment.ps1
.\Test-Environment.ps1 -Sample "D:\Videos\sample.mp4"   # 顺带用一个样片走一遍真实编码

# 图片侧：libvips 8.18.8，vips.exe 与 vipsheader.exe 必须同目录
.\Test-Image-Environment.ps1 -VipsPath "C:\vips\bin"
```

两个脚本都返回退出码 `0` 表示这台机器能跑，`1` 会逐条说明哪项不符。常见坑：`vipsheader.exe` 从别的版本目录借来用会被拒绝；libvips 构建缺 ImageMagick 时 BMP 读不了（`magickload` 失败），缺 `libde265` 时 HEIC 直接 `SKIPPED_UNSUPPORTED_FORMAT`。

`-VipsPath` 可以给 `bin` 目录，也可以直接给 `vips.exe`；不给时按 `VIPS_HOME` → `PATH` 找。**vips 不在 PATH 时，每条图片命令都得带 `-VipsPath`（连 `-WhatIf` 也要，参数校验发生在扫描之前）**，建议先设一次环境变量省掉重复：

```powershell
$env:VIPS_HOME = "C:\vips"     # 脚本会去找 <VIPS_HOME>\bin\vips.exe
[Environment]::SetEnvironmentVariable("VIPS_HOME", "C:\vips", "User")   # 永久
```

V3.21.0 起把 libvips 的 `bin` 目录写进了用户 PATH（原 PATH 已备份），新开的终端不用再带 `-VipsPath`，上面的 `VIPS_HOME` 只是给别人机器或换安装位置时用。

## 二、视频：先干跑，再开跑

```powershell
# 1. 干跑：只输出格式/编码器路由决策，不编码、不建媒体临时文件、不写清单
.\Compress-Video.ps1 -InputPath "D:\Videos\2026" -OutputPath "D:\Encoded\2026" -Profile live -Recursive -Plan

# 2. 正式跑：默认 auto（SDR 8-bit 走 AMF，10-bit 走 x265），编码前输出 ETA
.\Compress-Video.ps1 -InputPath "D:\Videos\2026" -OutputPath "D:\Encoded\2026" -Profile live -Recursive

# 3. 可选：输出到源目录，产物放在每个源文件旁边（源文件不会覆盖，产物另起名）
.\Compress-Video.ps1 -InputPath "D:\Videos\2026" -OutputMode source -Profile live -Recursive
```

`-Plan` 会给每个文件一行 `PLANNED`，`SkipReason` 是 `ENCODE_WITH_SCALE`（要缩放）或 `ENCODE_AS_IS`（保持原尺寸），事件流里 `plan-decision` 记着输出尺寸、分辨率类别、缩放表达式、音轨/字幕数。它不启动 FFmpeg，因此不会生成性能 ETA。正式运行默认先做短样本试编码，再输出预计编码耗时、预估体积、缩减比例、批次预计完成时间；真实进度会持续修正这些估算。默认取 3 个窗口（10%/50%/90%）算体积中位数，避免片头标题卡或动作戏单独决定整部片的预估；媒体预算按片长 15% 封顶，采样成本超过本片预计编码耗时一半就提前收手，因此 5 分钟片也有 3 点、极短片仍只 1–2 点。`-EstimateSamplePoints 1` 可强制单点，`-EstimateSampleSeconds 0` 完全关闭。

三个 profile 决定 CRF、preset 与调优项，**不用自己填 CRF**：

| Profile | 用来跑什么 |
| --- | --- |
| `live`（默认） | 实拍、录屏、日常素材 |
| `movie` | 电影感素材，追求保留颗粒与暗部 |
| `mmd` | MMD、动画、高对比线条 |

要临时压过 profile，用 `-CRF`、`-Preset`（默认 `slow`）；长期改要同时改三处并跑 `Test-Profile-Consistency.ps1`，否则会不一致。

### 分辨率怎么定

默认**保留源尺寸**（`-MaxHeight 0`、`-MaxShortEdge 0`），不做任何缩放。两种收敛方式二选一：

```powershell
# 按高度封顶，只缩不放（常见："统一到 1080p"）
.\Compress-Video.ps1 -InputPath "D:\Videos" -OutputPath "D:\Encoded" -MaxHeight 1080 -Recursive

# 按短边给像素预算，手机竖拍/横拍混在一起时更公平（推荐）
.\Compress-Video.ps1 -InputPath "D:\Videos" -OutputPath "D:\Encoded" -MaxShortEdge 1080 -Recursive
```

两个都写会同时生效（先按高度封顶再按短边收），一般不要同时给。可选值只有 `0/720/1080/1440/2160`，写别的值启动就报错。

### 输出放在源目录

外部输出仍是默认方式。需要同目录输出时使用 `-OutputMode source`，不要再传 `-OutputPath`：

```powershell
.\Compress-Video.ps1 -InputPath "D:\Videos\Movies" -OutputMode source -Profile movie -Recursive
```

例如 `film.mp4` 输出为 `film.hevc.mp4`，源文件保持不变；旁边的 `.ffmpeg-batch.json` 清单用于续跑识别；CSV/JSONL/日志默认落在 `%LOCALAPPDATA%\FFmpegBatchEncoder\logs\video\<runId>`（V3.25.15 起，输出目录不再有 `_logs`）。递归扫描会自动排除 `.hevc.mp4` 产物和残留 partial/estimate 临时文件。若源文件本身就叫 `name.hevc.mp4`，默认会按生成产物规则排除，可显式加 `-IncludeHevcNamedSources`。

`-MinGainPercent` 默认 5：实际输出至少小 5% 才会发布。旧行为可显式 `-MinGainPercent 0`。`-SkipIfEstimatedGainBelowThreshold` 可按短样本预测提前跳过低收益素材，但电影片头可能不代表正片，因此默认关闭。

### 夜间顺序批次

把每晚要跑的几条任务写进 `night-batch.json`，一次性顺序跑完：

```powershell
Copy-Item .\night-batch.example.json .\night-batch.json
notepad .\night-batch.json          # 改 outputRoot 与 jobs 里的 input/profile
.\Run-NightBatch.ps1                # 读同目录 night-batch.json
.\Run-NightBatch.ps1 -ConfigPath "D:\Profiles\my-night.json"
```

优先级是**显式参数 > 默认配置文件**：给了 `-LiveInput`/`-MovieInput`/`-MmdInput` 就用参数，没给才读 JSON，避免旧的启动脚本被静默忽略。跑批期间会申请系统防休眠（`keep-awake-on`），结束或中断都会释放（`keep-awake-off`）；系统拒绝时记 `keep-awake-failed` 并继续跑。

源目录输出模式：

```powershell
.\Run-NightBatch.ps1 -OutputMode source -Encoder auto -MinGainPercent 5 -EstimateSampleSeconds 8
```

此模式忽略配置文件中的 `outputRoot`，并要求删除 `jobs[]` 中每项的 `output` 字段；输出直接写到源目录，文件名为 `*.hevc.mp4`，不会覆盖源文件。

## 三、图片：按内容选档

```powershell
# 实拍照片
.\Compress-Image.ps1 -InputPath "D:\Photos\2026-11" -OutputPath "D:\Archive\2026-11" -Profile photo

# 截图 / UI / 线稿
.\Compress-Image.ps1 -InputPath "D:\Shots" -OutputPath "D:\Archive\Shots" -Profile graphics -Recursive

# 只看清单，不动文件（控制台逐条打印 PLANNED，不写任何日志或产物）
.\Compress-Image.ps1 -InputPath "D:\Photos" -OutputPath "D:\Out" -WhatIf
```

`image-profiles.json` 是唯一运行时真值，改完立即生效（脚本里没有第二份副本）：

| 档位 | JPEG | PNG | WebP | 适用 |
| --- | --- | --- | --- | --- |
| `photo` | Q85 重编码 | compression 6 | Q82 + effort 4 | 照片、实拍，追求体积 |
| `graphics` | 直通不重编码 | compression 9 | lossless + effort 6 | 截图、线稿、UI，避免色带与文字糊边 |

**格式比质量档更关键**（2026-12-01 四类素材实测，详见 `IMAGE-QUALITY-BENCHMARK.md`）：

| 内容 | 建议 | 依据 |
| --- | --- | --- |
| 实拍照片 | `photo`；想更小加 `-TargetFormat WebP` | Q85 −56.5% / 44.6 dB；WebP Q82 体积只有 JPEG Q85 的 36%，PSNR 差 0.75 dB |
| 截图、UI、线稿、带文字海报 | `graphics`（PNG） | 截图转 JPEG **体积反而涨 51–118%**；PNG 无损且 −66%，WebP Q82 只剩 5.7 KB |
| 带透明的图 | `graphics` 保 PNG，或 `photo` + WebP | WebP 保 alpha、−58%、PSNR 53 dB |
| 高噪点夜景 | 提高 `-Quality`（Q90 以上）或干脆不压 | JPEG Q85 只省 68% 且 PSNR 掉到 29 dB，PNG 只省 15% |

工具**不会自动判断内容**：判错就是静默用错档，所以保持两档由你选。

常用组合：

```powershell
# 统一转 WebP，长边压到 1920（只缩不放）
.\Compress-Image.ps1 -InputPath "D:\Photos" -OutputPath "D:\Out" -TargetFormat WebP -MaxLongEdge 1920

# 透明源转 JPEG：必须给底色，不给启动就报错
.\Compress-Image.ps1 -InputPath "D:\Icons" -OutputPath "D:\Out" -TargetFormat JPEG -AlphaBackground "255 255 255"

# 多个来源一次跑，-InputName 决定各自的输出子目录
.\Compress-Image.ps1 -InputPath "D:\A\2026","D:\B\2026" -InputName "albumA","albumB" -OutputPath "D:\Out"

# 归档体检：对本次复用的每个产物重做完整解码
.\Compress-Image.ps1 -InputPath "D:\Archive" -OutputPath "D:\Archive" -VerifyExistingDecode

# 归档前查源文件是否被截断
.\Compress-Image.ps1 -InputPath "D:\Photos" -OutputPath "D:\Out" -RequireCompleteFile
```

`-Quality` 只覆盖 JPEG/WebP 的 Q（`0` = 用 profile 值），PNG 没有 Q 只有 `compression`。`graphics` 的 JPEG 直通只在"完全不用动像素"时生效，一旦要摆正、缩放或合成透明区就会正常重编码（此时默认 Q92）。

### 并发

默认严格串行。要提速才加 `-MaxWorkers N`，起的是**独立 pwsh worker 进程**：

```powershell
.\Compress-Image.ps1 -InputPath "D:\Photos\2026-11" -OutputPath "D:\Archive\2026-11" -MaxWorkers 4
```

实际生效数会被三层上限削减，日志里写明原因：CPU `min(8, 逻辑核-1)`、内存（只许吃空闲物理内存的 45%）、待处理张数。WebP 的内存表现和 JPEG 同一量级（实测 15.9 MP 单进程 136 MB，4 并发合计 414 MB），但**耗时是 JPEG 的 2.6 倍**——并发收益主要来自这里。

## 四、跑完看什么

两条流水线的日志同名同构，只是图片侧多一个 `-image-` 标记；V3.25.15 起默认落在用户级日志根 `%LOCALAPPDATA%\FFmpegBatchEncoder\logs\<video|image|audio>\<runId>`，输出目录里不再生成 `_logs`：

```text
batch[-image]-<runId>.log      文本日志（人看的）
events[-image]-<runId>.jsonl   事件流（机器看的，含每次决策）
report[-image]-<runId>.csv     逐文件结果，边跑边写
summary[-image]-<runId>.json   批次汇总
vips-<runId>\...               libvips 原生输出（仅图片侧）
```

优先看 CSV 和 summary，别去读事件流。控制台上以 `◆` 开头的是关键行（本批任务、编码策略、保护策略、扫描结果、每文件的编码器选择/预估/结果/跳过原因、本批净值、批次结束、产物位置）；其余是过程细节。颜色只在交互式终端出现，重定向或 `-NoColor` 时是纯文本，日志/CSV/JSONL 永远不含转义序列；JSONL 里对应事件带 `"key": true`，可以单独筛。

```powershell
# 只要关键事件：编码器路由、预估、收益门槛、跳过原因、批次净值
Get-Content "$env:LOCALAPPDATA\FFmpegBatchEncoder\logs\video\*\events-*.jsonl" | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object key
```

常用检索：

```powershell
.\Search-Logs.ps1 -Root "D:\Encoded" -FailuresOnly -RecordType Report     # 只看真正失败的
.\Search-Logs.ps1 -Root "D:\Encoded" -Status SUCCESS -Profile movie -Last 50
.\Search-Logs.ps1 -Root "D:\Encoded" -MediaType image -Status SKIPPED_NOT_SMALLER
.\Search-Logs.ps1 -Root "D:\Encoded" -MediaType image -FailuresOnly        # 图片侧要动手的
.\Search-Logs.ps1 -Root "D:\Encoded" -Since (Get-Date).AddDays(-1) -Last 0
.\Search-Logs.ps1 -Root "D:\Encoded" -Keyword "moov atom" -IncludeFFmpegLogs
```

### 状态含义（决定要不要动手）

| 状态 | 含义 | 要不要管 |
| --- | --- | --- |
| `SUCCESS` | 已产出并验证 | 不用 |
| `FAILED` | 处理失败，原因在 CSV 的 `Reason` | 要 |
| `ABORTED` | 被 Ctrl+C 中断，本次不算失败；`.partial` 已清理 | 重跑即可 |
| `PLANNED` | 干跑/`-WhatIf` 的预览，没动文件 | 不用 |
| `SKIPPED_EXISTS` | 清单、源指纹、策略、产物全都对得上，复用 | 不用 |
| `SKIPPED_UNTRACKED_EXISTING` | 目标文件存在但没有清单 | 要（除非确定是自己手动放的）。源目录输出下 `-Overwrite` 也不覆盖（可能是同名真源）；两条出路：删掉这一个产物后重跑，或显式 `-ReplaceUntracked` 让本工具替换它 |
| `SKIPPED_STALE_EXISTING` | 源变了，或 profile/质量/格式/工具版本变了 | 要（`-Overwrite` 重压） |
| `SKIPPED_INVALID_EXISTING` | 既有产物结构或解码校验不过 | 要 |
| `SKIPPED_LOCKED` | 另一个实例正占着同一个输出根 | 等它跑完 |
| `SKIPPED_NOT_MEDIA`（视频） | 扩展名像视频但 ffprobe 说不是媒体 | 不用，说明目录里有杂文件 |
| `SKIPPED_HDR` / `SKIPPED_AMBIGUOUS_BT2020` / `SKIPPED_UNSUPPORTED_FORMAT` / `SKIPPED_AMF_10BIT` / `SKIPPED_EXISTING_HEVC` | 策略性跳过，各有明确原因（HDR10 已改为直通，这里的 HDR 只剩 Dolby Vision / HLG / 无 PQ transfer 的侧数据） | 不用，除非你想改策略 |
| `SKIPPED_INTERLACED` | 仅 `-InterlacePolicy skip` 时跳过；默认 `auto` 对已声明或 idet 判出的隔行场序使用 bwdif | 使用 skip 时才需要处理 |
| `SKIPPED_NOT_SMALLER`（视频/图片） | 视频默认实测收益低于 5%、图片未达到自身收益策略；产物未发布，源文件保留 | 不用；调整质量策略后可重试 |
| `SKIPPED_ESTIMATED_LOW_GAIN`（视频） | 显式开启预估收益提前跳过，片头样本预测低于门槛 | 检查样本偏差；默认不启用 |

| `SKIPPED_ANIMATED_OR_MULTIPAGE` / `SKIPPED_FORMAT_MISMATCH` / `SKIPPED_UNSUPPORTED_FORMAT` / `SKIPPED_POLICY_PASSTHROUGH`（图片） | 动图/多页、魔数与扩展名不符、格式不支持、直通 | 不用 |

两条流水线判定一致：三种 "EXISTING"（`UNTRACKED` / `STALE` / `INVALID`）加 `FAILED` 算"需要处理"，退出码给 `1`。`SKIPPED_*` 里那些策略性跳过（HDR、隔行、动图、格式不支持等）都算正常。

## 五、中断与续跑

- **视频**：Ctrl+C 时当前文件记 `ABORTED`、`.partial` 被清掉、补写一份带 `aborted: true` 的 summary，退出码 `1`，不留残进程。下次直接重跑，已完成的会走 `SKIPPED_EXISTS`。
- **图片**：父进程被中断时 worker 会发现父 PID 消失自行退出，不留孤儿；崩溃或被杀那片文件按 `FAILED` 记账，原因指向 `worker-image-<runId>-w<i>.console.log`。
- **续跑判定靠清单**：每个产物旁有 `<产物名>.ffmpeg-batch.json`（视频）或 `.image-batch.json`（图片），记源指纹、策略签名、产物结构、验证等级、工具版本。源 mtime 变了但 SHA-256 没变（复制、touch、同步工具）仍判复用，不会白压。
- **要重压**：加 `-Overwrite`（无条件），或改 profile/质量/格式（策略签名变了自动判 stale）。

## 六、退出码与计划任务

| 退出码 | 视频 | 图片 |
| --- | --- | --- |
| `0` | 无失败、无"需处理" | 同 |
| `1` | 有 `FAILED` 或需处理输出 | 有 `FAILED` 或三种 "EXISTING" |
| `2` | 没找到输入视频 | 没找到输入图片 |

默认只写 `$global:FFmpegBatchExitCode` / `$global:ImageBatchExitCode`，便于在同一会话里串多个批次；要让调用进程拿到真实退出码，加 `-ExitWithCode`。启动期错误（参数、依赖、路径）表现为抛异常，不会走到 `2`。

计划任务里建议加 `-NoProgress`（关掉交互式进度条，结构化日志仍每 30 秒记进度），并把 `-StallTimeoutSeconds` 放宽到慢盘能接受的值。

```powershell
$action  = New-ScheduledTaskAction -Execute "pwsh.exe" `
           -Argument '-NoProfile -File "D:\Tools\fbe\Run-NightBatch.ps1"'
$trigger = New-ScheduledTaskTrigger -Daily -At 1:00am
Register-ScheduledTask -TaskName "fbe-night" -Action $action -Trigger $trigger -RunLevel Highest
```

## 七、排错速查

先分清三类：**没进批次**（导入就被拒，引擎没起）/ **跳过**（跑了但主动不发布，源文件原样）/ **失败**（真出错）。区分方法和逐层定位顺序见 `docs/TROUBLESHOOTING.md`。

| 症状 | 先查 | 处置 |
| --- | --- | --- |
| 整批 0 个候选 | 输入根是否写对、是否需要 `-Recursive`、扩展名是否在白名单 | 干跑一次看扫描结果 |
| 视频全跳过 | CSV 的 `SkipReason`：HDR、隔行、10bit+AMF 都会整类跳过 | 换 `-Encoder x265` 或接受跳过 |
| 视频被判跳过且原因含 `GAIN_BELOW_THRESHOLD` | `retries=` 与跳过行里的体积变化：是"压完更大"还是"只省一点" | 默认已自动更激进重试 2 次（`-LowGainRetries`）；仍不达标属正常结论，想更省画质改 profile/QP，想关重试用 `-LowGainRetries 0` |
| 图片整批 `SKIPPED_LOCKED` | 是否有另一个实例还在跑同一输出根 | 等它结束；异常退出会留互斥量，重启会话即可 |
| 图片某文件 `FAILED` 且原因含 `magickload` | libvips 构建缺 ImageMagick | 换构建，或先把 BMP 转成 PNG/JPEG |
| 图片透明转 JPEG 报缺底色 | 目标格式是 JPEG（含 AVIF 源推导出的 JPEG） | 加 `-AlphaBackground "255 255 255"` |
| 视频跑到一半不动 | 默认日志根里是否记 `stalled`；`-StallTimeoutSeconds` 是否过小 | 放宽超时，或维持默认让它自动终止 |
| 进度条把日志刷爆 | 是否在重定向环境里跑了交互进度 | 加 `-NoProgress` |
| 中断后留下 `.partial` | 是否被强杀（`Stop-Process`）而非 Ctrl+C | 手动删 `.partial`；正常 Ctrl+C 会自动清 |
| 产物比源还大 | `file-output-larger-than-source` 事件、（图片）CSV 的 `LargerThanSource` | 图片换 `graphics` 或改格式；视频查是否选错 profile |
| 并发没提速 | `workers-cpu-capped` / `workers-memory-capped` 事件 | 正常限流，说明这台机器只能这么多 |

## 八、要改默认值时

1. **图片**：改 `image-profiles.json`，立即生效。改完跑一次 `.\Test-Image-Benchmark.ps1 -VipsPath "C:\vips\bin"` 确认报告自洽。
2. **视频**：profile 定义在 `Compress-Video.ps1`、`Run-NightBatch.ps1`、`Benchmark-Profile.ps1` 三处，改任一处都要同步另外两处，然后 `.\Test-Profile-Consistency.ps1`。
3. **换默认值前先量**：`Benchmark-Profile.ps1`（视频）/ `Benchmark-Image-Profile.ps1`（图片）跑矩阵，别凭手感。图片基准有两个限制：一次只测一个输入根；目标格是 JPEG 时必须给 `-AlphaBackground`。

```powershell
# 视频：一次跑一个样片，-Profile all 会把 live/movie/mmd 三档都测一遍
.\Benchmark-Profile.ps1 -InputFile "D:\Videos\sample.mp4" -Profile all

# 图片：一次只测一个输入根；目标格是 JPEG 时必须给底色
.\Benchmark-Image-Profile.ps1 -InputPath "D:\Photos\samples" -Profile photo -TargetFormat JPEG,WebP -Quality 80,85,90 -AlphaBackground "255 255 255"
```

## 九、交付前验一遍

```powershell
.\Test-Regression.ps1                    # 视频主回归，14 步，约 40 秒
.\Test-Media-Contract.ps1                # 两条流水线与 Search-Logs 的状态/命名/列契约，秒级
.\Test-Image-Regression.ps1 -VipsPath "C:\vips\bin"    # 图片主回归
.\Test-Image-Benchmark.ps1 -VipsPath "C:\vips\bin"
.\Test-Filename-Punctuation.ps1
.\Test-Audio-Subtitles-Rotation.ps1
.\Test-Stall-Watchdog.ps1                # 以下四项需要 dotnet SDK 编译挂起桩，只有运行时会自动跳过
.\Test-Verify-Timeout.ps1
.\Test-Probe-Timeout.ps1
.\Test-Benchmark-Stall.ps1
```

有 FAIL 就别交付。`-KeepArtifacts` 保留失败现场，默认成功后自动清理。


