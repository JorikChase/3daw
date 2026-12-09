// sheet <out.png> <cols> <scale> <img>... : tiles images (labelled) into one PNG for review.
import AppKit
let a = CommandLine.arguments
let out = a[1], cols = Int(a[2])!, sc = CGFloat(Double(a[3])!)
let imgs = a[4...].map { (NSImage(contentsOfFile: $0)!, ($0 as NSString).lastPathComponent) }
let cw = imgs[0].0.representations[0].pixelsWide, ch = imgs[0].0.representations[0].pixelsHigh
let tw = CGFloat(cw) * sc, th = CGFloat(ch) * sc + 16
let rows = (imgs.count + cols - 1) / cols
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(tw) * cols, pixelsHigh: Int(th) * rows, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSColor.darkGray.setFill(); NSRect(x: 0, y: 0, width: Int(tw) * cols, height: Int(th) * rows).fill()
for (i, (im, name)) in imgs.enumerated() {
    let x = CGFloat(i % cols) * tw, y = CGFloat(rows - 1 - i / cols) * th
    im.draw(in: NSRect(x: x, y: y, width: tw, height: th - 16))
    (name as NSString).draw(at: NSPoint(x: x + 3, y: y + th - 15), withAttributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.white])
}
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
