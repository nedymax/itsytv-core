import Foundation
import Network
import os.log

private let log = CoreLog(category: "Connection")

/// Manages a TCP connection to an Apple TV's Companion Link service.
/// Handles frame parsing, encryption, and request/response correlation.
///
/// Not thread-safe: everything, including the callbacks, runs on `CoreQueue.io`.
/// The send nonce must advance in the same order frames hit the wire, so
/// sending from several threads would desync the session.
final class CompanionConnection {
    private var connection: NWConnection?
    private var buffer = Data()
    private var crypto: CompanionCrypto?
    private var nextXID: Int64
    private var pendingResponses: [Int64: (OPACK.Value) -> Void] = [:]
    private var pendingResponseTimeouts: [Int64: DispatchWorkItem] = [:]
    private var keepAliveTimer: DispatchSourceTimer?
    /// Set once `onDisconnect` has fired or `disconnect()` was called, so the
    /// owner hears about a given link going away at most once.
    private var isClosed = false
    /// Frames in a row that failed to authenticate. One stray frame is simply
    /// dropped; a run of them means the session keys no longer line up.
    private var decryptFailures = 0
    private static let maxDecryptFailures = 3
    private static let responseTimeout: TimeInterval = 10
    var touchBaseTimestamp: TimeInterval = 0

    var onFrame: ((CompanionFrame) -> Void)?
    var onConnect: (() -> Void)?
    var onDisconnect: ((Swift.Error?) -> Void)?
    var onLocalNetworkDenied: (() -> Void)?

    init() {
        nextXID = Int64.random(in: 1...10000)
    }

    static func isLocalNetworkDenied(
        _ error: NWError,
        unsatisfiedReason: NWPath.UnsatisfiedReason?
    ) -> Bool {
        if case .localNetworkDenied? = unsatisfiedReason { return true }
        if case .dns(let code) = error, code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) {
            return true
        }
        return false
    }

    func connect(to endpoint: NWEndpoint) {
        let connection = NWConnection(to: endpoint, using: .tcp)

        connection.stateUpdateHandler = { [weak self, weak connection] state in
            switch state {
            case .ready:
                log.info("Connection ready")
                self?.onConnect?()
                self?.startReceiving()
            case .waiting(let error):
                guard Self.isLocalNetworkDenied(
                    error,
                    unsatisfiedReason: connection?.currentPath?.unsatisfiedReason
                ) else { return }
                log.warning("Local network access denied – waiting for the user to allow it")
                self?.onLocalNetworkDenied?()
            case .failed(let error):
                self?.close(notifying: error)
            case .cancelled:
                self?.close(notifying: nil)
            default:
                break
            }
        }

        connection.start(queue: CoreQueue.io)
        self.connection = connection
    }

    func connect(host: String, port: UInt16) {
        let endpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port)!
        )
        connect(to: endpoint)
    }

    func connectToService(name: String) {
        let endpoint = NWEndpoint.service(
            name: name,
            type: "_companion-link._tcp",
            domain: "local.",
            interface: nil
        )
        connect(to: endpoint)
    }

    /// Tear the link down on our side. Does not call `onDisconnect`.
    func disconnect() {
        isClosed = true
        teardown()
    }

    /// The link went away underneath us: release it and tell the owner, once.
    private func close(notifying error: Swift.Error?) {
        guard !isClosed else { return }
        isClosed = true
        teardown()
        onDisconnect?(error)
    }

    private func teardown() {
        stopKeepAlive()
        connection?.cancel()
        connection = nil
        crypto = nil
        buffer = Data()
        pendingResponses.removeAll()
        pendingResponseTimeouts.values.forEach { $0.cancel() }
        pendingResponseTimeouts.removeAll()
    }

    func enableEncryption(_ crypto: CompanionCrypto) {
        self.crypto = crypto
    }

    /// Start sending periodic NoOp frames to keep the connection alive.
    func startKeepAlive(interval: TimeInterval = 30) {
        stopKeepAlive()
        let timer = DispatchSource.makeTimerSource(queue: CoreQueue.io)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self, self.connection != nil else { return }
            log.debug("Sending keep-alive NoOp")
            self.send(frame: CompanionFrame(type: .noOp, payload: Data()))
        }
        timer.resume()
        keepAliveTimer = timer
    }

    func stopKeepAlive() {
        keepAliveTimer?.cancel()
        keepAliveTimer = nil
    }

    /// Send a raw frame. If encryption is active, encrypts the payload.
    func send(frame: CompanionFrame, completion: ((Swift.Error?) -> Void)? = nil) {
        var wireData: Data

        if let crypto, !frame.payload.isEmpty {
            // Build header with encrypted payload length (includes 16-byte tag)
            let encryptedLength = frame.payload.count + 16
            var header = Data(capacity: CompanionFrame.headerLength)
            header.append(frame.type.rawValue)
            header.append(UInt8((encryptedLength >> 16) & 0xFF))
            header.append(UInt8((encryptedLength >> 8) & 0xFF))
            header.append(UInt8(encryptedLength & 0xFF))

            do {
                let encrypted = try crypto.encrypt(frame.payload, aad: header)
                wireData = header + encrypted
            } catch {
                completion?(error)
                return
            }
        } else {
            wireData = frame.serialize()
        }

        connection?.send(content: wireData, completion: .contentProcessed { error in
            completion?(error)
        })
    }

    /// Send an OPACK command as an encrypted (or unencrypted) frame.
    func sendCommand(_ payload: OPACK.Value, completion: ((Swift.Error?) -> Void)? = nil) {
        let data = OPACK.pack(payload)
        let frameType: CompanionFrameType = crypto != nil ? .opackEncrypted : .opackUnencrypted
        send(frame: CompanionFrame(type: frameType, payload: data), completion: completion)
    }

    /// Send a request (type=2) with an auto-incrementing XID. Returns the XID used.
    @discardableResult
    func sendRequest(
        eventName: String? = nil,
        content: OPACK.Value? = nil,
        responseHandler: ((OPACK.Value) -> Void)? = nil,
        completion: ((Swift.Error?) -> Void)? = nil
    ) -> Int64 {
        let xid = nextXID
        nextXID += 1

        if let responseHandler {
            pendingResponses[xid] = responseHandler
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, let handler = self.pendingResponses.removeValue(forKey: xid) else { return }
                self.pendingResponseTimeouts.removeValue(forKey: xid)
                log.warning("Companion response timed out for xid=\(xid)")
                handler(.null)
            }
            pendingResponseTimeouts[xid] = timeout
            CoreQueue.io.asyncAfter(deadline: .now() + Self.responseTimeout, execute: timeout)
        }

        var pairs: [(String, OPACK.Value)] = [
            ("_t", .int(CompanionMessageType.request.rawValue)),
            ("_x", .int(xid)),
        ]
        if let eventName {
            pairs.append(("_i", .string(eventName)))
        }
        if let content {
            pairs.append(("_c", content))
        }

        sendCommand(.dictionary(pairs), completion: completion)
        return xid
    }

    /// Dispatch a response to its pending handler. Returns true if a handler was found.
    @discardableResult
    func dispatchResponse(xid: Int64, message: OPACK.Value) -> Bool {
        guard let handler = pendingResponses.removeValue(forKey: xid) else {
            log.debug("No pending handler for xid=\(xid) (pending: \(self.pendingResponses.keys.sorted()))")
            return false
        }
        pendingResponseTimeouts.removeValue(forKey: xid)?.cancel()
        log.debug("Dispatching response for xid=\(xid)")
        handler(message)
        return true
    }

    /// Send an event (type=1).
    func sendEvent(name: String, content: OPACK.Value? = nil, completion: ((Swift.Error?) -> Void)? = nil) {
        var pairs: [(String, OPACK.Value)] = [
            ("_t", .int(CompanionMessageType.event.rawValue)),
            ("_i", .string(name)),
        ]
        if let content {
            pairs.append(("_c", content))
        }
        sendCommand(.dictionary(pairs), completion: completion)
    }

    // MARK: - Receiving

    private func startReceiving() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, isComplete, error in
            guard let self, !self.isClosed else { return }
            if let content {
                log.debug("Received \(content.count) bytes on wire (buffer was \(self.buffer.count) bytes)")
                self.receive(content)
                guard !self.isClosed else { return }
            }
            if isComplete {
                log.info("Connection complete (EOF)")
                self.close(notifying: nil)
            } else if let error {
                log.error("Connection error: \(error.localizedDescription)")
                self.close(notifying: error)
            } else {
                self.startReceiving()
            }
        }
    }

    /// Feed bytes off the wire into the frame parser.
    func receive(_ data: Data) {
        buffer.append(data)
        processBuffer()
    }

    private func processBuffer() {
        while buffer.count >= CompanionFrame.headerLength {
            let payloadLength = Int(buffer[1]) << 16 | Int(buffer[2]) << 8 | Int(buffer[3])
            guard CompanionFrame.isValidPayloadLength(payloadLength) else {
                log.error("Companion frame exceeds maximum payload size: \(payloadLength)")
                close(notifying: CompanionConnectionError.frameTooLarge)
                return
            }

            guard let (frame, consumed) = CompanionFrame.parse(from: buffer) else { return }
            buffer = Data(buffer.dropFirst(consumed))

            var processed = frame

            // Once the session keys are in place the Apple TV encrypts every
            // frame that carries a payload, whatever its type. A frame that
            // doesn't authenticate was not sent by it and is never handed on.
            if let crypto, !frame.payload.isEmpty {
                do {
                    let decrypted = try crypto.decrypt(frame.payload, aad: frame.header)
                    processed = CompanionFrame(type: frame.type, payload: decrypted)
                    decryptFailures = 0
                } catch {
                    decryptFailures += 1
                    log.error("Dropping frame that failed to decrypt: \(error.localizedDescription)")
                    if decryptFailures >= Self.maxDecryptFailures {
                        log.error("Session keys out of step, closing link")
                        close(notifying: error)
                        return
                    }
                    continue
                }
            }

            onFrame?(processed)
            // The frame handler may have torn the link down.
            guard !isClosed else { return }
        }
    }
}

private enum CompanionConnectionError: Swift.Error, LocalizedError {
    case frameTooLarge

    var errorDescription: String? {
        "Companion frame is too large"
    }
}
