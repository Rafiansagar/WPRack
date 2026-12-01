@echo off
rem ===========================================================================
rem  WPRack Control Panel - launcher
rem  Opens the Control Panel in its own window: electron\localhost-wp.exe
rem  (portable Electron). After the first run that exe, the localhost-wp
rem  shortcut in this folder, or a taskbar pin open it directly; this bat is
rem  only needed when electron\ is missing. It is then downloaded once, in
rem  this console. If the download fails, the dashboard opens in an Edge app
rem  window instead. Nothing is installed either way.
rem ===========================================================================
if exist "%~dp0electron\localhost-wp.exe" goto run

title WPRack - getting the Control Panel window
echo.
echo  The Control Panel window (portable Electron) is not in this stack yet.
echo  Getting it once into %~dp0electron\
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\helper\get-electron.ps1" -Console
if exist "%~dp0electron\localhost-wp.exe" goto run

echo.
echo  Could not get Electron - opening the Control Panel in Edge instead.
timeout /t 8 >nul
goto edge

:run
rem Gives the exe WPRack's name and icon once (and again after the folder is renamed).
powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0scripts\helper\brand-electron.ps1"
rem The WPRack shortcut in this folder, made again if it was deleted.
if not exist "%~dp0WPRack.lnk" powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command "$d='%~dp0'; $s=(New-Object -ComObject WScript.Shell).CreateShortcut($d+'WPRack.lnk'); $s.TargetPath=$d+'electron\localhost-wp.exe'; $s.WorkingDirectory=$d+'electron'; $s.IconLocation=$d+'electron\localhost-wp.ico,0'; $s.Description='WPRack Control Panel - '+$d.TrimEnd('\'); $s.Save()"
start "" "%~dp0electron\localhost-wp.exe"
goto :eof

:edge
start "" powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0dashboard\server\server.ps1"
