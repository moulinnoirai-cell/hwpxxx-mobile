import Foundation

/// One recently opened document. The page only ever sees id, fileName, sourceFormat, openedAt and reopenable;
/// where the document lives (a path in the hwpxxx folder, or a bookmark of a file picked elsewhere) stays native.
struct RecentEntry: Codable {
    var id: String
    var fileName: String
    var sourceFormat: String
    var openedAt: Int
    var reopenable: Bool
    /// "path" (in the hwpxxx folder), "bookmark" (picked elsewhere) or "name" (cannot be reopened).
    var kind: String
    var path: String?
    var bookmark: Data?

    var pageRecord: [String: Any] {
        ["id": id, "fileName": fileName, "sourceFormat": sourceFormat, "openedAt": openedAt, "reopenable": reopenable]
    }
}

/// The 30 most recent documents (MainActivity recentList/recentAdd/recentOpen), kept in Application Support with the
/// system's file protection.
final class RecentStore {
    static let maxEntries = 30
    private let file: URL
    private let lock = NSLock()

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        file = directory.appendingPathComponent("recent.json")
    }

    static func validId(_ id: String) -> Bool { Hash.isSha256Hex(id) }

    private func load() -> [RecentEntry] {
        guard let data = try? Data(contentsOf: file), let entries = try? JSONDecoder().decode([RecentEntry].self, from: data) else { return [] }
        return entries.filter { Self.validId($0.id) }.sorted { $0.openedAt > $1.openedAt }
    }

    private func save(_ entries: [RecentEntry]) throws {
        let data = try JSONEncoder().encode(entries)
        do { try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
        catch { throw HostError("최근 문서 목록을 저장하지 못했어요.") }
    }

    func list() -> [RecentEntry] {
        lock.lock(); defer { lock.unlock() }
        return load()
    }

    func get(_ id: String) -> RecentEntry? {
        lock.lock(); defer { lock.unlock() }
        return load().first { $0.id == id }
    }

    /// Adds or refreshes an entry; the oldest beyond 30 are dropped.
    func put(_ entry: RecentEntry) throws {
        lock.lock(); defer { lock.unlock() }
        var entries = load().filter { $0.id != entry.id }
        entries.insert(entry, at: 0)
        try save(Array(entries.sorted { $0.openedAt > $1.openedAt }.prefix(Self.maxEntries)))
    }

    func remove(_ id: String) throws {
        lock.lock(); defer { lock.unlock() }
        try save(load().filter { $0.id != id })
    }

    func clear() throws {
        lock.lock(); defer { lock.unlock() }
        try save([])
    }
}

/// Bytes the page fetches once from /document/<token> (a document, a draft or a font): at most two at a time, each
/// released by the page or after two minutes (MainActivity blobs/putBlob/purgeBlobs).
final class BlobPool {
    private let lock = NSLock()
    private var items: [String: (data: Data, created: Date)] = [:]

    func put(_ data: Data) throws -> String {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        items = items.filter { now.timeIntervalSince($0.value.created) <= Limits.staleAfter }
        guard items.count < 2 else { throw HostError("다른 문서를 처리 중이에요. 잠시 뒤 다시 시도해 주세요.") }
        let token = UUID().uuidString.lowercased()
        items[token] = (data, now)
        return token
    }

    func get(_ token: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return items[token]?.data
    }

    func release(_ token: String) {
        lock.lock(); defer { lock.unlock() }
        items[token] = nil
    }
    /// Drops every buffer (the page that asked for them is gone).
    func clear() {
        lock.lock(); defer { lock.unlock() }
        items.removeAll()
    }
}
