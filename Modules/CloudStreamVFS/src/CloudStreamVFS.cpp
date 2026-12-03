#include "CloudStreamVFS.hpp"

#include <algorithm>
#include <chrono>
#include <cstring>

namespace kernelplay {

std::string CloudStreamVFS::sanitize_component(const std::string& raw) {
    if (raw.empty()) return "unknown";
    std::string out;
    out.reserve(raw.size());
    for (unsigned char c : raw) {
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
            (c >= '0' && c <= '9') || c == '-' || c == '_') {
            out.push_back(static_cast<char>(c));
        } else {
            out.push_back('_');
        }
    }
    return out.empty() ? "unknown" : out;
}

int32_t CloudStreamVFS::purge_cache_directory(const std::string& cache_root, const std::string& game_id) {
    if (cache_root.empty()) return CSVFS_ERR_INVALID_ARG;
    std::string target = cache_root;
    if (!game_id.empty()) {
        if (target.back() != '/' && target.back() != '\\') target.push_back('/');
        target += sanitize_component(game_id);
    }
    return platform::remove_all_utf8(target) ? CSVFS_OK : CSVFS_ERR_IO;
}

std::unique_ptr<CloudStreamVFS> CloudStreamVFS::create(
    const CSOpenOptions& options,
    const CSHttpTransport& transport,
    int32_t& out_error
) {
    if (!options.game_id || !options.remote_url || !options.cache_root_dir ||
        !transport.head || !transport.fetch_range) {
        out_error = CSVFS_ERR_INVALID_ARG;
        return nullptr;
    }

    const uint32_t block_size = std::max<uint32_t>(64u * 1024u, options.block_size_bytes);
    const uint64_t disk_limit = std::max<uint64_t>(block_size, options.disk_cache_limit_bytes);
    const uint32_t ram_limit = std::max<uint32_t>(block_size, options.max_ram_buffer_bytes);
    const uint32_t max_concurrent = std::max<uint32_t>(
        1u,
        std::min<uint32_t>(
            options.max_concurrent_downloads > 0 ? options.max_concurrent_downloads : 2u,
            ram_limit / block_size
        )
    );

    uint64_t remote_size = options.known_remote_size_bytes;
    CSHeadResult head_res {};
    if (!transport.head(transport.context, options.remote_url, &head_res)) {
        if (head_res.status_code == 401 || head_res.status_code == 403) {
            out_error = CSVFS_ERR_AUTH;
        } else if (!head_res.accept_ranges_bytes && head_res.status_code != 0) {
            out_error = CSVFS_ERR_RANGE_UNSUPPORTED;
        } else {
            out_error = CSVFS_ERR_TRANSPORT;
        }
        return nullptr;
    }

    if (!head_res.accept_ranges_bytes) {
        out_error = CSVFS_ERR_RANGE_UNSUPPORTED;
        return nullptr;
    }
    if (head_res.content_length > 0) {
        remote_size = static_cast<uint64_t>(head_res.content_length);
    }
    if (remote_size == 0) {
        out_error = CSVFS_ERR_TRANSPORT;
        return nullptr;
    }

    const std::string sanitized_id = sanitize_component(options.game_id);
    std::string cache_root(options.cache_root_dir);
    while (!cache_root.empty() && (cache_root.back() == '/' || cache_root.back() == '\\')) {
        cache_root.pop_back();
    }
    const std::string game_dir = cache_root + "/" + sanitized_id;
    const std::string cache_file = game_dir + "/cache.bin";

    // Start from a clean per-game directory so crash leftovers never poison slot indices.
    platform::remove_all_utf8(game_dir);
    if (!platform::create_directories_utf8(game_dir)) {
        out_error = CSVFS_ERR_IO;
        return nullptr;
    }

    platform::FileHandle file_handle = platform::open_cache_file(cache_file);
    if (!file_handle.is_open()) {
        out_error = CSVFS_ERR_IO;
        return nullptr;
    }

    out_error = CSVFS_OK;
    return std::unique_ptr<CloudStreamVFS>(new CloudStreamVFS(
        sanitized_id,
        options.remote_url,
        game_dir,
        cache_file,
        file_handle,
        remote_size,
        disk_limit,
        block_size,
        options.pinned_header_bytes,
        ram_limit,
        max_concurrent,
        options.read_ahead_blocks,
        transport
    ));
}

CloudStreamVFS::CloudStreamVFS(
    std::string game_id,
    std::string remote_url,
    std::string game_cache_dir,
    std::string cache_file_path,
    platform::FileHandle cache_file,
    uint64_t remote_size_bytes,
    uint64_t disk_cache_limit_bytes,
    uint32_t block_size_bytes,
    uint64_t pinned_header_bytes,
    uint32_t max_ram_buffer_bytes,
    uint32_t max_concurrent_downloads,
    uint32_t read_ahead_blocks,
    CSHttpTransport transport
)
    : game_id_(std::move(game_id)),
      remote_url_(std::move(remote_url)),
      game_cache_dir_(std::move(game_cache_dir)),
      cache_file_path_(std::move(cache_file_path)),
      cache_file_(cache_file),
      remote_size_bytes_(remote_size_bytes),
      block_size_bytes_(block_size_bytes),
      total_blocks_((remote_size_bytes + block_size_bytes - 1) / block_size_bytes),
      pinned_header_bytes_(pinned_header_bytes),
      max_slots_(static_cast<uint32_t>(std::max<uint64_t>(1, disk_cache_limit_bytes / block_size_bytes))),
      disk_cache_limit_bytes_(static_cast<uint64_t>(max_slots_) * block_size_bytes),
      max_ram_buffer_bytes_(max_ram_buffer_bytes),
      max_concurrent_downloads_(max_concurrent_downloads),
      read_ahead_blocks_(read_ahead_blocks),
      transport_(transport) {
    slots_.resize(max_slots_);
    block_to_slot_.reserve(max_slots_);
    read_ahead_thread_ = std::thread(&CloudStreamVFS::read_ahead_worker_loop, this);
}

CloudStreamVFS::~CloudStreamVFS() {
    close_and_purge();
}

void CloudStreamVFS::close_and_purge() {
    bool expected = false;
    if (!closed_.compare_exchange_strong(expected, true)) {
        return;
    }

    if (transport_.cancel_all) {
        transport_.cancel_all(transport_.context);
    }

    {
        std::lock_guard<std::mutex> lock(budget_mutex_);
        budget_cv_.notify_all();
    }
    {
        std::lock_guard<std::mutex> lock(ra_mutex_);
        read_ahead_queue_.clear();
        ra_cv_.notify_all();
    }
    {
        std::lock_guard<std::mutex> lock(state_mutex_);
        slot_cv_.notify_all();
        for (auto& kv : in_flight_) {
            std::lock_guard<std::mutex> ilock(kv.second->mutex);
            kv.second->done = true;
            kv.second->status = CSVFS_ERR_CANCELLED;
            kv.second->cv.notify_all();
        }
    }

    if (read_ahead_thread_.joinable()) {
        read_ahead_thread_.join();
    }

    platform::close_cache_file(cache_file_);
    platform::remove_all_utf8(game_cache_dir_);
    disk_cache_used_bytes_.store(0);
    cached_block_count_.store(0);
}

void CloudStreamVFS::handle_memory_warning() {
    std::lock_guard<std::mutex> lock(ra_mutex_);
    read_ahead_cancelled_.fetch_add(read_ahead_queue_.size());
    read_ahead_queue_.clear();
}

// MARK: - LRU Intrusive List (O(1), Zero Heap Allocation per Touch)

void CloudStreamVFS::unlink_lru_locked(int32_t slot_idx) {
    SlotEntry& s = slots_[slot_idx];
    if (s.lru_prev != -1) {
        slots_[s.lru_prev].lru_next = s.lru_next;
    } else if (lru_head_ == slot_idx) {
        lru_head_ = s.lru_next;
    }

    if (s.lru_next != -1) {
        slots_[s.lru_next].lru_prev = s.lru_prev;
    } else if (lru_tail_ == slot_idx) {
        lru_tail_ = s.lru_prev;
    }

    s.lru_prev = -1;
    s.lru_next = -1;
}

void CloudStreamVFS::push_mru_locked(int32_t slot_idx) {
    SlotEntry& s = slots_[slot_idx];
    s.lru_prev = -1;
    s.lru_next = lru_head_;
    if (lru_head_ != -1) {
        slots_[lru_head_].lru_prev = slot_idx;
    }
    lru_head_ = slot_idx;
    if (lru_tail_ == -1) {
        lru_tail_ = slot_idx;
    }
}

void CloudStreamVFS::touch_lru_locked(int32_t slot_idx) {
    if (lru_head_ == slot_idx) return;
    unlink_lru_locked(slot_idx);
    push_mru_locked(slot_idx);
}

int32_t CloudStreamVFS::find_evictable_lru_slot_locked() const {
    int32_t cursor = lru_tail_;
    while (cursor != -1) {
        const SlotEntry& candidate = slots_[cursor];
        if (!candidate.is_pinned && !candidate.is_writing && candidate.active_readers == 0) {
            return cursor;
        }
        cursor = candidate.lru_prev;
    }
    cursor = lru_tail_;
    while (cursor != -1) {
        const SlotEntry& candidate = slots_[cursor];
        if (!candidate.is_writing && candidate.active_readers == 0) {
            return cursor;
        }
        cursor = candidate.lru_prev;
    }
    return -1;
}

int32_t CloudStreamVFS::reserve_slot_for_write_locked(
    std::unique_lock<std::mutex>& state_lock,
    uint64_t block_idx,
    uint64_t byte_length,
    bool is_pinned
) {
    for (uint32_t i = 0; i < max_slots_; ++i) {
        if (!slots_[i].occupied && !slots_[i].is_writing) {
            SlotEntry& s = slots_[i];
            s.occupied = true;
            s.is_writing = true;
            s.is_pinned = is_pinned;
            s.block_index = block_idx;
            s.byte_length = byte_length;
            cached_block_count_.fetch_add(1);
            disk_cache_used_bytes_.fetch_add(byte_length);
            return static_cast<int32_t>(i);
        }
    }

    while (!closed_.load()) {
        const int32_t victim = find_evictable_lru_slot_locked();
        if (victim >= 0) {
            SlotEntry& s = slots_[victim];
            unlink_lru_locked(victim);
            block_to_slot_.erase(s.block_index);
            const uint64_t prev_len = s.byte_length;
            s.is_writing = true;
            s.is_pinned = is_pinned;
            s.block_index = block_idx;
            s.byte_length = byte_length;
            evicted_block_count_.fetch_add(1);
            disk_cache_used_bytes_.store(disk_cache_used_bytes_.load() - prev_len + byte_length);
            return victim;
        }
        slot_cv_.wait(state_lock);
    }

    return -1;
}

// MARK: - Strict RAM Transfer Budget

bool CloudStreamVFS::acquire_ram_budget(uint64_t bytes_needed, bool is_read_ahead) {
    std::unique_lock<std::mutex> lock(budget_mutex_);
    if (!is_read_ahead) {
        waiting_demand_count_++;
    }

    budget_cv_.wait(lock, [&]() {
        if (closed_.load()) return true;
        if (active_downloads_ >= max_concurrent_downloads_) return false;
        if (ram_used_bytes_ + bytes_needed > max_ram_buffer_bytes_) return false;
        if (is_read_ahead && waiting_demand_count_ > 0) return false;
        return true;
    });

    if (!is_read_ahead) {
        waiting_demand_count_--;
    }

    if (closed_.load()) {
        return false;
    }

    active_downloads_++;
    ram_used_bytes_ += bytes_needed;
    return true;
}

void CloudStreamVFS::release_ram_budget(uint64_t bytes_released) {
    std::lock_guard<std::mutex> lock(budget_mutex_);
    if (ram_used_bytes_ >= bytes_released) {
        ram_used_bytes_ -= bytes_released;
    } else {
        ram_used_bytes_ = 0;
    }
    if (active_downloads_ > 0) {
        active_downloads_--;
    }
    budget_cv_.notify_all();
}

// MARK: - Block Download & Deduplication

int32_t CloudStreamVFS::download_and_store_block(
    uint64_t block_idx,
    const std::shared_ptr<InFlightBlock>& inflight,
    bool is_read_ahead
) {
    int32_t final_status = CSVFS_ERR_TRANSPORT;

    auto finish_inflight = [&](int32_t status) {
        {
            std::lock_guard<std::mutex> slock(state_mutex_);
            in_flight_.erase(block_idx);
        }
        {
            std::lock_guard<std::mutex> ilock(inflight->mutex);
            inflight->status = status;
            inflight->done = true;
        }
        inflight->cv.notify_all();
    };

    const uint64_t block_start = block_idx * block_size_bytes_;
    if (block_start >= remote_size_bytes_) {
        finish_inflight(CSVFS_ERR_OUT_OF_BOUNDS);
        return CSVFS_ERR_OUT_OF_BOUNDS;
    }

    const uint64_t expected_len = std::min<uint64_t>(block_size_bytes_, remote_size_bytes_ - block_start);
    if (!acquire_ram_budget(expected_len, is_read_ahead)) {
        finish_inflight(CSVFS_ERR_CANCELLED);
        return CSVFS_ERR_CANCELLED;
    }

    std::vector<uint8_t> transfer_buffer(static_cast<size_t>(expected_len));
    CSRangeResult range_res {};
    const auto t0 = std::chrono::steady_clock::now();
    total_http_requests_.fetch_add(1);

    const bool ok = transport_.fetch_range(
        transport_.context,
        remote_url_.c_str(),
        block_start,
        block_start + expected_len - 1,
        transfer_buffer.data(),
        transfer_buffer.size(),
        &range_res
    );

    const auto t1 = std::chrono::steady_clock::now();
    const double elapsed_sec = std::max(1e-6, std::chrono::duration<double>(t1 - t0).count());

    if (!ok || range_res.cancelled || closed_.load()) {
        release_ram_budget(expected_len);
        if (range_res.cancelled || closed_.load()) {
            final_status = CSVFS_ERR_CANCELLED;
        } else if (range_res.status_code == 401 || range_res.status_code == 403) {
            final_status = CSVFS_ERR_AUTH;
        } else {
            final_status = CSVFS_ERR_TRANSPORT;
        }
        finish_inflight(final_status);
        return final_status;
    }

    if (range_res.bytes_received != expected_len) {
        release_ram_budget(expected_len);
        finish_inflight(CSVFS_ERR_TRANSPORT);
        return CSVFS_ERR_TRANSPORT;
    }

    instant_speed_mbps_.store((static_cast<double>(expected_len) / 1048576.0) / elapsed_sec);

    const uint32_t max_pinnable = max_slots_ > 1 ? max_slots_ - 1 : 0;
    const uint64_t requested_pinned_blocks = (pinned_header_bytes_ + block_size_bytes_ - 1) / block_size_bytes_;
    const bool pin_this_block = block_idx < std::min<uint64_t>(requested_pinned_blocks, max_pinnable);

    int32_t slot_idx = -1;
    {
        std::unique_lock<std::mutex> slock(state_mutex_);
        if (closed_.load()) {
            release_ram_budget(expected_len);
            finish_inflight(CSVFS_ERR_CANCELLED);
            return CSVFS_ERR_CANCELLED;
        }
        slot_idx = reserve_slot_for_write_locked(slock, block_idx, expected_len, pin_this_block);
    }

    if (slot_idx < 0) {
        release_ram_budget(expected_len);
        finish_inflight(CSVFS_ERR_CANCELLED);
        return CSVFS_ERR_CANCELLED;
    }

    const uint64_t disk_offset = static_cast<uint64_t>(slot_idx) * static_cast<uint64_t>(block_size_bytes_);
    const bool write_ok = platform::positional_write(
        cache_file_,
        transfer_buffer.data(),
        static_cast<size_t>(expected_len),
        disk_offset
    );

    transfer_buffer.clear();
    transfer_buffer.shrink_to_fit();
    release_ram_budget(expected_len);

    {
        std::lock_guard<std::mutex> slock(state_mutex_);
        SlotEntry& s = slots_[slot_idx];
        s.is_writing = false;
        if (write_ok && !closed_.load()) {
            block_to_slot_[block_idx] = static_cast<uint32_t>(slot_idx);
            push_mru_locked(slot_idx);
            final_status = CSVFS_OK;
        } else {
            s.occupied = false;
            s.is_pinned = false;
            if (cached_block_count_.load() > 0) {
                cached_block_count_.fetch_sub(1);
            }
            if (disk_cache_used_bytes_.load() >= expected_len) {
                disk_cache_used_bytes_.fetch_sub(expected_len);
            }
            final_status = closed_.load() ? CSVFS_ERR_CANCELLED : CSVFS_ERR_IO;
        }
        slot_cv_.notify_all();
    }

    if (is_read_ahead && final_status == CSVFS_OK) {
        read_ahead_completed_.fetch_add(1);
    }

    finish_inflight(final_status);
    return final_status;
}

int32_t CloudStreamVFS::read_single_block(
    uint64_t block_idx,
    uint64_t offset_in_block,
    uint8_t* dest,
    size_t bytes_to_copy
) {
    bool counted_metric = false;

    while (!closed_.load()) {
        std::shared_ptr<InFlightBlock> inflight_to_wait;
        std::shared_ptr<InFlightBlock> inflight_to_lead;

        {
            std::unique_lock<std::mutex> slock(state_mutex_);
            if (closed_.load()) return CSVFS_ERR_CANCELLED;

            auto cached_it = block_to_slot_.find(block_idx);
            if (cached_it != block_to_slot_.end()) {
                const uint32_t slot_idx = cached_it->second;
                SlotEntry& s = slots_[slot_idx];
                if (s.occupied && !s.is_writing && s.block_index == block_idx) {
                    if (!counted_metric) {
                        cache_hits_.fetch_add(1);
                        counted_metric = true;
                    }
                    touch_lru_locked(static_cast<int32_t>(slot_idx));
                    s.active_readers++;
                    const uint64_t disk_offset = static_cast<uint64_t>(slot_idx) * static_cast<uint64_t>(block_size_bytes_)
                                               + offset_in_block;

                    slock.unlock();
                    const bool read_ok = platform::positional_read(cache_file_, dest, bytes_to_copy, disk_offset);
                    slock.lock();

                    s.active_readers--;
                    if (s.active_readers == 0) {
                        slot_cv_.notify_all();
                    }
                    return read_ok ? CSVFS_OK : CSVFS_ERR_IO;
                }
            }

            if (!counted_metric) {
                cache_misses_.fetch_add(1);
                counted_metric = true;
            }

            auto inflight_it = in_flight_.find(block_idx);
            if (inflight_it != in_flight_.end()) {
                inflight_to_wait = inflight_it->second;
            } else {
                inflight_to_lead = std::make_shared<InFlightBlock>();
                in_flight_[block_idx] = inflight_to_lead;
            }
        }

        if (inflight_to_wait) {
            std::unique_lock<std::mutex> ilock(inflight_to_wait->mutex);
            inflight_to_wait->cv.wait(ilock, [&]() {
                return inflight_to_wait->done || closed_.load();
            });
            if (closed_.load()) return CSVFS_ERR_CANCELLED;
            if (inflight_to_wait->status != CSVFS_OK) {
                return inflight_to_wait->status;
            }
            continue;
        }

        if (inflight_to_lead) {
            const int32_t dl_status = download_and_store_block(block_idx, inflight_to_lead, false);
            if (dl_status != CSVFS_OK) {
                return dl_status;
            }
        }
    }

    return CSVFS_ERR_CANCELLED;
}

// MARK: - Asynchronous Low-Priority Read-Ahead

void CloudStreamVFS::cancel_queued_read_ahead_locked() {
    std::lock_guard<std::mutex> rlock(ra_mutex_);
    if (!read_ahead_queue_.empty()) {
        read_ahead_cancelled_.fetch_add(read_ahead_queue_.size());
        read_ahead_queue_.clear();
    }
}

void CloudStreamVFS::schedule_read_ahead_locked(uint64_t start_block) {
    if (read_ahead_blocks_ == 0 || closed_.load()) return;

    std::lock_guard<std::mutex> rlock(ra_mutex_);
    for (uint32_t offset = 1; offset <= read_ahead_blocks_; ++offset) {
        const uint64_t candidate = start_block + offset;
        if (candidate >= total_blocks_) break;
        if (block_to_slot_.find(candidate) != block_to_slot_.end()) continue;
        if (in_flight_.find(candidate) != in_flight_.end()) continue;
        if (std::find(read_ahead_queue_.begin(), read_ahead_queue_.end(), candidate) == read_ahead_queue_.end()) {
            read_ahead_queue_.push_back(candidate);
        }
    }
    ra_cv_.notify_one();
}

int32_t CloudStreamVFS::ensure_block_cached_for_read_ahead(uint64_t block_idx) {
    std::shared_ptr<InFlightBlock> inflight_to_lead;
    {
        std::lock_guard<std::mutex> slock(state_mutex_);
        if (closed_.load()) return CSVFS_ERR_CANCELLED;
        if (block_to_slot_.find(block_idx) != block_to_slot_.end()) return CSVFS_OK;
        if (in_flight_.find(block_idx) != in_flight_.end()) return CSVFS_OK;
        inflight_to_lead = std::make_shared<InFlightBlock>();
        in_flight_[block_idx] = inflight_to_lead;
    }
    return download_and_store_block(block_idx, inflight_to_lead, true);
}

void CloudStreamVFS::read_ahead_worker_loop() {
    while (!closed_.load()) {
        uint64_t next_block = 0;
        {
            std::unique_lock<std::mutex> rlock(ra_mutex_);
            ra_cv_.wait(rlock, [&]() {
                return closed_.load() || !read_ahead_queue_.empty();
            });
            if (closed_.load()) break;
            next_block = read_ahead_queue_.front();
            read_ahead_queue_.pop_front();
        }
        ensure_block_cached_for_read_ahead(next_block);
    }
}

// MARK: - Public Read, Prefetch & Telemetry

int64_t CloudStreamVFS::read(uint64_t offset, void* dest, size_t length) {
    if (closed_.load()) return CSVFS_ERR_CANCELLED;
    if (length == 0) return 0;
    if (!dest) return CSVFS_ERR_INVALID_ARG;
    if (offset >= remote_size_bytes_) return 0;

    const uint64_t clamped_len = std::min<uint64_t>(length, remote_size_bytes_ - offset);
    const uint64_t first_block = offset / block_size_bytes_;
    const uint64_t last_block = (offset + clamped_len - 1) / block_size_bytes_;

    bool should_read_ahead = false;
    {
        std::lock_guard<std::mutex> slock(state_mutex_);
        const bool is_contiguous = !has_last_demand_
                                || (first_block == last_demand_block_)
                                || (first_block == last_demand_block_ + 1);
        if (!is_contiguous) {
            cancel_queued_read_ahead_locked();
            sequential_streak_ = 1;
        } else {
            sequential_streak_++;
        }

        if (sequential_streak_ >= 2 || first_block == 0 || last_block > first_block) {
            should_read_ahead = true;
        }

        has_last_demand_ = true;
        last_demand_block_ = last_block;
    }

    uint8_t* out_bytes = static_cast<uint8_t*>(dest);
    uint64_t remaining = clamped_len;
    uint64_t cursor = offset;
    size_t written = 0;

    while (remaining > 0) {
        const uint64_t block_idx = cursor / block_size_bytes_;
        const uint64_t offset_in_block = cursor % block_size_bytes_;
        const size_t chunk = static_cast<size_t>(
            std::min<uint64_t>(remaining, block_size_bytes_ - offset_in_block)
        );

        const int32_t status = read_single_block(block_idx, offset_in_block, out_bytes + written, chunk);
        if (status != CSVFS_OK) {
            return status;
        }

        cursor += chunk;
        written += chunk;
        remaining -= chunk;
    }

    if (should_read_ahead && read_ahead_blocks_ > 0) {
        std::lock_guard<std::mutex> slock(state_mutex_);
        schedule_read_ahead_locked(last_block);
    }

    return static_cast<int64_t>(written);
}

int32_t CloudStreamVFS::prefetch_header(uint64_t header_bytes) {
    if (closed_.load()) return CSVFS_ERR_CANCELLED;
    const uint64_t target = std::min(header_bytes, remote_size_bytes_);
    if (target == 0) return CSVFS_OK;

    const uint64_t blocks = (target + block_size_bytes_ - 1) / block_size_bytes_;
    for (uint64_t b = 0; b < blocks; ++b) {
        if (closed_.load()) return CSVFS_ERR_CANCELLED;

        std::shared_ptr<InFlightBlock> inflight_to_lead;
        std::shared_ptr<InFlightBlock> inflight_to_wait;
        {
            std::lock_guard<std::mutex> slock(state_mutex_);
            if (block_to_slot_.find(b) != block_to_slot_.end()) {
                continue;
            }
            auto it = in_flight_.find(b);
            if (it != in_flight_.end()) {
                inflight_to_wait = it->second;
            } else {
                inflight_to_lead = std::make_shared<InFlightBlock>();
                in_flight_[b] = inflight_to_lead;
            }
        }

        if (inflight_to_wait) {
            std::unique_lock<std::mutex> ilock(inflight_to_wait->mutex);
            inflight_to_wait->cv.wait(ilock, [&]() {
                return inflight_to_wait->done || closed_.load();
            });
            if (inflight_to_wait->status != CSVFS_OK) return inflight_to_wait->status;
        } else if (inflight_to_lead) {
            const int32_t status = download_and_store_block(b, inflight_to_lead, false);
            if (status != CSVFS_OK) return status;
        }
    }
    return CSVFS_OK;
}

void CloudStreamVFS::get_telemetry(CSTelemetry& out) const {
    std::memset(&out, 0, sizeof(out));
    out.remote_size_bytes = remote_size_bytes_;
    out.disk_cache_used_bytes = disk_cache_used_bytes_.load();
    out.disk_cache_limit_bytes = disk_cache_limit_bytes_;
    out.pinned_header_bytes = std::min(pinned_header_bytes_, disk_cache_limit_bytes_);
    out.cached_block_count = cached_block_count_.load();
    out.evicted_block_count = evicted_block_count_.load();
    out.cache_hits = cache_hits_.load();
    out.cache_misses = cache_misses_.load();
    const uint64_t total_lookups = out.cache_hits + out.cache_misses;
    out.cache_hit_rate = total_lookups > 0
        ? static_cast<double>(out.cache_hits) / static_cast<double>(total_lookups)
        : 1.0;
    out.instant_speed_mbps = instant_speed_mbps_.load();
    out.read_ahead_completed = read_ahead_completed_.load();
    out.read_ahead_cancelled = read_ahead_cancelled_.load();
    out.total_http_requests = total_http_requests_.load();

    {
        std::lock_guard<std::mutex> block(budget_mutex_);
        out.active_downloads = active_downloads_;
        out.ram_buffer_used_bytes = ram_used_bytes_;
        out.ram_buffer_limit_bytes = max_ram_buffer_bytes_;
    }
    {
        std::lock_guard<std::mutex> slock(state_mutex_);
        out.lru_index_ram_bytes = static_cast<uint64_t>(
            slots_.capacity() * sizeof(SlotEntry) +
            block_to_slot_.size() * (sizeof(uint64_t) + sizeof(uint32_t) + 16)
        );
    }
}

} // namespace kernelplay

// MARK: - C ABI Exports & Isolated VTable Thunks

struct CSVFSInstance {
    std::unique_ptr<kernelplay::CloudStreamVFS> impl;
};

namespace {

int64_t vtable_read_thunk(void* context, uint64_t offset, void* dest, size_t length) {
    return csvfs_read(static_cast<CSVFSHandle>(context), offset, dest, length);
}

int64_t vtable_get_size_thunk(void* context) {
    return csvfs_get_size(static_cast<CSVFSHandle>(context));
}

uint32_t vtable_get_block_size_thunk(void* context) {
    return csvfs_get_block_size(static_cast<CSVFSHandle>(context));
}

int32_t vtable_get_telemetry_thunk(void* context, CSTelemetry* out_telemetry) {
    return csvfs_get_telemetry(static_cast<CSVFSHandle>(context), out_telemetry);
}

} // namespace

extern "C" {

CSVFSHandle csvfs_open(
    const CSOpenOptions* options,
    const CSHttpTransport* transport,
    int32_t* out_error
) {
    int32_t local_err = CSVFS_ERR_INVALID_ARG;
    if (!options || !transport) {
        if (out_error) *out_error = CSVFS_ERR_INVALID_ARG;
        return nullptr;
    }

    auto vfs = kernelplay::CloudStreamVFS::create(*options, *transport, local_err);
    if (out_error) *out_error = local_err;
    if (!vfs) return nullptr;

    auto* instance = new CSVFSInstance();
    instance->impl = std::move(vfs);
    return instance;
}

void csvfs_close(CSVFSHandle handle) {
    if (!handle) return;
    if (handle->impl) {
        handle->impl->close_and_purge();
    }
    delete handle;
}

int32_t csvfs_purge_cache(const char* cache_root_dir, const char* game_id) {
    if (!cache_root_dir) return CSVFS_ERR_INVALID_ARG;
    return kernelplay::CloudStreamVFS::purge_cache_directory(
        cache_root_dir,
        game_id ? std::string(game_id) : std::string()
    );
}

int64_t csvfs_read(CSVFSHandle handle, uint64_t offset, void* dest, size_t length) {
    if (!handle || !handle->impl) return CSVFS_ERR_INVALID_ARG;
    return handle->impl->read(offset, dest, length);
}

int64_t csvfs_get_size(CSVFSHandle handle) {
    if (!handle || !handle->impl) return CSVFS_ERR_INVALID_ARG;
    return handle->impl->file_size();
}

uint32_t csvfs_get_block_size(CSVFSHandle handle) {
    if (!handle || !handle->impl) return 0;
    return handle->impl->block_size();
}

int32_t csvfs_prefetch_header(CSVFSHandle handle, uint64_t header_bytes) {
    if (!handle || !handle->impl) return CSVFS_ERR_INVALID_ARG;
    return handle->impl->prefetch_header(header_bytes);
}

int32_t csvfs_get_telemetry(CSVFSHandle handle, CSTelemetry* out_telemetry) {
    if (!handle || !handle->impl || !out_telemetry) return CSVFS_ERR_INVALID_ARG;
    handle->impl->get_telemetry(*out_telemetry);
    return CSVFS_OK;
}

void csvfs_handle_memory_warning(CSVFSHandle handle) {
    if (!handle || !handle->impl) return;
    handle->impl->handle_memory_warning();
}

CSStreamVTable csvfs_make_vtable(CSVFSHandle handle) {
    CSStreamVTable table {};
    if (!handle) return table;
    table.context = static_cast<void*>(handle);
    table.read = &vtable_read_thunk;
    table.get_size = &vtable_get_size_thunk;
    table.get_block_size = &vtable_get_block_size_thunk;
    table.get_telemetry = &vtable_get_telemetry_thunk;
    return table;
}

} // extern "C"
