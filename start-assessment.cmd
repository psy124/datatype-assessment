@echo off
setlocal
chcp 65001 >nul
if /i "%ASSESSMENT_SERVER_MODE%"=="powershell" goto powershell
if /i "%ASSESSMENT_SERVER_MODE%"=="builtin" goto powershell
set "assessment_python=%USERPROFILE%\.cache\codex-runtimes\codex-primary-runtime\dependencies\python\python.exe"
if exist "%assessment_python%" goto bundled
py -3 -c "import sqlite3" >nul 2>&1
if not errorlevel 1 goto launcher
python -c "import sqlite3" >nul 2>&1
if not errorlevel 1 goto python
goto powershell

:bundled
"%assessment_python%" "%~dp0assessment_server.py" --open %*
goto result

:launcher
py -3 "%~dp0assessment_server.py" --open %*
goto result

:python
python "%~dp0assessment_server.py" --open %*
goto result

:powershell
set "assessment_ps=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if exist "%assessment_ps%" (
    "%assessment_ps%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0assessment_server.ps1" --open %*
    goto result
)
where powershell >nul 2>&1
if not errorlevel 1 (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0assessment_server.ps1" --open %*
    goto result
)
where pwsh >nul 2>&1
if not errorlevel 1 (
    pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0assessment_server.ps1" --open %*
    goto result
)
echo Python 3 또는 Windows PowerShell을 찾을 수 없습니다.
echo Python 3을 설치하거나 Windows PowerShell이 활성화된 환경에서 다시 실행해 주세요.
pause
exit /b 1

:result
set "assessment_exit=%errorlevel%"
if not "%assessment_exit%"=="0" pause
exit /b %assessment_exit%
