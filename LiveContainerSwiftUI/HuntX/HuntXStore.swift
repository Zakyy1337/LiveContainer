//
//  HuntXStore.swift
//  LiveContainerSwiftUI
//

import Foundation
import SwiftUI

enum HuntXPillPosition: String, CaseIterable, Identifiable {
    case topLeft = "topLeft"
    case topRight = "topRight"
    case sideLeft = "sideLeft"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .topLeft: return "Верх-лево"
        case .topRight: return "Верх-право"
        case .sideLeft: return "Сбоку слева"
        }
    }
}

struct HuntXSlotItem: Identifiable {
    var id: String { container.folderName }
    let index: Int
    let appModel: LCAppModel
    let container: LCContainer

    var formattedIndex: String {
        String(format: "#%02d", index)
    }

    var displayName: String {
        container.name.isEmpty ? container.folderName : container.name
    }
}

enum HuntXCacheCleaner {
    /// Safely removes only contents of Library/Caches and tmp inside a container folder.
    /// Never touches Documents, Library/Preferences, LCContainerInfo.plist, or Keychain.
    @discardableResult
    static func cleanCache(forContainerURL containerURL: URL) -> UInt64 {
        let fm = FileManager.default
        let targets = [
            containerURL.appendingPathComponent("Library/Caches"),
            containerURL.appendingPathComponent("tmp")
        ]
        var freedBytes: UInt64 = 0

        for dirURL in targets {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dirURL.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            guard let children = try? fm.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
                options: []
            ) else {
                continue
            }
            for child in children {
                freedBytes += directorySize(at: child)
                try? fm.removeItem(at: child)
            }
        }
        return freedBytes
    }

    static func directorySize(at url: URL) -> UInt64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return 0
        }
        if !isDir.boolValue {
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            return (attrs?[.size] as? UInt64) ?? 0
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [],
            errorHandler: nil
        ) else {
            return 0
        }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else {
                continue
            }
            total += UInt64(max(0, size))
        }
        return total
    }

    static func formattedSize(_ bytes: UInt64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(bytes))
    }
}

final class HuntXStore: ObservableObject {
    static let shared = HuntXStore()

    private enum Keys {
        static let handles = "HuntX.slotHandles"
        static let completed = "HuntX.completedFolderNames"
        static let active = "HuntX.activeFolderName"
        static let autoCleanCache = "HuntX.autoCleanCache"
        static let pillPosition = "HuntX.pillPosition"
        static let selectedAppFilter = "HuntX.selectedAppFilter"
    }

    @Published var revision: Int = 0

    func bumpRevision() {
        revision &+= 1
    }

    @Published var handles: [String: String] {
        didSet { UserDefaults.standard.set(handles, forKey: Keys.handles) }
    }

    @Published var completedFolderNames: Set<String> {
        didSet { UserDefaults.standard.set(Array(completedFolderNames), forKey: Keys.completed) }
    }

    @Published var activeFolderName: String? {
        didSet { UserDefaults.standard.set(activeFolderName, forKey: Keys.active) }
    }

    @Published var autoCleanCache: Bool {
        didSet { UserDefaults.standard.set(autoCleanCache, forKey: Keys.autoCleanCache) }
    }

    @Published var pillPosition: HuntXPillPosition {
        didSet {
            UserDefaults.standard.set(pillPosition.rawValue, forKey: Keys.pillPosition)
            NotificationCenter.default.post(name: .huntXPillPositionDidChange, object: nil)
        }
    }

    @Published var selectedAppFilter: String? {
        didSet { UserDefaults.standard.set(selectedAppFilter, forKey: Keys.selectedAppFilter) }
    }

    private init() {
        let defaults = UserDefaults.standard
        self.handles = defaults.dictionary(forKey: Keys.handles) as? [String: String] ?? [:]
        let completedArr = defaults.stringArray(forKey: Keys.completed) ?? []
        self.completedFolderNames = Set(completedArr)
        self.activeFolderName = defaults.string(forKey: Keys.active)
        if defaults.object(forKey: Keys.autoCleanCache) == nil {
            self.autoCleanCache = true
        } else {
            self.autoCleanCache = defaults.bool(forKey: Keys.autoCleanCache)
        }
        let posRaw = defaults.string(forKey: Keys.pillPosition) ?? HuntXPillPosition.topLeft.rawValue
        self.pillPosition = HuntXPillPosition(rawValue: posRaw) ?? .topLeft
        self.selectedAppFilter = defaults.string(forKey: Keys.selectedAppFilter)
    }

    func handle(for folderName: String) -> String {
        handles[folderName] ?? ""
    }

    func setHandle(_ value: String, for folderName: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            handles.removeValue(forKey: folderName)
        } else {
            handles[folderName] = trimmed
        }
    }

    func buildSlots(from apps: [LCAppModel]) -> [HuntXSlotItem] {
        let filteredApps: [LCAppModel]
        if let filter = selectedAppFilter,
           apps.contains(where: { $0.appInfo.relativeBundlePath == filter }) {
            filteredApps = apps.filter { $0.appInfo.relativeBundlePath == filter }
        } else {
            filteredApps = apps
        }

        var result: [HuntXSlotItem] = []
        var idx = 1
        for app in filteredApps {
            if app.appInfo is BuiltInSideStoreAppInfo {
                continue
            }
            for container in app.uiContainers {
                result.append(HuntXSlotItem(index: idx, appModel: app, container: container))
                idx += 1
            }
        }
        return result
    }

    func nextSlot(in slots: [HuntXSlotItem]) -> HuntXSlotItem? {
        guard !slots.isEmpty else { return nil }
        if let active = activeFolderName,
           let activePos = slots.firstIndex(where: { $0.container.folderName == active }) {
            let afterActive = slots[(activePos + 1)...]
            if let nextUnfinished = afterActive.first(where: { !completedFolderNames.contains($0.container.folderName) }) {
                return nextUnfinished
            }
            if activePos + 1 < slots.count {
                return slots[activePos + 1]
            }
            return slots.first
        }
        if let firstUnfinished = slots.first(where: { !completedFolderNames.contains($0.container.folderName) }) {
            return firstUnfinished
        }
        return slots.first
    }

    func markSlotStarted(_ folderName: String) {
        if let prev = activeFolderName, prev != folderName {
            completedFolderNames.insert(prev)
        }
        activeFolderName = folderName
    }

    func markSlotCompleted(_ folderName: String) {
        completedFolderNames.insert(folderName)
    }

    func resetCycle() {
        completedFolderNames.removeAll()
        activeFolderName = nil
    }

    func removeMetadata(for folderName: String) {
        handles.removeValue(forKey: folderName)
        completedFolderNames.remove(folderName)
        if activeFolderName == folderName {
            activeFolderName = nil
        }
    }

    @MainActor
    func batchCreateContainers(
        for appModel: LCAppModel,
        sharedModel: SharedModel,
        count: Int,
        prefix: String,
        isolateKeychain: Bool,
        spoofIDFV: Bool,
        pad: Bool = true,
        exactNames: [String]? = nil,
        createdOut: ((LCContainer) -> Void)? = nil
    ) throws -> Int {
        let safeCount = max(1, min(50, count))
        // HuntX 3.8.20: pad=false -> no two-digit padding ("TT_1"); pad=false with empty prefix -> plain numbers "1", "2", ...
        let trimmedPrefix = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrefix = trimmedPrefix.isEmpty ? (pad ? "TT_" : "") : trimmedPrefix

        let fm = FileManager.default
        let baseDataPath = appModel.uiIsShared ? LCPath.lcGroupDataPath : LCPath.dataPath
        if !fm.fileExists(atPath: baseDataPath.path) {
            try fm.createDirectory(at: baseDataPath, withIntermediateDirectories: true)
        }

        // Determine starting number for prefix
        var maxNumber = 0
        for existing in appModel.uiContainers {
            if cleanPrefix.isEmpty {
                if let num = Int(existing.name.trimmingCharacters(in: .whitespaces)), num > 0 {
                    maxNumber = max(maxNumber, num)
                }
            } else if existing.name.hasPrefix(cleanPrefix) {
                let suffix = String(existing.name.dropFirst(cleanPrefix.count))
                if let num = Int(suffix) {
                    maxNumber = max(maxNumber, num)
                }
            }
        }

        // Build free keychain group pool. Group 0 is the shared/default group
        // (TEAM.com.kdt.livecontainer.shared), so slots always get a non-zero isolated group.
        var freeGroups = Set(1..<SharedModel.keychainAccessGroupCount)
        for existing in appModel.uiContainers {
            freeGroups.remove(existing.keychainGroupId)
        }

        let bundleId = appModel.bundleIdentifier
        var created = 0

        for i in 1...safeCount {
            let folderUUID = UUID().uuidString
            let dest = baseDataPath.appendingPathComponent(folderUUID)
            try fm.createDirectory(at: dest, withIntermediateDirectories: true)

            let slotNumber = maxNumber + i
            let displayName: String
            if let exactNames, i - 1 < exactNames.count {
                displayName = exactNames[i - 1]
            } else if pad {
                displayName = String(format: "%@%02d", cleanPrefix, slotNumber)
            } else {
                displayName = "\(cleanPrefix)\(slotNumber)"
            }

            let newContainer = LCContainer(folderName: folderUUID, name: displayName, isShared: appModel.uiIsShared)
            newContainer.isolateAppGroup = isolateKeychain
            let freshEnv = LCContainerEnvProfile.generate()
            newContainer.envProfile = freshEnv
            _ = spoofIDFV
            newContainer.spoofIdentifierForVendor = true
            newContainer.spoofedIdentifier = freshEnv.idfv

            let keychainGroupId: Int
            if isolateKeychain, let freeGroup = freeGroups.randomElement() {
                freeGroups.remove(freeGroup)
                keychainGroupId = freeGroup
            } else {
                keychainGroupId = Int.random(in: 1..<SharedModel.keychainAccessGroupCount)
            }

            sharedModel.appDataFolderNames.append(folderUUID)
            appModel.uiContainers.append(newContainer)
            if appModel.uiSelectedContainer == nil {
                appModel.uiSelectedContainer = newContainer
            }
            if appModel.uiDefaultDataFolder == nil {
                appModel.uiDefaultDataFolder = folderUUID
                appModel.appInfo.dataUUID = folderUUID
            }

            newContainer.makeLCContainerInfoPlist(appIdentifier: bundleId, keychainGroupId: keychainGroupId)
            createdOut?(newContainer)
            created += 1
        }

        appModel.appInfo.containers = appModel.uiContainers
        sharedModel.objectWillChange.send()
        bumpRevision()
        return created
    }
}

extension Notification.Name {
    static let huntXPillPositionDidChange = Notification.Name("HuntXPillPositionDidChange")
}
