#include "KernelDolphinHooks.h"
#include "CloudStreamReader.hpp"

#include <algorithm>
#include <cstring>
#include <list>
#include <memory>
#include <mutex>
#include <unordered_map>
#include <vector>

namespace
{

constexpr uint64_t kBlockSize = 2ULL * 1024ULL * 1024ULL; // 2 MB blocks (Wii/GC profile)
constexpr size_t kMaxCachedBlocks = 12;                   // 24 MB strict RAM cap per stream

struct CachedStreamState
{
  kernelplay::CloudStreamReader reader;
  uint64_t total_size = 0;

  std::mutex cache_mutex;
  std::list<uint64_t> lru;
  struct CacheEntry
  {
    std::vector<uint8_t> data;
    std::list<uint64_t>::iterator lru_it;
  };
  std::unordered_map<uint64_t, CacheEntry> blocks;

  bool read_at(uint64_t offset, void* dst, size_t len, size_t* out_read)
  {
    if (out_read)
      *out_read = 0;
    if (!dst || !reader.is_valid())
      return false;
    if (offset >= total_size || len == 0)
      return true;

    const size_t avail = static_cast<size_t>(std::min<uint64_t>(len, total_size - offset));
    auto* out = static_cast<uint8_t*>(dst);
    size_t done = 0;

    while (done < avail)
    {
      const uint64_t cur = offset + done;
      const uint64_t block_idx = cur / kBlockSize;
      const uint64_t block_off = block_idx * kBlockSize;
      const size_t in_block = static_cast<size_t>(cur - block_off);
      const size_t take = std::min<size_t>(avail - done, static_cast<size_t>(kBlockSize) - in_block);

      std::vector<uint8_t> local_block;
      {
        std::lock_guard<std::mutex> lock(cache_mutex);
        auto it = blocks.find(block_idx);
        if (it != blocks.end())
        {
          lru.splice(lru.begin(), lru, it->second.lru_it);
          std::memcpy(out + done, it->second.data.data() + in_block, take);
          done += take;
          continue;
        }
      }

      const size_t expected = static_cast<size_t>(std::min<uint64_t>(kBlockSize, total_size - block_off));
      local_block.resize(expected);
      size_t fetched = 0;
      if (!reader.read_at(block_off, expected, local_block.data(), &fetched) && fetched == 0)
      {
        if (out_read)
          *out_read = done;
        return false;
      }
      if (fetched < expected)
        local_block.resize(fetched);
      if (in_block >= local_block.size())
        break;

      const size_t usable = std::min(take, local_block.size() - in_block);
      std::memcpy(out + done, local_block.data() + in_block, usable);

      {
        std::lock_guard<std::mutex> lock(cache_mutex);
        if (blocks.find(block_idx) == blocks.end())
        {
          if (blocks.size() >= kMaxCachedBlocks && !lru.empty())
          {
            const uint64_t victim = lru.back();
            lru.pop_back();
            blocks.erase(victim);
          }
          lru.push_front(block_idx);
          blocks.emplace(block_idx, CacheEntry{std::move(local_block), lru.begin()});
        }
      }

      done += usable;
      if (usable < take)
        break;
    }

    if (out_read)
      *out_read = done;
    return true;
  }
};

struct CloudCursorHandle
{
  std::shared_ptr<CachedStreamState> stream;
  uint64_t pos = 0;
};

std::mutex g_stream_mutex;
std::shared_ptr<CachedStreamState> g_active_stream;

std::mutex g_audio_mutex;
KPDolphinAudioPushFn g_audio_push_fn = nullptr;
void* g_audio_push_ctx = nullptr;

}  // namespace

extern "C"
{

void kp_dolphin_set_active_stream(const CSStreamVTable* vtable)
{
  std::lock_guard<std::mutex> lock(g_stream_mutex);
  if (!vtable || !vtable->context || !vtable->read || !vtable->get_size)
  {
    g_active_stream.reset();
    return;
  }
  auto state = std::make_shared<CachedStreamState>();
  state->reader = kernelplay::CloudStreamReader(*vtable);
  state->total_size = state->reader.get_size();
  g_active_stream = std::move(state);
}

void kp_dolphin_clear_active_stream(void)
{
  std::lock_guard<std::mutex> lock(g_stream_mutex);
  g_active_stream.reset();
}

bool kp_dolphin_cloud_is_virtual_path(const char* path)
{
  return path != nullptr && std::strncmp(path, "csvfs://", 8) == 0;
}

int64_t kp_dolphin_cloud_get_size(const char* path)
{
  if (!kp_dolphin_cloud_is_virtual_path(path))
    return -1;
  std::lock_guard<std::mutex> lock(g_stream_mutex);
  if (!g_active_stream)
    return -1;
  return static_cast<int64_t>(g_active_stream->total_size);
}

void* kp_dolphin_cloud_open(const char* path)
{
  if (!kp_dolphin_cloud_is_virtual_path(path))
    return nullptr;
  std::shared_ptr<CachedStreamState> stream;
  {
    std::lock_guard<std::mutex> lock(g_stream_mutex);
    stream = g_active_stream;
  }
  if (!stream || stream->total_size == 0)
    return nullptr;
  return new CloudCursorHandle{std::move(stream), 0};
}

void* kp_dolphin_cloud_duplicate(void* handle)
{
  auto* cursor = static_cast<CloudCursorHandle*>(handle);
  if (!cursor || !cursor->stream)
    return nullptr;
  return new CloudCursorHandle{cursor->stream, 0};
}

void kp_dolphin_cloud_close(void* handle)
{
  delete static_cast<CloudCursorHandle*>(handle);
}

bool kp_dolphin_cloud_seek(void* handle, int64_t offset, int origin)
{
  auto* cursor = static_cast<CloudCursorHandle*>(handle);
  if (!cursor || !cursor->stream)
    return false;

  int64_t target = 0;
  const int64_t sz = static_cast<int64_t>(cursor->stream->total_size);
  if (origin == 0)
    target = offset;
  else if (origin == 1)
    target = static_cast<int64_t>(cursor->pos) + offset;
  else if (origin == 2)
    target = sz + offset;
  else
    return false;

  if (target < 0)
    return false;
  cursor->pos = static_cast<uint64_t>(std::min<int64_t>(target, sz));
  return true;
}

uint64_t kp_dolphin_cloud_tell(void* handle)
{
  auto* cursor = static_cast<CloudCursorHandle*>(handle);
  return (cursor && cursor->stream) ? cursor->pos : UINT64_MAX;
}

uint64_t kp_dolphin_cloud_size(void* handle)
{
  auto* cursor = static_cast<CloudCursorHandle*>(handle);
  return (cursor && cursor->stream) ? cursor->stream->total_size : 0;
}

bool kp_dolphin_cloud_read(void* handle, void* dst, size_t len, size_t* out_read)
{
  if (out_read)
    *out_read = 0;
  auto* cursor = static_cast<CloudCursorHandle*>(handle);
  if (!cursor || !cursor->stream)
    return false;

  size_t read_bytes = 0;
  const bool ok = cursor->stream->read_at(cursor->pos, dst, len, &read_bytes);
  cursor->pos += read_bytes;
  if (out_read)
    *out_read = read_bytes;
  return ok && read_bytes == len;
}

bool kp_dolphin_cloud_read_at(void* handle, uint64_t offset, void* dst, size_t len, size_t* out_read)
{
  if (out_read)
    *out_read = 0;
  auto* cursor = static_cast<CloudCursorHandle*>(handle);
  if (!cursor || !cursor->stream)
    return false;

  size_t read_bytes = 0;
  const bool ok = cursor->stream->read_at(offset, dst, len, &read_bytes);
  if (out_read)
    *out_read = read_bytes;
  return ok && read_bytes == len;
}

void kp_dolphin_set_audio_push(KPDolphinAudioPushFn fn, void* context)
{
  std::lock_guard<std::mutex> lock(g_audio_mutex);
  g_audio_push_fn = fn;
  g_audio_push_ctx = context;
}

bool kp_dolphin_audio_is_registered(void)
{
  std::lock_guard<std::mutex> lock(g_audio_mutex);
  return g_audio_push_fn != nullptr;
}

size_t kp_dolphin_audio_push(const int16_t* stereo_frames, size_t frame_count)
{
  KPDolphinAudioPushFn fn = nullptr;
  void* ctx = nullptr;
  {
    std::lock_guard<std::mutex> lock(g_audio_mutex);
    fn = g_audio_push_fn;
    ctx = g_audio_push_ctx;
  }
  if (!fn || !stereo_frames || frame_count == 0)
    return frame_count;
  return fn(ctx, stereo_frames, frame_count);
}

static std::mutex g_frame_mutex;
static KPDolphinFrameFn g_frame_fn = nullptr;
static void* g_frame_ctx = nullptr;

void kp_dolphin_set_frame_callback(KPDolphinFrameFn fn, void* context)
{
  std::lock_guard<std::mutex> lock(g_frame_mutex);
  g_frame_fn = fn;
  g_frame_ctx = context;
}

void kp_dolphin_frame_tick(void)
{
  KPDolphinFrameFn fn = nullptr;
  void* ctx = nullptr;
  {
    std::lock_guard<std::mutex> lock(g_frame_mutex);
    fn = g_frame_fn;
    ctx = g_frame_ctx;
  }
  if (fn)
    fn(ctx);
}

}  // extern "C"
