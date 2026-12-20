#Requires -Version 7.0
# 三个引擎共用的纯函数与队列小工具。
#
# 用点源（dot-source）而不是 Import-Module 装载：Test-QueueCancelled / Register-QueueTemp 要读引擎自己的
# $script:QueueActive、$QueueResultPath、$CancelFilePath，模块会把函数关进自己的会话状态，
# 点源才会顺着调用方的作用域找到这些变量。
#
# 这里的实现是唯一一份，引擎里不再留副本；AST 抽取型测试也从这里取函数。
# 边界（V3.29.41 写清，别把这句话当"全仓只有一处起了子进程"）：视频编码主路径
# （Compress-Video.ps1 的 ffmpeg 调用）自己构造 ProcessStartInfo 并用 ArgumentList 传参，
# 不走这里的 Invoke-CapturedNative——它要边跑边读进度、留超时与看门狗，塞进捕获封装反而绕。
# 那条路径的转义正确性由 Test-NativeArgQuoting 与"参数逐字相等"的结构断言盯着。
# 改任何函数都要重跑 Test-Engine-PathLogic、Test-Hdr-And-Hardware、Test-Thumbnail、
# Test-Queue-Machine-Interface 与 Test-Regression。

# 公共库 内部职责模块（V3.29.125 Phase 1）：函数实现按职责拆到 lib\common\*.ps1，由入口脚本在顶层点源。
# 外部 CLI / 参数 / 输出 / 清单 / 事件与拆分前保持一致；故障排查时按职责去对应模块找实现。
$commonModuleDir = Join-Path $PSScriptRoot "common"
if (-not (Test-Path -LiteralPath $commonModuleDir -PathType Container)) { throw "缺少模块目录：$commonModuleDir" }
foreach ($commonModuleFile in @(Get-ChildItem -LiteralPath $commonModuleDir -Filter "*.ps1" -File | Sort-Object Name)) {
    . $commonModuleFile.FullName
}

# 清单"同一次压制"的判据字段（V3.29.59，ARCHITECTURE §4.5 冲突规则）。
# 只放"同一次压制必然相等、不同次压制必然有差"的字段：产物字节数、源字节数/指纹、编码参数散列、
# 模式与预设。刻意不含 completedAt / jobId / kitVersion —— 它们一变就整份不同，会把
# "同一份清单的两个副本"误判成矛盾。字段在只在一份里出现时跳过比对（旧版清单缺字段很常见）。
$script:ManifestSignatureFields = @(
    'outputBytes', 'sourceBytes', 'sourceSha256', 'sourceLastWriteUtcTicks', 'fingerprintMode',
    'encoderParamHash', 'profile', 'encoder', 'crf', 'preset', 'targetFormat', 'quality',
    'outputWidth', 'outputHeight', 'outputDurationSeconds'
)

# ---------------------------------------------------------------------------
# 清单事务（V3.29.121）：发布前把旧清单挪进备份区，发布成功再清、失败按"旧产物是否还在"恢复。
# ---------------------------------------------------------------------------
# 为什么不是"发布前直接删旧清单"：删掉之后如果发布（含回退、回滚）失败，旧产物往往还完整留在原地，
# 但它对应的清单已经没了——下次续跑会把这份产物当成"无来源清单的文件"，只能人工处理，按指纹复用
# 直接失效。反过来也不能"发布失败就恢复"：目标位置可能已经被别的实例/程序换成了新文件，把旧清单
# 放回去等于用它给一份陌生产物背书。所以判据只有一个——目标里还是不是发布前那个文件（大小 + 修改时间）。
$script:ManifestBackupSuffix = '.fbe-mbak-'

