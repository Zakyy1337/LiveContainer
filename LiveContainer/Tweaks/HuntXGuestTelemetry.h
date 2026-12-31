//
//  HuntXGuestTelemetry.h
//  LiveContainer
//
//  HuntX: телеметрия гостя (аккаунт, клавиатура, тосты, плеер, heartbeat, introspect).
//  Только чтение, поведение гостя не меняется.
//

#import <Foundation/Foundation.h>

/// Устанавливает хук тостов, наблюдатель клавиатуры и фоновый heartbeat. Вызывать только в LiveProcess.
void HuntXGuestTelemetryStart(NSString *containerUUID, NSString *ipcDirectory);

/// Снимки для корня GET /guest/tree (вызывать на main thread).
id HuntXGuestAccountSnapshot(void);
NSDictionary *HuntXGuestKeyboardSnapshot(void);
NSArray *HuntXGuestToastsSnapshot(void);
id HuntXGuestPlayerSnapshot(NSArray *topWindows);
NSDictionary *HuntXGuestHeartbeatSnapshot(void);

/// Интроспекция классов рантайма гостя (можно с любого потока, UIKit не трогает).
NSDictionary *HuntXGuestIntrospect(NSString *prefix, NSInteger maxClasses);

/// hun116: рантайм-флаги телеметрии (guest_flags.json в App Group рядом с request.json).
/// Старт гостя: читает файл и запоминает значения для хуков, которые ставятся только при запуске.
void HuntXGuestFlagsStartup(NSString *ipcDirectory);
/// Перечитать файл, если прошло >= 1 с (force — сразу). Вызывать на poll-очереди гостя.
void HuntXGuestFlagsReload(NSString *ipcDirectory, BOOL force);
BOOL HuntXGuestFlag(NSString *name);
/// {flags, flags_ts, flags_startup, restart_required} — для корня /guest/tree.
NSDictionary *HuntXGuestFlagsSnapshot(void);
/// Хост (мост LC): текущие флаги + дефолты; merge частичного словаря и атомарная запись.
NSDictionary *HuntXGuestFlagsHostRead(NSString *ipcDirectory);
NSDictionary *HuntXGuestFlagsHostMerge(NSString *ipcDirectory, NSDictionary *partial);

/// Хостовая сторона GET /guest/health: читает heartbeat-*.json из App Group без запроса к гостю.
NSDictionary *HuntXGuestHealthReadDirectory(NSString *ipcDirectory, NSString *preferredContainerUUID);

/// hun117: «хлебные крошки» главного потока — какой наш участок сейчас выполняется на main.
/// Только main thread, без локов и аллокаций. Вложенные участки складываются в стек.
void HuntXGuestBreadcrumbPush(const char *name);
void HuntXGuestBreadcrumbPop(void);
/// Сбросить стек крошек до idle (после исключения в нашем коде на main).
void HuntXGuestBreadcrumbReset(void);
/// Числовой флаг (tree_budget_ms).
NSInteger HuntXGuestFlagInt(NSString *name);
/// Видимость клавиатуры по данным наблюдателя (без учёта флага keyboard).
BOOL HuntXGuestKeyboardIsVisible(void);
