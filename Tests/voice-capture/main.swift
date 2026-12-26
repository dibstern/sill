import Foundation

typealias Capture = SpacemanCapture
precondition(Set(Capture.bundleIDs) == ["anomaly.spaceman", "com.kitlangton.spaceman"])
precondition(Capture.integration([]) == .absent)
for markers: [String?] in [[nil], ["0"], ["2"], ["1", nil], ["1", "future"]] {
    precondition(Capture.integration(markers) == .stock)
}
precondition(Capture.integration(["1", "1"]) == .excludesVoice)
for staging in [true, false] {
    precondition(!Capture.managesWindow(.absent, staging: staging))
    precondition(Capture.managesWindow(.stock, staging: staging))
    precondition(Capture.managesWindow(.excludesVoice, staging: staging) == !staging)
}

// Window staging and Aa fitting are both skipped for a managed window. Desktop
// capture and regular windows stay on the usual paths regardless of the user setting.
for window in [true, false] {
    for running in [true, false] {
        let mode = Capture.mode(window: window, running: running)
        precondition(mode.permitsWindowChanges == !(window && running))
    }
}

// A tiler launch and quit while a stream is idle should each cost one switch,
// with no switch after a lock, window change or last disconnect.
for mode in [Capture.Mode.normal, .managed] {
    let change = mode == .normal
    func restart(_ running: Bool, active: UInt32? = 7, connected: Bool = true, canAct: Bool = true, busy: Bool = false) -> Bool {
        Capture.needsRestart(window: 7, active: active, mode: mode, running: running,
                             connected: connected, canAct: canAct, busy: busy)
    }
    precondition(restart(change))
    precondition(!restart(!change))
    precondition(!restart(change, active: nil))
    precondition(!restart(change, active: 8))
    precondition(!restart(change, connected: false))
    precondition(!restart(change, canAct: false))
    precondition(!restart(change, busy: true))
}

// A new client can decode an old stream. An old client still sees a regular
// window and receives no extra fields on unmanaged windows.
var stream = RunningStream(width: 100, height: 80, fps: 60, mbps: 10, onVirtualDisplay: false)
let old = try JSONEncoder().encode(stream)
let decoded = try JSONDecoder().decode(RunningStream.self, from: old)
precondition(decoded.windowSizeManaged == nil && !String(decoding: old, as: UTF8.self).contains("windowSizeManaged"))
stream.windowSizeManaged = true
let managed = try JSONDecoder().decode(RunningStream.self, from: JSONEncoder().encode(stream))
precondition(managed.windowSizeManaged == true && !managed.onVirtualDisplay)
print("Spaceman detection, direct window mode, connection lifecycle and optional geometry flag OK")
