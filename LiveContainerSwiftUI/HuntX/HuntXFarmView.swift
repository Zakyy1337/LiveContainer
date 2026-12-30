//
//  HuntXFarmView.swift
//  LiveContainerSwiftUI
//

import SwiftUI

struct HuntXFarmView: View {
    @Binding var showNativeLC: Bool
    @EnvironmentObject var sharedModel: SharedModel
    @ObservedObject private var store = HuntXStore.shared

    @State private var showBatchCreate = false
    @State private var selectedSlotForDetail: HuntXSlotItem? = nil
    @State private var isLaunching = false
    @State private var errorShow = false
    @State private var errorMessage = ""

    private var installedApps: [LCAppModel] {
        sharedModel.apps.filter { !($0.appInfo is BuiltInSideStoreAppInfo) }
    }

    private var slots: [HuntXSlotItem] {
        store.buildSlots(from: sharedModel.apps)
    }

    private var nextSlot: HuntXSlotItem? {
        store.nextSlot(in: slots)
    }

    private var activeSlot: HuntXSlotItem? {
        guard let active = store.activeFolderName else { return nil }
        return slots.first(where: { $0.container.folderName == active })
    }

    private var completedCount: Int {
        slots.filter { store.completedFolderNames.contains($0.container.folderName) }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            clickerControlCard
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 8)

            if installedApps.count > 1 {
                appFilterStrip
                    .padding(.bottom, 8)
            }

            Divider()

            if slots.isEmpty {
                emptyStateView
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3),
                        spacing: 8
                    ) {
                        ForEach(slots) { slot in
                            slotTile(slot)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
            }
        }
        .background(Color(UIColor.systemGroupedBackground).ignoresSafeArea())
        .sheet(isPresented: $showBatchCreate) {
            HuntXBatchCreateView(onRequestNativeLC: {
                showBatchCreate = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    showNativeLC = true
                }
            })
            .environmentObject(sharedModel)
        }
        .sheet(item: $selectedSlotForDetail) { slot in
            HuntXSlotDetailSheet(slot: slot)
                .environmentObject(sharedModel)
        }
        .alert("Ошибка запуска", isPresented: $errorShow) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage)
        }
    }

    // MARK: - Header
    private var headerBar: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Слоты (\(slots.count))")
                    .font(.system(size: 20, weight: .bold))
                Text("HuntX Container")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
            }

            Spacer()

            Button {
                showNativeLC = true
            } label: {
                Text("LC ↗")
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .background(Color(UIColor.secondarySystemFill))
                    .foregroundColor(.primary)
                    .cornerRadius(9)
            }
            .accessibilityIdentifier("btn_open_native_lc")

            Button {
                showBatchCreate = true
            } label: {
                Text("+ Копии")
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .background(Color.accentColor)
                    .foregroundColor(.white)
                    .cornerRadius(9)
            }
            .accessibilityIdentifier("btn_open_batch_create")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(UIColor.secondarySystemGroupedBackground))
    }

    // MARK: - Pinned Top Clicker Control Card
    private var clickerControlCard: some View {
        VStack(spacing: 10) {
            HStack {
                HStack(spacing: 6) {
                    Circle()
                        .fill(activeSlot != nil ? Color.green : Color.gray.opacity(0.5))
                        .frame(width: 8, height: 8)
                    if let active = activeSlot {
                        Text("\(active.formattedIndex) · \(active.displayName)")
                            .font(.system(size: 14, weight: .semibold, design: .monospaced))
                            .lineLimit(1)
                    } else {
                        Text("Активный: Нет")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(.secondary)
                    }
                }

                Spacer()

                Text("Цикл: \(completedCount)/\(slots.count)")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color(UIColor.tertiarySystemFill))
                    .cornerRadius(6)
            }

            HStack(spacing: 8) {
                Button {
                    launchNextSlot()
                } label: {
                    HStack(spacing: 6) {
                        if isLaunching {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                .scaleEffect(0.85)
                        } else {
                            Image(systemName: "play.fill")
                                .font(.system(size: 13, weight: .bold))
                        }
                        if let next = nextSlot {
                            Text("СЛЕДУЮЩИЙ (\(next.formattedIndex))")
                                .font(.system(size: 15, weight: .bold))
                        } else {
                            Text("СЛЕДУЮЩИЙ")
                                .font(.system(size: 15, weight: .bold))
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(slots.isEmpty || isLaunching ? Color.gray.opacity(0.4) : Color.accentColor)
                    .foregroundColor(.white)
                    .cornerRadius(11)
                }
                .disabled(slots.isEmpty || isLaunching)
                .accessibilityIdentifier("btn_next_slot")

                Button {
                    store.resetCycle()
                } label: {
                    Text("Сброс")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 78, height: 46)
                        .background(Color(UIColor.secondarySystemFill))
                        .foregroundColor(.primary)
                        .cornerRadius(11)
                }
                .accessibilityIdentifier("btn_reset_cycle")
            }
        }
        .padding(12)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(14)
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.primary.opacity(0.06), lineWidth: 1)
        )
    }

    // MARK: - Optional App Filter Strip
    private var appFilterStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                filterChip(title: "Все", tag: nil)
                ForEach(installedApps, id: \.appInfo.relativeBundlePath) { app in
                    filterChip(title: app.displayName, tag: app.appInfo.relativeBundlePath)
                }
            }
            .padding(.horizontal, 14)
        }
    }

    private func filterChip(title: String, tag: String?) -> some View {
        let selected = store.selectedAppFilter == tag
        return Button {
            store.selectedAppFilter = tag
        } label: {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(selected ? Color.accentColor : Color(UIColor.secondarySystemGroupedBackground))
                .foregroundColor(selected ? .white : .primary)
                .cornerRadius(8)
        }
    }

    // MARK: - Compact 3-Column Slot Tile (96pt)
    private func slotTile(_ slot: HuntXSlotItem) -> some View {
        let isActive = store.activeFolderName == slot.container.folderName
        let isDone = store.completedFolderNames.contains(slot.container.folderName)
        let handle = store.handle(for: slot.container.folderName)

        let badgeText: String
        let badgeColor: Color
        if isActive {
            badgeText = "АКТИВЕН"
            badgeColor = .green
        } else if isDone {
            badgeText = "ПРОЙДЕН"
            badgeColor = .blue
        } else {
            badgeText = "СТАРТ"
            badgeColor = .accentColor
        }

        let borderColor: Color
        if isActive {
            borderColor = Color.green.opacity(0.75)
        } else if isDone {
            borderColor = Color.blue.opacity(0.35)
        } else {
            borderColor = Color.primary.opacity(0.08)
        }

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(slot.formattedIndex)
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundColor(isActive ? .green : (isDone ? .blue : .secondary))
                    .lineLimit(1)

                Spacer(minLength: 2)

                Button {
                    selectedSlotForDetail = slot
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 24, height: 22)
                        .background(Color(UIColor.secondarySystemFill))
                        .foregroundColor(.primary)
                        .cornerRadius(6)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(String(format: "btn_slot_menu_%02d", slot.index))
            }

            Button {
                launchSlot(slot)
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(slot.displayName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if !handle.isEmpty {
                        Text(handle)
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 0)

                    Text(badgeText)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(isActive || !isDone ? .white : badgeColor)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .background(isActive || !isDone ? badgeColor : badgeColor.opacity(0.16))
                        .cornerRadius(6)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isLaunching)
            .accessibilityIdentifier(String(format: "btn_start_%02d", slot.index))
        }
        .padding(8)
        .frame(height: 96)
        .background(Color(UIColor.secondarySystemGroupedBackground))
        .cornerRadius(12)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(borderColor, lineWidth: isActive ? 1.5 : 1)
        )
    }

    // MARK: - Empty State
    private var emptyStateView: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "square.stack.3d.up")
                .font(.system(size: 42))
                .foregroundColor(.secondary)
            Text("Нет слотов")
                .font(.system(size: 18, weight: .bold))
            Text("Импортируй .ipa (например TikTok) и создай нужное число изолированных контейнеров через «+ Копии».")
                .font(.system(size: 14))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)

            HStack(spacing: 10) {
                Button {
                    showBatchCreate = true
                } label: {
                    Text("+ Создать копии")
                        .font(.system(size: 14, weight: .semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.accentColor)
                        .foregroundColor(.white)
                        .cornerRadius(10)
                }

                Button {
                    showNativeLC = true
                } label: {
                    Text("Открыть LC ↗")
                        .font(.system(size: 14, weight: .semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color(UIColor.secondarySystemFill))
                        .foregroundColor(.primary)
                        .cornerRadius(10)
                }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Launch Logic
    private func launchNextSlot() {
        let currentSlots = slots
        guard !currentSlots.isEmpty else { return }

        // If all slots were completed, start a fresh cycle cleanly
        if currentSlots.allSatisfy({ store.completedFolderNames.contains($0.container.folderName) }) {
            store.completedFolderNames.removeAll()
        }
        guard let target = store.nextSlot(in: currentSlots) else { return }
        launchSlot(target)
    }

    private func launchSlot(_ slot: HuntXSlotItem) {
        guard !isLaunching else { return }
        isLaunching = true
        store.markSlotStarted(slot.container.folderName)

        // Ensure maximized multitask window so TikTok opens fullscreen immediately
        UserDefaults.standard.set(true, forKey: "LCLaunchMultitaskMaximized")
        UserDefaults.standard.set(true, forKey: "BKNoWatchdogs")
        LCUtils.appGroupUserDefault.set(0, forKey: "LCMultitaskMode")

        HuntXOverlayManager.shared.prepareLaunch(slot: slot) {
            DispatchQueue.main.async {
                launchNextSlot()
            }
        }

        Task {
            defer {
                Task { @MainActor in
                    isLaunching = false
                }
            }
            let canMultitask: Bool
            if #available(iOS 16.0, *) {
                canMultitask = (LCUtils.liveProcessBundleIdentifier() != nil) && !UserDefaults.standard.bool(forKey: "HuntXDisableMultitask")
            } else {
                canMultitask = false
            }

            do {
                try await slot.appModel.runApp(
                    multitask: canMultitask,
                    containerFolderName: slot.container.folderName
                )
            } catch {
                if canMultitask {
                    do {
                        try await slot.appModel.runApp(
                            multitask: false,
                            containerFolderName: slot.container.folderName
                        )
                        return
                    } catch {
                        await MainActor.run {
                            errorMessage = error.localizedDescription
                            errorShow = true
                        }
                        return
                    }
                }
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    errorShow = true
                }
            }
        }
    }
}
