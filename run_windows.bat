@echo off
setlocal
cd /d "%~dp0"
title Warabandi Setup
echo Checking Python, MySQL and Cloudflare Tunnel...
call :find_python
if defined PYTHON_EXE goto python_ready
call :require_winget
if errorlevel 1 goto failed
echo Installing Python. Keep your internet connected.
winget install --id Python.Python.3.12 --exact --source winget --scope user --silent --accept-package-agreements --accept-source-agreements --disable-interactivity
call :find_python
if not defined PYTHON_EXE goto failed

:python_ready
if defined DB_HOST goto database_ready
if exist "%ProgramFiles%\MySQL\MySQL Server 8.4\bin\mysqld.exe" goto database_ready
call :require_winget
if errorlevel 1 goto failed
echo Installing MySQL 8.4. Approve the Windows administrator prompt.
winget install --id Oracle.MySQL --version 8.4.9 --exact --source winget --architecture x64 --silent --accept-package-agreements --accept-source-agreements --disable-interactivity
if not exist "%ProgramFiles%\MySQL\MySQL Server 8.4\bin\mysqld.exe" goto failed

:database_ready
set "PATH=%PATH%;C:\Program Files (x86)\cloudflared;C:\Program Files\cloudflared;%LOCALAPPDATA%\Warabandi"
where cloudflared >nul 2>nul
if not errorlevel 1 goto libraries
call :require_winget
if errorlevel 1 goto failed
winget install --id Cloudflare.cloudflared --exact --source winget --silent --accept-package-agreements --accept-source-agreements --disable-interactivity
where cloudflared >nul 2>nul
if errorlevel 1 (
    echo Restart Windows after installation, then run this file again.
    goto failed
)

:libraries
"%PYTHON_EXE%" -c "import flask,pymysql,cryptography,waitress" >nul 2>nul
if not errorlevel 1 goto startup
"%PYTHON_EXE%" -m pip install -r requirements.txt
if errorlevel 1 goto failed

:startup
rem Register this extracted folder once. Windows starts the app at user login.
set "PYTHONW_EXE=%PYTHON_EXE:python.exe=pythonw.exe%"
if not exist "%PYTHONW_EXE%" goto failed
powershell.exe -NoProfile -Command "$s=(New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path ([Environment]::GetFolderPath('Startup')) 'Warabandi.lnk')); $s.TargetPath=$env:PYTHONW_EXE; $s.Arguments=[char]34+(Join-Path (Get-Location) 'app.py')+[char]34; $s.WorkingDirectory=(Get-Location).Path; $s.Description='Start Warabandi and its public tunnel'; $s.Save()"
if errorlevel 1 goto failed
powershell.exe -NoProfile -Command "$folder=Join-Path $env:LOCALAPPDATA 'Warabandi'; New-Item -ItemType Directory -Path $folder -Force | Out-Null; $link=Join-Path $folder 'public-link.txt'; if (-not (Test-Path -LiteralPath $link)) { Set-Content -LiteralPath $link -Value 'Tunnel is starting. Check again in a minute.' }; $s=(New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path ([Environment]::GetFolderPath('Desktop')) 'Warabandi Public Link.lnk')); $s.TargetPath=Join-Path $env:WINDIR 'System32\notepad.exe'; $s.Arguments=[char]34+$link+[char]34; $s.Save()"
curl.exe -fsS --max-time 3 http://127.0.0.1:8000/api/meta >nul 2>nul
if not errorlevel 1 goto ready
start "" "%PYTHONW_EXE%" "%~dp0app.py"

:ready
echo Setup complete. Warabandi will start automatically when you sign in to Windows.
echo Keep this extracted project folder in the same location.
echo Latest public link: %LOCALAPPDATA%\Warabandi\public-link.txt
echo Use the Warabandi Public Link shortcut on your desktop to see it.
echo Local website: http://localhost:8000
pause
exit /b 0

:find_python
set "PYTHON_EXE="
for /f "delims=" %%P in ('py -3 -c "import sys; assert sys.version_info >= (3, 10); print(sys.executable)" 2^>nul') do set "PYTHON_EXE=%%P"
if defined PYTHON_EXE exit /b 0
if exist "%LOCALAPPDATA%\Programs\Python\Python312\python.exe" set "PYTHON_EXE=%LOCALAPPDATA%\Programs\Python\Python312\python.exe"
if defined PYTHON_EXE exit /b 0
for /f "delims=" %%P in ('python -c "import sys; assert sys.version_info >= (3, 10); print(sys.executable)" 2^>nul') do set "PYTHON_EXE=%%P"
exit /b 0

:require_winget
where winget >nul 2>nul
if not errorlevel 1 exit /b 0
echo Install or update App Installer from Microsoft Store, then retry.
exit /b 1

:failed
echo Setup failed. Check the error above and your internet connection, then retry.
pause
exit /b 1

