import Foundation

/// Скачивание с лимитом объёма. Сервер может отдать сколько угодно байт —
/// приложение не обязано это глотать: поломанный или злонамеренный ответ
/// иначе убил бы процесс памятью (лимит расширения ≈ 40 МБ).
///
/// Реализация через `download(for:)`: ответ пишется на диск, память не растёт.
/// Перебор лимита — понятная ошибка с размером и порогом.
enum DownloadLimit {
    struct TooLarge: LocalizedError {
        let size: Int
        let limit: Int
        var errorDescription: String? {
            "файл слишком большой: " + String(size / 1_000_000) + " МБ (лимит "
                + String(limit / 1_000_000) + " МБ)"
        }
    }

    static func data(for request: URLRequest,
                     limit: Int = 25_000_000) async throws -> (Data, URLResponse?) {
        let (file, response) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: file) }
        let attrs = try? FileManager.default.attributesOfItem(atPath: file.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        guard size <= limit else { throw TooLarge(size: size, limit: limit) }
        return (try Data(contentsOf: file), response)
    }
}
