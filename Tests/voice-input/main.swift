import AVFAudio
import Foundation

/// One second of a 1 kHz tone, in irregular tap-sized buffers, including shorter than one packet.
private func verify(rate: Int, channels: AVAudioChannelCount) {
    let source = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: channels)!
    let stream = VoiceFrames(source: source)!
    var total = 0
    var sequence = 0
    var samples = [Int]()
    let sizes = [117, 1024, 256, 1103, 480]
    while total < rate {
        let count = min(rate - total, sizes[sequence % sizes.count])
        let buffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = AVAudioFrameCount(count)
        for index in 0..<count {
            let value = Float(0.5 * sin(2 * Double.pi * 1_000 * Double(total + index) / Double(rate)))
            for channel in 0..<Int(channels) { buffer.floatChannelData![channel][index] = value }
        }
        let accepted = stream.accept(buffer) { packet, room in
            defer { room.signal() }
            precondition(packet.count == 960)
            let bytes = [UInt8](packet)
            for n in stride(from: 0, to: bytes.count, by: 2) {
                let value = UInt16(bytes[n]) | (UInt16(bytes[n + 1]) << 8)
                samples.append(Int(Int16(bitPattern: value)))
            }
        }
        precondition(accepted)
        total += count
        sequence += 1
    }
    // A live rate converter has a short priming delay. No partial frame or zero padding is sent.
    precondition((49...50).contains(samples.count / 480), "wrong duration at \(rate) Hz")
    precondition(samples.min()! < -8_000 && samples.max()! > 8_000, "missing tone")
    var crossings = 0
    for n in 1..<samples.count where samples[n - 1] <= 0 && samples[n] > 0 { crossings += 1 }
    let measured = Double(crossings) * Double(SkydivePacket.sampleRate) / Double(samples.count)
    precondition(abs(measured - 1_000) < 5, "incorrect resampling or byte order at \(rate) Hz")
    print("Voice input \(rate) Hz × \(channels) → \(samples.count / 480) mono frames, \(measured) Hz")
}

verify(rate: 44_100, channels: 1)
verify(rate: 48_000, channels: 1)
verify(rate: 48_000, channels: 2)

// Simulate a stalled send. A backlog never grows beyond eight packets, and releasing a slot
// admits fresh sound instead of playing the dropped portion of the turn.
let mono = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
let stream = VoiceFrames(source: mono)!
let block = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 480)!
block.frameLength = 480
var held = [DispatchSemaphore]()
for n in 0..<20 {
    for i in 0..<480 { block.floatChannelData![0][i] = 0.25 }
    let accepted = stream.accept(block) { _, room in held.append(room) }
    precondition(accepted && held.count <= 8, "unbounded speech queue at \(n)")
}
precondition(held.count == 8)
held.removeLast().signal()
for i in 0..<480 { block.floatChannelData![0][i] = -0.25 }
let resumed = stream.accept(block) { packet, room in
    held.append(room)
    precondition(packet.last! >= 0x80, "stale positive samples sent after queue resumed")
}
precondition(resumed && held.count == 8)
for room in held { room.signal() }

let other = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
let changed = AVAudioPCMBuffer(pcmFormat: other, frameCapacity: 480)!
changed.frameLength = 480
let accepted = stream.accept(changed) { _, _ in fatalError("changed route kept feeding old converter") }
precondition(!accepted)
print("Voice input queue, recovery and format change checks passed.")
