# 真实环境与长期验证矩阵

适用基线：V3.29.127（2026-12-21）

2026-12-20 的项目评估与优化重构方案（V3.29.122 快照静态审查）指出：项目的自动化测试数量不少，但"真实环境验证"长期混在普通 TODO 里，容易被误读成已经覆盖。本表把这些事项独立出来，作为长期跟踪的单一清单；每次真机验证后只改状态与证据，不改口径。

状态口径：

- **已验**：在真实设备/真实文件系统上跑过，有可复现的脚本与结果记录。
- **部分**：代码路径有测试缝覆盖，但真实环境只验了其中一部分。
- **待验**：没有真实环境证据；对应测试缝（如 `-ForceFallback`）**不等于**已验证。

## 1. 文件发布与存储

| 验证项 | 状态 | 证据 / 备注 |
|---|---|---|
| 真实跨卷 NTFS 发布（新文件 / 覆盖自动回退 / 清单事务） | 已验（V3.29.123） | `Test-Publish-RealVolume.ps1`：系统盘临时目录 → 另一块 NTFS 卷（本机 E:），3/3 PASS；覆盖发布真实触发 `publish-replace-fallback` 后落盘，无 `.fbe-stage-*` / `.fbe-bak-*` / `.fbe-mbak-*` 残留 |
| 真实 FAT32 同卷发布与回退（同卷新文件 / 同卷覆盖 / 强制回退 / 跨卷 → FAT / 清单事务） | 已验（V3.29.123） | `Test-Publish-RealVolume.ps1`：FAT32 可移动卷（本机 F:），5/5 PASS。实测修正：Windows 11 上 FAT32 的 `[IO.File]::Replace` 实际成功，同卷覆盖不走回退；真实回退由"同卷 + ForceFallback"与"跨卷 → FAT"两条用例覆盖 |
| 真实 exFAT 卷 | 待验 | 需要 exFAT 移动盘；`Test-Publish-RealVolume.ps1` 已认 exFAT（`-FatRoot` 可指定） |
| SMB / 网络共享（含断链与失败恢复） | 待验 | 本轮环境没有 SMB 共享；`Test-Fault-Injection.ps1` 的 UNC 断链只覆盖失败路径，不覆盖 Replace 不支持时的回退 |
| 便携包异地另一台 Windows 实机 | 待验（P0-08） | 用 `Verify-Bundle-OnNewMachine.ps1` 在新机器跑一遍即闭环；见 `docs/ARCHITECTURE-V3.30.md` §0 R4 |

## 2. 图片子系统

| 验证项 | 状态 | 证据 / 备注 |
|---|---|---|
| XMP / IPTC / GainMap 等元数据保留情况 | 待验 | 现有 `Test-Image-Metadata.ps1` 只覆盖 EXIF 常用标签与灰度/CMYK/alpha |
| 超过 100MP 的超大图片 | 待验 | |
| 长路径、UNC、索引色 PNG | 待验 | |
| 大图片 × 多 Worker 内存曲线 | 待验 | 内存估算公式是工程估算；扩大并发前必须以真实工作集峰值为准 |
| HEIC / JXL / AVIF 真实素材验证 | 待验 | HEIC/JXL 当前明确不支持；AVIF 只有合成样本回归 |

## 3. 视频子系统

| 验证项 | 状态 | 证据 / 备注 |
|---|---|---|
| 真实 HDR 素材验证 | 待验 | x265 HDR10 直通与 SEI 重写有合成样片端到端，缺真实 HDR 片源 |
| 多片源质量统计曲线（实拍/电影/动漫/MMD/HDR） | 待验 | `Compare-Quality-Curve.ps1` 单条源可用；AMF CQP 与 x265 CRF 不做数字映射，按真实质量指标、体积、速度与硬件负载比较 |
| GpuUtilDownshift 对输出质量的影响评估 | 部分 | V3.29.127 起 RunReport 已把资源节流（`thermal-*` / `gpu-util-pause|wait|duty*`）与主动降质（`gpu-util-downshift` / `low-gain-retry`）分开计数并落 `settings-snapshot.json`；用真实片源量化降档前后 VMAF/SSIM/体积/速度仍待验 |

## 4. 清单、历史目录与队列

| 验证项 | 状态 | 证据 / 备注 |
|---|---|---|
| 历史中央目录读取与旧目录迁移全链 | 部分 | 工作队列读取链已覆盖（`Test-Manifest-Chain.ps1`）；补写工具跟随历史目录有 `Test-Repair-LegacyDirs.ps1` |
| 真实外部文件系统上的失败恢复（发布中途掉电/强杀后的备份回收） | 部分 | 逻辑有单测与回退用例；真实外部卷上的掉电/强杀恢复未验 |

## 5. 回归入口对照

| 自动化入口 | 覆盖的真实环境 |
|---|---|
| `Test-Publish-RealVolume.ps1` | 仅 Windows；自动挑第二块 NTFS 卷与 FAT32/exFAT 卷（也可 `-CrossVolumeRoot` / `-FatRoot` 指定），找不到时该节 SKIP |
| `Test-Fault-Injection.ps1` | 输出目录 ACL 拒写、UNC 断链、目标被独占 |
| `Verify-Bundle-OnNewMachine.ps1` | 另一台 Windows 上的便携包解压即用 |
| `Invoke-Pipeline.ps1` / `selftest --engines` | 本机全量（单 Worker、本机文件系统） |