import Foundation
import StreamProtocol

/// Per connection, on the server queue. The phone sends 50 audio packets a second. A
/// delayed main actor cannot accumulate an unbounded queue of speech, and a flood of
/// audio cannot consume the control allowance needed for Stop.
struct SkydiveBudget {
    private var audio = 18.0, controls = 6.0
    private var transfers = 4.0
    private var last: TimeInterval?
    private var pending = 0

    mutating func take(_ packet: SkydivePacket, at time: TimeInterval) -> Bool {
        let elapsed = max(0, time - (last ?? time))
        last = time
        audio = min(18, audio + 60 * elapsed)
        controls = min(6, controls + 4 * elapsed)
        transfers = min(4, transfers + 0.8 * elapsed)
        switch packet {
        case .pcm:
            guard audio >= 1, pending < 12 else { return false }
            audio -= 1
        case .continuity, .rejoin, .rejoinMuted, .endTurn:
            // A pause can land in the middle of a mute and leave the same
            // socket usable again. Reserve a separate, bounded handover burst.
            guard transfers >= 1, pending < 17 else { return false }
            transfers -= 1
        case .probe, .start, .mute, .resume, .macCheck, .macInstall, .phoneCurrent:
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

/// One authenticated connection at a time owns the microphone. Moving a live
/// turn also requires its in-memory ticket. Pairing alone never resumes voice.
@MainActor
package final class SkydiveHost {
    typealias ID = ObjectIdentifier
    package enum State: Equatable { case idle, starting, listening, muted, reconnecting, recovering, checkMicrophone }

    package private(set) var enabled = false
    package private(set) var state = State.idle {
        didSet { if oldValue != state { onChange?() } }
    }
    package var onChange: (() -> Void)?
    var trusted: (ID) -> Bool = { _ in false }
    var fingerprint: (ID) -> Data? = { _ in nil }
    var paired: (Data) -> Bool = { _ in false }
    var unlocked: () -> Bool = { false }
    var send: (SkydivePacket, ID) -> Void = { _, _ in }

    // The updater accepts only two fixed actions from a live paired session.
    package var phoneCurrent: (@MainActor (Data) -> Void)?
    package var updateMac: (@MainActor (Bool, @escaping @MainActor (SkydivePacket) -> Void) -> Void)?
    package var installingUpdate: @MainActor () -> Bool = { false }
    private var nextCheck: TimeInterval = 0
    private let output: SkydiveOutput
    private var peers = Set<ID>()
    private var owner: ID?
    private struct Ticket {
        let value: Data
        let device: Data
    }
    private var ticket: Ticket?
    private var suspendedMuted = false
    private var lastSignal: TimeInterval = 0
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

    func leave(_ id: ID, dropped: Bool = false) {
        peers.remove(id)
        guard owner == id else { return }
        guard dropped, let ticket, available, paired(ticket.device),
              state == .listening || state == .muted, now() < deadline,
              output.clearAudio() else { finish(.idle); return }
        // No samples can pass in this state. Keep BlackHole selected and the
        // previous turn alive only until its existing, non-renewable deadline.
        suspendedMuted = state == .muted
        owner = nil
        state = .reconnecting
        print("Skydive: audio paused while reconnecting.")
    }

    private func matches(_ value: Data, from id: ID) -> Bool {
        guard let ticket, ticket.value == value, fingerprint(id) == ticket.device,
              paired(ticket.device) else { return false }
        return true
    }

    private func transfer(_ value: Data, muted: Bool, from id: ID, arrival: TimeInterval) {
        let time = now()
        guard matches(value, from: id), time < deadline,
              time - arrival < 1, state == .reconnecting || state == .muted || state == .listening,
              muted || !(state == .muted || (state == .reconnecting && suspendedMuted))
        else { send(.idle, id); return }
        guard output.clearAudio() else { finish(.failed); send(.idle, id); return }
        // The replacement socket can arrive before the old one's close. Invalidate
        // the old owner and consume the ticket before acknowledging either socket.
        let old = owner
        owner = id
        ticket = nil
        state = muted ? .muted : .listening
        lastSignal = arrival
        deadline = arrival + (muted ? 3 : 2.5)
        if let old, old != id, peers.contains(old), trusted(old) { send(.idle, old) }
        send(muted ? .muted : .listening, id)
        print("Skydive: paired phone rejoined its existing turn.")
    }

    func refresh(interrupted: Bool = false) {
        if interrupted || !available { finish(.idle) }
        for id in peers where trusted(id) {
            if owner != id { send(availability, id) }
        }
    }

    // Only a locally disabled preference warrants telling a peer to change Mac permissions.
    private var availability: SkydivePacket {
        guard unlocked() else { return .issue(.macLocked) }
        guard enabled else { return .disabled }
        if state == .recovering { return .issue(.recovering) }
        if state == .checkMicrophone { return .issue(.checkMicrophone) }
        return .ready
    }

    private var available: Bool { availability == .ready }

    func receive(_ packet: SkydivePacket, from id: ID, arrivedUnlocked: Bool, at arrival: TimeInterval) {
        guard trusted(id) else {
            // A socket can have reached .cancelled after a final read. Do
            // not let buffered samples from it clear a valid handover.
            leave(id, dropped: packet != .stop && fingerprint(id) != nil)
            return
        }
        if packet == .probe { peers.insert(id) }
        guard peers.contains(id) else { return }
        if case .phoneCurrent(let receipt) = packet {
            guard arrivedUnlocked, unlocked(), now() - arrival < 2 else { return }
            phoneCurrent?(receipt)
            return
        }
        if packet == .macCheck || packet == .macInstall {
            guard arrivedUnlocked, unlocked() else { send(.macUnlock, id); return }
            let time = now()
            guard state == .idle, time - arrival < 2, let updateMac,
                  packet == .macInstall || time >= nextCheck else { send(.macBlocked, id); return }
            if packet == .macCheck { nextCheck = time + 10 }
            updateMac(packet == .macInstall) { [weak self] response in
                guard let self, self.peers.contains(id), self.trusted(id), self.unlocked() else { return }
                self.send(response, id)
            }
            return
        }
        guard available, arrivedUnlocked else {
            // A queued command may predate an unlock. Reject it without latching a stale lock.
            if owner == id { finish(.idle) }
            else if available && packet == .start { send(.failed, id); return }
            if case .pcm = packet { return }
            send(available && packet != .probe ? .idle : availability, id)
            return
        }
        let time = now()
        switch packet {
        case .probe:
            if owner != id || ticket != nil { send(.ready, id) }
        case .continuity(let value):
            guard id == owner, ticket == nil, value.count == SkydivePacket.ticketSize,
                  let key = fingerprint(id), paired(key), time < deadline,
                  state == .listening || state == .muted else { return }
            ticket = Ticket(value: value, device: key)
            deadline = lastSignal + SkydivePacket.reconnectWindow
            send(.resumable, id)
        case .rejoin(let value), .rejoinMuted(let value):
            transfer(value, muted: packet == .rejoinMuted(value), from: id, arrival: arrival)
        case .endTurn(let value):
            if matches(value, from: id) { finish(.idle) }
            send(.idle, id)
        case .start:
            if state == .reconnecting, time >= deadline { finish(.idle) }
            guard owner == nil && state == .idle && !installingUpdate() else {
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
                self.lastSignal = self.now()
                self.deadline = self.lastSignal + 2.5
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
            lastSignal = arrival
            if packet == .mute {
                state = .muted
                deadline = arrival + (ticket == nil ? 3 : SkydivePacket.reconnectWindow)
                send(.muted, id)
            } else {
                state = .listening
                deadline = time + (ticket == nil ? 2.5 : SkydivePacket.reconnectWindow)
                send(.listening, id)
            }
        case .pcm(let bytes):
            guard owner == id, state == .listening else { return }
            guard time < deadline else { finish(.failed); return }
            // Drop late speech without playing it or renewing the lease. A single
            // scheduler hitch should not disconnect a stream with fresh audio behind it.
            guard time - arrival < 0.3 else { return }
            guard bytes.count == SkydivePacket.byteCount, output.write(bytes) else { finish(.failed); return }
            lastSignal = arrival
            deadline = arrival + (ticket == nil ? 1.5 : SkydivePacket.reconnectWindow)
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
        if state == .reconnecting {
            guard let ticket, available, paired(ticket.device), now() < deadline else {
                finish(.idle)
                return
            }
            return
        }
        guard let id = owner else { return }
        guard available else { finish(availability); return }
        guard trusted(id) else { leave(id, dropped: fingerprint(id) != nil); return }
        if now() >= deadline { finish(state == .starting ? .issue(.timedOut) : .failed) }
    }

    private func finish(_ response: SkydivePacket, alreadyStopped: Bool? = nil) {
        guard owner != nil || state == .reconnecting else { return }
        let id = owner
        ticket = nil
        suspendedMuted = false
        // Invalidate callbacks before touching AX or Core Audio. A delayed callback
        // from this turn must never acknowledge or end its successor.
        owner = nil
        generation = UUID()
        watchdog?.cancel()
        watchdog = nil
        let clean = alreadyStopped ?? output.stop()
        // End capture even on an older client that cannot decode a recovery status.
        if let id, peers.contains(id), trusted(id) { send(response, id) }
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
