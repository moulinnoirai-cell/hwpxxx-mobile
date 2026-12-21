import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// An error whose message is shown to the user as is (the same Korean messages the Android shell uses).
struct HostError: Error {
    let message: String
    init(_ message: String) { self.message = message }

    /// The text that goes back to the page for any error.
    static func text(of error: Error) -> String {
        if let host = error as? HostError { return host.message }
        return "작업을 완료하지 못했어요. (\(error.localizedDescription))"
    }
}

/// Limits shared with the Android shell (MainActivity, FileStore, HostState).
enum Limits {
    /// Largest document, draft, image or clipboard image (FileStore.MAX_BYTES).
    static let maxBytes = 32 * 1024 * 1024
    /// Largest bridge message (MainActivity.Bridge.postMessage).
    static let maxMessageLength = 400_000
    /// Largest base64 text of one upload chunk (MainActivity "saveChunk").
    static let maxChunkBase64 = 350_000
    /// Text plus HTML on the clipboard (HostState.MAX_CLIPBOARD_BYTES).
    static let maxClipboardBytes = 256 * 1024
    /// A read buffer, or an upload session, older than this is treated as abandoned.
    static let staleAfter: TimeInterval = 120
    /// Opaque handles one session may hand out (NativeHandleRegistry.MAX_HANDLES).
    static let maxHandles = 1024
}

enum Hash {
    static func sha256Hex(_ data: Data) -> String {
        #if canImport(CryptoKit)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #else
        fatalError("SHA-256 needs CryptoKit")
        #endif
    }

    /// Opaque, stable id of a recent-document source (HostState.recentId).
    static func recentId(_ sourceKey: String) -> String {
        sha256Hex(Data(("recent\u{0}" + sourceKey).utf8))
    }

    static func isSha256Hex(_ value: String) -> Bool { matches(value, "^[0-9a-f]{64}$") }
}

func matches(_ value: String, _ pattern: String) -> Bool {
    value.range(of: pattern, options: .regularExpression) != nil
}

/// Clips to at most `count` characters (the Android shell clips long metadata the same way).
func clip(_ value: String, _ count: Int) -> String {
    value.count > count ? String(value.prefix(count)) : value
}

func nowMillis() -> Int { Int((Date().timeIntervalSince1970 * 1000).rounded()) }

/// Small, careful file helpers: bounded reads, durable writes and atomic renames.
enum FileIO {
    /// Reads a regular file of 1...limit bytes.
    static func read(_ url: URL, limit: Int = Limits.maxBytes, tooLarge: String = "빈 파일이거나 32MB를 넘는 문서예요.") throws -> Data {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        if let values = values {
            guard values.isRegularFile == true else { throw HostError("파일을 읽지 못했어요.") }
            if let size = values.fileSize, size > limit { throw HostError(tooLarge) }
        }
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) } catch { throw HostError("파일을 읽지 못했어요.") }
        defer { try? handle.close() }
        let data = (try handle.read(upToCount: limit + 1)) ?? Data()
        guard !data.isEmpty, data.count <= limit else { throw HostError(tooLarge) }
        return data
    }

    /// Writes a new file (never replacing one) and flushes it to storage.
    static func writeNew(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.withoutOverwriting])
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.synchronize()
    }

    /// Atomically moves `source` over `destination` (rename(2) within one folder).
    static func atomicReplace(_ source: URL, _ destination: URL) -> Bool {
        source.withUnsafeFileSystemRepresentation { (from: UnsafePointer<CChar>?) -> Bool in
            destination.withUnsafeFileSystemRepresentation { (to: UnsafePointer<CChar>?) -> Bool in
                guard let from = from, let to = to else { return false }
                return rename(from, to) == 0
            }
        }
    }

    /// Reserves `url` as an empty file; false when the name is already taken.
    static func reserve(_ url: URL) throws -> Bool {
        let descriptor = url.withUnsafeFileSystemRepresentation { (path: UnsafePointer<CChar>?) -> Int32 in
            guard let path = path else { return -1 }
            return open(path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        }
        if descriptor >= 0 { _ = close(descriptor); return true }
        if errno == EEXIST { return false }
        throw HostError("파일을 만들지 못했어요. 남은 공간을 확인해 주세요.")
    }

    static func isFile(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && !directory.boolValue
    }

    static func isDirectory(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// Free space for the folder, or nil when the system does not say.
    static func availableBytes(_ folder: URL) -> Int64? {
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    /// The same path whether or not the system spelled it with its /private prefix.
    static func canonicalPath(_ url: URL) -> String {
        var path = url.standardizedFileURL.path
        if path.hasPrefix("/private/var/") || path.hasPrefix("/private/tmp/") { path.removeFirst("/private".count) }
        return path
    }
}
