@echo off
rem ===========================================================================
rem  restage.cmd - copy the freshly built driver over C:\bc and re-run verify
rem
rem  The driver is start= demand, so after replacing the file you only
rem  need "sc start blockcache" - NO reboot required.
rem
rem  If blockcache still refuses to start, the minimal canary2 image (same
rem  toolchain, one forced relocation) is staged and started as bc_canary2 so
rem  the result separates "image layout problem" from "driver code problem"
rem  in a single run.
rem
rem  Self-elevating.  You will get one UAC prompt.
rem ===========================================================================
setlocal
set ROOT=%~dp0..

net session >nul 2>&1
if errorlevel 1 (
    echo requesting elevation...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b 0
)

echo === staging %ROOT%\build\blockcache.sys ===
if not exist "%ROOT%\build\blockcache.sys" (
    echo [error] build\blockcache.sys not found - run build.bat first
    exit /b 1
)
if not exist "%SystemDrive%\bc" mkdir "%SystemDrive%\bc"
copy /Y "%ROOT%\build\blockcache.sys" "%SystemDrive%\bc\blockcache.sys" >nul
if errorlevel 1 (
    echo [error] copy failed
    exit /b 1
)
for %%F in ("%SystemDrive%\bc\blockcache.sys") do echo   staged %%~zF bytes
echo.

sc stop blockcache >nul 2>&1
echo === sc start blockcache ===
sc start blockcache
echo start exit=%errorlevel%
echo.

if exist "%ROOT%\build\canary2.sys" (
    echo === fallback: staging canary2.sys as bc_canary2 ===
    copy /Y "%ROOT%\build\canary2.sys" "%SystemDrive%\bc\canary2.sys" >nul
    sc.exe create bc_canary2 type= kernel start= demand binPath= "%SystemDrive%\bc\canary2.sys" DisplayName= "BlockCache canary2" >nul 2>&1
    sc start bc_canary2
    echo canary2 exit=%errorlevel%
    echo.
)

"%ROOT%\tests\verify.cmd"
exit /b %errorlevel%