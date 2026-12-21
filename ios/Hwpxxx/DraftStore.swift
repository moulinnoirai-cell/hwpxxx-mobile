import Foundation

/// App-private recovery drafts: the last state of an edit that was not saved yet (DraftStore.java).
/// A draft is never the user's document and never replaces one; recovery always opens it as a separate copy that must be
/// saved under a new name. Bytes are written first and the metadata last, so a draft without metadata is ignored.
/// Lives in Application Support (not visible in the Files app, not backed up).
final class DraftStore {
    static let maxDrafts = 8
    static let maxTotal = 128 * 1024 * 1024
    static let maxAgeMillis = 30 * 24 * 60 * 60 * 1000

    private let directory: URL
    private let lock = NSLock()

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        self.directory = directory
    }

    static func key(for documentId: String) -> String { String(Hash.sha256Hex(Data(documentId.utf8)).prefix(32)) }
    static func validKey(_ key: String) -> Bool { matches(key, "^[0-9a-f]{32}$") }

    private func bytesURL(_ key: String) -> URL { directory.appendingPathComponent(key + ".draft") }
    private func metaURL(_ key: String) -> URL { directory.appendingPathComponent(key + ".meta") }

    /// Stores a draft atomically; older drafts are evicted so the count and total size stay bounded.
    func write(key: String, info: [String: String], data produced: Data) throws {
        lock.lock(); defer { lock.unlock() }
        guard Self.validKey(key) else { throw HostError("복구 항목을 찾을 수 없어요.") }
        guard let format = info["format"] else { throw HostError("형식을 알 수 없어요.") }
        // As DraftStore.java: an HWPX with rhwp's deflate slack is kept trimmed (DocumentFormat.storable).
        let data = DocumentFormat.storable(produced, format)
        try DocumentFormat.validateForWrite(data, format)
        if let free = FileIO.availableBytes(directory), free < Int64(data.count) + 4 * 1024 * 1024 {
            throw HostError("복구 자료를 저장할 공간이 부족해요.")
        }
        var meta = info
        meta["size"] = String(data.count)
        meta["sha"] = Hash.sha256Hex(data)
        meta["savedAt"] = String(nowMillis())
        let metadata = try JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys])
        let temporaryBytes = directory.appendingPathComponent(".draft-\(UUID().uuidString.lowercased()).tmp")
        let temporaryMeta = directory.appendingPathComponent(".draft-\(UUID().uuidString.lowercased()).tmp")
        defer {
            try? FileManager.default.removeItem(at: temporaryBytes)
            try? FileManager.default.removeItem(at: temporaryMeta)
        }
        try FileIO.writeNew(data, to: temporaryBytes)
        try FileIO.writeNew(metadata, to: temporaryMeta)
        guard FileIO.atomicReplace(temporaryBytes, bytesURL(key)), FileIO.atomicReplace(temporaryMeta, metaURL(key)) else {
            throw HostError("복구 자료를 저장하지 못했어요.")
        }
        trim(keeping: key)
    }

    /// Newest first; drop anything over the count or size budget except the draft just written.
    private func trim(keeping key: String) {
        var total = 0, count = 0
        for meta in listLocked() {
            count += 1
            total += Int(meta["size"] ?? "0") ?? 0
            if meta["key"] != key && (count > Self.maxDrafts || total > Self.maxTotal) { deleteLocked(meta["key"] ?? "") }
        }
    }

    /// Valid drafts, newest first. Expired, half-written or orphaned files are removed.
    func list() -> [[String: String]] {
        lock.lock(); defer { lock.unlock() }
        return listLocked()
    }

    private func listLocked() -> [[String: String]] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        let now = nowMillis()
        var out: [[String: String]] = []
        for name in names {
            let url = directory.appendingPathComponent(name)
            let age = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate.map { Date().timeIntervalSince($0) } ?? 0
            if name.hasPrefix(".draft-") {
                if age > 60 { try? FileManager.default.removeItem(at: url) }
                continue
            }
            let key = String(name.prefix(while: { $0 != "." }))
            guard Self.validKey(key) else { continue }
            if name.hasSuffix(".draft") {
                if age > 60 && !FileIO.exists(metaURL(key)) { try? FileManager.default.removeItem(at: url) }
                continue
            }
            guard name.hasSuffix(".meta") else { continue }
            guard let meta = load(key),
                  let size = Int(meta["size"] ?? ""), let savedAt = Int(meta["savedAt"] ?? ""),
                  let actual = (try? bytesURL(key).resourceValues(forKeys: [.fileSizeKey]))?.fileSize, actual == size,
                  now - savedAt <= Self.maxAgeMillis else {
                deleteLocked(key)
                continue
            }
            out.append(meta)
        }
        return out.sorted { (Int($0["savedAt"] ?? "0") ?? 0) > (Int($1["savedAt"] ?? "0") ?? 0) }
    }

    private func load(_ key: String) -> [String: String]? {
        guard let data = try? Data(contentsOf: metaURL(key)),
              var meta = (try? JSONSerialization.jsonObject(with: data)) as? [String: String] else { return nil }
        guard meta["format"] == "hwp" || meta["format"] == "hwpx" else { return nil }
        meta["key"] = key
        return meta
    }

    func info(_ key: String) throws -> [String: String] {
        lock.lock(); defer { lock.unlock() }
        return try infoLocked(key)
    }

    private func infoLocked(_ key: String) throws -> [String: String] {
        guard Self.validKey(key), let meta = load(key), FileIO.isFile(bytesURL(key)) else { throw HostError("복구 항목을 찾을 수 없어요.") }
        return meta
    }

    func read(_ key: String) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        let meta = try infoLocked(key)
        let data = try FileIO.read(bytesURL(key))
        guard Hash.sha256Hex(data) == meta["sha"] else { throw HostError("복구 자료가 손상되었어요.") }
        try DocumentFormat.validateForWrite(data, meta["format"] ?? "")
        return data
    }

    func delete(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        deleteLocked(key)
    }

    private func deleteLocked(_ key: String) {
        guard Self.validKey(key) else { return }
        try? FileManager.default.removeItem(at: bytesURL(key))
        try? FileManager.default.removeItem(at: metaURL(key))
    }
}
