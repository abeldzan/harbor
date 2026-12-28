# Shows the folders the Mac shares in a drive, Z:, trusts Harbor's certificate authority and names the Mac. Runs as SYSTEM
# when Windows starts, and stays while it runs. Harbor shares one folder, "Mac", which has those of the desktop's settings
# in it (Desktops.linkShares).
# The authority vouches for harbor.local names only. Browsers use Windows' list.
if (Test-Path "$PSScriptRoot\harbor-ca.crt") { certutil -f -addstore Root "$PSScriptRoot\harbor-ca.crt" }
# WinFsp is what virtiofs.exe shows it through. Installed here, at the first start, and not while Windows sets itself up.
if (!(Test-Path "${env:ProgramFiles(x86)}\WinFsp\bin\winfsp-a64.dll")) {
    Start-Process msiexec -Wait -ArgumentList '/i', "`"$PSScriptRoot\winfsp.msi`"", '/qn', '/norestart'
}
$drive = Start-Process "$PSScriptRoot\virtiofs.exe" -WindowStyle Hidden -PassThru -ArgumentList '-t', 'Mac', '-m', 'Z:'
# The Mac is the gateway, whose address can change between starts. Harbor's DNS can't tell Windows from the Mac itself,
# as macOS passes the question on, and would answer 127.0.0.1.
for ($i = 0; $i -lt 60 -and !($mac = (Get-NetRoute 0.0.0.0/0 -ErrorAction SilentlyContinue | Select-Object -First 1).NextHop); $i++) { Start-Sleep 1 }
if ($mac) {
    $hosts = "$env:SystemRoot\System32\drivers\etc\hosts"
    $lines = @(Get-Content $hosts | Where-Object { $_ -notlike '* # harbor' }) + "$mac host.docker.internal host.harbor.local # harbor"
    Set-Content $hosts $lines -Encoding ascii
}
$drive.WaitForExit()
