#Requires -Version 7.0
# 三个引擎共用的纯函数与队列小工具。
#
# 用点源（dot-source）而不是 Import-Module 装载：Test-QueueCancelled / Register-QueueTemp 要读引擎自己的
# $script:QueueActive、$QueueResultPath、$CancelFilePath，模块会把函数关进自己的会话状态，
# 点源才会顺着调用方的作用域找到这些变量。
#
# 这里的实现是唯一一份，引擎里不再留副本；AST 抽取型测试也从这里取函数。
# 改任何函数都要重跑 Test-Engine-PathLogic、Test-Hdr-And-Hardware、Test-Thumbnail、
# Test-Queue-Machine-Interface 与 Test-Regression。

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

function Get-StringSha256([string]$Text) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)))).Replace("-","")
    } finally { $sha.Dispose() }
}

function Resolve-StageTimeout {
    # 把"配置值"翻译成"本次实际用的秒数"。
    #   -1 = 自动：按媒体时长推导（长视频给长上限，短视频给最小兜底），0 = 明确不限时，>0 = 固定值。
    # 固定短超时会误杀长视频的全解码验证，固定长超时又让短视频卡死后白等——所以默认走自动。
    param(
        [int]$Configured,
        [double]$DurationSeconds,
        [double]$Factor = 1.5,
        [int]$Minimum = 120
    )
    if ($Configured -gt 0) { return $Configured }
    if ($Configured -eq 0) { return 0 }
    if ($DurationSeconds -le 0) { return $Minimum }
    return [int][math]::Ceiling([math]::Max($Minimum, $DurationSeconds * $Factor))
}

function Test-QueueCancelled {
    return ($script:QueueActive -and -not [string]::IsNullOrEmpty($CancelFilePath) -and (Test-Path -LiteralPath $CancelFilePath))
}

function Register-QueueTemp {
    # 登记本次运行创建的临时产物（队列强杀后只删这里登记过的路径）。
    # 不按 *.partial.* 通配清理：xxx.partial.mp4 / xxx.partial.flac 在各引擎里都是合法源文件，通配会误删用户文件。
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    if (-not ($script:QueueActive -and $QueueResultPath -and $QueueJobId)) { return }
    try {
        $dir = Split-Path -Parent $QueueResultPath
        if ([string]::IsNullOrWhiteSpace($dir)) { return }
        $registry = Join-Path $dir ("{0}.temps.txt" -f $QueueJobId)
        [IO.File]::AppendAllText($registry, $Path + "`n", [Text.UTF8Encoding]::new($false))
    } catch {
        # 登记失败只影响"强杀后能不能清理"，不能影响编码本身
    }
}
