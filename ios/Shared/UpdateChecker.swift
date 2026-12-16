import Foundation
import SwiftUI
import UserNotifications

/// Проверка обновлений: сборка выкладывается в TestFlight, номер CI публикует
/// в ветку `meta` — приложение сравнивает его со своим `CFBundleVersion`.
@MainActor
final class UpdateChecker: ObservableObject {
    /// Номер последней сборки, выложенной в TestFlight.
    ///
    /// Спросить об этом у Apple нельзя: публичного API у TestFlight нет, `itms-beta`
    /// ничего не отдаёт. Поэтому CI после загрузки публикует номер в ветку `meta`,
    /// а приложение сравнивает его со своим `CFBundleVersion`.
    @Published private(set) var newBuild: Int?

    private let metaURL = URL(string: "https://raw.githubusercontent.com/Criticles/warden/meta/latest.json")!

    func checkBuild() async {
        guard let (data, response) = try? await URLSession.shared.data(from: metaURL),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let remote = root["build"] as? Int
        else { return }
        let current = Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0
        newBuild = remote > current ? remote : nil
        // Напоминание о новой сборке — локальным уведомлением: на вкладке «Настройки»
        // вечно не заглядывать. Одно уведомление на сборку: номер запоминаем на диске.
        if let build = newBuild,
           UserDefaults.standard.integer(forKey: "updates.notifiedBuild") != build {
            UserDefaults.standard.set(build, forKey: "updates.notifiedBuild")
            await notifyNewBuild(build)
        }
    }

    /// Локальное уведомление «Доступно обновление». Тап открывает TestFlight.
    private func notifyNewBuild(_ build: Int) async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized
                || settings.authorizationStatus == .provisional else { return }
        let content = UNMutableNotificationContent()
        content.title = "Warden"
        content.body = "Доступно обновление · сборка \(build). Открыть TestFlight и обновить."
        content.sound = .default
        // Тап по баннеру открывает TestFlight — как кнопка в «Настройках».
        content.userInfo = ["open": "testflight"]
        let request = UNNotificationRequest(
            identifier: "updates.build.\(build)",
            content: content,
            trigger: nil)  // сразу
        try? await center.add(request)
    }



    /// Установленная версия: «0.1.0 (42)».
    static var currentVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "0"
        let build = info?["CFBundleVersion"] as? String ?? "0"
        return short + " (" + build + ")"
    }


    /// «v0.2.0» новее «0.1.0 (42)»: сравниваем числа, префикс v и скобки игнорируем.
    static func isNewer(_ tag: String, than current: String) -> Bool {
        let left = numbers(tag)
        let right = numbers(current)
        guard !left.isEmpty else { return false }
        for index in 0..<max(left.count, right.count) {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            if a != b { return a > b }
        }
        return false
    }

    private static func numbers(_ text: String) -> [Int] {
        text.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
    }
}
