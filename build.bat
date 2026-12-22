@echo off
setlocal enabledelayedexpansion
rem ===========================================================================
rem  build.bat - build blockcache.sys with portable LLVM (clang-cl + lld-link)
rem  No Visual Studio, no admin required.
rem
rem  Usage:  build.bat            (build)
rem          build.bat clean      (remove outputs)
rem ===========================================================================

set ROOT=%~dp0
set WDK=%ROOT%tools\wdk\c
set SDK=%ROOT%tools\sdkcpp\c
set LLVM=%ROOT%tools\llvm\bin
set OUT=%ROOT%build
set SRC=%ROOT%src

if /i "%1"=="clean" (
    if exist "%OUT%\*" rd /s /q "%OUT%"
    echo [clean] done
    exit /b 0
)

if not exist "%OUT%" mkdir "%OUT%"

set WDKVER=10.0.26100.0
set INC_KM=%WDK%\Include\%WDKVER%\km
set INC_CRT=%WDK%\Include\%WDKVER%\km\crt
set INC_SHARED=%WDK%\Include\%WDKVER%\shared
set INC_SDK_SHARED=%SDK%\Include\%WDKVER%\shared
set LIB_KM=%WDK%\Lib\%WDKVER%\km\x64

if not exist "%LLVM%\clang-cl.exe" (
    echo [error] clang-cl not found at %LLVM%
    echo         extract LLVM first: tools\llvm should contain bin\clang-cl.exe
    exit /b 1
)
if not exist "%LIB_KM%\ntoskrnl.lib" (
    echo [error] WDK libs not found at %LIB_KM%
    exit /b 1
)

set CFLAGS=/nologo /kernel /GS- /O2 /W3 /WX- /c /TC ^
 -Wno-nonportable-include-path -Wno-unknown-pragmas ^
 /D_WIN64 /DAMD64 /D_AMD64_ /DAMD64_WIN /DWINVER=0x0A00 /D_WIN32_WINNT=0x0A00 ^
 /DNTDDI_VERSION=0x0A000007 /DUNICODE /D_UNICODE ^
 %BC_EXTRA_CFLAGS% ^
 /I"%INC_KM%" /I"%INC_CRT%" /I"%INC_SDK_SHARED%" /I"%INC_SHARED%"

rem  /fixed is REQUIRED: clang/lld sets DYNAMIC_BASE in DllCharacteristics but
rem  emits no .reloc section (x64 code is RIP-relative).  A kernel image that
rem  advertises ASLR without a relocation directory cannot be relocated by the
rem  loader and StartService fails with 487 ERROR_INVALID_ADDRESS.
rem
rem  /fixed is therefore NOT used: it only hides the problem.  src\reloc.c
rem  supplies one external symbol so a real ADDR64 relocation survives and
rem  lld-link emits .reloc, which lets the loader place the image anywhere.
rem  Public-release builds must not leak the author's local source path.  Keep
rem  debug metadata outside the shipped image and use a generic PDB name plus
rem  reproducible linking so the .sys has no absolute PDB path.
set LDFLAGS=/nologo /driver /subsystem:native /machine:x64 /debug /Brepro /pdbaltpath:blockcache.pdb ^
 /entry:DriverEntry /nodefaultlib /out:"%OUT%\blockcache.sys" ^
 /LIBPATH:"%LIB_KM%"

echo === clang-cl compile ===
"%LLVM%\clang-cl.exe" %CFLAGS% ^
 "%SRC%\driver.c" "%SRC%\l2.c" "%SRC%\reloc.c" ^
 /Fo"%OUT%\\"
if errorlevel 1 (
    echo [error] compile failed
    exit /b 1
)

echo === lld-link ===
"%LLVM%\lld-link.exe" %LDFLAGS% ^
 "%OUT%\driver.obj" "%OUT%\l2.obj" "%OUT%\reloc.obj" ^
 ntoskrnl.lib hal.lib wdmsec.lib BufferOverflowK.lib
if errorlevel 1 (
    echo [error] link failed
    exit /b 1
)

rem  lld-link sets TERMINAL_SERVER_AWARE (0x8000) in DllCharacteristics and
rem  omits GUARD_CF (0x4000).  The test guest loader rejects that combination
rem  with 487 ERROR_INVALID_ADDRESS even when .reloc is present; the same image
rem  with 0x4160 loads and runs.  Verified 2026-12-09: dcmin4 0x8160 -> 487,
rem  dcmin4a 0x4160 -> RUNNING.  Patch the field after linking.
set PY=%LOCALAPPDATA%\Programs\Python\Python314\python.exe
if not exist "%PY%" set PY=python
"%PY%" "%ROOT%tools\setdllc.py" "%OUT%\blockcache.sys" 4160
if errorlevel 1 (
    echo [error] dllcharacteristics patch failed
    exit /b 1
)

echo.
echo [ok] built %OUT%\blockcache.sys
dir "%OUT%\blockcache.sys"
exit /b 0
