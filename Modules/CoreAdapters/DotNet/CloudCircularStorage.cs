using System;
using System.Runtime.InteropServices;

namespace KernelPlay.Adapters.Switch
{
    internal static class NativeVfsInterop
    {
        private const string LibraryName = "__Internal";

        [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
        internal static extern unsafe long csvfs_read(
            IntPtr handle,
            ulong offset,
            byte* dest,
            UIntPtr length);

        [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
        internal static extern long csvfs_get_size(IntPtr handle);

        [DllImport(LibraryName, CallingConvention = CallingConvention.Cdecl)]
        internal static extern void csvfs_close(IntPtr handle);
    }

    /// <summary>
    /// Phase 4 adapter skeleton implementing LibHac.Fs.IStorage over KernelPlay's in-process CloudStreamVFS.
    /// Zero-copy P/Invoke into `csvfs_read` using fixed Span pointers.
    /// </summary>
    public sealed class CloudCircularStorage /* : LibHac.Fs.IStorage */ : IDisposable
    {
        private IntPtr _vfsHandle;
        private readonly bool _ownsHandle;
        private readonly long _cachedSize;
        private bool _disposed;

        public CloudCircularStorage(IntPtr vfsHandle, bool ownsHandle = false)
        {
            if (vfsHandle == IntPtr.Zero)
                throw new ArgumentException("Invalid CloudStreamVFS handle.", nameof(vfsHandle));

            _vfsHandle = vfsHandle;
            _ownsHandle = ownsHandle;
            _cachedSize = NativeVfsInterop.csvfs_get_size(_vfsHandle);
        }

        public /* override */ int Read(long offset, Span<byte> destination)
        {
            if (_disposed || _vfsHandle == IntPtr.Zero)
                return -1; // ResultFs.PreconditionViolation equivalent in LibHac

            if (offset < 0 || offset + destination.Length > _cachedSize)
                return -2; // ResultFs.OutOfRange

            if (destination.IsEmpty)
                return 0; // Result.Success

            unsafe
            {
                fixed (byte* destPtr = destination)
                {
                    long bytesRead = NativeVfsInterop.csvfs_read(
                        _vfsHandle,
                        (ulong)offset,
                        destPtr,
                        (UIntPtr)destination.Length);

                    if (bytesRead < 0)
                        return -3; // ResultFs.DataCorrupted / Network read failure
                }
            }

            return 0; // Result.Success
        }

        public /* override */ int Write(long offset, ReadOnlySpan<byte> source)
        {
            // Cloud ROM image (.xci / .nsp) is strictly read-only.
            return -4; // ResultFs.UnsupportedOperation
        }

        public /* override */ int Flush() => 0;

        public /* override */ int SetSize(long size) => -4;

        public /* override */ int GetSize(out long size)
        {
            size = _cachedSize;
            return 0;
        }

        public void Dispose()
        {
            if (_disposed) return;
            _disposed = true;

            if (_ownsHandle && _vfsHandle != IntPtr.Zero)
            {
                NativeVfsInterop.csvfs_close(_vfsHandle);
            }
            _vfsHandle = IntPtr.Zero;
        }
    }
}
