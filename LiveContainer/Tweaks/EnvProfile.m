//
//  EnvProfile.m
//  LiveContainer
//
//  Per-container environment profile hooks for guest app isolation.
//  Activated ONLY inside guest processes from LCBootstrap.m (never in LiveContainer UI).
//

#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <sys/sysctl.h>
#import <sys/mount.h>
#import <sys/time.h>
#import <string.h>
#import <stdlib.h>
#import <time.h>
#import <math.h>
#import "utils.h"
#import "Tweaks.h"
#import "../../litehook/src/litehook.h"

// MARK: - Profile State (immutable after init)

static NSUUID *gSpoofedIDFV = nil;
// HuntX 3.8.20: spoof_battery=false -> battery hooks return the real device values.
static BOOL gSpoofBattery = YES;

static double gBootTimeEpoch = 0.0;
static int32_t gBootTimeUsec = 0;

static double gSessionStartCFAbs = 0.0;
static double gBatterySessionStartLevel = 0.65;
static double gBatteryDriftPerHour = -0.06;
static NSInteger gBatteryStateMode = UIDeviceBatteryStateUnplugged;

static int64_t gDiskFreeOffsetBytes = 0;

static NSTimeZone *gOverrideTimeZone = nil;
static CFTimeZoneRef gOverrideCFTimeZone = NULL;

static NSLocale *gOverrideLocale = nil;
static CFLocaleRef gOverrideCFLocale = NULL;
static NSArray<NSString *> *gOverrideLanguages = nil;

static BOOL gIsolatePasteboard = YES;
static NSString *gContainerPasteboardName = nil;

// MARK: - Safe Swizzle Helpers

static void env_swizzle_instance(Class cls, SEL origSel, SEL swizSel) {
    if (!cls) return;
    Method origMethod = class_getInstanceMethod(cls, origSel);
    Method swizMethod = class_getInstanceMethod(cls, swizSel);
    if (origMethod && swizMethod) {
        method_exchangeImplementations(origMethod, swizMethod);
    }
}

static void env_swizzle_class(Class cls, SEL origSel, SEL swizSel) {
    if (!cls) return;
    Method origMethod = class_getClassMethod(cls, origSel);
    Method swizMethod = class_getClassMethod(cls, swizSel);
    if (origMethod && swizMethod) {
        method_exchangeImplementations(origMethod, swizMethod);
    }
}

// MARK: - Disk Space Adjustment Helper

static uint64_t env_adjust_free_space(uint64_t realFree, uint64_t totalSize, int64_t offset) {
    if (offset == 0) return realFree;
    const int64_t kMinFree = 256LL * 1024LL * 1024LL; // 256 MB
    int64_t candidate = (int64_t)realFree + offset;
    int64_t maxFree;
    if (totalSize > 2LL * 1024LL * 1024LL * 1024LL) {
        maxFree = (int64_t)totalSize - 2LL * 1024LL * 1024LL * 1024LL;
    } else {
        maxFree = (int64_t)realFree + 4LL * 1024LL * 1024LL * 1024LL;
    }
    if (maxFree < kMinFree) {
        return realFree;
    }
    if (candidate < kMinFree) candidate = kMinFree;
    if (candidate > maxFree) candidate = maxFree;
    return (uint64_t)candidate;
}

// MARK: - Boot Time Helper

static void env_fill_boottime(struct timeval *tv) {
    double now = CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970;
    double boot = gBootTimeEpoch;
    if (boot <= 0.0 || boot > now - 60.0) {
        boot = now - 86400.0;
    }
    tv->tv_sec = (time_t)boot;
    tv->tv_usec = gBootTimeUsec;
}

// MARK: - C Hooks (sysctl, sysctlbyname, statfs, CFTimeZone, CFLocale)

static int (*orig_sysctl)(int *name, u_int namelen, void *oldp, size_t *oldlenp, void *newp, size_t newlen) = sysctl;
static int (*orig_sysctlbyname)(const char *name, void *oldp, size_t *oldlenp, void *newp, size_t newlen) = sysctlbyname;
static int (*orig_statfs)(const char *path, struct statfs *buf) = statfs;

static CFTimeZoneRef (*orig_CFTimeZoneCopyDefault)(void) = CFTimeZoneCopyDefault;
static CFTimeZoneRef (*orig_CFTimeZoneCopySystem)(void) = CFTimeZoneCopySystem;
static CFLocaleRef (*orig_CFLocaleCopyCurrent)(void) = CFLocaleCopyCurrent;
static CFArrayRef (*orig_CFLocaleCopyPreferredLanguages)(void) = CFLocaleCopyPreferredLanguages;

static int hook_sysctl(int *name, u_int namelen, void *oldp, size_t *oldlenp, void *newp, size_t newlen) {
    int ret = orig_sysctl(name, namelen, oldp, oldlenp, newp, newlen);
    if (ret == 0 && gBootTimeEpoch > 0.0 && name != NULL && namelen >= 2 &&
        name[0] == CTL_KERN && name[1] == KERN_BOOTTIME) {
        if (oldp != NULL && oldlenp != NULL && *oldlenp >= sizeof(struct timeval)) {
            struct timeval tv;
            env_fill_boottime(&tv);
            memcpy(oldp, &tv, sizeof(struct timeval));
            *oldlenp = sizeof(struct timeval);
        }
    }
    return ret;
}

static int hook_sysctlbyname(const char *name, void *oldp, size_t *oldlenp, void *newp, size_t newlen) {
    int ret = orig_sysctlbyname(name, oldp, oldlenp, newp, newlen);
    if (ret == 0 && gBootTimeEpoch > 0.0 && name != NULL && strcmp(name, "kern.boottime") == 0) {
        if (oldp != NULL && oldlenp != NULL && *oldlenp >= sizeof(struct timeval)) {
            struct timeval tv;
            env_fill_boottime(&tv);
            memcpy(oldp, &tv, sizeof(struct timeval));
            *oldlenp = sizeof(struct timeval);
        }
    }
    return ret;
}

static int hook_statfs(const char *path, struct statfs *buf) {
    int ret = orig_statfs(path, buf);
    if (ret == 0 && gDiskFreeOffsetBytes != 0 && buf != NULL && buf->f_bsize > 0) {
        uint64_t bsize = (uint64_t)buf->f_bsize;
        uint64_t total = (uint64_t)buf->f_blocks * bsize;
        uint64_t realFree = (uint64_t)buf->f_bavail * bsize;
        uint64_t adjFree = env_adjust_free_space(realFree, total, gDiskFreeOffsetBytes);
        uint64_t adjBlocks = adjFree / bsize;
        buf->f_bavail = adjBlocks;
        buf->f_bfree = adjBlocks;
    }
    return ret;
}

static CFTimeZoneRef hook_CFTimeZoneCopyDefault(void) {
    if (gOverrideCFTimeZone != NULL) {
        return (CFTimeZoneRef)CFRetain(gOverrideCFTimeZone);
    }
    return orig_CFTimeZoneCopyDefault();
}

static CFTimeZoneRef hook_CFTimeZoneCopySystem(void) {
    if (gOverrideCFTimeZone != NULL) {
        return (CFTimeZoneRef)CFRetain(gOverrideCFTimeZone);
    }
    return orig_CFTimeZoneCopySystem();
}

static CFLocaleRef hook_CFLocaleCopyCurrent(void) {
    if (gOverrideCFLocale != NULL) {
        return (CFLocaleRef)CFRetain(gOverrideCFLocale);
    }
    return orig_CFLocaleCopyCurrent();
}

static CFArrayRef hook_CFLocaleCopyPreferredLanguages(void) {
    if (gOverrideLanguages != nil) {
        return (CFArrayRef)CFRetain((__bridge CFArrayRef)gOverrideLanguages);
    }
    return orig_CFLocaleCopyPreferredLanguages();
}

// MARK: - ObjC Category Hooks

@implementation UIDevice (HuntXEnvProfile)

- (nullable NSUUID *)huntx_env_identifierForVendor {
    if (gSpoofedIDFV) {
        return gSpoofedIDFV;
    }
    return [self huntx_env_identifierForVendor];
}

- (float)huntx_env_batteryLevel {
    if (!gSpoofBattery || !self.isBatteryMonitoringEnabled) {
        return [self huntx_env_batteryLevel];
    }
    double elapsedHours = (CFAbsoluteTimeGetCurrent() - gSessionStartCFAbs) / 3600.0;
    if (elapsedHours < 0.0) elapsedHours = 0.0;
    double level = gBatterySessionStartLevel + elapsedHours * gBatteryDriftPerHour;
    if (level < 0.12) level = 0.12;
    if (level > 0.96) level = 0.96;
    return floorf((float)level * 100.0f + 0.5f) / 100.0f;
}

- (UIDeviceBatteryState)huntx_env_batteryState {
    if (!gSpoofBattery || !self.isBatteryMonitoringEnabled) {
        return [self huntx_env_batteryState];
    }
    return (UIDeviceBatteryState)gBatteryStateMode;
}

@end

@implementation NSProcessInfo (HuntXEnvProfile)

- (NSTimeInterval)huntx_env_systemUptime {
    if (gBootTimeEpoch > 0.0) {
        double now = CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970;
        double uptime = now - gBootTimeEpoch;
        if (uptime >= 60.0) {
            return uptime;
        }
    }
    return [self huntx_env_systemUptime];
}

@end

@implementation NSTimeZone (HuntXEnvProfile)

+ (NSTimeZone *)huntx_env_defaultTimeZone {
    if (gOverrideTimeZone) {
        return gOverrideTimeZone;
    }
    return [self huntx_env_defaultTimeZone];
}

+ (NSTimeZone *)huntx_env_systemTimeZone {
    if (gOverrideTimeZone) {
        return gOverrideTimeZone;
    }
    return [self huntx_env_systemTimeZone];
}

+ (NSTimeZone *)huntx_env_localTimeZone {
    if (gOverrideTimeZone) {
        return gOverrideTimeZone;
    }
    return [self huntx_env_localTimeZone];
}

@end

@implementation NSLocale (HuntXEnvProfile)

+ (NSLocale *)huntx_env_currentLocale {
    if (gOverrideLocale) {
        return gOverrideLocale;
    }
    return [self huntx_env_currentLocale];
}

+ (NSLocale *)huntx_env_autoupdatingCurrentLocale {
    if (gOverrideLocale) {
        return gOverrideLocale;
    }
    return [self huntx_env_autoupdatingCurrentLocale];
}

+ (NSArray<NSString *> *)huntx_env_preferredLanguages {
    if (gOverrideLanguages) {
        return gOverrideLanguages;
    }
    return [self huntx_env_preferredLanguages];
}

@end

@implementation NSFileManager (HuntXEnvProfile)

- (nullable NSDictionary<NSFileAttributeKey, id> *)huntx_env_attributesOfFileSystemForPath:(NSString *)path error:(NSError * _Nullable __autoreleasing *)error {
    NSDictionary<NSFileAttributeKey, id> *attrs = [self huntx_env_attributesOfFileSystemForPath:path error:error];
    if (!attrs || gDiskFreeOffsetBytes == 0) {
        return attrs;
    }
    NSNumber *freeNum = attrs[NSFileSystemFreeSize];
    if (!freeNum) {
        return attrs;
    }
    uint64_t realFree = [freeNum unsignedLongLongValue];
    uint64_t totalSize = [attrs[NSFileSystemSize] unsignedLongLongValue];
    uint64_t adjFree = env_adjust_free_space(realFree, totalSize, gDiskFreeOffsetBytes);
    NSMutableDictionary<NSFileAttributeKey, id> *mutable = [attrs mutableCopy];
    mutable[NSFileSystemFreeSize] = @(adjFree);
    return mutable;
}

@end

static BOOL env_is_volume_avail_key(NSURLResourceKey key) {
    if (!key) return NO;
    if ([key isEqualToString:NSURLVolumeAvailableCapacityKey]) return YES;
    if ([key isEqualToString:NSURLVolumeAvailableCapacityForImportantUsageKey]) return YES;
    if ([key isEqualToString:NSURLVolumeAvailableCapacityForOpportunisticUsageKey]) return YES;
    return NO;
}

@implementation NSURL (HuntXEnvProfile)

- (BOOL)huntx_env_getResourceValue:(out id _Nullable * _Nonnull)value forKey:(NSURLResourceKey)key error:(out NSError * _Nullable * _Nullable)error {
    BOOL ok = [self huntx_env_getResourceValue:value forKey:key error:error];
    if (ok && gDiskFreeOffsetBytes != 0 && value != NULL && *value != nil &&
        env_is_volume_avail_key(key) && [*value isKindOfClass:[NSNumber class]]) {
        uint64_t realFree = [(NSNumber *)(*value) unsignedLongLongValue];
        id totalObj = nil;
        uint64_t totalSize = 0;
        if ([self huntx_env_getResourceValue:&totalObj forKey:NSURLVolumeTotalCapacityKey error:nil] &&
            [totalObj isKindOfClass:[NSNumber class]]) {
            totalSize = [(NSNumber *)totalObj unsignedLongLongValue];
        }
        uint64_t adjFree = env_adjust_free_space(realFree, totalSize, gDiskFreeOffsetBytes);
        *value = @(adjFree);
    }
    return ok;
}

- (nullable NSDictionary<NSURLResourceKey, id> *)huntx_env_resourceValuesForKeys:(NSArray<NSURLResourceKey> *)keys error:(NSError * _Nullable * _Nullable)error {
    NSDictionary<NSURLResourceKey, id> *vals = [self huntx_env_resourceValuesForKeys:keys error:error];
    if (!vals || gDiskFreeOffsetBytes == 0) {
        return vals;
    }
    BOOL hasAvail = NO;
    for (NSURLResourceKey k in vals) {
        if (env_is_volume_avail_key(k)) {
            hasAvail = YES;
            break;
        }
    }
    if (!hasAvail) {
        return vals;
    }
    uint64_t totalSize = 0;
    NSNumber *totalNum = vals[NSURLVolumeTotalCapacityKey];
    if ([totalNum isKindOfClass:[NSNumber class]]) {
        totalSize = [totalNum unsignedLongLongValue];
    } else {
        id totalObj = nil;
        if ([self huntx_env_getResourceValue:&totalObj forKey:NSURLVolumeTotalCapacityKey error:nil] &&
            [totalObj isKindOfClass:[NSNumber class]]) {
            totalSize = [(NSNumber *)totalObj unsignedLongLongValue];
        }
    }
    NSMutableDictionary<NSURLResourceKey, id> *mutable = [vals mutableCopy];
    for (NSURLResourceKey k in vals) {
        if (env_is_volume_avail_key(k) && [vals[k] isKindOfClass:[NSNumber class]]) {
            uint64_t realFree = [(NSNumber *)vals[k] unsignedLongLongValue];
            mutable[k] = @(env_adjust_free_space(realFree, totalSize, gDiskFreeOffsetBytes));
        }
    }
    return mutable;
}

@end

@implementation UIPasteboard (HuntXEnvProfile)

+ (UIPasteboard *)huntx_env_generalPasteboard {
    if (gIsolatePasteboard && gContainerPasteboardName.length > 0) {
        UIPasteboard *pb = [UIPasteboard pasteboardWithName:gContainerPasteboardName create:YES];
        if (pb) {
            return pb;
        }
    }
    return [self huntx_env_generalPasteboard];
}

@end

// MARK: - Lazy Profile Generation

static double env_random_unit(void) {
    return (double)arc4random() / (double)UINT32_MAX;
}

static NSDictionary *env_generate_default_profile(NSString * _Nullable existingIDFV) {
    double now = CFAbsoluteTimeGetCurrent() + kCFAbsoluteTimeIntervalSince1970;
    NSString *idfv = (existingIDFV.length > 0) ? existingIDFV : [NSUUID UUID].UUIDString;

    // Plausible boot time: 1 to 14 days ago
    double daysAgo = 1.0 + env_random_unit() * 13.0;
    double bootTimeEpoch = now - daysAgo * 86400.0;

    // Battery: 28%..89%, 75% unplugged / 25% charging
    double batteryBaseLevel = 0.28 + env_random_unit() * 0.61;
    NSInteger batteryStateMode = (arc4random_uniform(4) == 0) ? UIDeviceBatteryStateCharging : UIDeviceBatteryStateUnplugged;
    double batteryDriftPerHour = (batteryStateMode == UIDeviceBatteryStateCharging)
        ? (0.08 + env_random_unit() * 0.10)
        : -(0.04 + env_random_unit() * 0.05);

    // Disk free offset: -4 GB .. +4 GB (excluding near-zero)
    int64_t magBytes = (int64_t)((256.0 + env_random_unit() * (4096.0 - 256.0)) * 1024.0 * 1024.0);
    int64_t diskFreeOffsetBytes = (arc4random_uniform(2) == 0) ? -magBytes : magBytes;

    return @{
        @"idfv": idfv,
        @"bootTimeEpoch": @(bootTimeEpoch),
        @"batteryBaseLevel": @(batteryBaseLevel),
        @"batteryStateMode": @(batteryStateMode),
        @"batteryDriftPerHour": @(batteryDriftPerHour),
        @"diskFreeOffsetBytes": @(diskFreeOffsetBytes),
        @"timezone": @"",
        @"locale": @"",
        @"language": @"",
        @"region": @"",
        @"isolatePasteboard": @(YES),
        @"motionNoise": @(NO),
        @"motionSeed": @(arc4random()),
        @"motionAmplitude": @(0.75 + env_random_unit() * 0.60),
        @"motionPitchDeg": @(32.0 + env_random_unit() * 26.0),
        @"motionRollDeg": @(-8.0 + env_random_unit() * 16.0),
        @"brightnessBase": @(0.35 + env_random_unit() * 0.47),
        @"volumeBase": @(0.22 + env_random_unit() * 0.54),
        @"audioRoute": @"",
        @"networkType": @"",
        @"maskLC": @(NO),
        @"createdAt": @(now)
    };
}

// MARK: - Entry Point (called from LCBootstrap.m in guest process only)

void EnvProfileGuestHooksInit(NSString *containerInfoPath, NSString *containerUUID) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSDictionary *infoDict = [NSUserDefaults guestContainerInfo];
        if (!infoDict && containerInfoPath.length > 0) {
            infoDict = [NSDictionary dictionaryWithContentsOfFile:containerInfoPath];
        }

        NSDictionary *profile = [infoDict[@"envProfile"] isKindOfClass:[NSDictionary class]] ? infoDict[@"envProfile"] : nil;

        // Lazily generate and persist envProfile for existing containers
        if (!profile) {
            NSString *existingIDFV = [infoDict[@"spoofedIdentifierForVendor"] isKindOfClass:[NSString class]]
                ? infoDict[@"spoofedIdentifierForVendor"]
                : nil;
            profile = env_generate_default_profile(existingIDFV);
            if (containerInfoPath.length > 0) {
                NSMutableDictionary *mutableInfo = infoDict ? [infoDict mutableCopy] : [NSMutableDictionary dictionary];
                mutableInfo[@"envProfile"] = profile;
                mutableInfo[@"spoofIdentifierForVendor"] = @(YES);
                mutableInfo[@"spoofedIdentifierForVendor"] = profile[@"idfv"];
                [mutableInfo writeBinToFile:containerInfoPath atomically:YES];
            }
        }

        // 1. IDFV (spoofIDFV=false -> real identifierForVendor)
        BOOL spoofIDFV = [profile[@"spoofIDFV"] isKindOfClass:[NSNumber class]] ? [profile[@"spoofIDFV"] boolValue] : YES;
        NSString *idfvStr = [profile[@"idfv"] isKindOfClass:[NSString class]] ? profile[@"idfv"] : nil;
        if (idfvStr.length == 0 && [infoDict[@"spoofedIdentifierForVendor"] isKindOfClass:[NSString class]]) {
            idfvStr = infoDict[@"spoofedIdentifierForVendor"];
        }
        if (spoofIDFV && idfvStr.length > 0) {
            NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:idfvStr];
            if (uuid) {
                gSpoofedIDFV = uuid;
                IDFVHookInit(uuid);
                env_swizzle_instance([UIDevice class], @selector(identifierForVendor), @selector(huntx_env_identifierForVendor));
            }
        }

        // 2. Boot time & uptime
        // spoofBootTime=false -> real kern.boottime / systemUptime
        BOOL spoofBoot = [profile[@"spoofBootTime"] isKindOfClass:[NSNumber class]] ? [profile[@"spoofBootTime"] boolValue] : YES;
        NSNumber *bootNum = [profile[@"bootTimeEpoch"] isKindOfClass:[NSNumber class]] ? profile[@"bootTimeEpoch"] : nil;
        if (spoofBoot && bootNum && bootNum.doubleValue > 0.0) {
            gBootTimeEpoch = bootNum.doubleValue;
            // Deterministic microsecond component from fractional part
            double frac = gBootTimeEpoch - floor(gBootTimeEpoch);
            gBootTimeUsec = (int32_t)(frac * 1000000.0);
            if (gBootTimeUsec < 0 || gBootTimeUsec >= 1000000) gBootTimeUsec = 123456;

            litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, sysctl, hook_sysctl, nil);
            litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, sysctlbyname, hook_sysctlbyname, nil);

            env_swizzle_instance([NSProcessInfo class], @selector(systemUptime), @selector(huntx_env_systemUptime));
            Class swiftProcessInfo = NSClassFromString(@"_NSSwiftProcessInfo");
            if (swiftProcessInfo && swiftProcessInfo != [NSProcessInfo class]) {
                Method swiftMethod = class_getInstanceMethod(swiftProcessInfo, @selector(systemUptime));
                Method baseMethod = class_getInstanceMethod([NSProcessInfo class], @selector(systemUptime));
                if (swiftMethod && baseMethod && swiftMethod != baseMethod) {
                    method_setImplementation(swiftMethod, method_getImplementation(baseMethod));
                }
            }
        }

        // 3. Battery (spoofBattery=false -> hooks installed but pass through real values)
        gSpoofBattery = [profile[@"spoofBattery"] isKindOfClass:[NSNumber class]] ? [profile[@"spoofBattery"] boolValue] : YES;
        gSessionStartCFAbs = CFAbsoluteTimeGetCurrent();
        double baseLevel = [profile[@"batteryBaseLevel"] isKindOfClass:[NSNumber class]]
            ? [profile[@"batteryBaseLevel"] doubleValue] : 0.64;
        // Slight per-session jitter (+/- 3%) so successive launches look natural
        double jitter = (env_random_unit() - 0.5) * 0.06;
        double startLevel = baseLevel + jitter;
        if (startLevel < 0.18) startLevel = 0.18;
        if (startLevel > 0.94) startLevel = 0.94;
        gBatterySessionStartLevel = startLevel;

        NSInteger mode = [profile[@"batteryStateMode"] isKindOfClass:[NSNumber class]]
            ? [profile[@"batteryStateMode"] integerValue] : UIDeviceBatteryStateUnplugged;
        if (mode != UIDeviceBatteryStateUnplugged && mode != UIDeviceBatteryStateCharging) {
            mode = UIDeviceBatteryStateUnplugged;
        }
        gBatteryStateMode = mode;

        double drift = [profile[@"batteryDriftPerHour"] isKindOfClass:[NSNumber class]]
            ? [profile[@"batteryDriftPerHour"] doubleValue]
            : (mode == UIDeviceBatteryStateCharging ? 0.12 : -0.06);
        gBatteryDriftPerHour = drift;

        env_swizzle_instance([UIDevice class], @selector(batteryLevel), @selector(huntx_env_batteryLevel));
        env_swizzle_instance([UIDevice class], @selector(batteryState), @selector(huntx_env_batteryState));

        // 4. Optional Timezone override
        NSString *tzName = [profile[@"timezone"] isKindOfClass:[NSString class]]
            ? [profile[@"timezone"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
            : @"";
        if (tzName.length > 0) {
            NSTimeZone *tz = [NSTimeZone timeZoneWithName:tzName];
            if (tz) {
                gOverrideTimeZone = tz;
                gOverrideCFTimeZone = CFTimeZoneCreateWithName(kCFAllocatorDefault, (__bridge CFStringRef)tzName, true);
                setenv("TZ", tzName.UTF8String, 1);
                tzset();
                env_swizzle_class([NSTimeZone class], @selector(defaultTimeZone), @selector(huntx_env_defaultTimeZone));
                env_swizzle_class([NSTimeZone class], @selector(systemTimeZone), @selector(huntx_env_systemTimeZone));
                env_swizzle_class([NSTimeZone class], @selector(localTimeZone), @selector(huntx_env_localTimeZone));
                if (gOverrideCFTimeZone != NULL) {
                    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, CFTimeZoneCopyDefault, hook_CFTimeZoneCopyDefault, nil);
                    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, CFTimeZoneCopySystem, hook_CFTimeZoneCopySystem, nil);
                }
            }
        }

        // 5. Optional Locale / Language / Region override
        NSString *localeStr = [profile[@"locale"] isKindOfClass:[NSString class]]
            ? [profile[@"locale"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
            : @"";
        NSString *langStr = [profile[@"language"] isKindOfClass:[NSString class]]
            ? [profile[@"language"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
            : @"";
        NSString *regionStr = [profile[@"region"] isKindOfClass:[NSString class]]
            ? [profile[@"region"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
            : @"";

        if (localeStr.length > 0 || langStr.length > 0 || regionStr.length > 0) {
            NSString *effectiveLocaleId = localeStr;
            if (effectiveLocaleId.length == 0) {
                NSString *baseLang = langStr.length > 0 ? langStr : ([NSLocale preferredLanguages].firstObject ?: @"en");
                // Strip any existing region suffix if we are applying an explicit region
                if (regionStr.length > 0) {
                    NSArray<NSString *> *parts = [baseLang componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"-_"]];
                    NSString *langCode = parts.firstObject.length > 0 ? parts.firstObject : @"en";
                    effectiveLocaleId = [NSString stringWithFormat:@"%@_%@", langCode, regionStr.uppercaseString];
                } else {
                    effectiveLocaleId = [baseLang stringByReplacingOccurrencesOfString:@"-" withString:@"_"];
                }
            }

            if (effectiveLocaleId.length > 0) {
                gOverrideLocale = [NSLocale localeWithLocaleIdentifier:effectiveLocaleId];
                gOverrideCFLocale = CFLocaleCreate(kCFAllocatorDefault, (__bridge CFStringRef)effectiveLocaleId);
            }

            if (langStr.length > 0) {
                gOverrideLanguages = @[langStr];
            } else if (effectiveLocaleId.length > 0) {
                NSString *bcp47 = [effectiveLocaleId stringByReplacingOccurrencesOfString:@"_" withString:@"-"];
                gOverrideLanguages = @[bcp47];
            }

            if (gOverrideLocale) {
                env_swizzle_class([NSLocale class], @selector(currentLocale), @selector(huntx_env_currentLocale));
                env_swizzle_class([NSLocale class], @selector(autoupdatingCurrentLocale), @selector(huntx_env_autoupdatingCurrentLocale));
                if (gOverrideCFLocale != NULL) {
                    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, CFLocaleCopyCurrent, hook_CFLocaleCopyCurrent, nil);
                }
            }
            if (gOverrideLanguages) {
                env_swizzle_class([NSLocale class], @selector(preferredLanguages), @selector(huntx_env_preferredLanguages));
                litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, CFLocaleCopyPreferredLanguages, hook_CFLocaleCopyPreferredLanguages, nil);
            }
        }

        // 6. Free disk space offset
        NSNumber *diskNum = [profile[@"diskFreeOffsetBytes"] isKindOfClass:[NSNumber class]]
            ? profile[@"diskFreeOffsetBytes"] : nil;
        if (diskNum && diskNum.longLongValue != 0) {
            gDiskFreeOffsetBytes = diskNum.longLongValue;
            env_swizzle_instance([NSFileManager class],
                                 @selector(attributesOfFileSystemForPath:error:),
                                 @selector(huntx_env_attributesOfFileSystemForPath:error:));
            env_swizzle_instance([NSURL class],
                                 @selector(getResourceValue:forKey:error:),
                                 @selector(huntx_env_getResourceValue:forKey:error:));
            env_swizzle_instance([NSURL class],
                                 @selector(resourceValuesForKeys:error:),
                                 @selector(huntx_env_resourceValuesForKeys:error:));
            litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, statfs, hook_statfs, nil);
        }

        // 7. Isolated pasteboard per container
        BOOL isolatePB = [profile[@"isolatePasteboard"] isKindOfClass:[NSNumber class]]
            ? [profile[@"isolatePasteboard"] boolValue]
            : YES;
        if (isolatePB && containerUUID.length > 0) {
            gIsolatePasteboard = YES;
            gContainerPasteboardName = [NSString stringWithFormat:@"huntx.pb.%@", containerUUID];
            env_swizzle_class([UIPasteboard class], @selector(generalPasteboard), @selector(huntx_env_generalPasteboard));
        } else {
            gIsolatePasteboard = NO;
        }

        // 8. CoreMotion hand-held synthesis & tremor
        EnvProfileMotionHooksInit(profile);

        // 9. Brightness, audio volume/route, network reachability/radio, maskLC config
        EnvProfileMediaNetHooksInit(profile);
    });
}
