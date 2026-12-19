import SwiftUI

enum AppRole: String, CaseIterable, Identifiable {
    case camera, controller
    var id: Self { self }
    var label: String { self == .camera ? "Camera" : "Controller" }
    static let storageKey = "appRole"
}

struct ControllerView: View {
    private static var settingsPlacement: ToolbarItemPlacement {
        #if os(iOS)
        .topBarLeading
        #else
        .automatic
        #endif
    }

    @StateObject private var controller = RemoteController()
    @State private var showPairing = false
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            Group {
                if controller.paired.isEmpty {
                    ContentUnavailableView {
                        Label("No paired cameras", systemImage: "video.badge.plus")
                    } description: {
                        Text("On the camera device, open Settings > Pair New Controller, then tap + at the top right and enter the pairing code.")
                    } actions: {
                        Button("Add Camera") { showPairing = true }
                    }
                } else {
                    List {
                        ForEach(controller.paired) { camera in
                            NavigationLink {
                                RemoteCameraView(controller: controller, camera: camera)
                            } label: {
                                HStack {
                                    Circle()
                                        .fill(controller.online.contains(camera.id) ? .green : .gray)
                                        .frame(width: 10, height: 10)
                                    Text(camera.name)
                                    Spacer()
                                    Text(controller.online.contains(camera.id) ? "Online" : "Offline")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .onDelete { offsets in
                            offsets.map { controller.paired[$0] }.forEach(controller.forget)
                        }
                    }
                }
            }
            .navigationTitle("Cameras")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { showPairing = true } label: { Image(systemName: "plus") }
                }
                ToolbarItem(placement: Self.settingsPlacement) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                }
            }
        }
        .onAppear { controller.start() }
        .onDisappear { controller.stop() }
        .sheet(isPresented: $showPairing) {
            PairingView(controller: controller)
                #if os(macOS)
                .frame(minWidth: 420, minHeight: 420)
                #endif
        }
        .sheet(isPresented: $showSettings) {
            RoleSettingsView()
                #if os(macOS)
                .frame(minWidth: 360, minHeight: 240)
                #endif
        }
    }
}

struct RemoteCameraView: View {
    @ObservedObject var controller: RemoteController
    let camera: PairedCamera

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                thumbnailView
                connectionBanner
                if let status = controller.status, controller.state == .connected {
                    statusView(status)
                    recordButton(status)
                    if status.canSwitchLens && status.lenses.count > 1 {
                        Picker("Lens", selection: Binding(
                            get: { status.currentLens ?? "" },
                            set: { controller.send(.selectLens($0)) }
                        )) {
                            ForEach(status.lenses, id: \.self) { Text($0).tag($0) }
                        }
                        .pickerStyle(.segmented)
                    }
                }
            }
            .padding()
        }
        .navigationTitle(camera.name)
        .onAppear { controller.select(camera) }
        .onDisappear { controller.select(nil) }
    }

    private var thumbnailView: some View {
        ZStack {
            Color.black
            if let data = controller.thumbnail, let image = platformImage(data) {
                image.resizable().scaledToFit()
            } else if controller.status?.thumbnailsSupported == false {
                Text("This camera does not provide a preview").foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .aspectRatio(9 / 16, contentMode: .fit)
        .frame(maxHeight: 420)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(alignment: .bottomTrailing) {
            if let date = controller.thumbnailDate {
                TimelineView(.periodic(from: date, by: 1)) { context in
                    Text("\(max(0, Int(context.date.timeIntervalSince(date)))) s ago")
                        .font(.caption2)
                        .padding(4)
                        .background(.black.opacity(0.5), in: Capsule())
                        .foregroundStyle(.white)
                        .padding(8)
                }
            }
        }
    }

    @ViewBuilder
    private var connectionBanner: some View {
        switch controller.state {
        case .connecting:
            Label("Connecting…", systemImage: "antenna.radiowaves.left.and.right")
                .foregroundStyle(.secondary)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .font(.footnote)
        case .idle, .connected:
            EmptyView()
        }
    }

    private func statusView(_ s: RemoteStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Circle().fill(s.isRecording ? .red : .gray).frame(width: 10, height: 10)
                if s.isRecording, let start = s.recordingStart {
                    TimelineView(.periodic(from: start, by: 1)) { context in
                        let sec = max(0, Int(context.date.timeIntervalSince(start)))
                        Text("Recording " + String(format: "%d:%02d:%02d", sec / 3600, sec / 60 % 60, sec % 60))
                            .monospacedDigit()
                    }
                } else {
                    Text("Not recording")
                }
                Spacer()
            }
            .font(.headline)
            Text(s.summary).font(.caption.monospaced()).foregroundStyle(.secondary)
            HStack(spacing: 16) {
                Label(ByteCountFormatter.string(fromByteCount: s.freeBytes, countStyle: .file) + " free",
                      systemImage: "internaldrive")
                if s.battery >= 0 {
                    Label("\(Int(s.battery * 100))%\(s.isCharging ? " charging" : "")",
                          systemImage: s.isCharging ? "battery.100.bolt" : "battery.50")
                }
                if s.isThermalLimited {
                    Label("Overheating", systemImage: "thermometer.high").foregroundStyle(.orange)
                }
            }
            .font(.caption)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func recordButton(_ s: RemoteStatus) -> some View {
        Button {
            controller.send(s.isRecording ? .stopRecording : .startRecording)
        } label: {
            Label(s.isRecording ? "Stop Recording" : "Start Recording",
                  systemImage: s.isRecording ? "stop.circle.fill" : "record.circle")
                .font(.title3.bold())
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
        }
        .buttonStyle(.borderedProminent)
        .tint(s.isRecording ? .gray : .red)
    }

    private func platformImage(_ data: Data) -> Image? {
        #if os(iOS)
        UIImage(data: data).map { Image(uiImage: $0) }
        #else
        NSImage(data: data).map { Image(nsImage: $0) }
        #endif
    }
}

struct PairingView: View {
    @ObservedObject var controller: RemoteController
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: PairingCandidate?
    @State private var code = ""
    @State private var working = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if controller.candidates.isEmpty {
                        HStack {
                            ProgressView()
                            Text("Looking for cameras in pairing mode…").foregroundStyle(.secondary)
                        }
                    }
                    ForEach(controller.candidates) { candidate in
                        Button {
                            chosen = candidate
                            error = nil
                        } label: {
                            HStack {
                                Text(candidate.name)
                                Spacer()
                                if chosen?.id == candidate.id { Image(systemName: "checkmark") }
                            }
                        }
                    }
                } header: {
                    Text("Nearby Cameras")
                } footer: {
                    Text("On the camera device: long-press to light the screen > Settings > Pair New Controller. Both devices must be on the same Wi-Fi or close to each other.")
                }

                if chosen != nil {
                    Section("Pairing Code") {
                        TextField("6 digits", text: $code)
                            #if os(iOS)
                            .keyboardType(.numberPad)
                            #endif
                            .font(.title2.monospacedDigit())
                        Button {
                            guard let chosen else { return }
                            working = true
                            error = nil
                            controller.pair(with: chosen, code: code) { result in
                                working = false
                                if let result { error = result } else { dismiss() }
                            }
                        } label: {
                            if working { ProgressView() } else { Text("Pair") }
                        }
                        .disabled(code.count != 6 || working)
                    }
                }

                if let error {
                    Text(error).foregroundStyle(.orange)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Add Camera")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .onAppear { controller.startPairingBrowse() }
        .onDisappear { controller.stopPairingBrowse() }
    }
}

struct RoleSettingsView: View {
    @AppStorage(AppRole.storageKey) private var role = AppRole.camera
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                RolePicker(role: $role)
            }
            .formStyle(.grouped)
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

struct RolePicker: View {
    @Binding var role: AppRole

    var body: some View {
        Section {
            Picker("Device Role", selection: $role) {
                ForEach(AppRole.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
        } header: {
            Text("Device Role")
        } footer: {
            Text("Camera: starts recording when opened and can be controlled remotely. Controller: does not use the camera; views and controls your cameras.")
        }
    }
}
