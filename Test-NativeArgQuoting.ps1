#Requires -Version 7.0
# 命令行引号函数的回归（V3.29.31，复审 D-115）。
#
# 背景：视频引擎的编码主路径以前用 `$psi.Arguments` 拼字符串（手写 Quote-WindowsArgument），
# 而探测/校验走 ArgumentList——两条转义路径并存，且那个引号函数全仓无测试。
# V3.29.31 把视频侧统一到 ArgumentList 并删掉了那份手写实现；仍然保留两处手写实现的脚本
# （`Add-VideoThumbnail.ps1`、`Compress-AudioForUpload.ps1` 仍声明 5.1 兼容，没有 ArgumentList），
# 本测试把它们钉住：不比对"生成的字符串长什么样"，而是**真的起一个子进程**，
# 断言子进程收到的 argv 与原始值逐个相同——只有这样才能覆盖引号/反斜杠/空串/元字符的转义语义。
# V3.29.97 补一段：子进程的 stdout 解码口径必须钉死 UTF-8。否则在中文 Windows 上按 936 解码时，
# 全角冒号会把紧随其后的首字母吃进同一个双字节字符（"：PASS" → "锛歅ASS"），汇总正则从此匹配不到，
# 流水线的 SelfTest 阶段就会在自检其实全过的情况下报"没有 PASS/FAIL 汇总"。
[CmdletBinding()]
param()
# TEST-COUNT: 10

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = $PSScriptRoot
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
    $tokens = $null; $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count -gt 0) { throw "被测脚本有语法错误：$($parseErrors[0].Message)" }
    $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name }, $true) | Select-Object -First 1
    if ($null -eq $fn) { throw "找不到函数 $Name（$Path）" }
    return $fn.Extent.Text
}

$videoScript = Join-Path $repo 'Compress-Video.ps1'
$thumbScript = Join-Path $repo 'Add-VideoThumbnail.ps1'
$uploadScript = Join-Path $repo 'Compress-AudioForUpload.ps1'
foreach ($path in @($videoScript, $thumbScript, $uploadScript)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "缺少被测脚本：$path" }
}

# ---------------------------------------------------------------- 1. 视频引擎不再有第二套转义
# V3.29.124：视频引擎函数拆到 lib\video\*.ps1，全文检查要把入口脚本与模块合在一起。
$videoText = (@(Get-Content -LiteralPath $videoScript -Raw) + @(Get-ChildItem -LiteralPath (Join-Path $repo 'lib\video') -Filter '*.ps1' -File | Sort-Object Name | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw })) -join "`n"
Assert-That (($videoText -notmatch '\$psi\.Arguments\s*=') -and ($videoText -match '\$psi\.ArgumentList\.Add')) `
    '视频引擎 / 编码主路径走 ArgumentList' 'Compress-Video.ps1 里仍有 $psi.Arguments 拼串，或没有 ArgumentList.Add'
Assert-That (($videoText -notmatch 'function\s+Quote-WindowsArgument') -and ($videoText -notmatch 'Quote-WindowsArgument\s*\(')) `
    '视频引擎 / 手写引号函数已删除' 'Quote-WindowsArgument 仍有定义或调用（删掉 ArgumentList 之外的二义路径）'

# ---------------------------------------------------------------- 2. 两处仍手写的实现：真实进程往返
$quoters = @(
    [pscustomobject]@{ Name = 'Add-VideoThumbnail.ConvertTo-NativeArg'; Script = $thumbScript },
    [pscustomobject]@{ Name = 'Compress-AudioForUpload.ConvertTo-NativeArg'; Script = $uploadScript }
)

$work = Join-Path ([IO.Path]::GetTempPath()) ('nativearg-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $work -Force | Out-Null
$helper = Join-Path $work 'echo-args.ps1'
# 子进程的重定向 stdout 受控制台代码页影响（本机上中文会被写成 GBK 再按 UTF-8 读成乱码），
# 所以让 helper 把回读结果按 UTF-8 落盘，测试侧直接读文件，绕开控制台编码。
$helperSource = @'
$i = 0
$lines = foreach ($a in $args) { $i++; "ARG[$i]=<$a>" }
[IO.File]::WriteAllLines($env:ECHO_ARGS_OUT, [string[]]$lines, [Text.UTF8Encoding]::new($false))
'@
[IO.File]::WriteAllText($helper, $helperSource + "`n", [Text.UTF8Encoding]::new($false))
$pwshExe = (Get-Command pwsh).Source

function Invoke-WithQuoter([scriptblock]$Quoter, [string[]]$Values, [string]$Helper, [string]$WorkDir) {
    # 用被测函数拼出 Arguments 字符串，真起一个 pwsh 读回 argv。
    $resultFile = Join-Path $WorkDir ('argv-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.txt')
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $script:pwshExe
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $psi.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
    $psi.Environment['ECHO_ARGS_OUT'] = $resultFile
    $all = @('-NoProfile', '-NonInteractive', '-File', $Helper) + $Values
    $quoted = foreach ($value in $all) { & $Quoter ([string]$value) }
    $psi.Arguments = [string]::Join(' ', [string[]]$quoted)

    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $psi
    [void]$process.Start()
    $outTask = $process.StandardOutput.ReadToEndAsync()
    $errTask = $process.StandardError.ReadToEndAsync()
    [void]$process.WaitForExit(60000)
    $stdout = $outTask.GetAwaiter().GetResult()
    $stderr = $errTask.GetAwaiter().GetResult()
    $code = $process.ExitCode
    $process.Dispose()

    $parsed = New-Object System.Collections.Generic.List[string]
    if (Test-Path -LiteralPath $resultFile -PathType Leaf) {
        foreach ($line in [IO.File]::ReadAllLines($resultFile, [Text.UTF8Encoding]::new($false))) {
            if ($line -match '^ARG\[\d+\]=<(.*)>$') { $parsed.Add($Matches[1]) }
        }
        Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue
    }
    return [pscustomobject]@{ ExitCode = $code; Values = $parsed.ToArray(); StdErr = $stderr }
}

$cases = @(
    'plain',
    'with space',
    'C:\dir with space\file name.mp4',
    'trailing\',
    'C:\path with space\',
    'has"quote',
    'a\"b',
    'meta& | < > ^ %',
    '-flag=value with space',
    '',
    '中文 目录\文件.mp4'
)

try {
    foreach ($item in $quoters) {
        $text = Get-FunctionText $item.Script 'ConvertTo-NativeArg'
        . ([scriptblock]::Create($text))
        $quoter = ${function:ConvertTo-NativeArg}
        $ok = $false
        $detail = ''
        try {
            $run = Invoke-WithQuoter -Quoter $quoter -Values $cases -Helper $helper -WorkDir $work
            $ok = ($run.ExitCode -eq 0) -and ($run.Values.Count -eq $cases.Count)
            if ($ok) {
                for ($i = 0; $i -lt $cases.Count; $i++) {
                    if ($run.Values[$i] -cne $cases[$i]) {
                        $ok = $false
                        $detail = ("第 {0} 个参数：期望 <{1}>，实到 <{2}>" -f ($i + 1), $cases[$i], $run.Values[$i])
                        break
                    }
                }
            }
            else {
                $detail = ("exit={0}，回读 {1}/{2} 个参数 {3}" -f $run.ExitCode, $run.Values.Count, $cases.Count, $run.StdErr.Trim())
            }
        }
        catch {
            $ok = $false
            $detail = $_.Exception.Message
        }
        Assert-That $ok ("{0} / 特殊参数往返一致" -f $item.Name) $detail

        $simple = & $quoter 'plain'
        $spaced = & $quoter 'with space'
        Assert-That (($simple -eq 'plain') -and ($spaced -eq '"with space"')) `
            ("{0} / 简单参数不加引号、含空格才加" -f $item.Name) ("plain=<{0}> spaced=<{1}>" -f $simple, $spaced)
    }
}
finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}


# V3.29.95：Start-Process 的 -ArgumentList 是「把数组拼成一个命令行字符串」的语义——元素里的路径
# 必须自己带引号，否则仓库或临时目录含空格时子进程根本起不来（复审报告 P2 的原话）。这里两头夹住：
# 静态扫全仓不许有裸路径元素；行为上真起一次子进程，证明「加引号能起、不加就该失败」。
$bareArgHits = New-Object System.Collections.Generic.List[string]
Get-ChildItem -LiteralPath $repo -Filter *.ps1 -Recurse -File |
    Where-Object { $_.FullName -notmatch '\\\.git\\' } |
    ForEach-Object {
        $file = $_
        $tokens = $null
        $parseErrors = $null
        $fileAst = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors -and $parseErrors.Count -gt 0) { $bareArgHits.Add(("{0}:1 解析失败（{1}）——扫不到不代表没有" -f $file.Name, $parseErrors[0].Message)); return }
        $fileAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Start-Process' }, $true) | ForEach-Object {
            $elements = $_.CommandElements
            for ($i = 0; $i -lt $elements.Count; $i++) {
                $el = $elements[$i]
                if (-not ($el -is [System.Management.Automation.Language.CommandParameterAst])) { continue }
                if ($el.ParameterName -notin @('ArgumentList', 'Args')) { continue }
                $value = if ($el.Argument) { $el.Argument } elseif (($i + 1) -lt $elements.Count) { $elements[$i + 1] } else { $null }
                if (-not $value) { continue }
                $items = @()
                if ($value -is [System.Management.Automation.Language.ArrayLiteralAst]) { $items = $value.Elements }
                elseif ($value -is [System.Management.Automation.Language.ArrayExpressionAst]) {
                    $pipeline = $value.SubExpression.Statements[0].PipelineElements
                    # V3.29.124：@("x") 这类单表达式数组的 Expression 不是 ArrayLiteralAst，没有 .Elements；按单元素处理。
                    if (($pipeline.Count -eq 1) -and ($pipeline[0] -is [System.Management.Automation.Language.CommandExpressionAst])) {
                        $expr = $pipeline[0].Expression
                        if ($expr -is [System.Management.Automation.Language.ArrayLiteralAst]) { $items = $expr.Elements }
                        else { $items = @($expr) }
                    }
                    else { $items = $pipeline }
                }
                else { continue }  # 整个参数表就是一个变量：已经由调用方拼好引号，静态判不了，交给下面那条行为断言
                foreach ($item in $items) {
                    $text = $item.Extent.Text.Trim()
                    if ($item -is [System.Management.Automation.Language.StringConstantExpressionAst]) { continue }
                    if ($item -is [System.Management.Automation.Language.VariableExpressionAst]) { continue }  # 变量由调用方运行时拼好，静态判不了
                    if ($text -match "^\(*'`"") { continue }
                    if ($text -match '^"') { continue }
                    if ($text -match '^-?\d+$') { continue }
                    $bareArgHits.Add(("{0}:{1} {2}" -f $file.Name, $item.Extent.StartLineNumber, $text))
                }
            }
        }
    }
Assert-That ($bareArgHits.Count -eq 0) '全仓 / Start-Process 的 -ArgumentList 里没有裸路径元素' ("命中 {0} 处：{1}" -f $bareArgHits.Count, ($bareArgHits -join '；'))

$spaceRoot = Join-Path ([IO.Path]::GetTempPath()) ('fbe quoting ' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$spaceRoot = Join-Path $spaceRoot '带 空格'
$pwshExe = (Get-Command pwsh -ErrorAction Stop).Source
try {
    New-Item -ItemType Directory -Force -Path $spaceRoot | Out-Null
    $probePath = Join-Path $spaceRoot 'probe.ps1'
    $probeBody = 'param([string]$Marker)' + [Environment]::NewLine + '[IO.File]::WriteAllText($Marker, $PSCommandPath)' + [Environment]::NewLine
    [IO.File]::WriteAllText($probePath, $probeBody, (New-Object System.Text.UTF8Encoding($true)))
    $quotedMarker = Join-Path $spaceRoot 'quoted.txt'
    $bareMarker = Join-Path $spaceRoot 'bare.txt'
    $quotedRun = Start-Process -FilePath $pwshExe -ArgumentList @('-NoProfile', '-NonInteractive', '-File', ('"{0}"' -f $probePath), '-Marker', ('"{0}"' -f $quotedMarker)) -WorkingDirectory $spaceRoot -NoNewWindow -Wait -PassThru
    # 反例故意不带引号：先拼成数组变量再传，免得被上面那条静态断言当成违规（这里要的正是它失败）。
    $bareArgs = @('-NoProfile', '-NonInteractive', '-File', $probePath, '-Marker', $bareMarker)
    $bareRun = Start-Process -FilePath $pwshExe -ArgumentList $bareArgs -WorkingDirectory $spaceRoot -NoNewWindow -Wait -PassThru -RedirectStandardOutput (Join-Path $spaceRoot 'bare.out') -RedirectStandardError (Join-Path $spaceRoot 'bare.err')
    $quotedOk = ($quotedRun.ExitCode -eq 0) -and (Test-Path -LiteralPath $quotedMarker)
    $bareFailed = ($bareRun.ExitCode -ne 0) -and (-not (Test-Path -LiteralPath $bareMarker))
    Assert-That ($quotedOk -and $bareFailed) '带空格路径 / 加引号起得来、不加就该失败' ("加引号 exit={0} 标记={1}；不加引号 exit={2} 标记={3}；目录=<{4}>" -f $quotedRun.ExitCode, (Test-Path -LiteralPath $quotedMarker), $bareRun.ExitCode, (Test-Path -LiteralPath $bareMarker), $spaceRoot)
}
finally {
    if (Test-Path -LiteralPath $spaceRoot) { Remove-Item -LiteralPath $spaceRoot -Recurse -Force -ErrorAction SilentlyContinue }
}
# ---- 子进程输出解码：口径必须钉死 UTF-8（V3.29.97） ----
$pipelineText = [IO.File]::ReadAllText((Join-Path $repo 'Invoke-Pipeline.ps1'))
$encPinned = ($pipelineText -match '\$psi\.StandardOutputEncoding\s*=\s*\[Text\.UTF8Encoding\]') -and
             ($pipelineText -match '\$psi\.StandardErrorEncoding\s*=\s*\[Text\.UTF8Encoding\]')
Assert-That ($encPinned) '子进程 stdout/stderr 解码显式钉成 UTF-8' 'Invoke-Pipeline.ps1 的 Invoke-Child 未把 StandardOutputEncoding/StandardErrorEncoding 同时赋值为 UTF8Encoding'

# 控制组：证明上面那条不是空转——真的起一个输出中文全角冒号 + 汇总行的子进程，用同一套 UTF-8 口径
# 读回来必须能匹配；换成按 936 解码，同一个「：PASS」会把 P 吃进双字节字符里，正则就废了。
$emitRoot = Join-Path ([IO.Path]::GetTempPath()) ('fbe emit ' + [guid]::NewGuid().ToString('N').Substring(0, 8))
try {
    New-Item -ItemType Directory -Force -Path $emitRoot | Out-Null
    $emitter = Join-Path $emitRoot 'emitter.ps1'
    $emitterBody = 'Write-Output "自检结果：PASS 7 / FAIL 0（共 7 项）"' + [Environment]::NewLine
    [IO.File]::WriteAllText($emitter, $emitterBody, (New-Object System.Text.UTF8Encoding($true)))
    $emitterPsi = [Diagnostics.ProcessStartInfo]::new()
    $emitterPsi.FileName = $pwshExe
    foreach ($emitterArg in @('-NoProfile', '-NonInteractive', '-File', $emitter)) { [void]$emitterPsi.ArgumentList.Add([string]$emitterArg) }
    $emitterPsi.UseShellExecute = $false
    $emitterPsi.RedirectStandardOutput = $true
    $emitterPsi.RedirectStandardError = $true
    $emitterPsi.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $emitterPsi.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
    $emitterProc = [Diagnostics.Process]::new()
    $emitterProc.StartInfo = $emitterPsi
    [void]$emitterProc.Start()
    $emitterOut = $emitterProc.StandardOutput.ReadToEnd()
    [void]$emitterProc.WaitForExit(30000)
    $emitterProc.Dispose()
    $emitterMatch = [regex]::Match($emitterOut, 'PASS\s+(\d+)\s*/\s*FAIL\s+(\d+)')
    $emitterOk = $emitterMatch.Success -and $emitterMatch.Groups[1].Value -eq '7' -and $emitterMatch.Groups[2].Value -eq '0'
    Assert-That ($emitterOk) 'UTF-8 解码后中文全角冒号不再吃掉汇总行首字母' ('读回=<{0}>' -f $emitterOut.Trim())
}
finally {
    if (Test-Path -LiteralPath $emitRoot) { Remove-Item -LiteralPath $emitRoot -Recurse -Force -ErrorAction SilentlyContinue }
}
$total = $passed + $failures.Count
if ($failures.Count -gt 0) {
    Write-Host ""
    Write-Host ("命令行引号回归：PASS {0} / FAIL {1}（共 {2} 项）" -f $passed, $failures.Count, $total) -ForegroundColor Red
    throw ("断言失败：`n - " + ($failures -join "`n - "))
}
Write-Host ""
Write-Host ("命令行引号回归：PASS {0} / FAIL 0（共 {1} 项）" -f $passed, $total) -ForegroundColor Green
