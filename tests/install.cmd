@echo off
rem ===========================================================================
rem  install.cmd - one-shot elevated setup (self-elevating)
rem
rem  1. creates the L2 cache file  H:\bcache.bin  (32 GiB, via prep-l2.ps1)
rem  2. trusts build\blockcache-test.cer
rem  3. enables test signing            (bcdedit /set testsigning on)
rem  4. stages build\blockcache.sys to  %SystemDrive%\bc\blockcache.sys
rem  5. creates the "blockcache" kernel service (demand start)
rem
rem  You will get a UAC prompt.  A REBOOT is required afterwards.
rem
rem  Then run:   tests\verify.cmd
rem ===========================================================================
setlocal
set ROOT=%~dp0..

net session >nul 2>&1
if errorlevel 1 (
    echo requesting elevation...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b 0
)

echo === [1/2] creating L2 cache file ===
powershell -NoProfile -ExecutionPolicy Bypass -File "%ROOT%\tests\prep-l2.ps1"
if errorlevel 1 (
    echo [error] prep-l2.ps1 failed - aborting before touching the system
    exit /b 1
)

echo.
echo === [2/2] running tests\setup-admin.ps1 ===
powershell -NoProfile -ExecutionPolicy Bypass -File "%ROOT%\tests\setup-admin.ps1" -Root "%ROOT%"
exit /b %errorlevel%