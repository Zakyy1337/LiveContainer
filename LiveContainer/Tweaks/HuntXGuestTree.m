//
//  HuntXGuestTree.m
//  LiveContainer
//
//  HuntX: дерево view гостевого приложения.
//  Гость (LiveProcess) раз в ~120 мс смотрит request.json в App Group; если появился новый id,
//  обходит свои UIWindow на main thread и пишет resp-<id>-<pid>.json. Мост в LC пишет запрос и ждёт ответ.
//

#import "HuntXGuestTree.h"
#import "LCSharedUtils.h"
#import "utils.h"
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <unistd.h>
#import <math.h>

static NSString *const kHXGTDirName = @"HuntXGuestTree";
static const NSTimeInterval kHXGTPollInterval = 0.12;
static const NSTimeInterval kHXGTRequestMaxAge = 15.0;
static const NSInteger kHXGTMaxDepth = 120;

static NSString *gHXGTContainerUUID = nil;

#pragma mark - Paths

static NSString *HXGTDirectory(void) {
    NSString *group = nil;
    @try {
        // В госте хук NSFileManager отдаёт lcAppGroupPath для группы LC — тот же каталог, что видит хост.
        group = [NSUserDefaults lcAppGroupPath];
        if (group.length == 0) {
            group = [LCSharedUtils appGroupPath].path;
        }
    } @catch (NSException *e) {
        group = nil;
    }
    if (group.length == 0) return nil;
    return [[group stringByAppendingPathComponent:@"LiveContainer"] stringByAppendingPathComponent:kHXGTDirName];
}

static BOOL HXGTWriteJSONAtomic(NSDictionary *obj, NSString *path) {
    @try {
        if (![NSJSONSerialization isValidJSONObject:obj]) return NO;
        NSData *data = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
        if (!data) return NO;
        return [data writeToFile:path options:NSDataWritingAtomic error:nil];
    } @catch (NSException *e) {
        return NO;
    }
}

static NSDictionary *HXGTReadJSON(NSString *path) {
    @try {
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data.length) return nil;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        return [obj isKindOfClass:[NSDictionary class]] ? obj : nil;
    } @catch (NSException *e) {
        return nil;
    }
}

static NSNumber *HXGTRound(CGFloat v) {
    if (!isfinite((double)v)) return @(0);
    return @(((double)llround((double)v * 100.0)) / 100.0);
}

static NSString *HXGTClip(NSString *s) {
    if (![s isKindOfClass:[NSString class]]) return nil;
    if (s.length > 300) return [s substringToIndex:300];
    return s;
}

#pragma mark - Tree walk (main thread)

static NSArray<UIWindow *> *HXGTAllWindows(void) {
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return windows;
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in app.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (![windows containsObject:w]) [windows addObject:w];
            }
        }
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    for (UIWindow *w in app.windows) {
        if (![windows containsObject:w]) [windows addObject:w];
    }
#pragma clang diagnostic pop
    // Стабильная сортировка по уровню окна: нижние окна первыми.
    return [windows sortedArrayWithOptions:NSSortStable usingComparator:^NSComparisonResult(UIWindow *a, UIWindow *b) {
        if (a.windowLevel < b.windowLevel) return NSOrderedAscending;
        if (a.windowLevel > b.windowLevel) return NSOrderedDescending;
        return NSOrderedSame;
    }];
}

static CGRect HXGTScreenFrame(UIView *view) {
    UIWindow *window = [view isKindOfClass:[UIWindow class]] ? (UIWindow *)view : view.window;
    if (!window) return CGRectNull;
    CGRect inWindow = [view convertRect:view.bounds toView:window];
    UIScreen *screen = window.screen ?: [UIScreen mainScreen];
    CGRect onScreen = [window convertRect:inWindow toCoordinateSpace:screen.coordinateSpace];
    return onScreen;
}

static BOOL HXGTIsSecure(UIView *view) {
    if ([view isKindOfClass:[UITextField class]]) {
        return ((UITextField *)view).secureTextEntry;
    }
    if ([view conformsToProtocol:@protocol(UITextInputTraits)] &&
        [view respondsToSelector:@selector(isSecureTextEntry)]) {
        return [(id<UITextInputTraits>)view isSecureTextEntry];
    }
    return NO;
}

static BOOL HXGTInteractive(UIView *view) {
    if ([view isKindOfClass:[UIControl class]]) return YES;
    if (view.gestureRecognizers.count > 0) return YES;
    if (view.isAccessibilityElement && (view.accessibilityTraits & UIAccessibilityTraitButton)) return YES;
    return NO;
}

static void HXGTFillText(UIView *view, NSMutableDictionary *el, BOOL secure) {
    NSString *text = nil;
    if ([view isKindOfClass:[UILabel class]]) {
        text = ((UILabel *)view).text;
    } else if ([view isKindOfClass:[UIButton class]]) {
        UIButton *b = (UIButton *)view;
        text = b.titleLabel.text ?: [b titleForState:UIControlStateNormal];
    } else if ([view isKindOfClass:[UITextField class]]) {
        UITextField *tf = (UITextField *)view;
        if (tf.placeholder.length) el[@"placeholder"] = HXGTClip(tf.placeholder);
        text = secure ? nil : tf.text;
    } else if ([view isKindOfClass:[UITextView class]]) {
        text = secure ? nil : ((UITextView *)view).text;
    } else if ([view isKindOfClass:[UISearchBar class]]) {
        UISearchBar *sb = (UISearchBar *)view;
        if (sb.placeholder.length) el[@"placeholder"] = HXGTClip(sb.placeholder);
        text = sb.text;
    }
    if (secure) {
        el[@"text"] = @"";
    } else {
        el[@"text"] = (text.length ? HXGTClip(text) : @"") ?: @"";
    }
    if (!secure) {
        NSString *value = nil;
        @try { value = view.accessibilityValue; } @catch (NSException *e) { value = nil; }
        if ([value isKindOfClass:[NSString class]] && value.length && ![value isEqualToString:text]) {
            el[@"value"] = HXGTClip(value);
        }
    }
}

typedef struct {
    NSInteger max;
    BOOL visibleOnly;
    CGRect screen;
    BOOL truncated;
    NSInteger visited;
} HXGTWalk;

static void HXGTVisit(UIView *view, NSInteger depth, BOOL ancestorsVisible, HXGTWalk *st, NSMutableArray *out) {
    if (!view || depth > kHXGTMaxDepth) return;
    if (st->visited++ > 20000) { st->truncated = YES; return; }

    BOOL hidden = view.hidden;
    CGFloat alpha = view.alpha;
    BOOL selfVisible = ancestorsVisible && !hidden && alpha >= 0.05;
    CGRect frame = CGRectNull;
    @try { frame = HXGTScreenFrame(view); } @catch (NSException *e) { frame = CGRectNull; }
    BOOL hasFrame = !CGRectIsNull(frame) && !CGRectIsInfinite(frame);
    BOOL zero = !hasFrame || frame.size.width < 0.5 || frame.size.height < 0.5;
    BOOL offscreen = hasFrame && !CGRectIntersectsRect(frame, st->screen);
    BOOL emit = st->visibleOnly ? (selfVisible && !zero && !offscreen) : YES;

    if (emit) {
        if ((NSInteger)out.count >= st->max) {
            st->truncated = YES;
            return;
        }
        @try {
            BOOL secure = HXGTIsSecure(view);
            NSMutableDictionary *el = [NSMutableDictionary dictionary];
            el[@"cls"] = NSStringFromClass([view class]) ?: @"";
            NSString *label = nil;
            @try { label = view.accessibilityLabel; } @catch (NSException *e) { label = nil; }
            el[@"label"] = HXGTClip(label) ?: @"";
            HXGTFillText(view, el, secure);
            CGRect f = hasFrame ? frame : CGRectZero;
            el[@"frame"] = @{@"x": HXGTRound(f.origin.x), @"y": HXGTRound(f.origin.y),
                             @"w": HXGTRound(f.size.width), @"h": HXGTRound(f.size.height)};
            BOOL enabled = view.userInteractionEnabled;
            if ([view isKindOfClass:[UIControl class]]) enabled = ((UIControl *)view).enabled;
            el[@"enabled"] = @(enabled);
            el[@"hidden"] = @(hidden);
            el[@"alpha"] = HXGTRound(alpha);
            el[@"secure"] = @(secure);
            el[@"interactive"] = @(HXGTInteractive(view));
            el[@"depth"] = @(depth);
            NSString *ident = nil;
            @try { ident = view.accessibilityIdentifier; } @catch (NSException *e) { ident = nil; }
            if ([ident isKindOfClass:[NSString class]] && ident.length) el[@"id"] = HXGTClip(ident);
            if ([view isKindOfClass:[UIWindow class]]) el[@"window_level"] = HXGTRound(((UIWindow *)view).windowLevel);
            [out addObject:el];
        } @catch (NSException *e) {
            // Один битый view не должен ломать весь ответ.
        }
    }

    // Скрытое поддерево при visible=1 не обходим; нулевой/заэкранный контейнер — обходим (дети могут быть видны).
    if (st->visibleOnly && !selfVisible) return;
    if (st->truncated && (NSInteger)out.count >= st->max) return;
    NSArray<UIView *> *subs = nil;
    @try { subs = [view.subviews copy]; } @catch (NSException *e) { subs = nil; }
    for (UIView *sub in subs) {
        HXGTVisit(sub, depth + 1, selfVisible, st, out);
        if (st->truncated && (NSInteger)out.count >= st->max) return;
    }
}

static NSDictionary *HXGTDumpOnMain(NSInteger maxElements, BOOL visibleOnly) {
    NSMutableDictionary *resp = [NSMutableDictionary dictionary];
    NSMutableArray *elements = [NSMutableArray array];
    UIScreen *screen = [UIScreen mainScreen];
    CGRect sb = screen.bounds;
    resp[@"screen"] = @{@"w": HXGTRound(sb.size.width), @"h": HXGTRound(sb.size.height), @"scale": HXGTRound(screen.scale)};
    resp[@"bundle"] = [NSBundle mainBundle].bundleIdentifier ?: @"";
    resp[@"pid"] = @(getpid());
    if (gHXGTContainerUUID.length) resp[@"container"] = gHXGTContainerUUID;

    HXGTWalk st;
    st.max = maxElements;
    st.visibleOnly = visibleOnly;
    st.screen = sb;
    st.truncated = NO;
    st.visited = 0;

    NSArray<UIWindow *> *windows = HXGTAllWindows();
    resp[@"windows"] = @(windows.count);
    for (UIWindow *w in windows) {
        @try {
            HXGTVisit(w, 0, YES, &st, elements);
        } @catch (NSException *e) {
        }
        if (st.truncated && (NSInteger)elements.count >= maxElements) break;
    }
    resp[@"ok"] = @YES;
    resp[@"guest_active"] = @YES;
    resp[@"count"] = @(elements.count);
    resp[@"truncated"] = @(st.truncated);
    resp[@"elements"] = elements;
    return resp;
}

NSDictionary *HuntXGuestTreeDumpCurrentProcess(NSInteger maxElements, BOOL visibleOnly, NSTimeInterval timeout) {
    if ([NSThread isMainThread]) {
        @try {
            return HXGTDumpOnMain(maxElements, visibleOnly);
        } @catch (NSException *e) {
            return @{@"ok": @NO, @"error": @"exception", @"detail": e.reason ?: @""};
        }
    }
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSMutableDictionary *box = [NSMutableDictionary dictionary];
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            NSDictionary *r = nil;
            @try {
                r = HXGTDumpOnMain(maxElements, visibleOnly);
            } @catch (NSException *e) {
                r = @{@"ok": @NO, @"error": @"exception", @"detail": e.reason ?: @""};
            }
            @synchronized (box) {
                box[@"r"] = r ?: @{@"ok": @NO, @"error": @"empty"};
            }
            dispatch_semaphore_signal(sem);
        }
    });
    long timedOut = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)));
    if (timedOut != 0) {
        return @{@"ok": @NO, @"error": @"main_thread_timeout", @"guest_active": @YES};
    }
    @synchronized (box) {
        return box[@"r"];
    }
}

#pragma mark - Guest side (LiveProcess)

static void HXGTCleanupOld(NSString *dir) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDate *now = [NSDate date];
    for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
        if (![name hasPrefix:@"resp-"]) continue;
        NSString *p = [dir stringByAppendingPathComponent:name];
        NSDate *mod = [[fm attributesOfItemAtPath:p error:nil] fileModificationDate];
        if (mod && [now timeIntervalSinceDate:mod] > 60.0) [fm removeItemAtPath:p error:nil];
    }
}

static void HXGTGuestPoll(NSString *dir) {
    static NSString *lastId = nil;
    static NSUInteger ticks = 0;
    @try {
        if ((ticks++ % 250) == 0) HXGTCleanupOld(dir);
        NSDictionary *req = HXGTReadJSON([dir stringByAppendingPathComponent:@"request.json"]);
        NSString *rid = req[@"id"];
        if (![rid isKindOfClass:[NSString class]] || rid.length == 0) return;
        if (lastId && [rid isEqualToString:lastId]) return;
        NSTimeInterval ts = [req[@"ts"] doubleValue];
        if (ts > 0 && fabs([[NSDate date] timeIntervalSince1970] - ts) > kHXGTRequestMaxAge) {
            lastId = [rid copy];
            return;
        }
        lastId = [rid copy];
        NSInteger maxElements = req[@"max"] ? [req[@"max"] integerValue] : 600;
        if (maxElements < 1) maxElements = 1;
        if (maxElements > 5000) maxElements = 5000;
        BOOL visibleOnly = req[@"visible"] ? [req[@"visible"] boolValue] : YES;
        NSMutableDictionary *resp = [HuntXGuestTreeDumpCurrentProcess(maxElements, visibleOnly, 1.5) mutableCopy];
        resp[@"id"] = rid;
        resp[@"source"] = @"liveprocess";
        NSString *safeId = [[rid componentsSeparatedByCharactersInSet:[[NSCharacterSet alphanumericCharacterSet] invertedSet]] componentsJoinedByString:@""];
        NSString *name = [NSString stringWithFormat:@"resp-%@-%d.json", safeId, getpid()];
        HXGTWriteJSONAtomic(resp, [dir stringByAppendingPathComponent:name]);
    } @catch (NSException *e) {
        NSLog(@"[HuntXGuestTree] poll exception: %@", e);
    }
}

void HuntXGuestTreeStart(NSString *containerUUID) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gHXGTContainerUUID = [containerUUID copy];
        dispatch_queue_t q = dispatch_queue_create("com.huntx.guesttree.guest", DISPATCH_QUEUE_SERIAL);
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                                  (uint64_t)(kHXGTPollInterval * NSEC_PER_SEC), (uint64_t)(0.03 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(timer, ^{
            NSString *dir = HXGTDirectory();
            if (!dir) return;
            HXGTGuestPoll(dir);
        });
        dispatch_resume(timer);
        // Держим таймер живым на всё время процесса.
        static dispatch_source_t retainedTimer;
        retainedTimer = timer;
        NSLog(@"[HuntXGuestTree] guest watcher started");
    });
}

#pragma mark - Host side (LC bridge)

NSDictionary *HuntXGuestTreeRequestFromHost(NSInteger maxElements, BOOL visibleOnly, NSString *preferredContainerUUID, NSTimeInterval timeout) {
    NSString *dir = HXGTDirectory();
    NSMutableDictionary *fail = [NSMutableDictionary dictionary];
    fail[@"ok"] = @NO;
    fail[@"guest_active"] = @NO;
    fail[@"count"] = @(0);
    fail[@"truncated"] = @NO;
    fail[@"elements"] = @[];
    if (!dir) {
        fail[@"error"] = @"app_group_unavailable";
        return fail;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];

    NSString *rid = [[[NSUUID UUID] UUIDString] stringByReplacingOccurrencesOfString:@"-" withString:@""];
    NSDictionary *req = @{@"id": rid, @"max": @(maxElements), @"visible": @(visibleOnly),
                          @"ts": @([[NSDate date] timeIntervalSince1970])};
    if (!HXGTWriteJSONAtomic(req, [dir stringByAppendingPathComponent:@"request.json"])) {
        fail[@"error"] = @"request_write_failed";
        return fail;
    }

    NSString *prefix = [NSString stringWithFormat:@"resp-%@-", rid];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    NSMutableArray<NSDictionary *> *answers = [NSMutableArray array];
    NSDate *firstSeen = nil;
    while ([[NSDate date] compare:deadline] == NSOrderedAscending) {
        [answers removeAllObjects];
        for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil]) {
            if (![name hasPrefix:prefix] || ![name hasSuffix:@".json"]) continue;
            NSDictionary *r = HXGTReadJSON([dir stringByAppendingPathComponent:name]);
            if (r) [answers addObject:r];
        }
        if (answers.count > 0) {
            if (!firstSeen) firstSeen = [NSDate date];
            // Дать ещё 150 мс другим гостевым процессам, если их несколько.
            if ([[NSDate date] timeIntervalSinceDate:firstSeen] >= 0.15) break;
        }
        usleep(40 * 1000);
    }

    if (answers.count == 0) {
        fail[@"error"] = @"guest_not_responding";
        fail[@"hint"] = @"Нет ответа от LiveProcess: гость не запущен, запущен не в multitask, или сборка гостя без /guest/tree.";
        return fail;
    }

    // Если ответили несколько процессов (основной гость + его расширения), берём самый содержательный.
    // Сначала среди процессов активного контейнера, если такие есть.
    NSMutableArray<NSDictionary *> *pool = [NSMutableArray array];
    if (preferredContainerUUID.length) {
        for (NSDictionary *r in answers) {
            if ([r[@"container"] isKindOfClass:[NSString class]] &&
                [preferredContainerUUID caseInsensitiveCompare:r[@"container"]] == NSOrderedSame) {
                [pool addObject:r];
            }
        }
    }
    if (pool.count == 0) [pool addObjectsFromArray:answers];
    NSDictionary *chosen = nil;
    for (NSDictionary *r in pool) {
        if (!chosen || [r[@"count"] integerValue] > [chosen[@"count"] integerValue]) chosen = r;
    }
    NSMutableDictionary *out = [chosen mutableCopy];
    [out removeObjectForKey:@"id"];
    out[@"responders"] = @(answers.count);
    for (NSDictionary *r in answers) {
        [fm removeItemAtPath:[dir stringByAppendingPathComponent:[NSString stringWithFormat:@"resp-%@-%@.json", rid, r[@"pid"] ?: @""]] error:nil];
    }
    return out;
}
