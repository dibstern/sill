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
    let pin = Data([1])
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
        func start() {
            voice.toggle()
            AVAudioApplication.grant(true)
            expect(.starting, [.start])
            reply(.listening)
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
            if issue == .launcher { precondition(voice.warning!.contains("Control-Space")) }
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
        clock.advance(3) // no further heartbeat replies
        expect(.stopping, [.mute, .mute, .mute, .stop])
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
        clock.advance(3)
        reply(.listening) // late resume after the acknowledgment deadline
        expect(.stopping, [.mute, .resume, .stop])
        reply(.idle)
        start()
        voice.microphone()
        clock.advance(2.5) // old Mac never acknowledged mute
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
        print("Skydive phone consent, acknowledgments, audio, mute, recovery, timeouts, interruption and handover OK")
    }
}
