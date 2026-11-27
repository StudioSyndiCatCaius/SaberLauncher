@echo off
rem Builds SaberRecomper.exe (GUI + CLI) and stages it into the Saber Recomper channel.
rem   src\recomper\build.bat            build + stage into channels\SaberRecomper
rem   src\recomper\build.bat install    build + stage, then copy the channel into APP\channels\SaberRecomper
setlocal
cd /d "%~dp0"
if not exist build mkdir build
odin build src -out:build\SaberRecomper.exe -subsystem:windows -o:speed || exit /b 1

rem the channel source is tracked in <repo>\channels\SaberRecomper; bin\, roms\ and user files are not
set CH=..\..\channels\SaberRecomper
if not exist %CH%\bin mkdir %CH%\bin
if not exist %CH%\roms mkdir %CH%\roms
copy /y build\SaberRecomper.exe %CH%\bin\ >nul
copy /y games\chip8\testroms\*.ch8 %CH%\roms\ >nul
rem game packs: read in place from <SaberCustomRecomps>\<platform>\<Game>\<recomp>\bin\<id> (each fork's make_pack.py);
rem the channel + exe find those game folders in public\recomp_sources.lua (localsource). build\packs is still staged as before.
if exist build\packs robocopy build\packs %CH%\bin\packs /E /NFL /NDL /NJH /NJS >nul
echo Built src\recomper\build\SaberRecomper.exe and staged channels\SaberRecomper

if /i "%1"=="install" (
	if not exist "..\..\APP\channels" (echo APP\channels not found: build Saber first & exit /b 1)
	robocopy %CH% "..\..\APP\channels\SaberRecomper" /E /NFL /NDL /NJH /NJS /XF status.txt >nul
	echo Installed the channel into APP\channels\SaberRecomper
)
exit /b 0
