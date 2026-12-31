//
//  HuntXGuestModals.h
//  LiveContainer
//
//  HuntX: журнал present/dismiss модальных контроллеров гостя. Только запись, поведение не меняется.
//

#import <Foundation/Foundation.h>

void HuntXGuestModalsInstall(void);

// Вызывать на main thread. Возвращают независимые снимки.
NSArray *HuntXGuestModalsSnapshot(void);
NSArray *HuntXGuestEventsSnapshot(double since, NSInteger maxEvents);
NSDictionary *HuntXGuestEventsResponse(double since, NSInteger maxEvents);

/// Добавляет произвольное событие (например, type:"toast") в общий буфер /guest/events. Вызывать на main thread.
void HuntXGuestModalsAppendEvent(NSDictionary *event);
