import Foundation
import Network
import OSLog

private let log = Logger(subsystem: "com.wangzl.monitor", category: "remote-server")

final class RemoteServer: ObservableObject {

    @Published private(set) var connectedCount = 0

    @Published private(set) var pairingCode: String?

    @Published var pairingSucceeded = false
    @Published private(set) var lastError: String?
    @Published var cameraName: String {
        didSet {
            UserDefaults.standard.set(cameraName, forKey: "remoteCameraName")
            queue.async { self.restartListener() }
        }
    }
    let cameraID: String

    var statusProvider: (() -> RemoteStatus)?
    var onCommand: ((RemoteCommand) -> Void)?

    private static let maxClients = 4
    private static let keyAccount = "cameraKey"

    private let queue = DispatchQueue(label: "remote.server")
    private var listener: NWListener?
    private var pairingListener: NWListener?
    private var channels: [ObjectIdentifier: MessageChannel] = [:]
    private var pairingTimeout: DispatchWorkItem?

    private var pairingFailures = 0
    private static let maxPairingFailures = 5
    private var statusTimer: Timer?
    private var lastSentStatus: RemoteStatus?
    private var running = false

    private let clientLock = NSLock()
    private var clientCount = 0

    var hasClients: Bool {
        clientLock.lock(); defer { clientLock.unlock() }
        return clientCount > 0
    }

    init() {
        if let id = UserDefaults.standard.string(forKey: "remoteCameraID") {
            cameraID = id
        } else {
            cameraID = String(UUID().uuidString.prefix(8))
            UserDefaults.standard.set(cameraID, forKey: "remoteCameraID")
        }
        cameraName = UserDefaults.standard.string(forKey: "remoteCameraName") ?? "Camera-\(cameraID.prefix(4))"
    }

    func start() {

        var ticks = 0
        statusTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, let status = self.statusProvider?() else { return }
            ticks += 1
            let force = ticks % 10 == 0
            self.queue.async {
                guard force || status != self.lastSentStatus else { return }
                self.lastSentStatus = status
                self.channels.values.forEach { $0.send(.status(status)) }
            }
        }
        queue.async {
            self.running = true
            self.restartListener()
        }
    }

    func stop() {
        statusTimer?.invalidate()
        statusTimer = nil
        queue.async {
            self.running = false
            self.listener?.cancel()
            self.listener = nil
            self.stopPairingOnQueue()
            self.channels.values.forEach { $0.cancel() }
            self.channels.removeAll()
            self.updateClientCount()
        }
    }

    private func longTermKey() -> Data {
        if let key = Keychain.data(for: Self.keyAccount) { return key }
        let key = Keychain.randomKey()
        Keychain.set(key, for: Self.keyAccount)
        return key
    }

    private func restartListener() {
        listener?.cancel()
        listener = nil
        guard running else { return }
        do {
            let listener = try NWListener(using: RemoteService.parameters(psk: longTermKey()))
            listener.service = NWListener.Service(name: currentServiceName(), type: RemoteService.type)
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    log.info("Remote service started")
                    DispatchQueue.main.async { self.lastError = nil }
                case .failed(let error):
                    log.error("Remote service failed: \(error.localizedDescription), retrying in 5 seconds")
                    DispatchQueue.main.async { self.lastError = "Remote service failed to start: \(error.localizedDescription)" }
                    self.queue.asyncAfter(deadline: .now() + 5) { self.restartListener() }
                default:
                    break
                }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            log.error("Unable to create remote service: \(error.localizedDescription)")
        }
    }

    private func currentServiceName() -> String {

        let name = UserDefaults.standard.string(forKey: "remoteCameraName") ?? "Camera-\(cameraID.prefix(4))"
        return RemoteService.serviceName(name: name, id: cameraID)
    }

    private func accept(_ connection: NWConnection) {
        guard channels.count < Self.maxClients else {
            connection.cancel()
            return
        }
        let channel = MessageChannel(connection: connection, queue: queue)
        let id = ObjectIdentifier(channel)
        channels[id] = channel
        channel.onStateChange = { [weak self, weak channel] state in
            guard let self, let channel else { return }
            switch state {
            case .ready:
                log.info("Controller connected")
                self.updateClientCount()

                DispatchQueue.main.async {
                    guard let status = self.statusProvider?() else { return }
                    self.queue.async { channel.send(.status(status)) }
                }
            case .failed, .cancelled:
                self.channels[id] = nil
                self.updateClientCount()
            case .waiting:
                channel.cancel()
            default:
                break
            }
        }
        channel.onMessage = { [weak self] message in

            guard case .command(let command) = message else { return }
            DispatchQueue.main.async { self?.onCommand?(command) }
        }
        channel.start()
    }

    private func updateClientCount() {
        let count = channels.values.filter { $0.connection.state == .ready }.count
        clientLock.lock(); clientCount = count; clientLock.unlock()
        DispatchQueue.main.async { self.connectedCount = count }
    }

    func broadcastThumbnail(_ jpeg: Data) {
        queue.async {
            for channel in self.channels.values where channel.connection.state == .ready && !channel.isSendingThumbnail {
                channel.send(.thumbnail(jpeg))
            }
        }
    }

    func startPairing() {
        let code = String(format: "%06d", Int.random(in: 0...999_999))
        pairingCode = code
        pairingSucceeded = false
        queue.async { self.startPairingOnQueue(code: code) }
    }

    func cancelPairing() {
        pairingCode = nil
        queue.async { self.stopPairingOnQueue() }
    }

    private func startPairingOnQueue(code: String) {
        stopPairingOnQueue()
        pairingFailures = 0
        do {
            let listener = try NWListener(using: RemoteService.parameters(psk: RemoteService.pairingPSK(code: code)))
            listener.service = NWListener.Service(name: currentServiceName(), type: RemoteService.pairingType)
            listener.newConnectionHandler = { [weak self] connection in self?.acceptPairing(connection) }
            listener.start(queue: queue)
            pairingListener = listener
            let timeout = DispatchWorkItem { [weak self] in
                self?.stopPairingOnQueue()
                DispatchQueue.main.async { self?.pairingCode = nil }
            }
            pairingTimeout = timeout
            queue.asyncAfter(deadline: .now() + 120, execute: timeout)
            log.info("Pairing mode started")
        } catch {
            log.error("Unable to start pairing: \(error.localizedDescription)")
            DispatchQueue.main.async { self.pairingCode = nil }
        }
    }

    private func stopPairingOnQueue() {
        pairingTimeout?.cancel()
        pairingTimeout = nil
        pairingListener?.cancel()
        pairingListener = nil
    }

    private func acceptPairing(_ connection: NWConnection) {
        let channel = MessageChannel(connection: connection, queue: queue)
        let key = longTermKey()
        let name = currentServiceName()
        let displayName = RemoteService.parseServiceName(name)?.name ?? name

        var becameReady = false
        var counted = false
        channel.onStateChange = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                becameReady = true
                channel.send(.pairingKey(cameraID: self.cameraID, name: displayName, key: key)) {
                    self.queue.asyncAfter(deadline: .now() + 1) { channel.cancel() }
                }
                self.stopPairingOnQueue()
                log.info("Paired successfully")
                DispatchQueue.main.async {
                    self.pairingCode = nil
                    self.pairingSucceeded = true
                }
            case .waiting, .failed, .cancelled:
                channel.cancel()
                guard !becameReady, !counted else { return }
                counted = true
                self.pairingFailures += 1
                if self.pairingFailures >= Self.maxPairingFailures, self.pairingListener != nil {
                    self.stopPairingOnQueue()
                    log.error("Too many wrong pairing codes, pairing closed")
                    DispatchQueue.main.async {
                        self.pairingCode = nil
                        self.lastError = "Too many wrong pairing codes. Pairing was closed; start pairing again."
                    }
                }
            default:
                break
            }
        }
        channel.start()
    }

    func resetPairings() {
        queue.async {
            Keychain.set(Keychain.randomKey(), for: Self.keyAccount)
            self.channels.values.forEach { $0.cancel() }
            self.channels.removeAll()
            self.updateClientCount()
            self.restartListener()
            log.info("All pairings removed")
        }
    }
}
