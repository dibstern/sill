import AVFAudio
import Network
import StreamProtocol
import SwiftUI

/// One scene, one pinned session. All state changes, including permission results and audio failures,
/// run on main like StreamClient. Voice goes straight to the authenticated socket for this turn.
/// Only the active turn's one-use rejoin ticket crosses a handover. No audio is replayed.
final class SkydiveVoice: ObservableObject {
    enum Phase {
        case hidden, disabled, macLocked, recovering, checkMicrophone
        case ready, requesting, permitted, starting, listening, muting, muted, resuming, reconnecting, stopping
        var unavailable: Bool {
            switch self {
            case .hidden, .disabled, .macLocked, .recovering, .checkMicrophone: return true
            default: return false
            }
        }
        var active: Bool { !unavailable && self != .ready }
        var canCapture: Bool { self == .starting || self == .resuming }
    }
    @Published private(set) var phase: Phase = .hidden
    @Published private(set) var retryVoice = false
    @Published var warning: String?
    private var pendingStart: (id: UUID, until: TimeInterval)?
    @Published private(set) var macUpdate: SkydivePacket?
    private var updateID = UUID()

    func confirmCurrent(_ receipt: Data, from connection: NWConnection) {
        guard peer === connection, receipt.count == SkydivePacket.ticketSize else { return }
        send(.phoneCurrent(receipt))
    }

    func requestMacUpdate(install: Bool) {
        guard peer?.state == .ready, !phase.active, scene == .active else {
            macUpdate = .macBlocked
            return
        }
        guard !install || macUpdate == .macStaged else { return }
        let action: SkydivePacket = install ? .macInstall : .macCheck
        macUpdate = action
        send(action)
        let id = UUID()
        updateID = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.updateID == id, self.macUpdate == action else { return }
            self.macUpdate = .macError
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 600) { [weak self] in
            guard let self, self.updateID == id,
                  self.macUpdate == .macChecking || self.macUpdate == .macInstalling else { return }
            self.macUpdate = .macError
        }
    }

    var onTurnEnded: (() -> Void)?
    private weak var peer: NWConnection?
    private weak var interruptedPeer: NWConnection?
    private var scene: ScenePhase = .inactive
    private var turn = UUID()
    private var mic: SkydiveInput?
    private var lastFrame: TimeInterval = 0
    private var lastMutedReply: TimeInterval = 0
    private var macPin: Data?
    private var ticket: Data?
    private var resumable = false

    /// Repeated connection failures share the first deadline. A mute in flight
    /// counts as muted even if its reply was lost. Unmute must be acknowledged.
    private struct Handover {
        let deadline: TimeInterval
        let muted: Bool
        var awaitingReply = false
    }
    private var handover: Handover?
    private var interruptions: SkydiveInterruptions?
    private static let grace = SkydivePacket.reconnectWindow

    func attach(_ connection: NWConnection, mac: SavedMac) {
        guard peer !== connection else { return }
        guard let pin = mac.fingerprintData, RemoteTLS.negotiatedALPN(connection) == RemoteTLS.sessionALPN,
              RemoteTLS.peerFingerprint(connection) == pin else { detach(); return }
        let cancelledOnThisPath = interruptedPeer === connection && phase != .reconnecting
        if phase != .reconnecting || pin != macPin || peer != nil { detach() }
        macPin = pin
        peer = connection
        // Stop may have been tapped while the original socket was waiting.
        // Do not leave the Mac's old owner alive when that same path returns.
        if cancelledOnThisPath { send(.stop) }
        interruptedPeer = nil
        probe()
    }

    /// Only the session's automatic reconnect path calls this. Teardown, switching
    /// Macs, closing a scene and a deliberate Disconnect always call detach().
    func transportLost() {
        macUpdate = nil
        if phase == .reconnecting {
            if let peer { interruptedPeer = peer }
            peer = nil
            handover?.awaitingReply = false
            return
        }
        guard resumable, ticket != nil, macPin != nil, scene == .active,
              phase == .listening || phase == .muted || phase == .muting || phase == .resuming
        else { detach(); return }

        interruptedPeer = peer
        peer = nil
        handover = Handover(deadline: ProcessInfo.processInfo.systemUptime + Self.grace,
                            muted: phase != .listening)
        reset(.reconnecting) // close the local microphone and invalidate queued frames first
        let id = turn
        interruptions = SkydiveInterruptions { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.turn == id else { return }
                self.stop()
            }
        }
        expire(.reconnecting, after: Self.grace)
    }

    /// A new ticket is registered before the first audio can leave this controller.
    /// Old hosts ignore it and never send the opt-in acknowledgement.
    private func registerTurn() {
        let value = withUnsafeBytes(of: UUID().uuid) { Data($0) }
        ticket = value
        resumable = false
        send(.continuity(value))
    }

    private var canRejoin: Bool {
        guard let handover else { return false }
        return phase == .reconnecting && resumable && ticket != nil && scene == .active
            && peer?.state == .ready && ProcessInfo.processInfo.systemUptime < handover.deadline
            && AVAudioApplication.shared.recordPermission == .granted
    }

    private func requestRejoin() {
        guard let pending = handover, !pending.awaitingReply else { return }
        guard canRejoin, let ticket else { stop(); return }
        handover?.awaitingReply = true
        send(pending.muted ? .rejoinMuted(ticket) : .rejoin(ticket))
    }

    private func rejoined(muted: Bool) {
        guard let pending = handover, pending.awaitingReply else { return }
        guard canRejoin, muted || !pending.muted else { stop(); return }
        reset(muted ? .muted : .resuming)
        registerTurn()
        if muted {
            lastMutedReply = ProcessInfo.processInfo.systemUptime
            keepMuted(turn)
        } else {
            capture()
        }
    }

    func detach() {
        retryVoice = false
        macUpdate = nil
        updateID = UUID()
        defer { interruptedPeer = nil }
        guard peer != nil || phase != .hidden || warning != nil else { return }
        stop()
        peer = nil
        macPin = nil
        warning = nil
        reset(.hidden)
    }

    /// The first catalog can arrive before the host is ready for voice. Retry only the
    /// status request and only on the same pinned session, never Start or microphone data.
    private func probe() {
        guard let peer else { return }
        send(.probe)
        let id = turn
        for delay in [0.75, 2.25] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak peer] in
                guard let self, let peer, self.turn == id, self.peer === peer, peer.state == .ready,
                      self.phase == .hidden || (self.phase == .reconnecting && self.handover?.awaitingReply == false)
                else { return }
                self.send(.probe)
            }
        }
    }

    func sceneChanged(_ new: ScenePhase) {
        scene = new
        // iOS temporarily makes the scene inactive for the permission sheet itself.
        if new == .active {
            if phase == .disabled || phase == .macLocked { send(.probe) }
            if phase == .permitted { begin() }
        } else if new == .background || (phase != .requesting && phase != .permitted) {
            stop()
        }
    }

    func microphone() {
        switch phase {
        case .listening:
            // Cut capture and invalidate enqueued samples before any network round trip.
            reset(.muting)
            send(.mute)
            expire(.muting, after: Self.grace)
        case .muted:
            guard scene == .active, peer?.state == .ready,
                  AVAudioApplication.shared.recordPermission == .granted else { stop(); return }
            turn = UUID()
            phase = .resuming
            send(.resume)
            expire(.resuming, after: Self.grace)
        case .ready, .hidden, .disabled, .macLocked, .recovering, .checkMicrophone: toggle()
        case .requesting, .permitted, .starting, .resuming, .reconnecting: stop()
        case .muting, .stopping: break
        }
    }

    private func keepMuted(_ id: UUID) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.turn == id, self.phase == .muted else { return }
            guard self.scene == .active,
                  ProcessInfo.processInfo.systemUptime - self.lastMutedReply < Self.grace
            else { self.stop(); return }
            guard self.peer?.state == .ready else { self.transportLost(); return }
            self.send(.mute)
            self.keepMuted(id)
        }
    }

    private var availabilityHelp: String? {
        switch phase {
        case .hidden:
            return "Waiting for voice status. Check that the Mac is paired, unlocked and running an up-to-date version of Sill Voice."
        case .disabled:
            return "The Mac reports voice is off. Disconnect all devices, choose Allow Skydive Voice in the Mac’s waveform menu, then reconnect."
        case .macLocked: return Self.explain(.macLocked)
        case .recovering: return Self.explain(.recovering)
        case .checkMicrophone: return Self.explain(.checkMicrophone)
        default: return nil
        }
    }

    func toggle() {
        // Older Macs also sent disabled during a lock or interrupted stop.
        // Keep this tap alive for one short round trip on this foreground socket.
        if phase == .disabled, scene == .active, peer?.state == .ready {
            guard pendingStart == nil else { pendingStart = nil; return }
            warning = nil
            let id = UUID()
            pendingStart = (id, ProcessInfo.processInfo.systemUptime + 2)
            send(.probe)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.pendingStart?.id == id else { return }
                self.pendingStart = nil
                self.warning = "The Mac didn’t answer. Reconnect and try Start again."
            }
            return
        }
        if let availabilityHelp {
            warning = availabilityHelp
            if peer?.state == .ready { send(.probe) }
            return
        }
        guard phase == .ready else { stop(); return }
        guard scene == .active, peer?.state == .ready else { return }
        phase = .requesting
        let id = turn
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self, self.turn == id, self.phase == .requesting else { return }
                guard granted else {
                    self.reset(.ready)
                    self.warning = "Allow microphone access in Settings to speak to Skydive."
                    return
                }
                self.phase = .permitted
                if self.scene == .active { self.begin() }
                else { self.expire(.permitted, after: 5) }
            }
        }
    }

    private func begin() {
        guard peer?.state == .ready else { reset(.ready); return }
        phase = .starting
        send(.start)
        expire(.starting, after: 17)
    }

    func stop() {
        pendingStart = nil
        switch phase {
        case .reconnecting:
            // If the transfer reached the Mac but its acknowledgement was lost,
            // the old ticket is spent and Stop must address the new socket too.
            let pending = handover?.awaitingReply == true
            let value = ticket
            guard peer?.state == .ready else {
                if let peer { interruptedPeer = peer }
                peer = nil
                reset(.hidden)
                return
            }
            reset(.stopping)
            if let value { send(.endTurn(value)) }
            if pending { send(.stop) }
            expire(.stopping, after: 5)
        case .starting, .listening, .muting, .muted, .resuming:
            // Invalidate pending samples and shut down local capture before waiting for the Mac.
            reset(.stopping)
            send(.stop)
            expire(.stopping, after: 5)
        case .requesting, .permitted:
            reset(.ready)
        case .ready, .hidden, .disabled, .macLocked, .recovering, .checkMicrophone, .stopping: break
        }
    }

    /// A status can arrive while idle, especially after switching network paths. Show it
    /// on the toolbar without presenting a setup alert on every device. Dismiss any stale
    /// explanation when the status changes. A status alone never opens the mic.
    private func availability(_ next: Phase) {
        guard phase != next else { return }
        // Keep an actionable launch error visible through a quick cleanup.
        if let availabilityHelp, warning == availabilityHelp { warning = nil }
        reset(next)
    }

    func receive(_ packet: SkydivePacket, from connection: NWConnection) {
        guard peer === connection else { return }
        if let pending = pendingStart, ProcessInfo.processInfo.systemUptime < pending.until {
            switch packet {
            case .ready, .disabled, .issue(.macLocked), .issue(.recovering), .issue(.checkMicrophone):
                pendingStart = nil
                availabilityForTap(packet)
                return
            default: break
            }
        }
        switch packet {
        case .macChecking, .macStaged, .macCurrent, .macInstalling, .macBlocked, .macError, .macUnlock:
            macUpdate = packet
        case .macCheck, .macInstall, .phoneCurrent: break
        case .ready:
            if phase == .reconnecting { requestRejoin() }
            else if phase.unavailable { availability(.ready) }
        case .resumable:
            if ticket != nil && phase != .reconnecting { resumable = true }
        case .disabled: availability(.disabled)
        case .issue(.macLocked): availability(.macLocked)
        case .issue(.recovering): availability(.recovering)
        case .issue(.checkMicrophone): availability(.checkMicrophone)
        case .muted:
            if phase == .reconnecting { rejoined(muted: true); return }
            guard phase == .muting || phase == .muted else { return }
            lastMutedReply = ProcessInfo.processInfo.systemUptime
            if phase == .muting {
                phase = .muted
                keepMuted(turn)
            }
        case .listening:
            if phase == .reconnecting { rejoined(muted: false); return }
            // The only other path into capture requires an explicit tap.
            guard phase.canCapture, scene == .active else { return }
            retryVoice = false
            if phase == .starting { registerTurn() }
            capture()
        case .issue(let reason):
            guard phase.active else { return }
            let show = phase != .stopping
            reset(.ready)
            if show {
                retryVoice = reason == .launcher || reason == .alreadyActive || reason == .press || reason == .confirmation
                warning = Self.explain(reason)
            }
        case .idle, .failed, .busy:
            guard !phase.unavailable else { return }
            let hadTurn = phase.active && phase != .stopping
            reset(.ready)
            if hadTurn && packet == .busy {
                warning = "Another device is using Skydive."
            } else if hadTurn && packet == .failed {
                warning = "The voice connection stopped. Keep both devices connected and try again. Update Sill Voice on both devices for detailed diagnostics."
            }
        case .probe, .start, .stop, .pcm, .mute, .resume, .continuity, .rejoin, .rejoinMuted, .endTurn: break
        }
    }

    private func availabilityForTap(_ packet: SkydivePacket) {
        switch packet {
        case .ready: availability(.ready); toggle(); return
        case .issue(.macLocked): availability(.macLocked)
        case .issue(.recovering): availability(.recovering)
        case .issue(.checkMicrophone): availability(.checkMicrophone)
        default: break
        }
        warning = availabilityHelp
    }

    private static func explain(_ issue: SkydivePacket.Issue) -> String {
        switch issue {
        case .protection:
            return "On your Mac, go to System Settings → Privacy & Security → System & App Protection Override. Add Sill Voice with + and allow it to control Skydive. Try again."
        case .accessibility:
            return "On your Mac, go to System Settings → Privacy & Security → Accessibility and enable Sill Voice. Use + to add it if needed."
        case .installation:
            return "Couldn’t find Skydive. Open ChatGPT on your Mac, select Skydive in the sidebar and finish setup."
        case .unverified:
            return "Couldn’t verify Skydive’s OpenAI signature. Update the official ChatGPT app on your Mac before trying again."
        case .launch:
            return "Couldn’t open Skydive or it quit. Start it from ChatGPT on your Mac and try again."
        case .launcher:
            return "Skydive opened, but voice didn’t connect. The iPhone mic is off. Tap Retry Voice. If the launcher is hidden, show it with Control-Space first."
        case .alreadyActive:
            return "Skydive is already listening or connecting on the Mac. Mute it there first so Sill Voice can start with the iPhone microphone."
        case .blackHole:
            return "The Mac can’t find the BlackHole 2ch audio device. Install or enable the 2-channel driver, then try again."
        case .audioRoute:
            return "The Mac could not route audio through BlackHole 2ch. Close other audio sessions and check that the driver is available in Sound → Input."
        case .press:
            return "Skydive’s voice button did not respond. Check the launcher and grant Sill Voice control of Skydive on your Mac."
        case .confirmation:
            return "Skydive didn’t confirm listening. Check its Mac microphone permission, use the system default input in Skydive and finish any ChatGPT setup prompts."
        case .macLocked:
            return "Unlock the Mac to use Skydive. The microphone will stay off until you tap Start."
        case .recovering:
            return "The phone microphone is off. Sill Voice is finishing the previous Skydive session. Tap Start when it turns green."
        case .checkMicrophone:
            return "The phone microphone is off. Sill Voice is waiting for Skydive to stop listening. Show its launcher on the Mac and mute it if needed, or quit Skydive. Leave Sound → Input unchanged."
        case .timedOut:
            return "Skydive took too long to start. Check ChatGPT on your Mac for setup prompts and try again."
        }
    }

    private func reset(_ next: Phase) {
        pendingStart = nil
        let ended = phase.active && !next.active
        turn = UUID()
        mic?.close()
        mic = nil
        if next != .reconnecting {
            interruptions = nil
            handover = nil
        }
        if !next.active || next == .stopping {
            ticket = nil
            resumable = false
        }
        phase = next
        // Give StreamClient a chance to reconsider a deferred network move after this
        // transition (including a possible detach) has completed.
        if ended, let onTurnEnded { DispatchQueue.main.async { onTurnEnded() } }
    }

    private func expire(_ expected: Phase, after seconds: Double) {
        let id = turn
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.turn == id, self.phase == expected else { return }
            switch expected {
            case .starting:
                self.stop()
                self.warning = "Skydive didn’t start in time. Check the Mac and try again."
            case .muting, .resuming:
                self.stop()
                self.warning = "The Mac did not confirm the change. The phone microphone is off. Update Sill Voice on both devices and retry."
            case .stopping:
                // Without an answer we no longer know which turn this host is in.
                self.reset(.hidden)
                self.probe()
            default: self.stop()
            }
        }
    }

    private func send(_ packet: SkydivePacket) {
        peer?.send(content: packet.message.serialized(), completion: .contentProcessed { _ in })
    }

    private func capture() {
        let id = turn
        let liveTicket = ticket
        let input = SkydiveInput()
        mic = input
        do {
            try input.open(frame: { [weak self] data, room in
                // The cap covers the main queue too, so a stalled UI cannot collect speech.
                DispatchQueue.main.async {
                    guard let self, id == self.turn, self.phase == .listening,
                          let c = self.peer, c.state == .ready else { room.signal(); return }
                    self.lastFrame = ProcessInfo.processInfo.systemUptime
                    c.send(content: SkydivePacket.pcm(data).message.serialized(), completion: .contentProcessed { _ in
                        room.signal()
                    })
                }
            }, interrupted: { [weak self] in
                DispatchQueue.main.async {
                    // An interruption already queued when the transport dropped
                    // must cancel this same turn's rejoin too.
                    guard let self, id == self.turn || (self.phase == .reconnecting && self.ticket == liveTicket)
                    else { return }
                    self.stop()
                }
            })
            phase = .listening
            lastFrame = ProcessInfo.processInfo.systemUptime
            watchInput(id)
        } catch {
            stop()
            warning = "Couldn’t open the microphone. Check the audio device and close other voice sessions."
        }
    }

    private func watchInput(_ id: UUID) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.turn == id, self.phase == .listening else { return }
            // A congested socket can stall the bounded frame queue too. The
            // Mac enforces its own deadline. Audio interruptions still stop immediately.
            let timeout = self.resumable ? Self.grace : 1.5
            if ProcessInfo.processInfo.systemUptime - self.lastFrame >= timeout { self.stop() }
            else { self.watchInput(id) }
        }
    }
}

/// Keep listening for privacy-relevant interruptions even during the short
/// interval when the input engine itself is closed for a transport handover.
private final class SkydiveInterruptions {
    private var observers: [NSObjectProtocol] = []

    init(engine: AVAudioEngine? = nil, interrupted: @escaping () -> Void) {
        let center = NotificationCenter.default
        for name in [AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereResetNotification,
                     AVAudioSession.mediaServicesWereLostNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { _ in interrupted() })
        }
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { note in
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt else { return }
            let reason = AVAudioSession.RouteChangeReason(rawValue: raw)
            if reason == .oldDeviceUnavailable || reason == .newDeviceAvailable { interrupted() }
        })
        if let engine {
            observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
                interrupted()
            })
        }
    }

    deinit {
        for token in observers { NotificationCenter.default.removeObserver(token) }
    }
}

/// The input engine exists only for a turn acknowledged by the Mac. No files, recording taps or
/// observers survive that turn. AudioOutput's session holder protects downlink and other windows.
private final class SkydiveInput {
    enum Failure: Error { case unavailable }
    private var engine: AVAudioEngine?
    private var held = false
    private var interruptions: SkydiveInterruptions?

    func open(frame: @escaping (Data, DispatchSemaphore) -> Void, interrupted: @escaping () -> Void) throws {
        guard try SharedSession.takeMicrophone() else { throw Failure.unavailable }
        held = true
        let engine = AVAudioEngine()
        let node = engine.inputNode
        guard node.inputFormat(forBus: 0).channelCount > 0 else { throw Failure.unavailable }
        let format = node.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0, let converter = VoiceFrames(source: format)
        else { throw Failure.unavailable }

        interruptions = SkydiveInterruptions(engine: engine, interrupted: interrupted)
        self.engine = engine
        node.installTap(onBus: 0, bufferSize: 960, format: nil) { buffer, _ in
            if !converter.accept(buffer, frame: frame) { interrupted() }
        }
        engine.prepare()
        try engine.start()
    }

    func close() {
        interruptions = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        if held {
            held = false
            SharedSession.giveMicrophone()
        }
    }

    deinit { close() }
}

/// Persistent toolbar controls. A missing grant is explained on tap, so
/// people can discover the feature before enabling it on the Mac.
struct SkydiveButtons: View {
    @ObservedObject var voice: SkydiveVoice
    let width: CGFloat
    let height: CGFloat
    let radius: CGFloat
    let gap: CGFloat
    let noteAction: () -> Void

    private var phase: SkydiveVoice.Phase { voice.phase }
    private var targetTitle: String { phase == .ready && voice.retryVoice ? "Voice" : "Skydive" }
    private var startTitle: String {
        switch phase {
        case .hidden, .checkMicrophone: return "Check"
        case .disabled: return "Retry"
        case .macLocked: return "Locked"
        case .ready: return voice.retryVoice ? "Retry" : "Start"
        case .requesting, .permitted, .starting: return "Cancel"
        case .reconnecting: return "Cancel"
        case .recovering, .stopping: return "Ending"
        default: return "Stop"
        }
    }
    private var startIcon: String {
        switch phase {
        case .reconnecting: return "arrow.triangle.2.circlepath"
        case .hidden, .recovering: return "hourglass"
        case .disabled, .macLocked: return "lock.fill"
        case .checkMicrophone: return "exclamationmark.triangle.fill"
        case .ready: return voice.retryVoice ? "arrow.clockwise" : "play.fill"
        default: return "stop.fill"
        }
    }
    private var micTitle: String {
        switch phase {
        case .listening: return "Mute"
        case .muting: return "Muting"
        case .reconnecting, .stopping, .hidden, .disabled, .macLocked, .recovering, .checkMicrophone: return "Mic off"
        case .requesting, .permitted, .starting, .resuming: return "Cancel"
        case .ready where voice.retryVoice: return "Mic off"
        case .muted, .ready: return "Unmute"
        }
    }

    var body: some View {
        let startColor: Color = phase == .checkMicrophone ? .orange : phase.unavailable ? Palette.muted : phase.active
            ? Color(red: 1, green: 0.46, blue: 0.44) : Color(red: 0.31, green: 0.91, blue: 0.65)
        let micColor: Color = phase == .listening ? Color(red: 1, green: 0.46, blue: 0.44)
            : phase == .muted || phase == .muting ? .orange : Palette.barLabel
        HStack(spacing: gap) {
            BarButton(open: phase.active, width: width, height: height, radius: radius,
                      accessibilityLabel: phase == .reconnecting ? "Cancel Skydive reconnection" : startTitle + " " + targetTitle, action: {
                          noteAction()
                          voice.toggle()
                      }) {
                VStack(spacing: 2) {
                    HStack(spacing: 3) {
                        Image(systemName: startIcon)
                            .font(.system(size: 10, weight: .bold))
                        Text(startTitle).font(.system(size: 13, weight: .bold))
                    }
                    .frame(height: 21)
                    Text(phase == .reconnecting ? "Reconnecting" : targetTitle).font(.system(size: 11, weight: .medium))
                }
                .lineLimit(1).minimumScaleFactor(0.73)
                .foregroundStyle(startColor)
                .padding(.horizontal, 2)
            }
            .disabled(phase == .stopping)
            .accessibilityHint(phase.unavailable ? "Check voice status and show details." :
                phase.active ? "End the voice session. Screen sharing continues." : "Start listening with this microphone.")

            BarButton(open: phase == .listening || phase == .muted, width: width, height: height, radius: radius,
                      accessibilityLabel: micTitle + " iPhone microphone", action: {
                          noteAction()
                          voice.microphone()
                      }) {
                VStack(spacing: 2) {
                    Image(systemName: phase == .listening ? "mic.fill" : "mic.slash.fill")
                        .font(.system(size: 19, weight: .medium))
                        .frame(height: 21)
                    Text(micTitle).font(.system(size: 11, weight: .medium))
                        .lineLimit(1).minimumScaleFactor(0.75)
                }
                .foregroundStyle(micColor)
                .padding(.horizontal, 2)
            }
            .disabled(phase == .stopping || phase == .muting || phase == .reconnecting)
            .accessibilityHint(phase.unavailable ? "Check voice status and show details." :
                phase == .ready ? "Start Skydive using this iPhone microphone." :
                phase == .listening ? "Pause the microphone and keep Skydive connected." :
                phase == .muted ? "Resume sending voice to Skydive." : "Cancel the pending change.")
        }
        .frame(width: 2 * width + gap, height: height)
        .alert("Skydive", isPresented: Binding(get: { voice.warning != nil },
                                               set: { if !$0 { voice.warning = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(voice.warning ?? "") }
    }
}

/// Always keep the stop button reachable during a live turn in Full Screen.
struct FullScreenSkydive: View {
    @ObservedObject var voice: SkydiveVoice
    let noteAction: () -> Void
    var body: some View {
        if voice.phase.active {
            SkydiveButtons(voice: voice, width: 58, height: 50, radius: 13, gap: 5, noteAction: noteAction)
                .padding(8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}
