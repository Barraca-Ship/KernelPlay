#ifndef KERNELPLAY_PLATFORM_FILE_IO_HPP
#define KERNELPLAY_PLATFORM_FILE_IO_HPP

#include <cstddef>
#include <cstdint>
#include <string>

namespace kernelplay::platform {

struct FileHandle {
#ifdef _WIN32
    void* native = reinterpret_cast<void*>(static_cast<intptr_t>(-1));
    bool is_open() const noexcept;
#else
    int fd = -1;
    bool is_open() const noexcept { return fd >= 0; }
#endif
};

/// Opens or truncates/creates a binary cache file for thread-safe positional I/O.
FileHandle open_cache_file(const std::string& utf8_path) noexcept;
void close_cache_file(FileHandle& handle) noexcept;

/// Optional preallocation/truncation (`SetFilePointerEx`+`SetEndOfFile` on Windows, `ftruncate` on POSIX).
bool set_cache_file_size(const FileHandle& handle, uint64_t size_bytes) noexcept;

/// Thread-safe positional read (`OVERLAPPED` on Windows, `pread` on POSIX).
bool positional_read(const FileHandle& handle, uint8_t* dest, size_t size, uint64_t offset) noexcept;

/// Thread-safe positional write (`OVERLAPPED` on Windows, `pwrite` on POSIX).
bool positional_write(const FileHandle& handle, const uint8_t* data, size_t size, uint64_t offset) noexcept;

/// Portable directory management backed by `std::filesystem`.
bool create_directories_utf8(const std::string& utf8_path) noexcept;
bool remove_all_utf8(const std::string& utf8_path) noexcept;
uint64_t directory_size_bytes_utf8(const std::string& utf8_path) noexcept;

} // namespace kernelplay::platform

#endif /* KERNELPLAY_PLATFORM_FILE_IO_HPP */
