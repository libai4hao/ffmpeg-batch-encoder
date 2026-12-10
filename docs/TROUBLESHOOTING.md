# 排障手册：一个文件"为什么没出产物"

这份文档只讲一件事：**拿到"某个文件没产出/被跳过/失败了"的报告，按固定顺序把原因定位到具体一行日志**。
日志在哪、每个状态码是什么意思、预检与门槛的关系、以及 2026-12-06 那次 4K60 源被判跳过的完整复盘，都在这里。

先记住一条：**产物没出现，不等于它没被处理过。** 这个工具里"没处理"和"处理完主动丢弃"是两件完全不同的事，代价也差一个数量级。

## 1. 先分清它属于哪一类

| 现象 | 在哪看 | 说明 |
|---|---|---|
| 队列里根本没这一条 | 队列界面 / `fbe-queue status` / `queue-events.jsonl` | 没进批次：导入阶段就被拒（见 §4），引擎从未启动，不产生代价 |
| 有这一条，终态是"跳过" | 列表行的 `跳过：…`、`report-*.csv` 的 `Status=SKIPPED_*`、`SkipReason` 列 | 进了批次但主动不发布：源文件原样保留。可能已经完整编码过（见 §6） |
| 有这一条，终态是"失败" | `失败：{文件名} \| 原因：…` 行、`Status=FAILED` | 真失败：探测失败、磁盘空间不足、编码/校验出错、超时被杀 |
| 成功但产物不在预期位置 | 成功行末尾的 `输出=` | 输出方式（source / external）与镜像根决定落点，见 §5 |

## 2. 四层证据链，按顺序看

一切都靠 `jobId`（队列）和 `runId`（引擎）串起来，两者都写进各自的日志里。

1. **队列层**：`<队列日志根>\queue-<jobId>.log`，以及状态目录里的 `queue-events.jsonl`（8 MiB 轮转）。
   这里能回答"什么时候派发的、用的什么模式与参数、引擎退出码是多少"。
2. **作业层**：`<队列日志根>\jobs\<jobId>\`，队列把引擎日志钉在这里（V3.25.15 起引擎不再往输出目录写 `_logs`）。
   内含 `batch-<runId>.log`、`events-<runId>.jsonl`、`report-<runId>.csv`、`summary-<runId>.json`、`ffmpeg-<runId>\`。
3. **引擎层**：直接调脚本时落在 `<引擎日志根>\<video|image|audio>\<runId>\`（`-LogDirectory` 可改；`-Plan`/`-WhatIf` 走 `%TEMP%`）。
4. **FFmpeg 层**：`ffmpeg-<runId>\<序号>_<文件名>.ffmpeg.log` 是那个文件的完整 stderr。引擎层的结论解释不了时，才下钻到这里。

> 队列日志根的默认值是 `%LOCALAPPDATA%\FFmpegBatchEncoder\logs`；V3.29.11 起可在 TUI 的 `F10` 第 12 项（或 `--log-dir`）改并记住。改过之后，先确认自己看的是**当前**那个根。

## 3. 一条命令链（替换尖括号里的值）

```powershell
# 1) 队列层面：这个文件进没进、什么时候派发、jobId 是多少
fbe-queue status
Select-String -Path '<队列日志根>\queue-events.jsonl' -Pattern '<文件名片段>' | Select-Object -Last 10

# 2) 作业层面：逐文件结论在 CSV 里，出错先看 Status + SkipReason 两列
Import-Csv '<队列日志根>\jobs\<jobId>\report-*.csv' |
    Where-Object { $_.Source -like '*<文件名片段>*' } |
    Select-Object Status, SkipReason, SourceMB, OutputMB, ReductionPercent

# 3) 作业日志里那三行（V3.29.11 起格式固定，直接按前缀捞）
Select-String -Path '<队列日志根>\jobs\<jobId>\batch-*.log' -Pattern '^(成功|跳过|失败)：' |
    Where-Object { $_.Line -like '*<文件名片段>*' }

# 4) 结构化事件：机器可读的同一件事
Select-String -Path '<队列日志根>\jobs\<jobId>\events-*.jsonl' -Pattern 'file-skipped-low-gain|file-failed|file-success'
```

`Search-Logs.ps1` 能一次跨批次查上面这些（`-Status` / `-Keyword` / `-Source` / `-FailuresOnly` / `-IncludeFFmpegLogs`），
查历史问题时比手写 `Select-String` 省事；它默认读引擎日志根，读队列作业目录要显式给 `-Root`。

## 4. 判定树：没进批次（一条日志都没有）

按这个顺序排除，前一条命中就不用往下走：

1. **扩展名不在白名单**：`.mp4/.mkv/.mov/...` 之外的一律不收；`-ExcludeAmbiguousExtensions` 会额外排掉 `ts/mts/mpe`。
2. **是本工具自己的产物**：`*.hevc.mp4`、`*.optimized.*`、`*.archive.flac` 被当成产物排除，不重复压。
3. **稳定判定没过**：文件还在被写入（复制/下载中）。等它静下来，或用 `--force-unstable` 强制收（会在界面上单独记账）。
4. **重复**：同一路径已在队列里。
5. **类型锁**：当前批次锁了视频，拖进来的图片会被按项拒绝（混合模式除外）。
6. **输出方式未设置**：这时入队会被直接拒绝并说明怎么设，不会"加进去了却派发不出来"。

一个已知坑：`fbe-queue preflight` 在**未设模式 / 输出根为空 / 输出根不可写**时会直接返回 0 个文件（报告里 `Blocking` 非空即提前返回）。
看到"预检 0 个候选"先看阻塞项，别据此判断"扫描丢了文件"。

## 5. 判定树：进了批次，但终态不对

- **`SKIPPED_EXISTS` / `SKIPPED_UNTRACKED_EXISTING` / `SKIPPED_STALE_EXISTING`**：输出位置已有产物（有/无/不匹配 sidecar）。不是故障，是续跑保护；`SKIPPED_STALE_EXISTING` / `SKIPPED_INVALID_EXISTING` 要重压加 `-Overwrite`（队列 `--overwrite`），`SKIPPED_UNTRACKED_EXISTING` 在输出到源目录时加 `-Overwrite` 也不覆盖（可能是同名源文件）：要么先删掉那一个产物，要么显式加 `-ReplaceUntracked`（源文件仍只读）。
- **`SKIPPED_NOT_SMALLER`**：压完不划算，主动不发布。原因列形如 `GAIN_BELOW_THRESHOLD: source=… output=… gain=…% threshold=…% retries=N`。
  `gain` 为负就是"压完反而更大"；`retries=N` 表示已经自动更激进重试过 N 次仍不达标（V3.29.11）。
- **`SKIPPED_ESTIMATED_LOW_GAIN`**：只在你显式加了 `-SkipIfEstimatedGainBelowThreshold` 时才会出现——按采样预估就放弃，连编码都没开始。
- **`SKIPPED_HDR` / 隔行 / `SKIPPED_UNSUPPORTED` 一类**：能力或策略性跳过，原因里会写明是哪一条。换 `-Encoder x265` 或接受跳过。
- **`FAILED` 且原因含"输出磁盘可用空间不足"**：引擎要求输出盘剩余空间 ≥ 源文件大小（源要大文件时这条很容易踩到，尤其中间产物也是 GB 级）。
- **`FAILED` 且原因含"解码校验"**：产物能编出来但解不干净。看 FFmpeg 层日志定位是视频流还是音频流；音频流问题可试 `-AudioFallback reencode`。
- **成功行给了 `输出=` 但你在别处找**：`-OutputMode source` 产物写在源目录的 `<base>.hevc.mp4`（源文件不动，"输出到源目录"不等于"覆盖源文件"）；`external` 是"输出根 + 源相对路径"，镜像根在列表模式下由 `-MirrorRoot` 固定。

## 6. 关键区分：预估不达标 ≠ 跳过

编码前的采样预估（`处理前预估` + 可能的 `preflight-low-gain-risk`）**只告警，不拦**。
默认行为是"照编，编完按真实体积判"——因为采样误差实测有 0.8–1.25 倍，靠预估拦会误杀真能压小的片子。
所以"日志里已经警告过要亏，却还是跑了 5 分钟"是设计如此，不是 bug；要改这个行为只有两条路：

- 显式 `-SkipIfEstimatedGainBelowThreshold`：预估不达标就早停（省时间，但可能误杀）。
- V3.29.11 起的默认路径：照编，编完先按真实体积判一次，不达标就**换更激进的参数重试**（`-LowGainRetries`，默认 2），
  只有重试也用尽还不达标才真跳过。`-LowGainRetries 0` 恢复旧行为。

## 7. 案例复盘：4K60 源"直接被跳过"（2026-12-06）

**现象**：`羽川翼_1.mp4` 在队列里被判跳过，用户感知是"它根本没跑"。

**证据链**（全部来自日志，未改任何文件）：

| 环节 | 事实 |
|---|---|
| 派发 | `jobId 7a451ce68d6d41b09cd63765c6259b8e`，`video-movie`，`-OutputMode source`，`-AmfQpI 22 -AmfQpP 24` |
| 源 | H.264 Main，4096×2160 @59.94，约 52 Mbps，276.79 s，1,740.18 MB，无 attached_pic |
| 预估 | `预计输出 1,659.70 MB | 预计缩减 4.62%`，随后 `[WARN] 预估压缩收益低于门槛`，但 `skipIfEstimatedGainBelowThreshold=False`，继续 |
| 实跑 | 完整编码 + 完整解码校验，共 5 分 24 秒 |
| 结果 | 产物 1,960.35 MB > 源 1,740.18 MB，收益 **-12.65%**，门槛 5% |
| 判定 | `SKIPPED_NOT_SMALLER`（`GAIN_BELOW_THRESHOLD: …`），不发布、源文件字节与 mtime 不变 |

**根因**：movie 档固定的 AMF CQP 22/24 在这种"高码率 4K60 游戏/动画录制"源上产出比特率约 57 Mbps，比源还高。
判定逻辑本身没错（不发布是对的），错的是**发现得太晚**：白跑一次完整编码 + 校验。

**修法与实测**（V3.29.11）：编码结束后先按真实体积判一次，不达标就 QP +4（22/24 → 26/28）重编到另一个临时文件，
真的更小才替换。同一个文件实测：

```text
收益不足（1,740.18 MB → 1,960.35 MB，-12.65%，门槛 5%），自动更激进重试 1/2：AMF QP 22/24 → 26/28
重试产物更小（1,960.35 MB → 841.28 MB，收益 51.66%），已替换当前产物
成功：xxx.hevc.mp4 | 压缩率 51.66%（1,740.18 MB → 841.28 MB，压缩比 2.068:1）| … | 验证=FULL_DECODE
```

**得到的三条通用经验**（后续排障直接套）：

1. "跳过"要先看 `retries=` 与 `跳过（收益不足）` 行里的体积变化，才能分清"没试"和"试过了不行"。
2. 预估只用来排期，不用来下结论；结论只来自真实体积。
3. 同一份源换参数重跑时，一定输出到**另一个目录**，别在原目录上验证（否则 `SKIPPED_EXISTS` 会把结论搅乱）。

## 8. 标准复现动作（怀疑回归时）

```powershell
# 1) 用列表模式锁定单个文件，输出与日志都指到临时目录
$dir = '<临时目录>'
Set-Content -LiteralPath "$dir\input.txt" -Value '<源文件绝对路径>' -Encoding utf8

# 2) 关掉自动重试，复现"旧版行为"：能复现说明不是重试掩盖了问题
.\Compress-Video.ps1 -InputListPath "$dir\input.txt" -OutputMode external -OutputPath "$dir\out" `
    -Profile movie -AmfQpI 22 -AmfQpP 24 -MinGainPercent 5 -LowGainRetries 0 `
    -LogDirectory "$dir\logs" -ExitWithCode

# 3) 再开默认重试，确认新链路：events 里应有 low-gain-retry 与（可能的）low-gain-retry-adopted
Select-String -Path "$dir\logs\events-*.jsonl" -Pattern 'low-gain-retry'

# 4) 只想看判定、不想编码：-Plan 打印每文件的决策（不调 ffmpeg、不写产物）
.\Compress-Video.ps1 -InputListPath "$dir\input.txt" -OutputPath "$dir\out" -Plan
```

判断"是不是回归"的三个对照：

- **参数对照**：`events-*.jsonl` 里 `batch-start` / `batch-start-guard` 的 `minGainPercent`、`lowGainRetries`、`coverPolicy` 是否与预期一致（这三项就是当次生效的策略）。
- **行为对照**：`-LowGainRetries 0` 能否复现旧结论；能复现且差异只在"新逻辑多了一次重试"，就是新功能而非回归。
- **源文件对照**：引擎从不修改源。跑完源文件的字节数与 mtime 应完全不变；变了说明问题不在编码策略，而在路径/覆盖逻辑。

## 9. 日志本身出问题

- **找不到日志**：确认 `-LogDirectory` / `--log-dir` / TUI `F10` 第 12 项里记住的值；`-Plan` 与 `-WhatIf` 走 `%TEMP%`。
- **目录建不出来**：会降级到 `%TEMP%\ffmpeg-batch-encoder-<engine>-logs-<runId>`，并写 `log-dir-fallback` 事件（V3.29.60 起三个引擎都有）。**降级只影响日志**：清单仍读写 `-ManifestDirectory`（或产物旁 sidecar），不会跟着日志搬进临时目录。
- **日志被拒绝写入但同用户 pwsh 正常**：受管环境/安全软件可能只拦某个可执行文件的写入；先 `fbe-queue probe "<目录>"` 用同一套探针复测，再判断是目录权限还是进程策略。
- **日志刷屏**：交互进度与结构化进度分开控制，计划任务加 `-NoProgress`；结构化日志仍每 30 秒一条。
## 10. 案例复盘：新编译的 exe 在 C: 上建目录被拒（2026-12-11）

**症状**：刚 `dotnet build` 出来的 `fbe-queue.exe` 跑任何命令都报
`没有访问权限：Access to the path 'C:\...\state' is denied.`（退出码 2），而同一个 shell 里
`New-Item -ItemType Directory` 建同一个路径正常；`--state-dir` 指到 D 盘则一切正常。

**当时试过的排查都不成立**：

- 不是 ACL：`C:\Temp`、`%TEMP%` 的访问控制里当前用户都是 FullControl。
- 不是磁盘满或只读：C: 还有 30 GB，pwsh 与 ffmpeg 在同一目录写得进去。
- 不是管理员权限：当前 shell 是 Medium 完整性、非提权，pwsh 一样写得进去。
- 不是 UAC 虚拟化：exe 是 x64 且带清单，虚拟化只针对 32 位老程序。
- 不是 Defender 受控文件夹访问：`Get-MpPreference` 报 `0x800106ba`（Defender 服务没在跑）。

**决定性对照**（这条一定要做，比猜快得多）：

| 对象 | 写 `C:\Temp\...` | 说明 |
|---|---|---|
| 当前 shell（pwsh 7） | 成功 | 排除目录权限与磁盘问题 |
| `ffmpeg`（同一 shell） | 成功 | 排除"子进程一律被拦" |
| **旧发布版 exe**（12-08 构建） | 成功 | **同一份源码、同一个 162304 字节的可执行头** |
| **当天新构建的 exe** | 被拒 | 差别只有文件哈希与时间戳 |

于是结论落到**安全软件按"文件哈希 + 信誉"做应用程序控制**上：这台机器装了卡巴斯基反病毒
（`root\SecurityCenter2` 里能看到），新编译的未签名 exe 落进受限组，C: 上的写入被拦；
旧 exe 早前已被信任，所以能写。`D:` 上的写入没被拦，是因为受限规则只覆盖了系统盘/受保护位置。

**处置**：

1. 日常最省事的一条——**队列实验的状态/日志/产物目录一律放 D 盘**（`--state-dir` / `--log-dir` / `--out`），
   不要图省事塞 `%TEMP%`。
2. 想让新构建也能写系统盘，把那次的 exe 加进杀软的受信任列表（每次重新构建后哈希会变，需要再加一次）。
3. 判断"是策略还是代码"只用上表那四行：只要**旧 exe 能写、新 exe 不能写**，就与代码无关，别去翻 ACL。
