import AppKit
import CoreImage


/// One graphic element of a title. `text` may contain data tokens: {{Source.Column}}, {{Source.Column[2]}} (row), {{Source.Column[*]}} (all rows).
struct TitleElement: Codable, Identifiable, Hashable {
    enum Kind: String, Codable, CaseIterable { case text, box, ticker }
    enum Align: String, Codable, CaseIterable { case left, center, right }

    var id = UUID()
    var name: String
    var kind: Kind = .text
    var text = ""
    var x = 0.0, y = 0.0, w = 400.0, h = 80.0   // canvas pixels, top-left origin
    var fontSize = 48.0
    var bold = true
    var color = "#FFFFFF"
    var background = "#00000000"
    var align: Align = .left
    var speed = 150.0   // ticker px/s
}

struct TitleTemplate: Codable {
    var name: String
    var elements: [TitleElement]

    static let presets: [TitleTemplate] = [
        TitleTemplate(name: "Lower Third", elements: [
            TitleElement(name: "Bar", kind: .box, x: 120, y: 820, w: 900, h: 150, background: "#5B2BD9E6"),
            TitleElement(name: "Headline", text: "Taylor Presents", x: 150, y: 830, w: 840, h: 70, fontSize: 52),
            TitleElement(name: "Description", text: "The Live Show", x: 150, y: 900, w: 840, h: 56, fontSize: 36, bold: false, color: "#E6E0FF"),
        ]),
        TitleTemplate(name: "News Ticker", elements: [
            TitleElement(name: "Label", text: "LIVE", x: 0, y: 1000, w: 180, h: 80, fontSize: 40, background: "#D92020FF", align: .center),
            TitleElement(name: "Ticker", kind: .ticker, text: "Breaking news goes here  •  Bind me to a data source with {{Source.Column[*]}}", x: 180, y: 1000, w: 1740, h: 80, fontSize: 40, background: "#000000CC"),
        ]),
        TitleTemplate(name: "Scoreboard", elements: [
            TitleElement(name: "Panel", kind: .box, x: 60, y: 50, w: 620, h: 90, background: "#101820E6"),
            TitleElement(name: "TeamA", text: "HOME", x: 80, y: 55, w: 200, h: 80, fontSize: 42),
            TitleElement(name: "ScoreA", text: "0", x: 280, y: 55, w: 90, h: 80, fontSize: 52, color: "#FFD400", align: .center),
            TitleElement(name: "ScoreB", text: "0", x: 370, y: 55, w: 90, h: 80, fontSize: 52, color: "#FFD400", align: .center),
            TitleElement(name: "TeamB", text: "AWAY", x: 460, y: 55, w: 200, h: 80, fontSize: 42, align: .right),
        ]),
        TitleTemplate(name: "Blank", elements: [
            TitleElement(name: "Text1", text: "Text", x: 160, y: 480, w: 1600, h: 120, fontSize: 72, align: .center),
        ]),
    ]
}

/// A title/graphics input. Static parts are rendered once into a cached image whenever a resolved text changes;
/// tickers are cached strips that only get translated per frame.
final class TitleInput: Input {
    @Published var template: TitleTemplate { didSet { refresh() } }
    /// Expands data tokens; set by the Mixer.
    var resolve: (String) -> String = { $0 }

    private let cacheLock = NSLock()
    private var staticLayer: CIImage?
    private var tickers: [(rect: CGRect, strip: CIImage, speed: Double)] = []
    private var lastResolved: [UUID: String] = [:]
    private let born = CACurrentMediaTime()
    /// Output format; titles render at its full resolution (set by the Mixer).
    var format = VideoFormat() { didSet { if format != oldValue { refresh(force: true) } } }

    init(template: TitleTemplate) {
        self.template = template
        super.init(name: template.name, kind: .title)
    }

    /// Re-resolve tokens; re-render only when something visible changed.
    func refresh(force: Bool = false) {
        var resolved: [UUID: String] = [:]
        for e in template.elements { resolved[e.id] = resolve(e.text) }
        guard force || resolved != lastResolved || staticLayer == nil else { return }
        lastResolved = resolved
        let (layer, strips) = TitleRenderer.render(template, texts: resolved, format: format)
        cacheLock.withLock { staticLayer = layer; tickers = strips }
    }

    func resolvedText(_ id: UUID) -> String { lastResolved[id] ?? "" }

    /// Set a field by element name (Web API SetText). Returns false if no such field.
    @discardableResult
    func setText(field: String, _ value: String) -> Bool {
        let key = field.replacingOccurrences(of: ".Text", with: "", options: [.caseInsensitive, .anchored, .backwards])
        guard let i = template.elements.firstIndex(where: { $0.name.caseInsensitiveCompare(key) == .orderedSame }) else { return false }
        template.elements[i].text = value
        return true
    }

    override func frame(at hostTime: CFTimeInterval) -> CIImage? {
        let (layer, strips) = cacheLock.withLock { (staticLayer, tickers) }
        guard var out = layer else { return nil }
        let t = hostTime - born
        for tk in strips {
            let stripW = tk.strip.extent.width
            guard stripW > 0 else { continue }
            let offset = (t * tk.speed).truncatingRemainder(dividingBy: stripW)
            var x = tk.rect.minX - offset
            while x < tk.rect.maxX {
                out = tk.strip.transformed(by: .init(translationX: x, y: tk.rect.minY)).cropped(to: tk.rect).composited(over: out)
                x += stripW
            }
        }
        return out
    }
}

enum TitleRenderer {
    /// Returns the static layer (output sized, transparent) and ticker strips with their rects in CI (bottom-left) pixels.
    /// Element coordinates are in the 1920-wide design space and scaled to the output resolution.
    static func render(_ t: TitleTemplate, texts: [UUID: String], format: VideoFormat) -> (CIImage, [(rect: CGRect, strip: CIImage, speed: Double)]) {
        let k = Double(format.width) / Design.width
        let img = draw(width: format.width, height: format.height, scale: k) { ctx in
            for e in t.elements {
                let r = CGRect(x: e.x, y: e.y, width: e.w, height: e.h)
                if let bg = NSColor(hex: e.background), bg.alphaComponent > 0 {
                    ctx.setFillColor(bg.cgColor)
                    ctx.fill(r)
                }
                if e.kind == .text { drawText(texts[e.id] ?? "", e, in: r.insetBy(dx: 12, dy: 0)) }
            }
        }
        var strips: [(CGRect, CIImage, Double)] = []
        for e in t.elements where e.kind == .ticker {
            let str = attributed((texts[e.id] ?? "") + "      ", e)
            let width = max(1, ceil(str.size().width * k))
            let strip = draw(width: Int(width), height: Int((e.h * k).rounded()), scale: k) { _ in
                let sz = str.size()
                str.draw(at: CGPoint(x: 0, y: (e.h - sz.height) / 2))
            }
            let rect = CGRect(x: e.x * k, y: Double(format.height) - (e.y + e.h) * k, width: e.w * k, height: e.h * k)
            strips.append((rect, CIImage(cgImage: strip), e.speed * k))
        }
        return (CIImage(cgImage: img), strips)
    }

    static func attributed(_ s: String, _ e: TitleElement) -> NSAttributedString {
        let p = NSMutableParagraphStyle()
        p.alignment = e.align == .left ? .left : e.align == .center ? .center : .right
        p.lineBreakMode = .byTruncatingTail
        return NSAttributedString(string: s, attributes: [
            .font: NSFont.systemFont(ofSize: e.fontSize, weight: e.bold ? .bold : .regular),
            .foregroundColor: NSColor(hex: e.color) ?? .white,
            .paragraphStyle: p,
        ])
    }

    static func drawText(_ s: String, _ e: TitleElement, in r: CGRect) {
        let str = attributed(s, e)
        let h = min(r.height, str.boundingRect(with: r.size, options: [.usesLineFragmentOrigin]).height)
        str.draw(with: CGRect(x: r.minX, y: r.minY + (r.height - h) / 2, width: r.width, height: h), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    /// Top-left-origin drawing into a transparent bitmap.
    static func draw(width: Int, height: Int, scale: Double = 1, _ body: (CGContext) -> Void) -> CGImage {
        let cg = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                           space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        cg.translateBy(x: 0, y: CGFloat(height))
        cg.scaleBy(x: scale, y: -scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
        body(cg)
        NSGraphicsContext.restoreGraphicsState()
        return cg.makeImage()!
    }
}

extension NSColor {
    /// #RRGGBB or #RRGGBBAA
    convenience init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6 || s.count == 8, let v = UInt64(s, radix: 16) else { return nil }
        let rgba = s.count == 6 ? (v << 8) | 0xFF : v
        self.init(srgbRed: CGFloat((rgba >> 24) & 0xFF) / 255, green: CGFloat((rgba >> 16) & 0xFF) / 255,
                  blue: CGFloat((rgba >> 8) & 0xFF) / 255, alpha: CGFloat(rgba & 0xFF) / 255)
    }

    var hexString: String {
        let c = usingColorSpace(.sRGB) ?? self
        let v = [c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent].map { Int(round($0 * 255)) }
        return String(format: "#%02X%02X%02X%02X", v[0], v[1], v[2], v[3])
    }
}
