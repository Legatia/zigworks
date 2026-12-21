param([string]$Do, [int]$AppPid = 0, [int]$HarnessPid = 0, [int]$Seconds = 60, [string]$Show = "show", [string]$Dir = "")
# Helpers for measure-windows.sh (Windows PowerShell 5 or later):
#   -Do sample  -AppPid P -HarnessPid H -Seconds N
#        the desk app's process tree (the app, WebView2's browser and every
#        process under it) over N seconds: CPU time used as a share of one
#        core, the GPU engines' use (mean of a sample every 5 s), private
#        memory and working set at the end, the processes counted; and
#        harness's own CPU. One line: key=value, tab-separated.
#   -Do window  -AppPid P -Show show|min    the app's own window, shown or minimized
#   -Do portrait -Dir D    a drawn portrait (no one's photo) and its eyes-closed
#        twin as a pack: D/avatar.ini, D/still.png, D/closed.png
#   -Do answers -Dir FILE    the open items of a desk state (JSON): "ID KEY"
#   -Do machine    the processor, the graphics and the memory, one line each

$ErrorActionPreference = "Stop"

function TreeIds([int]$root) {
  $all = Get-CimInstance Win32_Process | Select-Object ProcessId, ParentProcessId
  $ids = New-Object System.Collections.Generic.HashSet[int]
  [void]$ids.Add($root)
  $grew = $true
  while ($grew) {
    $grew = $false
    foreach ($p in $all) {
      if ($ids.Contains([int]$p.ParentProcessId) -and -not $ids.Contains([int]$p.ProcessId)) { [void]$ids.Add([int]$p.ProcessId); $grew = $true }
    }
  }
  return ,$ids
}
function CpuOf($ids) {
  $t = @{}
  foreach ($id in $ids) { $p = Get-Process -Id $id -ErrorAction SilentlyContinue; if ($p) { $t[$id] = $p.TotalProcessorTime.TotalSeconds } }
  return $t
}
function GpuOf($ids) {
  $sum = 0.0
  try {
    $c = Get-Counter '\GPU Engine(*)\Utilization Percentage' -ErrorAction Stop
    foreach ($s in $c.CounterSamples) {
      if ($s.InstanceName -match '^pid_(\d+)_') { if ($ids.Contains([int]$Matches[1])) { $sum += $s.CookedValue } }
    }
  } catch {}
  return $sum
}

if ($Do -eq "sample") {
  $ids = TreeIds $AppPid
  $c0 = CpuOf $ids
  $h0 = (Get-Process -Id $HarnessPid).TotalProcessorTime.TotalSeconds
  $steps = [Math]::Max(1, [int]($Seconds / 5))
  $gpu = @()
  $t0 = [Diagnostics.Stopwatch]::StartNew()
  for ($i = 0; $i -lt $steps; $i++) { Start-Sleep -Seconds 5; $gpu += (GpuOf $ids) }
  $c1 = CpuOf $ids
  $h1 = (Get-Process -Id $HarnessPid).TotalProcessorTime.TotalSeconds
  $span = $t0.Elapsed.TotalSeconds
  $cpu = 0.0
  foreach ($k in $c1.Keys) { if ($c0.ContainsKey($k)) { $cpu += $c1[$k] - $c0[$k] } }
  $priv = 0; $ws = 0; $n = 0
  foreach ($id in $ids) { $p = Get-Process -Id $id -ErrorAction SilentlyContinue; if ($p) { $priv += $p.PrivateMemorySize64; $ws += $p.WorkingSet64; $n++ } }
  $g = ($gpu | Measure-Object -Average).Average
  $inv = [Globalization.CultureInfo]::InvariantCulture
  "processes={0}`tcpu_core_pct={1}`tgpu_pct={2}`tprivate_mib={3}`tworking_mib={4}`tharness_cpu_core_pct={5}`tseconds={6}" -f $n, (100 * $cpu / $span).ToString("0.00", $inv), $g.ToString("0.00", $inv), ($priv / 1MB).ToString("0.0", $inv), ($ws / 1MB).ToString("0.0", $inv), (100 * ($h1 - $h0) / $span).ToString("0.00", $inv), $span.ToString("0.0", $inv)
  exit 0
}

if ($Do -eq "window") {
  Add-Type @"
using System; using System.Runtime.InteropServices; using System.Text;
public static class DeskWin {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc f, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
}
"@
  $script:found = [IntPtr]::Zero
  [DeskWin]::EnumWindows({ param($h, $l)
    $p = [uint32]0; [void][DeskWin]::GetWindowThreadProcessId($h, [ref]$p)
    if ($p -eq [uint32]$AppPid) {
      $sb = New-Object System.Text.StringBuilder 128; [void][DeskWin]::GetClassName($h, $sb, 128)
      $cls = $sb.ToString()
      if ($cls -like "harness-desk-*" -and $cls -ne "harness-desk-float" -and $cls -ne "harness-desk-key") { $script:found = $h }
    }
    return $true }, [IntPtr]::Zero) | Out-Null
  if ($script:found -eq [IntPtr]::Zero) { "no window"; exit 1 }
  [void][DeskWin]::ShowWindow($script:found, $(if ($Show -eq "min") { 6 } else { 9 }))
  "ok"
  exit 0
}

if ($Do -eq "portrait") {
  Add-Type -AssemblyName System.Drawing
  New-Item -ItemType Directory -Force -Path $Dir | Out-Null
  foreach ($closed in @($false, $true)) {
    $bmp = New-Object System.Drawing.Bitmap 480, 480
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = "AntiAlias"
    $bg = New-Object System.Drawing.Drawing2D.LinearGradientBrush((New-Object System.Drawing.Point 0, 0), (New-Object System.Drawing.Point 0, 480), [System.Drawing.Color]::FromArgb(40, 52, 78), [System.Drawing.Color]::FromArgb(78, 95, 125))
    $g.FillRectangle($bg, 0, 0, 480, 480)
    $g.FillPolygon((New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(58, 74, 110))), [System.Drawing.Point[]]@((New-Object System.Drawing.Point 0, 480), (New-Object System.Drawing.Point 180, 360), (New-Object System.Drawing.Point 300, 360), (New-Object System.Drawing.Point 480, 480)))
    $g.FillRectangle((New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(214, 170, 140))), 202, 290, 76, 90)
    $g.FillEllipse((New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(226, 184, 152))), 135, 75, 210, 260)
    $g.FillPie((New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(62, 44, 34))), 135, 72, 210, 160, 180, 180)
    if ($closed) {
      $pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(90, 60, 50)), 4
      $g.DrawLine($pen, 184, 208, 216, 208); $g.DrawLine($pen, 264, 208, 296, 208)
    } else {
      foreach ($ex in @(200, 280)) {
        $g.FillEllipse([System.Drawing.Brushes]::White, $ex - 16, 196, 32, 18)
        $g.FillEllipse((New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(50, 70, 90))), $ex - 6, 199, 12, 12)
      }
    }
    $g.DrawArc((New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(150, 80, 80)), 4), 212, 250, 56, 30, 20, 140)
    $g.Dispose()
    $bmp.Save((Join-Path $Dir $(if ($closed) { "closed.png" } else { "still.png" })), [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
  }
  Set-Content -Path (Join-Path $Dir "avatar.ini") -Value "[avatar]`nstill = still.png`nclosed = closed.png" -Encoding ascii
  "ok"
  exit 0
}

if ($Do -eq "answers") {
  # each open item of the desk's state (JSON in -Dir, a file): its id and the
  # key of its last choice, one line each
  $d = Get-Content -Raw -Path $Dir | ConvertFrom-Json
  foreach ($it in $d.items) { $ch = @($it.choices); if ($ch.Count -gt 0) { "{0} {1}" -f $it.id, $ch[$ch.Count - 1].key } }
  exit 0
}

if ($Do -eq "machine") {
  "cpu=" + (Get-CimInstance Win32_Processor | Select-Object -First 1).Name.Trim()
  "gpu=" + ((Get-CimInstance Win32_VideoController | ForEach-Object { $_.Name }) -join "; ")
  "memory_bytes=" + (Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory
  "cores=" + $env:NUMBER_OF_PROCESSORS
  "webview2=" + ((Get-ItemProperty 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}' -ErrorAction SilentlyContinue).pv)
  exit 0
}

"unknown -Do $Do"
exit 2
