import SwiftUI
import AVFoundation
import AppKit
import CoreImage

/// `OpenLiveMix --selftest [dir]`: headless check of parsers, live data → title → Program, Web API, transitions, overlays.
/// Writes PNG snapshots of Program into dir. Exit code 0 = all passed.
enum SelfTest {
    static func run() {
        Task { @MainActor in exit(await test()) }
        dispatchMain()
    }

    @MainActor
    static func test() async -> Int32 {
        let args = CommandLine.arguments
        let dir = URL(fileURLWithPath: args.drop { $0 != "--selftest" }.dropFirst().first ?? NSTemporaryDirectory())
        var failures = 0
        func check(_ ok: Bool, _ what: String) {
            print(ok ? "PASS" : "FAIL", what)
            if !ok { failures += 1 }
        }
        func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        func api(_ query: String) async -> String {
            let url = URL(string: "http://127.0.0.1:18088/api/?" + query)!
            let d: Data; do { (d, _) = try await URLSession.shared.data(from: url) } catch { print("API error:", error); return "<no response>" }
            return String(decoding: d, as: UTF8.self)
        }

        check(DataSource.parseCSV("a,b\n\"x, y\",\"he said \"\"hi\"\"\"\r\n1,\n") == [["a", "b"], ["x, y", "he said \"hi\""], ["1", ""]], "CSV parser (quotes, commas, CRLF, empty field)")
        let j = try? DataSource.parse(Data(#" {"items":[{"Name":"A","Score":1},{"Name":"B","Score":2}]}"#.utf8))
        check(j?.columns == ["Name", "Score"] && j?.rows == [["A", "1"], ["B", "2"]], "JSON parser (object wrapping array)")

        check(try! DataSource.parse(Data("\u{FEFF}Team,Score\nHà Nội,1\n".utf8)).columns.first == "Team", "CSV with UTF-8 BOM (Excel)")
        check(try! DataSource.parse(Data("Team;Score\nHà Nội;1,5\n".utf8)).rows == [["Hà Nội", "1,5"]], "CSV with ';' separator")

        let mixer = Mixer(apiPort: 18088, startClock: false)
        let csv = dir.appendingPathComponent("score.csv")
        try? "Team,Score\nHanoi,1\nSaigon,2\n".write(to: csv, atomically: true, encoding: .utf8)
        let src = DataSource(name: "Sheet", location: csv.path, interval: 0.2)
        mixer.addSource(src)
        let title = TitleInput(template: TitleTemplate(name: "Score", elements: [
            TitleElement(name: "Bar", kind: .box, x: 100, y: 380, w: 1720, h: 240, background: "#2A1F7AFF"),
            TitleElement(name: "Field", text: "{{Sheet.Team}}: {{Sheet.Score}}", x: 140, y: 400, w: 1640, h: 200, fontSize: 120),
            TitleElement(name: "Ticker", kind: .ticker, text: "{{Sheet.Team[*]}}", x: 0, y: 980, w: 1920, h: 80, fontSize: 40, background: "#000000CC"),
        ]))
        mixer.add(title)
        let red = ColorInput(.red, name: "Red")
        mixer.add(red)
        mixer.setProgram(title.id)
        await wait(0.6)

        check(mixer.resolve("{{Sheet.Team}}: {{Sheet.Score}}") == "Hanoi: 1", "token {{Sheet.Team}}")
        check(mixer.resolve("{{Sheet.Team[2]}}") == "Saigon", "token with row index")
        check(mixer.resolve("{{Sheet.Team[*]}}") == "Hanoi   •   Saigon", "token with all rows")
        check(mixer.resolve("{{Nope.X}}") == "{{Nope.X}}", "unknown source left as-is")

        let a = snapshot(mixer, dir, "1-initial.png")
        try? "Team,Score\nHanoi,5\nSaigon,2\n".write(to: csv, atomically: true, encoding: .utf8)
        await wait(0.8)
        check(title.resolvedText(title.template.elements[1].id) == "Hanoi: 5", "title picked up CSV edit")
        let b = snapshot(mixer, dir, "2-csv-updated.png")
        check(a != b, "Program output changed after CSV edit")

        src.next()
        check(title.resolvedText(title.template.elements[1].id) == "Saigon: 2", "next row updates title")

        check(await api("Function=SetText&Input=1&SelectedName=Field.Text&Value=API%20OK").contains("successfully"), "API SetText")
        let c = snapshot(mixer, dir, "3-api-settext.png")
        check(c != b, "Program output changed after API SetText")
        let xml = await api("")
        check(xml.contains("<text index=\"1\" name=\"Field.Text\">API OK</text>") && xml.contains("<active>1</active>"), "API state XML")
        check(await api("Function=Nope").contains("Unknown"), "API rejects unknown function")

        check(await api("Function=Fade&Input=2&Duration=200").contains("successfully"), "API Fade")
        check(mixer.program == red.id && mixer.preview == title.id, "Fade swaps Program/Preview")
        await wait(0.3)
        _ = snapshot(mixer, dir, "4-fade-done.png")
        check(pixel(mixer, x: 960, y: 100) == [255, 0, 0], "Program is red after fade")

        check(await api("Function=OverlayInput1In&Input=Score").contains("successfully"), "API OverlayInput1In by name")
        await wait(0.5)
        _ = snapshot(mixer, dir, "5-overlay.png")
        check(pixel(mixer, x: 960, y: 100) == [255, 0, 0] && pixel(mixer, x: 120, y: 500) != [255, 0, 0], "title overlaid on red")
        mixer.fadeToBlack()
        await wait(0.6)
        check(pixel(mixer, x: 960, y: 100) == [0, 0, 0], "fade to black")

        // Project save → open into a fresh mixer.
        let proj = dir.appendingPathComponent("show.olmproj")
        do { try mixer.saveProject(to: proj) } catch { check(false, "save project: \(error)") }
        let m2 = Mixer(apiPort: nil, startClock: false)
        let missing = (try? m2.openProject(at: proj)) ?? ["<open failed>"]
        let t2 = m2.inputs.first as? TitleInput
        check(missing.isEmpty && m2.inputs.map(\.name) == ["Score", "Red"] && m2.inputs.map(\.kind) == [.title, .color], "project restores inputs")
        check(t2?.template.elements.map(\.text) == title.template.elements.map(\.text) && t2?.template.elements[0].background == "#2A1F7AFF", "project restores title design and text")
        check(m2.sources.first?.name == "Sheet" && m2.sources.first?.location == csv.path, "project restores data sources")
        check(m2.number(of: m2.program) == 2 && m2.number(of: m2.preview) == 1 && m2.number(of: m2.overlays[0]) == 1, "project restores program, preview, overlay 1")
        if var p = try? JSONDecoder().decode(Project.self, from: Data(contentsOf: proj)) {
            p.inputs.append(.init(kind: "image", name: "Gone", source: "/nonexistent/logo.png"))
            try? JSONEncoder().encode(p).write(to: proj)
            let m3 = Mixer(apiPort: nil, startClock: false)
            let miss = (try? m3.openProject(at: proj)) ?? []
            check(miss.count == 1 && m3.inputs.count == 2 && m3.number(of: m3.program) == 2, "missing file is reported, the rest still loads")
        }
        check((try? m2.openProject(at: csv)) == nil && m2.inputs.count == 2, "opening a non-project file fails without clearing the show")

        _ = await vmixFeatures(dir, check)
        _ = await audioAndRecording(dir, check)
        print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED", "— snapshots in", dir.path)
        return failures == 0 ? 0 : 1
    }

    /// Project format, placement, layers, key, colour, T-bar, clocks, Excel, API, interlace, project round trip.
    @MainActor
    static func vmixFeatures(_ dir: URL, _ check: (Bool, String) -> Void) async -> Int {
        var fails = 0
        func c(_ ok: Bool, _ s: String) { check(ok, s); if !ok { fails += 1 } }
        func near(_ a: [Int], _ b: [Int], _ tol: Int = 4) -> Bool { zip(a, b).allSatisfy { abs($0 - $1) <= tol } }
        func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }
        func px(_ img: CIImage, _ m: Mixer, _ x: Int, _ y: Int) -> [Int] {
            var p = [UInt8](repeating: 0, count: 4)
            GPU.context.render(img, toBitmap: &p, rowBytes: 4, bounds: CGRect(x: x, y: m.format.height - y - 1, width: 1, height: 1),
                               format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            return p.map(Int.init)
        }

        let m = Mixer(apiPort: 18089, startClock: false)
        let red = ColorInput(.red, name: "Red"), blue = ColorInput(NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1), name: "Blue")
        let green = ColorInput(NSColor(srgbRed: 0, green: 1, blue: 0, alpha: 1), name: "Green")
        let lower = TitleInput(template: TitleTemplate.presets[0])
        for i in [red, blue, green, lower] { m.add(i) }

        // Format
        m.setProgram(lower.id)
        c(m.setFormat(VideoFormat(width: 1280, height: 720, fps: 59.94)) && m.compose(at: 1).program.extent.size == CGSize(width: 1280, height: 720), "720p59.94 canvas")
        c(m.format.label == "720p59.94" && abs(m.format.exactFPS - 60 / 1.001) < 1e-9, "NTSC rate is 60/1.001")
        c(px(m.compose(at: 1).program, m, 380, 597).prefix(3).reduce(0, +) > 100, "title scales to 720p (bar at scaled position)")
        m.setFormat(VideoFormat(width: 3840, height: 2160, fps: 25))
        c(m.compose(at: 1).program.extent.size == CGSize(width: 3840, height: 2160) && px(m.compose(at: 1).program, m, 1140, 1790).prefix(3).reduce(0, +) > 100, "4K UHD canvas, title at 4K")
        _ = snapshot(m, dir, "6-title-4k.png")
        m.setFormat(VideoFormat(width: 1920, height: 1080, fps: 25, interlaced: true))
        c(m.format.label == "1080i50", "1080i50 label (field rate)")
        let woven = m.weave(top: CIImage(color: .red), bottom: CIImage(color: .blue), canvas: m.format.rect)
        c(px(woven, m, 5, 0).prefix(3) == [255, 0, 0] && px(woven, m, 5, 1).prefix(3) == [0, 0, 255] && px(woven, m, 5, 1079).prefix(3) == [0, 0, 255],
          "interlace weave: top field on even rows")
        m.setFormat(VideoFormat())

        // Placement
        m.setProgram(red.id)
        red.settings.placement.z = 0.5
        c(pixel(m, x: 10, y: 10) == [0, 0, 0] && pixel(m, x: 960, y: 540) == [255, 0, 0], "Z (zoom) 0.5 shrinks about centre")
        red.settings.placement.x = 25
        c(pixel(m, x: 700, y: 540) == [0, 0, 0] && pixel(m, x: 1400, y: 540) == [255, 0, 0], "X offset moves right")
        red.settings.placement = Placement(alpha: 0.5)
        c(near(pixel(m, x: 960, y: 540), [128, 0, 0]), "alpha 0.5")
        red.settings.placement = Placement(cropLeft: 50)
        c(pixel(m, x: 100, y: 540) == [0, 0, 0] && pixel(m, x: 1800, y: 540) == [255, 0, 0], "crop left 50% (picture stays in place)")
        red.settings.placement = Placement()

        // Colour
        red.settings.color.saturation = 0
        let gray = pixel(m, x: 960, y: 540)
        c(gray[0] == gray[1] && gray[1] == gray[2] && gray[0] > 20, "saturation 0 → grey")
        red.settings.color = ColorAdjust()

        // Layers
        red.settings.layers = [Layer(input: blue.id, placement: Placement(x: 30, y: -30, z: 0.33))]
        c(pixel(m, x: 1536, y: 216) == [0, 0, 255] && pixel(m, x: 300, y: 800) == [255, 0, 0], "layer: blue PiP over red")
        blue.settings.layers = [Layer(input: red.id)]   // cycle red → blue → red
        c(pixel(m, x: 300, y: 800) == [255, 0, 0], "layer cycle does not hang or recurse")
        blue.settings.layers = []
        red.settings.layers.append(Layer(input: green.id, visible: false))
        c(pixel(m, x: 300, y: 800) == [255, 0, 0], "hidden layer not drawn")
        _ = snapshot(m, dir, "7-layers.png")

        // Chroma key: green overlay keyed out over red
        red.settings.layers = []
        green.settings.key.enabled = true
        m.overlay(0, input: green.id, on: true)
        await wait(0.5)
        c(pixel(m, x: 960, y: 540) == [255, 0, 0], "chroma key removes green")
        green.settings.key.enabled = false
        c(pixel(m, x: 960, y: 540) == [0, 255, 0], "key off shows green")
        m.overlay(0, on: false)
        await wait(0.5)

        // T-bar and Zoom
        m.setPreview(blue.id)
        m.setTBar(0.5)
        c(near(pixel(m, x: 960, y: 540), [128, 0, 128], 6), "T-bar halfway blends")
        m.setTBar(1)
        c(m.program == blue.id && m.preview == red.id && m.tbar == 0, "T-bar at end takes Preview")
        m.transition(.zoom, duration: 0.2)
        await wait(0.3)
        c(m.program == red.id && pixel(m, x: 10, y: 10) == [255, 0, 0], "Zoom transition completes")

        // Clocks
        let f = DateFormatter(); f.dateFormat = "HH"
        c(m.resolve("{{Time:HH}}h") == f.string(from: Date()) + "h", "{{Time:HH}}")
        let nine = Calendar.current.date(bySettingHour: 9, minute: 58, second: 30, of: Date())!
        c(m.resolve("{{CountdownTo:10:00}}", now: nine) == "01:30" && Mixer.countdown(to: "09:00", now: nine) == "23:01:30", "{{CountdownTo}} (wraps to tomorrow)")

        // Excel
        let xlsx = dir.appendingPathComponent("score.xlsx")
        if makeXLSX(xlsx) {
            let t = try? DataSource.parse(Data(contentsOf: xlsx))
            c(t?.columns == ["Team", "Score", "Note"] && t?.rows == [["Hà Nội", "3", ""], ["Sài Gòn", "2.5", "x"]], "xlsx: shared + inline strings, numbers, gaps")
            let o = try? DataSource.parse(Data(contentsOf: xlsx), sheet: "other")
            c(o?.columns == ["K"] && o?.rows == [["TRUE"]], "xlsx: pick sheet by name, booleans")
            c((try? DataSource.parse(Data(contentsOf: xlsx), sheet: "Nope")) == nil, "xlsx: unknown sheet is an error")
            let src = DataSource(name: "XL", location: xlsx.path + "#Score", interval: 0.2)
            m.addSource(src)
            await wait(0.5)
            c(m.resolve("{{XL.Team[2]}}: {{XL.Score[2]}}") == "Sài Gòn: 2.5", "xlsx data source feeds tokens")
            m.removeSource(src)
        } else { c(false, "build xlsx fixture with /usr/bin/zip") }

        // API
        func api(_ q: String) async -> String {
            guard let (d, _) = try? await URLSession.shared.data(from: URL(string: "http://127.0.0.1:18089/api/?" + q)!) else { return "" }
            return String(decoding: d, as: UTF8.self)
        }
        _ = await api("Function=SetZoom&Input=Red&Value=0.5")
        _ = await api("Function=SetPanX&Input=Red&Value=-25")
        _ = await api("Function=SetAlpha&Input=Red&Value=255")
        _ = await api("Function=SetMultiViewOverlay&Input=Red&Value=1,Blue")
        c(red.settings.placement.z == 0.5 && red.settings.placement.x == -25 && red.settings.layers.first?.input == blue.id, "API SetZoom/SetPanX/SetMultiViewOverlay")
        _ = await api("Function=MultiViewOverlayOff&Input=Red&Value=1")
        c(red.settings.layers.first?.visible == false, "API MultiViewOverlayOff")
        let shot = dir.appendingPathComponent("snap.png")
        c(await api("Function=Snapshot&Value=" + shot.path).contains("successfully") && FileManager.default.fileExists(atPath: shot.path), "API Snapshot")

        // Project round trip of format, settings and layers
        red.settings.layers[0].visible = true
        m.setFormat(VideoFormat(width: 1280, height: 720, fps: 50))
        let proj = dir.appendingPathComponent("layers.olmproj")
        try? m.saveProject(to: proj)
        let m2 = Mixer(apiPort: nil, startClock: false)
        _ = try? m2.openProject(at: proj)
        let r2 = m2.inputs.first { $0.name == "Red" }, b2 = m2.inputs.first { $0.name == "Blue" }
        c(m2.format == m.format, "project restores format")
        c(r2?.settings.placement == red.settings.placement && r2?.settings.layers.first?.input == b2?.id && b2?.id != blue.id, "project restores settings, layers remapped to new inputs")
        return fails
    }

    /// Writes a 2-sheet workbook with the zip CLI (deflate), the way Excel stores one.
    static func makeXLSX(_ url: URL) -> Bool {
        let fm = FileManager.default
        let root = url.deletingLastPathComponent().appendingPathComponent("xlsx-src")
        try? fm.removeItem(at: root)
        let files: [String: String] = [
            "[Content_Types].xml": #"<?xml version="1.0"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"/>"#,
            "xl/workbook.xml": #"<?xml version="1.0"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Score" sheetId="1" r:id="rId1"/><sheet name="Other" sheetId="2" r:id="rId2"/></sheets></workbook>"#,
            "xl/_rels/workbook.xml.rels": #"<?xml version="1.0"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Target="/xl/worksheets/sheet2.xml"/></Relationships>"#,
            "xl/sharedStrings.xml": #"<?xml version="1.0"?><sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><si><t>Team</t></si><si><t>Score</t></si><si><r><t>Hà </t></r><r><t>Nội</t></r></si><si><t>Note</t></si></sst>"#,
            "xl/worksheets/sheet1.xml": #"<?xml version="1.0"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c><c r="C1" t="s"><v>3</v></c></row><row r="2"><c r="A2" t="s"><v>2</v></c><c r="B2"><v>3</v></c></row><row r="3"/><row r="4"><c r="A4" t="inlineStr"><is><t>Sài Gòn</t></is></c><c r="B4"><v>2.5</v></c><c r="C4" t="str"><v>x</v></c></row></sheetData></worksheet>"#,
            "xl/worksheets/sheet2.xml": #"<?xml version="1.0"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row><c t="inlineStr"><is><t>K</t></is></c></row><row><c t="b"><v>1</v></c></row></sheetData></worksheet>"#,
        ]
        for (path, xml) in files {
            let f = root.appendingPathComponent(path)
            try? fm.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? xml.write(to: f, atomically: true, encoding: .utf8)
        }
        try? fm.removeItem(at: url)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        p.arguments = ["-q", "-r", "-X", url.path, "."]
        p.currentDirectoryURL = root
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    /// Video-file audio → tap → mixer strip → master, then a 2 s recording with both tracks.
    @MainActor
    static func audioAndRecording(_ dir: URL, _ check: (Bool, String) -> Void) async -> Int {
        let wav = dir.appendingPathComponent("tone.caf")
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let n = AVAudioFrameCount(48_000 * 4)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: n)!
        buf.frameLength = n
        for c in 0..<2 { for i in 0..<Int(n) { buf.floatChannelData![c][i] = 0.5 * sin(2 * .pi * 440 * Float(i) / 48_000) } }
        try? FileManager.default.removeItem(at: wav)
        do { try AVAudioFile(forWriting: wav, settings: fmt.settings).write(from: buf) } catch { check(false, "write tone: \(error)"); return 1 }

        let mixer = Mixer(apiPort: nil, startClock: true)
        let tone = VideoInput(url: wav, audioMixer: mixer.audio)
        mixer.add(tone)
        try? await Task.sleep(for: .seconds(1.5))
        var fails = 0
        func c(_ ok: Bool, _ s: String) { check(ok, s); if !ok { fails += 1 } }
        c(tone.audio != nil, "audio file input gets a mixer strip")
        c((tone.audio?.level ?? 0) > 0.5, "strip meter sees the tone (level \(tone.audio?.level ?? 0))")
        c(mixer.audio.masterLevel > 0.5, "master meter sees the tone (level \(mixer.audio.masterLevel))")
        tone.audio?.muted = true
        try? await Task.sleep(for: .seconds(0.4))
        c(mixer.audio.masterLevel < 0.05, "mute silences master")

        // Solo a muted strip (pre-listen): the solo bus carries it, Master stays silent. Monitor forced off so the speakers stay quiet.
        var soloLevel: Float = 0
        mixer.audio.soloBus.installTap(onBus: 0, bufferSize: 1024, format: nil) { b, _ in let l = AudioMixer.peak(b); DispatchQueue.main.async { soloLevel = l } }
        tone.audio?.solo = true
        mixer.audio.monitor = false
        try? await Task.sleep(for: .seconds(0.5))
        c(mixer.audio.soloActive && soloLevel > 0.5 && mixer.audio.masterLevel < 0.05,
          "solo pre-listens a muted strip (solo bus \(soloLevel), master \(mixer.audio.masterLevel))")
        c(mixer.audio.master.destination(forMixer: mixer.audio.engine.mainMixerNode, bus: 0)?.volume == 0, "while soloed the monitor hears the solo bus only")
        tone.audio?.solo = false
        mixer.audio.soloBus.removeTap(onBus: 0)
        c(!mixer.audio.soloActive && !mixer.audio.monitor && tone.audio?.soloSend?.volume == 0, "solo off restores the monitor (off)")
        tone.audio?.muted = false

        let green = ColorInput(AddInputSheet.srgb(Color(nsColor: AddInputSheet.swatches[2].1)), name: "g")
        c(green.source.uppercased().hasPrefix("#00FF00"), "Green Screen swatch is #00FF00 (\(green.source))")

        // Monitor device switch (monitor is off: no sound). The system default must work; an unknown device falls back to it.
        if let dev = AudioDevices.outputs().first(where: { $0.id == AudioDevices.defaultOutput() }) {
            mixer.audio.monitorDevice = dev.uid
            try? await Task.sleep(for: .seconds(0.8))
            c(mixer.audio.engine.isRunning && mixer.audio.masterLevel > 0.5, "monitor device switch keeps the engine and Master running (\(dev.name))")
            mixer.audio.monitorDevice = "no-such-device"
            try? await Task.sleep(for: .seconds(0.8))
            c(mixer.audio.engine.isRunning && mixer.audio.masterLevel > 0.5, "unknown monitor device falls back to the default output")
            mixer.audio.monitorDevice = nil
            try? await Task.sleep(for: .seconds(0.5))
        }

        _ = mixer.perform("AudioBusOff", ["input": "1", "value": "M"])
        try? await Task.sleep(for: .seconds(0.4))
        c(!tone.settings.audio.toMaster && mixer.audio.masterLevel < 0.05 && (tone.audio?.level ?? 0) > 0.5,
          "AudioBusOff M: strip still metered, Master silent (master \(mixer.audio.masterLevel))")
        _ = mixer.perform("AudioBusOn", ["input": "1", "value": "M"])
        try? await Task.sleep(for: .seconds(0.4))
        c(mixer.audio.masterLevel > 0.5, "AudioBusOn M restores Master")
        let legacy = try? JSONDecoder().decode(AudioFX.self, from: Data(#"{"gain":0,"pan":0,"eqLow":0,"eqMid":0,"eqHigh":0,"compressor":false,"threshold":-20,"followVideo":false}"#.utf8))
        c(legacy?.toMaster == true, "older projects (no master key) decode with Master on")

        let mov = dir.appendingPathComponent("record-test.mov")
        try? FileManager.default.removeItem(at: mov)
        do { try mixer.startRecording(to: mov) } catch { c(false, "start recording: \(error)"); return fails }
        try? await Task.sleep(for: .seconds(2))
        await withCheckedContinuation { cont in mixer.stopRecording { _ in cont.resume() } }
        let asset = AVURLAsset(url: mov)
        let v = (try? await asset.loadTracks(withMediaType: .video).count) ?? 0
        let a = (try? await asset.loadTracks(withMediaType: .audio).count) ?? 0
        let d = (try? await asset.load(.duration).seconds) ?? 0
        c(v == 1 && a == 1 && abs(d - 2) < 0.5, "recording has video+audio, ~2 s (v\(v) a\(a) \(String(format: "%.2f", d))s)")

        // Record settings: 1080p30 project → 1280×720 at 25 fps, 4 Mbps, AAC 128 kbps.
        let mov2 = dir.appendingPathComponent("record-720p25.mov")
        try? FileManager.default.removeItem(at: mov2)
        for codec in Recorder.Codec.allCases {
            let u = dir.appendingPathComponent("codec-check.mov")
            try? FileManager.default.removeItem(at: u)
            var cs = RecordSettings(codec: codec)
            cs.videoMbps = 20
            c((try? Recorder(url: u, format: mixer.format, settings: cs, audioFormat: mixer.audio.masterFormat)) != nil, "recorder accepts \(codec.rawValue) settings")
        }
        let noise = NoiseInput(name: "Noise", kind: .color)   // incompressible, so the encoder has to use its bitrate
        mixer.add(noise)
        mixer.setProgram(noise.id)
        let rs = RecordSettings(codec: .h264, height: 720, fps: 25, videoMbps: 4, audioKbps: 128)
        c(rs.summary(for: mixer.format) == "H.264 · 1280×720 · 25 fps · 4.0 Mbps · AAC 128 kbps", "record summary (\(rs.summary(for: mixer.format)))")
        do { try mixer.startRecording(to: mov2, settings: rs) } catch { c(false, "start 720p25 recording: \(error)"); return fails }
        try? await Task.sleep(for: .seconds(3))
        await withCheckedContinuation { cont in mixer.stopRecording { _ in cont.resume() } }
        if let track = try? await AVURLAsset(url: mov2).loadTracks(withMediaType: .video).first,
           let (size, fps, rate) = try? await track.load(.naturalSize, .nominalFrameRate, .estimatedDataRate) {
            c(size == CGSize(width: 1280, height: 720), "recording scaled to 1280×720 (\(size))")
            c(abs(fps - 25) < 2, "recording rate ≈25 fps (\(fps))")
            c(rate > 2.5e6 && rate < 6e6, "recording bitrate near 4 Mbps (\(Int(rate / 1000)) kbps)")
        } else { c(false, "720p25 recording has a video track") }

        tone.audio?.volume = 0.5
        tone.audio?.muted = true
        let proj = dir.appendingPathComponent("audio.olmproj")
        try? mixer.saveProject(to: proj)
        let m2 = Mixer(apiPort: nil, startClock: false)
        _ = try? m2.openProject(at: proj)
        try? await Task.sleep(for: .seconds(1.5))
        let ch = m2.inputs.first?.audio
        c(ch?.volume == 0.5 && ch?.muted == true, "project restores fader + mute on video audio (attached async)")
        return fails
    }

    @MainActor
    static func snapshot(_ mixer: Mixer, _ dir: URL, _ name: String) -> Data {
        let img = mixer.compose(at: CACurrentMediaTime()).program
        let cg = GPU.context.createCGImage(img, from: mixer.format.rect)!
        let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])!
        try? png.write(to: dir.appendingPathComponent(name))
        return png
    }

    /// RGB at canvas point (top-left origin).
    @MainActor
    static func pixel(_ mixer: Mixer, x: Int, y: Int) -> [Int] {
        let img = mixer.compose(at: CACurrentMediaTime()).program
        var px = [UInt8](repeating: 0, count: 4)
        GPU.context.render(img, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: x, y: mixer.format.height - y - 1, width: 1, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return px.prefix(3).map(Int.init)
    }
}

/// Fresh random pixels every frame (self-test only).
final class NoiseInput: Input {
    override func frame(at t: CFTimeInterval) -> CIImage? {
        CIFilter(name: "CIRandomGenerator")!.outputImage!
            .transformed(by: .init(translationX: CGFloat.random(in: 0...1000), y: CGFloat.random(in: 0...1000)))
            .cropped(to: CGRect(x: 0, y: 0, width: 1920, height: 1080))
    }
}
