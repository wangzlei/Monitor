import Foundation
import Network
import OSLog

private let log = Logger(subsystem: "com.wangzl.monitor", category: "remote-controller")

struct PairedCamera: Codable, Identifiable, Equatable {
    let id: String
    var name: String
    let key: Data
}

struct PairingCandidate: Identifiable {
    let id: String
    let name: String
    let endpoint: NWEndpoint
}

final class RemoteController: ObservableObject {
    enum ConnectionState: Equatable {
        case idle, connecting, connected
        case failed(String)
    }

    @Published private(set) var paired: [PairedCamera] = []

    @Published private(set) var online: Set<String> = []
    @Published private(set) var candidates: [PairingCandidate] = []
    @Published private(set) var state: ConnectionState = .idle
    @Published private(set) var status: RemoteStatus?
    @Published private(set) var thumbnail: Data?
    @Published private(set) var thumbnailDate: Date?

    private static let account = "pairedCameras"
    private let queue = DispatchQueue(label: "remote.controller")
    private var browser: NWBrowser?
    private var pairingBrowser: NWBrowser?
    private var endpoints: [String: NWEndpoint] = [:]
    private var channel: MessageChannel?
    private var selected: PairedCamera?
    private var retry: DispatchWorkItem?

    init() {
        if let data = Keychain.data(for: Self.account),
           let list = try? JSONDecoder().decode([PairedCamera].self, from: data) {
            paired = list
        }
    }

    private func savePaired() {
        if let data = try? JSONEncoder().encode(paired) {
            Keychain.set(data, for: Self.account)
        }
    }

    func start() {
        queue.async {
            guard self.browser == nil else { return }
            let browser = NWBrowser(for: .bonjour(type: RemoteService.type, domain: nil),
                                    using: Self.browseParameters())
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                guard let self else { return }
                var found: [String: NWEndpoint] = [:]
                for result in results {
                    if case .service(let name, _, _, _) = result.endpoint,
                       let parsed = RemoteService.parseServiceName(name) {
                        found[parsed.id] = result.endpoint
                    }
                }
                self.endpoints = found
                let ids = Set(found.keys)
                DispatchQueue.main.async { self.online = ids }

                if self.channel == nil, let selected = self.selected, found[selected.id] != nil {
                    self.connectOnQueue()
                }
            }
            browser.start(queue: self.queue)
            self.browser = browser
        }
    }

    func stop() {
        queue.async {
            self.browser?.cancel()
            self.browser = nil
            self.disconnectOnQueue()
        }
    }

    private static func browseParameters() -> NWParameters {
        let params = NWParameters()
        params.includePeerToPeer = true
        return params
    }

    func select(_ camera: PairedCamera?) {
        queue.async {
            self.disconnectOnQueue()
            self.selected = camera
            DispatchQueue.main.async {
                self.status = nil
                self.thumbnail = nil
                self.thumbnailDate = nil
                self.state = camera == nil ? .idle : .connecting
            }
            if camera != nil { self.connectOnQueue() }
        }
    }

    func send(_ command: RemoteCommand) {
        queue.async { self.channel?.send(.command(command)) }
    }

    private func connectOnQueue() {
        retry?.cancel()
        guard let camera = selected, channel == nil else { return }
        guard let endpoint = endpoints[camera.id] else {
            DispatchQueue.main.async { self.state = .failed("Camera not found. Make sure its app is in the foreground and it is on the same Wi-Fi or nearby.") }
            return
        }
        DispatchQueue.main.async { self.state = .connecting }
        let connection = NWConnection(to: endpoint, using: RemoteService.parameters(psk: camera.key))
        let channel = MessageChannel(connection: connection, queue: queue)
        self.channel = channel
        channel.onStateChange = { [weak self, weak channel] state in
            guard let self, let channel, channel === self.channel else { return }
            switch state {
            case .ready:
                DispatchQueue.main.async { self.state = .connected }
            case .waiting(let error), .failed(let error):
                log.error("Connection failed: \(error.localizedDescription)")
                self.channel = nil
                channel.cancel()
                DispatchQueue.main.async {
                    self.state = .failed("Unable to connect. If the camera removed its pairings, pair again.")
                }
                self.scheduleRetry()
            case .cancelled:
                if self.channel === channel { self.channel = nil }
                self.scheduleRetry()
            default:
                break
            }
        }
        channel.onMessage = { [weak self] message in
            guard let self else { return }
            switch message {
            case .status(let status):
                DispatchQueue.main.async { self.status = status }
            case .thumbnail(let jpeg):
                DispatchQueue.main.async {
                    self.thumbnail = jpeg
                    self.thumbnailDate = Date()
                }
            default:
                break
            }
        }
        channel.start()

        queue.asyncAfter(deadline: .now() + 10) { [weak self, weak channel] in
            guard let self, let channel, channel === self.channel,
                  channel.connection.state != .ready else { return }
            log.error("Connection timed out")
            self.channel = nil
            channel.cancel()
            DispatchQueue.main.async {
                self.state = .failed("Unable to connect. If the camera removed its pairings, pair again.")
            }
            self.scheduleRetry()
        }
    }

    private func scheduleRetry() {
        retry?.cancel()
        guard selected != nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.connectOnQueue() }
        retry = work
        queue.asyncAfter(deadline: .now() + 3, execute: work)
    }

    private func disconnectOnQueue() {
        retry?.cancel()
        retry = nil
        let old = channel
        channel = nil
        old?.cancel()
    }

    func startPairingBrowse() {
        queue.async {
            guard self.pairingBrowser == nil else { return }
            let browser = NWBrowser(for: .bonjour(type: RemoteService.pairingType, domain: nil),
                                    using: Self.browseParameters())
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                let list: [PairingCandidate] = results.compactMap { result in
                    guard case .service(let name, _, _, _) = result.endpoint,
                          let parsed = RemoteService.parseServiceName(name) else { return nil }
                    return PairingCandidate(id: parsed.id, name: parsed.name, endpoint: result.endpoint)
                }
                DispatchQueue.main.async { self?.candidates = list }
            }
            browser.start(queue: self.queue)
            self.pairingBrowser = browser
        }
    }

    func stopPairingBrowse() {
        queue.async {
            self.pairingBrowser?.cancel()
            self.pairingBrowser = nil
            DispatchQueue.main.async { self.candidates = [] }
        }
    }

    func pair(with candidate: PairingCandidate, code: String, completion: @escaping (String?) -> Void) {
        queue.async {
            let connection = NWConnection(to: candidate.endpoint,
                                          using: RemoteService.parameters(psk: RemoteService.pairingPSK(code: code)))
            let channel = MessageChannel(connection: connection, queue: self.queue)
            var finished = false
            let finish: (String?) -> Void = { error in
                guard !finished else { return }
                finished = true
                channel.cancel()
                DispatchQueue.main.async { completion(error) }
            }
            channel.onStateChange = { state in
                switch state {
                case .waiting, .failed, .cancelled:
                    finish("Wrong pairing code or connection failed. Check the code shown on the camera.")
                default:
                    break
                }
            }
            channel.onMessage = { [weak self] message in
                guard let self, case .pairingKey(let id, let name, let key) = message else { return }
                DispatchQueue.main.async {
                    self.paired.removeAll { $0.id == id }
                    self.paired.append(PairedCamera(id: id, name: name, key: key))
                    self.savePaired()
                }
                finish(nil)
            }
            channel.start()
            self.queue.asyncAfter(deadline: .now() + 15) { finish("Pairing timed out. Make sure the camera is still showing the pairing code.") }
        }
    }

    func forget(_ camera: PairedCamera) {
        paired.removeAll { $0.id == camera.id }
        savePaired()
    }
}
