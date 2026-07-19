import XCTest
@testable import ItsytvCore

final class AirPlayControlChannelTests: XCTestCase {
    func testEventSetupBodyMatchesRemoteControlProtocol() throws {
        let sessionID = "42A498DF-1F56-4E74-A1D0-5D20913C9F65"
        let data = AirPlayControlChannel.makeEventSetupBody(
            clientID: "test-client",
            sessionID: sessionID
        )

        let payload = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        XCTAssertEqual(payload["isRemoteControlOnly"] as? Bool, true)
        XCTAssertEqual(payload["sourceVersion"] as? String, "550.10")
        XCTAssertEqual(payload["timingProtocol"] as? String, "None")
        XCTAssertEqual(payload["sessionUUID"] as? String, sessionID)
        XCTAssertNotNil(payload["macAddress"] as? String)
        XCTAssertNil(payload["qualifier"])

        let deviceID = try XCTUnwrap(payload["deviceID"] as? String)
        XCTAssertTrue(deviceID.range(of: #"^[0-9A-F]{2}(:[0-9A-F]{2}){5}$"#, options: .regularExpression) != nil)
    }

    func testFeedbackUsesRTSPAndSequenceNumber() throws {
        let data = AirPlayControlChannel.makeRTSPRequest(
            method: "POST",
            path: "/feedback",
            cSeq: 12,
            sessionID: "SESSION",
            dacpID: "ABCDEF0123456789",
            activeRemote: 123,
            extraHeaders: [:],
            body: nil
        )
        let request = try XCTUnwrap(String(data: data, encoding: .utf8))

        XCTAssertTrue(request.hasPrefix("POST /feedback RTSP/1.0\r\n"))
        XCTAssertTrue(request.contains("CSeq: 12\r\n"))
        XCTAssertTrue(request.contains("User-Agent: AirPlay/550.10\r\n"))
        XCTAssertFalse(request.contains("HTTP/1.1"))
    }

    func testRequestIncludesBodyLengthAndBody() throws {
        let body = Data([0x01, 0x02, 0x03])
        let data = AirPlayControlChannel.makeRequest(
            method: "SETUP",
            path: "rtsp://10.0.0.2/123",
            protocolVersion: "RTSP/1.0",
            headers: ["CSeq": "1"],
            body: body
        )

        let separator = try XCTUnwrap(data.range(of: Data("\r\n\r\n".utf8)))
        let headers = try XCTUnwrap(String(data: data[..<separator.lowerBound], encoding: .utf8))
        XCTAssertTrue(headers.contains("Content-Length: 3"))
        XCTAssertEqual(Data(data[separator.upperBound...]), body)
    }
}
