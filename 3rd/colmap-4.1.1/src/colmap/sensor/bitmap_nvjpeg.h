#pragma once

#include <cstddef>
#include <cstdint>

namespace colmap {

// Decode JPEG file using CUDA nvJPEG library.
// Returns true on success, false on failure (e.g., CUDA not available, decode error).
// On success, output_data contains RGB/grayscale decoded image data.
// output_width, output_height, output_channels are set to the image dimensions.
// If force_grayscale is true, RGB images are converted to grayscale on GPU.
bool NvjpegDecode(const char* jpeg_file_path,
                  uint8_t** output_data,
                  int* output_width,
                  int* output_height,
                  int* output_channels,
                  bool force_grayscale = false);

// Decode JPEG from memory buffer using nvJPEG.
bool NvjpegDecodeFromMemory(const uint8_t* jpeg_data,
                            size_t jpeg_size,
                            uint8_t** output_data,
                            int* output_width,
                            int* output_height,
                            int* output_channels,
                            bool force_grayscale = false);

// Free nvJPEG-allocated output data
void NvjpegFreeOutput(uint8_t* data);

}  // namespace colmap
