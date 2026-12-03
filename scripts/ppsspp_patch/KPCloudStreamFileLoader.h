// KernelPlay CloudStream FileLoader for PPSSPP (libretro build).
// Copied into Core/FileLoaders/ by scripts/build_ppsspp_ios.sh.
//
// Serves `csvfs://<gameId>.<ext>` paths straight from the host-injected
// CSStreamVTable (CloudStreamVFS). Backs ISO/CSO/CHD block devices, which all
// read through FileLoader. Keeps a bounded in-RAM LRU of 2 MB blocks
// (12 blocks = 24 MB) so PPSSPP's 2 KB sector reads don't hit the network layer
// one by one. Nothing is ever written to disk here.
#pragma once

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <list>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

#include "Core/Loaders.h"
#include "Core/FileLoaders/kp/cloud_stream_vfs.h"
#include "Core/FileLoaders/kp/CloudStreamReader.hpp"

namespace kp_ppsspp {

// Storage for the vtable injected by the KernelPlay host via
// kp_ppsspp_set_stream_vtable() (defined in Core/Loaders.cpp).
CSStreamVTable *ActiveStreamVTable();
std::mutex &ActiveStreamMutex();

inline bool IsCloudStreamPath(const Path &path) {
	const std::string &s = path.ToString();
	return s.compare(0, 8, "csvfs://") == 0;
}

}  // namespace kp_ppsspp

class KPCloudStreamFileLoader : public FileLoader {
public:
	static constexpr size_t kBlockSize = 2u * 1024u * 1024u;
	static constexpr size_t kMaxBlocks = 12;  // 24 MB RAM budget

	explicit KPCloudStreamFileLoader(const Path &path) : path_(path) {
		std::lock_guard<std::mutex> guard(kp_ppsspp::ActiveStreamMutex());
		reader_ = kernelplay::CloudStreamReader(*kp_ppsspp::ActiveStreamVTable());
		size_ = reader_.is_valid() ? static_cast<s64>(reader_.get_size()) : 0;
	}

	bool Exists() override { return reader_.is_valid() && size_ > 0; }
	bool ExistsFast() override { return Exists(); }
	bool IsDirectory() override { return false; }
	s64 FileSize() override { return size_; }
	Path GetPath() const override { return path_; }

	size_t ReadAt(s64 absolutePos, size_t bytes, size_t count, void *data, Flags flags = Flags::NONE) override {
		if (count == 0 || bytes == 0) return 0;
		const size_t total = bytes * count;
		const size_t got = ReadRange(absolutePos, total, static_cast<uint8_t *>(data));
		return got / bytes;
	}

	size_t ReadAt(s64 absolutePos, size_t bytes, void *data, Flags flags = Flags::NONE) override {
		return ReadRange(absolutePos, bytes, static_cast<uint8_t *>(data));
	}

	std::string LatestError() const override { return lastError_; }

private:
	size_t ReadRange(s64 pos, size_t bytes, uint8_t *out) {
		if (pos < 0 || !out || !Exists()) return 0;
		if (pos >= size_) return 0;
		if (static_cast<s64>(bytes) > size_ - pos) bytes = static_cast<size_t>(size_ - pos);

		std::lock_guard<std::mutex> guard(mutex_);
		size_t done = 0;
		while (done < bytes) {
			const uint64_t abs = static_cast<uint64_t>(pos) + done;
			const uint64_t blockIndex = abs / kBlockSize;
			const size_t inBlock = static_cast<size_t>(abs % kBlockSize);
			const std::vector<uint8_t> *block = GetBlock(blockIndex);
			if (!block || inBlock >= block->size()) break;
			const size_t n = std::min(bytes - done, block->size() - inBlock);
			memcpy(out + done, block->data() + inBlock, n);
			done += n;
		}
		return done;
	}

	const std::vector<uint8_t> *GetBlock(uint64_t index) {
		auto it = blocks_.find(index);
		if (it != blocks_.end()) {
			lru_.splice(lru_.begin(), lru_, it->second.lruPos);
			return &it->second.data;
		}
		const uint64_t start = index * kBlockSize;
		const size_t len = static_cast<size_t>(std::min<uint64_t>(kBlockSize, static_cast<uint64_t>(size_) - start));
		std::vector<uint8_t> buf(len);
		size_t readBytes = 0;
		reader_.read_at(start, len, buf.data(), &readBytes);
		if (readBytes == 0) {
			lastError_ = "CloudStream read failed";
			return nullptr;
		}
		buf.resize(readBytes);

		if (blocks_.size() >= kMaxBlocks) {
			const uint64_t victim = lru_.back();
			lru_.pop_back();
			blocks_.erase(victim);
		}
		lru_.push_front(index);
		Entry &e = blocks_[index];
		e.data = std::move(buf);
		e.lruPos = lru_.begin();
		return &e.data;
	}

	struct Entry {
		std::vector<uint8_t> data;
		std::list<uint64_t>::iterator lruPos;
	};

	Path path_;
	kernelplay::CloudStreamReader reader_;
	s64 size_ = 0;
	std::mutex mutex_;
	std::unordered_map<uint64_t, Entry> blocks_;
	std::list<uint64_t> lru_;
	std::string lastError_;
};
