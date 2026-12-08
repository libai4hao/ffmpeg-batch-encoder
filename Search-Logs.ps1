#Requires -Version 7.0
<#
.SYNOPSIS
    检索视频/图片/音频流水线的日志、事件与报告（默认目录 %LOCALAPPDATA%\FFmpegBatchEncoder\logs）。

.DESCRIPTION
    读取的文件类型：
      events-*.jsonl / events-image-*.jsonl          逐事件结构化日志
      report-*.csv / report-image-*.csv              逐文件结果表（列模板分开解析）
      batch-*.log / batch-image-*.log                纯文本日志（有配对 JSONL 时跳过）
      benchmark-events-*.jsonl / benchmark-report-*.csv / benchmark-*.log
      *.ffmpeg.log / *.vips.log                      需 -IncludeFFmpegLogs

    -MediaType 按文件名里的 -image- 标记区分两条流水线；不带标记的历史日志按视频处理。

.PARAMETER MediaType
    all（默认）/ video / image。选具体类型时，Status 与 Profile 的可选值也收窄到那一条流水线。
#>

[CmdletBinding()]
param(
    [string]$Root = "",   # 留空 = %LOCALAPPDATA%\FFmpegBatchEncoder\logs（V3.25.15 起的引擎默认日志根）
    [string]$Keyword = "",
    [string]$Source = "",
    [string]$Level = "",
    [string]$Status = "",
    [string]$Profile = "",
    [string]$ResolutionClass = "",
    [string]$RecordType = "",
    [ValidateSet("all","video","image")][string]$MediaType = "all",
    [datetime]$Since,
    [datetime]$Until,
    [ValidateRange(0,2147483647)][int]$Last = 100,
    [switch]$FailuresOnly,
    [switch]$IncludeFFmpegLogs,
    [string]$ExportCsv = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# 视频流水线的状态集合（Compress-Video.ps1）。
$script:VideoStatuses = @(
    "SUCCESS","FAILED",
    "SKIPPED_EXISTS","SKIPPED_INVALID_EXISTING","SKIPPED_STALE_EXISTING","SKIPPED_UNTRACKED_EXISTING",
    "SKIPPED_HDR","SKIPPED_AMBIGUOUS_BT2020","SKIPPED_UNSUPPORTED_FORMAT","SKIPPED_AMF_10BIT",
    "SKIPPED_INTERLACED","SKIPPED_EXISTING_HEVC","SKIPPED_LOCKED",
    "SKIPPED_NOT_MEDIA","SKIPPED_NOT_SMALLER","SKIPPED_ESTIMATED_LOW_GAIN","ABORTED","PLANNED",
    "SKIPPED_HDR_OR_10BIT"   # legacy status kept searchable for old logs
)
# 图片流水线的状态集合（Compress-Image.ps1）。两边共享 SUCCESS/FAILED/EXISTS/LOCKED 等，
# 各自独有的是视频侧的编码器/色彩决策与图片侧的格式/体积决策。
$script:ImageStatuses = @(
    "SUCCESS","FAILED",
    "SKIPPED_EXISTS","SKIPPED_INVALID_EXISTING","SKIPPED_STALE_EXISTING","SKIPPED_UNTRACKED_EXISTING",
    "SKIPPED_LOCKED","SKIPPED_UNSUPPORTED_FORMAT",
    "SKIPPED_ANIMATED_OR_MULTIPAGE","SKIPPED_FORMAT_MISMATCH","SKIPPED_POLICY_PASSTHROUGH","SKIPPED_NOT_SMALLER",
    "PLANNED"   # 干跑：视频 -Plan 与图片预检都会写这个状态
)
$script:VideoProfiles = @("live","movie","mmd")
$script:ImageProfiles = @("photo","graphics")
$script:ResolutionClassChoices = @("SD_BELOW_720P","HD_720P_CLASS","FHD_1080P_CLASS","QHD_1440P_CLASS","UHD_4K_PLUS_CLASS")
$script:NeedsActionStatuses = @("FAILED","SKIPPED_INVALID_EXISTING","SKIPPED_STALE_EXISTING","SKIPPED_UNTRACKED_EXISTING")

$script:StatusChoices = switch ($MediaType) {
    "video" { $script:VideoStatuses }
    "image" { $script:ImageStatuses }
    default { @($script:VideoStatuses + $script:ImageStatuses | Select-Object -Unique) }
}
$script:ProfileChoices = switch ($MediaType) {
    "video" { $script:VideoProfiles }
    "image" { $script:ImageProfiles }
    default { @($script:VideoProfiles + $script:ImageProfiles) }
}

if ($Level -and @("INFO","WARN","ERROR","DEBUG") -notcontains $Level.ToUpperInvariant()) { throw "无效 Level：$Level；可选 INFO/WARN/ERROR/DEBUG" }
if ($Status -and $script:StatusChoices -notcontains $Status.ToUpperInvariant()) { throw "无效 Status：$Status；可选 $($script:StatusChoices -join '/')" }
if ($Profile -and $script:ProfileChoices -notcontains $Profile.ToLowerInvariant()) { throw "无效 Profile：$Profile；可选 $($script:ProfileChoices -join '/')" }
if ($ResolutionClass -and $script:ResolutionClassChoices -notcontains $ResolutionClass.ToUpperInvariant()) { throw "无效 ResolutionClass：$ResolutionClass；可选 $($script:ResolutionClassChoices -join '/')" }
if ($RecordType -and @("Event","Report","TextLog","FFmpegDiagnostic","VipsDiagnostic","MalformedEvent") -notcontains $RecordType) { throw "无效 RecordType：$RecordType" }
if ($PSBoundParameters.ContainsKey("Since") -and $PSBoundParameters.ContainsKey("Until") -and $Since -gt $Until) { throw "Since 不能晚于 Until。" }
# V3.25.15：引擎不再把日志写进输出目录，默认目录改成用户级日志根；显式 -Root 仍可指向旧的 <输出>\_logs。
if ([string]::IsNullOrWhiteSpace($Root)) {
    $Root = [IO.Path]::Combine([Environment]::GetFolderPath('LocalApplicationData'), 'FFmpegBatchEncoder', 'logs')
}
if (-not (Test-Path -LiteralPath $Root)) { throw "检索目录不存在：$Root（还没跑过批次，或用 -Root 指向旧的 <输出>\_logs）" }
# Keep the caller's root: narrowing to <root>\_logs would hide nested batch dirs such as
# Encoded\Live\_logs when Encoded itself also has a _logs folder.
$resolvedRoot = (Resolve-Path -LiteralPath $Root).Path

# 日志文件的媒体类型由文件名判定：两条流水线共用 events-/report-/batch- 前缀，
# 图片侧插一个 -image 标记（events-image-*、report-image-*、batch-image-*）。
# 不带标记的历史日志一律按视频算，这样旧日志的检索行为不变。
function Get-LogMediaType([string]$Path) {
    $leaf = [IO.Path]::GetFileName($Path)
    if ($leaf -match '(?i)-image-') { return "image" }
    # 逐文件诊断日志按后缀分流：vips 只在图片侧，ffmpeg 只在视频侧。这两类文件名不含 -image-
    # 标记，先判后缀，否则图片的 xxx.vips.log 会被底部默认值归成 video，-MediaType image 查不到。
    if ($leaf -match '(?i)\.vips\.log$') { return "image" }
    if ($leaf -match '(?i)\.ffmpeg\.log$') { return "video" }
    if ($leaf -match '(?i)-benchmark-') { return "video" }
    return "video"
}

function Test-MediaTypeMatch([string]$Value) {
    if ($MediaType -eq "all") { return $true }
    return ($Value -eq $MediaType)
}

function Test-RecordMatch([object]$r) {
    $searchBlob = [string]::Join(" ", @($r.Message,$r.Details,$r.Source,$r.LogFile))
    if (-not (Test-MediaTypeMatch $r.MediaType)) { return $false }
    if ($Keyword -and -not (Test-LiteralContains $searchBlob $Keyword)) { return $false }
    $sourceBlob = [string]::Join(" ", @($r.Source,$r.Message))
    if ($Source -and -not (Test-LiteralContains $sourceBlob $Source)) { return $false }
    if ($Level -and $r.Level -ne $Level.ToUpperInvariant()) { return $false }
    if ($Status -and $r.Status -ne $Status.ToUpperInvariant()) { return $false }
    if ($Profile -and $r.Profile -ne $Profile.ToLowerInvariant()) { return $false }
    if ($ResolutionClass -and $r.ResolutionClass -ne $ResolutionClass.ToUpperInvariant()) { return $false }
    if ($RecordType -and $r.RecordType -ne $RecordType) { return $false }
    if ($FailuresOnly -and $r.Level -ne "ERROR" -and $script:NeedsActionStatuses -notcontains $r.Status) { return $false }
    # 记录的时间戳统一是 UTC；把边界也换成 UTC 再比，避免 UTC+8 下整体偏 8 小时。
    if ($hasSince -and $r.Timestamp -lt $Since.ToUniversalTime()) { return $false }
    if ($hasUntil -and $r.Timestamp -gt $Until.ToUniversalTime()) { return $false }
    return $true
    return $true
}

# V3.29.35（复审）：旧实现把每条解析出来的记录都堆进 $records，最后才 -Last 截断。
# 默认 -Last 100，但大日志目录下“先全量入内存”跟日志总量成正比：几十万条事件就是几十万个对象常驻。
# 现在过滤在入库时做，命中结果只保留“时间戳最新的 -Last 条”（缓冲到 4×Last 再排一次序截断），
# 内存与日志总量脱钩；-Last 0（不限）才按需全留。
$hasSince = $PSBoundParameters.ContainsKey("Since")
$hasUntil = $PSBoundParameters.ContainsKey("Until")
$script:ScannedRecords = 0
$script:MatchedRecords = 0
$records = New-Object System.Collections.Generic.List[object]
$script:TopRecords = New-Object System.Collections.Generic.List[object]

function Add-Record([object]$Record) {
    $script:ScannedRecords++
    if (-not (Test-RecordMatch $Record)) { return }
    $script:MatchedRecords++
    if ($Last -le 0) { $records.Add($Record); return }
    $script:TopRecords.Add($Record)
    if ($script:TopRecords.Count -ge ($Last * 4)) {
        $keep = @($script:TopRecords | Sort-Object Timestamp -Descending | Select-Object -First $Last)
        $script:TopRecords.Clear()
        foreach ($item in $keep) { $script:TopRecords.Add($item) }
    }
}


function Convert-SearchTimestamp($Text, [datetime]$Fallback) {
    # 事件与报告里的时间戳是 ISO 8601（UTC），文本日志是本地墙上时间。PowerShell 7.5 起
    # ConvertFrom-Json 会把 ISO 串直接转成 [datetime]，所以这里必须先认类型：先转 [string]
    # 会按区域格式重排，InvariantCulture 解析后 Kind 变成 Unspecified，UTC 时间被当作
    # 本地时间比较（UTC+8 下 -Since/-Until 整体偏 8 小时）。统一返回 UTC，显示时再转本地。
    if ($Text -is [datetime]) { return ([datetime]$Text).ToUniversalTime() }
    $text = if ($null -eq $Text) { "" } else { [string]$Text }
    $value = [datetime]::MinValue
    $parsed = $false
    if (-not [string]::IsNullOrWhiteSpace($text)) {
        $parsed = [datetime]::TryParse($text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$value)
        if (-not $parsed) {
            # 文本日志与旧 CSV 可能是当前区域的短格式（例如 "2026/12/3 22:05:00"）。
            $parsed = [datetime]::TryParse($text, [Globalization.CultureInfo]::CurrentCulture, [Globalization.DateTimeStyles]::AssumeLocal, [ref]$value)
        }
    }
    if ($parsed) {
        # 没有时区标记的按本地墙上时间解释（日志行就是本地时间）。
        if ($value.Kind -eq [System.DateTimeKind]::Unspecified) { $value = [datetime]::SpecifyKind($value, [System.DateTimeKind]::Local) }
        return $value.ToUniversalTime()
    }
    if ($Fallback.Kind -eq [System.DateTimeKind]::Unspecified) { return [datetime]::SpecifyKind($Fallback, [System.DateTimeKind]::Local).ToUniversalTime() }
    return $Fallback.ToUniversalTime()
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
    $eventMedia = Get-LogMediaType $logPath
    if (-not (Test-MediaTypeMatch $eventMedia)) { continue }
    $logLines = $null
    try { $logLines = [IO.File]::ReadLines($logPath) } catch { $logLines = $null }
    if ($null -ne $logLines) {
        foreach ($line in $logLines) {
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
                Add-Record ([pscustomobject]@{
                    Timestamp = Convert-SearchTimestamp (Get-Field $e "timestamp") $logLastWriteTime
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
                    MediaType = $eventMedia
                })
            } catch {
                # A partially written JSONL tail after a power loss should not break all searches.
                Add-Record ([pscustomobject]@{ Timestamp=$logLastWriteTime; RecordType="MalformedEvent"; Event="malformed-json"; Level="WARN"; Status=""; Profile=""; ResolutionClass=""; Source=""; Message="无法解析 JSONL 事件行"; Details=$line; LogFile=$logPath; MediaType=$eventMedia })
            }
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
    $reportMedia = Get-LogMediaType $reportPath
    if (-not (Test-MediaTypeMatch $reportMedia)) { return }
    # 图片报告用 Manifest 列标记自己；视频报告没有这一列，两套列模板不能混用。
    $isImageReport = ($reportMedia -eq "image") -or ($_.Name -match '(?i)^report-image-')
    try {
        foreach ($r in (Import-Csv -LiteralPath $reportPath)) {
            $detail = if ($isImageReport) {
                "target={0}; {1}x{2}; src={3}KB; out={4}KB; reduction={5}%; validation={6}; elapsed={7}s; alpha={8}; orientation={9}; manifest={10}" -f (Get-Field $r "TargetFormat"),(Get-Field $r "OutputWidth"),(Get-Field $r "OutputHeight"),(Get-Field $r "SourceBytes"),(Get-Field $r "OutputBytes"),(Get-Field $r "ReductionPercent"),(Get-Field $r "ValidationLevel"),(Get-Field $r "ElapsedSeconds"),(Get-Field $r "HasAlpha"),(Get-Field $r "Orientation"),(Get-Field $r "Manifest")
            } else {
                "codec={0}; pix_fmt={1}; resolution={2}x{3}; fps={4}; src={5}MB; out={6}MB; reduction={7}%; ratio={8}:1; encode={9}s; speed={10}fps; realtime={11}x; projectedMinPerHour={12}; CRF={13}; preset={14}; sourceBitrate={15}Mbps; outputVideoBitrate={16}Mbps; outputTotalBitrate={17}Mbps; bitrateBasis={18}" -f (Get-Field $r "SourceCodec"),(Get-Field $r "SourcePixelFormat"),(Get-Field $r "Width"),(Get-Field $r "Height"),(Get-Field $r "FPS"),(Get-Field $r "SourceMB"),(Get-Field $r "OutputMB"),(Get-Field $r "ReductionPercent"),(Get-Field $r "CompressionRatio"),(Get-Field $r "EncodeSeconds"),(Get-Field $r "EncodeFPS"),(Get-Field $r "RealTimeFactor"),(Get-Field $r "ProjectedMinutesPerSourceHour"),(Get-Field $r "CRF"),(Get-Field $r "Preset"),(Get-Field $r "SourceReportedBitrateMbps"),(Get-Field $r "OutputVideoBitrateMbps"),(Get-Field $r "OutputTotalBitrateMbps"),(Get-Field $r "SourceBitrateBasis")
            }
            $rowStatus = [string](Get-Field $r "Status")
            $rowReason = [string](Get-Field $r "Error")
            if (-not $rowReason) { $rowReason = [string](Get-Field $r "Reason") }
            $msg = if ($rowReason) { $rowReason } elseif ($isImageReport) { "压缩记录：$rowStatus" } else { "压制记录：$rowStatus" }
            Add-Record ([pscustomobject]@{
                Timestamp = Convert-SearchTimestamp (Get-Field $r "CompletedAt") $reportLastWriteTime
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
                MediaType = $reportMedia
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
    $logMedia = Get-LogMediaType $logPath
    if (-not (Test-MediaTypeMatch $logMedia)) { continue }
    $logName = [IO.Path]::GetFileNameWithoutExtension($legacyLog.Name)
    if ($logName.StartsWith("batch-", [StringComparison]::OrdinalIgnoreCase)) {
        $runSuffix = $logName.Substring("batch-".Length)
        $pairedEvents = Join-Path $legacyLog.DirectoryName ("events-{0}.jsonl" -f $runSuffix)
    } elseif ($logName.StartsWith("benchmark-", [StringComparison]::OrdinalIgnoreCase)) {
        $runSuffix = $logName.Substring("benchmark-".Length)
        $pairedEvents = Join-Path $legacyLog.DirectoryName ("benchmark-events-{0}.jsonl" -f $runSuffix)
    } else { $pairedEvents = "" }
    if ($pairedEvents -and (Test-Path -LiteralPath $pairedEvents)) { continue }
    $logLines = $null
    try { $logLines = [IO.File]::ReadLines($logPath) } catch { $logLines = $null }
    if ($null -ne $logLines) {
        foreach ($line in $logLines) {
            if ($line -match '^(?<time>\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}(?:\.\d+)?) \[(?<level>INFO|WARN|ERROR|DEBUG)\] (?<message>.*)$') {
                Add-Record ([pscustomobject]@{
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
                    MediaType = $logMedia
                })
            }
        }
    }
}

# FFmpeg stderr is verbose and is opt-in to keep ordinary searches readable.
# libvips 的每个文件日志（*.vips.log）走同一开关，免得另开一个参数。
if ($IncludeFFmpegLogs) {
    @(
        Get-ChildItem -LiteralPath $resolvedRoot -Filter "*.ffmpeg.log" -File -Recurse -ErrorAction SilentlyContinue
        Get-ChildItem -LiteralPath $resolvedRoot -Filter "*.vips.log" -File -Recurse -ErrorAction SilentlyContinue
    ) | ForEach-Object {
        $logPath = $_.FullName
        $logLastWriteTime = $_.LastWriteTime
        $logMedia = Get-LogMediaType $logPath
        if (-not (Test-MediaTypeMatch $logMedia)) { return }
        $isFfmpeg = $_.Extension -eq ".log" -and $_.Name -like "*.ffmpeg.log"
        $logLines = $null
        try { $logLines = [IO.File]::ReadLines($logPath) } catch { $logLines = $null }
        if ($null -ne $logLines) {
            foreach ($line in $logLines) {
                if ($line -match '(?i)error|warning|failed|invalid|unsupported') {
                    Add-Record ([pscustomobject]@{
                        Timestamp = $logLastWriteTime
                        RecordType = if ($isFfmpeg) { "FFmpegDiagnostic" } else { "VipsDiagnostic" }
                        Event = if ($isFfmpeg) { "ffmpeg-diagnostic" } else { "vips-diagnostic" }
                        Level = if ($line -match '(?i)error|failed|invalid|unsupported') { "ERROR" } else { "WARN" }
                        Status = ""
                        Profile = ""
                        ResolutionClass = ""
                        Source = ""
                        Message = $line.Trim()
                        Details = ""
                        LogFile = $logPath
                        MediaType = $logMedia
                    })
                }
            }
        }
    }
}


if ($Last -gt 0) {
    # -Last 模式下真正留下的只有有界缓冲；再排一次保证返回的是最新的 -Last 条。
    $sorted = @($script:TopRecords | Sort-Object Timestamp -Descending | Select-Object -First $Last)
} else {
    $sorted = @($records | Sort-Object Timestamp -Descending)
}

Write-Host "检索目录：$resolvedRoot"
Write-Host ("媒体类型：{0}    匹配记录：{1} / 总收集记录：{2}" -f $MediaType,$script:MatchedRecords,$script:ScannedRecords)
if ($sorted.Count -eq 0) {
    Write-Host "没有符合条件的记录。"
} else {
    # 列清单动态拼：-MediaType all 时多一列 Media，便于一眼看出记录来自哪条流水线。
    $columns = [System.Collections.Generic.List[object]]::new()
    $columns.Add(@{n="Time";e={$_.Timestamp.ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss")}})
    if ($MediaType -eq "all") { $columns.Add(@{n="Media";e={$_.MediaType}}) }
    foreach ($name in @("RecordType","Event","Level","Status","Profile","Source","Message","Details")) { $columns.Add($name) }
    $sorted | Select-Object -Property $columns.ToArray() | Format-Table -Wrap -AutoSize
}

if ($ExportCsv) {
    $exportParent = Split-Path -Parent $ExportCsv
    if ($exportParent -and -not (Test-Path -LiteralPath $exportParent)) { [void][IO.Directory]::CreateDirectory($exportParent) }
    # V3.29.25：日志里的 Source/Message/Details 是路径与 ffmpeg 原文，可能以 = + - @ 开头；
    # Export-Csv 会原样写出，Excel 打开时把这类单元格当公式执行（CSV 注入）。导出前加前导单引号，
    # 在 Excel 里显示成文本、在别的工具里只多一个引号。
    # V3.29.37：不再点名那 8 列——只中和点名的列，等于给其余列（ResolutionClass / LogFile /
    # MediaType，以及文本日志行里的其它键）留口子，而"以后新增一列"根本不会有人想起回来改这里。
    # 改成遍历该行所有字符串属性；前导字符除 = + - @ 外补 \t 与 \r，这两个 Excel 同样当公式起手。
    $formulaLead = "=+-@`t`r"
    $exportRows = $sorted | ForEach-Object {
        $row = $_ | Select-Object *
        foreach ($property in $row.PSObject.Properties) {
            $value = $property.Value
            if ($value -is [string] -and $value.Length -gt 0 -and $formulaLead.Contains([char]$value[0])) {
                $row.($property.Name) = "'" + $value
            }
        }
        $row
    }
    $exportRows | Export-Csv -LiteralPath $ExportCsv -NoTypeInformation -Encoding utf8BOM
    Write-Host "已导出：$ExportCsv"
}
