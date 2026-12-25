#Requires -Version 7.0
# 文档与代码的一致性契约。上一轮（V3.18.1）是人工审计发现的漂移：README 说"所有脚本带 UTF-8
# BOM"而实际 8 个没有、CODE-MAP 状态表漏了两个版本前就加的状态、参数表漏了 AMF 与温控两组、
# README 测试清单漏了两个脚本。人工审计会忘，静态契约不会：这个测试把四类事实两两对齐，
# 秒级完成，不调用 FFmpeg/libvips。
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$repo = $PSScriptRoot
$readmePath = Join-Path $repo "README.md"
$mapPath = Join-Path $repo "docs\CODE-MAP.md"
$versionPath = Join-Path $repo "VERSION.txt"
$changelogPath = Join-Path $repo "CHANGELOG.md"
$videoPath = Join-Path $repo "Compress-Video.ps1"
$imagePath = Join-Path $repo "Compress-Image.ps1"
foreach ($required in @($readmePath, $mapPath, $versionPath, $changelogPath, $videoPath, $imagePath)) {
    if (-not (Test-Path -LiteralPath $required -PathType Leaf)) { throw "缺少文件：$required" }
}

$readme = Get-Content -LiteralPath $readmePath -Raw
$map = Get-Content -LiteralPath $mapPath -Raw
$mapLines = Get-Content -LiteralPath $mapPath
$version = Get-Content -LiteralPath $versionPath -Raw
$changelog = Get-Content -LiteralPath $changelogPath -Raw
$videoModuleDir = Join-Path $repo "lib\video"
$videoModuleFiles = @()
if (Test-Path -LiteralPath $videoModuleDir -PathType Container) {
    $videoModuleFiles = @(Get-ChildItem -LiteralPath $videoModuleDir -Filter "*.ps1" -File | Sort-Object Name)
}
# V3.29.124：视频引擎按职责拆成 lib\video\*.ps1，入口脚本只负责装载与主流程；状态、事件与函数定义都在合起来的文本里找。
$videoText = (@(Get-Content -LiteralPath $videoPath -Raw) + @($videoModuleFiles | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw })) -join "`n"

$passed = 0
$failures = New-Object System.Collections.Generic.List[string]
function Assert-That([bool]$Condition, [string]$Label, [string]$Detail) {
    if ($Condition) {
        $script:passed++
        Write-Host "[PASS] $Label"
    } else {
        $script:failures.Add("$Label：$Detail")
        Write-Host "[FAIL] $Label — $Detail"
    }
}

function Get-SectionLines([string[]]$Lines, [string]$HeadingPattern) {
    # 取某个 ## 标题之后、下一个 ## 之前的所有行，避免把别的表当成这张表。
    $start = -1
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i] -match $HeadingPattern) { $start = $i; break }
    }
    if ($start -lt 0) { return @() }
    $end = $Lines.Count
    for ($i = $start + 1; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i] -match '^## ') { $end = $i; break }
    }
    return @($Lines[$start..($end - 1)])
}

function Get-ParamNames([string]$Path) {
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    $block = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.ParamBlockAst] }, $true) | Select-Object -First 1
    if (-not $block) { return @() }
    return @($block.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
}

function Get-ParamSurface([string]$Path) {
    # V3.29.64：参数表要对账，除了真实参数名还要认 [Alias]——脚本里 `[Alias('LogDirectory')]$LogDir`
    # 这种写法下，用户写 -LogDirectory 确实能跑，文档写别名不算错。
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    $block = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.ParamBlockAst] }, $true) | Select-Object -First 1
    if (-not $block) { return $null }
    $names = New-Object System.Collections.Generic.List[string]
    $aliases = New-Object System.Collections.Generic.List[string]
    foreach ($parameter in $block.Parameters) {
        $names.Add($parameter.Name.VariablePath.UserPath)
        foreach ($attribute in $parameter.Attributes) {
            if ($attribute -isnot [System.Management.Automation.Language.AttributeAst]) { continue }
            if ($attribute.TypeName.Name -ne 'Alias') { continue }
            foreach ($argument in $attribute.PositionalArguments) {
                if ($argument -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
                    $aliases.Add($argument.Value)
                }
            }
        }
    }
    return [pscustomobject]@{ Names = @($names); Aliases = @($aliases) }
}

# ----------------------------------------------
# 1. 编码：README 声称所有 .ps1 都是 UTF-8 BOM
# ----------------------------------------------
$ps1Files = @(Get-ChildItem -LiteralPath $repo -Filter "*.ps1" -File)
# lib\ 下的公共库也是运行时脚本（三个引擎都点源它），缺 BOM 在某些环境下会按 ANSI 解码中文注释。
$libDir = Join-Path $repo "lib"
if (Test-Path -LiteralPath $libDir -PathType Container) {
    $ps1Files += @(Get-ChildItem -LiteralPath $libDir -Filter "*.ps1" -File -Recurse)
}
$noBom = @()
foreach ($file in $ps1Files) {
    $bytes = [System.IO.File]::ReadAllBytes($file.FullName)
    $hasBom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    if (-not $hasBom) { $noBom += $file.Name }
}
Assert-That ($ps1Files.Count -gt 0) "编码 / 脚本清单" "仓库根目录没有 .ps1"
Assert-That ($noBom.Count -eq 0) "编码 / UTF-8 BOM 覆盖" ("缺 BOM：" + ($noBom -join ", "))

# ----------------------------------------------
# 2. 参数：代码 ↔ CODE-MAP 参数表，双向
# ----------------------------------------------
$paramSection = @(Get-SectionLines $mapLines '^## 6\. 参数落点')
$docParams = @()
foreach ($line in $paramSection) {
    if ($line -notmatch '^\|') { continue }
    foreach ($m in [regex]::Matches($line, '`(-[A-Za-z][A-Za-z0-9]*)`')) { $docParams += $m.Groups[1].Value.TrimStart('-') }
}
# 参数表里也会写 ffmpeg 自己的开关（`-ss`、`-rc`、`-qp_i`），它们是说明文字而不是脚本参数；
# 本仓库的脚本参数一律 PascalCase，用这个区分，别把 ffmpeg 旗标当成漏文档。
$docParams = @($docParams | Where-Object { $_ -cmatch '^[A-Z]' } | Sort-Object -Unique)
$videoParams = @(Get-ParamNames $videoPath)
$imageParams = @(Get-ParamNames $imagePath)
Assert-That ($docParams.Count -gt 10) "参数 / 参数表可解析" "从 §6 只解析到 $($docParams.Count) 个参数，表结构可能变了"

$undocumented = @($videoParams | Where-Object { $docParams -notcontains $_ })
Assert-That ($undocumented.Count -eq 0) "参数 / 视频脚本参数都在 CODE-MAP §6" ("未收录：" + ($undocumented -join ", "))

$phantom = @($docParams | Where-Object { $videoParams -notcontains $_ -and $imageParams -notcontains $_ })
Assert-That ($phantom.Count -eq 0) "参数 / CODE-MAP 参数都有对应参数" ("文档有、两处代码都没有：" + ($phantom -join ", "))

# ----------------------------------------------
# 3. 状态枚举：代码 ↔ CODE-MAP 状态表
# ----------------------------------------------
$statusSection = @(Get-SectionLines $mapLines '^## 5\. 状态与跳过原因')
$docStatuses = @()
foreach ($line in $statusSection) {
    $m = [regex]::Match($line, '^\|\s*`([A-Z][A-Z0-9_]+)`')
    if ($m.Success) { $docStatuses += $m.Groups[1].Value }
}
$docStatuses = @($docStatuses | Sort-Object -Unique)
$codeStatuses = @([regex]::Matches($videoText, '"(SKIPPED_[A-Z0-9_]+|SUCCESS|FAILED|PLANNED|ABORTED)"') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
Assert-That ($docStatuses.Count -gt 5) "状态 / 状态表可解析" "从 §5 只解析到 $($docStatuses.Count) 个状态"

$statusMissingInDoc = @($codeStatuses | Where-Object { $docStatuses -notcontains $_ })
Assert-That ($statusMissingInDoc.Count -eq 0) "状态 / 代码状态都在 CODE-MAP §5" ("未收录：" + ($statusMissingInDoc -join ", "))
$statusMissingInCode = @($docStatuses | Where-Object { $codeStatuses -notcontains $_ })
Assert-That ($statusMissingInCode.Count -eq 0) "状态 / 文档状态都有代码出处" ("文档有、代码没有：" + ($statusMissingInCode -join ", "))

# ----------------------------------------------
# 4. 测试清单：磁盘 ↔ README ↔ CODE-MAP
# ----------------------------------------------
$testFiles = @(Get-ChildItem -LiteralPath $repo -Filter "Test-*.ps1" -File | ForEach-Object { $_.Name } | Sort-Object)
Assert-That ($testFiles.Count -gt 10) "测试 / 清单非空" "只找到 $($testFiles.Count) 个测试脚本"
$testsMissingReadme = @($testFiles | Where-Object { $readme -notmatch [regex]::Escape($_) })
Assert-That ($testsMissingReadme.Count -eq 0) "测试 / README 收录全部测试" ("未收录：" + ($testsMissingReadme -join ", "))
$testsMissingMap = @($testFiles | Where-Object { $map -notmatch [regex]::Escape($_) })
Assert-That ($testsMissingMap.Count -eq 0) "测试 / CODE-MAP 收录全部测试" ("未收录：" + ($testsMissingMap -join ", "))
$docTests = @([regex]::Matches(($readme + $map), 'Test-[A-Za-z0-9-]+\.ps1') | ForEach-Object { $_.Value } | Sort-Object -Unique)
$phantomTests = @($docTests | Where-Object { $testFiles -notcontains $_ })
Assert-That ($phantomTests.Count -eq 0) "测试 / 文档提到的测试都在磁盘上" ("文档有、磁盘无：" + ($phantomTests -join ", "))

# ----------------------------------------------
# 5. 版本：VERSION.txt ↔ README 标题 ↔ CHANGELOG 顶部
# ----------------------------------------------
$vVersion = [regex]::Match($version, '(?m)^Package version:\s*([0-9]+\.[0-9]+\.[0-9]+)').Groups[1].Value
$readmeVersion = [regex]::Match($readme, '(?m)^# .*—\s*V([0-9]+\.[0-9]+\.[0-9]+)').Groups[1].Value
$changelogVersion = [regex]::Match($changelog, '(?m)^## V([0-9]+\.[0-9]+\.[0-9]+)').Groups[1].Value
Assert-That ($vVersion -ne "") "版本 / VERSION.txt 可解析" "找不到 Package version"
Assert-That ($readmeVersion -eq $vVersion) "版本 / README 标题与 VERSION 一致" ("README=$readmeVersion VERSION=$vVersion")
Assert-That ($changelogVersion -eq $vVersion) "版本 / CHANGELOG 顶部与 VERSION 一致" ("CHANGELOG=$changelogVersion VERSION=$vVersion")
$consistencyLine = $version -match ("(?m)^Consistency \(V" + [regex]::Escape($vVersion) + "\):")
Assert-That $consistencyLine "版本 / VERSION 有当前版本说明段" "缺少 Consistency (V$vVersion) 行"

# ----------------------------------------------
# 6. 事件名：Write-Log 的事件标识必须是 kebab-case
# ----------------------------------------------
$eventTokens = @()
foreach ($m in [regex]::Matches($videoText, '"(?:INFO|WARN|ERROR|DEBUG)"\s+"([^"]+)"')) { $eventTokens += $m.Groups[1].Value }
# 事件名是第 4 个位置参数（消息、级别之后），别把日志正文里的短语算进来：只认形如
# 小写字母开头、由小写字母/数字/连字符组成、且不含空格的短串，再排除明显是中文或路径的值。
$badEvents = @($eventTokens | Where-Object { $_ -cnotmatch '^[a-z][a-z0-9-]*$' } | Sort-Object -Unique)
Assert-That ($badEvents.Count -eq 0) "事件 / 事件标识为 kebab-case" ("不规范：" + ($badEvents -join ", "))

# 6.1 文档里写的事件名必须在源码里存在（V3.29.76）。只查这一向：文档 → 代码。
# 反向（代码 → 文档）刻意不做：三个引擎加队列共有 150 多个事件标识，其中一大半是内部诊断
# （worker-row-* / swallowed-exception / native-stdout-truncated / keep-awake-on），逐个写进
# 文档只会把文档变成日志字典。用户真正需要的是"文档里讲的序列别是编的"。
# 代码侧取"字面量在 .ps1 / .cs / .json 里出现过"，而不是按某个调用形态抓：发事件至少有四种
# 写法（Write-Log 的第三/四位置参数、Write-QueueProgress -Stage、AppendEvent("x")、由变量
# 传名），按形态抓必漏，漏了就是假红——假红比不查更坏。
# 文档侧只认反引号里整词的 kebab 串：`queue-events.jsonl` 这种带点的整串取不进来，
# 不会把文件名误当事件名。实测抓出 3 个幽灵（图片方案文档把视频的事件序列照抄过去）。
$eventDocFiles = @('README.md', 'queue\README.md') +
    @(Get-ChildItem -LiteralPath (Join-Path $repo 'docs') -Filter *.md -File | ForEach-Object { 'docs\' + $_.Name })
$eventDocTokens = @()
foreach ($eventDocFile in $eventDocFiles) {
    $eventDocPath = Join-Path $repo $eventDocFile
    if (-not (Test-Path -LiteralPath $eventDocPath -PathType Leaf)) { continue }
    foreach ($eventDocLine in Get-Content -LiteralPath $eventDocPath) {
        if ($eventDocLine -notmatch '事件|event') { continue }
        foreach ($eventTokenMatch in [regex]::Matches($eventDocLine, '`([a-z0-9]+(?:-[a-z0-9]+)+)`')) {
            $eventDocTokens += $eventTokenMatch.Groups[1].Value
        }
    }
}
$eventDocTokens = @($eventDocTokens | Sort-Object -Unique)
# 源码侧也一次性抽成集合（8 MB 文本上逐个 token 正则扫一遍要十几秒，抽成集合后只扫一次）。
# 只读真正的源：根目录与 lib 下的 .ps1、queue/src 下的 .cs、根与 queue 的 .json。
# 整仓 -Recurse 会把 queue/bin 的构建产物和测试现场（out-probe/）一起扫进来——既慢又脏。
$eventSourceFiles = @(@(Get-ChildItem -LiteralPath $repo -Filter *.ps1 -File) +
    @(Get-ChildItem -LiteralPath (Join-Path $repo 'lib') -Filter *.ps1 -File -Recurse) +
    @(Get-ChildItem -LiteralPath (Join-Path $repo 'queue\src') -Recurse -Filter *.cs -File) +
    @(Get-ChildItem -LiteralPath $repo -Filter *.json -File) +
    @(Get-ChildItem -LiteralPath (Join-Path $repo 'queue') -Filter *.json -File))
$eventSourceText = (@($eventSourceFiles | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join "`n")
$eventSourceTokens = [System.Collections.Generic.HashSet[string]]::new()
foreach ($sourceTokenMatch in [regex]::Matches($eventSourceText, '[a-z0-9]+(?:-[a-z0-9]+)+')) {
    [void]$eventSourceTokens.Add($sourceTokenMatch.Value)
}
$eventGhosts = @($eventDocTokens | Where-Object { -not $eventSourceTokens.Contains($_) })
Assert-That (($eventDocTokens.Count -gt 40) -and ($eventGhosts.Count -eq 0)) `
    "事件 / 文档里写的事件名在源码里都存在" `
    ("幽灵：" + ($eventGhosts -join "、") + "（文档侧 " + $eventDocTokens.Count + " 个）")

# 6.2 CODE-MAP / ARCHITECTURE 里点名的 PowerShell 函数必须真的定义了（V3.29.77）。
# 这类失效最难自己发现：函数改名或删掉，文档里的 `Get-OutputTarget` 还写着，读文档的人照着找找不到。
# 实测抓出 3 个：`Get-InputSpecs`（图片侧从来没有这个名字，装载的是 `$script:InputSpecs`）、
# `Test-ImageSourceUnchanged`（从未存在，判定实际在 `Get-ResumeDecision` 里）、
# `Quote-WindowsArgument`（V3.29.31 已删除，文档还当现役分区写）。
# 三条排除规则，都写在断言里而不是散在数据里：
#  (a) 文档明确标"已删/已移除"的行不算——讲历史的那行本来就该留（`已删除` 也命中 `已删`）；
#  (b) 同名的 `<名字>.ps1` 存在时按"脚本名"理解（`Search-Logs` 指向 Search-Logs.ps1）；
#  (c) 真 PowerShell 命令（Move-Item 之类）进白名单——文档讲取舍时会提到它们。
$funcNameDocs = @('docs\CODE-MAP.md', 'docs\ARCHITECTURE-V3.30.md')
$funcNameCandidates = @()
foreach ($funcNameDoc in $funcNameDocs) {
    $funcNamePath = Join-Path $repo $funcNameDoc
    if (-not (Test-Path -LiteralPath $funcNamePath -PathType Leaf)) { continue }
    foreach ($funcNameLine in Get-Content -LiteralPath $funcNamePath) {
        if ($funcNameLine -match '已删|已移除') { continue }
        foreach ($funcNameMatch in [regex]::Matches($funcNameLine, '`([A-Z][a-z]+-[A-Z][A-Za-z0-9]+)`')) {
            $funcNameCandidates += $funcNameMatch.Groups[1].Value
        }
    }
}
$funcNameCandidates = @($funcNameCandidates | Sort-Object -Unique)
$definedFunctions = [System.Collections.Generic.HashSet[string]]::new()
foreach ($funcSourceText in @(@(Get-ChildItem -LiteralPath $repo -Filter *.ps1 -File) +
            @(Get-ChildItem -LiteralPath (Join-Path $repo 'lib') -Filter *.ps1 -File -Recurse) |
        ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw })) {
    foreach ($funcDefMatch in [regex]::Matches($funcSourceText, '(?m)^\s*function\s+([A-Za-z][\w-]+)')) {
        [void]$definedFunctions.Add($funcDefMatch.Groups[1].Value)
    }
}
$funcNameBuiltins = @('Add-Content', 'Add-Type', 'Clear-Content', 'Copy-Item', 'Get-ChildItem', 'Get-Content',
    'Get-Date', 'Get-Item', 'Get-ItemProperty', 'Invoke-Expression', 'Join-Path', 'Measure-Command', 'Move-Item',
    'New-Item', 'Out-File', 'Out-Null', 'Remove-Item', 'Rename-Item', 'Select-Object', 'Set-Content', 'Set-Item',
    'Set-StrictMode', 'Sort-Object', 'Split-Path', 'Start-Process', 'Stop-Process', 'Test-Path', 'Where-Object',
    'Write-Error', 'Write-Host', 'Write-Output', 'Write-Warning')
$funcNameGhosts = @($funcNameCandidates | Where-Object {
        (-not $definedFunctions.Contains($_)) -and
        ($funcNameBuiltins -notcontains $_) -and
        (-not (Test-Path -LiteralPath (Join-Path $repo ($_ + '.ps1')) -PathType Leaf)) })
Assert-That (($funcNameCandidates.Count -gt 60) -and ($funcNameGhosts.Count -eq 0)) `
    "文档 / CODE-MAP 点名的 PowerShell 函数都定义了" `
    ("找不到定义：" + ($funcNameGhosts -join "、") + "（候选 " + $funcNameCandidates.Count + " 个）")

# 6.3 同一件事的 C# 侧：CODE-MAP 里 `Type.Member` 形态的引用，前缀类型要在 queue/src 里
# 声明过（class/record/struct/enum/interface），成员名要在 C# 源码里出现过（V3.29.78）。
# 只查"存不存在"，不查签名——签名要编译期才说得清，静态硬判必假红。
# 4 个前缀是 BCL 或 JSON 契约里的名字，不是 queue 的类型，白名单里写明理由：
#   File / ProcessStartInfo —— BCL；Application —— WPF 剪贴板；Entry —— 引擎 worker 作业里的条目，是 JSON 字段不是类。
$csharpTypeText = (@(Get-ChildItem -LiteralPath (Join-Path $repo 'queue\src') -Recurse -Filter *.cs -File |
            ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join "`n")
$csharpTypes = [System.Collections.Generic.HashSet[string]]::new()
foreach ($csharpTypeMatch in [regex]::Matches($csharpTypeText, '(?m)^\s*(?:public|internal|private|sealed|static|abstract|partial|readonly|\s)*\s*(?:class|record|struct|enum|interface)\s+([A-Za-z_]\w*)')) {
    [void]$csharpTypes.Add($csharpTypeMatch.Groups[1].Value)
}
$csharpPrefixWhitelist = @('File', 'ProcessStartInfo', 'Application', 'Entry')
$csharpMemberRefs = @([regex]::Matches($map, '`([A-Z][A-Za-z0-9]+\.[A-Z][A-Za-z0-9]+)`') |
        ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
$csharpBadRefs = @($csharpMemberRefs | Where-Object {
        $csharpParts = $_ -split '\.'
        if ($csharpPrefixWhitelist -contains $csharpParts[0]) { return $false }
        if (-not $csharpTypes.Contains($csharpParts[0])) { return $true }
        return ($csharpTypeText -notmatch ('\b' + [regex]::Escape($csharpParts[1]) + '\b'))
    })
Assert-That (($csharpMemberRefs.Count -gt 20) -and ($csharpBadRefs.Count -eq 0)) `
    "文档 / CODE-MAP 点名的 C# 类型与成员都在 queue/src 里" `
    ("找不到：" + ($csharpBadRefs -join "、") + "（候选 " + $csharpMemberRefs.Count + " 个）")

# ----------------------------------------------
# 7. 测试计数：脚本里的 TEST-COUNT ↔ README / CODE-MAP 的"N 项"
# ----------------------------------------------
# 只对"断言数与文档数字"负责，不重跑测试。数字的唯一出处是各测试脚本顶部的
# `# TEST-COUNT: N`；静态行数只在"一条断言一行、无分支"时才等于运行数，
# Test-Media-Contract 的断言写在 if/else 与 foreach 里（静态 65 行 → 运行 57 项），
# 所以对它的静态计数只报告、不判等。
$countedTests = @(
    @{ Name = "Test-Thumbnail.ps1"; StaticReliable = $true },
    @{ Name = "Test-Manifest-Migration.ps1"; StaticReliable = $true },
    @{ Name = "Test-Resume-Fingerprint.ps1"; StaticReliable = $true },
    @{ Name = "Test-Media-Contract.ps1"; StaticReliable = $false },
    @{ Name = "Test-Queue-Machine-Interface.ps1"; StaticReliable = $true },
    @{ Name = "Test-Queue-History.ps1"; StaticReliable = $false },
    @{ Name = "Test-Manifest-Chain.ps1"; StaticReliable = $false },
    @{ Name = "Test-Publish-Bundle.ps1"; StaticReliable = $true },
    @{ Name = "Test-Repair-LegacyDirs.ps1"; StaticReliable = $true },
    # V3.29.67：先收"离线、秒级、判定确定"的一批；数字按各脚本自己的汇总行/断言调用数核过，
    # 不是从文档抄的（`Test-RepairManifest-Roundtrip` 就是这一轮发现文档还停在 9 项、实际 11 项）。
    @{ Name = "Test-ConvertTo-UtcTicks.ps1"; StaticReliable = $false },
    @{ Name = "Test-Encoder-Fallback.ps1"; StaticReliable = $false },
    @{ Name = "Test-Estimate-Sampling.ps1"; StaticReliable = $false },
    @{ Name = "Test-Image-Filename.ps1"; StaticReliable = $true },
    @{ Name = "Test-NativeArgQuoting.ps1"; StaticReliable = $false },
    @{ Name = "Test-Publish-Atomically.ps1"; StaticReliable = $false },
    @{ Name = "Test-RepairManifest-Roundtrip.ps1"; StaticReliable = $false },
    @{ Name = "Test-Search-Logs.ps1"; StaticReliable = $true },
    # V3.29.79：文档里早就写了项数、却一直没人校验的 11 个。数字全部是**真跑一遍**取回来的
    # （本机 ffmpeg + libvips），不是从文档抄的——`Test-Upload-Fit` 因此从 17/14 两层拆分数
    # 改成 36 的真实总数（19 层 + 17 端到端，原来的 17+14+5 是三个时代的残留）。
    # StaticReliable 只给"断言一行一个、没有分支与循环"的三个；其余静态行数与运行数不等，只比文档与标记。
    @{ Name = "Test-Image-Benchmark.ps1"; StaticReliable = $false },
    @{ Name = "Test-Image-Bmp.ps1"; StaticReliable = $true },
    @{ Name = "Test-Image-Format-Safety.ps1"; StaticReliable = $true },
    @{ Name = "Test-Image-Heif-Avif.ps1"; StaticReliable = $false },
    @{ Name = "Test-Image-Metadata.ps1"; StaticReliable = $false },
    @{ Name = "Test-Image-Regression.ps1"; StaticReliable = $false },
    @{ Name = "Test-Image-Tiff.ps1"; StaticReliable = $false },
    @{ Name = "Test-Image-Timeout.ps1"; StaticReliable = $false },
    @{ Name = "Test-Log-Directory.ps1"; StaticReliable = $false },
    @{ Name = "Test-Stability-Bounds.ps1"; StaticReliable = $false },
    @{ Name = "Test-Upload-Fit.ps1"; StaticReliable = $true },
    # V3.29.86：第二批"离线、能真跑、汇总行里就有项数"的 6 个。数字全部真跑一遍取回，
    # 断言写在循环/分支里（静态行数 ≠ 运行数），所以 StaticReliable 全为 $false：
    # 只比"标记唯一"与"文档数字等于标记"。
    @{ Name = "Test-Engine-Contract.ps1"; StaticReliable = $false },
    @{ Name = "Test-Audio-Routing.ps1"; StaticReliable = $false },
    @{ Name = "Test-Audio-Encode.ps1"; StaticReliable = $false },
    @{ Name = "Test-Hdr-And-Hardware.ps1"; StaticReliable = $false },
    @{ Name = "Test-Interlace-Detection.ps1"; StaticReliable = $false },
    @{ Name = "Test-Gpu-Counters.ps1"; StaticReliable = $false },
    @{ Name = "Test-Audio-Subtitles-Rotation.ps1"; StaticReliable = $false },
    @{ Name = "Test-Benchmark-Profile.ps1"; StaticReliable = $false },
    @{ Name = "Test-Benchmark-Stall.ps1"; StaticReliable = $false },
    @{ Name = "Test-Filename-Punctuation.ps1"; StaticReliable = $false },
    @{ Name = "Test-Interlace-Policy.ps1"; StaticReliable = $false },
    @{ Name = "Test-Probe-Timeout.ps1"; StaticReliable = $false },
    @{ Name = "Test-Profile-Consistency.ps1"; StaticReliable = $false },
    @{ Name = "Test-Stall-Watchdog.ps1"; StaticReliable = $false },
    @{ Name = "Test-Stderr-Streaming.ps1"; StaticReliable = $false },
    @{ Name = "Test-Verify-Timeout.ps1"; StaticReliable = $false },
    @{ Name = "Test-Video-Qp-Grace.ps1"; StaticReliable = $false },
    @{ Name = "Test-Video-Source-Output.ps1"; StaticReliable = $false },
    @{ Name = "Test-Image-Source-Output.ps1"; StaticReliable = $false },
    @{ Name = "Test-Source-Hash-Background.ps1"; StaticReliable = $false },
    # V3.29.131：看门狗采样循环、取消响应与源文件读锁（45 项，断言在循环/分支里，静态行数不可靠）。
    @{ Name = "Test-Watchdog-Cancel-Lock.ps1"; StaticReliable = $false },
    # V3.29.142：编码/校验重叠流水线（40 项，依赖真实 ffmpeg 生成样片与断言在分支里，静态行数不可靠）。
    @{ Name = "Test-Overlap-Verify.ps1"; StaticReliable = $false },
    @{ Name = "Test-Regression.ps1"; StaticReliable = $false },
    @{ Name = "Test-Video-MinGain.ps1"; StaticReliable = $false },
    @{ Name = "Test-Thermal-Guard.ps1"; StaticReliable = $false },
    @{ Name = "Test-Gpu-Util-Guard.ps1"; StaticReliable = $false },
    @{ Name = "Test-Quality-Measure.ps1"; StaticReliable = $true },
    @{ Name = "Test-Fault-Injection.ps1"; StaticReliable = $false },
    @{ Name = "Test-Engine-PathLogic.ps1"; StaticReliable = $false },
    # V3.29.123：测试桩目标框架选择（10 项，Check 写法，静态行数不可靠）与真实卷发布回归（10 项，本机按卷情况可能 SKIP 部分断言）。
    @{ Name = "Test-Stub-TargetFramework.ps1"; StaticReliable = $false },
    @{ Name = "Test-Publish-RealVolume.ps1"; StaticReliable = $false },
    # V3.29.124：视频引擎职责模块拆分边界（16 项，一条断言一行）。
    @{ Name = "Test-Video-Module-Split.ps1"; StaticReliable = $true },
    # V3.29.125 Phase 1：图片/音频/GPU/公共库职责模块拆分边界（14/14/14/15 项，一条断言一行）。
    @{ Name = "Test-Image-Module-Split.ps1"; StaticReliable = $true },
    @{ Name = "Test-Audio-Module-Split.ps1"; StaticReliable = $true },
    @{ Name = "Test-Gpu-Module-Split.ps1"; StaticReliable = $true },
    @{ Name = "Test-Common-Module-Split.ps1"; StaticReliable = $true },
    @{ Name = "Verify-Bundle-OnNewMachine.ps1"; StaticReliable = $false }
)
foreach ($spec in $countedTests) {
    $name = $spec["Name"]
    $path = Join-Path $repo $name
    $text = Get-Content -LiteralPath $path -Raw
    $issues = @()

    $markers = @([regex]::Matches($text, '(?m)^#\s*TEST-COUNT:\s*(\d+)\s*$') | ForEach-Object { [int]$_.Groups[1].Value })
    if ($markers.Count -ne 1) {
        $issues += "TEST-COUNT 标记 $($markers.Count) 个（应为 1）"
    }

    $declared = if ($markers.Count -eq 1) { $markers[0] } else { -1 }

    # 静态行数：Assert-That / Add-Result 的调用行（排除函数定义）。
    $staticCount = [regex]::Matches($text, '(?m)^\s*(?:Assert-That|Add-Result)\s+').Count
    if ($spec["StaticReliable"] -and $declared -ge 0 -and $staticCount -ne $declared) {
        $issues += "静态断言 $staticCount 行 ≠ TEST-COUNT $declared"
    }

    # 文档计数：同一行内、脚本名之后第一次出现的"N 项"。
    $docFound = @()
    foreach ($docPair in @(@{ Label = "README"; Body = $readme }, @{ Label = "CODE-MAP"; Body = $map })) {
        $pattern = [regex]::Escape($name) + '[^\r\n]{0,900}?(\d+)\s*项'
        # 某份文档没写数字不算错（README 的部分条目只描述覆盖面），但只要写了就必须对。
        $hits = @([regex]::Matches($docPair["Body"], $pattern) | ForEach-Object { [int]$_.Groups[1].Value })
        foreach ($h in $hits) {
            $docFound += $h
            if ($declared -ge 0 -and $h -ne $declared) {
                $issues += "$($docPair["Label"]) 写 $h 项，脚本标记 $declared"
            }
        }
    }
    if ($docFound.Count -eq 0) { $issues += "README / CODE-MAP 都没写 '$name' 的项数" }

    Assert-That ($issues.Count -eq 0) ("计数 / {0}" -f $name) ("TEST-COUNT=$declared 静态=$staticCount 文档=" + (($docFound | Sort-Object -Unique) -join "/") + "；" + ($issues -join "；"))
}


# 9.7c 覆盖完整性：除白名单外，每个 Test-*.ps1 都必须有 TEST-COUNT。
# 没有这条，新增测试脚本会悄悄绕过 9.7——标记不写，文档就不用写项数，契约一声不响。
$countedNames = @($countedTests | ForEach-Object { $_["Name"] })
$countExempt = @(
    "Test-Docs-Consistency.ps1",   # 本身就是契约脚本，项数由 9.6 自计数
    "Test-Environment.ps1",        # 环境体检：只打印版本与路径，没有断言
    "Test-Image-Environment.ps1"   # 环境体检：铺图片依赖，没有断言
)
$noCount = @(Get-ChildItem -LiteralPath $repo -Filter "Test-*.ps1" | ForEach-Object { $_.Name } | Where-Object { $countedNames -notcontains $_ -and $countExempt -notcontains $_ })
Assert-That ($noCount.Count -eq 0) "覆盖 / 每个 Test-*.ps1 都有 TEST-COUNT" ("没登记进 countedTests 又不在白名单：" + ($noCount -join ", "))
# ----------------------------------------------
# 8. 队列：SelfTest 项数的单一事实源 ↔ queue/README ↔ CODE-MAP；queue/ 源码要有地图
# ----------------------------------------------
# queue/ 是 C#，既不进 §6 参数表也不进 Test-*.ps1 清单，所以单独建两条契约：
# (a) 自检项数的唯一出处是 SelfTest.cs 的 CoreCheckCount / EngineCheckCount，
#     queue/README 与 CODE-MAP §11 用 `<!-- queue-selftest: core=N engines=M -->` 标记引用它，
#     正文里的"N 项"也必须同值（数字写死不报错，写错了才报）；
# (b) queue/src 下每个 .cs 都必须出现在 CODE-MAP 里，新增文件不许偷偷脱离地图。
$queueReadmePath = Join-Path $repo "queue\README.md"
$selfTestPath = Join-Path $repo "queue\src\Fbe.Tui\SelfTest.cs"
$queueSrcDir = Join-Path $repo "queue\src"
$queueFilesPresent = (Test-Path -LiteralPath $queueReadmePath -PathType Leaf) -and
                     (Test-Path -LiteralPath $selfTestPath -PathType Leaf) -and
                     (Test-Path -LiteralPath $queueSrcDir -PathType Container)

if (-not $queueFilesPresent) {
    Assert-That $false "队列 / 关键文件存在" "缺 queue/README.md、queue/src 或 SelfTest.cs"
} else {
    $selfTestText = Get-Content -LiteralPath $selfTestPath -Raw
    $queueReadme = Get-Content -LiteralPath $queueReadmePath -Raw
    $coreMatch = [regex]::Match($selfTestText, 'public\s+const\s+int\s+CoreCheckCount\s*=\s*(\d+)')
    $engineMatch = [regex]::Match($selfTestText, 'public\s+const\s+int\s+EngineCheckCount\s*=\s*(\d+)')
    $coreDeclared = if ($coreMatch.Success) { [int]$coreMatch.Groups[1].Value } else { -1 }
    $engineDeclared = if ($engineMatch.Success) { [int]$engineMatch.Groups[1].Value } else { -1 }

    $issues = @()
    if ($coreDeclared -lt 0 -or $engineDeclared -lt 0) { $issues += "SelfTest.cs 缺 CoreCheckCount / EngineCheckCount 声明" }

    foreach ($docPair in @(@{ Label = "queue/README"; Body = $queueReadme }, @{ Label = "CODE-MAP"; Body = $map })) {
        $markers = @([regex]::Matches($docPair["Body"], 'queue-selftest:\s*core=(\d+)\s+engines=(\d+)'))
        if ($markers.Count -ne 1) {
            $issues += "$($docPair["Label"]) 的 queue-selftest 标记 $($markers.Count) 个（应为 1）"
            continue
        }
        $mc = [int]$markers[0].Groups[1].Value
        $me = [int]$markers[0].Groups[2].Value
        if ($coreDeclared -ge 0 -and ($mc -ne $coreDeclared -or $me -ne $engineDeclared)) {
            $issues += "$($docPair["Label"]) 标记 core=$mc engines=$me，代码声明 $coreDeclared/$engineDeclared"
        }
    }

    # 正文数字：两份文档里的每种写法都必须落在声明值上（数字写死不报错，写错了才报）。
    # CODE-MAP 以前只查标记、不查正文，"核心 N 项"写错了也不会红。
    if ($coreDeclared -ge 0) {
        # \s 会跨行匹配（"核心" 在行尾、数字在下一行），这里只认同一行内的空白
        $prosePatterns = @(
            '核心逻辑[ \t]*(\d+)[ \t]*项',
            '核心[ \t]*(\d+)[ \t]*项',
            '（(\d+)[ \t]*项核心）',
            '共[ \t]*(\d+)[ \t]*项'
        )
        # CODE-MAP 里别的脚本也写"共 N 项"，只有提到 selftest 的行才是在说队列自检。
        $mapSelftestLines = (@($map -split "`r?`n" | Where-Object { $_ -match 'selftest' }) -join "`n")
        foreach ($docPair in @(@{ Label = "queue/README"; Body = $queueReadme }, @{ Label = "CODE-MAP"; Body = $mapSelftestLines })) {
            foreach ($pattern in $prosePatterns) {
                foreach ($m in [regex]::Matches($docPair["Body"], $pattern)) {
                    $value = [int]$m.Groups[1].Value
                    if ($value -ne $coreDeclared -and $value -ne $engineDeclared) {
                        $issues += "$($docPair["Label"]) 正文写 $value 项（模式 $pattern），与声明 $coreDeclared/$engineDeclared 都不符"
                    }
                }
            }
        }
    }

    Assert-That ($issues.Count -eq 0) "队列 / 自检项数与 SelfTest 声明一致（README + CODE-MAP）" (
        "声明 core=$coreDeclared engines=$engineDeclared；" + ($issues -join "；"))

    $csFiles = @(Get-ChildItem -LiteralPath $queueSrcDir -Recurse -Filter "*.cs" -File |
        Where-Object { $_.FullName -notmatch '\\(obj|bin)\\' } | ForEach-Object { $_.Name } | Sort-Object -Unique)
    $missingInMap = @($csFiles | Where-Object { $map -notmatch [regex]::Escape($_) })
    Assert-That ($csFiles.Count -gt 5 -and $missingInMap.Count -eq 0) "队列 / queue/ 的 C# 源码都在 CODE-MAP" (
        "源码 $($csFiles.Count) 个；未收录：" + ($missingInMap -join ", "))

    Assert-That ($readme -match [regex]::Escape('queue/README.md')) "队列 / 根 README 指向 queue/README.md" (
        "README 没有 queue/README.md 的入口，用户找不到队列前端文档")
    # 适用基线这一行以前没有任何契约：queue/README 写 V3.24.0 而仓库已经 V3.25.13 时，
    # 25/25 照样全绿。基线是"这份文档按哪版引擎接口写的"唯一声明，必须跟着 VERSION.txt 走。
    $baselineMatch = [regex]::Match($queueReadme, '适用基线：仓库 V([0-9]+\.[0-9]+\.[0-9]+)')
    # 续行必须显式：这条曾写成三行独立语句，label/detail 没绑进参数，失败时打印空标签。
    Assert-That ($baselineMatch.Success -and $baselineMatch.Groups[1].Value -eq $vVersion) `
        "队列 / queue/README 的适用基线与 VERSION 一致" `
        ("README 基线=$(if ($baselineMatch.Success) { $baselineMatch.Groups[1].Value } else { '未声明' }) VERSION=$vVersion")
}

# ----------------------------------------------
# 8.1 面向用户的文档：版本声明、结构与选项三方一致
# ----------------------------------------------
# V3.29.19：docs/CLI-AND-TUI-USAGE.md 写着 V3.29.13 而仓库已经 3.29.18，queue/README 里还有一段
# 从选项表误粘进去的音频兜底说明（把一行正文撑成两行、语义断裂），34 项文档契约全绿——因为
# 它们只对账了 queue/README 的"适用基线"一处。下面三条把"任何面向用户的版本声明""结构完整性"
# "参数表 ↔ 帮助 ↔ 解析器"都钉住。

# 8.1.1 版本声明：适用版本 / 适用基线 / 行号基准（同一行内的版本）必须等于 VERSION.txt。
$docVersionProblems = @()
$docFiles = @()
$docFiles += @(Get-ChildItem -LiteralPath $repo -Filter '*.md' -File)
$docFiles += @(Get-ChildItem -LiteralPath (Join-Path $repo 'docs') -Filter '*.md' -File)
$docFiles += @(Get-ChildItem -LiteralPath (Join-Path $repo 'queue') -Filter '*.md' -File)
foreach ($docFile in $docFiles) {
    foreach ($line in @(Get-Content -LiteralPath $docFile.FullName -Encoding UTF8)) {
        if ($line -notmatch '^(适用版本|适用基线|行号基准)[：:]') { continue }
        $found = [regex]::Match($line, 'V?([0-9]+\.[0-9]+\.[0-9]+)')
        if (-not $found.Success) { $docVersionProblems += "$($docFile.Name) 声明行没有版本号" ; continue }
        if ($found.Groups[1].Value -ne $vVersion) {
            $docVersionProblems += "$($docFile.Name)=V$($found.Groups[1].Value)"
        }
    }
}
Assert-That ($docVersionProblems.Count -eq 0) "文档 / 所有适用版本声明与 VERSION 一致" (
    "VERSION=$vVersion；不一致：" + ($docVersionProblems -join "，"))

# 8.1.2 结构完整性：选项表的说明被误粘进正文时，会出现"缩进后以 --选项 开头的行"
# （正文里的选项一律写在句中的反引号里）。另外代码围栏必须成对闭合。
$structureDocs = @('queue\README.md', 'docs\CLI-AND-TUI-USAGE.md', 'docs\QUICKSTART.md',
    'docs\USAGE.md', 'docs\TROUBLESHOOTING.md')
$structureProblems = @()
foreach ($rel in $structureDocs) {
    $docPath = Join-Path $repo $rel
    if (-not (Test-Path -LiteralPath $docPath -PathType Leaf)) { continue }
    $inFence = $false
    $lineNo = 0
    foreach ($line in @(Get-Content -LiteralPath $docPath -Encoding UTF8)) {
        $lineNo++
        if ($line -match '^\s*```') { $inFence = -not $inFence; continue }
        if ($inFence) { continue }
        if ($line -match '^\s+--[a-z][a-z-]*') { $structureProblems += "$rel`:$lineNo 选项行被缩进在正文里" }
    }
    if ($inFence) { $structureProblems += "$rel 代码围栏未闭合" }
}
Assert-That ($structureProblems.Count -eq 0) "文档 / 关键文档结构与代码围栏完整" (
    "问题：" + ($structureProblems -join "；"))

# 8.1.3 选项三方一致：queue/README 选项表里不许有解析器不认识的幽灵选项；
# 解析器里的每个长选项都必须出现在 `fbe-queue help` 的用法文本里（--audio-fallback 就这么漏过一个版本）。
$programPath = Join-Path $repo 'queue\src\Fbe.Tui\Program.cs'
$programText = if (Test-Path -LiteralPath $programPath -PathType Leaf) { Get-Content -LiteralPath $programPath -Raw } else { "" }
$parserOptions = @([regex]::Matches($programText, 'case "(--[a-z-]+)"') |
    ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
$docTableOptions = @([regex]::Matches($queueReadme, '(?m)^\|\s*`--[^\r\n]*') |
    ForEach-Object { [regex]::Matches($_.Value, '--[a-z-]+') } |
    ForEach-Object { $_.Value } | Sort-Object -Unique)
$ghostOptions = @($docTableOptions | Where-Object { $parserOptions -notcontains $_ })
Assert-That ($parserOptions.Count -gt 10 -and $docTableOptions.Count -gt 8 -and $ghostOptions.Count -eq 0) `
    "队列 / 选项表没有解析器不认识的选项" `
    ("解析器 $($parserOptions.Count) 个，表里 $($docTableOptions.Count) 个；幽灵：" + ($ghostOptions -join ", "))

$usageText = [regex]::Match($programText, '(?s)Console\.WriteLine\(\$?"""(.*?)"""\);').Groups[1].Value
$helpMissing = @($parserOptions | Where-Object { $usageText -notmatch [regex]::Escape($_) })
Assert-That ($usageText.Length -gt 500 -and $helpMissing.Count -eq 0) "队列 / 每个选项都出现在 fbe-queue help" (
    "help 缺：" + ($helpMissing -join ", "))

# 8.1.4 反向：解析器认识的每个长选项都得在用户文档里出现过（V3.29.75）。
# 原来只查两个方向——文档表里不许有幽灵选项、每个选项都要在 `fbe-queue help` 里。缺的这条最要命：
# 新加一个选项、help 里写了、文档里没写，用户只能靠 help 或读源码才发现它。实测缺口有 5 个
# （--help / --source / --yes / --keep / --work），前三个是用户真会用到的，已补进 queue/README 的选项表。
$optionDocText = (@(@('queue\README.md', 'docs\CLI-AND-TUI-USAGE.md', 'docs\QUICKSTART.md', 'README.md') |
        ForEach-Object { Join-Path $repo $_ } |
        Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } |
        ForEach-Object { Get-Content -LiteralPath $_ -Raw }) -join "`n")
# 白名单只留给 selftest 自己的开关：它们只对开发者有意义，用法在 `fbe-queue selftest` 那一行里。
$optionDocWhitelist = @('--keep', '--work')
$undocumentedOptions = @($parserOptions | Where-Object {
        ($optionDocWhitelist -notcontains $_) -and
        ($optionDocText -notmatch ('(?<![a-z-])' + [regex]::Escape($_) + '(?![a-z-])')) })
Assert-That (($optionDocText.Length -gt 500) -and ($undocumentedOptions.Count -eq 0)) `
    "队列 / 每个解析器选项都在用户文档里出现过" `
    ("没写：" + ($undocumentedOptions -join "、"))

# ----------------------------------------------
# 9. 三入口快速使用（QUICKSTART）与发布流程：文档 ↔ SelfTest / README / Publish-Queue
# ----------------------------------------------
# 这一页是最容易被抄错的地方：它不在任何契约里的时候，自检计数停在三轮之前、动漫定稿两个
# 版本之后还写着"临时"，而所有静态检查照样全绿。三入口（脚本直调 / CLI / TUI）是用户唯一
# 会照着敲的东西，所以把它的数字与措辞也钉在单一事实源上。
$quickstartPath = Join-Path $repo "docs\QUICKSTART.md"
$quickstart = if (Test-Path -LiteralPath $quickstartPath -PathType Leaf) { Get-Content -LiteralPath $quickstartPath -Raw } else { "" }
$publishPath = Join-Path $repo "Publish-Queue.ps1"

$selfTestSource = if (Test-Path -LiteralPath $selfTestPath -PathType Leaf) { Get-Content -LiteralPath $selfTestPath -Raw } else { "" }
$coreSourceMatch = [regex]::Match($selfTestSource, 'public\s+const\s+int\s+CoreCheckCount\s*=\s*(\d+)')
$engineSourceMatch = [regex]::Match($selfTestSource, 'public\s+const\s+int\s+EngineCheckCount\s*=\s*(\d+)')

# 9.1 QUICKSTART 里的两个 selftest 计数必须等于代码声明（135 / 157 这种数字不再靠人记）。
$quickCore = -1
$quickEngine = -1
$quickProblems = @()
if (-not (Test-Path -LiteralPath $quickstartPath -PathType Leaf)) {
    $quickProblems += "缺少 docs\QUICKSTART.md"
} else {
    foreach ($line in @($quickstart -split "`r?`n" | Where-Object { $_ -match 'selftest' })) {
        $m = [regex]::Match($line, '(\d+)\s*项')
        if (-not $m.Success) { continue }
        $n = [int]$m.Groups[1].Value
        if ($line -match '--engines') {
            if ($quickEngine -ge 0) { $quickProblems += "selftest --engines 写了不止一个数字" } else { $quickEngine = $n }
        } elseif ($quickCore -lt 0) {
            $quickCore = $n
        }
    }
    if ($quickCore -lt 0) { $quickProblems += "没找到核心自检的'N 项核心'" }
    if ($quickEngine -lt 0) { $quickProblems += "没找到 --engines 的'N 项'" }
    if ($coreSourceMatch.Success -and $quickCore -ge 0 -and $quickCore -ne [int]$coreSourceMatch.Groups[1].Value) {
        $quickProblems += "核心写 $quickCore 项，SelfTest 声明 $($coreSourceMatch.Groups[1].Value)"
    }
    if ($engineSourceMatch.Success -and $quickEngine -ge 0 -and $quickEngine -ne [int]$engineSourceMatch.Groups[1].Value) {
        $quickProblems += "--engines 写 $quickEngine 项，SelfTest 声明 $($engineSourceMatch.Groups[1].Value)"
    }
}
Assert-That ($quickProblems.Count -eq 0) "快速使用 / 自检项数与 SelfTest 声明一致" (
    "core=$quickCore engines=$quickEngine；" + ($quickProblems -join "；"))

# 9.2 动漫预设定性：README 已定稿时，QUICKSTART 的模式表不许还写"临时"。
$animeSettled = $readme -match '动漫参数已定稿'
$animeRow = [regex]::Match($quickstart, '(?m)^\|\s*`video-anime`[^\r\n]*$')
$animeProblems = @()
if ($animeSettled -and $animeRow.Success -and $animeRow.Value -match '临时') {
    $animeProblems += "README 写定稿，QUICKSTART 的模式表仍写'临时'"
}
if ($animeSettled -and -not $animeRow.Success) { $animeProblems += "QUICKSTART 模式表找不到 video-anime 行" }
Assert-That ($animeProblems.Count -eq 0) "快速使用 / 动漫定性与 README 一致" ("已定稿=$animeSettled；" + ($animeProblems -join "；"))

# 9.3 文档一致性自身的项数：README 与 QUICKSTART 两处必须同值（单一事实源在 9.5 对账）。
$readmeDocCount = [regex]::Match($readme, 'Test-Docs-Consistency\.ps1[^\r\n]*?(\d+)\s*项断言')
$quickDocCount = [regex]::Match($quickstart, 'Test-Docs-Consistency\.ps1[^\r\n]*?(\d+)\s*项')
$countProblems = @()
if (-not $readmeDocCount.Success) { $countProblems += "README 没写 Test-Docs-Consistency 的项数" }
if (-not $quickDocCount.Success) { $countProblems += "QUICKSTART 没写 Test-Docs-Consistency 的项数" }
if ($readmeDocCount.Success -and $quickDocCount.Success -and
    [int]$readmeDocCount.Groups[1].Value -ne [int]$quickDocCount.Groups[1].Value) {
    $countProblems += "README=$($readmeDocCount.Groups[1].Value)，QUICKSTART=$($quickDocCount.Groups[1].Value)"
}
Assert-That ($countProblems.Count -eq 0) "快速使用 / 文档一致性项数与 README 一致" ($countProblems -join "；")

# 9.4 发布入口：脚本在磁盘上，且 README 有一句话指向它（否则用户只能照手工步骤抄）。
$publishProblems = @()
if (-not (Test-Path -LiteralPath $publishPath -PathType Leaf)) { $publishProblems += "缺 Publish-Queue.ps1" }
if ($readme -notmatch [regex]::Escape('Publish-Queue.ps1')) { $publishProblems += "README 没提 Publish-Queue.ps1" }
Assert-That ($publishProblems.Count -eq 0) "发布 / Publish-Queue.ps1 存在且被 README 收录" ($publishProblems -join "；")


$mediaKindsPath = Join-Path $repo "queue\src\Fbe.Queue.Core\MediaKinds.cs"
if (Test-Path -LiteralPath $mediaKindsPath -PathType Leaf) {
    $mediaKindsText = Get-Content -LiteralPath $mediaKindsPath -Raw
    $csBlock = [regex]::Match($mediaKindsText, '(?s)VideoExtensions\s*=\s*\{(.*?)\};')
    $psBlock = [regex]::Match($videoText, '(?s)\$script:VideoExtensions\s*=\s*@\((.*?)\)')
    $csExt = @()
    $psExt = @()
    if ($csBlock.Success) {
        $csExt = @([regex]::Matches($csBlock.Groups[1].Value, '"([^"]+)"') |
            ForEach-Object { $_.Groups[1].Value.ToLowerInvariant() } | Sort-Object -Unique)
    }
    if ($psBlock.Success) {
        $psExt = @([regex]::Matches($psBlock.Groups[1].Value, '"([^"]+)"') |
            ForEach-Object { $_.Groups[1].Value.ToLowerInvariant() } | Sort-Object -Unique)
    }
    $onlyCs = @($csExt | Where-Object { $psExt -notcontains $_ })
    $onlyPs = @($psExt | Where-Object { $csExt -notcontains $_ })
    Assert-That ($csExt.Count -gt 10 -and $psExt.Count -gt 10 -and $onlyCs.Count -eq 0 -and $onlyPs.Count -eq 0)
        "视频扩展名 / MediaKinds 与 Compress-Video 两份清单一致"
        ("C#=$($csExt.Count) 个，PS=$($psExt.Count) 个；仅 C#：" + ($onlyCs -join ",") + "；仅 PS：" + ($onlyPs -join ","))
} else {
    Assert-That $false "视频扩展名 / MediaKinds 存在" "缺 queue/src/Fbe.Queue.Core/MediaKinds.cs"
}

# 9.6 发布门禁：Publish-Queue 的自检项数必须来自 SelfTest，不许在脚本里写死。
# 写死的那一刻起，加一条断言就会让门禁假失败——而"消除这类不一致"正是 v3.29.6 的目的。
$publishText = if (Test-Path -LiteralPath $publishPath -PathType Leaf) { Get-Content -LiteralPath $publishPath -Raw } else { "" }
$hardcodedPass = @([regex]::Matches($publishText, 'PASS\s+(\d+)\s*/\s*FAIL') | ForEach-Object { $_.Groups[1].Value })
$publishProblems = @()
if ($publishText -notmatch 'CoreCheckCount') { $publishProblems += "Publish-Queue.ps1 没有引用 SelfTest.CoreCheckCount" }
if ($hardcodedPass.Count -gt 0) { $publishProblems += "Publish-Queue.ps1 仍写死 PASS " + ($hardcodedPass -join "/") + " / FAIL" }
Assert-That ($publishProblems.Count -eq 0) "发布 / Publish-Queue 的自检项数来自 SelfTest" ($publishProblems -join "；")

# 9.7 CODE-MAP 的"文档一致性 N 项断言"也要等于 README：9.3 只对齐了 README 与 QUICKSTART，
# CODE-MAP 因此带着 27 项（实际 32）跑过好几个版本，没人发现。
$mapDocCount = [regex]::Match($map, 'Test-Docs-Consistency\.ps1[^\r\n]*?(\d+)\s*项断言')
$mapCountProblems = @()
if (-not $mapDocCount.Success) {
    $mapCountProblems += "CODE-MAP 没写 Test-Docs-Consistency 的项数"
} elseif ($readmeDocCount.Success -and [int]$mapDocCount.Groups[1].Value -ne [int]$readmeDocCount.Groups[1].Value) {
    $mapCountProblems += "CODE-MAP=$($mapDocCount.Groups[1].Value)，README=$($readmeDocCount.Groups[1].Value)"
}
Assert-That ($mapCountProblems.Count -eq 0) "契约自计数 / CODE-MAP 的项数与 README 一致" ($mapCountProblems -join "；")

# 9.8 方案文档的版本声明：PROJECT-PLAN 的"当前代码版本"必须等于 VERSION。
# 8.1 只认"适用版本 / 适用基线 / 行号基准"开头，PROJECT-PLAN 用的是"当前代码版本"，
# 所以在它写到 V3.29.13 而仓库已经 3.29.20 时，38 项照样全绿。
$projectPlanPath = Join-Path $repo "docs\PROJECT-PLAN.md"
$planProblems = @()
if (-not (Test-Path -LiteralPath $projectPlanPath -PathType Leaf)) {
    $planProblems += "缺 docs/PROJECT-PLAN.md"
} else {
    $planText = Get-Content -LiteralPath $projectPlanPath -Raw
    $planVersion = [regex]::Match($planText, '当前代码版本\s*V([0-9]+\.[0-9]+\.[0-9]+)')
    if (-not $planVersion.Success) {
        $planProblems += "PROJECT-PLAN 没写'当前代码版本 Vx.y.z'"
    } elseif ($planVersion.Groups[1].Value -ne $vVersion) {
        $planProblems += "PROJECT-PLAN 写 V$($planVersion.Groups[1].Value)，VERSION 是 V$vVersion"
    }
}
Assert-That ($planProblems.Count -eq 0) "方案 / PROJECT-PLAN 的当前版本与 VERSION 一致" ($planProblems -join "；")

# 9.9 文档引用：正文里《…》点名的文档必须在 docs/ 下真的存在。
# V3.30 之前 queue/README 引了两份不存在的文档，全绿也没人发现——"引用了什么"从来没人对账。
$referenceFiles = @(Get-ChildItem -LiteralPath (Join-Path $repo "docs") -Recurse -Filter *.md -File)
$queueReadmePath = Join-Path $repo "queue\README.md"
foreach ($extra in @($readmePath, $queueReadmePath)) {
    if (Test-Path -LiteralPath $extra -PathType Leaf) { $referenceFiles += Get-Item -LiteralPath $extra }
}
$docNames = @($referenceFiles | ForEach-Object { $_.BaseName })
$deadRefs = New-Object System.Collections.Generic.List[string]
foreach ($file in $referenceFiles) {
    $text = Get-Content -LiteralPath $file.FullName -Raw
    foreach ($m in [regex]::Matches($text, '《([^》]{2,60})》')) {
        $title = $m.Groups[1].Value.Trim()
        $hit = @($docNames | Where-Object { $_ -like "*$title*" })
        if ($hit.Count -eq 0) { $deadRefs.Add("$($file.Name)：$title") }
    }
}
Assert-That ($deadRefs.Count -eq 0) "文档引用 / 《…》点名的文档都在 docs 下" ("找不到：" + (($deadRefs | Select-Object -Unique) -join "；"))

# 9.10 脚本参数表 ↔ 脚本 param 块（V3.29.64）。
# docs/CLI-AND-TUI-USAGE.md 的"脚本参数一览"是用户照抄的那张表，此前没有任何对账：V3.29.63
# 加 -FollowLegacyDirs 时手工改表，顺带发现 Run-NightBatch.ps1 那行还挂着 -ExitWithCode——
# 这个参数只存在于三个引擎上，那个包装脚本里根本没有，照着敲就是"参数无法识别"。
# 这张表刻意只列常用参数（未列全不算错），所以只查单向：表里写出来的必须是真的能传的参数。
$cliPath = Join-Path $repo "docs\CLI-AND-TUI-USAGE.md"
$cli = if (Test-Path -LiteralPath $cliPath -PathType Leaf) { Get-Content -LiteralPath $cliPath -Raw } else { "" }
$paramRows = @([regex]::Matches($cli, '(?m)^\|\s*`(?<s>[A-Za-z0-9._-]+\.ps1)`\s*\|\s*(?<p>[^|]*)\|'))
$rowIssues = New-Object System.Collections.Generic.List[string]
$ghostParams = New-Object System.Collections.Generic.List[string]
foreach ($row in $paramRows) {
    $rowScript = $row.Groups['s'].Value
    $rowPath = Join-Path $repo $rowScript
    if (-not (Test-Path -LiteralPath $rowPath -PathType Leaf)) { $rowIssues.Add("$rowScript 在仓库里不存在"); continue }
    $surface = Get-ParamSurface $rowPath
    if ($null -eq $surface) { $rowIssues.Add("$rowScript 没有 param 块（不该出现在这张表里）"); continue }
    foreach ($m in [regex]::Matches($row.Groups['p'].Value, '(?<!\w)-(?<n>[A-Za-z][A-Za-z0-9]*)')) {
        $candidate = $m.Groups['n'].Value
        if (($surface.Names -notcontains $candidate) -and ($surface.Aliases -notcontains $candidate)) {
            $ghostParams.Add("$rowScript -$candidate")
        }
    }
}
Assert-That ($paramRows.Count -ge 10) "脚本参数表 / 能解析出行" ("只解析出 $($paramRows.Count) 行：表被改坏或格式变了")
Assert-That ($rowIssues.Count -eq 0) "脚本参数表 / 每个脚本都在、都有 param 块" ($rowIssues -join "；")
Assert-That ($ghostParams.Count -eq 0) "脚本参数表 / 写出的每个参数都能真传" ("幽灵参数：" + ($ghostParams -join "、"))

# 9.5 电影 QP：modes.json ↔ 引擎映射 ↔ 文档三处同值（V3.29.25）。
# 复审的头号担忧就是这条漂移——文档说 22/24、队列按 22/24 传，而引擎直调仍跑 24/26，
# 且没有任何断言覆盖。三处必须一起动，才算"设计↔实现对齐"。
$modesJsonPath = Join-Path $repo "queue\modes.json"
$movieQp = ""
if (Test-Path -LiteralPath $modesJsonPath -PathType Leaf) {
    $modesDoc = Get-Content -LiteralPath $modesJsonPath -Raw | ConvertFrom-Json
    $movieMode = @($modesDoc.modes | Where-Object { $_.id -eq "video-movie" }) | Select-Object -First 1
    if ($null -ne $movieMode) { $movieQp = "{0}/{1}" -f $movieMode.amfQpI, $movieMode.amfQpP }
}
Assert-That ($movieQp -eq "22/24") "设计对齐 / queue/modes.json 电影 QP 是 22/24" ("实际 $movieQp")
$engineQpMap = $videoText -match '(?s)movie\s*=\s*@\{\s*I\s*=\s*22;\s*P\s*=\s*24\s*\}'
Assert-That $engineQpMap "设计对齐 / 引擎内有 movie=22/24 的 profile→QP 映射（直调也生效）" "Compress-Video.ps1 里找不到该映射"
$qpDocHits = @(
    @{ Label = "queue/README"; Body = $queueReadme },
    @{ Label = "docs/QUICKSTART.md"; Body = $quickstart },
    @{ Label = "docs/CODE-MAP.md"; Body = $map }
) | Where-Object { $_.Body -match "22/24" }
Assert-That ($qpDocHits.Count -eq 3) "设计对齐 / 三份文档都写了电影 QP 22/24" (
    "命中 " + $qpDocHits.Count + " 份：" + (($qpDocHits | ForEach-Object { $_.Label }) -join "、"))

# 9.11 磁盘能数出来的数字就得数出来（V3.29.65）。
# ARCHITECTURE §6-D 那句"NN 个 `Test-*.ps1` 全过"是手写的：V3.29.63 加了一个测试脚本后我把它从
# 54 改成 55，而磁盘上已经是 56——改了个寂寞。这类数字不该靠人记，直接数磁盘再比对。
$archPath = Join-Path $repo "docs\ARCHITECTURE-V3.30.md"
$arch = if (Test-Path -LiteralPath $archPath -PathType Leaf) { Get-Content -LiteralPath $archPath -Raw } else { "" }
$diskTestScripts = @(Get-ChildItem -LiteralPath $repo -Filter "Test-*.ps1" -File)
$archCountMatch = [regex]::Match($arch, '(\d+)\s*个\s*`Test-\*\.ps1`')
Assert-That ($archCountMatch.Success) "磁盘计数 / ARCHITECTURE §6-D 写得出测试脚本总数" "那份文档里找不到「N 个 `Test-*.ps1`」"
$archCount = if ($archCountMatch.Success) { [int]$archCountMatch.Groups[1].Value } else { -1 }
Assert-That ($archCount -eq $diskTestScripts.Count) "磁盘计数 / ARCHITECTURE 的测试脚本总数" (
    "文档写 $archCount，磁盘上是 $($diskTestScripts.Count)（加删 Test-*.ps1 要同步这句）")

# 9.12 引擎参数不许"加了没人知道"（V3.29.66）。
# §2 只对账视频参数 ↔ CODE-MAP §6（双向、逐条）；图片 37 个、音频 21 个参数没有任何契约——
# 给引擎加一个参数、忘记写文档，全仓不会有断言响。今天三者都是 0 缺失，所以这条能直接立住。
# 只查"至少被现行文档提到一次"，不替代 §6 的落点表（那要逐个写行为，得跟代码一起审）；
# 历史快照（CHANGELOG / REVIEW-HISTORY / 评审记录）不算现行文档。
$currentDocs = @('README.md', 'docs\USAGE.md', 'docs\CODE-MAP.md', 'docs\CLI-AND-TUI-USAGE.md', 'docs\QUICKSTART.md', 'queue\README.md')
$docsBlob = (@($currentDocs | ForEach-Object { Join-Path $repo $_ } | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } |
        ForEach-Object { Get-Content -LiteralPath $_ -Raw }) -join "`n")
function Get-UndocumentedParams([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @("<缺文件>$([IO.Path]::GetFileName($Path))") }
    $names = @(Get-ParamNames $Path)
    if ($names.Count -eq 0) { return @("<$([IO.Path]::GetFileName($Path)) 解析不出 param 块>") }
    return @($names | Where-Object { $docsBlob -notmatch ('(?<![A-Za-z0-9_])-?' + [regex]::Escape($_) + '(?![A-Za-z0-9_])') })
}
$undocVideo = @(Get-UndocumentedParams $videoPath)
$undocImage = @(Get-UndocumentedParams $imagePath)
$undocAudio = @(Get-UndocumentedParams (Join-Path $repo "Compress-Audio.ps1"))
Assert-That ($undocVideo.Count -eq 0) "引擎参数 / 视频参数都在现行文档里出现过" ("没写：" + ($undocVideo -join "、"))
Assert-That ($undocImage.Count -eq 0) "引擎参数 / 图片参数都在现行文档里出现过" ("没写：" + ($undocImage -join "、"))
Assert-That ($undocAudio.Count -eq 0) "引擎参数 / 音频参数都在现行文档里出现过" ("没写：" + ($undocAudio -join "、"))

# 9.12.1 图片参数落点表双向（V3.29.81）。9.12 只保证"参数名在文档里出现过"，图片侧没有像 §6 那样
# 的逐参数落点表——加个参数在随便哪句话里提一嘴就能过。§10.8 按 §6 的口径立起表之后补两条：
# 表里每行都得是脚本真认识的参数（防幽灵），脚本每个参数都得在表里有一行（防漏写）。
$imageTableText = ''
$imageTableStart = $map.IndexOf('### 10.8 参数落点')
if ($imageTableStart -ge 0) {
    $imageTableEnd = $map.IndexOf("`n## 11.", $imageTableStart)
    $imageTableText = if ($imageTableEnd -gt $imageTableStart) { $map.Substring($imageTableStart, $imageTableEnd - $imageTableStart) } else { '' }
}
$imageTableRows = @([regex]::Matches($imageTableText, '(?m)^\|\s*`-([A-Za-z][A-Za-z0-9]*)`\s*\|') |
        ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
$imageTableGhosts = @($imageTableRows | Where-Object { $imageParams -notcontains $_ })
$imageTableMissing = @($imageParams | Where-Object { $imageTableRows -notcontains $_ })
Assert-That (($imageTableRows.Count -gt 30) -and ($imageTableGhosts.Count -eq 0)) `
    "引擎参数 / 图片落点表没有脚本不认识的参数" `
    ("幽灵：" + ($imageTableGhosts -join "、") + "（表里 " + $imageTableRows.Count + " 行）")
Assert-That ($imageTableMissing.Count -eq 0) `
    "引擎参数 / 图片每个参数都在落点表里有一行" `
    ("漏写：" + ($imageTableMissing -join "、"))

# 9.12.2 音频参数落点表双向（V3.29.82）。同 9.12.1 的口径，表在 §12，脚本是 Compress-Audio.ps1。
# 音频侧此前连"名字进过文档"都只靠 9.12 的三条兜着，落点（进不进清单、进不进 CSV）无人核对。
$audioTableText = ''
$audioTableStart = $map.IndexOf('## 12. 参数落点（音频侧')
if ($audioTableStart -ge 0) { $audioTableText = $map.Substring($audioTableStart) }
$audioTableRows = @([regex]::Matches($audioTableText, '(?m)^\|\s*`-([A-Za-z][A-Za-z0-9]*)`\s*\|') |
        ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
$audioTableParams = @(Get-ParamNames (Join-Path $repo "Compress-Audio.ps1"))
$audioTableGhosts = @($audioTableRows | Where-Object { $audioTableParams -notcontains $_ })
$audioTableMissing = @($audioTableParams | Where-Object { $audioTableRows -notcontains $_ })
Assert-That (($audioTableRows.Count -gt 18) -and ($audioTableGhosts.Count -eq 0)) `
    "引擎参数 / 音频落点表没有脚本不认识的参数" `
    ("幽灵：" + ($audioTableGhosts -join "、") + "（表里 " + $audioTableRows.Count + " 行）")
Assert-That ($audioTableMissing.Count -eq 0) `
    "引擎参数 / 音频每个参数都在落点表里有一行" `
    ("漏写：" + ($audioTableMissing -join "、"))

# 9.19 README 参数幽灵（V3.29.83）。9.12 只查"代码里的参数有没有被文档提过"，反向从来没查过：
# README 是唯一给用户照着敲命令的地方，写错一个开关名（比如把内部的 $Quiet 当 CLI 开关、
# 把 `-MaxWorkers` 写成 `-ImageConcurrency`）整条命令就报参数错误，而契约一片绿。
# 池只收"脚本级 param 块"的参数与 [Alias] 值——函数级参数不算数，否则这类错会被内部实现洗白。
$readmeParamPool = @{}
$readmeParamFiles = @(Get-ChildItem -LiteralPath $repo -Filter *.ps1 -File) +
    @(Get-ChildItem -LiteralPath (Join-Path $repo 'lib') -Filter *.ps1 -File -Recurse -ErrorAction SilentlyContinue)
foreach ($paramFile in $readmeParamFiles) {
    $paramAst = [System.Management.Automation.Language.Parser]::ParseFile($paramFile.FullName, [ref]$null, [ref]$null)
    $paramBlocks = @($paramAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.ParamBlockAst] }, $true) |
            Where-Object { $_.Parent -is [System.Management.Automation.Language.ScriptBlockAst] })
    if ($paramBlocks.Count -eq 0) { continue }
    foreach ($parameter in $paramBlocks[0].Parameters) {
        $readmeParamPool[$parameter.Name.VariablePath.UserPath] = $true
        foreach ($attribute in $parameter.Attributes) {
            if ($attribute.TypeName.Name -ne 'Alias') { continue }
            foreach ($aliasArgument in $attribute.PositionalArguments) {
                $readmeParamPool[$aliasArgument.Extent.Text.Trim('"', "'")] = $true
            }
        }
    }
}
# 白名单只收"不是本仓 CLI 开关"的：PowerShell 指令与宿主参数、外部命令自带开关、内部函数参数。
$readmeParamWhitelist = @('Version', 'File', 'Scope', 'ProcessIds')
$readmeParamRefs = @([regex]::Matches($readme, '(?<![A-Za-z0-9_])-([A-Z][A-Za-z0-9]{2,})(?![A-Za-z0-9_])') |
        ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
$readmeParamGhosts = @($readmeParamRefs | Where-Object { -not $readmeParamPool.ContainsKey($_) -and $readmeParamWhitelist -notcontains $_ })
Assert-That (($readmeParamRefs.Count -gt 120) -and ($readmeParamGhosts.Count -eq 0)) `
    "引擎参数 / README 提到的每个开关都有对应脚本参数" `
    ("幽灵：" + ($readmeParamGhosts -join "、") + "（共识别 " + $readmeParamRefs.Count + " 个）")

# 9.20 README 模式速选表 ↔ modes.json / 档位真值（V3.29.84）。
# §0 那张表把"素材长什么样"直接对到模式与档位，是用户第一眼照着抄的东西。它有三处会漂：
# 模式 id 被改名（modes.json 改了、表里还是旧 id）、表里漏掉新加的模式、以及把 `-Profile` / `-Preset`
# 写成不存在的档位。三条都查，档位真值直接读 image-profiles.json 与 Compress-Audio 的 ValidateSet。
$pinText = ''
$pinStart = $readme.IndexOf('## 0. 模式速选')
if ($pinStart -ge 0) {
    $pinEnd = $readme.IndexOf("`n## 1.", $pinStart)
    $pinText = if ($pinEnd -gt $pinStart) { $readme.Substring($pinStart, $pinEnd - $pinStart) } else { '' }
}
$pinModesDoc = Get-Content -LiteralPath (Join-Path $repo "queue\modes.json") -Raw | ConvertFrom-Json
$pinModeIds = @($pinModesDoc.modes | ForEach-Object { [string]$_.id })
$pinModeNames = @($pinModeIds)
foreach ($pinMode in $pinModesDoc.modes) { $pinModeNames += @($pinMode.aliases | ForEach-Object { [string]$_ }) }
$pinRows = @([regex]::Matches($pinText, '(?m)^\|\s*[^|\r\n]*\|\s*`([a-z][a-z0-9-]*)`') |
        ForEach-Object { $_.Groups[1].Value })
$pinGhostModes = @($pinRows | Where-Object { $pinModeNames -notcontains $_ } | Sort-Object -Unique)
$pinMissingModes = @($pinModeIds | Where-Object { $pinRows -notcontains $_ })
Assert-That (($pinRows.Count -ge 9) -and ($pinGhostModes.Count -eq 0) -and ($pinMissingModes.Count -eq 0)) `
    "模式表 / README 速选表的模式名与 modes.json 双向一致" `
    ("解析 " + $pinRows.Count + " 行；不认识 " + ($pinGhostModes -join "、") + "；漏掉 " + ($pinMissingModes -join "、"))
$pinImageDoc = Get-Content -LiteralPath (Join-Path $repo "image-profiles.json") -Raw | ConvertFrom-Json
$pinImageProfiles = @($pinImageDoc.profiles.PSObject.Properties.Name)
$pinAudioAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $repo "Compress-Audio.ps1"), [ref]$null, [ref]$null)
$pinAudioPresets = @($pinAudioAst.ParamBlock.Parameters |
        Where-Object { $_.Name.VariablePath.UserPath -eq 'Preset' } |
        ForEach-Object { $_.Attributes } |
        Where-Object { $_.TypeName.Name -eq 'ValidateSet' } |
        ForEach-Object { $_.PositionalArguments } | ForEach-Object { $_.Value })
$pinBadPresets = New-Object System.Collections.Generic.List[string]
foreach ($pinProfile in [regex]::Matches($pinText, '-Profile\s+([a-z][a-z0-9-]*)')) {
    if ($pinImageProfiles -notcontains $pinProfile.Groups[1].Value) { $pinBadPresets.Add("-Profile " + $pinProfile.Groups[1].Value) }
}
foreach ($pinPreset in [regex]::Matches($pinText, '-Preset\s+([a-z][a-z0-9-]*)')) {
    if ($pinAudioPresets -notcontains $pinPreset.Groups[1].Value) { $pinBadPresets.Add("-Preset " + $pinPreset.Groups[1].Value) }
}
Assert-That (($pinImageProfiles.Count -gt 0) -and ($pinAudioPresets.Count -gt 2) -and ($pinBadPresets.Count -eq 0)) `
    "模式表 / README 速选表提到的档位都真实存在" `
    ("不存在：" + ($pinBadPresets -join "、") + "（图片档 " + ($pinImageProfiles -join "/") + "；音频档 " + ($pinAudioPresets -join "/") + "）")

# 9.26 CLI 帮助里的模式清单（V3.29.117）。`fbe-queue --help` 那张模式表是用户敲命令时唯一的
# 现场索引：加了新模式却没进帮助，用户只能靠猜短名（V3.29.117 加 video-anime-archive 时就漏了一次，
# 文档三处都齐、帮助里没有）。这里只查 id 齐不齐，短名与档位由 9.13 / 9.20 管。
$helpCs = Get-Content -LiteralPath (Join-Path $repo "queue\src\Fbe.Tui\Program.cs") -Raw
$helpStart = $helpCs.IndexOf('模式（Id 与短名都能敲')
$helpEnd = if ($helpStart -ge 0) { $helpCs.IndexOf('输出方式（二选一', $helpStart) } else { -1 }
$helpBlock = if ($helpStart -ge 0 -and $helpEnd -gt $helpStart) { $helpCs.Substring($helpStart, $helpEnd - $helpStart) } else { '' }
$helpIds = @([regex]::Matches($helpBlock, '(?m)^\s+(?<id>[a-z][a-z0-9-]+)\s*(?:（|\r?$)') |
        ForEach-Object { $_.Groups['id'].Value } | Sort-Object -Unique)
$helpMissing = @($pinModeIds | Where-Object { $helpIds -notcontains $_ })
Assert-That (($helpIds.Count -ge 5) -and ($helpMissing.Count -eq 0)) `
    "模式表 / CLI 帮助（fbe-queue --help）列全了模式" `
    ("解析 " + $helpIds.Count + " 个；漏掉 " + ($helpMissing -join "、"))

# 9.21 README 文件名双向（V3.29.85）。
# README §目录 是"仓库里有什么"的索引：脚本改名/删除后条目留着，用户照名字敲就是找不到文件；
# 新加的脚本没进索引，用户根本不知道它存在。两头都查。只查脚本与 md：json 多半是运行时产物或示例
# （sidecar 清单、result.json 之类），混进来只会制造噪声；外部程序如 ffmpeg.exe、用户自己复制出来的文件同理不在范围。
$fileRefText = $readme
$fileRefNames = @([regex]::Matches($fileRefText, '(?<![A-Za-z0-9_.\-])([A-Za-z0-9_.\-]+\.(ps1|md))(?![A-Za-z0-9_.\-])') |
        ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
$repoFileNames = @(Get-ChildItem -LiteralPath $repo -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -notmatch '\\(bin|obj|out-probe|\.git)\\' } |
        ForEach-Object { $_.Name } | Sort-Object -Unique)
# 白名单两条都写着"文档明说它不存在于仓库"：Run-ImageBatch.ps1 在"还没做"那句里，
# START-NIGHT-BATCH.ps1 是让用户复制 example 出来的本地文件。
$fileGhostWhitelist = @('Run-ImageBatch.ps1', 'START-NIGHT-BATCH.ps1')
$fileGhosts = @($fileRefNames | Where-Object { $repoFileNames -notcontains $_ -and $fileGhostWhitelist -notcontains $_ })
$rootScripts = @(Get-ChildItem -LiteralPath $repo -Filter *.ps1 -File | ForEach-Object { $_.Name })
$rootScriptsMissing = @($rootScripts | Where-Object { $fileRefNames -notcontains $_ })
Assert-That (($fileRefNames.Count -gt 60) -and ($fileGhosts.Count -eq 0)) `
    "文件索引 / README 提到的脚本与文档文件都存在" `
    ("找不到：" + ($fileGhosts -join "、") + "（共引用 " + $fileRefNames.Count + " 个）")
Assert-That (($rootScripts.Count -gt 40) -and ($rootScriptsMissing.Count -eq 0)) `
    "文件索引 / 根目录每个脚本都在 README 里露过一次面" `
    ("没写进 README：" + ($rootScriptsMissing -join "、") + "（根目录 " + $rootScripts.Count + " 个脚本）")

# 9.22 其余文档的文件名引用（V3.29.87）。9.21 只管 README；QUICKSTART、CLI 用法、图片方案、CODE-MAP、
# ARCHITECTURE 里同样大量出现脚本名与文档名，改个名这些地方照样指向不存在的文件。
# 规则同 9.21：只查 .ps1/.md；名字前面紧贴斜杠的不算——`Compress-Video/Audio/Image.ps1` 这种简写
# 不是完整文件名，单独查 `Image.ps1` 只会误报。
$refDocs = @('docs\QUICKSTART.md', 'docs\CLI-AND-TUI-USAGE.md', 'docs\IMAGE-COMPRESSION-PROJECT-PLAN.md',
    'docs\CODE-MAP.md', 'docs\ARCHITECTURE-V3.30.md')
$refGhosts = New-Object System.Collections.Generic.List[string]
$refChecked = 0
foreach ($refDoc in $refDocs) {
    $refPath = Join-Path $repo $refDoc
    if (-not (Test-Path -LiteralPath $refPath -PathType Leaf)) { $refGhosts.Add("缺文档 $refDoc"); continue }
    $refBody = Get-Content -LiteralPath $refPath -Raw
    foreach ($refMatch in [regex]::Matches($refBody, '(?<![A-Za-z0-9_.\-/\\])([A-Za-z0-9_.\-]+\.(ps1|md))(?![A-Za-z0-9_.\-])')) {
        $refName = $refMatch.Groups[1].Value
        $refChecked++
        if ($repoFileNames -notcontains $refName -and $fileGhostWhitelist -notcontains $refName) {
            $refGhosts.Add("$refDoc → $refName")
        }
    }
}
Assert-That (($refChecked -gt 100) -and ($refGhosts.Count -eq 0)) `
    "文件索引 / 其余文档提到的文件都存在" `
    ("找不到：" + ($refGhosts -join "、") + "（共核对 " + $refChecked + " 处引用）")

# 9.13 模式表：queue/modes.json ↔ QUICKSTART 模式对照 ↔ queue/README 的 --mode 行（V3.29.68）。
# 模式是"数据"不是代码：改 modes.json 就换了 profile / 收益门槛 / AMF QP，而用户是照 QUICKSTART
# 那张表敲的。以前只有电影 QP 一条被咬住（9.5），模式本身增删、短名改动全靠人盯。
$bt = [string][char]0x60
$modesPath = Join-Path $repo "queue\modes.json"
$modesDoc = Get-Content -LiteralPath $modesPath -Raw | ConvertFrom-Json
$modeIds = @($modesDoc.modes | ForEach-Object { $_.id })
$modeAliases = @{}
foreach ($mode in $modesDoc.modes) { $modeAliases[[string]$mode.id] = @($mode.aliases | ForEach-Object { [string]$_ }) }
$qsModeRows = @([regex]::Matches($quickstart, '(?m)^\|\s*' + [regex]::Escape($bt) + '(?<id>[a-z][a-z0-9-]*)' + [regex]::Escape($bt) + '\s*\|\s*(?<short>[^|]*)\|'))
$qsIds = @($qsModeRows | ForEach-Object { $_.Groups['id'].Value })
$missingInQs = @($modeIds | Where-Object { $qsIds -notcontains $_ })
$extraInQs = @($qsIds | Where-Object { $modeIds -notcontains $_ })
Assert-That (($qsModeRows.Count -ge 5) -and ($missingInQs.Count -eq 0) -and ($extraInQs.Count -eq 0)) `
    "模式表 / QUICKSTART 对照与 modes.json 双向一致" (
    "解析 $($qsModeRows.Count) 行；表里缺 " + ($missingInQs -join "、") + "；表里多 " + ($extraInQs -join "、"))
$aliasIssues = New-Object System.Collections.Generic.List[string]
foreach ($row in $qsModeRows) {
    $rowId = $row.Groups['id'].Value
    if (-not $modeAliases.ContainsKey($rowId)) { continue }
    $docShorts = @([regex]::Matches($row.Groups['short'].Value, [regex]::Escape($bt) + '([^' + [regex]::Escape($bt) + ']+)' + [regex]::Escape($bt)) | ForEach-Object { $_.Groups[1].Value })
    $declared = @($modeAliases[$rowId])
    foreach ($short in ($declared | Where-Object { $docShorts -notcontains $_ })) { $aliasIssues.Add("$rowId 表里少短名 $short") }
    foreach ($short in ($docShorts | Where-Object { $declared -notcontains $_ })) { $aliasIssues.Add("$rowId 表里多短名 $short") }
}
Assert-That ($aliasIssues.Count -eq 0) "模式表 / 短名与 modes.json 的 aliases 一致" ($aliasIssues -join "；")
$queueModeRows = @((($queueReadme) -split "`r?`n") | Where-Object { ($_ -match '模式预设') -and ($_ -match '--mode') })
$queueModeIds = @()
if ($queueModeRows.Count -eq 1) {
    $queueModeIds = @([regex]::Matches($queueModeRows[0], [regex]::Escape($bt) + '([^' + [regex]::Escape($bt) + ']+)' + [regex]::Escape($bt)) |
        ForEach-Object { $_.Groups[1].Value } | Where-Object { $modeIds -contains $_ } | Select-Object -Unique)
}
$missingInQueue = @($modeIds | Where-Object { $queueModeIds -notcontains $_ })
Assert-That (($queueModeRows.Count -eq 1) -and ($missingInQueue.Count -eq 0)) `
    "模式表 / queue/README 的 --mode 行列全了模式" (
    "命中 $($queueModeRows.Count) 行；缺 " + ($missingInQueue -join "、"))

# 9.14 队列进度 stage：引擎写的 ↔ 队列认的（V3.29.69）。
# 队列界面判断"这个文件开始了/结束了/在等散热"全靠 progress JSONL 里的 stage 字符串匹配——
# 引擎那边改个名，C# 不会编译报错、没有任何测试会红，界面只会永远停在"编码中"或永远
# 显示"等待散热"。这是最容易漂、又最没人管的一处契约，所以两头都数出来对一遍。
# 认的是 EngineRunner 里对 stage 变量的等值比较（`string.Equals(stage, "x")`），
# 别把 Program.cs 的 CLI 动词、History 里的状态字符串误算进来。
$progressWriters = @('Compress-Video.ps1', 'Compress-Image.ps1', 'Compress-Audio.ps1')
$stageByEngine = @{}
$stageNames = New-Object System.Collections.Generic.List[string]
foreach ($engineName in $progressWriters) {
    $enginePath = Join-Path $repo $engineName
    if (-not (Test-Path -LiteralPath $enginePath -PathType Leaf)) { continue }
    $stageEnginePaths = @($enginePath)
    # V3.29.124：视频引擎实现按职责拆到 lib\video\*.ps1，外部 stage 字面量在模块里，必须一起扫。
    if ($engineName -eq 'Compress-Video.ps1') {
        $videoStageModuleDir = Join-Path $repo 'lib\video'
        if (Test-Path -LiteralPath $videoStageModuleDir -PathType Container) {
            $stageEnginePaths += @(Get-ChildItem -LiteralPath $videoStageModuleDir -Filter '*.ps1' -File | Sort-Object Name | ForEach-Object { $_.FullName })
        }
    }
    foreach ($stageEnginePath in $stageEnginePaths) {
    $stageTokens = $null; $stageErrors = $null
    $engineAst = [System.Management.Automation.Language.Parser]::ParseFile($stageEnginePath, [ref]$stageTokens, [ref]$stageErrors)
    $writerCalls = $engineAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Write-QueueProgress' }, $true)
    foreach ($call in $writerCalls) {
        $stage = $null
        $positional = New-Object System.Collections.Generic.List[object]
        foreach ($element in $call.CommandElements) {
            if ($element -is [System.Management.Automation.Language.CommandParameterAst]) {
                # -Stage 'x'：只认字面量，变量/表达式留给运行时，静态契约管不到
                if ($element.ParameterName -eq 'Stage' -and $element.Argument -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
                    $stage = $element.Argument.Value
                }
                continue
            }
            if ($element -ne $call.CommandElements[0]) { $positional.Add($element) }
        }
        if (-not $stage -and $positional.Count -gt 0 -and $positional[0] -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
            $stage = $positional[0].Value
        }
        if (-not $stage) { continue }
        if (-not $stageByEngine.ContainsKey($stage)) { $stageByEngine[$stage] = New-Object System.Collections.Generic.List[string] }
        if (-not $stageByEngine[$stage].Contains($engineName)) { $stageByEngine[$stage].Add($engineName) }
        if (-not $stageNames.Contains($stage)) { $stageNames.Add($stage) }
    }
    }
}
# V3.29.126：EngineRunner 按职责拆分后，进度 stage 分支搬到了 EngineProgress.cs；
# 契约同时扫 EngineRunner.cs 与 EngineProgress.cs，避免拆分把「队列认领」扫成 0。
$runnerPaths = @(
    (Join-Path $repo 'queue\src\Fbe.Queue.Core\EngineRunner.cs'),
    (Join-Path $repo 'queue\src\Fbe.Queue.Core\EngineProgress.cs')
)
$runnerText = (($runnerPaths | ForEach-Object {
    if (Test-Path -LiteralPath $_ -PathType Leaf) { Get-Content -LiteralPath $_ -Raw } else { "" }
}) -join "`n")
$stageConsumed = @([regex]::Matches($runnerText, 'string\.Equals\(\s*[sS]tage\s*,\s*"([a-z][a-z0-9-]*)"') |
    ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
Assert-That (($stageNames.Count -ge 6) -and ($stageConsumed.Count -ge 3)) "进度 stage / 两头都数得出来" (
    "引擎写出 $($stageNames.Count) 个（" + ($stageNames -join "、") + "）；队列认领 $($stageConsumed.Count) 个（" + ($stageConsumed -join "、") + "）")

$stageGhost = @($stageConsumed | Where-Object { -not $stageByEngine.ContainsKey($_) })
Assert-That ($stageGhost.Count -eq 0) "进度 stage / 队列认领的 stage 引擎都写" (
    "队列在等、引擎从不写：" + ($stageGhost -join "、"))

# 白名单不是"懒得管"，是明确记录"这些 stage 队列只按 percent / source 消费，不按名分支"。
# 往里加一个名字，等于承认"又有一个没人看的 stage"——所以要显式改这一行。
$genericStages = @('probe', 'encode', 'verify', 'publish', 'completed', 'cancelled')
$stageOrphan = @($stageNames | Where-Object { ($stageConsumed -notcontains $_) -and ($genericStages -notcontains $_) })
Assert-That ($stageOrphan.Count -eq 0) "进度 stage / 引擎写的 stage 队列都认（或显式归入通用阶段）" (
    "没人认、也没进白名单：" + ($stageOrphan -join "、"))

# 温控配对：只写 thermal-wait 不写 thermal-resume，队列的 WaitingFor 会永久挂在"等待散热"上。
$thermalWriters = if ($stageByEngine.ContainsKey('thermal-wait')) { @($stageByEngine['thermal-wait']) } else { @() }
$thermalUnpaired = @($thermalWriters | Where-Object { -not ($stageByEngine.ContainsKey('thermal-resume') -and $stageByEngine['thermal-resume'].Contains($_)) })
Assert-That ($thermalUnpaired.Count -eq 0) "进度 stage / thermal-wait 有对应的 thermal-resume" (
    "只写 wait 不写 resume：" + ($thermalUnpaired -join "、"))

$stageBadCase = @($stageNames | Where-Object { $_ -cmatch '\s' -or $_ -cnotmatch '^[a-z][a-z0-9-]*$' })
Assert-That ($stageBadCase.Count -eq 0) "进度 stage / 命名小写连字符" ("不规范：" + ($stageBadCase -join "、"))

# 9.15 CHANGELOG 的结构（V3.29.71）。
# §5 只查"顶部版本 == VERSION"，管不到"这一版到底有没有段"：发版时手滑漏写一段、两段撞同一个
# 版本号、或者段落顺序被打乱，之前一条断言都不会响。这里查五件事：段数、日期、递减无重复、
# 同 minor 连号、段有正文。
$clHeadings = @([regex]::Matches($changelog, '(?m)^## V(\d+\.\d+\.\d+)'))
$clVersions = @($clHeadings | ForEach-Object { [version]$_.Groups[1].Value })
Assert-That ($clVersions.Count -ge 30) "CHANGELOG / 段数可解析" ("只解析到 $($clVersions.Count) 段")
$clMissingDate = @()
for ($i = 0; $i -lt $clHeadings.Count; $i++) {
    $headline = ($changelog.Substring($clHeadings[$i].Index) -split "`r?`n")[0]
    # V3.29.0 起每段标题都要求（YYYY-MM-DD）。更早的段落当年没写日期，不追溯改。
    if (($clVersions[$i] -ge [version]'3.29.0') -and ($headline -notmatch '（\d{4}-\d{2}-\d{2}）')) {
        $clMissingDate += [string]$clVersions[$i]
    }
}
Assert-That ($clMissingDate.Count -eq 0) "CHANGELOG / V3.29.0 起每段带日期" ("缺（YYYY-MM-DD）：" + ($clMissingDate -join "、"))

$clDup = @($clVersions | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
$clRising = @()
for ($i = 1; $i -lt $clVersions.Count; $i++) {
    if ($clVersions[$i] -ge $clVersions[$i - 1]) { $clRising += "$($clVersions[$i - 1]) → $($clVersions[$i])" }
}
Assert-That (($clDup.Count -eq 0) -and ($clRising.Count -eq 0)) "CHANGELOG / 版本递减且不重复" (
    "重复：" + ($clDup -join "、") + "；顺序不对：" + ($clRising -join "、"))

# 同一 minor 内 patch 必须连号：这能抓住"改了代码但忘了写段"和"版本号手滑跳一格"。
# 豁免表只放确实从未发布的号，加一条就等于承认"这一版故意不做"。
$clAllowedGaps = @('3.28.7')
$clGaps = @()
for ($i = 1; $i -lt $clVersions.Count; $i++) {
    $newer = $clVersions[$i - 1]; $older = $clVersions[$i]
    if ($newer.Major -ne $older.Major -or $newer.Minor -ne $older.Minor) { continue }
    for ($patch = $older.Build + 1; $patch -lt $newer.Build; $patch++) {
        $missing = "$($newer.Major).$($newer.Minor).$patch"
        if ($clAllowedGaps -notcontains $missing) { $clGaps += $missing }
    }
}
Assert-That ($clGaps.Count -eq 0) "CHANGELOG / 同一 minor 内连号" ("缺段：" + ($clGaps -join "、"))

$clEmpty = @()
for ($i = 0; $i -lt $clHeadings.Count; $i++) {
    $end = if ($i -lt $clHeadings.Count - 1) { $clHeadings[$i + 1].Index } else { $changelog.Length }
    $segment = $changelog.Substring($clHeadings[$i].Index, $end - $clHeadings[$i].Index)
    $body = @((($segment -split "`r?`n") | Select-Object -Skip 1 | Where-Object { $_.Trim().Length -gt 0 }))
    if ($body.Count -eq 0) { $clEmpty += [string]$clVersions[$i] }
}
Assert-That ($clEmpty.Count -eq 0) "CHANGELOG / 每段都有正文" ("空段：" + ($clEmpty -join "、"))

# 9.16 默认值漂移（V3.29.72）。
# 9.12 只保证"参数名被文档提过"，管不到"文档写的默认值还是不是代码里的那个"。而默认值恰恰是
# 用户最容易踩的：文档说"默认 5%"，代码改成 3%，没人会去翻 param 块——用户只会觉得"工具坏了"。
# 做法：把"文档明确承诺过默认值"的少数几条钉成一张表，两头都查——代码里得是这个值，文档里
# 还得留着那句话。表故意短：只收真被文档写成句子的，不做"全参数默认值自动比对"（prose 解析
# 会误伤，比如"默认关闭""默认成功后清理"这些不是值）。
function Get-ParamDefaultMap([string]$Path) {
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    $block = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.ParamBlockAst] }, $true) | Select-Object -First 1
    $map = @{}
    if (-not $block) { return $map }
    foreach ($parameter in $block.Parameters) {
        $name = $parameter.Name.VariablePath.UserPath
        if (-not $parameter.DefaultValue) { continue }
        $value = switch ($parameter.DefaultValue) {
            { $_ -is [System.Management.Automation.Language.ConstantExpressionAst] } { [string]$_.Value }
            { $_ -is [System.Management.Automation.Language.StringConstantExpressionAst] } { $_.Value }
            { $_ -is [System.Management.Automation.Language.VariableExpressionAst] } { $_.VariablePath.UserPath }
            default { "<表达式>" }
        }
        $map[$name] = [string]$value
    }
    return $map
}
$documentedDefaults = @(
    @{ Script = 'Compress-Video.ps1'; Name = 'MinGainPercent'; Value = '5'; Doc = 'docs\USAGE.md' },
    @{ Script = 'Compress-Video.ps1'; Name = 'ProbeTimeoutSeconds'; Value = '120'; Doc = 'README.md' },
    @{ Script = 'Compress-Video.ps1'; Name = 'EstimateSampleSeconds'; Value = '8'; Doc = 'README.md' },
    @{ Script = 'Compress-Video.ps1'; Name = 'ThermalMaxWaitMinutes'; Value = '30'; Doc = 'README.md' },
    @{ Script = 'Compress-Video.ps1'; Name = 'ThermalPollSeconds'; Value = '15'; Doc = 'README.md' },
    @{ Script = 'Compress-Image.ps1'; Name = 'MinGainPercent'; Value = '3'; Doc = 'README.md' },
    @{ Script = 'Compress-Image.ps1'; Name = 'FileTimeoutSeconds'; Value = '600'; Doc = 'README.md' },
    @{ Script = 'Compress-Audio.ps1'; Name = 'AudioMinGainPercent'; Value = '2'; Doc = 'README.md' }
)
$defaultCache = @{}
$missingDefaults = @()
foreach ($entry in $documentedDefaults) {
    if (-not $defaultCache.ContainsKey($entry.Script)) {
        $defaultCache[$entry.Script] = Get-ParamDefaultMap (Join-Path $repo $entry.Script)
    }
    if (-not $defaultCache[$entry.Script].ContainsKey($entry.Name)) {
        $missingDefaults += "$($entry.Script) 里没有 $($entry.Name)"
    }
}
Assert-That ($missingDefaults.Count -eq 0) "默认值 / 表里的参数都还在且带默认值" ($missingDefaults -join "；")

$defaultDrift = @()
foreach ($entry in $documentedDefaults) {
    if ($missingDefaults.Count -gt 0) { continue }
    $actual = $defaultCache[$entry.Script][$entry.Name]
    if ($actual -cne $entry.Value) {
        $defaultDrift += "$($entry.Script) -$($entry.Name)：文档承诺 $($entry.Value)，代码是 $actual"
    }
}
Assert-That ($defaultDrift.Count -eq 0) "默认值 / 代码默认值与文档承诺一致" ($defaultDrift -join "；")

$claimMissing = @()
foreach ($entry in $documentedDefaults) {
    # 只认这张表指定的那个文档，不对全仓扫：视频 5 与图片 3 是同一个参数名，全仓扫会让改错的
    # 那一处被另一处的正确声明盖住（反验证过）。两种句式都收：
    #   「`-Param` 默认 5」「`-Param`（默认 120）」——值紧跟"默认"；
    #   「`-Param 8`（默认）」——值写在参数后面、"默认"只是标记。
    # 值必须紧挨着"默认"（窗口 6 字符），不能靠同一行里别处的数字蒙过关——这是 9.16 第一次
    # 反验证漏掉的那种情况：把"默认 5"改成"默认 6"，行里还有一句"至少小 5%"，就蒙过去了。
    $docPath = Join-Path $repo $entry.Doc
    if (-not (Test-Path -LiteralPath $docPath -PathType Leaf)) { $claimMissing += "$($entry.Doc) 不存在"; continue }
    $nameEsc = [regex]::Escape('-' + $entry.Name)
    $valueEsc = '(?<![\d.])' + [regex]::Escape($entry.Value) + '(?![\d.])'
    $claimPattern = '(' + $nameEsc + '[^。\r\n]{0,16}?默认[^。\r\n]{0,6}?' + $valueEsc + ')|(' +
        $nameEsc + '\s+' + $valueEsc + '`?（默认）)'
    $hit = @([IO.File]::ReadAllLines($docPath) | Where-Object { $_ -match $claimPattern })
    if ($hit.Count -eq 0) { $claimMissing += "$($entry.Doc)：$($entry.Script) -$($entry.Name) 默认 $($entry.Value)" }
}
Assert-That ($claimMissing.Count -eq 0) "默认值 / 现行文档还写着这句承诺" (
    "文档里找不到「-参数名 + 默认 + 值」同行：" + ($claimMissing -join "；"))

# 9.17 方案类文档的"核对基线"（V3.29.73）。
# 总 PRD 与两张流程图都带一句"按仓库 Vx.y.z 核对"。这句话一旦指向一个不存在的版本号，或者指向
# "未来版本"（复制粘贴改错），读者就失去了判断"这份文档有多新"的唯一锚点。这里只查两件事：
# 基线写得出、且那个版本真在 CHANGELOG 里存在、并且不高于 VERSION。**不要求它等于 VERSION**：
# 逼着每版都改这句，只会让人不改内容只改数字，"核对过"就变成了谎。
$baselineDocs = @(
    @{ Path = 'docs\PRD-V3.23.0-MEDIA-QUEUE.md'; Pattern = '按仓库 V(\d+\.\d+\.\d+)' },
    @{ Path = 'docs\GUIDED-FLOW.md'; Pattern = '基线 V(\d+\.\d+\.\d+)' },
    @{ Path = 'docs\MIXED-BATCH-FLOW.md'; Pattern = '基线 V(\d+\.\d+\.\d+)' }
)
$baselineMissing = @()
$baselineVersions = @{}
foreach ($doc in $baselineDocs) {
    $docPath = Join-Path $repo $doc.Path
    if (-not (Test-Path -LiteralPath $docPath -PathType Leaf)) { $baselineMissing += "$($doc.Path) 不存在"; continue }
    $found = [regex]::Match([IO.File]::ReadAllText($docPath), $doc.Pattern)
    if (-not $found.Success) { $baselineMissing += "$($doc.Path) 里找不到核对基线"; continue }
    $baselineVersions[$doc.Path] = [version]$found.Groups[1].Value
}
Assert-That ($baselineMissing.Count -eq 0) "方案文档 / 核对基线写得出来" ($baselineMissing -join "；")

$baselineBogus = @()
foreach ($path in $baselineVersions.Keys) {
    $baseline = $baselineVersions[$path]
    if ($clVersions -notcontains $baseline) { $baselineBogus += "$path 指向 $baseline，CHANGELOG 里没有这一版" }
    elseif ($baseline -gt [version]$vVersion) { $baselineBogus += "$path 指向 $baseline，高于当前 $vVersion" }
}
Assert-That ($baselineBogus.Count -eq 0) "方案文档 / 基线是真实发布过的版本且不穿越" ($baselineBogus -join "；")

# 9.18 文档里的"文件:行号"引用（V3.29.74）。
# ARCHITECTURE 里有十几处 `Compress-Image.ps1:2167-2181` 这种定位。行号每改一次代码就会漂，
# 但没人会回头改文档；最难看的一种是引用已经越过文件末尾——那不只是"偏了几行"，是指向空气。
# 这里只查"文件在、行号在范围内"（语义对不对没法静态判），可它已经能抓住整类失效引用。
$lineRefDocs = @('docs\ARCHITECTURE-V3.30.md', 'docs\CODE-MAP.md', 'README.md')
$lineRefTotal = 0
$lineRefBad = @()
foreach ($docRel in $lineRefDocs) {
    $docPath = Join-Path $repo $docRel
    if (-not (Test-Path -LiteralPath $docPath -PathType Leaf)) { continue }
    $docLines = [IO.File]::ReadAllLines($docPath)
    for ($i = 0; $i -lt $docLines.Count; $i++) {
        foreach ($m in [regex]::Matches($docLines[$i], '([\w./\\-]+\.ps1):(\d+)(?:-(\d+))?')) {
            $lineRefTotal++
            $target = $m.Groups[1].Value
            $first = [int]$m.Groups[2].Value
            $last = if ($m.Groups[3].Success) { [int]$m.Groups[3].Value } else { $first }
            $targetPath = Join-Path $repo $target
            if (-not (Test-Path -LiteralPath $targetPath -PathType Leaf)) {
                $lineRefBad += "$($docRel):$($i + 1) 引用 $($m.Value)，文件不存在"
                continue
            }
            $targetCount = [IO.File]::ReadAllLines($targetPath).Count
            if (($first -lt 1) -or ($last -lt $first) -or ($last -gt $targetCount)) {
                $lineRefBad += "$($docRel):$($i + 1) 引用 $($m.Value)，该文件只有 $targetCount 行"
            }
        }
    }
}
Assert-That ($lineRefTotal -ge 5) "行号引用 / 引用数可解析" ("只解析到 $lineRefTotal 处")
Assert-That ($lineRefBad.Count -eq 0) "行号引用 / 指向的文件存在且行号在范围内" ($lineRefBad -join "；")

# ----------------------------------------------
# ----------------------------------------------
# 9.24 自检项数的其余写法：§8 只管 queue/README 与 CODE-MAP，别的文档照样能写错
# ----------------------------------------------
# §8 把"单一事实源"钉在 SelfTest.cs 的 CoreCheckCount / EngineCheckCount 上，但只
# 校验 queue/README 与 CODE-MAP 的标记与正文。README、QUICKSTART、ARCHITECTURE 里
# 还有"235 项核心 / 258 项 / （258）"这些写法，改一次断言数就会悄悄过期。
# 这里把已知的几种写法都钉回声明值；不认识的写法收不到（宁可漏，也不能乱猜）。
$selftestIssues = @()
if ($queueFilesPresent -and $coreDeclared -ge 0 -and $engineDeclared -ge 0) {
    $stDocs = @("README.md", "docs/QUICKSTART.md", "docs/ARCHITECTURE-V3.30.md", "queue/README.md", "docs/CODE-MAP.md")
    $stPatterns = @(
        @{ Regex = '核心\s*(\d+)'; Expected = 'core'; What = '核心 N' },
        @{ Regex = '(\d+)\s*项核心'; Expected = 'core'; What = 'N 项核心' },
        @{ Regex = '--engines[^\r\n]{0,30}?共\s*(\d+)\s*项'; Expected = 'engines'; What = '--engines … 共 N 项' },
        @{ Regex = '含引擎的\s*(\d+)\s*项'; Expected = 'engines'; What = '含引擎的 N 项' },
        @{ Regex = '--engines`?\s*（(\d+)）'; Expected = 'engines'; What = '--engines（N）' }
    )
    foreach ($docRel in $stDocs) {
        $docPath = Join-Path $repo ($docRel -replace '/', '\')
        if (-not (Test-Path -LiteralPath $docPath -PathType Leaf)) { continue }
        $docText = Get-Content -LiteralPath $docPath -Raw
        foreach ($pat in $stPatterns) {
            $expect = if ($pat.Expected -eq 'core') { $coreDeclared } else { $engineDeclared }
            foreach ($m in [regex]::Matches($docText, $pat.Regex)) {
                $got = [int]$m.Groups[1].Value
                if ($got -ne $expect) { $selftestIssues += "$docRel 写「$($pat.What)」= $got，SelfTest.cs 声明 $expect" }
            }
        }
    }
}
Assert-That ($selftestIssues.Count -eq 0) "自检项数 / 其余文档的写法都等于 SelfTest.cs 声明" ($selftestIssues -join "；")

# 9.23 耗时承诺：文档里写死的"约 N 秒 / ≈ N 秒"必须有基线记录
# ----------------------------------------------
# 耗时是最容易腐烂的承诺：换了机器、换了 FFmpeg、换了批大小都会变，而文档里的
# 数字照旧。这里不假装能复测（CI 机器与开发机不同），只保证两件事：每个写死的
# 耗时都有出处（perf-claims.json 里一条，含机器与测法），改数字必须两边一起改。
$perfPath = Join-Path $repo "perf-claims.json"
$perfIssues = @()
$perfDocText = @{}
foreach ($d in @("README.md", "docs/CODE-MAP.md")) {
    $perfDocText[$d] = Get-Content -LiteralPath (Join-Path $repo ($d -replace '/', '\')) -Raw
}
$perfClaims = @()
if (Test-Path -LiteralPath $perfPath -PathType Leaf) {
    $perfClaims = @((Get-Content -LiteralPath $perfPath -Raw | ConvertFrom-Json).Claims)
} else {
    $perfIssues += "perf-claims.json 不存在"
}
$perfPat = '(约|≈|大约)\s*(\d+(?:\.\d+)?)\s*(秒|分钟)'
$perfKeys = @{}
foreach ($c in $perfClaims) {
    $doc = [string]$c.Doc
    if (-not $perfDocText.ContainsKey($doc)) { $perfIssues += "未知文档：$doc"; continue }
    if ($perfDocText[$doc].IndexOf([string]$c.Quote, [StringComparison]::Ordinal) -lt 0) { $perfIssues += "$doc 里找不到引文：$($c.Quote)"; continue }
    $m = [regex]::Match([string]$c.Quote, $perfPat)
    if (-not $m.Success) { $perfIssues += "引文里没有耗时数字：$($c.Quote)"; continue }
    $v = [double]$m.Groups[2].Value
    $u = $m.Groups[3].Value
    if (($v -ne [double]$c.Value) -or ($u -ne [string]$c.Unit)) {
        $perfIssues += "$doc 「$($c.Quote)」引文是 $v $u，表里写 $($c.Value) $($c.Unit)"
    }
    $perfKeys["$doc|$u|$v"] = $true
}
$perfDocKeys = @{}
foreach ($d in $perfDocText.Keys) {
    foreach ($m in [regex]::Matches($perfDocText[$d], $perfPat)) {
        $perfDocKeys["$d|$($m.Groups[3].Value)|$([double]$m.Groups[2].Value)"] = $true
    }
}
$perfMissing = @($perfDocKeys.Keys | Where-Object { -not $perfKeys.ContainsKey($_) } | Sort-Object)
$perfStale = @($perfKeys.Keys | Where-Object { -not $perfDocKeys.ContainsKey($_) } | Sort-Object)
if ($perfMissing.Count -gt 0) { $perfIssues += "文档有、表里没登记（新写死耗时前先补 perf-claims.json）：" + ($perfMissing -join "，") }
if ($perfStale.Count -gt 0) { $perfIssues += "表里有、文档已改没（过期记录要删）：" + ($perfStale -join "，") }
Assert-That ($perfIssues.Count -eq 0) "耗时 / 文档里的耗时承诺都有基线记录" ($perfIssues -join "；")

# ----------------------------------------------
# 9.25 环境基线：文档里"这套数字是在什么工具上量的"必须与 tool-baseline.json 一致
# ----------------------------------------------
# 性能与画质结论都依赖工具版本：FFmpeg 换构建、libvips 换小版本，同一段素材的
# FPS 与体积都会变。文档里散着"libvips 8.18.8""FFmpeg 2026-11-11"，原先没人管。
# 这里把它们钉到 tool-baseline.json：改基线要同步改文档，文档写错也会报红。
# REVIEW-HISTORY 故意不扫——它记录各次评审当时的现场，允许出现旧版本。
$toolBasePath = Join-Path $repo "tool-baseline.json"
$vipsIssues = @()
$ffIssues = @()
if (-not (Test-Path -LiteralPath $toolBasePath -PathType Leaf)) {
    $vipsIssues += "tool-baseline.json 不存在"
    $ffIssues += "tool-baseline.json 不存在"
} else {
    $toolBase = Get-Content -LiteralPath $toolBasePath -Raw | ConvertFrom-Json
    $vipsTool = @($toolBase.Tools | Where-Object { $_.Name -eq "libvips" }) | Select-Object -First 1
    $ffTool = @($toolBase.Tools | Where-Object { $_.Name -eq "FFmpeg" }) | Select-Object -First 1
    $vipsExpect = if ($vipsTool) { [string]$vipsTool.Value } else { "" }
    $ffExpect = if ($ffTool) { [string]$ffTool.Value } else { "" }
    if (-not $vipsExpect) { $vipsIssues += "tool-baseline.json 里没有 libvips 条目" }
    if (-not $ffExpect) { $ffIssues += "tool-baseline.json 里没有 FFmpeg 条目" }
    $vipsSeen = 0
    $ffSeen = 0
    foreach ($docRel in @($toolBase.Docs)) {
        $docPath = Join-Path $repo ([string]$docRel -replace '/', '\')
        if (-not (Test-Path -LiteralPath $docPath -PathType Leaf)) { $vipsIssues += "文档不存在：$docRel"; continue }
        $docText = Get-Content -LiteralPath $docPath -Raw
        foreach ($m in [regex]::Matches($docText, 'libvips\s*\*{0,2}(\d+\.\d+\.\d+)')) {
            $vipsSeen++
            if ($vipsExpect -and $m.Groups[1].Value -ne $vipsExpect) {
                $vipsIssues += "$docRel 写 libvips $($m.Groups[1].Value)，基线是 $vipsExpect"
            }
        }
        foreach ($m in [regex]::Matches($docText, 'FFmpeg[^\r\n]{0,12}?(\d{4}-\d{2}-\d{2})')) {
            $ffSeen++
            if ($ffExpect -and $m.Groups[1].Value -ne $ffExpect) {
                $ffIssues += "$docRel 写 FFmpeg $($m.Groups[1].Value)，基线是 $ffExpect"
            }
        }
    }
    if ($vipsExpect -and $vipsSeen -eq 0) { $vipsIssues += "被扫文档里一处 libvips 版本都没有，基线等于没绑" }
    if ($ffExpect -and $ffSeen -eq 0) { $ffIssues += "被扫文档里一处 FFmpeg 构建日期都没有，基线等于没绑" }
}
Assert-That ($vipsIssues.Count -eq 0) "环境基线 / libvips 版本与 tool-baseline.json 一致" ($vipsIssues -join "；")
Assert-That ($ffIssues.Count -eq 0) "环境基线 / FFmpeg 构建日期与 tool-baseline.json 一致" ($ffIssues -join "；")

# 9.6 自计数：README 写的"N 项断言"必须等于本脚本实际断言数（含这一条自己）。
# 没有它，9.1-9.4 只保证"几处互相一致"，而它们可以一起落后于实际断言数。
$declaredTotal = if ($readmeDocCount.Success) { [int]$readmeDocCount.Groups[1].Value } else { -1 }
$actualTotal = $passed + $failures.Count + 1
Assert-That ($declaredTotal -eq $actualTotal) "契约自计数 / README 写的就是实际断言数" (
    "README 写 $declaredTotal，实际 $actualTotal（加/删断言要同步改 README 与 QUICKSTART 的项数）")

$total = $passed + $failures.Count
if ($failures.Count -gt 0) {
    Write-Host ""
    Write-Host ("文档一致性检验：PASS {0} / FAIL {1}（共 {2} 项）" -f $passed, $failures.Count, $total) -ForegroundColor Red
    throw ("断言失败：`n - " + ($failures -join "`n - "))
}
Write-Host ""
Write-Host ("文档一致性检验：PASS {0} / FAIL 0（共 {1} 项）" -f $passed, $total) -ForegroundColor Green
