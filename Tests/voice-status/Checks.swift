// Modified for the independent Sill Voice fork. See NOTICE.
import AppKit

/// Exercise the drawing handlers without creating a live menu item or starting a host.
@main
struct VoiceStatusChecks {
    @MainActor
    static func main() {
        var drawings = Set<Data>()
        for state in StatusGlyph.State.allCases {
            let image = StatusGlyph.image(state)
            let active = state == .microphone
            if active { precondition(image.accessibilityDescription?.contains("microphone active") == true) }
            if state == .microphoneMuted {
                precondition(image.accessibilityDescription?.contains("microphone muted") == true)
            }
            precondition(image.size == StatusGlyph.size)
            precondition(image.isTemplate == !active)
            precondition(image.accessibilityDescription?.hasPrefix("Sill Voice") == true)
            guard let data = image.tiffRepresentation, !data.isEmpty else {
                fatalError("Could not draw a Sill Voice status icon")
            }
            precondition(drawings.insert(data).inserted, "Two menu bar states share the same drawing")
        }

        print("Sill Voice menu bar passed for \(drawings.count) states")
    }
}
