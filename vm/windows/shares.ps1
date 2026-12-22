# Shows the folders the Mac shares as drives, from Z: down. Runs as SYSTEM when Windows starts, and stays while they're
# there. Windows can't ask which folders there are, so Harbor's own share has the list (Desktops.shareArguments).
$fs = "$PSScriptRoot\virtiofs.exe"
# WinFsp is what virtiofs.exe shows them through. Installed here, at the first start, and not while Windows sets itself up.
if (!(Test-Path "${env:ProgramFiles(x86)}\WinFsp\bin\winfsp-a64.dll")) {
    Start-Process msiexec -Wait -ArgumentList '/i', "`"$PSScriptRoot\winfsp.msi`"", '/qn', '/norestart'
}
$mac = "$env:ProgramData\Harbor"  # WinFsp makes the folder itself
function Share($tag, $at) { Start-Process $fs -WindowStyle Hidden -PassThru -ArgumentList '-t', "`"$tag`"", '-m', $at }
$list = Share harbor $mac
for ($k = 0; $k -lt 60 -and !$list.HasExited -and !(Test-Path "$mac\shares.txt"); $k++) { Start-Sleep -Milliseconds 500 }
$tags = @(Get-Content "$mac\shares.txt" -Encoding UTF8 -ErrorAction SilentlyContinue)
if (!$list.HasExited) { $list.Kill() }
$letter = [int][char]'Z'
foreach ($tag in $tags) {
    while (Test-Path "$([char]$letter):\") { $letter-- }
    $null = Share $tag "$([char]$letter):"
    $letter--
}
Get-Process virtiofs -ErrorAction SilentlyContinue | Wait-Process
