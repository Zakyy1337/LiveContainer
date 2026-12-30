//
//  HuntXOverlayManager.swift
//  LiveContainerSwiftUI
//

import Foundation
import UIKit

@objc public class HuntXOverlayManager: NSObject {
    @objc public static let shared = HuntXOverlayManager()

    private var closeHandlers: [String: () -> Void] = [:]
    private var scaleGetters: [String: () -> CGFloat] = [:]
    private var scaleSetters: [String: (CGFloat) -> Void] = [:]
    private var aliveCheckers: [String: () -> Bool] = [:]
    private var exitedReasons: [String: String] = [:]
    @objc public var isActive: Bool { !closeHandlers.isEmpty || activeDataUUID != nil }
    @objc public var currentActiveDataUUID: String? { activeDataUUID }
    var hasOpenWindow: Bool { !closeHandlers.isEmpty }
    var isWindowRunning: Bool {
        for uuid in closeHandlers.keys {
            if isGuestAlive(for: uuid) { return true }
        }
        return false
    }
    private var activeDataUUID: String?
    private var activeSlotBadge: String = "#01"
    private var activeSlotName: String = ""
    private var activeContainerURL: URL?
    private var onTriggerNextSlot: (() -> Void)?
    private var pendingNextLaunch: Bool = false

    private var pillView: UIView?
    private var badgeLabel: UILabel?
    private var hasCustomDragPosition: Bool = false

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePillPositionChanged),
            name: .huntXPillPositionDidChange,
            object: nil
        )
    }

    func prepareLaunch(slot: HuntXSlotItem, onNext: @escaping () -> Void) {
        activeDataUUID = slot.container.folderName
        activeSlotBadge = slot.formattedIndex
        activeSlotName = slot.displayName
        activeContainerURL = slot.container.containerURL
        onTriggerNextSlot = onNext
        pendingNextLaunch = false
        exitedReasons.removeValue(forKey: slot.container.folderName)
        launchErrors.removeValue(forKey: slot.container.folderName)
        if lastLaunchErrorUUID == nil || lastLaunchErrorUUID == slot.container.folderName {
            lastLaunchError = nil
            lastLaunchErrorUUID = nil
        }
        let savedUUID = UserDefaults.standard.string(forKey: "HXLastLaunchErrorUUID")
        if savedUUID == nil || savedUUID == slot.container.folderName {
            UserDefaults.standard.removeObject(forKey: "HXLastLaunchError")
            UserDefaults.standard.removeObject(forKey: "HXLastLaunchErrorUUID")
        }
    }

    @objc public func registerWindow(dataUUID: String, closeHandler: @escaping () -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.closeHandlers[dataUUID] = closeHandler
            self.exitedReasons.removeValue(forKey: dataUUID)
            self.activeDataUUID = dataUUID

            if self.activeContainerURL == nil || self.activeSlotName.isEmpty {
                self.resolveSlotInfo(for: dataUUID)
            }

            self.showOverlayPill()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.bringOverlayToFrontIfNeeded()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.bringOverlayToFrontIfNeeded()
            }
        }
    }

    private func bringOverlayToFrontIfNeeded() {
        guard !closeHandlers.isEmpty, let window = activeKeyWindow() else { return }
        if let pill = pillView {
            if pill.superview !== window {
                pill.removeFromSuperview()
                window.addSubview(pill)
            }
            pill.layer.zPosition = 999999
            window.bringSubviewToFront(pill)
            pill.isHidden = false
        } else {
            showOverlayPill()
        }
    }

    @objc public func registerScaleHandlers(
        dataUUID: String,
        getter: @escaping () -> CGFloat,
        setter: @escaping (CGFloat) -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scaleGetters[dataUUID] = getter
            self.scaleSetters[dataUUID] = setter
        }
    }

    @objc public func registerAliveChecker(dataUUID: String, checker: @escaping () -> Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.aliveCheckers[dataUUID] = checker
        }
    }

    // HuntX 3.8.20: launch errors survive window removal / re-registration so /status keeps guest_exit_reason.
    private var launchErrors: [String: String] = [:]
    private var lastLaunchError: String?
    private var lastLaunchErrorUUID: String?

    /// Default true: guest launch errors are logged and reported to the bridge instead of showing an alert.
    @objc public static func suppressLaunchErrorAlert() -> Bool {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "HXSuppressLaunchErrorAlert") != nil else { return true }
        return defaults.bool(forKey: "HXSuppressLaunchErrorAlert")
    }

    static func formatLaunchError(_ message: String) -> String {
        let collapsed = message
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = collapsed.lowercased()
        let kind: String
        if lower.contains("dlopen") || lower.contains("library not loaded") || lower.contains("vm_allocate") {
            kind = "dlopen"
        } else if lower.contains("liveprocess") || lower.contains("child process") {
            kind = "liveprocess"
        } else {
            kind = "guest"
        }
        let short = collapsed.count > 180 ? String(collapsed.prefix(180)) + "…" : collapsed
        return "launch_error:\(kind): \(short)"
    }

    private func onMain(_ block: () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.sync(execute: block)
        }
    }

    /// Stores a guest launch error (full text goes to the log, compact code to the bridge status).
    @objc public func recordLaunchError(dataUUID: String?, message: String) {
        onMain { [self] in
            let code = Self.formatLaunchError(message)
            NSLog("[HuntX] guest launch error uuid=%@: %@", dataUUID ?? "-", message)
            if let dataUUID, !dataUUID.isEmpty {
                self.launchErrors[dataUUID] = code
            }
            self.lastLaunchError = code
            self.lastLaunchErrorUUID = (dataUUID?.isEmpty == false) ? dataUUID : nil
            UserDefaults.standard.set(code, forKey: "HXLastLaunchError")
            if let dataUUID, !dataUUID.isEmpty {
                UserDefaults.standard.set(dataUUID, forKey: "HXLastLaunchErrorUUID")
            } else {
                UserDefaults.standard.removeObject(forKey: "HXLastLaunchErrorUUID")
            }
        }
    }

    /// Called when a new guest launch starts, so a previous launch error is not reported again.
    @objc public func clearLaunchError(dataUUID: String?) {
        onMain { [self] in
            if let dataUUID, !dataUUID.isEmpty {
                self.launchErrors.removeValue(forKey: dataUUID)
                if self.lastLaunchErrorUUID == nil || self.lastLaunchErrorUUID == dataUUID {
                    self.lastLaunchError = nil
                    self.lastLaunchErrorUUID = nil
                }
            } else {
                self.launchErrors.removeAll()
                self.lastLaunchError = nil
                self.lastLaunchErrorUUID = nil
            }
            let savedUUID = UserDefaults.standard.string(forKey: "HXLastLaunchErrorUUID")
            if dataUUID == nil || dataUUID?.isEmpty == true || savedUUID == nil || savedUUID == dataUUID {
                UserDefaults.standard.removeObject(forKey: "HXLastLaunchError")
                UserDefaults.standard.removeObject(forKey: "HXLastLaunchErrorUUID")
            }
        }
    }

    @objc public func markGuestExited(dataUUID: String, reason: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.exitedReasons[dataUUID] = reason.isEmpty ? "app_terminated" : reason
        }
    }

    func isGuestAlive(for uuid: String) -> Bool {
        guard closeHandlers[uuid] != nil else { return false }
        if exitedReasons[uuid] != nil { return false }
        if let checker = aliveCheckers[uuid] {
            return checker()
        }
        return true
    }

    func hasRegisteredWindow(for uuid: String) -> Bool {
        return closeHandlers[uuid] != nil
    }

    func guestExitReason(for uuid: String) -> String? {
        // A recorded launch error is more specific than the raw/generic exit reason.
        if let launch = launchErrors[uuid] {
            return launch
        }
        if let reason = exitedReasons[uuid] {
            if reason == "app_terminated", let launch = launchError(for: uuid) {
                return launch
            }
            return reason
        }
        return launchError(for: uuid)
    }

    private func launchError(for uuid: String) -> String? {
        if let reason = launchErrors[uuid] {
            return reason
        }
        if let lastLaunchError, lastLaunchErrorUUID == nil || lastLaunchErrorUUID == uuid {
            return lastLaunchError
        }
        if let saved = UserDefaults.standard.string(forKey: "HXLastLaunchError") {
            let savedUUID = UserDefaults.standard.string(forKey: "HXLastLaunchErrorUUID")
            if savedUUID == nil || savedUUID == uuid {
                return saved
            }
        }
        return nil
    }

    func currentScaleRatio() -> CGFloat {
        if let uuid = activeDataUUID, let getter = scaleGetters[uuid] {
            return getter()
        }
        if let firstGetter = scaleGetters.values.first {
            return firstGetter()
        }
        return 1.0
    }

    @discardableResult
    func setScaleRatio(_ ratio: CGFloat) -> CGFloat {
        let clamped = max(0.5, min(2.0, ratio))
        if let uuid = activeDataUUID, let setter = scaleSetters[uuid] {
            setter(clamped)
            return clamped
        }
        if let firstSetter = scaleSetters.values.first {
            firstSetter(clamped)
            return clamped
        }
        return currentScaleRatio()
    }

    func closeCurrentWindow(andLaunchNext: Bool = false) {
        closeActiveWindow(andLaunchNext: andLaunchNext)
    }

    func dismissKeyboard() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                window.endEditing(true)
            }
        }
    }

    @objc public func handleWindowDidExit(dataUUID: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.closeHandlers.removeValue(forKey: dataUUID)
            self.scaleGetters.removeValue(forKey: dataUUID)
            self.scaleSetters.removeValue(forKey: dataUUID)
            self.aliveCheckers.removeValue(forKey: dataUUID)
            self.exitedReasons.removeValue(forKey: dataUUID)

            // Auto-clean cache for the exited container if enabled
            let urlToClean = self.resolveContainerURL(for: dataUUID)
            if HuntXStore.shared.autoCleanCache, let urlToClean {
                DispatchQueue.global(qos: .utility).async {
                    HuntXCacheCleaner.cleanCache(forContainerURL: urlToClean)
                }
            }

            HuntXStore.shared.markSlotCompleted(dataUUID)

            if self.activeDataUUID == dataUUID {
                self.activeDataUUID = self.closeHandlers.keys.first
            }

            if self.closeHandlers.isEmpty {
                self.hideOverlayPill()
            } else if let remaining = self.activeDataUUID {
                self.resolveSlotInfo(for: remaining)
                self.updateBadgeText()
            }

            if self.pendingNextLaunch {
                self.pendingNextLaunch = false
                let nextAction = self.onTriggerNextSlot
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    nextAction?()
                }
            }
        }
    }

    private func resolveSlotInfo(for dataUUID: String) {
        let slots = HuntXStore.shared.buildSlots(from: DataManager.shared.model.apps)
        if let match = slots.first(where: { $0.container.folderName == dataUUID }) {
            activeSlotBadge = match.formattedIndex
            activeSlotName = match.displayName
            activeContainerURL = match.container.containerURL
        } else {
            activeSlotBadge = "HX"
            activeSlotName = dataUUID
            activeContainerURL = resolveContainerURL(for: dataUUID)
        }
    }

    private func resolveContainerURL(for dataUUID: String) -> URL? {
        if activeDataUUID == dataUUID, let url = activeContainerURL {
            return url
        }
        let localURL = LCPath.dataPath.appendingPathComponent(dataUUID)
        if FileManager.default.fileExists(atPath: localURL.path) {
            return localURL
        }
        let groupURL = LCPath.lcGroupDataPath.appendingPathComponent(dataUUID)
        if FileManager.default.fileExists(atPath: groupURL.path) {
            return groupURL
        }
        return nil
    }

    private func activeKeyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes where scene.activationState == .foregroundActive {
            if let key = scene.windows.first(where: { $0.isKeyWindow }) {
                return key
            }
        }
        return scenes.first?.windows.first
    }

    private func showOverlayPill() {
        guard let window = activeKeyWindow() else { return }

        if let existing = pillView {
            if existing.superview !== window {
                existing.removeFromSuperview()
                window.addSubview(existing)
            }
            window.bringSubviewToFront(existing)
            existing.isHidden = false
            updateBadgeText()
            if !hasCustomDragPosition {
                positionPill(existing, in: window)
            }
            return
        }

        let container = UIView()
        container.backgroundColor = UIColor(red: 0.06, green: 0.09, blue: 0.16, alpha: 0.90)
        container.layer.cornerRadius = 16
        container.layer.borderWidth = 1
        container.layer.borderColor = UIColor.white.withAlphaComponent(0.18).cgColor
        container.layer.shadowColor = UIColor.black.cgColor
        container.layer.shadowOpacity = 0.35
        container.layer.shadowRadius = 8
        container.layer.shadowOffset = CGSize(width: 0, height: 3)
        container.accessibilityIdentifier = "huntx_floating_pill"
        container.layer.zPosition = 999999

        let stack = UIStackView()
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 3),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -3)
        ])

        let badge = UILabel()
        badge.text = activeSlotBadge
        badge.font = UIFont.monospacedSystemFont(ofSize: 11, weight: .bold)
        badge.textColor = UIColor(red: 0.38, green: 0.93, blue: 0.65, alpha: 1.0)
        badge.setContentHuggingPriority(.required, for: .horizontal)
        self.badgeLabel = badge
        stack.addArrangedSubview(badge)

        let sep1 = makeSeparator()
        stack.addArrangedSubview(sep1)

        let backBtn = makePillButton(
            title: "↩ Слоты",
            bgColor: UIColor.white.withAlphaComponent(0.12),
            textColor: .white,
            accessibilityId: "btn_overlay_back",
            action: #selector(didTapBack)
        )
        stack.addArrangedSubview(backBtn)

        let nextBtn = makePillButton(
            title: "▶ След.",
            bgColor: UIColor(red: 0.14, green: 0.56, blue: 0.98, alpha: 0.95),
            textColor: .white,
            accessibilityId: "btn_overlay_next",
            action: #selector(didTapNext)
        )
        stack.addArrangedSubview(nextBtn)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        container.addGestureRecognizer(pan)

        window.addSubview(container)
        let fitted = container.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        container.frame = CGRect(origin: .zero, size: CGSize(width: max(fitted.width, 152), height: 32))
        hasCustomDragPosition = false
        positionPill(container, in: window)
        window.bringSubviewToFront(container)

        self.pillView = container
    }

    private func makeSeparator() -> UIView {
        let v = UIView()
        v.backgroundColor = UIColor.white.withAlphaComponent(0.2)
        v.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            v.widthAnchor.constraint(equalToConstant: 1),
            v.heightAnchor.constraint(equalToConstant: 16)
        ])
        return v
    }

    private func makePillButton(
        title: String,
        bgColor: UIColor,
        textColor: UIColor,
        accessibilityId: String,
        action: Selector
    ) -> UIButton {
        let btn = UIButton(type: .system)
        btn.setTitle(title, for: .normal)
        btn.setTitleColor(textColor, for: .normal)
        btn.titleLabel?.font = UIFont.systemFont(ofSize: 11, weight: .semibold)
        btn.backgroundColor = bgColor
        btn.layer.cornerRadius = 11
        btn.contentEdgeInsets = UIEdgeInsets(top: 4, left: 7, bottom: 4, right: 7)
        btn.accessibilityIdentifier = accessibilityId
        btn.addTarget(self, action: action, for: .touchUpInside)
        return btn
    }

    private func updateBadgeText() {
        badgeLabel?.text = activeSlotBadge
        if let pill = pillView, let window = pill.superview {
            let fitted = pill.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
            let newWidth = max(fitted.width, 152)
            if abs(pill.frame.width - newWidth) > 2 {
                pill.frame.size.width = newWidth
                if !hasCustomDragPosition {
                    positionPill(pill, in: window)
                }
            }
        }
    }

    private func positionPill(_ pill: UIView, in container: UIView) {
        let safe = container.safeAreaInsets
        let width = pill.frame.width
        let height = pill.frame.height
        let bounds = container.bounds
        let topOffset = safe.top + 6

        switch HuntXStore.shared.pillPosition {
        case .topLeft:
            pill.frame.origin = CGPoint(x: 8, y: topOffset)
        case .topRight:
            pill.frame.origin = CGPoint(x: max(12, bounds.width - width - 12), y: topOffset)
        case .sideLeft:
            pill.frame.origin = CGPoint(x: 10, y: max(topOffset, bounds.height * 0.40 - height / 2))
        }
    }

    @objc private func handlePillPositionChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let pill = self.pillView, let window = pill.superview else { return }
            self.hasCustomDragPosition = false
            UIView.animate(withDuration: 0.2) {
                self.positionPill(pill, in: window)
            }
        }
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard let pill = gesture.view, let superview = pill.superview else { return }
        let translation = gesture.translation(in: superview)
        gesture.setTranslation(.zero, in: superview)

        let safe = superview.safeAreaInsets
        let minX: CGFloat = 8
        let maxX = max(minX, superview.bounds.width - pill.frame.width - 8)
        let minY = safe.top + 4
        let maxY = max(minY, superview.bounds.height - safe.bottom - pill.frame.height - 8)

        let newX = min(max(pill.frame.origin.x + translation.x, minX), maxX)
        let newY = min(max(pill.frame.origin.y + translation.y, minY), maxY)
        pill.frame.origin = CGPoint(x: newX, y: newY)
        hasCustomDragPosition = true
    }

    private func hideOverlayPill() {
        pillView?.removeFromSuperview()
        pillView = nil
        badgeLabel = nil
        hasCustomDragPosition = false
    }

    @objc private func didTapBack() {
        closeActiveWindow(andLaunchNext: false)
    }

    @objc private func didTapNext() {
        closeActiveWindow(andLaunchNext: true)
    }

    private func closeActiveWindow(andLaunchNext: Bool) {
        pendingNextLaunch = andLaunchNext
        if let uuid = activeDataUUID, let handler = closeHandlers[uuid] {
            handler()
            return
        }
        if let firstHandler = closeHandlers.values.first {
            firstHandler()
            return
        }
        // Fallback if window already exited
        hideOverlayPill()
        if andLaunchNext {
            pendingNextLaunch = false
            onTriggerNextSlot?()
        }
    }
}
