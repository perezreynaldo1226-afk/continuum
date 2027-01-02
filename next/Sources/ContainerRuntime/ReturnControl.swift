// The way around from a hosted app: a small "Continuum" button floating over the app, in a window of its own so
// the app's own screens are untouched and every other touch passes through to it. It opens the switcher: cards for
// Continuum, the running app and the other hosted apps. Tap a card to switch; swipe the running app's card up to
// close it. One app runs at a time, so switching closes this one (its data is kept) and asks for the next; iOS
// doesn't let an app reopen itself, so a tap on Continuum's icon starts it.

#if canImport(UIKit)
import ContainerEngine
import UIKit

enum ReturnControl {
    @MainActor static var window: UIWindow?
    /// Continuum's own screens, shown over the running app (see HostedRuntime.continuumScreen).
    #if targetEnvironment(simulator)
    @MainActor static var demoResume: (() -> Void)?
    #endif
    @MainActor static var continuumScreen: (@MainActor (_ resume: @escaping @MainActor () -> Void) -> UIViewController)?

    /// Shows the button as soon as the hosted app's first scene is active. `demo`: simulator-only demonstration,
    /// opens the switcher after that many seconds as if the button were tapped.
    static func install(app: HostedApp, store: HostedStore, demo: TimeInterval? = nil) {
        NotificationCenter.default.addObserver(forName: UIScene.didActivateNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard window == nil, let scene = note.object as? UIWindowScene else { return }
                let controller = ReturnController(app: app, store: store)
                let overlay = PassThroughWindow(windowScene: scene)
                overlay.windowLevel = .alert + 1
                overlay.rootViewController = controller
                overlay.isHidden = false
                window = overlay
                if let demo { DispatchQueue.main.asyncAfter(deadline: .now() + demo) { controller.openSwitcher() } }
                #if targetEnvironment(simulator)
                // Simulator only: CONTINUUM_BACK_DEMO=seconds opens the switcher, picks Continuum, then after the same
                // time again taps Resume, as a person would.
                if let back = ProcessInfo.processInfo.environment["CONTINUUM_BACK_DEMO"].flatMap(TimeInterval.init) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + back) {
                        controller.openSwitcher()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                            (controller.presentedViewController as? SwitcherController)?.pick(.continuum)
                            DispatchQueue.main.asyncAfter(deadline: .now() + back) { ReturnControl.demoResume?() }
                        }
                    }
                }
                #endif
            }
        }
    }
}

/// Touches that don't land on the button (or what it opens) go to the app underneath.
final class PassThroughWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let view = super.hitTest(point, with: event)
        return view === self || view === rootViewController?.view ? nil : view
    }
}

final class ReturnController: UIViewController {
    let app: HostedApp
    let store: HostedStore
    init(app: HostedApp, store: HostedStore) { self.app = app; self.store = store; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { nil }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .all }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        var configuration = UIButton.Configuration.gray()
        configuration.title = "Continuum"
        configuration.image = UIImage(systemName: "chevron.backward")
        configuration.imagePadding = 4
        configuration.cornerStyle = .capsule
        let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in self?.openSwitcher() })
        button.accessibilityLabel = "Switch apps"
        button.accessibilityHint = "Shows Continuum and your hosted apps"
        button.alpha = 0.9
        button.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(button)
        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 4),
            button.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
    }

    func openSwitcher() {
        guard presentedViewController == nil else { return }
        // A picture of the app as it is now, for its card.
        let appWindow = view.window?.windowScene?.windows.first { $0 !== view.window && !$0.isHidden }
        let picture = appWindow.map { window in UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: false) } }
        let switcher = SwitcherController(running: app, picture: picture, store: store)
        switcher.modalPresentationStyle = .overFullScreen
        switcher.modalTransitionStyle = .crossDissolve
        present(switcher, animated: true)
    }
}

final class SwitcherController: UIViewController {
    enum Card { case continuum, running, other(HostedApp) }

    let running: HostedApp
    let picture: UIImage?
    let store: HostedStore
    let cards: [Card]
    let scroll = UIScrollView()
    let cardWidth: CGFloat = 230, cardHeight: CGFloat = 460, spacing: CGFloat = 24

    init(running: HostedApp, picture: UIImage?, store: HostedStore) {
        self.running = running; self.picture = picture; self.store = store
        let others = store.apps().filter { $0.id != running.id }
            .sorted { (store.lastOpened($0) ?? .distantPast) > (store.lastOpened($1) ?? .distantPast) }
        cards = [.continuum, .running] + others.map(Card.other)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(white: 0.11, alpha: 1)
        let title = label("Switch apps", .preferredFont(forTextStyle: .headline), .white)
        let hint = label("Swipe sideways · tap to switch · swipe up to close", .preferredFont(forTextStyle: .footnote), .lightGray)
        let keep = UIButton(configuration: .gray(), primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
        keep.configuration?.title = "Keep using \(running.name)"
        keep.configuration?.cornerStyle = .capsule
        keep.configuration?.baseForegroundColor = .white
        keep.configuration?.baseBackgroundColor = UIColor(white: 0.24, alpha: 1)
        scroll.showsHorizontalScrollIndicator = false
        scroll.decelerationRate = .fast
        scroll.clipsToBounds = false
        for view in [title, hint, scroll, keep] { view.translatesAutoresizingMaskIntoConstraints = false; self.view.addSubview(view) }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            title.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            hint.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 4),
            hint.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            scroll.heightAnchor.constraint(equalToConstant: cardHeight + 40),
            keep.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12),
            keep.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            keep.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        for (index, card) in cards.enumerated() { scroll.addSubview(cardView(card, index: index)) }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let inset = (view.bounds.width - cardWidth) / 2
        scroll.contentInset = UIEdgeInsets(top: 0, left: inset, bottom: 0, right: inset)
        scroll.contentSize = CGSize(width: CGFloat(cards.count) * (cardWidth + spacing) - spacing, height: cardHeight + 40)
        if scroll.contentOffset.x <= -inset + 1 { scroll.contentOffset.x = (cardWidth + spacing) - inset }   // the running app, centred
    }

    func label(_ text: String, _ font: UIFont, _ color: UIColor) -> UILabel {
        let label = UILabel()
        label.text = text; label.font = font; label.textColor = color; label.adjustsFontForContentSizeCategory = true
        return label
    }

    func cardView(_ card: Card, index: Int) -> UIView {
        let frame = CGRect(x: CGFloat(index) * (cardWidth + spacing), y: 0, width: cardWidth, height: cardHeight + 40)
        let holder = UIView(frame: frame)
        let name: String, detail: String?
        switch card {
        case .continuum: name = "Continuum"; detail = nil
        case .running: name = running.name; detail = "Running"
        case .other(let app): name = app.name; detail = store.lastOpened(app).map { "Opened " + $0.formatted(.relative(presentation: .named)) } ?? "Not opened yet"
        }
        let title = label(name, .preferredFont(forTextStyle: .subheadline).withBold(), .white)
        title.frame = CGRect(x: 4, y: 0, width: cardWidth - 100, height: 28)
        holder.addSubview(title)
        if let detail {
            let tag = label(detail, .preferredFont(forTextStyle: .caption1), .lightGray)
            tag.textAlignment = .right
            tag.frame = CGRect(x: cardWidth - 130, y: 0, width: 126, height: 28)
            if case .running = card { tag.textColor = UIColor.systemGreen }
            holder.addSubview(tag)
        }
        let face = UIButton(type: .custom)
        face.frame = CGRect(x: 0, y: 36, width: cardWidth, height: cardHeight)
        face.layer.cornerRadius = 24
        face.clipsToBounds = true
        face.accessibilityLabel = card.isRunning ? "Back to \(name)" : "Switch to \(name)"
        switch card {
        case .running where picture != nil:
            face.setImage(picture, for: .normal)
            face.imageView?.contentMode = .scaleAspectFill
            face.contentHorizontalAlignment = .fill; face.contentVerticalAlignment = .fill
        default:
            face.backgroundColor = card.isContinuum ? .systemGroupedBackground : UIColor(white: 0.2, alpha: 1)
            face.setTitle(name, for: .normal)
            face.setTitleColor(card.isContinuum ? .label : .white, for: .normal)
            face.titleLabel?.font = .preferredFont(forTextStyle: .title2).withBold()
        }
        face.addAction(UIAction { [weak self] _ in self?.pick(card) }, for: .touchUpInside)
        if card.isRunning {
            face.accessibilityHint = "Swipe up to close it"
            face.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(swipe(_:))))
            face.accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Close \(name)") { [weak self] _ in self?.closeRunning(); return true }]
        }
        holder.addSubview(face)
        return holder
    }

    func pick(_ card: Card) {
        switch card {
        case .running: dismiss(animated: true)
        case .continuum:
            // Continuum over the running app, which keeps running underneath; Resume goes straight back to it.
            guard let make = ReturnControl.continuumScreen, let owner = presentingViewController else {
                return ask("Back to Continuum?", "\(running.name) closes; its data is kept. Then tap Continuum's icon.", "Close \(running.name)") { exit(0) }
            }
            dismiss(animated: false) {
                // Held weakly by its own Resume action, so each visit's screens go away once closed.
                final class Shown { weak var screen: UIViewController? }
                let shown = Shown()
                let screen = make { shown.screen?.dismiss(animated: true) }
                shown.screen = screen
                #if targetEnvironment(simulator)
                ReturnControl.demoResume = { shown.screen?.dismiss(animated: true) }
                #endif
                screen.modalPresentationStyle = .fullScreen
                owner.present(screen, animated: true)
            }
        case .other(let app):
            ask("Switch to \(app.name)?", "\(running.name) closes; its data is kept. Then tap Continuum's icon and \(app.name) starts.", "Close \(running.name) and switch") { [store] in
                try? store.requestLaunch(app)
                exit(0)
            }
        }
    }

    /// Dragging the running app's card up far enough closes it, back to Continuum.
    @objc func swipe(_ pan: UIPanGestureRecognizer) {
        guard let card = pan.view else { return }
        let lift = min(0, pan.translation(in: view).y)
        switch pan.state {
        case .changed:
            card.transform = CGAffineTransform(translationX: 0, y: lift)
            card.alpha = 1 + lift / 600
        case .ended, .cancelled:
            if lift < -160 || pan.velocity(in: view).y < -900 {
                UIView.animate(withDuration: 0.2, animations: { card.transform = CGAffineTransform(translationX: 0, y: -900) }) { _ in self.closeRunning() }
            } else {
                UIView.animate(withDuration: 0.25) { card.transform = .identity; card.alpha = 1 }
            }
        default: break
        }
    }

    func closeRunning() { exit(0) }

    func ask(_ title: String, _ message: String, _ action: String, _ go: @escaping () -> Void) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: action, style: .default) { _ in go() })
        present(alert, animated: true)
    }
}

extension SwitcherController.Card {
    var isRunning: Bool { if case .running = self { return true }; return false }
    var isContinuum: Bool { if case .continuum = self { return true }; return false }
}

private extension UIFont {
    func withBold() -> UIFont { fontDescriptor.withSymbolicTraits(.traitBold).map { UIFont(descriptor: $0, size: 0) } ?? self }
}
#endif
