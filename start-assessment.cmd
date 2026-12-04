@echo off
setlocal
chcp 65001 >nul
set "assessment_python=%USERPROFILE%\.cache\codex-runtimes\codex-primary-runtime\dependencies\python\python.exe"
if exist "%assessment_python%" goto bundled
py -3 -c "import sqlite3" >nul 2>&1
if not errorlevel 1 goto launcher
python -c "import sqlite3" >nul 2>&1
if not errorlevel 1 goto python
echo Python 3을 설치한 다음 이 파일을 다시 실행해 주세요.
pause
exit /b 1

:bundled
"%assessment_python%" "%~dp0assessment_server.py" --open %*
goto result

:launcher
py -3 "%~dp0assessment_server.py" --open %*
goto result

:python
python "%~dp0assessment_server.py" --open %*

:result
set "assessment_exit=%errorlevel%"
if not "%assessment_exit%"=="0" pause
exit /b %assessment_exit%
