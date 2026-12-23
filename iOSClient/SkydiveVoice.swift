import AVFAudio
import Network
import StreamProtocol
import SwiftUI

/// One scene, one pinned session. All state changes, including permission results and audio failures,
/// run on main like StreamClient. Voice goes straight to the socket that granted this turn: unlike
/// pointer events, no audio or microphone commands can be held and replayed across a path handover.
final class SkydiveVoice: ObservableObject {
    enum Phase { case hidden, ready, requesting, permitted, starting, listening, stopping }
    @Published private(set) var phase: Phase = .hidden
    @Published var warning: String?
    private weak var peer: NWConnection?
    private var scene: ScenePhase = .inactive
    private var turn = UUID()
    private var mic: SkydiveInput?
    private var lastFrame: TimeInterval = 0

    func attach(_ connection: NWConnection, mac: SavedMac) {
        guard peer !== connection else { return }
        detach()
        guard let pin = mac.fingerprintData, RemoteTLS.negotiatedALPN(connection) == RemoteTLS.sessionALPN,
              RemoteTLS.peerFingerprint(connection) == pin else { return }
        peer = connection
        send(.probe)
    }

    func detach() {
        guard peer != nil || phase != .hidden else { return }
        stop()
        peer = nil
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

    func toggle() {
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
        expire(.starting, after: 9)
    }

    func stop() {
        switch phase {
        case .starting, .listening:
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
            if phase == .hidden { phase = .ready }
        case .disabled:
            reset(.hidden)
        case .listening:
            // A host can acknowledge a tap. It can never turn on the microphone on its own.
            guard phase == .starting, scene == .active else { return }
            capture()
        case .idle, .failed, .busy:
            guard phase != .hidden else { return }
            let wasStarting = phase == .starting || phase == .listening
            reset(.ready)
            if wasStarting && packet == .busy {
                warning = "Another device is using Skydive."
            } else if wasStarting && packet == .failed {
                warning = "Voice stopped. Check Skydive, BlackHole 2ch and Accessibility on the Mac."
            }
        case .probe, .start, .stop, .pcm: break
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

/// A movable 44pt touch target over the picture. Its default corner is opposite the file/clipboard
/// chip, and a drag can expose whatever is underneath without sending a tap to either the Mac or mic.
struct SkydiveControl: View {
    @ObservedObject var voice: SkydiveVoice
    let landscape: Bool
    let linkShown: Bool
    let noteAction: () -> Void
    @State private var leading = false

    var body: some View {
        if voice.phase != .hidden {
            let idle = voice.phase == .ready
            let bottom = landscape && !linkShown
            let label = idle ? "Start listening" : voice.phase == .stopping ? "Stopping…"
                : voice.phase == .listening ? "Stop listening" : "Cancel start"
            Label(label, systemImage: idle ? "mic.fill" : "stop.fill")
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 13)
                .frame(minHeight: 44)
                .background(idle ? Color(red: 0.02, green: 0.44, blue: 0.28)
                            : Color(red: 0.74, green: 0.12, blue: 0.16), in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.3)))
                .shadow(color: .black.opacity(0.45), radius: 4, y: 2)
                .contentShape(Capsule())
                .gesture(DragGesture(minimumDistance: 12).onEnded { value in
                    withAnimation(.easeOut(duration: 0.18)) { leading = value.translation.width < 0 }
                }.exclusively(before: TapGesture().onEnded { activate() }))
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel("Skydive, \(label)")
                .accessibilityHint(idle ? "Send this microphone to Skydive on the paired Mac." : "Stop sending voice.")
                .accessibilityAction { activate() }
                .accessibilityAction(named: "Move to the other side") { leading.toggle() }
                .padding(8)
                .padding(.top, linkShown ? 42 : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: bottom ? (leading ? .bottomLeading : .bottomTrailing)
                                         : (leading ? .topLeading : .topTrailing))
                .alert("Skydive", isPresented: Binding(get: { voice.warning != nil },
                                                       set: { if !$0 { voice.warning = nil } })) {
                    Button("OK", role: .cancel) {}
                } message: { Text(voice.warning ?? "") }
                .onDisappear { voice.stop() }
        }
    }

    private func activate() {
        noteAction()
        voice.toggle()
    }
}
