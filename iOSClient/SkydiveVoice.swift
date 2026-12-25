import AVFAudio
import Network
import StreamProtocol
import SwiftUI

/// One scene, one pinned session. All state changes, including permission results and audio failures,
/// run on main like StreamClient. Voice goes straight to the socket that granted this turn: unlike
/// pointer events, no audio or microphone commands can be held and replayed across a path handover.
final class SkydiveVoice: ObservableObject {
    enum Phase {
        case hidden, ready, requesting, permitted, starting, listening, muting, muted, resuming, stopping
        var active: Bool { self != .hidden && self != .ready }
        var canCapture: Bool { self == .starting || self == .resuming }
    }
    @Published private(set) var phase: Phase = .hidden
    @Published var warning: String?
    private weak var peer: NWConnection?
    private var scene: ScenePhase = .inactive
    private var turn = UUID()
    private var mic: SkydiveInput?
    private var lastFrame: TimeInterval = 0
    private var lastMutedReply: TimeInterval = 0
    private var hostDisabled = false

    func attach(_ connection: NWConnection, mac: SavedMac) {
        guard peer !== connection else { return }
        detach()
        guard let pin = mac.fingerprintData, RemoteTLS.negotiatedALPN(connection) == RemoteTLS.sessionALPN,
              RemoteTLS.peerFingerprint(connection) == pin else { return }
        hostDisabled = false
        peer = connection
        send(.probe)
    }

    func detach() {
        guard peer != nil || phase != .hidden else { return }
        stop()
        peer = nil
        hostDisabled = false
        warning = nil
        reset(.hidden)
    }

    func sceneChanged(_ new: ScenePhase) {
        scene = new
        // iOS temporarily makes the scene inactive for the permission sheet itself.
        if new == .active {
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
            expire(.muting, after: 2.5)
        case .muted:
            guard scene == .active, peer?.state == .ready,
                  AVAudioApplication.shared.recordPermission == .granted else { stop(); return }
            turn = UUID()
            phase = .resuming
            send(.resume)
            expire(.resuming, after: 3)
        case .ready, .hidden: toggle()
        case .requesting, .permitted, .starting, .resuming: stop()
        case .muting, .stopping: break
        }
    }

    private func keepMuted(_ id: UUID) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.turn == id, self.phase == .muted else { return }
            guard self.scene == .active, self.peer?.state == .ready,
                  ProcessInfo.processInfo.systemUptime - self.lastMutedReply < 2.7
            else { self.stop(); return }
            self.send(.mute)
            self.keepMuted(id)
        }
    }

    func toggle() {
        if phase == .hidden {
            if hostDisabled {
                warning = "Disconnect all Sill Voice devices, then choose Allow Skydive Voice in the Mac’s waveform menu. Leave the Mac unlocked and reconnect."
            } else {
                warning = "Voice needs a paired, unlocked Mac running this version of Sill Voice. Enable Allow Skydive Voice on the Mac while disconnected, then reconnect."
            }
            send(.probe)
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
        switch phase {
        case .starting, .listening, .muting, .muted, .resuming:
            // Invalidate pending samples and shut down local capture before waiting for the Mac.
            reset(.stopping)
            send(.stop)
            expire(.stopping, after: 5)
        case .requesting, .permitted:
            reset(.ready)
        case .ready, .hidden, .stopping: break
        }
    }

    func receive(_ packet: SkydivePacket, from connection: NWConnection) {
        guard peer === connection else { return }
        switch packet {
        case .ready:
            hostDisabled = false
            if phase == .hidden { phase = .ready }
        case .disabled:
            hostDisabled = true
            reset(.hidden)
        case .muted:
            guard phase == .muting || phase == .muted else { return }
            lastMutedReply = ProcessInfo.processInfo.systemUptime
            if phase == .muting {
                phase = .muted
                keepMuted(turn)
            }
        case .listening:
            // A host can acknowledge a tap. It can never turn on the microphone on its own.
            guard phase.canCapture, scene == .active else { return }
            capture()
        case .issue(let reason):
            guard phase.active else { return }
            let show = phase != .stopping || reason == .checkMicrophone
            reset(.ready)
            if show { warning = Self.explain(reason) }
        case .idle, .failed, .busy:
            guard phase != .hidden else { return }
            let hadTurn = phase.active && phase != .stopping
            reset(.ready)
            if hadTurn && packet == .busy {
                warning = "Another device is using Skydive."
            } else if hadTurn && packet == .failed {
                warning = "The voice connection stopped. Keep both devices connected and try again. Update Sill Voice on both devices for detailed diagnostics."
            }
        case .probe, .start, .stop, .pcm, .mute, .resume: break
        }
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
            return "Couldn’t find Skydive’s voice control. Show Skydive on the current desktop using its shortcut (usually Control-Space). Check your launcher language is English."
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
        case .checkMicrophone:
            return "Phone audio stopped. Check that Skydive is muted on the Mac before restoring Sound → Input. Disconnect all devices, then switch Allow Skydive Voice off and back on."
        case .timedOut:
            return "Skydive took too long to start. Check ChatGPT on your Mac for setup prompts and try again."
        }
    }

    private func reset(_ next: Phase) {
        turn = UUID()
        mic?.close()
        mic = nil
        phase = next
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
                self.send(.probe)
            default: self.stop()
            }
        }
    }

    private func send(_ packet: SkydivePacket) {
        peer?.send(content: packet.message.serialized(), completion: .contentProcessed { _ in })
    }

    private func capture() {
        let id = turn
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
                    guard let self, id == self.turn else { return }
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
            if ProcessInfo.processInfo.systemUptime - self.lastFrame > 1.5 { self.stop() }
            else { self.watchInput(id) }
        }
    }
}

/// The input engine exists only for a turn acknowledged by the Mac. No files, recording taps or
/// observers survive that turn. AudioOutput's session holder protects downlink and other windows.
private final class SkydiveInput {
    enum Failure: Error { case unavailable }
    private var engine: AVAudioEngine?
    private var held = false
    private var observers: [NSObjectProtocol] = []

    func open(frame: @escaping (Data, DispatchSemaphore) -> Void, interrupted: @escaping () -> Void) throws {
        guard try SharedSession.takeMicrophone() else { throw Failure.unavailable }
        held = true
        let engine = AVAudioEngine()
        let node = engine.inputNode
        guard node.inputFormat(forBus: 0).channelCount > 0 else { throw Failure.unavailable }
        let format = node.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0, let converter = VoiceFrames(source: format)
        else { throw Failure.unavailable }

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
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { _ in
            interrupted()
        })
        self.engine = engine
        node.installTap(onBus: 0, bufferSize: 960, format: nil) { buffer, _ in
            if !converter.accept(buffer, frame: frame) { interrupted() }
        }
        engine.prepare()
        try engine.start()
    }

    func close() {
        for token in observers { NotificationCenter.default.removeObserver(token) }
        observers.removeAll()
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
    private var startTitle: String {
        switch phase {
        case .hidden, .ready: return "Start"
        case .requesting, .permitted, .starting: return "Cancel"
        case .stopping: return "Ending"
        default: return "Stop"
        }
    }
    private var micTitle: String {
        switch phase {
        case .listening: return "Mute"
        case .muting: return "Muting"
        case .stopping: return "Mic off"
        case .requesting, .permitted, .starting, .resuming: return "Cancel"
        case .muted, .hidden, .ready: return "Unmute"
        }
    }

    var body: some View {
        let startColor: Color = phase == .hidden ? Palette.muted : phase.active
            ? Color(red: 1, green: 0.46, blue: 0.44) : Color(red: 0.31, green: 0.91, blue: 0.65)
        let micColor: Color = phase == .listening ? Color(red: 1, green: 0.46, blue: 0.44)
            : phase == .muted || phase == .muting ? .orange : Palette.barLabel
        HStack(spacing: gap) {
            BarButton(open: phase.active, width: width, height: height, radius: radius,
                      accessibilityLabel: startTitle + " Skydive", action: {
                          noteAction()
                          voice.toggle()
                      }) {
                VStack(spacing: 2) {
                    HStack(spacing: 3) {
                        Image(systemName: phase.active ? "stop.fill" : phase == .hidden ? "lock.fill" : "play.fill")
                            .font(.system(size: 10, weight: .bold))
                        Text(startTitle).font(.system(size: 13, weight: .bold))
                    }
                    .frame(height: 21)
                    Text("Skydive").font(.system(size: 11, weight: .medium))
                }
                .lineLimit(1).minimumScaleFactor(0.73)
                .foregroundStyle(startColor)
                .padding(.horizontal, 2)
            }
            .disabled(phase == .stopping)
            .accessibilityHint(phase == .hidden ? "Show voice setup instructions." :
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
            .disabled(phase == .stopping || phase == .muting)
            .accessibilityHint(phase == .hidden ? "Show voice setup instructions." :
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
