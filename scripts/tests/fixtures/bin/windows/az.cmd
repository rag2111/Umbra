@echo off
rem Fake Azure CLI for the Pester tests on Windows: forwards to az-stub.ps1.
pwsh -NoProfile -NonInteractive -File "%~dp0az-stub.ps1" %*
exit /b %ERRORLEVEL%
