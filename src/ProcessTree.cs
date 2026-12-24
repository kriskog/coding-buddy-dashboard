// Which program started which: used to find the session that started another one.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;

namespace CcDash
{
    /// <summary>A running program. Start: Unix ms, or 0 when Windows does not tell.</summary>
    public sealed class ProcInfo { public int Pid, Parent; public string Name; public long Start; }

    public static class ProcessTree
    {
        /// <summary>
        /// Programs in which the user starts sessions of their own: the Claude app, editors and terminals. When a session opens one
        /// of them, the sessions in it are not its helpers. "claude" is also a session that has ended, or the background service.
        /// </summary>
        static readonly HashSet<string> Hosts = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "claude", "explorer", "code", "code - insiders", "vscodium", "codium", "cursor", "windsurf", "zed", "devenv", "windowsterminal",
            "wezterm-gui", "alacritty", "conemu", "conemu64", "mintty", "hyper", "tabby", "warp",
            "idea64", "pycharm64", "webstorm64", "rider64", "clion64", "goland64", "phpstorm64", "rubymine64", "studio64"
        };

        public static bool StartsOwnSessions(string name) => name != null && Hosts.Contains(name);

        /// <summary>
        /// The programs above a process, nearest first. Windows keeps the number of a parent that has ended and can give it to a new
        /// program, so a "parent" that started after its child is none, and the list stops there.
        /// </summary>
        public static List<ProcInfo> Above(int pid, long start, IDictionary<int, ProcInfo> table)
        {
            var list = new List<ProcInfo>();
            var seen = new HashSet<int> { pid };
            while (table.TryGetValue(pid, out var p) && table.TryGetValue(p.Parent, out var above) && seen.Add(above.Pid))
            {
                if (above.Start == 0) above.Start = StartOf(above.Pid);
                if (above.Start == 0 || above.Start > start) break;
                list.Add(above);
                pid = above.Pid; start = above.Start;
            }
            return list;
        }

        static long StartOf(int pid)
        {
            try
            {
                using var p = Process.GetProcessById(pid);
                return new DateTimeOffset(p.StartTime.ToUniversalTime()).ToUnixTimeMilliseconds();
            }
            catch (Exception) { return 0; } // ended, or a program with more rights
        }

        /// <summary>All running programs with their parent, without start times (Above reads those it needs).</summary>
        public static Dictionary<int, ProcInfo> Read()
        {
            var table = new Dictionary<int, ProcInfo>();
            if (!OperatingSystem.IsWindows()) return table;
            var snapshot = CreateToolhelp32Snapshot(2 /* processes */, 0);
            if (snapshot == new IntPtr(-1)) return table;
            try
            {
                var e = new Entry { Size = (uint)Marshal.SizeOf<Entry>() };
                for (bool more = Process32FirstW(snapshot, ref e); more; more = Process32NextW(snapshot, ref e))
                    table[(int)e.Pid] = new ProcInfo { Pid = (int)e.Pid, Parent = (int)e.Parent, Name = Path.GetFileNameWithoutExtension(e.File) };
            }
            finally { CloseHandle(snapshot); }
            return table;
        }

        /// <summary>PROCESSENTRY32W</summary>
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct Entry
        {
            public uint Size, Usage, Pid;
            public IntPtr Heap;
            public uint Module, Threads, Parent;
            public int Priority;
            public uint Flags;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string File;
        }

        [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr CreateToolhelp32Snapshot(uint flags, uint pid);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool Process32FirstW(IntPtr snapshot, ref Entry entry);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool Process32NextW(IntPtr snapshot, ref Entry entry);
        [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    }
}
