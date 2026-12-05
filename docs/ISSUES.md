# 可直接粘贴给 Agent 的提示词

本文件存放**自包含任务书**：每条都是完整上下文 + 目标 + 约束 + 验收，复制代码块整段粘贴给 Agent 即可执行，不需要额外解释。
解决问题后把条目移到 `CHANGELOG.md`，此文件只保留未解决的。

---

## P-001 全解码校验被"复制音频流"的源坏包整片判 FAILED

```text
任务：给 ffmpeg-batch-encoder 增加"复制音频流解码失败"的归因与兜底，避免源里零点几秒的坏包让整片 FAILED。

仓库：ffmpeg-batch-encoder（本仓库根目录）
分支：main（原 feature/v3.23.0-phase1 已合并）
涉及文件：Compress-Video.ps1（Test-OutputMatchesPlan 全解码校验段、音频映射 -c:a:N copy 分支）、README/CHANGELOG/docs/CODE-MAP.md

背景（已实测确认，不需要重新论证）：
- 批次 20261205-003541-701-6ad06afe 处理 D:\Media\Anime\ep06.mp4 时，编码成功、视频已转码，但发布前全解码校验退出码 -1094995529（FFmpeg AVERROR_INVALIDDATA），整片判 FAILED、产物未提交。
- 原因是音轨走 -c:a:0 copy，把源里 47 个坏 AAC 包原样搬进产物；报错为 "channel element 0.0 duplicate"。
- 源文件本身同段也有问题：15:21.9–15:22.9 之间视频 58 个样本 NAL 长度字段为 0（容器声明 34049 帧，实际可解 34023 帧，缺 26 帧≈1.04s），音频同窗口 47 个包被拒解。
- 该 1 秒落在闪白过场，播放器直接跳过，用户观感正常；所以"能播"与"码流有坏段"同时成立。
- 已验证：同一片段用 hevc_amf 转码 + -c:a aac -b:a 128k 重编码后，严格解码（-xerror -f null）退出码 0，通过。

要求：
1. 全解码校验失败时，判定错误来自哪条流（视频 / 复制进来的音频 / 其它）。判定依据不要只靠 stderr 关键字，优先"单独对产物音频流跑一次严格解码"这种可复现手段。
2. 若判定为"复制音频流不可解"，按新增参数（建议 -AudioFallback，取值 off|reencode，默认值请先与我确认）对该文件重编码音频后重跑一次校验；通过则正常发布，仍失败才记 FAILED。
3. 失败归因写进事件与 CSV：decodeDefect=source|output|unknown。判定方法是校验失败时对源文件跑一次同样的严格解码；源也失败记 source，否则记 output。
4. 失败消息不再只有退出码：带 ffmpeg 首条错误文本与近似时间点（例如"音频 15:22 附近 47 个包不可解"）。
5. 新增/修改的默认行为必须对现有批次零影响：不加新参数时，输出与现在完全一致（含事件名、CSV 列顺序、summary 字段）。

约束：
- 不改 CRF/QP/preset/AMF 参数、不动 x265 路径、不动图片与音频引擎。
- 新参数默认值、是否默认开启兜底，动手前先问我。
- 代码注释与文档沿用仓库现有中文风格；改完同步 README 参数表、docs/CODE-MAP.md、CHANGELOG。

验收：
- 用 D:\Media\Anime\ep06.mp4 做样本：开启兜底时应产出 aac 重编码产物并通过严格解码；关闭兜底时行为与今天一致（FAILED + 同一事件）。
- Test-Media-Contract.ps1、Test-Regression.ps1、Test-Verify-Timeout.ps1 全绿。
```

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
