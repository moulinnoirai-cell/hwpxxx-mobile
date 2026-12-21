import Foundation

/// A place inside the app's own "hwpxxx" folder (the app's Documents folder, which the Files app shows as
/// "On My iPhone/iPad > hwpxxx"). The page only ever sees the stable virtual path, never the container path, which
/// changes when the app is updated.
struct Location {
    let url: URL
    /// "/hwpxxx" for the folder itself, "/hwpxxx/보고서/a.hwp" below it.
    let path: String

    var name: String { url.lastPathComponent }
    var parentPath: String {
        guard let slash = path.lastIndex(of: "/"), slash != path.startIndex else { return path }
        let parent = String(path[..<slash])
        return parent.isEmpty ? DocumentStore.virtualRoot : parent
    }
    func child(_ name: String) -> Location {
        Location(url: url.appendingPathComponent(name), path: path + "/" + name)
    }
}

/// The user's documents: listing, scanning, bounded reads, atomic writes and backups, all confined to one folder.
/// Mirrors FileStore/ExportStore of the Android shell. Calls that change files run on the bridge's serial I/O queue.
final class DocumentStore {
    static let virtualRoot = "/hwpxxx"
    static let volumeName = "이 기기 · hwpxxx 폴더"
    /// Folder names and file kinds the save dialog lists (MainActivity "listDirs").
    private static let listedFiles = "^(hwp|hwpx|hml|pdf|html|htm|doc|mhtml|mht|txt|svg|png|jpg|jpeg)$"
    static let scanLimit = 10_000

    let root: URL
    private let lock = NSLock()
    private var known: [String: Location] = [:]

    init(root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.root = root.standardizedFileURL
    }

    var rootLocation: Location { Location(url: root, path: Self.virtualRoot) }

    /// Turns a virtual path from the page into a location, refusing anything outside the folder, hidden names, the system
    /// Inbox and symbolic links (FileStore.resolve).
    func resolve(_ virtual: String) throws -> Location {
        let rootPath = Self.virtualRoot
        guard virtual == rootPath || virtual.hasPrefix(rootPath + "/") else { throw HostError("hwpxxx 폴더 안의 위치를 선택해 주세요.") }
        let rest = virtual.dropFirst(rootPath.count)
        let parts: [String] = rest.isEmpty ? [] : rest.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var location = rootLocation
        for (index, part) in parts.enumerated() {
            try DocumentFormat.validateName(part)
            if part.hasPrefix(".") { throw HostError("숨김 항목은 사용할 수 없어요.") }
            if index == 0 && part == "Inbox" { throw HostError("이 폴더는 사용할 수 없어요. 다른 폴더를 선택해 주세요.") }
            location = location.child(part)
            if let values = try? location.url.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink == true {
                throw HostError("바로가기 경로는 사용할 수 없어요.")
            }
        }
        return location
    }

    /// The location of a file URL that lies inside the folder (for example a file picked in the Files app from
    /// "On My iPhone > hwpxxx"), or nil.
    func location(of url: URL) -> Location? {
        let path = FileIO.canonicalPath(url), base = FileIO.canonicalPath(root)
        guard path.hasPrefix(base + "/") else { return nil }
        return try? resolve(Self.virtualRoot + "/" + String(path.dropFirst(base.count + 1)))
    }

    /// The document behind an id this store handed out in a record (scan, save, recent).
    func known(_ id: String) -> Location? {
        lock.lock(); defer { lock.unlock() }
        return known[id]
    }

    /// The page-facing description of a stored file (MainActivity.record).
    func record(_ location: Location) throws -> [String: Any] {
        let values = try location.url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let id = Hash.sha256Hex(Data(location.path.utf8))
        lock.lock(); known[id] = location; lock.unlock()
        let modified = values.contentModificationDate.map { Int(($0.timeIntervalSince1970 * 1000).rounded()) } ?? 0
        return ["id": id, "name": location.name, "path": location.path, "folder": location.parentPath,
                "size": values.fileSize ?? 0, "modified": modified, "format": DocumentFormat.ofName(location.name)]
    }

    func read(_ location: Location) throws -> Data {
        guard FileIO.isFile(location.url) else { throw HostError("문서를 찾을 수 없어요. 옮기거나 지웠는지 확인해 주세요.") }
        return try FileIO.read(location.url)
    }

    private func entries(of folder: Location) -> [(Location, URLResourceValues)]? {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: folder.url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return nil }
        var out: [(Location, URLResourceValues)] = []
        for url in urls {
            let name = url.lastPathComponent
            if name.hasPrefix(".") || (folder.path == Self.virtualRoot && name == "Inbox") { continue }
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isSymbolicLink != true else { continue }
            out.append((folder.child(name), values))
        }
        return out
    }

    /// Folders and existing file names of one folder, for the save dialog (MainActivity "listDirs").
    func listDirs(_ virtual: String) throws -> [String: Any] {
        let folder = try resolve(virtual)
        guard FileIO.isDirectory(folder.url) else { throw HostError("폴더를 열 수 없어요. 접근 권한을 확인해 주세요.") }
        guard let items = entries(of: folder) else { throw HostError("폴더 목록을 읽지 못했어요.") }
        var folders: [[String: Any]] = [], files: [String] = []
        var truncated = false
        for (location, values) in items {
            if values.isDirectory == true {
                if folders.count >= 3000 { throw HostError("하위 폴더가 너무 많아요. 다른 위치를 선택해 주세요.") }
                let count = (try? FileManager.default.contentsOfDirectory(atPath: location.url.path).count).map { $0 as Any } ?? NSNull()
                let modified = values.contentModificationDate.map { Int(($0.timeIntervalSince1970 * 1000).rounded()) } ?? 0
                folders.append(["path": location.path, "name": location.name, "modified": modified, "count": count])
            } else if values.isRegularFile == true, matches(DocumentFormat.fileExtension(location.name), Self.listedFiles) {
                if files.count < 2000 { files.append(location.name) } else { truncated = true }
            }
        }
        return ["path": folder.path, "writable": FileManager.default.isWritableFile(atPath: folder.url.path),
                "folders": folders, "files": files, "filesTruncated": truncated]
    }

    func createFolder(parent: String, name: String) throws -> [String: Any] {
        try DocumentFormat.validateName(name)
        let folder = try resolve(parent)
        let created = try resolve(folder.path + "/" + name)
        guard FileIO.isDirectory(folder.url) else { throw HostError("폴더를 찾을 수 없어요.") }
        guard !FileIO.exists(created.url) else { throw HostError("같은 이름의 항목이 있어요.") }
        do { try FileManager.default.createDirectory(at: created.url, withIntermediateDirectories: false) }
        catch { throw HostError("폴더를 만들 수 없어요. 남은 공간을 확인해 주세요.") }
        return ["path": created.path]
    }

    /// Every document in the folder and its subfolders, breadth first and bounded (MainActivity.scan).
    func scan(shouldStop: () -> Bool, batch: ([[String: Any]]) -> Void, progress: (Int, Int) -> Void) -> [String: Any] {
        var queue: [(Location, Int)] = [(rootLocation, 0)]
        var next = 0, visited = 0, found = 0, skipped = 0
        var limited = false
        var pending: [[String: Any]] = []
        scanning: while next < queue.count && !shouldStop() {
            let (folder, depth) = queue[next]
            next += 1; visited += 1
            if visited > 50_000 { limited = true; break }
            guard let items = entries(of: folder) else { skipped += 1; continue }
            for (location, values) in items {
                if shouldStop() { break scanning }
                if values.isDirectory == true {
                    if depth + 1 < 64 { queue.append((location, depth + 1)) }
                    continue
                }
                guard values.isRegularFile == true, !DocumentFormat.ofName(location.name).isEmpty else { continue }
                if found >= Self.scanLimit { limited = true; break scanning }
                guard let entry = try? record(location) else { skipped += 1; continue }
                found += 1
                pending.append(entry)
                if pending.count >= 24 { batch(pending); pending = [] }
            }
            if visited % 25 == 0 { progress(visited, found) }
        }
        if !pending.isEmpty { batch(pending) }
        return ["cancelled": shouldStop(), "limited": limited, "skipped": skipped, "count": found]
    }

    /// Writes a document atomically (FileStore.write): a flushed, verified temporary file in the same folder, then either a
    /// new name reserved exclusively (never replacing anything) or, for `replace`, an atomic rename over the original after
    /// checking the original still holds exactly the bytes the editor opened (`expectedSha`).
    func write(_ data: Data, to target: Location, expectedSha: String?, replace: Bool) throws -> Location {
        try DocumentFormat.validateName(target.name)
        let format = DocumentFormat.ofName(target.name)
        try DocumentFormat.validateForWrite(data, format)
        let folder = target.url.deletingLastPathComponent()
        guard FileIO.isDirectory(folder), FileManager.default.isWritableFile(atPath: folder.path) else { throw HostError("저장할 폴더에 쓸 수 없어요.") }
        if let free = FileIO.availableBytes(folder), free < Int64(data.count) + 1024 * 1024 { throw HostError("저장공간이 부족해요.") }
        if replace && FileIO.isFile(target.url) && !FileManager.default.isWritableFile(atPath: target.url.path) {
            throw HostError("읽기 전용 문서예요. 원본은 그대로 두고 다른 이름으로 저장해 주세요.")
        }
        Self.removeStaleTemps(in: folder)
        let temporary = folder.appendingPathComponent(".hwp-offline-\(UUID().uuidString.lowercased()).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileIO.writeNew(data, to: temporary)
        let digest = Hash.sha256Hex(data)
        let written = try FileIO.read(temporary)
        guard Hash.sha256Hex(written) == digest else { throw HostError("저장 결과가 일치하지 않아요.") }
        if replace {
            guard FileIO.isFile(target.url), let expectedSha = expectedSha else { throw HostError("다른 앱에서 문서가 바뀌었어요. 다른 이름으로 저장해 주세요.") }
            let original = try read(target)
            guard Hash.sha256Hex(original) == expectedSha else { throw HostError("다른 앱에서 문서가 바뀌었어요. 다른 이름으로 저장해 주세요.") }
            if DocumentFormat.isHwp3(original) || DocumentFormat.isPdf(original) { throw HostError("읽기 전용 원본이에요. 다른 이름으로 저장해 주세요.") }
            // No delete-before-write: the original stays untouched unless the rename succeeds.
            guard FileIO.atomicReplace(temporary, target.url) else { throw HostError("원본을 안전하게 바꾸지 못했어요. 원본은 변경하지 않았어요.") }
        } else {
            guard try FileIO.reserve(target.url) else { throw HostError("같은 이름의 파일이 있어요. 이름이나 폴더를 바꿔 주세요.") }
            guard FileIO.atomicReplace(temporary, target.url) else {
                try? FileManager.default.removeItem(at: target.url)
                throw HostError("문서를 저장하지 못했어요.")
            }
            guard (try? Hash.sha256Hex(FileIO.read(target.url))) == digest else {
                try? FileManager.default.removeItem(at: target.url)
                throw HostError("저장 결과가 일치하지 않아요.")
            }
        }
        return target
    }

    /// Before an in-place save, a hash-checked copy of the original next to it: "이름_백업_20261221-093000.hwp" (ExportStore.backup).
    func backup(of target: Location, expectedSha: String, stamp: String) throws -> Location {
        let format = DocumentFormat.ofName(target.name)
        guard DocumentFormat.documents.contains(format) else { throw HostError("백업할 문서 형식을 알 수 없어요.") }
        let bytes = try read(target)
        guard Hash.sha256Hex(bytes) == expectedSha else { throw HostError("다른 앱에서 문서가 바뀌었어요. 다른 이름으로 저장해 주세요.") }
        try DocumentFormat.validateForWrite(bytes, format)
        var base = String(target.name.dropLast(format.count + 1))
        let suffix = "_백업_" + stamp
        while !base.isEmpty && (base + suffix + "-99." + format).utf8.count > 240 { base.removeLast() }
        let folder = try resolve(target.parentPath)
        var destination = folder.child(base + suffix + "." + format)
        var index = 2
        while FileIO.exists(destination.url) {
            if index > 99 { throw HostError("백업 파일 이름을 정하지 못했어요.") }
            destination = folder.child(base + suffix + "-\(index)." + format)
            index += 1
        }
        return try write(bytes, to: destination, expectedSha: nil, replace: false)
    }

    /// A process stopped mid-save can leave its temporary file behind; remove only ours, once clearly abandoned.
    static func removeStaleTemps(in folder: URL) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names where name.hasPrefix(".hwp-offline-") && name.hasSuffix(".tmp") {
            let url = folder.appendingPathComponent(name)
            if let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               Date().timeIntervalSince(modified) > 6 * 60 * 60 {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    static func backupStamp(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }
}
