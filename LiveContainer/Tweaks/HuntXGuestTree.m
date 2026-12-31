//
//  HuntXGuestTree.m
//  LiveContainer
//
//  HuntX: дерево view гостевого приложения.
//  Гость (LiveProcess) раз в ~120 мс смотрит request.json в App Group; если появился новый id,
//  обходит свои UIWindow на main thread и пишет resp-<id>-<pid>.json. Мост в LC пишет запрос и ждёт ответ.
//

#import "HuntXGuestTree.h"
#import "HuntXGuestModals.h"
#import "HuntXGuestTelemetry.h"
#import "LCSharedUtils.h"
#import "utils.h"
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <unistd.h>
#import <math.h>
#import <string.h>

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

#pragma mark - Foreground scene and hit testing (main thread)

static UIWindowScene *HXGTForegroundScene(NSArray<UIWindow *> *windows) {
    UIWindowScene *active = nil;
    UIWindowScene *inactive = nil;
    for (UIWindow *w in windows) {
        @try {
            UIWindowScene *scene = w.windowScene;
            if (!scene) continue;
            UISceneActivationState state = scene.activationState;
            if (state == UISceneActivationStateForegroundActive) {
                if (!active || w.isKeyWindow) active = scene;
            } else if (state == UISceneActivationStateForegroundInactive) {
                if (!inactive || w.isKeyWindow) inactive = scene;
            }
        } @catch (NSException *e) {
        }
    }
    return active ?: inactive;
}

// windows — снизу вверх. Результат: окна текущей foreground-сцены сверху вниз.
static NSArray<UIWindow *> *HXGTForegroundWindows(NSArray<UIWindow *> *windows) {
    UIWindowScene *scene = HXGTForegroundScene(windows);
    NSMutableArray<UIWindow *> *result = [NSMutableArray array];
    for (UIWindow *w in [windows reverseObjectEnumerator]) {
        if (!scene || w.windowScene == scene) [result addObject:w];
    }
    return result;
}

static BOOL HXGTEffectiveView(UIView *view) {
    CGFloat product = 1.0;
    NSInteger guardCount = 0;
    for (UIView *v = view; v && guardCount < 256; v = v.superview, guardCount++) {
        product *= v.alpha;
        if (v.hidden) return NO;
    }
    return product >= 0.05;
}

static UIView *HXGTHitTestScreen(CGPoint screenPoint, NSArray<UIWindow *> *topWindows, NSMutableDictionary *cache) {
    NSString *key = [NSString stringWithFormat:@"%.3f,%.3f", (double)screenPoint.x, (double)screenPoint.y];
    id cached = cache[key];
    if (cached) return (cached == [NSNull null]) ? nil : (UIView *)cached;

    UIView *hit = nil;
    for (UIWindow *w in topWindows) {
        @try {
            if (w.hidden || w.alpha <= 0.01 || !w.userInteractionEnabled) continue;
            UIScreen *screen = w.screen ?: [UIScreen mainScreen];
            CGPoint pt = [w convertPoint:screenPoint fromCoordinateSpace:screen.coordinateSpace];
            if (![w pointInside:pt withEvent:nil]) continue;
            hit = [w hitTest:pt withEvent:nil];
            // Прозрачное окно (например, клавиатурное), вернувшее nil, пропускает касание ниже.
            if (hit) break;
        } @catch (NSException *e) {
            hit = nil;
        }
    }
    if (hit) {
        cache[key] = hit;
    } else {
        cache[key] = [NSNull null];
    }
    return hit;
}

#pragma mark - View controllers

static NSArray<UIView *> *HXGTViewChain(UIView *view) {
    NSMutableArray<UIView *> *chain = [NSMutableArray array];
    NSInteger guardCount = 0;
    for (UIView *v = view; v && guardCount < 256; v = v.superview, guardCount++) {
        [chain insertObject:v atIndex:0];
    }
    return chain;
}

// YES, если a рисуется выше b.
static BOOL HXGTViewIsAbove(UIView *a, UIView *b) {
    NSArray<UIView *> *ca = HXGTViewChain(a);
    NSArray<UIView *> *cb = HXGTViewChain(b);
    NSUInteger i = 0;
    while (i < ca.count && i < cb.count && ca[i] == cb[i]) i++;
    if (i == 0 || i >= ca.count || i >= cb.count) return NO;
    UIView *parent = ca[i - 1];
    UIView *a1 = ca[i];
    UIView *b1 = cb[i];
    if (a1.layer.zPosition != b1.layer.zPosition) return a1.layer.zPosition > b1.layer.zPosition;
    NSArray<UIView *> *subs = parent.subviews;
    NSUInteger ia = [subs indexOfObjectIdenticalTo:a1];
    NSUInteger ib = [subs indexOfObjectIdenticalTo:b1];
    if (ia == NSNotFound || ib == NSNotFound) return NO;
    return ia > ib;
}

static BOOL HXGTControllerVisible(UIViewController *vc, UIWindow *window) {
    if (!vc || !vc.isViewLoaded) return NO;
    UIView *v = vc.viewIfLoaded;
    if (!v || v.window != window) return NO;
    return HXGTEffectiveView(v);
}

static BOOL HXGTControllerCoversScreen(UIViewController *vc, UIWindow *window) {
    if (!HXGTControllerVisible(vc, window)) return NO;
    CGRect sb = (window.screen ?: [UIScreen mainScreen]).bounds;
    CGRect f = HXGTScreenFrame(vc.viewIfLoaded);
    if (CGRectIsNull(f) || CGRectIsInfinite(f)) return NO;
    CGRect inter = CGRectIntersection(f, sb);
    if (CGRectIsNull(inter)) return NO;
    return inter.size.width >= sb.size.width * 0.9 && inter.size.height >= sb.size.height * 0.8;
}

static void HXGTAddControllers(NSMutableDictionary *resp, NSArray<UIWindow *> *topWindows) {
    resp[@"top_vc"] = [NSNull null];
    resp[@"vc_stack"] = @[];
    resp[@"presented"] = [NSNull null];
    resp[@"key_window"] = [NSNull null];

    NSMutableArray<NSString *> *stack = [NSMutableArray array];
    @try {
        UIWindow *key = nil;
        for (UIWindow *w in topWindows) {
            if (w.isKeyWindow && !w.hidden) { key = w; break; }
        }
        if (key) resp[@"key_window"] = NSStringFromClass([key class]) ?: @"";

        UIWindow *window = key;
        if (!window || !window.rootViewController) {
            // Клавиатурное окно может не иметь rootViewController: берём окно с корнем.
            UIWindow *fallback = nil;
            for (UIWindow *w in topWindows) {
                if (w.hidden || w.alpha < 0.05 || !w.rootViewController) continue;
                if (!fallback) fallback = w;
                if (w.windowLevel == UIWindowLevelNormal) {
                    fallback = w;
                    break;
                }
            }
            window = fallback;
        }
        if (!key && window) resp[@"key_window"] = NSStringFromClass([window class]) ?: @"";

        UIViewController *vc = window.rootViewController;
        NSMutableArray<UIViewController *> *seen = [NSMutableArray array];
        for (NSInteger step = 0; vc && step < 64; step++) {
            if ([seen indexOfObjectIdenticalTo:vc] != NSNotFound) break;
            [seen addObject:vc];
            [stack addObject:NSStringFromClass([vc class]) ?: @""];

            UIViewController *next = nil;
            UIViewController *presented = vc.presentedViewController;
            if (presented && !presented.isBeingDismissed && HXGTControllerVisible(presented, window)) {
                next = presented;
                resp[@"presented"] = NSStringFromClass([presented class]) ?: @"";
            }
            if (!next && [vc isKindOfClass:[UINavigationController class]]) {
                UIViewController *top = ((UINavigationController *)vc).topViewController;
                if (HXGTControllerVisible(top, window)) next = top;
            }
            if (!next && [vc isKindOfClass:[UITabBarController class]]) {
                UIViewController *selected = ((UITabBarController *)vc).selectedViewController;
                if (HXGTControllerVisible(selected, window)) next = selected;
            }
            if (!next) {
                for (UIViewController *child in vc.childViewControllers) {
                    if (!HXGTControllerCoversScreen(child, window)) continue;
                    if (!next || HXGTViewIsAbove(child.viewIfLoaded, next.viewIfLoaded)) next = child;
                }
            }
            vc = next;
        }
    } @catch (NSException *e) {
    }
    resp[@"vc_stack"] = [stack copy];
    NSString *topClass = stack.lastObject;
    if (topClass) resp[@"top_vc"] = topClass;
}

static BOOL HXGTIsTextInput(UIView *view) {
    return [view isKindOfClass:[UITextField class]] || [view isKindOfClass:[UITextView class]];
}

static BOOL HXGTIsSecure(UIView *view) {
    if ([view isKindOfClass:[UITextField class]]) {
        return ((UITextField *)view).secureTextEntry;
    }
    // hun117: UITextView — только собственное свойство, без UITextInputTraits у чужих классов.
    if ([view isKindOfClass:[UITextView class]]) {
        return ((UITextView *)view).secureTextEntry;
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

// hun117: у UITextField/UITextView читаем ТОЛЬКО .text/.placeholder/.isSecureTextEntry/.isFirstResponder.
// Никаких accessibilityValue/accessibilityLabel и методов протокола UITextInput.
static void HXGTFillText(UIView *view, NSMutableDictionary *el, BOOL secure) {
    NSString *text = nil;
    BOOL isInput = HXGTIsTextInput(view);
    BOOL readInputs = HuntXGuestFlag(@"tree_text_inputs");
    if ([view isKindOfClass:[UILabel class]]) {
        text = ((UILabel *)view).text;
    } else if ([view isKindOfClass:[UIButton class]]) {
        UIButton *b = (UIButton *)view;
        text = b.titleLabel.text ?: [b titleForState:UIControlStateNormal];
    } else if ([view isKindOfClass:[UITextField class]]) {
        if (readInputs) {
            UITextField *tf = (UITextField *)view;
            if (tf.placeholder.length) el[@"placeholder"] = HXGTClip(tf.placeholder);
            text = secure ? nil : tf.text;
            el[@"first_responder"] = @(tf.isFirstResponder);
        }
    } else if ([view isKindOfClass:[UITextView class]]) {
        if (readInputs) {
            UITextView *tv = (UITextView *)view;
            text = secure ? nil : tv.text;
            el[@"first_responder"] = @(tv.isFirstResponder);
        }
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
    if (!secure && !isInput) {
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
    BOOL onscreenOnly;
    CGRect screen;
    BOOL truncated;
    NSInteger visited;
    NSInteger filtered;
    // Объекты удерживаются локальными переменными HXGTDumpOnMain на всё время обхода.
    __unsafe_unretained NSArray<UIWindow *> *topWindows;
    __unsafe_unretained NSMutableDictionary *hitCache;
    // hun117
    BOOL hitTest;        // tree_hit_test
    BOOL budgetHit;
    double budgetMs;     // tree_budget_ms, 0 = без лимита
    CFAbsoluteTime t0;
} HXGTWalk;

static BOOL HXGTBudgetExceeded(HXGTWalk *st) {
    if (st->budgetHit) return YES;
    if (st->budgetMs <= 0) return NO;
    // Проверяем время не на каждом view, а раз в 8 посещений.
    if ((st->visited & 7) != 0) return NO;
    double elapsedMs = (CFAbsoluteTimeGetCurrent() - st->t0) * 1000.0;
    if (elapsedMs > st->budgetMs) {
        st->budgetHit = YES;
        st->truncated = YES;
        return YES;
    }
    return NO;
}

static void HXGTVisit(UIView *view, NSInteger depth, BOOL ancestorsVisible, CGFloat parentAlpha, HXGTWalk *st, NSMutableArray *out) {
    if (!view || depth > kHXGTMaxDepth) return;
    if (st->budgetHit) return;
    if (st->visited++ > 20000) { st->truncated = YES; return; }
    if (HXGTBudgetExceeded(st)) return;

    BOOL hidden = view.hidden;
    CGFloat alpha = view.alpha;
    CGFloat effectiveAlpha = parentAlpha * alpha;
    BOOL selfVisible = ancestorsVisible && !hidden && alpha >= 0.05 && effectiveAlpha >= 0.05;
    CGRect frame = CGRectNull;
    @try { frame = HXGTScreenFrame(view); } @catch (NSException *e) { frame = CGRectNull; }
    BOOL hasFrame = !CGRectIsNull(frame) && !CGRectIsInfinite(frame);
    BOOL zero = !hasFrame || frame.size.width < 0.5 || frame.size.height < 0.5;
    BOOL offscreen = hasFrame && !CGRectIntersectsRect(frame, st->screen);
    BOOL emit = st->visibleOnly ? (selfVisible && !zero && !offscreen) : YES;

    BOOL hittable = NO;
    BOOL occluded = NO;
    if (emit && !st->hitTest) {
        // hun117: tree_hit_test=false — без hitTest; считаем видимый элемент доступным.
        hittable = selfVisible && hasFrame && !zero && !offscreen;
        occluded = NO;
    } else if (emit) {
        HuntXGuestBreadcrumbPush("tree_dump:hit_test");
        @try {
            if (hasFrame && !zero && !offscreen) {
                CGPoint center = CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame));
                // Частично видимый элемент: если центр за краем экрана, берём центр видимой части.
                if (!CGRectContainsPoint(st->screen, center)) {
                    CGRect visibleRect = CGRectIntersection(frame, st->screen);
                    if (!CGRectIsNull(visibleRect) && !CGRectIsEmpty(visibleRect)) {
                        center = CGPointMake(CGRectGetMidX(visibleRect), CGRectGetMidY(visibleRect));
                    }
                }
                UIView *hit = HXGTHitTestScreen(center, st->topWindows, st->hitCache);
                if (hit && selfVisible) {
                    BOOL hitIsSelfOrDescendant = (hit == view) || [hit isDescendantOfView:view];
                    BOOL hitIsAncestor = [view isDescendantOfView:hit];
                    hittable = hitIsSelfOrDescendant || hitIsAncestor;
                }
                occluded = !hittable && !(hit && [view isDescendantOfView:hit]);
            } else {
                occluded = YES;
            }
        } @catch (NSException *e) {
            hittable = NO;
            occluded = YES;
        }
        HuntXGuestBreadcrumbPop();

        if (st->onscreenOnly && !hittable) {
            BOOL keepText = NO;
            if (!occluded) {
                @try {
                    BOOL isText = [view isKindOfClass:[UILabel class]] ||
                                  [view isKindOfClass:[UITextView class]] ||
                                  [view isKindOfClass:[UITextField class]];
                    if (!isText) {
                        NSString *l = HXGTIsTextInput(view) ? nil : view.accessibilityLabel;
                        isText = [l isKindOfClass:[NSString class]] && l.length > 0;
                    }
                    keepText = isText;
                } @catch (NSException *e) {
                    keepText = NO;
                }
            }
            if (!keepText) {
                emit = NO;
                st->filtered++;
            }
        }
    }

    if (emit) {
        if ((NSInteger)out.count >= st->max) {
            st->truncated = YES;
            return;
        }
        @try {
            BOOL isInput = HXGTIsTextInput(view);
            BOOL secure = HXGTIsSecure(view);
            NSMutableDictionary *el = [NSMutableDictionary dictionary];
            el[@"cls"] = NSStringFromClass([view class]) ?: @"";
            NSString *label = nil;
            if (!isInput) {
                @try { label = view.accessibilityLabel; } @catch (NSException *e) { label = nil; }
            }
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
            el[@"hittable"] = @(hittable);
            el[@"occluded"] = @(occluded);
            el[@"depth"] = @(depth);
            NSString *ident = nil;
            if (!isInput) {
                @try { ident = view.accessibilityIdentifier; } @catch (NSException *e) { ident = nil; }
            }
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
        if (st->budgetHit) return;
        HXGTVisit(sub, depth + 1, selfVisible, effectiveAlpha, st, out);
        if (st->truncated && (NSInteger)out.count >= st->max) return;
    }
}

// hun117: клавиатура видна? Наблюдатель клавиатуры + поиск окна клавиатуры по имени класса (дёшево).
static BOOL HXGTKeyboardVisibleNow(NSArray<UIWindow *> *windows) {
    if (HuntXGuestKeyboardIsVisible()) return YES;
    for (UIWindow *w in windows) {
        @try {
            const char *n = class_getName(object_getClass(w));
            if (!n || !strstr(n, "KeyboardWindow")) continue;
            if (w.hidden || w.alpha <= 0.01) continue;
            CGRect sb = (w.screen ?: [UIScreen mainScreen]).bounds;
            CGRect f = HXGTScreenFrame(w);
            if (CGRectIsNull(f) || CGRectIsInfinite(f)) continue;
            // Окно клавиатуры есть всегда, но без клавиатуры оно сдвинуто за нижний край.
            if (f.size.height > 40.0 && f.origin.y < sb.size.height - 40.0 && CGRectIntersectsRect(f, sb)) return YES;
        } @catch (NSException *e) {
        }
    }
    return NO;
}

static NSDictionary *HXGTDumpOnMain(NSInteger maxElements, BOOL visibleOnly, BOOL onscreenOnly) {
    HuntXGuestBreadcrumbPush("tree_dump:start");
    NSMutableDictionary *resp = [NSMutableDictionary dictionary];
    NSMutableArray *elements = [NSMutableArray array];
    UIScreen *screen = [UIScreen mainScreen];
    CGRect sb = screen.bounds;
    resp[@"screen"] = @{@"w": HXGTRound(sb.size.width), @"h": HXGTRound(sb.size.height), @"scale": HXGTRound(screen.scale)};
    resp[@"bundle"] = [NSBundle mainBundle].bundleIdentifier ?: @"";
    resp[@"pid"] = @(getpid());
    if (gHXGTContainerUUID.length) resp[@"container"] = gHXGTContainerUUID;

    NSArray<UIWindow *> *windows = HXGTAllWindows();
    NSArray<UIWindow *> *topWindows = HXGTForegroundWindows(windows);
    NSMutableDictionary *hitCache = [NSMutableDictionary dictionary];

    HXGTWalk st = {0};
    st.max = maxElements;
    st.visibleOnly = visibleOnly;
    st.onscreenOnly = onscreenOnly;
    st.topWindows = topWindows;
    st.hitCache = hitCache;
    st.screen = sb;
    st.truncated = NO;
    st.visited = 0;
    st.hitTest = HuntXGuestFlag(@"tree_hit_test");
    st.budgetHit = NO;
    st.budgetMs = (double)HuntXGuestFlagInt(@"tree_budget_ms");
    st.t0 = CFAbsoluteTimeGetCurrent();

    BOOL kbVisible = HXGTKeyboardVisibleNow(windows);
    BOOL skipForKeyboard = kbVisible && !HuntXGuestFlag(@"tree_when_keyboard");

    resp[@"windows"] = @(windows.count);
    if (!skipForKeyboard) {
        HXGTAddControllers(resp, topWindows);
        HuntXGuestBreadcrumbPush("tree_dump:walk");
        for (UIWindow *w in windows) {
            @try {
                HXGTVisit(w, 0, YES, 1.0, &st, elements);
            } @catch (NSException *e) {
            }
            if (st.budgetHit) break;
            if (st.truncated && (NSInteger)elements.count >= maxElements) break;
        }
        HuntXGuestBreadcrumbPop();
    }
    resp[@"ok"] = @YES;
    resp[@"guest_active"] = @YES;
    resp[@"count"] = @(elements.count);
    resp[@"truncated"] = @(st.truncated);
    HuntXGuestBreadcrumbPush("tree_dump:modals");
    @try {
        resp[@"modals"] = HuntXGuestModalsSnapshot();
        resp[@"events_tail"] = HuntXGuestEventsSnapshot(0, 10);
    } @catch (NSException *e) {
        resp[@"modals"] = @[];
        resp[@"events_tail"] = @[];
    }
    HuntXGuestBreadcrumbPop();
    HuntXGuestBreadcrumbPush("tree_dump:account");
    @try { resp[@"account"] = HuntXGuestAccountSnapshot() ?: [NSNull null]; } @catch (NSException *e) { resp[@"account"] = [NSNull null]; }
    HuntXGuestBreadcrumbPop();
    HuntXGuestBreadcrumbPush("tree_dump:keyboard");
    @try { resp[@"keyboard"] = HuntXGuestKeyboardSnapshot(); } @catch (NSException *e) { resp[@"keyboard"] = @{@"visible": @NO, @"frame": @{@"x": @0, @"y": @0, @"w": @0, @"h": @0}, @"top": [NSNull null], @"ts": @0}; }
    HuntXGuestBreadcrumbPop();
    HuntXGuestBreadcrumbPush("tree_dump:toasts");
    @try { resp[@"toasts"] = HuntXGuestToastsSnapshot(); } @catch (NSException *e) { resp[@"toasts"] = @[]; }
    HuntXGuestBreadcrumbPop();
    HuntXGuestBreadcrumbPush("tree_dump:player");
    if (skipForKeyboard) {
        resp[@"player"] = [NSNull null];
    } else {
        @try { resp[@"player"] = HuntXGuestPlayerSnapshot(topWindows) ?: [NSNull null]; } @catch (NSException *e) { resp[@"player"] = [NSNull null]; }
    }
    HuntXGuestBreadcrumbPop();
    @try { resp[@"heartbeat"] = HuntXGuestHeartbeatSnapshot(); } @catch (NSException *e) { resp[@"heartbeat"] = @{@"main_ts": @0, @"lag_ms": @0, @"pid": @(getpid())}; }
    resp[@"skipped_keyboard"] = @(skipForKeyboard);
    resp[@"keyboard_visible_detected"] = @(kbVisible);
    resp[@"budget_hit"] = @(st.budgetHit);
    resp[@"budget_ms"] = @(st.budgetMs);
    resp[@"walk_ms"] = HXGTRound((CGFloat)((CFAbsoluteTimeGetCurrent() - st.t0) * 1000.0));
    resp[@"visited"] = @(st.visited);
    if (skipForKeyboard) {
        resp[@"top_vc"] = [NSNull null];
        resp[@"vc_stack"] = @[];
        resp[@"presented"] = [NSNull null];
        resp[@"key_window"] = [NSNull null];
    }
    if (!HuntXGuestFlag(@"modals")) {
        resp[@"modals"] = @[];
        // Тосты — события type:"toast"; при выключенных модалках оставляем их, если тосты включены.
        NSMutableArray *tail = [NSMutableArray array];
        if (HuntXGuestFlag(@"toasts")) {
            for (NSDictionary *ev in (resp[@"events_tail"] ?: @[])) {
                if ([ev isKindOfClass:[NSDictionary class]] && [ev[@"type"] isEqualToString:@"toast"]) [tail addObject:ev];
            }
        }
        resp[@"events_tail"] = tail;
    } else if (!HuntXGuestFlag(@"toasts")) {
        NSMutableArray *tail = [NSMutableArray array];
        for (NSDictionary *ev in (resp[@"events_tail"] ?: @[])) {
            if ([ev isKindOfClass:[NSDictionary class]] && [ev[@"type"] isEqualToString:@"toast"]) continue;
            [tail addObject:ev];
        }
        resp[@"events_tail"] = tail;
    }
    @try {
        NSDictionary *fs = HuntXGuestFlagsSnapshot();
        resp[@"flags"] = fs[@"flags"] ?: @{};
        resp[@"flags_ts"] = fs[@"flags_ts"] ?: @0;
        resp[@"flags_startup"] = fs[@"flags_startup"] ?: @{};
        resp[@"restart_required"] = fs[@"restart_required"] ?: @[];
    } @catch (NSException *e) {
    }
    resp[@"onscreen"] = @(onscreenOnly);
    resp[@"filtered_onscreen"] = @(st.filtered);
    resp[@"elements"] = elements;
    HuntXGuestBreadcrumbPop();
    HuntXGuestBreadcrumbPush("tree_dump:done");
    HuntXGuestBreadcrumbPop();
    return resp;
}

NSDictionary *HuntXGuestTreeDumpCurrentProcessOnScreen(NSInteger maxElements, BOOL visibleOnly, BOOL onscreenOnly, NSTimeInterval timeout) {
    if ([NSThread isMainThread]) {
        @try {
            return HXGTDumpOnMain(maxElements, visibleOnly, onscreenOnly);
        } @catch (NSException *e) {
            return @{@"ok": @NO, @"error": @"exception", @"detail": e.reason ?: @""};
        } @finally {
            HuntXGuestBreadcrumbReset();
        }
    }
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSMutableDictionary *box = [NSMutableDictionary dictionary];
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            NSDictionary *r = nil;
            @try {
                r = HXGTDumpOnMain(maxElements, visibleOnly, onscreenOnly);
            } @catch (NSException *e) {
                r = @{@"ok": @NO, @"error": @"exception", @"detail": e.reason ?: @""};
            } @finally {
                // hun117: если обход упал с исключением, крошка не должна залипнуть.
                HuntXGuestBreadcrumbReset();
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

NSDictionary *HuntXGuestTreeDumpCurrentProcess(NSInteger maxElements, BOOL visibleOnly, NSTimeInterval timeout) {
    return HuntXGuestTreeDumpCurrentProcessOnScreen(maxElements, visibleOnly, visibleOnly, timeout);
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

static NSDictionary *HXGTEventsOnMain(double since, NSInteger maxEvents) {
    NSMutableDictionary *result = [HuntXGuestEventsResponse(since, maxEvents) mutableCopy];
    // hun116: фильтр по флагам modals/toasts.
    @try {
        BOOL modalsOn = HuntXGuestFlag(@"modals");
        BOOL toastsOn = HuntXGuestFlag(@"toasts");
        if (!modalsOn) result[@"modals"] = @[];
        if (!modalsOn || !toastsOn) {
            NSMutableArray *keep = [NSMutableArray array];
            for (NSDictionary *ev in (result[@"events"] ?: @[])) {
                BOOL isToast = [ev isKindOfClass:[NSDictionary class]] && [ev[@"type"] isKindOfClass:[NSString class]] && [ev[@"type"] isEqualToString:@"toast"];
                if (isToast ? !toastsOn : !modalsOn) continue;
                [keep addObject:ev];
            }
            result[@"events"] = keep;
        }
        NSDictionary *fs = HuntXGuestFlagsSnapshot();
        result[@"flags"] = fs[@"flags"] ?: @{};
        result[@"flags_ts"] = fs[@"flags_ts"] ?: @0;
    } @catch (NSException *e) {
    }
    result[@"bundle"] = [NSBundle mainBundle].bundleIdentifier ?: @"";
    result[@"pid"] = @(getpid());
    if (gHXGTContainerUUID.length) result[@"container"] = gHXGTContainerUUID;
    return result;
}

static NSDictionary *HXGTGuestEvents(double since, NSInteger maxEvents) {
    if ([NSThread isMainThread]) {
        @try {
            return HXGTEventsOnMain(since, maxEvents);
        } @catch (NSException *e) {
            return @{@"ok": @NO, @"error": @"exception"};
        }
    }
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSMutableDictionary *box = [NSMutableDictionary dictionary];
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            NSDictionary *r = nil;
            @try {
                r = HXGTEventsOnMain(since, maxEvents);
            } @catch (NSException *e) {
                r = @{@"ok": @NO, @"error": @"exception"};
            }
            @synchronized (box) {
                box[@"r"] = r ?: @{@"ok": @NO, @"error": @"empty"};
            }
            dispatch_semaphore_signal(sem);
        }
    });
    long timedOut = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)));
    if (timedOut != 0) {
        return @{@"ok": @NO, @"error": @"main_thread_timeout", @"guest_active": @YES, @"events": @[], @"modals": @[]};
    }
    @synchronized (box) {
        return box[@"r"];
    }
}

static void HXGTGuestPoll(NSString *dir) {
    static NSString *lastId = nil;
    static NSUInteger ticks = 0;
    @try {
        HuntXGuestFlagsReload(dir, NO);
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
        BOOL onscreenOnly = visibleOnly;
        id onscreenValue = req[@"onscreen"];
        if ([onscreenValue isKindOfClass:[NSNumber class]]) onscreenOnly = [onscreenValue boolValue];
        NSMutableDictionary *resp = nil;
        id kind = req[@"kind"];
        if ([kind isKindOfClass:[NSString class]] && [(NSString *)kind isEqualToString:@"introspect"]) {
            id prefVal = req[@"prefix"];
            NSString *prefix = [prefVal isKindOfClass:[NSString class]] ? (NSString *)prefVal : @"";
            id maxVal = req[@"max"];
            NSInteger iMax = [maxVal isKindOfClass:[NSNumber class]] ? [(NSNumber *)maxVal integerValue] : 200;
            resp = [HuntXGuestIntrospect(prefix, iMax) mutableCopy];
            resp[@"bundle"] = [NSBundle mainBundle].bundleIdentifier ?: @"";
            resp[@"pid"] = @(getpid());
            if (gHXGTContainerUUID.length) resp[@"container"] = gHXGTContainerUUID;
        } else if ([kind isKindOfClass:[NSString class]] && [(NSString *)kind isEqualToString:@"events"]) {
            id sinceValue = req[@"since"];
            double since = [sinceValue isKindOfClass:[NSNumber class]] ? [(NSNumber *)sinceValue doubleValue] : 0;
            id evMaxValue = req[@"max"];
            NSInteger evMax = [evMaxValue isKindOfClass:[NSNumber class]] ? [(NSNumber *)evMaxValue integerValue] : 50;
            if (evMax < 1) evMax = 1;
            if (evMax > 50) evMax = 50;
            resp = [HXGTGuestEvents(since, evMax) mutableCopy];
            // Для выбора ответа при нескольких процессах: главное окно приложения важнее расширения.
            NSArray *ev = resp[@"events"];
            resp[@"count"] = @([ev isKindOfClass:[NSArray class]] ? ev.count : 0);
        } else {
            resp = [HuntXGuestTreeDumpCurrentProcessOnScreen(maxElements, visibleOnly, onscreenOnly, 1.5) mutableCopy];
        }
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
        // hun116: флаги читаются до установки хуков.
        @try {
            HuntXGuestFlagsStartup(HXGTDirectory());
        } @catch (NSException *e) {
        }
        if (HuntXGuestFlag(@"modals")) {
            @try {
                HuntXGuestModalsInstall();
            } @catch (NSException *e) {
            }
        }
        @try {
            HuntXGuestTelemetryStart(containerUUID, HXGTDirectory());
        } @catch (NSException *e) {
        }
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

static NSDictionary *HXGTHostRequest(NSInteger maxElements, BOOL visibleOnly, BOOL onscreenOnly, NSString *preferredContainerUUID, NSTimeInterval timeout, NSDictionary *eventsParams) {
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
    NSMutableDictionary *req = [@{@"id": rid, @"max": @(maxElements), @"visible": @(visibleOnly), @"onscreen": @(onscreenOnly),
                          @"ts": @([[NSDate date] timeIntervalSince1970])} mutableCopy];
    if (eventsParams) {
        [req addEntriesFromDictionary:eventsParams];
        [fail removeObjectForKey:@"elements"];
        [fail removeObjectForKey:@"count"];
        [fail removeObjectForKey:@"truncated"];
        NSString *kindStr = [eventsParams[@"kind"] isKindOfClass:[NSString class]] ? eventsParams[@"kind"] : @"";
        if ([kindStr isEqualToString:@"introspect"]) {
            fail[@"classes"] = @[];
            fail[@"matches"] = @[];
        } else {
            fail[@"events"] = @[];
            fail[@"modals"] = @[];
        }
    }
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
    if (eventsParams && ![@"introspect" isEqualToString:eventsParams[@"kind"]]) [out removeObjectForKey:@"count"];
    out[@"responders"] = @(answers.count);
    for (NSDictionary *r in answers) {
        [fm removeItemAtPath:[dir stringByAppendingPathComponent:[NSString stringWithFormat:@"resp-%@-%@.json", rid, r[@"pid"] ?: @""]] error:nil];
    }
    return out;
}

NSDictionary *HuntXGuestTreeRequestFromHost(NSInteger maxElements, BOOL visibleOnly, NSString *preferredContainerUUID, NSTimeInterval timeout) {
    return HuntXGuestTreeRequestFromHostOnScreen(maxElements, visibleOnly, visibleOnly, preferredContainerUUID, timeout);
}

NSDictionary *HuntXGuestTreeRequestFromHostOnScreen(NSInteger maxElements, BOOL visibleOnly, BOOL onscreenOnly, NSString *preferredContainerUUID, NSTimeInterval timeout) {
    return HXGTHostRequest(maxElements, visibleOnly, onscreenOnly, preferredContainerUUID, timeout, nil);
}

NSDictionary *HuntXGuestEventsRequestFromHost(NSString *rawSince, NSString *rawMax, NSString *preferredContainerUUID, NSTimeInterval timeout) {
    double since = 0;
    @try {
        if ([rawSince isKindOfClass:[NSString class]] && rawSince.length > 0) {
            since = rawSince.doubleValue;
            if (!isfinite(since) || since < 0) since = 0;
        }
    } @catch (NSException *e) {
        since = 0;
    }
    NSInteger maxEvents = 50;
    @try {
        if ([rawMax isKindOfClass:[NSString class]] && rawMax.length > 0) {
            maxEvents = rawMax.integerValue;
        }
    } @catch (NSException *e) {
        maxEvents = 50;
    }
    if (maxEvents < 1) maxEvents = 1;
    if (maxEvents > 50) maxEvents = 50;
    NSDictionary *params = @{@"kind": @"events", @"since": @(since), @"max": @(maxEvents)};
    return HXGTHostRequest(maxEvents, YES, YES, preferredContainerUUID, timeout, params);
}

NSDictionary *HuntXGuestHealthFromHost(NSString *preferredContainerUUID) {
    NSDictionary *h = HuntXGuestHealthReadDirectory(HXGTDirectory(), preferredContainerUUID);
    NSMutableDictionary *out = [h isKindOfClass:[NSDictionary class]] ? [h mutableCopy] : [NSMutableDictionary dictionary];
    @try {
        NSDictionary *f = HuntXGuestFlagsHostRead(HXGTDirectory());
        out[@"flags"] = f[@"flags"] ?: @{};
        out[@"flags_ts"] = f[@"flags_ts"] ?: @0;
    } @catch (NSException *e) {
    }
    return out;
}

NSDictionary *HuntXGuestFlagsFromHost(void) {
    return HuntXGuestFlagsHostRead(HXGTDirectory());
}

NSDictionary *HuntXGuestFlagsMergeFromHost(NSDictionary *partial) {
    return HuntXGuestFlagsHostMerge(HXGTDirectory(), partial);
}

NSDictionary *HuntXGuestIntrospectRequestFromHost(NSString *rawPrefix, NSString *rawMax, NSString *preferredContainerUUID, NSTimeInterval timeout) {
    NSString *prefix = ([rawPrefix isKindOfClass:[NSString class]]) ? rawPrefix : @"";
    NSInteger maxClasses = 200;
    @try {
        if ([rawMax isKindOfClass:[NSString class]] && rawMax.length > 0) {
            maxClasses = rawMax.integerValue;
        }
    } @catch (NSException *e) {
        maxClasses = 200;
    }
    if (maxClasses < 1) maxClasses = 1;
    if (maxClasses > 1000) maxClasses = 1000;
    NSDictionary *params = @{@"kind": @"introspect", @"prefix": prefix, @"max": @(maxClasses)};
    return HXGTHostRequest(maxClasses, YES, YES, preferredContainerUUID, timeout, params);
}
