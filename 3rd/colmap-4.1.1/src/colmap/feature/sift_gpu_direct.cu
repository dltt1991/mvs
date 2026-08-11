// GPU-side conversion for direct SiftGPU input
#include "colmap/feature/sift_gpu_direct.h"

#include <cuda_runtime.h>
#include <glog/logging.h>

namespace colmap {

// CUDA kernel: convert uint8 [0, 255] to float [0.0, 1.0]
__global__ void Uint8ToFloatKernel(const uint8_t* input,
                                    float* output,
                                    int width,
                                    int height) {
  const int x = blockIdx.x * blockDim.x + threadIdx.x;
  const int y = blockIdx.y * blockDim.y + threadIdx.y;

  if (x < width && y < height) {
    const int idx = y * width + x;
    // Normalize uint8 [0, 255] to float [0.0, 1.0]
    output[idx] = static_cast<float>(input[idx]) / 255.0f;
  }
}

bool ConvertUint8ToFloatOnGpu(const uint8_t* d_input,
                               int width,
                               int height,
                               float* d_output) {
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

  // Launch kernel with 16x16 thread blocks
  dim3 block_dim(16, 16);
  dim3 grid_dim((width + block_dim.x - 1) / block_dim.x,
                (height + block_dim.y - 1) / block_dim.y);

  Uint8ToFloatKernel<<<grid_dim, block_dim>>>(d_input, d_output, width, height);

  // Check for launch errors
  cudaError_t err = cudaGetLastError();
  if (err != cudaSuccess) {
    VLOG(3) << "CUDA kernel launch failed: " << cudaGetErrorString(err);
    return false;
  }

  // Synchronize to ensure conversion is complete
  if (cudaDeviceSynchronize() != cudaSuccess) {
    VLOG(3) << "CUDA synchronization failed";
    return false;
  }

  return true;
}

}  // namespace colmap
