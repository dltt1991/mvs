#pragma once

#include <cstddef>
#include <cstdint>

namespace colmap {

// Pinned memory allocator for faster GPU transfers
class PinnedMemoryPool {
 public:
  // Allocate pinned (page-locked) host memory for faster GPU transfers
  // Returns nullptr if CUDA is not available or allocation fails
  static uint8_t* Allocate(size_t size);

  // Free pinned memory
  static void Free(uint8_t* ptr);

  // Check if a pointer is from pinned memory pool
  static bool IsPinned(uint8_t* ptr);
};

}  // namespace colmap
