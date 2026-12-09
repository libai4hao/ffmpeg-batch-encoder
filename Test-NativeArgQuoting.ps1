#Requires -Version 7.0
# 命令行引号函数的回归（V3.29.31，复审 D-115）。
#
# 背景：视频引擎的编码主路径以前用 `$psi.Arguments` 拼字符串（手写 Quote-WindowsArgument），
# 而探测/校验走 ArgumentList——两条转义路径并存，且那个引号函数全仓无测试。
# V3.29.31 把视频侧统一到 ArgumentList 并删掉了那份手写实现；仍然保留两处手写实现的脚本
# （`Add-VideoThumbnail.ps1`、`Compress-AudioForUpload.ps1` 仍声明 5.1 兼容，没有 ArgumentList），
# 本测试把它们钉住：不比对"生成的字符串长什么样"，而是**真的起一个子进程**，
# 断言子进程收到的 argv 与原始值逐个相同——只有这样才能覆盖引号/反斜杠/空串/元字符的转义语义。
[CmdletBinding()]
param()
# TEST-COUNT: 6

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
$videoText = Get-Content -LiteralPath $videoScript -Raw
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

$total = $passed + $failures.Count
if ($failures.Count -gt 0) {
    Write-Host ""
    Write-Host ("命令行引号回归：PASS {0} / FAIL {1}（共 {2} 项）" -f $passed, $failures.Count, $total) -ForegroundColor Red
    throw ("断言失败：`n - " + ($failures -join "`n - "))
}
Write-Host ""
Write-Host ("命令行引号回归：PASS {0} / FAIL 0（共 {1} 项）" -f $passed, $total) -ForegroundColor Green
