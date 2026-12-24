@echo off
setlocal

whoami /groups | findstr /c:"S-1-16-12288" /c:"S-1-16-16384" >nul 2>&1
if not errorlevel 1 goto :elevated

echo Requesting Administrator privileges...
set "_SELF=%~f0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath $env:_SELF -Verb RunAs"
if errorlevel 1 (
    echo [ERROR] Administrator privileges are required.
    pause
    exit /b 1
)
exit /b 0

:elevated
pushd "%~dp0" >nul 2>&1
set "TARGET_PS1=.\setup-time-sync.ps1"
if exist "%TARGET_PS1%" goto :run_uninstall

if exist "%ProgramData%\TimeSync\setup-time-sync.ps1" (
    set "TARGET_PS1=%ProgramData%\TimeSync\setup-time-sync.ps1"
    goto :run_uninstall
)

echo [ERROR] setup-time-sync.ps1 not found.
popd >nul 2>&1
pause
exit /b 1

:run_uninstall
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%TARGET_PS1%" -Uninstall %*
set "EXIT_CODE=%ERRORLEVEL%"
popd >nul 2>&1

echo.
if "%EXIT_CODE%"=="0" (
    echo [DONE] Uninstallation finished successfully.
) else (
    echo [ERROR] Uninstallation failed with exit code %EXIT_CODE%.
)
pause
exit /b %EXIT_CODE%
