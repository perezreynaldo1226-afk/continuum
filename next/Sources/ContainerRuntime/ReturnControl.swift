// The way around from a hosted app: a swipe in from the edge (see ReturnController), drawn in a window of its own so
// the app's own screens are untouched and every touch still reaches it. It opens the switcher: cards for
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

    /// Starts watching for the swipe as soon as the hosted app's first scene is active. `demo`: simulator-only demonstration,
    /// opens the switcher after that many seconds as if swiped.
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
                // Simulator only: CONTINUUM_EDGE_DEMO=seconds moves a pretend finger in from the edge, pauses short of
                // the opening distance (3 s), comes back out (nothing opens), then swipes all the way (the switcher opens).
                if let edge = ProcessInfo.processInfo.environment["CONTINUUM_EDGE_DEMO"].flatMap(TimeInterval.init) {
                    func drag(_ points: [CGFloat], every: TimeInterval, then: @escaping () -> Void) {
                        guard let first = points.first else { return then() }
                        controller.follow(first)
                        DispatchQueue.main.asyncAfter(deadline: .now() + every) { drag(Array(points.dropFirst()), every: every, then: then) }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + edge) {
                        controller.began(at: controller.view.bounds.midY)
                        drag(stride(from: 0, through: 70, by: 7).map { CGFloat($0) }, every: 0.03) {
                            NSLog("CONTINUUM-EDGE-DEMO short")
                            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                                drag(stride(from: 70, through: 20, by: -10).map { CGFloat($0) }, every: 0.03) {
                                    controller.ended(20, speed: -300)
                                    NSLog("CONTINUUM-EDGE-DEMO let go early")
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                                        controller.began(at: controller.view.bounds.midY)
                                        drag(stride(from: 0, through: 140, by: 10).map { CGFloat($0) }, every: 0.03) {
                                            NSLog("CONTINUUM-EDGE-DEMO far")
                                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { controller.ended(140, speed: 0); NSLog("CONTINUUM-EDGE-DEMO released") }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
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

/// Touches that don't land on what Continuum shows (the switcher, or the VoiceOver button) go to the app underneath.
final class PassThroughWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let view = super.hitTest(point, with: event)
        return view === self || view === rootViewController?.view ? nil : view
    }
}

/// The way to Continuum from a hosted app: a swipe in from the right edge (the left in right-to-left languages,
/// where the right edge is Back). It follows the finger like the Home swipe: a Continuum tab slides in, and letting go
/// before it has come far enough, or moving back, does nothing. Only a sideways swipe inward from the very edge
/// counts, so taps and up-and-down drags there (an A-Z index, a scroll bar) still reach the app. The top and bottom
/// edges are iOS's, and the left edge is Back in almost every app. With VoiceOver on, a button is shown instead.
final class ReturnController: UIViewController, UIGestureRecognizerDelegate {
    let app: HostedApp
    let store: HostedStore
    init(app: HostedApp, store: HostedStore) { self.app = app; self.store = store; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { nil }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .all }

    /// How far in the finger must come, or how fast, to open the switcher.
    static let openDistance: CGFloat = 90, openSpeed: CGFloat = 700

    private let edgeTab = EdgeTab()
    private let button = UIButton(type: .system)
    private var tabCentre: NSLayoutConstraint!
    private var tabInset: NSLayoutConstraint!
    private var watched = NSHashTable<UIWindow>.weakObjects()
    private var passedThreshold = false
    private let haptic = UIImpactFeedbackGenerator(style: .light)

    var fromLeft: Bool { view.effectiveUserInterfaceLayoutDirection == .rightToLeft }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        edgeTab.translatesAutoresizingMaskIntoConstraints = false
        edgeTab.isUserInteractionEnabled = false
        edgeTab.alpha = 0
        view.addSubview(edgeTab)
        tabCentre = edgeTab.centerYAnchor.constraint(equalTo: view.topAnchor, constant: 200)
        // The tab's inner edge is this far in from the screen edge; negative is off screen.
        tabInset = fromLeft ? edgeTab.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: -EdgeTab.width)
                            : view.trailingAnchor.constraint(equalTo: edgeTab.trailingAnchor, constant: -EdgeTab.width)
        NSLayoutConstraint.activate([tabCentre, tabInset])

        // VoiceOver can't make this swipe easily: a button instead, while it's on.
        var configuration = UIButton.Configuration.gray()
        configuration.title = "Continuum"
        configuration.image = UIImage(systemName: "chevron.backward")
        configuration.imagePadding = 4
        configuration.cornerStyle = .capsule
        button.configuration = configuration
        button.addAction(UIAction { [weak self] _ in self?.openSwitcher() }, for: .primaryActionTriggered)
        button.accessibilityLabel = "Switch apps"
        button.accessibilityHint = "Shows Continuum and your hosted apps"
        button.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(button)
        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 4),
            button.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        voiceOverChanged()
        NotificationCenter.default.addObserver(self, selector: #selector(voiceOverChanged), name: UIAccessibility.voiceOverStatusDidChangeNotification, object: nil)
        // The swipe is watched on the app's own windows, alongside its touches, not in front of them.
        NotificationCenter.default.addObserver(self, selector: #selector(windowsChanged), name: UIWindow.didBecomeVisibleNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(windowsChanged), name: UIWindow.didBecomeKeyNotification, object: nil)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        windowsChanged()
        showHintIfNeeded()
    }

    @objc func voiceOverChanged() { button.isHidden = !UIAccessibility.isVoiceOverRunning }

    @objc func windowsChanged() {
        guard let scene = view.window?.windowScene else { return }
        for window in scene.windows where window !== view.window && !watched.contains(window) {
            let edge = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(edgeSwipe(_:)))
            edge.edges = fromLeft ? .left : .right
            edge.delegate = self
            window.addGestureRecognizer(edge)
            watched.add(window)
        }
    }

    // MARK: the swipe

    @objc func edgeSwipe(_ pan: UIScreenEdgePanGestureRecognizer) {
        let moved = pan.translation(in: view).x, speed = pan.velocity(in: view).x
        let inward = fromLeft ? moved : -moved, inwardSpeed = fromLeft ? speed : -speed
        switch pan.state {
        case .began: began(at: pan.location(in: view).y)
        case .changed: follow(inward)
        case .ended: ended(inward, speed: inwardSpeed)
        default: settle(open: false)
        }
    }

    func began(at y: CGFloat) {
        guard presentedViewController == nil else { return }
        let safe = view.safeAreaLayoutGuide.layoutFrame
        tabCentre.constant = min(max(y, safe.minY + EdgeTab.height), safe.maxY - EdgeTab.height)
        edgeTab.show(hint: nil)
        passedThreshold = false
        haptic.prepare()
        view.layoutIfNeeded()
        follow(0)
    }

    /// The tab comes in with the finger, slower past its full width, as iOS's own edges feel.
    func follow(_ inward: CGFloat) {
        let distance = max(0, inward)
        let full = EdgeTab.width + 12
        let shown = distance < full ? distance : full + (distance - full) * 0.25
        tabInset.constant = shown - EdgeTab.width
        edgeTab.alpha = min(1, 0.3 + distance / 60)
        let past = distance >= Self.openDistance
        if past != passedThreshold {
            passedThreshold = past
            edgeTab.highlight(past)
            if past { haptic.impactOccurred() }
        }
    }

    func ended(_ inward: CGFloat, speed: CGFloat) {
        // Opens when it came far enough and wasn't moving back, or with a quick flick inward.
        settle(open: (inward >= Self.openDistance && speed > -200) || speed >= Self.openSpeed)
    }

    func settle(open: Bool) {
        UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
            self.tabInset.constant = -EdgeTab.width
            self.edgeTab.alpha = 0
            self.view.layoutIfNeeded()
        }
        if open { openSwitcher() }
    }

    /// The first two times an app is opened, the tab peeks in once to show where Continuum is.
    func showHintIfNeeded() {
        let file = store.root.appendingPathComponent("edge-hint.json")
        let shown = (try? JSONDecoder().decode(Int.self, from: Data(contentsOf: file))) ?? 0
        guard shown < 2, !UIAccessibility.isVoiceOverRunning else { return }
        try? JSONEncoder().encode(shown + 1).write(to: file, options: .atomic)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [self] in
            guard presentedViewController == nil else { return }
            tabCentre.constant = view.bounds.midY
            edgeTab.show(hint: "Swipe in from the edge for Continuum")
            view.layoutIfNeeded()
            UIView.animate(withDuration: 0.35, delay: 0, options: .curveEaseOut) {
                self.tabInset.constant = 12
                self.edgeTab.alpha = 1
                self.view.layoutIfNeeded()
            } completion: { _ in
                UIView.animate(withDuration: 0.3, delay: 2.5, options: .curveEaseIn) {
                    self.tabInset.constant = -self.edgeTab.bounds.width
                    self.edgeTab.alpha = 0
                    self.view.layoutIfNeeded()
                } completion: { _ in self.edgeTab.show(hint: nil) }
            }
        }
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool { presentedViewController == nil }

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

/// The tab that follows the finger in from the edge: Continuum's name, or a hint the first times.
final class EdgeTab: UIView {
    static let width: CGFloat = 132, height: CGFloat = 44
    private let label = UILabel()
    private let icon = UIImageView(image: UIImage(systemName: "square.stack.3d.up.fill"))
    private var widthConstraint: NSLayoutConstraint!

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor.secondarySystemBackground.withAlphaComponent(0.96)
        layer.cornerRadius = Self.height / 2
        layer.cornerCurve = .continuous
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.18
        layer.shadowRadius = 10
        layer.shadowOffset = CGSize(width: 0, height: 3)
        icon.tintColor = .label
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        label.font = .preferredFont(forTextStyle: .subheadline).withTraits(.traitBold)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .label
        let row = UIStackView(arrangedSubviews: [icon, label])
        row.spacing = 6
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        widthConstraint = widthAnchor.constraint(equalToConstant: Self.width)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height), widthConstraint,
            row.centerYAnchor.constraint(equalTo: centerYAnchor), row.centerXAnchor.constraint(equalTo: centerXAnchor),
        ])
        show(hint: nil)
    }
    required init?(coder: NSCoder) { nil }

    func show(hint: String?) {
        label.text = hint ?? "Continuum"
        widthConstraint.constant = hint == nil ? Self.width : min(360, label.intrinsicContentSize.width + 64)
        highlight(false)
    }

    func highlight(_ on: Bool) {
        UIView.animate(withDuration: 0.12) {
            self.backgroundColor = on ? .tintColor : UIColor.secondarySystemBackground.withAlphaComponent(0.96)
            self.label.textColor = on ? .white : .label
            self.icon.tintColor = on ? .white : .label
            self.transform = on ? CGAffineTransform(scaleX: 1.06, y: 1.06) : .identity
        }
    }
}

private extension UIFont {
    func withTraits(_ traits: UIFontDescriptor.SymbolicTraits) -> UIFont {
        fontDescriptor.withSymbolicTraits(traits).map { UIFont(descriptor: $0, size: 0) } ?? self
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
