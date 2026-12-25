// Sill Voice
import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Spotlight can remember a position above the top of a shorter Virtual Desktop.
/// CG and Accessibility both use global points with a top-left origin.
enum VirtualDesktopSpotlight {
    static func requested(by stroke: KeyStroke) -> Bool {
        stroke.down && stroke.virtualKey == 49 && stroke.flags & ~KeyStrokes.capsLock == KeyStrokes.command
    }

    /// On newer Macs the search panel can also be hosted by Siri AI. Match the
    /// system app, never a localized window title or an app with the same name.
    static func isSearchHost(_ bundlePath: String?) -> Bool {
        bundlePath == "/System/Library/CoreServices/Spotlight.app" || bundlePath == "/System/Applications/Siri AI.app"
    }

    /// Correct only a clipped top edge, keeping the person's horizontal position.
    /// Give the search field a little space below the menu bar, even if results
    /// make the panel taller than the entire display.
    static func destination(panel: CGRect, desktop: CGRect, visible: CGRect) -> CGPoint? {
        let area = desktop.intersection(visible)
        guard !area.isEmpty, panel.width >= 180, panel.height >= 24,
              panel.midX >= desktop.minX, panel.midX < desktop.maxX,
              panel.maxY > desktop.minY, panel.minY < area.minY else { return nil }
        let gap = min(32, max(0, area.height - panel.height))
        return CGPoint(x: panel.minX, y: area.minY + gap)
    }
}
