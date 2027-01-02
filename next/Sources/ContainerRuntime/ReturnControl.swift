// The way around from a hosted app: a small Continuum button at the screen edge that shrinks to a faint sliver
// (see ReturnController), in a window of its own so the app's own screens are untouched and every other touch
// passes through to it. It opens the switcher: cards for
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
                // Simulator only: CONTINUUM_HANDLE_DEMO=seconds: the button shrinks by itself; then, at that time, the
                // sliver is tapped (the button comes back), dragged to the left edge lower down, and tapped to open.
                if let wait = ProcessInfo.processInfo.environment["CONTINUUM_HANDLE_DEMO"].flatMap(TimeInterval.init) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                        NSLog("CONTINUUM-HANDLE-DEMO tap sliver"); controller.tapped()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            NSLog("CONTINUUM-HANDLE-DEMO drag")
                            controller.demoDrag(to: CGPoint(x: 60, y: controller.view.bounds.height * 0.7))
                            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                                NSLog("CONTINUUM-HANDLE-DEMO tap sliver again"); controller.tapped()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { NSLog("CONTINUUM-HANDLE-DEMO tap button"); controller.tapped() }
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

extension ReturnControl {
    /// A reminder of another hosted app was tapped: offer to switch to it (iOS can't start it in this process).
    @MainActor static func offerSwitch(from running: HostedApp, to app: HostedApp, store: HostedStore) {
        guard var top = window?.rootViewController else { return }
        while let next = top.presentedViewController { top = next }
        let alert = UIAlertController(title: "Open \(app.name)?",
                                      message: "That reminder is \(app.name)'s. \(running.name) closes; its data is kept. Then tap Continuum's icon and \(app.name) starts.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Not Now", style: .cancel))
        alert.addAction(UIAlertAction(title: "Close \(running.name) and Switch", style: .default) { _ in
            try? store.requestLaunch(app)
            exit(0)
        })
        top.present(alert, animated: true)
    }
}

/// Touches that don't land on the button (or what it opens) go to the app underneath.
final class PassThroughWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let view = super.hitTest(point, with: event)
        return view === self || view === rootViewController?.view ? nil : view
    }
}

/// The way to Continuum from a hosted app: a small button at the screen edge that shrinks, after a few seconds, to a
/// faint sliver against the edge, out of the app's way. A tap on the sliver brings the button back (so a brush
/// against it only does that); a tap on the button opens the switcher. It can be dragged anywhere along either
/// side edge, and keeps its place for each app. With VoiceOver on it stays full size.
final class ReturnController: UIViewController {
    let app: HostedApp
    let store: HostedStore
    init(app: HostedApp, store: HostedStore) { self.app = app; self.store = store; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { nil }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .all }

    let handle = ReturnHandle()
    private var collapseTimer: Timer?
    /// Where the handle sits: which side, and how far down the usable height (0 top … 1 bottom).
    struct Place: Codable { var right: Bool; var down: CGFloat }
    private var place = Place(right: true, down: 0.33)
    private var placeFile: URL { store.root.appendingPathComponent("handle-\(app.id.uuidString).json") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        if let saved = try? JSONDecoder().decode(Place.self, from: Data(contentsOf: placeFile)) { place = saved }
        view.addSubview(handle)
        handle.onTap = { [weak self] in self?.tapped() }
        handle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(drag(_:))))
        NotificationCenter.default.addObserver(self, selector: #selector(voiceOverChanged), name: UIAccessibility.voiceOverStatusDidChangeNotification, object: nil)
        expand()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if handle.dragging { return }
        position(animated: false)
    }

    /// Puts the handle at its place: against the chosen edge, inside the safe area (rotation keeps the fraction).
    func position(animated: Bool) {
        let safe = view.safeAreaLayoutGuide.layoutFrame
        let size = handle.intrinsicContentSize
        let y = safe.minY + size.height / 2 + (safe.height - size.height) * min(max(place.down, 0), 1)
        let x = place.right ? view.bounds.maxX - size.width / 2 - (handle.collapsed ? 0 : 8)
                            : view.bounds.minX + size.width / 2 + (handle.collapsed ? 0 : 8)
        let move = { self.handle.bounds.size = size; self.handle.center = CGPoint(x: x, y: y) }
        animated ? UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0, options: [.beginFromCurrentState], animations: move) : move()
    }

    func tapped() {
        if handle.collapsed { expand() } else { openSwitcher() }
    }

    func expand() {
        handle.setCollapsed(false, right: place.right)
        position(animated: true)
        scheduleCollapse()
    }

    func scheduleCollapse() {
        collapseTimer?.invalidate()
        guard !UIAccessibility.isVoiceOverRunning else { return }
        collapseTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.collapse() }
        }
    }

    func collapse() {
        guard !handle.dragging, presentedViewController == nil else { return scheduleCollapse() }
        handle.setCollapsed(true, right: place.right)
        position(animated: true)
    }

    @objc func voiceOverChanged() { UIAccessibility.isVoiceOverRunning ? expand() : scheduleCollapse() }

    @objc func drag(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began:
            collapseTimer?.invalidate()
            handle.dragging = true
            if handle.collapsed { handle.setCollapsed(false, right: place.right); position(animated: true) }
        case .changed:
            let moved = pan.translation(in: view)
            handle.center = CGPoint(x: handle.center.x + moved.x, y: handle.center.y + moved.y)
            pan.setTranslation(.zero, in: view)
        default:
            handle.dragging = false
            // Snaps to the nearer side edge, at the height it was let go.
            let safe = view.safeAreaLayoutGuide.layoutFrame
            let size = handle.intrinsicContentSize
            place = Place(right: handle.center.x > view.bounds.midX,
                          down: (handle.center.y - safe.minY - size.height / 2) / max(1, safe.height - size.height))
            place.down = min(max(place.down, 0), 1)
            try? JSONEncoder().encode(place).write(to: placeFile, options: .atomic)
            expand()
        }
    }

    /// For the simulator demonstration: moves the handle as a drag would, then lets go there.
    func demoDrag(to point: CGPoint) {
        handle.dragging = true
        UIView.animate(withDuration: 0.6) { self.handle.center = point } completion: { _ in
            self.handle.dragging = false
            let safe = self.view.safeAreaLayoutGuide.layoutFrame
            let size = self.handle.intrinsicContentSize
            self.place = Place(right: point.x > self.view.bounds.midX,
                               down: min(max((point.y - safe.minY - size.height / 2) / max(1, safe.height - size.height), 0), 1))
            try? JSONEncoder().encode(self.place).write(to: self.placeFile, options: .atomic)
            self.expand()
        }
    }

    func openSwitcher() {
        guard presentedViewController == nil else { return }
        collapseTimer?.invalidate()
        // A picture of the app as it is now, for its card.
        let appWindow = view.window?.windowScene?.windows.first { $0 !== view.window && !$0.isHidden }
        let picture = appWindow.map { window in UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: false) } }
        let switcher = SwitcherController(running: app, picture: picture, store: store)
        switcher.modalPresentationStyle = .overFullScreen
        switcher.modalTransitionStyle = .crossDissolve
        present(switcher, animated: true)
    }

    override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
        super.dismiss(animated: flag) { [weak self] in
            completion?()
            // Back in the app: the button shows briefly, then gets out of the way again.
            if self?.presentedViewController == nil { self?.expand() }
        }
    }
}

/// The button, and the sliver it shrinks to.
final class ReturnHandle: UIView {
    static let sliver = CGSize(width: 6, height: 48)
    /// The sliver's touch area is wider than what's drawn, so it's easy to hit.
    static let sliverTouch: CGFloat = 22
    var onTap: (() -> Void)?
    var dragging = false
    private(set) var collapsed = false
    static let button: CGFloat = 44
    private let pill = UIView()
    /// Continuum's mark: the image "ContinuumMark" from Continuum's own bundle when it has one (Bundle.main is the
    /// hosted app's here), else the infinity symbol.
    private let icon = UIImageView(image: UIImage(named: "ContinuumMark", in: Bundle(for: ReturnHandle.self), with: nil)
        ?? UIImage(systemName: "infinity"))
    private var right = true

    override init(frame: CGRect) {
        super.init(frame: frame)
        pill.backgroundColor = UIColor.secondarySystemBackground.withAlphaComponent(0.95)
        pill.layer.cornerCurve = .continuous
        pill.layer.shadowColor = UIColor.black.cgColor
        pill.layer.shadowOpacity = 0.18
        pill.layer.shadowRadius = 8
        pill.layer.shadowOffset = CGSize(width: 0, height: 2)
        pill.isUserInteractionEnabled = false
        addSubview(pill)
        icon.tintColor = .label
        icon.contentMode = .scaleAspectFit
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 17, weight: .bold)
        pill.addSubview(icon)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap)))
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = "Continuum"
        accessibilityHint = "Shows Continuum and your hosted apps"
    }
    required init?(coder: NSCoder) { nil }

    @objc func tap() { onTap?() }
    override func accessibilityActivate() -> Bool { onTap?(); return true }

    override var intrinsicContentSize: CGSize {
        collapsed ? CGSize(width: Self.sliverTouch, height: Self.sliver.height + 16) : CGSize(width: Self.button, height: Self.button)
    }

    func setCollapsed(_ value: Bool, right: Bool) {
        collapsed = value
        self.right = right
        invalidateIntrinsicContentSize()
        UIView.animate(withDuration: 0.3, delay: 0, options: [.beginFromCurrentState]) {
            self.icon.alpha = value ? 0 : 1
            self.pill.alpha = value ? 0.35 : 1
            self.pill.backgroundColor = value ? UIColor.label : UIColor.secondarySystemBackground.withAlphaComponent(0.95)
            self.pill.layer.shadowOpacity = value ? 0 : 0.18
            self.setNeedsLayout()
            self.layoutIfNeeded()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if collapsed {
            // Drawn right against the screen edge.
            let x = right ? bounds.maxX - Self.sliver.width - 2 : bounds.minX + 2
            pill.frame = CGRect(x: x, y: (bounds.height - Self.sliver.height) / 2, width: Self.sliver.width, height: Self.sliver.height)
        } else {
            pill.frame = bounds
        }
        pill.layer.cornerRadius = min(pill.bounds.width, pill.bounds.height) / 2
        icon.frame = pill.bounds.insetBy(dx: 11, dy: 11)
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
