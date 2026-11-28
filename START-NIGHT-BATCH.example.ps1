#Requires -Version 7.0
# 复制本文件为 START-NIGHT-BATCH.ps1，并替换下面三个目录。
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
& (Join-Path $root "Run-NightBatch.ps1") `
  -LiveInput "D:\Videos\Live" `
  -MovieInput "D:\Videos\Movies" `
  -MmdInput "D:\Videos\MMD" `
  -OutputRoot "D:\Encoded" `
  -Recursive
