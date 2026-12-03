#ifndef CLOUD_STREAM_VFS_HPP
#define CLOUD_STREAM_VFS_HPP

#include "PlatformFileIO.hpp"
#include "cloud_stream_vfs.h"

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

namespace kernelplay {

class CloudStreamVFS {
public:
    static std::unique_ptr<CloudStreamVFS> create(
        const CSOpenOptions& options,
        const CSHttpTransport& transport,
        int32_t& out_error
    );

    ~CloudStreamVFS();

    CloudStreamVFS(const CloudStreamVFS&) = delete;
    CloudStreamVFS& operator=(const CloudStreamVFS&) = delete;

    int64_t read(uint64_t offset, void* dest, size_t length);
    int64_t file_size() const noexcept { return static_cast<int64_t>(remote_size_bytes_); }
    uint32_t block_size() const noexcept { return block_size_bytes_; }
    int32_t prefetch_header(uint64_t header_bytes);
    void get_telemetry(CSTelemetry& out) const;
    void handle_memory_warning();
    void close_and_purge();

    static int32_t purge_cache_directory(const std::string& cache_root, const std::string& game_id);
    static std::string sanitize_component(const std::string& raw);

private:
    struct SlotEntry {
        bool occupied = false;
        bool is_writing = false;
        bool is_pinned = false;
        uint32_t active_readers = 0;
        uint64_t block_index = 0;
        uint64_t byte_length = 0;
        int32_t lru_prev = -1;
        int32_t lru_next = -1;
    };

    struct InFlightBlock {
        std::mutex mutex;
        std::condition_variable cv;
        bool done = false;
        int32_t status = CSVFS_OK;
    };

    CloudStreamVFS(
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
    );

    int32_t read_single_block(
        uint64_t block_idx,
        uint64_t offset_in_block,
        uint8_t* dest,
        size_t bytes_to_copy
    );

    int32_t ensure_block_cached_for_read_ahead(uint64_t block_idx);

    int32_t download_and_store_block(
        uint64_t block_idx,
        const std::shared_ptr<InFlightBlock>& inflight,
        bool is_read_ahead
    );

    bool acquire_ram_budget(uint64_t bytes_needed, bool is_read_ahead);
    void release_ram_budget(uint64_t bytes_released);

    int32_t reserve_slot_for_write_locked(
        std::unique_lock<std::mutex>& state_lock,
        uint64_t block_idx,
        uint64_t byte_length,
        bool is_pinned
    );
    int32_t find_evictable_lru_slot_locked() const;
    void unlink_lru_locked(int32_t slot_idx);
    void push_mru_locked(int32_t slot_idx);
    void touch_lru_locked(int32_t slot_idx);

    void schedule_read_ahead_locked(uint64_t start_block);
    void cancel_queued_read_ahead_locked();
    void read_ahead_worker_loop();

    const std::string game_id_;
    const std::string remote_url_;
    const std::string game_cache_dir_;
    const std::string cache_file_path_;
    platform::FileHandle cache_file_;

    const uint64_t remote_size_bytes_;
    const uint32_t block_size_bytes_;
    const uint64_t total_blocks_;
    const uint64_t pinned_header_bytes_;
    const uint32_t max_slots_;
    const uint64_t disk_cache_limit_bytes_;
    const uint32_t max_ram_buffer_bytes_;
    const uint32_t max_concurrent_downloads_;
    const uint32_t read_ahead_blocks_;
    const CSHttpTransport transport_;

    mutable std::mutex state_mutex_;
    std::condition_variable slot_cv_;
    std::vector<SlotEntry> slots_;
    std::unordered_map<uint64_t, uint32_t> block_to_slot_;
    std::unordered_map<uint64_t, std::shared_ptr<InFlightBlock>> in_flight_;
    int32_t lru_head_ = -1; // MRU
    int32_t lru_tail_ = -1; // LRU

    bool has_last_demand_ = false;
    uint64_t last_demand_block_ = 0;
    uint32_t sequential_streak_ = 0;

    mutable std::mutex budget_mutex_;
    std::condition_variable budget_cv_;
    uint64_t ram_used_bytes_ = 0;
    uint32_t active_downloads_ = 0;
    uint32_t waiting_demand_count_ = 0;

    std::mutex ra_mutex_;
    std::condition_variable ra_cv_;
    std::deque<uint64_t> read_ahead_queue_;
    std::thread read_ahead_thread_;

    std::atomic<bool> closed_{false};
    std::atomic<uint32_t> cached_block_count_{0};
    std::atomic<uint32_t> evicted_block_count_{0};
    std::atomic<uint64_t> disk_cache_used_bytes_{0};
    std::atomic<uint64_t> cache_hits_{0};
    std::atomic<uint64_t> cache_misses_{0};
    std::atomic<uint64_t> total_http_requests_{0};
    std::atomic<uint64_t> read_ahead_completed_{0};
    std::atomic<uint64_t> read_ahead_cancelled_{0};
    std::atomic<double> instant_speed_mbps_{0.0};
};

} // namespace kernelplay

#endif /* CLOUD_STREAM_VFS_HPP */
