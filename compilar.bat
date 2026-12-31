@echo off
setlocal
cd /d "%~dp0"

set "CSC=C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
if not exist "%CSC%" (
  echo No se encontro el compilador de .NET Framework 4.x en %CSC%.
  if "%~1"=="" pause
  exit /b 1
)

if not exist "MonitorPC.ico" (
  powershell -NoProfile -ExecutionPolicy Bypass -File "make-icon.ps1"
)

if not exist "lib" mkdir "lib"
if not exist "dist" mkdir "dist"

echo Compilando motor auxiliar (MonitorHelpers.dll)...
"%CSC%" /nologo /target:library /optimize+ /out:"lib\MonitorHelpers.dll" MonitorHelpers.cs
if errorlevel 1 (
  echo Error al compilar MonitorHelpers.dll.
  if "%~1"=="" pause
  exit /b 1
)

for /f "usebackq delims=" %%D in (`powershell -NoProfile -Command "[Environment]::GetFolderPath('Desktop')"`) do set "DESKTOP=%%D"

echo Compilando MonitorPC.exe (ventana nativa WebView2)...
"%CSC%" /nologo /target:winexe /platform:x64 /optimize+ /win32icon:MonitorPC.ico ^
  /resource:index.html,index.html ^
  /resource:server.ps1,server.ps1 ^
  /resource:lib\MonitorHelpers.dll,MonitorHelpers.dll ^
  /resource:lib\Microsoft.Web.WebView2.Core.dll,Microsoft.Web.WebView2.Core.dll ^
  /resource:lib\Microsoft.Web.WebView2.WinForms.dll,Microsoft.Web.WebView2.WinForms.dll ^
  /resource:lib\WebView2Loader.dll,WebView2Loader.dll ^
  /r:System.Windows.Forms.dll ^
  /r:System.Drawing.dll ^
  /r:lib\Microsoft.Web.WebView2.Core.dll ^
  /r:lib\Microsoft.Web.WebView2.WinForms.dll ^
  /out:"dist\MonitorPC.exe" ^
  Launcher.cs

if errorlevel 1 (
  echo.
  echo Error al compilar MonitorPC.exe.
  if "%~1"=="" pause
  exit /b 1
)

copy /Y "dist\MonitorPC.exe" "%DESKTOP%\MonitorPC.exe" >nul
if errorlevel 1 (
  echo.
  echo [AVISO] MonitorPC.exe esta abierto en el escritorio y no se pudo sobrescribir.
  echo Cierra MonitorPC.exe y vuelve a ejecutar compilar.bat, o copia desde dist\MonitorPC.exe.
  echo.
  if "%~1"=="" pause
  exit /b 1
)
echo.
echo [OK] Compilado correctamente:
echo   - %~dp0dist\MonitorPC.exe
echo   - %DESKTOP%\MonitorPC.exe
echo.
if "%~1"=="" pause
