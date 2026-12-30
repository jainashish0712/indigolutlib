// Runs IndigoLUTRaw's picture path on this Mac, on a real Indigo DNG that build-lut-dylibs.sh downloads (a sample shared
// on Adobe's forum; it is not kept in this repo). This is Apple's own RAW reader, so it shows that the reader opens
// Indigo's files. Usage: test_raw LUT-log.cube sample.dng
#import <CoreGraphics/CoreGraphics.h>
#import <CoreImage/CoreImage.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import "lut_raw.h"

static int g_failed;

static void check(BOOL ok, NSString *what) {
    printf("%s: %s\n", ok ? "ok" : "FAIL", what.UTF8String);
    if (!ok) g_failed++;
}

// A flat sRGB grey JPEG, standing in for Indigo's own photo of the shot.
static NSData *grey_jpeg(CGFloat value) {
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef flat = CGBitmapContextCreate(NULL, 64, 48, 8, 0, srgb, (uint32_t)kCGImageAlphaNoneSkipLast);
    CGContextSetRGBFillColor(flat, value, value, value, 1);
    CGContextFillRect(flat, CGRectMake(0, 0, 64, 48));
    CGImageRef image = CGBitmapContextCreateImage(flat);
    NSMutableData *jpeg = [NSMutableData data];
    CGImageDestinationRef destination =
        CGImageDestinationCreateWithData((__bridge CFMutableDataRef)jpeg, CFSTR("public.jpeg"), 1, NULL);
    CGImageDestinationAddImage(destination, image, NULL);
    CGImageDestinationFinalize(destination);
    CFRelease(destination);
    CGImageRelease(image);
    CGContextRelease(flat);
    CGColorSpaceRelease(srgb);
    return jpeg;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        Lut3D lut;
        NSData *cube = argc > 2 ? [NSData dataWithContentsOfFile:@(argv[1])] : nil;
        NSData *dng = argc > 2 ? [NSData dataWithContentsOfFile:@(argv[2])] : nil;
        if (!cube || !dng || !lut_parse((const char *)cube.bytes, cube.length, &lut)) {
            printf("FAIL: could not read the LUT or the sample DNG\n");
            return 1;
        }
        CGImageRef developed = raw_develop(dng);
        check(developed != NULL, @"Apple's RAW reader opens an Indigo DNG");
        if (!developed) return 1;
        size_t width = CGImageGetWidth(developed), height = CGImageGetHeight(developed);
        float median = raw_median(developed);
        printf("NOTE: developed %zux%zu, middle brightness %.3f (another RAW reader gives 0.19), %.1f stops to the fallback\n",
               width, height, median, raw_match_ev(developed, nil));
        check(width >= 4000 && height >= 3000, @"the developed picture is full size, unturned");
        check(median > 0.005f, @"the developed picture is not black");

        NSData *reference = grey_jpeg(0.5);  // linear 0.214
        float matched = median * exp2f(raw_match_ev(developed, reference));
        printf("NOTE: matched to a grey 0.214 photo, middle brightness becomes %.3f\n", matched);
        check(fabsf(matched - 0.214f) < 0.02f, @"brightness is matched to Indigo's photo");
        CGImageRelease(developed);

        LogInfo info = {false, 0, 0};
        NSData *jpeg = raw_encode_photo(&lut, LogLook709, dng, reference, 0, &info);
        CGImageSourceRef source = jpeg ? CGImageSourceCreateWithData((__bridge CFDataRef)jpeg, NULL) : NULL;
        CGImageRef image = source ? log_decode_sdr(source) : NULL;
        NSDictionary *out = source ? CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL)) : nil;
        NSDictionary *in = raw_properties(dng);
        NSString *turn = (__bridge NSString *)kCGImagePropertyOrientation;
        check(image && CGImageGetWidth(image) == width, @"the whole path gives a full-size JPEG");
        check([(out[turn] ?: @1) isEqual:(in[turn] ?: @1)], @"the JPEG keeps the DNG's orientation");
        float brightness = raw_median(image);
        printf("NOTE: RAW JPEG made in %.1f s on this Mac, middle brightness %.3f, brightest input %.1fx white\n",
               info.seconds, brightness, info.brightest);
        check(brightness > 0.01f && brightness < 0.8f, @"the JPEG is neither black nor white");

        CGImageRelease(image);
        if (source) CFRelease(source);
        lut_free(&lut);
    }
    printf("%s\n", g_failed ? "FAIL: RAW checks did not all pass" : "ALL PASSED");
    return g_failed ? 1 : 0;
}
