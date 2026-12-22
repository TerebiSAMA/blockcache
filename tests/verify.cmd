@echo off
rem ===========================================================================
rem  verify.cmd - M2 acceptance run (self-elevating)
rem
rem  Prints which binary is staged, starts the driver, runs the nine
rem  selftest checks and then 100 load/unload cycles.  If the driver
rem  refuses to load, dumps the System event log so the real NTSTATUS
rem  behind the SCM error code is visible.
rem
rem  Run this AFTER install.cmd and the reboot it asks for.
rem  You will get a UAC prompt (load-unload.ps1 needs it).
rem ===========================================================================
setlocal
set ROOT=%~dp0..

net session >nul 2>&1
if errorlevel 1 (
    echo requesting elevation...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b 0
)

echo === staged binary ===
if exist "%SystemDrive%\bc\blockcache.sys" (
    for %%F in ("%SystemDrive%\bc\blockcache.sys") do echo   C:\bc\blockcache.sys  %%~zF bytes  %%~tF
    certutil -hashfile "%SystemDrive%\bc\blockcache.sys" SHA256 | findstr /v "CertUtil hash"
) else (
    echo   [error] C:\bc\blockcache.sys missing - run install.cmd first
)
echo.

echo === starting driver ===
sc start blockcache
set RC0=%errorlevel%
if not "%RC0%"=="0" (
    echo.
    echo === System event log (last entries mentioning blockcache) ===
    wevtutil qe System /c:60 /rd:true /f:text 2>nul | findstr /i /c:"blockcache" /c:"487" /c:"invalid address"
    echo.
    echo === last 10 System errors/warnings ===
    wevtutil qe System /c:10 /rd:true /f:text 2>nul | findstr /i /c:"Level" /c:"Description" /c:"Source"
)
echo.

echo === selftest ===
powershell -NoProfile -ExecutionPolicy Bypass -File "%ROOT%\tests\selftest.ps1"
set RC1=%errorlevel%
echo.

echo === load/unload 100 cycles ===
powershell -NoProfile -ExecutionPolicy Bypass -File "%ROOT%\tests\load-unload.ps1" -Cycles 100
set RC2=%errorlevel%
echo.
echo start exit=%RC0%  selftest exit=%RC1%  load-unload exit=%RC2%
exit /b %RC2%