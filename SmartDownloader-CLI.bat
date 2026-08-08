@echo off
chcp 65001 >nul
setlocal EnableExtensions EnableDelayedExpansion
title Smart Video Downloader CLI

cd /d "%~dp0"

if exist "%~dp0yt-dlp.exe" (
    set "YTDLP=%~dp0yt-dlp.exe"
) else (
    set "YTDLP=yt-dlp.exe"
)

where "%YTDLP%" >nul 2>&1
if errorlevel 1 (
    echo 找不到 yt-dlp.exe。請放入本資料夾或加入 Windows PATH。
    pause
    exit /b 1
)

set "PROXY=socks5://127.0.0.1:7898"
set "COOKIES=%~dp0cookies.txt"
if exist "D:\" (
    set "OUTDIR=D:\下载"
) else (
    set "OUTDIR=%~dp0downloads"
)
set "MAX_PARALLEL=3"
set "FRAGMENTS=8"

set "PROXY_ARGS="
if defined PROXY set "PROXY_ARGS=--proxy ^"%PROXY%^""
set "COOKIE_ARGS="
if exist "%COOKIES%" set "COOKIE_ARGS=--cookies ^"%COOKIES%^""

if not exist "%OUTDIR%" mkdir "%OUTDIR%"
if not exist "%~dp0logs" mkdir "%~dp0logs"

echo ========================================
echo        Smart Video Downloader CLI
echo ========================================
echo.
echo 可一次輸入多條網址；輸入空白行後開始下載。
echo 預設為 H.264 + AAC 的 Mac 兼容 MP4。
echo 同時下載 %MAX_PARALLEL% 條，單條影片分段連線 %FRAGMENTS%。
echo.

set /a COUNT=0
:READ_URL
set "URL="
set /p URL=影片網址：
if "%URL%"=="" goto START_DOWNLOADS
set /a COUNT+=1
set "URL_!COUNT!=%URL%"
goto READ_URL

:START_DOWNLOADS
if "%COUNT%"=="0" (
    echo 沒有輸入網址。
    pause
    exit /b 1
)

echo.
echo 建立 %COUNT% 個下載任務...
echo.

set /a INDEX=1
:QUEUE_LOOP
if %INDEX% GTR %COUNT% goto WAIT_ALL

call set "URL=%%URL_%INDEX%%%"
call :WAIT_SLOT

set "LOG=%~dp0logs\download-%DATE:/=-%-%TIME::=-%-%INDEX%.log"
set "LOG=%LOG: =0%"

start "Download %INDEX%" /min cmd /c ""%YTDLP%" --ignore-config --encoding utf-8 %PROXY_ARGS% %COOKIE_ARGS% --no-playlist -f "bv*[vcodec^=avc1]+ba[acodec^=mp4a]/b[ext=mp4][vcodec^=avc1]" --merge-output-format mp4 --write-thumbnail --convert-thumbnails jpg --embed-metadata --newline --no-quiet --progress --no-mtime --no-overwrites --socket-timeout 30 --retries 10 --fragment-retries 10 --concurrent-fragments %FRAGMENTS% --postprocessor-args "Merger:-movflags +faststart" -P "%OUTDIR%" -o "%%(title).150B.%%(ext)s" "%URL%" > "%LOG%" 2>&1"

echo 已開始：%URL%
set /a INDEX+=1
goto QUEUE_LOOP

:WAIT_SLOT
for /f %%P in ('tasklist /v /fi "WINDOWTITLE eq Download *" ^| find /c "cmd.exe"') do set "RUNNING=%%P"
if not defined RUNNING set "RUNNING=0"
if %RUNNING% GEQ %MAX_PARALLEL% (
    timeout /t 2 /nobreak >nul
    goto WAIT_SLOT
)
exit /b

:WAIT_ALL
echo.
echo 所有任務已派發，下載會在背景視窗繼續進行。
echo 檔案位置：%OUTDIR%
echo 記錄位置：%~dp0logs
pause
