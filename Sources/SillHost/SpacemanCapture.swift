// Sill Voice
import Foundation

/// Spaceman owns the screen, position and size of tiled and parked windows. Moving one
/// onto Sill's temporary display can leave the captured rectangle empty after it retiles.
/// This policy applies only to an individual window. Never substitute a desktop image.
enum SpacemanCapture {
    // Anomaly's tiling manager changed identifier after 0.3.0. The unrelated Spaces
    // menu bar app has the same name, so intentionally do not match by process name.
    static func running(_ hasBundle: (String) -> Bool) -> Bool {
        hasBundle("anomaly.spaceman") || hasBundle("com.kitlangton.spaceman")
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
