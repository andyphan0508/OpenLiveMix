import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

/// vMix-style Add Input window: categories on the left, the options of the chosen category on the right.
struct AddInputSheet: View {
    enum Category: String, CaseIterable, Identifiable {
        case video = "Video", image = "Image", camera = "Camera", audio = "Audio Input", screen = "Screen Capture",
             title = "Title / Graphics", color = "Colour"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .video: "film"
            case .image: "photo"
            case .camera: "video"
            case .audio: "mic"
            case .screen: "display"
            case .title: "textformat"
            case .color: "paintpalette"
            }
        }
    }

    @EnvironmentObject var mixer: Mixer
    @Environment(\.dismiss) private var dismiss
    @State private var category = Category.video
    @State private var files: [URL] = []
    @State private var loop = true
    @State private var device: String?               // camera / mic unique id
    @State private var display: CGDirectDisplayID?
    @State private var template: String?             // preset name
    @State private var customTemplate: TitleTemplate?
    @State private var color = Color(nsColor: Self.swatches[2].1)
    @State private var name = ""

    /// Pure sRGB values: "Green Screen" must be #00FF00 to match the chroma key's Green preset (SwiftUI .green is a softer system green).
    static let swatches: [(String, NSColor)] = [("Black", NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)), ("White", NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)),
                                                ("Green Screen", NSColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)), ("Blue Screen", NSColor(srgbRed: 0, green: 0.28, blue: 1, alpha: 1))]
    static func srgb(_ c: Color) -> NSColor { NSColor(c).usingColorSpace(.sRGB) ?? .black }

    private let cameras = Devices.cameras()
    private let mics = Devices.microphones()
    // NSScreen, not ScreenCaptureKit: listing must not trigger the Screen Recording prompt.
    private let displays: [(id: CGDirectDisplayID, name: String)] = NSScreen.screens.compactMap { sc in
        (sc.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID).map { ($0, sc.localizedName) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                List(Category.allCases, selection: Binding(get: { category }, set: { if let c = $0 { category = c } })) { c in
                    Label(c.rawValue, systemImage: c.icon).tag(c)
                }
                .listStyle(.sidebar)
                .frame(width: 190)

                VStack(alignment: .leading, spacing: 10) {
                    Text(category.rawValue).font(.title2.bold())
                    options
                    Spacer(minLength: 0)
                    HStack {
                        Text("Name")
                        TextField(defaultName ?? "Input name", text: $name).textFieldStyle(.roundedBorder)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            Divider()
            HStack {
                Text(hint).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") { add(); dismiss() }.keyboardShortcut(.defaultAction).disabled(!ready)
            }
            .padding()
        }
        .frame(width: 760, height: 520)
        .onChange(of: category) { _, _ in name = "" }
    }

    @ViewBuilder private var options: some View {
        switch category {
        case .video, .image:
            HStack {
                Button("Choose Files…") {
                    let picked = openPanel(category == .video ? [.movie, .video, .mpeg4Movie, .quickTimeMovie, .audio] : [.image])
                    if !picked.isEmpty { files = picked }
                }
                if !files.isEmpty { Button("Clear") { files = [] } }
            }
            List(files, id: \.self) { Text($0.lastPathComponent).help($0.path) }
                .frame(minHeight: 160)
                .overlay { if files.isEmpty { Text("No files chosen").foregroundStyle(.secondary) } }
            if category == .video { Toggle("Loop", isOn: $loop) }
        case .camera:
            deviceList(cameras, empty: "No cameras found")
        case .audio:
            deviceList(mics, empty: "No audio inputs found")
        case .screen:
            List(displays, id: \.id, selection: $display) { d in Label(d.name, systemImage: "display").tag(d.id) }
                .frame(minHeight: 160)
            Text("macOS asks for Screen Recording permission the first time.").font(.caption).foregroundStyle(.secondary)
        case .title:
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 10)], spacing: 10) {
                    ForEach(TitleTemplate.presets, id: \.name) { t in
                        Button { template = t.name; customTemplate = nil } label: {
                            TemplateCard(template: t, selected: template == t.name && customTemplate == nil)
                        }
                        .buttonStyle(.plain)
                        .simultaneousGesture(TapGesture(count: 2).onEnded { template = t.name; customTemplate = nil; add(); dismiss() })
                    }
                }
            }
            HStack {
                Button("Open Template…") {
                    if let url = openPanel([.json]).first, let d = try? Data(contentsOf: url),
                       let t = try? JSONDecoder().decode(TitleTemplate.self, from: d) { customTemplate = t; template = nil }
                }
                if let c = customTemplate { Text(c.name).foregroundStyle(.secondary) }
            }
        case .color:
            HStack(spacing: 10) {
                ForEach(Self.swatches, id: \.0) { n, c in
                    Button { color = Color(nsColor: c); name = n } label: {
                        VStack {
                            RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: c)).frame(width: 64, height: 40)
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.gray))
                            Text(n).font(.caption)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            ColorPicker("Custom colour", selection: $color, supportsOpacity: false)
        }
    }

    private func deviceList(_ devices: [AVCaptureDevice], empty: String) -> some View {
        List(devices, id: \.uniqueID, selection: $device) { d in Text(d.localizedName).tag(d.uniqueID) }
            .frame(minHeight: 160)
            .overlay { if devices.isEmpty { Text(empty).foregroundStyle(.secondary) } }
    }

    private var ready: Bool {
        switch category {
        case .video, .image: !files.isEmpty
        case .camera: cameras.contains { $0.uniqueID == device }
        case .audio: mics.contains { $0.uniqueID == device }
        case .screen: display != nil
        case .title: template != nil || customTemplate != nil
        case .color: true
        }
    }

    private var defaultName: String? {
        switch category {
        case .camera, .audio: (cameras + mics).first { $0.uniqueID == device }?.localizedName
        case .screen: displays.first { $0.id == display }?.name
        case .title: customTemplate?.name ?? template
        case .color: "Colour"
        case .video, .image: files.count == 1 ? files[0].deletingPathExtension().lastPathComponent : nil
        }
    }

    private var hint: String {
        switch category {
        case .video, .image: files.count > 1 ? "\(files.count) inputs will be added" : "Double-click a tile later for Input Settings"
        case .title: "Double-click a design to add it"
        default: ""
        }
    }

    private func add() {
        let rename = name.trimmingCharacters(in: .whitespaces)
        var added: [Input] = []
        switch category {
        case .video:
            for url in files {
                let v = VideoInput(url: url, audioMixer: mixer.audio)
                v.settings.loop = loop
                added.append(v)
            }
        case .image: added = files.compactMap { ImageInput(url: $0) }
        case .camera: added = [cameras.first { $0.uniqueID == device }.flatMap { CameraInput(device: $0) }].compactMap { $0 }
        case .audio: added = [mics.first { $0.uniqueID == device }.flatMap { MicInput(device: $0, audioMixer: mixer.audio) }].compactMap { $0 }
        case .screen:
            if let d = displays.first(where: { $0.id == display }) { added = [ScreenInput(displayID: d.id, name: d.name, fps: mixer.format.fps)] }
        case .title:
            if let t = customTemplate ?? TitleTemplate.presets.first(where: { $0.name == template }) { added = [TitleInput(template: t)] }
        case .color: added = [ColorInput(Self.srgb(color), name: rename.isEmpty ? "Colour" : rename)]
        }
        for i in added {
            if added.count == 1, !rename.isEmpty { i.name = rename }
            mixer.add(i)
        }
    }
}

/// Preset thumbnail, rendered once at 480×270 with its default text.
struct TemplateCard: View {
    let template: TitleTemplate
    let selected: Bool
    @State private var image: CGImage?

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                Color(white: 0.1)
                if let image { Image(decorative: image, scale: 1).resizable().scaledToFit() }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(selected ? Color.accentColor : Color.gray.opacity(0.4), lineWidth: selected ? 3 : 1))
            Text(template.name).font(.caption)
        }
        .contentShape(Rectangle())
        .onAppear {
            guard image == nil else { return }
            let f = VideoFormat(width: 480, height: 270)
            let texts = Dictionary(uniqueKeysWithValues: template.elements.map { ($0.id, $0.text) })
            let (img, strips) = TitleRenderer.render(template, texts: texts, format: f)
            let all = strips.reduce(img) { $1.strip.transformed(by: .init(translationX: $1.rect.minX, y: $1.rect.minY)).cropped(to: $1.rect).composited(over: $0) }
            image = GPU.context.createCGImage(all, from: f.rect)
        }
    }
}
