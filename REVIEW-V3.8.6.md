# V3.8.6 复核与优化报告

## 总体结论

项目整体结构完整，已经具备多分辨率处理、HDR/格式保护、断点清单、逐文件报告、进度/ETA、日志检索和音频/字幕/旋转专项回归。本轮没有发现需要推翻编码架构的理由；发现的主要问题集中在 **Benchmark 与正式压制口径不一致、短样片统计边界、输出时长校验过松、回归失败现场清理**。这些问题已在 V3.8.6 修订。

本轮刻意不改变 CRF、preset、x265 AQ/psy-rd、线程池、AMF QP、音频策略或 sidecar 版本，避免在缺少主机 A/B 画质/速度数据时引入新的质量基线。

## 本轮修复

| 优先级 | 项目 | 修订 |
|---|---|---|
| 高 | Benchmark 旋转/SAR | 与主脚本对齐 90°/270° 旋转几何、SAR 反转、显示宽高比和限高偶数尺寸 |
| 高 | Benchmark 输入边界 | 只接受 SDR 8-bit 4:2:0；拒绝 10-bit、4:2:2、4:4:4、HDR/DV 和无法确认的 BT.2020 SDR 标记 |
| 高 | 短片样片时长 | 默认 5 分钟起点无法提供完整样片时回退 0 秒；显式起点越界报错；截取时长不超过源文件剩余时长 |
| 高 | FPS 统计 | 优先用 FFmpeg 最终 frame 计数除以实际耗时，CSV 同时记录帧数和实际样片长度 |
| 中 | 正式输出时长校验 | 容差调整为 `min(2s, max(20ms, 一帧时长, 源时长×0.1%))`；若源 FPS 未知则使用 100ms 帧容差，减少短片被截断却通过校验的风险 |
| 中 | 扫描扩展名 | 增加 M2T/MTS/MPEG/3GP/VOB/OGV/MXF/ASF/F4V 等常用后缀 |
| 中 | Benchmark 进程生命周期 | 中断/异常时结束 FFmpeg 子进程；即使 stderr 写日志失败也会 Dispose 进程和停止计时器 |
| 中 | Benchmark 命名与回归 | run ID 加短 GUID；新增 `Test-Benchmark-Profile.ps1` |
| 中 | 文件名回归失败现场 | 失败时保留现场；显式 WorkDirectory 只有添加 `-CleanupWorkDirectory` 才在成功后清理；新增 MTS/MPEG/3GP 文件名覆盖 |
| 中 | 文档准确性 | 明确 `SKIPPED_EXISTS` 的校验不等于每次续跑完整解码；扩展名识别不保证具体封装/流一定能转换为 MP4 |

## 实际验证

**已完成（当前容器）**

- FFmpeg/FFprobe 7.1.5 + libx265 命令级烟测。
- 生成 1920×1080、10fps、4 秒 SDR 片源并写入 90° display-matrix；FFprobe 读回 rotation=90。
- 按与主脚本相同的 90° 旋转/SAR/MaxHeight 几何计算编码，输出经 FFprobe 确认为 **606×1080、yuv420p、4.000 秒、40 帧**。
- 生成 `yuv422p` 输入，FFprobe 确认其像素格式，Benchmark 实现会在编码启动前拒绝此类输入。
- 将 MP4 测试字节流分别改名为 `.mts`、`.mpeg`、`.3gp`，FFprobe 均可探测到容器；这只验证扫描后探针可识别，不代表这些扩展名对应的所有实际容器都可无损压成 MP4。
- 检查了 PowerShell 文件编码/换行及关键实现与 README 的一致性。

**尚未完成（需要 Windows 11 + PowerShell 7）**

当前审查容器没有 `pwsh` 或 Windows PowerShell，因此不能声称 PowerShell 集成回归已通过。需要在目标 Windows 主机执行：

```powershell
.\Test-Environment.ps1
.\Test-Regression.ps1
.\Test-Audio-Subtitles-Rotation.ps1
.\Test-Filename-Punctuation.ps1
.\Test-Benchmark-Profile.ps1
```

RX 6650 XT 的 AMF 设备初始化与实际编码、长时间负载、温度/功耗及吞吐仍需在目标主机验证；当前命令级烟测只验证 libx265 处理链。

## 需要保留的已知限制

1. Benchmark 仅测 SDR 8-bit 4:2:0 视频编码，不代表 Main10、音轨/字幕处理或 AMF 实际性能。
2. 源文件身份指纹基于文件名、大小和修改时间，不是完整内容 SHA-256；极少数“内容变了但大小与时间戳保持不变”的源可能无法被识别。
3. Benchmark/正式脚本进度读取仍为同步逐行读取，未加入单文件超时 watchdog；异常中断时现在会尝试终止 Benchmark 子进程，但正式主脚本的卡死检测仍是后续改进项。
4. `field_order=unknown` 仍按逐行处理并记录警告，没有对全部素材执行昂贵的 `idet` 深探测。
5. 被扩展名识别不等于该封装/内部流一定支持 MP4 输出；额外视频轨、位图字幕、data、附件等按项目既有策略会被丢弃并记日志，重要素材需先核对报告。
6. 新增扩展名只扩大扫描范围，不会改变当前 HEVC Main/Main10 与 HDR/隔行/像素格式保护策略。

## 与用户机器的建议

针对 i5-13400F + RX 6650 XT，先用目标机器在相同片段上分别跑 x265 Benchmark 和 AMF Benchmark，再跑整套 PowerShell 回归。不要直接拿本容器的 libx265 帧率外推 RX 6650 XT AMF 性能。实际夜间批次估算应按 Live/Movie/MMD、分辨率、帧率和编码器分别取样；主机确认 AMF 设备稳定后再决定是否将 AMF 作为默认路径。
