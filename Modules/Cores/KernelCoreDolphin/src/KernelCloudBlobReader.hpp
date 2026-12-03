#pragma once

#include <memory>
#include <string>

#include "DiscIO/Blob.h"

namespace DiscIO
{

/// DiscIO::BlobReader implementation that streams GameCube/Wii disc images directly from an
/// injected `CSStreamVTable` (2 MB blocks, 24 MB in-RAM LRU cache) without downloading the ISO.
class CloudBlobReader final : public BlobReader
{
public:
  explicit CloudBlobReader(std::string virtual_path);
  ~CloudBlobReader() override;

  bool IsValid() const;

  BlobType GetBlobType() const override { return BlobType::PLAIN; }
  std::unique_ptr<BlobReader> CopyReader() const override;

  u64 GetRawSize() const override;
  u64 GetDataSize() const override;
  DataSizeType GetDataSizeType() const override { return DataSizeType::Accurate; }

  u64 GetBlockSize() const override;
  bool HasFastRandomAccessInBlock() const override { return true; }
  std::string GetCompressionMethod() const override { return {}; }
  std::optional<int> GetCompressionLevel() const override { return std::nullopt; }

  bool Read(u64 offset, u64 size, u8* out_ptr) override;

private:
  std::string m_virtual_path;
  void* m_cloud_handle = nullptr;
  u64 m_size = 0;
};

std::unique_ptr<BlobReader> CreateCloudBlobReader(const std::string& filename);

}  // namespace DiscIO
