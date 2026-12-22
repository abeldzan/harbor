# Shows the folders the Mac shares in a drive, Z:. Runs as SYSTEM when Windows starts, and stays while it runs. Harbor
# shares one folder, "Mac", which has those of the desktop's settings in it (Desktops.linkShares).
# WinFsp is what virtiofs.exe shows it through. Installed here, at the first start, and not while Windows sets itself up.
if (!(Test-Path "${env:ProgramFiles(x86)}\WinFsp\bin\winfsp-a64.dll")) {
    Start-Process msiexec -Wait -ArgumentList '/i', "`"$PSScriptRoot\winfsp.msi`"", '/qn', '/norestart'
}
Start-Process "$PSScriptRoot\virtiofs.exe" -WindowStyle Hidden -Wait -ArgumentList '-t', 'Mac', '-m', 'Z:'
