
/// Both directions cross the production wire format. A lost socket may still
/// look ready on the Mac when its replacement authenticates.
@MainActor
private final class Session {
    let clock = DispatchQueue.main
    let old = NWConnection(), replacement = NWConnection()
    let sibling = NWConnection(), stranger = NWConnection()
    let phone = SkydiveVoice()
    let output = FakeOutput()
    let host: SkydiveHost
    let deviceKey = Data(repeating: 1, count: 32)
    let strangerKey = Data(repeating: 2, count: 32)
    var unlocked = true
    var paired = true
    var replies: [ObjectIdentifier: [SkydivePacket]] = [:]
    var budgets: [ObjectIdentifier: SkydiveBudget] = [:]
    var registrations: [Data] = []

    init() {
        host = SkydiveHost(output: output)
        host.unlocked = { [unowned self] in self.unlocked }
        host.fingerprint = { [unowned self] id in
            id == ObjectIdentifier(self.stranger) ? self.strangerKey : self.deviceKey
        }
        host.paired = { [unowned self] key in
            key == self.strangerKey || (key == self.deviceKey && self.paired)
        }
        host.trusted = { [unowned self] id in
            [self.old, self.replacement, self.sibling, self.stranger].contains {
                ObjectIdentifier($0) == id && $0.state == .ready
            } && self.host.fingerprint(id).map(self.host.paired) == true
        }
        host.send = { [unowned self] packet, id in
            let wire = packet.message.serialized()
            self.replies[id, default: []].append(SkydivePacket(payload: wire.dropFirst(StreamMessage.headerLength))!)
        }
        host.setEnabled(true)
        phone.sceneChanged(.active)
        attach(old)
        phone.toggle()
        AVAudioApplication.grant(true)
        exchange(old)
        precondition(host.state == .starting)
        output.ready?()
        exchange(old)
        precondition(host.state == .listening && phone.phase == .listening && registrations.count == 1)
        sample()
        exchange(old)
        precondition(output.writes == 1)
    }

    func sample() {
        let room = DispatchSemaphore(value: 0)
        SkydiveInput.active!.frame(Data(repeating: 42, count: SkydivePacket.byteCount), room)
        clock.advance()
        precondition(room.wait(timeout: .now()) == .success)
    }

    func attach(_ connection: NWConnection) {
        phone.attach(connection, mac: SavedMac(fingerprintData: connection.pin))
        exchange(connection)
    }

    func send(_ packet: SkydivePacket, from c: NWConnection) {
        let id = ObjectIdentifier(c)
        let now = clock.systemUptime
        precondition(budgets[id, default: SkydiveBudget()].take(packet, at: now))
        if case .continuity(let value) = packet { registrations.append(value) }
        host.receive(packet, from: id, arrivedUnlocked: unlocked, at: now)
        budgets[id]!.delivered()
    }

    func exchange(_ c: NWConnection) {
        let id = ObjectIdentifier(c)
        clock.advance()
        while !c.sent.isEmpty || replies[id]?.isEmpty == false {
            while !c.sent.isEmpty { send(c.sent.removeFirst(), from: c) }
            while replies[id]?.isEmpty == false {
                phone.receive(replies[id]!.removeFirst(), from: c)
            }
        }
    }

    func dropOld() {
        old.state = .cancelled
        host.leave(ObjectIdentifier(old), dropped: true)
    }

    func lose() {
        phone.transportLost()
        precondition(phone.phase == .reconnecting && SkydiveInput.active == nil)
    }

    func finish() {
        phone.detach()
        host.stopListening()
        precondition(host.state == .idle && output.started == 1 && output.stops == 1 && SkydiveInput.active == nil)
    }
}

@main
private enum Checks {
    @MainActor static func main() {
        for dropFirst in [false, true] {
            for state in [SkydiveVoice.Phase.listening, .muting, .muted] {
                let s = Session()
                if state != .listening { s.phone.microphone() }
                if state == .muted { s.exchange(s.old) }
                precondition(s.phone.phase == state)
                s.lose()
                if dropFirst { s.dropOld() }
                s.clock.advance(0.163)

                // A sibling scene knows the same device key but has no ticket.
                // A different paired device cannot use this ticket even if given it.
                s.send(.probe, from: s.sibling)
                s.send(.rejoin(Data(repeating: 0, count: 16)), from: s.sibling)
                s.send(.resume, from: s.sibling)
                s.send(.probe, from: s.stranger)
                s.send(.rejoin(s.registrations[0]), from: s.stranger)
                s.send(.endTurn(s.registrations[0]), from: s.stranger)
                for peer in [s.sibling, s.stranger] {
                    let responses = s.replies[ObjectIdentifier(peer)] ?? []
                    precondition(!responses.contains(.listening) && !responses.contains(.muted))
                }

                s.attach(s.replacement)
                precondition(s.registrations.count == 2 && s.registrations[0] != s.registrations[1])
                precondition(s.output.started == 1 && s.output.stops == 0)
                if !dropFirst {
                    s.send(.pcm(Data(repeating: 1, count: SkydivePacket.byteCount)), from: s.old)
                    s.send(.stop, from: s.old)
                    s.dropOld()
                }
                s.send(.rejoin(s.registrations[0]), from: s.sibling) // spent ticket
                precondition(s.output.writes == 1 && s.output.stops == 0)
                if state != .listening {
                    precondition(s.phone.phase == .muted && s.host.state == .muted && SkydiveInput.active == nil)
                    s.clock.advance(1)
                    s.exchange(s.replacement)
                    s.phone.microphone()
                    s.exchange(s.replacement)
                }
                precondition(s.phone.phase == .listening && s.host.state == .listening)
                s.sample()
                s.exchange(s.replacement)
                precondition(s.output.writes == 2)
                s.phone.toggle()
                s.exchange(s.replacement)
                precondition(s.host.state == .idle && s.phone.phase == .ready)
                s.finish()
            }
        }

        // A brief stall with no socket change can fill the eight-frame
        // queue. No old sample is needed to keep the turn alive for 5 s.
        for muted in [false, true] {
            let s = Session()
            if muted {
                s.phone.microphone()
                s.exchange(s.old)
            }
            s.clock.advance(3.1)
            s.host.check()
            if !muted { s.sample() }
            s.exchange(s.old)
            precondition(s.phone.phase == (muted ? .muted : .listening))
            precondition(s.host.state == (muted ? .muted : .listening))
            precondition(s.output.writes == (muted ? 1 : 2))
            s.finish()
        }

        // Network.framework may deliver .waiting then .ready on the very
        // same socket. A mute reply already in flight cannot reopen capture.
        for muted in [false, true] {
            let s = Session()
            if muted {
                s.phone.microphone()
                s.send(s.old.sent.removeFirst(), from: s.old)
            }
            s.lose()
            s.clock.advance(0.163)
            s.attach(s.old)
            precondition(s.phone.phase == (muted ? .muted : .listening))
            precondition(s.host.state == (muted ? .muted : .listening))
            precondition(s.registrations.count == 2 && s.registrations[0] != s.registrations[1])
            precondition(s.output.started == 1 && s.output.stops == 0)
            s.phone.stop()
            s.exchange(s.old)
            precondition(s.host.state == .idle)
            s.finish()
        }

        // A cancel while the same socket is waiting discards the ticket
        // immediately. Restoring transport can only stop the stranded turn.
        do {
            let s = Session()
            s.lose()
            s.phone.stop()
            s.attach(s.old)
            precondition(s.phone.phase == .ready && s.host.state == .idle)
            precondition(s.output.stops == 1 && SkydiveInput.active == nil)
            s.finish()
        }

        for action in ["mac stop", "phone stop", "background", "lock", "disable", "unpair", "timeout"] {
            let s = Session()
            s.lose()
            s.dropOld()
            switch action {
            case "mac stop": s.host.stopListening()
            case "phone stop": s.phone.toggle()
            case "background": s.phone.sceneChanged(.background); s.phone.sceneChanged(.active)
            case "lock":
                s.unlocked = false
                s.host.refresh(interrupted: true)
                s.unlocked = true
                s.host.refresh()
            case "disable": s.host.setEnabled(false); s.host.setEnabled(true)
            case "unpair": s.paired = false; s.host.check(); s.paired = true
            default: s.clock.advance(SkydivePacket.reconnectWindow + 0.01); s.host.check()
            }
            s.attach(s.replacement)
            precondition(SkydiveInput.active == nil && s.output.writes == 1 && s.output.started == 1)
            s.clock.advance(SkydivePacket.reconnectWindow + 0.01)
            s.host.check()
            s.exchange(s.replacement)
            precondition(s.host.state == .idle && SkydiveInput.active == nil)
            s.finish()
        }

        // Handshake already sent. The user presses Stop before hearing back.
        let s = Session()
        s.lose()
        s.dropOld()
        let c = s.replacement
        s.phone.attach(c, mac: SavedMac(fingerprintData: c.pin))
        s.send(c.sent.removeFirst(), from: c)
        s.phone.receive(s.replies[ObjectIdentifier(c)]!.removeFirst(), from: c)
        s.send(c.sent.removeFirst(), from: c)
        precondition(s.phone.phase == .reconnecting && s.host.state == .listening)
        s.phone.stop()
        s.exchange(c)
        precondition(SkydiveInput.active == nil && s.host.state == .idle)
        s.finish()
        print("Skydive handover, delayed acknowledgements, device and scene isolation, mute and cancellation OK")
    }
}
