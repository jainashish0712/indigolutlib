// The LUTs a button can switch between: built-in ones, then every .cube in a folder under Documents, which the user fills
// from the phone (the Files picker, or the Files app if it shows the folder). LOG's folder is IndigoLUTs (Apple Log LUTs,
// plus the built-in looks of lut_log.h); the LUT button's is IndigoPhotoLUTs (LUTs for normal photos). Each dylib that is
// not LOG names its own class, folder and LUT_LIST_FOR_PHOTOS before importing. Foundation only, so test_log_photo.m
// checks it on a Mac.
#pragma once
#import <Foundation/Foundation.h>
#import "lut_log.h"

#ifndef LUT_TABLE_CLASS
#define LUT_TABLE_CLASS IndigoLogTable
#define LUT_LIST_FOLDER @"IndigoLUTs"
#endif

// shortcut: a 65-point .cube is about 8 MB of text; the cap only stops a wrong pick (a video) from filling memory.
enum { kLutListMaxBytes = 64 << 20 };

// One usable LUT and how its output is shown. Never changes after it is made, so a photo being converted keeps what it
// started with.
@interface LUT_TABLE_CLASS : NSObject
@property (readonly, copy) NSString *name;   // file name in the folder, or "Log <look>" for the built-in LUT
@property (readonly, copy) NSString *title;  // short, for the button
@property (readonly) const Lut3D *lut;
@property (readonly) LogLook look;           // imported files: their output is read as sRGB
@end

@implementation LUT_TABLE_CLASS {
    Lut3D _owned;
}
- (instancetype)initBuiltIn:(const Lut3D *)lut look:(LogLook)look {
    static NSString *const titles[kLogLookCount] = {@"709", @"sRGB", @"2.4", @"P3", @"2020", @"HLG"};
    if (!lut || !(self = [super init])) return nil;
    _lut = lut;  // lives as long as the dylib
    _look = look;
    _title = [titles[look] copy];
    _name = [[NSString stringWithFormat:@"Log %@", _title] copy];
    return self;
}
- (instancetype)initWithName:(NSString *)name data:(NSData *)data {
    if (data.length == 0 || data.length > kLutListMaxBytes || !(self = [super init])) return nil;
#ifndef LUT_LIST_FOR_PHOTOS
    // A LUT made for normal photos says so in a comment. Fed Apple Log it would look wrong, so LOG leaves it out.
    if (memmem(data.bytes, MIN(data.length, 256u), "# photo LUT", 11)) return nil;
#endif
    if (!lut_parse((const char *)data.bytes, data.length, &_owned)) return nil;
    _name = [name copy];
    _title = [name.stringByDeletingPathExtension copy];
    _look = LogLookSRGB;
    _lut = &_owned;
    return self;
}
- (void)dealloc {
    lut_free(&_owned);
}
@end

// The built-in LUT in every look, in flick order; the first is the default. HDR saving needs iOS 18.
static inline NSArray<LUT_TABLE_CLASS *> *lut_list_built_ins(const Lut3D *lut) {
    NSMutableArray<LUT_TABLE_CLASS *> *tables = [NSMutableArray array];
    for (int look = 0; lut && look < kLogLookCount; look++) {
        if (look == LogLookHLG) {
            if (@available(iOS 18.0, macOS 15.0, *)) {
            } else {
                continue;
            }
        }
        [tables addObject:[[LUT_TABLE_CLASS alloc] initBuiltIn:lut look:(LogLook)look]];
    }
    return tables;
}

static inline BOOL lut_list_is_cube(NSString *fileName) {
    return [fileName.pathExtension.lowercaseString isEqualToString:@"cube"] && ![fileName hasPrefix:@"."];
}

// The folder under Documents, created if missing so it can be found in the Files app.
static inline NSURL *lut_list_folder(void) {
    NSURL *documents = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *folder = [documents URLByAppendingPathComponent:LUT_LIST_FOLDER isDirectory:YES];
    if (folder) [NSFileManager.defaultManager createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:nil];
    return folder;
}

// File names of the .cube files in `folder`, in Files-app order. Read again every time, so new files show up at once.
static inline NSArray<NSString *> *lut_list_names(NSURL *folder) {
    NSArray<NSURL *> *items = folder ? [NSFileManager.defaultManager contentsOfDirectoryAtURL:folder
                                                                   includingPropertiesForKeys:nil
                                                                                      options:NSDirectoryEnumerationSkipsHiddenFiles
                                                                                        error:nil] : nil;
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSURL *item in items) {
        if (lut_list_is_cube(item.lastPathComponent)) [names addObject:item.lastPathComponent];
    }
    return [names sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
}

// nil if the file is missing or is not a usable 3D LUT.
static inline LUT_TABLE_CLASS *lut_list_load(NSURL *folder, NSString *name) {
    if (!folder || !lut_list_is_cube(name)) return nil;
    NSData *data = [NSData dataWithContentsOfURL:[folder URLByAppendingPathComponent:name] options:NSDataReadingMappedIfSafe
                                           error:nil];
    return [[LUT_TABLE_CLASS alloc] initWithName:name data:data];
}

// The added file to use: the saved one, else the first usable one. nil if there is none.
static inline LUT_TABLE_CLASS *lut_list_chosen(NSURL *folder, NSString *saved) {
    LUT_TABLE_CLASS *table = saved ? lut_list_load(folder, saved) : nil;
    for (NSString *name in lut_list_names(folder)) {
        if (table) break;
        table = lut_list_load(folder, name);
    }
    return table;
}

// Copies a picked file into `folder` (replacing one of the same name) only if it is a usable .cube.
// Returns the LUT, or nil if the file was left out.
static inline LUT_TABLE_CLASS *lut_list_import(NSURL *source, NSURL *folder) {
    NSString *name = source.lastPathComponent;
    if (!folder || !lut_list_is_cube(name)) return nil;
    BOOL scoped = [source startAccessingSecurityScopedResource];  // needed only when the picker did not make a copy
    NSData *data = [NSData dataWithContentsOfURL:source options:0 error:nil];
    if (scoped) [source stopAccessingSecurityScopedResource];
    LUT_TABLE_CLASS *table = [[LUT_TABLE_CLASS alloc] initWithName:name data:data];
    if (!table) return nil;
    return [data writeToURL:[folder URLByAppendingPathComponent:name] options:NSDataWritingAtomic error:nil] ? table : nil;
}
