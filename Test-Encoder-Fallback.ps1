#Requires -Version 7.0
# Unit test for the AMF→x265 fallback classifier. No FFmpeg, no batch: the rule is pure, so the
# decision "is this failure worth retrying in x265" can be pinned without provoking a real AMF fault.
# The failure mode this guards: a disk-full or unreadable-source error would otherwise be retried in
# x265 and burn the same hours again before failing identically.
[CmdletBinding()]
param()
# TEST-COUNT: 22
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$compress = Join-Path $PSScriptRoot "Compress-Video.ps1"
if (-not (Test-Path -LiteralPath $compress -PathType Leaf)) { throw "找不到主程序：$compress" }

function Get-FunctionText([string]$Path, [string]$Name) {
    # V3.29.124：视频引擎实现按职责拆到 lib\video\*.ps1；入口脚本先找，找不到再按文件名去模块里找。
    $candidates = @($Path)
    if ((Split-Path -Leaf $Path) -eq 'Compress-Video.ps1') {
        $moduleDir = Join-Path (Split-Path -Parent $Path) 'lib\video'
        if (Test-Path -LiteralPath $moduleDir -PathType Container) {
            $candidates += @(Get-ChildItem -LiteralPath $moduleDir -Filter '*.ps1' -File | Sort-Object Name | ForEach-Object { $_.FullName })
        }
    }
    foreach ($candidate in $candidates) {
        $tokens = $null; $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($candidate, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count -gt 0) { throw "$candidate 有语法错误：$($parseErrors[0].Message)" }
        $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name }, $true) | Select-Object -First 1
        if ($null -ne $fn) { return $fn.Extent.Text }
    }
    throw "找不到函数 $Name（$Path 与 lib\video\*.ps1）"
}
. ([scriptblock]::Create((Get-FunctionText $compress "Get-EncoderFallbackVerdict")))

$passed = 0
$failures = New-Object System.Collections.Generic.List[string]
function Assert-That([bool]$Condition, [string]$Message) {
    if ($Condition) { $script:passed++ } else { $script:failures.Add($Message) }
}

$cases = @(
    @{ Name = "磁盘满"; Tail = "av_interleaved_write_frame(): No space left on device"; Allowed = $false; Class = "io" },
    @{ Name = "写入被拒"; Tail = "Error opening output file D:\out\a.mp4.`nPermission denied"; Allowed = $false; Class = "io" },
    @{ Name = "源文件损坏"; Tail = "[mov,mp4,m4a,3gp,3g2,mj2 @ 0000] moov atom not found`nInvalid data found when processing input"; Allowed = $false; Class = "source" },
    @{ Name = "源文件缺失"; Tail = "No such file or directory"; Allowed = $false; Class = "source" },
    @{ Name = "AMF 初始化失败"; Tail = "[hevc_amf @ 0000] amf: InitializeEncoder failed, error 4"; Allowed = $true; Class = "encoder" },
    @{ Name = "通用编码失败"; Tail = "Conversion failed!"; Allowed = $true; Class = "encoder" },
    @{ Name = "无 stderr"; Tail = ""; Allowed = $true; Class = "unknown" }
)
foreach ($case in $cases) {
    $verdict = Get-EncoderFallbackVerdict $case.Tail
    Assert-That ([bool]$verdict.Allowed -eq $case.Allowed) "$($case.Name)：Allowed 应为 $($case.Allowed)，实际 $($verdict.Allowed)"
    Assert-That ([string]$verdict.Class -eq $case.Class) "$($case.Name)：Class 应为 $($case.Class)，实际 $($verdict.Class)"
    Assert-That (-not [string]::IsNullOrWhiteSpace([string]$verdict.Why)) "$($case.Name)：Why 为空，日志无法解释不重试的原因"
}
# A disk error that also mentions the encoder still must not be retried: IO wins over "amf" in the text.
$mixed = Get-EncoderFallbackVerdict "[hevc_amf @ 0000] amf: InitializeEncoder failed`nNo space left on device"
Assert-That (-not $mixed.Allowed -and $mixed.Class -eq "io") "同时含 amf 与磁盘满时仍应判 io/不重试"

if ($failures.Count -gt 0) { throw ("断言失败：`n - " + ($failures -join "`n - ")) }
Write-Host "编码器回退分类单测通过：IO/源文件错误不回退 x265，编码器错误回退，空 stderr 保守回退。（$passed 项断言）" -ForegroundColor Green
