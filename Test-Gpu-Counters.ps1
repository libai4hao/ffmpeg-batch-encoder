#Requires -Version 7.0
# TEST-COUNT: 144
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
    # V3.29.125 Phase 1：GPU 采样脚本函数拆到 lib\gpu\*.ps1；入口找不到时按文件名回退到模块。
    $candidates = @($Path)
    if ((Split-Path -Leaf $Path) -eq 'Measure-Gpu-Counters.ps1') {
        $gpuModuleDir = Join-Path (Split-Path -Parent $Path) 'lib\gpu'
        if (Test-Path -LiteralPath $gpuModuleDir -PathType Container) {
            $candidates += @(Get-ChildItem -LiteralPath $gpuModuleDir -Filter '*.ps1' -File | Sort-Object Name | ForEach-Object { $_.FullName })
        }
    }
    foreach ($candidate in $candidates) {
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($candidate, [ref]$tokens, [ref]$errors)
        $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $Name }, $true) | Select-Object -First 1
        if ($fn) { return $fn.Extent.Text }
    }
    throw "找不到函数：$Name"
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

# 引擎过滤范围与"跟随 PID"解耦（V3.29.118）：队列跟的是队列宿主，编码在 ffmpeg 子进程里。
. ([scriptblock]::Create((Get-FunctionText $sampler "Get-GpuEnginePidFilter")))
$filterFollowed = @(Get-GpuEnginePidFilter -Scope "followed" -ProcessIds @(25144))
Assert-That ($filterFollowed.Count -eq 1 -and $filterFollowed[0] -eq 25144) "followed 范围应只保留跟随 PID"
$filterAll = @(Get-GpuEnginePidFilter -Scope "all" -ProcessIds @(25144))
Assert-That ($filterAll.Count -eq 0) "all 范围必须不按任何 PID 过滤（否则队列永远看不到 ffmpeg）"
$filterEmpty = @(Get-GpuEnginePidFilter -Scope "followed" -ProcessIds @(0, -3))
Assert-That ($filterEmpty.Count -eq 0) "非正 PID 不应进入过滤集合"
$aggAll = Get-GpuEngineAggregate -CounterSamples $samples -ProcessIds (Get-GpuEnginePidFilter -Scope "all" -ProcessIds @(25144))
Assert-That ($aggAll.Engine["videoencode"] -eq 78.0 -and $aggAll.Engine["copy"] -eq 1.5) "all 范围应统计到别的进程（ffmpeg）的编码与 Copy"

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

# --- 3.5 统计口径与文件命名（V3.29.119） ----------------------------------------
. ([scriptblock]::Create((Get-FunctionText $sampler "Get-GpuRunStatistics")))
. ([scriptblock]::Create((Get-FunctionText $sampler "Get-GpuRunFileNames")))

# 剧本：编码时温度 60℃/显存 2 GB；编码结束后引擎空闲，但温度爬到 78℃、显存维持 6 GB。
# 引擎峰值必须只取活跃行；温度/显存峰值必须看到全部有效行，否则汇总会低于 CSV。
$mixRows = @(
    [pscustomobject]@{ EngineTotal = 80; EngineVideoEncode = 80; GpuMemDedicatedMB = 2000; ThermalC = 60; ThermalHotspotC = 65; ThermalEdgeC = 58; CpuPowerW = 45; GpuPowerW = 90 }
    [pscustomobject]@{ EngineTotal = 0; EngineVideoEncode = 0; GpuMemDedicatedMB = 6000; ThermalC = 78; ThermalHotspotC = 85; ThermalEdgeC = 74; CpuPowerW = ""; GpuPowerW = "" }
    [pscustomobject]@{ EngineTotal = 0; EngineVideoEncode = 0; GpuMemDedicatedMB = 0; ThermalC = ""; ThermalHotspotC = ""; ThermalEdgeC = ""; CpuPowerW = ""; GpuPowerW = "" }
)
$mix = Get-GpuRunStatistics -Rows $mixRows -KnownColumns @{ "videoencode" = "EngineVideoEncode" } -EngineTypes @("videoencode")
Assert-That ($mix.Engine["videoencode"].Count -eq 1 -and $mix.Engine["videoencode"].Max -eq 80) "引擎统计只覆盖活跃行（1 拍，峰值 80）"
Assert-That ($mix.Memory.Count -eq 2 -and $mix.Memory.Max -eq 6000) "显存峰值覆盖空闲样本（2 拍，峰值 6000 MB）"
Assert-That ($mix.Thermal.Count -eq 2 -and $mix.Thermal.Max -eq 78) "温度峰值覆盖编码后的空闲样本（2 拍，峰值 78℃）"
Assert-That ($mix.Hotspot.Max -eq 85 -and $mix.Edge.Max -eq 74) "热点/边缘温度也按全部有效行取峰值"
Assert-That ($mix.GpuPower.Count -eq 1 -and $mix.GpuPower.Max -eq 90) "功耗只在有读数的行上统计，不被空调行稀释"
Assert-That ($mix.ActiveSampleCount -eq 1 -and $mix.EngineOverRows -eq "active" -and $mix.DeviceOverRows -eq "all") "汇总声明两个口径：引擎 active、设备 all"

$idle = Get-GpuRunStatistics -Rows @($mixRows[1], $mixRows[2]) -KnownColumns @{ "videoencode" = "EngineVideoEncode" } -EngineTypes @("videoencode")
Assert-That ($idle.EngineOverRows -eq "all" -and $idle.Engine["videoencode"].Count -eq 2) "一拍活跃都没有时引擎退回全部行（否则峰值是空对象）"

$at = [datetime]::new(2026, 12, 11, 12, 0, 0, 123)
$nameA = Get-GpuRunFileNames -OutputDirectory "D:\samples" -RunTag "session-aaa" -Now $at
$nameB = Get-GpuRunFileNames -OutputDirectory "D:\samples" -RunTag "session-bbb" -Now $at
Assert-That ($nameA.CsvPath -ne $nameB.CsvPath -and $nameA.SummaryPath -ne $nameB.SummaryPath) "同一毫秒、不同会话标签必须产生不同文件名"
Assert-That ($nameA.CsvPath -match 'gpu-samples-20261211-120000-123-session-aaa\.csv$' -and $nameA.SummaryPath -match 'gpu-summary-20261211-120000-123-session-aaa\.json$') "文件名带毫秒与会话标签，CSV/summary 一一对应"
$nameC = Get-GpuRunFileNames -OutputDirectory "D:\samples" -Now $at
$nameD = Get-GpuRunFileNames -OutputDirectory "D:\samples" -Now $at
Assert-That ($nameC.CsvPath -ne $nameD.CsvPath) "没有会话标签时也要自动生成随机标签，避免同秒覆盖"

# --- 4. 温度字段回退 -------------------------------------------------------------
. ([scriptblock]::Create((Get-FunctionText $sampler "ConvertFrom-HwInfoLabel")))
. ([scriptblock]::Create((Get-FunctionText $sampler "ConvertFrom-HwInfoSensorBuffer")))
. ([scriptblock]::Create((Get-FunctionText $sampler "Get-HwInfoThermalField")))
. ([scriptblock]::Create((Get-FunctionText $sampler "Read-HwInfoSnapshot")))
. ([scriptblock]::Create((Get-FunctionText $sampler "Open-HwInfoSharedMemory")))
. ([scriptblock]::Create((Get-FunctionText $sampler "Close-HwInfoSharedMemory")))
. ([scriptblock]::Create((Get-FunctionText $sampler "Get-GpuThermalSample")))
$probe = Join-Path ([IO.Path]::GetTempPath()) ("gpuprobe-" + [guid]::NewGuid().ToString("N") + ".ps1")
try {
    Set-Content -LiteralPath $probe -Encoding utf8 -Value 'Write-Output ''{"hotspot_c": 71.5, "cpu_c": 55}'''
    $thermal = Get-GpuThermalSample -ProbeCommand (Get-Command pwsh).Source -ProbeArguments @("-NoProfile", "-File", $probe) -Fields "hotspot_c,edge_c"
    Assert-That ($thermal.Available) "探针输出了 hotspot_c 就应该读到读数"
    Assert-That ($thermal.Celsius -eq 71.5) "应读到 71.5℃，实际 $($thermal.Celsius)"
    Assert-That ($thermal.Source -eq "probe:hotspot_c") "来源应记到字段名，实际 $($thermal.Source)"
    $thermalCpu = Get-GpuThermalSample -ProbeCommand (Get-Command pwsh).Source -ProbeArguments @("-NoProfile", "-File", $probe) -Fields "nonexistent,cpu_c"
    Assert-That ($thermalCpu.Celsius -eq 55) "首选字段缺失应回退到 cpu_c，实际 $($thermalCpu.Celsius)"
    Set-Content -LiteralPath $probe -Encoding utf8 -Value 'Write-Output ''{"other": 1}'''
    $thermalNone = Get-GpuThermalSample -ProbeCommand (Get-Command pwsh).Source -ProbeArguments @("-NoProfile", "-File", $probe) -Fields "hotspot_c"
    Assert-That (-not $thermalNone.Available) "没有任何候选字段时不应判为可用（并继续尝试 LHM，本机通常也没有）"
    Assert-That ($null -eq $thermalNone.Celsius -and $thermalNone.Note) "读不到时 Celsius 为空且带原因说明，实际 Note=$($thermalNone.Note)"
} finally {
    if (Test-Path -LiteralPath $probe) { Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue }
}

# --- 5. HWiNFO 共享内存解析 -----------------------------------------------------
# 用合成缓冲区把布局钉住。真机上量到的布局是"元素长度由头部给出"（这台机器 392 字节传感器 /
# 460 字节读数），教材式的 264/316/320 只是历史变体，所以三种都要过一遍；值区偏移（284 vs
# 288）靠"Min <= Value <= Max 自洽"打分选，错偏移会整片失配，断言必须能抓住。
function Set-TestAscii([byte[]]$Buffer, [int]$Offset, [int]$Length, [string]$Text) {
    $bytes = [Text.Encoding]::ASCII.GetBytes($Text)
    [Array]::Copy($bytes, 0, $Buffer, $Offset, [math]::Min($bytes.Length, $Length - 1))
}
function Set-TestAnsi([byte[]]$Buffer, [int]$Offset, [int]$Length, [string]$Text) {
    $bytes = $null
    try { $bytes = [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.ANSICodePage).GetBytes($Text) } catch { }
    if ($null -eq $bytes -or $bytes.Length -eq 0) { $bytes = [Text.Encoding]::ASCII.GetBytes($Text) }
    [Array]::Copy($bytes, 0, $Buffer, $Offset, [math]::Min($bytes.Length, $Length - 1))
}
function Set-TestU32([byte[]]$Buffer, [int]$Offset, [uint32]$Value) {
    [Array]::Copy([BitConverter]::GetBytes($Value), 0, $Buffer, $Offset, 4)
}
function Set-TestDouble([byte[]]$Buffer, [int]$Offset, [double]$Value) {
    [Array]::Copy([BitConverter]::GetBytes($Value), 0, $Buffer, $Offset, 8)
}
function New-HwInfoTestImage {
    param(
        [int]$ReadingElement = 460,
        [int]$SensorElement = 392,
        [int]$ValueOffset = 284,
        [switch]$HeaderHoldsSectionSize
    )
    $sensors = @("CPU [#0]: Intel Core i5-13400F", "dGPU [#0]: AMD Radeon RX 6650 XT")
    $readings = @(
        @{ Sensor = 0; Label = "CPU Package"; Unit = "℃"; Value = 62.5 }
        @{ Sensor = 0; Label = "CPU Package Power"; Unit = "W"; Value = 88.2 }
        @{ Sensor = 1; Label = "GPU Temperature"; Unit = "℃"; Value = 55.0 }
        @{ Sensor = 1; Label = "GPU Hot Spot Temperature"; Unit = "℃"; Value = 71.5 }
        @{ Sensor = 1; Label = "GPU ASIC Power"; Unit = "W"; Value = 96.3 }
        @{ Sensor = 1; Label = "GPU Fan"; Unit = "RPM"; Value = 1200 }
    )
    $sensorOffset = 48
    $readingOffset = $sensorOffset + $SensorElement * $sensors.Count
    $buffer = New-Object byte[] ($readingOffset + $ReadingElement * $readings.Count)
    Set-TestU32 $buffer 0 0x53695748
    Set-TestU32 $buffer 4 2
    Set-TestU32 $buffer 8 1
    [Array]::Copy([BitConverter]::GetBytes([int64]1796396946), 0, $buffer, 12, 8)
    Set-TestU32 $buffer 20 $sensorOffset
    if ($HeaderHoldsSectionSize) {
        Set-TestU32 $buffer 24 ([uint32]($sensors.Count * 264))
        Set-TestU32 $buffer 36 ([uint32]($readings.Count * $ReadingElement))
    } else {
        Set-TestU32 $buffer 24 ([uint32]$SensorElement)
        Set-TestU32 $buffer 36 ([uint32]$ReadingElement)
    }
    Set-TestU32 $buffer 28 ([uint32]$sensors.Count)
    Set-TestU32 $buffer 32 $readingOffset
    Set-TestU32 $buffer 40 ([uint32]$readings.Count)
    Set-TestU32 $buffer 44 2000
    for ($i = 0; $i -lt $sensors.Count; $i++) {
        $o = $sensorOffset + $i * $SensorElement
        Set-TestU32 $buffer $o ([uint32]$i)
        Set-TestU32 $buffer ($o + 4) 0
        Set-TestAscii $buffer ($o + 8) 128 $sensors[$i]
        Set-TestAscii $buffer ($o + 136) 128 $sensors[$i]
        Set-TestAscii $buffer ($o + 264) 128 $sensors[$i]
    }
    for ($i = 0; $i -lt $readings.Count; $i++) {
        $o = $readingOffset + $i * $ReadingElement
        $r = $readings[$i]
        Set-TestU32 $buffer $o 1
        Set-TestU32 $buffer ($o + 4) ([uint32]$r.Sensor)
        Set-TestU32 $buffer ($o + 8) ([uint32]$i)
        Set-TestAscii $buffer ($o + 12) 128 $r.Label
        Set-TestAscii $buffer ($o + 140) 128 $r.Label
        Set-TestAnsi $buffer ($o + 268) 16 $r.Unit
        Set-TestDouble $buffer ($o + $ValueOffset) ([double]$r.Value)
        Set-TestDouble $buffer ($o + $ValueOffset + 8) ([double]($r.Value - 5))
        Set-TestDouble $buffer ($o + $ValueOffset + 16) ([double]($r.Value + 5))
        Set-TestDouble $buffer ($o + $ValueOffset + 24) ([double]$r.Value)
    }
    return $buffer
}

# 三种布局：真机形状（392/460）、教材 packed（264/316）、教材 aligned（264/320）
$shapes = @(
    @{ Name = "真机 392/460"; Reading = 460; Sensor = 392; ValueOffset = 284 }
    @{ Name = "旧版 packed 316"; Reading = 316; Sensor = 264; ValueOffset = 284 }
    @{ Name = "旧版 aligned 320"; Reading = 320; Sensor = 264; ValueOffset = 288 }
)
foreach ($shape in $shapes) {
    $image = New-HwInfoTestImage -ReadingElement $shape.Reading -SensorElement $shape.Sensor -ValueOffset $shape.ValueOffset
    $snap = ConvertFrom-HwInfoSensorBuffer -Buffer $image
    Assert-That ($snap.SignatureOk) "$($shape.Name)：签名应被识别（HWiS）"
    Assert-That ($snap.ElementSize -eq $shape.Reading) "$($shape.Name)：读数元素长度应取头部值 $($shape.Reading)，实际 $($snap.ElementSize)"
    Assert-That ($snap.SensorCount -eq 2) "$($shape.Name)：应有 2 个传感器，实际 $($snap.SensorCount)"
    Assert-That ($snap.ReadingCount -eq 6) "$($shape.Name)：应有 6 条读数，实际 $($snap.ReadingCount)"
    Assert-That ($snap.Sensors[1].Name -match 'RX 6650') "$($shape.Name)：传感器名应解出来，实际 $($snap.Sensors[1].Name)"
    Assert-That ($snap.Readings[3].Value -eq 71.5) "$($shape.Name)：Hot Spot 值应为 71.5，实际 $($snap.Readings[3].Value)（值区偏移 $($snap.ValueOffset)）"
    Assert-That ($snap.ValueOffset -eq $shape.ValueOffset) "$($shape.Name)：值区偏移应推导为 $($shape.ValueOffset)，实际 $($snap.ValueOffset)"
    Assert-That ($snap.Readings[3].Label -eq "GPU Hot Spot Temperature") "$($shape.Name)：读数标签应解出来，实际 $($snap.Readings[3].Label)"
    Assert-That ($snap.Readings[3].Unit -match '℃') "$($shape.Name)：单位应按 ANSI 解成 ℃，实际 $($snap.Readings[3].Unit)"
    $hotspot = Get-HwInfoThermalField -Snapshot $snap -Field "hotspot_c"
    Assert-That ($hotspot.Value -eq 71.5) "$($shape.Name)：hotspot_c 应命中 Hot Spot，实际 $($hotspot.Value)"
    $edge = Get-HwInfoThermalField -Snapshot $snap -Field "edge_c"
    Assert-That ($edge.Value -eq 55) "$($shape.Name)：edge_c 应命中 GPU Temperature，实际 $($edge.Value)"
    $cpuTemp = Get-HwInfoThermalField -Snapshot $snap -Field "cpu_c"
    Assert-That ($cpuTemp.Value -eq 62.5) "$($shape.Name)：cpu_c 应命中 CPU Package，实际 $($cpuTemp.Value)"
    $cpuPower = Get-HwInfoThermalField -Snapshot $snap -Field "cpu_power_w"
    Assert-That ($cpuPower.Value -eq 88.2) "$($shape.Name)：cpu_power_w 应命中 CPU Package Power，实际 $($cpuPower.Value)"
    $gpuPower = Get-HwInfoThermalField -Snapshot $snap -Field "gpu_power_w"
    Assert-That ($gpuPower.Value -eq 96.3) "$($shape.Name)：gpu_power_w 应命中 GPU ASIC Power，实际 $($gpuPower.Value)"
    $gpuTemp = Get-HwInfoThermalField -Snapshot $snap -Field "gpu_c"
    Assert-That ($gpuTemp.Value -eq 55 -and $gpuTemp.Unit -notmatch 'RPM') "$($shape.Name)：gpu_c 不能被 GPU Fan（RPM）冒充，实际 $($gpuTemp.Value) $($gpuTemp.Unit)"
}

# 头部写"整段长度"而不是"单个元素长度"的旧实现也要认出来
$sectionImage = New-HwInfoTestImage -ReadingElement 316 -SensorElement 264 -ValueOffset 284 -HeaderHoldsSectionSize
$sectionSnap = ConvertFrom-HwInfoSensorBuffer -Buffer $sectionImage
Assert-That ($sectionSnap.ElementSize -eq 316) "头部给整段长度时应回退出元素长度 316，实际 $($sectionSnap.ElementSize)"
Assert-That ((Get-HwInfoThermalField -Snapshot $sectionSnap -Field "hotspot_c").Value -eq 71.5) "整段长度口径下 hotspot_c 仍应命中"

$badSig = New-Object byte[] 64
Set-TestU32 $badSig 0 0x12345678
$badSnap = ConvertFrom-HwInfoSensorBuffer -Buffer $badSig
Assert-That (-not $badSnap.SignatureOk -and $badSnap.Error) "签名不符时应判为不可用并给出原因，实际 Error=$($badSnap.Error)"
$shortSnap = ConvertFrom-HwInfoSensorBuffer -Buffer (New-Object byte[] 12)
Assert-That (-not $shortSnap.SignatureOk -and $shortSnap.Error) "缓冲区不足 48 字节时应判为不可用"
$nullSnap = ConvertFrom-HwInfoSensorBuffer -Buffer $null
Assert-That (-not $nullSnap.SignatureOk) "空缓冲区应判为不可用"
$thermalHwNone = Get-GpuThermalSample -Provider "hwinfo" -HwInfoSession $null
Assert-That (-not $thermalHwNone.Available -and $thermalHwNone.Note) "没有 HWiNFO 会话时应判为不可用并说明原因"

# 端到端：自己发布一块同名共享内存（Local\ 命名空间，不需要 HWiNFO，也不需要 Global\ 权限），
# 让采样器真的走一遍"打开映射 → 每轮读取 → 写进 CSV"，把 OpenExisting/View/字节序都覆盖掉。
$mmfName = "Local\hwinfo-selftest-" + [guid]::NewGuid().ToString("N")
$mmfImage = New-HwInfoTestImage -ReadingElement 460 -SensorElement 392 -ValueOffset 284
$mmf = $null
$mmfView = $null
$selftestDir = Join-Path ([IO.Path]::GetTempPath()) ("gpu-selftest-" + [guid]::NewGuid().ToString("N"))
try {
    $mmf = [System.IO.MemoryMappedFiles.MemoryMappedFile]::CreateNew($mmfName, $mmfImage.Length)
    $mmfView = $mmf.CreateViewAccessor(0, $mmfImage.Length)
    $mmfView.WriteArray(0, $mmfImage, 0, $mmfImage.Length)
    $mmfView.Flush()
    New-Item -ItemType Directory -Path $selftestDir -Force | Out-Null
    # -ProcessName 指向不存在的进程：跳过 Get-Counter 那 2 秒查询，让这个用例只检验温度链路。
    & $sampler -DurationSeconds 4 -IntervalSeconds 1 -OutputDirectory $selftestDir -ThermalSource "hwinfo" -HwInfoSharedMemoryName $mmfName -ProcessName "hwinfo-selftest-nope" | Out-Null
    $csv = Get-ChildItem -LiteralPath $selftestDir -Filter "gpu-samples-*.csv" | Select-Object -First 1
    $json = Get-ChildItem -LiteralPath $selftestDir -Filter "gpu-summary-*.json" | Select-Object -First 1
    Assert-That ($null -ne $csv) "合成共享内存应能驱动采样器写出 CSV"
    $rows = @(Import-Csv -LiteralPath $csv.FullName)
    Assert-That ($rows.Count -ge 1) "至少应写出 1 行，实际 $($rows.Count)"
    Assert-That ($rows[0].ThermalHotspotC -eq 71.5) "Hot Spot 列应读到 71.5，实际 $($rows[0].ThermalHotspotC)"
    Assert-That ($rows[0].ThermalEdgeC -eq 55) "Edge 列应读到 55，实际 $($rows[0].ThermalEdgeC)"
    Assert-That ($rows[0].CpuPowerW -eq 88.2) "CPU 功耗列应读到 88.2，实际 $($rows[0].CpuPowerW)"
    Assert-That ($rows[0].GpuPowerW -eq 96.3) "GPU 功耗列应读到 96.3，实际 $($rows[0].GpuPowerW)"
    Assert-That ($rows[0].ThermalC -eq 71.5) "主温度应优先取 Hot Spot，实际 $($rows[0].ThermalC)"
    Assert-That ($rows[0].ThermalSource -eq "hwinfo:hotspot_c") "来源应写 hwinfo:hotspot_c，实际 $($rows[0].ThermalSource)"
    $summary = Get-Content -LiteralPath $json.FullName -Raw | ConvertFrom-Json
    Assert-That ($summary.hwInfo.available) "汇总应标记 HWiNFO 共享内存可用"
    Assert-That ($summary.hwInfo.elementSize -eq 460) "汇总应记录头部给的元素长度 460，实际 $($summary.hwInfo.elementSize)"
    Assert-That ($summary.thermal.hotspotC.Max -eq 71.5) "汇总里的 Hot Spot 峰值应为 71.5，实际 $($summary.thermal.hotspotC.Max)"
} finally {
    if ($mmf -and $mmfView) { $mmfView.Dispose() }
    if ($mmf) { $mmf.Dispose() }
    if (Test-Path -LiteralPath $selftestDir) { Remove-Item -LiteralPath $selftestDir -Recurse -Force -ErrorAction SilentlyContinue }
}

# --- 5.5 跟随进程自动停（V3.29.114）：纯判定 + 一次真跟随 ---------------------
. ([scriptblock]::Create((Get-FunctionText $sampler "Get-FollowVerdict")))
$vOff = Get-FollowVerdict -Armed $false -Followed $false -Seen $false -LoopSeconds 10
Assert-That (-not $vOff.Stop -and $vOff.Reason -eq "not-armed") "没开跟随时不该停，实际 $($vOff.Reason)"
$vRun = Get-FollowVerdict -Armed $true -Followed $true -Seen $true -LoopSeconds 10 -DurationSeconds 60
Assert-That (-not $vRun.Stop -and $vRun.Reason -eq "running") "进程在跑且没到上限时应继续，实际 $($vRun.Reason)"
$vCeil = Get-FollowVerdict -Armed $true -Followed $true -Seen $true -LoopSeconds 60 -DurationSeconds 60
Assert-That ($vCeil.Stop -and $vCeil.Reason -eq "duration-limit") "一直在跑时上限仍是硬停，实际 $($vCeil.Reason)"
$vWait = Get-FollowVerdict -Armed $true -Followed $false -Seen $false -LoopSeconds 5 -DurationSeconds 60
Assert-That (-not $vWait.Stop -and $vWait.Reason -eq "waiting") "进程还没出现时先等，不提前收工，实际 $($vWait.Reason)"
$vNever = Get-FollowVerdict -Armed $true -Followed $false -Seen $false -LoopSeconds 60 -DurationSeconds 60
Assert-That ($vNever.Stop -and $vNever.Reason -eq "never-seen") "等到上限仍没出现，记 never-seen，实际 $($vNever.Reason)"
$vGrace = Get-FollowVerdict -Armed $true -Followed $false -Seen $true -ExitedSeconds 1 -GraceSeconds 2 -LoopSeconds 20 -DurationSeconds 60
Assert-That (-not $vGrace.Stop -and $vGrace.Reason -eq "exited-grace") "退出后仍在宽限内，继续采，实际 $($vGrace.Reason)"
$vEdge = Get-FollowVerdict -Armed $true -Followed $false -Seen $true -ExitedSeconds 2 -GraceSeconds 2 -LoopSeconds 20 -DurationSeconds 60
Assert-That (-not $vEdge.Stop) "正好等于宽限值时不该停（要多采到超过为止）"
$vDone = Get-FollowVerdict -Armed $true -Followed $false -Seen $true -ExitedSeconds 3 -GraceSeconds 2 -LoopSeconds 20 -DurationSeconds 60
Assert-That ($vDone.Stop -and $vDone.Reason -eq "process-exited") "超过宽限后按进程退出来停，实际 $($vDone.Reason)"

# 真跟随：起一个约 3 秒的 cmd，上限给 60 秒，采样必须在进程退出后自己停（宽限 1 秒）。
$followDir = Join-Path ([IO.Path]::GetTempPath()) ("gpu-follow-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $followDir -Force | Out-Null
try {
    $victim = Start-Process -FilePath "cmd.exe" -ArgumentList "/c", "ping -n 4 127.0.0.1 >nul" -PassThru -WindowStyle Hidden
    $followWatch = [Diagnostics.Stopwatch]::StartNew()
    # 必须起子进程：当前会话里点源过采样器的函数（还可能有别的桩），同进程跑会串味。
    & pwsh -NoProfile -File $sampler -DurationSeconds 60 -IntervalSeconds 1 -FollowProcessId $victim.Id `
        -FollowGraceSeconds 1 -OutputDirectory $followDir -NoThermal -ProcessName "" 2>&1 | Out-Null
    $followWatch.Stop()
    $followJson = Get-ChildItem -LiteralPath $followDir -Filter "gpu-summary-*.json" | Select-Object -First 1
    $followSummary = if ($followJson) { Get-Content -LiteralPath $followJson.FullName -Raw | ConvertFrom-Json } else { $null }
    Assert-That ($null -ne $followSummary -and $followSummary.follow.armed) "跟随模式应在汇总里标 armed=true"
    Assert-That ($null -ne $followSummary -and $followSummary.follow.stopReason -eq "process-exited") "进程退出后应记 process-exited，实际 $(if ($followSummary) { $followSummary.follow.stopReason } else { '没有汇总' })"
    Assert-That ($followWatch.Elapsed.TotalSeconds -lt 30) "必须早于 60 秒上限停下，实际 $([math]::Round($followWatch.Elapsed.TotalSeconds,1)) 秒"
} finally {
    if (Test-Path -LiteralPath $followDir) { Remove-Item -LiteralPath $followDir -Recurse -Force -ErrorAction SilentlyContinue }
}

# 停止文件（V3.29.116）：宿主写哨兵就收尾。这是队列唯一能拿到 summary 的途径——强杀不写 summary。
$stopDir = Join-Path ([IO.Path]::GetTempPath()) ("gpu-stopfile-" + [guid]::NewGuid().ToString("N"))
$stopProc = $null
New-Item -ItemType Directory -Path $stopDir -Force | Out-Null
try {
    $stopFile = Join-Path $stopDir "sampler.stop"
    $stopProc = Start-Process -FilePath "pwsh" -PassThru -WindowStyle Hidden -ArgumentList @(
        "-NoProfile", "-File", $sampler, "-DurationSeconds", "60", "-IntervalSeconds", "1",
        "-OutputDirectory", $stopDir, "-StopFilePath", $stopFile, "-NoThermal")
    Start-Sleep -Seconds 3
    Set-Content -LiteralPath $stopFile -Value "test" -NoNewline
    $stopExited = $stopProc.WaitForExit(20000)
    Assert-That ($stopExited) "写停止文件后采样器应在 20 秒内自己退出（单拍上界约 4 秒）"
    $stopJson = Get-ChildItem -LiteralPath $stopDir -Filter "gpu-summary-*.json" | Select-Object -First 1
    $stopSummary = if ($stopJson) { Get-Content -LiteralPath $stopJson.FullName -Raw | ConvertFrom-Json } else { $null }
    Assert-That ($null -ne $stopSummary) "优雅停止也必须写出汇总 JSON（被强杀的进程才只留 CSV）"
    Assert-That ($null -ne $stopSummary -and $stopSummary.follow.stopReason -eq "stop-file") `
        "汇总里的停止原因应为 stop-file，实际 $(if ($stopSummary) { $stopSummary.follow.stopReason } else { '没有汇总' })"
} finally {
    if ($stopProc -and -not $stopProc.HasExited) { try { $stopProc.Kill($true) } catch { } }
    if (Test-Path -LiteralPath $stopDir) { Remove-Item -LiteralPath $stopDir -Recurse -Force -ErrorAction SilentlyContinue }
}

# --- 6. 真实采样（可选） ---------------------------------------------------------
$liveSkipped = $false
if ($SkipLive) { $liveSkipped = $true }
else {
    $sets = @(Get-Counter -ListSet "GPU Engine" -ErrorAction SilentlyContinue)
    if ($sets.Count -eq 0) { $liveSkipped = $true }
    else {
        $outDir = Join-Path ([IO.Path]::GetTempPath()) ("gpu-live-" + [guid]::NewGuid().ToString("N"))
        try {
            & $sampler -DurationSeconds 6 -IntervalSeconds 1 -OutputDirectory $outDir -NoThermal `
                -EngineScope all -SessionId "test-session" | Out-Null
            $csv = Get-ChildItem -LiteralPath $outDir -Filter "gpu-samples-*.csv" | Select-Object -First 1
            $json = Get-ChildItem -LiteralPath $outDir -Filter "gpu-summary-*.json" | Select-Object -First 1
            Assert-That ($null -ne $csv) "真实采样应写出 CSV"
            Assert-That ($null -ne $json) "真实采样应写出汇总 JSON"
            $rows = @(Import-Csv -LiteralPath $csv.FullName)
            Assert-That ($rows.Count -ge 2) "6 秒采样至少应有 2 行，实际 $($rows.Count)"
            $header = (Get-Content -LiteralPath $csv.FullName -TotalCount 1)
            Assert-That ($header -eq "Timestamp,ProcessMatched,Engine3D,EngineVideo,EngineVideoDecode,EngineVideoEncode,EngineCopy,EngineOther,EngineTotal,GpuMemDedicatedMB,ThermalC,ThermalSource,SampleSeconds,ThermalHotspotC,ThermalEdgeC,CpuPowerW,GpuPowerW") "CSV 表头应保持稳定列序（新列只允许追加在末尾）"
            $summary = Get-Content -LiteralPath $json.FullName -Raw | ConvertFrom-Json
            Assert-That ($null -ne $summary.engines) "汇总里应有 engines 段"
            Assert-That ($summary.sampleCount -eq $rows.Count) "汇总的 sampleCount 要与 CSV 行数一致"
            Assert-That ($rows[0].ProcessMatched -eq 1) "不带 -ProcessName 时每行都应标记进程已匹配"
            Assert-That ($null -ne $summary.gpuMemoryMb) "汇总里应有显存统计段"
            Assert-That ($summary.engineScope -eq "all") "汇总应记录引擎统计范围 all，实际 $($summary.engineScope)"
            Assert-That ($summary.sessionId -eq "test-session") "汇总应带回会话 ID，实际 $($summary.sessionId)"
            Assert-That ($summary.engineStatisticsOverRows -eq "active" -or $summary.engineStatisticsOverRows -eq "all") "汇总应声明引擎统计口径，实际 $($summary.engineStatisticsOverRows)"
            Assert-That ($summary.deviceStatisticsOverRows -eq "all") "设备统计口径应固定为 all，实际 $($summary.deviceStatisticsOverRows)"
            Assert-That ($summary.follow.engineScope -eq "all") "follow 段也应记录引擎统计范围"
        } finally {
            if (Test-Path -LiteralPath $outDir) { Remove-Item -LiteralPath $outDir -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
}

$tail = if ($liveSkipped) { "真实采样跳过（本机没有 GPU Engine 计数器或显式 -SkipLive）" } else { "真实采样已跑一次" }
Write-Host "GPU 采样测试通过：实例名解析（3D/解码/编码/Copy/下划线写法/非引擎行）、按引擎类型跨实例求和、未知名与 AMD 通用 video 引擎都保留、pid 过滤、显存取最大值、均值/P95/峰值、温度探针字段回退、停止文件收尾写汇总、HWiNFO 共享内存解析（头部给出的元素长度 392/460 与旧版 316/320、值区偏移自洽推导、℃ 单位、签名校验、合成映射端到端）；$tail。（$passed 项断言）" -ForegroundColor Green




