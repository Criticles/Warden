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
        guard ok else { return "нет связи — \(error ?? "неизвестная ошибка")" }
        var parts: [String] = []
        if let ip { parts.append("IP \(ip)") } else { parts.append("IP не определён") }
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

/// Итог проверки передачи: пришёл ли весь проверочный объём и отклик по уже
/// установленному соединению (это и есть «пинг»).
struct TransferResult {
    var ok = false
    var millis: Int?
    var received = 0
    var expected = 0
    var error: String?
}

/// Срез потока для «Замера канала»: сколько байт пришло к этому моменту (мс от старта).
struct ChannelSample: Codable {
    var ms: Int
    var bytes: Int
}

/// Один шаг лестницы «Замера канала»: скачиваем `sizeKiB` КиБ одним запросом через сервер.
struct ChannelStep: Codable {
    var sizeKiB: Int
    var ok = false
    var received = 0
    var millis: Int?
    var ttfb: Int?
    var error: String?
    /// Как шёл поток (каждые 250 мс) — видно, рвётся по объёму или падает скорость со временем.
    var samples: [ChannelSample] = []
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
    /// (по умолчанию 5 с из настроек). Успех — пришёл весь проверочный объём
    /// (`transfer`, «Объём проверки» с Cloudflare speed, по умолчанию 64 КиБ за 4 с);
    /// параллельно идёт trace `1.1.1.1/cdn-cgi/trace`
    /// ради IP и страны, но его провал не делает сервер «Недоступным»: без гео
    /// строка просто покажет пинг. Резервные ipinfo/ipwho убраны: они тянулись
    /// до 20 с и только затягивали провал.
    static func viaProxy(port: Int, addressOnly: Bool = false) async -> ProbeResult {
        await viaProxy(port: port, addressOnly: addressOnly, timeout: baseTimeout)
    }

    /// Таймаут одной пробы: «Таймаут проверки» из настроек, по умолчанию 5 с
    /// (как `url_test_timeout_ms` в Throne PC).
    static var baseTimeout: TimeInterval {
        let stored = UserDefaults.standard.integer(forKey: "prefs.testTimeoutSec")
        return TimeInterval(stored > 0 ? min(stored, 60) : 5)
    }

    /// Физический выход сейчас сотовая сеть (pdp_ip*)? Тогда проверка — передачей
    /// «Объёма проверки» (64 КиБ; в БС короткие ответы проходят, а передача нет). Wi-Fi (en0) и кабель —
    /// прежняя лёгкая проба: только trace 1.1.1.1, без пакетов трафика.
    static var onCellular: Bool {
        (InterfaceList.physicalName() ?? "").hasPrefix("pdp_ip")
    }

    /// Настройка «Проверка передачей» (настройки → «Пинг и скорость»). Выключено —
    /// и на сотовой проба идёт прежней лёгкой: один trace 1.1.1.1, без загрузки.
    /// Расширение настройку не видит: оно получает её метой (`TunnelMeta.probeTransfer`).
    static var transferEnabled: Bool {
        UserDefaults.standard.object(forKey: "prefs.probeTransfer") as? Bool ?? true
    }

    static func viaProxy(port: Int, addressOnly: Bool, timeout: TimeInterval) async -> ProbeResult {
        // Wi-Fi (и кабель): прежняя лёгкая проба — только trace 1.1.1.1, без пакетов трафика.
        // Проверка передачей — только на сотовой (БС): там короткие ответы проходят,
        // а сама передача нет, и её нужно подтверждать объёмом.
        guard onCellular, Self.transferEnabled else {
            return await viaProxyQuick(port: port, addressOnly: addressOnly, timeout: timeout)
        }
        // На передачу — «Время проверки» после первого байта, одинаковое для всех
        // серверов; надбавка окна (хендшейк эндпоинта/Turnable) — только на установку
        // соединения. Trace идёт параллельно в пределах всего окна: гео не должно
        // отнимать время у передачи.
        let setup = setupMargin(window: timeout)
        let deadline = Date().addingTimeInterval(window(timeout))
        // Гео (IP и страна) — только для ручного пинга: сторож зовёт transfer напрямую,
        // без trace. Trace и загрузка идут одновременно: холодный TLS у каждого свой,
        // а друг от друга они не зависят.
        let traceTask = Task { await trace(port: port, timeout: remaining(deadline)) }
        let moved = await transfer(port: port, timeout: transferTimeout, setup: setup)
        guard moved.ok else {
            traceTask.cancel()
            var failed = ProbeResult(ok: false, error: moved.error ?? "нет ответа")
            failed.millis = moved.millis
            return failed
        }
        // Сервер передал данные — он доступен. Trace мог не пройти (Cloudflare
        // недоступен через этот сервер) — тогда пинг без IP и страны, не отказ.
        let geo = await traceTask.value
        var result = geo ?? ProbeResult()
        result.ok = true
        result.error = nil
        result.millis = moved.millis
        return result
    }

    /// Облегчённая проба: Wi-Fi/кабель и массовый «Пинг всех» — trace
    /// `1.1.1.1/cdn-cgi/trace` (IP, страна, пинг), без пакетов трафика.
    /// Два запроса по одному keep-alive-соединению, в пинг — минимум из двух:
    /// первый прогревает TLS (и хендшейк эндпоинта), второй даёт тёплый RTT.
    /// Раньше это делала Google-проба; без неё в цифру попадал холодный TLS,
    /// и пинг выходил в 4–5 раз больше, чем у Throne.
    static func viaProxyQuick(port: Int, addressOnly: Bool, timeout: TimeInterval) async -> ProbeResult {
        let deadline = Date().addingTimeInterval(max(1.5, timeout))
        guard let result = await trace(port: port, timeout: remaining(deadline), warm: true) else {
            return ProbeResult(ok: false, error: "нет ответа")
        }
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

    /// `warm` — сделать второй запрос по тому же (keep-alive) соединению и взять
    /// минимум из двух: первый прогревает TLS (и хендшейк эндпоинта), второй даёт
    /// тёплый отклик. Так раньше работала Google-проба; без неё в пинг попадал
    /// холодный TLS, и цифры выходили в 4–5 раз больше, чем у Throne.
    private static func trace(port: Int, timeout: TimeInterval, warm: Bool = false) async -> ProbeResult? {
        guard let url = target(addressOnly: true) else { return nil }
        let total = max(1.5, timeout)
        let deadline = Date().addingTimeInterval(total)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = total
        configuration.timeoutIntervalForResource = total
        configuration.connectionProxyDictionary = proxySettings(port: port)
        let session = URLSession(configuration: configuration)
        // Без invalidate сессия и её соединение с локальным входом жили до выгрузки процесса:
        // на мёртвых серверах такие пробы шли серией и копили память и дескрипторы расширения.
        defer { session.invalidateAndCancel() }
        var geo: ProbeResult?
        var best: Int?
        for _ in 0..<(warm ? 2 : 1) {
            let left = deadline.timeIntervalSinceNow
            guard left > 0.6 else { break }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                     timeoutInterval: left)
            // Тот же браузерный UA, что и у speed-запроса: единый почерк пробы.
            probeHeaders(&request, referer: false)
            let clock = Date()
            guard let (data, response) = try? await session.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let text = String(data: data, encoding: .utf8) else { break }
            var fields: [String: String] = [:]
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: "=", maxSplits: 1)
                if parts.count == 2 { fields[String(parts[0])] = String(parts[1]) }
            }
            guard let ip = fields["ip"], !ip.isEmpty else { break }
            let code = fields["loc"]
            let millis = Int(Date().timeIntervalSince(clock) * 1000)
            if geo == nil {
                geo = ProbeResult(ok: true, ip: ip,
                                  country: countryName(code: code, fallback: nil),
                                  countryCode: code,
                                  millis: millis)
            }
            best = min(best ?? millis, millis)
        }
        guard var result = geo else { return nil }
        if let best = best { result.millis = best }
        return result
    }

    // MARK: - Проверка передачи: «Объём проверки» (64 КиБ) через сервер

    /// Сколько байт скачивать в проверке: настройка «Объём проверки», КиБ,
    /// по умолчанию 64 (65 536 байт). Меньше 4 КиБ смысла нет, больше 512 — трафик.
    static var probeBytes: Int {
        let stored = UserDefaults.standard.integer(forKey: "prefs.probeKiB")
        return (stored > 0 ? min(stored, 512) : 64) * 1024
    }

    /// Время проверки передачи: настройка «Время проверки», секунды, по умолчанию 4.
    /// Столько даётся на скачивание «Объёма проверки» (64 КиБ за 4 с = 16 КиБ/с).
    /// Хендшейк эндпоинта и путь Turnable в это время не входят — они добавляются
    /// сверху по разнице между окном пробы и базовым таймаутом (см. transferLimit).
    static var transferTimeout: TimeInterval {
        let stored = UserDefaults.standard.integer(forKey: "prefs.probeTimeSec")
        return TimeInterval(stored > 0 ? min(stored, 60) : 4)
    }

    /// Надбавка на установку соединения и хендшейк: всё, что окно пробы `window`
    /// дало сверх базового таймаута — эндпоинтам +5 с, Turnable +15 с.
    /// На саму передачу она не идёт: объём всегда должен прийти за `transferTimeout`,
    /// поэтому порог у всех серверов один (64 КиБ за 4 с = 16 КиБ/с).
    static func setupMargin(window: TimeInterval) -> TimeInterval {
        max(0, window - baseTimeout)
    }

    /// Полный предел запроса `transfer` при окне пробы `window`: время проверки
    /// плюс надбавка на хендшейк (`setupMargin`).
    static func transferLimit(window: TimeInterval) -> TimeInterval {
        max(1.5, transferTimeout + setupMargin(window: window))
    }

    /// Полное окно пробы: не меньше `window` и не меньше времени передачи.
    static func window(_ timeout: TimeInterval) -> TimeInterval {
        max(max(1.5, timeout), transferLimit(window: timeout))
    }

    /// Цель проверки передачи по умолчанию — файл на Google CDN (Chrome .deb):
    /// отдаёт любой кусок по Range (206, `Accept-Ranges: bytes`), без челленджей.
    /// Раньше был зашит speed.cloudflare.com, но Cloudflare отдаёт его «под челленджем»
    /// (403 «Just a moment…») через выходы WARP — Turnable краснел, хотя туннель жив.
    /// Адрес меняется в настройках: «Пинг и скорость» → «Адрес проверки».
    static let defaultProbeURL = "https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb"

    /// Адрес проверки передачи из настроек; пусто — по умолчанию (Google CDN).
    static var probeURLString: String {
        let stored = (UserDefaults.standard.string(forKey: "prefs.probeURL") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stored.isEmpty ? defaultProbeURL : stored
    }

    /// Цель проверки передачи. Кусок в `bytes` байт режется заголовком Range (dl.google.com
    /// и подобные ему отдают 206 ровно столько, сколько просишь). Если в адресе есть
    /// `{bytes}` — подставляем размер (для целей вроде speed.cloudflare.com/__down?bytes={bytes}).
    static func downloadURL(bytes: Int) -> URL? {
        URL(string: probeURLString.replacingOccurrences(of: "{bytes}", with: String(bytes)))
    }

    /// Браузерный User-Agent для запросов пробы: Cloudflare speed отдаёт 403
    /// не-браузерным UA на больших ответах (известный случай в cloudflare/speedtest),
    /// а CFNetwork по умолчанию представляется «Warden/… CFNetwork/…».
    static let probeUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"

    /// Подписывает запрос пробы как браузерный: UA всегда, Referer — для цели проверки
    /// (корень того же хоста). UA остался с тех пор, когда цель была на Cloudflare.
    static func probeHeaders(_ request: inout URLRequest, referer: Bool) {
        request.setValue(probeUserAgent, forHTTPHeaderField: "User-Agent")
        guard referer, let url = request.url,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        parts.path = "/"
        parts.query = nil
        parts.fragment = nil
        if let base = parts.url { request.setValue(base.absoluteString, forHTTPHeaderField: "Referer") }
    }

    /// Проверка передачи: скачать `bytes` байт через проверяемый сервер, затем
    /// коротким HEAD по тому же (keep-alive) соединению измерить отклик — это и есть
    /// «пинг»: время скачивания в него не входит, оно зависит от размера проверки.
    /// `ok` — дошёл весь объём. Частично пришедшие байты — отдельная ошибка
    /// («передача прервалась: N из M Б»), а не «нет ответа».
    /// `timeout` — окно самой передачи после первого байта (одно для всех серверов);
    /// `setup` — надбавка на установку соединения и хендшейк (эндпоинты +5 с,
    /// Turnable +15 с). Раньше надбавка шла в общий бюджет скачивания, и порог
    /// выходил разный: Turnable проходил уже на 3,4 КиБ/с.
    static func transfer(port: Int, timeout: TimeInterval, bytes: Int? = nil,
                         setup: TimeInterval = 0) async -> TransferResult {
        let expected = bytes ?? probeBytes
        guard let url = downloadURL(bytes: expected) else {
            return TransferResult(ok: false, expected: expected, error: "неверный адрес проверки")
        }
        let budget = max(1.5, timeout)
        let limit = budget + max(0, setup)
        let deadline = Date().addingTimeInterval(limit)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = limit
        configuration.timeoutIntervalForResource = limit
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.connectionProxyDictionary = proxySettings(port: port)
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: limit)
        // Без сжатия: иначе Cloudflare отдаст gzip и «32 КиБ» сожмутся в мелочь.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        // Кусок ровно в `expected` байт: dl.google.com и подобные отдают 206 по Range;
        // цель, которая Range игнорирует (200), всё равно обрывается на `expected` ниже.
        request.setValue("bytes=0-\(expected - 1)", forHTTPHeaderField: "Range")
        probeHeaders(&request, referer: true)
        let clock = Date()
        var received = 0
        do {
            let (stream, response) = try await session.bytes(for: request)
            let firstByte = Int(Date().timeIntervalSince(clock) * 1000)
            guard let http = response as? HTTPURLResponse else {
                return TransferResult(ok: false, millis: firstByte, expected: expected, error: "нет ответа")
            }
            guard http.statusCode == 200 || http.statusCode == 206 else {
                return TransferResult(ok: false, millis: firstByte, expected: expected,
                                      error: "HTTP \(http.statusCode)")
            }
            // Передача засчитывается, только если весь объём пришёл за `budget` с
            // после первого байта: надбавка `setup` — на хендшейк, не на скорость.
            let bodyDeadline = Date().addingTimeInterval(budget)
            var slow = false
            do {
                for try await _ in stream {
                    received += 1
                    // Цель без Range (200) пришлёт весь файл — дальше `expected` не читаем.
                    if received >= expected { break }
                    if Date() > bodyDeadline {
                        slow = true
                        break
                    }
                }
            } catch {
                return TransferResult(ok: false, millis: firstByte, received: received, expected: expected,
                                      error: "передача прервалась: \(received) из \(expected) Б")
            }
            guard received >= expected else {
                if slow {
                    return TransferResult(ok: false, millis: firstByte, received: received, expected: expected,
                                          error: "не уложилась в \(Int(budget.rounded())) с: \(received) из \(expected) Б")
                }
                return TransferResult(ok: false, millis: firstByte, received: received, expected: expected,
                                      error: "передача прервалась: \(received) из \(expected) Б")
            }
            // Отклик по уже установленному соединению. Не вышло (соединение
            // закрылось) — берём время до первого байта, оно тоже годится как оценка.
            var head = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                  timeoutInterval: max(1.0, deadline.timeIntervalSinceNow))
            head.httpMethod = "HEAD"
            probeHeaders(&head, referer: true)
            let pingClock = Date()
            if let (_, headResponse) = try? await session.data(for: head),
               let code = (headResponse as? HTTPURLResponse)?.statusCode, (200..<400).contains(code) {
                return TransferResult(ok: true, millis: Int(Date().timeIntervalSince(pingClock) * 1000),
                                      received: received, expected: expected)
            }
            return TransferResult(ok: true, millis: firstByte, received: received, expected: expected)
        } catch {
            if received > 0 {
                return TransferResult(ok: false, received: received, expected: expected,
                                      error: "передача прервалась: \(received) из \(expected) Б")
            }
            return TransferResult(ok: false, expected: expected, error: "нет ответа")
        }
    }

    /// Шаг «Замера канала»: качаем `bytes` с Cloudflare speed через сервер и записываем,
    /// как шёл поток: время до первого байта, общее время, сколько дошло и срезы каждые 250 мс.
    /// Таймаут здесь щедрый (вызывает код): «не успел» не должен путаться с «оборвало».
    static func channelStep(port: Int, timeout: TimeInterval, bytes: Int) async -> ChannelStep {
        let sizeKiB = bytes / 1024
        guard let url = downloadURL(bytes: bytes) else {
            return ChannelStep(sizeKiB: sizeKiB, error: "неверный адрес проверки")
        }
        let limit = max(2.0, timeout)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = limit
        configuration.timeoutIntervalForResource = limit
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.connectionProxyDictionary = proxySettings(port: port)
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: limit)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("bytes=0-\(bytes - 1)", forHTTPHeaderField: "Range")
        probeHeaders(&request, referer: true)
        let clock = Date()
        var step = ChannelStep(sizeKiB: sizeKiB)
        var lastSample = clock
        do {
            let (stream, response) = try await session.bytes(for: request)
            step.ttfb = Int(Date().timeIntervalSince(clock) * 1000)
            guard let http = response as? HTTPURLResponse else {
                step.millis = Int(Date().timeIntervalSince(clock) * 1000)
                step.error = "нет ответа"
                return step
            }
            guard http.statusCode == 200 || http.statusCode == 206 else {
                step.millis = Int(Date().timeIntervalSince(clock) * 1000)
                step.error = "HTTP \(http.statusCode)"
                return step
            }
            do {
                for try await _ in stream {
                    step.received += 1
                    if step.received >= bytes { break }
                    let now = Date()
                    if now.timeIntervalSince(lastSample) >= 0.25 {
                        lastSample = now
                        step.samples.append(ChannelSample(ms: Int(now.timeIntervalSince(clock) * 1000),
                                                          bytes: step.received))
                    }
                }
            } catch {
                step.millis = Int(Date().timeIntervalSince(clock) * 1000)
                step.samples.append(ChannelSample(ms: step.millis ?? 0, bytes: step.received))
                step.error = step.received > 0 ? "обрыв на \(step.received) Б" : "нет ответа"
                return step
            }
            step.millis = Int(Date().timeIntervalSince(clock) * 1000)
            step.samples.append(ChannelSample(ms: step.millis ?? 0, bytes: step.received))
            step.ok = step.received >= bytes
            if !step.ok { step.error = "дошло \(step.received) из \(bytes) Б" }
        } catch {
            step.millis = Int(Date().timeIntervalSince(clock) * 1000)
            step.error = step.received > 0 ? "обрыв на \(step.received) Б" : "нет ответа"
        }
        return step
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

    /// Проба с общим потолком по времени. Внутри одна попытка: проверка передачи
    /// («Объём проверки», 64 КиБ) и trace для гео; передача получает время проверки
    /// плюс надбавки окна (см. transferLimit), аварийный выход — чуть позже окна.
    static func timed(port: Int, timeout: Double, addressOnly: Bool = false) async -> ProbeResult? {
        await withTaskGroup(of: ProbeResult?.self) { group in
            group.addTask {
                await viaProxy(port: port, addressOnly: addressOnly, timeout: timeout)
            }
            group.addTask {
                // Аварийный выход чуть позже дедлайна: запросы внутри уже ограничены
                // оставшимся временем, это только страховка от зависшего сокета.
                try? await Task.sleep(nanoseconds: UInt64((window(timeout) + 1.5) * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// То же, что `timed`, но облегчённой пробой (только trace 1.1.1.1) — для
    /// массового «Пинга всех»: он не скачивает проверочный объём.
    static func timedQuick(port: Int, timeout: Double, addressOnly: Bool = false) async -> ProbeResult? {
        await withTaskGroup(of: ProbeResult?.self) { group in
            group.addTask {
                await viaProxyQuick(port: port, addressOnly: addressOnly, timeout: timeout)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64((timeout + 1.5) * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// «Жив ли сервер» для сторожа: на сотовой — проверка передачей («Объём проверки»,
    /// 64 КиБ; `limit` — время самой передачи, `setup` — надбавка на хендшейк),
    /// на Wi-Fi/кабеле — прежняя лёгкая проба (только trace 1.1.1.1), без загрузки.
    /// Возвращает пинг (мс) или nil, если сервер проверку не прошёл.
    static func aliveMillis(port: Int, limit: TimeInterval, bytes: Int,
                            setup: TimeInterval = 0, viaTransfer: Bool = true) async -> Int? {
        if viaTransfer, onCellular {
            let moved = await transfer(port: port, timeout: limit, bytes: bytes, setup: setup)
            return moved.ok ? moved.millis : nil
        }
        let result = await timedQuick(port: port, timeout: limit + setup, addressOnly: true)
        return result?.ok == true ? result?.millis : nil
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
