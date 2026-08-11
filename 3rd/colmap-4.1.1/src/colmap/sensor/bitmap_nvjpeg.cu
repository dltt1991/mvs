// GPU-accelerated JPEG decoding using CUDA nvJPEG
#include "colmap/sensor/bitmap_nvjpeg.h"

#include <cuda_runtime.h>
#include <nvjpeg.h>

#include <glog/logging.h>

#include <fstream>
#include <mutex>
#include <vector>

namespace colmap {

// Thread-local nvJPEG context to avoid repeated initialization
struct NvjpegContext {
  nvjpegHandle_t handle = nullptr;
  nvjpegJpegState_t state = nullptr;
  bool initialized = false;

  ~NvjpegContext() {
    if (state) nvjpegJpegStateDestroy(state);
    if (handle) nvjpegDestroy(handle);
  }

  bool Init() {
    if (initialized) return true;

    // Check CUDA availability
    int device_count = 0;
    if (cudaGetDeviceCount(&device_count) != cudaSuccess || device_count == 0) {
      return false;
    }

    // Create nvJPEG handle
    if (nvjpegCreateSimple(&handle) != NVJPEG_STATUS_SUCCESS) {
      return false;
    }

    // Create decode state
    if (nvjpegJpegStateCreate(handle, &state) != NVJPEG_STATUS_SUCCESS) {
      nvjpegDestroy(handle);
      handle = nullptr;
      return false;
    }

    initialized = true;
    return true;
  }
};

// Thread-local storage for nvJPEG contexts
thread_local NvjpegContext g_nvjpeg_ctx;

bool NvjpegDecodeFromMemory(const uint8_t* jpeg_data,
                            size_t jpeg_size,
                            uint8_t** output_data,
                            int* output_width,
                            int* output_height,
                            int* output_channels,
                            bool force_grayscale) {
  if (!g_nvjpeg_ctx.Init()) {
    return false;
  }

  // Get image info
  int nComponents;
  nvjpegChromaSubsampling_t subsampling;
  int widths[NVJPEG_MAX_COMPONENT], heights[NVJPEG_MAX_COMPONENT];
  if (nvjpegGetImageInfo(g_nvjpeg_ctx.handle,
                         jpeg_data,
                         jpeg_size,
                         &nComponents,
                         &subsampling,
                         widths,
                         heights) != NVJPEG_STATUS_SUCCESS) {
    return false;
  }

  *output_width = widths[0];
  *output_height = heights[0];

  // Determine output format and channels
  nvjpegOutputFormat_t output_format;
  if (force_grayscale || nComponents == 1) {
    // Force grayscale output - nvJPEG will do RGB→Y conversion on GPU if needed
    output_format = NVJPEG_OUTPUT_Y;
    *output_channels = 1;
  } else {
    // Keep RGB
    output_format = NVJPEG_OUTPUT_RGBI;  // Interleaved RGB
    *output_channels = 3;
  }

  // Allocate output on GPU
  nvjpegImage_t output_image;
  const size_t pitch = *output_width * *output_channels;
  const size_t total_size = pitch * *output_height;

  if (cudaMalloc(&output_image.channel[0], total_size) != cudaSuccess) {
    return false;
  }

  output_image.pitch[0] = pitch;
  for (int c = 1; c < NVJPEG_MAX_COMPONENT; c++) {
    output_image.channel[c] = nullptr;
    output_image.pitch[c] = 0;
  }

  // Decode with specified output format (use default stream)
  nvjpegStatus_t status = nvjpegDecode(g_nvjpeg_ctx.handle,
                                        g_nvjpeg_ctx.state,
                                        jpeg_data,
                                        jpeg_size,
                                        output_format,
                                        &output_image,
                                        nullptr);  // Use default stream

  if (status != NVJPEG_STATUS_SUCCESS) {
    cudaFree(output_image.channel[0]);
    return false;
  }

  // Return GPU pointer directly (caller will handle D2H if needed)
  *output_data = output_image.channel[0];
  return true;
}

bool NvjpegDecode(const char* jpeg_file_path,
                  uint8_t** output_data,
                  int* output_width,
                  int* output_height,
                  int* output_channels,
                  bool force_grayscale) {
  // Read file into memory
  std::ifstream file(jpeg_file_path, std::ios::binary | std::ios::ate);
  if (!file) {
    return false;
  }

  const size_t file_size = file.tellg();
  file.seekg(0, std::ios::beg);

  std::vector<uint8_t> jpeg_buffer(file_size);
  if (!file.read(reinterpret_cast<char*>(jpeg_buffer.data()), file_size)) {
    return false;
  }

  return NvjpegDecodeFromMemory(jpeg_buffer.data(),
                                jpeg_buffer.size(),
                                output_data,
                                output_width,
                                output_height,
                                output_channels,
                                force_grayscale);
}

void NvjpegFreeOutput(uint8_t* data) {
  if (data) {
    cudaFree(data);
  }
}

}  // namespace colmap
