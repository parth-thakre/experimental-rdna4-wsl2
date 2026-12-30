# Started by run.ps1. Logs Windows memory, C: and GPU use every few seconds and stops the model server, then the distro,
# if C: or Windows' commit gets dangerously low, or less than 2 GB of VRAM is free. -MinVramMiB counts as guard.ps1
# does (177 MiB more than ROCm sees). This stops the server before the guard has to shut WSL down.
param([string]$Distro, [string]$Out, [double]$MinDiskGB = 5, [double]$MinCommitGB = 3, [int]$MinVramMiB = 2230, [int]$ParentId)
$env:WSL_UTF8 = '1'
$csv = Join-Path $Out 'windows.csv'
if (-not (Test-Path $csv)) { 'time,c_free_gb,commit_used_gb,commit_limit_gb,ram_free_gb,gpu_dedicated_mib,gpu_shared_mib' | Set-Content -Encoding ASCII $csv }
$total = 0
Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\0*' -ErrorAction SilentlyContinue |
    ForEach-Object { $q = [int64]$_.'HardwareInformation.qwMemorySize'; if ($q -gt $total) { $total = $q } }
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
    $vram = if ($ded -ge 0) { $total / 1MB - $ded } else { 0 }
    if ($disk -lt $MinDiskGB -or $free -lt $MinCommitGB -or $vram -lt $MinVramMiB) {
        $strikes++
        [string]::Format($inv, '{0:s} C: {1:F1} GB free, commit {2:F1} GB free, VRAM {3:F0} MiB free', (Get-Date), $disk, $free, $vram) | Add-Content -Encoding ASCII (Join-Path $Out 'STOPPED.txt')
        if ($strikes -eq 1) {
            Start-Process -WindowStyle Hidden wsl.exe -ArgumentList '-d', $Distro, '-u', 'root', '--exec', 'systemctl', 'kill', '-s', 'KILL', 'moe-server.service'
        } elseif ($strikes -eq 4) {
            Start-Process -WindowStyle Hidden wsl.exe -ArgumentList '--terminate', $Distro
        }
    } else { $strikes = 0 }
    Start-Sleep -Seconds 1
}
