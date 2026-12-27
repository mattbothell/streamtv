# StreamTV's Windows helper, started by main.mjs. Electron can't do these things itself:
#
#   - Listens anywhere in Windows for two media keys a FLIRC receiver can send:
#       Browser Home    -> prints "home", then closes the app that was open and prints "closed <n>"
#       Browser Search  -> prints "keyboard <window> <title>": the remote keyboard, for
#                          typing into the app on screen (<title> is base64 UTF-8)
#   - Takes commands, one per line, on standard input:
#       keyboard              print "keyboard <window> <title>" for the app on screen now
#                             (for the Ctrl+Shift+K shortcut, which Electron receives)
#       type <window> <text>  bring that window back and type the text (base64 UTF-8)
#                             into whatever box has the cursor
#       front <window>        just bring that window back
#       launching             StreamTV is about to open something: windows that appear from
#                             now on are closed by Home
#       home                  the same as Browser Home (for Ctrl+Shift+H, which Electron
#                             receives)
#       close <window>        close the app that window belongs to, and print "closed <n>"
param([int]$ParentPid = 0)
$ErrorActionPreference = 'Stop'

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public static class StreamTvInput {
  [StructLayout(LayoutKind.Sequential)]
  public struct MSG { public IntPtr hwnd; public uint message; public IntPtr wParam; public IntPtr lParam; public uint time; public int x; public int y; }
  [StructLayout(LayoutKind.Sequential)]
  struct MOUSEINPUT { public int dx; public int dy; public uint mouseData; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }
  [StructLayout(LayoutKind.Sequential)]
  struct KEYBDINPUT { public ushort wVk; public ushort wScan; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }
  [StructLayout(LayoutKind.Explicit)]
  struct InputUnion { [FieldOffset(0)] public MOUSEINPUT mi; [FieldOffset(0)] public KEYBDINPUT ki; }
  [StructLayout(LayoutKind.Sequential)]
  struct INPUT { public uint type; public InputUnion u; }

  [DllImport("user32.dll", SetLastError = true)] static extern bool RegisterHotKey(IntPtr hWnd, int id, uint mods, uint vk);
  [DllImport("user32.dll")] static extern int GetMessage(out MSG msg, IntPtr hWnd, uint min, uint max);
  [DllImport("user32.dll")] static extern bool AllowSetForegroundWindow(int pid);
  [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] static extern bool BringWindowToTop(IntPtr hWnd);
  [DllImport("user32.dll")] static extern bool IsWindow(IntPtr hWnd);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
  [DllImport("user32.dll")] static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool attach);
  [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int max);
  [DllImport("user32.dll", SetLastError = true)] static extern uint SendInput(uint count, INPUT[] inputs, int size);

  const uint MOD_NOREPEAT = 0x4000;
  const uint VK_BROWSER_SEARCH = 0xAA;
  const uint VK_BROWSER_HOME = 0xAC;
  const uint WM_HOTKEY = 0x0312;
  const uint INPUT_KEYBOARD = 1;
  const uint KEYEVENTF_KEYUP = 0x2;
  const uint KEYEVENTF_UNICODE = 0x4;
  static readonly object outLock = new object();

  static void Say(string line) { lock (outLock) { Console.WriteLine(line); } }

  /** "keyboard <window> <title>" for the window on screen now, and what it's called. */
  static void ReportForeground() {
    IntPtr w = GetForegroundWindow();
    StringBuilder sb = new StringBuilder(512);
    GetWindowText(w, sb, sb.Capacity);
    string title = sb.ToString();
    if (title.Length == 0) {
      try {
        uint pid; GetWindowThreadProcessId(w, out pid);
        Process p = Process.GetProcessById((int)pid);
        title = p.MainModule.FileVersionInfo.FileDescription ?? p.ProcessName;
      } catch { title = ""; }
    }
    Say("keyboard " + w.ToInt64() + " " + Convert.ToBase64String(Encoding.UTF8.GetBytes(title)));
  }

  /** Brings a window back to the front, even though this helper isn't the front app. */
  static bool Front(IntPtr w) {
    if (!IsWindow(w)) return false;
    if (GetForegroundWindow() == w) return true;
    uint pid;
    uint fgThread = GetWindowThreadProcessId(GetForegroundWindow(), out pid);
    uint me = GetCurrentThreadId();
    // Windows lets a thread that shares input with the front app change the front app.
    bool attached = fgThread != 0 && fgThread != me && AttachThreadInput(me, fgThread, true);
    try { BringWindowToTop(w); SetForegroundWindow(w); }
    finally { if (attached) AttachThreadInput(me, fgThread, false); }
    for (int i = 0; i < 20 && GetForegroundWindow() != w; i++) Thread.Sleep(25);
    return GetForegroundWindow() == w;
  }

  /** Types text as if on a keyboard, character by character (any language or symbol). */
  static void Type(string text) {
    int size = Marshal.SizeOf(typeof(INPUT));
    foreach (char c in text) {
      INPUT[] pair = new INPUT[2];
      pair[0].type = INPUT_KEYBOARD;
      pair[0].u.ki.wScan = c;
      pair[0].u.ki.dwFlags = KEYEVENTF_UNICODE;
      pair[1].type = INPUT_KEYBOARD;
      pair[1].u.ki.wScan = c;
      pair[1].u.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP;
      SendInput(2, pair, size);
      Thread.Sleep(8); // some apps drop keys that arrive all at once
    }
  }

  // --- Home closes the app that was open ---------------------------------------------

  delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
  struct PROCESSENTRY32 {
    public uint dwSize; public uint cntUsage; public uint pid; public IntPtr heap; public uint module; public uint threads;
    public uint parent; public int priority; public uint flags;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string exe;
  }
  [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc fn, IntPtr lParam);
  [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr parent, EnumProc fn, IntPtr lParam);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hWnd);
  [DllImport("user32.dll")] static extern bool PostMessage(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
  [DllImport("dwmapi.dll")] static extern int DwmGetWindowAttribute(IntPtr hWnd, int attr, out int value, int size);
  [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr CreateToolhelp32Snapshot(uint flags, uint pid);
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool Process32FirstW(IntPtr snap, ref PROCESSENTRY32 e);
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool Process32NextW(IntPtr snap, ref PROCESSENTRY32 e);
  [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);

  const uint WM_CLOSE = 0x0010;
  static int streamTv; // StreamTV's process
  static HashSet<IntPtr> before; // windows that were open before StreamTV last opened something
  static readonly object closeLock = new object();

  // Parts of Windows itself, never closed.
  static readonly HashSet<string> keep = new HashSet<string>(StringComparer.OrdinalIgnoreCase) {
    "explorer", "dwm", "csrss", "winlogon", "wininit", "services", "lsass", "svchost", "sihost", "ctfmon", "LogonUI", "LockApp",
    "consent", "SearchHost", "SearchApp", "SearchUI", "StartMenuExperienceHost", "ShellExperienceHost", "ShellHost",
    "TextInputHost", "RuntimeBroker", "ApplicationFrameHost", "SecurityHealthSystray"
  };
  // One browser process holds every window, so once the window has closed the rest is left alone.
  static readonly HashSet<string> browsers = new HashSet<string>(StringComparer.OrdinalIgnoreCase) {
    "msedge", "chrome", "firefox", "brave", "opera", "vivaldi"
  };

  class Target { public IntPtr window; public Process process; public string name; public DateTime started; }

  static HashSet<IntPtr> OpenWindows() {
    HashSet<IntPtr> found = new HashSet<IntPtr>();
    EnumWindows(delegate (IntPtr w, IntPtr l) {
      int cloaked = 0;
      if (IsWindowVisible(w) && !(DwmGetWindowAttribute(w, 14, out cloaked, 4) == 0 && cloaked != 0)) found.Add(w);
      return true;
    }, IntPtr.Zero);
    return found;
  }

  /** The app a window belongs to; null for StreamTV and Windows itself. */
  static Target Find(IntPtr w) {
    try {
      uint pid; GetWindowThreadProcessId(w, out pid);
      if (pid == 0) return null;
      Process p = Process.GetProcessById((int)pid);
      if (p.ProcessName.Equals("ApplicationFrameHost", StringComparison.OrdinalIgnoreCase)) {
        // Windows draws the frame of a Store app; the app itself is a window inside it.
        uint inner = 0;
        EnumChildWindows(w, delegate (IntPtr c, IntPtr l) {
          uint cp; GetWindowThreadProcessId(c, out cp);
          if (cp != 0 && cp != pid) { inner = cp; return false; }
          return true;
        }, IntPtr.Zero);
        if (inner == 0) return null;
        p = Process.GetProcessById((int)inner);
      }
      if (p.Id == streamTv || p.Id == Process.GetCurrentProcess().Id || keep.Contains(p.ProcessName)) return null;
      Target t = new Target();
      t.window = w; t.process = p; t.name = p.ProcessName; t.started = DateTime.MinValue;
      // Reading this also holds on to the process, so its number can't be reused by another.
      try { t.started = p.StartTime; } catch { }
      return t;
    } catch { return null; }
  }

  /** What Home should close: the app on screen, and what has opened since StreamTV opened something. */
  static List<Target> AppsToClose() {
    HashSet<IntPtr> windows = new HashSet<IntPtr>();
    windows.Add(GetForegroundWindow());
    HashSet<IntPtr> old = before;
    if (old != null) foreach (IntPtr w in OpenWindows()) if (!old.Contains(w)) windows.Add(w);
    List<Target> list = new List<Target>();
    foreach (IntPtr w in windows) { Target t = Find(w); if (t != null) list.Add(t); }
    return list;
  }

  static bool Gone(Target t) {
    try { if (t.process.HasExited) return true; } catch { }
    return browsers.Contains(t.name) && !(IsWindow(t.window) && IsWindowVisible(t.window));
  }

  /** Ends a process and everything it started, except StreamTV and Windows itself. */
  static void KillTree(Target t) {
    Dictionary<uint, List<uint>> children = new Dictionary<uint, List<uint>>();
    IntPtr snap = CreateToolhelp32Snapshot(2, 0);
    if (snap != new IntPtr(-1)) {
      PROCESSENTRY32 e = new PROCESSENTRY32();
      e.dwSize = (uint)Marshal.SizeOf(typeof(PROCESSENTRY32));
      for (bool ok = Process32FirstW(snap, ref e); ok; ok = Process32NextW(snap, ref e)) {
        if (!children.ContainsKey(e.parent)) children[e.parent] = new List<uint>();
        children[e.parent].Add(e.pid);
      }
      CloseHandle(snap);
    }
    KillFrom(t.process, t.started, children, 0);
  }
  static void KillFrom(Process p, DateTime started, Dictionary<uint, List<uint>> children, int depth) {
    if (p.Id == streamTv || p.Id == Process.GetCurrentProcess().Id || depth > 20) return;
    List<uint> kids;
    if (children.TryGetValue((uint)p.Id, out kids)) {
      foreach (uint id in kids) {
        try {
          Process c = Process.GetProcessById((int)id);
          // Older than its "parent": that number belonged to another program before.
          if (c.StartTime < started || keep.Contains(c.ProcessName)) continue;
          KillFrom(c, c.StartTime, children, depth + 1);
        } catch { }
      }
    }
    try { p.Kill(); } catch { }
  }

  /** Asks each app to close, so it can save its place, then ends any still running after 1.5 seconds. */
  static void Close(List<Target> list) {
    lock (closeLock) {
      foreach (Target t in list) PostMessage(t.window, WM_CLOSE, IntPtr.Zero, IntPtr.Zero);
      for (int i = 0; i < 30 && !list.TrueForAll(Gone); i++) Thread.Sleep(50);
      foreach (Target t in list) if (!Gone(t)) KillTree(t);
      foreach (Target t in list) { try { if (!browsers.Contains(t.name)) t.process.WaitForExit(1000); } catch { } }
    }
  }

  /** Home was pressed: note what's open before StreamTV covers it, bring StreamTV up, then close the rest. */
  static void Home() {
    List<Target> list = AppsToClose();
    Say("home");
    CloseSoon(list);
  }

  static void CloseSoon(List<Target> list) {
    Thread t = new Thread(delegate () {
      try { Close(list); } catch (Exception e) { Say("error " + e.Message.Replace('\n', ' ')); }
      Say("closed " + list.Count);
    });
    t.IsBackground = true;
    t.Start();
  }

  static void Commands() {
    string line;
    while ((line = Console.In.ReadLine()) != null) {
      try {
        string[] parts = line.Trim().Split(' ');
        if (parts[0] == "keyboard") {
          ReportForeground();
        } else if (parts[0] == "front" && parts.Length >= 2) {
          Front(new IntPtr(long.Parse(parts[1])));
        } else if (parts[0] == "launching") {
          before = OpenWindows();
        } else if (parts[0] == "home") {
          Home();
        } else if (parts[0] == "close" && parts.Length >= 2) {
          List<Target> one = new List<Target>();
          Target t = Find(new IntPtr(long.Parse(parts[1])));
          if (t != null) one.Add(t);
          CloseSoon(one);
        } else if (parts[0] == "type" && parts.Length >= 3) {
          IntPtr w = new IntPtr(long.Parse(parts[1]));
          string text = Encoding.UTF8.GetString(Convert.FromBase64String(parts[2]));
          if (Front(w)) {
            Thread.Sleep(150); // let the app put its cursor back in the box
            Type(text);
            Say("typed");
          } else {
            Say("type-failed");
          }
        }
      } catch (Exception e) {
        Say("error " + e.Message.Replace('\n', ' '));
      }
    }
    Environment.Exit(0); // StreamTV closed our input
  }

  public static void Run(int parentPid) {
    streamTv = parentPid;
    // Quit when StreamTV does, so the keys aren't left taken.
    if (parentPid > 0) {
      Thread watch = new Thread(delegate () {
        while (true) {
          try { if (Process.GetProcessById(parentPid).HasExited) break; } catch { break; }
          Thread.Sleep(2000);
        }
        Environment.Exit(0);
      });
      watch.IsBackground = true;
      watch.Start();
    }
    Thread commands = new Thread(Commands);
    commands.IsBackground = true;
    commands.Start();

    bool home = RegisterHotKey(IntPtr.Zero, 1, MOD_NOREPEAT, VK_BROWSER_HOME);
    bool search = RegisterHotKey(IntPtr.Zero, 2, MOD_NOREPEAT, VK_BROWSER_SEARCH);
    Say("ready home=" + home + " keyboard=" + search);
    MSG msg;
    while (GetMessage(out msg, IntPtr.Zero, 0, 0) > 0) {
      if (msg.message != WM_HOTKEY) continue;
      // This helper got the key press, so Windows lets it hand the screen to StreamTV.
      AllowSetForegroundWindow(-1);
      if (msg.wParam.ToInt32() == 1) Home();
      else ReportForeground();
    }
  }
}
'@

[StreamTvInput]::Run($ParentPid)
