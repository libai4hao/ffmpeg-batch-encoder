#Requires -Version 7.0
# 图片引擎 内部模块：ImageReport.ps1（V3.29.125 Phase 1，自 Compress-Image.ps1 按职责拆出）。
# 由 Compress-Image.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function ConvertTo-CsvField([object]$Value) {
    $text = if ($null -eq $Value) { "" } else { [string]$Value }
    if ($text -match '[",\r\n]') { return '"' + $text.Replace('"', '""') + '"' }
    return $text
}

function Add-CsvRow([object]$Row) {
    if ([string]::IsNullOrWhiteSpace($script:CsvFile)) { return }
    $fields = @(
        $Row.RelativePath, $Row.Status, $Row.Reason, $Row.Profile, $Row.TargetFormat,
        $Row.SourceBytes, $Row.OutputBytes, $Row.ReductionPercent,
        $Row.SourceWidth, $Row.SourceHeight, $Row.OutputWidth, $Row.OutputHeight,
        $Row.HasAlpha, $Row.Orientation, $Row.ValidationLevel, $Row.LargerThanSource,
        $Row.ElapsedSeconds, $Row.SourceSha256, $Row.FingerprintMode, $Row.Source, $Row.Dest, $Row.Manifest, $Row.VipsLog, $Row.CompletedAt
    )
    $line = (($fields | ForEach-Object { ConvertTo-CsvField $_ }) -join ",") + "`r`n"
    try {
        [IO.File]::AppendAllText($script:CsvFile, $line, $script:CsvEncoding)
    } catch [System.IO.IOException], [System.UnauthorizedAccessException] {
        # 本轮 CSV 被 Excel 之类的程序独占打开时，不能中断整批：切到并列的 fallback 文件，
        # 新文件先写表头，事件里留下两个路径。
        $fallback = "$($script:CsvFile).fallback.csv"
        Write-Log "CSV 写入失败（可能被 Excel 独占打开），本批剩余行改写到 $fallback：$($_.Exception.Message)" "WARN" "csv-write-fallback" @{ csv = $script:CsvFile; fallback = $fallback }
        $script:CsvFile = $fallback
        if (-not (Test-Path -LiteralPath $fallback)) {
            [IO.File]::WriteAllText($fallback, $csvHeader + "`r`n", $script:CsvEncoding)
        }
        [IO.File]::AppendAllText($script:CsvFile, $line, $script:CsvEncoding)
    }
}

function New-Row([object]$Item, [string]$Status, [string]$Reason) {
    return [pscustomobject]@{
        Source = $Item.File.FullName
        RelativePath = $Item.RelativePath
        Status = $Status
        Reason = $Reason
        Dest = ""
        Manifest = ""
        VipsLog = ""
        Profile = $Profile
        SourceBytes = $Item.File.Length
        OutputBytes = 0
        ReductionPercent = 0.0
        SourceWidth = 0
        SourceHeight = 0
        OutputWidth = 0
        OutputHeight = 0
        HasAlpha = $false
        Orientation = 1
        SourceInterpretation = ""
        OutputInterpretation = ""
        ColorConversion = ""
        TargetFormat = ""
        SourceSha256 = ""
        FingerprintMode = $ResumeFingerprint
        ValidationLevel = "UNKNOWN"
        LargerThanSource = $false
        ElapsedSeconds = 0.0
        CompletedAt = ""
    }
}

function New-ProbeGateRow([object]$Item, [object]$Probe, [string]$Status, [string]$Reason, [string]$TargetFormat) {
    $row = New-Row $Item $Status $Reason
    $row.TargetFormat = $TargetFormat
    # 探测成功才有像素信息可记；读头失败时按 New-Row 的默认值（0/false/1）出行。
    if ($null -ne $Probe -and $Probe.Ok) {
        $row.SourceWidth = $Probe.Width
        $row.SourceHeight = $Probe.Height
        $row.HasAlpha = [bool]$Probe.HasAlpha
        $row.Orientation = [int]$Probe.Orientation
        $row.SourceInterpretation = [string]$Probe.Interpretation
    }
    return $row
}

function ConvertTo-UtcTicks([object]$Value) {
    # 清单里的时间读回来可能是字符串（原始形态），也可能是 DateTime——PowerShell 7.5 起
    # ConvertFrom-Json 会把 ISO 8601 串自动转成 DateTime，7.0-7.4 不会。两种都必须还原成 ticks
    # 再比较；直接用 [string] 去比 ISO 串会得到随区域设置变化的格式，永远不相等。
    if ($null -eq $Value) { return [long]-1 }
    # 清单把 lastWriteUtcTicks 写成 JSON 整数，PS 7.5+ 的 ConvertFrom-Json 读回成 Int64；
    # 直接当作 ticks 返回，否则下面 [string] 化后 TryParse 会失败、丢掉整条时间戳。
    if ($Value -is [long] -or $Value -is [int]) { return [long]$Value }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime().Ticks }
    $text = [string]$Value
    if ([string]::IsNullOrWhiteSpace($text)) { return [long]-1 }
    $parsed = [datetime]::MinValue
    if ([datetime]::TryParse($text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) {
        return $parsed.ToUniversalTime().Ticks
    }
    return [long]-1
}

