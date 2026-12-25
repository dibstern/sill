// Modified for the independent Sill Voice fork. See NOTICE.
import AppKit

/// A display with a waveform, legible beside the upstream Sill menu item.
/// A dot means connected, a solid screen means streaming and a badge means attention.
/// Only a live microphone uses colour, so the tint never hides the recording indicator.
enum StatusGlyph {
    enum State: Equatable, CaseIterable {
        case idle, connected, streaming, attention, microphone, microphoneMuted

        var label: String {
            switch self {
            case .microphone: "Sill Voice, Skydive microphone active"
            case .microphoneMuted: "Sill Voice, phone microphone muted, Skydive still connected"
            default: "Sill Voice"
            }
        }
    }

    static let size = NSSize(width: 21, height: 18)

    static let symbolFallback: NSImage? = {
        let image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Sill Voice")
        image?.isTemplate = true
        return image
    }()

    static func image(_ state: State) -> NSImage {
        let microphoneActive = state == .microphone
        let image = NSImage(size: size, flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.saveGState()
            defer { ctx.restoreGState() }

            let ink = microphoneActive ? NSColor.systemRed : NSColor.black
            ctx.setFillColor(ink.cgColor)
            ctx.setStrokeColor(ink.cgColor)
            draw(state, in: ctx)
            return true
        }
        image.isTemplate = !microphoneActive
        image.accessibilityDescription = state.label
        return image
    }

    private static func draw(_ state: State, in ctx: CGContext) {
        let screen = CGRect(x: 1.25, y: 1.75, width: 18.5, height: 11.5)
        ctx.setLineWidth(1.5)
        ctx.setLineCap(.round)
        ctx.addPath(CGPath(roundedRect: screen, cornerWidth: 2, cornerHeight: 2, transform: nil))
        if state == .streaming || state == .microphone || state == .microphoneMuted {
            ctx.drawPath(using: .fillStroke)
        } else {
            ctx.strokePath()
        }
        ctx.fill(CGRect(x: 9.5, y: 13.5, width: 2, height: 3))
        ctx.move(to: CGPoint(x: 6.75, y: 16.25))
        ctx.addLine(to: CGPoint(x: 14.25, y: 16.25))
        ctx.strokePath()

        // Show a microphone instead of relying on colour alone to signal active voice.
        if state == .microphone || state == .microphoneMuted {
            ctx.setBlendMode(.clear)
            let mic = CGRect(x: 9, y: 3, width: 3, height: 5.5)
            ctx.addPath(CGPath(roundedRect: mic, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil))
            ctx.fillPath()
            ctx.setLineWidth(1.25)
            ctx.move(to: CGPoint(x: 7, y: 7))
            ctx.addCurve(to: CGPoint(x: 14, y: 7), control1: CGPoint(x: 7, y: 11.5),
                         control2: CGPoint(x: 14, y: 11.5))
            ctx.move(to: CGPoint(x: 10.5, y: 10.5))
            ctx.addLine(to: CGPoint(x: 10.5, y: 12))
            ctx.strokePath()
            if state == .microphoneMuted {
                let slash = [CGPoint(x: 5.5, y: 3.5), CGPoint(x: 15.5, y: 11.5)]
                ctx.setBlendMode(.normal)
                ctx.setLineWidth(3)
                ctx.strokeLineSegments(between: slash)
                ctx.setBlendMode(.clear)
                ctx.setLineWidth(1.5)
                ctx.strokeLineSegments(between: slash)
            }
            return
        }

        // Cut the waveform out of a filled screen so it takes the menu bar's background.
        if state == .streaming { ctx.setBlendMode(.clear) }
        let halfHeights: [CGFloat] = [0.5, 1.75, 3, 1.25, 0.5]
        for (index, dy) in halfHeights.enumerated() {
            let x = screen.midX + CGFloat(index - 2) * 2.75
            ctx.move(to: CGPoint(x: x, y: screen.midY - dy))
            ctx.addLine(to: CGPoint(x: x, y: screen.midY + dy))
        }
        ctx.strokePath()
        ctx.setBlendMode(.normal)

        guard state == .connected || state == .attention else { return }
        let diameter: CGFloat = state == .attention ? 7 : 4.5
        let badge = CGRect(x: size.width - diameter, y: size.height - diameter, width: diameter, height: diameter)
        ctx.setBlendMode(.clear)
        ctx.fillEllipse(in: badge.insetBy(dx: -1, dy: -1))
        ctx.setBlendMode(.normal)
        ctx.fillEllipse(in: badge)
        if state == .attention {
            ctx.setBlendMode(.clear)
            ctx.fill(CGRect(x: badge.midX - 0.65, y: badge.minY + 1, width: 1.3, height: 2.75))
            ctx.fillEllipse(in: CGRect(x: badge.midX - 0.7, y: badge.minY + 4.6, width: 1.4, height: 1.4))
        }
    }
}
