# 图片格式能力与保存契约（Phase 0 实测）

> 状态：**Phase 0 已完成**（2026-11-30）。本文是 `docs/IMAGE-COMPRESSION-PROJECT-PLAN.md` 的地基，冲突时以本文的实测为准。
> 实测环境：Windows 11 x64、16 逻辑核；libvips `vips-8.18.8`，Windows 预编译包 `vips-dev-x64-all-8.18.8.zip`。
> 复现：`.\Test-Image-Environment.ps1 -VipsPath <vips.exe / 所在目录 / 安装根>`（28 项 PASS / 1 项 WARN / 0 项 FAIL 即视为通过）。
> 本文不含本机绝对路径：示例统一写 `C:\vips\bin\vips.exe` 这类占位符。

---

## 1. 结论摘要

五条会直接决定实现方式的事实，全部已实机复现：

1. **`jpegsave` 对四通道输入静默丢 alpha**：退出码 0、stderr 为空、输出 3 bands。不 `flatten` 就是无声的数据损失，没有任何警告可抓。
2. **APNG 对 libvips 完全不可见**：源文件有 `acTL`/`fcTL`，但 `vipsheader -f n-pages` 报 "field not found"，`vips copy` 转存后动画帧全部消失且退出码 0。**必须自己扫 `acTL` 拦截**，这条是本轮新发现的缺口，方案初稿没有。
3. **截断文件在普通模式下"成功"**：`vips avg` 退出码 0，只在 stderr 留两条 WARNING。必须用 `--vips-fatal`，而它的失败退出码是崩溃码 **`0xC0000409`（有符号 -1073740791）**，不是 1——写 `if ($code -ne 1)` 的实现会漏判。
4. **`vips copy` 不接受 `--keep`**：`--keep` 是 `jpegsave`/`pngsave` 的操作选项；`copy` 只能写进输出文件名的后缀 `out.jpg[keep=all,Q=90]`。写错是"命令直接失败"，属可发现错误，但方案 §7.3 原来的示例正是错误写法。
5. **`--vips-concurrency` 几乎没有收益**：24 MP 图 1 线程 475 ms、8 线程 477 ms；连 `gaussblur` 也是 545 / 552 ms。而 **4 个 vips 进程并行是 2.81x**（578 ms → 206 ms）。并发必须做在进程级，线程数只影响内存（24 MP 峰值 32.3 MB → 51.5 MB）。

---

## 2. 版本与构建

| 项 | 实测值 |
|---|---|
| `vips --version` | `vips-8.18.8` |
| `vipsheader --version` | `vips-8.18.8`（与 vips.exe 同目录） |
| 包 | `vips-dev-x64-all-8.18.8.zip`（19.0 MB） |
| 操作数 | `vips -l` 枚举 408 行 |

版本策略见方案 §3.1：锁 8.18.8，升级需重跑本文全部验证并记录像素/字节差异。`v8.19.0` 已于 2026-11-30 11:41 UTC 转正式版，但不作为首版目标。

---

## 3. 格式能力矩阵

### 3.1 读取（loader）

| 格式 | loader | 实测结论 | 首版用法 |
|---|---|---|---|
| JPEG / JPG / JPE | `jpegload` | 正常，CMYK/QT 表可读 | 主输入 |
| PNG | `pngload` | 8/16-bit 正常；**APNG 只读到第一帧，无任何提示** | 主输入，APNG 单独拦截 |
| WebP | `webpload` | 静态与动画均可读，动画 `n-pages=5` | 主输入 |
| GIF | `gifload` | 动画 `n-pages=5`、`loop=0`、`delay` 齐备 | 只接受静态帧 |
| TIFF | `tiffload` | 多页 `n-pages=2` 可读 | 只接受单页 |
| AVIF | `heifload` | 可读（自产自读通过；带 alpha 读到 4 band，`--compression av1` 写出） | Phase 5 已交付：只作为源，默认落 JPEG |
| JPEG XL | `jxlload` | **实测可读**：`jxlload` 注册，自产 `.jxl` 回读为 `640x480 uchar, 3 bands, srgb`；灰度、有损/无损都能读 | Phase 5 待做（读端无阻碍） |
| PDF | `pdfload` | 存在（poppler） | Phase 5，首版拒绝 |
| SVG | `svgload` | 存在（rsvg） | Phase 5，首版拒绝 |
| RAW | `dcrawload` | 注册且扩展名覆盖 3fr/ari/arw/cr2/cr3/dng/nef/orf/raf/rw2 等；**无真实相机文件，未验证能否解出像素** | 不做（要独立的色彩与输出策略） |
| JP2K / OpenEXR / UltraHDR | 各自 loader | 存在 | 不做 |
| ImageMagick 兜底 | `magickload` | 存在，`priority=-100`（最后兜底） | **不要依赖**：它是"任何扩展名都能被打开"的来源，会让格式白名单失效 |

### 3.2 写出（saver）

| 格式 | saver | 实测结论 | 首版用法 |
|---|---|---|---|
| JPEG | `jpegsave` | 可用；**四通道静默丢 alpha** | 主输出 |
| PNG | `pngsave` | 可用；16-bit 需显式 `--bitdepth 16` 才保持 `ushort`（默认按 8-bit 写） | 主输出 |
| WebP | `webpsave` | 可用 | 主输出 |
| GIF | `gifsave` | 可用 | 不写 |
| TIFF | `tiffsave` | 可用（`--page-height` 可造多页） | 不写 |
| AVIF | `heifsave` 到 `.avif` | **可用**（Q 50 self round-trip 通过） | Phase 5 |
| HEIC | `heifsave` 到 `.heic` | **不可用：`heifsave: Unsupported compression`，exit=1**（`bin` 里只有 `libaom.dll`，没有 HEVC 编码器） | 不做 |
| JXL | `jxlsave` | **可用但带 alpha 写不出**：3 band / 1 band 正常（默认 `--Q`、`--Q 90`、`--lossless` 均通过），`--lossless` 回读与源**逐像素相同**（FFmpeg PSNR=∞）；**4 band 一律 `jxlsave: JxlEncoderSetBasicInfo error`，exit=1**（有损与无损都一样） | Phase 5 待做（写端只支持不透明图） |
| PDF / SVG / RAW | 无 saver | — | 不做 |

**HEIC 既不能读也不能写**——V3.13 复核推翻了早先"HEIC 只读"的结论：`bin` 里只有 `libaom.dll`，没有 HEVC 解码插件 `libde265`，用 libheif 官方 `examples/example.heic`（1280×854）实测：

```text
vipsheader example.heic        → 1280x854 uchar, 3 bands, srgb, heifload   （只读文件头，能过）
vips copy example.heic out.v   → heif: Support for this compression format has not been built in: HEVC
                                 (a suitable decoder plugin is libde265) (11.6003)，exit=1
vips magickload example.heic   → Magick: NoDecodeDelegateForThisImageFormat，exit=1
```

也就是说**头能读、像素读不出**：真把 HEIC 送进流水线只会得到一片 tiled 解码警告 + FAILED。所以 HEIC 继续留在 `DefinitelyUnsupportedFormats` 里记 `SKIPPED_UNSUPPORTED_FORMAT`（不送引擎），任何"把 HEIC 当输入/输出"的需求都要先换构建或先转码，不要写成 TODO。

---

## 4. 保存契约实测

每行都给出了复现命令（占位路径），`$V` 代表 `C:\vips\bin\vips.exe`。

### 4.1 Alpha

| 断言 | 期望 | 实测 | 判定 |
|---|---|---|---|
| `jpegsave` 对 RGBA 是否报错 | 不报错 | `exit=0`，stderr 空，输出 `bands=3` | **静默丢失，已确认** |
| `flatten --background "255 255 255"` 后再存 | 3 bands 正常 | `flatten` 后 `bands=3`，保存 `bands=3` | 正常 |

```powershell
& $V jpegsave rgba.png rgba.jpg --Q 85          # 4 band 进，3 band 出，无任何提示
& $V flatten rgba.png flat.v --background "255 255 255"
& $V jpegsave flat.v flat.jpg --Q 85
```

**实现约束**：目标为 JPEG 且源有 alpha 时，`flatten` 是独立的一步，不能靠 `jpegsave` 的隐式通道转换。

### 4.2 元数据 `keep`

样本为手工注入 EXIF Orientation=6 + APP2 ICC（3 144 字节 sRGB 描述文件）。

| 参数 | EXIF | ICC | 实测 |
|---|---|---|---|
| `--keep all` | 保留 | 保留 | exit=0 |
| `--keep none` | 清除 | 清除 | exit=0 |
| 不传 `keep` | 保留 | 保留 | exit=0 —— **8.18.8 的默认值是 all** |

结论：默认已经是 `all`，但**仍要显式传**（方案 §6.1）。默认值属于实现细节，升级版本后不一定保持，而"某天默认变成 none"会静默删掉用户的 ICC。

### 4.3 语法陷阱

| 写法 | 结果 |
|---|---|
| `& $V copy in.jpg out.jpg --keep all --Q 90` | **`Unknown option --keep`，exit=1** |
| `& $V copy in.jpg "out.jpg[keep=all,Q=90]"` | exit=0，EXIF/ICC 保留 |
| `& $V jpegsave in.jpg out.jpg --keep all --Q 90` | exit=0，正常 |

`copy` 是通用写盘操作，保存器选项走"输出文件名后缀"；`jpegsave` 等具体 saver 才接受 `--keep` 形式。方案 §7.3 的示例已按此修正。

另外两处 CLI 事实（都会让脚本莫名报错）：

- `vips --interpretation srgba` 不存在：8.18 的 `VipsInterpretation` 没有 `srgba`，alpha 由 band 数表达，颜色解释仍是 `srgb`。
- `vips --list classes` 无效，列操作要用 `vips -l`（本构建输出 408 行，按 `^\s+[A-Za-z0-9]+ \(([a-z0-9]+)\)` 提取操作名）。
- `vipsheader -f format` 返回 GObject 枚举文本 `((VipsBandFormat) VIPS_FORMAT_USHORT)`，而 `-a` 里写的是 `ushort`。两种输出都要能解析，否则 16-bit 校验会假失败。

### 4.4 方向 `autorot`

320×240 源 + 手写 EXIF Orientation 1–8，逐档实测：

| Orientation | 输出尺寸 | 输出 orientation 标签 |
|---|---|---|
| 1 / 2 / 3 / 4 | 320×240 | 1 |
| 5 / 6 / 7 / 8 | 240×320 | 1 |

8/8 全档符合预期，像素已按方向旋转/镜像。**注意：标签是被归一到 1，不是被删除**——文档写"移除 orientation 标签"，实测结果是保留字段并置 1。两种都能防二次旋转，但验证代码若断言"字段不存在"会误判失败，必须断言"字段值为 1"。

### 4.5 页数与动画

| 样本 | `vipsheader -f n-pages` |
|---|---|
| 单页 JPEG | **exit=1**，stderr `vips_image_get: field "n-pages" not found` |
| 多页 TIFF（`tiffsave --page-height`） | `2`，exit=0 |
| 动画 GIF | `5` |
| 动画 WebP | `5` |
| **APNG** | **exit=1，"field not found"——与单页文件无法区分** |

APNG 的实测细节：源文件含 `acTL`（1 个）与 `fcTL`（5 个），`vips copy` 转存为 PNG 后 `acTL` 消失、体积从 1 674 字节变 1 480 字节、**exit=0**。

结论与实现要求：

1. "单页"有三种表现：字段不存在（正常单页）、字段=1、字段>1。**字段不存在必须按 1 页处理**，不能当错误——但也不能只靠退出码，要匹配 stderr 文本 `field "n-pages" not found`，其余错误才当失败。
2. **APNG 必须由我们自己判定**：读文件头前 8 KB，PNG 签名后逐 chunk 扫 `acTL`，命中即 `SKIPPED_ANIMATED_OR_MULTIPAGE`。这条不能交给 libvips，它不是"检测不到"，是"默认只取第一帧并且成功返回"。
3. GIF/WebP 动画、多页 TIFF 用 `n-pages > 1` 判定即可。

### 4.6 损坏输入与 `--vips-fatal`

样本：把 13 941 字节的 JPEG 截到 60%（8 365 字节）。

| 命令 | 退出码 | 产物 | stderr |
|---|---|---|---|
| `vips avg trunc.jpg` | **0** | — | 2 条 WARNING（`premature end of JPEG image`） |
| `vips --vips-fatal avg trunc.jpg` | **-1073740791（0xC0000409）** | — | `vips__fatal` + `VipsJpeg: premature end of JPEG image` |
| `vips --vips-fatal jpegsave trunc.jpg out.jpg` | 同上 | **不产生输出文件** | 同上 |

要点：

- 普通模式的 `avg` 会算出 `127.24` 这种"看起来正常"的值，**用它做完整性验证等于没验证**。
- `--vips-fatal` 的失败是进程级中止（`__fastfail`），不是正常错误返回。判定条件只能是"退出码 ≠ 0"，并把原始码写进日志；顺带确认：无 WER 弹窗、无 dump 文件、耗时约 118 ms，可以放心在批处理里用。
- **不误杀**：在合法 JPEG 末尾追加 200 字节垃圾（相机/编辑器常见），`--vips-fatal avg` 仍是 exit=0。这条排除了"开了 fatal 就频繁误判"的担心。

### 4.7 色彩与位深

| 断言 | 实测 |
|---|---|
| CMYK 图存 JPEG | `bands=4`、`interpretation=cmyk`，正常 |
| CMYK JPEG → PNG | exit=0，自动转成 3 bands srgb |
| 转换精度 | 与显式 `colourspace … srgb` 同像素值（36,35,36），即**朴素 CMYK→sRGB，不经 ICC** |
| 16-bit 源 → PNG | `format=ushort`，未被砍成 8-bit（保存器显式 `--bitdepth 16`） |
| 16-bit 源 + `-MaxLongEdge` → PNG | `thumbnail` 会把 `ushort` 缩成 `uchar`；改为 `resize` 保留位深再配 `--bitdepth 16`，输出 `format=ushort` |

**实现约束（V3.29.139 已落地）**：CMYK 源没有 ICC 时的自动转换只是数学换算，印刷色彩会偏。策略是"CMYK 不做主动像素处理，只在用户显式换格式时允许 libvips 自动转换并完整记账"：逐文件 manifest 顶层写 `sourceInterpretation` / `outputInterpretation` / `colorConversion`（例如 `cmyk` → `srgb`，`colorConversion=naive-cmyk-to-srgb`），成功且发生转换时写 WARN 事件 `color-conversion-naive-cmyk`，批次 summary 写 `colorConversions` 计数并在控制台黄色提示；CMYK JPEG 同格式直通仍保持 4 band `cmyk`、不记转换。`Test-Image-Metadata.ps1` 已覆盖直通与显式转换两条路径（20 项全 PASS）。非 sRGB ICC 仍只保留 profile、不做自动 ICC 色彩管理转换。

### 4.8 并发与内存

| 场景 | 结果 |
|---|---|
| 24 MP 图 `jpegsave Q85`，`--vips-concurrency 1` | 475 ms |
| 同上，`--vips-concurrency 8` | 477 ms |
| `gaussblur` 3，1 线程 / 8 线程 | 545 ms / 552 ms |
| 6 MP 图 `jpegsave Q85`，1 线程 / 8 线程 | 152 ms / 148 ms（1.03x） |
| 4 个 vips 进程并行（6 MP） | 206 ms vs 串行 578 ms = **2.81x** |
| 峰值内存：6 MP，concurrency=1 | 24.6 MB |
| 峰值内存：24 MP，concurrency=1 / 8 | 32.3 MB / 51.5 MB |
| `vips --version` 进程启动开销（均值） | 28.6 ms |

结论：

- 单图耗时**不受线程数影响**（该构建在本机没有可见的并行收益），线程数只抬高内存。
- 吞吐只能靠**多进程**：`-MaxWorkers` 开进程扇出，每个子进程 `--vips-concurrency 1`（同时避免与视频批次抢满 CPU）。
- 启动开销 28.6 ms/进程：单文件两段式（2–3 次调用）约 60–90 ms 固定成本，对上千张小图是可接受的；若将来批量化要压这部分，再考虑 libvips 的 batch 模式，首版不做。

### 4.9 JXL 与 RAW 的实测边界（2026-12-01）

Phase 5 剩这两种，动工前先把能测的都测了。命令全部在临时目录跑，样本现场合成。

**JPEG XL：写端可用，但写不出 alpha。**

```text
vips jxlsave rgb.v a.jxl                  → OK，640x480 三通道，64 KB
vips jxlsave rgb.v b.jxl --Q 90           → OK，115 KB
vips jxlsave rgb.v c.jxl --lossless       → OK，245 KB
vips copy b.jxl b.png                     → OK，jxlload 回读正常
vips jxlsave rgba.v alpha.jxl --Q 90      → jxlsave: JxlEncoderSetBasicInfo error，exit=1
vips jxlsave rgba.v alpha_ll.jxl --lossless → 同上，exit=1
```

- 无损档的回读与源**逐像素一致**（FFmpeg `psnr` 报 `average:inf`），这是它相对 JPEG 的核心价值。
- 4 band（带 alpha）**有损与无损都写不出**，报 `JxlEncoderSetBasicInfo error`。也就是说把 JXL 加成输出格式时，带透明源必须走"PNG 或显式拒绝"两条路之一，不能声称"JXL 保 alpha"。读端能否读带 alpha 的 JXL 目前无法验证（造不出样本）。
- 3 band 与 1 band（灰度）都能写；`--Q` 与 `--lossless` 都在，不存在"只有一种模式"的限制。

**RAW：loader 在，样本没有，等于未验证。**

```text
vips -l dcrawload → 注册，覆盖 3fr/ari/arw/cap/cr2/cr3/crw/dcr/dng/erf/fff/iiq/k25/kdc/mrw/nef/nrw/orf/pef/raf/rw2/srw/x3f
```

- 本机没有任何相机 RAW 文件，也没有可用的合成手段（DNG 是带 TIFF 结构的容器，但丢一个假文件进去只会验证"报错是否合理"，不证明能解码）。
- 即便能解码，RAW 也不是"换个 loader"的事：需要决定去马赛克后的位深（10/12/14/16）、色彩矩阵（相机原生 → sRGB/ProPhoto）、白平衡与曝光补偿由谁定、输出落 16-bit TIFF 还是 PNG。这些都会改变像素值，属于"必须显式给策略"的决策，和本工具"不替用户做隐性决策"的原则直接冲突。
- 结论：RAW 不进入 Phase 5 的实现范围；需要时先外部转成 16-bit TIFF（本工具已支持作为输入）再压，这条路径现在就能跑。

---

## 5. 首版格式策略（由实测决定）

### 5.1 输入

| 输入 | 处理 | 状态值/说明 |
|---|---|---|
| JPEG（含 CMYK、灰度、渐进式） | 处理 | CMYK 只做直通或显式转换并记录 |
| PNG（8/16-bit，含 alpha） | 处理 | — |
| WebP（静态） | 处理 | — |
| GIF / 多页 TIFF / 动画 WebP | 拒绝 | `n-pages > 1` → `SKIPPED_ANIMATED_OR_MULTIPAGE` |
| **APNG** | 拒绝 | **自扫 `acTL`** → `SKIPPED_ANIMATED_OR_MULTIPAGE`（libvips 检测不到） |
| HEIC / AVIF / JXL / PDF / SVG / RAW | 拒绝 | `SKIPPED_UNSUPPORTED_FORMAT`，Phase 5 再评估 |
| 扩展名与内容不符 | 拒绝 | 按魔数判定，`SKIPPED_FORMAT_MISMATCH`；**不启用 magick 兜底** |

### 5.2 输出

| 输出 | 可用性 | 说明 |
|---|---|---|
| JPEG | 可用 | 有 alpha 必须 `flatten` |
| PNG | 可用 | 16-bit 保持（`resize` 保留位深 + `pngsave --bitdepth 16`） |
| WebP | 可用 | 有损时 `exact=true` 才保透明区 RGB |
| HEIC | **不可用** | 构建不支持写；直接拒绝，不留 TODO |
| AVIF / JXL | 技术可用，首版不开 | Phase 5 独立 PR |

---

## 6. 本次实测对方案的修正

| # | 方案原表述 | 实测结论 | 方案处理 |
|---|---|---|---|
| 1 | APNG 用 `n-pages` 判动画（隐含） | libvips 对 APNG 的 `n-pages` 不可用，转存静默丢帧 | §7.1/§9 增加"自扫 `acTL`"，APNG 单独列为必拦输入（§0 第 17 条） |
| 2 | `vips copy … --keep=all --Q 85` | `--keep` 被 `copy` 拒绝（exit=1） | §7.3 改成 `copy out.jpg[keep=all,Q=90]` 或改用 `jpegsave`（§0 第 18 条） |
| 3 | "`--vips-fatal` 会非零退出" | 退出码是 `0xC0000409` 崩溃码，并确认不误杀尾随垃圾文件 | §10.1 明确"只判 ≠ 0"并记录原始码（§0 第 19 条） |
| 4 | "`--vips-concurrency` 控制线程，文件级串行" | 线程数对耗时无收益；进程并行 2.81x | §11.1 改为进程级并发 + 每进程 `--vips-concurrency 1`（§0 第 20 条） |
| 5 | "`autorot` 移除 orientation 标签" | 实测为**归一到 1** | §6.3 与验证断言改为"值必须为 1"（§0 第 21 条） |
| 6 | `n-pages` 视作常规字段 | 单页文件上该字段不存在且 `vipsheader` exit=1 | §10.1 增加"字段缺失=1 页，按 stderr 文本区分真错误"（§0 第 22 条） |
| 7 | 未提 HEIC 输出 | `heifsave` 写 HEIC 直接失败 | §4.2 输出表标注不可用（§0 第 23 条） |
| 8 | 未提 CMYK 转换精度 | 自动转换是朴素换算，不经 ICC | §6.2 增加"记录转换事实"要求（§0 第 24 条） |

---

## 7. 未验证项（诚实清单）

以下没测，不要在实现或文档里当成"已验证"：

1. **GainMap/UltraHDR JPEG 重编码保留**：真实 Adobe Camera Raw 增益图样片实测（V3.29.140）确认 libvips 8.18.8 用 `keep=all` 重编码会丢 MPF 增益图与 `hdrgm` 数值（只剩 `hdrgm:Version=1.0`），所以当前不重压：`Get-ImageProbe.HasGainMap` 命中即 `SKIPPED_POLICY_PASSTHROUGH` + `file-skipped-gainmap`、不改源文件、不产出普通 SDR 图；`Test-Image-Metadata.ps1` 25 项覆盖保护性跳过。把增益图与 MPF 一起重写进新 JPEG 的"重压保留"仍未实现。XMP/IPTC/EXIF/ICC 保留已覆盖。
2. **HEIC / JXL / AVIF 的真实解码质量**：只做了"能不能开、能不能存"，没做像素比对。
3. **超大图**（>100 MP）、16-bit CMYK、分离色调 TIFF 的峰值内存与耗时（16-bit 缩放位深保持已由 V3.29.136 覆盖）。
4. **1-bit PNG 与索引色 PNG**：8-bit 索引色 PNG 已实测：libvips 解码为 8-bit sRGB 3/4 band，输出为 truecolor PNG、不保留调色板；产物不更小时安全记 `SKIPPED_NOT_SMALLER`。1-bit PNG 已实测（2026-12-26）：1200×800 `monob` 源 PNG（918 B）经 libvips 读为 8-bit `uchar b-w`（源 header `bits-per-sample: 1`），`pngsave --compression 6 --keep all` 输出 8-bit 灰度 PNG（8,086 B），引擎按 `SKIPPED_NOT_SMALLER` 跳过；当前不承诺保留 1-bit 位深。
5. **真实远端 SMB 与不同厂商 NAS**：V3.29.139 已在 Windows 11 → WSL2 Samba 4.23.6 真实远端共享上跑 `Verify-RemoteSmb.ps1` 7/7 PASS，并实测 512 MB 发布中途断链、旧目标完整、重连后清理遗留 stage 并成功发布（`docs/ENV-VERIFICATION-MATRIX.md` §3.5）；同卷 `File.Replace` 在该 Samba 上原生成功，跨卷真实走了 `publish-replace-fallback`。未验证真实群晖/威联通等 NAS 服务端与 SMB 凭据过期后的客户端自动重连；不同服务端不支持 Replace 时由自适应用例覆盖同卷回退。
6. **并发进程数 × 大图的整体内存曲线**：V3.29.135 已用 48MP/108MP 合成样本覆盖 1–8 worker 的整树峰值（见 `docs/ENV-VERIFICATION-MATRIX.md` §3.3）；真实 >100MP 素材的并发内存曲线仍未测。
7. **降采样质量**：`thumbnail` / `resize` 的内核选择对照片与截图的不同影响，属 Phase 4 基准范围。
8. **多线程在更大核数机器上的表现**：本机 16 逻辑核无收益，不排除其他平台有差异；`-MaxWorkers` 的默认值需在目标机实测后定。
9. **显式 ICC 色彩管理转换**：当前只通过 `keep=all` 保留 ICC profile，不按 ICC 做像素级色彩管理转换；CMYK→sRGB 等自动转换仍是 libvips 朴素换算（已记录为 `naive-cmyk-to-srgb`）。

---

## 8. 复现与回归

```powershell
# 全量（含并发与内存，约 15 秒）
.\Test-Image-Environment.ps1 -VipsPath "C:\vips\bin"

# 只要契约，不测性能
.\Test-Image-Environment.ps1 -VipsPath "C:\vips\bin" -SkipTiming

# 保留全部样本，用于人工核对
.\Test-Image-Environment.ps1 -VipsPath "C:\vips\bin" -WorkRoot "D:\Temp\vips-env" -KeepArtifacts
```

判定口径：`FAIL=0` 即通过，`WARN` 需人工确认（版本不一致、线程收益为 0 属预期 WARN）。脚本退出码 0/1，可直接串进 CI 或夜间批次的预检。

`-VipsPath` 三种写法等价（V3.29.51）：`vips.exe` 完整路径、它所在的目录、或安装根（`<根>\bin\vips.exe`，官方 Windows 包解压出来的形状）。给安装根时两个脚本各自向内找一层 `bin\`，与 `VIPS_HOME` 的解析口径一致；`vipsheader.exe` 仍必须与 `vips.exe` 同目录。

升级 libvips 版本时的强制流程见方案 §3.1：新版本必须让本脚本全绿，并抽样比对新旧版本的输出字节与像素差异。
