// A stand-in sqlplus.exe for the tests of the Windows wrappers: it runs
// sqlplus inside the Oracle container (docker exec -i <container> sqlplus
// <arguments>) and relays its input and output, byte for byte. A script of
// the tree is run from the container's copy of it: on an input line,
// @"<ANON_RELAY_ROOT>\x\y.sql" becomes @"<ANON_RELAY_TARGET>/x/y.sql".
// docker runs in a job that ends with this process, so that a session the
// wrapper kills ends with it.
using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

static class Relay {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr CreateJobObject(IntPtr attributes, string name);
    [DllImport("kernel32.dll")]
    static extern bool SetInformationJobObject(IntPtr job, int infoClass, IntPtr info, uint length);
    [DllImport("kernel32.dll")]
    static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);

    [StructLayout(LayoutKind.Sequential)]
    struct BasicLimits {
        public long PerProcessUserTimeLimit; public long PerJobUserTimeLimit; public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize; public UIntPtr MaximumWorkingSetSize; public uint ActiveProcessLimit;
        public UIntPtr Affinity; public uint PriorityClass; public uint SchedulingClass;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct IoCounters { public ulong R1, R2, R3, R4, R5, R6; }
    [StructLayout(LayoutKind.Sequential)]
    struct ExtendedLimits {
        public BasicLimits Basic; public IoCounters Io;
        public UIntPtr ProcessMemoryLimit; public UIntPtr JobMemoryLimit; public UIntPtr PeakProcessMemoryUsed; public UIntPtr PeakJobMemoryUsed;
    }

    static void Copy(Stream from, Stream to) {
        byte[] buffer = new byte[8192];
        int n;
        try {
            while ((n = from.Read(buffer, 0, buffer.Length)) > 0) { to.Write(buffer, 0, n); to.Flush(); }
        } catch (IOException) {
        } catch (ObjectDisposedException) {
        }
    }

    static string Rewrite(string line, string root, string target) {
        if (root.Length == 0) return line;
        string key = "@\"" + root + "\\";
        int at = line.IndexOf(key, StringComparison.OrdinalIgnoreCase);
        if (at < 0) return line;
        int start = at + 2;
        int end = line.IndexOf('"', start);
        if (end < 0) return line;
        string rest = line.Substring(start + root.Length + 1, end - start - root.Length - 1).Replace('\\', '/');
        return line.Substring(0, start) + target + "/" + rest + line.Substring(end);
    }

    static int Main(string[] args) {
        string container = Environment.GetEnvironmentVariable("ANON_RELAY_CT") ?? "anonv4-xe";
        string root = (Environment.GetEnvironmentVariable("ANON_RELAY_ROOT") ?? "").TrimEnd('\\');
        string target = Environment.GetEnvironmentVariable("ANON_RELAY_TARGET") ?? "/tmp/v4";
        StringBuilder command = new StringBuilder("exec -i -w " + target + " " + container + " sqlplus");
        foreach (string a in args) command.Append(' ').Append(a);
        ProcessStartInfo info = new ProcessStartInfo("docker", command.ToString());
        info.UseShellExecute = false;
        info.RedirectStandardInput = true;
        info.RedirectStandardOutput = true;
        info.RedirectStandardError = true;
        info.CreateNoWindow = true;
        Process docker = Process.Start(info);

        IntPtr job = CreateJobObject(IntPtr.Zero, null);
        ExtendedLimits limits = new ExtendedLimits();
        limits.Basic.LimitFlags = 0x2000;   // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        int size = Marshal.SizeOf(typeof(ExtendedLimits));
        IntPtr block = Marshal.AllocHGlobal(size);
        Marshal.StructureToPtr(limits, block, false);
        SetInformationJobObject(job, 9, block, (uint)size);
        AssignProcessToJobObject(job, docker.Handle);

        Stream stdout = Console.OpenStandardOutput();
        Stream stderr = Console.OpenStandardError();
        Thread outThread = new Thread(() => Copy(docker.StandardOutput.BaseStream, stdout));
        Thread errThread = new Thread(() => Copy(docker.StandardError.BaseStream, stderr));
        outThread.Start();
        errThread.Start();

        Encoding bytes = Encoding.GetEncoding(28591);
        Thread inThread = new Thread(() => {
            StreamReader input = new StreamReader(Console.OpenStandardInput(), bytes);
            StreamWriter toDocker = new StreamWriter(docker.StandardInput.BaseStream, bytes);
            toDocker.NewLine = "\n";
            toDocker.AutoFlush = true;
            try {
                string line;
                while ((line = input.ReadLine()) != null) toDocker.WriteLine(Rewrite(line, root, target));
                toDocker.Close();
            } catch (IOException) {
            } catch (ObjectDisposedException) {
            }
        });
        inThread.IsBackground = true;
        inThread.Start();

        docker.WaitForExit();
        outThread.Join();
        errThread.Join();
        return docker.ExitCode;
    }
}
