// Sill Voice
import Foundation

/// Spaceman owns the screen, position and size of tiled and parked windows. Moving one
/// onto Sill's temporary display can leave the captured rectangle empty after it retiles.
/// This policy applies only to an individual window. Never substitute a desktop image.
enum SpacemanCapture {
    // Anomaly's tiling manager changed identifier after 0.3.0. The unrelated Spaces
    // menu bar app has the same name, so intentionally do not match by process name.
    static let bundleIDs = ["anomaly.spaceman", "com.kitlangton.spaceman"]

    enum Integration { case absent, stock, excludesVoice }

    /// Check every running instance. A stock copy, unreadable marker, or unknown
    /// version wins over a compatible copy. This flag never grants access.
    static func integration(_ versions: [String?]) -> Integration {
        guard !versions.isEmpty else { return .absent }
        return versions.allSatisfy { $0 == "1" } ? .excludesVoice : .stock
    }

    static func managesWindow(_ app: Integration, staging: Bool) -> Bool {
        app == .stock || (app == .excludesVoice && !staging)
    }

    enum Mode: Equatable {
        case normal, managed
        var permitsWindowChanges: Bool { self == .normal }
    }

    static func mode(window: Bool, running: Bool) -> Mode {
        window && running ? .managed : .normal
    }

    /// Recheck after the hop to the main actor, ignoring an old window or a
    /// change that another select already took. A poll of a stable app is a no-op.
    static func needsRestart(window: UInt32, active: UInt32?, mode: Mode, running: Bool,
                             connected: Bool, canAct: Bool, busy: Bool) -> Bool {
        !busy && canAct && connected && window == active && (mode == .managed) != running
    }
}
