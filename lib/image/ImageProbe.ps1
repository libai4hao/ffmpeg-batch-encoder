#Requires -Version 7.0
# 图片引擎 内部模块：ImageProbe.ps1（V3.29.125 Phase 1，自 Compress-Image.ps1 按职责拆出）。
# 由 Compress-Image.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Test-TgaFooterSignature([string]$Path) {
    # TGA 2.0 在文件尾 18 字节写 "TRUEVISION-XFILE.\0"；老式 TGA 没有签名。
    $stream = $null
    try {
        $stream = [IO.File]::OpenRead($Path)
        if ($stream.Length -lt 26) { return $false }
        [void]$stream.Seek(-26, [IO.SeekOrigin]::End)
        $buffer = New-Object byte[] 26
        [void]$stream.Read($buffer, 0, 26)
        $text = [Text.Encoding]::GetEncoding(28591).GetString($buffer, 0, 17)
        return $text.StartsWith("TRUEVISION-XFILE")
    } catch {
        return $false
    } finally {
        if ($stream) { $stream.Dispose() }
    }
}

function Test-SvgSignature([string]$Path) {
    $stream = $null
    try {
        $stream = [IO.File]::OpenRead($Path)
        $length = [int][math]::Min(2048, $stream.Length)
        if ($length -le 0) { return $false }
        $buffer = New-Object byte[] $length
        [void]$stream.Read($buffer, 0, $length)
        $text = [Text.Encoding]::UTF8.GetString($buffer).TrimStart([char]0xFEFF, ' ', "`t", "`r", "`n")
        if (-not $text.StartsWith("<")) { return $false }
        return ($text -match '(?i)<svg[\s>]')
    } catch {
        return $false
    } finally {
        if ($stream) { $stream.Dispose() }
    }
}

function Get-MagicFormat([string]$Path) {
    $stream = $null
    try {
        $stream = [IO.File]::OpenRead($Path)
        $buffer = New-Object byte[] 32
        $read = $stream.Read($buffer, 0, $buffer.Length)
        if ($read -lt 12) { return "UNKNOWN" }
        if ($buffer[0] -eq 0xFF -and $buffer[1] -eq 0xD8 -and $buffer[2] -eq 0xFF) { return "JPEG" }
        if ($buffer[0] -eq 0x89 -and $buffer[1] -eq 0x50 -and $buffer[2] -eq 0x4E -and $buffer[3] -eq 0x47) { return "PNG" }
        if ($buffer[0] -eq 0x47 -and $buffer[1] -eq 0x49 -and $buffer[2] -eq 0x46) { return "GIF" }
        if ($buffer[0] -eq 0x42 -and $buffer[1] -eq 0x4D) { return "BMP" }
        if (($buffer[0] -eq 0x49 -and $buffer[1] -eq 0x49 -and $buffer[2] -eq 0x2A) -or ($buffer[0] -eq 0x4D -and $buffer[1] -eq 0x4D -and $buffer[3] -eq 0x2A)) { return "TIFF" }
        if ($buffer[0] -eq 0x52 -and $buffer[1] -eq 0x49 -and $buffer[2] -eq 0x46 -and $buffer[3] -eq 0x46 -and
            $buffer[8] -eq 0x57 -and $buffer[9] -eq 0x45 -and $buffer[10] -eq 0x42 -and $buffer[11] -eq 0x50) { return "WebP" }
        if ($buffer[0] -eq 0xFF -and $buffer[1] -eq 0x0A) { return "JXL" }
        # ISO-BMFF: 4 字节长度 + 'ftyp' + brand
        if ($buffer[4] -eq 0x66 -and $buffer[5] -eq 0x74 -and $buffer[6] -eq 0x79 -and $buffer[7] -eq 0x70) {
            $brand = [Text.Encoding]::ASCII.GetString($buffer, 8, 4)
            if ($brand -in @("avif","avis")) { return "AVIF" }
            if ($brand -in @("heic","heix","hevc","mif1","msf1")) { return "HEIC" }
            return "ISOBMFF"
        }
        if ($buffer[0] -eq 0x25 -and $buffer[1] -eq 0x50 -and $buffer[2] -eq 0x44 -and $buffer[3] -eq 0x46) { return "PDF" }
        # PSD: '8BPS'
        if ($buffer[0] -eq 0x38 -and $buffer[1] -eq 0x42 -and $buffer[2] -eq 0x50 -and $buffer[3] -eq 0x53) { return "PSD" }
        # TGA 没有文件头魔数，标准做法是看文件尾 18 字节的签名；无签名时按 UNKNOWN 处理。
        if ($Path -match '(?i)\.tga$' -and (Test-TgaFooterSignature $Path)) { return "TGA" }
        # SVG 是文本：允许 BOM/XML 声明/注释在 <svg 之前，所以在文件开头 2 KB 里嗅探。
        if ($buffer[0] -eq 0x3C -or ($buffer[0] -eq 0xEF -and $buffer[1] -eq 0xBB)) {
            if (Test-SvgSignature $Path) { return "SVG" }
        }
        return "UNKNOWN"
    } catch {
        return "UNKNOWN"
    } finally {
        if ($stream) { $stream.Dispose() }
    }
}

function Test-SourceFileComplete {
    # 结构性完整性检查：只看"文件尾部该有的结束标记在不在"，不解码。
    # 起因：截断到 60% 的 JPEG 会被 libvips 容错解码（缺的区域补灰），产物能过完整解码验证，
    # 于是归档里会静默出现"能读但下半截是灰的"图。默认不启用（保持历史行为），
    # 用 -RequireCompleteFile 显式打开后，这类源直接判 FAILED，不进编码。
    param([string]$Path, [string]$Magic)

    $tailSize = 65536
    $tail = $null
    try {
        $stream = [IO.File]::OpenRead($Path)
        try {
            $length = [int][math]::Min($tailSize, $stream.Length)
            $stream.Seek(-$length, [IO.SeekOrigin]::End) | Out-Null
            $tail = New-Object byte[] $length
            $read = 0
            while ($read -lt $length) {
                $n = $stream.Read($tail, $read, $length - $read)
                if ($n -le 0) { break }
                $read += $n
            }
        } finally {
            $stream.Dispose()
        }
    } catch {
        # fail-closed：打开 -RequireCompleteFile 就是"源不可信就不产出"。读不动（权限、坏扇区、
        # 网络共享掉线、正被别的进程写）与"尾部没有结束标记"一样不可信，这里必须判不完整并写明原因。
        # 历史实现在这个分支 return $true（fail-open），等于让门禁在最需要它的时候静默放过。
        return [pscustomobject]@{ Complete = $false; Reason = "源文件尾部无法读取（$($_.Exception.Message)），按 -RequireCompleteFile 判为不完整" }
    }

    switch ($Magic) {
        "JPEG" {
            # JPEG 以 FF D9 结束；有的写入器会在 EOI 后追加字节（缩略图、厂商私有段），所以扫尾部而不是只看最后两字节。
            for ($i = $tail.Length - 2; $i -ge 0; $i--) {
                if ($tail[$i] -eq 0xFF -and $tail[$i + 1] -eq 0xD9) {
                    return [pscustomobject]@{ Complete = $true; Reason = "" }
                }
            }
            return [pscustomobject]@{ Complete = $false; Reason = "缺少 JPEG 结束标记（FF D9），文件被截断" }
        }
        "PNG" {
            # 只找 ASCII "IEND" 会误判：IDAT 压缩流里可能恰好出现这四个字节。IEND 是长度 0 的块，
            # 后面紧跟固定 CRC AE 42 60 82，所以按"IEND + CRC"这八个字节扫尾部，才算结构校验。
            $signature = [byte[]](0x49,0x45,0x4E,0x44,0xAE,0x42,0x60,0x82)
            for ($i = $tail.Length - $signature.Length; $i -ge 0; $i--) {
                $hit = $true
                for ($k = 0; $k -lt $signature.Length; $k++) {
                    if ($tail[$i + $k] -ne $signature[$k]) { $hit = $false; break }
                }
                if ($hit) { return [pscustomobject]@{ Complete = $true; Reason = "" } }
            }
            return [pscustomobject]@{ Complete = $false; Reason = "缺少 PNG IEND 块（含固定 CRC），文件被截断" }
        }
        "WebP" {
            # RIFF 头里的长度必须与实际文件长度一致（+8 字节头）；不一致说明写到一半断了。
            $stream = [IO.File]::OpenRead($Path)
            try {
                $header = New-Object byte[] 8
                $read = $stream.Read($header, 0, 8)
                $declared = if ($read -eq 8) { [BitConverter]::ToUInt32($header, 4) } else { 0 }
                $actual = [int64]$stream.Length
            } finally {
                $stream.Dispose()
            }
            if ($declared -gt 0 -and ($declared + 8) -eq $actual) { return [pscustomobject]@{ Complete = $true; Reason = "" } }
            return [pscustomobject]@{ Complete = $false; Reason = "RIFF 声明长度与实际不符（声明 $declared、实际 $($actual - 8)），文件被截断" }
        }
        # GIF 分支已删除：GIF 不在 SupportedSourceFormats 里，编码前就在"格式不支持"那一关被
        # SKIPPED_UNSUPPORTED_FORMAT 拦下，这里的 0x3B 检查从来不可能执行到（V3.12.0 的覆盖声明是空转）。
        default {
            # TIFF / BMP / AVIF 没有统一的尾部结束标记（TIFF 靠 IFD 链、BMP 靠头里的字节数字段），
            # 不做结构校验是已知边界；这些格式的截断由后续 vips 探测/完整解码验证兜底。
            return [pscustomobject]@{ Complete = $true; Reason = "" }
        }
    }
}

function Test-PngHasAnimationControl([string]$Path) {
    # APNG 的 acTL 出现在第一个 IDAT 之前；按 PNG chunk 结构（长度 4 + 类型 4 + 数据 + CRC 4）
    # 逐个类型判定，最多走到第一个 IDAT 就停。
    # 不能像早期实现那样在 8 KB 文本里 Contains("acTL")：tEXt/iTXt 里出现这四个字符就会把普通
    # PNG 误判成动图而整张跳过（libvips 8.18.8 看不到 acTL，只能自己扫）。
    # V3.29.27 起改成三态 'animated' / 'static' / 'unknown'，并且 fail-closed：
    # 读不出来、结构不认识、1 MB 内还没走到 IDAT —— 一律 'unknown'，调用方按动图跳过。
    # 以前所有异常路径 return $false，等于把"没看懂"当成"静态"，正好放过它存在的意义。
    $stream = $null
    try {
        $stream = [IO.File]::OpenRead($Path)
        $header = New-Object byte[] 8
        if ($stream.Read($header, 0, 8) -ne 8) { return 'unknown' }
        if ($header[0] -ne 0x89 -or $header[1] -ne 0x50 -or $header[2] -ne 0x4E -or $header[3] -ne 0x47) { return 'unknown' }
        $offset = 8
        while ($offset -lt 1048576) {
            $chunkHeader = New-Object byte[] 8
            if ($stream.Read($chunkHeader, 0, 8) -ne 8) { return 'unknown' }
            $length = [System.Net.IPAddress]::NetworkToHostOrder([BitConverter]::ToInt32($chunkHeader, 0))
            $type = [Text.Encoding]::ASCII.GetString($chunkHeader, 4, 4)
            if ($type -eq "acTL") { return 'animated' }
            if ($type -eq "IDAT" -or $type -eq "IEND") { return 'static' }
            if ($length -lt 0 -or $length -gt 8388608) { return 'unknown' }
            [void]$stream.Seek([int64]$length + 4, [IO.SeekOrigin]::Current)
            $offset += 12 + $length
        }
        # 前 1 MB 全是元数据块：acTL 可能还在后面，不能判静态。
        return 'unknown'
    } catch {
        return 'unknown'
    } finally {
        if ($stream) { $stream.Dispose() }
    }
}

function Get-AlphaFromHeader([string]$Interpretation, [int]$Bands) {
    # libvips 的惯例：alpha 不是一个标签，而是"多出来的 band"。
    # 基础 band 数由色彩解释决定：cmyk=4，单色=1，其余 RGB 类=3。
    $base = 3
    switch ($Interpretation) {
        "cmyk" { $base = 4 }
        "cmykq" { $base = 4 }
        "b-w" { $base = 1 }
        "grey16" { $base = 1 }
        "srgb" { $base = 3 }
        "rgb16" { $base = 3 }
        "scrgb" { $base = 3 }
        "multiband" { $base = $Bands }
        default { $base = $Bands }
    }
    return ($Bands -gt $base)
}

function Get-ImageProbe([string]$Path) {
    # 一次 vipsheader -a 拿到全部字段：逐字段 -f 要 6-7 次进程启动（28.6 ms/次），
    # 上千张小图会白花两分钟。-a 对二进制字段只输出"N bytes of binary data"，
    # 不会把 ICC/EXIF 的几 MB 内容倒进 PowerShell 字符串（这一点已实测）。
    $result = Invoke-VipsHeader @("-a", $Path) 60
    if ($result.TimedOut) {
        return [pscustomobject]@{ Ok = $false; Error = "vipsheader 超时"; Path = $Path }
    }
    if ($result.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; Error = (($result.Error -split "`n" | Where-Object { $_ -match '\S' } | Select-Object -First 3) -join " ").Trim(); Path = $Path }
    }
    $fields = @{}
    foreach ($line in ($result.Output -split "`r?`n")) {
        if ($line -match '^([A-Za-z0-9_\-]+):\s?(.*)$') {
            $key = $Matches[1]
            $value = $Matches[2]
            if (-not $fields.ContainsKey($key)) { $fields[$key] = $value }
        }
    }
    if (-not $fields.ContainsKey("width") -or -not $fields.ContainsKey("height")) {
        return [pscustomobject]@{ Ok = $false; Error = "vipsheader 未返回宽高"; Path = $Path }
    }
    $bands = 0
    [void][int]::TryParse([string]$fields["bands"], [ref]$bands)
    $interpretation = Convert-EnumToken ([string]$fields["interpretation"])
    # 注意命名：这是"每样本的位深类型"（uchar/ushort/float），不是容器格式（JPEG/PNG）。
    # 早期版本把它叫 Format 并与目标格式比较，导致所有文件都被判"类型不符"。
    $bandFormat = Convert-EnumToken ([string]$fields["format"])
    $orientation = 1
    if ($fields.ContainsKey("orientation")) { [void][int]::TryParse([string]$fields["orientation"], [ref]$orientation) }
    $pages = 1
    if ($fields.ContainsKey("n-pages")) {
        $parsedPages = 0
        if ([int]::TryParse([string]$fields["n-pages"], [ref]$parsedPages)) { $pages = $parsedPages }
    }
    $hasGainMap = $false
    $loader = [string]$fields["vips-loader"]
    if ($loader -match 'jpeg') {
        # V3.29.140：真实 Adobe Camera Raw GainMap JPEG 实测发现 libvips 8.18.8 重编码会丢掉
        # 追加的增益图 JPEG（MPF）并把 hdrgm 参数剥得只剩 Version=1.0。这里只扫描 JPEG 头部
        # 元数据段（APP1 XMP / APP2/MPF 都在 SOS 之前，1 MB 足以覆盖），发现增益图标记由
        # 调用方保护性跳过，绝不把 HDR 图静默压成普通 SDR。
        try {
            $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
            try {
                $limit = [int][Math]::Min(1048576L, $stream.Length)
                if ($limit -gt 0) {
                    $buffer = New-Object byte[] $limit
                    $offset = 0
                    while ($offset -lt $limit) {
                        $read = $stream.Read($buffer, $offset, $limit - $offset)
                        if ($read -le 0) { break }
                        $offset += $read
                    }
                    if ($offset -gt 0) {
                        $head = [Text.Encoding]::Latin1.GetString($buffer, 0, $offset)
                        if ($head -match 'hdrgm:(GainMapMax|HDRCapacityMax)' -or
                            $head -match 'urn:iso:std:iso:ts:21496:-1' -or
                            $head -match 'Item:Semantic\s*=\s*"GainMap"') {
                            $hasGainMap = $true
                        }
                    }
                }
            } finally {
                $stream.Dispose()
            }
        } catch { }
    }
    return [pscustomobject]@{
        Ok = $true
        Path = $Path
        Width = [int]$fields["width"]
        Height = [int]$fields["height"]
        Bands = $bands
        BandFormat = $bandFormat
        Interpretation = $interpretation
        Orientation = $orientation
        Pages = $pages
        Loader = $loader
        HasIcc = $fields.ContainsKey("icc-profile-data")
        HasAlpha = (Get-AlphaFromHeader $interpretation $bands)
        HasGainMap = $hasGainMap
        Error = ""
    }
}

