# dsh-pc-control / win32.ps1
# Shared layer: Win32 P/Invoke, monitors, window enumeration, DPI awareness, input primitives.
#
# CONTRIBUTION RULES (must follow in every backend/*.ps1):
#   1. ASCII ONLY. Windows PowerShell 5.1 parses BOM-less scripts with the active ANSI
#      code page; any non-ASCII literal gets mangled and can break parsing. All
#      human-readable / localized text is composed on the Node side instead.
#   2. Target runtime is Windows PowerShell 5.1 (.NET Framework 4.x), so the embedded
#      C# below must stay C# 5 compatible: no string interpolation, no ?., no
#      expression-bodied members.
#   3. Errors throw [PcOpException]::new('<CODE>', '<english detail>') and may attach
#      a details hashtable through the third constructor argument; agent.ps1 turns that
#      into the JSON envelope's error object.

Set-StrictMode -Version 2.0

class PcOpException : System.Exception {
  [string]$Code
  [hashtable]$Details
  PcOpException([string]$code, [string]$message) : base($message) {
    $this.Code = $code
    $this.Details = @{}
  }
  PcOpException([string]$code, [string]$message, [hashtable]$details) : base($message) {
    $this.Code = $code
    $this.Details = $details
  }
}

# region -- native surface ------------------------------------------------
$script:PcNativeTypes = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

namespace DshPc
{
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }

    [StructLayout(LayoutKind.Sequential)]
    public struct POINT { public int X; public int Y; }

    public class MonitorInfo
    {
        public int Index;
        public bool Primary;
        public int X;
        public int Y;
        public int Width;
        public int Height;
        public uint Dpi;
        public double Scale;
        public string Device;
    }

    public class WindowInfo
    {
        public long Hwnd;
        public string Title;
        public string ClassName;
        public int Pid;
        public string Process;
        public int X;
        public int Y;
        public int Width;
        public int Height;
        public bool Visible;
        public bool Minimized;
        public bool Maximized;
        public bool Cloaked;
        public bool Topmost;
        public bool Focused;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    internal struct MONITORINFOEX
    {
        public int cbSize;
        public RECT rcMonitor;
        public RECT rcWork;
        public uint dwFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string szDevice;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct RECTDWM
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct MOUSEINPUT
    {
        public int dx;
        public int dy;
        public uint mouseData;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct KEYBDINPUT
    {
        public ushort wVk;
        public ushort wScan;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct HARDWAREINPUT
    {
        public uint uMsg;
        public ushort wParamL;
        public ushort wParamH;
    }

    [StructLayout(LayoutKind.Explicit)]
    internal struct InputUnion
    {
        [FieldOffset(0)] public MOUSEINPUT mi;
        [FieldOffset(0)] public KEYBDINPUT ki;
        [FieldOffset(0)] public HARDWAREINPUT hi;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct INPUT
    {
        public uint type;
        public InputUnion u;
    }

    public static class Win32
    {
        public const uint INPUT_MOUSE = 0;
        public const uint INPUT_KEYBOARD = 1;

        public const uint MOUSEEVENTF_MOVE = 0x0001;
        public const uint MOUSEEVENTF_LEFTDOWN = 0x0002;
        public const uint MOUSEEVENTF_LEFTUP = 0x0004;
        public const uint MOUSEEVENTF_RIGHTDOWN = 0x0008;
        public const uint MOUSEEVENTF_RIGHTUP = 0x0010;
        public const uint MOUSEEVENTF_MIDDLEDOWN = 0x0020;
        public const uint MOUSEEVENTF_MIDDLEUP = 0x0040;
        public const uint MOUSEEVENTF_WHEEL = 0x0800;
        public const uint MOUSEEVENTF_HWHEEL = 0x1000;
        public const uint MOUSEEVENTF_ABSOLUTE = 0x8000;
        public const uint MOUSEEVENTF_VIRTUALDESK = 0x4000;

        public const uint KEYEVENTF_EXTENDEDKEY = 0x0001;
        public const uint KEYEVENTF_KEYUP = 0x0002;
        public const uint KEYEVENTF_UNICODE = 0x0004;

        const int SM_CXSCREEN = 0;
        const int SM_CYSCREEN = 1;
        const int SM_XVIRTUALSCREEN = 76;
        const int SM_YVIRTUALSCREEN = 77;
        const int SM_CXVIRTUALSCREEN = 78;
        const int SM_CYVIRTUALSCREEN = 79;

        const int SW_RESTORE = 9;
        const int SW_MINIMIZE = 6;
        const int SW_MAXIMIZE = 3;

        const uint SWP_NOZORDER = 0x0004;
        const uint SWP_NOACTIVATE = 0x0010;
        const uint SWP_SHOWWINDOW = 0x0040;

        const int GWL_EXSTYLE = -20;
        const int WS_EX_TOPMOST = 0x00000008;

        const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;

        delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
        delegate bool EnumMonitorsProc(IntPtr hMonitor, IntPtr hdc, ref RECT rect, IntPtr data);

        [DllImport("user32.dll")] static extern bool EnumWindows(EnumWindowsProc cb, IntPtr lParam);
        [DllImport("user32.dll")] static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr clip, EnumMonitorsProc cb, IntPtr data);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool GetMonitorInfo(IntPtr hMonitor, ref MONITORINFOEX info);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr hWnd, StringBuilder text, int max);
        [DllImport("user32.dll")] static extern int GetWindowTextLengthW(IntPtr hWnd);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassNameW(IntPtr hWnd, StringBuilder text, int max);
        [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hWnd);
        [DllImport("user32.dll")] static extern bool IsWindow(IntPtr hWnd);
        [DllImport("user32.dll")] static extern bool IsIconic(IntPtr hWnd);
        [DllImport("user32.dll")] static extern bool IsZoomed(IntPtr hWnd);
        [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
        [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
        [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr hWnd);
        [DllImport("user32.dll")] static extern bool BringWindowToTop(IntPtr hWnd);
        [DllImport("user32.dll")] static extern bool AttachThreadInput(uint attach, uint attachTo, bool attachFlag);
        [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
        [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr hWnd, int cmd);
        [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int x, int y, int cx, int cy, uint flags);
        [DllImport("user32.dll")] static extern bool PostMessageW(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
        [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
        [DllImport("user32.dll")] static extern bool GetCursorPos(out POINT point);
        [DllImport("user32.dll")] static extern int GetSystemMetrics(int index);
        [DllImport("user32.dll")] static extern IntPtr GetDesktopWindow();
        [DllImport("user32.dll")] static extern IntPtr GetProcessWindowStation();
        [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] static extern IntPtr GetWindowLongPtr(IntPtr hWnd, int index);
        [DllImport("user32.dll")] static extern uint SendInput(uint count, INPUT[] inputs, int size);
        [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
        [DllImport("user32.dll")] static extern bool SetProcessDpiAwarenessContext(IntPtr context);
        [DllImport("user32.dll")] static extern uint GetDpiForWindow(IntPtr hWnd);
        [DllImport("shcore.dll")] static extern int GetDpiForMonitor(IntPtr hMonitor, int dpiType, out uint dpiX, out uint dpiY);
        [DllImport("user32.dll")] static extern IntPtr MonitorFromPoint(POINT point, uint flags);
        [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttributeInt(IntPtr hWnd, int attr, out int value, int size);
        [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttributeRect(IntPtr hWnd, int attr, out RECTDWM value);
        [DllImport("kernel32.dll")] static extern bool ProcessIdToSessionId(uint pid, out uint sessionId);
        [DllImport("kernel32.dll")] static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool QueryFullProcessImageNameW(IntPtr process, uint flags, StringBuilder name, ref uint size);
        [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);

        static bool _dpiAware;
        static uint _dpi = 96;

        public static bool EnableDpiAwareness()
        {
            // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 == -4
            try { if (SetProcessDpiAwarenessContext(new IntPtr(-4))) { _dpiAware = true; } } catch { }
            if (!_dpiAware) { try { _dpiAware = SetProcessDPIAware(); } catch { _dpiAware = false; } }
            try { _dpi = GetDpiForWindow(GetDesktopWindow()); } catch { _dpi = 0; }
            if (_dpi == 0) { _dpi = 96; }
            // GetDpiForWindow(GetDesktopWindow()) can report the system DPI instead of the
            // effective one (seen: 120 on a 96-dpi desktop). Prefer the primary monitor's
            // effective DPI so the reported scale matches what the user actually set.
            try
            {
                POINT origin = new POINT();
                origin.X = 0;
                origin.Y = 0;
                IntPtr primary = MonitorFromPoint(origin, 1); // MONITOR_DEFAULTTOPRIMARY
                uint dpiX = 0;
                uint dpiY = 0;
                if (primary != IntPtr.Zero && GetDpiForMonitor(primary, 0, out dpiX, out dpiY) == 0 && dpiX != 0)
                {
                    _dpi = dpiX;
                }
            }
            catch { }
            return _dpiAware;
        }

        public static bool IsDpiAware() { return _dpiAware; }
        public static uint GetDpi() { return _dpi; }

        public static int[] GetVirtualScreen()
        {
            int vx = GetSystemMetrics(SM_XVIRTUALSCREEN);
            int vy = GetSystemMetrics(SM_YVIRTUALSCREEN);
            int vw = GetSystemMetrics(SM_CXVIRTUALSCREEN);
            int vh = GetSystemMetrics(SM_CYVIRTUALSCREEN);
            if (vw <= 0 || vh <= 0) { vw = GetSystemMetrics(SM_CXSCREEN); vh = GetSystemMetrics(SM_CYSCREEN); vx = 0; vy = 0; }
            return new int[] { vx, vy, vw, vh };
        }

        public static List<MonitorInfo> GetMonitors()
        {
            List<MonitorInfo> result = new List<MonitorInfo>();
            int index = 0;
            EnumMonitorsProc cb = delegate(IntPtr hMonitor, IntPtr hdc, ref RECT rect, IntPtr data)
            {
                MONITORINFOEX info = new MONITORINFOEX();
                info.cbSize = Marshal.SizeOf(typeof(MONITORINFOEX));
                if (GetMonitorInfo(hMonitor, ref info))
                {
                    MonitorInfo mi = new MonitorInfo();
                    mi.Index = index;
                    mi.Primary = (info.dwFlags & 1) != 0;
                    mi.X = info.rcMonitor.Left;
                    mi.Y = info.rcMonitor.Top;
                    mi.Width = info.rcMonitor.Right - info.rcMonitor.Left;
                    mi.Height = info.rcMonitor.Bottom - info.rcMonitor.Top;
                    mi.Device = info.szDevice;
                    uint dpiX = 96; uint dpiY = 96;
                    try { if (GetDpiForMonitor(hMonitor, 0, out dpiX, out dpiY) != 0) { dpiX = _dpi; } } catch { dpiX = _dpi; }
                    if (dpiX == 0) { dpiX = 96; }
                    mi.Dpi = dpiX;
                    mi.Scale = Math.Round(dpiX / 96.0, 3);
                    result.Add(mi);
                    index++;
                }
                return true;
            };
            try { EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, cb, IntPtr.Zero); } catch { }
            if (result.Count == 0)
            {
                // Restricted desktops can refuse monitor enumeration; synthesize the
                // primary monitor from system metrics so callers always get a screen.
                MonitorInfo mi = new MonitorInfo();
                mi.Index = 0;
                mi.Primary = true;
                mi.X = 0;
                mi.Y = 0;
                mi.Width = GetSystemMetrics(SM_CXSCREEN);
                mi.Height = GetSystemMetrics(SM_CYSCREEN);
                mi.Device = "PRIMARY";
                mi.Dpi = _dpi;
                mi.Scale = Math.Round(_dpi / 96.0, 3);
                result.Add(mi);
            }
            else
            {
                bool hasPrimary = false;
                for (int i = 0; i < result.Count; i++) { if (result[i].Primary) { hasPrimary = true; } }
                if (!hasPrimary) { result[0].Primary = true; }
            }
            return result;
        }

        public static string GetProcessName(int pid)
        {
            try { return Process.GetProcessById(pid).ProcessName; } catch { }
            IntPtr handle = IntPtr.Zero;
            try
            {
                handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, (uint)pid);
                if (handle == IntPtr.Zero) { return ""; }
                StringBuilder sb = new StringBuilder(1024);
                uint size = 1024;
                if (!QueryFullProcessImageNameW(handle, 0, sb, ref size)) { return ""; }
                string full = sb.ToString();
                int cut = full.LastIndexOf('\\');
                string leaf = cut >= 0 ? full.Substring(cut + 1) : full;
                int dot = leaf.LastIndexOf('.');
                if (dot > 0) { leaf = leaf.Substring(0, dot); }
                return leaf;
            }
            catch { return ""; }
            finally { if (handle != IntPtr.Zero) { CloseHandle(handle); } }
        }

        public static string GetWindowTitle(IntPtr hWnd)
        {
            int len = GetWindowTextLengthW(hWnd);
            if (len <= 0) { return ""; }
            StringBuilder sb = new StringBuilder(len + 2);
            GetWindowTextW(hWnd, sb, sb.Capacity);
            return sb.ToString();
        }

        public static string GetWindowClass(IntPtr hWnd)
        {
            StringBuilder sb = new StringBuilder(256);
            GetClassNameW(hWnd, sb, sb.Capacity);
            return sb.ToString();
        }

        public static bool IsCloaked(IntPtr hWnd)
        {
            int cloaked;
            try { if (DwmGetWindowAttributeInt(hWnd, 14, out cloaked, 4) == 0) { return cloaked != 0; } } catch { }
            return false;
        }

        public static bool IsTopmost(IntPtr hWnd)
        {
            try
            {
                long style = GetWindowLongPtr(hWnd, GWL_EXSTYLE).ToInt64();
                return (style & WS_EX_TOPMOST) != 0;
            }
            catch { return false; }
        }

        public static WindowInfo DescribeWindow(IntPtr hWnd)
        {
            if (hWnd == IntPtr.Zero || !IsWindow(hWnd)) { return null; }
            WindowInfo w = new WindowInfo();
            w.Hwnd = hWnd.ToInt64();
            w.Title = GetWindowTitle(hWnd);
            w.ClassName = GetWindowClass(hWnd);
            uint pid = 0;
            GetWindowThreadProcessId(hWnd, out pid);
            w.Pid = (int)pid;
            w.Process = GetProcessName((int)pid);
            RECT r;
            if (GetWindowRect(hWnd, out r))
            {
                w.X = r.Left; w.Y = r.Top;
                w.Width = r.Right - r.Left; w.Height = r.Bottom - r.Top;
            }
            w.Visible = IsWindowVisible(hWnd);
            w.Minimized = IsIconic(hWnd);
            w.Maximized = IsZoomed(hWnd);
            w.Cloaked = IsCloaked(hWnd);
            w.Topmost = IsTopmost(hWnd);
            w.Focused = (GetForegroundWindow() == hWnd);
            return w;
        }

        public static List<WindowInfo> GetWindows(bool includeHidden)
        {
            List<WindowInfo> list = new List<WindowInfo>();
            EnumWindowsProc cb = delegate(IntPtr hWnd, IntPtr lParam)
            {
                bool visible = IsWindowVisible(hWnd);
                if (!visible && !includeHidden) { return true; }
                if (GetWindowTextLengthW(hWnd) <= 0) { return true; }
                if (IsCloaked(hWnd)) { return true; }
                WindowInfo w = DescribeWindow(hWnd);
                if (w != null) { list.Add(w); }
                return true;
            };
            EnumWindows(cb, IntPtr.Zero);
            return list;
        }

        public static WindowInfo GetWindow(long hwnd)
        {
            return DescribeWindow(new IntPtr(hwnd));
        }

        public static long GetForegroundHwnd() { return GetForegroundWindow().ToInt64(); }
        public static IntPtr GetForegroundHandle() { return GetForegroundWindow(); }

        public static int[] GetCursorPosArray()
        {
            POINT p;
            if (!GetCursorPos(out p)) { return null; }
            return new int[] { p.X, p.Y };
        }

        public static bool MoveCursor(int x, int y) { return SetCursorPos(x, y); }

        public static bool SendMouseAbsolute(int x, int y, uint buttonFlags, int wheelDelta)
        {
            int[] vs = GetVirtualScreen();
            int vx = vs[0]; int vy = vs[1]; int vw = vs[2]; int vh = vs[3];
            if (vw < 2) { vw = 2; }
            if (vh < 2) { vh = 2; }
            INPUT input = new INPUT();
            input.type = INPUT_MOUSE;
            input.u.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK | buttonFlags;
            input.u.mi.dx = (int)Math.Round((x - vx) * 65535.0 / (vw - 1));
            input.u.mi.dy = (int)Math.Round((y - vy) * 65535.0 / (vh - 1));
            input.u.mi.mouseData = (uint)wheelDelta;
            INPUT[] arr = new INPUT[] { input };
            return SendInput(1, arr, Marshal.SizeOf(typeof(INPUT))) == 1;
        }

        public static bool SendMouseButton(string button, bool down)
        {
            uint flag;
            if (button == "right") { flag = down ? MOUSEEVENTF_RIGHTDOWN : MOUSEEVENTF_RIGHTUP; }
            else if (button == "middle") { flag = down ? MOUSEEVENTF_MIDDLEDOWN : MOUSEEVENTF_MIDDLEUP; }
            else { flag = down ? MOUSEEVENTF_LEFTDOWN : MOUSEEVENTF_LEFTUP; }
            INPUT input = new INPUT();
            input.type = INPUT_MOUSE;
            input.u.mi.dwFlags = flag;
            INPUT[] arr = new INPUT[] { input };
            return SendInput(1, arr, Marshal.SizeOf(typeof(INPUT))) == 1;
        }

        public static bool SendWheel(int delta, bool horizontal)
        {
            INPUT input = new INPUT();
            input.type = INPUT_MOUSE;
            input.u.mi.dwFlags = horizontal ? MOUSEEVENTF_HWHEEL : MOUSEEVENTF_WHEEL;
            input.u.mi.mouseData = (uint)delta;
            INPUT[] arr = new INPUT[] { input };
            return SendInput(1, arr, Marshal.SizeOf(typeof(INPUT))) == 1;
        }

        public static int SendUnicodeText(string text)
        {
            if (text == null || text.Length == 0) { return 0; }
            List<INPUT> inputs = new List<INPUT>();
            for (int i = 0; i < text.Length; i++)
            {
                char c = text[i];
                if (c == '\r') { continue; }
                if (c == '\n')
                {
                    AddKey(inputs, 0x0D, false, false);
                    AddKey(inputs, 0x0D, true, false);
                    continue;
                }
                INPUT down = new INPUT();
                down.type = INPUT_KEYBOARD;
                down.u.ki.wScan = (ushort)c;
                down.u.ki.dwFlags = KEYEVENTF_UNICODE;
                INPUT up = new INPUT();
                up.type = INPUT_KEYBOARD;
                up.u.ki.wScan = (ushort)c;
                up.u.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
                inputs.Add(down);
                inputs.Add(up);
            }
            if (inputs.Count == 0) { return 0; }
            return (int)SendInput((uint)inputs.Count, inputs.ToArray(), Marshal.SizeOf(typeof(INPUT)));
        }

        static void AddKey(List<INPUT> inputs, ushort vk, bool up, bool extended)
        {
            INPUT input = new INPUT();
            input.type = INPUT_KEYBOARD;
            input.u.ki.wVk = vk;
            uint flags = up ? KEYEVENTF_KEYUP : 0;
            if (extended) { flags = flags | KEYEVENTF_EXTENDEDKEY; }
            input.u.ki.dwFlags = flags;
            inputs.Add(input);
        }

        public static bool SendVirtualKey(ushort vk, bool up, bool extended)
        {
            INPUT input = new INPUT();
            input.type = INPUT_KEYBOARD;
            input.u.ki.wVk = vk;
            uint flags = up ? KEYEVENTF_KEYUP : 0;
            if (extended) { flags = flags | KEYEVENTF_EXTENDEDKEY; }
            input.u.ki.dwFlags = flags;
            INPUT[] arr = new INPUT[] { input };
            return SendInput(1, arr, Marshal.SizeOf(typeof(INPUT))) == 1;
        }

        public static bool SetForeground(long hwnd)
        {
            IntPtr h = new IntPtr(hwnd);
            if (!IsWindow(h)) { return false; }
            if (IsIconic(h)) { ShowWindow(h, SW_RESTORE); System.Threading.Thread.Sleep(60); }
            IntPtr fg = GetForegroundWindow();
            uint fgThread = 0;
            if (fg != IntPtr.Zero) { GetWindowThreadProcessId(fg, out fgThread); }
            uint current = GetCurrentThreadId();
            bool attached = false;
            try
            {
                if (fgThread != 0 && fgThread != current) { attached = AttachThreadInput(current, fgThread, true); }
                BringWindowToTop(h);
                SetForegroundWindow(h);
            }
            finally
            {
                if (attached) { AttachThreadInput(current, fgThread, false); }
            }
            System.Threading.Thread.Sleep(40);
            return GetForegroundWindow() == h;
        }

        public static bool ShowWindowState(long hwnd, string state)
        {
            IntPtr h = new IntPtr(hwnd);
            if (!IsWindow(h)) { return false; }
            if (state == "minimize") { return ShowWindow(h, SW_MINIMIZE); }
            if (state == "maximize") { return ShowWindow(h, SW_MAXIMIZE); }
            return ShowWindow(h, SW_RESTORE);
        }

        public static bool SetWindowBounds(long hwnd, int x, int y, int width, int height, bool activate)
        {
            IntPtr h = new IntPtr(hwnd);
            if (!IsWindow(h)) { return false; }
            if (IsIconic(h)) { ShowWindow(h, SW_RESTORE); System.Threading.Thread.Sleep(40); }
            uint flags = SWP_NOZORDER | SWP_SHOWWINDOW;
            if (!activate) { flags = flags | SWP_NOACTIVATE; }
            return SetWindowPos(h, IntPtr.Zero, x, y, width, height, flags);
        }

        public static bool CloseWindow(long hwnd)
        {
            IntPtr h = new IntPtr(hwnd);
            if (!IsWindow(h)) { return false; }
            return PostMessageW(h, 0x0010, IntPtr.Zero, IntPtr.Zero); // WM_CLOSE
        }

        public static bool IsWindowPresent(long hwnd)
        {
            return IsWindow(new IntPtr(hwnd));
        }

        public static int GetCurrentSessionId()
        {
            uint sid = 0;
            ProcessIdToSessionId((uint)Process.GetCurrentProcess().Id, out sid);
            return (int)sid;
        }

        public static bool HasInteractiveDesktop()
        {
            try { return GetProcessWindowStation() != IntPtr.Zero; } catch { return false; }
        }

        public static int[] GetAccurateWindowBounds(long hwnd)
        {
            // DWMWA_EXTENDED_FRAME_BOUNDS == 9: excludes the Win10+ drop-shadow margin.
            IntPtr h = new IntPtr(hwnd);
            RECTDWM ext = new RECTDWM();
            try
            {
                if (DwmGetWindowAttributeRect(h, 9, out ext) == 0 && ext.Right > ext.Left && ext.Bottom > ext.Top)
                {
                    return new int[] { ext.Left, ext.Top, ext.Right - ext.Left, ext.Bottom - ext.Top };
                }
            }
            catch { }
            RECT r;
            if (GetWindowRect(h, out r)) { return new int[] { r.Left, r.Top, r.Right - r.Left, r.Bottom - r.Top }; }
            return null;
        }
    }
}
'@

if (-not ('DshPc.Win32' -as [type])) {
  Add-Type -AssemblyName System.Windows.Forms
  Add-Type -AssemblyName System.Drawing
  Add-Type -TypeDefinition $script:PcNativeTypes -Language CSharp -ErrorAction Stop
}

# endregion

# region -- shared helpers ------------------------------------------------
function Enable-PcDpiAwareness {
  return [DshPc.Win32]::EnableDpiAwareness()
}

function ConvertTo-PcWindowHashtable {
  param($Window)
  if ($null -eq $Window) { return $null }
  return [ordered]@{
    hwnd      = [long]$Window.Hwnd
    title     = [string]$Window.Title
    class     = [string]$Window.ClassName
    pid       = [int]$Window.Pid
    process   = [string]$Window.Process
    rect      = [ordered]@{
      x      = [int]$Window.X
      y      = [int]$Window.Y
      width  = [int]$Window.Width
      height = [int]$Window.Height
    }
    minimized = [bool]$Window.Minimized
    maximized = [bool]$Window.Maximized
    focused   = [bool]$Window.Focused
    topmost   = [bool]$Window.Topmost
  }
}

function Get-PcMonitorList {
  $out = @()
  foreach ($m in [DshPc.Win32]::GetMonitors()) {
    $out += [ordered]@{
      index   = [int]$m.Index
      primary = [bool]$m.Primary
      device  = [string]$m.Device
      rect    = [ordered]@{ x = [int]$m.X; y = [int]$m.Y; width = [int]$m.Width; height = [int]$m.Height }
      dpi     = [int]$m.Dpi
      scale   = [double]$m.Scale
    }
  }
  return $out
}

function Get-PcScreenInfo {
  $vs = [DshPc.Win32]::GetVirtualScreen()
  $monitors = @(Get-PcMonitorList)
  $primary = $null
  foreach ($m in $monitors) { if ($m.primary) { $primary = $m } }
  if ($null -eq $primary -and $monitors.Count -gt 0) { $primary = $monitors[0] }
  $width = 0
  $height = 0
  $dpi = [int][DshPc.Win32]::GetDpi()
  $scale = 1.0
  if ($null -ne $primary) {
    $width = [int]$primary.rect.width
    $height = [int]$primary.rect.height
    $dpi = [int]$primary.dpi
    $scale = [double]$primary.scale
  }
  return [ordered]@{
    width    = [int]$width
    height   = [int]$height
    dpi      = [int]$dpi
    scale    = [double]$scale
    virtual  = [ordered]@{ x = [int]$vs[0]; y = [int]$vs[1]; width = [int]$vs[2]; height = [int]$vs[3] }
    monitors = $monitors
  }
}

function Get-PcWindows {
  param([switch]$IncludeHidden)
  $out = @()
  foreach ($w in [DshPc.Win32]::GetWindows([bool]$IncludeHidden)) {
    $out += ConvertTo-PcWindowHashtable $w
  }
  return $out
}

function Get-PcWindowInfo {
  param([long]$Hwnd)
  return ConvertTo-PcWindowHashtable ([DshPc.Win32]::GetWindow($Hwnd))
}

function Get-PcForegroundWindow {
  $hwnd = [DshPc.Win32]::GetForegroundHwnd()
  if ($hwnd -eq 0) { return $null }
  return Get-PcWindowInfo -Hwnd $hwnd
}

function Get-PcCursorPosition {
  $p = [DshPc.Win32]::GetCursorPosArray()
  if ($null -eq $p) { return [ordered]@{ x = 0; y = 0 } }
  return [ordered]@{ x = [int]$p[0]; y = [int]$p[1] }
}

function Get-PcArg {
  # NOTE: `$Args` is an automatic variable in SIMPLE PowerShell functions, so a plain
  # `param([hashtable]$Args)` cannot be bound (the binder hands over the Object[] of
  # unbound arguments and fails converting it). Advanced functions have no such
  # automatic variable; the [Alias('Args')] keeps the friendly call shape working.
  [CmdletBinding()]
  param([Alias('Args')][hashtable]$OpArgs, [string]$Name, $Default = $null)
  if ($null -eq $OpArgs) { return $Default }
  if (-not $OpArgs.ContainsKey($Name)) { return $Default }
  $v = $OpArgs[$Name]
  if ($null -eq $v) { return $Default }
  if ($v -is [string] -and [string]::IsNullOrWhiteSpace([string]$v)) { return $Default }
  return $v
}

function Test-PcInteractive {
  try {
    $sid = [DshPc.Win32]::GetCurrentSessionId()
    $interactive = [DshPc.Win32]::HasInteractiveDesktop()
    return [ordered]@{ interactive = [bool]($interactive -and $sid -ne 0); sessionId = [int]$sid }
  }
  catch {
    return [ordered]@{ interactive = $false; sessionId = -1 }
  }
}

function Select-PcWindow {
  # [CmdletBinding()] is load-bearing: a SIMPLE function cannot take a parameter named
  # `Args` (PowerShell fills the automatic  with the unbound argument array), so
  # every shared helper that receives the op argument table must be an advanced function.
  [CmdletBinding()]
  # Resolve a single window handle from args.hwnd / args.title / args.pid.
  # Falls back to the foreground window only when -AllowForeground or -Required is set.
  param(
    [hashtable]$Args,
    [switch]$AllowForeground,
    [switch]$Required
  )
  if ($null -ne $Args -and $Args.ContainsKey('hwnd') -and $null -ne $Args['hwnd']) {
    $hwnd = [long]$Args['hwnd']
    if (-not [DshPc.Win32]::IsWindowPresent($hwnd)) {
      throw [PcOpException]::new('E_NO_WINDOW', "window handle $hwnd no longer exists")
    }
    return $hwnd
  }
  if ($null -ne $Args -and $Args.ContainsKey('title') -and -not [string]::IsNullOrEmpty([string]$Args['title'])) {
    $needle = [string]$Args['title']
    $candidates = @()
    foreach ($w in (Get-PcWindows)) {
      if ([string]$w.title -like "*$needle*") { $candidates += $w }
    }
    if ($candidates.Count -eq 1) { return [long]$candidates[0].hwnd }
    if ($candidates.Count -gt 1) {
      $brief = @()
      foreach ($c in $candidates) { $brief += [ordered]@{ hwnd = [long]$c.hwnd; title = [string]$c.title } }
      throw [PcOpException]::new('E_AMBIGUOUS_WINDOW', "title filter '$needle' matched $($candidates.Count) windows", @{ candidates = $brief })
    }
    if ($Required) {
      throw [PcOpException]::new('E_NO_WINDOW', "no visible window title contains '$needle'", @{ title = $needle })
    }
    return $null
  }
  if ($null -ne $Args -and $Args.ContainsKey('pid') -and $null -ne $Args['pid']) {
    $targetPid = [int]$Args['pid']
    foreach ($w in (Get-PcWindows)) {
      if ([int]$w.pid -eq $targetPid) { return [long]$w.hwnd }
    }
    throw [PcOpException]::new('E_NO_WINDOW', "process $targetPid has no visible window", @{ pid = $targetPid })
  }
  if ($AllowForeground -or $Required) {
    $fg = [DshPc.Win32]::GetForegroundHwnd()
    if ($fg -ne 0) { return [long]$fg }
    if ($Required) { throw [PcOpException]::new('E_NO_WINDOW', 'no foreground window') }
  }
  return $null
}
# endregion
