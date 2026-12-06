import AVFoundation
import MetalKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - GPU monitor

/// Draws whatever `source` returns (aspect-fit) at its own frame rate. Used for Preview, Program, thumbnails, external output.
final class MonitorView: MTKView {
    private let source: () -> CIImage?
    private let queue = GPU.device.makeCommandQueue()!

    init(fps: Int, source: @escaping () -> CIImage?) {
        self.source = source
        super.init(frame: .zero, device: GPU.device)
        framebufferOnly = false
        colorPixelFormat = .bgra8Unorm
        preferredFramesPerSecond = fps
    }

    required init(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let size = drawableSize
        guard size.width > 0, size.height > 0, let d = currentDrawable, let cb = queue.makeCommandBuffer() else { return }
        var img = CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size))
        if let src = source() { img = src.fitted(to: size).composited(over: img) }
        let dest = CIRenderDestination(width: Int(size.width), height: Int(size.height), pixelFormat: colorPixelFormat, commandBuffer: cb) { d.texture }
        dest.colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        _ = try? GPU.context.startTask(toRender: img, to: dest)
        cb.present(d)
        cb.commit()
    }
}

struct Monitor: NSViewRepresentable {
    var fps = 30
    let source: () -> CIImage?
    func makeNSView(context: Context) -> MonitorView { MonitorView(fps: fps, source: source) }
    func updateNSView(_ v: MonitorView, context: Context) {}
}

/// Preview for sheets: a Metal view inside a SwiftUI sheet draws but never reaches the screen, so sheets get a CGImage instead.
struct SheetMonitor: View {
    var fps = 15.0
    var height: CGFloat = 540   // pixel height the frame is rendered at
    let source: () -> CIImage?
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1 / fps)) { _ in
            if let img = source(), img.extent.height > 0, !img.extent.isInfinite,
               let cg = GPU.context.createCGImage(img.transformed(by: .init(scaleX: height / img.extent.height, y: height / img.extent.height)),
                                                  from: img.extent.applying(.init(scaleX: height / img.extent.height, y: height / img.extent.height)).integral) {
                Image(decorative: cg, scale: 1).resizable().scaledToFit()
            } else {
                Color.black
            }
        }
    }
}

extension CIImage {
    func fitted(to size: CGSize) -> CIImage {
        let e = extent
        guard e.width > 0, e.height > 0, !e.isInfinite else { return self }
        let s = min(size.width / e.width, size.height / e.height)
        return transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)
            .concatenating(.init(scaleX: s, y: s))
            .concatenating(.init(translationX: (size.width - e.width * s) / 2, y: (size.height - e.height * s) / 2)))
    }
}

// MARK: - Main window

enum Sheet: Identifiable {
    case title(TitleInput), settings(Input), sources, stream, format, record, addInput
    var id: String {
        switch self {
        case .title(let t): t.id.uuidString
        case .settings(let i): "settings-" + i.id.uuidString
        case .sources: "sources"
        case .stream: "stream"
        case .format: "format"
        case .record: "record"
        case .addInput: "addInput"
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var mixer: Mixer
    @State private var sheet: Sheet?

    var body: some View {
        VStack(spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                MonitorPane(label: "PREVIEW", name: name(mixer.preview), tint: .orange, aspect: aspect) { mixer.previewOut.image }
                TransitionColumn()
                MonitorPane(label: "PROGRAM", name: name(mixer.program), tint: .green, aspect: aspect) { mixer.programOut.image }
            }
            HStack(alignment: .top, spacing: 8) {
                InputGrid(sheet: $sheet)
                AudioPanel(audio: mixer.audio).frame(width: 400)
            }
            BottomBar(sheet: $sheet)
        }
        .padding(8)
        .background(Color(white: 0.08))
        .preferredColorScheme(.dark)
        .sheet(item: $sheet) { s in
            switch s {
            case .title(let t): TitleEditor(title: t).environmentObject(mixer)
            case .sources: DataSourcesSheet().environmentObject(mixer)
            case .stream: StreamSheet().environmentObject(mixer)
            case .settings(let i): InputSettingsSheet(input: i).environmentObject(mixer)
            case .format: FormatSheet().environmentObject(mixer)
            case .record: RecordSheet().environmentObject(mixer)
            case .addInput: AddInputSheet().environmentObject(mixer)
            }
        }
    }

    private var aspect: Double { Double(mixer.format.width) / Double(mixer.format.height) }

    private func name(_ id: UUID?) -> String {
        guard let n = mixer.number(of: id) else { return "—" }
        return "\(n)  \(mixer.inputs[n - 1].name)"
    }
}

struct MonitorPane: View {
    let label: String, name: String, tint: Color
    var aspect = 16.0 / 9
    let source: () -> CIImage?
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(label).bold()
                Text(name).lineLimit(1)
                Spacer()
            }
            .font(.system(size: 12))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(tint.opacity(0.85))
            Monitor(source: source).aspectRatio(aspect, contentMode: .fit)
        }
        .border(tint, width: 2)
    }
}

struct TransitionColumn: View {
    @EnvironmentObject var mixer: Mixer
    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            buttons.frame(width: 90)
            VStack(spacing: 4) {
                Text("T-Bar").font(.caption2).foregroundStyle(.secondary)
                Fader(value: Binding(get: { Float(mixer.tbar) }, set: { mixer.setTBar(Double($0)) }))
                    .frame(maxHeight: 220)
                Menu(mixer.tbarKind.rawValue) {
                    ForEach(TransitionKind.allCases.filter { $0 != .cut }, id: \.self) { k in Button(k.rawValue) { mixer.tbarKind = k } }
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).font(.caption2).fixedSize()
                Spacer()
            }
            .frame(width: 40)
            .help("Drag to the top to take Preview to Program by hand")
        }
    }

    private var buttons: some View {
        VStack(spacing: 6) {
            ForEach(TransitionKind.allCases, id: \.self) { k in
                Button(k.rawValue) { mixer.transition(k) }.buttonStyle(MixButton())
            }
            Button("FTB") { mixer.fadeToBlack() }.buttonStyle(MixButton(on: mixer.ftb, onColor: .red))
            Divider()
            Text("Duration").font(.caption2).foregroundStyle(.secondary)
            Stepper(String(format: "%.1fs", mixer.duration), value: $mixer.duration, in: 0.1...5, step: 0.1).font(.caption)
            Divider()
            Text("Overlays").font(.caption2).foregroundStyle(.secondary)
            ForEach(0..<4, id: \.self) { i in
                Button("\(i + 1) " + (mixer.number(of: mixer.overlays[i]).map { "#\($0)" } ?? "off")) { mixer.overlay(i) }
                    .buttonStyle(MixButton(on: mixer.overlays[i] != nil, onColor: .blue))
            }
            Spacer()
        }
    }
}

struct MixButton: ButtonStyle {
    var on = false
    var onColor = Color.green
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .frame(maxWidth: .infinity, minHeight: 26)
            .background(on ? onColor : Color(white: configuration.isPressed ? 0.35 : 0.22))
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
    }
}

// MARK: - Inputs

struct InputGrid: View {
    @EnvironmentObject var mixer: Mixer
    @Binding var sheet: Sheet?
    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 210, maximum: 280), spacing: 8)], spacing: 8) {
                ForEach(Array(mixer.inputs.enumerated()), id: \.element.id) { i, input in
                    InputTile(input: input, number: i + 1, sheet: $sheet)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }
}

struct InputTile: View {
    @EnvironmentObject var mixer: Mixer
    @ObservedObject var input: Input
    let number: Int
    @Binding var sheet: Sheet?

    var body: some View {
        let onAir = mixer.program == input.id
        let cued = mixer.preview == input.id
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("\(number)").bold()
                Text(input.name).lineLimit(1)
                Spacer()
                Menu {
                    Button("Input Settings…") { sheet = .settings(input) }
                    if let t = input as? TitleInput { Button("Edit Title…") { sheet = .title(t) } }
                    if let v = input as? VideoInput { Button("Restart") { v.restart() } }
                    Button("Remove", role: .destructive) { mixer.remove(input) }
                } label: { Image(systemName: "gearshape") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
            .font(.system(size: 11))
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(onAir ? Color.green.opacity(0.8) : cued ? Color.orange.opacity(0.8) : Color(white: 0.2))

            Group {
                if input.kind == .audio, let ch = input.audio {
                    LevelBar(channel: ch).padding(20)
                } else {
                    Monitor(fps: 15) { [weak input, mixer] in input.flatMap { mixer.inputImage($0.id, at: CACurrentMediaTime()) } }
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .background(Color.black)
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { sheet = .settings(input) }
            .simultaneousGesture(TapGesture().onEnded { mixer.setPreview(input.id) })

            HStack(spacing: 3) {
                ForEach(0..<4, id: \.self) { i in
                    Button("\(i + 1)") { mixer.overlay(i, input: input.id) }
                        .buttonStyle(MixButton(on: mixer.overlays[i] == input.id, onColor: .blue))
                }
                Button("Cut") { mixer.transition(.cut, to: input.id) }.buttonStyle(MixButton())
                if let v = input as? VideoInput { PlayButton(video: v) }
                if let ch = input.audio { AudioButton(channel: ch) }
            }
            .padding(4)
        }
        .background(Color(white: 0.14))
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

struct PlayButton: View {
    @ObservedObject var video: VideoInput
    var body: some View {
        Button { video.togglePlay() } label: { Image(systemName: video.playing ? "pause.fill" : "play.fill") }
            .buttonStyle(MixButton())
    }
}

struct AudioButton: View {
    @ObservedObject var channel: AudioChannel
    var body: some View {
        Button("Audio") { channel.muted.toggle() }.buttonStyle(MixButton(on: !channel.muted))
    }
}

// MARK: - Audio

struct AudioPanel: View {
    @EnvironmentObject var mixer: Mixer
    @ObservedObject var audio: AudioMixer
    @State private var devices: [AudioDevices.Device] = []
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("AUDIO MIXER").font(.caption.bold())
                Spacer()
                Picker("", selection: $audio.monitorDevice) {
                    Text("Default output").tag(String?.none)
                    ForEach(devices, id: \.uid) { Text($0.name).tag(Optional($0.uid)) }
                }
                .labelsHidden().frame(width: 150).controlSize(.small)
                .disabled(mixer.recording != nil || mixer.streaming != nil)   // a device switch can change the Master sample rate mid-file
                .help("Monitor output: where the headphones button and Solo play. Recording and streaming always use Master.")
                Toggle(isOn: $audio.monitor) { Image(systemName: "headphones") }.toggleStyle(.button)
                    .tint(audio.soloActive ? .yellow : nil)
                    .help(audio.soloActive ? "Monitoring soloed strips" : "Monitor program audio on this Mac")
            }
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 6) {
                    Strip(name: "Master", volume: $audio.masterVolume, level: audio.masterLevel, muted: .constant(false), tint: .red) {
                        Text(audio.soloActive ? "SOLO" : "").font(.system(size: 9, weight: .bold)).foregroundStyle(.yellow).frame(height: 40)
                    }
                    Divider()
                    ForEach(audio.channels) { ch in
                        if let input = mixer.inputs.first(where: { $0.audio === ch }) { ChannelStrip(channel: ch, input: input) }
                    }
                }
            }
        }
        .padding(6)
        .background(Color(white: 0.12))
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .onAppear { devices = AudioDevices.outputs() }
    }
}

struct ChannelStrip: View {
    @ObservedObject var channel: AudioChannel
    @ObservedObject var input: Input
    @State private var eq = false
    var body: some View {
        Strip(name: channel.name, volume: $channel.volume, level: channel.level, muted: $channel.muted, tint: .blue) {
            HStack(spacing: 2) {
                Button("S") { channel.solo.toggle() }.buttonStyle(MixButton(on: channel.solo, onColor: .yellow)).help("Solo: hear only this strip on the monitor")
                Button("M") { input.settings.audio.toMaster.toggle() }
                    .buttonStyle(MixButton(on: input.settings.audio.toMaster, onColor: .red)).help("Send to Master (program, recording, stream)")
            }
            Button("EQ") { eq = true }
                .buttonStyle(MixButton(on: input.settings.audio.hasFX, onColor: .purple))
                .help("Gain, pan, EQ, compressor")
                .popover(isPresented: $eq, arrowEdge: .top) { AudioFXEditor(input: input).padding().frame(width: 380) }
        }
    }
}

/// Strip FX popover (same values as Input Settings → Audio).
struct AudioFXEditor: View {
    @ObservedObject var input: Input
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(input.name).font(.headline)
            HStack {
                Toggle("Master", isOn: $input.settings.audio.toMaster)
                Toggle("Audio follows video", isOn: $input.settings.audio.followVideo)
            }
            SliderRow("Gain dB", $input.settings.audio.gain, -24...24, digits: 1)
            SliderRow("Pan L/R", $input.settings.audio.pan, -1...1)
            Text("Equaliser").font(.subheadline.bold())
            SliderRow("Low 120 Hz", $input.settings.audio.eqLow, -15...15, digits: 1)
            SliderRow("Mid 1 kHz", $input.settings.audio.eqMid, -15...15, digits: 1)
            SliderRow("High 8 kHz", $input.settings.audio.eqHigh, -15...15, digits: 1)
            Toggle("Compressor", isOn: $input.settings.audio.compressor)
            SliderRow("Threshold dB", $input.settings.audio.threshold, -60...0, digits: 0)
            Button("Reset") {
                let a = input.settings.audio
                input.settings.audio = AudioFX(followVideo: a.followVideo, master: a.master)
            }
        }
    }
}

struct Strip<Extra: View>: View {
    let name: String
    @Binding var volume: Float
    let level: Float
    @Binding var muted: Bool
    let tint: Color
    @ViewBuilder var extra: () -> Extra
    var body: some View {
        VStack(spacing: 4) {
            Text(name).font(.system(size: 10)).lineLimit(1).frame(width: 64)
            HStack(spacing: 4) {
                Fader(value: $volume)
                Meter(level: muted ? 0 : level)
            }
            .frame(minHeight: 70, maxHeight: 150)
            Text("\(Int(volume * volume * 100))").font(.system(size: 10).monospacedDigit())
            Button(muted ? "Off" : "On") { muted.toggle() }.buttonStyle(MixButton(on: !muted, onColor: tint)).frame(width: 52).help("Mute")
            extra().frame(width: 52)
        }
        .frame(width: 70)
    }
}

struct LevelBar: View {
    @ObservedObject var channel: AudioChannel
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Rectangle().fill(Color(white: 0.15))
                Rectangle().fill(LinearGradient(colors: [.green, .yellow, .red], startPoint: .leading, endPoint: .trailing))
                    .frame(width: g.size.width * CGFloat(channel.muted ? 0 : channel.level))
            }
        }
        .frame(height: 14)
    }
}

struct Meter: View {
    let level: Float
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .bottom) {
                Rectangle().fill(Color(white: 0.15))
                Rectangle().fill(LinearGradient(colors: [.green, .yellow, .red], startPoint: .bottom, endPoint: .top))
                    .mask(alignment: .bottom) { Rectangle().frame(height: g.size.height * CGFloat(level)) }
            }
        }
        .frame(width: 10)
    }
}

/// Vertical fader, 0…1.
struct Fader: View {
    @Binding var value: Float
    var body: some View {
        GeometryReader { g in
            let h = g.size.height
            ZStack(alignment: .bottom) {
                Capsule().fill(Color(white: 0.25)).frame(width: 4).frame(maxWidth: .infinity)
                RoundedRectangle(cornerRadius: 2).fill(Color(white: 0.8)).frame(width: 26, height: 12)
                    .offset(y: -CGFloat(value) * (h - 12))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                value = Float(max(0, min(1, 1 - (v.location.y - 6) / (h - 12))))
            })
        }
        .frame(width: 30)
    }
}

// MARK: - Bottom bar

struct BottomBar: View {
    @EnvironmentObject var mixer: Mixer
    @Binding var sheet: Sheet?
    @State private var external = ExternalOutput()
    @State private var externalOn = false
    @State private var lan = UserDefaults.standard.bool(forKey: "apiLAN")

    var body: some View {
        HStack(spacing: 8) {
            Button { sheet = .format } label: { Text(mixer.format.label).monospacedDigit() }
                .buttonStyle(BarButton()).help("Project format: resolution, frame rate, scan")
            Button { sheet = .addInput } label: { Label("Add Input", systemImage: "plus") }.buttonStyle(BarButton())
            HStack(spacing: 2) {
                Button { toggleRecording() } label: {
                    HStack {
                        Image(systemName: "record.circle")
                        if let r = mixer.recording {
                            TimelineView(.periodic(from: .now, by: 1)) { _ in Text(Duration.seconds(r.elapsed).formatted(.time(pattern: .hourMinuteSecond))) }
                        } else { Text("Record") }
                    }
                }
                .buttonStyle(BarButton(on: mixer.recording != nil, onColor: .red))
                .help(RecordSettings.saved.summary(for: mixer.format))
                Button { sheet = .record } label: { Image(systemName: "gearshape") }.buttonStyle(BarButton()).help("Recording settings")
            }

            HStack(spacing: 2) {
                Button { mixer.streaming == nil ? startStream() : mixer.stopStreaming() } label: {
                    HStack { Image(systemName: "dot.radiowaves.left.and.right"); StreamLabel(streamer: mixer.streaming) }
                }
                .buttonStyle(BarButton(on: mixer.streaming != nil, onColor: .red))
                Button { sheet = .stream } label: { Image(systemName: "gearshape") }.buttonStyle(BarButton())
            }

            Menu {
                ForEach(Array(NSScreen.screens.enumerated()), id: \.offset) { i, s in
                    Button("\(i + 1): \(s.localizedName)") { external.show(on: s, mixer: mixer); externalOn = true }
                }
                Divider()
                Button("Off") { external.close(); externalOn = false }
            } label: { Label("External", systemImage: "rectangle.on.rectangle") }
            .menuStyle(.borderlessButton).fixedSize()
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(externalOn ? Color.green : Color(white: 0.22)).clipShape(RoundedRectangle(cornerRadius: 4))

            Button { sheet = .sources } label: { Label("Data Sources", systemImage: "tablecells") }.buttonStyle(BarButton())
            Button { if let u = mixer.snapshot() { NSWorkspace.shared.activateFileViewerSelecting([u]) } } label: { Image(systemName: "camera") }
                .buttonStyle(BarButton()).help("Snapshot: save the Program frame to Pictures")

            Spacer()
            if let api = mixer.api {
                Toggle("API :\(api.port) LAN", isOn: $lan).toggleStyle(.checkbox).font(.caption)
                    .help("Off: only this Mac can call http://127.0.0.1:\(api.port)/api. On: any machine on the network can control the mixer (no password).")
                    .onChange(of: lan) { _, v in api.setLAN(v) }
            }
            Text(mixer.stats).font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    private func toggleRecording() {
        if mixer.recording != nil {
            mixer.stopRecording { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
        } else {
            do { try mixer.startRecording(to: Mixer.defaultRecordingURL()) } catch { NSAlert(error: error).runModal() }
        }
    }

    private func startStream() {
        let d = UserDefaults.standard
        guard let url = d.string(forKey: "streamURL"), !url.isEmpty else { sheet = .stream; return }
        mixer.startStreaming(url: url, key: d.string(forKey: "streamKey") ?? "", bitrate: d.integer(forKey: "streamBitrate").nonZero ?? 6_000_000)
    }
}

struct StreamLabel: View {
    var streamer: Streamer?
    var body: some View {
        if let s = streamer { StreamStateText(streamer: s) } else { Text("Stream") }
    }
}

struct StreamStateText: View {
    @ObservedObject var streamer: Streamer
    var body: some View {
        switch streamer.state {
        case .connecting: Text("Connecting…")
        case .live: TimelineView(.periodic(from: .now, by: 1)) { _ in Text("LIVE " + Duration.seconds(Date().timeIntervalSince(streamer.started)).formatted(.time(pattern: .hourMinuteSecond))) }
        case .failed(let e): Text("Failed").help(e)
        case .stopped: Text("Stream")
        }
    }
}

struct BarButton: ButtonStyle {
    var on = false
    var onColor = Color.green
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(on ? onColor : Color(white: configuration.isPressed ? 0.35 : 0.22))
            .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

func openPanel(_ types: [UTType]) -> [URL] {
    let p = NSOpenPanel()
    p.allowedContentTypes = types
    p.allowsMultipleSelection = true
    return p.runModal() == .OK ? p.urls : []
}

// MARK: - Title editor

struct TitleEditor: View {
    @EnvironmentObject var mixer: Mixer
    @ObservedObject var title: TitleInput
    @Environment(\.dismiss) private var dismiss
    @State private var selection: UUID?

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                TextField("Title name", text: $title.name).textFieldStyle(.roundedBorder).frame(width: 240)
                Spacer()
                Button("Export Template…") { export() }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading) {
                    List(selection: $selection) {
                        ForEach(title.template.elements) { e in
                            Label(e.name, systemImage: e.kind == .box ? "square.fill" : e.kind == .ticker ? "arrow.left.to.line" : "textformat").tag(e.id)
                        }
                        .onMove { title.template.elements.move(fromOffsets: $0, toOffset: $1) }
                    }
                    HStack {
                        Menu("Add") {
                            ForEach(TitleElement.Kind.allCases, id: \.self) { k in
                                Button(k.rawValue.capitalized) { add(k) }
                            }
                        }
                        Button("Delete") { title.template.elements.removeAll { $0.id == selection } }.disabled(selection == nil)
                    }
                    Text("Drag to reorder (top = back).").font(.caption2).foregroundStyle(.secondary)
                }
                .frame(width: 200)

                VStack(alignment: .leading, spacing: 8) {
                    SheetMonitor { [weak title] in
                        let bg = CIImage(color: CIColor(red: 0.2, green: 0.2, blue: 0.2)).cropped(to: title?.format.rect ?? .zero)
                        return title?.frame(at: CACurrentMediaTime())?.composited(over: bg) ?? bg
                    }
                    .aspectRatio(16 / 9, contentMode: .fit)
                    if let i = title.template.elements.firstIndex(where: { $0.id == selection }) {
                        ElementForm(element: $title.template.elements[i])
                    } else {
                        Text("Select an element to edit.").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding()
        .frame(width: 980, height: 820)
        .onAppear { selection = title.template.elements.first?.id }
    }

    private func add(_ k: TitleElement.Kind) {
        let e = TitleElement(name: "\(k.rawValue.capitalized)\(title.template.elements.count + 1)", kind: k,
                             text: k == .box ? "" : "Text", x: 200, y: 200, w: 800, h: 100,
                             background: k == .text ? "#00000000" : "#000000B3")
        title.template.elements.append(e)
        selection = e.id
    }

    private func export() {
        let p = NSSavePanel()
        p.allowedContentTypes = [.json]
        p.nameFieldStringValue = title.name + ".json"
        guard p.runModal() == .OK, let url = p.url else { return }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(title.template).write(to: url)
    }
}

struct ElementForm: View {
    @EnvironmentObject var mixer: Mixer
    @Binding var element: TitleElement

    var body: some View {
        Form {
            HStack {
                TextField("Field name (API SelectedName)", text: $element.name)
                Picker("", selection: $element.kind) { ForEach(TitleElement.Kind.allCases, id: \.self) { Text($0.rawValue.capitalized) } }.frame(width: 110)
            }
            if element.kind != .box {
                TextField("Text — use {{Source.Column}}, {{Source.Column[2]}}, {{Source.Column[*]}}", text: $element.text, axis: .vertical)
                    .lineLimit(2...4)
                TokenPicker { element.text += $0 }
            }
            HStack {
                num("X", $element.x); num("Y", $element.y); num("W", $element.w); num("H", $element.h)
            }
            if element.kind != .box {
                HStack {
                    num("Size", $element.fontSize)
                    Toggle("Bold", isOn: $element.bold)
                    Picker("Align", selection: $element.align) { ForEach(TitleElement.Align.allCases, id: \.self) { Text($0.rawValue) } }.frame(width: 160)
                    ColorPicker("Text", selection: hex($element.color))
                }
            }
            HStack {
                ColorPicker("Background", selection: hex($element.background))
                if element.kind == .ticker { num("Speed px/s", $element.speed) }
            }
        }
    }

    private func num(_ label: String, _ v: Binding<Double>) -> some View {
        TextField(label, value: v, format: .number.precision(.fractionLength(0))).frame(width: 110)
    }

    private func hex(_ s: Binding<String>) -> Binding<Color> {
        Binding(get: { Color(nsColor: NSColor(hex: s.wrappedValue) ?? .white) },
                set: { s.wrappedValue = NSColor($0).hexString })
    }
}

/// Lists every {{Source.Column}} token available, click to append.
struct TokenPicker: View {
    @EnvironmentObject var mixer: Mixer
    let insert: (String) -> Void
    var body: some View {
        if mixer.sources.isEmpty {
            Text("Add a Data Source to bind live values.").font(.caption).foregroundStyle(.secondary)
        } else {
            Menu("Insert data field") {
                ForEach(mixer.sources) { src in
                    Menu(src.name) {
                        ForEach(src.columns, id: \.self) { c in
                            Button(c) { insert("{{\(src.name).\(c)}}") }
                            Button("\(c) — all rows (ticker)") { insert("{{\(src.name).\(c)[*]}}") }
                        }
                    }
                }
            }
            .fixedSize()
        }
    }
}

// MARK: - Data sources

struct DataSourcesSheet: View {
    @EnvironmentObject var mixer: Mixer
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Data Sources").font(.title2.bold())
                Spacer()
                Button("Add File…") {
                    for url in openPanel([.commaSeparatedText, .json, .plainText, UTType(filenameExtension: "xlsx")!]) {
                        mixer.addSource(DataSource(name: uniqueName(url.deletingPathExtension().lastPathComponent), location: url.path, interval: 1))
                    }
                }
                Button("Add URL") {
                    mixer.addSource(DataSource(name: uniqueName("Sheet"), location: "https://docs.google.com/spreadsheets/d/…/pub?output=csv", interval: 5))
                }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            Text("Excel (.xlsx), CSV or JSON, from a local file or URL (Google Sheets: File → Share → Publish to web → CSV). Excel: add #SheetName after the path to pick a sheet; saving in Excel updates titles on the next poll. Titles pick values up with {{Name.Column}}. Clocks: {{Time}}, {{Date}}, {{CountdownTo:19:30}}.")
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 10) { ForEach(mixer.sources) { SourceRow(source: $0) } }
            }
        }
        .padding()
        .frame(width: 900, height: 620)
    }

    private func uniqueName(_ base: String) -> String {
        var n = base.replacingOccurrences(of: ".", with: "_"), i = 2
        while mixer.source(n) != nil { n = "\(base)\(i)"; i += 1 }
        return n
    }
}

struct SourceRow: View {
    @EnvironmentObject var mixer: Mixer
    @ObservedObject var source: DataSource
    @State private var location = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("Name", text: $source.name).frame(width: 140)
                TextField("URL or file path", text: $location).onSubmit { source.location = location }
                TextField("Every (s)", value: $source.interval, format: .number).frame(width: 60)
                Button(role: .destructive) { mixer.removeSource(source) } label: { Image(systemName: "trash") }
            }
            HStack {
                Text(source.status).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { source.previous() } label: { Image(systemName: "chevron.left") }
                Text(source.rows.isEmpty ? "–" : "Row \(source.row + 1)/\(source.rows.count)").monospacedDigit()
                Button { source.next() } label: { Image(systemName: "chevron.right") }
            }
            ScrollView(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 2) {
                    GridRow { ForEach(source.columns, id: \.self) { Text($0).bold() } }
                    ForEach(Array(source.rows.prefix(8).enumerated()), id: \.offset) { i, r in
                        GridRow {
                            ForEach(Array(r.enumerated()), id: \.offset) { Text($0.element).lineLimit(1) }
                        }
                        .foregroundStyle(i == source.row ? Color.orange : .primary)
                        .onTapGesture { source.row = i }
                    }
                }
                .font(.system(size: 11))
            }
        }
        .padding(8)
        .background(Color(white: 0.15))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .onAppear { location = source.location }
    }
}

// MARK: - Stream settings

struct StreamSheet: View {
    @EnvironmentObject var mixer: Mixer
    @Environment(\.dismiss) private var dismiss
    @AppStorage("streamURL") private var url = ""
    @AppStorage("streamKey") private var key = ""
    @AppStorage("streamBitrate") private var bitrate = 6_000_000

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Stream (RTMP)").font(.title2.bold())
            Form {
                TextField("Server URL", text: $url, prompt: Text("rtmp://a.rtmp.youtube.com/live2"))
                SecureField("Stream key", text: $key)
                Picker("Bitrate", selection: $bitrate) {
                    ForEach([3_000_000, 4_500_000, 6_000_000, 8_000_000, 12_000_000], id: \.self) { Text("\($0 / 1000) kbps") }
                }
            }
            Text("1080p30 H.264 (hardware) + AAC 160 kbps from the Program output and master audio.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Close") { dismiss() }
                Button(mixer.streaming == nil ? "Start Streaming" : "Stop Streaming") {
                    if mixer.streaming == nil { mixer.startStreaming(url: url, key: key, bitrate: bitrate) } else { mixer.stopStreaming() }
                }
                .keyboardShortcut(.defaultAction).disabled(url.isEmpty)
            }
        }
        .padding()
        .frame(width: 520)
    }
}
