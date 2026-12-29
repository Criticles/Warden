import SwiftUI

/// Настройки, которые живут на стороне приложения. Ядро читает их по мере появления
/// поддержки: сейчас честно влияет только выбор Xray-профилей и MTU.
@MainActor
final class Prefs: ObservableObject {
    enum RoutingMode: String, CaseIterable, Identifiable {
        case rules, bypassRU, global

        var id: String { rawValue }

        var title: String {
            switch self {
            case .rules: return "По правилам"
            case .bypassRU: return "Кроме России"
            case .global: return "Всё в VPN"
            }
        }

        var hint: String {
            switch self {
            case .rules: return "Как настроено в «Маршрутизации»."
            case .bypassRU: return "Российские адреса идут напрямую, остальное — через сервер."
            case .global: return "Весь трафик идёт через выбранный сервер."
            }
        }
    }

    enum XrayPreference: String, CaseIterable, Identifiable {
        case xhttpOnly, xhttpAndReality, allVLESS

        var id: String { rawValue }

        var title: String {
            switch self {
            case .xhttpOnly: return "Только XHTTP"
            case .xhttpAndReality: return "XHTTP и Reality"
            case .allVLESS: return "Все VLESS"
            }
        }
    }

    enum SortOrder: String, CaseIterable, Identifiable {
        case name, ping, country, kind

        var id: String { rawValue }

        var title: String {
            switch self {
            case .name: return "По имени"
            case .ping: return "По пингу"
            case .country: return "По стране"
            case .kind: return "По протоколу"
            }
        }
    }

    enum DNSMode: String, CaseIterable, Identifiable {
        case system, doh, dot

        var id: String { rawValue }

        var title: String {
            switch self {
            case .system: return "Системный"
            case .doh: return "DoH"
            case .dot: return "DoT"
            }
        }

        var hint: String {
            switch self {
            case .system: return "Резолвер провайдера. Быстро, но ответы могут подменяться."
            case .doh: return "DNS поверх HTTPS — не подменяется по пути."
            case .dot: return "DNS поверх TLS на 853-м порту."
            }
        }
    }

    enum MenuStyle: String, CaseIterable, Identifiable {
        case tabs, side

        var id: String { rawValue }

        var title: String {
            switch self {
            case .tabs: return "Снизу"
            case .side: return "Сбоку"
            }
        }
    }

    enum Appearance: String, CaseIterable, Identifiable {
        case system, light, dark

        var id: String { rawValue }

        var title: String {
            switch self {
            case .system: return "Как в системе"
            case .light: return "Светлая"
            case .dark: return "Тёмная"
            }
        }

        var scheme: ColorScheme? {
            switch self {
            case .system: return nil
            case .light: return .light
            case .dark: return .dark
            }
        }
    }

    enum TUNStack: String, CaseIterable, Identifiable {
        case gvisor, system, mixed

        var id: String { rawValue }
        var title: String { rawValue }
    }

    /// Версия приложения — для подписи в боковом меню.
    static var currentAppVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "0"
        let build = info?["CFBundleVersion"] as? String ?? "0"
        return short + " (" + build + ")"
    }

    private let defaults = UserDefaults.standard

    @Published var routingMode: RoutingMode {
        didSet { defaults.set(routingMode.rawValue, forKey: "prefs.routing"); notifyConfigDirty() }
    }
    /// Поднимать туннель при запуске приложения, если выбран сервер.
    @Published var autoConnect: Bool {
        didSet { defaults.set(autoConnect, forKey: "prefs.autoConnect") }
    }
    /// «Всегда держать подключение» — как в Karing: on-demand включён, система сама
    /// поднимает туннель после падения расширения. Выключение — через disconnect в приложении.
    @Published var keepConnected: Bool {
        didSet { defaults.set(keepConnected, forKey: "prefs.keepConnected") }
    }
    @Published var bypassLocalNetwork: Bool {
        didSet { defaults.set(bypassLocalNetwork, forKey: "prefs.bypassLAN"); notifyConfigDirty() }
    }
    @Published var blockAds: Bool {
        didSet { defaults.set(blockAds, forKey: "prefs.blockAds"); notifyConfigDirty() }
    }
    @Published var xrayPreference: XrayPreference {
        didSet { defaults.set(xrayPreference.rawValue, forKey: "prefs.xray") }
    }
    @Published var sortOrder: SortOrder {
        didSet { defaults.set(sortOrder.rawValue, forKey: "prefs.sort") }
    }
    @Published var favoriteFirst: Bool {
        didSet { defaults.set(favoriteFirst, forKey: "prefs.favoriteFirst") }
    }
    /// Автовыбор быстрейшего сервера после параллельного пинга.
    /// WARP: если эндпоинт перестал отвечать — пробовать следующий из списка.
    @Published var autoEndpoint: Bool {
        didSet { defaults.set(autoEndpoint, forKey: "prefs.autoEndpoint") }
    }

    @Published var autoFastest: Bool {
        didSet { defaults.set(autoFastest, forKey: "prefs.autoFastest") }
    }
    /// Финальный outbound: куда идёт всё, что не поймало ни одно правило.
    @Published var finalAction: RuleAction {
        didSet { defaults.set(finalAction.rawValue, forKey: "prefs.finalAction"); notifyConfigDirty() }
    }
    @Published var dnsMode: DNSMode {
        didSet { defaults.set(dnsMode.rawValue, forKey: "prefs.dnsMode") }
    }
    @Published var dnsServer: String {
        didSet { defaults.set(dnsServer, forKey: "prefs.dnsServer") }
    }
    /// Свой User-Agent для запросов подписки. Пусто — как Throne на ПК: «Throne/1.3.2».
    /// Панели отдают разный набор серверов в зависимости от клиента, поэтому строка
    /// задаётся вручную, как в настройках настольной версии.
    @Published var subscriptionUA: String {
        didSet { defaults.set(subscriptionUA, forKey: "prefs.subscriptionUA") }
    }
    /// Дополнительные User-Agent: каждый даёт ещё один запрос подписки.
    /// Нужны, когда панель отдаёт часть серверов только «своему» клиенту.
    @Published var extraUAs: [String] {
        didSet { defaults.set(extraUAs, forKey: "prefs.extraUAs") }
    }
    /// Значок приложения: «primary» (чёрный) или «AppIconWhite» (белый).
    @Published var appIcon: String {
        didSet { defaults.set(appIcon, forKey: "prefs.appIcon") }
    }
    /// Порт локального прокси. 0 — значение по умолчанию (7891).
    @Published var proxyPort: Int {
        didSet { defaults.set(proxyPort, forKey: "prefs.proxyPort") }
    }
    /// Выбирать свободный порт при каждом запуске, чтобы его нельзя было угадать.
    @Published var proxyRandomPort: Bool {
        didSet { defaults.set(proxyRandomPort, forKey: "prefs.proxyRandomPort") }
    }
    /// Логин и пароль на входящий порт: без них локальный прокси могут использовать
    /// другие приложения на устройстве.
    @Published var proxyAuth: Bool {
        didSet { defaults.set(proxyAuth, forKey: "prefs.proxyAuth") }
    }
    @Published var proxyLogin: String {
        didSet { defaults.set(proxyLogin, forKey: "prefs.proxyLogin") }
    }
    @Published var proxyPassword: String {
        didSet { defaults.set(proxyPassword, forKey: "prefs.proxyPassword") }
    }
    /// Сколько серверов проверять одновременно. 0 — все сразу (iPhone справляется),
    /// максимум 50: больше упирается в сокеты, а не в скорость.
    @Published var pingConcurrency: Int {
        didSet { defaults.set(pingConcurrency, forKey: "prefs.pingConcurrency") }
    }
    /// Переключаться на следующий сервер, если активный перестал отвечать.
    @Published var autoFailover: Bool {
        didSet { defaults.set(autoFailover, forKey: "prefs.autoFailover") }
    }
    /// Сколько неудачных проб подряд считать обрывом.
    @Published var failoverProbes: Int {
        didSet { defaults.set(failoverProbes, forKey: "prefs.failoverProbes") }
    }
    /// Интервал проверки активного сервера, секунды.
    @Published var failoverInterval: Int {
        didSet { defaults.set(failoverInterval, forKey: "prefs.failoverInterval") }
    }
    /// Раз в сколько минут перепроверять упавшие серверы, чтобы предложить возврат.
    @Published var failoverRecheck: Int {
        didSet { defaults.set(failoverRecheck, forKey: "prefs.failoverRecheck") }
    }
    /// Раз в сколько минут сетевой детектор проверяет сеть и активный сервер.
    @Published var failoverNetCheck: Int {
        didSet { defaults.set(failoverNetCheck, forKey: "prefs.failoverNetCheck") }
    }
    /// Через сколько минут без интернета сторож пришлёт уведомление (0 — никогда).
    @Published var offlineBannerMinutes: Int {
        didSet { defaults.set(offlineBannerMinutes, forKey: "prefs.offlineBannerMinutes") }
    }
    /// Подробный журнал транспорта Turnable: профили, ответы VK, отпечаток браузера.
    /// По умолчанию выключен — в отладке видно лишнее (в том числе параметры конфигурации).
    @Published var coreDebug: Bool {
        didSet { defaults.set(coreDebug, forKey: "prefs.coreDebug") }
    }
    /// Уведомлять, если системный туннель упал сам.
    @Published var notifyTunnelDrop: Bool {
        didSet { defaults.set(notifyTunnelDrop, forKey: "prefs.notifyTunnelDrop") }
    }
    /// Ответ на вопрос «проверять транспортные серверы»: пусто — спрашивать,
    /// «yes»/«no» — выбор запомнен и вопрос больше не показывается.
    @Published var transportProbe: String {
        didSet { defaults.set(transportProbe, forKey: "prefs.transportProbe") }
    }
    /// Где живёт навигация: нижняя панель в четыре кнопки или выезжающее боковое меню.
    @Published var menuStyle: MenuStyle {
        didSet { defaults.set(menuStyle.rawValue, forKey: "prefs.menuStyle") }
    }
    /// Оформление: акцент и светлая/тёмная тема.
    @Published var accentID: String {
        didSet {
            defaults.set(accentID, forKey: "prefs.accent")
            Theme.accentColor = accentID == "custom"
                ? Theme.color(hex: customAccentHex)
                : Theme.accent(named: accentID)
        }
    }
    @Published var appearance: Appearance {
        didSet { defaults.set(appearance.rawValue, forKey: "prefs.appearance") }
    }
    /// Свой акцент в виде «#RRGGBB». Применяется, когда `accentID == "custom"`.
    @Published var customAccentHex: String {
        didSet {
            defaults.set(customAccentHex, forKey: "prefs.accentCustom")
            if accentID == "custom" {
                Theme.accentColor = Theme.color(hex: customAccentHex)
            }
        }
    }
    @Published var tunStack: TUNStack {
        didSet { defaults.set(tunStack.rawValue, forKey: "prefs.tunStack"); notifyConfigDirty() }
    }
    @Published var tunMTU: Int {
        didSet { defaults.set(tunMTU, forKey: "prefs.tunMTU"); notifyConfigDirty() }
    }
    @Published var ipv6: Bool {
        didSet { defaults.set(ipv6, forKey: "prefs.ipv6"); notifyConfigDirty() }
    }
    /// Напоминание за 3 дня до конца подписки (локальное уведомление).
    @Published var notifyExpiry: Bool {
        didSet { defaults.set(notifyExpiry, forKey: "prefs.notifyExpiry") }
    }
    /// Что именно дёргаем при пинге: лёгкий адрес без TLS отвечает быстрее.
    /// Сколько ждать ответа при проверке подключения, секунды. Пусто — 5.
    @Published var testTimeoutSec: Int {
        didSet { defaults.set(testTimeoutSec, forKey: "prefs.testTimeoutSec") }
    }
    /// Сколько секунд ждать подъём Turnable (событие `first peer connected`).
    /// Пусто — 30 секунд.
    @Published var turnableWaitSec: Int {
        didSet { defaults.set(turnableWaitSec, forKey: "prefs.turnableWaitSec") }
    }
    /// Объём проверки передачи, КиБ. Пусто — 64 (65 536 байт). Меняется без новой сборки.
    @Published var probeKiB: Int {
        didSet { defaults.set(probeKiB, forKey: "prefs.probeKiB") }
    }
    /// Время проверки передачи, секунды: сколько даётся на скачивание «Объёма проверки».
    /// Пусто — 4 (64 КиБ за 4 с = 16 КиБ/с). Хендшейк эндпоинта и путь Turnable сюда не входят.
    @Published var probeTimeSec: Int {
        didSet { defaults.set(probeTimeSec, forKey: "prefs.probeTimeSec") }
    }
    /// Лестница «Замера канала»: «КиБ:с,…» (например «8:20,16:20,512:20»). Пусто — 8…512 по 20 с.
    @Published var channelPlan: String {
        didSet { defaults.set(channelPlan, forKey: "prefs.channelPlan") }
    }
    /// Проверка передачей на сотовой (64 КиБ через сервер). Выключено — и ручной
    /// пинг, и сторож проверяют сервер только ответом trace 1.1.1.1, без загрузки.
    @Published var probeTransferEnabled: Bool {
        didSet { defaults.set(probeTransferEnabled, forKey: "prefs.probeTransfer") }
    }
    /// Адрес проверки передачей (кусок режется Range). Пусто — Google CDN по умолчанию
    /// (`Probe.defaultProbeURL`); можно вписать свой, с `{bytes}` для подстановки размера.
    @Published var probeURL: String {
        didSet { defaults.set(probeURL, forKey: "prefs.probeURL") }
    }
    /// Возвращаться на сервер выше по приоритету, когда текущий ниже и работает.
    @Published var preferHigherPriority: Bool {
        didSet { defaults.set(preferHigherPriority, forKey: "prefs.preferHigherPriority") }
    }
    @Published var pingTarget: String {
        didSet { defaults.set(pingTarget, forKey: "prefs.pingTarget") }
    }
    @Published var speedURL: String {
        didSet { defaults.set(speedURL, forKey: "prefs.speedURL") }
    }
    @Published var speedUploadURL: String {
        didSet { defaults.set(speedUploadURL, forKey: "prefs.speedUploadURL") }
    }
    @Published var speedMegabytes: Int {
        didSet { defaults.set(speedMegabytes, forKey: "prefs.speedMB") }
    }

    init() {
        routingMode = RoutingMode(rawValue: defaults.string(forKey: "prefs.routing") ?? "") ?? .rules
        autoConnect = defaults.object(forKey: "prefs.autoConnect") as? Bool ?? true
        // По умолчанию выключено — как и в TunnelController.prepareManager: раньше тумблер
        // показывал «вкл», а on-demand при этом не включался (или включался после первого
        // захода в настройки), и поведение расходилось с интерфейсом.
        keepConnected = defaults.object(forKey: "prefs.keepConnected") as? Bool ?? false
        bypassLocalNetwork = defaults.object(forKey: "prefs.bypassLAN") as? Bool ?? true
        blockAds = defaults.object(forKey: "prefs.blockAds") as? Bool ?? false
        testTimeoutSec = defaults.object(forKey: "prefs.testTimeoutSec") as? Int ?? 0
        turnableWaitSec = defaults.object(forKey: "prefs.turnableWaitSec") as? Int ?? 0
        probeKiB = defaults.object(forKey: "prefs.probeKiB") as? Int ?? 0
        probeTimeSec = defaults.object(forKey: "prefs.probeTimeSec") as? Int ?? 0
        channelPlan = defaults.string(forKey: "prefs.channelPlan") ?? ""
        probeTransferEnabled = defaults.object(forKey: "prefs.probeTransfer") as? Bool ?? true
        probeURL = defaults.string(forKey: "prefs.probeURL") ?? ""
        preferHigherPriority = defaults.object(forKey: "prefs.preferHigherPriority") as? Bool ?? true
        xrayPreference = XrayPreference(rawValue: defaults.string(forKey: "prefs.xray") ?? "") ?? .xhttpAndReality
        // По умолчанию список — по пингу (самый быстрый сверху); «по имени» — если выбрал сам.
        sortOrder = SortOrder(rawValue: defaults.string(forKey: "prefs.sort") ?? "") ?? .ping
        favoriteFirst = defaults.object(forKey: "prefs.favoriteFirst") as? Bool ?? true
        autoFastest = defaults.object(forKey: "prefs.autoFastest") as? Bool ?? false
        autoEndpoint = defaults.object(forKey: "prefs.autoEndpoint") as? Bool ?? true
        finalAction = .proxy
        // Чиним сохранённое значение от удалённого выбора: если там осталось
        // «Напрямую», весь несовпавший трафик шёл мимо туннеля.
        if defaults.string(forKey: "prefs.finalAction") != RuleAction.proxy.rawValue {
            defaults.set(RuleAction.proxy.rawValue, forKey: "prefs.finalAction")
        }
        transportProbe = defaults.string(forKey: "prefs.transportProbe") ?? ""
        subscriptionUA = defaults.string(forKey: "prefs.subscriptionUA") ?? ""
        extraUAs = defaults.stringArray(forKey: "prefs.extraUAs") ?? []
        appIcon = defaults.string(forKey: "prefs.appIcon") ?? AppIconSwitcher.primary
        proxyPort = defaults.object(forKey: "prefs.proxyPort") as? Int ?? 7891
        proxyRandomPort = defaults.object(forKey: "prefs.proxyRandomPort") as? Bool ?? false
        proxyAuth = defaults.object(forKey: "prefs.proxyAuth") as? Bool ?? false
        proxyLogin = defaults.string(forKey: "prefs.proxyLogin") ?? ""
        proxyPassword = defaults.string(forKey: "prefs.proxyPassword") ?? ""
        pingConcurrency = defaults.object(forKey: "prefs.pingConcurrency") as? Int ?? 0
        // Автопереход включён по умолчанию: без него сторож только сообщает,
        // а человек ждёт, что VPN сам уйдёт с умершего сервера.
        if defaults.object(forKey: "prefs.failoverDefault.v1") == nil {
            defaults.set(true, forKey: "prefs.autoFailover")
            defaults.set(true, forKey: "prefs.failoverDefault.v1")
        }
        autoFailover = defaults.object(forKey: "prefs.autoFailover") as? Bool ?? true
        failoverProbes = defaults.object(forKey: "prefs.failoverProbes") as? Int ?? 3
        coreDebug = defaults.object(forKey: "prefs.coreDebug") as? Bool ?? false
        failoverInterval = defaults.object(forKey: "prefs.failoverInterval") as? Int ?? 10
        failoverRecheck = defaults.object(forKey: "prefs.failoverRecheck") as? Int ?? 10
        failoverNetCheck = defaults.object(forKey: "prefs.failoverNetCheck") as? Int ?? 1
        offlineBannerMinutes = defaults.object(forKey: "prefs.offlineBannerMinutes") as? Int ?? 5
        notifyTunnelDrop = defaults.object(forKey: "prefs.notifyTunnelDrop") as? Bool ?? true
        menuStyle = MenuStyle(rawValue: defaults.string(forKey: "prefs.menuStyle") ?? "") ?? .tabs
        // В палитре осталось два цвета. Всё, что сохранено раньше (синий, зелёный,
        // произвольный), возвращаем к стандартному кораллу, иначе интерфейс
        // остался бы без выбранного акцента.
        // «custom» — не пресет, а выбранный вручную цвет: его тоже считаем известным.
        let known = Set(Theme.accents.map { $0.id } + ["custom"])
        // По умолчанию — «майнкрафт»: если акцент не выбран или сохранён неизвестный.
        let fallback = Theme.defaultAccent.id
        // Разовая миграция: раньше по умолчанию был коралл, потом бирюза. Кто свой
        // цвет не выбирал вручную, получает новый дефолт один раз.
        if defaults.object(forKey: "prefs.accentMigrated.v3") == nil {
            let current = defaults.string(forKey: "prefs.accent") ?? fallback
            if current != "custom" {
                defaults.set(fallback, forKey: "prefs.accent")
            }
            defaults.set(true, forKey: "prefs.accentMigrated.v3")
        }
        let saved = defaults.string(forKey: "prefs.accent") ?? fallback
        if !known.contains(saved) { defaults.set(fallback, forKey: "prefs.accent") }
        let storedAccent = defaults.string(forKey: "prefs.accent") ?? fallback
        let storedCustom = defaults.string(forKey: "prefs.accentCustom") ?? Theme.hex(from: Theme.defaultAccent.color)
        accentID = storedAccent
        customAccentHex = storedCustom
        // Читаем локальные копии: свойства ещё не все инициализированы, `self` тут недоступен.
        Theme.accentColor = storedAccent == "custom"
            ? Theme.color(hex: storedCustom)
            : Theme.accent(named: storedAccent)
        appearance = Appearance(rawValue: defaults.string(forKey: "prefs.appearance") ?? "") ?? .system
        dnsMode = DNSMode(rawValue: defaults.string(forKey: "prefs.dnsMode") ?? "") ?? .system
        dnsServer = defaults.string(forKey: "prefs.dnsServer") ?? "https://1.1.1.1/dns-query"
        tunStack = TUNStack(rawValue: defaults.string(forKey: "prefs.tunStack") ?? "") ?? .gvisor
        let storedMTU = defaults.integer(forKey: "prefs.tunMTU")
        tunMTU = storedMTU == 0 ? 1420 : storedMTU
        ipv6 = defaults.object(forKey: "prefs.ipv6") as? Bool ?? false
        notifyExpiry = defaults.object(forKey: "prefs.notifyExpiry") as? Bool ?? true
        // Прежний дефолт был http:// — ядро такие адреса в Clash-задержке игнорирует,
        // поэтому у тех, кто настройку не менял, подменяем на рабочий https-адрес.
        let storedPing = defaults.string(forKey: "prefs.pingTarget") ?? "https://1.1.1.1/cdn-cgi/trace"
        pingTarget = storedPing == "http://cp.cloudflare.com/generate_204"
            ? "https://1.1.1.1/cdn-cgi/trace" : storedPing
        speedURL = defaults.string(forKey: "prefs.speedURL") ?? "https://speed.cloudflare.com/__down"
        speedUploadURL = defaults.string(forKey: "prefs.speedUploadURL") ?? "https://speed.cloudflare.com/__up"
        let storedMB = defaults.integer(forKey: "prefs.speedMB")
        speedMegabytes = storedMB == 0 ? 10 : storedMB
    }

    /// Настройки маршрутизации меняются пачками (переключатели, поля): шлём одно
    /// уведомление с задержкой, иначе туннель перезапускался бы на каждый чих.
    private var configDirtyWork: DispatchWorkItem?
    private func notifyConfigDirty() {
        configDirtyWork?.cancel()
        let work = DispatchWorkItem {
            NotificationCenter.default.post(name: .wardenConfigDirty, object: nil)
        }
        configDirtyWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }
}
