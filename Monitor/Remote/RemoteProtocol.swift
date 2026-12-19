import CryptoKit
import Foundation
import Network

enum RemoteService {

    static let type = "_monitor._tcp"

    static let pairingType = "_monitorpair._tcp"
    static let pskIdentity = "Monitor"

    static let maxFrameSize = 2 * 1024 * 1024

    static func parameters(psk: Data) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let key = SymmetricKey(data: psk)
        let derived = Data(HMAC<SHA256>.authenticationCode(for: Data(pskIdentity.utf8), using: key))
        let pskData = derived.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data(pskIdentity.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(tls.securityProtocolOptions,
                                                pskData as __DispatchData,
                                                identity as __DispatchData)
        sec_protocol_options_append_tls_ciphersuite(
            tls.securityProtocolOptions,
            tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)

        sec_protocol_options_set_tls_resumption_enabled(tls.securityProtocolOptions, false)
        sec_protocol_options_set_tls_tickets_enabled(tls.securityProtocolOptions, false)

        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 2

        let params = NWParameters(tls: tls, tcp: tcp)
        params.includePeerToPeer = true
        return params
    }

    static func pairingPSK(code: String) -> Data {
        Data(SHA256.hash(data: Data("Monitor-pair-\(code)".utf8)))
    }

    static func serviceName(name: String, id: String) -> String { "\(name)#\(id)" }

    static func parseServiceName(_ serviceName: String) -> (name: String, id: String)? {
        guard let hash = serviceName.lastIndex(of: "#") else { return nil }
        let id = String(serviceName[serviceName.index(after: hash)...])
        guard !id.isEmpty else { return nil }
        return (String(serviceName[..<hash]), id)
    }
}

struct RemoteStatus: Codable, Equatable {
    var cameraName: String
    var isRecording: Bool
    var recordingStart: Date?
    var summary: String
    var lenses: [String]
    var currentLens: String?
    var canSwitchLens: Bool
    var freeBytes: Int64

    var battery: Double
    var isCharging: Bool
    var isThermalLimited: Bool
    var thumbnailsSupported: Bool
}

enum RemoteCommand: Codable {
    case startRecording
    case stopRecording
    case selectLens(String)
}

enum RemoteMessage: Codable {
    case status(RemoteStatus)
    case thumbnail(Data)
    case command(RemoteCommand)
    case pairingKey(cameraID: String, name: String, key: Data)
}

final class MessageChannel {
    let connection: NWConnection
    var onMessage: ((RemoteMessage) -> Void)?
    var onStateChange: ((NWConnection.State) -> Void)?
    private var buffer = Data()
    private let queue: DispatchQueue

    private(set) var isSendingThumbnail = false

    init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in self?.onStateChange?(state) }
        connection.start(queue: queue)
        receive()
    }

    func cancel() {
        connection.cancel()
    }

    func send(_ message: RemoteMessage, completion: (() -> Void)? = nil) {
        guard let body = try? JSONEncoder().encode(message) else { return }
        var length = UInt32(body.count).bigEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(body)
        if case .thumbnail = message { isSendingThumbnail = true }
        connection.send(content: frame, completion: .contentProcessed { [weak self] _ in
            if case .thumbnail = message { self?.isSendingThumbnail = false }
            completion?()
        })
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                self.parseFrames()
            }
            if isComplete || error != nil {
                self.connection.cancel()
                return
            }
            self.receive()
        }
    }

    private func parseFrames() {
        while buffer.count >= 4 {
            let start = buffer.startIndex
            let length = buffer[start..<start + 4].reduce(0) { Int($0) << 8 | Int($1) }
            guard length <= RemoteService.maxFrameSize else {
                buffer.removeAll()
                connection.cancel()
                return
            }
            guard buffer.count >= 4 + length else { return }
            let body = buffer.subdata(in: start + 4..<start + 4 + length)
            buffer.removeSubrange(start..<start + 4 + length)
            if let message = try? JSONDecoder().decode(RemoteMessage.self, from: body) {
                onMessage?(message)
            }
        }
    }
}

enum Keychain {
    private static let service = "com.wangzl.monitor.remote"

    static func data(for account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    static func set(_ data: Data, for account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func randomKey() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }
}
