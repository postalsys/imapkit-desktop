@echo off
rem Builds the app and stages what the installer installs in dist\ImapKitDesktop: the exe, the sidecar with its
rem production dependencies and node.exe, so the target machine needs nothing else (WebView2 comes with Windows 11).
rem dist\ImapKitDesktop-win-x64.zip is the same as a portable zip
setlocal
call "%~dp0win-build.cmd" || exit /b 1
cd /d "%~dp0.."
set OUT=dist\ImapKitDesktop
if exist dist rmdir /s /q dist
mkdir %OUT%\sidecar %OUT%\node || exit /b 1
copy /y build\ImapKitDesktop.exe %OUT%\ >nul || exit /b 1
copy /y sidecar\package.json %OUT%\sidecar\ >nul || exit /b 1
xcopy /e /i /q sidecar\src %OUT%\sidecar\src >nul || exit /b 1
xcopy /e /i /q sidecar\node_modules %OUT%\sidecar\node_modules >nul || exit /b 1
rem the sample messages of Messages > Import sample messages (sidecar/src/samples.js)
xcopy /i /q shell\fixtures\structure\*.eml %OUT%\sidecar\fixtures >nul || exit /b 1
rem the words of the Structure view (sidecar/src/ui-tables.js)
copy /y shell\generated\ui.json %OUT%\sidecar\ui.json >nul || exit /b 1
rem a pinned Node.js LTS (scripts/node-version, the same on every platform), checked against the checksums of nodejs.org
set /p NODE_VERSION=<"%~dp0node-version"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0fetch-node.ps1" -Version %NODE_VERSION% -Out %OUT%\node\node.exe || exit /b 1
rem LICENSE.txt and THIRD-PARTY-NOTICES.txt, the license texts of Node.js and everything else that ships
node "%~dp0notices.mjs" %OUT% %NODE_VERSION% build || exit /b 1
powershell -NoProfile -Command "Compress-Archive -Path '%OUT%' -DestinationPath 'dist\ImapKitDesktop-win-x64.zip' -Force" || exit /b 1
echo dist\ImapKitDesktop-win-x64.zip
