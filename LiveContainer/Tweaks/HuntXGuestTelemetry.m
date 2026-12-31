//
//  HuntXGuestTelemetry.m
//  LiveContainer
//
//  HuntX: телеметрия гостя (аккаунт, клавиатура, тосты, плеер, heartbeat, introspect).
//

#import "HuntXGuestTelemetry.h"
#import "HuntXGuestModals.h"
#import "utils.h"
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <unistd.h>
#import <string.h>
#import <math.h>
#import <stdatomic.h>

typedef id (*HXTMMsgSendId)(id, SEL);
typedef BOOL (*HXTMMsgSendBool)(id, SEL);

static NSNumber *HXTMRound2(double v) {
    if (!isfinite(v)) return @(0);
    return @(((double)llround(v * 100.0)) / 100.0);
}

static NSString *HXTMClip(id obj, NSUInteger maxLen) {
    if (![obj isKindOfClass:[NSString class]]) return nil;
    NSString *s = (NSString *)obj;
    if (s.length == 0) return nil;
    if (s.length <= maxLen) return [s copy];
    NSRange r = [s rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, maxLen)];
    return [s substringWithRange:r];
}

static NSString *HXTMStringOrNumber(id obj, NSUInteger maxLen) {
    if ([obj isKindOfClass:[NSString class]]) return HXTMClip(obj, maxLen);
    if ([obj isKindOfClass:[NSNumber class]]) {
        NSString *s = [(NSNumber *)obj stringValue];
        return HXTMClip(s, maxLen);
    }
    return nil;
}

static BOOL HXTMIsSensitiveKey(NSString *key) {
    if (![key isKindOfClass:[NSString class]]) return YES;
    NSString *low = [key lowercaseString];
    static NSArray<NSString *> *blocked = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        blocked = @[@"token", @"session", @"cookie", @"secret", @"password", @"passwd",
                    @"auth", @"credential", @"keychain", @"jwt", @"bearer", @"csrf", @"sig"];
    });
    for (NSString *word in blocked) {
        if ([low rangeOfString:word].location != NSNotFound) return YES;
    }
    return NO;
}

// Безопасный вызов 0-аргументного ObjC-метода, возвращающего объект (return type '@').
__attribute__((unused)) static id HXTMSafeCallId(id target, const char *selName) {
    if (!target || !selName) return nil;
    @try {
        SEL sel = sel_registerName(selName);
        if (![target respondsToSelector:sel]) return nil;
        Class cls = object_getClass(target);
        Method m = class_getInstanceMethod(cls, sel);
        if (!m || method_getNumberOfArguments(m) != 2) return nil;
        char *ret = method_copyReturnType(m);
        BOOL isObj = (ret && ret[0] == '@');
        if (ret) free(ret);
        if (!isObj) return nil;
        return ((HXTMMsgSendId)objc_msgSend)(target, sel);
    } @catch (NSException *e) {
        return nil;
    }
}

// Безопасный вызов 0-аргументного ObjC-метода, возвращающего BOOL / целое.
__attribute__((unused)) static NSNumber *HXTMSafeCallBool(id target, const char *selName) {
    if (!target || !selName) return nil;
    @try {
        SEL sel = sel_registerName(selName);
        if (![target respondsToSelector:sel]) return nil;
        Class cls = object_getClass(target);
        Method m = class_getInstanceMethod(cls, sel);
        if (!m || method_getNumberOfArguments(m) != 2) return nil;
        char *ret = method_copyReturnType(m);
        BOOL ok = (ret && (ret[0] == 'B' || ret[0] == 'c'));
        if (ret) free(ret);
        if (!ok) return nil;
        BOOL v = ((HXTMMsgSendBool)objc_msgSend)(target, sel);
        return @(v);
    } @catch (NSException *e) {
        return nil;
    }
}

#pragma mark - 0. Runtime flags (hun116)

// Флаги телеметрии гостя: <App Group>/LiveContainer/HuntXGuestTree/guest_flags.json.
// Пишет мост (POST /guest/flags), гость перечитывает по mtime не чаще раза в секунду на poll-очереди.
// Неизвестные ключи игнорируются, битый JSON или нет файла -> дефолты.

static NSDictionary<NSString *, NSNumber *> *HXFLDefaults(void) {
    static NSDictionary<NSString *, NSNumber *> *defs = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        defs = @{
            @"tree_account": @YES,
            @"account_runtime": @NO,
            @"player": @YES,
            @"player_avplayer": @YES,
            @"player_progressbar": @YES,
            @"player_ttplayer_layers": @NO,
            @"player_model_getters": @NO,
            @"toasts": @YES,
            @"keyboard": @YES,
            @"heartbeat": @YES,
            @"modals": @YES,
            @"introspect": @NO,
            // hun117
            @"tree_hit_test": @YES,
            @"tree_text_inputs": @YES,
            @"tree_when_keyboard": @YES,
            @"tree_budget_ms": @120
        };
    });
    return defs;
}

static NSArray<NSString *> *HXFLStartupKeys(void) {
    return @[@"toasts", @"modals", @"keyboard", @"heartbeat"];
}

static NSObject *gHXFLLock = nil;
static NSDictionary<NSString *, NSNumber *> *gHXFLFlags = nil;   // действующие значения
static NSDictionary<NSString *, NSNumber *> *gHXFLStartup = nil; // значения на момент старта гостя
static double gHXFLTs = 0.0;          // mtime файла (0 — файла нет)
static double gHXFLLastCheck = 0.0;
static NSString *gHXFLDir = nil;
static BOOL gHXFLStartupDone = NO;

// hun117: зеркало флага toasts без лока — читается в свизле didMoveToWindow на каждый view.
static _Atomic int gHXToastsOnFast = 1;

static BOOL HXFLIsIntKey(NSString *key) {
    return [key isEqualToString:@"tree_budget_ms"];
}

/// Числовой флаг: 0 = без лимита, иначе 10..5000 мс.
static NSNumber *HXFLCoerceInt(id v) {
    double d = 0.0;
    if ([v isKindOfClass:[NSNumber class]]) d = [(NSNumber *)v doubleValue];
    else if ([v isKindOfClass:[NSString class]]) d = [(NSString *)v doubleValue];
    else return nil;
    if (!isfinite(d)) return nil;
    long n = lround(d);
    if (n < 0) return nil;
    if (n > 0 && n < 10) n = 10;
    if (n > 5000) n = 5000;
    return @(n);
}

static void HXFLUpdateFastMirrors(NSDictionary *flags) {
    NSNumber *tv = flags[@"toasts"];
    atomic_store_explicit(&gHXToastsOnFast, (tv ? [tv boolValue] : YES) ? 1 : 0, memory_order_relaxed);
}

static void HXFLEnsureLock(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ gHXFLLock = [NSObject new]; });
}

static NSNumber *HXFLCoerceBool(id v) {
    if ([v isKindOfClass:[NSNumber class]]) return @([(NSNumber *)v boolValue]);
    if ([v isKindOfClass:[NSString class]]) {
        NSString *s = [[(NSString *)v lowercaseString] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if ([s isEqualToString:@"1"] || [s isEqualToString:@"true"] || [s isEqualToString:@"yes"] || [s isEqualToString:@"on"]) return @YES;
        if ([s isEqualToString:@"0"] || [s isEqualToString:@"false"] || [s isEqualToString:@"no"] || [s isEqualToString:@"off"]) return @NO;
    }
    return nil;
}

/// Читает файл и накладывает известные ключи на дефолты. exists/tsOut — про файл.
static NSDictionary<NSString *, NSNumber *> *HXFLReadFile(NSString *dir, BOOL *existsOut, double *tsOut, BOOL *brokenOut) {
    NSMutableDictionary<NSString *, NSNumber *> *flags = [HXFLDefaults() mutableCopy];
    if (existsOut) *existsOut = NO;
    if (tsOut) *tsOut = 0.0;
    if (brokenOut) *brokenOut = NO;
    if (!dir.length) return flags;
    @try {
        NSString *path = [dir stringByAppendingPathComponent:@"guest_flags.json"];
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:path]) return flags;
        if (existsOut) *existsOut = YES;
        NSDate *mod = [[fm attributesOfItemAtPath:path error:nil] fileModificationDate];
        if (tsOut && mod) *tsOut = [mod timeIntervalSince1970];
        NSData *data = [NSData dataWithContentsOfFile:path];
        id obj = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (![obj isKindOfClass:[NSDictionary class]]) {
            if (brokenOut) *brokenOut = YES;
            return flags;
        }
        NSDictionary *d = (NSDictionary *)obj;
        // Допускаем и обёртку {"flags": {...}}.
        if ([d[@"flags"] isKindOfClass:[NSDictionary class]]) d = d[@"flags"];
        for (NSString *key in HXFLDefaults()) {
            if (HXFLIsIntKey(key)) {
                NSNumber *iv = HXFLCoerceInt(d[key]);
                if (iv) flags[key] = iv;
                continue;
            }
            NSNumber *b = HXFLCoerceBool(d[key]);
            if (b) flags[key] = b;
        }
    } @catch (NSException *e) {
        if (brokenOut) *brokenOut = YES;
        return [HXFLDefaults() mutableCopy];
    }
    return flags;
}

void HuntXGuestFlagsReload(NSString *ipcDirectory, BOOL force) {
    HXFLEnsureLock();
    double now = [[NSDate date] timeIntervalSince1970];
    @synchronized (gHXFLLock) {
        if (ipcDirectory.length) gHXFLDir = [ipcDirectory copy];
        if (!force && gHXFLFlags && (now - gHXFLLastCheck) < 1.0) return;
        gHXFLLastCheck = now;
    }
    NSString *dir = nil;
    @synchronized (gHXFLLock) { dir = gHXFLDir; }
    BOOL exists = NO;
    double ts = 0.0;
    NSDictionary *flags = HXFLReadFile(dir, &exists, &ts, NULL);
    HXFLUpdateFastMirrors(flags);
    @synchronized (gHXFLLock) {
        gHXFLFlags = [flags copy];
        gHXFLTs = ts;
        if (!gHXFLStartup) gHXFLStartup = [flags copy];
    }
}

void HuntXGuestFlagsStartup(NSString *ipcDirectory) {
    HuntXGuestFlagsReload(ipcDirectory, YES);
    HXFLEnsureLock();
    @synchronized (gHXFLLock) {
        gHXFLStartupDone = YES;
        if (!gHXFLStartup) gHXFLStartup = [HXFLDefaults() copy];
    }
}

BOOL HuntXGuestFlag(NSString *name) {
    if (![name isKindOfClass:[NSString class]]) return NO;
    HXFLEnsureLock();
    NSNumber *v = nil;
    @synchronized (gHXFLLock) {
        v = gHXFLFlags[name];
    }
    if (!v) v = HXFLDefaults()[name];
    return v ? [v boolValue] : NO;
}

/// Значение флага на момент старта гостя (для хуков, которые ставятся только при запуске).
static BOOL HXFLStartupFlag(NSString *name) {
    HXFLEnsureLock();
    NSNumber *v = nil;
    @synchronized (gHXFLLock) {
        v = (gHXFLStartup ?: gHXFLFlags)[name];
    }
    if (!v) v = HXFLDefaults()[name];
    return v ? [v boolValue] : NO;
}

NSInteger HuntXGuestFlagInt(NSString *name) {
    if (![name isKindOfClass:[NSString class]]) return 0;
    HXFLEnsureLock();
    NSNumber *v = nil;
    @synchronized (gHXFLLock) {
        v = gHXFLFlags[name];
    }
    if (!v) v = HXFLDefaults()[name];
    return v ? [v integerValue] : 0;
}

NSDictionary *HuntXGuestFlagsSnapshot(void) {
    HXFLEnsureLock();
    NSDictionary *flags = nil;
    NSDictionary *startup = nil;
    double ts = 0.0;
    @synchronized (gHXFLLock) {
        flags = gHXFLFlags;
        startup = gHXFLStartup;
        ts = gHXFLTs;
    }
    if (!flags) flags = HXFLDefaults();
    NSMutableArray *pending = [NSMutableArray array];
    if (startup) {
        for (NSString *k in HXFLStartupKeys()) {
            if ([flags[k] boolValue] != [startup[k] boolValue]) [pending addObject:k];
        }
    }
    return @{
        @"flags": flags,
        @"flags_ts": @(ts),
        @"flags_startup": startup ?: flags,
        @"restart_required": pending
    };
}

static NSDictionary *HXFLHostPayload(NSString *dir) {
    BOOL exists = NO;
    double ts = 0.0;
    BOOL broken = NO;
    NSDictionary *flags = HXFLReadFile(dir, &exists, &ts, &broken);
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    out[@"ok"] = @YES;
    out[@"flags"] = flags;
    out[@"defaults"] = HXFLDefaults();
    out[@"flags_ts"] = @(ts);
    out[@"file_exists"] = @(exists);
    if (broken) out[@"file_broken"] = @YES;
    out[@"startup_only"] = HXFLStartupKeys();
    out[@"restart_note"] = @"toasts/modals/keyboard/heartbeat: включение хука, выключенного при старте, действует после перезапуска слота; выключение действует сразу.";
    if (!dir.length) {
        out[@"ok"] = @NO;
        out[@"error"] = @"app_group_unavailable";
    }
    return out;
}

NSDictionary *HuntXGuestFlagsHostRead(NSString *ipcDirectory) {
    return HXFLHostPayload(ipcDirectory);
}

NSDictionary *HuntXGuestFlagsHostMerge(NSString *ipcDirectory, NSDictionary *partial) {
    if (!ipcDirectory.length) {
        return @{@"ok": @NO, @"error": @"app_group_unavailable", @"flags": HXFLDefaults(), @"defaults": HXFLDefaults()};
    }
    if (![partial isKindOfClass:[NSDictionary class]]) {
        return @{@"ok": @NO, @"error": @"bad_body", @"flags": HXFLDefaults(), @"defaults": HXFLDefaults()};
    }
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createDirectoryAtPath:ipcDirectory withIntermediateDirectories:YES attributes:nil error:nil];
        BOOL exists = NO;
        NSMutableDictionary *flags = [HXFLReadFile(ipcDirectory, &exists, NULL, NULL) mutableCopy];
        NSDictionary *src = partial;
        if ([partial[@"flags"] isKindOfClass:[NSDictionary class]]) src = partial[@"flags"];
        BOOL reset = [HXFLCoerceBool(partial[@"reset"]) boolValue];
        if (reset) flags = [HXFLDefaults() mutableCopy];
        NSMutableArray *applied = [NSMutableArray array];
        NSMutableArray *ignored = [NSMutableArray array];
        for (id key in src) {
            if (![key isKindOfClass:[NSString class]]) continue;
            if ([key isEqualToString:@"flags"] || [key isEqualToString:@"reset"]) continue;
            if (!HXFLDefaults()[key]) { [ignored addObject:key]; continue; }
            NSNumber *b = HXFLIsIntKey(key) ? HXFLCoerceInt(src[key]) : HXFLCoerceBool(src[key]);
            if (!b) { [ignored addObject:key]; continue; }
            flags[key] = b;
            [applied addObject:key];
        }
        NSData *data = [NSJSONSerialization dataWithJSONObject:flags options:NSJSONWritingPrettyPrinted error:nil];
        NSString *path = [ipcDirectory stringByAppendingPathComponent:@"guest_flags.json"];
        if (!data || ![data writeToFile:path options:NSDataWritingAtomic error:nil]) {
            NSMutableDictionary *fail = [HXFLHostPayload(ipcDirectory) mutableCopy];
            fail[@"ok"] = @NO;
            fail[@"error"] = @"write_failed";
            return fail;
        }
        NSMutableDictionary *out = [HXFLHostPayload(ipcDirectory) mutableCopy];
        out[@"applied"] = applied;
        out[@"ignored"] = ignored;
        out[@"reset"] = @(reset);
        return out;
    } @catch (NSException *e) {
        return @{@"ok": @NO, @"error": @"exception", @"flags": HXFLDefaults(), @"defaults": HXFLDefaults()};
    }
}

#pragma mark - 1. Account (best-effort)

// hun115: опрос синглтонов TikTok через runtime убран — вызов +sharedInstance/-currentUser
// у чужих классов на главном потоке ронял TikTok. Только NSUserDefaults, в фоне, с кешем.
static id HXTMAccountFromDefaults(void) {
    @try {
        // Запасной путь: NSUserDefaults (строго без секретов/токенов/сессий).
        NSDictionary *defs = [[NSUserDefaults standardUserDefaults] dictionaryRepresentation];
        NSString *uid = nil;
        NSString *handle = nil;
        NSString *nickname = nil;
        NSNumber *loggedIn = nil;
        for (NSString *key in defs) {
            if (HXTMIsSensitiveKey(key)) continue;
            NSString *low = [key lowercaseString];
            id val = defs[key];
            if (!handle && ([low rangeOfString:@"uniqueid"].location != NSNotFound ||
                            [low rangeOfString:@"unique_id"].location != NSNotFound)) {
                handle = HXTMStringOrNumber(val, 64);
            } else if (!uid && ([low rangeOfString:@"user_id"].location != NSNotFound ||
                                [low rangeOfString:@"userid"].location != NSNotFound)) {
                uid = HXTMStringOrNumber(val, 64);
            } else if (!nickname && ([low rangeOfString:@"nickname"].location != NSNotFound ||
                                     [low rangeOfString:@"nick_name"].location != NSNotFound)) {
                nickname = HXTMStringOrNumber(val, 100);
            } else if (!loggedIn && ([low rangeOfString:@"is_login"].location != NSNotFound ||
                                     [low rangeOfString:@"islogin"].location != NSNotFound)) {
                if ([val isKindOfClass:[NSNumber class]]) loggedIn = @([(NSNumber *)val boolValue]);
            }
        }
        if (uid.length || handle.length || nickname.length || loggedIn) {
            return @{
                @"logged_in": loggedIn ?: (id)[NSNull null],
                @"uid": uid ?: (id)[NSNull null],
                @"handle": handle ?: (id)[NSNull null],
                @"nickname": nickname ?: (id)[NSNull null],
                @"source": @"userdefaults"
            };
        }
    } @catch (NSException *e) {
    }
    return [NSNull null];
}

// hun116: старый runtime-опрос аккаунта, возвращён под флагом account_runtime (off). Выполняется только в фоне.
static NSArray<NSString *> *HXTMAccountCandidateClassNames(void) {
    static NSArray<NSString *> *cached = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableArray<NSString *> *list = [NSMutableArray arrayWithArray:@[
            @"TTAccountManager", @"TTAccountService",
            @"TTKAccountManager", @"TTKAccountService", @"TTKUserService",
            @"AWEUserService", @"AWEUserManager", @"AWEAccountManager", @"AWEUserCenter", @"AWEPassportService",
            @"BDAccountManager", @"BDAccountService", @"BDPassportManager",
            @"IESAccountManager", @"IESAccountService"
        ]];
        unsigned int count = 0;
        Class *classes = objc_copyClassList(&count);
        if (classes) {
            @try {
                const char *prefixes[] = {"TTAccount", "AWEUserService", "AWEUserManager", "AWEAccount",
                                          "TTKAccount", "BDAccount", "IESAccount"};
                const char *suffixes[] = {"Manager", "Service", "Center", "Store", "Context"};
                for (unsigned int i = 0; i < count && list.count < 45; i++) {
                    const char *name = class_getName(classes[i]);
                    if (!name) continue;
                    BOOL matchedPrefix = NO;
                    for (size_t p = 0; p < sizeof(prefixes) / sizeof(prefixes[0]); p++) {
                        if (strncmp(name, prefixes[p], strlen(prefixes[p])) == 0) {
                            matchedPrefix = YES;
                            break;
                        }
                    }
                    if (!matchedPrefix) continue;
                    if (strstr(name, "View") || strstr(name, "Controller") || strstr(name, "Cell") ||
                        strstr(name, "Test") || strstr(name, "Mock") || strstr(name, "Request") ||
                        strstr(name, "Response") || strstr(name, "Error") || strstr(name, "Tracker")) {
                        continue;
                    }
                    size_t nlen = strlen(name);
                    BOOL matchedSuffix = NO;
                    for (size_t s = 0; s < sizeof(suffixes) / sizeof(suffixes[0]); s++) {
                        size_t slen = strlen(suffixes[s]);
                        if (nlen >= slen && strcmp(name + nlen - slen, suffixes[s]) == 0) {
                            matchedSuffix = YES;
                            break;
                        }
                    }
                    if (!matchedSuffix) continue;
                    NSString *ns = @(name);
                    if (![list containsObject:ns]) [list addObject:ns];
                }
            } @catch (NSException *e) {
            } @finally {
                free(classes);
            }
        }
        cached = [list copy];
    });
    return cached;
}

static id HXTMAccountFromRuntime(void) {
    @try {
        const char *singletonSels[] = {"sharedInstance", "defaultService", "sharedManager", "sharedService", "defaultManager", "shared"};
        const char *userSels[] = {"currentUser", "currentUserModel", "user", "userModel", "currentAccount", "accountUser"};
        const char *loginSels[] = {"isLogin", "isLoggedIn", "hasLogin"};
        const char *uidSels[] = {"userID", "userId", "uid", "accountID"};
        const char *handleSels[] = {"uniqueID", "uniqueId", "shortID", "shortId", "handle", "username", "userName"};
        const char *nickSels[] = {"nickname", "nickName", "displayName", "name"};

        for (NSString *clsName in HXTMAccountCandidateClassNames()) {
            Class cls = objc_lookUpClass(clsName.UTF8String);
            if (!cls) continue;

            NSMutableArray *targets = [NSMutableArray arrayWithObject:cls];
            for (size_t i = 0; i < sizeof(singletonSels) / sizeof(singletonSels[0]); i++) {
                id inst = HXTMSafeCallId(cls, singletonSels[i]);
                if (inst && ![targets containsObject:inst]) {
                    [targets addObject:inst];
                    break;
                }
            }

            for (id target in targets) {
                NSNumber *loggedIn = nil;
                for (size_t i = 0; i < sizeof(loginSels) / sizeof(loginSels[0]); i++) {
                    loggedIn = HXTMSafeCallBool(target, loginSels[i]);
                    if (loggedIn) break;
                }

                id model = nil;
                for (size_t i = 0; i < sizeof(userSels) / sizeof(userSels[0]); i++) {
                    model = HXTMSafeCallId(target, userSels[i]);
                    if (model) break;
                }

                NSString *uid = nil;
                NSString *handle = nil;
                NSString *nickname = nil;
                if (model) {
                    if (!loggedIn) {
                        for (size_t i = 0; i < sizeof(loginSels) / sizeof(loginSels[0]); i++) {
                            loggedIn = HXTMSafeCallBool(model, loginSels[i]);
                            if (loggedIn) break;
                        }
                    }
                    for (size_t i = 0; i < sizeof(uidSels) / sizeof(uidSels[0]); i++) {
                        uid = HXTMStringOrNumber(HXTMSafeCallId(model, uidSels[i]), 64);
                        if (uid.length) break;
                    }
                    for (size_t i = 0; i < sizeof(handleSels) / sizeof(handleSels[0]); i++) {
                        handle = HXTMStringOrNumber(HXTMSafeCallId(model, handleSels[i]), 64);
                        if (handle.length) break;
                    }
                    for (size_t i = 0; i < sizeof(nickSels) / sizeof(nickSels[0]); i++) {
                        nickname = HXTMStringOrNumber(HXTMSafeCallId(model, nickSels[i]), 100);
                        if (nickname.length) break;
                    }
                }

                if (uid.length || handle.length || nickname.length || loggedIn) {
                    if (!loggedIn && (uid.length || handle.length)) loggedIn = @YES;
                    return @{
                        @"logged_in": loggedIn ?: (id)[NSNull null],
                        @"uid": uid ?: (id)[NSNull null],
                        @"handle": handle ?: (id)[NSNull null],
                        @"nickname": nickname ?: (id)[NSNull null],
                        @"source": [NSString stringWithFormat:@"runtime:%@", clsName]
                    };
                }
            }
        }
    } @catch (NSException *e) {
    }
    return nil;
}


static id gHXAcctCache = nil;
static double gHXAcctTs = 0.0;
static BOOL gHXAcctBusy = NO;

id HuntXGuestAccountSnapshot(void) {
    BOOL wantDefaults = HuntXGuestFlag(@"tree_account");
    BOOL wantRuntime = HuntXGuestFlag(@"account_runtime");
    if (!wantDefaults && !wantRuntime) return [NSNull null];
    static NSObject *lock = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    double now = [[NSDate date] timeIntervalSince1970];
    id cached = nil;
    BOOL kick = NO;
    @synchronized (lock) {
        cached = gHXAcctCache;
        if (!gHXAcctBusy && (now - gHXAcctTs) > 10.0) { gHXAcctBusy = YES; kick = YES; }
    }
    if (kick) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            id r = nil;
            if (wantRuntime) {
                @try { r = HXTMAccountFromRuntime(); } @catch (NSException *e) { r = nil; }
            }
            if ((!r || r == [NSNull null]) && wantDefaults) {
                @try { r = HXTMAccountFromDefaults(); } @catch (NSException *e) { r = nil; }
            }
            @synchronized (lock) {
                gHXAcctCache = r;
                gHXAcctTs = [[NSDate date] timeIntervalSince1970];
                gHXAcctBusy = NO;
            }
        });
    }
    return cached ?: [NSNull null];
}

#pragma mark - 1b. Main-thread breadcrumbs (hun117)

// Указатель на строковый литерал текущего нашего участка на main + время входа.
// Пишет только main thread, читает heartbeat-поток. Без локов.
#define HXBC_DEPTH 16
static const char *gHXBCStack[HXBC_DEPTH];
static double gHXBCStackTs[HXBC_DEPTH];
static int gHXBCDepth = 0; // только main
static _Atomic(uintptr_t) gHXBCName = 0;
static _Atomic(int64_t) gHXBCEnterUs = 0;

static double HXBCNow(void) {
    return [[NSDate date] timeIntervalSince1970];
}

static void HXBCPublish(const char *name, double ts) {
    int64_t us = (int64_t)(ts * 1000000.0);
    atomic_store_explicit(&gHXBCEnterUs, us, memory_order_relaxed);
    atomic_store_explicit(&gHXBCName, (uintptr_t)name, memory_order_release);
}

void HuntXGuestBreadcrumbPush(const char *name) {
    if (!name || ![NSThread isMainThread]) return;
    double now = HXBCNow();
    if (gHXBCDepth < HXBC_DEPTH) {
        gHXBCStack[gHXBCDepth] = name;
        gHXBCStackTs[gHXBCDepth] = now;
        gHXBCDepth++;
    }
    HXBCPublish(name, now);
}

void HuntXGuestBreadcrumbPop(void) {
    if (![NSThread isMainThread]) return;
    if (gHXBCDepth > 0) gHXBCDepth--;
    if (gHXBCDepth > 0) {
        HXBCPublish(gHXBCStack[gHXBCDepth - 1], gHXBCStackTs[gHXBCDepth - 1]);
    } else {
        HXBCPublish("idle", HXBCNow());
    }
}

void HuntXGuestBreadcrumbReset(void) {
    if (![NSThread isMainThread]) return;
    gHXBCDepth = 0;
    HXBCPublish("idle", HXBCNow());
}

/// Для heartbeat-потока: имя и возраст крошки.
static NSDictionary *HXBCSnapshot(double now) {
    uintptr_t p = atomic_load_explicit(&gHXBCName, memory_order_acquire);
    int64_t us = atomic_load_explicit(&gHXBCEnterUs, memory_order_relaxed);
    const char *name = (const char *)p;
    if (!name) return @{@"main_breadcrumb": @"none", @"breadcrumb_age_s": [NSNull null]};
    double age = us > 0 ? (now - (double)us / 1000000.0) : 0.0;
    if (age < 0.0) age = 0.0;
    NSString *s = [NSString stringWithUTF8String:name] ?: @"?";
    return @{@"main_breadcrumb": s, @"breadcrumb_age_s": HXTMRound2(age), @"breadcrumb_ts": HXTMRound2((double)us / 1000000.0)};
}

#pragma mark - 2. Keyboard

static BOOL gHXKBVisible = NO;
static CGRect gHXKBFrame = {{0, 0}, {0, 0}};
static double gHXKBTs = 0.0;

static void HXTMInstallKeyboardObservers(void) {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    void (^onChange)(NSNotification *) = ^(NSNotification *note) {
        HuntXGuestBreadcrumbPush("kb_observer");
        @try {
            NSValue *val = note.userInfo[UIKeyboardFrameEndUserInfoKey];
            if (![val isKindOfClass:[NSValue class]]) return;
            CGRect f = [val CGRectValue];
            CGRect sb = [UIScreen mainScreen].bounds;
            BOOL vis = !CGRectIsEmpty(f) && f.size.height > 1.0 &&
                       f.origin.y < (sb.size.height - 1.0) &&
                       CGRectIntersectsRect(f, sb);
            gHXKBVisible = vis;
            gHXKBFrame = vis ? f : CGRectZero;
            gHXKBTs = [[NSDate date] timeIntervalSince1970];
        } @catch (NSException *e) {
        } @finally {
            // return внутри @try выше — pop только здесь.
            HuntXGuestBreadcrumbPop();
        }
    };
    void (^onHide)(NSNotification *) = ^(NSNotification *note) {
        HuntXGuestBreadcrumbPush("kb_observer");
        gHXKBVisible = NO;
        gHXKBFrame = CGRectZero;
        gHXKBTs = [[NSDate date] timeIntervalSince1970];
        HuntXGuestBreadcrumbPop();
    };
    [nc addObserverForName:UIKeyboardWillChangeFrameNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:onChange];
    [nc addObserverForName:UIKeyboardDidChangeFrameNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:onChange];
    [nc addObserverForName:UIKeyboardWillHideNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:onHide];
    [nc addObserverForName:UIKeyboardDidHideNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:onHide];
}

BOOL HuntXGuestKeyboardIsVisible(void) {
    return gHXKBVisible;
}

NSDictionary *HuntXGuestKeyboardSnapshot(void) {
    if (!HuntXGuestFlag(@"keyboard")) {
        return @{
            @"visible": @NO,
            @"frame": @{@"x": @0, @"y": @0, @"w": @0, @"h": @0},
            @"top": [NSNull null],
            @"ts": @0,
            @"disabled": @YES
        };
    }
    CGRect f = gHXKBVisible ? gHXKBFrame : CGRectZero;
    return @{
        @"visible": @(gHXKBVisible),
        @"frame": @{
            @"x": HXTMRound2(f.origin.x),
            @"y": HXTMRound2(f.origin.y),
            @"w": HXTMRound2(f.size.width),
            @"h": HXTMRound2(f.size.height)
        },
        @"top": gHXKBVisible ? HXTMRound2(f.origin.y) : (id)[NSNull null],
        @"ts": HXTMRound2(gHXKBTs)
    };
}

#pragma mark - 3. Toasts

static CFMutableDictionaryRef gHXToastClassCache = NULL;
static NSMutableArray<NSDictionary *> *gHXToasts = nil;
static const NSUInteger kHXToastMaxKeep = 20;

static BOOL HXTMIsToastClass(Class cls) {
    if (!cls) return NO;
    if (!gHXToastClassCache) {
        gHXToastClassCache = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, NULL, NULL);
    }
    const void *key = (__bridge const void *)cls;
    const void *cached = CFDictionaryGetValue(gHXToastClassCache, key);
    if (cached) return (cached == (const void *)(uintptr_t)2);

    const char *name = class_getName(cls);
    BOOL match = NO;
    if (name) {
        if (strcasestr(name, "Toast") || strcasestr(name, "HUD") ||
            strcasestr(name, "Tip") || strcasestr(name, "Snackbar") ||
            strcasestr(name, "Notice")) {
            // Отсечь системные UIKit-классы, не являющиеся тостами.
            if (strncmp(name, "_UI", 3) != 0 && strncmp(name, "UI", 2) != 0) {
                match = YES;
            }
        }
    }
    CFDictionarySetValue(gHXToastClassCache, key, (const void *)(uintptr_t)(match ? 2 : 1));
    return match;
}

static void HXTMCollectToastLabels(UIView *view, NSMutableArray<NSString *> *out, NSInteger depth, NSInteger *visited) {
    if (!view || depth > 32 || out.count >= 5 || *visited >= 200) return;
    (*visited)++;
    if (view.hidden || view.alpha < 0.05) return;
    if ([view isKindOfClass:[UITextField class]] || [view isKindOfClass:[UITextView class]]) return;
    if ([view isKindOfClass:[UILabel class]]) {
        NSString *t = HXTMClip(((UILabel *)view).text, 200);
        if (t.length && ![out containsObject:t]) [out addObject:t];
    }
    NSArray<UIView *> *subs = [view.subviews copy];
    for (UIView *sub in subs) {
        HXTMCollectToastLabels(sub, out, depth + 1, visited);
        if (out.count >= 5 || *visited >= 200) break;
    }
}

static void HXTMRecordToast(UIView *view) {
    if (!HuntXGuestFlag(@"toasts")) return;
    if (!view || !view.window) return;
    NSMutableArray<NSString *> *labels = [NSMutableArray array];
    NSInteger visited = 0;
    HXTMCollectToastLabels(view, labels, 0, &visited);
    if (labels.count == 0) return;

    NSString *text = HXTMClip([labels componentsJoinedByString:@" | "], 300);
    if (!text.length) return;
    NSString *clsName = NSStringFromClass([view class]) ?: @"";
    double now = [[NSDate date] timeIntervalSince1970];

    if (!gHXToasts) gHXToasts = [NSMutableArray array];
    NSDictionary *last = gHXToasts.lastObject;
    if (last && [last[@"text"] isEqualToString:text] && [last[@"cls"] isEqualToString:clsName] &&
        (now - [last[@"ts"] doubleValue]) < 1.5) {
        return;
    }
    NSDictionary *entry = @{@"ts": @(now), @"text": text, @"cls": clsName};
    [gHXToasts addObject:entry];
    while (gHXToasts.count > kHXToastMaxKeep) [gHXToasts removeObjectAtIndex:0];

    HuntXGuestModalsAppendEvent(@{
        @"ts": @(now),
        @"type": @"toast",
        @"text": text,
        @"cls": clsName
    });
}

@interface UIView (HuntXGuestToasts)
- (void)hxgt_didMoveToWindow;
@end

@implementation UIView (HuntXGuestToasts)

- (void)hxgt_didMoveToWindow {
    [self hxgt_didMoveToWindow];
    // hun117: первым делом дешёвый фильтр по имени класса — без NSString, локов и обходов.
    Class cls = object_getClass(self);
    if (!cls) return;
    const char *name = class_getName(cls);
    if (!name) return;
    if (strncmp(name, "UI", 2) == 0 || strncmp(name, "_UI", 3) == 0) return;
    if (!strcasestr(name, "Toast") && !strcasestr(name, "HUD") && !strcasestr(name, "Tip") &&
        !strcasestr(name, "Snackbar") && !strcasestr(name, "Notice")) return;
    if (atomic_load_explicit(&gHXToastsOnFast, memory_order_relaxed) == 0) return;
    if (![NSThread isMainThread]) return;
    if (!self.window) return;
    if (!HXTMIsToastClass(cls)) return;
    HuntXGuestBreadcrumbPush("toast_hook");
    @try {
        NSMutableArray<NSString *> *probe = [NSMutableArray array];
        NSInteger visited = 0;
        HXTMCollectToastLabels(self, probe, 0, &visited);
        if (probe.count > 0) {
            HXTMRecordToast(self);
        } else {
            __weak UIView *weakSelf = self;
            dispatch_async(dispatch_get_main_queue(), ^{
                UIView *v = weakSelf;
                if (!v || !v.window) return;
                if (atomic_load_explicit(&gHXToastsOnFast, memory_order_relaxed) == 0) return;
                HuntXGuestBreadcrumbPush("toast_hook");
                @try {
                    HXTMRecordToast(v);
                } @catch (NSException *e) {
                }
                HuntXGuestBreadcrumbPop();
            });
        }
    } @catch (NSException *e) {
    }
    HuntXGuestBreadcrumbPop();
}

@end

static void HXTMInstallToastHook(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        @try {
            Class cls = [UIView class];
            SEL orig = @selector(didMoveToWindow);
            SEL hook = @selector(hxgt_didMoveToWindow);
            if (class_getInstanceMethod(cls, orig) && class_getInstanceMethod(cls, hook)) {
                swizzle(cls, orig, hook);
            }
        } @catch (NSException *e) {
            NSLog(@"[HuntXGuestTelemetry] toast hook exception: %@", e.name);
        }
    });
}

NSArray *HuntXGuestToastsSnapshot(void) {
    if (!HuntXGuestFlag(@"toasts")) return @[];
    NSMutableArray *result = [NSMutableArray array];
    @try {
        double cutoff = [[NSDate date] timeIntervalSince1970] - 30.0;
        for (NSDictionary *entry in gHXToasts) {
            if ([entry[@"ts"] doubleValue] >= cutoff) {
                [result addObject:[entry copy]];
            }
        }
        if (result.count > 5) {
            return [result subarrayWithRange:NSMakeRange(result.count - 5, 5)];
        }
    } @catch (NSException *e) {
    }
    return result;
}

#pragma mark - 4. Player (best-effort, on-demand)

static NSString *gHXPlayerLastKey = nil;
static double gHXPlayerChangedTs = 0.0;

static CGRect HXTMViewScreenFrame(UIView *view) {
    UIWindow *w = [view isKindOfClass:[UIWindow class]] ? (UIWindow *)view : view.window;
    if (!w) return CGRectNull;
    CGRect inW = [view convertRect:view.bounds toView:w];
    UIScreen *s = w.screen ?: [UIScreen mainScreen];
    return [w convertRect:inW toCoordinateSpace:s.coordinateSpace];
}

static BOOL HXTMIsFeedCellClass(Class cls) {
    if (!cls) return NO;
    const char *name = class_getName(cls);
    if (!name) return NO;
    return (strstr(name, "AWEFeedViewCell") != NULL ||
            strstr(name, "FeedViewCell") != NULL ||
            strstr(name, "AwemeFeedCell") != NULL);
}

static UIView *HXTMFindFeedCellInTree(UIView *view, CGPoint center, NSInteger depth, NSInteger *visited) {
    if (!view || depth > 40 || *visited >= 1500) return nil;
    (*visited)++;
    if (view.hidden || view.alpha < 0.05) return nil;
    if (HXTMIsFeedCellClass(object_getClass(view))) {
        CGRect f = HXTMViewScreenFrame(view);
        if (!CGRectIsNull(f) && CGRectContainsPoint(f, center)) return view;
    }
    NSArray<UIView *> *subs = [view.subviews copy];
    for (UIView *sub in subs) {
        UIView *found = HXTMFindFeedCellInTree(sub, center, depth + 1, visited);
        if (found) return found;
    }
    return nil;
}

static NSString *HXTMFirstVisibleText(UIView *view, NSInteger depth, NSInteger *visited) {
    if (!view || depth > 16 || *visited >= 150) return nil;
    (*visited)++;
    if (view.hidden || view.alpha < 0.05) return nil;
    if ([view isKindOfClass:[UITextField class]]) return nil;
    if ([view isKindOfClass:[UILabel class]]) {
        NSString *t = HXTMClip(((UILabel *)view).text, 300);
        if (t.length) return t;
    } else if ([view isKindOfClass:[UIButton class]]) {
        UIButton *b = (UIButton *)view;
        NSString *t = HXTMClip(b.titleLabel.text ?: [b titleForState:UIControlStateNormal], 300);
        if (t.length) return t;
    } else if ([view isKindOfClass:[UITextView class]]) {
        UITextView *tv = (UITextView *)view;
        if (!tv.isSecureTextEntry) {
            NSString *t = HXTMClip(tv.text, 300);
            if (t.length) return t;
        }
    }
    NSString *al = HXTMClip(view.accessibilityLabel, 300);
    if (al.length) return al;
    NSArray<UIView *> *subs = [view.subviews copy];
    for (UIView *sub in subs) {
        NSString *t = HXTMFirstVisibleText(sub, depth + 1, visited);
        if (t.length) return t;
    }
    return nil;
}

static AVPlayer *HXTMFindAVPlayerInLayer(CALayer *layer, NSInteger depth, NSInteger *visited) {
    if (!layer || depth > 24 || *visited >= 600) return nil;
    (*visited)++;
    if ([layer isKindOfClass:[AVPlayerLayer class]]) {
        AVPlayer *p = ((AVPlayerLayer *)layer).player;
        if (p) return p;
    }
    NSArray<CALayer *> *subs = [layer.sublayers copy];
    for (CALayer *sub in subs) {
        AVPlayer *p = HXTMFindAVPlayerInLayer(sub, depth + 1, visited);
        if (p) return p;
    }
    return nil;
}

static void HXTMScanFeedCell(UIView *view, NSString **authorOut, NSString **descOut, AVPlayer **playerOut, NSInteger depth, NSInteger *visited) {
    if (!view || depth > 32 || *visited >= 1200) return;
    (*visited)++;
    if (view.hidden || view.alpha < 0.05) return;
    const char *name = class_getName(object_getClass(view));
    if (name) {
        if (!*authorOut && strstr(name, "AWEPlayInteractionAuthorUser")) {
            NSInteger tv = 0;
            *authorOut = HXTMFirstVisibleText(view, 0, &tv);
        } else if (!*descOut && strstr(name, "AWEPlayInteractionDescription")) {
            NSInteger tv = 0;
            *descOut = HXTMFirstVisibleText(view, 0, &tv);
        }
    }
    if (!*playerOut) {
        CALayer *layer = view.layer;
        if ([layer isKindOfClass:[AVPlayerLayer class]]) {
            AVPlayer *p = ((AVPlayerLayer *)layer).player;
            if (p) *playerOut = p;
        }
    }
    if (*authorOut && *descOut && *playerOut) return;
    NSArray<UIView *> *subs = [view.subviews copy];
    for (UIView *sub in subs) {
        HXTMScanFeedCell(sub, authorOut, descOut, playerOut, depth + 1, visited);
        if (*authorOut && *descOut && *playerOut) return;
    }
}

#pragma mark - 4b. Progress bar strategy (hun116)

// Только чтение свойств UIKit: class name, hidden, alpha, UISlider.value/minimumValue/maximumValue, UILabel.text.
// Никаких вызовов селекторов у объектов TikTok.

static BOOL HXTMClassNameContains(id obj, const char *needle) {
    if (!obj || !needle) return NO;
    const char *name = class_getName(object_getClass(obj));
    return name && strstr(name, needle) != NULL;
}

static BOOL HXTMViewChainVisible(UIView *view, UIView *stopAt) {
    UIView *cur = view;
    for (int i = 0; cur && i < 64; i++, cur = cur.superview) {
        if (cur.hidden || cur.alpha < 0.05) return NO;
        if (cur == stopAt) break;
    }
    return view.window != nil;
}

static UIView *HXTMFindViewByClassPart(UIView *view, const char *part, BOOL requireVisible, NSInteger depth, NSInteger *visited) {
    if (!view || depth > 40 || *visited >= 2500) return nil;
    (*visited)++;
    if (requireVisible && (view.hidden || view.alpha < 0.05)) return nil;
    if (HXTMClassNameContains(view, part)) return view;
    NSArray<UIView *> *subs = [view.subviews copy];
    for (UIView *sub in subs) {
        UIView *found = HXTMFindViewByClassPart(sub, part, requireVisible, depth + 1, visited);
        if (found) return found;
    }
    return nil;
}

static UISlider *HXTMFindSlider(UIView *view, NSInteger depth, NSInteger *visited) {
    if (!view || depth > 16 || *visited >= 300) return nil;
    (*visited)++;
    if ([view isKindOfClass:[UISlider class]]) return (UISlider *)view;
    NSArray<UIView *> *subs = [view.subviews copy];
    for (UIView *sub in subs) {
        UISlider *s = HXTMFindSlider(sub, depth + 1, visited);
        if (s) return s;
    }
    return nil;
}

// "m:ss" -> секунды, иначе -1.
static double HXTMParseClock(NSString *s) {
    if (![s isKindOfClass:[NSString class]]) return -1.0;
    NSString *t = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    NSArray<NSString *> *parts = [t componentsSeparatedByString:@":"];
    if (parts.count < 2 || parts.count > 3) return -1.0;
    double total = 0.0;
    for (NSString *p in parts) {
        if (p.length == 0 || p.length > 2) return -1.0;
        for (NSUInteger i = 0; i < p.length; i++) {
            unichar c = [p characterAtIndex:i];
            if (c < '0' || c > '9') return -1.0;
        }
        total = total * 60.0 + (double)[p integerValue];
    }
    return total;
}

// Ищет UILabel с текстом "m:ss / m:ss" (или "m:ss/m:ss").
static BOOL HXTMFindTimeLabel(UIView *view, double *posOut, double *durOut, NSInteger depth, NSInteger *visited) {
    if (!view || depth > 16 || *visited >= 400) return NO;
    (*visited)++;
    if (view.hidden || view.alpha < 0.05) return NO;
    if ([view isKindOfClass:[UILabel class]]) {
        NSString *t = ((UILabel *)view).text;
        if ([t isKindOfClass:[NSString class]] && t.length <= 20 && [t rangeOfString:@"/"].location != NSNotFound) {
            NSArray<NSString *> *halves = [t componentsSeparatedByString:@"/"];
            if (halves.count == 2) {
                double p = HXTMParseClock(halves[0]);
                double d = HXTMParseClock(halves[1]);
                if (p >= 0.0 && d > 0.0) {
                    *posOut = p;
                    *durOut = d;
                    return YES;
                }
            }
        }
    }
    NSArray<UIView *> *subs = [view.subviews copy];
    for (UIView *sub in subs) {
        if (HXTMFindTimeLabel(sub, posOut, durOut, depth + 1, visited)) return YES;
    }
    return NO;
}

static void HXTMCollectTTPlayerLayers(UIView *view, NSMutableArray *out, NSInteger depth, NSInteger *visited) {
    if (!view || depth > 40 || *visited >= 2500 || out.count >= 8) return;
    (*visited)++;
    if (HXTMClassNameContains(view, "TTPlayerView") || HXTMClassNameContains(view, "TTKFeedPlayerContainerView")) {
        NSMutableArray *layers = [NSMutableArray array];
        CALayer *root = view.layer;
        if (root) {
            [layers addObject:NSStringFromClass([root class]) ?: @""];
            for (CALayer *sub in [root.sublayers copy]) {
                if (layers.count >= 12) break;
                [layers addObject:NSStringFromClass([sub class]) ?: @""];
                for (CALayer *sub2 in [sub.sublayers copy]) {
                    if (layers.count >= 12) break;
                    [layers addObject:[@"  " stringByAppendingString:(NSStringFromClass([sub2 class]) ?: @"")]];
                }
            }
        }
        [out addObject:@{@"view": NSStringFromClass([view class]) ?: @"", @"layers": layers}];
    }
    NSArray<UIView *> *subs = [view.subviews copy];
    for (UIView *sub in subs) {
        HXTMCollectTTPlayerLayers(sub, out, depth + 1, visited);
        if (out.count >= 8) break;
    }
}

// Состояние progress bar между вызовами (только main thread).
static NSString *gHXPBKey = nil;
static double gHXPBLastProgress = -1.0;
static double gHXPBWatched = 0.0;
static double gHXPBLastTs = 0.0;
static BOOL gHXPBLastPlaying = NO;

/// Заполняет out данными progress bar. Возвращает YES, если progress bar найден.
static BOOL HXTMProgressBarFill(UIView *cell, NSArray *topWindows, NSString *identity, NSMutableDictionary *out) {
    NSInteger v1 = 0;
    UIView *bar = HXTMFindViewByClassPart(cell, "AWEFeedPlayerBottomProgressBar", YES, 0, &v1);
    if (!bar) {
        // Полоска может лежать вне ячейки (в контейнере ленты) — ищем в окнах.
        for (UIWindow *w in topWindows) {
            if (![w isKindOfClass:[UIWindow class]] || w.hidden || w.alpha < 0.05) continue;
            NSInteger v2 = 0;
            bar = HXTMFindViewByClassPart(w, "AWEFeedPlayerBottomProgressBar", YES, 0, &v2);
            if (bar) break;
        }
    }
    if (!bar) {
        // Полоска может быть скрыта (alpha 0), пока её не трогают — берём и скрытую в текущей ячейке.
        NSInteger v0 = 0;
        bar = HXTMFindViewByClassPart(cell, "AWEFeedPlayerBottomProgressBar", NO, 0, &v0);
    }
    if (!bar) return NO;

    double now = [[NSDate date] timeIntervalSince1970];
    BOOL newItem = (!gHXPBKey || ![gHXPBKey isEqualToString:identity]);
    if (newItem) {
        gHXPBKey = [identity copy];
        gHXPBLastProgress = -1.0;
        gHXPBWatched = 0.0;
        gHXPBLastTs = now;
        gHXPBLastPlaying = NO;
    }

    NSNumber *progress = nil;
    NSInteger v3 = 0;
    UISlider *slider = HXTMFindSlider(bar, 0, &v3);
    if (slider) {
        double mn = slider.minimumValue;
        double mx = slider.maximumValue;
        double val = slider.value;
        if (isfinite(mn) && isfinite(mx) && isfinite(val) && mx > mn) {
            double p = (val - mn) / (mx - mn);
            if (p < 0.0) p = 0.0;
            if (p > 1.0) p = 1.0;
            progress = @(p);
        }
    }

    double labelPos = -1.0;
    double labelDur = -1.0;
    NSInteger v4 = 0;
    BOOL haveLabel = HXTMFindTimeLabel(bar, &labelPos, &labelDur, 0, &v4);
    if (!haveLabel && bar.superview) {
        NSInteger v5 = 0;
        haveLabel = HXTMFindTimeLabel(bar.superview, &labelPos, &labelDur, 0, &v5);
    }

    // Пауза: видимая иконка паузы в ячейке.
    NSInteger v6 = 0;
    UIView *pauseIcon = HXTMFindViewByClassPart(cell, "AWEAwemePlayVideoPauseIcon", NO, 0, &v6);
    BOOL pauseVisible = pauseIcon && HXTMViewChainVisible(pauseIcon, cell);

    NSNumber *playing = nil;
    if (pauseVisible) {
        playing = @NO;
    } else if (progress && gHXPBLastProgress >= 0.0) {
        double diff = [progress doubleValue] - gHXPBLastProgress;
        if (fabs(diff) > 0.0005) {
            playing = @YES;
        } else if ((now - gHXPBLastTs) < 0.25) {
            // Слишком частые опросы: прогресс ещё не успел измениться — оставляем прошлое решение.
            playing = @(gHXPBLastPlaying);
        } else {
            playing = @NO;
        }
    }

    // Накопление watched_s: реальное время, пока playing.
    if (!newItem && gHXPBLastPlaying && gHXPBLastTs > 0.0) {
        double dt = now - gHXPBLastTs;
        if (dt > 0.0 && dt < 10.0) gHXPBWatched += dt;
    }
    if (progress) gHXPBLastProgress = [progress doubleValue];
    gHXPBLastTs = now;
    gHXPBLastPlaying = [playing isKindOfClass:[NSNumber class]] && [playing boolValue];

    out[@"progress_bar_found"] = @YES;
    out[@"progress_slider_found"] = @(slider != nil);
    if (progress) out[@"progress"] = @(((double)llround([progress doubleValue] * 10000.0)) / 10000.0);
    if (haveLabel) {
        out[@"position_s"] = HXTMRound2(labelPos);
        out[@"duration_s"] = HXTMRound2(labelDur);
    } else if (progress && [out[@"duration_s"] isKindOfClass:[NSNumber class]]) {
        out[@"position_s"] = HXTMRound2([progress doubleValue] * [out[@"duration_s"] doubleValue]);
    }
    if (playing) out[@"playing"] = playing;
    out[@"paused_icon"] = @(pauseVisible);
    out[@"watched_s"] = HXTMRound2(gHXPBWatched);
    return YES;
}

id HuntXGuestPlayerSnapshot(NSArray *topWindows) {
    if (!HuntXGuestFlag(@"player")) return [NSNull null];
    @try {
        CGRect sb = [UIScreen mainScreen].bounds;
        CGPoint center = CGPointMake(CGRectGetMidX(sb), CGRectGetMidY(sb));
        UIView *cell = nil;

        for (UIWindow *w in topWindows) {
            if (![w isKindOfClass:[UIWindow class]] || w.hidden || w.alpha < 0.05) continue;
            NSInteger visited = 0;
            cell = HXTMFindFeedCellInTree(w, center, 0, &visited);
            if (cell) break;
        }
        if (!cell) return [NSNull null];

        NSString *author = nil;
        NSString *desc = nil;
        AVPlayer *player = nil;
        NSInteger scanVisited = 0;
        HXTMScanFeedCell(cell, &author, &desc, &player, 0, &scanVisited);
        BOOL useAV = HuntXGuestFlag(@"player_avplayer");
        if (!player && useAV) {
            NSInteger lv = 0;
            player = HXTMFindAVPlayerInLayer(cell.layer, 0, &lv);
        }
        if (!useAV) player = nil;

        NSString *itemId = nil;

        // hun116: старые геттеры модели (awemeModel/itemID) — только по флагу player_model_getters (по умолчанию off).
        if (HuntXGuestFlag(@"player_model_getters")) {
            id awemeModel = nil;
            NSMutableArray *holders = [NSMutableArray arrayWithObject:cell];
            UIResponder *rsp = cell.nextResponder;
            for (int i = 0; i < 4 && rsp; i++, rsp = rsp.nextResponder) {
                if ([rsp isKindOfClass:[UIViewController class]]) {
                    [holders addObject:rsp];
                    break;
                }
            }
            const char *directIdSels[] = {"awemeId", "awemeID", "itemID", "itemId"};
            const char *modelSels[] = {"aweme", "awemeModel", "model", "currentAweme", "itemModel"};
            for (id h in holders) {
                if (!itemId) {
                    for (size_t i = 0; i < sizeof(directIdSels) / sizeof(directIdSels[0]); i++) {
                        itemId = HXTMStringOrNumber(HXTMSafeCallId(h, directIdSels[i]), 64);
                        if (itemId.length) break;
                    }
                }
                if (!awemeModel) {
                    for (size_t i = 0; i < sizeof(modelSels) / sizeof(modelSels[0]); i++) {
                        awemeModel = HXTMSafeCallId(h, modelSels[i]);
                        if (awemeModel) break;
                    }
                }
                if (!player && useAV) {
                    id cand = HXTMSafeCallId(h, "avPlayer") ?: HXTMSafeCallId(h, "player");
                    if ([cand isKindOfClass:[AVPlayer class]]) player = (AVPlayer *)cand;
                }
            }
            if (awemeModel) {
                if (!itemId) {
                    const char *mIdSels[] = {"itemID", "itemId", "awemeID", "awemeId", "aid"};
                    for (size_t i = 0; i < sizeof(mIdSels) / sizeof(mIdSels[0]); i++) {
                        itemId = HXTMStringOrNumber(HXTMSafeCallId(awemeModel, mIdSels[i]), 64);
                        if (itemId.length) break;
                    }
                }
                if (!desc) {
                    desc = HXTMClip(HXTMSafeCallId(awemeModel, "desc") ?: HXTMSafeCallId(awemeModel, "contentDesc"), 300);
                }
                if (!author) {
                    id aObj = HXTMSafeCallId(awemeModel, "author");
                    if (aObj) {
                        author = HXTMStringOrNumber(HXTMSafeCallId(aObj, "uniqueID") ?:
                                                    HXTMSafeCallId(aObj, "uniqueId") ?:
                                                    HXTMSafeCallId(aObj, "nickname"), 100);
                    }
                }
            }
        }

        NSNumber *playing = nil;
        NSNumber *positionS = nil;
        NSNumber *durationS = nil;
        if (player) {
            playing = @(player.rate > 0.01f);
            CMTime cur = [player currentTime];
            if (CMTIME_IS_NUMERIC(cur)) {
                double sec = CMTimeGetSeconds(cur);
                if (isfinite(sec) && sec >= 0) positionS = HXTMRound2(sec);
            }
            AVPlayerItem *item = player.currentItem;
            if (item) {
                CMTime dur = item.duration;
                if (CMTIME_IS_NUMERIC(dur)) {
                    double sec = CMTimeGetSeconds(dur);
                    if (isfinite(sec) && sec > 0) durationS = HXTMRound2(sec);
                }
            }
        }

        double now = [[NSDate date] timeIntervalSince1970];
        NSString *identity = itemId.length ? itemId :
            ((author.length || desc.length) ? [NSString stringWithFormat:@"%@|%@", author ?: @"", desc ?: @""] :
             [NSString stringWithFormat:@"cell:%p", cell]);
        if (!gHXPlayerLastKey || ![gHXPlayerLastKey isEqualToString:identity]) {
            gHXPlayerLastKey = [identity copy];
            gHXPlayerChangedTs = now;
        }
        NSNumber *watchedS = ([playing isKindOfClass:[NSNumber class]] && [playing boolValue] && gHXPlayerChangedTs > 0)
            ? HXTMRound2(MAX(0.0, now - gHXPlayerChangedTs))
            : nil;

        NSString *source = player ? @"cell+avplayer" : @"cell";
        NSMutableDictionary *out = [@{
            @"item_id": itemId ?: (id)[NSNull null],
            @"author": author ?: (id)[NSNull null],
            @"desc": desc ?: (id)[NSNull null],
            @"playing": playing ?: (id)[NSNull null],
            @"position_s": positionS ?: (id)[NSNull null],
            @"duration_s": durationS ?: (id)[NSNull null],
            @"changed_ts": gHXPlayerChangedTs > 0 ? HXTMRound2(gHXPlayerChangedTs) : (id)[NSNull null],
            @"watched_s": watchedS ?: (id)[NSNull null],
            @"source": source
        } mutableCopy];

        // hun116: progress bar (UISlider внутри AWEFeedPlayerBottomProgressBar).
        if (HuntXGuestFlag(@"player_progressbar")) {
            NSMutableDictionary *pb = [NSMutableDictionary dictionary];
            if (durationS) pb[@"duration_s"] = durationS;
            BOOL found = NO;
            @try {
                found = HXTMProgressBarFill(cell, topWindows, identity, pb);
            } @catch (NSException *e) {
                found = NO;
            }
            if (found) {
                if (pb[@"progress"]) out[@"progress"] = pb[@"progress"];
                out[@"progress_bar_found"] = @YES;
                out[@"progress_slider_found"] = pb[@"progress_slider_found"] ?: @NO;
                if (pb[@"paused_icon"]) out[@"paused_icon"] = pb[@"paused_icon"];
                BOOL avHasTiming = (player != nil && (positionS != nil || durationS != nil));
                if (!avHasTiming) {
                    if (pb[@"position_s"]) out[@"position_s"] = pb[@"position_s"];
                    if (pb[@"duration_s"]) out[@"duration_s"] = pb[@"duration_s"];
                    if (pb[@"playing"]) out[@"playing"] = pb[@"playing"];
                    out[@"watched_s"] = pb[@"watched_s"] ?: (id)[NSNull null];
                    out[@"source"] = @"cell+progressbar";
                }
            } else {
                out[@"progress_bar_found"] = @NO;
            }
        }

        // hun116: диагностика — только имена классов layer/sublayers у TTPlayerView (без селекторов TikTok).
        if (HuntXGuestFlag(@"player_ttplayer_layers")) {
            NSMutableArray *layers = [NSMutableArray array];
            NSInteger lv2 = 0;
            @try {
                HXTMCollectTTPlayerLayers(cell, layers, 0, &lv2);
            } @catch (NSException *e) {
            }
            out[@"ttplayer_layers"] = layers;
        }
        return out;
    } @catch (NSException *e) {
    }
    return [NSNull null];
}

#pragma mark - 5. Heartbeat & /guest/health

static NSObject *gHXHBLock = nil;
static double gHXHBMainTs = 0.0;
static double gHXHBLagMs = 0.0;
static double gHXHBPendingTs = 0.0;
static NSString *gHXHBContainerUUID = nil;

static void HXTMStartHeartbeat(NSString *containerUUID, NSString *ipcDirectory) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gHXHBLock = [NSObject new];
        gHXHBContainerUUID = [containerUUID copy];
        double now = [[NSDate date] timeIntervalSince1970];
        @synchronized (gHXHBLock) {
            gHXHBMainTs = now;
            gHXHBLagMs = 0.0;
            gHXHBPendingTs = 0.0;
        }
        NSString *dir = [ipcDirectory copy];
        dispatch_queue_t q = dispatch_queue_create("com.huntx.guesttree.heartbeat", DISPATCH_QUEUE_SERIAL);
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                                  (uint64_t)(1.0 * NSEC_PER_SEC), (uint64_t)(0.1 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(timer, ^{
            @autoreleasepool {
                double tickNow = [[NSDate date] timeIntervalSince1970];
                BOOL shouldDispatch = NO;
                @synchronized (gHXHBLock) {
                    if (gHXHBPendingTs <= 0.0) {
                        gHXHBPendingTs = tickNow;
                        shouldDispatch = YES;
                    }
                }
                if (shouldDispatch) {
                    double sentTs = tickNow;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        double mNow = [[NSDate date] timeIntervalSince1970];
                        double lag = (mNow - sentTs) * 1000.0;
                        if (lag < 0.0) lag = 0.0;
                        @synchronized (gHXHBLock) {
                            gHXHBMainTs = mNow;
                            gHXHBLagMs = lag;
                            gHXHBPendingTs = 0.0;
                        }
                    });
                }

                double mainTs = 0.0;
                double lagMs = 0.0;
                @synchronized (gHXHBLock) {
                    mainTs = gHXHBMainTs;
                    lagMs = gHXHBLagMs;
                    if (gHXHBPendingTs > 0.0) {
                        double curWait = (tickNow - gHXHBPendingTs) * 1000.0;
                        if (curWait > lagMs) lagMs = curWait;
                    }
                }
                if (dir.length > 0 && HuntXGuestFlag(@"heartbeat")) {
                    @try {
                        NSFileManager *fm = [NSFileManager defaultManager];
                        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
                        NSDictionary *hb = @{
                            @"main_ts": HXTMRound2(mainTs),
                            @"lag_ms": HXTMRound2(lagMs),
                            @"pid": @(getpid()),
                            @"container": gHXHBContainerUUID ?: @"",
                            @"ts": HXTMRound2(tickNow)
                        };
                        // hun117: крошки главного потока.
                        NSMutableDictionary *hbAll = [hb mutableCopy];
                        @try {
                            [hbAll addEntriesFromDictionary:HXBCSnapshot(tickNow)];
                        } @catch (NSException *e) {
                        }
                        NSData *data = [NSJSONSerialization dataWithJSONObject:hbAll options:0 error:nil];
                        if (data) {
                            NSString *path = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"heartbeat-%d.json", getpid()]];
                            [data writeToFile:path options:NSDataWritingAtomic error:nil];
                        }
                    } @catch (NSException *e) {
                    }
                }
            }
        });
        dispatch_resume(timer);
        static dispatch_source_t retainedHBTimer;
        retainedHBTimer = timer;
    });
}

NSDictionary *HuntXGuestHeartbeatSnapshot(void) {
    if (!HuntXGuestFlag(@"heartbeat")) {
        return @{@"main_ts": [NSNull null], @"lag_ms": [NSNull null], @"pid": @(getpid()), @"disabled": @YES};
    }
    double mainTs = 0.0;
    double lagMs = 0.0;
    if (gHXHBLock) {
        double now = [[NSDate date] timeIntervalSince1970];
        @synchronized (gHXHBLock) {
            mainTs = gHXHBMainTs;
            lagMs = gHXHBLagMs;
            if (gHXHBPendingTs > 0.0) {
                double curWait = (now - gHXHBPendingTs) * 1000.0;
                if (curWait > lagMs) lagMs = curWait;
            }
        }
    } else {
        mainTs = [[NSDate date] timeIntervalSince1970];
    }
    NSMutableDictionary *out = [@{
        @"main_ts": HXTMRound2(mainTs),
        @"lag_ms": HXTMRound2(lagMs),
        @"pid": @(getpid())
    } mutableCopy];
    @try {
        [out addEntriesFromDictionary:HXBCSnapshot([[NSDate date] timeIntervalSince1970])];
    } @catch (NSException *e) {
    }
    return out;
}

NSDictionary *HuntXGuestHealthReadDirectory(NSString *ipcDirectory, NSString *preferredContainerUUID) {
    if (!ipcDirectory.length) {
        return @{
            @"ok": @NO,
            @"alive": @NO,
            @"error": @"app_group_unavailable",
            @"main_lag_ms": [NSNull null],
            @"last_main_ts": [NSNull null],
            @"age_s": [NSNull null],
            @"pid": [NSNull null],
            @"container": [NSNull null]
        };
    }
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:ipcDirectory error:nil];
        double now = [[NSDate date] timeIntervalSince1970];
        NSDictionary *best = nil;
        double bestTs = -1.0;
        NSDictionary *bestPref = nil;
        double bestPrefTs = -1.0;

        for (NSString *name in files) {
            if (![name hasPrefix:@"heartbeat-"] || ![name hasSuffix:@".json"]) continue;
            NSString *path = [ipcDirectory stringByAppendingPathComponent:name];
            NSData *data = [NSData dataWithContentsOfFile:path];
            if (!data.length) continue;
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if (![obj isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *d = (NSDictionary *)obj;
            double ts = [d[@"ts"] doubleValue];
            double mainTs = [d[@"main_ts"] doubleValue];
            double refTs = ts > 0 ? ts : mainTs;
            if (refTs > 0 && (now - refTs) > 60.0) {
                [fm removeItemAtPath:path error:nil];
                continue;
            }
            if (refTs > bestTs) {
                bestTs = refTs;
                best = d;
            }
            if (preferredContainerUUID.length && [d[@"container"] isKindOfClass:[NSString class]] &&
                [preferredContainerUUID caseInsensitiveCompare:d[@"container"]] == NSOrderedSame) {
                if (refTs > bestPrefTs) {
                    bestPrefTs = refTs;
                    bestPref = d;
                }
            }
        }

        NSDictionary *chosen = bestPref ?: best;
        if (!chosen) {
            return @{
                @"ok": @YES,
                @"alive": @NO,
                @"main_lag_ms": [NSNull null],
                @"last_main_ts": [NSNull null],
                @"age_s": [NSNull null],
                @"pid": [NSNull null],
                @"container": [NSNull null]
            };
        }
        double mainTs = [chosen[@"main_ts"] doubleValue];
        double lagMs = [chosen[@"lag_ms"] doubleValue];
        double ageS = mainTs > 0 ? (now - mainTs) : 9999.0;
        if (ageS < 0.0) ageS = 0.0;
        BOOL alive = (ageS < 3.0 && lagMs < 2000.0);
        NSString *container = ([chosen[@"container"] isKindOfClass:[NSString class]] && [(NSString *)chosen[@"container"] length] > 0)
            ? chosen[@"container"] : nil;
        NSMutableDictionary *hout = [@{
            @"ok": @YES,
            @"alive": @(alive),
            @"main_lag_ms": HXTMRound2(lagMs),
            @"last_main_ts": HXTMRound2(mainTs),
            @"age_s": HXTMRound2(ageS),
            @"pid": chosen[@"pid"] ?: (id)[NSNull null],
            @"container": container ?: (id)[NSNull null]
        } mutableCopy];
        // hun117: где был главный поток в момент последней записи heartbeat.
        id bc = chosen[@"main_breadcrumb"];
        hout[@"main_breadcrumb"] = [bc isKindOfClass:[NSString class]] ? bc : (id)[NSNull null];
        id bts = chosen[@"breadcrumb_ts"];
        if ([bts isKindOfClass:[NSNumber class]] && [bts doubleValue] > 0) {
            double bage = now - [bts doubleValue];
            hout[@"breadcrumb_age_s"] = HXTMRound2(bage < 0 ? 0 : bage);
        } else {
            hout[@"breadcrumb_age_s"] = chosen[@"breadcrumb_age_s"] ?: (id)[NSNull null];
        }
        return hout;
    } @catch (NSException *e) {
        return @{
            @"ok": @NO,
            @"alive": @NO,
            @"error": @"exception",
            @"main_lag_ms": [NSNull null],
            @"last_main_ts": [NSNull null],
            @"age_s": [NSNull null],
            @"pid": [NSNull null],
            @"container": [NSNull null]
        };
    }
}

#pragma mark - 6. Runtime Introspection

static NSArray<NSString *> *HXTMSelectorsForClass(Class cls, NSUInteger limit) {
    NSMutableArray<NSString *> *sels = [NSMutableArray array];
    if (!cls) return sels;
    unsigned int cmCount = 0;
    Method *cmList = class_copyMethodList(object_getClass(cls), &cmCount);
    if (cmList) {
        for (unsigned int i = 0; i < cmCount && sels.count < limit; i++) {
            const char *s = sel_getName(method_getName(cmList[i]));
            if (s) [sels addObject:[NSString stringWithFormat:@"+%s", s]];
        }
        free(cmList);
    }
    unsigned int mCount = 0;
    Method *mList = class_copyMethodList(cls, &mCount);
    if (mList) {
        for (unsigned int i = 0; i < mCount && sels.count < limit; i++) {
            const char *s = sel_getName(method_getName(mList[i]));
            if (s) [sels addObject:[NSString stringWithFormat:@"-%s", s]];
        }
        free(mList);
    }
    return sels;
}

NSDictionary *HuntXGuestIntrospect(NSString *prefix, NSInteger maxClasses) {
    if (!HuntXGuestFlag(@"introspect")) {
        return @{@"ok": @NO, @"error": @"disabled_by_flag", @"guest_active": @YES, @"classes": @[], @"matches": @[]};
    }
    if (maxClasses < 1) maxClasses = 1;
    if (maxClasses > 1000) maxClasses = 1000;
    const char *pref = ([prefix isKindOfClass:[NSString class]] && prefix.length > 0) ? prefix.UTF8String : "";
    size_t prefLen = strlen(pref);

    NSMutableArray<NSString *> *classNames = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *matches = [NSMutableArray array];
    unsigned int count = 0;
    Class *classes = objc_copyClassList(&count);
    if (classes) {
        @try {
            for (unsigned int i = 0; i < count && (NSInteger)classNames.count < maxClasses; i++) {
                Class cls = classes[i];
                const char *name = class_getName(cls);
                if (!name) continue;
                if (prefLen > 0 && strncmp(name, pref, prefLen) != 0) continue;
                NSString *nsName = @(name);
                [classNames addObject:nsName];
                [matches addObject:@{
                    @"cls": nsName,
                    @"selectors": HXTMSelectorsForClass(cls, 120)
                }];
            }
        } @catch (NSException *e) {
        } @finally {
            free(classes);
        }
    }
    return @{
        @"ok": @YES,
        @"guest_active": @YES,
        @"prefix": prefix ?: @"",
        @"count": @(classNames.count),
        @"classes": classNames,
        @"matches": matches
    };
}

#pragma mark - Start

void HuntXGuestTelemetryStart(NSString *containerUUID, NSString *ipcDirectory) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // hun116: хуки ставятся при старте только если флаг включён на момент старта.
        HuntXGuestFlagsStartup(ipcDirectory);
        if (HXFLStartupFlag(@"keyboard")) HXTMInstallKeyboardObservers();
        if (HXFLStartupFlag(@"toasts")) HXTMInstallToastHook();
        if (HXFLStartupFlag(@"heartbeat")) HXTMStartHeartbeat(containerUUID, ipcDirectory);
    });
}
