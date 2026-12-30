# Started by run.ps1. Logs Windows memory, C: and GPU use every few seconds and stops the model server, then the distro,
# if C: or Windows' commit gets dangerously low.
param([string]$Distro, [string]$Out, [double]$MinDiskGB = 5, [double]$MinCommitGB = 3, [int]$ParentId)
$env:WSL_UTF8 = '1'
$csv = Join-Path $Out 'windows.csv'
if (-not (Test-Path $csv)) { 'time,c_free_gb,commit_used_gb,commit_limit_gb,ram_free_gb,gpu_dedicated_mib,gpu_shared_mib' | Set-Content -Encoding ASCII $csv }
$strikes = 0
while (Get-Process -Id $ParentId -ErrorAction SilentlyContinue) {
    $o = Get-CimInstance Win32_OperatingSystem
    $disk = (New-Object IO.DriveInfo $env:SystemDrive).AvailableFreeSpace / 1GB
    $limit = $o.TotalVirtualMemorySize / 1MB; $free = $o.FreeVirtualMemory / 1MB
    $ded = 0; $sha = 0
    try {
        foreach ($s in (Get-Counter '\GPU Adapter Memory(*)\Dedicated Usage', '\GPU Adapter Memory(*)\Shared Usage' -ErrorAction Stop).CounterSamples) {
            if ($s.Path -like '*dedicated usage') { $ded = [math]::Max($ded, $s.CookedValue / 1MB) } else { $sha = [math]::Max($sha, $s.CookedValue / 1MB) }
        }
    } catch { $ded = -1; $sha = -1 }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    [string]::Format($inv, '{0:s},{1:F1},{2:F1},{3:F1},{4:F1},{5:F0},{6:F0}', (Get-Date), $disk, ($limit - $free), $limit, ($o.FreePhysicalMemory / 1MB), $ded, $sha) | Add-Content -Encoding ASCII $csv
    if ($disk -lt $MinDiskGB -or $free -lt $MinCommitGB) {
        $strikes++
        [string]::Format($inv, '{0:s} C: {1:F1} GB free, commit {2:F1} GB free', (Get-Date), $disk, $free) | Add-Content -Encoding ASCII (Join-Path $Out 'STOPPED.txt')
        if ($strikes -eq 1) {
            Start-Process -WindowStyle Hidden wsl.exe -ArgumentList '-d', $Distro, '-u', 'root', '--exec', 'systemctl', 'kill', '-s', 'KILL', 'moe-server.service'
        } elseif ($strikes -eq 4) {
            Start-Process -WindowStyle Hidden wsl.exe -ArgumentList '--terminate', $Distro
        }
    } else { $strikes = 0 }
    Start-Sleep -Seconds 2
}
