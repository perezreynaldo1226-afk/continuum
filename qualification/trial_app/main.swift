// The test app of FIRST_INSTALL_TRIAL.md. It shows one line of text and does nothing else: no network, no files, no
// extensions, no shared storage, no keychain. It exists so that iOS has a freshly signed app to say something about.
import UIKit

final class Delegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let label = UILabel()
        label.text = "Continuum test app. It does nothing. You can delete it."
        label.numberOfLines = 0
        label.textAlignment = .center
        let screen = UIViewController()
        screen.view.backgroundColor = .systemBackground
        screen.view.addSubview(label)
        label.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: screen.view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: screen.view.centerYAnchor),
            label.widthAnchor.constraint(lessThanOrEqualTo: screen.view.widthAnchor, constant: -40),
        ])
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = screen
        window.makeKeyAndVisible()
        self.window = window
        return true
    }
}

UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(Delegate.self))
