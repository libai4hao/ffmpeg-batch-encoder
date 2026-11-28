#Requires -Version 7.0

[CmdletBinding()]
param(
    [string]$Root = ".\_logs",
    [string]$Keyword = "",
    [string]$Source = "",
    [string]$Level = "",
    [string]$Status = "",
    [string]$Profile = "",
    [string]$ResolutionClass = "",
    [string]$RecordType = "",
    [datetime]$Since,
    [datetime]$Until,
    [ValidateRange(0,2147483647)][int]$Last = 100,
    [switch]$FailuresOnly,
    [switch]$IncludeFFmpegLogs,
    [string]$ExportCsv = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:StatusChoices = @(
    "SUCCESS","FAILED",
    "SKIPPED_EXISTS","SKIPPED_INVALID_EXISTING","SKIPPED_STALE_EXISTING","SKIPPED_UNTRACKED_EXISTING",
    "SKIPPED_HDR","SKIPPED_AMBIGUOUS_BT2020","SKIPPED_UNSUPPORTED_FORMAT","SKIPPED_AMF_10BIT",
    "SKIPPED_INTERLACED","SKIPPED_EXISTING_HEVC","SKIPPED_LOCKED",
    "SKIPPED_HDR_OR_10BIT"   # legacy status kept searchable for old logs
)
$script:ResolutionClassChoices = @("SD_BELOW_720P","HD_720P_CLASS","FHD_1080P_CLASS","QHD_1440P_CLASS","UHD_4K_PLUS_CLASS")
$script:NeedsActionStatuses = @("FAILED","SKIPPED_INVALID_EXISTING","SKIPPED_STALE_EXISTING","SKIPPED_UNTRACKED_EXISTING")

if ($Level -and @("INFO","WARN","ERROR","DEBUG") -notcontains $Level.ToUpperInvariant()) { throw "无效 Level：$Level；可选 INFO/WARN/ERROR/DEBUG" }
if ($Status -and $script:StatusChoices -notcontains $Status.ToUpperInvariant()) { throw "无效 Status：$Status；可选 $($script:StatusChoices -join '/')" }
if ($Profile -and @("live","movie","mmd") -notcontains $Profile.ToLowerInvariant()) { throw "无效 Profile：$Profile；可选 live/movie/mmd" }
if ($ResolutionClass -and $script:ResolutionClassChoices -notcontains $ResolutionClass.ToUpperInvariant()) { throw "无效 ResolutionClass：$ResolutionClass；可选 $($script:ResolutionClassChoices -join '/')" }
if ($RecordType -and @("Event","Report","TextLog","FFmpegDiagnostic","MalformedEvent") -notcontains $RecordType) { throw "无效 RecordType：$RecordType" }
if ($PSBoundParameters.ContainsKey("Since") -and $PSBoundParameters.ContainsKey("Until") -and $Since -gt $Until) { throw "Since 不能晚于 Until。" }
if (-not (Test-Path -LiteralPath $Root)) { throw "检索目录不存在：$Root" }
# Keep the caller's root: narrowing to <root>\_logs would hide nested batch dirs such as
# Encoded\Live\_logs when Encoded itself also has a _logs folder.
$resolvedRoot = (Resolve-Path -LiteralPath $Root).Path

$records = New-Object System.Collections.Generic.List[object]

function Convert-SearchTimestamp([string]$Text, [datetime]$Fallback) {
    $value = [datetime]::MinValue
    if (-not [string]::IsNullOrWhiteSpace($Text) -and [datetime]::TryParse($Text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$value)) {
        return $value
    }
    return $Fallback
}

function Get-Field($Object, [string]$Name, $Default = "") {
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $Default
}

function Test-LiteralContains([string]$Haystack, [string]$Needle) {
    if ([string]::IsNullOrEmpty($Needle)) { return $true }
    if ($null -eq $Haystack) { return $false }
    return $Haystack.IndexOf($Needle, [StringComparison]::OrdinalIgnoreCase) -ge 0
}

# Structured JSONL events are the preferred searchable source.
$eventFiles = @(
    Get-ChildItem -LiteralPath $resolvedRoot -Filter "events-*.jsonl" -File -Recurse -ErrorAction SilentlyContinue
    Get-ChildItem -LiteralPath $resolvedRoot -Filter "benchmark-events-*.jsonl" -File -Recurse -ErrorAction SilentlyContinue
)
foreach ($eventFile in $eventFiles) {
    $logPath = $eventFile.FullName
    $logLastWriteTime = $eventFile.LastWriteTime
    foreach ($line in Get-Content -LiteralPath $logPath -ErrorAction SilentlyContinue) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try {
            $e = $line | ConvertFrom-Json
            $detailMap = [ordered]@{}
            foreach ($property in $e.PSObject.Properties) {
                if ($property.Name -notin @("timestamp","runId","level","event","message","profile","encoder","crf","preset")) {
                    $detailMap[$property.Name] = $property.Value
                }
            }
            $detailText = if ($detailMap.Count -gt 0) { $detailMap | ConvertTo-Json -Compress -Depth 6 } else { "" }
            $records.Add([pscustomobject]@{
                Timestamp = Convert-SearchTimestamp ([string](Get-Field $e "timestamp")) $logLastWriteTime
                RecordType = "Event"
                Event = [string](Get-Field $e "event")
                Level = [string](Get-Field $e "level")
                Status = [string](Get-Field $e "status")
                Profile = [string](Get-Field $e "profile")
                ResolutionClass = [string](Get-Field $e "resolutionClass")
                Source = [string](Get-Field $e "source" (Get-Field $e "input"))
                Message = [string](Get-Field $e "message")
                Details = $detailText
                LogFile = $logPath
            })
        } catch {
            # A partially written JSONL tail after a power loss should not break all searches.
            $records.Add([pscustomobject]@{ Timestamp=$logLastWriteTime; RecordType="MalformedEvent"; Event="malformed-json"; Level="WARN"; Status=""; Profile=""; ResolutionClass=""; Source=""; Message="无法解析 JSONL 事件行"; Details=$line; LogFile=$logPath })
        }
    }
}

# CSV reports are searchable as structured per-file results.
@(
    Get-ChildItem -LiteralPath $resolvedRoot -Filter "report-*.csv" -File -Recurse -ErrorAction SilentlyContinue
    Get-ChildItem -LiteralPath $resolvedRoot -Filter "benchmark-report-*.csv" -File -Recurse -ErrorAction SilentlyContinue
) | ForEach-Object {
    $reportPath = $_.FullName
    $reportLastWriteTime = $_.LastWriteTime
    try {
        foreach ($r in (Import-Csv -LiteralPath $reportPath)) {
            $detail = "codec={0}; pix_fmt={1}; resolution={2}x{3}; fps={4}; src={5}MB; out={6}MB; reduction={7}%; ratio={8}:1; encode={9}s; speed={10}fps; realtime={11}x; projectedMinPerHour={12}; CRF={13}; preset={14}; sourceBitrate={15}Mbps; outputVideoBitrate={16}Mbps; outputTotalBitrate={17}Mbps; ratioBasis={18}" -f (Get-Field $r "SourceCodec"),(Get-Field $r "SourcePixelFormat"),(Get-Field $r "Width"),(Get-Field $r "Height"),(Get-Field $r "FPS"),(Get-Field $r "SourceMB"),(Get-Field $r "OutputMB"),(Get-Field $r "ReductionPercent"),(Get-Field $r "CompressionRatio"),(Get-Field $r "EncodeSeconds"),(Get-Field $r "EncodeFPS"),(Get-Field $r "RealTimeFactor"),(Get-Field $r "ProjectedMinutesPerSourceHour"),(Get-Field $r "CRF"),(Get-Field $r "Preset"),(Get-Field $r "SourceReportedBitrateMbps"),(Get-Field $r "OutputVideoBitrateMbps"),(Get-Field $r "OutputTotalBitrateMbps"),(Get-Field $r "RatioBasis")
            $rowStatus = [string](Get-Field $r "Status")
            $msg = if (Get-Field $r "Error") { [string](Get-Field $r "Error") } else { "压制记录：$rowStatus" }
            $records.Add([pscustomobject]@{
                Timestamp = Convert-SearchTimestamp ([string](Get-Field $r "CompletedAt")) $reportLastWriteTime
                RecordType = "Report"
                Event = "report-row"
                Level = if ($script:NeedsActionStatuses -contains $rowStatus) { "ERROR" } elseif ($rowStatus -like "SKIPPED*") { "WARN" } else { "INFO" }
                Status = $rowStatus
                Profile = [string](Get-Field $r "Profile")
                ResolutionClass = [string](Get-Field $r "ResolutionClass")
                Source = [string](Get-Field $r "Source" (Get-Field $r "InputFile" (Get-Field $r "File")))
                Message = $msg
                Details = $detail
                LogFile = $reportPath
            })
        }
    } catch {
        Write-Warning "读取报告失败：$reportPath | $($_.Exception.Message)"
    }
}

# Legacy human-readable logs remain searchable for runs that do not have a paired JSONL file.
$legacyLogs = @(
    Get-ChildItem -LiteralPath $resolvedRoot -Filter "batch-*.log" -File -Recurse -ErrorAction SilentlyContinue
    Get-ChildItem -LiteralPath $resolvedRoot -Filter "benchmark-*.log" -File -Recurse -ErrorAction SilentlyContinue
)
foreach ($legacyLog in $legacyLogs) {
    $logPath = $legacyLog.FullName
    $logLastWriteTime = $legacyLog.LastWriteTime
    $logName = [IO.Path]::GetFileNameWithoutExtension($legacyLog.Name)
    if ($logName.StartsWith("batch-", [StringComparison]::OrdinalIgnoreCase)) {
        $runSuffix = $logName.Substring("batch-".Length)
        $pairedEvents = Join-Path $legacyLog.DirectoryName ("events-{0}.jsonl" -f $runSuffix)
    } elseif ($logName.StartsWith("benchmark-", [StringComparison]::OrdinalIgnoreCase)) {
        $runSuffix = $logName.Substring("benchmark-".Length)
        $pairedEvents = Join-Path $legacyLog.DirectoryName ("benchmark-events-{0}.jsonl" -f $runSuffix)
    } else { $pairedEvents = "" }
    if ($pairedEvents -and (Test-Path -LiteralPath $pairedEvents)) { continue }
    foreach ($line in Get-Content -LiteralPath $logPath -ErrorAction SilentlyContinue) {
        if ($line -match '^(?<time>\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}(?:\.\d+)?) \[(?<level>INFO|WARN|ERROR|DEBUG)\] (?<message>.*)$') {
            $records.Add([pscustomobject]@{
                Timestamp = Convert-SearchTimestamp $Matches.time $logLastWriteTime
                RecordType = "TextLog"
                Event = "text-log-line"
                Level = $Matches.level
                Status = ""
                Profile = ""
                ResolutionClass = ""
                Source = ""
                Message = $Matches.message
                Details = ""
                LogFile = $logPath
            })
        }
    }
}

# FFmpeg stderr is verbose and is opt-in to keep ordinary searches readable.
if ($IncludeFFmpegLogs) {
    Get-ChildItem -LiteralPath $resolvedRoot -Filter "*.ffmpeg.log" -File -Recurse -ErrorAction SilentlyContinue | ForEach-Object {
        $logPath = $_.FullName
        $logLastWriteTime = $_.LastWriteTime
        foreach ($line in Get-Content -LiteralPath $logPath -ErrorAction SilentlyContinue) {
            if ($line -match '(?i)error|warning|failed|invalid|unsupported') {
                $records.Add([pscustomobject]@{
                    Timestamp = $logLastWriteTime
                    RecordType = "FFmpegDiagnostic"
                    Event = "ffmpeg-diagnostic"
                    Level = if ($line -match '(?i)error|failed|invalid|unsupported') { "ERROR" } else { "WARN" }
                    Status = ""
                    Profile = ""
                    ResolutionClass = ""
                    Source = ""
                    Message = $line.Trim()
                    Details = ""
                    LogFile = $logPath
                })
            }
        }
    }
}

$hasSince = $PSBoundParameters.ContainsKey("Since")
$hasUntil = $PSBoundParameters.ContainsKey("Until")
$filtered = @($records | Where-Object {
    $r = $_
    $searchBlob = [string]::Join(" ", @($r.Message,$r.Details,$r.Source,$r.LogFile))
    if ($Keyword -and -not (Test-LiteralContains $searchBlob $Keyword)) { return $false }
    $sourceBlob = [string]::Join(" ", @($r.Source,$r.Message))
    if ($Source -and -not (Test-LiteralContains $sourceBlob $Source)) { return $false }
    if ($Level -and $r.Level -ne $Level) { return $false }
    if ($Status -and $r.Status -ne $Status.ToUpperInvariant()) { return $false }
    if ($Profile -and $r.Profile -ne $Profile) { return $false }
    if ($ResolutionClass -and $r.ResolutionClass -ne $ResolutionClass.ToUpperInvariant()) { return $false }
    if ($RecordType -and $r.RecordType -ne $RecordType) { return $false }
    if ($FailuresOnly -and $r.Level -ne "ERROR" -and $script:NeedsActionStatuses -notcontains $r.Status) { return $false }
    if ($hasSince -and $r.Timestamp -lt $Since) { return $false }
    if ($hasUntil -and $r.Timestamp -gt $Until) { return $false }
    return $true
})

$sorted = @($filtered | Sort-Object Timestamp -Descending)
if ($Last -gt 0) { $sorted = @($sorted | Select-Object -First $Last) }

Write-Host "检索目录：$resolvedRoot"
Write-Host ("匹配记录：{0} / 总收集记录：{1}" -f $filtered.Count,$records.Count)
if ($sorted.Count -eq 0) {
    Write-Host "没有符合条件的记录。"
} else {
    $sorted | Select-Object @{n="Time";e={$_.Timestamp.ToString("yyyy-MM-dd HH:mm:ss")}},RecordType,Event,Level,Status,Profile,Source,Message,Details | Format-Table -Wrap -AutoSize
}

if ($ExportCsv) {
    $exportParent = Split-Path -Parent $ExportCsv
    if ($exportParent -and -not (Test-Path -LiteralPath $exportParent)) { New-Item -ItemType Directory -Force -Path $exportParent | Out-Null }
    $sorted | Export-Csv -LiteralPath $ExportCsv -NoTypeInformation -Encoding utf8BOM
    Write-Host "已导出：$ExportCsv"
}
