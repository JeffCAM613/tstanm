// Test helper: runs a command in a hidden console of its own and types into
// that console as a person would (WriteConsoleInput), following a steps file:
//   out <file>      the file the command's output goes to (watched by wait)
//   run <command>   the command line (cmd.exe /d /s /c ""x.bat" > "out" 2>&1")
//   wait <text>     until the output holds <text> after the previous match
//   type <text>     the keys of <text>, then Enter
//   sleep <ms>
//   ctrlc           Ctrl+C as a key
// Then waits for the command to end and exits with its exit code. Its own
// notes go to <out>.keys.log.
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

static class Keys {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct StartupInfo {
        public int cb; public string lpReserved; public string lpDesktop; public string lpTitle;
        public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
        public short wShowWindow, cbReserved2; public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct ProcessInformation { public IntPtr hProcess, hThread; public int dwProcessId, dwThreadId; }
    [StructLayout(LayoutKind.Explicit, CharSet = CharSet.Unicode)]
    struct KeyEvent {
        [FieldOffset(0)] public int bKeyDown;
        [FieldOffset(4)] public ushort wRepeatCount;
        [FieldOffset(6)] public ushort wVirtualKeyCode;
        [FieldOffset(8)] public ushort wVirtualScanCode;
        [FieldOffset(10)] public char UnicodeChar;
        [FieldOffset(12)] public uint dwControlKeyState;
    }
    [StructLayout(LayoutKind.Explicit, CharSet = CharSet.Unicode)]
    struct InputRecord {
        [FieldOffset(0)] public ushort EventType;
        [FieldOffset(4)] public KeyEvent Key;
    }

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool CreateProcess(string app, StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags,
                                     IntPtr env, string dir, ref StartupInfo si, out ProcessInformation pi);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool AttachConsole(int pid);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool FreeConsole();
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetConsoleCtrlHandler(IntPtr handler, bool add);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateFile(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool WriteConsoleInput(IntPtr handle, InputRecord[] records, int count, out int written);
    [DllImport("kernel32.dll")] static extern uint WaitForSingleObject(IntPtr handle, uint ms);
    [DllImport("kernel32.dll")] static extern bool GetExitCodeProcess(IntPtr handle, out uint code);
    [DllImport("kernel32.dll")] static extern bool TerminateProcess(IntPtr handle, uint code);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern short VkKeyScan(char c);

    static StreamWriter log;
    static IntPtr input = IntPtr.Zero;
    static int child;

    static void Note(string text) { log.WriteLine(DateTime.Now.ToString("HH:mm:ss.fff") + " " + text); log.Flush(); }

    // The input of the child's console, once it has one.
    static IntPtr Input() {
        if (input != IntPtr.Zero) return input;
        FreeConsole();
        for (int i = 0; i < 100 && !AttachConsole(child); i++) Thread.Sleep(100);
        SetConsoleCtrlHandler(IntPtr.Zero, true);
        input = CreateFile("CONIN$", 0xC0000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
        Note("console input " + (input == new IntPtr(-1) ? "NOT OPENED (" + Marshal.GetLastWin32Error() + ")" : "opened"));
        return input;
    }

    static InputRecord Key(bool down, ushort vk, char c, uint state) {
        InputRecord r = new InputRecord();
        r.EventType = 1;
        r.Key.bKeyDown = down ? 1 : 0;
        r.Key.wRepeatCount = 1;
        r.Key.wVirtualKeyCode = vk;
        r.Key.UnicodeChar = c;
        r.Key.dwControlKeyState = state;
        return r;
    }

    static void Press(ushort vk, char c, uint state) {
        InputRecord[] keys = { Key(true, vk, c, state), Key(false, vk, c, state) };
        int written;
        if (!WriteConsoleInput(Input(), keys, 2, out written)) Note("WriteConsoleInput failed: " + Marshal.GetLastWin32Error());
    }

    static void Type(string text) {
        foreach (char c in text) {
            short scan = VkKeyScan(c);
            uint state = ((scan >> 8) & 1) != 0 ? 0x10u : 0u;
            Press((ushort)(scan & 0xFF), c, state);
            Thread.Sleep(5);
        }
        Press(0x0D, '\r', 0);
    }

    static int Main(string[] args) {
        string[] steps = File.ReadAllLines(args[0]);
        string outFile = null;
        IntPtr process = IntPtr.Zero;
        int from = 0;
        foreach (string step in steps) {
            int space = step.IndexOf(' ');
            string verb = space < 0 ? step : step.Substring(0, space);
            string arg = space < 0 ? "" : step.Substring(space + 1);
            if (verb == "out") {
                outFile = arg;
                log = new StreamWriter(outFile + ".keys.log", false);
            } else if (verb == "run") {
                StartupInfo si = new StartupInfo();
                si.cb = Marshal.SizeOf(typeof(StartupInfo));
                si.dwFlags = 1;          // STARTF_USESHOWWINDOW
                si.wShowWindow = 0;      // SW_HIDE
                ProcessInformation pi;
                if (!CreateProcess(null, new StringBuilder(arg), IntPtr.Zero, IntPtr.Zero, false, 0x10, IntPtr.Zero, null, ref si, out pi)) {
                    Note("CreateProcess failed: " + Marshal.GetLastWin32Error());
                    return 90;
                }
                process = pi.hProcess;
                child = pi.dwProcessId;
                Note("started " + child);
            } else if (verb == "wait") {
                DateTime until = DateTime.Now.AddMinutes(10);
                while (true) {
                    string text = "";
                    try {
                        using (FileStream f = new FileStream(outFile, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                        using (StreamReader r = new StreamReader(f, Encoding.GetEncoding(28591))) text = r.ReadToEnd();
                    } catch (IOException) { }
                    int at = text.IndexOf(arg, Math.Min(from, text.Length), StringComparison.Ordinal);
                    if (at >= 0) { from = at + arg.Length; Note("seen: " + arg); break; }
                    if (WaitForSingleObject(process, 0) == 0) { Note("ended before: " + arg); break; }
                    if (DateTime.Now > until) { Note("timeout: " + arg); TerminateProcess(process, 99); return 91; }
                    Thread.Sleep(200);
                }
            } else if (verb == "type") {
                Type(arg);
                Note("typed " + arg.Length + " characters");
            } else if (verb == "sleep") {
                Thread.Sleep(int.Parse(arg));
            } else if (verb == "ctrlc") {
                Press(0x43, (char)3, 0x08);
                Note("Ctrl+C");
            }
        }
        if (WaitForSingleObject(process, 900000) != 0) { Note("still running: terminated"); TerminateProcess(process, 99); return 92; }
        uint code;
        GetExitCodeProcess(process, out code);
        Note("exit " + code);
        return (int)code;
    }
}
