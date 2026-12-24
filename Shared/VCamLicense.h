// VCamLicense.h -- Offline licence check (device-bound, ECDSA P-256)
//
// The licence string looks like:
//     VCAM1.<devicecode>.<PERM|YYYYMMDD>.<base64url(DER ECDSA-SHA256 sig)>
// signed over the message "VCAM1|<devicecode>|<expiry>" with the seller's
// private key. Only the public key ships in the tweak; the private key never
// leaves the seller's machine.
//
// A licence is bound to a device code derived from a random identity file in
// the tweak's shared directory, so it survives app reinstall / respring but not
// wiping that directory. Unlicensed: the engine simply stops publishing frames
// (apps see the real camera) and audio replacement passes through.

#pragma once
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 16 uppercase hex chars identifying this install (shown in the app).
NSString *VCamDeviceCode(void);

/// nil when the code is valid for this device and not expired; otherwise a
/// short Chinese reason suitable for an alert / footer.
NSString *_Nullable VCamVerifyLicense(NSString *_Nullable code);

/// Cached (5 s) check of the licence stored in the shared config plist.
BOOL VCamLicenseOK(void);
/// Same check, bypassing the cache (config notifications, activation).
BOOL VCamLicenseOKFresh(void);

BOOL VCamLicenseIsPermanent(NSString *_Nullable code);
/// "YYYYMMDD" for a timed licence, nil for permanent / invalid.
NSString *_Nullable VCamLicenseExpiryDate(NSString *_Nullable code);

/// Verify and store a licence in the shared config. NO with *reason set on failure.
BOOL VCamActivateLicense(NSString *_Nullable code, NSString *_Nullable *_Nullable reason);

NS_ASSUME_NONNULL_END
