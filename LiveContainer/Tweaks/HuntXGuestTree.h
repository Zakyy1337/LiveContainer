//
//  HuntXGuestTree.h
//  LiveContainer
//
//  HuntX: GET /guest/tree — дерево видимых view гостевого приложения (TikTok).
//  В multitask гость живёт в отдельном процессе LiveProcess, а мост 8765 — в процессе LC.
//  Канал между ними: файлы в общем App Group (LiveContainer/HuntXGuestTree).
//

#import <Foundation/Foundation.h>

/// Запускается в процессе гостя (только LiveProcess). Ставит наблюдатель запросов.
void HuntXGuestTreeStart(NSString *containerUUID);

/// Вызывается мостом в процессе LC. Блокирует вызывающий поток до timeout (не вызывать с main thread).
/// Возвращает готовый JSON-словарь ответа.
NSDictionary *HuntXGuestTreeRequestFromHost(NSInteger maxElements, BOOL visibleOnly, NSString *preferredContainerUUID, NSTimeInterval timeout);

/// Обход окон текущего процесса на main thread с таймаутом. Для случая, когда гость в том же процессе.
NSDictionary *HuntXGuestTreeDumpCurrentProcess(NSInteger maxElements, BOOL visibleOnly, NSTimeInterval timeout);

/// Те же запросы с явным фильтром onscreen (в старых функциях onscreen = visibleOnly).
NSDictionary *HuntXGuestTreeRequestFromHostOnScreen(NSInteger maxElements, BOOL visibleOnly, BOOL onscreenOnly, NSString *preferredContainerUUID, NSTimeInterval timeout);
NSDictionary *HuntXGuestTreeDumpCurrentProcessOnScreen(NSInteger maxElements, BOOL visibleOnly, BOOL onscreenOnly, NSTimeInterval timeout);

/// GET /guest/events?since=<unix ts>&max=50. Все строки могут быть пустыми (значения по умолчанию).
NSDictionary *HuntXGuestEventsRequestFromHost(NSString *rawSince, NSString *rawMax, NSString *preferredContainerUUID, NSTimeInterval timeout);

/// GET /guest/health — читает heartbeat-*.json из App Group без запроса к гостю.
NSDictionary *HuntXGuestHealthFromHost(NSString *preferredContainerUUID);

/// GET /guest/introspect?prefix=AWEUser&max=200 — список классов и селекторов рантайма гостя.
NSDictionary *HuntXGuestIntrospectRequestFromHost(NSString *rawPrefix, NSString *rawMax, NSString *preferredContainerUUID, NSTimeInterval timeout);

/// hun116: GET/POST /guest/flags — флаги телеметрии гостя (файл в App Group, без запроса к гостю).
NSDictionary *HuntXGuestFlagsFromHost(void);
NSDictionary *HuntXGuestFlagsMergeFromHost(NSDictionary *partial);
