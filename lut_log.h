// IndigoLUTLog's colour maths: linear light -> Apple Log -> the original Apple Log LUT, the way the Blackmagic Camera app
// feeds that LUT. Plain C, so test_log.c can check it without an iPhone.
#pragma once
#include "lut_core.h"

// Apple Log Profile white paper; colour-science uses the same constants. 18% grey (0.18) gives 0.4882725.
static inline float lut_apple_log(float r) {
    if (r >= 0.01f) return 0.08550479f * log2f(r + 0.00964052f) + 0.69336945f;
    if (r >= -0.05641088f) return 47.28711236f * (r + 0.05641088f) * (r + 0.05641088f);
    return 0;
}

// One pixel. `linear` is Rec.2020 linear light with 1.0 = the photo's white, `gain` is the exposure (2^EV).
static inline void lut_log_pixel(const Lut3D *lut, const float linear[3], float gain, float out[3]) {
    float encoded[3];
    for (int c = 0; c < 3; c++) encoded[c] = fminf(fmaxf(lut_apple_log(linear[c] * gain), 0), 1);
    lut_sample(lut, encoded, out);
}
