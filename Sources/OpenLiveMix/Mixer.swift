import AVFoundation
import AppKit
import CoreImage
import Metal

enum TransitionKind: String, CaseIterable { case cut = "Cut", fade = "Fade", wipe = "Wipe", slide = "Slide" }

/// What the render thread needs, copied under a lock once per tick.
struct RenderState {
    struct Transition { var from: UUID?; var kind: TransitionKind; var start: Double; var duration: Double }
    struct Overlay { var input: UUID?; var on = false; var changed = 0.0 }
    var inputs: [UUID: Input] = [:]
    var program: UUID?
    var preview: UUID?
    var transition: Transition?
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
    static let fps = 30.0
    static let overlayFade = 0.4

    @Published private(set) var inputs: [Input] = []
    @Published private(set) var sources: [DataSource] = []
    @Published private(set) var program: UUID?
    @Published private(set) var preview: UUID?
    @Published private(set) var overlays: [UUID?] = [nil, nil, nil, nil]
    @Published private(set) var ftb = false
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
    private let programPool = makePool(1920, 1080)
    private let previewPool = makePool(960, 540)
    private var renderTimes: [Double] = []
    private var lastStats = 0.0
    private let black = CIImage(color: .black).cropped(to: Canvas.rect)
    private var tokenRegex = try! NSRegularExpression(pattern: #"\{\{\s*([^.{}]+?)\.([^{}\[\]]+?)\s*(?:\[\s*(\*|\d+)\s*\])?\s*\}\}"#)

    init(apiPort: UInt16? = 8088, startClock: Bool = true) {
        if let apiPort { api = WebAPI(port: apiPort, mixer: self) }
        if startClock { startRenderClock() }
        audio.onMasterBuffer = { [weak self] buf, when in
            guard let self else { return }
            let t = when.isHostTimeValid ? AVAudioTime.seconds(forHostTime: when.hostTime) : CACurrentMediaTime()
            let (rec, str) = self.lock.withLock { (self.rs.recorder, self.rs.streamer) }
            rec?.appendAudio(buf, at: t)
            str?.appendAudio(buf, when: when)
        }
    }

    // MARK: inputs

    func add(_ input: Input) {
        if let title = input as? TitleInput {
            title.resolve = { [weak self] in self?.resolve($0) ?? $0 }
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

    func setPreview(_ id: UUID?) { sync { $0.preview = id }; publishState() }

    /// Put an input straight on air with a cut (vMix "ActiveInput").
    func setProgram(_ id: UUID?) { sync { $0.program = id; $0.transition = nil }; publishState() }

    /// Swap Preview into Program with a transition (Program goes back to Preview, like vMix).
    func transition(_ kind: TransitionKind, duration d: Double? = nil, to id: UUID? = nil) {
        let now = CACurrentMediaTime()
        sync { s in
            if let id { s.preview = id }
            guard s.preview != nil else { return }
            let old = s.program
            s.program = s.preview
            s.preview = old ?? s.preview
            s.transition = kind == .cut ? nil : .init(from: old, kind: kind, start: now, duration: d ?? duration)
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

    /// Expands {{Source.Column}}, {{Source.Column[n]}} (1-based row) and {{Source.Column[*]}} (all rows joined).
    func resolve(_ text: String) -> String {
        guard text.contains("{{") else { return text }
        let ns = text as NSString
        var out = ""
        var last = 0
        for m in tokenRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            last = m.range.location + m.range.length
            let srcName = ns.substring(with: m.range(at: 1)), col = ns.substring(with: m.range(at: 2))
            let idx = m.range(at: 3).location == NSNotFound ? nil : ns.substring(with: m.range(at: 3))
            guard let src = source(srcName) else { out += ns.substring(with: m.range); continue }
            switch idx {
            case "*"?: out += src.allValues(col).joined(separator: "   •   ")
            case let n?: out += src.value(col, row: (Int(n) ?? 1) - 1) ?? ""
            case nil: out += src.value(col) ?? ""
            }
        }
        out += ns.substring(from: last)
        return out
    }

    // MARK: output

    func startRecording(to url: URL) throws {
        guard recording == nil else { return }
        let r = try Recorder(url: url, audioFormat: audio.masterFormat)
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
        let s = Streamer()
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

    // MARK: render

    private func startRenderClock() {
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: renderQueue)
        t.schedule(deadline: .now(), repeating: 1 / Self.fps, leeway: .milliseconds(1))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func tick() {
        let t = CACurrentMediaTime()
        let (prog, prev) = compose(at: t)
        let (rec, str) = lock.withLock { (rs.recorder, rs.streamer) }
        if let pb = render(prog, pool: programPool) {
            programOut.set(pb)
            rec?.appendVideo(pb, at: t)
            str?.appendVideo(pb, at: t)
        }
        if let pb = render(prev, pool: previewPool) { previewOut.set(pb) }
        let dt = CACurrentMediaTime() - t
        renderTimes.append(dt)
        if t - lastStats > 0.5 {
            let avg = renderTimes.reduce(0, +) / Double(renderTimes.count) * 1000
            let fps = Double(renderTimes.count) / max(0.001, t - lastStats)
            renderTimes.removeAll(keepingCapacity: true)
            lastStats = t
            let text = String(format: "1080p%.0f  FPS %.0f  Render %.1f ms", Self.fps, fps, avg)
            DispatchQueue.main.async { self.stats = text }
        }
    }

    /// Builds Program and Preview images for host time t. Also used by the self-test.
    func compose(at t: Double) -> (program: CIImage, preview: CIImage) {
        var s = lock.withLock { rs }
        if let tr = s.transition, t - tr.start >= tr.duration {
            lock.withLock { if rs.transition?.start == tr.start { rs.transition = nil } }
            s.transition = nil
        }
        func img(_ id: UUID?) -> CIImage? { id.flatMap { s.inputs[$0]?.frame(at: t) }.map { $0.fitted(to: Canvas.rect.size) } }

        var main = img(s.program) ?? black
        if let tr = s.transition {
            let p = min(1, max(0, (t - tr.start) / tr.duration))
            let from = img(tr.from) ?? black
            switch tr.kind {
            case .fade, .cut: main = main.opacity(p).composited(over: from)
            case .wipe: main = main.cropped(to: CGRect(x: 0, y: 0, width: Canvas.width * p, height: Canvas.height)).composited(over: from)
            case .slide:
                let e = 1 - pow(1 - p, 3)
                main = main.transformed(by: .init(translationX: Canvas.width * (1 - e), y: 0))
                    .composited(over: from.transformed(by: .init(translationX: -Canvas.width * e, y: 0))).cropped(to: Canvas.rect)
            }
        }
        var overlays = CIImage.empty()
        for o in s.overlays {
            let a = o.on ? min(1, (t - o.changed) / Self.overlayFade) : 1 - min(1, (t - o.changed) / Self.overlayFade)
            guard a > 0, let im = img(o.input) else { continue }
            overlays = im.opacity(a).composited(over: overlays)
        }
        var program = overlays.composited(over: main.composited(over: black)).cropped(to: Canvas.rect)
        let f = min(1, (t - s.ftbChanged) / duration)
        let ftbAlpha = s.ftb ? f : 1 - f
        if ftbAlpha > 0 { program = black.opacity(ftbAlpha).composited(over: program) }
        let preview = (img(s.preview) ?? black).composited(over: black).cropped(to: Canvas.rect)
        return (program, preview)
    }

    private func render(_ image: CIImage, pool: CVPixelBufferPool?) -> CVPixelBuffer? {
        guard let pool else { return nil }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        guard let pb else { return nil }
        let w = Double(CVPixelBufferGetWidth(pb))
        let scaled = w == Canvas.width ? image : image.transformed(by: .init(scaleX: w / Canvas.width, y: w / Canvas.width))
        let dest = CIRenderDestination(pixelBuffer: pb)
        _ = try? GPU.context.startTask(toRender: scaled, to: dest).waitUntilCompleted()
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
