import Foundation
import Darwin

/// Страна и IP сервера по его адресу — без подключения через сам сервер.
///
/// Проба «через сервер» отдаёт выходной IP и страну, но требует ядра. Для простого
/// TCP-замера достаточно знать, где стоит сам сервер: резолвим имя и спрашиваем
/// геолокацию у ipinfo.io. Результат кэшируется — адрес сервера меняется редко.
enum ServerGeo {
    struct Entry: Codable {
        var ip: String
        var country: String?
        var code: String?
    }

    private static let key = "server.geo.cache"
    private static var defaults: UserDefaults { .standard }

    static func cached(for host: String) -> Entry? {
        load()[host.lowercased()]
    }

    /// Страна и IP сервера: из кэша, иначе резолв + запрос к ipinfo.
    static func entry(for host: String) async -> Entry? {
        let key = host.lowercased()
        if let hit = cached(for: key) { return hit }
        guard let ip = resolve(host) else { return nil }
        var entry = Entry(ip: ip, country: nil, code: nil)
        if let answer = await ask(ip: ip) {
            entry.country = answer.0
            entry.code = answer.1
        }
        var all = load()
        all[key] = entry
        if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: self.key) }
        return entry
    }

    /// IPv4/IPv6 сервера через системный резолвер (он идёт мимо туннеля для домена сервера).
    static func resolve(_ host: String) -> String? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let head = result else { return nil }
        defer { freeaddrinfo(head) }
        var pointer: UnsafeMutablePointer<addrinfo>? = head
        while let current = pointer {
            defer { pointer = current.pointee.ai_next }
            guard let address = current.pointee.ai_addr else { continue }
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, current.pointee.ai_addrlen, &buffer, socklen_t(buffer.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                let text = String(cString: buffer)
                if !text.isEmpty { return text }
            }
        }
        return nil
    }

    /// Страна по IP: имя и код. Резерв — ipwho.is.
    private static func ask(ip: String) async -> (String?, String?)? {
        if let json = await get("https://ipinfo.io/\(ip)/json") {
            let code = json["country"] as? String
            let city = json["city"] as? String
            if let name = Probe.countryName(code: code, fallback: nil) { return (name, code) }
            if let city { return (city, code) }
        }
        if let json = await get("https://ipwho.is/\(ip)?fields=success,country,country_code") {
            let code = json["country_code"] as? String
            return (json["country"] as? String, code)
        }
        return nil
    }

    private static func get(_ url: String) async -> [String: Any]? {
        guard let url = URL(string: url) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func load() -> [String: Entry] {
        guard let data = defaults.data(forKey: key),
              let all = try? JSONDecoder().decode([String: Entry].self, from: data)
        else { return [:] }
        return all
    }
}
