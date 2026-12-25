#Requires -Version 7.0

<#
.SYNOPSIS
    图片文件名回归：中文、空格、方括号、百分号、大写扩展名、全角标点与嵌套中文目录。

.DESCRIPTION
    对应 docs/CODE-MAP.md §10.5 的 Test-Image-Filename 条目。图片侧全程用 .NET/LiteralPath 走路径，
    理论上不吃通配符，但"理论上"不算证据——这里用真实文件名跑一遍，断言：

    1. 中文 + 空格 + `[1]`、`%`、大写 `.JPG` 都能被扫描、能成功产出，产物基名不变形；
    2. 大写扩展名的产物统一落成小写扩展名（跨平台归档不出现 `A.JPG` 与 `a.jpg` 并存）；
    3. 嵌套中文目录的相对结构原样保留；
    4. 用全角句号代替点号的文件（`图。jpg`）没有真实扩展名，不算候选，也不报错；
    5. 怪文件名同样能走幂等续跑（第二次全部 SKIPPED_EXISTS、产物字节不变）。

.PARAMETER VipsPath
    libvips 的 bin 目录或 vips.exe 路径。缺省按 VIPS_HOME 与 PATH 查找。

.PARAMETER WorkRoot
    工作目录。缺省为 %TEMP%\imgname-<时间戳>，跑完自动删除。

.PARAMETER KeepArtifacts
    保留工作目录（排查失败用）。

.EXAMPLE
    .\Test-Image-Filename.ps1 -VipsPath "C:\vips\bin"
#>
[CmdletBinding()]
param(
    [string]$VipsPath = "",
    [string]$WorkRoot = "",
    [switch]$KeepArtifacts
)
# TEST-COUNT: 13

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:RepoRoot = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).ProviderPath }
$script:CompressScript = Join-Path $script:RepoRoot "Compress-Image.ps1"
$script:Results = New-Object System.Collections.ArrayList
$script:Vips = $null
$script:VipsHeader = $null
$script:Pwsh = (Get-Process -Id $PID).Path

if (-not (Test-Path -LiteralPath $script:CompressScript)) { throw "缺少主脚本：$script:CompressScript" }

# ---------------------------------------------------------------------------
# 结果记录
# ---------------------------------------------------------------------------
function Add-Result {
    param(
        [string]$Area,
        [string]$Check,
        [string]$Expected,
        [string]$Actual,
        [string]$Verdict   # PASS / FAIL / SKIP
    )
    $null = $script:Results.Add([pscustomobject]@{
        Area     = $Area
        Check    = $Check
        Expected = $Expected
        Actual   = $Actual
        Verdict  = $Verdict
    })
    $color = switch ($Verdict) { "PASS" { "Green" } "FAIL" { "Red" } default { "Gray" } }
    Write-Host ("[{0}] {1} / {2} => {3}" -f $Verdict, $Area, $Check, $Actual) -ForegroundColor $color
}

function Test-Case {
    param([string]$Name, [scriptblock]$Body)

    Write-Host ""
    Write-Host "--- $Name ---" -ForegroundColor Cyan
    try {
        & $Body
    } catch {
        Add-Result $Name "用例执行" "正常完成" "抛错：$($_.Exception.Message)" "FAIL"
    }
}

# ---------------------------------------------------------------------------
# libvips 解析与调用（路径统一转正斜杠：vips 的命令行解析会把反斜杠当转义符）
# ---------------------------------------------------------------------------
function Resolve-VipsTool {
    param([string]$ExplicitPath)

    $candidate = ""
    if (-not [string]::IsNullOrWhiteSpace($ExplicitPath)) {
        if (Test-Path -LiteralPath $ExplicitPath -PathType Container) {
            $candidate = Join-Path $ExplicitPath "vips.exe"
        } else {
            $candidate = $ExplicitPath
        }
    } elseif (-not [string]::IsNullOrWhiteSpace($env:VIPS_HOME)) {
        foreach ($relative in @("bin\vips.exe", "vips.exe")) {
            $probe = Join-Path $env:VIPS_HOME $relative
            if (Test-Path -LiteralPath $probe -PathType Leaf) { $candidate = $probe; break }
        }
    }
    if (-not $candidate) {
        $command = Get-Command "vips.exe" -ErrorAction SilentlyContinue
        if ($command) { $candidate = $command.Source }
    }
    if (-not $candidate -or -not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
        throw "找不到 vips.exe。请用 -VipsPath 指定 bin 目录或 vips.exe。"
    }
    $header = Join-Path (Split-Path -Parent $candidate) "vipsheader.exe"
    if (-not (Test-Path -LiteralPath $header -PathType Leaf)) { throw "vipsheader.exe 必须与 vips.exe 同目录：$header" }

    $script:Vips = (Resolve-Path -LiteralPath $candidate).ProviderPath
    $script:VipsHeader = (Resolve-Path -LiteralPath $header).ProviderPath
}

function Invoke-Vips {
    param([string[]]$Arguments, [switch]$AllowFailure)

    $text = & $script:Vips @Arguments 2>&1
    $code = $LASTEXITCODE
    if ($code -ne 0 -and -not $AllowFailure) {
        throw ("vips {0} 失败（退出码 {1}）：{2}" -f ($Arguments -join ' '), $code, ((@($text) -join "`n").Trim()))
    }
    return [pscustomobject]@{ ExitCode = $code; Text = (@($text) -join "`n").Trim() }
}

function ConvertTo-VipsPath([string]$Path) {
    return ($Path -replace '\\', '/')
}

function Remove-TempFile([string]$Path) {
    $windowsPath = $Path -replace '/', '\'
    if (Test-Path -LiteralPath $windowsPath) { Remove-Item -LiteralPath $windowsPath -Force }
}

function New-RgbJpeg {
    # 轻噪声 + Q100：重压到 Q85 一定变小，能稳定走到 SUCCESS 而不是 SKIPPED_NOT_SMALLER。
    param([string]$Path, [int]$Width = 800, [int]$Height = 600)

    $gray = ConvertTo-VipsPath ($Path + ".gray.v")
    $rgb = ConvertTo-VipsPath ($Path + ".rgb.v")
    Invoke-Vips @("gaussnoise", $gray, "$Width", "$Height", "--mean", "128", "--sigma", "18") | Out-Null
    Invoke-Vips @("bandjoin", "$gray $gray $gray", $rgb) | Out-Null
    Invoke-Vips @("jpegsave", $rgb, (ConvertTo-VipsPath $Path), "--Q", "100") | Out-Null
    Remove-TempFile $gray
    Remove-TempFile $rgb
}

# ---------------------------------------------------------------------------
# 调用主脚本与读取结果
# ---------------------------------------------------------------------------
function Invoke-Compress {
    param([string[]]$Arguments)

    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $script:Pwsh
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    foreach ($argument in (@("-NoProfile", "-NonInteractive", "-File", $script:CompressScript) + $Arguments)) {
        [void]$psi.ArgumentList.Add([string]$argument)
    }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $psi
    [void]$process.Start()
    $outTask = $process.StandardOutput.ReadToEndAsync()
    $errTask = $process.StandardError.ReadToEndAsync()
    $process.WaitForExit()
    $text = ($outTask.GetAwaiter().GetResult() + $errTask.GetAwaiter().GetResult())
    # 必须在 Dispose 之前取：Dispose 之后 ExitCode 读不到（会变成空值，退出码断言假失败）。
    $code = $process.ExitCode
    $process.Dispose()
    return [pscustomobject]@{ ExitCode = $code; Output = $text }
}

function Get-ReportRows {
    param([string]$OutDir)
    $logDir = Join-Path $OutDir "_logs"
    if (-not (Test-Path -LiteralPath $logDir)) { return @() }
    $report = Get-ChildItem -LiteralPath $logDir -Filter "report-image-*.csv" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime | Select-Object -Last 1
    if (-not $report) { return @() }
    return @(Import-Csv -LiteralPath $report.FullName)
}

function Format-Statuses {
    param([object[]]$Rows)
    return (($Rows | ForEach-Object { "$($_.File)=$($_.Status)" }) -join ", ")
}

function Test-StatusSet {
    param(
        [string]$Area,
        [object[]]$Rows,
        [hashtable]$Expected   # 相对路径 -> 期望状态
    )
    $actual = @{}
    foreach ($row in $Rows) { $actual[[string]$row.File] = [string]$row.Status }
    $mismatch = New-Object System.Collections.Generic.List[string]
    foreach ($name in $Expected.Keys) {
        $seen = if ($actual.ContainsKey($name)) { $actual[$name] } else { "(无记录)" }
        if ($seen -ne $Expected[$name]) { $mismatch.Add("$name 期望 $($Expected[$name]) 实际 $seen") }
    }
    $verdict = if ($mismatch.Count -eq 0) { "PASS" } else { "FAIL" }
    Add-Result $Area "逐文件状态" (($Expected.Keys | ForEach-Object { "$_=$($Expected[$_])" }) -join ", ") $(if ($verdict -eq "PASS") { Format-Statuses $Rows } else { $mismatch -join "; " }) $verdict
}

function Get-Sha256([string]$Path) {
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

# ---------------------------------------------------------------------------
# 环境准备
# ---------------------------------------------------------------------------
Resolve-VipsTool $VipsPath
$version = (& $script:Vips --version 2>&1 | Select-Object -First 1).Trim()
Write-Host "仓库：$script:RepoRoot" -ForegroundColor Cyan
Write-Host "libvips：$version（$script:Vips）" -ForegroundColor Cyan

if ([string]::IsNullOrWhiteSpace($WorkRoot)) {
    if ([string]::IsNullOrWhiteSpace($env:TEMP)) { throw "TEMP 为空，请用 -WorkRoot 显式指定工作目录。" }
    $WorkRoot = Join-Path $env:TEMP ("imgname-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
}
if (-not (Test-Path -LiteralPath $WorkRoot)) { [void][IO.Directory]::CreateDirectory($WorkRoot) }
$WorkRoot = (Resolve-Path -LiteralPath $WorkRoot).ProviderPath
Write-Host "工作目录：$WorkRoot" -ForegroundColor Cyan

function New-CaseDir([string]$Name) {
    $dir = Join-Path $WorkRoot $Name
    foreach ($child in @("src", "out")) {
        [void][IO.Directory]::CreateDirectory((Join-Path $dir $child))
    }
    return $dir
}

# 名字 → 期望产物相对路径（产物扩展名统一小写）
$script:Cases = @(
    @{ Source = "测试 图片[1].jpg";           Output = "测试 图片[1].jpg" }
    @{ Source = "全角（括号）· 副本.jpg";     Output = "全角（括号）· 副本.jpg" }
    @{ Source = "图片 100%.jpg";              Output = "图片 100%.jpg" }
    @{ Source = "UPPER.JPG";                  Output = "UPPER.jpg" }
    @{ Source = "照片 2026\子目录\图 2 (副本).jpg"; Output = "照片 2026\子目录\图 2 (副本).jpg" }
)

try {
    # =======================================================================
    # 用例 1：怪文件名批量处理
    # =======================================================================
    Test-Case "怪文件名批量" {
        $dir = New-CaseDir "names"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        $tmp = Join-Path $dir "tmp"
        [void][IO.Directory]::CreateDirectory($tmp)

        $seed = Join-Path $tmp "seed.jpg"
        New-RgbJpeg $seed 800 600
        foreach ($case in $script:Cases) {
            $target = Join-Path $src $case.Source
            $parent = Split-Path -Parent $target
            if (-not (Test-Path -LiteralPath $parent)) { [void][IO.Directory]::CreateDirectory($parent) }
            Copy-Item -LiteralPath $seed -Destination $target -Force
        }

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-Recursive", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out

        $expected = @{}
        foreach ($case in $script:Cases) { $expected[$case.Source] = "SUCCESS" }
        Test-StatusSet "怪文件名批量" $rows $expected
        Add-Result "怪文件名批量" "退出码" "0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })

        $missing = New-Object System.Collections.Generic.List[string]
        foreach ($case in $script:Cases) {
            $target = Join-Path $out $case.Output
            if (-not (Test-Path -LiteralPath $target)) { $missing.Add($case.Output) }
            if (-not (Test-Path -LiteralPath ($target + ".image-batch.json"))) { $missing.Add($case.Output + ".image-batch.json") }
        }
        Add-Result "怪文件名批量" "产物与清单齐全且基名不变形" "$($script:Cases.Count) 组都生成" $(if ($missing.Count -eq 0) { "全部生成" } else { "缺：$($missing -join '; ')" }) $(if ($missing.Count -eq 0) { "PASS" } else { "FAIL" })

        $upperLower = Test-Path -LiteralPath (Join-Path $out "UPPER.jpg")
        $upperLiteral = @(Get-ChildItem -LiteralPath $out -File -Filter "UPPER.*" -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -ceq ".JPG" })
        Add-Result "怪文件名批量" "大写扩展名落成小写" "UPPER.jpg 存在且无 .JPG 产物" "UPPER.jpg=$upperLower / 大写产物 $($upperLiteral.Count) 个" $(if ($upperLower -and $upperLiteral.Count -eq 0) { "PASS" } else { "FAIL" })

        $nested = Test-Path -LiteralPath (Join-Path $out "照片 2026\子目录\图 2 (副本).jpg")
        Add-Result "怪文件名批量" "嵌套中文目录结构保留" "照片 2026\子目录\ 下产物存在" $(if ($nested) { "存在" } else { "缺失" }) $(if ($nested) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 2：全角句号代替点号 → 没有真实扩展名，不算候选也不报错
    # =======================================================================
    Test-Case "伪扩展名不算候选" {
        $dir = Join-Path $WorkRoot "names"
        $src = Join-Path $dir "src-fake"
        $out = Join-Path $dir "out2"
        [void][IO.Directory]::CreateDirectory($src)
        [void][IO.Directory]::CreateDirectory($out)

        # 注意这里是 U+3002 全角句号，文件名里没有 ASCII 点，[IO.Path]::GetExtension 返回空。
        $fake = Join-Path $src "全角（括号）。jpg"
        Copy-Item -LiteralPath (Join-Path $WorkRoot "names\src\测试 图片[1].jpg") -Destination $fake -Force

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out
        $extension = [IO.Path]::GetExtension((Split-Path -Leaf $fake))
        $seen = @($rows).Count
        Add-Result "伪扩展名不算候选" "无 ASCII 点的文件不进候选" "GetExtension 为空 / CSV 0 行 / exit=2（无候选）" "扩展名='$extension' / CSV 行数=$seen / exit=$($run.ExitCode)" $(if ($extension -eq "" -and $seen -eq 0 -and $run.ExitCode -eq 2) { "PASS" } else { "FAIL" })

        $stray = @(Get-ChildItem -LiteralPath $out -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Directory.Name -ne "_logs" })
        Add-Result "伪扩展名不算候选" "不产生对应产物" "0 个" "$($stray.Count) 个" $(if ($stray.Count -eq 0) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 3：怪文件名同样能幂等续跑
    # =======================================================================
    Test-Case "怪文件名续跑" {
        $dir = Join-Path $WorkRoot "names"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        $before = @{}
        foreach ($case in $script:Cases) { $before[$case.Source] = (Get-Sha256 (Join-Path $out $case.Output)) }

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-Recursive", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out
        $expected = @{}
        foreach ($case in $script:Cases) { $expected[$case.Source] = "SKIPPED_EXISTS" }
        Test-StatusSet "怪文件名续跑" $rows $expected

        $changed = New-Object System.Collections.Generic.List[string]
        foreach ($case in $script:Cases) {
            if ((Get-Sha256 (Join-Path $out $case.Output)) -ne $before[$case.Source]) { $changed.Add($case.Output) }
        }
        Add-Result "怪文件名续跑" "产物未被重写" "字节不变" $(if ($changed.Count -eq 0) { "$($script:Cases.Count)/$($script:Cases.Count) 未变" } else { "变了：$($changed -join ',')" }) $(if ($changed.Count -eq 0) { "PASS" } else { "FAIL" })
        Add-Result "怪文件名续跑" "退出码" "0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 4：超过 MAX_PATH 的长路径（libvips 原生接口需要 \\?\ 前缀）
    # =======================================================================
    Test-Case "长路径（>260 字符）" {
        $deep = Join-Path $WorkRoot "longpath"
        for ($i = 1; $i -le 8; $i++) { $deep = Join-Path $deep ("长路径目录_" + ("x" * 28) + $i) }
        $src = Join-Path $deep "src"
        $out = Join-Path $deep "out"
        [void][IO.Directory]::CreateDirectory($src)
        [void][IO.Directory]::CreateDirectory($out)
        $inputFile = Join-Path $src "long.jpg"
        $baseFile = Join-Path $WorkRoot "long-base.jpg"
        New-RgbJpeg $baseFile
        Copy-Item -LiteralPath $baseFile -Destination $inputFile
        Add-Result "长路径（>260 字符）" "源路径长度超过 MAX_PATH" "> 260 字符" "$($inputFile.Length) 字符" $(if ($inputFile.Length -gt 260) { "PASS" } else { "FAIL" })

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $row = Get-ReportRows $out | Where-Object File -eq "long.jpg"
        $ok = $row -and ([string]$row.Status -eq "SUCCESS") -and $run.ExitCode -eq 0
        Add-Result "长路径（>260 字符）" "长路径压缩成功" "SUCCESS / exit=0" "$(if ($row) { $row.Status } else { '(无记录)' }) / exit=$($run.ExitCode)" $(if ($ok) { "PASS" } else { "FAIL" })
        $outputFile = Join-Path $out "long.jpg"
        Add-Result "长路径（>260 字符）" "长路径产物落盘" "存在且大于 0 字节" $(if (Test-Path -LiteralPath $outputFile) { "$((Get-Item -LiteralPath $outputFile).Length) 字节" } else { "缺失" }) $(if ((Test-Path -LiteralPath $outputFile) -and ((Get-Item -LiteralPath $outputFile).Length -gt 0)) { "PASS" } else { "FAIL" })
    }
} finally {
    $pass = @($script:Results | Where-Object Verdict -eq "PASS").Count
    $fail = @($script:Results | Where-Object Verdict -eq "FAIL").Count
    $skip = @($script:Results | Where-Object Verdict -eq "SKIP").Count

    Write-Host ""
    $script:Results | Format-Table -AutoSize -Wrap Area, Check, Expected, Actual, Verdict | Out-String -Width 200 | Write-Host
    Write-Host ("图片文件名：PASS {0} / FAIL {1} / SKIP {2}（共 {3} 项）" -f $pass, $fail, $skip, $script:Results.Count) -ForegroundColor $(if ($fail -gt 0) { "Red" } else { "Green" })

    if ($KeepArtifacts) {
        Write-Host "工作目录保留：$WorkRoot"
    } elseif (Test-Path -LiteralPath $WorkRoot) {
        try { Remove-Item -LiteralPath $WorkRoot -Recurse -Force } catch { Write-Host "清理工作目录失败：$($_.Exception.Message)" -ForegroundColor Yellow }
    }
}

if (@($script:Results | Where-Object Verdict -eq "FAIL").Count -gt 0) { exit 1 }
exit 0
