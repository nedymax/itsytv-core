import Foundation
import Network
import os.log

private let log = CoreLog(category: "HAPChannel")

/// Base class for HAP-encrypted TCP channels (event channel, data stream channel).
/// Handles TCP connect + HAP session encryption for all data.
class HAPChannel {
    private var connection: NWConnection?
    private var hapSession: HAPSession?
    private var receiveLoop = false
    private var didConnect = false
    private var didDisconnect = false
    private let ioQueue = DispatchQueue(label: "com.itsytv.core.hap-channel", qos: .userInitiated)

    var onData: ((Data) -> Void)?
    var onDisconnect: ((Swift.Error?) -> Void)?

    // MARK: - Connect

    func connect(
        host: String,
        port: UInt16,
        outputKey: Data,
        inputKey: Data,
        completion: @escaping (Result<Void, Swift.Error>) -> Void
    ) {
        log.info("HAPChannel connecting to \(host):\(port)")
        let nwHost = NWEndpoint.Host(host)
        let nwPort = NWEndpoint.Port(integerLiteral: port)
        let conn = NWConnection(host: nwHost, port: nwPort, using: .tcp)
        self.connection = conn
        self.hapSession = HAPSession(outputKey: outputKey, inputKey: inputKey)

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard !self.didConnect, !self.didDisconnect else { return }
                self.didConnect = true
                log.info("HAPChannel connected")
                self.startReceiving()
                completion(.success(()))
            case .failed(let error):
                log.error("HAPChannel failed: \(error.localizedDescription)")
                if self.didConnect {
                    self.notifyDisconnect(error)
                } else if !self.didDisconnect {
                    self.didDisconnect = true
                    completion(.failure(error))
                }
            case .cancelled:
                if self.didConnect {
                    self.notifyDisconnect(nil)
                }
            default:
                break
            }
        }

        conn.start(queue: ioQueue)

        // A host that is switched off leaves the connection waiting forever.
        ioQueue.asyncAfter(deadline: .now() + AirPlayControlChannel.connectTimeout) { [weak self, weak conn] in
            guard let self, !self.didConnect, !self.didDisconnect else { return }
            self.didDisconnect = true
            log.error("HAPChannel connect timed out")
            completion(.failure(AirPlayControlChannel.Error.timeout))
            conn?.cancel()
        }
    }

    func disconnect() {
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.didDisconnect = true
            self.receiveLoop = false
            self.connection?.cancel()
            self.connection = nil
            self.hapSession = nil
        }
    }

    // MARK: - Send

    func send(_ data: Data) {
        ioQueue.async { [weak self] in
            guard let self, let connection = self.connection, let hapSession = self.hapSession else { return }
            do {
                let encrypted = try hapSession.encrypt(data)
                log.info("HAPChannel sending \(data.count) plain → \(encrypted.count) encrypted bytes")
                connection.send(content: encrypted, completion: .contentProcessed { [weak self] error in
                    if let error {
                        log.error("HAPChannel send failed: \(error.localizedDescription)")
                        self?.notifyDisconnect(error)
                    }
                })
            } catch {
                log.error("HAPChannel encrypt failed: \(error.localizedDescription)")
                self.notifyDisconnect(error)
            }
        }
    }

    // MARK: - Receive

    private func startReceiving() {
        receiveLoop = true
        receiveNext()
    }

    private func receiveNext() {
        guard receiveLoop, let connection else { return }

        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, isComplete, error in
            guard let self else { return }

            if let content {
                log.info("HAPChannel received \(content.count) raw bytes, isComplete=\(isComplete)")
                if let hapSession = self.hapSession {
                    do {
                        let decrypted = try hapSession.decrypt(content)
                        if !decrypted.isEmpty {
                            log.info("HAPChannel decrypted \(decrypted.count) bytes")
                            self.onData?(decrypted)
                        }
                    } catch {
                        log.error("HAPChannel decrypt failed: \(error.localizedDescription)")
                        self.notifyDisconnect(error)
                        return
                    }
                }
            } else {
                log.info("HAPChannel receive: no content, isComplete=\(isComplete), error=\(error?.localizedDescription ?? "nil")")
            }

            if isComplete {
                log.info("HAPChannel connection complete (remote closed)")
                self.notifyDisconnect(nil)
            } else if let error {
                log.error("HAPChannel receive error: \(error.localizedDescription)")
                self.notifyDisconnect(error)
            } else {
                self.receiveNext()
            }
        }
    }

    private func notifyDisconnect(_ error: Swift.Error?) {
        guard !didDisconnect else { return }
        didDisconnect = true
        receiveLoop = false
        onDisconnect?(error)
    }
}
