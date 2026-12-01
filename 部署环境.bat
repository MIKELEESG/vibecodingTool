@echo off
chcp 65001 >nul
cd /d "%~dp0"
title Git Environment Setup
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1"
if errorlevel 1 pause
