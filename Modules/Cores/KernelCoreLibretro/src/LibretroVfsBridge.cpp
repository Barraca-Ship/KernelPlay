#include "LibretroVfsBridge.hpp"

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <mutex>
#include <string>
#include <vector>

#if defined(_WIN32)
#include <io.h>
#else
#include <unistd.h>
#endif

namespace fs = std::filesystem;

struct retro_vfs_file_handle {
    bool is_remote = false;
    std::string path;
    uint64_t pos = 0;
    uint64_t remote_size = 0;
    CSStreamVTable vtable{};
    FILE* local_file = nullptr;
};

struct kp_dir_entry {
    std::string name;
    bool is_dir = false;
};

struct retro_vfs_dir_handle {
    std::vector<kp_dir_entry> entries;
    size_t cursor = 0;
    bool has_current = false;
};

namespace {

std::mutex g_bridge_mutex;
bool g_has_active_stream = false;
CSStreamVTable g_active_stream{};

// Optional real-filesystem alias of the streamed ROM (a sparse placeholder with the stream's
// size). Cores that stat() their content path outside the VFS (Azahar's FileUtil::Exists /
// GetSize) see a real file, while every VFS open/read of that path is served by the stream.
std::mutex g_alias_mutex;
std::string g_stream_alias;

bool starts_with_csvfs(const char* path) {
    if (!path) return false;
    if (std::strncmp(path, "csvfs://", 8) == 0) return true;
    std::lock_guard<std::mutex> lock(g_alias_mutex);
    return !g_stream_alias.empty() && g_stream_alias == path;
}

int64_t seek_file64(FILE* f, int64_t offset, int origin) {
#if defined(_WIN32)
    return _fseeki64(f, offset, origin);
#else
    return fseeko(f, static_cast<off_t>(offset), origin);
#endif
}

int64_t tell_file64(FILE* f) {
#if defined(_WIN32)
    return _ftelli64(f);
#else
    return static_cast<int64_t>(ftello(f));
#endif
}

int truncate_file64(FILE* f, int64_t length) {
    if (length < 0) return -1;
#if defined(_WIN32)
    return _chsize_s(_fileno(f), length) == 0 ? 0 : -1;
#else
    return ftruncate(fileno(f), static_cast<off_t>(length)) == 0 ? 0 : -1;
#endif
}

FILE* open_local_file(const char* path, unsigned mode) {
    const bool read = (mode & RETRO_VFS_FILE_ACCESS_READ) != 0;
    const bool write = (mode & RETRO_VFS_FILE_ACCESS_WRITE) != 0;
    const bool update = (mode & RETRO_VFS_FILE_ACCESS_UPDATE_EXISTING) != 0;

    if (write && read) {
        if (update) {
            if (FILE* f = std::fopen(path, "r+b")) {
                return f;
            }
        }
        return std::fopen(path, "w+b");
    }

    if (write) {
        if (update) {
            if (FILE* f = std::fopen(path, "r+b")) {
                return f;
            }
        }
        return std::fopen(path, "wb");
    }

    if (read) {
        return std::fopen(path, "rb");
    }

    return nullptr;
}

const char* RETRO_CALLCONV vfs_get_path(struct retro_vfs_file_handle* stream) {
    if (!stream) return nullptr;
    return stream->path.c_str();
}

struct retro_vfs_file_handle* RETRO_CALLCONV vfs_open(
    const char* path,
    unsigned mode,
    unsigned hints
) {
    (void)hints;
    if (!path || path[0] == '\0') {
        return nullptr;
    }

    if (starts_with_csvfs(path)) {
        // Remote streaming ROM images are strictly read-only.
        if ((mode & RETRO_VFS_FILE_ACCESS_WRITE) != 0) {
            return nullptr;
        }

        CSStreamVTable vtable{};
        {
            std::lock_guard<std::mutex> lock(g_bridge_mutex);
            if (!g_has_active_stream || !g_active_stream.read || !g_active_stream.get_size) {
                return nullptr;
            }
            vtable = g_active_stream;
        }

        const int64_t remote_size = vtable.get_size(vtable.context);
        if (remote_size < 0) {
            return nullptr;
        }

        auto* handle = new retro_vfs_file_handle();
        handle->is_remote = true;
        handle->path = path;
        handle->pos = 0;
        handle->remote_size = static_cast<uint64_t>(remote_size);
        handle->vtable = vtable;
        handle->local_file = nullptr;
        return handle;
    }

    // Ensure parent directory exists for local write operations (saves/configs).
    if ((mode & RETRO_VFS_FILE_ACCESS_WRITE) != 0) {
        std::error_code ec;
        const fs::path p(path);
        if (p.has_parent_path()) {
            fs::create_directories(p.parent_path(), ec);
        }
    }

    FILE* file = open_local_file(path, mode);
    if (!file) {
        return nullptr;
    }

    auto* handle = new retro_vfs_file_handle();
    handle->is_remote = false;
    handle->path = path;
    handle->local_file = file;
    return handle;
}

int RETRO_CALLCONV vfs_close(struct retro_vfs_file_handle* stream) {
    if (!stream) return -1;
    int result = 0;
    if (!stream->is_remote && stream->local_file) {
        if (std::fclose(stream->local_file) != 0) {
            result = -1;
        }
        stream->local_file = nullptr;
    }
    delete stream;
    return result;
}

int64_t RETRO_CALLCONV vfs_size(struct retro_vfs_file_handle* stream) {
    if (!stream) return -1;
    if (stream->is_remote) {
        return static_cast<int64_t>(stream->remote_size);
    }
    if (!stream->local_file) return -1;

    const int64_t current = tell_file64(stream->local_file);
    if (current < 0) return -1;
    if (seek_file64(stream->local_file, 0, SEEK_END) != 0) return -1;
    const int64_t end_pos = tell_file64(stream->local_file);
    seek_file64(stream->local_file, current, SEEK_SET);
    return end_pos;
}

int64_t RETRO_CALLCONV vfs_truncate(struct retro_vfs_file_handle* stream, int64_t length) {
    if (!stream || stream->is_remote || !stream->local_file) return -1;
    if (std::fflush(stream->local_file) != 0) return -1;
    return truncate_file64(stream->local_file, length);
}

int64_t RETRO_CALLCONV vfs_tell(struct retro_vfs_file_handle* stream) {
    if (!stream) return -1;
    if (stream->is_remote) {
        return static_cast<int64_t>(stream->pos);
    }
    if (!stream->local_file) return -1;
    return tell_file64(stream->local_file);
}

int64_t RETRO_CALLCONV vfs_seek(
    struct retro_vfs_file_handle* stream,
    int64_t offset,
    int seek_position
) {
    if (!stream) return -1;
    if (stream->is_remote) {
        int64_t base = 0;
        switch (seek_position) {
            case RETRO_VFS_SEEK_POSITION_START:
                base = 0;
                break;
            case RETRO_VFS_SEEK_POSITION_CURRENT:
                base = static_cast<int64_t>(stream->pos);
                break;
            case RETRO_VFS_SEEK_POSITION_END:
                base = static_cast<int64_t>(stream->remote_size);
                break;
            default:
                return -1;
        }

        const int64_t target = base + offset;
        if (target < 0) {
            return -1;
        }
        stream->pos = static_cast<uint64_t>(target);
        return target;
    }

    if (!stream->local_file) return -1;
    int origin = SEEK_SET;
    switch (seek_position) {
        case RETRO_VFS_SEEK_POSITION_START:
            origin = SEEK_SET;
            break;
        case RETRO_VFS_SEEK_POSITION_CURRENT:
            origin = SEEK_CUR;
            break;
        case RETRO_VFS_SEEK_POSITION_END:
            origin = SEEK_END;
            break;
        default:
            return -1;
    }
    if (seek_file64(stream->local_file, offset, origin) != 0) {
        return -1;
    }
    return tell_file64(stream->local_file);
}

int64_t RETRO_CALLCONV vfs_read(struct retro_vfs_file_handle* stream, void* s, uint64_t len) {
    if (!stream || !s) return -1;
    if (len == 0) return 0;

    if (stream->is_remote) {
        if (stream->pos >= stream->remote_size) {
            return 0;
        }
        const uint64_t remaining = stream->remote_size - stream->pos;
        const uint64_t target_bytes = std::min(len, remaining);
        auto* out = static_cast<uint8_t*>(s);
        uint64_t total_read = 0;

        while (total_read < target_bytes) {
            const size_t chunk = static_cast<size_t>(
                std::min<uint64_t>(target_bytes - total_read, static_cast<uint64_t>(SIZE_MAX))
            );
            const int64_t n = stream->vtable.read(
                stream->vtable.context,
                stream->pos,
                out + total_read,
                chunk
            );
            if (n < 0) {
                return total_read > 0 ? static_cast<int64_t>(total_read) : -1;
            }
            if (n == 0) {
                break;
            }
            const uint64_t read_u64 = static_cast<uint64_t>(n);
            stream->pos += read_u64;
            total_read += read_u64;
        }

        return static_cast<int64_t>(total_read);
    }

    if (!stream->local_file) return -1;
    const size_t n = std::fread(s, 1, static_cast<size_t>(len), stream->local_file);
    if (n == 0 && std::ferror(stream->local_file)) {
        return -1;
    }
    return static_cast<int64_t>(n);
}

int64_t RETRO_CALLCONV vfs_write(
    struct retro_vfs_file_handle* stream,
    const void* s,
    uint64_t len
) {
    if (!stream || !s || stream->is_remote || !stream->local_file) return -1;
    if (len == 0) return 0;
    const size_t n = std::fwrite(s, 1, static_cast<size_t>(len), stream->local_file);
    if (n == 0 && std::ferror(stream->local_file)) {
        return -1;
    }
    return static_cast<int64_t>(n);
}

int RETRO_CALLCONV vfs_flush(struct retro_vfs_file_handle* stream) {
    if (!stream) return -1;
    if (stream->is_remote) return 0;
    if (!stream->local_file) return -1;
    return std::fflush(stream->local_file) == 0 ? 0 : -1;
}

int RETRO_CALLCONV vfs_remove(const char* path) {
    if (!path || starts_with_csvfs(path)) return -1;
    std::error_code ec;
    return fs::remove(fs::path(path), ec) && !ec ? 0 : -1;
}

int RETRO_CALLCONV vfs_rename(const char* old_path, const char* new_path) {
    if (!old_path || !new_path || starts_with_csvfs(old_path) || starts_with_csvfs(new_path)) {
        return -1;
    }
    std::error_code ec;
    fs::rename(fs::path(old_path), fs::path(new_path), ec);
    return ec ? -1 : 0;
}

int RETRO_CALLCONV vfs_stat_64(const char* path, int64_t* size) {
    if (!path) return 0;

    if (starts_with_csvfs(path)) {
        CSStreamVTable vtable{};
        {
            std::lock_guard<std::mutex> lock(g_bridge_mutex);
            if (!g_has_active_stream || !g_active_stream.get_size) {
                return 0;
            }
            vtable = g_active_stream;
        }
        const int64_t remote_size = vtable.get_size(vtable.context);
        if (remote_size < 0) {
            return 0;
        }
        if (size) *size = remote_size;
        return RETRO_VFS_STAT_IS_VALID;
    }

    std::error_code ec;
    const fs::path p(path);
    const fs::file_status st = fs::status(p, ec);
    if (ec || !fs::exists(st)) {
        return 0;
    }

    int flags = RETRO_VFS_STAT_IS_VALID;
    if (fs::is_directory(st)) {
        flags |= RETRO_VFS_STAT_IS_DIRECTORY;
        if (size) *size = 0;
    } else if (fs::is_regular_file(st)) {
        if (size) {
            const uintmax_t fsize = fs::file_size(p, ec);
            *size = (!ec && fsize <= static_cast<uintmax_t>(INT64_MAX))
                ? static_cast<int64_t>(fsize)
                : INT64_MAX;
        }
    } else {
        flags |= RETRO_VFS_STAT_IS_CHARACTER_SPECIAL;
        if (size) *size = 0;
    }
    return flags;
}

// v3 stat: same as stat_64 with the size clamped to 32 bits.
int RETRO_CALLCONV vfs_stat(const char* path, int32_t* size) {
    int64_t size64 = 0;
    const int flags = vfs_stat_64(path, &size64);
    if (size) {
        *size = size64 > INT32_MAX ? INT32_MAX : static_cast<int32_t>(size64);
    }
    return flags;
}

int RETRO_CALLCONV vfs_mkdir(const char* dir) {
    if (!dir || starts_with_csvfs(dir)) return -1;
    std::error_code ec;
    const fs::path p(dir);
    if (fs::exists(p, ec)) {
        return fs::is_directory(p, ec) ? -2 : -1;
    }
    return fs::create_directories(p, ec) && !ec ? 0 : -1;
}

struct retro_vfs_dir_handle* RETRO_CALLCONV vfs_opendir(const char* dir, bool include_hidden) {
    if (!dir || starts_with_csvfs(dir)) return nullptr;
    std::error_code ec;
    const fs::path p(dir);
    if (!fs::exists(p, ec) || !fs::is_directory(p, ec)) {
        return nullptr;
    }

    auto* dirstream = new retro_vfs_dir_handle();
    for (const auto& entry : fs::directory_iterator(p, ec)) {
        const std::string name = entry.path().filename().string();
        if (!include_hidden && !name.empty() && name[0] == '.') {
            continue;
        }
        std::error_code entry_ec;
        dirstream->entries.push_back(kp_dir_entry{
            name,
            entry.is_directory(entry_ec)
        });
    }
    return dirstream;
}

bool RETRO_CALLCONV vfs_readdir(struct retro_vfs_dir_handle* dirstream) {
    if (!dirstream) return false;
    if (!dirstream->has_current) {
        if (dirstream->entries.empty()) {
            return false;
        }
        dirstream->cursor = 0;
        dirstream->has_current = true;
        return true;
    }
    if (dirstream->cursor + 1 >= dirstream->entries.size()) {
        return false;
    }
    dirstream->cursor += 1;
    return true;
}

const char* RETRO_CALLCONV vfs_dirent_get_name(struct retro_vfs_dir_handle* dirstream) {
    if (!dirstream || !dirstream->has_current || dirstream->cursor >= dirstream->entries.size()) {
        return "";
    }
    return dirstream->entries[dirstream->cursor].name.c_str();
}

bool RETRO_CALLCONV vfs_dirent_is_dir(struct retro_vfs_dir_handle* dirstream) {
    if (!dirstream || !dirstream->has_current || dirstream->cursor >= dirstream->entries.size()) {
        return false;
    }
    return dirstream->entries[dirstream->cursor].is_dir;
}

int RETRO_CALLCONV vfs_closedir(struct retro_vfs_dir_handle* dirstream) {
    if (!dirstream) return -1;
    delete dirstream;
    return 0;
}

struct retro_vfs_interface g_vfs_interface = []() {
    struct retro_vfs_interface iface{};
    iface.get_path = &vfs_get_path;
    iface.open = &vfs_open;
    iface.close = &vfs_close;
    iface.size = &vfs_size;
    iface.tell = &vfs_tell;
    iface.seek = &vfs_seek;
    iface.read = &vfs_read;
    iface.write = &vfs_write;
    iface.flush = &vfs_flush;
    iface.remove = &vfs_remove;
    iface.rename = &vfs_rename;
    iface.truncate = &vfs_truncate;
    iface.stat = &vfs_stat;
    iface.mkdir = &vfs_mkdir;
    iface.opendir = &vfs_opendir;
    iface.readdir = &vfs_readdir;
    iface.dirent_get_name = &vfs_dirent_get_name;
    iface.dirent_is_dir = &vfs_dirent_is_dir;
    iface.closedir = &vfs_closedir;
    iface.stat_64 = &vfs_stat_64;
    return iface;
}();

} // namespace

extern "C" {

void kp_vfs_bridge_set_active_stream(const CSStreamVTable* vtable) {
    std::lock_guard<std::mutex> lock(g_bridge_mutex);
    if (vtable && vtable->read && vtable->get_size) {
        g_active_stream = *vtable;
        g_has_active_stream = true;
    } else {
        g_active_stream = CSStreamVTable{};
        g_has_active_stream = false;
    }
}

void kp_vfs_bridge_clear_active_stream(void) {
    std::lock_guard<std::mutex> lock(g_bridge_mutex);
    g_active_stream = CSStreamVTable{};
    g_has_active_stream = false;
}

void kp_vfs_bridge_set_stream_alias(const char* real_path) {
    std::lock_guard<std::mutex> lock(g_alias_mutex);
    g_stream_alias = (real_path && real_path[0] != '\0') ? std::string(real_path) : std::string();
}

bool kp_vfs_bridge_is_virtual_path(const char* path) {
    return starts_with_csvfs(path);
}

struct retro_vfs_interface* kp_vfs_bridge_get_interface(void) {
    return &g_vfs_interface;
}

bool kp_vfs_bridge_handle_get_interface(struct retro_vfs_interface_info* info) {
    if (!info) return false;
    if (info->required_interface_version > KP_LIBRETRO_VFS_SUPPORTED_VERSION) {
        return false;
    }
    info->required_interface_version = KP_LIBRETRO_VFS_SUPPORTED_VERSION;
    info->iface = &g_vfs_interface;
    return true;
}

} // extern "C"
