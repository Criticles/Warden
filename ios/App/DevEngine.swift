import Darwin
import Foundation
import Libbox

/// Ядро sing-box внутри процесса приложения: локальный SOCKS на 127.0.0.1:7891,
/// наружу — через VLESS-профиль. Без Network Extension, без entitlement'ов.
@MainActor
final class DevEngine: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var lastError: String?
    @Published private(set) var activeName: String?
    /// MTU для WireTurn: поверх TURN/SRTP панельные 1280 фрагментируются.
    @Published var wireturnMTU: Int = 1200
    /// Поднят только транспорт Turnable (профиль без wgConfig): туннеля нет, проверяем VK/SRTP.
    @Published private(set) var transportOnly = false

    private var server: LibboxCommandServer?
    private var platform: DevPlatform?
    /// Теги outbound'ов живого конфига: сервер → имя в ядре (для Clash API).
    private var liveTags: [UUID: String] = [:]
    /// Тег активного сервера в живом конфиге: «Соединения» показывают его как proxy.
    @Published private(set) var selectedTag: String?
    /// Тег ядра → имя сервера, чтобы в «Соединениях» не было s1/s2.
    @Published private(set) var tagNames: [String: String] = [:]
    /// Локальный порт пробы для сервера из живого конфига: пинг идёт в свой инбаунд,
    /// поэтому соединение не рвётся, а замер — это RTT, а не «хендшейк + запрос».
    private var probePorts: [UUID: Int] = [:]
    /// Активный профиль: по нему восстанавливаем `final` после перезапуска конфига.
    private(set) var activeProfileID: UUID?
    /// Профиль маршрутизации: его папки компилируются в правила при сборке живого конфига.
    private var routePlan: RoutePlan?
    /// Служебные папки «Быстрых правил»: вклеиваются выше выбранного профиля.
    private var routeQuickPlan: RoutePlan?
    /// Скачанные наборы правил (имя → путь): на них ссылаются папки с атрибутом `rule_set`.
    private var routeRuleSetPaths: [String: String] = [:]
    private lazy var turnable = TurnableEngine { [weak self] line in
        Task { @MainActor in self?.append(line) }
    }

    /// Транспорт Turnable для WireTurn-профилей: sing-box ждёт его на 127.0.0.1:9000.
    static let turnablePort = 9000

    /// Результат замера скорости: скачивание и отдача.
    struct SpeedResult {
        var downMbps: Double
        var upMbps: Double
        var bytes: Int64
        var seconds: Double
    }

    /// Цель пинга и параметры теста скорости берём из настроек.
    static var pingTarget: String {
        UserDefaults.standard.string(forKey: "prefs.pingTarget") ?? "https://1.1.1.1/cdn-cgi/trace"
    }

    /// Таймаут одной пробы из настроек. Пусто — 5 секунд, как ядро по умолчанию,
    /// сверху — предел в 60 секунд, как url_test_timeout_ms в Throne PC.
    static var probeTimeoutMS: Int {
        let stored = UserDefaults.standard.integer(forKey: "prefs.testTimeoutSec")
        let seconds = stored > 0 ? min(stored, 60) : 5
        return seconds * 1_000
    }

    /// Сколько замеров запускать разом. 0 — без ограничения (все серверы сразу).
    static var pingConcurrency: Int {
        let stored = UserDefaults.standard.integer(forKey: "prefs.pingConcurrency")
        return stored > 0 ? min(stored, 50) : 0
    }

    /// Сколько секунд ждать подъёма Turnable (событие `first peer connected`),
    /// настройка «Ожидание Turnable», по умолчанию 30.
    static var turnableWaitSec: Int {
        let stored = UserDefaults.standard.integer(forKey: "prefs.turnableWaitSec")
        return stored > 0 ? min(stored, 120) : 30
    }

    /// Зеркала для теста скорости: берём первое, которое ответило.
    /// Cloudflare в России часто недоступен, поэтому TELE2 идёт первым.
    static var speedMirrors: [String] {
        let custom = UserDefaults.standard.string(forKey: "prefs.speedURL") ?? ""
        var list: [String] = []
        if !custom.isEmpty { list.append(custom) }
        // TELE2 с этого хоста не отвечает (проверено: code=000), Hetzner и
        // thinkbroadband тоже — рабочим остаётся Cloudflare.
        list.append("https://speed.cloudflare.com/__down")
        return list
    }

    static var speedUploadURL: String {
        UserDefaults.standard.string(forKey: "prefs.speedUploadURL") ?? "https://speed.cloudflare.com/__up"
    }

    static var speedMegabytes: Int {
        let stored = UserDefaults.standard.integer(forKey: "prefs.speedMB")
        return stored == 0 ? 10 : stored
    }

    /// Какое ядро сейчас работает — показываем в состоянии.
    @Published private(set) var activeCoreName = "—"
    /// Идёт серия проверок: интерфейс не должен показывать каждый проверяемый сервер как активный.
    @Published private(set) var probing = false
    /// Просьба остановить серию проверок или тестов скорости.
    private var cancelRequested = false
    /// Флаг отмены серии читают обработчики замера (checkSequential/checkAll).
    var isCancelRequested: Bool { cancelRequested }
    /// Задача текущего замера: отмена должна прерывать запросы, а не выставлять флаг.
    private var measurementTask: Task<Void, Never>?

    /// Серия проверок отдельной задачей: её можно прервать кнопкой отмены.
    func runCheckAll(profiles: [Profile], onFinish: (() -> Void)? = nil) {
        measurementTask?.cancel()
        measurementTask = Task { [weak self] in
            await self?.checkAll(profiles: profiles)
            guard !Task.isCancelled else { return }
            onFinish?()
        }
    }

    /// Тест скорости по всем серверам — тоже отдельной задачей.
    func runSpeedAll(profiles: [Profile]) {
        measurementTask?.cancel()
        measurementTask = Task { [weak self] in
            guard let self else { return }
            for profile in profiles where !Task.isCancelled {
                await self.measureSpeed(profile: profile)
            }
        }
    }

    /// Пинг одного сервера из строки списка. Идёт тем же путём, что и серия проверок:
    /// у endpoint-профилей свои таймауты, повторы и цель без DNS — а не «12 секунд на всё».
    func runCheck(profile: Profile) {
        // Серия уже идёт — не рвём её одиночным пингом: строка и так будет измерена ею.
        guard !bulkRunning else { return }
        measurementTask?.cancel()
        prepareRow(profile)
        measurementTask = Task { [weak self] in
            await self?.runSingle(profile)
        }
    }

    /// Строка под одиночный замер: прошлый результат стираем (на время замера только
    /// кружок, провал даст «Пинг не удался» без старого числа) и убираем из кэша.
    private func prepareRow(_ profile: Profile) {
        if let index = bulk.firstIndex(where: { $0.id == profile.id }) {
            bulk[index].result = nil
            bulk[index].note = nil
            bulk[index].failed = false
            bulk[index].done = false
        } else {
            bulk.append(BulkRow(id: profile.id, name: profile.name,
                                badge: profile.badge ?? profile.kind.title,
                                result: nil))
        }
        ProbeCache.remove(ids: [profile.id])
    }

    /// Пинг одного сервера с ожиданием итога: нужен там, где по результату сразу
    /// принимают решение (выход после подключения, перебор эндпоинтов WARP).
    /// Путь замера тот же, что у `runCheck`: своё ядро приложения.
    func checkOne(profile: Profile) async {
        guard !bulkRunning else { return }
        prepareRow(profile)
        await runSingle(profile)
    }

    private func runSingle(_ profile: Profile) async {
        let owned = !bulkRunning
        if owned {
            bulkRunning = true
            cancelRequested = false
        }
        await checkSequential([profile])
        if owned {
            bulkRunning = false
            probing = false
        }
    }

    /// Сброс результатов перед новой серией: старые пинги стираем.
    /// Раньше прошлый результат прятался за кружком, а при срыве возвращался —
    /// и строка показывала разом «Пинг не удался» и старый пинг. Теперь на время
    /// замера в строке только кружок; «Пинг не удался» — если пинга нет вовсе.
    func resetResults(for profiles: [Profile]) {
        for profile in profiles {
            if let index = bulk.firstIndex(where: { $0.id == profile.id }) {
                bulk[index].result = nil
                bulk[index].done = false
                bulk[index].failed = false
                bulk[index].note = nil
            } else {
                bulk.append(BulkRow(id: profile.id, name: profile.name,
                                    badge: profile.badge ?? profile.kind.title,
                                    result: nil, note: nil, done: false))
            }
        }
        // И кэш на диске: иначе старые цифры вернулись бы в список после перезапуска.
        ProbeCache.remove(ids: profiles.map { $0.id })
    }

    /// Записать итог пробы в строку.
    ///
    /// Успех — обновляем результат и кэш. Провал пробы — «Недоступен» с причиной
    /// в журнале (сервер реально не ответил); «Пинг не удался» ставят только
    /// отмена и пропуск (cancelMeasurements, markSkipped).
    private func applyOutcome(_ result: ProbeResult?, at index: Int, profileID: UUID) {
        if let result, result.ok {
            bulk[index].result = result
            bulk[index].failed = false
            bulk[index].note = nil
            ProbeCache.store(profileID, result: result)
            // Строка серии: видно в журнале и успешные замеры, а не только ошибки.
            if bulkRunning { append("итог: \(bulk[index].name) → \(result.summary)") }
        } else if Task.isCancelled {
            // Замер прервали кнопкой «стоп» — сервер не виноват: «Пинг отменён».
            // Именно Task.isCancelled, а не cancelRequested: флаг отмены остаётся
            // поднятым после «стоп» серии, и одиночный пинг после неё ошибочно
            // получал «Пинг отменён» (в логе — «нет ответа», а в строке отменён).
            bulk[index].result = nil
            bulk[index].failed = true
            bulk[index].note = ProbeResult.cancelled
            append("итог: \(bulk[index].name) → \(ProbeResult.cancelled)")
        } else {
            // Проба дошла до сервера и не получила ответа (или не уложилась в таймаут) —
            // это «Недоступен»: в отличие от «Пинг не удался» (отмена/пропуск), который
            // ставит cancelMeasurements и markSkipped. Причину пишем в журнал.
            let reason = (result?.error?.isEmpty == false ? result?.error : nil) ?? "нет ответа"
            var failed = ProbeResult()
            failed.ok = false
            failed.error = reason
            bulk[index].result = failed
            bulk[index].failed = false
            bulk[index].note = reason
            // Провал тоже в кэш: после перезапуска строка покажет тот же «Недоступен».
            ProbeCache.store(profileID, result: failed)
            append("пинг: \(bulk[index].name) → \(ProbeResult.unavailable): \(reason)")
        }
        bulk[index].done = true
    }

    /// Отмена с кнопки: прерываем задачу замера, её запросы и ядро.
    func cancelMeasurements() {
        cancelRequested = true
        measurementTask?.cancel()
        measurementTask = nil
        // Обрыв самой загрузки: без этого файл на 10 МБ доезжает до конца.
        Self.abortSpeedSession()
        // Отмена с кнопки: недомеренные строки остаются без пинга и получают
        // «Пинг не удался» — старые результаты стёрты на старте серии.
        for index in bulk.indices where !bulk[index].done {
            bulk[index].result = nil
            bulk[index].failed = true
            bulk[index].note = ProbeResult.cancelled
            bulk[index].done = true
        }
        if !bulk.isEmpty { append("проверка отменена (кнопка «стоп»)") }
        bulkRunning = false
        speedRunning = nil
        probing = false
        stop()
    }
    /// Когда поднялось текущее соединение — для «сколько сервер активен».
    @Published private(set) var connectedSince: Date?
    /// Сколько активный сервер держится (секунды), для карточки подключения.
    var uptime: Int {
        guard let connectedSince else { return 0 }
        return Int(Date().timeIntervalSince(connectedSince))
    }

    @Published private(set) var speed: [UUID: SpeedResult] = [:]
    /// Живой ход теста скорости (байт/с): пока идёт замер, число в строке растёт,
    /// как в спид-тесте. Ноль в направлении — его ещё не мерили (сначала вниз, потом вверх).
    @Published private(set) var speedLive: [UUID: SpeedLive] = [:]
    @Published private(set) var speedRunning: UUID?

    /// Текущая скорость по направлениям во время замера, байт/с.
    struct SpeedLive {
        var down: Double
        var up: Double
    }

    /// Локальный прокси активного ядра: sing-box — 7891, Xray — 7892.
    @Published private(set) var proxyPort: Int = ConfigBuilder.inboundPort

    /// Порт для проб: у sing-box тот же mixed-вход, у Xray — http-вход (8892),
    /// потому что его socks не понимает HTTP CONNECT, которым ходит Probe.
    @Published private(set) var probePort: Int = ConfigBuilder.inboundPort

    var socksAddress: String { "127.0.0.1:\(ConfigBuilder.inboundPort)" }

    /// Поднят ли транспорт Turnable (нужно для отчёта по профилям без wgConfig).
    var isTransportRunning: Bool { turnable.running }

    /// Нужен ли транспорту Turnable: WireTurn всегда, Turnable — только если есть ключи WG.
    static func needsTransport(_ profile: Profile) -> Bool {
        switch profile.kind {
        case .wireturn: return true
        case .turnable: return ConfigBuilder.hasWireGuard(profile.payload)
        default: return false
        }
    }

    /// Профили, которые sing-box умеет держать в одном конфиге.
    static let singboxKinds: Set<ProfileKind> = ConfigBuilder.poolableKinds

    /// Запуск профиля. `pool` — остальные серверы: они добавляются в тот же конфиг,
    /// чтобы пинги не требовали перезапуска ядра. `plan` — профиль маршрутизации: его папки
    /// становятся правилами в том же конфиге.
    /// Итоговый выход одиночного конфига: `route.final` из собранного JSON.
    private static func finalTag(in json: String) -> String? {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let route = root["route"] as? [String: Any] else { return nil }
        return route["final"] as? String
    }

    private func names(for tags: [UUID: String], in profiles: [Profile]) -> [String: String] {
        var names: [String: String] = [:]
        for profile in profiles {
            if let tag = tags[profile.id] { names[tag] = profile.name }
        }
        return names
    }

    /// `probing` — режим проверки: транспорт Turnable поднимается с одним пиром
    /// вместо восьми, потому что для замера задержки второго пути не нужно,
    /// а восемь relay-сессий VK — самая долгая часть старта.
    /// `peersLimited` — отдельно от `probing` управляет числом пиров: тест скорости
    /// при VPN тоже запускает своё ядро рядом с туннелем (probing: true), но мерить
    /// ему нужны все пиры, иначе скорость занижается.
    func start(profile: Profile, pool: [Profile] = [], plan: RoutePlan? = nil,
               quickPlan: RoutePlan? = nil,
               ruleSetPaths: [String: String] = [:],
               chainEntries: [UUID: UUID] = [:],
               probing: Bool = false,
               peersLimited: Bool? = nil) {
        // Системный туннель и ядро приложения живут вместе только ради серии замеров:
        // порты у них разные (Clash API 19091 против 19090, пробные входы сдвинуты),
        // а исходящие сокеты ядра приложения привязываются к физической сети, поэтому
        // замер идёт мимо туннеля, как без VPN. Для остального (подключение «из
        // приложения») два ядра по-прежнему не запускаем: трафик уже несёт расширение.
        let alongsideTunnel = LinkState.shared.tunnelConnected
        // Считаем один раз: раньше physicalName() вызывался трижды (журнал, проверка,
        // привязка), и на двухсимочном телефоне строка в журнале могла не совпасть
        // с тем интерфейсом, к которому реально привязались сокеты.
        let physical = InterfaceList.physicalName()
        if alongsideTunnel {
            append("замер при VPN: своё ядро, привязка к \(physical ?? "—")")
            guard probing || self.probing else {
                lastError = "включён системный VPN — сначала отключите его"
                append("старт: отклонён — трафик несёт системный туннель")
                return
            }
            // Без имени физического интерфейса привязать сокеты не к чему, и замер ушёл бы
            // в туннель: меряли бы активный сервер вместо проверяемого.
            guard physical != nil else {
                lastError = "физическая сеть не найдена — замер при VPN невозможен"
                append("старт: отклонён — нет физического интерфейса для обхода туннеля")
                return
            }
            ConfigBuilder.probeShift = 1000
        } else {
            ConfigBuilder.probeShift = 0
        }
        XrayConfig.portShift = ConfigBuilder.probeShift
        if let plan { routePlan = plan }
        routeQuickPlan = quickPlan
        if !ruleSetPaths.isEmpty { routeRuleSetPaths = ruleSetPaths }
        stop()
        // Профиль VLESS + XHTTP: sing-box такой транспорт не умеет, поднимаем Xray.
        if profile.kind == .xray {
            startXray(profile)
            return
        }
        // Профиль Turnable без ключей WireGuard — это только транспорт: запускаем Turnable
        // и честно говорим, что туннеля не будет. Если ключи подмешаны — идём общим путём.
        if profile.kind == .turnable && !ConfigBuilder.hasWireGuard(profile.payload) {
            startTransportOnly(profile)
            return
        }
        do {
            if Self.needsTransport(profile) {
                ConfigBuilder.wireturnMTU = wireturnMTU
                append("транспорт: MTU \(wireturnMTU)")
            } else {
                ConfigBuilder.wireturnMTU = nil
            }
            // Всё, что ядро умеет держать вместе, кладём в один конфиг: final = выбранный сервер.
            var candidates = pool.filter { Self.singboxKinds.contains($0.kind) }
            // Входы цепочек папок должны быть в том же конфиге: иначе detour некуда ставить.
            for entryID in chainEntries.values
            where !candidates.contains(where: { $0.id == entryID }) {
                if let entry = pool.first(where: { $0.id == entryID }),
                   Self.singboxKinds.contains(entry.kind) {
                    candidates.append(entry)
                }
            }
            let config: String
            // Ошибку сборки общего конфига больше не глотаем: без её текста в журнале
            // видно только «не собрался», и причину приходится угадывать.
            var pool: (json: String, tags: [UUID: String], probePorts: [UUID: Int], xrayPorts: [UUID: Int])?
            if !Self.needsTransport(profile), profile.kind != .chain, candidates.count > 1 {
                do {
                    pool = try ConfigBuilder.buildLive(profiles: candidates, selected: profile,
                                                       plan: routePlan, quickPlan: routeQuickPlan,
                                                       ruleSetPaths: routeRuleSetPaths,
                                                       chainEntries: chainEntries)
                } catch {
                    append("общий конфиг не собрался: \(error.localizedDescription)")
                }
            }
            if let built = pool {
                config = built.json
                liveTags = built.tags
                selectedTag = built.tags[profile.id]
                tagNames = names(for: built.tags, in: candidates)
                probePorts = built.probePorts
                append("ядро: \(candidates.count) серверов в одном конфиге, активен \(profile.name)")
                // Режим и наборы пишем в журнал: по этим двум строкам видно, почему
                // «Кроме России» или блокировка рекламы не сработали — не скачан набор
                // или режим другой, чем кажется.
                let mode = UserDefaults.standard.string(forKey: "prefs.routing") ?? "rules"
                let modeTitle = Prefs.RoutingMode(rawValue: mode)?.title ?? mode
                append("маршрут: \(routePlan?.name ?? "—"), папок \(routePlan?.rules.count ?? 0), режим «\(modeTitle)», наборов \(routeRuleSetPaths.count)")
            } else {
                // Цепочка всегда собирается одиночным конфигом — это не сбой.
                if !Self.needsTransport(profile), profile.kind != .chain, candidates.count > 1 {
                    append("общий конфиг не собрался — поднимаю один сервер")
                }
                config = try ConfigBuilder.build(profile: profile, plan: routePlan,
                                                 quickPlan: routeQuickPlan,
                                                 ruleSetPaths: routeRuleSetPaths)
                liveTags = [:]
                // Тег выхода в одиночном конфиге — из route.final: для WireGuard это
                // «wg-out». Без этой карты «Соединения» показывали сырой тег вместо proxy.
                let singleTag = Self.finalTag(in: config) ?? "proxy"
                selectedTag = singleTag
                tagNames = [singleTag: profile.name]
                probePorts = [:]
            }

            // WireTurn и Turnable-с-ключами: сначала транспорт, иначе wireguard-эндпоинту некуда стучаться.
            if Self.needsTransport(profile) {
                let kernelJSON = try Self.kernelConfigJSON(from: profile.payload,
                                                           peersLimit: (peersLimited ?? probing) ? 1 : nil)
                // Сводка конфига в журнал: по ней видно, чем один профиль отличается от другого
                // (шлюз, платформа, протокол, маршрут) — без неё «srtp handshake» не разобрать.
                append("wireturn: " + Self.turnableSummary(kernelJSON))
                try turnable.start(configJSON: kernelJSON,
                                   listen: "127.0.0.1:\(Self.turnablePort + ConfigBuilder.probeShift)")
                append("wireturn: транспорт поднят на 127.0.0.1:\(Self.turnablePort + ConfigBuilder.probeShift)")
            }

            try boot()
            guard let server else {
                throw NSError(domain: "orbita.engine", code: -1,
                              userInfo: [NSLocalizedDescriptionKey: "command server не создан"])
            }
            // checkConfig из API ядра убран: конфиг проверяется при старте сервиса,
            // и ошибка парсинга всё равно придёт от startOrReloadService.
            // Сокеты ядра привязываем к физическому интерфейсу: при поднятом VPN
            // иначе замер уходит в utun и меряет туннель вместо сервера.
            // Привязываем сокеты к физической сети только при поднятом VPN: без него
            // маршрут и так идёт мимо туннеля. Лишняя привязка без VPN оказалась вредной:
            // в логе 10:46 (VPN выключен) пул из 22 серверов целиком отвалился по таймауту,
            // хотя ядро поднималось и Xray-хелпер в том же прогоне ответил за 208 мс.
            let direct = ConfigBuilder.bindingToPhysical(config, interface: alongsideTunnel ? physical : nil)
            try server.startOrReloadService(direct, options: LibboxOverrideOptions())
            running = true
            lastError = nil
            if !probing {
                activeName = profile.name
                connectedSince = Date()
            }
            activeProfileID = profile.id
            activeCoreName = "sing-box"
            // Узел хендшейка — в журнал: ядро адрес не печатает, а без него мёртвый WARP не отличить
            // от «не разрешился домен».
            if let peer = ConfigBuilder.endpointPeerLine(profile) {
                append(peer)
            }
            append("старт: \(profile.name) [\(profile.kind.title)] → локально \(socksAddress)")
            if let note = profile.note {
                append("внимание: \(note)")
            }
        } catch {
            let described = Self.describe(error)
            lastError = described
            append("ошибка старта: \(described)")
            stop()
            running = false
        }
    }

    /// Во время серии проверок Xray работает вместе с sing-box (как в настольном Throne, где
    /// оба ядра стартуют одновременно), поэтому `stop()` его не гасит до конца серии.
    private var keepXray = false

    private func stopXrayIfIdle() {
        guard !keepXray, LibboxXrayIsRunning() else { return }
        var error: NSError?
        _ = LibboxXrayStop(&error)
        LibboxXraySetLogSink(nil)
        append("xray: остановлен")
    }

    /// Запуск Xray (VLESS + XHTTP): свой socks-инбаунд на 127.0.0.1:7892.
    private func startXray(_ profile: Profile) {
        do {
            guard let link = try? VLESSLink.parse(profile.payload) else {
                throw NSError(domain: "warden.xray", code: -1,
                              userInfo: [NSLocalizedDescriptionKey: "не разобрать vless-ссылку для Xray"])
            }
            let bind = LinkState.shared.tunnelConnected ? InterfaceList.physicalName() : nil
            let object = XrayConfig.build(link: link, interface: bind)
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
                  let json = String(data: data, encoding: .utf8)
            else { throw NSError(domain: "warden.xray", code: -2,
                                 userInfo: [NSLocalizedDescriptionKey: "не собрать JSON для Xray"]) }

            // Без приёмника логов ошибки Xray не видны: наружу приходит только «started».
            LibboxXraySetLogSink(XrayLogBridge.shared)

            var error: NSError?
            let ok = LibboxXrayStart(json, &error)
            guard ok else {
                let ns = error ?? NSError(domain: "warden.xray", code: -3,
                                          userInfo: [NSLocalizedDescriptionKey: "неизвестная ошибка"])
                throw NSError(domain: "warden.xray", code: ns.code,
                              userInfo: [NSLocalizedDescriptionKey: "Xray: \(ns.localizedDescription)"])
            }
            proxyPort = XrayConfig.socksPort + XrayConfig.portShift
            probePort = XrayConfig.httpPortBase + XrayConfig.portShift
            running = true
            lastError = nil
            activeName = profile.name
            activeProfileID = profile.id
            activeCoreName = "Xray"
            append("ядро: Xray (VLESS + XHTTP)")
            append("xray: запущен, socks 127.0.0.1:\(XrayConfig.socksPort + XrayConfig.portShift)")
            append("старт: \(profile.name) [\(profile.kind.title)] → локально 127.0.0.1:\(XrayConfig.socksPort + XrayConfig.portShift)")
        } catch {
            let described = Self.describe(error)
            lastError = described
            append("ошибка старта Xray: \(described)")
            stop()
        }
    }

    /// Проверка одного Turnable: авторизация VK, капча, SRTP-хендшейк с гейтвеем.
    private func startTransportOnly(_ profile: Profile) {
        do {
            try turnable.start(configJSON: profile.payload,
                               listen: "127.0.0.1:\(Self.turnablePort + ConfigBuilder.probeShift)")
            transportOnly = true
            activeName = profile.name
            activeCoreName = "WireTurn (транспорт)"
            running = false
            lastError = nil
            append("turnable: транспорт поднят на 127.0.0.1:\(Self.turnablePort + ConfigBuilder.probeShift)")
            append("turnable: транспорт работает — VK авторизация и SRTP-сессия подняты")
        } catch {
            let described = Self.describe(error)
            lastError = described
            append("ошибка транспорта Turnable: \(described)")
            stop()
        }
    }

    func stop() {
        transportOnly = false
        stopXrayIfIdle()
        activeProfileID = nil
        liveTags = [:]
        selectedTag = nil
        tagNames = [:]
        probePorts = [:]
        activeCoreName = "—"
        connectedSince = nil
        turnable.stop()
        stopXrayIfIdle()
        proxyPort = ConfigBuilder.inboundPort
        probePort = proxyPort
        guard let server else {
            running = false
            activeName = nil
            return
        }
        // close() закрывает только command-сервер; сам sing-box продолжает работать и держать
        // порт 7891 — поэтому сначала гасим сервис, иначе следующая смена сервера падает.
        do {
            _ = try server.closeService()
        } catch {
            append("стоп сервиса: \(Self.describe(error))")
        }
        server.close()
        self.server = nil
        self.platform = nil
        running = false
        activeName = nil
        append("остановлено")
    }

    /// Слушает ли ядро локальный порт. Если нет — «bad URL» и ошибки прокси
    /// относятся к неудачному старту ядра, а не к серверу.
    func isListening() -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(proxyPort).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")

        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    // MARK: - Проверка всех серверов

    struct BulkRow: Identifiable {
        let id: UUID
        let name: String
        let badge: String
        var result: ProbeResult?
        var note: String?
        var done = false
        /// Последняя попытка не удалась: прежний result (если был) сохраняем,
        /// а в строке вместо «Недоступен» пишем «Пинг не удался».
        var failed = false
    }

    @Published private(set) var bulk: [BulkRow] = []
    @Published private(set) var bulkRunning = false
    /// Идёт массовый «Пинг всех»: он меряется облегчённой пробой (только trace
    /// 1.1.1.1, без проверочной загрузки) — 64 КиБ на каждый из 23 серверов были бы
    /// лишними 1.4 МиБ за серию. Одиночный пинг и сторож проверяют передачу.
    private var quickSeries = false
    /// Идёт именно «Пинг всех» (серия), а не одиночный замер: список сортируется
    /// сразу по приходящим результатам, а ещё не проверенные строки уходят в конец.
    @Published private(set) var seriesRunning = false

    // MARK: - Замер канала (лестница объёмов)

    /// Одна ступень лестницы «Замера канала»: объём (КиБ) и свой предел времени (с).
    struct ChannelRung: Identifiable, Equatable {
        let id: UUID
        var kib: Int
        var seconds: Int

        init(id: UUID = UUID(), kib: Int, seconds: Int) {
            self.id = id
            self.kib = kib
            self.seconds = seconds
        }
    }

    /// Лестница по умолчанию — прежняя: 8 → 16 → 32 → 64 → 128 → 256 → 512 КиБ, по 20 с.
    static let defaultChannelPlan = "8:20,16:20,32:20,64:20,128:20,256:20,512:20"

    /// Лестница объёмов из настройки «Замер канала» («КиБ:с,…»); пусто — по умолчанию.
    static var channelLadder: [ChannelRung] {
        let stored = UserDefaults.standard.string(forKey: "prefs.channelPlan") ?? ""
        let rungs = parseChannelPlan(stored)
        return rungs.isEmpty ? parseChannelPlan(defaultChannelPlan) : rungs
    }

    /// «8:20,16:20» → ступени. Мусор пропускается, объём 1…10 240 КиБ,
    /// предел времени 2…300 с (пусто — 20 с). Предел щедрый: «не успел» не должен
    /// путаться с «оборвало».
    static func parseChannelPlan(_ raw: String) -> [ChannelRung] {
        var out: [ChannelRung] = []
        for part in raw.split(separator: ",") {
            let fields = part.split(separator: ":")
            guard let kib = Int(fields.first ?? ""), kib > 0 else { continue }
            let stored = fields.count > 1 ? (Int(fields[1]) ?? 0) : 0
            let seconds = min(max(stored > 0 ? stored : 20, 2), 300)
            out.append(ChannelRung(kib: min(kib, 10240), seconds: seconds))
        }
        return out
    }

    /// Ступени → строка настройки «КиБ:с,…» (для «prefs.channelPlan»).
    static func channelPlanText(_ rungs: [ChannelRung]) -> String {
        rungs.filter { $0.kib > 0 }
            .map { "\(min($0.kib, 10240)):\(min(max($0.seconds, 2), 300))" }
            .joined(separator: ",")
    }
    /// Пауза между серверами: после залпа на сотовой канал просаживается на десятки секунд.
    static let channelPause: TimeInterval = 3

    /// Строка «Замера канала» — один сервер.
    struct ChannelRow: Identifiable {
        let id: UUID
        let name: String
        let badge: String
        var steps: [ChannelStep] = []
        /// Объём шага, на котором лестница оборвалась (nil — не оборвалась).
        var brokenAt: Int?
        var note: String?
        var done = false
    }

    /// Сохранённая серия замера (история + экспорт).
    struct ChannelRun: Codable {
        var at: Date
        var network: String
        var rows: [ChannelRunRow]
    }

    struct ChannelRunRow: Codable {
        var name: String
        var kind: String
        var steps: [ChannelStep]
        var note: String?
    }

    @Published private(set) var channel: [ChannelRow] = []
    @Published private(set) var channelRunning = false
    @Published private(set) var channelHistory: [ChannelRun] = []

    /// Запуск «Замера канала» отдельной задачей (можно прервать кнопкой).
    func runChannelTest(profiles: [Profile]) {
        guard !channelRunning, !profiles.isEmpty else { return }
        cancelRequested = false
        measurementTask?.cancel()
        measurementTask = Task { [weak self] in
            await self?.channelTest(profiles: profiles)
        }
    }

    /// Остановить замер: флаг, отмена задачи, погасить своё ядро.
    func cancelChannelTest() {
        cancelRequested = true
        measurementTask?.cancel()
        measurementTask = nil
        stop()
        channelRunning = false
    }

    /// По очереди все серверы, каждый — лестница объёмов через свой пробный вход.
    /// Как одиночный пинг: своё ядро, привязка к физсети, VPN можно не выключать.
    /// Перетест одной строки «Замера канала» (кнопка у сервера): лестница заново
    /// только для него, остальные строки остаются как были.
    func retestChannel(profile: Profile) {
        guard !channelRunning else { return }
        cancelRequested = false
        measurementTask?.cancel()
        measurementTask = Task { [weak self] in
            await self?.channelTest(profiles: [profile], retest: true)
        }
    }

    private func channelTest(profiles: [Profile], retest: Bool = false) async {
        channelRunning = true
        if retest {
            // Только эту строку — заново; остальные результаты не трогаем.
            for profile in profiles {
                if let existing = channel.firstIndex(where: { $0.id == profile.id }) {
                    channel[existing] = ChannelRow(id: profile.id, name: profile.name, badge: profile.kind.title)
                } else {
                    channel.append(ChannelRow(id: profile.id, name: profile.name, badge: profile.kind.title))
                }
            }
        } else {
            channel = profiles.map { ChannelRow(id: $0.id, name: $0.name, badge: $0.kind.title) }
        }
        append("канал: старт, серверов \(profiles.count), лестница \(Self.channelLadder.map { String($0.kib) }.joined(separator: "/")) КиБ")
        for (index, profile) in profiles.enumerated() {
            if cancelRequested || Task.isCancelled { break }
            // Строку ищем по id: при перетесте порядок channel не совпадает с profiles.
            guard let row = channel.firstIndex(where: { $0.id == profile.id }) else { continue }
            channel[row].note = "идёт…"
            // Проба не нуждается в маршрутизации — как одиночный пинг.
            routePlan = nil
            routeQuickPlan = nil
            routeRuleSetPaths = [:]
            start(profile: profile, probing: true)
            guard await waitListening() else {
                channel[row].note = lastError ?? "ядро не слушает"
                channel[row].done = true
                stop()
                continue
            }
            if Self.needsTransport(profile) {
                let ready = await waitTurnableReady(limit: TimeInterval(Self.turnableWaitSec))
                if ready {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                } else {
                    channel[row].note = "Turnable не поднялся"
                    channel[row].done = true
                    stop()
                    continue
                }
            }
            for rung in Self.channelLadder {
                if cancelRequested || Task.isCancelled { break }
                let size = rung.kib
                let step = await Probe.channelStep(port: probePort, timeout: TimeInterval(rung.seconds),
                                                   bytes: size * 1024)
                channel[row].steps.append(step)
                let ms = step.millis ?? 0
                let secs = Double(ms) / 1000
                let kbps = ms > 0 ? step.received * 1000 / ms / 1024 : 0
                if step.ok {
                    append("канал: \(profile.name) — \(size) КиБ за \(String(format: "%.2f", secs)) с, \(kbps) КиБ/с")
                } else {
                    channel[row].brokenAt = size
                    append("канал: \(profile.name) — \(size) КиБ: \(step.error ?? "нет ответа") (дошло \(step.received) Б за \(String(format: "%.2f", secs)) с)")
                    break
                }
            }
            channel[row].note = nil
            channel[row].done = true
            stop()
            try? await Task.sleep(nanoseconds: 100_000_000)
            if index < profiles.count - 1 && !cancelRequested && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.channelPause * 1_000_000_000))
            }
        }
        append("канал: готово")
        channelRunning = false
        if cancelRequested || Task.isCancelled { return }
        // Перетест одной строки в историю не пишем: это не новый прогон.
        if !retest { saveChannelHistory() }
    }

    private static var channelHistoryFile: URL? {
        let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: true)
        return base?.appendingPathComponent("channel-history.json")
    }

    func loadChannelHistory() {
        guard let url = Self.channelHistoryFile,
              let data = try? Data(contentsOf: url),
              let runs = try? JSONDecoder().decode([ChannelRun].self, from: data) else { return }
        channelHistory = runs
    }

    private func saveChannelHistory() {
        let run = ChannelRun(at: Date(),
                             network: InterfaceList.physicalName() ?? "—",
                             rows: channel.map {
                                 ChannelRunRow(name: $0.name, kind: $0.badge, steps: $0.steps, note: $0.note)
                             })
        var runs = channelHistory
        runs.append(run)
        if runs.count > 30 { runs = Array(runs.suffix(30)) }
        channelHistory = runs
        guard let url = Self.channelHistoryFile, let data = try? JSONEncoder().encode(runs) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// CSV истории: по строке на шаг лестницы; срезы потока — в последней колонке.
    func channelCSV() -> String {
        var lines = ["at;network;server;kind;size_kib;ok;received;ms;ttfb_ms;error;samples_ms:bytes"]
        let fmt = ISO8601DateFormatter()
        for run in channelHistory {
            for row in run.rows {
                for step in row.steps {
                    let samples = step.samples.map { "\($0.ms):\($0.bytes)" }.joined(separator: ",")
                    let cols: [String] = [fmt.string(from: run.at), run.network, row.name, row.kind,
                                          String(step.sizeKiB), step.ok ? "1" : "0", String(step.received),
                                          step.millis.map(String.init) ?? "", step.ttfb.map(String.init) ?? "",
                                          (step.error ?? "").replacingOccurrences(of: ";", with: ","), samples]
                    lines.append(cols.joined(separator: ";"))
                }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Профили, задержку которых можно спросить прямо в живом конфиге: у каждого свой пробный
    /// вход, а route.rules ссылается и на outbound, и на endpoint — то есть WireGuard тоже.
    /// Раньше здесь были только VLESS/Hysteria2/Mieru/WG, а VMess, Trojan, Shadowsocks, TUIC
    /// и MasterDNS гонялись по очереди с перезапуском ядра на каждый — это и съедало время.
    /// Транспорт (WireTurn/Turnable) сюда не входит: его эндпоинт смотрит в общий
    /// 127.0.0.1:9000, а в параллельном пуле своего транспорта нет — он либо мёртв, либо
    /// (если 9000 держит расширение) уходит через чужой Turnable и приписывает чужой
    /// пинг и страну. Такие профили меряются по очереди своим Turnable.
    static let parallelKinds: Set<ProfileKind> = singboxKinds.subtracting([.wireturn, .turnable])

    /// Проверка всех серверов: сначала параллельно в уже поднятом ядре, потом WireGuard и Xray
    /// по очереди, и в самом конце WireTurn — он долгий (VK-авторизация, капча, SRTP).
    func checkAll(profiles: [Profile]) async {
        defer {
            ConfigBuilder.probeShift = 0
            XrayConfig.portShift = 0
        }
        guard !bulkRunning, !profiles.isEmpty else { return }
        bulkRunning = true
        seriesRunning = true
        probing = true
        quickSeries = true
        cancelRequested = false
        defer { bulkRunning = false; seriesRunning = false; probing = false; quickSeries = false }
        // Прошлые результаты сохраняем: на время серии строка показывает кружок,
        // а если замер не удался/прервался — старое значение не теряется.
        let old = bulk
        var next = old.filter { row in !profiles.contains(where: { $0.id == row.id }) }
        for profile in profiles {
            let previous = old.first(where: { $0.id == profile.id })
            next.append(BulkRow(id: profile.id, name: profile.name,
                                badge: profile.badge ?? profile.kind.title,
                                result: previous?.result ?? ProbeCache.result(for: profile.id)))
        }
        bulk = next
        let work = profiles
        // Под VPN ядро приложения встаёт на сдвинутые порты, в том числе Xray:
        // 7892/8892 может держать само расширение (активен XHTTP-сервер).
        if LinkState.shared.tunnelConnected { ConfigBuilder.probeShift = 1000 }
        XrayConfig.portShift = ConfigBuilder.probeShift

        // Путь замера один — и с VPN, и без: своё ядро приложения. При поднятом
        // туннеле оно встаёт рядом на сдвинутых портах (probeShift), сокеты привязаны
        // к физической сети — цифры те же, что без VPN. Пул туннеля («Приоритет»),
        // пробные входы расширения и Clash API для пинга не используются: замер не
        // зависит от того, что выбрано или лежит в приоритете.
        let xrayPorts = startXrayPool(work)
        keepXray = !xrayPorts.isEmpty
        async let xrayProbe = probeXray(work, ports: xrayPorts)
        let rest = await measure(work)
        let xrayLeft = await xrayProbe
        keepXray = false

        let plain = rest.filter { !Self.needsTransport($0) && $0.kind != .xray }
        let xray = xrayLeft.filter { $0.kind == .xray }
        let turnable = rest.filter { Self.needsTransport($0) }

        await checkSequential(plain)
        await checkSequential(xray)
        await checkSequential(turnable, limitTransport: true)
        append("проверка всех серверов завершена")
    }

    /// Общий конфиг Xray на все XHTTP-профили: один запуск ядра, у каждого сервера свой
    /// socks-вход. Возвращает порты; пустой словарь — поднять не удалось (тогда по одному).
    private func startXrayPool(_ profiles: [Profile]) -> [UUID: Int] {
        let targets = profiles.filter { $0.kind == .xray }
        guard !targets.isEmpty else { return [:] }
        var entries: [(id: UUID, link: VLESSLink)] = []
        for profile in targets {
            guard let link = try? VLESSLink.parse(profile.payload) else { continue }
            entries.append((profile.id, link))
        }
        guard !entries.isEmpty else { return [:] }
        let bind = LinkState.shared.tunnelConnected ? InterfaceList.physicalName() : nil
        let built = XrayConfig.buildPool(links: entries, interface: bind)
        var error: NSError?
        // Прошлый экземпляр мог остаться от одиночной проверки: два ядра Xray
        // в одном процессе не поднимаются («xray уже запущен»).
        if LibboxXrayIsRunning() {
            var stopError: NSError?
            _ = LibboxXrayStop(&stopError)
        }

        guard LibboxXrayStart(built.json, &error) else {
            let reason = error?.localizedDescription ?? "без текста"
            append("xray: общий конфиг не поднялся (\(reason)), проверю по одному")
            LogStore.shared.append("xray: ошибка пула — \(reason)")
            return [:]
        }
        append("xray: общее ядро на \(built.ports.count) серверов")
        return built.ports
    }

    /// Замер Xray-серверов через свои входы. Возвращает тех, кого померить не вышло.
    private func probeXray(_ profiles: [Profile], ports: [UUID: Int]) async -> [Profile] {
        guard !ports.isEmpty else { return profiles }
        var measured: Set<UUID> = []
        await withTaskGroup(of: (UUID, ProbeResult?).self) { group in
            for (id, port) in ports where !cancelRequested && !Task.isCancelled {
                group.addTask {
                    // Ядро только поднялось: даём секунду, чтобы входы начали слушать,
                    // и одна попытка с общим таймаутом (как в Throne).
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    // XHTTP идёт через CDN: TLS + HTTP/2 + packet-up на слабой сотовой сети
                    // не укладываются в T — как у эндпоинтов, даём T + 5 с. Повтора нет:
                    // одна попытка на сервер.
                    return (id, await Probe.timedQuick(port: port, timeout: Probe.baseTimeout + 5))
                }
            }
            for await (id, result) in group {
                measured.insert(id)
                guard let row = bulk.firstIndex(where: { $0.id == id }) else { continue }
                applyOutcome(result, at: row, profileID: id)
            }
        }
        if !measured.isEmpty { append("xray: замерено \(measured.count)") }
        return profiles.filter { $0.kind != .xray || !measured.contains($0.id) }
    }

    /// Параллельный замер. Если ядро уже держит все серверы в живом конфиге — пингуем
    /// каждый через его собственный инбаунд (`probe-<tag>` → правило → этот сервер).
    /// Возвращает профили, которые так проверить нельзя.
    private func measure(_ profiles: [Profile]) async -> [Profile] {
        let targets = profiles.filter { Self.parallelKinds.contains($0.kind) }
        let rest = profiles.filter { !Self.parallelKinds.contains($0.kind) }
        guard !targets.isEmpty else { return rest }

        var needPool = !running
        if !needPool {
            for profile in targets where liveTags[profile.id] == nil {
                needPool = true
                break
            }
        }
        // Ядро, поднятое серией пинга, обязано гаситься на выходе: иначе после
        // «Пинг всё» из одних параллельных серверов stop() никем не вызывается,
        // running остаётся true, и кнопка питания показывает включённый VPN.
        var startedCore = false
        defer { if startedCore { stop() } }
        if needPool {
            let pool = profiles.filter { Self.parallelKinds.contains($0.kind) }
            guard let anchor = pool.first(where: { $0.id == activeProfileID }) ?? pool.first else {
                return profiles
            }
            start(profile: anchor, pool: pool)
            guard running else { return profiles }
            startedCore = true
        }

        // Ждём, пока ядро откроет порты: и основной, и пробные поднимаются вместе.
        guard await waitListening() else { return profiles }

        let available = targets.filter { probePorts[$0.id] != nil }
        var measured: Set<UUID> = []
        // Одна попытка на сервер, как в Throne PC: обычным — T (настройка, 5 с),
        // эндпоинтам — T + 5 с на хендшейк. Без второй пачки и надбавок.
        let base = max(2.0, Probe.baseTimeout)
        let endpointTimeout = base + 5
        let limit = Self.pingConcurrency
        // Массовый «Пинг всех» меряется облегчённой пробой (см. quickSeries).
        let quick = quickSeries
        var queue = available
        while !queue.isEmpty && !cancelRequested && !Task.isCancelled {
            let size = limit > 0 ? min(limit, queue.count) : queue.count
            let batch = Array(queue.prefix(size))
            queue.removeFirst(size)
            let byID = Dictionary(uniqueKeysWithValues: batch.map { ($0.id, $0) })
        await withTaskGroup(of: (UUID, ProbeResult?, Double).self) { group in
            for profile in batch where !cancelRequested && !Task.isCancelled {
                guard let port = probePorts[profile.id] else { continue }
                let addressOnly = ConfigBuilder.isEndpointProfile(profile) || LinkState.shared.tunnelConnected
                let timeout: Double = ConfigBuilder.isEndpointProfile(profile) ? endpointTimeout : base
                group.addTask {
                    let clock = Date()
                    let result = quick
                        ? await Probe.timedQuick(port: port, timeout: timeout, addressOnly: addressOnly)
                        : await Probe.timed(port: port, timeout: timeout, addressOnly: addressOnly)
                    return (profile.id, result, Date().timeIntervalSince(clock))
                }
            }
            for await (id, result, elapsed) in group {
                guard let profile = byID[id],
                      let row = bulk.firstIndex(where: { $0.id == id }) else { continue }
                if result?.ok == true {
                    measured.insert(id)
                    applyOutcome(result, at: row, profileID: id)
                    continue
                }
                if ConfigBuilder.isEndpointProfile(profile) {
                    // Эндпоинт не ответил за отведённые T+5 с в пуле — это уже полный
                    // замер: повторять его последовательно (старт ядра заново и ещё до
                    // T+5 с) незачем, иначе один мёртвый WARP стоил 20 с. В очередь
                    // отдаём только быстрый сбой: пул дал порт, а проба сорвалась
                    // сразу (конфиг не поднялся) — там повтор своим ядром оправдан.
                    if elapsed >= endpointTimeout * 0.75 {
                        measured.insert(id)
                        applyOutcome(result, at: row, profileID: id)
                    }
                    continue
                }
                // Обычный провалился — это и есть результат: одна попытка, как в Throne.
                measured.insert(id)
                applyOutcome(result, at: row, profileID: id)
            }
        }
        }
        append("параллельный пинг: \(measured.count) серверов")

        // Кого нельзя проверить своим входом (WireGuard-эндпоинты, панельные JSON без
        // outbound'а) — отдаём в поочерёдную проверку, иначе строка осталась бы без ответа.
        var remaining = rest
        for profile in targets where !measured.contains(profile.id) {
            if !remaining.contains(where: { $0.id == profile.id }) { remaining.append(profile) }
        }
        return remaining
    }

    /// Поочерёдная проверка: старт профиля → проба → стоп.
    private func checkSequential(_ profiles: [Profile], limitTransport: Bool = false) async {
        guard !profiles.isEmpty else { return }
        // В «Пинге всех» — облегчённая проба (только trace), в одиночном — проверка передачи.
        let quick = quickSeries
        var wireturnChecked = 0
        for profile in profiles {
            if cancelRequested || Task.isCancelled { return }
            guard let index = bulk.firstIndex(where: { $0.id == profile.id }) else { continue }
            append("проверка: \(profile.name) [\(profile.kind.title)]")
            if limitTransport, Self.needsTransport(profile) {
                if wireturnChecked >= 8 {
                    markSkipped(profile, "в серии пропущен: не больше 8 VK-авторизаций подряд")
                    continue
                }
                wireturnChecked += 1
            }
            // Проба не нуждается в маршрутизации: без правил и наборов конфиг
            // собирается и стартует заметно быстрее.
            routePlan = nil
            routeQuickPlan = nil
            routeRuleSetPaths = [:]
            // Замер задержки: транспорт Turnable поднимаем с одним пиром.
            start(profile: profile, probing: true)
            guard await waitListening() else {
                applyOutcome(ProbeResult(ok: false, error: lastError ?? "ядро не слушает \(socksAddress)"),
                             at: index, profileID: profile.id)
                stop()
                continue
            }
            let transport = Self.needsTransport(profile)
            let endpointKind = ConfigBuilder.isEndpointProfile(profile) || LinkState.shared.tunnelConnected
            // Как в Throne PC: одна попытка, T из настроек (5 с); эндпоинтам +5 с на
            // хендшейк. Никаких повторов до дедлайна и надбавок на многошаговую пробу.
            let base = max(2.0, Probe.baseTimeout)
            if transport {
                // Turnable: сначала ждём событие подъёма транспорта (`first peer connected`),
                // а не таймер; предел — настройка «Ожидание Turnable» (по умолчанию 30 с).
                let waitStarted = Date()
                let ready = await waitTurnableReady(limit: TimeInterval(Self.turnableWaitSec))
                let waited = String(format: "%.1f", Date().timeIntervalSince(waitStarted))
                if ready {
                    append("turnable: подъём занял \(waited) с")
                    // Пул пиров набран (или с первого пира прошло 3 с) — секунда на
                    // первый пакет: с прежними 0.2 с хендшейк иногда уходил в момент
                    // перестройки путей и терялся.
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                } else {
                    var reason = "Turnable не поднялся за \(Self.turnableWaitSec) с"
                    if turnable.quotaExhausted { reason = TurnableEngine.quotaMessage }
                    applyOutcome(ProbeResult(ok: false, error: reason),
                                 at: index, profileID: profile.id)
                    stop()
                    continue
                }
            }
            // Транспорту +15 с: после VK-авторизации и SRTP хендшейк через TURN не
            // укладывается ни в T, ни в T+10 (холодный путь Turnable на ПК доходил
            // до 10.7 с, а на телефоне judith turnable проходил за 9–16 с при окне 15 с),
            // а ретрансмит WG-хендшейка идёт через 5 с. Время проверки передачи (4 с)
            // в этот запас не входит: оно сверху.
            let timeout: TimeInterval
            if transport {
                timeout = base + 15
            } else if ConfigBuilder.isEndpointProfile(profile) {
                timeout = base + 5
            } else {
                timeout = base
            }
            var result = (quick
                ? await Probe.timedQuick(port: probePort, timeout: timeout, addressOnly: endpointKind)
                : await Probe.timed(port: probePort, timeout: timeout, addressOnly: endpointKind))
                ?? ProbeResult(ok: false, error: "таймаут проверки")
            // Транспорт потерял все пиры посреди пробы (сессия VK Teams лопнула):
            // на ПК такой случай лечил только перезапуск инстанса Turnable. Одна
            // повторная попытка в этой же пробе: новый инстанс → готовность → проба.
            if transport, !result.ok, !turnable.quotaExhausted, !turnable.settled {
                append("turnable: транспорт потерял пиры — перезапуск")
                start(profile: profile, probing: true)
                if await waitListening(),
                   await waitTurnableReady(limit: TimeInterval(Self.turnableWaitSec)) {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    result = (quick
                        ? await Probe.timedQuick(port: probePort, timeout: timeout, addressOnly: endpointKind)
                        : await Probe.timed(port: probePort, timeout: timeout, addressOnly: endpointKind))
                        ?? ProbeResult(ok: false, error: "таймаут проверки")
                } else {
                    result = ProbeResult(ok: false, error: "перезапуск Turnable не удался")
                }
            }
            if transport, !result.ok,
               (result.error == nil || result.error == "нет ответа" || result.error == "таймаут проверки") {
                // Транспорт поднялся, а туннель через него не ответил — это не «не поднялся»:
                // причина видна сразу, без разбора журнала.
                if turnable.quotaExhausted {
                    result.error = TurnableEngine.quotaMessage
                } else if turnable.peers == 0 {
                    result.error = "транспорт умер — пиров 0"
                } else {
                    result.error = "транспорт поднят, туннель не ответил"
                }
            }
            applyOutcome(result, at: index, profileID: profile.id)
            stop()
            // `stop()` гасит сервис синхронно; короткая пауза — только чтобы ядро
            // успело отпустить порт перед следующим стартом (было 300 мс).
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Ждём готовность транспорта Turnable, не таймер: пул пиров набран
    /// (`active peers … to=10 wanted=10`) или с первого пира прошло 3 с.
    /// `limit` — только предел ожидания из настройки (по умолчанию 30 с).
    private func waitTurnableReady(limit: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(limit)
        while Date() < deadline {
            if turnable.settled { return true }
            // Квота VK на TURN-аллокации исчерпана: ждать нечего — новую сессию не дадут.
            if turnable.quotaExhausted { return false }
            if cancelRequested || Task.isCancelled { return false }
            if !turnable.running { return false }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return turnable.settled
    }

    /// Проверка уже поднятого соединения: IP, страна и пинг без перезапуска ядра.
    /// Вызывается автоматически после подключения, чтобы карточка сразу показывала выход.
    func probeActive(profile: Profile) async {
        guard running, !transportOnly else { return }
        let port = probePort
        let base = max(2.0, Probe.baseTimeout)
        let transport = Self.needsTransport(profile)
        if transport {
            _ = await waitTurnableReady(limit: TimeInterval(Self.turnableWaitSec))
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        // Как в одиночном пинге: Turnable +15 с (холодный путь/хендшейк), эндпоинтам +5 с.
        let timeout: TimeInterval
        if transport {
            timeout = base + 15
        } else if ConfigBuilder.isEndpointProfile(profile) {
            timeout = base + 5
        } else {
            timeout = base
        }
        var result = await Probe.timed(port: port, timeout: timeout,
                                       addressOnly: ConfigBuilder.isEndpointProfile(profile))
            ?? ProbeResult(ok: false, error: "нет ответа")
        if transport, !result.ok, turnable.quotaExhausted {
            result.error = TurnableEngine.quotaMessage
        }
        if result.ok { ProbeCache.store(profile.id, result: result) }
        if let index = bulk.firstIndex(where: { $0.id == profile.id }) {
            applyOutcome(result, at: index, profileID: profile.id)
        } else {
            bulk.append(BulkRow(id: profile.id, name: profile.name,
                                badge: profile.badge ?? profile.kind.title))
            applyOutcome(result, at: bulk.count - 1, profileID: profile.id)
        }
        append("выход: \(profile.name) → \(result.summary)")
    }

    /// Замер скорости: скачиваем и отправляем файл через этот сервер.
    /// Это честный тест трафика, поэтому он поднимает именно выбранный профиль,
    /// и активное соединение на время замера прерывается.
    func measureSpeed(profile: Profile) async {
        guard speedRunning == nil else { return }
        cancelRequested = false
        speedRunning = profile.id
        defer {
            speedRunning = nil
            speedLive[profile.id] = nil
        }
        let wasActive = activeProfileID == profile.id
        // При поднятом VPN — своё ядро рядом с туннелем (как у пинга): сокеты
        // привязаны к физической сети, замер идёт мимо туннеля и не рвёт активное
        // соединение. Без VPN — обычный запуск профиля.
        let alongsideTunnel = LinkState.shared.tunnelConnected
        // Пиров у Turnable не ограничиваем: для скорости нужны все, а не один, как у пинга.
        start(profile: profile, probing: alongsideTunnel, peersLimited: false)
        guard await waitListening() else {
            lastError = "скорость: ядро не слушает \(socksAddress)"
            return
        }
        let port = probePort
        let megabytes = Self.speedMegabytes
        // Живой ход замера: пока идёт скачивание, в строке растёт ↓ (как в спид-тесте),
        // затем во время отдачи — ↑ рядом с итоговым ↓.
        speedLive[profile.id] = SpeedLive(down: 0, up: 0)

        guard let download = await Self.download(megabytes: megabytes, port: port,
                                                 onProgress: { [weak self] rate in
            Task { @MainActor [weak self] in
                self?.speedLive[profile.id] = SpeedLive(down: rate, up: 0)
            }
        }) else {
            // Ноль трафика — ещё не приговор серверу: пинг отделяет «мёртв» от «живой, но не пропускает».
            await reportNoTraffic(profile: profile, port: port)
            if !wasActive { stop() }
            return
        }
        // Скачивание готово — показываем сразу, не дожидаясь отдачи.
        speed[profile.id] = SpeedResult(downMbps: download.mbps, upMbps: 0,
                                        bytes: download.bytes, seconds: download.seconds)
        speedLive[profile.id] = SpeedLive(down: download.mbps * 125_000, up: 0)
        let upload = await Self.upload(megabytes: max(megabytes / 2, 1), port: port,
                                       onProgress: { [weak self] rate in
            Task { @MainActor [weak self] in
                self?.speedLive[profile.id] = SpeedLive(down: download.mbps * 125_000, up: rate)
            }
        })
        speed[profile.id] = SpeedResult(downMbps: download.mbps,
                                        upMbps: upload?.mbps ?? 0,
                                        bytes: download.bytes + (upload?.bytes ?? 0),
                                        seconds: download.seconds + (upload?.seconds ?? 0))
        let down = String(format: "%.1f", download.mbps)
        let up = upload.map { String(format: "%.1f", $0.mbps) } ?? "—"
        append("скорость: \(profile.name) → ↓ \(down) Мбит/с · ↑ \(up) Мбит/с")
        if !wasActive { stop() }
    }

    /// Замер не дал ни байта: пинг отделяет «сервер мёртв» от «сервер жив, но трафик не идёт».
    private func reportNoTraffic(profile: Profile, port: Int) async {
        let seconds = max(3.0, Double(Self.probeTimeoutMS) / 1_000)
        let result = await Probe.timed(port: port,
                                       timeout: seconds,
                                       addressOnly: ConfigBuilder.isEndpointProfile(profile))
        if result?.ok == true {
            // Живой, но не пропускает: показываем честные нули вместо пустой строки.
            speed[profile.id] = SpeedResult(downMbps: 0, upMbps: 0, bytes: 0, seconds: 0)
            append("скорость: \(profile.name) → трафик 0, но сервер отвечает на пинг")
            return
        }
        // Ни трафика, ни пинга: сервер не работает — строка в списке должна это показать.
        setBulk(profile, result: ProbeResult(ok: false, error: "не отвечает на пинг"))
        append("скорость: \(profile.name) → ни трафика, ни пинга — сервер не работает")
    }

    /// Проба, выполненная расширением: пишем в ту же строку, что и свои замеры.
    func applyProbe(_ result: ProbeResult, for profile: Profile) {
        setBulk(profile, result: result)
    }

    /// Строка серии без результата, но с причиной: чтобы в списке не висела пустота.
    func markSkipped(_ profile: Profile, _ reason: String) {
        guard let index = bulk.firstIndex(where: { $0.id == profile.id }) else { return }
        // Пропуск — не «Недоступен»: сервер не проверяли. Это «Пинг не удался»
        // с причиной в журнале.
        bulk[index].result = nil
        bulk[index].failed = true
        bulk[index].note = reason
        bulk[index].done = true
        append("пинг: \(profile.name) → пропущен: \(reason)")
    }

    /// Отметить начало пробы из расширения: в строке появится кружок, как у своих серий.
    func markProbing(_ profile: Profile) {
        // Одиночный пинг после «стоп» серии — это новый замер, старая отмена не действует.
        if !bulkRunning { cancelRequested = false }
        if let index = bulk.firstIndex(where: { $0.id == profile.id }) {
            bulk[index].result = nil
            bulk[index].done = false
            bulk[index].failed = false
            bulk[index].note = nil
        } else {
            bulk.append(BulkRow(id: profile.id, name: profile.name,
                                badge: profile.badge ?? profile.kind.title,
                                result: nil))
        }
        ProbeCache.remove(ids: [profile.id])
    }

    /// Замер скорости при поднятом туннеле: трафик приложения уже идёт через него,
    /// поэтому качаем напрямую, без своего ядра и без выбора сервера.
    func measureTunnelSpeed(profile: Profile, megabytes: Int) async {
        guard speedRunning == nil else { return }
        speedRunning = profile.id
        defer { speedRunning = nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 120
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration)
        guard let base = Self.speedMirrors.first,
              let url = URL(string: base + (base.contains("?") ? "&" : "?") + "bytes=" + String(megabytes * 1_000_000))
        else { return }
        let clock = Date()
        guard let (data, _) = try? await session.data(from: url), data.count > 100_000 else {
            append("скорость: \(profile.name) → загрузка через туннель не удалась")
            return
        }
        let seconds = max(Date().timeIntervalSince(clock), 0.001)
        let mbps = Double(data.count) * 8 / seconds / 1_000_000
        speed[profile.id] = SpeedResult(downMbps: mbps, upMbps: 0,
                                        bytes: Int64(data.count), seconds: seconds)
        append("скорость: \(profile.name) → ↓ " + String(format: "%.1f", mbps) + " Мбит/с через туннель")
    }

    /// Скорость, замеренная расширением через пробный вход сервера: выход не переключался.
    func setSpeed(_ profile: Profile, mbps: Double, bytes: Int, seconds: Double) {
        speed[profile.id] = SpeedResult(downMbps: mbps, upMbps: 0,
                                        bytes: Int64(bytes), seconds: seconds)
        append("скорость: \(profile.name) → ↓ " + String(format: "%.1f", mbps) + " Мбит/с через туннель")
    }

    /// Адрес замера для расширения: тот же, что у приложения, чтобы цифры сравнивались.
    static func speedURL(megabytes: Int) -> String? {
        guard let base = speedMirrors.first else { return nil }
        return base + (base.contains("?") ? "&" : "?") + "bytes=" + String(megabytes * 1_000_000)
    }

    /// Записать результат пробы в строку списка, создав её при необходимости.
    private func setBulk(_ profile: Profile, result: ProbeResult) {
        if let index = bulk.firstIndex(where: { $0.id == profile.id }) {
            applyOutcome(result, at: index, profileID: profile.id)
        } else {
            bulk.append(BulkRow(id: profile.id, name: profile.name,
                                badge: profile.badge ?? profile.kind.title))
            applyOutcome(result, at: bulk.count - 1, profileID: profile.id)
        }
    }

    private struct Leg {
        let mbps: Double
        let bytes: Int64
        let seconds: Double
    }

    private static func proxySession(port: Int) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 120
        configuration.connectionProxyDictionary = Probe.proxySettings(port: port)
        let session = URLSession(configuration: configuration)
        // Держим текущую сессию, чтобы отмена могла её оборвать: снятие Task не прерывает
        // уже начатую загрузку на 10 МБ — она доедет до конца (до 120 с), и кнопка
        // «отмена» выглядит неработающей.
        speedSessionLock.lock()
        speedSession?.invalidateAndCancel()
        speedSession = session
        speedSessionLock.unlock()
        return session
    }

    private static var speedSession: URLSession?
    private static let speedSessionLock = NSLock()

    /// Оборвать текущий замер скорости, если он идёт.
    static func abortSpeedSession() {
        speedSessionLock.lock()
        speedSession?.invalidateAndCancel()
        speedSession = nil
        speedSessionLock.unlock()
    }

    /// Конфигурация сессии для замера скорости: через локальный вход ядра.
    private static func speedConfiguration(port: Int) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 120
        configuration.connectionProxyDictionary = Probe.proxySettings(port: port)
        return configuration
    }

    /// Запомнить сессию замера, чтобы «отмена» могла её оборвать.
    private static func registerSpeedSession(_ session: URLSession) {
        speedSessionLock.lock()
        speedSession?.invalidateAndCancel()
        speedSession = session
        speedSessionLock.unlock()
    }

    /// Скачивание с прогрессом: скорость сообщается по ходу (каждые ~0,2 с),
    /// чтобы в строке число росло, как в спид-тесте.
    private static func download(megabytes: Int, port: Int,
                                 onProgress: @escaping (Double) -> Void) async -> Leg? {
        let bytes = megabytes * 1_000_000
        for mirror in speedMirrors {
            let candidate = mirror.contains("%d") ? mirror.replacingOccurrences(of: "%d", with: String(bytes))
                : mirror + (mirror.contains("?") ? "&" : "?") + "bytes=" + String(bytes)
            guard let url = URL(string: candidate) else { continue }
            let clock = Date()
            let payload: Data? = await withCheckedContinuation { cont in
                let transfer = SpeedTransfer(onProgress: onProgress)
                transfer.start(URLRequest(url: url),
                               configuration: speedConfiguration(port: port),
                               register: { registerSpeedSession($0) }) { data, response in
                    let status = response?.statusCode ?? 0
                    cont.resume(returning: status < 400 ? data : nil)
                }
            }
            guard let payload, payload.count > 100_000 else { continue }
            let seconds = max(Date().timeIntervalSince(clock), 0.001)
            return Leg(mbps: Double(payload.count) * 8 / seconds / 1_000_000,
                       bytes: Int64(payload.count),
                       seconds: seconds)
        }
        return nil
    }

    private static func upload(megabytes: Int, port: Int,
                               onProgress: @escaping (Double) -> Void) async -> Leg? {
        guard let url = URL(string: speedUploadURL) else { return nil }
        let payload = Data(count: megabytes * 1_000_000)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let transfer = SpeedTransfer(onProgress: onProgress)
        let session = URLSession(configuration: speedConfiguration(port: port),
                                 delegate: transfer, delegateQueue: nil)
        registerSpeedSession(session)
        let clock = Date()
        guard let (_, response) = try? await session.upload(for: request, from: payload,
                                                            delegate: transfer) else { return nil }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status < 400 else { return nil }
        let seconds = max(Date().timeIntervalSince(clock), 0.001)
        return Leg(mbps: Double(payload.count) * 8 / seconds / 1_000_000,
                   bytes: Int64(payload.count),
                   seconds: seconds)
    }

    /// Проверка одного профиля идёт через `checkSequential` (см. `runCheck`): у endpoint-профилей
    /// там свои таймауты, повторы и цель без DNS. Отдельный упрощённый путь удалён — он мерил
    /// WireGuard теми же 12 секундами, что и VLESS, и всегда показывал «Недоступен».

    /// Ждём, пока ядро откроет локальный порт (до 10 с), не блокируя интерфейс.
    /// Порт локального входа для сервера: у активного — основной, у остальных —
    /// пробный (он существует, только когда ядро держит пул серверов).

    /// Пересобирает ядро с пулом серверов, чтобы у каждого появился свой пробный вход.
    /// Нужно тесту трафика через конкретный сервер; счётчики сессии при этом не теряются.
    @discardableResult

    private func waitListening() async -> Bool {
        // Пока ядро не слушает — проба бессмысленна. Если пользователь задал свой
        // таймаут, уважаем его (но не меньше трёх секунд: старт ядра быстрее не бывает).
        let stored = UserDefaults.standard.integer(forKey: "prefs.testTimeoutSec")
        // Ожидание «ядро начало слушать» — не дольше минуты, иначе интерфейс повиснет.
        // Опрос раз в 100 мс: ядро обычно открывает порт за 0.2–0.3 с, а шаг в
        // полсекунды добавлял к каждому последовательному старту до 0.4 с впустую.
        let attempts = stored > 0 ? min(max(30, stored * 10), 600) : 100
        for _ in 0..<attempts {
            if running, isListening() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    /// Короткая сводка kernel-конфига Turnable для журнала: шлюз, платформа, протокол,
    /// число пиров и маршрут — чтобы по логу отличать профили друг от друга.
    private static func turnableSummary(_ json: String) -> String {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return "конфиг не разобран"
        }
        let config = root["config"] as? [String: Any] ?? root
        let gateway = config["gateway"] as? String ?? "—"
        let platform = config["platform_id"] as? String ?? "—"
        let proto = config["proto"] as? String ?? "—"
        let peers = (config["peers"] as? NSNumber)?.intValue ?? 0
        let route = config["selected_route_id"] as? String ?? "—"
        let routes = (config["routes"] as? [Any])?.count ?? 0
        return "шлюз \(gateway) · \(platform)/\(proto) · пиров \(peers) · маршрут \(route) (всего \(routes))"
    }

    private static func kernelConfigJSON(from payload: String,
                                         peersLimit: Int? = nil) throws -> String {
        guard let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any],
              var kernel = root["kernel"] as? [String: Any] else {
            throw NSError(domain: "orbita.turnable", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "в wireturn-профиле нет kernel-конфига"])
        }
        // relay/direct-клиент Turnable: "peers" — число relay-сессий на старте,
        // допускается любое >= 1 (pkg/connection/relay/config.go Validate).
        if let peersLimit {
            // В панелях встречаются обе формы: peers на верхнем уровне клиента
            // и внутри providers["<id>"]. Правим ту, что есть.
            func trimmed(_ value: Any?) -> Int? {
                guard let current = value as? Int, current > 0 else { return nil }
                return max(1, min(peersLimit, current))
            }
            if let peers = trimmed(kernel["peers"]) { kernel["peers"] = peers }
            if var providers = kernel["providers"] as? [String: Any] {
                for (key, raw) in providers {
                    guard var entry = raw as? [String: Any],
                          let peers = trimmed(entry["peers"]) else { continue }
                    entry["peers"] = peers
                    providers[key] = entry
                }
                kernel["providers"] = providers
            }
        }
        guard let json = try? JSONSerialization.data(withJSONObject: kernel, options: [.sortedKeys]),
              let text = String(data: json, encoding: .utf8)
        else {
            throw NSError(domain: "orbita.turnable", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "в wireturn-профиле нет kernel-конфига"])
        }
        return text
    }

    private func boot() throws {
        let container = try FileManager.default.url(for: .applicationSupportDirectory,
                                                    in: .userDomainMask,
                                                    appropriateFor: nil,
                                                    create: true)
        let base = container.appendingPathComponent("libbox", isDirectory: true)
        let working = base.appendingPathComponent("working", isDirectory: true)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("libbox-temp", isDirectory: true)

        // Транспорт Turnable готовим один раз: каталог + неинтерактивный режим (капчи без браузера).
        try? TurnableEngine.prepare(basePath: base,
                                   debug: UserDefaults.standard.bool(forKey: "prefs.coreDebug"))

        // В приложении лимит памяти расширения не нужен: LibboxSetMemoryLimit из API убран,
        // а SetupOptions памяти не касается — ведём себя как обычный клиент.

        let platform = DevPlatform { [weak self] text in
            Task { @MainActor in self?.append(text) }
        }
        self.platform = platform

        // Через LibboxBoot: внутри LiveContainer unix-сокет libbox не влезает в лимит пути.
        server = try LibboxBoot.start(base: base, working: working, temp: temp,
                                      debug: true, oomKiller: false, platform: platform)
        append("ядро: \(LibboxVersion())")
    }

    private func append(_ line: String) {
        LogStore.shared.append(Self.stripANSI(line))
    }

    /// sing-box пишет логи с ANSI-последовательностями — в Text их видно как `[36mINFO[0m`.
    private static func stripANSI(_ text: String) -> String {
        // Быстрый путь: регулярка с `replacingOccurrences` компилируется на каждый
        // вызов, а строк без ANSI — почти все; сотни лишних компиляций в секунду
        // тормозили главный поток.
        guard text.contains("\u{001B}") else { return text }
        return text.replacingOccurrences(of: "\u{001B}\\[[0-9;]*m",
                                         with: "",
                                         options: .regularExpression)
    }

    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.localizedDescription) [\(ns.domain) \(ns.code)]"
    }
}

/// Скачивание и отдача для теста скорости с прогрессом: по ходу замера каждые ~0,2 с
/// сообщает текущую скорость, чтобы в строке число росло, как в спид-тесте, а не
/// появлялось только итогом.
private final class SpeedTransfer: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {
    private let onProgress: (Double) -> Void
    private var data = Data()
    private var lastAt = Date()
    private var lastBytes = 0
    private var completion: ((Data?, HTTPURLResponse?) -> Void)?
    private var finished = false

    init(onProgress: @escaping (Double) -> Void) {
        self.onProgress = onProgress
    }

    /// Начать скачивание. `register` отдаёт сессию наружу, чтобы отмена могла её оборвать.
    func start(_ request: URLRequest, configuration: URLSessionConfiguration,
               register: (URLSession) -> Void,
               done: @escaping (Data?, HTTPURLResponse?) -> Void) {
        completion = done
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        register(session)
        lastAt = Date()
        lastBytes = 0
        session.dataTask(with: request).resume()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        self.data.append(data)
        report(Int64(self.data.count))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        report(totalBytesSent)
    }

    private func report(_ total: Int64) {
        let now = Date()
        let dt = now.timeIntervalSince(lastAt)
        guard dt >= 0.2 else { return }
        let rate = Double(total - Int64(lastBytes)) / dt
        lastBytes = Int(total)
        lastAt = now
        onProgress(max(rate, 0))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !finished else { return }
        finished = true
        let response = task.response as? HTTPURLResponse
        let payload = error == nil ? data : nil
        session.invalidateAndCancel()
        let done = completion
        completion = nil
        done?(payload, response)
    }
}
