// flats <capture dir> <out.csv> <w> <h> <radius>   (shape in points, centred in the 400×240 capture)
//
// For every flat-colour capture (flat_r_g_b.png): the median output colour per depth bin
// (signed distance to the edge in points: negative = inside, positive = outside / shadow) and per
// side of the shape (normal pointing up / down / left / right). Feeds the colour-response, rim-light
// and shadow fits (R22 §Fit). CSV: in_r,in_g,in_b,side,depth,n,out_r,out_g,out_b
import Foundation

let a = CommandLine.arguments
let dir = a[1], outPath = a[2]
let sw = Float(a[3])!, sh = Float(a[4])!, rad = Float(a[5])!
let cx: Float = 200, cy: Float = 120

func sdf(_ px: Float, _ py: Float) -> (Float, Float, Float) {
    let bx = sw / 2 - rad, by = sh / 2 - rad
    let qx = abs(px - cx) - bx, qy = abs(py - cy) - by
    let ox = max(qx, 0), oy = max(qy, 0)
    let o = (ox * ox + oy * oy).squareRoot()
    let d = o + min(max(qx, qy), 0) - rad
    var nx: Float, ny: Float
    if o > 0 { nx = ox / o; ny = oy / o } else if qx > qy { nx = 1; ny = 0 } else { nx = 0; ny = 1 }
    nx *= (px - cx) < 0 ? -1 : 1; ny *= (py - cy) < 0 ? -1 : 1
    return (d, nx, ny)
}
let sides = ["up", "down", "left", "right"]
func side(_ nx: Float, _ ny: Float) -> Int { abs(ny) >= abs(nx) ? (ny < 0 ? 0 : 1) : (nx < 0 ? 2 : 3) }

let bin: Float = a.count > 6 ? Float(a[6])! : 0.5
let files = try! FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.hasPrefix("flat_") }.sorted()
var csv = "in_r,in_g,in_b,side,depth,n,out_r,out_g,out_b\n"
for fn in files {
    let parts = fn.dropFirst(5).dropLast(4).split(separator: "_").map { Float($0)! }
    guard let im = Img(path: "\(dir)/\(fn)") else { continue }
    // bins: depth from −30 (deep inside) … +20 (outside) pt
    let lo: Float = -30, hi: Float = 20
    let nb = Int((hi - lo) / bin)
    var acc = [[[Float]]](repeating: [[Float]](repeating: [], count: nb * 3), count: 4)
    for y in 0..<im.h { for x in 0..<im.w {
        let px = (Float(x) + 0.5) / 2, py = (Float(y) + 0.5) / 2
        let (d, nx, ny) = sdf(px, py)
        if d < lo || d >= hi { continue }
        let k = Int((d - lo) / bin), s = side(nx, ny)
        for c in 0..<3 { acc[s][k * 3 + c].append(im.at(x, y, c)) }
    } }
    for s in 0..<4 { for k in 0..<nb {
        let v = acc[s][k * 3]
        if v.count < 8 { continue }
        func med(_ c: Int) -> Float { let l = acc[s][k * 3 + c].sorted(); return l[l.count / 2] }
        csv += String(format: "%.3f,%.3f,%.3f,%@,%.2f,%d,%.4f,%.4f,%.4f\n", parts[0], parts[1], parts[2], sides[s], lo + (Float(k) + 0.5) * bin, v.count, med(0), med(1), med(2))
    } }
}
try! csv.write(toFile: outPath, atomically: true, encoding: .utf8)
print("flats: \(files.count) captures → \(outPath)")
