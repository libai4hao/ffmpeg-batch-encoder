#Requires -Version 7.0
# 音频引擎 内部模块：AudioProbe.ps1（V3.29.125 Phase 1，自 Compress-Audio.ps1 按职责拆出）。
# 由 Compress-Audio.ps1 在顶层点源加载（共享入口脚本作用域与 $script: 变量）；函数实现与拆分前一致，不单独执行。

function Get-AudioProbe {
    param([string]$Path)
    $probeLimit = $ProbeTimeoutSeconds
    $result = Invoke-AudioNative -FilePath $script:FFprobe -TimeoutSeconds $probeLimit -Stage 'probe' -Arguments @(
        '-v','error','-print_format','json','-show_streams','-show_format',$Path)
    if ($result.TimedOut) {
        return @{ Ok = $false; Reason = "ffprobe 探测超时（$probeLimit 秒）：源文件或所在磁盘/网络共享无响应，本文件未处理" }
    }
    $json = $result.Output
    $err = $result.Error
    if ($result.ExitCode -ne 0 -or -not $json.Trim()) {
        return @{ Ok = $false; Reason = "无法探测（ffprobe 退出码 $($result.ExitCode)）$(if ($err) { '：' + ($err -split "`n")[0] } else { '' })" }
    }
    $doc = $json | ConvertFrom-Json
    $streams = @($doc.streams)
    $audio = @($streams | Where-Object { $_.codec_type -eq 'audio' })
    if ($audio.Count -eq 0) {
        return @{ Ok = $false; Reason = '无音频流' }
    }
    $first = $audio[0]
    $hasPic = @($streams | Where-Object { $_.codec_type -eq 'video' -and $_.disposition -and $_.disposition.attached_pic -eq 1 }).Count -gt 0
    $bitDepth = 0
    foreach ($s in $audio) {
        if ($s.PSObject.Properties['bits_per_raw_sample'] -and $s.bits_per_raw_sample) { $bitDepth = [math]::Max($bitDepth, [int]$s.bits_per_raw_sample) }
        elseif ($s.PSObject.Properties['bits_per_sample'] -and $s.bits_per_sample) { $bitDepth = [math]::Max($bitDepth, [int]$s.bits_per_sample) }
    }
    return @{
        Ok = $true
        Codec = [string]$first.codec_name
        SampleRate = [string]$first.sample_rate
        Channels = [int]$first.channels
        BitDepth = $bitDepth
        DurationSeconds = [double]$doc.format.duration
        AudioTracks = $audio.Count
        HasAttachedPic = $hasPic
    }
}

