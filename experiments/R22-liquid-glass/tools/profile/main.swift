// profile <field dir> <out prefix> <w> <h> <radius> [cx cy]   (shape in points, centred by default)
//
// Bins a recovered field (tools/field) by signed distance to the shape edge (points; negative
// inside): per bin the median normal displacement d_n (positive = sampled from further out),
// tangential d_t, per channel, and the blur σ. Writes <prefix>.csv and <prefix>.png (plot).
import AppKit

let a = CommandLine.arguments
let fdir = a[1], prefix = a[2]
let sw = Float(a[3])!, sh = Float(a[4])!, rad = Float(a[5])!
let data = try! Data(contentsOf: URL(fileURLWithPath: "\(fdir)/field.bin"))
let f: [Float] = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
let W = Int(f[0]), H = Int(f[1])
let cx = a.count > 7 ? Float(a[6])! : Float(W) / 4, cy = a.count > 7 ? Float(a[7])! : Float(H) / 4
let rec = 14 // floats per pixel in field.bin: valid, dx[3], dy[3], σ, gain[3], offset[3]

/// Rounded box SDF (circular corners) and its gradient.
func sdf(_ px: Float, _ py: Float) -> (Float, Float, Float) {
    let bx = sw / 2 - rad, by = sh / 2 - rad
    let qx = abs(px - cx) - bx, qy = abs(py - cy) - by
    let ox = max(qx, 0), oy = max(qy, 0)
    let outside = (ox * ox + oy * oy).squareRoot()
    let d = outside + min(max(qx, qy), 0) - rad
    var nx: Float, ny: Float
    if outside > 0 { nx = ox / outside; ny = oy / outside } else if qx > qy { nx = 1; ny = 0 } else { nx = 0; ny = 1 }
    nx *= (px - cx) < 0 ? -1 : 1; ny *= (py - cy) < 0 ? -1 : 1
    return (d, nx, ny)
}

let bin: Float = 0.25
let nb = Int(ceil((min(sw, sh) / 2 + 4) / bin))
var dn = [[[Float]]](repeating: [[Float]](repeating: [], count: nb), count: 3)
var dt = [[[Float]]](repeating: [[Float]](repeating: [], count: nb), count: 3)
var sg = [[Float]](repeating: [], count: nb)
for y in 0..<H { for x in 0..<W {
    let o = 2 + (y * W + x) * rec
    if f[o] < 0.5 { continue }
    let px = (Float(x) + 0.5) / 2, py = (Float(y) + 0.5) / 2
    let (d, nx, ny) = sdf(px, py)
    if d > 0 { continue }
    let k = Int(-d / bin)
    if k >= nb { continue }
    for c in 0..<3 {
        let dx = f[o + 1 + c], dy = f[o + 4 + c]
        dn[c][k].append(dx * nx + dy * ny)
        dt[c][k].append(-dx * ny + dy * nx)
    }
    sg[k].append(f[o + 7])
} }
func median(_ v: [Float]) -> Float { v.isEmpty ? .nan : v.sorted()[v.count / 2] }

var csv = "depth_pt,n,dn_r,dn_g,dn_b,dt_g,sigma\n"
var rows: [(Float, Float, Float, Float, Float)] = []
for k in 0..<nb where !dn[1][k].isEmpty {
    let depth = (Float(k) + 0.5) * bin
    let r = median(dn[0][k]), g = median(dn[1][k]), b = median(dn[2][k])
    csv += String(format: "%.3f,%d,%.3f,%.3f,%.3f,%.3f,%.3f\n", depth, dn[1][k].count, r, g, b, median(dt[1][k]), median(sg[k]))
    rows.append((depth, r, g, b, median(sg[k])))
}
try! csv.write(toFile: "\(prefix).csv", atomically: true, encoding: .utf8)

// plot: x = depth 0…30 pt, y = d_n −10…40 pt (r, g, b), σ dashed grey
let pw: CGFloat = 900, ph: CGFloat = 500
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(pw), pixelsHigh: Int(ph), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSColor.white.setFill(); NSRect(x: 0, y: 0, width: pw, height: ph).fill()
let xmax: Float = 30, ymin: Float = -40, ymax: Float = 10
func P(_ x: Float, _ y: Float) -> NSPoint { NSPoint(x: 50 + CGFloat(x / xmax) * (pw - 70), y: 40 + CGFloat((y - ymin) / (ymax - ymin)) * (ph - 60)) }
NSColor(white: 0.85, alpha: 1).setStroke()
for gx in stride(from: 0, through: 30, by: 5) { let p = NSBezierPath(); p.move(to: P(Float(gx), ymin)); p.line(to: P(Float(gx), ymax)); p.stroke()
    ("\(gx)" as NSString).draw(at: NSPoint(x: P(Float(gx), ymin).x - 5, y: 20), withAttributes: [:]) }
for gy in stride(from: -40, through: 10, by: 10) { let p = NSBezierPath(); p.move(to: P(0, Float(gy))); p.line(to: P(xmax, Float(gy))); p.stroke()
    ("\(gy)" as NSString).draw(at: NSPoint(x: 15, y: P(0, Float(gy)).y - 7), withAttributes: [:]) }
("depth inside the edge (pt) →   d_n: displacement toward the outside (pt)   σ: blur (pt, dashed)" as NSString).draw(at: NSPoint(x: 60, y: ph - 18), withAttributes: [:])
for (ci, col) in [NSColor.red, NSColor(red: 0, green: 0.6, blue: 0, alpha: 1), NSColor.blue].enumerated() {
    let p = NSBezierPath(); var first = true
    for r in rows where r.0 <= xmax { let v = ci == 0 ? r.1 : ci == 1 ? r.2 : r.3; if v.isNaN { continue }
        let q = P(r.0, max(ymin, min(ymax, v))); if first { p.move(to: q); first = false } else { p.line(to: q) } }
    col.setStroke(); p.lineWidth = 1.5; p.stroke()
}
let ps = NSBezierPath(); var first = true
for r in rows where r.0 <= xmax { let q = P(r.0, r.4); if first { ps.move(to: q); first = false } else { ps.line(to: q) } }
NSColor.gray.setStroke(); ps.setLineDash([4, 3], count: 2, phase: 0); ps.stroke()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(prefix).png"))
print("profile → \(prefix).csv/.png (\(rows.count) bins)")
