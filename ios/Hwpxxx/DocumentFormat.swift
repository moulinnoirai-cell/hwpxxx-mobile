import Foundation

/// Which document a file is, and whether its bytes look like that document.
/// Mirrors HostIntents.documentFormat and the signature rules of FileStore/ExportStore. The engine (WebAssembly, inside the
/// page) does the full parse; these checks keep foreign or broken files away from it and from the user's folder.
enum DocumentFormat {
    static let documents: Set<String> = ["hwp", "hwpx", "hml"]
    static let readable: Set<String> = ["hwp", "hwpx", "hml", "pdf"]

    private static let hwp5Header: [UInt8] = [0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1]
    private static let hwp3Header: [UInt8] = Array("HWP Document File V3.00".utf8)
    private static let pdfHeader: [UInt8] = Array("%PDF-".utf8)

    private static func starts(_ data: Data, with header: [UInt8]) -> Bool {
        data.count >= header.count && data.prefix(header.count).elementsEqual(header)
    }
    static func isHwp3(_ data: Data) -> Bool { starts(data, with: hwp3Header) }
    static func isHwp5(_ data: Data) -> Bool { starts(data, with: hwp5Header) }
    static func isPdf(_ data: Data) -> Bool { starts(data, with: pdfHeader) }

    static func fileExtension(_ name: String) -> String {
        guard let dot = name.lastIndex(of: ".") else { return "" }
        return String(name[name.index(after: dot)...]).lowercased()
    }

    /// Format of a stored file by its name: hwp, hwpx, hml, pdf or "" (ExportStore.documentFormat).
    static func ofName(_ name: String) -> String {
        let ext = fileExtension(name)
        return readable.contains(ext) ? ext : ""
    }

    /// Format of a file another app or the picker handed over (HostIntents.documentFormat): the name's extension first, then
    /// distinctive headers, then the MIME type, then other signatures. nil means "not a document we open".
    static func detect(name: String, mime: String?, head: Data) -> String? {
        let ext = fileExtension(name)
        if readable.contains(ext) { return ext }
        if isPdf(head) { return "pdf" }
        if isHwp3(head) { return "hwp" }
        let type = (mime ?? "").lowercased()
        if type == "application/pdf" { return "pdf" }
        if type.contains("hwpx") { return "hwpx" }
        if type.contains("hml") { return "hml" }
        if type.contains("hwp") || type.contains("haansoft") { return "hwp" }
        if isHwp5(head) { return "hwp" }
        if head.count >= 4 && head.prefix(4).elementsEqual([0x50, 0x4b, 0x03, 0x04]) { return "hwpx" }
        let start = String(decoding: head.prefix(64), as: UTF8.self).replacingOccurrences(of: "\u{FEFF}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if start.hasPrefix("<") { return "hml" }
        return nil
    }

    /// The name shown in the editor always carries the extension the format needs (HostIntents.nameWithExtension).
    static func nameWithExtension(_ name: String, _ format: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "문서" : trimmed
        return fileExtension(base) == format ? base : base + "." + format
    }

    /// File and folder names (FileStore.name).
    static func validateName(_ name: String) throws {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw HostError("이름을 입력해 주세요.") }
        let control = name.unicodeScalars.contains { $0 == "/" || $0 == "\\" || $0.value < 0x20 || $0.value == 0x7f }
        if name != name.trimmingCharacters(in: .whitespacesAndNewlines) || name == "." || name == ".." || control || name.utf8.count > 240 {
            throw HostError("이름의 앞뒤 공백, /, \\ 또는 제어 문자를 지우고 240바이트 이내로 입력해 주세요.")
        }
    }

    /// A document read from a file (HWP 3.0 and PDF originals are allowed: they open read-only).
    static func validateForRead(_ data: Data, _ format: String) throws { _ = try checked(data, format, reading: true) }
    /// A document the editor produced, before it is written anywhere.
    static func validateForWrite(_ data: Data, _ format: String) throws { _ = try checked(data, format, reading: false) }
    /// The bytes to hand to the engine for a document read from a file: the input, or its slack-trimmed copy
    /// (FileStore.readable; see HwpxPackage.withoutDeflateSlack).
    static func readable(_ data: Data, _ format: String) throws -> Data { try checked(data, format, reading: true) }
    /// The bytes to store for a document the engine produced (FileStore.storable): an HWPX with rhwp's deflate slack is
    /// stored trimmed, so every reader accepts it.
    static func storable(_ data: Data, _ format: String) -> Data { HwpxPackage.storable(data, format) }

    /// The strict check (FileStore.checked). An HWPX it refuses only because of rhwp's deflate slack is checked, and
    /// returned, in its trimmed form; otherwise the first refusal stands.
    private static func checked(_ data: Data, _ format: String, reading: Bool) throws -> Data {
        do {
            try check(data, format, reading: reading)
            return data
        } catch {
            guard format == "hwpx", let trimmed = HwpxPackage.withoutDeflateSlack(data) else { throw error }
            try check(trimmed, format, reading: reading)
            return trimmed
        }
    }

    private static func check(_ data: Data, _ format: String, reading: Bool) throws {
        guard data.count >= 8, data.count <= Limits.maxBytes else { throw HostError("문서의 크기 또는 형식이 올바르지 않아요.") }
        switch format {
        case "pdf":
            guard reading else { throw HostError("PDF로는 저장할 수 없어요.") }
            guard isPdf(data) else { throw HostError("PDF 파일의 헤더를 확인하지 못했어요.") }
        case "hwp":
            if reading && isHwp3(data) { return }
            guard isHwp5(data) else {
                throw HostError(reading ? "HWP 3.0 또는 HWP 5 형식을 확인하지 못했어요." : "HWP 5 형식이 아니거나 암호화된 문서예요.")
            }
            guard data.count >= 512 else { throw HostError("잘린 HWP 파일이에요.") }
        case "hwpx":
            try checkHwpx(data)
        case "hml":
            try checkHml(data)
        default:
            throw HostError("지원하지 않는 문서 형식이에요.")
        }
    }

    /// HWPX is a ZIP package: walk its central directory and require the entries every HWPX has, with safe names; then read
    /// every entry (HwpxPackage.checkContents: sizes, CRC, expansion limits, XML parts without DTDs or entities).
    static func checkHwpx(_ data: Data) throws {
        let b = [UInt8](data)
        guard b.count >= 30, b[0] == 0x50, b[1] == 0x4b, b[2] == 0x03, b[3] == 0x04 else { throw HostError("HWPX 형식을 확인하지 못했어요.") }
        func u16(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
        func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }
        var eocd = -1
        var index = b.count - 22
        let lowest = max(0, b.count - 22 - 65535)
        while index >= lowest {
            if u32(index) == 0x06054b50 && index + 22 + u16(index + 20) == b.count { eocd = index; break }
            index -= 1
        }
        guard eocd >= 0 else { throw HostError("HWPX 압축 목록을 찾지 못했어요.") }
        let count = u16(eocd + 10), directorySize = u32(eocd + 12), directoryOffset = u32(eocd + 16)
        guard count > 0, count <= 2048, count != 0xffff, directoryOffset + directorySize <= eocd else {
            throw HostError("HWPX 압축 목록이 올바르지 않아요.")
        }
        var position = directoryOffset
        var names = Set<String>()
        var mimetype = false, header = false, section = false
        for _ in 0..<count {
            guard position + 46 <= eocd, u32(position) == 0x02014b50 else { throw HostError("HWPX 압축 목록이 올바르지 않아요.") }
            let method = u16(position + 10), compressed = u32(position + 20)
            let nameLength = u16(position + 28), extraLength = u16(position + 30), commentLength = u16(position + 32)
            let local = u32(position + 42)
            guard position + 46 + nameLength <= eocd,
                  let name = String(bytes: b[(position + 46)..<(position + 46 + nameLength)], encoding: .utf8) else {
                throw HostError("HWPX 압축 목록이 올바르지 않아요.")
            }
            let parts = name.split(separator: "/", omittingEmptySubsequences: false)
            if name.isEmpty || name.hasPrefix("/") || name.contains("\\") || parts.contains("..") || !names.insert(name).inserted {
                throw HostError("안전하지 않은 압축 경로예요.")
            }
            if name == "mimetype" {
                mimetype = true
                // A stored mimetype entry must say what it is; a deflated one is left to the engine.
                if method == 0 {
                    guard local + 30 <= b.count, u32(local) == 0x04034b50 else { throw HostError("HWPX 압축 목록이 올바르지 않아요.") }
                    let start = local + 30 + u16(local + 26) + u16(local + 28)
                    guard start + compressed <= b.count,
                          String(decoding: b[start..<(start + compressed)], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "application/hwp+zip" else {
                        throw HostError("HWPX 형식을 확인하지 못했어요.")
                    }
                }
            }
            if name == "Contents/header.xml" { header = true }
            if matches(name, "^Contents/section[0-9]+\\.xml$") { section = true }
            position += 46 + nameLength + extraLength + commentLength
        }
        guard mimetype, header, section else { throw HostError("HWPX 필수 항목이 없어요.") }
        try HwpxPackage.checkContents(b)
    }

    /// HML is HWPML XML: strict character decoding, no DTD or entities (ExportStore.xml), root element HWPML.
    static func checkHml(_ data: Data) throws {
        let b = [UInt8](data.prefix(4))
        guard b.count == 4 else { throw HostError("XML 문서가 너무 짧아요.") }
        if (b[0] == 0 && b[1] == 0) || (b[2] == 0 && b[3] == 0) { throw HostError("UTF-32 XML은 지원하지 않아요.") }
        let encoding: String.Encoding
        if (b[0] == 0xff && b[1] == 0xfe) || (b[0] == 0x3c && b[1] == 0) { encoding = .utf16LittleEndian }
        else if (b[0] == 0xfe && b[1] == 0xff) || (b[0] == 0 && b[1] == 0x3c) { encoding = .utf16BigEndian }
        else { encoding = .utf8 }
        guard var text = String(data: data, encoding: encoding) else { throw HostError("XML 문자 인코딩이 올바르지 않아요.") }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        if text.contains("<!DOCTYPE") || text.contains("<!ENTITY") { throw HostError("DTD와 외부 엔티티는 허용하지 않아요.") }
        let head = String(text.prefix(200))
        if let range = head.range(of: "encoding\\s*=\\s*['\"][^'\"]+['\"]", options: [.regularExpression, .caseInsensitive]) {
            let declared = head[range].split(whereSeparator: { $0 == "'" || $0 == "\"" }).dropFirst().first.map(String.init) ?? ""
            if !matches(declared.lowercased(), "^(utf-?8|utf-?16(le|be)?)$") { throw HostError("지원하지 않는 XML 문자 인코딩이에요.") }
        }
        // Skip the declaration, processing instructions, comments and white space to the root element.
        var rest = Substring(text)
        while true {
            rest = rest.drop(while: { $0.isWhitespace })
            if rest.hasPrefix("<?") {
                guard let end = rest.range(of: "?>") else { throw HostError("XML 문서를 안전하게 확인하지 못했어요.") }
                rest = rest[end.upperBound...]
            } else if rest.hasPrefix("<!--") {
                guard let end = rest.range(of: "-->") else { throw HostError("XML 문서를 안전하게 확인하지 못했어요.") }
                rest = rest[end.upperBound...]
            } else { break }
        }
        guard rest.hasPrefix("<") else { throw HostError("빈 XML 문서예요.") }
        let qualified = rest.dropFirst().prefix(while: { !$0.isWhitespace && $0 != "/" && $0 != ">" })
        let local = qualified.split(separator: ":").last.map(String.init) ?? ""
        guard local.caseInsensitiveCompare("HWPML") == .orderedSame else { throw HostError("문서의 XML 형식이 일치하지 않아요.") }
    }
}
