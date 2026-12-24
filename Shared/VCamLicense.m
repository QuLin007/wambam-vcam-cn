// VCamLicense.m -- see header.
#import "VCamLicense.h"
#import "VCamPaths.h"
#import "VCamTypes.h"
#import "VCamConfig.h"

#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <os/lock.h>

// ECDSA P-256 public key, ANSI X9.63 uncompressed point (0x04 || X || Y).
// The matching private key is kept offline by the seller.
static const uint8_t kVCamPublicKey[65] = {
    0x04, 0x2b, 0x03, 0x06, 0x2f, 0xc8, 0x7b, 0xe3, 0xa5, 0x7d, 0x2b, 0xb0,
    0x9f, 0xb8, 0x0b, 0xdb, 0x6e, 0x31, 0xb2, 0xe5, 0x1a, 0x27, 0xd6, 0x56,
    0xa2, 0xed, 0x78, 0x15, 0x6c, 0x30, 0xe8, 0x3c, 0x51, 0xb5, 0x61, 0xf5,
    0x45, 0xc7, 0x7e, 0xc7, 0xd2, 0xaf, 0xe1, 0xf7, 0x90, 0x82, 0xc7, 0xb7,
    0xe3, 0xa1, 0x6e, 0x97, 0x78, 0xd1, 0x0f, 0xf5, 0xe3, 0x7f, 0x4d, 0x38,
    0xc1, 0xeb, 0x9d, 0x31, 0xc1,
};

static NSString *vcam_trim(NSString *s) {
    return [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

/// Stable per-install identity. A random UUID stored in the shared directory is
/// used instead of the UDID so that the app, the daemon and SpringBoard always
/// agree on one value without depending on MobileGestalt entitlements (which
/// differ per process on iOS 15+).
static NSString *vcam_identity(void) {
    static NSString *ident;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = [VCamLibraryDir() stringByAppendingPathComponent:@"device_id"];
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm createDirectoryAtPath:VCamLibraryDir()
      withIntermediateDirectories:YES
                       attributes:@{ NSFilePosixPermissions: @(0777) }
                            error:nil];

        NSString *s = vcam_trim([NSString stringWithContentsOfFile:path
                                                         encoding:NSUTF8StringEncoding
                                                            error:nil] ?: @"");
        if (s.length < 16) {
            NSString *fresh = [NSUUID UUID].UUIDString.lowercaseString;
            int fd = open(path.UTF8String, O_CREAT | O_EXCL | O_WRONLY, 0666);
            if (fd >= 0) {
                write(fd, fresh.UTF8String, strlen(fresh.UTF8String));
                close(fd);
                chmod(path.UTF8String, 0666);
            }
            // Re-read: another process may have won the race and created it.
            s = vcam_trim([NSString stringWithContentsOfFile:path
                                                   encoding:NSUTF8StringEncoding
                                                      error:nil] ?: @"");
            if (s.length < 16) s = fresh;
        }
        ident = [s copy];
    });
    return ident ?: @"";
}

NSString *VCamDeviceCode(void) {
    static NSString *code;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *src = [@"SYYVCAM1:" stringByAppendingString:vcam_identity()];
        NSData *bytes = [src dataUsingEncoding:NSUTF8StringEncoding];
        unsigned char digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256(bytes.bytes, (CC_LONG)bytes.length, digest);
        NSMutableString *hex = [NSMutableString string];
        for (int i = 0; i < 8; i++) [hex appendFormat:@"%02X", digest[i]];
        code = [hex copy];
    });
    return code ?: @"";
}

static NSData *vcam_b64url_decode(NSString *s) {
    NSMutableString *b = [s mutableCopy];
    [b replaceOccurrencesOfString:@"-" withString:@"+" options:0
                            range:NSMakeRange(0, b.length)];
    [b replaceOccurrencesOfString:@"_" withString:@"/" options:0
                            range:NSMakeRange(0, b.length)];
    while (b.length % 4) [b appendString:@"="];
    return [[NSData alloc] initWithBase64EncodedString:b options:0];
}

static SecKeyRef vcam_public_key(void) {
    static SecKeyRef key;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSData *d = [NSData dataWithBytes:kVCamPublicKey length:sizeof(kVCamPublicKey)];
        NSDictionary *attrs = @{
            (id)kSecAttrKeyType:        (id)kSecAttrKeyTypeECSECPrimeRandom,
            (id)kSecAttrKeyClass:       (id)kSecAttrKeyClassPublic,
            (id)kSecAttrKeySizeInBits:  @256,
        };
        CFErrorRef err = NULL;
        key = SecKeyCreateWithData((__bridge CFDataRef)d,
                                   (__bridge CFDictionaryRef)attrs,
                                   &err);
        if (err) CFRelease(err);
    });
    return key;
}

static BOOL vcam_verify_signature(NSString *message, NSData *sig) {
    SecKeyRef key = vcam_public_key();
    if (!key || !sig.length) return NO;
    NSData *msg = [message dataUsingEncoding:NSUTF8StringEncoding];
    CFErrorRef err = NULL;
    BOOL ok = SecKeyVerifySignature(key,
                                    kSecKeyAlgorithmECDSASignatureMessageX962SHA256,
                                    (__bridge CFDataRef)msg,
                                    (__bridge CFDataRef)sig,
                                    &err);
    if (err) CFRelease(err);
    return ok;
}

/// Splits the licence into its parts and validates everything except the
/// signature and expiry, so callers can cheaply read fields.
static BOOL vcam_parse(NSString *_Nullable code, NSString *_Nullable *dev,
                       NSString *_Nullable *exp, NSData *_Nullable *sig) {
    if (![code isKindOfClass:NSString.class]) return NO;
    NSString *trim = vcam_trim(code);
    if (!trim.length) return NO;
    NSArray<NSString *> *parts = [trim componentsSeparatedByString:@"."];
    if (parts.count != 4) return NO;
    if (![parts[0] isEqualToString:@"VCAM1"]) return NO;
    NSString *d = parts[1].uppercaseString;
    NSString *e = parts[2].uppercaseString;
    NSData *s = vcam_b64url_decode(parts[3]);
    if (d.length != 16 || !s.length || s.length < 60) return NO;
    if (dev) *dev = d;
    if (exp) *exp = e;
    if (sig) *sig = s;
    return YES;
}

BOOL VCamLicenseIsPermanent(NSString *_Nullable code) {
    NSString *exp = nil;
    if (!vcam_parse(code, NULL, &exp, NULL)) return NO;
    return [exp isEqualToString:@"PERM"];
}

NSString *_Nullable VCamLicenseExpiryDate(NSString *_Nullable code) {
    NSString *exp = nil;
    if (!vcam_parse(code, NULL, &exp, NULL)) return nil;
    if ([exp isEqualToString:@"PERM"] || exp.length != 8) return nil;
    return exp;
}

NSString *_Nullable VCamVerifyLicense(NSString *_Nullable code) {
    NSString *dev = nil, *exp = nil;
    NSData *sig = nil;
    if (!vcam_parse(code, &dev, &exp, &sig)) return @"授权码格式不正确";

    NSString *mine = VCamDeviceCode();
    if (![dev isEqualToString:mine]) return @"授权码与本机设备码不匹配";

    NSString *msg = [NSString stringWithFormat:@"VCAM1|%@|%@", dev, exp];
    if (!vcam_verify_signature(msg, sig)) return @"授权码校验失败（签名无效）";

    if (![exp isEqualToString:@"PERM"]) {
        if (exp.length != 8) return @"授权码有效期格式不正确";
        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat   = @"yyyyMMdd";
        df.timeZone     = [NSTimeZone localTimeZone];
        df.locale       = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        NSDate *day = [df dateFromString:exp];
        if (!day) return @"授权码有效期格式不正确";
        NSDate *endOfDay = [day dateByAddingTimeInterval:24 * 3600 - 1];
        if ([NSDate.date compare:endOfDay] == NSOrderedDescending) {
            return @"授权已过期";
        }
    }
    return nil;
}

static os_unfair_lock gLicLock = OS_UNFAIR_LOCK_INIT;
static BOOL             gLicCached;
static CFAbsoluteTime   gLicCheckedAt;

static BOOL vcam_license_check_now(void) {
    NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:VCamConfigPath()];
    NSString *code = [cfg isKindOfClass:NSDictionary.class]
                         ? cfg[@kVCamPrefLicenseCode] : nil;
    BOOL ok = (code.length > 0) && (VCamVerifyLicense(code) == nil);
    os_unfair_lock_lock(&gLicLock);
    gLicCached    = ok;
    gLicCheckedAt = CFAbsoluteTimeGetCurrent();
    os_unfair_lock_unlock(&gLicLock);
    return ok;
}

BOOL VCamLicenseOKFresh(void) {
    return vcam_license_check_now();
}

BOOL VCamLicenseOK(void) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    os_unfair_lock_lock(&gLicLock);
    if (gLicCheckedAt > 0 && now - gLicCheckedAt < 5.0) {
        BOOL v = gLicCached;
        os_unfair_lock_unlock(&gLicLock);
        return v;
    }
    os_unfair_lock_unlock(&gLicLock);
    return vcam_license_check_now();
}

BOOL VCamActivateLicense(NSString *_Nullable code, NSString *_Nullable *_Nullable reason) {
    NSString *trim = [code isKindOfClass:NSString.class] ? vcam_trim(code) : @"";
    NSString *why = VCamVerifyLicense(trim);
    if (why) {
        if (reason) *reason = why;
        return NO;
    }
    VCamConfig *cfg = VCamConfig.shared;
    [cfg reload];
    [cfg setObject:trim forKey:@kVCamPrefLicenseCode];
    [cfg commit];
    return YES;
}
