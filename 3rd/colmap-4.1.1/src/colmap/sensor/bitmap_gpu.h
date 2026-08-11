#pragma once

#include <cstdint>

namespace colmap {

// GPU-accelerated resize using CUDA NPP.
// Returns true on success, false if GPU is unavailable or resize fails.
bool GpuResize(const uint8_t* src_data,
               int src_width,
               int src_height,
               int channels,
               int dst_width,
               int dst_height,
               uint8_t* dst_data);

// GPU→GPU resize: input and output are device pointers (no H2D/D2H)
// Allocates output on GPU. Caller must free with cudaFree().
// Returns true on success, false on failure.
bool GpuResizeOnDevice(const uint8_t* d_input,
                       int src_width,
                       int src_height,
                       int channels,
                       int dst_width,
                       int dst_height,
                       uint8_t** d_output);

}  // namespace colmap
