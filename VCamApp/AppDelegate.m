// AppDelegate.m — Minimal app delegate for WamBamVCam companion app
#import "AppDelegate.h"
#import "../Shared/VCamSharedState.h"
#import "../Shared/VCamTypes.h"
#import "../Shared/VCamPaths.h"
#import "VCamMainViewController.h"

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application
    didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {

    // Open shared memory — if this fails, everything falls back to plist-only mode
    if (vcam_shm_open() != 0) {
        VCamLogE("AppDelegate: shared memory unavailable — using plist fallback");
    }

    // Ensure the library directory exists, under the jailbreak root and
    // world-accessible so the camera daemon (a different user) can reach it too.
    NSString *dir = VCamLibraryDir();
    [[NSFileManager defaultManager]
        createDirectoryAtPath:dir
  withIntermediateDirectories:YES
                   attributes:@{ NSFilePosixPermissions: @(0777) }
                        error:nil];
    [[NSFileManager defaultManager]
        setAttributes:@{ NSFilePosixPermissions: @(0777) }
         ofItemAtPath:dir error:nil];

    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.rootViewController =
        [[UINavigationController alloc]
            initWithRootViewController:[[VCamMainViewController alloc] init]];
    self.window.backgroundColor = [UIColor systemBackgroundColor];
    [self.window makeKeyAndVisible];

    [self copyUIDProbeLog];
    return YES;
}

// Copy the Douyin UID probe log (written by the VCamUID tweak into the shared
// library directory) into our own Documents, which UIFileSharingEnabled makes
// visible in the Files app -- no Filza needed.
- (void)copyUIDProbeLog {
    NSArray<NSString *> *dirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *docs = dirs.firstObject;
    if (!docs) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *name in @[@"uid_probe.log", @"audio.log", @"danmu.log", @"assistant.log"]) {
        NSString *src = [VCamLibraryDir() stringByAppendingPathComponent:name];
        if (![fm fileExistsAtPath:src]) continue;
        NSString *dst = [docs stringByAppendingPathComponent:name];
        [fm removeItemAtPath:dst error:nil];
        [fm copyItemAtPath:src toPath:dst error:nil];
    }
}

- (void)applicationDidBecomeActive:(UIApplication *)application {
    (void)application;
    [self copyUIDProbeLog];
}

@end
