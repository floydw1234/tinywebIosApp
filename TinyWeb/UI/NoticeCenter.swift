import UIKit
import UserNotifications

/// Where the phone shows what happened. A test has its own.
@MainActor
protocol NoticeCenter: AnyObject {
    /// iOS asks the person once and remembers what they said.
    func askPermission()
    func show(_ notice: NodeNotice, familyId: String)
    /// What the push itself says, for a family that could not be asked.
    func showUnknown()
    /// Takes down one family's notifications, or with nil the ones that
    /// say only that there is something.
    func clear(familyId: String?) async
}

/// iOS's own notifications.
///
/// Apple shows the push itself, "Something new in TinyWeb", because an
/// app that was swiped away gets no time to say more. When iOS does
/// give the app time, it asks the families' boxes what happened and
/// puts that in the push's place, silently: the push made the sound.
@MainActor
final class SystemNoticeCenter: NSObject, NoticeCenter, UNUserNotificationCenterDelegate {
    nonisolated private static let familyKey = "tw_family"
    private var center: UNUserNotificationCenter { .current() }
    /// The person tapped a notification: one of this family's, or with
    /// nil one that says only that there is something.
    var onTap: ((String?) async -> Void)?

    /// The push that says something happened; it is not a call.
    static func isNotice(_ userInfo: [AnyHashable: Any]) -> Bool {
        userInfo["kind"] as? String == "notice"
    }

    func askPermission() {
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            VoIPPushManager.log.info("Notifications allowed: \(granted, privacy: .public)")
        }
    }

    func show(_ notice: NodeNotice, familyId: String) {
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.text
        content.threadIdentifier = familyId
        content.userInfo = [Self.familyKey: familyId]
        // The same notice twice is one notification.
        center.add(UNNotificationRequest(
            identifier: "notice.\(familyId).\(notice.id)", content: content, trigger: nil))
    }

    func showUnknown() {
        let content = UNMutableNotificationContent()
        content.title = "TinyWeb"
        content.body = "Something new in TinyWeb"
        content.userInfo = ["kind": "notice"]
        center.add(UNNotificationRequest(identifier: "notice.unknown", content: content, trigger: nil))
    }

    func clear(familyId: String?) async {
        let done = await center.deliveredNotifications().map(\.request).filter { request in
            let info = request.content.userInfo
            guard let familyId else { return Self.isNotice(info) }
            return info[Self.familyKey] as? String == familyId
        }
        center.removeDeliveredNotifications(withIdentifiers: done.map(\.identifier))
    }

    /// With the app open, the push says nothing by itself; what the app
    /// found out about a family that is not on screen does show.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let isPush = notification.request.trigger is UNPushNotificationTrigger
        completionHandler(isPush ? [] : [.banner, .list])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let familyId = response.notification.request.content.userInfo[Self.familyKey] as? String
        Task { @MainActor in
            await self.onTap?(familyId)
            completionHandler()
        }
    }
}

/// Owns the phone's model, so that a push can reach it when iOS starts
/// the app in the background with no screen.
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    private(set) lazy var phone = PhoneModel()
    private let notices = SystemNoticeCenter()

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        notices.onTap = { [weak self] familyId in await self?.phone.openNotice(familyId: familyId) }
        UNUserNotificationCenter.current().delegate = notices
        phone.noticeCenter = notices
        application.registerForRemoteNotifications()
        return true
    }

    func application(
        _ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        phone.noticeTokenUpdated(PushWake.tokenHex(deviceToken))
    }

    func application(
        _ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        VoIPPushManager.log.error("No notification token: \(error.localizedDescription, privacy: .public)")
    }

    func application(
        _ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        guard SystemNoticeCenter.isNotice(userInfo) else { return completionHandler(.noData) }
        Task { @MainActor in
            await phone.handleNotice()
            completionHandler(.newData)
        }
    }
}
