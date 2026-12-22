import Cocoa

enum IconState { case idle, receiving, sending }

/// Drawn in code as a template image, so macOS recolors it for light and dark menu bars.
func makeStatusIcon(_ state: IconState) -> NSImage {
    // lockFocus rather than the drawing-handler initializer: the lazy handler does not
    // draw reliably in the macOS 10.10 status bar.
    let img = NSImage(size: NSSize(width: 20, height: 17))
    img.lockFocus()
    defer { img.unlockFocus() }
    NSGraphicsContext.current?.imageInterpolation = .high
    NSColor.black.setStroke()
    NSColor.black.setFill()

        // Monitor body: outline when idle, filled while receiving.
        let body = NSBezierPath(roundedRect: NSRect(x: 1.5, y: 5, width: 17, height: 11),
                                xRadius: 2, yRadius: 2)
        body.lineWidth = 1.6
        if state == .receiving { body.fill() } else { body.stroke() }

        // Stand.
        let stand = NSBezierPath()
        stand.move(to: NSPoint(x: 6.5, y: 2.5)); stand.line(to: NSPoint(x: 13.5, y: 2.5))
        stand.move(to: NSPoint(x: 10, y: 5)); stand.line(to: NSPoint(x: 10, y: 2.5))
        stand.lineWidth = 1.6
        stand.stroke()

        // Arrow across the screen while sending.
        if state == .sending {
            let arrow = NSBezierPath()
            arrow.move(to: NSPoint(x: 5.5, y: 10.5)); arrow.line(to: NSPoint(x: 13, y: 10.5))
            arrow.move(to: NSPoint(x: 10, y: 13.25)); arrow.line(to: NSPoint(x: 13, y: 10.5))
            arrow.line(to: NSPoint(x: 10, y: 7.75))
            arrow.lineWidth = 1.6
            arrow.lineCapStyle = .round
            arrow.lineJoinStyle = .round
            arrow.stroke()
        }
    img.isTemplate = true
    return img
}
