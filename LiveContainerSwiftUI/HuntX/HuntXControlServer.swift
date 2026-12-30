//
//  HuntXControlServer.swift
//  LiveContainerSwiftUI
//

import Foundation
import Network
import UIKit
import Photos
import os

final class HuntXControlServer {
    static let shared = HuntXControlServer()
    static let port: UInt16 = 8765
    /// Max request size kept in memory (JSON endpoints, base64 images).
    static let maxBodyBytes = 8_388_608
    /// Max streamed video upload size (written to a temp file, not RAM).
    static let maxVideoBytes = 209_715_200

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

            // Header section guard (applies before we know the route).
            if acc.count > Self.maxBodyBytes && acc.range(of: Data([13, 10, 13, 10])) == nil {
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
                var queryItems: [String: String] = [:]
                if let comps = URLComponents(string: "http://localhost" + rawPath),
                   let items = comps.queryItems {
                    for item in items {
                        queryItems[item.name] = item.value ?? ""
                    }
                }

                var contentLength = 0
                var contentType = ""
                var isChunked = false
                for line in lines.dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        if key == "content-length" {
                            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                            contentLength = Int(val) ?? 0
                        } else if key == "content-type" {
                            contentType = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces).lowercased()
                        } else if key == "transfer-encoding" {
                            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces).lowercased()
                            if val.contains("chunked") {
                                isChunked = true
                            }
                        }
                    }
                }

                // Large media upload (video): stream the body straight to a temp file instead of RAM.
                let kindParam = (queryItems["kind"] ?? queryItems["type"] ?? "").trimmingCharacters(in: .whitespaces).lowercased()
                let isVideoUpload = method == "POST" && (
                    path == "/videos/save" ||
                    (path == "/photos/save" && (kindParam == "video" || contentType.hasPrefix("video/")))
                )
                if isVideoUpload {
                    if isChunked {
                        self.sendJSON(connection: connection, status: 411, reason: "Length Required", body: ["ok": false, "error": "chunked_not_supported_send_content_length"])
                        return
                    }
                    if contentLength <= 0 {
                        self.sendJSON(connection: connection, status: 411, reason: "Length Required", body: ["ok": false, "error": "missing_content_length"])
                        return
                    }
                    if contentLength > Self.maxVideoBytes {
                        self.sendJSON(connection: connection, status: 413, reason: "Payload Too Large", body: ["ok": false, "error": "video_too_large", "max_bytes": Self.maxVideoBytes])
                        return
                    }
                    let ext = Self.videoFileExtension(queryItems: queryItems, contentType: contentType)
                    let tempURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("huntx_video_\(UUID().uuidString).\(ext)")
                    guard FileManager.default.createFile(atPath: tempURL.path, contents: nil),
                          let handle = try? FileHandle(forWritingTo: tempURL) else {
                        self.sendJSON(connection: connection, status: 500, reason: "Internal Server Error", body: ["ok": false, "error": "temp_file_create_failed"])
                        return
                    }
                    let initial = acc.subdata(in: bodyStart..<acc.count)
                    self.receiveVideoBody(
                        connection: connection,
                        handle: handle,
                        tempURL: tempURL,
                        expected: contentLength,
                        received: 0,
                        chunk: initial,
                        isComplete: isComplete
                    )
                    return
                }

                if acc.count > Self.maxBodyBytes {
                    self.sendJSON(connection: connection, status: 413, reason: "Payload Too Large", body: ["ok": false, "error": "payload_too_large"])
                    return
                }

                let currentBodyCount = acc.count - bodyStart
                if currentBodyCount < contentLength && !isComplete {
                    self.receiveHTTP(connection: connection, buffer: acc)
                    return
                }

                let bodyEnd = min(acc.count, bodyStart + max(0, contentLength))
                let bodyData = bodyEnd > bodyStart ? acc.subdata(in: bodyStart..<bodyEnd) : Data()

                Task {
                    await self.routeRequest(method: method, path: path, queryItems: queryItems, bodyData: bodyData, connection: connection)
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

    private func routeRequest(method: String, path: String, queryItems: [String: String], bodyData: Data, connection: NWConnection) async {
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
            let multitaskOverride = (json["multitask"] as? NSNumber)?.boolValue
            let fallbackNonMultitask = (json["fallback_non_multitask"] as? NSNumber)?.boolValue ?? false
            let (status, reason, payload) = await launchSlot(slotIndex: slotIndex, uuid: uuid, multitaskOverride: multitaskOverride, fallbackNonMultitask: fallbackNonMultitask)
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

        case ("GET", "/slot/env"):
            let qUUID = queryItems["uuid"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let qSlot = queryItems["slot"].flatMap { Int($0) }
            let (status, reason, payload) = await getSlotEnv(slotIndex: qSlot, uuid: qUUID)
            sendJSON(connection: connection, status: status, reason: reason, body: payload)

        case ("POST", "/slot/env"):
            let slotIndex = (json["slot"] as? NSNumber)?.intValue
            let uuid = (json["uuid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let (status, reason, payload) = await updateSlotEnv(slotIndex: slotIndex, uuid: uuid, json: json)
            sendJSON(connection: connection, status: status, reason: reason, body: payload)

        case ("POST", "/slot/env/regenerate"):
            let slotIndex = (json["slot"] as? NSNumber)?.intValue
            let uuid = (json["uuid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let preserveLocale = (json["preserve_locale"] as? NSNumber)?.boolValue ?? true
            let (status, reason, payload) = await regenerateSlotEnv(slotIndex: slotIndex, uuid: uuid, preserveLocale: preserveLocale)
            sendJSON(connection: connection, status: status, reason: reason, body: payload)

        case ("POST", "/slot/delete"):
            let slotIndex = (json["slot"] as? NSNumber)?.intValue
            let uuid = (json["uuid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let forceClose = (json["force_close"] as? NSNumber)?.boolValue ?? false
            let (status, reason, payload) = await deleteSlot(slotIndex: slotIndex, uuid: uuid, forceClose: forceClose)
            sendJSON(connection: connection, status: status, reason: reason, body: payload)

        case ("POST", "/clipboard"):
            guard let text = json["text"] as? String else {
                sendJSON(connection: connection, status: 400, reason: "Bad Request", body: ["ok": false, "error": "missing_text"])
                return
            }
            let explicitUUID = (json["uuid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let clearAfter = (json["clear_after_sec"] as? NSNumber)?.doubleValue ?? 3.0
            let pbUsed: String = await MainActor.run {
                let store = HuntXStore.shared
                let overlay = HuntXOverlayManager.shared
                let targetUUID = (explicitUUID?.isEmpty == false ? explicitUUID : nil)
                    ?? overlay.currentActiveDataUUID
                    ?? store.activeFolderName
                var useIsolated = false
                if let uuid = targetUUID, !uuid.isEmpty {
                    let slots = store.buildSlots(from: DataManager.shared.model.apps)
                    if let slot = slots.first(where: { $0.container.folderName == uuid }) {
                        useIsolated = slot.container.envProfile?.isolatePasteboard ?? true
                    } else {
                        useIsolated = true
                    }
                }
                if useIsolated, let uuid = targetUUID, !uuid.isEmpty {
                    let pbNameStr = "huntx.pb.\(uuid)"
                    let pbName = UIPasteboard.Name(pbNameStr)
                    if let pb = UIPasteboard(name: pbName, create: true) {
                        pb.string = text
                        if clearAfter > 0 {
                            DispatchQueue.main.asyncAfter(deadline: .now() + clearAfter) {
                                if let cur = UIPasteboard(name: pbName, create: false), cur.string == text {
                                    cur.string = ""
                                }
                            }
                        }
                        return pbNameStr
                    }
                }
                UIPasteboard.general.string = text
                if clearAfter > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + clearAfter) {
                        if UIPasteboard.general.string == text {
                            UIPasteboard.general.string = ""
                        }
                    }
                }
                return "general"
            }
            sendJSON(connection: connection, body: ["ok": true, "length": text.count, "pasteboard": pbUsed])

        case ("POST", "/videos/save"):
            // Video bodies are streamed to a temp file in receiveHTTP and never reach this router.
            sendJSON(connection: connection, status: 400, reason: "Bad Request", body: ["ok": false, "error": "video_body_not_streamed"])

        case ("POST", "/photos/save"):
            guard let rawB64 = (json["image_base64"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !rawB64.isEmpty else {
                sendJSON(connection: connection, status: 400, reason: "Bad Request", body: ["ok": false, "error": "missing_image_base64"])
                return
            }
            let cleanedB64: String
            if let commaIdx = rawB64.firstIndex(of: ","), rawB64.hasPrefix("data:") {
                cleanedB64 = String(rawB64[rawB64.index(after: commaIdx)...])
            } else {
                cleanedB64 = rawB64
            }
            guard let imgData = Data(base64Encoded: cleanedB64, options: .ignoreUnknownCharacters),
                  let uiImage = UIImage(data: imgData) else {
                sendJSON(connection: connection, status: 400, reason: "Bad Request", body: ["ok": false, "error": "invalid_image_data"])
                return
            }
            let (status, reason, payload) = await savePhotoToLibrary(image: uiImage)
            sendJSON(connection: connection, status: status, reason: reason, body: payload)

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
            if let activeUUID, let exitReason = overlay.guestExitReason(for: activeUUID) {
                resp["guest_exit_reason"] = exitReason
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
            let env: [String: Any]
        }

        let snapshots: [SlotSnapshot] = await MainActor.run {
            let store = HuntXStore.shared
            let overlay = HuntXOverlayManager.shared
            let slots = store.buildSlots(from: DataManager.shared.model.apps)
            let activeUUID = overlay.currentActiveDataUUID ?? store.activeFolderName
            return slots.map { slot in
                let profile = slot.container.ensureEnvProfile(appIdentifier: slot.appModel.bundleIdentifier)
                return SlotSnapshot(
                    index: slot.index,
                    label: slot.formattedIndex,
                    uuid: slot.container.folderName,
                    name: slot.displayName,
                    handle: store.handle(for: slot.container.folderName),
                    isActive: slot.container.folderName == activeUUID,
                    completed: store.completedFolderNames.contains(slot.container.folderName),
                    url: slot.container.containerURL,
                    env: profile.toJSONDict()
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
                "size_bytes": sizeBytes,
                "env": snap.env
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

    private func launchSlot(slotIndex: Int?, uuid: String?, multitaskOverride: Bool? = nil, fallbackNonMultitask: Bool = false) async -> (Int, String, [String: Any]) {
        guard let target = await resolveTargetSlot(slotIndex: slotIndex, uuid: uuid) else {
            return (404, "Not Found", ["ok": false, "error": "slot_not_found"])
        }
        return await launchResolvedSlot(target, multitaskOverride: multitaskOverride, fallbackNonMultitask: fallbackNonMultitask)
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

    private func launchResolvedSlot(_ target: HuntXSlotItem, multitaskOverride: Bool? = nil, fallbackNonMultitask: Bool = false) async -> (Int, String, [String: Any]) {
        let wasRunning = await MainActor.run { () -> Bool in
            if HuntXOverlayManager.shared.hasOpenWindow {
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
            UserDefaults.standard.set(true, forKey: "BKNoWatchdogs")
            LCUtils.appGroupUserDefault.set(0, forKey: "LCMultitaskMode")
            HuntXOverlayManager.shared.prepareLaunch(slot: target) {
                Task {
                    _ = await HuntXControlServer.shared.launchNextSlot()
                }
            }
        }

        let supportsMultitask: Bool
        if #available(iOS 16.0, *) {
            supportsMultitask = (LCUtils.liveProcessBundleIdentifier() != nil)
        } else {
            supportsMultitask = false
        }
        let disableMultitaskPref = UserDefaults.standard.bool(forKey: "HuntXDisableMultitask")
        let useMultitask = multitaskOverride ?? (supportsMultitask && !disableMultitaskPref)
        let targetUUID = target.container.folderName

        func runNonMultitaskFallback() async -> (Int, String, [String: Any]) {
            do {
                try await target.appModel.runApp(
                    multitask: false,
                    containerFolderName: targetUUID
                )
                return (200, "OK", [
                    "ok": true,
                    "slot": target.index,
                    "label": target.formattedIndex,
                    "uuid": targetUUID,
                    "name": target.displayName,
                    "multitask": false,
                    "fallback": true
                ])
            } catch {
                return (500, "Internal Server Error", [
                    "ok": false,
                    "error": error.localizedDescription,
                    "multitask": false
                ])
            }
        }

        do {
            try await target.appModel.runApp(
                multitask: useMultitask,
                containerFolderName: targetUUID
            )

            if useMultitask {
                // Wait briefly for DecoratedAppSceneViewController + LiveProcess spawn/init
                var exitReason: String? = nil
                var alive = false
                for _ in 0..<18 {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    let state = await MainActor.run { () -> (Bool, Bool, String?) in
                        let om = HuntXOverlayManager.shared
                        return (om.hasRegisteredWindow(for: targetUUID), om.isGuestAlive(for: targetUUID), om.guestExitReason(for: targetUUID))
                    }
                    exitReason = state.2
                    alive = state.1
                    if exitReason != nil { break }
                    if state.0 && alive { break }
                }
                if let exitReason {
                    if fallbackNonMultitask {
                        return await runNonMultitaskFallback()
                    }
                    return (500, "Internal Server Error", [
                        "ok": false,
                        "error": "guest_exited",
                        "exit_reason": exitReason,
                        "is_running": false,
                        "slot": target.index,
                        "label": target.formattedIndex,
                        "uuid": targetUUID,
                        "name": target.displayName
                    ])
                }
                return (200, "OK", [
                    "ok": true,
                    "slot": target.index,
                    "label": target.formattedIndex,
                    "uuid": targetUUID,
                    "name": target.displayName,
                    "multitask": true,
                    "is_running": alive
                ])
            }

            return (200, "OK", [
                "ok": true,
                "slot": target.index,
                "label": target.formattedIndex,
                "uuid": targetUUID,
                "name": target.displayName,
                "multitask": false
            ])
        } catch {
            if useMultitask && fallbackNonMultitask {
                return await runNonMultitaskFallback()
            }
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
               HuntXOverlayManager.shared.hasOpenWindow {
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

    private func getSlotEnv(slotIndex: Int?, uuid: String?) async -> (Int, String, [String: Any]) {
        guard let target = await resolveTargetSlot(slotIndex: slotIndex, uuid: uuid) else {
            return (404, "Not Found", ["ok": false, "error": "slot_not_found"])
        }
        let envDict: [String: Any] = await MainActor.run {
            let profile = target.container.ensureEnvProfile(appIdentifier: target.appModel.bundleIdentifier)
            return profile.toJSONDict()
        }
        return (200, "OK", [
            "ok": true,
            "uuid": target.container.folderName,
            "label": target.formattedIndex,
            "env": envDict
        ])
    }

    private func updateSlotEnv(slotIndex: Int?, uuid: String?, json: [String: Any]) async -> (Int, String, [String: Any]) {
        guard let target = await resolveTargetSlot(slotIndex: slotIndex, uuid: uuid) else {
            return (404, "Not Found", ["ok": false, "error": "slot_not_found"])
        }

        if let rawTZ = json["timezone"] as? String {
            let tz = rawTZ.trimmingCharacters(in: .whitespacesAndNewlines)
            if !tz.isEmpty && TimeZone(identifier: tz) == nil {
                return (400, "Bad Request", ["ok": false, "error": "invalid_timezone", "timezone": tz])
            }
        }
        if let rawRoute = json["audio_route"] as? String {
            let route = rawRoute.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !LCContainerEnvProfile.validAudioRoutes.contains(route) {
                return (400, "Bad Request", ["ok": false, "error": "invalid_audio_route", "audio_route": route])
            }
        }
        if let rawNet = json["network_type"] as? String {
            let net = rawNet.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !LCContainerEnvProfile.validNetworkTypes.contains(net) {
                return (400, "Bad Request", ["ok": false, "error": "invalid_network_type", "network_type": net])
            }
        }

        let regenerate = (json["regenerate"] as? NSNumber)?.boolValue ?? false
        let preserveLocale = (json["preserve_locale"] as? NSNumber)?.boolValue ?? true

        let envDict: [String: Any] = await MainActor.run {
            var profile: LCContainerEnvProfile
            if regenerate {
                profile = target.container.regenerateEnvProfile(
                    appIdentifier: target.appModel.bundleIdentifier,
                    preserveLocaleOverrides: preserveLocale
                )
            } else {
                profile = target.container.ensureEnvProfile(appIdentifier: target.appModel.bundleIdentifier)
            }

            if let rawTZ = json["timezone"] as? String {
                profile.timezone = rawTZ.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let rawLocale = json["locale"] as? String {
                profile.locale = rawLocale.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let rawLang = json["language"] as? String {
                profile.language = rawLang.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let rawRegion = json["region"] as? String {
                profile.region = rawRegion.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            }
            if let isoPB = (json["isolate_pasteboard"] as? NSNumber)?.boolValue {
                profile.isolatePasteboard = isoPB
            }
            if let mNoise = (json["motion_noise"] as? NSNumber)?.boolValue {
                profile.motionNoise = mNoise
            }
            if let rawRoute = json["audio_route"] as? String {
                profile.audioRoute = rawRoute.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            if let rawNet = json["network_type"] as? String {
                profile.networkType = rawNet.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            if let mask = (json["mask_lc"] as? NSNumber)?.boolValue {
                profile.maskLC = mask
            }

            target.container.envProfile = profile
            target.container.makeLCContainerInfoPlist(
                appIdentifier: target.appModel.bundleIdentifier,
                keychainGroupId: target.container.keychainGroupId
            )
            DataManager.shared.model.objectWillChange.send()
            HuntXStore.shared.bumpRevision()
            return profile.toJSONDict()
        }

        return (200, "OK", [
            "ok": true,
            "uuid": target.container.folderName,
            "label": target.formattedIndex,
            "env": envDict
        ])
    }

    private func regenerateSlotEnv(slotIndex: Int?, uuid: String?, preserveLocale: Bool) async -> (Int, String, [String: Any]) {
        guard let target = await resolveTargetSlot(slotIndex: slotIndex, uuid: uuid) else {
            return (404, "Not Found", ["ok": false, "error": "slot_not_found"])
        }
        let envDict: [String: Any] = await MainActor.run {
            let profile = target.container.regenerateEnvProfile(
                appIdentifier: target.appModel.bundleIdentifier,
                preserveLocaleOverrides: preserveLocale
            )
            DataManager.shared.model.objectWillChange.send()
            HuntXStore.shared.bumpRevision()
            return profile.toJSONDict()
        }
        return (200, "OK", [
            "ok": true,
            "uuid": target.container.folderName,
            "label": target.formattedIndex,
            "env": envDict
        ])
    }

    private func deleteSlot(slotIndex: Int?, uuid: String?, forceClose: Bool) async -> (Int, String, [String: Any]) {
        guard (uuid != nil && !uuid!.isEmpty) || slotIndex != nil else {
            return (400, "Bad Request", ["ok": false, "error": "missing_uuid_or_slot"])
        }
        guard let target = await resolveTargetSlot(slotIndex: slotIndex, uuid: uuid) else {
            return (404, "Not Found", ["ok": false, "error": "slot_not_found"])
        }

        let targetUUID = target.container.folderName
        let isRunningTarget = await MainActor.run { () -> Bool in
            HuntXOverlayManager.shared.currentActiveDataUUID == targetUUID &&
            HuntXOverlayManager.shared.hasOpenWindow
        }

        if isRunningTarget {
            if forceClose {
                await MainActor.run {
                    HuntXOverlayManager.shared.closeCurrentWindow(andLaunchNext: false)
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            } else {
                return (409, "Conflict", [
                    "ok": false,
                    "error": "slot_is_active",
                    "uuid": targetUUID
                ])
            }
        }

        if let usingLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: targetUUID) {
            return (409, "Conflict", [
                "ok": false,
                "error": "container_in_use",
                "using_lc": usingLC,
                "uuid": targetUUID
            ])
        }

        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: target.container.containerURL.path) {
                try fm.removeItem(at: target.container.containerURL)
            }
            LCUtils.removeAppKeychain(dataUUID: targetUUID)
            let remaining = await MainActor.run { () -> Int in
                let sharedModel = DataManager.shared.model
                let store = HuntXStore.shared
                target.appModel.uiContainers.removeAll { $0.folderName == targetUUID }
                if target.appModel.uiSelectedContainer?.folderName == targetUUID {
                    target.appModel.uiSelectedContainer = target.appModel.uiContainers.first
                }
                if target.appModel.uiDefaultDataFolder == targetUUID {
                    let nextDefault = target.appModel.uiContainers.first?.folderName
                    target.appModel.uiDefaultDataFolder = nextDefault
                    target.appModel.appInfo.dataUUID = nextDefault
                }
                target.appModel.appInfo.containers = target.appModel.uiContainers
                sharedModel.appDataFolderNames.removeAll { $0 == targetUUID }
                store.removeMetadata(for: targetUUID)
                sharedModel.objectWillChange.send()
                store.bumpRevision()
                return store.buildSlots(from: sharedModel.apps).count
            }
            return (200, "OK", [
                "ok": true,
                "uuid": targetUUID,
                "label": target.formattedIndex,
                "slots_count": remaining
            ])
        } catch {
            return (500, "Internal Server Error", [
                "ok": false,
                "error": error.localizedDescription
            ])
        }
    }

    private func savePhotoToLibrary(image: UIImage) async -> (Int, String, [String: Any]) {
        var auth = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if auth == .notDetermined {
            auth = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        }
        guard auth == .authorized || auth == .limited else {
            return (403, "Forbidden", ["ok": false, "error": "photos_permission_denied", "auth_status": auth.rawValue])
        }
        var createdId = ""
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                PHPhotoLibrary.shared().performChanges({
                    let req = PHAssetChangeRequest.creationRequestForAsset(from: image)
                    createdId = req.placeholderForCreatedAsset?.localIdentifier ?? ""
                }, completionHandler: { success, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if success {
                        continuation.resume(returning: ())
                    } else {
                        continuation.resume(throwing: NSError(domain: "HuntXPhotos", code: -1, userInfo: [NSLocalizedDescriptionKey: "save_failed"]))
                    }
                })
            }
            return (200, "OK", [
                "ok": true,
                "local_id": createdId,
                "localIdentifier": createdId,
                "kind": "image",
                "width": Int(image.size.width * image.scale),
                "height": Int(image.size.height * image.scale)
            ])
        } catch {
            return (500, "Internal Server Error", ["ok": false, "error": error.localizedDescription])
        }
    }

    // MARK: - Video upload (streamed to temp file)

    private static func videoFileExtension(queryItems: [String: String], contentType: String) -> String {
        let allowed: Set<String> = ["mp4", "mov", "m4v"]
        if let raw = queryItems["ext"]?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". ")),
           allowed.contains(raw) {
            return raw
        }
        if let name = queryItems["filename"] ?? queryItems["name"] {
            let ext = (name as NSString).pathExtension.lowercased()
            if allowed.contains(ext) {
                return ext
            }
        }
        if contentType.contains("quicktime") {
            return "mov"
        }
        return "mp4"
    }

    /// Writes `chunk` to the temp file, then keeps receiving until `expected` bytes arrived.
    private func receiveVideoBody(
        connection: NWConnection,
        handle: FileHandle,
        tempURL: URL,
        expected: Int,
        received: Int,
        chunk: Data,
        isComplete: Bool
    ) {
        var receivedNow = received
        if !chunk.isEmpty {
            let remaining = expected - received
            let toWrite = chunk.count > remaining ? chunk.subdata(in: 0..<max(0, remaining)) : chunk
            do {
                try handle.write(contentsOf: toWrite)
            } catch {
                try? handle.close()
                try? FileManager.default.removeItem(at: tempURL)
                self.sendJSON(connection: connection, status: 500, reason: "Internal Server Error", body: ["ok": false, "error": "temp_file_write_failed"])
                return
            }
            receivedNow += toWrite.count
        }

        if receivedNow >= expected {
            try? handle.close()
            Task {
                let (status, reason, payload) = await self.saveVideoToLibrary(fileURL: tempURL)
                self.sendJSON(connection: connection, status: status, reason: reason, body: payload)
            }
            return
        }

        if isComplete {
            try? handle.close()
            try? FileManager.default.removeItem(at: tempURL)
            self.sendJSON(connection: connection, status: 400, reason: "Bad Request", body: ["ok": false, "error": "incomplete_body", "received": receivedNow, "expected": expected])
            return
        }

        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self else {
                try? handle.close()
                try? FileManager.default.removeItem(at: tempURL)
                connection.cancel()
                return
            }
            if let error {
                NSLog("[HuntXBridge] Video receive error: \(error.localizedDescription)")
                try? handle.close()
                try? FileManager.default.removeItem(at: tempURL)
                connection.cancel()
                return
            }
            self.receiveVideoBody(
                connection: connection,
                handle: handle,
                tempURL: tempURL,
                expected: expected,
                received: receivedNow,
                chunk: data ?? Data(),
                isComplete: complete
            )
        }
    }

    private func requestPhotoAddAuthorization() async -> PHAuthorizationStatus {
        var auth = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if auth == .notDetermined {
            auth = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        }
        return auth
    }

    private func saveVideoToLibrary(fileURL: URL) async -> (Int, String, [String: Any]) {
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let auth = await requestPhotoAddAuthorization()
        guard auth == .authorized || auth == .limited else {
            return (403, "Forbidden", ["ok": false, "error": "photos_permission_denied", "auth_status": auth.rawValue])
        }
        let size = ((try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.size] as? NSNumber)?.intValue ?? 0
        guard size > 0 else {
            return (400, "Bad Request", ["ok": false, "error": "empty_video"])
        }
        let idBox = HuntXCreatedAssetBox()
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                PHPhotoLibrary.shared().performChanges({
                    if let req = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL) {
                        idBox.value = req.placeholderForCreatedAsset?.localIdentifier ?? ""
                    } else {
                        idBox.unsupported = true
                    }
                }, completionHandler: { success, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if success {
                        continuation.resume(returning: ())
                    } else {
                        continuation.resume(throwing: NSError(domain: "HuntXPhotos", code: -1, userInfo: [NSLocalizedDescriptionKey: "save_failed"]))
                    }
                })
            }
            if idBox.unsupported || idBox.value.isEmpty {
                return (400, "Bad Request", ["ok": false, "error": "invalid_video_data"])
            }
            return (200, "OK", [
                "ok": true,
                "local_id": idBox.value,
                "localIdentifier": idBox.value,
                "kind": "video",
                "bytes": size
            ])
        } catch {
            return (500, "Internal Server Error", ["ok": false, "error": error.localizedDescription])
        }
    }
}

/// Holder for the created asset id written inside the Photos change block.
private final class HuntXCreatedAssetBox {
    var value: String = ""
    var unsupported: Bool = false
}
