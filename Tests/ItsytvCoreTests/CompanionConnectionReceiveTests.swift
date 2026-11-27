import XCTest
@testable import ItsytvCore

/// What the connection does with bytes coming off the wire, before and after
/// the session keys are in place.
final class CompanionConnectionReceiveTests: XCTestCase {

    private let ourKey = Data(repeating: 0x11, count: 32)
    private let theirKey = Data(repeating: 0x22, count: 32)

    private var conn: CompanionConnection!
    private var frames: [CompanionFrame] = []
    private var disconnects = 0

    override func setUp() {
        frames = []
        disconnects = 0
        conn = CompanionConnection()
        conn.onFrame = { [unowned self] in self.frames.append($0) }
        conn.onDisconnect = { [unowned self] _ in self.disconnects += 1 }
    }

    override func tearDown() {
        conn = nil
    }

    /// The Apple TV's half of the session: it encrypts with the key we decrypt with.
    private func makePeer() -> CompanionCrypto {
        CompanionCrypto(encryptKey: theirKey, decryptKey: ourKey)
    }

    private func enableEncryption() {
        conn.enableEncryption(CompanionCrypto(encryptKey: ourKey, decryptKey: theirKey))
    }

    private func encryptedWire(_ payload: Data, type: CompanionFrameType = .opackEncrypted, peer: CompanionCrypto) throws -> Data {
        let length = payload.count + 16
        let header = Data([type.rawValue, UInt8((length >> 16) & 0xFF), UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)])
        return header + (try peer.encrypt(payload, aad: header))
    }

    private let message = OPACK.pack(.dictionary([("_t", .int(3)), ("_x", .int(42))]))

    func testPlaintextFrameIsDeliveredBeforeEncryption() {
        conn.receive(CompanionFrame(type: .opackUnencrypted, payload: message).serialize())
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames.first?.payload, message)
        XCTAssertEqual(disconnects, 0)
    }

    func testEncryptedFrameIsDecryptedAndDelivered() throws {
        enableEncryption()
        conn.receive(try encryptedWire(message, peer: makePeer()))
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames.first?.type, .opackEncrypted)
        XCTAssertEqual(frames.first?.payload, message)
        XCTAssertEqual(disconnects, 0)
    }

    func testFrameSplitAcrossReadsIsReassembled() throws {
        enableEncryption()
        let wire = try encryptedWire(message, peer: makePeer())
        conn.receive(wire.prefix(5))
        XCTAssertTrue(frames.isEmpty)
        conn.receive(wire.dropFirst(5))
        XCTAssertEqual(frames.first?.payload, message)
    }

    /// The hole this closes: with a session up, a frame merely *labelled*
    /// unencrypted used to be handed straight to the message handler.
    func testPlaintextFrameIsRejectedOnceEncrypted() {
        enableEncryption()
        conn.receive(CompanionFrame(type: .opackUnencrypted, payload: message + Data(count: 16)).serialize())
        XCTAssertTrue(frames.isEmpty)
    }

    func testTamperedFrameIsDropped() throws {
        enableEncryption()
        var wire = try encryptedWire(message, peer: makePeer())
        wire[wire.count - 1] ^= 0xFF
        conn.receive(wire)
        XCTAssertTrue(frames.isEmpty)
    }

    func testPayloadShorterThanAuthTagIsDroppedWithoutTrapping() {
        enableEncryption()
        conn.receive(CompanionFrame(type: .opackEncrypted, payload: Data([1, 2, 3])).serialize())
        XCTAssertTrue(frames.isEmpty)
    }

    /// Junk injected into the stream must not cost us the session: the real
    /// Apple TV's next frame still decrypts.
    func testForgedFrameDoesNotDisturbTheSession() throws {
        enableEncryption()
        let forged = CompanionFrame(type: .opackEncrypted, payload: Data(count: 40)).serialize()
        conn.receive(forged + (try encryptedWire(message, peer: makePeer())))
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames.first?.payload, message)
        XCTAssertEqual(disconnects, 0)
    }

    func testRunOfUndecryptableFramesClosesTheLinkOnce() throws {
        enableEncryption()
        let bad = CompanionFrame(type: .opackEncrypted, payload: Data(count: 20)).serialize()
        let good = try encryptedWire(message, peer: makePeer())
        conn.receive(bad + bad + bad + bad + good)
        XCTAssertTrue(frames.isEmpty, "nothing is delivered once the link is closed")
        XCTAssertEqual(disconnects, 1, "the owner is told once, not once per bad frame")
    }

    func testExplicitDisconnectDoesNotCallBack() {
        conn.disconnect()
        XCTAssertEqual(disconnects, 0)
    }

    /// Keep-alives carry no payload and are never encrypted.
    func testEmptyFramePassesThroughWhileEncrypted() {
        enableEncryption()
        conn.receive(CompanionFrame(type: .noOp, payload: Data()).serialize())
        XCTAssertEqual(frames.first?.type, .noOp)
        XCTAssertEqual(disconnects, 0)
    }

    func testOversizedFrameAfterValidFrameClosesImmediately() {
        let valid = CompanionFrame(type: .noOp, payload: Data()).serialize()
        let oversized = Data([CompanionFrameType.noOp.rawValue, 0x10, 0x00, 0x01])

        conn.receive(valid + oversized)

        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(disconnects, 1)
    }
}
