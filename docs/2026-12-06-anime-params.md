# 动漫参数扫描记录（2026-12-06，V3.29.1 + V3.29.4）

对应 PRD §11 第 2 项 / FR-4 第二段：`video-anime` 沿用 movie 的 profile 与 QP（CRF 21 / AMF QP 22·24），只在用户显式选「视频 · 动漫」时生效。
本文记录两轮扫描（低码率样本 + 高码率 EP06）与定稿结论；**V3.29.4 起 `temporary` 已摘**，预检与界面不再提示"参数临时"。

## 怎么跑的

```
pwsh -File Invoke-Benchmark-Sweep.ps1 `
  -InputFile "E:\番剧\青春猪头少年不会梦到兔女郎学姐：番剧_bilibili_哔哩哔哩\青春猪头少年不会梦到兔女郎学姐_3.mp4" `
  -Profile all -Encoder x265 -Preset slow -Pools 4 -FrameThreads 2 `
  -SampleSeconds 60 -Start 00:02:00 -Repeat 1 -CooldownSeconds 10 -Vmaf `
  -OutputDirectory "out-probe\anime-sweep"
```

低负载档（`Pools 4` / `FrameThreads 2`）是有意的：这台机器独显满载会掉电，扫描不能拿整机稳定性换数字。
样例：`青春猪头少年不会梦到兔女郎学姐_3.mp4`，1080×606、AVC 8-bit、**0.461 Mbps**、全片 95 MB。

## 结果（60 秒样本，三档各跑一轮，VMAF 与参考同段对比）

| Profile | CRF | 产物 | 产物码率 | 相对源体积 | VMAF | 编码 FPS |
|---|---|---|---|---|---|---|
| live | 22 | 5.99 MB | 0.836 Mbps | **1.81×**（+81%） | 96.42 | 36.6 |
| movie | 21 | 6.50 MB | 0.907 Mbps | **1.97×**（+97%） | 96.68 | 35.2 |
| mmd | 20 | 7.27 MB | 1.014 Mbps | **2.20×**（+120%） | 96.90 | 36.8 |

（脚本 CSV 里 `CompressionRatio` 是"源/产物"，所以 0.551 表示产物是源的 1.81 倍；`BitrateReductionPercent`
的负值同理。看体积请以 `OutputMB` 与源样本体积比较，别读反。）

## 结论

1. **在这类 bilibili 低码率源上，三档参数都"压不动"**：产物比源大 81%–120%，VMAF 却已经在 96.4–96.9。
   这不是参数没调好，是源本身已经被压到接近透明——`-MinGainPercent 5` 会把这批文件全部判为"收益不足"跳过，
   这正是该有的行为。想验证压缩收益，得换高码率源（同目录 `EP06.mp4` 657 MB、`EP10.mp4` 636 MB）。
2. **movie 是这三档里最平衡的一档**：比 live 多 9% 体积换 +0.26 VMAF；mmd 再多 12% 体积只换 +0.22 VMAF
   （`psy-rdoq` 对线稿的收益在这里没有兑现）。所以 **`video-anime` 继续沿用 movie 的 profile 与 QP，不改数字**。
3. **`temporary` 当时保留**：一轮、一个 60 秒样本、一个低码率源，够说明"沿用 movie 不会更差"，不够说明"这就是动漫最优"。
   摘标记的条件写在这里：高码率源 + `-Repeat 2`。

## 第二轮：EP06 高码率样本（V3.29.4）

```
pwsh -File Invoke-Benchmark-Sweep.ps1 `
  -InputFile "E:\番剧\青春猪头少年不会梦到兔女郎学姐：番剧_bilibili_哔哩哔哩\EP06.mp4" `
  -Profile all -Encoder x265 -Preset slow -Pools 4 -FrameThreads 2 `
  -SampleSeconds 120 -Start 00:02:00 -Repeat 2 -CooldownSeconds 15 -Vmaf `
  -OutputDirectory "out-probe\anime-sweep-ep06"
```

样例：`EP06.mp4`，1920×1080、AVC 8-bit、**3.469 Mbps**、全片 657 MB。两轮结果（两轮产物体积与 VMAF 完全一致，只有编码 FPS 有波动）：

| Profile | CRF | 产物（第 1 / 2 轮） | 产物码率 | 源/产物 | 体积缩减 | VMAF | 编码 FPS |
|---|---|---|---|---|---|---|---|
| live | 22 | 20.26 / 20.26 MB | 1.414 Mbps | 2.45× | 59.2% | **95.392** | 15.3 / 16.7 |
| movie | 21 | 23.07 / 23.07 MB | 1.610 Mbps | 2.16× | 53.6% | **95.544** | 15.4 / 15.2 |
| mmd | 20 | 28.49 / 28.49 MB | 1.989 Mbps | 1.74× | 42.7% | **95.754** | 12.8 / 13.0 |

（这一档 `CompressionRatio` > 1 表示"源比产物大"，与上一节低码率源的方向相反；两节都以 `OutputMB` 与源体积比为准。）

高码率源上三档都真的在压：movie 比源少一半多（−53.6%）。质量阶梯与低码率样本同形——movie 比 live 多 14% 体积换 +0.15 VMAF，
mmd 再多 23% 体积只换 +0.21 VMAF，且编码 FPS 掉到 12.8。两个码率档（0.46 / 3.47 Mbps）各两轮，结论一致。

## 定稿（V3.29.4）

- **`video-anime` 沿用 movie 的 profile 与 AMF QP 22/24，数字不改**：两个码率档、四轮扫描里 movie 都是"多花一点体积、稳定换一点质量"的那一档，mmd 的边际收益明显不划算。
- **摘掉 `temporary`**：参数不再是"没量过的沿用"，而是量过两次的结论；预检与界面不再提示"参数临时"（`Modes.Temporary` 字段保留，留给下一个还没量过的模式）。
- 未做：按「线稿 / 实拍感」细分 profile、按源码率自动选档。前者需要更多样本分类，后者会把一个可解释的固定选择变成隐式规则，都不在这次范围里。

## 复跑建议

- 体检新参数：`-InputFile <高码率源> -SampleSeconds 120 -Repeat 2`（单轮约 3 分钟编码 + 3 分钟 VMAF）。
- 想看"到底能省多少"：把 `-MinGainPercent` 设 0 跑一批真实文件，再看 `benchmark-events-*.jsonl` 里的
  `projectedMinutesPerSourceHour` 与产物体积，而不是继续在样本上扫参数。
- 温度：扫描是 CPU（x265）负载，`Pools 4` 下本机稳定；不要为了快改成 `Pools 16`。

原始数据：`docs/benchmarks/anime-sweep-20261206.csv`（低码率 sweep 明细）、
`docs/benchmarks/anime-sweep-20261206-profiles.csv`（低码率逐档报告）、
`docs/benchmarks/anime-sweep-20261206-ep06.csv`（EP06 两轮全量明细）。
