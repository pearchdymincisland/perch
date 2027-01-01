#!/bin/bash
# Perch dark 6: notch companion for macOS 13+
set -e
APP="$HOME/Applications/Perch.app"
TMP="$(mktemp -d)"
command -v swiftc >/dev/null || { echo "Run: xcode-select --install  then run this again."; exit 1; }
mkdir -p "$APP/Contents/MacOS"

cat > "$TMP/main.swift" <<'SWIFT'
import SwiftUI
import ScreenCaptureKit
import CoreMedia
typealias Keep = SwiftUI.State
import AppKit
import MetalKit
import IOKit.ps
import QuickLookThumbnailing
import IOKit.pwr_mgt
import CoreAudio
import AudioToolbox
import CoreMediaIO
import UniformTypeIdentifiers
import ServiceManagement
import Carbon.HIToolbox

final class Model: ObservableObject {
    @Published var open = false
    @Published var settings = false
    @Published var shown = false
    @Published var tab = "look"
    var wallKey = ""
    @Published var wallArt: NSImage?
    @Published var wallShown = ""
    @Published var pos = UserDefaults.standard.object(forKey: "pos") as? Double ?? 0.5 {
        didSet { UserDefaults.standard.set(pos, forKey: "pos") }
    }
    // Plain storage: the Date text views update themselves, so publishing the clock every second would re-render every view.
    var now = Date()
    @Published var title = "Nothing playing"
    @Published var artist = "Open Spotify or Music"
    @Published var playing = false
    @Published var art: NSImage?
    @Published var colors: [Color] = [Color(white: 0.16), Color(white: 0.07)]
    @Published var tone = Color(white: 0.82)
    @Published var status = "No music app open"
    @Published var battery = "--"
    @Published var remaining = 0
    var player: String?
    var artKey = ""
    var end: Date?
    // the shelf remembers where files are; it never moves or copies them
    @Published var files: [String] = (UserDefaults.standard.stringArray(forKey: "shelfFiles") ?? []).filter({ FileManager.default.fileExists(atPath: $0) }) {
        didSet { UserDefaults.standard.set(files, forKey: "shelfFiles") }
    }
    @Published var dropping = false
    var ownDrag = false // true while a file is being pulled off the shelf
    @Published var mic = false
    @Published var camera = false
    @Published var awake = false
    @Published var watch: Date?
    var assertion = IOPMAssertionID(0)
    var output: AudioObjectID?
    func toggleAwake() {
        if awake { IOPMAssertionRelease(assertion); awake = false; return }
        let made = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "Perch Keep Awake" as CFString, &assertion)
        awake = made == kIOReturnSuccess
    }
    var elapsed: String {
        let t = Int(Date().timeIntervalSince(watch ?? Date()))
        return String(format: "%d:%02d", t / 60, t % 60)
    }
    var lastVolume: Int?
    var volumeHide = 0
    func checkVolume() {
        if !(UserDefaults.standard.object(forKey: "volumeHud") as? Bool ?? true) { return }
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var level = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(Sensors.device(kAudioHardwarePropertyDefaultOutputDevice), &address, 0, nil, &size, &level) == noErr else { return }
        let now = Int((level * 100).rounded())
        if let before = lastVolume, before != now {
            alert = "Volume \(now)%"
            onAlert?()
            volumeHide += 1
            let mine = volumeHide
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if mine == self.volumeHide { self.alert = nil } }
        }
        lastVolume = now
    }
    func sense() {
        let d = UserDefaults.standard
        let dots = d.object(forKey: "privacyDots") as? Bool ?? true
        let m = dots && Sensors.micInUse()
        let c = dots && Sensors.cameraInUse()
        if mic != m { mic = m }
        if camera != c { camera = c }
        let now = Sensors.device(kAudioHardwarePropertyDefaultOutputDevice)
        if let before = output, before != now, d.object(forKey: "devicePopup") as? Bool ?? true {
            let news = Sensors.name(now)
            alert = news
            onAlert?()
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { if self.alert == news { self.alert = nil } }
        }
        output = now
    }
    var since: Date?
    var seen: Set<String> = []
    // AirDrop saves into Downloads, so new arrivals there go straight onto the shelf
    func catchArrivals() {
        let d = UserDefaults.standard
        guard d.bool(forKey: "arrivals"), d.object(forKey: "shelf") as? Bool ?? true else { since = nil; return }
        guard let start = since else { since = Date(); return }
        let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let list = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.addedToDirectoryDateKey], options: .skipsHiddenFiles)) ?? []
        for url in list {
            if ["download", "crdownload", "part"].contains(url.pathExtension) || files.contains(url.path) || seen.contains(url.path) { continue }
            let added = (try? url.resourceValues(forKeys: [.addedToDirectoryDateKey]))?.addedToDirectoryDate ?? .distantPast
            if added > start {
                files.append(url.path)
                seen.insert(url.path) // removing it from the shelf keeps it off
                onAlert?()
            }
        }
    }
    var showsShelf: Bool { (UserDefaults.standard.object(forKey: "shelf") as? Bool ?? true) && (dropping || !files.isEmpty) }
    var openHeight: CGFloat { showsShelf ? 372 : 266 }
    func add(_ path: String) {
        DispatchQueue.main.async { if !self.files.contains(path) { self.files.append(path) } }
    }
    // links and text are saved as small files so they drag out like anything else
    func note(_ name: String, _ ext: String, _ data: Data) {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Perch/Shelf")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let safe = String(name.prefix(30)).components(separatedBy: CharacterSet(charactersIn: "/:\n")).joined(separator: " ")
        let file = folder.appendingPathComponent("\(safe) \(Int(Date().timeIntervalSince1970)).\(ext)")
        if (try? data.write(to: file)) != nil { add(file.path) }
    }
    func keep(_ providers: [NSItemProvider]) {
        for item in providers {
            if item.canLoadObject(ofClass: URL.self) {
                _ = item.loadObject(ofClass: URL.self) { url, _ in
                    guard let url = url else { return }
                    if url.isFileURL { self.add(url.path); return }
                    if let data = try? PropertyListSerialization.data(fromPropertyList: ["URL": url.absoluteString], format: .xml, options: 0) {
                        self.note(url.host ?? "Link", "webloc", data)
                    }
                }
            } else if item.canLoadObject(ofClass: String.self) {
                _ = item.loadObject(ofClass: String.self) { text, _ in
                    if let text = text { self.note(text, "txt", Data(text.utf8)) }
                }
            }
        }
    }
    @Published var alert: String?
    var onAlert: (() -> Void)?
    var wasCharging: Bool?
    var ticks = 0
    var fullscreen = false
    var fullscreenDirty = true
    var frontPid: Int32 = -1

    func run(_ source: String) -> NSAppleEventDescriptor? {
        var error: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let code = error?[NSAppleScript.errorNumber] as? Int, code == -1743 {
            status = "Blocked. Allow Perch in System Settings, Privacy & Security, Automation"
            return nil
        }
        return error == nil ? result : nil
    }
    func macTheme() {
        let d = UserDefaults.standard
        let target = "tell application \"System Events\" to tell appearance preferences to "
        var want: Bool
        if d.bool(forKey: "macTheme") {
            guard art != nil, let c = NSColor(colors[0]).usingColorSpace(.deviceRGB) else { return }
            want = c.brightnessComponent < 0.33
            if d.object(forKey: "wasDark") == nil, let now = run(target + "get dark mode") {
                d.set(now.booleanValue, forKey: "wasDark")
            }
            if d.object(forKey: "wasDark") == nil || d.object(forKey: "isDark") as? Bool == want { return }
            d.set(want, forKey: "isDark")
        } else {
            guard let was = d.object(forKey: "wasDark") as? Bool else { return }
            want = was
            d.removeObject(forKey: "wasDark")
            d.removeObject(forKey: "isDark")
        }
        _ = run(target + "set dark mode to \(want)")
    }
    func refresh() {
        var found: (String, [String])?
        status = "No music app open"
        for (name, id) in [("Spotify", "com.spotify.client"), ("Music", "com.apple.Music")] {
            if NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty { continue }
            status = "\(name) is open"
            let extra = name == "Spotify" ? "artwork url of current track" : "\"\""
            let s = "tell application \"\(name)\"\nif player state is stopped then return \"\"\nreturn (name of current track) & linefeed & (artist of current track) & linefeed & (player state as text) & linefeed & (album of current track) & linefeed & \(extra)\nend tell"
            let p = (run(s)?.stringValue ?? "").components(separatedBy: "\n")
            if p.count == 5 && (found == nil || p[2] == "playing") { found = (name, p) }
        }
        player = found?.0
        title = found?.1[0] ?? "Nothing playing"
        artist = found?.1[1] ?? "Open Spotify or Music"
        playing = found?.1[2] == "playing"
        guard let (name, p) = found else { art = nil; artKey = ""; return }
        status = "Connected to the \(name) app"
        let key = name + p[0] + p[1] + p[3] + p[4]
        let auto = UserDefaults.standard.object(forKey: "auto") as? Bool ?? true
        if key == artKey || (!auto && art != nil) { return }
        artKey = key
        art = nil
        if name == "Spotify", let url = URL(string: p[4]) {
            URLSession.shared.dataTask(with: url) { data, _, _ in
                DispatchQueue.main.async {
                    if self.artKey == key { self.use(data) }
                }
            }.resume()
        } else {
            use(run("tell application \"Music\" to get data of artwork 1 of current track")?.data)
        }
    }
    func use(_ data: Data?) {
        guard let data = data, let image = NSImage(data: data),
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { artKey = ""; return }
        var px = [UInt8](repeating: 0, count: 16)
        px.withUnsafeMutableBytes { buffer in
            let c = CGContext(data: buffer.baseAddress, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            c?.draw(cg, in: CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        art = image
        let rgb: [[Double]] = [0, 12].map { i in [Double(px[i]) / 255, Double(px[i+1]) / 255, Double(px[i+2]) / 255] }
        colors = rgb.map { c -> Color in
            let gray = (c[0] + c[1] + c[2]) / 3
            return Color(red: (c[0] * 0.7 + gray * 0.3) * 0.55, green: (c[1] * 0.7 + gray * 0.3) * 0.55, blue: (c[2] * 0.7 + gray * 0.3) * 0.55)
        }
        tone = Color(red: 0.65 + rgb[0][0] * 0.3, green: 0.65 + rgb[0][1] * 0.3, blue: 0.65 + rgb[0][2] * 0.3)
        Art.tint = tone
        Live.shared.sync(self)
    }
    func send(_ command: String) {
        guard let p = player else { return }
        _ = run("tell application \"\(p)\" to \(command)")
        refresh()
    }
    func startTimer(_ minutes: Int) {
        end = minutes == 0 ? nil : Date().addingTimeInterval(Double(minutes * 60))
        remaining = minutes * 60
    }
    func tick() {
        now = Date()
        if let e = end {
            remaining = max(0, Int(e.timeIntervalSince(now).rounded()))
            if remaining == 0 { end = nil; NSSound(named: "Glass")?.play() }
        }
        if ticks % (Live.shared.covered ? 10 : 2) == 0 { refresh() }
        if ticks % 3 == 0 {
            let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
            for source in IOPSCopyPowerSourcesList(info).takeRetainedValue() as [CFTypeRef] {
                if let d = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                   let level = d[kIOPSCurrentCapacityKey] as? Int {
                    let plugged = d[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue
                    let old = Int(battery.dropLast()) ?? 100
                    var news: String?
                    if wasCharging == false && plugged { news = "Charging" }
                    if !plugged && old > 20 && level <= 20 { news = "Low battery" }
                    wasCharging = plugged
                    if battery != "\(level)%" { battery = "\(level)%" }
                    if let news = news, UserDefaults.standard.object(forKey: "alerts") as? Bool ?? true {
                        alert = news
                        onAlert?()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self.alert = nil }
                    }
                }
            }
        }
        let prefs = UserDefaults.standard
        let level = Int(battery.dropLast()) ?? 100
        // Only write when the value changes: a set() always notifies @AppStorage observers.
        let lowNow = prefs.bool(forKey: "saver") || (prefs.bool(forKey: "saverAuto") && level <= 20)
        if prefs.bool(forKey: "low") != lowNow { prefs.set(lowNow, forKey: "low") }
        let auto = prefs.object(forKey: "autoPause") as? Bool ?? true
        // Listing every window on screen is the costly part, so re-check on app/space changes (see AppDelegate) plus a 3 s fallback.
        if !auto { fullscreenDirty = true }
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
        if auto && (fullscreenDirty || pid != frontPid || ticks % 3 == 0) {
            fullscreen = fullscreenInFront()
            frontPid = pid
            fullscreenDirty = false
        }
        let pausedNow = prefs.bool(forKey: "fxOff") || (auto && fullscreen)
        if prefs.bool(forKey: "paused") != pausedNow { prefs.set(pausedNow, forKey: "paused") }
        if ticks % 2 == 0 { catchArrivals() }
        if ticks % 2 == 0 { sense() }
        if !Pulse.on("viz", false) { prefs.set(false, forKey: "vizAsked") }
        Pulse.shared.sync(Pulse.on("viz", false) && playing && (!Live.shared.covered || prefs.bool(forKey: "pinned")))
        MediaKeys.active = player != nil
        MediaKeys.start()
        Wallpaper.sync(self)
        Live.shared.sync(self)
        Lyrics.shared.tick(self)
        Widgets.shared.sync(self)
        macTheme()
        ticks += 1
    }
    var clock: String { String(format: "%d:%02d", remaining / 60, remaining % 60) }
}

struct Frost: NSViewRepresentable {
    var radius: CGFloat
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .hudWindow
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {
        let r = radius, side = r * 2 + 1
        let mask = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        mask.resizingMode = .stretch
        v.maskImage = mask
    }
}

enum Wallpaper {
    static func sync(_ m: Model) {
        let d = UserDefaults.standard
        let work = NSWorkspace.shared
        if !d.bool(forKey: "wall") || d.string(forKey: "wallMode") == "live" {
            m.wallKey = ""
            guard let old = d.dictionary(forKey: "oldWalls") as? [String: String] else { return }
            if d.object(forKey: "restore") as? Bool ?? true {
                for screen in NSScreen.screens {
                    if let path = old[screen.localizedName] {
                        try? work.setDesktopImageURL(URL(fileURLWithPath: path), for: screen, options: [:])
                    }
                }
            }
            d.removeObject(forKey: "oldWalls")
            return
        }
        guard let art = m.art else { return }
        let style = d.string(forKey: "style") ?? "blur"
        let auto = d.object(forKey: "wallAuto") as? Bool ?? true
        let key = style + (auto ? m.artKey : "")
        if key == m.wallKey { return }
        m.wallKey = key
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Perch")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var old = d.dictionary(forKey: "oldWalls") as? [String: String] ?? [:]
        let id = (style + m.artKey).utf8.reduce(UInt64(5381)) { $0 &* 33 &+ UInt64($1) }
        for screen in NSScreen.screens {
            let w = Int(screen.frame.width * screen.backingScaleFactor)
            let h = Int(screen.frame.height * screen.backingScaleFactor)
            let file = folder.appendingPathComponent("\(id)-\(w)x\(h).png")
            if !FileManager.default.fileExists(atPath: file.path) {
                render(art, m.colors, style, w, h, file)
            }
            if old[screen.localizedName] == nil, let url = work.desktopImageURL(for: screen), !url.path.hasPrefix(folder.path) {
                old[screen.localizedName] = url.path
            }
            do { try work.setDesktopImageURL(file, for: screen, options: [:]) }
            catch { m.status = "Couldn't set the wallpaper: \(error.localizedDescription)" }
        }
        d.set(old, forKey: "oldWalls")
    }
    static func render(_ art: NSImage, _ colors: [Color], _ style: String, _ w: Int, _ h: Int, _ file: URL) {
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        let full = NSRect(x: 0, y: 0, width: w, height: h)
        NSGradient(starting: NSColor(colors[0]), ending: NSColor(colors[1]))?.draw(in: full, angle: -35)
        if style == "blur", let cg = art.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let input = CIImage(cgImage: cg)
            let soft = input.clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: ["inputRadius": Double(cg.width) / 14])
                .cropped(to: input.extent)
            if let out = CIContext().createCGImage(soft, from: input.extent) {
                let side = CGFloat(max(w, h))
                NSImage(cgImage: out, size: .zero).draw(in: NSRect(x: (CGFloat(w) - side) / 2, y: (CGFloat(h) - side) / 2, width: side, height: side))
            }
        }
        NSColor.black.withAlphaComponent(style == "art" ? 0.8 : 0.55).setFill()
        full.fill(using: .sourceOver)
        let side = CGFloat(min(w, h)) * (style == "art" ? 0.7 : 0.45)
        let box = NSRect(x: (CGFloat(w) - side) / 2, y: (CGFloat(h) - side) / 2, width: side, height: side)
        let shadow = NSShadow()
        shadow.shadowBlurRadius = side / 8
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.6)
        shadow.set()
        art.draw(in: box)
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: file)
    }
}

func noise(_ i: Int) -> CGFloat {
    CGFloat(abs(sin(Double(i) * 12.9898) * 43758.5453).truncatingRemainder(dividingBy: 1))
}

// MARK: - Metal rain renderer

let rainMSL = """
#include <metal_stdlib>
using namespace metal;

// One instanced quad per water drop or weather particle.
// p, v, r are in points with a top-left origin, matching SwiftUI Canvas coordinates.
struct Inst {
    float2 p;
    float2 v;      // kinds 1/3: streak direction; kind 5: art uv at the bead centre
    float r;
    float kind;    // 0 bead (flipped art), 1 trail, 2 splash ring, 3 weather streak, 4 snow, 5 art bead, 6 snow drift
    float age;     // splash life 0..1, or opacity for streaks and snow
    float flag;    // 1 = sample the art texture
    float denom;   // art uv units per point (kind 5 only)
    float pad;
};

struct Uni {
    float2 size;   // view size in points
    float pixel;   // points per pixel (1 / backing scale), used for antialiasing
    float shine;   // 1 = draw the specular highlight
    float pad;
    float pad2;
};

struct VOut {
    float4 position [[position]];
    float2 local;
    float2 uv0;
    float r;
    float kind;
    float age;
    float pixel;
    float denom;
    float useArt;
    float shine;
};

static inline float4 rain_over(float4 s, float4 d) {
    return s + d * (1.0 - s.a);
}

vertex VOut rain_vert(uint vid [[vertex_id]],
                      uint iid [[instance_id]],
                      const device Inst *inst [[buffer(0)]],
                      constant Uni &u [[buffer(1)]]) {
    Inst d = inst[iid];
    float2 corner = float2((vid & 1u) != 0u ? 1.0 : -1.0, (vid & 2u) != 0u ? 1.0 : -1.0);
    float kind = d.kind;
    float2 px;
    float2 local;
    float2 uv0 = float2(0.5, 0.5);
    float denom = -1.0;
    if (kind < 0.5 || (kind > 4.5 && kind < 5.5)) {
        // A water bead, rx = r, ry = 1.15 r, with room for the contact shadow at (0.8, 1.6).
        float2 ext = float2(d.r + 2.5, d.r * 1.15 + 3.0);
        px = d.p + float2(0.4, 0.8) + corner * ext;
        local = px - d.p;
        if (kind < 0.5) {
            uv0 = float2(0.5, 0.5);
            denom = -6.0 * d.r;
        } else {
            uv0 = d.v;
            denom = d.denom;
        }
    } else if (kind < 1.5) {
        // Trail behind a moving bead: a streak from a to p.
        float2 a = float2(d.p.x - d.v.x * 0.2, d.p.y - min(30.0, d.v.y * 0.5));
        float2 dir = d.p - a;
        dir = dir / max(1.0, length(dir));
        float2 n = float2(-dir.y, dir.x);
        px = a + dir * ((corner.y * 0.5 + 0.5) * length(d.p - a)) + n * (corner.x * (d.r * 0.35 + 1.0));
        local = float2(dot(px - a, n), 0.0);
    } else if (kind < 2.5) {
        // Splash ring, radius 3 + 9 * age.
        float rad = 3.0 + d.age * 9.0;
        px = d.p + corner * float2(rad + 2.0);
        local = px - d.p;
    } else if (kind < 3.5) {
        // Weather streak: a line segment from p along v, half-width r.
        float2 dir = d.v;
        dir = dir / max(1.0, length(dir));
        float2 n = float2(-dir.y, dir.x);
        px = d.p + dir * ((corner.y * 0.5 + 0.5) * length(d.v)) + n * (corner.x * (d.r + 1.0));
        local = float2(dot(px - d.p, n), 0.0);
    } else if (kind < 4.5) {
        // Snow flake: a disc of radius r.
        px = d.p + corner * (d.r + 2.0);
        local = px - d.p;
    } else {
        // Snow drift: an ellipse rx = r, ry = 0.7 r.
        px = d.p + corner * float2(d.r + 2.0, d.r * 0.7 + 2.0);
        local = px - d.p;
    }
    VOut o;
    o.position = float4(px.x / u.size.x * 2.0 - 1.0, 1.0 - px.y / u.size.y * 2.0, 0.0, 1.0);
    o.local = local;
    o.uv0 = uv0;
    o.r = d.r;
    o.kind = kind;
    o.age = d.age;
    o.pixel = u.pixel;
    o.denom = denom;
    o.useArt = d.flag;
    o.shine = u.shine;
    return o;
}

fragment float4 rain_frag(VOut in [[stage_in]],
                          texture2d<float> art [[texture(0)]],
                          sampler samp [[sampler(0)]]) {
    float kind = in.kind;
    if (kind < 0.5 || (kind > 4.5 && kind < 5.5)) {
        // A water bead: contact shadow, artwork seen through it, edge shading, highlight.
        float r = max(0.5, in.r);
        float2 rv = float2(r, r * 1.15);
        float aa = max(in.pixel * 1.5 / r, 0.001);
        float2 qs = (in.local - float2(0.8, 1.6)) / rv;
        float4 col = float4(0.0, 0.0, 0.0, 0.12 * (1.0 - smoothstep(1.0 - aa, 1.0, length(qs))));
        float body = 1.0 - smoothstep(1.0 - aa, 1.0, length(in.local / rv));
        if (in.useArt > 0.5 && body > 0.0) {
            float2 uv = clamp(in.uv0 + in.local / in.denom, 0.0, 1.0);
            float4 tex = art.sample(samp, uv);
            col = rain_over(float4(tex.rgb * body, body), col);
        }
        float t = clamp(in.local.y / (2.0 * rv.y) + 0.5, 0.0, 1.0);
        float4 g = t < 0.5 ? float4(0.0, 0.0, 0.0, 0.14 * (1.0 - 2.0 * t)) : float4(1.0, 1.0, 1.0, 0.22 * (2.0 * t - 1.0));
        col = rain_over(float4(g.rgb * (g.a * body), g.a * body), col);
        if (in.shine > 0.5) {
            float2 qh = (in.local - float2(-0.275 * r, -0.55 * r)) / float2(0.275 * r, 0.2 * r);
            float ah = max(in.pixel * 1.5 / (0.2 * r), 0.001);
            float h = 0.95 * (1.0 - smoothstep(1.0 - ah, 1.0, length(qh)));
            col = rain_over(float4(h, h, h, h), col);
        }
        return col;
    }
    if (kind < 1.5) {
        float hw = in.r * 0.35;
        float a = 0.2 * (1.0 - smoothstep(hw - in.pixel * 0.75, hw + in.pixel * 0.75, abs(in.local.x)));
        return float4(a, a, a, a);
    }
    if (kind < 2.5) {
        float rad = 3.0 + in.age * 9.0;
        float d = abs(length(in.local) - rad);
        float a = (1.0 - in.age) * 0.6 * (1.0 - smoothstep(0.5 - in.pixel * 0.75, 0.5 + in.pixel * 0.75, d));
        return float4(a, a, a, a);
    }
    if (kind < 3.5) {
        float a = in.age * (1.0 - smoothstep(in.r - in.pixel * 0.75, in.r + in.pixel * 0.75, abs(in.local.x)));
        return float4(0.8 * a, 0.9 * a, 1.0 * a, a);
    }
    if (kind < 4.5) {
        float a = in.age * (1.0 - smoothstep(in.r - in.pixel * 0.75, in.r + in.pixel * 0.75, length(in.local)));
        return float4(a, a, a, a);
    }
    float a = in.age * (1.0 - smoothstep(in.r - in.pixel * 0.75, in.r + in.pixel * 0.75, length(in.local / float2(in.r, in.r * 0.7))));
    return float4(a, a, a, a);
}
"""

// Layout must match `struct Inst` / `struct Uni` in rainMSL.
struct RainInst {
    var p: SIMD2<Float>
    var v: SIMD2<Float>
    var r: Float
    var kind: Float
    var age: Float
    var flag: Float
    var denom: Float
    var pad: Float = 0
    init(_ p: CGPoint, _ v: CGPoint = .zero, _ r: CGFloat, _ kind: Float, _ age: CGFloat = 0, _ flag: Float = 0, _ denom: CGFloat = 0) {
        self.p = SIMD2(Float(p.x), Float(p.y))
        self.v = SIMD2(Float(v.x), Float(v.y))
        self.r = Float(r)
        self.kind = kind
        self.age = Float(age)
        self.flag = flag
        self.denom = Float(denom)
    }
}

struct RainUni {
    var size: SIMD2<Float>
    var pixel: Float
    var shine: Float
    var pad: Float
    var pad2: Float
}

// Draws a batch of instanced quads; one instance per drop, trail, splash or weather particle.
// Pauses the display link while its window is hidden, minimised or fully covered by other windows.
final class GatedMTKView: MTKView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        if let w = window {
            NotificationCenter.default.addObserver(self, selector: #selector(occlusion), name: NSWindow.didChangeOcclusionStateNotification, object: w)
        }
        occlusion()
    }
    @objc private func occlusion() {
        let paused = !(window?.occlusionState.contains(.visible) ?? false)
        if isPaused != paused { isPaused = paused }
    }
}

final class RainMetal: NSObject, MTKViewDelegate {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    let sampler: MTLSamplerState
    private var buf: MTLBuffer?
    private var cap = 0
    private var artImage: NSImage?
    private var artTex: MTLTexture?
    var shine = false
    var fps = 30
    var onFrame: ((CGSize) -> [RainInst])?

    // One device, command queue, compiled shader and pipeline are shared by every rain view (each GlassButton hosts one).
    private struct Shared {
        static let device = MTLCreateSystemDefaultDevice()
        static let queue = device?.makeCommandQueue()
        static let pipeline: MTLRenderPipelineState? = {
            guard let d = device else { return nil }
            let lib: MTLLibrary
            do {
                lib = try d.makeLibrary(source: rainMSL, options: nil)
            } catch {
                NSLog("Perch: Metal shader failed to compile, using Canvas: \(error)")
                return nil
            }
            guard let vfn = lib.makeFunction(name: "rain_vert"), let ffn = lib.makeFunction(name: "rain_frag") else {
                NSLog("Perch: Metal shader has no rain_vert / rain_frag, using Canvas")
                return nil
            }
            let pd = MTLRenderPipelineDescriptor()
            pd.vertexFunction = vfn
            pd.fragmentFunction = ffn
            guard let ca = pd.colorAttachments[0] else { return nil }
            ca.pixelFormat = .bgra8Unorm
            ca.isBlendingEnabled = true
            ca.rgbBlendOperation = .add
            ca.alphaBlendOperation = .add
            // The shader outputs premultiplied colour.
            ca.sourceRGBBlendFactor = .one
            ca.sourceAlphaBlendFactor = .one
            ca.destinationRGBBlendFactor = .oneMinusSourceAlpha
            ca.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try? d.makeRenderPipelineState(descriptor: pd)
        }()
        static let sampler: MTLSamplerState? = {
            guard let d = device else { return nil }
            let sd = MTLSamplerDescriptor()
            sd.minFilter = .linear
            sd.magFilter = .linear
            sd.sAddressMode = .clampToEdge
            sd.tAddressMode = .clampToEdge
            return d.makeSamplerState(descriptor: sd)
        }()
    }

    static func make() -> RainMetal? {
        guard let d = Shared.device, let q = Shared.queue, let p = Shared.pipeline, let s = Shared.sampler else { return nil }
        return RainMetal(device: d, queue: q, pipeline: p, sampler: s)
    }

    private init(device: MTLDevice, queue: MTLCommandQueue, pipeline: MTLRenderPipelineState, sampler: MTLSamplerState) {
        self.device = device
        self.queue = queue
        self.pipeline = pipeline
        self.sampler = sampler
        super.init()
    }

    func setArt(_ image: NSImage?) {
        if image === artImage { return }
        artImage = image
        artTex = nil
        if let image = image { artTex = RainMetal.texture(image, device) }
    }

    private static func texture(_ image: NSImage, _ device: MTLDevice) -> MTLTexture? {
        let side = 512
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: side * 4, bitsPerPixel: 32) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        if let g = NSGraphicsContext(bitmapImageRep: rep) { NSGraphicsContext.current = g }
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: side, height: side, mipmapped: false)
        td.usage = .shaderRead
        guard let t = device.makeTexture(descriptor: td), let px = rep.bitmapData else { return nil }
        t.replace(region: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0, withBytes: px, bytesPerRow: rep.bytesPerRow)
        return t
    }

    func makeView() -> MTKView {
        let v = GatedMTKView(frame: .zero, device: device)
        v.colorPixelFormat = .bgra8Unorm
        v.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        v.framebufferOnly = true
        v.delegate = self
        v.preferredFramesPerSecond = fps
        v.enableSetNeedsDisplay = false
        v.isPaused = false
        (v.layer as? CAMetalLayer)?.isOpaque = false
        return v
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let w = view.window, w.occlusionState.contains(.visible) else { return }
        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable, let cmd = queue.makeCommandBuffer() else { return }
        let size = view.bounds.size
        let insts = onFrame?(size) ?? []
        if size.width > 0 && size.height > 0 && !insts.isEmpty {
            if cap < insts.count {
                cap = max(64, insts.count * 2)
                buf = device.makeBuffer(length: cap * MemoryLayout<RainInst>.stride, options: .storageModeShared)
            }
            if let b = buf, let enc = cmd.makeRenderCommandEncoder(descriptor: pass) {
                insts.withUnsafeBytes { raw in
                    if let base = raw.baseAddress { b.contents().copyMemory(from: base, byteCount: raw.count) }
                }
                let scale = max(1, Float(view.drawableSize.width / max(1, size.width)))
                var u = RainUni(size: SIMD2(Float(size.width), Float(size.height)), pixel: 1 / scale, shine: shine ? 1 : 0, pad: 0, pad2: 0)
                enc.setRenderPipelineState(pipeline)
                enc.setVertexBuffer(b, offset: 0, index: 0)
                enc.setVertexBytes(&u, length: MemoryLayout<RainUni>.stride, index: 1)
                if let t = artTex { enc.setFragmentTexture(t, index: 0) }
                enc.setFragmentSamplerState(sampler, index: 0)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: insts.count)
                enc.endEncoding()
            }
        }
        cmd.present(drawable)
        cmd.commit()
    }
}

// False when there is no Metal device or the shader/pipeline cannot be built; views then fall back to Canvas.
let metalRainOK: Bool = RainMetal.make() != nil
let wallMetal = false

// SwiftUI view that hosts a Metal rain layer. `configure` runs on every update and
// assigns the frame closure, so it may capture the enclosing view's state.
struct MetalRainView: NSViewRepresentable {
    var configure: (RainMetal) -> Void
    final class Coord { var metal: RainMetal? }
    func makeCoordinator() -> Coord { Coord() }
    func makeNSView(context: Context) -> NSView {
        guard let e = RainMetal.make() else { return NSView() }
        context.coordinator.metal = e
        configure(e)
        return e.makeView()
    }
    func updateNSView(_ view: NSView, context: Context) {
        guard let e = context.coordinator.metal else { return }
        configure(e)
        (view as? MTKView)?.preferredFramesPerSecond = e.fps
    }
    static func dismantleNSView(_ view: NSView, coordinator: Coord) {
        if let v = view as? MTKView {
            v.isPaused = true
            v.delegate = nil
        }
        coordinator.metal?.onFrame = nil
        coordinator.metal = nil
    }
}

struct Bead { var p: CGPoint; var r: CGFloat; var v = CGVector(dx: 0, dy: 0) }

final class Sim {
    var beads: [Bead] = []
    var splashes: [(p: CGPoint, age: CGFloat)] = []
    var last = Date()
    var kick = 0
    func step(_ date: Date, _ size: CGSize, _ want: Int, _ pointer: CGPoint?, _ power: CGFloat, _ press: Int, _ collide: Bool, _ pace: CGFloat) {
        let dt = CGFloat(min(0.05, max(0, date.timeIntervalSince(last)))) * pace
        last = date
        if beads.count < want && CGFloat.random(in: 0...1) < 0.5 {
            beads.append(Bead(p: CGPoint(x: CGFloat.random(in: 0...max(1, size.width)), y: CGFloat.random(in: 0...max(1, size.height))), r: .random(in: 0.8...2.8)))
        }
        for i in beads.indices {
            var b = beads[i]
            if b.r > 3.2 {
                b.v.dy += (b.r - 3) * 30 * dt
                b.v.dx += .random(in: -20...20) * dt
            }
            if press != kick { b.v.dy += 40; b.v.dx += .random(in: -30...30) }
            if let m = pointer {
                let dx = b.p.x - m.x, dy = b.p.y - m.y
                let dist = max(1, hypot(dx, dy))
                if dist < 28 {
                    b.v.dx += dx / dist * (28 - dist) * power * 12 * dt
                    b.v.dy += dy / dist * (28 - dist) * power * 12 * dt
                }
            }
            b.v.dx *= 0.93
            b.v.dy *= 0.95
            b.p.x += b.v.dx * dt
            b.p.y += b.v.dy * dt
            beads[i] = b
        }
        kick = press
        if collide {
            var i = 0
            while i < beads.count {
                var j = i + 1
                while j < beads.count {
                    let a = beads[i], b = beads[j]
                    if hypot(a.p.x - b.p.x, a.p.y - b.p.y) < (a.r + b.r) * 0.85 {
                        beads[i].r = min(6, sqrt(a.r * a.r + b.r * b.r))
                        if abs(a.v.dy - b.v.dy) > 15 { splashes.append((a.p, 0)) }
                        beads.remove(at: j)
                    } else { j += 1 }
                }
                i += 1
            }
        }
        beads.removeAll { $0.p.y > size.height + 6 || $0.p.x < -6 || $0.p.x > size.width + 6 }
        for i in splashes.indices { splashes[i].age += dt * 3 }
        splashes.removeAll { $0.age > 1 }
    }
}

struct Effects: View {
    var art: NSImage?
    var mini = false
    @AppStorage("paused") var paused = false
    var pointer: CGPoint? = nil
    var press = 0
    @Keep var sim = Sim()
    @AppStorage("irain") var irain = true
    @AppStorage("cursorFx") var cursorFx = true
    @AppStorage("collide") var collide = true
    @AppStorage("isnow") var isnow = true
    @AppStorage("ifog") var ifog = true
    @AppStorage("ipart") var ipart = true
    @AppStorage("power") var power = 0.5
    @AppStorage("rain") var rain = false
    @AppStorage("shine") var shine = true
    @AppStorage("streaks") var streaks = true
    @AppStorage("snow") var snow = false
    @AppStorage("fog") var fog = false
    @AppStorage("stars") var stars = false
    @AppStorage("aurora") var aurora = false
    @AppStorage("amount") var amount = 0.5
    @AppStorage("pace") var pace = 1.0

    // A water bead: contact shadow, flipped artwork seen through it, edge shading, highlights
    func drop(_ c: GraphicsContext, _ p: CGPoint, _ r: CGFloat) {
        let box = CGRect(x: p.x - r, y: p.y - r * 1.15, width: r * 2, height: r * 2.3)
        let shape = Path(ellipseIn: box)
        c.fill(Path(ellipseIn: box.offsetBy(dx: 0.8, dy: 1.6)), with: .color(.black.opacity(0.12)))
        if let art = art {
            var lens = c
            lens.clip(to: shape)
            lens.translateBy(x: p.x, y: p.y)
            lens.scaleBy(x: -1, y: -1)
            lens.draw(Image(nsImage: art), in: CGRect(x: -r * 3, y: -r * 3, width: r * 6, height: r * 6))
        }
        c.fill(shape, with: .linearGradient(Gradient(colors: [.black.opacity(0.14), .clear, .white.opacity(0.22)]),
            startPoint: CGPoint(x: p.x, y: box.minY), endPoint: CGPoint(x: p.x, y: box.maxY)))
        if shine {
            c.fill(Path(ellipseIn: CGRect(x: p.x - r * 0.55, y: p.y - r * 0.75, width: r * 0.55, height: r * 0.4)), with: .color(.white.opacity(0.95)))
        }
    }

    func clock(_ date: Date) -> CGFloat {
        CGFloat(date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600) * pace)
    }

    func pushed(_ p: CGPoint, _ on: Bool, _ t: CGFloat) -> CGPoint {
        guard on, cursorFx, let m = pointer else { return p }
        let dx = p.x - m.x, dy = p.y - m.y
        let dist = max(1, hypot(dx, dy))
        if dist > 35 { return p }
        let k = (35 - dist) * CGFloat(power) / dist
        return CGPoint(x: p.x + dx * k, y: p.y + dy * k)
    }

    // Aurora, fog and stars stay in Canvas; only the water and snow moved to Metal.
    func sky(_ c: GraphicsContext, _ size: CGSize, _ date: Date) {
        let t = clock(date)
        let w = size.width, h = size.height
        let many = Int((15 + amount * 70) * (mini ? 0.12 : 1))
        if aurora {
            for band in 0..<3 {
                var path = Path()
                for x in stride(from: CGFloat(0), through: w, by: 8) {
                    let y = h * 0.3 + CGFloat(band) * h * 0.1 + sin(x / 60 + t * 0.6 + CGFloat(band) * 2) * h * 0.08
                    if x == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
                }
                var soft = c
                soft.addFilter(.blur(radius: 6))
                soft.stroke(path, with: .color((band == 1 ? Color.purple : Color.green).opacity(0.15 + amount * 0.2)), lineWidth: 8)
            }
        }
        if fog {
            var mist = c
            if ifog && cursorFx, let p = pointer {
                mist.clip(to: Path(ellipseIn: CGRect(x: p.x - 30, y: p.y - 30, width: 60, height: 60)), options: .inverse)
            }
            mist.addFilter(.blur(radius: mini ? 3 : 14))
            mist.stroke(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: min(w, h) / 3),
                with: .color(.white.opacity(0.1 + amount * 0.2)), lineWidth: mini ? 6 : 26)
        }
        if stars {
            for i in 0..<many {
                let r = 0.5 + noise(i + 7) * 1.5
                let x = (noise(i + 500) * w + t * r * 3).truncatingRemainder(dividingBy: w)
                let q = pushed(CGPoint(x: x, y: noise(i + 600) * h + sin(t * 0.3 * r + CGFloat(i)) * 4), ipart, t)
                c.fill(Path(ellipseIn: CGRect(x: q.x, y: q.y, width: r, height: r)),
                    with: .color(.white.opacity(Double(0.15 + abs(sin(t + CGFloat(i))) * 0.5))))
            }
        }
    }

    // Canvas fallback for the rain and snow layer, used when Metal is unavailable.
    func rainSnow(_ c: GraphicsContext, _ size: CGSize, _ date: Date) {
        let t = clock(date)
        let w = size.width, h = size.height
        let many = Int((15 + amount * 70) * (mini ? 0.12 : 1))
        let hand = cursorFx ? pointer : nil
        if rain {
            sim.step(date, size, mini ? 7 : many, hand, CGFloat(power) * 2, irain ? press : 0, collide, CGFloat(pace))
            for bead in sim.beads {
                if streaks && bead.v.dy > 8 {
                    var trail = Path()
                    trail.move(to: CGPoint(x: bead.p.x - bead.v.dx * 0.2, y: bead.p.y - min(30, bead.v.dy * 0.5)))
                    trail.addLine(to: bead.p)
                    c.stroke(trail, with: .color(.white.opacity(0.2)), lineWidth: bead.r * 0.7)
                }
                drop(c, bead.p, mini ? min(bead.r, 3) : bead.r)
            }
            for s in sim.splashes {
                let r = 3 + s.age * 9
                c.stroke(Path(ellipseIn: CGRect(x: s.p.x - r, y: s.p.y - r, width: r * 2, height: r * 2)), with: .color(.white.opacity(Double(1 - s.age) * 0.6)))
            }
        }
        if snow {
            for i in 0..<many {
                let y = (noise(i + 300) * h + t * (8 + noise(i) * 16)).truncatingRemainder(dividingBy: h)
                let r = 0.8 + noise(i + 1) * 1.5
                let q = pushed(CGPoint(x: noise(i + 400) * w + sin(t + CGFloat(i)) * 5, y: y), isnow, t)
                c.fill(Path(ellipseIn: CGRect(x: q.x, y: q.y, width: r * 2, height: r * 2)), with: .color(.white.opacity(0.8)))
            }
            // drifts build up along the bottom edge, then slide off
            let cycle = (t / 25).truncatingRemainder(dividingBy: 1)
            let slide = max(0, cycle - 0.85) * 100
            for i in 0..<24 {
                let r = (mini ? 2 : 6) * min(cycle * 1.3, 1) * (0.5 + noise(i))
                c.fill(Path(ellipseIn: CGRect(x: CGFloat(i) * w / 23 - r, y: h - r * 0.7 + slide, width: r * 2, height: r * 1.4)), with: .color(.white.opacity(0.5)))
            }
        }
    }

    // The same particles as instances for the Metal layer.
    func items(_ size: CGSize, _ date: Date) -> [RainInst] {
        let t = clock(date)
        let w = size.width, h = size.height
        let many = Int((15 + amount * 70) * (mini ? 0.12 : 1))
        var out: [RainInst] = []
        if rain {
            sim.step(date, size, mini ? 7 : many, cursorFx ? pointer : nil, CGFloat(power) * 2, irain ? press : 0, collide, CGFloat(pace))
            for bead in sim.beads {
                if streaks && bead.v.dy > 8 {
                    out.append(RainInst(bead.p, CGPoint(x: bead.v.dx, y: bead.v.dy), bead.r, 1))
                }
                out.append(RainInst(bead.p, .zero, mini ? min(bead.r, 3) : bead.r, 0, 0, art != nil ? 1 : 0))
            }
            for s in sim.splashes {
                out.append(RainInst(s.p, .zero, 0, 2, s.age))
            }
        }
        if snow {
            for i in 0..<many {
                let y = (noise(i + 300) * h + t * (8 + noise(i) * 16)).truncatingRemainder(dividingBy: h)
                let r = 0.8 + noise(i + 1) * 1.5
                let q = pushed(CGPoint(x: noise(i + 400) * w + sin(t + CGFloat(i)) * 5, y: y), isnow, t)
                out.append(RainInst(CGPoint(x: q.x + r, y: q.y + r), .zero, r, 4, 0.8))
            }
            let cycle = (t / 25).truncatingRemainder(dividingBy: 1)
            let slide = max(0, cycle - 0.85) * 100
            for i in 0..<24 {
                let r = (mini ? 2 : 6) * min(cycle * 1.3, 1) * (0.5 + noise(i))
                if r > 0.2 {
                    out.append(RainInst(CGPoint(x: CGFloat(i) * w / 23, y: h - r * 0.7 + slide + r * 0.7), .zero, r, 6, 0.5))
                }
            }
        }
        return out
    }

    var body: some View {
        if !paused && (rain || snow || fog || stars || aurora) {
            let interval = UserDefaults.standard.bool(forKey: "low") ? 0.1 : 1.0 / 30
            if metalRainOK && (rain || snow) {
                ZStack {
                    MetalRainView { m in
                        m.shine = shine
                        m.fps = UserDefaults.standard.bool(forKey: "low") ? 10 : 30
                        m.setArt(art)
                        m.onFrame = { size in items(size, Date()) }
                    }
                    .allowsHitTesting(false)
                    if stars || aurora || fog {
                        TimelineView(.animation(minimumInterval: interval)) { line in
                            Canvas { c, size in sky(c, size, line.date) }
                        }
                    }
                }
            } else {
                TimelineView(.animation(minimumInterval: interval)) { line in
                    Canvas { c, size in
                        sky(c, size, line.date)
                        rainSnow(c, size, line.date)
                    }
                }
            }
        }
    }
}

struct GlassButton: View {
    var name: String
    var art: NSImage?
    var action: () -> Void
    @AppStorage("lgButtons") var liquid = true
    @AppStorage("btnFx") var wet = true
    @Keep var hover = false
    @Keep var mouse: CGPoint?
    @Keep var presses = 0
    var body: some View {
        Button(action: { presses += 1; action() }) {
            ZStack {
                if liquid {
                    Circle().fill(LinearGradient(colors: [.white.opacity(hover ? 0.2 : 0.11), .white.opacity(0.02), .white.opacity(0.06)], startPoint: .top, endPoint: .bottom))
                    Circle().strokeBorder(LinearGradient(colors: [.white.opacity(0.3), .white.opacity(0.04), .white.opacity(0.12)], startPoint: .topLeading, endPoint: .bottomTrailing))
                }
                if wet { Effects(art: nil, mini: true, pointer: mouse, press: presses).clipShape(Circle()).allowsHitTesting(false) }
                Image(systemName: name).shadow(radius: 2)
            }.frame(width: 32, height: 32).contentShape(Circle())
        }.buttonStyle(Press()).onContinuousHover { phase in
            if case .active(let p) = phase { mouse = p; hover = true } else { mouse = nil; hover = false }
        }
    }
}
struct Press: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed ? 0.9 : 1)
            .brightness(configuration.isPressed ? -0.1 : 0)
            .shadow(color: .black.opacity(0.35), radius: configuration.isPressed ? 1 : 4, y: configuration.isPressed ? 1 : 3)
    }
}

// Moving wallpaper: a window that sits behind the desktop icons
final class FullScreenWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

final class Live: ObservableObject {
    static let shared = Live()
    var windows: [NSWindow] = []
    var frames: [NSRect] = []
    // True while every wallpaper window is hidden or fully covered by other windows, so the animation can stop.
    @Published var covered = false
    static func desktopHidden() -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication, app.activationPolicy == .regular,
              app.bundleIdentifier != "com.apple.finder", app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
        return list.contains { w in
            guard w[kCGWindowOwnerPID as String] as? Int32 == app.processIdentifier, w[kCGWindowLayer as String] as? Int == 0,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat], let width = b["Width"], let height = b["Height"] else { return false }
            return NSScreen.screens.contains { width >= $0.frame.width * 0.92 && height >= $0.frame.height * 0.85 }
        }
    }
    private var softKey = ""
    private var softArt: NSImage?
    // The blurred backdrop is drawn once per artwork instead of on every body evaluation.
    func soft(_ image: NSImage, _ key: String) -> NSImage {
        if softKey == key, let s = softArt { return s }
        let small = NSImage(size: NSSize(width: 24, height: 24))
        small.lockFocus()
        image.draw(in: NSRect(x: 0, y: 0, width: 24, height: 24))
        small.unlockFocus()
        softKey = key
        softArt = small
        return small
    }
    @objc private func occlusionChanged() {
        let coveredNow = Live.desktopHidden()
        if coveredNow != covered { covered = coveredNow }
    }
    var born = Date()
    func sync(_ m: Model) {
        occlusionChanged()
        if covered && Date().timeIntervalSince(born) > 1200 {
            born = Date()
            frames = []
            windows.forEach { $0.orderOut(nil); $0.contentView = nil }
            windows = []
        }
        let d = UserDefaults.standard
        let live = d.bool(forKey: "wall") && d.string(forKey: "wallMode") == "live"
        let on = live || d.bool(forKey: "wallRain") || d.bool(forKey: "lyrics")
        let now = on ? NSScreen.screens.map { $0.frame } : []
        if now != frames {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
            windows.forEach { $0.orderOut(nil) }
            frames = now
            windows = now.map { f in
                let win = FullScreenWindow(contentRect: f, styleMask: .borderless, backing: .buffered, defer: false)
                win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
                win.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
                win.ignoresMouseEvents = true
                win.isOpaque = false
                win.backgroundColor = .clear
                win.isReleasedWhenClosed = false
                let host = NSHostingView(rootView: LiveWall(m: m))
                host.sizingOptions = []
                win.contentView = host
                win.setFrame(f, display: true)
                win.orderFront(nil)
                NotificationCenter.default.addObserver(self, selector: #selector(occlusionChanged),
                    name: NSWindow.didChangeOcclusionStateNotification, object: win)
                return win
            }
            occlusionChanged()
        }
        let auto = d.object(forKey: "wallAuto") as? Bool ?? true
        if on, let art = m.art, m.artKey != m.wallShown, auto || m.wallArt == nil {
            m.wallArt = art
            m.wallShown = m.artKey
        }
    }
}

struct WallRain: View {
    @AppStorage("wxRain") var rain = true
    @AppStorage("wxStorm") var storm = false
    @AppStorage("wxSnow") var snow = false
    @AppStorage("wxBlizzard") var blizzard = false
    @AppStorage("wxSun") var sun = false
    @AppStorage("wxSunset") var sunset = false
    @AppStorage("wxFog") var fog = false
    @AppStorage("rainClear") var clarity = 0.7
    @AppStorage("low") var low = false

    var body: some View {
        ZStack {
            if wallMetal {
                MetalRainView { m in
                    m.shine = false
                    m.fps = low ? 10 : 30
                    m.onFrame = { size in items(size, Date()) }
                }
                .allowsHitTesting(false)
            } else {
                TimelineView(.animation(minimumInterval: Live.shared.covered ? 0.5 : (low ? 0.1 : 1.0 / 30))) { frame in
                    Canvas { c, size in
                        draw(c, size, CGFloat(frame.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600)))
                    }
                }
            }
            if sunset || sun || storm || fog {
                TimelineView(.animation(minimumInterval: low ? 0.1 : 1.0 / 30)) { frame in
                    Canvas { c, size in
                        let t = CGFloat(frame.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600))
                        drawSky(c, size, t)
                        drawFlash(c, size, t)
                    }
                }
            }
        }
    }

    func oval(_ x: CGFloat, _ y: CGFloat, _ rx: CGFloat, _ ry: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: x - rx, y: y - ry, width: rx * 2, height: ry * 2))
    }

    // Sky effects for the Canvas layer that sits above the Metal rain.
    func drawSky(_ c: GraphicsContext, _ size: CGSize, _ t: CGFloat) {
        let w: CGFloat = size.width
        let h: CGFloat = size.height
        let all = Path(CGRect(origin: .zero, size: size))
        if sunset {
            c.fill(all, with: .linearGradient(Gradient(colors: [Color.purple.opacity(0.2), Color.orange.opacity(0.3)]), startPoint: .zero, endPoint: CGPoint(x: 0, y: h)))
        }
        if sun {
            var light = c
            light.blendMode = .plusLighter
            light.addFilter(.blur(radius: 30))
            for i in 0..<6 {
                let sway: CGFloat = sin(t * 0.15 + CGFloat(i)) * 80
                let end: CGFloat = CGFloat(i) * w / 5 + sway
                var ray = Path()
                ray.move(to: CGPoint(x: w * 0.85, y: -40))
                ray.addLine(to: CGPoint(x: end - 70, y: h))
                ray.addLine(to: CGPoint(x: end + 70, y: h))
                ray.closeSubpath()
                light.fill(ray, with: .color(Color.yellow.opacity(0.07)))
            }
        }
        if storm || fog {
            var cloud = c
            cloud.addFilter(.blur(radius: 50))
            for i in 0..<9 {
                let x: CGFloat = (noise(i) * w + t * (8 + noise(i + 1) * 14)).truncatingRemainder(dividingBy: w + 500) - 250
                let y: CGFloat = storm ? noise(i + 2) * h * 0.25 : noise(i + 2) * h
                cloud.fill(oval(x, y, 240, 80), with: .color(storm ? Color.black.opacity(0.35) : Color.white.opacity(0.14)))
            }
        }
    }

    // The lightning strike, drawn above the rain.
    func drawFlash(_ c: GraphicsContext, _ size: CGSize, _ t: CGFloat) {
        guard storm else { return }
        let w: CGFloat = size.width
        let h: CGFloat = size.height
        let all = Path(CGRect(origin: .zero, size: size))
        // one soft strike roughly every 11 seconds
        let phase: CGFloat = t.truncatingRemainder(dividingBy: 11)
        if phase > 9 && phase < 10 {
            c.fill(all, with: .color(.black.opacity(Double(phase - 9) * 0.25)))
        }
        if phase >= 10 && phase < 10.8 {
            let fade: Double = Double(10.8 - phase) / 0.8
            let strike: Int = Int(t / 11)
            var x: CGFloat = w * (0.15 + noise(strike) * 0.7)
            var glow = c
            glow.blendMode = .plusLighter
            glow.fill(all, with: .radialGradient(Gradient(colors: [Color.white.opacity(0.35 * fade), .clear]), center: CGPoint(x: x, y: 0), startRadius: 0, endRadius: w * 0.8))
            var bolt = Path()
            bolt.move(to: CGPoint(x: x, y: 0))
            for step in 1...10 {
                x += (noise(strike * 13 + step) - 0.5) * 90
                bolt.addLine(to: CGPoint(x: x, y: CGFloat(step) * h * 0.06))
            }
            glow.stroke(bolt, with: .color(.white.opacity(fade)), lineWidth: 2)
        }
    }

    // Canvas fallback for the falling rain and snow.
    func drawFall(_ c: GraphicsContext, _ size: CGSize, _ t: CGFloat) {
        let w: CGFloat = size.width
        let h: CGFloat = size.height
        let part: Int = low ? 3 : 1
        let follow = Pulse.shared.live && Pulse.on("musicWeather", false)
        if rain || storm {
            let energy: CGFloat = Pulse.shared.energy
            // calm songs drizzle, intense ones pour
            let density: CGFloat = follow ? 1.3 : 1
            let beat: Double = Pulse.shared.live && Pulse.on("vizRain") ? Double(Pulse.shared.bass) : 0
            let see: Double = (0.4 + clarity * 0.6) * (1 + beat * 0.5) * (follow ? 0.45 + Double(energy) : 1)
            let slant: CGFloat = storm ? 0.3 : 0.08
            // three depths: far rain is short, faint and slow; near rain is long and fast
            for layer in 0..<3 {
                let near = CGFloat(layer)
                let base: Int = [170, 90, 35][layer] * (storm ? 2 : 1) / part
                let count: Int = Int(CGFloat(base) * density)
                let length: CGFloat = 12 + near * 16
                let speed: CGFloat = 500 + near * 350
                var path = Path()
                for n in 0..<count {
                    let id = n + layer * 1000
                    let y = (noise(id + 200) * (h + 80) + t * speed * (0.85 + noise(id) * 0.3)).truncatingRemainder(dividingBy: h + 80) - 40
                    let x = noise(id + 7) * (w + h * slant) - y * slant
                    path.move(to: CGPoint(x: x, y: y))
                    path.addLine(to: CGPoint(x: x - length * slant, y: y + length))
                }
                c.stroke(path, with: .color(Art.tint.opacity((0.09 + Double(layer) * 0.07) * see)),
                         style: StrokeStyle(lineWidth: 0.6 + near * 0.5, lineCap: .round))
            }
            // lightning on a heavy hit, only in intense passages and only if switched on
            let since = Date().timeIntervalSince(Pulse.shared.strike)
            if follow && energy > 0.65 && since < 0.35 && Pulse.on("musicLightning", false) {
                c.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(red: 0.75, green: 0.83, blue: 1).opacity(0.16 * (1 - since / 0.35))))
            }
            // water on the glass: clear beads, plus a few that run and leave a trail
            func bead(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) {
                let box = CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2.25)
                let shape = Path(ellipseIn: box)
                c.fill(Path(ellipseIn: box.offsetBy(dx: 0.5, dy: r * 0.35)), with: .color(.black.opacity(0.22 * see)))
                c.fill(shape, with: .linearGradient(Gradient(colors: [.black.opacity(0.28 * see), .white.opacity(0.03), .white.opacity(0.38 * see)]),
                       startPoint: CGPoint(x: x, y: box.minY), endPoint: CGPoint(x: x, y: box.maxY)))
                c.fill(Path(ellipseIn: CGRect(x: x - r * 0.45, y: y - r * 0.55, width: r * 0.42, height: r * 0.34)), with: .color(.white.opacity(0.85 * see)))
            }
            for n in 0..<(90 / part) {
                let size = noise(n + 640)
                bead(noise(n + 600) * w, noise(n + 620) * h, 1 + size * size * 4)
            }
            for n in 0..<(9 / part) {
                let period: CGFloat = 7 + noise(n + 700) * 9
                let p = (t / period + noise(n + 710)).truncatingRemainder(dividingBy: 1)
                // hesitate, then slide, the way real drops stick and release
                let fall = p * p * (h + 60) + sin(p * 40) * 4
                let x0 = noise(n + 720) * w
                var trail = Path()
                trail.move(to: CGPoint(x: x0, y: max(0, fall - 90)))
                var yy = max(0, fall - 90)
                while yy < fall {
                    yy += 9
                    trail.addLine(to: CGPoint(x: x0 + sin(yy / 23 + CGFloat(n)) * 2.5, y: min(yy, fall)))
                }
                c.stroke(trail, with: .color(.white.opacity(0.13 * see)), style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
                bead(x0 + sin(fall / 23 + CGFloat(n)) * 2.5, fall, 3.5 + noise(n + 730) * 2.5)
            }
        }
        if snow || blizzard {
            let count: Int = (blizzard ? 600 : 250) / part
            let wind: CGFloat = blizzard ? 220 : 15
            for i in 0..<count {
                let depth: CGFloat = 0.3 + noise(i + 11) * 0.7
                let y: CGFloat = (noise(i + 300) * h + t * 70 * depth).truncatingRemainder(dividingBy: h)
                let drift: CGFloat = t * wind * depth + sin(t * depth + CGFloat(i)) * 20
                let x: CGFloat = (noise(i + 400) * w + drift).truncatingRemainder(dividingBy: w)
                c.fill(oval(x, y, depth * 3, depth * 3), with: .color(.white.opacity(Double(depth) * 0.85)))
            }
        }
    }

    func draw(_ c: GraphicsContext, _ size: CGSize, _ t: CGFloat) {
        drawSky(c, size, t)
        drawFall(c, size, t)
        drawFlash(c, size, t)
    }

    // Streaks and snowflakes as instances for the Metal layer.
    func items(_ size: CGSize, _ date: Date) -> [RainInst] {
        let t = CGFloat(date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600))
        let w: CGFloat = size.width
        let h: CGFloat = size.height
        let part: Int = low ? 3 : 1
        var out: [RainInst] = []
        if rain || storm {
            let count: Int = (storm ? 420 : 220) / part
            for i in 0..<count {
                let y: CGFloat = (noise(i + 200) * h + t * (600 + noise(i) * 400)).truncatingRemainder(dividingBy: h)
                let x: CGFloat = noise(i) * w
                out.append(RainInst(CGPoint(x: x, y: y), CGPoint(x: -(storm ? 7 : 3), y: 22), (1.2 + CGFloat(clarity)) / 2, 3, 0.06 + clarity * 0.34))
            }
        }
        if snow || blizzard {
            let count: Int = (blizzard ? 600 : 250) / part
            let wind: CGFloat = blizzard ? 220 : 15
            for i in 0..<count {
                let depth: CGFloat = 0.3 + noise(i + 11) * 0.7
                let y: CGFloat = (noise(i + 300) * h + t * 70 * depth).truncatingRemainder(dividingBy: h)
                let drift: CGFloat = t * wind * depth + sin(t * depth + CGFloat(i)) * 20
                let x: CGFloat = (noise(i + 400) * w + drift).truncatingRemainder(dividingBy: w)
                out.append(RainInst(CGPoint(x: x, y: y), .zero, depth * 3, 4, depth * 0.85))
            }
        }
        return out
    }
}

struct Water { var x: CGFloat; var y: CGFloat; var r: CGFloat; var vx: CGFloat = 0; var vy: CGFloat = 0; var off = false }

final class ArtSim {
    var drops: [Water] = []
    var last = Date()
    func step(_ now: Date, _ side: CGFloat, _ floor: CGFloat, _ mouse: CGPoint) {
        let d = UserDefaults.standard
        func on(_ key: String) -> Bool { d.object(forKey: key) as? Bool ?? true }
        let dt = CGFloat(min(0.05, max(0, now.timeIntervalSince(last))))
        last = now
        let amount = CGFloat(d.object(forKey: "artAmount") as? Double ?? 0.5)
        let wind = CGFloat(d.object(forKey: "artWind") as? Double ?? 0)
        let limit = d.bool(forKey: "low") ? 80 : 220
        let surface = Path(roundedRect: CGRect(x: 0, y: 0, width: side, height: side), cornerRadius: 24)
        if drops.count < limit && CGFloat.random(in: 0...1) < 0.15 + amount * 0.8 {
            drops.append(Water(x: CGFloat.random(in: 0...side), y: CGFloat.random(in: 0...side), r: CGFloat.random(in: 1.2...3.5)))
        }
        var left: [Water] = []
        for i in drops.indices {
            var w = drops[i]
            let dx = w.x - mouse.x
            let dy = w.y - mouse.y
            let far = max(1, hypot(dx, dy))
            if on("cursorFx") && far < 40 {
                w.vx += dx / far * (40 - far) * 12 * dt
                w.vy += dy / far * (40 - far) * 12 * dt
            }
            if w.off {
                w.vy += 900 * dt
                w.vx += wind * 120 * dt
            } else if w.r > 4 {
                w.vy += (w.r - 3.5) * 60 * dt
                w.vx += (CGFloat.random(in: -60...60) + wind * 40) * dt
                w.vx *= 0.92
                w.vy *= 0.97
                // leave a small bead behind, so the trail is real water
                if on("artTrail") && w.vy > 20 && CGFloat.random(in: 0...1) < 0.12 {
                    left.append(Water(x: w.x, y: w.y - w.r * 2, r: 1.2))
                    w.r = max(1, sqrt(w.r * w.r - 1.44))
                }
            } else {
                w.r += CGFloat.random(in: 0...0.3) * (0.3 + amount) * dt
                w.vx *= 0.9
                w.vy *= 0.9
            }
            w.x += w.vx * dt
            w.y += w.vy * dt
            if !w.off && !surface.contains(CGPoint(x: w.x, y: w.y)) {
                if on("artDrip") && w.y > side / 2 && w.r < 4.2 {
                    w.x = min(side - 4, max(4, w.x))
                    w.y = min(side - 2, w.y)
                    w.vx = 0
                    w.vy = 0
                    w.r += CGFloat.random(in: 0.8...2.6) * dt
                } else {
                    w.off = true
                    w.vy = max(w.vy, 40)
                }
            }
            drops[i] = w
        }
        drops += left
        if on("artMerge") {
            var i = 0
            while i < drops.count {
                var j = i + 1
                while j < drops.count {
                    let a = drops[i]
                    let b = drops[j]
                    let touch = (a.r + b.r) * 0.8
                    if !a.off && !b.off && abs(a.x - b.x) < touch && abs(a.y - b.y) < touch {
                        drops[i].r = min(8, sqrt(a.r * a.r + b.r * b.r))
                        drops.remove(at: j)
                    } else {
                        j += 1
                    }
                }
                i += 1
            }
        }
        drops.removeAll { $0.y > floor || $0.x < -200 || $0.x > side + 200 || (!on("artDrip") && $0.off) }
    }
}

struct ArtRain: View {
    var art: NSImage
    var side: CGFloat
    var screen: CGSize
    var lift: CGFloat = 0
    @Keep var sim = ArtSim()
    @AppStorage("low") var low = false
    @AppStorage("artRefract") var refract = true

    func mouse(_ date: Date, _ height: CGFloat) -> CGPoint {
        let left: CGFloat = (screen.width - side) / 2
        let top: CGFloat = (screen.height - side) / 2 - lift
        let display = NSScreen.screens.first { $0.frame.size == screen }?.frame ?? .zero
        let m = NSEvent.mouseLocation
        return CGPoint(x: m.x - display.minX - left, y: display.maxY - m.y - top)
    }

    // Water drops as instances for the Metal layer, after stepping the simulation.
    func items(_ size: CGSize, _ date: Date) -> [RainInst] {
        sim.step(date, side, size.height, mouse(date, size.height))
        var out: [RainInst] = []
        for w in sim.drops {
            out.append(RainInst(CGPoint(x: w.x, y: w.y), CGPoint(x: w.x / side, y: w.y / side), w.r, 5, 0, refract && !w.off ? 1 : 0, 1.4 * side))
        }
        return out
    }

    var body: some View {
        Group {
            if wallMetal {
                MetalRainView { m in
                    m.shine = true
                    m.fps = low ? 10 : 30
                    m.setArt(art)
                    m.onFrame = { size in items(size, Date()) }
                }
            } else {
                TimelineView(.animation(minimumInterval: Live.shared.covered ? 0.5 : (low ? 0.1 : 1.0 / 30))) { frame in
                    Canvas { c, size in
                        sim.step(frame.date, side, size.height, mouse(frame.date, size.height))
                        for w in sim.drops {
                            let box = CGRect(x: w.x - w.r, y: w.y - w.r, width: w.r * 2, height: w.r * (w.off ? 3 : 2.2))
                            let shape = Path(ellipseIn: box)
                            c.fill(Path(ellipseIn: box.offsetBy(dx: 1, dy: 2)), with: .color(.black.opacity(0.12)))
                            if refract && !w.off {
                                var lens = c
                                lens.clip(to: shape)
                                lens.translateBy(x: w.x, y: w.y)
                                lens.scaleBy(x: 1.4, y: 1.4)
                                lens.draw(Image(nsImage: art), in: CGRect(x: -w.x, y: -w.y, width: side, height: side))
                            }
                            c.stroke(shape, with: .color(.white.opacity(0.25)), lineWidth: 0.6)
                            c.fill(shape, with: .linearGradient(Gradient(colors: [.black.opacity(0.12), .clear, .white.opacity(0.22)]),
                                startPoint: CGPoint(x: w.x, y: box.minY), endPoint: CGPoint(x: w.x, y: box.maxY)))
                            c.fill(Path(ellipseIn: CGRect(x: w.x - w.r * 0.5, y: w.y - w.r * 0.65, width: w.r * 0.5, height: w.r * 0.4)), with: .color(.white.opacity(0.9)))
                        }
                    }
                }
            }
        }
        // same top-left corner as the cover, with room below for drips
        .frame(width: side, height: (screen.height + side) / 2 + lift)
        .allowsHitTesting(false)
    }
}

struct Line { var at: Double; var text: String }

final class Lyrics: ObservableObject {
    static let shared = Lyrics()
    @Published var lines: [Line] = []
    @Published var synced = false
    @Published var note = ""
    var length: Double = 0
    var key = ""
    var base: Double = 0
    var read = Date.distantPast
    var playing = false
    var panels: [NSPanel] = []
    var layout = ""
    var position: Double { base + (playing ? Date().timeIntervalSince(read) : 0) }

    static func side(_ h: CGFloat) -> CGFloat {
        h * 0.31 * CGFloat(UserDefaults.standard.object(forKey: "artScale") as? Double ?? 1)
    }
    func tick(_ m: Model) {
        let d = UserDefaults.standard
        let on = d.bool(forKey: "lyrics")
        let d2 = UserDefaults.standard
        let poster = d2.bool(forKey: "wall") && d2.string(forKey: "wallMode") == "live" && (d2.object(forKey: "playerCard") as? Bool ?? true)
        controls(m, on || poster)
        guard on, let p = m.player else { return }
        if playing != m.playing || Date().timeIntervalSince(read) > (Live.shared.covered && !d.bool(forKey: "pinned") ? 15 : 2) {
            if let text = m.run("tell application \"\(p)\" to return (player position as text)")?.stringValue,
               let value = Double(text.replacingOccurrences(of: ",", with: ".")) {
                base = value
                read = Date()
            }
            playing = m.playing
        }
        if key != m.title + "|" + m.artist { fetch(m, p) }
    }
    func fetch(_ m: Model, _ p: String) {
        let wanted = m.title + "|" + m.artist
        key = wanted
        lines = []
        note = "Looking for lyrics"
        read = .distantPast
        var length = Double(m.run("tell application \"\(p)\" to return ((duration of current track) as text)")?.stringValue?.replacingOccurrences(of: ",", with: ".") ?? "") ?? 0
        if p == "Spotify" { length /= 1000 }
        var parts = URLComponents(string: "https://lrclib.net/api/search")!
        parts.queryItems = [URLQueryItem(name: "track_name", value: m.title), URLQueryItem(name: "artist_name", value: m.artist)]
        var request = URLRequest(url: parts.url!)
        request.setValue("Perch (personal project)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { data, _, error in
            let list = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] } ?? []
            // only trust entries whose length matches this edit of the song
            func gap(_ e: [String: Any]) -> Double { abs((e["duration"] as? Double ?? 0) - length) }
            let ranked = list.sorted { gap($0) < gap($1) }
            let close = ranked.filter { gap($0) < 16 }
            let timed = close.compactMap { $0["syncedLyrics"] as? String }.first { !$0.isEmpty }
            let plain = ranked.compactMap { $0["plainLyrics"] as? String }.first { !$0.isEmpty }
            DispatchQueue.main.async {
                if self.key != wanted { return }
                self.length = length
                if let timed = timed {
                    self.lines = timed.components(separatedBy: "\n").compactMap { row -> Line? in
                        let pieces = row.dropFirst().split(separator: "]", maxSplits: 1, omittingEmptySubsequences: false)
                        if pieces.count != 2 { return nil }
                        let time = pieces[0].split(separator: ":")
                        guard time.count == 2, let mins = Double(time[0]), let sec = Double(time[1]) else { return nil }
                        let words = pieces[1].trimmingCharacters(in: .whitespaces)
                        return Line(at: mins * 60 + sec, text: words.isEmpty ? "♪" : words)
                    }
                    self.synced = true
                    self.note = ""
                } else if let plain = plain {
                    self.lines = plain.components(separatedBy: "\n").filter { !$0.isEmpty }.map { Line(at: 0, text: $0) }
                    self.synced = false
                    self.note = "Not time-synced, so this follows roughly"
                } else {
                    self.note = error == nil ? "No lyrics found" : "Couldn't reach the lyrics service"
                    if error != nil { self.key = "" }
                }
            }
        }.resume()
    }
    // clickable buttons need their own panel: the wallpaper window ignores the mouse
    func controls(_ m: Model, _ on: Bool) {
        let frames = on ? NSScreen.screens.map { $0.frame } : []
        let words = UserDefaults.standard.bool(forKey: "lyrics") && !Lyrics.shared.lines.isEmpty
        let now = "\(frames) \(Lyrics.side(1000)) \(words)"
        if now == layout { return }
        layout = now
        panels.forEach { $0.orderOut(nil) }
        panels = frames.map { f in
            // below the cover: near the top with lyrics, around the centre without
            let scale = CGFloat(UserDefaults.standard.object(forKey: "artScale") as? Double ?? 1)
            let bottom = words ? f.height * 0.08 + Lyrics.side(f.height) : f.height * (0.5 + 0.23 * scale)
            let y = f.maxY - bottom - 140
            let cardWidth = max(260, words ? Lyrics.side(f.height) : f.height * 0.46 * scale)
            let panel = NSPanel(contentRect: NSRect(x: f.midX - cardWidth / 2, y: y, width: cardWidth, height: 126), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hidesOnDeactivate = false
            panel.contentView = FirstMouseHost(rootView: LyricControls(m: m, width: cardWidth))
            panel.orderFront(nil)
            return panel
        }
    }
}

final class FirstMouseHost<V: View>: NSHostingView<V> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct LyricControls: View {
    @ObservedObject var m: Model
    var width: CGFloat = 320
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        VStack(spacing: 6) {
            Text(m.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
            Text(m.artist).font(.system(size: 12)).opacity(0.65).lineLimit(1)
            ProgressRow(m: m, onDesktop: true)
            HStack(spacing: 30) {
                GlassButton(name: "backward.fill", art: nil) { m.send("previous track") }
                GlassButton(name: m.playing ? "pause.fill" : "play.fill", art: nil) { m.send("playpause") }.scaleEffect(1.2)
                GlassButton(name: "forward.fill", art: nil) { m.send("next track") }
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 10)
        .frame(width: width, height: 126)
        .overlay(alignment: .topTrailing) {
            if Pulse.on("viz", false) && Pulse.on("vizBars") {
                Spectrum(color: m.tone, bars: 11).frame(width: 48, height: 24).padding(14).opacity(m.playing ? 1 : 0.35)
            }
        }
        .background(ZStack {
            Frost(radius: 24)
            LinearGradient(colors: [.white.opacity(0.14), .white.opacity(0.02), .white.opacity(0.07)], startPoint: .topLeading, endPoint: .bottomTrailing)
            shape.strokeBorder(Glass.rim)
        }.clipShape(shape))
        .foregroundColor(.white)
        .environment(\.colorScheme, .dark)
    }
}

struct KaraokeLine: View {
    var text: String
    var start: Double
    var next: Double
    var size: CGFloat
    var body: some View {
        TimelineView(.animation(minimumInterval: Live.shared.covered ? 1 : 1.0 / 20)) { _ in
            glow(Lyrics.shared.position + 0.2 - start)
        }
    }
    func glow(_ elapsed: Double) -> Text {
        let words = text.split(separator: " ").map(String.init)
        let letters = Double(max(1, words.reduce(0) { $0 + $1.count + 1 }))
        // roughly how long the line takes to sing, never longer than the gap
        let length = max(0.6, min((next - start) * 0.92, letters * 0.085 + 0.4))
        var done = 0.0
        var result = Text("")
        for (i, word) in words.enumerated() {
            let share = Double(word.count + 1) / letters * length
            let p = min(1, max(0, (elapsed - done) / share))
            let soft = p * p * (3 - 2 * p)
            let lift = CGFloat(sin(p * Double.pi)) * size * 0.09
            let piece = Text(i == words.count - 1 ? word : word + " ")
                .foregroundColor(.white.opacity(0.32 + 0.68 * soft))
                .baselineOffset(lift)
            result = result + piece
            done += share
        }
        return result
    }
}

struct LyricsView: View {
    @ObservedObject var store = Lyrics.shared
    @AppStorage("autoSync") var autoSync = true
    @AppStorage("lineGlow") var highlight = true
    @AppStorage("lyricAnim") var animate = true
    @AppStorage("lyricSize") var size = 24.0
    @AppStorage("lyricAlpha") var alpha = 1.0
    @AppStorage("lyricWords") var byWord = true

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let follow = store.synced && autoSync
            let current = follow ? (store.lines.lastIndex(where: { $0.at <= store.position + 0.2 }) ?? -1) : -1
            let guess = !store.synced && autoSync && store.length > 0
                ? min(store.lines.count - 1, Int(store.position / store.length * Double(store.lines.count))) : current
            let first = max(0, guess - 1)
            let last = min(store.lines.count, first + 5)
            VStack(spacing: CGFloat(size) * 0.55) {
                if !store.note.isEmpty {
                    Text(store.note).font(.system(size: 13)).opacity(0.5)
                }
                ForEach(first..<max(first, last), id: \.self) { i in
                    if i < store.lines.count {
                        let active = i == current && highlight
                        Group {
                            if active && byWord && animate {
                                KaraokeLine(text: store.lines[i].text, start: store.lines[i].at,
                                    next: i + 1 < store.lines.count ? store.lines[i + 1].at : store.lines[i].at + 5, size: CGFloat(size))
                            } else {
                                Text(store.lines[i].text)
                            }
                        }
                            .font(.system(size: CGFloat(size), weight: active ? .bold : .medium))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .opacity(active ? 1 : (follow ? (i < current ? 0.25 : 0.45) : 0.7))
                            .shadow(color: .black.opacity(0.7), radius: 6, y: 2)
                            .transition(.identity)
                    }
                }
            }
            .frame(maxWidth: 800)
            .padding(.horizontal, 40)
            .opacity(alpha)
            .animation(animate ? .spring(response: 0.6, dampingFraction: 0.85) : nil, value: current)
        }
    }
}

// listens to the Mac's audio output; nothing is recorded or sent anywhere
final class Pulse: NSObject, ObservableObject, SCStreamOutput, SCStreamDelegate {
    static let shared = Pulse()
    static let count = 40
    var bands = [CGFloat](repeating: 0, count: Pulse.count)
    var bass: CGFloat = 0
    var energy: CGFloat = 0.3 // slow: how intense the music has been lately
    var strike = Date.distantPast // last big bass hit
    private var peaks = [Float](repeating: 0.004, count: 40)
    private var average: CGFloat = 0
    private var hits: CGFloat = 0
    private var loudest: Float = 0.02
    var live = false
    @Published var status = "Off"
    private var active: SCStream?
    private var busy = false
    private var retryAfter = Date.distantPast
    private var peak: Float = 0.001
    private let queue = DispatchQueue(label: "perch.audio")
    private var traced: Set<String> = []
    func trace(_ text: String) {
        DispatchQueue.main.async {
            if !self.traced.insert(text).inserted { return }
            let path = NSHomeDirectory() + "/perch-audio.log"
            let old = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            try? (old + text + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    static func on(_ key: String, _ fallback: Bool = true) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? fallback
    }
    func say(_ text: String) { DispatchQueue.main.async { if self.status != text { self.status = text } } }

    func sync(_ want: Bool) {
        trace("asked to listen: \(want), permission: \(CGPreflightScreenCaptureAccess())")
        if busy { return }
        if !want {
            if let running = active {
                active = nil
                live = false
                running.stopCapture { _ in }
                say("Paused")
            }
            return
        }
        if active != nil || Date() < retryAfter { return }
        if !CGPreflightScreenCaptureAccess() {
            if !UserDefaults.standard.bool(forKey: "vizAsked") {
                UserDefaults.standard.set(true, forKey: "vizAsked")
                _ = CGRequestScreenCaptureAccess()
            }
            say("Allow Perch under Privacy & Security, Screen & System Audio Recording, then reopen it")
            return
        }
        busy = true
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                if let display = content.displays.first {
                    let setup = SCStreamConfiguration()
                    setup.capturesAudio = true
                    setup.excludesCurrentProcessAudio = true
                    setup.sampleRate = 48000
                    setup.channelCount = 1
                    setup.width = 2
                    setup.height = 2
                    setup.minimumFrameInterval = CMTime(value: 1, timescale: 1)
                    let made = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: setup, delegate: self)
                    try made.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
                    try made.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
                    try await made.startCapture()
                    trace("capture started")
                    DispatchQueue.main.async { self.active = made; self.live = true; self.busy = false }
                    say("Listening")
                } else {
                    DispatchQueue.main.async { self.busy = false }
                }
            } catch {
                trace("capture failed: \(error)")
                say("Audio capture failed: \(error.localizedDescription)")
                DispatchQueue.main.async { self.busy = false; self.retryAfter = Date().addingTimeInterval(30) }
            }
        }
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        trace("capture stopped: \(error)")
        DispatchQueue.main.async { self.active = nil; self.live = false; self.retryAfter = Date().addingTimeInterval(10) }
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        trace("audio is arriving")
        do { try buffer.withAudioBufferList { list, _ in
            guard let first = list.first, let raw = first.mData else { return }
            let n = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            if n > 0 { self.analyze(raw.assumingMemoryBound(to: Float.self), n) }
        } } catch { trace("could not read audio: \(error)") }
    }
    // Goertzel filters: the loudness at 40 pitches from 50 Hz to 12 kHz
    private func analyze(_ x: UnsafeMutablePointer<Float>, _ n: Int) {
        var power = [Float](repeating: 0, count: Pulse.count)
        for k in 0..<Pulse.count {
            let pitch: Float = 50 * pow(240, Float(k) / Float(Pulse.count - 1))
            let c: Float = 2 * cos(2 * Float.pi * pitch / 48000)
            var a: Float = 0
            var b: Float = 0
            for i in 0..<n {
                let next = x[i] + c * a - b
                b = a
                a = next
            }
            let tilt: Float = 1 + Float(k) / 10
            power[k] = sqrt(max(0, a * a + b * b - c * a * b)) / Float(n) * tilt
        }
        peak = max(power.max() ?? 0, peak * 0.995, 0.004)
        var levels = [CGFloat](repeating: 0, count: Pulse.count)
        for k in 0..<Pulse.count {
            peaks[k] = max(power[k], peaks[k] * 0.997, 0.002)
            let own = power[k] / peaks[k]
            let whole = power[k] / peak
            // silence stays flat instead of being boosted into noise
            levels[k] = peak <= 0.0041 ? 0 : CGFloat(pow(own * 0.55 + whole * 0.45, 1.5))
        }
        var sum: Float = 0
        for i in 0..<n { sum += x[i] * x[i] }
        let rms = sqrt(sum / Float(n))
        loudest = max(rms, loudest * 0.9995, 0.02)
        let loud = CGFloat(rms / loudest)
        let seconds = CGFloat(n) / 48000
        DispatchQueue.main.async {
            for k in 0..<Pulse.count {
                // jump up with the beat, fall back gently
                let old = self.bands[k]
                self.bands[k] = levels[k] > old ? old + (levels[k] - old) * 0.65 : old * 0.88
            }
            self.bass = self.bands[0..<7].reduce(0, +) / 7
            self.hits *= 1 - min(1, seconds / 6)
            if self.bass > 0.55 && self.bass > self.average * 1.4 && Date().timeIntervalSince(self.strike) > 0.3 {
                self.hits += 1
                self.strike = Date()
            }
            self.average += (self.bass - self.average) * min(1, seconds * 2)
            let now = min(1, max(0, (loud - 0.35) * 0.9 + self.hits / 14))
            self.energy += (now - self.energy) * min(1, seconds / 4)
        }
    }
}

struct Spectrum: View {
    var color: Color
    var bars: Int
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { frame in
            Canvas { c, size in
                _ = frame.date
                let step = size.width / CGFloat(bars)
                for i in 0..<bars {
                    // bass in the middle, treble toward both ends
                    let from = abs(CGFloat(i) - CGFloat(bars - 1) / 2) / (CGFloat(bars) / 2)
                    let level = Pulse.shared.bands[min(Pulse.count - 1, Int(from * CGFloat(Pulse.count)))]
                    let h = max(step * 0.5, level * size.height)
                    let box = CGRect(x: CGFloat(i) * step + step * 0.22, y: (size.height - h) / 2, width: step * 0.56, height: h)
                    c.fill(Path(roundedRect: box, cornerRadius: step * 0.28), with: .color(color.opacity(0.35 + Double(level) * 0.6)))
                }
            }
        }
    }
}

struct BeatRim: View {
    var color: Color
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: Live.shared.covered)) { _ in
            let b = Pulse.shared.live && Pulse.on("vizPulse") ? Pulse.shared.bass : 0
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(color.opacity(Double(b) * 0.9), lineWidth: 1 + b * 3)
                .shadow(color: color.opacity(Double(b)), radius: b * 34)
                .scaleEffect(1 + b * 0.018)
        }
        .allowsHitTesting(false)
    }
}

enum Art {
    static var cache: [String: (NSImage, NSImage)] = [:]
    static let context = CIContext()
    static var tint = Color(red: 0.82, green: 0.9, blue: 1)
    // blur once per song and reuse it, so moving it costs almost nothing
    static func blurred(_ art: NSImage, _ key: String, _ pixels: CGFloat, _ radius: Double) -> NSImage {
        let id = "\(ObjectIdentifier(art))|\(pixels)|\(radius)"
        if let hit = cache[id], hit.0 === art { return hit.1 }
        guard let cg = art.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return art }
        let scale = pixels / CGFloat(cg.width)
        let small = CIImage(cgImage: cg).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let soft = small.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: ["inputRadius": radius]).cropped(to: small.extent)
        guard let out = context.createCGImage(soft, from: small.extent) else { return art }
        let image = NSImage(cgImage: out, size: small.extent.size)
        if cache.count > 8 { cache.removeAll() }
        cache[id] = (art, image)
        return image
    }
}

struct Arrive: ViewModifier {
    var delay: Double
    @Keep var here = false
    func body(content: Content) -> some View {
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        content
            .opacity(here || still ? 1 : 0)
            .scaleEffect(here || still ? 1 : 0.95)
            .offset(y: here || still ? 0 : 12)
            .onAppear { withAnimation(.spring(response: 0.7, dampingFraction: 0.82).delay(delay)) { here = true } }
    }
}

// the cover becomes the room: a huge soft copy of itself, lit and shaded
struct Poster: View {
    var art: NSImage
    var key: String
    var colors: [Color]
    var size: CGSize
    var t: Double
    var shade: Double

    var body: some View {
        let side = max(size.width, size.height)
        ZStack {
            Image(nsImage: Art.blurred(art, key, 900, max(3, (UserDefaults.standard.object(forKey: "blur") as? Double ?? 24) * 0.55))).resizable().interpolation(.high)
                .frame(width: side, height: side)
                .scaleEffect(1.16 + 0.05 * sin(t / 23))
                .offset(x: sin(t / 31) * side * 0.025, y: cos(t / 27) * side * 0.018)
                .saturation(1.15)
                .contrast(1.12)
            LinearGradient(colors: [colors[0].opacity(0.55), .clear, colors[1].opacity(0.65)], startPoint: .topLeading, endPoint: .bottomTrailing)
            ForEach(0..<2, id: \.self) { i in
                let phase = t / (17 + Double(i) * 6) + Double(i) * 3
                RadialGradient(colors: [colors[i].opacity(0.5), .clear], center: .center, startRadius: 0, endRadius: side * 0.35)
                    .frame(width: side * 0.7, height: side * 0.7)
                    .offset(x: cos(phase) * side * 0.3, y: sin(phase) * side * 0.18)
                    
            }
            Color.black.opacity(shade)
            RadialGradient(colors: [.clear, .black.opacity(0.8)], center: .center, startRadius: side * 0.14, endRadius: side * 0.66)
            LinearGradient(colors: [.black.opacity(0.35), .clear, .clear, .black.opacity(0.6)], startPoint: .top, endPoint: .bottom)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }
}

struct LiveWall: View {
    @ObservedObject var m: Model
    @AppStorage("wallMove") var move = true
    @AppStorage("wallFade") var fade = true
    @AppStorage("wxArt") var artWater = false
    @AppStorage("paused") var paused = false
    @AppStorage("night") var night = true
    @AppStorage("dark") var dark = 0.7
    @AppStorage("fadeTime") var fadeTime = 1.2
    @AppStorage("wallRain") var rainOn = false
    @AppStorage("wall") var sync = false
    @AppStorage("wallMode") var mode = "static"
    @AppStorage("low") var low = false
    @ObservedObject var live = Live.shared
    @ObservedObject var pulse = Pulse.shared
    @ObservedObject var words = Lyrics.shared
    var tall: Bool { lyrics && !words.lines.isEmpty }
    @AppStorage("lyrics") var lyrics = false
    @AppStorage("artScale") var artScale = 1.0
    @AppStorage("bgDark") var bgDark = 0.55
    @AppStorage("backdrop") var backdrop = "poster"
    @AppStorage("wallClock") var clock = true
    @AppStorage("wxStorm") var storm = false
    func flash(_ t: Double) -> Double {
        let phase = t.truncatingRemainder(dividingBy: 3600).truncatingRemainder(dividingBy: 11)
        return storm && rainOn && !paused && phase >= 10 && phase < 10.8 ? (10.8 - phase) / 0.8 : 0
    }
    var showsArt: Bool { ((sync && mode == "live") || lyrics) && m.wallArt != nil }
    var body: some View {
        GeometryReader { g in
            ZStack {
                ((sync && mode == "live") || lyrics ? Color(white: 0.05) : Color.clear)
                if ((sync && mode == "live") || lyrics) && m.wallArt == nil {
                    ZStack {
                        RadialGradient(colors: [Color(red: 0.13, green: 0.15, blue: 0.2), Color(white: 0.04)], center: .center, startRadius: 0, endRadius: g.size.width * 0.6)
                        VStack(spacing: 10) {
                            Image(systemName: "music.note").font(.system(size: 44, weight: .light))
                            Text("Play something").font(.system(size: 17, weight: .medium))
                        }.foregroundColor(.white.opacity(0.45))
                    }.transition(.opacity)
                }
                if (sync && mode == "live") || lyrics, let art = m.wallArt {
                    let soft = live.soft(art, m.wallShown)
                    TimelineView(.animation(minimumInterval: 1.0 / 15, paused: !move || low || paused || live.covered)) { line in
                        let t = line.date.timeIntervalSinceReferenceDate
                        let side = max(g.size.width, g.size.height)
                        let cover: CGFloat = tall ? Lyrics.side(g.size.height) : g.size.height * 0.46 * CGFloat(artScale)
                        let lift: CGFloat = tall ? g.size.height * 0.42 - cover / 2 : 0
                        ZStack {
                            if backdrop == "poster" {
                                Poster(art: art, key: m.wallShown, colors: m.colors, size: g.size, t: t, shade: 0.14 + bgDark * 0.45 + (night ? dark * 0.25 : 0) + (lyrics ? 0.15 : 0))
                            } else {
                                Image(nsImage: soft).resizable().interpolation(.high)
                                    .frame(width: side * 1.5, height: side * 1.5)
                                    .rotationEffect(.degrees(t * 2))
                                Color.black.opacity(bgDark)
                            }
                            // soft halo of the cover's own light
                            Image(nsImage: Art.blurred(art, m.wallShown, 96, 12)).resizable()
                                .frame(width: cover * 1.5, height: cover * 1.5)
                                .mask(RadialGradient(colors: [.black, .clear], center: .center, startRadius: cover * 0.3, endRadius: cover * 0.75))
                                .opacity(0.5 + 0.1 * sin(t / 5))
                                .offset(y: -lift)
                            Image(nsImage: art).resizable()
                                .frame(width: cover, height: cover)
                                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(Glass.rim))
                                .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(Color(red: 0.75, green: 0.85, blue: 1).opacity(0.4 * flash(t))))
                                .shadow(color: .black.opacity(0.45), radius: 10, y: 8)
                                .shadow(color: .black.opacity(0.55), radius: 55, y: 34)
                                .overlay(alignment: .top) { if artWater && !paused { ArtRain(art: art, side: cover, screen: g.size, lift: lift) } }
                                .overlay(BeatRim(color: m.tone))
                                .modifier(Arrive(delay: 0.2))
                                .offset(y: (tall ? 0 : sin(t / 3) * 6) - lift)
                            if clock && !tall && backdrop == "poster" {
                                TimelineView(.everyMinute) { now in
                                    VStack(spacing: 0) {
                                        Text(now.date, format: .dateTime.weekday(.wide).month().day()).font(.system(size: 17, weight: .medium))
                                        Text(now.date, format: .dateTime.hour().minute()).font(.system(size: g.size.height * 0.1, weight: .semibold, design: .rounded))
                                    }
                                }
                                .foregroundStyle(LinearGradient(colors: [.white.opacity(0.95), m.tone.opacity(0.6)], startPoint: .top, endPoint: .bottom))
                                .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
                                .offset(y: -g.size.height * 0.34)
                                .modifier(Arrive(delay: 0.35))
                            }
                        }.frame(width: g.size.width, height: g.size.height)
                    }
                    .id(m.wallShown).transition(.opacity)
                }
            }
            .overlay {
                if night && !showsArt {
                    LinearGradient(colors: [Color(red: 0.01, green: 0.02, blue: 0.06).opacity(0.95), Color(red: 0.02, green: 0.05, blue: 0.1).opacity(0.8)], startPoint: .top, endPoint: .bottom)
                        .opacity(dark)
                }
            }
            .overlay { if rainOn && !paused { WallRain().transition(.opacity) } }
            .animation(.easeInOut(duration: 1.2), value: rainOn && !paused)
            .overlay(alignment: .top) {
                if tall {
                    LyricsView()
                        .padding(.top, g.size.height * 0.08 + Lyrics.side(g.size.height) + 158)
                        .frame(maxHeight: g.size.height - 40, alignment: .top)
                        .clipped()
                        .foregroundColor(.white)
                }
            }
            .clipped()
            .animation(fade ? .easeInOut(duration: fadeTime) : nil, value: m.wallShown)
        }.ignoresSafeArea()
    }
}

enum Glass {
    static let rim = LinearGradient(colors: [.white.opacity(0.24), .white.opacity(0.04), .white.opacity(0.1)], startPoint: .topLeading, endPoint: .bottomTrailing)
}

struct GlassSurface: View {
    var colors: [Color]
    var strength: Double
    var art: NSImage?
    @Keep var hover = false
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        ZStack {
            if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency { Color(white: 0.09) } else { Frost(radius: 24) }
            LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing).opacity(strength)
            Color.black.opacity(0.52)
            LinearGradient(colors: [.white.opacity(0.08), .clear], startPoint: .top, endPoint: .center)
            Effects(art: nil)
            shape.strokeBorder(Glass.rim)
            shape.fill(Color.white.opacity(hover ? 0.05 : 0))
        }
        .clipShape(shape)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.25), value: hover)
    }
}

struct DeskWidget: View {
    @ObservedObject var m: Model
    let kind: String
    @AppStorage("wBig") var big = false
    @AppStorage("wAlpha") var alpha = 0.3
    @AppStorage("adapt") var adapt = true
    var scale: CGFloat { big ? 1.4 : 1 }
    var body: some View {
        VStack(spacing: 8) {
            if kind == "clock" {
                Text(m.now, style: .time).font(.system(size: 34, weight: .light, design: .rounded))
                Text(m.now, style: .date).font(.system(size: 12))
            } else if kind == "system" {
                Label(m.battery, systemImage: "battery.75")
                Text("Up \(Int(ProcessInfo.processInfo.systemUptime / 3600)) hours")
                Text("\(ProcessInfo.processInfo.physicalMemory / 1_073_741_824) GB memory")
            } else {
                if let art = m.art {
                    Image(nsImage: art).resizable().frame(width: kind == "art" ? 160 : 70, height: kind == "art" ? 160 : 70)
                        .cornerRadius(12).id(m.artKey).transition(.opacity)
                }
                Text(m.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text(m.artist).font(.system(size: 11)).lineLimit(1).opacity(0.7)
                if kind == "music" {
                    HStack {
                        GlassButton(name: "backward.fill", art: m.art) { m.send("previous track") }
                        GlassButton(name: m.playing ? "pause.fill" : "play.fill", art: m.art) { m.send("playpause") }
                        GlassButton(name: "forward.fill", art: m.art) { m.send("next track") }
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 190, height: kind == "art" ? 230 : (kind == "music" || kind == "stats" ? 190 : 100))
        .background(GlassSurface(colors: adapt ? m.colors : [.black, .black], strength: alpha, art: m.art))
        .clipShape(RoundedRectangle(cornerRadius: 24))
        .scaleEffect(scale)
        .frame(width: 190 * scale, height: (kind == "art" ? 230 : (kind == "music" || kind == "stats" ? 190 : 100)) * scale)
        .foregroundColor(.white)
        .environment(\.colorScheme, .dark)
        .animation(.easeInOut(duration: 1), value: m.artKey)
    }
}

struct StatsWidget: View {
    @ObservedObject var m: Model
    @Keep var cpu: [Double] = []
    @Keep var ram: [Double] = []
    @Keep var lastBusy: Double = 0
    @Keep var lastAll: Double = 0
    let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    func sample() {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let ok = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count) }
        }
        if ok == KERN_SUCCESS {
            let busy = Double(info.cpu_ticks.0) + Double(info.cpu_ticks.1) + Double(info.cpu_ticks.3)
            let all = busy + Double(info.cpu_ticks.2)
            if lastAll > 0 && all > lastAll { cpu = Array((cpu + [(busy - lastBusy) / (all - lastAll)]).suffix(40)) }
            lastBusy = busy
            lastAll = all
        }
        var vm = vm_statistics64()
        var size = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let fine = withUnsafeMutablePointer(to: &vm) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &size) }
        }
        if fine == KERN_SUCCESS {
            let pages = Double(vm.active_count) + Double(vm.wire_count) + Double(vm.compressor_page_count)
            let used = pages * Double(sysconf(_SC_PAGESIZE)) / Double(ProcessInfo.processInfo.physicalMemory)
            ram = Array((ram + [used]).suffix(40))
        }
    }
    func graph(_ name: String, _ values: [Double]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(name)  \(Int((values.last ?? 0) * 100))%").font(.system(size: 12, weight: .semibold))
            Canvas { c, s in
                var path = Path()
                for (i, v) in values.enumerated() {
                    let p = CGPoint(x: CGFloat(i) * s.width / CGFloat(max(1, values.count - 1)), y: s.height * (1 - CGFloat(v)))
                    if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
                }
                if values.count > 1 {
                    var area = path
                    area.addLine(to: CGPoint(x: s.width, y: s.height))
                    area.addLine(to: CGPoint(x: 0, y: s.height))
                    area.closeSubpath()
                    c.fill(area, with: .linearGradient(Gradient(colors: [.white.opacity(0.22), .clear]), startPoint: .zero, endPoint: CGPoint(x: 0, y: s.height)))
                }
                c.stroke(path, with: .color(.white.opacity(0.9)), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }.frame(height: 55)
        }
    }
    var body: some View {
        VStack(spacing: 10) {
            graph("CPU", cpu)
            graph("RAM", ram)
        }
        .padding(14)
        .frame(width: 190, height: 190)
        .background(GlassSurface(colors: m.colors, strength: 0.3, art: m.art))
        .clipShape(RoundedRectangle(cornerRadius: 24))
        .foregroundColor(.white)
        .onAppear { sample() }
        .onReceive(timer) { _ in sample() }
    }
}

final class Widgets {
    static let shared = Widgets()
    var open: [String: NSPanel] = [:]
    func sync(_ m: Model) {
        let d = UserDefaults.standard
        for (i, kind) in ["music", "art", "clock", "system", "stats"].enumerated() {
            guard d.bool(forKey: "w_" + kind) else {
                open.removeValue(forKey: kind)?.orderOut(nil)
                continue
            }
            let scale: CGFloat = d.bool(forKey: "wBig") && kind != "stats" ? 1.4 : 1
            let size = NSSize(width: 190 * scale, height: (kind == "art" ? 230 : (kind == "music" || kind == "stats" ? 190 : 100)) * scale)
            if open[kind] == nil {
                let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                p.isOpaque = false
                p.backgroundColor = .clear
                p.hidesOnDeactivate = false
                p.isMovableByWindowBackground = true
                p.collectionBehavior = [.canJoinAllSpaces, .stationary]
                p.contentView = NSHostingView(rootView: kind == "stats" ? AnyView(StatsWidget(m: m)) : AnyView(DeskWidget(m: m, kind: kind)))
                let area = NSScreen.screens[0].visibleFrame
                p.setFrameOrigin(NSPoint(x: area.minX + 30 + CGFloat(i) * 280, y: area.minY + 40))
                p.setFrameUsingName("w_" + kind)
                p.setFrameAutosaveName("w_" + kind)
                p.orderFront(nil)
                open[kind] = p
            }
            let p = open[kind]!
            p.level = d.bool(forKey: "wTop") ? .floating : NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
            if p.frame.size != size { p.setFrame(NSRect(origin: p.frame.origin, size: size), display: true) }
        }
    }
}

struct ProgressRow: View {
    @ObservedObject var m: Model
    var onDesktop = false
    @Keep var at: Double = 0
    @Keep var length: Double = 1
    @Keep var dragging = false
    let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    func read() {
        guard !dragging, !(onDesktop && Live.shared.covered), let p = m.player,
              let text = m.run("tell application \"\(p)\" to return (player position as text) & linefeed & ((duration of current track) as text)")?.stringValue else { return }
        let parts = text.replacingOccurrences(of: ",", with: ".").components(separatedBy: "\n")
        if parts.count == 2, let now = Double(parts[0]), let total = Double(parts[1]), total > 0 {
            length = p == "Spotify" ? total / 1000 : total
            at = min(now, length)
        }
    }
    func clock(_ t: Double) -> String { String(format: "%d:%02d", Int(t) / 60, Int(t) % 60) }
    var body: some View {
        HStack(spacing: 8) {
            Text(clock(at))
            Slider(value: $at, in: 0...max(1, length), onEditingChanged: { editing in
                dragging = editing
                if !editing, let p = m.player { _ = m.run("tell application \"\(p)\" to set player position to \(Int(at))") }
            }).controlSize(.mini)
            Text(clock(length))
        }
        .font(.system(size: 10).monospacedDigit())
        .onAppear { read() }
        .onReceive(timer) { _ in read() }
    }
}

enum Hotkeys {
    static var action: ((UInt32) -> Void)?
    static func start() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var key = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &key)
            let number = key.id
            DispatchQueue.main.async { Hotkeys.action?(number) }
            return noErr
        }, 1, &spec, nil, nil)
        // space, right, left, I, E
        for (n, code) in [49, 124, 123, 34, 14].enumerated() {
            var ref: EventHotKeyRef?
            RegisterEventHotKey(UInt32(code), UInt32(controlKey | optionKey), EventHotKeyID(signature: 0x50524348, id: UInt32(n)), GetApplicationEventTarget(), 0, &ref)
        }
    }
}

func preset(_ name: String) {
    let d = UserDefaults.standard
    for key in ["wxRain", "wxStorm", "wxSnow", "wxBlizzard", "wxSun", "wxSunset", "wxFog", "night", "wxArt", "snow", "rain", "fog"] { d.set(false, forKey: key) }
    var on: [String] = []
    if name == "storm" { on = ["wxRain", "wxStorm", "night", "wxArt", "rain"] }
    if name == "snow" { on = ["wxSnow", "wxFog", "snow"] }
    for key in on { d.set(true, forKey: key) }
    d.set(!on.isEmpty, forKey: "wallRain")
}

func fullscreenInFront() -> Bool {
    guard let app = NSWorkspace.shared.frontmostApplication,
          let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return false }
    return list.contains { w in
        guard w[kCGWindowOwnerPID as String] as? Int32 == app.processIdentifier, w[kCGWindowLayer as String] as? Int == 0,
              let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { return false }
        return NSScreen.screens.contains { $0.frame.width == b["Width"] && $0.frame.height == b["Height"] }
    }
}

enum MediaKeys {
    static var tap: CFMachPort?
    static var active = false
    static var action: ((Int) -> Void)?
    static func ask() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }
    static func start() {
        if tap != nil || !AXIsProcessTrusted() { return }
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: CGEventMask(1 << 14), callback: { _, type, event, _ in
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let port = MediaKeys.tap { CGEvent.tapEnable(tap: port, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            guard MediaKeys.active, let key = NSEvent(cgEvent: event), key.subtype.rawValue == 8 else { return Unmanaged.passUnretained(event) }
            let code = (key.data1 & 0xFFFF0000) >> 16
            if ![16, 17, 18, 19, 20].contains(code) { return Unmanaged.passUnretained(event) }
            let down = (key.data1 & 0xFF00) >> 8 == 0x0A
            let repeated = key.data1 & 1 == 1
            if down && !repeated { DispatchQueue.main.async { MediaKeys.action?(code) } }
            return nil
        }, userInfo: nil)
        if let port = tap {
            CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
        }
    }
}

enum Sensors {
    static func audio<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) == noErr }
    }
    static func device(_ selector: AudioObjectPropertySelector) -> AudioObjectID {
        var id = AudioObjectID(0)
        _ = audio(AudioObjectID(kAudioObjectSystemObject), selector, &id)
        return id
    }
    static func name(_ id: AudioObjectID) -> String {
        var text: Unmanaged<CFString>?
        _ = audio(id, kAudioObjectPropertyName, &text)
        return (text?.takeRetainedValue() as String?) ?? "Speaker"
    }
    static func micInUse() -> Bool {
        let input = device(kAudioHardwarePropertyDefaultInputDevice)
        // a headset used for both would look busy just playing music, so skip that case
        if input == device(kAudioHardwarePropertyDefaultOutputDevice) { return false }
        var running = UInt32(0)
        return audio(input, kAudioDevicePropertyDeviceIsRunningSomewhere, &running) && running != 0
    }
    static func cameraInUse() -> Bool {
        var list = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices), mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal), mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        let system = CMIOObjectID(kCMIOObjectSystemObject)
        var size = UInt32(0)
        CMIOObjectGetPropertyDataSize(system, &list, 0, nil, &size)
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used = UInt32(0)
        CMIOObjectGetPropertyData(system, &list, 0, nil, size, &used, &ids)
        var busy = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere), mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal), mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        return ids.contains { id in
            var on = UInt32(0)
            CMIOObjectGetPropertyData(id, &busy, 0, nil, 4, &used, &on)
            return on != 0
        }
    }
}

struct Welcome: View {
    var done: () -> Void
    func row(_ icon: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon).font(.system(size: 22)).frame(width: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(text).font(.system(size: 12)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("Welcome to Perch").font(.system(size: 28, weight: .bold))
            row("capsule", "Your island", "Push the pointer to the top of the screen. The gear opens Settings.")
            row("music.note", "Music", "Play something in Spotify or Music, then allow Perch when macOS asks.")
            row("keyboard", "Skip and pause keys", "Optional. Needs Accessibility permission.")
            Button("Allow keyboard controls") { MediaKeys.ask() }.padding(.leading, 44)
            Spacer()
            HStack { Spacer(); Button("Start", action: done).keyboardShortcut(.defaultAction) }
        }
        .padding(32)
        .frame(width: 440, height: 430)
        .environment(\.colorScheme, .dark)
    }
}

final class WelcomeWindow {
    static let shared = WelcomeWindow()
    var window: NSWindow?
    func showOnce() {
        if UserDefaults.standard.bool(forKey: "welcomed") { return }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 430), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.appearance = NSAppearance(named: .darkAqua)
        w.isReleasedWhenClosed = false
        w.level = .floating
        w.contentView = NSHostingView(rootView: Welcome {
            UserDefaults.standard.set(true, forKey: "welcomed")
            w.close()
        })
        w.center()
        window = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }
}

final class SettingsWindow {
    static let shared = SettingsWindow()
    var window: NSWindow?
    func show(_ m: Model) {
        m.open = false
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 540), styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            w.title = "Perch Settings"
            w.titlebarAppearsTransparent = true
            w.appearance = NSAppearance(named: .darkAqua)
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: PerchView(m: m, windowed: true))
            w.center()
            window = w
        }
        window?.level = .floating
        window?.collectionBehavior = [.moveToActiveSpace]
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }
}

struct Thumb: View {
    var path: String
    @Keep var image: NSImage?
    var body: some View {
        Image(nsImage: image ?? NSWorkspace.shared.icon(forFile: path)).resizable().scaledToFit()
            .frame(width: 40, height: 36).cornerRadius(5)
            .onAppear {
                let request = QLThumbnailGenerator.Request(fileAt: URL(fileURLWithPath: path), size: CGSize(width: 80, height: 72), scale: 2, representationTypes: .thumbnail)
                QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { result, _ in
                    if let result = result { DispatchQueue.main.async { image = result.nsImage } }
                }
            }
    }
}

struct ShelfItem: View {
    var path: String
    var remove: () -> Void
    @Keep var hover = false
    var url: URL { URL(fileURLWithPath: path) }
    var body: some View {
        VStack(spacing: 3) {
            Thumb(path: path)
                .shadow(color: .black.opacity(hover ? 0.5 : 0.25), radius: hover ? 8 : 3, y: hover ? 5 : 2)
            Text(url.lastPathComponent).font(.system(size: 10)).lineLimit(1).truncationMode(.middle).opacity(hover ? 1 : 0.65)
        }
        .padding(6)
        .frame(width: 74)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(hover ? 0.1 : 0)))
        .overlay(alignment: .topTrailing) {
            if hover {
                Button(action: remove) { Image(systemName: "xmark.circle.fill").font(.system(size: 13)) }
                    .buttonStyle(.plain).transition(.scale.combined(with: .opacity))
            }
        }
        .offset(y: hover ? -2 : 0)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .animation(.spring(response: 0.32, dampingFraction: 0.72), value: hover)
    }
}

struct Shelf: View {
    @ObservedObject var m: Model
    @Keep var over = false
    var spring: Animation? {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.76)
    }
    func urls(_ paths: [String]) -> [URL] { paths.map { URL(fileURLWithPath: $0) } }
    func airdrop(_ paths: [String]) { NSSharingService(named: .sendViaAirDrop)?.perform(withItems: urls(paths)) }
    func copy(_ paths: [String]) {
        NSPasteboard.general.clearContents()
        _ = NSPasteboard.general.writeObjects(urls(paths).map { $0 as NSURL })
    }
    func tool(_ symbol: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 20, height: 16) }.buttonStyle(.plain).help(help)
    }
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        ZStack(alignment: .topTrailing) {
            if m.dropping || m.files.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "tray.and.arrow.down.fill").font(.system(size: 22))
                        .offset(y: m.dropping ? 3 : -1)
                    Text(m.dropping ? "Release to keep" : "Drop files, links or text").font(.system(size: 12, weight: .medium))
                }
                .opacity(m.dropping ? 1 : 0.5)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.scale(scale: 0.92).combined(with: .opacity))
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(m.files, id: \.self) { path in
                            ShelfItem(path: path) { m.files.removeAll { $0 == path } }
                                .onDrag { m.ownDrag = true; return NSItemProvider(contentsOf: URL(fileURLWithPath: path)) ?? NSItemProvider() }
                                .onTapGesture(count: 2) { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                                .contextMenu {
                                    Button("Open") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(urls([path])) }
                                    Button("Copy") { copy([path]) }
                                    Button("AirDrop") { airdrop([path]) }
                                    Button("Remove from shelf") { m.files.removeAll { $0 == path } }
                                }
                                .transition(.asymmetric(insertion: .scale(scale: 0.4).combined(with: .offset(y: -28)).combined(with: .opacity),
                                                        removal: .scale(scale: 0.6).combined(with: .opacity)))
                        }
                    }
                    .padding(.horizontal, 8).padding(.top, 20)
                }
                HStack(spacing: 8) {
                    tool("square.and.arrow.up", "AirDrop all") { airdrop(m.files) }
                    tool("doc.on.doc", "Copy all") { copy(m.files) }
                    tool("trash", "Clear the shelf") { m.files.removeAll() }
                }
                .font(.system(size: 11)).padding(7)
                .opacity(over ? 1 : 0)
            }
        }
        .frame(height: 90)
        .background(shape.fill(Color.white.opacity(m.dropping ? 0.12 : 0.05)))
        .overlay(shape.strokeBorder(Color.white.opacity(m.dropping ? 0.55 : 0.08), style: StrokeStyle(lineWidth: 1, dash: m.dropping ? [6, 4] : [])))
        .scaleEffect(m.dropping ? 1.02 : 1)
        .onHover { over = $0 }
        .animation(spring, value: m.files)
        .animation(spring, value: m.dropping)
        .animation(.easeOut(duration: 0.2), value: over)
    }
}

struct PerchView: View {
    @Keep var mouse: CGPoint?
    @ObservedObject var m: Model
    var windowed = false
    @AppStorage("volumeHud") var volumeHud = true
    @AppStorage("viz") var viz = false
    @AppStorage("musicWeather") var musicWeather = false
    @AppStorage("musicLightning") var musicLightning = false
    @AppStorage("vizBars") var vizBars = true
    @AppStorage("vizPulse") var vizPulse = true
    @AppStorage("vizRain") var vizRain = true
    @AppStorage("advanced") var advanced = false
    @AppStorage("privacyDots") var privacyDots = true
    @AppStorage("devicePopup") var devicePopup = true
    @AppStorage("arrivals") var arrivals = false
    @AppStorage("shelf") var shelfOn = true
    @AppStorage("lyricWords") var lyricWords = true
    @AppStorage("playerCard") var playerCard = true
    @AppStorage("pinned") var pinned = false
    @AppStorage("backdrop") var backdrop = "poster"
    @AppStorage("wallClock") var wallClock = true
    @AppStorage("alerts") var alerts = true
    @AppStorage("haptics") var haptics = true
    @AppStorage("base") var base = "glass"
    @AppStorage("immersive") var immersive = true
    @AppStorage("glass") var glass = true
    @AppStorage("artBG") var artBG = true
    @AppStorage("adapt") var adapt = true
    @AppStorage("auto") var auto = true
    @AppStorage("blur") var blur = 24.0
    @AppStorage("animate") var animate = true
    @AppStorage("speed") var speed = 1.0
    @AppStorage("autoHide") var autoHide = true
    @AppStorage("autoExpand") var autoExpand = true
    @AppStorage("peek") var peek = false

    var accent: Color { immersive && adapt ? m.tone : Color(white: 0.82) }
    var theme: Binding<String> {
        Binding(get: { immersive ? "immersive" : base },
                set: { if $0 == "immersive" { immersive = true } else { immersive = false; base = $0 } })
    }
    var anim: Animation? { animate && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .spring(response: 0.48 / speed, dampingFraction: 0.76) : nil }
    var shape: RoundedRectangle { RoundedRectangle(cornerRadius: m.open ? 28 : 18, style: .continuous) }

    var background: some View {
        ZStack {
            if glass && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency && (immersive || base == "glass") {
                Frost(radius: m.open ? 28 : 18)
                Color.black.opacity(0.62)
            } else {
                Color(white: 0.07)
            }
            if immersive {
                if artBG, let art = m.art {
                    GeometryReader { g in
                        Image(nsImage: art).resizable().scaledToFill()
                            .frame(width: g.size.width, height: g.size.height)
                            .blur(radius: blur, opaque: true)
                    }.id(m.artKey).transition(.opacity)
                }
                if adapt {
                    LinearGradient(colors: m.colors, startPoint: .topLeading, endPoint: .bottomTrailing).opacity(0.5)
                }
                Color.black.opacity(0.65)
            }
            if glass {
                LinearGradient(colors: [.white.opacity(0.06), .clear], startPoint: .top, endPoint: .center)
                shape.strokeBorder(Glass.rim)
            }
        }
        .clipShape(shape)
        .animation(anim, value: m.artKey)
        .animation(anim, value: m.colors)
    }

    var player: some View {
        VStack(spacing: 14) {
            HStack(spacing: 12) {
                if let art = m.art {
                    Image(nsImage: art).resizable().frame(width: 58, height: 58).cornerRadius(12).shadow(radius: 8)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(m.title).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                    Text(m.artist).font(.system(size: 12)).opacity(0.7).lineLimit(1)
                }
                Spacer()
                icon("backward.fill") { m.send("previous track") }
                icon(m.playing ? "pause.fill" : "play.fill") { m.send("playpause") }
                icon("forward.fill") { m.send("next track") }
            }
            ProgressRow(m: m)
            HStack(spacing: 4) {
                Text(m.end == nil ? "Timer" : m.clock).monospacedDigit().foregroundColor(accent)
                ForEach([5, 15, 25], id: \.self) { n in Button("\(n)m") { m.startTimer(n) } }
                if m.end != nil { Button("Stop") { m.startTimer(0) } }
                Spacer()
                icon("sparkles") { m.tab = "fx"; SettingsWindow.shared.show(m) }
                icon(pinned ? "pin.fill" : "pin") { pinned.toggle() }
                icon("gearshape.fill") { m.tab = "look"; SettingsWindow.shared.show(m) }
            }.font(.system(size: 12))
        }
    }

    @AppStorage("drag") var drag = true
    @AppStorage("remember") var remember = true
    @AppStorage("rain") var rain = false
    @AppStorage("snow") var snow = false
    @AppStorage("fog") var fog = false
    @AppStorage("stars") var stars = false
    @AppStorage("aurora") var aurora = false
    @AppStorage("amount") var amount = 0.5
    @AppStorage("pace") var pace = 1.0
    @AppStorage("wall") var wall = false
    @AppStorage("wallAuto") var wallAuto = true
    @AppStorage("restore") var restore = true
    @AppStorage("style") var style = "blur"
    @AppStorage("shine") var shine = true
    @AppStorage("streaks") var streaks = true
    @AppStorage("lgButtons") var lgButtons = true
    @AppStorage("btnFx") var btnFx = true
    @AppStorage("wallMode") var wallMode = "static"
    @AppStorage("wallMove") var wallMove = true
    @AppStorage("wallFade") var wallFade = true
    @AppStorage("wallRain") var wallRain = false
    @AppStorage("wxRain") var wxRain = true
    @AppStorage("wxStorm") var wxStorm = false
    @AppStorage("wxSnow") var wxSnow = false
    @AppStorage("wxBlizzard") var wxBlizzard = false
    @AppStorage("wxSun") var wxSun = false
    @AppStorage("wxSunset") var wxSunset = false
    @AppStorage("wxFog") var wxFog = false
    @AppStorage("saver") var saver = false
    @AppStorage("saverAuto") var saverAuto = false
    @AppStorage("w_stats") var wStats = false
    @AppStorage("wxArt") var wxArt = false
    @AppStorage("lyrics") var lyrics = false
    @AppStorage("autoSync") var autoSync = true
    @AppStorage("lineGlow") var lineGlow = true
    @AppStorage("lyricAnim") var lyricAnim = true
    @AppStorage("lyricSize") var lyricSize = 24.0
    @AppStorage("lyricAlpha") var lyricAlpha = 1.0
    @AppStorage("artScale") var artScale = 1.0
    @AppStorage("bgSharp") var bgSharp = 24.0
    @AppStorage("bgDark") var bgDark = 0.55
    @AppStorage("autoPause") var autoPause = true
    @AppStorage("rainClear") var rainClear = 0.7
    @AppStorage("night") var night = true
    @AppStorage("dark") var dark = 0.7
    @AppStorage("fadeTime") var fadeTime = 1.2
    @AppStorage("artMerge") var artMerge = true
    @AppStorage("artTrail") var artTrail = true
    @AppStorage("artDrip") var artDrip = true
    @AppStorage("artRefract") var artRefract = true
    @AppStorage("artAmount") var artAmount = 0.5
    @AppStorage("artWind") var artWind = 0.0
    @AppStorage("irain") var irain = true
    @AppStorage("cursorFx") var cursorFx = true
    @AppStorage("collide") var collide = true
    @AppStorage("isnow") var isnow = true
    @AppStorage("ifog") var ifog = true
    @AppStorage("ipart") var ipart = true
    @AppStorage("power") var power = 0.5
    @AppStorage("macTheme") var macThemeOn = false
    @AppStorage("w_music") var wMusic = false
    @AppStorage("w_art") var wArt = false
    @AppStorage("w_clock") var wClock = false
    @AppStorage("w_system") var wSystem = false
    @AppStorage("wBig") var wBig = false
    @AppStorage("wTop") var wTop = false
    @AppStorage("wAlpha") var wAlpha = 0.3

    var options: some View {
        VStack(alignment: .leading, spacing: 8) {
            if m.tab == "look" {
                Picker("Theme", selection: theme) {
                    Text("Dark").tag("dark")
                    Text("Glass").tag("glass")
                    Text("Immersive").tag("immersive")
                }.pickerStyle(.segmented)
                Toggle("Liquid glass effects", isOn: $glass)
                Toggle("Album artwork background", isOn: $artBG)
                Toggle("Colors from artwork", isOn: $adapt)
                Toggle("Automatic album transitions", isOn: $auto)
                Slider(value: $blur, in: 0...50) { Text("Blur") }
            } else if m.tab == "island" {
                Toggle("Launch at login", isOn: Binding(get: { SMAppService.mainApp.status == .enabled }, set: { on in
                    do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
                    catch { m.status = "Login item failed: \(error.localizedDescription)" }
                    m.objectWillChange.send()
                }))
                Toggle("Pause effects in fullscreen", isOn: $autoPause)
                Text("Control+Option: Space play, arrows skip, I island, E effects").font(.system(size: 10))
                Toggle("Battery alerts in the island", isOn: $alerts)
                Toggle("Trackpad tap on open", isOn: $haptics)
                Toggle("Keep the mini island on screen", isOn: $pinned)
                Toggle("File shelf", isOn: $shelfOn)
                Toggle("Volume in the island", isOn: $volumeHud)
                Toggle("Mic and camera dots", isOn: $privacyDots)
                Toggle("Audio device popup", isOn: $devicePopup)
                Toggle("Add AirDrops and downloads to the shelf", isOn: $arrivals)
                Toggle("Auto-hide", isOn: $autoHide)
                Toggle("Stay visible while music plays", isOn: $peek)
                Toggle("Expand on hover", isOn: $autoExpand)
                Toggle("Animations", isOn: $animate)
                Toggle("Draggable", isOn: $drag)
                Toggle("Remember position", isOn: $remember)
                Slider(value: $speed, in: 0.5...2) { Text("Speed") }
                Picker("Position", selection: $m.pos) {
                    Text("Left").tag(0.0)
                    Text("Center").tag(0.5)
                    Text("Right").tag(1.0)
                }.pickerStyle(.segmented)
            } else if m.tab == "fx" {
                Toggle("Realistic rain", isOn: $rain)
                Toggle("Droplet reflections", isOn: $shine)
                Toggle("Water streaks", isOn: $streaks)
                Toggle("Snow", isOn: $snow)
                Toggle("Fog", isOn: $fog)
                Toggle("Ambient particles", isOn: $stars)
                Toggle("Aurora", isOn: $aurora)
                Toggle("Liquid glass buttons", isOn: $lgButtons)
                Toggle("Effects on buttons", isOn: $btnFx)
                Slider(value: $amount, in: 0...1) { Text("Intensity") }
                Slider(value: $pace, in: 0.3...2) { Text("Speed") }
            } else if m.tab == "lyric" {
                Toggle("Lyrics Mode", isOn: $lyrics)
                Toggle("Follow the song", isOn: $autoSync)
                Toggle("Highlight current line", isOn: $lineGlow)
                Toggle("Animate lines", isOn: $lyricAnim)
                Toggle("Word-by-word glow", isOn: $lyricWords)
                Slider(value: $lyricSize, in: 16...36) { Text("Text size") }
                Slider(value: $lyricAlpha, in: 0.2...1) { Text("Visibility") }
                Slider(value: $artScale, in: 0.7...1.2) { Text("Cover size") }
                Slider(value: $bgDark, in: 0.2...0.85) { Text("Darkness") }
                Text("Sends song and artist names to lrclib.net").font(.system(size: 10))
            } else if m.tab == "cover" {
                Toggle("Water on album cover", isOn: $wxArt)
                Toggle("Droplets merge", isOn: $artMerge)
                Toggle("Water trails", isOn: $artTrail)
                Toggle("Drip off edges", isOn: $artDrip)
                Toggle("Refraction", isOn: $artRefract)
                Slider(value: $artAmount, in: 0...1) { Text("Rain") }
                Slider(value: $artWind, in: -1...1) { Text("Wind") }
                Text("Needs wallpaper matching on, in Animated mode")
            } else if m.tab == "sky" {
                HStack {
                    Button("Night Storm") { preset("storm") }
                    Button("Cozy Snow") { preset("snow") }
                    Button("Focus") { preset("off") }
                }
                Toggle("Weather on desktop", isOn: $wallRain)
                Slider(value: $rainClear, in: 0...1) { Text("Rain clarity") }
                Toggle("Night storm darkness", isOn: $night)
                Slider(value: $dark, in: 0...1) { Text("Darkness") }
                Slider(value: $fadeTime, in: 0.2...3) { Text("Fade time") }
                Toggle("Rain", isOn: $wxRain).disabled(!wallRain)
                Toggle("Storm with lightning (flashes)", isOn: $wxStorm).disabled(!wallRain)
                Toggle("Snow", isOn: $wxSnow).disabled(!wallRain)
                Toggle("Blizzard", isOn: $wxBlizzard).disabled(!wallRain)
                Toggle("Sun rays", isOn: $wxSun).disabled(!wallRain)
                Toggle("Sunset glow", isOn: $wxSunset).disabled(!wallRain)
                Toggle("Clouds and fog", isOn: $wxFog).disabled(!wallRain)
                Toggle("Battery Saver", isOn: $saver)
                Toggle("Auto saver at 20% battery", isOn: $saverAuto)
            } else if m.tab == "touch" {
                Toggle("Rain reacts to button presses", isOn: $irain)
                Toggle("Cursor moves effects", isOn: $cursorFx)
                Toggle("Droplets collide and merge", isOn: $collide)
                Toggle("Interactive snow", isOn: $isnow)
                Toggle("Interactive fog", isOn: $ifog)
                Toggle("Interactive particles", isOn: $ipart)
                Slider(value: $power, in: 0...1) { Text("Cursor strength") }
            } else if m.tab == "widgets" {
                Toggle("Music", isOn: $wMusic)
                Toggle("Album art", isOn: $wArt)
                Toggle("Clock", isOn: $wClock)
                Toggle("System", isOn: $wSystem)
                Toggle("CPU and RAM", isOn: $wStats)
                Toggle("Large size", isOn: $wBig)
                Toggle("Keep above other windows", isOn: $wTop)
                Slider(value: $wAlpha, in: 0...0.8) { Text("Color strength") }
            } else {
                Toggle("Dark or Light mode follows album", isOn: $macThemeOn)
                Toggle("Match desktop wallpaper to music", isOn: $wall)
                Picker("Mode", selection: $wallMode) {
                    Text("Static").tag("static")
                    Text("Animated").tag("live")
                }.pickerStyle(.segmented)
                if wallMode == "live" {
                    Toggle("Movement", isOn: $wallMove)
                    Toggle("Crossfade between songs", isOn: $wallFade)
                }
                Picker("Background", selection: $backdrop) {
                    Text("Poster").tag("poster")
                    Text("Drift").tag("drift")
                }.pickerStyle(.segmented)
                Toggle("Desktop clock", isOn: $wallClock)
                Divider().padding(.vertical, 4)
                Text("MUSIC REACTION").font(.system(size: 11, weight: .semibold)).foregroundColor(.secondary)
                Toggle("React to the music", isOn: $viz)
                if viz {
                    Toggle("Weather follows the music", isOn: $musicWeather)
                    Toggle("Lightning on big drops (flashes)", isOn: $musicLightning)
                    Toggle("Spectrum on desktop", isOn: $vizBars)
                    Toggle("Cover pulses with bass", isOn: $vizPulse)
                    Toggle("Rain brightens with bass", isOn: $vizRain)
                    Text("\(Pulse.shared.status). Nothing is recorded or saved.").font(.system(size: 11)).foregroundColor(.secondary)
                    Button("Allow audio access") {
                        _ = CGRequestScreenCaptureAccess()
                        if let page = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") { NSWorkspace.shared.open(page) }
                    }
                }
                Divider().padding(.vertical, 4)
                Text("PLAYER AND STILL WALLPAPER").font(.system(size: 11, weight: .semibold)).foregroundColor(.secondary)
                Toggle("Player card under the cover", isOn: $playerCard)
                Picker("Static style", selection: $style) {
                    Text("Cinematic").tag("blur")
                    Text("Gradient").tag("gradient")
                    Text("Artwork").tag("art")
                }.pickerStyle(.segmented)
                Toggle("Update on each song", isOn: $wallAuto)
                Toggle("Restore old wallpaper when off", isOn: $restore)
            }
        }.font(.system(size: 13)).toggleStyle(.switch).controlSize(.small)
    }

    var hasLyrics: Bool { true }

    var sections: [(String, String, String)] {
        [("look", "Appearance", "paintpalette"), ("island", "Island", "capsule"), ("lyric", "Lyrics", "quote.bubble"),
         ("wall", "Desktop", "photo"), ("sky", "Weather", "cloud.rain"), ("cover", "Album Cover", "drop"),
         ("fx", "Island Effects", "sparkles"), ("touch", "Interaction", "hand.point.up.left"), ("widgets", "Widgets", "square.grid.2x2")]
            .filter { ($0.0 != "lyric" || hasLyrics) && (advanced || !["fx", "touch", "cover", "widgets"].contains($0.0)) }
    }

    var settingsPage: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(sections, id: \.0) { item in
                    Button { m.tab = item.0 } label: {
                        Label(item.1, systemImage: item.2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10).padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(m.tab == item.0 ? 0.12 : 0)))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                Spacer()
                Toggle("Advanced", isOn: $advanced).toggleStyle(.switch).controlSize(.mini).padding(.bottom, 6)
                Button("Quit Perch") { NSApp.terminate(nil) }
            }
            .padding(12).padding(.top, 28)
            .frame(width: 180)
            .background(Color.black.opacity(0.25))
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(sections.first { $0.0 == m.tab }?.1 ?? "Settings").font(.system(size: 22, weight: .bold))
                    options
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.05)))
                    Text(m.status).font(.system(size: 11)).foregroundColor(.secondary)
                }.padding(24)
                .id(m.tab).transition(.opacity.combined(with: .offset(y: 8)))
                .animation(anim, value: m.tab)
            }
        }
        .frame(width: 640, height: 540)
        .background(Color(white: 0.08))
        .environment(\.colorScheme, .dark)
    }

    var lyricNow: String? {
        let store = Lyrics.shared
        guard lyrics, m.playing, store.synced else { return nil }
        return store.lines.last(where: { $0.at <= store.position + 0.2 })?.text
    }

    var pill: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let line = lyricNow
            let text = m.alert ?? line ?? (m.player == nil ? "Nothing playing" : m.title)
            HStack(spacing: 8) {
                if m.alert != nil {
                    Image(systemName: m.alert == "Charging" ? "bolt.fill" : (m.alert == "Low battery" ? "battery.25" : (m.alert?.hasPrefix("Volume") == true ? "speaker.wave.2.fill" : "headphones"))).foregroundColor(m.alert == "Low battery" ? .orange : .green)
                } else if let art = m.art {
                    Image(nsImage: art).resizable().frame(width: 20, height: 20).cornerRadius(6).id(m.artKey).transition(.opacity)
                } else {
                    Image(systemName: "music.note").foregroundColor(accent)
                }
                Text(text).lineLimit(1)
                Spacer(minLength: 4)
                if m.mic { Circle().fill(Color.orange).frame(width: 7, height: 7) }
                if m.camera { Circle().fill(Color.green).frame(width: 7, height: 7) }
                if m.watch != nil { Text(m.elapsed).monospacedDigit().foregroundColor(.orange) }
                if m.alert?.hasPrefix("Volume") == false {
                    Text(m.battery).monospacedDigit()
                } else if m.end != nil {
                    Text(m.clock).monospacedDigit().foregroundColor(accent)
                } else {
                    if Pulse.shared.live && m.playing {
                    Spectrum(color: m.tone, bars: 9).frame(width: 30, height: 18)
                } else {
                    Image(systemName: m.playing ? "waveform" : "pause.fill").foregroundColor(accent)
                }
                }
            }
            .font(.system(size: 12, weight: .medium)).frame(height: 30)
        }
    }

    var island: some View {
        VStack(spacing: 14) {
            if m.open {
                HStack {
                    Text(m.now, style: .time)
                    Spacer()
                    Text(m.battery)
                }.font(.system(size: 12, weight: .medium)).padding(.top, 12)
                player.modifier(Arrive(delay: 0.08))
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    HStack(spacing: 10) {
                        Button(m.watch == nil ? "Stopwatch" : "Stop \(m.elapsed)") { m.watch = m.watch == nil ? Date() : nil }
                        Button { m.toggleAwake() } label: { Label(m.awake ? "Awake" : "Keep awake", systemImage: m.awake ? "cup.and.saucer.fill" : "cup.and.saucer") }
                        Spacer()
                    }.font(.system(size: 12)).frame(height: 24)
                }
                if m.showsShelf { Shelf(m: m) }
                if let line = lyricNow { Text(line).font(.system(size: 13, weight: .medium)).lineLimit(1).opacity(0.75) }
                Spacer(minLength: 0)
            } else {
                pill
            }
        }
        .padding(.horizontal, m.open ? 20 : 12)
        .frame(width: m.open ? 440 : 250, height: m.open ? (m.settings ? 520 : m.openHeight) : 30, alignment: .top)
        .background(Effects(art: nil, pointer: mouse).allowsHitTesting(false))
        .onContinuousHover { phase in
            if case .active(let p) = phase { mouse = p } else { mouse = nil }
        }
        .background(background)
        .clipShape(shape)
    }

    @ViewBuilder var body: some View {
        if windowed { settingsPage } else { overlayBody }
    }

    var overlayBody: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            if m.shown {
                island
                    .offset(x: m.pos * (440 - (m.open ? 440 : 250)))
                    .transition(.move(edge: .top).combined(with: .scale(scale: 0.6, anchor: .top)).combined(with: .opacity))
            }
        }
        .foregroundColor(.white)
        .tint(accent)
        .environment(\.colorScheme, .dark)
        .animation(anim, value: m.shown)
        .animation(anim, value: m.open)
        .animation(anim, value: m.settings)
    }
    func icon(_ name: String, _ action: @escaping () -> Void) -> some View {
        GlassButton(name: name, art: m.art, action: action)
    }
}

func perchTakes(_ sender: NSDraggingInfo, _ model: Model) -> Bool {
    let board = sender.draggingPasteboard
    if let urls = board.readObjects(forClasses: [NSURL.self], options: nil) as? [URL], !urls.isEmpty {
        for url in urls {
            if url.isFileURL { model.add(url.path) }
            else if let data = try? PropertyListSerialization.data(fromPropertyList: ["URL": url.absoluteString], format: .xml, options: 0) {
                model.note(url.host ?? "Link", "webloc", data)
            }
        }
        return true
    }
    if let text = board.string(forType: .string) { model.note(text, "txt", Data(text.utf8)); return true }
    return false
}

// invisible strip that notices a drag arriving, even while the island is hidden
final class DropStrip: NSView {
    weak var owner: AppDelegate?
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { sender.draggingSource == nil ? (owner?.openForDrop() ?? []) : [] }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let o = owner else { return false }
        return perchTakes(sender, o.model)
    }
}

final class ClickView: NSHostingView<PerchView> {
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { sender.draggingSource == nil ? (owner?.openForDrop() ?? []) : [] }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { true }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let o = owner else { return false }
        return perchTakes(sender, o.model)
    }
    weak var owner: AppDelegate?
    var startX: CGFloat = 0
    var startPos = 0.5
    var moved = false
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        guard let o = owner, !o.model.open else { return super.mouseDown(with: event) }
        startX = NSEvent.mouseLocation.x
        startPos = o.model.pos
        moved = false
    }
    override func mouseDragged(with event: NSEvent) {
        guard let o = owner, !o.model.open else { return super.mouseDragged(with: event) }
        let dx = NSEvent.mouseLocation.x - startX
        if abs(dx) > 3 { moved = true }
        if moved && o.flag("drag", true) {
            o.model.pos = min(1, max(0, startPos + Double(dx / (o.screen.frame.width - 250))))
            o.place()
        }
    }
    override func mouseUp(with event: NSEvent) {
        guard let o = owner, !o.model.open else { return super.mouseUp(with: event) }
        if !moved { o.model.open = true; return }
        for snap in [0.0, 0.5, 1.0] where abs(o.model.pos - snap) < 0.05 { o.model.pos = snap }
        o.place()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = Model()
    var panel: NSPanel!
    var screen = NSScreen.screens[0]
    var left: Date?
    var hovered: Date?
    var strip: NSPanel?
    func openForDrop() -> NSDragOperation {
        guard flag("shelf", true) else { return [] }
        model.dropping = true
        model.shown = true
        model.open = true
        panel.ignoresMouseEvents = false
        return .copy
    }
    func placeStrip() {
        let f = rect(width: 320, height: 6)
        let frame = NSRect(x: f.minX, y: screen.frame.maxY - 6, width: 320, height: 6)
        if strip == nil {
            let p = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.level = .statusBar
            p.isOpaque = false
            p.hasShadow = false
            p.hidesOnDeactivate = false
            p.backgroundColor = NSColor.white.withAlphaComponent(0.01)
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            let view = DropStrip()
            view.owner = self
            view.registerForDraggedTypes([.fileURL, .URL, .string])
            p.contentView = view
            p.orderFrontRegardless()
            strip = p
        }
        if strip?.frame != frame { strip?.setFrame(frame, display: false) }
    }
    var dragSeen = NSPasteboard(name: .drag).changeCount
    var peekUntil = Date.distantPast

    var top: CGFloat { screen.frame.maxY - screen.safeAreaInsets.top - 6 }
    func rect(width: CGFloat, height: CGFloat) -> NSRect {
        let s = screen.frame
        return NSRect(x: s.minX + CGFloat(model.pos) * (s.width - width), y: top - height, width: width, height: height)
    }
    func place() {
        let f = rect(width: 440, height: 560)
        if panel.frame != f { panel.setFrame(f, display: true) }
    }
    func flag(_ key: String, _ fallback: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? fallback
    }
    func update() {
        let mouse = NSEvent.mouseLocation
        if strip != nil && !model.shown && NSEvent.pressedMouseButtons == 0 && mouse.y < screen.frame.maxY - 60
            && NSMouseInRect(mouse, screen.frame, false) && !flag("pinned", false) && flag("autoHide", true) && Date() >= peekUntil { return }
        let board = NSPasteboard(name: .drag)
        placeStrip()
        if NSEvent.pressedMouseButtons != 0 {
            let near = rect(width: 440, height: 30).insetBy(dx: 0, dy: -40).contains(mouse)
            if near && board.changeCount != dragSeen && !model.ownDrag && flag("shelf", true) && (board.types?.contains(where: { [.fileURL, .URL, .string].contains($0) }) ?? false) && !model.dropping {
                model.dropping = true
                model.shown = true
                model.open = true
                panel.ignoresMouseEvents = false
            }
            return
        }
        dragSeen = board.changeCount
        model.ownDrag = false
        if model.dropping { model.dropping = false; left = Date().addingTimeInterval(1.5) }
        if !model.shown, let s = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) { screen = s }
        var area = rect(width: model.open ? 440 : 250, height: model.open ? (model.settings ? 520 : model.openHeight) : 30)
        area.size.height = screen.frame.maxY - area.minY + 1
        let zone = NSRect(x: area.minX, y: top, width: area.width, height: screen.frame.maxY - top + 1)
        let inside = model.shown ? area.insetBy(dx: -10, dy: -10).contains(mouse) : zone.contains(mouse)
        // Runs 20 times a second: never assign an unchanged @Published value here, or every view re-renders 20 times a second.
        if inside {
            left = nil
            if !model.shown { model.shown = true }
            if hovered == nil { hovered = Date() }
            if flag("autoExpand", true) && Date().timeIntervalSince(hovered!) > 0.6 && !model.open {
                model.open = true
                if flag("haptics", true) { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
            }
        } else {
            hovered = nil
            if left == nil { left = Date() }
            if Date().timeIntervalSince(left!) > 0.5 {
                if model.open { model.open = false }
                if model.settings { model.settings = false }
                let stay = !flag("autoHide", true) || flag("pinned", false) || (flag("peek", false) && model.playing) || Date() < peekUntil
                if model.shown != stay { model.shown = stay }
            }
        }
        panel.ignoresMouseEvents = !(model.shown && area.contains(mouse))
        place()
    }
    func applicationDidFinishLaunching(_ note: Notification) {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.hasShadow = false
        panel.backgroundColor = .clear
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let host = ClickView(rootView: PerchView(m: model))
        host.owner = self
        host.registerForDraggedTypes([.fileURL, .URL, .string])
        host.sizingOptions = []
        panel.contentView = host
        if !flag("remember", true) { model.pos = 0.5 }
        place()
        panel.orderFrontRegardless()
        for name in ["com.spotify.client.PlaybackStateChanged", "com.apple.Music.playerInfo"] {
            DistributedNotificationCenter.default().addObserver(forName: Notification.Name(name), object: nil, queue: .main) { _ in
                self.model.refresh()
                for wait in [0.6, 1.5] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + wait) { self.model.refresh() }
                }
            }
        }
        Hotkeys.action = { n in
            if n == 0 { self.model.send("playpause") }
            if n == 1 { self.model.send("next track") }
            if n == 2 { self.model.send("previous track") }
            if n == 3 { self.peekUntil = Date().addingTimeInterval(4) }
            if n == 4 { UserDefaults.standard.set(!self.flag("fxOff", false), forKey: "fxOff") }
        }
        Hotkeys.start()
        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in self.model.checkVolume() }
        MediaKeys.action = { code in
            if code == 16 { self.model.send("playpause") }
            if code == 17 || code == 19 { self.model.send("next track") }
            if code == 18 || code == 20 { self.model.send("previous track") }
        }
        WelcomeWindow.shared.showOnce()
        model.onAlert = { self.peekUntil = Date().addingTimeInterval(4) }
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { _ in
                self.model.fullscreenDirty = true
            }
        }
        model.tick()
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in self.model.tick() }
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in self.update() }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
SWIFT

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Perch</string>
<key>CFBundleIdentifier</key><string>local.perch</string>
<key>CFBundleName</key><string>Perch</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
<key>NSAppleEventsUsageDescription</key><string>Perch shows and controls your music.</string>
</dict></plist>
PLIST

swiftc -O -target "$(uname -m)-apple-macos$(sw_vers -productVersion)" "$TMP/main.swift" -o "$TMP/Perch"
pkill -x Perch || true
cp "$TMP/Perch" "$APP/Contents/MacOS/Perch"
if ! security find-certificate -c "Perch Local" >/dev/null 2>&1; then
  echo "Making a local signing certificate. macOS may ask to let codesign use it: click Always Allow."
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=Perch Local" \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" -config <(printf '[req]\ndistinguished_name=dn\nx509_extensions=ext\n[dn]\n[ext]\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=critical,codeSigning\n') 2>/dev/null \
  && /usr/bin/openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -out "$TMP/id.p12" -passout pass:perch \
  && security import "$TMP/id.p12" -P perch -T /usr/bin/codesign >/dev/null || true
  # old permissions belong to the old signature, so clear them this one time
  for s in ScreenCapture Accessibility AppleEvents; do tccutil reset $s local.perch >/dev/null 2>&1 || true; done
fi
codesign --force --sign "Perch Local" "$APP" || { echo "Using a temporary signature; permissions may need re-adding."; codesign --force --sign - "$APP"; }
rm -f "$HOME/perch-audio.log"
open "$APP"
echo "Perch is running. Move your mouse to the very top center of your screen."
