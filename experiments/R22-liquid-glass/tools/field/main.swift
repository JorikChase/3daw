// field <capture dir> <out dir>
//
// Recovers, for every pixel of a measurement set (gt --measure), where the glass sampled its
// backdrop from, per colour channel (phase-shift profilometry, see R22 §Method):
//   backdrop channel c = 0.5 + 0.5·sin(2π·pos/P) and 0.5 + 0.5·cos(…) (others 0.5), so with the
//   glass's per-pixel response out = b + g·in (b, g from the flat captures) the phase
//   atan2(sin − b₀, cos − b₀) is 2π·pos/P regardless of gain and blur; the ramp capture unwraps it.
//   The amplitude loss at two periods gives the local Gaussian blur σ.
// Writes: field.bin (per pixel: valid, dx[3], dy[3] (points), sigma (points), gain[3], offs[3]),
// and false-colour previews dx_<c>.png / dy_<c>.png / sigma.png.
import Foundation

let a = CommandLine.arguments
let dir = a[1], out = a[2]
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
func load(_ spec: String) -> Img { Img(path: "\(dir)/\(spec).png")! }

let grey = load("flat_0.5_0.5_0.5")
let W = grey.w, H = grey.h
let ppt: Float = 2  // pixels per point (2x captures)
let chans = ["r", "g", "b"]

// per-channel response at each pixel: varying channel c from 0 to 1 with the others at 0.5
var gain = [[Float]](repeating: [Float](repeating: 0, count: W * H), count: 3)
var off0 = [[Float]](repeating: [Float](repeating: 0, count: W * H), count: 3)
for c in 0..<3 {
    func spec(_ v: String) -> String { var p = ["0.5", "0.5", "0.5"]; p[c] = v; return "flat_\(p[0])_\(p[1])_\(p[2])" }
    let lo = load(spec("0.0")), hi = load(spec("1.0"))
    for i in 0..<(W * H) { off0[c][i] = lo.px[i * 3 + c]; gain[c][i] = hi.px[i * 3 + c] - lo.px[i * 3 + c] }
}

struct Px { var valid = false; var dx: [Float] = [0, 0, 0]; var dy: [Float] = [0, 0, 0]; var sigma: Float = 0 }
var res = [Px](repeating: Px(), count: W * H)
// wrapped positions (points, within one period) per axis/channel, unwrapped afterwards
var wrapped48 = [[Float]](repeating: [Float](repeating: .nan, count: W * H), count: 6)
var wrapped24 = [[Float]](repeating: [Float](repeating: .nan, count: W * H), count: 6)

for (axi, ax) in ["x", "y"].enumerated() {
    for c in 0..<3 {
        let ch = chans[c]
        let s24 = load("phase_\(ax)_\(ch)_sin_24"), k24 = load("phase_\(ax)_\(ch)_cos_24")
        let s48 = load("phase_\(ax)_\(ch)_sin_48"), k48 = load("phase_\(ax)_\(ch)_cos_48")
        let ramp = load("ramp_\(ax)_\(ch)")
        let extent: Float = ax == "x" ? Float(W) / ppt : Float(H) / ppt
        for y in 0..<H { for x in 0..<W {
            let i = y * W + x
            let g = gain[c][i]
            if g < 0.05 { continue } // no usable response (opaque / saturated)
            let mid = grey.px[i * 3 + c]
            func phase(_ s: Img, _ k: Img) -> (Float, Float) {
                let ss = s.px[i * 3 + c] - mid, kk = k.px[i * 3 + c] - mid
                return (atan2(ss, kk), (ss * ss + kk * kk).squareRoot() / (0.5 * g))
            }
            let (p24, a24) = phase(s24, k24)
            let (p48, a48) = phase(s48, k48)
            let coarse = (ramp.px[i * 3 + c] - off0[c][i]) / g * extent   // points, ±~1 pt
            // unwrap: P=48 from the ramp, then P=24 from P=48
            func unwrap(_ ph: Float, _ per: Float, near: Float) -> Float {
                let base = ph / (2 * .pi) * per
                let n = ((near - base) / per).rounded()
                return base + n * per
            }
            _ = coarse
            wrapped48[axi * 3 + c][i] = p48 / (2 * .pi) * 48
            if a24 > 0.12 { wrapped24[axi * 3 + c][i] = p24 / (2 * .pi) * 24 }
            res[i].valid = true
            // blur: ratio_P = exp(-2π²σ²/P²) (both periods; prefer the longer when the short one is gone)
            if axi == 0 && c == 1 {
                let r = min(max(a24 > 0.12 ? a24 : a48, 1e-3), 1)
                let per: Float = a24 > 0.12 ? 24 : 48
                res[i].sigma = (max(-log(r), 0) * per * per / (2 * .pi * .pi)).squareRoot()
            }
        } }
    }
}

// Unwrap by continuity: along each row (x) / column (y), start where the glass is thinnest in
// displacement (outside the shape, or its centre line, |d| < 24 pt) and walk outward choosing the
// period nearest to the neighbour's position. Each channel separately.
func near(_ w: Float, _ per: Float, _ target: Float) -> Float { w + ((target - w) / per).rounded() * per }
for axi in 0..<2 { for c in 0..<3 {
    let k = axi * 3 + c
    let lines = axi == 0 ? H : W, len = axi == 0 ? W : H
    for l in 0..<lines {
        func idx(_ t: Int) -> Int { axi == 0 ? l * W + t : t * W + l }
        let mid = len / 2
        for dir in [1, -1] {
            var prev = (Float(mid) + 0.5) / ppt
            var t = mid
            while t >= 0 && t < len {
                let i = idx(t)
                let here = (Float(t) + 0.5) / ppt
                let w48 = wrapped48[k][i]
                if w48.isNaN { prev = here; t += dir; continue }
                var pos = near(w48, 48, t == mid ? here : prev)
                let w24 = wrapped24[k][i]
                if !w24.isNaN { pos = near(w24, 24, pos) }
                if axi == 0 { res[i].dx[c] = pos - here } else { res[i].dy[c] = pos - here }
                prev = pos
                t += dir
            }
        }
    }
} }

// binary dump: header W H, then per pixel 11 floats + gain/offs 6
var bin = Data()
func put(_ v: Float) { var x = v; bin.append(Data(bytes: &x, count: 4)) }
put(Float(W)); put(Float(H))
for i in 0..<(W * H) {
    let p = res[i]
    put(p.valid ? 1 : 0); for v in p.dx { put(v) }; for v in p.dy { put(v) }; put(p.sigma)
    for c in 0..<3 { put(gain[c][i]) }; for c in 0..<3 { put(off0[c][i]) }
}
try! bin.write(to: URL(fileURLWithPath: "\(out)/field.bin"))

// previews: displacement −20…+20 pt → blue…white…red; sigma 0…8 pt → grey
func preview(_ name: String, _ f: (Px) -> Float, range: Float) {
    var im = Img(w: W, h: H)
    for i in 0..<(W * H) {
        let p = res[i]
        if !p.valid { im.px[i * 3] = 0.2; im.px[i * 3 + 1] = 0.2; im.px[i * 3 + 2] = 0.2; continue }
        let t = max(-1, min(1, f(p) / range))
        im.px[i * 3] = t > 0 ? 1 : 1 + t; im.px[i * 3 + 1] = 1 - abs(t); im.px[i * 3 + 2] = t < 0 ? 1 : 1 - t
    }
    im.write("\(out)/\(name).png")
}
for c in 0..<3 { preview("dx_\(chans[c])", { $0.dx[c] }, range: 20); preview("dy_\(chans[c])", { $0.dy[c] }, range: 20) }
preview("disp_rb_x", { $0.dx[0] - $0.dx[2] }, range: 2)
preview("sigma", { $0.sigma }, range: 6)
print("field: \(W)x\(H) → \(out)")
