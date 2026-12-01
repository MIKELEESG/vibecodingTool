@echo off
chcp 65001 >nul
cd /d "%~dp0"
title Git Panel
start "" powershell.exe -NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File "%~dp0GitPanel.ps1"
