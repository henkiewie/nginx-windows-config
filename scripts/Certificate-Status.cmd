@echo off
setlocal
title Certificate Automation Status
cls

echo Certificate Automation Status
echo =============================
echo.

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\nginx\Certificate-Status.ps1"
set "status=%errorlevel%"

echo.
if not "%status%"=="0" (
    echo The status script ended with error code %status%.
    echo Please give this complete screen to the administrator.
) else (
    echo Status check completed.
)
echo.
pause
exit /b %status%
