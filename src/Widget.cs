// Endpoint Desktop Widget - standalone native build.
// Compiled with the .NET Framework 4.x C# compiler (csc.exe) into a single exe.
// No Python, no external PowerShell files, no third-party libraries.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net.WebSockets;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Markup;
using System.Windows.Media.Effects;
using System.Windows.Shapes;
using System.Windows.Threading;
using System.Xml;
using Drawing = System.Drawing;
using Forms = System.Windows.Forms;
using Media = System.Windows.Media;
using Path = System.IO.Path;
using WpfColor = System.Windows.Media.Color;

[assembly: AssemblyTitle("Endpoint Desktop Widget")]
[assembly: AssemblyDescription("Desktop widget for OpenCode login status and WebSocket endpoints")]
[assembly: AssemblyProduct("Endpoint Desktop Widget")]
[assembly: AssemblyCompany("rocksJS")]
[assembly: AssemblyCopyright("Copyright (c) rocksJS")]
[assembly: AssemblyVersion("1.0.0.0")]
[assembly: AssemblyFileVersion("1.0.0.0")]
[assembly: AssemblyInformationalVersion("1.0.0")]

namespace EndpointDesktopWidget
{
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

        [StructLayout(LayoutKind.Sequential)]
        public struct RECT { public int Left, Top, Right, Bottom; }

        public static IntPtr GetDesktopListView()
        {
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
            long style = GetWindowLongPtr(hwnd, -16).ToInt64() | 0x80000000L;
            SetWindowLongPtr(hwnd, -16, new IntPtr(style));
            long ex = GetWindowLongPtr(hwnd, -20).ToInt64();
            ex |= 0x00000080L; // WS_EX_TOOLWINDOW
            ex |= 0x08000000L; // WS_EX_NOACTIVATE
            SetWindowLongPtr(hwnd, -20, new IntPtr(ex));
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
                                    else
                                        state = 0;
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

    // ------------------------------------------------------------ status checks

    internal sealed class SqliteConnection : IDisposable
    {
        [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
        private static extern int sqlite3_open_v2(byte[] filename, out IntPtr db, int flags, IntPtr vfs);
        [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
        private static extern int sqlite3_close_v2(IntPtr db);
        [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
        private static extern int sqlite3_busy_timeout(IntPtr db, int ms);
        [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
        private static extern int sqlite3_prepare_v2(IntPtr db, byte[] sql, int nByte, out IntPtr stmt, IntPtr pzTail);
        [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
        private static extern int sqlite3_step(IntPtr stmt);
        [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
        private static extern IntPtr sqlite3_column_text(IntPtr stmt, int iCol);
        [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
        private static extern int sqlite3_column_type(IntPtr stmt, int iCol);
        [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
        private static extern int sqlite3_column_count(IntPtr stmt);
        [DllImport("winsqlite3.dll", CallingConvention = CallingConvention.Cdecl)]
        private static extern int sqlite3_finalize(IntPtr stmt);

        private const int SQLITE_OPEN_READONLY = 1;
        private const int SQLITE_NULL = 5;
        private const int SQLITE_ROW = 100;
        private IntPtr _db;

        private SqliteConnection(IntPtr db) { _db = db; }

        public static SqliteConnection OpenReadOnly(string path, int busyTimeoutMs)
        {
            byte[] name = Encoding.UTF8.GetBytes(path + "\0");
            IntPtr db;
            int rc = sqlite3_open_v2(name, out db, SQLITE_OPEN_READONLY, IntPtr.Zero);
            if (rc != 0)
            {
                if (db != IntPtr.Zero) { try { sqlite3_close_v2(db); } catch { } }
                return null;
            }
            SqliteConnection conn = new SqliteConnection(db);
            try { sqlite3_busy_timeout(db, busyTimeoutMs); } catch { }
            return conn;
        }

        // Returns null when the query itself fails, otherwise the list of rows.
        public List<string[]> Query(string sql)
        {
            if (_db == IntPtr.Zero) return null;
            IntPtr stmt = IntPtr.Zero;
            try
            {
                byte[] bytes = Encoding.UTF8.GetBytes(sql + "\0");
                int rc = sqlite3_prepare_v2(_db, bytes, -1, out stmt, IntPtr.Zero);
                if (rc != 0 || stmt == IntPtr.Zero) return null;
                int cols = sqlite3_column_count(stmt);
                List<string[]> rows = new List<string[]>();
                while ((rc = sqlite3_step(stmt)) == SQLITE_ROW)
                {
                    string[] row = new string[cols];
                    for (int i = 0; i < cols; i++)
                    {
                        if (sqlite3_column_type(stmt, i) == SQLITE_NULL)
                        {
                            row[i] = null;
                        }
                        else
                        {
                            row[i] = ReadUtf8(sqlite3_column_text(stmt, i));
                        }
                    }
                    rows.Add(row);
                }
                if (rc != SQLITE_ROW && rc != 101) return null; // 101 = SQLITE_DONE
                return rows;
            }
            catch
            {
                return null;
            }
            finally
            {
                if (stmt != IntPtr.Zero) { try { sqlite3_finalize(stmt); } catch { } }
            }
        }

        private static string ReadUtf8(IntPtr p)
        {
            if (p == IntPtr.Zero) return null;
            int len = 0;
            while (Marshal.ReadByte(p, len) != 0) len++;
            byte[] buf = new byte[len];
            if (len > 0) Marshal.Copy(p, buf, 0, len);
            return Encoding.UTF8.GetString(buf);
        }

        public void Dispose()
        {
            if (_db != IntPtr.Zero)
            {
                try { sqlite3_close_v2(_db); } catch { }
                _db = IntPtr.Zero;
            }
        }
    }

    public sealed class AccountInfo
    {
        public string Email;
        public string Org;
        public string Account;
    }

    public sealed class StatusResult
    {
        public bool App;
        public bool Browser;
        public string Source;
        public string Email;
    }

    public static class StatusChecker
    {
        private static readonly HashSet<string> VisitorCookies = new HashSet<string>(StringComparer.Ordinal)
        {
            "oc_locale", "oc_vid", "oc_sid", "oc_attr", "__stripe_mid", "__stripe_sid"
        };
        private static readonly Regex AuthCookieRe = new Regex(
            "(session|token|auth|__secure-|__host-|opencode)", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

        private static readonly JavaScriptSerializer Json = new JavaScriptSerializer();

        // ------------------------------------------------------------------ app

        private static AccountInfo GetAppAccount()
        {
            string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            List<string> candidates = new List<string>();
            string xdg = Environment.GetEnvironmentVariable("XDG_DATA_HOME");
            if (!string.IsNullOrEmpty(xdg))
                candidates.Add(Path.Combine(xdg, "opencode", "opencode.db"));
            candidates.Add(Path.Combine(home, ".local", "share", "opencode", "opencode.db"));
            string local = Environment.GetEnvironmentVariable("LOCALAPPDATA");
            if (!string.IsNullOrEmpty(local))
                candidates.Add(Path.Combine(local, "opencode", "opencode.db"));
            string db = null;
            foreach (string c in candidates)
            {
                if (File.Exists(c)) { db = c; break; }
            }
            if (db == null) return null;

            List<string[]> rows;
            try
            {
                using (SqliteConnection con = SqliteConnection.OpenReadOnly(db, 1500))
                {
                    if (con == null) return null;
                    rows = con.Query("select label, value from credential where integration_id='opencode' and active=1");
                }
            }
            catch { return null; }
            if (rows == null) return null;

            long nowMs = (long)(DateTime.UtcNow - new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc)).TotalMilliseconds;
            foreach (string[] row in rows)
            {
                string label = row.Length > 0 ? row[0] : null;
                string value = row.Length > 1 ? row[1] : null;
                if (string.IsNullOrEmpty(value)) continue;
                Dictionary<string, object> data = null;
                try { data = Json.DeserializeObject(value) as Dictionary<string, object>; } catch { }
                if (data == null) continue;
                object typeObj;
                if (!data.TryGetValue("type", out typeObj) || !(typeObj is string) || (string)typeObj != "oauth") continue;

                object expiresObj;
                double expiresVal = 0;
                bool expiresNumeric = data.TryGetValue("expires", out expiresObj) && TryToDouble(expiresObj, out expiresVal);
                object refreshObj;
                bool hasRefresh = data.TryGetValue("refresh", out refreshObj) && IsTruthy(refreshObj);
                if (expiresNumeric && expiresVal < nowMs && !hasRefresh) continue;

                Dictionary<string, object> meta = null;
                object metaObj;
                if (data.TryGetValue("metadata", out metaObj)) meta = metaObj as Dictionary<string, object>;

                string email = null;
                string org = null;
                string account = null;
                if (meta != null)
                {
                    object v;
                    if (meta.TryGetValue("email", out v)) email = ToStringOrNull(v);
                    if (meta.TryGetValue("orgID", out v)) org = ToStringOrNull(v);
                    if (meta.TryGetValue("accountID", out v)) account = ToStringOrNull(v);
                }
                if (string.IsNullOrEmpty(email) && !string.IsNullOrEmpty(label) && label.IndexOf('@') >= 0)
                    email = label;

                AccountInfo info = new AccountInfo();
                info.Email = string.IsNullOrEmpty(email) ? null : email;
                info.Org = string.IsNullOrEmpty(org) ? null : org;
                info.Account = string.IsNullOrEmpty(account) ? null : account;
                return info;
            }
            return null;
        }

        private static bool TryToDouble(object v, out double result)
        {
            result = 0;
            if (v == null) return false;
            try
            {
                if (v is int) { result = (int)v; return true; }
                if (v is long) { result = (long)v; return true; }
                if (v is decimal) { result = (double)(decimal)v; return true; }
                if (v is double) { result = (double)v; return true; }
                if (v is float) { result = (float)v; return true; }
                if (v is short) { result = (short)v; return true; }
            }
            catch { }
            return false;
        }

        private static bool IsTruthy(object v)
        {
            if (v == null) return false;
            if (v is bool) return (bool)v;
            if (v is string) return ((string)v).Length > 0;
            if (v is int) return (int)v != 0;
            if (v is long) return (long)v != 0;
            if (v is decimal) return (decimal)v != 0;
            if (v is double) return (double)v != 0;
            return true;
        }

        private static string ToStringOrNull(object v)
        {
            if (v == null) return null;
            string s = v as string;
            if (s != null) return s;
            return Convert.ToString(v, CultureInfo.InvariantCulture);
        }

        // -------------------------------------------------------------- browser

        private static string ChromeUserData()
        {
            string local = Environment.GetEnvironmentVariable("LOCALAPPDATA");
            if (string.IsNullOrEmpty(local)) return null;
            string root = Path.Combine(Path.Combine(Path.Combine(Path.Combine(local, "Google"), "Chrome"), "User Data"));
            return Directory.Exists(root) ? root : null;
        }

        private sealed class ChromeProfile
        {
            public string Name;
            public string Dir;
            public string Cookies;
        }

        private static List<ChromeProfile> ChromeProfiles(string root)
        {
            List<ChromeProfile> result = new List<ChromeProfile>();
            string[] dirs;
            try { dirs = Directory.GetDirectories(root); } catch { return result; }
            List<string> names = new List<string>();
            foreach (string d in dirs) names.Add(Path.GetFileName(d));
            names.Sort(StringComparer.Ordinal);
            foreach (string name in names)
            {
                if (name != "Default" && !name.StartsWith("Profile ", StringComparison.Ordinal)) continue;
                string dir = Path.Combine(root, name);
                string cookies = Path.Combine(Path.Combine(Path.Combine(dir, "Network")), "Cookies");
                if (File.Exists(cookies))
                {
                    ChromeProfile p = new ChromeProfile();
                    p.Name = name; p.Dir = dir; p.Cookies = cookies;
                    result.Add(p);
                }
            }
            return result;
        }

        private static bool CookieIsValid(string expiresUtc)
        {
            if (string.IsNullOrEmpty(expiresUtc)) return true;
            double expires;
            if (!double.TryParse(expiresUtc, NumberStyles.Float, CultureInfo.InvariantCulture, out expires)) return true;
            if (expires == 0) return true;
            double unix = expires / 1000000.0 - 11644473600.0;
            double now = (DateTime.UtcNow - new DateTime(1970, 1, 1, 0, 0, 0, DateTimeKind.Utc)).TotalSeconds;
            return unix > now - 60;
        }

        private static bool CookiesIndicateLogin(List<string[]> rows)
        {
            foreach (string[] row in rows)
            {
                string host = row.Length > 0 ? row[0] : null;
                string name = row.Length > 1 ? row[1] : null;
                string expires = row.Length > 2 ? row[2] : null;
                if (host == null || name == null) continue;
                if (VisitorCookies.Contains(name)) continue;
                if (!AuthCookieRe.IsMatch(name)) continue;
                if (CookieIsValid(expires)) return true;
            }
            return false;
        }

        // Returns true if the database was read; rows may be empty. Returns false when Chrome locks it.
        private static bool ReadCookiesDb(string cookiesPath, out List<string[]> rows)
        {
            rows = null;
            string tmp = Path.Combine(Path.GetTempPath(), "ocw-" + Guid.NewGuid().ToString("N"));
            try
            {
                Directory.CreateDirectory(tmp);
                string dst = Path.Combine(tmp, "Cookies");
                try { File.Copy(cookiesPath, dst, true); }
                catch { return false; }
                string[] suffixes = { "-wal", "-shm" };
                foreach (string suffix in suffixes)
                {
                    string src = cookiesPath + suffix;
                    if (File.Exists(src))
                    {
                        try { File.Copy(src, dst + suffix, true); } catch { }
                    }
                }
                using (SqliteConnection con = SqliteConnection.OpenReadOnly(dst, 1000))
                {
                    if (con == null) return false;
                    List<string[]> r = con.Query(
                        "select host_key, name, expires_utc from cookies " +
                        "where host_key = 'opencode.ai' or host_key like '%.opencode.ai'");
                    if (r == null) return false;
                    rows = r;
                    return true;
                }
            }
            catch { return false; }
            finally
            {
                try { Directory.Delete(tmp, true); } catch { }
            }
        }

        private static byte[] AsciiIgnore(string text)
        {
            List<byte> bytes = new List<byte>();
            foreach (char c in text)
            {
                if (c <= 0x7F) bytes.Add((byte)c);
            }
            return bytes.ToArray();
        }

        private static bool BytesEqual(byte[] a, byte[] b)
        {
            if (a == null || b == null || a.Length != b.Length) return false;
            for (int i = 0; i < a.Length; i++) if (a[i] != b[i]) return false;
            return true;
        }

        private static bool ContainsBytes(byte[] data, byte[] needle)
        {
            if (needle == null || needle.Length == 0 || data == null || data.Length < needle.Length) return false;
            int limit = data.Length - needle.Length;
            for (int i = 0; i <= limit; i++)
            {
                if (data[i] != needle[0]) continue;
                int j = 1;
                while (j < needle.Length && data[i + j] == needle[j]) j++;
                if (j == needle.Length) return true;
            }
            return false;
        }

        private static List<byte[]> LocalStorageNeedles(AccountInfo account)
        {
            List<byte[]> needles = new List<byte[]>();
            needles.Add(Encoding.ASCII.GetBytes("opencode-console.org-id"));
            needles.Add(Encoding.ASCII.GetBytes("opencode-console.workspace-hint"));
            if (account != null)
            {
                string[] raws = { account.Org, account.Account };
                foreach (string raw in raws)
                {
                    if (string.IsNullOrEmpty(raw)) continue;
                    List<string> parts = new List<string>();
                    parts.Add(raw);
                    int idx = raw.IndexOf('_');
                    parts.Add(idx >= 0 ? raw.Substring(idx + 1) : raw);
                    foreach (string part in parts)
                    {
                        int[] sizes = { 12, 16, 22 };
                        foreach (int n in sizes)
                        {
                            if (part.Length >= n)
                            {
                                string tail = part.Substring(part.Length - n);
                                byte[] b = AsciiIgnore(tail);
                                if (b.Length > 0) needles.Add(b);
                            }
                        }
                    }
                }
            }
            List<byte[]> seen = new List<byte[]>();
            foreach (byte[] n in needles)
            {
                if (n.Length < 10) continue;
                bool dup = false;
                foreach (byte[] s in seen) { if (BytesEqual(s, n)) { dup = true; break; } }
                if (!dup) seen.Add(n);
            }
            return seen;
        }

        private static bool LocalStorageIndicatesLogin(string profileDir, AccountInfo account)
        {
            string lsDir = Path.Combine(Path.Combine(Path.Combine(profileDir, "Local Storage"), "leveldb"));
            if (!Directory.Exists(lsDir)) return false;
            List<byte[]> needles = LocalStorageNeedles(account);
            byte[] opencode = Encoding.ASCII.GetBytes("opencode");
            try
            {
                string[] names = Directory.GetFiles(lsDir);
                foreach (string path in names)
                {
                    string name = Path.GetFileName(path);
                    if (!(name.EndsWith(".ldb", StringComparison.OrdinalIgnoreCase) ||
                          name.EndsWith(".log", StringComparison.OrdinalIgnoreCase))) continue;
                    byte[] data;
                    try { data = File.ReadAllBytes(path); } catch { continue; }
                    if (!ContainsBytes(data, opencode)) continue;
                    foreach (byte[] n in needles)
                    {
                        if (ContainsBytes(data, n)) return true;
                    }
                }
            }
            catch { return false; }
            return false;
        }

        private static StatusResult CheckBrowser(AccountInfo account, out string source)
        {
            source = "no-chrome";
            string root = ChromeUserData();
            if (root == null) return new StatusResult();

            bool foundNeedle = false;
            foreach (ChromeProfile p in ChromeProfiles(root))
            {
                List<string[]> rows;
                bool ok = ReadCookiesDb(p.Cookies, out rows);
                if (ok)
                {
                    if (CookiesIndicateLogin(rows))
                    {
                        source = "cookie";
                        StatusResult r = new StatusResult();
                        r.Browser = true;
                        return r;
                    }
                }
                else
                {
                    if (LocalStorageIndicatesLogin(p.Dir, account))
                    {
                        source = "localstorage";
                        StatusResult r = new StatusResult();
                        r.Browser = true;
                        return r;
                    }
                    foundNeedle = true;
                }
            }
            source = foundNeedle ? "localstorage-miss" : "no-session";
            return new StatusResult();
        }

        public static StatusResult Check()
        {
            AccountInfo account = GetAppAccount();
            string source;
            StatusResult browserRes = CheckBrowser(account, out source);
            StatusResult result = new StatusResult();
            result.App = account != null;
            result.Browser = browserRes.Browser;
            result.Source = source;
            result.Email = account != null ? account.Email : null;
            return result;
        }
    }

    // ------------------------------------------------------------------ widget

    internal sealed class EndpointItem
    {
        public string Id;
        public string Url;
        public string Label;
    }

    internal sealed class RowInfo
    {
        public Ellipse Dot;
        public Ellipse Glow;
        public Grid Row;
    }

    internal sealed class DialogResultData
    {
        public string Url;
        public string Label;
    }

    internal sealed class Screens
    {
        public int VX, VY, VW, VH, W, H;
    }

    internal sealed class WidgetApp
    {
        private readonly string _scriptDir;
        private readonly string _settingsDir;
        private readonly string _logFile;
        private readonly string _settingsFile;
        private readonly string _endpointsFile;
        private readonly string _pidFile;

        private Mutex _mutex;

        private Window _window;
        private Ellipse _appDot, _appGlow, _browserDot, _browserGlow;
        private StackPanel _extraRows;
        private ContextMenu _widgetMenu;
        private System.Windows.Controls.MenuItem _menuRefresh, _menuAddEndpoint, _menuRemoveEndpoint, _menuExit;

        private Media.SolidColorBrush _activeBrush, _idleBrush, _redBrush, _greenGlowBrush, _redGlowBrush, _textBrush;

        private IntPtr _hwnd = IntPtr.Zero;
        private IntPtr _listView = IntPtr.Zero;
        private bool _dragging;
        private bool _dragMoved;
        private int _dragCursorX, _dragCursorY;
        private int _dragWinX, _dragWinY;
        private int _posX, _posY;

        private List<EndpointItem> _endpoints = new List<EndpointItem>();
        private Dictionary<string, RowInfo> _endpointRows = new Dictionary<string, RowInfo>();
        private Dictionary<string, int> _lastEndpointStates = new Dictionary<string, int>();

        private DispatcherTimer _timer;
        private DispatcherTimer _pollTimer;

        private Window _dlg;
        private TextBox _dlgUrl, _dlgLabel;
        private TextBlock _dlgError;
        private Button _dlgAdd;
        private FrameworkElement _dlgTitleBar;
        private DialogResultData _dlgResult;

        private StatusResult _lastStatus;

        public WidgetApp()
        {
            _scriptDir = Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location);
            _settingsDir = Path.Combine(Environment.GetEnvironmentVariable("APPDATA") ?? "", "OpenCodeWidget");
            try { Directory.CreateDirectory(_settingsDir); } catch { }
            _logFile = Path.Combine(_settingsDir, "widget.log");
            _settingsFile = Path.Combine(_settingsDir, "settings.json");
            _endpointsFile = Path.Combine(_settingsDir, "endpoints.json");
            _pidFile = Path.Combine(_settingsDir, "widget.pid");
            try
            {
                FileInfo fi = new FileInfo(_logFile);
                if (fi.Exists && fi.Length > 200 * 1024) File.Delete(_logFile);
            }
            catch { }
        }

        private void WriteLog(string message)
        {
            try
            {
                string line = string.Format("{0} {1}", DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture), message);
                File.AppendAllText(_logFile, line + Environment.NewLine, new UTF8Encoding(false));
            }
            catch { }
        }

        private static string ResourceText(string name)
        {
            using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream(name))
            {
                if (s == null) throw new Exception("resource not found: " + name);
                using (StreamReader sr = new StreamReader(s, Encoding.UTF8, true))
                {
                    return sr.ReadToEnd();
                }
            }
        }

        private static Window LoadXaml(string resourceName)
        {
            string xaml = ResourceText(resourceName);
            XmlDocument doc = new XmlDocument();
            doc.LoadXml(xaml);
            using (XmlNodeReader reader = new XmlNodeReader(doc))
            {
                return (Window)XamlReader.Load(reader);
            }
        }

        private void InitBrushes()
        {
            _activeBrush = Frozen(61, 245, 139, 255);
            _idleBrush = Frozen(150, 155, 160, 255);
            _redBrush = Frozen(255, 82, 82, 255);
            _greenGlowBrush = Frozen(57, 255, 136, 255);
            _redGlowBrush = Frozen(255, 77, 77, 255);
            _textBrush = Frozen(255, 255, 255, 245);
        }

        private static Media.SolidColorBrush Frozen(byte r, byte g, byte b, byte a)
        {
            Media.SolidColorBrush brush = new Media.SolidColorBrush(WpfColor.FromArgb(a, r, g, b));
            brush.Freeze();
            return brush;
        }

        public void Run()
        {
            bool createdNew = false;
            try
            {
                _mutex = new Mutex(true, "Local\\OpenCodeLoginWidget", out createdNew);
            }
            catch (Exception ex)
            {
                WriteLog("mutex error: " + ex.Message);
                createdNew = true;
            }
            if (!createdNew) return;

            try
            {
                try
                {
                    if (!Native.SetProcessDpiAwarenessContext(new IntPtr(-4))) Native.SetProcessDPIAware();
                }
                catch
                {
                    try { Native.SetProcessDPIAware(); } catch { }
                }

                WriteLog(string.Format("start exe screen={0}x{1} virtual={2}x{3}",
                    Native.GetSystemMetrics(0), Native.GetSystemMetrics(1),
                    Native.GetSystemMetrics(78), Native.GetSystemMetrics(79)));

                InitBrushes();

                try
                {
                    _window = LoadXaml("Widget.xaml");
                }
                catch (Exception ex)
                {
                    WriteLog("xaml load failed: " + ex.Message);
                    return;
                }

                _appDot = _window.FindName("AppDot") as Ellipse;
                _appGlow = _window.FindName("AppGlow") as Ellipse;
                _browserDot = _window.FindName("BrowserDot") as Ellipse;
                _browserGlow = _window.FindName("BrowserGlow") as Ellipse;
                _extraRows = _window.FindName("ExtraRows") as StackPanel;
                _widgetMenu = _window.FindName("WidgetMenu") as ContextMenu;
                _menuRefresh = _window.FindName("MenuRefresh") as System.Windows.Controls.MenuItem;
                _menuAddEndpoint = _window.FindName("MenuAddEndpoint") as System.Windows.Controls.MenuItem;
                _menuRemoveEndpoint = _window.FindName("MenuRemoveEndpoint") as System.Windows.Controls.MenuItem;
                _menuExit = _window.FindName("MenuExit") as System.Windows.Controls.MenuItem;
                if (_appDot == null || _browserDot == null)
                {
                    WriteLog("xaml names not found");
                    return;
                }

                WireEvents();
                LoadEndpoints();
                BuildEndpointRows();
                RebuildRemoveMenu();

                Application app = new Application();
                app.ShutdownMode = ShutdownMode.OnMainWindowClose;
                _window.Opacity = 0.0;
                _window.Left = 0;
                _window.Top = 0;
                app.Run(_window);
            }
            catch (Exception ex)
            {
                WriteLog("fatal: " + ex);
            }
            finally
            {
                try { if (_mutex != null) _mutex.Dispose(); } catch { }
            }
        }

        // ------------------------------------------------------------- geometry

        private static Native.RECT GetWindowRectPx(IntPtr h)
        {
            Native.RECT r;
            Native.GetWindowRect(h, out r);
            return r;
        }

        private static Screens GetScreenMetrics()
        {
            Screens m = new Screens();
            m.VX = Native.GetSystemMetrics(76);
            m.VY = Native.GetSystemMetrics(77);
            m.VW = Native.GetSystemMetrics(78);
            m.VH = Native.GetSystemMetrics(79);
            m.W = Native.GetSystemMetrics(0);
            m.H = Native.GetSystemMetrics(1);
            return m;
        }

        private static int[] GetClampedPosition(int x, int y, int w, int h)
        {
            Screens m = GetScreenMetrics();
            int halfW = w / 2;
            int halfH = h / 2;
            int minX = m.VX - halfW;
            int maxX = m.VX + m.VW - halfW;
            int minY = m.VY - halfH;
            int maxY = m.VY + m.VH - halfH;
            if (maxX < minX) maxX = minX;
            if (maxY < minY) maxY = minY;
            if (x < minX) x = minX;
            if (x > maxX) x = maxX;
            if (y < minY) y = minY;
            if (y > maxY) y = maxY;
            return new int[] { x, y };
        }

        private void SetWindowScreenPosition(int x, int y, bool reanchor)
        {
            if (_hwnd == IntPtr.Zero) return;
            Native.SetWindowPos(_hwnd, IntPtr.Zero, x, y, 0, 0, 0x0015);
            if (reanchor && _listView != IntPtr.Zero)
            {
                Native.SetWindowPos(_hwnd, _listView, 0, 0, 0, 0, 0x0013);
            }
        }

        // ------------------------------------------------------------- position

        private int[] GetSavedPosition()
        {
            if (!File.Exists(_settingsFile)) return null;
            try
            {
                string raw = File.ReadAllText(_settingsFile, Encoding.UTF8);
                Dictionary<string, object> j = new JavaScriptSerializer().DeserializeObject(raw) as Dictionary<string, object>;
                if (j == null) return null;
                object xo, yo;
                if (!j.TryGetValue("x", out xo) || !j.TryGetValue("y", out yo) || xo == null || yo == null) return null;
                return new int[]
                {
                    Convert.ToInt32(xo, CultureInfo.InvariantCulture),
                    Convert.ToInt32(yo, CultureInfo.InvariantCulture)
                };
            }
            catch { }
            return null;
        }

        private void SavePosition()
        {
            try
            {
                if (_hwnd == IntPtr.Zero) return;
                Native.RECT r = GetWindowRectPx(_hwnd);
                string json = "{\"x\":" + r.Left.ToString(CultureInfo.InvariantCulture) + ",\"y\":" + r.Top.ToString(CultureInfo.InvariantCulture) + "}";
                File.WriteAllText(_settingsFile, json, new UTF8Encoding(false));
            }
            catch (Exception ex)
            {
                WriteLog("save position failed: " + ex.Message);
            }
        }

        private void SetStatusRow(Ellipse dot, Ellipse glow, bool active)
        {
            if (active)
            {
                dot.Fill = _activeBrush;
                dot.Opacity = 1.0;
                glow.Opacity = 0.55;
            }
            else
            {
                dot.Fill = _idleBrush;
                dot.Opacity = 0.5;
                glow.Opacity = 0.0;
            }
        }

        // ------------------------------------------------------------ endpoints

        private void LoadEndpoints()
        {
            _endpoints = new List<EndpointItem>();
            if (!File.Exists(_endpointsFile)) return;
            try
            {
                string raw = File.ReadAllText(_endpointsFile, Encoding.UTF8);
                if (raw.Trim().Length == 0) return;
                object data = new JavaScriptSerializer().DeserializeObject(raw);
                List<object> items = new List<object>();
                object[] arr = data as object[];
                if (arr != null) items.AddRange(arr);
                else if (data != null) items.Add(data);
                foreach (object o in items)
                {
                    Dictionary<string, object> d = o as Dictionary<string, object>;
                    if (d == null) continue;
                    object urlObj;
                    if (!d.TryGetValue("url", out urlObj)) continue;
                    string url = ToStringOrNull(urlObj);
                    if (string.IsNullOrEmpty(url)) continue;
                    object idObj, labelObj;
                    string id = d.TryGetValue("id", out idObj) ? ToStringOrNull(idObj) : null;
                    if (string.IsNullOrEmpty(id)) id = Guid.NewGuid().ToString("N");
                    string label = d.TryGetValue("label", out labelObj) ? ToStringOrNull(labelObj) : null;
                    if (string.IsNullOrEmpty(label)) label = url;
                    EndpointItem ep = new EndpointItem();
                    ep.Id = id; ep.Url = url; ep.Label = label;
                    _endpoints.Add(ep);
                }
            }
            catch (Exception ex)
            {
                WriteLog("load endpoints failed: " + ex.Message);
                _endpoints = new List<EndpointItem>();
            }
        }

        private static string ToStringOrNull(object v)
        {
            if (v == null) return null;
            string s = v as string;
            if (s != null) return s;
            return Convert.ToString(v, CultureInfo.InvariantCulture);
        }

        private void SaveEndpoints()
        {
            try
            {
                List<Dictionary<string, object>> arr = new List<Dictionary<string, object>>();
                foreach (EndpointItem ep in _endpoints)
                {
                    Dictionary<string, object> d = new Dictionary<string, object>();
                    d["id"] = ep.Id;
                    d["url"] = ep.Url;
                    d["label"] = ep.Label;
                    arr.Add(d);
                }
                string json = new JavaScriptSerializer().Serialize(arr);
                File.WriteAllText(_endpointsFile, json, new UTF8Encoding(false));
            }
            catch (Exception ex)
            {
                WriteLog("save endpoints failed: " + ex.Message);
            }
        }

        private void NewEndpointRow(string id, string label)
        {
            if (_extraRows == null) return;
            Grid row = new Grid();
            row.Margin = new Thickness(0, 11, 0, 0);
            ColumnDefinition col1 = new ColumnDefinition();
            col1.Width = GridLength.Auto;
            ColumnDefinition col2 = new ColumnDefinition();
            col2.Width = new GridLength(1, GridUnitType.Star);
            row.ColumnDefinitions.Add(col1);
            row.ColumnDefinitions.Add(col2);

            Grid dotBox = new Grid();
            dotBox.Width = 18;
            dotBox.Height = 18;
            dotBox.Margin = new Thickness(0, 0, 10, 0);
            dotBox.VerticalAlignment = VerticalAlignment.Center;

            Ellipse glow = new Ellipse();
            glow.Width = 18;
            glow.Height = 18;
            glow.Fill = _greenGlowBrush;
            glow.Opacity = 0.0;
            glow.IsHitTestVisible = false;
            BlurEffect blur = new BlurEffect();
            blur.Radius = 10;
            blur.KernelType = KernelType.Gaussian;
            glow.Effect = blur;

            Ellipse dot = new Ellipse();
            dot.Width = 9;
            dot.Height = 9;
            dot.Fill = _idleBrush;
            dot.Opacity = 0.5;
            dot.HorizontalAlignment = HorizontalAlignment.Center;
            dot.VerticalAlignment = VerticalAlignment.Center;
            dot.IsHitTestVisible = false;

            dotBox.Children.Add(glow);
            dotBox.Children.Add(dot);
            row.Children.Add(dotBox);

            TextBlock text = new TextBlock();
            text.Text = label;
            text.Foreground = _textBrush;
            text.FontSize = 15;
            text.VerticalAlignment = VerticalAlignment.Center;
            DropShadowEffect shadow = new DropShadowEffect();
            shadow.BlurRadius = 6;
            shadow.ShadowDepth = 0;
            shadow.Direction = 270;
            shadow.Opacity = 1.0;
            shadow.Color = System.Windows.Media.Colors.Black;
            text.Effect = shadow;
            Grid.SetColumn(text, 1);
            row.Children.Add(text);

            _extraRows.Children.Add(row);
            RowInfo info = new RowInfo();
            info.Dot = dot; info.Glow = glow; info.Row = row;
            _endpointRows[id] = info;
        }

        private void SetEndpointRowState(string id, int state)
        {
            RowInfo info;
            if (!_endpointRows.TryGetValue(id, out info) || info == null) return;
            if (state == 1)
            {
                info.Dot.Fill = _activeBrush;
                info.Dot.Opacity = 1.0;
                info.Glow.Fill = _greenGlowBrush;
                info.Glow.Opacity = 0.55;
            }
            else if (state == -1)
            {
                info.Dot.Fill = _redBrush;
                info.Dot.Opacity = 1.0;
                info.Glow.Fill = _redGlowBrush;
                info.Glow.Opacity = 0.55;
            }
            else
            {
                info.Dot.Fill = _idleBrush;
                info.Dot.Opacity = 0.5;
                info.Glow.Opacity = 0.0;
            }
        }

        private void SyncEndpoints()
        {
            List<string> ids = new List<string>();
            List<string> urls = new List<string>();
            foreach (EndpointItem ep in _endpoints)
            {
                ids.Add(ep.Id);
                urls.Add(ep.Url);
            }
            try
            {
                EndpointHub.Sync(ids.ToArray(), urls.ToArray());
            }
            catch (Exception ex)
            {
                WriteLog("endpoint sync failed: " + ex.Message);
            }
        }

        private void UpdateEndpointDots()
        {
            foreach (EndpointItem ep in _endpoints)
            {
                string id = ep.Id;
                int st = 0;
                try { st = EndpointHub.GetState(id); } catch { }
                int prev;
                bool hasPrev = _lastEndpointStates.TryGetValue(id, out prev);
                if (!hasPrev || prev != st)
                {
                    if (st == 1) WriteLog("endpoint " + id + " -> true");
                    else if (st == -1) WriteLog("endpoint " + id + " -> false");
                    else if (hasPrev) WriteLog("endpoint " + id + " -> unknown");
                    _lastEndpointStates[id] = st;
                }
                SetEndpointRowState(id, st);
            }
        }

        private void BuildEndpointRows()
        {
            if (_extraRows == null) return;
            _extraRows.Children.Clear();
            _endpointRows = new Dictionary<string, RowInfo>();
            _lastEndpointStates = new Dictionary<string, int>();
            foreach (EndpointItem ep in _endpoints)
                NewEndpointRow(ep.Id, ep.Label);
            SyncEndpoints();
            UpdateEndpointDots();
        }

        private void AddEndpoint(string url, string label)
        {
            EndpointItem ep = new EndpointItem();
            ep.Id = Guid.NewGuid().ToString("N");
            ep.Url = url;
            ep.Label = label;
            _endpoints.Add(ep);
            SaveEndpoints();
            NewEndpointRow(ep.Id, ep.Label);
            SyncEndpoints();
            UpdateEndpointDots();
        }

        private void RemoveEndpoint(string id)
        {
            _endpoints = _endpoints.Where(delegate(EndpointItem ep) { return ep.Id != id; }).ToList();
            SaveEndpoints();
            BuildEndpointRows();
            RebuildRemoveMenu();
        }

        private void RebuildRemoveMenu()
        {
            if (_menuRemoveEndpoint == null) return;
            _menuRemoveEndpoint.Items.Clear();
            if (_endpoints.Count == 0)
            {
                _menuRemoveEndpoint.IsEnabled = false;
                return;
            }
            _menuRemoveEndpoint.IsEnabled = true;
            foreach (EndpointItem ep in _endpoints)
            {
                System.Windows.Controls.MenuItem mi = new System.Windows.Controls.MenuItem();
                mi.Header = ep.Label;
                mi.Tag = ep.Id;
                mi.Click += delegate(object sender, RoutedEventArgs e)
                {
                    try
                    {
                        System.Windows.Controls.MenuItem item = sender as System.Windows.Controls.MenuItem;
                        if (item == null) return;
                        string rid = item.Tag as string;
                        if (rid == null) return;
                        bool found = false;
                        foreach (EndpointItem x in _endpoints) { if (x.Id == rid) { found = true; break; } }
                        if (found) RemoveEndpoint(rid);
                    }
                    catch (Exception ex) { WriteLog("remove endpoint failed: " + ex.Message); }
                };
                _menuRemoveEndpoint.Items.Add(mi);
            }
        }

        private DialogResultData ShowAddEndpointDialog()
        {
            Window dlg;
            try
            {
                dlg = LoadXaml("EndpointDialog.xaml");
            }
            catch (Exception ex)
            {
                WriteLog("dialog xaml failed: " + ex.Message);
                return null;
            }
            _dlg = dlg;
            _dlgUrl = dlg.FindName("UrlBox") as TextBox;
            _dlgLabel = dlg.FindName("LabelBox") as TextBox;
            _dlgError = dlg.FindName("ErrorText") as TextBlock;
            _dlgAdd = dlg.FindName("AddButton") as Button;
            _dlgTitleBar = dlg.FindName("TitleBar") as FrameworkElement;
            _dlgResult = null;

            if (_dlgTitleBar != null)
            {
                _dlgTitleBar.MouseLeftButtonDown += delegate(object sender, MouseButtonEventArgs e)
                {
                    try { if (_dlg != null) _dlg.DragMove(); } catch { }
                };
            }
            if (_dlgAdd != null)
            {
                _dlgAdd.Click += delegate(object sender, RoutedEventArgs e)
                {
                    try
                    {
                        string url = _dlgUrl != null ? ((string)_dlgUrl.Text ?? "").Trim() : "";
                        string label = _dlgLabel != null ? ((string)_dlgLabel.Text ?? "").Trim() : "";
                        Uri uri = null;
                        bool valid = Regex.IsMatch(url, "^wss?://", RegexOptions.IgnoreCase) &&
                                     Uri.TryCreate(url, UriKind.Absolute, out uri);
                        if (!valid || uri == null || (uri.Scheme != "ws" && uri.Scheme != "wss"))
                        {
                            if (_dlgError != null) _dlgError.Visibility = Visibility.Visible;
                            return;
                        }
                        if (label.Length == 0) label = url;
                        DialogResultData res = new DialogResultData();
                        res.Url = url; res.Label = label;
                        _dlgResult = res;
                        if (_dlg != null) _dlg.DialogResult = true;
                    }
                    catch (Exception ex)
                    {
                        WriteLog("dialog add click failed: " + ex.Message);
                        try { if (_dlg != null) _dlg.DialogResult = false; } catch { }
                    }
                };
            }

            try
            {
                dlg.Topmost = true;
                dlg.ShowDialog();
            }
            catch (Exception ex)
            {
                WriteLog("dialog show failed: " + ex.Message);
            }
            try { dlg.Close(); } catch { }
            DialogResultData result = _dlgResult;
            _dlg = null;
            _dlgUrl = null; _dlgLabel = null; _dlgError = null; _dlgAdd = null; _dlgTitleBar = null;
            return result;
        }

        // --------------------------------------------------------------- status

        private void RefreshStatus()
        {
            if (_dragging) return;
            StatusResult st = null;
            try { st = StatusChecker.Check(); }
            catch (Exception ex) { WriteLog("status failed: " + ex.Message); }
            if (st == null)
            {
                SetStatusRow(_appDot, _appGlow, false);
                SetStatusRow(_browserDot, _browserGlow, false);
                return;
            }
            SetStatusRow(_appDot, _appGlow, st.App);
            SetStatusRow(_browserDot, _browserGlow, st.Browser);
            _lastStatus = st;
        }

        // --------------------------------------------------------------- events

        private void EnsureDesktopParent()
        {
            if (_hwnd == IntPtr.Zero || _dragging) return;
            bool needAttach = false;
            if (_listView == IntPtr.Zero || !Native.IsWindow(_listView))
            {
                needAttach = true;
            }
            else if (Native.GetParent(_hwnd) != _listView)
            {
                needAttach = true;
            }
            if (needAttach)
            {
                IntPtr lv = Native.GetDesktopListView();
                if (lv != IntPtr.Zero)
                {
                    _listView = lv;
                    bool attached = Native.AttachToDesktop(_hwnd, lv);
                    if (!attached) WriteLog("AttachToDesktop failed in timer");
                    SetWindowScreenPosition(_posX, _posY, true);
                }
            }
            if (Native.IsIconic(_hwnd))
            {
                Native.ShowWindow(_hwnd, 4); // SW_SHOWNOACTIVATE
                SetWindowScreenPosition(_posX, _posY, true);
            }
        }

        private void WireEvents()
        {
            _timer = new DispatcherTimer();
            _timer.Interval = TimeSpan.FromSeconds(5);
            _timer.Tick += delegate(object sender, EventArgs e)
            {
                try
                {
                    RefreshStatus();
                    EnsureDesktopParent();
                }
                catch (Exception ex) { WriteLog("timer tick failed: " + ex.Message); }
            };

            _pollTimer = new DispatcherTimer();
            _pollTimer.Interval = TimeSpan.FromMilliseconds(500);
            _pollTimer.Tick += delegate(object sender, EventArgs e)
            {
                try { UpdateEndpointDots(); } catch { }
            };

            _window.MouseLeftButtonDown += delegate(object sender, MouseButtonEventArgs e)
            {
                try
                {
                    if (e.ChangedButton == MouseButton.Left)
                    {
                        _dragging = true;
                        _dragMoved = false;
                        Drawing.Point pt = Forms.Cursor.Position;
                        _dragCursorX = pt.X;
                        _dragCursorY = pt.Y;
                        Native.RECT r = GetWindowRectPx(_hwnd);
                        _dragWinX = r.Left;
                        _dragWinY = r.Top;
                        _window.CaptureMouse();
                        e.Handled = true;
                    }
                }
                catch (Exception ex) { WriteLog("mouse down failed: " + ex.Message); }
            };

            _window.MouseMove += delegate(object sender, MouseEventArgs e)
            {
                try
                {
                    if (!_dragging) return;
                    Drawing.Point pt = Forms.Cursor.Position;
                    int dx = pt.X - _dragCursorX;
                    int dy = pt.Y - _dragCursorY;
                    if (dx == 0 && dy == 0) return;
                    _dragMoved = true;
                    Native.RECT r = GetWindowRectPx(_hwnd);
                    int w = r.Right - r.Left;
                    int h = r.Bottom - r.Top;
                    int[] clamped = GetClampedPosition(_dragWinX + dx, _dragWinY + dy, w, h);
                    _posX = clamped[0];
                    _posY = clamped[1];
                    SetWindowScreenPosition(_posX, _posY, false);
                }
                catch (Exception ex) { WriteLog("mouse move failed: " + ex.Message); }
            };

            _window.MouseLeftButtonUp += delegate(object sender, MouseButtonEventArgs e)
            {
                try
                {
                    if (_dragging)
                    {
                        _dragging = false;
                        _window.ReleaseMouseCapture();
                        if (_dragMoved) SavePosition();
                    }
                }
                catch (Exception ex) { WriteLog("mouse up failed: " + ex.Message); }
            };

            _window.LostMouseCapture += delegate(object sender, MouseEventArgs e)
            {
                try
                {
                    if (_dragging)
                    {
                        _dragging = false;
                        if (_dragMoved) SavePosition();
                    }
                }
                catch { }
            };

            if (_menuRefresh != null)
            {
                _menuRefresh.Click += delegate(object sender, RoutedEventArgs e)
                {
                    try { RefreshStatus(); EnsureDesktopParent(); }
                    catch (Exception ex) { WriteLog("menu refresh failed: " + ex.Message); }
                };
            }
            else WriteLog("menu refresh not found");

            if (_menuAddEndpoint != null)
            {
                _menuAddEndpoint.Click += delegate(object sender, RoutedEventArgs e)
                {
                    try
                    {
                        DialogResultData result = ShowAddEndpointDialog();
                        if (result != null) AddEndpoint(result.Url, result.Label);
                    }
                    catch (Exception ex) { WriteLog("menu add endpoint failed: " + ex.Message); }
                };
            }
            else WriteLog("menu add endpoint not found");

            if (_widgetMenu != null)
            {
                _widgetMenu.Opened += delegate(object sender, RoutedEventArgs e)
                {
                    try { RebuildRemoveMenu(); }
                    catch (Exception ex) { WriteLog("menu opened failed: " + ex.Message); }
                };
            }
            else WriteLog("widget menu not found");

            if (_menuRemoveEndpoint == null) WriteLog("menu remove endpoint not found");

            if (_menuExit != null)
            {
                _menuExit.Click += delegate(object sender, RoutedEventArgs e)
                {
                    try { SavePosition(); _window.Close(); }
                    catch (Exception ex) { WriteLog("menu exit failed: " + ex.Message); }
                };
            }
            else WriteLog("menu exit not found");

            _window.Loaded += OnLoaded;
            _window.Closed += OnClosed;
        }

        private void OnLoaded(object sender, RoutedEventArgs e)
        {
            try
            {
                WindowInteropHelper helper = new WindowInteropHelper(_window);
                _hwnd = helper.Handle;
                _window.UpdateLayout();
                Native.RECT r = GetWindowRectPx(_hwnd);
                int w = r.Right - r.Left;
                int h = r.Bottom - r.Top;
                int[] pos = GetSavedPosition();
                int x, y;
                if (pos == null)
                {
                    Screens m = GetScreenMetrics();
                    x = m.W - w - 220;
                    y = 120;
                }
                else
                {
                    x = pos[0];
                    y = pos[1];
                }
                int[] clamped = GetClampedPosition(x, y, w, h);
                _posX = clamped[0];
                _posY = clamped[1];
                IntPtr lv = Native.GetDesktopListView();
                _listView = lv;
                if (lv != IntPtr.Zero)
                {
                    bool attached = Native.AttachToDesktop(_hwnd, lv);
                    if (!attached) WriteLog("AttachToDesktop failed on startup");
                }
                else WriteLog("desktop list view not found");
                SetWindowScreenPosition(_posX, _posY, true);
                _window.Opacity = 1.0;
                try
                {
                    File.WriteAllText(_pidFile, Process.GetCurrentProcess().Id.ToString(CultureInfo.InvariantCulture), new UTF8Encoding(false));
                }
                catch { }
                RefreshStatus();
                UpdateEndpointDots();
                _timer.Start();
                _pollTimer.Start();
                WriteLog(string.Format("loaded hwnd={0} size={1}x{2} pos={3},{4}",
                    _hwnd.ToInt64(), w, h, _posX, _posY));
            }
            catch (Exception ex)
            {
                WriteLog("loaded handler failed: " + ex.Message);
                try { _window.Opacity = 1.0; } catch { }
            }
        }

        private void OnClosed(object sender, EventArgs e)
        {
            try { if (_timer != null) _timer.Stop(); } catch { }
            try { if (_pollTimer != null) _pollTimer.Stop(); } catch { }
            try { EndpointHub.StopAll(); } catch { }
            try { SavePosition(); } catch { }
            try { if (File.Exists(_pidFile)) File.Delete(_pidFile); } catch { }
            try { if (_mutex != null) _mutex.ReleaseMutex(); } catch { }
            try { if (_mutex != null) _mutex.Dispose(); } catch { }
            try { Dispatcher.CurrentDispatcher.InvokeShutdown(); } catch { }
            WriteLog("closed");
        }
    }

    public static class Program
    {
        [STAThread]
        public static void Main(string[] args)
        {
            if (args.Length > 0 && args[0] == "--status")
            {
                try
                {
                    StatusResult st = StatusChecker.Check();
                    Dictionary<string, object> d = new Dictionary<string, object>();
                    d["app"] = st.App;
                    d["browser"] = st.Browser;
                    d["source"] = st.Source;
                    d["email"] = st.Email;
                    Console.WriteLine(new JavaScriptSerializer().Serialize(d));
                }
                catch (Exception ex)
                {
                    Console.WriteLine("{\"error\":" + new JavaScriptSerializer().Serialize(ex.Message) + "}");
                }
                return;
            }
            new WidgetApp().Run();
        }
    }
}
