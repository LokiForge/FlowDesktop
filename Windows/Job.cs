using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace Flow;

// The child must not outlive Flow, including after an unexpected UI exit.
internal static class Job
{
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern SafeFileHandle CreateJobObjectW(nint attributes, nint name);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetInformationJobObject(SafeFileHandle job, int kind, ref Limits limits, int size);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool AssignProcessToJobObject(SafeFileHandle job, SafeProcessHandle process);

    // JOBOBJECT_EXTENDED_LIMIT_INFORMATION, x64 ABI
    [StructLayout(LayoutKind.Explicit, Size = 144)]
    struct Limits
    {
        [FieldOffset(16)] public uint Flags;
    }

    public static SafeFileHandle Attach(Process child)
    {
        var job = CreateJobObjectW(0, 0);
        var limits = new Limits { Flags = 0x2000 }; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        if (job.IsInvalid || !SetInformationJobObject(job, 9, ref limits, Marshal.SizeOf<Limits>())
            || !AssignProcessToJobObject(job, child.SafeHandle))
        {
            int code = Marshal.GetLastWin32Error();
            job.Dispose();
            throw new Win32Exception(code);
        }
        return job;
    }
}
