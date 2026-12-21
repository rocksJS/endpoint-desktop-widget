$ErrorActionPreference = 'SilentlyContinue'
$startup = [Environment]::GetFolderPath('Startup')
$lnkPath = Join-Path $startup 'OpenCode Login Widget.lnk'
if (Test-Path -LiteralPath $lnkPath) {
    Remove-Item -LiteralPath $lnkPath -Force
}

$settingsDir = Join-Path $env:APPDATA 'OpenCodeWidget'
$pidFile = Join-Path $settingsDir 'widget.pid'
if (Test-Path -LiteralPath $pidFile) {
    $widgetPid = (Get-Content -LiteralPath $pidFile -Raw).Trim()
    if ($widgetPid -match '^\d+$') {
        $proc = Get-CimInstance Win32_Process -Filter ('ProcessId=' + $widgetPid)
        if ($proc -and $proc.CommandLine -like '*widget.ps1*') {
            Stop-Process -Id ([int]$widgetPid) -Force
        }
    }
}
Remove-Item -LiteralPath $pidFile -Force
Write-Host 'Autostart shortcut removed; widget stopped.'
