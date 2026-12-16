import UIKit
import UserNotifications
import SwiftUI

/// Уведомления с действием: «вернуться на свой сервер» одним тапом.
///
/// Расширение замечает, что сервер, с которого сторож ушёл, снова отвечает,
/// и предлагает вернуться. Кнопка в баннере отправляет команду приложению —
/// само расширение сервер не меняет, чтобы решение оставалось за пользователем.
final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate, ObservableObject {
    static let shared = NotificationRouter()

    /// Категория баннера с кнопкой возврата.
    static let switchCategory = "warden.switch"
    static let switchAction = "warden.switch.return"

    /// Тег сервера, на который просят вернуться.
    @Published var pendingTag: String?

    /// Регистрируем категорию и забираем делегат себе.
    func prepare() {
        let action = UNNotificationAction(identifier: Self.switchAction,
                                          title: "Вернуться",
                                          options: [.foreground])
        let category = UNNotificationCategory(identifier: Self.switchCategory,
                                              actions: [action],
                                              intentIdentifiers: [],
                                              options: [])
        let center = UNUserNotificationCenter.current()
        center.setNotificationCategories([category])
        center.delegate = self
    }

    /// Пользователь нажал кнопку «Вернуться» в баннере.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        if response.actionIdentifier == Self.switchAction,
           let tag = info["tag"] as? String, !tag.isEmpty {
            Task { @MainActor in self.pendingTag = tag }
        }
        // Тап по уведомлению «Доступно обновление» открывает TestFlight, как кнопка
        // «Открыть TestFlight и обновить» в «Настройках».
        if (info["open"] as? String) == "testflight",
           response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            Task { @MainActor in
                if let url = URL(string: "itms-beta://") { UIApplication.shared.open(url) }
            }
        }
        completionHandler()
    }

    /// Баннер приходит и когда приложение открыто — показываем его тоже.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

/// Точка входа UIKit нужна только чтобы назначить делегата уведомлений.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        NotificationRouter.shared.prepare()
        return true
    }
}
