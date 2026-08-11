#pragma once

#include <cstdint>

namespace colmap {

// Upload GPU uint8 grayscale data directly to SiftGPU internal buffer
// Converts uint8 [0, 255] to float [0.0, 1.0] on GPU
// Returns true on success, false on failure
//
// d_input: GPU pointer to uint8 grayscale data
// width, height: image dimensions
// d_output: GPU pointer to float buffer (must be pre-allocated: width * height * sizeof(float))
bool ConvertUint8ToFloatOnGpu(const uint8_t* d_input,
                               int width,
                               int height,
                               float* d_output);

}  // namespace colmap
