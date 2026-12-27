import Foundation

/// Что расширение отдаёт приложению: итоги трафика, активные соединения и выбранный сервер.
///
/// Зачем файл, а не запрос: Clash API живёт внутри процесса расширения, и из приложения
/// до его loopback не достучаться — свой сетевой стек. Поэтому расширение раз в пару
/// секунд пишет снимок в App Group, а приложение его читает.
struct TunnelStats: Codable {
    struct Conn: Codable {
        var id: String = ""
        var host: String = ""
        var ip: String = ""
        var port: Int = 0
        var source: String = ""
        var network: String = ""
        var proto: String = ""
        var process: String = ""
        var rule: String = ""
        var rulePayload: String = ""
        var chain: [String] = []
        var upload: Int = 0
        var download: Int = 0
        var start: Date?
    }

    var at = Date()
    /// Сколько памяти занимает расширение — видно в «Нагрузке».
    /// Опционально: старый снимок без этого поля иначе не декодировался бы.
    var memoryBytes: Int64?
    var downTotal: Int64 = 0
    var upTotal: Int64 = 0
    /// Тег селектора, через который идёт трафик, и выбранный в нём сервер.
    var selector = "proxy"
    var selectedTag = ""
    /// Тег → имя сервера, чтобы «Соединения» не показывали s0/s1.
    var tagNames: [String: String] = [:]
    var connections: [Conn] = []

    static let fileName = "tunnel-stats.json"

    static var url: URL? { Shared.containerURL?.appendingPathComponent(fileName) }

    static func write(_ value: TunnelStats) {
        guard let url, let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func read() -> TunnelStats? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(TunnelStats.self, from: data)
    }

    static func clear() {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

/// События расширения для приложения: сейчас это возврат сервера после обрыва.
/// Баннер из расширения система может не показать, поэтому событие всё равно
/// сохраняем — приложение допишет его в журнал при следующем открытии.
struct TunnelEvent: Codable, Identifiable {
    var id = UUID()
    var at = Date()
    var title = ""
    var body = ""
    var tag = ""
}

enum TunnelEventsStore {
    static let fileName = "tunnel-events.json"

    static var url: URL? { Shared.containerURL?.appendingPathComponent(fileName) }

    static func read() -> [TunnelEvent] {
        guard let url, let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([TunnelEvent].self, from: data)) ?? []
    }

    static func append(_ event: TunnelEvent) {
        guard let url else { return }
        var list = read()
        list.append(event)
        if list.count > 50 { list = Array(list.suffix(50)) }
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func clear() {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

/// Что приложение оставляет расширению: выбранный профиль и имена тегов.
/// Без этого после перезапуска приложения (а туннель живёт «по требованию»)
/// интерфейс не знал бы, какой сервер сейчас в работе.
struct TunnelMeta: Codable {
    var selectedID = ""
    /// Имя селектора в конфиге. Пишется при сборке: если однажды селектор назовут
    /// иначе, переключение не должно молча промахиваться мимо него.
    var selector = "proxy"
    /// Идентификатор профиля → тег в конфиге.
    var tags: [String: String] = [:]
    /// Тег → имя сервера.
    var names: [String: String] = [:]
    /// Тег → порт пробного входа в конфиге расширения. Через него меряется задержка.
    var ports: [String: Int] = [:]
    /// Сторож обрыва живёт в расширении: настройки и порядок переключения передаём ему.
    var failoverEnabled = false
    var failoverProbes = 3
    var failoverInterval = 10
    /// Раз в сколько секунд перепроверять упавшие серверы (цикл возврата).
    var failoverRecheck = 600
    /// Раз в сколько минут сетевой детектор проверяет сеть и активный сервер.
    var failoverNetCheck = 1
    /// Возвращаться на сервер выше по приоритету, когда текущий ниже и работает.
    /// Optional: старые меты без поля читаются (nil = включено).
    var preferHigherPriority: Bool?
    /// Объём проверки передачи, байт (настройка «Объём проверки», по умолчанию 64 КиБ).
    /// Optional: старые меты без поля читаются (nil — берём значение по умолчанию).
    var probeBytes: Int?
    /// Время проверки передачи, секунды (настройка «Время проверки», по умолчанию 4).
    /// Optional: старые меты без поля читаются (nil — берём значение по умолчанию).
    var probeTimeSec: Int?
    /// Проверка передачей на сотовой (настройка «Проверка передачей», по умолчанию вкл).
    /// Выключено — сторож меряет сервер лёгкой пробой trace 1.1.1.1, без загрузки.
    /// Optional: старые меты без поля читаются (nil — включено).
    var probeTransfer: Bool?
    /// Через сколько минут без интернета показать уведомление «нет интернета»;
    /// 0 — не уведомлять. Лифт, парковка и тоннель короче порога проходят тихо.
    var offlineBannerMinutes = 5
    /// Теги серверов в порядке приоритета: первый — самый желанный.
    var priority: [String] = []
    /// Из кого сторож выбирает замену: только серверы, указанные пользователем
    /// в «Приоритете серверов». Пусто — сторож не переключается вовсе.
    var failoverPool: [String] = []
    /// Конфиг клиента Turnable из wireturn-профиля: расширение поднимает транспорт
    /// до ядра, wireguard-эндпоинт конфига смотрит на 127.0.0.1:9000.
    /// Optional: старые сохранённые меты без этого поля должны читаться.
    var turnableConfig: String?
    /// Тег Turnable-транспорта в пуле. Пока выбран обычный сервер, расширение держит
    /// порт 9000 свободным (приложению он нужен для пинга Turnable) и поднимает
    /// транспорт лениво — когда сторож проверяет этого кандидата или приложение
    /// переключилось на него. Optional: старые меты без поля читаются.
    var transportTag: String?
    /// Сколько секунд сторож ждёт событие подъёма Turnable (`first peer connected`).
    /// Настройка «Ожидание Turnable», по умолчанию 30 с.
    var turnableWaitSec = 30
    /// Теги эндпоинт-серверов пула (WireGuard, AmneziaWG, WireTurn/Turnable).
    /// Их проба идёт по IP-литералу: домен внутри туннеля упирается в DNS
    /// (первый запрос ждёт 10 с), и замер молча падал по таймауту.
    var endpointTags: [String] = []
    /// Адрес сервера (host|port) для прямого TCP-пинга — как «Пинг все»:
    /// на белых списках и мобильном это то, что стабильно отвечает.
    var endpoints: [String: String] = [:]
    /// XHTTP-серверы пула «как в Throne»: tag → порт socks-входа Xray-helper'а
    /// и tag → ссылка профиля. sing-box ходит в helper через socks-outbound,
    /// поэтому сторож, селектор и Clash API видят XHTTP как обычный сервер.
    var xhttpPorts: [String: Int] = [:]
    var xhttpLinks: [String: String] = [:]

    static let fileName = "tunnel-meta.json"

    static var url: URL? { Shared.containerURL?.appendingPathComponent(fileName) }

    static func write(_ value: TunnelMeta) {
        guard let url, let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func read() -> TunnelMeta? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(TunnelMeta.self, from: data)
    }
}
