# HuntXContainer changelog

## 3.8.20 (не выпущено ранее; локальный коммит 9e4378d + мост)

- Ошибка запуска гостя больше не показывает алерт «Ошибка» (dlopen / vm_allocate). Текст пишется в лог и в `/status` как `guest_exit_reason = launch_error:...`. Флаг `HXSuppressLaunchErrorAlert` (по умолчанию true).
- Новые слоты: `mask_lc=false`, `motion_noise=false` по умолчанию.
- `POST /slots/create`: новые параметры `name` (точное имя), `names` (список точных имён), `pad` (false = без нулей: `TT_1`, а с `prefix:""` — просто `1`, `2`, `3`), `start`. Старый вызов `{count, prefix:"TT_"}` работает как раньше. В ответе добавлено `slots: [{uuid, name}]`.
- `POST /slot/rename {uuid|slot, name}` — меняет имя контейнера в списке LC и в `LCContainerInfo.plist`.
- `GET /slot/env-schema` — описание всех параметров env (ключ, тип, дефолт, значение «выкл», диапазон/варианты).
- `POST /slot/env` принимает все параметры профиля: `idfv`, `boot_time_epoch`, `uptime_sec`, `battery_base_level`, `battery_state`, `battery_drift_per_hour`, `disk_free_offset_bytes`, `motion_amplitude`, `motion_pitch_deg`, `motion_roll_deg`, `motion_seed`, `brightness_base`, `volume_base`, `isolate_app_group` (+ уже были `mask_lc`, `motion_noise`, `isolate_pasteboard`, `locale`, `language`, `region`, `timezone`, `audio_route`, `network_type`).
- Новые выключатели (false = гость видит реальное значение): `spoof_idfv`, `spoof_boot_time`, `spoof_battery`, `spoof_brightness`, `spoof_volume`. `disk_free_offset_bytes: 0`, пустые строки для locale/language/region/timezone/audio_route/network_type — как и раньше, «не подменять».
- Все подмены контейнера имеют выключатель в env слота и описаны в `GET /slot/env-schema`: добавлены `isolate_keychain` (false = хуки keychain не ставятся), `use_app_language` (false = игнорировать язык приложения LCSelectedLanguage), `hide_live_container` и `spoof_sdk_version` (переопределение настроек приложения на слот; null или "app" = как у приложения). `isolate_keychain` больше не алиас `isolate_app_group`.
- Исправление возможной ошибки компиляции: проверка JSON bool без CFGetTypeID/CFBooleanGetTypeID (через `objCType`).

## feature/guest-tree — GET /guest/tree

- `GET /guest/tree?max=600&visible=1` — дерево видимых view гостевого приложения (TikTok) изнутри его процесса LiveProcess. Нужен потому, что WDA `/source` видит только скрытый UI LC под гостем.
- Ответ: `{ok, guest_active, bundle, container, pid, screen:{w,h,scale}, windows, count, truncated, responders, elements:[{cls, label, text, placeholder?, value?, frame:{x,y,w,h}, enabled, hidden, alpha, secure, interactive, depth, id?, window_level?}]}`. Координаты — в точках экрана гостя.
- `visible=0` — не отбрасывать hidden/прозрачные/нулевые/заэкранные. `max` 1..5000 (по умолчанию 600).
- Если гость не ответил за ~2.5 с: HTTP 503, `{ok:false, guest_active:false, error:"guest_not_responding"}`.
- Текст secure-полей не отдаётся (`secure:true`, `text:""`).
- Канал LC ↔ LiveProcess: файлы в App Group `LiveContainer/HuntXGuestTree/` (`request.json`, `resp-<id>-<pid>.json`). Существующий XPC LivePlugIn не трогали: он одноразовый (конфигурация запуска), хост рвёт соединение на неизвестной команде.

### /guest/tree — отсев перекрытых элементов

- У каждого элемента теперь есть `hittable` и `occluded`: hitTest в центре элемента по окнам текущей foreground-сцены, от верхнего окна к нижнему.
- `onscreen=1` (по умолчанию включён при `visible=1`, выключен при `visible=0`) — отдавать только доступные для нажатия элементы и неперекрытые тексты. Отфильтрованные элементы не занимают лимит `max`. `onscreen=0` — прежний набор элементов, но с новыми полями. В корне: `onscreen`, `filtered_onscreen` (число отброшенных элементов).
- При `visible=1` также пропускаются элементы с произведением alpha всех предков < 0.05 и элементы скрытых предков.
- Новые поля корня: `top_vc`, `vc_stack`, `presented`, `key_window`. Если значения нет — `null`.

### /guest/events — журнал модальных окон гостя

- В LiveProcess хуки UIViewController записывают вызовы present/dismiss, не меняя поведение. Хранятся последние 50 событий и стек открытых модалок (верхняя последняя). Событие present содержит класс, presenter, style, а для UIAlertController — title, message, actions; для остальных контроллеров — до 30 видимых текстов в поле `texts` (через 0.3 с). Содержимое полей ввода не записывается.
- `GET /guest/tree`: новые поля корня `modals` и `events_tail` (последние 10 событий).
- `GET /guest/events?since=<ts>&max=50` → `{ok, events, modals, ...}`. `ts` — Unix-время в секундах (дробное); возвращаются события строго позже `since`, не больше `max` (1..50) последних.

### /guest/tree телеметрия, /guest/health и /guest/introspect

- Корень `GET /guest/tree` дополнен полями: `account` (best-effort через ObjC runtime + NSUserDefaults без секретов), `keyboard` (`visible`, `frame`, `top`, `ts`), `toasts` (последние 5 за 30 с), `player` (best-effort из текущей `AWEFeedViewCell` + `AVPlayerLayer`, on-demand), `heartbeat` (`main_ts`, `lag_ms`, `pid`).
- Тосты (классы с `Toast`/`HUD`/`Tip`/`Snackbar`/`Notice`, перехват `didMoveToWindow` с pointer-кэшем классов) также пишутся в `/guest/events` как `type:"toast"`.
- `GET /guest/health` → `{ok, alive, main_lag_ms, last_main_ts, age_s, pid, container}`: читает `heartbeat-<pid>.json` из App Group без запроса к гостю (`alive = age_s < 3 && lag_ms < 2000`).
- `GET /guest/introspect?prefix=AWEUser&max=200` → `{ok, classes, matches:[{cls, selectors}]}`: список классов рантайма гостя и их селекторов через файловый канал (`kind:"introspect"`).

- hun115: фикс вылета TikTok при /guest/tree — убран runtime-опрос синглтонов аккаунта (objc_copyClassList + sharedInstance на главном потоке) и вызовы геттеров модели в player; account теперь только из NSUserDefaults в фоне с кешем 10 с.

- hun116: рантайм-флаги телеметрии гостя. Файл `<App Group>/LiveContainer/HuntXGuestTree/guest_flags.json`, гость перечитывает по mtime не чаще раза в 1 с. Дефолты: tree_account=on, player=on, player_avplayer=on, player_progressbar=on, player_ttplayer_layers=off, player_model_getters=off, toasts=on, keyboard=on, heartbeat=on, modals=on, introspect=off, account_runtime=off. `GET /guest/flags` → {ok, flags, defaults, flags_ts, file_exists, startup_only}; `POST /guest/flags` {частичный json | {"flags":{...}} | {"reset":true}} — мерж и атомарная запись. `/guest/tree`, `/guest/events`, `/guest/health` отдают `flags` и `flags_ts` (+ `flags_startup`, `restart_required` в tree). Хуки toasts/modals/keyboard/heartbeat ставятся при старте только если флаг включён; выключение в рантайме действует сразу. `/guest/introspect` при выключенном флаге → {ok:false, error:"disabled_by_flag"} без обращения к runtime. player: новая стратегия progress bar — `progress` 0..1 из UISlider внутри AWEFeedPlayerBottomProgressBar, position_s/duration_s из подписи m:ss / m:ss или progress*duration, playing по видимой AWEAwemePlayVideoPauseIcon или изменению progress, watched_s копится пока playing; `source`="cell+progressbar".

- hun117: диагностика зависаний и защита обхода дерева. «Хлебные крошки» главного потока (атомарный указатель на текущий наш участок: tree_dump:start/walk/hit_test/modals/account/keyboard/toasts/player/done, toast_hook, modal_hook, kb_observer, idle + время входа); heartbeat-поток пишет их в heartbeat-<pid>.json, `GET /guest/health` отдаёт `main_breadcrumb` и `breadcrumb_age_s`. Новые флаги `/guest/flags`: `tree_hit_test`=on (hitTest/occlusion), `tree_text_inputs`=on (у UITextField/UITextView читаются только .text/.placeholder/.secureTextEntry/.isFirstResponder, без accessibility и UITextInput), `tree_when_keyboard`=on (при off и видимой клавиатуре /guest/tree не обходит view: elements=[], player=null, `skipped_keyboard`=true, отдаются modals/keyboard/heartbeat), `tree_budget_ms`=120 (число, 0 = без лимита; по превышению обход прерывается, `truncated`=true, `budget_hit`=true). В корне /guest/tree также `walk_ms`, `visited`, `keyboard_visible_detected`. Свизл тостов didMoveToWindow: сначала дешёвый фильтр по имени класса, флаг читается из атомарного зеркала без лока.
