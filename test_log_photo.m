// Runs on a Mac (GitHub Actions): builds photos like Indigo's, converts them with IndigoLUTLog's code and checks the
// result. Lines starting "NOTE" say what this Mac did with an HDR gain map; the build puts them in the release notes.
// clang -fobjc-arc -framework Foundation -framework CoreGraphics -framework CoreImage -framework ImageIO \
//   test_log_photo.m -o test_log_photo
// ./test_log_photo LUT-log.cube
#import "lut_list.h"
#import "lut_log_photo.h"

enum { W = 64, H = 150, kBand = 8 };  // 150 rows: the last 64-row strip is a partial one
static int failures = 0;
static void check(BOOL ok, NSString *what) {
    printf("%s: %s\n", ok ? "ok  " : "FAIL", what.UTF8String);
    if (!ok) failures++;
}

static NSString *key(CFStringRef k) { return (__bridge NSString *)k; }

// What the dylib should give for an sRGB colour: sRGB -> linear -> Rec.2020 -> scene linear -> Apple Log -> LUT -> look.
static void expected_look(const Lut3D *lut, LogLook look, const uint8_t srgb[3], float gain, int out[3]) {
    static const float m[3][3] = {{0.6274040f, 0.3292820f, 0.0433136f},
                                  {0.0690970f, 0.9195400f, 0.0113612f},
                                  {0.0163916f, 0.0880132f, 0.8955950f}};
    float linear[3], rec2020[3], result[3];
    for (int c = 0; c < 3; c++) {
        float s = srgb[c] / 255.0f;
        linear[c] = s <= 0.04045f ? s / 12.92f : powf((s + 0.055f) / 1.055f, 2.4f);
    }
    for (int r = 0; r < 3; r++) {
        rec2020[r] = lut_display_to_scene(m[r][0] * linear[0] + m[r][1] * linear[1] + m[r][2] * linear[2], false);
    }
    lut_log_pixel(lut, look, rec2020, gain, result);
    for (int c = 0; c < 3; c++) out[c] = (int)lroundf(result[c] * 255.0f);
}

static void expected_srgb(const Lut3D *lut, const uint8_t srgb[3], float gain, int out[3]) {
    expected_look(lut, LogLookSRGB, srgb, gain, out);
}

static void expected_linear(const Lut3D *lut, float grey, bool hdr, int out[3]) {
    float v = lut_display_to_scene(grey, hdr);
    float in[3] = {v, v, v}, result[3];
    lut_log_pixel(lut, LogLookSRGB, in, 1, result);
    for (int c = 0; c < 3; c++) out[c] = (int)lroundf(result[c] * 255.0f);
}

// Pixel (x, y), counted from the top-left, as stored: `spaceName` must be the picture's own colour space.
static void pixel_in(CGImageRef image, CFStringRef spaceName, size_t x, size_t y, int out[3]) {
    size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
    uint8_t *px = (uint8_t *)calloc(w * h, 4);
    CGColorSpaceRef space = CGColorSpaceCreateWithName(spaceName);
    CGContextRef context = CGBitmapContextCreate(px, w, h, 8, w * 4, space, (uint32_t)kCGImageAlphaNoneSkipLast);
    CGContextDrawImage(context, CGRectMake(0, 0, w, h), image);
    for (int c = 0; c < 3; c++) out[c] = px[(y * w + x) * 4 + c];
    CGContextRelease(context);
    CGColorSpaceRelease(space);
    free(px);
}

static void pixel(CGImageRef image, size_t x, size_t y, int out[3]) { pixel_in(image, kCGColorSpaceSRGB, x, y, out); }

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
    NSData *result = source ? log_encode_photo(lut, LogLookSRGB, source, ev, info) : nil;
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
            check(NO, @"HDR test photo could not be made on this Mac, so the HDR path is not proven");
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
        int got[3], want[3], sdrMid[3];
        pixel(image, W / 2, 0, got);
        expected_linear(lut, 4, true, want);
        const uint8_t grey[3] = {118, 118, 118};
        expected_srgb(lut, grey, 1, sdrMid);
        printf("NOTE: 4x-white highlight came out %d,%d,%d; SDR 18%% grey gives %d,%d,%d\n", got[0], got[1], got[2],
               sdrMid[0], sdrMid[1], sdrMid[2]);
        check(got[1] >= sdrMid[1] + 50, @"highlight is brighter than 18% grey");
        near(got, want, 10, @"top: 4x white through Apple Log + LUT");
        pixel(image, W / 2, H - 1, got);
        expected_linear(lut, 0.18f, true, want);
        near(got, want, 8, @"bottom: 18% grey through Apple Log + LUT");
        CGImageRelease(image);
    } else {
        printf("::warning::this Mac is older than macOS 15, so the HDR path is not proven here\n");
        printf("NOTE: HDR not tested (macOS older than 15)\n");
    }
}

// Each look ends up in the file it should: colour profile, pixel values, and for HLG a real HDR photo.
static void test_looks(const Lut3D *lut) {
    printf("--- looks\n");
    const uint8_t white[3] = {255, 255, 255}, orange[3] = {180, 120, 60};
    NSData *photo = make_sdr_photo(CFSTR("public.jpeg"), kCGColorSpaceSRGB, W, H, NULL, white, orange);
    check(photo != nil, @"SDR test photo for the looks made");
    for (int look = LogLook709; photo && look <= LogLook2020; look++) {
        CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)photo, NULL);
        LogInfo info;
        NSData *result = source ? log_encode_photo(lut, (LogLook)look, source, 0, &info) : nil;
        if (source) CFRelease(source);
        check(result != nil, [NSString stringWithFormat:@"look %d converted", look]);
        if (!result) continue;
        source = CGImageSourceCreateWithData((__bridge CFDataRef)result, NULL);
        NSDictionary *p = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
        CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
        CFRelease(source);
        BOOL p3 = look == LogLookP3 || look == LogLook2020;
        NSString *profile = p[key(kCGImagePropertyProfileName)];
        printf("NOTE: look %d is saved with colour profile %s\n", look, profile.UTF8String ?: "none named");
        check([profile containsString:@"P3"] == p3, [NSString stringWithFormat:@"look %d: right colour profile", look]);
        int got[3], want[3];
        pixel_in(image, p3 ? kCGColorSpaceDisplayP3 : kCGColorSpaceSRGB, W / 2, H - 1, got);
        expected_look(lut, (LogLook)look, orange, 1, want);
        near(got, want, 3, [NSString stringWithFormat:@"look %d: orange", look]);
        CGImageRelease(image);
    }
    // HLG on a photo with nothing brighter than white: a normal Display P3 picture, no gain map.
    {
        CGImageSourceRef source = photo ? CGImageSourceCreateWithData((__bridge CFDataRef)photo, NULL) : NULL;
        LogInfo info;
        NSData *result = source ? log_encode_photo(lut, LogLookHLG, source, 0, &info) : nil;
        if (source) CFRelease(source);
        check(result && !has_gain_map(result), @"HLG look on an SDR photo: converted, saved without a gain map");
        if (result) {
            source = CGImageSourceCreateWithData((__bridge CFDataRef)result, NULL);
            CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
            CFRelease(source);
            static const float m[3][3] = {{1.3435783f, -0.2821797f, -0.0613986f},  // linear Rec.2020 -> Display P3
                                          {-0.0652975f, 1.0757879f, -0.0104905f},
                                          {0.0028218f, -0.0195985f, 1.0167767f}};
            const float srgb[3] = {orange[0] / 255.0f, orange[1] / 255.0f, orange[2] / 255.0f};
            static const float to2020[3][3] = {{0.6274040f, 0.3292820f, 0.0433136f},
                                               {0.0690970f, 0.9195400f, 0.0113612f},
                                               {0.0163916f, 0.0880132f, 0.8955950f}};
            float linear[3], in[3], hlg[3];
            for (int c = 0; c < 3; c++) linear[c] = powf((srgb[c] + 0.055f) / 1.055f, 2.4f);
            for (int r = 0; r < 3; r++) {
                in[r] = lut_display_to_scene(to2020[r][0] * linear[0] + to2020[r][1] * linear[1] + to2020[r][2] * linear[2], false);
            }
            lut_log_pixel(lut, LogLookHLG, in, 1, hlg);
            int got[3], want[3];
            for (int r = 0; r < 3; r++) {
                want[r] = (int)lroundf(lut_srgb_encode(m[r][0] * hlg[0] + m[r][1] * hlg[1] + m[r][2] * hlg[2]) * 255.0f);
            }
            pixel_in(image, kCGColorSpaceDisplayP3, W / 2, H - 1, got);
            near(got, want, 4, @"HLG look on an SDR photo: orange");
            CGImageRelease(image);
        }
    }
    if (@available(macOS 15.0, iOS 18.0, *)) {
        photo = make_hdr_photo(W, H, 4.0);
        CGImageSourceRef source = photo ? CGImageSourceCreateWithData((__bridge CFDataRef)photo, NULL) : NULL;
        LogInfo info;
        NSData *result = source ? log_encode_photo(lut, LogLookHLG, source, 0, &info) : nil;
        if (source) CFRelease(source);
        check(result && has_gain_map(result), @"HLG look is saved with a gain map (a real HDR photo)");
        if (!result) return;
        source = CGImageSourceCreateWithData((__bridge CFDataRef)result, NULL);
        bool hdr = false;
        CGImageRef decoded = log_decode(source, &hdr);
        CFRelease(source);
        CGColorSpaceRef linear = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearITUR_2020);
        CGContextRef context = CGBitmapContextCreate(NULL, W, H, 16, W * 8, linear, (uint32_t)kCGImageAlphaPremultipliedLast |
                                                                                    kCGBitmapFloatComponents |
                                                                                    kCGBitmapByteOrder16Little);
        CGContextDrawImage(context, CGRectMake(0, 0, W, H), decoded);
        const __fp16 *top = (const __fp16 *)CGBitmapContextGetData(context) + (W / 2) * 4;
        float v = lut_display_to_scene(4, true), in[3] = {v, v, v}, want[3];
        lut_log_pixel(lut, LogLookHLG, in, 1, want);
        printf("NOTE: HLG look highlight decodes to %.2f %.2f %.2f x white, expected %.2f %.2f %.2f\n", (float)top[0],
               (float)top[1], (float)top[2], want[0], want[1], want[2]);
        BOOL close = YES;
        for (int c = 0; c < 3; c++) close = close && fabsf((float)top[c] - want[c]) < 0.2f * want[c];
        check(hdr && close, @"HLG look: highlight stays brighter than white");
        CGContextRelease(context);
        CGColorSpaceRelease(linear);
        CGImageRelease(decoded);
    }
}

static void big_photos(const Lut3D *lut) {
    const uint8_t sky[3] = {120, 170, 230}, ground[3] = {70, 90, 40};
    NSData *photo = make_sdr_photo(CFSTR("public.jpeg"), kCGColorSpaceDisplayP3, 4032, 3024, NULL, sky, ground);
    CGImageSourceRef source = photo ? CGImageSourceCreateWithData((__bridge CFDataRef)photo, NULL) : NULL;
    LogInfo info = {false, 0, 0};
    NSData *result = source ? log_encode_photo(lut, LogLookSRGB, source, 0, &info) : nil;
    if (source) CFRelease(source);
    printf("NOTE: 12 MP SDR photo on this Mac: %s, %.2f s\n", result ? "converted" : "FAILED", info.seconds);
    check(result != nil, @"12 MP photo converted");
    if (@available(macOS 15.0, iOS 18.0, *)) {
        const size_t sizes[2][2] = {{4032, 3024}, {6000, 4400}};  // 12 MP, and 26.4 MP: over the HDR memory cap
        for (int i = 0; i < 2; i++) {
            photo = make_hdr_photo(sizes[i][0], sizes[i][1], 4.0);
            source = photo ? CGImageSourceCreateWithData((__bridge CFDataRef)photo, NULL) : NULL;
            info = (LogInfo){false, 0, 0};
            result = source ? log_encode_photo(lut, LogLookSRGB, source, 0, &info) : nil;
            if (source) CFRelease(source);
            printf("NOTE: %.1f MP HDR photo on this Mac: %s, %s, %.2f s\n", sizes[i][0] * sizes[i][1] / 1e6,
                   result ? "converted" : "FAILED", info.hdr ? "HDR" : "SDR", info.seconds);
            check(result != nil, @"big HDR photo converted");
            if (i == 1 && result) check(!info.hdr, @"over 25 MP: SDR path, to keep memory low");

            source = photo ? CGImageSourceCreateWithData((__bridge CFDataRef)photo, NULL) : NULL;
            result = source ? log_encode_photo(lut, LogLookHLG, source, 0, &info) : nil;
            if (source) CFRelease(source);
            printf("NOTE: %.1f MP HLG look on this Mac: %s, %.2f s\n", sizes[i][0] * sizes[i][1] / 1e6,
                   result ? (has_gain_map(result) ? "saved as HDR" : "saved as SDR") : "FAILED", info.seconds);
            check(result && has_gain_map(result) == (i == 0), @"HLG look: HDR up to 25 MP, the 709 look above that");
        }
    }
}

static NSURL *temp_dir(NSString *what) {
    NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
                                                                    [what stringByAppendingString:NSUUID.UUID.UUIDString]]
                            isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:url withIntermediateDirectories:YES attributes:nil error:nil];
    return url;
}

static void put(NSURL *folder, NSString *name, NSData *data) {
    [data writeToURL:[folder URLByAppendingPathComponent:name] options:NSDataWritingAtomic error:nil];
}

// LUTs added on the phone: what the folder lists, what loads, and what an import lets in.
static void test_list(const Lut3D *lut, NSData *cube) {
    printf("--- LUT folder and import\n");
    NSArray<IndigoLogTable *> *looks = lut_list_built_ins(lut);
    NSMutableArray<NSString *> *lookNames = [NSMutableArray array];
    for (IndigoLogTable *table in looks) [lookNames addObject:table.name];
    printf("NOTE: built-in looks: %s\n", [lookNames componentsJoinedByString:@", "].UTF8String);
    check(looks.count >= 5 && [looks.firstObject.name isEqualToString:@"Log 709"] && looks.firstObject.look == LogLook709,
          @"the built-in looks are listed, 709 first");
    NSData *junk = [@"LUT_3D_SIZE 2\n0 0 0\n" dataUsingEncoding:NSUTF8StringEncoding];  // too few rows
    NSURL *folder = temp_dir(@"luts"), *picked = temp_dir(@"picked");
    put(folder, @"b.cube", cube);
    put(folder, @"A.CUBE", cube);
    put(folder, @"broken.cube", junk);
    put(folder, @"notes.txt", cube);
    put(folder, @".hidden.cube", cube);
    NSArray<NSString *> *names = lut_list_names(folder);
    printf("NOTE: folder lists %s\n", [names componentsJoinedByString:@", "].UTF8String);
    check(names.count == 3 && [names containsObject:@"A.CUBE"] && [names containsObject:@"b.cube"] &&
              [names containsObject:@"broken.cube"],
          @"folder lists the .cube files (any case), not other or hidden files");
    check([names indexOfObject:@"A.CUBE"] < [names indexOfObject:@"b.cube"], @"folder list is in name order");
    IndigoLogTable *table = lut_list_load(folder, @"b.cube");
    check(table && table.lut->n == 16 && [table.name isEqual:@"b.cube"], @"a good file loads");
    check(!lut_list_load(folder, @"broken.cube"), @"a broken file does not load");
    check(!lut_list_load(folder, @"gone.cube"), @"a missing file does not load");
    check(!lut_list_load(folder, @"notes.txt"), @"a file that is not .cube does not load");

    put(picked, @"My Look.cube", cube);
    put(picked, @"bad.cube", junk);
    put(picked, @"look.txt", cube);
    table = lut_list_import([picked URLByAppendingPathComponent:@"My Look.cube"], folder);
    NSData *copied = [NSData dataWithContentsOfURL:[folder URLByAppendingPathComponent:@"My Look.cube"]];
    check(table && [table.name isEqual:@"My Look.cube"] && [copied isEqual:cube], @"import copies a good .cube");
    check(lut_list_import([picked URLByAppendingPathComponent:@"My Look.cube"], folder) != nil,
          @"importing the same name again replaces it");
    check(!lut_list_import([picked URLByAppendingPathComponent:@"bad.cube"], folder) &&
              ![NSFileManager.defaultManager fileExistsAtPath:[folder URLByAppendingPathComponent:@"bad.cube"].path],
          @"import leaves out a broken .cube");
    check(!lut_list_import([picked URLByAppendingPathComponent:@"look.txt"], folder), @"import leaves out other files");
    // A LUT made for normal photos says so in a comment. LOG would feed it Apple Log, so LOG leaves it out.
    NSMutableData *photoCube = [NSMutableData dataWithData:[@"# photo LUT\n" dataUsingEncoding:NSUTF8StringEncoding]];
    [photoCube appendData:cube];
    put(picked, @"photo.cube", photoCube);
    check(!lut_list_import([picked URLByAppendingPathComponent:@"photo.cube"], folder), @"LOG leaves out a photo LUT");
    // What the LUT button and the preview use when nothing is saved, or the saved file is gone.
    check([lut_list_chosen(folder, nil).name isEqual:@"A.CUBE"] && [lut_list_chosen(folder, @"gone.cube").name isEqual:@"A.CUBE"],
          @"nothing saved: the first usable file by name");
    check([lut_list_chosen(folder, @"b.cube").name isEqual:@"b.cube"], @"the saved file wins");
    check([lut_list_names(folder) containsObject:@"My Look.cube"], @"an imported LUT is listed straight away");
    [NSFileManager.defaultManager removeItemAtURL:folder error:nil];
    [NSFileManager.defaultManager removeItemAtURL:picked error:nil];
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
        test_looks(&lut);
        test_list(&lut, text);
        printf("%s\n", failures ? "FAILED" : "PASSED");
        return failures ? 1 : 0;
    }
}
