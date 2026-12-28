//
//  EnvProfileMask.m
//  LiveContainer
//
//  Per-container screen brightness, audio volume/route, network reachability/radio,
//  and post-bootstrap LiveContainer masking hooks.
//  Activated ONLY inside guest app processes.
//

@import Foundation;
@import UIKit;
@import AVFoundation;
@import CoreTelephony;
@import SystemConfiguration;
@import ObjectiveC;
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <sys/stat.h>
#include <unistd.h>
#include <errno.h>
#include <string.h>
#include <strings.h>
#include <stdlib.h>
#include <math.h>
#import "Tweaks.h"
#import "../../litehook/src/litehook.h"

// Extern symbols from LiveContainer/Tweaks/Dyld.m
extern uint32_t lcImageIndex;
extern uint32_t appMainImageIndex;
extern uint32_t (*orig_dyld_image_count)(void);
extern const struct mach_header* (*orig_dyld_get_image_header)(uint32_t image_index);
extern intptr_t (*orig_dyld_get_image_vmaddr_slide)(uint32_t image_index);
extern const char* (*orig_dyld_get_image_name)(uint32_t image_index);

// MARK: - Media / Network State

static double gMediaT0 = 0.0;
static double gBrightnessBase = 0.58;
static double gBrightnessPhase = 0.0;
static double gVolumeBase = 0.45;
static double gVolumePhase = 0.0;

static NSString *gAudioRouteOverride = nil;     // "", "speaker", "headphones", "bluetooth"
static NSString *gNetworkTypeOverride = nil;    // "", "wifi", "lte", "5g"

static const void *kPortOverrideTypeKey = &kPortOverrideTypeKey;
static const void *kPortOverrideNameKey = &kPortOverrideNameKey;

// MARK: - Masking State

static BOOL gMaskLCEnabled = YES;
static NSString *gGuestBundlePath = nil;
static char *gGuestBundlePathCStr = NULL;
static char *gGuestExecPathCStr = NULL;

// MARK: - Helpers

static void mask_swizzle_inst(Class cls, SEL origSel, SEL swizSel) {
    if (!cls) return;
    Method m1 = class_getInstanceMethod(cls, origSel);
    Method m2 = class_getInstanceMethod(cls, swizSel);
    if (m1 && m2) {
        method_exchangeImplementations(m1, m2);
    }
}

// MARK: - Brightness & Audio Volume / Route Hooks

@implementation UIScreen (HuntXEnvMedia)

- (CGFloat)huntx_env_brightness {
    double elapsed = CFAbsoluteTimeGetCurrent() - gMediaT0;
    double val = gBrightnessBase + 0.03 * sin(elapsed / 240.0 + gBrightnessPhase);
    if (val < 0.15) val = 0.15;
    if (val > 0.95) val = 0.95;
    return (CGFloat)(floor(val * 100.0 + 0.5) / 100.0);
}

@end

@implementation AVAudioSession (HuntXEnvMedia)

- (float)huntx_env_outputVolume {
    double elapsed = CFAbsoluteTimeGetCurrent() - gMediaT0;
    double val = gVolumeBase + 0.02 * sin(elapsed / 300.0 + gVolumePhase);
    if (val < 0.10) val = 0.10;
    if (val > 0.90) val = 0.90;
    return (float)(floor(val * 100.0 + 0.5) / 100.0);
}

@end

@implementation AVAudioSessionRouteDescription (HuntXEnvMedia)

- (NSArray<AVAudioSessionPortDescription *> *)huntx_env_outputs {
    NSArray<AVAudioSessionPortDescription *> *ports = [self huntx_env_outputs];
    if (gAudioRouteOverride.length == 0 || ports.count == 0) {
        return ports;
    }
    AVAudioSessionPort targetType = nil;
    NSString *targetName = nil;
    if ([gAudioRouteOverride isEqualToString:@"speaker"]) {
        targetType = AVAudioSessionPortBuiltInSpeaker;
        targetName = @"Speaker";
    } else if ([gAudioRouteOverride isEqualToString:@"headphones"]) {
        targetType = AVAudioSessionPortHeadphones;
        targetName = @"Headphones";
    } else if ([gAudioRouteOverride isEqualToString:@"bluetooth"]) {
        targetType = AVAudioSessionPortBluetoothA2DP;
        targetName = @"AirPods";
    }
    if (targetType) {
        for (AVAudioSessionPortDescription *port in ports) {
            objc_setAssociatedObject(port, kPortOverrideTypeKey, targetType, OBJC_ASSOCIATION_COPY_NONATOMIC);
            objc_setAssociatedObject(port, kPortOverrideNameKey, targetName, OBJC_ASSOCIATION_COPY_NONATOMIC);
        }
    }
    return ports;
}

@end

@implementation AVAudioSessionPortDescription (HuntXEnvMedia)

- (AVAudioSessionPort)huntx_env_portType {
    AVAudioSessionPort overridden = objc_getAssociatedObject(self, kPortOverrideTypeKey);
    if (overridden) {
        return overridden;
    }
    return [self huntx_env_portType];
}

- (NSString *)huntx_env_portName {
    NSString *overridden = objc_getAssociatedObject(self, kPortOverrideNameKey);
    if (overridden) {
        return overridden;
    }
    return [self huntx_env_portName];
}

@end

// MARK: - Network Reachability & Cellular Radio Hooks

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static Boolean (*orig_SCNetworkReachabilityGetFlags)(SCNetworkReachabilityRef target, SCNetworkReachabilityFlags *flags) = SCNetworkReachabilityGetFlags;

static Boolean hook_SCNetworkReachabilityGetFlags(SCNetworkReachabilityRef target, SCNetworkReachabilityFlags *flags) {
    Boolean ok = orig_SCNetworkReachabilityGetFlags(target, flags);
    if (ok && flags != NULL && gNetworkTypeOverride.length > 0 && (*flags & kSCNetworkReachabilityFlagsReachable)) {
        if ([gNetworkTypeOverride isEqualToString:@"wifi"]) {
            *flags &= ~kSCNetworkReachabilityFlagsIsWWAN;
        } else if ([gNetworkTypeOverride isEqualToString:@"lte"] || [gNetworkTypeOverride isEqualToString:@"5g"]) {
            *flags |= kSCNetworkReachabilityFlagsIsWWAN;
        }
    }
    return ok;
}

static NSString *env_radio_tech_for_override(void) {
    if ([gNetworkTypeOverride isEqualToString:@"5g"]) {
        if (@available(iOS 14.1, *)) {
            return CTRadioAccessTechnologyNRNSA;
        }
        return CTRadioAccessTechnologyLTE;
    }
    if ([gNetworkTypeOverride isEqualToString:@"lte"]) {
        return CTRadioAccessTechnologyLTE;
    }
    return nil;
}

@implementation CTTelephonyNetworkInfo (HuntXEnvNetwork)

- (nullable NSDictionary<NSString *, NSString *> *)huntx_env_serviceCurrentRadioAccessTechnology {
    NSString *tech = env_radio_tech_for_override();
    if (tech) {
        NSDictionary<NSString *, NSString *> *real = [self huntx_env_serviceCurrentRadioAccessTechnology];
        if (real.count > 0) {
            NSMutableDictionary<NSString *, NSString *> *mut = [NSMutableDictionary dictionaryWithCapacity:real.count];
            for (NSString *key in real) {
                mut[key] = tech;
            }
            return mut;
        }
        return @{ @"0000000100000001": tech };
    }
    return [self huntx_env_serviceCurrentRadioAccessTechnology];
}

- (nullable NSString *)huntx_env_currentRadioAccessTechnology {
    NSString *tech = env_radio_tech_for_override();
    if (tech) {
        return tech;
    }
    return [self huntx_env_currentRadioAccessTechnology];
}

@end

#pragma clang diagnostic pop

// MARK: - LiveContainer Masking Hooks

static BOOL env_is_hidden_image_name(const char *path) {
    if (!path || path[0] == '\0') return NO;
    static const char * const kHidden[] = {
        "LiveContainer",
        "LiveProcess",
        "TweakLoader",
        "litehook",
        "CydiaSubstrate",
        "HuntX",
        "SideStoreSupport",
        "AltStore",
        "/procursus/"
    };
    const size_t n = sizeof(kHidden) / sizeof(kHidden[0]);
    for (size_t i = 0; i < n; i++) {
        if (strcasestr(path, kHidden[i]) != NULL) {
            return YES;
        }
    }
    return NO;
}

static uint32_t env_visible_dyld_count(void) {
    uint32_t realCount = orig_dyld_image_count();
    uint32_t visible = 0;
    for (uint32_t i = 0; i < realCount; i++) {
        if (i == lcImageIndex) {
            visible++;
            continue;
        }
        if (i == appMainImageIndex) {
            continue;
        }
        const char *name = orig_dyld_get_image_name(i);
        if (env_is_hidden_image_name(name)) {
            continue;
        }
        visible++;
    }
    return visible;
}

static uint32_t env_map_visible_index(uint32_t targetVisible) {
    uint32_t realCount = orig_dyld_image_count();
    uint32_t visible = 0;
    for (uint32_t i = 0; i < realCount; i++) {
        if (i == lcImageIndex) {
            if (visible == targetVisible) {
                return appMainImageIndex;
            }
            visible++;
            continue;
        }
        if (i == appMainImageIndex) {
            continue;
        }
        const char *name = orig_dyld_get_image_name(i);
        if (env_is_hidden_image_name(name)) {
            continue;
        }
        if (visible == targetVisible) {
            return i;
        }
        visible++;
    }
    return targetVisible;
}

static uint32_t mask_dyld_image_count(void) {
    return env_visible_dyld_count();
}

static const struct mach_header *mask_dyld_get_image_header(uint32_t image_index) {
    return orig_dyld_get_image_header(env_map_visible_index(image_index));
}

static intptr_t mask_dyld_get_image_vmaddr_slide(uint32_t image_index) {
    return orig_dyld_get_image_vmaddr_slide(env_map_visible_index(image_index));
}

static const char *mask_dyld_get_image_name(uint32_t image_index) {
    return orig_dyld_get_image_name(env_map_visible_index(image_index));
}

static int (*orig_dladdr)(const void *addr, Dl_info *info) = dladdr;
static int mask_dladdr(const void *addr, Dl_info *info) {
    int ret = orig_dladdr(addr, info);
    if (ret != 0 && info != NULL && info->dli_fname != NULL && env_is_hidden_image_name(info->dli_fname)) {
        info->dli_fname = gGuestExecPathCStr ? gGuestExecPathCStr : "/usr/lib/libSystem.B.dylib";
    }
    return ret;
}

// embedded.mobileprovision hiding (scoped strictly to guest app bundle)
static BOOL env_is_guest_mobileprovision_cstr(const char *path) {
    if (!path || !gGuestBundlePathCStr) return NO;
    size_t bLen = strlen(gGuestBundlePathCStr);
    size_t pLen = strlen(path);
    const char *suffix = "/embedded.mobileprovision";
    size_t sLen = strlen(suffix);
    if (pLen < bLen + sLen) return NO;
    if (strncmp(path, gGuestBundlePathCStr, bLen) != 0) return NO;
    return strcmp(path + (pLen - sLen), suffix) == 0;
}

static BOOL env_is_guest_mobileprovision_nsstr(NSString *path) {
    if (!path || !gGuestBundlePath) return NO;
    return [path hasPrefix:gGuestBundlePath] && [path hasSuffix:@"/embedded.mobileprovision"];
}

@implementation NSFileManager (HuntXEnvMask)

- (BOOL)huntx_mask_fileExistsAtPath:(NSString *)path {
    if (gMaskLCEnabled && env_is_guest_mobileprovision_nsstr(path)) {
        return NO;
    }
    return [self huntx_mask_fileExistsAtPath:path];
}

- (BOOL)huntx_mask_fileExistsAtPath:(NSString *)path isDirectory:(nullable BOOL *)isDirectory {
    if (gMaskLCEnabled && env_is_guest_mobileprovision_nsstr(path)) {
        if (isDirectory) *isDirectory = NO;
        return NO;
    }
    return [self huntx_mask_fileExistsAtPath:path isDirectory:isDirectory];
}

@end

static int (*orig_access)(const char *path, int mode) = access;
static int mask_access(const char *path, int mode) {
    if (gMaskLCEnabled && env_is_guest_mobileprovision_cstr(path)) {
        errno = ENOENT;
        return -1;
    }
    return orig_access(path, mode);
}

static int (*orig_stat)(const char *path, struct stat *buf) = stat;
static int mask_stat(const char *path, struct stat *buf) {
    if (gMaskLCEnabled && env_is_guest_mobileprovision_cstr(path)) {
        errno = ENOENT;
        return -1;
    }
    return orig_stat(path, buf);
}

static char *(*orig_getenv)(const char *name) = getenv;
static char *mask_getenv(const char *name) {
    if (gMaskLCEnabled && name != NULL) {
        if (strcmp(name, "DYLD_INSERT_LIBRARIES") == 0 ||
            strcmp(name, "_MSSafeMode") == 0 ||
            strcmp(name, "SUBSTRATE_SAFE_MODE") == 0 ||
            strcmp(name, "_SafeMode") == 0) {
            return NULL;
        }
    }
    return orig_getenv(name);
}

// MARK: - Init Entry Points

void EnvProfileMediaNetHooksInit(NSDictionary *profile) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gMediaT0 = CFAbsoluteTimeGetCurrent();

        // Screen brightness (read-only)
        double bBase = [profile[@"brightnessBase"] isKindOfClass:[NSNumber class]]
            ? [profile[@"brightnessBase"] doubleValue] : 0.58;
        if (bBase < 0.15 || bBase > 0.95) bBase = 0.58;
        gBrightnessBase = bBase;
        gBrightnessPhase = ((double)arc4random() / (double)UINT32_MAX) * 2.0 * M_PI;
        mask_swizzle_inst([UIScreen class], @selector(brightness), @selector(huntx_env_brightness));

        // Audio outputVolume (read-only)
        double vBase = [profile[@"volumeBase"] isKindOfClass:[NSNumber class]]
            ? [profile[@"volumeBase"] doubleValue] : 0.45;
        if (vBase < 0.10 || vBase > 0.90) vBase = 0.45;
        gVolumeBase = vBase;
        gVolumePhase = ((double)arc4random() / (double)UINT32_MAX) * 2.0 * M_PI;
        mask_swizzle_inst([AVAudioSession class], @selector(outputVolume), @selector(huntx_env_outputVolume));

        // Optional audio route override
        NSString *route = [profile[@"audioRoute"] isKindOfClass:[NSString class]]
            ? [[profile[@"audioRoute"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString]
            : @"";
        if ([route isEqualToString:@"speaker"] || [route isEqualToString:@"headphones"] || [route isEqualToString:@"bluetooth"]) {
            gAudioRouteOverride = route;
            mask_swizzle_inst([AVAudioSessionRouteDescription class], @selector(outputs), @selector(huntx_env_outputs));
            mask_swizzle_inst([AVAudioSessionPortDescription class], @selector(portType), @selector(huntx_env_portType));
            mask_swizzle_inst([AVAudioSessionPortDescription class], @selector(portName), @selector(huntx_env_portName));
        }

        // Optional network type override
        NSString *net = [profile[@"networkType"] isKindOfClass:[NSString class]]
            ? [[profile[@"networkType"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString]
            : @"";
        if ([net isEqualToString:@"wifi"] || [net isEqualToString:@"lte"] || [net isEqualToString:@"5g"]) {
            gNetworkTypeOverride = net;
            #pragma clang diagnostic push
            #pragma clang diagnostic ignored "-Wdeprecated-declarations"
            litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SCNetworkReachabilityGetFlags, hook_SCNetworkReachabilityGetFlags, nil);
            mask_swizzle_inst([CTTelephonyNetworkInfo class],
                              @selector(serviceCurrentRadioAccessTechnology),
                              @selector(huntx_env_serviceCurrentRadioAccessTechnology));
            mask_swizzle_inst([CTTelephonyNetworkInfo class],
                              @selector(currentRadioAccessTechnology),
                              @selector(huntx_env_currentRadioAccessTechnology));
            #pragma clang diagnostic pop
        }

        // Remember maskLC preference for post-bootstrap phase
        gMaskLCEnabled = [profile[@"maskLC"] isKindOfClass:[NSNumber class]]
            ? [profile[@"maskLC"] boolValue]
            : YES;
    });
}

void EnvProfilePostBootstrapMaskInit(NSString *guestBundlePath, const char *guestExecPath) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if (!gMaskLCEnabled) {
            return;
        }
        if (guestBundlePath.length > 0) {
            gGuestBundlePath = [guestBundlePath copy];
            gGuestBundlePathCStr = strdup(guestBundlePath.fileSystemRepresentation);
        }
        if (guestExecPath && guestExecPath[0] != '\0') {
            gGuestExecPathCStr = strdup(guestExecPath);
        }

        // 1. Dyld image filtering & dladdr masking (safe after appMainImageIndex is captured)
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, _dyld_image_count, mask_dyld_image_count, nil);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, _dyld_get_image_header, mask_dyld_get_image_header, nil);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, _dyld_get_image_vmaddr_slide, mask_dyld_get_image_vmaddr_slide, nil);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, _dyld_get_image_name, mask_dyld_get_image_name, nil);
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, dladdr, mask_dladdr, nil);

        // 2. Hide embedded.mobileprovision inside guest app bundle
        if (gGuestBundlePath.length > 0) {
            mask_swizzle_inst([NSFileManager class], @selector(fileExistsAtPath:), @selector(huntx_mask_fileExistsAtPath:));
            mask_swizzle_inst([NSFileManager class], @selector(fileExistsAtPath:isDirectory:), @selector(huntx_mask_fileExistsAtPath:isDirectory:));
            litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, access, mask_access, nil);
            litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, stat, mask_stat, nil);
        }

        // 3. Scrub injection-related env vars (leaving LC_HOME_PATH/LP_HOME_PATH/HOME intact for LC's own hooks)
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, getenv, mask_getenv, nil);
    });
}
