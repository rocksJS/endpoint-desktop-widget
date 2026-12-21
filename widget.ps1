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
using System.Runtime.InteropServices;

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
$script:menuRefresh = $window.FindName('MenuRefresh')
$script:menuExit = $window.FindName('MenuExit')
if (-not $script:appDot -or -not $script:browserDot) {
    Write-Log 'xaml names not found'
    exit 1
}

# Brushes for active / idle dots.
$activeBrush = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromArgb(255, 61, 245, 139))
$idleBrush = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromArgb(255, 150, 155, 160))
$activeBrush.Freeze()
$idleBrush.Freeze()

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
    $minX = $m.VX
    $maxX = $m.VX + $m.VW - $w
    $minY = $m.VY
    $maxY = $m.VY + $m.VH - $h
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
if ($script:menuExit) {
    $script:menuExit.Add_Click({
        param($sender, $e)
        try { Save-Position; $script:window.Close() } catch { Write-Log "menu exit failed: $_" }
    })
} else {
    Write-Log 'menu exit not found'
}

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
        $script:timer.Start()
        Write-Log ("loaded hwnd={0} size={1}x{2} pos={3},{4}" -f $script:hwnd, $w, $h, $script:posX, $script:posY)
    } catch {
        Write-Log "loaded handler failed: $_"
        $script:window.Opacity = 1.0
    }
})

$window.Add_Closed({
    param($sender, $e)
    try { $script:timer.Stop() } catch { }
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
