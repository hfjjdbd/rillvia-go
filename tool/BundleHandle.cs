using System;
using System.IO;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;

namespace FlClash {
    // 所有安全描述符读写都针对已打开的对象，不按路径重新查找。
    public sealed class BundleHandle : IDisposable {
        const uint Dacl = 4, Label = 16, WriteOwner = 0x80000;
        const uint OpenFlags = 0x02200000; // BACKUP_SEMANTICS | OPEN_REPARSE_POINT
        readonly SafeFileHandle handle;
        readonly byte[] original, restore;
        readonly SecurityIdentifier user = WindowsIdentity.GetCurrent().User;
        public readonly string Path;
        public readonly bool Directory;

        [StructLayout(LayoutKind.Sequential)]
        struct FileInfo {
            public FileAttributes Attributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME Created, Accessed, Written;
            public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
        }
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        static extern SafeFileHandle CreateFile(string path, uint access, uint share, IntPtr sa,
                                                uint creation, uint flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern bool GetFileInformationByHandle(SafeFileHandle file, out FileInfo info);
        [DllImport("advapi32.dll", SetLastError=true)]
        static extern bool GetKernelObjectSecurity(SafeFileHandle file, uint part, byte[] sd, uint size, out uint needed);
        [DllImport("advapi32.dll", SetLastError=true)]
        static extern bool SetKernelObjectSecurity(SafeFileHandle file, uint part, byte[] sd);

        static byte[] Bytes(GenericSecurityDescriptor sd) {
            var bytes = new byte[sd.BinaryLength];
            sd.GetBinaryForm(bytes, 0);
            return bytes;
        }
        byte[] Read(uint part) {
            uint size;
            GetKernelObjectSecurity(handle, part, null, 0, out size);
            if (size == 0) throw new Win32Exception();
            var bytes = new byte[size];
            if (!GetKernelObjectSecurity(handle, part, bytes, size, out size)) throw new Win32Exception();
            return bytes;
        }
        static void Write(SafeFileHandle file, uint part, byte[] bytes) {
            if (!SetKernelObjectSecurity(file, part, bytes)) throw new Win32Exception();
        }
        public BundleHandle(string path, bool ancestor) {
            Path = path;
            // 禁止共享删除。祖先只读属性，产物还需 READ_CONTROL | WRITE_DAC。
            handle = CreateFile(path, ancestor ? 0x80u : 0x60080u, 1u,
                                IntPtr.Zero, 3, OpenFlags, IntPtr.Zero);
            if (handle.IsInvalid) throw new Win32Exception();
            try {
                FileInfo info;
                if (!GetFileInformationByHandle(handle, out info)) throw new Win32Exception();
                Directory = (info.Attributes & FileAttributes.Directory) != 0;
                if ((info.Attributes & FileAttributes.ReparsePoint) != 0 || (!Directory && info.Links != 1))
                    throw new IOException("拒绝链接 " + path);
                if (ancestor) {
                    if (!Directory) throw new IOException("祖先不是目录 " + path);
                    return;
                }
                original = Read(Dacl | 1);
                var sd = new RawSecurityDescriptor(original, 0);
                // 内核恢复 AI 标志时还要求同时指定自动继承请求位。
                if ((sd.ControlFlags & ControlFlags.DiscretionaryAclAutoInherited) != 0) {
                    sd.SetFlags(sd.ControlFlags | ControlFlags.DiscretionaryAclAutoInheritRequired);
                    restore = Bytes(sd);
                }
                if (sd.Owner != user || sd.DiscretionaryAcl == null) throw new IOException("产物所有权或 DACL 异常 " + path);
                Verify();
            } catch { Dispose(); throw; }
        }
        public void Grant() {
            var sd = new RawSecurityDescriptor(original, 0);
            var acl = sd.DiscretionaryAcl;
            int i = 0;
            while (i < acl.Count && !acl[i].IsInherited) i++;
            acl.InsertAce(i, new CommonAce(AceFlags.None, AceQualifier.AccessAllowed, (int)WriteOwner, user, false, null));
            Write(handle, Dacl, Bytes(sd));
        }
        public void Medium() {
            using (var writable = CreateFile(Path, WriteOwner | 0x80, 1, IntPtr.Zero, 3, OpenFlags, IntPtr.Zero)) {
                if (writable.IsInvalid) throw new Win32Exception();
                FileInfo a, b;
                if (!GetFileInformationByHandle(handle, out a) || !GetFileInformationByHandle(writable, out b) ||
                    a.Volume != b.Volume || a.IndexHigh != b.IndexHigh || a.IndexLow != b.IndexLow ||
                    (b.Attributes & FileAttributes.ReparsePoint) != 0) throw new IOException("对象已替换 " + Path);
                var sddl = Directory ? "S:(ML;OICI;NW;;;ME)" : "S:(ML;;NW;;;ME)";
                var expected = new RawSecurityDescriptor(sddl);
                Write(writable, Label, Bytes(expected));
                var actual = new RawSecurityDescriptor(Read(Label), 0).SystemAcl;
                if (actual == null || actual.Count != 1 || !actual[0].Equals(expected.SystemAcl[0]))
                    throw new IOException("完整性标签异常 " + Path);
            }
        }
        public void Restore() { Write(handle, Dacl, restore ?? original); }
        public void Verify() {
            var sd = new RawSecurityDescriptor(Read(Dacl), 0);
            var before = new RawSecurityDescriptor(original, 0);
            foreach (GenericAce ace in sd.DiscretionaryAcl) {
                var rule = ace as QualifiedAce;
                if (rule != null && !rule.IsInherited && rule.AceQualifier == AceQualifier.AccessAllowed &&
                    (rule.AccessMask & WriteOwner) != 0) throw new IOException("显式 WRITE_OWNER " + Path);
            }
            if (sd.GetSddlForm(AccessControlSections.Access) != before.GetSddlForm(AccessControlSections.Access))
                throw new IOException("DACL 不一致 " + Path);
        }
        [StructLayout(LayoutKind.Sequential)]
        struct SecurityAttributes {
            public int Length;
            public IntPtr Descriptor;
            public int Inherit;
        }
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        static extern bool CreateDirectory(string path, ref SecurityAttributes security);

        // CreateDirectory 只接受新目录。仅 Rust 临时样本目录在创建时标 Low。
        public static void CreateCheckDirectory(string path, bool cargoTemp) {
            var security = new SecurityAttributes { Length = Marshal.SizeOf<SecurityAttributes>() };
            GCHandle pinned = default;
            try {
                if (cargoTemp) {
                    var label = Bytes(new RawSecurityDescriptor("S:(ML;OICI;NW;;;LW)"));
                    pinned = GCHandle.Alloc(label, GCHandleType.Pinned);
                    security.Descriptor = pinned.AddrOfPinnedObject();
                }
                if (!CreateDirectory(path, ref security)) throw new Win32Exception();
            } finally { if (pinned.IsAllocated) pinned.Free(); }
        }

        // Flutter 会改写已跟踪的生成文件。打开时不截断，核对身份后才通过同一句柄写回。
        public sealed class Snapshot {
            readonly FileInfo identity;
            readonly byte[] bytes;
            static FileStream Open(string path, bool restoreFile, out FileInfo info) {
                var file = CreateFile(path, restoreFile ? 0xC0000000u : 0x80000000u,
                                      1, IntPtr.Zero, 3, OpenFlags, IntPtr.Zero);
                if (file.IsInvalid) throw new Win32Exception();
                try {
                    if (!GetFileInformationByHandle(file, out info)) throw new Win32Exception();
                    if ((info.Attributes & (FileAttributes.Directory | FileAttributes.ReparsePoint)) != 0 ||
                        info.Links != 1) throw new IOException("拒绝链接或目录 " + path);
                    return new FileStream(file, restoreFile ? FileAccess.ReadWrite : FileAccess.Read);
                } catch { file.Dispose(); throw; }
            }
            public Snapshot(string path) {
                using (var file = Open(path, false, out identity))
                using (var memory = new MemoryStream()) {
                    file.CopyTo(memory);
                    bytes = memory.ToArray();
                }
            }
            public void Restore(string path) {
                FileInfo current;
                FileStream file;
                try { file = Open(path, true, out current); }
                catch (Win32Exception e) when (e.NativeErrorCode == 2) {
                    using (var replacement = new FileStream(path, FileMode.CreateNew, FileAccess.Write))
                        replacement.Write(bytes, 0, bytes.Length);
                    throw new IOException("原文件缺失，已从内存重建 " + path);
                }
                using (file) {
                    if (identity.Volume != current.Volume || identity.IndexHigh != current.IndexHigh ||
                        identity.IndexLow != current.IndexLow) throw new IOException("文件已替换 " + path);
                    using (var memory = new MemoryStream()) {
                        file.CopyTo(memory);
                        if (System.Linq.Enumerable.SequenceEqual(bytes, memory.ToArray())) return;
                    }
                    file.Position = 0;
                    file.Write(bytes, 0, bytes.Length);
                    file.SetLength(bytes.Length);
                }
            }
        }
        public void Dispose() { handle.Dispose(); }
    }
}
