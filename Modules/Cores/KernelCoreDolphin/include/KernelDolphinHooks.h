#pragma once

#include "cloud_stream_vfs.h"
#include <cstddef>
#include <cstdint>

#ifdef __cplusplus
extern "C" {
#endif

typedef size_t (*KPDolphinAudioPushFn)(void* context, const int16_t* stereo_frames, size_t frame_count);

void kp_dolphin_set_active_stream(const CSStreamVTable* vtable);
void kp_dolphin_clear_active_stream(void);

bool kp_dolphin_cloud_is_virtual_path(const char* path);
int64_t kp_dolphin_cloud_get_size(const char* path);

void* kp_dolphin_cloud_open(const char* path);
void* kp_dolphin_cloud_duplicate(void* handle);
void kp_dolphin_cloud_close(void* handle);
bool kp_dolphin_cloud_seek(void* handle, int64_t offset, int origin);
uint64_t kp_dolphin_cloud_tell(void* handle);
uint64_t kp_dolphin_cloud_size(void* handle);
bool kp_dolphin_cloud_read(void* handle, void* dst, size_t len, size_t* out_read);
bool kp_dolphin_cloud_read_at(void* handle, uint64_t offset, void* dst, size_t len, size_t* out_read);

void kp_dolphin_set_audio_push(KPDolphinAudioPushFn fn, void* context);
bool kp_dolphin_audio_is_registered(void);
size_t kp_dolphin_audio_push(const int16_t* stereo_frames, size_t frame_count);

/// Per-field hook for RetroAchievements: `Callback_NewField` (CPU thread) calls
/// `kp_dolphin_frame_tick`, which forwards to the callback registered by the app (or nothing).
typedef void (*KPDolphinFrameFn)(void* context);
void kp_dolphin_set_frame_callback(KPDolphinFrameFn fn, void* context);
void kp_dolphin_frame_tick(void);

#ifdef __cplusplus
}
#endif
