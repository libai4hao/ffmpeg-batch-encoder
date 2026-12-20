#Requires -Version 7.0
# TEST-COUNT: 6
# 单元回归：Compress-Image.ps1 的 ConvertTo-UtcTicks 必须同时吃下 数字 ticks / ISO 串 / DateTime。
# 背景：清单把 source.lastWriteUtcTicks 写成 JSON 整数，PS 7.5+ 的 ConvertFrom-Json 会把它读回成
# Int64。若函数没有数字分支，数字会被 [string] 化后 TryParse 失败 → -1，图片续跑的 ticks 比较形同虚设。
# 不依赖 ffmpeg / libvips：用 AST 抽取函数体直接在内存里单测这条路径。
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$imageScript = Join-Path $PSScriptRoot "Compress-Image.ps1"
# V3.29.125 Phase 1：图片引擎函数拆到 lib\image\*.ps1，入口找不到函数时回退搜模块。
$imageCandidates = @($imageScript)
$imageModuleDir = Join-Path $PSScriptRoot "lib\image"
if (Test-Path -LiteralPath $imageModuleDir -PathType Container) {
    $imageCandidates += @(Get-ChildItem -LiteralPath $imageModuleDir -Filter "*.ps1" -File | Sort-Object Name | ForEach-Object { $_.FullName })
}
$fn = $null
foreach ($imageCandidate in $imageCandidates) {
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($imageCandidate, [ref]$null, [ref]$null)
    $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq "ConvertTo-UtcTicks" }, $true) | Select-Object -First 1
    if ($null -ne $fn) { break }
}
if ($null -eq $fn) { throw "找不到 ConvertTo-UtcTicks 函数定义" }
. ([scriptblock]::Create($fn.Extent.Text))   # 在当前作用域定义该函数

$failures = New-Object System.Collections.Generic.List[string]
function Check([string]$Name, $Expected, $Actual) {
    $pass = ("$Expected" -eq "$Actual")
    $verdict = if ($pass) { "PASS" } else { "FAIL" }
    Write-Host ("{0} {1,-40} 期望={2} 实测={3}" -f $verdict, $Name, $Expected, $Actual)
    if (-not $pass) { $failures.Add("$Name 期望=$Expected 实测=$Actual") }
}

$iso = "2026-01-02T03:04:06.1234567Z"
$isoTicks = [datetime]::Parse($iso, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime().Ticks
$longTicks = [long]639029198467654321
$dt = [datetime]::new(2026, 1, 2, 3, 4, 5, [System.DateTimeKind]::Utc)

Check "null -> -1" -1 (ConvertTo-UtcTicks $null)
Check "ISO 串 -> 精确 ticks" $isoTicks (ConvertTo-UtcTicks $iso)
Check "DateTime -> ticks" $dt.ToUniversalTime().Ticks (ConvertTo-UtcTicks $dt)
Check "数字(long) ticks -> 原值" $longTicks (ConvertTo-UtcTicks $longTicks)
Check "数字(int) -> 原值" 123456789 (ConvertTo-UtcTicks 123456789)
Check "空白串 -> -1" -1 (ConvertTo-UtcTicks "   ")

if ($failures.Count -gt 0) {
    Write-Host ("`nConvertTo-UtcTicks 单测：{0} 项失败" -f $failures.Count) -ForegroundColor Red
    foreach ($f in $failures) { Write-Host ("  - " + $f) -ForegroundColor Red }
    exit 1
}
Write-Host "`nConvertTo-UtcTicks 单测：全部通过" -ForegroundColor Green
