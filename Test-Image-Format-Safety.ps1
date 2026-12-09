#Requires -Version 7.0
# TEST-COUNT: 25

<#
.SYNOPSIS
    图片格式安全回归：动图/多页、损坏与截断、伪装扩展名这四类"不该硬压"的输入。

.DESCRIPTION
    对应 docs/CODE-MAP.md §10.5 的 Test-Image-Format-Safety 条目。用 libvips 现场合成样本：
    动画 GIF（gifsave --page-height）、动画 WebP（webpsave --page-height）、APNG（往正常 PNG 里
    注入带正确 CRC 的 acTL 块，因为 8.18.8 的 pngsave 不支持写 APNG）、零字节文件、截断的 JPEG、
    尾部带垃圾的 JPEG，以及内容和扩展名不符的伪装文件。

    断言重点不是"压得多好"，而是：多帧不静默丢帧、坏文件不产出半成品、伪装扩展名在编码前被拦下。

.PARAMETER VipsPath
    libvips 的 bin 目录或 vips.exe 路径。缺省按 VIPS_HOME 与 PATH 查找。

.PARAMETER WorkRoot
    工作目录。缺省为 %TEMP%\imgfmt-<时间戳>，跑完自动删除。

.PARAMETER KeepArtifacts
    保留工作目录（排查失败用）。

.EXAMPLE
    .\Test-Image-Format-Safety.ps1 -VipsPath "C:\vips\bin"
#>
[CmdletBinding()]
param(
    [string]$VipsPath = "",
    [string]$WorkRoot = "",
    [switch]$KeepArtifacts
)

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

# ---------------------------------------------------------------------------
# 样本生成
# ---------------------------------------------------------------------------
function New-RgbJpeg {
    # 轻噪声 + Q100：给"截断/尾部垃圾"提供一个真实可解码的基底。
    param([string]$Path, [int]$Width = 640, [int]$Height = 480)

    $gray = ConvertTo-VipsPath ($Path + ".gray.v")
    $rgb = ConvertTo-VipsPath ($Path + ".rgb.v")
    Invoke-Vips @("gaussnoise", $gray, "$Width", "$Height", "--mean", "128", "--sigma", "18") | Out-Null
    Invoke-Vips @("bandjoin", "$gray $gray $gray", $rgb) | Out-Null
    Invoke-Vips @("jpegsave", $rgb, (ConvertTo-VipsPath $Path), "--Q", "100") | Out-Null
    Remove-TempFile $gray
    Remove-TempFile $rgb
}

function New-TallFrames {
    # 两帧上下拼接成一张高图，配合 --page-height 就能存成动图。
    param([string]$WorkDir, [int]$Width = 320, [int]$Height = 240)

    $first = ConvertTo-VipsPath (Join-Path $WorkDir "frame1.v")
    $second = ConvertTo-VipsPath (Join-Path $WorkDir "frame2.v")
    $tall = ConvertTo-VipsPath (Join-Path $WorkDir "tall.v")
    Invoke-Vips @("gaussnoise", $first, "$Width", "$Height", "--mean", "100", "--sigma", "10") | Out-Null
    Invoke-Vips @("gaussnoise", $second, "$Width", "$Height", "--mean", "160", "--sigma", "10") | Out-Null
    Invoke-Vips @("join", $first, $second, $tall, "vertical") | Out-Null
    return $tall
}

function New-AnimatedGif {
    param([string]$Path, [string]$WorkDir, [int]$Width = 320, [int]$Height = 240)
    $tall = New-TallFrames -WorkDir $WorkDir -Width $Width -Height $Height
    Invoke-Vips @("gifsave", $tall, (ConvertTo-VipsPath $Path), "--page-height", "$Height") | Out-Null
}

function New-AnimatedWebp {
    param([string]$Path, [string]$WorkDir, [int]$Width = 320, [int]$Height = 240)
    $tall = New-TallFrames -WorkDir $WorkDir -Width $Width -Height $Height
    Invoke-Vips @("webpsave", $tall, (ConvertTo-VipsPath $Path), "--page-height", "$Height", "--Q", "80") | Out-Null
}

function Get-Crc32 {
    param([byte[]]$Data)
    $crc = [uint32]::MaxValue
    foreach ($b in $Data) {
        $crc = [uint32]($crc -bxor [uint32]$b)
        for ($i = 0; $i -lt 8; $i++) {
            if (($crc -band [uint32]1) -eq 1) {
                $crc = [uint32](($crc -shr 1) -bxor [uint32]3988292384)
            } else {
                $crc = [uint32]($crc -shr 1)
            }
        }
    }
    return [uint32]($crc -bxor [uint32]::MaxValue)
}

function New-Apng {
    # pngsave 在 8.18.8 不支持写 APNG（--page-height 会存成一张高图且没有 acTL），
    # 所以往正常 PNG 的 IHDR 之后注入一个 8 字节数据、CRC 正确的 acTL 块——这正是
    # 主脚本自己扫的那个标记（libvips 看不到它，n-pages 也缺失）。
    param([string]$Path, [string]$WorkDir, [int]$Width = 320, [int]$Height = 240)

    $gray = ConvertTo-VipsPath (Join-Path $WorkDir "apng-gray.v")
    $plain = ConvertTo-VipsPath (Join-Path $WorkDir "apng-plain.png")
    Invoke-Vips @("gaussnoise", $gray, "$Width", "$Height", "--mean", "128", "--sigma", "10") | Out-Null
    Invoke-Vips @("copy", $gray, $plain) | Out-Null

    $png = [IO.File]::ReadAllBytes((Join-Path $WorkDir "apng-plain.png"))
    $ihdrEnd = 33   # 8 字节签名 + 25 字节 IHDR 块（4 长度 + 4 类型 + 13 数据 + 4 CRC）

    $payload = [byte[]](0, 0, 0, 2, 0, 0, 0, 0)     # num_frames=2, num_plays=0
    $type = [Text.Encoding]::ASCII.GetBytes("acTL")
    $crc = Get-Crc32 -Data ([byte[]]($type + $payload))
    $chunk = New-Object System.Collections.Generic.List[byte]
    $chunk.AddRange([byte[]](0, 0, 0, 8))
    $chunk.AddRange($type)
    $chunk.AddRange($payload)
    $chunk.AddRange([byte[]]@(
        [byte](($crc -shr 24) -band 0xFF),
        [byte](($crc -shr 16) -band 0xFF),
        [byte](($crc -shr 8) -band 0xFF),
        [byte]($crc -band 0xFF)))

    $composed = New-Object System.Collections.Generic.List[byte]
    $composed.AddRange([byte[]]$png[0..($ihdrEnd - 1)])
    $composed.AddRange($chunk)
    $composed.AddRange([byte[]]$png[$ihdrEnd..($png.Length - 1)])
    [IO.File]::WriteAllBytes($Path, $composed.ToArray())

    Remove-TempFile $gray
    Remove-TempFile $plain
}

function New-PngWithHugeMetadata {
    # 结构合法、但首个 IDAT 落在 1 MB 之外的 PNG（IHDR 后插一个 >1 MB 的 tEXt）。
    # libvips 能正常打开（探测通过），主脚本的 APNG 扫描却看不到 IDAT——只能说"无法确认"。
    # 以前这种情况会被当成静态放行，现在必须 fail-closed。
    param([string]$Path, [string]$WorkDir, [int]$TextBytes = 1050000, [int]$Width = 320, [int]$Height = 240)

    $gray = ConvertTo-VipsPath (Join-Path $WorkDir "hugemeta-gray.v")
    $plain = ConvertTo-VipsPath (Join-Path $WorkDir "hugemeta-plain.png")
    Invoke-Vips @("gaussnoise", $gray, "$Width", "$Height", "--mean", "128", "--sigma", "10") | Out-Null
    Invoke-Vips @("copy", $gray, $plain) | Out-Null

    $png = [IO.File]::ReadAllBytes((Join-Path $WorkDir "hugemeta-plain.png"))
    $ihdrEnd = 33   # 8 字节签名 + 25 字节 IHDR 块

    $payload = [byte[]]([Text.Encoding]::Latin1.GetBytes("Comment`0" + ('A' * ($TextBytes - 8))))
    $type = [Text.Encoding]::ASCII.GetBytes("tEXt")
    $crc = Get-Crc32 -Data ([byte[]]($type + $payload))
    $chunk = New-Object System.Collections.Generic.List[byte]
    $chunk.AddRange([byte[]]@(
        [byte](($payload.Length -shr 24) -band 0xFF),
        [byte](($payload.Length -shr 16) -band 0xFF),
        [byte](($payload.Length -shr 8) -band 0xFF),
        [byte]($payload.Length -band 0xFF)))
    $chunk.AddRange($type)
    $chunk.AddRange($payload)
    $chunk.AddRange([byte[]]@(
        [byte](($crc -shr 24) -band 0xFF),
        [byte](($crc -shr 16) -band 0xFF),
        [byte](($crc -shr 8) -band 0xFF),
        [byte]($crc -band 0xFF)))

    $composed = New-Object System.Collections.Generic.List[byte]
    $composed.AddRange([byte[]]$png[0..($ihdrEnd - 1)])
    $composed.AddRange($chunk)
    $composed.AddRange([byte[]]$png[$ihdrEnd..($png.Length - 1)])
    [IO.File]::WriteAllBytes($Path, $composed.ToArray())

    Remove-TempFile $gray
    Remove-TempFile $plain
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
        [hashtable]$Expected   # 文件名(不含路径) -> 期望状态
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

function Get-ImageOutputs {
    # 只数图片产物，_logs 与清单 JSON 不算。
    param([string]$OutDir)
    if (-not (Test-Path -LiteralPath $OutDir)) { return @() }
    return @(Get-ChildItem -LiteralPath $OutDir -File -Recurse -ErrorAction SilentlyContinue |
        Where-Object { $_.Extension -in @(".jpg", ".jpeg", ".png", ".webp", ".gif") -and $_.Directory.Name -ne "_logs" })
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
    $WorkRoot = Join-Path $env:TEMP ("imgfmt-" + (Get-Date -Format "yyyyMMdd-HHmmss"))
}
if (-not (Test-Path -LiteralPath $WorkRoot)) { [void][IO.Directory]::CreateDirectory($WorkRoot) }
$WorkRoot = (Resolve-Path -LiteralPath $WorkRoot).ProviderPath
Write-Host "工作目录：$WorkRoot" -ForegroundColor Cyan

function New-CaseDir([string]$Name) {
    $dir = Join-Path $WorkRoot $Name
    foreach ($child in @("src", "out", "tmp")) {
        [void][IO.Directory]::CreateDirectory((Join-Path $dir $child))
    }
    return $dir
}

try {
    # =======================================================================
    # 用例 1：动画 GIF / 动画 WebP / APNG 一律整体跳过，绝不静默丢帧
    # =======================================================================
    Test-Case "动图与多页" {
        $dir = New-CaseDir "animated"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        $tmp = Join-Path $dir "tmp"
        New-AnimatedGif (Join-Path $src "anim.gif") $tmp
        New-AnimatedWebp (Join-Path $src "anim.webp") $tmp
        New-Apng (Join-Path $src "anim.png") $tmp

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out
        Test-StatusSet "动图与多页" $rows @{
            "anim.gif"  = "SKIPPED_ANIMATED_OR_MULTIPAGE"
            "anim.webp" = "SKIPPED_ANIMATED_OR_MULTIPAGE"
            "anim.png"  = "SKIPPED_ANIMATED_OR_MULTIPAGE"
        }
        $produced = @(Get-ImageOutputs $out)
        # 空数组不能直接取 .Name（StrictMode 下会抛"属性不存在"），先算好再拼。
        $names = if ($produced.Count -gt 0) { ($produced | ForEach-Object { $_.Name }) -join ',' } else { '-' }
        Add-Result "动图与多页" "不产出任何图片" "0 个产物" "$($produced.Count) 个（$names）" $(if ($produced.Count -eq 0) { "PASS" } else { "FAIL" })
        Add-Result "动图与多页" "跳过不算失败" "exit=0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 2：零字节、截断、尾部垃圾
    # =======================================================================
    Test-Case "损坏与截断" {
        $dir = New-CaseDir "damaged"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        $tmp = Join-Path $dir "tmp"

        $base = Join-Path $tmp "base.jpg"
        New-RgbJpeg $base 640 480
        $bytes = [IO.File]::ReadAllBytes($base)

        [IO.File]::WriteAllBytes((Join-Path $src "empty.jpg"), [byte[]]@())
        [IO.File]::WriteAllBytes((Join-Path $src "trunc.jpg"), [byte[]]$bytes[0..([int]($bytes.Length * 0.6))])
        $junk = New-Object byte[] 512
        for ($i = 0; $i -lt $junk.Length; $i++) { $junk[$i] = 0x41 }
        [IO.File]::WriteAllBytes((Join-Path $src "tail.jpg"), [byte[]]($bytes + $junk))

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out

        $empty = $rows | Where-Object File -eq "empty.jpg"
        $emptyStatus = if ($empty) { [string]$empty.Status } else { "(无记录)" }
        Add-Result "损坏与截断" "零字节文件判 FAILED" "FAILED" $emptyStatus $(if ($emptyStatus -eq "FAILED") { "PASS" } else { "FAIL" })
        $emptyOutput = Test-Path -LiteralPath (Join-Path $out "empty.jpg")
        Add-Result "损坏与截断" "零字节不落产物" "无 empty.jpg 输出" $(if ($emptyOutput) { "存在输出" } else { "无输出" }) $(if (-not $emptyOutput) { "PASS" } else { "FAIL" })

        # 截断的 JPEG 在 libvips 里通常能容错解码（缺失区域补灰），所以不写死状态，
        # 只要求"结论确定且不留半成品"：SUCCESS 必须有可解码产物，FAILED 必须无产物。
        $trunc = $rows | Where-Object File -eq "trunc.jpg"
        $truncStatus = if ($trunc) { [string]$trunc.Status } else { "(无记录)" }
        $truncOutput = Test-Path -LiteralPath (Join-Path $out "trunc.jpg")
        $consistent = ($truncStatus -eq "SUCCESS" -and $truncOutput) -or ($truncStatus -eq "FAILED" -and -not $truncOutput)
        Add-Result "损坏与截断" "截断文件结论与产物一致" "SUCCESS 有产物 / FAILED 无产物" "$truncStatus / 产物=$truncOutput" $(if ($consistent) { "PASS" } else { "FAIL" })

        $tail = $rows | Where-Object File -eq "tail.jpg"
        $tailStatus = if ($tail) { [string]$tail.Status } else { "(无记录)" }
        $tailDecoded = $tail -and ([string]$tail.ValidationLevel -eq "FULL_DECODE")
        Add-Result "损坏与截断" "尾部垃圾仍可完整解码" "SUCCESS 且 FULL_DECODE" "$tailStatus / $(if ($tail) { $tail.ValidationLevel } else { '-' })" $(if ($tailStatus -eq "SUCCESS" -and $tailDecoded) { "PASS" } else { "FAIL" })

        Add-Result "损坏与截断" "存在 FAILED 时退出码为 1" "1" "$($run.ExitCode)" $(if ($run.ExitCode -eq 1) { "PASS" } else { "FAIL" })
    }
    # =======================================================================
    # 用例 4：-RequireCompleteFile 把"结构性截断"提前拦住
    # =======================================================================
    Test-Case "完整性开关" {
        $dir = Join-Path $WorkRoot "damaged"
        $src = Join-Path $dir "src"
        $outStrict = Join-Path $dir "out-strict"
        $outLoose = Join-Path $dir "out-loose"
        [void][IO.Directory]::CreateDirectory($outStrict)
        [void][IO.Directory]::CreateDirectory($outLoose)

        # 不带开关：与历史行为一致，截断的 JPEG 被 libvips 容错解码后照常发布。
        $null = Invoke-Compress @("-InputPath", $src, "-OutputPath", $outLoose, "-LogDirectory", (Join-Path $outLoose "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $looseTrunc = (Get-ReportRows $outLoose) | Where-Object File -eq "trunc.jpg"
        Add-Result "完整性开关" "默认不启用（兼容旧行为）" "trunc.jpg 非 FAILED" "$(if ($looseTrunc) { $looseTrunc.Status } else { '(无记录)' })" $(if ($looseTrunc -and $looseTrunc.Status -ne "FAILED") { "PASS" } else { "FAIL" })

        # 打开开关：截断源直接 FAILED、不落产物、exit 1；尾部带垃圾但结束标记齐全的仍然放行。
        $strict = Invoke-Compress @("-InputPath", $src, "-OutputPath", $outStrict, "-LogDirectory", (Join-Path $outStrict "_logs"), "-Profile", "photo", "-RequireCompleteFile", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $outStrict
        $strictTrunc = $rows | Where-Object File -eq "trunc.jpg"
        $truncStatus = if ($strictTrunc) { [string]$strictTrunc.Status } else { "(无记录)" }
        $truncReason = if ($strictTrunc) { [string]$strictTrunc.Reason } else { "" }
        $truncOutput = Test-Path -LiteralPath (Join-Path $outStrict "trunc.jpg")
        Add-Result "完整性开关" "截断源判 FAILED" "FAILED 且原因含'截断'" "$truncStatus / $truncReason" $(if ($truncStatus -eq "FAILED" -and $truncReason -like "*截断*") { "PASS" } else { "FAIL" })
        Add-Result "完整性开关" "截断源不落产物" "无 trunc.jpg 输出" $(if ($truncOutput) { "存在输出" } else { "无输出" }) $(if (-not $truncOutput) { "PASS" } else { "FAIL" })
        $strictTail = ($rows | Where-Object File -eq "tail.jpg").Status
        Add-Result "完整性开关" "EOI 完好的尾部垃圾仍放行" "tail.jpg=SUCCESS" "tail.jpg=$strictTail" $(if ($strictTail -eq "SUCCESS") { "PASS" } else { "FAIL" })
        Add-Result "完整性开关" "退出码" "1（有 FAILED）" "$($strict.ExitCode)" $(if ($strict.ExitCode -eq 1) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 3：扩展名与真实内容不符，必须在编码前拦下
    # =======================================================================
    Test-Case "伪装扩展名" {
        $dir = New-CaseDir "spoof"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        $tmp = Join-Path $dir "tmp"

        $jpeg = Join-Path $tmp "seed.jpg"
        New-RgbJpeg $jpeg 400 300
        Copy-Item -LiteralPath $jpeg -Destination (Join-Path $src "spoof.webp")
        $gifTmp = Join-Path $tmp "seed-gif-src"
        [void][IO.Directory]::CreateDirectory($gifTmp)
        $gif = Join-Path $tmp "seed.gif"
        New-AnimatedGif $gif $gifTmp
        Copy-Item -LiteralPath $gif -Destination (Join-Path $src "gifnamed.png")

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out
        Test-StatusSet "伪装扩展名" $rows @{
            "spoof.webp"   = "SKIPPED_FORMAT_MISMATCH"
            "gifnamed.png" = "SKIPPED_FORMAT_MISMATCH"
        }
        $produced = @(Get-ImageOutputs $out)
        Add-Result "伪装扩展名" "不产出图片" "0 个产物" "$($produced.Count) 个" $(if ($produced.Count -eq 0) { "PASS" } else { "FAIL" })
        Add-Result "伪装扩展名" "不误判为失败" "exit=0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 5：APNG 判定 fail-closed——无法确认时按动图跳过，不静默丢帧
    # =======================================================================
    Test-Case "APNG 无法确认" {
        $dir = New-CaseDir "apng-unknown"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        $tmp = Join-Path $dir "tmp"
        New-PngWithHugeMetadata (Join-Path $src "hugemeta.png") $tmp

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $rows = Get-ReportRows $out
        $row = $rows | Where-Object File -eq "hugemeta.png"
        $status = if ($row) { [string]$row.Status } else { "(无记录)" }
        $reason = if ($row) { [string]$row.Reason } else { "" }
        Add-Result "APNG 无法确认" "首个 IDAT 在 1 MB 外按动图跳过" "SKIPPED_ANIMATED_OR_MULTIPAGE" $status $(if ($status -eq "SKIPPED_ANIMATED_OR_MULTIPAGE") { "PASS" } else { "FAIL" })
        Add-Result "APNG 无法确认" "原因写明无法确认" "原因含'无法确认'" $reason $(if ($reason -like "*无法确认*") { "PASS" } else { "FAIL" })
        $produced = @(Get-ImageOutputs $out | Where-Object Name -like "hugemeta*")
        Add-Result "APNG 无法确认" "不产出该文件产物" "0 个" "$($produced.Count) 个" $(if ($produced.Count -eq 0) { "PASS" } else { "FAIL" })
        Add-Result "APNG 无法确认" "跳过不算失败" "exit=0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
    }

    # =======================================================================
    # 用例 6：输出卷磁盘预检——需求下限 512 MB、读得到空间时留 ok 事件
    # =======================================================================
    Test-Case "磁盘预检" {
        $dir = New-CaseDir "diskcheck"
        $src = Join-Path $dir "src"
        $out = Join-Path $dir "out"
        $tmp = Join-Path $dir "tmp"
        New-RgbJpeg (Join-Path $src "small.jpg") 400 300

        $run = Invoke-Compress @("-InputPath", $src, "-OutputPath", $out, "-LogDirectory", (Join-Path $out "_logs"), "-Profile", "photo", "-VipsPath", $script:Vips, "-ExitWithCode")
        $row = (Get-ReportRows $out) | Where-Object File -eq "small.jpg"
        Add-Result "磁盘预检" "空间充足时照常处理" "small.jpg=SUCCESS" "$(if ($row) { $row.Status } else { '(无记录)' })" $(if ($row -and $row.Status -eq "SUCCESS") { "PASS" } else { "FAIL" })

        $eventFile = Get-ChildItem -LiteralPath (Join-Path $out "_logs") -Filter "events-image-*.jsonl" -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime | Select-Object -Last 1
        $okEvent = $null
        $insufficient = $false
        if ($eventFile) {
            $lines = @(Get-Content -LiteralPath $eventFile.FullName)
            $okLine = $lines | Where-Object { $_ -match 'image-disk-space-ok' } | Select-Object -First 1
            if ($okLine) { $okEvent = $okLine | ConvertFrom-Json }
            $insufficient = @($lines | Where-Object { $_ -match 'batch-disk-space-insufficient' }).Count -gt 0
        }
        $required = if ($okEvent) { [long]$okEvent.requiredBytes } else { -1 }
        Add-Result "磁盘预检" "留 ok 事件且需求=512 MB 下限" "requiredBytes=536870912" $(if ($okEvent) { "$required" } else { "(无事件)" }) $(if ($required -eq 536870912) { "PASS" } else { "FAIL" })
        $free = if ($okEvent) { [long]$okEvent.freeBytes } else { -1 }
        Add-Result "磁盘预检" "ok 事件带可用空间" "freeBytes>0" "$free" $(if ($free -gt 0) { "PASS" } else { "FAIL" })
        Add-Result "磁盘预检" "空间够用时不出失败事件" "无 batch-disk-space-insufficient" $(if ($insufficient) { "出现" } else { "未出现" }) $(if (-not $insufficient) { "PASS" } else { "FAIL" })
        Add-Result "磁盘预检" "退出码" "0" "$($run.ExitCode)" $(if ($run.ExitCode -eq 0) { "PASS" } else { "FAIL" })
    }
} finally {
    $pass = @($script:Results | Where-Object Verdict -eq "PASS").Count
    $fail = @($script:Results | Where-Object Verdict -eq "FAIL").Count
    $skip = @($script:Results | Where-Object Verdict -eq "SKIP").Count

    Write-Host ""
    $script:Results | Format-Table -AutoSize -Wrap Area, Check, Expected, Actual, Verdict | Out-String -Width 200 | Write-Host
    Write-Host ("图片格式安全：PASS {0} / FAIL {1} / SKIP {2}（共 {3} 项）" -f $pass, $fail, $skip, $script:Results.Count) -ForegroundColor $(if ($fail -gt 0) { "Red" } else { "Green" })

    if ($KeepArtifacts) {
        Write-Host "工作目录保留：$WorkRoot"
    } elseif (Test-Path -LiteralPath $WorkRoot) {
        try { Remove-Item -LiteralPath $WorkRoot -Recurse -Force } catch { Write-Host "清理工作目录失败：$($_.Exception.Message)" -ForegroundColor Yellow }
    }
}

if (@($script:Results | Where-Object Verdict -eq "FAIL").Count -gt 0) { exit 1 }
exit 0
