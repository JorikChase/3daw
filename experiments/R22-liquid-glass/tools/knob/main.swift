// knob <frames dir> <reference backdrop png> <track y pt> <out.csv> [band pt]
//
// Per frame of an interaction sequence: the knob's bounding box (points) from pixels that differ
// from the knob-free backdrop by more than a threshold (the soft shadow stays under it), measured
// outside the track rows; plus the mean brightness inside the box (white knob ≈ 1, clear glass less)
// as the knob's "whiteness". CSV: ms, x0, x1, y0, y1, w, h, cx, whiteness.
import Foundation

let a = CommandLine.arguments
let dir = a[1]
let ref = Img(path: a[2])!
let trackY = Float(a[3])!
let outPath = a[4]
let band: Float = a.count > 5 ? Float(a[5])! : 30
let thr: Float = 0.18
let files = try! FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.hasPrefix("f") && $0.hasSuffix(".png") }.sorted()
var csv = "ms,x0,x1,y0,y1,w,h,cx,whiteness\n"
let ty = Int(trackY * 2)
for fn in files {
    guard let im = Img(path: "\(dir)/\(fn)") else { continue }
    let ms = Int(fn.dropFirst().dropLast(4))!
    var x0 = Int.max, x1 = -1, y0 = Int.max, y1 = -1
    let yA = max(0, ty - Int(band * 2)), yB = min(im.h - 1, ty + Int(band * 2))
    for y in yA...yB {
        if abs(y - ty) < 14 { continue } // the track and its fill (±7 pt)
        for x in 0..<im.w {
            var d: Float = 0
            for c in 0..<3 { d = max(d, abs(im.at(x, y, c) - ref.at(x, y, c))) }
            if d > thr { x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y) }
        }
    }
    if x1 < 0 { continue }
    // whiteness: mean of min(r,g,b) over the box, off the track rows
    var s: Float = 0, n: Float = 0
    for y in y0...y1 where abs(y - ty) >= 14 { for x in x0...x1 { s += min(im.at(x, y, 0), im.at(x, y, 1), im.at(x, y, 2)); n += 1 } }
    let f = { (v: Int) in Float(v) / 2 }
    csv += String(format: "%d,%.1f,%.1f,%.1f,%.1f,%.1f,%.1f,%.1f,%.3f\n", ms, f(x0), f(x1 + 1), f(y0), f(y1 + 1), f(x1 + 1 - x0), f(y1 + 1 - y0), (f(x0) + f(x1 + 1)) / 2, n > 0 ? s / n : 0)
}
try! csv.write(toFile: outPath, atomically: true, encoding: .utf8)
print("knob: \(files.count) frames → \(outPath)")
