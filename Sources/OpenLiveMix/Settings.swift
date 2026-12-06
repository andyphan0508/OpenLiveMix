import AppKit
import CoreImage

// MARK: - Project format

/// Output resolution, frame rate and scan. Interlaced: `fps` is the frame rate, two fields per frame (1080i50 = 25 fps).
struct VideoFormat: Codable, Equatable, Hashable {
    var width = 1920
    var height = 1080
    var fps = 30.0
    var interlaced = false

    static let resolutions: [(name: String, w: Int, h: Int)] = [
        ("720 (1280×720)", 1280, 720),
        ("1080 (1920×1080)", 1920, 1080),
        ("4K UHD (3840×2160)", 3840, 2160),
        ("Vertical 1080×1920", 1080, 1920),
        ("Square 1080×1080", 1080, 1080),
    ]
    static let rates: [Double] = [23.976, 24, 25, 29.97, 30, 50, 59.94, 60]

    var size: CGSize { CGSize(width: width, height: height) }
    var rect: CGRect { CGRect(origin: .zero, size: size) }
    /// Exact NTSC rates (x/1.001) for the clock and encoders.
    var exactFPS: Double { [23.976, 29.97, 59.94].contains(fps) ? (fps.rounded(.up)) / 1.001 : fps }

    static func rateLabel(_ r: Double) -> String { r == r.rounded() ? String(Int(r)) : String(format: "%.2f", r).replacingOccurrences(of: ".00", with: "") }

    /// vMix-style label: 1080p29.97, 1080i59.94 (field rate), 2160p60.
    var label: String {
        let lines = min(width, height)
        return interlaced ? "\(lines)i\(Self.rateLabel(fps * 2))" : "\(lines)p\(Self.rateLabel(fps))"
    }
}

/// Title designs use a 1920-wide coordinate space whatever the output resolution, so templates work at 720p, 1080p and 4K.
enum Design {
    static let width = 1920.0
    static func size(for f: VideoFormat) -> CGSize { CGSize(width: width, height: (width * Double(f.height) / Double(f.width)).rounded()) }
}

// MARK: - Per-input settings

/// Position of an input or a layer. x/y: offset in % of the canvas (+x right, +y down); z: zoom (1 = fit);
/// rotation in degrees; crop in % of each side; alpha 0…1.
struct Placement: Codable, Equatable {
    var x = 0.0, y = 0.0, z = 1.0
    var rotation = 0.0
    var alpha = 1.0
    var cropLeft = 0.0, cropRight = 0.0, cropTop = 0.0, cropBottom = 0.0

    var isIdentity: Bool { self == Placement() }
}

struct Layer: Codable, Equatable, Identifiable {
    var id = UUID()
    var input: UUID?
    var visible = true
    var placement = Placement(z: 0.5)
}

struct ColorAdjust: Codable, Equatable {
    var brightness = 0.0    // -0.5…0.5
    var contrast = 1.0      // 0.5…2
    var saturation = 1.0    // 0…2
    var hue = 0.0           // degrees
}

struct ChromaKey: Codable, Equatable {
    var enabled = false
    var color = "#00FF00"
    var tolerance = 0.25    // chroma distance treated as fully keyed
    var softness = 0.12     // ramp to fully opaque
    var spill = 0.5         // 0…1 removal of key-colored fringe
}

struct AudioFX: Codable, Equatable {
    var gain = 0.0          // dB
    var pan = 0.0           // -1…1
    var eqLow = 0.0, eqMid = 0.0, eqHigh = 0.0   // dB
    var compressor = false
    var threshold = -20.0   // dB
    var followVideo = false // vMix "Audio Auto": on air ⇒ on, off air ⇒ muted
    var master: Bool?       // routed to the Master bus; optional so older projects (no key) still decode
    var toMaster: Bool { get { master ?? true } set { master = newValue } }
    var hasFX: Bool { gain != 0 || eqLow != 0 || eqMid != 0 || eqHigh != 0 || compressor }
}

/// Recording output (vMix Settings → Recording). nil fields follow the project format.
struct RecordSettings: Codable, Equatable {
    var codec = Recorder.Codec.h264
    var height: Int?            // output lines, width follows the project aspect
    var fps: Double?            // ≤ project rate; lower rates drop frames
    var videoMbps: Double?      // H.264/HEVC only; nil = automatic
    var audioKbps = 192
    var folder: String?         // nil = ~/Movies

    static let heights = [2160, 1440, 1080, 720, 540, 360]
    static let audioRates = [128, 192, 256, 320]

    static var saved: RecordSettings {
        get {
            if let d = UserDefaults.standard.data(forKey: "recordSettings"), let s = try? JSONDecoder().decode(Self.self, from: d) { return s }
            var s = RecordSettings()   // first run: keep the codec picked in the old Format sheet
            if let c = UserDefaults.standard.string(forKey: "recordCodec").flatMap(Recorder.Codec.init(rawValue:)) { s.codec = c }
            return s
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "recordSettings") }
    }

    func size(for f: VideoFormat) -> (w: Int, h: Int) {
        guard let h = height, h != f.height else { return (f.width, f.height) }
        return (Int((Double(h) * Double(f.width) / Double(f.height) / 2).rounded()) * 2, h)
    }

    /// Exact output rate (NTSC rates as /1.001), never above the project rate.
    func rate(for f: VideoFormat) -> Double {
        guard let r = fps else { return f.exactFPS }
        return min(VideoFormat(fps: r).exactFPS, f.exactFPS)
    }

    /// Average video bitrate in bits/s.
    func bitrate(for f: VideoFormat) -> Int {
        if let m = videoMbps { return Int(m * 1_000_000) }
        let (w, h) = size(for: f)
        return Int(Double(w * h) * rate(for: f) * (codec == .hevc ? 0.15 : 0.25))   // ≈15 Mbps at 1080p30 for H.264
    }

    var directory: URL {
        folder.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
    }

    func summary(for f: VideoFormat) -> String {
        let (w, h) = size(for: f)
        let rate = VideoFormat.rateLabel(fps.map { min($0, f.fps) } ?? f.fps)
        let br = codec == .h264 || codec == .hevc ? String(format: " · %.1f Mbps", Double(bitrate(for: f)) / 1e6) : ""
        return "\(codec.rawValue) · \(w)×\(h) · \(rate) fps\(br) · AAC \(audioKbps) kbps"
    }
}

struct InputSettings: Codable, Equatable {
    var placement = Placement()
    var layers: [Layer] = []
    var color = ColorAdjust()
    var key = ChromaKey()
    var audio = AudioFX()
    var loop = true

    static let maxLayers = 10
}

// MARK: - Image processing (render thread)

extension CIImage {
    /// Crop by % of each side of the current extent.
    func cropped(_ p: Placement) -> CIImage {
        guard p.cropLeft + p.cropRight + p.cropTop + p.cropBottom > 0, !extent.isInfinite else { return self }
        let e = extent
        return cropped(to: CGRect(x: e.minX + e.width * p.cropLeft / 100, y: e.minY + e.height * p.cropBottom / 100,
                                  width: e.width * max(0, 1 - (p.cropLeft + p.cropRight) / 100),
                                  height: e.height * max(0, 1 - (p.cropTop + p.cropBottom) / 100)))
    }

    /// Zoom and rotate about the canvas centre, then offset; then alpha.
    func placed(_ p: Placement, canvas: CGSize) -> CIImage {
        guard p.x != 0 || p.y != 0 || p.z != 1 || p.rotation != 0 || p.alpha < 1 else { return self }
        let cx = canvas.width / 2, cy = canvas.height / 2
        let t = CGAffineTransform(translationX: -cx, y: -cy)
            .concatenating(.init(scaleX: p.z, y: p.z))
            .concatenating(.init(rotationAngle: -p.rotation * .pi / 180))
            .concatenating(.init(translationX: cx + canvas.width * p.x / 100, y: cy - canvas.height * p.y / 100))
        return transformed(by: t).opacity(p.alpha)
    }

    func colorAdjusted(_ c: ColorAdjust) -> CIImage {
        guard c != ColorAdjust() else { return self }
        var out = applyingFilter("CIColorControls", parameters: [
            kCIInputBrightnessKey: c.brightness, kCIInputContrastKey: c.contrast, kCIInputSaturationKey: c.saturation,
        ])
        if c.hue != 0 { out = out.applyingFilter("CIHueAdjust", parameters: [kCIInputAngleKey: c.hue * .pi / 180]) }
        return out
    }
}

/// 3D LUT for chroma keying: alpha from the distance to the key colour in the CbCr plane, with spill suppression.
enum KeyCube {
    static let size = 32

    static func make(_ k: ChromaKey) -> Data {
        let key = NSColor(hex: k.color)?.usingColorSpace(.sRGB) ?? .green
        let (kcb, kcr) = cbcr(Double(key.redComponent), Double(key.greenComponent), Double(key.blueComponent))
        let n = size
        var cube = [Float](repeating: 0, count: n * n * n * 4)
        var i = 0
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    var (R, G, B) = (Double(r) / Double(n - 1), Double(g) / Double(n - 1), Double(b) / Double(n - 1))
                    let (cb, cr) = cbcr(R, G, B)
                    let d = hypot(cb - kcb, cr - kcr)
                    let a = smoothstep(k.tolerance, k.tolerance + max(0.001, k.softness), d)
                    // Spill: pull the key's dominant channel down towards the other two near the key colour.
                    let s = k.spill * (1 - smoothstep(k.tolerance, k.tolerance + 0.4, d))
                    if key.greenComponent >= key.blueComponent { G -= s * max(0, G - max(R, B)) } else { B -= s * max(0, B - max(R, G)) }
                    cube[i] = Float(R * a); cube[i + 1] = Float(G * a); cube[i + 2] = Float(B * a); cube[i + 3] = Float(a)
                    i += 4
                }
            }
        }
        return cube.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    static func cbcr(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double) {
        (-0.1687 * r - 0.3313 * g + 0.5 * b, 0.5 * r - 0.4187 * g - 0.0813 * b)
    }

    static func smoothstep(_ e0: Double, _ e1: Double, _ x: Double) -> Double {
        let t = max(0, min(1, (x - e0) / (e1 - e0)))
        return t * t * (3 - 2 * t)
    }
}

extension CIImage {
    func keyed(cube: Data) -> CIImage {
        applyingFilter("CIColorCubeWithColorSpace", parameters: [
            "inputCubeDimension": KeyCube.size, "inputCubeData": cube,
            "inputColorSpace": CGColorSpace(name: CGColorSpace.sRGB)!,
        ])
    }
}
