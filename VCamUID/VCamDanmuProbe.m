// VCamDanmuProbe.m -- read-only probe: list the methods of the live-room chat
// classes discovered in the 2026-12-30 danmu.log, so the assistant knows which
// one method to hook later.
//
// v5: fixed candidate class names (objc_getClass lookup only, NO class-list
// walk, NO swizzling). Also logs the top view-controller class every 2s so the
// live-room detection can be verified. Output: WamBamVCam/danmu.log.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <stdarg.h>
#include <stdlib.h>
#include <unistd.h>
#import "../Shared/VCamPaths.h"

static NSString       *gDmLogPath = nil;
static NSLock         *gDmLock = nil;
static int             gDmMethodsDone = 0;
static int             gDmMethodLines = 0;
static int             gDmVCLines = 0;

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

static NSArray<NSString *> *dm_candidates(void) {
    return @[ @"IESLiveMessageProcesser", @"IESLiveMessageFilterProcesser",
              @"IESLiveMessageExtraProcessor", @"IESLiveMessageReducer",
              @"IESLiveMessageNodeStrategy", @"IESLiveChatMessageStrategy",
              @"IESLiveEmojiChatMessageStrategy", @"IESLiveAudioChatMessageStrategy",
              @"IESLiveScreenChatMessageStrategy", @"IESLiveRoomMessageStrategy",
              @"HTSLiveMessageHandler", @"HTSLiveMessageActionCreator", @"HTSLiveCommentStore",
              @"IESLiveCommentStructureContent", @"IESLiveCommentStructurePart",
              @"IESLiveCommentContext", @"IESLiveCommentTextInfo",
              @"IESLiveIMMessageDecoder", @"IESLiveIMMessageClient", @"IESLiveIMMessageChannel",
              @"IESLiveIMRoomMessageCache", @"IESLiveIMMessagePacket",
              @"IESLivePublicScreenHistoryCommentUIController",
              @"IESLivePublicScreenHistoryCommentDataLoader",
              @"IESLiveMessageListAdapterUpdater", @"IESLiveChatChannelViewModel",
              @"AWELiveRoomMessageConfig", @"AWELiveRoomMessageContext",
              @"IESLiveMessageInteractionDisplayModel", @"IESLiveHybridIMMessageHandler",
              @"IESLiveRoomChannelChatMessageChannelStrategy",
              @"IESLiveChatMessageDanmakuNodeStrategy", @"IESLiveMessageListNodeCommit",
              @"IESLiveMessageUplinkServiceIMP", @"IESLiveChatRoomTracker",
              @"IESLiveMessageListMonitor", @"IESLiveMessageListPinManager" ];
}

static void dm_dump_methods_of(NSString *name) {
    Class c = objc_getClass(name.UTF8String);
    if (!c) { dm_log(@"cls %@ : missing", name); return; }
    unsigned int n = 0;
    Method *list = class_copyMethodList(c, &n);
    int shown = 0;
    if (list) {
        for (unsigned int i = 0; i < n && gDmMethodLines < 2200; i++) {
            const char *sn = sel_getName(method_getName(list[i]));
            if (!sn) continue;
            dm_log(@"  -%@ %@ %s", name, [NSString stringWithUTF8String:sn],
                   method_getTypeEncoding(list[i]) ?: "");
            shown++; gDmMethodLines++;
        }
        free(list);
    }
    dm_log(@"cls %@ : %u instance methods (shown %d)", name, n, shown);
    // class methods a few
    Class meta = object_getClass(c);
    if (meta) {
        unsigned int cn = 0;
        Method *cl = class_copyMethodList(meta, &cn);
        if (cl) {
            for (unsigned int i = 0; i < cn && i < 20 && gDmMethodLines < 2400; i++) {
                const char *sn = sel_getName(method_getName(cl[i]));
                if (!sn) continue;
                dm_log(@"  +%@ %@", name, [NSString stringWithUTF8String:sn]);
                gDmMethodLines++;
            }
            free(cl);
        }
    }
}

// ---- top view controller (main thread only, no deprecated APIs) ----------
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
    NSString *last = nil;
    while (vc && depth++ < 8) {
        last = NSStringFromClass(vc.class);
        if (!vc.presentedViewController) break;
        vc = vc.presentedViewController;
    }
    return last;
}

static void dm_watch_vc(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)2 * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool {
            if (gDmVCLines < 120) {
                NSString *top = dm_top_vc_name();
                dm_log(@"vc: %@", top ?: @"(nil)");
                gDmVCLines++;
            }
            dm_watch_vc();
        }
    });
}

__attribute__((constructor))
static void vcam_danmu_init(void) {
    @autoreleasepool {
        gDmLock = [NSLock new];
        gDmLogPath = [VCamLibraryDir() stringByAppendingPathComponent:@"danmu.log"];
        dm_log(@"--- VCamDanmu probe v5 (candidate method lists) loaded pid=%d ---", (int)getpid());
        NSBundle *b = [NSBundle mainBundle];
        dm_log(@"bundle=%@ version=%@", b.bundleIdentifier,
               [b objectForInfoDictionaryKey:@"CFBundleShortVersionString"]);
        dispatch_queue_t q = dispatch_queue_create("vcam.danmuprobe", DISPATCH_QUEUE_SERIAL);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)8 * NSEC_PER_SEC), q, ^{
            @autoreleasepool {
                if (gDmMethodsDone) return;
                gDmMethodsDone = 1;
                for (NSString *name in dm_candidates()) { @try { dm_dump_methods_of(name); } @catch (...) {} }
                dm_log(@"== method dump done lines=%d ==", gDmMethodLines);
            }
        });
        dm_watch_vc();
    }
}
