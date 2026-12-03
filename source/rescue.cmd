@echo off
rem ============================================================================
rem  rescue.cmd  --  Emergency direct-connection recovery (NO admin needed)
rem  Pure ASCII (lesson: non-ASCII breaks RunAs / codepage handling).
rem
rem  V3.1 / B01: DEFAULT IS READ-ONLY.
rem    rescue.cmd              -> rescue.ps1 -CheckOnly   (changes NOTHING)
rem    rescue.cmd check        -> same as above
rem    rescue.cmd run          -> rescue.ps1 -Yes         (really modifies)
rem    rescue.cmd list         -> list mock scenarios
rem    rescue.cmd sim <name>   -> mock run, touches no real system
rem    rescue.cmd help         -> this help
rem
rem  V3/A12: DOES NOT fall back to Windows PowerShell 5.1.
rem  rescue.ps1 requires PowerShell 7 (#requires -version 7), so a 5.1 fallback
rem  would crash with a confusing error while looking like a working entry point.
rem
rem  Exit codes: 0 ok, 1 unexpected error, 2 another task was changing the
rem  network (nothing was modified), 3 PowerShell 7 not found.
rem ============================================================================
setlocal
set "HERE=%~dp0"

rem ---- mode: CHECK unless the user explicitly asks for RUN ----
set "MODE=CHECK"
set "SIMNAME="
if /i "%~1"=="check"    set "MODE=CHECK"
if /i "%~1"=="only"     set "MODE=CHECK"
if /i "%~1"=="readonly" set "MODE=CHECK"
if /i "%~1"=="run"      set "MODE=RUN"
if /i "%~1"=="apply"    set "MODE=RUN"
if /i "%~1"=="fix"      set "MODE=RUN"
if /i "%~1"=="list"     set "MODE=LIST"
if /i "%~1"=="sim"      (set "MODE=SIM" & set "SIMNAME=%~2")
if /i "%~1"=="help"     set "MODE=HELP"
if /i "%~1"=="/?"       set "MODE=HELP"
if /i "%~1"=="-h"       set "MODE=HELP"

if "%MODE%"=="HELP" goto HELP

set "PS="
for %%P in (pwsh.exe) do if not defined PS if exist "%%~$PATH:P" set "PS=%%~$PATH:P"
if not defined PS if exist "%ProgramFiles%\PowerShell\7\pwsh.exe" set "PS=%ProgramFiles%\PowerShell\7\pwsh.exe"
if not defined PS if exist "%LOCALAPPDATA%\Microsoft\WindowsApps\pwsh.exe" set "PS=%LOCALAPPDATA%\Microsoft\WindowsApps\pwsh.exe"

if not defined PS (
  echo.
  echo  [FAIL] PowerShell 7 ^(pwsh.exe^) was not found.
  echo.
  echo  rescue.ps1 needs PowerShell 7. Windows PowerShell 5.1 will NOT work,
  echo  so this launcher does not pretend to try it.
  echo.
  echo  Options:
  echo    1^) Use netfix.cmd  -- a pure batch emergency tool, no PowerShell needed
  echo    2^) Install PowerShell 7:  winget install --id Microsoft.PowerShell
  echo.
  echo  Nothing was changed.
  echo.
  pause
  endlocal
  exit /b 3
)

if "%MODE%"=="CHECK" goto RUNCHECK
if "%MODE%"=="RUN"   goto RUNFIX
if "%MODE%"=="LIST"  goto RUNLIST
if "%MODE%"=="SIM"   goto RUNSIM
goto HELP

:RUNCHECK
title Emergency network recovery - CHECK ONLY (no changes)
echo.
echo  ==========================================================
echo   CHECK ONLY mode: nothing on this machine will be changed.
echo   To really apply the safe fixes:   rescue.cmd run
echo  ==========================================================
echo.
"%PS%" -NoProfile -ExecutionPolicy Bypass -NoExit -File "%HERE%rescue.ps1" -CheckOnly
set "RC=%ERRORLEVEL%"
goto REPORT

:RUNFIX
title Emergency network recovery - APPLY (may change settings)
echo.
echo  ==========================================================
echo   APPLY mode. These MAY be changed:
echo     - HKCU system proxy  (ProxyEnable -> 0)
echo     - WinHTTP proxy      (reset)
echo     - Meta tunnel adapter (disable)  [needs admin]
echo     - adapter DNS poisoned to 198.18.x (reset)  [needs admin]
echo   Physical adapters, other VPNs and static DNS are left alone.
echo  ==========================================================
echo.
"%PS%" -NoProfile -ExecutionPolicy Bypass -NoExit -File "%HERE%rescue.ps1" -Yes
set "RC=%ERRORLEVEL%"
goto REPORT

:RUNLIST
title Emergency network recovery - mock scenarios
"%PS%" -NoProfile -ExecutionPolicy Bypass -NoExit -File "%HERE%rescue.ps1" -ListSim
set "RC=%ERRORLEVEL%"
goto REPORT

:RUNSIM
title Emergency network recovery - MOCK (touches no real system)
if not defined SIMNAME (
  echo.
  echo  Usage: rescue.cmd sim ^<scenario^>     (rescue.cmd list shows them)
  echo.
  pause
  endlocal
  exit /b 1
)
"%PS%" -NoProfile -ExecutionPolicy Bypass -NoExit -File "%HERE%rescue.ps1" -Sim "%SIMNAME%"
set "RC=%ERRORLEVEL%"
goto REPORT

:REPORT
if not "%RC%"=="0" (
  echo.
  echo  rescue.ps1 exited with code %RC%
  echo    2 = another task was changing the network, nothing was modified
  echo    1 = unexpected error, read the output above
  echo.
  pause
)
endlocal
exit /b %RC%

:HELP
echo.
echo  rescue.cmd -- emergency direct-connection recovery
echo.
echo    rescue.cmd              CHECK ONLY (default, changes nothing)
echo    rescue.cmd check        same as above
echo    rescue.cmd run          really apply the safe fixes
echo    rescue.cmd list         list mock scenarios
echo    rescue.cmd sim ^<name^>   run a mock scenario (no real change)
echo    rescue.cmd help         this text
echo.
echo  Needs admin for adapter/DNS steps: use rescue-admin.cmd (also CHECK first).
echo  No PowerShell 7 at all? Use netfix.cmd instead.
echo.
endlocal
exit /b 0
