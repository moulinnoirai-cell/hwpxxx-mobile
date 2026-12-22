import UIKit
import WebKit

/// Hosts the unchanged web editor (studio/index.html) in a WKWebView, like MainActivity's WebView on Android:
/// local content only, no navigation away, the OfflineNative bridge injected before any page script, and the page's
/// alert/confirm/prompt dialogs shown natively.
final class EditorViewController: UIViewController, WKNavigationDelegate, WKUIDelegate {
    private let blobs = BlobPool()
    private lazy var bridge = NativeBridge(blobs: blobs)
    private var webView: WKWebView?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// "pause" was sent and no "resume" since: the page is not asked to flush its recovery draft twice in a row.
    private var paused = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        guard AppSchemeHandler.bundledEditorExists,
              let shimURL = Bundle.main.url(forResource: "offline-native-shim", withExtension: "js"),
              let shim = try? String(contentsOf: shimURL, encoding: .utf8) else {
            // Without the bridge the editor would fall back to browser storage: never load it like that.
            showStartupFailure("편집기 파일이 앱에 들어 있지 않아요. 앱을 다시 설치해 주세요.")
            return
        }
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(AppSchemeHandler(blobs: blobs), forURLScheme: AppSchemeHandler.scheme)
        let content = WKUserContentController()
        content.addUserScript(WKUserScript(source: shim, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        // Completes taps WebKit drops (see the file). The editor works without it, so a missing file is not a startup failure.
        if let guardURL = Bundle.main.url(forResource: "tap-guard", withExtension: "js"),
           let tapGuard = try? String(contentsOf: guardURL, encoding: .utf8) {
            content.addUserScript(WKUserScript(source: tapGuard, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        content.add(ScriptMessageReceiver(bridge), name: NativeBridge.handlerName)
        configuration.userContentController = content
        configuration.websiteDataStore = .default()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.dataDetectorTypes = []
        // The editor was tuned in Android's WebView, which reports a mobile user agent; on iPad WebKit would otherwise ask
        // for the desktop version of the page.
        configuration.defaultWebpagePreferences.preferredContentMode = .mobile

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        webView.isOpaque = false
        webView.backgroundColor = .systemBackground
        #if DEBUG
        webView.isInspectable = true
        #endif
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            webView.topAnchor.constraint(equalTo: guide.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        self.webView = webView
        bridge.webView = webView
        bridge.presenter = self
        webView.load(URLRequest(url: AppSchemeHandler.startURL))
    }

    private func showStartupFailure(_ message: String) {
        let label = UILabel()
        label.text = message
        label.numberOfLines = 0
        label.textAlignment = .center
        label.font = .preferredFont(forTextStyle: .body)
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            label.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -48),
        ])
    }

    // MARK: - App lifecycle

    func openDocument(_ url: URL, openInPlace: Bool) { bridge.enqueueOpen(url, openInPlace: openInPlace) }

    /// The app stops being active (an incoming call, the app switcher, Control Center) or goes to the background: the page
    /// writes its recovery draft on "pause" (studio-host.js flushRecovery), as on Android's onPause. Sent once until "resume".
    func appWillResignActive() {
        guard !paused else { return }
        paused = true
        bridge.event("pause", true)
    }

    /// In the background, give the draft started on "pause" time to finish.
    func appDidEnterBackground() {
        endBackgroundTask(backgroundTask)
        var identifier: UIBackgroundTaskIdentifier = .invalid
        identifier = UIApplication.shared.beginBackgroundTask(withName: "hwpxxx-recovery") { [weak self] in
            self?.endBackgroundTask(identifier)
        }
        backgroundTask = identifier
        appWillResignActive()
        // End this task only: a later background visit has its own.
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.endBackgroundTask(identifier) }
    }

    /// Active again (Android's onResume).
    func appDidBecomeActive() {
        endBackgroundTask(backgroundTask)
        guard paused else { return }
        paused = false
        bridge.event("resume", true)
    }

    /// Ends `identifier` if it is still the task running; an older one was already ended when it was replaced.
    private func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {
        guard identifier != .invalid, identifier == backgroundTask else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        backgroundTask = .invalid
    }

    // MARK: - Navigation: local content only

    private static func isAppURL(_ url: URL?) -> Bool {
        guard let url = url else { return false }
        return url.scheme == AppSchemeHandler.scheme && url.host(percentEncoded: false) == AppSchemeHandler.host
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let mainFrame = navigationAction.targetFrame?.isMainFrame ?? false
        decisionHandler(mainFrame && Self.isAppURL(navigationAction.request.url) ? .allow : .cancel)
    }

    /// A new page is on its way (the first load, or a reload): the bridge forgets the old page's requests and sessions.
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        bridge.pageWillChange()
    }

    /// The new page replaced the old one; anything the old page sent in between is dropped too.
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        bridge.pageWillChange()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        bridge.event("resume", true)
    }

    /// The page's process was ended by the system (memory pressure): start the editor again. Unsaved work comes back
    /// through the recovery drafts, as on Android after a renderer crash. Nothing of the old page's bridge state is reused.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        bridge.pageWillChange()
        webView.load(URLRequest(url: AppSchemeHandler.startURL))
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        nil
    }

    // MARK: - alert / confirm / prompt

    private func showDialog(_ alert: UIAlertController, from frame: WKFrameInfo, otherwise: () -> Void) {
        guard frame.securityOrigin.protocol == AppSchemeHandler.scheme, frame.securityOrigin.host == AppSchemeHandler.host,
              viewIfLoaded?.window != nil else { otherwise(); return }
        var top: UIViewController = self
        while let presented = top.presentedViewController { top = presented }
        top.present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        let alert = UIAlertController(title: "hwpxxx", message: clip(message, 8000), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "확인", style: .default) { _ in completionHandler() })
        showDialog(alert, from: frame) { completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        let alert = UIAlertController(title: "hwpxxx", message: clip(message, 8000), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "취소", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "확인", style: .default) { _ in completionHandler(true) })
        showDialog(alert, from: frame) { completionHandler(false) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let alert = UIAlertController(title: "hwpxxx", message: clip(prompt, 8000), preferredStyle: .alert)
        alert.addTextField { field in field.text = clip(defaultText ?? "", 1000) }
        alert.addAction(UIAlertAction(title: "취소", style: .cancel) { _ in completionHandler(nil) })
        alert.addAction(UIAlertAction(title: "확인", style: .default) { [weak alert] _ in completionHandler(alert?.textFields?.first?.text ?? "") })
        showDialog(alert, from: frame) { completionHandler(nil) }
    }
}
