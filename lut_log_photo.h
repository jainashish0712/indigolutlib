// IndigoLUTLog's photo path: decode (as HDR when the photo has a gain map), Apple Log + LUT on the CPU, re-encode.
// Separate from the hooks so test_log_photo.m can run it on a Mac.
#pragma once
#import <CoreGraphics/CoreGraphics.h>
#import <CoreImage/CoreImage.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import "lut_log.h"

static const double kLogPhotoQuality = 0.95;
enum { kLogStripRows = 64 };
// shortcut: an HDR decode takes 8 bytes a pixel (390 MB at 48 MP) on top of the output picture, inside the app's save.
// Bigger photos take the SDR path, which needs about what IndigoLUT.dylib needs. Raise after a 48 MP test on the phone.
static const double kLogHDRMaxMegapixels = 25;

typedef struct {
    bool hdr;          // highlights above white, from the gain map, went into the LUT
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

// The SDR picture in the file. Decoding right away makes a broken photo fail here, instead of turning into a black
// picture later.
static inline CGImageRef log_decode_sdr(CGImageSourceRef source) {
    NSDictionary *options = @{(__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES};
    return CGImageSourceCreateImageAtIndex(source, 0, (__bridge CFDictionaryRef)options);
}

// The picture Indigo shows: SDR base + gain map as HDR when iOS can do that, otherwise the SDR base. `*hdr` says which.
// Core Image applies the gain map and gives linear light with 1.0 = the photo's white. (ImageIO's own HDR decode can
// hand back PQ, whose white level this code would have to guess.)
static inline CGImageRef log_decode(CGImageSourceRef source, bool *hdr) {
    *hdr = false;
    if (@available(iOS 17.0, macOS 14.0, *)) {
        if (log_has_gain_map(source) && log_megapixels(source) <= kLogHDRMaxMegapixels) {
            CIImage *expanded = [[CIImage alloc] initWithCGImageSource:source index:0 options:@{
                kCIImageExpandToHDR: @YES,
                kCIImageApplyOrientationProperty: @NO,  // the orientation is copied with the other properties
            }];
            CIContext *context = [CIContext contextWithOptions:@{kCIContextCacheIntermediates: @NO}];
            CGColorSpaceRef linear = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearITUR_2020);
            CGImageRef image = expanded && linear ? [context createCGImage:expanded fromRect:expanded.extent
                                                                    format:kCIFormatRGBAh colorSpace:linear]
                                                  : NULL;
            CGColorSpaceRelease(linear);
            if (image) {
                *hdr = true;
                return image;
            }
        }
    }
    return log_decode_sdr(source);
}

// The picture through Apple Log + the LUT + the look. 8-bit, tagged sRGB or Display P3 to match the look; for the HLG look
// 16-bit linear Rec.2020 if anything is brighter than white, else 8-bit Display P3. CPU on purpose: iOS refuses GPU work
// from an app in the background, and a photo may finish there. Works in strips of rows so memory stays small. NULL if
// any step failed. Set `displayReferred` for finished photos/UIImages (false for linear RAW); `hdrSource` when expanded
// via an HDR gain map so highlights above white continue smoothly.
static inline CGImageRef log_render(const Lut3D *lut, LogLook look, CGImageRef source, float ev,
                                    bool displayReferred, bool hdrSource, float *brightest) {
    if (!lut || !source) return NULL;
    CGColorSpaceRef sourceSpace = CGImageGetColorSpace(source);
    if (sourceSpace && CGColorSpaceUsesITUR_2100TF(sourceSpace)) return NULL;  // HLG/PQ: white level unknown
    size_t width = CGImageGetWidth(source), height = CGImageGetHeight(source);
    size_t strips = (height + kLogStripRows - 1) / kLogStripRows;
    if (!width || !strips) return NULL;

    bool hdrOut = look == LogLookHLG;
    bool p3 = look == LogLookP3 || look == LogLook2020;
    uint32_t halfFloat = (uint32_t)kCGImageAlphaPremultipliedLast | kCGBitmapFloatComponents | kCGBitmapByteOrder16Little;
    CGColorSpaceRef linear = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearITUR_2020);
    CGColorSpaceRef shown = hdrOut ? NULL : CGColorSpaceCreateWithName(p3 ? kCGColorSpaceDisplayP3 : kCGColorSpaceSRGB);
    CGContextRef output = NULL;
    if (hdrOut && linear) output = CGBitmapContextCreate(NULL, width, height, 16, width * 8, linear, halfFloat);
    if (!hdrOut && shown) output = CGBitmapContextCreate(NULL, width, height, 8, 0, shown, (uint32_t)kCGImageAlphaNoneSkipLast);
    float *peaks = (float *)calloc(strips * 2, sizeof(float));  // per strip: brightest in, then brightest out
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
            CGContextRef strip = part ? CGBitmapContextCreate(NULL, width, rows, 16, width * 8, linear, halfFloat) : NULL;
            if (!strip) {
                failed[s] = true;
                CGImageRelease(part);
                return;
            }
            CGContextDrawImage(strip, CGRectMake(0, 0, width, rows), part);
            const uint8_t *stripPixels = (const uint8_t *)CGBitmapContextGetData(strip);
            size_t stripRow = CGBitmapContextGetBytesPerRow(strip);
            float peak = 0, top = 0;
            for (size_t y = 0; y < rows; y++) {
                const __fp16 *in = (const __fp16 *)(const void *)(stripPixels + y * stripRow);
                uint8_t *out = outPixels + (y0 + y) * outRow;
                __fp16 *outHDR = (__fp16 *)(void *)out;
                for (size_t x = 0; x < width; x++, in += 4) {
                    float rgb[3] = {in[0], in[1], in[2]}, result[3];
                    peak = fmaxf(peak, fmaxf(rgb[0], fmaxf(rgb[1], rgb[2])));
                    if (displayReferred) {
                        for (int c = 0; c < 3; c++) rgb[c] = lut_display_to_scene(rgb[c], hdrSource);
                    }
                    lut_log_pixel(lut, look, rgb, gain, result);
                    if (hdrOut) {
                        top = fmaxf(top, fmaxf(result[0], fmaxf(result[1], result[2])));
                        for (int c = 0; c < 3; c++) outHDR[x * 4 + c] = (__fp16)result[c];
                        outHDR[x * 4 + 3] = (__fp16)1;
                    } else {
                        for (int c = 0; c < 3; c++) out[x * 4 + c] = (uint8_t)(result[c] * 255.0f + 0.5f);
                    }
                }
            }
            peaks[s] = peak;
            peaks[strips + s] = top;
            CGContextRelease(strip);
            CGImageRelease(part);
        });
    }
    float peak = 0, top = 0;
    for (size_t s = 0; ok && s < strips; s++) {
        ok = !failed[s];
        peak = fmaxf(peak, peaks[s]);
        top = fmaxf(top, peaks[strips + s]);
    }
    if (brightest) *brightest = peak;
    CGImageRef result = ok ? CGBitmapContextCreateImage(output) : NULL;
    if (result && hdrOut && !(top > 1)) {  // nothing for a gain map to hold, so save a normal picture
        CGColorSpaceRef wide = CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3);
        CGContextRef flat =
            wide ? CGBitmapContextCreate(NULL, width, height, 8, 0, wide, (uint32_t)kCGImageAlphaNoneSkipLast) : NULL;
        if (flat) CGContextDrawImage(flat, CGRectMake(0, 0, width, height), result);
        CGImageRelease(result);
        result = flat ? CGBitmapContextCreateImage(flat) : NULL;
        CGContextRelease(flat);
        CGColorSpaceRelease(wide);
    }
    free(peaks);
    free(failed);
    CGContextRelease(output);
    CGColorSpaceRelease(linear);
    CGColorSpaceRelease(shown);
    return result;
}

// `image` (released here) as a file of `type` carrying `oldProperties`, or nil. More than 8 bits means the HLG look with
// something brighter than white: that gets a gain map, which needs iOS 18.
static inline NSData *log_write(CGImageRef image, NSDictionary *oldProperties, CFStringRef type, LogLook look) {
    // Date, location, camera and orientation come along. The old gain map is separate data and is not copied.
    NSMutableDictionary *properties = [NSMutableDictionary dictionaryWithDictionary:oldProperties ?: @{}];
    NSString *exifKey = (__bridge NSString *)kCGImagePropertyExifDictionary;
    NSMutableDictionary *exif = [NSMutableDictionary dictionaryWithDictionary:properties[exifKey] ?: @{}];
    bool srgb = look == LogLook709 || look == LogLookSRGB || look == LogLook24;
    exif[(__bridge NSString *)kCGImagePropertyExifColorSpace] = srgb ? @1 : @65535;  // sRGB, or "see the profile"
    properties[exifKey] = exif;
    [properties removeObjectForKey:(__bridge NSString *)kCGImagePropertyProfileName];  // the picture brings its own
    if (CGImageGetBitsPerComponent(image) > 8) {  // the HLG look with something brighter than white
        // ImageIO makes the SDR base and the ISO gain map from the HDR picture. Without it, the original is saved.
        if (@available(iOS 18.0, macOS 15.0, *)) {
            properties[(__bridge NSString *)kCGImageDestinationEncodeRequest] =
                (__bridge NSString *)kCGImageDestinationEncodeToISOGainmap;
        } else {
            CGImageRelease(image);
            return nil;
        }
    }
    properties[(__bridge NSString *)kCGImageDestinationLossyCompressionQuality] = @(kLogPhotoQuality);

    NSMutableData *output = [NSMutableData data];
    CGImageDestinationRef destination =
        CGImageDestinationCreateWithData((__bridge CFMutableDataRef)output, type, 1, NULL);
    BOOL ok = NO;
    if (destination) {
        CGImageDestinationAddImage(destination, image, (__bridge CFDictionaryRef)properties);
        ok = CGImageDestinationFinalize(destination);
        CFRelease(destination);
    }
    CGImageRelease(image);
    return ok ? output : nil;
}

// The converted file in the same format, or nil if any step failed. `*info` is filled in either way.
static inline NSData *log_encode_photo(const Lut3D *lut, LogLook look, CGImageSourceRef source, float ev, LogInfo *info) {
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    LogInfo result = {false, 0, 0};
    // The HDR output costs as much memory again as the HDR decode, so very large photos are saved as the 709 look.
    if (look == LogLookHLG && log_megapixels(source) > kLogHDRMaxMegapixels) look = LogLook709;
    CGImageRef original = log_decode(source, &result.hdr);
    CGImageRef image = log_render(lut, look, original, ev, true, result.hdr, &result.brightest);
    CGImageRelease(original);
    // Nothing brighter than white, or the HDR step did not work (it may not in the background): use the plain picture.
    if (result.hdr && !(image && result.brightest > 1.01f)) {
        CGImageRelease(image);
        result.hdr = false;
        original = log_decode_sdr(source);
        image = log_render(lut, look, original, ev, true, false, &result.brightest);
        CGImageRelease(original);
    }
    if (!image) {
        result.seconds = CFAbsoluteTimeGetCurrent() - start;
        if (info) *info = result;
        return nil;
    }

    NSDictionary *oldProperties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    NSData *output = log_write(image, oldProperties, CGImageSourceGetType(source), look);
    result.seconds = CFAbsoluteTimeGetCurrent() - start;
    if (info) *info = result;
    return output;
}
