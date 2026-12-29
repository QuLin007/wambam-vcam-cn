// VCamDanmuProbe.m -- read-only probe: learn how Douyin 30.3.0 names its live-room
// chat (弹幕) machinery, so the assistant can hook the one real message class later.
//
// v4: class-name snapshot ONLY, and ONLY while a live-room view controller is on
// screen (we poll the top view controller's class name; nothing runs while just
// browsing). No method swizzling at all. Snapshot uses objc_copyClassList()
// (copies under the runtime's own locks).

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <stdarg.h>
#include <stdlib.h>
#include <unistd.h>
#import "../Shared/VCamPaths.h"

static NSString       *gDmLogPath = nil;
static NSLock         *gDmLock = nil;
static NSMutableSet   *gDmSeenClasses = nil;
static int             gDmClassLines = 0;
static CFAbsoluteTime  gDmLastDump = 0;
static int             gDmDumpCount = 0;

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

static void dm_dump_classes(const char *tag) {
    unsigned int count = 0;
    Class __unsafe_unretained *classes = (Class __unsafe_unretained *)objc_copyClassList(&count);
    if (!classes) { dm_log(@"== dump %s: no classes ==", tag); return; }
    NSArray<NSString *> *keys = @[ @"comment", @"barrage", @"danmu", @"livemessage",
                                   @"liveinteract", @"roommessage", @"chatmessage",
                                   @"immessage", @"webcast", @"liveroom", @"livechat",
                                   @"livestream", @"messageitem" ];
    int matched = 0, added = 0;
    for (unsigned int i = 0; i < count; i++) {
        Class c = classes[i];
        if (!c) continue;
        @try {
            const char *nm = class_getName(c);
            if (!nm || !*nm) continue;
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
    }
    free(classes);
    dm_log(@"== class dump %s total=%u matched=%d new=%d ==", tag, count, matched, added);
}

// ---- live-room detection (main thread only) ------------------------------
static UIWindow *dm_key_window(void) {
    UIWindow *fallback = nil;
    @try {
        for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
            if (![sc isKindOfClass:UIWindowScene.class]) continue;
            UIWindowScene *ws = (UIWindowScene *)sc;
            for (UIWindow *cand in ws.windows) {
                if (cand.isKeyWindow) return cand;
                if (!fallback) fallback = cand;
            }
        }
    } @catch (...) {}
    return fallback;
}

static NSString *dm_top_vc_name(void) {
    UIWindow *w = dm_key_window();
    if (!w) return nil;
    UIViewController *vc = w.rootViewController;
    int depth = 0;
    while (vc.presentedViewController && depth++ < 8) vc = vc.presentedViewController;
    return vc ? NSStringFromClass(vc.class) : nil;
}

static BOOL dm_is_live_name(NSString *n) {
    if (!n.length) return NO;
    NSString *s = n.lowercaseString;
    return [s containsString:@"live"] || [s containsString:@"anchor"] ||
           [s containsString:@"broadcast"] || [s containsString:@"room"];
}

static void dm_watch_live(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)2 * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool {
            NSString *top = dm_top_vc_name();
            if (dm_is_live_name(top)) {
                CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
                if (now - gDmLastDump > 20.0 && gDmDumpCount < 12) {
                    gDmLastDump = now;
                    gDmDumpCount++;
                    dm_log(@"live detected top=%@ (dump #%d)", top, gDmDumpCount);
                    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
                        @autoreleasepool { dm_dump_classes("live"); }
                    });
                }
            }
            dm_watch_live();
        }
    });
}

__attribute__((constructor))
static void vcam_danmu_init(void) {
    @autoreleasepool {
        gDmLock = [NSLock new];
        gDmSeenClasses = [NSMutableSet new];
        gDmLogPath = [VCamLibraryDir() stringByAppendingPathComponent:@"danmu.log"];
        dm_log(@"--- VCamDanmu probe v4 (live-only class dump) loaded pid=%d ---", (int)getpid());
        NSBundle *b = [NSBundle mainBundle];
        dm_log(@"bundle=%@ version=%@", b.bundleIdentifier,
               [b objectForInfoDictionaryKey:@"CFBundleShortVersionString"]);
        dm_watch_live();
    }
}
