// Modified for the independent Sill Voice fork. See NOTICE.
import Foundation

/// The two builds share a wire protocol but have separate distribution and privacy information.
enum SillLinks {
    static let site = URL(string: "https://github.com/dibstern/sill")!
    static let download = site.appending(path: "releases")
    static let support = site.appending(path: "blob/skydive-voice/VOICE.md")
    static let privacy = site.appending(path: "blob/skydive-voice/VOICE-PRIVACY.md")
    static let siteName = "github.com/dibstern/sill"
    static let appStoreText = "APP_STORE_URL_PLACEHOLDER"

    /// An https URL from `appStoreText`, else nil. DEBUG: `-SillAppStoreURL <url>` replaces it.
    static var appStore: URL? {
        #if DEBUG
        if let override = UserDefaults.standard.string(forKey: "SillAppStoreURL"), let url = https(override) { return url }
        #endif
        return https(appStoreText)
    }

    private static func https(_ text: String) -> URL? {
        guard let url = URL(string: text), url.scheme == "https", let host = url.host, !host.isEmpty else { return nil }
        return url
    }
}
