// Personal Sill Voice previews only. The installed helper owns verification, signing
// and replacement. AppKit owns the exact process and its graceful quit and restart.
import AppKit
import Observation
import SwiftUI

@MainActor @Observable
final class SpacemanUpdater {
    private struct Event: Decodable {
        let event: String
        let message: String
    }

    private let helper = Bundle.main.url(forResource: "spaceman_update", withExtension: "py", subdirectory: "PersonalUpdate")
    var available: Bool { helper != nil }
    private(set) var locations: [URL] = []
    private(set) var status = "Check for a tested build and install it with your saved Mac identity."
    private(set) var warning = false
    private(set) var busy = false
    private(set) var installing = false
    @ObservationIgnored private var worker: Process?

    private static func isVoice(_ url: URL) -> Bool {
        guard url.resolvingSymlinksInPath().path == url.path,
              let data = try? Data(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return false }
        return info["CFBundleIdentifier"] as? String == "anomaly.spaceman"
            && info["CFBundleExecutable"] as? String == "spaceman-agent"
            && info["SillVoiceDisplayExclusion"] as? String == "1"
    }

    // The helper ships with Sill Voice even when the optional tiler is absent.
    func refreshInstallation() {
        guard available, !busy else { return }
        let copies = ["/Applications", NSHomeDirectory() + "/Applications"].map {
            URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent("Spaceman Voice.app", isDirectory: true)
        }.filter(Self.isVoice)
        if copies != locations { locations = copies }
    }

    private static var running: [NSRunningApplication] {
        ["anomaly.spaceman", "com.kitlangton.spaceman"].flatMap {
            NSRunningApplication.runningApplications(withBundleIdentifier: $0)
        }.filter { !$0.isTerminated }
    }

    private static func matches(_ app: NSRunningApplication, _ target: URL) -> Bool {
        app.bundleURL?.standardizedFileURL.path == target.path
            && app.executableURL?.standardizedFileURL.path == target.appendingPathComponent("Contents/MacOS/spaceman-agent").path
    }

    private static func canUpdate(_ model: AppModel) -> Bool {
        guard let host = model.coordinator, host.canUpdateCompanion, host.skydive?.state == .idle else { return false }
        return !model.personal.busy && model.personal.available && !model.synthetic
    }

    private func fail(_ message: String) {
        warning = true
        status = message
    }

    func update(_ model: AppModel) {
        guard let helper, !busy else { return }
        refreshInstallation()
        guard locations.count == 1, let target = locations.first else { return }
        guard Self.canUpdate(model) else {
            fail("Unlock your Mac, stop Skydive and finish any other update first.")
            return
        }
        let active = Self.running
        guard active.count <= 1, active.allSatisfy({ Self.matches($0, target) }) else {
            fail("Quit the other copy of Spaceman before updating Spaceman Voice.")
            return
        }

        let task = Process(), output = Pipe(), input = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        task.arguments = ["-I", "-B", helper.path, "update", target.path]
        task.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                            "TMPDIR": NSTemporaryDirectory(), "LANG": "en_US.UTF-8"]
        task.standardOutput = output
        task.standardInput = input
        task.standardError = FileHandle.nullDevice
        let reply = input.fileHandleForWriting
        do { try task.run() } catch {
            fail("Couldn’t start the updater. Check your Xcode installation.")
            return
        }
        worker = task
        busy = true
        warning = false
        status = "Checking GitHub for a tested Spaceman Voice build…"
        Task { @MainActor in
            defer {
                try? reply.close()
                worker = nil
                busy = false
                installing = false
                refreshInstallation()
            }
            var reopen = false
            var final: Event?
            var cancellation: String?
            do {
                for try await line in output.fileHandleForReading.bytes.lines {
                    let data = Data(line.utf8)
                    guard final == nil, data.count <= 4096, let item = try? JSONDecoder().decode(Event.self, from: data) else { continue }
                    switch item.event {
                    case "progress": status = item.message
                    case "ready" where !installing:
                        // A quit request can race the helper's final buffered output.
                        guard worker === task, task.isRunning else { return }
                        // No quit for a failed check or an up-to-date installation. Only
                        // a ready, signed replacement gets this far. Never force quit.
                        installing = true
                        status = "Preparing to restart Spaceman Voice…"
                        let live = Self.running
                        if !Self.canUpdate(model) || !Self.isVoice(target) {
                            cancellation = "The Mac or installation changed. Retry on the unlocked Mac."
                        } else if let app = live.first {
                            if live.count == 1, Self.matches(app, target), app.terminate() {
                                let end = ContinuousClock.now + .seconds(25)
                                while !app.isTerminated && ContinuousClock.now < end {
                                    try await Task.sleep(for: .milliseconds(100))
                                }
                                reopen = app.isTerminated
                            }
                            if !reopen { cancellation = "Quit Spaceman Voice and retry the update." }
                        }
                        if cancellation == nil && (!Self.running.isEmpty || !Self.canUpdate(model) || !Self.isVoice(target)) {
                            cancellation = "The Mac or installation changed. Retry on the unlocked Mac."
                        }
                        let decision = cancellation == nil ? "install\n" : "cancel\n"
                        try reply.write(contentsOf: Data(decision.utf8))
                        try? reply.close()
                    case "current", "installed", "rolledBack", "error", "unsafe": final = item
                    default: continue
                    }
                }
            } catch {
                if !installing && task.isRunning { task.terminate() }
            }
            guard let final else {
                fail("The update helper stopped. Check Spaceman Voice in Applications before reopening it.")
                return
            }
            status = final.event == "rolledBack" ? (cancellation ?? final.message) : final.message
            warning = cancellation != nil || (final.event != "current" && final.event != "installed")
            guard reopen, final.event == "installed" || final.event == "rolledBack" else { return }
            guard Self.isVoice(target), Self.running.isEmpty else {
                fail(status + " Reopen Spaceman Voice from Applications when ready.")
                return
            }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.addsToRecentItems = false
            config.allowsRunningApplicationSubstitution = false
            do {
                let app = try await NSWorkspace.shared.openApplication(at: target, configuration: config)
                if Self.matches(app, target) { return }
            } catch {}
            fail(status + " Reopen Spaceman Voice from Applications.")
        }
    }

    func stop() {
        guard !installing, let worker else { return }
        self.worker = nil
        if worker.isRunning { worker.terminate() }
    }
}

struct SpacemanUpdatesSection: View {
    let model: AppModel
    var body: some View {
        let updater = model.personal.spaceman
        let oneCopy = updater.locations.count == 1
        Section {
            if oneCopy {
                HStack {
                    Button("Update Spaceman Voice") { updater.update(model) }
                        .disabled(updater.busy || model.personal.busy)
                    if updater.busy { ProgressView().controlSize(.small) }
                }
            } else if updater.locations.isEmpty {
                Text("With standard Spaceman, windows keep their tiled size. Pinch to zoom. For automatic resizing with Aa and rotation on Apple silicon, switch to Spaceman Voice and turn on Virtual Display.")
                    .fixedSize(horizontal: false, vertical: true)
                Link("Set Up Spaceman Voice", destination: URL(string: "https://github.com/dibstern/sill/blob/skydive-voice/VOICE.md#using-spaceman")!)
            } else {
                Warning("Spaceman Voice.app is in both Applications folders. Keep just one copy to enable updates.")
            }
            if oneCopy || updater.warning {
                Text(updater.status)
                    .font(.callout)
                    .foregroundStyle(updater.warning ? Color.orange : Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text(updater.locations.isEmpty ? "Spaceman Voice (Optional)" : "Spaceman Voice")
        } footer: {
            if oneCopy {
                Footnote("End any active Skydive turn first. A newer build is signed on this Mac. If Spaceman Voice is open, it restarts after installation.")
            }
        }
    }
}
