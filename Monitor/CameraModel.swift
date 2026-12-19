import AVFoundation
import CoreImage
import OSLog
import SwiftUI

private let log = Logger(subsystem: "com.wangzl.monitor", category: "camera")

private final class Recorder {
    let output = AVCaptureMovieFileOutput()
    let device: AVCaptureDevice

    let suffix: String?
    var segmentActive = false

    var currentURL: URL?

    var segmentStart = Date.distantPast

    var pendingRollover = false

    init(device: AVCaptureDevice, suffix: String?) {
        self.device = device
        self.suffix = suffix
    }
}

final class CameraModel: NSObject, ObservableObject, AVCaptureFileOutputRecordingDelegate,
                         AVCapturePhotoCaptureDelegate, AVCaptureVideoDataOutputSampleBufferDelegate {
    enum Status { case unknown, ready, denied, failed }

    static let segmentDuration = CMTime(seconds: 5 * 60, preferredTimescale: 600)

    static let minFreeDiskSpace: Int64 = 2 * 1024 * 1024 * 1024

    static let isDualCameraSupported: Bool = {
        #if os(iOS)
        AVCaptureMultiCamSession.isMultiCamSupported
        #else
        false
        #endif
    }()

    @Published var status: Status = .unknown
    @Published var isRecording = false
    @Published var recordingStart: Date?
    @Published var errorMessage: String?
    @Published var alertMessage: String?

    @Published private(set) var isThermalLimited = false

    @Published private(set) var isDualMode = false

    @Published var settings = VideoSettings.load() {
        didSet {
            guard settings != oldValue else { return }
            settings.save()
            let s = settings
            sessionQueue.async {
                let modeChanged = self.userSettings.dualCamera != s.dualCamera
                self.userSettings = s
                if modeChanged {
                    self.rebuildSession()
                } else {
                    self.applyEffectiveSettings()
                }
            }
        }
    }

    @Published private(set) var capabilities = CameraCapabilities()

    var onVideoSaved: ((URL) -> Void)?

    var thumbnailHandler: ((Data) -> Void)?

    var wantsThumbnails: (() -> Bool)?

    @Published private(set) var thumbnailsSupported = false

    private let sessionQueue = DispatchQueue(label: "camera.session")

    private var session = AVCaptureSession()
    private var recorders: [Recorder] = []
    private var photoOutput: AVCapturePhotoOutput?
    private var videoDataOutput: AVCaptureVideoDataOutput?
    private let thumbnailQueue = DispatchQueue(label: "camera.thumbnail")
    private var lastThumbnail = Date.distantPast
    private let ciContext = CIContext()
    private var videoInput: AVCaptureDeviceInput?
    private var frontInput: AVCaptureDeviceInput?
    private var dual = false
    private var mainPreview: AVCaptureVideoPreviewLayer?
    private var pipPreview: AVCaptureVideoPreviewLayer?
    private var audioGranted = false
    private var configured = false
    private var userSettings = VideoSettings()
    private var activeSettings = VideoSettings()
    private var activeFrameDuration: CMTime?
    private var zoomFactor: CGFloat = 1
    private var zoomBase: CGFloat = 1
    private var usingFront = false
    private var thermalLimited = false

    private var wantsRecording = false
    private var photoTimer: DispatchSourceTimer?
    private var photosInFlight = 0

    private var resumeWhenPossible = false

    override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(thermalStateChanged),
                                               name: ProcessInfo.thermalStateDidChangeNotification,
                                               object: nil)

        NotificationCenter.default.addObserver(self, selector: #selector(sessionInterruptionEnded),
                                               name: AVCaptureSession.interruptionEndedNotification,
                                               object: nil)
    }

    func registerPreview(main: AVCaptureVideoPreviewLayer, pip: AVCaptureVideoPreviewLayer?) {
        sessionQueue.async {
            self.mainPreview = main
            self.pipPreview = pip
        }
    }

    func start(autoRecord: Bool) {
        let settings = self.settings
        AVCaptureDevice.requestAccess(for: .video) { videoGranted in
            guard videoGranted else {
                DispatchQueue.main.async { self.status = .denied }
                return
            }
            AVCaptureDevice.requestAccess(for: .audio) { audioGranted in
                self.sessionQueue.async {
                    guard !self.configured else { return }
                    self.audioGranted = audioGranted
                    self.userSettings = settings
                    self.thermalLimited = Self.isHot(ProcessInfo.processInfo.thermalState)
                    self.rebuildSession()
                    guard self.configured else { return }
                    DispatchQueue.main.async { self.status = .ready }
                    if autoRecord { self.startRecordingOnQueue() }
                }
            }
        }
    }

    private func rebuildSession() {
        guard !wantsRecording else { return }

        if session.isRunning { session.stopRunning() }
        stopPhotoTimer()
        mainPreview?.session = nil
        pipPreview?.session = nil
        recorders = []
        photoOutput = nil
        videoDataOutput = nil
        videoInput = nil
        frontInput = nil
        configured = false
        zoomFactor = 1
        zoomBase = 1
        usingFront = false

        var ok = false
        dual = false
        #if os(iOS)
        if userSettings.dualCamera && Self.isDualCameraSupported {
            ok = configureDual()
            dual = ok
            if !ok {
                log.error("Dual camera setup failed, falling back to single camera")
                showAlert("This device cannot record with both cameras at once. Switched to the back camera only.")
            }
        }
        #endif
        if !ok { ok = configureSingle() }
        guard ok else { return }
        if !dual, let device = videoInput?.device {
            zoomBase = Self.zoomBase(for: device)
            zoomFactor = zoomBase
        }

        configured = true
        session.startRunning()
        applyEffectiveSettings()

        #if os(iOS)

        if dual, let multi = session as? AVCaptureMultiCamSession, multi.hardwareCost > 1.0 {
            log.info("Dual camera hardware cost \(multi.hardwareCost), reducing to 720p")
            userSettings.resolution = .hd720
            applyEffectiveSettings()
        }
        #endif

        let isDual = dual
        let thumbs = videoDataOutput != nil
        DispatchQueue.main.async {
            self.thumbnailsSupported = thumbs
            self.isDualMode = isDual
            self.isFrontCamera = false
        }
    }

    private func makeAudioInput() -> AVCaptureDeviceInput? {
        guard audioGranted, let mic = AVCaptureDevice.default(for: .audio) else { return nil }
        return try? AVCaptureDeviceInput(device: mic)
    }

    private func configureSingle() -> Bool {
        let s = AVCaptureSession()
        s.beginConfiguration()
        defer { s.commitConfiguration() }
        s.sessionPreset = .high

        guard let device = Self.backCamera(),
              let input = try? AVCaptureDeviceInput(device: device),
              s.canAddInput(input) else {
            fail("No camera found. Note: the iPhone Simulator has no camera.")
            return false
        }
        s.addInput(input)
        videoInput = input

        if let audio = makeAudioInput(), s.canAddInput(audio) {
            s.addInput(audio)
        }

        let recorder = Recorder(device: device, suffix: nil)
        guard s.canAddOutput(recorder.output) else {
            fail("Unable to create video output.")
            return false
        }
        s.addOutput(recorder.output)
        recorders = [recorder]

        let photo = AVCapturePhotoOutput()
        if s.canAddOutput(photo) {
            s.addOutput(photo)
            #if os(iOS)
            photo.maxPhotoQualityPrioritization = .quality
            #endif
            photoOutput = photo
        }

        let vdo = AVCaptureVideoDataOutput()
        vdo.alwaysDiscardsLateVideoFrames = true
        vdo.setSampleBufferDelegate(self, queue: thumbnailQueue)
        if s.canAddOutput(vdo) {
            s.addOutput(vdo)
            videoDataOutput = vdo
        }

        session = s
        mainPreview?.session = s
        return true
    }

    #if os(iOS)

    private func configureDual() -> Bool {
        let s = AVCaptureMultiCamSession()
        s.beginConfiguration()
        defer { s.commitConfiguration() }

        guard let back = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let front = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front),
              let backIn = try? AVCaptureDeviceInput(device: back),
              let frontIn = try? AVCaptureDeviceInput(device: front),
              s.canAddInput(backIn), s.canAddInput(frontIn) else { return false }
        s.addInputWithNoConnections(backIn)
        s.addInputWithNoConnections(frontIn)

        guard let backPort = backIn.ports(for: .video, sourceDeviceType: back.deviceType,
                                          sourceDevicePosition: .back).first,
              let frontPort = frontIn.ports(for: .video, sourceDeviceType: front.deviceType,
                                            sourceDevicePosition: .front).first else { return false }

        var audioPort: AVCaptureInput.Port?
        if let audio = makeAudioInput(), s.canAddInput(audio) {
            s.addInputWithNoConnections(audio)
            audioPort = audio.ports.first { $0.mediaType == .audio }
        }

        let backRec = Recorder(device: back, suffix: "Back")
        let frontRec = Recorder(device: front, suffix: "Front")
        for (rec, port) in [(backRec, backPort), (frontRec, frontPort)] {
            guard s.canAddOutput(rec.output) else { return false }
            s.addOutputWithNoConnections(rec.output)
            let video = AVCaptureConnection(inputPorts: [port], output: rec.output)
            guard s.canAddConnection(video) else { return false }
            s.addConnection(video)
            if let audioPort {
                let audio = AVCaptureConnection(inputPorts: [audioPort], output: rec.output)
                if s.canAddConnection(audio) { s.addConnection(audio) }
            }
        }

        if let mainPreview {
            mainPreview.setSessionWithNoConnection(s)
            let c = AVCaptureConnection(inputPort: backPort, videoPreviewLayer: mainPreview)
            if s.canAddConnection(c) { s.addConnection(c) }
        }
        if let pipPreview {
            pipPreview.setSessionWithNoConnection(s)
            let c = AVCaptureConnection(inputPort: frontPort, videoPreviewLayer: pipPreview)
            if s.canAddConnection(c) { s.addConnection(c) }
        }

        videoInput = backIn
        frontInput = frontIn
        recorders = [backRec, frontRec]
        session = s
        return true
    }
    #endif

    private func fail(_ message: String) {
        DispatchQueue.main.async {
            self.errorMessage = message
            self.status = .failed
        }
    }

    func startRecording() {
        sessionQueue.async { self.startRecordingOnQueue() }
    }

    func stopRecording() {
        sessionQueue.async { if self.wantsRecording { self.stopRecordingOnQueue() } }
    }

    func shutdown() {
        sessionQueue.async {
            self.wantsRecording = false
            self.resumeWhenPossible = false
            self.stopActiveSegments()

            self.sessionQueue.asyncAfter(deadline: .now() + 1) {
                self.session.stopRunning()
                self.configured = false
            }
        }
    }

    func toggleRecording() {
        sessionQueue.async {
            if self.wantsRecording { self.stopRecordingOnQueue() } else { self.startRecordingOnQueue() }
        }
    }

    private func startRecordingOnQueue() {
        guard configured, !wantsRecording else { return }
        guard ensureDiskSpace() else {
            showAlert("Not enough storage (less than 2 GB) and no old videos left to delete. Cannot start recording.")
            return
        }
        wantsRecording = true
        recorders.forEach(beginSegment)
        startPhotoTimer()
        DispatchQueue.main.async {
            self.isRecording = true
            self.recordingStart = Date()
        }
    }

    private func stopRecordingOnQueue() {
        wantsRecording = false
        resumeWhenPossible = false
        stopActiveSegments()
    }

    private func stopActiveSegments() {
        stopPhotoTimer()
        let active = recorders.filter(\.segmentActive)
        if active.isEmpty {
            finishRecordingOnMain()
        } else {
            active.forEach { $0.output.stopRecording() }
        }
    }

    private func beginSegment(_ recorder: Recorder) {
        let output = recorder.output
        if let connection = output.connection(with: .video) {
            #if os(iOS)

            if connection.isVideoRotationAngleSupported(90) {
                connection.videoRotationAngle = 90
            }
            #endif
            var settings: [String: Any] = [:]
            let codec = activeSettings.codec.avType
            if CameraCapabilities.availableCodecTypes(output).contains(codec) {
                settings[AVVideoCodecKey] = codec
            }
            #if os(iOS)

            if output.supportedOutputSettingsKeys(for: connection).contains(AVVideoCompressionPropertiesKey) {
                settings[AVVideoCompressionPropertiesKey] = [AVVideoAverageBitRateKey: activeSettings.bitRate]
            }
            #endif
            if !settings.isEmpty {
                output.setOutputSettings(settings, for: connection)
            }
        }

        enforceFrameDuration()

        output.maxRecordedDuration = Self.segmentDuration
        output.minFreeDiskSpaceLimit = Self.minFreeDiskSpace
        recorder.segmentActive = true
        recorder.segmentStart = Date()
        let url = VideoLibrary.newVideoURL(suffix: recorder.suffix)
        recorder.currentURL = url
        output.startRecording(to: url, recordingDelegate: self)

        let d = CMVideoFormatDescriptionGetDimensions(recorder.device.activeFormat.formatDescription)
        log.info("Starting segment \(recorder.suffix ?? "") \(d.width)x\(d.height) frame duration \(recorder.device.activeVideoMinFrameDuration.seconds)s codec \(self.activeSettings.codec.label) bitrate \(self.activeSettings.bitRate)")
    }

    func fileOutput(_ output: AVCaptureFileOutput,
                    didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection],
                    error: Error?) {
        let nsError = error as NSError?

        let saved = nsError == nil
            || (nsError?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool ?? false)
        let code = nsError.flatMap { AVError.Code(rawValue: $0.code) }

        DispatchQueue.main.async {
            if saved {
                self.onVideoSaved?(outputFileURL)
            } else {
                try? FileManager.default.removeItem(at: outputFileURL)
            }
        }

        sessionQueue.async {
            guard let recorder = self.recorders.first(where: { $0.output === output }) else { return }
            recorder.segmentActive = false
            recorder.currentURL = nil

            let rollover = code == .maximumDurationReached || code == .diskFull || recorder.pendingRollover
            recorder.pendingRollover = false

            if self.wantsRecording && !saved, let vdo = self.videoDataOutput,
               Date().timeIntervalSince(recorder.segmentStart) < 3 {
                log.error("Recording failed right after starting, possibly due to the thumbnail output; retrying without thumbnails")
                self.session.beginConfiguration()
                self.session.removeOutput(vdo)
                self.session.commitConfiguration()
                self.videoDataOutput = nil
                DispatchQueue.main.async { self.thumbnailsSupported = false }
                self.beginSegment(recorder)
                return
            }

            if self.wantsRecording && saved && rollover {
                if self.ensureDiskSpace() {
                    if !self.dual {
                        self.applyEffectiveSettings()
                    }
                    self.beginSegment(recorder)
                    return
                }
                self.showAlert("Not enough storage (less than 2 GB) and no old videos left to delete. Recording stopped.")
                self.wantsRecording = false
            } else if self.wantsRecording {

                log.info("Recording interrupted: \(error?.localizedDescription ?? "unknown reason"), waiting to resume")
                self.resumeWhenPossible = true
                self.wantsRecording = false
            } else if !saved && !self.resumeWhenPossible {
                self.showAlert("Recording failed: \(error?.localizedDescription ?? "unknown error")")
            }

            self.stopActiveSegments()
        }
    }

    private func finishRecordingOnMain() {
        DispatchQueue.main.async {
            self.isRecording = false
            self.recordingStart = nil
        }
    }

    private func showAlert(_ message: String) {
        DispatchQueue.main.async { self.alertMessage = message }
    }

    private func ensureDiskSpace() -> Bool {
        guard !hasEnoughDiskSpace() else { return true }
        let active = Set(recorders.compactMap(\.currentURL))
        let deleted = VideoLibrary.deleteOldest(excluding: active) {
            (Self.availableBytes() ?? .max) > Self.minFreeDiskSpace + 1024 * 1024 * 1024
        }
        if deleted > 0 {
            log.info("Loop recording: deleted \(deleted) oldest files")
            DispatchQueue.main.async { self.onVideoSaved?(VideoLibrary.folder) }
        }
        return hasEnoughDiskSpace()
    }

    static func availableBytes() -> Int64? {
        let values = try? VideoLibrary.folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    private func hasEnoughDiskSpace() -> Bool {
        let values = try? VideoLibrary.folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let available = values?.volumeAvailableCapacityForImportantUsage else { return true }
        return available > Self.minFreeDiskSpace
    }

    func appBecameActive() {
        sessionQueue.async { self.resumeIfNeeded() }
    }

    @objc private func sessionInterruptionEnded() {
        sessionQueue.async { self.resumeIfNeeded() }
    }

    private func resumeIfNeeded() {
        guard resumeWhenPossible, configured, !wantsRecording,
              !recorders.contains(where: \.segmentActive) else { return }
        #if os(iOS)

        guard !session.isInterrupted else { return }
        #endif
        if !session.isRunning { session.startRunning() }
        resumeWhenPossible = false
        log.info("Resuming recording automatically")
        startRecordingOnQueue()
    }

    private func startPhotoTimer() {
        stopPhotoTimer()
        let interval = userSettings.photoInterval
        guard interval > 0, photoOutput != nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: sessionQueue)
        timer.schedule(deadline: .now() + .seconds(interval), repeating: .seconds(interval))
        timer.setEventHandler { [weak self] in self?.capturePhoto() }
        timer.resume()
        photoTimer = timer
    }

    private func stopPhotoTimer() {
        photoTimer?.cancel()
        photoTimer = nil
    }

    private func capturePhoto() {
        guard wantsRecording, photosInFlight < 2, let photoOutput,
              let connection = photoOutput.connection(with: .video), connection.isActive else { return }
        #if os(iOS)
        if connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
        #endif

        let settings: AVCapturePhotoSettings
        if photoOutput.availablePhotoCodecTypes.contains(.hevc) {
            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
        } else {
            settings = AVCapturePhotoSettings()
        }
        if photoOutput.supportedFlashModes.contains(.off) {
            settings.flashMode = .off
        }
        #if os(iOS)
        settings.maxPhotoDimensions = photoOutput.maxPhotoDimensions
        settings.photoQualityPrioritization = .quality
        if #available(iOS 18.0, *), photoOutput.isShutterSoundSuppressionSupported {
            settings.isShutterSoundSuppressionEnabled = true
        }
        #endif
        photosInFlight += 1
        photoOutput.capturePhoto(with: settings, delegate: self)
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingPhoto photo: AVCapturePhoto,
                     error: Error?) {
        if let data = photo.fileDataRepresentation() {

            let isHEIC = data.count > 8 && data.subdata(in: 4..<8) == Data("ftyp".utf8)
            let url = VideoLibrary.newPhotoURL(fileExtension: isHEIC ? "heic" : "jpg")
            do {
                try data.write(to: url)
                log.info("Photo saved \(url.lastPathComponent) \(photo.resolvedSettings.photoDimensions.width)x\(photo.resolvedSettings.photoDimensions.height)")
            } catch {
                log.error("Failed to save photo: \(error.localizedDescription)")
            }
        } else if let error {
            log.error("Photo capture failed: \(error.localizedDescription)")
        }
        sessionQueue.async { self.photosInFlight = max(0, self.photosInFlight - 1) }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard Date().timeIntervalSince(lastThumbnail) >= 3,
              wantsThumbnails?() == true,
              let handler = thumbnailHandler,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastThumbnail = Date()
        var image = CIImage(cvPixelBuffer: pixelBuffer)
        let scale = 360 / max(image.extent.width, image.extent.height)
        image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let jpeg = ciContext.jpegRepresentation(
                of: image, colorSpace: colorSpace,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.5])
        else { return }
        handler(jpeg)
    }

    private static func isHot(_ state: ProcessInfo.ThermalState) -> Bool {
        state == .serious || state == .critical
    }

    @objc private func thermalStateChanged() {
        let hot = Self.isHot(ProcessInfo.processInfo.thermalState)
        sessionQueue.async {
            guard hot != self.thermalLimited else { return }
            self.thermalLimited = hot
            log.info("Thermal state changed: \(hot ? "hot" : "normal")")
            guard !self.dual else { return }
            if let recorder = self.recorders.first, recorder.segmentActive {

                if hot && self.activeSettings.resolution == .uhd4K {
                    recorder.pendingRollover = true
                    recorder.output.stopRecording()
                }
            } else {
                self.applyEffectiveSettings()
            }
        }
    }

    struct ZoomPreset: Identifiable, Hashable {
        let zoom: CGFloat
        var id: CGFloat { zoom }
        var label: String { CameraModel.zoomLabel(zoom) }
    }

    static func zoomLabel(_ zoom: CGFloat) -> String {
        let rounded = (zoom * 10).rounded() / 10
        let text = rounded == rounded.rounded() ? String(format: "%.0f", rounded) : String(format: "%.1f", rounded)
        return text + "×"
    }

    @Published private(set) var isFrontCamera = false
    @Published private(set) var zoomPresets: [ZoomPreset] = []
    @Published private(set) var currentZoom: CGFloat = 1
    @Published private(set) var zoomRange: ClosedRange<CGFloat> = 1...1

    var nearestPreset: ZoomPreset? {
        zoomPresets.last { $0.zoom <= currentZoom + 0.05 } ?? zoomPresets.first
    }

    private static func backCamera() -> AVCaptureDevice? {
        #if os(iOS)
        let types: [AVCaptureDevice.DeviceType] = [
            .builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera,
        ]
        for type in types {
            if let device = AVCaptureDevice.default(type, for: .video, position: .back) { return device }
        }
        return nil
        #else
        return AVCaptureDevice.default(for: .video)
        #endif
    }

    private static func zoomBase(for device: AVCaptureDevice) -> CGFloat {
        #if os(iOS)
        let hasUltraWide = device.constituentDevices.contains { $0.deviceType == .builtInUltraWideCamera }
        guard hasUltraWide,
              let first = device.virtualDeviceSwitchOverVideoZoomFactors.first else { return 1 }
        return CGFloat(truncating: first)
        #else
        return 1
        #endif
    }

    private func publishZoomInfo() {
        #if os(iOS)
        guard !dual, !usingFront, let device = videoInput?.device else {
            DispatchQueue.main.async {
                self.zoomPresets = []
                self.currentZoom = 1
                self.zoomRange = 1...1
            }
            return
        }
        let base = zoomBase
        var zooms: [CGFloat] = []
        if base > 1 { zooms.append(1 / base) }
        zooms.append(contentsOf: [1, 2])
        let hasTele = device.constituentDevices.contains { $0.deviceType == .builtInTelephotoCamera }
        var tele: CGFloat = 0
        if hasTele, let last = device.virtualDeviceSwitchOverVideoZoomFactors.last {
            tele = CGFloat(truncating: last) / base
            if tele > 2.05 { zooms.append(tele) }
        }
        let minZoom = device.minAvailableVideoZoomFactor / base
        let deviceMax = min(device.maxAvailableVideoZoomFactor, device.activeFormat.videoMaxZoomFactor) / base
        let maxZoom = max(1, min(deviceMax, max(10, tele * 2)))
        zooms = zooms.filter { $0 >= minZoom - 0.01 && $0 <= maxZoom + 0.01 }
        let current = zoomFactor / base
        DispatchQueue.main.async {
            self.zoomPresets = zooms.map(ZoomPreset.init)
            self.zoomRange = minZoom...maxZoom
            self.currentZoom = current
        }
        #endif
    }

    func switchCamera() {
        guard !isDualMode else { return }
        let toFront = !isFrontCamera
        switchInput(toFront: toFront) {
            self.isFrontCamera = toFront
        }
    }

    func selectPreset(_ preset: ZoomPreset) {
        setZoom(preset.zoom, animated: true)
    }

    func setZoom(_ zoom: CGFloat, animated: Bool) {
        #if os(iOS)
        sessionQueue.async {
            guard !self.dual, !self.usingFront, let device = self.videoInput?.device,
                  (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            let base = self.zoomBase
            let maxFactor = min(device.maxAvailableVideoZoomFactor, device.activeFormat.videoMaxZoomFactor)
            let limit = max(10, (device.virtualDeviceSwitchOverVideoZoomFactors.last.map { CGFloat(truncating: $0) } ?? 0) / base * 2) * base
            let factor = min(max(zoom * base, device.minAvailableVideoZoomFactor), min(maxFactor, limit))
            if animated {
                device.ramp(toVideoZoomFactor: factor, withRate: 3)
            } else {
                device.cancelVideoZoomRamp()
                device.videoZoomFactor = factor
            }
            self.zoomFactor = factor
            DispatchQueue.main.async { self.currentZoom = factor / base }
        }
        #endif
    }

    private func switchInput(toFront: Bool, onSuccess: @escaping () -> Void) {
        sessionQueue.async {
            let device = toFront
                ? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
                : Self.backCamera()
            guard !self.dual, !self.wantsRecording, let current = self.videoInput, let device,
                  let newInput = try? AVCaptureDeviceInput(device: device) else { return }

            self.session.beginConfiguration()
            self.session.removeInput(current)
            var switched = false
            if self.session.canAddInput(newInput) {
                self.session.addInput(newInput)
                self.videoInput = newInput
                switched = true
            } else {
                self.session.addInput(current)
            }

            if switched, let old = self.recorders.first {
                self.session.removeOutput(old.output)
                let rec = Recorder(device: device, suffix: nil)
                if self.session.canAddOutput(rec.output) {
                    self.session.addOutput(rec.output)
                    self.recorders = [rec]
                } else {
                    self.session.addOutput(old.output)
                }
            }
            self.session.commitConfiguration()
            guard switched else { return }
            self.usingFront = toFront
            self.zoomBase = toFront ? 1 : Self.zoomBase(for: device)
            self.zoomFactor = self.zoomBase

            self.applyEffectiveSettings()
            DispatchQueue.main.async(execute: onSuccess)
        }
    }

    private var activeDevices: [AVCaptureDevice] {
        [videoInput?.device, frontInput?.device].compactMap { $0 }
    }

    private func applyEffectiveSettings() {
        let devices = activeDevices
        guard !devices.isEmpty, let output = recorders.first?.output else { return }
        let caps = CameraCapabilities(devices: devices, output: output, multiCam: dual)
        let userActual = caps.coerce(userSettings)
        var effective = userActual
        let limited = !dual && thermalLimited && userActual.resolution == .uhd4K
        if limited {
            var cooler = userActual
            cooler.resolution = .hd1080
            effective = caps.coerce(cooler)
        }

        for device in devices {
            let isMain = device == videoInput?.device
            configure(device, with: effective,
                      zoom: isMain && !dual ? zoomFactor : 1,
                      nativeZoom: isMain && !dual && !usingFront ? zoomBase * 2 : nil)
        }
        publishZoomInfo()

        #if os(iOS)

        if let photoOutput, let device = videoInput?.device {
            let sizes = device.activeFormat.supportedMaxPhotoDimensions
            let area = { (d: CMVideoDimensions) in Int(d.width) * Int(d.height) }
            if let best = sizes.filter({ area($0) <= 13_000_000 }).max(by: { area($0) < area($1) })
                ?? sizes.min(by: { area($0) < area($1) }) {
                photoOutput.maxPhotoDimensions = best
            }
        }
        if let connection = videoDataOutput?.connection(with: .video),
           connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }

        for recorder in recorders {
            if let connection = recorder.output.connection(with: .video),
               connection.isVideoStabilizationSupported {
                connection.preferredVideoStabilizationMode = .off
            }
        }
        #endif

        activeSettings = effective

        DispatchQueue.main.async {
            self.capabilities = caps
            self.isThermalLimited = limited
            if self.settings != userActual { self.settings = userActual }
        }
    }

    private func configure(_ device: AVCaptureDevice, with s: VideoSettings, zoom: CGFloat, nativeZoom: CGFloat?) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }

        if let format = CameraCapabilities.bestFormat(device: device,
                                                      resolution: s.resolution,
                                                      frameRate: s.frameRate,
                                                      preferNativeZoom: nativeZoom,
                                                      multiCam: dual),
           let range = format.videoSupportedFrameRateRanges.first(where: {
               $0.maxFrameRate >= Double(s.frameRate) - 0.5 && $0.minFrameRate <= Double(s.frameRate) + 0.5
           }) {
            if device.activeFormat != format {
                device.activeFormat = format
            }

            var duration = CMTime(value: 1, timescale: CMTimeScale(s.frameRate))
            duration = CMTimeMaximum(duration, range.minFrameDuration)
            duration = CMTimeMinimum(duration, range.maxFrameDuration)
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
            activeFrameDuration = duration
        }

        #if os(iOS)
        device.videoZoomFactor = min(max(zoom, device.minAvailableVideoZoomFactor),
                                     min(device.maxAvailableVideoZoomFactor, device.activeFormat.videoMaxZoomFactor))

        if device.isFocusModeSupported(.continuousAutoFocus) {
            device.focusMode = .continuousAutoFocus
        }
        if device.isSmoothAutoFocusSupported {
            device.isSmoothAutoFocusEnabled = true
        }
        if device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposureMode = .continuousAutoExposure
        }
        if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
            device.whiteBalanceMode = .continuousAutoWhiteBalance
        }

        if device.activeFormat.isVideoHDRSupported {
            device.automaticallyAdjustsVideoHDREnabled = false
            device.isVideoHDREnabled = false
        }
        if device.isLowLightBoostSupported {
            device.automaticallyEnablesLowLightBoostWhenAvailable = true
        }
        #endif
    }

    private func enforceFrameDuration() {
        guard let duration = activeFrameDuration else { return }
        for device in activeDevices where (try? device.lockForConfiguration()) != nil {
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
            device.unlockForConfiguration()
        }
    }
}
