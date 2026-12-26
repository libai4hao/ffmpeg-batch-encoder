#Requires -Version 5.1
# TEST-COUNT: 71

<#
.SYNOPSIS
    校验视频/图片两条流水线与检索入口之间的静态契约（不跑真实压制）。

.DESCRIPTION
    Search-Logs.ps1 以及任何下游脚本都假设了几件事：状态名在某个白名单里、
    日志文件按 <kind>-image-<runId> 命名、报告里有某些列、退出码语义一致。
    这些假设一旦漂移，故障是"静默的"——日志照样写，只是搜不到、统计不到、
    或者图片日志被当成视频日志。本脚本把假设变成可执行断言。

    只读仓库里的脚本与 JSON，不调用 ffmpeg / libvips，秒级完成，可放进 CI。
    判定三档：PASS / WARN（能工作但已陈旧，例如白名单里有没人再产出的状态）/
    FAIL（契约已破，下游会出错）。有 FAIL 时进程退出码为 1。

.PARAMETER RepoRoot
    仓库根目录。缺省为脚本所在目录。

.PARAMETER OutputJson
    可选：把结果矩阵落成 JSON，便于归档或在别处引用。

.EXAMPLE
    .\Test-Media-Contract.ps1

.EXAMPLE
    .\Test-Media-Contract.ps1 -OutputJson ".\_logs\media-contract.json" -Verbose
#>

[CmdletBinding()]
param(
    [string]$RepoRoot = "",
    [string]$OutputJson = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not (Test-Path -LiteralPath $RepoRoot)) { throw "仓库目录不存在：$RepoRoot" }
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path

$script:Results = New-Object System.Collections.ArrayList

function Add-Result {
    param(
        [string]$Area,
        [string]$Check,
        [string]$Expected,
        [string]$Actual,
        [string]$Verdict   # PASS / FAIL / WARN / SKIP
    )
    $null = $script:Results.Add([pscustomobject]@{
        Area     = $Area
        Check    = $Check
        Expected = $Expected
        Actual   = $Actual
        Verdict  = $Verdict
    })
}

function Get-ScriptText([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { throw "缺少文件：$Path" }
    return [IO.File]::ReadAllText($Path)
}

function Get-MergedScriptText([string]$Path, [string]$ModuleDirRelative) {
    # V3.29.125 Phase 1：引擎/公共库实现拆到 lib\<模块>\*.ps1，静态契约按入口+模块合并文本检查。
    $sources = @($Path)
    $moduleDir = Join-Path $RepoRoot $ModuleDirRelative
    if (Test-Path -LiteralPath $moduleDir -PathType Container) {
        $sources += @(Get-ChildItem -LiteralPath $moduleDir -Filter '*.ps1' -File | Sort-Object Name | ForEach-Object { $_.FullName })
    }
    return (@($sources | ForEach-Object { Get-ScriptText $_ }) -join "`n")
}

function Get-Ast([string]$Path) {
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    if ($errors -and $errors.Count -gt 0) {
        throw "无法解析 $([IO.Path]::GetFileName($Path))：$($errors[0].Message)（第 $($errors[0].Extent.StartLineNumber) 行）"
    }
    return $ast
}

function Get-ArrayLiteralValues([string]$Path, [string]$VariableName) {
    # 取 "$script:Xxx = @( ... )" 这类数组字面量的字符串元素。
    # 注意：赋值右侧是 CommandExpressionAst（包着 ArrayLiteralAst），不是裸的 ArrayLiteralAst。
    $ast = Get-Ast $Path
    $found = $ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        $node.Left.Extent.Text -eq $VariableName
    }, $true)
    $values = New-Object System.Collections.Generic.List[string]
    foreach ($assignment in $found) {
        # 赋值右侧的层级是：CommandExpressionAst → ArrayExpressionAst(@()) → PipelineAst → CommandExpressionAst → ArrayLiteralAst。
        $right = $assignment.Right
        if ($right -is [System.Management.Automation.Language.CommandExpressionAst]) { $right = $right.Expression }
        if ($right -is [System.Management.Automation.Language.ArrayExpressionAst]) {
            $statement = @($right.SubExpression.Statements)[0]
            $pipeline = $statement -as [System.Management.Automation.Language.PipelineAst]
            if ($null -ne $pipeline -and $pipeline.PipelineElements.Count -gt 0) {
                $inner = $pipeline.PipelineElements[0]
                if ($inner -is [System.Management.Automation.Language.CommandExpressionAst]) { $inner = $inner.Expression }
                $right = $inner
            } else {
                $right = $null
            }
        }
        if ($right -is [System.Management.Automation.Language.ArrayLiteralAst]) {
            foreach ($element in $right.Elements) {
                if ($element -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
                    $values.Add($element.Value)
                }
            }
        } elseif ($right -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
            $values.Add($right.Value)
        }
    }
    return $values.ToArray()
}

function Get-StatusLiterals([string[]]$Path) {
    # 脚本里出现的状态字面量：SKIPPED_* / SUCCESS / FAILED / ABORTED（Ctrl+C 中断）。
    # V3.29.124：视频引擎实现拆到 lib\video\*.ps1 后，传入入口+模块的路径数组一起扫。
    $values = New-Object System.Collections.Generic.List[string]
    foreach ($onePath in @($Path)) {
        $ast = Get-Ast $onePath
        foreach ($node in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true)) {
            if ($node.Value -cmatch '^(SUCCESS|FAILED|ABORTED|PLANNED|SKIPPED_[A-Z0-9_]+)$') { $values.Add($node.Value) }
        }
    }
    return $values.ToArray() | Select-Object -Unique
}

function Get-HashtableKeySets([string[]]$Path) {
    # 返回脚本里所有哈希表字面量的键名集合，用于定位结果行对象的列。
    # V3.29.124：视频引擎实现拆到 lib\video\*.ps1，改成可接收入口+模块路径数组。
    $sets = New-Object System.Collections.ArrayList
    foreach ($onePath in @($Path)) {
        $ast = Get-Ast $onePath
        foreach ($node in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.HashtableAst] }, $true)) {
            $keys = New-Object System.Collections.Generic.List[string]
            foreach ($pair in $node.KeyValuePairs) {
                $keyAst = $pair.Item1
                if ($keyAst -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $keys.Add($keyAst.Value); continue }
                # 数字键（如采样窗口表 @{1 = @(0.0)}）不是 BareWordAst；PowerShell 7.6 已经不再提供
                # 该类型，直接取表达式原文即可，避免为了取键名把一个静态契约测试打成类型解析错误。
                if ($keyAst) { $keys.Add($keyAst.Extent.Text) }
            }
            if ($keys.Count -gt 0) { $null = $sets.Add($keys.ToArray()) }
        }
    }
    return $sets
}

function Find-RowColumns([string[]]$Path, [string[]]$RequiredHint) {
    # 报告列对象 = 同时含 hint 键的那个哈希表；找不到返回空数组。
    foreach ($keys in (Get-HashtableKeySets $Path)) {
        $hit = $true
        foreach ($hint in $RequiredHint) { if ($keys -notcontains $hint) { $hit = $false; break } }
        if ($hit) { return $keys }
    }
    return @()
}

function Compare-Set([string[]]$Actual, [string[]]$Expected) {
    $missing = @($Actual | Where-Object { $Expected -notcontains $_ })
    $extra = @($Expected | Where-Object { $Actual -notcontains $_ })
    return [pscustomobject]@{ Missing = $missing; Extra = $extra }
}

$videoScript = Join-Path $RepoRoot "Compress-Video.ps1"
$imageScript = Join-Path $RepoRoot "Compress-Image.ps1"
$searchScript = Join-Path $RepoRoot "Search-Logs.ps1"
$videoProfilesFile = Join-Path $RepoRoot "profiles.json"
$imageProfilesFile = Join-Path $RepoRoot "image-profiles.json"

Write-Host "仓库：$RepoRoot" -ForegroundColor Cyan

# ----------------------------------------------
# 1. 必需文件
# ----------------------------------------------
foreach ($path in @($videoScript, $imageScript, $searchScript, $videoProfilesFile, $imageProfilesFile)) {
    $name = Split-Path -Leaf $path
    if (Test-Path -LiteralPath $path) {
        Add-Result "文件" $name "存在" "存在" "PASS"
    } else {
        Add-Result "文件" $name "存在" "缺失" "FAIL"
    }
}

$searchText = Get-ScriptText $searchScript
# V3.29.124：视频引擎函数实现拆到 lib\video\*.ps1（入口先、模块按文件名排序），静态契约按合并文本/AST 检查。
$videoSources = @($videoScript) + @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'lib\video') -Filter '*.ps1' -File | Sort-Object Name | ForEach-Object { $_.FullName })
$videoText = (@($videoSources | ForEach-Object { Get-ScriptText $_ }) -join "`n")
$imageSources = @($imageScript) + @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'lib\image') -Filter '*.ps1' -File | Sort-Object Name | ForEach-Object { $_.FullName })
$imageText = Get-MergedScriptText $imageScript "lib\image"

# ----------------------------------------------
# 2. 检索入口的媒体分流
# ----------------------------------------------
$hasMediaTypeParam = $searchText -match '\[ValidateSet\("all","video","image"\)\]\[string\]\$MediaType'
Add-Result "检索分流" "-MediaType 参数" "all/video/image 三值" $(if ($hasMediaTypeParam) { "已定义" } else { "未定义" }) $(if ($hasMediaTypeParam) { "PASS" } else { "FAIL" })

$hasImageMarker = $searchText -match "-image-"
Add-Result "检索分流" "媒体判定标记" "按文件名里的 -image- 区分" $(if ($hasImageMarker) { "已使用 -image-" } else { "未见 -image- 判定" }) $(if ($hasImageMarker) { "PASS" } else { "FAIL" })

# ----------------------------------------------
# 3. 日志命名：图片侧必须带 -image-，视频侧必须不带
# ----------------------------------------------
$imageLogKinds = [ordered]@{
    LogFile     = 'batch-image-'
    EventsFile  = 'events-image-'
    CsvFile     = 'report-image-'
    SummaryFile = 'summary-image-'
}
$imageMissingKinds = @()
foreach ($kind in $imageLogKinds.Keys) {
    if ($imageText -notmatch [regex]::Escape($imageLogKinds[$kind])) { $imageMissingKinds += "$kind($($imageLogKinds[$kind]))" }
}
Add-Result "日志命名" "图片四类日志名" "batch-/events-/report-/summary- 全部带 image-" $(if ($imageMissingKinds.Count -eq 0) { "四类齐全且带 image-" } else { "缺：$($imageMissingKinds -join '、')" }) $(if ($imageMissingKinds.Count -eq 0) { "PASS" } else { "FAIL" })

$videoLogNames = @(
    'batch-$runId.log', 'events-$runId.jsonl', 'report-$runId.csv', 'summary-$runId.json'
)
$videoBadNames = @()
foreach ($name in $videoLogNames) {
    if ($videoText -notmatch [regex]::Escape($name)) { $videoBadNames += $name }
}
Add-Result "日志命名" "视频四类日志名" "batch-/events-/report-/summary-<runId>，不含 image 标记" $(if ($videoBadNames.Count -eq 0) { "四类齐全且不带 image 标记" } else { "缺：$($videoBadNames -join '、')" }) $(if ($videoBadNames.Count -eq 0) { "PASS" } else { "FAIL" })

# ----------------------------------------------
# 4. 状态白名单：脚本产出的状态必须都能被检索入口识别
# ----------------------------------------------
$videoWhitelist = @(Get-ArrayLiteralValues $searchScript '$script:VideoStatuses')
$imageWhitelist = @(Get-ArrayLiteralValues $searchScript '$script:ImageStatuses')
$videoLiterals = @(Get-StatusLiterals $videoSources)
$imageLiterals = @(Get-StatusLiterals $imageScript)

$videoDiff = Compare-Set $videoLiterals $videoWhitelist
Add-Result "状态白名单" "视频状态 ⊆ Search-Logs 白名单" "0 个未登记" $(if ($videoDiff.Missing.Count -eq 0) { "0 个未登记（共 $($videoLiterals.Count) 个）" } else { "未登记：$($videoDiff.Missing -join '、')" }) $(if ($videoDiff.Missing.Count -eq 0) { "PASS" } else { "FAIL" })

$imageDiff = Compare-Set $imageLiterals $imageWhitelist
Add-Result "状态白名单" "图片状态 ⊆ Search-Logs 白名单" "0 个未登记" $(if ($imageDiff.Missing.Count -eq 0) { "0 个未登记（共 $($imageLiterals.Count) 个）" } else { "未登记：$($imageDiff.Missing -join '、')" }) $(if ($imageDiff.Missing.Count -eq 0) { "PASS" } else { "FAIL" })

$staleEntries = @()
foreach ($entry in ($videoDiff.Extra + $imageDiff.Extra)) { if ($staleEntries -notcontains $entry) { $staleEntries += $entry } }
# V3.29.48：白名单里带 `# legacy` 注释的是"只为旧日志还能搜到"而保留的历史状态（脚本已不再产出），
# 不参与陈旧判定——否则白名单永远挂着一条 WARN，真的陈旧条目反而被噪声淹没。
$legacyStatuses = @()
foreach ($m in (Select-String -LiteralPath $searchScript -Pattern '"([A-Z0-9_]+)"\s*#.*legacy' -AllMatches)) {
    foreach ($hit in $m.Matches) { $legacyStatuses += $hit.Groups[1].Value }
}
$staleEntries = @($staleEntries | Where-Object { $legacyStatuses -notcontains $_ })
$staleDetail = if ($staleEntries.Count -gt 0) {
    "无脚本产出的条目：$($staleEntries -join '、')"
} elseif ($legacyStatuses.Count -gt 0) {
    "无陈旧条目（历史状态 $($legacyStatuses -join '、') 已按注释豁免）"
} else {
    "无陈旧条目"
}
Add-Result "状态白名单" "白名单无陈旧条目" "每个登记的状态都有脚本产出（带 legacy 注释的历史状态除外）" $staleDetail $(if ($staleEntries.Count -eq 0) { "PASS" } else { "WARN" })

# ----------------------------------------------
# 5. "需处理"状态与退出码语义必须两条流水线一致
# ----------------------------------------------
$imageAttention = @(Get-ArrayLiteralValues $imageScript '$script:NeedsAttentionStatuses')
$videoAttentionMatch = [regex]::Match($videoText, '\$failed\s*=\s*@\(\$script:Rows\s*\|\s*Where-Object\s*\{\s*\$_.Status\s*-in\s*@\((?<list>[^)]*)\)')
$videoAttention = @()
if ($videoAttentionMatch.Success) {
    $videoAttention = @($videoAttentionMatch.Groups['list'].Value -split ',' | ForEach-Object { $_.Trim().Trim('"').Trim("'") } | Where-Object { $_ })
}
Add-Result "退出码契约" "视频侧需处理状态可解析" '能解析 $failed 聚合表达式' $(if ($videoAttention.Count -gt 0) { "$($videoAttention -join '/')" } else { "未匹配到聚合表达式" }) $(if ($videoAttention.Count -gt 0) { "PASS" } else { "FAIL" })

$attentionDiff = Compare-Set $imageAttention $videoAttention
Add-Result "退出码契约" "两条流水线的需处理状态一致" "集合相同" $(if ($attentionDiff.Missing.Count -eq 0 -and $attentionDiff.Extra.Count -eq 0) { "相同（$($imageAttention -join '/')）" } else { "图片多：$($attentionDiff.Missing -join '/')；视频多：$($attentionDiff.Extra -join '/')" }) $(if ($attentionDiff.Missing.Count -eq 0 -and $attentionDiff.Extra.Count -eq 0) { "PASS" } else { "FAIL" })

$searchNeedsAction = @(Get-ArrayLiteralValues $searchScript '$script:NeedsActionStatuses')
$needsActionDiff = Compare-Set $imageAttention $searchNeedsAction
Add-Result "退出码契约" "检索入口的 FailuresOnly 口径同步" "与需处理状态相同" $(if ($needsActionDiff.Missing.Count -eq 0 -and $needsActionDiff.Extra.Count -eq 0) { "相同（$($searchNeedsAction -join '/')）" } else { "差异：图片多 $($needsActionDiff.Missing -join '/')，检索多 $($needsActionDiff.Extra -join '/')" }) $(if ($needsActionDiff.Missing.Count -eq 0 -and $needsActionDiff.Extra.Count -eq 0) { "PASS" } else { "FAIL" })

$exitSwitchVideo = $videoText -match '\[switch\]\$ExitWithCode'
$exitSwitchImage = $imageText -match '\[switch\]\$ExitWithCode'
$emptyTwoVideo = $videoText -match '\$global:FFmpegBatchExitCode\s*=\s*2'
$emptyTwoImage = $imageText -match '\$global:ImageBatchExitCode\s*=\s*2'
$rcVerdict = if ($exitSwitchVideo -and $exitSwitchImage -and $emptyTwoVideo -and $emptyTwoImage) { "PASS" } else { "FAIL" }
Add-Result "退出码契约" "开关与空候选码" "-ExitWithCode 存在；空候选=2" ("视频开关={0} 图片开关={1}；视频空=2 {2}；图片空=2 {3}" -f $exitSwitchVideo, $exitSwitchImage, $emptyTwoVideo, $emptyTwoImage) $rcVerdict

# ----------------------------------------------
# 6. 来源清单后缀必须可区分
# ----------------------------------------------
$imageManifest = if ($imageText -match '\.image-batch\.json') { ".image-batch.json" } else { "(未找到)" }
$videoManifest = if ($videoText -match '\.ffmpeg-batch\.json') { ".ffmpeg-batch.json" } else { "(未找到)" }
$manifestVerdict = if ($imageManifest -ne $videoManifest -and $imageManifest -ne "(未找到)" -and $videoManifest -ne "(未找到)") { "PASS" } else { "FAIL" }
Add-Result "清单后缀" "两条流水线的清单名不冲突" "各自独占后缀" "图片=$imageManifest 视频=$videoManifest" $manifestVerdict

# ----------------------------------------------
# 7. 报告列：检索入口读取的列必须真实存在
# ----------------------------------------------
$videoRequired = @(
    "CompletedAt","Source","Profile","Status","Error","ResolutionClass",
    "SourceCodec","SourcePixelFormat","Width","Height","FPS","SourceMB","OutputMB",
    "ReductionPercent","CompressionRatio","EncodeSeconds","EncodeFPS","RealTimeFactor",
    "ProjectedMinutesPerSourceHour","CRF","Preset","SourceReportedBitrateMbps",
    "OutputVideoBitrateMbps","OutputTotalBitrateMbps","SourceBitrateBasis"
)
$imageRequired = @(
    "CompletedAt","Source","Profile","Status","Reason","Manifest","TargetFormat",
    "OutputWidth","OutputHeight","SourceBytes","OutputBytes","ReductionPercent",
    "ValidationLevel","ElapsedSeconds","HasAlpha","Orientation"
)
$videoColumns = @(Find-RowColumns $videoSources @("Status","CompletedAt","Source"))
$imageColumns = @(Find-RowColumns $imageSources @("Status","CompletedAt","Source"))

foreach ($pair in @(
    @{ Media = "视频"; Columns = $videoColumns; Required = $videoRequired },
    @{ Media = "图片"; Columns = $imageColumns; Required = $imageRequired }
)) {
    $missing = @($pair.Required | Where-Object { $pair.Columns -notcontains $_ })
    Add-Result "报告列" "$($pair.Media)报告含检索所需列" "0 个缺失" $(if ($missing.Count -eq 0) { "0 个缺失（共 $($pair.Columns.Count) 列）" } else { "缺：$($missing -join '、')" }) $(if ($missing.Count -eq 0) { "PASS" } else { "FAIL" })
}

# ----------------------------------------------
# 8. Profile 白名单三处一致
# ----------------------------------------------
# 必须显式指定编码：image-profiles.json 有意不带 BOM，5.1 的 Get-Content -Raw 会按 ANSI 解码，
# 中文注释被解成乱码后 JSON 解析失败（7 默认 UTF-8，所以只在 5.1 上暴露）。
$imageProfileKeys = @((Get-Content -LiteralPath $imageProfilesFile -Raw -Encoding UTF8 | ConvertFrom-Json).profiles.PSObject.Properties.Name)
$searchImageProfiles = @(Get-ArrayLiteralValues $searchScript '$script:ImageProfiles')

$profileParamMatch = [regex]::Match($imageText, '\[ValidateSet\((?<list>[^)]*)\)\]\[string\]\$Profile')
$profileParamValues = @()
if ($profileParamMatch.Success) {
    $profileParamValues = @($profileParamMatch.Groups['list'].Value -split ',' | ForEach-Object { $_.Trim().Trim('"').Trim("'") } | Where-Object { $_ })
}
$profileParamDiff = Compare-Set $profileParamValues $imageProfileKeys
Add-Result "Profile" "图片 -Profile 与 image-profiles.json 一致" "键集合相同" $(if ($profileParamDiff.Missing.Count -eq 0 -and $profileParamDiff.Extra.Count -eq 0) { "相同（$($imageProfileKeys -join '/')）" } else { "参数独有：$($profileParamDiff.Missing -join '/')；JSON 独有：$($profileParamDiff.Extra -join '/')" }) $(if ($profileParamDiff.Missing.Count -eq 0 -and $profileParamDiff.Extra.Count -eq 0) { "PASS" } else { "FAIL" })

$profileWhitelistDiff = Compare-Set $imageProfileKeys $searchImageProfiles
Add-Result "Profile" "检索入口的图片 Profile 白名单同步" "键集合相同" $(if ($profileWhitelistDiff.Missing.Count -eq 0 -and $profileWhitelistDiff.Extra.Count -eq 0) { "相同（$($searchImageProfiles -join '/')）" } else { "JSON 独有：$($profileWhitelistDiff.Missing -join '/')；白名单独有：$($profileWhitelistDiff.Extra -join '/')" }) $(if ($profileWhitelistDiff.Missing.Count -eq 0 -and $profileWhitelistDiff.Extra.Count -eq 0) { "PASS" } else { "FAIL" })

# ----------------------------------------------
# 9. 并发契约（-MaxWorkers）
# ----------------------------------------------
# 并发是"允许同时压几张"的限流开关，不是提速承诺。这里守的是三条：
# 默认必须串行（不改变既有语义）、必须有三层上限、worker 不能被父进程的互斥量误伤。
$maxWorkersMatch = [regex]::Match($imageText, '\[ValidateRange\(1,16\)\]\[int\]\$MaxWorkers = (?<default>\d+)')
$maxWorkersOk = $maxWorkersMatch.Success -and $maxWorkersMatch.Groups['default'].Value -eq '1'
Add-Result "并发" "-MaxWorkers 默认串行" "ValidateRange(1,16)，默认 1" $(if ($maxWorkersMatch.Success) { "默认 $($maxWorkersMatch.Groups['default'].Value)" } else { "未找到参数声明" }) $(if ($maxWorkersOk) { "PASS" } else { "FAIL" })

$workerParams = @('$WorkerJobsFile', '$WorkerIndex', '$WorkerCount', '$WorkerResultFile', '$RunIdOverride', '$WorkerParentPid')
$missingWorkerParams = @($workerParams | Where-Object { $imageText -notmatch [regex]::Escape($_) })
Add-Result "并发" "worker 内部参数齐全" "6 个参数都在" $(if ($missingWorkerParams.Count -eq 0) { "6/6" } else { "缺：$($missingWorkerParams -join '、')" }) $(if ($missingWorkerParams.Count -eq 0) { "PASS" } else { "FAIL" })

$hasCoreCap = $imageText -match '\[math\]::Min\(8, \$cores - 1\)'
Add-Result "并发" "CPU 硬上限" "min(8, 逻辑核 - 1)" $(if ($hasCoreCap) { "已限制" } else { "未见硬上限" }) $(if ($hasCoreCap) { "PASS" } else { "FAIL" })

$hasMemoryCap = ($imageText -match 'FreePhysicalMemory') -and ($imageText -match '0\.45')
Add-Result "并发" "内存上限" "按空闲物理内存 45% 折算 worker 数" $(if ($hasMemoryCap) { "已限制" } else { "未见内存折算" }) $(if ($hasMemoryCap) { "PASS" } else { "FAIL" })

$hasBelowNormal = $imageText -match 'BelowNormal'
$hasVipsConcurrency = $imageText -match '--vips-concurrency='
Add-Result "并发" "子进程降优先级 + 单 vips 线程" "BelowNormal 且 --vips-concurrency" $(if ($hasBelowNormal -and $hasVipsConcurrency) { "两者都在" } else { "BelowNormal=$hasBelowNormal；--vips-concurrency=$hasVipsConcurrency" }) $(if ($hasBelowNormal -and $hasVipsConcurrency) { "PASS" } else { "FAIL" })

$hasWorkerMutexSkip = ($imageText -match 'if \(-not \$script:WorkerMode\)') -and ($imageText -match '\$script:MutexAcquired = \$true')
Add-Result "并发" "worker 不抢输出根互斥量" "worker 模式直接视为已持锁" $(if ($hasWorkerMutexSkip) { "已跳过" } else { "未跳过（会被父进程判 SKIPPED_LOCKED）" }) $(if ($hasWorkerMutexSkip) { "PASS" } else { "FAIL" })

$hasParentWatch = ($imageText -match 'worker-parent-gone')
Add-Result "并发" "父进程消失时 worker 自停" "每个文件前检查父进程存活" $(if ($hasParentWatch) { "已检查" } else { "未见检查" }) $(if ($hasParentWatch) { "PASS" } else { "FAIL" })

# 凡是进入 policySignature 的决策都必须随作业文件下发。V3.15.x 曾漏掉 quality：worker 退回
# profile 默认 Q，产物与串行不同，清单签名还与命令行参数不符（下一轮被判 STALE）。
$hasQualityPayload = $imageText -match 'quality\s*=\s*\[int\]\$Quality'
$hasQualityWorker = $imageText -match '\$Quality\s*=\s*\[int\]\$workerJob\.settings\.quality'
# 同理：发布门槛决定"发不发布"，父子不同步会让同一批 CSV 里同一策略出现两种状态。
$hasGainPayload = $imageText -match 'minGainPercent\s*=\s*\[int\]\$MinGainPercent'
$hasGainWorker = $imageText -match '\$MinGainPercent\s*=\s*\[int\]\$workerJob\.settings\.minGainPercent'
$payloadOk = $hasQualityPayload -and $hasGainPayload
$workerOk = $hasQualityWorker -and $hasGainWorker
Add-Result "并发" "policy 参数随作业下发" "settings 含 quality + minGainPercent，且 worker 都恢复" "$(if ($hasQualityPayload) { "quality 有" } else { "quality 缺" })/$(if ($hasGainPayload) { "gain 有" } else { "gain 缺" }) / $(if ($hasQualityWorker) { "quality 恢复" } else { "quality 未恢复" })/$(if ($hasGainWorker) { "gain 恢复" } else { "gain 未恢复" })" $(if ($payloadOk -and $workerOk) { "PASS" } else { "FAIL" })

# ----------------------------------------------
# 10. 线程上限 / AMF 档位 / 温控
# ----------------------------------------------
# 这三组都有同一个风险：参数加了、默认值变了，就会在无人察觉的情况下改变既有批次的产出或
# 运行方式。所以断言分两半——"开关存在"和"默认值等于历史行为"。
# V3.25.14 起默认 -1（自动）。V3.29.130 起自动不再是"各自半核"：Decoder/Filter 由
# Get-VideoThreadBudgetPlan 从同一份预算推导（解码+滤镜 ≤ 核数 - pools - 1），新增 -VerifyThreads
# 默认 -1（自动：核数 1/4，2..4）约束完整解码验证（验证与编码互斥，单独推导）。0 仍保留为
# "显式交给 FFmpeg = 全部核"，>0 固定值。
$decoderDefault = [regex]::Match($videoText, '\[ValidateRange\(-1,64\)\]\[int\]\$DecoderThreads = (?<default>-?\d+)')
$filterDefault = [regex]::Match($videoText, '\[ValidateRange\(-1,64\)\]\[int\]\$FilterThreads = (?<default>-?\d+)')
$verifyDefault = [regex]::Match($videoText, '\[ValidateRange\(-1,64\)\]\[int\]\$VerifyThreads = (?<default>-?\d+)')
$threadDefaultsOk = $decoderDefault.Success -and $decoderDefault.Groups['default'].Value -eq '-1' -and $filterDefault.Success -and $filterDefault.Groups['default'].Value -eq '-1' -and $verifyDefault.Success -and $verifyDefault.Groups['default'].Value -eq '-1'
Add-Result "线程" "解码/滤镜/验证线程默认自动" "三参数默认 -1（自动：预算推导 / 核数 1/4）；0 = FFmpeg 默认" $(if ($decoderDefault.Success -and $filterDefault.Success -and $verifyDefault.Success) { "DecoderThreads=$($decoderDefault.Groups['default'].Value)；FilterThreads=$($filterDefault.Groups['default'].Value)；VerifyThreads=$($verifyDefault.Groups['default'].Value)" } else { "未找到参数声明" }) $(if ($threadDefaultsOk) { "PASS" } else { "FAIL" })
$threadAutoHelper = ($videoText -match '\$DecoderThreads -eq -1') -and ($videoText -match 'Get-VideoThreadBudgetPlan -LogicalCores \(\[Environment\]::ProcessorCount\)')
$threadAutoLog = $videoText.Contains('（自动:预算') -and $videoText.Contains('仅解码=') -and $videoText.Contains('仅滤镜=')
Add-Result "线程" "自动档真的按预算函数推导并写进日志" 'Get-VideoThreadBudgetPlan(ProcessorCount, X265Pools) + batch-start 标注（双侧自动 自动:预算N=d+f；单侧自动 仅解码/仅滤镜=…；另一侧为显式值）' $(if ($threadAutoHelper -and $threadAutoLog) { "解析与日志都在" } else { "解析 $(if ($threadAutoHelper) { "有" } else { "缺" })/日志 $(if ($threadAutoLog) { "有" } else { "缺" })" }) $(if ($threadAutoHelper -and $threadAutoLog) { "PASS" } else { "FAIL" })
$threadBudgetFn = $videoText -match 'function Get-VideoThreadBudgetPlan' -and $videoText -match '\$LogicalCores - \$EncoderPoolThreads - 1'
$verifyThreadDefault = $videoText -match '\$VerifyThreads -eq -1' -and $videoText -match 'ProcessorCount / 4\.0'
$decodeHelperCalls = [regex]::Matches($videoText, [regex]::Escape('@(Get-DecodeVerifyThreadArgs)')).Count
$verifyThreadHelper = ($videoText -match 'function Get-DecodeVerifyThreadArgs') -and ($videoText -match 'Get-DecodeVerifyThreadArgs -Threads \$VerifyThreads') -and ($decodeHelperCalls -ge 3)
Add-Result "线程" "验证线程：预算函数存在、自动推导 1/4 核、4 处解码验证统一走 helper" 'Get-VideoThreadBudgetPlan + VerifyThreads=ceil(核数/4)钳 2..4 + Get-DecodeVerifyThreadArgs' $(if ($threadBudgetFn -and $verifyThreadDefault -and $verifyThreadHelper) { "预算函数=$threadBudgetFn；自动推导=$verifyThreadDefault；helper 接线=$verifyThreadHelper" } else { "预算函数=$threadBudgetFn；自动推导=$verifyThreadDefault；helper 接线=$verifyThreadHelper" }) $(if ($threadBudgetFn -and $verifyThreadDefault -and $verifyThreadHelper) { "PASS" } else { "FAIL" })
# 既有产物验证的超时预算必须按时长算：V3.29.130 修掉"用尚未赋值的 $duration → 恒 0 → 永远 120 秒"的 bug。
$existingTimeoutFixed = ($videoText -notmatch '-DurationSeconds \(\[double\]\$duration\) -Factor 1\.5 -Minimum 120[\s\S]{0,80}existingDecode') -and ($videoText -match 'existing-decode-verify-start') -and ($videoText -match '\$existingVerifyLimit = Resolve-StageTimeout -Configured \$VerifyTimeoutSeconds -DurationSeconds \(\[double\]\$existingDuration\)')
Add-Result "线程" "既有产物验证超时按存储时长计算（不再恒为 120 秒）" 'Resolve-StageTimeout(..., [double]$existingDuration) + existing-decode-verify-start 带 verifyThreads' $(if ($existingTimeoutFixed) { "已修" } else { "仍用未赋值的 `$duration" }) $(if ($existingTimeoutFixed) { "PASS" } else { "FAIL" })

$hasFilterThreadsArg = $videoText -match '\$ffArgs\.Add\("-filter_threads"\)'
$hasDecoderThreadsArg = $videoText -match '\$ffArgs\.Add\("-threads"\)'
Add-Result "线程" "线程上限真的进了 ffmpeg 命令行" "-filter_threads / -threads 都构造" $(if ($hasFilterThreadsArg -and $hasDecoderThreadsArg) { "两者都在" } else { "filter=$hasFilterThreadsArg；threads=$hasDecoderThreadsArg" }) $(if ($hasFilterThreadsArg -and $hasDecoderThreadsArg) { "PASS" } else { "FAIL" })

$amfRcParam = [regex]::Match($videoText, '\[ValidateSet\("cqp","qvbr"\)\]\[string\]\$AmfRateControl = "(?<default>\w+)"')
$qvbrArg = $videoText -match '\-qvbr_quality_level'
$amfDefaultOk = $amfRcParam.Success -and $amfRcParam.Groups['default'].Value -eq 'cqp'
Add-Result "AMF" "速率控制默认 cqp（历史行为）" "ValidateSet(cqp,qvbr)，默认 cqp，qvbr 分支带 -qvbr_quality_level" $(if ($amfRcParam.Success) { "默认 $($amfRcParam.Groups['default'].Value)；qvbr 参数 $qvbrArg" } else { "未找到参数声明" }) $(if ($amfDefaultOk -and $qvbrArg) { "PASS" } else { "FAIL" })

# AMF 的质量档、速率控制、独立 QP 与可选特性都必须进入参数签名，切档后不能复用旧清单。
$signatureHasAmf = $videoText -match 'function Get-EncoderParamSignature\([^)]*\$AmfRateControl'
$signatureHasQuality = $videoText -match 'quality=\$AmfQuality'
$signatureHasQp = ($videoText -match 'qp_i=\$AmfQpI') -and ($videoText -match 'qp_p=\$AmfQpP')
Add-Result "AMF" "档位与独立 QP 进入清单签名" "签名包含 RateControl / Quality / QP I/P" $(if ($signatureHasAmf -and $signatureHasQuality -and $signatureHasQp) { "所有 AMF 质量参数进入签名" } else { "签名参数不完整" }) $(if ($signatureHasAmf -and $signatureHasQuality -and $signatureHasQp) { "PASS" } else { "FAIL" })

$thermalDefault = [regex]::Match($videoText, '\[ValidateRange\(0,120\)\]\[int\]\$ThermalMaxC = (?<default>\d+)')
$thermalDefaultOk = $thermalDefault.Success -and $thermalDefault.Groups['default'].Value -eq '0'
Add-Result "温控" "温度守护默认关闭" "ThermalMaxC 默认 0" $(if ($thermalDefault.Success) { "默认 $($thermalDefault.Groups['default'].Value)" } else { "未找到参数声明" }) $(if ($thermalDefaultOk) { "PASS" } else { "FAIL" })

$thermalBetweenFiles = $videoText -match 'Wait-ThermalHeadroom -Index'
$thermalRequireSensor = $videoText -match '\$ThermalRequireSensor'
Add-Result "温控" "在文件之间检查且可硬保护" "循环内调用 Wait-ThermalHeadroom，且有 -ThermalRequireSensor" $(if ($thermalBetweenFiles) { "检查点存在" } else { "未见检查点" }) $(if ($thermalBetweenFiles -and $thermalRequireSensor) { "PASS" } else { "FAIL" })

$nightScript = Join-Path $RepoRoot "Run-NightBatch.ps1"
if (Test-Path -LiteralPath $nightScript) {
    $nightText = Get-ScriptText $nightScript
    $nightPassThermal = $nightText -match 'ThermalMaxC = \$ThermalMaxC'
    $nightPassAmf = $nightText -match 'AmfRateControl = \$AmfRateControl'
    $nightPassThreads = ($nightText -match 'DecoderThreads = \$DecoderThreads') -and ($nightText -match 'FilterThreads = \$FilterThreads')
    Add-Result "温控" "夜间批次透传新参数" "ThermalMaxC / AmfRateControl / 线程三组都下发" "$(if ($nightPassThermal) { "温度 有" } else { "温度 缺" })/$(if ($nightPassAmf) { "AMF 有" } else { "AMF 缺" })/$(if ($nightPassThreads) { "线程 有" } else { "线程 缺" })" $(if ($nightPassThermal -and $nightPassAmf -and $nightPassThreads) { "PASS" } else { "FAIL" })

    # V3.29.40：夜间批次不能无条件转发 QP。脚本自己的默认是 24/26，而引擎的 profile→QP 映射只在
    # "没收到 -AmfQpI/-AmfQpP"时生效——无条件转发等于把电影档的 22/24 整个盖掉，而且产物看上去
    # 一切正常。判据：哈希表里没有整行 "AmfQpI = $AmfQpI"，且存在 ContainsKey 守卫。
    # 同一条顺带钉住温控提前结束的独立退出码 75（以前与真失败共用 1，自动化分不清）。
    $nightQpUnconditional = $nightText -match '(?m)^\s{8}AmfQpI\s*=\s*\$AmfQpI\s*$'
    $nightQpGuarded = ($nightText -match 'ContainsKey\("AmfQpI"\)') -and -not $nightQpUnconditional
    $nightThermalExit = $nightText -match 'exit 75'
    Add-Result "温控" "夜间批次不盖 profile QP，温控用独立退出码" "显式 QP 才转发 + exit 75" "$(if ($nightQpGuarded) { 'QP 受控' } else { 'QP 无条件转发' })/$(if ($nightThermalExit) { '75' } else { '非 75' })" $(if ($nightQpGuarded -and $nightThermalExit) { "PASS" } else { "FAIL" })
} else {
    Add-Result "温控" "夜间批次透传新参数" "Run-NightBatch.ps1 存在" "缺失" "SKIP"
}

# V3.29.41：AMF cqp 不读 -CRF，这件事必须自己说出来，否则用户只会看到"CRF 调了画质没变"。
# 判据四条，缺一条就等于又静默了：
# ① 显式性先在脚本作用域记成 $script:CrfExplicit——AMF 分支位于嵌套函数里，那里的
#    $PSBoundParameters 是内层函数的，永远不含 CRF，写在那里开关恒为假；
# ② 提示落在 "-rc","cqp" 之后（写进 qvbr 分支等于把真在用 CRF 的场景报成无效）；
# ③ 整批只记一次（$script:AmfCrfIgnoredLogged 守卫），否则逐文件一条把日志冲掉；
# ④ 事件名稳定为 amf-crf-ignored，日志检索与 CSV 导出才有抓手。
if ($videoText) {
    $crfFlagAt = $videoText.IndexOf('$script:CrfExplicit = $PSBoundParameters.ContainsKey(''CRF'')')
    $cqpAt = $videoText.IndexOf('-qp_i",[string]$AmfQpI')
    $warnAt = $videoText.IndexOf('amf-crf-ignored')
    $flagIdx = $videoText.IndexOf('$script:AmfCrfIgnoredLogged = $false')
    # V3.29.46：开关读取改成 Get-Variable 自包含（脚本体不跑时直接读 script 变量会抛"未设置"），
    # 判据相应改成"读开关 + 用开关 + 置位"，不再依赖 $script:xxx 直接引用。
    $readIdx = $videoText.IndexOf("Get-Variable -Name CrfExplicit -Scope Script")
    $setIdx = $videoText.IndexOf("Set-Variable -Name AmfCrfIgnoredLogged")
    $crfWarnOk = ($crfFlagAt -ge 0) -and ($cqpAt -ge 0) -and ($warnAt -gt $cqpAt) -and
        ($flagIdx -ge 0) -and ($flagIdx -lt $cqpAt) -and ($readIdx -gt $cqpAt) -and ($setIdx -gt $cqpAt) -and
        ($videoText -match 'ContainsKey\(''CRF''\)') -and ($videoText -match '\$crfExplicitNow -and -not \$crfAlreadyLogged')
    Add-Result "AMF" "cqp 下显式 -CRF 要说出来" "脚本作用域记显式性 + cqp 分支只记一次" "$(if ($crfWarnOk) { '有提示' } else { '静默无效' })" $(if ($crfWarnOk) { "PASS" } else { "FAIL" })
} else {
    Add-Result "AMF" "cqp 下显式 -CRF 要说出来" "Compress-Video.ps1 存在" "缺失" "SKIP"
}

# ----------------------------------------------
# 11. 发布门槛（视频侧 -MinGainPercent）
# ----------------------------------------------
# 视频侧安全默认门槛为 5%（保护长期归档不发布无收益/变大的文件）；显式 0 可恢复旧行为。
$videoEncoderAuto = $videoText -match '\[ValidateSet\("auto","x265","amf-hevc"\)\]\[string\]\$Encoder = "auto"'
Add-Result "编码器路由" "默认 GPU 优先自动路由" 'Encoder 默认 auto，按位深/像素格式选择 AMF 或 x265' $(if ($videoEncoderAuto) { "默认 auto" } else { "未找到 auto 默认" }) $(if ($videoEncoderAuto) { "PASS" } else { "FAIL" })
$outputModeSource = $videoText -match '\[ValidateSet\("external","source"\)\]\[string\]\$OutputMode = "external"'
$sourceOutputProtected = ($videoText -match 'sourcePaths.Contains\(\$key\)') -and ($videoText -match 'file-skip-untracked-overwrite')
Add-Result "输出路径" "可选源目录输出且不覆盖源文件" 'OutputMode external|source；源/目标碰撞预检；无清单的既有目标连 -Overwrite 都不覆盖' $(if ($outputModeSource -and $sourceOutputProtected) { "源目录模式与碰撞保护存在" } else { "声明或保护缺失" }) $(if ($outputModeSource -and $sourceOutputProtected) { "PASS" } else { "FAIL" })
$estimateParam = $videoText -match '\[ValidateRange\(0,60\)\]\[int\]\$EstimateSampleSeconds = 8'
$estimateEvent = $videoText -match 'encode-time-estimate'
$estimateCsv = $videoText -match 'EstimatedEncodeSeconds'
Add-Result "处理时间预估" "编码前输出预计时间和剩余批次 ETA" '短样本试编码 + JSONL/CSV + 动态进度 ETA' $(if ($estimateParam -and $estimateEvent -and $estimateCsv) { "采样、事件和报表列齐全" } else { "预估链路不完整" }) $(if ($estimateParam -and $estimateEvent -and $estimateCsv) { "PASS" } else { "FAIL" })
# 多点采样：体积预估必须来自多个窗口的中位数，而不是片头那一个点。
$estimatePointsParam = $videoText -match '\[ValidateRange\(1,5\)\]\[int\]\$EstimateSamplePoints = 3'
$estimateMedianHelpers = ($videoText -match 'function Get-MedianValue') -and ($videoText -match 'function Get-EstimateSampleOffsets')
$estimateUsesMedian = ($videoText -match 'Get-MedianValue -Values \$rates\.ToArray\(\)') -and ($videoText -match '-Points \$EstimateSamplePoints')
$estimatePointsOk = $estimatePointsParam -and $estimateMedianHelpers -and $estimateUsesMedian
Add-Result "处理时间预估" "体积预估取多点中位数" '-EstimateSamplePoints 默认 3；Get-EstimateSampleOffsets + Get-MedianValue 参与投影' $(if ($estimatePointsOk) { "三点中位数链路完整" } else { "参数 $(if ($estimatePointsParam) { "有" } else { "缺" })/纯函数 $(if ($estimateMedianHelpers) { "有" } else { "缺" })/调用 $(if ($estimateUsesMedian) { "有" } else { "缺" })" }) $(if ($estimatePointsOk) { "PASS" } else { "FAIL" })
$verifyTimingOk = ($videoText -match 'validation-timing') -and ($videoText -match 'verifySeconds') -and ($videoText -match 'verifySharePercent') -and ($videoText -match 'totalVerifySeconds')
Add-Result "处理时间预估" "校验耗时占比可统计（事件/清单/批次汇总）" 'validation-timing 事件 + 清单 verifySeconds + summary totalVerifySeconds/verifySharePercent' $(if ($verifyTimingOk) { "校验耗时统计链路完整" } else { "校验耗时统计缺字段" }) $(if ($verifyTimingOk) { "PASS" } else { "FAIL" })
$videoGainParam = [regex]::Match($videoText, '\[ValidateRange\(0,100\)\]\[int\]\$MinGainPercent = (?<default>\d+)')
$videoGainDefaultOk = $videoGainParam.Success -and $videoGainParam.Groups['default'].Value -eq '5'
Add-Result "发布门槛" "视频侧默认至少缩减 5%" "MinGainPercent 默认 5；显式 0 可关闭" $(if ($videoGainParam.Success) { "默认 $($videoGainParam.Groups['default'].Value)" } else { "未找到参数声明" }) $(if ($videoGainDefaultOk) { "PASS" } else { "FAIL" })

# 顺序是这条规则的核心：发布之后再想撤只能靠 -Overwrite，所以门槛必须在 Publish-Output 之前。
$gateIndex = $videoText.IndexOf('if ($MinGainPercent -gt 0 -and $gainPercent -lt $MinGainPercent)')
$publishIndex = $videoText.IndexOf('$published = Publish-Output')
$gateBeforePublish = $gateIndex -gt 0 -and $publishIndex -gt 0 -and $gateIndex -lt $publishIndex
Add-Result "发布门槛" "门槛在发布之前判定" "门槛块出现在 Publish-Output 调用之前" $(if ($gateIndex -gt 0 -and $publishIndex -gt 0) { if ($gateBeforePublish) { "门槛在前（偏移 $gateIndex < $publishIndex）" } else { "门槛在后（偏移 $gateIndex > $publishIndex）" } } else { "未找到门槛块或发布调用" }) $(if ($gateBeforePublish) { "PASS" } else { "FAIL" })

# 覆盖发布的回退路径（V3.29.19 起统一）：ReplaceFile 在 exFAT/FAT32/SMB 上不可用，回退到"备份旧文件 → 移动新文件"，
# 失败能回滚。实现只有一份（lib\Fbe.Common.ps1 的 Publish-FileAtomically），视频与音频都调用它——
# 以前视频一份、音频只有裸 File.Replace，音频在移动硬盘/NAS 上的覆盖发布会直接失败。
$helperText = Get-MergedScriptText (Join-Path $RepoRoot 'lib\Fbe.Common.ps1') "lib\common"
$audioPublishText = Get-MergedScriptText (Join-Path $RepoRoot 'Compress-Audio.ps1') "lib\audio"
$publishCallVideo = $videoText.Contains('Publish-FileAtomically -Source $temp -Destination $dest -Overwrite:$Overwrite')
$publishCallAudio = $audioPublishText.Contains('Publish-FileAtomically -Source $Partial -Destination $Dest')
$fallbackAnchor = $helperText.IndexOf("'publish-replace-fallback'")
$backupMakeIndex = $helperText.IndexOf('$backup = $Destination + $BackupSuffix')
$fallbackMoveIndex = $helperText.IndexOf('[IO.File]::Move($Source, $Destination)', [Math]::Max(0, $backupMakeIndex))
$publishTxnOk = $publishCallVideo -and $publishCallAudio -and $fallbackAnchor -gt 0 -and $backupMakeIndex -gt $fallbackAnchor -and $fallbackMoveIndex -gt $backupMakeIndex
Add-Result "发布事务" "覆盖回退先备份旧文件再移动" '视频/音频都调 Publish-FileAtomically；回退顺序 publish-replace-fallback → .fbe-bak 备份 → 移动新文件' $(if ($publishTxnOk) { "顺序正确（$backupMakeIndex → $fallbackMoveIndex）" } else { "视频调用 $(if ($publishCallVideo) { "有" } else { "缺" })/音频调用 $(if ($publishCallAudio) { "有" } else { "缺" })/回退链 $(if ($fallbackAnchor -gt 0 -and $backupMakeIndex -gt $fallbackAnchor) { "有" } else { "缺" })" }) $(if ($publishTxnOk) { "PASS" } else { "FAIL" })
$rollbackEvent = $helperText.Contains("'publish-rollback'")
$rollbackFailedEvent = $helperText.Contains("'publish-rollback-failed'")
$rollbackMove = $helperText.Contains('[IO.File]::Move($backup, $Destination)')
$publishRollbackOk = $publishTxnOk -and $rollbackEvent -and $rollbackMove -and $rollbackFailedEvent
Add-Result "发布事务" "覆盖失败回滚旧文件并留事件" 'publish-rollback / publish-rollback-failed 且把备份移回目标' $(if ($publishRollbackOk) { "回滚链路完整" } else { "回滚事件 $(if ($rollbackEvent) { "有" } else { "缺" })/回滚移动 $(if ($rollbackMove) { "有" } else { "缺" })/失败事件 $(if ($rollbackFailedEvent) { "有" } else { "缺" })" }) $(if ($publishRollbackOk) { "PASS" } else { "FAIL" })
$videoLowGainStatus = $videoText -match '\$status = "SKIPPED_NOT_SMALLER"'
$videoLowGainEvent = $videoText -match '"file-skipped-low-gain"'
$imageLowGainStatus = $imageText -match '"SKIPPED_NOT_SMALLER"'
$imageLowGainEvent = $imageText -match '"file-skipped-low-gain"'
$parityOk = $videoLowGainStatus -and $imageLowGainStatus -and $videoLowGainEvent -and $imageLowGainEvent
Add-Result "发布门槛" "两条流水线状态与事件同名" "SKIPPED_NOT_SMALLER + file-skipped-low-gain" "视频 $(if ($videoLowGainStatus) { "有" } else { "缺" })/$(if ($videoLowGainEvent) { "有" } else { "缺" })；图片 $(if ($imageLowGainStatus) { "有" } else { "缺" })/$(if ($imageLowGainEvent) { "有" } else { "缺" })" $(if ($parityOk) { "PASS" } else { "FAIL" })

# 低收益跳过是保护性跳过，不是故障：进了需处理状态，每晚批次都会被判"有失败"，
# 用户会被迫去处理一个本来正确的决定。
$videoAttentionHasLowGain = @($videoAttention) -contains "SKIPPED_NOT_SMALLER" -or @($videoAttention) -contains "SKIPPED_ESTIMATED_LOW_GAIN"
Add-Result "发布门槛" "低收益跳过不计入需处理状态" 'SKIPPED_NOT_SMALLER ∉ $failed 聚合' $(if ($videoAttentionHasLowGain) { "被计入（会让退出码为 1）" } else { "未计入（$($videoAttention -join '/')）" }) $(if (-not $videoAttentionHasLowGain) { "PASS" } else { "FAIL" })

$hasLowGainCount = $videoText -match 'lowGainSkipCount\s*=\s*@\(\$script:Rows \| Where-Object \{ \$_\.Status -in @\("SKIPPED_NOT_SMALLER","SKIPPED_ESTIMATED_LOW_GAIN"\) \}\)\.Count'
$hasGainInSummary = $videoText -match 'minGainPercent = \$MinGainPercent'
$hasGainInBatchStart = $videoText -match 'minGainPercent=\$MinGainPercent'
Add-Result "发布门槛" "summary 与批次日志留下门槛痕迹" "lowGainSkipCount / minGainPercent / batch-start 字段" "$(if ($hasLowGainCount) { "计数 有" } else { "计数 缺" })/$(if ($hasGainInSummary) { "summary 有" } else { "summary 缺" })/$(if ($hasGainInBatchStart) { "日志 有" } else { "日志 缺" })" $(if ($hasLowGainCount -and $hasGainInSummary -and $hasGainInBatchStart) { "PASS" } else { "FAIL" })

$videoRowHasReason = $videoText -match 'GAIN_BELOW_THRESHOLD: source='
Add-Result "发布门槛" "跳过行写明实测收益" "SkipReason 带源/产物字节与门槛" $(if ($videoRowHasReason) { "已写入" } else { "未见 SkipReason" }) $(if ($videoRowHasReason) { "PASS" } else { "FAIL" })

$minGainTest = Join-Path $RepoRoot "Test-Video-MinGain.ps1"
Add-Result "发布门槛" "门槛回归脚本在册" "Test-Video-MinGain.ps1 存在" $(if (Test-Path -LiteralPath $minGainTest) { "存在" } else { "缺失" }) $(if (Test-Path -LiteralPath $minGainTest) { "PASS" } else { "FAIL" })

# ----------------------------------------------
# 12. 温控读数与基准测序（V3.16.2）
# ----------------------------------------------
# 一个 JSON 里同时有 cpu_c 和 hotspot_c 时只读一个字段，就会演成最坏的失效方式：GPU 空着 → 读
# 到 35 ℃ → "凉快" → 保护形同不存在，而 CPU 正在 95 ℃ 烤。所以断言"默认读多个字段且取最大"。
$thermalFieldDefault = [regex]::Match($videoText, '\[string\]\$ThermalJsonField = "(?<default>[^"]+)"')
$thermalFieldCount = if ($thermalFieldDefault.Success) { @($thermalFieldDefault.Groups['default'].Value -split '[,;\s]+' | Where-Object { $_ }).Count } else { 0 }
$hottestHelper = $videoText -match 'function Get-HottestTemperatureField'
$hottestUsed = $videoText -match 'Get-HottestTemperatureField -Parsed \$parsed -Fields \$fields'
Add-Result "温控" "多路传感器取最热" "ThermalJsonField 默认含 ≥2 个字段，且探针读取走 Get-HottestTemperatureField" "默认字段 $($thermalFieldCount) 个（$($thermalFieldDefault.Groups['default'].Value)）；helper=$(if ($hottestHelper) { "有" } else { "缺" })；已接线=$(if ($hottestUsed) { "是" } else { "否" })" $(if ($thermalFieldCount -ge 2 -and $hottestHelper -and $hottestUsed) { "PASS" } else { "FAIL" })

$thermalTest = Join-Path $RepoRoot "Test-Thermal-Guard.ps1"
Add-Result "温控" "温控守门回归在册" "Test-Thermal-Guard.ps1 存在" $(if (Test-Path -LiteralPath $thermalTest) { "存在" } else { "缺失" }) $(if (Test-Path -LiteralPath $thermalTest) { "PASS" } else { "FAIL" })

# 测序顺序直接决定结论：A A B B 会把整段热漂移都算在最后一组头上。断言"轮次在外"。
$sweepPath = Join-Path $RepoRoot "Invoke-Benchmark-Sweep.ps1"
if (Test-Path -LiteralPath $sweepPath) {
    $sweepText = Get-ScriptText $sweepPath
    $roundLoop = $sweepText.IndexOf('for ($round = 1; $round -le $Repeat; $round++)')
    $comboLoop = $sweepText.IndexOf('foreach ($combo in $combinations)')
    $interleaved = $roundLoop -gt 0 -and $comboLoop -gt 0 -and $roundLoop -lt $comboLoop
    Add-Result "基准" "轮次在外交错测量" "for(round) 在 foreach(combo) 之前（A B C, A B C）" $(if ($interleaved) { "交错（$roundLoop < $comboLoop）" } else { "未交错或未找到循环" }) $(if ($interleaved) { "PASS" } else { "FAIL" })

    $hasSpread = $sweepText -match 'FpsSpreadPct' -and $sweepText -match '\$noisy\s*=\s*@\(\$aggregate'
    $hasSizeDelta = $sweepText -match 'SizeVsBasePct' -and $sweepText -match 'SpeedVsBasePct'
    Add-Result "基准" "汇总带离散度与体积差" "FpsSpreadPct / SpeedVsBasePct / SizeVsBasePct，且离散度超 5% 会告警" "离散度=$(if ($hasSpread) { "有" } else { "缺" })/体积差=$(if ($hasSizeDelta) { "有" } else { "缺" })" $(if ($hasSpread -and $hasSizeDelta) { "PASS" } else { "FAIL" })
} else {
    Add-Result "基准" "轮次在外交错测量" "Invoke-Benchmark-Sweep.ps1 存在" "缺失" "SKIP"
    Add-Result "基准" "汇总带离散度与体积差" "Invoke-Benchmark-Sweep.ps1 存在" "缺失" "SKIP"
}

# ----------------------------------------------
# 13. 批次净值的整数溢出（V3.21.1）
# ----------------------------------------------
# 真机翻车：3,399.57 MB → 606.30 MB 的单文件批次，在全部编码、校验、发布都成功之后，
# 打印"本批净值"那一行抛 "Cannot convert argument val2 ... to type System.Int32"。
# 原因是 [math]::Max(0, <double>) 会被 PowerShell 绑到 Int32 重载，只要省下的字节超过 2 GiB
# 就溢出。这条契约必须覆盖"省了 2.9 GB"这个真实输入，否则补丁很容易退回原写法。
$savingsText = $videoText
$savingsFn = @($videoSources | ForEach-Object {
    (Get-Ast $_).FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq "Get-VerifiedSavings"
    }, $true)
}) | Select-Object -First 1
if ($null -ne $savingsFn) {
    try {
        . ([scriptblock]::Create($savingsFn.Extent.Text))
        $bigSaved = Get-VerifiedSavings -SourceBytes ([double]3564707531) -OutputBytes ([double]635755468)
        $grown = Get-VerifiedSavings -SourceBytes ([double]100) -OutputBytes ([double]250)
        $bigOk = ($bigSaved -eq [double]2928952063)
        $grownOk = ($grown -eq [double]0)
        Add-Result "汇总" "省下超 2 GiB 不溢出" "Get-VerifiedSavings 用 double 重载（实测 2,928,952,063 字节）" $(if ($bigOk) { "= $bigSaved" } else { "错误值 $bigSaved" }) $(if ($bigOk) { "PASS" } else { "FAIL" })
        Add-Result "汇总" "变大时钳到 0" "输出大于源时净值为 0，不出现负数" $(if ($grownOk) { "= $grown" } else { "错误值 $grown" }) $(if ($grownOk) { "PASS" } else { "FAIL" })
        $noIntLiteral = $savingsText -notmatch '::Max\(0,\s*\$verified'
        Add-Result "汇总" "批次净值不再用 Int32 字面量" "本批净值两处都走 Get-VerifiedSavings" $(if ($noIntLiteral) { "无残留" } else { "仍有 [math]::Max(0,\$verified…)" }) $(if ($noIntLiteral) { "PASS" } else { "FAIL" })
    } catch {
        Add-Result "汇总" "省下超 2 GiB 不溢出" "Get-VerifiedSavings 可执行" $_.Exception.Message "FAIL"
        Add-Result "汇总" "变大时钳到 0" "Get-VerifiedSavings 可执行" $_.Exception.Message "FAIL"
        Add-Result "汇总" "批次净值不再用 Int32 字面量" "本批净值两处都走 Get-VerifiedSavings" $_.Exception.Message "FAIL"
    }
} else {
    Add-Result "汇总" "省下超 2 GiB 不溢出" "Compress-Video.ps1 定义 Get-VerifiedSavings" "未找到函数" "FAIL"
    Add-Result "汇总" "变大时钳到 0" "Compress-Video.ps1 定义 Get-VerifiedSavings" "未找到函数" "FAIL"
    Add-Result "汇总" "批次净值不再用 Int32 字面量" "本批净值两处都走 Get-VerifiedSavings" "未找到函数" "FAIL"
}

# ----------------------------------------------
# 14. 封面流与参数作用域（V3.24.0）
# ----------------------------------------------
# 真机翻车点（Commit 2 端到端首次跑就撞上）：New-FfmpegArgs 里只要漏一处不限流的 -c:v，
# 它会覆盖后面的 -c:v:1 copy，封面被重编成 hevc，mp4 直接报
# "Could not find tag for codec hevc in stream #2"。所以这里断言的不是"有没有封面参数"，
# 而是"主视频专属选项一条都不许出现在不限流形态"。
$argsFn = @($videoSources | ForEach-Object {
    (Get-Ast $_).FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq "New-FfmpegArgs"
    }, $true)
}) | Select-Object -First 1
if ($null -ne $argsFn) {
    $argsFnText = $argsFn.Extent.Text
    $unscopedTokens = @([regex]::Matches($argsFnText, '"(?<opt>-(?:c:v|pix_fmt|profile:v|tag:v|vf|color_range|color_primaries|color_trc|colorspace|fps_mode))"') | ForEach-Object { $_.Groups['opt'].Value } | Select-Object -Unique)
    Add-Result "封面作用域" "主视频选项一律限流到 v:0" '不存在不限流的 -c:v/-pix_fmt/-profile:v/-tag:v/-vf/-color_*/-fps_mode' $(if ($unscopedTokens.Count -eq 0) { "全部限域" } else { "不限流：$($unscopedTokens -join ' ')；会把 -c:v:1 copy 覆盖掉" }) $(if ($unscopedTokens.Count -eq 0) { "PASS" } else { "FAIL" })
    $requiredScoped = @('-c:v:0','-pix_fmt:v:0','-profile:v:0','-tag:v:0','-filter:v:0','-color_range:v:0','-color_primaries:v:0','-color_trc:v:0','-colorspace:v:0','-fps_mode:v:0')
    $missingScoped = @($requiredScoped | Where-Object { $argsFnText -notmatch [regex]::Escape('"' + $_ + '"') })
    # 两个编码器分支各有一处 -c:v:0；只有一处说明另一条分支还在用旧的 -c:v。
    $encoderKeyCount = ([regex]::Matches($argsFnText, [regex]::Escape('"-c:v:0"'))).Count
    $scopedOk = $missingScoped.Count -eq 0 -and $encoderKeyCount -ge 2
    Add-Result "封面作用域" "限域项齐全且两条编码器分支都改到" '10 个 :v:0 选项齐全，"-c:v:0" ≥ 2 处' $(if ($scopedOk) { "齐全（-c:v:0 出现 $encoderKeyCount 次）" } else { "缺：$($missingScoped -join ' ')；-c:v:0 出现 $encoderKeyCount 次" }) $(if ($scopedOk) { "PASS" } else { "FAIL" })
    # 顺序即语义：封面 map 排在所有音频/字幕 map 之后，v:0 才是主视频、v:1 才是封面。
    $coverIdx = $argsFnText.IndexOf('$ffArgs.Add("-disposition:v:1")')
    $audioMapIdx = $argsFnText.IndexOf('for ($i=0; $i -lt $audioStreams.Count; $i++)')
    $subMapIdx = $argsFnText.IndexOf('for ($i=0; $i -lt $subStreams.Count; $i++)')
    $orderOk = $coverIdx -gt 0 -and $coverIdx -gt $audioMapIdx -and $coverIdx -gt $subMapIdx -and $argsFnText -match '"-c:v:1"'
    Add-Result "封面作用域" "封面 map 排在音频/字幕之后" 'disposition:v:1 晚于音频与字幕映射循环，且带 -c:v:1 copy' $(if ($orderOk) { "封面块偏移 $coverIdx（音频 $audioMapIdx / 字幕 $subMapIdx）" } else { "顺序或 copy 缺失（封面 $coverIdx / 音频 $audioMapIdx / 字幕 $subMapIdx）" }) $(if ($orderOk) { "PASS" } else { "FAIL" })
} else {
    Add-Result "封面作用域" "主视频选项一律限流到 v:0" "Compress-Video.ps1 定义 New-FfmpegArgs" "未找到函数" "FAIL"
    Add-Result "封面作用域" "限域项齐全且两条编码器分支都改到" "Compress-Video.ps1 定义 New-FfmpegArgs" "未找到函数" "FAIL"
    Add-Result "封面作用域" "封面 map 排在音频/字幕之后" "Compress-Video.ps1 定义 New-FfmpegArgs" "未找到函数" "FAIL"
}

# ----------------------------------------------
# 日志落点契约（V3.25.15）：三个引擎都能被指定落点，默认不再写 _logs
# ----------------------------------------------
$imageSources = @($imageScript) + @(Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'lib\image') -Filter '*.ps1' -File | Sort-Object Name | ForEach-Object { $_.FullName })
$imageText = Get-MergedScriptText $imageScript "lib\image"
$audioScript = Join-Path $RepoRoot "Compress-Audio.ps1"
$audioText = if (Test-Path -LiteralPath $audioScript -PathType Leaf) { Get-MergedScriptText $audioScript "lib\audio" } else { "" }
$videoHasLogDir = $videoText -match '\[string\]\$LogDirectory'
$imageHasLogDir = $imageText -match '\[string\]\$LogDirectory'
# 音频保留旧参数名，靠 Alias 让 -LogDirectory 也能用；老命令行因此不用改
$audioHasLogDir = ($audioText -match '\[string\]\$LogDir') -and ($audioText -match "\[Alias\('LogDirectory'\)\]")
Add-Result "日志落点" "三个引擎都接受 -LogDirectory" '视频/图片声明 [string]$LogDirectory，音频以 Alias(LogDirectory) 暴露' "video=$videoHasLogDir image=$imageHasLogDir audio=$audioHasLogDir" $(if ($videoHasLogDir -and $imageHasLogDir -and $audioHasLogDir) { "PASS" } else { "FAIL" })

$noOutputLogs = @('Compress-Video.ps1','Compress-Image.ps1','Compress-Audio.ps1' | Where-Object {
        $body = Get-Content -LiteralPath (Join-Path $RepoRoot $_) -Raw
        $body -match 'Join-Path\s+\$script:OutputRoot\s+"?_logs"?' -or $body -match 'Join-Path\s+\$OutputPath\s+''?_logs''?'
    })
Add-Result "日志落点" "默认落点不再是 <输出根>\_logs" '三个引擎都没有 Join-Path <输出根> "_logs" 的默认分支' $(if ($noOutputLogs.Count -eq 0) { "已移除" } else { "仍存在：$($noOutputLogs -join ', ')" }) $(if ($noOutputLogs.Count -eq 0) { "PASS" } else { "FAIL" })

$defaultRootOk = ($videoText -match 'FFmpegBatchEncoder') -and ($videoText -match 'LocalApplicationData') -and
                 ($imageText -match 'FFmpegBatchEncoder') -and ($audioText -match 'FFmpegBatchEncoder')
Add-Result "日志落点" "默认根是用户级日志根" '三个引擎都用 LocalApplicationData\FFmpegBatchEncoder\logs' $(if ($defaultRootOk) { "一致" } else { "有脚本未用默认根" }) $(if ($defaultRootOk) { "PASS" } else { "FAIL" })

$fallbackOk = ($videoText -match 'ffmpeg-batch-encoder-plan-') -and ($videoText -match 'log-dir-fallback') -and
              ($imageText -match 'ffmpeg-batch-encoder-image-logs-') -and ($audioText -match 'ffmpeg-batch-encoder-audio-logs-')
Add-Result "日志落点" "建不出来时降级到临时目录并留痕" '三个引擎都有 %TEMP% 降级路径，视频写 log-dir-fallback 事件' $(if ($fallbackOk) { "齐全" } else { "缺降级或事件" }) $(if ($fallbackOk) { "PASS" } else { "FAIL" })

$runnerPath = Join-Path $RepoRoot "queue\src\Fbe.Queue.Core\EngineRunner.cs"
$argBuilderPath = Join-Path $RepoRoot "queue\src\Fbe.Queue.Core\EngineArgumentBuilder.cs"
$runnerOk = $false
if ((Test-Path -LiteralPath $runnerPath -PathType Leaf) -and (Test-Path -LiteralPath $argBuilderPath -PathType Leaf)) {
    # V3.29.126 Phase 2：命令行拼装（含 -LogDirectory）拆到 EngineArgumentBuilder.cs，契约按两份合并文本检查。
    $runnerText = (Get-Content -LiteralPath $runnerPath -Raw) + "`n" + (Get-Content -LiteralPath $argBuilderPath -Raw)
    # V3.29.12：日志目录改成"派发时取一次、传进 BuildArguments"，变量名从 _logDir 变成局部 jobLogDir。
    # 契约锁的是"引擎日志落 <logDir>\jobs\<jobId>"和"调用方把这一次的目录传进去"，不锁变量名。
    $runnerOk = ($runnerText -match '"\-LogDirectory"') -and
                ($runnerText -match 'Path\.Combine\(\w+, "jobs", jobId\)') -and
                ($runnerText -match 'BuildArguments\([^)]*jobLogDir\)')
}
Add-Result "日志落点" "队列按 job 指定引擎日志目录" 'EngineRunner 传 -LogDirectory <logDir>\jobs\<jobId>' $(if ($runnerOk) { "已接线" } else { "未接线" }) $(if ($runnerOk) { "PASS" } else { "FAIL" })

# ----------------------------------------------
# 15. 跳过判定顺序（V3.29.146）
# ----------------------------------------------
# idet 探测对未声明 field_order 的源最多起 3 次 ffmpeg 解码（每次 2 秒窗口），而 -SkipExistingHEVC
# 下本来就注定跳过的 HEVC 源不该先白解码一遍：参数完整性、缩放计算、HEVC 跳过都已前移到
# "$fieldOrder = ..." 与 idet 探测循环之前。这里用 Invoke-One 函数体的文本偏移钉住顺序，
# 防止后续重构把 HEVC 跳过搬回探测之后；同时确认判定仍带 -not $needScale（4K 降档不能被跳过）。
$invokeOnePath = Join-Path $RepoRoot "lib\video\VideoRunner.ps1"
$invokeOneFn = $null
if (Test-Path -LiteralPath $invokeOnePath -PathType Leaf) {
    $invokeOneFn = @((Get-Ast $invokeOnePath).FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq "Invoke-One"
    }, $true)) | Select-Object -First 1
}
if ($null -ne $invokeOneFn) {
    $invokeOneText = $invokeOneFn.Extent.Text
    $hevcSkipIdx = $invokeOneText.IndexOf('if ($SkipExistingHEVC -and -not $needScale')
    $fieldOrderIdx = $invokeOneText.IndexOf('$fieldOrder = [string](Get-ObjectField $v "field_order" "unknown")')
    $idetLoopIdx = $invokeOneText.IndexOf('foreach ($offset in (Get-InterlaceProbeOffsets')
    $skipBeforeProbe = $hevcSkipIdx -gt 0 -and $fieldOrderIdx -gt 0 -and $idetLoopIdx -gt 0 -and $hevcSkipIdx -lt $fieldOrderIdx -and $hevcSkipIdx -lt $idetLoopIdx
    Add-Result "跳过顺序" "HEVC 跳过判定先于场序读取与 idet 探测" '-SkipExistingHEVC 判定（带 -not $needScale）出现在 $fieldOrder 赋值与 idet 探测循环之前' $(if ($skipBeforeProbe) { "HEVC跳过=$hevcSkipIdx < fieldOrder=$fieldOrderIdx / idet=$idetLoopIdx" } else { "顺序倒退或锚点缺失（HEVC跳过=$hevcSkipIdx / fieldOrder=$fieldOrderIdx / idet=$idetLoopIdx）" }) $(if ($skipBeforeProbe) { "PASS" } else { "FAIL" })
} else {
    Add-Result "跳过顺序" "HEVC 跳过判定先于场序读取与 idet 探测" "lib\video\VideoRunner.ps1 定义 Invoke-One" "未找到函数" "FAIL"
}

# ----------------------------------------------
# 汇总
# ----------------------------------------------
$pass = @($script:Results | Where-Object Verdict -eq "PASS").Count
$warn = @($script:Results | Where-Object Verdict -eq "WARN").Count
$fail = @($script:Results | Where-Object Verdict -eq "FAIL").Count
$skip = @($script:Results | Where-Object Verdict -eq "SKIP").Count

Write-Host ""
$script:Results | Select-Object Area,Check,Expected,Actual,Verdict | Format-Table -Wrap -AutoSize

foreach ($row in $script:Results) {
    $color = switch ($row.Verdict) {
        "PASS" { "Green" }
        "WARN" { "Yellow" }
        "FAIL" { "Red" }
        default { "Gray" }
    }
    Write-Host ("[{0}] {1} / {2}" -f $row.Verdict, $row.Area, $row.Check) -ForegroundColor $color
    if ($row.Verdict -ne "PASS") { Write-Host ("       期望：{0}`n       实测：{1}" -f $row.Expected, $row.Actual) -ForegroundColor $color }
}

# 计数自校验：本文件的断言写在 if/else 与 foreach 里，静态行数不等于运行条数，
# 所以运行完拿 TEST-COUNT 对一次实际条数；不相等说明文档里的"N 项"已经过期。
$declaredCount = [int][regex]::Match((Get-Content -LiteralPath $PSCommandPath -Raw), '(?m)^#\s*TEST-COUNT:\s*(\d+)\s*$').Groups[1].Value
if ($script:Results.Count -ne $declaredCount) {
    $fail++
    Write-Host ("[FAIL] 计数 / TEST-COUNT {0} ≠ 实际 {1} 项" -f $declaredCount, $script:Results.Count) -ForegroundColor Red
}

Write-Host ""
Write-Host ("媒体契约检验：PASS {0} / WARN {1} / FAIL {2} / SKIP {3}（共 {4} 项）" -f $pass, $warn, $fail, $skip, $script:Results.Count) -ForegroundColor $(if ($fail -gt 0) { "Red" } elseif ($warn -gt 0) { "Yellow" } else { "Green" })

if ($OutputJson) {
    $parent = Split-Path -Parent $OutputJson
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { [void][IO.Directory]::CreateDirectory($parent) }
    $payload = [ordered]@{
        generatedAt = (Get-Date).ToString("o")
        repoRoot    = $RepoRoot
        summary     = [ordered]@{ pass = $pass; warn = $warn; fail = $fail; skip = $skip; total = $script:Results.Count }
        results     = @($script:Results)
    }
    $payload | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $OutputJson -Encoding UTF8
    Write-Host "结果矩阵：$OutputJson"
}

if ($fail -gt 0) { exit 1 }
exit 0

