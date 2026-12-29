
@main
private enum OutputChecks {
    static func block(_ value: Int16) -> Data {
        [Int16](repeating: value.littleEndian, count: 480).withUnsafeBytes { Data($0) }
    }

    static func read(_ source: VoiceSamples, frames: Int, rate: Double = 48_000) -> [Float] {
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = buffer.frameCapacity
        let result = source.render(frames, buffer.mutableAudioBufferList, step: 24_000 / rate)
        precondition(result == noErr && source.ready)
        let left = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: frames))
        let right = Array(UnsafeBufferPointer(start: buffer.floatChannelData![1], count: frames))
        precondition(left == right)
        return left
    }

    static func checkVoiceStop() {
        // A device handoff can coincide with the launcher changing its AX labels.
        // Missing controls and stale labels last much longer than the old 120 ms poll.
        var handoff = VoiceStop(sawActivation: true)
        precondition(handoff.observe(nil, elapsed: .zero) == .wait)
        precondition(handoff.observe(.live, elapsed: .milliseconds(160)) == .mute)
        precondition(handoff.observe(.live, elapsed: .milliseconds(350)) == .wait)
        precondition(handoff.observe(nil, elapsed: .milliseconds(600)) == .wait)
        precondition(handoff.observe(.muted, elapsed: .seconds(1)) == .restore)

        // If Core Audio rejected the restore, a later try needs fresh mic evidence.
        // The user may have started their own turn in the meantime.
        precondition(handoff.observe(nil, elapsed: .seconds(2)) == .wait)
        precondition(handoff.observe(.live, elapsed: .seconds(3)) == .wait)
        precondition(handoff.observe(.muted, elapsed: .seconds(4)) == .restore)

        var starting = VoiceStop(sawActivation: false)
        precondition(starting.observe(.muted, elapsed: .zero) == .wait)
        precondition(starting.observe(.connecting, elapsed: .milliseconds(250)) == .mute)
        precondition(starting.observe(.live, elapsed: .milliseconds(500)) == .wait)
        precondition(starting.observe(.muted, elapsed: .seconds(1)) == .restore)

        var wake = VoiceStop(sawActivation: false)
        precondition(wake.observe(.muted, elapsed: .seconds(60)) == .wait)
        precondition(wake.observe(.live, elapsed: .seconds(61)) == .wait)
        precondition(wake.observe(.muted, elapsed: .seconds(62)) == .restore)

        var manual = VoiceStop(sawActivation: true)
        precondition(manual.observe(.muted, elapsed: .zero) == .restore)
        precondition(manual.observe(.live, elapsed: .milliseconds(100)) == .wait)

        var unrelated = VoiceStop(sawActivation: false, requested: false)
        precondition(unrelated.observe(.live, elapsed: .zero) == .wait)
        precondition(unrelated.observe(.muted, elapsed: .seconds(1)) == .restore)
    }

    static func main() {
        checkVoiceStop()
        // Never post real events or launch anything in tests. Verify that a cold start,
        // a missing permission or ambiguous AX reads cannot repeatedly toggle the launcher.
        var reveal = Launcher.Reveal()
        precondition(!reveal.shouldOpen(missing: true, ready: false, elapsed: .seconds(1)))
        precondition(!reveal.shouldOpen(missing: true, ready: true, elapsed: .milliseconds(150)))
        precondition(!reveal.shouldOpen(missing: true, ready: true, elapsed: .milliseconds(300)))
        precondition(!reveal.shouldOpen(missing: false, ready: true, elapsed: .milliseconds(500)))
        precondition(!reveal.shouldOpen(missing: true, ready: true, elapsed: .milliseconds(700)))
        precondition(!reveal.shouldOpen(missing: true, ready: true, elapsed: .milliseconds(900)))
        precondition(reveal.shouldOpen(missing: true, ready: true, elapsed: .milliseconds(1600)))
        precondition(Launcher.isLauncher("Skydive Launcher") && Launcher.isLauncher("Skydive "))
        precondition(!Launcher.isLauncher("Skydive Settings") && !Launcher.isLauncher(nil))
        precondition(Launcher.state(for: " Speak to Skydive\n") == .muted)
        precondition(Launcher.state(for: "Mute Microphone") == .live)
        precondition(Launcher.state(for: "Unmute Microphone") == .muted)
        precondition(Launcher.state(for: "Cancel voice connection") == .connecting)
        precondition(Launcher.state(for: "Mute microphone settings") == nil)
        precondition(!reveal.shouldOpen(missing: true, ready: true, elapsed: .seconds(3)))
        precondition(!SkydiveApp.valid(URL(fileURLWithPath: "/usr/bin/true")))
        precondition(VoiceRoute.shouldRestore(previous: 1, selected: 2, current: 1)) // cancelled before switch
        precondition(VoiceRoute.shouldRestore(previous: 1, selected: 2, current: 2))
        precondition(!VoiceRoute.shouldRestore(previous: 1, selected: 2, current: 3)) // user chose a different device
        precondition(!VoiceRoute.shouldRestore(previous: 2, selected: 2, current: 2))
        let source = VoiceSamples()
        precondition(!source.ready)
        precondition(!source.push(Data(count: 959)) && !source.push(Data(count: 961)))
        precondition(source.push(block(-16_384)))
        precondition(read(source, frames: 64).allSatisfy { $0 == 0 })  // not primed yet
        precondition(source.push(block(16_384)))
        let crossing = read(source, frames: 960)
        precondition(crossing[0] == -0.5 && crossing[958] == -0.5 && crossing[959] == 0)
        let tail = read(source, frames: 1024)
        precondition(tail[0] == 0.5 && tail[957] == 0.5 && tail[958...].allSatisfy { $0 == 0 })

        // Muting with a backlog discards every old sample, including the fractional
        // resampler state. The running output stays silent until two fresh blocks arrive.
        let muted = VoiceSamples()
        for _ in 1...6 { precondition(muted.push(block(-16_384))) }
        precondition(read(muted, frames: 15).allSatisfy { $0 == -0.5 })
        muted.clear()
        precondition(muted.ready && read(muted, frames: 128).allSatisfy { $0 == 0 })
        precondition(muted.push(block(16_384)))
        precondition(read(muted, frames: 128).allSatisfy { $0 == 0 })
        precondition(muted.push(block(0)))
        let fresh = read(muted, frames: 960)
        precondition(fresh[0] == 0.5 && fresh[958] == 0.5 && fresh[959] == 0.25)

        for rate in [24_000.0, 44_100.0, 48_000.0, 96_000.0, 192_000.0] {
            let stream = VoiceSamples()
            let ramp = (0..<480).map { Int16($0 * 32).littleEndian }.withUnsafeBytes { Data($0) }
            precondition(stream.push(ramp) && stream.push(ramp))
            for (index, value) in read(stream, frames: 128, rate: rate).enumerated() {
                let expected = Double(index) * 24_000 / rate / 1024
                precondition(abs(Double(value) - expected) < 0.000001)
            }
        }

        // A backlog keeps the six newest blocks. AUHAL may provide no storage of its own.
        let burst = VoiceSamples()
        for i in 1...7 { precondition(burst.push(block(Int16(i * 4096)))) }
        let list = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(list.unsafeMutablePointer) }
        list.unsafeMutablePointer.pointee.mNumberBuffers = 2
        for i in 0..<2 { list[i] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: nil) }
        precondition(burst.render(32, list.unsafeMutablePointer, step: 1) == noErr)
        for channel in list {
            precondition(channel.mDataByteSize == 128 && channel.mData?.load(as: Float.self) == 0.25)
        }
        list.unsafeMutablePointer.pointee.mNumberBuffers = 1
        precondition(burst.render(32, list.unsafeMutablePointer, step: 1) == kAudio_ParamError)
        print("Skydive stop recovery, sample format, stereo, interpolation, queue bounds and silence OK")
    }
}
