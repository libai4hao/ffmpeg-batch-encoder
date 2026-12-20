#Requires -Version 7.0
# 三个引擎共用的纯函数与队列小工具。
#
# 用点源（dot-source）而不是 Import-Module 装载：Test-QueueCancelled / Register-QueueTemp 要读引擎自己的
# $script:QueueActive、$QueueResultPath、$CancelFilePath，模块会把函数关进自己的会话状态，
# 点源才会顺着调用方的作用域找到这些变量。
#
# 这里的实现是唯一一份，引擎里不再留副本；AST 抽取型测试也从这里取函数。
# 边界（V3.29.41 写清，别把这句话当"全仓只有一处起了子进程"）：视频编码主路径
# （Compress-Video.ps1 的 ffmpeg 调用）自己构造 ProcessStartInfo 并用 ArgumentList 传参，
# 不走这里的 Invoke-CapturedNative——它要边跑边读进度、留超时与看门狗，塞进捕获封装反而绕。
# 那条路径的转义正确性由 Test-NativeArgQuoting 与"参数逐字相等"的结构断言盯着。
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

function Get-StringSha256([string]$Text) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)))).Replace("-","")
    } finally { $sha.Dispose() }
}

function Get-CentralManifestFilePath([string]$Root, [string]$Dest, [string]$Suffix) {
    # 集中清单的规范路径：<根>\<产物名>-<产物绝对路径哈希前16位><后缀>。
    # 三个引擎同一条规则（V3.29.53 收进公共库）：按绝对路径算哈希，所以下一次运行、
    # 哪怕换了 job 目录或换了主目录，都还能按产物路径算回同一个文件名。
    $full = [IO.Path]::GetFullPath($Dest)
    $hash = Get-StringSha256 ($full.ToLowerInvariant())
    $name = Format-ManifestNamePart ([IO.Path]::GetFileName($full))
    return (Join-Path $Root ($name + "-" + $hash.Substring(0, 16) + $Suffix))
}

function Get-LegacyManifestRoots([string]$Root) {
    # R3 清单读取链第 2 层（V3.29.53）：<主目录>\.legacy-dirs.txt 里是"历史主目录"，
    # 一行一个绝对路径。队列每次启动按快照重写这份文件，引擎只读不写。
    # 主目录换过一次之后，旧位置里那些清单仍然要算数——否则整批产物会被当成无主。
    # 读不动 / 目录已不存在 → 当作没有历史目录，不影响主目录与旁车两层。
    if ([string]::IsNullOrWhiteSpace($Root)) { return @() }
    $file = Join-Path $Root ".legacy-dirs.txt"
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return @() }
    try {
        return @([IO.File]::ReadAllLines($file) |
            ForEach-Object { $_.Trim() } |
            Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Container) })
    } catch { return @() }
}

function Format-ManifestNamePart([string]$Name) {
    # 集中清单名 = 产物名 + "-" + 16 位哈希 + 后缀，比历史写法多 17 个字符；单个路径组件上限 255。
    # 产物名超过 150 就头尾各留一段（唯一性由哈希保证，产物名只是给人看的）。
    # 截断点不能落在代理对中间（V3.29.51）：半个代理对写进文件名，之后按名字拼回来就是另一个串。
    if ([string]::IsNullOrEmpty($Name) -or $Name.Length -le 150) { return $Name }
    $head = 110
    if ($head -gt 0 -and [char]::IsHighSurrogate($Name[$head - 1])) { $head-- }
    $tail = $Name.Length - 39
    if ($tail -lt $Name.Length -and [char]::IsLowSurrogate($Name[$tail])) { $tail++ }
    return ($Name.Substring(0, $head) + "~" + $Name.Substring($tail))
}

# 清单"同一次压制"的判据字段（V3.29.59，ARCHITECTURE §4.5 冲突规则）。
# 只放"同一次压制必然相等、不同次压制必然有差"的字段：产物字节数、源字节数/指纹、编码参数散列、
# 模式与预设。刻意不含 completedAt / jobId / kitVersion —— 它们一变就整份不同，会把
# "同一份清单的两个副本"误判成矛盾。字段在只在一份里出现时跳过比对（旧版清单缺字段很常见）。
$script:ManifestSignatureFields = @(
    'outputBytes', 'sourceBytes', 'sourceSha256', 'sourceLastWriteUtcTicks', 'fingerprintMode',
    'encoderParamHash', 'profile', 'encoder', 'crf', 'preset', 'targetFormat', 'quality',
    'outputWidth', 'outputHeight', 'outputDurationSeconds'
)

function Get-ManifestSignature([string]$Path) {
    # 读一份清单的判据字段；读不动/不是 JSON 返回 $null（调用方按"矛盾"处理：无法证明同源）。
    try {
        $text = [IO.File]::ReadAllText($Path)
        $document = $text | ConvertFrom-Json
    } catch { return $null }
    $fields = @{}
    foreach ($name in $script:ManifestSignatureFields) {
        $property = $document.PSObject.Properties[$name]
        if ($null -ne $property -and $null -ne $property.Value) { $fields[$name] = $property.Value }
    }
    return $fields
}

function Compare-ManifestProvenance([string]$Left, [string]$Right) {
    # 两份清单是否互相矛盾：返回 $null = 不矛盾（可能字段各不相同但共同字段一致），否则返回一句说明。
    # 只有两边都有的字段才比；一个共同字段都没有时按矛盾处理 —— 那等于"没有任何证据说明是同一份产物"。
    $leftFields = Get-ManifestSignature $Left
    $rightFields = Get-ManifestSignature $Right
    if ($null -eq $leftFields) { return "读不动或不是清单：$Left" }
    if ($null -eq $rightFields) { return "读不动或不是清单：$Right" }
    $common = 0
    foreach ($name in $script:ManifestSignatureFields) {
        if (-not $leftFields.ContainsKey($name) -or -not $rightFields.ContainsKey($name)) { continue }
        $common++
        if ([string]$leftFields[$name] -ne [string]$rightFields[$name]) {
            return ("{0}：{1} vs {2}（{3} / {4}）" -f $name, $leftFields[$name], $rightFields[$name],
                (Split-Path -Leaf $Left), (Split-Path -Leaf $Right))
        }
    }
    if ($common -eq 0) {
        return ("两份清单没有可比的字段（{0} / {1}）" -f (Split-Path -Leaf $Left), (Split-Path -Leaf $Right))
    }
    return $null
}

function Get-ManifestChain([string]$Root, [string]$Dest, [string]$Suffix) {
    # 清单读取链的唯一实现（V3.29.59，§4.5）：主目录 → 历史主目录 → 产物旁 sidecar。
    # 三层里可能同时存在同一份清单的多个副本（换过主目录、搬过机器、升级时留下的 sidecar）。
    # 规则：
    #   * 主目录里有 → 直接用（主目录优先，副本再多也不影响）；
    #   * 主目录没有、历史/sidecar 只有一份 → 用那一份；
    #   * 主目录没有、历史/sidecar 有多份且互相矛盾 → State=conflict、Path 指向一个不存在的规范位置，
    #     调用方按"未托管"处理（宁可让用户显式 -Overwrite / -ReplaceUntracked，也不拿一份对不上的清单
    #     去判"可以复用"——那会把上次压坏或另一份源的记录当成这次的依据）。
    # 返回 { Path, State = main|legacy|conflict|none, Copied, Detail }。
    $canonical = if ([string]::IsNullOrWhiteSpace($Root)) { $Dest + $Suffix } else { Get-CentralManifestFilePath $Root $Dest $Suffix }
    if (Test-Path -LiteralPath $canonical -PathType Leaf) {
        return [pscustomobject]@{ Path = $canonical; State = 'main'; Copied = @(); Detail = '' }
    }
    $older = New-Object System.Collections.Generic.List[string]
    foreach ($legacyRoot in (Get-LegacyManifestRoots $Root)) {
        $candidate = Get-CentralManifestFilePath $legacyRoot $Dest $Suffix
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $older.Add($candidate) }
    }
    $sidecar = $Dest + $Suffix
    if ($sidecar -ne $canonical -and (Test-Path -LiteralPath $sidecar -PathType Leaf)) { $older.Add($sidecar) }
    if ($older.Count -eq 0) {
        return [pscustomobject]@{ Path = $canonical; State = 'none'; Copied = @(); Detail = '' }
    }
    for ($i = 0; $i -lt $older.Count; $i++) {
        for ($j = $i + 1; $j -lt $older.Count; $j++) {
            $difference = Compare-ManifestProvenance $older[$i] $older[$j]
            if ($null -ne $difference) {
                return [pscustomobject]@{ Path = $canonical; State = 'conflict'; Copied = $older.ToArray(); Detail = $difference }
            }
        }
    }
    return [pscustomobject]@{ Path = $older[0]; State = 'legacy'; Copied = $older.ToArray(); Detail = '' }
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

function Stop-NativeProcessTree {
    # 强杀之后必须有收敛窗口：进程处于不可中断状态（坏盘、休眠的 USB 盘、僵死的网络共享、
    # 被挂起的驱动）时，裸 WaitForExit() 会把调用方一起挂死。
    # 返回 $false 表示 10 秒内没收回，调用方据此改判失败，而不是继续去读 ExitCode。
    param(
        [Diagnostics.Process]$Process,
        [int]$SettleMilliseconds = 10000,
        [string]$Context = 'native'
    )
    if ($null -eq $Process) { return $true }
    try { if ($Process.HasExited) { return $true } } catch { return $true }
    # 已退出时 Kill 会抛异常，先树后单进程两级兜底，都失败也不影响后面的收敛等待。
    try { $Process.Kill($true) } catch { try { $Process.Kill() } catch { } }
    try { return $Process.WaitForExit($SettleMilliseconds) } catch { return $false }
}

function Wait-ProcessExitBounded {
    # 所有等待都必须有天花板。超时后强杀进程树、再给 10 秒收敛窗口；
    # 仍收不回来就返回 $false，由调用方决定怎么记失败。
    # 这里要打日志，所以只有同时定义了 Write-Log 的引擎（视频、图片）调用它；
    # 音频走 Invoke-CapturedNative 的内部强杀 + 自己的 throw 口径。
    param([Diagnostics.Process]$Process, [int]$WaitMilliseconds, [string]$Context, [hashtable]$Data = $null)
    if ($Process.HasExited) { return $true }
    if ($Process.WaitForExit($WaitMilliseconds)) { return $true }
    $eventData = @{ context = $Context; waitMilliseconds = $WaitMilliseconds }
    if ($null -ne $Data) { foreach ($key in $Data.Keys) { $eventData[$key] = $Data[$key] } }
    Write-Log "进程 $WaitMilliseconds 毫秒内未退出，强制终止（$Context）" "WARN" "process-kill-timeout" $eventData
    try { $Process.Kill($true) } catch { try { $Process.Kill() } catch { } }
    if ($Process.WaitForExit(10000)) { return $true }
    Write-Log "强制终止后 10 秒仍未退出（$Context），放弃等待并交回调用方" "ERROR" "process-kill-unreaped" $eventData
    return $false
}

function Invoke-CapturedNative {
    <#
    .SYNOPSIS
        统一的"起进程 → 边跑边落盘 stderr → 超时/取消就杀树"执行器。
    .DESCRIPTION
        V3.29.8 起三个引擎共用这一份实现。以前各自 ReadToEndAsync，把全部标准错误堆在内存里
        等到进程退出：ffmpeg 被强杀时日志是空的，子进程握着继承来的句柄时管道永远读不到末尾。

        现在 stderr 用 CopyToAsync 直接写临时文件，进程退出后再读回给调用方做归因
        （文本内容与以前一致，-FirstErrorLines 之类的口径不变），但：
          - 运行期间不再把整条错误流攒在内存里，也不阻塞在 ReadToEndAsync 上；
          - 进程退出后等排空也有上限（DrainMilliseconds），等不到就用已落盘的部分；
          - 超时/取消的强杀与收敛窗口只有这一处实现。

        返回值：ExitCode / Output / OutputComplete（stdout 是否取全）/ Error / ErrorCapture（file|memory）/
        TimedOut / Cancelled / Killed / KilledSettled / KillReason（timeout|cancel）/ WaitedMilliseconds / Stage。
    #>
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [int]$TimeoutSeconds = 0,
        [switch]$PollCancel,
        [int]$PollMilliseconds = 250,
        [switch]$BelowNormal,
        [int]$DrainMilliseconds = 5000,
        [string]$Stage = 'native'
    )
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $FilePath
    foreach ($argument in $Arguments) { [void]$psi.ArgumentList.Add([string]$argument) }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    try { $psi.StandardOutputEncoding = [Text.Encoding]::UTF8 } catch { }
    try { $psi.StandardErrorEncoding = [Text.Encoding]::UTF8 } catch { }

    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $psi
    # 文件名带 .partial 并登记进队列的临时产物清单：引擎被强杀（F8 连按两次、掉电、崩溃）时
    # finally 走不到，队列收尾只会删"登记过且文件名含 .partial"的路径
    # （见 EngineRunner.CleanupRegisteredTemps），不登记就是 %TEMP% 里只增不减的垃圾。
    $stderrPath = [IO.Path]::Combine([IO.Path]::GetTempPath(), ("fbe-stderr-{0}-{1}.partial.tmp" -f $PID, [guid]::NewGuid().ToString('N')))
    Register-QueueTemp -Path $stderrPath
    # 手动跑（没有队列收拾）时顺手清一次一天前的同类残留；每个进程只扫一次，别让扫描进热路径。
    if (-not (Get-Variable -Name FbeStderrSwept -Scope Script -ErrorAction SilentlyContinue)) {
        try { Set-Variable -Name FbeStderrSwept -Scope Script -Value $true } catch { }
        try {
            $staleBefore = [DateTime]::UtcNow.AddHours(-24)
            $staleDir = [IO.Path]::GetDirectoryName($stderrPath)
            foreach ($stale in @(Get-ChildItem -LiteralPath $staleDir -Filter 'fbe-stderr-*.partial.tmp' -File -ErrorAction SilentlyContinue)) {
                try {
                    if ($stale.LastWriteTimeUtc -lt $staleBefore -and $stale.FullName -ne $stderrPath) {
                        Remove-Item -LiteralPath $stale.FullName -Force -ErrorAction Stop
                    }
                } catch { }
            }
        } catch { }
    }
    $stderrStream = $null
    $copyTask = $null
    $stdoutTask = $null
    $stderrTask = $null
    # 临时文件只是"边跑边落盘"的载体，不是任务成败的前提：受管环境里 %TEMP% 常被拒写
    # （fbe-queue 自带探针会直接报 UnauthorizedAccessException，队列也因此退化到程序目录）。
    # 打不开就退回 ReadToEndAsync 全量缓存（V3.29.8 之前的行为），绝不让整批文件跟着失败。
    $capture = 'file'
    $timedOut = $false
    $cancelled = $false
    $killed = $false
    $settled = $true
    try {
        if (-not $process.Start()) { throw "无法启动进程：$FilePath" }
        if ($BelowNormal) { try { $process.PriorityClass = [Diagnostics.ProcessPriorityClass]::BelowNormal } catch { } }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        try {
            $stderrStream = [IO.File]::Open($stderrPath, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite)
            $copyTask = $process.StandardError.BaseStream.CopyToAsync($stderrStream)
        } catch {
            if ($null -ne $stderrStream) { try { $stderrStream.Dispose() } catch { } ; $stderrStream = $null }
            $capture = 'memory'
            $stderrTask = $process.StandardError.ReadToEndAsync()
        }

        $watch = [Diagnostics.Stopwatch]::StartNew()
        while (-not $process.HasExited) {
            if ($PollCancel -and (Test-QueueCancelled)) { $cancelled = $true; break }
            # 用内核事件等一个"不超过轮询间隔"的切片，而不是傻睡：进程 10 毫秒就退出时
            # 不该再等满 250 毫秒（图片批次每文件 3~5 次调用，攒起来是好几分钟）。
            $remaining = if ($TimeoutSeconds -gt 0) { $TimeoutSeconds * 1000 - $watch.Elapsed.TotalMilliseconds } else { $PollMilliseconds }
            $slice = [int][Math]::Min($PollMilliseconds, [Math]::Max(0, $remaining))
            if ($slice -le 0) { $timedOut = $true; break }
            if ($process.WaitForExit($slice)) { break }
            if ($TimeoutSeconds -gt 0 -and $watch.Elapsed.TotalSeconds -ge $TimeoutSeconds) { $timedOut = $true; break }
        }
        $waitedMilliseconds = [int]$watch.Elapsed.TotalMilliseconds
        $killReason = $null
        if ($cancelled -or $timedOut) {
            $killed = $true
            $killReason = if ($cancelled) { 'cancel' } else { 'timeout' }
            $settled = Stop-NativeProcessTree -Process $process -SettleMilliseconds 10000 -Context ("{0}-{1}" -f $Stage, $killReason)
        }
        if (-not $process.HasExited) {
            # 已经强杀过还收不回来：读 ExitCode 只会抛一个看不出原因的错误，按失败交回调用方。
            throw ("进程在强制终止后仍未退出：{0}（{1}-{2}），疑似驱动/内核态阻塞" -f $FilePath, $Stage, $killReason)
        }

        # 排空也要有上限：子进程可能继承了句柄，管道迟迟不到末尾时不能把收尾一起挂住。
        # 超时就带着已落盘的内容返回——这正是"边跑边写日志"的意义。
        # 两个流并行等同一个预算，而不是各等一份（串行时病态路径单次要 5+5 秒）。
        $drainTasks = @()
        if ($null -ne $copyTask) { $drainTasks += $copyTask }
        if ($null -ne $stdoutTask) { $drainTasks += $stdoutTask }
        if ($null -ne $stderrTask) { $drainTasks += $stderrTask }
        if ($drainTasks.Count -gt 0) {
            try { [void][Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]$drainTasks, [int]$DrainMilliseconds) } catch { }
        }

        $stdout = ""
        $outputComplete = ($null -eq $stdoutTask)
        if ($null -ne $stdoutTask) {
            $outputComplete = [bool]$stdoutTask.IsCompleted -and (-not $stdoutTask.IsFaulted)
            if ($outputComplete) { try { $stdout = [string]$stdoutTask.GetAwaiter().GetResult() } catch { $outputComplete = $false; $stdout = "" } }
        }

        if ($null -ne $stderrStream) { try { $stderrStream.Dispose() } catch { } ; $stderrStream = $null }

        $stderr = ""
        if ($capture -eq 'file') {
            try {
                if (Test-Path -LiteralPath $stderrPath) { $stderr = [IO.File]::ReadAllText($stderrPath, [Text.Encoding]::UTF8) }
            } catch { }
        } elseif ($null -ne $stderrTask) {
            if ($stderrTask.IsCompleted -and -not $stderrTask.IsFaulted) { try { $stderr = [string]$stderrTask.GetAwaiter().GetResult() } catch { } }
        }

        $exitCode = -1
        try { $exitCode = [int]$process.ExitCode } catch { }
        return [pscustomobject]@{
            ExitCode = $exitCode
            Output = $stdout
            OutputComplete = $outputComplete
            Error = $stderr
            ErrorCapture = $capture
            TimedOut = $timedOut
            Cancelled = $cancelled
            Killed = $killed
            KilledSettled = $settled
            KillReason = $killReason
            WaitedMilliseconds = $waitedMilliseconds
            Stage = $Stage
            TimeoutSeconds = $TimeoutSeconds
        }
    } finally {
        if ($null -ne $stderrStream) { try { $stderrStream.Dispose() } catch { } }
        try { if (Test-Path -LiteralPath $stderrPath) { Remove-Item -LiteralPath $stderrPath -Force } } catch { }
        $process.Dispose()
    }
}

function Publish-FileAtomically {
    # 把已经验证过的临时产物发布到目标路径（V3.29.19：视频与音频共用这一份实现）。
    #
    # 目标不存在：直接移动（同目录临时文件 → 目标，同一卷，原子）。
    # 目标存在且允许覆盖：优先 [IO.File]::Replace —— 任意时刻目标都是完整文件。
    # 但 ReplaceFile 并非到处可用：exFAT/部分 SMB 共享、跨卷替换会直接拒绝，
    # 而输出到这类卷是预期用法（V3.29.123 实测：Windows 11 上 FAT32 卷的 Replace 实际会成功，
    # 不能假设"FAT 一律拒绝"；真实回退由 Test-Publish-RealVolume 的跨卷 → FAT 用例验证）。
    # Replace 不可用时回退到"旧文件先改名备份 → 移动新文件"：
    #   - 移动失败：删掉半截目标、把备份移回去（宁可留旧文件，也不让目录里什么都没有）；
    #   - 回滚也失败：保留备份路径并通过事件说清楚，绝不静默丢文件。
    # 事件回调（-OnEvent）拿到 (事件名, 级别, 一句话, 附加字段)，视频接 Write-Log、音频接 Write-Event。
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Destination,
        [switch]$Overwrite,
        [string]$BackupSuffix = '.fbe-bak-',
        [scriptblock]$OnEvent,
        # 测试缝：跳过 File.Replace 直接走回退路径（真实的 exFAT/SMB 环境没法在单测里造出来）。
        # 引擎永远不传这个开关。
        [switch]$ForceFallback
    )
    $emit = {
        param([string]$Name, [string]$Level, [string]$Message, [hashtable]$Data)
        if ($null -ne $OnEvent) { & $OnEvent $Name $Level $Message $Data }
    }

    if (-not (Test-Path -LiteralPath $Source -PathType Leaf)) { throw "要发布的临时文件不存在：$Source" }

    # V3.29.24：上一次回退发布若死在"旧文件已改名、新文件还没就位"这两步之间（掉电、强杀、
    # 蓝屏），目标会不存在而 .fbe-bak-* 备份还在原地，对用户表现为"文件凭空消失"，
    # 下一次续跑又会把它当缺失重压。这里先把最新的备份移回目标，再按正常流程发布。
    if (-not (Test-Path -LiteralPath $Destination)) {
        # 每次发布都多一次目录枚举，用 .NET 的 GetFiles（比 Get-ChildItem 轻）而不是管线。
        $backupPattern = [IO.Path]::GetFileName($Destination) + $BackupSuffix + '*'
        $backupDir = [IO.Path]::GetDirectoryName($Destination)
        if (-not [string]::IsNullOrEmpty($backupDir) -and (Test-Path -LiteralPath $backupDir -PathType Container)) {
            $orphanPath = $null
            $orphanTime = [DateTime]::MinValue
            foreach ($candidate in [IO.Directory]::GetFiles($backupDir, $backupPattern)) {
                $stamp = [IO.File]::GetLastWriteTimeUtc($candidate)
                if ($stamp -gt $orphanTime) { $orphanTime = $stamp; $orphanPath = $candidate }
            }
            if ($null -ne $orphanPath) {
                [IO.File]::Move($orphanPath, $Destination)
                & $emit 'publish-backup-recovered' 'WARN' `
                    ("发现上次发布遗留的旧文件备份，已移回目标再继续：{0}" -f $Destination) `
                    @{ output = $Destination; backup = $orphanPath }
            }
        }
    }

    # V3.29.48：两端是否同卷，两条路径都要用——同卷 Move 是一次改名；跨卷 Move 是"复制 + 删源"，
    # 中途掉电会留下半截目标，而调用方以为已经原子发布完成（FAT32 U 盘实测确认了这一点）。
    $sourceRoot = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Source))
    $destRoot = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Destination))
    $sameVolume = [string]::Equals($sourceRoot, $destRoot, [StringComparison]::OrdinalIgnoreCase)

    if (-not (Test-Path -LiteralPath $Destination)) {
        if ($sameVolume) {
            [IO.File]::Move($Source, $Destination)
        } else {
            # 新文件也先落到目标卷的临时名再改名：目标一旦出现就是完整的，不会暴露半截文件。
            $stageNew = Join-Path ([IO.Path]::GetDirectoryName($Destination)) `
                ('.fbe-stage-' + [guid]::NewGuid().ToString('N') + [IO.Path]::GetExtension($Destination))
            try {
                [IO.File]::Copy($Source, $stageNew, $true)
                [IO.File]::Move($stageNew, $Destination)
            } catch {
                if ([IO.File]::Exists($stageNew)) { try { [IO.File]::Delete($stageNew) } catch { } }
                throw
            }
            try { [IO.File]::Delete($Source) } catch { }
        }
        return [pscustomobject]@{ Fallback = (-not $sameVolume); BackupPath = '' }
    }
    if (-not $Overwrite) { throw "目标文件已存在：$Destination" }

    $replaceException = $null
    if (-not $ForceFallback) {
        try {
            # 第三个参数必须是真正的 null：PowerShell 会把 $null 绑成空字符串，Replace 直接报 "path is empty"。
            [IO.File]::Replace($Source, $Destination, [NullString]::Value)
            return [pscustomobject]@{ Fallback = $false; BackupPath = '' }
        } catch [System.PlatformNotSupportedException], [System.IO.IOException], [System.UnauthorizedAccessException] {
            $replaceException = $_.Exception
        }
    } else {
        $replaceException = [System.PlatformNotSupportedException]::new('ForceFallback：跳过 File.Replace（测试缝）')
    }

    & $emit 'publish-replace-fallback' 'WARN' `
        ("原子替换不可用（{0}），改用带备份的覆盖式移动：{1}" -f $replaceException.GetType().Name, $Destination) `
        @{ output = $Destination; error = $replaceException.Message }

    # V3.29.24：先试"覆盖式移动"——同卷（含 exFAT/FAT32 移动硬盘与多数 SMB 共享）上它就是一次
    # 改名，目标不会出现"不存在"的窗口，以前的备份舞步只在跨卷时才真正必要。
    # V3.29.48（FAT32 U 盘实测）：Move(src,dst,true) 返回成功不代表它是同卷改名——两端不同卷时
    # Win32 内部是"复制 + 删源"，中途掉电会留下半截目标，而调用方以为已经原子发布完成。
    # 所以先明确判断两端根路径：跨卷就先把源复制到目标目录里的临时名（此时同卷），再改名；
    # 复制失败则删临时文件、按失败继续走备份舞步（源还在，最坏也是维持旧文件）。
    $stagedPath = ''
    $published = $false
    if ($sameVolume) {
        try {
            [IO.File]::Move($Source, $Destination, $true)
            $published = $true
        } catch {
            $overwriteException = $_.Exception
        }
    } else {
        try {
            $stagedPath = Join-Path ([IO.Path]::GetDirectoryName($Destination)) `
                ('.fbe-stage-' + [guid]::NewGuid().ToString('N') + [IO.Path]::GetExtension($Destination))
            [IO.File]::Copy($Source, $stagedPath, $true)
            [IO.File]::Move($stagedPath, $Destination, $true)
            $published = $true
        } catch {
            $overwriteException = $_.Exception
            if (-not [string]::IsNullOrEmpty($stagedPath) -and [IO.File]::Exists($stagedPath)) {
                try { [IO.File]::Delete($stagedPath) } catch { }
            }
        }
    }
    if ($published) {
        if (-not $sameVolume) {
            # 源已经落到目标卷，删源只是清理；删不掉不算失败，调用方随后还会清自己的临时文件。
            try { [IO.File]::Delete($Source) } catch { }
        }
        return [pscustomobject]@{ Fallback = $true; BackupPath = '' }
    }
    & $emit 'publish-backup-dance' 'WARN' `
        ("覆盖式移动不可用（{0}），改用带备份的移动：{1}" -f $overwriteException.GetType().Name, $Destination) `
        @{ output = $Destination; error = $overwriteException.Message }

    $backup = $Destination + $BackupSuffix + (Get-Date -Format 'yyyyMMdd-HHmmss-fff')
    [IO.File]::Move($Destination, $backup)
    try {
        [IO.File]::Move($Source, $Destination)
    } catch {
        $moveException = $_.Exception
        try { if (Test-Path -LiteralPath $Destination) { [IO.File]::Delete($Destination) } } catch { }
        try {
            [IO.File]::Move($backup, $Destination)
            & $emit 'publish-rollback' 'ERROR' ("覆盖式发布失败，已回滚旧文件：{0}" -f $Destination) `
                @{ output = $Destination; backup = $backup; error = $moveException.Message }
        } catch {
            & $emit 'publish-rollback-failed' 'ERROR' `
                ("覆盖式发布失败且回滚失败，旧文件仍在 {0}" -f $backup) `
                @{ output = $Destination; backup = $backup; error = $moveException.Message; rollbackError = $_.Exception.Message }
        }
        throw
    }
    try { [IO.File]::Delete($backup) }
    catch { & $emit 'publish-backup-orphan' 'WARN' ("旧文件备份未能删除（不影响本次产物）：{0}" -f $backup) @{ backup = $backup } }
    return [pscustomobject]@{ Fallback = $true; BackupPath = '' }
}

# ---------------------------------------------------------------------------
# 清单事务（V3.29.121）：发布前把旧清单挪进备份区，发布成功再清、失败按"旧产物是否还在"恢复。
# ---------------------------------------------------------------------------
# 为什么不是"发布前直接删旧清单"：删掉之后如果发布（含回退、回滚）失败，旧产物往往还完整留在原地，
# 但它对应的清单已经没了——下次续跑会把这份产物当成"无来源清单的文件"，只能人工处理，按指纹复用
# 直接失效。反过来也不能"发布失败就恢复"：目标位置可能已经被别的实例/程序换成了新文件，把旧清单
# 放回去等于用它给一份陌生产物背书。所以判据只有一个——目标里还是不是发布前那个文件（大小 + 修改时间）。
$script:ManifestBackupSuffix = '.fbe-mbak-'

function Backup-ManifestBeforePublish {
    # 把"即将被替换的旧清单"挪到同目录的备份名（同卷改名，原子）。返回一份事务对象：
    # 发布成功后交给 Complete-ManifestPublish 清理，失败后交给 Restore-ManifestBackup 判定恢复。
    # 目标文件的指纹一并记下，恢复与否全看"目标里还是不是原来那个文件"。
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()][string[]]$Paths = @(),
        [Parameter(Mandatory)][string]$Destination,
        [scriptblock]$OnEvent
    )
    $emit = {
        param([string]$Name, [string]$Level, [string]$Message, [hashtable]$Data)
        if ($null -ne $OnEvent) { & $OnEvent $Name $Level $Message $Data }
    }

    $existed = [IO.File]::Exists($Destination)
    $length = 0L
    $ticks = 0L
    if ($existed) {
        $info = [IO.FileInfo]::new($Destination)
        $length = $info.Length
        $ticks = $info.LastWriteTimeUtc.Ticks
    }

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
    $entries = New-Object 'System.Collections.Generic.List[object]'
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    try {
        foreach ($candidate in @($Paths)) {
            if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
            $full = [IO.Path]::GetFullPath($candidate)
            if (-not $seen.Add($full)) { continue }
            if (-not [IO.File]::Exists($full)) { continue }
            $backup = $full + $script:ManifestBackupSuffix + $stamp
            [IO.File]::Move($full, $backup)
            $entries.Add([pscustomobject]@{ Original = $full; Backup = $backup })
        }
    } catch {
        # 挪第二份时失败：把已经挪走的那几份放回去，别让一半清单停在备份名上。
        $moveError = $_.Exception.Message
        foreach ($entry in $entries) {
            try { [IO.File]::Move($entry.Backup, $entry.Original) }
            catch {
                & $emit 'manifest-backup-rollback-failed' 'ERROR' `
                    ("旧清单挪进备份后无法移回原位：{0}" -f $entry.Backup) `
                    @{ original = $entry.Original; backup = $entry.Backup; error = $_.Exception.Message }
            }
        }
        throw ("旧清单挪进事务备份失败（{0}）：{1}" -f $Destination, $moveError)
    }

    return [pscustomobject]@{
        Destination              = [IO.Path]::GetFullPath($Destination)
        DestinationExisted       = $existed
        DestinationLength        = $length
        DestinationWriteUtcTicks = $ticks
        Entries                  = $entries.ToArray()
    }
}

function Complete-ManifestPublish {
    # 新产物已经就位（发布返回成功）：旧清单的备份可以清了。此刻起"产物没有清单"是预期状态
    # （新清单随后才写），中途被打断只会退化成 untracked 可重压，不会让旧清单给新产物背书。
    # 返回没删掉的备份路径，调用方只用来记日志。
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Transaction, [scriptblock]$OnEvent)
    $emit = {
        param([string]$Name, [string]$Level, [string]$Message, [hashtable]$Data)
        if ($null -ne $OnEvent) { & $OnEvent $Name $Level $Message $Data }
    }

    $kept = New-Object 'System.Collections.Generic.List[string]'
    foreach ($entry in @($Transaction.Entries)) {
        try {
            if ([IO.File]::Exists($entry.Backup)) { [IO.File]::Delete($entry.Backup) }
        } catch {
            $kept.Add($entry.Backup)
            & $emit 'manifest-backup-orphan' 'WARN' `
                ("旧清单备份未能删除（不影响本次产物）：{0}" -f $entry.Backup) @{ backup = $entry.Backup }
        }
    }
    return $kept.ToArray()
}

function Restore-ManifestBackup {
    # 发布失败后的清单处置：只有当目标位置还是发布前那个文件（大小 + 修改时间都对得上）才把旧清单放回去。
    # 目标不存在（回滚也失败、旧文件只剩备份）或已经换成别的文件（另一个实例抢先发布）都不放——
    # 旧清单对不上它们，放回去就是拿它给别的产物背书。返回 restored / kept / none。
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Transaction, [scriptblock]$OnEvent)
    $emit = {
        param([string]$Name, [string]$Level, [string]$Message, [hashtable]$Data)
        if ($null -ne $OnEvent) { & $OnEvent $Name $Level $Message $Data }
    }

    $entries = @($Transaction.Entries)
    if ($entries.Count -eq 0) { return 'none' }

    $sameArtifact = $false
    if ($Transaction.DestinationExisted -and [IO.File]::Exists($Transaction.Destination)) {
        $info = [IO.FileInfo]::new($Transaction.Destination)
        $sameArtifact = ($info.Length -eq [long]$Transaction.DestinationLength) -and
                        ($info.LastWriteTimeUtc.Ticks -eq [long]$Transaction.DestinationWriteUtcTicks)
    }
    if (-not $sameArtifact) {
        foreach ($entry in $entries) {
            & $emit 'manifest-backup-kept' 'WARN' `
                ("发布失败，目标已不是发布前的产物，旧清单留在备份里未恢复：{0}" -f $entry.Backup) `
                @{ original = $entry.Original; backup = $entry.Backup }
        }
        return 'kept'
    }

    $restored = 0
    foreach ($entry in $entries) {
        try {
            [IO.File]::Move($entry.Backup, $entry.Original)
            $restored++
        } catch {
            & $emit 'manifest-restore-failed' 'ERROR' `
                ("旧清单未能移回原位（仍在 {0}）：{1}" -f $entry.Backup, $_.Exception.Message) `
                @{ original = $entry.Original; backup = $entry.Backup }
        }
    }
    if ($restored -gt 0) {
        & $emit 'manifest-restored' 'WARN' `
            ("发布失败，已把 {0} 份旧清单放回原位（产物仍是旧文件）" -f $restored) @{ restored = $restored }
    }
    return $(if ($restored -eq $entries.Count) { 'restored' } else { 'kept' })
}
