import XCTest
@testable import ItsytvCore

final class AppIconFetcherTests: XCTestCase {

    private func json(_ results: [[String: Any]]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["resultCount": results.count, "results": results])
    }

    func testPicksTheResultWithTheMatchingBundleID() throws {
        let data = try json([
            ["bundleId": "com.other.app", "trackName": "Other", "artworkUrl512": "https://example.com/other.png"],
            ["bundleId": "com.example.tv", "trackName": "Example", "artworkUrl512": "https://example.com/right.png"],
        ])
        let url = AppIconFetcher.parseIconURL(from: data, bundleID: "com.example.tv", name: "Example")
        XCTAssertEqual(url?.absoluteString, "https://example.com/right.png")
    }

    func testFallsBackToAnExactNameMatch() throws {
        let data = try json([
            ["bundleId": "com.vendor.ios", "trackName": "example tv", "artworkUrl100": "https://example.com/name.png"],
        ])
        let url = AppIconFetcher.parseIconURL(from: data, bundleID: "com.vendor.tvos", name: "Example TV")
        XCTAssertEqual(url?.absoluteString, "https://example.com/name.png")
    }

    func testAnotherAppsIconIsNotUsed() throws {
        let data = try json([
            ["bundleId": "com.unrelated", "trackName": "Example TV Guide Pro", "artworkUrl512": "https://example.com/wrong.png"],
        ])
        XCTAssertNil(AppIconFetcher.parseIconURL(from: data, bundleID: "com.vendor.tvos", name: "Example TV"))
    }

    func testNonHTTPSArtworkIsRejected() throws {
        let data = try json([
            ["bundleId": "com.example.tv", "trackName": "Example", "artworkUrl512": "file:///etc/passwd"],
        ])
        XCTAssertNil(AppIconFetcher.parseIconURL(from: data, bundleID: "com.example.tv", name: "Example"))
    }
}
