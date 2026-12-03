@echo off
rem ============================================================================
rem  netfix.cmd  --  minimal offline rescue entry  (netmode V3)
rem ============================================================================
rem  Why this file exists:
rem    rescue.ps1 is the advanced tool, but it needs PowerShell 7, and it is
rem    big. When the network is broken you want the smallest possible thing
rem    that still works. This is that thing.
rem
rem  Hard requirements (all satisfied on purpose):
rem    - no PowerShell, no GUI, no Clash API, no state file, no third party
rem    - no internet needed to inspect anything
rem    - only Windows built-in commands: reg, netsh, ipconfig, route, where
rem    - pure ASCII, so it cannot be broken by code page changes
rem
rem  What it will NEVER do:
rem    - it never disables any network adapter (including Meta)
rem    - it never changes any adapter DNS server
rem    - it never touches adapters or settings it does not understand
rem  Those two operations are the ones that turned a small problem into a
rem  dead machine before. They are documented in [3] so YOU can run them
rem  yourself, on purpose, with your own eyes on the output.
rem
rem  Usage:
rem    netfix.cmd            interactive menu
rem    netfix.cmd check      inspect only, change nothing
rem    netfix.cmd fix        the three safe actions
rem    netfix.cmd manual     print the hand-recovery steps
rem ============================================================================

setlocal EnableExtensions
set "RC=0"

if /i "%~1"=="check"  goto CHECK
if /i "%~1"=="fix"    goto FIX
if /i "%~1"=="manual" goto MANUAL

:MENU
cls
echo.
echo ============================================================
echo   netfix - minimal offline rescue        (netmode V3)
echo ============================================================
echo.
echo   [1]  Check only      - show current state, change nothing
echo   [2]  Safe fix        - three low-risk actions (see the note inside)
echo   [3]  Manual steps    - print the hand-recovery commands
echo   [0]  Exit
echo.
set "CH="
set /p "CH=Choose: "
if not defined CH goto END
if "%CH%"=="1" goto CHECK
if "%CH%"=="2" goto FIX
if "%CH%"=="3" goto MANUAL
if "%CH%"=="0" goto END
goto MENU

rem ---------------------------------------------------------------- check ----
:CHECK
echo.
echo ==== [1] Adapters ====
netsh interface show interface
echo.
echo -- Tunnels and VPN adapters (full list, nothing is touched) --
netsh interface ipv4 show interfaces
echo.
echo ==== [2] System proxy (HKCU, per-user) ====
reg query "HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings" /v ProxyEnable 2>nul
reg query "HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings" /v ProxyServer 2>nul
reg query "HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings" /v ProxyOverride 2>nul
echo   ProxyEnable 0x0 = proxy off, 0x1 = proxy on
echo.
echo ==== [3] WinHTTP proxy (machine wide, different from the above) ====
netsh winhttp show proxy
echo.
echo ==== [4] DNS per adapter, and where it came from ====
netsh interface ipv4 show dnsservers
echo.
echo ==== [5] Default routes ====
route print -4 | findstr /C:"0.0.0.0"
echo.
echo   A route through an adapter named Meta or a 198.18.0.0/16 address
echo   means Clash TUN is in play. If the core is not running, that route
echo   goes nowhere and the whole machine loses DNS. See [3].
echo.
echo ==== [6] DHCP assigned address (is the link even up) ====
ipconfig /all | findstr /C:"IPv4" /C:"Default Gateway" /C:"DNS Servers" /C:"Media State"
echo.
echo ==== [7] HTTP probe (uses curl.exe shipped with Windows 10 1803+) ====
where curl.exe >nul 2>&1
if errorlevel 1 (
  echo   [skip] curl.exe not found - cannot probe HTTP
) else (
  curl.exe -s -o NUL -w "   msftconnecttest : HTTP %%{http_code}\n" --max-time 6 --noproxy "*" http://www.msftconnecttest.com/connecttest.txt
  curl.exe -s -o NUL -w "   cloudflare trace: HTTP %%{http_code}\n" --max-time 6 --noproxy "*" https://www.cloudflare.com/cdn-cgi/trace
)
echo.
echo  Interpretation:
echo    204 probe returns 000  = this one request failed. It does NOT prove
echo                             the campus portal dropped you. Check the
echo                             lines above before concluding anything.
echo    DNS resolves to 198.18.x = Clash fake-IP. Only valid while the Clash
echo                             core is actually running and owns the TUN.
echo.
echo [DONE] Check finished. Nothing was changed.
if not ""=="%~1" goto END
pause
goto MENU


rem ------------------------------------------------------------------ fix ----
:FIX
cls
echo.
echo  ==== Safe fix (three actions only) ====
echo.
echo  Before this runs: close netmode / the GUI / any old guard window,
echo  and make sure no other tool is changing the network right now.
echo  This script does not coordinate with them.
echo.
echo  [1/3] Turning the current-user system proxy OFF ...
reg add "HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings" /v ProxyEnable /t REG_DWORD /d 0 /f >nul 2>&1
if errorlevel 1 (
  echo        [FAIL] could not write ProxyEnable
  set "RC=1"
) else (
  echo        [OK]   ProxyEnable = 0  (ProxyServer value kept, not deleted)
)
echo.
echo  [2/3] Flushing the DNS resolver cache ...
ipconfig /flushdns >nul 2>&1
if errorlevel 1 (
  echo        [SKIP] ipconfig /flushdns needs administrator on this machine.
  echo               Right click this file -^> "Run as administrator".
  set "RC=1"
) else (
  echo        [OK]   DNS cache flushed
)
echo.
echo  [3/3] Resetting the WinHTTP proxy ...
netsh winhttp reset proxy >nul 2>&1
if errorlevel 1 (
  echo        [SKIP] needs administrator. Right click this file and
  echo               "Run as administrator", then choose [2] again.
  set "RC=1"
) else (
  echo        [OK]   WinHTTP proxy reset to direct access
)
echo.
echo  ---- verify (read back what actually changed) ----
reg query "HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings" /v ProxyEnable 2>nul
netsh winhttp show proxy
echo.
if "%RC%"=="0" (
  echo [DONE] Partly done: every step above reported OK.
) else (
  echo [PARTIAL] Finished, but at least one step was skipped or failed.
  echo          Internet may still be broken. Run [3] Manual steps.
  echo          This is not a "success" result.
)
echo        Nothing outside the three actions above was changed.
echo        If it is still broken, run [3] Manual steps.
if not ""=="%~1" goto END
pause
goto MENU


rem --------------------------------------------------------------- manual ----
:MANUAL
cls
echo.
echo ============================================================
echo   Manual steps - the sequence that actually worked before
echo ============================================================
echo.
echo  Run these by hand, one at a time, and look at the result of each.
echo  Do NOT run them all blindly in one block.
echo.
echo  -- Step 1. Turn the per-user system proxy off --
echo     reg add "HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings" /v ProxyEnable /t REG_DWORD /d 0 /f
echo     (This is what [2] does. Doing it by hand lets you see if it took.)
echo.
echo  -- Step 2. Reset WinHTTP proxy (needs an admin prompt) --
echo     netsh winhttp reset proxy
echo.
echo  -- Step 3. Disable the Meta adapter, if it exists and is Up --
echo     Open "Network Connections":  Win+R  then  ncpa.cpl
echo     Right click the adapter named "Meta"  -^>  Disable
echo     (Do this ONLY for the adapter literally named Meta / "Meta Tunnel".
echo      Never disable Ethernet, Wi-Fi, WireGuard, Tailscale, or anything
echo      else. Those are yours; Meta is the one this project manages.)
echo.
echo  -- Step 4. Flush the resolver cache --
echo     ipconfig /flushdns
echo.
echo  -- Step 5. Verify, in this order --
echo     nslookup www.baidu.com      should give a normal public address,
echo                                 NOT 198.18.x.x
echo     curl -s -o NUL -w "%%{http_code}" --noproxy "*" http://www.msftconnecttest.com/connecttest.txt
echo                                 should print 200
echo.
echo  Why 198.18.0.2 is dangerous:
echo     That address is Clash fake-IP. It only answers while the Clash core
echo     is running and owns the TUN adapter. If the adapter keeps that DNS
echo     but the core is gone, every name lookup dies - and turning Clash off
echo     does not help, because the DNS still points at a dead address.
echo     That is why this tool never writes a fixed DNS address anywhere,
echo     and why step 3 + step 4 must both be done.
echo.
echo  If the campus portal is the actual problem:
echo     Open a browser, go to any http site (not https). Most portals
echo     redirect you to their login page. If you get no redirect, you
echo     cannot tell from here - say "cause unknown" instead of guessing.
echo.
if not ""=="%~1" goto END
pause
goto MENU


:END
echo.
echo [EXIT] netfix finished, exit code %RC%
endlocal & exit /b %RC%
