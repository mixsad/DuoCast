@echo off
rem DuoCast Windows console build script (WPF on .NET Framework 4.8, no SDK needed)
setlocal
set FW=%SystemRoot%\Microsoft.NET\Framework64\v4.0.30319
set CSC=%FW%\csc.exe
if not exist "%CSC%" (
  echo csc.exe not found at %CSC%
  exit /b 1
)
if not exist "%~dp0..\dist" mkdir "%~dp0..\dist"
if not exist "%~dp0..\build" mkdir "%~dp0..\build"
rem 先构建收发内核，再作为资源嵌入单一客户端 DuoCast.exe
call "%~dp0build.bat" || exit /b 1
call "%~dp0build_sender.bat" || exit /b 1
"%CSC%" /nologo /target:winexe /platform:x64 /optimize+ /codepage:65001 /win32icon:"%~dp0duocast.ico" ^
  /r:"%FW%\WPF\PresentationFramework.dll" ^
  /r:"%FW%\WPF\PresentationCore.dll" ^
  /r:"%FW%\WPF\WindowsBase.dll" ^
  /r:"%FW%\System.Xaml.dll" ^
  /r:"%FW%\System.Windows.Forms.dll" ^
  /r:"%FW%\System.Management.dll" ^
  /r:"%FW%\System.Core.dll" ^
  /r:"%FW%\System.IO.Compression.dll" ^
  /r:"%FW%\System.IO.Compression.FileSystem.dll" ^
  /r:"%FW%\System.dll" ^
  /resource:"%~dp0console.xaml",console.xaml ^
  /resource:"%~dp0wechat_qr.jpg",wechat_qr.jpg ^
  /resource:"%~dp0duocast_icon.png",duocast_icon.png ^
  /resource:"%~dp0..\build\DuoCastReceiver.exe",DuoCastReceiver.exe ^
  /resource:"%~dp0..\build\DuoCastSender.exe",DuoCastSender.exe ^
  /out:"%~dp0..\dist\DuoCast.exe" "%~dp0DuoCastConsole.cs"
if errorlevel 1 exit /b 1
echo Built: %~dp0..\dist\DuoCast.exe
endlocal