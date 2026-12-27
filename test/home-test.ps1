# Runs the real StreamTV on Windows and checks that Home closes the app that was open, and
# nothing else. Run by .github/workflows/windows-test.yml, after `npm run build`.
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
Add-Type @'
using System; using System.Text; using System.Runtime.InteropServices;
public static class K {
  [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
  [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  public static string Front() { StringBuilder s = new StringBuilder(300); GetWindowText(GetForegroundWindow(), s, 300); return s.ToString(); }
  public static void Press(params byte[] keys) {
    foreach (byte k in keys) keybd_event(k, 0, 0, UIntPtr.Zero);
    System.Threading.Thread.Sleep(40);
    for (int i = keys.Length - 1; i >= 0; i--) keybd_event(keys[i], 0, 2, UIntPtr.Zero);
  }
}
'@
$script:failed = 0
function Check($what, $ok) {
  if ($ok) { Write-Host "PASS  $what" } else { Write-Host "FAIL  $what   (on screen: '$([K]::Front())')"; $script:failed++ }
}
function WaitFor([scriptblock]$test, $seconds = 20) {
  $end = (Get-Date).AddSeconds($seconds)
  while ((Get-Date) -lt $end) { if (& $test) { return $true }; Start-Sleep -Milliseconds 200 }
  return $false
}
function Dummy($title, [switch]$Stubborn) {
  $a = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSScriptRoot\dummy-app.ps1`" -Title `"$title`""
  if ($Stubborn) { $a += ' -Stubborn' }
  Start-Process powershell.exe -ArgumentList $a -PassThru
}
function CtrlShift($vk) { [K]::Press(0x11, 0x10, $vk) }

$notepad = (Get-StartApps | Where-Object Name -eq 'Notepad' | Select-Object -First 1).AppID
Write-Host "Notepad is: $notepad"
$data = Join-Path $env:APPDATA 'StreamTV'
New-Item -ItemType Directory -Force $data | Out-Null
$tile = @{ id = 'app:n'; kind = 'app'; name = 'Notepad'; appId = $notepad }
[IO.File]::WriteAllText("$data\launcher.json", (@{ tiles = @($tile); view = 'grid' } | ConvertTo-Json -Depth 5))

# Open before StreamTV: Home must leave this one alone.
$bystander = Dummy 'Bystander'
[void](WaitFor { [K]::Front() -eq 'Bystander' })

$exe = Get-ChildItem "$root\release\win-unpacked\StreamTV.exe"
$tv = Start-Process $exe.FullName -PassThru
Check 'StreamTV starts and takes the screen' (WaitFor { [K]::Front() -eq 'StreamTV' } 40)
Start-Sleep 8 # the helper compiles itself

function OpenNotepad {
  [K]::Press(0x0D)
  WaitFor { (Get-Process notepad -ErrorAction SilentlyContinue) -and [K]::Front() -match 'Notepad' }
}
function NoNotepad { WaitFor { -not (Get-Process notepad -ErrorAction SilentlyContinue) } 8 }

Check 'OK opens the app' (OpenNotepad)
CtrlShift 0x48
Check 'Ctrl+Shift+H brings StreamTV back' (WaitFor { [K]::Front() -eq 'StreamTV' } 5)
Check 'Ctrl+Shift+H closes the app' (NoNotepad)

Start-Sleep 1
Check 'the app opens again afterwards' (OpenNotepad)
[K]::Press(0xAC)
Check 'Browser Home brings StreamTV back' (WaitFor { [K]::Front() -eq 'StreamTV' } 5)
Check 'Browser Home closes the app' (NoNotepad)

Start-Sleep 1
Check 'the app opens a third time' (OpenNotepad)
CtrlShift 0x4B
Check 'the remote keyboard opens over it' (WaitFor { [K]::Front() -eq 'StreamTV keyboard' } 5)
[K]::Press(0xAC)
Check 'Home from the remote keyboard closes the app under it' (NoNotepad)
Check 'Home from the remote keyboard brings StreamTV back' (WaitFor { [K]::Front() -eq 'StreamTV' } 5)

Start-Sleep 1
Check 'the app opens a fourth time' (OpenNotepad)
$stubborn = Dummy 'Stubborn' -Stubborn
Check 'an app that hides instead of closing is on screen' (WaitFor { [K]::Front() -eq 'Stubborn' })
$ping = @(Get-CimInstance Win32_Process -Filter "Name='ping.exe'" | Where-Object ParentProcessId -eq $stubborn.Id)
Check 'it has a child process' ($ping.Count -eq 1)
CtrlShift 0x48
Check 'Home ends an app that only hides itself' (WaitFor { $stubborn.HasExited } 8)
Check 'and what it started' (WaitFor { -not (Get-Process -Id $ping[0].ProcessId -ErrorAction SilentlyContinue) } 5)
Check 'and the app behind it' (NoNotepad)

Check 'an app from before StreamTV is still running' (-not $bystander.HasExited)
Check 'Windows Explorer is still running' ([bool](Get-Process explorer -ErrorAction SilentlyContinue))
Check 'StreamTV is still running' (-not $tv.HasExited)

$bystander, $tv | Where-Object { -not $_.HasExited } | ForEach-Object { taskkill /PID $_.Id /T /F | Out-Null }
if ($script:failed) { Write-Host "$script:failed failed"; exit 1 }
Write-Host 'All passed'
exit 0
