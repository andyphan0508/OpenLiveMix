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

        failures += await audioAndRecording(dir, check)
        print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED", "— snapshots in", dir.path)
        return failures == 0 ? 0 : 1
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
        tone.audio?.muted = false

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
        let cg = GPU.context.createCGImage(img, from: Canvas.rect)!
        let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])!
        try? png.write(to: dir.appendingPathComponent(name))
        return png
    }

    /// RGB at canvas point (top-left origin).
    @MainActor
    static func pixel(_ mixer: Mixer, x: Int, y: Int) -> [Int] {
        let img = mixer.compose(at: CACurrentMediaTime()).program
        var px = [UInt8](repeating: 0, count: 4)
        GPU.context.render(img, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: x, y: Int(Canvas.height) - y - 1, width: 1, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        return px.prefix(3).map(Int.init)
    }
}
