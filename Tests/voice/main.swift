import Foundation

let pcm = Data((0..<960).map { UInt8(truncatingIfNeeded: $0) })
let ticket = Data(repeating: 42, count: 16)
let packets: [SkydivePacket] = [.probe, .ready, .disabled, .start, .listening, .stop, .idle, .failed, .busy, .pcm(pcm),
                                .mute, .muted, .resume] + SkydivePacket.Issue.allCases.map(SkydivePacket.issue)
    + [.resumable, .continuity(ticket), .rejoin(ticket), .rejoinMuted(ticket), .endTurn(ticket)]
for (n, packet) in packets.enumerated() {
    let message = packet.message
    let encoded = message.serialized()
    let header = StreamMessage.parseHeader(encoded)!
    precondition(encoded.first == 192 && header.kind == .skydiveVoice && !header.isKeyframe)
    precondition(message.payload.prefix(4) == Data([83, 86, 1, UInt8(n + 1)]))
    precondition(header.payloadLength == (packet == .pcm(pcm) ? 964 : n >= 29 ? 20 : 4))
    // Parsing must also handle non-zero-based slices of a read buffer.
    let sliced = encoded.dropFirst(StreamMessage.headerLength)
    precondition(SkydivePacket(payload: sliced) == packet)
    for i in 0..<sliced.count { precondition(SkydivePacket(payload: sliced.prefix(i)) == nil) }
    precondition(SkydivePacket(payload: message.payload + Data([0])) == nil)
    for i in 0..<4 {
        var corrupt = message.payload
        corrupt[i] = 0xff
        precondition(SkydivePacket(payload: corrupt) == nil)
    }
}
let receipt = SkydivePacket.phoneCurrent(ticket).message.payload
precondition(SkydivePacket(payload: receipt) == .phoneCurrent(ticket))
precondition(SkydivePacket(payload: receipt.dropLast()) == nil)
precondition(SkydivePacket(payload: receipt + Data([0])) == nil)
for packet in [SkydivePacket.macCheck, .macInstall, .macChecking, .macStaged, .macCurrent, .macInstalling, .macBlocked, .macError, .macUnlock] {
    let payload = packet.message.payload
    precondition(payload.count == 4 && SkydivePacket(payload: payload) == packet)
    precondition(SkydivePacket(payload: payload + Data([0])) == nil)
}
for images in [false, true] {
    precondition(StreamMessage.maxClientPayload(for: .skydiveVoice, clipboardImages: images) == 964)
}
precondition(StreamMessage.maxHostPayload(for: .skydiveVoice) == 4)
precondition(StreamMessageKind(rawValue: 48) == nil && StreamMessageKind.audio.rawValue == 43)
print("Skydive framing, bounds and compatibility OK")
