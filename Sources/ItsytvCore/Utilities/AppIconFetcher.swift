import Foundation
import os.log

private let log = CoreLog(category: "AppIcons")

/// Fetches tvOS app icon image data from the iTunes Lookup API.
/// Platform-agnostic – returns raw Data that callers convert to NSImage/UIImage.
public enum AppIconFetcher {

    /// SF Symbol fallbacks for Apple built-in tvOS apps that aren't on the App Store.
    public static let builtInSymbols: [String: String] = [
        "com.apple.TVAppStore": "bag",
        "com.apple.Arcade": "gamecontroller.fill",
        "com.apple.TVHomeSharing": "rectangle.inset.filled.on.rectangle",
        "com.apple.TVMovies": "film",
        "com.apple.TVMusic": "music.note",
        "com.apple.TVPhotos": "photo.fill",
        "com.apple.TVSearch": "magnifyingglass",
        "com.apple.TVSettings": "gearshape.fill",
        "com.apple.TVWatchList": "tv.fill",
        "com.apple.TVShows": "tv",
        "com.apple.Sing": "music.mic",
        "com.apple.facetime": "video.fill",
        "com.apple.Fitness": "figure.run",
        "com.apple.podcasts": "antenna.radiowaves.left.and.right",
    ]

    /// Fetch icon image data for a bundle ID, trying tvSoftware, software, then name search.
    /// Calls completion on main queue with Data on success, nil on failure.
    public static func fetchIconData(
        bundleID: String,
        name: String,
        completion: @escaping (Data?) -> Void
    ) {
        guard builtInSymbols[bundleID] == nil else {
            DispatchQueue.main.async { completion(nil) }
            return
        }

        let country = Locale.current.region?.identifier.lowercased() ?? "us"
        let entities = ["tvSoftware", "software"]
        fetchWithEntities(bundleID: bundleID, name: name, country: country, entities: entities, completion: completion)
    }

    private static func fetchWithEntities(
        bundleID: String,
        name: String,
        country: String,
        entities: [String],
        completion: @escaping (Data?) -> Void
    ) {
        guard let entity = entities.first else {
            searchByName(bundleID: bundleID, name: name, country: country, completion: completion)
            return
        }

        guard let url = storeURL(path: "/lookup", query: [
            "bundleId": bundleID, "entity": entity, "country": country, "limit": "1",
        ]) else {
            fetchWithEntities(bundleID: bundleID, name: name, country: country, entities: Array(entities.dropFirst()), completion: completion)
            return
        }

        URLSession.shared.dataTask(with: url) { data, response, _ in
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let data,
                  let iconURL = parseIconURL(from: data, bundleID: bundleID, name: name) else {
                fetchWithEntities(bundleID: bundleID, name: name, country: country, entities: Array(entities.dropFirst()), completion: completion)
                return
            }
            downloadImageData(from: iconURL, completion: completion)
        }.resume()
    }

    private static func searchByName(
        bundleID: String,
        name: String,
        country: String,
        completion: @escaping (Data?) -> Void
    ) {
        guard let url = storeURL(path: "/search", query: [
            "term": name, "entity": "software", "country": country, "limit": "5",
        ]) else {
            DispatchQueue.main.async { completion(nil) }
            return
        }

        URLSession.shared.dataTask(with: url) { data, response, _ in
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let data,
                  let iconURL = parseIconURL(from: data, bundleID: bundleID, name: name) else {
                log.debug("No icon found for \(bundleID) (\(name))")
                DispatchQueue.main.async { completion(nil) }
                return
            }
            downloadImageData(from: iconURL, completion: completion)
        }.resume()
    }

    /// Bundle IDs and app names come from the Apple TV, so they are passed as
    /// query items rather than spliced into a URL string.
    private static func storeURL(path: String, query: KeyValuePairs<String, String>) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "itunes.apple.com"
        components.path = path
        components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        return components.url
    }

    /// Pick the artwork of the result that is actually this app. A name search
    /// returns whatever ranks highest, so a result only counts if its bundle ID
    /// or its exact name matches; no icon beats another app's icon.
    static func parseIconURL(from data: Data, bundleID: String, name: String) -> URL? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [[String: Any]] else {
            return nil
        }
        let match = results.first { ($0["bundleId"] as? String) == bundleID }
            ?? results.first { ($0["trackName"] as? String)?.caseInsensitiveCompare(name) == .orderedSame }
        guard let match,
              let urlString = match["artworkUrl512"] as? String ?? match["artworkUrl100"] as? String,
              let url = URL(string: urlString), url.scheme == "https" else {
            return nil
        }
        return url
    }

    private static func downloadImageData(from url: URL, completion: @escaping (Data?) -> Void) {
        URLSession.shared.dataTask(with: url) { data, response, _ in
            let valid = (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } == true
                && data.map(isImageData) == true
            DispatchQueue.main.async {
                completion(valid ? data : nil)
            }
        }.resume()
    }

    private static func isImageData(_ data: Data) -> Bool {
        guard data.count >= 8 else { return false }
        let bytes = [UInt8](data.prefix(12))
        let png = bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let jpeg = bytes.starts(with: [0xFF, 0xD8, 0xFF])
        let gif = bytes.starts(with: Array("GIF8".utf8))
        let webp = bytes.count >= 12
            && bytes[0..<4] == Array("RIFF".utf8)[0..<4]
            && bytes[8..<12] == Array("WEBP".utf8)[0..<4]
        return png || jpeg || gif || webp
    }
}
