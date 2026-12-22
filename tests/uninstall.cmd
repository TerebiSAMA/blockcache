@echo off
rem ===========================================================================
rem  uninstall.cmd - stop and remove the blockcache service
rem  MUST run elevated.
rem ===========================================================================
setlocal
sc.exe stop blockcache
sc.exe delete blockcache
echo.
echo [ok] service removed. Driver file left at %SystemDrive%\bc\blockcache.sys
echo      (delete it manually if you want)
exit /b 0