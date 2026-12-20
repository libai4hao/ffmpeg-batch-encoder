#Requires -Version 7.0
# 图片引擎 内部模块：ImageOutput.ps1（V3.29.125 Phase 1，自 Compress-Image.ps1 按职责拆出）。
# 由 Compress-Image.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Get-ImageTargetFormat([string]$SourceFormat, [string]$Requested) {
    if ($Requested -ne "Source") { return $Requested }
    # TIFF/BMP 没有对应的输出档（不做 tiffsave/bmpsave，何况 BMP 也不适合当归档格式）：
    # 默认落到 PNG，无损；要别的格式就显式给 -TargetFormat JPEG/PNG/WebP。
    if ($SourceFormat -in @("TIFF","BMP")) { return "PNG" }
    # AVIF 是有损源且没有可用的无损写端：默认落 JPEG（体量可控），
    # 想保住解码后的像素就显式 -TargetFormat PNG（会显著变大，报表记 LargerThanSource）。
    if ($SourceFormat -eq "AVIF") { return "JPEG" }
    return $SourceFormat
}

function Get-OutputExtension([string]$ImageFormat) {
    switch ($ImageFormat) {
        "JPEG" { return ".jpg" }
        "PNG" { return ".png" }
        "WebP" { return ".webp" }
        default { return "" }
    }
}

function Get-ImageOutputTarget([object]$Item) {
    $base = [IO.Path]::GetFileNameWithoutExtension($Item.File.Name)
    $extension = Get-OutputExtension $Item.TargetFormat
    if ($OutputMode -eq "source") {
        # 源目录模式：产物落在源文件父目录，命名 <base>.optimized.<target-ext>，
        # 与视频引擎的 <base>.hevc.mp4 同一思路（PRD §5.2 命名表）。
        $destDir = Split-Path -Parent $Item.File.FullName
        $dest = Join-Path $destDir ($base + ".optimized" + $extension)
    } else {
        $relativeDir = Split-Path -Parent $Item.RelativePath
        $destDir = if ([string]::IsNullOrWhiteSpace($relativeDir)) {
            Join-Path $script:OutputRoot $Item.Label
        } else {
            Join-Path (Join-Path $script:OutputRoot $Item.Label) $relativeDir
        }
        $dest = Join-Path $destDir ($base + $extension)
    }
    return [pscustomobject]@{
        Base = $base
        DestDir = $destDir
        Dest = $dest
        Partial = ($dest + ".partial" + $extension)
        TempPrefix = ($dest + ".partial")
    }
}

function Assert-NoOutputCollision([object[]]$Items) {
    $seen = [System.Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
    $collisions = New-Object System.Collections.Generic.List[object]
    foreach ($item in $Items) {
        if ($null -eq $item) { continue }
        $target = Get-ImageOutputTarget $item
        $key = [IO.Path]::GetFullPath($target.Dest)
        $first = $null
        if ($seen.TryGetValue($key, [ref]$first)) {
            $collisions.Add([pscustomobject]@{ Output = $target.Dest; First = $first.File.FullName; Second = $item.File.FullName })
        } else {
            $seen[$key] = $item
        }
    }
    if ($collisions.Count -eq 0) { return }
    foreach ($collision in $collisions) {
        Write-Log "输出路径冲突：$($collision.First) 与 $($collision.Second) 都会写到 $($collision.Output)" "ERROR" "output-path-collision" @{ output=$collision.Output; firstSource=$collision.First; secondSource=$collision.Second }
    }
    $details = ($collisions | Select-Object -First 10 | ForEach-Object { "$($_.First) / $($_.Second) -> $($_.Output)" }) -join "；"
    throw "发现 $($collisions.Count) 组输出路径冲突，批次在任何编码前终止（不自动改名，-Overwrite 也不放行）：$details"
}

function Remove-TempArtifacts([object]$Item, [object]$Target) {
    foreach ($candidate in @($Target.Partial)) {
        if (Test-Path -LiteralPath $candidate) { Remove-Item -LiteralPath $candidate -Force -ErrorAction SilentlyContinue }
    }
    $prefix = $Target.TempPrefix
    $directory = Split-Path -Parent $prefix
    $leaf = Split-Path -Leaf $prefix
    if (Test-Path -LiteralPath $directory) {
        Get-ChildItem -LiteralPath $directory -File -Filter ($leaf + "*.v") -ErrorAction SilentlyContinue |
            ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
    }
}

