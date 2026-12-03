@echo off
rem ============================================================================
rem  rescue-admin.cmd  --  Emergency recovery, ELEVATED
rem  Pure ASCII (lesson: non-ASCII breaks RunAs / codepage handling).
rem
rem  V3.1 / B01: check and apply are SEPARATED, and both default to CHECK.
rem    rescue-admin.cmd            -> elevated, -CheckOnly  (changes NOTHING)
rem    rescue-admin.cmd check      -> same as above
rem    rescue-admin.cmd run        -> elevated, -Yes       (really modifies)
rem
rem  Why separate: an elevated window can disable the Meta adapter and reset
rem  adapter DNS. That should never happen because somebody double-clicked an
rem  icon to "take a look". Looking and changing are different button presses.
rem
rem  Note: because the elevated window is started through UAC (a new process),
rem  THIS launcher cannot read the exit code of rescue.ps1. We say so instead of
rem  pretending we know it.
rem
rem  Exit codes of this launcher: 0 started, 1 nothing started / cancelled,
rem  3 PowerShell 7 not found.
rem ============================================================================
setlocal
set "HERE=%~dp0"

set "MODE=CHECK"
if /i "%~1"=="check"    set "MODE=CHECK"
if /i "%~1"=="only"     set "MODE=CHECK"
if /i "%~1"=="readonly" set "MODE=CHECK"
if /i "%~1"=="run"      set "MODE=RUN"
if /i "%~1"=="apply"    set "MODE=RUN"
if /i "%~1"=="fix"      set "MODE=RUN"
if /i "%~1"=="help"     goto HELP
if /i "%~1"=="/?"       goto HELP
if /i "%~1"=="-h"       goto HELP

set "PS="
for %%P in (pwsh.exe) do if not defined PS if exist "%%~$PATH:P" set "PS=%%~$PATH:P"
if not defined PS if exist "%ProgramFiles%\PowerShell\7\pwsh.exe" set "PS=%ProgramFiles%\PowerShell\7\pwsh.exe"
if not defined PS if exist "%LOCALAPPDATA%\Microsoft\WindowsApps\pwsh.exe" set "PS=%LOCALAPPDATA%\Microsoft\WindowsApps\pwsh.exe"

if not defined PS (
  echo.
  echo  [FAIL] PowerShell 7 ^(pwsh.exe^) was not found.
  echo.
  echo  rescue.ps1 needs PowerShell 7. 5.1 will NOT work and is not attempted.
  echo  Without PowerShell 7, use netfix.cmd instead ^(pure batch^).
  echo.
  echo  Nothing was changed.
  echo.
  pause
  endlocal
  exit /b 3
)

set "ARGMODE=-CheckOnly"
set "TITLE=Emergency recovery - ELEVATED CHECK ONLY (no changes)"
if "%MODE%"=="RUN" (
  set "ARGMODE=-Yes"
  set "TITLE=Emergency recovery - ELEVATED APPLY (may change settings)"
)

echo.
echo  Requesting administrator rights...
echo  Mode: %MODE%   (%ARGMODE%)
echo.
echo  If you cancel the UAC prompt, nothing happens - that is a success, not a bug.
echo.

powershell -NoProfile -ExecutionPolicy Bypass -Command "$p = Start-Process -FilePath '%PS%' -Verb RunAs -PassThru -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-NoExit','-File','%HERE%rescue.ps1','%ARGMODE%'); if (-not $p) { exit 1 }"
set "RC=%ERRORLEVEL%"
if not "%RC%"=="0" (
  echo.
  echo  [FAIL] The elevated window was not started ^(UAC cancelled or blocked^).
  echo  Nothing was changed.
  echo.
  pause
  endlocal
  exit /b 1
)

echo  Elevated window started. It runs in its own window:
echo    - ^(%ARGMODE%^)
echo  This launcher cannot read that window's exit code - read its output there.
echo.
endlocal
exit /b 0

:HELP
echo.
echo  rescue-admin.cmd -- elevated emergency recovery
echo.
echo    rescue-admin.cmd            elevated CHECK ONLY (default, changes nothing)
echo    rescue-admin.cmd check      same as above
echo    rescue-admin.cmd run        elevated APPLY (disables Meta adapter / resets
echo                                poisoned adapter DNS, only when needed)
echo    rescue-admin.cmd help       this text
echo.
echo  Without admin rights use rescue.cmd (default is also CHECK ONLY).
echo  No PowerShell 7? Use netfix.cmd.
echo.
endlocal
exit /b 0
