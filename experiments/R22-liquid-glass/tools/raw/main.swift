// raw <in.png> <out.rgba>  |  raw --png <in.rgba> <w> <h> <out.png>
// PNG ⇄ raw RGBA8 (the Zig renderer tools/r22 reads/writes raw frames).
import Foundation
let a = CommandLine.arguments
if a[1] == "--png" {
    let d = try! Data(contentsOf: URL(fileURLWithPath: a[2]))
    let w = Int(a[3])!, h = Int(a[4])!
    var im = Img(w: w, h: h)
    d.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
        for i in 0..<(w * h) { for c in 0..<3 { im.px[i * 3 + c] = Float(b[i * 4 + c]) / 255 } }
    }
    im.write(a[5])
} else {
    let im = Img(path: a[1])!
    var d = Data(count: im.w * im.h * 4)
    d.withUnsafeMutableBytes { (b: UnsafeMutableRawBufferPointer) in
        for i in 0..<(im.w * im.h) { for c in 0..<3 { b[i * 4 + c] = UInt8((im.px[i * 3 + c] * 255).rounded()) }; b[i * 4 + 3] = 255 }
    }
    try! d.write(to: URL(fileURLWithPath: a[2]))
    print("\(im.w) \(im.h)")
}
