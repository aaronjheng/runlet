import Foundation
import Network
import Synchronization

nonisolated final class RedisClient: Sendable {
    struct State: Sendable {
        var connection: NWConnection?
        var pendingCompletions: [PendingResponse] = []
        /// Head index into `pendingCompletions`. Replies are consumed FIFO and
        /// `removeFirst()` on every reply was an O(pending) memmove per
        /// message (~125k shifts per 500-command pipeline); the consumed
        /// prefix is reclaimed in bulk by `dequeueResponse()`.
        var pendingHead = 0
        var parser = RESPParser()
        var isConnected = false
        var lastError: String?
        var negotiatedProtocolVersion: RESPProtocolVersion = .resp2
        var serverCapabilities: [String: RESPValue] = [:]
        var protocolFallbackReason: String?
        var pushHandler: (@Sendable (RESPValue) -> Void)?
        var handshakeTask: Task<Void, Never>?
        /// True once `startMonitoring()` has put this dedicated connection into
        /// MONITOR mode. Unsolicited responses are then MONITOR output lines
        /// routed to `monitorContinuation` instead of being dropped.
        var isMonitoring = false
        var monitorContinuation: AsyncThrowingStream<String, any Error>.Continuation?
        /// True once `startPubSub()` has put this dedicated connection into
        /// subscribe mode. Unsolicited responses are then pub/sub message
        /// arrays routed to `pubSubContinuation` instead of being dropped.
        var isPubSub = false
        var pubSubContinuation: AsyncThrowingStream<RedisPubSubPush, any Error>.Continuation?
    }

    let state = Mutex(State())
    /// NWConnection's callback queue: receive-loop reads and send bookkeeping
    /// run here in FIFO order. Every piece of client state is `Mutex`-guarded,
    /// so teardown and cancellation never need to hop onto this queue.
    let queue = DispatchQueue(label: "redis.client.queue")
    let tlsValidationQueue = DispatchQueue(label: "redis.client.tls-validation")

    var isConnected: Bool {
        state.withLock { $0.isConnected }
    }

    var lastError: String? {
        state.withLock { $0.lastError }
    }

    let host: String
    let port: UInt16
    let username: String?
    let password: String?
    let tlsEnabled: Bool
    let verifyServerCertificate: Bool
    let caCertificatePath: String
    let clientCertificatePath: String
    let clientKeyPath: String
    let preferredProtocolVersion: RESPProtocolVersion
    let connectionTimeout: TimeInterval
    /// Per-command timeout (not applied to blocking commands like BLPOP).
    let commandTimeout: TimeInterval

    /// Client TLS identity (certificate + private key), assembled in memory.
    /// Retained for the connection's lifetime and released on disconnect.
    let clientIdentityBundle = Mutex<LoadedClientIdentity?>(nil)

    var negotiatedProtocolVersion: RESPProtocolVersion {
        get { state.withLock { $0.negotiatedProtocolVersion } }
        set { state.withLock { $0.negotiatedProtocolVersion = newValue } }
    }

    var serverCapabilities: [String: RESPValue] {
        get { state.withLock { $0.serverCapabilities } }
        set { state.withLock { $0.serverCapabilities = newValue } }
    }

    var protocolFallbackReason: String? {
        get { state.withLock { $0.protocolFallbackReason } }
        set { state.withLock { $0.protocolFallbackReason = newValue } }
    }

    init(
        host: String,
        port: UInt16,
        username: String? = nil,
        password: String? = nil,
        tlsEnabled: Bool = false,
        verifyServerCertificate: Bool = true,
        caCertificatePath: String = "",
        clientCertificatePath: String = "",
        clientKeyPath: String = "",
        preferredProtocolVersion: RESPProtocolVersion = .resp3,
        connectionTimeout: TimeInterval = 10,
        commandTimeout: TimeInterval = 30
    ) {
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.tlsEnabled = tlsEnabled
        self.verifyServerCertificate = verifyServerCertificate
        self.caCertificatePath = caCertificatePath
        self.clientCertificatePath = clientCertificatePath
        self.clientKeyPath = clientKeyPath
        self.preferredProtocolVersion = preferredProtocolVersion
        self.connectionTimeout = connectionTimeout
        self.commandTimeout = commandTimeout
    }

    deinit {
        disconnect(publishState: false)
    }
}
