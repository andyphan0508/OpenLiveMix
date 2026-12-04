import AVFoundation
import AppKit
import CoreImage
import Metal

enum TransitionKind: String, CaseIterable { case cut = "Cut", fade = "Fade", wipe = "Wipe", slide = "Slide", zoom = "Zoom" }

/// What the render thread needs, copied under a lock once per tick.
struct RenderState {
    struct Transition { var from: UUID?; var kind: TransitionKind; var start: Double; var duration: Double }
    struct Overlay { var input: UUID?; var on = false; var changed = 0.0 }
    /// T-bar in progress: `to` is the Preview input being faded in by hand.
    struct Manual { var from: UUID?; var to: UUID?; var kind: TransitionKind; var position: Double }
    var format = VideoFormat()
    var inputs: [UUID: Input] = [:]
    var program: UUID?
    var preview: UUID?
    var transition: Transition?
    var manual: Manual?
    var overlays = Array(repeating: Overlay(), count: 4)
    var ftb = false, ftbChanged = 0.0
    var recorder: Recorder?
    var streamer: Streamer?
}

/// Latest rendered frame, shared by views, external output, recorder and streamer.
final class FrameSlot {
    private let lock = NSLock()
    private var buffer: CVPixelBuffer?
    var image: CIImage? { lock.withLock { buffer.map { CIImage(cvPixelBuffer: $0) } } }
    var pixelBuffer: CVPixelBuffer? { lock.withLock { buffer } }
    func set(_ b: CVPixelBuffer) { lock.withLock { buffer = b } }
}

enum GPU {
    static let device = MTLCreateSystemDefaultDevice()!
    static let context = CIContext(mtlDevice: device, options: [
        .cacheIntermediates: false,
        .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
    ])
}

final class Mixer: ObservableObject {
    static let overlayFade = 0.4

    @Published private(set) var inputs: [Input] = []
    @Published private(set) var sources: [DataSource] = []
    @Published private(set) var program: UUID?
    @Published private(set) var preview: UUID?
    @Published private(set) var overlays: [UUID?] = [nil, nil, nil, nil]
    @Published private(set) var ftb = false
    @Published private(set) var format = VideoFormat()
    @Published private(set) var tbar = 0.0
    @Published var tbarKind = TransitionKind.fade
    @Published var duration = 0.5
    @Published var projectURL: URL?
    @Published private(set) var stats = ""
    @Published private(set) var recording: Recorder?
    @Published private(set) var streaming: Streamer?

    let audio = AudioMixer()
    let programOut = FrameSlot()
    let previewOut = FrameSlot()
    private(set) var api: WebAPI?

    private let lock = NSLock()
    private var rs = RenderState()
    private let renderQueue = DispatchQueue(label: "render", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var clock: Timer?
    // Render-thread only:
    private var programPool: CVPixelBufferPool?
    private var previewPool: CVPixelBufferPool?
    private var poolFormat: VideoFormat?
    private var renderTimes: [Double] = []
    private var lastStats = 0.0
    /// 1×2 tile, white on CI row 0, black on row 1: rows counted from the top, even rows = top field.
    private let fieldMask: CIImage = {
        let px: [UInt8] = [0, 0, 0, 255, 255, 255, 255, 255]
        let cg = CGImage(width: 1, height: 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4,
                         space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                         provider: CGDataProvider(data: Data(px) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        return CIImage(cgImage: cg).samplingNearest().applyingFilter("CIAffineTile", parameters: [kCIInputTransformKey: CGAffineTransform.identity])
    }()
    private let tokenRegex = try! NSRegularExpression(pattern: #"\{\{\s*([^.{}]+?)\.([^{}\[\]]+?)\s*(?:\[\s*(\*|\d+)\s*\])?\s*\}\}"#)
    private let clockRegex = try! NSRegularExpression(pattern: #"\{\{\s*(time|date|countdownto)\s*(?::\s*([^}]*?))?\s*\}\}"#, options: .caseInsensitive)

    init(apiPort: UInt16? = 8088, startClock: Bool = true) {
        if let apiPort { api = WebAPI(port: apiPort, mixer: self) }
        if startClock {
            startRenderClock()
            // Clock/countdown tokens: titles re-resolve every second and only re-render when the text changed.
            clock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refreshTitles() }
        }
        audio.onMasterBuffer = { [weak self] buf, when in
            guard let self else { return }
            let t = when.isHostTimeValid ? AVAudioTime.seconds(forHostTime: when.hostTime) : CACurrentMediaTime()
            let (rec, str) = self.lock.withLock { (self.rs.recorder, self.rs.streamer) }
            rec?.appendAudio(buf, at: t)
            str?.appendAudio(buf, when: when)
        }
    }

    // MARK: format

    /// Change output resolution / frame rate / scan. Refused while recording or streaming.
    @discardableResult
    func setFormat(_ f: VideoFormat) -> Bool {
        guard recording == nil, streaming == nil, f.width > 0, f.height > 0, f.fps > 0 else { return false }
        format = f
        sync { $0.format = f }
        for case let t as TitleInput in inputs { t.format = f }
        timer?.schedule(deadline: .now(), repeating: 1 / f.exactFPS, leeway: .milliseconds(1))
        return true
    }

    // MARK: inputs

    func add(_ input: Input) {
        if let title = input as? TitleInput {
            title.resolve = { [weak self] in self?.resolve($0) ?? $0 }
            title.format = format
            title.refresh(force: true)
        }
        inputs.append(input)
        sync { $0.inputs[input.id] = input }
        if preview == nil { setPreview(input.id) }
    }

    func remove(_ input: Input) {
        input.stop()
        if let ch = input.audio { audio.remove(ch) }
        inputs.removeAll { $0 === input }
        for other in inputs where other.settings.layers.contains(where: { $0.input == input.id }) {
            for i in other.settings.layers.indices where other.settings.layers[i].input == input.id { other.settings.layers[i].input = nil }
        }
        sync { s in
            s.inputs[input.id] = nil
            if s.program == input.id { s.program = nil }
            if s.preview == input.id { s.preview = nil }
            for i in s.overlays.indices where s.overlays[i].input == input.id { s.overlays[i] = .init() }
        }
        publishState()
    }

    func move(from: IndexSet, to: Int) { inputs.move(fromOffsets: from, toOffset: to) }

    /// Resolve a vMix-style Input parameter: 1-based number, name, or id.
    func input(_ key: String?) -> Input? {
        guard let key, !key.isEmpty else { return nil }
        if let n = Int(key), inputs.indices.contains(n - 1) { return inputs[n - 1] }
        return inputs.first { $0.name.caseInsensitiveCompare(key) == .orderedSame || $0.id.uuidString.caseInsensitiveCompare(key) == .orderedSame }
    }

    func number(of id: UUID?) -> Int? { inputs.firstIndex { $0.id == id }.map { $0 + 1 } }

    // MARK: switching

    func setPreview(_ id: UUID?) { sync { $0.preview = id; $0.manual = nil }; tbar = 0; publishState() }

    /// Put an input straight on air with a cut (vMix "ActiveInput").
    func setProgram(_ id: UUID?) { sync { $0.program = id; $0.transition = nil; $0.manual = nil }; tbar = 0; publishState() }

    /// Swap Preview into Program with a transition (Program goes back to Preview, like vMix).
    func transition(_ kind: TransitionKind, duration d: Double? = nil, to id: UUID? = nil) {
        let now = CACurrentMediaTime()
        sync { s in
            if let id { s.preview = id }
            guard s.preview != nil else { return }
            let old = s.program
            s.program = s.preview
            s.preview = old ?? s.preview
            s.manual = nil
            s.transition = kind == .cut ? nil : .init(from: old, kind: kind, start: now, duration: d ?? duration)
        }
        tbar = 0
        publishState()
    }

    /// Manual transition (T-bar), 0…1 with `tbarKind`. Reaching 1 completes the swap; going back to 0 cancels.
    func setTBar(_ p: Double) {
        let p = max(0, min(1, p))
        tbar = p
        if p >= 1 {
            sync { s in
                guard s.manual != nil || s.preview != nil else { return }
                let old = s.program
                s.program = s.manual?.to ?? s.preview
                s.preview = old ?? s.preview
                s.manual = nil
                s.transition = nil
            }
            tbar = 0
        } else {
            sync { s in
                if p <= 0 { s.manual = nil; return }
                if s.manual == nil { s.manual = .init(from: s.program, to: s.preview, kind: tbarKind == .cut ? .fade : tbarKind, position: p) } else { s.manual?.position = p }
            }
        }
        publishState()
    }

    /// Toggle overlay channel n (0…3). With an input: show it (or hide if it's already showing). Without: toggle current.
    func overlay(_ n: Int, input id: UUID? = nil, on: Bool? = nil) {
        guard (0..<4).contains(n) else { return }
        let now = CACurrentMediaTime()
        sync { s in
            var o = s.overlays[n]
            let target = id ?? o.input
            guard target != nil else { return }
            let show = on ?? !(o.on && o.input == target)
            if show && o.input != target { o.input = target }
            if o.on != show { o.on = show; o.changed = now }
            s.overlays[n] = o
        }
        publishState()
    }

    func fadeToBlack() {
        let now = CACurrentMediaTime()
        sync { $0.ftb.toggle(); $0.ftbChanged = now }
        publishState()
    }

    private func sync(_ body: (inout RenderState) -> Void) { lock.withLock { body(&rs) } }

    private func publishState() {
        let s = lock.withLock { rs }
        program = s.program
        preview = s.preview
        overlays = s.overlays.map { $0.on ? $0.input : nil }
        ftb = s.ftb
        // vMix "Audio Auto": inputs set to follow video are live only while on air (Program or an overlay).
        let onAir = Set([s.program] + overlays + [s.manual?.to]).compactMap { $0 }
        for i in inputs where i.settings.audio.followVideo {
            if let ch = i.audio, ch.muted == onAir.contains(i.id) { ch.muted = !onAir.contains(i.id) }
        }
    }

    // MARK: data sources

    func addSource(_ src: DataSource) {
        src.onChange = { [weak self] in self?.refreshTitles() }
        sources.append(src)
        src.start()
    }

    func removeSource(_ src: DataSource) {
        src.stop()
        sources.removeAll { $0 === src }
        refreshTitles()
    }

    func source(_ name: String) -> DataSource? {
        sources.first { $0.name.caseInsensitiveCompare(name.trimmingCharacters(in: .whitespaces)) == .orderedSame }
    }

    func refreshTitles() {
        for case let t as TitleInput in inputs { t.refresh() }
    }

    /// Expands data tokens {{Source.Column}}, {{Source.Column[n]}} (1-based row), {{Source.Column[*]}} (all rows),
    /// and clock tokens {{Time}}, {{Time:HH:mm}}, {{Date}}, {{Date:dd/MM/yyyy}}, {{CountdownTo:19:30}}.
    func resolve(_ text: String, now: Date = Date()) -> String {
        guard text.contains("{{") else { return text }
        let clocked = replace(clockRegex, in: text) { m, ns in
            let kind = ns.substring(with: m.range(at: 1)).lowercased()
            let arg = m.range(at: 2).location == NSNotFound ? nil : ns.substring(with: m.range(at: 2))
            switch kind {
            case "countdownto": return Self.countdown(to: arg ?? "", now: now) ?? ns.substring(with: m.range)
            default:
                let f = DateFormatter()
                f.dateFormat = arg ?? (kind == "time" ? "HH:mm:ss" : "dd/MM/yyyy")
                return f.string(from: now)
            }
        }
        return replace(tokenRegex, in: clocked) { m, ns in
            let srcName = ns.substring(with: m.range(at: 1)), col = ns.substring(with: m.range(at: 2))
            let idx = m.range(at: 3).location == NSNotFound ? nil : ns.substring(with: m.range(at: 3))
            guard let src = source(srcName) else { return ns.substring(with: m.range) }
            switch idx {
            case "*"?: return src.allValues(col).joined(separator: "   •   ")
            case let n?: return src.value(col, row: (Int(n) ?? 1) - 1) ?? ""
            case nil: return src.value(col) ?? ""
            }
        }
    }

    private func replace(_ re: NSRegularExpression, in text: String, _ f: (NSTextCheckingResult, NSString) -> String) -> String {
        let ns = text as NSString
        var out = "", last = 0
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            out += f(m, ns)
            last = m.range.location + m.range.length
        }
        return out + ns.substring(from: last)
    }

    /// Time left until the next HH:mm (today, else tomorrow) as H:MM:SS or MM:SS.
    static func countdown(to hhmm: String, now: Date) -> String? {
        let p = hhmm.split(separator: ":").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard p.count >= 2 else { return nil }
        let cal = Calendar.current
        guard var target = cal.date(bySettingHour: p[0], minute: p[1], second: p.count > 2 ? p[2] : 0, of: now) else { return nil }
        if target < now { target = cal.date(byAdding: .day, value: 1, to: target)! }
        let s = Int(target.timeIntervalSince(now).rounded(.down))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
    }

    // MARK: output

    func startRecording(to url: URL, codec: Recorder.Codec = Recorder.Codec(rawValue: UserDefaults.standard.string(forKey: "recordCodec") ?? "") ?? .h264) throws {
        guard recording == nil else { return }
        let r = try Recorder(url: url, format: format, codec: codec, audioFormat: audio.masterFormat)
        recording = r
        sync { $0.recorder = r }
    }

    func stopRecording(_ done: @escaping (URL) -> Void = { _ in }) {
        guard let r = recording else { return }
        recording = nil
        sync { $0.recorder = nil }
        r.finish(done)
    }

    func startStreaming(url: String, key: String, bitrate: Int) {
        guard streaming == nil else { return }
        let s = Streamer(format: format)
        streaming = s
        sync { $0.streamer = s }
        Task { @MainActor in
            await s.start(url: url, key: key, bitrate: bitrate)
            if case .failed = s.state { self.streaming = nil; self.sync { $0.streamer = nil } }
        }
    }

    func stopStreaming() {
        guard let s = streaming else { return }
        streaming = nil
        sync { $0.streamer = nil }
        Task { await s.stop() }
    }

    /// Saves the current Program frame as PNG (vMix "Snapshot"). Default: ~/Pictures/OpenLiveMix <date>.png
    @discardableResult
    func snapshot(to url: URL? = nil) -> URL? {
        let img = programOut.image ?? compose(at: CACurrentMediaTime()).program
        guard let cg = GPU.context.createCGImage(img, from: img.extent),
              let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { return nil }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let dest = url ?? FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OpenLiveMix \(f.string(from: Date())).png")
        return (try? png.write(to: dest)) != nil ? dest : nil
    }

    // MARK: render

    private func startRenderClock() {
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: renderQueue)
        t.schedule(deadline: .now(), repeating: 1 / format.exactFPS, leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func tick() {
        let t = CACurrentMediaTime()
        let f = lock.withLock { rs.format }
        if poolFormat != f {
            programPool = Self.makePool(f.width, f.height)
            previewPool = Self.makePool(f.width / 2, f.height / 2)
            poolFormat = f
        }
        var (prog, prev) = compose(at: t)
        if f.interlaced {
            // Weave: top field (even rows from the top) sampled at t, bottom field half a frame later.
            prog = weave(top: prog, bottom: compose(at: t + 0.5 / f.exactFPS).program, canvas: f.rect)
        }
        let (rec, str) = lock.withLock { (rs.recorder, rs.streamer) }
        if let pb = render(prog, pool: programPool, canvas: f.size) {
            if f.interlaced {
                CVBufferSetAttachment(pb, kCVImageBufferFieldCountKey, 2 as CFNumber, .shouldPropagate)
                CVBufferSetAttachment(pb, kCVImageBufferFieldDetailKey, kCVImageBufferFieldDetailTemporalTopFirst, .shouldPropagate)
            }
            programOut.set(pb)
            rec?.appendVideo(pb, at: t)
            str?.appendVideo(pb, at: t)
        }
        if let pb = render(prev, pool: previewPool, canvas: f.size) { previewOut.set(pb) }
        let dt = CACurrentMediaTime() - t
        renderTimes.append(dt)
        if t - lastStats > 0.5 {
            let avg = renderTimes.reduce(0, +) / Double(renderTimes.count) * 1000
            let fps = Double(renderTimes.count) / max(0.001, t - lastStats)
            renderTimes.removeAll(keepingCapacity: true)
            lastStats = t
            let text = String(format: "%@  FPS %.1f  Render %.1f ms", f.label, fps, avg)
            DispatchQueue.main.async { self.stats = text }
        }
    }

    /// Interlaced frame: even rows (counted from the top) from `top`, odd rows from `bottom`.
    func weave(top: CIImage, bottom: CIImage, canvas: CGRect) -> CIImage {
        let mask = Int(canvas.height) % 2 == 0 ? fieldMask : fieldMask.transformed(by: .init(translationX: 0, y: 1))
        return bottom.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: top, kCIInputMaskImageKey: mask]).cropped(to: canvas)
    }

    /// One input as it appears on the canvas: processed source, fitted, placed, then its layers on top.
    /// `visited` stops layer cycles (A shows B shows A); nesting is capped at 4.
    private func renderInput(_ id: UUID?, _ s: RenderState, _ t: Double, visited: Set<UUID> = []) -> CIImage? {
        guard let id, !visited.contains(id), visited.count < 4, let input = s.inputs[id] else { return nil }
        let set = input.renderSettings
        let size = s.format.size
        var src = input.processed(at: t)
        if src?.extent.isInfinite == true { src = src?.cropped(to: s.format.rect) }   // colour inputs
        // Crop after fitting, like vMix: the edges are removed and the picture stays where it was.
        var out = src?.fitted(to: size).cropped(set.placement).placed(set.placement, canvas: size)
        for layer in set.layers where layer.visible {
            guard let li = renderInput(layer.input, s, t, visited: visited.union([id])) else { continue }
            let placed = li.cropped(to: s.format.rect).cropped(layer.placement).placed(layer.placement, canvas: size)
            out = placed.composited(over: out ?? .empty())
        }
        return out
    }

    /// Thumbnail of an input with its settings and layers.
    func inputImage(_ id: UUID, at t: Double) -> CIImage? {
        let s = lock.withLock { rs }
        return renderInput(id, s, t)?.cropped(to: s.format.rect)
    }

    /// Builds Program and Preview images for host time t. Also used by the self-test.
    func compose(at t: Double) -> (program: CIImage, preview: CIImage) {
        var s = lock.withLock { rs }
        if let tr = s.transition, t - tr.start >= tr.duration {
            lock.withLock { if rs.transition?.start == tr.start { rs.transition = nil } }
            s.transition = nil
        }
        let canvas = s.format.rect
        let black = CIImage(color: .black).cropped(to: canvas)
        func img(_ id: UUID?) -> CIImage? { renderInput(id, s, t) }

        var main = img(s.program) ?? black
        var mix: (from: UUID?, kind: TransitionKind, p: Double)?
        if let m = s.manual { main = img(m.to) ?? black; mix = (m.from, m.kind, m.position) }
        else if let tr = s.transition { mix = (tr.from, tr.kind, min(1, max(0, (t - tr.start) / tr.duration))) }
        if let (fromID, kind, p) = mix {
            let from = (img(fromID) ?? black).composited(over: black)
            main = main.composited(over: black).cropped(to: canvas)
            switch kind {
            case .fade, .cut: main = main.opacity(p).composited(over: from)
            case .wipe: main = main.cropped(to: CGRect(x: 0, y: 0, width: canvas.width * p, height: canvas.height)).composited(over: from)
            case .slide:
                let e = 1 - pow(1 - p, 3)
                main = main.transformed(by: .init(translationX: canvas.width * (1 - e), y: 0))
                    .composited(over: from.transformed(by: .init(translationX: -canvas.width * e, y: 0)))
            case .zoom:
                let e = max(0.001, 1 - pow(1 - p, 3))
                main = main.placed(Placement(z: e, alpha: p), canvas: canvas.size).composited(over: from)
            }
        }
        var overlays = CIImage.empty()
        for o in s.overlays {
            let a = o.on ? min(1, (t - o.changed) / Self.overlayFade) : 1 - min(1, (t - o.changed) / Self.overlayFade)
            guard a > 0, let im = img(o.input) else { continue }
            overlays = im.opacity(a).composited(over: overlays)
        }
        var program = overlays.composited(over: main.composited(over: black)).cropped(to: canvas)
        let f = min(1, (t - s.ftbChanged) / duration)
        let ftbAlpha = s.ftb ? f : 1 - f
        if ftbAlpha > 0 { program = black.opacity(ftbAlpha).composited(over: program) }
        let preview = (img(s.preview) ?? black).composited(over: black).cropped(to: canvas)
        return (program, preview)
    }

    private func render(_ image: CIImage, pool: CVPixelBufferPool?, canvas: CGSize) -> CVPixelBuffer? {
        guard let pool else { return nil }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        guard let pb else { return nil }
        let k = Double(CVPixelBufferGetWidth(pb)) / canvas.width
        let scaled = k == 1 ? image : image.transformed(by: .init(scaleX: k, y: k))
        _ = try? GPU.context.startTask(toRender: scaled, to: CIRenderDestination(pixelBuffer: pb)).waitUntilCompleted()
        return pb
    }

    private static func makePool(_ w: Int, _ h: Int) -> CVPixelBufferPool? {
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 6] as CFDictionary, [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ] as CFDictionary, &pool)
        return pool
    }
}

extension CIImage {
    func opacity(_ a: Double) -> CIImage {
        a >= 1 ? self : applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: a)])
    }
}
