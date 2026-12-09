import Foundation

/// Локальный Clash API ядра: единственный способ узнать задержку конкретного outbound,
/// не перезапуская ядро. Слушает 127.0.0.1:19090 (см. `ConfigBuilder.clashPort`).
enum ClashApi {
    /// Порт зависит от того, кто сейчас держит конфиг: ядро приложения или туннель.
    /// Признак пишет TunnelController при смене статуса VPN.
    static var port: Int {
        // В расширении — всегда туннельный порт: UserDefaults приложения расширение
        // не видит (своя песочница), поэтому флаг «tunnel.active» там всегда false,
        // и статистика стучалась в 19090, где никто не слушает. Список соединений
        // из-за этого оставался пустым при живом туннеле.
        if Bundle.main.bundleURL.pathExtension == "appex" { return ConfigBuilder.clashPortTunnel }
        return UserDefaults.standard.bool(forKey: "tunnel.active")
            ? ConfigBuilder.clashPortTunnel
            : ConfigBuilder.clashPort
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        // Локальный порт — напрямую, без системного прокси.
        configuration.connectionProxyDictionary = [:]
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()

    /// Запрос к Clash API с секретом: без него ядро отвечает 401.
    private static func request(_ url: URL, method: String = "GET") -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (key, value) in ClashSecret.authorization {
            request.setValue(value, forHTTPHeaderField: key)
        }
        return request
    }

    /// Ответ Clash API: только 200 и разобранный JSON, иначе nil.
    private static func json(_ req: URLRequest) async -> [String: Any]? {
        do {
            let (data, response) = try await session.data(for: req)
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard code == 200 else {
                // Раньше отказ Clash API выглядел как пустой список соединений
                // и нулевые счётчики — без единой строки в журнале.
                logOnce("clash api: ответ \(code) на \(req.url?.path ?? "?")")
                return nil
            }
            guard let parsed = try? JSONSerialization.jsonObject(with: data),
                  let object = parsed as? [String: Any]
            else {
                logOnce("clash api: не разобрать JSON (\(data.count) байт)")
                return nil
            }
            return object
        } catch {
            logOnce("clash api: сеть — \(error.localizedDescription)")
            return nil
        }
    }

    /// Один и тот же отказ не повторяем чаще раза в минуту: журнал расширения короткий.
    private static var lastLog: (text: String, at: Date)?
    /// Вызывается из нескольких задач сразу (статистика, сторож, пробы) — без замка
    /// это гонка данных на статической переменной.
    private static let logLock = NSLock()
    private static func logOnce(_ text: String) {
        logLock.lock()
        if let lastLog, lastLog.text == text, Date().timeIntervalSince(lastLog.at) < 60 {
            logLock.unlock()
            return
        }
        lastLog = (text, Date())
        logLock.unlock()
        TunnelLog.write(text)
    }

    /// Отвечает ли Clash API: ядро поднимает его вместе с сервисом, но не мгновенно.
    static func version() async -> String? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/version") else { return nil }
        return await json(request(url))?["version"] as? String
    }

    /// Задержка outbound по тегу: ядро само делает запрос по указанному url через этот сервер.
    /// `timeout` — в миллисекундах (так его ждёт API).
    static func delay(tag: String, url target: String, timeout: Int = 3000) async -> Int? {
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = port
        components.path = "/proxies/\(tag)/delay"
        components.queryItems = [
            URLQueryItem(name: "url", value: target),
            URLQueryItem(name: "timeout", value: String(timeout)),
        ]
        guard let url = components.url else { return nil }
        // Общий таймаут сессии — 10 с, а ядро вправе ждать `timeout` мс: без своего
        // лимита запрос с таймаутом дольше 10 с обрывался раньше ответа ядра.
        var req = request(url)
        req.timeoutInterval = max(10, Double(timeout) / 1000 + 3)
        guard let answer = await json(req) else { return nil }
        if let delay = answer["delay"] as? Int, delay > 0 { return delay }
        if let delay = answer["delay"] as? Double, delay > 0 { return Int(delay) }
        return nil
    }

    /// Выбрать выход в селекторе: `PUT /proxies/<selector>` с именем тега.
    /// Так расширение переключает сервер, не перезапуская ядро и не рвя туннель.
    static func select(tag: String, in selector: String) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/proxies/\(selector)") else { return false }
        var req = request(url, method: "PUT")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["name": tag])
        guard let (_, response) = try? await session.data(for: req) else { return false }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        return code == 200 || code == 204
    }

    /// Закрыть соединения, идущие через конкретный выход.
    ///
    /// При смене сервера старые сокеты продолжают жить на прежнем выходе. Если тот
    /// «застрял» (так бывает с CDN Meta), новые соединения на новом сервере ждут
    /// впустую, и сайт не открывается, пока не переключишь сервер туда-обратно.
    /// Закрываем только соединения старого тега — рабочие не трогаем.
    @discardableResult
    static func closeConnections(on tag: String) async -> Int {
        guard !tag.isEmpty else { return 0 }
        let items = await connections().filter { $0.chain.contains(tag) }
        var closed = 0
        for item in items {
            guard let url = URL(string: "http://127.0.0.1:\(port)/connections/\(item.id)") else { continue }
            let req = request(url, method: "DELETE")
            guard let (_, response) = try? await session.data(for: req),
                  let code = (response as? HTTPURLResponse)?.statusCode,
                  code == 200 || code == 204 else { continue }
            closed += 1
        }
        return closed
    }

    /// Ядро живо? Дешёвый запрос к Clash API: если он не отвечает, сервис внутри
    /// расширения умер или завис, хотя сам туннель ещё «подключён».
    static func alive() async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/version") else { return false }
        guard let (_, response) = try? await session.data(for: request(url)),
              let code = (response as? HTTPURLResponse)?.statusCode
        else { return false }
        return code == 200
    }

    /// Какой тег сейчас выбран в селекторе.
    static func selected(in selector: String) async -> String? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/proxies/\(selector)") else { return nil }
        return await json(request(url))?["now"] as? String
    }

    /// Активное соединение: как в списке настольного клиента — адрес, откуда, протокол,
    /// по какому правилу и через какой сервер, объём и время начала.
    struct Connection: Identifiable {
        let id: String
        let host: String
        let ip: String
        let port: Int
        let source: String
        let network: String
        let proto: String
        let process: String
        let rule: String
        let rulePayload: String
        let chain: [String]
        let upload: Int
        let download: Int
        let start: Date?

        /// «193.203.43.45:19302» или «api.vk.ru:443».
        var destination: String {
            let name = host.isEmpty ? ip : host
            guard !name.isEmpty else { return "—" }
            return port > 0 ? name + ":" + String(port) : name
        }

        var outbound: String { chain.last ?? "—" }

        /// Служебное соединение — наш собственный замер пинга: ядро описывает правило
        /// как `inbound=probe-s25 => route(s25)`. У таких нет значения правила,
        /// и в маршруте они ни одной папке не соответствуют.
        var isService: Bool {
            rule.lowercased().contains("probe-")
                || proto.lowercased().contains("probe-")
        }

        var processText: String {
            process.isEmpty ? "" : process
        }
    }

    /// Итоги ядра с момента его запуска: Clash API отдаёт их рядом со списком.
    struct Totals {
        var download: Int64 = 0
        var upload: Int64 = 0
    }

    static func connections() async -> [Connection] {
        await snapshot().list
    }

    /// Только итоги трафика — без разбора списка соединений.
    ///
    /// Сторожу нужны два числа раз в две секунды. Полный снимок строит дерево объектов
    /// на каждое соединение — в расширении с лимитом ~50 МБ это лишние пики памяти.
    /// `nil` — Clash API не ответил: это не «нулевой трафик», и судить по такому
    /// ответу о состоянии сервера нельзя.
    static func totals() async -> Totals? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/connections") else { return nil }
        do {
            let (data, response) = try await session.data(for: request(url))
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard code == 200 else {
                logOnce("clash api: ответ \(code) на /connections")
                return nil
            }
            let payload = try JSONDecoder().decode(TotalsPayload.self, from: data)
            guard let down = payload.downloadTotal, let up = payload.uploadTotal else {
                logOnce("clash api: в ответе нет итогов трафика")
                return nil
            }
            return Totals(download: Int64(down), upload: Int64(up))
        } catch {
            logOnce("clash api: итоги — \(error.localizedDescription)")
            return nil
        }
    }

    /// Трафик только через указанный outbound (по `chains` соединений).
    ///
    /// Сторож судит о сервере по этим числам, а не по totals() всего туннеля:
    /// RU-правила идут direct и создают приём даже при мёртвом сервере — общий
    /// счётчик маскировал обрыв, и сторож молчал, пока не падало всё.
    static func serverTotals(tag: String) async -> Totals? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/connections") else { return nil }
        guard let answer = await json(request(url)) else { return nil }
        let list = answer["connections"] as? [[String: Any]] ?? []
        var upload: Int64 = 0
        var download: Int64 = 0
        for item in list {
            let chains = item["chains"] as? [String] ?? []
            guard chains.last == tag else { continue }
            upload += int64Value(item["upload"])
            download += int64Value(item["download"])
        }
        return Totals(download: download, upload: upload)
    }

    /// Только два нужных поля: остальное декодер пропускает, не создавая объектов.
    private struct TotalsPayload: Decodable {
        let downloadTotal: Double?
        let uploadTotal: Double?
    }

    /// Список соединений и накопленный трафик за один запрос.
    static func snapshot() async -> (list: [Connection], totals: Totals) {
        guard let url = URL(string: "http://127.0.0.1:\(port)/connections") else {
            return ([], Totals())
        }
        // `connections` бывает `null`, когда соединений нет: это пустой список, а не отказ.
        guard let answer = await json(request(url)) else { return ([], Totals()) }
        let list = answer["connections"] as? [[String: Any]] ?? []

        let totals = Totals(download: int64Value(answer["downloadTotal"]),
                            upload: int64Value(answer["uploadTotal"]))

        let items = list.map { item in
            let metadata = item["metadata"] as? [String: Any] ?? [:]
            let host = (metadata["host"] as? String) ?? ""
            let ip = (metadata["destinationIP"] as? String) ?? ""
            let port = intValue(metadata["destinationPort"]) ?? 0
            let sourceIP = (metadata["sourceIP"] as? String) ?? ""
            let sourcePort = intValue(metadata["sourcePort"]) ?? 0
            let process = (metadata["process"] as? String)
                ?? (metadata["processPath"] as? String)
                ?? ""
            let proto = (metadata["protocol"] as? String)
                ?? (metadata["type"] as? String)
                ?? ""
            return Connection(
                id: (item["id"] as? String) ?? UUID().uuidString,
                host: host,
                ip: ip,
                port: port,
                source: sourcePort > 0 ? "\(sourceIP):\(sourcePort)" : sourceIP,
                network: (metadata["network"] as? String) ?? "",
                proto: proto,
                process: process,
                rule: (item["rule"] as? String) ?? "final",
                rulePayload: (item["rulePayload"] as? String) ?? "",
                chain: item["chains"] as? [String] ?? [],
                upload: intValue(item["upload"]) ?? 0,
                download: intValue(item["download"]) ?? 0,
                start: parseDate(item["start"])
            )
        }
        return (items, totals)
    }

    /// Число любого вида: Int, Double или строка.
    private static func int64Value(_ value: Any?) -> Int64 {
        if let number = value as? NSNumber { return number.int64Value }
        if let text = value as? String { return Int64(text) ?? 0 }
        return 0
    }

    /// В JSON числа приходят то числами, то строками — приводим оба варианта.
    private static func intValue(_ value: Any?) -> Int? {
        if let number = value as? Int { return number }
        if let double = value as? Double { return Int(double) }
        if let text = value as? String { return Int(text) }
        return nil
    }

    private static func parseDate(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}
