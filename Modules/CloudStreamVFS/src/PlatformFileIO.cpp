#include "PlatformFileIO.hpp"

#include <algorithm>
#include <filesystem>

#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#else
#include <cerrno>
#include <fcntl.h>
#include <unistd.h>
#endif

namespace kernelplay::platform {

namespace fs = std::filesystem;

namespace {

#ifdef _WIN32
std::wstring utf8_to_wide(const std::string& utf8) {
    if (utf8.empty()) return {};
    const int needed = ::MultiByteToWideChar(
        CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0
    );
    if (needed <= 0) return {};
    std::wstring wide(static_cast<size_t>(needed), L'\0');
    ::MultiByteToWideChar(
        CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), wide.data(), needed
    );
    return wide;
}
#endif

fs::path to_fs_path(const std::string& utf8_path) {
#ifdef _WIN32
    return fs::path(utf8_to_wide(utf8_path));
#else
    return fs::path(utf8_path);
#endif
}

} // namespace

#ifdef _WIN32

bool FileHandle::is_open() const noexcept {
    return native != nullptr && native != INVALID_HANDLE_VALUE;
}

FileHandle open_cache_file(const std::string& utf8_path) noexcept {
    FileHandle out;
    const std::wstring wide_path = utf8_to_wide(utf8_path);
    if (wide_path.empty()) return out;

    HANDLE h = ::CreateFileW(
        wide_path.c_str(),
        GENERIC_READ | GENERIC_WRITE,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        nullptr,
        CREATE_ALWAYS,
        FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OVERLAPPED,
        nullptr
    );
    if (h != INVALID_HANDLE_VALUE) {
        out.native = h;
    }
    return out;
}

void close_cache_file(FileHandle& handle) noexcept {
    if (handle.is_open()) {
        ::CloseHandle(static_cast<HANDLE>(handle.native));
        handle.native = INVALID_HANDLE_VALUE;
    }
}

bool set_cache_file_size(const FileHandle& handle, uint64_t size_bytes) noexcept {
    if (!handle.is_open()) return false;
    LARGE_INTEGER li {};
    li.QuadPart = static_cast<LONGLONG>(size_bytes);
    if (!::SetFilePointerEx(static_cast<HANDLE>(handle.native), li, nullptr, FILE_BEGIN)) {
        return false;
    }
    return ::SetEndOfFile(static_cast<HANDLE>(handle.native)) != FALSE;
}

bool positional_read(const FileHandle& handle, uint8_t* dest, size_t size, uint64_t offset) noexcept {
    if (!handle.is_open() || (!dest && size > 0)) return false;
    if (size == 0) return true;

    HANDLE event_handle = ::CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (!event_handle) return false;

    size_t total_read = 0;
    bool success = true;
    while (total_read < size) {
        ::ResetEvent(event_handle);
        const uint64_t cur_offset = offset + total_read;
        OVERLAPPED ov {};
        ov.Offset = static_cast<DWORD>(cur_offset & 0xFFFFFFFFULL);
        ov.OffsetHigh = static_cast<DWORD>((cur_offset >> 32) & 0xFFFFFFFFULL);
        ov.hEvent = event_handle;

        const DWORD chunk = static_cast<DWORD>(std::min<size_t>(size - total_read, 0x40000000ULL));
        DWORD bytes_transferred = 0;
        const BOOL immediate = ::ReadFile(
            static_cast<HANDLE>(handle.native),
            dest + total_read,
            chunk,
            &bytes_transferred,
            &ov
        );

        if (!immediate) {
            const DWORD err = ::GetLastError();
            if (err != ERROR_IO_PENDING) {
                success = false;
                break;
            }
            if (!::GetOverlappedResult(static_cast<HANDLE>(handle.native), &ov, &bytes_transferred, TRUE)) {
                success = false;
                break;
            }
        }

        if (bytes_transferred == 0) {
            success = false;
            break;
        }
        total_read += static_cast<size_t>(bytes_transferred);
    }

    ::CloseHandle(event_handle);
    return success;
}

bool positional_write(const FileHandle& handle, const uint8_t* data, size_t size, uint64_t offset) noexcept {
    if (!handle.is_open() || (!data && size > 0)) return false;
    if (size == 0) return true;

    HANDLE event_handle = ::CreateEventW(nullptr, TRUE, FALSE, nullptr);
    if (!event_handle) return false;

    size_t total_written = 0;
    bool success = true;
    while (total_written < size) {
        ::ResetEvent(event_handle);
        const uint64_t cur_offset = offset + total_written;
        OVERLAPPED ov {};
        ov.Offset = static_cast<DWORD>(cur_offset & 0xFFFFFFFFULL);
        ov.OffsetHigh = static_cast<DWORD>((cur_offset >> 32) & 0xFFFFFFFFULL);
        ov.hEvent = event_handle;

        const DWORD chunk = static_cast<DWORD>(std::min<size_t>(size - total_written, 0x40000000ULL));
        DWORD bytes_transferred = 0;
        const BOOL immediate = ::WriteFile(
            static_cast<HANDLE>(handle.native),
            data + total_written,
            chunk,
            &bytes_transferred,
            &ov
        );

        if (!immediate) {
            const DWORD err = ::GetLastError();
            if (err != ERROR_IO_PENDING) {
                success = false;
                break;
            }
            if (!::GetOverlappedResult(static_cast<HANDLE>(handle.native), &ov, &bytes_transferred, TRUE)) {
                success = false;
                break;
            }
        }

        if (bytes_transferred == 0) {
            success = false;
            break;
        }
        total_written += static_cast<size_t>(bytes_transferred);
    }

    ::CloseHandle(event_handle);
    return success;
}

#else

FileHandle open_cache_file(const std::string& utf8_path) noexcept {
    FileHandle out;
    out.fd = ::open(utf8_path.c_str(), O_CREAT | O_RDWR | O_TRUNC, 0644);
    return out;
}

void close_cache_file(FileHandle& handle) noexcept {
    if (handle.fd >= 0) {
        ::close(handle.fd);
        handle.fd = -1;
    }
}

bool set_cache_file_size(const FileHandle& handle, uint64_t size_bytes) noexcept {
    if (!handle.is_open()) return false;
    return ::ftruncate(handle.fd, static_cast<off_t>(size_bytes)) == 0;
}

bool positional_read(const FileHandle& handle, uint8_t* dest, size_t size, uint64_t offset) noexcept {
    if (!handle.is_open() || (!dest && size > 0)) return false;
    size_t total = 0;
    while (total < size) {
        const ssize_t n = ::pread(
            handle.fd,
            dest + total,
            size - total,
            static_cast<off_t>(offset + total)
        );
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        total += static_cast<size_t>(n);
    }
    return true;
}

bool positional_write(const FileHandle& handle, const uint8_t* data, size_t size, uint64_t offset) noexcept {
    if (!handle.is_open() || (!data && size > 0)) return false;
    size_t written = 0;
    while (written < size) {
        const ssize_t n = ::pwrite(
            handle.fd,
            data + written,
            size - written,
            static_cast<off_t>(offset + written)
        );
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        written += static_cast<size_t>(n);
    }
    return true;
}

#endif

bool create_directories_utf8(const std::string& utf8_path) noexcept {
    if (utf8_path.empty()) return false;
    std::error_code ec;
    const fs::path p = to_fs_path(utf8_path);
    if (fs::exists(p, ec) && fs::is_directory(p, ec)) {
        return true;
    }
    return fs::create_directories(p, ec);
}

bool remove_all_utf8(const std::string& utf8_path) noexcept {
    if (utf8_path.empty()) return false;
    std::error_code ec;
    const fs::path p = to_fs_path(utf8_path);
    if (!fs::exists(p, ec)) {
        return !ec;
    }
    fs::remove_all(p, ec);
    return !ec;
}

uint64_t directory_size_bytes_utf8(const std::string& utf8_path) noexcept {
    std::error_code ec;
    const fs::path p = to_fs_path(utf8_path);
    if (!fs::exists(p, ec)) return 0;

    uint64_t total = 0;
    for (const auto& entry : fs::recursive_directory_iterator(p, ec)) {
        if (ec) break;
        if (entry.is_regular_file(ec)) {
#ifdef _WIN32
            // On Windows NTFS, directory FindData caches 0 bytes while a handle is open and unflushed.
            // Query live stream EOF via GetFileSizeEx with FILE_READ_ATTRIBUTES.
            HANDLE attr_h = ::CreateFileW(
                entry.path().c_str(),
                FILE_READ_ATTRIBUTES,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                nullptr,
                OPEN_EXISTING,
                FILE_ATTRIBUTE_NORMAL,
                nullptr
            );
            if (attr_h != INVALID_HANDLE_VALUE) {
                LARGE_INTEGER li {};
                if (::GetFileSizeEx(attr_h, &li) && li.QuadPart >= 0) {
                    total += static_cast<uint64_t>(li.QuadPart);
                    ::CloseHandle(attr_h);
                    continue;
                }
                ::CloseHandle(attr_h);
            }
#endif
            const auto sz = entry.file_size(ec);
            if (!ec) total += static_cast<uint64_t>(sz);
        }
    }
    return total;
}

} // namespace kernelplay::platform
