@echo off
rem PoBrowser2 portable launcher (Windows): starts the server with the bundled node and luajit,
rem and opens the page in your browser. Your builds and sign-in are kept in web\.state next to this file.
setlocal DisableDelayedExpansion
set "DIR=%~dp0"
set "POB_LUAJIT=%DIR%runtime\luajit.exe"
rem C modules (lua-utf8.dll) only from luajit.exe's own folder ("!"), whatever LUA_CPATH another Lua install set.
set "LUA_CPATH=!\?.dll"
if not defined POB_WEB_OPEN set "POB_WEB_OPEN=1"
"%DIR%bin\node.exe" "%DIR%web\server\server.js" %*
rem Keep the window open when the server could not start, so its message can be read.
if errorlevel 1 pause
endlocal
