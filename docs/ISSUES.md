# 可直接粘贴给 Agent 的提示词

> V3.29.2 已解决并移入 CHANGELOG：P-001（复制音频流归因 + `-AudioFallback`）。

本文件存放**自包含任务书**：每条都是完整上下文 + 目标 + 约束 + 验收，复制代码块整段粘贴给 Agent 即可执行，不需要额外解释。
解决问题后把条目移到 `CHANGELOG.md`，此文件只保留未解决的。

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

## P-003 温控守护 × GPU 利用率节流组合真机矩阵

**状态：已解决（V3.29.122，2026-12-14）。** 真机矩阵 6 场景收官（对照 A/B + 四交错场景，真 4K 负载、温度侧探针桩），断言 25/25 全过：S2 先温控后节流双守护同时动作（thermalPause=1、gpuPause=2）、两侧上限互不重置；S3 温度恢复后照常走占空比；S4 取消路径 result.json/CSV 记账完整、无 `.partial` 发布、进程树回收。过程中发现并修复引擎缺陷：引擎启用 GpuUtil 时点源 `Measure-Gpu-Counters.ps1 -LibraryOnly`，其参数块默认值覆盖引擎侧 `ThermalProbeCommand`/`ThermalProbeArguments`/`ThermalJsonField`，探针被静默清空、温度保护失效（修复前该组合必报 `thermal-sensor-missing`）；修复为点源前快照、点源后写回。自动化断言沉淀进 `Test-Thermal-Guard.ps1`（36→41 项），详见 CHANGELOG V3.29.122。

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

## P-004 QueueStore 坏快照隔离文件名防同秒碰撞

**状态：已解决（V3.29.122）。** `QuarantineLocked` 改毫秒时间戳（`yyyyMMddHHmmssfff`）、重名追加 `-2`/`-3` 序号、`File.Move` 改 `overwrite: false` 不再覆盖同秒第一份；文件名仍按时间排序友好。selftest 新增“同秒两次隔离互不覆盖”断言，核心 271→272 / `--engines` 294→295。

```text
任务：queue/src/Fbe.Queue.Core/QueueStore.cs 的 QuarantineLocked 用秒级时间戳（yyyyMMddHHmmss）给隔离文件命名，且 File.Move(overwrite: true)。同一 UTC 秒内第二次读到坏快照会覆盖第一份隔离件，丢证据。改为毫秒级时间戳，或重名时追加递增后缀，保持文件名按时间排序友好。

验收：队列自检覆盖“同秒两次隔离互不覆盖”（可断言新文件名含毫秒/后缀）；现有 selftest 全过；改动按仓库规矩记入 CHANGELOG。
```

---

## 现场备注（非任务）

- 2026-12-05 批次产物已从 `③1` 移到源目录 `③`（源 `01–05.mp4` 已不在，`06.mp4` 保留），sidecar `*.ffmpeg-batch.json` 仍留在 `③1`。之后以 `③` 为输入、目标仍是 `③1` 重跑时，这些产物在目标侧没有 sidecar，会按 `SKIPPED_UNTRACKED_EXISTING` 跳过并 exit=1。
