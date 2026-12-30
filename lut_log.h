// IndigoLUTLog's colour maths: linear light -> Apple Log -> the original Apple Log LUT, the way the Blackmagic Camera app
// feeds that LUT, then one of the "looks": ways of showing the LUT's output. Plain C, so test_log.c can check it without
// an iPhone.
#pragma once
#include "lut_core.h"

// Blackmagic Camera lets a LUT's output be labelled Rec.709, Rec.2020 or P3 D65 (its tech specs page), and the label
// decides how the preview shows it. Which label and which rendering looked right is not known here, so each is a look.
typedef enum {
    LogLook709,   // shown as Rec.709 video is on Apple screens (gamma 1.961)
    LogLookSRGB,  // the LUT's numbers as they are, read as a normal sRGB photo
    LogLook24,    // shown as Rec.709 on a broadcast monitor (gamma 2.4): darker, more contrast
    LogLookP3,    // the numbers read as Display P3: more saturated
    LogLook2020,  // the numbers read as Rec.2020: most saturated
    LogLookHLG,   // the numbers read as HLG HDR (BT.2100, white at 203 nits): saved as a real HDR photo
    kLogLookCount
} LogLook;

// Apple Log Profile white paper; colour-science uses the same constants. 18% grey (0.18) gives 0.4882725.
static inline float lut_apple_log(float r) {
    if (r >= 0.01f) return 0.08550479f * log2f(r + 0.00964052f) + 0.69336945f;
    if (r >= -0.05641088f) return 47.28711236f * (r + 0.05641088f) * (r + 0.05641088f);
    return 0;
}

static inline float lut_srgb_encode(float linear) {
    linear = fminf(fmaxf(linear, 0), 1);
    return linear <= 0.0031308f ? 12.92f * linear : 1.055f * powf(linear, 1 / 2.4f) - 0.055f;
}

// A finished photo (even with an HDR gain map below white) already passed through a camera S-curve (shadow toe +
// contrast + highlight shoulder). Undo it before Apple Log so Log LUTs do not apply a second S-curve and crush shadows.
// Anchored at 18% grey (0.18 -> 0.18); for HDR gain-map input, switches to tangent continuation at L = 1 (d = 0.70745).
static inline float lut_display_to_scene(float d, bool hdr) {
    if (d <= 0.0f) return d;
    const float p = 1.4f, k = 41.0f / 9.0f;
    const float dc = hdr ? 0.70745f : 0.985f;
    if (d <= dc) return 0.18f * powf(k * d / (1.0f - d), 1.0f / p);
    float l0 = 0.18f * powf(k * dc / (1.0f - dc), 1.0f / p);
    float slope = l0 / (p * dc * (1.0f - dc));
    return l0 + slope * (d - dc);
}

// HLG signal -> linear light relative to a photo's white (values above 1 are HDR). BT.2100 on a 1000-nit display, with
// the 203-nit reference white of BT.2408.
static inline void lut_hlg_to_linear(float v[3]) {
    const float a = 0.17883277f, b = 0.28466892f, c = 0.55991073f;
    for (int i = 0; i < 3; i++) v[i] = v[i] <= 0.5f ? v[i] * v[i] / 3 : (expf((v[i] - c) / a) + b) / 12;
    float luminance = 0.2627f * v[0] + 0.6780f * v[1] + 0.0593f * v[2];
    float gain = luminance > 0 ? (1000.0f / 203.0f) * powf(luminance, 0.2f) : 0;
    for (int i = 0; i < 3; i++) v[i] *= gain;
}

// The LUT's output (0-1) -> the numbers written to the picture. Output space: sRGB for 709, sRGB and 2.4; Display P3 for
// P3 and 2020; linear Rec.2020 (HDR) for HLG.
static inline void lut_look_apply(LogLook look, float v[3]) {
    if (look == LogLook709 || look == LogLook24) {
        float gamma = look == LogLook709 ? 1.961f : 2.4f;
        for (int i = 0; i < 3; i++) v[i] = lut_srgb_encode(powf(v[i], gamma));
    } else if (look == LogLook2020) {
        static const float m[3][3] = {{1.3435783f, -0.2821797f, -0.0613986f},  // linear Rec.2020 -> Display P3
                                      {-0.0652975f, 1.0757879f, -0.0104905f},
                                      {0.0028218f, -0.0195985f, 1.0167767f}};
        float in[3];
        for (int i = 0; i < 3; i++) in[i] = powf(v[i], 1.961f);
        for (int r = 0; r < 3; r++) v[r] = lut_srgb_encode(m[r][0] * in[0] + m[r][1] * in[1] + m[r][2] * in[2]);
    } else if (look == LogLookHLG) {
        lut_hlg_to_linear(v);
    }
}

// One pixel. `linear` is Rec.2020 linear light with 1.0 = the photo's white, `gain` is the exposure (2^EV).
static inline void lut_log_pixel(const Lut3D *lut, LogLook look, const float linear[3], float gain, float out[3]) {
    float encoded[3];
    for (int c = 0; c < 3; c++) encoded[c] = fminf(fmaxf(lut_apple_log(linear[c] * gain), 0), 1);
    lut_sample(lut, encoded, out);
    lut_look_apply(look, out);
}
