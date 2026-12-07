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
            TunnelMeta.write(meta)
            TunnelLog.write("туннель: цепочка \(profile.name), выход \(built.tag)")
            return built.json
        }

        // Как в Throne: в конфиг туннеля кладём ВСЕ серверы, которые умеет sing-box.
        // Тогда пинг всех идёт тем же ядром, что держит VPN, — второе ядро не нужно,
        // а замер идёт напрямую, потому что sing-box не заворачивает свои сокеты в свой tun.
        var pool = [profile]
        let capable = store.profiles.filter { ConfigBuilder.poolableKinds.contains($0.kind) }
        for id in PriorityStore.shared.order {
            guard let next = capable.first(where: { $0.id == id }), next.id != profile.id else { continue }
            pool.append(next)
        }
        for item in capable where !pool.contains(where: { $0.id == item.id }) {
            pool.append(item)
        }
        // Предел: конфиг расширения живёт в лимите памяти iOS.
        let cap = 64
        if pool.count > cap { pool = Array(pool.prefix(cap)) }
        guard let built = try? ConfigBuilder.tunnelConfig(profiles: pool, selected: profile,
                                                          plan: rules.plan,
                                                          quickPlan: rules.quickPlan,
                                                          ruleSetPaths: rules.ruleSetPaths(),
                                                          chainEntries: store.chainEntries())
        else { return nil }

        var meta = TunnelMeta()
        meta.selectedID = profile.id.uuidString
        meta.selector = built.selector
        meta.tags = built.tags.reduce(into: [String: String]()) { result, pair in
            result[pair.key.uuidString] = pair.value
        }
        for item in pool {
            if let tag = built.tags[item.id] { meta.names[tag] = item.name }
        }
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
        meta.failoverEnabled = prefs.autoFailover
        meta.failoverProbes = max(1, prefs.failoverProbes)
        meta.failoverInterval = max(10, prefs.failoverInterval)
        TunnelMeta.write(meta)
        TunnelLog.write("туннель: пул \(pool.count) серверов, селектор \(built.selector)")
        return built.json
    }

    /// Настройки сторожа меняются на ходу: туннель уже поднят, а правило новое.
    /// Переписываем мету, не трогая сам конфиг.
    static func syncFailover(prefs: Prefs) {
        guard var meta = TunnelMeta.read() else { return }
        meta.failoverEnabled = prefs.autoFailover
        meta.failoverProbes = max(1, prefs.failoverProbes)
        meta.failoverInterval = max(10, prefs.failoverInterval)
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
