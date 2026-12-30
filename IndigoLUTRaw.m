// IndigoLUTRaw.dylib: while the on-screen "RAW" button is on, every DNG that Indigo saves is also made into a new photo:
// Apple's RAW reader -> linear Rec.2020 -> Apple Log -> the original LUT. That JPEG is added to the photo library beside
// Indigo's own files, which are never changed; if anything goes wrong, only the extra JPEG is missing. Indigo must be
// saving DNG (its default is JPEG + DNG). The brightness is matched to Indigo's own JPEG of the same shot, so keep LUT
// and LOG off while using RAW: they change that JPEG.
//
// The button works like LOG: flick up while on for the next look or LUT, long-press while on for exposure, long-press
// while off to add Apple Log .cube files (the same folder as LOG, Documents/IndigoLUTs/).
#import <UIKit/UIKit.h>
static void raw_button_setup(UIButton *button);
static BOOL raw_flick_up(void);
#define LUT_BUTTON_CLASS IndigoLUTRawButton
#define LUT_KEY @"IndigoLUTRaw"
#define LUT_ROW 3
#define LUT_BUTTON_SETUP(button) raw_button_setup(button)
#define LUT_BUTTON_FLICK_UP() raw_flick_up()
#define LUT_TABLE_CLASS IndigoRawTable
#define LUT_LIST_FOLDER @"IndigoLUTs"
#define LUT_PICK_CLASS IndigoLUTRawPicker
#define LUT_WORD @"RAW"
#define LUT_FILES_ONLY 0
#import "LUTShared.h"
#import "lut_list.h"
#import "lut_choose.h"
#import "lut_raw.h"
#import "lut_photo.h"  // lut_is_photo_type
#import <Photos/Photos.h>
#import <sys/xattr.h>

// Shared with the other dylibs: a file that carries it is never converted again, so LUT and LOG leave the RAW photo alone.
static const char *const kDoneMark = "com.indigolut.done";

static const float kSteps[] = {0, 0.5f, 1, -1, -0.5f};  // exposure, in stops, in long-press order
static NSString *const kStepNames[] = {@"", @" +½", @" +1", @" −1", @" −½"};
enum { kStepCount = 5 };

static atomic_bool g_on = false;
static atomic_bool g_error = false;
static atomic_bool g_saw_dng = false;  // during the current save
static atomic_bool g_no_dng = false;   // the last save had none
static atomic_int g_step = 0;
static atomic_int g_waiting = 0;  // DNGs not finished yet
static atomic_int g_made = 0;
static atomic_uint g_backgrounded = 0;    // times the app has left the screen
static _Thread_local BOOL g_nested = NO;  // one Photos call may be built on another; take each DNG once

static NSURL *temp_folder(void) {
    return [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"IndigoLUTRaw"] isDirectory:YES];
}

// ---------------------------------------------------------------------------------------------------------------------
// Which LUT: the built-in one in each look, or one the user added (see lut_list.h)
// ---------------------------------------------------------------------------------------------------------------------

// Indigo's own photo last seen in a save, for the brightness of the RAW photo.
static NSData *g_reference;
static CFAbsoluteTime g_reference_time;
static NSString *const kReferenceLock = @"IndigoLUTRawReference";

static void remember_reference(NSData *photo) {
    @synchronized (kReferenceLock) {
        g_reference = photo;
        g_reference_time = CFAbsoluteTimeGetCurrent();
    }
}

static NSData *recent_reference(void) {
    @synchronized (kReferenceLock) {
        return CFAbsoluteTimeGetCurrent() - g_reference_time < 10 ? g_reference : nil;
    }
}

static NSArray<IndigoRawTable *> *lut_built_ins(void) {
    static NSArray<IndigoRawTable *> *tables;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ tables = lut_list_built_ins(lut_shared()); });
    return tables;
}

static BOOL raw_flick_up(void) { return atomic_load(&g_on) && lut_choose_next(); }  // off: the flick moves the button

// ---------------------------------------------------------------------------------------------------------------------
// DNG -> new photo, one at a time, after Indigo's save
// ---------------------------------------------------------------------------------------------------------------------

// iOS refuses GPU work from an app in the background, and Apple's RAW reader uses the GPU.
static void wait_until_on_screen(void) {
    for (;;) {
        __block BOOL away = NO;
        dispatch_sync(dispatch_get_main_queue(), ^{
            away = UIApplication.sharedApplication.applicationState == UIApplicationStateBackground;
        });
        if (!away) return;
        [NSThread sleepForTimeInterval:0.5];
    }
}

static BOOL add_to_library(NSURL *file) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block BOOL saved = NO;
    // The asynchronous call on purpose: LUT and LOG watch performChangesAndWait to count Indigo's saves.
    [PHPhotoLibrary.sharedPhotoLibrary performChanges:^{
        PHAssetResourceCreationOptions *options = [PHAssetResourceCreationOptions new];
        options.shouldMoveFile = YES;
        options.originalFilename = file.lastPathComponent;
        [[PHAssetCreationRequest creationRequestForAsset] addResourceWithType:PHAssetResourceTypePhoto fileURL:file
                                                                      options:options];
    } completionHandler:^(BOOL success, NSError *error) {
        saved = success;
        if (!success) LOG("RAW: Photos refused the new photo: %@", error);
        dispatch_semaphore_signal(done);
    }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    return saved;
}

static BOOL make_photo(NSURL *dng, NSData *reference) {
    @autoreleasepool {
        NSData *data = [NSData dataWithContentsOfURL:dng options:NSDataReadingMappedIfSafe error:nil];
        // Precise lifetime: table.lut points into the object, and a flick meanwhile must not free it.
        __attribute__((objc_precise_lifetime)) IndigoRawTable *table = current_table();
        NSData *jpeg = nil;
        LogInfo info = {false, 0, 0};
        unsigned before;
        do {  // made again if the app left the screen meanwhile: the picture could be black
            wait_until_on_screen();
            before = atomic_load(&g_backgrounded);
            jpeg = raw_encode_photo(table.lut, table.look, data, reference, kSteps[atomic_load(&g_step)], &info);
        } while (before != atomic_load(&g_backgrounded));
        NSString *name = [dng.lastPathComponent.stringByDeletingPathExtension stringByAppendingString:@"_RAW.jpg"];
        NSURL *file = [dng.URLByDeletingLastPathComponent URLByAppendingPathComponent:name];
        BOOL ok = jpeg && [jpeg writeToURL:file options:NSDataWritingAtomic error:nil];
        if (ok) {
            setxattr(file.fileSystemRepresentation, kDoneMark, "1", 1, 0, 0);
            ok = add_to_library(file);
        }
        LOG("RAW %@: %@ (brightest %.2fx white, %.2f s)", ok ? @"made" : @"FAILED", file.lastPathComponent, info.brightest,
            info.seconds);
        return ok;
    }
}

// `write` puts the DNG at the URL it is given, before Indigo's file can be moved away. The rest happens later.
static void take_dng(NSString *name, BOOL (^write)(NSURL *copy)) {
    NSURL *folder = [temp_folder() URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:nil];
    NSURL *copy = [folder URLByAppendingPathComponent:name];
    atomic_store(&g_saw_dng, true);
    atomic_store(&g_no_dng, false);
    if (!write(copy)) {
        atomic_store(&g_error, true);
        lut_refresh_button();
        return;
    }
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.indigolut.raw",
                                      dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    });
    atomic_fetch_add(&g_waiting, 1);
    lut_refresh_button();
    // A second's wait: Indigo's JPEG may be added to the same save just after its DNG.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSData *reference = recent_reference();
        dispatch_async(queue, ^{
            BOOL ok = make_photo(copy, reference);
            atomic_store(&g_error, !ok);
            if (ok) atomic_fetch_add(&g_made, 1);
            [NSFileManager.defaultManager removeItemAtURL:folder error:nil];
            atomic_fetch_sub(&g_waiting, 1);
            lut_refresh_button();
        });
    });
}

static BOOL is_dng(CGImageSourceRef source) {
    CFStringRef type = source ? CGImageSourceGetType(source) : NULL;
    return type && CFStringCompare(type, CFSTR("com.adobe.raw-image"), 0) == kCFCompareEqualTo;
}

static BOOL wanted(PHAssetResourceType type) {
    return atomic_load(&g_on) && !g_nested &&
           (type == PHAssetResourceTypePhoto || type == PHAssetResourceTypeAlternatePhoto);
}

static void take_file(NSURL *url) {
    if (!url.isFileURL) return;
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (is_dng(source)) {
        NSString *name = url.lastPathComponent;
        take_dng(name, ^BOOL(NSURL *copy) {
            return [NSFileManager.defaultManager copyItemAtURL:url toURL:copy error:nil];  // a clone: no time, no space
        });
    } else if (source && lut_is_photo_type(CGImageSourceGetType(source)) &&
               getxattr(url.fileSystemRepresentation, kDoneMark, NULL, 0, 0, 0) < 0) {  // not one LUT or LOG changed
        remember_reference([NSData dataWithContentsOfURL:url options:0 error:nil]);
    }
    if (source) CFRelease(source);
}

static void take_data(NSData *data) {
    CGImageSourceRef source = data.length ? CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL) : NULL;
    if (is_dng(source)) {
        take_dng(@"Indigo.dng", ^BOOL(NSURL *copy) { return [data writeToURL:copy options:NSDataWritingAtomic error:nil]; });
    } else if (source && lut_is_photo_type(CGImageSourceGetType(source))) {
        remember_reference(data);
    }
    if (source) CFRelease(source);
}

// ---------------------------------------------------------------------------------------------------------------------
// Save-to-Photos hooks. They only look; Indigo's save goes through unchanged.
// ---------------------------------------------------------------------------------------------------------------------

static void (*orig_addData)(id, SEL, PHAssetResourceType, NSData *, PHAssetResourceCreationOptions *);
static void hook_addData(id self, SEL _cmd, PHAssetResourceType type, NSData *data, PHAssetResourceCreationOptions *options) {
    if (wanted(type)) take_data(data);
    BOOL wasNested = g_nested;
    g_nested = YES;
    orig_addData(self, _cmd, type, data, options);
    g_nested = wasNested;
}

static void (*orig_addFile)(id, SEL, PHAssetResourceType, NSURL *, PHAssetResourceCreationOptions *);
static void hook_addFile(id self, SEL _cmd, PHAssetResourceType type, NSURL *url, PHAssetResourceCreationOptions *options) {
    if (wanted(type)) take_file(url);
    BOOL wasNested = g_nested;
    g_nested = YES;
    orig_addFile(self, _cmd, type, url, options);
    g_nested = wasNested;
}

// So that a save without a DNG shows on the button instead of nothing happening.
static BOOL (*orig_performChangesAndWait)(id, SEL, dispatch_block_t, NSError **);
static BOOL hook_performChangesAndWait(id self, SEL _cmd, dispatch_block_t changes, NSError **error) {
    atomic_store(&g_saw_dng, false);
    BOOL saved = orig_performChangesAndWait(self, _cmd, changes, error);
    if (saved && atomic_load(&g_on) && !atomic_load(&g_saw_dng)) {
        atomic_store(&g_no_dng, true);
        lut_refresh_button();
    }
    return saved;
}

// ---------------------------------------------------------------------------------------------------------------------
// Button: tap = on/off. While on: long-press = next exposure step, flick up = next LUT. While off: long-press = add LUTs
// ---------------------------------------------------------------------------------------------------------------------

static NSString *lut_button_title(UIColor **color) {
    if (g_flash) {
        *color = [UIColor colorWithRed:0 green:0.25 blue:0.6 alpha:1];
        return g_flash;
    }
    if (!atomic_load(&g_on)) {
        *color = UIColor.blackColor;
        return @"RAW OFF";
    }
    if (atomic_load(&g_waiting) > 0) {
        *color = [UIColor colorWithRed:0 green:0.25 blue:0.6 alpha:1];
        return @"RAW busy";
    }
    if (atomic_load(&g_error) || !current_table()) {
        *color = UIColor.redColor;
        return @"RAW ERR";
    }
    if (atomic_load(&g_no_dng)) {
        *color = [UIColor colorWithRed:0.6 green:0.35 blue:0 alpha:1];
        return @"RAW no DNG";
    }
    *color = [UIColor colorWithRed:0 green:0.45 blue:0.2 alpha:1];
    // "RAW 709"; a tick once a RAW photo has been saved. A file's name only flashes when it is picked.
    IndigoRawTable *table = current_table();
    return [NSString stringWithFormat:@"RAW %@%@%@", lut_list_is_cube(table.name) ? @"LUT" : table.title,
                                      kStepNames[atomic_load(&g_step)], atomic_load(&g_made) ? @" ✓" : @""];
}

static void lut_button_tapped(void) {
    BOOL on = !atomic_load(&g_on);
    atomic_store(&g_on, on);
    atomic_store(&g_error, false);
    atomic_store(&g_no_dng, false);
    [NSUserDefaults.standardUserDefaults setBool:on forKey:LUT_KEY @"On"];
}

static void lut_long_press(UIView *view) {
    if (!atomic_load(&g_on)) {
        lut_pick_from(view);
    } else {
        int step = (atomic_load(&g_step) + 1) % kStepCount;
        atomic_store(&g_step, step);
        [NSUserDefaults.standardUserDefaults setInteger:step forKey:LUT_KEY @"Exposure"];
        lut_refresh_button();
    }
}

static void raw_button_setup(UIButton *button) { lut_choose_setup(button); }

__attribute__((constructor)) static void indigo_lut_raw_init(void) {
    @autoreleasepool {
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        atomic_store(&g_on, [defaults boolForKey:LUT_KEY @"On"]);
        NSInteger step = [defaults integerForKey:LUT_KEY @"Exposure"];
        atomic_store(&g_step, step >= 0 && step < kStepCount ? (int)step : 0);
        [NSFileManager.defaultManager removeItemAtURL:temp_folder() error:nil];  // copies left by the last run

        Class creation = objc_getClass("PHAssetCreationRequest");
        LUT_HOOK(creation, @selector(addResourceWithType:data:options:), addData);
        LUT_HOOK(creation, @selector(addResourceWithType:fileURL:options:), addFile);
        LUT_HOOK(objc_getClass("PHPhotoLibrary"), @selector(performChangesAndWait:error:), performChangesAndWait);
        lut_install_button();
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil
                                                         queue:nil usingBlock:^(NSNotification *note) {
            (void)note;
            atomic_fetch_add(&g_backgrounded, 1);
        }];
        LOG("RAW save hooks installed, RAW is %@", atomic_load(&g_on) ? @"ON" : @"OFF");
    }
}
