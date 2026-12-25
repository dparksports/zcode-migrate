@echo off
setlocal
rem ZCode Transfer for Windows.
rem Starts the app, which opens in your default browser. Close its tab when you are done:
rem this window then closes by itself, a minute later.
rem
rem It needs something with Node.js inside to run it: ZCode itself (which has Node), or
rem Node.js 22.13 or later from nodejs.org. Nothing is installed, and nothing is written
rem outside ZCode's own data folder and a private folder in your temporary files.
cd /d "%~dp0"

rem First, a Node.js on this computer that can read ZCode's databases.
where node >nul 2>nul
if errorlevel 1 goto no_node
node -e "try{require('node:sqlite')}catch(e){process.exit(1)}"
if errorlevel 1 goto no_node
set "runner=node"
set "runner_env="
goto run

:no_node
rem Then ZCode itself, run as Node: where its installer puts it, for you alone or for everyone.
set "runner_env=ELECTRON_RUN_AS_NODE=1"
if exist "%LOCALAPPDATA%\Programs\ZCode\ZCode.exe" set "runner=%LOCALAPPDATA%\Programs\ZCode\ZCode.exe"
if defined runner goto run
if exist "%ProgramFiles%\ZCode\ZCode.exe" set "runner=%ProgramFiles%\ZCode\ZCode.exe"
if defined runner goto run
if exist "%ProgramW6432%\ZCode\ZCode.exe" set "runner=%ProgramW6432%\ZCode\ZCode.exe"
if defined runner goto run
if exist "%ProgramFiles(x86)%\ZCode\ZCode.exe" set "runner=%ProgramFiles(x86)%\ZCode\ZCode.exe"
if defined runner goto run
goto nothing

:run
if defined runner_env set %runner_env%
echo ZCode Transfer is running in your browser. Close its tab when you are done.
"%runner%" "%~dp0bin\zcode-migrate.mjs" app %*
goto :eof

:nothing
echo ZCode Transfer needs ZCode, or Node.js 22.13 or later, on this computer.
echo Install ZCode, or Node.js from https://nodejs.org/, then try again.
pause
exit /b 1
