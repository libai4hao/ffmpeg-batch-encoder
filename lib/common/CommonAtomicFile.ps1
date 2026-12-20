#Requires -Version 7.0
# 公共库 内部模块：CommonAtomicFile.ps1（V3.29.125 Phase 1，自 lib\Fbe.Common.ps1 按职责拆出）。
# 由 lib\Fbe.Common.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Write-TextFileAtomically {
    # 清单 / sidecar 这类"要么是旧版本、要么是新版本"的小文件统一走这里（V3.29.20）。
    # 先写同目录临时文件再移动：写一半断电时目标要么不存在、要么还是旧的，不会留下半截 JSON。
    # 目标已存在时 Move(..., overwrite=true) 在 NTFS 是原子替换；exFAT/SMB 上失败就退回删除后移动——
    # 这些文件丢了可以由产物重建，不值得像发布产物那样做备份回滚。
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [switch]$Bom
    )
    $dir = Split-Path -Parent $Path
    if ([string]::IsNullOrWhiteSpace($dir)) { $dir = '.' }
    if (-not (Test-Path -LiteralPath $dir)) { [void][IO.Directory]::CreateDirectory($dir) }
    $temp = Join-Path $dir (([IO.Path]::GetFileName($Path)) + ".tmp-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
    $encoding = [Text.UTF8Encoding]::new([bool]$Bom)
    [IO.File]::WriteAllText($temp, $Text, $encoding)
    try {
        [IO.File]::Move($temp, $Path, $true)
    } catch [System.IO.IOException], [System.UnauthorizedAccessException], [System.PlatformNotSupportedException] {
        if (Test-Path -LiteralPath $Path) { [IO.File]::Delete($Path) }
        [IO.File]::Move($temp, $Path)
    } finally {
        if (Test-Path -LiteralPath $temp) { try { [IO.File]::Delete($temp) } catch { } }
    }
}

function Write-JsonFileAtomically {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowNull()]$Object,
        [int]$Depth = 6,
        [switch]$Bom
    )
    Write-TextFileAtomically -Path $Path -Text ($Object | ConvertTo-Json -Depth $Depth) -Bom:$Bom
}

