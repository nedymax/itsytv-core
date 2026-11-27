import Foundation
import CryptoKit
import Network
import os.log

private let log = CoreLog(category: "AirPlayControl")

/// HTTP/RTSP client over a raw TCP connection to the AirPlay control port (7000).
/// Handles pair-verify, HAP encryption, RTSP SETUP/RECORD, and /feedback keep-alive.
final class AirPlayControlChannel {

    enum Error: Swift.Error, LocalizedError {
        case connectionFailed(String)
        case pairVerifyFailed(String)
        case httpError(Int, String)
        case invalidResponse
        case timeout

        var errorDescription: String? {
            switch self {
            case .connectionFailed(let m): return "AirPlay connection failed: \(m)"
            case .pairVerifyFailed(let m): return "AirPlay pair-verify failed: \(m)"
            case .httpError(let code, let msg): return "AirPlay HTTP \(code): \(msg)"
            case .invalidResponse: return "Invalid AirPlay response"
            case .timeout: return "AirPlay connection timed out"
            }
        }
    }

    private var connection: NWConnection?
    private var hapSession: HAPSession?
    private var receiveBuffer = Data()
    private var cSeq = 0
    private var feedbackTimer: DispatchSourceTimer?
    private let sessionID = UUID().uuidString.uppercased()
    private let rtspSessionID = UInt32.random(in: 1...UInt32.max)
    private let dacpID = String(format: "%016llX", UInt64.random(in: 1...UInt64.max))
    private let activeRemote = UInt32.random(in: 1...UInt32.max)
    private var host = ""
    private let ioQueue = DispatchQueue(label: "com.itsytv.core.airplay-control", qos: .userInitiated)
    private var didConnect = false

    private struct PendingRequest {
        let id = UUID()
        let data: Data
        let completion: (Result<Data, Swift.Error>) -> Void
    }

    private var requestQueue: [PendingRequest] = []
    private var activeRequest: PendingRequest?
    private var requestTimeout: DispatchWorkItem?

    /// A host that is switched off leaves `NWConnection` in `.waiting` forever.
    static let connectTimeout: TimeInterval = 10
    /// Largest response body we will buffer. Real replies are a few kilobytes.
    private static let maxBodyLength = 1024 * 1024

    var onDisconnect: ((Swift.Error?) -> Void)?

    // MARK: - Connect

    func connect(host: String, port: UInt16, completion: @escaping (Result<Void, Swift.Error>) -> Void) {
        log.info("AirPlay connecting to \(host):\(port)")
        self.host = host
        let nwHost = NWEndpoint.Host(host)
        let nwPort = NWEndpoint.Port(integerLiteral: port)
        let conn = NWConnection(host: nwHost, port: nwPort, using: .tcp)
        self.connection = conn

        // Whether `completion` has reported the outcome of connecting yet.
        // Only touched on `ioQueue`.
        var settled = false

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard !self.didConnect, !settled else { return }
                settled = true
                self.didConnect = true
                log.info("AirPlay control channel connected")
                completion(.success(()))
            case .failed(let error):
                log.error("AirPlay control channel failed: \(error.localizedDescription)")
                let wrappedError = Error.connectionFailed(error.localizedDescription)
                if self.didConnect {
                    self.onDisconnect?(wrappedError)
                } else if !settled {
                    settled = true
                    completion(.failure(wrappedError))
                }
            case .cancelled:
                if self.didConnect {
                    self.onDisconnect?(nil)
                }
            default:
                break
            }
        }

        conn.start(queue: ioQueue)

        ioQueue.asyncAfter(deadline: .now() + Self.connectTimeout) { [weak conn] in
            guard !settled else { return }
            settled = true
            log.error("AirPlay control channel timed out")
            completion(.failure(Error.timeout))
            conn?.cancel()
        }
    }

    func disconnect() {
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.stopFeedback()
            self.requestTimeout?.cancel()
            self.requestTimeout = nil
            self.activeRequest = nil
            self.requestQueue.removeAll()
            self.didConnect = false
            self.connection?.cancel()
            self.connection = nil
            self.hapSession = nil
            self.receiveBuffer = Data()
        }
    }

    // MARK: - Pair-verify

    func pairVerify(credentials: HAPCredentials, completion: @escaping (Result<AirPlayPairVerify, Swift.Error>) -> Void) {
        let verify = AirPlayPairVerify(credentials: credentials)
        let m1 = verify.makeM1()

        sendHTTPRequest(method: "POST", path: "/pair-verify", body: m1, headers: pairVerifyHeaders()) { [weak self] result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let m2Data):
                do {
                    let m3 = try verify.processM2AndMakeM3(m2Data)
                    self?.sendHTTPRequest(method: "POST", path: "/pair-verify", body: m3, headers: self?.pairVerifyHeaders() ?? [:]) { result in
                        switch result {
                        case .failure(let error):
                            completion(.failure(error))
                        case .success(let m4Data):
                            do {
                                try verify.checkM4(m4Data)
                                log.info("AirPlay pair-verify complete")
                                completion(.success(verify))
                            } catch {
                                completion(.failure(error))
                            }
                        }
                    }
                } catch {
                    completion(.failure(error))
                }
            }
        }
    }

    // MARK: - Enable encryption

    func enableEncryption(verify: AirPlayPairVerify) -> Bool {
        guard let keys = verify.deriveKeys(
            salt: "Control-Salt",
            outputInfo: "Control-Write-Encryption-Key",
            inputInfo: "Control-Read-Encryption-Key"
        ) else {
            log.error("Failed to derive control channel keys")
            return false
        }
        let session = HAPSession(outputKey: keys.output, inputKey: keys.input)
        // The session is used on `ioQueue`; install it there.
        ioQueue.sync { hapSession = session }
        log.info("AirPlay control channel encryption enabled")
        return true
    }

    // MARK: - RTSP commands

    func setupEventChannel(
        clientID: String,
        completion: @escaping (Result<UInt16, Swift.Error>) -> Void
    ) {
        let body = Self.makeEventSetupBody(clientID: clientID, sessionID: sessionID)

        sendRTSPRequest(method: "SETUP", path: rtspSessionURI, body: body, extraHeaders: [
            "Content-Type": "application/x-apple-binary-plist",
        ]) { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let responseBody):
                guard let plist = try? PropertyListSerialization.propertyList(from: responseBody, format: nil) as? [String: Any],
                      let eventPort = plist["eventPort"] as? Int,
                      let port = UInt16(exactly: eventPort) else {
                    completion(.failure(Error.invalidResponse))
                    return
                }
                log.info("AirPlay event port: \(eventPort)")
                completion(.success(port))
            }
        }
    }

    func setupDataStream(seed: UInt64, completion: @escaping (Result<UInt16, Swift.Error>) -> Void) {
        let body = try! PropertyListSerialization.data(
            fromPropertyList: [
                "streams": [[
                    "type": 130,
                    "controlType": 2,
                    "seed": Int(seed),
                    "channelID": UUID().uuidString.uppercased(),
                    "clientUUID": UUID().uuidString.uppercased(),
                    "wantsDedicatedSocket": true,
                    "clientTypeUUID": "1910A70F-DBC0-4242-AF95-115DB30604E1",
                ] as [String: Any]],
            ] as [String: Any],
            format: .binary,
            options: 0
        )

        sendRTSPRequest(method: "SETUP", path: rtspSessionURI, body: body, extraHeaders: [
            "Content-Type": "application/x-apple-binary-plist",
        ]) { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let responseBody):
                guard let plist = try? PropertyListSerialization.propertyList(from: responseBody, format: nil) as? [String: Any],
                      let streams = plist["streams"] as? [[String: Any]],
                      let first = streams.first,
                      let dataPort = first["dataPort"] as? Int,
                      let port = UInt16(exactly: dataPort) else {
                    completion(.failure(Error.invalidResponse))
                    return
                }
                log.info("AirPlay data port: \(dataPort)")
                completion(.success(port))
            }
        }
    }

    func sendRecord(completion: @escaping (Result<Void, Swift.Error>) -> Void) {
        sendRTSPRequest(method: "RECORD", path: rtspSessionURI, body: nil, extraHeaders: [:]) { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success:
                log.info("AirPlay RECORD sent")
                completion(.success(()))
            }
        }
    }

    // MARK: - Feedback keep-alive

    func startFeedback() {
        ioQueue.async { [weak self] in
            guard let self, self.connection != nil else { return }
            self.stopFeedback()
            let timer = DispatchSource.makeTimerSource(queue: self.ioQueue)
            timer.schedule(deadline: .now() + 2, repeating: 2)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.sendRTSPRequest(method: "POST", path: "/feedback", body: nil, extraHeaders: [:]) {
                    [weak self] result in
                    if case .failure(let error) = result {
                        self?.onDisconnect?(error)
                    }
                }
            }
            timer.resume()
            self.feedbackTimer = timer
            log.info("AirPlay feedback keep-alive started")
        }
    }

    private func stopFeedback() {
        feedbackTimer?.cancel()
        feedbackTimer = nil
    }

    // MARK: - HTTP request/response

    private func pairVerifyHeaders() -> [String: String] {
        [
            "User-Agent": "AirPlay/550.10",
            "Content-Type": "application/octet-stream",
            "X-Apple-HKP": "3",
        ]
    }

    private func sendHTTPRequest(
        method: String,
        path: String,
        body: Data?,
        headers: [String: String],
        completion: @escaping (Result<Data, Swift.Error>) -> Void
    ) {
        let data = Self.makeRequest(
            method: method,
            path: path,
            protocolVersion: "HTTP/1.1",
            headers: headers,
            body: body
        )
        enqueueRequest(data, completion: completion)
    }

    private func sendRTSPRequest(
        method: String,
        path: String,
        body: Data?,
        extraHeaders: [String: String],
        completion: @escaping (Result<Data, Swift.Error>) -> Void
    ) {
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.cSeq += 1
            let data = Self.makeRTSPRequest(
                method: method,
                path: path,
                cSeq: self.cSeq,
                sessionID: self.sessionID,
                dacpID: self.dacpID,
                activeRemote: self.activeRemote,
                extraHeaders: extraHeaders,
                body: body
            )
            self.enqueueRequestOnQueue(data, completion: completion)
        }
    }

    // MARK: - Raw I/O (with optional HAP encryption)

    private func enqueueRequest(
        _ data: Data,
        completion: @escaping (Result<Data, Swift.Error>) -> Void
    ) {
        ioQueue.async { [weak self] in
            self?.enqueueRequestOnQueue(data, completion: completion)
        }
    }

    private func enqueueRequestOnQueue(
        _ data: Data,
        completion: @escaping (Result<Data, Swift.Error>) -> Void
    ) {
        requestQueue.append(PendingRequest(data: data, completion: completion))
        processNextRequest()
    }

    private func processNextRequest() {
        guard activeRequest == nil, !requestQueue.isEmpty else { return }
        let request = requestQueue.removeFirst()
        activeRequest = request

        let timeout = DispatchWorkItem { [weak self] in
            self?.finishRequest(id: request.id, result: .failure(Error.timeout))
        }
        requestTimeout = timeout
        ioQueue.asyncAfter(deadline: .now() + 5, execute: timeout)

        sendRaw(request.data) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                self.finishRequest(id: request.id, result: .failure(error))
            case .success:
                self.receiveHTTPResponse { [weak self] result in
                    self?.finishRequest(id: request.id, result: result)
                }
            }
        }
    }

    private func finishRequest(id: UUID, result: Result<Data, Swift.Error>) {
        guard let request = activeRequest, request.id == id else { return }
        requestTimeout?.cancel()
        requestTimeout = nil
        activeRequest = nil
        request.completion(result)
        processNextRequest()
    }

    private func sendRaw(
        _ data: Data,
        completion: @escaping (Result<Void, Swift.Error>) -> Void
    ) {
        guard let connection else {
            completion(.failure(Error.connectionFailed("No connection")))
            return
        }

        let wireData: Data
        if let hapSession {
            do {
                wireData = try hapSession.encrypt(data)
            } catch {
                log.error("AirPlay encrypt failed: \(error.localizedDescription)")
                completion(.failure(error))
                return
            }
        } else {
            wireData = data
        }

        connection.send(content: wireData, completion: .contentProcessed { error in
            if let error {
                log.error("AirPlay send failed: \(error.localizedDescription)")
                completion(.failure(error))
            } else {
                completion(.success(()))
            }
        })
    }

    private func receiveHTTPResponse(completion: @escaping (Result<Data, Swift.Error>) -> Void) {
        receiveRaw { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let data):
                self.receiveBuffer.append(data)
                if let response = Self.parseHTTPResponse(from: &self.receiveBuffer) {
                    completion(response)
                } else {
                    // Need more data
                    self.receiveHTTPResponse(completion: completion)
                }
            }
        }
    }

    private func receiveRaw(completion: @escaping (Result<Data, Swift.Error>) -> Void) {
        guard let connection else {
            completion(.failure(Error.connectionFailed("No connection")))
            return
        }

        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, isComplete, error in
            if let error {
                completion(.failure(error))
                return
            }
            guard let content else {
                if isComplete {
                    self?.onDisconnect?(nil)
                    completion(.failure(Error.connectionFailed("Connection closed by receiver")))
                } else {
                    completion(.failure(Error.invalidResponse))
                }
                return
            }

            if let hapSession = self?.hapSession {
                do {
                    let decrypted = try hapSession.decrypt(content)
                    completion(.success(decrypted))
                } catch {
                    log.error("AirPlay decrypt failed: \(error.localizedDescription)")
                    completion(.failure(error))
                }
            } else {
                completion(.success(content))
            }
        }
    }

    // MARK: - HTTP response parsing

    /// Takes one response off the front of `receiveBuffer`. Returns nil until
    /// a whole response is buffered, and a failure for one that can never
    /// become valid, so the caller fails instead of waiting.
    static func parseHTTPResponse(from receiveBuffer: inout Data) -> Result<Data, Swift.Error>? {
        // Indexed from zero below, which a Data slice doesn't guarantee.
        if receiveBuffer.startIndex != 0 { receiveBuffer = Data(receiveBuffer) }
        guard let headerEnd = findHeaderEnd(in: receiveBuffer) else { return nil }

        let headerData = Data(receiveBuffer[..<headerEnd])
        guard let headerStr = String(data: headerData, encoding: .utf8) else {
            receiveBuffer = Data()
            return .failure(Error.invalidResponse)
        }

        let bodyStart = headerEnd + 4 // skip \r\n\r\n

        // Parse Content-Length
        var contentLength = 0
        let lines = headerStr.components(separatedBy: "\r\n")
        for line in lines {
            if line.lowercased().hasPrefix("content-length:") {
                let value = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                guard let length = Int(value), (0...maxBodyLength).contains(length) else {
                    receiveBuffer = Data()
                    return .failure(Error.invalidResponse)
                }
                contentLength = length
            }
        }

        let totalNeeded = bodyStart + contentLength
        guard receiveBuffer.count >= totalNeeded else { return nil }

        let body = Data(receiveBuffer[bodyStart..<totalNeeded])
        receiveBuffer = Data(receiveBuffer[totalNeeded...])

        guard let statusLine = lines.first else { return .failure(Error.invalidResponse) }
        let statusParts = statusLine.split(separator: " ", maxSplits: 2)
        guard statusParts.count >= 2, let statusCode = Int(statusParts[1]) else {
            return .failure(Error.invalidResponse)
        }
        guard (200..<300).contains(statusCode) else {
            let reason = statusParts.count > 2 ? String(statusParts[2]) : "Unknown error"
            log.error("AirPlay response rejected: \(statusCode) \(reason)")
            return .failure(Error.httpError(statusCode, reason))
        }
        return .success(body)
    }

    // MARK: - Request construction

    static func makeEventSetupBody(clientID: String, sessionID: String) -> Data {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let osVersion = "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        let deviceID = stableDeviceID(for: clientID)

        #if os(macOS)
        let osName = "macOS"
        let model = "Mac"
        #else
        let osName = "iPhone OS"
        let model = "iPhone"
        #endif

        let payload: [String: Any] = [
            "isRemoteControlOnly": true,
            "osName": osName,
            "sourceVersion": "550.10",
            "timingProtocol": "None",
            "model": model,
            "deviceID": deviceID,
            "osVersion": osVersion,
            "osBuildVersion": osVersion,
            "macAddress": deviceID,
            "sessionUUID": sessionID,
            "name": "itsytv",
        ]
        return try! PropertyListSerialization.data(
            fromPropertyList: payload,
            format: .binary,
            options: 0
        )
    }

    static func makeRequest(
        method: String,
        path: String,
        protocolVersion: String,
        headers: [String: String],
        body: Data?
    ) -> Data {
        var request = "\(method) \(path) \(protocolVersion)\r\n"
        for key in headers.keys.sorted() {
            request += "\(key): \(headers[key]!)\r\n"
        }
        if let body {
            request += "Content-Length: \(body.count)\r\n"
        }
        request += "\r\n"

        var data = Data(request.utf8)
        if let body {
            data.append(body)
        }
        return data
    }

    static func makeRTSPRequest(
        method: String,
        path: String,
        cSeq: Int,
        sessionID: String,
        dacpID: String,
        activeRemote: UInt32,
        extraHeaders: [String: String],
        body: Data?
    ) -> Data {
        var headers = extraHeaders
        headers["CSeq"] = String(cSeq)
        headers["User-Agent"] = "AirPlay/550.10"
        headers["X-Apple-Session-ID"] = sessionID
        headers["DACP-ID"] = dacpID
        headers["Active-Remote"] = String(activeRemote)
        return makeRequest(
            method: method,
            path: path,
            protocolVersion: "RTSP/1.0",
            headers: headers,
            body: body
        )
    }

    private static func stableDeviceID(for clientID: String) -> String {
        var bytes = Array(SHA256.hash(data: Data(clientID.utf8)).prefix(6))
        bytes[0] = (bytes[0] | 0x02) & 0xFE
        return bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    private var rtspSessionURI: String {
        "rtsp://\(host)/\(rtspSessionID)"
    }

    private static func findHeaderEnd(in data: Data) -> Int? {
        let pattern: [UInt8] = [0x0D, 0x0A, 0x0D, 0x0A] // \r\n\r\n
        guard data.count >= 4 else { return nil }
        for i in 0..<(data.count - 3) {
            if data[data.startIndex + i] == pattern[0]
                && data[data.startIndex + i + 1] == pattern[1]
                && data[data.startIndex + i + 2] == pattern[2]
                && data[data.startIndex + i + 3] == pattern[3] {
                return i
            }
        }
        return nil
    }
}
