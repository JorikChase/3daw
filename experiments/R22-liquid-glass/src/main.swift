// R22 ground truth: renders Apple's real Liquid Glass (macOS 26) over calibrated backgrounds and
// reads the window back with CGWindowListCreateImage on this process's own window (no Screen
// Recording permission needed; the window server composites the glass, so this is what users see).
// The window sits off-screen, so nothing flashes on the display.
//
//   gt <outdir> [filter]        one PNG per scene: <bg>__<subject>@<1x|2x>.png + scenes.tsv
//   gt <outdir> --drag          frame sequences of the slider / toggle interactions
//
// Clean-room: only public API is used to draw and capture; nothing is disassembled (D2, D25).
import AppKit
import SwiftUI

typealias CGWLCI = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
let cgwlci: CGWLCI = {
    let h = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW)
    return unsafeBitCast(dlsym(h, "CGWindowListCreateImage")!, to: CGWLCI.self)
}()

let W: CGFloat = 400, H: CGFloat = 240

// ------------------------------------------------------------------ backgrounds (points, y up)

enum Bg: String, CaseIterable {
    case white, black, grey, checker10, checker40, lines10, dots10, ramp, hues, text, edge, photo
}

/// Measurement backdrops at full 2x pixel resolution, exact sRGB values (see measure.swift):
///   flat:r:g:b                 a solid colour (0…1 per channel)
///   phase:<x|y>:<r|g|b>:<sin|cos>:<period pt>   one channel = 0.5 + 0.5·sin/cos(2π·pos/period), others 0.5
///   ramp:<x|y>:<r|g|b>         one channel = pos / extent, others 0.5
func measureImage(_ spec: String) -> CGImage {
    let pw = Int(W * 2), ph = Int(H * 2)
    var px = [UInt8](repeating: 255, count: pw * ph * 4)
    let f = spec.split(separator: ":").map(String.init)
    for y in 0..<ph { for x in 0..<pw {
        var c: [Double] = [0.5, 0.5, 0.5]
        // pixel centre in points
        let xp = (Double(x) + 0.5) / 2, yp = (Double(y) + 0.5) / 2
        switch f[0] {
        case "flat": c = [Double(f[1])!, Double(f[2])!, Double(f[3])!]
        case "phase":
            let pos = f[1] == "x" ? xp : yp, per = Double(f[4])!
            let v = 0.5 + 0.5 * (f[3] == "sin" ? sin(2 * .pi * pos / per) : cos(2 * .pi * pos / per))
            c[["r": 0, "g": 1, "b": 2][f[2]]!] = v
        case "ramp":
            let v = f[1] == "x" ? xp / Double(W) : yp / Double(H)
            c[["r": 0, "g": 1, "b": 2][f[2]]!] = v
        default: break
        }
        let o = (y * pw + x) * 4
        for k in 0..<3 { px[o + k] = UInt8(max(0, min(255, (c[k] * 255).rounded()))) }
    } }
    let prov = CGDataProvider(data: Data(px) as CFData)!
    return CGImage(width: pw, height: ph, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: pw * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: prov, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
}

final class BgView: NSView {
    var bg: Bg = .white
    var image: CGImage?
    override var isFlipped: Bool { true }
    override func draw(_ r: NSRect) {
        let ctx = NSGraphicsContext.current!.cgContext
        if let im = image {
            ctx.interpolationQuality = .none
            // flipped view: draw the image upright (row 0 at the top)
            ctx.saveGState(); ctx.translateBy(x: 0, y: H); ctx.scaleBy(x: 1, y: -1)
            ctx.draw(im, in: bounds); ctx.restoreGState()
            return
        }
        ctx.setShouldAntialias(false)
        func fill(_ c: NSColor, _ rect: CGRect) { ctx.setFillColor(c.cgColor); ctx.fill(rect) }
        switch bg {
        case .white: fill(.white, bounds)
        case .black: fill(.black, bounds)
        case .grey: fill(NSColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1), bounds)
        case .checker10, .checker40:
            let s: CGFloat = bg == .checker10 ? 10 : 40
            fill(.white, bounds)
            var y: CGFloat = 0
            while y < H { var x: CGFloat = 0
                while x < W { if (Int(x / s) + Int(y / s)) % 2 == 0 { fill(.black, CGRect(x: x, y: y, width: s, height: s)) }; x += s }
                y += s }
        case .lines10:
            // 1 pt black lines every 10 pt on white, a 2 pt red line every 50 pt (to count cells)
            fill(.white, bounds)
            var v: CGFloat = 0
            while v <= W { fill(Int(v) % 50 == 0 ? .red : .black, CGRect(x: v, y: 0, width: Int(v) % 50 == 0 ? 2 : 1, height: H)); v += 10 }
            v = 0
            while v <= H { fill(Int(v) % 50 == 0 ? .red : .black, CGRect(x: 0, y: v, width: W, height: Int(v) % 50 == 0 ? 2 : 1)); v += 10 }
        case .dots10:
            fill(.black, bounds)
            var y: CGFloat = 5
            while y < H { var x: CGFloat = 5
                while x < W { fill(.white, CGRect(x: x - 0.5, y: y - 0.5, width: 1, height: 1)); x += 10 }; y += 10 }
        case .ramp:
            // x: luminance 0→1 (sRGB grey), y bands: grey / red / green / blue ramps
            let bands: [(CGFloat, CGFloat, CGFloat)] = [(1, 1, 1), (1, 0, 0), (0, 1, 0), (0, 0, 1)]
            for (i, b) in bands.enumerated() {
                for x in 0..<Int(W) { let t = CGFloat(x) / (W - 1)
                    fill(NSColor(srgbRed: b.0 * t, green: b.1 * t, blue: b.2 * t, alpha: 1), CGRect(x: CGFloat(x), y: CGFloat(i) * H / 4, width: 1, height: H / 4)) } }
        case .hues:
            for x in 0..<Int(W) { fill(NSColor(hue: CGFloat(x) / W, saturation: 1, brightness: 1, alpha: 1), CGRect(x: CGFloat(x), y: 0, width: 1, height: H)) }
        case .text:
            fill(.white, bounds)
            ctx.setShouldAntialias(true)
            let s = String(repeating: "Liquid Glass refracts every line of this text. 0123456789 ", count: 3)
            let para = NSMutableParagraphStyle(); para.lineBreakMode = .byWordWrapping
            (s as NSString).draw(in: bounds.insetBy(dx: 4, dy: 2), withAttributes: [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.black, .paragraphStyle: para])
        case .edge:
            fill(.white, bounds); fill(.black, CGRect(x: 0, y: 0, width: W / 2, height: H))
        case .photo:
            // smooth colourful field (no photo files: reproducible)
            for y in stride(from: 0, to: Int(H), by: 2) { for x in stride(from: 0, to: Int(W), by: 2) {
                let fx = CGFloat(x) / W, fy = CGFloat(y) / H
                fill(NSColor(srgbRed: 0.5 + 0.5 * sin(6 * fx + 1), green: 0.5 + 0.5 * sin(5 * fy + 2 * fx), blue: 0.5 + 0.5 * cos(4 * fx * fy + 3), alpha: 1),
                     CGRect(x: CGFloat(x), y: CGFloat(y), width: 2, height: 2)) } }
        }
    }
}

// ------------------------------------------------------------------ subjects

enum Subject: String, CaseIterable {
    case none
    case capRegular, capClear, circleClear, rrect24Clear, capClearTinted   // NSGlassEffectView
    case suiCapsule, suiCircle, suiButton                                   // SwiftUI glassEffect
    case toggleOff, toggleOn, slider30, slider70                            // SwiftUI controls
    case nsSwitchOn, nsSlider50                                             // AppKit controls
}

struct ControlsView: View {
    let subject: Subject
    @State var on = false
    @State var v = 0.5
    var body: some View {
        ZStack {
            switch subject {
            case .suiCapsule: Color.clear.frame(width: 240, height: 120).glassEffect(.clear, in: Capsule())
            case .suiCircle: Color.clear.frame(width: 140, height: 140).glassEffect(.clear, in: Circle())
            case .suiButton: Button("Glass") {}.buttonStyle(.glass).controlSize(.extraLarge)
            case .toggleOff: Toggle("", isOn: .constant(false)).toggleStyle(.switch).labelsHidden().controlSize(.large)
            case .toggleOn: Toggle("", isOn: .constant(true)).toggleStyle(.switch).labelsHidden().controlSize(.large)
            case .slider30: Slider(value: .constant(0.3)).frame(width: 300).controlSize(.large)
            case .slider70: Slider(value: .constant(0.7)).frame(width: 300).controlSize(.large)
            default: EmptyView()
            }
        }.frame(width: W, height: H)
    }
}

struct LiveControls: View {
    let kind: Int
    @State var on = false
    @State var v = 0.3
    var body: some View {
        ZStack {
            if kind == 0 { Slider(value: $v).frame(width: 300).controlSize(.large) }
            else { Toggle("", isOn: $on).toggleStyle(.switch).labelsHidden().controlSize(.large) }
        }.frame(width: W, height: H)
    }
}

func makeSubject(_ s: Subject) -> NSView? {
    let full = NSRect(x: 0, y: 0, width: W, height: H)
    switch s {
    case .none: return nil
    case .capRegular, .capClear, .circleClear, .rrect24Clear, .capClearTinted:
        let r: NSRect, cr: CGFloat
        switch s {
        case .circleClear: r = NSRect(x: (W - 140) / 2, y: (H - 140) / 2, width: 140, height: 140); cr = 70
        case .rrect24Clear: r = NSRect(x: (W - 240) / 2, y: (H - 120) / 2, width: 240, height: 120); cr = 24
        default: r = NSRect(x: (W - 240) / 2, y: (H - 120) / 2, width: 240, height: 120); cr = 60
        }
        let g = NSGlassEffectView(frame: r)
        g.cornerRadius = cr
        g.style = s == .capRegular ? .regular : .clear
        if s == .capClearTinted { g.tintColor = NSColor.systemBlue.withAlphaComponent(0.5) }
        let holder = NSView(frame: full); holder.addSubview(g); return holder
    case .nsSwitchOn:
        let holder = NSView(frame: full)
        let sw = NSSwitch(); sw.state = .on; sw.controlSize = .large; sw.sizeToFit()
        sw.setFrameOrigin(NSPoint(x: (W - sw.frame.width) / 2, y: (H - sw.frame.height) / 2)); holder.addSubview(sw); return holder
    case .nsSlider50:
        let holder = NSView(frame: full)
        let sl = NSSlider(value: 50, minValue: 0, maxValue: 100, target: nil, action: nil); sl.controlSize = .large
        sl.frame = NSRect(x: 50, y: (H - 30) / 2, width: 300, height: 30); holder.addSubview(sl); return holder
    default:
        let h = NSHostingView(rootView: ControlsView(subject: s)); h.frame = full; return h
    }
}

// ------------------------------------------------------------------ capture

final class KeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

let env = ProcessInfo.processInfo.environment
let active = env["GT_ACTIVE"] != nil          // key window in the active app (controls show accent)
let onscreen = env["GT_ONSCREEN"] != nil
let app = NSApplication.shared
app.setActivationPolicy(active ? .regular : .accessory)
let win = KeyWindow(contentRect: NSRect(x: -6000, y: -6000, width: W, height: H), styleMask: [.borderless], backing: .buffered, defer: false)
win.colorSpace = .sRGB
win.isOpaque = true
let bgView = BgView(frame: NSRect(x: 0, y: 0, width: W, height: H))
win.contentView = bgView
if let ap = env["GT_APPEARANCE"] { win.appearance = NSAppearance(named: ap == "light" ? .aqua : .darkAqua) }
// On screen and unoccluded: the window server renders glass in full only for visible windows (an
// off-screen or covered window gets a frosted fallback). A floating level keeps it above other
// windows without activating this app (no focus is taken).
if onscreen { win.setFrameOrigin(NSPoint(x: 100, y: 100)); win.level = .statusBar; win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle] }
if env["GT_BEHIND"] != nil { win.level = NSWindow.Level(rawValue: -1); win.orderBack(nil) } else { win.orderFrontRegardless() }
if active { app.activate(ignoringOtherApps: true); win.makeKeyAndOrderFront(nil) }

func capture(_ path: String, nominal: Bool) -> Bool {
    // optionIncludingWindow = 8; boundsIgnoreFraming 1 | best 8 or nominal 16
    guard let img = cgwlci(.null, 8, UInt32(win.windowNumber), 1 | (nominal ? 16 : 8))?.takeRetainedValue() else { return false }
    let rep = NSBitmapImageRep(cgImage: img)
    try? rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    return true
}

func settle(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "captures"
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
let filter = CommandLine.arguments.count > 2 && !CommandLine.arguments[2].hasPrefix("--") ? CommandLine.arguments[2] : ""

// ------------------------------------------------------------------ interaction sequences

var tracked: NSView?

/// Posts a mouse event at `p` (window points, y up) into this app's queue (thread-safe).
func post(_ type: NSEvent.EventType, _ p: NSPoint) {
    let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)!
    NSApp.postEvent(e, atStart: false)
}

/// Captures frames from a background thread while `script` posts events: frames as
/// <out>/<name>/f<ms>.png (ms since the first event), 2x.
func sequence(_ name: String, duration: Double, script: [(Double, NSEvent.EventType, NSPoint)]) {
    let dir = "\(out)/\(name)"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let t0 = Date()
    let done = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        var next = 0
        while true {
            let t = Date().timeIntervalSince(t0)
            if t > duration { break }
            while next < script.count && script[next].0 <= t { post(script[next].1, script[next].2); next += 1 }
            let ms = Int(t * 1000)
            _ = capture(String(format: "%@/f%05d.png", dir, ms), nominal: false)
        }
        done.signal()
    }
    // dispatch the posted events (a control's own tracking loop takes over while it tracks)
    while done.wait(timeout: .now()) == .timedOut {
        if let e = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.002), inMode: .default, dequeue: true) {
            // A first click into a window of an inactive app only activates it; this harness stays
            // inactive (no focus stealing), so the press goes straight to the view under it.
            if env["GT_DEBUG"] != nil { FileHandle.standardError.write("event \(e.type.rawValue) at \(e.locationInWindow) hit \(String(describing: bgView.hitTest(bgView.convert(e.locationInWindow, from: nil))))\n".data(using: .utf8)!) }
            switch e.type {
            case .leftMouseDown:
                tracked = bgView.hitTest(bgView.convert(e.locationInWindow, from: nil))
                tracked?.mouseDown(with: e)
            case .leftMouseDragged: tracked?.mouseDragged(with: e)
            case .leftMouseUp: tracked?.mouseUp(with: e); tracked = nil
            default: NSApp.sendEvent(e)
            }
        }
    }
}

/// The glass's appearance over time after it is added (materialize animation, or a fallback).
func appearRun() {
    bgView.bg = .lines10; bgView.needsDisplay = true
    bgView.subviews.forEach { $0.removeFromSuperview() }
    pump(0.5)
    if let v = makeSubject(.capClear) { bgView.addSubview(v) }
    sequence("seq_appear", duration: 5.0, script: [])
}

/// Alternates the line grid with measurement backdrops under one glass, to tell a global
/// fallback from adaptivity to the backdrop.
func altRun() {
    bgView.subviews.forEach { $0.removeFromSuperview() }
    if let v = makeSubject(.capClear) { bgView.addSubview(v) }
    let dir = "\(out)/alt"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let specs = ["lines10", "phase:x:g:sin:24", "lines10", "phase:x:g:sin:48", "lines10", "ramp:x:g", "lines10", "flat:0.5:0.5:0.5", "lines10", "photo", "lines10", "phase:x:r:cos:24", "lines10"]
    for (i, sp) in specs.enumerated() {
        if sp == "lines10" || sp == "photo" { bgView.image = nil; bgView.bg = Bg(rawValue: sp)! } else { bgView.image = measureImage(sp) }
        bgView.needsDisplay = true
        pump(0.4)
        _ = capture(String(format: "%@/%02d_%@.png", dir, i, sp.replacingOccurrences(of: ":", with: "_")), nominal: false)
    }
}

func dragRuns() {
    bgView.bg = .lines10
    bgView.needsDisplay = true
    // NSSlider: press the knob, hold, drag right, hold, release
    bgView.subviews.forEach { $0.removeFromSuperview() }
    let sl = NSSlider(value: 30, minValue: 0, maxValue: 100, target: nil, action: nil); sl.controlSize = .large
    sl.frame = NSRect(x: 50, y: (H - 30) / 2, width: 300, height: 30); bgView.addSubview(sl)
    settle(0.5)
    let k = (sl.cell as! NSSliderCell).knobRect(flipped: false)
    let start = sl.convert(NSPoint(x: k.midX, y: k.midY), to: nil)
    var sc: [(Double, NSEvent.EventType, NSPoint)] = [(0.2, .leftMouseDown, start)]
    for i in 1...36 { sc.append((0.8 + Double(i) * 0.0167, .leftMouseDragged, NSPoint(x: start.x + CGFloat(i) * 4, y: start.y))) }
    sc.append((2.0, .leftMouseUp, NSPoint(x: start.x + 144, y: start.y)))
    sequence("seq_slider", duration: 3.0, script: sc)
    print("slider knob \(k) start \(start)")
    try? "knob=\(k) start=\(start)\n".write(toFile: "\(out)/seq_slider/geometry.txt", atomically: true, encoding: .utf8)

    // SwiftUI Slider (value 0.3, 300 pt wide, centred): same script
    bgView.subviews.forEach { $0.removeFromSuperview() }
    let hs = NSHostingView(rootView: LiveControls(kind: 0)); hs.frame = bgView.bounds; bgView.addSubview(hs)
    settle(0.6)
    let s0 = NSPoint(x: 50 + 0.3 * 300, y: H / 2)
    var sc2: [(Double, NSEvent.EventType, NSPoint)] = [(0.2, .leftMouseDown, s0)]
    for i in 1...36 { sc2.append((0.8 + Double(i) * 0.0167, .leftMouseDragged, NSPoint(x: s0.x + CGFloat(i) * 4, y: s0.y))) }
    sc2.append((2.0, .leftMouseUp, NSPoint(x: s0.x + 144, y: s0.y)))
    sequence("seq_sui_slider", duration: 3.0, script: sc2)

    // SwiftUI Toggle: click, press-and-hold
    bgView.subviews.forEach { $0.removeFromSuperview() }
    let ht = NSHostingView(rootView: LiveControls(kind: 1)); ht.frame = bgView.bounds; bgView.addSubview(ht)
    settle(0.6)
    let tc = NSPoint(x: W / 2, y: H / 2)
    sequence("seq_sui_toggle_click", duration: 1.6, script: [(0.2, .leftMouseDown, tc), (0.3, .leftMouseUp, tc)])
    sequence("seq_sui_toggle_hold", duration: 2.2, script: [(0.2, .leftMouseDown, tc), (1.4, .leftMouseUp, tc)])

    // NSSwitch: click (thumb morph + slide), then press-and-hold, then click back
    bgView.subviews.forEach { $0.removeFromSuperview() }
    let sw = NSSwitch(); sw.state = .off; sw.controlSize = .large; sw.sizeToFit()
    sw.setFrameOrigin(NSPoint(x: (W - sw.frame.width) / 2, y: (H - sw.frame.height) / 2)); bgView.addSubview(sw)
    settle(0.5)
    let c = sw.convert(NSPoint(x: sw.bounds.midX, y: sw.bounds.midY), to: nil)
    sequence("seq_switch_click", duration: 1.6, script: [(0.2, .leftMouseDown, c), (0.3, .leftMouseUp, c)])
    sequence("seq_switch_hold", duration: 2.2, script: [(0.2, .leftMouseDown, c), (1.4, .leftMouseUp, c)])
    try? "switch=\(sw.frame) center=\(c)\n".write(toFile: "\(out)/seq_switch_click/geometry.txt", atomically: true, encoding: .utf8)
}

// ------------------------------------------------------------------ measurement captures

/// 5×5×5 flat colours for the 3-D colour LUT (`--cube`).
var cubeSpecs: [String] {
    var l: [String] = []
    let v = [0.0, 0.25, 0.5, 0.75, 1.0]
    for r in v { for g in v { for b in v { l.append("flat:\(r):\(g):\(b)") } } }
    return l
}
var useCube = false
var useEval = false

var measureSpecs: [String] {
    if useCube { return cubeSpecs }
    if useEval { return Bg.allCases.map(\.rawValue) }
    var l: [String] = []
    for g in [0.0, 0.125, 0.25, 0.375, 0.5, 0.625, 0.75, 0.875, 1.0] { l.append("flat:\(g):\(g):\(g)") }
    for r in [0.0, 0.5, 1.0] { for g in [0.0, 0.5, 1.0] { for b in [0.0, 0.5, 1.0] where !(r == g && g == b) { l.append("flat:\(r):\(g):\(b)") } } }
    for ax in ["x", "y"] { for ch in ["r", "g", "b"] {
        for per in [24, 48] { for k in ["sin", "cos"] { l.append("phase:\(ax):\(ch):\(k):\(per)") } }
        l.append("ramp:\(ax):\(ch)")
    } }
    return l
}

/// Every measurement backdrop under the current subject: <out>/<name>/<spec>.png (2x).
func measureRun(_ name: String, keepAlive: NSPoint? = nil) {
    let dir = "\(out)/\(name)"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    func probe(_ k: Int) {
        // validity probe: the line grid under the same glass (R22: the window server sometimes
        // falls back to a frosted slab; tools/sharpness rejects such runs)
        bgView.image = nil; bgView.bg = .lines10; bgView.needsDisplay = true
        pump(0.2)
        _ = capture(String(format: "%@/_probe_%03d.png", dir, k), nominal: false)
    }
    for (k, spec) in measureSpecs.enumerated() {
        if k % 25 == 0 { probe(k) }
        if let b = Bg(rawValue: spec) { bgView.image = nil; bgView.bg = b } else { bgView.image = measureImage(spec) }
        bgView.needsDisplay = true
        if let p = keepAlive {
            // the pressed control drops its glass state shortly after motion stops: nudge the drag
            // 1 pt away and back, so every capture sees the same geometry
            post(.leftMouseDragged, NSPoint(x: p.x + 1, y: p.y)); pump(0.04)
            post(.leftMouseDragged, p); pump(0.16)
        } else { pump(0.15) }
        _ = capture("\(dir)/\(spec.replacingOccurrences(of: ":", with: "_")).png", nominal: false)
    }
    probe(measureSpecs.count)
    bgView.image = nil
}

/// Runs the AppKit event queue for `s` seconds (the harness's posted events included).
func pump(_ s: Double) {
    let end = Date().addingTimeInterval(s)
    while Date() < end {
        if let e = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.005), inMode: .default, dequeue: true) {
            switch e.type {
            case .leftMouseDown:
                tracked = bgView.hitTest(bgView.convert(e.locationInWindow, from: nil))
                tracked?.mouseDown(with: e)
            case .leftMouseDragged: tracked?.mouseDragged(with: e)
            case .leftMouseUp: tracked?.mouseUp(with: e); tracked = nil
            default: NSApp.sendEvent(e)
            }
        }
    }
}

func measureAll(_ which: [String]) {
    for name in which {
        bgView.subviews.forEach { $0.removeFromSuperview() }
        switch name {
        case "bubble", "togglePressed":
            // hold the control pressed (the glass lens state) while the backdrops change
            let v = NSHostingView(rootView: LiveControls(kind: name == "bubble" ? 0 : 1)); v.frame = bgView.bounds; bgView.addSubview(v)
            pump(0.6)
            let p = name == "bubble" ? NSPoint(x: 50 + 0.3 * 300, y: H / 2) : NSPoint(x: W / 2, y: H / 2)
            post(.leftMouseDown, p); pump(0.5)
            measureRun(name, keepAlive: name == "bubble" ? p : nil)
            post(.leftMouseUp, p); pump(0.8)
        default:
            if let v = makeSubject(Subject(rawValue: name)!) { bgView.addSubview(v) }
            pump(0.4)
            measureRun(name)
        }
    }
}

DispatchQueue.main.async {
    if CommandLine.arguments.contains("--drag") { dragRuns(); print("done: \(out)"); exit(0) }
    if CommandLine.arguments.contains("--appear") { appearRun(); print("done: \(out)"); exit(0) }
    if CommandLine.arguments.contains("--alt") { altRun(); print("done: \(out)"); exit(0) }
    if let i = CommandLine.arguments.firstIndex(of: "--eval") {
        useEval = true
        measureAll(CommandLine.arguments[i + 1].split(separator: ",").map(String.init)); print("done: \(out)"); exit(0)
    }
    if let i = CommandLine.arguments.firstIndex(of: "--cube") {
        useCube = true
        measureAll(CommandLine.arguments[i + 1].split(separator: ",").map(String.init)); print("done: \(out)"); exit(0)
    }
    if let i = CommandLine.arguments.firstIndex(of: "--measure") {
        measureAll(CommandLine.arguments[i + 1].split(separator: ",").map(String.init)); print("done: \(out)"); exit(0)
    }
    var log = "bg\tsubject\tscale\tfile\n"
    for s in Subject.allCases { for b in Bg.allCases {
        let name = "\(b.rawValue)__\(s.rawValue)"
        if !filter.isEmpty && !name.contains(filter) { continue }
        bgView.bg = b
        bgView.subviews.forEach { $0.removeFromSuperview() }
        if let v = makeSubject(s) { bgView.addSubview(v) }
        bgView.needsDisplay = true
        settle(0.35)
        if env["GT_DEBUG"] != nil { FileHandle.standardError.write("occlusion visible=\(win.occlusionState.contains(.visible)) key=\(win.isKeyWindow) onActiveSpace=\(win.isOnActiveSpace) frame=\(win.frame) screen=\(String(describing: win.screen?.frame))\n".data(using: .utf8)!) }
        for (tag, nominal) in [("2x", false), ("1x", true)] {
            let f = "\(name)@\(tag).png"
            if capture("\(out)/\(f)", nominal: nominal) { log += "\(b.rawValue)\t\(s.rawValue)\t\(tag)\t\(f)\n" }
        }
    } }
    try? log.write(toFile: "\(out)/scenes.tsv", atomically: true, encoding: .utf8)
    print("done: \(out)")
    exit(0)
}
app.run()
