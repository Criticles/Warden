import Foundation

/// Сборка конфига системного туннеля и меты для расширения.
///
/// Пул — выбранный сервер плюс приоритетные (до двенадцати): расширение переключается
/// между ними через селектор, не перезапуская ядро. Мета нужна, чтобы расширение знало
/// имена тегов и порты пробных входов, а приложение после перезапуска — какой сервер в работе.
@MainActor
enum TunnelSetup {
    /// Готовый конфиг для `NETunnelProviderProtocol`. nil — собрать не удалось
    /// (Xray, Turnable или цепочка в пул не входят).
    static func prepare(selected profile: Profile, store: ProfileStore, rules: RuleStore,
                        prefs: Prefs) -> String? {
        // Туннель всегда собирается на штатных портах (21000+): серия замеров
        // при VPN поднимает ядро приложения на сдвинутых (22000+), и смена
        // сервера посреди серии не должна оставить сдвиг в силе.
        ConfigBuilder.probeShift = 0
        // Цепочка — не пул из одного профиля: у неё несколько связанных звеньев,
        // поэтому собираем её отдельно (tun + пробный вход, выход — последнее звено).
        if profile.kind == .chain {
            guard let built = try? ConfigBuilder.chainTunnelConfig(payload: profile.payload,
                                                                   ruleSetPaths: rules.ruleSetPaths())
            else { return nil }
            var meta = TunnelMeta()
            meta.selectedID = profile.id.uuidString
            meta.tags = [profile.id.uuidString: built.tag]
            meta.names = [built.tag: profile.name]
            meta.ports = [built.tag: built.probePort]
            meta.priority = [built.tag]
            meta.failoverEnabled = false
            meta.probeTransfer = prefs.probeTransferEnabled
            TunnelMeta.write(meta)
            TunnelLog.write("туннель: цепочка \(profile.name), выход \(built.tag)")
            return built.json
        }

        // Пул туннеля: выбранный сервер + приоритет (пул сторожа). Все серверы подписки
        // сюда не кладём — каждый outbound и пробный вход ест память расширения.
        var pool = [profile]
        // XHTTP-серверы теперь тоже в пуле: как в Throne, их outbound — socks на
        // локальный Xray-helper, и селектор/сторож видят их как обычные серверы.
        let capable = store.profiles.filter {
            ConfigBuilder.poolableKinds.contains($0.kind) || $0.kind == .xray
        }
        // Turnable/WireTurn — один транспорт на устройство: локальный порт 127.0.0.1:9000
        // занимает только один kernel-конфиг. В пул берём ровно один транспорт — выбранный
        // или первый из «Приоритета» — и расширение поднимает его лениво: пока выбран
        // обычный сервер, 9000 свободен (приложение пингует Turnable своим ядром), а
        // транспорт поднимается, когда сторож идёт на этого кандидата или выбран Turnable.
        // Тогда сторож и селектор видят Turnable как обычный сервер пула; второй транспорт
        // смотрел бы в тот же порт с чужими ключами и был бы вечно мёртв.
        var transportProfile: Profile? = Self.isTransport(profile) ? profile : nil
        for id in PriorityStore.shared.order {
            guard let next = capable.first(where: { $0.id == id }), next.id != profile.id else { continue }
            if Self.isTransport(next) {
                guard transportProfile == nil else { continue }
                transportProfile = next
            }
            pool.append(next)
        }
        // Пул туннеля = выбранный + приоритет. Остальные серверы подписки в конфиг
        // не кладём: каждый outbound и пробный вход — это память расширения, а её
        // всего ~50 МБ (пики на 27 серверах долетали до лимита и iOS убивал процесс).
        // Пинг серверов вне пула идёт прямым TCP мимо туннеля; тап по такому серверу
        // пересобирает туннель на него (готовый путь «селектор не принял тег»).
        guard let built = try? ConfigBuilder.tunnelConfig(profiles: pool, selected: profile,
                                                          plan: rules.plan,
                                                          quickPlan: rules.quickPlan,
                                                          ruleSetPaths: rules.ruleSetPaths(),
                                                          chainEntries: store.chainEntries())
        else { return nil }

        var meta = TunnelMeta()
        // Turnable-транспорт: профиль WireTurn несёт клиентский конфиг прямо в `kernel`
        // (parseWireturn кладёт kernelConfig.config в payload["kernel"]) — расширение
        // поднимет его до ядра, иначе wireguard-эндпоинт конфига будет смотреть
        // в пустой 127.0.0.1:9000. Берём транспорт пула, даже если выбран другой сервер:
        // иначе Turnable из «Приоритета» был бы мёртвым кандидатом сторожа.
        if let transportProfile = transportProfile,
           let data = transportProfile.payload.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let config = object["kernel"] as? [String: Any],
           let json = try? JSONSerialization.data(withJSONObject: config),
           let jsonText = String(data: json, encoding: .utf8) {
            meta.turnableConfig = jsonText
            meta.transportTag = built.tags[transportProfile.id]
            meta.turnableWaitSec = prefs.turnableWaitSec > 0 ? min(prefs.turnableWaitSec, 120) : 30
        }
        // XHTTP-серверы: расширение по этим мапам поднимает Xray-helper (socks-входы),
        // sing-box ходит в них socks-outbound'ами (см. buildLive, case .xray).
        for (id, port) in built.xrayPorts {
            guard let tag = built.tags[id],
                  let item = pool.first(where: { $0.id == id }) else { continue }
            meta.xhttpPorts[tag] = port
            meta.xhttpLinks[tag] = item.payload
        }
        meta.selectedID = profile.id.uuidString
        meta.selector = built.selector
        meta.tags = built.tags.reduce(into: [String: String]()) { result, pair in
            result[pair.key.uuidString] = pair.value
        }
        for item in pool {
            if let tag = built.tags[item.id] { meta.names[tag] = item.name }
        }
        // Эндпоинт-серверы (WireGuard/AWG/Turnable): расширение меряет их
        // IP-литералом, как и приложение, — иначе DNS внутри туннеля съедает таймаут.
        meta.endpointTags = pool.filter { ConfigBuilder.isEndpointProfile($0) }
            .compactMap { built.tags[$0.id] }
        // Пробные входы ищутся расширением по тегу сегмента, не по идентификатору профиля.
        meta.ports = built.probePorts.reduce(into: [String: Int]()) { result, pair in
            if let tag = built.tags[pair.key] { result[tag] = pair.value }
        }
        // Порядок переключения: приоритет пользователя, затем остальные серверы пула.
        // Сторож выбирает замену ТОЛЬКО из указанного пользователем списка —
        // остальные серверы пула нужны для пинга, но не для автопереключения.
        var listed: [String] = []
        for id in PriorityStore.shared.order {
            if let tag = built.tags[id], !listed.contains(tag) { listed.append(tag) }
        }
        var ordered = listed
        for item in pool {
            if let tag = built.tags[item.id], !ordered.contains(tag) { ordered.append(tag) }
        }
        meta.priority = ordered
        meta.failoverPool = listed
        // Прямые адреса для TCP-пинга кандидатов (расширение не парсит профили).
        var endpoints: [String: String] = [:]
        for item in pool {
            if let tag = built.tags[item.id],
               let address = ConfigBuilder.serverAddress(item) {
                endpoints[tag] = address.host + "|" + String(address.port)
            }
        }
        meta.endpoints = endpoints
        meta.failoverEnabled = prefs.autoFailover
        meta.failoverProbes = max(1, prefs.failoverProbes)
        meta.failoverInterval = max(10, prefs.failoverInterval)
        meta.failoverRecheck = max(1, prefs.failoverRecheck) * 60
        meta.failoverNetCheck = max(1, prefs.failoverNetCheck)
        meta.preferHigherPriority = prefs.preferHigherPriority
        meta.probeBytes = (prefs.probeKiB > 0 ? min(prefs.probeKiB, 512) : 64) * 1024
        meta.probeTimeSec = prefs.probeTimeSec > 0 ? min(prefs.probeTimeSec, 60) : 4
        meta.probeTransfer = prefs.probeTransferEnabled
        meta.offlineBannerMinutes = max(0, prefs.offlineBannerMinutes)
        TunnelMeta.write(meta)
        TunnelLog.write("туннель: пул \(pool.count) серверов, селектор \(built.selector)")
        let poolNames = pool.compactMap { built.tags[$0.id].flatMap { meta.names[$0] } }
        TunnelLog.write("туннель: пул: " + poolNames.joined(separator: ", "))
        let priorityNames = listed.map { meta.names[$0] ?? $0 }
        TunnelLog.write("туннель: приоритет (\(listed.count)): " + priorityNames.joined(separator: ", "))
        return built.json
    }

    /// Профиль требует локального Turnable-транспорта на 127.0.0.1:9000
    /// (WireTurn или Turnable с ключами WireGuard).
    private static func isTransport(_ profile: Profile) -> Bool {
        guard profile.kind == .wireturn || profile.kind == .turnable else { return false }
        return ConfigBuilder.hasWireGuard(profile.payload)
    }

    /// Настройки сторожа меняются на ходу: туннель уже поднят, а правило новое.
    /// Переписываем мету, не трогая сам конфиг.
    static func syncFailover(prefs: Prefs) {
        guard var meta = TunnelMeta.read() else { return }
        meta.failoverEnabled = prefs.autoFailover
        meta.failoverProbes = max(1, prefs.failoverProbes)
        meta.failoverInterval = max(10, prefs.failoverInterval)
        meta.failoverRecheck = max(1, prefs.failoverRecheck) * 60
        meta.failoverNetCheck = max(1, prefs.failoverNetCheck)
        meta.preferHigherPriority = prefs.preferHigherPriority
        meta.probeBytes = (prefs.probeKiB > 0 ? min(prefs.probeKiB, 512) : 64) * 1024
        meta.probeTimeSec = prefs.probeTimeSec > 0 ? min(prefs.probeTimeSec, 60) : 4
        meta.probeTransfer = prefs.probeTransferEnabled
        meta.offlineBannerMinutes = max(0, prefs.offlineBannerMinutes)
        meta.turnableWaitSec = prefs.turnableWaitSec > 0 ? min(prefs.turnableWaitSec, 120) : 30
        TunnelMeta.write(meta)
    }

    /// Пользователь поменял порядок приоритета — обновляем список тегов у расширения.
    static func syncPriority(order: [UUID]) {
        guard var meta = TunnelMeta.read() else { return }
        var listed: [String] = []
        for id in order {
            if let tag = meta.tags[id.uuidString], !listed.contains(tag) { listed.append(tag) }
        }
        var ordered = listed
        for tag in meta.priority where !ordered.contains(tag) { ordered.append(tag) }
        meta.priority = ordered
        meta.failoverPool = listed
        TunnelMeta.write(meta)
    }
}
