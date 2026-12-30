// IndigoLUTRaw's picture path: Apple's RAW reader turns Indigo's DNG into linear Rec.2020 with no tone curve (the kind
// of data Apple Log encodes), then lut_log_photo.h's Apple Log, LUT and look, then JPEG. Separate from the hooks so
// test_raw.m can run it on a Mac.
#pragma once
#import "lut_log_photo.h"

// The developed DNG, or NULL. The pixels lie as the sensor read them; the file's orientation tag says how to turn them.
static inline CGImageRef raw_develop(NSData *dng) {
    CIRAWFilter *raw = dng ? [CIRAWFilter filterWithImageData:dng identifierHint:@"com.adobe.raw-image"] : nil;
    if (!raw) return NULL;
    // Apple documents 0 as "linear response" for these. Indigo's stored values are already at picture brightness (measured
    // on shared samples); its negative baseline exposure belongs with its own tone map, which is not used here.
    raw.boostAmount = 0;
    raw.baselineExposure = 0;
    raw.shadowBias = 0;
    if (raw.localToneMapSupported) raw.localToneMapAmount = 0;
    raw.orientation = kCGImagePropertyOrientationUp;
    CIImage *image = raw.outputImage;
    CIContext *context = [CIContext contextWithOptions:@{kCIContextCacheIntermediates: @NO}];
    CGColorSpaceRef linear = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearITUR_2020);
    CGImageRef result = image && linear ? [context createCGImage:image fromRect:image.extent format:kCIFormatRGBAh
                                                      colorSpace:linear]
                                        : NULL;
    CGColorSpaceRelease(linear);
    return result;
}

static const float kRawMiddle = 0.1f;  // middle brightness used when Indigo saved no photo to compare with

// Middle brightness (median linear luminance) of a picture, read from a small copy. 0 if it cannot be read.
static inline int raw_compare(const void *a, const void *b) {
    float x = *(const float *)a, y = *(const float *)b;
    return (x > y) - (x < y);
}
static inline float raw_median(CGImageRef image) {
    enum { kW = 256, kH = 192 };
    CGColorSpaceRef linear = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearITUR_2020);
    uint32_t halfFloat = (uint32_t)kCGImageAlphaPremultipliedLast | kCGBitmapFloatComponents | kCGBitmapByteOrder16Little;
    CGContextRef small = image && linear ? CGBitmapContextCreate(NULL, kW, kH, 16, kW * 8, linear, halfFloat) : NULL;
    CGColorSpaceRelease(linear);
    if (!small) return 0;
    CGContextDrawImage(small, CGRectMake(0, 0, kW, kH), image);
    const __fp16 *p = (const __fp16 *)CGBitmapContextGetData(small);
    size_t row = CGBitmapContextGetBytesPerRow(small) / sizeof(__fp16);
    static const int kPixels = kW * kH;
    float *values = (float *)malloc((size_t)kPixels * sizeof(float));
    float median = 0;
    if (values) {
        for (int y = 0; y < kH; y++) {
            for (int x = 0; x < kW; x++) {
                const __fp16 *in = p + (size_t)y * row + (size_t)x * 4;
                values[y * kW + x] = 0.2627f * in[0] + 0.6780f * in[1] + 0.0593f * in[2];
            }
        }
        qsort(values, (size_t)kPixels, sizeof(float), raw_compare);
        median = values[kPixels / 2];
        free(values);
    }
    CGContextRelease(small);
    return median;
}

// How many stops to brighten the developed DNG so its middle brightness is that of Indigo's own photo of the same shot
// (`reference`, may be nil). Indigo stores raw data darker than the picture, by amounts that differ from shot to shot:
// on shared samples the matching gain ran from 1x to 6x.
static inline float raw_match_ev(CGImageRef developed, NSData *reference) {
    CGImageSourceRef source = reference ? CGImageSourceCreateWithData((__bridge CFDataRef)reference, NULL) : NULL;
    CGImageRef shown = source ? log_decode_sdr(source) : NULL;
    float target = raw_median(shown);
    CGImageRelease(shown);
    if (source) CFRelease(source);
    target = target > 0.001f ? lut_display_to_scene(target, false) : kRawMiddle;
    float have = raw_median(developed);
    return have > 0 ? fminf(fmaxf(log2f(target / have), -3), 7) : 0;
}

// Date, place, camera and orientation of the DNG. Its sensor-data tags would be wrong on a JPEG and are left out.
static inline NSDictionary *raw_properties(NSData *dng) {
    CGImageSourceRef source = dng ? CGImageSourceCreateWithData((__bridge CFDataRef)dng, NULL) : NULL;
    NSDictionary *all = source ? CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL)) : nil;
    if (source) CFRelease(source);
    NSMutableDictionary *kept = [NSMutableDictionary dictionary];
    for (NSString *key in @[(__bridge NSString *)kCGImagePropertyExifDictionary,
                            (__bridge NSString *)kCGImagePropertyGPSDictionary,
                            (__bridge NSString *)kCGImagePropertyOrientation]) {
        if (all[key]) kept[key] = all[key];
    }
    NSDictionary *oldTIFF = all[(__bridge NSString *)kCGImagePropertyTIFFDictionary];
    NSMutableDictionary *tiff = [NSMutableDictionary dictionary];
    for (NSString *key in @[(__bridge NSString *)kCGImagePropertyTIFFMake, (__bridge NSString *)kCGImagePropertyTIFFModel,
                            (__bridge NSString *)kCGImagePropertyTIFFDateTime,
                            (__bridge NSString *)kCGImagePropertyTIFFOrientation]) {
        if (oldTIFF[key]) tiff[key] = oldTIFF[key];
    }
    kept[(__bridge NSString *)kCGImagePropertyTIFFDictionary] = tiff;
    return kept;
}

// The JPEG to save, or nil if any step failed. `reference` is Indigo's own photo of the shot (may be nil), `ev` the
// user's exposure step on top of the brightness match. `*info` is filled in either way.
static inline NSData *raw_encode_photo(const Lut3D *lut, LogLook look, NSData *dng, NSData *reference, float ev,
                                       LogInfo *info) {
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    LogInfo result = {false, 0, 0};
    CGImageRef developed = raw_develop(dng);
    float match = developed ? raw_match_ev(developed, reference) : 0;
    CGImageRef image = log_render(lut, look, developed, ev + match, false, false, &result.brightest);
    CGImageRelease(developed);
    result.hdr = image && CGImageGetBitsPerComponent(image) > 8;
    NSData *jpeg = image ? log_write(image, raw_properties(dng), CFSTR("public.jpeg"), look) : nil;
    result.seconds = CFAbsoluteTimeGetCurrent() - start;
    if (info) *info = result;
    return jpeg;
}
