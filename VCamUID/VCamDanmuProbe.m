// VCamDanmuProbe.m -- read-only probe: learn how Douyin 30.3.0 names its live-room
// chat (弹幕) machinery, so the assistant can hook the one real message class later.
//
// v3: class-name snapshot ONLY. No method swizzling at all (no UILabel / YYLabel /
// NSNotificationCenter hooks) and no class-list walk at load time -- Douyin keeps
// loading and realizing classes while it runs, so we snapshot with
// objc_copyClassList() (which copies under the runtime's own locks) and only
// after the app has settled. Output: WamBamVCam/danmu.log.

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <stdarg.h>
#include <stdlib.h>
#include <unistd.h>
#import "../Shared/VCamPaths.h"

static NSString       *gDmLogPath = nil;
static NSLock         *gDmLock = nil;
static NSMutableSet   *gDmSeenClasses = nil;
static int             gDmClassLines = 0;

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
                                   @"immessage", @"webcast", @"liveroom", @"livechat" ];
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

__attribute__((constructor))
static void vcam_danmu_init(void) {
    @autoreleasepool {
        gDmLock = [NSLock new];
        gDmSeenClasses = [NSMutableSet new];
        gDmLogPath = [VCamLibraryDir() stringByAppendingPathComponent:@"danmu.log"];
        dm_log(@"--- VCamDanmu probe v3 (class dump only) loaded pid=%d ---", (int)getpid());
        NSBundle *b = [NSBundle mainBundle];
        dm_log(@"bundle=%@ version=%@", b.bundleIdentifier,
               [b objectForInfoDictionaryKey:@"CFBundleShortVersionString"]);
        dispatch_queue_t q = dispatch_queue_create("vcam.danmuprobe", DISPATCH_QUEUE_SERIAL);
        int delays[] = { 15, 45, 90, 150, 240 };
        for (int i = 0; i < 5; i++) {
            int d = delays[i];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)d * NSEC_PER_SEC), q, ^{
                @autoreleasepool { dm_dump_classes("t"); }
            });
        }
    }
}
