//
//  HuntXGuestModals.m
//  LiveContainer
//
//  HuntX: журнал present/dismiss модальных контроллеров гостя.
//

#import "HuntXGuestModals.h"
#import "HuntXGuestTelemetry.h"
#import "utils.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static const NSUInteger kHXGMMaxEvents = 50;
static const NSUInteger kHXGMMaxTexts = 30;

@interface HXGMModalEntry : NSObject
@property(nonatomic, weak) UIViewController *controller;
@property(nonatomic, strong) NSMutableDictionary *event;
@end

@implementation HXGMModalEntry
@end

// Доступ только с main thread.
static BOOL gHXGMInDismiss = NO;
static NSMutableArray<NSMutableDictionary *> *gHXGMEvents = nil;
static NSMutableArray<HXGMModalEntry *> *gHXGMModals = nil;

static NSString *HXGMString(id value) {
    if (![value isKindOfClass:[NSString class]]) return @"";
    NSString *s = (NSString *)value;
    if (s.length <= 300) return [s copy];
    NSRange r = [s rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 300)];
    return [s substringWithRange:r];
}

static NSString *HXGMClass(id obj) {
    if (!obj) return @"";
    return NSStringFromClass([obj class]) ?: @"";
}

static void HXGMAppend(NSMutableDictionary *event) {
    if (!gHXGMEvents) gHXGMEvents = [NSMutableArray array];
    [gHXGMEvents addObject:event];
    while (gHXGMEvents.count > kHXGMMaxEvents) [gHXGMEvents removeObjectAtIndex:0];
}

static void HXGMFillAlert(UIAlertController *alert, NSMutableDictionary *event) {
    event[@"title"] = HXGMString(alert.title);
    event[@"message"] = HXGMString(alert.message);
    NSMutableArray *actions = [NSMutableArray array];
    for (UIAlertAction *action in alert.actions) {
        NSString *style = @"default";
        if (action.style == UIAlertActionStyleCancel) style = @"cancel";
        else if (action.style == UIAlertActionStyleDestructive) style = @"destructive";
        [actions addObject:@{@"title": HXGMString(action.title), @"style": style, @"enabled": @(action.enabled)}];
    }
    event[@"actions"] = actions;
}

static BOOL HXGMIsSecure(UIView *view) {
    if ([view isKindOfClass:[UITextField class]]) return ((UITextField *)view).isSecureTextEntry;
    if ([view isKindOfClass:[UITextView class]]) return ((UITextView *)view).isSecureTextEntry;
    return NO;
}

static void HXGMCollectTexts(UIView *view, NSMutableArray<NSString *> *texts, CGFloat parentAlpha, NSInteger depth, NSInteger *visited) {
    if (!view || depth > 120 || texts.count >= kHXGMMaxTexts || *visited >= 3000) return;
    (*visited)++;
    @try {
        CGFloat alpha = parentAlpha * view.alpha;
        if (view.hidden || alpha < 0.05) return;
        // Содержимое secure-полей и их поддеревьев не записываем.
        if (HXGMIsSecure(view)) return;
        if ([view isKindOfClass:[UITextField class]]) {
            // Поля ввода не являются ни UILabel, ни UIButton; пропускаем и их внутренние подписи.
            return;
        }

        UIWindow *window = [view isKindOfClass:[UIWindow class]] ? (UIWindow *)view : view.window;
        if (window) {
            CGRect f = [view convertRect:view.bounds toView:window];
            UIScreen *screen = window.screen ?: [UIScreen mainScreen];
            CGRect onScreen = [window convertRect:f toCoordinateSpace:screen.coordinateSpace];
            BOOL visible = !CGRectIsNull(onScreen) && !CGRectIsInfinite(onScreen) &&
                           onScreen.size.width > 0 && onScreen.size.height > 0 &&
                           CGRectIntersectsRect(onScreen, screen.bounds);
            if (visible) {
                NSString *text = nil;
                if ([view isKindOfClass:[UILabel class]]) {
                    text = ((UILabel *)view).text;
                } else if ([view isKindOfClass:[UIButton class]]) {
                    UIButton *button = (UIButton *)view;
                    text = button.titleLabel.text ?: [button titleForState:UIControlStateNormal];
                }
                NSString *clipped = HXGMString(text);
                if (clipped.length > 0 && ![texts containsObject:clipped]) [texts addObject:clipped];
            }
        }

        NSArray<UIView *> *subviews = [view.subviews copy];
        for (UIView *sub in subviews) {
            HXGMCollectTexts(sub, texts, alpha, depth + 1, visited);
            if (texts.count >= kHXGMMaxTexts || *visited >= 3000) break;
        }
    } @catch (NSException *e) {
    }
}

static void HXGMScheduleCapture(UIViewController *controller, NSMutableDictionary *event, double delay, NSInteger attempt) {
    __weak UIViewController *weakController = controller;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        @try {
            UIViewController *vc = weakController;
            if (!vc) return;
            if ([vc isKindOfClass:[UIAlertController class]]) {
                HXGMFillAlert((UIAlertController *)vc, event);
            }
            UIView *view = vc.isViewLoaded ? vc.viewIfLoaded : nil;
            if (!view || !view.window) {
                if (attempt < 2) HXGMScheduleCapture(vc, event, 0.5, attempt + 1);
                return;
            }
            NSMutableArray<NSString *> *texts = [NSMutableArray array];
            NSInteger visited = 0;
            HXGMCollectTexts(view, texts, 1.0, 0, &visited);
            event[@"texts"] = [texts copy];
        } @catch (NSException *e) {
        }
    });
}

static UIViewController *HXGMTopPresentedFromChain(UIViewController *vc) {
    // dismiss пересылается вверх по контейнерам; берём первый контроллер, у которого есть presented.
    NSInteger guardCount = 0;
    for (UIViewController *v = vc; v && guardCount < 64; v = v.parentViewController, guardCount++) {
        if (v.presentedViewController) return v.presentedViewController;
    }
    return nil;
}

// Какой контроллер закроет вызов dismiss на этом VC. Только чтение.
static UIViewController *HXGMDismissTarget(UIViewController *vc) {
    if (!vc) return nil;
    UIViewController *presented = HXGMTopPresentedFromChain(vc);
    if (presented) return presented;

    // Если сам контроллер (или его контейнер) показан модально, UIKit пересылает dismiss предъявляющему.
    NSInteger guardCount = 0;
    for (UIViewController *v = vc; v && guardCount < 64; v = v.parentViewController, guardCount++) {
        UIViewController *presenter = v.presentingViewController;
        if (presenter && presenter.presentedViewController == v) return v;
    }
    return nil;
}

static void HXGMRecordPresent(UIViewController *presenter, UIViewController *vc) {
    if (!vc) return;
    if (!HuntXGuestFlag(@"modals")) return;
    BOOL isAlert = [vc isKindOfClass:[UIAlertController class]];
    NSMutableDictionary *event = [NSMutableDictionary dictionary];
    event[@"ts"] = @([[NSDate date] timeIntervalSince1970]);
    event[@"type"] = @"present";
    event[@"vc_class"] = HXGMClass(vc);
    event[@"presenter_class"] = HXGMClass(presenter);
    event[@"style"] = @((NSInteger)vc.modalPresentationStyle);
    event[@"is_alert"] = @(isAlert);
    event[@"title"] = HXGMString(vc.title);
    event[@"message"] = @"";
    event[@"actions"] = @[];
    if (isAlert) {
        HXGMFillAlert((UIAlertController *)vc, event);
    } else {
        event[@"texts"] = @[];
    }
    HXGMAppend(event);

    if (!gHXGMModals) gHXGMModals = [NSMutableArray array];
    for (NSInteger i = (NSInteger)gHXGMModals.count - 1; i >= 0; i--) {
        UIViewController *existing = gHXGMModals[(NSUInteger)i].controller;
        if (!existing || existing == vc) [gHXGMModals removeObjectAtIndex:(NSUInteger)i];
    }
    HXGMModalEntry *entry = [HXGMModalEntry new];
    entry.controller = vc;
    entry.event = event;
    [gHXGMModals addObject:entry];
    while (gHXGMModals.count > kHXGMMaxEvents) [gHXGMModals removeObjectAtIndex:0];

    HXGMScheduleCapture(vc, event, 0.3, 0);
}

static void HXGMRecordDismiss(UIViewController *target) {
    if (!target) return;
    if (!HuntXGuestFlag(@"modals")) return;
    HXGMAppend([@{@"ts": @([[NSDate date] timeIntervalSince1970]),
                  @"type": @"dismiss",
                  @"vc_class": HXGMClass(target)} mutableCopy]);
    if (!gHXGMModals) return;
    for (NSUInteger i = 0; i < gHXGMModals.count; i++) {
        if (gHXGMModals[i].controller == target) {
            // Закрытие нижнего контроллера закрывает и всё, что показано поверх него.
            [gHXGMModals removeObjectsInRange:NSMakeRange(i, gHXGMModals.count - i)];
            break;
        }
    }
}

@interface UIViewController (HuntXGuestModals)
- (void)hxgm_presentViewController:(UIViewController *)viewControllerToPresent animated:(BOOL)flag completion:(void (^)(void))completion;
- (void)hxgm_dismissViewControllerAnimated:(BOOL)flag completion:(void (^)(void))completion;
@end

@implementation UIViewController (HuntXGuestModals)

- (void)hxgm_presentViewController:(UIViewController *)viewControllerToPresent animated:(BOOL)flag completion:(void (^)(void))completion {
    [self hxgm_presentViewController:viewControllerToPresent animated:flag completion:completion];
    BOOL hxbcOnMain = [NSThread isMainThread];
    if (hxbcOnMain) HuntXGuestBreadcrumbPush("modal_hook");
    @try {
        if ([NSThread isMainThread]) {
            HXGMRecordPresent(self, viewControllerToPresent);
        } else {
            __weak UIViewController *weakSelf = self;
            __weak UIViewController *weakPresented = viewControllerToPresent;
            dispatch_async(dispatch_get_main_queue(), ^{
                @try {
                    UIViewController *strongSelf = weakSelf;
                    UIViewController *presented = weakPresented;
                    if (strongSelf && presented) HXGMRecordPresent(strongSelf, presented);
                } @catch (NSException *e) {
                }
            });
        }
    } @catch (NSException *e) {
    }
    if (hxbcOnMain) HuntXGuestBreadcrumbPop();
}

- (void)hxgm_dismissViewControllerAnimated:(BOOL)flag completion:(void (^)(void))completion {
    // После закрытия без анимации связь между контроллерами уже потеряна,
    // поэтому цель закрытия определяем чтением до вызова оригинала.
    BOOL onMain = [NSThread isMainThread];
    if (onMain) HuntXGuestBreadcrumbPush("modal_hook");
    UIViewController *target = nil;
    BOOL nested = NO;
    if (onMain) {
        nested = gHXGMInDismiss;
        @try {
            target = HXGMDismissTarget(self);
        } @catch (NSException *e) {
            target = nil;
        }
    }

    if (onMain) gHXGMInDismiss = YES;
    @try {
        [self hxgm_dismissViewControllerAnimated:flag completion:completion];
    } @finally {
        if (onMain) gHXGMInDismiss = nested;
    }

    @try {
        if (onMain && target && !nested) HXGMRecordDismiss(target);
    } @catch (NSException *e) {
    }
    if (onMain) HuntXGuestBreadcrumbPop();
}

@end

void HuntXGuestModalsInstall(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        @try {
            Class cls = [UIViewController class];
            SEL presentSel = @selector(presentViewController:animated:completion:);
            SEL presentHook = @selector(hxgm_presentViewController:animated:completion:);
            SEL dismissSel = @selector(dismissViewControllerAnimated:completion:);
            SEL dismissHook = @selector(hxgm_dismissViewControllerAnimated:completion:);
            if (class_getInstanceMethod(cls, presentSel) && class_getInstanceMethod(cls, presentHook)) {
                swizzle(cls, presentSel, presentHook);
            }
            if (class_getInstanceMethod(cls, dismissSel) && class_getInstanceMethod(cls, dismissHook)) {
                swizzle(cls, dismissSel, dismissHook);
            }
        } @catch (NSException *e) {
            NSLog(@"[HuntXGuestModals] install exception: %@", e.name);
        }
    });
}

static NSDictionary *HXGMCopyEvent(NSDictionary *event) {
    // Все значения — неизменяемые объекты (строки, числа, массивы), заменяются целиком.
    return [event copy];
}

NSArray *HuntXGuestModalsSnapshot(void) {
    if (!HuntXGuestFlag(@"modals")) return @[];
    NSMutableArray *result = [NSMutableArray array];
    @try {
        if (!gHXGMModals) return result;
        for (NSInteger i = (NSInteger)gHXGMModals.count - 1; i >= 0; i--) {
            HXGMModalEntry *entry = gHXGMModals[(NSUInteger)i];
            @try {
                UIViewController *vc = entry.controller;
                UIView *view = (vc && vc.isViewLoaded) ? vc.viewIfLoaded : nil;
                if (!vc || (vc.presentingViewController == nil && view.window == nil)) {
                    [gHXGMModals removeObjectAtIndex:(NSUInteger)i];
                }
            } @catch (NSException *e) {
            }
        }
        for (HXGMModalEntry *entry in gHXGMModals) {
            [result addObject:HXGMCopyEvent(entry.event)];
        }
    } @catch (NSException *e) {
    }
    return result;
}

NSArray *HuntXGuestEventsSnapshot(double since, NSInteger maxEvents) {
    NSMutableArray *filtered = [NSMutableArray array];
    @try {
        for (NSDictionary *event in gHXGMEvents) {
            id ts = event[@"ts"];
            if ([ts isKindOfClass:[NSNumber class]] && [(NSNumber *)ts doubleValue] > since) {
                [filtered addObject:HXGMCopyEvent(event)];
            }
        }
        if (maxEvents < 0) maxEvents = 0;
        if (filtered.count > (NSUInteger)maxEvents) {
            return [filtered subarrayWithRange:NSMakeRange(filtered.count - (NSUInteger)maxEvents, (NSUInteger)maxEvents)];
        }
    } @catch (NSException *e) {
    }
    return filtered;
}

NSDictionary *HuntXGuestEventsResponse(double since, NSInteger maxEvents) {
    NSArray *events = HuntXGuestEventsSnapshot(since, maxEvents);
    NSArray *modals = HuntXGuestModalsSnapshot();
    return @{@"ok": @YES,
             @"guest_active": @YES,
             @"events": events ?: @[],
             @"modals": modals ?: @[]};
}

void HuntXGuestModalsAppendEvent(NSDictionary *event) {
    if (![event isKindOfClass:[NSDictionary class]]) return;
    @try {
        HXGMAppend([event mutableCopy]);
    } @catch (NSException *e) {
    }
}
