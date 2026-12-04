import Foundation

/// A polled table: CSV or JSON from a URL (http/https, e.g. a Google Sheet published as CSV) or a local file.
final class DataSource: ObservableObject, Identifiable {
    let id = UUID()
    @Published var name: String
    @Published var location: String { didSet { start() } }
    @Published var interval: Double
    @Published private(set) var columns: [String] = []
    @Published private(set) var rows: [[String]] = []
    @Published var row = 0 { didSet { if row != oldValue { onChange() } } }
    @Published private(set) var status = "…"
    var onChange: () -> Void = {}

    private var task: Task<Void, Never>?
    private var lastData: Data?
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        c.timeoutIntervalForRequest = 10
        return URLSession(configuration: c)
    }()

    init(name: String, location: String, interval: Double = 2) {
        self.name = name
        self.location = location
        self.interval = interval
    }

    /// Excel: append #SheetName to pick a worksheet (default: the first one).
    var url: URL? {
        let s = location.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("/") || s.hasPrefix("~") { return URL(fileURLWithPath: (split(s).path as NSString).expandingTildeInPath) }
        return URL(string: s)
    }

    var sheet: String? { split(location.trimmingCharacters(in: .whitespaces)).sheet }

    private func split(_ s: String) -> (path: String, sheet: String?) {
        guard let r = s.range(of: "#", options: .backwards), !s[r.upperBound...].isEmpty else { return (s, nil) }
        return (String(s[..<r.lowerBound]), String(s[r.upperBound...]).removingPercentEncoding)
    }

    func start() {
        task?.cancel()
        task = Task { @MainActor [weak self] in
            while !Task.isCancelled, let self {
                await self.fetch()
                try? await Task.sleep(for: .seconds(max(0.2, self.interval)))
            }
        }
    }

    func stop() { task?.cancel() }

    @MainActor func fetch() async {
        guard let url else { status = "Invalid URL"; return }
        do {
            let (data, _) = try await Self.session.data(from: url)
            guard data != lastData else { return }
            lastData = data
            let table = try Self.parse(data, sheet: sheet)
            columns = table.columns
            rows = table.rows
            row = min(row, max(0, rows.count - 1))
            status = "\(rows.count) rows · \(Date().formatted(date: .omitted, time: .standard))"
            onChange()
        } catch {
            status = "Error: \(error.localizedDescription)"
        }
    }

    // MARK: lookup

    func column(_ name: String) -> Int? {
        columns.firstIndex { $0.caseInsensitiveCompare(name.trimmingCharacters(in: .whitespaces)) == .orderedSame }
    }

    func value(_ col: String, row r: Int? = nil) -> String? {
        guard let c = column(col) else { return nil }
        let i = r ?? row
        guard rows.indices.contains(i), rows[i].indices.contains(c) else { return "" }
        return rows[i][c]
    }

    func allValues(_ col: String) -> [String] {
        guard let c = column(col) else { return [] }
        return rows.compactMap { $0.indices.contains(c) ? $0[c] : nil }.filter { !$0.isEmpty }
    }

    func next() { if !rows.isEmpty { row = (row + 1) % rows.count } }
    func previous() { if !rows.isEmpty { row = (row - 1 + rows.count) % rows.count } }

    // MARK: parsing

    struct ParseError: LocalizedError { var errorDescription: String? }

    static func parse(_ data: Data, sheet: String? = nil) throws -> (columns: [String], rows: [[String]]) {
        if XLSX.isZip(data) { return try XLSX.parse(data, sheet: sheet) }
        let trimmed = data.drop { $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 || $0 == 0xEF || $0 == 0xBB || $0 == 0xBF }
        if let first = trimmed.first, first == UInt8(ascii: "[") || first == UInt8(ascii: "{") {
            return try parseJSON(Data(trimmed))
        }
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw ParseError(errorDescription: "Not text")
        }
        let body = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text   // Excel "CSV UTF-8" BOM
        let header = body.prefix { $0 != "\n" }
        let sep: Unicode.Scalar = header.filter { $0 == ";" }.count > header.filter { $0 == "," }.count ? ";" : ","   // vi/EU Excel exports ';'
        var table = parseCSV(body, separator: sep)
        guard !table.isEmpty else { return ([], []) }
        let columns = table.removeFirst()
        return (columns, table)
    }

    /// JSON: an array of objects, an object holding such an array, or a single object (one row).
    static func parseJSON(_ data: Data) throws -> (columns: [String], rows: [[String]]) {
        let any = try JSONSerialization.jsonObject(with: data)
        var objects: [[String: Any]] = []
        if let arr = any as? [[String: Any]] { objects = arr }
        else if let obj = any as? [String: Any] {
            objects = obj.values.lazy.compactMap { $0 as? [[String: Any]] }.first ?? [obj]
        }
        var columns: [String] = []
        for o in objects { for k in o.keys.sorted() where !columns.contains(k) { columns.append(k) } }
        let rows = objects.map { o in columns.map { k in o[k].map { v in v is NSNull ? "" : "\(v)" } ?? "" } }
        return (columns, rows)
    }

    /// RFC 4180-ish: quoted fields, escaped quotes, commas/newlines inside quotes, CRLF.
    static func parseCSV(_ text: String, separator: Unicode.Scalar = ",") -> [[String]] {
        var rows: [[String]] = [], row: [String] = [], field = ""
        var quoted = false
        var it = text.unicodeScalars.makeIterator()
        var pending: Unicode.Scalar? = nil
        while let c = pending ?? it.next() {
            pending = nil
            if quoted {
                if c == "\"" {
                    if let n = it.next() {
                        if n == "\"" { field.unicodeScalars.append("\"") } else { quoted = false; pending = n }
                    } else { quoted = false }
                } else { field.unicodeScalars.append(c) }
                continue
            }
            switch c {
            case "\"": quoted = true
            case separator: row.append(field); field = ""
            case "\r": break
            case "\n": row.append(field); field = ""; rows.append(row); row = []
            default: field.unicodeScalars.append(c)
            }
        }
        if !field.isEmpty || !row.isEmpty { row.append(field); rows.append(row) }
        return rows.filter { !($0.count == 1 && $0[0].isEmpty) }
    }
}
