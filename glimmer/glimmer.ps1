# Starts Glimmer in WSL2 and keeps it running while this window is open. No administrator rights needed.
#   -Setup   install into the WSL distro (17.9 GB download) and put "Start Glimmer" on the desktop
#   -Stop    stop a running Glimmer
param([switch]$Setup, [switch]$Stop, [string]$Distro = 'rdna4-moe')
$env:WSL_UTF8 = '1'
$Host.UI.RawUI.WindowTitle = 'Glimmer'
$here = $PSScriptRoot
if ($here -notmatch '^[A-Za-z]:\\[\w.\\-]+$') { Write-Host 'Put this folder at a path without spaces, like C:\rdna4-glimmer' -ForegroundColor Red; exit 1 }
$sh = '/mnt/' + $here.Substring(0, 1).ToLower() + ($here.Substring(2) -replace '\\', '/') + '/glimmer.sh'
function InWsl([string]$what) { & wsl.exe -d $Distro -u root --exec /bin/bash $sh $what; $script:rc = $LASTEXITCODE }
if (@(& wsl.exe --list --quiet | ForEach-Object { ($_ -replace "`0", '').Trim() }) -notcontains $Distro) {
    Write-Host "There is no WSL distro called $Distro. Create it with: wsl --install Ubuntu-24.04 --name $Distro --no-launch" -ForegroundColor Red; exit 1
}
if ($Stop) { InWsl stop; exit $script:rc }
if ($Setup) {
    $free = (New-Object IO.DriveInfo $env:SystemDrive).AvailableFreeSpace / 1GB
    if ($free -lt 25) { Write-Host ('Only {0:F1} GB free on {1}; setup wants 25.' -f $free, $env:SystemDrive) -ForegroundColor Red; exit 1 }
    InWsl setup
    if ($script:rc -ne 0) { exit 1 }
    $s = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path ([Environment]::GetFolderPath('Desktop')) 'Start Glimmer.lnk'))
    $s.TargetPath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $s.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$here\glimmer.ps1`" -Distro $Distro"
    $s.WorkingDirectory = $here
    $s.Description = 'Run Glimmer on the GPU. Closing the window stops it.'
    $s.Save()
    Write-Host '"Start Glimmer" is on the desktop.'
    exit 0
}
if (Get-NetTCPConnection -LocalPort 8096 -State Listen -ErrorAction SilentlyContinue) {
    Write-Host 'Port 8096 is already in use. Glimmer may already be running in another window.' -ForegroundColor Yellow
    Read-Host 'Press Enter to close'; exit 1
}
InWsl run
if ($script:rc -ne 0) { Read-Host 'Press Enter to close' }
