import Compression
import Foundation

/// HWPX (ZIP) checks that need the entries' contents, and the trimming of rhwp's deflate slack. A port of FileStore.java:
/// strict (every entry inflated within limits, sizes and CRC-32 as the central directory says, mimetype, XML parts free of
/// DTDs and entities and within the parser limits) and withoutDeflateSlack/storable.
enum HwpxPackage {
    /// Most stray bytes one entry may carry after its deflate stream (rhwp leaves 8; FileStore.MAX_DEFLATE_SLACK).
    static let maxDeflateSlack = 16
    /// All entries inflated together (FileStore.MAX_EXPANDED).
    static let maxExpanded = 128 * 1024 * 1024
    /// One XML part inflated (FileStore: 8 MB for .xml and .hpf).
    static let maxXmlEntry = 8 * 1024 * 1024
    static let manifestName = "META-INF/manifest.xml"

    /// A read past the end or any other structural surprise; turned into a HostError (or "nothing to trim") by the callers.
    private struct Malformed: Error {}

    /// Little-endian reads that throw instead of trapping when they would run past the end.
    private struct Reader {
        let b: [UInt8]
        func u16(_ i: Int) throws -> Int {
            guard i >= 0, i + 2 <= b.count else { throw Malformed() }
            return Int(b[i]) | Int(b[i + 1]) << 8
        }
        func u32(_ i: Int) throws -> Int {
            let low = try u16(i)
            let high = try u16(i + 2)
            return low | high << 16
        }
        /// The bytes start..<start+count, or a throw when they are not all there.
        func slice(_ start: Int, _ count: Int) throws -> ArraySlice<UInt8> {
            guard start >= 0, count >= 0, start + count <= b.count else { throw Malformed() }
            return b[start..<(start + count)]
        }
    }

    // MARK: - Strict check of the contents (FileStore.strict)

    private struct Entry {
        let name: String
        let method: Int, crc: Int, size: Int, plain: Int
        /// Where the entry's compressed bytes start.
        let data: Int
    }

    /// Called by DocumentFormat.checkHwpx after its walk of the central directory. Every entry is read once through the
    /// central directory: inflated within limits, ending inside its compressed size (at most maxDeflateSlack bytes early),
    /// with the inflated size and CRC-32 the directory gives; the mimetype says application/hwp+zip; every XML part (but
    /// ciphertext of entries the manifest lists as encrypted) has no DTD or entity and stays within the parser limits.
    static func checkContents(_ b: [UInt8]) throws {
        let all = try entries(b)
        var encrypted = Set<String>()
        if let manifest = all.first(where: { $0.name == manifestName }) {
            let bytes = try contents(b, manifest, keep: true) ?? []
            encrypted = try secureXml(bytes, collectEncrypted: true)
        }
        var expanded = 0
        for entry in all {
            let xml = isXmlLike(entry.name) && entry.name != manifestName
            if entry.name == "mimetype" && entry.plain > 1024 { throw HostError("HWPX 필수 항목이 없어요.") }
            let bytes = try contents(b, entry, keep: xml || entry.name == "mimetype")
            expanded += entry.plain
            if expanded > maxExpanded { throw HostError("압축을 푼 문서 크기가 너무 커요.") }
            if entry.name == "mimetype",
               String(decoding: bytes ?? [], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) != "application/hwp+zip" {
                throw HostError("HWPX 필수 항목이 없어요.")
            }
            if xml, let bytes = bytes, !(encrypted.contains(entry.name) && !looksLikeXml(bytes)) {
                try secureXml(bytes, collectEncrypted: false)
            }
        }
    }

    private static func entries(_ b: [UInt8]) throws -> [Entry] {
        let broken = HostError("HWPX 압축 목록이 올바르지 않아요.")
        let r = Reader(b: b)
        do {
            guard let eocd = endOfDirectory(r) else { throw broken }
            let count = try r.u16(eocd + 10), directoryOffset = try r.u32(eocd + 16)
            guard directoryOffset <= eocd else { throw broken }
            var p = directoryOffset
            var out: [Entry] = []
            for _ in 0..<count {
                guard try r.u32(p) == 0x02014b50 else { throw broken }
                let flag = try r.u16(p + 8), method = try r.u16(p + 10)
                let crc = try r.u32(p + 16), size = try r.u32(p + 20), plain = try r.u32(p + 24)
                let nameLength = try r.u16(p + 28), extraLength = try r.u16(p + 30), commentLength = try r.u16(p + 32)
                let local = try r.u32(p + 42)
                // Encrypted entries and methods other than stored/deflated are refused, as by Android's ZipInputStream.
                guard flag & 1 == 0, method == 0 || method == 8 else { throw broken }
                let nameBytes = try r.slice(p + 46, nameLength)
                guard p + 46 + nameLength <= eocd, let name = String(bytes: nameBytes, encoding: .utf8) else { throw broken }
                // The local header must name the same entry (the streaming and central views agree).
                guard try r.u32(local) == 0x04034b50, try r.u16(local + 26) == nameLength,
                      try r.slice(local + 30, nameLength) == nameBytes else { throw broken }
                let data = try local + 30 + nameLength + r.u16(local + 28)
                guard data + size <= directoryOffset else { throw broken }
                out.append(Entry(name: name, method: method, crc: crc, size: size, plain: plain, data: data))
                p += 46 + nameLength + extraLength + commentLength
            }
            return out
        } catch is Malformed {
            throw broken
        }
    }

    /// The entry's inflated bytes when `keep`, otherwise nil; either way checked against the central directory.
    private static func contents(_ b: [UInt8], _ entry: Entry, keep: Bool) throws -> [UInt8]? {
        let broken = HostError("HWPX 압축 항목을 확인하지 못했어요.")
        let limit = isXmlLike(entry.name) ? maxXmlEntry : Limits.maxBytes
        guard entry.plain <= limit else { throw HostError("허용한 파일 크기를 넘었어요.") }
        let input = b[entry.data..<(entry.data + entry.size)]
        var out: [UInt8]? = keep ? [] : nil
        let crc: UInt32
        if entry.method == 0 {
            guard entry.size == entry.plain else { throw broken }
            crc = input.withUnsafeBufferPointer { ZipCRC32.update(0, $0) }
            out?.append(contentsOf: input)
        } else {
            // Android's streaming reader also refuses the few stray bytes rhwp leaves after a stream (and the read then
            // falls back to the trimmed copy). Here they are tolerated up to maxDeflateSlack instead: the engine reads such
            // files, and a valid document must never be refused because of how the Compression framework counts the
            // input it used. Saving still stores the trimmed form (storable).
            guard let result = inflate(input, plain: entry.plain, sink: { piece in if keep { out?.append(contentsOf: piece) } }),
                  result.used <= entry.size, entry.size - result.used <= maxDeflateSlack else { throw broken }
            crc = result.crc
        }
        guard Int(crc) == entry.crc else { throw broken }
        return out
    }

    static func isXmlLike(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasSuffix(".xml") || lower.hasSuffix(".hpf")
    }

    /// FileStore.looksLikeXml: a BOM or optional white space, then "<".
    static func looksLikeXml(_ b: [UInt8]) -> Bool {
        var i = 0
        if b.count >= 3 && b[0] == 0xef && b[1] == 0xbb && b[2] == 0xbf { i = 3 }
        else if b.count >= 2 && ((b[0] == 0xff && b[1] == 0xfe) || (b[0] == 0xfe && b[1] == 0xff)) { return true }
        if b.count >= 2 && ((b[0] == 0x3c && b[1] == 0) || (b[0] == 0 && b[1] == 0x3c)) { return true }
        while i < b.count && (b[i] == 0x20 || b[i] == 0x09 || b[i] == 0x0d || b[i] == 0x0a) { i += 1 }
        return i < b.count && b[i] == 0x3c
    }

    // MARK: - XML parts (FileStore.secureXml)

    /// Refuses DTDs and entities before parsing, decodes UTF-8/UTF-16 strictly, then parses the decoded text with depth and
    /// element limits. With `collectEncrypted` (the manifest), returns the entries it lists with encryption data.
    @discardableResult
    static func secureXml(_ b: [UInt8], collectEncrypted: Bool) throws -> Set<String> {
        do { return try parseXml(b, collectEncrypted: collectEncrypted) }
        catch { throw HostError("HWPX XML을 안전하게 읽을 수 없어요. 외부 참조 또는 문서 구조를 확인해 주세요.") }
    }

    private static func parseXml(_ b: [UInt8], collectEncrypted: Bool) throws -> Set<String> {
        var encoding = String.Encoding.utf8
        if b.count > 3 {
            if (b[0] == 0 && b[1] == 0) || (b[2] == 0 && b[3] == 0) { throw Malformed() }
            if (b[0] == 0xff && b[1] == 0xfe) || (b[0] == 0x3c && b[1] == 0) { encoding = .utf16LittleEndian }
            else if (b[0] == 0xfe && b[1] == 0xff) || (b[0] == 0 && b[1] == 0x3c) { encoding = .utf16BigEndian }
        }
        guard var text = String(bytes: b, encoding: encoding) else { throw Malformed() }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        if text.contains("<!DOCTYPE") || text.contains("<!ENTITY") { throw Malformed() }
        let head = text.startIndex..<(text.index(text.startIndex, offsetBy: 200, limitedBy: text.endIndex) ?? text.endIndex)
        if let range = text.range(of: "encoding\\s*=\\s*['\"][^'\"]+['\"]", options: [.regularExpression, .caseInsensitive], range: head) {
            let declared = text[range].split(whereSeparator: { $0 == "'" || $0 == "\"" }).dropFirst().first.map(String.init) ?? ""
            guard matches(declared.lowercased(), "^(utf-?8|utf-?16(le|be)?)$") else { throw Malformed() }
            // The parser reads the already decoded text as UTF-8 (so another declaration cannot reinterpret the bytes the
            // DTD check saw); the declaration has to say UTF-8 too.
            text.replaceSubrange(range, with: "encoding=\"UTF-8\"")
        }
        let limits = XmlLimits(collectEncrypted: collectEncrypted)
        let parser = XMLParser(data: Data(text.utf8))
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = limits
        guard parser.parse(), !limits.exceeded else { throw Malformed() }
        return limits.encrypted
    }

    // MARK: - Deflate slack (FileStore.withoutDeflateSlack / storable)

    /// The bytes to store for a document the engine produced: an HWPX with rhwp's deflate slack is stored trimmed, so every
    /// reader accepts it (FileStore.storable).
    static func storable(_ data: Data, _ format: String) -> Data {
        guard format == "hwpx" else { return data }
        return withoutDeflateSlack(data) ?? data
    }

    /// rhwp writes the pictures of an HWP 5 document into HWPX as a raw deflate stream followed by a few stray bytes that
    /// still count in the entry's compressed size (local and central headers agree; CRC and size are right). Returns a copy
    /// with only those bytes dropped and the sizes/offsets adjusted, or nil when there is nothing to trim or the archive is
    /// anything other than plain entries stored back to back in central-directory order (zip64, data descriptors,
    /// encryption, gaps, headers that disagree, a stream that does not end cleanly, CRC/size mismatch or more than
    /// maxDeflateSlack stray bytes).
    static func withoutDeflateSlack(_ data: Data) -> Data? {
        try? trimDeflateSlack([UInt8](data))
    }

    private static func trimDeflateSlack(_ b: [UInt8]) throws -> Data? {
        let r = Reader(b: b)
        guard let eocd = endOfDirectory(r) else { return nil }
        let count = try r.u16(eocd + 10), directorySize = try r.u32(eocd + 12), directoryOffset = try r.u32(eocd + 16)
        guard try r.u16(eocd + 4) == 0, try r.u16(eocd + 6) == 0, try r.u16(eocd + 8) == count,
              count != 0, count != 0xffff, directoryOffset + directorySize == eocd else { return nil }
        var locals: [Int] = [], centrals: [Int] = [], kept: [Int] = []
        var slack = false
        var next = 0, p = directoryOffset
        for _ in 0..<count {
            guard try r.u32(p) == 0x02014b50 else { return nil }
            let flag = try r.u16(p + 8), method = try r.u16(p + 10), nameLength = try r.u16(p + 28)
            let crc = try r.u32(p + 16), size = try r.u32(p + 20), plain = try r.u32(p + 24), offset = try r.u32(p + 42)
            // Encrypted entries and data descriptors are out of scope; zip64 markers fail the offset/size checks below.
            guard flag & 0x9 == 0, offset == next, size != 0xffff_ffff, plain != 0xffff_ffff else { return nil }
            let l = offset
            guard try r.u32(l) == 0x04034b50, try r.u16(l + 6) == flag, try r.u16(l + 8) == method, try r.u32(l + 14) == crc,
                  try r.u32(l + 18) == size, try r.u32(l + 22) == plain, try r.u16(l + 26) == nameLength,
                  try r.slice(l + 30, nameLength) == r.slice(p + 46, nameLength) else { return nil }
            let data = try l + 30 + nameLength + r.u16(l + 28)
            let end = data + size
            guard end <= directoryOffset else { return nil }
            var used = size
            if method == 8 {
                guard let whole = inflate(b[data..<end], plain: plain), whole.crc == crc else { return nil }
                used = whole.used
                let extra = size - used
                guard extra >= 0, extra <= maxDeflateSlack else { return nil }
                if extra > 0 {
                    // Only trim what provably is not part of the stream: the kept bytes alone must inflate to the same
                    // content and end exactly there.
                    guard let exact = inflate(b[data..<(data + used)], plain: plain), exact.used == used, exact.crc == crc else { return nil }
                    slack = true
                }
            } else if method != 0 {
                return nil
            }
            locals.append(l); centrals.append(p); kept.append(used); next = end
            let extraLength = try r.u16(p + 30), commentLength = try r.u16(p + 32)
            p += 46 + nameLength + extraLength + commentLength
        }
        guard slack, p == eocd, next == directoryOffset else { return nil }
        var out = Data(capacity: b.count)
        var moved: [Int] = []
        for i in 0..<count {
            let l = locals[i]
            let header = try 30 + r.u16(l + 26) + r.u16(l + 28)
            moved.append(out.count)
            var head = try Array(r.slice(l, header))
            put32(&head, 18, kept[i])
            out.append(contentsOf: head)
            try out.append(contentsOf: r.slice(l + header, kept[i]))
        }
        let directory = out.count
        for i in 0..<count {
            let c = centrals[i]
            let length = try 46 + r.u16(c + 28) + r.u16(c + 30) + r.u16(c + 32)
            var head = try Array(r.slice(c, length))
            put32(&head, 20, kept[i])
            put32(&head, 42, moved[i])
            out.append(contentsOf: head)
        }
        var tail = Array(b[eocd...])
        put32(&tail, 12, out.count - directory)
        put32(&tail, 16, directory)
        out.append(contentsOf: tail)
        return out
    }

    private static func put32(_ bytes: inout [UInt8], _ at: Int, _ value: Int) {
        for i in 0..<4 { bytes[at + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
    }

    /// The end-of-central-directory record: the last one whose comment ends exactly at the end of the file.
    private static func endOfDirectory(_ r: Reader) -> Int? {
        let total = r.b.count
        guard total >= 22 else { return nil }
        var i = total - 22
        let lowest = max(0, total - 22 - 65535)
        while i >= lowest {
            if (try? r.u32(i)) == 0x06054b50, let comment = try? r.u16(i + 20), i + 22 + comment == total { return i }
            i -= 1
        }
        return nil
    }

    // MARK: - Raw DEFLATE (Compression framework)

    /// Inflates the raw DEFLATE stream at the start of `input` (COMPRESSION_ZLIB is raw RFC 1951, no zlib header) and passes
    /// each piece of output to `sink`. Returns how many input bytes the stream used and the CRC-32 of the output, or nil when
    /// the stream is broken, does not end within the input, or does not inflate to exactly `plain` bytes.
    private static func inflate(_ input: ArraySlice<UInt8>, plain: Int,
                                sink: (UnsafeBufferPointer<UInt8>) -> Void = { _ in }) -> (used: Int, crc: UInt32)? {
        guard !input.isEmpty else { return nil }
        return input.withUnsafeBufferPointer { source -> (used: Int, crc: UInt32)? in
            guard let base = source.baseAddress else { return nil }
            let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
            defer { stream.deallocate() }
            guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return nil }
            defer { compression_stream_destroy(stream) }
            let capacity = 64 * 1024
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
            defer { buffer.deallocate() }
            stream.pointee.src_ptr = base
            stream.pointee.src_size = source.count
            var produced = 0
            var crc: UInt32 = 0
            while true {
                stream.pointee.dst_ptr = buffer
                stream.pointee.dst_size = capacity
                let pending = stream.pointee.src_size
                let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let count = capacity - stream.pointee.dst_size
                produced += count
                if produced > plain { return nil }
                if count > 0 {
                    let piece = UnsafeBufferPointer(start: buffer, count: count)
                    crc = ZipCRC32.update(crc, piece)
                    sink(piece)
                }
                if status == COMPRESSION_STATUS_END {
                    guard produced == plain else { return nil }
                    return (used: source.count - stream.pointee.src_size, crc: crc)
                }
                // An error, or no progress at all: the stream is broken or cut short.
                if status != COMPRESSION_STATUS_OK || (count == 0 && stream.pointee.src_size == pending) { return nil }
            }
        }
    }
}

/// CRC-32 (ISO-HDLC, as in ZIP).
enum ZipCRC32 {
    private static let table: [UInt32] = (0..<256).map { n -> UInt32 in
        var c = UInt32(n)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func update(_ crc: UInt32, _ bytes: UnsafeBufferPointer<UInt8>) -> UInt32 {
        var c = ~crc
        table.withUnsafeBufferPointer { t in
            for byte in bytes { c = t[Int((c ^ UInt32(byte)) & 0xff)] ^ (c >> 8) }
        }
        return ~c
    }
}

/// Counts elements while an HWPX XML part is parsed (FileStore.secureXml: depth 128, 200 000 elements) and, for the
/// manifest, collects the entries listed with encryption data.
private final class XmlLimits: NSObject, XMLParserDelegate {
    let collectEncrypted: Bool
    private(set) var encrypted = Set<String>()
    private(set) var exceeded = false
    private var depth = 0, elements = 0, entryDepth = -1
    private var entryPath: String?

    init(collectEncrypted: Bool) { self.collectEncrypted = collectEncrypted }

    private static func local(_ name: String) -> String {
        name.split(separator: ":").last.map(String.init) ?? name
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        depth += 1
        elements += 1
        if depth > 128 || elements > 200_000 {
            exceeded = true
            parser.abortParsing()
            return
        }
        guard collectEncrypted else { return }
        let name = Self.local(elementName)
        if name == "file-entry" {
            entryDepth = depth
            entryPath = nil
            for (key, value) in attributeDict where Self.local(key) == "full-path" { entryPath = value }
        } else if name == "encryption-data", entryDepth > 0, let path = entryPath {
            encrypted.insert(path)
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if depth == entryDepth { entryDepth = -1; entryPath = nil }
        depth -= 1
    }
}
