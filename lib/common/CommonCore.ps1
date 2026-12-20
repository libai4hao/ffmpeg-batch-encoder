#Requires -Version 7.0
# 公共库 内部模块：CommonCore.ps1（V3.29.125 Phase 1，自 lib\Fbe.Common.ps1 按职责拆出）。
# 由 lib\Fbe.Common.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Normalize-FullPath([string]$Path) {
    $full = [IO.Path]::GetFullPath($Path)
    $rootPath = [IO.Path]::GetPathRoot($full)
    if ($full.Length -gt $rootPath.Length) { return $full.TrimEnd('\','/') }
    return $rootPath
}

function Get-CommonAncestorDir([string[]]$Paths) {
    # 列表模式的镜像根：所有条目目录部分的公共前缀；跨卷或不同 UNC 共享（无公共根）返回 $null。
    # 用 [IO.Path] 取卷根再比相对段：手工按分隔符切字符串会丢掉 UNC 前导 \\，
    # 也会把 "D:\a.mkv","D:\b.mkv" 拼成 "D:\D:"；这里让 GetPathRoot 决定什么是"根"。
    if ($null -eq $Paths -or $Paths.Count -eq 0) { return $null }
    $dirs = @(foreach ($path in $Paths) {
        $full = [IO.Path]::GetFullPath($path)
        $dir = [IO.Path]::GetDirectoryName($full)
        if ([string]::IsNullOrEmpty($dir)) { return $null }
        $dir
    })
    if ($dirs.Count -eq 0) { return $null }
    $root = [IO.Path]::GetPathRoot($dirs[0])
    if ([string]::IsNullOrEmpty($root)) { return $null }
    # UNC 的卷根必须是 \\server\share；不同共享的 GetPathRoot 各自成根，这里统一判为跨根。
    if ($root.StartsWith('\\') -and @($root.TrimEnd('\','/') -split '[\\/]' | Where-Object { $_ -ne '' }).Count -lt 2) { return $null }
    foreach ($dir in $dirs) {
        if (-not [string]::Equals([IO.Path]::GetPathRoot($dir), $root, [StringComparison]::OrdinalIgnoreCase)) { return $null }
    }
    $seps = [char[]]@('\','/')
    $common = @($dirs[0].Substring($root.Length).Split($seps, [StringSplitOptions]::RemoveEmptyEntries))
    foreach ($dir in $dirs) {
        $parts = @($dir.Substring($root.Length).Split($seps, [StringSplitOptions]::RemoveEmptyEntries))
        $limit = [math]::Min($common.Count, $parts.Count)
        $keep = 0
        while ($keep -lt $limit -and $common[$keep].Equals($parts[$keep], [StringComparison]::OrdinalIgnoreCase)) { $keep++ }
        if ($keep -eq 0) { $common = @(); break }
        $common = @($common[0..($keep - 1)])
    }
    if ($common.Count -eq 0) { return $root.TrimEnd('\','/') + [IO.Path]::DirectorySeparatorChar }
    return [IO.Path]::Combine($root, ($common -join [IO.Path]::DirectorySeparatorChar))
}

function Get-ObjectField($Object, [string]$Name, $Default = $null) {
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $Default
}

function Format-Clock([double]$Seconds) {
    if ($Seconds -lt 0 -or [double]::IsNaN($Seconds) -or [double]::IsInfinity($Seconds)) { return "--:--:--" }
    $time = [TimeSpan]::FromSeconds($Seconds)
    return ("{0:D2}:{1:D2}:{2:D2}" -f [int][math]::Floor($time.TotalHours),$time.Minutes,$time.Seconds)
}

