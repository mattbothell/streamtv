# A stand-in app for home-test.ps1. -Stubborn hides instead of closing, like apps that keep
# playing from the notification area.
param([string]$Title, [switch]$Stubborn)
Add-Type -AssemblyName System.Windows.Forms
$f = New-Object System.Windows.Forms.Form
$f.Text = $Title
$f.Width = 500; $f.Height = 300
if ($Stubborn) {
  # A child process too: ending the app has to end what it started.
  Start-Process ping.exe -ArgumentList '-t', '127.0.0.1' -NoNewWindow
  $f.add_FormClosing({ param($s, $e) $e.Cancel = $true; $s.Hide() })
}
$f.add_Shown({ $f.Activate() })
[System.Windows.Forms.Application]::Run($f)
