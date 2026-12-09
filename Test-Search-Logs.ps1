#Requires -Version 7.0
# Search-Logs.ps1 回归（V3.29.35，复审「先全量入内存再 -Last」那条）。
#
# 旧实现把每条解析出来的记录都堆进 $records，最后才 -Last 截断：默认 -Last 100，但大日志目录下
# 内存占用跟日志总量成正比。现在过滤在入库时做、命中结果只保留有界 top-N。
# 这个测试同时钉住"截断"与"计数"两件事——改内存口径最容易悄悄改坏的就是它们。
[CmdletBinding()]
param(
    [string]$WorkDirectory = (Join-Path $env:TEMP ("search-logs-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))),
    [switch]$KeepArtifacts
)
# TEST-COUNT: 10
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = $PSScriptRoot
$script = Join-Path $repo 'Search-Logs.ps1'
if (-not (Test-Path -LiteralPath $script -PathType Leaf)) { throw "缺少被测脚本：$script" }
$pwshExe = (Get-Process -Id $PID).Path

$passed = 0
$failures = New-Object System.Collections.Generic.List[string]
function Assert-That([bool]$Condition, [string]$Label, [string]$Detail) {
    if ($Condition) { $script:passed++; Write-Host "[PASS] $Label" }
    else { $script:failures.Add("$Label：$Detail"); Write-Host "[FAIL] $Label — $Detail" }
}

if (Test-Path -LiteralPath $WorkDirectory) {
    if (@(Get-ChildItem -LiteralPath $WorkDirectory -Force).Count -gt 0) { throw "测试目录必须为空：$WorkDirectory" }
} else { New-Item -ItemType Directory -Force -Path $WorkDirectory | Out-Null }
$WorkDirectory = (Resolve-Path -LiteralPath $WorkDirectory).Path

$run = {
    param([string[]]$Extra)
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script, '-Root', $WorkDirectory) + $Extra
    return (& $pwshExe @all 2>&1 | ForEach-Object { [string]$_ })
}

$runAt = {
    param([string]$Root, [string[]]$Extra)
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script, '-Root', $Root) + $Extra
    return (& $pwshExe @all 2>&1 | ForEach-Object { [string]$_ })
}

try {
    # 500 条事件：probe-1（最旧）… probe-500（最新）；每 5 条里有一条带 "needle"
    $events = Join-Path $WorkDirectory 'events-video-regression.jsonl'
    $base = [datetime]::new(2026, 12, 8, 0, 0, 0, [DateTimeKind]::Utc)
    $lines = foreach ($i in 1..500) {
        $needle = if ($i % 5 -eq 0) { ' needle' } else { '' }
        # 键名必须是引擎真正写的那几个（timestamp/event/level/message）：其余键会被收进 Details，
        # 不会参与时间排序——用错键名的话这个测试就变成"比较同一条文件 mtime"，什么都证明不了。
        '{"timestamp":"' + $base.AddSeconds($i).ToString('o') + '","event":"probe-' + $i + '","level":"INFO","message":"msg ' + $i + $needle + '"}'
    }
    [IO.File]::WriteAllLines($events, [string[]]$lines, [Text.UTF8Encoding]::new($false))

    # 1) -Last 5：只出 5 行，且是最新的 5 条（降序）
    $out5 = & $run @('-Last', '5')
    $rows5 = @($out5 | Where-Object { $_ -match 'probe-\d+' })
    $okRows = $rows5.Count -eq 5 -and $rows5[0] -match 'probe-500' -and $rows5[4] -match 'probe-496'
    Assert-That $okRows '-Last 5 / 取最新 5 条且降序' ("count={0} 首={1} 末={2}" -f $rows5.Count, $rows5[0], $rows5[-1])

    $countLine = @($out5 | Where-Object { $_ -match '匹配记录' })
    Assert-That ($countLine.Count -eq 1 -and $countLine[0] -match '匹配记录：500 / 总收集记录：500') '-Last 5 / 计数仍是全量 500/500' ($countLine -join ' | ')

    # 2) 默认 -Last 100
    $outDefault = & $run @()
    Assert-That (@($outDefault | Where-Object { $_ -match 'probe-\d+' }).Count -eq 100) '默认 / -Last 缺省 100 条' ("count={0}" -f @($outDefault | Where-Object { $_ -match 'probe-\d+' }).Count)

    # 3) -Last 0：不限，全量返回
    $outAll = & $run @('-Last', '0')
    Assert-That (@($outAll | Where-Object { $_ -match 'probe-\d+' }).Count -eq 500) '-Last 0 / 不限时返回全部 500 条' ("count={0}" -f @($outAll | Where-Object { $_ -match 'probe-\d+' }).Count)

    # 4) 关键词过滤与截断同时生效：100 条命中，取最新 3 条
    $outKey = & $run @('-Keyword', 'needle', '-Last', '3')
    $rowsKey = @($outKey | Where-Object { $_ -match 'probe-\d+' })
    $keyLine = @($outKey | Where-Object { $_ -match '匹配记录' })
    Assert-That ($rowsKey.Count -eq 3 -and $keyLine[0] -match '匹配记录：100 / 总收集记录：500') '过滤 + 截断 / 命中 100 条只出 3 条' ("rows={0} 计数={1}" -f $rowsKey.Count, ($keyLine -join ''))

    # 5) CSV 导出跟随 -Last
    $csv = Join-Path $WorkDirectory 'export.csv'
    [void](& $run @('-Last', '7', '-ExportCsv', $csv))
    $csvLines = if (Test-Path -LiteralPath $csv) { @([IO.File]::ReadAllLines($csv)) } else { @() }
    Assert-That ($csvLines.Count -eq 8) '导出 / -Last 7 → 表头 + 7 行' ("lines={0}" -f $csvLines.Count)

    # 6/7) CSV 公式注入：中和范围是"整行所有字符串属性"，不是点名的那 8 列。
    # 这里故意让 message 以 = 开头（旧实现已覆盖），resolutionClass 以 + 开头（旧实现漏掉的那类列）。
    $injDir = Join-Path $WorkDirectory 'inject-root'
    New-Item -ItemType Directory -Force -Path $injDir | Out-Null
    $injEvents = Join-Path $injDir 'events-video-inject.jsonl'
    $injLine = '{"timestamp":"2026-12-08T00:00:01.0000000Z","event":"inject","level":"INFO","message":"=cmd| calc!A0","profile":"-1","resolutionClass":"+42"}'
    [IO.File]::WriteAllText($injEvents, $injLine + "`n", [Text.UTF8Encoding]::new($false))
    $injCsv = Join-Path $WorkDirectory 'inject.csv'
    [void](& $runAt $injDir @('-Last', '0', '-ExportCsv', $injCsv))
    $injText = if (Test-Path -LiteralPath $injCsv) { [IO.File]::ReadAllText($injCsv) } else { '' }
    Assert-That ($injText.Contains("'=cmd| calc")) '导出 / message 以 = 开头被中和' ("含前导单引号={0}" -f $injText.Contains("'=cmd| calc"))
    Assert-That ($injText.Contains("'+42")) '导出 / resolutionClass 以 + 开头被中和（旧实现漏掉的列）' ("含前导单引号={0}" -f $injText.Contains("'+42"))

    # 8/9) 旧版文本日志（没有配对 JSONL 的批次）走流式读取后照样能检索，中文不乱码。
    # 这一条盯的是 V3.29.39 把三处 Get-Content 换成 [IO.File]::ReadLines 之后语义没变：
    # 读不动时当空、逐行正则匹配、Message 原样保留。
    $txtDir = Join-Path $WorkDirectory 'text-root'
    New-Item -ItemType Directory -Force -Path $txtDir | Out-Null
    $txtLog = Join-Path $txtDir 'batch-video-20261208.log'
    $txtLines = @(
        '2026-12-08 00:10:00 [INFO] 开始批次',
        '2026-12-08 00:10:05 [INFO] 编码进度 中文测试 needle-text',
        '2026-12-08 00:10:09 [ERROR] 失败了'
    )
    [IO.File]::WriteAllLines($txtLog, [string[]]$txtLines, [Text.UTF8Encoding]::new($false))
    $txtOut = & $runAt $txtDir @('-Keyword', 'needle-text')
    Assert-That (@($txtOut | Where-Object { $_ -match 'needle-text' }).Count -eq 1) '文本日志 / 流式读取后仍能命中关键字' ($txtOut -join ' | ')
    Assert-That (@($txtOut | Where-Object { $_ -match '中文测试' }).Count -eq 1) '文本日志 / UTF-8 中文不乱码' ($txtOut -join ' | ')

    $total = $passed + $failures.Count
    if ($failures.Count -gt 0) {
        Write-Host ""
        Write-Host ("Search-Logs 回归：PASS {0} / FAIL {1}（共 {2} 项）" -f $passed, $failures.Count, $total) -ForegroundColor Red
        foreach ($f in $failures) { Write-Host ("FAILED  {0}" -f $f) -ForegroundColor Red }
        Write-Host ("现场：{0}" -f $WorkDirectory)
        exit 1
    }
    Write-Host ""
    Write-Host ("Search-Logs 回归：PASS {0} / FAIL 0（共 {1} 项）" -f $passed, $total) -ForegroundColor Green
}
finally {
    if (-not $KeepArtifacts -and $failures.Count -eq 0 -and (Test-Path -LiteralPath $WorkDirectory)) {
        Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }
}
