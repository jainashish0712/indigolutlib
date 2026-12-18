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
        lut_log_pixel(&lut, pixels[i].in, pixels[i].gain, out);
        for (int c = 0; c < 3; c++) {
            char what[96];
            snprintf(what, sizeof(what), "%s, %s", pixels[i].what, (const char *[]){"red", "green", "blue"}[c]);
            check(fabsf(out[c] - pixels[i].want[c]) < 1e-4f, what, out[c], pixels[i].want[c]);
        }
    }
    lut_free(&lut);
    printf("%s\n", failures ? "FAILED" : "PASSED");
    return failures ? 1 : 0;
}
