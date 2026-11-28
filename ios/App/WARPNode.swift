import Foundation

/// Узел выхода WARP: Cloudflare отдаёт его в `cdn-cgi/trace` строкой `colo=`.
/// Запрос идёт через локальный SOCKS-порт ядра — иначе (например, в LiveContainer)
/// он уходит мимо туннеля и показывает узел провайдера, а не Cloudflare.
enum WARPNode {
    /// Узлы, с которых YouTube и Discord доступны без местных блокировок.
    static let preferred = ["NRT", "KIX", "HKG", "SIN", "ICN", "TPE", "SEL", "TPE"]
    /// Узлы, где те же сервисы режутся локально: туда садиться бессмысленно.
    static let avoid = ["DME", "SVO", "LED", "KJA", "OVB", "PEK", "PVG", "CAN", "SZX", "SHA"]

    struct Result {
        let colo: String
        let ip: String
    }

    static func city(_ colo: String) -> String {
        switch colo.uppercased() {
        case "NRT": return "Токио"
        case "KIX": return "Осака"
        case "HKG": return "Гонконг"
        case "SIN": return "Сингапур"
        case "ICN": return "Сеул"
        case "TPE": return "Тайбэй"
        case "SEL": return "Сеул"
        case "DME": return "Москва"
        case "SVO": return "Москва"
        case "LED": return "Санкт-Петербург"
        case "KJA": return "Красноярск"
        case "OVB": return "Новосибирск"
        case "PEK": return "Пекин"
        case "PVG", "SHA": return "Шанхай"
        case "CAN": return "Гуанчжоу"
        case "SZX": return "Шэньчжэнь"
        case "FRA": return "Франкфурт"
        case "AMS": return "Амстердам"
        case "HEL": return "Хельсинки"
        default: return colo
        }
    }

    /// Читает узел через SOCKS-порт ядра. Возвращает nil, если связи нет.
    static func fetch(port: Int) async -> Result? {
        guard let url = URL(string: "https://1.1.1.1/cdn-cgi/trace") else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 10
        config.connectionProxyDictionary = [
            "SOCKSEnable": 1,
            "SOCKSProxy": "127.0.0.1",
            "SOCKSPort": port,
        ]
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, _) = try await session.data(from: url)
            guard let text = String(data: data, encoding: .utf8) else { return nil }
            var colo = ""
            var ip = ""
            for line in text.split(separator: "\n") {
                if line.hasPrefix("colo=") { colo = String(line.dropFirst(5)) }
                if line.hasPrefix("ip=") { ip = String(line.dropFirst(3)) }
            }
            guard !colo.isEmpty else { return nil }
            return Result(colo: colo, ip: ip)
        } catch {
            return nil
        }
    }

    /// Подходит ли узел: не в стоп-листе. Если узел неизвестен — считаем подходящим.
    static func isUsable(_ colo: String) -> Bool {
        !avoid.contains(colo.uppercased())
    }
}
