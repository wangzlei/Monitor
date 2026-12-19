import SwiftUI

struct ContentView: View {
    @StateObject private var camera = CameraModel()
    @StateObject private var library = VideoLibrary()
    @StateObject private var server = RemoteServer()
    @State private var showLibrary = false
    @State private var showSettings = false

    @State private var blackScreen = true
    @State private var pinchStartZoom: CGFloat?
    @State private var cover: Cover?

    private enum Cover { case read, browse }
    @Environment(\.scenePhase) private var scenePhase

    private var isBlackScreen: Bool { blackScreen }

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                previewArea
                    .frame(height: geo.size.height * 2 / 3)
                controlPanel
                    .frame(height: geo.size.height / 3)
            }
        }
        .background(Color.black.ignoresSafeArea())

        .overlay {
            if !isBlackScreen {
                switch cover {
                case .read: ReadView { cover = nil }
                case .browse:
                    #if os(iOS)
                    SafariView { cover = nil }.ignoresSafeArea()
                    #else
                    BrowserView { cover = nil }
                    #endif
                case nil: EmptyView()
                }
            }
        }
        .overlay {
            if isBlackScreen {
                Color.black
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onLongPressGesture(minimumDuration: 1) { blackScreen = false }
                    #if os(iOS)
                    .statusBarHidden(true)
                    .persistentSystemOverlays(.hidden)
                    #endif
            }
        }
        .onChange(of: camera.isRecording) { _, recording in
            ScreenDimmer.setKeepAwake(recording)
            ScreenDimmer.setCursorHidden(recording && isBlackScreen)
        }
        .onChange(of: cover) { _, newCover in
            OrientationControl.allowRotation(newCover != nil)
        }
        .onChange(of: isBlackScreen) { _, black in
            if black { cover = nil }
            ScreenDimmer.setDimmed(black)
            ScreenDimmer.setCursorHidden(camera.isRecording && black)
        }
        .onChange(of: scenePhase) { _, phase in

            ScreenDimmer.setDimmed(phase == .active && isBlackScreen)
            if phase == .active { camera.appBecameActive() }
        }
        .onAppear {
            ScreenDimmer.setDimmed(isBlackScreen)
            library.reload()
            let library = self.library
            camera.onVideoSaved = { _ in library.reload() }
            setUpRemote()
            camera.start(autoRecord: true)
        }
        .onDisappear {

            server.stop()
            camera.shutdown()
            ScreenDimmer.setDimmed(false)
            ScreenDimmer.setKeepAwake(false)
            ScreenDimmer.setCursorHidden(false)
        }
        .sheet(isPresented: $showLibrary) {
            LibraryView(library: library)
                #if os(macOS)
                .frame(minWidth: 640, minHeight: 480)
                #endif
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(camera: camera, server: server)
                #if os(macOS)
                .frame(minWidth: 420, minHeight: 420)
                #endif
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 600)
        #endif
        .alert("Notice", isPresented: Binding(
            get: { camera.alertMessage != nil },
            set: { if !$0 { camera.alertMessage = nil } }
        )) {
            Button("OK") {}
        } message: {
            Text(camera.alertMessage ?? "")
        }
    }

    private func setUpRemote() {
        #if os(iOS)
        UIDevice.current.isBatteryMonitoringEnabled = true
        #endif
        let server = self.server
        let camera = self.camera
        camera.thumbnailHandler = { server.broadcastThumbnail($0) }
        camera.wantsThumbnails = { server.hasClients }
        server.statusProvider = { Self.makeStatus(camera: camera, server: server) }
        server.onCommand = { command in
            switch command {
            case .startRecording:
                camera.startRecording()
            case .stopRecording:
                camera.stopRecording()
            case .selectLens(let label):
                if let preset = camera.zoomPresets.first(where: { $0.label == label }) {
                    camera.selectPreset(preset)
                }
            }
        }
        server.start()
    }

    private static func makeStatus(camera: CameraModel, server: RemoteServer) -> RemoteStatus {
        var battery = -1.0
        var charging = false
        #if os(iOS)
        let device = UIDevice.current
        if device.batteryLevel >= 0 { battery = Double(device.batteryLevel) }
        charging = device.batteryState == .charging || device.batteryState == .full
        #endif
        let canSwitch = !camera.isDualMode && !camera.isFrontCamera
        return RemoteStatus(
            cameraName: server.cameraName,
            isRecording: camera.isRecording,
            recordingStart: camera.recordingStart,
            summary: camera.settings.summary + (camera.isDualMode ? " · Dual" : ""),
            lenses: camera.isFrontCamera || camera.isDualMode ? [] : camera.zoomPresets.map(\.label),
            currentLens: camera.isFrontCamera ? nil : camera.nearestPreset?.label,
            canSwitchLens: canSwitch,
            freeBytes: CameraModel.availableBytes() ?? 0,
            battery: battery,
            isCharging: charging,
            isThermalLimited: camera.isThermalLimited,
            thumbnailsSupported: camera.thumbnailsSupported)
    }

    private var previewArea: some View {
        ZStack {
            CameraPreview(camera: camera, showPip: camera.isDualMode && !isBlackScreen)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                guard camera.status == .ready else { return }
                if camera.isRecording {
                    camera.stopRecording()
                } else {
                    camera.startRecording()
                    blackScreen = true
                }
            }
            .onLongPressGesture(minimumDuration: 1) { blackScreen = true }
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { value in
                        guard !camera.zoomPresets.isEmpty else { return }
                        let start = pinchStartZoom ?? camera.currentZoom
                        pinchStartZoom = start
                        camera.setZoom(start * value.magnification, animated: false)
                    }
                    .onEnded { _ in pinchStartZoom = nil }
            )

            switch camera.status {
            case .ready:
                EmptyView()
            case .denied:
                message(title: "Camera Access Needed",
                        detail: "Allow Monitor to use the camera in Settings > Privacy & Security > Camera.")
            case .failed:
                message(title: "Unable to Start Camera", detail: camera.errorMessage ?? "")
            case .unknown:
                ProgressView().tint(.white)
            }
        }
        .clipped()
    }

    private var controlPanel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(camera.settings.summary
                     + (camera.isDualMode ? " · Dual" : "")
                     + (camera.isThermalLimited ? " · Overheating, 1080p" : ""))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Spacer()
                if camera.isRecording, let start = camera.recordingStart {
                    RecordingTimer(start: start)
                }
                Button {
                    cover = .read
                } label: {
                    Image(systemName: "book")
                        .font(.title2)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                Button {
                    cover = .browse
                } label: {
                    Image(systemName: "safari")
                        .font(.title2)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.title2)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .disabled(camera.isRecording || camera.status != .ready)
                .opacity(camera.isRecording || camera.status != .ready ? 0.4 : 1)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)

            Spacer(minLength: 4)

            if !camera.isDualMode && !camera.isFrontCamera && camera.zoomPresets.count > 1 {
                lensPicker
            } else {
                Color.clear.frame(height: 48)
            }

            Spacer(minLength: 4)

            controls

            Spacer(minLength: 8)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            Color(white: 0.08)
                .ignoresSafeArea(edges: .bottom)
                .onLongPressGesture(minimumDuration: 1) { blackScreen = true }
        }
    }

    private var lensPicker: some View {
        HStack(spacing: 4) {
            ForEach(camera.zoomPresets) { preset in
                let selected = preset == camera.nearestPreset
                Button {
                    camera.selectPreset(preset)
                } label: {
                    Text(selected ? CameraModel.zoomLabel(camera.currentZoom) : preset.label)
                        .font(.footnote.bold())
                        .foregroundStyle(selected ? .yellow : .white)
                        .frame(width: 40, height: 40)
                        .background(.white.opacity(selected ? 0.2 : 0.08), in: Circle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(.white.opacity(0.06), in: Capsule())
    }

    private var controls: some View {
        HStack {
            Button {
                showLibrary = true
            } label: {
                Image(systemName: "photo.on.rectangle")
                    .font(.title2)
                    .frame(width: 60, height: 60)
            }
            .disabled(camera.isRecording)
            .opacity(camera.isRecording ? 0.4 : 1)

            Spacer()

            RecordButton(isRecording: camera.isRecording) {
                camera.toggleRecording()
            }
            .disabled(camera.status != .ready)

            Spacer()

            #if os(iOS)
            Button {
                camera.switchCamera()
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath.camera")
                    .font(.title2)
                    .frame(width: 60, height: 60)
            }
            .disabled(camera.isRecording || camera.status != .ready)
            .opacity(camera.isDualMode ? 0 : (camera.isRecording ? 0.4 : 1))
            #else
            Color.clear.frame(width: 60, height: 60)
            #endif
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 30)
    }

    private func message(title: String, detail: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "video.slash").font(.largeTitle)
            Text(title).font(.headline)
            Text(detail).font(.subheadline).multilineTextAlignment(.center)
        }
        .foregroundStyle(.white)
        .padding(40)
    }
}

struct RecordButton: View {
    let isRecording: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .stroke(.white, lineWidth: 4)
                    .frame(width: 76, height: 76)
                RoundedRectangle(cornerRadius: isRecording ? 6 : 31)
                    .fill(.red)
                    .frame(width: isRecording ? 30 : 62, height: isRecording ? 30 : 62)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: isRecording)
    }
}

struct RecordingTimer: View {
    let start: Date

    var body: some View {
        TimelineView(.periodic(from: start, by: 1)) { context in
            let seconds = max(0, Int(context.date.timeIntervalSince(start)))
            Text(String(format: "%02d:%02d", seconds / 60, seconds % 60))
                .font(.system(.title3, design: .monospaced))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .background(.red, in: Capsule())
        }
    }
}

#Preview {
    ContentView()
}
