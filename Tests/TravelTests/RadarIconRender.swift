import AppKit
import Testing
@testable import Travel

/// TRAVEL_ICON_OUT=<png>: the radar badge and the receiver disc, enlarged.
struct RadarIconRender {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TRAVEL_ICON_OUT"] != nil))
    @MainActor func render() throws {
        let badge = GlobeView.Coordinator.radarImage("II12", selected: false)
        let receiver = GlobeView.Coordinator.receiverImage(connected: true)
        let menu = GlobeView.Coordinator.radarToolbarIcon
        let contrail = AtmosphereOverlay.contrailIcon
        let scale = 6.0
        let size = NSSize(width: (badge.size.width + receiver.size.width + 60) * scale, height: 26 * scale)
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor(white: 0.25, alpha: 1).setFill()
            NSRect(origin: .zero, size: size).fill()
            badge.draw(in: NSRect(x: 4 * scale, y: 4 * scale, width: badge.size.width * scale, height: badge.size.height * scale))
            receiver.draw(in: NSRect(x: (badge.size.width + 10) * scale, y: 2 * scale, width: 22 * scale, height: 22 * scale))
            menu.draw(in: NSRect(x: (badge.size.width + 34) * scale, y: 5 * scale, width: 16 * scale, height: 16 * scale))
            contrail.draw(in: NSRect(x: (badge.size.width + 52) * scale, y: 5 * scale, width: 18 * scale, height: 16 * scale))
            return true
        }
        let tiff = try #require(image.tiffRepresentation)
        let png = try #require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: ProcessInfo.processInfo.environment["TRAVEL_ICON_OUT"]!))
    }
}
