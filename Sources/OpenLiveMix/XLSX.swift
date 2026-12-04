import Compression
import Foundation

/// Minimal Excel .xlsx reader: one worksheet → header row + rows of display strings.
/// No dependency: the zip is read from its central directory and inflated with the Compression framework.
enum XLSX {
    struct Failure: LocalizedError { var errorDescription: String? }

    static func isZip(_ data: Data) -> Bool { data.starts(with: [0x50, 0x4B, 0x03, 0x04]) }

    /// `sheet`: worksheet name (case-insensitive); nil = first sheet.
    static func parse(_ data: Data, sheet: String?) throws -> (columns: [String], rows: [[String]]) {
        let zip = try unzip(data)
        func xml(_ path: String) throws -> XMLDocument {
            guard let d = zip[path] else { throw Failure(errorDescription: "Not an Excel workbook (missing \(path))") }
            return try XMLDocument(data: d)
        }
        // Sheet name → relationship id → worksheet part.
        let sheets = elements(try xml("xl/workbook.xml"), "sheet").map { e in
            (name: e.attribute(forName: "name")?.stringValue ?? "",
             rid: e.attributes?.first { $0.localName == "id" }?.stringValue ?? "")
        }
        guard let chosen = sheet.map({ s in sheets.first { $0.name.caseInsensitiveCompare(s) == .orderedSame } }) ?? sheets.first else {
            throw Failure(errorDescription: "Sheet \"\(sheet ?? "")\" not found. Sheets: \(sheets.map(\.name).joined(separator: ", "))")
        }
        let rels = elements(try xml("xl/_rels/workbook.xml.rels"), "Relationship")
        guard var target = rels.first(where: { $0.attribute(forName: "Id")?.stringValue == chosen.rid })?.attribute(forName: "Target")?.stringValue else {
            throw Failure(errorDescription: "Worksheet part for \(chosen.name) not found")
        }
        target = target.hasPrefix("/") ? String(target.dropFirst()) : "xl/" + target

        let shared = (try? xml("xl/sharedStrings.xml")).map { doc in
            elements(doc, "si").map { si in elements(si, "t").map { $0.stringValue ?? "" }.joined() }
        } ?? []

        var grid: [[String]] = []
        for row in elements(try xml(target), "row") {
            var cells: [String] = []
            for c in elements(row, "c") {
                let col = column(of: c.attribute(forName: "r")?.stringValue ?? "") ?? cells.count
                let type = c.attribute(forName: "t")?.stringValue
                let v = elements(c, "v").first?.stringValue ?? ""
                let text: String
                switch type {
                case "s": text = Int(v).flatMap { shared.indices.contains($0) ? shared[$0] : nil } ?? ""
                case "inlineStr": text = elements(c, "t").map { $0.stringValue ?? "" }.joined()
                case "b": text = v == "1" ? "TRUE" : "FALSE"
                default: text = v   // numbers, cached formula results ("str"), errors
                }
                if cells.count <= col { cells += Array(repeating: "", count: col - cells.count + 1) }
                cells[col] = text
            }
            if cells.contains(where: { !$0.isEmpty }) { grid.append(cells) }
        }
        guard !grid.isEmpty else { return ([], []) }
        let header = grid.removeFirst()
        let width = max(header.count, grid.map(\.count).max() ?? 0)
        let pad = { (r: [String]) in r + Array(repeating: "", count: max(0, width - r.count)) }
        return (pad(header), grid.map(pad))
    }

    /// "AB12" → 27 (0-based column).
    static func column(of ref: String) -> Int? {
        var n = 0, any = false
        for ch in ref.unicodeScalars {
            guard ch.properties.isUppercase || ch.properties.isLowercase, let a = Character(ch).uppercased().unicodeScalars.first?.value else { break }
            n = n * 26 + Int(a) - 64
            any = true
        }
        return any ? n - 1 : nil
    }

    private static func elements(_ node: XMLNode, _ localName: String) -> [XMLElement] {
        var out: [XMLElement] = []
        func walk(_ n: XMLNode) {
            for c in n.children ?? [] {
                if let e = c as? XMLElement, e.localName == localName { out.append(e) }
                walk(c)
            }
        }
        walk(node)
        return out
    }

    // MARK: zip

    /// Reads every entry via the central directory (sizes there are valid even when local headers use data descriptors).
    /// ponytail: no Zip64 (workbooks over 4 GB) and no encrypted entries.
    static func unzip(_ d: Data) throws -> [String: Data] {
        let b = [UInt8](d)
        func u16(_ o: Int) -> Int { Int(b[o]) | Int(b[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        guard b.count >= 22, let eocd = stride(from: b.count - 22, through: max(0, b.count - 22 - 65_535), by: -1)
            .first(where: { u32($0) == 0x0605_4B50 }) else { throw Failure(errorDescription: "Not a zip file") }
        var p = u32(eocd + 16)
        var out: [String: Data] = [:]
        for _ in 0..<u16(eocd + 10) {
            guard p + 46 <= b.count, u32(p) == 0x0201_4B50 else { throw Failure(errorDescription: "Corrupt zip directory") }
            let method = u16(p + 10), csize = u32(p + 20), usize = u32(p + 24)
            let nlen = u16(p + 28), elen = u16(p + 30), clen = u16(p + 32), local = u32(p + 42)
            let name = String(decoding: b[(p + 46)..<(p + 46 + nlen)], as: UTF8.self)
            p += 46 + nlen + elen + clen
            guard local + 30 <= b.count, u32(local) == 0x0403_4B50 else { continue }
            let start = local + 30 + u16(local + 26) + u16(local + 28)
            guard start + csize <= b.count else { continue }
            let src = Array(b[start..<(start + csize)])
            switch method {
            case 0: out[name] = Data(src)
            case 8:
                var dst = [UInt8](repeating: 0, count: max(usize, 1))
                let n = compression_decode_buffer(&dst, dst.count, src, src.count, nil, COMPRESSION_ZLIB)   // raw DEFLATE
                if n == usize { out[name] = Data(dst.prefix(n)) }
            default: continue
            }
        }
        return out
    }
}
