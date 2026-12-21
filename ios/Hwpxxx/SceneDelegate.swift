import UIKit

/// One window with the editor. Files handed over by other apps ("Open in", the Files app, AirDrop) arrive here and are
/// passed to the page the way Android delivers its open requests (an "openRequest" event, then takeOpenRequests).
final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var editor: EditorViewController?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let editor = EditorViewController()
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = editor
        window.makeKeyAndVisible()
        self.window = window
        self.editor = editor
        deliver(connectionOptions.urlContexts)
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        deliver(URLContexts)
    }

    private func deliver(_ contexts: Set<UIOpenURLContext>) {
        for context in contexts where context.url.isFileURL {
            editor?.openDocument(context.url, openInPlace: context.options.openInPlace)
        }
    }

    func sceneWillResignActive(_ scene: UIScene) { editor?.appWillResignActive() }

    func sceneDidEnterBackground(_ scene: UIScene) { editor?.appDidEnterBackground() }

    func sceneDidBecomeActive(_ scene: UIScene) { editor?.appDidBecomeActive() }
}
