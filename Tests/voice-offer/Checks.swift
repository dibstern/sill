import Foundation

struct Bundle {
    static let main = Bundle()
    func object(forInfoDictionaryKey key: String) -> Any? { key == "CFBundleVersion" ? "2371" : nil }
}

final class NWConnection {
    enum State { case ready, cancelled }
    var state = State.ready
    var alpn = RemoteTLS.sessionALPN
    var pin = Data([1])
}
enum RemoteTLS {
    static let sessionALPN = "session"
    static func negotiatedALPN(_ c: NWConnection) -> String { c.alpn }
    static func peerFingerprint(_ c: NWConnection) -> Data { c.pin }
}
final class UIApplication {
    static let shared = UIApplication()
    var urls: [URL] = []
    var accepts = true
    func open(_ url: URL, options: [String: String], reply: (Bool) -> Void) {
        urls.append(url)
        reply(accepts)
    }
}

final class FakeClient {
    struct Mac { var macID = "mac", fingerprintData: Data? = Data([1]) }
    struct Info {
        struct Address { var host: String, kind = "vpn" }
        var addresses: [Address]
    }
    final class Voice {
        var receipts: [Data] = []
        func confirmCurrent(_ receipt: Data, from connection: NWConnection) { receipts.append(receipt) }
        func stop() {}
    }
    let skydiveVoice = Voice()
    var session: Mac? = Mac()
    var connection: NWConnection? = NWConnection()
    var connected = true, sessionListed = true, sessionDead = false, macLocked = false, lockView = false
    var freshPictureWait: Int?, goodbye: String?
    var macInfoVerified: (info: Info, fingerprint: Data)?
    var voiceUpdateOffer: VoiceUpdateOffer?
    var voiceUpdateDismissed = false
    var voiceUpdateMessage: String?
    var voiceUpdateTimeout: DispatchWorkItem?
    func savedMac(_ id: String) -> Mac? { session }
    func noteAction() {}
    func receive(_ bytes: Data, on c: NWConnection) { receiveVoiceUpdate(bytes, from: c) }
}

@main struct Checks {
    @MainActor static func main() {
        let client = FakeClient(), app = UIApplication.shared
        let c = client.connection!, stale = NWConnection()
        let token = String(repeating: "a", count: 40) + "A_-"
        let host = "mac-1.tailxyz.ts.net"
        let page = "https://" + host + ":8746/" + token + "/"
        let url = page + "manifest.plist"
        let now = Int(Date().timeIntervalSince1970)
        func packet(_ value: String, build: String = "2372", life: Int = 900) -> Data {
            try! JSONSerialization.data(withJSONObject: ["url": value, "build": build, "expires": now + life])
        }
        func parse(_ bytes: Data) -> VoiceUpdateOffer? {
            VoiceUpdateOffer(bytes, from: ObjectIdentifier(c), installed: "2371", now: Double(now))
        }
        let receipt = Data(repeating: 7, count: 16)
        func offered(_ build: String, life: Int = 900) -> Data {
            try! JSONSerialization.data(withJSONObject: ["url": url, "build": build, "expires": now + life,
                                                        "receipt": receipt.base64EncodedString()])
        }
        client.receive(offered("2371"), on: stale)
        client.receive(offered("2371", life: -1), on: c)
        client.receive(packet(url, build: "2371"), on: c)
        client.macLocked = true
        client.receive(offered("2371"), on: c)
        client.macLocked = false
        client.receive(offered("2372"), on: c)
        precondition(client.voiceUpdateOffer != nil && client.skydiveVoice.receipts.isEmpty)
        client.receive(offered("2371"), on: c)
        precondition(client.voiceUpdateOffer == nil && client.skydiveVoice.receipts == [receipt])
        let valid = packet(url)
        let limit = StreamMessage.maxHostPayload(for: .voiceUpdate)
        precondition(limit == 1024 && valid.count <= limit)
        for images in [true, false] {
            precondition(StreamMessage.maxClientPayload(for: .voiceUpdate, clipboardImages: images) == 0)
        }
        for payload in [Data(), valid] {
            let wire = StreamMessage(kind: .voiceUpdate, timestamp: 0, isKeyframe: false, payload: payload).serialized()
            let header = StreamMessage.parseHeader(wire)!
            precondition(wire.first == 193 && header.kind == .voiceUpdate && header.payloadLength == payload.count)
            precondition(wire.dropFirst(StreamMessage.headerLength) == payload)
        }
        let offer = parse(valid)!
        precondition(offer.destination(web: false, from: ObjectIdentifier(stale), now: Double(now)) == nil)
        precondition(offer.destination(web: false, from: ObjectIdentifier(c), now: Double(now + 900)) == nil)
        precondition(parse(Data()) == nil && parse(Data(repeating: 32, count: 1025) + valid) == nil)
        for life in [-1, 0, 961, 3600] { precondition(parse(packet(url, life: life)) == nil) }
        for build in ["2371", "2370", "02372", "+2372", "2372.1", "12345678912", "9999\n"] {
            precondition(parse(packet(url, build: build)) == nil)
        }
        for change in [("https:", "http:"), ("https:", "file:"), (host, "other.local"),
                       (host, host + ".example.org"), (host, "admin@" + host), (host, "test." + host),
                       (host, "a.ts.net"), (host, "-bad.test.ts.net"), (":8746", ""), (":8746", ":443"),
                       (token, "short"), (token, token + "1"), (token, token + "/.."),
                       ("manifest.plist", "%2Fmanifest.plist"), ("manifest.plist", "Sill-Voice.ipa")] {
            precondition(parse(packet(url.replacingOccurrences(of: change.0, with: change.1))) == nil)
        }
        for suffix in ["?extra", "#frag", "\n", "/"] { precondition(parse(packet(url + suffix)) == nil) }

        func reject() {
            client.receive(valid, on: c)
            precondition(client.voiceUpdateOffer == nil)
        }
        client.macLocked = true
        reject()
        client.macLocked = false
        client.sessionListed = false
        reject()
        client.sessionListed = true
        c.alpn = "pairing"
        reject()
        c.alpn = RemoteTLS.sessionALPN
        client.session = nil
        reject()
        client.session = FakeClient.Mac()
        c.pin = Data([2])
        reject()
        c.pin = Data([1])
        client.macInfoVerified = (.init(addresses: [.init(host: "other.tailxyz.ts.net")]), c.pin)
        reject()
        client.macInfoVerified = (.init(addresses: [.init(host: host)]), c.pin)

        client.receive(valid, on: c)
        let id = client.voiceUpdateOffer!.id
        client.receive(Data(), on: stale)
        client.dismissVoiceUpdate(id)
        client.receive(valid, on: c)
        precondition(client.voiceUpdateOffer?.id == id && client.voiceUpdateDismissed && app.urls.isEmpty)
        client.openVoiceUpdate(id)
        precondition(app.urls.count == 1 && app.urls[0].absoluteString == page)
        precondition(client.voiceUpdateMessage?.contains("Confirm Install") == true)
        app.accepts = false
        client.openVoiceUpdate(id)
        precondition(client.voiceUpdateMessage?.contains("unavailable") == true)
        client.openVoiceUpdate(id, web: false)
        precondition(app.urls.count == 3 && client.voiceUpdateMessage?.contains("instead") == true)
        let install = URLComponents(url: app.urls[2], resolvingAgainstBaseURL: false)!
        precondition(install.scheme == "itms-services")
        precondition(install.queryItems == [URLQueryItem(name: "action", value: "download-manifest"),
                                              URLQueryItem(name: "url", value: url)])
        client.receive(Data(), on: c)
        precondition(client.voiceUpdateOffer == nil && !client.voiceUpdateDismissed && client.voiceUpdateMessage == nil)
        client.receive(valid, on: c)
        client.openVoiceUpdate(id, web: false)
        client.macLocked = true
        client.openVoiceUpdate(client.voiceUpdateOffer!.id, web: true)
        precondition(client.voiceUpdateOffer == nil && app.urls.count == 3)
        client.macLocked = false
        client.receive(valid, on: c)
        client.voiceUpdateTimeout!.perform()
        precondition(client.voiceUpdateOffer == nil)
        print("iOS update offer validation, session binding, explicit handoff and expiry passed")
    }
}
