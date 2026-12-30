# GPU safety cutoff. Logs temperature, fan and VRAM every 2 seconds and shuts WSL down if the card runs hot, the fan
# doesn't follow, the sensors can't be read, or less than -MinFreeMiB of VRAM stays free. After a stop it writes
# HALTED.txt and keeps WSL off until that file is removed.
param([string]$Dir = $PSScriptRoot, [int]$MaxEdge = 90, [int]$MaxHotspot = 100, [int]$MaxMem = 100, [int]$FanFrom = 65, [int]$MinFreeMiB = 2048)
Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
public static class Adl {
  public delegate IntPtr Al(int n);
  static Al al = n => Marshal.AllocHGlobal(n);
  static IntPtr ctx = IntPtr.Zero;
  [DllImport("atiadlxx.dll")] static extern int ADL2_Main_Control_Create(Al a, int c, out IntPtr ctx);
  [DllImport("atiadlxx.dll")] static extern int ADL2_Adapter_NumberOfAdapters_Get(IntPtr ctx, out int n);
  [DllImport("atiadlxx.dll")] static extern int ADL2_New_QueryPMLogData_Get(IntPtr ctx, int i, IntPtr o);
  // edge, hotspot, memory (C), fan (rpm), load (%); highest over the entries of the card with a fan. null if unreadable
  public static int[] Read() {
    if (ctx == IntPtr.Zero && ADL2_Main_Control_Create(al, 1, out ctx) != 0) return null;
    int n; if (ADL2_Adapter_NumberOfAdapters_Get(ctx, out n) != 0) return null;
    int[] ids = { 8, 27, 9, 14, 19 }; int[] best = null; IntPtr p = Marshal.AllocHGlobal(8192);
    for (int i = 0; i < n; i++) {
      for (int k = 0; k < 8192; k += 4) Marshal.WriteInt32(p, k, 0);
      if (ADL2_New_QueryPMLogData_Get(ctx, i, p) != 0 || Marshal.ReadInt32(p, 4 + 14 * 8) == 0) continue;
      if (best == null) best = new int[5];
      for (int q = 0; q < 5; q++) best[q] = Math.Max(best[q], Marshal.ReadInt32(p, 8 + ids[q] * 8));
    }
    Marshal.FreeHGlobal(p); return best; } }
'@
$total = 0
Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\0*' -ErrorAction SilentlyContinue |
    ForEach-Object { $q = [int64]$_.'HardwareInformation.qwMemorySize'; if ($q -gt $total) { $total = $q } }
$csv = Join-Path $Dir 'gpu.csv'; $halt = Join-Path $Dir 'HALTED.txt'
if (-not (Test-Path $csv)) { 'time,edge_c,hotspot_c,mem_c,fan_rpm,load_pct,vram_free_mib' | Set-Content -Encoding ASCII $csv }
$bad = 0
while ($true) {
    $r = [Adl]::Read(); $free = -1; $why = $null
    try { $free = [int](($total - ((Get-Counter '\GPU Adapter Memory(*)\Dedicated Usage' -ErrorAction Stop).CounterSamples | Measure-Object CookedValue -Maximum).Maximum) / 1MB) } catch { }
    if (-not $r) { $why = 'GPU sensors unreadable' }
    elseif ($r[0] -ge $MaxEdge -or $r[1] -ge $MaxHotspot -or $r[2] -ge $MaxMem) { $why = "too hot: edge $($r[0]) C, hotspot $($r[1]) C, memory $($r[2]) C" }
    elseif ($r[0] -ge $FanFrom -and $r[3] -lt 300) { $why = "fan at $($r[3]) rpm with the GPU at $($r[0]) C" }
    elseif ($total -le 0 -or $free -lt 0) { $why = 'VRAM use unreadable' }
    elseif ($free -lt $MinFreeMiB) { $why = "only $free MiB of VRAM free, under $MinFreeMiB" }
    if ($r) { '{0:s},{1},{2},{3},{4},{5},{6}' -f (Get-Date), $r[0], $r[1], $r[2], $r[3], $r[4], $free | Add-Content -Encoding ASCII $csv }
    if ($why) { $bad++ } else { $bad = 0 }
    if ($bad -ge 3 -and -not (Test-Path $halt)) { "$(Get-Date -Format s) $why" | Set-Content -Encoding ASCII $halt }
    if (Test-Path $halt) { if (Get-Process vmmem* -ErrorAction SilentlyContinue) { & wsl.exe --shutdown } }
    Start-Sleep -Milliseconds 1500
}
