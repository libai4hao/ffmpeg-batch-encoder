#Requires -Version 7.0
# GPU 采样脚本测试：解析/聚合/统计三段纯函数必须稳，否则"编码在 GPU 上"这种结论就是编的。
# 不依赖独显：真实采样只在计数器可用时跑一次，读不到就跳过并说明原因。
[CmdletBinding()]
param([switch]$SkipLive)
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$sampler = Join-Path $PSScriptRoot "Measure-Gpu-Counters.ps1"
if (-not (Test-Path -LiteralPath $sampler -PathType Leaf)) { throw "找不到采样脚本：$sampler" }

$passed = 0
function Assert-That([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "断言失败：$Message" }
    $script:passed++
}
function Get-FunctionText([string]$Path, [string]$Name) {
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name }, $true) | Select-Object -First 1
    if (-not $fn) { throw "找不到函数：$Name" }
    return $fn.Extent.Text
}

# --- 1. 实例名解析 ---------------------------------------------------------------
. ([scriptblock]::Create((Get-FunctionText $sampler "ConvertFrom-GpuEngineInstanceName")))
$p3d = ConvertFrom-GpuEngineInstanceName -InstanceName "pid_1852_luid_0x00000000_0x0001040a_phys_0_eng_1_engtype_3d"
Assert-That ($null -ne $p3d) "标准 3D 实例应能解析"
Assert-That ($p3d.EngType -eq "3d") "engtype 应归一为 3d，实际 $($p3d.EngType)"
Assert-That ($p3d.Pid -eq 1852) "应取到 pid，实际 $($p3d.Pid)"
$pdec = ConvertFrom-GpuEngineInstanceName -InstanceName "pid_9_luid_0x0_0x1_phys_0_eng_0_engtype_VideoDecode"
Assert-That ($pdec.EngType -eq "videodecode") "大小写与英文名应归一为 videodecode，实际 $($pdec.EngType)"
$penc = ConvertFrom-GpuEngineInstanceName -InstanceName "pid_9_luid_0x0_0x1_phys_0_eng_0_engtype_VideoEncode"
Assert-That ($penc.EngType -eq "videoencode") "编码引擎应为 videoencode"
$punder = ConvertFrom-GpuEngineInstanceName -InstanceName "pid_9_luid_0x0_0x1_phys_0_eng_0_engtype_video_decode"
Assert-That ($punder.EngType -eq "videodecode") "下划线写法 video_decode 也要归一"
Assert-That ($null -eq (ConvertFrom-GpuEngineInstanceName -InstanceName "luid_0x00000000_0x0001040a_phys_0")) "显存实例没有 engtype，应返回 null"
Assert-That ($null -eq (ConvertFrom-GpuEngineInstanceName -InstanceName "")) "空实例名应返回 null"
Assert-That ($null -eq (ConvertFrom-GpuEngineInstanceName -InstanceName $null)) "null 实例名应返回 null"

# --- 2. 聚合 ---------------------------------------------------------------------
. ([scriptblock]::Create((Get-FunctionText $sampler "Get-GpuEngineAggregate")))
function New-Sample([string]$Path, [string]$Instance, [double]$Value) {
    [pscustomobject]@{ Path = $Path; InstanceName = $Instance; CookedValue = $Value }
}
$enginePath = "\\pc\gpu engine(pid_1_engtype_3d)\utilization percentage"
$memPath = "\\pc\gpu adapter memory(luid_0x0_0x1_phys_0)\dedicated usage"
$samples = @(
    New-Sample $enginePath "pid_100_luid_0x0_0x1_phys_0_eng_0_engtype_3d" 12.5
    New-Sample $enginePath "pid_200_luid_0x0_0x1_phys_0_eng_1_engtype_3d" 2.5
    New-Sample $enginePath "pid_100_luid_0x0_0x1_phys_0_eng_0_engtype_VideoDecode" 41.0
    New-Sample $enginePath "pid_100_luid_0x0_0x1_phys_0_eng_1_engtype_VideoEncode" 78.0
    New-Sample $enginePath "pid_300_luid_0x0_0x1_phys_0_eng_2_engtype_Copy" 1.5
    New-Sample $enginePath "pid_400_luid_0x0_0x1_phys_0_eng_3_engtype_Compute" 3.0
    New-Sample $memPath "luid_0x00000000_0x0001040a_phys_0" 524288000
    New-Sample $memPath "luid_0x00000000_0x000127f0_phys_0" 104857600
)
$agg = Get-GpuEngineAggregate -CounterSamples $samples
Assert-That ($agg.Available) "给了引擎实例就应判为可用"
Assert-That ($agg.Engine["3d"] -eq 15.0) "3D 应跨实例求和为 15，实际 $($agg.Engine["3d"])"
Assert-That ($agg.Engine["videodecode"] -eq 41.0) "解码引擎应为 41，实际 $($agg.Engine["videodecode"])"
Assert-That ($agg.Engine["videoencode"] -eq 78.0) "编码引擎应为 78"
Assert-That ($agg.Engine["copy"] -eq 1.5) "Copy 引擎应为 1.5"
Assert-That ($agg.Engine["compute"] -eq 3.0) "未命名引擎不应被丢掉，应保留原名，实际 $($agg.Engine["compute"])"
Assert-That ($agg.Total -eq 138.5) "总数应为 138.5（15+41+78+1.5+3），实际 $($agg.Total)"
$aggPid = Get-GpuEngineAggregate -CounterSamples $samples -ProcessIds @(100)
Assert-That ($aggPid.Engine["3d"] -eq 12.5) "限定 pid 100 后 3D 只剩它自己的 12.5，实际 $($aggPid.Engine["3d"])"
Assert-That ($aggPid.Engine["videoencode"] -eq 78.0) "限定 pid 后编码引擎应保留 78"
Assert-That (-not $aggPid.Engine.ContainsKey("copy")) "别的进程的 Copy 实例应被过滤掉"
$aggPidNone = Get-GpuEngineAggregate -CounterSamples $samples -ProcessIds @(9999)
Assert-That (-not $aggPidNone.Available) "给定 pid 没有实例时应判为不可用"
# AMD 只报一个 video 引擎：不能被折叠成 Other，否则唯一有效信号就没了
$amdSamples = @(New-Sample $enginePath "pid_7_luid_0x0_0x1_phys_0_eng_0_engtype_video" 97.5)
$amd = Get-GpuEngineAggregate -CounterSamples $amdSamples
Assert-That ($amd.Engine.ContainsKey("video")) "通用 video 引擎应保留为独立类型"
Assert-That ($amd.Engine["video"] -eq 97.5) "video 引擎数值应为 97.5"
Assert-That ($agg.MemoryBytes -eq 524288000) "显存应取各适配器最大值而非相加，实际 $($agg.MemoryBytes)"
Assert-That ($agg.MemorySeen) "识别到显存计数器时应置 MemorySeen"
$emptyAgg = Get-GpuEngineAggregate -CounterSamples @()
Assert-That (-not $emptyAgg.Available) "空样本应判为不可用"
Assert-That ($emptyAgg.Total -eq 0) "空样本总数应为 0"
$memOnly = Get-GpuEngineAggregate -CounterSamples @((New-Sample $memPath "luid_0x0_0x1_phys_0" 1000))
Assert-That (-not $memOnly.Available) "只有显存样本时不能声称引擎可用"
Assert-That ($memOnly.MemorySeen) "只有显存样本也要记下 MemorySeen"

# --- 3. 统计 ---------------------------------------------------------------------
. ([scriptblock]::Create((Get-FunctionText $sampler "Get-GpuSampleStatistics")))
$st = Get-GpuSampleStatistics -Values @(0, 10, 20, 30, 40)
Assert-That ($st.Count -eq 5) "样本数应为 5"
Assert-That ($st.Mean -eq 20) "均值应为 20，实际 $($st.Mean)"
Assert-That ($st.Max -eq 40) "峰值应为 40"
Assert-That ($st.P95 -eq 40) "5 个样本的 P95 取最近秩即最大值 40"
$st2 = Get-GpuSampleStatistics -Values @(1..100 | ForEach-Object { [double]$_ })
Assert-That ($st2.P95 -eq 95) "1..100 的 P95 应为 95，实际 $($st2.P95)"
$stEmpty = Get-GpuSampleStatistics -Values @()
Assert-That ($stEmpty.Count -eq 0 -and $null -eq $stEmpty.Mean) "空输入应返回 Count 0 与 null 统计量"
$stSingle = Get-GpuSampleStatistics -Values @(7.5)
Assert-That ($stSingle.Mean -eq 7.5 -and $stSingle.P95 -eq 7.5 -and $stSingle.Max -eq 7.5) "单样本三个统计量都应是它自己"

# --- 4. 温度字段回退 -------------------------------------------------------------
. ([scriptblock]::Create((Get-FunctionText $sampler "Get-GpuThermalSample")))
$probe = Join-Path ([IO.Path]::GetTempPath()) ("gpuprobe-" + [guid]::NewGuid().ToString("N") + ".ps1")
try {
    Set-Content -LiteralPath $probe -Encoding utf8 -Value 'Write-Output ''{"hotspot_c": 71.5, "cpu_c": 55}'''
    $thermal = Get-GpuThermalSample -ProbeCommand (Get-Command pwsh).Source -ProbeArguments @("-NoProfile", "-File", $probe) -Fields "hotspot_c,edge_c"
    Assert-That ($null -ne $thermal) "探针输出了 hotspot_c 就应该读到读数"
    Assert-That ($thermal.Celsius -eq 71.5) "应读到 71.5℃，实际 $($thermal.Celsius)"
    Assert-That ($thermal.Source -eq "probe:hotspot_c") "来源应记到字段名，实际 $($thermal.Source)"
    $thermalCpu = Get-GpuThermalSample -ProbeCommand (Get-Command pwsh).Source -ProbeArguments @("-NoProfile", "-File", $probe) -Fields "nonexistent,cpu_c"
    Assert-That ($thermalCpu.Celsius -eq 55) "首选字段缺失应回退到 cpu_c，实际 $($thermalCpu.Celsius)"
    Set-Content -LiteralPath $probe -Encoding utf8 -Value 'Write-Output ''{"other": 1}'''
    $thermalNone = Get-GpuThermalSample -ProbeCommand (Get-Command pwsh).Source -ProbeArguments @("-NoProfile", "-File", $probe) -Fields "hotspot_c"
    Assert-That ($null -eq $thermalNone) "没有任何候选字段时应返回 null（并继续尝试 LHM，本机通常也没有）"
} finally {
    if (Test-Path -LiteralPath $probe) { Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue }
}

# --- 5. 真实采样（可选） ---------------------------------------------------------
$liveSkipped = $false
if ($SkipLive) { $liveSkipped = $true }
else {
    $sets = @(Get-Counter -ListSet "GPU Engine" -ErrorAction SilentlyContinue)
    if ($sets.Count -eq 0) { $liveSkipped = $true }
    else {
        $outDir = Join-Path ([IO.Path]::GetTempPath()) ("gpu-live-" + [guid]::NewGuid().ToString("N"))
        try {
            & $sampler -DurationSeconds 6 -IntervalSeconds 1 -OutputDirectory $outDir -NoThermal | Out-Null
            $csv = Get-ChildItem -LiteralPath $outDir -Filter "gpu-samples-*.csv" | Select-Object -First 1
            $json = Get-ChildItem -LiteralPath $outDir -Filter "gpu-summary-*.json" | Select-Object -First 1
            Assert-That ($null -ne $csv) "真实采样应写出 CSV"
            Assert-That ($null -ne $json) "真实采样应写出汇总 JSON"
            $rows = @(Import-Csv -LiteralPath $csv.FullName)
            Assert-That ($rows.Count -ge 2) "6 秒采样至少应有 2 行，实际 $($rows.Count)"
            $header = (Get-Content -LiteralPath $csv.FullName -TotalCount 1)
            Assert-That ($header -eq "Timestamp,ProcessMatched,Engine3D,EngineVideo,EngineVideoDecode,EngineVideoEncode,EngineCopy,EngineOther,EngineTotal,GpuMemDedicatedMB,ThermalC,ThermalSource,SampleSeconds") "CSV 表头应保持稳定列序"
            $summary = Get-Content -LiteralPath $json.FullName -Raw | ConvertFrom-Json
            Assert-That ($null -ne $summary.engines) "汇总里应有 engines 段"
            Assert-That ($summary.sampleCount -eq $rows.Count) "汇总的 sampleCount 要与 CSV 行数一致"
            Assert-That ($rows[0].ProcessMatched -eq 1) "不带 -ProcessName 时每行都应标记进程已匹配"
            Assert-That ($null -ne $summary.gpuMemoryMb) "汇总里应有显存统计段"
        } finally {
            if (Test-Path -LiteralPath $outDir) { Remove-Item -LiteralPath $outDir -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
}

$tail = if ($liveSkipped) { "真实采样跳过（本机没有 GPU Engine 计数器或显式 -SkipLive）" } else { "真实采样已跑一次" }
Write-Host "GPU 采样测试通过：实例名解析（3D/解码/编码/Copy/下划线写法/非引擎行）、按引擎类型跨实例求和、未知名与 AMD 通用 video 引擎都保留、pid 过滤、显存取最大值、均值/P95/峰值、温度字段回退；$tail。（$passed 项断言）" -ForegroundColor Green


