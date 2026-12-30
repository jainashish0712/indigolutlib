// Checks lut_log.h on any computer. The expected values were computed separately in Python (numpy) from Apple's
// constants and LUT-log.cube, so this also fails if LUT-log.cube is replaced: recompute them for a different LUT.
// cc -O1 test_log.c -lm -o test_log && ./test_log LUT-log.cube
#include "lut_log.h"
#include <stdio.h>

static int failures = 0;
static void check(bool ok, const char *what, double got, double want) {
    printf("%s: %s (got %.6f, want %.6f)\n", ok ? "ok  " : "FAIL", what, got, want);
    if (!ok) failures++;
}

int main(int argc, char **argv) {
    static char text[1 << 20];
    FILE *file = argc > 1 ? fopen(argv[1], "rb") : NULL;
    size_t length = file ? fread(text, 1, sizeof(text), file) : 0;
    if (file) fclose(file);
    Lut3D lut;
    if (!length || !lut_parse(text, length, &lut)) {
        printf("FAIL: LUT not readable\n");
        return 1;
    }
    check(lut.n == 16, "LUT-log.cube is the 16-point original", lut.n, 16);

    // Apple Log curve, both pieces and the floor.
    const float curve[][2] = {{-0.1f, 0}, {0, 0.1504765f}, {0.005f, 0.1783337f}, {0.01f, 0.2085553f},
                              {0.18f, 0.4882725f}, {1, 0.6945530f}, {4, 0.8646760f}, {12, 1.0000000f}};
    for (size_t i = 0; i < sizeof(curve) / sizeof(curve[0]); i++) {
        float got = lut_apple_log(curve[i][0]);
        char what[64];
        snprintf(what, sizeof(what), "Apple Log of %g", curve[i][0]);
        check(fabsf(got - curve[i][1]) < 2e-5f, what, got, curve[i][1]);
    }
    float below = lut_apple_log(0.00999f), above = lut_apple_log(0.01f);
    check(fabsf(above - below) < 1e-4f, "the two pieces meet at 0.01", below, above);
    bool rising = true;
    for (float r = 0.0005f, last = lut_apple_log(0); r < 12; r *= 1.01f) {
        rising = rising && lut_apple_log(r) > last;
        last = lut_apple_log(r);
    }
    check(rising, "brighter light always gives a higher code", rising, 1);

    // Whole pixels: linear Rec.2020 in, LUT output out. Exposure is the gain.
    struct { float in[3], gain, want[3]; const char *what; } pixels[] = {
        {{0.18f, 0.18f, 0.18f}, 1, {0.386844f, 0.395139f, 0.399208f}, "18% grey"},
        {{1, 1, 1}, 1, {0.678771f, 0.679376f, 0.713753f}, "white"},
        {{4, 4, 4}, 1, {0.751170f, 0.764885f, 0.796947f}, "2 stops over white (HDR highlight)"},
        {{12, 12, 12}, 1, {0.764088f, 0.778550f, 0.813309f}, "12x white (top of Apple Log)"},
        {{50, 50, 50}, 1, {0.764088f, 0.778550f, 0.813309f}, "50x white stays at the top (the sun)"},
        {{0.5f, 0.2f, 0.05f}, 1, {0.750296f, 0.552356f, 0.328819f}, "orange"},
        {{0.02f, 0.05f, 0.3f}, 1, {0.004098f, 0.099419f, 0.274533f}, "dark blue"},
        {{0, 0, 0}, 1, {0.004098f, 0.004098f, 0.004098f}, "black"},
        {{0.18f, 0.18f, 0.18f}, 1.414213562f, {0.457968f, 0.469763f, 0.479547f}, "18% grey at +0.5 EV"},
        {{0.5f, 0.2f, 0.05f}, 0.5f, {0.665311f, 0.433282f, 0.150399f}, "orange at -1 EV"},
    };
    for (size_t i = 0; i < sizeof(pixels) / sizeof(pixels[0]); i++) {
        float out[3];
        lut_log_pixel(&lut, LogLookSRGB, pixels[i].in, pixels[i].gain, out);
        for (int c = 0; c < 3; c++) {
            char what[96];
            snprintf(what, sizeof(what), "%s, %s", pixels[i].what, (const char *[]){"red", "green", "blue"}[c]);
            check(fabsf(out[c] - pixels[i].want[c]) < 1e-4f, what, out[c], pixels[i].want[c]);
        }
    }
    // The other looks, worked out separately (Python, exact transforms of the same LUT).
    struct { LogLook look; float in[3], want[3]; const char *what; } looks[] = {
        {LogLook709, {0.180000f, 0.180000f, 0.180000f}, {0.430551f, 0.439041f, 0.443195f}, "18% grey, 709 look"},
        {LogLook709, {1.000000f, 1.000000f, 1.000000f}, {0.713699f, 0.714259f, 0.745920f}, "white, 709 look"},
        {LogLook709, {4.000000f, 4.000000f, 4.000000f}, {0.780065f, 0.792502f, 0.821419f}, "4x white, 709 look"},
        {LogLook709, {0.349950f, 0.204893f, 0.064323f}, {0.678628f, 0.563497f, 0.358605f}, "orange, 709 look"},
        {LogLook24, {0.180000f, 0.180000f, 0.180000f}, {0.353120f, 0.361871f, 0.366165f}, "18% grey, 2.4 look"},
        {LogLook24, {1.000000f, 1.000000f, 1.000000f}, {0.661103f, 0.661741f, 0.698010f}, "white, 2.4 look"},
        {LogLook24, {4.000000f, 4.000000f, 4.000000f}, {0.737484f, 0.751954f, 0.785779f}, "4x white, 2.4 look"},
        {LogLook24, {0.349950f, 0.204893f, 0.064323f}, {0.621324f, 0.493808f, 0.280388f}, "orange, 2.4 look"},
        {LogLookP3, {0.180000f, 0.180000f, 0.180000f}, {0.386844f, 0.395139f, 0.399208f}, "18% grey, P3 look"},
        {LogLookP3, {1.000000f, 1.000000f, 1.000000f}, {0.678771f, 0.679376f, 0.713753f}, "white, P3 look"},
        {LogLookP3, {4.000000f, 4.000000f, 4.000000f}, {0.751170f, 0.764885f, 0.796947f}, "4x white, P3 look"},
        {LogLookP3, {0.349950f, 0.204893f, 0.064323f}, {0.641066f, 0.520197f, 0.317903f}, "orange, P3 look"},
        {LogLook2020, {0.180000f, 0.180000f, 0.180000f}, {0.427320f, 0.439545f, 0.443241f}, "18% grey, 2020 look"},
        {LogLook2020, {1.000000f, 1.000000f, 1.000000f}, {0.711500f, 0.713953f, 0.746435f}, "white, 2020 look"},
        {LogLook2020, {4.000000f, 4.000000f, 4.000000f}, {0.773858f, 0.792995f, 0.821860f}, "4x white, 2020 look"},
        {LogLook2020, {0.349950f, 0.204893f, 0.064323f}, {0.720002f, 0.556597f, 0.354520f}, "orange, 2020 look"},
        {LogLookHLG, {0.180000f, 0.180000f, 0.180000f}, {0.135795f, 0.141681f, 0.144614f}, "18% grey, HLG look"},
        {LogLookHLG, {1.000000f, 1.000000f, 1.000000f}, {0.654986f, 0.656920f, 0.778423f}, "white, HLG look"},
        {LogLookHLG, {4.000000f, 4.000000f, 4.000000f}, {1.020702f, 1.094823f, 1.291964f}, "4x white, HLG look"},
        {LogLookHLG, {0.349950f, 0.204893f, 0.064323f}, {0.485311f, 0.283394f, 0.105536f}, "orange, HLG look"},
    };
    for (size_t i = 0; i < sizeof(looks) / sizeof(looks[0]); i++) {
        float out[3];
        lut_log_pixel(&lut, looks[i].look, looks[i].in, 1, out);
        for (int c = 0; c < 3; c++) {
            char what[96];
            snprintf(what, sizeof(what), "%s, %s", looks[i].what, (const char *[]){"red", "green", "blue"}[c]);
            check(fabsf(out[c] - looks[i].want[c]) < 2e-4f, what, out[c], looks[i].want[c]);
        }
    }
    float reference[3] = {0.75f, 0.75f, 0.75f};
    lut_hlg_to_linear(reference);
    check(fabsf(reference[1] - 1) < 2e-3f, "HLG 75% is the photo's white (BT.2408)", reference[1], 1);

    // Display-to-scene inverse S-curve: preserves 0 and 18% grey, lifts crushed shadows, stays finite & smooth in HDR.
    check(fabsf(lut_display_to_scene(0, false)) < 1e-6f, "display_to_scene(0) is 0", lut_display_to_scene(0, false), 0);
    check(fabsf(lut_display_to_scene(-0.02f, false) + 0.02f) < 1e-6f, "negative input stays finite", lut_display_to_scene(-0.02f, false), -0.02f);
    check(fabsf(lut_display_to_scene(0.18f, false) - 0.18f) < 1e-5f, "18% grey anchor (SDR)", lut_display_to_scene(0.18f, false), 0.18f);
    check(fabsf(lut_display_to_scene(0.18f, true) - 0.18f) < 1e-5f, "18% grey anchor (HDR)", lut_display_to_scene(0.18f, true), 0.18f);
    float shadowLift = lut_display_to_scene(0.007f, false);
    check(shadowLift > 0.012f && shadowLift < 0.03f, "crushed shadow 0.007 lifts above Apple Log floor", shadowLift, 0.015f);
    check(isfinite(lut_display_to_scene(1.0f, false)) && lut_display_to_scene(1.0f, false) > 10.0f, "SDR white reaches highlight headroom", lut_display_to_scene(1.0f, false), 18.2f);
    check(fabsf(lut_display_to_scene(0.70745f, true) - 1.0f) < 1e-3f, "HDR join at L=1", lut_display_to_scene(0.70745f, true), 1.0f);
    check(lut_display_to_scene(4.0f, true) > 10.0f, "HDR 4x white stays bright", lut_display_to_scene(4.0f, true), 12.3f);
    lut_free(&lut);
    printf("%s\n", failures ? "FAILED" : "PASSED");
    return failures ? 1 : 0;
}
