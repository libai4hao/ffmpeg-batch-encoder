#Requires -Version 7.0
# 图片引擎 内部模块：ImageVerify.ps1（V3.29.125 Phase 1，自 Compress-Image.ps1 按职责拆出）。
# 由 Compress-Image.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Invoke-FullDecodeVerify([string]$Path, [string]$LogPath, [int]$TimeoutSeconds) {
    # Phase 0 实测：截断 JPEG 下 vips avg 的退出码仍是 0（只有 WARNING），
    # 必须加 --vips-fatal 才会以 0xC0000409 失败，所以判定只能写"≠0"。
    $result = Invoke-VipsNative @("--vips-fatal", "avg", $Path) $LogPath $TimeoutSeconds
    if ($result.TimedOut) { return [pscustomobject]@{ Ok = $false; Reason = "完整解码超时（$TimeoutSeconds 秒），已终止进程" } }
    if ($result.ExitCode -ne 0) {
        $detail = (($result.Error -split "`n" | Where-Object { $_ -match '\S' } | Select-Object -First 1) -join "").Trim()
        return [pscustomobject]@{ Ok = $false; Reason = "完整解码失败（exit=$($result.ExitCode)）：$detail" }
    }
    return [pscustomobject]@{ Ok = $true; Reason = "" }
}

