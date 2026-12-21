import Foundation

// Small adapters between UIKit/WebKit callbacks (main thread) and NativeBridge. Their protocol conformances live in
// BridgeConformances.swift, another source file, so Swift does not infer main-actor isolation for these classes (it infers
// it from a main-actor protocol conformed to in the class's own file): NativeBridge creates them from plain code.

/// Delivers the page's OfflineNative.postMessage calls to the bridge. WKUserContentController keeps its handlers strongly;
/// the weak reference breaks the cycle page -> controller -> bridge.
final class ScriptMessageReceiver: NSObject {
    weak var bridge: NativeBridge?
    init(_ bridge: NativeBridge) { self.bridge = bridge }
}

/// Reports the system file picker's result once: the picked file, or nil when it was cancelled or dismissed.
final class DocumentPickerDelegate: NSObject {
    private var finish: ((URL?) -> Void)?
    init(_ finish: @escaping (URL?) -> Void) { self.finish = finish }
    func complete(_ url: URL?) {
        let callback = finish
        finish = nil
        callback?(url)
    }
}
