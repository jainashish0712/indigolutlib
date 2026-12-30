// IndigoLUT.dylib: while the on-screen "LUT" button is on, photos are saved without HDR and with LUT.cube baked in.
//
// Indigo's JPEG is a finished SDR picture plus an HDR gain map. Re-saving only the SDR picture removes the HDR and
// keeps all of Indigo's processing. This happens where the app hands the photo to iOS Photos, so no Indigo internals
// are touched. If anything goes wrong, Photos gets the original.
//
// More LUTs for normal photos (not Apple Log ones) can be added on the phone: long-press LUT while it is off to pick
// .cube files in the Files picker. A fast flick up while LUT is on goes to the next one. Without added files the built-in
// LUT.cube is used.
#import <UIKit/UIKit.h>
static void lut_save_setup(UIButton *button);
static BOOL lut_save_flick_up(void);
#define LUT_BUTTON_CLASS IndigoLUTSaveButton
#define LUT_KEY @"IndigoLUTSave"
#define LUT_ROW 0
#define LUT_BUTTON_SETUP(button) lut_save_setup(button)
#define LUT_BUTTON_FLICK_UP() lut_save_flick_up()
#define LUT_TABLE_CLASS IndigoPhotoTable
#define LUT_LIST_FOLDER @"IndigoPhotoLUTs"
#define LUT_LIST_FOR_PHOTOS 1
#define LUT_PICK_CLASS IndigoLUTSavePicker
#define LUT_WORD @"LUT"
#define LUT_FILES_ONLY 1
#import "LUTShared.h"
#import "lut_list.h"
#import "lut_choose.h"
#import "lut_photo.h"
#import <Photos/Photos.h>
#import <sys/xattr.h>

static const char *const kDoneMark = "com.indigolut.done";  // file attribute: the LUT is already in this file

static atomic_bool g_on = false;
static atomic_bool g_error = false;
static atomic_int g_converted = 0;
static atomic_int g_library_changes = 0;  // times the app changed the photo library
static NSString *g_skipped;               // last file type left alone; main thread only
static _Thread_local BOOL g_nested = NO;  // one Photos call may be built on another; convert only once

// Read by IndigoLUTPreview.dylib, so the preview never shows a look that will not be saved.
__attribute__((visibility("default"))) bool IndigoLUTIsOn(void);
bool IndigoLUTIsOn(void) { return atomic_load(&g_on); }

static NSArray<IndigoPhotoTable *> *lut_built_ins(void) {
    static NSArray<IndigoPhotoTable *> *tables;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        IndigoPhotoTable *cube = [[IndigoPhotoTable alloc] initBuiltIn:lut_shared() look:LogLookSRGB];
        tables = cube ? @[cube] : @[];
    });
    return tables;
}

static void note_result(BOOL ok, NSString *what) {
    atomic_store(&g_error, !ok);
    if (ok) atomic_fetch_add(&g_converted, 1);
    LOG("%@: %@", ok ? @"Converted" : @"FAILED, original saved", what);
    lut_refresh_button();
}

// ---------------------------------------------------------------------------------------------------------------------
// Conversion
// ---------------------------------------------------------------------------------------------------------------------

// The converted photo, or nil when the original must be used: LUT off, not a JPEG/HEIC (RAW, video), or a failure.
static NSData *convert_photo(NSData *data, NSString *what) {
    if (!atomic_load(&g_on) || g_nested || data.length == 0) return nil;
    NSData *result = nil;
    @autoreleasepool {
        CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
        CFStringRef type = source ? CGImageSourceGetType(source) : NULL;
        if (lut_is_photo_type(type)) {
            // Precise lifetime: table.lut points into the object, and a flick meanwhile must not free it.
            __attribute__((objc_precise_lifetime)) IndigoPhotoTable *table = current_table();
            result = lut_encode_photo(table.lut, source);
            note_result(result != nil, what);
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
    return [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"IndigoLUT"] isDirectory:YES];
}

// Same, for a photo handed over as a file. The name is kept because Photos shows it.
static NSURL *convert_file(NSURL *url, BOOL replaceOriginal) {
    const char *path = url.isFileURL ? url.fileSystemRepresentation : NULL;
    if (!atomic_load(&g_on) || g_nested || !path || getxattr(path, kDoneMark, NULL, 0, 0, 0) >= 0) return nil;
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
        note_result(NO, @"could not write the converted file");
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

static id (*orig_fromImage)(id, SEL, UIImage *);
static id hook_fromImage(id self, SEL _cmd, UIImage *image) {
    UIImage *converted = nil;
    if (image && atomic_load(&g_on) && !g_nested) {
        __attribute__((objc_precise_lifetime)) IndigoPhotoTable *table = current_table();  // see convert_photo
        CGImageRef pixels = lut_create_image(table.lut, image.CGImage);
        if (pixels) {
            converted = [UIImage imageWithCGImage:pixels scale:image.scale orientation:image.imageOrientation];
            CGImageRelease(pixels);
        }
        note_result(converted != nil, @"UIImage");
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
    if (saved && atomic_load(&g_on)) {
        atomic_fetch_add(&g_library_changes, 1);
        lut_refresh_button();
    }
    return saved;
}

// ---------------------------------------------------------------------------------------------------------------------
// Button: tap = on/off. While on: flick up = next LUT. While off: long-press = add LUTs
// ---------------------------------------------------------------------------------------------------------------------

static void lut_long_press(UIView *view) {
    if (!atomic_load(&g_on)) lut_pick_from(view);
}

static void lut_save_setup(UIButton *button) { lut_choose_setup(button); }

static BOOL lut_save_flick_up(void) { return atomic_load(&g_on) && lut_choose_next(); }  // off: the flick moves the button

static NSString *lut_button_title(UIColor **color) {
    if (g_flash) {
        *color = [UIColor colorWithRed:0 green:0.25 blue:0.6 alpha:1];
        return g_flash;
    }
    if (!atomic_load(&g_on)) {
        *color = UIColor.blackColor;
        return @"LUT OFF";
    }
    if (atomic_load(&g_error) || !current_table()) {
        *color = UIColor.redColor;
        return @"LUT ERR";
    }
    int count = atomic_load(&g_converted);
    if (!count && (g_skipped || atomic_load(&g_library_changes))) {
        *color = [UIColor colorWithRed:0.6 green:0.35 blue:0 alpha:1];
        return [NSString stringWithFormat:@"LUT ? %@", g_skipped ?: @"save"];
    }
    *color = [UIColor colorWithRed:0 green:0.45 blue:0.2 alpha:1];
    // "LUT 3" is the third added file in name order; "LUT ON" is the built-in LUT.cube.
    NSUInteger at = [lut_list_names(lut_list_folder()) indexOfObject:current_table().name];
    return at == NSNotFound ? @"LUT ON" : [NSString stringWithFormat:@"LUT %lu", (unsigned long)at + 1];
}

static void lut_button_tapped(void) {
    BOOL on = !atomic_load(&g_on);
    atomic_store(&g_on, on);
    atomic_store(&g_error, false);
    atomic_store(&g_library_changes, 0);
    g_skipped = nil;
    [NSUserDefaults.standardUserDefaults setBool:on forKey:LUT_KEY @"On"];
    [NSNotificationCenter.defaultCenter postNotificationName:LUT_CHANGED_NOTE object:nil];
}

__attribute__((constructor)) static void indigo_lut_init(void) {
    @autoreleasepool {
        atomic_store(&g_on, [NSUserDefaults.standardUserDefaults boolForKey:LUT_KEY @"On"]);
        [NSFileManager.defaultManager removeItemAtURL:temp_folder() error:nil];  // copies left by the last run

        Class creation = objc_getClass("PHAssetCreationRequest");
        Class changeMeta = object_getClass(objc_getClass("PHAssetChangeRequest"));
        LUT_HOOK(creation, @selector(addResourceWithType:data:options:), addData);
        LUT_HOOK(creation, @selector(addResourceWithType:fileURL:options:), addFile);
        LUT_HOOK(changeMeta, @selector(creationRequestForAssetFromImageAtFileURL:), fromFile);
        LUT_HOOK(changeMeta, @selector(creationRequestForAssetFromImage:), fromImage);
        LUT_HOOK(objc_getClass("PHPhotoLibrary"), @selector(performChangesAndWait:error:), performChangesAndWait);
        lut_install_button();
        LOG("Save hooks installed, LUT is %@", atomic_load(&g_on) ? @"ON" : @"OFF");
    }
}
