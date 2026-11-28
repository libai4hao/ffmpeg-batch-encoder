# 日志与进度使用速查

## 运行进度

正常运行：

```powershell
.\Compress-Video.ps1 -InputPath "D:\Videos" -OutputPath "D:\Encoded" -Profile live -Recursive
```

交互进度包含：批次总进度、文件序号、当前文件进度、FFmpeg 编码 FPS、speed、bitrate、out_time、ETA。计划任务建议加 `-NoProgress`。

## 日志位置

- `batch-*.log`：人类可读主日志
- `events-*.jsonl`：结构化事件与 30 秒进度快照
- `report-*.csv`：每文件结果检查点
- `summary-*.json`：批次总览
- `ffmpeg-*\*.ffmpeg.log`：每文件 FFmpeg stderr

## 搜索示例

```powershell
.\Search-Logs.ps1 -Root "D:\Encoded" -FailuresOnly -RecordType Report
.\Search-Logs.ps1 -Root "D:\Encoded" -Status SUCCESS -Profile mmd
.\Search-Logs.ps1 -Root "D:\Encoded" -Keyword "unsupported" -IncludeFFmpegLogs
.\Search-Logs.ps1 -Root "D:\Encoded" -Source "scene_03" -ExportCsv "D:\Temp\scene03.csv"
```

## 检索常用参数

```powershell
# 逐文件失败结果，不显示 event 阶段事件的重复记录
.\Search-Logs.ps1 -Root "D:\Encoded" -FailuresOnly -RecordType Report

# 调试事件中的 30 秒进度快照
.\Search-Logs.ps1 -Root "D:\Encoded" -Keyword "编码进度" -Level DEBUG -RecordType Event

# 搜索某个源文件的所有类型记录，并导出 CSV
.\Search-Logs.ps1 -Root "D:\Encoded" -Source "sample_01" -Last 0 -ExportCsv "D:\Temp\sample_01-log-search.csv"
```

`-Last 0` 表示不限制返回条数。普通检索读取批量压制和 Benchmark 的 JSONL、CSV、文本日志；`-Since` / `-Until` 对 CSV 逐文件完成时间筛选。`-IncludeFFmpegLogs` 才扫描每个 FFmpeg stderr 文件，避免普通搜索被底层诊断信息淹没。

## 恢复边界

任务按文件为单位继续：已发布并通过验证的 MP4 会被跳过，未完成的当前文件会从头重新压制，不支持从某个帧位置继续 x265 编码。源文件始终保留。


## 代码审查补充

- 批次 ETA 使用已完成文件的累计处理耗时做粗估，第一项样本未完成前显示 `--:--:--`；批次百分比按文件数而非素材时长加权。
- `-VerifyExistingDecode` 可选地对符合 sidecar 的旧输出执行完整解码复核。
- `-ExitWithCode` 让单个主脚本向计划任务返回真实退出码；嵌套批次由 `Run-NightBatch.ps1` 自己汇总。
