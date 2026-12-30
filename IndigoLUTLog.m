// IndigoLUTLog.dylib: while the on-screen "LOG" button is on, photos are saved with the ORIGINAL Apple Log LUT
// (LUT-log.cube), fed the way the Blackmagic Camera app feeds it: picture -> linear -> Rec.2020 -> Apple Log -> LUT.
// When the photo has an HDR gain map, the HDR version goes in, so highlights roll off instead of clipping. A fast flick
// up while LOG is on goes to the next "look" (how the LUT's output is shown, see lut_log.h); only the HLG look saves an
// HDR photo. Long-press the button to change the exposure that goes into the LUT.
//
// More Apple Log LUTs can be added on the phone: long-press LOG while it is off to pick .cube files in the Files picker
// (copied to Documents/IndigoLUTs/). They come after the looks in the flick order.
//
// Separate from IndigoLUT.dylib on purpose. While that dylib's LUT button is on, this one stands aside, so no photo
// gets two LUTs. Same save hooks: if anything goes wrong, Photos gets the original.
#import <UIKit/UIKit.h>
static void log_button_setup(UIButton *button);
static BOOL log_flick_up(void);
#define LUT_BUTTON_CLASS IndigoLUTLogButton
#define LUT_KEY @"IndigoLUTLog"
#define LUT_ROW 2
#define LUT_BUTTON_SETUP(button) log_button_setup(button)
#define LUT_BUTTON_FLICK_UP() log_flick_up()
#define LUT_PICK_CLASS IndigoLUTLogPicker
#define LUT_WORD @"LOG"
#define LUT_FILES_ONLY 0
#import "LUTShared.h"
#import "lut_list.h"
#import "lut_choose.h"
#import "lut_log_photo.h"
#import "lut_photo.h"  // lut_is_photo_type
#import <Photos/Photos.h>
#import <dlfcn.h>
#import <sys/xattr.h>

// Shared with IndigoLUT.dylib: a file either dylib already converted is never converted again.
static const char *const kDoneMark = "com.indigolut.done";

static const float kSteps[] = {0, 0.5f, 1, -1, -0.5f};  // exposure, in stops, in long-press order
static NSString *const kStepNames[] = {@"", @" +½", @" +1", @" −1", @" −½"};
enum { kStepCount = 5 };

static atomic_bool g_on = false;
static atomic_bool g_error = false;
static atomic_bool g_last_hdr = false;
static atomic_int g_step = 0;
static atomic_int g_converted = 0;
static atomic_int g_library_changes = 0;  // times the app changed the photo library
static NSString *g_skipped;               // last file type left alone; main thread only
static _Thread_local BOOL g_nested = NO;  // one Photos call may be built on another; convert only once

// IndigoLUT.dylib's button. While it is on, that dylib converts the photos and this one must not.
static bool old_lut_on(void) {
    static bool (*isOn)(void);
    static dispatch_once_t once;
    dispatch_once(&once, ^{ isOn = (bool (*)(void))dlsym(RTLD_DEFAULT, "IndigoLUTIsOn"); });
    return isOn && isOn();
}

// IndigoLUT.dylib may still be converting a photo when its button is switched off, and then hands over a converted one,
// so LOG also stands aside for 5 seconds after that.
static _Atomic(double) g_lut_off_at;

static bool log_active(void) {
    return atomic_load(&g_on) && !old_lut_on() && CFAbsoluteTimeGetCurrent() - atomic_load(&g_lut_off_at) > 5;
}

// ---------------------------------------------------------------------------------------------------------------------
// Which LUT: the built-in one, or one the user added (see lut_list.h)
// ---------------------------------------------------------------------------------------------------------------------

static NSArray<IndigoLogTable *> *lut_built_ins(void) {
    static NSArray<IndigoLogTable *> *tables;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ tables = lut_list_built_ins(lut_shared()); });
    return tables;
}

// Fast flick up while LOG is on: the next LUT. Otherwise the flick just moves the button.
static BOOL log_flick_up(void) { return log_active() && lut_choose_next(); }

static void note_result(BOOL ok, NSString *what, LogInfo info) {
    atomic_store(&g_error, !ok);
    if (ok) {
        atomic_store(&g_last_hdr, info.hdr);
        atomic_fetch_add(&g_converted, 1);
    }
    LOG("LOG %@: %@ (%@, brightest %.2fx white, %.2f s)", ok ? @"converted" : @"FAILED, original saved", what,
        info.hdr ? @"HDR" : @"SDR", info.brightest, info.seconds);
    lut_refresh_button();
}

// ---------------------------------------------------------------------------------------------------------------------
// Conversion
// ---------------------------------------------------------------------------------------------------------------------

// The converted photo, or nil when the original must be used: off, not a JPEG/HEIC (RAW, video), or a failure.
static NSData *convert_photo(NSData *data, NSString *what) {
    if (!log_active() || g_nested || data.length == 0) return nil;
    NSData *result = nil;
    @autoreleasepool {
        CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
        CFStringRef type = source ? CGImageSourceGetType(source) : NULL;
        if (lut_is_photo_type(type)) {
            LogInfo info = {false, 0, 0};
            // Precise lifetime: table.lut points into the object, and a flick meanwhile must not free it.
            __attribute__((objc_precise_lifetime)) IndigoLogTable *table = current_table();
            result = log_encode_photo(table.lut, table.look, source, kSteps[atomic_load(&g_step)], &info);
            if (result && old_lut_on()) {
                result = nil;  // LUT was switched on during the conversion; IndigoLUT.dylib converts this photo instead
                LOG("LOG: LUT was switched on meanwhile, so this photo was left to LUT");
            } else {
                note_result(result != nil, what, info);
            }
        } else {
            NSString *skipped = type ? [(__bridge NSString *)type componentsSeparatedByString:@"."].lastObject : @"unknown";
            dispatch_async(dispatch_get_main_queue(), ^{ g_skipped = skipped; });
            lut_refresh_button();
        }
        if (source) CFRelease(source);
    }
    return result;
}

static NSURL *temp_folder(void) {
    return [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"IndigoLUTLog"] isDirectory:YES];
}

// Same, for a photo handed over as a file. The name is kept because Photos shows it.
static NSURL *convert_file(NSURL *url, BOOL replaceOriginal) {
    const char *path = url.isFileURL ? url.fileSystemRepresentation : NULL;
    if (!log_active() || g_nested || !path || getxattr(path, kDoneMark, NULL, 0, 0, 0) >= 0) return nil;
    NSData *original = [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:nil];
    NSData *converted = convert_photo(original, url.lastPathComponent);
    if (!converted) return nil;

    NSURL *target = url;
    if (!replaceOriginal) {
        NSURL *folder = [temp_folder() URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
        [NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:nil];
        target = [folder URLByAppendingPathComponent:url.lastPathComponent];
    }
    if (![converted writeToURL:target options:NSDataWritingAtomic error:nil]) {
        note_result(NO, @"could not write the converted file", (LogInfo){false, 0, 0});
        return nil;
    }
    // If the save fails and the app retries with this file, the LUT must not be applied a second time.
    setxattr(target.fileSystemRepresentation, kDoneMark, "1", 1, 0, 0);
    return target;
}

// ---------------------------------------------------------------------------------------------------------------------
// Save-to-Photos hooks
// ---------------------------------------------------------------------------------------------------------------------

static BOOL is_photo(PHAssetResourceType type) {
    return type == PHAssetResourceTypePhoto || type == PHAssetResourceTypeAlternatePhoto ||
           type == PHAssetResourceTypeFullSizePhoto;
}

static void (*orig_addData)(id, SEL, PHAssetResourceType, NSData *, PHAssetResourceCreationOptions *);
static void hook_addData(id self, SEL _cmd, PHAssetResourceType type, NSData *data, PHAssetResourceCreationOptions *options) {
    NSData *converted = is_photo(type) ? convert_photo(data, @"photo data") : nil;
    BOOL wasNested = g_nested;
    g_nested = YES;
    orig_addData(self, _cmd, type, converted ?: data, options);
    g_nested = wasNested;
}

static void (*orig_addFile)(id, SEL, PHAssetResourceType, NSURL *, PHAssetResourceCreationOptions *);
static void hook_addFile(id self, SEL _cmd, PHAssetResourceType type, NSURL *url, PHAssetResourceCreationOptions *options) {
    // When Photos is told to move the file, the app expects it to be gone afterwards, so it is converted in place.
    NSURL *converted = is_photo(type) ? convert_file(url, options.shouldMoveFile) : nil;
    BOOL wasNested = g_nested;
    g_nested = YES;
    orig_addFile(self, _cmd, type, converted ?: url, options);
    g_nested = wasNested;
}

static id (*orig_fromFile)(id, SEL, NSURL *);
static id hook_fromFile(id self, SEL _cmd, NSURL *url) {
    NSURL *converted = convert_file(url, NO);
    BOOL wasNested = g_nested;
    g_nested = YES;
    id request = orig_fromFile(self, _cmd, converted ?: url);
    g_nested = wasNested;
    return request;
}

// A UIImage carries no gain map, so this path is always SDR: the HLG look is saved as the 709 look here.
static id (*orig_fromImage)(id, SEL, UIImage *);
static id hook_fromImage(id self, SEL _cmd, UIImage *image) {
    UIImage *converted = nil;
    if (image && log_active() && !g_nested) {
        CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
        LogInfo info = {false, 0, 0};
        __attribute__((objc_precise_lifetime)) IndigoLogTable *table = current_table();  // see convert_photo
        LogLook look = table.look == LogLookHLG ? LogLook709 : table.look;
        CGImageRef pixels = log_render(table.lut, look, image.CGImage, kSteps[atomic_load(&g_step)], true, false,
                                       &info.brightest);
        if (pixels) {
            converted = [UIImage imageWithCGImage:pixels scale:image.scale orientation:image.imageOrientation];
            CGImageRelease(pixels);
        }
        info.seconds = CFAbsoluteTimeGetCurrent() - start;
        if (converted && old_lut_on()) {
            converted = nil;  // LUT was switched on during the conversion; IndigoLUT.dylib converts this photo instead
            LOG("LOG: LUT was switched on meanwhile, so this photo was left to LUT");
        } else {
            note_result(converted != nil, @"UIImage", info);
        }
    }
    BOOL wasNested = g_nested;
    g_nested = YES;
    id request = orig_fromImage(self, _cmd, converted ?: image);
    g_nested = wasNested;
    return request;
}

// Does not change the save. It only tells "the app saved something this tweak did not convert" apart from "nothing was
// saved". Indigo 1.2.1 saves through this call.
static BOOL (*orig_performChangesAndWait)(id, SEL, dispatch_block_t, NSError **);
static BOOL hook_performChangesAndWait(id self, SEL _cmd, dispatch_block_t changes, NSError **error) {
    BOOL saved = orig_performChangesAndWait(self, _cmd, changes, error);
    if (saved && log_active()) {
        atomic_fetch_add(&g_library_changes, 1);
        lut_refresh_button();
    }
    return saved;
}

// ---------------------------------------------------------------------------------------------------------------------
// Button: tap = on/off. While on: long-press = next exposure step, flick up = next LUT. While off: long-press = add LUTs
// ---------------------------------------------------------------------------------------------------------------------

static NSString *lut_button_title(UIColor **color) {
    UIColor *orange = [UIColor colorWithRed:0.6 green:0.35 blue:0 alpha:1];
    if (g_flash) {
        *color = [UIColor colorWithRed:0 green:0.25 blue:0.6 alpha:1];
        return g_flash;
    }
    if (!atomic_load(&g_on)) {
        *color = UIColor.blackColor;
        return @"LOG OFF";
    }
    if (old_lut_on()) {
        *color = orange;
        return @"LOG: LUT on";
    }
    if (atomic_load(&g_error) || !current_table()) {
        *color = UIColor.redColor;
        return @"LOG ERR";
    }
    BOOL converted = atomic_load(&g_converted) > 0;
    if (!converted && (g_skipped || atomic_load(&g_library_changes))) {
        *color = orange;
        return [NSString stringWithFormat:@"LOG ? %@", g_skipped ?: @"save"];
    }
    *color = [UIColor colorWithRed:0 green:0.45 blue:0.2 alpha:1];
    NSString *exposure = kStepNames[atomic_load(&g_step)];
    // The button is 46 points wide: built-in looks have short names; a file's name only flashes when it is picked.
    IndigoLogTable *table = current_table();
    BOOL file = lut_list_is_cube(table.name);
    if (!converted) return [NSString stringWithFormat:@"LOG %@%@", file ? @"ON" : table.title, exposure];
    return [NSString stringWithFormat:@"%@ %@%@", file ? @"LOG" : table.title, atomic_load(&g_last_hdr) ? @"HDR" : @"SDR",
                                      exposure];
}

static void lut_button_tapped(void) {
    BOOL on = !atomic_load(&g_on);
    atomic_store(&g_on, on);
    atomic_store(&g_error, false);
    atomic_store(&g_library_changes, 0);
    g_skipped = nil;
    [NSUserDefaults.standardUserDefaults setBool:on forKey:LUT_KEY @"On"];
}

static void lut_long_press(UIView *view) {
    if (!atomic_load(&g_on)) {
        lut_pick_from(view);
    } else if (log_active()) {  // only when the change can be seen
        int step = (atomic_load(&g_step) + 1) % kStepCount;
        atomic_store(&g_step, step);
        [NSUserDefaults.standardUserDefaults setInteger:step forKey:LUT_KEY @"Exposure"];
        lut_refresh_button();
    }
}

static void log_button_setup(UIButton *button) { lut_choose_setup(button); }

__attribute__((constructor)) static void indigo_lut_log_init(void) {
    @autoreleasepool {
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        atomic_store(&g_on, [defaults boolForKey:LUT_KEY @"On"]);
        NSInteger step = [defaults integerForKey:LUT_KEY @"Exposure"];
        atomic_store(&g_step, step >= 0 && step < kStepCount ? (int)step : 0);
        [NSFileManager.defaultManager removeItemAtURL:temp_folder() error:nil];  // copies left by the last run

        Class creation = objc_getClass("PHAssetCreationRequest");
        Class changeMeta = object_getClass(objc_getClass("PHAssetChangeRequest"));
        LUT_HOOK(creation, @selector(addResourceWithType:data:options:), addData);
        LUT_HOOK(creation, @selector(addResourceWithType:fileURL:options:), addFile);
        LUT_HOOK(changeMeta, @selector(creationRequestForAssetFromImageAtFileURL:), fromFile);
        LUT_HOOK(changeMeta, @selector(creationRequestForAssetFromImage:), fromImage);
        LUT_HOOK(objc_getClass("PHPhotoLibrary"), @selector(performChangesAndWait:error:), performChangesAndWait);
        lut_install_button();
        // IndigoLUT.dylib posts this when its button changes, which changes what this button says.
        [NSNotificationCenter.defaultCenter addObserverForName:LUT_CHANGED_NOTE object:nil queue:nil
                                                    usingBlock:^(NSNotification *note) {
            (void)note;
            if (!old_lut_on()) atomic_store(&g_lut_off_at, CFAbsoluteTimeGetCurrent());
            lut_refresh_button();
        }];
        LOG("LOG save hooks installed, LOG is %@", atomic_load(&g_on) ? @"ON" : @"OFF");
    }
}
