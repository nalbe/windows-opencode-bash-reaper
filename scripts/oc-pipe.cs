// oc-pipe.cs - the process/handle primitives of the bash reaper.
//
// Compiled once into a cached DLL by reaper.ps1 (Add-Type -OutputAssembly) and loaded from there by
// every later reaper start. The reaper's job is one thing: make a shell tool call stop waiting for
// output. opencode kills the shell it started, but a call also needs the write end of that shell's
// stdout/stderr pipe closed, and a stranger that inherited the handles keeps it open. So the reaper
// finds every process holding the same pipe object and terminates it.
//
// No job object is involved: the object identity of the pipe is enough, whatever the parent chain of
// the holder looks like (a launcher that exits leaves its survivor's ParentProcessId pointing at a
// dead process, which is exactly the case taskkill /T misses).
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;

public sealed class OcPipe
{
    // ---------------------------------------------------------------- process snapshot
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct PROCESSENTRY32
    {
        public int cbSize;
        public int cntUsage;
        public int th32ProcessID;
        public IntPtr th32DefaultHeapID;
        public int th32ModuleID;
        public int cntThreads;
        public int th32ParentProcessID;
        public int pcPriClassBase;
        public int dwFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
        public string szExeFile;
    }

    [StructLayout(LayoutKind.Sequential)]
    public class ProcRow
    {
        public int Pid;
        public int Parent;
        public string Exe;
        public long Created;
    }

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateToolhelp32Snapshot(int flags, int pid);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool Process32First(IntPtr snapshot, ref PROCESSENTRY32 entry);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool Process32Next(IntPtr snapshot, ref PROCESSENTRY32 entry);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr OpenProcess(int access, bool inherit, int pid);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr handle);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetProcessTimes(IntPtr process, out long creation, out long exit, out long kernel, out long user);

    const int SNAPSHOT_PROCESS = 0x00000002;
    const int PROCESS_QUERY_INFORMATION = 0x0400;
    const int PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
    const int PROCESS_VM_READ = 0x0010;
    const int PROCESS_VM_OPERATION = 0x0008;
    const int PROCESS_DUP_HANDLE = 0x0040;
    const int PROCESS_TERMINATE = 0x0001;
    // what OpenProcess needs for the PEB read (measured on this box with exactly this mask)
    const int QUERY_VM = PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_QUERY_INFORMATION | PROCESS_VM_READ | PROCESS_VM_OPERATION | PROCESS_DUP_HANDLE;
    const int QUERY_DUP = PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_DUP_HANDLE;

    // Direct children of `parentPid` with their image name and creation time (FILETIME ticks).
    public static List<ProcRow> Children(int parentPid)
    {
        List<ProcRow> rows = new List<ProcRow>();
        IntPtr snap = CreateToolhelp32Snapshot(SNAPSHOT_PROCESS, 0);
        if (snap == IntPtr.Zero || (long)snap == -1) return rows;
        try
        {
            PROCESSENTRY32 entry = new PROCESSENTRY32();
            entry.cbSize = Marshal.SizeOf(typeof(PROCESSENTRY32));
            if (!Process32First(snap, ref entry)) return rows;
            do
            {
                if (entry.th32ParentProcessID != parentPid) continue;
                ProcRow row = new ProcRow();
                row.Pid = entry.th32ProcessID;
                row.Parent = entry.th32ParentProcessID;
                row.Exe = entry.szExeFile;
                row.Created = CreationTicks(entry.th32ProcessID);
                rows.Add(row);
            }
            while (Process32Next(snap, ref entry));
        }
        finally { CloseHandle(snap); }
        return rows;
    }

    static long CreationTicks(int pid)
    {
        IntPtr h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (h == IntPtr.Zero) return 0;
        try
        {
            long creation, exit, kernel, user;
            if (!GetProcessTimes(h, out creation, out exit, out kernel, out user)) return 0;
            return creation;
        }
        finally { CloseHandle(h); }
    }

    // A process object is signaled once its process has exited, and it stays open (OpenProcess still
    // succeeds) as long as anybody holds a handle to it - the tool keeps one for the shell it started.
    // So "is it running" is a zero-timeout wait, not an OpenProcess success and not the exit code, which
    // a process is free to set to 259 itself.
    public static bool Alive(int pid)
    {
        IntPtr h = OpenProcess(SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (h == IntPtr.Zero) return false;
        try { return WaitForSingleObject(h, 0) == WAIT_TIMEOUT; }
        finally { CloseHandle(h); }
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);

    const uint WAIT_TIMEOUT = 0x00000102;
    const int SYNCHRONIZE = 0x00100000;

    public static bool Terminate(int pid, uint exitCode)
    {
        IntPtr h = OpenProcess(PROCESS_TERMINATE | PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (h == IntPtr.Zero) return false;
        try { return TerminateProcess(h, exitCode); }
        finally { CloseHandle(h); }
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool TerminateProcess(IntPtr process, uint exitCode);

    // ---------------------------------------------------------------- std handle values
    [StructLayout(LayoutKind.Sequential)]
    struct PROCESS_BASIC_INFORMATION
    {
        public IntPtr ExitStatus;
        public IntPtr PebBaseAddress;
        public IntPtr AffinityMask;
        public IntPtr BasePriority;
        public IntPtr UniqueProcessId;
        public IntPtr InheritedFromUniqueProcessId;
    }

    [DllImport("ntdll.dll")]
    static extern int NtQueryInformationProcess(IntPtr process, int infoClass, ref PROCESS_BASIC_INFORMATION info, int length, out int returnLength);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadProcessMemory(IntPtr process, IntPtr address, byte[] buffer, int size, out int read);

    // x64: PEB+0x20 -> RTL_USER_PROCESS_PARAMETERS, stdin/stdout/stderr at +0x20/+0x28/+0x30.
    // x86 (a 32 bit child read from here): PEB+0x10 -> parameters, std handles at +0x18/+0x20/+0x28.
    static readonly long[][] STD_LAYOUT = new long[][] {
        new long[] { 0x20, 0x20, 0x28, 0x30 },
        new long[] { 0x10, 0x18, 0x20, 0x28 },
    };

    // Handle values of the target's stdin/stdout/stderr, read out of its PEB. Both layouts are tried
    // and the first one whose three values look like handle table slots wins, so a 32 bit child of a
    // 64 bit shell does not end up with garbage. Null when nothing readable was found.
    public static long[] StdHandles(int pid)
    {
        IntPtr h = OpenProcess(QUERY_VM, false, pid);
        if (h == IntPtr.Zero) return null;
        try
        {
            PROCESS_BASIC_INFORMATION pbi = new PROCESS_BASIC_INFORMATION();
            int ret;
            if (NtQueryInformationProcess(h, 0, ref pbi, Marshal.SizeOf(typeof(PROCESS_BASIC_INFORMATION)), out ret) != 0) return null;
            if (pbi.PebBaseAddress == IntPtr.Zero) return null;

            for (int layout = 0; layout < STD_LAYOUT.Length; layout++)
            {
                long[] spec = STD_LAYOUT[layout];
                long parms = ReadPointer(h, (IntPtr)(pbi.PebBaseAddress.ToInt64() + spec[0]));
                if (parms == 0) continue;
                long[] values = new long[3];
                bool ok = true;
                for (int i = 0; i < 3; i++)
                {
                    values[i] = ReadPointer(h, (IntPtr)(parms + spec[i + 1]));
                    if (!LooksLikeHandle(values[i])) { ok = false; break; }
                }
                if (ok) return values;
            }
            return null;
        }
        finally { CloseHandle(h); }
    }

    static long ReadPointer(IntPtr process, IntPtr address)
    {
        byte[] buf = new byte[8];
        int read;
        if (!ReadProcessMemory(process, address, buf, 8, out read) || read < 4) return 0;
        if (read == 4) return BitConverter.ToUInt32(buf, 0);
        return BitConverter.ToInt64(buf, 0);
    }

    // Handle table slots are multiples of 4 and stay below the 28 bit mark on every Windows that
    // still uses a handle table; a bogus read lands far outside that.
    static bool LooksLikeHandle(long value)
    {
        return value > 0 && value < 0x10000000 && (value & 3) == 0;
    }

    // ---------------------------------------------------------------- pipe peers
    // SystemExtendedHandleInformation (class 51) rows. Class 16 truncates the pid to a ushort, which is
    // a needless trap, and class 51 is what Process Explorer reads. Sizes come out right on both bitness
    // because Marshal pads to the alignment of the widest field: 40 on x64, 24+ on x86.
    [StructLayout(LayoutKind.Sequential)]
    struct SYSTEM_HANDLE_ENTRY
    {
        public IntPtr Object;
        public IntPtr ProcessId;
        public IntPtr HandleValue;
        public uint GrantedAccess;
        public ushort CreatorBackTraceIndex;
        public ushort ObjectTypeIndex;
        public uint HandleAttributes;
        public uint Reserved;
    }

    [DllImport("ntdll.dll")]
    static extern int NtQuerySystemInformation(int infoClass, IntPtr buffer, int length, out int returnLength);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DuplicateHandle(IntPtr sourceProcess, IntPtr sourceHandle, IntPtr targetProcess, out IntPtr targetHandle, int access, bool inherit, uint options);

    [DllImport("kernel32.dll")]
    static extern IntPtr GetCurrentProcess();

    [DllImport("kernel32.dll")]
    static extern uint GetCurrentProcessId();

    const int SYSTEM_EXTENDED_HANDLE_INFORMATION = 0x40;
    const int STATUS_INFO_LENGTH_MISMATCH = unchecked((int)0xC0000023);
    // DuplicateHandle asks the object type to map GENERIC_WRITE onto its own write rights, which is the
    // one request that reads the same way for pipes, sockets, consoles and mailslots. Asking for a
    // specific bit instead (FILE_WRITE_DATA = 0x2, not 0x40000, that one is FILE_DELETE_CHILD) works for
    // pipes only.
    const int GENERIC_WRITE = unchecked((int)0x40000000);
    const uint DUPLICATE_SAME_ACCESS = 0x0002;

    public class PeerRow
    {
        public int Pid;
        public long Handle;
        public int TypeIndex;
        public int Access;
        public bool WriteEnd;
    }

    // The kernel object one handle of one process points at: the identity a pipe is known by. It has
    // to be read while the shell is still alive, because the handle table row of a dead process is
    // gone. Answer: {objectPointer, objectTypeIndex}, 0 when nothing was found. The type index is
    // kept because an object address is reused once an object dies, and a same-type match rules out
    // most of that reuse.
    public static long[] PipeObject(int pid, long handleValue)
    {
        long[] none = new long[] { 0, 0 };
        if (handleValue <= 0) return none;
        int count, status;
        IntPtr buffer = LoadTable(out count, out status);
        if (buffer == IntPtr.Zero) return none;
        try
        {
            int entrySize = Marshal.SizeOf(typeof(SYSTEM_HANDLE_ENTRY));
            // The extended header is two pointer-sized words (NumberOfHandles + Reserved) before the rows.
            IntPtr table = (IntPtr)(buffer.ToInt64() + (2L * IntPtr.Size));
            for (int i = 0; i < count; i++)
            {
                SYSTEM_HANDLE_ENTRY e = Entry(table, entrySize, i);
                if (e.ProcessId.ToInt64() != (long)pid) continue;
                if ((e.HandleValue.ToInt64() & 0xFFFFFFFFL) != (handleValue & 0xFFFFFFFFL)) continue;
                return new long[] { e.Object.ToInt64(), (long)e.ObjectTypeIndex };
            }
            return none;
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    // Every process holding a handle to that same object, which for the stdout/stderr pipe of a shell
    // means everyone that inherited it, whatever their parent chain looks like. WriteEnd marks the
    // handles opened for writing, the only ones that can hold an output stream open.
    public static List<PeerRow> PeersByObject(long[] handleObject, int[] excludePids)
    {
        List<PeerRow> peers = new List<PeerRow>();
        if (handleObject == null || handleObject[0] == 0) return peers;
        int count, status;
        IntPtr buffer = LoadTable(out count, out status);
        if (buffer == IntPtr.Zero) return peers;
        try
        {
            int entrySize = Marshal.SizeOf(typeof(SYSTEM_HANDLE_ENTRY));
            // The extended header is two pointer-sized words (NumberOfHandles + Reserved) before the rows.
            IntPtr table = (IntPtr)(buffer.ToInt64() + (2L * IntPtr.Size));
            for (int i = 0; i < count; i++)
            {
                SYSTEM_HANDLE_ENTRY e = Entry(table, entrySize, i);
                if (e.Object.ToInt64() != handleObject[0]) continue;
                if ((long)e.ObjectTypeIndex != handleObject[1]) continue;
                int owner = (int)e.ProcessId.ToInt64();
                if (excludePids != null && Array.IndexOf(excludePids, owner) >= 0) continue;
                PeerRow row = new PeerRow();
                row.Pid = owner;
                row.Handle = e.HandleValue.ToInt64() & 0xFFFFFFFFL;
                row.TypeIndex = e.ObjectTypeIndex;
                row.Access = (int)e.GrantedAccess;
                peers.Add(row);
            }
        }
        finally { Marshal.FreeHGlobal(buffer); }
        // The write-end probe opens processes, so it runs after the table scan is over and its buffer
        // is back.
        foreach (PeerRow row in peers) row.WriteEnd = IsWriteEnd(row.Pid, row.Handle);
        return peers;
    }

    static SYSTEM_HANDLE_ENTRY Entry(IntPtr table, int entrySize, int index)
    {
        return (SYSTEM_HANDLE_ENTRY)Marshal.PtrToStructure((IntPtr)(table.ToInt64() + (long)index * entrySize), typeof(SYSTEM_HANDLE_ENTRY));
    }

    // One snapshot of the system handle table (~150k rows on this box), grown until the query fits.
    static IntPtr LoadTable(out int count, out int status)
    {
        count = 0;
        status = 0;
        int length = 8 * 1024 * 1024;
        while (true)
        {
            IntPtr buffer = Marshal.AllocHGlobal(length);
            int ret;
            status = NtQuerySystemInformation(SYSTEM_EXTENDED_HANDLE_INFORMATION, buffer, length, out ret);
            if (status == STATUS_INFO_LENGTH_MISMATCH)
            {
                Marshal.FreeHGlobal(buffer);
                length *= 2;
                if (length > 512 * 1024 * 1024) return IntPtr.Zero;
                continue;
            }
            if (status != 0) { Marshal.FreeHGlobal(buffer); return IntPtr.Zero; }
            count = Marshal.ReadInt32(buffer);
            return buffer;
        }
    }

    // What the handle table actually looks like from this process: the query status, the row size
    // Marshal settled on, and this process's own rows, whose handles are known good. Used by the
    // self test to tell a broken layout from an empty table.
    public static string SelfDescribe()
    {
        int count, status;
        IntPtr buffer = LoadTable(out count, out status);
        int entrySize = Marshal.SizeOf(typeof(SYSTEM_HANDLE_ENTRY));
        if (buffer == IntPtr.Zero) return "status=0x" + status.ToString("X8") + " count=0 entrySize=" + entrySize;
        try
        {
            // The extended header is two pointer-sized words (NumberOfHandles + Reserved) before the rows.
            IntPtr table = (IntPtr)(buffer.ToInt64() + (2L * IntPtr.Size));
            long self = GetCurrentProcessId();
            System.Text.StringBuilder sb = new System.Text.StringBuilder();
            sb.Append("status=0 count=" + count + " entrySize=" + entrySize + " ptrSize=" + IntPtr.Size + " self=" + self);
            int found = 0;
            for (int i = 0; i < count; i++)
            {
                SYSTEM_HANDLE_ENTRY e = Entry(table, entrySize, i);
                if (e.ProcessId.ToInt64() != self) continue;
                found++;
                if (found <= 6)
                    sb.Append(" [" + e.HandleValue.ToInt64() + ":obj=" + e.Object.ToInt64().ToString("X") + ":type=" + e.ObjectTypeIndex + ":acc=" + e.GrantedAccess.ToString("X") + "]");
            }
            sb.Append(" self_rows=" + found);
            return sb.ToString();
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    // Duplicating with write access only succeeds for a handle that was opened for writing; the
    // duplicate is closed straight away so the reaper never becomes a holder itself.
    static bool IsWriteEnd(int pid, long handleValue)
    {
        IntPtr source = OpenProcess(QUERY_DUP, false, pid);
        if (source == IntPtr.Zero) return false;
        try
        {
            IntPtr dup;
            if (!DuplicateHandle(source, (IntPtr)handleValue, GetCurrentProcess(), out dup, GENERIC_WRITE, false, 0)) return false;
            if (dup == IntPtr.Zero) return false;
            CloseHandle(dup);
            return true;
        }
        finally { CloseHandle(source); }
    }

    // Self test helper: which access masks a duplicate of one handle accepts. Tells a write-end probe
    // that is asking for the wrong bits from a handle that really has no write access.
    public static string ProbeAccess(int pid, long handleValue, int[] masks)
    {
        IntPtr source = OpenProcess(QUERY_DUP, false, pid);
        if (source == IntPtr.Zero) return "openproc_err=" + Marshal.GetLastWin32Error();
        try
        {
            System.Text.StringBuilder sb = new System.Text.StringBuilder();
            foreach (int mask in masks)
            {
                IntPtr dup;
                bool ok = DuplicateHandle(source, (IntPtr)handleValue, GetCurrentProcess(), out dup, mask, false, 0);
                if (!ok) sb.Append(" " + mask.ToString("X") + "=err" + Marshal.GetLastWin32Error());
                else
                {
                    sb.Append(" " + mask.ToString("X") + "=ok");
                    if (dup != IntPtr.Zero) CloseHandle(dup);
                }
            }
            return sb.ToString().Trim();
        }
        finally { CloseHandle(source); }
    }

    // ---------------------------------------------------------------- stdin feed
    static readonly object StdinGate = new object();
    static Queue<string> StdinLines = new Queue<string>();
    static bool StdinClosed;

    // One thread parks on Console.In.ReadLine so the reaper loop never blocks on an idle pipe; the
    // plugin writes ARM/DONE lines into it.
    public static void StartStdin()
    {
        Thread worker = new Thread(new ThreadStart(delegate
        {
            try
            {
                while (true)
                {
                    string line = Console.In.ReadLine();
                    lock (StdinGate)
                    {
                        if (line == null) { StdinClosed = true; break; }
                        StdinLines.Enqueue(line);
                    }
                }
            }
            catch
            {
                lock (StdinGate) { StdinClosed = true; }
            }
        }));
        worker.IsBackground = true;
        worker.Start();
    }

    public static string PollStdin()
    {
        lock (StdinGate)
        {
            if (StdinLines.Count > 0) return StdinLines.Dequeue();
            return null;
        }
    }

    public static bool StdinEnded()
    {
        lock (StdinGate) { return StdinClosed; }
    }
}
