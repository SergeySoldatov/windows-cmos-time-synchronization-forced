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
if not exist ".\setup-time-sync.ps1" (
    echo [ERROR] setup-time-sync.ps1 not found next to install.cmd.
    popd >nul 2>&1
    pause
    exit /b 1
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File ".\setup-time-sync.ps1" -Install %*
set "EXIT_CODE=%ERRORLEVEL%"
popd >nul 2>&1

echo.
if "%EXIT_CODE%"=="0" (
    echo [DONE] Installation finished successfully.
) else (
    echo [ERROR] Installation failed with exit code %EXIT_CODE%.
)
pause
exit /b %EXIT_CODE%
