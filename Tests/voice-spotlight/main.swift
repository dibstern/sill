import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

typealias Spotlight = VirtualDesktopSpotlight

let phone = NSObject()
var keys = KeyStrokes()
let shortcut = KeyChord.spotlight.flatMap { event -> [KeyStroke] in
    guard case let .key(usage, down, modifiers) = event else { fatalError() }
    return keys.key(usage: usage, down: down, modifiers: modifiers, from: ObjectIdentifier(phone))!
}
precondition(shortcut.filter(Spotlight.requested).count == 1 && keys.down.isEmpty)
for flags in [UInt64(0), KeyStrokes.shift | KeyStrokes.command, KeyStrokes.option | KeyStrokes.command,
              KeyStrokes.control | KeyStrokes.command] {
    precondition(!Spotlight.requested(by: KeyStroke(virtualKey: 49, down: true, flags: flags)))
}
precondition(Spotlight.requested(by: KeyStroke(virtualKey: 49, down: true, flags: KeyStrokes.command | KeyStrokes.capsLock)))
precondition(!Spotlight.requested(by: KeyStroke(virtualKey: 49, down: false, flags: KeyStrokes.command)))
precondition(!Spotlight.requested(by: KeyStroke(virtualKey: 0, down: true, flags: KeyStrokes.command)))
precondition(Spotlight.isSearchHost("/System/Library/CoreServices/Spotlight.app"))
precondition(Spotlight.isSearchHost("/System/Applications/Siri AI.app"))
precondition(!Spotlight.isSearchHost("/Applications/Spotlight.app") && !Spotlight.isSearchHost(nil))

// The Virtual Desktop is to the left and a little above the Mac display.
let desktop = CGRect(x: -800, y: -80, width: 800, height: 360)
let visible = CGRect(x: -800, y: -56, width: 800, height: 320)
let clipped = CGRect(x: -710, y: -110, width: 600, height: 64)
func target(_ panel: CGRect) -> CGPoint? {
    Spotlight.destination(panel: panel, desktop: desktop, visible: visible)
}
precondition(target(clipped) == CGPoint(x: -710, y: -24))
precondition(target(clipped.offsetBy(dx: 0, dy: 40)) == CGPoint(x: -710, y: -24))  // behind menu bar
precondition(target(clipped.offsetBy(dx: 0, dy: 54)) == nil)                       // already visible
precondition(target(clipped.offsetBy(dx: 800, dy: 0)) == nil)                       // another display
precondition(target(clipped.offsetBy(dx: 0, dy: -70)) == nil)                       // no overlap
precondition(target(CGRect(x: -710, y: -110, width: 600, height: 540)) == CGPoint(x: -710, y: -56))
precondition(Spotlight.destination(panel: clipped, desktop: desktop, visible: .null) == nil)
print("Virtual Desktop Spotlight shortcut and placement checks passed.")
