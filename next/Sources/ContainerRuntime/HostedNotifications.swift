// Reminders (local notifications) of hosted apps. They all go through Continuum's one notification center, so
// each reminder a hosted app schedules is tagged with the app's id: an app sees, changes and cancels only its own,
// removing an app cancels its own, and a tap reaches the app that scheduled it.

import Foundation
import ContainerEngine
#if canImport(UserNotifications) && canImport(UIKit)
import ObjectiveC
import UIKit
import UserNotifications
#endif

public enum HostedNotifications {
    /// The tag: which hosted app a reminder belongs to. Untagged reminders are Continuum's own.
    public static let ownerKey = "org.continuum.hosted"

    public static func owner(_ userInfo: [AnyHashable: Any]) -> UUID? { (userInfo[ownerKey] as? String).flatMap(UUID.init) }

    /// Where a tapped reminder goes, when `running` is the hosted app on screen (nil: Continuum's own screens).
    public enum Route: Equatable { case runningApp, continuum, offer(UUID) }

    public static func route(_ userInfo: [AnyHashable: Any], running: UUID?) -> Route {
        guard let owner = owner(userInfo) else { return .continuum }
        return owner == running ? .runningApp : .offer(owner)
    }

    /// Only the reminders of `id` (for an app's own view of them).
    public static func own<T>(_ items: [T], of id: UUID, userInfo: (T) -> [AnyHashable: Any]) -> [T] {
        items.filter { owner(userInfo($0)) == id }
    }

    #if canImport(UserNotifications) && canImport(UIKit)
    /// Cancels an app's scheduled reminders and clears those it has showing. Called in Continuum, not a hosted app.
    /// Returns once they're gone.
    public static func removeAll(of id: UUID, center: UNUserNotificationCenter = .current()) {
        remove(center: center) { $0 == id }
    }

    /// Cancels reminders of hosted apps that are no longer there (say, Continuum stopped while one was removed).
    public static func removeLeftovers(keeping apps: Set<UUID>, center: UNUserNotificationCenter = .current()) {
        remove(center: center) { !apps.contains($0) }
    }

    static func remove(center: UNUserNotificationCenter, where chosen: @escaping @Sendable (UUID) -> Bool) {
        let done = DispatchGroup()
        done.enter()
        center.getPendingNotificationRequests { requests in
            center.removePendingNotificationRequests(withIdentifiers: requests.filter { owner($0.content.userInfo).map(chosen) ?? false }.map(\.identifier))
            done.leave()
        }
        done.enter()
        center.getDeliveredNotifications { shown in
            center.removeDeliveredNotifications(withIdentifiers: shown.filter { owner($0.request.content.userInfo).map(chosen) ?? false }.map(\.request.identifier))
            done.leave()
        }
        _ = done.wait(timeout: .now() + 5)
    }

    /// Passes taps and reminders arriving while the hosted app runs to its own delegate when they're its own;
    /// others are shown as usual, and a tap on another app's offers to switch to it.
    final class Relay: NSObject, UNUserNotificationCenterDelegate {
        let app: UUID
        let offer: (UUID) -> Void
        weak var inner: UNUserNotificationCenterDelegate?
        init(app: UUID, offer: @escaping (UUID) -> Void) { self.app = app; self.offer = offer }

        func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                    withCompletionHandler completion: @escaping (UNNotificationPresentationOptions) -> Void) {
            if route(notification.request.content.userInfo, running: app) == .runningApp {
                if let inner, inner.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:willPresent:withCompletionHandler:))) {
                    inner.userNotificationCenter?(center, willPresent: notification, withCompletionHandler: completion)
                } else { completion([]) }  // as for an app without a delegate
            } else { completion([.banner, .list, .sound]) }
        }

        func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                    withCompletionHandler completion: @escaping () -> Void) {
            switch route(response.notification.request.content.userInfo, running: app) {
            case .runningApp:
                if let inner, inner.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:didReceive:withCompletionHandler:))) {
                    inner.userNotificationCenter?(center, didReceive: response, withCompletionHandler: completion)
                } else { completion() }
            case .offer(let other): completion(); DispatchQueue.main.async { self.offer(other) }
            case .continuum: completion()
            }
        }

        func userNotificationCenter(_ center: UNUserNotificationCenter, openSettingsFor notification: UNNotification?) {
            inner?.userNotificationCenter?(center, openSettingsFor: notification)
        }
    }

    nonisolated(unsafe) static var relay: Relay?

    /// In the hosted app's process, before its code runs (and before Bundle.main becomes the app's, so the center
    /// is Continuum's).
    static func confine(app id: UUID, offer: @escaping (UUID) -> Void) {
        let center = UNUserNotificationCenter.current()
        let tag = id.uuidString
        let relay = Relay(app: id, offer: offer)
        Self.relay = relay
        let cls: AnyClass = UNUserNotificationCenter.self

        func replace<Block>(_ name: String, _ make: (IMP) -> Block) {
            guard let method = class_getInstanceMethod(cls, NSSelectorFromString(name)) else { return }
            method_setImplementation(method, imp_implementationWithBlock(make(method_getImplementation(method))))
        }
        typealias Handler = @convention(block) ([AnyObject]) -> Void

        // Scheduling: the same reminder, tagged.
        replace("addNotificationRequest:withCompletionHandler:") { imp -> @convention(block) (AnyObject, UNNotificationRequest, AnyObject?) -> Void in
            typealias Add = @convention(c) (AnyObject, Selector, UNNotificationRequest, AnyObject?) -> Void
            let original = unsafeBitCast(imp, to: Add.self)
            return { receiver, request, handler in
                let content = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
                var info = content.userInfo; info[ownerKey] = tag; content.userInfo = info
                let tagged = UNNotificationRequest(identifier: request.identifier, content: content, trigger: request.trigger)
                original(receiver, NSSelectorFromString("addNotificationRequest:withCompletionHandler:"), tagged, handler)
            }
        }
        // Looking: only its own.
        for (name, info) in [("getPendingNotificationRequestsWithCompletionHandler:", { (o: AnyObject) in (o as? UNNotificationRequest)?.content.userInfo ?? [:] }),
                             ("getDeliveredNotificationsWithCompletionHandler:", { (o: AnyObject) in (o as? UNNotification)?.request.content.userInfo ?? [:] })] {
            replace(name) { imp -> @convention(block) (AnyObject, @escaping Handler) -> Void in
                typealias Get = @convention(c) (AnyObject, Selector, @escaping Handler) -> Void
                let original = unsafeBitCast(imp, to: Get.self)
                return { receiver, handler in
                    original(receiver, NSSelectorFromString(name)) { items in handler(own(items, of: id, userInfo: info)) }
                }
            }
        }
        // Cancelling: only its own, by name or all of them.
        let ownIdentifiers: (@escaping (Set<String>, Set<String>) -> Void) -> Void = { done in
            center.getPendingNotificationRequests { pending in
                center.getDeliveredNotifications { shown in done(Set(pending.map(\.identifier)), Set(shown.map(\.request.identifier))) }
            }
        }
        for (name, pending) in [("removePendingNotificationRequestsWithIdentifiers:", true), ("removeDeliveredNotificationsWithIdentifiers:", false)] {
            replace(name) { imp -> @convention(block) (AnyObject, [String]) -> Void in
                typealias Remove = @convention(c) (AnyObject, Selector, [String]) -> Void
                let original = unsafeBitCast(imp, to: Remove.self)
                return { receiver, identifiers in
                    ownIdentifiers { ownPending, ownShown in
                        let mine = Set(identifiers).intersection(pending ? ownPending : ownShown)
                        if !mine.isEmpty { original(receiver, NSSelectorFromString(name), Array(mine)) }
                    }
                }
            }
        }
        for (name, pending) in [("removeAllPendingNotificationRequests", true), ("removeAllDeliveredNotifications", false)] {
            replace(name) { _ -> @convention(block) (AnyObject) -> Void in
                return { receiver in
                    ownIdentifiers { ownPending, ownShown in
                        let mine = Array(pending ? ownPending : ownShown)
                        guard !mine.isEmpty else { return }
                        if pending { (receiver as? UNUserNotificationCenter)?.removePendingNotificationRequests(withIdentifiers: mine) }
                        else { (receiver as? UNUserNotificationCenter)?.removeDeliveredNotifications(withIdentifiers: mine) }
                    }
                }
            }
        }
        // Its delegate sits behind the relay.
        var originalSet: (@convention(c) (AnyObject, Selector, AnyObject?) -> Void)?
        replace("setDelegate:") { imp -> @convention(block) (AnyObject, AnyObject?) -> Void in
            typealias Set = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
            let original = unsafeBitCast(imp, to: Set.self)
            originalSet = original
            return { receiver, delegate in
                relay.inner = delegate as? UNUserNotificationCenterDelegate
                original(receiver, NSSelectorFromString("setDelegate:"), relay)
            }
        }
        originalSet?(center, NSSelectorFromString("setDelegate:"), relay)
    }
    #endif
}
