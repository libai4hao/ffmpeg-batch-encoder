#Requires -Version 7.0
# 图片引擎 内部模块：ImageMutex.ps1（V3.29.125 Phase 1，自 Compress-Image.ps1 按职责拆出）。
# 由 Compress-Image.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Release-OutputMutex {
    # 幂等释放：只在真正持有锁时 Release，Dispose 之后把状态清掉，重复调用是空操作。
    # 放在批次主体的 finally 里调用，任何出口（空输入、-WhatIf、预检抛错、Ctrl+C）都会走到。
    if ($script:MutexAcquired -and $null -ne $script:Mutex) {
        try { [void]$script:Mutex.ReleaseMutex() } catch {}
    }
    if ($null -ne $script:Mutex) {
        try { $script:Mutex.Dispose() } catch {}
        $script:Mutex = $null
    }
    # source 模式的按输入根锁：只释放确实拿到的那些（没拿到时 WaitOne 失败、不持有）。
    foreach ($entry in $script:ExtraMutexes) {
        try { [void]$entry.Mutex.ReleaseMutex() } catch {}
        try { $entry.Mutex.Dispose() } catch {}
    }
    $script:ExtraMutexes.Clear()
    $script:MutexAcquired = $false
}

function Get-SourceRootMutexSuffix([string]$Path) {
    # 路径先规范化（大小写 + 尾分隔符），否则 D:\a 与 D:\a\ 会得到两把不同的锁，
    # 两个实例就能同时进同一个源树。哈希沿用输出根互斥量的同一套（Get-StringSha256，SHA-256 取前 32 位）。
    $normalized = [IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
    return (Get-StringSha256 $normalized.ToLowerInvariant()).Substring(0, 32)
}

function Initialize-SourceRootMutexes {
    # V3.29.28：source 模式以前完全不抢锁，两个实例跑同一源树会互相覆盖产物与清单。
    # 现在按"每个输入根一把锁"：重叠根（D:\a 与 D:\a\sub）必然在 D:\a 这把锁上撞车，
    # 正是要拦的情况。降级规则与输出根互斥量一致，但要注意方向：
    #   - 创建 Global 对象本身失败（无权限/命名空间不可用）→ 退到 Local；
    #   - Global 创建成功但 WaitOne 拿不到 → 确实有别的实例，直接判占用，**不许**退到 Local 蒙混。
    # 返回 $true 表示全部拿到；拿不到时把撞车的源根写进 $script:MutexName 便于日志。
    foreach ($spec in $script:InputSpecs) {
        $suffix = Get-SourceRootMutexSuffix $spec.Path
        $owned = $null
        $blocked = $false
        foreach ($scope in @("Global", "Local")) {
            $candidate = "{0}\ffmpeg-batch-encoder-image-src-{1}" -f $scope, $suffix
            $mutex = $null
            try {
                $mutex = New-Object Threading.Mutex($false, $candidate)
            } catch {
                # 只有"创建/打开不了"才降级；有了对象就拿到的结论说话。
                continue
            }
            $got = $false
            try {
                if ($mutex.WaitOne(0)) { $got = $true }
            } catch [System.Threading.AbandonedMutexException] {
                # 上一个实例被强杀：所有权已经交给我们（与输出根互斥量同一处理）。
                $got = $true
                Write-Log "源根互斥量处于 abandoned 状态，已接管继续：$($spec.Path)" "WARN" "mutex-abandoned-adopted" @{ mutex = $candidate; sourceRoot = $spec.Path }
            }
            if ($got) {
                $owned = [pscustomobject]@{ Mutex = $mutex; Name = $candidate }
                break
            }
            try { $mutex.Dispose() } catch {}
            $blocked = $true
            break
        }
        if ($null -eq $owned) {
            $script:MutexName = "source-root:$($spec.Path)"
            if (-not $blocked) {
                Write-Log "拿不到源根互斥量对象（Global 与 Local 都建不出来），按占用处理：$($spec.Path)" "WARN" "mutex-unavailable" @{ sourceRoot = $spec.Path }
            }
            return $false
        }
        $script:ExtraMutexes.Add($owned)
    }
    return $true
}

