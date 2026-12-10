// crop <in> <out> x y w h scale : nearest-neighbour enlarged crop (pixels).
import Foundation
let a = CommandLine.arguments
let im = Img(path: a[1])!
let x0 = Int(a[3])!, y0 = Int(a[4])!, cw = Int(a[5])!, ch = Int(a[6])!, k = Int(a[7])!
var o = Img(w: cw * k, h: ch * k)
for y in 0..<(ch * k) { for x in 0..<(cw * k) { for c in 0..<3 { o.set(x, y, c, im.at(x0 + x / k, y0 + y / k, c)) } } }
o.write(a[2])
