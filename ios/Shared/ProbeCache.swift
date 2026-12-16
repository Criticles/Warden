import Foundation

/// Последний удачный замер сервера — переживает перезапуск приложения.
///
/// Замеры живут только в памяти. После возврата в приложение (или его убийства
/// системой) карточка активного сервера показывала голое «подключено»: страна,
/// выходной IP и пинг исчезали до следующей проверки. Кэш возвращает их сразу,
/// с пометкой, насколько давно они сняты.
enum ProbeCache {
    struct Entry: Codable {
        var ip: String?
        var country: String?
        var countryCode: String?
        var millis: Int?
        var at = Date()
    }

    private static let key = "probe.cache.last"
    private static var defaults: UserDefaults { .standard }
    /// Разобранный кэш в памяти: иначе каждый rowsByID/aliveCount заново декодировал
    /// JSON на каждый сервер — на 25 серверах это сотни декодирований за отрисовку
    /// и список заметно подвисал во время «Пинг всех».
    private static var memo: [String: Entry]?

    static func store(_ id: UUID, result: ProbeResult) {
        guard result.ok else { return }
        var all = load()
        var entry = Entry()
        entry.ip = result.ip
        entry.country = result.country
        entry.countryCode = result.countryCode
        entry.millis = result.millis
        entry.at = Date()
        all[id.uuidString] = entry
        save(all)
    }

    private static func save(_ all: [String: Entry]) {
        memo = all
        if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: key) }
    }

    static func entry(for id: UUID) -> Entry? {
        load()[id.uuidString]
    }

    /// Убрать замеры перед новой серией «Пинг все»: старые цифры не должны
    /// возвращаться в список из кэша, пока серверы не перемеряны.
    static func remove(ids: [UUID]) {
        guard !ids.isEmpty else { return }
        var all = load()
        for id in ids { all.removeValue(forKey: id.uuidString) }
        save(all)
    }

    /// Тот же результат в том виде, в каком его ждёт интерфейс.
    static func result(for id: UUID) -> ProbeResult? {
        guard let entry = entry(for: id) else { return nil }
        var result = ProbeResult()
        result.ok = true
        result.ip = entry.ip
        result.country = entry.country
        result.countryCode = entry.countryCode
        result.millis = entry.millis
        return result
    }

    /// Сколько минут назад снят замер.
    static func ageMinutes(for id: UUID) -> Int? {
        guard let entry = entry(for: id) else { return nil }
        return max(0, Int(Date().timeIntervalSince(entry.at) / 60))
    }

    private static func load() -> [String: Entry] {
        if let memo { return memo }
        guard let data = defaults.data(forKey: key),
              let all = try? JSONDecoder().decode([String: Entry].self, from: data)
        else {
            memo = [:]
            return [:]
        }
        memo = all
        return all
    }
}
