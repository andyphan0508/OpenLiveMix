import SwiftUI

// MARK: - Input settings (vMix "Input Settings": position, layers, colour, key, audio)

struct InputSettingsSheet: View {
    enum Tab: String, CaseIterable { case position = "Position", layers = "Layers", color = "Colour", key = "Chroma Key", audio = "Audio" }

    @EnvironmentObject var mixer: Mixer
    @ObservedObject var input: Input
    @Environment(\.dismiss) private var dismiss
    @State private var tab = Tab.position

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("Name", text: $input.name).textFieldStyle(.roundedBorder).frame(width: 260)
                Text(input.kind.rawValue.capitalized).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            SheetMonitor { [weak input, mixer] in
                let bg = CIImage(color: CIColor(red: 0.12, green: 0.12, blue: 0.12)).cropped(to: mixer.format.rect)
                return input.flatMap { mixer.inputImage($0.id, at: CACurrentMediaTime()) }?.composited(over: bg) ?? bg
            }
            .frame(width: 280 * Double(mixer.format.width) / Double(mixer.format.height), height: 280)
            .frame(maxWidth: .infinity)
            Picker("", selection: $tab) { ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) } }
                .pickerStyle(.segmented).labelsHidden()
            ScrollView {
                Group {
                    switch tab {
                    case .position: positionTab
                    case .layers: LayersEditor(input: input)
                    case .color: colorTab
                    case .key: keyTab
                    case .audio: audioTab
                    }
                }
                .padding(.trailing, 12)
            }
        }
        .padding()
        .frame(width: 780, height: 720)
    }

    private var positionTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            if input is VideoInput { Toggle("Loop video", isOn: $input.settings.loop) }
            PlacementEditor(p: $input.settings.placement)
        }
    }

    private var colorTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            SliderRow("Brightness", $input.settings.color.brightness, -0.5...0.5)
            SliderRow("Contrast", $input.settings.color.contrast, 0.5...2)
            SliderRow("Saturation", $input.settings.color.saturation, 0...2)
            SliderRow("Hue °", $input.settings.color.hue, -180...180, digits: 0)
            Button("Reset Colour") { input.settings.color = ColorAdjust() }
        }
    }

    private var keyTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Chroma key", isOn: $input.settings.key.enabled)
            HStack {
                Button("Green") { input.settings.key.color = "#00FF00" }
                Button("Blue") { input.settings.key.color = "#0047FF" }
                ColorPicker("Key colour", selection: Binding(
                    get: { Color(nsColor: NSColor(hex: input.settings.key.color) ?? .green) },
                    set: { input.settings.key.color = NSColor($0).hexString }), supportsOpacity: false)
            }
            SliderRow("Tolerance", $input.settings.key.tolerance, 0...0.6)
            SliderRow("Softness", $input.settings.key.softness, 0...0.4)
            SliderRow("Spill removal", $input.settings.key.spill, 0...1)
            Text("Tip: put the keyed input on an overlay, or as a layer over a background.").font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var audioTab: some View {
        if input.audio == nil {
            Text("This input has no audio.").foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Audio follows video (on while on air, muted otherwise)", isOn: $input.settings.audio.followVideo)
                Toggle("Send to Master (program, recording, stream)", isOn: $input.settings.audio.toMaster)
                SliderRow("Gain dB", $input.settings.audio.gain, -24...24, digits: 1)
                SliderRow("Pan L/R", $input.settings.audio.pan, -1...1)
                Text("Equaliser").font(.headline).padding(.top, 6)
                SliderRow("Low 120 Hz", $input.settings.audio.eqLow, -15...15, digits: 1)
                SliderRow("Mid 1 kHz", $input.settings.audio.eqMid, -15...15, digits: 1)
                SliderRow("High 8 kHz", $input.settings.audio.eqHigh, -15...15, digits: 1)
                Text("Dynamics").font(.headline).padding(.top, 6)
                Toggle("Compressor", isOn: $input.settings.audio.compressor)
                SliderRow("Threshold dB", $input.settings.audio.threshold, -60...0, digits: 0)
                Button("Reset Audio") { input.settings.audio = AudioFX(followVideo: input.settings.audio.followVideo, master: input.settings.audio.master) }
            }
        }
    }
}

/// X/Y/Z (zoom), rotation, alpha, crop.
struct PlacementEditor: View {
    @Binding var p: Placement
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SliderRow("X %", $p.x, -100...100, digits: 1)
            SliderRow("Y %", $p.y, -100...100, digits: 1)
            SliderRow("Z (zoom)", $p.z, 0...4)
            SliderRow("Rotation °", $p.rotation, -180...180, digits: 0)
            SliderRow("Alpha", $p.alpha, 0...1)
            Text("Crop %").font(.headline).padding(.top, 6)
            SliderRow("Left", $p.cropLeft, 0...50, digits: 1)
            SliderRow("Right", $p.cropRight, 0...50, digits: 1)
            SliderRow("Top", $p.cropTop, 0...50, digits: 1)
            SliderRow("Bottom", $p.cropBottom, 0...50, digits: 1)
            Button("Reset Position") { p = Placement() }
        }
    }
}

struct SliderRow: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var digits = 2

    init(_ label: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, digits: Int = 2) {
        self.label = label
        _value = value
        self.range = range
        self.digits = digits
    }

    var body: some View {
        HStack {
            Text(label).frame(width: 110, alignment: .leading)
            Slider(value: $value, in: range)
            TextField("", value: $value, format: .number.precision(.fractionLength(digits))).frame(width: 70).multilineTextAlignment(.trailing)
        }
    }
}

/// Up to 10 layers of other inputs drawn over this input (vMix Multi View / Layers). Top of the list = back.
struct LayersEditor: View {
    @EnvironmentObject var mixer: Mixer
    @ObservedObject var input: Input
    @State private var selected: UUID?

    private static let presets: [(String, Placement)] = [
        ("Full", Placement()),
        ("PiP ↗", Placement(x: 30, y: -30, z: 0.33)),
        ("PiP ↙", Placement(x: -30, y: 30, z: 0.33)),
        ("Left ½", Placement(x: -25, z: 0.5)),
        ("Right ½", Placement(x: 25, z: 0.5)),
        ("Quad 1", Placement(x: -25, y: -25, z: 0.5)),
        ("Quad 2", Placement(x: 25, y: -25, z: 0.5)),
        ("Quad 3", Placement(x: -25, y: 25, z: 0.5)),
        ("Quad 4", Placement(x: 25, y: 25, z: 0.5)),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("Add Layer") {
                    let l = Layer()
                    input.settings.layers.append(l)
                    selected = l.id
                }
                .disabled(input.settings.layers.count >= InputSettings.maxLayers)
                Text("\(input.settings.layers.count)/\(InputSettings.maxLayers) · drawn in order, last on top").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(Array(input.settings.layers.enumerated()), id: \.element.id) { i, layer in
                HStack {
                    Toggle("", isOn: $input.settings.layers[i].visible).labelsHidden()
                    Text("\(i + 1)").monospacedDigit().frame(width: 18)
                    Picker("", selection: $input.settings.layers[i].input) {
                        Text("None").tag(UUID?.none)
                        ForEach(Array(mixer.inputs.enumerated()).filter { $0.element.id != input.id }, id: \.element.id) { n, other in
                            Text("\(n + 1)  \(other.name)").tag(Optional(other.id))
                        }
                    }
                    .labelsHidden().frame(width: 220)
                    Button { move(i, -1) } label: { Image(systemName: "arrow.up") }.disabled(i == 0)
                    Button { move(i, 1) } label: { Image(systemName: "arrow.down") }.disabled(i == input.settings.layers.count - 1)
                    Button(selected == layer.id ? "Close" : "Position…") { selected = selected == layer.id ? nil : layer.id }
                    Button(role: .destructive) { input.settings.layers.remove(at: i) } label: { Image(systemName: "trash") }
                }
                if selected == layer.id {
                    VStack(alignment: .leading) {
                        HStack {
                            ForEach(Self.presets, id: \.0) { name, pl in
                                Button(name) { input.settings.layers[i].placement = pl }.controlSize(.small)
                            }
                        }
                        PlacementEditor(p: $input.settings.layers[i].placement)
                    }
                    .padding(8)
                    .background(Color(white: 0.15))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }

    private func move(_ i: Int, _ d: Int) { input.settings.layers.swapAt(i, i + d) }
}

// MARK: - Project format (vMix Settings → Video)

struct FormatSheet: View {
    @EnvironmentObject var mixer: Mixer
    @Environment(\.dismiss) private var dismiss
    @State private var f = VideoFormat()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Project Format").font(.title2.bold())
            Form {
                Picker("Resolution", selection: Binding(get: { "\(f.width)x\(f.height)" }, set: { v in
                    let p = v.split(separator: "x").compactMap { Int($0) }
                    if p.count == 2 { f.width = p[0]; f.height = p[1] }
                })) {
                    ForEach(VideoFormat.resolutions, id: \.name) { r in Text(r.name).tag("\(r.w)x\(r.h)") }
                }
                Picker("Scan", selection: $f.interlaced) {
                    Text("Progressive (p)").tag(false)
                    Text("Interlaced (i)").tag(true)
                }
                Picker("Frame rate", selection: $f.fps) {
                    ForEach(VideoFormat.rates.filter { !f.interlaced || $0 <= 30 }, id: \.self) { r in
                        Text(f.interlaced ? "\(VideoFormat.rateLabel(r)) fps · \(VideoFormat.rateLabel(r * 2)) fields/s" : "\(VideoFormat.rateLabel(r)) fps").tag(r)
                    }
                }
            }
            Text("Output: \(f.label)").font(.headline)
            Group {
                if f.interlaced {
                    Text("Interlaced: two fields per frame, top field first. Use it for broadcast/SDI-style deliverables; streaming platforms expect progressive."
                         + (f.height == 720 || f.width == 720 ? " 720i is not a broadcast standard (720 lines are progressive-only)." : ""))
                }
                if mixer.recording != nil || mixer.streaming != nil {
                    Text("Stop recording and streaming to change the format.").foregroundStyle(.orange)
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Apply") { if mixer.setFormat(f) { dismiss() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(f == mixer.format || mixer.recording != nil || mixer.streaming != nil)
            }
        }
        .padding()
        .frame(width: 520)
        .onAppear { f = mixer.format }
        .onChange(of: f.interlaced) { _, i in if i && f.fps > 30 { f.fps = f.fps / 2 } }
    }
}

// MARK: - Recording settings (vMix Settings → Recording)

struct RecordSheet: View {
    @EnvironmentObject var mixer: Mixer
    @Environment(\.dismiss) private var dismiss
    @State private var r = RecordSettings.saved

    var body: some View {
        let f = mixer.format
        VStack(alignment: .leading, spacing: 12) {
            Text("Recording").font(.title2.bold())
            Form {
                Picker("Codec", selection: $r.codec) {
                    ForEach(Recorder.Codec.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Picker("Resolution", selection: $r.height) {
                    Text(verbatim: "Project (\(f.width)×\(f.height))").tag(Int?.none)
                    ForEach(RecordSettings.heights.filter { $0 != f.height }, id: \.self) { h in
                        let w = RecordSettings(height: h).size(for: f).w
                        Text(verbatim: "\(w)×\(h)" + (h > f.height ? " (upscaled)" : "")).tag(Optional(h))
                    }
                }
                Picker("Frame rate", selection: $r.fps) {
                    Text("Project (\(VideoFormat.rateLabel(f.fps)) fps)").tag(Double?.none)
                    ForEach(VideoFormat.rates.filter { $0 < f.fps }, id: \.self) { v in Text("\(VideoFormat.rateLabel(v)) fps").tag(Optional(v)) }
                }
                if r.codec == .h264 || r.codec == .hevc {
                    Toggle("Automatic video bitrate", isOn: Binding(get: { r.videoMbps == nil },
                                                                     set: { r.videoMbps = $0 ? nil : Double(r.bitrate(for: f)) / 1e6 }))
                    if r.videoMbps != nil {
                        TextField("Video bitrate (Mbps)", value: Binding(get: { r.videoMbps ?? 10 }, set: { r.videoMbps = max(0.5, min(400, $0)) }),
                                  format: .number.precision(.fractionLength(1)))
                    }
                } else {
                    LabeledContent("Video bitrate", value: "Fixed by ProRes")
                }
                Picker("Audio (AAC)", selection: $r.audioKbps) {
                    ForEach(RecordSettings.audioRates, id: \.self) { Text("\($0) kbps").tag($0) }
                }
                LabeledContent("Folder") {
                    HStack {
                        Text(r.directory.path).lineLimit(1).truncationMode(.middle)
                        Button("Choose…") {
                            let p = NSOpenPanel()
                            p.canChooseDirectories = true
                            p.canChooseFiles = false
                            p.canCreateDirectories = true
                            if p.runModal() == .OK, let u = p.url { r.folder = u.path }
                        }
                        if r.folder != nil { Button("Default") { r.folder = nil } }
                    }
                }
            }
            Text(r.summary(for: f)).font(.headline)
            Group {
                if f.interlaced && (r.height != nil || r.fps != nil) {
                    Text("Scaled or rate-converted recordings of an interlaced project are written as progressive frames.")
                }
                if mixer.recording != nil { Text("Applies to the next recording.").foregroundStyle(.orange) }
            }
            .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Reset") { r = RecordSettings() }
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") { RecordSettings.saved = r; dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 560)
    }
}
