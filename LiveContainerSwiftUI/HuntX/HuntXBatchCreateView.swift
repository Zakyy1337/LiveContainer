//
//  HuntXBatchCreateView.swift
//  LiveContainerSwiftUI
//

import SwiftUI
import UniformTypeIdentifiers

struct HuntXBatchCreateView: View {
    let onRequestNativeLC: () -> Void

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var sharedModel: SharedModel
    @ObservedObject private var store = HuntXStore.shared

    @State private var selectedAppPath: String = ""
    @State private var countText: String = "5"
    @State private var prefix: String = "TT_"
    @State private var isolateKeychain: Bool = true
    @State private var spoofIDFV: Bool = true
    @State private var showFileImporter: Bool = false

    @State private var errorShow: Bool = false
    @State private var errorMessage: String = ""

    private let presets = [3, 5, 10, 20]

    private var installedApps: [LCAppModel] {
        sharedModel.apps.filter { !($0.appInfo is BuiltInSideStoreAppInfo) }
    }

    private var selectedApp: LCAppModel? {
        installedApps.first(where: { $0.appInfo.relativeBundlePath == selectedAppPath }) ?? installedApps.first
    }

    private var parsedCount: Int {
        max(1, min(50, Int(countText) ?? 1))
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("Приложение")) {
                    if installedApps.isEmpty {
                        Text("Сначала импортируй .ipa файл (например TikTok)")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    } else {
                        Picker("Приложение", selection: $selectedAppPath) {
                            ForEach(installedApps, id: \.appInfo.relativeBundlePath) { app in
                                Text("\(app.displayName) (\(app.uiContainers.count) слот.)")
                                    .tag(app.appInfo.relativeBundlePath ?? "")
                            }
                        }
                    }

                    Button {
                        showFileImporter = true
                    } label: {
                        Label("Импортировать новый .ipa", systemImage: "square.and.arrow.down")
                    }
                    .accessibilityIdentifier("btn_import_ipa")
                }

                Section(header: Text("Количество контейнеров (1–50)")) {
                    HStack(spacing: 8) {
                        ForEach(presets, id: \.self) { preset in
                            Button {
                                countText = "\(preset)"
                            } label: {
                                Text("\(preset)")
                                    .font(.system(size: 14, weight: .bold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background(parsedCount == preset ? Color.accentColor : Color(UIColor.secondarySystemFill))
                                    .foregroundColor(parsedCount == preset ? .white : .primary)
                                    .cornerRadius(8)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    HStack {
                        Text("Точное число")
                        Spacer()
                        TextField("5", text: $countText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 70)
                        Stepper("", value: Binding(
                            get: { parsedCount },
                            set: { countText = "\($0)" }
                        ), in: 1...50)
                        .labelsHidden()
                    }

                    HStack {
                        Text("Префикс имён")
                        Spacer()
                        TextField("TT_", text: $prefix)
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                }

                Section(header: Text("Изоляция и кэш")) {
                    Toggle("Изолированный Keychain", isOn: $isolateKeychain)
                    Toggle("Отдельный IDFV", isOn: $spoofIDFV)
                    Toggle("Автоочистка кэша при выходе", isOn: $store.autoCleanCache)
                }

                Section {
                    Button {
                        createContainers()
                    } label: {
                        Text("Создать \(parsedCount) контейнеров")
                            .font(.system(size: 16, weight: .bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .disabled(selectedApp == nil)
                    .accessibilityIdentifier("btn_confirm_batch_create")
                }
            }
            .navigationTitle("Массовое создание")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") {
                        dismiss()
                    }
                }
            }
            .onAppear {
                if selectedAppPath.isEmpty {
                    if let tiktok = installedApps.first(where: { $0.displayName.lowercased().contains("tiktok") }) {
                        selectedAppPath = tiktok.appInfo.relativeBundlePath ?? ""
                        prefix = "TT_"
                    } else if let first = installedApps.first {
                        selectedAppPath = first.appInfo.relativeBundlePath ?? ""
                        let short = String(first.displayName.prefix(4)).uppercased()
                        prefix = short.isEmpty ? "ACC_" : "\(short)_"
                    }
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [UTType(filenameExtension: "ipa") ?? .data],
                allowsMultipleSelection: false
            ) { result in
                handleImportedIPA(result)
            }
            .alert("Ошибка", isPresented: $errorShow) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage)
            }
        }
        .navigationViewStyle(.stack)
    }

    private func createContainers() {
        guard let app = selectedApp else { return }
        do {
            _ = try store.batchCreateContainers(
                for: app,
                sharedModel: sharedModel,
                count: parsedCount,
                prefix: prefix,
                isolateKeychain: isolateKeychain,
                spoofIDFV: spoofIDFV
            )
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
            errorShow = true
        }
    }

    private func handleImportedIPA(_ result: Result<[URL], Error>) {
        do {
            let urls = try result.get()
            guard let sourceURL = urls.first else { return }
            let accessed = sourceURL.startAccessingSecurityScopedResource()
            defer {
                if accessed { sourceURL.stopAccessingSecurityScopedResource() }
            }
            let fm = FileManager.default
            let tempURL = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString + "_" + sourceURL.lastPathComponent)
            if fm.fileExists(atPath: tempURL.path) {
                try fm.removeItem(at: tempURL)
            }
            try fm.copyItem(at: sourceURL, to: tempURL)

            onRequestNativeLC()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                NotificationCenter.default.post(
                    name: NSNotification.InstallAppNotification,
                    object: ["url": tempURL]
                )
            }
        } catch {
            errorMessage = error.localizedDescription
            errorShow = true
        }
    }
}
