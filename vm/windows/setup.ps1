# Harbor's settings for Windows. Runs once, while Windows sets itself up.
Start-Transcript C:\Windows\Panther\harbor.log
$control = 'HKLM:\SYSTEM\CurrentControlSet'
# Otherwise Windows takes the boot screen for a second monitor, which Settings and vgpusrv then size instead. Counts from
# the next start on; Windows Update turns it back on, so each start turns it off again.
Set-ItemProperty "$control\Services\BasicDisplay" Start 4
schtasks /create /tn "Harbor display" /sc onstart /ru SYSTEM /f /tr "reg add HKLM\SYSTEM\CurrentControlSet\Services\BasicDisplay /v Start /t REG_DWORD /d 4 /f"
# The Mac's GPU. If its driver doesn't install, the one without 3D stays.
$gpu = "$env:ProgramFiles\Harbor\gpu"
if (Test-Path $gpu) {
    'Root', 'TrustedPublisher' | ForEach-Object { certutil -f -addstore $_ "$gpu\harbor-test.cer" }
    pnputil /add-driver "$gpu\viogpu3d.inf" /install
    $has3D = (Get-PnpDevice -Class Display -PresentOnly -ErrorAction SilentlyContinue).Service -contains 'VioGpu3D'
    "3D: $has3D"
}
# The Mac draws the pointer.
Get-ChildItem "$control\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}" -ErrorAction SilentlyContinue |
    Where-Object { $_.GetValue('MatchingDeviceId') -like 'PCI\VEN_1AF4*' } |
    ForEach-Object { Set-ItemProperty $_.PSPath HWCursor 1; "pointer: $($_.Name)" }
# Gives the screen the size of Harbor's window. The 3D driver comes with its own.
if (!$has3D) { & "$env:ProgramFiles\Harbor\vgpusrv.exe" -i }
# Tells Harbor how much memory Windows isn't using, so that it can take that back.
& "$env:ProgramFiles\Harbor\blnsvr.exe" -i
# The folders the Mac shares, from each start on.
Register-ScheduledTask 'Harbor shares' -Force -User SYSTEM -RunLevel Highest -Trigger (New-ScheduledTaskTrigger -AtStartup) `
    -Action (New-ScheduledTaskAction powershell '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\Program Files\Harbor\shares.ps1"') `
    -Settings (New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit 0)
powercfg /change monitor-timeout-ac 0
powercfg /change standby-timeout-ac 0
powercfg /hibernate off
# Harbor's Shut Down presses the power button, which would otherwise mean sleep.
powercfg /setacvalueindex SCHEME_CURRENT SUB_BUTTONS PBUTTONACTION 3
powercfg /setdcvalueindex SCHEME_CURRENT SUB_BUTTONS PBUTTONACTION 3
powercfg /setactive SCHEME_CURRENT
Stop-Transcript
