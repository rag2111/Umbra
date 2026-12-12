@echo off
pwsh -NoLogo -NoProfile -NonInteractive -File "%~dp0terraform-stub.ps1" %*
exit /b %ERRORLEVEL%
