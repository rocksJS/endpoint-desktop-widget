#requires -Version 5.0
# OpenCode Login Widget - transparent desktop widget for Windows 10/11.
# ASCII-only on purpose: all Cyrillic UI text lives in widget.xaml (UTF-8).

$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$settingsDir = Join-Path $env:APPDATA 'OpenCodeWidget'
if (-not (Test-Path -LiteralPath $settingsDir)) {
    New-Item -ItemType Directory -Path $settingsDir -Force | Out-Null
}
$logFile = Join-Path $settingsDir 'widget.log'
$settingsFile = Join-Path $settingsDir 'settings.json'
$endpointsFile = Join-Path $settingsDir 'endpoints.json'
$pidFile = Join-Path $settingsDir 'widget.pid'

try {
    if ((Test-Path -LiteralPath $logFile) -and ((Get-Item -LiteralPath $logFile).Length -gt 200KB)) {
        Remove-Item -LiteralPath $logFile -Force
    }
} catch { }

function Write-Log([string]$message) {
    try {
        $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $message
        Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8
    } catch { }
}

# Single instance.
$mutex = $null
$createdNew = $false
try {
    $mutex = New-Object System.Threading.Mutex($true, 'Local\OpenCodeLoginWidget', [ref]$createdNew)
} catch {
    Write-Log "mutex error: $_"
    $createdNew = $true
}
if (-not $createdNew) { exit 0 }

# Load WPF and Win32 helpers.
Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Net.WebSockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public static class Native
{
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr FindWindowEx(IntPtr hWndParent, IntPtr hWndChildAfter, string lpszClass, string lpszWindow);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
    [DllImport("user32.dll")] public static extern IntPtr GetParent(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll")] public static extern int GetSystemMetrics(int nIndex);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW", CharSet = CharSet.Unicode)] public static extern IntPtr GetWindowLongPtr(IntPtr hWnd, int nIndex);
    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW", CharSet = CharSet.Unicode)] public static extern IntPtr SetWindowLongPtr(IntPtr hWnd, int nIndex, IntPtr dwNewLong);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);

    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }

    public static IntPtr GetDesktopListView()
    {
        // The desktop icon list lives inside SHELLDLL_DefView (inside Progman
        // or a top-level WorkerW, depending on the Windows build).
        IntPtr result = IntPtr.Zero;
        EnumWindows(delegate(IntPtr top, IntPtr lParam)
        {
            IntPtr defView = FindWindowEx(top, IntPtr.Zero, "SHELLDLL_DefView", null);
            if (defView != IntPtr.Zero)
            {
                IntPtr lv = FindWindowEx(defView, IntPtr.Zero, "SysListView32", null);
                if (lv != IntPtr.Zero)
                {
                    result = lv;
                    return false;
                }
            }
            return true;
        }, IntPtr.Zero);
        return result;
    }

    public static bool AttachToDesktop(IntPtr hwnd, IntPtr listView)
    {
        if (listView == IntPtr.Zero) return false;
        // WS_POPUP is required for the owner window to take effect.
        long style = GetWindowLongPtr(hwnd, -16).ToInt64() | 0x80000000L;
        SetWindowLongPtr(hwnd, -16, new IntPtr(style));
        // No-activate tool window: clicking it must not activate/raise it over
        // other apps, and it must stay out of Alt+Tab and the taskbar.
        long ex = GetWindowLongPtr(hwnd, -20).ToInt64();
        ex |= 0x00000080L; // WS_EX_TOOLWINDOW
        ex |= 0x08000000L; // WS_EX_NOACTIVATE
        SetWindowLongPtr(hwnd, -20, new IntPtr(ex));
        // Owner = desktop icon list; inserted right after it in the z-order:
        // above wallpaper and icons, below every normal application window.
        SetWindowLongPtr(hwnd, -8, listView);
        SetWindowPos(hwnd, listView, 0, 0, 0, 0, 0x0013); // NOMOVE | NOSIZE | NOACTIVATE
        return GetParent(hwnd) == listView;
    }
}

public static class EndpointHub
{
    private static readonly object Gate = new object();
    private static readonly Dictionary<string, Watcher> Watchers = new Dictionary<string, Watcher>();

    public static void Sync(string[] ids, string[] urls)
    {
        Dictionary<string, string> wanted = new Dictionary<string, string>();
        if (ids != null && urls != null)
        {
            for (int i = 0; i < ids.Length && i < urls.Length; i++)
            {
                if (!string.IsNullOrEmpty(ids[i]) && !string.IsNullOrEmpty(urls[i]))
                    wanted[ids[i]] = urls[i];
            }
        }
        lock (Gate)
        {
            List<string> toRemove = new List<string>();
            foreach (KeyValuePair<string, Watcher> kv in Watchers)
            {
                string url;
                if (!wanted.TryGetValue(kv.Key, out url) || kv.Value.Url != url)
                    toRemove.Add(kv.Key);
            }
            foreach (string id in toRemove)
            {
                Watchers[id].Stop();
                Watchers.Remove(id);
            }
            foreach (KeyValuePair<string, string> kv in wanted)
            {
                if (!Watchers.ContainsKey(kv.Key))
                {
                    Watcher w = new Watcher(kv.Value);
                    Watchers[kv.Key] = w;
                    w.Start();
                }
            }
        }
    }

    public static int GetState(string id)
    {
        lock (Gate)
        {
            Watcher w;
            if (Watchers.TryGetValue(id, out w)) return w.State;
            return 0;
        }
    }

    public static void StopAll()
    {
        lock (Gate)
        {
            foreach (Watcher w in Watchers.Values) w.Stop();
            Watchers.Clear();
        }
    }

    private sealed class Watcher
    {
        public readonly string Url;
        private readonly CancellationTokenSource cts = new CancellationTokenSource();
        private Thread thread;
        private volatile int state = 0;

        public int State { get { return state; } }

        public Watcher(string url) { Url = url; }

        public void Start()
        {
            thread = new Thread(Run);
            thread.IsBackground = true;
            thread.Name = "OpenCodeWidgetWS";
            thread.Start();
        }

        public void Stop()
        {
            try { cts.Cancel(); } catch { }
        }

        private void Run()
        {
            CancellationToken token = cts.Token;
            while (!token.IsCancellationRequested)
            {
                try
                {
                    using (ClientWebSocket ws = new ClientWebSocket())
                    {
                        ws.Options.KeepAliveInterval = TimeSpan.FromSeconds(20);
                        ws.ConnectAsync(new Uri(Url), token).GetAwaiter().GetResult();
                        byte[] buffer = new byte[8192];
                        while (ws.State == WebSocketState.Open && !token.IsCancellationRequested)
                        {
                            StringBuilder sb = new StringBuilder();
                            WebSocketReceiveResult result;
                            do
                            {
                                result = ws.ReceiveAsync(new ArraySegment<byte>(buffer), token).GetAwaiter().GetResult();
                                if (result.MessageType == WebSocketMessageType.Close)
                                {
                                    try { ws.CloseOutputAsync(WebSocketCloseStatus.NormalClosure, "", CancellationToken.None).GetAwaiter().GetResult(); } catch { }
                                    break;
                                }
                                if (result.MessageType == WebSocketMessageType.Text)
                                    sb.Append(Encoding.UTF8.GetString(buffer, 0, result.Count));
                            } while (!result.EndOfMessage && !token.IsCancellationRequested);

                            if (result.MessageType == WebSocketMessageType.Text)
                            {
                                bool value;
                                if (TryParseBool(sb.ToString(), out value))
                                    state = value ? 1 : -1;
                            }
                        }
                    }
                }
                catch (OperationCanceledException) { break; }
                catch (Exception) { }
                if (!token.IsCancellationRequested)
                {
                    try { token.WaitHandle.WaitOne(3000); } catch { }
                }
            }
        }

        private static bool TryParseBool(string text, out bool value)
        {
            value = false;
            if (text == null) return false;
            string s = text.Trim().Trim('"').Trim().ToLowerInvariant();
            if (s == "true" || s == "1") { value = true; return true; }
            if (s == "false" || s == "0") { value = false; return true; }
            return false;
        }
    }
}
"@

# Per-monitor DPI awareness so Win32 pixels and WPF coordinates line up.
try {
    $ok = [Native]::SetProcessDpiAwarenessContext([IntPtr](-4))
    if (-not $ok) { [void][Native]::SetProcessDPIAware() }
} catch {
    try { [void][Native]::SetProcessDPIAware() } catch { }
}

Write-Log ("start screen={0}x{1} virtual={2}x{3}" -f [Native]::GetSystemMetrics(0), [Native]::GetSystemMetrics(1), [Native]::GetSystemMetrics(78), [Native]::GetSystemMetrics(79))

# Find Python to run status.py.
$script:py = $null
$pyCmd = Get-Command py.exe -ErrorAction SilentlyContinue
if ($pyCmd) {
    $script:py = $pyCmd.Source
} else {
    $pyCmd = Get-Command python.exe -ErrorAction SilentlyContinue
    if ($pyCmd) { $script:py = $pyCmd.Source }
}
if (-not $script:py) { Write-Log 'python launcher not found' }

# Load XAML.
$script:window = $null
try {
    $xamlPath = Join-Path $scriptDir 'widget.xaml'
    $xamlText = [System.IO.File]::ReadAllText($xamlPath, [System.Text.Encoding]::UTF8)
    $xmlReader = New-Object System.Xml.XmlNodeReader ([xml]$xamlText)
    $script:window = [System.Windows.Markup.XamlReader]::Load($xmlReader)
} catch {
    Write-Log "xaml load failed: $_"
    try { if ($mutex) { $mutex.Dispose() } } catch { }
    exit 1
}
$window = $script:window

$script:appDot = $window.FindName('AppDot')
$script:appGlow = $window.FindName('AppGlow')
$script:browserDot = $window.FindName('BrowserDot')
$script:browserGlow = $window.FindName('BrowserGlow')
$script:extraRows = $window.FindName('ExtraRows')
$script:widgetMenu = $window.FindName('WidgetMenu')
$script:menuRefresh = $window.FindName('MenuRefresh')
$script:menuAddEndpoint = $window.FindName('MenuAddEndpoint')
$script:menuRemoveEndpoint = $window.FindName('MenuRemoveEndpoint')
$script:menuExit = $window.FindName('MenuExit')
if (-not $script:appDot -or -not $script:browserDot) {
    Write-Log 'xaml names not found'
    exit 1
}

# Brushes for active / idle / red dots.
$activeBrush = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromArgb(255, 61, 245, 139))
$idleBrush = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromArgb(255, 150, 155, 160))
$redBrush = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromArgb(255, 255, 82, 82))
$greenGlowBrush = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromArgb(255, 57, 255, 136))
$redGlowBrush = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromArgb(255, 255, 77, 77))
$textBrush = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromArgb(245, 255, 255, 255))
$activeBrush.Freeze()
$idleBrush.Freeze()
$redBrush.Freeze()
$greenGlowBrush.Freeze()
$redGlowBrush.Freeze()
$textBrush.Freeze()

# Widget state.
$script:hwnd = [IntPtr]::Zero
$script:listView = [IntPtr]::Zero
$script:dragging = $false
$script:dragMoved = $false
$script:dragCursorX = 0
$script:dragCursorY = 0
$script:dragWinX = 0
$script:dragWinY = 0
$script:posX = 0
$script:posY = 0
$script:endpoints = @()
$script:endpointRows = @{}
$script:lastEndpointStates = @{}

function Get-WindowRectPx([IntPtr]$h) {
    $r = New-Object Native+RECT
    [void][Native]::GetWindowRect($h, [ref]$r)
    return $r
}

function Get-ScreenMetrics {
    [pscustomobject]@{
        VX = [Native]::GetSystemMetrics(76)
        VY = [Native]::GetSystemMetrics(77)
        VW = [Native]::GetSystemMetrics(78)
        VH = [Native]::GetSystemMetrics(79)
        W  = [Native]::GetSystemMetrics(0)
        H  = [Native]::GetSystemMetrics(1)
    }
}

function Get-ClampedPosition([int]$x, [int]$y, [int]$w, [int]$h) {
    $m = Get-ScreenMetrics
    # Allow dragging the widget partly off-screen, but keep at least half of it
    # visible: the hidden part may never exceed half of its width/height.
    $halfW = [int]($w / 2)
    $halfH = [int]($h / 2)
    $minX = $m.VX - $halfW
    $maxX = $m.VX + $m.VW - $halfW
    $minY = $m.VY - $halfH
    $maxY = $m.VY + $m.VH - $halfH
    if ($maxX -lt $minX) { $maxX = $minX }
    if ($maxY -lt $minY) { $maxY = $minY }
    if ($x -lt $minX) { $x = $minX }
    if ($x -gt $maxX) { $x = $maxX }
    if ($y -lt $minY) { $y = $minY }
    if ($y -gt $maxY) { $y = $maxY }
    return @($x, $y)
}

function Set-WindowScreenPosition([int]$x, [int]$y, [switch]$Reanchor) {
    if ($script:hwnd -eq [IntPtr]::Zero) { return }
    # Move only: SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE
    [void][Native]::SetWindowPos($script:hwnd, [IntPtr]::Zero, $x, $y, 0, 0, 0x0015)
    if ($Reanchor -and $script:listView -ne [IntPtr]::Zero) {
        # Insert right after the desktop icon list in the z-order:
        # above wallpaper/icons, below every normal application window.
        # SWP_NOSIZE | SWP_NOMOVE | SWP_NOACTIVATE
        [void][Native]::SetWindowPos($script:hwnd, $script:listView, 0, 0, 0, 0, 0x0013)
    }
}

function Get-SavedPosition {
    if (-not (Test-Path -LiteralPath $settingsFile)) { return $null }
    try {
        $j = Get-Content -LiteralPath $settingsFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -ne $j.x -and $null -ne $j.y) {
            return @([int]$j.x, [int]$j.y)
        }
    } catch { }
    return $null
}

function Save-Position {
    try {
        if ($script:hwnd -eq [IntPtr]::Zero) { return }
        $r = Get-WindowRectPx $script:hwnd
        $json = '{"x":' + $r.Left + ',"y":' + $r.Top + '}'
        [System.IO.File]::WriteAllText($settingsFile, $json, (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        Write-Log "save position failed: $_"
    }
}

function Set-StatusRow($dot, $glow, [bool]$active) {
    if ($active) {
        $dot.Fill = $activeBrush
        $dot.Opacity = 1.0
        $glow.Opacity = 0.55
    } else {
        $dot.Fill = $idleBrush
        $dot.Opacity = 0.5
        $glow.Opacity = 0.0
    }
}

# ---------------------------------------------------------------- endpoints

function Load-Endpoints {
    $script:endpoints = @()
    if (-not (Test-Path -LiteralPath $endpointsFile)) { return }
    try {
        $raw = [System.IO.File]::ReadAllText($endpointsFile, [System.Text.Encoding]::UTF8)
        if (-not $raw.Trim()) { return }
        $data = $raw | ConvertFrom-Json
        $items = @()
        if ($data -is [System.Array]) { $items = $data } elseif ($null -ne $data) { $items = @($data) }
        foreach ($e in $items) {
            if ($null -eq $e -or -not $e.url) { continue }
            $id = [string]$e.id
            if (-not $id) { $id = [guid]::NewGuid().ToString('N') }
            $url = [string]$e.url
            $label = [string]$e.label
            if (-not $label) { $label = $url }
            $script:endpoints += [pscustomobject]@{ id = $id; url = $url; label = $label }
        }
    } catch {
        Write-Log "load endpoints failed: $_"
        $script:endpoints = @()
    }
}

function Save-Endpoints {
    try {
        if ($script:endpoints.Count -eq 0) {
            $json = '[]'
        } else {
            $arr = @($script:endpoints | ForEach-Object {
                [ordered]@{ id = [string]$_.id; url = [string]$_.url; label = [string]$_.label }
            })
            $json = ConvertTo-Json -InputObject $arr -Depth 4
        }
        [System.IO.File]::WriteAllText($endpointsFile, $json, (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        Write-Log "save endpoints failed: $_"
    }
}

function New-EndpointRow([string]$id, [string]$label) {
    if (-not $script:extraRows) { return }
    $row = New-Object System.Windows.Controls.Grid
    $row.Margin = New-Object System.Windows.Thickness(0, 11, 0, 0)
    $col1 = New-Object System.Windows.Controls.ColumnDefinition
    $col1.Width = [System.Windows.GridLength]::Auto
    $col2 = New-Object System.Windows.Controls.ColumnDefinition
    $col2.Width = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
    [void]$row.ColumnDefinitions.Add($col1)
    [void]$row.ColumnDefinitions.Add($col2)

    $dotBox = New-Object System.Windows.Controls.Grid
    $dotBox.Width = 18
    $dotBox.Height = 18
    $dotBox.Margin = New-Object System.Windows.Thickness(0, 0, 10, 0)
    $dotBox.VerticalAlignment = [System.Windows.VerticalAlignment]::Center

    $glow = New-Object System.Windows.Shapes.Ellipse
    $glow.Width = 18
    $glow.Height = 18
    $glow.Fill = $greenGlowBrush
    $glow.Opacity = 0.0
    $glow.IsHitTestVisible = $false
    $blur = New-Object System.Windows.Media.Effects.BlurEffect
    $blur.Radius = 10
    $blur.KernelType = [System.Windows.Media.Effects.KernelType]::Gaussian
    $glow.Effect = $blur

    $dot = New-Object System.Windows.Shapes.Ellipse
    $dot.Width = 9
    $dot.Height = 9
    $dot.Fill = $idleBrush
    $dot.Opacity = 0.5
    $dot.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Center
    $dot.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
    $dot.IsHitTestVisible = $false

    [void]$dotBox.Children.Add($glow)
    [void]$dotBox.Children.Add($dot)
    [void]$row.Children.Add($dotBox)

    $text = New-Object System.Windows.Controls.TextBlock
    $text.Text = $label
    $text.Foreground = $textBrush
    $text.FontSize = 15
    $text.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
    $shadow = New-Object System.Windows.Media.Effects.DropShadowEffect
    $shadow.BlurRadius = 6
    $shadow.ShadowDepth = 0
    $shadow.Direction = 270
    $shadow.Opacity = 1.0
    $shadow.Color = [System.Windows.Media.Colors]::Black
    $text.Effect = $shadow
    [System.Windows.Controls.Grid]::SetColumn($text, 1)
    [void]$row.Children.Add($text)

    [void]$script:extraRows.Children.Add($row)
    $script:endpointRows[$id] = @{ Dot = $dot; Glow = $glow; Row = $row }
}

function Set-EndpointRowState([string]$id, [int]$state) {
    $info = $script:endpointRows[$id]
    if ($null -eq $info) { return }
    if ($state -eq 1) {
        $info.Dot.Fill = $activeBrush
        $info.Dot.Opacity = 1.0
        $info.Glow.Fill = $greenGlowBrush
        $info.Glow.Opacity = 0.55
    } elseif ($state -eq -1) {
        $info.Dot.Fill = $redBrush
        $info.Dot.Opacity = 1.0
        $info.Glow.Fill = $redGlowBrush
        $info.Glow.Opacity = 0.55
    } else {
        $info.Dot.Fill = $idleBrush
        $info.Dot.Opacity = 0.5
        $info.Glow.Opacity = 0.0
    }
}

function Sync-Endpoints {
    $ids = @()
    $urls = @()
    foreach ($ep in $script:endpoints) {
        $ids += [string]$ep.id
        $urls += [string]$ep.url
    }
    try {
        [EndpointHub]::Sync([string[]]$ids, [string[]]$urls)
    } catch {
        Write-Log "endpoint sync failed: $_"
    }
}

function Update-EndpointDots {
    foreach ($ep in $script:endpoints) {
        $id = [string]$ep.id
        $st = 0
        try { $st = [int][EndpointHub]::GetState($id) } catch { }
        $prev = $script:lastEndpointStates[$id]
        if ($null -eq $prev -or [int]$prev -ne $st) {
            if ($st -eq 1) {
                Write-Log ("endpoint {0} -> true" -f $id)
            } elseif ($st -eq -1) {
                Write-Log ("endpoint {0} -> false" -f $id)
            } elseif ($null -ne $prev) {
                Write-Log ("endpoint {0} -> unknown" -f $id)
            }
            $script:lastEndpointStates[$id] = $st
        }
        Set-EndpointRowState $id $st
    }
}

function Build-EndpointRows {
    if (-not $script:extraRows) { return }
    $script:extraRows.Children.Clear()
    $script:endpointRows = @{}
    $script:lastEndpointStates = @{}
    foreach ($ep in $script:endpoints) {
        New-EndpointRow ([string]$ep.id) ([string]$ep.label)
    }
    Sync-Endpoints
    Update-EndpointDots
}

function Add-Endpoint([string]$url, [string]$label) {
    $id = [guid]::NewGuid().ToString('N')
    $script:endpoints += [pscustomobject]@{ id = $id; url = $url; label = $label }
    Save-Endpoints
    New-EndpointRow $id $label
    Sync-Endpoints
    Update-EndpointDots
}

function Remove-Endpoint([string]$id) {
    $script:endpoints = @($script:endpoints | Where-Object { [string]$_.id -ne $id })
    Save-Endpoints
    Build-EndpointRows
    Rebuild-RemoveMenu
}

function Rebuild-RemoveMenu {
    if (-not $script:menuRemoveEndpoint) { return }
    $script:menuRemoveEndpoint.Items.Clear()
    if ($script:endpoints.Count -eq 0) {
        $script:menuRemoveEndpoint.IsEnabled = $false
        return
    }
    $script:menuRemoveEndpoint.IsEnabled = $true
    foreach ($ep in $script:endpoints) {
        $mi = New-Object System.Windows.Controls.MenuItem
        $mi.Header = [string]$ep.label
        $mi.Tag = [string]$ep.id
        $mi.Add_Click({
            param($sender, $e)
            try {
                $id = [string]$sender.Tag
                $found = @($script:endpoints | Where-Object { [string]$_.id -eq $id })
                if ($found.Count -gt 0) { Remove-Endpoint $id }
            } catch { Write-Log "remove endpoint failed: $_" }
        })
        [void]$script:menuRemoveEndpoint.Items.Add($mi)
    }
}

function Show-AddEndpointDialog {
    try {
        $dlgPath = Join-Path $scriptDir 'endpoint-dialog.xaml'
        $dlgText = [System.IO.File]::ReadAllText($dlgPath, [System.Text.Encoding]::UTF8)
        $reader = New-Object System.Xml.XmlNodeReader ([xml]$dlgText)
        $dlg = [System.Windows.Markup.XamlReader]::Load($reader)
    } catch {
        Write-Log "dialog xaml failed: $_"
        return $null
    }
    $script:dlg = $dlg
    $script:dlgUrl = $dlg.FindName('UrlBox')
    $script:dlgLabel = $dlg.FindName('LabelBox')
    $script:dlgError = $dlg.FindName('ErrorText')
    $script:dlgAdd = $dlg.FindName('AddButton')
    $script:dlgTitleBar = $dlg.FindName('TitleBar')
    $script:dlgResult = $null

    if ($script:dlgTitleBar) {
        $script:dlgTitleBar.Add_MouseLeftButtonDown({
            param($sender, $e)
            try { $script:dlg.DragMove() } catch { }
        })
    }
    if ($script:dlgAdd) {
        $script:dlgAdd.Add_Click({
            param($sender, $e)
            try {
                $url = ''
                if ($script:dlgUrl) { $url = ([string]$script:dlgUrl.Text).Trim() }
                $label = ''
                if ($script:dlgLabel) { $label = ([string]$script:dlgLabel.Text).Trim() }
                $uri = $null
                $valid = ($url -match '(?i)^wss?://') -and [System.Uri]::TryCreate($url, [System.UriKind]::Absolute, [ref]$uri)
                if (-not $valid -or ($uri.Scheme -ne 'ws' -and $uri.Scheme -ne 'wss')) {
                    if ($script:dlgError) { $script:dlgError.Visibility = [System.Windows.Visibility]::Visible }
                    return
                }
                if (-not $label) { $label = $url }
                $script:dlgResult = @{ url = $url; label = $label }
                $script:dlg.DialogResult = $true
            } catch {
                Write-Log "dialog add click failed: $_"
                try { $script:dlg.DialogResult = $false } catch { }
            }
        })
    }

    try {
        $dlg.Topmost = $true
        [void]$dlg.ShowDialog()
    } catch {
        Write-Log "dialog show failed: $_"
    }
    try { $dlg.Close() } catch { }
    $result = $script:dlgResult
    $script:dlg = $null
    return $result
}

function Invoke-Status {
    if (-not $script:py) { return $null }
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $script:py
        $psi.Arguments = '-X utf8 "' + (Join-Path $scriptDir 'status.py') + '"'
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $psi.WorkingDirectory = $scriptDir
        $p = [System.Diagnostics.Process]::Start($psi)
        $out = $p.StandardOutput.ReadToEnd()
        $err = $p.StandardError.ReadToEnd()
        if (-not $p.WaitForExit(4000)) {
            try { $p.Kill() } catch { }
            return $null
        }
        if ($p.ExitCode -ne 0) {
            Write-Log ("status exit {0}: {1}" -f $p.ExitCode, $err)
            return $null
        }
        if (-not $out) { return $null }
        return ($out | ConvertFrom-Json)
    } catch {
        Write-Log "status failed: $_"
        return $null
    }
}

function Refresh-Status {
    if ($script:dragging) { return }
    $st = Invoke-Status
    if ($null -eq $st) {
        Set-StatusRow $script:appDot $script:appGlow $false
        Set-StatusRow $script:browserDot $script:browserGlow $false
        return
    }
    $appOk = [bool]$st.app
    $browserOk = [bool]$st.browser
    Set-StatusRow $script:appDot $script:appGlow $appOk
    Set-StatusRow $script:browserDot $script:browserGlow $browserOk
    $script:lastStatus = $st
}

function Ensure-DesktopParent {
    if ($script:hwnd -eq [IntPtr]::Zero -or $script:dragging) { return }
    $needAttach = $false
    if ($script:listView -eq [IntPtr]::Zero -or -not [Native]::IsWindow($script:listView)) {
        $needAttach = $true
    } elseif ([Native]::GetParent($script:hwnd) -ne $script:listView) {
        $needAttach = $true
    }
    if ($needAttach) {
        $lv = [Native]::GetDesktopListView()
        if ($lv -ne [IntPtr]::Zero) {
            $script:listView = $lv
            $attached = [Native]::AttachToDesktop($script:hwnd, $lv)
            if (-not $attached) { Write-Log 'AttachToDesktop failed in timer' }
            Set-WindowScreenPosition $script:posX $script:posY -Reanchor
        }
    }
    # "Show desktop" (Win+D) may minimize every window; bring the widget back.
    if ([Native]::IsIconic($script:hwnd)) {
        [void][Native]::ShowWindow($script:hwnd, 4) # SW_SHOWNOACTIVATE
        Set-WindowScreenPosition $script:posX $script:posY -Reanchor
    }
}

# Dispatcher timer: refresh statuses and keep the widget attached to the desktop.
$script:timer = New-Object System.Windows.Threading.DispatcherTimer
$script:timer.Interval = [TimeSpan]::FromSeconds(5)
$script:timer.Add_Tick({
    try {
        Refresh-Status
        Ensure-DesktopParent
    } catch {
        Write-Log "timer tick failed: $_"
    }
})

# Fast poll for WebSocket-driven endpoint dots (green/red).
$script:pollTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:pollTimer.Interval = [TimeSpan]::FromMilliseconds(500)
$script:pollTimer.Add_Tick({
    try { Update-EndpointDots } catch { }
})

# Dragging with the left mouse button (manual).
$window.Add_MouseLeftButtonDown({
    param($sender, $e)
    try {
        if ($e.ChangedButton -eq [System.Windows.Input.MouseButton]::Left) {
            $script:dragging = $true
            $script:dragMoved = $false
            $pt = [System.Windows.Forms.Cursor]::Position
            $script:dragCursorX = $pt.X
            $script:dragCursorY = $pt.Y
            $r = Get-WindowRectPx $script:hwnd
            $script:dragWinX = $r.Left
            $script:dragWinY = $r.Top
            [void]$script:window.CaptureMouse()
            $e.Handled = $true
        }
    } catch {
        Write-Log "mouse down failed: $_"
    }
})

$window.Add_MouseMove({
    param($sender, $e)
    try {
        if (-not $script:dragging) { return }
        $pt = [System.Windows.Forms.Cursor]::Position
        $dx = $pt.X - $script:dragCursorX
        $dy = $pt.Y - $script:dragCursorY
        if ($dx -eq 0 -and $dy -eq 0) { return }
        $script:dragMoved = $true
        $r = Get-WindowRectPx $script:hwnd
        $w = $r.Right - $r.Left
        $h = $r.Bottom - $r.Top
        $clamped = Get-ClampedPosition ($script:dragWinX + $dx) ($script:dragWinY + $dy) $w $h
        $script:posX = $clamped[0]
        $script:posY = $clamped[1]
        Set-WindowScreenPosition $script:posX $script:posY
    } catch {
        Write-Log "mouse move failed: $_"
    }
})

$window.Add_MouseLeftButtonUp({
    param($sender, $e)
    try {
        if ($script:dragging) {
            $script:dragging = $false
            [void]$script:window.ReleaseMouseCapture()
            if ($script:dragMoved) { Save-Position }
        }
    } catch {
        Write-Log "mouse up failed: $_"
    }
})

$window.Add_LostMouseCapture({
    param($sender, $e)
    try {
        if ($script:dragging) {
            $script:dragging = $false
            if ($script:dragMoved) { Save-Position }
        }
    } catch { }
})

if ($script:menuRefresh) {
    $script:menuRefresh.Add_Click({
        param($sender, $e)
        try { Refresh-Status; Ensure-DesktopParent } catch { Write-Log "menu refresh failed: $_" }
    })
} else {
    Write-Log 'menu refresh not found'
}
if ($script:menuAddEndpoint) {
    $script:menuAddEndpoint.Add_Click({
        param($sender, $e)
        try {
            $result = Show-AddEndpointDialog
            if ($null -ne $result) {
                Add-Endpoint ([string]$result.url) ([string]$result.label)
            }
        } catch {
            Write-Log "menu add endpoint failed: $_"
        }
    })
} else {
    Write-Log 'menu add endpoint not found'
}
if ($script:widgetMenu) {
    $script:widgetMenu.Add_Opened({
        param($sender, $e)
        try { Rebuild-RemoveMenu } catch { Write-Log "menu opened failed: $_" }
    })
} else {
    Write-Log 'widget menu not found'
}
if (-not $script:menuRemoveEndpoint) { Write-Log 'menu remove endpoint not found' }
if ($script:menuExit) {
    $script:menuExit.Add_Click({
        param($sender, $e)
        try { Save-Position; $script:window.Close() } catch { Write-Log "menu exit failed: $_" }
    })
} else {
    Write-Log 'menu exit not found'
}

# Load saved WebSocket endpoints and build their rows before the window is shown.
Load-Endpoints
Build-EndpointRows
Rebuild-RemoveMenu

# Startup: measure, attach to the desktop layer, position and reveal.
$window.Add_Loaded({
    param($sender, $e)
    try {
        $helper = New-Object System.Windows.Interop.WindowInteropHelper($script:window)
        $script:hwnd = $helper.Handle
        $script:window.UpdateLayout()
        $r = Get-WindowRectPx $script:hwnd
        $w = $r.Right - $r.Left
        $h = $r.Bottom - $r.Top
        $pos = Get-SavedPosition
        if ($null -eq $pos) {
            $m = Get-ScreenMetrics
            $x = $m.W - $w - 220
            $y = 120
        } else {
            $x = $pos[0]
            $y = $pos[1]
        }
        $clamped = Get-ClampedPosition $x $y $w $h
        $script:posX = $clamped[0]
        $script:posY = $clamped[1]
        $lv = [Native]::GetDesktopListView()
        $script:listView = $lv
        if ($lv -ne [IntPtr]::Zero) {
            $attached = [Native]::AttachToDesktop($script:hwnd, $lv)
            if (-not $attached) { Write-Log 'AttachToDesktop failed on startup' }
        } else {
            Write-Log 'desktop list view not found'
        }
        Set-WindowScreenPosition $script:posX $script:posY -Reanchor
        $script:window.Opacity = 1.0
        try {
            [System.IO.File]::WriteAllText($pidFile, [string]$PID, (New-Object System.Text.UTF8Encoding($false)))
        } catch { }
        Refresh-Status
        Update-EndpointDots
        $script:timer.Start()
        $script:pollTimer.Start()
        Write-Log ("loaded hwnd={0} size={1}x{2} pos={3},{4}" -f $script:hwnd, $w, $h, $script:posX, $script:posY)
    } catch {
        Write-Log "loaded handler failed: $_"
        $script:window.Opacity = 1.0
    }
})

$window.Add_Closed({
    param($sender, $e)
    try { $script:timer.Stop() } catch { }
    try { $script:pollTimer.Stop() } catch { }
    try { [EndpointHub]::StopAll() } catch { }
    try { Save-Position } catch { }
    try { Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue } catch { }
    try { if ($mutex) { $mutex.ReleaseMutex() } } catch { }
    try { if ($mutex) { $mutex.Dispose() } } catch { }
    try { [System.Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown() } catch { }
    Write-Log 'closed'
})

try {
    $window.Opacity = 0.0
    $window.Left = 0
    $window.Top = 0
    $window.Show()
    [System.Windows.Threading.Dispatcher]::Run()
} catch {
    Write-Log "dispatcher failed: $_"
}
