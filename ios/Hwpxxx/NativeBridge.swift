import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers
import WebKit

/// The native side of the `OfflineNative` protocol that studio-host.js speaks (see MainActivity.Bridge on Android).
/// The page posts {id, op, args}; every request gets exactly one window.NativeReply(id, {ok, data|error}); events go
/// out as window.NativeEvent(name, data). Argument and result shapes are the Android shell's.
///
/// Threading: file work runs on one serial queue (`io`), which also owns all mutable bridge state; the document scan has
/// its own queue; pickers, the clipboard and WebKit calls run on the main thread.
///
/// Page generations: every request is answered only to the page that sent it. When the page starts over (the editor is
/// loaded again after its web content process ended, or any other main-frame navigation), `pageWillChange()` bumps the
/// generation; replies and scan events of the older page are then dropped instead of reaching the new page under a
/// request id it reuses, and the old page's save and draft sessions, read buffers, scan and picker are cleared.
final class NativeBridge {
    static let handlerName = "offlineNative"
    static let unsupportedMessage = "아직 iPhone·iPad에서는 지원하지 않는 기능이에요."

    /// Operations studio-host.js (or android-fonts.mjs) can send that the first iOS version deliberately does not offer.
    /// They are answered with `unsupportedMessage`, like any unknown operation. tests/ios-bridge.test.mjs checks that every
    /// operation the web layer sends is either handled below or listed here.
    static let unsupportedOperations: Set<String> = [
        // Linked folders (Android: Termux folders through the storage access framework)
        "connectFolder", "disconnectFolder",
        // Export to HTML/text/image and PDF; system printing
        "beginExport", "finishExport", "beginPdf", "beginPdfPage", "finishPdfPage", "finishPdf", "abortPdf",
        "startPrint", "printPageBegin", "printPageChunk", "printPageEnd", "printPageFail",
        // Imported fonts (the empty catalog from fontList keeps the bundled and system fonts working)
        "fontImport", "fontImportFolder", "fontRead", "fontDelete",
        // Copying pictures to the system clipboard
        "beginClipboardImage", "finishClipboardImage",
        // Document history snapshots (Studio keeps working without them; the history dialog reports the error)
        "historyList", "beginHistory", "finishHistory", "readHistory", "deleteHistory", "clearHistory",
        // Split view (workspaceEnabled() is false, so studio-host.js does not send these)
        "matchRecentSource",
    ]

    weak var webView: WKWebView?
    weak var presenter: UIViewController?

    private let blobs: BlobPool
    private let io = DispatchQueue(label: "kr.offline.hwp.io", qos: .userInitiated)
    private let scanQueue = DispatchQueue(label: "kr.offline.hwp.scan", qos: .utility)
    private let documents: DocumentStore?
    private let drafts: DraftStore?
    private let recents: RecentStore?
    private let scans = ScanControl()
    private lazy var engineLabel: String = NativeBridge.readEngineLabel()

    /// The page generation (see the type's comment). Changed on the main thread, read from any queue.
    private let generationLock = NSLock()
    private var generationValue = 0
    private var currentGeneration: Int {
        generationLock.lock(); defer { generationLock.unlock() }
        return generationValue
    }

    // State owned by `io`.
    private var newDocuments: [String: String] = [:]
    private var selected: [String: SelectedFile] = [:]
    private var selectedIds: [String: String] = [:]
    private var upload: Upload?
    private var draft: Upload?
    private var pendingOpen: URL?
    private var skippedOpen = 0

    // State owned by the main thread.
    private var picker: PickerRequest?

    /// The one open system picker and the request it answers.
    private final class PickerRequest {
        let id: Int64, generation: Int, kind: String, formats: [String]?
        weak var controller: UIViewController?
        var delegate: DocumentPickerDelegate?
        init(id: Int64, generation: Int, kind: String, formats: [String]?) {
            self.id = id; self.generation = generation; self.kind = kind; self.formats = formats
        }
    }

    private final class SelectedFile {
        let url: URL, name: String, format: String, mime: String?, size: Int
        let bookmark: Data?
        init(url: URL, name: String, format: String, mime: String?, size: Int, bookmark: Data?) {
            self.url = url; self.name = name; self.format = format; self.mime = mime; self.size = size; self.bookmark = bookmark
        }
        var uriKey: String { Hash.recentId(NativeBridge.uriSource(url)) }
    }

    /// The source key of a file outside the hwpxxx folder for recent documents: one spelling of its URL whatever path
    /// (with or without /private, through a symbolic link) it arrived under.
    static func uriSource(_ url: URL) -> String {
        "uri:" + url.standardizedFileURL.resolvingSymlinksInPath().absoluteString
    }

    private final class Upload {
        let kind: String, token: String, sourceId: String, length: Int
        let started = Date()
        var target: Location?
        var sha = ""
        var replace = false, backup = false, overwrite = false, studio = false
        var info: [String: String] = [:]
        var seq = 0
        var data = Data()
        init(kind: String, sourceId: String, length: Int) {
            self.kind = kind; self.sourceId = sourceId; self.length = length
            self.token = UUID().uuidString.lowercased()
        }
    }

    init(blobs: BlobPool) {
        self.blobs = blobs
        let fileManager = FileManager.default
        documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first.flatMap { try? DocumentStore(root: $0) }
        let support = try? fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("hwpxxx", isDirectory: true)
        drafts = support.flatMap { try? DraftStore(directory: $0.appendingPathComponent("drafts", isDirectory: true)) }
        recents = support.flatMap { try? RecentStore(directory: $0.appendingPathComponent("state", isDirectory: true)) }
        received = fileManager.temporaryDirectory.appendingPathComponent("received", isDirectory: true)
        // Copies of handed-over files from an earlier run: no page knows them any more.
        try? fileManager.removeItem(at: received)
    }

    /// App-private folder for files the system copied into Documents/Inbox ("Open in" without open-in-place). They are
    /// moved here, out of the hwpxxx folder the Files app shows, and removed at the next launch.
    private let received: URL

    // MARK: - Page lifecycle (main thread)

    /// The page is starting over (see the type's comment). Called on the main thread before the new page can send anything.
    func pageWillChange() {
        generationLock.lock()
        generationValue += 1
        generationLock.unlock()
        scans.cancel()
        if let request = picker {
            picker = nil
            request.controller?.dismiss(animated: true)
        }
        // Queued work of the old page runs first, then its sessions and read buffers go.
        io.async {
            self.upload = nil
            self.draft = nil
            self.newDocuments.removeAll()
            self.blobs.clear()
        }
    }

    // MARK: - Messages from the page

    /// One message from the page (main thread), through ScriptMessageReceiver.
    func receive(_ message: WKScriptMessage) {
        let origin = message.frameInfo.securityOrigin
        guard message.frameInfo.isMainFrame, origin.protocol == AppSchemeHandler.scheme, origin.host == AppSchemeHandler.host,
              let text = message.body as? String else { return }
        if text.utf16.count > Limits.maxMessageLength {
            if let id = Self.oversizeId(text) { reply(id, error: "요청이 너무 커요.", generation: currentGeneration) }
            return
        }
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let id = (object["id"] as? NSNumber)?.int64Value, let op = object["op"] as? String else { return }
        handle(id, op, object["args"] as? [String: Any] ?? [:])
    }

    static func oversizeId(_ text: String) -> Int64? {
        let head = String(text.prefix(64))
        guard let range = head.range(of: "^\\{\"id\":[0-9]+", options: .regularExpression) else { return nil }
        return Int64(head[range].dropFirst("{\"id\":".count))
    }

    private func handle(_ id: Int64, _ op: String, _ args: [String: Any]) {
        // The page this request came from: its answer is dropped if another page has been loaded meanwhile.
        let generation = currentGeneration
        switch op {
        case "pickFile":
            DispatchQueue.main.async { self.pickFile(id, generation, args) }
        case "scan":
            startScan(id, generation)
        case "cancelScan":
            scans.cancel()
            reply(id, data: true, generation: generation)
        case "takeOpenRequests":
            io.async { self.takeOpenRequests(id, generation) }
        case "clipboardRead", "clipboardWrite":
            DispatchQueue.main.async { self.respond(id, generation) { try self.clipboard(op, args) } }
        case "permission", "exit":
            // Files are reached through the hwpxxx folder and the system picker: no permission screen to open.
            // Leaving the app is the system's gesture on iOS: nothing to close.
            reply(id, data: true, generation: generation)
        default:
            if Self.unsupportedOperations.contains(op) || op.hasPrefix("workspace") {
                reply(id, error: Self.unsupportedMessage, generation: generation)
                return
            }
            io.async { self.respond(id, generation) { try self.operation(op, args) } }
        }
    }

    /// File and state operations, always on `io`.
    private func operation(_ op: String, _ a: [String: Any]) throws -> Any {
        switch op {
        case "status": return status()
        case "newDocument":
            let format = a["format"] as? String ?? "hwp"
            guard DocumentFormat.documents.contains(format) else { throw HostError("지원하지 않는 문서 형식이에요.") }
            guard newDocuments.count + selected.count < Limits.maxHandles else { throw Self.handleLimit }
            let id = "new:" + UUID().uuidString.lowercased()
            newDocuments[id] = format
            return ["id": id]
        case "fontList":
            // No imported fonts on iOS yet: the same shape as an empty Android font store (FontStore.snapshot).
            return ["revision": Hash.sha256Hex(Data("android-fonts-v2\n".utf8)), "faces": [Any]()] as [String: Any]
        case "listDirs":
            let path = try string(a, "path")
            return try store().listDirs(path)
        case "mkdir":
            let parent = try string(a, "parent"), name = try string(a, "name")
            return try store().createFolder(parent: parent, name: name)
        case "read":
            let id = try string(a, "id")
            return try read(id)
        case "release":
            let token = try string(a, "token")
            blobs.release(token)
            return true
        case "beginSave": return try beginSave(a)
        case "saveChunk": return try saveChunk(a)
        case "finishSave": return try finishSave(a)
        case "abortSave", "abortDraft":
            abortUpload(a["token"] as? String)
            return true
        case "beginDraft": return try beginDraft(a)
        case "finishDraft": return try finishDraft(a)
        case "listDrafts": return (drafts?.list() ?? []).map(Self.draftRecord)
        case "readDraft": return try readDraft(a)
        case "discardDraft":
            if let drafts = drafts {
                let key = try draftKey(a)
                if DraftStore.validKey(key) { drafts.delete(key) }
            }
            return true
        case "recentList": return try recentStore().list().map { $0.pageRecord }
        case "recentAdd": return try recentAdd(a)
        case "recentOpen":
            let id = try string(a, "id")
            return try recentOpen(id)
        case "recentRemove":
            let id = try string(a, "id")
            guard RecentStore.validId(id) else { throw HostError("최근 문서 ID가 올바르지 않아요.") }
            try recentStore().remove(id)
            return true
        case "recentClear":
            try recentStore().clear()
            return true
        default:
            throw HostError(Self.unsupportedMessage)
        }
    }

    // MARK: - Replies and events

    private func respond(_ id: Int64, _ generation: Int, _ work: () throws -> Any?) {
        do { reply(id, data: try work(), generation: generation) } catch { reply(id, error: HostError.text(of: error), generation: generation) }
    }

    private func reply(_ id: Int64, data: Any?, generation: Int) {
        if !send("NativeReply", [NSNumber(value: id), ["ok": true, "data": data ?? NSNull()] as [String: Any]], generation: generation) {
            reply(id, error: "작업 결과를 전달하지 못했어요.", generation: generation)
        }
    }

    private func reply(_ id: Int64, error: String, generation: Int) {
        _ = send("NativeReply", [NSNumber(value: id), ["ok": false, "error": error] as [String: Any]], generation: generation)
    }

    /// Pushes an event to the current page (pause, resume, openRequest, hostError).
    func event(_ name: String, _ data: Any) {
        _ = send("NativeEvent", [name, data], generation: nil)
    }

    /// An event that belongs to one page's request (scanBatch, scanProgress).
    private func event(_ name: String, _ data: Any, generation: Int) {
        _ = send("NativeEvent", [name, data], generation: generation)
    }

    /// Calls window.<function>(...arguments). The arguments travel as JSON produced by JSONSerialization, never as text
    /// pasted into the script, so a file name or an error message cannot change the script. With a generation, the call is
    /// dropped when the page has changed since (checked on the main thread, where the generation changes).
    private func send(_ function: String, _ arguments: [Any], generation: Int?) -> Bool {
        guard let json = Self.scriptJSON(arguments) else { return false }
        let script = "window.\(function)&&window.\(function).apply(null,\(json))"
        DispatchQueue.main.async {
            if let generation = generation, generation != self.currentGeneration { return }
            self.webView?.evaluateJavaScript(script, completionHandler: nil)
        }
        return true
    }

    static func scriptJSON(_ value: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value),
              let text = String(data: data, encoding: .utf8) else { return nil }
        // U+2028/2029 are valid in JSON strings; escape them anyway for older script parsers.
        return text.replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    // MARK: - Helpers

    private static let handleLimit = HostError("이 세션의 파일 연결 한도(1024개)에 도달했어요. 편집한 문서를 저장한 뒤 앱을 다시 열어 주세요.")

    private func store() throws -> DocumentStore {
        guard let documents = documents else { throw HostError("hwpxxx 폴더를 사용할 수 없어요. 앱을 다시 열어 주세요.") }
        return documents
    }

    private func recentStore() throws -> RecentStore {
        guard let recents = recents else { throw HostError("최근 문서 목록을 사용할 수 없어요.") }
        return recents
    }

    private func string(_ a: [String: Any], _ key: String) throws -> String {
        guard let value = a[key] as? String else { throw HostError("요청 정보가 올바르지 않아요.") }
        return value
    }

    private func integer(_ a: [String: Any], _ key: String) throws -> Int {
        guard let value = a[key] as? NSNumber else { throw HostError("요청 정보가 올바르지 않아요.") }
        return value.intValue
    }

    private func flag(_ a: [String: Any], _ key: String) -> Bool { (a[key] as? NSNumber)?.boolValue ?? false }

    private func status() -> [String: Any] {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let volumes: [[String: Any]] = documents == nil ? [] : [["path": DocumentStore.virtualRoot, "name": DocumentStore.volumeName]]
        return ["permission": true, "connectedFolders": [Any](), "volumes": volumes, "version": version, "engine": engineLabel]
    }

    private static func readEngineLabel() -> String {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("Web/engine/build-info.json"),
              let data = try? Data(contentsOf: url),
              let info = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let version = info["version"] as? String else { return "rhwp" }
        return "rhwp " + version
    }

    // MARK: - Reading

    private func read(_ id: String) throws -> [String: Any] {
        let data: Data, format: String
        var meta: [String: Any]
        if let file = selected[id] {
            data = try readPicked(file.url)
            meta = selectedRecord(id, file)
            format = file.format
        } else if let location = documents?.known(id) {
            data = try store().read(location)
            meta = try store().record(location)
            format = DocumentFormat.ofName(location.name)
        } else {
            throw HostError("문서 목록을 새로고침한 뒤 다시 선택해 주세요.")
        }
        var parsed = data
        if format == "image" {
            try Self.validateImage(data)
        } else {
            parsed = try DocumentFormat.readable(data, format)
            if format == "pdf" || (format == "hwp" && DocumentFormat.isHwp3(data)) { meta["readOnly"] = true }
        }
        // The engine gets the checked bytes (an rhwp HWPX may come back trimmed of its deflate slack); sha stays the file's
        // own, the save baseline (MainActivity "read").
        let token = try blobs.put(parsed)
        return ["url": "/document/" + token, "token": token, "sha": Hash.sha256Hex(data), "meta": meta]
    }

    /// Reads a file outside the hwpxxx folder (picked, or handed over by another app) with its security scope and file
    /// coordination, so an iCloud Drive file is downloaded first.
    private func readPicked(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var result: Result<Data, Error> = .failure(HostError("파일을 읽지 못했어요."))
        var coordination: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [.withoutChanges], error: &coordination) { readable in
            result = Result { try FileIO.read(readable) }
        }
        if coordination != nil { throw HostError("파일을 읽지 못했어요. 파일 앱에서 내려받았는지 확인해 주세요.") }
        return try result.get()
    }

    private func selectedRecord(_ id: String, _ file: SelectedFile) -> [String: Any] {
        ["id": id, "name": file.name, "folder": "선택한 파일", "size": file.size, "modified": 0, "format": file.format,
         "mime": file.mime ?? "", "external": true, "uriKey": file.uriKey]
    }

    /// Checks a file the user picked or another app handed over and returns its page record (MainActivity.registerSelection).
    /// A document that is really a file of the hwpxxx folder opens as that file, so Save writes it in place.
    private func registerSelection(_ url: URL, kind: String, formats: [String]?) throws -> [String: Any] {
        guard url.isFileURL else { throw HostError("이 방식으로 전달된 파일은 열 수 없어요.") }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try readPicked(url)
        var name = url.lastPathComponent
        var mime = UTType(filenameExtension: DocumentFormat.fileExtension(name))?.preferredMIMEType
        let format: String
        if kind == "image" {
            format = "image"
            try Self.validateImage(data)
        } else {
            guard let detected = DocumentFormat.detect(name: name, mime: mime, head: data) else { throw HostError("HWP·HWPX·HML·PDF 문서를 선택해 주세요.") }
            if let formats = formats, !formats.contains(detected) { throw HostError("이 열기 화면에서 지원하는 문서 형식을 선택해 주세요.") }
            format = detected
            name = DocumentFormat.nameWithExtension(name, format)
            if format == "pdf" { mime = "application/pdf" }
            try DocumentFormat.validateForRead(data, format)
        }
        try DocumentFormat.validateName(name)
        if kind != "image", let documents = documents, let location = documents.location(of: url), DocumentFormat.ofName(location.name) == format,
           let stored = try? documents.read(location), Hash.sha256Hex(stored) == Hash.sha256Hex(data) {
            var record = try documents.record(location)
            record["uriKey"] = Hash.recentId(Self.uriSource(url))
            return record
        }
        // Read access that can be restored later (recent documents) while the scope is open. A received copy (see
        // `received`) is removed at the next launch: it gets no bookmark, so its recent entry is not offered for reopening.
        let isReceivedCopy = FileIO.canonicalPath(url).hasPrefix(FileIO.canonicalPath(received) + "/")
        let bookmark: Data? = kind == "image" || isReceivedCopy ? nil : (try? url.bookmarkData())
        let file = SelectedFile(url: url, name: name, format: format, mime: mime, size: data.count, bookmark: bookmark)
        let identity = kind + ":" + Self.uriSource(url)
        let id: String
        if let existing = selectedIds[identity] {
            id = existing
        } else {
            guard newDocuments.count + selected.count < Limits.maxHandles else { throw Self.handleLimit }
            id = "pick:" + UUID().uuidString.lowercased()
            selectedIds[identity] = id
        }
        selected[id] = file
        return selectedRecord(id, file)
    }

    static func validateImage(_ data: Data) throws {
        let failure = HostError("이미지 형식을 확인하지 못했거나 이미지가 너무 커요.")
        guard data.count >= 8, data.count <= Limits.maxBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = (properties[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue,
              width >= 1, height >= 1, width * height <= 25_000_000 else { throw failure }
    }

    // MARK: - Saving

    private func beginSave(_ a: [String: Any]) throws -> Any {
        if let upload = upload, Date().timeIntervalSince(upload.started) < Limits.staleAfter { throw HostError("저장 중이에요. 잠시 기다려 주세요.") }
        let sourceId = try string(a, "id")
        do {
            let store = try store()
            let replaceRequested = flag(a, "replace")
            let sourceName: String
            var source: Location?
            if let format = newDocuments[sourceId] {
                if replaceRequested { throw HostError("새 문서는 다른 이름으로 저장해 주세요.") }
                sourceName = "untitled." + format
            } else if let file = selected[sourceId] {
                if replaceRequested { throw HostError("선택한 파일 원본은 유지해요. 다른 이름으로 저장해 주세요.") }
                sourceName = file.name
            } else if sourceId.hasPrefix("draft:") {
                // A recovered edit is only ever saved as a new copy; the original document is never its save target.
                let key = String(sourceId.dropFirst("draft:".count))
                guard let drafts = drafts, DraftStore.validKey(key) else { throw HostError("복구 항목을 찾을 수 없어요.") }
                if replaceRequested { throw HostError("복구한 내용은 다른 이름으로 저장해 주세요.") }
                sourceName = try drafts.info(key)["name"] ?? ""
            } else if let location = store.known(sourceId) {
                source = location
                sourceName = location.name
            } else {
                throw HostError("문서 목록을 새로고침한 뒤 다시 선택해 주세요.")
            }
            let targetPath = try string(a, "target")
            let target = try store.resolve(targetPath)
            try DocumentFormat.validateName(target.name)
            let length = try integer(a, "length")
            let u = Upload(kind: "document", sourceId: sourceId, length: length)
            u.replace = replaceRequested
            u.backup = u.replace && flag(a, "backup")
            u.sha = a["sha"] as? String ?? ""
            // "Save as" onto an existing file the user confirmed replacing: another file than the open document. It is hashed
            // now, kept as a backup, and replaced atomically only if it still holds the same bytes when the save finishes.
            if !u.replace && flag(a, "overwrite") {
                guard FileIO.isFile(target.url) else { throw HostError("덮어쓸 파일을 찾을 수 없어요. 다시 골라 주세요.") }
                if let source = source, FileIO.canonicalPath(source.url) == FileIO.canonicalPath(target.url) {
                    throw HostError("지금 연 문서예요. 저장(Ctrl+S)을 눌러 주세요.")
                }
                u.overwrite = true; u.replace = true; u.backup = true
                let existing = try store.read(target)
                u.sha = Hash.sha256Hex(existing)
            }
            guard u.length >= 8, u.length <= Limits.maxBytes else { throw HostError("저장할 문서가 너무 커요.") }
            let format = a["format"] as? String ?? DocumentFormat.ofName(sourceName)
            guard DocumentFormat.documents.contains(format), DocumentFormat.ofName(target.name) == format else {
                throw HostError("저장할 문서 형식이 일치하지 않아요.")
            }
            if u.replace && !u.overwrite && format != DocumentFormat.ofName(sourceName) { throw HostError("원래 문서 형식을 유지해 주세요.") }
            u.studio = flag(a, "studio")
            if u.studio && u.replace {
                guard Hash.isSha256Hex(u.sha) else { throw HostError("원본 확인 정보가 없어요. 문서를 다시 열어 주세요.") }
                u.backup = true
            }
            if u.replace && !u.overwrite && source.map({ FileIO.canonicalPath($0.url) }) != FileIO.canonicalPath(target.url) {
                throw HostError("원본 저장 경로가 일치하지 않아요.")
            }
            if !u.replace && FileIO.exists(target.url) { throw HostError("같은 이름의 파일이 있어요. 이름이나 폴더를 바꿔 주세요.") }
            u.target = target
            let previous = upload
            upload = u
            if let previous = previous { releaseNewDocument(previous.sourceId) }
            return u.token
        } catch {
            releaseNewDocument(sourceId)
            throw error
        }
    }

    private func saveChunk(_ a: [String: Any]) throws -> Any {
        let token = try string(a, "token")
        guard let u = [draft, upload].compactMap({ $0 }).first(where: { $0.token == token }) else { throw HostError("저장 세션이 만료되었어요.") }
        let seq = try integer(a, "seq")
        guard seq == u.seq else { throw HostError("저장 순서가 올바르지 않아요.") }
        u.seq += 1
        let text = try string(a, "base64")
        guard text.utf8.count <= Limits.maxChunkBase64 else { throw HostError("저장 조각이 너무 커요.") }
        guard let chunk = Data(base64Encoded: text) else { throw HostError("저장 조각이 올바르지 않아요.") }
        guard u.data.count + chunk.count <= u.length else { throw HostError("저장 크기가 일치하지 않아요.") }
        u.data.append(chunk)
        return true
    }

    private func finishSave(_ a: [String: Any]) throws -> [String: Any] {
        let token = try string(a, "token")
        guard let u = upload, u.token == token else { throw HostError("저장 세션이 만료되었어요.") }
        defer { upload = nil; releaseNewDocument(u.sourceId) }
        guard u.kind == "document", u.data.count == u.length, let target = u.target else { throw HostError("저장 크기가 일치하지 않아요.") }
        let store = try store()
        // As MainActivity "finishSave": an HWPX with rhwp's deflate slack is stored trimmed (DocumentFormat.storable).
        let bytes = DocumentFormat.storable(u.data, DocumentFormat.ofName(target.name))
        var backup: Location?
        if u.backup {
            do { backup = try store.backup(of: target, expectedSha: u.sha, stamp: DocumentStore.backupStamp()) }
            catch { throw HostError("원본 백업을 만들지 못해 저장을 멈췄어요. 원본은 변경하지 않았어요. " + HostError.text(of: error)) }
        }
        do {
            let saved = try store.write(bytes, to: target, expectedSha: u.sha.isEmpty ? nil : u.sha, replace: u.replace)
            newDocuments[u.sourceId] = nil
            var backupRecord: Any = NSNull()
            if let backup = backup { backupRecord = try store.record(backup) }
            return ["meta": try store.record(saved), "sha": Hash.sha256Hex(bytes), "backup": backupRecord]
        } catch {
            if let backup = backup {
                // The backup is only discarded when the original still holds exactly the bytes it copied.
                if let original = try? store.read(target), Hash.sha256Hex(original) == u.sha {
                    try? FileManager.default.removeItem(at: backup.url)
                } else {
                    throw HostError(HostError.text(of: error) + " 원본 백업은 지우지 않고 남겨 두었어요: " + backup.name)
                }
            }
            throw error
        }
    }

    private func abortUpload(_ token: String?) {
        guard let token = token, !token.isEmpty else { return }
        if let u = upload, u.token == token { upload = nil; releaseNewDocument(u.sourceId) }
        if let u = draft, u.token == token { draft = nil }
    }

    /// A new document's id lives until it is saved or its save is abandoned (MainActivity.releaseNewId).
    private func releaseNewDocument(_ id: String) {
        guard id.hasPrefix("new:"), upload?.sourceId != id else { return }
        newDocuments[id] = nil
    }

    // MARK: - Recovery drafts

    private func beginDraft(_ a: [String: Any]) throws -> Any {
        guard drafts != nil else { throw HostError("복구 저장소를 사용할 수 없어요.") }
        if let draft = draft, Date().timeIntervalSince(draft.started) < Limits.staleAfter { throw HostError("복구 자료를 저장하고 있어요.") }
        let sourceId = try string(a, "id")
        let length = try integer(a, "length")
        let u = Upload(kind: "draft", sourceId: sourceId, length: length)
        guard u.length >= 8, u.length <= Limits.maxBytes else { throw HostError("복구 자료의 크기가 올바르지 않아요.") }
        let format = try string(a, "format")
        u.info = [
            "name": clip(a["name"] as? String ?? "", 240),
            "path": clip(a["path"] as? String ?? "", 2000),
            "folder": clip(a["folder"] as? String ?? "", 2000),
            "format": format,
            "encrypted": flag(a, "encrypted") ? "true" : "false",
            "external": flag(a, "external") ? "true" : "false",
            "lossy": flag(a, "lossy") ? "true" : "false",
            "docId": clip(a["docId"] as? String ?? "", 200),
        ]
        draft = u
        return u.token
    }

    private func finishDraft(_ a: [String: Any]) throws -> Any {
        let token = try string(a, "token")
        guard let u = draft, u.token == token else { throw HostError("복구 저장 세션이 만료되었어요.") }
        defer { draft = nil }
        guard u.kind == "draft", u.data.count == u.length, let drafts = drafts else { throw HostError("복구 자료 크기가 일치하지 않아요.") }
        let key = u.sourceId.hasPrefix("draft:") ? String(u.sourceId.dropFirst("draft:".count)) : DraftStore.key(for: u.sourceId)
        try drafts.write(key: key, info: u.info, data: u.data)
        return ["key": key]
    }

    private func draftKey(_ a: [String: Any]) throws -> String {
        if let key = a["key"] as? String, !key.isEmpty { return key }
        let id = try string(a, "id")
        return id.hasPrefix("draft:") ? String(id.dropFirst("draft:".count)) : DraftStore.key(for: id)
    }

    private static func draftRecord(_ m: [String: String]) -> [String: Any] {
        ["key": m["key"] ?? "", "name": m["name"] ?? "", "path": m["path"] ?? "", "folder": m["folder"] ?? "", "format": m["format"] ?? "",
         "size": Int(m["size"] ?? "") ?? 0, "savedAt": Int(m["savedAt"] ?? "") ?? 0, "encrypted": m["encrypted"] == "true",
         "external": m["external"] == "true", "lossy": m["lossy"] == "true", "docId": m["docId"] ?? ""]
    }

    private func readDraft(_ a: [String: Any]) throws -> [String: Any] {
        guard let drafts = drafts else { throw HostError("복구 저장소를 사용할 수 없어요.") }
        let key = try draftKey(a)
        let info = try drafts.info(key)
        let data = try drafts.read(key)
        let token = try blobs.put(data)
        let meta: [String: Any] = ["id": "draft:" + key, "name": info["name"] ?? "", "path": info["path"] ?? "", "folder": info["folder"] ?? "",
                                   "size": data.count, "modified": Int(info["savedAt"] ?? "") ?? 0, "format": info["format"] ?? "",
                                   "external": true, "draft": true, "encrypted": info["encrypted"] == "true"]
        return ["url": "/document/" + token, "token": token, "sha": Hash.sha256Hex(data), "meta": meta]
    }

    // MARK: - Recent documents

    private func recentAdd(_ a: [String: Any]) throws -> Any {
        let fileName = clip(a["fileName"] as? String ?? "", 240)
        let format = a["sourceFormat"] as? String ?? "hwp"
        guard !fileName.isEmpty, DocumentFormat.readable.contains(format) else { throw HostError("최근 문서 정보가 올바르지 않아요.") }
        try DocumentFormat.validateName(fileName)
        let sourceId = a["sourceId"] as? String ?? ""
        var entry = RecentEntry(id: "", fileName: fileName, sourceFormat: format, openedAt: nowMillis(), reopenable: false, kind: "name", path: nil, bookmark: nil)
        var key = "name:" + format + ":" + fileName
        if let location = documents?.known(sourceId) {
            entry.kind = "path"; entry.path = location.path; entry.reopenable = true
            key = "path:" + location.path
        } else if let file = selected[sourceId], let bookmark = file.bookmark {
            // A picked document can be reopened later only while the system keeps the read access the bookmark carries.
            entry.kind = "bookmark"; entry.bookmark = bookmark; entry.reopenable = true
            key = Self.uriSource(file.url)
        }
        entry.id = Hash.recentId(key)
        try recentStore().put(entry)
        return true
    }

    private func recentOpen(_ id: String) throws -> Any {
        guard RecentStore.validId(id), let entry = try recentStore().get(id) else { throw HostError("[NotFound] 최근 문서 목록에서 찾을 수 없어요.") }
        if entry.kind == "path", let path = entry.path {
            guard let location = try? store().resolve(path) else { throw HostError("[NotAllowed] 이 위치의 문서는 열 수 없어요.") }
            guard FileIO.isFile(location.url) else { throw HostError("[NotFound] 문서를 찾을 수 없어요. 옮기거나 지웠는지 확인해 주세요.") }
            return try store().record(location)
        }
        if entry.kind == "bookmark", let bookmark = entry.bookmark {
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale) else {
                throw HostError("[NotAllowed] 이 파일의 접근 권한이 없어졌어요. 다시 선택해 주세요.")
            }
            do { return try registerSelection(url, kind: "document", formats: nil) }
            catch {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if (try? url.checkResourceIsReachable()) != true { throw HostError("[NotFound] 문서를 찾을 수 없어요.") }
                throw error
            }
        }
        throw HostError("[NotAllowed] 이 문서는 다시 선택해야 열 수 있어요.")
    }

    // MARK: - Files from other apps ("Open in", Files app)

    /// Called for every file the system hands to the app. Like Android, only the last one waiting is opened; the page is told
    /// how many were skipped. A file opened in place is read where it is; a copy the system made in Documents/Inbox is moved
    /// out of the hwpxxx folder first (see `received`), so it does not pile up there.
    func enqueueOpen(_ url: URL, openInPlace: Bool) {
        io.async {
            guard url.isFileURL else {
                self.event("hostError", "이 방식으로 전달된 파일은 열 수 없어요. 파일 앱의 공유 또는 '열기'를 사용해 주세요.")
                return
            }
            let target = openInPlace ? url : self.moveOutOfInbox(url)
            if let previous = self.pendingOpen { self.skippedOpen += 1; self.discardReceived(previous) }
            self.pendingOpen = target
            self.event("openRequest", true)
        }
    }

    /// A system copy in Documents/Inbox moved to the app-private `received` folder (its name kept), or the URL unchanged
    /// when it is not such a copy or cannot be moved.
    private func moveOutOfInbox(_ url: URL) -> URL {
        guard let documents = documents else { return url }
        let inbox = documents.root.appendingPathComponent("Inbox", isDirectory: true)
        guard FileIO.canonicalPath(url).hasPrefix(FileIO.canonicalPath(inbox) + "/") else { return url }
        let fileManager = FileManager.default
        let folder = received.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        let destination = folder.appendingPathComponent(url.lastPathComponent)
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            try fileManager.moveItem(at: url, to: destination)
        } catch {
            try? fileManager.removeItem(at: folder)
            return url
        }
        if let left = try? fileManager.contentsOfDirectory(atPath: inbox.path), left.isEmpty { try? fileManager.removeItem(at: inbox) }
        return destination
    }

    /// A received copy that will not be opened (skipped for a newer one).
    private func discardReceived(_ url: URL) {
        guard FileIO.canonicalPath(url).hasPrefix(FileIO.canonicalPath(received) + "/") else { return }
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    private func takeOpenRequests(_ id: Int64, _ generation: Int) {
        // A request of a page that is already gone must not take the file the new page will ask for.
        guard generation == currentGeneration else { return }
        let url = pendingOpen, skipped = skippedOpen
        pendingOpen = nil
        skippedOpen = 0
        guard let url = url else { reply(id, data: ["file": NSNull(), "skipped": skipped] as [String: Any], generation: generation); return }
        do {
            let file = try registerSelection(url, kind: "document", formats: nil)
            reply(id, data: ["file": file, "skipped": skipped] as [String: Any], generation: generation)
        }
        catch { reply(id, error: HostError.text(of: error) + " (단계: 받은 파일 확인)", generation: generation) }
    }

    // MARK: - Document scan for the open dialog

    private func startScan(_ id: Int64, _ generation: Int) {
        let token = scans.begin()
        scanQueue.async {
            guard let documents = self.documents else {
                self.reply(id, data: ["cancelled": false, "limited": false, "skipped": 0, "count": 0] as [String: Any], generation: generation)
                return
            }
            let result = documents.scan(shouldStop: { token.isCancelled },
                                        batch: { self.event("scanBatch", $0, generation: generation) },
                                        progress: { self.event("scanProgress", ["folders": $0, "documents": $1], generation: generation) })
            self.reply(id, data: result, generation: generation)
        }
    }

    // MARK: - System file picker (main thread)

    private func pickFile(_ id: Int64, _ generation: Int, _ args: [String: Any]) {
        guard generation == currentGeneration else { return }
        guard picker == nil else { reply(id, error: "파일 선택을 마쳐 주세요.", generation: generation); return }
        guard var top = presenter, top.viewIfLoaded?.window != nil else { reply(id, error: "파일 선택 화면을 열지 못했어요.", generation: generation); return }
        while let presented = top.presentedViewController { top = presented }
        let image = (args["kind"] as? String) == "image"
        let formats = image ? nil : args["formats"] as? [String]
        let types: [UTType] = image ? [.image] : DocumentTypes.contentTypes(for: formats ?? ["hwp", "hwpx", "hml", "pdf"])
        let controller = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: false)
        let request = PickerRequest(id: id, generation: generation, kind: image ? "image" : "document", formats: formats)
        let delegate = DocumentPickerDelegate { [weak self, weak request] url in
            guard let self = self, let request = request else { return }
            self.finishPick(request, url)
        }
        controller.delegate = delegate
        // A swipe down (or any other dismissal that is not Cancel) also ends the request, as a cancel.
        controller.presentationController?.delegate = delegate
        controller.allowsMultipleSelection = false
        request.controller = controller
        request.delegate = delegate
        picker = request
        top.present(controller, animated: true) { [weak self, weak controller, weak request] in
            // The picker did not stay on screen (presenting failed or it was dismissed at once): do not stay "busy".
            guard let self = self, let request = request, controller?.presentingViewController == nil else { return }
            self.finishPick(request, nil)
        }
    }

    /// The picker closed (main thread): a picked file, or nil when cancelled. Only the request still waiting is answered.
    private func finishPick(_ request: PickerRequest, _ url: URL?) {
        guard picker === request else { return }
        picker = nil
        guard let url = url else { reply(request.id, data: nil, generation: request.generation); return }
        io.async {
            self.respond(request.id, request.generation) { try self.registerSelection(url, kind: request.kind, formats: request.formats) }
        }
    }

    // MARK: - Clipboard (main thread)

    private func clipboard(_ op: String, _ a: [String: Any]) throws -> Any {
        let pasteboard = UIPasteboard.general
        if op == "clipboardWrite" {
            let text = a["text"] as? String ?? "", html = a["html"] as? String ?? ""
            guard text.utf8.count + html.utf8.count <= Limits.maxClipboardBytes else {
                throw HostError("복사한 내용이 너무 커서 클립보드에 넣을 수 없어요. (글자·서식 합계 256KB까지)")
            }
            if html.isEmpty { pasteboard.string = text }
            else { pasteboard.items = [[UTType.utf8PlainText.identifier: text, UTType.html.identifier: Data(html.utf8)]] }
            return true
        }
        let text = pasteboard.string ?? ""
        var html = ""
        if let value = pasteboard.value(forPasteboardType: UTType.html.identifier) {
            if let string = value as? String { html = string } else if let data = value as? Data { html = String(decoding: data, as: UTF8.self) }
        }
        guard text.utf8.count + html.utf8.count <= Limits.maxClipboardBytes else {
            throw HostError("클립보드 내용이 너무 커서 가져올 수 없어요. (글자·서식 합계 256KB까지)")
        }
        return ["text": text, "html": html]
    }
}

/// Lets a new scan cancel the one before it (MainActivity scanStop).
final class ScanControl {
    final class Token {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    }
    private let lock = NSLock()
    private var current: Token?

    func begin() -> Token {
        lock.lock(); defer { lock.unlock() }
        current?.cancel()
        let token = Token()
        current = token
        return token
    }

    func cancel() {
        lock.lock(); defer { lock.unlock() }
        current?.cancel()
    }
}

/// Content types for the system picker. Besides the types this app declares, the type the system currently maps each
/// extension to is added, so a file another app (for example Hancom Office) has claimed is still selectable.
enum DocumentTypes {
    static let declared = ["hwp": "kr.offline.hwp.hwp", "hwpx": "kr.offline.hwp.hwpx", "hml": "kr.offline.hwp.hml"]

    static func contentTypes(for formats: [String]) -> [UTType] {
        var types: [UTType] = []
        func add(_ type: UTType?) { if let type = type, !types.contains(type) { types.append(type) } }
        for format in formats {
            if format == "pdf" { add(.pdf); continue }
            if let identifier = declared[format] { add(UTType(identifier)) }
            add(UTType(filenameExtension: format))
        }
        return types.isEmpty ? [.data] : types
    }
}
