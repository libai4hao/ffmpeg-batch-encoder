#Requires -Version 7.0
# 公共库 内部模块：CommonHash.ps1（V3.29.125 Phase 1，自 lib\Fbe.Common.ps1 按职责拆出）。
# 由 lib\Fbe.Common.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Get-FileSha256([string]$Path) {
    # V3.29.20：三个引擎共用的源文件内容哈希。原来视频/图片各写一份、音频另叫 Get-AudioFileSha256，
    # 三份实现必须同时正确才有意义——抽到这里以后，"发布前复核内容"只有一处可改。
    if ([string]::IsNullOrWhiteSpace($Path)) { throw "Get-FileSha256：路径为空" }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Test-FileFingerprint {
    # 发布前复核源文件未变（长度 + mtime + 可选 SHA-256）。
    # 只比大小/mtime 抓不到"同长度、同时间戳"的原地改写（备份还原、同步工具回写、脚本先覆盖后恢复 mtime），
    # 所以调用方应当把编码开始前取到的哈希一起传进来。
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][long]$Length,
        [Parameter(Mandatory)][long]$WriteTimeUtcTicks,
        [string]$Sha256 = ''
    )
    $now = Get-Item -LiteralPath $Path -Force
    if ($null -eq $now) { return $false }
    if ($now.Length -ne $Length -or $now.LastWriteTimeUtc.Ticks -ne $WriteTimeUtcTicks) { return $false }
    if (-not [string]::IsNullOrEmpty($Sha256)) {
        if ((Get-FileSha256 -Path $Path) -ne $Sha256) { return $false }
    }
    return $true
}

function Get-StringSha256([string]$Text) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)))).Replace("-","")
    } finally { $sha.Dispose() }
}

