import Foundation

@MainActor
private final class FakeOutput: SkydiveOutput {
    var started = 0, writes = 0, clears = 0, stops = 0
    var writeOK = true, clearOK = true, stopOK = true
    var recovered: (@MainActor () -> Void)?
    func recover(onRecovered: @escaping @MainActor () -> Void) { recovered = onRecovered }
    var ready: (@MainActor () -> Void)?
    var ended: (@MainActor (SkydivePacket.Issue?, Bool) -> Void)?
    var authorized: (@MainActor () -> Bool)?

    func start(authorized: @escaping @MainActor () -> Bool,
               onListening: @escaping @MainActor () -> Void,
               onStopped: @escaping @MainActor (SkydivePacket.Issue?, Bool) -> Void) {
        started += 1
        self.authorized = authorized
        ready = onListening
        ended = onStopped
    }
    func write(_ pcm: Data) -> Bool { writes += 1; return writeOK }
    func clearAudio() -> Bool { clears += 1; return clearOK }
    func stop() -> Bool { stops += 1; return stopOK }
}

@main
struct Checks {
    static func checkRoutes() {
        precondition(TailscalePolicy.provider("io.tailscale.ipn.macsys.network-extension"))
        precondition(TailscalePolicy.provider("io.tailscale.ipn.macos"))
        for fake in [nil, "Tailscale", "io.tailscale.ipn.macsys.fake", "WireGuard"] {
            precondition(!TailscalePolicy.provider(fake))
        }
        for (local, remote) in [("100.64.0.1", "100.127.255.254"),
                                ("fd7a:115c:a1e0::1", "fd7a:115c:a1e0:ffff::ff")] {
            let ip = IPBytes.parse(local)!
            let provider: TailscalePolicy.Interfaces = ["utun4": [ip]]
            let interfaces = OriginPolicy.Interfaces(kind: ["utun4": .tunnel], owner: [ip: "utun4"])
            func allows(_ peer: String, _ destination: String?, _ metadata: TailscalePolicy.Interfaces,
                        via path: OriginPolicy.Interfaces, home: Bool = false, scope: String? = nil) -> Bool {
                TailscalePolicy.allows(remoteDoor: !home, remote: peer, local: destination, scope: scope,
                                       interfaces: path, providers: metadata)
            }
            precondition(allows(remote, local, provider, via: interfaces))
            precondition(!allows(remote, local, provider, via: interfaces, home: true))
            precondition(!allows(remote, local, provider, via: interfaces, scope: "en0"))
            precondition(!allows(remote, local, [:], via: interfaces))
            precondition(!allows(remote, nil, provider, via: interfaces))
            precondition(!allows(remote, local, ["utun3": [ip]], via: interfaces))
            precondition(!allows(remote, local, provider, via: .init(kind: ["utun4": .lan], owner: [ip: "utun4"])))
            for bad in [local, "localhost", "127.0.0.1", "10.0.0.1", "100.63.255.255", "100.128.0.0",
                        "192.168.1.1", "fd7a:115c:a1e1::1", "::1", "fe80::1", "2001:db8::1"] {
                precondition(!allows(bad, local, provider, via: interfaces))
                precondition(!allows(remote, bad, provider, via: interfaces) || bad == local)
            }
        }
        print("Tailscale provider, tunnel, IPv4 and IPv6 restrictions OK")
    }

    @MainActor static func main() {
        checkRoutes()
        let a = NSObject(), b = NSObject()
        defer { withExtendedLifetime((a, b)) {} }
        let first = ObjectIdentifier(a), second = ObjectIdentifier(b)
        let pcm = SkydivePacket.pcm(Data(repeating: 5, count: SkydivePacket.byteCount))
        var time = 0.0, unlocked = true
        var paired: Set<ObjectIdentifier> = [first, second]
        var replies = [ObjectIdentifier: SkydivePacket]()
        let output = FakeOutput()
        let host = SkydiveHost(output: output, now: { time })
        host.trusted = { paired.contains($0) }
        host.unlocked = { unlocked }
        host.send = { replies[$1] = $0 }
        @MainActor func issue(_ packet: SkydivePacket, secondPhone: Bool = false, open: Bool = true, delay: Double = 0) {
            host.receive(packet, from: secondPhone ? second : first, arrivedUnlocked: open, at: time - delay)
        }
        @MainActor func begin() {
            time += 1
            issue(.start)
            precondition(host.state == .starting)
            output.ready?()
            precondition(host.state == .listening && replies[first] == .listening)
        }

        issue(.start) // no probe yet
        precondition(replies.isEmpty)
        issue(.probe)
        issue(.start)
        precondition(!host.enabled && replies[first] == .disabled && output.started == 0)
        var receipts: [Data] = []
        let receipt = Data(repeating: 7, count: 16)
        host.phoneCurrent = { receipts.append($0) }
        issue(.phoneCurrent(receipt), open: false)
        issue(.phoneCurrent(receipt), delay: 3)
        issue(.phoneCurrent(receipt), secondPhone: true)
        precondition(receipts.isEmpty)
        issue(.phoneCurrent(receipt))
        precondition(receipts == [receipt] && !host.enabled)
        var actions: [Bool] = []
        host.updateMac = { install, reply in
            actions.append(install)
            reply(install ? .macInstalling : .macChecking)
        }
        issue(.macCheck, open: false)
        issue(.macInstall, delay: 3)
        issue(.macCheck, secondPhone: true)
        precondition(actions.isEmpty)
        issue(.macCheck)
        issue(.macCheck)
        issue(.macInstall)
        precondition(actions == [false, true] && replies[first] == .macInstalling && !host.enabled)
        host.setEnabled(true)
        precondition(replies[first] == .ready)
        host.installingUpdate = { true }
        issue(.start)
        precondition(output.started == 0 && replies[first] == .busy)
        host.installingUpdate = { false }
        issue(.start, open: false)
        precondition(replies[first] == .failed)
        issue(.start, delay: 2)
        precondition(output.started == 0)
        issue(.probe, secondPhone: true)
        begin()
        issue(.macInstall)
        precondition(actions == [false, true] && replies[first] == .macBlocked)
        issue(.start, secondPhone: true)
        precondition(replies[second] == .busy)
        issue(pcm, secondPhone: true)
        issue(.stop, secondPhone: true)
        precondition(output.writes == 0 && output.stops == 0 && host.state == .listening)
        issue(pcm)
        precondition(output.writes == 1)
        let staleStop = output.ended
        issue(.stop)
        precondition(output.stops == 1 && replies[first] == .idle)
        begin()
        staleStop?(nil, true)
        precondition(host.state == .listening)
        time += 2.6
        host.check()
        precondition(host.state == .idle && replies[first] == .failed)
        begin()
        issue(pcm)
        time += 1.6
        issue(pcm)
        precondition(host.state == .idle && output.writes == 2)
        begin()
        issue(pcm, delay: 0.4)
        precondition(host.state == .listening && output.writes == 2)
        issue(pcm)
        precondition(host.state == .listening && output.writes == 3)
        time += 1.4
        issue(pcm, delay: 0.4)
        time += 0.2
        host.check() // a backlog cannot keep the lease alive
        precondition(host.state == .idle && output.writes == 3)
        begin()
        unlocked = false
        host.refresh(interrupted: true)
        precondition(host.state == .idle && replies[first] == .issue(.macLocked))
        unlocked = true
        host.refresh()
        precondition(host.state == .idle && replies[first] == .ready)
        begin()
        paired.remove(first)
        issue(pcm)
        precondition(host.state == .idle && output.writes == 3)
        issue(.probe)
        issue(.start)
        precondition(host.state == .idle)
        paired.insert(first)
        issue(.probe)
        begin()
        host.leave(first)
        precondition(host.state == .idle)
        issue(.probe)
        begin()
        output.ended?(nil, true)
        precondition(host.state == .idle && replies[first] == .idle)
        begin()
        host.setEnabled(false)
        precondition(host.state == .idle && replies[first] == .disabled)
        host.setEnabled(true)
        time += 1
        issue(.start)
        let canOpen = output.authorized!
        precondition(canOpen())
        unlocked = false
        precondition(!canOpen())
        unlocked = true
        paired.remove(first)
        precondition(!canOpen())
        paired.insert(first)
        time += 14.1
        precondition(!canOpen())
        host.check()
        output.ready?()
        precondition(host.state == .idle && replies[first] == .issue(.timedOut))
        for failure in SkydivePacket.Issue.allCases {
            time += 1
            issue(.start)
            precondition(!canOpen() && output.authorized!())
            output.ended?(failure, true)
            precondition(host.state == .idle && replies[first] == .issue(failure))
            precondition(!output.authorized!())
        }

        // Only the owner can mute or resume, and muting does not relinquish the route.
        begin()
        let starts = output.started, stops = output.stops, writes = output.writes
        issue(.mute, secondPhone: true)
        precondition(host.state == .listening && output.clears == 0)
        issue(.mute)
        precondition(host.state == .muted && replies[first] == .muted && output.clears == 1)
        issue(.start, secondPhone: true)
        precondition(replies[second] == .busy)
        issue(.resume, secondPhone: true)
        issue(.stop, secondPhone: true)
        issue(.start)
        for _ in 1...5 {
            time += 1
            host.check()
            issue(pcm)
            replies[first] = nil
            issue(.mute)
            precondition(host.state == .muted && replies[first] == .muted)
        }
        precondition(output.writes == writes && output.stops == stops)
        issue(.resume)
        precondition(host.state == .listening && replies[first] == .listening)
        issue(pcm)
        precondition(output.writes == writes + 1 && output.started == starts)
        issue(.mute)
        issue(.stop)
        issue(.resume)
        precondition(host.state == .idle && replies[first] == .idle && output.stops == stops + 1)

        // Audio and foreign controls do not extend muted turns. Expired turns
        // cannot be restarted by a delayed heartbeat or a late resume.
        for packet in [SkydivePacket.mute, .resume] {
            begin()
            issue(.mute)
            time += 2
            issue(pcm)
            issue(.mute, secondPhone: true)
            time += 1
            issue(packet)
            precondition(host.state == .idle && replies[first] == .failed)
        }
        begin()
        issue(.mute)
        time += 3
        host.check()
        precondition(host.state == .idle && replies[first] == .failed)
        begin()
        issue(.mute)
        issue(.resume, delay: 1.1)
        precondition(host.state == .idle && replies[first] == .failed)
        begin()
        issue(.mute)
        output.clearOK = false     // lost route
        issue(.resume)
        precondition(host.state == .idle && replies[first] == .failed)
        output.clearOK = true
        begin()
        issue(.mute)
        unlocked = false
        host.check()
        precondition(host.state == .idle && replies[first] == .issue(.macLocked))
        unlocked = true
        begin()
        issue(.mute)
        paired.remove(first)
        host.check()
        precondition(host.state == .idle)
        paired.insert(first)
        issue(.probe) // re-pairing requires a fresh negotiation
        begin()
        issue(.mute)
        host.leave(first)
        precondition(host.state == .idle)
        issue(.probe)
        begin()
        issue(.mute)
        output.ended?(nil, true)
        precondition(host.state == .idle && replies[first] == .idle)
        begin()
        issue(.mute)
        output.stopOK = false
        // A 163 ms handover while stop is waiting for Skydive. A new
        // authenticated peer gets status updates, never the old microphone.
        let oldRecoveryStart = output.started
        let oldWrites = output.writes
        host.leave(first)
        precondition(host.enabled && host.state == .recovering && replies[second] == .issue(.recovering))
        let completed = output.recovered!
        time += 0.163
        issue(.probe)
        precondition(replies[first] == .issue(.recovering))
        issue(.start)
        issue(.resume)
        issue(pcm)
        precondition(output.started == oldRecoveryStart && output.writes == oldWrites)
        completed()
        precondition(host.state == .idle && replies[first] == .ready && replies[second] == .ready)
        precondition(output.started == oldRecoveryStart)
        begin()
        completed() // delayed duplicate
        precondition(host.state == .listening)
        output.ended?(.confirmation, false)
        precondition(host.enabled && host.state == .recovering)
        time += 3.01
        host.check()
        precondition(host.state == .checkMicrophone && replies[first] == .issue(.checkMicrophone))
        host.setEnabled(false)
        host.setEnabled(true)
        issue(.start)
        precondition(host.state == .checkMicrophone && replies[first] == .issue(.checkMicrophone))
        unlocked = false
        output.recovered?()
        precondition(host.state == .idle && replies[first] == .issue(.macLocked))
        unlocked = true
        host.refresh()
        begin()
        host.stopListening()
        host.setEnabled(false)
        output.recovered?()
        precondition(!host.enabled && host.state == .idle && replies[first] == .disabled)
        host.setEnabled(true)
        begin()
        host.leave(first)
        paired.remove(second)
        replies.removeAll()
        output.recovered?()
        precondition(host.state == .idle && replies.isEmpty)
        print("Skydive late frames, handover, recovery and consent changes OK")

        var budget = SkydiveBudget()
        for _ in 0..<12 { precondition(budget.take(pcm, at: 0)) }
        precondition(!budget.take(pcm, at: 0))
        precondition(budget.take(.stop, at: 0))
        for _ in 0..<13 { budget.delivered() }
        for failure in SkydivePacket.Issue.allCases { precondition(!budget.take(.issue(failure), at: 0)) }
        precondition(!budget.take(.listening, at: 0))
        precondition(!budget.take(.muted, at: 0))
        for packet in [SkydivePacket.mute, .resume] {
            precondition(budget.take(packet, at: 0))
            budget.delivered()
        }
        for _ in 0..<6 { precondition(budget.take(pcm, at: 0)); budget.delivered() }
        precondition(!budget.take(pcm, at: 0))
        for i in 1...500 { precondition(budget.take(pcm, at: Double(i) / 50)); budget.delivered() }
        var transfer = SkydiveBudget()
        let ticket = Data(repeating: 6, count: SkydivePacket.ticketSize)
        for control in [SkydivePacket.continuity(ticket), .rejoin(ticket), .rejoinMuted(ticket), .endTurn(ticket)] {
            precondition(transfer.take(control, at: 0))
            transfer.delivered()
        }
        precondition(!transfer.take(.resumable, at: 0))
        precondition(!transfer.take(.rejoin(ticket), at: 0))
        precondition(transfer.take(.stop, at: 0))
        precondition(transfer.take(.rejoin(ticket), at: 1.3))
        var rapid = SkydiveBudget()
        for _ in 0..<12 { precondition(rapid.take(pcm, at: 0)) }
        for _ in 0..<5 { precondition(rapid.take(.mute, at: 0)) }
        precondition(!rapid.take(.resume, at: 0))
        precondition(rapid.take(.stop, at: 0))
        print("Skydive host consent, pairing, ownership, mute, lock, failure, freshness and limits OK")
    }
}
