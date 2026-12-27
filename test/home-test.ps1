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
# A stand-in app. "stubborn" hides instead of closing, like apps that keep playing from the
# notification area, and starts another program that has to be ended with it.
$dummy = Join-Path $env:TEMP 'streamtv-dummy.exe'
Add-Type -OutputAssembly $dummy -OutputType WindowsApplication -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System; using System.Diagnostics; using System.Windows.Forms;
static class Dummy {
  [STAThread] static void Main(string[] a) {
    Form f = new Form(); f.Text = a[0]; f.Width = 500; f.Height = 300;
    f.Shown += delegate { f.Activate(); };
    if (a.Length > 1) {
      ProcessStartInfo i = new ProcessStartInfo("ping.exe", "-t 127.0.0.1"); i.UseShellExecute = false; i.CreateNoWindow = true;
      Process.Start(i);
      f.FormClosing += delegate (object s, FormClosingEventArgs e) { e.Cancel = true; f.Hide(); };
    }
    Application.Run(f);
  }
}
'@
function Dummy($title, $kind) { Start-Process $dummy -ArgumentList (@($title, $kind) | Where-Object { $_ }) -PassThru }
function CtrlShift($vk) { [K]::Press(0x11, 0x10, $vk) }

$notepad = (Get-StartApps | Where-Object Name -eq 'Notepad' | Select-Object -First 1).AppID
Write-Host "Notepad is: $notepad"
$data = Join-Path $env:APPDATA 'StreamTV'
New-Item -ItemType Directory -Force $data | Out-Null
$tile = @{ id = 'app:n'; kind = 'app'; name = 'Notepad'; appId = $notepad }
$site = @{ id = 'web:e'; kind = 'web'; name = 'Example'; url = 'https://example.com' }
[IO.File]::WriteAllText("$data\launcher.json", (@{ tiles = @($tile, $site); view = 'grid' } | ConvertTo-Json -Depth 5))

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
$stubborn = Dummy 'Stubborn' 'stubborn'
Check 'an app that hides instead of closing is on screen' (WaitFor { [K]::Front() -eq 'Stubborn' })
$ping = @(Get-CimInstance Win32_Process -Filter "Name='ping.exe'" | Where-Object ParentProcessId -eq $stubborn.Id)
Check 'it has a child process' ($ping.Count -eq 1)
CtrlShift 0x48
Start-Sleep -Milliseconds 700
Check 'the app was asked to close first, and only hid' (-not $stubborn.HasExited)
Check 'Home ends an app that only hides itself' (WaitFor { $stubborn.HasExited } 8)
Check 'and what it started' (WaitFor { -not (Get-Process -Id $ping[0].ProcessId -ErrorAction SilentlyContinue) } 5)
Check 'and the app behind it' (NoNotepad)

# The second tile is a website.
function Edge { Get-CimInstance Win32_Process -Filter "Name='msedge.exe'" | Where-Object CommandLine -match 'edge-profile' }
Start-Sleep 1
[K]::Press(0x27)
Start-Sleep -Milliseconds 300
[K]::Press(0x0D)
Check 'a website opens' (WaitFor { (Edge) -and [K]::Front() -ne 'StreamTV' })
Start-Sleep 1
[K]::Press(0xAC)
Check 'Home closes the website' (WaitFor { -not (Edge) } 8)
Check 'Home from a website brings StreamTV back' (WaitFor { [K]::Front() -eq 'StreamTV' } 5)

Check 'an app from before StreamTV is still running' (-not $bystander.HasExited)
Check 'Windows Explorer is still running' ([bool](Get-Process explorer -ErrorAction SilentlyContinue))
Check 'StreamTV is still running' (-not $tv.HasExited)

$bystander, $tv | Where-Object { -not $_.HasExited } | ForEach-Object { taskkill /PID $_.Id /T /F | Out-Null }
if ($script:failed) { Write-Host "$script:failed failed"; exit 1 }
Write-Host 'All passed'
exit 0
