// sharp <png>... : interior sharpness per capture (real glass vs frosted fallback).
import Foundation
for p in CommandLine.arguments.dropFirst() {
    guard let im = Img(path: p) else { print("?\t\(p)"); continue }
    print(String(format: "%.3f\t%@", interiorSharpness(im), (p as NSString).lastPathComponent))
}
