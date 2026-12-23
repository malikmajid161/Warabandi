@echo off
setlocal
cd /d "%~dp0"
rem Reopen the current session if the app is already running.
curl.exe -fsS --max-time 3 http://127.0.0.1:8000/api/meta >nul 2>nul
if not errorlevel 1 (
    start "" http://localhost:8000
    echo Warabandi is already running.
    pause
    exit /b
)
rem Install missing Python libraries on first launch.
python -c "import flask,pymysql,cryptography,waitress" 2>nul
if errorlevel 1 (
    python -m pip install -r requirements.txt
    if errorlevel 1 (
        echo Dependency installation failed. Check your internet connection.
        pause
        exit /b 1
    )
)
set "PATH=%PATH%;C:\Program Files (x86)\cloudflared;C:\Program Files\cloudflared;%LOCALAPPDATA%\Warabandi"
python -u app.py
pause

