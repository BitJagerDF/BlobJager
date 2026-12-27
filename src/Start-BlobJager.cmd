@echo off
rem Copyright (c) 2026 BitJager. MIT License, see LICENSE.txt.
rem Double-click to open BlobJager. Windows asks for administrator rights.
pushd "%~dp0"
if not exist "BlobJager.ps1" (
  echo BlobJager.ps1 is not next to this file.
  echo Right-click the zip, choose Extract All, and start this file from the extracted folder.
  pause
  exit /b 1
)
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
rem Remove the "downloaded from the internet" mark that makes Windows block the script
"%PS%" -NoProfile -Command "Get-ChildItem -File | Unblock-File"
"%PS%" -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0BlobJager.ps1"
if errorlevel 1 pause
popd
