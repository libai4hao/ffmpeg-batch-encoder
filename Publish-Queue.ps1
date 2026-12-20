#Requires -Version 7.0
<#
.SYNOPSIS
    打包并发布 fbe-queue 前端：文档契约 → dotnet publish → 组装安装目录 → 冒烟自检 → 可选 zip。

.DESCRIPTION
    这个脚本是队列前端唯一的"发布"入口，把散在文档里的手工步骤固定成一条命令：

      1. 校验仓库（三个引擎 + 公共库 + csproj + VERSION.txt）；
      2. 跑 Test-Docs-Consistency.ps1（默认，-SkipTests 可跳过）；
      3. dotnet publish 到仓库内的临时目录 .tmp-publish/；
      4. 组装发布目录：exe + 依赖 + modes.json + fbe-queue.cmd + fbe-queue-add.cmd（发送到用）+ publish-info.txt；
         -Bundle 时再把三引擎、公共库、profiles.json、image-profiles.json、VERSION.txt 装进 engine\
         （V3.29.61，ARCHITECTURE §4.8：解压到别的机器就能跑，不用再带仓库）；
      5. 用发布出来的 exe 跑一遍核心自检，项数从 SelfTest.CoreCheckCount 读（不写死），确认这份产物真的能跑；
      6. 拷到 -Destination，再对装好的那份跑一次自检，并写 fbe-repo.txt 指回引擎仓库（-Zip 时另出一个压缩包）。

    为什么不直接把 exe 拷进仓库：引擎脚本同目录时自动找到仓库根，但有些执行环境会给
    "跑在仓库目录里的程序"套写入限制，媒体目录全被拒；装到仓库外 + fbe-repo.txt 是文档
    里的推荐装法，这个脚本默认就按那个形状产出。

    fbe-repo.txt 是本机专属的指针，只在本地安装目录里生成，不进仓库也不进 zip：
    压缩包给别人用时用 FBE_REPO 或 --repo 指回仓库。

.PARAMETER Destination
    安装目录。默认是仓库同级的 fbe-queue-dist/。已存在且非空时必须加 -Force。

.PARAMETER Runtime
    目标 RID，默认 win-x64。

.PARAMETER SelfContained
    把 .NET 运行时一起打进去（体积大、目标机不用装运行时）。默认框架依赖，需要 .NET 10 运行时。

.PARAMETER SkipTests
    跳过文档契约与核心自检。只建议在排错时用：发布产物没跑过自检，就不算验证过。

.PARAMETER Zip
    额外产出 <安装目录名>-<版本>-<RID>.zip（不含 fbe-repo.txt）。

.PARAMETER Bundle
    把引擎一起打进 <安装目录>\engine（V3.29.61，ARCHITECTURE §4.8）：三个 `Compress-*.ps1`、
    `lib\Fbe.Common.ps1`、`profiles.json`、`image-profiles.json`、`VERSION.txt`。
    带 -Bundle 时**不写** fbe-repo.txt（那份是本机指针，会把解压到别处的包拽回开发仓库），
    并在 publish-info.txt 里给每个随包文件记一行 SHA-256。目标机仍要自备 PowerShell 7 与 FFmpeg。

.PARAMETER Force
    覆盖已有安装：同名文件替换，不删除不认识的文件（例如队列状态目录 .fbe-queue/）。

.PARAMETER RepoRoot
    引擎仓库根目录，写进 fbe-repo.txt 并传给冒烟自检。默认脚本所在目录。

.EXAMPLE
    .\Publish-Queue.ps1 -Destination 'D:\Tools\fbe'

.EXAMPLE
    .\Publish-Queue.ps1 -Destination 'D:\Tools\fbe' -Force -Zip

.EXAMPLE
    .\Publish-Queue.ps1 -Destination D:\Tools\fbe -Bundle -Zip
#>
[CmdletBinding()]
param(
    [string]$Destination,
    [ValidateSet('win-x64', 'win-arm64')]
    [string]$Runtime = 'win-x64',
    [switch]$SelfContained,
    [switch]$SkipTests,
    [switch]$Zip,
    [switch]$Bundle,
    [switch]$Force,
    [string]$RepoRoot
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = if ($RepoRoot) { [System.IO.Path]::GetFullPath($RepoRoot) } else { $PSScriptRoot }
if (-not $Destination) { $Destination = Join-Path (Split-Path -Parent $repo) 'fbe-queue-dist' }
$Destination = [System.IO.Path]::GetFullPath($Destination)

function Write-Step([string]$Text) { Write-Host "==> $Text" -ForegroundColor Cyan }
function Assert-Path([string]$Path, [string]$What) {
    if (-not (Test-Path -LiteralPath $Path)) { throw "缺少 $What：$Path" }
}

# ----------------------------------------------
# 1. 仓库与工具链
# ----------------------------------------------
Write-Step "校验仓库：$repo"
Assert-Path (Join-Path $repo 'Compress-Video.ps1') '视频引擎'
Assert-Path (Join-Path $repo 'lib\Fbe.Common.ps1') '公共库'
Assert-Path (Join-Path $repo 'queue\src\Fbe.Tui\Fbe.Tui.csproj') '队列工程'
Assert-Path (Join-Path $repo 'queue\modes.json') '模式数据'
Assert-Path (Join-Path $repo 'VERSION.txt') 'VERSION.txt'

$versionText = Get-Content -LiteralPath (Join-Path $repo 'VERSION.txt') -Raw
$versionMatch = [regex]::Match($versionText, '(?m)^Package version:\s*([0-9]+\.[0-9]+\.[0-9]+)')
if (-not $versionMatch.Success) { throw 'VERSION.txt 里找不到 Package version' }
$version = $versionMatch.Groups[1].Value

# 自检项数的唯一出处是 SelfTest.cs：写死一个数字后，下一条断言就会让发布门禁假失败
# （v3.29.6 的目的正是消除这类不一致）。
$selfTestSource = Get-Content -LiteralPath (Join-Path $repo 'queue\src\Fbe.Tui\SelfTest.cs') -Raw
$coreCountMatch = [regex]::Match($selfTestSource, 'public\s+const\s+int\s+CoreCheckCount\s*=\s*(\d+)')
if (-not $coreCountMatch.Success) { throw '在 queue\src\Fbe.Tui\SelfTest.cs 里找不到 CoreCheckCount' }
$coreCheckCount = [int]$coreCountMatch.Groups[1].Value
$engineCountMatch = [regex]::Match($selfTestSource, 'public\s+const\s+int\s+EngineCheckCount\s*=\s*(\d+)')
if (-not $engineCountMatch.Success) { throw '在 queue\src\Fbe.Tui\SelfTest.cs 里找不到 EngineCheckCount' }
$engineCheckCount = [int]$engineCountMatch.Groups[1].Value

function Assert-SelfTestLog {
    # 只认退出码不够：门禁要的是"FAIL 为 0，且每一项都有交代（PASS 或 SKIP）"，
    # 而项数来自 SelfTest.cs，不来自这份脚本里的字面量。
    # V3.29.31：SKIP 不是通过（CI 的零 SKIP 口径由 --strict-skip 负责），但"本机判不了"也不该
    # 被当成"产物坏了"——以前 PASS 必须等于声明项数，任何一项降级成 SKIP 就让发布失败
    # （例如删除探针在刚写完就删时被外部句柄挡住）。现在把 SKIP 的项与原因单独打出来，
    # 允许 PASS + SKIP = 声明项数，但 FAIL 仍然必须为 0。
    param([object[]]$Log, [int]$ExitCode, [string]$What, [int]$Expected = 0)
    if ($Expected -le 0) { $Expected = $coreCheckCount }
    $lines = @($Log | ForEach-Object { [string]$_ })
    $text = ($lines -join "`n")
    $summary = [regex]::Match($text, 'PASS\s+(\d+)\s*/\s*FAIL\s+(\d+)(?:\s*/\s*SKIP\s+(\d+))?')
    if (-not $summary.Success) { throw "$What：自检输出里没有 PASS/FAIL 汇总（exit $ExitCode）" }
    $pass = [int]$summary.Groups[1].Value
    $fail = [int]$summary.Groups[2].Value
    $skip = if ($summary.Groups[3].Success) { [int]$summary.Groups[3].Value } else { 0 }
    Write-Host ("    PASS {0} / FAIL {1} / SKIP {2}（声明 {3} 项）" -f $pass, $fail, $skip, $Expected)
    foreach ($line in @($lines | Where-Object { $_ -match '^\s*\[SKIP\]' })) {
        Write-Host ("    " + $line.TrimStart()) -ForegroundColor Yellow
    }
    if ($ExitCode -ne 0 -or $fail -ne 0 -or ($pass + $skip) -ne $Expected) {
        throw ("$What：PASS {0} / FAIL {1} / SKIP {2}（exit {3}），而 SelfTest 声明 {4} 项" -f $pass, $fail, $skip, $ExitCode, $Expected)
    }
}

$dotnet = Get-Command dotnet -ErrorAction SilentlyContinue
if (-not $dotnet) { throw '找不到 dotnet，需要 .NET SDK 10' }
$sdkVersion = (& dotnet --version).Trim()
if (-not $sdkVersion.StartsWith('10.')) { throw "需要 .NET SDK 10，当前 $sdkVersion" }

$commit = 'unknown'
if (Test-Path -LiteralPath (Join-Path $repo '.git')) {
    try { $commit = (& git -C $repo rev-parse --short HEAD 2>$null).Trim() } catch { $commit = 'unknown' }
}

Write-Host ("    VERSION {0} · 提交 {1} · SDK {2} · RID {3} · {4}" -f $version, $commit, $sdkVersion, $Runtime,
    $(if ($SelfContained) { 'self-contained' } else { '框架依赖' }))

# ----------------------------------------------
# 2. 目标目录
# ----------------------------------------------
$destinationInsideRepo = $Destination.StartsWith($repo + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)
if ($destinationInsideRepo) {
    Write-Warning "安装目录在仓库内（$Destination）：bin/ 之外的构建产物可能被 git 看到，建议装到仓库外。"
}
if (Test-Path -LiteralPath $Destination) {
    $existing = @(Get-ChildItem -LiteralPath $Destination -Force)
    if ($existing.Count -gt 0 -and -not $Force) {
        throw "目标目录非空：$Destination`n确认要覆盖就在同一条命令里加 -Force（同名文件替换，不删除不认识的文件，例如 .fbe-queue 状态目录）。"
    }
    if ($Force) {
        Write-Step "覆盖已有安装：$Destination（同名项替换，其它文件保留）"
    }
} else {
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
}

# ----------------------------------------------
# 3. 文档契约（发布门禁）
# ----------------------------------------------
if (-not $SkipTests) {
    Write-Step '文档契约：Test-Docs-Consistency.ps1'
    & pwsh -NoProfile -File (Join-Path $repo 'Test-Docs-Consistency.ps1')
    if ($LASTEXITCODE -ne 0) { throw "文档一致性检验未通过（exit $LASTEXITCODE），先修文档再发布" }
} else {
    Write-Warning '已跳过文档契约（-SkipTests）'
}

# ----------------------------------------------
# 4. dotnet publish 到临时目录
# ----------------------------------------------
$staging = Join-Path $repo '.tmp-publish'
if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
New-Item -ItemType Directory -Path $staging -Force | Out-Null

Write-Step "dotnet publish → $staging"
$publishArgs = @(
    'publish', (Join-Path $repo 'queue\src\Fbe.Tui\Fbe.Tui.csproj'),
    '-c', 'Release',
    '-r', $Runtime,
    '-o', $staging,
    '--nologo'
)
if ($SelfContained) { $publishArgs += '--self-contained' } else { $publishArgs += '--no-self-contained' }
& dotnet @publishArgs
if ($LASTEXITCODE -ne 0) { throw "dotnet publish 失败（exit $LASTEXITCODE）" }

$exeName = 'fbe-queue.exe'
Assert-Path (Join-Path $staging $exeName) '发布出来的 fbe-queue.exe'
if (-not (Test-Path -LiteralPath (Join-Path $staging 'modes.json'))) {
    Copy-Item -LiteralPath (Join-Path $repo 'queue\modes.json') -Destination $staging
}

# ----------------------------------------------
# 5. 组装：启动器 + 发布信息
# ----------------------------------------------
# 启动器保持纯 ASCII：cmd 的注释行按控制台代码页解码，写中文在 GBK 控制台里会变乱码。
$launcher = @'
@echo off
rem fbe-queue launcher: runs the exe next to this file, passes all arguments, keeps the exit code.
setlocal
"%~dp0fbe-queue.exe" %*
exit /b %ERRORLEVEL%
'@
Set-Content -LiteralPath (Join-Path $staging 'fbe-queue.cmd') -Value $launcher -Encoding ascii

# "发送到"菜单的薄包装（V3.29.57）：仓库根就是唯一一份，纯 ASCII，直接拷进发布目录。
Copy-Item -LiteralPath (Join-Path $repo 'fbe-queue-add.cmd') -Destination (Join-Path $staging 'fbe-queue-add.cmd')

# 引擎随包（V3.29.61，ARCHITECTURE §4.8）：解压到别的机器就能跑，不用再带仓库。
# 路径形状必须与仓库一致（lib\ 子目录），引擎靠相对位置点源公共库；少一份都不是合法仓库，
# Program.IsRepoRoot 也会因此认不出来。
$bundleHashes = [ordered]@{}
if ($Bundle) {
    $engineDir = Join-Path $staging 'engine'
    New-Item -ItemType Directory -Path (Join-Path $engineDir 'lib') -Force | Out-Null
    $bundleFiles = @(
        'Compress-Video.ps1',
        'Compress-Audio.ps1',
        'Compress-Image.ps1',
        # V3.29.119：GPU 利用率观察/看门狗和队列采样都要 dot-source 它；漏了它便携版一开
        # -GpuUtilObserve 就在引擎入口抛错（队列采样则退化成 script-missing）。
        'Measure-Gpu-Counters.ps1',
        'lib\Fbe.Common.ps1',
        'profiles.json',
        'image-profiles.json',
        'VERSION.txt'
    )
    # V3.29.124：视频引擎内部职责模块（lib\video\*.ps1）由 Compress-Video.ps1 点源加载，随包必须一起带上。
    # V3.29.125 Phase 1：图片/音频/GPU 计数器/公共库同样拆成 lib\<area>\*.ps1，随包一起带上。
    foreach ($moduleArea in @('video', 'image', 'audio', 'gpu', 'common')) {
        $moduleDir = Join-Path $repo (Join-Path 'lib' $moduleArea)
        if (-not (Test-Path -LiteralPath $moduleDir -PathType Container)) { throw "职责模块目录缺失：lib\$moduleArea（-Bundle 要求仓库里存在）" }
        $areaModules = @(Get-ChildItem -LiteralPath $moduleDir -Filter '*.ps1' -File | Sort-Object Name)
        if ($areaModules.Count -eq 0) { throw "职责模块目录为空：lib\$moduleArea（-Bundle 要求仓库里存在模块）" }
        $bundleFiles += @($areaModules | ForEach-Object { 'lib' + '\' + $moduleArea + '\' + $_.Name })
    }
    foreach ($relative in $bundleFiles) {
        $source = Join-Path $repo $relative
        if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "随包文件缺失：$relative（-Bundle 要求仓库里存在）" }
        $target = Join-Path $engineDir $relative
        $parent = Split-Path -Parent $target
        if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        Copy-Item -LiteralPath $source -Destination $target -Force
        $bundleHashes[$relative] = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    # 随包引擎的自检要读这两个：profile 表在仓库根，缺了视频/图片会退回内置默认值而不报错——
    # 那种"能跑但清单对不上"的包最难查，所以在打包阶段就要求它们在。
    Write-Host ("    随包引擎：{0} 个文件 → {1}" -f $bundleFiles.Count, $engineDir)
}

$info = @(
    "package: fbe-queue"
    "version: $version"
    "runtime: $Runtime"
    "self-contained: $($SelfContained.IsPresent.ToString().ToLowerInvariant())"
    "bundle: $($Bundle.IsPresent.ToString().ToLowerInvariant())"
    "built-utc: $([DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ'))"
    "engine-repo: $repo"
    "git-commit: $commit"
)
# 随包文件的哈希进 publish-info.txt：解压之后先比一遍就能知道是不是同一个包，
# 也方便回答"这台机器上的引擎被谁改过"。
foreach ($relative in $bundleHashes.Keys) {
    $info += ("sha256 {0} = {1}" -f ($relative -replace '\\', '/'), $bundleHashes[$relative])
}
$info = $info -join "`n"
Set-Content -LiteralPath (Join-Path $staging 'publish-info.txt') -Value $info -Encoding utf8NoBOM

# 冒烟自检用 --repo 显式指回仓库；fbe-repo.txt 只在最终安装目录里写，临时目录里没有这份指针，
# 所以 -Zip 出来的压缩包不会带上本机路径（换机器用 FBE_REPO / --repo）。

# ----------------------------------------------
# 6. 冒烟自检（跑的是将要发布的那份 exe）
# ----------------------------------------------
if (-not $SkipTests) {
    Write-Step "冒烟自检：发布产物 selftest（核心 $coreCheckCount 项）"
    $stagingExe = Join-Path $staging $exeName
    $log = & $stagingExe selftest --repo $repo 2>&1
    $exit = $LASTEXITCODE
    $tail = @($log | Select-Object -Last 4)
    $tail | ForEach-Object { Write-Host "    $_" }
    Assert-SelfTestLog -Log $log -ExitCode $exit -What '发布产物自检失败'
} else {
    Write-Warning '已跳过冒烟自检（-SkipTests）'
}

# ----------------------------------------------
# 7. 可选压缩包（不含本机指针）
# ----------------------------------------------
if ($Zip) {
    $zipPath = Join-Path (Split-Path -Parent $Destination) ("fbe-queue-{0}-{1}.zip" -f $version, $Runtime)
    if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
    Write-Step "压缩包 → $zipPath"
    Compress-Archive -Path (Join-Path $staging '*') -DestinationPath $zipPath -CompressionLevel Optimal
}

# ----------------------------------------------
# 8. 落地
# ----------------------------------------------
Write-Step "安装到 $Destination"
# 逐文件"先拷到 <目标>.fbe-new，再 File.Move 覆盖"：直接 Copy-Item -Force 覆盖一个正在运行的
# exe 会写到一半失败，留下新旧混合的安装；这样每个文件要么是旧的完整版本，要么是新的完整版本。
foreach ($file in @(Get-ChildItem -LiteralPath $staging -Recurse -File -Force)) {
    $relative = $file.FullName.Substring($staging.Length + 1)
    $target = Join-Path $Destination $relative
    $targetDir = Split-Path -Parent $target
    if (-not (Test-Path -LiteralPath $targetDir)) { New-Item -ItemType Directory -Path $targetDir -Force | Out-Null }
    $incoming = "$target.fbe-new"
    Copy-Item -LiteralPath $file.FullName -Destination $incoming -Force
    try {
        [System.IO.File]::Move($incoming, $target, $true)
    } catch {
        Remove-Item -LiteralPath $incoming -Force -ErrorAction SilentlyContinue
        throw ("安装失败：{0}（{1}）。如果 fbe-queue 正在运行，先关掉它再发布。" -f $relative, $_.Exception.Message)
    }
}
# 指针按最终安装目录写一次（冒烟自检用的是 --repo，不依赖这份文件）
# -Bundle 时不写：这份指针是本机专属的，写进随包安装目录会把"解压到别的机器"的包
# 拽回开发仓库的引擎；目标目录里若有上一次非随包安装留下的旧指针，也要清掉——
# 解析顺序里 fbe-repo.txt 在 <exe>\engine 之前，留着它就等于让随包引擎永远不生效。
if ($Bundle) {
    $stalePointer = Join-Path $Destination 'fbe-repo.txt'
    if (Test-Path -LiteralPath $stalePointer) {
        Remove-Item -LiteralPath $stalePointer -Force
        Write-Host '    已清掉目标目录里上一版留下的 fbe-repo.txt（随包安装以 engine\ 为准）'
    }
} else {
    Set-Content -LiteralPath (Join-Path $Destination 'fbe-repo.txt') -Value $repo -Encoding utf8NoBOM
}

# 装好的那份要自己跑得起来：临时目录能跑不等于目标目录能跑（权限、杀软、被旧进程占用都会不一样）。
if (-not $SkipTests) {
    Write-Step '安装后自检：目标目录里的那份 selftest'
    $installedExe = Join-Path $Destination $exeName
    $installedLog = & $installedExe selftest 2>&1
    $installedExit = $LASTEXITCODE
    @($installedLog | Select-Object -Last 4) | ForEach-Object { Write-Host "    $_" }
    Assert-SelfTestLog -Log $installedLog -ExitCode $installedExit -What '安装后自检失败'

    # 随包安装要证明"真的能端到端跑"：这里刻意不传 --repo，让它按 §4.8 的顺序自己找到 engine\。
    # 目标机没有 FFmpeg / libvips 时这两项本来就跑不了（引擎自己会 SKIP），所以先探工具；
    # 有工具却不通过就是包坏了，必须红。
    if ($Bundle) {
        $tools = @()
        if (-not (Get-Command ffmpeg -ErrorAction SilentlyContinue)) { $tools += 'ffmpeg' }
        if (-not (Get-Command vips.exe -ErrorAction SilentlyContinue)) { $tools += 'vips.exe' }
        if ($tools.Count -gt 0) {
            Write-Warning ("已跳过随包引擎自检：本机没有 {0}（目标机自备即可；要在这里验证就装上再发布）" -f ($tools -join ' / '))
        } else {
            Write-Step "随包引擎自检：目标目录里的 selftest --engines（$engineCheckCount 项）"
            $engineLog = & $installedExe selftest --engines 2>&1
            $engineExit = $LASTEXITCODE
            @($engineLog | Select-Object -Last 4) | ForEach-Object { Write-Host "    $_" }
            Assert-SelfTestLog -Log $engineLog -ExitCode $engineExit -What '随包引擎自检失败' -Expected $engineCheckCount
        }
    }
} else {
    Write-Warning '已跳过安装后自检（-SkipTests）'
}

Remove-Item -LiteralPath $staging -Recurse -Force

Write-Host ''
Write-Host ("发布完成：fbe-queue {0}（{1}，{2}）" -f $version, $Runtime, $(if ($SelfContained) { 'self-contained' } else { '框架依赖' })) -ForegroundColor Green
Write-Host ("  安装目录：{0}" -f $Destination)
Write-Host ("  可执行：  {0}" -f (Join-Path $Destination $exeName))
if ($Bundle) {
    Write-Host ("  引擎：    {0}（随包，{1} 个文件，哈希见 publish-info.txt）" -f (Join-Path $Destination 'engine'), $bundleHashes.Count)
} else {
    Write-Host ("  引擎仓库：{0}（写在 fbe-repo.txt）" -f $repo)
}
Write-Host ''
Write-Host '下一步：'
Write-Host ("  1) 验证：& '{0}' selftest" -f (Join-Path $Destination $exeName))
if ($Bundle) {
    Write-Host ("     连引擎一起：& '{0}' selftest --engines" -f (Join-Path $Destination $exeName))
    Write-Host ('     解压到别的机器：整个安装目录（或 zip）拷过去即可，不用带仓库；目标机只需 PowerShell 7 + FFmpeg')
} else {
    Write-Host ('     引擎在仓库里，目标机要能访问 -RepoRoot 指向的目录（或自己改 fbe-repo.txt）')
}
Write-Host ('  2) 想直接敲 fbe-queue：把安装目录加进 PATH（或用目录里的 fbe-queue.cmd）')
Write-Host ('  3) 右键"发送到"入队：把 fbe-queue-add.cmd 的快捷方式放进 shell:sendto（Win+R 输入 shell:sendto）')
Write-Host ('  4) 目标机没有 .NET 10 运行时：加 -SelfContained 重新打包')
