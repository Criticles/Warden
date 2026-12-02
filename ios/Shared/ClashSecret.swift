import Foundation
import Security

/// Секрет локального Clash API ядра.
///
/// Зачем: на iOS loopback общий для всех приложений. Без секрета любая установленная
/// программа может прочитать `127.0.0.1:<порт>/connections` (список хостов, куда вы
/// ходите) и переключить сервер через `PUT /proxies/proxy`. Поэтому ядру задаётся
/// случайный секрет, а клиент и расширение ходят к API с `Authorization: Bearer`.
///
/// Секрет один на установку: он лежит в общем контейнере (App Group), иначе приложение
/// и туннель сгенерировали бы разные значения и API отвечал бы 401. В сборке без прав
/// (Throne LC) контейнер — обычный Application Support, но там и потребитель один.
enum ClashSecret {
    private static let fileName = "clash-api.secret"
    private static let lock = NSLock()
    private static var cached: String?

    /// Текущий секрет: читает из контейнера, при отсутствии создаёт новый.
    static var value: String {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let secret = read() ?? create()
        cached = secret
        return secret
    }

    /// Заголовок для запросов к Clash API.
    static var authorization: [String: String] {
        ["Authorization": "Bearer " + value]
    }

    /// Строка запроса для WebSocket: `/traffic?token=…`.
    static var queryToken: String { "token=" + value }

    private static var fileURL: URL? {
        Shared.containerURL?.appendingPathComponent(fileName)
    }

    private static func read() -> String? {
        guard let url = fileURL,
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // 32 байта в hex — 64 символа; всё короче считаем битым файлом и перегенерируем.
        return trimmed.count >= 32 ? trimmed : nil
    }

    private static func create() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let secret: String
        if status == errSecSuccess {
            secret = bytes.map { String(format: "%02x", $0) }.joined()
        } else {
            // Крайний случай: генератор недоступен. UUID тоже подойдёт — важно, чтобы
            // значение нельзя было угадать, а не конкретный формат.
            secret = UUID().uuidString + UUID().uuidString
        }
        if let url = fileURL {
            try? secret.write(to: url, atomically: true, encoding: .utf8)
            // Файл не должен попадать в бэкап iCloud: он относится к этой установке.
            var resource = URLResourceValues()
            resource.isExcludedFromBackup = true
            var mutable = url
            try? mutable.setResourceValues(resource)
        }
        return secret
    }
}
