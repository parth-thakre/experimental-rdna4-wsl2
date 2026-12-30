# Runs a queue of WSL2 model experiments, each in a fresh WSL VM. Start it from an administrator PowerShell:
#   powershell -ExecutionPolicy Bypass -File C:\wsl-moe-exp\run.ps1 -Queue experiments\models.json
#
#   -Check          preflight and disk identification only
#   -Only a,b       just these experiment ids
#   -Yes            don't ask before changing .wslconfig (an experiment that sets wsl_memory_gb) or restarting WSL
# Finished experiments are skipped, so a stopped queue can be started again. Setup: README.md
param([switch]$Check, [string]$Queue = 'experiments\models.json', [string[]]$Only = @(), [string]$Distro = '', [switch]$Yes, [string]$GuardDir = 'C:\wsl-moe-guard')
$ErrorActionPreference = 'Continue'
# Keep the PC awake while this runs; Windows drops the request when the process ends
Add-Type -Namespace W -Name P -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint f);'
[void][W.P]::SetThreadExecutionState([uint32]"0x80000001")
$env:WSL_UTF8 = '1'
$here = $PSScriptRoot
$out = Join-Path $here ('results\' + [IO.Path]::GetFileNameWithoutExtension($Queue))
$wslConfig = Join-Path $env:USERPROFILE '.wslconfig'
$StartGB = 10; $FloorGB = 5          # free space on C: needed to start, and where the run is stopped
$script:diskPath = $null; $script:configBackup = $null; $script:keep = $null; $script:watch = $null
$script:guestUp = $false; $script:unsafe = $null
$Only = @($Only | ForEach-Object { $_ -split ',' } | Where-Object { $_ })    # -File passes a,b as one string

function Say([string]$t) { Write-Host "`n==> $t" -ForegroundColor Cyan }
function Note([string]$t) { Write-Host "    $t" }
function Warn([string]$t) { Write-Host "warning: $t" -ForegroundColor Yellow }
function Ask([string]$q) {
    if ($Yes) { Note "$q yes (-Yes)"; return $true }
    try { return ((Read-Host "$q [y/N]") -match '^\s*y(es)?\s*$') } catch { return $false }
}
function FreeGB { [math]::Round((New-Object IO.DriveInfo $env:SystemDrive).AvailableFreeSpace / 1GB, 1) }
function Commit {
    $o = Get-CimInstance Win32_OperatingSystem
    '{0} {1}' -f [int][math]::Floor($o.TotalVirtualMemorySize / 1MB), [int][math]::Floor($o.FreeVirtualMemory / 1MB)
}
# guard.ps1 must run as its own task: it shuts WSL down if the GPU gets hot, the fan stops or VRAM runs short
function Halted { Test-Path (Join-Path $GuardDir 'HALTED.txt') }
function Guard-Problem {
    if (Halted) { return "the GPU guard stopped WSL: $(Get-Content (Join-Path $GuardDir 'HALTED.txt') -First 1)" }
    $f = Get-Item (Join-Path $GuardDir 'gpu.csv') -ErrorAction SilentlyContinue
    if (-not $f -or ((Get-Date) - (Get-Item $f.FullName).LastWriteTime).TotalSeconds -gt 30) { return "the GPU guard isn't running (no fresh $GuardDir\gpu.csv); see README.md" }
}
function VramFree {    # MiB free as ROCm counts it, from the guard's last reading; -1 if that is old
    $l = ((Get-Content (Join-Path $GuardDir 'gpu.csv') -Tail 1) -split ',')
    if (((Get-Date) - [datetime]$l[0]).TotalSeconds -gt 10) { return -1 }
    [int]$l[6] - 177
}
function ToWsl([string]$p) { '/mnt/' + $p.Substring(0, 1).ToLower() + ($p.Substring(2) -replace '\\', '/') }

# Guest CMD ARGS...: run guest.sh as root, output on screen and in guest.log; exit code in $script:rc
function Guest {
    $a = @('-d', $script:name, '-u', 'root', '--exec', '/usr/bin/env', "MOE_LOGS=$(ToWsl $out)", "MEM_GB=$($script:cap)", '/bin/bash', "$(ToWsl $here)/guest.sh") + $args
    Add-Content -Encoding UTF8 "$out\guest.log" "`n### $($args -join ' ')"
    $script:last = @()
    & wsl.exe @a 2>&1 | ForEach-Object { $l = "$_" -replace "[`0`r]", ''; $script:last += $l; Add-Content -Encoding UTF8 "$out\guest.log" $l; Write-Host "    $l" }
    $script:rc = $LASTEXITCODE
}
function GuestLine {    # last line of a guest command, not shown
    $a = @('-d', $script:name, '-u', 'root', '--exec', '/usr/bin/env', "MOE_LOGS=$(ToWsl $out)", '/bin/bash', "$(ToWsl $here)/guest.sh") + $args
    $r = @(& wsl.exe @a 2>$null); $script:rc = $LASTEXITCODE
    if ($r.Count) { "$($r[-1])".Trim() } else { '' }
}
function Must([string]$what) { if ($script:rc -ne 0) { throw "$what failed (see guest.log)" } }

# The Linux disk by partition table ID, model and size. Never by number alone, never a disk Windows uses.
function Find-LinuxDisk {
    $m = @(Get-Disk | Where-Object { $_.Guid -and ($_.Guid -replace '[{}]', '').ToLower() -eq $kit.DISK_GUID })
    if ($m.Count -ne 1) { throw "expected exactly one disk with partition table ID $($kit.DISK_GUID), found $($m.Count)" }
    $d = $m[0]
    if ("$($d.FriendlyName)".Trim() -ne $kit.DISK_MODEL) { throw "that disk is a '$($d.FriendlyName)', not a $($kit.DISK_MODEL)" }
    if ([string]$d.Size -ne $kit.DISK_BYTES) { throw "that disk has $($d.Size) bytes, not $($kit.DISK_BYTES)" }
    # NVMe serials: Windows usually shows the drive's EUI-64 instead of the printed serial
    $serial = ("$($d.SerialNumber)" -replace '[^0-9A-Za-z]', '').ToLower()
    if ($serial -and $serial -ne $kit.DISK_SERIAL.ToLower() -and $serial -ne $kit.DISK_EUI.ToLower()) { throw "that disk has serial '$($d.SerialNumber)', which matches neither known ID" }
    if (-not $serial) { Warn 'Windows reports no serial for the disk; relying on partition table ID, model and size' }
    $sys = (Get-Partition -DriveLetter $env:SystemDrive.Substring(0, 1) -ErrorAction Stop).DiskNumber
    if ($d.IsBoot -or $d.IsSystem -or $d.Number -eq $sys) { throw 'that disk is the one Windows runs from' }
    if (@(Get-Partition -DiskNumber $d.Number -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter -match '[A-Za-z]' }).Count) { throw 'that disk has a drive letter in Windows' }
    $w = @(Get-CimInstance Win32_DiskDrive | Where-Object { $_.Index -eq $d.Number })
    if ($w.Count -ne 1) { throw 'no matching Win32_DiskDrive' }
    Note "disk $($d.Number): $($d.FriendlyName), serial $($d.SerialNumber), ID $($d.Guid)"
    $w[0].DeviceID
}

function Start-Guest {    # start the VM, mount the disk read-only and the runtime
    $script:keep = Start-Process -PassThru -WindowStyle Hidden wsl.exe -ArgumentList '-d', $script:name, '-u', 'root', '--exec', 'sleep', 'infinity'
    Start-Sleep -Seconds 3
    $script:guestUp = $true
    Guest prepare; Must 'preparing Ubuntu'
    $path = Find-LinuxDisk
    & wsl.exe --mount $path --bare | Out-Host
    if ($LASTEXITCODE -ne 0) { throw 'wsl --mount failed' }
    $script:diskPath = $path
    Guest mount-disk; Must 'mounting the Linux disk read-only'
    Guest mount-root "/mnt/moe-disk/$($kit.RUNTIME_PATH)"; Must 'mounting the runtime'
    Guest gpu; Must 'the GPU check in WSL'
}

function Detach-Disk {
    if (-not $script:diskPath) { return }
    & wsl.exe --unmount $script:diskPath | Out-Host
    if ($LASTEXITCODE -eq 0) { $script:diskPath = $null; Note 'Linux disk detached'; return }
    Warn 'the disk did not detach'
    if (Ask "Run 'wsl --shutdown'? It detaches the disk and closes every WSL distro.") { & wsl.exe --shutdown; $script:diskPath = $null }
    else { Warn "still attached (read-only). 'wsl --shutdown' or a reboot releases it" }
}

function Stop-Guest {
    if (Halted) {    # don't start WSL again just to clean up
        & wsl.exe --shutdown
        if ($script:diskPath) { $script:unsafe = 'the GPU guard shut WSL down, so the write check of the Linux disk could not run' }
        $script:guestUp = $false; $script:diskPath = $null
    }
    if ($script:guestUp) {
        Guest stop
        $mounted = [bool]$script:diskPath
        Guest unmount
        # Only an explicit "no writes" counts. Anything else ends the whole queue
        if ($mounted -and ($script:rc -ne 0 -or -not ($script:last -match 'no writes were sent to it'))) { $script:unsafe = 'the Linux disk was not confirmed untouched' }
        $script:guestUp = $false
    }
    Detach-Disk
    if ($script:diskPath) { $script:unsafe = 'the Linux disk did not detach' }
    if ($script:keep -and -not $script:keep.HasExited) { $script:keep.Kill() }
    $script:keep = $null
}

function Restore-Config {
    if (-not $script:configBackup) { return }
    if ($script:configBackup -eq 'none') { Remove-Item -LiteralPath $wslConfig } else { Copy-Item -Force -LiteralPath $script:configBackup -Destination $wslConfig }
    $script:configBackup = $null
    Note '.wslconfig restored; it applies the next time WSL starts'
}

function Set-Memory([int]$gb) {    # .wslconfig memory for the next VM; the original is put back at the end
    if (-not (Ask "Set memory=${gb}GB in .wslconfig for this experiment (backed up, restored afterwards)?")) { throw 'needs more WSL memory' }
    if (Test-Path -LiteralPath $wslConfig) {
        $b = "$out\wslconfig.backup"
        Copy-Item -Force -LiteralPath $wslConfig -Destination $b -ErrorAction Stop
        if ((Get-FileHash $b).Hash -ne (Get-FileHash $wslConfig).Hash) { throw 'the .wslconfig backup does not match' }
        $script:configBackup = $b
        $t = [IO.File]::ReadAllText($wslConfig)
        if ($t -match '(?im)^[ \t]*memory[ \t]*=') { $t = [regex]::Replace($t, '(?im)^[ \t]*memory[ \t]*=[^\r\n]*', "memory=${gb}GB") }
        elseif ($t -match '(?im)^[ \t]*\[wsl2\]') { $t = [regex]::Replace($t, '(?im)^([ \t]*\[wsl2\][^\r\n]*)', "`$1`r`nmemory=${gb}GB") }
        else { $t = "[wsl2]`r`nmemory=${gb}GB`r`n" + $t }
    } else { $script:configBackup = 'none'; $t = "[wsl2]`r`nmemory=${gb}GB`r`n" }
    [IO.File]::WriteAllText($wslConfig, $t, (New-Object Text.UTF8Encoding $false))
}

function Settle {    # stop WSL and wait until Windows has its memory and VRAM back
    if (@(& wsl.exe --list --running --quiet | Where-Object { $_.Trim() -and $_.Trim() -ne $script:name -and $_ -notmatch ' ' }).Count) { throw 'another WSL distro is running' }
    & wsl.exe --shutdown
    foreach ($i in 1..40) {
        $o = Get-CimInstance Win32_OperatingSystem
        if ($o.FreeVirtualMemory / 1MB -ge 38 -and $o.FreePhysicalMemory / 1MB -ge 18 -and (VramFree) -ge 13000) { Start-Sleep -Seconds 3; return }
        Start-Sleep -Seconds 3
    }
    if ((VramFree) -lt 13000) { throw "only $(VramFree) MiB of VRAM is free before the run" }
}

function Run-Experiment($e) {
    $id = $e.id
    $r = [ordered]@{ id = $id; engine = $(if ($e.engine) { $e.engine } else { 'exllamav3' }); ctx = $e.ctx; slots = $e.slots; batch = $e.batch; env = @($e.env); ram_limit_gb = $e.ram_gb; loaded = $false; passed = $false; error = $null }
    $t0 = Get-Date
    Say "$id ($($e.env -join ' '), at most $($e.ram_gb) GB RAM)"
    try {
        if ((FreeGB) -lt $FloorGB + 2) { throw "only $(FreeGB) GB free on $env:SystemDrive" }
        $script:cap = [int]$e.ram_gb
        if ($g = Guard-Problem) { $script:unsafe = $g; throw $g }
        Settle
        if ($e.wsl_memory_gb) { Set-Memory ([int]$e.wsl_memory_gb) }
        # 2 GiB of VRAM stay empty on top of what Windows uses now. The margin is for GPU memory outside PyTorch's pool
        $cardMiB = 16191; $freeMiB = VramFree
        $margin = if ($e.vram_margin) { [int]$e.vram_margin } else { 1000 }
        $r.vram_reserve_mib = $cardMiB - $freeMiB + 2048 + $margin; $r.vram_free_before_mib = $freeMiB
        Note "VRAM: $freeMiB MiB free now, $($r.vram_reserve_mib) MiB kept out of the model's pool"
        Start-Guest
        if ($e.weights) { $w = @($e.weights); Guest models $kit.MODEL_DIRS @w; Must 'finding the weights' }
        $c = Commit; $r.commit_before = $c
        $settings = @($e.env) + "RDNA4_VRAM_RESERVE_MIB=$($r.vram_reserve_mib)" + 'PYTHONPATH=/opt/vram_limit'
        $l0 = Get-Date
        if ($e.engine -eq 'radiance') {
            # Radiance takes used VRAM off its budget by itself, so its headroom is just the 2 GiB and a margin
            $settings = @($e.env)
            Guest start-radiance $id $e.image $e.file (2048 + $margin) $e.ctx $e.slots $e.batch @settings
        } else { Guest start $id $c @settings }
        $deadline = (Get-Date).AddMinutes(12); $s = 'loading'
        while ((Get-Date) -lt $deadline) {
            if (Halted) { throw (Guard-Problem) }
            $s = GuestLine state
            if ($s -notlike 'loading*') { break }
            Start-Sleep -Seconds 2
        }
        $r.state_after_load = $s; Note $s
        if ($s -notlike 'ready*') { throw "did not load: $s" }
        $r.loaded = $true; $r.load_s = [int]((Get-Date) - $l0).TotalSeconds
        Start-Process -WindowStyle Hidden wsl.exe -ArgumentList '-d', $script:name, '-u', 'root', '--exec', '/usr/bin/env', "MOE_LOGS=$(ToWsl $out)", '/bin/bash', "$(ToWsl $here)/guest.sh", 'sample', $id
        Guest bench $id "$($e.prompt_tokens)" $e.effort
        $r.passed = ($script:rc -eq 0)
        if ($e.long_tokens) { Guest bench "$id-long" "$($e.long_tokens)" $e.effort; $r.long_passed = ($script:rc -eq 0) }
        if ($e.soak) { Guest soak $id $e.effort; $r.soak_ran = ($script:rc -eq 0) }
        $r.state_after_tests = GuestLine state; Note $r.state_after_tests
    } catch { $r.error = $_.Exception.Message; Warn $r.error }
    finally { Stop-Guest; Restore-Config }
    $r.disk_untouched = -not $script:unsafe
    if (Test-Path "$out\STOPPED.txt") { $r.watchdog = "$(Get-Content "$out\STOPPED.txt" -First 1)"; Move-Item -Force "$out\STOPPED.txt" "$out\$id-STOPPED.txt" }
    try {
        $rows = @(Import-Csv "$out\windows.csv" | Where-Object { [datetime]$_.time -ge $t0 })
        foreach ($k in 'commit_used_gb', 'gpu_dedicated_mib', 'gpu_shared_mib') { $r["peak_$k"] = ($rows | ForEach-Object { [double]::Parse($_.$k, [Globalization.CultureInfo]::InvariantCulture) } | Measure-Object -Maximum).Maximum }
        foreach ($k in 'c_free_gb', 'ram_free_gb') { $r["lowest_$k"] = ($rows | ForEach-Object { [double]::Parse($_.$k, [Globalization.CultureInfo]::InvariantCulture) } | Measure-Object -Minimum).Minimum }
    } catch { Warn 'no Windows samples for this experiment' }
    try {    # the guard's VRAM total is 177 MiB more than ROCm can use, so take that off
        $g = @(Import-Csv (Join-Path $GuardDir 'gpu.csv') | Where-Object { [datetime]$_.time -ge $t0 })
        $r.lowest_vram_free_mib = ($g | ForEach-Object { [int]$_.vram_free_mib } | Measure-Object -Minimum).Minimum - 177
        foreach ($k in 'edge_c', 'hotspot_c', 'mem_c', 'fan_rpm') { $r["peak_$k"] = ($g | ForEach-Object { [int]$_.$k } | Measure-Object -Maximum).Maximum }
    } catch { Warn 'no GPU guard readings for this experiment' }
    if (Halted) { $r.passed = $false; $script:unsafe = Guard-Problem }
    [pscustomobject]$r | ConvertTo-Json | Set-Content -Encoding UTF8 "$out\$id-summary.json"
}

# ---- main ----
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host 'run.ps1: open PowerShell as administrator (attaching a disk to WSL needs it)' -ForegroundColor Red; exit 1
}
if ($here -notmatch '^[A-Za-z]:\\[\w.\\-]+$') { Write-Host "run.ps1: put this folder at a path without spaces, like C:\wsl-moe" -ForegroundColor Red; exit 1 }
$kit = @{}
foreach ($l in Get-Content "$here\config.env") { if ($l -match '^([A-Z0-9_]+)=(.*)$') { $kit[$Matches[1]] = $Matches[2].Trim("'") } }
New-Item -ItemType Directory -Force $out | Out-Null
Start-Transcript -Append -Path "$out\run.log" | Out-Null
$failed = $false
try {
    Say 'Checking Windows'
    $free = FreeGB
    Note "$env:SystemDrive $free GB free (needs $StartGB to start, stops under $FloorGB)"
    $ver = @(& wsl.exe --version); $ver | ForEach-Object { Note $_ }
    if ("$($ver -join ' ')" -notmatch '(\d+)\.(\d+)\.\d+' -or ([int]$Matches[1] * 100 + [int]$Matches[2]) -lt 204) { throw "WSL 2.4 or newer is needed; run 'wsl --update'" }
    Get-CimInstance Win32_VideoController | ForEach-Object { Note "GPU: $($_.Name), driver $($_.DriverVersion)" }
    Get-CimInstance Win32_PageFileUsage | ForEach-Object { Note "page file: $($_.Name) $($_.AllocatedBaseSize) MB" }
    Note "commit (limit, free): $(Commit) GB"
    if (Test-Path -LiteralPath $wslConfig) { if (-not (Test-Path "$out\wslconfig.original")) { Copy-Item -LiteralPath $wslConfig "$out\wslconfig.original" }; Get-Content -LiteralPath $wslConfig | ForEach-Object { Note ".wslconfig: $_" } } else { Note 'no .wslconfig' }
    $null = Find-LinuxDisk
    if ($g = Guard-Problem) { throw $g }
    Note 'GPU guard: running'
    $names = @(& wsl.exe --list --quiet | ForEach-Object { ($_ -replace "`0", '').Trim() } | Where-Object { $_ })
    $script:name = if ($Distro) { $Distro } else { @(@('rdna4-moe', 'Ubuntu-24.04', 'Ubuntu-22.04', 'Ubuntu') | Where-Object { $names -contains $_ })[0] }
    Note $(if ($script:name -and $names -contains $script:name) { "Ubuntu: $($script:name)" } else { 'Ubuntu: none, a small one called rdna4-moe will be installed' })
    if ($free -lt $StartGB) { throw "$free GB free on $env:SystemDrive is too little" }
    if (-not $Check) {
        if (-not $script:name -or $names -notcontains $script:name) {
            $script:name = 'rdna4-moe'
            Say 'Installing a small Ubuntu 24.04 (about 2 GB)'
            & wsl.exe --install Ubuntu-24.04 --name $script:name --no-launch | Out-Host
            if (@(& wsl.exe --list --quiet | ForEach-Object { ($_ -replace "`0", '').Trim() }) -notcontains $script:name) { throw 'the Ubuntu install did not finish; if Windows asks for a restart, restart and run this again' }
        }
        $qpath = if ([IO.Path]::IsPathRooted($Queue)) { $Queue } else { Join-Path $here $Queue }
        $list = Get-Content -Raw $qpath | ConvertFrom-Json
        $script:watch = Start-Process -PassThru -WindowStyle Hidden powershell.exe -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "$here\watch.ps1", '-Distro', $script:name, '-Out', $out, '-MinDiskGB', $FloorGB, '-ParentId', $PID
        foreach ($e in $list) {
            if ($Only.Count -and $Only -notcontains $e.id) { continue }
            if (Test-Path "$out\$($e.id)-summary.json") { Note "$($e.id): already done"; continue }
            Run-Experiment $e
            if ($script:unsafe) { throw "queue stopped: $($script:unsafe)" }
        }
        'finished' | Set-Content "$out\finished.txt"
    }
} catch { $failed = $true; Write-Host "run.ps1: $($_.Exception.Message)" -ForegroundColor Red }
finally {
    if (-not $Check) { Say 'Cleaning up'; Stop-Guest; Restore-Config }
    if ($script:watch -and -not $script:watch.HasExited) { $script:watch.Kill() }
    Note "$env:SystemDrive $(FreeGB) GB free now. Results: $out"
    try { Stop-Transcript | Out-Null } catch { }
}
if ($failed) { exit 1 }
