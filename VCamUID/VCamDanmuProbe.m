// VCamDanmuProbe.m -- read-only probe: learn how Douyin 30.3.0 delivers live-room
// chat (弹幕) inside the app process, so the assistant can hook it later.
//
// Loads inside the official Douyin app (filter com.ss.iphone.ugc.Aweme). No
// behaviour changes: it only (1) dumps class names that look like chat/live
// message classes as they load, (2) logs live/chat-ish notification names, and
// (3) logs text set on UILabel / YYLabel so we can see the comment strings.
// Everything is capped and de-duplicated; output goes to WamBamVCam/danmu.log.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <stdarg.h>
#include <stdlib.h>
#include <unistd.h>
#import "../Shared/VCamPaths.h"

static NSString        *gDmLogPath = nil;
static NSLock          *gDmLock = nil;
static NSMutableArray  *gDmRecentText = nil;
static NSMutableArray  *gDmRecentNotif = nil;
static NSMutableSet    *gDmSeenClasses = nil;
static int              gDmTextLines = 0;
static int              gDmNotifLines = 0;
static int              gDmClassLines = 0;

static void dm_log(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *body = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *line = [NSString stringWithFormat:@"%.1f %@\n", CFAbsoluteTimeGetCurrent(), body];
    NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (!d || !gDmLogPath) return;
    [gDmLock lock];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:gDmLogPath]) {
        [fm createFileAtPath:gDmLogPath contents:d attributes:@{ NSFilePosixPermissions: @(0644) }];
    } else {
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:gDmLogPath];
        if (fh) { @try { [fh seekToEndOfFile]; [fh writeData:d]; [fh closeFile]; } @catch (...) {} }
    }
    [gDmLock unlock];
}

// ---- text heuristic ------------------------------------------------------
static BOOL dm_looks_like_chat(NSString *s) {
    if (![s isKindOfClass:NSString.class]) return NO;
    NSUInteger n = s.length;
    if (n < 2 || n > 60) return NO;
    if ([s containsString:@"http"] || [s containsString:@"www."]) return NO;
    int cjk = 0;
    for (NSUInteger i = 0; i < n; i++) {
        unichar c = [s characterAtIndex:i];
        if (c >= 0x4E00 && c <= 0x9FFF) cjk++;
    }
    return cjk >= 2;
}

static void dm_note_text(NSString *text, const char *src) {
    if (gDmTextLines >= 600) return;
    if (!dm_looks_like_chat(text)) return;
    [gDmLock lock];
    if ([gDmRecentText containsObject:text]) { [gDmLock unlock]; return; }
    [gDmRecentText addObject:text];
    if (gDmRecentText.count > 80) [gDmRecentText removeObjectAtIndex:0];
    gDmTextLines++;
    [gDmLock unlock];
    dm_log(@"[%@] %@", [NSString stringWithUTF8String:src], text);
}

static BOOL dm_notif_interesting(NSString *n) {
    return [n rangeOfString:@"Live" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [n rangeOfString:@"comment" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [n rangeOfString:@"chat" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [n rangeOfString:@"message" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [n rangeOfString:@"barrage" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [n rangeOfString:@"room" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [n rangeOfString:@"danmu" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

static void dm_note_notif(NSString *name) {
    if (gDmNotifLines >= 200) return;
    [gDmLock lock];
    if ([gDmRecentNotif containsObject:name]) { [gDmLock unlock]; return; }
    [gDmRecentNotif addObject:name];
    if (gDmRecentNotif.count > 80) [gDmRecentNotif removeObjectAtIndex:0];
    gDmNotifLines++;
    [gDmLock unlock];
    dm_log(@"notif: %@", name);
}

// ---- class dump ----------------------------------------------------------
static void dm_dump_classes(const char *tag) {
    int cap = 65536;
    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)cap);
    if (!classes) return;
    int count = objc_getClassList(classes, cap);
    int matched = 0, added = 0;
    NSArray<NSString *> *keys = @[ @"comment", @"barrage", @"danmu", @"livemessage",
                                   @"liveinteract", @"roommessage", @"chatmessage",
                                   @"immessage", @"webcast", @"liveroom", @"livechat" ];
    for (int i = 0; i < count; i++) {
        Class c = classes[i];
        if (!c) continue;
        @try {
            const char *nm = class_getName(c);
            if (!nm) continue;
            NSString *name = [NSString stringWithUTF8String:nm];
            if (!name.length) continue;
            BOOL hit = NO;
            for (NSString *k in keys) {
                if ([name rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound) { hit = YES; break; }
            }
            if (!hit) continue;
            matched++;
            if ([gDmSeenClasses containsObject:name]) continue;
            [gDmSeenClasses addObject:name];
            added++;
            if (gDmClassLines < 1500) { dm_log(@"class: %@", name); gDmClassLines++; }
        } @catch (...) {}
        if ((i & 8191) == 0) [NSThread sleepForTimeInterval:0];   // yield
    }
    free(classes);
    dm_log(@"== class dump %s total=%d matched=%d new=%d ==", tag, count, matched, added);
}

// ---- hook helpers --------------------------------------------------------
static BOOL dm_has_own_method(Class cls, SEL sel) {
    if (!cls) return NO;
    unsigned int n = 0;
    Method *list = class_copyMethodList(cls, &n);
    BOOL found = NO;
    for (unsigned int i = 0; i < n; i++) {
        if (method_getName(list[i]) == sel) { found = YES; break; }
    }
    if (list) free(list);
    return found;
}

static void dm_hook(Class cls, const char *selName, IMP repl, IMP *origOut) {
    if (!cls) return;
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    const char *t = method_getTypeEncoding(m);
    (void)t;
    IMP prev = method_setImplementation(m, repl);
    if (origOut) *origOut = prev;
}

// UILabel
static void (*orig_ui_setText)(id, SEL, NSString *) = NULL;
static void dm_ui_setText(id self, SEL _cmd, NSString *text) {
    @try { dm_note_text(text, "UILabel.setText"); } @catch (...) {}
    if (orig_ui_setText) orig_ui_setText(self, _cmd, text);
}
static void (*orig_ui_setAttrText)(id, SEL, NSAttributedString *) = NULL;
static void dm_ui_setAttrText(id self, SEL _cmd, NSAttributedString *at) {
    @try { if ([at isKindOfClass:NSAttributedString.class]) dm_note_text(at.string, "UILabel.setAttr"); } @catch (...) {}
    if (orig_ui_setAttrText) orig_ui_setAttrText(self, _cmd, at);
}
// YYLabel (YYKit)
static void (*orig_yy_setText)(id, SEL, NSString *) = NULL;
static void dm_yy_setText(id self, SEL _cmd, NSString *text) {
    @try { dm_note_text(text, "YYLabel.setText"); } @catch (...) {}
    if (orig_yy_setText) orig_yy_setText(self, _cmd, text);
}
static void (*orig_yy_setAttrText)(id, SEL, NSAttributedString *) = NULL;
static void dm_yy_setAttrText(id self, SEL _cmd, NSAttributedString *at) {
    @try { if ([at isKindOfClass:NSAttributedString.class]) dm_note_text(at.string, "YYLabel.setAttr"); } @catch (...) {}
    if (orig_yy_setAttrText) orig_yy_setAttrText(self, _cmd, at);
}
// NSNotificationCenter postNotificationName:object:userInfo:
static void (*orig_post_info)(id, SEL, NSNotificationName, id, NSDictionary *) = NULL;
static void dm_post_info(id self, SEL _cmd, NSNotificationName name, id obj, NSDictionary *info) {
    @try {
        if ([name isKindOfClass:NSString.class] && dm_notif_interesting((NSString *)name)) dm_note_notif((NSString *)name);
    } @catch (...) {}
    if (orig_post_info) orig_post_info(self, _cmd, name, obj, info);
}
static void (*orig_post)(id, SEL, NSNotificationName, id) = NULL;
static void dm_post(id self, SEL _cmd, NSNotificationName name, id obj) {
    @try {
        if ([name isKindOfClass:NSString.class] && dm_notif_interesting((NSString *)name)) dm_note_notif((NSString *)name);
    } @catch (...) {}
    if (orig_post) orig_post(self, _cmd, name, obj);
}

__attribute__((constructor))
static void vcam_danmu_init(void) {
    @autoreleasepool {
        gDmLock = [NSLock new];
        gDmRecentText = [NSMutableArray new];
        gDmRecentNotif = [NSMutableArray new];
        gDmSeenClasses = [NSMutableSet new];
        gDmLogPath = [VCamLibraryDir() stringByAppendingPathComponent:@"danmu.log"];
        dm_log(@"--- VCamDanmu probe loaded pid=%d ---", (int)getpid());

        Class ui = objc_getClass("UILabel");
        if (ui) {
            dm_hook(ui, "setText:", (IMP)dm_ui_setText, (IMP *)&orig_ui_setText);
            dm_hook(ui, "setAttributedText:", (IMP)dm_ui_setAttrText, (IMP *)&orig_ui_setAttrText);
        }
        Class yy = objc_getClass("YYLabel");
        if (yy) {
            if (dm_has_own_method(yy, sel_registerName("setText:")))
                dm_hook(yy, "setText:", (IMP)dm_yy_setText, (IMP *)&orig_yy_setText);
            if (dm_has_own_method(yy, sel_registerName("setAttributedText:")))
                dm_hook(yy, "setAttributedText:", (IMP)dm_yy_setAttrText, (IMP *)&orig_yy_setAttrText);
        }
        Class nc = objc_getClass("NSNotificationCenter");
        if (nc) {
            dm_hook(nc, "postNotificationName:object:userInfo:", (IMP)dm_post_info, (IMP *)&orig_post_info);
            dm_hook(nc, "postNotificationName:object:", (IMP)dm_post, (IMP *)&orig_post);
        }

        dispatch_queue_t q = dispatch_queue_create("vcam.danmuprobe", DISPATCH_QUEUE_SERIAL);
        dm_log(@"hooks: ui=%d yy=%d nc=%d", ui != nil, yy != nil, nc != nil);
        // Do NOT walk the class list at load: dyld is still running image
        // initializers on the main thread and objc_getClassList can hand back a
        // class still being installed (crash in objc_class::demangledName).
        // Wait until launch has settled, then snapshot.
        int delays[] = { 12, 40, 90, 150, 240 };
        for (int i = 0; i < 5; i++) {
            int d = delays[i];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)d * NSEC_PER_SEC), q, ^{
                @autoreleasepool { dm_dump_classes("t"); }
            });
        }
    }
}
