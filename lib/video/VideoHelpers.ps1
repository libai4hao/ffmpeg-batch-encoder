#Requires -Version 7.0
# 视频引擎内部模块：VideoHelpers.ps1（V3.29.124 Phase 1，自 Compress-Video.ps1 按职责拆出）。
# 由 Compress-Video.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Get-SafeSum {
    param(
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]]$Items,
        [Parameter(Mandatory=$true)]
        [string]$Property
    )
    # Measure-Object -Sum does not expose Sum consistently for an empty pipeline under
    # StrictMode Latest. Explicit aggregation keeps empty/all-skipped batches valid.
    [double]$sum = 0.0
    foreach ($item in $Items) {
        if ($null -eq $item) { continue }
        $value = Get-ObjectField $item $Property $null
        if ($null -eq $value -or [string]::IsNullOrWhiteSpace([string]$value)) { continue }
        $number = 0.0
        if ([double]::TryParse([string]$value, [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$number)) {
            $sum += $number
        }
    }
    return $sum
}

function Get-VerifiedSavings([double]$SourceBytes, [double]$OutputBytes) {
    # Both literals must be double (0.0, not 0). PowerShell binds [math]::Max(0, <double>) to the
    # Int32 overload, so once a batch's verified savings exceed 2 GiB - measured at 2,928,952,063
    # bytes on a 3.4 GB -> 606 MB file - the summary line throws "Value was either too large or too
    # small for an Int32" *after* every file has already been encoded and published. A double
    # literal keeps the double overload, and a batch that grew still clamps to 0.
    return [math]::Max([double]0.0, $SourceBytes - $OutputBytes)
}

function Format-ByteSize([double]$Bytes) {
    if ($Bytes -lt 0) { return "-$((Format-ByteSize ([math]::Abs($Bytes))))" }
    if ($Bytes -ge 1TB) { return ("{0:N2} TB" -f ($Bytes / 1TB)) }
    if ($Bytes -ge 1GB) { return ("{0:N2} GB" -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ("{0:N2} MB" -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ("{0:N2} KB" -f ($Bytes / 1KB)) }
    return ("{0:N0} B" -f $Bytes)
}

function Convert-ToInvariantDouble($Value, [double]$Default = 0.0) {
    if ($null -eq $Value) { return $Default }
    $parsed = 0.0
    if ([double]::TryParse([string]$Value, [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)) { return $parsed }
    return $Default
}

function Get-ResolutionClass([int]$Width, [int]$Height) {
    # Use both long and short edges so anamorphic 1440x1080 is not mislabeled as 720p.
    $longEdge = [math]::Max($Width, $Height)
    $shortEdge = [math]::Min($Width, $Height)
    if ($longEdge -ge 3840 -or $shortEdge -ge 2160) { return "UHD_4K_PLUS_CLASS" }
    if ($longEdge -ge 2560 -or $shortEdge -ge 1440) { return "QHD_1440P_CLASS" }
    if ($longEdge -ge 1920 -or $shortEdge -ge 1080) { return "FHD_1080P_CLASS" }
    if ($longEdge -ge 1280 -or $shortEdge -ge 720) { return "HD_720P_CLASS" }
    return "SD_BELOW_720P"
}

function Get-DisplayGeometry($VideoStream) {
    # Shared by the encode path and the late classification of skip rows (untracked/legacy/
    # invalid/locked outputs return before the source is probed). FFmpeg autorotates 90/270
    # degree sources, so coded axes are swapped and SAR inverted before display aspect is
    # computed; anamorphic 1440x1080 with SAR 4:3 is reported as a 1920x1080 display frame.
    $codedWidth = [int](Get-ObjectField $VideoStream "width" 0)
    $codedHeight = [int](Get-ObjectField $VideoStream "height" 0)
    $rotation = 0.0
    foreach ($sideData in @(Get-ObjectField $VideoStream "side_data_list" @())) {
        $sideRotation = Get-ObjectField $sideData "rotation"
        if ($null -ne $sideRotation) {
            [void][double]::TryParse([string]$sideRotation, [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$rotation)
        }
    }
    $rotateTag = Get-ObjectField (Get-ObjectField $VideoStream "tags") "rotate"
    if ($rotation -eq 0 -and $null -ne $rotateTag) {
        [void][double]::TryParse([string]$rotateTag, [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$rotation)
    }
    $rotationNorm = ([math]::Abs($rotation) % 360)
    $swapsAxes = ([math]::Abs($rotationNorm - 90) -lt 1) -or ([math]::Abs($rotationNorm - 270) -lt 1)
    $displayWidth = if ($swapsAxes) { $codedHeight } else { $codedWidth }
    $displayHeight = if ($swapsAxes) { $codedWidth } else { $codedHeight }
    $sar = 1.0
    $sampleAspectRatio = [string](Get-ObjectField $VideoStream "sample_aspect_ratio" "1:1")
    if ($sampleAspectRatio -match '^(\d+):(\d+)$') {
        $sarNum = [double]$Matches[1]; $sarDen = [double]$Matches[2]
        if ($sarDen -gt 0) { $sar = $sarNum / $sarDen }
    }
    $displaySar = if ($swapsAxes) { if ($sar -gt 0) { 1.0 / $sar } else { 1.0 } } else { $sar }
    $displayAspect = if ($displayHeight -gt 0) { ($displayWidth * $displaySar) / $displayHeight } else { 1.0 }
    if ($displayHeight -gt 0 -and $displayAspect -gt 0) {
        $displayWidth = [int][math]::Round($displayHeight * $displayAspect, [MidpointRounding]::AwayFromZero)
    }
    return [pscustomobject]@{
        Width = $codedWidth
        Height = $codedHeight
        Rotation = $rotation
        Sar = $sar
        DisplaySar = $displaySar
        DisplayWidth = $displayWidth
        DisplayHeight = $displayHeight
        DisplayAspect = $displayAspect
        ResolutionClass = (Get-ResolutionClass $displayWidth $displayHeight)
    }
}

function Convert-Fraction([string]$Value) {
    if ([string]::IsNullOrWhiteSpace($Value) -or $Value -eq "0/0") { return 0.0 }
    if ($Value -match '^([0-9.]+)/([0-9.]+)$') {
        $n = [double]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture)
        $d = [double]::Parse($Matches[2], [Globalization.CultureInfo]::InvariantCulture)
        if ($d -ne 0) { return ($n / $d) }
    }
    $v = 0.0
    [void][double]::TryParse($Value, [Globalization.NumberStyles]::Any, [Globalization.CultureInfo]::InvariantCulture, [ref]$v)
    return $v
}

function Is-UnderPath([string]$Path, [string]$Parent) {
    $p = Normalize-FullPath $Path
    $r = Normalize-FullPath $Parent
    $prefix = if ($r.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $r } else { $r + [IO.Path]::DirectorySeparatorChar }
    return $p.Equals($r, [StringComparison]::OrdinalIgnoreCase) -or
        $p.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
}

function Get-SizeMB([string]$Path) {
    if (Test-Path -LiteralPath $Path) { return [math]::Round((Get-Item -LiteralPath $Path).Length / 1MB, 2) }
    return 0.0
}

