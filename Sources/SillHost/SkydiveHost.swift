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
    func recover(onRecovered: @escaping @MainActor () -> Void)
}

/// One authenticated connection owns the microphone, even if a second connection
/// has the same pairing key. A connection, an unlock or a probe never opens it.
@MainActor
package final class SkydiveHost {
    typealias ID = ObjectIdentifier
    package enum State: Equatable { case idle, starting, listening, muted, recovering, checkMicrophone }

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
        // A permission change cannot clear an outstanding microphone safety check.
        refresh()
    }

    package func stopListening() {
        finish(.idle)
    }

    func leave(_ id: ID) {
        peers.remove(id)
        if owner == id {
            print("Skydive: owner disconnected, ending the voice turn.")
            finish(.idle)
        }
    }

    func refresh(interrupted: Bool = false) {
        if interrupted || !available { finish(.idle) }
        for id in peers where trusted(id) {
            if owner != id { send(availability, id) }
        }
    }

    // Only a locally disabled preference warrants telling a peer to change Mac permissions.
    private var availability: SkydivePacket {
        guard enabled else { return .disabled }
        guard unlocked() else { return .issue(.macLocked) }
        if state == .recovering { return .issue(.recovering) }
        if state == .checkMicrophone { return .issue(.checkMicrophone) }
        return .ready
    }

    private var available: Bool { availability == .ready }

    func receive(_ packet: SkydivePacket, from id: ID, arrivedUnlocked: Bool, at arrival: TimeInterval) {
        guard trusted(id) else { leave(id); return }
        if packet == .probe { peers.insert(id) }
        guard peers.contains(id) else { return }
        guard available, arrivedUnlocked else {
            // A queued command may predate an unlock. Reject it without latching a stale lock.
            if owner == id { finish(.idle) }
            else if available && packet == .start { send(.failed, id); return }
            if packet == .probe || packet == .start || packet == .stop || packet == .mute || packet == .resume {
                send(availability, id)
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
            guard time < deadline else { finish(.failed); return }
            // Drop late speech without playing it or renewing the lease. A single
            // scheduler hitch should not disconnect a stream with fresh audio behind it.
            guard time - arrival < 0.3 else { return }
            guard bytes.count == SkydivePacket.byteCount, output.write(bytes) else { finish(.failed); return }
            deadline = arrival + 1.5
        default: break
        }
    }

    func check() {
        if state == .recovering, now() >= deadline {
            state = .checkMicrophone
            print("Skydive: still waiting for verified mute or Skydive exit. The phone microphone is off.")
            refresh()
            return
        }
        guard let id = owner else { return }
        guard trusted(id), available else { finish(availability); return }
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
        // End capture even on an older client that cannot decode a recovery status.
        if peers.contains(id), trusted(id) { send(response, id) }
        if clean { state = .idle; return }

        let attempt = generation
        state = .recovering
        print("Skydive: phone audio stopped. Verifying mute before restoring Mac input.")
        deadline = now() + 3
        refresh()
        watchdog = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard let self, self.generation == attempt else { return }
            self.check()
        }
        output.recover { [weak self] in
            guard let self, self.generation == attempt,
                  self.state == .recovering || self.state == .checkMicrophone else { return }
            self.watchdog?.cancel()
            self.watchdog = nil
            self.state = .idle
            print("Skydive: microphone safety check complete.")
            // Re-evaluate consent, lock and trust on the live sockets only.
            self.refresh()
        }
    }
}
