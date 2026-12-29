import UIKit
import NetworkExtension
import UserNotifications
import SwiftUI

/// Уведомления с действием: «вернуться на свой сервер» одним тапом.
///
/// Расширение замечает, что сервер, с которого сторож ушёл (или сервер выше по
/// приоритету), снова отвечает, и предлагает вернуться. Кнопка «Вернуться» работает
/// без выхода приложения на экран: если приложение не на переднем плане, оно
/// просыпается в фоне и само шлёт расширению команду `switch`.
final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate, ObservableObject {
    static let shared = NotificationRouter()

    /// Категория баннера с кнопкой возврата.
    static let switchCategory = "warden.switch"
    static let switchAction = "warden.switch.return"

    /// Тег сервера, на который просят вернуться (когда приложение на экране).
    @Published var pendingTag: String?

    /// Регистрируем категорию и забираем делегат себе.
    func prepare() {
        // Без .foreground: кнопка не поднимает приложение на экран — возврат
        // выполняется в фоне, интерфейс не мелькает.
        let action = UNNotificationAction(identifier: Self.switchAction,
                                          title: "Вернуться",
                                          options: [])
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
            Task { @MainActor in
                if UIApplication.shared.applicationState == .active {
                    // Приложение на экране — переключит обычный путь через интерфейс.
                    self.pendingTag = tag
                } else {
                    // Кнопка нажата в фоне: на экран не выходим, шлём расширению команду.
                    await Self.switchInBackground(tag: tag)
                }
            }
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

    /// Переключение выхода по кнопке из баннера, когда приложение не на экране:
    /// сами находим сессию расширения и отправляем ей ту же команду `switch`,
    /// что и при тапе по серверу в списке.
    private static func switchInBackground(tag: String) async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            guard let session = managers.compactMap({ $0.connection as? NETunnelProviderSession }).first else {
                TunnelLog.write("уведомление: кнопка «Вернуться» — туннель не найден")
                return
            }
            guard let data = try? JSONSerialization.data(withJSONObject: ["cmd": "switch", "tag": tag]) else { return }
            let reply = await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
                let lock = NSLock()
                var finished = false
                func finish(_ value: Data?) {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !finished else { return }
                    finished = true
                    continuation.resume(returning: value)
                }
                do {
                    try session.sendProviderMessage(data) { finish($0) }
                } catch {
                    finish(nil)
                }
                // Расширение могло не ответить: не держим задачу бесконечно.
                DispatchQueue.global().asyncAfter(deadline: .now() + 10) { finish(nil) }
            }
            var ok = false
            if let reply,
               let any = try? JSONSerialization.jsonObject(with: reply),
               let object = any as? [String: Any],
               let value = object["ok"] as? Bool {
                ok = value
            }
            TunnelLog.write("уведомление: кнопка «Вернуться» на \(tag) — \(ok ? "переключено" : "не удалось")")
        } catch {
            TunnelLog.write("уведомление: кнопка «Вернуться» — ошибка: \(error.localizedDescription)")
        }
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
        // Панель навигации — непрозрачная. Иначе при прокрутке списка под неё
        // iOS накладывает материал-размытие, и шапка выглядит полупрозрачной.
        let appearance = UINavigationBarAppearance()
        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = .systemBackground
        appearance.shadowColor = .clear
        UINavigationBar.appearance().standardAppearance = appearance
        UINavigationBar.appearance().compactAppearance = appearance
        UINavigationBar.appearance().scrollEdgeAppearance = appearance
        UINavigationBar.appearance().compactScrollEdgeAppearance = appearance
        return true
    }
}
