# 可直接粘贴给 Agent 的提示词

> V3.29.2 已解决并移入 CHANGELOG：P-001（复制音频流归因 + `-AudioFallback`）。

本文件存放**自包含任务书**：未解决任务，以及少量因被其他文档引用为历史出处而留档的已解决任务（标题旁标注「已解决」）。解决问题后以 `CHANGELOG.md` 为准，本文件只保留未解决项；留档项不再承接新工作。

---

## P-002 本机 HEVC MP4 在资源管理器 / 浏览器文件框没有缩略图

```text
任务：让本机 Windows 资源管理器（以及浏览器文件选择框）为 HEVC MP4 生成缩略图。这是本机环境问题，不是视频文件损坏，不要改视频文件。

机器：DESKTOP-****，Windows 11 专业版 26200，本地管理员权限可用。

现状与已验证证据：
- H.264 的 06.mp4 用 IShellItemImageFactory::GetImage(SIIGBF_THUMBNAILONLY) 能取到 768x432 位图。
- HEVC 文件全部失败：D:\Media\Anime\ep01.hevc.mp4（本次产物）、D:\Encoded\Movies\04.hevc.mp4 与 Combiner.hevc.mp4（旧产物）均返回 COMException 0x8004B200，即外壳没有可用缩略图 provider。
- 历史产物与本次产物表现一致，说明与本轮编码参数无关。
- Get-AppxPackage 中只有 Microsoft.VP9VideoExtensions 与 Microsoft.AV1VideoExtension，没有任何 HEVC 扩展；C:\Windows\System32 下也没有 *hevc* 组件。
- winget 可查到 Microsoft Store 的 HEVC Video Extensions（ID 9NMZLZ57R3T7，付费）；免费 OEM 版 9N4WGH0Z6VHQ 查不到；第三方 Icaros（Xanashi.Icaros）与 K-Lite 可用。
- 播放正常是因为播放器自带解码器；缩略图与浏览器走系统 HEVC 支持。

要求：
1. 先复现基线：用 IShellItemImageFactory 对上述 H.264 与 HEVC 样本各取一次图，记录返回位图/错误码。
2. 安装系统级 HEVC 支持，按以下顺序选第一个可行的：
   a) Microsoft Store "HEVC Video Extensions"（9NMZLZ57R3T7）——付费，购买前必须先问我；
   b) 免费方案：Icaros（winget install --id Xanashi.Icaros）或 K-Lite Codec Pack（含 LAV + 缩略图组件），注意只保留一套缩略图 provider，避免与系统扩展冲突。
3. 装完重启 explorer.exe（必要时清 thumbcache_*.db），再完整复测一遍并截图资源管理器缩略图视图。
4. 说明最终采用的是哪条路、花了多少钱、对既有 VP9/AV1 扩展有无影响。

约束：
- 不买任何付费软件前先征求同意；不卸载现有的 VP9/AV1 扩展。
- 不修改、不重新编码任何视频文件；不动 D:\Media\Anime 下的素材。
- 只改与缩略图/解码器相关的安装与设置，其它系统设置不碰。

验收：
- IShellItemImageFactory 对 04.hevc.mp4 返回位图（不再是 0x8004B200）。
- 资源管理器"中等图标"视图能看到画面缩略图；Chrome 文件选择框里也能看到预览。
- 给出复测命令输出与截图作为证据。
```

---

## P-003 温控守护 × GPU 利用率节流组合真机矩阵（已解决，留档）

**状态：已解决（V3.29.122，2026-12-14）。** 真机矩阵 6 场景收官（对照 A/B + 四交错场景，真 4K 负载、温度侧探针桩），断言 25/25 全过：S2 先温控后节流双守护同时动作（thermalPause=1、gpuPause=2）、两侧上限互不重置；S3 温度恢复后照常走占空比；S4 取消路径 result.json/CSV 记账完整、无 `.partial` 发布、进程树回收。过程中发现并修复引擎缺陷：引擎启用 GpuUtil 时点源 `Measure-Gpu-Counters.ps1 -LibraryOnly`，其参数块默认值覆盖引擎侧 `ThermalProbeCommand`/`ThermalProbeArguments`/`ThermalJsonField`，探针被静默清空、温度保护失效（修复前该组合必报 `thermal-sensor-missing`）；修复为点源前快照、点源后写回。自动化断言沉淀进 `Test-Thermal-Guard.ps1`（36→41 项），详见 CHANGELOG V3.29.122。

> 以下为已归档的历史任务书原文，仅供追溯；是否待办以本节标题和上方状态说明为准。

```text
任务：真机验证 -ThermalWatchdog（温度守护）与 -GpuUtilWatchdog（利用率节流）同时启用时的正确性。两套状态机都通过 NtSuspendProcess/NtResumeProcess 挂起/恢复同一个 ffmpeg 进程，但互相交错的组合行为从未实测。这是 2026-12-13 review 确认的当前唯一已知行为级未验证风险（V3.29.118–121 连续在“仍未做”里出现），矩阵跑完前不建议两开关同开。

机器：i5-13400F + RX 6650 XT，PowerShell 7，仓库根目录内执行。

现状与已验证证据：
- 温度侧：到 -ThermalMaxC 用 NtSuspendProcess 挂起，回落 -ThermalResumeC 恢复，挂起超过 -ThermalWatchdogMaxPauseSeconds（默认 600 秒）终止本次编码；温度侧可用 -ThermalProbeCommand 探针桩控制（打印 JSON，先 95 后 45），不必真加热。
- 节流侧：GPU videoencode 占用连续超过 -GpuUtilMaxPercent → 挂起，按 DutyOn/DutyOff 占空比恢复；V3.29.106/109 真机实测过单开行为，V3.29.121 修了“恢复失败被标成已恢复”的记账。
- 两开关同开时（谁先挂起、恢复是否互相覆盖、取消时进程仍挂起）无任何实测记录。

矩阵（每个场景都要跑，另跑两个单开对照）：
1. 先节流后温控：真 4K 负载把占用顶过阈值进入节流挂起期间，探针桩打 95 触发温控——预期两侧计数独立、挂起上限互不重置。
2. 先温控后节流：探针桩先打 95 挂起，节流侧在此期间读到占用样本——预期不会把温控故意挂起的进程提前拉起（或拉起后温控重新挂起），事件序列可解释。
3. 恢复时仍在节流：探针桩 95→45 让温控恢复，但节流 DutyOff 窗口未到——预期无“双重恢复/互相重置”导致的永不恢复死锁，最终照常走占空比。
4. 取消/异常退出时进程仍挂起：任一守护挂起中按取消或触发 stall 看门狗——预期进程树被回收、无 .partial 残留发布、CSV/队列记账一致。

约束：
- 温度侧全用探针桩模拟，不真加热；GPU 占用必须真实负载，不许伪造。
- 只有发现缺陷才改引擎代码；改了就按“代码+CHANGELOG+README+测试”四处同改。
- 不动 D:\Media 归档素材；留全事件日志佐证。

验收：
- 四场景 + 对照全部有事件日志，thermal-*/gpu-util-* 事件序列逐条解释得通；无死锁、无“把对方故意挂起的进程恢复”级别冲突。
- 取消/强杀场景无 .partial 发布，进程树确认回收。
- 可自动化断言（探针桩驱动）沉淀进 Test-Thermal-Guard.ps1 / Test-Gpu-Util-Guard.ps1 或新增 Test-Thermal-Throttle-Matrix.ps1；Test-Regression.ps1 全过。
- 结果按仓库规矩记入 CHANGELOG 并升版本；不改编码参数与产物命名。
```

---

## P-004 QueueStore 坏快照隔离文件名防同秒碰撞（已解决，留档）

**状态：已解决（V3.29.122）。** `QuarantineLocked` 改毫秒时间戳（`yyyyMMddHHmmssfff`）、重名追加 `-2`/`-3` 序号、`File.Move` 改 `overwrite: false` 不再覆盖同秒第一份；文件名仍按时间排序友好。selftest 新增“同秒两次隔离互不覆盖”断言，核心 271→272 / `--engines` 294→295。

```text
任务：queue/src/Fbe.Queue.Core/QueueStore.cs 的 QuarantineLocked 用秒级时间戳（yyyyMMddHHmmss）给隔离文件命名，且 File.Move(overwrite: true)。同一 UTC 秒内第二次读到坏快照会覆盖第一份隔离件，丢证据。改为毫秒级时间戳，或重名时追加递增后缀，保持文件名按时间排序友好。

验收：队列自检覆盖“同秒两次隔离互不覆盖”（可断言新文件名含毫秒/后缀）；现有 selftest 全过；改动按仓库规矩记入 CHANGELOG。
```

---

## P-005 结构性重构 Phase 1：拆分 Compress-Video.ps1（外部行为不变）（已解决，留档）

'
进度（2026-12-20，V3.29.125）：**Phase 1 全部拆分已交付**——`Compress-Video.ps1` 5,076→1,031 行 / 78 个函数到 `lib\video` 11 模块；`Compress-Image.ps1` 2,819→1,165 行 / 50 个函数到 `lib\image` 11 模块；`Compress-Audio.ps1` 1,028→526 行 / 24 个函数到 `lib\audio` 6 模块；`Measure-Gpu-Counters.ps1` 963→406 行 / 14 个顶层函数到 `lib\gpu` 2 模块；`lib\Fbe.Common.ps1` 782→42 行兼容入口 / 25 个函数到 `lib\common` 6 模块。四个入口顶层排序点源，外部 CLI/参数/输出/清单/事件不变（音频/图片同素材旧/新产物 SHA-256 相同，视频见 V3.29.124），新增 4 个模块边界测试（14/14/14/15 项），文档契约 149 项、`Test-*.ps1` 65 个、selftest 276/299 不变。**Phase 2 已交付（V3.29.126）**：`QueueService` 拆出 5 个 partial（主文件 320 行），`EngineRunner` 拆出 5 个协作类（主文件 628 行），`SelfTest.cs` 拆为 6 个 partial，评估 3.4 公开可变访问器改深拷副本 + `progressSync` 将进度写入收进 `_gate`；selftest 276/299、文档契约 149、`Test-*.ps1` 65 个不变。**Phase 3 已交付（V3.29.127）**：`RunReport`（`run-summary.json/.md`、`jobs.csv`、`events.jsonl`、`environment.json`、`settings-snapshot.json`、`engine-versions.json`、`logs/`、`manifests/`）、`ReviewBundleExporter`（媒体永不打包 + `--sanitize` 路径脱敏）、Worker 批次收工/整批取消自动生成、CLI `report`/`bundle`、TUI `Ctrl+B`；selftest 285/308。**Phase 4 部分**：报告把资源节流（`thermal-*` / `gpu-util-pause|wait|duty*`）与主动降质（`gpu-util-downshift` / `low-gain-retry`）分开计数；真实素材质量基准集、AMF CQP vs x265 CRF 对照、图片内存曲线与真机矩阵仍待真实素材/另一台 Windows，见 `docs/ENV-VERIFICATION-MATRIX.md`。**仍待办**：Phase 4 真实素材/真机项。`ReportLocation` 的 SourceRoot/持久化配置已于 V3.29.129 交付（`report`/`bundle` 的 `--report-location central|source-root|custom`、`--report-dir`、`report-location.json` 持久化 `reportLocation`/`reportDirectory`、源根 `_ffmpeg-reports\<RunId>` 副本与中央 `reportLocations`）。**V3.29.128（2026-12-23）评审批次 1 修复**：脱敏扩到正斜杠/`file:///`/机器名/用户名段；未完成批次事件窗口修复（有活动段不设上界，全部段终态才按最后 FinishedUtc + 5s 收口）；`QpI/QpP` 仅 AMF CQP、`QualityTarget` 按速率控制、视频清单验证级别按扁平布尔字段；跳过项单列统计；`jobs.csv` 带 BOM；重生成清理 `logs/`、`manifests/` 并只统计本次拷贝日志；Worker 自动报告移到 `segment-finish` 之后；selftest 289/312；批次 2 P2-6（报告导出/生成阻塞内存与 UI 线程）已处理：复盘包改为流式读写、`SafeReadLines` 流式逐行、引擎版本并发探测、Worker/取消自动报告与 TUI `Ctrl+B` 改后台执行。批次 3（P3-3~P3-15）已处理：`conflict` 计数、cancelled 不进 errors、`events.jsonl` 排序并读轮转事件、CSV 公式注入防护、`SafeRunId` 拒 `.`/`..`、签名排除 `VipsPath`、`--sanitize/--report-dir` 按命令校验、`LogPath` 不回退绝对路径、视频清单 `sourceFps` 与音频 `ffmpegVersion`、质量目标口径统一。
'

```text
任务：ffmpeg-batch-encoder 的 Compress-Video.ps1 约 5,076 行，编码策略、GPU/温控、预估、文件发布等职责混在一个文件里；修改一项功能经常需要同时理解多条无关链路。按 2026-12-20 项目评估报告的 Phase 1，把它拆成清晰的内部职责模块，但外部入口、参数、配置、Manifest 与输出行为必须保持不变。

基线：V3.29.123（先 fetch/pull 到最新；Phase 0 已修：桩 TFM、契约缺 engine 拒绝、EngineRunner 统一所有权边界；selftest 核心 276 / --engines 299；文档契约 144）。

建议抽取顺序（先视频，图片/音频与队列拆分是后续任务，不要一起拆）：
- VideoProbe：ffprobe 调用与结果缓存、HDR、隔行扫描、尺寸。
- VideoPolicy：模式、编码器路由、质量策略、AMF→x265 回退判定。
- VideoEncoder：FFmpeg 参数生成（ArgumentList）与实际编码调用。
- VideoProgress：ETA、进度解析、温控与 GPU 利用率看门狗/降档（注意点源覆盖参数的老坑，参看 V3.29.122）。
- VideoVerify：解码验证、质量验证、收益判断。
- VideoOutput：输出命名、临时文件、原子发布、清单事务。
- VideoBatchRunner：批处理主循环与单文件编排。

约束（必须全部遵守）：
- 不删除旧脚本、不换新版 CLI；Compress-Video.ps1 仍是唯一对外入口，参数表、默认值、退出码不变。
- 不改任何编码参数、CRF/QP、码率、收益门槛、输出命名或 Manifest 结构；拆分期间不同时改行为。
- 拆出的内部模块由主脚本点源，保持 UTF-8 BOM 与 PowerShell 7 兼容；不引入新依赖。
- 每完成一个模块立刻跑对应回归，再继续下一个；不要把所有改动塞进一个提交。

验收：
- Test-Docs-Consistency.ps1 全过（144 项）；selftest 核心 276 / --engines 299 不变（若新增断言，同步 4 处计数）。
- Test-Regression.ps1、Test-Video-Source-Output.ps1、Test-Thermal-Guard.ps1、Test-Gpu-Util-Guard.ps1、Test-Video-MinGain.ps1、Test-Engine-Contract.ps1 等视频相关回归全过，其余全量 Test-*.ps1 通过。
- 相同素材的编码结果与重构前一致（固定样片对比产物或清单），外部行为零变化。
- CODE-MAP / CHANGELOG / VERSION / README 同步；新模块有独立边界测试。
```

---

## 现场备注（非任务）

- 2026-12-05 批次产物已从 `③1` 移到源目录 `③`（源 `01–05.mp4` 已不在，`06.mp4` 保留），sidecar `*.ffmpeg-batch.json` 仍留在 `③1`。之后以 `③` 为输入、目标仍是 `③1` 重跑时，这些产物在目标侧没有 sidecar，会按 `SKIPPED_UNTRACKED_EXISTING` 跳过并 exit=1。
