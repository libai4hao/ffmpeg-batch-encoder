#Requires -Version 7.0
# TEST-COUNT: 27

<#
.SYNOPSIS
    图片引擎 -OutputMode external|source 回归：源目录输出、命名、扫描排除、冲突预检。

.DESCRIPTION
    对应 docs/PRD-V3.23.0-MEDIA-QUEUE.md §5.2 与 docs/OUTPUT-AND-REVIEW-ARTIFACTS.md §2.3。
    断言清单（计划 Task 2 Step 1）：

    1. -OutputMode 参数存在且默认 external（AST 解析参数块）；
    2. external 模式回归：不传新参数，镜像相对目录、命名 <base>.<ext>（V3.22.1 行为不变）；
    3. source 模式：输出落在各源文件父目录，命名 <base>.optimized.<target-ext>；
    4. source + -OutputPath 同传 → 抛错（对齐视频引擎语义）；
    5. source 模式重跑：.optimized.* 产物被扫描排除，既有产物判 SKIPPED_EXISTS，不重复处理；
    6. sidecar <output>.image-batch.json 含 outputMode/source/output/runId；
    7. 目标冲突预检在 source 模式仍生效（photo.jpg 与 photo.jpeg 同映射 photo.optimized.jpg → 编码前终止）；
    8. 显式传入 photo.optimized.jpg 单文件 → 拒绝并给原因。

.PARAMETER VipsPath
    libvips 的 bin 目录或 vips.exe 路径。缺省按 VIPS_HOME 与 PATH 查找。

.PARAMETER WorkRoot
    工作目录。缺省为 %TEMP%\imgsrcout-<时间戳>，跑完自动删除。

.PARAMETER KeepArtifacts
    保留工作目录（排查失败用）。

.EXAMPLE
    .\Test-Image-Source-Output.ps1 -VipsPath "C:\vips\bin"
#>
[CmdletBinding()]
param(
    [string]$VipsPath = "",
    [string]$WorkRoot = "",
    [switch]$KeepArtifacts
)

Set-StrictMode -Version Latest
$checks = 0
$ErrorActionPreference = "Stop"

$script:RepoRoot = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).ProviderPath }
$script:CompressScript = Join-Path $script:RepoRoot "Compress-Image.ps1"
$script:Results = New-Object System.Collections.ArrayList
$script:Vips = $null
$script:VipsHeader = $null
$script:Pwsh = (Get-Process -Id $PID).Path

$checks++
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
    $checks++
    if (-not $candidate -or -not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
        throw "找不到 vips.exe。请用 -VipsPath 指定 bin 目录或 vips.exe。"
    }
    $header = Join-Path (Split-Path -Parent $candidate) "vipsheader.exe"
    $checks++
    if (-not (Test-Path -LiteralPath $header -PathType Leaf)) { throw "vipsheader.exe 必须与 vips.exe 同目录：$header" }

    $script:Vips = (Resolve-Path -LiteralPath $candidate).ProviderPath
    $script:VipsHeader = (Resolve-Path -LiteralPath $header).ProviderPath
}

function Invoke-Vips {
    param([string[]]$Arguments, [switch]$AllowFailure)

    $text = & $script:Vips @Arguments 2>&1
    $code = $LASTEXITCODE
    $checks++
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
    # -ScriptPath 默认主脚本；需要按 PowerShell 原生方式传数组参数（如多输入根）时，
    # 由一个临时启动脚本包一层再调这里——pwsh -File 无法把多个 token 绑到 [string[]]。
    param([string[]]$Arguments, [string]$ScriptPath = $script:CompressScript)

    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $script:Pwsh
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    foreach ($argument in (@("-NoProfile", "-NonInteractive", "-File", $ScriptPath) + $Arguments)) {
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
    # external 模式传输出目录；source 模式日志落在第一个输入根，传源目录。
    param([string]$LogRoot)
    $logDir = Join-Path $LogRoot "_logs"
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

function Get-ObjectFieldSafe {
    # sidecar 字段安全读取：字段缺失返回 $null（不抛错，供断言区分"缺字段"）。
    param([object]$Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $property = $Object.PSObject.Properties[$Name]
    if ($property) { return $property.Value }
    return $null
}

# ---------------------------------------------------------------------------
# 环境准备
# ---------------------------------------------------------------------------
Resolve-VipsTool $VipsPath
$version = (& $script:Vips --version 2>&1 | Select-Object -First 1).Trim()
Write-Host "仓库：$script:RepoRoot" -ForegroundColor Cyan
Write-Host "libvips：$version（$script:Vips）" -ForegroundColor Cyan

if ([string]::IsNullOrWhiteSpace($WorkRoot)) {
    $checks++
    if ([string]::IsNullOrWhiteSpace($env:TEMP)) { throw "TEMP 为空，请用 -WorkRoot 显式指定工作目录。" }
    $WorkRoot = Join-Path $env:TEMP ("imgsrcout-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
}
if (-not (Test-Path -LiteralPath $WorkRoot)) { [void][IO.Directory]::CreateDirectory($WorkRoot) }
$WorkRoot = (Resolve-Path -LiteralPath $WorkRoot).ProviderPath
Write-Host "工作目录：$WorkRoot" -ForegroundColor Cyan

try {
    # =======================================================================
    # 断言 1：-OutputMode 参数存在且默认 external（AST 解析参数块）
    # =======================================================================
    Test-Case "参数定义" {
        $tokens = $null; $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:CompressScript, [ref]$tokens, [ref]$parseErrors)
        $checks++
        if ($parseErrors.Count -gt 0) { throw "主脚本解析失败：$($parseErrors[0].Message)" }
        $paramBlock = $ast.ParamBlock
        $param = $null
        if ($paramBlock) {
            $param = @($paramBlock.Parameters | Where-Object { $_.Name.Extent.Text -eq '$OutputMode' }) | Select-Object -First 1
        }
        if (-not $param) {
            Add-Result "参数定义" "-OutputMode 参数存在" "参数块中定义" "未找到 `$OutputMode" "FAIL"
        } else {
            $validateSet = ($param.Attributes | Where-Object { $_.TypeName.Name -eq "ValidateSet" } |
                ForEach-Object { ($_.PositionalArguments | ForEach-Object { $_.Extent.Text }) -join "," }) -join ";"
            $default = ($param.DefaultValue | ForEach-Object { $_.Extent.Text })
            Add-Result "参数定义" "-OutputMode ValidateSet" '"external","source"' "$validateSet" $(if ($validateSet -match 'external' -and $validateSet -match 'source') { "PASS" } else { "FAIL" })
            Add-Result "参数定义" "-OutputMode 默认值" '"external"' "$default" $(if ($default -match 'external') { "PASS" } else { "FAIL" })
        }
    }

    # =======================================================================
    # 断言 2：external 模式回归（不传新参数，行为与 V3.22.1 一致）
    # =======================================================================
    Test-Case "external 回归" {
        $dir = Join-Path $WorkRoot "external"
        $src = Join-Path $dir "src"; $out = Join-Path $dir "out"
        [void][IO.Directory]::CreateDirectory((Join-Path $src "子目录"))
        [void][IO.Directory]::CreateDirectory($out)
        New-RgbJpeg (Join-Path $src "a.jpg")
        New-RgbJpeg (Join-Path $src "子目录\b.jpg")

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-Recursive", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out
        Test-StatusSet "external 回归" $rows @{ "a.jpg" = "SUCCESS"; "子目录\b.jpg" = "SUCCESS" }
        Add-Result "external 回归" "退出码" "0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })

        $mirrorOk = (Test-Path -LiteralPath (Join-Path $out "a.jpg")) -and (Test-Path -LiteralPath (Join-Path $out "子目录\b.jpg"))
        $noOptimized = @(Get-ChildItem -LiteralPath $out -Recurse -File -Filter "*.optimized.*" -ErrorAction SilentlyContinue).Count -eq 0
        $srcUntouched = @(Get-ChildItem -LiteralPath $src -Recurse -File | Where-Object Name -match '\.optimized\.').Count -eq 0
        Add-Result "external 回归" "镜像结构 + <base>.<ext> 命名" "out\a.jpg 与 out\子目录\b.jpg，无 .optimized. 产物" $(if ($mirrorOk -and $noOptimized -and $srcUntouched) { "一致" } else { "不一致（mirror=$mirrorOk noOptimized=$noOptimized srcUntouched=$srcUntouched）" }) $(if ($mirrorOk -and $noOptimized -and $srcUntouched) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 断言 3 + 5 + 6：source 模式输出位置/命名、重跑排除、sidecar 字段
    # =======================================================================
    Test-Case "source 输出与重跑" {
        $dir = Join-Path $WorkRoot "source"
        $src = Join-Path $dir "src"
        [void][IO.Directory]::CreateDirectory((Join-Path $src "子目录"))
        New-RgbJpeg (Join-Path $src "a.jpg")
        New-RgbJpeg (Join-Path $src "子目录\b.jpg")

        $run = Invoke-Compress @("-InputPath", $src, "-OutputMode", "source", "-Profile", "photo", "-Recursive", "-VipsPath", $script:Vips, "-LogDirectory", (Join-Path $src "_logs"), "-ExitWithCode")
        $rows = Get-ReportRows $src
        Test-StatusSet "source 输出与重跑" $rows @{ "a.jpg" = "SUCCESS"; "子目录\b.jpg" = "SUCCESS" }
        Add-Result "source 输出与重跑" "退出码" "0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })

        $beside = (Test-Path -LiteralPath (Join-Path $src "a.optimized.jpg")) -and (Test-Path -LiteralPath (Join-Path $src "子目录\b.optimized.jpg"))
        Add-Result "source 输出与重跑" "产物落在源文件父目录，命名 <base>.optimized.<ext>" "a.optimized.jpg 与 子目录\b.optimized.jpg" $(if ($beside) { "存在" } else { "缺失" }) $(if ($beside) { "PASS" } else { "FAIL" })

        # 断言 6：sidecar 字段
        $manifestPath = Join-Path $src "a.optimized.jpg.image-batch.json"
        $manifestOk = $false; $manifestDetail = "sidecar 不存在：$manifestPath"
        if (Test-Path -LiteralPath $manifestPath) {
            $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
            $missing = @("outputMode", "source", "output", "runId") | Where-Object {
                $value = Get-ObjectFieldSafe $manifest $_
                $null -eq $value
            }
            $modeOk = (Get-ObjectFieldSafe $manifest "outputMode") -eq "source"
            $manifestDetail = "outputMode=$(Get-ObjectFieldSafe $manifest 'outputMode') 缺字段：$(@($missing) -join ',')"
            $manifestOk = (@($missing).Count -eq 0) -and $modeOk
        }
        Add-Result "source 输出与重跑" "sidecar 含 outputMode/source/output/runId" "outputMode=source 且四字段齐全" $manifestDetail $(if ($manifestOk) { "PASS" } else { "FAIL" })

        # 断言 5：重跑——.optimized.* 被扫描排除，既有产物判 SKIPPED_EXISTS
        $before = (Get-FileHash -LiteralPath (Join-Path $src "a.optimized.jpg") -Algorithm SHA256).Hash
        $rerun = Invoke-Compress @("-InputPath", $src, "-OutputMode", "source", "-Profile", "photo", "-Recursive", "-VipsPath", $script:Vips, "-LogDirectory", (Join-Path $src "_logs"), "-ExitWithCode")
        $rows2 = Get-ReportRows $src
        Test-StatusSet "source 输出与重跑" $rows2 @{ "a.jpg" = "SKIPPED_EXISTS"; "子目录\b.jpg" = "SKIPPED_EXISTS" }
        $noRescan = -not ($rows2 | Where-Object { $_.File -match '\.optimized\.' })
        Add-Result "source 输出与重跑" ".optimized.* 不进候选" "CSV 中无 .optimized. 行" $(if ($noRescan) { "无" } else { "出现：$(@($rows2 | Where-Object { $_.File -match '\.optimized\.' }) -join ',')" }) $(if ($noRescan) { "PASS" } else { "FAIL" })
        $after = (Get-FileHash -LiteralPath (Join-Path $src "a.optimized.jpg") -Algorithm SHA256).Hash
        Add-Result "source 输出与重跑" "既有产物未被重写" "字节不变" $(if ($before -eq $after) { "未变" } else { "变了" }) $(if ($before -eq $after) { "PASS" } else { "FAIL" })
        Add-Result "source 输出与重跑" "重跑退出码" "0" "$($rerun.ExitCode)" $(if ($rerun.ExitCode -eq 0) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 断言 4：source + -OutputPath 同传 → 抛错
    # =======================================================================
    Test-Case "source 与 OutputPath 互斥" {
        $dir = Join-Path $WorkRoot "mutex"
        $src = Join-Path $dir "src"; $out = Join-Path $dir "out"
        [void][IO.Directory]::CreateDirectory($src)
        [void][IO.Directory]::CreateDirectory($out)
        New-RgbJpeg (Join-Path $src "a.jpg")

        $run = Invoke-Compress @("-InputPath", $src, "-OutputMode", "source", "-OutputPath", $out, "-Profile", "photo", "-VipsPath", $script:Vips, "-LogDirectory", (Join-Path $src "_logs"), "-ExitWithCode")
        $rejected = ($run.ExitCode -ne 0) -and ($run.Output -match '不能同时指定')
        Add-Result "source 与 OutputPath 互斥" "同传被拒绝并说明原因" "exit≠0 且输出含『不能同时指定』" "exit=$($run.ExitCode)" $(if ($rejected) { "PASS" } else { "FAIL" })
        $noOutput = @(Get-ChildItem -LiteralPath $src -File -Filter "*.optimized.*" -ErrorAction SilentlyContinue).Count -eq 0
        Add-Result "source 与 OutputPath 互斥" "拒绝后无产物落地" "src 下无 .optimized. 文件" $(if ($noOutput) { "无" } else { "有" }) $(if ($noOutput) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 断言 7：source 模式冲突预检（photo.jpg 与 photo.jpeg 同映射 photo.optimized.jpg）
    # =======================================================================
    Test-Case "source 冲突预检" {
        $dir = Join-Path $WorkRoot "collision"
        $src = Join-Path $dir "src"
        [void][IO.Directory]::CreateDirectory($src)
        New-RgbJpeg (Join-Path $src "photo.jpg")
        New-RgbJpeg (Join-Path $src "photo.jpeg")

        $run = Invoke-Compress @("-InputPath", $src, "-OutputMode", "source", "-Profile", "photo", "-VipsPath", $script:Vips, "-LogDirectory", (Join-Path $src "_logs"), "-ExitWithCode")
        $rejected = ($run.ExitCode -ne 0) -and ($run.Output -match '冲突')
        Add-Result "source 冲突预检" "编码前终止并说明冲突" "exit≠0 且输出含『冲突』" "exit=$($run.ExitCode)" $(if ($rejected) { "PASS" } else { "FAIL" })
        $noProduct = @(Get-ChildItem -LiteralPath $src -File | Where-Object Name -match 'optimized|partial').Count -eq 0
        Add-Result "source 冲突预检" "无产物无残留 partial" "src 下只有两个源文件" $(if ($noProduct) { "干净" } else { "有残留" }) $(if ($noProduct) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 断言 8：显式传入 photo.optimized.jpg 单文件 → 拒绝并给原因
    # =======================================================================
    Test-Case "拒绝本工具产物作为输入" {
        $dir = Join-Path $WorkRoot "reject-input"
        $src = Join-Path $dir "src"
        [void][IO.Directory]::CreateDirectory($src)
        New-RgbJpeg (Join-Path $src "photo.optimized.jpg")

        $run = Invoke-Compress @("-InputPath", (Join-Path $src "photo.optimized.jpg"), "-OutputMode", "source", "-Profile", "photo", "-VipsPath", $script:Vips, "-LogDirectory", (Join-Path $src "_logs"), "-ExitWithCode")
        $rejected = ($run.ExitCode -ne 0) -and ($run.Output -match 'optimized')
        Add-Result "拒绝本工具产物作为输入" "显式单文件被拒绝并给原因" "exit≠0 且输出说明 .optimized. 不是候选" "exit=$($run.ExitCode)" $(if ($rejected) { "PASS" } else { "FAIL" })
    }
    # =======================================================================
    # 断言 9：-ManifestDirectory 集中清单 + 无主同名产物规则（V3.29.20）
    # =======================================================================
    Test-Case "集中清单与无主产物" {
        $dir = Join-Path $WorkRoot "manifest"
        $src = Join-Path $dir "src"; $man = Join-Path $dir "manifests"
        [void][IO.Directory]::CreateDirectory($src)
        New-RgbJpeg (Join-Path $src "a.jpg")

        $run = Invoke-Compress @("-InputPath", $src, "-OutputMode", "source", "-Profile", "photo", "-VipsPath", $script:Vips, "-ManifestDirectory", $man, "-LogDirectory", (Join-Path $src "_logs"), "-ExitWithCode")
        $dest = Join-Path $src "a.optimized.jpg"
        $central = @(Get-ChildItem -LiteralPath $man -Filter "*.image-batch.json" -File -ErrorAction SilentlyContinue)
        $beside = Test-Path -LiteralPath "$dest.image-batch.json"
        $centralOk = $run.ExitCode -eq 0 -and (Test-Path -LiteralPath $dest) -and $central.Count -eq 1 -and -not $beside
        Add-Result "集中清单与无主产物" "清单落到指定目录、产物旁无 sidecar" "1 份集中清单 + 0 份旁路清单" "集中=$($central.Count) 旁路=$beside exit=$($run.ExitCode)" $(if ($centralOk) { "PASS" } else { "FAIL" })

        # 制造"无主同名产物"：删掉清单，产物换成不可解码的文本。
        # 没开 -ReplaceUntracked 时即使 -Overwrite 也必须跳过，且原文件一个字节都不动。
        Get-ChildItem -LiteralPath $man -Filter "*.image-batch.json" -File | Remove-Item -Force
        Set-Content -LiteralPath $dest -Value "not-an-image" -NoNewline
        $userHash = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash
        $skipRun = Invoke-Compress @("-InputPath", $src, "-OutputMode", "source", "-Profile", "photo", "-VipsPath", $script:Vips, "-ManifestDirectory", $man, "-Overwrite", "-LogDirectory", (Join-Path $src "_logs"), "-ExitWithCode")
        $rows = Get-ReportRows $src
        $skipRow = @($rows | Where-Object { $_.File -eq "a.jpg" } | Select-Object -Last 1)[0]
        $untouched = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash -eq $userHash
        $skipOk = $skipRow -and $skipRow.Status -eq "SKIPPED_UNTRACKED_EXISTING" -and $untouched
        Add-Result "集中清单与无主产物" "-Overwrite 不覆盖无清单同名产物" "SKIPPED_UNTRACKED_EXISTING 且原文件未动" "$(if ($skipRow) { $skipRow.Status } else { '无行' }) 未动=$untouched exit=$($skipRun.ExitCode)" $(if ($skipOk) { "PASS" } else { "FAIL" })

        $repRun = Invoke-Compress @("-InputPath", $src, "-OutputMode", "source", "-Profile", "photo", "-VipsPath", $script:Vips, "-ManifestDirectory", $man, "-Overwrite", "-ReplaceUntracked", "-LogDirectory", (Join-Path $src "_logs"), "-ExitWithCode")
        $rows = Get-ReportRows $src
        $repRow = @($rows | Where-Object { $_.File -eq "a.jpg" } | Select-Object -Last 1)[0]
        $replaced = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash -ne $userHash
        $repOk = $repRow -and $repRow.Status -in @("SUCCESS", "COMPLETED") -and $replaced
        Add-Result "集中清单与无主产物" "-ReplaceUntracked 放行替换" "SUCCESS/COMPLETED 且产物已换" "$(if ($repRow) { $repRow.Status } else { '无行' }) 已替换=$replaced exit=$($repRun.ExitCode)" $(if ($repOk) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 重叠输入去重（V3.29.27）：D:\a 与 D:\a\sub 同时给时，同一物理文件只处理一次
    # =======================================================================
    Test-Case "重叠输入去重" {
        $case = Join-Path $WorkRoot "overlap"
        $root = Join-Path $case "a"
        $sub = Join-Path $root "sub"
        [void][IO.Directory]::CreateDirectory($sub)
        $out = Join-Path $case "out"
        [void][IO.Directory]::CreateDirectory($out)
        New-RgbJpeg (Join-Path $root "x.jpg") 400 300
        New-RgbJpeg (Join-Path $sub "y.jpg") 400 300

        # pwsh -File 不能把多个 token 绑到 [string[]]，所以用一层启动脚本按原生方式传数组。
        $launcher = Join-Path $case "run-overlap.ps1"
        $launcherText = @"
& '$script:CompressScript' -InputPath '$root','$sub' -InputName 'all','sub' -OutputPath '$out' ``
    -LogDirectory '$(Join-Path $out "_logs")' -Profile photo -Recursive -VipsPath '$script:Vips' -ExitWithCode
exit `$LASTEXITCODE
"@
        [IO.File]::WriteAllText($launcher, $launcherText, [Text.UTF8Encoding]::new($true))

        $run = Invoke-Compress -Arguments @() -ScriptPath $launcher
        $rows = Get-ReportRows $out
        $rowCount = @($rows).Count
        Add-Result "重叠输入去重" "重叠根下的同一文件只出行一次" "2 行（x.jpg、sub\y.jpg）" "$rowCount 行：$(Format-Statuses $rows)" $(if ($rowCount -eq 2) { "PASS" } else { "FAIL" })

        $eventFile = Get-ChildItem -LiteralPath (Join-Path $out "_logs") -Filter "events-image-*.jsonl" -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime | Select-Object -Last 1
        $merged = $false
        if ($eventFile) {
            $merged = @(Get-Content -LiteralPath $eventFile.FullName | Where-Object { $_ -match 'batch-input-duplicates-merged' }).Count -ge 1
        }
        Add-Result "重叠输入去重" "留一条 batch-input-duplicates-merged 事件" "事件存在" $(if ($merged) { "存在" } else { "缺失" }) $(if ($merged) { "PASS" } else { "FAIL" })
        Add-Result "重叠输入去重" "退出码" "0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # source 模式输入根锁（V3.29.28）：source 模式没有集中输出根，按输入根逐个抢锁；
    # 这里由测试进程先占住同名互斥量，模拟"另一个实例正在跑同一源树"。
    # =======================================================================
    Test-Case "source 模式输入根锁" {
        $case = Join-Path $WorkRoot "srclock"
        $src = Join-Path $case "src"
        [void][IO.Directory]::CreateDirectory($src)
        New-RgbJpeg (Join-Path $src "lock.jpg") 400 300

        # 与引擎同名规则：GetFullPath → 去尾分隔符 → 小写 → SHA-256（大写十六进制）取前 32 位。
        $normalized = ([IO.Path]::GetFullPath($src)).TrimEnd('\', '/').ToLowerInvariant()
        $sha = [Security.Cryptography.SHA256]::Create()
        try {
            $hex = ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($normalized)))).Replace("-", "")
        } finally {
            $sha.Dispose()
        }
        $suffix = $hex.Substring(0, 32)

        $held = $null
        $heldName = ""
        foreach ($scope in @("Global", "Local")) {
            $name = "{0}\ffmpeg-batch-encoder-image-src-{1}" -f $scope, $suffix
            $candidate = $null
            try { $candidate = [Threading.Mutex]::new($false, $name) } catch { continue }
            if ($candidate.WaitOne(0)) { $held = $candidate; $heldName = $name; break }
            $candidate.Dispose()
        }
        if ($null -eq $held) {
            Add-Result "source 模式输入根锁" "测试侧能占住同名互斥量" "拿到 Global 或 Local 之一" "都没拿到" "SKIP"
        } else {
            try {
                $outA = Join-Path $case "outA"
                [void][IO.Directory]::CreateDirectory($outA)
                $runA = Invoke-Compress @("-InputPath", $src, "-OutputMode", "source", "-LogDirectory", (Join-Path $outA "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
                $rowsA = Get-ReportRows $outA
                $rowA = $rowsA | Where-Object File -eq "lock.jpg"
                $statusA = if ($rowA) { [string]$rowA.Status } else { "(无记录)" }
                Add-Result "source 模式输入根锁" "源根被占用时整批判 SKIPPED_LOCKED" "SKIPPED_LOCKED （$heldName）" $statusA $(if ($statusA -eq "SKIPPED_LOCKED") { "PASS" } else { "FAIL" })
                $producedA = @(Get-ChildItem -LiteralPath $src -File -Filter "*.optimized.*" -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike "*.image-batch.json" })
                Add-Result "source 模式输入根锁" "被占用时不产出任何产物" "0 个" "$($producedA.Count) 个" $(if ($producedA.Count -eq 0) { "PASS" } else { "FAIL" })
            } finally {
                try { [void]$held.ReleaseMutex() } catch {}
                try { $held.Dispose() } catch {}
            }

            # 锁放掉之后同一批必须能正常跑通：证明上面拦下来的是锁，而不是别的副作用。
            $outB = Join-Path $case "outB"
            [void][IO.Directory]::CreateDirectory($outB)
            $runB = Invoke-Compress @("-InputPath", $src, "-OutputMode", "source", "-LogDirectory", (Join-Path $outB "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
            $rowB = (Get-ReportRows $outB) | Where-Object File -eq "lock.jpg"
            $statusB = if ($rowB) { [string]$rowB.Status } else { "(无记录)" }
            $producedB = @(Get-ChildItem -LiteralPath $src -File -Filter "*.optimized.*" -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike "*.image-batch.json" })
            Add-Result "source 模式输入根锁" "释放后同一批能正常产出" "SUCCESS 且有 1 个产物" "$statusB / $($producedB.Count) 个 / exit=$($runB.ExitCode)" $(if ($statusB -eq "SUCCESS" -and $producedB.Count -eq 1) { "PASS" } else { "FAIL" })
        }
    }
} finally {
    $pass = @($script:Results | Where-Object Verdict -eq "PASS").Count
    $fail = @($script:Results | Where-Object Verdict -eq "FAIL").Count
    $skip = @($script:Results | Where-Object Verdict -eq "SKIP").Count

    Write-Host ""
    $script:Results | Format-Table -AutoSize -Wrap Area, Check, Expected, Actual, Verdict | Out-String -Width 200 | Write-Host
    Write-Host ("图片源目录输出：PASS {0} / FAIL {1} / SKIP {2}（共 {3} 项）" -f $pass, $fail, $skip, $script:Results.Count) -ForegroundColor $(if ($fail -gt 0) { "Red" } else { "Green" })

    if ($KeepArtifacts) {
        Write-Host "工作目录保留：$WorkRoot"
    } elseif (Test-Path -LiteralPath $WorkRoot) {
        try { Remove-Item -LiteralPath $WorkRoot -Recurse -Force } catch { Write-Host "清理工作目录失败：$($_.Exception.Message)" -ForegroundColor Yellow }
    }
}

if (@($script:Results | Where-Object Verdict -eq "FAIL").Count -gt 0) { exit 1 }
exit 0

Write-Host ("断言数：{0}" -f $checks)
