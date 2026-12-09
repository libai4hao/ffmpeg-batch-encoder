#Requires -Version 7.0
# TEST-COUNT: 11
# Repair-ResumeManifest.ps1 的写盘回归（不依赖 ffmpeg / libvips）：
#   1) 补写时除新增指纹字段外，其它字段（含带 .0000000 小数秒的 ISO 时间）必须原样保留——
#      ConvertFrom-Json(7.5+ 默认转 DateTime) + ConvertTo-Json 会丢掉小数秒，等于擅自改了清单内容。
#   2) 清单没记录产物大小（output.length 缺失 → -1）时必须跳过，不能按"大小未知"就认定产物没变而补写。
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$repairScript = Join-Path $PSScriptRoot "Repair-ResumeManifest.ps1"
if (-not (Test-Path -LiteralPath $repairScript -PathType Leaf)) { throw "找不到 $repairScript" }
$pwshExe = (Get-Process -Id $PID).Path
$WorkDirectory = Join-Path $env:TEMP ("ffmpeg-batch-repair-roundtrip-" + (Get-Date -Format "yyyyMMdd-HHmmss-fff"))
New-Item -ItemType Directory -Force -Path $WorkDirectory | Out-Null

$failures = New-Object System.Collections.Generic.List[string]
function Check([string]$Name, [bool]$Ok, [string]$Detail) {
    $tag = if ($Ok) { "PASS" } else { "FAIL" }
    Write-Host ("{0,-6}{1,-46}{2}" -f $tag, $Name, $Detail)
    if (-not $Ok) { $failures.Add("$Name（$Detail）") }
}
function Invoke-Repair([string]$Dir) {
    $out = & $pwshExe -NoProfile -ExecutionPolicy Bypass -File $repairScript -Path $Dir 2>&1 | Out-String
    return [pscustomobject]@{ Text = $out; ExitCode = $LASTEXITCODE }
}

try {
    $isoSecond = "2026-01-02T03:04:05.0000000Z"
    $srcTicks = [datetime]::new(2026, 1, 2, 3, 4, 5, [System.DateTimeKind]::Utc).Ticks

    # ---------- 用例 1：正常补写，必须保留无关字段 ----------
    $d1 = Join-Path $WorkDirectory "case-adopt"
    New-Item -ItemType Directory -Force -Path $d1 | Out-Null
    $src = Join-Path $d1 "source.bin"
    [IO.File]::WriteAllBytes($src, (New-Object byte[] 1024))
    (Get-Item -LiteralPath $src).LastWriteTimeUtc = [datetime]::new(2026, 1, 2, 3, 4, 5, [System.DateTimeKind]::Utc)
    $out1 = Join-Path $d1 "out.bin"
    [IO.File]::WriteAllBytes($out1, (New-Object byte[] 2048))
    $manifest1 = "$out1.image-batch.json"
    $m1 = [ordered]@{
        schemaVersion   = 1
        policySignature = "sig-abc"
        completedAt     = $isoSecond
        source          = [ordered]@{ fullPath = $src; length = 1024; lastWriteTimeUtc = $isoSecond }
        output          = [ordered]@{ length = 2048 }
        customExtra     = "keep-me"
    }
    [IO.File]::WriteAllText($manifest1, ($m1 | ConvertTo-Json -Depth 8), (New-Object Text.UTF8Encoding($false)))

    $r1 = Invoke-Repair $d1
    $after1 = [IO.File]::ReadAllText($manifest1)
    Check "用例1 ADOPTED" ($r1.Text -match '\[ADOPTED\]') ("exit=" + $r1.ExitCode)
    Check "用例1 写入 lastWriteUtcTicks" ($after1 -match ('"lastWriteUtcTicks":\s*' + $srcTicks)) ("ticks=$srcTicks")
    Check "用例1 source.lastWriteTimeUtc 小数秒未被吞" ($after1 -match '"lastWriteTimeUtc":\s*"2026-01-02T03:04:05\.0000000Z"') "期望保留 .0000000Z"
    Check "用例1 completedAt 原样保留" ($after1 -match '"completedAt":\s*"2026-01-02T03:04:05\.0000000Z"') "期望保留 .0000000Z"
    Check "用例1 customExtra 原样保留" ($after1 -match '"customExtra":\s*"keep-me"') "期望 keep-me"

    # ---------- 用例 2：产物大小未知，必须跳过且不改清单 ----------
    $d2 = Join-Path $WorkDirectory "case-unknown-size"
    New-Item -ItemType Directory -Force -Path $d2 | Out-Null
    $src2 = Join-Path $d2 "source.bin"
    [IO.File]::WriteAllBytes($src2, (New-Object byte[] 512))
    (Get-Item -LiteralPath $src2).LastWriteTimeUtc = [datetime]::new(2026, 1, 2, 3, 4, 5, [System.DateTimeKind]::Utc)
    $out2 = Join-Path $d2 "out.bin"
    [IO.File]::WriteAllBytes($out2, (New-Object byte[] 1024))
    $manifest2 = "$out2.image-batch.json"
    $m2 = [ordered]@{
        schemaVersion   = 1
        policySignature = "sig-abc"
        source          = [ordered]@{ fullPath = $src2; length = 512; lastWriteTimeUtc = $isoSecond }
        output          = [ordered]@{}      # 故意不写 length
    }
    $m2Text = ($m2 | ConvertTo-Json -Depth 8)
    [IO.File]::WriteAllText($manifest2, $m2Text, (New-Object Text.UTF8Encoding($false)))
    $before2 = [IO.File]::ReadAllText($manifest2)

    $r2 = Invoke-Repair $d2
    $after2 = [IO.File]::ReadAllText($manifest2)
    Check "用例2 SKIP_OUTPUT_SIZE_UNKNOWN" ($r2.Text -match '\[SKIP_OUTPUT_SIZE_UNKNOWN\]') ("exit=" + $r2.ExitCode)
    Check "用例2 清单未改" ($after2 -ceq $before2) ("len " + $before2.Length + " -> " + $after2.Length)

    # ---------- 用例 3：集中清单（V3.29.14 起的 <产物名>-<路径哈希>.ffmpeg-batch.json） ----------
    # 这种清单的名字拼不出产物路径，工具必须按"源目录 + 产物绝对路径哈希"定位（V3.29.16），
    # 否则队列在源文件旁模式产出的清单它会全部判成 SKIP_OUTPUT_MISSING。
    function Get-PathKey([string]$FilePath) {
        $full = [IO.Path]::GetFullPath($FilePath).ToLowerInvariant()
        $sha = [Security.Cryptography.SHA256]::Create()
        try {
            return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($full)))).Replace("-", "").Substring(0, 16)
        } finally {
            $sha.Dispose()
        }
    }

    $d3 = Join-Path $WorkDirectory "case-central"
    $srcDir3 = Join-Path $d3 "media"
    $manDir3 = Join-Path $d3 "manifests"
    New-Item -ItemType Directory -Force -Path $srcDir3, $manDir3 | Out-Null
    $src3 = Join-Path $srcDir3 "clip.mp4"
    [IO.File]::WriteAllBytes($src3, (New-Object byte[] 4096))
    (Get-Item -LiteralPath $src3).LastWriteTimeUtc = [datetime]::new(2026, 1, 2, 3, 4, 5, [System.DateTimeKind]::Utc)
    $out3 = Join-Path $srcDir3 "clip.hevc.mp4"
    [IO.File]::WriteAllBytes($out3, (New-Object byte[] 2048))
    $m3 = [ordered]@{
        kitVersion              = "3.8"
        source                  = $src3
        sourceBytes             = 4096
        sourceLastWriteUtcTicks = (Get-Item -LiteralPath $src3).LastWriteTimeUtc.Ticks
        sourceSha256            = ""
        fingerprintMode         = "metadata"
        outputBytes             = 2048
    }
    $manifest3 = Join-Path $manDir3 ("clip.hevc.mp4-" + (Get-PathKey $out3) + ".ffmpeg-batch.json")
    [IO.File]::WriteAllText($manifest3, ($m3 | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding($false)))
    $r3 = Invoke-Repair $manDir3
    $after3 = [IO.File]::ReadAllText($manifest3)
    Check "用例3 集中清单能定位产物并补写" (($r3.Text -match '\[ADOPTED\]') -and ($after3 -match '"sourceSha256":\s*"[0-9A-F]{64}"')) ("exit=" + $r3.ExitCode)

    # 哈希对不上就必须报"找不到"，不能退回按文件名猜（猜错就会给别人的产物补指纹）。
    $m3b = [ordered]@{
        kitVersion              = "3.8"
        source                  = $src3
        sourceBytes             = 4096
        sourceLastWriteUtcTicks = (Get-Item -LiteralPath $src3).LastWriteTimeUtc.Ticks
        sourceSha256            = ""
        fingerprintMode         = "metadata"
        outputBytes             = 2048
    }
    $manDir3b = Join-Path $d3 "manifests-b"
    New-Item -ItemType Directory -Force -Path $manDir3b | Out-Null
    $manifest3b = Join-Path $manDir3b "clip.hevc.mp4-0000000000000000.ffmpeg-batch.json"
    [IO.File]::WriteAllText($manifest3b, ($m3b | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding($false)))
    $r3b = Invoke-Repair $manDir3b
    Check "用例3b 哈希不符判 SKIP_OUTPUT_NOT_FOUND" ($r3b.Text -match '\[SKIP_OUTPUT_NOT_FOUND\]') ("exit=" + $r3b.ExitCode)    # ---------- 用例 4：崩溃残留的孤儿临时文件在下一次修复时被收走，活文件不动 ----------
    $d4 = Join-Path $WorkDirectory "case-temp-sweep"
    New-Item -ItemType Directory -Force -Path $d4 | Out-Null
    $src4 = Join-Path $d4 "source.bin"
    [IO.File]::WriteAllBytes($src4, (New-Object byte[] 1024))
    $out4 = Join-Path $d4 "out.bin"
    [IO.File]::WriteAllBytes($out4, (New-Object byte[] 2048))
    $manifest4 = Join-Path $d4 "out.bin.image-batch.json"
    $m4 = [ordered]@{
        kitVersion              = "3.8"
        source                  = $src4
        sourceBytes             = 1024
        sourceLastWriteUtcTicks = (Get-Item -LiteralPath $src4).LastWriteTimeUtc.Ticks
        sourceSha256            = ""
        outputBytes             = 2048
    }
    [IO.File]::WriteAllText($manifest4, ($m4 | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding($false)))
    $staleTemp = "$manifest4.deadbeef.partial"
    [IO.File]::WriteAllText($staleTemp, "{}", (New-Object Text.UTF8Encoding($false)))
    (Get-Item -LiteralPath $staleTemp).LastWriteTimeUtc = [datetime]::UtcNow.AddHours(-3)
    $freshTemp = "$manifest4.cafebabe.partial"
    [IO.File]::WriteAllText($freshTemp, "{}", (New-Object Text.UTF8Encoding($false)))
    $r4 = Invoke-Repair $d4
    Check "用例4 孤儿 .partial 被清理" (-not (Test-Path -LiteralPath $staleTemp)) ("exit=" + $r4.ExitCode)
    Check "用例4 一小时内的 .partial 不动" (Test-Path -LiteralPath $freshTemp) ("exit=" + $r4.ExitCode)

} finally {
    if ($failures.Count -gt 0) {
        Write-Host ""
        Write-Host ("补写工具回归：{0} 项失败" -f $failures.Count) -ForegroundColor Red
        foreach ($f in $failures) { Write-Host ("  - " + $f) -ForegroundColor Red }
        Write-Host "工作目录已保留：$WorkDirectory"
    } else {
        Write-Host ""
        Write-Host "补写工具回归：全部通过"
        Remove-Item -LiteralPath $WorkDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if ($failures.Count -gt 0) { exit 1 }
exit 0
