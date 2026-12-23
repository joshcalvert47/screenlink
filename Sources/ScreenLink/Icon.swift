import Cocoa

enum IconState { case idle, receiving, sending }

/// Drawn in code as a template image, so macOS recolors it for light and dark menu bars.
/// One simple display shape for all states: outline when idle, filled when receiving, and a
/// filled dot on the screen while sending.
func makeStatusIcon(_ state: IconState) -> NSImage {
    // lockFocus rather than the drawing-handler initializer: the lazy handler does not
    // draw reliably in the macOS 10.10 status bar.
    let img = NSImage(size: NSSize(width: 20, height: 17))
    img.lockFocus()
    defer { img.unlockFocus() }
    NSGraphicsContext.current?.imageInterpolation = .high
    NSColor.black.setStroke()
    NSColor.black.setFill()

    // Screen: a rounded rectangle with a thin, even stroke.
    let body = NSBezierPath(roundedRect: NSRect(x: 1.5, y: 5.5, width: 17, height: 10.5),
                            xRadius: 2.5, yRadius: 2.5)
    body.lineWidth = 1.5
    if state == .receiving {
        body.fill()
    } else {
        body.stroke()
    }

    // Stand: one short clean line under the screen.
    let stand = NSBezierPath()
    stand.move(to: NSPoint(x: 6.5, y: 2.5))
    stand.line(to: NSPoint(x: 13.5, y: 2.5))
    stand.lineWidth = 1.5
    stand.lineCapStyle = .round
    stand.stroke()

    // Sending: a small filled dot in the middle of the screen.
    if state == .sending {
        let dot = NSBezierPath(ovalIn: NSRect(x: 8, y: 8.75, width: 4, height: 4))
        dot.fill()
    }

    img.isTemplate = true
    return img
}
