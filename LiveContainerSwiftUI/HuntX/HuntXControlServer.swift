//
//  HuntXControlServer.swift
//  LiveContainerSwiftUI
//

import Foundation
import Network
import UIKit
import os

final class HuntXControlServer {
    static let shared = HuntXControlServer()
    static let port: UInt16 = 8765

    private let queue = DispatchQueue(label: "com.huntx.control.server", qos: .userInitiated)
    private var listener: NWListener?
    private var observerInstalled = false
    private var isStarting = false

    private init() {}

    func start() {
        DispatchQueue.main.async {
            UIDevice.current.isBatteryMonitoringEnabled = true
            if !self.observerInstalled {
                self.observerInstalled = true
                NotificationCenter.default.addObserver(
                    forName: UIApplication.willEnterForegroundNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    self?.restartIfNeeded()
                }
            }
        }
        queue.async { [weak self] in
            self?.startListenerLocked()
        }
    }

    private func restartIfNeeded() {
        queue.async { [weak self] in
            guard let self else { return }
            if let existing = self.listener, case .ready = existing.state {
                return
            }
            self.listener?.cancel()
            self.listener = nil
            self.startListenerLocked()
        }
    }

    private func startListenerLocked() {
        guard !isStarting else { return }
        if let existing = listener, case .ready = existing.state {
            return
        }
        isStarting = true
        defer { isStarting = false }

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredInterfaceType = .loopback
            guard let nwPort = NWEndpoint.Port(rawValue: Self.port) else {
                NSLog("[HuntXBridge] Invalid port \(Self.port)")
                return
            }
            let newListener = try NWListener(using: params, on: nwPort)
            newListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    NSLog("[HuntXBridge] Listening on loopback:\(Self.port)")
                case .failed(let error):
                    NSLog("[HuntXBridge] Listener failed: \(error.localizedDescription)")
                    self.listener?.cancel()
                    self.listener = nil
                    self.queue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                        self?.startListenerLocked()
                    }
                case .cancelled:
                    if self.listener === newListener {
                        self.listener = nil
                    }
                default:
                    break
                }
            }
            newListener.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }
            self.listener = newListener
            newListener.start(queue: queue)
        } catch {
            NSLog("[HuntXBridge] Failed to create listener: \(error.localizedDescription)")
        }
    }

    // MARK: - HTTP/1.1 Connection Handling

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveHTTP(connection: connection, buffer: Data())
    }

    private func receiveHTTP(connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if let error {
                NSLog("[HuntXBridge] Receive error: \(error.localizedDescription)")
                connection.cancel()
                return
            }

            var acc = buffer
            if let data, !data.isEmpty {
                acc.append(data)
            }

            if acc.count > 1_048_576 {
                self.sendJSON(connection: connection, status: 413, reason: "Payload Too Large", body: ["ok": false, "error": "payload_too_large"])
                return
            }

            let sep = Data([13, 10, 13, 10]) // \r\n\r\n
            if let headerRange = acc.range(of: sep) {
                let headerData = acc.subdata(in: 0..<headerRange.lowerBound)
                let bodyStart = headerRange.upperBound
                guard let headerText = String(data: headerData, encoding: .utf8) else {
                    self.sendJSON(connection: connection, status: 400, reason: "Bad Request", body: ["ok": false, "error": "invalid_headers"])
                    return
                }
                let lines = headerText.components(separatedBy: "\r\n")
                guard let requestLine = lines.first else {
                    self.sendJSON(connection: connection, status: 400, reason: "Bad Request", body: ["ok": false, "error": "empty_request"])
                    return
                }
                let parts = requestLine.split(separator: " ")
                guard parts.count >= 2 else {
                    self.sendJSON(connection: connection, status: 400, reason: "Bad Request", body: ["ok": false, "error": "malformed_request_line"])
                    return
                }
                let method = String(parts[0]).uppercased()
                let rawPath = String(parts[1])
                let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath

                var contentLength = 0
                for line in lines.dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        if key == "content-length" {
                            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                            contentLength = Int(val) ?? 0
                        }
                    }
                }

                let currentBodyCount = acc.count - bodyStart
                if currentBodyCount < contentLength && !isComplete {
                    self.receiveHTTP(connection: connection, buffer: acc)
                    return
                }

                let bodyEnd = min(acc.count, bodyStart + max(0, contentLength))
                let bodyData = bodyEnd > bodyStart ? acc.subdata(in: bodyStart..<bodyEnd) : Data()

                Task {
                    await self.routeRequest(method: method, path: path, bodyData: bodyData, connection: connection)
                }
                return
            }

            if isComplete {
                connection.cancel()
            } else {
                self.receiveHTTP(connection: connection, buffer: acc)
            }
        }
    }

    private func parseJSONBody(_ data: Data) -> [String: Any] {
        guard !data.isEmpty else { return [:] }
        if let obj = try? JSONSerialization.jsonObject(with: data, options: []),
           let dict = obj as? [String: Any] {
            return dict
        }
        return [:]
    }

    private func sendJSON(connection: NWConnection, status: Int = 200, reason: String = "OK", body: [String: Any]) {
        let jsonData: Data
        if JSONSerialization.isValidJSONObject(body),
           let encoded = try? JSONSerialization.data(withJSONObject: body, options: []) {
            jsonData = encoded
        } else {
            jsonData = Data("{\"ok\":false,\"error\":\"json_encode_failed\"}".utf8)
        }

        let header = "HTTP/1.1 \(status) \(reason)\r\n"
            + "Content-Type: application/json; charset=utf-8\r\n"
            + "Content-Length: \(jsonData.count)\r\n"
            + "Connection: close\r\n"
            + "\r\n"
        var responseData = Data(header.utf8)
        responseData.append(jsonData)

        connection.send(content: responseData, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - Routing

    private func routeRequest(method: String, path: String, bodyData: Data, connection: NWConnection) async {
        let json = parseJSONBody(bodyData)

        switch (method, path) {
        case ("GET", "/health"):
            sendJSON(connection: connection, body: [
                "ok": true,
                "service": "huntx-bridge",
                "port": Int(Self.port)
            ])

        case ("GET", "/status"):
            let payload = await buildStatusPayload()
            sendJSON(connection: connection, body: payload)

        case ("GET", "/slots"):
            let payload = await buildSlotsPayload()
            sendJSON(connection: connection, body: payload)

        case ("POST", "/scale"):
            let ratioVal = (json["ratio"] as? NSNumber)?.doubleValue
            guard let ratioVal else {
                sendJSON(connection: connection, status: 400, reason: "Bad Request", body: ["ok": false, "error": "missing_ratio"])
                return
            }
            let result = await MainActor.run { () -> [String: Any] in
                let applied = Double(HuntXOverlayManager.shared.setScaleRatio(CGFloat(ratioVal)))
                return [
                    "ok": true,
                    "scale_ratio": (applied * 100).rounded() / 100,
                    "is_running": HuntXOverlayManager.shared.isWindowRunning
                ]
            }
            sendJSON(connection: connection, body: result)

        case ("POST", "/slot/launch"):
            let slotIndex = (json["slot"] as? NSNumber)?.intValue
            let uuid = (json["uuid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let (status, reason, payload) = await launchSlot(slotIndex: slotIndex, uuid: uuid)
            sendJSON(connection: connection, status: status, reason: reason, body: payload)

        case ("POST", "/slot/close"):
            await MainActor.run {
                HuntXOverlayManager.shared.closeCurrentWindow(andLaunchNext: false)
            }
            sendJSON(connection: connection, body: ["ok": true])

        case ("POST", "/slot/next"):
            let (status, reason, payload) = await launchNextSlot()
            sendJSON(connection: connection, status: status, reason: reason, body: payload)

        case ("POST", "/slot/set-handle"):
            guard let uuid = (json["uuid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !uuid.isEmpty else {
                sendJSON(connection: connection, status: 400, reason: "Bad Request", body: ["ok": false, "error": "missing_uuid"])
                return
            }
            let handle = (json["handle"] as? String) ?? ""
            let saved = await MainActor.run { () -> String in
                HuntXStore.shared.setHandle(handle, for: uuid)
                HuntXStore.shared.bumpRevision()
                return HuntXStore.shared.handle(for: uuid)
            }
            sendJSON(connection: connection, body: ["ok": true, "uuid": uuid, "handle": saved])

        case ("POST", "/slot/clear-cache"):
            let slotIndex = (json["slot"] as? NSNumber)?.intValue
            let uuid = (json["uuid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let (status, reason, payload) = await clearSlotCache(slotIndex: slotIndex, uuid: uuid)
            sendJSON(connection: connection, status: status, reason: reason, body: payload)

        case ("POST", "/slot/reset"):
            let slotIndex = (json["slot"] as? NSNumber)?.intValue
            let uuid = (json["uuid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let (status, reason, payload) = await resetSlot(slotIndex: slotIndex, uuid: uuid)
            sendJSON(connection: connection, status: status, reason: reason, body: payload)

        case ("POST", "/slots/create"):
            let rawCount = (json["count"] as? NSNumber)?.intValue ?? 1
            let count = max(1, min(10, rawCount))
            let prefix = (json["prefix"] as? String) ?? "TT_"
            let (status, reason, payload) = await createSlots(count: count, prefix: prefix)
            sendJSON(connection: connection, status: status, reason: reason, body: payload)

        case ("POST", "/keyboard/dismiss"):
            await MainActor.run {
                HuntXOverlayManager.shared.dismissKeyboard()
            }
            sendJSON(connection: connection, body: ["ok": true])

        case ("POST", "/clipboard"):
            guard let text = json["text"] as? String else {
                sendJSON(connection: connection, status: 400, reason: "Bad Request", body: ["ok": false, "error": "missing_text"])
                return
            }
            let clearAfter = (json["clear_after_sec"] as? NSNumber)?.doubleValue ?? 3.0
            await MainActor.run {
                UIPasteboard.general.string = text
                if clearAfter > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + clearAfter) {
                        if UIPasteboard.general.string == text {
                            UIPasteboard.general.string = ""
                        }
                    }
                }
            }
            sendJSON(connection: connection, body: ["ok": true, "length": text.count])

        default:
            sendJSON(connection: connection, status: 404, reason: "Not Found", body: ["ok": false, "error": "not_found", "path": path])
        }
    }

    // MARK: - Endpoint Implementations

    private func buildStatusPayload() async -> [String: Any] {
        return await MainActor.run {
            let store = HuntXStore.shared
            let overlay = HuntXOverlayManager.shared
            let slots = store.buildSlots(from: DataManager.shared.model.apps)
            let activeUUID = overlay.currentActiveDataUUID ?? store.activeFolderName
            let activeSlot = slots.first(where: { $0.container.folderName == activeUUID })

            UIDevice.current.isBatteryMonitoringEnabled = true
            let rawLevel = UIDevice.current.batteryLevel
            let batteryLevel: Double = rawLevel >= 0 ? Double((rawLevel * 100).rounded() / 100) : -1.0
            let batteryState: String
            switch UIDevice.current.batteryState {
            case .unplugged: batteryState = "unplugged"
            case .charging: batteryState = "charging"
            case .full: batteryState = "full"
            default: batteryState = "unknown"
            }

            let thermalState: String
            switch ProcessInfo.processInfo.thermalState {
            case .nominal: thermalState = "nominal"
            case .fair: thermalState = "fair"
            case .serious: thermalState = "serious"
            case .critical: thermalState = "critical"
            @unknown default: thermalState = "unknown"
            }

            let homeURL = URL(fileURLWithPath: NSHomeDirectory())
            let diskFree = (try? homeURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
            let ramFree = Int(os_proc_available_memory())

            let scaleRatio = (Double(overlay.currentScaleRatio()) * 100).rounded() / 100

            var resp: [String: Any] = [
                "ok": true,
                "active_uuid": activeUUID ?? NSNull(),
                "active_slot": activeSlot?.index ?? NSNull(),
                "active_label": activeSlot?.formattedIndex ?? NSNull(),
                "is_running": overlay.isWindowRunning,
                "scale_ratio": scaleRatio,
                "slots_count": slots.count,
                "telemetry": [
                    "battery_level": batteryLevel,
                    "battery_state": batteryState,
                    "thermal_state": thermalState,
                    "disk_free_bytes": diskFree,
                    "ram_free_bytes": ramFree
                ]
            ]
            if let handle = activeSlot.map({ store.handle(for: $0.container.folderName) }), !handle.isEmpty {
                resp["active_handle"] = handle
            }
            return resp
        }
    }

    private func buildSlotsPayload() async -> [String: Any] {
        struct SlotSnapshot {
            let index: Int
            let label: String
            let uuid: String
            let name: String
            let handle: String
            let isActive: Bool
            let completed: Bool
            let url: URL
        }

        let snapshots: [SlotSnapshot] = await MainActor.run {
            let store = HuntXStore.shared
            let overlay = HuntXOverlayManager.shared
            let slots = store.buildSlots(from: DataManager.shared.model.apps)
            let activeUUID = overlay.currentActiveDataUUID ?? store.activeFolderName
            return slots.map { slot in
                SlotSnapshot(
                    index: slot.index,
                    label: slot.formattedIndex,
                    uuid: slot.container.folderName,
                    name: slot.displayName,
                    handle: store.handle(for: slot.container.folderName),
                    isActive: slot.container.folderName == activeUUID,
                    completed: store.completedFolderNames.contains(slot.container.folderName),
                    url: slot.container.containerURL
                )
            }
        }

        let items: [[String: Any]] = snapshots.map { snap in
            let sizeBytes = HuntXCacheCleaner.directorySize(at: snap.url)
            return [
                "index": snap.index,
                "label": snap.label,
                "uuid": snap.uuid,
                "name": snap.name,
                "handle": snap.handle,
                "is_active": snap.isActive,
                "completed": snap.completed,
                "size_bytes": sizeBytes
            ]
        }
        return ["ok": true, "slots": items]
    }

    private func resolveTargetSlot(slotIndex: Int?, uuid: String?) async -> HuntXSlotItem? {
        return await MainActor.run {
            let store = HuntXStore.shared
            let slots = store.buildSlots(from: DataManager.shared.model.apps)
            if let uuid, !uuid.isEmpty {
                return slots.first(where: { $0.container.folderName == uuid })
            }
            if let slotIndex {
                return slots.first(where: { $0.index == slotIndex })
            }
            if let active = store.activeFolderName,
               let match = slots.first(where: { $0.container.folderName == active }) {
                return match
            }
            return store.nextSlot(in: slots)
        }
    }

    private func launchSlot(slotIndex: Int?, uuid: String?) async -> (Int, String, [String: Any]) {
        guard let target = await resolveTargetSlot(slotIndex: slotIndex, uuid: uuid) else {
            return (404, "Not Found", ["ok": false, "error": "slot_not_found"])
        }
        return await launchResolvedSlot(target)
    }

    private func launchNextSlot() async -> (Int, String, [String: Any]) {
        let nextTarget: HuntXSlotItem? = await MainActor.run {
            let store = HuntXStore.shared
            let slots = store.buildSlots(from: DataManager.shared.model.apps)
            return store.nextSlot(in: slots)
        }
        guard let target = nextTarget else {
            return (404, "Not Found", ["ok": false, "error": "no_slots"])
        }
        return await launchResolvedSlot(target)
    }

    private func launchResolvedSlot(_ target: HuntXSlotItem) async -> (Int, String, [String: Any]) {
        let wasRunning = await MainActor.run { () -> Bool in
            if HuntXOverlayManager.shared.isWindowRunning {
                HuntXOverlayManager.shared.closeCurrentWindow(andLaunchNext: false)
                return true
            }
            return false
        }

        if wasRunning {
            try? await Task.sleep(nanoseconds: 400_000_000)
        }

        await MainActor.run {
            HuntXStore.shared.markSlotStarted(target.container.folderName)
            UserDefaults.standard.set(true, forKey: "LCLaunchMultitaskMaximized")
            LCUtils.appGroupUserDefault.set(0, forKey: "LCMultitaskMode")
            HuntXOverlayManager.shared.prepareLaunch(slot: target) {
                Task {
                    _ = await HuntXControlServer.shared.launchNextSlot()
                }
            }
        }

        let canMultitask: Bool
        if #available(iOS 16.0, *) {
            canMultitask = (LCUtils.liveProcessBundleIdentifier() != nil)
        } else {
            canMultitask = false
        }

        do {
            try await target.appModel.runApp(
                multitask: canMultitask,
                containerFolderName: target.container.folderName
            )
            return (200, "OK", [
                "ok": true,
                "slot": target.index,
                "label": target.formattedIndex,
                "uuid": target.container.folderName,
                "name": target.displayName
            ])
        } catch {
            return (500, "Internal Server Error", [
                "ok": false,
                "error": error.localizedDescription
            ])
        }
    }

    private func clearSlotCache(slotIndex: Int?, uuid: String?) async -> (Int, String, [String: Any]) {
        guard let target = await resolveTargetSlot(slotIndex: slotIndex, uuid: uuid) else {
            return (404, "Not Found", ["ok": false, "error": "slot_not_found"])
        }
        let freed = HuntXCacheCleaner.cleanCache(forContainerURL: target.container.containerURL)
        return (200, "OK", [
            "ok": true,
            "uuid": target.container.folderName,
            "label": target.formattedIndex,
            "freed_bytes": freed
        ])
    }

    private func resetSlot(slotIndex: Int?, uuid: String?) async -> (Int, String, [String: Any]) {
        guard let target = await resolveTargetSlot(slotIndex: slotIndex, uuid: uuid) else {
            return (404, "Not Found", ["ok": false, "error": "slot_not_found"])
        }

        let closedCurrent = await MainActor.run { () -> Bool in
            if HuntXOverlayManager.shared.currentActiveDataUUID == target.container.folderName,
               HuntXOverlayManager.shared.isWindowRunning {
                HuntXOverlayManager.shared.closeCurrentWindow(andLaunchNext: false)
                return true
            }
            return false
        }
        if closedCurrent {
            try? await Task.sleep(nanoseconds: 500_000_000)
        }

        if let usingLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: target.container.folderName) {
            return (409, "Conflict", [
                "ok": false,
                "error": "container_in_use",
                "using_lc": usingLC
            ])
        }

        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: target.container.containerURL.path) {
                let contents = try fm.contentsOfDirectory(at: target.container.containerURL, includingPropertiesForKeys: nil)
                for file in contents {
                    if file.lastPathComponent == "LCContainerInfo.plist" {
                        continue
                    }
                    try fm.removeItem(at: file)
                }
            }
            LCUtils.removeAppKeychain(dataUUID: target.container.folderName)
            await MainActor.run {
                HuntXStore.shared.setHandle("", for: target.container.folderName)
                HuntXStore.shared.completedFolderNames.remove(target.container.folderName)
                HuntXStore.shared.bumpRevision()
            }
            return (200, "OK", [
                "ok": true,
                "uuid": target.container.folderName,
                "label": target.formattedIndex
            ])
        } catch {
            return (500, "Internal Server Error", [
                "ok": false,
                "error": error.localizedDescription
            ])
        }
    }

    private func createSlots(count: Int, prefix: String) async -> (Int, String, [String: Any]) {
        return await MainActor.run {
            let store = HuntXStore.shared
            let sharedModel = DataManager.shared.model
            let targetApp: LCAppModel?
            if let filter = store.selectedAppFilter,
               let match = sharedModel.apps.first(where: { $0.appInfo.relativeBundlePath == filter }) {
                targetApp = match
            } else {
                targetApp = sharedModel.apps.first(where: { !($0.appInfo is BuiltInSideStoreAppInfo) })
            }
            guard let appModel = targetApp else {
                return (404, "Not Found", ["ok": false, "error": "no_target_app"])
            }
            do {
                let created = try store.batchCreateContainers(
                    for: appModel,
                    sharedModel: sharedModel,
                    count: count,
                    prefix: prefix,
                    isolateKeychain: true,
                    spoofIDFV: true
                )
                let total = store.buildSlots(from: sharedModel.apps).count
                return (200, "OK", [
                    "ok": true,
                    "created": created,
                    "slots_count": total
                ])
            } catch {
                return (500, "Internal Server Error", [
                    "ok": false,
                    "error": error.localizedDescription
                ])
            }
        }
    }
}
