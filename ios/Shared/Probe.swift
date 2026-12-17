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
    /// Одна проба — одна попытка, как в Throne PC: на всю пробу даётся `timeout`
    /// (по умолчанию 5 с из настроек). Сначала trace `1.1.1.1/cdn-cgi/trace`
    /// (IP, страна), затем Google `8.8.8.8/resolve?name=example.com&type=A`: первый запрос
    /// прогревает соединение, второй даёт RTT; в результат — минимум. Резервные ipinfo/ipwho
    /// убраны: они тянулись до 20 с и только затягивали провал.
    static func viaProxy(port: Int, addressOnly: Bool = false) async -> ProbeResult {
        await viaProxy(port: port, addressOnly: addressOnly, timeout: baseTimeout)
    }

    /// Таймаут одной пробы: «Таймаут проверки» из настроек, по умолчанию 5 с
    /// (как `url_test_timeout_ms` в Throne PC).
    static var baseTimeout: TimeInterval {
        let stored = UserDefaults.standard.integer(forKey: "prefs.testTimeoutSec")
        return TimeInterval(stored > 0 ? min(stored, 60) : 5)
    }

    static func viaProxy(port: Int, addressOnly: Bool, timeout: TimeInterval) async -> ProbeResult {
        let deadline = Date().addingTimeInterval(max(1.5, timeout))
        // Trace (адрес и страна) и Google (RTT) идут по разным хостам и друг от друга
        // не зависят: запускаем их одновременно, а не подряд — каждый холодный TLS
        // стоит ~0.5–0.6 с, и подряд проба тратила их дважды. RTT по-прежнему из
        // Google-замера (прогрев + keep-alive, минимум), trace — только адрес/страна.
        let traceTask = Task { await trace(port: port, timeout: remaining(deadline)) }
        let googleTask = Task { await googleProbe(port: port, deadline: deadline) }
        guard var result = await traceTask.value else {
            googleTask.cancel()
            return ProbeResult(ok: false, error: "нет ответа")
        }
        guard let ms = await googleTask.value else {
            return ProbeResult(ok: false, error: "1.1.1.1 отвечает, но Google не открывается")
        }
        result.millis = ms
        return result
    }

    private static func remaining(_ deadline: Date) -> TimeInterval {
        max(0.7, deadline.timeIntervalSinceNow)
    }

    /// Цель проверки — всегда IP-литерал `https://1.1.1.1/cdn-cgi/trace`, без DNS:
    /// у операторов и в БС домен (www.cloudflare.com) резолвится подменёнными адресами,
    /// и проба гибла с TLS error -1200; Cloudflare отдаёт тот же trace и по адресу.
    static func target(addressOnly _: Bool) -> URL? {
        URL(string: "https://1.1.1.1/cdn-cgi/trace")
    }

    // MARK: - Cloudflare trace

    private static func trace(port: Int, timeout: TimeInterval) async -> ProbeResult? {
        guard let url = target(addressOnly: true) else { return nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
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

    /// Google-цель: DoH JSON `resolve` на IP-литерале 8.8.8.8 — сертификат на адрес
    /// валидный, DNS не нужен, в ответе видно данные (Status/Answer), а не пустота
    /// `generate_204`. По скорости то же самое: прогрев ~0.56–0.61 с, keep-alive
    /// ~137 мс против ~143 мс у generate_204 (замерено). Первый запрос прогревает TLS
    /// (может включать хендшейк), второй идёт по keep-alive; в результат — минимум
    /// (как два запроса в Throne PC).
    static let googleURL = URL(string: "https://8.8.8.8/resolve?name=example.com&type=A")!

    /// Отклик до Google через локальный вход в пределах общего дедлайна пробы.
    /// nil — не прошло (сервер не выпустил трафик).
    static func googleProbe(port: Int, deadline: Date) async -> Int? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = remaining(deadline)
        configuration.timeoutIntervalForResource = remaining(deadline)
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.connectionProxyDictionary = proxySettings(port: port)
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var best: Int?
        for _ in 0..<2 {
            let left = deadline.timeIntervalSinceNow
            guard left > 0.6 else { break }
            let request = URLRequest(url: googleURL, cachePolicy: .reloadIgnoringLocalCacheData,
                                     timeoutInterval: left)
            let clock = Date()
            guard let (data, response) = try? await session.data(for: request),
                  googleAnswerOK(data, response) else {
                return best
            }
            let millis = Int(Date().timeIntervalSince(clock) * 1000)
            if millis > 0 { best = min(best ?? millis, millis) }
        }
        return best
    }

    /// Ответ Google засчитан, только если статус 2xx/3xx и в теле есть поле
    /// `"Status"` из DoH JSON: так 200 от подменного портала или страница-заглушка
    /// не выдаются за живой Google.
    private static func googleAnswerOK(_ data: Data, _ response: URLResponse?) -> Bool {
        guard let status = (response as? HTTPURLResponse)?.statusCode,
              (200..<400).contains(status),
              let text = String(data: data, encoding: .utf8) else { return false }
        return text.contains("\"Status\"")
    }

    /// Отклик до Google для сторожа (как в сборке 368): прогрев + две пробы
    /// по keep-alive, минимум. Сторож намеренно не переводим на новую пробу.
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
        guard let (warmData, warm) = try? await session.data(from: googleURL),
              googleAnswerOK(warmData, warm)
        else { return nil }
        var best: Int?
        for _ in 0..<2 {
            let clock = Date()
            guard let (data, response) = try? await session.data(from: googleURL),
                  googleAnswerOK(data, response)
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

    /// Проба с общим потолком по времени. Внутри одна попытка: trace → Google;
    /// все запросы укладываются в этот же `timeout` (см. viaProxy(timeout:)).
    static func timed(port: Int, timeout: Double, addressOnly: Bool = false) async -> ProbeResult? {
        await withTaskGroup(of: ProbeResult?.self) { group in
            group.addTask {
                await viaProxy(port: port, addressOnly: addressOnly, timeout: timeout)
            }
            group.addTask {
                // Аварийный выход чуть позже дедлайна: запросы внутри уже ограничены
                // оставшимся временем, это только страховка от зависшего сокета.
                try? await Task.sleep(nanoseconds: UInt64((timeout + 1.5) * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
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
