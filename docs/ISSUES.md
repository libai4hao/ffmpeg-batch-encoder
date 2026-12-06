# 可直接粘贴给 Agent 的提示词

> V3.29.2 已解决并移入 CHANGELOG：P-001（复制音频流归因 + `-AudioFallback`）。

本文件存放**自包含任务书**：每条都是完整上下文 + 目标 + 约束 + 验收，复制代码块整段粘贴给 Agent 即可执行，不需要额外解释。
解决问题后把条目移到 `CHANGELOG.md`，此文件只保留未解决的。

---

## P-002 本机 HEVC MP4 在资源管理器 / 浏览器文件框没有缩略图

```text
任务：让本机 Windows 资源管理器（以及浏览器文件选择框）为 HEVC MP4 生成缩略图。这是本机环境问题，不是视频文件损坏，不要改视频文件。

机器：DESKTOP-QNJBKK8，Windows 11 专业版 26200，本地管理员权限可用。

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

## 现场备注（非任务）

- 2026-12-05 批次产物已从 `③1` 移到源目录 `③`（源 `01–05.mp4` 已不在，`06.mp4` 保留），sidecar `*.ffmpeg-batch.json` 仍留在 `③1`。之后以 `③` 为输入、目标仍是 `③1` 重跑时，这些产物在目标侧没有 sidecar，会按 `SKIPPED_UNTRACKED_EXISTING` 跳过并 exit=1。
