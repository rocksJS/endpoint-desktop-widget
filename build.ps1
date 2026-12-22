$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$fw = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319'
$csc = Join-Path $fw 'csc.exe'
if (-not (Test-Path -LiteralPath $csc)) {
    $fw = Join-Path $env:SystemRoot 'Microsoft.NET\Framework\v4.0.30319'
    $csc = Join-Path $fw 'csc.exe'
}
if (-not (Test-Path -LiteralPath $csc)) {
    throw 'C# compiler (.NET Framework 4.x csc.exe) not found'
}

$dist = Join-Path $root 'dist'
if (-not (Test-Path -LiteralPath $dist)) { New-Item -ItemType Directory -Path $dist -Force | Out-Null }
$out = Join-Path $dist 'EndpointDesktopWidget.exe'
$src = Join-Path $root 'src\Widget.cs'
$icon = Join-Path $root 'app.ico'

$wpf = Join-Path $fw 'WPF'
$refs = @(
    (Join-Path $wpf 'PresentationFramework.dll'),
    (Join-Path $wpf 'PresentationCore.dll'),
    (Join-Path $wpf 'WindowsBase.dll'),
    (Join-Path $fw 'System.Xaml.dll'),
    (Join-Path $fw 'System.Windows.Forms.dll'),
    (Join-Path $fw 'System.Drawing.dll'),
    (Join-Path $fw 'System.Web.Extensions.dll'),
    (Join-Path $fw 'System.Core.dll')
)
foreach ($r in $refs) {
    if (-not (Test-Path -LiteralPath $r)) { throw "Reference assembly not found: $r" }
}

$cscArgs = @(
    '/nologo',
    '/target:winexe',
    '/platform:anycpu',
    '/optimize+',
    '/debug-',
    ('/out:' + $out)
)
if (Test-Path -LiteralPath $icon) { $cscArgs += ('/win32icon:' + $icon) }
$cscArgs += @(
    ('/resource:' + (Join-Path $root 'widget.xaml') + ',Widget.xaml'),
    ('/resource:' + (Join-Path $root 'endpoint-dialog.xaml') + ',EndpointDialog.xaml')
)
foreach ($r in $refs) { $cscArgs += ('/r:' + $r) }
$cscArgs += $src

& $csc @cscArgs
if ($LASTEXITCODE -ne 0) { throw "csc failed with exit code $LASTEXITCODE" }
if (-not (Test-Path -LiteralPath $out)) { throw 'Build did not produce exe' }

$item = Get-Item -LiteralPath $out
Write-Host ("Built {0} ({1:N0} bytes)" -f $item.FullName, $item.Length)
