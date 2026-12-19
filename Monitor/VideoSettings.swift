import AVFoundation

struct VideoSettings: Codable, Equatable {
    enum Resolution: String, Codable, CaseIterable, Identifiable {
        case hd720, hd1080, uhd4K
        var id: Self { self }

        var label: String {
            switch self {
            case .hd720: "720p"
            case .hd1080: "1080p"
            case .uhd4K: "4K"
            }
        }

        var dimensions: (width: Int32, height: Int32) {
            switch self {
            case .hd720: (1280, 720)
            case .hd1080: (1920, 1080)
            case .uhd4K: (3840, 2160)
            }
        }
    }

    enum Codec: String, Codable, CaseIterable, Identifiable {
        case h264, hevc
        var id: Self { self }

        var label: String {
            switch self {
            case .h264: "H.264"
            case .hevc: "HEVC"
            }
        }

        var avType: AVVideoCodecType {
            switch self {
            case .h264: .h264
            case .hevc: .hevc
            }
        }
    }

    static let frameRates = [24]

    static let photoIntervals = [0, 5, 10, 30, 60]

    var resolution: Resolution = .hd1080
    var frameRate = 24
    var codec: Codec = .h264
    var photoInterval = 10

    var dualCamera = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        resolution = try c.decodeIfPresent(Resolution.self, forKey: .resolution) ?? .hd1080
        frameRate = try c.decodeIfPresent(Int.self, forKey: .frameRate) ?? 24
        codec = try c.decodeIfPresent(Codec.self, forKey: .codec) ?? .h264
        photoInterval = try c.decodeIfPresent(Int.self, forKey: .photoInterval) ?? 10
        dualCamera = try c.decodeIfPresent(Bool.self, forKey: .dualCamera) ?? false
    }

    var summary: String { "\(resolution.label) · \(frameRate)fps · \(codec.label)" }

    var bitRate: Int {
        let mbps: Double
        switch (resolution, codec) {
        case (.hd720, .h264): mbps = 12
        case (.hd1080, .h264): mbps = 25
        case (.uhd4K, .h264): mbps = 80
        case (.hd720, .hevc): mbps = 8
        case (.hd1080, .hevc): mbps = 16
        case (.uhd4K, .hevc): mbps = 50
        }
        return Int(mbps * 1_000_000)
    }

    private static let key = "videoSettings"

    static func load() -> VideoSettings {
        guard let data = UserDefaults.standard.data(forKey: key),
              let settings = try? JSONDecoder().decode(VideoSettings.self, from: data) else {
            return VideoSettings()
        }
        return settings
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }
}

struct CameraCapabilities: Equatable {

    var frameRates: [VideoSettings.Resolution: [Int]] = [:]
    var codecs: [VideoSettings.Codec] = []

    var resolutions: [VideoSettings.Resolution] {
        VideoSettings.Resolution.allCases.filter { !(frameRates[$0] ?? []).isEmpty }
    }

    func coerce(_ requested: VideoSettings) -> VideoSettings {
        var s = requested
        let resolutions = self.resolutions
        if !resolutions.isEmpty && !resolutions.contains(s.resolution) {

            let all = VideoSettings.Resolution.allCases
            let lower = resolutions.filter { all.firstIndex(of: $0)! < all.firstIndex(of: s.resolution)! }
            s.resolution = lower.last ?? resolutions[0]
        }
        let rates = frameRates[s.resolution] ?? []
        if !rates.isEmpty && !rates.contains(s.frameRate) {
            s.frameRate = rates.filter { $0 < s.frameRate }.max() ?? rates.min()!
        }
        if !codecs.isEmpty && !codecs.contains(s.codec) {
            s.codec = codecs[0]
        }
        return s
    }

    init() {}

    init(devices: [AVCaptureDevice], output: AVCaptureMovieFileOutput, multiCam: Bool = false) {
        for resolution in VideoSettings.Resolution.allCases {
            if multiCam && resolution == .uhd4K { continue }
            let rates = VideoSettings.frameRates.filter { fps in
                devices.allSatisfy {
                    Self.bestFormat(device: $0, resolution: resolution, frameRate: fps, multiCam: multiCam) != nil
                }
            }
            if !rates.isEmpty { frameRates[resolution] = rates }
        }
        let available = Self.availableCodecTypes(output)
        codecs = VideoSettings.Codec.allCases.filter { available.contains($0.avType) }
    }

    static func availableCodecTypes(_ output: AVCaptureMovieFileOutput) -> [AVVideoCodecType] {
        #if os(iOS)
        output.availableVideoCodecTypes
        #else
        [.h264, .hevc]
        #endif
    }

    static func bestFormat(device: AVCaptureDevice,
                           resolution: VideoSettings.Resolution,
                           frameRate: Int,
                           preferNativeZoom: CGFloat? = nil,
                           multiCam: Bool = false) -> AVCaptureDevice.Format? {
        let (width, height) = resolution.dimensions
        let fps = Double(frameRate)
        let matches = device.formats.filter { format in
            let d = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard d.width == width && d.height == height else { return false }
            #if os(iOS)
            if multiCam && !format.isMultiCamSupported { return false }
            #endif
            return format.videoSupportedFrameRateRanges.contains {
                $0.maxFrameRate >= fps - 0.5 && $0.minFrameRate <= fps + 0.5
            }
        }
        let preferred: Set<FourCharCode> = [
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        ]
        var candidates = matches.filter { preferred.contains(CMFormatDescriptionGetMediaSubType($0.formatDescription)) }
        if candidates.isEmpty { candidates = matches }
        #if os(iOS)
        if let zoom = preferNativeZoom,
           let native = candidates.first(where: { $0.secondaryNativeResolutionZoomFactors.contains(zoom) }) {
            return native
        }
        #endif
        return candidates.first
    }
}
