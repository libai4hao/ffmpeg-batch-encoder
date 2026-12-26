#Requires -Version 7.0
# 公共库 内部模块：CommonHash.ps1（V3.29.125 Phase 1，自 lib\Fbe.Common.ps1 按职责拆出）。
# 由 lib\Fbe.Common.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Get-FileSha256([string]$Path) {
    # V3.29.20：三个引擎共用的源文件内容哈希。原来视频/图片各写一份、音频另叫 Get-AudioFileSha256，
    # 三份实现必须同时正确才有意义——抽到这里以后，"发布前复核内容"只有一处可改。
    if ([string]::IsNullOrWhiteSpace($Path)) { throw "Get-FileSha256：路径为空" }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Get-SampledFileSha256([string]$Path) {
    # V3.29.147：-ResumeFingerprint sample 第三档的内容指纹。不读整个文件，只取三段 1 MiB 窗口：
    # 头（偏移 0）、中（floor(len/2) - 512 KiB，不足则取 0）、尾（max(0, len - 1 MiB)）；偏移去重后按升序
    # 把实际读到的字节依次送进同一个 SHA-256。固定 3 MiB 的读量让机械盘/网络盘上的续跑开销与文件大小无关，
    # 注意去重的是起始偏移：1–3 MiB 小文件的中/尾窗口区间可能与头部重叠，重叠字节会按各自偏移重复计入
    # （结果确定，读量仍≤3 MiB）。代价是只看得到这三段：窗口之外的"同大小同 mtime"改写抓不到（需要全量就用 -ResumeFingerprint hash）。
    if ([string]::IsNullOrWhiteSpace($Path)) { throw "Get-SampledFileSha256：路径为空" }
    $chunk = 1MB
    $length = ([IO.FileInfo]::new($Path)).Length
    $rawOffsets = @(
        [long]0,
        [long][Math]::Max(0L, [long]($length / 2) - [long]($chunk / 2)),
        [long][Math]::Max(0L, [long]($length - $chunk))
    )
    $sha = [Security.Cryptography.IncrementalHash]::CreateHash([Security.Cryptography.HashAlgorithmName]::SHA256)
    $stream = $null
    try {
        $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        $buffer = [byte[]]::new($chunk)
        foreach ($offset in ($rawOffsets | Sort-Object -Unique)) {
            if ($offset -ge $length) { continue }
            [void]$stream.Seek([long]$offset, [IO.SeekOrigin]::Begin)
            $remaining = [int][Math]::Min([long]$chunk, [long]($length - $offset))
            $total = 0
            while ($total -lt $remaining) {
                $read = $stream.Read($buffer, $total, $remaining - $total)
                if ($read -le 0) { break }
                $total += $read
            }
            if ($total -gt 0) { $sha.AppendData($buffer, 0, $total) }
        }
        return ([BitConverter]::ToString($sha.GetHashAndReset())).Replace("-", "")
    } finally {
        if ($null -ne $stream) { $stream.Dispose() }
        $sha.Dispose()
    }
}

function Test-FileFingerprint {
    # 发布前复核源文件未变（长度 + mtime + 可选内容指纹）。
    # 只比大小/mtime 抓不到"同长度、同时间戳"的原地改写（备份还原、同步工具回写、脚本先覆盖后恢复 mtime），
    # 所以调用方应当把编码开始前取到的指纹一起传进来：全量口径传 -Sha256，抽样口径（V3.29.147）传 -SampleSha256。
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][long]$Length,
        [Parameter(Mandatory)][long]$WriteTimeUtcTicks,
        [string]$Sha256 = '',
        [string]$SampleSha256 = ''
    )
    $now = Get-Item -LiteralPath $Path -Force
    if ($null -eq $now) { return $false }
    if ($now.Length -ne $Length -or $now.LastWriteTimeUtc.Ticks -ne $WriteTimeUtcTicks) { return $false }
    if (-not [string]::IsNullOrEmpty($Sha256)) {
        if ((Get-FileSha256 -Path $Path) -ne $Sha256) { return $false }
    }
    if (-not [string]::IsNullOrEmpty($SampleSha256)) {
        if ((Get-SampledFileSha256 -Path $Path) -ne $SampleSha256) { return $false }
    }
    return $true
}

function Get-StringSha256([string]$Text) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)))).Replace("-","")
    } finally { $sha.Dispose() }
}

