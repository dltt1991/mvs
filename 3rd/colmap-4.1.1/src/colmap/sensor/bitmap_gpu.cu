// GPU-accelerated bitmap operations using CUDA/NPP
#include "colmap/sensor/bitmap_gpu.h"

#include <cuda_runtime.h>
#include <nppdefs.h>
#include <nppi.h>

#include <glog/logging.h>
#include <mutex>
#include <unordered_map>

namespace colmap {

// Thread-local GPU memory pool to avoid repeated allocation
struct GpuMemoryPool {
  uint8_t* d_src = nullptr;
  uint8_t* d_dst = nullptr;
  size_t src_capacity = 0;
  size_t dst_capacity = 0;

  ~GpuMemoryPool() {
    if (d_src) cudaFree(d_src);
    if (d_dst) cudaFree(d_dst);
  }

  bool EnsureCapacity(size_t src_size, size_t dst_size) {
    if (src_size > src_capacity) {
      if (d_src) cudaFree(d_src);
      if (cudaMalloc(&d_src, src_size) != cudaSuccess) {
        d_src = nullptr;
        src_capacity = 0;
        return false;
      }
      src_capacity = src_size;
    }

    if (dst_size > dst_capacity) {
      if (d_dst) cudaFree(d_dst);
      if (cudaMalloc(&d_dst, dst_size) != cudaSuccess) {
        d_dst = nullptr;
        dst_capacity = 0;
        return false;
      }
      dst_capacity = dst_size;
    }

    return true;
  }
};

// Thread-local storage for memory pools
thread_local GpuMemoryPool g_gpu_pool;

// Warm up NPP library to avoid cold start overhead
static void WarmUpNPP() {
  static std::once_flag warmup_flag;
  std::call_once(warmup_flag, []() {
    // Perform a dummy resize to initialize NPP
    constexpr int dummy_size = 100;
    uint8_t* d_dummy_src = nullptr;
    uint8_t* d_dummy_dst = nullptr;

    if (cudaMalloc(&d_dummy_src, dummy_size * dummy_size) == cudaSuccess &&
        cudaMalloc(&d_dummy_dst, 50 * 50) == cudaSuccess) {

      NppiSize src_size = {dummy_size, dummy_size};
      NppiRect src_roi = {0, 0, dummy_size, dummy_size};
      NppiSize dst_size = {50, 50};
      NppiRect dst_roi = {0, 0, 50, 50};

      nppiResize_8u_C1R(d_dummy_src, dummy_size, src_size, src_roi,
                        d_dummy_dst, 50, dst_size, dst_roi,
                        NPPI_INTER_LINEAR);

      cudaDeviceSynchronize();

      VLOG(1) << "NPP warmed up successfully";
    }

    if (d_dummy_src) cudaFree(d_dummy_src);
    if (d_dummy_dst) cudaFree(d_dummy_dst);
  });
}

bool GpuResize(const uint8_t* src_data,
               int src_width,
               int src_height,
               int channels,
               int dst_width,
               int dst_height,
               uint8_t* dst_data) {
  // Check CUDA availability
  static int device_count = -1;
  if (device_count == -1) {
    if (cudaGetDeviceCount(&device_count) != cudaSuccess) {
      device_count = 0;
    }
  }
  if (device_count == 0) {
    return false;
  }

  // Warm up NPP to avoid cold start
  WarmUpNPP();

  const int src_step = src_width * channels;
  const int dst_step = dst_width * channels;
  const size_t src_size = src_height * src_step;
  const size_t dst_size = dst_height * dst_step;

  // Use thread-local memory pool to avoid repeated allocation
  if (!g_gpu_pool.EnsureCapacity(src_size, dst_size)) {
    return false;
  }

  // Copy to device
  if (cudaMemcpy(g_gpu_pool.d_src, src_data, src_size,
                 cudaMemcpyHostToDevice) != cudaSuccess) {
    return false;
  }

  // NPP resize (use default stream)
  const NppiSize src_size_roi = {src_width, src_height};
  const NppiRect src_rect = {0, 0, src_width, src_height};
  const NppiSize dst_size_roi = {dst_width, dst_height};
  const NppiRect dst_rect = {0, 0, dst_width, dst_height};

  NppStatus npp_status;
  if (channels == 1) {
    npp_status = nppiResize_8u_C1R(g_gpu_pool.d_src,
                                   src_step,
                                   src_size_roi,
                                   src_rect,
                                   g_gpu_pool.d_dst,
                                   dst_step,
                                   dst_size_roi,
                                   dst_rect,
                                   NPPI_INTER_LINEAR);
  } else if (channels == 3) {
    npp_status = nppiResize_8u_C3R(g_gpu_pool.d_src,
                                   src_step,
                                   src_size_roi,
                                   src_rect,
                                   g_gpu_pool.d_dst,
                                   dst_step,
                                   dst_size_roi,
                                   dst_rect,
                                   NPPI_INTER_LINEAR);
  } else {
    return false;
  }

  if (npp_status != NPP_SUCCESS) {
    return false;
  }

  // Copy back to host
  if (cudaMemcpy(dst_data, g_gpu_pool.d_dst, dst_size,
                 cudaMemcpyDeviceToHost) != cudaSuccess) {
    return false;
  }

  return true;
}

bool GpuResizeOnDevice(const uint8_t* d_input,
                       int src_width,
                       int src_height,
                       int channels,
                       int dst_width,
                       int dst_height,
                       uint8_t** d_output) {
  // Check CUDA availability
  static int device_count = -1;
  if (device_count == -1) {
    if (cudaGetDeviceCount(&device_count) != cudaSuccess) {
      device_count = 0;
    }
  }
  if (device_count == 0) {
    return false;
  }

  // Warm up NPP to avoid cold start
  WarmUpNPP();

  const int src_step = src_width * channels;
  const int dst_step = dst_width * channels;
  const size_t dst_size = dst_height * dst_step;

  // Allocate output on GPU
  uint8_t* d_dst = nullptr;
  if (cudaMalloc(&d_dst, dst_size) != cudaSuccess) {
    return false;
  }

  // Perform resize on GPU (device→device, no H2D/D2H, use default stream)
  NppiSize src_size_npp = {src_width, src_height};
  NppiRect src_roi = {0, 0, src_width, src_height};
  NppiSize dst_size_npp = {dst_width, dst_height};
  NppiRect dst_roi = {0, 0, dst_width, dst_height};

  NppStatus status;
  if (channels == 1) {
    // Grayscale
    status = nppiResize_8u_C1R(d_input,
                               src_step,
                               src_size_npp,
                               src_roi,
                               d_dst,
                               dst_step,
                               dst_size_npp,
                               dst_roi,
                               NPPI_INTER_LINEAR);
  } else if (channels == 3) {
    // RGB
    status = nppiResize_8u_C3R(d_input,
                               src_step,
                               src_size_npp,
                               src_roi,
                               d_dst,
                               dst_step,
                               dst_size_npp,
                               dst_roi,
                               NPPI_INTER_LINEAR);
  } else {
    cudaFree(d_dst);
    return false;
  }

  if (status != NPP_SUCCESS) {
    cudaFree(d_dst);
    return false;
  }

  // Synchronize to ensure resize is complete
  if (cudaDeviceSynchronize() != cudaSuccess) {
    cudaFree(d_dst);
    return false;
  }

  *d_output = d_dst;
  return true;
}

}  // namespace colmap
