import AppKit
import ApplicationServices
import AVFAudio
import AudioToolbox
import CoreAudio
import Darwin
import Foundation
import os
import Security
import StreamProtocol

/// On macOS 27.3 a general AX grant can cover only some applications.
/// Look up the public target option at runtime so the Mac still builds with the 27.0 SDK.
@MainActor
package enum SkydiveAccess {
    package static let bundleID = "com.openai.sky.dive"
    private static let targetKey: String? = {
        guard #available(macOS 27.3, *), let handle = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(handle) }
        guard let symbol = dlsym(handle, "kAXTrustedCheckOptionTargetBundleIdentifier") else { return nil }
        return symbol.assumingMemoryBound(to: Unmanaged<CFString>.self).pointee.takeUnretainedValue() as String
    }()

    private static func check(prompt: Bool) -> Bool {
        var options: [String: Any] = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt]
        if let targetKey { options[targetKey] = bundleID }
        return AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    package static var granted: Bool { check(prompt: false) }
    /// Called only by a local Mac action. A phone cannot initiate a permission request.
    package static func request() { _ = check(prompt: true) }

    static var denied: SkydivePacket.Issue {
        if #available(macOS 27.3, *) { return .protection }
        return .accessibility
    }
}

/// Never accept an application path, process ID or shortcut from a voice packet. Validate
/// OpenAI's signing team before launch and again on the running process before inspecting it.
private enum SkydiveApp {
    private static let requirement: SecRequirement? = {
        let rule = #"anchor apple generic and identifier "com.openai.sky.dive" and certificate leaf[subject.OU] = "2DC432GLL2""#
        var value: SecRequirement?
        guard SecRequirementCreateWithString(rule as CFString, [], &value) == errSecSuccess else { return nil }
        return value
    }()

    static func valid(_ url: URL) -> Bool {
        var code: SecStaticCode?
        guard let requirement, SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
              let code else { return false }
        return SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    @MainActor
    static func valid(_ app: NSRunningApplication) -> Bool {
        !app.isTerminated && app.bundleIdentifier == SkydiveAccess.bundleID && valid(pid: app.processIdentifier)
    }

    static func valid(pid: pid_t) -> Bool {
        var guest: SecCode?
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        guard let requirement,
              SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess, let guest else { return false }
        return SecCodeCheckValidity(guest, [], requirement) == errSecSuccess
    }

    @MainActor
    static func open(authorized: @escaping @MainActor () -> Bool) async throws -> NSRunningApplication {
        typealias Issue = SkydivePacket.Issue
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: SkydiveAccess.bundleID)
        if !running.isEmpty {
            guard let app = running.first(where: { valid($0) }) else { throw Issue.unverified }
            return app
        }

        let workspace = NSWorkspace.shared
        let chat = workspace.urlForApplication(withBundleIdentifier: "com.openai.chat")
            ?? URL(fileURLWithPath: "/Applications/ChatGPT.app")
        let embedded = chat.appendingPathComponent("Contents/Resources/Skydive.app")
        let candidates = [embedded, workspace.urlForApplication(withBundleIdentifier: SkydiveAccess.bundleID)]
            .compactMap { $0 }.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !candidates.isEmpty else { throw Issue.installation }
        let candidate = await Task.detached(priority: .userInitiated) {
            candidates.first(where: { SkydiveApp.valid($0) })
        }.value
        try Task.checkCancellation()
        guard let candidate else { throw Issue.unverified }
        guard authorized() else { throw Issue.timedOut }
        guard SkydiveAccess.granted else { throw SkydiveAccess.denied }
        let config = NSWorkspace.OpenConfiguration()
        config.promptsUserIfNeeded = false
        let app = try await workspace.openApplication(at: candidate, configuration: config)
        try Task.checkCancellation()
        guard valid(app) else { throw Issue.unverified }
        return app
    }
}

/// One locally authorized, authenticated session at a time. The caller owns disconnect, lock and
/// packet deadlines. A start can reveal Skydive, but never grants permissions or changes Mac playback.
@MainActor
final class SkydiveBridge {
    private typealias Issue = SkydivePacket.Issue
    private var route: VoiceRoute?
    private var application: NSRunningApplication?
    private var observation: Task<Void, Never>?
    private var pendingStop: VoiceStop?
    private var recovery: Task<Void, Never>?
    private var listening = false
    private var requested = false
    private var sawActivation = false

    func start(authorized: @escaping @MainActor () -> Bool,
               onListening: @escaping @MainActor () -> Void,
               onStopped: @escaping @MainActor (SkydivePacket.Issue?, Bool) -> Void) {
        guard pendingStop == nil else { onStopped(.checkMicrophone, false); return }
        observation = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                let app = try await self.prepare(authorized)
                let deadline = ContinuousClock.now + .seconds(5)
                while !Task.isCancelled {
                    let pid = app.processIdentifier
                    let state = await Task.detached(priority: .utility) { Launcher.read(pid)?.state }.value
                    try Task.checkCancellation()
                    guard !app.isTerminated else { throw Issue.launch }
                    guard self.route?.valid == true else { throw Issue.audioRoute }
                    guard let state else {
                        // A transient AX gap is possible while Speak changes to the listening UI.
                        // Never re-press Speak. Once live, loss of observation stops immediately.
                        guard !self.listening, ContinuousClock.now < deadline else { throw Issue.confirmation }
                        try await Task.sleep(for: .milliseconds(120))
                        continue
                    }
                    if state != .muted { self.sawActivation = true }
                    if state == .live {
                        if !self.listening {
                            guard authorized() else { throw Issue.timedOut }
                            self.listening = true
                            onListening()
                        }
                    } else if self.listening || ContinuousClock.now >= deadline {
                        let manual = self.listening && state == .muted
                        onStopped(manual ? nil : .confirmation, self.stop())
                        return
                    }
                    try await Task.sleep(for: .milliseconds(self.listening ? 350 : 120))
                }
            } catch {
                guard !Task.isCancelled else { return }
                onStopped((error as? Issue) ?? .launch, self.stop())
            }
        }
    }

    private func prepare(_ authorized: @escaping @MainActor () -> Bool) async throws -> NSRunningApplication {
        try Task.checkCancellation()
        guard authorized() else { throw Issue.timedOut }
        guard SkydiveAccess.granted else { throw SkydiveAccess.denied }
        guard VoiceRoute.hasBlackHole else { throw Issue.blackHole }
        let app = try await SkydiveApp.open(authorized: authorized)
        try Task.checkCancellation()
        application = app
        let pid = app.processIdentifier
        let start = ContinuousClock.now
        var reveal = Launcher.Reveal()
        if app.isHidden { app.unhide() }
        while true {
            try Task.checkCancellation()
            guard authorized() else { throw Issue.timedOut }
            guard !app.isTerminated else { throw Issue.launch }
            guard SkydiveAccess.granted else { throw SkydiveAccess.denied }
            let scan = Launcher.inspect(pid)
            if scan.denied { throw SkydiveAccess.denied }
            if let button = scan.control {
                guard button.state == .muted else { throw Issue.alreadyActive }
                break
            }
            let elapsed = start.duration(to: .now)
            guard elapsed < .seconds(8) else { throw Issue.launcher }
            if reveal.shouldOpen(missing: scan.missing, ready: app.isFinishedLaunching, elapsed: elapsed) {
                guard authorized(), SkydiveAccess.granted, SkydiveApp.valid(app), Launcher.reveal() else {
                    throw Issue.launcher
                }
            }
            try await Task.sleep(for: .milliseconds(140))
        }

        guard authorized(), !app.isTerminated, let output = VoiceRoute() else { throw Issue.audioRoute }
        route = output
        let deadline = ContinuousClock.now + .seconds(2)
        while !output.valid {
            guard ContinuousClock.now < deadline else { throw Issue.audioRoute }
            try await Task.sleep(for: .milliseconds(80))
        }

        // Refetch immediately before pressing. Never take over an existing voice session.
        guard authorized(), !app.isTerminated, SkydiveApp.valid(app) else { throw Issue.launch }
        guard SkydiveAccess.granted else { throw SkydiveAccess.denied }
        // Switching input can rebuild the launcher. Retry reads only, never the toggle.
        let refreshUntil = ContinuousClock.now + .milliseconds(900)
        var refreshed = Launcher.read(pid)
        while refreshed == nil && ContinuousClock.now < refreshUntil {
            try await Task.sleep(for: .milliseconds(100))
            guard authorized(), !app.isTerminated, SkydiveApp.valid(app) else { throw Issue.launch }
            guard SkydiveAccess.granted else { throw SkydiveAccess.denied }
            refreshed = Launcher.read(pid)
        }
        guard let button = refreshed else { throw Issue.launcher }
        guard button.state == .muted else { throw Issue.alreadyActive }
        guard authorized(), output.valid else { throw Issue.audioRoute }
        requested = true
        guard button.press() else { throw Issue.press }
        return app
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

    /// Silence the phone immediately, even on quit. Keep the stopped route (including the
    /// original input) until we have positive confirmation that it is safe to restore it.
    @discardableResult
    func stop() -> Bool {
        guard pendingStop == nil else { return false }
        observation?.cancel()
        observation = nil
        listening = false
        guard let route else { application = nil; return true }
        route.silence()
        let stop = VoiceStop(sawActivation: sawActivation, requested: requested)
        pendingStop = stop
        guard let app = application, !app.isTerminated else { return restoreInput() }
        // Try to mute once even if the process is about to exit. Never poll the
        // main thread here. The phone may be reconnecting on another interface.
        guard SkydiveAccess.granted else { return false }
        return completeStop(stop.inspect(app.processIdentifier))
    }

    /// Only one observer can own teardown. It cannot start Skydive, reveal the launcher,
    /// open a microphone or accept speech. Keep checking after a lock or sleep/wake.
    func recover(onRecovered: @escaping @MainActor () -> Void) {
        guard pendingStop != nil, recovery == nil else { return }
        recovery = Task { @MainActor [weak self] in
            var delay = 40
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let self else { return }
                if await self.retryStop() {
                    self.recovery = nil
                    onRecovered()
                    return
                }
                delay = min(2_000, delay * 2)
            }
        }
    }

    private func retryStop() async -> Bool {
        guard let stop = pendingStop else { return false }
        guard let app = application, !app.isTerminated else { return restoreInput() }
        guard SkydiveAccess.granted else { return false }
        let pid = app.processIdentifier
        let result = await Task.detached(priority: .utility) { stop.inspect(pid) }.value
        return !Task.isCancelled && completeStop(result)
    }

    private func completeStop(_ result: (stop: VoiceStop, mutedAt: ContinuousClock.Instant?)) -> Bool {
        pendingStop = result.stop
        // A sleep or a stalled main actor can make an otherwise good observation stale.
        guard let muted = result.mutedAt, muted.duration(to: .now) < .milliseconds(300) else { return false }
        return restoreInput()
    }

    private func restoreInput() -> Bool {
        guard route?.restore() == true else { return false }
        self.route = nil
        requested = false
        sawActivation = false
        application = nil
        pendingStop = nil
        return true
    }
}

/// The AX button is a toggle. An AX timeout can mean the action happened but the UI
/// has not caught up. Retry observation, never the action. Do not press a button that
/// appears much later (e.g. someone starting an unrelated turn after waking the Mac).
private struct VoiceStop: Sendable {
    enum Action { case wait, mute, restore }
    private let began = ContinuousClock.now
    private var activationPending: Bool
    private var mayMute: Bool

    init(sawActivation: Bool, requested: Bool = true) {
        // The user could have started their own turn while the route was changing
        // but before Sill Voice pressed Speak. In that case only observe.
        activationPending = requested && !sawActivation
        mayMute = requested
    }

    mutating func observe(_ state: Launcher.State?, elapsed: Duration) -> Action {
        guard let state else { return .wait }
        if state == .muted {
            // A Start just pressed can still be in flight. A pre-start idle label
            // is insufficient, regardless of how much time has elapsed.
            guard !activationPending else { return .wait }
            mayMute = false
            return .restore
        }
        activationPending = false
        guard mayMute, elapsed < .seconds(5) else { return .wait }
        mayMute = false
        return .mute
    }

    func inspect(_ pid: pid_t) -> (stop: VoiceStop, mutedAt: ContinuousClock.Instant?) {
        guard SkydiveApp.valid(pid: pid) else { return (self, nil) }
        var next = self
        let button = Launcher.read(pid)
        switch next.observe(button?.state, elapsed: began.duration(to: .now)) {
        case .wait: return (next, nil)
        case .mute:
            // One immediate confirmation can finish a synchronous app quit. If the
            // label is stale or AX timed out, only the async observer continues.
            guard button?.press() == true, Launcher.read(pid)?.state == .muted else { return (next, nil) }
            return (next, .now)
        case .restore: return (next, .now)
        }
    }
}

/// Inspect only the verified Skydive process, never the foreground app. Limit both
/// tree size and AX waits. A changed title, unreadable tree or unknown state fails shut.
private struct Launcher {
    enum State: Sendable { case muted, connecting, live }
    let state: State
    let button: AXUIElement

    func press() -> Bool {
        AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
    }

    /// Allow a cold launch to settle. The default Control-Space shortcut toggles visibility,
    /// so send it at most once and only after repeated successful empty window reads.
    struct Reveal {
        private var sent = false
        private var missingSince: Duration?

        mutating func shouldOpen(missing: Bool, ready: Bool, elapsed: Duration) -> Bool {
            guard !sent, missing, ready else { missingSince = nil; return false }
            guard let since = missingSince else { missingSince = elapsed; return false }
            guard elapsed - since >= .milliseconds(850) else { return false }
            sent = true
            return true
        }
    }

    static func reveal() -> Bool {
        guard CGPreflightPostEventAccess(),
              let press = CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: true),
              let release = CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: false) else { return false }
        press.flags = .maskControl
        release.flags = .maskControl
        press.post(tap: .cghidEventTap)
        release.post(tap: .cghidEventTap)
        return true
    }

    struct Scan {
        var control: Launcher?
        var denied = false
        var missing = false
    }

    static func read(_ pid: pid_t) -> Launcher? { inspect(pid).control }

    static func isLauncher(_ title: String?) -> Bool {
        switch title?.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "Skydive Launcher", "Skydive": return true
        default: return false
        }
    }

    static func state(for label: String?) -> State? {
        switch label?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "mute microphone": return .live
        case "cancel voice connection": return .connecting
        case "unmute microphone", "speak to skydive": return .muted
        default: return nil
        }
    }

    static func inspect(_ pid: pid_t) -> Scan {
        let end = ContinuousClock.now + .milliseconds(180)
        var denied = false
        var incomplete = false
        func value(_ item: AXUIElement, _ name: String) -> CFTypeRef? {
            guard ContinuousClock.now < end else { return nil }
            var result: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(item, name as CFString, &result)
            if status == .apiDisabled { denied = true }
            if status != .success && status != .noValue && status != .attributeUnsupported { incomplete = true }
            return status == .success ? result : nil
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        let listed = value(app, kAXWindowsAttribute) as? [AXUIElement]
        var windows = Array((listed ?? []).prefix(32))
        // Floating panels can be focused without appearing in AXWindows.
        for key in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            if let panel = value(app, key), CFGetTypeID(panel) == AXUIElementGetTypeID(),
               !windows.contains(where: { CFEqual($0, panel) }) {
                windows.insert(panel as! AXUIElement, at: 0)
            }
        }
        var canReveal = listed.map { $0.count <= 32 } ?? false
        for window in windows {
            AXUIElementSetMessagingTimeout(window, 0.1)
            // An untitled overlay can outlive the launcher. A real AX failure, unlike
            // an absent title, still suppresses the shortcut.
            guard isLauncher(value(window, kAXTitleAttribute) as? String) else { continue }
            if value(window, kAXMinimizedAttribute) as? Bool == true { continue }
            canReveal = false
            var queue = [window]
            var index = 0
            while index < queue.count && ContinuousClock.now < end {
                let node = queue[index]
                index += 1
                AXUIElementSetMessagingTimeout(node, 0.1)
                if value(node, kAXRoleAttribute) as? String == kAXButtonRole {
                    for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXValueAttribute] {
                        if let match = state(for: value(node, key) as? String) {
                            return Scan(control: Launcher(state: match, button: node))
                        }
                    }
                }
                if queue.count < 256, let children = value(node, kAXChildrenAttribute) as? [AXUIElement] {
                    queue.append(contentsOf: children.prefix(256 - queue.count))
                }
            }
        }
        return Scan(denied: denied, missing: canReveal && !denied && !incomplete && ContinuousClock.now < end)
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

    static var hasBlackHole: Bool { deviceID(blackHoleOnly: true) != nil }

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
        samples.clear()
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
