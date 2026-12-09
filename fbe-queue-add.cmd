@echo off
rem V3.29.57 (ARCHITECTURE 4.4): Send To wrapper for the queue.
rem Put a shortcut to this file in shell:sendto, then right-click files -> Send to -> queue.
rem ASCII only: cmd decodes rem/echo lines with the console code page (GBK console would garble CJK).
setlocal

set "EXE=%~dp0fbe-queue.exe"
if not exist "%EXE%" set "EXE=%~dp0queue\src\Fbe.Tui\bin\Release\net10.0\fbe-queue.exe"
if not exist "%EXE%" (
  echo fbe-queue.exe not found: keep this script next to fbe-queue.exe.
  exit /b 2
)

rem No arguments: print usage instead of starting a TUI that waits for input.
if "%~1"=="" (
  echo Usage: send files or folders to this shortcut, or run fbe-queue-add.cmd ^<path...^>
  exit /b 2
)

"%EXE%" add %*
exit /b %ERRORLEVEL%
