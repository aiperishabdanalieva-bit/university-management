@echo off
title University website
cd /d "%~dp0"
where node >nul 2>nul
if errorlevel 1 (
  echo Install Node.js from https://nodejs.org and start this file again.
  pause
  exit /b
)
if not exist node_modules call npm install
node server.js --open
pause
