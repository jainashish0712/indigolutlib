// IndigoLUTLog's photo path: decode (as HDR when the photo has a gain map), Apple Log + LUT on the CPU, re-encode.
// Separate from the hooks so test_log_photo.m can run it on a Mac.
#pragma once
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import "lut_log.h"

static const double kLogPhotoQuality = 0.95;
enum { kLogStripRows = 64 };
// shortcut: an HDR decode takes 8 bytes a pixel (390 MB at 48 MP) on top of the output picture, inside the app's save.
// Bigger photos take the SDR path, which needs about what IndigoLUT.dylib needs. Raise after a 48 MP test on the phone.
static const double kLogHDRMaxMegapixels = 25;

typedef struct {
    bool hdr;          // the gain map was applied, so highlights above white went into the LUT
    float brightest;   // largest linear value seen; 1.0 = white
    double seconds;    // decode + convert + encode
} LogInfo;

static inline bool log_has_gain_map(CGImageSourceRef source) {
    CFStringRef types[2] = {kCGImageAuxiliaryDataTypeHDRGainMap, NULL};
    if (@available(iOS 18.0, macOS 15.0, *)) types[1] = kCGImageAuxiliaryDataTypeISOGainMap;
    for (int i = 0; i < 2; i++) {
        CFDictionaryRef info = types[i] ? CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, types[i]) : NULL;
        if (info) {
            CFRelease(info);
            return true;
        }
    }
    return false;
}

// From the file's header; nothing is decoded.
static inline double log_megapixels(CGImageSourceRef source) {
    NSDictionary *p = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    return [p[(__bridge NSString *)kCGImagePropertyPixelWidth] doubleValue] *
           [p[(__bridge NSString *)kCGImagePropertyPixelHeight] doubleValue] / 1e6;
}

// The picture Indigo shows: SDR base + gain map as HDR when iOS can do that, otherwise the SDR base. `*hdr` says which.
static inline CGImageRef log_decode(CGImageSourceRef source, bool *hdr) {
    // Decoding right away makes a broken photo fail here, instead of turning into a black picture later.
    NSString *decodeNow = (__bridge NSString *)kCGImageSourceShouldCacheImmediately;
    *hdr = false;
    if (@available(iOS 17.0, macOS 14.0, *)) {
        if (log_has_gain_map(source) && log_megapixels(source) <= kLogHDRMaxMegapixels) {
            NSDictionary *options = @{decodeNow: @YES, (__bridge NSString *)kCGImageSourceDecodeRequest:
                                                           (__bridge NSString *)kCGImageSourceDecodeToHDR};
            CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, (__bridge CFDictionaryRef)options);
            CGColorSpaceRef space = image ? CGImageGetColorSpace(image) : NULL;
            // HLG/PQ would need a white level this code does not know. Over 8 bits means the gain map was applied.
            if (space && !CGColorSpaceUsesITUR_2100TF(space) && CGImageGetBitsPerComponent(image) > 8) {
                *hdr = true;
                return image;
            }
            CGImageRelease(image);
        }
    }
    return CGImageSourceCreateImageAtIndex(source, 0, (__bridge CFDictionaryRef)@{decodeNow: @YES});
}

// The picture through Apple Log + the LUT, as an 8-bit sRGB-tagged image (the LUT gives Rec.709 values, saved the same way
// IndigoLUT.dylib saves them). CPU on purpose: iOS refuses GPU work from an app in the background, and a photo may
// finish there. Works in strips of rows so memory stays small. NULL if any step failed.
static inline CGImageRef log_render(const Lut3D *lut, CGImageRef source, float ev, float *brightest) {
    if (!lut || !source) return NULL;
    CGColorSpaceRef sourceSpace = CGImageGetColorSpace(source);
    if (sourceSpace && CGColorSpaceUsesITUR_2100TF(sourceSpace)) return NULL;  // HLG/PQ: white level unknown
    size_t width = CGImageGetWidth(source), height = CGImageGetHeight(source);
    size_t strips = (height + kLogStripRows - 1) / kLogStripRows;
    if (!width || !strips) return NULL;

    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGColorSpaceRef linear = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearITUR_2020);
    CGContextRef output = srgb ? CGBitmapContextCreate(NULL, width, height, 8, 0, srgb, (uint32_t)kCGImageAlphaNoneSkipLast) : NULL;
    float *peaks = (float *)calloc(strips, sizeof(float));
    bool *failed = (bool *)calloc(strips, sizeof(bool));
    bool ok = output && linear && peaks && failed;
    if (ok) {
        uint8_t *outPixels = (uint8_t *)CGBitmapContextGetData(output);
        size_t outRow = CGBitmapContextGetBytesPerRow(output);
        float gain = exp2f(ev);
        dispatch_apply(strips, DISPATCH_APPLY_AUTO, ^(size_t s) {
            size_t y0 = s * kLogStripRows, rows = MIN((size_t)kLogStripRows, height - y0);
            CGImageRef part = CGImageCreateWithImageInRect(source, CGRectMake(0, y0, width, rows));
            // Half floats in extended linear Rec.2020: values above 1.0 (highlights from the gain map) survive.
            CGContextRef strip = part ? CGBitmapContextCreate(NULL, width, rows, 16, width * 8, linear,
                                                              (uint32_t)kCGImageAlphaPremultipliedLast |
                                                                  kCGBitmapFloatComponents | kCGBitmapByteOrder16Little)
                                      : NULL;
            if (!strip) {
                failed[s] = true;
                CGImageRelease(part);
                return;
            }
            CGContextDrawImage(strip, CGRectMake(0, 0, width, rows), part);
            const uint8_t *stripPixels = (const uint8_t *)CGBitmapContextGetData(strip);
            size_t stripRow = CGBitmapContextGetBytesPerRow(strip);
            float peak = 0;
            for (size_t y = 0; y < rows; y++) {
                const __fp16 *in = (const __fp16 *)(const void *)(stripPixels + y * stripRow);
                uint8_t *out = outPixels + (y0 + y) * outRow;
                for (size_t x = 0; x < width; x++, in += 4, out += 4) {
                    float rgb[3] = {in[0], in[1], in[2]}, result[3];
                    peak = fmaxf(peak, fmaxf(rgb[0], fmaxf(rgb[1], rgb[2])));
                    lut_log_pixel(lut, rgb, gain, result);
                    for (int c = 0; c < 3; c++) out[c] = (uint8_t)(result[c] * 255.0f + 0.5f);
                }
            }
            peaks[s] = peak;
            CGContextRelease(strip);
            CGImageRelease(part);
        });
    }
    float peak = 0;
    for (size_t s = 0; ok && s < strips; s++) {
        ok = !failed[s];
        peak = fmaxf(peak, peaks[s]);
    }
    if (brightest) *brightest = peak;
    CGImageRef result = ok ? CGBitmapContextCreateImage(output) : NULL;
    free(peaks);
    free(failed);
    CGContextRelease(output);
    CGColorSpaceRelease(linear);
    CGColorSpaceRelease(srgb);
    return result;
}

// The converted file in the same format, or nil if any step failed. `*info` is filled in either way.
static inline NSData *log_encode_photo(const Lut3D *lut, CGImageSourceRef source, float ev, LogInfo *info) {
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    LogInfo result = {false, 0, 0};
    CGImageRef original = log_decode(source, &result.hdr);
    CGImageRef image = log_render(lut, original, ev, &result.brightest);
    CGImageRelease(original);
    if (!image) {
        result.seconds = CFAbsoluteTimeGetCurrent() - start;
        if (info) *info = result;
        return nil;
    }

    // Date, location, camera and orientation come along. The gain map is separate data and is not copied.
    NSDictionary *oldProperties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    NSMutableDictionary *properties = [NSMutableDictionary dictionaryWithDictionary:oldProperties ?: @{}];
    NSString *exifKey = (__bridge NSString *)kCGImagePropertyExifDictionary;
    NSMutableDictionary *exif = [NSMutableDictionary dictionaryWithDictionary:properties[exifKey] ?: @{}];
    exif[(__bridge NSString *)kCGImagePropertyExifColorSpace] = @1;  // sRGB
    properties[exifKey] = exif;
    properties[(__bridge NSString *)kCGImageDestinationLossyCompressionQuality] = @(kLogPhotoQuality);

    NSMutableData *output = [NSMutableData data];
    CGImageDestinationRef destination =
        CGImageDestinationCreateWithData((__bridge CFMutableDataRef)output, CGImageSourceGetType(source), 1, NULL);
    BOOL ok = NO;
    if (destination) {
        CGImageDestinationAddImage(destination, image, (__bridge CFDictionaryRef)properties);
        ok = CGImageDestinationFinalize(destination);
        CFRelease(destination);
    }
    CGImageRelease(image);
    result.seconds = CFAbsoluteTimeGetCurrent() - start;
    if (info) *info = result;
    return ok ? output : nil;
}
