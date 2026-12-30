@echo off
chcp 65001 >nul
cd /d "%~dp0"
set PY=python
where py >nul 2>nul && set PY=py -3
%PY% --version || (echo Python 3.8+ not found: https://www.python.org/downloads/ & pause & exit /b 1)
%PY% -c "import imageio_ffmpeg" 2>nul || %PY% -m pip install imageio-ffmpeg
powershell -NoProfile -Command "Get-CimInstance Win32_Process | Where-Object { $_.Name -match '^(py|python)' -and $_.CommandLine -match 'car\.py\s+(run|test)' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }"
%PY% car.py test %*
pause
