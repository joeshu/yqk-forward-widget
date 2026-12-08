import AppKit
import Foundation

guard CommandLine.arguments.count == 3,
      let image = NSImage(contentsOfFile: CommandLine.arguments[1]),
      let data = image.tiffRepresentation,
      let bitmap = NSBitmapImageRep(data: data),
      let geometry = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))) as? [String: Double],
      let scale = geometry["screen_scale"], let x = geometry["dock_x"], let y = geometry["dock_y"],
      let w = geometry["dock_w"], let h = geometry["dock_h"] else {
    fatalError("Missing portrait screenshot or geometry")
}
var minX = bitmap.pixelsWide, minY = bitmap.pixelsHigh, maxX = 0, maxY = 0
// Inspect decoded colours, not UIView/Metal sizes. The regression leaves a
// correctly sized layer with a small video stuck in the old 16:9 viewport.
for py in stride(from: Int((y + 2) * scale), to: Int((y + h - 2) * scale), by: 3) {
    for px in stride(from: Int((x + 2) * scale), to: Int((x + w - 2) * scale), by: 3) {
        guard let c = bitmap.colorAt(x: px, y: py)?.usingColorSpace(.deviceRGB) else { continue }
        let channels = [c.redComponent, c.greenComponent, c.blueComponent]
        if channels.max()! - channels.min()! > 0.5 && channels.max()! > 0.65 {
            minX = min(minX, px); maxX = max(maxX, px)
            minY = min(minY, py); maxY = max(maxY, py)
        }
    }
}
let visibleW = Double(maxX - minX) / scale, visibleH = Double(maxY - minY) / scale
let centerY = Double(minY + maxY) / (2 * scale)
print("Portrait decoded frame \(visibleW)x\(visibleH), centerY=\(centerY), dock=\(w)x\(h)")
guard visibleH > h * 0.92, abs(centerY - (y + h / 2)) < 5,
      abs(visibleW / visibleH - 9.0 / 16.0) < 0.04 else {
    fatalError("Portrait video must fill the dock height at its source aspect ratio and remain vertically centred")
}
