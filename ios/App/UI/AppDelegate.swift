import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool { true }

    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UINavigationController(rootViewController: PhoneListViewController())
        window.makeKeyAndVisible()
        self.window = window
        languageChanged()
        NotificationCenter.default.addObserver(self, selector: #selector(languageChanged), name: Settings.changed, object: nil)
    }

    /// Lets VoiceOver read the app with the voice of its language, if the iPhone has one.
    @objc private func languageChanged() {
        UIApplication.shared.accessibilityLanguage = Settings.language.speech
        window?.accessibilityLanguage = Settings.language.speech
    }

    func sceneDidEnterBackground(_ scene: UIScene) { PhoneSession.current?.enterBackground() }
    func sceneWillEnterForeground(_ scene: UIScene) { PhoneSession.current?.enterForeground() }
}
