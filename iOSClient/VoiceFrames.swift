import AVFAudio
import Foundation
import StreamProtocol

/// Owned by one input tap. Resample the actual route (often 44.1 or 48 kHz) and keep at most one
/// incomplete frame between buffers. Native Int16 on supported iOS devices is little-endian.
final class VoiceFrames {
    private let converter: AVAudioConverter
    private var remainder = Data()
    private let room = DispatchSemaphore(value: 8)

    init?(source: AVAudioFormat) {
        guard let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(SkydivePacket.sampleRate),
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: target) else { return nil }
        self.converter = converter
    }

    func accept(_ input: AVAudioPCMBuffer, frame: (Data, DispatchSemaphore) -> Void) -> Bool {
        guard input.format == converter.inputFormat else { return false }
        let target = converter.outputFormat
        let count = ceil(Double(input.frameLength) * target.sampleRate / input.format.sampleRate) + 64
        guard count <= 24_000, let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(count))
        else { return false }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true
            state.pointee = .haveData
            return input
        }
        guard status != .error, let samples = output.int16ChannelData else { return false }
        remainder.append(Data(bytes: samples[0], count: Int(output.frameLength) * MemoryLayout<Int16>.size))
        while remainder.count >= SkydivePacket.byteCount {
            if room.wait(timeout: .now()) == .success {
                frame(Data(remainder.prefix(SkydivePacket.byteCount)), room)
            }
            remainder.removeFirst(SkydivePacket.byteCount)
        }
        return true
    }
}
