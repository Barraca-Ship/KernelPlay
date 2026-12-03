// KernelPlay Phase 4D: CloudStreamVFS-backed LibHac storage for MeloVertex (Ryujinx).
// Copied into src/Ryujinx.HLE/KernelPlay/ by scripts/build_melovertex_ios.sh.
//
// The ROM (XCI/NSP/NCA) is never materialized on disk: the host registers a CSStreamVTable
// under a virtual path (kpstream://game-<n>.<ext>) and ProcessLoader opens it through
// CloudCircularStorage, a 4 MB-block ring buffer capped at 12 MB of RAM.

using LibHac;
using LibHac.Fs;
using System;
using System.Collections.Concurrent;
using System.Runtime.InteropServices;
using System.Threading;

namespace KernelPlay.MeloVertex
{
    /// <summary>Mirror of <c>CSStreamVTable</c> from Modules/CloudStreamVFS/include/cloud_stream_vfs.h.</summary>
    [StructLayout(LayoutKind.Sequential)]
    public unsafe struct CSStreamVTableNative
    {
        public IntPtr Context;
        public delegate* unmanaged[Cdecl]<IntPtr, ulong, byte*, nuint, long> Read;
        public delegate* unmanaged[Cdecl]<IntPtr, long> GetSize;
        public delegate* unmanaged[Cdecl]<IntPtr, uint> GetBlockSize;
        public IntPtr GetTelemetry;
    }

    /// <summary>Registry of virtual ROM paths backed by native CloudStreamVFS streams.</summary>
    public static class KernelCloudStreams
    {
        public const string Scheme = "kpstream://";

        private static readonly ConcurrentDictionary<string, CSStreamVTableNative> _streams = new(StringComparer.Ordinal);

        public static bool IsVirtual(string path) =>
            path != null && path.StartsWith(Scheme, StringComparison.Ordinal) && _streams.ContainsKey(path);

        public static unsafe bool Register(string path, in CSStreamVTableNative vtable)
        {
            if (string.IsNullOrEmpty(path) || !path.StartsWith(Scheme, StringComparison.Ordinal))
            {
                return false;
            }

            if (vtable.Read == null || vtable.GetSize == null)
            {
                return false;
            }

            _streams[path] = vtable;
            return true;
        }

        public static bool Unregister(string path) => path != null && _streams.TryRemove(path, out _);

        public static IStorage OpenStorage(string path)
        {
            if (path == null || !_streams.TryGetValue(path, out CSStreamVTableNative vtable))
            {
                throw new System.IO.FileNotFoundException("KernelPlay stream not registered", path);
            }

            return new CloudCircularStorage(vtable);
        }
    }

    /// <summary>
    /// Read-only <see cref="IStorage"/> over a CloudStreamVFS stream. Small reads go through a
    /// ring of at most <see cref="MaxRamBytes"/> / <see cref="BlockSize"/> blocks (LRU); reads of at
    /// least one block are copied straight into the caller's span. Header pinning lives on disk in
    /// the native CloudStreamVFS LRU cache, not here.
    /// </summary>
    public sealed unsafe class CloudCircularStorage : IStorage
    {
        public const int BlockSize = 4 * 1024 * 1024;
        public const long MaxRamBytes = 12L * 1024 * 1024;
        private const int SlotCount = (int)(MaxRamBytes / BlockSize);

        private readonly CSStreamVTableNative _vtable;
        private readonly long _size;
        private readonly object _lock = new();

        private readonly byte*[] _slotData = new byte*[SlotCount];
        private readonly long[] _slotBlock = new long[SlotCount];
        private readonly int[] _slotLength = new int[SlotCount];
        private readonly long[] _slotStamp = new long[SlotCount];
        private long _stamp;
        private int _disposed;

        public CloudCircularStorage(CSStreamVTableNative vtable)
        {
            _vtable = vtable;
            _size = vtable.GetSize(vtable.Context);

            if (_size < 0)
            {
                throw new System.IO.IOException($"CloudStreamVFS get_size failed ({_size})");
            }

            for (int i = 0; i < SlotCount; i++)
            {
                _slotBlock[i] = -1;
            }
        }

        public override Result Read(long offset, Span<byte> destination)
        {
            if (destination.Length == 0)
            {
                return Result.Success;
            }

            if (offset < 0 || offset > _size || destination.Length > _size - offset)
            {
                return ResultFs.OutOfRange.Log();
            }

            if (Volatile.Read(ref _disposed) != 0)
            {
                return ResultFs.PreconditionViolation.Log();
            }

            // Large reads: zero-copy into the caller buffer, bypassing the ring.
            if (destination.Length >= BlockSize)
            {
                fixed (byte* dst = destination)
                {
                    return ReadNative(offset, dst, destination.Length) ? Result.Success : ResultFs.DataCorrupted.Log();
                }
            }

            lock (_lock)
            {
                int copied = 0;

                while (copied < destination.Length)
                {
                    long position = offset + copied;
                    long block = position / BlockSize;
                    int inBlock = (int)(position - block * BlockSize);

                    int slot = AcquireSlot(block);
                    if (slot < 0)
                    {
                        return ResultFs.DataCorrupted.Log();
                    }

                    int available = _slotLength[slot] - inBlock;
                    if (available <= 0)
                    {
                        return ResultFs.DataCorrupted.Log();
                    }

                    int chunk = Math.Min(available, destination.Length - copied);
                    new ReadOnlySpan<byte>(_slotData[slot] + inBlock, chunk).CopyTo(destination.Slice(copied, chunk));
                    copied += chunk;
                }
            }

            return Result.Success;
        }

        // Caller holds _lock.
        private int AcquireSlot(long block)
        {
            int victim = 0;
            long oldest = long.MaxValue;

            for (int i = 0; i < SlotCount; i++)
            {
                if (_slotBlock[i] == block)
                {
                    _slotStamp[i] = ++_stamp;
                    return i;
                }

                if (_slotStamp[i] < oldest)
                {
                    oldest = _slotStamp[i];
                    victim = i;
                }
            }

            if (_slotData[victim] == null)
            {
                _slotData[victim] = (byte*)NativeMemory.Alloc((nuint)BlockSize);
            }

            long start = block * BlockSize;
            int length = (int)Math.Min(BlockSize, _size - start);

            _slotBlock[victim] = -1;

            if (length <= 0 || !ReadNative(start, _slotData[victim], length))
            {
                return -1;
            }

            _slotBlock[victim] = block;
            _slotLength[victim] = length;
            _slotStamp[victim] = ++_stamp;

            return victim;
        }

        private bool ReadNative(long offset, byte* destination, int length)
        {
            int done = 0;

            while (done < length)
            {
                long read = _vtable.Read(_vtable.Context, (ulong)(offset + done), destination + done, (nuint)(length - done));
                if (read <= 0)
                {
                    return false;
                }

                done += (int)read;
            }

            return true;
        }

        public override Result Write(long offset, ReadOnlySpan<byte> source) => ResultFs.UnsupportedOperation.Log();

        public override Result Flush() => Result.Success;

        public override Result SetSize(long size) => ResultFs.UnsupportedOperation.Log();

        public override Result GetSize(out long size)
        {
            size = _size;
            return Result.Success;
        }

        public override Result OperateRange(Span<byte> outBuffer, OperationId operationId, long offset, long size, ReadOnlySpan<byte> inBuffer)
        {
            switch (operationId)
            {
                case OperationId.InvalidateCache:
                    lock (_lock)
                    {
                        for (int i = 0; i < SlotCount; i++)
                        {
                            _slotBlock[i] = -1;
                            _slotStamp[i] = 0;
                        }
                    }

                    return Result.Success;

                case OperationId.QueryRange:
                    outBuffer.Clear();
                    return Result.Success;

                default:
                    return ResultFs.UnsupportedOperation.Log();
            }
        }

        public override void Dispose()
        {
            if (Interlocked.Exchange(ref _disposed, 1) != 0)
            {
                return;
            }

            lock (_lock)
            {
                for (int i = 0; i < SlotCount; i++)
                {
                    if (_slotData[i] != null)
                    {
                        NativeMemory.Free(_slotData[i]);
                        _slotData[i] = null;
                    }

                    _slotBlock[i] = -1;
                }
            }

            base.Dispose();
        }
    }
}
