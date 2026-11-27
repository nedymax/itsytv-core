import XCTest
import CryptoKit
@testable import ItsytvCore

/// Everything here is input an unauthenticated peer can send. None of it may
/// trap; it has to come back as a thrown error.
final class MalformedInputTests: XCTestCase {

    // MARK: - OPACK

    func testOPACKRejectsDataLengthBeyondInt() {
        let bytes = Data([0x94] + [UInt8](repeating: 0xFF, count: 8))
        XCTAssertThrowsError(try OPACK.unpack(bytes))
    }

    func testOPACKRejectsDataLengthThatOverflowsOffset() {
        // Length == Int.max: fits in Int, but offset + length would overflow.
        let bytes = Data([0x94] + [UInt8](repeating: 0xFF, count: 7) + [0x7F])
        XCTAssertThrowsError(try OPACK.unpack(bytes))
    }

    func testOPACKRejectsPointerBeyondInt() {
        let bytes = Data([0xC4] + [UInt8](repeating: 0xFF, count: 8))
        XCTAssertThrowsError(try OPACK.unpack(bytes))
    }

    func testOPACKRejectsRunawayNesting() {
        // 0xD1 = array holding one element, repeated: a 2M-deep nest.
        let bytes = Data(repeating: 0xD1, count: 2_000_000)
        XCTAssertThrowsError(try OPACK.unpack(bytes)) { error in
            guard case OPACK.Error.nestingTooDeep = error else {
                return XCTFail("Expected nestingTooDeep, got \(error)")
            }
        }
    }

    func testOPACKStillDecodesReasonableNesting() throws {
        var value = OPACK.Value.int(7)
        for _ in 0..<10 { value = .array([value]) }
        XCTAssertEqual(try OPACK.unpack(OPACK.pack(value)), value)
    }

    func testOPACKDecodesSliceWithNonZeroStartIndex() throws {
        let packed = OPACK.pack(.dictionary([("_t", .int(3)), ("name", .string("tv"))]))
        let padded = Data([0xAA, 0xBB, 0xCC]) + packed
        let slice = padded[3...]
        XCTAssertEqual(slice.startIndex, 3)
        XCTAssertEqual(try OPACK.unpack(slice)["name"]?.stringValue, "tv")
    }

    // MARK: - TLV8

    func testTLV8DecodesSliceWithNonZeroStartIndex() {
        let encoded = TLV8.encode([(.seqNo, Data([0x02])), (.identifier, Data("abc".utf8))])
        let slice = (Data([0x00, 0x00]) + encoded)[2...]
        let items = TLV8.decode(slice)
        XCTAssertEqual(TLV8.find(.seqNo, in: items), Data([0x02]))
        XCTAssertEqual(TLV8.find(.identifier, in: items), Data("abc".utf8))
    }

    // MARK: - Short ciphertext

    func testCompanionCryptoRejectsPayloadShorterThanTag() {
        let crypto = CompanionCrypto(encryptKey: Data(count: 32), decryptKey: Data(count: 32))
        XCTAssertThrowsError(try crypto.decrypt(Data([1, 2, 3, 4, 5]), aad: Data([8, 0, 0, 5])))
    }

    func testPairVerifyRejectsShortEncryptedData() {
        let verify = PairVerify(credentials: Self.makeCredentials())
        _ = verify.startVerify()
        let pd = TLV8.encode([
            (.seqNo, Data([0x02])),
            (.publicKey, Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation),
            (.encryptedData, Data([1, 2, 3])),
        ])
        let frame = CompanionFrame(type: .pairVerifyNext, payload: OPACK.pack(.dictionary([("_pd", .data(pd))])))
        XCTAssertThrowsError(try verify.processAndProve(m2Frame: frame))
    }

    func testAirPlayPairVerifyRejectsShortEncryptedData() {
        let verify = AirPlayPairVerify(credentials: Self.makeCredentials())
        _ = verify.makeM1()
        let m2 = TLV8.encode([
            (.seqNo, Data([0x02])),
            (.publicKey, Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation),
            (.encryptedData, Data([1, 2, 3])),
        ])
        XCTAssertThrowsError(try verify.processM2AndMakeM3(m2))
    }

    // MARK: - AirPlay pair-verify M4

    func testAirPlayM4WithErrorThrows() {
        let verify = AirPlayPairVerify(credentials: Self.makeCredentials())
        let m4 = TLV8.encode([(.seqNo, Data([0x04])), (.error, Data([0x02]))])
        XCTAssertThrowsError(try verify.checkM4(m4)) { error in
            guard case AirPlayPairVerify.Error.serverError(2) = error else {
                return XCTFail("Expected serverError(2), got \(error)")
            }
        }
    }

    func testAirPlayM4WithoutErrorPasses() throws {
        let verify = AirPlayPairVerify(credentials: Self.makeCredentials())
        try verify.checkM4(TLV8.encode([(.seqNo, Data([0x04]))]))
    }

    // MARK: - AirPlay HTTP responses

    func testHTTPResponseWithNegativeContentLengthFails() {
        var buffer = Data("HTTP/1.1 200 OK\r\nContent-Length: -5\r\n\r\n".utf8)
        guard case .failure = AirPlayControlChannel.parseHTTPResponse(from: &buffer) else {
            return XCTFail("Expected a failure")
        }
    }

    func testHTTPResponseWithHugeContentLengthFails() {
        var buffer = Data("HTTP/1.1 200 OK\r\nContent-Length: 9223372036854775807\r\n\r\n".utf8)
        guard case .failure = AirPlayControlChannel.parseHTTPResponse(from: &buffer) else {
            return XCTFail("Expected a failure")
        }
    }

    func testHTTPResponseIncompleteBodyWaits() {
        var buffer = Data("RTSP/1.0 200 OK\r\nContent-Length: 10\r\n\r\nabc".utf8)
        XCTAssertNil(AirPlayControlChannel.parseHTTPResponse(from: &buffer))
        XCTAssertFalse(buffer.isEmpty)
    }

    func testHTTPResponseReturnsBodyAndConsumesIt() throws {
        var buffer = Data("RTSP/1.0 200 OK\r\nContent-Length: 3\r\n\r\nabcNEXT".utf8)
        let result = try XCTUnwrap(AirPlayControlChannel.parseHTTPResponse(from: &buffer))
        XCTAssertEqual(try result.get(), Data("abc".utf8))
        XCTAssertEqual(buffer, Data("NEXT".utf8))
    }

    func testHTTPErrorStatusIsReported() throws {
        var buffer = Data("HTTP/1.1 470 Connection Authorization Required\r\nContent-Length: 0\r\n\r\n".utf8)
        let result = try XCTUnwrap(AirPlayControlChannel.parseHTTPResponse(from: &buffer))
        XCTAssertThrowsError(try result.get()) { error in
            guard case AirPlayControlChannel.Error.httpError(470, _) = error else {
                return XCTFail("Expected httpError(470), got \(error)")
            }
        }
    }

    func testDataStreamRejectsOversizedFrames() {
        XCTAssertTrue(DataStreamChannel.isValidFrameSize(32))
        XCTAssertTrue(DataStreamChannel.isValidFrameSize(UInt32(DataStreamChannel.maxFrameSize)))
        XCTAssertFalse(DataStreamChannel.isValidFrameSize(UInt32(DataStreamChannel.maxFrameSize + 1)))
        XCTAssertFalse(DataStreamChannel.isValidFrameSize(31))
    }

    // MARK: - Text input

    func testNegativeUIDIsRejected() {
        XCTAssertNil(TextInputSession.uidValue(["CF$UID": -1]))
        XCTAssertEqual(TextInputSession.uidValue(["CF$UID": 4]), 4)
    }

    func testStartResponseWithNegativeSessionUIDThrows() throws {
        let plist: [String: Any] = [
            "$objects": ["$null", Data(repeating: 0xAB, count: 16)],
            "$top": ["sessionUUID": ["CF$UID": -1]],
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        XCTAssertThrowsError(try TextInputSession.decodeStartResponse(data))
    }

    // MARK: - Swipe

    func testSwipeShorterThanOneStepDoesNotTrap() {
        CompanionConnection().sendSwipe(startX: 500, startY: 500, endX: 600, endY: 500, durationMs: 5)
    }

    // MARK: - Helpers

    static func makeCredentials() -> HAPCredentials {
        let signingKey = Curve25519.Signing.PrivateKey()
        return HAPCredentials(
            clientLTSK: signingKey.rawRepresentation,
            clientLTPK: signingKey.publicKey.rawRepresentation,
            clientID: "test-client-id",
            serverLTPK: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
            serverID: "test-server-id"
        )
    }
}
