using System.ComponentModel;
using System.Runtime.InteropServices;

namespace Narwhal;

internal sealed class Credentials(string target = "NarwhalMenu/api.fuckip.me")
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct Credential
    {
        public uint Flags, Type;
        public string Name;
        public nint Comment;
        public long Modified;
        public int Length;
        public nint Blob;
        public int Persist, Count;
        public nint Attributes, Alias;
        public string User;
    }
    [DllImport("advapi32", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool CredReadW(string name, int type, int flags, out nint result);
    [DllImport("advapi32", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool CredWriteW(ref Credential value, int flags);
    [DllImport("advapi32", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern bool CredDeleteW(string name, int type, int flags);
    [DllImport("advapi32")] static extern void CredFree(nint memory);

    static void Check()
    {
        if (Marshal.GetLastWin32Error() != 1168) throw new Win32Exception();
    }
    public string? Read()
    {
        if (!CredReadW(target, 1, 0, out var ptr)) { Check(); return null; }
        try
        {
            var c = Marshal.PtrToStructure<Credential>(ptr);
            return Marshal.PtrToStringUni(c.Blob, c.Length / 2);
        }
        finally { CredFree(ptr); }
    }
    public void Save(string value)
    {
        var c = new Credential
        {
            Name = target,
            Type = 1,
            Persist = 2,
            User = "API Key",
            Blob = Marshal.StringToCoTaskMemUni(value),
            Length = value.Length * 2
        };
        try { if (!CredWriteW(ref c, 0)) throw new Win32Exception(); }
        finally { Marshal.ZeroFreeCoTaskMemUnicode(c.Blob); }
    }
    public void Delete()
    {
        if (!CredDeleteW(target, 1, 0)) Check();
    }
}
