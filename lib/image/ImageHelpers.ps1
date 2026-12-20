#Requires -Version 7.0
# 图片引擎 内部模块：ImageHelpers.ps1（V3.29.125 Phase 1，自 Compress-Image.ps1 按职责拆出）。
# 由 Compress-Image.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Format-ByteSize([double]$Bytes) {
    if ($Bytes -lt 0) { return "-$((Format-ByteSize ([math]::Abs($Bytes))))" }
    if ($Bytes -ge 1GB) { return ("{0:N2} GB" -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ("{0:N2} MB" -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ("{0:N2} KB" -f ($Bytes / 1KB)) }
    return ("{0:N0} B" -f $Bytes)
}

function Convert-EnumToken([string]$Value) {
    if ($Value -match 'VIPS_[A-Z_]+_([A-Za-z0-9]+)\s*\)') { return $Matches[1].ToLowerInvariant() }
    return $Value.Trim().ToLowerInvariant()
}

function Get-RequiredOutputBytes([long]$SourceBytes) {
    # 输出卷预检口径（V3.29.27）：图片产物按"源的 60%"估——优化型编码正常不会比原图大，
    # 个别变大的是收益门槛与 -Overwrite 各自的事；再留 512 MB 给日志/清单/CSV/临时文件。
    $scaled = [long][math]::Ceiling([double]$SourceBytes * $script:OutputBytesRatio)
    return [long][math]::Max($script:PeakFloorBytes, $scaled)
}

function Get-OutputFreeBytes([string]$Path) {
    # 输出卷可用字节；读不到（UNC、无盘符、权限不足）返回 $null，调用方按"预检不了"处理，
    # 不因为读不到空间就拒绝整批。
    try {
        $full = [IO.Path]::GetFullPath($Path)
        $root = [IO.Path]::GetPathRoot($full)
        if ([string]::IsNullOrWhiteSpace($root)) { return $null }
        if ($root.StartsWith('\\')) { return $null }
        return [long]([IO.DriveInfo]::new($root).AvailableFreeSpace)
    } catch {
        return $null
    }
}

function Get-LongEdge([int]$Width, [int]$Height) {
    if ($Width -ge $Height) { return $Width }
    return $Height
}

