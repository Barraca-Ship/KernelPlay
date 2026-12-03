#ifndef CLOUD_STREAM_READER_HPP
#define CLOUD_STREAM_READER_HPP

#include "cloud_stream_vfs.h"
#include <cstddef>
#include <cstdint>

namespace kernelplay {

/// Thread-safe C++17 adapter wrapping an injected `CSStreamVTable`.
/// Designed for `dlopen(..., RTLD_NOW | RTLD_LOCAL)` isolated `.framework` cores so
/// PPSSPP (`FileLoader`), Azahar (`FileSys::IOFile`), and DolphiniOS (`DiscIO::BlobReader`)
/// call straight into the function table with ZERO link-time symbol dependency on the host app.
class CloudStreamReader {
public:
    CloudStreamReader() noexcept = default;

    explicit CloudStreamReader(CSStreamVTable vtable) noexcept
        : vtable_(vtable) {}

    bool is_valid() const noexcept {
        return vtable_.context != nullptr
            && vtable_.read != nullptr
            && vtable_.get_size != nullptr;
    }

    uint64_t get_size() const noexcept {
        if (!is_valid()) return 0;
        const int64_t sz = vtable_.get_size(vtable_.context);
        return sz > 0 ? static_cast<uint64_t>(sz) : 0;
    }

    uint32_t get_block_size() const noexcept {
        if (!vtable_.context || !vtable_.get_block_size) return 0;
        return vtable_.get_block_size(vtable_.context);
    }

    /// Synchronous thread-safe read executed directly on the emulator CPU/I/O thread.
    bool read_at(uint64_t offset, size_t size, void* out_ptr, size_t* out_bytes_read = nullptr) const noexcept {
        if (!is_valid() || !out_ptr) return false;
        if (size == 0) {
            if (out_bytes_read) *out_bytes_read = 0;
            return true;
        }
        const int64_t read_res = vtable_.read(vtable_.context, offset, out_ptr, size);
        if (read_res < 0) {
            if (out_bytes_read) *out_bytes_read = 0;
            return false;
        }
        if (out_bytes_read) *out_bytes_read = static_cast<size_t>(read_res);
        return static_cast<size_t>(read_res) == size;
    }

    bool read_telemetry(CSTelemetry& out) const noexcept {
        if (!vtable_.context || !vtable_.get_telemetry) return false;
        return vtable_.get_telemetry(vtable_.context, &out) == CSVFS_OK;
    }

private:
    CSStreamVTable vtable_ {};
};

} // namespace kernelplay

#endif /* CLOUD_STREAM_READER_HPP */
