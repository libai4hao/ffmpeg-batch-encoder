# 快速使用（5 分钟）

三个入口做的是同一件事，按习惯挑一个：**脚本直调**（一条命令跑完就结束）、**CLI**（`fbe-queue` 一行入队，适合批处理 / 计划任务）、**TUI**（常驻队列，适合一边丢文件一边跑）。参数全表和设计取舍在根 `README.md`，按场景的详细用法在 `docs/USAGE.md` 与 `docs/CLI-AND-TUI-USAGE.md`；本文只解决「第一次怎么跑起来」。

前置：

| 需要                                                  | 用途                    | 检查                             |
| --------------------------------------------------- | --------------------- | ------------------------------ |
| PowerShell 7（`pwsh`）                                | 三个引擎脚本要求 7.0+，5.1 不支持 | `pwsh -v`                      |
| FFmpeg + FFprobe 在 PATH                             | 视频、音频                 | `.\Test-Environment.ps1`       |
| libvips（`D:\Tools\vips\bin\vips.exe` 或 `-VipsPath`） | 仅图片                   | `.\Test-Image-Environment.ps1` |
| .NET SDK 10                                         | 仅队列前端（`queue/`）        | `dotnet --version`             |

## 1. 三步就够：任务 → 模式 → 输出方式

`fbe-queue` 只需说清两件事：**模式**（干什么）、**输出方式**（产物放哪），然后给路径就入队：

```powershell
fbe-queue movie "D:\Videos\2026" --out "D:\Encoded\2026"   # 视频·电影 → 镜像到输出根
fbe-queue video "D:\Videos\2026" --here                    # 视频·实拍 → 输出到源目录（产物另起名，源文件不动）
fbe-queue image "D:\Photos\2026" --out "D:\Photos-Out"     # 图片·照片
fbe-queue audio "D:\Music\In"    --out "D:\Music\Out"      # 音频·归档
```

- 第一个位置参数就是模式，不必写 `add --mode …`；模式名见下面的表，Id 和短名都认（`movie` 等于 `video-movie`，`电影` 也行）。
- 输出方式二选一：`--out <目录>` 镜像到输出根；`--here` 输出到源目录（产物另起名，源文件不动）。两个都不给就沿用上次的设置；但**单独给了模式**（没带 `--out` / `--here`）时输出方式会被清空，要求重新确认（V3.25.16）。
- 已有 TUI 在跑时，这条命令通过命名管道交给同一个实例，不会起第二个写入者。

## 2. TUI：`fbe-queue`

```powershell
# 打包发布（文档契约 + 构建 + 组装 + 冒烟自检一条命令）
.\Publish-Queue.ps1 -Destination 'D:\Tools\fbe' -Force
& 'D:\Tools\fbe\fbe-queue.exe'
```

只想从源码直接跑（开发时）：`dotnet build .\queue\src\Fbe.Tui\Fbe.Tui.csproj -c Release`，然后 `.\queue\src\Fbe.Tui\bin\Release\net10.0\fbe-queue.exe`。发布脚本会写 `fbe-repo.txt` 指回仓库，并在安装目录里的 exe 上跑一遍 231 项自检；细节见根 `README.md` 的「构建与发布」。

启动后按三步走：**F6 选模式**（列表，↑↓ + Enter）→ **F10 设置页**（第一项就是输出位置：输出到源目录 / 指定目录）→ 直接落在**添加状态**，粘贴路径回车入队 → **F5 预检**（卡上 Enter 开跑）。第一次启动时如果还没选过模式，会直接把模式列表摆出来；**输出位置按类型各记一份**（V3.28.6）：换回用过的类型直接沿用上次的根，只有该类型第一次用、或混合输入各类型记的根不一致时才问一次。

加文件只是排队，**不会自己开跑**。`F5` 不再是"按了就跑"（V3.28.4）：先对当前待处理段跑一次引擎 `-Plan`，把结论摆成一张卡——模式、输出位置、视频/图片/音频计数、GPU/CPU/跳过、源体积与预计耗时（含口径）、最多三条警告与阻塞项。**卡上 `Enter` 才真的派发，`Esc` 先改设置**；有阻塞项时 `Enter` 不会开跑，再按一次 `F5` 也绕不过去。预检之后又追加了文件，下次 `F5` 会重跑一遍。`F5` 前还会先验目标目录
（输出到源目录）能不能建子目录——不能就不派发，直接把路径和改法打出来（换 `--out <可写目录>`）；
这样不会出现"8 个段各失败一次、界面上只写 result.json 缺失"的情况。

装在哪也有讲究：把 `fbe-queue.exe` 放在**仓库外**（本机是 `D:\Tools\fbe\`，靠旁边的 `fbe-repo.txt` 指回仓库）。
放在仓库目录里运行时，本机会拦掉对媒体目录的写入，`F5` 会直接报"输出目录不可写"。
想先确认某个目录到底能不能写，跑 `fbe-queue probe "<目录>"` 就行。

`--state-dir` / `--log-dir` 默认在 `%LOCALAPPDATA%\FFmpegBatchEncoder\` 下。若该位置不可写（受管环境常见），程序会自动依次退到 `%APPDATA%`、用户目录、`%TEMP%`，最后退到**程序目录旁的 `.fbe-queue\`**，并把实际使用的路径打在启动信息里；也可以用 `--state-dir` / `--log-dir` 自己指定。日志目录也可以在 TUI 的 `F10` 第 9 项里改，改完会记住，之后不给 `--log-dir` 也按它走。注意状态目录决定「看到的是哪个队列」，换目录等于换一个队列。

| 功能键            | 字母        | 作用                                       |
| -------------- | --------- | ---------------------------------------- |
| `Enter` / `F2` | `a`       | 添加文件 / 文件夹（也可把文件拖进终端窗口，等于粘贴路径）           |
| `F6`           | `m`       | 选模式（列表：实拍 / 电影 / 动漫 / MMD / 图片 / 音频 / 混合，数字键可直选）   |
| `F10`          | `o`       | 设置页：输出位置 / 冲突策略 / 顺序策略 / 分块·线程·验证超时 / 封面策略 / 低收益重试 / 温度保护 / GPU 利用率 / 后续文件降档 / 预估采样 / 重叠校验 / 日志保存路径（字母 `o` 仍直接开输出） |
| `F5`           | `s`       | 预检并弹卡（`Enter` 才开跑；路径输入行开着也能按；空队列会提示先加文件；有阻塞项或目标目录不可写会拦住并说明改法） |
| `F7`           | `p`       | 暂停 / 继续（只停派发下一段，当前 FFmpeg 不受影响）          |
| `F8` / `F9`    | `c` / `C` | 取消当前段 / 取消整批（F9 要按两次，3 秒内生效）              |
| `F3`           | `r`       | 重试失败、中断、取消的段                             |
| `F4`           | `x`       | 清理已完成项（不删媒体、sidecar、报告）                  |
| `F1`           | —         | 按键帮助（键位表 + 当前状态下的注意事项）                   |
| `F12`          | `q`       | 退出                                       |

中文输入法激活时单字母会被候选栏吞掉，日常用功能键；路径输入行直接粘贴或拖入不受影响。TUI 已关闭鼠标捕获，可以直接拖选复制；整屏抄走按 `Ctrl+Y`（`F11` 在 Windows Terminal 里是全屏，会被终端抢走）。输入行开着时功能键仍然有效：`F5` 会先把框里的路径提交掉，再开始派发；`Esc` 取消输入。选择面板开着时字母键不生效（防止误触 `c` / `q` 取消或退出），只用 `↑↓` / 数字 / `Enter` / `Esc`。

### 模式（预设）对照

模式把「用哪个引擎、哪套 profile、多高收益门槛」打包成一个名字，只影响**之后新建**的批次（已入队的批次设置已锁定）。

| 模式            | 短名                    | 引擎                   | 参数                                    |
| ------------- | --------------------- | -------------------- | ------------------------------------- |
| `video`       | `live` / `实拍`         | `Compress-Video.ps1` | `-Profile live`，收益门槛 5%，AMF QP 24/26    |
| `video-movie` | `movie` / `电影`        | 同上                   | `-Profile movie`，收益门槛 5%，AMF QP 22/24   |
| `video-mmd`   | `mmd`                 | 同上                   | `-Profile mmd`，收益门槛 5%，AMF QP 24/26     |
| `video-anime` | `anime` / `动漫`        | 同上                   | **已定稿（V3.29.4）**：沿用 `-Profile movie`、AMF QP 22/24；VMAF 扫描见 `docs/2026-12-06-anime-params.md` |
| `video-anime-archive` | `anime-archive` / `动漫归档` | 同上                   | **钉 x265（V3.29.117）**：-Profile movie、不传 AMF QP；四点取样曲线显示 1080p 高码率源上同质量省四成体积，慢 5–10 倍 |
| `image`       | `photo` / `照片`        | `Compress-Image.ps1` | `-Profile photo -TargetFormat Source` |
| `audio`       | `archive` / `音频`      | `Compress-Audio.ps1` | `-Preset archive`，收益门槛 2%             |
| `mixed`       | `mix` / `混合`          | 三类各走各的               | 视频 `live` / 图片 `photo` / 音频 `archive` |

模式是**数据**，不是代码：改 `queue/modes.json` 就能调 profile、收益门槛、编码器与 AMF QP，
不用改 C#。文件缺失或写坏时回退到代码内置的同一份默认值，队列照常启动。

AMF QP 只在 GPU（AMF 走 CQP）路径上生效；x265 的质量由 profile 自带的 CRF 决定。
电影 22/24 是当前取值，待 VMAF 扫描复核。`amf-hevc` 不被接受为默认编码器：
强制 AMF 会让 10-bit 源整片 `SKIPPED_AMF_10BIT`，而电影/动漫素材里 10-bit 很常见。

模式只决定风格，不决定位置：输出方式由 `--out` / `--here`（或 F10）单独定。选 `video` 模式后拖进图片，图片会被逐项拒绝并提示切模式，而不会把整批视频一起打回。

## 3. 脚本直调：一条命令

```powershell
# 视频：先看计划（只扫描、判定、打印，不编码）
.\Compress-Video.ps1 -InputPath "D:\Videos\2026" -OutputPath "D:\Encoded\2026" -Profile live -Recursive -Plan

# 视频：正式跑（默认 auto：8bit SDR 走 AMF，10bit 走 x265；编码前打印 ETA 与预估体积）
.\Compress-Video.ps1 -InputPath "D:\Videos\2026" -OutputPath "D:\Encoded\2026" -Profile live -Recursive

# 图片：默认 photo 档，目标格式跟随源（Source），自动摆正与 alpha 摆平
.\Compress-Image.ps1 -InputPath "D:\Photos\2026" -OutputPath "D:\Photos-Out" -Profile photo

# 音频：无损源归档成 FLAC（有损源直接 SKIPPED_ALREADY_LOSSY，绝不做有损→有损）
.\Compress-Audio.ps1 -InputPath "D:\Music\In" -OutputPath "D:\Music\Out" -Preset archive
```

- `-Profile`：视频 `live` / `movie` / `mmd`；图片 `photo` / `graphics`。
- 干跑：视频 `-Plan`，图片 / 音频 `-WhatIf`。
- 产物默认镜像到 `-OutputPath`（external）；想让产物落在源目录（不同文件名，也不覆盖源）用 `-OutputMode source`。
- 退出码：`0` 正常、`1` 有 FAILED、`2` 没找到输入、`90` 队列取消。跨进程取值加 `-ExitWithCode`。

## 4. 脚本常用的几个开关

```powershell
# 按内容换档
.\Compress-Video.ps1 -InputPath "D:\Movies" -OutputPath "D:\Movies-Out" -Profile movie -Recursive
.\Compress-Video.ps1 -InputPath "D:\MMD"    -OutputPath "D:\MMD-Out"    -Profile mmd  -Recursive

# 产物写在源目录旁：<base>.hevc.mp4 / <base>.optimized.jpg / <base>.archive.flac
.\Compress-Video.ps1 -InputPath "D:\Videos\In" -OutputMode source -Recursive

# 关掉收益门槛（默认至少缩减 5% 才发布；关闭后变大也发布，只告警）
.\Compress-Video.ps1 -InputPath "D:\Videos\In" -OutputPath "D:\Out" -MinGainPercent 0 -Recursive

# 压完比源大 / 省不到门槛时，默认会自动换更激进的参数再试最多 2 次；不想要重试就关掉
.\Compress-Video.ps1 -InputPath "D:\Videos\In" -OutputPath "D:\Out" -LowGainRetries 0 -Recursive

# 源里本来有封面：默认沿用（keep）；要抽帧覆盖掉源封面就显式指定
.\Compress-Video.ps1 -InputPath "D:\Videos\In" -OutputPath "D:\Out" -CoverPolicy overwrite -Recursive

# 日志/报表落点（不给就用 %LOCALAPPDATA%\FFmpegBatchEncoder\logs\video\<runId>）
.\Compress-Video.ps1 -InputPath "D:\Videos\In" -OutputPath "D:\Out" -LogDirectory "D:\Logs\fbe" -Recursive

# 图片换格式 / 换档；JPEG 目标需给透明底色
.\Compress-Image.ps1 -InputPath "D:\Shots" -OutputPath "D:\Shots-Out" -Profile graphics -TargetFormat WebP
.\Compress-Image.ps1 -InputPath "D:\Logos" -OutputPath "D:\Logos-Out" -TargetFormat JPEG -AlphaBackground "255 255 255"

# 音频三种去向
.\Compress-Audio.ps1 -InputPath "D:\Rec" -OutputPath "D:\Rec-Out" -Preset portable-aac
.\Compress-Audio.ps1 -InputPath "D:\Rec" -OutputPath "D:\Rec-Out" -Preset compact-opus
```

排批处理时加 `-NoProgress`（结构化日志仍每 30 秒一条）；断点续跑不用额外参数，重跑同一条命令即可（已有产物判 `SKIPPED_EXISTS`）。

## 5. 选哪个入口

- **一次跑完就关机** → 脚本直调。
- **要排计划任务、要退出码、要接自己的流水线** → CLI（引擎脚本的 `-ExitWithCode` + `-NoProgress`，或 `fbe-queue` 一行入队）。
- **边挑边跑、要看到队列和进度** → TUI：单类型锁保证一个批次只有一个类型，一次一个文件，产物布局由批次镜像根钉住，跑完自动释放锁。
- **TUI 与 CLI 可以混用**：`fbe-queue add`（或 `fbe-queue movie <路径>`）在 TUI 正在跑时通过命名管道把路径投递给同一个实例，不会起第二个写入者。

## 6. 跑完怎么确认没坏

```powershell
.\Test-Docs-Consistency.ps1                                    # 151 项：文档/代码/版本/计数/发布流程一致性
& 'D:\Tools\fbe\fbe-queue.exe' selftest             # 300 项核心
& 'D:\Tools\fbe\fbe-queue.exe' selftest --engines   # 323 项，含三引擎真实端到端
```

队列自检要写临时目录：`%TEMP%` 不可写时会自动退到程序目录旁的 `.fbe-queue\`（并打印一行提示），所以不用先手动改 `$env:TEMP`——自检里没有任何一处绕开这个工作目录直接写 `%TEMP%`（V3.29.6 修掉了最后一处）。
