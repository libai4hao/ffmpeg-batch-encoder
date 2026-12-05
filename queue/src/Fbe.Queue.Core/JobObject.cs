using System.Runtime.InteropServices;

namespace Fbe.Queue.Core;

/// <summary>
/// 作业对象的最小接口。抽出接口的唯一目的是让"绑定失败"可以被注入：
/// 真实环境里 AssignProcessToJobObject 何时失败（嵌套作业、权限、非 Windows）无法按需复现，
/// 而这条分支正是取消回退最容易写错的地方。
/// </summary>
internal interface IJobObject : IDisposable
{
    bool Available { get; }

    /// <summary>把进程绑进作业。false = 未能绑定，调用方必须准备 process.Kill 回退。</summary>
    bool Assign(IntPtr processHandle);

    /// <summary>
    /// 终止作业内全部进程。返回 false = API 明确失败；
    /// 返回 true 只代表调用成功——作业为空时它也返回 true，所以不能拿它判断"杀掉了什么"。
    /// </summary>
    bool Terminate(uint exitCode);
}

/// <summary>
/// Windows Job Object：把 pwsh + ffmpeg 整个进程树绑进一个作业，
/// 取消超时或应用崩溃时整树终止，不留孤儿 ffmpeg。
/// </summary>
internal sealed class JobObject : IJobObject
{
    private const int JobObjectExtendedLimitInformation = 9;
    private const uint JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x00002000;

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_BASIC_LIMIT_INFORMATION
    {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct IO_COUNTERS
    {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
    {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
        public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateJobObjectW(IntPtr lpJobAttributes, string? lpName);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetInformationJobObject(IntPtr hJob, int infoClass, IntPtr lpJobObjectInfo, uint cbJobObjectInfoLength);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AssignProcessToJobObject(IntPtr hJob, IntPtr hProcess);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool TerminateJobObject(IntPtr hJob, uint uExitCode);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    private IntPtr _handle = IntPtr.Zero;

    public bool Available => _handle != IntPtr.Zero;

    /// <summary>最近一次 Win32 调用的错误码，只用于日志诊断。</summary>
    public int LastError { get; private set; }

    public JobObject()
    {
        _handle = CreateJobObjectW(IntPtr.Zero, null);
        if (_handle == IntPtr.Zero) return;

        var info = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION
        {
            BasicLimitInformation = new JOBOBJECT_BASIC_LIMIT_INFORMATION
            {
                LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            }
        };

        var size = Marshal.SizeOf<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>();
        var buffer = Marshal.AllocHGlobal(size);
        try
        {
            Marshal.StructureToPtr(info, buffer, false);
            if (!SetInformationJobObject(_handle, JobObjectExtendedLimitInformation, buffer, (uint)size))
            {
                CloseHandle(_handle);
                _handle = IntPtr.Zero;
            }
        }
        finally
        {
            Marshal.FreeHGlobal(buffer);
        }
    }

    public bool Assign(IntPtr processHandle)
    {
        if (!Available) return false;
        if (AssignProcessToJobObject(_handle, processHandle)) return true;
        LastError = Marshal.GetLastWin32Error();
        return false;
    }

    public bool Terminate(uint exitCode = 1)
    {
        if (!Available) return false;
        if (TerminateJobObject(_handle, exitCode)) return true;
        LastError = Marshal.GetLastWin32Error();
        return false;
    }

    public void Dispose()
    {
        if (_handle == IntPtr.Zero) return;
        // KILL_ON_JOB_CLOSE：关闭句柄即终止作业内全部进程
        CloseHandle(_handle);
        _handle = IntPtr.Zero;
    }
}
