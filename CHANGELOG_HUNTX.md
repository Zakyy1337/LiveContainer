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
