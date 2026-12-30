// Choosing between LUTs, shared by the LUT, LOG and RAW buttons: the chosen one is remembered, a fast flick up goes to the
// next, and the Files picker adds .cube files. Import after LUTShared.h and lut_list.h. The including file defines
// LUT_PICK_CLASS (two dylibs must not share a class name), LUT_WORD (the button's name), LUT_FILES_ONLY (1: once files
// are added, only those are used and flicked through) and the two functions declared here.
#pragma once
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

static NSArray<LUT_TABLE_CLASS *> *lut_built_ins(void);  // the first is the default
static void lut_long_press(UIView *view);

static NSString *const kTableKey = LUT_KEY @"Table";  // name of the chosen LUT
static LUT_TABLE_CLASS *g_table;                      // guarded by @synchronized(kTableKey)

// The LUT called `name`: a built-in one, else a file in the folder. nil if neither loads.
static LUT_TABLE_CLASS *table_named(NSString *name, NSURL *folder) {
    for (LUT_TABLE_CLASS *table in lut_built_ins()) {
        if ([table.name isEqualToString:name]) return table;
    }
    return lut_list_load(folder, name);
}

// The LUT photos are converted with. Loaded on first use, after the app has started, so the Documents folder is the
// app's own (also inside LiveContainer). A chosen file that has gone or broken falls back to the default.
static LUT_TABLE_CLASS *current_table(void) {
    @synchronized (kTableKey) {
        if (!g_table) {
            NSString *name = [NSUserDefaults.standardUserDefaults stringForKey:kTableKey];
            g_table = name ? table_named(name, lut_list_folder()) : nil;
            if (!g_table && LUT_FILES_ONLY) g_table = lut_list_chosen(lut_list_folder(), nil);
            if (!g_table) g_table = lut_built_ins().firstObject;
        }
        return g_table;
    }
}

static void select_table(LUT_TABLE_CLASS *table) {
    @synchronized (kTableKey) {
        g_table = table;
    }
    [NSUserDefaults.standardUserDefaults setObject:table.name forKey:kTableKey];
    [NSNotificationCenter.defaultCenter postNotificationName:LUT_PICKED_NOTE object:nil];  // the preview follows
}

// What the button shows for 2 s after a switch: the file name without .cube, or a built-in's name.
static NSString *table_label(LUT_TABLE_CLASS *table) {
    return lut_list_is_cube(table.name) ? table.title : table.name;
}

// Shown on the button for 2 s instead of its state: the LUT just chosen, or what went wrong.
static NSString *g_flash;  // main thread only
static unsigned g_flash_id;

static void flash(NSString *text) {
    dispatch_async(dispatch_get_main_queue(), ^{
        g_flash = text;
        unsigned mine = ++g_flash_id;
        lut_refresh_button();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if (g_flash_id != mine) return;  // a newer message is showing
            g_flash = nil;
            lut_refresh_button();
        });
    });
}

// The next LUT, wrapping round. The folder is read again, so new files count at once. Files that do not load are
// skipped. Always YES: the flick was used.
static BOOL lut_choose_next(void) {
    NSURL *folder = lut_list_folder();
    NSArray<NSString *> *files = lut_list_names(folder);
    NSMutableArray<NSString *> *order = [NSMutableArray array];
    if (!LUT_FILES_ONLY || !files.count) {
        for (LUT_TABLE_CLASS *table in lut_built_ins()) [order addObject:table.name];
    }
    [order addObjectsFromArray:files];
    NSUInteger at = [order indexOfObject:current_table().name ?: @""];
    if (at == NSNotFound) at = order.count ? order.count - 1 : 0;  // so that the next one is the first
    for (NSUInteger step = 1; step <= order.count; step++) {
        LUT_TABLE_CLASS *table = table_named(order[(at + step) % order.count], folder);
        if (table) {
            select_table(table);
            LOG("%@: %@", LUT_WORD, table_label(table));
            flash(table_label(table));
            return YES;
        }
    }
    flash(LUT_WORD @" bad LUT");
    return YES;
}

@interface LUT_PICK_CLASS : NSObject <UIDocumentPickerDelegate>
@end

static LUT_PICK_CLASS *lut_picker_target(void) {
    static LUT_PICK_CLASS *target;  // a gesture recogniser and the picker do not keep this alive
    static dispatch_once_t once;
    dispatch_once(&once, ^{ target = [LUT_PICK_CLASS new]; });
    return target;
}

// iOS's own Files picker. It hands the app copies of the chosen files, so the app needs no file-access setting.
static void lut_pick_from(UIView *view) {
    UIViewController *top = view.window.rootViewController;
    while (top.presentedViewController) top = top.presentedViewController;
    if (!top) return;
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeData] asCopy:YES];
    picker.allowsMultipleSelection = YES;
    picker.delegate = lut_picker_target();
    [top presentViewController:picker animated:YES completion:nil];
}

@implementation LUT_PICK_CLASS
- (void)pressed:(UILongPressGestureRecognizer *)press {
    if (press.state == UIGestureRecognizerStateBegan) lut_long_press(press.view);
}

// Usable .cube files are copied into the folder and the first by name becomes the one in use; the rest are left out.
- (void)documentPicker:(UIDocumentPickerViewController *)picker didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)picker;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{  // big files take a moment to read
        NSURL *folder = lut_list_folder();
        LUT_TABLE_CLASS *first = nil;
        NSUInteger added = 0, bad = 0;
        for (NSURL *url in urls) {
            LUT_TABLE_CLASS *table = lut_list_import(url, folder);
            LOG("%@ import %@: %@", LUT_WORD, url.lastPathComponent, table ? @"added" : @"NOT usable here, left out");
            if (!table) {
                bad++;
                continue;
            }
            added++;
            if (!first || [table.name localizedStandardCompare:first.name] == NSOrderedAscending) first = table;
        }
        if (first) select_table(first);
        if (!first) flash(LUT_WORD @" bad LUT");
        else if (bad) flash([NSString stringWithFormat:@"%lu added, %lu bad", (unsigned long)added, (unsigned long)bad]);
        else flash(added > 1 ? [NSString stringWithFormat:@"%lu added", (unsigned long)added] : table_label(first));
    });
}
@end

static void lut_choose_setup(UIButton *button) {
    [button addGestureRecognizer:[[UILongPressGestureRecognizer alloc] initWithTarget:lut_picker_target()
                                                                              action:@selector(pressed:)]];
}
