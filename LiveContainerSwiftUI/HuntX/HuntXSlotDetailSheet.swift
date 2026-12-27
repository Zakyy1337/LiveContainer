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

    @State private var confirmResetData: Bool = false
    @State private var confirmDelete: Bool = false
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
                        saveChanges()
                        dismiss()
                    }
                }
            }
            .onAppear {
                nameText = slot.container.name
                handleText = store.handle(for: slot.container.folderName)
                refreshSize()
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

    private func saveChanges() {
        let trimmedName = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty && trimmedName != slot.container.name {
            slot.container.name = trimmedName
            slot.container.makeLCContainerInfoPlist(
                appIdentifier: slot.appModel.bundleIdentifier,
                keychainGroupId: slot.container.keychainGroupId
            )
            slot.appModel.appInfo.containers = slot.appModel.uiContainers
        }
        store.setHandle(handleText, for: slot.container.folderName)
        sharedModel.objectWillChange.send()
        store.bumpRevision()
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
        let url = slot.container.containerURL
        DispatchQueue.global(qos: .userInitiated).async {
            let freed = HuntXCacheCleaner.cleanCache(forContainerURL: url)
            let newSize = HuntXCacheCleaner.directorySize(at: url)
            DispatchQueue.main.async {
                infoMessage = "Очищено: \(HuntXCacheCleaner.formattedSize(freed))"
                sizeText = HuntXCacheCleaner.formattedSize(newSize)
            }
        }
    }

    private func resetContainerData() {
        if let usingLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: slot.container.folderName) {
            errorMessage = "Контейнер сейчас используется (\(usingLC)). Закрой его сначала."
            errorShow = true
            return
        }
        do {
            let fm = FileManager.default
            for file in try fm.contentsOfDirectory(at: slot.container.containerURL, includingPropertiesForKeys: nil) {
                if file.lastPathComponent == "LCContainerInfo.plist" {
                    continue
                }
                try fm.removeItem(at: file)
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
