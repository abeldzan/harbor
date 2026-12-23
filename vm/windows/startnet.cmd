@echo off
rem Puts Windows on the first disk, from Windows PE. Runs instead of Windows Setup; see WindowsSetup.swift, which makes
rem the disk this starts from and reads "installed" or "error.txt" from it at the end.
title Harbor
wpeinit
cd /d X:\harbor
set STEP=Loading the drivers
echo %STEP%
drvload X:\harbor\drivers\viostor\viostor.inf || goto fail
drvload X:\harbor\drivers\vioinput\vioinput.inf
set STEP=Finding the Windows image
for /l %%i in (1,1,30) do (
  for %%d in (C D E F G H I J) do if exist %%d:\install.esd set FROM=%%d:
  if defined FROM goto found
  ping -n 2 127.0.0.1 >nul
)
goto fail
:found
set STEP=Preparing the disk
echo %STEP%
diskpart /s disk.txt || goto fail
mkdir W:\scratch
set STEP=Copying Windows
echo %STEP%
rem 6 is Windows 11 Pro
dism /Apply-Image /ImageFile:%FROM%\install.esd /Index:6 /ApplyDir:W:\ /ScratchDir:W:\scratch || goto fail
set STEP=Adding the drivers
echo %STEP%
dism /Image:W:\ /Add-Driver /Driver:X:\harbor\drivers /Recurse /ScratchDir:W:\scratch || goto fail
set STEP=Adding the settings
echo %STEP%
mkdir "W:\Program Files\Harbor"
copy /y *.ps1 "W:\Program Files\Harbor" || goto fail
copy /y *.cur "W:\Program Files\Harbor" || goto fail
copy /y drivers\viogpudo\v*.exe "W:\Program Files\Harbor" || goto fail
copy /y drivers\Balloon\blnsvr.exe "W:\Program Files\Harbor" || goto fail
copy /y drivers\viofs\virtiofs.exe "W:\Program Files\Harbor" || goto fail
copy /y winfsp.msi "W:\Program Files\Harbor" || goto fail
if exist harbor-ca.crt copy /y harbor-ca.crt "W:\Program Files\Harbor" || goto fail
if exist gpu xcopy /y /i /q gpu "W:\Program Files\Harbor\gpu" || goto fail
rem The clock Harbor gives Windows is UTC
reg load HKLM\installed W:\Windows\System32\config\SYSTEM || goto fail
reg add HKLM\installed\ControlSet001\Control\TimeZoneInformation /v RealTimeIsUniversal /t REG_DWORD /d 1 /f || goto fail
reg unload HKLM\installed || goto fail
mkdir W:\Windows\Panther
copy /y unattend.xml W:\Windows\Panther\unattend.xml || goto fail
rmdir /s /q W:\scratch
set STEP=Making it start
echo %STEP%
bcdboot W:\Windows /s S: /f UEFI || goto fail
rem Windows only loads Harbor's GPU driver, which Microsoft hasn't signed, in its test mode. setup.ps1 installs it.
if exist gpu bcdedit /store S:\EFI\Microsoft\Boot\BCD /set {default} testsigning on || goto fail
echo ok> %FROM%\installed || goto fail
wpeutil shutdown
exit
:fail
echo %STEP% failed (%ERRORLEVEL%)
if defined FROM echo %STEP% failed (%ERRORLEVEL%)> %FROM%\error.txt
ping -n 10 127.0.0.1 >nul
wpeutil shutdown
