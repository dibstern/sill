import Foundation

// Drive the real controller with a deterministic main queue. No device, microphone,
// socket, permission dialog or wall-clock delay is needed to exercise timeouts.
protocol ObservableObject {}
@propertyWrapper struct Published<Value> { var wrappedValue: Value }
enum ScenePhase { case inactive, active, background }

final class DispatchQueue {
    static let main = DispatchQueue()
    private(set) var systemUptime = 0.0
    private var jobs: [(when: Double, run: () -> Void)] = []

    struct Instant {
        let value: Double
        static func now() -> Self { Instant(value: DispatchQueue.main.systemUptime) }
        static func + (instant: Self, seconds: Double) -> Self { Instant(value: instant.value + seconds) }
    }

    func async(_ run: @escaping () -> Void) { asyncAfter(deadline: .now(), execute: run) }
    func asyncAfter(deadline: Instant, execute: @escaping () -> Void) {
        jobs.append((deadline.value, execute))
        jobs.sort { $0.when < $1.when }
    }
    func advance(_ seconds: Double = 0) {
        let end = systemUptime + seconds
        while let first = jobs.first, first.when <= end {
            systemUptime = first.when
            jobs.removeFirst().run()
        }
        systemUptime = end
    }
}
enum ProcessInfo { static let processInfo = DispatchQueue.main }

struct SavedMac { let fingerprintData: Data? }
enum RemoteTLS {
    static let sessionALPN = "test-session"
    static func negotiatedALPN(_ peer: NWConnection) -> String { peer.alpn }
    static func peerFingerprint(_ peer: NWConnection) -> Data { peer.pin }
}

final class NWConnection {
    enum State { case ready, cancelled }
    enum Completion { case contentProcessed((Error?) -> Void) }
    var state = State.ready
    var alpn = RemoteTLS.sessionALPN
    var pin = Data([1])
    var sent: [SkydivePacket] = []
    func send(content: Data, completion: Completion) {
        let header = StreamMessage.parseHeader(content)!
        precondition(header.kind == .skydiveVoice)
        sent.append(SkydivePacket(payload: content.dropFirst(StreamMessage.headerLength))!)
        if case .contentProcessed(let done) = completion { done(nil) }
    }
}

final class AVAudioApplication {
    enum Permission { case denied, granted }
    static let shared = AVAudioApplication()
    var recordPermission = Permission.denied
    static var pending: ((Bool) -> Void)?
    static func requestRecordPermission(_ reply: @escaping (Bool) -> Void) {
        precondition(pending == nil)
        pending = reply
    }
    static func grant(_ allowed: Bool) {
        shared.recordPermission = allowed ? .granted : .denied
        pending!(allowed)
        pending = nil
        DispatchQueue.main.advance()
    }
}

final class SkydiveInterruptions {
    static weak var active: SkydiveInterruptions?
    let interrupt: () -> Void
    init(interrupted: @escaping () -> Void) {
        interrupt = interrupted
        Self.active = self
    }
}

final class SkydiveInput {
    static var active: SkydiveInput?
    var frame: ((Data, DispatchSemaphore) -> Void)!
    var interrupted: (() -> Void)!
    func open(frame: @escaping (Data, DispatchSemaphore) -> Void, interrupted: @escaping () -> Void) throws {
        precondition(Self.active == nil)
        self.frame = frame
        self.interrupted = interrupted
        Self.active = self
    }
    func close() { if Self.active === self { Self.active = nil } }
}

@main
struct Checks {
    static func main() {
        let clock = DispatchQueue.main
        let voice = SkydiveVoice(), mac = NWConnection(), other = NWConnection()
        let saved = SavedMac(fingerprintData: mac.pin)
        func reply(_ packet: SkydivePacket) { voice.receive(packet, from: mac) }
        func expect(_ phase: SkydiveVoice.Phase, _ sent: [SkydivePacket] = []) {
            precondition(voice.phase == phase && mac.sent == sent, "Expected \(phase) and \(sent), got \(voice.phase) and \(mac.sent)")
            precondition((SkydiveInput.active != nil) == (phase == .listening))
            mac.sent.removeAll()
        }
        func registered() {
            guard mac.sent.count == 1, case .continuity(let data) = mac.sent[0],
                  data.count == 16 else { preconditionFailure("missing rejoin ticket") }
            mac.sent.removeAll()
        }
        func start() {
            voice.toggle()
            AVAudioApplication.grant(true)
            expect(.starting, [.start])
            reply(.listening)
            registered()
            expect(.listening)
        }

        voice.sceneChanged(.active)
        voice.attach(mac, mac: SavedMac(fingerprintData: nil))
        voice.attach(mac, mac: SavedMac(fingerprintData: Data([2])))
        mac.alpn = "pairing"
        voice.attach(mac, mac: saved)
        reply(.ready)
        expect(.hidden)
        mac.alpn = RemoteTLS.sessionALPN
        voice.attach(mac, mac: saved)
        voice.receive(.ready, from: other)
        expect(.hidden, [.probe])
        clock.advance(0.75)
        expect(.hidden, [.probe])
        clock.advance(12)
        expect(.hidden, [.probe]) // bounded retries even when the peer doesn't support voice
        voice.toggle()
        expect(.hidden, [.probe])
        precondition(voice.warning != nil)
        reply(.ready)
        reply(.listening)
        expect(.ready)
        precondition(voice.warning == nil)

        reply(.disabled)
        voice.toggle()
        expect(.disabled, [.probe])
        precondition(voice.warning == nil)
        reply(.ready)
        expect(.requesting)
        AVAudioApplication.grant(false)
        voice.warning = nil
        reply(.disabled)
        voice.toggle()
        clock.advance(3)
        reply(.ready)
        expect(.ready, [.probe])
        voice.warning = nil
        reply(.disabled)
        voice.toggle()
        voice.sceneChanged(.background)
        reply(.ready)
        voice.sceneChanged(.active)
        expect(.ready, [.probe])
        precondition(AVAudioApplication.pending == nil)
        let receipt = Data(repeating: 4, count: SkydivePacket.ticketSize)
        voice.confirmCurrent(receipt, from: other)
        voice.confirmCurrent(Data(), from: mac)
        expect(.ready)
        voice.confirmCurrent(receipt, from: mac)
        expect(.ready, [.phoneCurrent(receipt)])
        voice.requestMacUpdate(install: true)
        expect(.ready)
        voice.requestMacUpdate(install: false)
        expect(.ready, [.macCheck])
        reply(.macChecking)
        reply(.macStaged)
        voice.requestMacUpdate(install: true)
        expect(.ready, [.macInstall])
        reply(.macInstalling)

        // Asynchronous host cleanup and lock updates can arrive before any attempt,
        // or interrupt a live one. There is no setup alert or automatic microphone restart.
        let unavailable: [(SkydivePacket, SkydiveVoice.Phase, String)] = [
            (.issue(.recovering), .recovering, "finishing"),
            (.issue(.checkMicrophone), .checkMicrophone, "quit Skydive"),
            (.issue(.macLocked), .macLocked, "Unlock"),
            (.disabled, .disabled, "Allow Skydive Voice")
        ]
        for (status, phase, detail) in unavailable {
            reply(status)
            reply(.idle)
            reply(.listening)
            voice.receive(.ready, from: other)
            expect(phase)
            precondition(!phase.active && voice.warning == nil)
            voice.microphone()
            expect(phase, [.probe])
            reply(status)
            precondition(voice.warning?.contains(detail) == true)
            reply(.ready)
            expect(.ready)
            precondition(voice.warning == nil)
            start()
            reply(status)
            reply(.listening)
            expect(phase)
            reply(.ready)
            expect(.ready)
        }

        voice.toggle()
        expect(.requesting)
        reply(.issue(.macLocked))
        reply(.ready)
        AVAudioApplication.grant(true) // old permission callback can't restart after unlock
        expect(.ready)

        // Each reply ends only an active attempt on this socket, gives a specific action,
        // and prevents a stale listening confirmation from opening the microphone.
        var diagnostics = Set<String>()
        for issue in SkydivePacket.Issue.allCases where !unavailable.contains(where: { $0.0 == .issue(issue) }) {
            voice.warning = nil
            reply(.issue(issue))
            precondition(voice.warning == nil)
            voice.toggle()
            AVAudioApplication.grant(true)
            voice.receive(.issue(issue), from: other)
            expect(.starting, [.start])
            reply(.issue(issue))
            reply(.listening)
            expect(.ready)
            precondition(diagnostics.insert(voice.warning!).inserted)
            if issue == .protection { precondition(voice.warning!.contains("System & App Protection Override")) }
            if issue == .launcher {
                precondition(voice.retryVoice && voice.warning!.contains("Retry Voice"))
                precondition(voice.warning!.contains("Control-Space"))
            }
        }
        let startupError = voice.warning!
        reply(.issue(.recovering))
        reply(.ready)
        precondition(voice.warning == startupError)
        voice.warning = nil
        voice.toggle()
        AVAudioApplication.grant(true)
        clock.advance(15)
        expect(.starting, [.start])
        clock.advance(2)
        expect(.stopping, [.stop])
        reply(.idle)
        voice.toggle()
        expect(.requesting)
        AVAudioApplication.grant(false)
        expect(.ready)
        precondition(voice.warning != nil)
        voice.toggle()
        voice.sceneChanged(.background)
        AVAudioApplication.grant(true)
        voice.sceneChanged(.active)
        expect(.ready)
        voice.toggle()
        voice.sceneChanged(.inactive) // permission sheet
        AVAudioApplication.grant(true)
        expect(.permitted)
        voice.sceneChanged(.active)
        voice.receive(.listening, from: other)
        expect(.starting, [.start])
        reply(.listening)
        registered()
        expect(.listening)

        let oldInput = SkydiveInput.active!
        let block = Data(repeating: 1, count: SkydivePacket.byteCount)
        let room = DispatchSemaphore(value: 0)
        oldInput.frame(block, room)
        clock.advance()
        expect(.listening, [.pcm(block)])
        precondition(room.wait(timeout: .now()) == .success)
        oldInput.frame(block, room) // already enqueued when Mute is tapped
        voice.microphone()
        clock.advance()
        precondition(room.wait(timeout: .now()) == .success)
        expect(.muting, [.mute])
        reply(.listening)
        expect(.muting)
        reply(.muted)
        for _ in 1...5 {
            reply(.listening) // unsolicited resume cannot turn on capture
            clock.advance(1)
            expect(.muted, [.mute])
            reply(.muted)
        }
        voice.microphone()
        reply(.muted) // late heartbeat reply
        expect(.resuming, [.resume])
        reply(.listening)
        oldInput.interrupted()
        clock.advance(1)
        expect(.listening)
        precondition(SkydiveInput.active !== oldInput)
        voice.microphone()
        reply(.muted)
        voice.toggle()
        reply(.listening)
        clock.advance(2)
        expect(.stopping, [.mute, .stop])
        reply(.idle)

        start()
        voice.microphone()
        reply(.muted)
        clock.advance(5) // no further heartbeat replies
        expect(.stopping, [.mute, .mute, .mute, .mute, .mute, .stop])
        reply(.idle)
        start()
        voice.microphone()
        reply(.muted)
        AVAudioApplication.shared.recordPermission = .denied
        voice.microphone()
        expect(.stopping, [.mute, .stop])
        reply(.idle)
        start()
        voice.microphone()
        reply(.muted)
        voice.microphone()
        clock.advance(5)
        reply(.listening) // late resume after the acknowledgment deadline
        expect(.stopping, [.mute, .resume, .stop])
        reply(.idle)
        start()
        voice.microphone()
        clock.advance(5) // old Mac never acknowledged mute
        expect(.stopping, [.mute, .stop])
        clock.advance(5)
        expect(.hidden, [.probe])
        reply(.ready)

        start()
        voice.sceneChanged(.background)
        expect(.stopping, [.stop])
        reply(.idle)
        voice.sceneChanged(.active)
        expect(.ready)
        start()
        SkydiveInput.active!.interrupted()
        clock.advance()
        expect(.stopping, [.stop])
        reply(.idle)

        // Network upgrades can resume only once the turn ends, after the transition,
        // even when the same status is received multiple times.
        var ended = 0
        voice.onTurnEnded = { ended += 1 }
        start()
        voice.microphone()
        reply(.muted)
        voice.toggle()
        clock.advance()
        expect(.stopping, [.mute, .stop])
        precondition(voice.phase.active && ended == 0)
        reply(.issue(.recovering))
        reply(.issue(.recovering))
        expect(.recovering)
        precondition(ended == 0)
        clock.advance()
        precondition(ended == 1)
        reply(.ready)
        expect(.ready)
        start()
        voice.attach(other, mac: saved)
        reply(.ready)
        reply(.listening)
        expect(.hidden, [.stop])
        precondition(other.sent == [.probe])
        clock.advance(0.163)
        precondition(ended == 2)
        voice.receive(.issue(.recovering), from: other)
        reply(.disabled) // stale socket cannot lock the new path
        expect(.recovering)
        clock.advance(3)
        voice.receive(.issue(.checkMicrophone), from: other)
        expect(.checkMicrophone)
        voice.toggle()
        precondition(voice.warning != nil && other.sent == [.probe, .probe])
        voice.receive(.ready, from: other)
        voice.receive(.listening, from: other)
        expect(.ready)
        precondition(voice.warning == nil)
        voice.detach()
        voice.attach(mac, mac: saved)
        voice.detach()
        clock.advance(10)
        expect(.hidden, [.probe]) // no retry on detached sockets
        precondition(other.sent == [.probe, .probe] && ended == 2)
        continuity()
        print("Skydive phone consent, acknowledgments, audio, mute, recovery, timeouts, interruption and handover OK")
    }

    /// Drive an actual handover through serialized packets, including a lost
    /// acknowledgement in either direction and repeated changes of interface.
    private static func continuity() {
        let clock = DispatchQueue.main
        let voice = SkydiveVoice(), a = NWConnection(), b = NWConnection()
        let saved = SavedMac(fingerprintData: a.pin)
        voice.sceneChanged(.active)
        func drain(_ connection: NWConnection, _ expected: [SkydivePacket]) {
            precondition(connection.sent == expected)
            connection.sent.removeAll()
        }
        func ticket(_ connection: NWConnection) -> Data {
            guard connection.sent.count == 1, case .continuity(let value) = connection.sent[0],
                  value.count == 16 else { preconditionFailure("ticket registration expected") }
            connection.sent.removeAll()
            return value
        }
        @discardableResult func start(supportsRejoin: Bool = true) -> Data {
            voice.detach()
            a.sent.removeAll()
            b.sent.removeAll()
            voice.sceneChanged(.active)
            voice.attach(a, mac: saved)
            drain(a, [.probe])
            voice.receive(.ready, from: a)
            voice.toggle()
            AVAudioApplication.grant(true)
            drain(a, [.start])
            voice.receive(.listening, from: a)
            let stamp = ticket(a)
            if supportsRejoin { voice.receive(.resumable, from: a) }
            precondition(voice.phase == .listening && SkydiveInput.active != nil)
            return stamp
        }
        func lose() {
            voice.transportLost()
            precondition(voice.phase == .reconnecting && voice.phase.active)
            precondition(SkydiveInput.active == nil && SkydiveInterruptions.active != nil)
        }
        func offer(_ c: NWConnection, _ command: SkydivePacket) {
            voice.attach(c, mac: saved)
            drain(c, [.probe])
            voice.receive(.listening, from: c) // unsolicited before our authenticated request
            precondition(voice.phase == .reconnecting && SkydiveInput.active == nil)
            voice.receive(.ready, from: c)
            voice.receive(.ready, from: c) // duplicate cannot reuse a ticket
            drain(c, [command])
        }

        // Packet and heartbeat callbacks queued on the abandoned socket cannot
        // enter the replacement. The new capture starts only after Mac acceptance.
        let first = start()
        let previous = SkydiveInput.active!
        let room = DispatchSemaphore(value: 0)
        previous.frame(Data(repeating: 4, count: SkydivePacket.byteCount), room)
        lose()
        clock.advance(0.163)
        precondition(room.wait(timeout: .now()) == .success)
        drain(a, [])
        offer(b, .rejoin(first))
        voice.receive(.listening, from: a)
        precondition(SkydiveInput.active == nil)
        voice.receive(.listening, from: b)
        precondition(voice.phase == .listening && SkydiveInput.active != nil && SkydiveInput.active !== previous)
        precondition(SkydiveInterruptions.active == nil)
        let second = ticket(b)
        precondition(second != first)
        voice.receive(.resumable, from: b)
        lose()
        offer(a, .rejoin(second))
        voice.receive(.idle, from: a)
        voice.receive(.listening, from: a)
        precondition(voice.phase == .ready && SkydiveInput.active == nil)

        // A mute (even one whose confirmation was lost) and an unconfirmed
        // unmute are resumed silently. A live reply cannot override this.
        for state in [SkydiveVoice.Phase.muting, .muted, .resuming] {
            for response in [SkydivePacket.muted, .listening] {
                let stamp = start()
                voice.microphone()
                if state != .muting { voice.receive(.muted, from: a) }
                if state == .resuming { voice.microphone() }
                precondition(voice.phase == state)
                lose()
                offer(b, .rejoinMuted(stamp))
                voice.receive(response, from: b)
                precondition(SkydiveInput.active == nil)
                if response == .muted {
                    precondition(voice.phase == .muted && ticket(b) != stamp)
                    clock.advance(1)
                    drain(b, [.mute])
                } else {
                    precondition(voice.phase == .stopping)
                    drain(b, [.endTurn(stamp), .stop])
                }
            }
        }

        // A second failure does not move the original deadline. Missing a
        // registration acknowledgement also means no automatic rejoin.
        let stamp = start()
        lose()
        clock.advance(3)
        offer(b, .rejoin(stamp))
        lose()
        clock.advance(2.01)
        precondition(voice.phase == .hidden && SkydiveInput.active == nil)
        voice.attach(a, mac: saved)
        voice.receive(.ready, from: a)
        voice.receive(.listening, from: b)
        drain(a, [.probe])
        precondition(voice.phase == .ready)
        start(supportsRejoin: false)
        voice.transportLost()
        precondition(voice.phase == .hidden && SkydiveInput.active == nil)

        let expiring = start()
        lose()
        offer(b, .rejoin(expiring))
        clock.advance(5.01)
        voice.receive(.listening, from: b)
        drain(b, [.endTurn(expiring), .stop])
        precondition(voice.phase == .stopping && SkydiveInput.active == nil)

        // No credential crosses Macs even if both are paired. An invalid pin
        // or an unauthenticated replacement is an end, without even a probe.
        for kind in ["different", "untrusted", "pairing"] {
            start()
            lose()
            let foreign = NWConnection()
            foreign.pin = Data([2])
            if kind == "pairing" { foreign.alpn = "pairing" }
            voice.attach(foreign, mac: kind == "untrusted" ? saved : SavedMac(fingerprintData: foreign.pin))
            voice.receive(.ready, from: foreign)
            voice.receive(.listening, from: foreign)
            drain(foreign, kind == "different" ? [.probe] : [])
            precondition(!voice.phase.active && SkydiveInput.active == nil)
        }

        for reason in ["stop", "mute", "inactive", "background", "close", "interruption", "denied"] {
            let value = start()
            lose()
            offer(b, .rejoin(value))
            switch reason {
            case "stop": voice.toggle()
            case "mute": voice.microphone()
            case "inactive": voice.sceneChanged(.inactive)
            case "background": voice.sceneChanged(.background)
            case "close": voice.detach()
            case "interruption": SkydiveInterruptions.active!.interrupt(); clock.advance()
            default: AVAudioApplication.shared.recordPermission = .denied
            }
            voice.receive(.listening, from: b)
            drain(b, [.endTurn(value), .stop])
            precondition(SkydiveInput.active == nil && SkydiveInterruptions.active == nil)
        }

        for response in [SkydivePacket.disabled, .issue(.macLocked), .issue(.recovering), .busy, .failed] {
            let value = start()
            lose()
            offer(b, .rejoin(value))
            voice.receive(response, from: b)
            voice.receive(.ready, from: b)
            voice.receive(.listening, from: b)
            precondition(voice.phase == .ready && SkydiveInput.active == nil)
            drain(b, [])
        }
        start()
        lose()
        voice.toggle() // no network available
        voice.attach(b, mac: saved)
        voice.receive(.ready, from: b)
        drain(b, [.probe])
        precondition(voice.phase == .ready && SkydiveInput.active == nil)
        let cancelled = start()
        lose()
        voice.attach(b, mac: saved)
        voice.stop() // connected again, before the first reply
        drain(b, [.probe, .endTurn(cancelled)])
        voice.receive(.listening, from: b)
        precondition(SkydiveInput.active == nil)
        voice.detach()
        print("Skydive authenticated five-second rejoin, ticket rotation, mute preservation and cancellation OK")
    }
}
