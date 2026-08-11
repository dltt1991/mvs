// Pinned memory management for faster GPU transfers
#include "colmap/sensor/bitmap_pinned.h"

#include <cuda_runtime.h>
#include <glog/logging.h>

#include <mutex>
#include <unordered_set>

namespace colmap {

namespace {
// Track pinned memory allocations
std::mutex g_pinned_mutex;
std::unordered_set<uint8_t*> g_pinned_pointers;
bool g_cuda_available = false;
bool g_cuda_checked = false;

bool CheckCudaAvailable() {
  if (g_cuda_checked) {
    return g_cuda_available;
  }

  int device_count = 0;
  g_cuda_available = (cudaGetDeviceCount(&device_count) == cudaSuccess && device_count > 0);
  g_cuda_checked = true;
  return g_cuda_available;
}
}  // namespace

uint8_t* PinnedMemoryPool::Allocate(size_t size) {
  if (!CheckCudaAvailable()) {
    return nullptr;
  }

  uint8_t* ptr = nullptr;
  if (cudaMallocHost(&ptr, size) != cudaSuccess) {
    return nullptr;
  }

  std::lock_guard<std::mutex> lock(g_pinned_mutex);
  g_pinned_pointers.insert(ptr);
  return ptr;
}

void PinnedMemoryPool::Free(uint8_t* ptr) {
  if (!ptr) return;

  {
    std::lock_guard<std::mutex> lock(g_pinned_mutex);
    auto it = g_pinned_pointers.find(ptr);
    if (it == g_pinned_pointers.end()) {
      // Not a pinned pointer, don't free
      return;
    }
    g_pinned_pointers.erase(it);
  }

  cudaFreeHost(ptr);
}

bool PinnedMemoryPool::IsPinned(uint8_t* ptr) {
  std::lock_guard<std::mutex> lock(g_pinned_mutex);
  return g_pinned_pointers.find(ptr) != g_pinned_pointers.end();
}

}  // namespace colmap
