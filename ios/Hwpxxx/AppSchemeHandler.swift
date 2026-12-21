import Foundation
import WebKit

/// Serves the bundled web layer (ios/Hwpxxx/Web = app/src/main/assets) on a private scheme, like the Android shell's
/// virtual https origin (MainActivity.intercept): GET only, no query, no "..", a conservative character set, and the same
/// Content-Security-Policy, no-store and nosniff headers. /document/<token> hands out bytes the native bridge prepared.
/// No network request ever leaves the app: there is no other origin and navigation elsewhere is refused.
final class AppSchemeHandler: NSObject {
    static let scheme = "hwpxxx"
    /// "localhost" so WebKit treats the page as a secure context (needed by some web APIs the editor may use).
    static let host = "localhost"
    static let startURL = URL(string: "hwpxxx://localhost/studio/index.html")!
    /// Exactly the policy MainActivity sends and config/android-studio.json pins (checked by tests/ios-bridge.test.mjs).
    static let contentSecurityPolicy = "default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self' blob:; connect-src 'self'; worker-src 'self'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'"

    enum Route: Equatable {
        case asset(String)
        case document(String)
        case blocked
    }

    private let blobs: BlobPool
    private let webRoot: URL?
    private let queue = DispatchQueue(label: "kr.offline.hwp.assets", qos: .userInitiated, attributes: .concurrent)
    /// Tasks WebKit has not stopped yet (main thread only); a stopped task must never be answered.
    private var running = Set<ObjectIdentifier>()

    init(blobs: BlobPool) {
        self.blobs = blobs
        self.webRoot = Bundle.main.resourceURL?.appendingPathComponent("Web", isDirectory: true).standardizedFileURL
    }

    static var bundledEditorExists: Bool {
        guard let root = Bundle.main.resourceURL else { return false }
        return FileManager.default.fileExists(atPath: root.appendingPathComponent("Web/studio/index.html").path)
    }

    /// Which resource a request may reach. Anything unexpected is blocked.
    static func route(_ request: URLRequest) -> Route {
        guard (request.httpMethod ?? "GET").uppercased() == "GET", let url = request.url,
              url.scheme == scheme, url.host(percentEncoded: false) == host, url.port == nil, url.query == nil, url.user == nil, url.password == nil else { return .blocked }
        let path = url.path
        guard path.hasPrefix("/"), !path.contains(".."), !path.contains("\\"), !path.contains("\u{0}") else { return .blocked }
        if path.hasPrefix("/document/") {
            let token = String(path.dropFirst("/document/".count))
            return matches(token, "^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$") ? .document(token) : .blocked
        }
        let name = String(path.dropFirst())
        guard matches(name, "^[A-Za-z0-9_./-]+$"), !name.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else { return .blocked }
        return .asset(name)
    }

    static func mimeType(_ name: String) -> String {
        switch DocumentFormat.fileExtension(name) {
        case "html": return "text/html; charset=utf-8"
        case "js", "mjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "webmanifest": return "application/manifest+json; charset=utf-8"
        case "svg": return "image/svg+xml; charset=utf-8"
        case "wasm": return "application/wasm"
        case "png": return "image/png"
        case "ico": return "image/x-icon"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "woff2": return "font/woff2"
        case "woff": return "font/woff"
        case "md": return "text/markdown; charset=utf-8"
        case "pdf": return "application/pdf"
        default: return "text/plain; charset=utf-8"
        }
    }

    private func response(for request: URLRequest) -> (status: Int, type: String, body: Data) {
        switch Self.route(request) {
        case .blocked:
            return (403, "text/plain; charset=utf-8", Data())
        case .document(let token):
            guard let data = blobs.get(token) else { return (403, "text/plain; charset=utf-8", Data()) }
            return (200, "application/octet-stream", data)
        case .asset(let name):
            guard let webRoot = webRoot else { return (404, "text/plain; charset=utf-8", Data()) }
            let file = webRoot.appendingPathComponent(name).standardizedFileURL
            // Stay inside the bundled folder even through a symbolic link.
            let base = FileIO.canonicalPath(webRoot.resolvingSymlinksInPath())
            guard FileIO.canonicalPath(file.resolvingSymlinksInPath()).hasPrefix(base + "/"), FileIO.isFile(file),
                  let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return (404, "text/plain; charset=utf-8", Data()) }
            return (200, Self.mimeType(name), data)
        }
    }

    /// WKURLSchemeHandler start (main thread; the conformance is in BridgeConformances.swift).
    func start(_ urlSchemeTask: WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        running.insert(key)
        let request = urlSchemeTask.request
        queue.async {
            let answer = self.response(for: request)
            DispatchQueue.main.async {
                guard self.running.remove(key) != nil, let url = request.url else { return }
                let headers = [
                    "Content-Type": answer.type,
                    "Content-Length": String(answer.body.count),
                    "Cache-Control": "no-store",
                    "X-Content-Type-Options": "nosniff",
                    "Content-Security-Policy": Self.contentSecurityPolicy,
                ]
                guard let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: headers) else {
                    urlSchemeTask.didFailWithError(URLError(.cannotParseResponse))
                    return
                }
                urlSchemeTask.didReceive(response)
                if !answer.body.isEmpty { urlSchemeTask.didReceive(answer.body) }
                urlSchemeTask.didFinish()
            }
        }
    }

    /// WKURLSchemeHandler stop (main thread).
    func stop(_ urlSchemeTask: WKURLSchemeTask) {
        running.remove(ObjectIdentifier(urlSchemeTask))
    }
}
