@echo off
rem Fake Azure CLI for the Pester tests on Windows: forwards to az.ps1 (see that file).
pwsh -NoProfile -NonInteractive -File "%~dp0az.ps1" %*
exit /b %ERRORLEVEL%
