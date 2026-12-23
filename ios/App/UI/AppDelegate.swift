import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        #if NOKIA_FAKE_ENGINE
        if ProcessInfo.processInfo.arguments.contains("-uitest") { makeTestPhones() }
        #endif
        return true
    }

    #if NOKIA_FAKE_ENGINE
    /// For the tests in the simulator: both phones look ready, with files that hold nothing of a real phone.
    private func makeTestPhones() {
        for phone in Phone.allCases {
            let store = PhoneStore(phone: phone, in: phonesFolder)
            try? store.deleteAll()
            try? FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
            for file in [store.rom, store.images, store.flash, store.folder.appendingPathComponent("phone.json")] { try? Data("test".utf8).write(to: file) }
            let packages = ["Speak test.sis", "Rosa test.sis"].map { FileManager.default.temporaryDirectory.appendingPathComponent($0) }
            for file in packages { try? Data("test".utf8).write(to: file) }
            _ = try? store.addApplications(from: packages, isCancelled: { false })
        }
    }
    #endif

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
