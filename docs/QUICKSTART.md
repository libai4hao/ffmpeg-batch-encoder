# 快速使用（5 分钟）

三个入口做的是同一件事，按习惯挑一个：**脚本直调**（一条命令跑完就结束）、**CLI**（脚本的参数组合，适合排进批处理 / 计划任务）、

**TUI**（常驻队列，适合「一边丢文件一边跑」）。参数全表和设计取舍在根 `README.md`，按场景的详细用法在

`docs/USAGE.md` 与 `docs/CLI-AND-TUI-USAGE.md`；本文只解决「第一次怎么跑起来」。

前置：



| 需要                                                  | 用途                    | 检查                             |
| --------------------------------------------------- | --------------------- | ------------------------------ |
| PowerShell 7（`pwsh`）                                | 三个引擎脚本要求 7.0+，5.1 不支持 | `pwsh -v`                      |
| FFmpeg + FFprobe 在 PATH                             | 视频、音频                 | `.\Test-Environment.ps1`       |
| libvips（`D:\Tools\vips\bin\vips.exe` 或 `-VipsPath`） | 仅图片                   | `.\Test-Image-Environment.ps1` |
| .NET SDK 10                                         | 仅 TUI（`queue/`）       | `dotnet --version`             |

## 1. 脚本直调：一条命令



```
# 视频：先看计划（只扫描、判定、打印，不编码）
.\Compress-Video.ps1 -InputPath "D:\Videos\2026" -OutputPath "D:\Encoded\2026" -Profile live -Recursive -Plan

# 视频：正式跑（默认 auto：8bit SDR 走 AMF，10bit 走 x265；编码前打印 ETA 与预估体积）
.\Compress-Video.ps1 -InputPath "D:\Videos\2026" -OutputPath "D:\Encoded\2026" -Profile live -Recursive

# 图片：默认 photo 档，目标格式跟随源（Source），自动摆正与 alpha 摆平
.\Compress-Image.ps1 -InputPath "D:\Photos\2026" -OutputPath "D:\Photos-Out" -Profile photo

# 音频：无损源归档成 FLAC（有损源直接 SKIPPED_ALREADY_LOSSY，绝不做有损→有损）
.\Compress-Audio.ps1 -InputPath "D:\Music\In" -OutputPath "D:\Music\Out" -Preset archive
```



* `-Profile`：视频 `live` / `movie` / `mmd`；图片 `photo` / `graphics`。

* 干跑：视频 `-Plan`，图片 / 音频 `-WhatIf`。

* 产物默认镜像到 `-OutputPath`（external）；想让产物落在源文件旁（不同文件名，也不覆盖源）用 `-OutputMode source`。

* 退出码：`0` 正常、`1` 有 FAILED、`2` 没找到输入、`90` 队列取消。跨进程取值加 `-ExitWithCode`。

## 2. CLI：常改的几个开关



```
# 按内容换档
.\Compress-Video.ps1 -InputPath "D:\Movies" -OutputPath "D:\Movies-Out" -Profile movie -Recursive
.\Compress-Video.ps1 -InputPath "D:\MMD"    -OutputPath "D:\MMD-Out"    -Profile mmd  -Recursive

# 产物写在源目录旁：<base>.hevc.mp4 / <base>.optimized.jpg / <base>.archive.flac
.\Compress-Video.ps1 -InputPath "D:\Videos\In" -OutputMode source -Recursive

# 关掉收益门槛（默认至少缩减 5% 才发布；关闭后变大也发布，只告警）
.\Compress-Video.ps1 -InputPath "D:\Videos\In" -OutputPath "D:\Out" -MinGainPercent 0 -Recursive

# 图片换格式 / 换档；JPEG 目标需给透明底色
.\Compress-Image.ps1 -InputPath "D:\Shots" -OutputPath "D:\Shots-Out" -Profile graphics -TargetFormat WebP
.\Compress-Image.ps1 -InputPath "D:\Logos" -OutputPath "D:\Logos-Out" -TargetFormat JPEG -AlphaBackground "255 255 255"

# 音频三种去向
.\Compress-Audio.ps1 -InputPath "D:\Rec" -OutputPath "D:\Rec-Out" -Preset portable-aac
.\Compress-Audio.ps1 -InputPath "D:\Rec" -OutputPath "D:\Rec-Out" -Preset compact-opus
```

排批处理时加 `-NoProgress`（结构化日志仍每 30 秒一条）；断点续跑不用额外参数，重跑同一条命令即可（已有产物判 `SKIPPED_EXISTS`）。

## 3. TUI：`fbe-queue`



```
dotnet build .\queue\src\Fbe.Tui\Fbe.Tui.csproj -c Release
.\queue\src\Fbe.Tui\bin\Release\net10.0\fbe-queue.exe                  # 启动常驻队列
.\queue\src\Fbe.Tui\bin\Release\net10.0\fbe-queue.exe --mode video --output "D:\Encoded"   # 带模式与输出根启动
.\queue\src\Fbe.Tui\bin\Release\net10.0\fbe-queue.exe add "D:\Videos\2026" --mode video --output "D:\Encoded"
.\queue\src\Fbe.Tui\bin\Release\net10.0\fbe-queue.exe status
```

第一次启动会直接落到「输出目录」输入行：external 模式必须有输出根，否则引擎在派发那一刻才抛错。

填一个目录回车即可；之后按 **F6** 换模式、**F2** 或回车加文件、**F5** 开始。

`--state-dir` / `--log-dir` 默认在 `%LOCALAPPDATA%\FFmpegBatchEncoder\` 下。若该位置不可写（受管环境常见），
程序会自动依次退到 `%APPDATA%`、用户目录、`%TEMP%`，最后退到**程序目录旁的 `.fbe-queue\`**，
并把实际使用的路径打在启动信息里；也可以用 `--state-dir` / `--log-dir` 自己指定。
注意状态目录决定「看到的是哪个队列」，换目录等于换一个队列。



| 功能键            | 字母        | 作用                                       |
| -------------- | --------- | ---------------------------------------- |
| `Enter` / `F2` | `a`       | 添加文件 / 文件夹（也可把文件拖进终端窗口，等于粘贴路径）           |
| `F6`           | `m`       | 循环切换模式（视频・实拍 → 视频・电影 → 视频・MMD → 图片 → 音频） |
| `F10`          | `o`       | 设置输出目录（自动建目录，写进默认设置）                     |
| `F5`           | `s`       | 开始派发（没设输出根时会被拦下并跳到 F10 的输入行）             |
| `F7`           | `p`       | 暂停 / 继续（只停派发下一段，当前 FFmpeg 不受影响）          |
| `F8` / `F9`    | `c` / `C` | 取消当前段 / 取消整批                             |
| `F3`           | `r`       | 重试失败、中断、取消的段                             |
| `F4`           | `x`       | 清理已完成项（不删媒体、sidecar、报告）                  |
| `F12`          | `q`       | 退出                                       |

中文输入法激活时单字母会被候选栏吞掉，日常用功能键；路径输入行直接粘贴或拖入不受影响。

### 模式（预设）对照

模式把「用哪个引擎、哪套 profile、多高收益门槛」打包成一个名字，只影响**之后新建**的批次（已入队的批次设置已锁定）。



| 模式            | 引擎                   | 参数                                    |
| ------------- | -------------------- | ------------------------------------- |
| `video`       | `Compress-Video.ps1` | `-Profile live`，收益门槛 5%               |
| `video-movie` | 同上                   | `-Profile movie`，收益门槛 5%              |
| `video-mmd`   | 同上                   | `-Profile mmd`，收益门槛 5%                |
| `image`       | `Compress-Image.ps1` | `-Profile photo -TargetFormat Source` |
| `audio`       | `Compress-Audio.ps1` | `-Preset archive`，收益门槛 2%             |

模式只决定风格，不决定位置：输出根始终由 `--output` / F10 单独指定（`OutputMode=source` 时不需要输出根）。

选 `video` 模式后拖进图片，图片会被逐项拒绝并提示切模式，而不会把整批视频一起打回。

## 4. 选哪个入口



* **一次跑完就关机** → 脚本直调。

* **要排计划任务、要退出码、要接自己的流水线** → CLI（`-ExitWithCode` + `-NoProgress`）。

* **边挑边跑、要看到队列和进度** → TUI：单类型锁保证一个批次只有一个类型，一次一个文件，

  产物布局由批次镜像根钉住，跑完自动释放锁。

* **TUI 与 CLI 可以混用**：`fbe-queue add` 在 TUI 正在跑时通过命名管道把路径投递给同一个实例，不会起第二个写入者。

## 5. 跑完怎么确认没坏



```
.\Test-Docs-Consistency.ps1                                    # 25 项：文档/代码/版本/计数一致性
.\queue\src\Fbe.Tui\bin\Release\net10.0\fbe-queue.exe selftest           # 38 项核心
.\queue\src\Fbe.Tui\bin\Release\net10.0\fbe-queue.exe selftest --engines # 56 项，含三引擎真实端到端
```

队列自检要写临时目录：`%TEMP%` 不可写时会自动退到程序目录旁的 `.fbe-queue\`（并打印一行提示），
所以不用先手动改 `$env:TEMP`。