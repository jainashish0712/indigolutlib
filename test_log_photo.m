// Runs on a Mac (GitHub Actions): builds photos like Indigo's, converts them with IndigoLUTLog's code and checks the
// result. Lines starting "NOTE" say what this Mac did with an HDR gain map; the build puts them in the release notes.
// clang -fobjc-arc -framework Foundation -framework CoreGraphics -framework ImageIO test_log_photo.m -o test_log_photo
// ./test_log_photo LUT-log.cube
#import "lut_log_photo.h"

enum { W = 64, H = 150, kBand = 8 };  // 150 rows: the last 64-row strip is a partial one
static int failures = 0;
static void check(BOOL ok, NSString *what) {
    printf("%s: %s\n", ok ? "ok  " : "FAIL", what.UTF8String);
    if (!ok) failures++;
}

static NSString *key(CFStringRef k) { return (__bridge NSString *)k; }

// What the dylib should give for an sRGB colour: sRGB -> linear -> Rec.2020 -> Apple Log -> LUT, done here by hand.
static void expected_srgb(const Lut3D *lut, const uint8_t srgb[3], float gain, int out[3]) {
    static const float m[3][3] = {{0.6274040f, 0.3292820f, 0.0433136f},
                                  {0.0690970f, 0.9195400f, 0.0113612f},
                                  {0.0163916f, 0.0880132f, 0.8955950f}};
    float linear[3], rec2020[3], result[3];
    for (int c = 0; c < 3; c++) {
        float s = srgb[c] / 255.0f;
        linear[c] = s <= 0.04045f ? s / 12.92f : powf((s + 0.055f) / 1.055f, 2.4f);
    }
    for (int r = 0; r < 3; r++) rec2020[r] = m[r][0] * linear[0] + m[r][1] * linear[1] + m[r][2] * linear[2];
    lut_log_pixel(lut, rec2020, gain, result);
    for (int c = 0; c < 3; c++) out[c] = (int)lroundf(result[c] * 255.0f);
}

static void expected_linear(const Lut3D *lut, float grey, int out[3]) {
    float in[3] = {grey, grey, grey}, result[3];
    lut_log_pixel(lut, in, 1, result);
    for (int c = 0; c < 3; c++) out[c] = (int)lroundf(result[c] * 255.0f);
}

// Pixel (x, y), counted from the top-left, as stored (the output is tagged sRGB, so nothing is converted).
static void pixel(CGImageRef image, size_t x, size_t y, int out[3]) {
    size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
    uint8_t *px = (uint8_t *)calloc(w * h, 4);
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(px, w, h, 8, w * 4, srgb, (uint32_t)kCGImageAlphaNoneSkipLast);
    CGContextDrawImage(context, CGRectMake(0, 0, w, h), image);
    for (int c = 0; c < 3; c++) out[c] = px[(y * w + x) * 4 + c];
    CGContextRelease(context);
    CGColorSpaceRelease(srgb);
    free(px);
}

static BOOL near(const int got[3], const int want[3], int tolerance, NSString *what) {
    int diff = 0;
    for (int c = 0; c < 3; c++) diff = MAX(diff, abs(got[c] - want[c]));
    check(diff <= tolerance, [NSString stringWithFormat:@"%@: got %d,%d,%d want %d,%d,%d (±%d)", what, got[0], got[1],
                                                        got[2], want[0], want[1], want[2], tolerance]);
    return diff <= tolerance;
}

static BOOL has_gain_map(NSData *photo) {
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)photo, NULL);
    BOOL found = source && log_has_gain_map(source);
    if (source) CFRelease(source);
    return found;
}

static NSDictionary *camera_data(void) {
    return @{
        key(kCGImagePropertyOrientation): @6,
        key(kCGImagePropertyExifDictionary): @{key(kCGImagePropertyExifDateTimeOriginal): @"2026:12:18 13:00:00"},
        key(kCGImagePropertyGPSDictionary): @{key(kCGImagePropertyGPSLatitude): @12.5, key(kCGImagePropertyGPSLatitudeRef): @"N"},
        key(kCGImageDestinationLossyCompressionQuality): @1.0,
    };
}

static NSData *encode(CGImageRef image, CFStringRef type, NSDictionary *properties) {
    NSMutableData *photo = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)photo, type, 1, NULL);
    if (!destination) return nil;
    CGImageDestinationAddImage(destination, image, (__bridge CFDictionaryRef)properties);
    BOOL ok = CGImageDestinationFinalize(destination);
    CFRelease(destination);
    return ok ? photo : nil;
}

// Top half one colour, bottom half another (sRGB values), stored in `spaceName`. With `band`, the first kBand rows are a
// third colour, so a strip that came out upside down would show.
static NSData *make_sdr_photo(CFStringRef type, CFStringRef spaceName, size_t w, size_t h, const uint8_t *band,
                              const uint8_t top[3], const uint8_t bottom[3]) {
    CGColorSpaceRef space = CGColorSpaceCreateWithName(spaceName), srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(NULL, w, h, 8, 0, space, (uint32_t)kCGImageAlphaNoneSkipLast);
    const uint8_t *colours[3] = {bottom, top, band};  // CG's y axis points up: rectangles are given from the bottom
    CGRect rects[3] = {CGRectMake(0, 0, w, h / 2), CGRectMake(0, h / 2, w, h - h / 2), CGRectMake(0, h - kBand, w, kBand)};
    for (int i = 0; i < 3; i++) {
        if (!colours[i]) continue;
        CGFloat rgba[4] = {colours[i][0] / 255.0, colours[i][1] / 255.0, colours[i][2] / 255.0, 1};
        CGColorRef colour = CGColorCreate(srgb, rgba);
        CGContextSetFillColorWithColor(context, colour);
        CGContextFillRect(context, rects[i]);
        CGColorRelease(colour);
    }
    CGImageRef image = CGBitmapContextCreateImage(context);
    NSData *photo = encode(image, type, camera_data());
    CGImageRelease(image);
    CGContextRelease(context);
    CGColorSpaceRelease(space);
    CGColorSpaceRelease(srgb);
    return photo;
}

// Top half `topWhite` times brighter than white, bottom half 18% grey, saved as a JPEG with an ISO gain map: the
// SDR base + gain map format Indigo uses.
static NSData *make_hdr_photo(size_t w, size_t h, CGFloat topWhite) API_AVAILABLE(macos(15.0), ios(18.0)) {
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearITUR_2020);
    CGContextRef context = CGBitmapContextCreate(NULL, w, h, 16, w * 8, space, (uint32_t)kCGImageAlphaPremultipliedLast |
                                                                                   kCGBitmapFloatComponents |
                                                                                   kCGBitmapByteOrder16Little);
    CGFloat values[2] = {0.18, topWhite};
    for (int i = 0; i < 2; i++) {
        CGFloat rgba[4] = {values[i], values[i], values[i], 1};
        CGColorRef colour = CGColorCreate(space, rgba);
        CGContextSetFillColorWithColor(context, colour);
        CGContextFillRect(context, CGRectMake(0, i ? h / 2 : 0, w, i ? h - h / 2 : h / 2));
        CGColorRelease(colour);
    }
    CGImageRef image = CGBitmapContextCreateImage(context);
    NSMutableDictionary *properties = [NSMutableDictionary dictionaryWithDictionary:camera_data()];
    properties[key(kCGImageDestinationEncodeRequest)] = key(kCGImageDestinationEncodeToISOGainmap);
    NSData *photo = image ? encode(image, CFSTR("public.jpeg"), properties) : nil;
    CGImageRelease(image);
    CGContextRelease(context);
    CGColorSpaceRelease(space);
    return photo;
}

// Converts `photo` and checks what every conversion must keep. Returns the converted picture, or NULL.
static CGImageRef convert(const Lut3D *lut, NSData *photo, CFStringRef type, float ev, LogInfo *info) {
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)photo, NULL);
    NSData *result = source ? log_encode_photo(lut, source, ev, info) : nil;
    if (source) CFRelease(source);
    check(result != nil, @"converted");
    if (!result) return NULL;

    check(!has_gain_map(result), @"saved without HDR gain map");
    source = CGImageSourceCreateWithData((__bridge CFDataRef)result, NULL);
    check(CFEqual(CGImageSourceGetType(source), type), @"same file format");
    NSDictionary *p = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    check([p[key(kCGImagePropertyOrientation)] intValue] == 6, @"orientation kept");
    check([p[key(kCGImagePropertyExifDictionary)][key(kCGImagePropertyExifDateTimeOriginal)] isEqual:@"2026:12:18 13:00:00"],
          @"date kept");
    check(fabs([p[key(kCGImagePropertyGPSDictionary)][key(kCGImagePropertyGPSLatitude)] doubleValue] - 12.5) < 0.001,
          @"location kept");
    CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
    CFRelease(source);
    return image;
}

static void test_sdr(const Lut3D *lut, CFStringRef type, CFStringRef space, int tolerance) {
    printf("--- SDR %s, %s\n", ((__bridge NSString *)type).UTF8String, ((__bridge NSString *)space).UTF8String);
    const uint8_t blue[3] = {30, 60, 140}, white[3] = {255, 255, 255}, orange[3] = {180, 120, 60};
    NSData *photo = make_sdr_photo(type, space, W, H, blue, white, orange);
    if (!photo) {
        printf("::warning::could not make this test photo, skipped\n");
        printf("NOTE: SDR %s test skipped: this Mac could not make the test photo\n", ((__bridge NSString *)type).UTF8String);
        return;
    }
    LogInfo info;
    CGImageRef image = convert(lut, photo, type, 0, &info);
    if (!image) return;
    check(!info.hdr, @"no gain map, so the SDR path");
    check(CGImageGetWidth(image) == W && CGImageGetHeight(image) == H, @"same size");
    int got[3], want[3];
    pixel(image, W / 2, 0, got);
    expected_srgb(lut, blue, 1, want);
    near(got, want, tolerance, @"first row: blue band through Apple Log + LUT (strip not upside down)");
    pixel(image, W / 2, 40, got);
    expected_srgb(lut, white, 1, want);
    near(got, want, tolerance, @"row 40: white through Apple Log + LUT");
    pixel(image, W / 2, H - 1, got);
    expected_srgb(lut, orange, 1, want);
    near(got, want, tolerance, @"last row (partial strip): orange through Apple Log + LUT");
    CGImageRelease(image);

    image = convert(lut, photo, type, 1, &info);
    if (!image) return;
    pixel(image, W / 2, H - 1, got);
    expected_srgb(lut, orange, 2, want);
    near(got, want, tolerance, @"+1 EV: orange twice as bright before the LUT");
    CGImageRelease(image);
}

static void test_hdr(const Lut3D *lut) {
    printf("--- HDR JPEG with ISO gain map\n");
    if (@available(macOS 15.0, iOS 18.0, *)) {
        NSData *photo = make_hdr_photo(W, H, 4.0);
        if (!photo || !has_gain_map(photo)) {
            printf("::warning::could not make an ISO gain map test photo, so the HDR path is not proven here\n");
            printf("NOTE: HDR test photo could not be made on this Mac\n");
            return;
        }
        CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)photo, NULL);
        bool hdr = false;
        CGImageRef decoded = log_decode(source, &hdr);
        CFRelease(source);
        CGColorSpaceRef space = decoded ? CGImageGetColorSpace(decoded) : NULL;
        NSString *spaceName = space ? CFBridgingRelease(CGColorSpaceCopyName(space)) : nil;
        printf("NOTE: HDR decode on this Mac: %s, %zu bits, %s\n", hdr ? "applied the gain map" : "NOT applied",
               decoded ? CGImageGetBitsPerComponent(decoded) : 0, spaceName.UTF8String ?: "no colour space name");
        CGImageRelease(decoded);
        check(hdr, @"gain map applied when decoding");

        LogInfo info;
        CGImageRef image = convert(lut, photo, CFSTR("public.jpeg"), 0, &info);
        if (!image) return;
        printf("NOTE: brightest value from the gain map: %.2fx white (the test photo has 4x)\n", info.brightest);
        check(info.hdr && info.brightest > 2.5f, @"highlights above white reach the LUT");
        int got[3], want[3], sdrWhite[3];
        pixel(image, W / 2, 0, got);
        expected_linear(lut, 4, want);
        const uint8_t white[3] = {255, 255, 255};
        expected_srgb(lut, white, 1, sdrWhite);
        printf("NOTE: 4x-white highlight came out %d,%d,%d; SDR white gives %d,%d,%d\n", got[0], got[1], got[2],
               sdrWhite[0], sdrWhite[1], sdrWhite[2]);
        check(got[1] >= sdrWhite[1] + 8, @"highlight is brighter than SDR white could be");
        near(got, want, 10, @"top: 4x white through Apple Log + LUT");
        pixel(image, W / 2, H - 1, got);
        expected_linear(lut, 0.18f, want);
        near(got, want, 8, @"bottom: 18% grey through Apple Log + LUT");
        CGImageRelease(image);
    } else {
        printf("::warning::this Mac is older than macOS 15, so the HDR path is not proven here\n");
        printf("NOTE: HDR not tested (macOS older than 15)\n");
    }
}

static void big_photos(const Lut3D *lut) {
    const uint8_t sky[3] = {120, 170, 230}, ground[3] = {70, 90, 40};
    NSData *photo = make_sdr_photo(CFSTR("public.jpeg"), kCGColorSpaceDisplayP3, 4032, 3024, NULL, sky, ground);
    CGImageSourceRef source = photo ? CGImageSourceCreateWithData((__bridge CFDataRef)photo, NULL) : NULL;
    LogInfo info = {false, 0, 0};
    NSData *result = source ? log_encode_photo(lut, source, 0, &info) : nil;
    if (source) CFRelease(source);
    printf("NOTE: 12 MP SDR photo on this Mac: %s, %.2f s\n", result ? "converted" : "FAILED", info.seconds);
    check(result != nil, @"12 MP photo converted");
    if (@available(macOS 15.0, iOS 18.0, *)) {
        const size_t sizes[2][2] = {{4032, 3024}, {6000, 4400}};  // 12 MP, and 26.4 MP: over the HDR memory cap
        for (int i = 0; i < 2; i++) {
            photo = make_hdr_photo(sizes[i][0], sizes[i][1], 4.0);
            source = photo ? CGImageSourceCreateWithData((__bridge CFDataRef)photo, NULL) : NULL;
            info = (LogInfo){false, 0, 0};
            result = source ? log_encode_photo(lut, source, 0, &info) : nil;
            if (source) CFRelease(source);
            printf("NOTE: %.1f MP HDR photo on this Mac: %s, %s, %.2f s\n", sizes[i][0] * sizes[i][1] / 1e6,
                   result ? "converted" : "FAILED", info.hdr ? "HDR" : "SDR", info.seconds);
            if (i == 1 && result) check(!info.hdr, @"over 25 MP: SDR path, to keep memory low");
        }
    }
}

int main(int argc, char **argv) {
    @autoreleasepool {
        setvbuf(stdout, NULL, _IOLBF, 0);  // every line reaches the log even if this test crashes
        NSData *text = argc > 1 ? [NSData dataWithContentsOfFile:@(argv[1])] : nil;
        Lut3D lut;
        if (!text || !lut_parse((const char *)text.bytes, text.length, &lut)) {
            printf("FAIL: LUT not readable\n");
            return 1;
        }
        test_sdr(&lut, CFSTR("public.jpeg"), kCGColorSpaceSRGB, 3);
        test_sdr(&lut, CFSTR("public.heic"), kCGColorSpaceDisplayP3, 4);
        test_hdr(&lut);
        big_photos(&lut);
        printf("%s\n", failures ? "FAILED" : "PASSED");
        return failures ? 1 : 0;
    }
}
