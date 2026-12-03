#include "cloud_stream_vfs.h"
#include "PlatformFileIO.hpp"
#include "CloudStreamReader.hpp"
#include "LibretroVfsBridge.hpp"
#include "SPSCAudioRingBuffer.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <iostream>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

namespace {

constexpr uint64_t kVirtual16GBSize = 16ULL * 1024ULL * 1024ULL * 1024ULL; // 17,179,869,184 bytes

inline uint8_t expected_byte(uint64_t offset) noexcept {
    const uint64_t word_index = offset >> 3;
    uint64_t z = word_index + 0x9E3779B97F4A7C15ULL;
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
    z = z ^ (z >> 31);
    const uint64_t shift = (offset & 7ULL) * 8ULL;
    return static_cast<uint8_t>((z >> shift) & 0xFFULL);
}

struct MockTransportState {
    uint64_t remote_size = kVirtual16GBSize;
    bool supports_ranges = true;
    int simulated_delay_ms = 0;

    std::atomic<int> head_calls{0};
    std::atomic<int> range_calls{0};
    std::atomic<int> active_range_calls{0};
    std::atomic<int> peak_range_calls{0};
    std::atomic<bool> cancelled{false};
};

bool mock_head(void* context, const char* /*url*/, CSHeadResult* out_result) {
    auto* state = static_cast<MockTransportState*>(context);
    if (!state || !out_result) return false;
    state->head_calls.fetch_add(1);
    out_result->status_code = 200;
    out_result->content_length = static_cast<int64_t>(state->remote_size);
    out_result->accept_ranges_bytes = state->supports_ranges;
    return state->supports_ranges;
}

bool mock_fetch_range(
    void* context,
    const char* /*url*/,
    uint64_t start_byte,
    uint64_t end_byte,
    uint8_t* out_buffer,
    size_t buffer_capacity,
    CSRangeResult* out_result
) {
    auto* state = static_cast<MockTransportState*>(context);
    if (!state || !out_buffer || !out_result) return false;

    if (state->cancelled.load()) {
        out_result->cancelled = true;
        out_result->status_code = 0;
        out_result->bytes_received = 0;
        return false;
    }

    state->range_calls.fetch_add(1);
    const int now_active = state->active_range_calls.fetch_add(1) + 1;
    int prev_peak = state->peak_range_calls.load();
    while (now_active > prev_peak && !state->peak_range_calls.compare_exchange_weak(prev_peak, now_active)) {}

    struct ActiveGuard {
        std::atomic<int>& counter;
        ~ActiveGuard() { counter.fetch_sub(1); }
    } active_guard{state->active_range_calls};

    if (state->simulated_delay_ms > 0) {
        std::this_thread::sleep_for(std::chrono::milliseconds(state->simulated_delay_ms));
    }

    if (state->cancelled.load()) {
        out_result->cancelled = true;
        out_result->status_code = 0;
        out_result->bytes_received = 0;
        return false;
    }

    if (!state->supports_ranges) {
        out_result->status_code = 200;
        out_result->bytes_received = 0;
        return false;
    }

    if (start_byte >= state->remote_size || end_byte < start_byte) {
        out_result->status_code = 416;
        out_result->bytes_received = 0;
        return false;
    }

    const uint64_t clamped_end = std::min<uint64_t>(end_byte, state->remote_size - 1);
    const size_t count = std::min<size_t>(static_cast<size_t>(clamped_end - start_byte + 1), buffer_capacity);
    for (size_t i = 0; i < count; ++i) {
        out_buffer[i] = expected_byte(start_byte + static_cast<uint64_t>(i));
    }

    out_result->status_code = 206;
    out_result->bytes_received = static_cast<uint64_t>(count);
    out_result->cancelled = false;
    return true;
}

void mock_cancel_all(void* context) {
    auto* state = static_cast<MockTransportState*>(context);
    if (state) state->cancelled.store(true);
}

CSHttpTransport make_mock_transport(MockTransportState& state) {
    CSHttpTransport t {};
    t.context = &state;
    t.head = &mock_head;
    t.fetch_range = &mock_fetch_range;
    t.cancel_all = &mock_cancel_all;
    return t;
}

std::string make_temp_cache_root(const std::string& tag) {
    std::error_code ec;
    const auto base = std::filesystem::temp_directory_path(ec);
    const auto now_ticks = std::chrono::steady_clock::now().time_since_epoch().count();
    const auto dir = base / ("KernelPlayNativeTest_" + tag + "_" + std::to_string(now_ticks));
    std::filesystem::create_directories(dir, ec);
    return dir.u8string();
}

#define CHECK_TRUE(cond)                                                                      \
    do {                                                                                      \
        if (!(cond)) {                                                                        \
            std::cerr << "[FAIL] " << __FUNCTION__ << ":" << __LINE__                         \
                      << " condition failed: " #cond << "\n";                                 \
            return false;                                                                     \
        }                                                                                     \
    } while (0)

#define CHECK_EQ(a, b)                                                                        \
    do {                                                                                      \
        const auto _va = (a);                                                                 \
        const auto _vb = (b);                                                                 \
        if (!(_va == _vb)) {                                                                  \
            std::cerr << "[FAIL] " << __FUNCTION__ << ":" << __LINE__                         \
                      << " expected " << #a << " == " << #b << " (" << _va << " vs " << _vb   \
                      << ")\n";                                                               \
            return false;                                                                     \
        }                                                                                     \
    } while (0)

bool verify_read_matches_16gb(CSVFSHandle handle, uint64_t offset, size_t length) {
    std::vector<uint8_t> buf(length, 0);
    const int64_t n = csvfs_read(handle, offset, buf.data(), length);
    if (n != static_cast<int64_t>(length)) {
        std::cerr << "[FAIL] read length mismatch at offset " << offset << ": got " << n
                  << " expected " << length << "\n";
        return false;
    }
    for (size_t i = 0; i < length; ++i) {
        const uint8_t exp = expected_byte(offset + static_cast<uint64_t>(i));
        if (buf[i] != exp) {
            std::cerr << "[FAIL] byte mismatch at offset " << (offset + i)
                      << ": got " << static_cast<int>(buf[i])
                      << " expected " << static_cast<int>(exp) << "\n";
            return false;
        }
    }
    return true;
}

// MARK: - Test 1: 16 GB Random, Misaligned & Multi-Block Boundary Reads

bool test_16gb_random_misaligned_and_cross_block_reads() {
    const std::string root = make_temp_cache_root("16gb");
    MockTransportState transport_state;
    CSHttpTransport transport = make_mock_transport(transport_state);

    CSOpenOptions opts {};
    opts.game_id = "native-16gb";
    opts.remote_url = "https://mock.kernelplay.local/switch/botw.xci";
    opts.cache_root_dir = root.c_str();
    opts.disk_cache_limit_bytes = 2ULL * 1024ULL * 1024ULL;
    opts.block_size_bytes = 64u * 1024u;
    opts.pinned_header_bytes = 256ULL * 1024ULL;
    opts.max_ram_buffer_bytes = 12u * 1024u * 1024u;
    opts.max_concurrent_downloads = 2;
    opts.read_ahead_blocks = 0;

    int32_t err = 0;
    CSVFSHandle handle = csvfs_open(&opts, &transport, &err);
    CHECK_TRUE(handle != nullptr);
    CHECK_EQ(err, CSVFS_OK);
    CHECK_EQ(csvfs_get_size(handle), static_cast<int64_t>(kVirtual16GBSize));
    CHECK_EQ(transport_state.head_calls.load(), 1);

    CHECK_TRUE(verify_read_matches_16gb(handle, 3ULL, 4099));
    CHECK_TRUE(verify_read_matches_16gb(handle, 65536ULL - 512ULL, 1536));
    const uint64_t eight_gb = 8ULL * 1024ULL * 1024ULL * 1024ULL;
    CHECK_TRUE(verify_read_matches_16gb(handle, eight_gb - 1024ULL, 65536 + 4096));
    CHECK_TRUE(verify_read_matches_16gb(handle, kVirtual16GBSize - 13337ULL, 13337));

    csvfs_close(handle);
    kernelplay::platform::remove_all_utf8(root);
    return true;
}

// MARK: - Test 2: Circular LRU Eviction & Disk-Only Header Pinning

bool test_circular_lru_eviction_and_disk_header_pinning() {
    const std::string root = make_temp_cache_root("lru");
    MockTransportState transport_state;
    CSHttpTransport transport = make_mock_transport(transport_state);

    const uint32_t block_size = 64u * 1024u;
    const uint64_t disk_limit = 1024ULL * 1024ULL;
    const uint64_t pinned_header = 256ULL * 1024ULL; // blocks 0..3 pinned

    CSOpenOptions opts {};
    opts.game_id = "native-lru";
    opts.remote_url = "https://mock.kernelplay.local/switch/lru.xci";
    opts.cache_root_dir = root.c_str();
    opts.disk_cache_limit_bytes = disk_limit;
    opts.block_size_bytes = block_size;
    opts.pinned_header_bytes = pinned_header;
    opts.max_ram_buffer_bytes = 12u * 1024u * 1024u;
    opts.max_concurrent_downloads = 2;
    opts.read_ahead_blocks = 0;

    int32_t err = 0;
    CSVFSHandle handle = csvfs_open(&opts, &transport, &err);
    CHECK_TRUE(handle != nullptr);
    CHECK_EQ(csvfs_prefetch_header(handle, pinned_header), CSVFS_OK);
    CHECK_EQ(transport_state.range_calls.load(), 4);

    for (uint64_t b = 4; b < 24; ++b) {
        CHECK_TRUE(verify_read_matches_16gb(handle, b * block_size + 17ULL, 512));
    }

    CSTelemetry tel {};
    CHECK_EQ(csvfs_get_telemetry(handle, &tel), CSVFS_OK);
    CHECK_TRUE(tel.disk_cache_used_bytes <= disk_limit);
    CHECK_TRUE(tel.evicted_block_count >= 8);
    CHECK_TRUE(tel.lru_index_ram_bytes < 2ULL * 1024ULL * 1024ULL);

    const int before_header_recheck = transport_state.range_calls.load();
    for (uint64_t hb = 0; hb < 4; ++hb) {
        CHECK_TRUE(verify_read_matches_16gb(handle, hb * block_size + 100ULL, 256));
    }
    CHECK_EQ(transport_state.range_calls.load(), before_header_recheck);

    // Block 23 is MRU -> cache hit
    CHECK_TRUE(verify_read_matches_16gb(handle, 23ULL * block_size + 9ULL, 128));
    CHECK_EQ(transport_state.range_calls.load(), before_header_recheck);

    // Block 4 was evicted -> re-fetches
    CHECK_TRUE(verify_read_matches_16gb(handle, 4ULL * block_size + 9ULL, 128));
    CHECK_EQ(transport_state.range_calls.load(), before_header_recheck + 1);

    csvfs_close(handle);
    kernelplay::platform::remove_all_utf8(root);
    return true;
}

// MARK: - Test 3: 8-Thread Concurrent Deduplication (1 HTTP Request)

bool test_concurrent_deduplication_8_threads() {
    const std::string root = make_temp_cache_root("dedup");
    MockTransportState transport_state;
    transport_state.simulated_delay_ms = 40;
    CSHttpTransport transport = make_mock_transport(transport_state);

    const uint32_t block_size = 64u * 1024u;
    CSOpenOptions opts {};
    opts.game_id = "native-dedup";
    opts.remote_url = "https://mock.kernelplay.local/switch/dedup.xci";
    opts.cache_root_dir = root.c_str();
    opts.disk_cache_limit_bytes = 1024ULL * 1024ULL;
    opts.block_size_bytes = block_size;
    opts.pinned_header_bytes = 0;
    opts.max_ram_buffer_bytes = 12u * 1024u * 1024u;
    opts.max_concurrent_downloads = 2;
    opts.read_ahead_blocks = 0;

    int32_t err = 0;
    CSVFSHandle handle = csvfs_open(&opts, &transport, &err);
    CHECK_TRUE(handle != nullptr);

    const uint64_t target_offset = 100ULL * block_size + 256ULL;
    constexpr size_t read_len = 2048;
    std::atomic<int> failures{0};
    std::vector<std::thread> threads;
    threads.reserve(8);

    for (int i = 0; i < 8; ++i) {
        threads.emplace_back([&]() {
            if (!verify_read_matches_16gb(handle, target_offset, read_len)) {
                failures.fetch_add(1);
            }
        });
    }
    for (auto& t : threads) t.join();

    CHECK_EQ(failures.load(), 0);
    CHECK_EQ(transport_state.range_calls.load(), 1);

    csvfs_close(handle);
    kernelplay::platform::remove_all_utf8(root);
    return true;
}

// MARK: - Test 4: Read-Ahead & Cancellation on Random Jump

bool test_read_ahead_and_cancellation_on_random_jump() {
    const std::string root = make_temp_cache_root("ra");
    MockTransportState fast_state;
    CSHttpTransport fast_transport = make_mock_transport(fast_state);

    const uint32_t block_size = 64u * 1024u;
    CSOpenOptions opts {};
    opts.game_id = "native-ra";
    opts.remote_url = "https://mock.kernelplay.local/switch/ra.xci";
    opts.cache_root_dir = root.c_str();
    opts.disk_cache_limit_bytes = 2ULL * 1024ULL * 1024ULL;
    opts.block_size_bytes = block_size;
    opts.pinned_header_bytes = 0;
    opts.max_ram_buffer_bytes = 12u * 1024u * 1024u;
    opts.max_concurrent_downloads = 2;
    opts.read_ahead_blocks = 2;

    int32_t err = 0;
    CSVFSHandle handle = csvfs_open(&opts, &fast_transport, &err);
    CHECK_TRUE(handle != nullptr);

    CHECK_TRUE(verify_read_matches_16gb(handle, 0ULL, 4096));

    CSTelemetry tel {};
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
    while (std::chrono::steady_clock::now() < deadline) {
        csvfs_get_telemetry(handle, &tel);
        if (tel.read_ahead_completed >= 2) break;
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    CHECK_TRUE(tel.read_ahead_completed >= 2);
    const uint64_t misses_after_block0 = tel.cache_misses;
    const uint64_t hits_after_block0 = tel.cache_hits;

    CHECK_TRUE(verify_read_matches_16gb(handle, 1ULL * block_size + 64ULL, 512));
    CHECK_TRUE(verify_read_matches_16gb(handle, 2ULL * block_size + 64ULL, 512));
    csvfs_get_telemetry(handle, &tel);
    CHECK_EQ(tel.cache_misses, misses_after_block0);
    CHECK_EQ(tel.cache_hits, hits_after_block0 + 2ULL);
    csvfs_close(handle);

    // Random jump cancellation check
    MockTransportState slow_state;
    slow_state.simulated_delay_ms = 80;
    CSHttpTransport slow_transport = make_mock_transport(slow_state);
    opts.game_id = "native-ra-cancel";
    opts.max_concurrent_downloads = 1;
    CSVFSHandle slow_handle = csvfs_open(&opts, &slow_transport, &err);
    CHECK_TRUE(slow_handle != nullptr);

    CHECK_TRUE(verify_read_matches_16gb(slow_handle, 10ULL * block_size, 128));
    CHECK_TRUE(verify_read_matches_16gb(slow_handle, 11ULL * block_size, 128));
    std::this_thread::sleep_for(std::chrono::milliseconds(2));
    CHECK_TRUE(verify_read_matches_16gb(slow_handle, 5000ULL * block_size, 128));

    CSTelemetry slow_tel {};
    csvfs_get_telemetry(slow_handle, &slow_tel);
    CHECK_TRUE(slow_tel.read_ahead_cancelled >= 1);

    csvfs_close(slow_handle);
    kernelplay::platform::remove_all_utf8(root);
    return true;
}

// MARK: - Test 5: Strict 12 MB RAM Ceiling (Switch 6 GB Profile)

bool test_strict_12mb_ram_ceiling_switch_profile() {
    const std::string root = make_temp_cache_root("ram12");
    MockTransportState transport_state;
    transport_state.simulated_delay_ms = 20;
    CSHttpTransport transport = make_mock_transport(transport_state);

    const uint32_t block_size = 4u * 1024u * 1024u;
    const uint32_t ram_limit = 12u * 1024u * 1024u;

    CSOpenOptions opts {};
    opts.game_id = "native-ram12";
    opts.remote_url = "https://mock.kernelplay.local/switch/ram12.xci";
    opts.cache_root_dir = root.c_str();
    opts.disk_cache_limit_bytes = 32ULL * 1024ULL * 1024ULL;
    opts.block_size_bytes = block_size;
    opts.pinned_header_bytes = 8ULL * 1024ULL * 1024ULL;
    opts.max_ram_buffer_bytes = ram_limit;
    opts.max_concurrent_downloads = 2;
    opts.read_ahead_blocks = 0;

    int32_t err = 0;
    CSVFSHandle handle = csvfs_open(&opts, &transport, &err);
    CHECK_TRUE(handle != nullptr);

    std::atomic<int> failures{0};
    std::vector<std::thread> threads;
    for (uint64_t b = 10; b < 15; ++b) {
        threads.emplace_back([&, b]() {
            if (!verify_read_matches_16gb(handle, b * block_size, 1024)) {
                failures.fetch_add(1);
            }
        });
    }
    for (auto& t : threads) t.join();

    CHECK_EQ(failures.load(), 0);
    CHECK_TRUE(transport_state.peak_range_calls.load() <= 2);

    CSTelemetry tel {};
    CHECK_EQ(csvfs_get_telemetry(handle, &tel), CSVFS_OK);
    CHECK_EQ(tel.ram_buffer_limit_bytes, static_cast<uint64_t>(ram_limit));
    CHECK_EQ(tel.ram_buffer_used_bytes, 0ULL);
    CHECK_TRUE(tel.lru_index_ram_bytes < 2ULL * 1024ULL * 1024ULL);

    csvfs_close(handle);
    kernelplay::platform::remove_all_utf8(root);
    return true;
}

// MARK: - Test 6: 0-Byte Cleanup on Close & Crash Recovery Sweep

bool test_zero_byte_cleanup_on_close_and_crash_recovery() {
    const std::string root = make_temp_cache_root("purge");
    MockTransportState transport_state;
    CSHttpTransport transport = make_mock_transport(transport_state);

    CSOpenOptions opts {};
    opts.game_id = "native-purge";
    opts.remote_url = "https://mock.kernelplay.local/switch/purge.xci";
    opts.cache_root_dir = root.c_str();
    opts.disk_cache_limit_bytes = 1024ULL * 1024ULL;
    opts.block_size_bytes = 64u * 1024u;
    opts.pinned_header_bytes = 128ULL * 1024ULL;
    opts.max_ram_buffer_bytes = 12u * 1024u * 1024u;
    opts.max_concurrent_downloads = 2;
    opts.read_ahead_blocks = 0;

    int32_t err = 0;
    CSVFSHandle handle = csvfs_open(&opts, &transport, &err);
    CHECK_TRUE(handle != nullptr);
    CHECK_TRUE(verify_read_matches_16gb(handle, 0ULL, 4096));
    CHECK_TRUE(kernelplay::platform::directory_size_bytes_utf8(root) > 0);

    csvfs_close(handle);
    CHECK_EQ(kernelplay::platform::directory_size_bytes_utf8(root), 0ULL);

    const std::string crash_dir = root + "/crashed-switch-session";
    CHECK_TRUE(kernelplay::platform::create_directories_utf8(crash_dir));
    auto crash_file = kernelplay::platform::open_cache_file(crash_dir + "/cache.bin");
    CHECK_TRUE(crash_file.is_open());
    const std::vector<uint8_t> junk(4096, 0xAB);
    CHECK_TRUE(kernelplay::platform::positional_write(crash_file, junk.data(), junk.size(), 0));
    kernelplay::platform::close_cache_file(crash_file);
    CHECK_TRUE(kernelplay::platform::directory_size_bytes_utf8(root) > 0);

    CHECK_EQ(csvfs_purge_cache(root.c_str(), nullptr), CSVFS_OK);
    CHECK_EQ(kernelplay::platform::directory_size_bytes_utf8(root), 0ULL);
    return true;
}

// MARK: - Test 7: Isolated CSStreamVTable + CloudStreamReader Boundary

bool test_cs_stream_vtable_isolated_reader() {
    const std::string root = make_temp_cache_root("vtable");
    MockTransportState transport_state;
    CSHttpTransport transport = make_mock_transport(transport_state);

    const uint32_t block_size = 64u * 1024u;
    CSOpenOptions opts {};
    opts.game_id = "native-vtable";
    opts.remote_url = "https://mock.kernelplay.local/psp/game.cso";
    opts.cache_root_dir = root.c_str();
    opts.disk_cache_limit_bytes = 1024ULL * 1024ULL;
    opts.block_size_bytes = block_size;
    opts.pinned_header_bytes = 128ULL * 1024ULL;
    opts.max_ram_buffer_bytes = 12u * 1024u * 1024u;
    opts.max_concurrent_downloads = 2;
    opts.read_ahead_blocks = 0;

    int32_t err = 0;
    CSVFSHandle handle = csvfs_open(&opts, &transport, &err);
    CHECK_TRUE(handle != nullptr);

    CSStreamVTable vtable = csvfs_make_vtable(handle);
    kernelplay::CloudStreamReader reader(vtable);
    CHECK_TRUE(reader.is_valid());
    CHECK_EQ(reader.get_size(), kVirtual16GBSize);
    CHECK_EQ(reader.get_block_size(), block_size);

    std::vector<uint8_t> buf(1024, 0);
    size_t read_bytes = 0;
    const uint64_t offset = 65536ULL - 256ULL;
    CHECK_TRUE(reader.read_at(offset, buf.size(), buf.data(), &read_bytes));
    CHECK_EQ(read_bytes, buf.size());
    for (size_t i = 0; i < buf.size(); ++i) {
        CHECK_EQ(buf[i], expected_byte(offset + i));
    }

    CSTelemetry tel {};
    CHECK_TRUE(reader.read_telemetry(tel));
    CHECK_EQ(tel.remote_size_bytes, kVirtual16GBSize);

    csvfs_close(handle);
    kernelplay::platform::remove_all_utf8(root);
    return true;
}

// MARK: - Test 8: Libretro VFS v3 -> CSStreamVTable Bridge & Local Save Isolation

bool test_libretro_vfs_bridge_v3() {
    const std::string root = make_temp_cache_root("retro_vfs");
    const std::string saves_dir = make_temp_cache_root("retro_saves");
    MockTransportState transport_state;
    CSHttpTransport transport = make_mock_transport(transport_state);

    const uint32_t block_size = 64u * 1024u;
    CSOpenOptions opts {};
    opts.game_id = "ps1-chd-stream";
    opts.remote_url = "https://mock.kernelplay.local/ps1/game.chd";
    opts.cache_root_dir = root.c_str();
    opts.disk_cache_limit_bytes = 1024ULL * 1024ULL;
    opts.block_size_bytes = block_size;
    opts.pinned_header_bytes = 128ULL * 1024ULL;
    opts.max_ram_buffer_bytes = 12u * 1024u * 1024u;
    opts.max_concurrent_downloads = 2;
    opts.read_ahead_blocks = 0;

    int32_t err = 0;
    CSVFSHandle handle = csvfs_open(&opts, &transport, &err);
    CHECK_TRUE(handle != nullptr);

    CSStreamVTable vtable = csvfs_make_vtable(handle);
    kp_vfs_bridge_set_active_stream(&vtable);

    struct retro_vfs_interface_info too_new{};
    too_new.required_interface_version = 5;
    CHECK_TRUE(!kp_vfs_bridge_handle_get_interface(&too_new));

    struct retro_vfs_interface_info v4_info{};
    v4_info.required_interface_version = 4;
    CHECK_TRUE(kp_vfs_bridge_handle_get_interface(&v4_info));
    CHECK_TRUE(v4_info.iface != nullptr && v4_info.iface->stat_64 != nullptr);
    int64_t stat64_size = 0;
    CHECK_EQ(v4_info.iface->stat_64("csvfs://game.chd", &stat64_size), RETRO_VFS_STAT_IS_VALID);
    CHECK_EQ(static_cast<uint64_t>(stat64_size), kVirtual16GBSize);

    struct retro_vfs_interface_info v3_info{};
    v3_info.required_interface_version = 3;
    CHECK_TRUE(kp_vfs_bridge_handle_get_interface(&v3_info));
    CHECK_TRUE(v3_info.iface != nullptr);
    CHECK_EQ(v3_info.required_interface_version, KP_LIBRETRO_VFS_SUPPORTED_VERSION);

    auto* iface = v3_info.iface;
    CHECK_TRUE(kp_vfs_bridge_is_virtual_path("csvfs://game.chd"));
    CHECK_TRUE(!kp_vfs_bridge_is_virtual_path("/var/mobile/Saves/save.srm"));

    // Reject write access on remote stream
    CHECK_TRUE(iface->open("csvfs://game.chd", RETRO_VFS_FILE_ACCESS_WRITE, 0) == nullptr);

    // Remote stat
    int32_t stat_size = 0;
    CHECK_EQ(iface->stat("csvfs://game.chd", &stat_size), RETRO_VFS_STAT_IS_VALID);
    CHECK_EQ(stat_size, INT32_MAX);

    auto* stream = iface->open("csvfs://game.chd", RETRO_VFS_FILE_ACCESS_READ, 0);
    CHECK_TRUE(stream != nullptr);
    CHECK_EQ(std::string(iface->get_path(stream)), std::string("csvfs://game.chd"));
    CHECK_EQ(static_cast<uint64_t>(iface->size(stream)), kVirtual16GBSize);
    CHECK_EQ(iface->tell(stream), 0);

    // Seek across block boundary & read
    const uint64_t target_offset = 131072ULL - 128ULL;
    CHECK_EQ(iface->seek(stream, static_cast<int64_t>(target_offset), RETRO_VFS_SEEK_POSITION_START), static_cast<int64_t>(target_offset));
    std::vector<uint8_t> buf(512, 0);
    CHECK_EQ(iface->read(stream, buf.data(), buf.size()), static_cast<int64_t>(buf.size()));
    for (size_t i = 0; i < buf.size(); ++i) {
        CHECK_EQ(buf[i], expected_byte(target_offset + i));
    }

    // Current and end seek checks
    CHECK_EQ(iface->tell(stream), static_cast<int64_t>(target_offset + buf.size()));
    CHECK_EQ(iface->seek(stream, -16, RETRO_VFS_SEEK_POSITION_END), static_cast<int64_t>(kVirtual16GBSize - 16ULL));
    std::vector<uint8_t> tail(32, 0);
    CHECK_EQ(iface->read(stream, tail.data(), tail.size()), 16);
    for (size_t i = 0; i < 16; ++i) {
        CHECK_EQ(tail[i], expected_byte(kVirtual16GBSize - 16ULL + i));
    }

    // Remote writes must fail safely
    CHECK_EQ(iface->write(stream, tail.data(), 4), -1);
    CHECK_EQ(iface->close(stream), 0);

    // Local save directory POSIX passthrough check + isolation after VFS purge
    const std::string save_file = saves_dir + "/nested/save.srm";
    auto* local_w = iface->open(save_file.c_str(), RETRO_VFS_FILE_ACCESS_WRITE, 0);
    CHECK_TRUE(local_w != nullptr);
    const char payload[] = "KERNELPLAY_SRAM_V1";
    CHECK_EQ(iface->write(local_w, payload, sizeof(payload)), static_cast<int64_t>(sizeof(payload)));
    CHECK_EQ(iface->flush(local_w), 0);
    CHECK_EQ(iface->close(local_w), 0);

    kp_vfs_bridge_clear_active_stream();
    csvfs_close(handle);

    // Save file MUST remain intact after CloudStreamVFS closes and wipes cache
    int32_t local_stat_size = 0;
    CHECK_EQ(iface->stat(save_file.c_str(), &local_stat_size), RETRO_VFS_STAT_IS_VALID);
    CHECK_EQ(static_cast<size_t>(local_stat_size), sizeof(payload));

    auto* local_r = iface->open(save_file.c_str(), RETRO_VFS_FILE_ACCESS_READ, 0);
    CHECK_TRUE(local_r != nullptr);
    char readback[32]{};
    CHECK_EQ(iface->read(local_r, readback, sizeof(payload)), static_cast<int64_t>(sizeof(payload)));
    CHECK_EQ(std::string(readback), std::string(payload));
    CHECK_EQ(iface->close(local_r), 0);

    kernelplay::platform::remove_all_utf8(root);
    kernelplay::platform::remove_all_utf8(saves_dir);
    return true;
}

// MARK: - Test 9: Lock-Free SPSC Audio Ring Buffer + Resampler

bool test_spsc_audio_ring_buffer() {
    KPAudioRingBuffer* rb = kp_audio_ring_create(128);
    CHECK_TRUE(rb != nullptr);
    CHECK_EQ(kp_audio_ring_available_read(rb), static_cast<size_t>(0));

    // Write & wrap-around test (capacity rounds to 128)
    std::vector<int16_t> input(100 * 2);
    for (size_t i = 0; i < 100; ++i) {
        const double phase = static_cast<double>(i) / 100.0 * 6.28318530718;
        const int16_t val = static_cast<int16_t>(std::sin(phase) * 16000.0);
        input[i * 2] = val;
        input[i * 2 + 1] = -val;
    }

    CHECK_EQ(kp_audio_ring_write(rb, input.data(), 100), static_cast<size_t>(100));
    CHECK_EQ(kp_audio_ring_available_read(rb), static_cast<size_t>(100));

    // Second write saturates remaining 28 frames without overflowing
    CHECK_EQ(kp_audio_ring_write(rb, input.data(), 50), static_cast<size_t>(28));
    CHECK_EQ(kp_audio_ring_available_read(rb), static_cast<size_t>(128));

    // Resample 32768 Hz (GBA) -> 48000 Hz
    std::vector<float> out_l(96, 0.0f);
    std::vector<float> out_r(96, 0.0f);
    const size_t produced_gba = kp_audio_ring_read_resampled_float(
        rb, out_l.data(), out_r.data(), out_l.size(), 32768.0, 48000.0
    );
    CHECK_EQ(produced_gba, out_l.size());
    for (size_t i = 0; i < produced_gba; ++i) {
        CHECK_TRUE(std::isfinite(out_l[i]) && std::fabs(out_l[i]) <= 1.0f);
        CHECK_TRUE(std::isfinite(out_r[i]) && std::fabs(out_r[i]) <= 1.0f);
    }

    // Wrap-around write after partial drain
    CHECK_EQ(kp_audio_ring_write(rb, input.data(), 40), static_cast<size_t>(40));

    // Reset clears buffer and resets resampler cleanly
    kp_audio_ring_reset(rb);
    CHECK_EQ(kp_audio_ring_available_read(rb), static_cast<size_t>(0));

    // 44100 Hz (PS1) -> 48000 Hz test
    CHECK_EQ(kp_audio_ring_write(rb, input.data(), 100), static_cast<size_t>(100));
    std::vector<float> ps1_l(64, 0.0f);
    std::vector<float> ps1_r(64, 0.0f);
    const size_t produced_ps1 = kp_audio_ring_read_resampled_float(
        rb, ps1_l.data(), ps1_r.data(), ps1_l.size(), 44100.0, 48000.0
    );
    CHECK_EQ(produced_ps1, ps1_l.size());
    CHECK_TRUE(std::fabs(ps1_l[12]) > 0.05f);

    kp_audio_ring_destroy(rb);
    return true;
}

} // namespace

int main() {
    struct TestCase {
        const char* name;
        bool (*fn)();
    };

    const TestCase suite[] = {
        {"16GB random, misaligned & multi-block reads", test_16gb_random_misaligned_and_cross_block_reads},
        {"Circular LRU eviction & disk header pinning", test_circular_lru_eviction_and_disk_header_pinning},
        {"Concurrent deduplication (8 threads -> 1 HTTP)", test_concurrent_deduplication_8_threads},
        {"Read-ahead & cancellation on random jump", test_read_ahead_and_cancellation_on_random_jump},
        {"Strict 12 MB RAM ceiling (Switch 6 GB profile)", test_strict_12mb_ram_ceiling_switch_profile},
        {"0-byte cleanup on close & crash recovery", test_zero_byte_cleanup_on_close_and_crash_recovery},
        {"Isolated CSStreamVTable + CloudStreamReader", test_cs_stream_vtable_isolated_reader},
        {"Libretro VFS v3 -> CSStreamVTable + POSIX saves", test_libretro_vfs_bridge_v3},
        {"Lock-free SPSC audio ring buffer + resampler", test_spsc_audio_ring_buffer}
    };

    int passed = 0;
    const int total = static_cast<int>(sizeof(suite) / sizeof(suite[0]));

    for (const auto& tc : suite) {
        std::cout << "[RUN ] " << tc.name << "\n";
        if (tc.fn()) {
            std::cout << "[PASS] " << tc.name << "\n";
            passed++;
        } else {
            std::cout << "[FAIL] " << tc.name << "\n";
        }
    }

    std::cout << "\nSummary: " << passed << "/" << total << " tests passed.\n";
    return (passed == total) ? 0 : 1;
}
