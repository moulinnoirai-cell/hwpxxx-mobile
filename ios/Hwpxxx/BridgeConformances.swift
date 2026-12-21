import UIKit
import WebKit

// Protocol conformances of AppSchemeHandler and of the adapters in BridgeAdapters.swift, kept in this separate file on
// purpose: Swift infers main-actor isolation for a class that conforms to a main-actor protocol in the class's own file,
// and these classes are also used from background queues.

extension AppSchemeHandler: WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) { start(urlSchemeTask) }
    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) { stop(urlSchemeTask) }
}

extension ScriptMessageReceiver: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        bridge?.receive(message)
    }
}

extension DocumentPickerDelegate: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { complete(urls.first) }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { complete(nil) }
}

/// A picker dismissed some other way than its Cancel button (for example swiped down) counts as cancelled.
extension DocumentPickerDelegate: UIAdaptivePresentationControllerDelegate {
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) { complete(nil) }
}
