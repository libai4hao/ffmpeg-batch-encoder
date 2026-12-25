#Requires -Version 7.0
# 图片引擎 内部模块：ImagePolicy.ps1（V3.29.125 Phase 1，自 Compress-Image.ps1 按职责拆出）。
# 由 Compress-Image.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Get-SaveArguments([string]$ImageFormat, [string]$InputPathForSave, [string]$OutputPathForSave, [string]$BandFormat = "") {
    $profileNode = Get-ObjectField $script:ActiveProfile $ImageFormat.ToLowerInvariant() $null
    if ($null -eq $profileNode) { throw "image-profiles.json 的 '$Profile' 缺少 '$($ImageFormat.ToLowerInvariant())' 节点。" }
    $arguments = New-Object System.Collections.Generic.List[string]
    switch ($ImageFormat) {
        "JPEG" {
            $arguments.Add("jpegsave")
            $arguments.Add($InputPathForSave)
            $arguments.Add($OutputPathForSave)
            $quality = if ($Quality -gt 0) { $Quality } else { [int](Get-ObjectField $profileNode "Q" 85) }
            $arguments.Add("--Q"); $arguments.Add([string]$quality)
        }
        "PNG" {
            $arguments.Add("pngsave")
            $arguments.Add($InputPathForSave)
            $arguments.Add($OutputPathForSave)
            $compression = [int](Get-ObjectField $profileNode "compression" 6)
            $arguments.Add("--compression"); $arguments.Add([string]$compression)
            # pngsave 默认按 8-bit 写；16-bit 源必须显式 bitdepth=16 才保留 ushort（libvips 8.18 实测）。
            if ($BandFormat -in @("short", "ushort")) {
                $arguments.Add("--bitdepth"); $arguments.Add("16")
            }
        }
        "WebP" {
            $arguments.Add("webpsave")
            $arguments.Add($InputPathForSave)
            $arguments.Add($OutputPathForSave)
            $lossless = [bool](Get-ObjectField $profileNode "lossless" $false)
            if ($lossless) {
                $arguments.Add("--lossless")
            } else {
                $quality = if ($Quality -gt 0) { $Quality } else { [int](Get-ObjectField $profileNode "Q" 82) }
                $arguments.Add("--Q"); $arguments.Add([string]$quality)
            }
            $arguments.Add("--effort"); $arguments.Add([string][int](Get-ObjectField $profileNode "effort" 4))
            if ([bool](Get-ObjectField $profileNode "exact" $false)) { $arguments.Add("--exact") }
        }
        default { throw "不支持的目标格式：$ImageFormat" }
    }
    # keep 必须显式：默认值属于实现细节，升级后可能变，而"默认变 none"会静默删掉用户的 ICC。
    $arguments.Add("--keep"); $arguments.Add("all")
    return $arguments.ToArray()
}

function Get-JpegPassthrough([string]$ImageFormat) {
    if ($ImageFormat -ne "JPEG") { return $false }
    return [bool](Get-ObjectField (Get-ObjectField $script:ActiveProfile "jpeg" $null) "passthrough" $false)
}

