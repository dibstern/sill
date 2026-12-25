import AppKit
import ApplicationServices
import AVFAudio
import AudioToolbox
import CoreAudio
import Foundation
import os
import StreamProtocol

/// One locally authorized, authenticated session at a time. The caller owns disconnect, lock and
/// packet deadlines. No action here opens an app, accepts an AX prompt, or changes the Mac's output.
@MainActor
final class SkydiveBridge {
    private var route: VoiceRoute?
    private var application: NSRunningApplication?
    private var observation: Task<Void, Never>?
    private var listening = false
    private var requested = false
    private var sawActivation = false

    func start(onListening: @escaping @MainActor () -> Void,
               onStopped: @escaping @MainActor (_ manual: Bool, _ clean: Bool) -> Void) -> Bool {
        guard route == nil, AXIsProcessTrusted(),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.sky.dive").first,
              !app.isTerminated, Launcher.read(app.processIdentifier)?.state == .muted,
              let output = VoiceRoute() else { return false }
        route = output
        application = app
        let pid = app.processIdentifier
        observation = Task { @MainActor [weak self] in
            // Selecting the default input is asynchronous. Never press Speak until it is confirmed.
            let deadline = ContinuousClock.now + .seconds(5)
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled, let self, self.route === output else { return }
                guard !app.isTerminated, ContinuousClock.now < deadline else {
                    onStopped(false, self.stop())
                    return
                }
                guard output.valid else { continue }
                guard let button = Launcher.read(pid), button.state == .muted else {
                    onStopped(false, self.stop())
                    return
                }
                self.requested = true
                guard button.press() else {
                    onStopped(false, self.stop())
                    return
                }
                break
            }

            while !Task.isCancelled {
                let state = await Task.detached(priority: .utility) { Launcher.read(pid)?.state }.value
                guard !Task.isCancelled, let self, self.route === output else { return }
                guard !app.isTerminated, output.valid, let state else {
                    onStopped(false, self.stop())
                    return
                }
                if state != .muted { self.sawActivation = true }
                if state == .live {
                    if !self.listening {
                        self.listening = true
                        onListening()
                    }
                } else if self.listening || ContinuousClock.now >= deadline {
                    // A manual mute is authoritative. Never try to re-arm it.
                    let manual = self.listening && state == .muted
                    let stopped = self.stop()
                    onStopped(manual, stopped)
                    return
                }
                try? await Task.sleep(for: .milliseconds(self.listening ? 350 : 120))
            }
        }
        return true
    }

    func write(_ pcm: Data) -> Bool {
        guard listening, application?.isTerminated == false, let route, route.valid else { return false }
        return route.push(pcm)
    }

    /// Discard queued speech without stopping the silent virtual input or touching Skydive.
    func clearAudio() -> Bool {
        guard let route else { return false }
        route.clearAudio()
        return listening && application?.isTerminated == false && route.valid
    }

    /// Tear down phone audio before doing any AX work. If mute cannot be confirmed, keep the
    /// virtual input selected rather than accidentally giving a still-live session the room mic.
    @discardableResult
    func stop() -> Bool {
        observation?.cancel()
        observation = nil
        guard let route else { return true }
        route.silence()
        self.route = nil
        defer {
            listening = false
            requested = false
            sawActivation = false
            application = nil
        }
        if requested, let app = application, !app.isTerminated {
            let pid = app.processIdentifier
            guard let button = Launcher.read(pid) else { return false }
            if button.state == .muted {
                // A Start just pressed can still be in flight. Never restore the room mic during it.
                guard sawActivation else { return false }
            } else {
                // The AX action can finish just before the label updates. Re-read, never press twice.
                guard button.press() else { return false }
                let deadline = ContinuousClock.now + .milliseconds(120)
                while Launcher.read(pid)?.state != .muted {
                    guard ContinuousClock.now < deadline else { return false }
                    Thread.sleep(forTimeInterval: 0.015)
                }
            }
        }
        return route.restore()
    }
}

/// Only inspect the Skydive launcher's own accessible buttons. Limit both tree size and AX waits
/// so a hung launcher can't stall the host indefinitely. A changed title or unknown state fails shut.
private struct Launcher {
    enum State: Sendable { case muted, connecting, live }
    let state: State
    let button: AXUIElement

    func press() -> Bool {
        AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
    }

    static func read(_ pid: pid_t) -> Launcher? {
        guard AXIsProcessTrusted() else { return nil }
        let end = ContinuousClock.now + .milliseconds(180)
        func value(_ item: AXUIElement, _ name: String) -> CFTypeRef? {
            guard ContinuousClock.now < end else { return nil }
            var result: CFTypeRef?
            return AXUIElementCopyAttributeValue(item, name as CFString, &result) == .success ? result : nil
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        guard let windows = value(app, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
        for window in windows.prefix(32) {
            AXUIElementSetMessagingTimeout(window, 0.1)
            guard value(window, kAXTitleAttribute) as? String == "Skydive Launcher" else { continue }
            var queue = [window]
            var index = 0
            while index < queue.count && ContinuousClock.now < end {
                let node = queue[index]
                index += 1
                AXUIElementSetMessagingTimeout(node, 0.1)
                if value(node, kAXRoleAttribute) as? String == kAXButtonRole {
                    for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute] {
                        switch value(node, key) as? String {
                        case "Mute microphone": return Launcher(state: .live, button: node)
                        case "Cancel voice connection": return Launcher(state: .connecting, button: node)
                        case "Unmute microphone", "Speak to Skydive": return Launcher(state: .muted, button: node)
                        default: break
                        }
                    }
                }
                if queue.count < 256, let children = value(node, kAXChildrenAttribute) as? [AXUIElement] {
                    queue.append(contentsOf: children.prefix(256 - queue.count))
                }
            }
        }
        return nil
    }
}

/// Bind an output-only AUHAL directly by BlackHole's published 2ch device UID. There is no
/// default-output unit, no Mac microphone capture and no retry through another device.
private final class VoiceRoute {
    private static let blackHole = "BlackHole2ch_UID" as CFString
    private let output: AUAudioUnit
    private let device: AudioDeviceID
    private let previous: AudioDeviceID
    private let samples = VoiceSamples()

    private static func system(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func deviceID(blackHoleOnly: Bool) -> AudioDeviceID? {
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: id))
        var address = system(blackHoleOnly ? kAudioHardwarePropertyTranslateUIDToDevice : kAudioHardwarePropertyDefaultInputDevice)
        let host = AudioObjectID(kAudioObjectSystemObject)
        let status: OSStatus
        if blackHoleOnly {
            var uid = Unmanaged.passUnretained(blackHole)
            status = AudioObjectGetPropertyData(host, &address, UInt32(MemoryLayout.size(ofValue: uid)), &uid, &size, &id)
        } else {
            status = AudioObjectGetPropertyData(host, &address, 0, nil, &size, &id)
        }
        return status == noErr && id != kAudioObjectUnknown ? id : nil
    }

    private static func select(_ input: AudioDeviceID) -> Bool {
        var address = system(kAudioHardwarePropertyDefaultInputDevice)
        var id = input
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                          UInt32(MemoryLayout.size(ofValue: id)), &id) == noErr
    }

    init?() {
        guard let id = Self.deviceID(blackHoleOnly: true), let original = Self.deviceID(blackHoleOnly: false) else { return nil }
        previous = original
        device = id
        do {
            let kind = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                                 componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0,
                                                 componentFlagsMask: 0)
            output = try AUAudioUnit(componentDescription: kind)
            try output.setDeviceID(id)
            guard output.deviceID == id, output.outputBusses.count > 0, output.inputBusses.count > 0 else { return nil }
            let hardware = output.outputBusses[0].format
            let rate = hardware.sampleRate
            guard hardware.channelCount == 2, (24_000...192_000).contains(rate),
                  let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else { return nil }
            try output.inputBusses[0].setFormat(format)
            output.outputProvider = { [samples] _, _, frames, _, buffers in
                samples.render(Int(frames), buffers, step: Double(SkydivePacket.sampleRate) / rate)
            }
            try output.allocateRenderResources()
            try output.startHardware()
            guard output.deviceID == id, output.isRunning, original == id || Self.select(id) else {
                silence()
                return nil
            }
        } catch { return nil }
    }

    var valid: Bool {
        output.isRunning && output.deviceID == device && samples.ready && Self.deviceID(blackHoleOnly: false) == device
    }

    func push(_ data: Data) -> Bool { samples.push(data) }
    func clearAudio() { samples.clear() }

    func silence() {
        output.stopHardware()
        output.deallocateRenderResources()
        output.outputProvider = nil
    }

    // An immediate cancel can race the asynchronous switch. Queue a restore even
    // if that switch has not yet taken effect. Preserve a newly selected third input.
    static func shouldRestore(previous: AudioDeviceID, selected: AudioDeviceID, current: AudioDeviceID) -> Bool {
        previous != selected && (current == selected || current == previous)
    }

    func restore() -> Bool {
        guard previous != device else { return true }
        guard let current = Self.deviceID(blackHoleOnly: false) else { return false }
        guard Self.shouldRestore(previous: previous, selected: device, current: current) else { return true }
        return Self.select(previous)
    }
}

/// A short preallocated mono FIFO. No allocation or waiting for the producer in the HAL callback.
/// Interpolate at the driver's actual rate, duplicating the phone's mono signal to both channels.
private final class VoiceSamples: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private static let block = SkydivePacket.byteCount / 2
    private var values = [Float](repeating: 0, count: 6 * VoiceSamples.block)
    // AUHAL can ask for storage by passing nil mData. These pointers survive the render callback.
    private static let maximum = 16_384
    private let scratch = UnsafeMutablePointer<Float>.allocate(capacity: 2 * VoiceSamples.maximum)
    private var rendered = false
    private var head = 0
    private var count = 0
    private var phase = 0.0
    private var primed = false

    deinit { scratch.deallocate() }

    var ready: Bool { lock.withLock { rendered } }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        values.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
        head = 0
        count = 0
        phase = 0
        primed = false
    }

    func push(_ data: Data) -> Bool {
        guard data.count == SkydivePacket.byteCount else { return false }
        lock.lock()
        defer { lock.unlock() }
        if count + Self.block > values.count {
            head = (head + Self.block) % values.count
            count -= Self.block
        }
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for i in 0..<Self.block {
                let raw = bytes.loadUnaligned(fromByteOffset: 2 * i, as: Int16.self)
                values[(head + count) % values.count] = Float(Int16(littleEndian: raw)) / 32768
                count += 1
            }
        }
        return true
    }

    func render(_ frames: Int, _ list: UnsafeMutablePointer<AudioBufferList>, step: Double) -> OSStatus {
        let channels = UnsafeMutableAudioBufferListPointer(list)
        guard channels.count == 2, frames <= Self.maximum else { return kAudio_ParamError }
        let size = UInt32(frames * MemoryLayout<Float>.size)
        for index in 0..<2 {
            if channels[index].mData == nil {
                channels[index].mData = UnsafeMutableRawPointer(scratch.advanced(by: index * Self.maximum))
            } else if channels[index].mDataByteSize < size { return kAudio_ParamError }
            channels[index].mDataByteSize = size
        }
        guard let left = channels[0].mData?.assumingMemoryBound(to: Float.self),
              let right = channels[1].mData?.assumingMemoryBound(to: Float.self) else { return kAudio_ParamError }
        left.update(repeating: 0, count: frames)
        right.update(repeating: 0, count: frames)
        guard lock.lockIfAvailable() else { return noErr }
        defer { lock.unlock() }
        rendered = true
        guard primed || count >= 2 * Self.block else { return noErr }
        primed = true
        for i in 0..<frames {
            guard count > 1 else {
                primed = false
                break
            }
            let next = (head + 1) % values.count
            let sample = values[head] + Float(phase) * (values[next] - values[head])
            left[i] = sample
            right[i] = sample
            phase += step
            if phase >= 1 {
                phase -= 1
                head = next
                count -= 1
            }
        }
        return noErr
    }
}
