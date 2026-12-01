@echo off
chcp 65001 >nul
cd /d "%~dp0"
title GitHub Identity Setup
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0setup-github.ps1"
if errorlevel 1 pause
