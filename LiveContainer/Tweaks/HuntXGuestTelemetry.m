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
static id HXTMSafeCallId(id target, const char *selName) {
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
static NSNumber *HXTMSafeCallBool(id target, const char *selName) {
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

#pragma mark - 1. Account (best-effort)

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

id HuntXGuestAccountSnapshot(void) {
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

#pragma mark - 2. Keyboard

static BOOL gHXKBVisible = NO;
static CGRect gHXKBFrame = {{0, 0}, {0, 0}};
static double gHXKBTs = 0.0;

static void HXTMInstallKeyboardObservers(void) {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    void (^onChange)(NSNotification *) = ^(NSNotification *note) {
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
        }
    };
    void (^onHide)(NSNotification *) = ^(NSNotification *note) {
        gHXKBVisible = NO;
        gHXKBFrame = CGRectZero;
        gHXKBTs = [[NSDate date] timeIntervalSince1970];
    };
    [nc addObserverForName:UIKeyboardWillChangeFrameNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:onChange];
    [nc addObserverForName:UIKeyboardDidChangeFrameNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:onChange];
    [nc addObserverForName:UIKeyboardWillHideNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:onHide];
    [nc addObserverForName:UIKeyboardDidHideNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:onHide];
}

NSDictionary *HuntXGuestKeyboardSnapshot(void) {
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
    if (!self.window || ![NSThread isMainThread]) return;
    if (!HXTMIsToastClass(object_getClass(self))) return;
    @try {
        NSMutableArray<NSString *> *probe = [NSMutableArray array];
        NSInteger visited = 0;
        HXTMCollectToastLabels(self, probe, 0, &visited);
        if (probe.count > 0) {
            HXTMRecordToast(self);
        } else {
            __weak UIView *weakSelf = self;
            dispatch_async(dispatch_get_main_queue(), ^{
                @try {
                    UIView *v = weakSelf;
                    if (v && v.window) HXTMRecordToast(v);
                } @catch (NSException *e) {
                }
            });
        }
    } @catch (NSException *e) {
    }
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

id HuntXGuestPlayerSnapshot(NSArray *topWindows) {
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
        if (!player) {
            NSInteger lv = 0;
            player = HXTMFindAVPlayerInLayer(cell.layer, 0, &lv);
        }

        // Попробовать достать awemeId / модель из ячейки или её responder-цепочки (VC).
        NSString *itemId = nil;
        id awemeModel = nil;
        NSMutableArray *holders = [NSMutableArray arrayWithObject:cell];
        UIResponder *resp = cell.nextResponder;
        for (int i = 0; i < 4 && resp; i++, resp = resp.nextResponder) {
            if ([resp isKindOfClass:[UIViewController class]]) {
                [holders addObject:resp];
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
            if (!player) {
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
        return @{
            @"item_id": itemId ?: (id)[NSNull null],
            @"author": author ?: (id)[NSNull null],
            @"desc": desc ?: (id)[NSNull null],
            @"playing": playing ?: (id)[NSNull null],
            @"position_s": positionS ?: (id)[NSNull null],
            @"duration_s": durationS ?: (id)[NSNull null],
            @"changed_ts": gHXPlayerChangedTs > 0 ? HXTMRound2(gHXPlayerChangedTs) : (id)[NSNull null],
            @"watched_s": watchedS ?: (id)[NSNull null],
            @"source": source
        };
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
                if (dir.length > 0) {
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
                        NSData *data = [NSJSONSerialization dataWithJSONObject:hb options:0 error:nil];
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
    return @{
        @"main_ts": HXTMRound2(mainTs),
        @"lag_ms": HXTMRound2(lagMs),
        @"pid": @(getpid())
    };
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
        return @{
            @"ok": @YES,
            @"alive": @(alive),
            @"main_lag_ms": HXTMRound2(lagMs),
            @"last_main_ts": HXTMRound2(mainTs),
            @"age_s": HXTMRound2(ageS),
            @"pid": chosen[@"pid"] ?: (id)[NSNull null],
            @"container": container ?: (id)[NSNull null]
        };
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
        HXTMInstallKeyboardObservers();
        HXTMInstallToastHook();
        HXTMStartHeartbeat(containerUUID, ipcDirectory);
    });
}
