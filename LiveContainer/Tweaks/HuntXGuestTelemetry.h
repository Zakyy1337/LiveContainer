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

/// Хостовая сторона GET /guest/health: читает heartbeat-*.json из App Group без запроса к гостю.
NSDictionary *HuntXGuestHealthReadDirectory(NSString *ipcDirectory, NSString *preferredContainerUUID);
