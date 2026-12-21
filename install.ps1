$ErrorActionPreference = 'Stop'
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$vbs = Join-Path $dir 'start-widget.vbs'
if (-not (Test-Path -LiteralPath $vbs)) {
    throw 'start-widget.vbs not found next to install.ps1'
}

$startup = [Environment]::GetFolderPath('Startup')
$wscript = Join-Path $env:SystemRoot 'System32\wscript.exe'
$ws = New-Object -ComObject WScript.Shell
$lnkPath = Join-Path $startup 'OpenCode Login Widget.lnk'
$lnk = $ws.CreateShortcut($lnkPath)
$lnk.TargetPath = $wscript
$lnk.Arguments = '"' + $vbs + '"'
$lnk.WorkingDirectory = $dir
$lnk.Description = 'OpenCode Login Widget'
$lnk.Save()

Start-Process -FilePath $wscript -ArgumentList ('"' + $vbs + '"')
Write-Host 'Autostart shortcut created:'
Write-Host "  $lnkPath"
Write-Host 'Widget started.'
