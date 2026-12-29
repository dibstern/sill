// Sill Voice
import Foundation

/// An ephemeral offer, never a command. The Mac sends a manifest link, not a
/// URL scheme or button title. Build both destinations here from its exact shape.
struct VoiceUpdateOffer {
    private struct Payload: Decodable {
        let url: String
        let build: String
        let expires: Int64
        let receipt: Data?
    }

    let currentReceipt: Data?
    let id = UUID()
    let build: String
    let expires: TimeInterval
    let host: String
    private let peer: ObjectIdentifier
    private let install: URL
    private let page: URL

    init?(_ data: Data, from peer: ObjectIdentifier, installed: String, now: TimeInterval, includeCurrent: Bool = false) {
        guard !data.isEmpty, data.count <= 1024,
              let offer = try? JSONDecoder().decode(Payload.self, from: data),
              let version = UInt64(offer.build), String(version) == offer.build, offer.build.count <= 10,
              let current = UInt64(installed), version > current || (includeCurrent && offer.receipt?.count == 16),
              Double(offer.expires) > now, Double(offer.expires) <= now + 960 else { return nil }

        // Match the entire unescaped string. No credentials, additional path,
        // encoded characters, alternate scheme, query or fragment can survive.
        let node = #"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"#
        let pattern = #"\Ahttps://"# + node + #"\."# + node +
            #"\.ts\.net:8746/[A-Za-z0-9_-]{43}/manifest\.plist\z"#
        guard offer.url.range(of: pattern, options: .regularExpression) != nil,
              let manifest = URL(string: offer.url), manifest.absoluteString == offer.url,
              let host = manifest.host, host.utf8.count <= 253,
              let page = URL(string: String(offer.url.dropLast("manifest.plist".count))),
              let encoded = offer.url.addingPercentEncoding(withAllowedCharacters:
                  CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))),
              let install = URL(string: "itms-services://?action=download-manifest&url=" + encoded)
        else { return nil }

        currentReceipt = version <= current ? offer.receipt : nil
        self.host = host
        self.peer = peer
        self.install = install
        self.page = page
        self.build = offer.build
        self.expires = Double(offer.expires)
    }

    func repeats(_ other: VoiceUpdateOffer) -> Bool {
        peer == other.peer && build == other.build && expires == other.expires && install == other.install
    }

    func matchesKnownHost(_ names: [String]) -> Bool {
        let candidates = names.filter { $0.hasSuffix(".ts.net") }
        return candidates.isEmpty || candidates.contains(host)
    }

    /// Recheck time and sender on tap. The caller also revalidates the TLS pin.
    func destination(web: Bool, from sender: ObjectIdentifier, now: TimeInterval) -> URL? {
        guard currentReceipt == nil, sender == peer, now < expires, expires <= now + 960 else { return nil }
        return web ? page : install
    }
}
