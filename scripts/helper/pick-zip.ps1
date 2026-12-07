# Asks for a .zip with Windows' own file dialog and writes the chosen path to
# $Out (empty when cancelled). Run by the dashboard's server as its own process,
# so the dashboard keeps answering while the dialog is open.
param([string]$Out, [string]$Folder)
Add-Type -AssemblyName System.Windows.Forms
$d = New-Object System.Windows.Forms.OpenFileDialog
$d.Title = 'Import a site'
$d.Filter = 'Exported site (*.zip)|*.zip'
if ($Folder -and (Test-Path -LiteralPath $Folder)) { $d.InitialDirectory = $Folder }
# An invisible owner that stays on top brings the dialog in front of the dashboard.
$f = New-Object System.Windows.Forms.Form -Property @{ TopMost = $true; ShowInTaskbar = $false; Opacity = 0; StartPosition = 'CenterScreen'; Width = 1; Height = 1 }
$f.Show(); $f.Activate()
$picked = if ($d.ShowDialog($f) -eq 'OK') { $d.FileName } else { '' }
$f.Dispose()
[IO.File]::WriteAllText($Out, $picked, (New-Object Text.UTF8Encoding $false))
