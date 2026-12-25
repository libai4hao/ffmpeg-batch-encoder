# CLI 与 TUI 使用文档

适用版本：V3.29.128（2026-12-23）。本文只讲入口与用法；参数全表和设计取舍见 `README.md`，场景化教程见 `docs/USAGE.md`。

## 0. 先说结论：引擎脚本没有交互，队列前端是独立的 TUI

**引擎脚本本身没有 TUI**，也没有交互式菜单（全部脚本都没有 `Read-Host`）。终端入口只有 CLI：

| 入口 | 形态 | 说明 |
|---|---|---|
| `Compress-Video.ps1` 等十余个引擎/工具脚本 | CLI | 传参数跑完退出，适合手动、脚本、计划任务 |
| 控制台进度 | 交互输出 | 彩色进度条 + `◆` 关键行，仅此而已，不接受键盘指令 |
| 队列机器接口 | JSONL/JSON 文件 | 给桌面端/第三方 UI 的契约（`-QueueJobId` 等四个参数） |
| `queue/` 下的 `fbe-queue` | 独立 TUI 前端 | .NET 10 + Terminal.Gui，通过上面的机器接口驱动三个引擎；见 `queue/README.md` |

`fbe-queue` 是**独立进程**，不改任何引擎脚本：入队、类型锁、调度、取消、崩溃对账都在
`queue/src/Fbe.Queue.Core`，引擎只被当作子进程调用。拖动文件到 Windows Terminal 窗口会粘贴路径，
回车即入队（不是 OLE 拖放）。本工程不做 WPF 前端：拖放只是"少敲一次路径"，而它会把 TUI 的
启动方式、单实例锁和按键约定复制一份到第二个入口里。

---

## 1. 运行前提

- **必须是 PowerShell 7**（`pwsh.exe`）：所有脚本都带 `#Requires -Version 7.0`，5.1 会在重定向 stderr 时把 FFmpeg 警告变成终止异常。
- 视频：`ffmpeg.exe` / `ffprobe.exe` 在 PATH（脚本不接路径参数，除基准脚本外）。
- 图片：libvips 8.18.8，`vips.exe` 与 `vipsheader.exe` 同目录；不在 PATH 时每条命令都要带 `-VipsPath`（`vips.exe`、它所在目录、或安装根三种写法都认）。
- 队列：集中清单主目录默认 `%LOCALAPPDATA%\FFmpegBatchEncoder\manifests`，用 `--manifest-dir` 换；换过之后旧目录进历史链，旧位置里的清单仍然算数（V3.29.53）。
- 脚本无安装步骤，进目录直接跑；输出根会被自动创建。

```powershell
pwsh -NoProfile -File .\Test-Environment.ps1
pwsh -NoProfile -File .\Test-Image-Environment.ps1
```

## 2. CLI 通用约定

| 约定 | 说明 |
|---|---|
| 参数风格 | PowerShell 原生：`-InputPath`、`-Profile movie`、`-Recursive` |
| 干跑 | 视频 `-Plan`，图片/音频 `-WhatIf`：只判定、不编码、不写产物 |
| 退出码 | `0` 正常；`1` 有 FAILED 或需处理产物；`2` 没找到输入；`90` 队列取消（仅队列模式）；`Run-NightBatch.ps1` 另有 `75` = 温控提前结束（可续跑，见下） |
| 取退出码 | 默认只写 `$global:FFmpegBatchExitCode` / `$global:ImageBatchExitCode`；跨进程要加 `-ExitWithCode` |
| 关进度条 | 计划任务、重定向日志时加 `-NoProgress`（结构化日志仍每 30 秒记一次） |
| 中断 | Ctrl+C 会把当前文件记 `ABORTED`、清 `.partial`，重跑走 `SKIPPED_EXISTS` |
| 覆盖 | `-Overwrite` 无条件重压；改 profile/质量/格式会自动判 stale |

## 3. 按任务用 CLI

### 3.1 视频：一个目录

```powershell
# 先干跑，确认扫描到的文件与路由决策
.\Compress-Video.ps1 -InputPath "D:\Videos\2026" -OutputPath "D:\Encoded\2026" -Profile live -Recursive -Plan

# 正式跑：默认 auto（8bit SDR 走 AMF，10bit 走 x265），编码前给 ETA
.\Compress-Video.ps1 -InputPath "D:\Videos\2026" -OutputPath "D:\Encoded\2026" -Profile live -Recursive
```

- profile：`live` 实拍/录屏、`movie` 电影、`mmd` 动画；临时覆盖用 `-CRF` / `-Preset`。
- 分辨率默认保留源尺寸；要统一 1080p 用 `-MaxHeight 1080`（只缩不放），手机竖拍混排用 `-MaxShortEdge 1080`。
- 收益门槛默认 5%：产物不变小就不发布，源保留；要允许变大用 `-MinGainPercent 0`。

### 3.2 视频：输出到源目录

```powershell
.\Compress-Video.ps1 -InputPath "D:\Videos\Movies" -OutputMode source -Profile movie -Recursive
```

`film.mp4` → `film.hevc.mp4`，源文件不动；清单 `.ffmpeg-batch.json` 默认跟着产物走，日志/CSV 默认落 `%LOCALAPPDATA%\FFmpegBatchEncoder\logs\video\<runId>`（V3.25.15 起不再在源目录建 `_logs`）。不要再传 `-OutputPath`。

> "输出到源目录"只说明产物落在哪，**不是"覆盖源文件"**。源文件在任何参数下都只读：`-here` 只是把产物放进同一个目录，`-Overwrite` 只覆盖"本工具自己做出来的产物"，`-ReplaceUntracked`（见下）也只替换没有清单的产物。

不想让清单散进素材目录时加 `-ManifestDirectory`（V3.29.14）：

```powershell
.\Compress-Video.ps1 -InputPath "D:\Videos\Movies" -OutputMode source -Profile movie -Recursive `
  -ManifestDirectory "$env:LOCALAPPDATA\FFmpegBatchEncoder\logs\video\manifests"
```

清单文件名 = 产物名 + 产物绝对路径哈希，读、写、产物排除扫描都走同一落点，下一次运行仍能按路径找回并续跑；不传该参数时行为与以前一致。队列在"输出到源目录"模式下自动传一个固定的清单主目录（视频/音频/图片同一规则，V3.29.22 起不再跟着日志目录走）：升级首跑沿用当时 `<日志目录>\manifests` 里的存量清单，新装落 `%LOCALAPPDATA%\FFmpegBatchEncoder\manifests`；F10 改日志目录只换日志，清单不动，续跑不受影响。

V3.29.16 起的三条口径：

- **`manifests\` 不能随手清**：它是续跑的依据。清了不会重压已有产物——没有清单的同名产物一律逐文件跳过（`SKIPPED_UNTRACKED_EXISTING`，给不给 `-Overwrite` 都一样，因为那个文件可能是真正的 `X.hevc.mp4` 源），只有删掉那一个产物再跑、或显式加 `-ReplaceUntracked` 才会重编。
- **清单目录换过/素材搬到另一台机器**：不再整批拒绝。集中目录找不到清单时会回退看产物旁的 sidecar；两边都没有就按上一条逐文件跳过，同一批其它文件照常编。
- `Repair-ResumeManifest.ps1` 现在也认集中清单：产物名拼不回来时按"源目录 + 产物绝对路径哈希"定位，哈希对不上就报 `SKIP_OUTPUT_NOT_FOUND`，不靠文件名猜。
- `Repair-ResumeManifest.ps1 -FollowLegacyDirs`（V3.29.63）：`-Path` 指到清单主目录时顺带按 `<主目录>\.legacy-dirs.txt` 把历史主目录也扫一遍（继续往下跟链、按绝对路径去重、目录不存在只告警）。引擎读清单本来就跟着这条链走，不加这个开关，旧目录里的清单就成了"引擎认、工具看不见"。默认关闭，老用法逐字不变。

**V3.29.17 的显式放行与命名区分：**

- `-ReplaceUntracked` 是"我确认那个同名产物不是源、可以丢掉"的唯一开关：只在 `-OutputMode source` 下生效，替换走临时文件 + `File.Replace`（失败回退到带备份的覆盖移动并回滚），替换后写回来源清单，事件 `file-replace-untracked`（WARN）。外部输出下给了它只会得到一条 `Write-Warning`，行为不变。
- 队列侧对应 `--replace-untracked`：**一次性**，不写默认设置，只在"视频 + 输出到源目录"的批次上派发；带它起交互式 TUI 时只作用于这次命令建的第一个批次（建成即作废）。V3.29.18 起 `--overwrite` 也是同一口径——两个覆盖类开关都不再写默认设置，要长期覆盖按 TUI 的 F10。
- `--replace-source` / `--replace-original` 不存在：本工具从不替换源文件，给了会直接报用法错并解释三个概念——「输出到源目录」/「覆盖已有产物」/「覆盖无清单产物」。


### 3.3 夜间顺序批次

```powershell
Copy-Item .\night-batch.example.json .\night-batch.json
notepad .\night-batch.json
.\Run-NightBatch.ps1
```

```json
{
  "outputRoot": "D:\\Encoded",
  "jobs": [
    { "name": "Live",   "input": "D:\\Videos\\Live",   "profile": "live" },
    { "name": "Movies", "input": "D:\\Videos\\Movies", "profile": "movie" },
    { "name": "MMD",    "input": "D:\\Videos\\MMD",    "profile": "mmd" }
  ]
}
```

优先级：显式参数（`-LiveInput` / `-MovieInput` / `-MmdInput`）> `night-batch.json`。跑批会申请防休眠，结束/中断自动释放。

### 3.4 图片

```powershell
# 实拍照片
.\Compress-Image.ps1 -InputPath "D:\Photos\2026-11" -OutputPath "D:\Archive\2026-11" -Profile photo

# 截图/UI/线稿（PNG 无损优先）
.\Compress-Image.ps1 -InputPath "D:\Shots" -OutputPath "D:\Archive\Shots" -Profile graphics -Recursive

# 只看计划
.\Compress-Image.ps1 -InputPath "D:\Photos" -OutputPath "D:\Out" -WhatIf

# 并发（独立 pwsh worker，实际并发受 CPU/内存/张数三层限制）
.\Compress-Image.ps1 -InputPath "D:\Photos" -OutputPath "D:\Out" -MaxWorkers 4
```

透明图转 JPEG 必须给 `-AlphaBackground "255 255 255"`，否则启动即报错。

### 3.5 音频

```powershell
# 无损源 → FLAC 归档；有损源直接 SKIPPED_ALREADY_LOSSY（绝不做有损→有损）
.\Compress-Audio.ps1 -InputPath "D:\Audio" -OutputPath "D:\AudioArchive" -Preset archive

# 兼容优先 AAC-LC/M4A；体积优先 Opus
.\Compress-Audio.ps1 -InputPath "D:\Audio" -OutputPath "D:\AudioPortable" -Preset portable-aac
.\Compress-Audio.ps1 -InputPath "D:\Audio" -OutputPath "D:\AudioCompact" -Preset compact-opus

# 输出到源目录；只看计划
.\Compress-Audio.ps1 -InputPath "D:\Audio" -OutputMode source -Preset archive
.\Compress-Audio.ps1 -InputPath "D:\Audio" -OutputPath "D:\AudioArchive" -Preset archive -WhatIf
```

### 3.6 音频压到上传上限

```powershell
.\Compress-AudioForUpload.ps1 -InputPath "D:\Audio\Recordings" -MaxSizeMB 250 -WhatIf
.\Compress-AudioForUpload.ps1 -InputPath "D:\Audio\Recordings" -MaxSizeMB 250 -ExitWithCode
```

按解码时长反推码率，塞不下才切片；产物落在源目录的 `压缩` 子目录。

### 3.7 给已有产物补封面

```powershell
.\Add-VideoThumbnail.ps1 -Path "D:\Encoded\Movies" -Recurse -WhatIf
.\Add-VideoThumbnail.ps1 -Path "D:\Encoded\Movies" -Recurse -ReportPath ".\thumb-backfill.csv"
```

`-c copy` 重封装，不解码视频；清单会同步 `outputBytes`，否则下次续跑会判 stale 重压。

### 3.8 修清单

```powershell
.\Repair-ResumeManifest.ps1 -Path "D:\Encoded" -WhatIf
.\Repair-ResumeManifest.ps1 -Path "D:\Encoded" -ReportPath ".\manifest-repair.csv"
```

### 3.9 查日志

```powershell
.\Search-Logs.ps1 -Root "D:\Encoded" -FailuresOnly -RecordType Report
.\Search-Logs.ps1 -Root "D:\Encoded" -Status SUCCESS -Profile movie -Last 50
.\Search-Logs.ps1 -Root "D:\Encoded" -MediaType image -Status SKIPPED_NOT_SMALLER
.\Search-Logs.ps1 -Root "D:\Encoded" -Keyword "moov atom" -IncludeFFmpegLogs
.\Search-Logs.ps1 -Root "D:\Encoded" -Since (Get-Date).AddDays(-1) -Last 0
```

`-Last 0` = 不截断；`-ExportCsv` 导出结果；`MediaType` 按文件名里的 `-image-` 标记区分两条流水线。

### 3.10 基准

```powershell
# 视频：单样片跑三档 profile
.\Benchmark-Profile.ps1 -InputFile "D:\Videos\sample.mp4" -Profile all

# 视频：线程/池矩阵
.\Invoke-Benchmark-Sweep.ps1 -InputFile D:\Videos\sample.mp4 -Pools 8,10,12 -FrameThreads 2

# 图片：一次一个输入根；JPEG 目标必须给底色
.\Benchmark-Image-Profile.ps1 -InputPath "D:\Photos\samples" -Profile photo -TargetFormat JPEG,WebP -Quality 80,85,90 -AlphaBackground "255 255 255"
```

### 3.11 GPU / 温度采样

```powershell
.\Measure-Gpu-Counters.ps1 -DurationSeconds 30 -ProcessName ffmpeg
```

只读 PDH 计数器，不参与编码；没有传感器时温度列留空而不是写 0。

### 3.11b GPU 利用率限载：命令行一次性开（V3.29.107）

```powershell
# 只观测：编码中采本进程 VideoEncode 占用、记账，不挂起（最安全的入门姿势）
fbe-queue video "D:\in" --out "D:\Encoded" --gpu-util-observe

# 越线节流：占用连续两拍 ≥55% 就挂起 ffmpeg 20 秒，跑 40 秒再采
fbe-queue video "D:\in" --out "D:\Encoded" --gpu-util-watchdog --gpu-util-max-percent 55 --gpu-util-poll-seconds 20

# 越线降档：连续 1 个文件越线就把后续文件 QP 抬 4、CRF 抬 2，最多 2 档
fbe-queue video "D:\in" --out "D:\Encoded" --gpu-util-downshift --gpu-util-downshift-after-files 1
```

九个开关与引擎参数一一对应：`--gpu-util-observe` / `--gpu-util-watchdog` / `--gpu-util-max-percent`
（50~100）/ `--gpu-util-poll-seconds`（15~600）/ `--gpu-util-downshift` /
`--gpu-util-downshift-after-files`（1~20）/ `--gpu-util-downshift-qp-step`（1~8）/
`--gpu-util-downshift-crf-step`（1~8）/ `--gpu-util-downshift-max-steps`（1~4）。

三条口径要记住：

1. **全部是一次性**：只进这次入队建的批次，不写默认设置。要长期开，用 TUI 的 F10 第 10/11 项。
   批次已经建好时命令仍会入队，但会明确告诉你"GPU 利用率开关未生效"。
2. **只给降档会自动补观测**：没有占用数据就永远数不出"连续越线"，队列替你补 `--gpu-util-observe`
   （与无人值守派发同一口径），不会出现"引擎启动即拒"。
3. **降档只对长视频有意义**：判定要连续两拍越线，而采样流在每个文件边界重置；几秒钟就编完的短片
   凑不出两拍。想验它，用单个文件能编几十秒以上的 4K 素材。

### 3.11c 温度保护：命令行一次性开（V3.29.109）

```powershell
# 文件之间停：到 85℃ 就暂停采样，回落到 77℃ 以下再继续
fbe-queue video "D:\in" --out "D:\Encoded" --thermal-max-c 85 --thermal-resume-c 77

# 编码中也挂起：单个文件跑在 85℃ 上，挂起 ffmpeg 等降温（无人值守的长批次更该开这个）
fbe-queue video "D:\in" --out "D:\Encoded" --thermal-max-c 85 --thermal-watchdog --thermal-require-sensor
```

四个开关对应 F10 第 9 项那几条设置：`--thermal-max-c`（1~120）、`--thermal-resume-c`（1~120）、
`--thermal-watchdog`、`--thermal-require-sensor`。同样是一次性：只进这次入队建的批次，不写默认设置；
要长期开用 F10 第 9 项，批次已建好时命令会说"未生效"而不是静默丢掉。

两条组合在入队前就会被拦（引擎那边要到派发才 throw，那时整批已经建好了）：

- `--thermal-watchdog` 或 `--thermal-require-sensor` 没有阈值：引擎在阈值 ≤ 0 时整套温控直接跳过，
  两个开关会变成静默空转。给它们的同时要带 `--thermal-max-c 85`。
- 回差挂反：`--thermal-resume-c` 必须低于阈值，留 5~10 ℃，否则温度刚过线就恢复，等于没保护。

### 3.12 已处理文件（history）

```powershell
fbe-queue history                      # 当前批次 + 最近 30 个历史批次的终态文件
fbe-queue history D:\out                # 路径关键字（输入/输出路径都算，也认批次号前缀）
fbe-queue history --status skipped     # SKIPPED 命中 SKIPPED_*（SKIP 不算）
fbe-queue history --since 2026-12-01 --until 2026-12-08 --kind video
fbe-queue history --batch hist3333 --limit 50
fbe-queue history pics --json          # 机读：camelCase、ISO-8601 UTC、缺字节给 null
```

数据只聚合队列快照里现成的批次（当前批次 + `Retention.HistoryLimit = 30` 个历史批次），不新建台账、
不读 `jobs/*.result.json`、不碰文件系统；粒度是段，只收终态（完成/跳过/失败/取消/中断）。
时间按本地时间理解、换算 UTC 再筛，`--until` 只给日期时含当天最后一刻。超出 30 个批次要追溯，
用引擎按批次写的 `report-*.csv`。TUI 侧同一份数据在 `Ctrl+R` 面板（输入即过滤）。

### 3.13 一次交一大批路径（`--list` / `--stdin` / 发送到）

命令行能塞的字符有上限（Windows `CreateProcess` 约 32767），几百个文件就必须换通道：

```powershell
# Everything 里选中一批 → 右键"复制完整路径" → 存成 paths.txt（每行一个，可写 # 注释）
fbe-queue add --list paths.txt --here
fbe-queue movie --list movies.txt --out D:\Encoded      # 和模式名、-y 也能混用

# 从管道读（dir /b、Get-ChildItem、其它工具的清单都行）
dir /b *.mkv | fbe-queue add --stdin --here
Get-ChildItem D:\in -Filter *.mp4 -Recurse | ForEach-Object FullName | fbe-queue add --stdin --out D:\Encoded
```

清单文件的读法固定：UTF-8（BOM 可有可无），每行一条**完整**路径，空行与 `#` 开头的行跳过；
不加引号也行——带空格/方括号的路径在合并时会被补引号保护，不会被拖拽粘贴那条按空格拆分的通道切碎。
`--list` / `--stdin` 能和位置参数同时给，合起来走同一套命令判定；`fbe-queue --list l.txt` 会带着这些路径进 TUI。

"发送到"菜单：把 `fbe-queue-add.cmd` 的快捷方式放进 `shell:sendto`（`Win+R` 输入 `shell:sendto` 打开目录），
以后选中文件右键"发送到 → 队列"。脚本与 `fbe-queue.exe` 同级时直接调它，在仓库里则退回构建输出目录；
无参数时打印用法并退出 2（不会拉起一个等输入的 TUI），退出码原样透传。

### 3.14 GPU 采样：跑批时顺手记一条时间线（旁路）

`--gpu-util-*` 那组是**实时保护**（每个文件的编码窗口内看占用、越线挂起/降档）。这里说的是另一件事：
整批跑下来，GPU 到底被谁、按什么节奏用了——事后复盘用。

```powershell
fbe-queue video "D:\in" --out "D:\Encoded" --gpu-sample
fbe-queue video "D:\in" --out "D:\Encoded" --gpu-sample-dir "D:\gpu-logs"
```

- 默认落 `<-log-dir>\gpu-samples\<批次Id>\`；`--gpu-sample-dir` 指定目录（给了它等于同时打开了开关）。
- 每 5 秒一拍（V3.29.130 起；一次通配计数器查询本身约 2 秒，2 秒间隔等于查询完立刻再查），写 `gpu-samples-*.csv` + `gpu-summary-*.json`：按引擎聚合的占用、专用显存、温度/功耗（有 HWiNFO 或探针时）。
- **跟随队列进程**：整批跑完自动停，不用猜时长；`--gpu-sample` 不写默认设置，也不影响任何编码参数。
- **批次收工会回填成绩（V3.29.116）**：停止时先写哨兵文件 `sampler.stop` 让采样器自己收尾（summary 只在正常收尾时写），再读回 JSON；TUI 的批次行尾随之显示 `GPU 12 拍 / 峰值 87% / 显存 6.1 GB / 73℃`，缺哪个读数就不写哪个。超时才 Kill，那种情况下没有 summary，批次行也不显示这一段。
- **与引擎侧采样互斥（V3.29.132）**：开启 `--gpu-sample` 且批次只是纯观测（`-GpuUtilObserve`）时，引擎不再带 `-GpuUtilObserve`；若批次启用 `-GpuUtilWatchdog` / `-GpuUtilDownshift`，本批跳过队列侧采样器，由引擎侧控制采样负责。（脚本缺失、机器没有性能计数器、目录不可写）只在消息里说一句，编码照跑，本批没有采样 CSV。
- 两个已知特性：第一拍要 ~5 秒（首次查询性能计数器本身慢），很短的批次可能只有表头；采样器被强杀的 `sampler.log` 可能是空的，数据在 CSV 里已经逐行落盘。

### 3.15 批次复盘报告与复盘包（report / bundle，V3.29.127）

```powershell
fbe-queue report                          # 当前批次（没有当前批次则最近历史批次）生成 RunReport
fbe-queue report 7f3a --report-dir D:\Reports --json
fbe-queue report --report-location source-root --json
fbe-queue bundle --sanitize               # 先重生成报告，再导出脱敏 review-bundle-<RunId>.zip
fbe-queue bundle 7f3a --out D:\Share\bundle.zip --report-dir D:\Reports
```

- **报告目录**：默认 `%LOCALAPPDATA%\FFmpegBatchEncoder\Reports\<RunId>`（实际是状态目录同级的 `Reports`，临时 `--state-dir` 时跟着隔离）；`--report-location central|source-root|custom` 选择位置模式（V3.29.129），`--report-dir` 改 custom 根目录；显式给的模式/目录存于状态目录的 `report-location.json`（不改 `queue-v1.json`）；`source-root` 另在源根 `_ffmpeg-reports\<RunId>` 放一份完整副本，中央 `run-summary.json` 的 `reportLocations` 列出所有位置。重生成会清空该 RunId 下的 `logs/` 与 `manifests/` 后重新拷贝，旧尝试残留不会混进本次报告。
- **每份报告**：`run-summary.json` 与同名 Markdown 摘要 / `jobs.csv`（规范 45 列，UTF-8 带 BOM）/ `events.jsonl`（统一信封）/ `environment.json` / `settings-snapshot.json` / `engine-versions.json` + `logs/<jobId>/` + `manifests/`（同名副本冲突时加 `-2/-3` 后缀）；不复制媒体正文。跳过项不计入体积与收益汇总（`counts.skipped`、`bytesByKind.*.skipped`、`lowGainSkipped` 单列，逐行收益列留空）。
- **配置快照**：`settings-snapshot.json` 记录请求设置、`configurationSignature` 与逐任务 `effectiveParameters`（从 sidecar manifest 取实际编码器 `actualEncoder` / `rateControl` / `effectiveCrf` / `amfQpI` / `amfQpP` 等）；`QpI/QpP` 仅 AMF CQP 行填写，`QualityTarget` 在 CQP 下取 `amfQpI`、其余取 `effectiveCrf/quality`；视频清单的验证级别按 `structureVerified` / `fullDecodeVerified` / `decodeVerifySkipped` 解析；换输出根/报告目录不改变媒体策略签名。
- **自动生成**：批次自然收工或整批取消（无活动段）时 Worker 自动落一份（放在 `segment-finish` 事件之后），失败只记 `run-report-failed` 事件，不影响编码结果；`report` / `bundle` 随时按快照重生成（未完成批次也会保留队列事件）。
- **复盘包**：`bundle` 默认把 zip 放在报告目录下 `review-bundle-<RunId>.zip`；永不打包媒体扩展名；`--sanitize` 把报告/日志/清单里的绝对路径（含正斜杠与 `file:///` 内嵌）替换为 `<abs>/文件名`，本机机器名替换为 `<host>`、`Users\<用户名>` 路径段替换为 `<user>`。TUI 侧按 `Ctrl+B` 导出（未脱敏）并在消息区显示路径。
- **资源节流 vs 主动降质**：摘要 `resources.throttling`（温控等待/挂起、GPU 占空比节流）与 `resources.qualityReduction`（`gpu-util-downshift`、`low-gain-retry`）分开计数。

## 4. TUI：现状与自建接法

### 4.1 现状

- 引擎脚本：没有 TUI、没有菜单、没有键盘交互；`grep Read-Host` 为空。
- 控制台只有"进度条 + 关键行"：以 `◆` 开头的行是本批任务、编码策略、每文件结果、批次净值；`-NoColor` 或重定向时是纯文本。
- 队列前端：`queue/` 下的 `fbe-queue`（.NET 10 + Terminal.Gui）已实现 MVP，用法见 `queue/README.md`，
  最快上手见 `docs/QUICKSTART.md`。入口按「干什么 → 输出在哪」两步组织：
  命令行 `fbe-queue movie D:\in --out D:\Encoded` / `fbe-queue video D:\in --here`（第一个词就是模式，`--out` 与 `--here` 二选一）；
  TUI 里 F6 是模式列表、F10 是输出方式（输出到源目录 / 指定目录）。**换模式会清空输出方式并要求重选一次**（V3.25.16：
  防止上一类的输出根混进新类型的产物），选完直接落在添加状态，粘贴路径回车即可入队。
  命令行在"未选输出方式"时直接报错退出 2，并提示补 `--out` 或 `--here`。
  **无人值守（V3.29.13）**：带路径再给 `-y`（`fbe-queue D:\in -y --out D:\Encoded`）就不开 TUI 了——
  入队 → 预检 → 开跑 → 等全部段终态，按结果退出（`0` 全成功/跳过、`1` 有失败、`2` 用法/配置/启动阻断、`130` 被取消）。
  需要人做决定的步骤一律报错退出，不会弹面板等按键；已有实例在跑时也直接失败，不把任务交给它。
  跑到一半的批次设置是冻结的：V3.29.51 起，这类批次还在跑（有待处理/运行中的段）而本次的模式、输出方式或输出根与它不一致时，
  入队前就退出 `2` 并打印两边设置，不让新文件悄悄按上一次的位置落盘。
  **混合批次（V3.26.0）**：`fbe-queue mixed D:\in --out D:\Encoded`（或 TUI 的 F6 列表最后一项「混合 · 视频+图片+音频」）
  让一个批次同时装视频、图片、音频；没选混合模式时空队列拖进混合目录不再整批拒绝（V3.28.9 的 R3'：先弹一张
  「建成混合批次？」确认卡，`Enter` 建成、`Esc` 不建，什么都不落盘）。
  混合批次里追加任意类型都收，`status` 显示 `类型锁：混合`、`当前批次：混合（视频 1 / 图片 1 / 音频 1）`；
  派发时按段的类型选引擎，`-ChunkSize` 只在同类型内合并，图片段永远单独成组。规则与已知限制见
  `docs/PRD-V3.26.0-MIXED-BATCH.md`，流程图见 `docs/MIXED-BATCH-FLOW.md`。
  TUI 支持整屏复制：`Ctrl+Y`（或 `F11`，在 Windows Terminal 里 `F11` 会被全屏抢走）把状态/批次/队列/最近消息送进剪贴板；启动时已关闭鼠标捕获，也可以直接拖选复制。
  已处理文件（V3.29.50）：`Ctrl+R` 打开覆盖层，过滤框输入即筛（路径/批次号前缀），↑↓ 浏览、Enter 把完整路径放进消息区、Esc 关闭；
  数据与 `fbe-queue history` 同源（当前批次 + 最近 30 个历史批次的终态段），不额外落盘。
  批次复盘（V3.29.127 加入，V3.29.128 加固）：`Ctrl+B` 生成 RunReport 并导出 Review Bundle zip（`review-bundle-<RunId>.zip`，不含媒体文件），等价于 `fbe-queue bundle`（未脱敏；需要脱敏请用 CLI 的 `bundle --sanitize`）。

### 4.2 队列机器接口（三个引擎共用）

给 `Compress-Video.ps1` / `Compress-Image.ps1` / `Compress-Audio.ps1` 同时传四个参数即进入队列模式：

| 参数 | 作用 |
|---|---|
| `-QueueJobId <id>` | 非空才启用队列模式；为空时行为与普通 CLI 完全一致 |
| `-QueueProgressPath <file>` | 追加写 JSONL，每行一个进度快照，`percent` 单调不减 |
| `-QueueResultPath <file>` | 结束时原子写一个 JSON（先写 `.tmp` 再改名） |
| `-CancelFilePath <file>` | 前端创建这个文件 = 请求取消；引擎在阶段边界检查 |

最小调用：

```powershell
$job = [guid]::NewGuid().ToString('N')
.\Compress-Video.ps1 -InputPath "D:\Videos\In" -OutputPath "D:\Encoded\Out" -ExitWithCode `
  -QueueJobId $job `
  -QueueProgressPath "D:\Queue\$job.progress.jsonl" `
  -QueueResultPath   "D:\Queue\$job.result.json" `
  -CancelFilePath    "D:\Queue\$job.cancel"
```

progress 字段：`stage`、`percent`、`fps`、`speed`、`etaSeconds`、`encoder`、`sourceBytes`、`outputBytes`、`timestampUtc`（部分阶段字段为空）。
result 字段：`exitCode`、`status`（`completed` / `failed` / `cancelled`）、`output`、`skipReason`、`manifestPath`、`validationLevel`、`jobId`、`runId`，
以及 V3.25.0 起的 `files[]`（`path` / `status` / `output` / `skipReason` / `validationLevel`，每个输入文件一条）。

行为约定（`Test-Queue-Machine-Interface.ps1` 38 项锁死）：

- 取消：引擎在 probe/编码/校验/发布阶段边界检查取消文件，退出码 **90**、`status=cancelled`，不留半成品，源文件 SHA-256 不变。
- progress 写失败（目录不存在等）：记 `queue-progress-write-failed`，**降级继续编码**，不影响结果。
- result 写失败：记 `queue-result-write-failed`，真实退出码不受影响。
- 不传 `QueueJobId`：不写 progress/result，也不看取消文件。

### 4.2.1 列表输入 `-InputListPath`（V3.25.0 视频/音频，V3.25.1 图片）

一次运行处理多个散落文件（目录扫描做不到的场景，例如前端把用户逐个挑出来的文件合成一批）：

```powershell
# 列表：UTF-8 文本，一行一个文件路径；空行与 # 开头行忽略，条目去重
@("D:\Videos\a.mp4", "D:\Videos\sub\b.mkv") | Set-Content -Encoding utf8 "D:\Queue\job.inputlist.txt"
.\Compress-Video.ps1 -InputListPath "D:\Queue\job.inputlist.txt" -MirrorRoot "D:\Videos" `
  -OutputPath "D:\Encoded\Out" -ExitWithCode `
  -QueueJobId $job -QueueProgressPath "D:\Queue\$job.progress.jsonl" `
  -QueueResultPath "D:\Queue\$job.result.json" -CancelFilePath "D:\Queue\$job.cancel"
```

- 与 `-InputPath` **互斥**：两者必须且只能给一个（同时给或都不给都在启动即报错退出）。
- 列表模式不扫描目录：`-Recursive` / `-ExcludeAmbiguousExtensions` 对条目无效；缺失或扩展名不符的条目跳过，并记一条 WARN `input-list-entries-skipped`。
- 输出镜像根默认取所有条目的公共父目录；**`-MirrorRoot`（V3.25.1）可以把它钉死**，必须是绝对路径且是每个条目的祖先，否则启动即报错并列出越界条目。同一个文件不论和哪些文件分到一组，产物路径都相同——这是队列分块派发不改变输出布局的前提。
- 条目跨盘时只能用 `-OutputMode source`（求不出公共根，`-MirrorRoot` 也救不了）。
- 图片引擎（V3.25.1）同样支持：整批共用一个镜像根，同名图按相对路径分开落盘（`100\IMG_0001.jpg` 与 `101\IMG_0001.jpg` 落到 `out\100\…`、`out\101\…`，与"加一个目录"的布局一致）。
- 逐文件结果在 result 的 `files[]` 里——批次级 `exitCode`/`status` 只说明这一趟跑得怎么样，前端要按 `files[].path` 映射回每个文件。

`fbe-queue` 的 `--chunk-size N`（默认 1）就是靠它把连续多个 Pending 段合成一次调用；N=1 时行为与 V3.24 完全一致。

### 4.3 自建 TUI 的最小做法

1. 选任务类型和参数（profile、输入/输出、是否递归），拼成 CLI 参数；
2. 生成 jobId，起子进程 `pwsh -NoProfile -File <脚本> ... -QueueJobId ...`；
3. 轮询 progress JSONL（按行增量读，取最后一行渲染百分比/速度/ETA）；
4. 用户按取消 → 创建 cancel 文件；
5. 子进程退出后读 result JSON，按 `status`/`exitCode` 显示结果；
6. 多任务就串行排队——三个引擎内部都按单实例设计，不要并发跑同一输出根。

这套流程不依赖任何私有接口，跨平台终端库（如 Terminal.Gui、Textual 调 pwsh）都能接。

## 5. 交付前自检

```powershell
.\Test-Regression.ps1
.\Test-Media-Contract.ps1
.\Test-Queue-Machine-Interface.ps1
.\Test-Docs-Consistency.ps1
```

图片侧再加 `.\Test-Image-Regression.ps1`；挂起/超时四项需要 dotnet SDK，只有运行时会自动跳过。

## 6. 主要参数速查

| 脚本 | 关键参数 |
|---|---|
| `Compress-Video.ps1` | `-InputPath -InputListPath -OutputPath -OutputMode -Profile -Encoder -CRF -Preset -Recursive -Plan -MaxHeight -MaxShortEdge -MinGainPercent -Thumbnail -InterlacePolicy -StallTimeoutSeconds -VerifyTimeoutSeconds -ProbeTimeoutSeconds -NoProgress -ExitWithCode`；温控 `-ThermalMaxC -ThermalRequireSensor -ThermalWatchdog -ThermalWatchdogPollSeconds -ThermalWatchdogMaxPauseSeconds`（编码中实时温控见 README「编码中实时温控」）；利用率 `-GpuUtilObserve -GpuUtilWatchdog -GpuUtilMaxPercent -GpuUtilPollSeconds -GpuUtilDutyOffSeconds -GpuUtilDutyOnSeconds -GpuUtilDownshift -GpuUtilDownshiftAfterFiles -GpuUtilDownshiftQpStep -GpuUtilDownshiftCrfStep -GpuUtilDownshiftMaxSteps`（见 README「GPU 利用率限载」，默认全关；降档需同时开观测或节流） |
| `Run-NightBatch.ps1` | `-ConfigPath -LiveInput -MovieInput -MmdInput -OutputRoot -Recursive -NoProgress`（其余按任务清单透传给视频引擎） |
| `Compress-Image.ps1` | `-InputPath -OutputPath -OutputMode -Profile -TargetFormat -Quality -MaxLongEdge -AlphaBackground -MaxWorkers -WhatIf -RequireCompleteFile -VipsPath -ExitWithCode` |
| `Compress-Audio.ps1` | `-InputPath -InputListPath -OutputPath -OutputMode -Preset -AudioMinGainPercent -WhatIf -ExitWithCode` |
| `Compress-AudioForUpload.ps1` | `-InputPath -MaxSizeMB -BitrateKbps -MinBitrateKbps -SplitMode -WhatIf -ExitWithCode` |
| `Search-Logs.ps1` | `-Root -Keyword -Status -Profile -MediaType -RecordType -FailuresOnly -Since -Last -ExportCsv` |
| `Add-VideoThumbnail.ps1` | `-Path -Recurse -Include -Percent -MaxEdge -Quality -Overwrite -DecodeVerify -SidecarDirectory -ReportPath` |
| `Repair-ResumeManifest.ps1` | `-Path -Kind -NoBackup -ReportPath -FollowLegacyDirs` |
| `Benchmark-Profile.ps1` | `-InputFile -Profile -Encoder -Preset -SampleSeconds -Start -OutputDirectory` |
| `Invoke-Benchmark-Sweep.ps1` | `-InputFile -Profile -Pools -FrameThreads -SampleSeconds -Repeat -Vmaf` |
| `Benchmark-Image-Profile.ps1` | `-InputPath -Profile -TargetFormat -Quality -MaxLongEdge -AlphaBackground -SampleLimit` |
| `Measure-Gpu-Counters.ps1` | `-DurationSeconds -IntervalSeconds -ProcessName -ThermalProbeCommand -NoThermal -FollowProcessId -FollowProcessName -FollowGraceSeconds` |

完整参数、默认值与行为边界见 `README.md` 的参数表；状态含义与排错见 `docs/USAGE.md`。

这张表只列常用参数（没列到不等于不能传）。`-ExitWithCode` 只在三个引擎与 `Add-VideoThumbnail.ps1` 上；`Run-NightBatch.ps1` 没这个开关——包装脚本一律按批次结果给退出码（见上文退出码表）。

## 重叠校验（V3.29.142）

- 引擎开关 `-OverlapVerify` 默认关闭；队列侧对应 `BatchSettings.VideoOverlapVerify`（默认 false，开启才派发）、TUI `F10` 第 13 项「重叠校验」、夜间批处理 `Run-NightBatch.ps1 -OverlapVerify`。
- 仅 `amf-hevc` + 完整解码校验 + 非末文件生效；x265/`-NoDecodeVerify`/末文件仍同步。校验完成即在下一文件编码循环里提前 join 发布，队列进度不回退。
- 资源取舍：4K 校验峰值约 378 MB 叠加在编码进程上，`-VerifyThreads` 默认 4；要省资源保持关闭。