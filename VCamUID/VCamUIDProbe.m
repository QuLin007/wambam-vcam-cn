// VCamUIDProbe.m -- read-only probe: find the logged-in Douyin account UID.
//
// Loads inside the official Douyin app (filter: com.ss.iphone.ugc.Aweme) via
// the MobileSubstrate/ElleKit plist. It does NOT modify anything and does NOT
// touch the camera path: after launch it waits, then on a background queue
// walks the ObjC runtime looking for the current login user model and writes
// what it finds to WamBamVCam/uid_probe.log.
//
// Everything is wrapped in @try/@catch and every selector call is checked for
// return type '@' + 0 args first, so a wrong guess cannot corrupt a caller.

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <Security/Security.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#import "../Shared/VCamPaths.h"

static NSString *gLogPath = nil;

static void uid_log(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *body = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *line = [NSString stringWithFormat:@"%.1f %@\n", CFAbsoluteTimeGetCurrent(), body];
    NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:gLogPath]) {
        [fm createFileAtPath:gLogPath contents:d attributes:@{ NSFilePosixPermissions: @(0644) }];
        return;
    }
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:gLogPath];
    if (!fh) return;
    @try { [fh seekToEndOfFile]; [fh writeData:d]; [fh closeFile]; } @catch (...) {}
}

// ---- whitelists ----------------------------------------------------------
static NSArray<NSString *> *kClassKeywords(void) {
    return @[@"AWEUser", @"AWECurrentUser", @"AWELoginUser", @"AWEAccount", @"AWEUserModel",
             @"AWEUserService", @"AWEUserManager", @"HTUser", @"HTAccount", @"UserService",
             @"AccountService", @"Passport", @"TTAccount", @"ByteAccount", @"CurrentUser",
             @"LoginUser", @"UserModel", @"AccountManager"];
}
static NSArray<NSString *> *kSelectors(void) {
    return @[@"currentLoginUser", @"currentUser", @"currentUserModel", @"currentUserInfo",
             @"currentLoginUserInfo", @"currentLoginUserInfoTask", @"currentAccount",
             @"currentSession", @"loggedInUser", @"loginUser", @"sharedInstance", @"shared",
             @"defaultInstance", @"defaultManager", @"sharedManager", @"manager", @"instance",
             @"currentLoginUserModel", @"loginUserModel", @"currentUserService", @"currentInstance",
             @"curUser", @"currentLoginAccount", @"account"];
}
static NSArray<NSString *> *kUidKeys(void) {
    return @[@"uid", @"userID", @"userId", @"user_id", @"uidString", @"UID", @"secUid",
             @"sec_uid", @"secUserId", @"sec_user_id", @"uniqueId", @"unique_id", @"shortId",
             @"nickname", @"nickName"];
}

// ---- safe calls ----------------------------------------------------------
static id safe_class_call(Class cls, SEL sel) {
    Method m = class_getClassMethod(cls, sel);
    if (!m) return nil;
    if (method_getNumberOfArguments(m) != 2) return nil;   // self, _cmd
    char rt[16]; method_getReturnType(m, rt, sizeof(rt));
    if (rt[0] != '@') return nil;
    id r = nil;
    @try { r = ((id (*)(id, SEL))objc_msgSend)((id)cls, sel); }
    @catch (NSException *e) { r = nil; }
    return r;
}

static id safe_obj_call(id obj, SEL sel) {
    if (!obj) return nil;
    Class cls = object_getClass(obj);
    if (!cls) return nil;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return nil;
    if (method_getNumberOfArguments(m) != 2) return nil;
    char rt[16]; method_getReturnType(m, rt, sizeof(rt));
    if (rt[0] != '@') return nil;
    id r = nil;
    @try { r = ((id (*)(id, SEL))objc_msgSend)(obj, sel); }
    @catch (NSException *e) { r = nil; }
    return r;
}

static NSString *safe_kvc(id obj, NSString *key) {
    @try {
        id v = [obj valueForKey:key];
        if (!v) return nil;
        if ([v isKindOfClass:[NSString class]]) return v;
        if ([v isKindOfClass:[NSNumber class]]) return [v stringValue];
        return nil;
    } @catch (...) { return nil; }
}

static void dump_object(NSString *tag, id obj) {
    if (!obj) return;
    Class cls = object_getClass(obj);
    const char *cn = cls ? class_getName(cls) : "?";
    uid_log(@"[%@] object class=%s", tag, cn);
    NSArray<NSString *> *keys = kUidKeys();
    for (NSString *k in keys) {
        NSString *v = safe_kvc(obj, k);
        if (v.length) uid_log(@"[%@]   %@=%@", tag, k, v);
    }
    // property names on this class and one superclass level (capped)
    Class c = cls;
    for (int depth = 0; depth < 3 && c; depth++) {
        unsigned int n = 0;
        objc_property_t *ps = class_copyPropertyList(c, &n);
        NSMutableString *names = [NSMutableString string];
        for (unsigned int i = 0; i < n && names.length < 400; i++) {
            const char *nm = property_getName(ps[i]);
            if (nm) { [names appendFormat:@"%s,", nm]; }
        }
        if (ps) free(ps);
        if (names.length) uid_log(@"[%@]   props(%s)=%@", tag, class_getName(c), names);
        c = class_getSuperclass(c);
    }
}

// ---- main probe ----------------------------------------------------------
static void dump_class_interface(NSString *clsName) {
    Class cls = NSClassFromString(clsName);
    if (!cls) { uid_log(@"iface %@ = missing", clsName); return; }

    Class meta = object_getClass(cls);
    unsigned int cn = 0;
    Method *cm = class_copyMethodList(meta, &cn);
    NSMutableString *cs = [NSMutableString string];
    for (unsigned int i = 0; i < cn && cs.length < 1800; i++) {
        [cs appendFormat:@"%s,", sel_getName(method_getName(cm[i]))];
    }
    uid_log(@"iface %@ classMethods(%u)=%@", clsName, cn, cs);

    unsigned int in = 0;
    Method *im = class_copyMethodList(cls, &in);
    NSMutableString *is = [NSMutableString string];
    for (unsigned int i = 0; i < in && is.length < 2400; i++) {
        [is appendFormat:@"%s,", sel_getName(method_getName(im[i]))];
    }
    if (im) free(im);
    uid_log(@"iface %@ instanceMethods(%u)=%@", clsName, in, is);

    unsigned int vn = 0;
    Ivar *iv = class_copyIvarList(cls, &vn);
    NSMutableString *vs = [NSMutableString string];
    for (unsigned int i = 0; i < vn && vs.length < 800; i++) {
        const char *t = ivar_getTypeEncoding(iv[i]);
        [vs appendFormat:@"%s(%s),", ivar_getName(iv[i]), t ? t : "?"];
    }
    if (iv) free(iv);
    uid_log(@"iface %@ ivars(%u)=%@", clsName, vn, vs);

    // auto-call every zero-arg class method returning an object (capped)
    int hits = 0;
    for (unsigned int i = 0; i < cn && hits < 20; i++) {
        SEL sel = method_getName(cm[i]);
        char rt[16]; method_getReturnType(cm[i], rt, sizeof(rt));
        if (rt[0] != '@') continue;
        if (method_getNumberOfArguments(cm[i]) != 2) continue;
        id obj = nil;
        @try { obj = ((id (*)(id, SEL))objc_msgSend)((id)cls, sel); } @catch (NSException *e) { obj = nil; }
        if (!obj) continue;
        hits++;
        uid_log(@"iface %@ +%@ -> %@", clsName, NSStringFromSelector(sel), NSStringFromClass(object_getClass(obj)));
        dump_object([clsName stringByAppendingFormat:@"+%@", NSStringFromSelector(sel)], obj);
    }
    if (cm) free(cm);
}

static void probe_once(int pass) {
    uid_log(@"===== probe pass %d =====", pass);
    NSBundle *b = [NSBundle mainBundle];
    uid_log(@"bundle=%@ version=%@", b.bundleIdentifier,
            [b objectForInfoDictionaryKey:@"CFBundleShortVersionString"]);

    int total = objc_getClassList(NULL, 0);
    if (total <= 0) { uid_log(@"no classes?!"); return; }
    Class __unsafe_unretained *all =
        (Class __unsafe_unretained *)malloc(sizeof(Class) * (size_t)total);
    total = objc_getClassList(all, total);

    NSMutableArray<NSString *> *matched = [NSMutableArray array];
    for (int i = 0; i < total; i++) {
        const char *nm = class_getName(all[i]);
        if (!nm || !*nm) continue;
        NSString *s = [NSString stringWithUTF8String:nm];
        if (!s) continue;
        for (NSString *kw in kClassKeywords()) {
            if ([s containsString:kw]) { [matched addObject:s]; break; }
        }
    }
    free(all);
    uid_log(@"class candidates: %lu", (unsigned long)matched.count);

    if (pass == 1) {
        dump_class_interface(@"AWEUserModel");
        dump_class_interface(@"AWEUserService");
        dump_class_interface(@"AWEUserContext");
    }

    NSArray<NSString *> *sels = kSelectors();
    int probed = 0;
    for (NSString *name in matched) {
        if (probed >= 60) break;
        Class cls = NSClassFromString(name);
        if (!cls) continue;
        probed++;
        for (NSString *selName in sels) {
            SEL sel = NSSelectorFromString(selName);
            id obj = safe_class_call(cls, sel);
            if (!obj) continue;
            uid_log(@"hit: +[%@ %@] -> %@", name, selName, NSStringFromClass(object_getClass(obj)));
            dump_object(name, obj);
            // one extra level: try the same selectors on the returned object
            for (NSString *s2 in sels) {
                id o2 = safe_obj_call(obj, NSSelectorFromString(s2));
                if (!o2 || o2 == obj) continue;
                uid_log(@"hit: -[%@ %@] -> %@", name, s2, NSStringFromClass(object_getClass(o2)));
                dump_object([name stringByAppendingFormat:@".%@", s2], o2);
            }
        }
    }

    // focus: class presence
    for (NSString *n in @[@"AWEUserModel", @"AWEUserService", @"AWECurrentUser", @"AWELoginUser",
                          @"AWEUserManager", @"AWEAccountService", @"AWEUserContext"]) {
        uid_log(@"class %@ = %@", n, NSClassFromString(n) ? @"YES" : @"NO");
    }
}

static void probe_keychain(void) {
    NSDictionary *q = @{ (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                         (__bridge id)kSecReturnAttributes: @YES,
                         (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitAll };
    CFTypeRef res = NULL;
    OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)q, &res);
    uid_log(@"keychain status=%d", (int)st);
    if (st == errSecSuccess && res) {
        NSArray *arr = (NSArray *)CFBridgingRelease(res);
        uid_log(@"keychain items=%lu", (unsigned long)arr.count);
        int n = 0;
        for (NSDictionary *d in arr) {
            if (![d isKindOfClass:[NSDictionary class]]) continue;
            NSString *svc = d[(__bridge id)kSecAttrService];
            NSString *acc = d[(__bridge id)kSecAttrAccount];
            uid_log(@"kc[%d] service=%@ account=%@", n++, svc, acc);
            if (n > 40) break;
        }
    }
}

__attribute__((constructor))
static void vcauid_init(void) {
    @autoreleasepool {
        gLogPath = [VCamLibraryDir() stringByAppendingPathComponent:@"uid_probe.log"];
        uid_log(@"--- VCamUID probe loaded pid=%d ---", (int)getpid());
        dispatch_queue_t q = dispatch_queue_create("vcam.uidprobe", DISPATCH_QUEUE_SERIAL);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), q, ^{
            @autoreleasepool { probe_once(1); probe_keychain(); }
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_SEC), q, ^{
            @autoreleasepool { probe_once(2); }
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC), q, ^{
            @autoreleasepool { uid_log(@"=== probe done ==="); }
        });
    }
}
