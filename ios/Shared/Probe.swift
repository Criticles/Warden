import Darwin
import Foundation

/// Результат проверки туннеля: не просто «HTTP 200», а с какого адреса и из какой страны
/// нас видит интернет — это и есть ответ на «работает ли сервер».
struct ProbeResult {
    var ok = false
    var ip: String?
    var country: String?
    var countryCode: String?
    var city: String?
    var isp: String?
    var millis: Int?
    var error: String?

    /// Одна фраза на любой провал: подробности — в «Сведениях» и журнале,
    /// в списке пользователю достаточно «Недоступен».
    static let unavailable = "Недоступен"

    /// Замер не дошёл до ответа (отменили, не успел, проба сорвалась): сервер при этом
    /// не признан мёртвым — прежний результат сохраняем, а в строке пишем эту подпись.
    static let failed = "Пинг не удался"

    /// Замер прервали кнопкой «стоп»: сервер не признан мёртвым, просто не успели.
    static let cancelled = "Пинг отменён"

    /// Третья строка строки списка: флаг и страна по-русски (без адреса — он в карточке
    /// активного сервера сверху). nil — значит провал или данных нет.
    var countryLine: String? {
        guard ok else { return nil }
        return Probe.countryName(code: countryCode, fallback: country)
    }

    /// «🇫🇮 FI · 186 мс» — для строки списка: страна кодом, чтобы всё влезало в одну строку.

    /// «IP 1.2.3.4 · 🇩🇪 Германия · Berlin · 412 мс» либо «нет связи: …».
    var summary: String {
        guard ok, let ip else { return "нет связи — \(error ?? "неизвестная ошибка")" }
        var parts = ["IP \(ip)"]
        if let name = Probe.countryName(code: countryCode, fallback: country) {
            parts.append(name)
        }
        if let city, !city.isEmpty {
            parts.append(city)
        }
        if let millis {
            parts.append("\(millis) мс")
        }
        return parts.joined(separator: " · ")
    }
}

/// Проверка выхода в интернет через локальный mixed-инбаунд ядра.
enum Probe {
    /// Основной источник — Cloudflare trace: отдаёт `ip=` и `loc=`, живёт на CDN,
    /// не отвечает 502 и не требует ключей. Резерв — ipinfo.io и ipwho.is, оба по HTTPS:
    /// открытых HTTP-запросов в приложении нет, исключений ATS не требуется.
    ///
    /// `addressOnly` — ходить по IP-литералу `https://1.1.1.1/cdn-cgi/trace`, вообще без DNS.
    /// Нужно для WireGuard: там домен обязан резолвить сам клиент, а системный резолвер на
    /// сетях с фильтрацией отдаёт подменённые адреса (www.cloudflare.com → 198.20.0.6,
    /// адрес чужой сети), и TCP уходит в никуда. С IP-литералом резолвер выключен из схемы,
    /// а Cloudflare отдаёт на нём тот же `ip=`/`loc=`.
    static func viaProxy(port: Int, addressOnly: Bool = false) async -> ProbeResult {
        if var result = await trace(port: port, addressOnly: addressOnly) {
            // Сервер может отвечать на trace к 1.1.1.1 и при этом не пропускать реальный
            // трафик (БС/DPI в РФ: мелкий запрос проскакивает, Google — нет). Поэтому
            // «жив» = пришёл trace И прошёл запрос к Google (IP-литералом, без DNS).
            if !(await googleReachable(port: port)) {
                return ProbeResult(ok: false,
                                   error: "1.1.1.1 отвечает, но Google не открывается")
            }
            // Замер задержки — отдельно: у trace время включает TLS и работу CDN.
            result.millis = await ping(port: port, addressOnly: addressOnly) ?? result.millis
            return result
        }

        var result = await ask("https://ipinfo.io/json", port: port, started: Date())
        if !result.ok {
            let reserve = await ask("https://ipwho.is/?fields=success,ip,country,country_code,city,connection",
                                    port: port, started: Date())
            if reserve.ok { result = reserve }
        }
        // Время этих сервисов — их собственная обработка; задержку меряем отдельно.
        result.millis = await ping(port: port, addressOnly: addressOnly) ?? result.millis
        return result
    }

    /// Цель проверки — всегда IP-литерал `https://1.1.1.1/cdn-cgi/trace`, без DNS:
    /// у операторов и в БС домен (www.cloudflare.com) резолвится подменёнными адресами,
    /// и проба гибла с TLS error -1200; Cloudflare отдаёт тот же trace и по адресу.
    static func target(addressOnly _: Bool) -> URL? {
        URL(string: "https://1.1.1.1/cdn-cgi/trace")
    }

    // MARK: - Cloudflare trace

    private static func trace(port: Int, addressOnly: Bool = false) async -> ProbeResult? {
        guard let url = target(addressOnly: addressOnly) else { return nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.connectionProxyDictionary = proxySettings(port: port)
        let session = URLSession(configuration: configuration)
        // Без invalidate сессия и её соединение с локальным входом жили до выгрузки процесса:
        // на мёртвых серверах такие пробы шли серией и копили память и дескрипторы расширения.
        defer { session.invalidateAndCancel() }
        let clock = Date()
        do {
            let (data, response) = try await session.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let text = String(data: data, encoding: .utf8)
            else { return nil }
            var fields: [String: String] = [:]
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: "=", maxSplits: 1)
                if parts.count == 2 { fields[String(parts[0])] = String(parts[1]) }
            }
            guard let ip = fields["ip"], !ip.isEmpty else { return nil }
            let code = fields["loc"]
            return ProbeResult(ok: true, ip: ip,
                               country: countryName(code: code, fallback: nil),
                               countryCode: code,
                               millis: Int(Date().timeIntervalSince(clock) * 1000))
        } catch {
            return nil
        }
    }

    /// Google-цель: `generate_204` на IP-литерале 8.8.8.8 — сертификат на адрес
    /// валидный, DNS не нужен (в БС и у операторов домен может не резолвиться).
    static let googleURL = URL(string: "https://8.8.8.8/generate_204")!

    /// Только Google: сторожу гео (IP/страна) не нужно — хватает «дошло ли через сервер».
    /// Любой HTTP-ответ 2xx/3xx — канал реально пропускает трафик.
    private static func googleReachable(port: Int, timeout: TimeInterval = 3) async -> Bool {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.connectionProxyDictionary = proxySettings(port: port)
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        do {
            let (_, response) = try await session.data(from: googleURL)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return (200..<400).contains(status)
        } catch {
            return false
        }
    }

    /// Отклик до Google через локальный вход: прогрев, потом две пробы по keep-alive,
    /// результат — минимум. nil — не прошло (сервер не выпустил трафик).
    static func googleRTT(port: Int, timeout: TimeInterval = 4) async -> Int? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.connectionProxyDictionary = proxySettings(port: port)
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        guard let (_, warm) = try? await session.data(from: googleURL),
              let warmStatus = (warm as? HTTPURLResponse)?.statusCode,
              (200..<400).contains(warmStatus)
        else { return nil }
        var best: Int?
        for _ in 0..<2 {
            let clock = Date()
            guard let (_, response) = try? await session.data(from: googleURL),
                  let status = (response as? HTTPURLResponse)?.statusCode,
                  (200..<400).contains(status)
            else { continue }
            let millis = Int(Date().timeIntervalSince(clock) * 1000)
            if millis > 0 { best = min(best ?? millis, millis) }
        }
        return best
    }

    /// Настройки локального прокси для URLSession: адрес, порт и, если включено, авторизация.
    static func proxySettings(port: Int) -> [AnyHashable: Any] {
        // mixed-инбаунд понимает и HTTP CONNECT, и SOCKS5; через HTTP-прокси CFNetwork надёжнее.
        var settings: [AnyHashable: Any] = [
            "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": port,
            "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": port,
        ]
        // Если у локального порта включена авторизация, свои же пробы обязаны её пройти,
        // иначе пинг и проверка выхода начнут получать отказ.
        if let login = proxyLogin, let password = proxyPassword {
            settings["HTTPUser"] = login
            settings["HTTPPassword"] = password
            settings["HTTPSUser"] = login
            settings["HTTPSPassword"] = password
        }
        return settings
    }

    /// Логин и пароль локального прокси из настроек, если авторизация включена.
    private static var proxyLogin: String? { credential(forKey: "prefs.proxyLogin") }
    private static var proxyPassword: String? { credential(forKey: "prefs.proxyPassword") }

    private static func credential(forKey key: String) -> String? {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: "prefs.proxyAuth") else { return nil }
        let value = defaults.string(forKey: key) ?? ""
        return value.isEmpty ? nil : value
    }

    /// Проба с потолком по времени: если профиль мёртв (хендшейк не отвечает),
    /// резервные сервисы внутри тянутся десятками секунд — очередь этого ждать не должна.
    static func timed(port: Int, timeout: Double, addressOnly: Bool = false) async -> ProbeResult? {
        await withTaskGroup(of: ProbeResult?.self) { group in
            group.addTask { await viaProxy(port: port, addressOnly: addressOnly) }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// Пинг как в клиентах: один круг до выхода из туннеля.
    ///
    /// Мерить первым запросом нельзя: в него входит подъём соединения — TCP, TLS,
    /// у VLESS ещё Reality/XHTTP, у WireGuard хендшейк. Отсюда были 900–2300 мс
    /// при реальных ~200. Поэтому сначала прогрев (он и поднимает туннель), а потом
    /// несколько запросов по уже открытому keep-alive соединению: их время и есть
    /// один RTT. Показываем минимум из проб — без случайных всплесков.
    static func ping(port: Int, addressOnly: Bool = false) async -> Int? {
        guard let url = target(addressOnly: addressOnly) else { return nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        // Одно соединение на хост: иначе URLSession откроет второе и мы снова
        // намерим хендшейк вместо задержки.
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.connectionProxyDictionary = proxySettings(port: port)
        let session = URLSession(configuration: configuration)
        // Выход по провалу прогрева раньше оставлял сессию живой — а провал и есть
        // типичный исход для мёртвого сервера.
        defer { session.invalidateAndCancel() }

        // Прогрев: поднимаем туннель и TLS. Его время в замер не входит.
        guard (try? await session.data(from: url)) != nil else { return nil }

        // Четыре пробы вместо трёх: у WireTurn первая после простоя всё ещё может
        // включать пересборку SRTP-сессии, и минимум из четырёх её срезает.
        var best: Int?
        for _ in 0..<4 {
            let clock = Date()
            guard let (data, response) = try? await session.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  !data.isEmpty
            else { continue }
            let millis = Int(Date().timeIntervalSince(clock) * 1000)
            if millis > 0 { best = min(best ?? millis, millis) }
        }
        session.invalidateAndCancel()
        return best
    }

    private static func ask(_ raw: String, port: Int, started: Date) async -> ProbeResult {
        guard let url = URL(string: raw) else {
            return ProbeResult(ok: false, error: "некорректный URL проверки")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        // mixed-инбаунд понимает и HTTP CONNECT, и SOCKS5; через HTTP-прокси CFNetwork надёжнее.
        configuration.connectionProxyDictionary = proxySettings(port: port)
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        do {
            let (data, response) = try await session.data(from: url)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard status == 200,
                  let object = try? JSONSerialization.jsonObject(with: data),
                  let json = object as? [String: Any]
            else {
                return ProbeResult(ok: false, error: "HTTP \(status)")
            }
            let millis = Int(Date().timeIntervalSince(started) * 1000)
            if let ip = json["query"] as? String {
                return ProbeResult(ok: true, ip: ip,
                                   country: json["country"] as? String,
                                   countryCode: json["countryCode"] as? String,
                                   city: json["city"] as? String,
                                   isp: json["isp"] as? String,
                                   millis: millis)
            }
            // ipinfo.io отдаёт код страны в `country`, ipwho.is — в `country_code`;
            // провайдера второй кладёт во вложенный `connection`.
            if let ip = json["ip"] as? String {
                let code = (json["country_code"] as? String) ?? (json["country"] as? String)
                let provider = (json["connection"] as? [String: Any])?["isp"] as? String
                    ?? (json["org"] as? String)
                return ProbeResult(ok: true, ip: ip,
                                   country: json["country"] as? String,
                                   countryCode: code,
                                   city: json["city"] as? String,
                                   isp: provider,
                                   millis: millis)
            }
            return ProbeResult(ok: false, error: "ответ без адреса")
        } catch {
            let ns = error as NSError
            return ProbeResult(ok: false,
                               error: "\(ns.localizedDescription) [\(ns.domain) \(ns.code)]")
        }
    }

    /// Код страны → «🇩🇪 Германия»: имя локализованное, по-русски.
    static func countryName(code: String?, fallback: String?) -> String? {
        guard let code, code.count == 2 else { return fallback }
        let name = Locale(identifier: "ru_RU").localizedString(forRegionCode: code.uppercased()) ?? code
        let flag = self.flag(code)
        return flag.isEmpty ? name : "\(flag) \(name)"
    }

    /// Короткая подпись страны: флаг + ISO-код («🇩🇪 DE»). Нужна там, где важна одна строка.
    static func shortCountry(code: String?) -> String? {
        guard let code, code.count == 2 else { return nil }
        let flag = self.flag(code)
        return flag.isEmpty ? code.uppercased() : "\(flag) \(code.uppercased())"
    }

    /// Код страны → флаг-эмодзи («DE» → 🇩🇪).
    static func flag(_ code: String?) -> String {
        guard let code, code.count == 2 else { return "" }
        let base: UInt32 = 0x1F1E6
        var scalars = String.UnicodeScalarView()
        for character in code.uppercased().unicodeScalars {
            guard let scalar = UnicodeScalar(base + character.value - 65) else { return "" }
            scalars.append(scalar)
        }
        return String(scalars)
    }
}
