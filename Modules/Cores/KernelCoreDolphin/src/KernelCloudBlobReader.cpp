#include "KernelCloudBlobReader.hpp"
#include "Common/KernelDolphinHooks.h"

namespace DiscIO
{

namespace
{
constexpr u64 kCloudBlockSize = 2ULL * 1024ULL * 1024ULL;
}

CloudBlobReader::CloudBlobReader(std::string virtual_path)
    : m_virtual_path(std::move(virtual_path)),
      m_cloud_handle(kp_dolphin_cloud_open(m_virtual_path.c_str()))
{
  if (m_cloud_handle)
    m_size = kp_dolphin_cloud_size(m_cloud_handle);
}

CloudBlobReader::~CloudBlobReader()
{
  if (m_cloud_handle)
  {
    kp_dolphin_cloud_close(m_cloud_handle);
    m_cloud_handle = nullptr;
  }
}

bool CloudBlobReader::IsValid() const
{
  return m_cloud_handle != nullptr && m_size > 0;
}

std::unique_ptr<BlobReader> CloudBlobReader::CopyReader() const
{
  auto copy = std::make_unique<CloudBlobReader>(m_virtual_path);
  return copy->IsValid() ? std::move(copy) : nullptr;
}

u64 CloudBlobReader::GetRawSize() const
{
  return m_size;
}

u64 CloudBlobReader::GetDataSize() const
{
  return m_size;
}

u64 CloudBlobReader::GetBlockSize() const
{
  return kCloudBlockSize;
}

bool CloudBlobReader::Read(u64 offset, u64 size, u8* out_ptr)
{
  if (!m_cloud_handle || !out_ptr)
    return false;
  if (size == 0)
    return true;
  if (offset > m_size || size > m_size - offset)
    return false;

  size_t bytes_read = 0;
  return kp_dolphin_cloud_read_at(
      m_cloud_handle, offset, out_ptr, static_cast<size_t>(size), &bytes_read) &&
         bytes_read == static_cast<size_t>(size);
}

std::unique_ptr<BlobReader> CreateCloudBlobReader(const std::string& filename)
{
  auto reader = std::make_unique<CloudBlobReader>(filename);
  return reader->IsValid() ? std::move(reader) : nullptr;
}

}  // namespace DiscIO
