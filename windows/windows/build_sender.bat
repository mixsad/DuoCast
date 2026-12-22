@echo off
rem DuoCast Windows sender build script (needs VS2022 + Windows SDK)
setlocal
set VCVARS=D:\apps\vs\VC\Auxiliary\Build\vcvars64.bat
if not exist "%VCVARS%" set VCVARS=C:\Program Files\Microsoft Visual Studio\2022\Community\VC\Auxiliary\Build\vcvars64.bat
call "%VCVARS%" >nul
if errorlevel 1 (echo vcvars64.bat not found & exit /b 1)
if not exist "%~dp0..\build" mkdir "%~dp0..\build"
if not exist "%~dp0obj" mkdir "%~dp0obj"
cl /nologo /O2 /EHsc /std:c++17 /W3 /utf-8 /DUNICODE /D_UNICODE /D_CRT_SECURE_NO_WARNINGS "%~dp0duocast_sender_win.cpp" ^
   /Fo:"%~dp0obj\\" /Fe:"%~dp0..\build\DuoCastSender.exe" ^
   /link /SUBSYSTEM:CONSOLE d3d11.lib dxgi.lib mfplat.lib mf.lib mfuuid.lib wmcodecdspuuid.lib ole32.lib oleaut32.lib ws2_32.lib winmm.lib user32.lib gdi32.lib
if errorlevel 1 exit /b 1
echo Built: %~dp0..\build\DuoCastSender.exe
endlocal