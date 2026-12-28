//
//  HuntXSlotDetailSheet.swift
//  LiveContainerSwiftUI
//

import SwiftUI

struct HuntXSlotDetailSheet: View {
    let slot: HuntXSlotItem

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var sharedModel: SharedModel
    @ObservedObject private var store = HuntXStore.shared

    @State private var nameText: String = ""
    @State private var handleText: String = ""
    @State private var sizeText: String = "Подсчёт..."
    @State private var infoMessage: String? = nil

    // Environment profile fields
    @State private var envIDFV: String = ""
    @State private var envUptimeText: String = ""
    @State private var envBatteryText: String = ""
    @State private var envDiskOffsetText: String = ""
    @State private var envTimezone: String = ""
    @State private var envLocale: String = ""
    @State private var envLanguage: String = ""
    @State private var envRegion: String = ""
    @State private var envIsolatePasteboard: Bool = true
    @State private var envMotionNoise: Bool = true
    @State private var envMaskLC: Bool = true
    @State private var envAudioRoute: String = ""
    @State private var envNetworkType: String = ""
    @State private var envSensorsText: String = ""

    @State private var confirmResetData: Bool = false
    @State private var confirmDelete: Bool = false
    @State private var confirmRegenerateEnv: Bool = false
    @State private var errorShow: Bool = false
    @State private var errorMessage: String = ""

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("Слот \(slot.formattedIndex)")) {
                    HStack {
                        Text("Имя слота")
                        Spacer()
                        TextField("TT_01", text: $nameText)
                            .multilineTextAlignment(.trailing)
                    }
                    HStack {
                        Text("Аккаунт / заметка")
                        Spacer()
                        TextField("@handle", text: $handleText)
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                    Button("Сохранить изменения") {
                        saveChanges()
                    }
                }

                Section(header: Text("Информация")) {
                    row("Приложение", slot.appModel.displayName)
                    row("Папка UUID", slot.container.folderName)
                    row("Размер", sizeText)
                    row("Keychain Group", "#\(slot.container.keychainGroupId)")
                    row("Отдельный IDFV", slot.container.spoofIdentifierForVendor ? "Вкл" : "Выкл")
                }

                Section(header: Text("Профиль среды")) {
                    row("IDFV", envIDFV)
                    row("Аптайм (boottime)", envUptimeText)
                    row("Батарея", envBatteryText)
                    row("Смещение диска", envDiskOffsetText)
                    row("Яркость / Звук / Наклон", envSensorsText)

                    HStack {
                        Text("Часовой пояс")
                        Spacer()
                        TextField("Системный (напр. Europe/Moscow)", text: $envTimezone)
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                    HStack {
                        Text("Локаль")
                        Spacer()
                        TextField("Системная (напр. ru_RU)", text: $envLocale)
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                    HStack {
                        Text("Язык")
                        Spacer()
                        TextField("Системный (напр. ru-RU)", text: $envLanguage)
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                    HStack {
                        Text("Регион")
                        Spacer()
                        TextField("Системный (напр. RU)", text: $envRegion)
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.characters)
                    }
                    Picker("Аудио-выход", selection: $envAudioRoute) {
                        Text("Системный").tag("")
                        Text("Динамик").tag("speaker")
                        Text("Наушники").tag("headphones")
                        Text("Bluetooth").tag("bluetooth")
                    }
                    Picker("Тип сети", selection: $envNetworkType) {
                        Text("Системный").tag("")
                        Text("Wi-Fi").tag("wifi")
                        Text("LTE").tag("lte")
                        Text("5G").tag("5g")
                    }
                    Toggle("Дрожание руки (CoreMotion)", isOn: $envMotionNoise)
                    Toggle("Изолировать буфер обмена", isOn: $envIsolatePasteboard)
                    Toggle("Маскировка LiveContainer", isOn: $envMaskLC)

                    Button {
                        confirmRegenerateEnv = true
                    } label: {
                        Label("Регенерировать профиль среды", systemImage: "arrow.triangle.2.circlepath")
                    }
                }

                Section(header: Text("Плавающая кнопка поверх приложения")) {
                    Picker("Позиция панели", selection: $store.pillPosition) {
                        ForEach(HuntXPillPosition.allCases) { pos in
                            Text(pos.title).tag(pos)
                        }
                    }
                    Toggle("Автоочистка кэша при выходе", isOn: $store.autoCleanCache)
                }

                Section(header: Text("Обслуживание")) {
                    Button {
                        clearCacheNow()
                    } label: {
                        Label("Очистить кэш сейчас (Caches + tmp)", systemImage: "sparkles")
                    }

                    if let infoMessage {
                        Text(infoMessage)
                            .font(.footnote)
                            .foregroundColor(.green)
                    }

                    Button(role: .destructive) {
                        confirmResetData = true
                    } label: {
                        Label("Сбросить данные контейнера", systemImage: "arrow.counterclockwise")
                    }

                    Button(role: .destructive) {
                        confirmDelete = true
                    } label: {
                        Label("Удалить контейнер", systemImage: "trash")
                    }
                }
            }
            .navigationTitle("\(slot.formattedIndex) · \(slot.displayName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") {
                        if saveChanges() {
                            dismiss()
                        }
                    }
                }
            }
            .onAppear {
                nameText = slot.container.name
                handleText = store.handle(for: slot.container.folderName)
                loadEnvProfileState()
                refreshSize()
            }
            .alert("Регенерировать профиль среды?", isPresented: $confirmRegenerateEnv) {
                Button("Регенерировать", role: .destructive) {
                    regenerateEnvProfile()
                }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text("Будут сгенерированы новые IDFV, время загрузки, параметры батареи и смещение диска для \(slot.displayName). Переопределения часового пояса и локали сохранятся.")
            }
            .alert("Сбросить данные?", isPresented: $confirmResetData) {
                Button("Сбросить", role: .destructive) {
                    resetContainerData()
                }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text("Будут удалены все данные и сессия аккаунта внутри \(slot.displayName). Сам слот останется.")
            }
            .alert("Удалить контейнер?", isPresented: $confirmDelete) {
                Button("Удалить", role: .destructive) {
                    deleteContainer()
                }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text("Контейнер \(slot.displayName) и все его данные будут полностью удалены.")
            }
            .alert("Ошибка", isPresented: $errorShow) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage)
            }
        }
        .navigationViewStyle(.stack)
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value)
                .foregroundColor(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func loadEnvProfileState() {
        let profile = slot.container.ensureEnvProfile(appIdentifier: slot.appModel.bundleIdentifier)
        envIDFV = profile.idfv
        let uptimeHours = max(0, Int((Date().timeIntervalSince1970 - profile.bootTimeEpoch) / 3600.0))
        let days = uptimeHours / 24
        let remHours = uptimeHours % 24
        envUptimeText = days > 0 ? "\(days)д \(remHours)ч" : "\(remHours)ч"

        let pct = Int((profile.batteryBaseLevel * 100.0).rounded())
        let stateLabel = profile.batteryStateMode == 2 ? "зарядка" : "от батареи"
        envBatteryText = "\(pct)% (\(stateLabel))"

        let mb = Double(profile.diskFreeOffsetBytes) / (1024.0 * 1024.0)
        if abs(mb) >= 1024.0 {
            envDiskOffsetText = String(format: "%+.2f ГБ", mb / 1024.0)
        } else {
            envDiskOffsetText = String(format: "%+.0f МБ", mb)
        }

        envTimezone = profile.timezone
        envLocale = profile.locale
        envLanguage = profile.language
        envRegion = profile.region
        envIsolatePasteboard = profile.isolatePasteboard
        envMotionNoise = profile.motionNoise
        envMaskLC = profile.maskLC
        envAudioRoute = profile.audioRoute
        envNetworkType = profile.networkType
        let bPct = Int((profile.brightnessBase * 100.0).rounded())
        let vPct = Int((profile.volumeBase * 100.0).rounded())
        envSensorsText = "\(bPct)% / \(vPct)% / \(Int(profile.motionPitchDeg.rounded()))°"
    }

    private func regenerateEnvProfile() {
        _ = slot.container.regenerateEnvProfile(
            appIdentifier: slot.appModel.bundleIdentifier,
            preserveLocaleOverrides: true
        )
        loadEnvProfileState()
        sharedModel.objectWillChange.send()
        store.bumpRevision()
        infoMessage = "Профиль среды обновлён (вступит в силу при следующем запуске)"
    }

    @discardableResult
    private func saveChanges() -> Bool {
        let trimmedTZ = envTimezone.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTZ.isEmpty && TimeZone(identifier: trimmedTZ) == nil {
            errorMessage = "Неизвестный часовой пояс: \(trimmedTZ). Пример: Europe/Moscow, Asia/Yekaterinburg"
            errorShow = true
            return false
        }

        var profile = slot.container.ensureEnvProfile(appIdentifier: slot.appModel.bundleIdentifier)
        profile.timezone = trimmedTZ
        profile.locale = envLocale.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.language = envLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        profile.region = envRegion.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        profile.isolatePasteboard = envIsolatePasteboard
        profile.motionNoise = envMotionNoise
        profile.maskLC = envMaskLC
        profile.audioRoute = envAudioRoute
        profile.networkType = envNetworkType

        let envChanged = (slot.container.envProfile != profile)
        slot.container.envProfile = profile

        let trimmedName = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
        let nameChanged = (!trimmedName.isEmpty && trimmedName != slot.container.name)
        if nameChanged {
            slot.container.name = trimmedName
        }

        if nameChanged || envChanged {
            slot.container.makeLCContainerInfoPlist(
                appIdentifier: slot.appModel.bundleIdentifier,
                keychainGroupId: slot.container.keychainGroupId
            )
            slot.appModel.appInfo.containers = slot.appModel.uiContainers
        }

        store.setHandle(handleText, for: slot.container.folderName)
        sharedModel.objectWillChange.send()
        store.bumpRevision()
        if envChanged {
            infoMessage = "Настройки среды сохранены"
        }
        return true
    }

    private func refreshSize() {
        let url = slot.container.containerURL
        DispatchQueue.global(qos: .userInitiated).async {
            let bytes = HuntXCacheCleaner.directorySize(at: url)
            let formatted = HuntXCacheCleaner.formattedSize(bytes)
            DispatchQueue.main.async {
                sizeText = formatted
            }
        }
    }

    private func clearCacheNow() {
        let freed = HuntXCacheCleaner.cleanCache(forContainerURL: slot.container.containerURL)
        infoMessage = "Очищено \(HuntXCacheCleaner.formattedSize(freed))"
        refreshSize()
    }

    private func resetContainerData() {
        if let usingLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: slot.container.folderName) {
            errorMessage = "Контейнер сейчас используется (\(usingLC)). Закрой его сначала."
            errorShow = true
            return
        }
        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: slot.container.containerURL.path) {
                let contents = try fm.contentsOfDirectory(at: slot.container.containerURL, includingPropertiesForKeys: nil)
                for file in contents {
                    if file.lastPathComponent == "LCContainerInfo.plist" {
                        continue
                    }
                    try fm.removeItem(at: file)
                }
            }
            LCUtils.removeAppKeychain(dataUUID: slot.container.folderName)
            infoMessage = "Данные и Keychain сброшены"
            refreshSize()
        } catch {
            errorMessage = error.localizedDescription
            errorShow = true
        }
    }

    private func deleteContainer() {
        if let usingLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: slot.container.folderName) {
            errorMessage = "Контейнер сейчас используется (\(usingLC)). Закрой его сначала."
            errorShow = true
            return
        }
        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: slot.container.containerURL.path) {
                try fm.removeItem(at: slot.container.containerURL)
            }
            LCUtils.removeAppKeychain(dataUUID: slot.container.folderName)
            slot.appModel.uiContainers.removeAll { $0.folderName == slot.container.folderName }
            if slot.appModel.uiSelectedContainer?.folderName == slot.container.folderName {
                slot.appModel.uiSelectedContainer = slot.appModel.uiContainers.first
            }
            if slot.appModel.uiDefaultDataFolder == slot.container.folderName {
                let nextDefault = slot.appModel.uiContainers.first?.folderName
                slot.appModel.uiDefaultDataFolder = nextDefault
                slot.appModel.appInfo.dataUUID = nextDefault
            }
            slot.appModel.appInfo.containers = slot.appModel.uiContainers
            sharedModel.appDataFolderNames.removeAll { $0 == slot.container.folderName }
            store.removeMetadata(for: slot.container.folderName)
            sharedModel.objectWillChange.send()
            store.bumpRevision()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
            errorShow = true
        }
    }
}
