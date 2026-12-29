// Personal Sill Voice previews only. The stable release updater stays separate.
import AppKit
import Observation
import StreamProtocol
import SwiftUI

@MainActor @Observable
final class PersonalUpdater {
    private struct Event: Decodable {
        let event: String
        let message: String
        let build: String?
        let url: String?
        let expires: Int?
        let receipt: Data?
    }

    private var confirmed = false
    private var outstanding: Event?
    private let helper = Bundle.main.url(forResource: "voice_update", withExtension: "py", subdirectory: "PersonalUpdate")
    let spaceman = SpacemanUpdater()
    var available: Bool { helper != nil }
    private(set) var status = "Check GitHub for a newer preview."
    private(set) var warning: String?
    private(set) var sharing = false
    private(set) var macReady = false
    private(set) var phoneReady = false
    private(set) var busy = false
    private(set) var installing = false
    @ObservationIgnored private var worker: Process?
    @ObservationIgnored private weak var model: AppModel?

    func start(model: AppModel) {
        guard available, !model.synthetic else { return }
        self.model = model
        model.coordinator?.skydive?.installingUpdate = { [weak self] in self?.installing == true }
        model.coordinator?.skydive?.phoneCurrent = { [weak self] receipt in
            guard let self, self.sharing, let offer = self.outstanding, offer.receipt == receipt,
                  let expiry = offer.expires, Double(expiry) > Date().timeIntervalSince1970 else { return }
            self.confirmed = true
            self.status = "Paired iPhone is up to date. Closing the private link…"
            self.stop()
        }
        model.coordinator?.skydive?.updateMac = { [weak self] install, reply in
            guard let self, !self.busy, !self.spaceman.busy, !install || self.macReady else {
                reply(.macBlocked)
                return
            }
            if !install && self.macReady {
                reply(.macStaged)
                return
            }
            self.run(install ? "install" : "prepare", reply: reply)
        }
        run("status")
    }

    func check() {
        guard !busy, !spaceman.busy else { return }
        warning = nil
        run("prepare")
    }
    func share() { run("share") }
    func stop() {
        if !installing, let worker, worker.isRunning { worker.terminate() }
        clearOffer()
    }

    func restart() {
        guard macReady, !busy, !spaceman.busy, let model else { return }
        if let state = model.coordinator?.skydive?.state, state != .idle {
            status = "Stop Skydive and check the Mac microphone before restarting."
            return
        }
        let alert = NSAlert()
        alert.messageText = "Restart Sill Voice to update this Mac?"
        alert.informativeText = "This will disconnect current sessions. Finish the iPhone installation first, or share it again after reconnecting."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Update and Restart")
        if alert.runModal() == .alertSecondButtonReturn { run("install") }
    }

    private func clearOffer() {
        if sharing { model?.coordinator?.setPhoneUpdate(Data()) }
        outstanding = nil
        sharing = false
    }

    private func run(_ command: String, reply: (@MainActor (SkydivePacket) -> Void)? = nil) {
        guard let helper, !busy, !spaceman.busy, let model, !model.synthetic else { return }
        let task = Process()
        let pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        task.arguments = ["-I", "-B", helper.path, command]
        task.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                            "TMPDIR": NSTemporaryDirectory(), "LANG": "en_US.UTF-8"]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        task.standardInput = FileHandle.nullDevice
        do { try task.run() } catch {
            reply?(.macError)
            status = "Couldn’t start the update helper. Check your Xcode installation."
            return
        }
        reply?(command == "install" ? .macInstalling : .macChecking)
        worker = task
        busy = true
        installing = command == "install"
        if command == "share" { status = "Opening a private Tailscale link…" }
        Task { @MainActor in
            var result: String?
            do {
                for try await line in pipe.fileHandleForReading.bytes.lines {
                    let data = Data(line.utf8)
                    guard data.count <= 4096, let item = try? JSONDecoder().decode(Event.self, from: data) else { continue }
                    switch item.event {
                    case "progress": status = item.message
                    case "renewalWarning": warning = item.message
                    case "offer":
                        guard command == "share", item.url != nil, item.expires != nil,
                              item.build != nil, item.receipt?.count == SkydivePacket.ticketSize, data.count <= 1024 else { continue }
                        status = item.message
                        confirmed = false
                        outstanding = item
                        sharing = true
                        model.coordinator?.setPhoneUpdate(data)
                    case "closed" where command == "share" && confirmed:
                        status = macReady ? "Paired iPhone is up to date. Choose Update Mac to restart." : "Paired iPhone is up to date."
                        result = item.event
                    case "prepared", "staged", "available", "current", "error", "closed", "installed":
                        status = item.message
                        result = item.event
                    default: break
                    }
                }
            } catch { if task.isRunning { task.terminate() } }
            clearOffer()
            worker = nil
            busy = false
            installing = false
            switch result {
            case "prepared":
                phoneReady = true
                macReady = true
                if let reply { reply(.macStaged) } else { share() }
            case "current": reply?(.macCurrent)
            case "error":
                if command == "install" { macReady = false }
                reply?(.macError)
            case "staged": macReady = true; phoneReady = true
            case "available": phoneReady = true
            case "installed":
                // Quit from the main run loop so AppDelegate can complete asynchronous teardown.
                DispatchQueue.main.async { model.permissions.relaunch() }
            case nil: reply?(.macError); status = "The helper stopped. Check Xcode and retry."
            default: break
            }
        }
    }
}

struct PersonalUpdatesSection: View {
    let updater: PersonalUpdater

    var body: some View {
        Section {
            Text(updater.status)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            if let warning = updater.warning { Text(warning).foregroundStyle(.orange) }
            HStack {
                if updater.sharing {
                    Button("Stop Sharing") { updater.stop() }
                } else {
                    Button("Check for Updates") { updater.check() }.disabled(updater.busy)
                    if updater.phoneReady {
                        Button("Share iPhone Update") { updater.share() }.disabled(updater.busy)
                    }
                    if updater.busy { ProgressView().controlSize(.small) }
                }
                if updater.macReady {
                    Button("Update Mac…") { updater.restart() }.disabled(updater.busy)
                }
            }
            .disabled(updater.spaceman.busy)
        } header: {
            Text("Sill Voice previews")
        } footer: {
            Text("A check downloads and signs newer builds on this Mac. The iPhone installer is shared for up to 15 minutes over your Tailscale account. HTTPS certificates publish the Mac’s DNS name. Reconnect the updated iPhone to close sharing automatically, or stop sharing manually before restarting the Mac.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
