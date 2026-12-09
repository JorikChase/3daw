// lsf <lines10 capture> <x0 pt> <x1 pt> <y pt>: blur σ from the 1-pt grid lines along a row inside
// the glass plateau: the dip of each line relative to the glass's own black/white response.
import Foundation
let a = CommandLine.arguments
let im = Img(path: a[1])!
let x0 = Int(Float(a[2])! * 2), x1 = Int(Float(a[3])! * 2), y = Int(Float(a[4])! * 2)
let lo: Float = Float(a.count > 5 ? a[5] : "0.0745")!, hi: Float = 1.0
// erfinv by bisection
func erfinv(_ v: Float) -> Float { var l: Float = 0, h: Float = 4; for _ in 0..<60 { let m = (l + h) / 2; if erf(m) < v { l = m } else { h = m } }; return (l + h) / 2 }
var dips: [Float] = []
var x = x0
while x < x1 {
    // local minimum of the green channel over a 20 px window (one grid cell)
    var m: Float = 1, mi = x
    for k in x..<min(x + 20, x1) where im.at(k, y, 1) < m { m = im.at(k, y, 1); mi = k }
    if mi > x && mi < min(x + 20, x1) - 1 { dips.append(m) }
    x += 20
}
let mean = dips.reduce(0, +) / Float(dips.count)
let D = min(max((hi - mean) / (hi - lo), 1e-4), 0.9999)
let sigma = 0.5 / (2.0.squareRoot() * Double(erfinv(D)))
print(String(format: "lines: %d  mean dip %.3f  depth %.3f  σ ≈ %.2f pt", dips.count, mean, D, sigma))
