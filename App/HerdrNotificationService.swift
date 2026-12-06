import Foundation
import ShhCore
import UserNotifications

/// Production `UNUserNotificationCenter` notification deliverer for Herdr agent state transitions.
///
/// Requests authorization only when notifications are enabled and still undetermined, presents
/// banners while the app is in foreground, and routes notification taps back to `AppContainer`.
final class UNHerdrNotificationDeliverer: NSObject, HerdrNotificationDelivering,
    UNUserNotificationCenterDelegate, @unchecked Sendable
{
    private let center: UNUserNotificationCenter
    private let lock = NSLock()
    private var tapHandler: (@MainActor @Sendable (HerdrNotificationKey) -> Void)?
    private var pendingTapTarget: HerdrNotificationKey?
    private var trackedIdentifiersBySession: [UUID: Set<String>] = [:]

    init(center: UNUserNotificationCenter = .current()) {
        self.center = center
        super.init()
        center.delegate = self
    }

    static func makeNotificationContent(for event: HerdrNotificationEvent)
        -> UNMutableNotificationContent
    {
        let content = UNMutableNotificationContent()
        content.title = event.title
        content.body = event.body
        content.sound = .default
        content.userInfo = event.key.userInfo
        return content
    }

    static func makeNotificationRequest(for event: HerdrNotificationEvent) -> UNNotificationRequest
    {
        UNNotificationRequest(
            identifier: event.id,
            content: makeNotificationContent(for: event),
            trigger: nil
        )
    }

    func authorizationStatus() async -> HerdrNotificationAuthorizationStatus {
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined:
            return .notDetermined
        case .denied:
            return .denied
        case .authorized:
            return .authorized
        case .provisional:
            return .provisional
        case .ephemeral:
            return .provisional
        @unknown default:
            return .denied
        }
    }

    @discardableResult
    func requestAuthorizationIfNeeded() async -> HerdrNotificationAuthorizationStatus {
        let current = await authorizationStatus()
        guard current == .notDetermined else { return current }
        _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        return await authorizationStatus()
    }

    func deliver(_ event: HerdrNotificationEvent) async {
        let status = await requestAuthorizationIfNeeded()
        guard status.isAuthorized else { return }
        let request = Self.makeNotificationRequest(for: event)
        lock.withLock {
            _ = trackedIdentifiersBySession[event.key.sessionID, default: []].insert(
                request.identifier
            )
        }
        try? await center.add(request)
    }

    func removeDeliveredNotifications(forSessionID sessionID: UUID) async {
        let identifiers: [String] = lock.withLock {
            let stored = trackedIdentifiersBySession.removeValue(forKey: sessionID) ?? []
            return Array(stored)
        }
        guard !identifiers.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    func setTapHandler(_ handler: @escaping @MainActor @Sendable (HerdrNotificationKey) -> Void) {
        let pending: HerdrNotificationKey? = lock.withLock {
            self.tapHandler = handler
            let target = self.pendingTapTarget
            self.pendingTapTarget = nil
            return target
        }
        if let pending {
            Task { @MainActor in
                handler(pending)
            }
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler:
            @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        if let key = HerdrNotificationKey(userInfo: userInfo) {
            let handler: (@MainActor @Sendable (HerdrNotificationKey) -> Void)? = lock.withLock {
                if let existing = tapHandler {
                    return existing
                }
                pendingTapTarget = key
                return nil
            }
            if let handler {
                Task { @MainActor in
                    handler(key)
                }
            }
        }
        completionHandler()
    }
}
