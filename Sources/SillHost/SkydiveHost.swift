import Foundation
import StreamProtocol

/// Per connection, on the server queue. The phone sends 50 audio packets a second. A
/// delayed main actor cannot accumulate an unbounded queue of speech, and a flood of
/// audio cannot consume the control allowance needed for Stop.
struct SkydiveBudget {
    private var audio = 18.0, controls = 6.0
    private var last: TimeInterval?
    private var pending = 0

    mutating func take(_ packet: SkydivePacket, at time: TimeInterval) -> Bool {
        let elapsed = max(0, time - (last ?? time))
        last = time
        audio = min(18, audio + 60 * elapsed)
        controls = min(6, controls + 4 * elapsed)
        switch packet {
        case .pcm:
            guard audio >= 1, pending < 12 else { return false }
            audio -= 1
        case .probe, .start, .mute, .resume:
            // Reserve the final control token and queue slot for Stop even on rapid toggles.
            guard controls >= 2, pending < 17 else { return false }
            controls -= 1
        case .stop:
            guard controls >= 1, pending < 18 else { return false }
            controls -= 1
        default: return false   // never accept Mac responses from a phone
        }
        pending += 1
        return true
    }

    mutating func delivered() { pending -= 1 }
}

@MainActor
protocol SkydiveOutput: AnyObject {
    func start(authorized: @escaping @MainActor () -> Bool,
               onListening: @escaping @MainActor () -> Void,
               onStopped: @escaping @MainActor (SkydivePacket.Issue?, _ clean: Bool) -> Void)
    func write(_ pcm: Data) -> Bool
    func clearAudio() -> Bool
    @discardableResult func stop() -> Bool
}

/// One authenticated connection owns the microphone, even if a second connection
/// has the same pairing key. A connection, an unlock or a probe never opens it.
@MainActor
package final class SkydiveHost {
    typealias ID = ObjectIdentifier
    package enum State: Equatable { case idle, starting, listening, muted, checkMicrophone }

    package private(set) var enabled = false
    package private(set) var state = State.idle {
        didSet { if oldValue != state { onChange?() } }
    }
    package var onChange: (() -> Void)?
    var trusted: (ID) -> Bool = { _ in false }
    var unlocked: () -> Bool = { false }
    var send: (SkydivePacket, ID) -> Void = { _, _ in }

    private let output: SkydiveOutput
    private var peers = Set<ID>()
    private var owner: ID?
    private var generation = UUID()
    private var watchdog: Task<Void, Never>?
    private var deadline: TimeInterval = 0
    private var nextStart: TimeInterval = 0
    private let now: () -> TimeInterval

    init(output: SkydiveOutput, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.output = output
        self.now = now
    }

    /// Only called by the Mac menu or when restoring its locally saved preference.
    package func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        enabled = value
        if value && state == .checkMicrophone { state = .idle }
        refresh()
    }

    package func stopListening() {
        finish(.idle)
    }

    func leave(_ id: ID) {
        peers.remove(id)
        if owner == id { finish(.idle) }
    }

    func refresh(interrupted: Bool = false) {
        if interrupted || !available { finish(.idle) }
        for id in peers where trusted(id) {
            if owner != id { send(available ? .ready : .disabled, id) }
        }
    }

    private var available: Bool { enabled && unlocked() && state != .checkMicrophone }

    func receive(_ packet: SkydivePacket, from id: ID, arrivedUnlocked: Bool, at arrival: TimeInterval) {
        guard trusted(id) else { leave(id); return }
        if packet == .probe { peers.insert(id) }
        guard peers.contains(id) else { return }
        guard available, arrivedUnlocked else {
            if owner == id { finish(.disabled) }
            else if packet == .probe || packet == .start || packet == .stop || packet == .mute || packet == .resume {
                send(.disabled, id)
            }
            return
        }
        let time = now()
        switch packet {
        case .probe:
            if owner != id { send(.ready, id) }
        case .start:
            guard owner == nil else {
                if owner != id { send(.busy, id) }
                return
            }
            guard time >= nextStart, time - arrival < 1 else { send(.failed, id); return }
            nextStart = time + 0.75
            owner = id
            let attempt = UUID()
            generation = attempt
            state = .starting
            deadline = time + 14   // Includes a cold launch, revealing the launcher and checking the audio route.
            watchdog = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
                    guard let self, self.generation == attempt else { return }
                    self.check()
                }
            }
            output.start(authorized: { [weak self] in
                guard let self, self.generation == attempt, self.owner == id, self.state == .starting else { return false }
                return self.trusted(id) && self.available && self.now() < self.deadline
            }, onListening: { [weak self] in
                guard let self, self.generation == attempt, self.state == .starting else { return }
                guard self.available, self.trusted(id), self.now() < self.deadline else { self.finish(.failed); return }
                self.state = .listening
                self.deadline = self.now() + 2.5
                self.send(.listening, id)
            }, onStopped: { [weak self] issue, clean in
                guard let self, self.generation == attempt else { return }
                self.finish(issue.map(SkydivePacket.issue) ?? .idle, alreadyStopped: clean)
            })
        case .stop:
            if owner == id { finish(.idle) } else { send(.idle, id) }
        case .mute, .resume:
            // A muted turn keeps BlackHole selected. Only the same phone can renew it
            // (once a second) or resume. PCM never extends a muted turn's deadline.
            guard owner == id, state == .muted || (state == .listening && packet == .mute) else { return }
            guard time < deadline, time - arrival < 1, output.clearAudio() else { finish(.failed); return }
            if packet == .mute {
                state = .muted
                deadline = arrival + 3
                send(.muted, id)
            } else {
                state = .listening
                deadline = time + 2.5
                send(.listening, id)
            }
        case .pcm(let bytes):
            guard owner == id, state == .listening else { return }
            guard time < deadline, time - arrival < 0.3, bytes.count == SkydivePacket.byteCount,
                  output.write(bytes) else { finish(.failed); return }
            deadline = arrival + 1.5
        default: break
        }
    }

    func check() {
        guard let id = owner else { return }
        guard trusted(id), available else { finish(.disabled); return }
        if now() >= deadline { finish(state == .starting ? .issue(.timedOut) : .failed) }
    }

    private func finish(_ response: SkydivePacket, alreadyStopped: Bool? = nil) {
        guard let id = owner else { return }
        // Invalidate callbacks before touching AX or Core Audio. A delayed callback
        // from this turn must never acknowledge or end its successor.
        owner = nil
        generation = UUID()
        watchdog?.cancel()
        watchdog = nil
        let clean = alreadyStopped ?? output.stop()
        state = clean ? .idle : .checkMicrophone
        if peers.contains(id), trusted(id) { send(clean ? response : .issue(.checkMicrophone), id) }
        if !clean {
            // Do not allow another turn until the Mac user checks the mic and
            // explicitly switches voice off and on again.
            for peer in peers where trusted(peer) { send(.disabled, peer) }
        }
    }
}
