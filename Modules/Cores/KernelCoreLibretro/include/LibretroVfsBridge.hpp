#ifndef KERNEL_LIBRETRO_VFS_BRIDGE_HPP
#define KERNEL_LIBRETRO_VFS_BRIDGE_HPP

#include "cloud_stream_vfs.h"
#include "libretro.h"

#ifdef __cplusplus
extern "C" {
#endif

/// Supported libretro VFS interface revision (v4: v3 + stat_64).
enum { KP_LIBRETRO_VFS_SUPPORTED_VERSION = 4u };

/// Registers (or updates) the active `CSStreamVTable` used for `csvfs://` virtual paths.
void kp_vfs_bridge_set_active_stream(const CSStreamVTable* vtable);

/// Clears the active remote stream callback table on session shutdown.
void kp_vfs_bridge_clear_active_stream(void);

/// Registers a real path (sparse placeholder) that is routed to the active stream like a
/// `csvfs://` path; pass NULL/"" to clear. For cores that stat() their content path directly.
void kp_vfs_bridge_set_stream_alias(const char* real_path);

/// Returns true when `path` uses the KernelPlay virtual streaming scheme (`csvfs://`) or is
/// the registered stream alias.
bool kp_vfs_bridge_is_virtual_path(const char* path);

/// Handles `RETRO_ENVIRONMENT_GET_VFS_INTERFACE` requests up to v4.
/// Returns true if `info->required_interface_version <= KP_LIBRETRO_VFS_SUPPORTED_VERSION`.
bool kp_vfs_bridge_handle_get_interface(struct retro_vfs_interface_info* info);

/// Returns the singleton `retro_vfs_interface` struct implementing v1-v4 hooks.
struct retro_vfs_interface* kp_vfs_bridge_get_interface(void);

#ifdef __cplusplus
}
#endif

#endif // KERNEL_LIBRETRO_VFS_BRIDGE_HPP
