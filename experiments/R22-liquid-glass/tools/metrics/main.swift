// metrics <apple.png> <ours.png> <w> <h> <radius> [heatmap.png]   (shape in points, centred)
//
// Per-pixel error of a render against Apple's capture inside the glass (shape + 2 pt): CIEDE2000
// ΔE (mean, p95, max) in CIELAB from sRGB (D65), and SSIM on luminance (11×11 Gaussian window,
// σ 1.5, the standard constants) averaged over the same region. Optional heatmap: ΔE 0…10 → black…red…yellow.
// Prints one line: mean_dE p95_dE max_dE ssim n
import Foundation

let a = CommandLine.arguments
let A = Img(path: a[1])!, B = Img(path: a[2])!
let sw = Float(a[3])!, sh = Float(a[4])!, rad = Float(a[5])!
let W = A.w, H = A.h
let cx = Float(W) / 4, cy = Float(H) / 4

func sdf(_ px: Float, _ py: Float) -> Float {
    let qx = abs(px - cx) - (sw / 2 - rad), qy = abs(py - cy) - (sh / 2 - rad)
    let ox = max(qx, 0), oy = max(qy, 0)
    return (ox * ox + oy * oy).squareRoot() + min(max(qx, qy), 0) - rad
}

// ---- colour
func lin(_ c: Float) -> Double { let v = Double(c); return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
func lab(_ im: Img, _ x: Int, _ y: Int) -> (Double, Double, Double) {
    let r = lin(im.at(x, y, 0)), g = lin(im.at(x, y, 1)), b = lin(im.at(x, y, 2))
    let X = (0.4124564 * r + 0.3575761 * g + 0.1804375 * b) / 0.95047
    let Y = 0.2126729 * r + 0.7151522 * g + 0.0721750 * b
    let Z = (0.0193339 * r + 0.1191920 * g + 0.9503041 * b) / 1.08883
    func f(_ t: Double) -> Double { t > 216.0 / 24389 ? cbrt(t) : (24389.0 / 27 * t + 16) / 116 }
    return (116 * f(Y) - 16, 500 * (f(X) - f(Y)), 200 * (f(Y) - f(Z)))
}
/// CIEDE2000 (Sharma, Wu, Dalal 2005).
func de2000(_ l1: (Double, Double, Double), _ l2: (Double, Double, Double)) -> Double {
    let (L1, a1, b1) = l1, (L2, a2, b2) = l2
    let C1 = (a1 * a1 + b1 * b1).squareRoot(), C2 = (a2 * a2 + b2 * b2).squareRoot()
    let Cb = (C1 + C2) / 2
    let G = 0.5 * (1 - (pow(Cb, 7) / (pow(Cb, 7) + pow(25, 7))).squareRoot())
    let a1p = (1 + G) * a1, a2p = (1 + G) * a2
    let C1p = (a1p * a1p + b1 * b1).squareRoot(), C2p = (a2p * a2p + b2 * b2).squareRoot()
    func hp(_ b: Double, _ ap: Double) -> Double { if b == 0 && ap == 0 { return 0 }; let h = atan2(b, ap) * 180 / .pi; return h < 0 ? h + 360 : h }
    let h1 = hp(b1, a1p), h2 = hp(b2, a2p)
    let dL = L2 - L1, dC = C2p - C1p
    var dh = 0.0
    if C1p * C2p != 0 { dh = h2 - h1; if dh > 180 { dh -= 360 } else if dh < -180 { dh += 360 } }
    let dH = 2 * (C1p * C2p).squareRoot() * sin(dh / 2 * .pi / 180)
    let Lb = (L1 + L2) / 2, Cbp = (C1p + C2p) / 2
    var hb = h1 + h2
    if C1p * C2p != 0 { hb = abs(h1 - h2) > 180 ? (h1 + h2 + (h1 + h2 < 360 ? 360 : -360)) / 2 : (h1 + h2) / 2 }
    let T = 1 - 0.17 * cos((hb - 30) * .pi / 180) + 0.24 * cos(2 * hb * .pi / 180) + 0.32 * cos((3 * hb + 6) * .pi / 180) - 0.20 * cos((4 * hb - 63) * .pi / 180)
    let dTheta = 30 * exp(-pow((hb - 275) / 25, 2))
    let Rc = 2 * (pow(Cbp, 7) / (pow(Cbp, 7) + pow(25, 7))).squareRoot()
    let Sl = 1 + 0.015 * pow(Lb - 50, 2) / (20 + pow(Lb - 50, 2)).squareRoot()
    let Sc = 1 + 0.045 * Cbp, Sh = 1 + 0.015 * Cbp * T
    let Rt = -sin(2 * dTheta * .pi / 180) * Rc
    return (pow(dL / Sl, 2) + pow(dC / Sc, 2) + pow(dH / Sh, 2) + Rt * (dC / Sc) * (dH / Sh)).squareRoot()
}

// ---- SSIM on luma
func luma(_ im: Img) -> [Double] {
    var o = [Double](repeating: 0, count: W * H)
    for i in 0..<(W * H) {
        let r = Double(im.px[i * 3]), g = Double(im.px[i * 3 + 1]), b = Double(im.px[i * 3 + 2])
        o[i] = 0.2126 * r + 0.7152 * g + 0.0722 * b
    }
    return o
}
let ya = luma(A), yb = luma(B)
var kern: [Double] = (-5...5).map { exp(-Double($0 * $0) / (2 * 1.5 * 1.5)) }
let ks = kern.reduce(0, +); kern = kern.map { $0 / ks }
func blur(_ v: [Double]) -> [Double] {
    var t = [Double](repeating: 0, count: W * H), o = t
    for y in 0..<H { for x in 0..<W { var s = 0.0; for k in -5...5 { s += kern[k + 5] * v[y * W + min(max(x + k, 0), W - 1)] }; t[y * W + x] = s } }
    for y in 0..<H { for x in 0..<W { var s = 0.0; for k in -5...5 { s += kern[k + 5] * t[min(max(y + k, 0), H - 1) * W + x] }; o[y * W + x] = s } }
    return o
}
let ma = blur(ya), mb = blur(yb)
let saa = blur(ya.map { $0 * $0 }), sbb = blur(yb.map { $0 * $0 }), sab = blur(zip(ya, yb).map { $0 * $1 })
let C1: Double = 0.0001, C2: Double = 0.0009

var des: [Double] = []
var ssim = 0.0
var heat = Img(w: W, h: H)
for y in 0..<H { for x in 0..<W {
    let i = y * W + x
    for c in 0..<3 { heat.px[i * 3 + c] = A.px[i * 3 + c] * 0.25 }
    if sdf((Float(x) + 0.5) / 2, (Float(y) + 0.5) / 2) > 2 { continue }
    let e = de2000(lab(A, x, y), lab(B, x, y))
    des.append(e)
    let va = saa[i] - ma[i] * ma[i], vb = sbb[i] - mb[i] * mb[i], cov = sab[i] - ma[i] * mb[i]
    ssim += ((2 * ma[i] * mb[i] + C1) * (2 * cov + C2)) / ((ma[i] * ma[i] + mb[i] * mb[i] + C1) * (va + vb + C2))
    let t = Float(min(e / 10, 1))
    heat.px[i * 3] = min(1, t * 2); heat.px[i * 3 + 1] = max(0, t * 2 - 1); heat.px[i * 3 + 2] = 0
} }
des.sort()
let mean = des.reduce(0, +) / Double(des.count)
print(String(format: "%.2f %.2f %.2f %.4f %d", mean, des[des.count * 95 / 100], des.last!, ssim / Double(des.count), des.count))
if a.count > 6 { heat.write(a[6]) }
