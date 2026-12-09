// Shared image helpers for the R22 analysis tools: PNG ⇄ float RGB (sRGB-encoded, 0…1).
import AppKit

struct Img {
    var w: Int, h: Int
    var px: [Float]   // RGB interleaved, sRGB-encoded 0…1

    init(w: Int, h: Int) { self.w = w; self.h = h; px = [Float](repeating: 0, count: w * h * 3) }

    init?(path: String) {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let src = CGImageSourceCreateWithData(data as CFData, nil),
              let im = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        w = im.width; h = im.height
        var raw = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &raw, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.draw(im, in: CGRect(x: 0, y: 0, width: w, height: h))
        px = [Float](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) { for k in 0..<3 { px[i * 3 + k] = Float(raw[i * 4 + k]) / 255 } }
    }

    @inline(__always) func at(_ x: Int, _ y: Int, _ c: Int) -> Float { px[(y * w + x) * 3 + c] }
    @inline(__always) mutating func set(_ x: Int, _ y: Int, _ c: Int, _ v: Float) { px[(y * w + x) * 3 + c] = v }

    func write(_ path: String) {
        var raw = [UInt8](repeating: 255, count: w * h * 4)
        for i in 0..<(w * h) { for k in 0..<3 { raw[i * 4 + k] = UInt8(max(0, min(255, (px[i * 3 + k] * 255).rounded()))) } }
        let prov = CGDataProvider(data: Data(raw) as CFData)!
        let im = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                         bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        try! NSBitmapImageRep(cgImage: im).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    }
}

/// Standard deviation of channel `c` over a rectangle (pixels).
func stddev(_ im: Img, _ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, _ c: Int = 1) -> Float {
    var s: Double = 0, s2: Double = 0, n: Double = 0
    for y in y0..<y1 { for x in x0..<x1 { let v = Double(im.at(x, y, c)); s += v; s2 += v * v; n += 1 } }
    let m = s / n
    return Float((s2 / n - m * m).squareRoot())
}

/// Sharpness of the glass interior over a busy backdrop: std of the central 80×40 pt of the 2x
/// capture (inside the glass). Real glass ≈ 0.15+ over lines10; the frosted fallback < 0.03.
func interiorSharpness(_ im: Img) -> Float {
    // central 80×40 pt (inside every R22 subject, the 140 pt circle included)
    stddev(im, im.w / 2 - 80, im.h / 2 - 40, im.w / 2 + 80, im.h / 2 + 40)
}
