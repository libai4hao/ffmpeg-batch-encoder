#Requires -Version 7.0
# Compress-AudioForUpload.ps1 的回归：一半是纯函数单测（规划数学），一半是端到端（合成音源真编码）。
# 上一轮（V3.23.2）设计这个脚本时踩到的两个坑，都在这里钉住：
#   1. 码率必须按"解码时长"反推，容器时长会被中插 ID3 撑大；
#   2. 切片模式各片解码时长累加后要与源一致，不能只在单文件模式校验。
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = $PSScriptRoot
$target = Join-Path $repo 'Compress-AudioForUpload.ps1'
if (-not (Test-Path -LiteralPath $target -PathType Leaf)) { throw "缺少被测脚本：$target" }
if (-not (Get-Command ffmpeg -ErrorAction SilentlyContinue)) { throw 'PATH 里没有 ffmpeg，无法跑端到端用例' }

$passed = 0
$failures = New-Object System.Collections.Generic.List[string]

function Assert-That([bool]$Condition, [string]$Label, [string]$Detail) {
    if ($Condition) {
        $script:passed++
        Write-Host "[PASS] $Label"
    }
    else {
        $script:failures.Add("$Label：$Detail")
        Write-Host "[FAIL] $Label — $Detail"
    }
}

function Get-FunctionText([string]$Path, [string]$Name) {
    # 只取函数定义的文本，不执行整个脚本——这样单测不需要真音频，也不会跑主流程。
    $tokens = $null; $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count -gt 0) { throw "被测脚本有语法错误：$($parseErrors[0].Message)" }
    $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name }, $true) | Select-Object -First 1
    if ($null -eq $fn) { throw "找不到函数 $Name" }
    return $fn.Extent.Text
}

# ---------------------------------------------------------------- 装载纯函数
. ([scriptblock]::Create((Get-FunctionText $target 'Get-NearestMp3Kbps')))
. ([scriptblock]::Create((Get-FunctionText $target 'Get-UploadPlan')))
$script:ValidMp3Kbps = @(8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320)
$text = Get-Content -LiteralPath $target -Raw
$declaredRates = [regex]::Match($text, '(?m)^\$script:ValidMp3Kbps\s*=\s*@\(([^)]*)\)')
$declaredValues = @($declaredRates.Groups[1].Value -split ',' | ForEach-Object { [int]$_.Trim() })
Assert-That (($declaredValues -join ',') -eq ($script:ValidMp3Kbps -join ',')) '码率档位 / 与脚本一致' ("测试内置档位与脚本声明不同：" + ($declaredValues -join ','))

# ---------------------------------------------------------------- 0. 结构与默认值（V3.29.30）
# 复审 F-132/F-137 的两条整改都必须留在脚本里：一次 ffprobe/ffmpeg 没有默认超时，
# 坏盘或掉线的 SMB 会把整批永久挂住；单文件异常也必须变成 FAILED 行而不是带走整批。
$defaultTimeout = [regex]::Match($text, '(?m)^\s*\[int\]\$TimeoutSeconds\s*=\s*(\d+)').Groups[1].Value
Assert-That ($defaultTimeout -eq '120') '参数 / -TimeoutSeconds 默认 120' ("默认 $defaultTimeout")
$hasPublishFn = ($text -match '(?m)^function Publish-UploadFile\s*\{')
$hasPerFileCatch = ($text -match '处理异常：') -and ($text -notmatch '\[IO\.File\]::Move\(\$produced')
Assert-That ($hasPublishFn -and $hasPerFileCatch) '结构 / per-file 兜底 + 原子发布在位' ("Publish-UploadFile=$hasPublishFn per-fileCatch=$hasPerFileCatch")

# ---------------------------------------------------------------- 1. 码率对齐
Assert-That ((Get-NearestMp3Kbps 64) -eq 64) '码率 / 正好合法档不乱动' "64 → $(Get-NearestMp3Kbps 64)"
Assert-That ((Get-NearestMp3Kbps 50) -eq 48) '码率 / 中间值向下对齐' "50 → $(Get-NearestMp3Kbps 50)"
Assert-That ((Get-NearestMp3Kbps 7) -eq 8) '码率 / 低于最低档夹到 8k' "7 → $(Get-NearestMp3Kbps 7)"
Assert-That ((Get-NearestMp3Kbps 400) -eq 320) '码率 / 高于最高档夹到 320k' "400 → $(Get-NearestMp3Kbps 400)"

$mb = 1MB * 0.97

# ---------------------------------------------------------------- 2. 单文件放得下
# 真实案例：111111录音 1 = 24123.8 s，250MB 上限 → 单文件 64k 就够
$plan = Get-UploadPlan -DurationSeconds 24123.8 -MaxBytes ([long](250 * $mb)) -CeilingKbps 64 -FloorKbps 32 -SplitMode 'auto'
Assert-That ($plan.Mode -eq 'single' -and $plan.Kbps -eq 64 -and $plan.Feasible) '规划 / 6.7 小时录音用 64k 单文件' ("Mode=$($plan.Mode) Kbps=$($plan.Kbps) Feasible=$($plan.Feasible)")

# 体积只够 48k 时按算术降档，不硬用 64k
$plan = Get-UploadPlan -DurationSeconds 40200 -MaxBytes ([long](250 * $mb)) -CeilingKbps 64 -FloorKbps 32 -SplitMode 'auto'
Assert-That ($plan.Mode -eq 'single' -and $plan.Kbps -lt 64 -and $plan.Kbps -ge 32) '规划 / 按上限反推更低码率' ("Kbps=$($plan.Kbps) Mode=$($plan.Mode)")
Assert-That (($script:ValidMp3Kbps -contains $plan.Kbps)) '规划 / 反推结果落在合法档' "Kbps=$($plan.Kbps)"

# 上限码率比需要的还小时，用上限码率（更小），不会反超体积
$plan = Get-UploadPlan -DurationSeconds 60 -MaxBytes ([long](250 * $mb)) -CeilingKbps 64 -FloorKbps 32 -SplitMode 'auto'
Assert-That ($plan.Mode -eq 'single' -and $plan.Kbps -eq 64) '规划 / 短文件不超上限码率' "Kbps=$($plan.Kbps)"

# ---------------------------------------------------------------- 3. 需要切片
# 30 分钟录音 + 2MB 上限：32k 下约 7.2MB，必须切
$plan = Get-UploadPlan -DurationSeconds 1800 -MaxBytes ([long](2 * $mb)) -CeilingKbps 64 -FloorKbps 32 -SplitMode 'auto'
Assert-That ($plan.Mode -eq 'split' -and $plan.Parts -ge 2 -and $plan.Feasible) '规划 / 下限码率放不下时切片' ("Mode=$($plan.Mode) Parts=$($plan.Parts)")
Assert-That ($plan.Kbps -eq 32) '规划 / 切片时用下限码率' "Kbps=$($plan.Kbps)"
$bytesAtFloor = 1800 * 32 * 1000 / 8
Assert-That ($plan.Parts -ge [math]::Ceiling($bytesAtFloor / (2 * $mb))) '规划 / 片数足以压进上限' ("Parts=$($plan.Parts) 至少 $([math]::Ceiling($bytesAtFloor / (2 * $mb)))")
Assert-That (($plan.SegmentSeconds * $plan.Parts) -ge 1800) '规划 / 各片时长累加覆盖全长' ("片长 $($plan.SegmentSeconds) × $($plan.Parts)")

# -SplitMode never 时同条件判不可行，而不是偷偷切
$plan = Get-UploadPlan -DurationSeconds 1800 -MaxBytes ([long](2 * $mb)) -CeilingKbps 64 -FloorKbps 32 -SplitMode 'never'
Assert-That ((-not $plan.Feasible) -and $plan.Mode -eq 'single') '规划 / never 拒绝切片' ("Feasible=$($plan.Feasible) Mode=$($plan.Mode)")

# 退化输入：时长 0 / 上限 0 / 下限高于上限
Assert-That (-not (Get-UploadPlan -DurationSeconds 0 -MaxBytes ([long]$mb) -CeilingKbps 64 -FloorKbps 32).Feasible) '规划 / 时长 0 不可行' ''
Assert-That (-not (Get-UploadPlan -DurationSeconds 60 -MaxBytes 0 -CeilingKbps 64 -FloorKbps 32).Feasible) '规划 / 上限 0 不可行' ''
Assert-That (-not (Get-UploadPlan -DurationSeconds 60 -MaxBytes ([long]$mb) -CeilingKbps 32 -FloorKbps 64).Feasible) '规划 / 下限高于上限不可行' ''

# ---------------------------------------------------------------- 4. 端到端
$work = Join-Path ([IO.Path]::GetTempPath()) ("upload-fit-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
$srcDir = Join-Path $work '源'
$outDir = Join-Path $work '压缩'
New-Item -ItemType Directory -Path $srcDir -Force | Out-Null
$pwshExe = (Get-Command pwsh).Source

function Invoke-Target {
    # 必须起子进程：被测脚本以 exit 结尾，同进程 & 调用会把测试脚本一起退掉。
    param([string[]]$TargetArgs)
    $out = & $pwshExe -NoProfile -NonInteractive -File $target @TargetArgs 2>&1 | Out-String
    return [pscustomobject]@{ Output = $out; ExitCode = $LASTEXITCODE }
}

try {
    $src = Join-Path $srcDir '测试录音.mp3'
    # V3.25.15 起 Compress-AudioForUpload.ps1 的报表默认落 %LOCALAPPDATA%\FFmpegBatchEncoder\logs\upload，
    # 不再写 <输出根>\_logs。这里每次运行都显式给 -LogDir：4.6 要在 <切片输出>\_logs 里找报表，
    # 顺便让整个测试不再往用户真实日志根里写文件。
    # 90 秒 320k 立体声源：体积 3.6MB，正好用来验证"高于上限才处理"
    $genArgs = @('-hide_banner', '-nostdin', '-y', '-v', 'error', '-f', 'lavfi',
        '-i', 'sine=frequency=440:duration=90', '-c:a', 'libmp3lame', '-b:a', '320k', '-ac', '2', $src)
    & ffmpeg @genArgs
    Assert-That ((Test-Path -LiteralPath $src) -and ((Get-Item -LiteralPath $src).Length -gt 1MB)) '端到端 / 合成 320k 样片' "源 $([math]::Round((Get-Item -LiteralPath $src -ErrorAction SilentlyContinue).Length / 1MB, 2)) MB"

    # 4.1 已是小文件：不产出
    $outSmall = Join-Path $work '小上限'
    $run = Invoke-Target @('-InputPath', $src, '-OutputPath', $outSmall, '-MaxSizeMB', '250', '-LogDir', (Join-Path $outSmall '_logs'), '-ExitWithCode')
    Assert-That ($run.ExitCode -eq 0 -and $run.Output -match 'SKIPPED_WITHIN_LIMIT') '端到端 / 未超上限不产出' ("exit=$($run.ExitCode)")
    Assert-That (@(Get-ChildItem -LiteralPath $outSmall -Filter '*.mp3' -File -ErrorAction SilentlyContinue).Count -eq 0) '端到端 / 未超上限零产物' '产生了不该有的产物'

    # 4.1b 0.97 折扣只用于规划，不用于"要不要重压"（V3.29.30，复审 F-135）：
    # 源体积落在 0.97×上限与 1.0×上限之间时必须判 SKIPPED_WITHIN_LIMIT，不能白掉一次质量。
    $srcLen = (Get-Item -LiteralPath $src).Length
    $boundaryMB = [math]::Ceiling(($srcLen / 1MB) * 10000) / 10000
    $boundaryArg = [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0:0.####}', $boundaryMB)
    $outBoundary = Join-Path $work '边界上限'
    $run = Invoke-Target @('-InputPath', $src, '-OutputPath', $outBoundary, '-MaxSizeMB', $boundaryArg, '-LogDir', (Join-Path $outBoundary '_logs'), '-ExitWithCode')
    $boundaryOut = @(Get-ChildItem -LiteralPath $outBoundary -Filter '*.mp3' -File -ErrorAction SilentlyContinue)
    Assert-That ($run.ExitCode -eq 0 -and $run.Output -match 'SKIPPED_WITHIN_LIMIT' -and $boundaryOut.Count -eq 0) '端到端 / 0.97×与 1.0×之间不重压' ("上限 $boundaryArg MB，产物 $($boundaryOut.Count) 个")

    # 4.2 计划模式：零产物
    $outPlan = Join-Path $work '计划'
    $run = Invoke-Target @('-InputPath', $src, '-OutputPath', $outPlan, '-MaxSizeMB', '0.3', '-LogDir', (Join-Path $outPlan '_logs'), '-WhatIf')
    Assert-That ($run.Output -match 'PLANNED' -and $run.ExitCode -eq 0) '端到端 / -WhatIf 只规划' ("exit=$($run.ExitCode)")
    Assert-That (@(Get-ChildItem -LiteralPath $outPlan -Filter '*.mp3' -File -ErrorAction SilentlyContinue).Count -eq 0) '端到端 / -WhatIf 零产物' '计划模式写了产物'

    # 4.3 切片：90 秒 / 0.3MB 上限，32k 下限下约 360KB，必须切两片以上
    $outSplit = Join-Path $work '切片'
    $run = Invoke-Target @('-InputPath', $src, '-OutputPath', $outSplit, '-MaxSizeMB', '0.3', '-LogDir', (Join-Path $outSplit '_logs'), '-ExitWithCode')
    Assert-That ($run.ExitCode -eq 0 -and $run.Output -match 'COMPLETED') '端到端 / 超限时切片成功' ("exit=$($run.ExitCode)")
    $parts = @(Get-ChildItem -LiteralPath $outSplit -Filter '*.mp3' -File | Sort-Object Name)
    Assert-That ($parts.Count -ge 2) '端到端 / 超限时切片' "片数 $($parts.Count)"
    $overLimit = @($parts | Where-Object { $_.Length -gt (0.3 * 1MB) })
    Assert-That ($overLimit.Count -eq 0) '端到端 / 每片都不超上限' ("超限片：" + (@($overLimit | ForEach-Object { $_.Name }) -join ','))
    $sumSeconds = 0.0
    foreach ($part in $parts) {
        $probe = & ffprobe -v error -show_entries format=duration -of csv=p=0 $part.FullName
        $sumSeconds += [double]$probe
    }
    # 切片在帧边界下刀，各片实测时长累加允许几百毫秒误差
    Assert-That ([math]::Abs($sumSeconds - 90) -le 2) '端到端 / 各片时长累加≈90s' ("累加 $([math]::Round($sumSeconds, 2))s")

    # 4.3b 多音轨必须告警（V3.29.30，复审 F-136）：-map 0:a:0 只压首条，其余音轨不进产物。
    $multi = Join-Path $srcDir '双轨.mka'
    & ffmpeg -hide_banner -nostdin -y -v error -f lavfi -i 'sine=frequency=300:duration=90' `
        -f lavfi -i 'sine=frequency=600:duration=90' -map 0:a -map 1:a `
        -c:a libmp3lame -b:a 320k -ac 2 $multi
    $outMulti = Join-Path $work '多音轨'
    $run = Invoke-Target @('-InputPath', $multi, '-OutputPath', $outMulti, '-MaxSizeMB', '0.3', '-LogDir', (Join-Path $outMulti '_logs'), '-ExitWithCode')
    Assert-That ($run.ExitCode -eq 0 -and $run.Output -match '条音轨' -and $run.Output -match 'COMPLETED') '端到端 / 多音轨告警且照常产出' ("exit=$($run.ExitCode)")

    # 4.4 幂等：重跑不重编码
    $run = Invoke-Target @('-InputPath', $src, '-OutputPath', $outSplit, '-MaxSizeMB', '0.3', '-LogDir', (Join-Path $outSplit '_logs'), '-ExitWithCode')
    Assert-That ($run.Output -match 'SKIPPED_EXISTS' -and $run.Output -notmatch 'COMPLETED') '端到端 / 重跑判 SKIPPED_EXISTS' '重跑又编了一遍'

    # 4.4b -Force 覆盖走原子发布（V3.29.30，复审 F-132）：覆盖后不留备份、不留临时目录。
    $beforeForce = @(Get-ChildItem -LiteralPath $outSplit -Filter '*.mp3' -File | Sort-Object Name | ForEach-Object { $_.LastWriteTimeUtc.Ticks })
    $run = Invoke-Target @('-InputPath', $src, '-OutputPath', $outSplit, '-MaxSizeMB', '0.3', '-LogDir', (Join-Path $outSplit '_logs'), '-Force', '-ExitWithCode')
    $afterForce = @(Get-ChildItem -LiteralPath $outSplit -Filter '*.mp3' -File | Sort-Object Name | ForEach-Object { $_.LastWriteTimeUtc.Ticks })
    $bakLeft = @(Get-ChildItem -LiteralPath $outSplit -Recurse -Force -Filter '*upload-bak-*' -ErrorAction SilentlyContinue)
    $tmpLeft = @(Get-ChildItem -LiteralPath $outSplit -Recurse -Force -Directory -Filter '.upload-*.tmp' -ErrorAction SilentlyContinue)
    $rewritten = (($beforeForce -join ',') -ne ($afterForce -join ','))
    Assert-That ($run.ExitCode -eq 0 -and $run.Output -match 'COMPLETED' -and $rewritten -and $bakLeft.Count -eq 0 -and $tmpLeft.Count -eq 0) '端到端 / -Force 原子覆盖且无残留' ("exit=$($run.ExitCode) 备份 $($bakLeft.Count) 临时 $($tmpLeft.Count)")

    # 4.5 产物不被当成输入（递归扫描目录、默认输出到 <输入根>\压缩）
    $outNested = Join-Path $srcDir '压缩'
    $run = Invoke-Target @('-InputPath', $srcDir, '-MaxSizeMB', '0.3', '-LogDir', (Join-Path $outNested '_logs'), '-ExitWithCode')
    $nestedParts = @(Get-ChildItem -LiteralPath $outNested -Filter '*.mp3' -File -ErrorAction SilentlyContinue)
    Assert-That ($nestedParts.Count -ge 2) '端到端 / 默认落 <输入根>\压缩' "产物 $($nestedParts.Count) 个"
    $second = Invoke-Target @('-InputPath', $srcDir, '-MaxSizeMB', '0.3', '-LogDir', (Join-Path $outNested '_logs'), '-ExitWithCode')
    Assert-That ($second.Output -notmatch 'COMPLETED') '端到端 / 产物目录不进候选' '第二次运行又编了产物'

    # 4.6 报表
    $reports = @(Get-ChildItem -LiteralPath (Join-Path $outSplit '_logs') -Filter 'upload-*.csv' -File -ErrorAction SilentlyContinue)
    Assert-That ($reports.Count -ge 1) '端到端 / 写出 CSV 报表' '没有报表'
    if ($reports.Count -ge 1) {
        $header = Get-Content -LiteralPath $reports[0].FullName -TotalCount 1
        Assert-That ($header -match 'ReductionPct' -and $header -match 'Parts') '端到端 / 报表列齐全' "表头 $header"
    }
}
finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

$total = $passed + $failures.Count
if ($failures.Count -gt 0) {
    Write-Host ""
    Write-Host ("上传压缩回归：PASS {0} / FAIL {1}（共 {2} 项）" -f $passed, $failures.Count, $total) -ForegroundColor Red
    throw ("断言失败：`n - " + ($failures -join "`n - "))
}
Write-Host ""
Write-Host ("上传压缩回归：PASS {0} / FAIL 0（共 {1} 项）" -f $passed, $total) -ForegroundColor Green

# TEST-COUNT: 36
