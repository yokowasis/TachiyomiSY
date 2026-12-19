import Foundation

/// Connection settings for a Suwayomi/Tachidesk server. Stored in UserDefaults so
/// they can be edited in Settings (and injected via launch arguments in tests).
enum SuwayomiSettings {
    static let serverURLKey = "suwayomiServerURL"
    static let usernameKey = "suwayomiUsername"
    static let passwordKey = "suwayomiPassword"

    static var serverURL: URL? {
        guard let raw = UserDefaults.standard.string(forKey: serverURLKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty,
            let url = URL(string: raw)
        else { return nil }
        return url
    }

    static var username: String {
        UserDefaults.standard.string(forKey: usernameKey) ?? ""
    }

    static var password: String {
        UserDefaults.standard.string(forKey: passwordKey) ?? ""
    }

    static var isConfigured: Bool {
        serverURL != nil
    }

    static var authorizationHeader: String? {
        guard serverURL != nil, !username.isEmpty else { return nil }
        let token = Data("\(username):\(password)".utf8).base64EncodedString()
        return "Basic \(token)"
    }

    /// Authorization for requests to the configured server (thumbnails and reader
    /// pages are served from the same host).
    static func authorization(for url: URL) -> String? {
        guard let serverURL, url.host == serverURL.host else { return nil }
        return authorizationHeader
    }
}
