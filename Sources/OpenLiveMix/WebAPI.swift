import Foundation
import Network

/// vMix-style HTTP control: GET /api/?Function=SetText&Input=1&SelectedName=Headline.Text&Value=Hello
/// GET /api/ with no Function returns state XML. Works with Stream Deck / Companion HTTP actions, curl, scripts.
final class WebAPI {
    let port: UInt16
    private var listener: NWListener?
    private weak var mixer: Mixer?
    private let queue = DispatchQueue(label: "webapi")
    private(set) var lan: Bool

    init(port: UInt16, mixer: Mixer, lan: Bool = UserDefaults.standard.bool(forKey: "apiLAN")) {
        self.port = port
        self.mixer = mixer
        self.lan = lan
        start()
    }

    /// Localhost only by default; LAN mode lets other machines (Companion, phones) control this app without auth, like vMix.
    func setLAN(_ on: Bool) {
        lan = on
        UserDefaults.standard.set(on, forKey: "apiLAN")
        start()
    }

    private func start() {
        listener?.cancel()
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let p = NWEndpoint.Port(rawValue: port)!
        if !lan { params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: p) }
        guard let l = try? (lan ? NWListener(using: params, on: p) : NWListener(using: params)) else { return }
        l.stateUpdateHandler = { if case .failed(let e) = $0 { NSLog("Web API on port \(p) failed: \(e)") } }
        l.newConnectionHandler = { [weak self] c in self?.handle(c) }
        l.start(queue: queue)
        listener = l
    }

    private func handle(_ c: NWConnection) {
        c.start(queue: queue)
        c.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, _, _ in
            guard let self, let data, let head = String(data: data, encoding: .utf8)?.split(separator: "\r\n").first else { c.cancel(); return }
            let parts = head.split(separator: " ")
            let target = parts.count > 1 ? String(parts[1]) : "/"
            let comps = URLComponents(string: target)
            var q: [String: String] = [:]
            for item in comps?.queryItems ?? [] { q[item.name.lowercased()] = item.value ?? "" }
            DispatchQueue.main.async {
                let (status, type, body): (String, String, String)
                if comps?.path.lowercased().hasPrefix("/api") == true, let mixer = self.mixer {
                    if let fn = q["function"] {
                        let r = mixer.perform(fn, q)
                        (status, type, body) = (r.ok ? "200 OK" : "400 Bad Request", "text/plain", r.message)
                    } else {
                        (status, type, body) = ("200 OK", "text/xml", mixer.stateXML())
                    }
                } else {
                    (status, type, body) = ("404 Not Found", "text/plain", "Use /api/")
                }
                let bytes = Data(body.utf8)
                let header = "HTTP/1.1 \(status)\r\nContent-Type: \(type); charset=utf-8\r\nContent-Length: \(bytes.count)\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
                c.send(content: Data(header.utf8) + bytes, completion: .contentProcessed { _ in c.cancel() })
            }
        }
    }
}

extension Mixer {
    /// Executes one API function. Parameter keys are lowercased.
    func perform(_ function: String, _ q: [String: String]) -> (ok: Bool, message: String) {
        let fn = function.lowercased()
        let target = input(q["input"])
        let value = q["value"] ?? ""
        let dur = q["duration"].flatMap(Double.init).map { $0 / 1000 }
        func done() -> (Bool, String) { (true, "Function completed successfully.") }
        func fail(_ m: String) -> (Bool, String) { (false, m) }

        if fn.hasPrefix("overlayinput"), let n = Int(String(fn.dropFirst(12).prefix(1))) {
            let rest = fn.dropFirst(13)
            switch rest {
            case "": overlay(n - 1, input: target?.id)
            case "in": overlay(n - 1, input: target?.id, on: true)
            case "out", "off": overlay(n - 1, on: false)
            default: return fail("Unknown function")
            }
            return done()
        }
        switch fn {
        case "cut": transition(.cut, to: target?.id)
        case "fade": transition(.fade, duration: dur, to: target?.id)
        case "wipe": transition(.wipe, duration: dur, to: target?.id)
        case "slide": transition(.slide, duration: dur, to: target?.id)
        case "zoom": transition(.zoom, duration: dur, to: target?.id)
        case "setfader":   // T-bar, 0…255 like vMix
            guard let v = Double(value) else { return fail("Value 0-255 required") }
            setTBar(v / 255)
        case "setpanx", "setpany", "setzoom", "setalpha", "setrotation":
            guard let target, let v = Double(value) else { return fail("Input and numeric Value required") }
            switch fn {
            case "setpanx": target.settings.placement.x = v
            case "setpany": target.settings.placement.y = v
            case "setzoom": target.settings.placement.z = max(0, v)
            case "setrotation": target.settings.placement.rotation = v
            default: target.settings.placement.alpha = max(0, min(255, v)) / 255
            }
        case "setmultiviewoverlay":   // Value=layer,input (layer 1-10)
            let parts = value.split(separator: ",", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
            guard let target, parts.count == 2, let n = Int(parts[0]), (1...InputSettings.maxLayers).contains(n) else { return fail("Value=layer,input required") }
            let src = input(parts[1])
            while target.settings.layers.count < n { target.settings.layers.append(Layer()) }
            target.settings.layers[n - 1].input = src?.id
        case "multiviewoverlayon", "multiviewoverlayoff", "multiviewoverlay":
            guard let target, let n = Int(value), target.settings.layers.indices.contains(n - 1) else { return fail("Input and Value=layer required") }
            target.settings.layers[n - 1].visible = fn == "multiviewoverlayon" ? true : fn == "multiviewoverlayoff" ? false : !target.settings.layers[n - 1].visible
        case "snapshot":
            guard snapshot(to: value.isEmpty ? nil : URL(fileURLWithPath: value)) != nil else { return fail("Snapshot failed") }
        case "cutdirect", "activeinput":
            guard let target else { return fail("Input not found") }
            setProgram(target.id)
        case "previewinput":
            guard let target else { return fail("Input not found") }
            setPreview(target.id)
        case "fadetoblack": fadeToBlack()
        case "overlayinputalloff": for i in 0..<4 { overlay(i, on: false) }
        case "settext":
            guard let title = target as? TitleInput else { return fail("Title input not found") }
            guard title.setText(field: q["selectedname"] ?? title.template.elements.first?.name ?? "", value) else { return fail("Field not found") }
        case "setvolume", "setmastervolume":
            guard let v = Float(value) else { return fail("Value 0-100 required") }
            let level = sqrt(max(0, min(100, v)) / 100)
            if fn == "setmastervolume" { audio.masterVolume = level } else {
                guard let ch = target?.audio else { return fail("Input has no audio") }
                ch.volume = level
            }
        case "setgain":   // dB
            guard let target, let v = Double(value) else { return fail("Input and Value (dB) required") }
            target.settings.audio.gain = max(-24, min(24, v))
        case "setbalance":
            guard let target, let v = Double(value) else { return fail("Input and Value -1..1 required") }
            target.settings.audio.pan = max(-1, min(1, v))
        case "audioautoon", "audioautooff":
            guard let target else { return fail("Input not found") }
            target.settings.audio.followVideo = fn == "audioautoon"
        case "solo", "soloon", "solooff":
            guard let ch = target?.audio else { return fail("Input has no audio") }
            ch.solo = fn == "soloon" ? true : fn == "solooff" ? false : !ch.solo
        case "audiobuson", "audiobusoff", "audiobus":   // Value=M (Master is the only bus)
            guard let target, target.audio != nil else { return fail("Input has no audio") }
            guard value.isEmpty || value.uppercased() == "M" else { return fail("Only bus M (Master) exists") }
            target.settings.audio.toMaster = fn == "audiobuson" ? true : fn == "audiobusoff" ? false : !target.settings.audio.toMaster
        case "audioon", "audiooff", "audio":
            guard let ch = target?.audio else { return fail("Input has no audio") }
            ch.muted = fn == "audiooff" ? true : fn == "audioon" ? false : !ch.muted
        case "play", "pause", "playpause", "restart":
            guard let v = target as? VideoInput else { return fail("Video input not found") }
            if fn == "restart" { v.restart() } else if fn == "playpause" || (fn == "play") != v.playing { v.togglePlay() }
        case "datasourcenextrow", "datasourcepreviousrow", "datasourceselectrow":
            let parts = value.split(separator: ",", maxSplits: 2).map(String.init)
            guard let src = parts.first.flatMap(source) else { return fail("Data source not found") }
            if fn == "datasourcenextrow" { src.next() }
            else if fn == "datasourcepreviousrow" { src.previous() }
            else if let r = parts.last.flatMap(Int.init) { src.row = max(0, min(src.rows.count - 1, r)) }
        case "startrecording":
            try? startRecording(to: Self.defaultRecordingURL())
        case "stoprecording": stopRecording()
        case "startstreaming":
            let d = UserDefaults.standard
            guard let url = d.string(forKey: "streamURL"), !url.isEmpty else { return fail("Stream not configured") }
            startStreaming(url: url, key: d.string(forKey: "streamKey") ?? "", bitrate: d.integer(forKey: "streamBitrate").nonZero ?? 6_000_000)
        case "stopstreaming": stopStreaming()
        default: return fail("Unknown function \(function)")
        }
        return done()
    }

    func stateXML() -> String {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        }
        var x = "<vmix><version>OpenLiveMix 0.1</version><inputs>"
        for (i, input) in inputs.enumerated() {
            let type = input.kind.rawValue.capitalized
            var attrs = "key=\"\(input.id.uuidString)\" number=\"\(i + 1)\" type=\"\(type)\" title=\"\(esc(input.name))\""
            if let ch = input.audio {
                attrs += " muted=\"\(ch.muted ? "True" : "False")\" volume=\"\(Int(ch.volume * ch.volume * 100))\""
                attrs += " solo=\"\(ch.solo ? "True" : "False")\" audiobusses=\"\(input.settings.audio.toMaster ? "M" : "")\""
            }
            x += "<input \(attrs)>\(esc(input.name))"
            if let t = input as? TitleInput {
                for (j, e) in t.template.elements.enumerated() where e.kind != .box {
                    x += "<text index=\"\(j)\" name=\"\(esc(e.name)).Text\">\(esc(t.resolvedText(e.id)))</text>"
                }
            }
            x += "</input>"
        }
        x += "</inputs><overlays>"
        for (i, o) in overlays.enumerated() { x += "<overlay number=\"\(i + 1)\">\(number(of: o).map(String.init) ?? "")</overlay>" }
        x += "</overlays><preview>\(number(of: preview) ?? 0)</preview><active>\(number(of: program) ?? 0)</active>"
        x += "<fadeToBlack>\(ftb ? "True" : "False")</fadeToBlack><recording>\(recording != nil ? "True" : "False")</recording>"
        x += "<streaming>\(streaming != nil ? "True" : "False")</streaming>"
        x += "<audio><master volume=\"\(Int(audio.masterVolume * audio.masterVolume * 100))\"/></audio></vmix>"
        return x
    }

    static func defaultRecordingURL() -> URL {
        let dir = RecordSettings.saved.directory
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return dir.appendingPathComponent("OpenLiveMix \(f.string(from: Date())).mov")
    }
}

extension Int { var nonZero: Int? { self == 0 ? nil : self } }
