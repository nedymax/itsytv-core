import Foundation
import CoreGraphics
import CryptoKit
import os.log

private let log = CoreLog(category: "Manager")

enum TouchMotionProfile {
    static let touchpadSize: Double = 1000
    static let center: Double = touchpadSize / 2
    static let defaultReferenceSize = CGSize(width: 200, height: 200)
    static let sampleInterval: TimeInterval = 1.0 / 60.0
    static let inertiaProjectionTime: CGFloat = 0.075
    static let inertiaMaxDistanceRatio: CGFloat = 0.9
    static let inertiaMinimumVelocity: CGFloat = 120
    static let inertiaSteps = 8

    static func sanitizeReferenceSize(_ referenceSize: CGSize) -> CGSize {
        CGSize(
            width: referenceSize.width > 0 ? referenceSize.width : defaultReferenceSize.width,
            height: referenceSize.height > 0 ? referenceSize.height : defaultReferenceSize.height
        )
    }

    static func virtualDelta(for pointDelta: CGPoint, referenceSize: CGSize) -> CGPoint {
        let reference = sanitizeReferenceSize(referenceSize)
        return CGPoint(
            x: pointDelta.x * CGFloat(touchpadSize) / reference.width,
            y: pointDelta.y * CGFloat(touchpadSize) / reference.height
        )
    }

    static func inertiaVirtualDeltas(for velocity: CGPoint, referenceSize: CGSize) -> [CGPoint] {
        guard hypot(velocity.x, velocity.y) >= inertiaMinimumVelocity else { return [] }

        let reference = sanitizeReferenceSize(referenceSize)
        let projectedPointDelta = CGPoint(
            x: clamp(
                velocity.x * inertiaProjectionTime,
                min: -reference.width * inertiaMaxDistanceRatio,
                max: reference.width * inertiaMaxDistanceRatio
            ),
            y: clamp(
                velocity.y * inertiaProjectionTime,
                min: -reference.height * inertiaMaxDistanceRatio,
                max: reference.height * inertiaMaxDistanceRatio
            )
        )

        var previous = CGPoint.zero
        var deltas: [CGPoint] = []
        deltas.reserveCapacity(inertiaSteps)

        for step in 1...inertiaSteps {
            let progress = CGFloat(step) / CGFloat(inertiaSteps)
            let eased = 1 - (1 - progress) * (1 - progress)
            let current = CGPoint(
                x: projectedPointDelta.x * eased,
                y: projectedPointDelta.y * eased
            )
            deltas.append(
                virtualDelta(
                    for: CGPoint(x: current.x - previous.x, y: current.y - previous.y),
                    referenceSize: reference
                )
            )
            previous = current
        }

        return deltas
    }

    private static func clamp(_ value: CGFloat, min minValue: CGFloat, max maxValue: CGFloat) -> CGFloat {
        Swift.max(minValue, Swift.min(maxValue, value))
    }
}

/// Orchestrates the full lifecycle of connecting to an Apple TV:
/// discovery -> pair-setup (if needed) -> pair-verify -> encrypted commands.
///
/// Use from the main thread. All protocol callbacks arrive there too (`CoreQueue`),
/// so nothing in here needs a lock.
@Observable
public final class AppleTVManager {
    /// Use an app-group `UserDefaults` instance when the app and widget extension
    /// need to share the last connected device across processes.
    public static func configurePersistence(userDefaults: UserDefaults) {
        LastConnectedDeviceStorage.userDefaults = userDefaults
    }

    public var connectionStatus: ConnectionStatus = .disconnected
    public var discoveredDevices: [AppleTVDevice] = []
    public var connectedDeviceName: String?
    /// Apple TV `tvOS` version reported in the `_systemInfo` reply (e.g. "26.5.0").
    /// `nil` until the handshake completes. Drives empty-state messaging in
    /// the apps grid since tvOS 26.5 beta silently drops the app-list fetch.
    public var osVersion: String?
    public var isScanning = false
    public var installedApps: [(bundleID: String, name: String)] = []
    public var keyboardFocused = false
    public var mrpManager = MRPManager()
    /// Whether the optional AirPlay/MRP metadata tunnel is ready. Companion
    /// remote commands remain available when this is `false`.
    public private(set) var isMRPConnected = false
    public private(set) var mrpConnectionError: String?
    public var keyboardBlinkButton: CompanionButton = .select
    public var keyboardBlinkCounter = 0
    public var keyboardToggleCounter = 0
    public func triggerKeyboardBlink(_ button: CompanionButton) {
        keyboardBlinkButton = button
        keyboardBlinkCounter &+= 1
    }

    public var connectedDeviceID: String? { connectedDevice?.id }

    /// Called after a pairing was moved because its Apple TV reappeared under a
    /// new name, so the app can carry over whatever it keys by device ID.
    public var onDeviceIdentifierChanged: ((_ oldID: String, _ newID: String) -> Void)?

    private var connection: CompanionConnection?
    private var pairSetup: PairSetup?
    private var partialCredentials: HAPCredentials?
    private var currentCredentials: HAPCredentials?
    private var connectedDevice: AppleTVDevice?

    /// True once the companion link is verified and its session is up. Until
    /// then the link must not carry commands: they would go out unencrypted.
    private var companionReady = false
    private var companionReadySince: TimeInterval = 0
    private var companionLinkReady = false
    private var readyConnection: CompanionConnection? { companionReady ? connection : nil }

    /// Bumped on every connect and disconnect so delayed work can tell that the
    /// session it was scheduled for is gone.
    private var sessionID: UInt64 = 0

    /// Text input session state — kept alive while connected.
    private var textInputSessionUUID: Data?
    private var sentText = ""

    private struct PendingCommand {
        let enqueuedAt: TimeInterval
        let run: () -> Void
    }
    /// Commands issued while no link is up; replayed once it is. Bounded in
    /// size and age so a late connection doesn't fire a stale burst of presses.
    private var pendingCompanionCommands: [PendingCommand] = []
    private static let maxPendingCommands = 8
    private static let pendingCommandLifetime: TimeInterval = 10

    private var mrpRetryCount = 0
    private static let maxMRPRetries = 3
    private var mrpRetryWorkItem: DispatchWorkItem?
    private var mrpRetryID: UUID?
    private var mrpConnectionGeneration: UInt64 = 0
    private var isReconnecting = false
    private var companionRetryCount = 0
    private static let maxCompanionRetries = 5
    /// A link that stayed up this long counts as healthy, so the next drop
    /// reconnects immediately instead of backing off.
    private static let stableLinkInterval: TimeInterval = 10
    private static let connectTimeout: TimeInterval = 15

    static func connectAttemptShouldExpire(status: ConnectionStatus, linkReady: Bool) -> Bool {
        status == .connecting && !linkReady
    }

    /// Stored pairings whose Bonjour name is not on the network. If the Apple TV
    /// we are connecting to proves it holds one of them, it was renamed.
    private var renameCandidates: [(deviceID: String, credentials: HAPCredentials)] = []
    private var pendingRename: (oldID: String, credentials: HAPCredentials)?

    private enum Message {
        static func unreachable(_ name: String?) -> String {
            "Couldn't reach \(name ?? "the Apple TV"). Make sure it's on and on the same network."
        }
        static let pairingRejected = "This Apple TV no longer recognises this pairing. Unpair it and pair again."
        static let identityChanged = "This Apple TV's identity has changed. If you reset it, unpair it and pair again."
    }

    private let discovery = DeviceDiscovery()

    public init() {}

    // MARK: - Discovery

    public func startScanning() {
        isScanning = true
        discovery.start { [weak self] devices in
            self?.discoveredDevices = devices
        }
    }

    public func refreshScanning() {
        discovery.refresh()
    }

    /// Returns all resolved Bonjour services (including filtered ones) for debugging.
    public func debugDiscoveryDump() -> [[String: Any]] {
        discovery.allResolvedServices()
    }

    public func stopScanning() {
        isScanning = false
        discovery.stop()
    }

    // MARK: - Connection

    public func connect(to device: AppleTVDevice) {
        connect(to: device, preservingPendingCommands: false)
    }

    @discardableResult
    public func connectToLastConnectedDevice() -> Bool {
        guard let device = LastConnectedDeviceStorage.load() else { return false }
        connect(to: device, preservingPendingCommands: false)
        return true
    }

    /// Device ID of the most recently connected Apple TV (persisted across
    /// launches), or `nil` if none has ever connected.
    public var lastConnectedDeviceID: String? {
        LastConnectedDeviceStorage.load()?.id
    }

    private func connect(
        to device: AppleTVDevice,
        preservingPendingCommands: Bool,
        credentials: HAPCredentials? = nil
    ) {
        disconnect(clearPendingCommands: !preservingPendingCommands)
        connectionStatus = .connecting
        self.connectedDevice = device
        self.connectedDeviceName = device.name
        LastConnectedDeviceStorage.save(device)
        scheduleConnectTimeout()

        // Check for stored credentials (keyed by Bonjour service name)
        if let credentials = credentials ?? KeychainStorage.load(for: device.id) {
            // Already paired — do pair-verify when connection is ready
            self.currentCredentials = credentials
            openCompanionLink(to: device) { [weak self] in
                self?.startPairVerify(candidates: [credentials])
            }
            return
        }

        // Nothing is stored under this name. The name is user-editable, so
        // before asking for a PIN, see whether this is an Apple TV we already
        // paired with: pair-verify against the pairings whose own name has
        // gone missing. Its signature decides, not the name.
        let orphans = orphanedPairings()
        guard !orphans.isEmpty else {
            startPairSetup(with: device)
            return
        }
        renameCandidates = orphans
        openCompanionLink(to: device) { [weak self] in
            self?.startPairVerify(candidates: orphans.map(\.credentials))
        }
    }

    /// Open a companion link and route its callbacks here for as long as it is
    /// the current one. A link that has been replaced can no longer affect us.
    private func openCompanionLink(to device: AppleTVDevice, onConnect: @escaping () -> Void) {
        let conn = CompanionConnection()
        self.connection = conn

        conn.onDisconnect = { [weak self, weak conn] error in
            guard let self, let conn, self.connection === conn else { return }
            self.handleCompanionLinkClosed(error)
        }
        conn.onFrame = { [weak self, weak conn] frame in
            guard let self, let conn, self.connection === conn else { return }
            self.handleFrame(frame)
        }
        conn.onConnect = { [weak self, weak conn] in
            guard let self, let conn, self.connection === conn else { return }
            self.companionLinkReady = true
            onConnect()
        }
        conn.onLocalNetworkDenied = { [weak self, weak conn] in
            guard let self, let conn, self.connection === conn else { return }
            self.connectionStatus = .localNetworkDenied
        }
        conn.connectToService(name: device.name)
    }

    private func startPairSetup(with device: AppleTVDevice) {
        // Show the PIN entry as soon as a fresh pairing starts. Waiting for M2
        // leaves the menu stuck on “Connecting…” and the connect timeout can
        // win before the Apple TV sends its challenge.
        connectionStatus = .pairing
        openCompanionLink(to: device) { [weak self] in
            guard let self, let conn = self.connection else { return }
            let setup = PairSetup(connection: conn)
            self.pairSetup = setup
            conn.send(frame: setup.startPairing())
        }
    }

    /// The Apple TV or the network closed the current companion link.
    private func handleCompanionLinkClosed(_ error: Swift.Error?) {
        connection = nil
        companionLinkReady = false
        textInputSessionUUID = nil
        sentText = ""
        pendingPairVerify = nil
        touchIsActive = false
        if companionReady, ProcessInfo.processInfo.systemUptime - companionReadySince >= Self.stableLinkInterval {
            companionRetryCount = 0
        }
        companionReady = false

        // We were only checking for a renamed Apple TV; pair normally instead.
        if !renameCandidates.isEmpty, let device = connectedDevice {
            renameCandidates = []
            startPairSetup(with: device)
            return
        }

        // Once we hold credentials the link closing is expected — the Apple TV
        // drops it when idle and MRP carries on over the AirPlay tunnel.
        if currentCredentials != nil, companionReady || isReconnecting {
            log.info("Companion link closed while session active — reconnecting")
            scheduleCompanionReconnect()
            return
        }

        if currentCredentials != nil {
            log.info("Companion link closed during initial verification — retrying")
            scheduleCompanionReconnect()
            return
        }

        if let error {
            fail(with: error.localizedDescription)
        } else {
            disconnect()
        }
    }

    /// Give up on a connect attempt that never got anywhere. Without this a
    /// device that is off leaves us in `.connecting` forever.
    private func scheduleConnectTimeout() {
        let session = sessionID
        CoreQueue.io.asyncAfter(deadline: .now() + Self.connectTimeout) { [weak self] in
            guard let self, self.sessionID == session,
                  Self.connectAttemptShouldExpire(
                      status: self.connectionStatus,
                      linkReady: self.companionLinkReady
                  ),
                  !self.isReconnecting else { return }
            log.warning("Connect timed out")
            self.fail(with: Message.unreachable(self.connectedDeviceName))
        }
    }

    /// End the session with an error the user should see. The device is kept
    /// so the UI can still name it and offer to unpair it.
    private func fail(with message: String) {
        let device = connectedDevice
        disconnect(clearPendingCommands: true)
        connectedDevice = device
        connectedDeviceName = device?.name
        connectionStatus = .error(message)
    }

    public func disconnect() {
        disconnect(clearPendingCommands: true)
    }

    private func disconnect(clearPendingCommands: Bool) {
        sessionID &+= 1
        readyConnection?.stopTextInput()
        mrpConnectionGeneration &+= 1
        mrpRetryWorkItem?.cancel()
        mrpRetryWorkItem = nil
        mrpRetryID = nil
        mrpManager.disconnect()
        isMRPConnected = false
        mrpConnectionError = nil
        connection?.disconnect()
        connection = nil
        companionReady = false
        companionLinkReady = false
        connectionStatus = .disconnected
        connectedDeviceName = nil
        connectedDevice = nil
        currentCredentials = nil
        pairSetup = nil
        partialCredentials = nil
        pendingM2 = nil
        pendingPairVerify = nil
        renameCandidates = []
        pendingRename = nil
        textInputSessionUUID = nil
        keyboardFocused = false
        sentText = ""
        touchIsActive = false
        mrpRetryCount = 0
        companionRetryCount = 0
        isReconnecting = false
        installedApps = []
        osVersion = nil
        if clearPendingCommands {
            pendingCompanionCommands.removeAll()
        }
        // Discovery is paused while connected; pick it back up.
        if isScanning {
            discovery.resume()
        }
    }

    // MARK: - Pairing

    public func submitPIN(_ pin: String) {
        guard let pairSetup, let connection else { return }

        // We should have received M2 by now (stored in pendingM2)
        guard let m2 = pendingM2 else {
            fail(with: "No challenge received from Apple TV")
            return
        }

        do {
            let m3Frame = try pairSetup.processChallengeAndProve(m2Frame: m2, pin: pin)
            connection.send(frame: m3Frame)
        } catch {
            fail(with: error.localizedDescription)
        }
    }

    // MARK: - Commands

    /// Toggle mute on/off via MRP HID event.
    /// Works with soundbars/receivers connected via HDMI-CEC.
    public func toggleMute() {
        mrpManager.toggleMute()
    }

    public func pressButton(_ button: CompanionButton, action: InputAction = .click) {
        performOrQueueCompanionCommand { [weak self] in
            guard let self else { return }
            switch action {
            case .click:
                let hold: TimeInterval = button == .siri ? 1.0 : 0.05
                self.connection?.pressButton(button, holdDuration: hold)
            case .doubleClick:
                self.connection?.doubleTapButton(button)
            case .hold:
                self.connection?.holdButton(button)
            }
        }
    }

    /// Button currently held down from the keyboard (between `pressDown` and `release`).
    public private(set) var heldButton: CompanionButton?

    /// Real press-and-hold: the button goes down now and stays down until `release`,
    /// so the Apple TV itself decides between a click and a hold – like the Siri Remote.
    public func pressDown(_ button: CompanionButton) {
        heldButton = button
        performOrQueueCompanionCommand { [weak self] in
            self?.connection?.sendButtonDown(button)
        }
    }

    public func release(_ button: CompanionButton) {
        if heldButton == button { heldButton = nil }
        performOrQueueCompanionCommand { [weak self] in
            self?.connection?.sendButtonUp(button)
        }
    }

    /// Send a touchpad swipe in the given direction, scaled by travel fraction (0–1).
    public func swipe(_ direction: SwipeDirection, fraction: CGFloat = 0.5) {
        performOrQueueCompanionCommand { [weak self] in
            guard let self else { return }
            let center: Int64 = 500
            // Short swipe ~80 units (single item), full-pad swipe ~400 units
            let distance = Int64(80 + 320 * min(1, max(0, fraction)))
            let (endX, endY): (Int64, Int64) = switch direction {
            case .up:    (center, center - distance)
            case .down:  (center, center + distance)
            case .left:  (center - distance, center)
            case .right: (center + distance, center)
            }
            self.connection?.sendSwipe(startX: center, startY: center, endX: endX, endY: endY, durationMs: 150)
        }
    }

    // MARK: - Real-time touch streaming

    private var touchLastNormalizedDx: CGFloat = 0
    private var touchLastNormalizedDy: CGFloat = 0
    private var touchLastTranslation: CGPoint = .zero
    private var touchReferenceSize: CGSize = TouchMotionProfile.defaultReferenceSize
    private var touchVirtualX: Double = TouchMotionProfile.center
    private var touchVirtualY: Double = TouchMotionProfile.center
    private var touchLastSendTime: TimeInterval = 0
    private var touchSequenceID: UInt64 = 0
    private var touchIsActive = false

    /// Begin a touch at the center of the virtual touchpad.
    public func touchBegan() {
        touchBegan(referenceSize: TouchMotionProfile.defaultReferenceSize)
    }

    /// Begin a touch using the provided reference touch surface size in points.
    public func touchBegan(referenceSize: CGSize) {
        touchSequenceID &+= 1

        if touchIsActive {
            finishTouch()
        }

        touchReferenceSize = TouchMotionProfile.sanitizeReferenceSize(referenceSize)
        touchLastNormalizedDx = 0
        touchLastNormalizedDy = 0
        touchLastTranslation = .zero
        touchVirtualX = TouchMotionProfile.center
        touchVirtualY = TouchMotionProfile.center
        touchLastSendTime = 0
        touchIsActive = true
        readyConnection?.sendTouchEvent(
            x: Int64(TouchMotionProfile.center),
            y: Int64(TouchMotionProfile.center),
            phase: .press
        )
    }

    /// Stream a touch move. `translation` is the cumulative drag offset in points.
    public func touchMoved(translation: CGPoint) {
        guard touchIsActive else { return }

        let now = ProcessInfo.processInfo.systemUptime
        guard now - touchLastSendTime >= TouchMotionProfile.sampleInterval else { return }
        touchLastSendTime = now

        applyTouchTranslation(translation)
    }

    /// Compatibility overload for clients that still send cumulative normalized offsets.
    public func touchMoved(dx: CGFloat, dy: CGFloat) {
        guard touchIsActive else { return }

        let now = ProcessInfo.processInfo.systemUptime
        guard now - touchLastSendTime >= TouchMotionProfile.sampleInterval else { return }
        touchLastSendTime = now

        applyNormalizedTouchTranslation(dx: dx, dy: dy)
    }

    /// End the touch at the current position, preserving the last finger movement and velocity.
    public func touchEnded(translation: CGPoint, velocity: CGPoint) {
        guard touchIsActive else { return }

        applyTouchTranslation(translation)

        let inertiaDeltas = TouchMotionProfile.inertiaVirtualDeltas(
            for: velocity,
            referenceSize: touchReferenceSize
        )
        guard !inertiaDeltas.isEmpty else {
            finishTouch()
            return
        }

        let sequenceID = touchSequenceID
        continueTouchInertia(with: inertiaDeltas, index: 0, sequenceID: sequenceID)
    }

    public func touchEnded(dx: CGFloat, dy: CGFloat) {
        guard touchIsActive else { return }
        applyNormalizedTouchTranslation(dx: dx, dy: dy)
        finishTouch()
    }

    public func launchApp(bundleID: String) {
        performOrQueueCompanionCommand { [weak self] in
            self?.connection?.launchApp(bundleID: bundleID)
        }
    }

    /// Update the Apple TV text field to match `newText`.
    ///
    /// Sends only the diff: appends new characters when typing forward,
    /// or clears and re-types when characters are deleted (backspace).
    public func updateRemoteText(_ newText: String) {
        guard let connection = readyConnection else { return }

        let ensureSession: (@escaping (Data) -> Void) -> Void = { [weak self] handler in
            if let uuid = self?.textInputSessionUUID {
                handler(uuid)
                return
            }
            connection.stopTextInput { _ in
                connection.startTextInput { response in
                    guard let content = response["_c"],
                          let tiData = content["_tiD"]?.dataValue,
                          let result = try? TextInputSession.decodeStartResponse(tiData) else {
                        log.debug("No active text field")
                        return
                    }
                    self?.textInputSessionUUID = result.sessionUUID
                    handler(result.sessionUUID)
                }
            }
        }

        ensureSession { [weak self] uuid in
            guard let self else { return }
            if newText.hasPrefix(self.sentText) {
                // Typed forward — send only the new characters
                let added = String(newText.dropFirst(self.sentText.count))
                if !added.isEmpty {
                    connection.sendTextInputEvent(added, sessionUUID: uuid)
                }
            } else {
                // Backspace or edit — atomic clear + replace in one event
                connection.replaceTextInputEvent(newText, sessionUUID: uuid)
            }
            self.sentText = newText
        }
    }

    /// Reset local text tracking (call when closing keyboard).
    public func resetTextInputState() {
        sentText = ""
    }

    private func applyTouchTranslation(_ translation: CGPoint) {
        let pointDelta = CGPoint(
            x: translation.x - touchLastTranslation.x,
            y: translation.y - touchLastTranslation.y
        )
        guard pointDelta != .zero else { return }

        touchLastTranslation = translation
        applyVirtualDelta(TouchMotionProfile.virtualDelta(for: pointDelta, referenceSize: touchReferenceSize))
    }

    private func applyNormalizedTouchTranslation(dx: CGFloat, dy: CGFloat) {
        let deltaDx = Double(dx - touchLastNormalizedDx) * TouchMotionProfile.center
        let deltaDy = Double(dy - touchLastNormalizedDy) * TouchMotionProfile.center
        guard deltaDx != 0 || deltaDy != 0 else { return }

        touchLastNormalizedDx = dx
        touchLastNormalizedDy = dy
        applyVirtualDelta(CGPoint(x: CGFloat(deltaDx), y: CGFloat(deltaDy)))
    }

    private func applyVirtualDelta(_ virtualDelta: CGPoint) {
        guard touchIsActive else { return }

        var remainingX = Double(virtualDelta.x)
        var remainingY = Double(virtualDelta.y)

        while abs(remainingX) > .ulpOfOne || abs(remainingY) > .ulpOfOne {
            let targetX = touchVirtualX + remainingX
            let targetY = touchVirtualY + remainingY

            if isWithinTouchBounds(x: targetX, y: targetY) {
                touchVirtualX = targetX
                touchVirtualY = targetY
                readyConnection?.sendTouchEvent(
                    x: Int64(touchVirtualX.rounded()),
                    y: Int64(touchVirtualY.rounded()),
                    phase: .hold
                )
                return
            }

            let fraction = min(
                fractionToBoundary(current: touchVirtualX, delta: remainingX),
                fractionToBoundary(current: touchVirtualY, delta: remainingY)
            )
            let clampedFraction = Swift.max(0, Swift.min(1, fraction))

            touchVirtualX = clampTouchCoordinate(touchVirtualX + remainingX * clampedFraction)
            touchVirtualY = clampTouchCoordinate(touchVirtualY + remainingY * clampedFraction)
            readyConnection?.sendTouchEvent(
                x: Int64(touchVirtualX.rounded()),
                y: Int64(touchVirtualY.rounded()),
                phase: .release
            )

            remainingX *= 1 - clampedFraction
            remainingY *= 1 - clampedFraction
            touchVirtualX = TouchMotionProfile.center
            touchVirtualY = TouchMotionProfile.center
            readyConnection?.sendTouchEvent(
                x: Int64(TouchMotionProfile.center),
                y: Int64(TouchMotionProfile.center),
                phase: .press
            )
        }
    }

    private func continueTouchInertia(with deltas: [CGPoint], index: Int, sequenceID: UInt64) {
        guard index < deltas.count else {
            finishTouch()
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + TouchMotionProfile.sampleInterval) { [weak self] in
            guard let self else { return }
            guard self.touchIsActive, self.touchSequenceID == sequenceID else { return }

            self.applyVirtualDelta(deltas[index])
            self.continueTouchInertia(with: deltas, index: index + 1, sequenceID: sequenceID)
        }
    }

    private func finishTouch() {
        guard touchIsActive else { return }

        readyConnection?.sendTouchEvent(
            x: Int64(touchVirtualX.rounded()),
            y: Int64(touchVirtualY.rounded()),
            phase: .release
        )
        touchIsActive = false
    }

    private func isWithinTouchBounds(x: Double, y: Double) -> Bool {
        (0...TouchMotionProfile.touchpadSize).contains(x) &&
        (0...TouchMotionProfile.touchpadSize).contains(y)
    }

    private func fractionToBoundary(current: Double, delta: Double) -> Double {
        guard delta != 0 else { return .infinity }
        if delta > 0 {
            return (TouchMotionProfile.touchpadSize - current) / delta
        }
        return -current / delta
    }

    private func clampTouchCoordinate(_ value: Double) -> Double {
        Swift.max(0, Swift.min(TouchMotionProfile.touchpadSize, value))
    }

    // MARK: - Frame handling

    private var pendingM2: CompanionFrame?
    private var pendingPairVerify: PairVerify?

    private func handleFrame(_ frame: CompanionFrame) {
        log.debug("Frame received: type=\(String(describing: frame.type)) payload=\(frame.payload.count) bytes")
        switch frame.type {
        case .pairSetupNext:
            handlePairSetupResponse(frame)
        case .pairVerifyNext:
            handlePairVerifyResponse(frame)
        case .opackEncrypted, .opackUnencrypted:
            handleOPACKMessage(frame)
        default:
            break
        }
    }

    private func handlePairSetupResponse(_ frame: CompanionFrame) {
        guard let pairSetup else { return }

        // Determine which step based on TLV seqNo
        let opack: OPACK.Value
        do {
            opack = try OPACK.unpack(frame.payload)
        } catch {
            log.error("Failed to unpack pair-setup response: \(error.localizedDescription)")
            return
        }
        guard let pd = opack["_pd"]?.dataValue else { return }
        let tlv = TLV8.decode(pd)
        guard let seqData = TLV8.find(.seqNo, in: tlv), let seq = seqData.first else { return }

        switch seq {
        case 0x02: // M2: got salt + server public key, need PIN
            pendingM2 = frame
            connectionStatus = .pairing

        case 0x04: // M4: got server proof, send M5
            do {
                let (m5Frame, partialCreds) = try pairSetup.verifyAndExchangeIdentity(m4Frame: frame)
                self.partialCredentials = partialCreds
                connection?.send(frame: m5Frame)
            } catch {
                log.error("Pair-setup M4/M5 failed: \(error.localizedDescription)")
                fail(with: error.localizedDescription)
            }

        case 0x06: // M6: got server identity, pairing complete
            do {
                guard let partial = partialCredentials else { return }
                let credentials = try pairSetup.processServerIdentity(m6Frame: frame, partialCredentials: partial)
                log.info("Pair-setup complete — serverID: \(credentials.serverID)")

                if let deviceID = connectedDeviceID {
                    do {
                        try KeychainStorage.save(credentials: credentials, for: deviceID)
                    } catch {
                        log.error("Failed to save credentials: \(error.localizedDescription)")
                    }
                }

                guard let device = connectedDevice else { return }
                let session = sessionID
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.sessionID == session,
                          self.connectedDevice?.id == device.id
                    else { return }
                    // tvOS 27 ignores pair-verify on the pair-setup socket.
                    // Reconnect with the new credentials, but do not resurrect
                    // a connection after the user has disconnected.
                    self.connect(to: device, preservingPendingCommands: true, credentials: credentials)
                }
            } catch {
                log.error("Pair-setup M6 failed: \(error.localizedDescription)")
                fail(with: error.localizedDescription)
            }

        default:
            break
        }
    }

    private func startPairVerify(candidates: [HAPCredentials]) {
        guard let connection else { return }
        let verify = PairVerify(candidates: candidates)
        self.pendingPairVerify = verify
        let m1 = verify.startVerify()
        connection.send(frame: m1)
    }

    private func handlePairVerifyResponse(_ frame: CompanionFrame) {
        guard let verify = pendingPairVerify else { return }

        let opack: OPACK.Value
        do {
            opack = try OPACK.unpack(frame.payload)
        } catch {
            log.error("Failed to unpack pair-verify response: \(error.localizedDescription)")
            return
        }
        guard let pd = opack["_pd"]?.dataValue else { return }
        let tlv = TLV8.decode(pd)
        guard let seqData = TLV8.find(.seqNo, in: tlv), let seq = seqData.first else { return }

        switch seq {
        case 0x02: // M2: got server ephemeral + encrypted proof
            do {
                let m3Frame = try verify.processAndProve(m2Frame: frame)
                if !renameCandidates.isEmpty, let matched = verify.matchedCredentials {
                    // A paired Apple TV under a new name. The move is only
                    // committed once it accepts our half of the handshake.
                    if let old = renameCandidates.first(where: { $0.credentials.serverID == matched.serverID }) {
                        pendingRename = (oldID: old.deviceID, credentials: matched)
                    }
                    renameCandidates = []
                    currentCredentials = matched
                }
                connection?.send(frame: m3Frame)
            } catch {
                log.error("Pair-verify M2 failed: \(error.localizedDescription)")
                handlePairVerifyFailure(error)
            }

        case 0x04: // M4: verify complete, enable encryption
            // An M4 that carries an error means the Apple TV refused our proof —
            // typically because the pairing was removed on its side. It has not
            // switched to the session keys, so carrying on would just hang.
            if let errorData = TLV8.find(.error, in: tlv), let code = errorData.first {
                log.error("Apple TV rejected pair-verify (error \(code))")
                fail(with: Message.pairingRejected)
                return
            }
            guard let crypto = verify.deriveTransportKeys() else {
                log.error("Failed to derive transport keys")
                fail(with: "Failed to derive session keys")
                return
            }
            connection?.enableEncryption(crypto)
            isReconnecting = false
            commitPendingRename()
            log.info("Pair-verify complete, encrypted session established")
            self.startSession()

        default:
            break
        }
    }

    private func handlePairVerifyFailure(_ error: Swift.Error) {
        // We were only checking whether this is a renamed Apple TV we already
        // know. It isn't, so pair from scratch on a fresh link.
        if !renameCandidates.isEmpty {
            renameCandidates = []
            pendingPairVerify = nil
            connection?.disconnect()
            connection = nil
            if let device = connectedDevice {
                startPairSetup(with: device)
            }
            return
        }

        // The device answering to this name is not the one we paired with. It
        // may have been reset or replaced, but anything on the network can also
        // claim a name, so the stored pairing is left alone and the user decides.
        if case .identityMismatch = error as? PairVerify.Error {
            fail(with: Message.identityChanged)
            return
        }

        if isReconnecting {
            log.info("Pair-verify failed during reconnect — retrying")
            connection?.disconnect()
            connection = nil
            scheduleCompanionReconnect()
            return
        }

        if error is CryptoKit.CryptoKitError {
            fail(with: "Pairing credentials are invalid — try unpairing and pairing again")
        } else {
            fail(with: error.localizedDescription)
        }
    }

    /// Stored pairings whose Bonjour name is not on the network right now.
    private func orphanedPairings() -> [(deviceID: String, credentials: HAPCredentials)] {
        let visible = Set(discoveredDevices.map(\.id))
        return KeychainStorage.allPairedDeviceIDs()
            .filter { !visible.contains($0) }
            .compactMap { id in
                KeychainStorage.load(for: id).map { (deviceID: id, credentials: $0) }
            }
    }

    /// Move a pairing to the name its Apple TV now goes by.
    private func commitPendingRename() {
        guard let rename = pendingRename, let device = connectedDevice else { return }
        pendingRename = nil
        log.info("Paired Apple TV reappeared under a new name — moving its pairing")
        do {
            try KeychainStorage.save(credentials: rename.credentials, for: device.id)
        } catch {
            log.error("Failed to move pairing: \(error.localizedDescription)")
            return
        }
        KeychainStorage.delete(for: rename.oldID)
        AppOrderStorage.move(from: rename.oldID, to: device.id)
        onDeviceIdentifierChanged?(rename.oldID, device.id)
    }

    private func startSession() {
        fetchOSVersion()
        startCompanionSession()
        startMRPViaTunnel()
    }

    /// Fire-and-forget `_systemInfo` to read the device's `_osV`. We don't
    /// gate session start on this — the version is informational only, used
    /// by the UI to surface a tvOS-26.5-beta-specific empty state.
    private func fetchOSVersion() {
        guard let credentials = currentCredentials else { return }
        connection?.sendSystemInfo(
            clientID: credentials.clientID,
            clientPublicKey: credentials.clientLTPK,
            deviceModel: Self.hardwareModel
        ) { [weak self] response in
            guard let osV = response["_c"]?["_osV"]?.stringValue else { return }
            log.info("Apple TV osVersion=\(osV)")
            self?.osVersion = osV
        }
    }

    /// iPhone hardware identifier (e.g. "iPhone17,1"). Sent in `_systemInfo`
    /// as the `model` field; tvOS uses it for client-side display only.
    private static var hardwareModel: String {
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        guard size > 0 else { return "iPhone17,1" }
        var bytes = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.machine", &bytes, &size, nil, 0)
        return String(cString: bytes)
    }

    private func startCompanionSession() {
        guard let conn = connection else { return }
        // Everything below is tied to `conn`: if the link has been replaced or
        // torn down by the time a reply or timer comes in, it is ignored.
        conn.startSession { [weak self, weak conn] sid in
            guard let self, let conn, self.connection === conn else { return }
            if let sid {
                log.info("Session ready, SID=0x\(String(sid, radix: 16))")
            } else {
                log.warning("Session start failed, attempting fetchApps anyway")
            }
            conn.startKeepAlive()
            conn.startTouchSession()
            // Start text input listener (like pyatv does on connect)
            conn.startTextInput { [weak self] response in
                if let content = response["_c"],
                   let tiData = content["_tiD"]?.dataValue,
                   let result = try? TextInputSession.decodeStartResponse(tiData) {
                    self?.textInputSessionUUID = result.sessionUUID
                }
            }
            // tvOS 26.5+ silently drops FetchLaunchableApplicationsEvent
            // unless we register a TV-remote-control session first. On older
            // tvOS the device replies harmlessly or ignores it — the 2 s
            // timeout below makes sure we still proceed in either case.
            var didProceed = false
            let proceed: () -> Void = { [weak self, weak conn] in
                guard !didProceed else { return }
                didProceed = true
                guard let self, let conn, self.connection === conn else { return }
                self.companionReady = true
                self.companionReadySince = ProcessInfo.processInfo.systemUptime
                self.connectionStatus = .connected
                self.discovery.pause()
                self.flushPendingCompanionCommands()
                self.fetchApps()
            }
            conn.startTVRCSession { proceed() }
            CoreQueue.io.asyncAfter(deadline: .now() + 2) {
                proceed()
            }
        }
    }

    /// Bring the companion link back after it dropped. The first attempt is
    /// immediate; if the link keeps failing, back off and eventually stop.
    private func scheduleCompanionReconnect() {
        guard companionRetryCount < Self.maxCompanionRetries else {
            log.warning("Companion reconnect retries exhausted")
            companionRetryCount = 0
            isReconnecting = false
            // With the MRP tunnel still up the Apple TV is clearly there; the
            // next command brings the link back. Otherwise nothing is left.
            if connectionStatus != .connected || !isMRPConnected {
                fail(with: Message.unreachable(connectedDeviceName))
            }
            return
        }

        let delay: TimeInterval = companionRetryCount == 0 ? 0 : min(pow(2, Double(companionRetryCount - 1)), 8)
        companionRetryCount += 1
        isReconnecting = true

        let session = sessionID
        CoreQueue.io.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.sessionID == session, self.connection == nil else { return }
            self.reconnectCompanion()
        }
    }

    private func reconnectCompanion() {
        guard let device = connectedDevice, let credentials = currentCredentials else {
            log.warning("Cannot reconnect companion: no device or credentials")
            isReconnecting = false
            return
        }

        log.info("Reconnecting companion link to \(device.name)")
        openCompanionLink(to: device) { [weak self] in
            self?.startPairVerify(candidates: [credentials])
        }

        // A device that went away leaves the new link waiting indefinitely.
        // Count that as a failed attempt so the retries can run out.
        let conn = connection
        CoreQueue.io.asyncAfter(deadline: .now() + Self.connectTimeout) { [weak self, weak conn] in
            guard let self, let conn, self.connection === conn, !self.companionReady else { return }
            log.warning("Companion reconnect timed out")
            conn.disconnect()
            self.handleCompanionLinkClosed(nil)
        }
    }

    private func performOrQueueCompanionCommand(_ command: @escaping () -> Void) {
        if readyConnection != nil {
            command()
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        pendingCompanionCommands.removeAll { now - $0.enqueuedAt > Self.pendingCommandLifetime }
        pendingCompanionCommands.append(PendingCommand(enqueuedAt: now, run: command))
        if pendingCompanionCommands.count > Self.maxPendingCommands {
            pendingCompanionCommands.removeFirst(pendingCompanionCommands.count - Self.maxPendingCommands)
        }

        guard ensureCompanionConnectionForPendingCommands() else {
            log.warning("Dropping queued command: no saved device available")
            pendingCompanionCommands.removeAll()
            return
        }
    }

    private func ensureCompanionConnectionForPendingCommands() -> Bool {
        // A link is already up, being set up, or about to be retried — the
        // queue is flushed when its session is ready.
        if connection != nil || isReconnecting {
            return true
        }
        if connectionStatus == .connecting || connectionStatus == .pairing || connectionStatus == .localNetworkDenied {
            return true
        }

        guard let device = connectedDevice ?? LastConnectedDeviceStorage.load() else {
            return false
        }

        connect(to: device, preservingPendingCommands: true)
        return true
    }

    private func flushPendingCompanionCommands() {
        guard !pendingCompanionCommands.isEmpty else { return }

        let now = ProcessInfo.processInfo.systemUptime
        let commands = pendingCompanionCommands.filter { now - $0.enqueuedAt <= Self.pendingCommandLifetime }
        pendingCompanionCommands.removeAll()
        for command in commands {
            command.run()
        }
    }

    private func startMRPViaTunnel() {
        guard !mrpManager.isConnected else { return }
        guard let device = connectedDevice, !device.host.isEmpty, let creds = currentCredentials else {
            log.warning("Cannot start MRP: no device host or credentials")
            return
        }

        // AirPlay runs on port 7000 on the same host as companion-link
        let airplayPort: UInt16 = 7000
        let generation = mrpConnectionGeneration
        let attempt = mrpRetryCount + 1
        log.info("Starting MRP via AirPlay tunnel: \(device.host):\(airplayPort) (attempt \(attempt))")
        mrpManager.onDisconnect = { [weak self] error in
            DispatchQueue.main.async {
                guard let self, generation == self.mrpConnectionGeneration else { return }
                self.isMRPConnected = false
                self.mrpConnectionError = error?.localizedDescription
                guard self.connectionStatus == .connected else { return }

                let nextRetry = self.mrpRetryCount + 1
                if let delay = Self.mrpRetryDelay(forAttempt: nextRetry) {
                    self.mrpRetryCount = nextRetry
                    log.info(
                        "MRP tunnel lost — retrying in \(delay)s "
                            + "(\(self.mrpRetryCount)/\(Self.maxMRPRetries))"
                    )
                    self.scheduleMRPRetry(after: delay, generation: generation)
                } else {
                    log.warning("MRP tunnel unavailable after retries; Companion remote remains connected")
                }
            }
        }
        mrpManager.onReady = { [weak self] in
            DispatchQueue.main.async {
                guard let self, generation == self.mrpConnectionGeneration else { return }
                self.mrpRetryWorkItem?.cancel()
                self.mrpRetryWorkItem = nil
                self.mrpRetryID = nil
                self.mrpRetryCount = 0
                self.mrpConnectionError = nil
                self.isMRPConnected = true
            }
        }
        mrpManager.onKeyboardFocusChange = { [weak self] focused in
            DispatchQueue.main.async {
                self?.keyboardFocused = focused
            }
        }
        mrpManager.connect(host: device.host, port: airplayPort, credentials: creds)
    }

    private func scheduleMRPRetry(after delay: TimeInterval, generation: UInt64) {
        mrpRetryWorkItem?.cancel()
        let retryID = UUID()
        mrpRetryID = retryID
        let workItem = DispatchWorkItem { [weak self] in
            DispatchQueue.main.async {
                guard let self,
                      self.mrpRetryID == retryID,
                      generation == self.mrpConnectionGeneration,
                      self.connectionStatus == .connected else { return }
                self.mrpRetryWorkItem = nil
                self.mrpRetryID = nil
                self.startMRPViaTunnel()
            }
        }
        mrpRetryWorkItem = workItem
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + delay,
            execute: workItem
        )
    }

    static func mrpRetryDelay(forAttempt attempt: Int) -> TimeInterval? {
        guard (1...maxMRPRetries).contains(attempt) else { return nil }
        return pow(2.0, Double(attempt - 1))
    }

    public func fetchApps() {
        readyConnection?.fetchApps { [weak self] apps in
            DispatchQueue.main.async {
                self?.installedApps = apps.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            }
        }
    }

    // MARK: - App ordering

    public var orderedGridItems: [AppGridItem] {
        let saved = connectedDeviceID.flatMap { AppOrderStorage.load(deviceID: $0) }
        return AppOrderStorage.applyOrder(
            savedItems: saved,
            apps: installedApps,
            builtInBundleIDs: BuiltInApps.bundleIDs
        )
    }

    /// Legacy flat ordering (for callers not yet migrated).
    public var orderedApps: [(bundleID: String, name: String)] {
        let savedOrder = connectedDeviceID.flatMap { AppOrderStorage.loadFlat(deviceID: $0) }
        return AppOrderStorage.applyOrder(
            savedOrder: savedOrder,
            apps: installedApps,
            builtInBundleIDs: BuiltInApps.bundleIDs
        )
    }

    public func saveGridItems(_ items: [AppGridItem]) {
        guard let deviceID = connectedDeviceID else { return }
        AppOrderStorage.save(deviceID: deviceID, items: AppOrderStorage.toDTO(items))
    }

    public func saveAppOrder(_ bundleIDs: [String]) {
        guard let deviceID = connectedDeviceID else { return }
        AppOrderStorage.save(deviceID: deviceID, order: bundleIDs)
    }


    private func handleOPACKMessage(_ frame: CompanionFrame) {
        let message: OPACK.Value
        do {
            message = try OPACK.unpack(frame.payload)
        } catch {
            log.warning("Failed to unpack OPACK payload (\(frame.payload.count) bytes): \(error.localizedDescription)")
            return
        }
        let type = message["_t"]?.intValue
        let keys = message.dictValue?.map { String(describing: $0.key) } ?? []
        log.debug("OPACK message: _t=\(type ?? -1) keys=\(keys)")

        switch type {
        case CompanionMessageType.event.rawValue:
            let eventName = message["_i"]?.stringValue
            log.debug("Event: \(eventName ?? "?")")

        case CompanionMessageType.response.rawValue:
            let xid = message["_x"]?.intValue ?? -1
            connection?.dispatchResponse(xid: xid, message: message)

        default:
            log.debug("Unhandled OPACK message type: \(type ?? -1)")
        }
    }
}
