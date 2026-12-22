import Darwin
import Foundation

/// Сборка конфига sing-box для dev-режима: локальный `mixed`-инбаунд + один профиль наружу.
enum ConfigBuilder {
    /// Локальный SOCKS/HTTP, в который смотрит проверка трафика.
    static let listenPort = 7891
    /// Порт локального прокси из настроек; 0 — встроенный 7891.
    /// Случайный порт выбирается один раз за запуск и запоминается, иначе каждая
    /// пересборка конфига открывала бы новый порт.
    static var inboundPort: Int {
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "prefs.proxyRandomPort") {
            if let stored = defaults.object(forKey: "prefs.proxyPortRandom") as? Int,
               (20_000...60_000).contains(stored) {
                return stored
            }
            let port = Int.random(in: 20_000...60_000)
            defaults.set(port, forKey: "prefs.proxyPortRandom")
            return port
        }
        let stored = defaults.integer(forKey: "prefs.proxyPort")
        return stored > 0 ? stored : listenPort
    }

    /// Пользователи входящего порта: пусто — авторизация выключена.
    static var inboundUsers: [[String: String]] {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: "prefs.proxyAuth") else { return [] }
        let login = defaults.string(forKey: "prefs.proxyLogin") ?? ""
        let password = defaults.string(forKey: "prefs.proxyPassword") ?? ""
        guard !login.isEmpty, !password.isEmpty else { return [] }
        return [["username": login, "password": password]]
    }

    /// Порт, который слушает Turnable-клиент в подписке wireturn (в wgConfig.endpoint).
    static let wireturnPort = 9000
    /// Локальный Clash API: через него замеряем задержку каждого сервера параллельно.
    static let clashPort = 19090
    /// Порт Clash API у ядра в расширении: отдельный, чтобы туннель и ядро приложения
    /// могли жить одновременно без «address already in use».
    static let clashPortTunnel = 19091
    /// Первый порт «пробных» инбаундов: у каждого сервера живого конфига свой вход,
    /// правило маршрута гонит его трафик строго в этот сервер. Через них пинг считается
    /// по прогретому соединению — это RTT, а не «хендшейк + запрос».
    static let probePortBase = 21000
    /// Сдвиг пробных портов для ядра приложения, поднятого РЯДОМ с туннелем:
    /// loopback у приложения и расширения общий, и одинаковые порты дали бы
    /// «address already in use». Серия при активном VPN ставит 1000, туннель — 0.
    static var probeShift = 0

    enum BuildError: LocalizedError {
        case badPayload(String)
        case unsupported(String)
        case encodingFailed

        var errorDescription: String? {
            switch self {
            case .badPayload(let text): return "не разобрать профиль: \(text)"
            case .unsupported(let text): return text
            case .encodingFailed: return "не удалось собрать конфиг"
            }
        }
    }

    /// Переопределение MTU для WireTurn: поверх TURN/SRTP крупные пакеты теряются,
    /// поэтому WireGuard-MTU приходится опускать ниже панельных 1280.
    static var wireturnMTU: Int?

    /// Типы, у которых payload — всегда share-ссылка или wireturn-JSON, а не мини-конфиг.
    private static let nativePayloadKinds: Set<ProfileKind> = [.chain, .wireturn, .turnable, .custom]

    /// Профиль пришёл из JSON-подписки: внутри мини-конфиг, а не ссылка.
    /// Тип такого профиля (mieru, wireguard, …) нужен только для фильтра — собирать его
    /// надо как «JSON подписки», иначе парсер ссылки спотыкается и сервер «отваливается».
    static func isMiniConfig(_ payload: String) -> Bool {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("{")
    }

    static func build(profile: Profile, plan: RoutePlan? = nil,
                      quickPlan: RoutePlan? = nil,
                      ruleSetPaths: [String: String] = [:]) throws -> String {
        var config: [String: Any]
        // Мини-конфиг из JSON-подписки: тип профиля не совпадает с форматом payload,
        // поэтому собираем его тем же путём, что и «JSON подписки».
        if Self.isMiniConfig(profile.payload), !Self.nativePayloadKinds.contains(profile.kind) {
            if let entry = Self.customEntry(payload: profile.payload, tag: "s0"),
               let only = entry.endpoints.first ?? entry.outbounds.first {
                config = entry.endpoints.isEmpty
                    ? try directConfig(outbound: only)
                    : endpointConfig(endpoint: only)
            } else {
                config = try customConfig(profile.payload)
            }
        } else {
        switch profile.kind {
        case .vless:
            let link = try VLESSLink.parse(profile.payload)
            config = try directConfig(outbound: vlessOutbound(link))
        case .vmess:
            guard let link = VMessLink.parse(profile.payload) else {
                throw BuildError.badPayload("vmess://")
            }
            config = try directConfig(outbound: vmessOutbound(link))
        case .trojan:
            guard let link = TrojanLink.parse(profile.payload) else {
                throw BuildError.badPayload("trojan://")
            }
            config = try directConfig(outbound: trojanOutbound(link))
        case .shadowsocks:
            guard let link = ShadowsocksLink.parse(profile.payload) else {
                throw BuildError.badPayload("ss://")
            }
            config = try directConfig(outbound: shadowsocksOutbound(link))
        case .tuic:
            guard let link = TUICLink.parse(profile.payload) else {
                throw BuildError.badPayload("tuic://")
            }
            config = try directConfig(outbound: tuicOutbound(link))
        case .masterdns:
            guard let link = MasterDNSLink.parse(profile.payload) else {
                throw BuildError.badPayload("masterdns://")
            }
            config = try directConfig(outbound: masterdnsOutbound(link))
        case .chain:
            config = try chainConfig(profile.payload)
        case .hysteria2:
            guard let link = Hysteria2Link.parse(profile.payload) else {
                throw BuildError.badPayload("hysteria2://")
            }
            config = try directConfig(outbound: hysteria2Outbound(link))
        case .mieru:
            guard let link = MieruLink.parse(profile.payload) else {
                throw BuildError.badPayload("mierus://")
            }
            config = try directConfig(outbound: mieruOutbound(link))
        case .wireguard, .amneziawg:
            // Форк Трона умеет AmneziaWG нативно: endpoint wireguard + вложенный amnezia_wg.
            guard let wg = WireGuardConfig.parse(profile.payload) else {
                throw BuildError.badPayload(profile.payload.lowercased().hasPrefix("amneziawg://")
                    ? "amneziawg:// (base64 wg-quick)" : "wg://")
            }
            config = endpointConfig(endpoint: wireguardEndpoint(
                tag: "wg-out",
                privateKey: wg.privateKey,
                publicKey: wg.publicKey,
                addresses: wg.addresses,
                mtu: wg.mtu,
                keepAlive: wg.keepAlive,
                peerHost: wg.host,
                peerPort: wg.port,
                amnezia: wg.amnezia
            ))
        case .wireturn:
            config = try wireturnConfig(profile.payload, mtu: wireturnMTU)
        case .xray:
            // XHTTP собирает не sing-box, а Xray (см. XrayConfig и DevEngine.startXray).
            throw BuildError.unsupported("VLESS XHTTP обслуживается ядром Xray, а не sing-box")
        case .turnable:
            // Если к транспорту подмешаны ключи WireGuard (см. ProfileStore.pairTurnable) —
            // это полноценный туннель, конфиг тот же, что у WireTurn.
            guard hasWireGuard(profile.payload) else {
                throw BuildError.unsupported("у Turnable нет ключей WireGuard: панель отдаёт их только в формате wireturn")
            }
            config = try wireturnConfig(profile.payload, mtu: wireturnMTU)
        case .custom:
            // «JSON подписки» панели содержит все её серверы. Для одного профиля берём только
            // его запись: иначе проверка поднимает десять чужих серверов, а `final` уходит в
            // панельный прокси — замер и подключение достаются не тому серверу, что выбран.
            if let entry = Self.customEntry(payload: profile.payload, tag: "s0"),
               let only = entry.endpoints.first ?? entry.outbounds.first {
                config = entry.endpoints.isEmpty
                    ? try directConfig(outbound: only)
                    : endpointConfig(endpoint: only)
            } else {
                config = try customConfig(profile.payload)
            }
        }
        }

        // Маршрут применяем и в одиночном конфиге: здесь один сервер, его тег — `final`.
        if let plan {
            var route = (config["route"] as? [String: Any]) ?? [:]
            let tag = (route["final"] as? String) ?? "proxy"
            // Правило может уводить трафик в direct — этот outbound должен существовать.
            var outbounds = (config["outbounds"] as? [[String: Any]]) ?? []
            if !outbounds.contains(where: { ($0["tag"] as? String) == "direct" }) {
                outbounds.append(["type": "direct", "tag": "direct"])
                config["outbounds"] = outbounds
            }
            let context = RouteCompiler.Context(tagsByName: [profile.name: tag],
                                                selectedTag: tag,
                                                ruleSetPaths: ruleSetPaths)
            let layer = preferenceLayer(ruleSetPaths: ruleSetPaths, selectedTag: tag)
            let quickRules = layer.skipPlan
                ? []
                : (quickPlan.map { RouteCompiler.rules(plan: $0, context: context) } ?? [])
            let planRules = layer.skipPlan ? [] : RouteCompiler.rules(plan: plan, context: context)
            if let final = layer.final ?? RouteCompiler.finalTag(plan: plan, context: context) {
                route["final"] = final
            }
            // Цепочка: выход по умолчанию зовётся `proxy`, а такого outbound в конфиге нет —
            // трафик должен уходить в первое звено. Иначе ядро падает с «outbound not found».
            if profile.kind == .chain, let exit = Self.chainExitTag(profile.payload) {
                let entry = exit
                if (route["final"] as? String) == "proxy" { route["final"] = entry }
                if var rules = route["rules"] as? [[String: Any]] {
                    for index in rules.indices where (rules[index]["outbound"] as? String) == "proxy" {
                        rules[index]["outbound"] = entry
                    }
                    route["rules"] = rules
                }
            }
            // Считаем и правила режима: «Кроме России» и «Блокировать рекламу» ссылаются
            // на наборы, объявления которых без этого не попадали в конфиг.
            let usedSets = RouteCompiler.usedRuleSets(in: layer.pre + quickRules + planRules + layer.post)
            // Раздельный DNS (как у Karing): RU-домены резолвит прямой российский
            // резолвер — локальные узлы CDN и без подмены; остальные — через сервер,
            // иначе заблокированные домены получают фейковые адреса и висят в таймаутах.
            let dnsDirectSets = ["geosite-ru", "geosite-category-ru"]
                .filter { ruleSetPaths[$0] != nil }
            var used = usedSets
            used.formUnion(dnsDirectSets)
            var defs: [[String: Any]] = []
            if !used.isEmpty {
                defs = RouteCompiler.ruleSetDefinitions(used, context: context)
                if !defs.isEmpty { route["rule_set"] = defs }
            }
            // Набор, чей файл не скачан, ядро не примет: «rule-set not found» на старте.
            // Такие ссылки вырезаем — правило без них просто не сработает, зато ядро
            // поднимется, а не упадёт целиком из-за одного отсутствующего набора.
            let allowed = Set(defs.compactMap { $0["tag"] as? String })
            route["rules"] = (route["rules"] as? [[String: Any]] ?? []).compactMap { rule in
                guard let refs = rule["rule_set"] as? [String] else { return rule }
                let keep = refs.filter { allowed.contains($0) }
                if keep.isEmpty { return nil }
                var copy = rule
                copy["rule_set"] = keep
                return copy
            }
            config["route"] = route

            // Раздельный DNS: RU-домены — прямой резолвер, остальные — через сервер.
            if var dns = config["dns"] as? [String: Any] {
                var servers = (dns["servers"] as? [[String: Any]]) ?? []
                servers.append(["type": "udp", "server": "77.88.8.8", "tag": "dns-direct"])
                dns["servers"] = servers
                dns["final"] = "dns-remote"
                if !dnsDirectSets.isEmpty {
                    dns["rules"] = [["rule_set": dnsDirectSets, "server": "dns-direct"]]
                }
                config["dns"] = dns
            }
        }

        // direct обязан быть в любом конфиге: правила маршрута и DNS ссылаются
        // на него, а ядро без этого тега ответит «unknown outbound».
        var outbounds = config["outbounds"] as? [[String: Any]] ?? []
        if !outbounds.contains(where: { ($0["tag"] as? String) == "direct" }) {
            outbounds.append(["type": "direct", "tag": "direct"])
            config["outbounds"] = outbounds
        }

        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8)
        else { throw BuildError.encodingFailed }
        return json
    }

    /// Слой из экрана «Маршрутизация»: режим, локальная сеть, реклама и действие по умолчанию.
    /// Раньше эти настройки только сохранялись в UserDefaults и на конфиг не влияли.
    /// `pre` — правила до профиля, `post` — после (ловушка для reject), `final` — переопределение.
    private static func preferenceLayer(ruleSetPaths: [String: String], selectedTag: String?)
        -> (pre: [[String: Any]], post: [[String: Any]], final: String?, skipPlan: Bool) {
        let defaults = UserDefaults.standard
        let mode = defaults.string(forKey: "prefs.routing") ?? "rules"
        // Действие по умолчанию всегда «через VPN». Выбора в интерфейсе больше нет,
        // а сохранённое когда-то «Напрямую» уводило весь несовпавший трафик мимо
        // туннеля: VPN поднят, а внешний IP остаётся домашним.
        let action = "proxy"
        let bypassLAN = defaults.object(forKey: "prefs.bypassLAN") as? Bool ?? true
        let blockAds = defaults.object(forKey: "prefs.blockAds") as? Bool ?? false

        var pre: [[String: Any]] = []
        var post: [[String: Any]] = []
        var final: String?

        // Снифинг домена: без него в «Соединениях» видно только IP, и правила по
        // домену не срабатывают. Ставим первым правилом, чтобы дальше было что читать.
        pre.append(["action": "sniff",
                    "sniffer": ["tls", "http", "quic"],
                    "timeout": "300ms"])

        // Локальная сеть — напрямую: иначе принтер и роутер уезжают в туннель.
        if bypassLAN {
            pre.append(["ip_is_private": true, "outbound": "direct"])
        }
        // Реклама: только если набор скачан, иначе правило сошлётся на несуществующий файл.
        if blockAds, ruleSetPaths["geosite-ads"] != nil {
            pre.append(["rule_set": ["geosite-ads"], "action": "reject"])
        }

        var skipPlan = false
        switch mode {
        case "global":
            // «Всё в VPN»: папки профиля не применяем, всё идёт в выбранный сервер.
            skipPlan = true
            final = selectedTag
        case "bypassRU":
            var russian: [String] = []
            if ruleSetPaths["geosite-ru"] != nil { russian.append("geosite-ru") }
            if ruleSetPaths["geoip-ru"] != nil { russian.append("geoip-ru") }
            if !russian.isEmpty { pre.append(["rule_set": russian, "outbound": "direct"]) }
        default:
            break
        }

        switch action {
        case "direct":
            final = "direct"
        case "block":
            // reject как `final` ядро не умеет — ловим всё правилом в конце.
            post.append(["action": "reject"])
            final = "direct"
        default:
            if final == nil { final = nil }
        }
        return (pre, post, final, skipPlan)
    }

    /// Что sing-box может держать в одном конфиге. Остальное — свои ядра (Xray, Turnable)
    /// или цепочка, которую собирает отдельный сборщик.
    /// WireTurn/Turnable-с-ключами теперь тоже в пуле: это WG-эндпоинт поверх локального
    /// транспорта Turnable, его можно класть в общий конфиг туннеля рядом с другими серверами.
    static let poolableKinds: Set<ProfileKind> = [.vless, .vmess, .trojan, .shadowsocks, .tuic,
                                                  .hysteria2, .mieru, .masterdns,
                                                  .wireguard, .amneziawg, .custom,
                                                  .wireturn, .turnable]

    /// Конфиг системного VPN с пулом серверов и селектором `proxy`.
    ///
    /// Зачем: сторож живёт в расширении. Ему нужен весь пул внутри одного ядра, чтобы
    /// переключиться без перезапуска туннеля — Clash API выбирает другой тег в селекторе,
    /// и трафик сразу идёт через него. Поэтому в конфиге остаётся `clash_api`, а пробные
    /// входы и их правила убираются: пинг идёт через `/proxies/<tag>/delay`.
    static func tunnelConfig(profiles: [Profile], selected: Profile,
                             plan: RoutePlan? = nil, quickPlan: RoutePlan? = nil,
                             ruleSetPaths: [String: String] = [:],
                             chainEntries: [UUID: UUID] = [:]) throws -> (json: String, tags: [UUID: String], selector: String, probePorts: [UUID: Int], xrayPorts: [UUID: Int]) {
        let built = try buildLive(profiles: profiles, selected: selected, plan: plan,
                                  quickPlan: quickPlan, ruleSetPaths: ruleSetPaths,
                                  chainEntries: chainEntries)
        guard let data = built.json.data(using: .utf8),
              var config = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw BuildError.encodingFailed }

        let defaults = UserDefaults.standard
        let storedMTU = defaults.integer(forKey: "prefs.tunMTU")
        let mtu = storedMTU == 0 ? 1420 : storedMTU
        let stack = defaults.string(forKey: "prefs.tunStack") ?? "gvisor"
        let ipv6 = defaults.object(forKey: "prefs.ipv6") as? Bool ?? false
        var addresses = ["172.19.0.1/30"]
        if ipv6 { addresses.append("fdfe:dcba:9876::1/126") }

        // Первый вход (mixed для приложения) меняем на tun, остальные оставляем:
        // пробные входы нужны расширению для пингов, а mixed — локальному прокси,
        // который продолжает работать при поднятом туннеле.
        var inbounds = config["inbounds"] as? [[String: Any]] ?? []
        let tun: [String: Any] = [
            "type": "tun",
            "tag": "tun-in",
            "address": addresses,
            "mtu": mtu,
            "auto_route": true,
            "strict_route": false,
            "stack": stack,
        ]
        // mixed-вход приложения (127.0.0.1:7891) в туннель не переносим: когда ядро
        // в приложении ещё живо (серия проверок), оно уже держит этот порт, и запуск
        // туннеля падал с «bind: address already in use». Внутри туннеля нужен только tun
        // и пробные входы.
        let rest = Array(inbounds.dropFirst())
        inbounds = [tun] + rest
        config["inbounds"] = inbounds

        // Clash API расширения — на своём порту, иначе конфликт с ядром приложения.
        if var experimental = config["experimental"] as? [String: Any],
           var clash = experimental["clash_api"] as? [String: Any] {
            clash["external_controller"] = "127.0.0.1:\(clashPortTunnel)"
            experimental["clash_api"] = clash
            config["experimental"] = experimental
        }

        var outbounds = config["outbounds"] as? [[String: Any]] ?? []
        var route = config["route"] as? [String: Any] ?? [:]

        // Селектор: порядок — как в списке серверов, выбранный по умолчанию.
        // WireGuard-эндпоинты тоже кладутся в селектор — sing-box это разрешает.
        let members = profiles.compactMap { built.tags[$0.id] }
        guard !members.isEmpty else { throw BuildError.unsupported("пул серверов пуст") }
        let selector = "proxy"
        let selectedTag = built.tags[selected.id]
        outbounds.append([
            "type": "selector",
            "tag": selector,
            "outbounds": members,
            "default": selectedTag ?? members[0],
            "interrupt_exist_connections": false,
        ])
        config["outbounds"] = outbounds

        // `final` на селектор ставим только если он смотрел на выбранный сервер:
        // маршрут профиля мог сознательно отправить остальное в direct/reject.
        let currentFinal = route["final"] as? String
        if currentFinal == nil || currentFinal == selectedTag {
            route["final"] = selector
            // DNS, привязанный к WireGuard-эндпоинту, переводим на селектор:
            // иначе после переключения резолв останется в мёртвом туннеле.
            if let selectedTag, var dns = config["dns"] as? [String: Any],
               var servers = dns["servers"] as? [[String: Any]] {
                for index in servers.indices where (servers[index]["detour"] as? String) == selectedTag {
                    servers[index]["detour"] = selector
                }
                dns["servers"] = servers
                config["dns"] = dns
            }
        }
        // Правило, ведущее в выбранный сервер, переводим на селектор. Иначе после
        // смены сервера трафик продолжает идти в прежний тег: в «Соединениях» видно
        // `route(s0)`, а через мёртвый или заблокированный s0 сайт не открывается.
        if let selectedTag, var rules = route["rules"] as? [[String: Any]] {
            for index in rules.indices where (rules[index]["outbound"] as? String) == selectedTag {
                rules[index]["outbound"] = selector
            }
            route["rules"] = rules
        }
        config["route"] = route

        // WireGuard/AmneziaWG без IPv6 внутри не могут отправить IPv6-пакет:
        // ядро отвечало «missing IPv6 local address» на каждый AAAA-адрес, и часть
        // приложений (Apple, Akamai) не открывалась. Если у выбранного эндпоинта
        // IPv6 нет — не обещаем его и телефону.
        if let selectedTag, !ipv6Available(for: selectedTag, in: config),
           var inbounds = config["inbounds"] as? [[String: Any]],
           let slot = inbounds.firstIndex(where: { ($0["tag"] as? String) == "tun-in" }),
           var address = inbounds[slot]["address"] as? [String] {
            address.removeAll { $0.contains(":") }
            inbounds[slot]["address"] = address
            config["inbounds"] = inbounds
        }

        forceIPv4DNSIfNoV6(&config)
        guard let out = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]),
              let text = String(data: out, encoding: .utf8)
        else { throw BuildError.encodingFailed }
        return (text, built.tags, selector, built.probePorts, built.xrayPorts)
    }

    /// Если у туннеля нет IPv6-адреса, DNS обязан отвечать только IPv4.
    ///
    /// Иначе приложение получает AAAA-запись (Instagram, Spotify, весь Meta и Google
    /// двухстековые), а маршрута IPv6 в туннель нет — пакет уходит в обход VPN через
    /// сеть оператора, где он блокируется или теряется. Итог: «Нет интернета» при
    /// живом VPN, а соседние приложения без IPv6 работают. С `ipv4_only` ядро на AAAA
    /// отвечает пустым ответом, и приложение идёт по IPv4 через туннель.
    private static func forceIPv4DNSIfNoV6(_ config: inout [String: Any]) {
        guard let inbounds = config["inbounds"] as? [[String: Any]],
              let tun = inbounds.first(where: { ($0["tag"] as? String) == "tun-in" }),
              let address = tun["address"] as? [String],
              !address.contains(where: { $0.contains(":") }),
              var dns = config["dns"] as? [String: Any] else { return }
        dns["strategy"] = "ipv4_only"
        config["dns"] = dns
    }

    /// Привязывает исходящие сокеты конфига к физическому интерфейсу.
    ///
    /// Нужно для замера серверов при поднятом VPN: без привязки ядро приложения
    /// отправило бы пакет в `utun`, и замер шёл бы через сам туннель.
    /// `direct`/`block`/селектор наружу не ходят — их не трогаем.
    static func bindingToPhysical(_ json: String, interface: String?) -> String {
        guard let interface, !interface.isEmpty,
              var config = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        else { return json }
        for key in ["outbounds", "endpoints"] {
            guard let items = config[key] as? [[String: Any]] else { continue }
            config[key] = items.map { item -> [String: Any] in
                let type = item["type"] as? String ?? ""
                guard type != "direct", type != "block", type != "selector", type != "urltest"
                else { return item }
                // Локальные выходы (socks на Xray-хелпер, WG-эндпоинт на транспорт Turnable)
                // привязывать к физической сети нельзя: 127.0.0.1 идёт через lo0, сокет с
                // привязкой к en0 просто не откроется. Наружу за них ходит либо сам
                // хелпер (sockopt.interface), либо транспорт (его слушает 127.0.0.1).
                if dialsLoopback(item) { return item }
                var copy = item
                copy["bind_interface"] = interface
                return copy
            }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return json }
        return text
    }

    /// Уходит ли выход только на петлю (127.0.0.1/localhost/::1) — такие не привязываем.
    private static func dialsLoopback(_ item: [String: Any]) -> Bool {
        func loopback(_ address: String) -> Bool {
            let host = address.trimmingCharacters(in: .whitespaces).lowercased()
            return host == "127.0.0.1" || host == "localhost" || host == "::1"
        }
        if let server = item["server"] as? String, loopback(server) { return true }
        if let peers = item["peers"] as? [[String: Any]] {
            let addresses = peers.compactMap { $0["address"] as? String }
            return !addresses.isEmpty && addresses.allSatisfy(loopback)
        }
        return false
    }

    /// Есть ли у эндпоинта с этим тегом собственный IPv6-адрес.
    private static func ipv6Available(for tag: String, in config: [String: Any]) -> Bool {
        let groups = (config["endpoints"] as? [[String: Any]] ?? [])
            + (config["outbounds"] as? [[String: Any]] ?? [])
        guard let item = groups.first(where: { ($0["tag"] as? String) == tag }) else { return true }
        let addresses = item["address"] as? [String] ?? []
        return addresses.contains { $0.contains(":") }
    }

    /// Конфиг для системного VPN: тот же маршрут, но вход — `tun`, а не `mixed`.
    /// MTU, стек и IPv6 берём из «Настроек» — раньше они лежали в UserDefaults
    /// и на расширение не влияли: там запускался фиксированный P0-конфиг.

    /// Системный туннель для цепочки: `tun` + пробный вход, выход — последнее звено.
    ///
    /// Отдельная сборка нужна потому, что пул туннеля строится из одиночных профилей,
    /// а цепочка — это несколько связанных звеньев (`detour`). Раньше такие профили
    /// просто отказывались подниматься в VPN.
    static func chainTunnelConfig(payload: String, ruleSetPaths: [String: String] = [:])
        throws -> (json: String, tag: String, probePort: Int) {
        var config = try chainConfig(payload)
        let exit = chainExitTag(payload) ?? "c1"

        let defaults = UserDefaults.standard
        let storedMTU = defaults.integer(forKey: "prefs.tunMTU")
        let mtu = storedMTU == 0 ? 1420 : storedMTU
        let stack = defaults.string(forKey: "prefs.tunStack") ?? "gvisor"
        let ipv6 = defaults.object(forKey: "prefs.ipv6") as? Bool ?? false

        var addresses = ["172.19.0.1/30"]
        if ipv6, ipv6Available(for: exit, in: config) {
            addresses.append("fdfe:dcba:9876::1/126")
        }

        let probeTag = "probe-chain"
        let probePort = probePortBase + probeShift
        config["inbounds"] = [
            [
                "type": "tun",
                "tag": "tun-in",
                "address": addresses,
                "mtu": mtu,
                "auto_route": true,
                "strict_route": false,
                "stack": stack,
            ],
            [
                "type": "mixed",
                "tag": probeTag,
                "listen": "127.0.0.1",
                "listen_port": probePort,
            ],
        ]

        // DNS через выход цепочки: системный резолвер внутри туннеля смотрел бы в себя.
        config["dns"] = dnsConfig(detour: exit).block
        // Уровень debug и свой порт Clash API, как в обычном туннельном конфиге.
        // Debug нужен для подробного журнала: соединения (открытие/закрытие),
        // совпадения правил и причины ошибок идут в журнал приложения.
        config["log"] = ["level": "debug", "timestamp": true]
        if var experimental = config["experimental"] as? [String: Any],
           var clash = experimental["clash_api"] as? [String: Any] {
            clash["external_controller"] = "127.0.0.1:\(clashPortTunnel)"
            experimental["clash_api"] = clash
            config["experimental"] = experimental
        }

        var route = config["route"] as? [String: Any] ?? [:]
        route["auto_detect_interface"] = false
        let layer = preferenceLayer(ruleSetPaths: ruleSetPaths, selectedTag: exit)
        // Пробный вход — первым: иначе правило по домену перехватило бы замер.
        var rules: [[String: Any]] = [["inbound": [probeTag], "outbound": exit]]
        rules += layer.pre
        rules += layer.post
        route["rules"] = rules
        if let final = layer.final { route["final"] = final } else { route["final"] = exit }

        let used = RouteCompiler.usedRuleSets(in: layer.pre + layer.post)
        if !used.isEmpty {
            let context = RouteCompiler.Context(tagsByName: [:], selectedTag: exit,
                                                ruleSetPaths: ruleSetPaths)
            let defs = RouteCompiler.ruleSetDefinitions(used, context: context)
            if !defs.isEmpty { route["rule_set"] = defs }
        }
        config["route"] = route

        forceIPv4DNSIfNoV6(&config)
        guard let out = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]),
              let text = String(data: out, encoding: .utf8)
        else { throw BuildError.encodingFailed }
        return (text, exit, probePort)
    }

    /// Тег последнего звена: именно оно выходит в интернет, поэтому на него смотрит `final`.
    static func chainExitTag(_ payload: String) -> String? {
        guard let data = payload.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let links = root["links"] as? [[String: Any]], links.count >= 2
        else { return nil }
        return "c\(links.count - 1)"
    }

    /// Цепочка: звенья собираются в один конфиг, каждое следующее — через `detour`.
    /// Трафик входит в звено 0 и выходит из последнего, поэтому `final` = тег первого.
    static func chainConfig(_ payload: String) throws -> [String: Any] {
        guard let data = payload.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let raw = root["links"] as? [[String: Any]], raw.count >= 2
        else { throw BuildError.badPayload("цепочка: нужно минимум два звена") }

        var outbounds: [[String: Any]] = []
        var endpoints: [[String: Any]] = []
        var tags: [String] = []

        for (index, item) in raw.enumerated() {
            let tag = "c\(index)"
            guard let link = item["payload"] as? String else {
                throw BuildError.badPayload("цепочка: звено \(index + 1) — нет ссылки")
            }

            // Звено бывает не ссылкой, а готовым JSON-конфигом sing-box: панель отдаёт
            // такой конфиг отдельной строкой подписки, и его тоже кладут в цепочку.
            if var piece = chainJSONOutbound(link) {
                piece.body["tag"] = tag
                if piece.endpoint { endpoints.append(piece.body) } else { outbounds.append(piece.body) }
                tags.append(tag)
                continue
            }

            guard let parsed = ProfileParser.parse(link: link) else {
                // Схема в сообщении нужна, чтобы понять, какое звено чинить.
                let scheme = String(link.prefix(while: { $0 != ":" }))
                throw BuildError.badPayload(
                    "цепочка: звено \(index + 1) не разобрать (\(scheme.isEmpty ? "нет схемы" : scheme))"
                )
            }
            switch parsed.kind {
            case .vless:
                guard let parsedLink = try? VLESSLink.parse(link) else {
                    throw BuildError.badPayload("цепочка: VLESS")
                }
                var outbound = vlessOutbound(parsedLink)
                outbound["tag"] = tag
                outbounds.append(outbound)
            case .hysteria2:
                guard let parsedLink = Hysteria2Link.parse(link) else {
                    throw BuildError.badPayload("цепочка: Hysteria2")
                }
                var outbound = hysteria2Outbound(parsedLink)
                outbound["tag"] = tag
                outbounds.append(outbound)
            case .mieru:
                guard let parsedLink = MieruLink.parse(link) else {
                    throw BuildError.badPayload("цепочка: Mieru")
                }
                var outbound = mieruOutbound(parsedLink)
                outbound["tag"] = tag
                outbounds.append(outbound)
            case .vmess:
                guard let parsedLink = VMessLink.parse(link) else {
                    throw BuildError.badPayload("цепочка: VMess")
                }
                var outbound = vmessOutbound(parsedLink)
                outbound["tag"] = tag
                outbounds.append(outbound)
            case .trojan:
                guard let parsedLink = TrojanLink.parse(link) else {
                    throw BuildError.badPayload("цепочка: Trojan")
                }
                var outbound = trojanOutbound(parsedLink)
                outbound["tag"] = tag
                outbounds.append(outbound)
            case .shadowsocks:
                guard let parsedLink = ShadowsocksLink.parse(link) else {
                    throw BuildError.badPayload("цепочка: Shadowsocks")
                }
                var outbound = shadowsocksOutbound(parsedLink)
                outbound["tag"] = tag
                outbounds.append(outbound)
            case .tuic:
                guard let parsedLink = TUICLink.parse(link) else {
                    throw BuildError.badPayload("цепочка: TUIC")
                }
                var outbound = tuicOutbound(parsedLink)
                outbound["tag"] = tag
                outbounds.append(outbound)
            case .masterdns:
                guard let parsedLink = MasterDNSLink.parse(link) else {
                    throw BuildError.badPayload("цепочка: MasterDNS")
                }
                var outbound = masterdnsOutbound(parsedLink)
                outbound["tag"] = tag
                outbounds.append(outbound)
            case .wireguard, .amneziawg:
                guard let wg = WireGuardConfig.parse(link) else {
                    throw BuildError.badPayload("цепочка: WireGuard")
                }
                endpoints.append(wireguardEndpoint(
                    tag: tag,
                    privateKey: wg.privateKey,
                    publicKey: wg.publicKey,
                    addresses: wg.addresses,
                    mtu: wg.mtu,
                    keepAlive: wg.keepAlive,
                    peerHost: wg.host,
                    peerPort: wg.port,
                    amnezia: wg.amnezia
                ))
            default:
                throw BuildError.unsupported("в цепочку нельзя поставить " + parsed.kind.title)
            }
            tags.append(tag)
        }

        // `detour` — это «диал через», а не «диал в»: последнее звено соединяется
        // через предыдущее, предыдущее — через звено до него. Поэтому detour ставится
        // начиная со второго звена, а `final` указывает на последнее — выход в интернет.
        if tags.count > 1 {
            for index in 1..<tags.count {
                let previous = tags[index - 1]
                if let slot = outbounds.firstIndex(where: { ($0["tag"] as? String) == tags[index] }) {
                    outbounds[slot]["detour"] = previous
                } else if let slot = endpoints.firstIndex(where: { ($0["tag"] as? String) == tags[index] }) {
                    endpoints[slot]["detour"] = previous
                }
            }
        }

        var config: [String: Any] = [
            // Как в Throne: в обычной работе журнал ядра — только предупреждения и ошибки.
            "log": ["level": "warn", "timestamp": true],
            "dns": dnsConfig().block,
            "inbounds": [inbound()],
            "outbounds": outbounds + [["type": "direct", "tag": "direct"]],
            "route": ["final": tags[tags.count - 1], "auto_detect_interface": false],
            "experimental": clashAPI(),
        ]
        if !endpoints.isEmpty { config["endpoints"] = endpoints }
        return config
    }

    /// Звено-конфиг: первый пригодный outbound (или endpoint) из JSON sing-box.
    /// Служебные типы (`direct`, `dns`, селекторы) как звено не годятся.
    private static func chainJSONOutbound(_ link: String) -> (body: [String: Any], endpoint: Bool)? {
        guard link.hasPrefix("{"), let data = link.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        let service: Set<String> = ["direct", "block", "dns", "selector", "urltest"]
        if let outbounds = root["outbounds"] as? [[String: Any]],
           let first = outbounds.first(where: { item in
               guard let type = item["type"] as? String else { return false }
               return !service.contains(type)
           }) {
            return (first, false)
        }
        if let endpoints = root["endpoints"] as? [[String: Any]], let first = endpoints.first {
            return (first, true)
        }
        return nil
    }

    /// Живой конфиг: все серверы внутри одного ядра, `final` — выбранный.
    ///
    /// Зачем: тогда пинг любого сервера не требует перезапуска ядра и не рвёт текущее
    /// соединение — Clash API спрашивает задержку у конкретного outbound, а трафик идёт
    /// через `final`.
    static func buildLive(profiles: [Profile], selected: Profile?, plan: RoutePlan? = nil,
                          quickPlan: RoutePlan? = nil,
                          ruleSetPaths: [String: String] = [:],
                          chainEntries: [UUID: UUID] = [:]) throws -> (json: String, tags: [UUID: String], probePorts: [UUID: Int], xrayPorts: [UUID: Int]) {
        var outbounds: [[String: Any]] = []
        var endpoints: [[String: Any]] = []
        var tags: [UUID: String] = [:]
        var selectedTag: String?
        /// Если выбран WireGuard-эндпоинт, DNS должен идти внутри его туннеля.
        var selectedEndpointTag: String?
        /// Кого можно проверить своим инбаундом: в route.rules[].outbound называют и outbound,
        /// и endpoint, поэтому у каждого сервера (включая WireGuard) свой пробный вход.
        /// endpoint — выход-endpoint (WireGuard/AmneziaWG/WireTurn): доменную цель
        /// он сам не резолвит, ей нужен resolve-правилом адрес.
        var probeable: [(id: UUID, tag: String, endpoint: Bool)] = []
        /// XHTTP-серверы: их outbound — socks на локальный Xray-helper (как в Throne).
        var xrayPorts: [UUID: Int] = [:]
        var xrayIndex = 0

        for profile in profiles {
            let tag = "s\(tags.count)"
            var producedEndpoint = false
            // Мини-конфиг из JSON: собираем как «JSON подписки» (см. isMiniConfig).
            if Self.isMiniConfig(profile.payload), !Self.nativePayloadKinds.contains(profile.kind),
               let entry = Self.customEntry(payload: profile.payload, tag: tag) {
                endpoints.append(contentsOf: entry.endpoints)
                outbounds.append(contentsOf: entry.outbounds)
                producedEndpoint = !entry.endpoints.isEmpty
                if !entry.outbounds.isEmpty || !entry.endpoints.isEmpty {
                    probeable.append((profile.id, tag, endpoint: producedEndpoint))
                }
                tags[profile.id] = tag
                if profile.id == selected?.id {
                    selectedTag = tag
                    if producedEndpoint { selectedEndpointTag = tag }
                }
                continue
            }
            switch profile.kind {
            case .vless:
                guard let link = try? VLESSLink.parse(profile.payload) else { continue }
                var outbound = vlessOutbound(link)
                outbound["tag"] = tag
                outbounds.append(outbound)
                probeable.append((profile.id, tag, endpoint: false))
            case .vmess:
                guard let link = VMessLink.parse(profile.payload) else { continue }
                var outbound = vmessOutbound(link)
                outbound["tag"] = tag
                outbounds.append(outbound)
                probeable.append((profile.id, tag, endpoint: false))
            case .trojan:
                guard let link = TrojanLink.parse(profile.payload) else { continue }
                var outbound = trojanOutbound(link)
                outbound["tag"] = tag
                outbounds.append(outbound)
                probeable.append((profile.id, tag, endpoint: false))
            case .shadowsocks:
                guard let link = ShadowsocksLink.parse(profile.payload) else { continue }
                var outbound = shadowsocksOutbound(link)
                outbound["tag"] = tag
                outbounds.append(outbound)
                probeable.append((profile.id, tag, endpoint: false))
            case .tuic:
                guard let link = TUICLink.parse(profile.payload) else { continue }
                var outbound = tuicOutbound(link)
                outbound["tag"] = tag
                outbounds.append(outbound)
                probeable.append((profile.id, tag, endpoint: false))
            case .masterdns:
                guard let link = MasterDNSLink.parse(profile.payload) else { continue }
                var outbound = masterdnsOutbound(link)
                outbound["tag"] = tag
                outbounds.append(outbound)
                probeable.append((profile.id, tag, endpoint: false))
            case .hysteria2:
                guard let link = Hysteria2Link.parse(profile.payload) else { continue }
                var outbound = hysteria2Outbound(link)
                outbound["tag"] = tag
                outbounds.append(outbound)
                probeable.append((profile.id, tag, endpoint: false))
            case .mieru:
                guard let link = MieruLink.parse(profile.payload) else { continue }
                var outbound = mieruOutbound(link)
                outbound["tag"] = tag
                outbounds.append(outbound)
                probeable.append((profile.id, tag, endpoint: false))
            case .wireguard, .amneziawg:
                guard let wg = WireGuardConfig.parse(profile.payload) else { continue }
                endpoints.append(wireguardEndpoint(
                    tag: tag,
                    privateKey: wg.privateKey,
                    publicKey: wg.publicKey,
                    addresses: wg.addresses,
                    mtu: wg.mtu,
                    keepAlive: wg.keepAlive,
                    peerHost: wg.host,
                    peerPort: wg.port,
                    amnezia: wg.amnezia
                ))
                producedEndpoint = true
                // Endpoint можно назвать в route.rules[].outbound — значит, у него тоже может
                // быть свой пробный вход, и все WireGuard-серверы меряются разом с остальными.
                probeable.append((profile.id, tag, endpoint: true))
            case .wireturn, .turnable:
                // WireTurn/Turnable-с-ключами — это WG-эндпоинт поверх локального транспорта
                // Turnable (127.0.0.1:9000). Раньше такой профиль выпадал из живого конфига
                // (default: continue), и сборка туннеля падала с «профиль не попал в общий
                // конфиг» — UI показывал «системный туннель для этого типа не собирается».
                // Теперь кладём тот же endpoint, что и в одиночном конфиге, но с тегом пула:
                // селектор, сторож и пинг видят его как обычный сервер.
                guard ConfigBuilder.hasWireGuard(profile.payload),
                      let endpoint = try? wireturnEndpoint(payload: profile.payload, tag: tag, mtu: wireturnMTU)
                else { continue }
                endpoints.append(endpoint)
                producedEndpoint = true
                probeable.append((profile.id, tag, endpoint: true))
            case .custom:
                // «JSON подписки» — это готовый кусок конфига панели: у WG там endpoint,
                // у остальных outbound. Раньше такие профили выпадали из живого конфига,
                // и `final` уходил в direct — трафик шёл мимо туннеля.
                guard let entry = Self.customEntry(payload: profile.payload, tag: tag) else { continue }
                endpoints.append(contentsOf: entry.endpoints)
                outbounds.append(contentsOf: entry.outbounds)
                producedEndpoint = !entry.endpoints.isEmpty
                if !entry.outbounds.isEmpty || !entry.endpoints.isEmpty {
                    probeable.append((profile.id, tag, endpoint: producedEndpoint))
                }
            case .xray:
                // Как в Throne: XHTTP-сервер — это socks-outbound на локальный
                // Xray-helper, который и разговаривает с сервером по VLESS XHTTP.
                // Селектор, Clash API и сторож видят его как обычный outbound —
                // никакого отдельного ядра и «слепого» режима.
                outbounds.append([
                    "type": "socks",
                    "tag": tag,
                    "server": "127.0.0.1",
                    "server_port": XrayConfig.helperPortBase + xrayIndex,
                ])
                xrayPorts[profile.id] = XrayConfig.helperPortBase + xrayIndex
                xrayIndex += 1
                probeable.append((profile.id, tag, endpoint: false))
            default:
                continue
            }
            tags[profile.id] = tag
            if profile.id == selected?.id {
                selectedTag = tag
                if producedEndpoint { selectedEndpointTag = tag }
            }
        }

        guard !outbounds.isEmpty || !endpoints.isEmpty else {
            throw BuildError.unsupported("нет серверов, которые sing-box может держать в одном конфиге")
        }
        if let selected, selectedTag == nil {
            // Молча уйти в direct нельзя: трафик пойдёт мимо туннеля. Пусть вызывающий
            // соберёт одиночный конфиг — там ошибка видна.
            throw BuildError.unsupported("профиль «\(selected.name)» не попал в общий конфиг")
        }

        // Пробные входы: по одному на сервер. Пинг через такой вход идёт сразу в свой сервер,
        // поэтому мерить можно все серверы разом и без перезапуска ядра.
        var inbounds: [[String: Any]] = [inbound()]
        var rules: [[String: Any]] = []
        var probePorts: [UUID: Int] = [:]
        /// DNS-серверы для пробных входов: проверка тянет 32 КиБ с домена
        /// `speed.cloudflare.com`, и резолвить его должен САМ проверяемый сервер.
        var probeDNS: [[String: Any]] = []
        for (index, entry) in probeable.enumerated() {
            let port = probePortBase + probeShift + index
            inbounds.append([
                "type": "mixed",
                "tag": "probe-\(entry.tag)",
                "listen": "127.0.0.1",
                "listen_port": port,
            ])
            // Обёртка над выходом: без неё ядро «схлопывает» правило пробы в final,
            // и в «Соединениях» её нельзя отличить от обычного трафика.
            let wrapper = "probe-\(entry.tag)-out"
            outbounds.append(["type": "selector", "tag": wrapper, "outbounds": [entry.tag]])
            // Endpoint-выходам (WireGuard/AmneziaWG/Turnable) доменную цель нужно
            // резолвить локально, а DNS по умолчанию идёт через ВЫБРАННЫЙ сервер: когда
            // он мёртв (сторож перебирает кандидатов), домен не резолвился бы ни у кого.
            // Поэтому адрес резолвит DNS-сервер самого пробного входа — через тот же
            // сервер, что и проба. Прокси-выходам resolve не ставим: с IP-целью сервер
            // открыл бы TLS к Cloudflare без SNI и получил бы чужой сертификат; они
            // получают домен и резолвят его сами.
            if entry.endpoint {
                let dnsTag = "dns-probe-\(entry.tag)"
                probeDNS.append(["type": "https", "server": "1.1.1.1", "tag": dnsTag, "detour": wrapper])
                rules.append(["inbound": ["probe-\(entry.tag)"], "action": "resolve", "server": dnsTag])
            }
            rules.append(["inbound": ["probe-\(entry.tag)"], "outbound": wrapper])
            probePorts[entry.id] = port
        }

        // Общая цепочка папки: сервер выходит через выбранный вход.
        for (profileID, entryID) in chainEntries {
            guard let profileTag = tags[profileID], let entryTag = tags[entryID],
                  profileTag != entryTag else { continue }
            if let slot = outbounds.firstIndex(where: { ($0["tag"] as? String) == profileTag }) {
                outbounds[slot]["detour"] = entryTag
            } else if let slot = endpoints.firstIndex(where: { ($0["tag"] as? String) == profileTag }) {
                endpoints[slot]["detour"] = entryTag
            }
        }

        var dnsBlock = dnsConfig(detour: selectedEndpointTag ?? selectedTag).block
        if !probeDNS.isEmpty {
            var servers = (dnsBlock["servers"] as? [[String: Any]]) ?? []
            servers.append(contentsOf: probeDNS)
            dnsBlock["servers"] = servers
        }
        var config: [String: Any] = [
            // Уровень warn: расширение пишет журнал в общий контейнер, а info/debug
            // от sing-box давали десятки тысяч строк на сеанс и вытесняли всё остальное.
            "log": ["level": "warn", "timestamp": true],
            // DNS через выход: напрямую из РФ резолверы отдают подменённые адреса
            // для заблокированных доменов (notion получал фейковые 208.103.161.x),
            // и соединения в такие IP вечно висят. У WireGuard-эндпоинта свой туннель.
            "dns": dnsBlock,
            "inbounds": inbounds,
            "outbounds": outbounds + [["type": "direct", "tag": "direct"]],
            "route": ["final": selectedTag ?? "direct", "auto_detect_interface": false, "rules": rules],
            "experimental": clashAPI(),
        ]
        if !endpoints.isEmpty { config["endpoints"] = endpoints }

        // Маршрутизация профиля: папки становятся правилами. Служебные `probe-*` стоят
        // ПЕРВЫМИ — иначе правило по домену перехватило бы пинг и сломало замеры.
        if let plan {
            var tagsByName: [String: String] = [:]
            for profile in profiles {
                if let tag = tags[profile.id] { tagsByName[profile.name] = tag }
            }
            let context = RouteCompiler.Context(tagsByName: tagsByName, selectedTag: selectedTag,
                                                ruleSetPaths: ruleSetPaths)
            // Служебные папки «Быстрых правил» идут ПЕРВЫМИ: они приоритетнее
            // выбранного профиля, но своего final не задают.
            let layer = preferenceLayer(ruleSetPaths: ruleSetPaths, selectedTag: selectedTag)
            let quickRules = layer.skipPlan
                ? []
                : (quickPlan.map { RouteCompiler.rules(plan: $0, context: context) } ?? [])
            let planRules = layer.skipPlan ? [] : RouteCompiler.rules(plan: plan, context: context)
            var route = (config["route"] as? [String: Any]) ?? [:]
            route["rules"] = rules + layer.pre + quickRules + planRules + layer.post
            if let final = layer.final ?? RouteCompiler.finalTag(plan: plan, context: context) {
                route["final"] = final
            }
            // Наборы правил объявляем только для тех тегов, на которые сослались правила,
            // и только если файл уже скачан.
            let used = RouteCompiler.usedRuleSets(in: layer.pre + quickRules + planRules + layer.post)
            // Раздельный DNS (как у Karing): RU-домены — прямой российский резолвер
            // (локальные узлы CDN и без подмены адресов), остальные — через сервер,
            // иначе заблокированные домены получают фейковые IP и висят в таймаутах.
            let dnsDirectSets = ["geosite-ru", "geosite-category-ru"]
                .filter { ruleSetPaths[$0] != nil }
            var usedAll = used
            usedAll.formUnion(dnsDirectSets)
            let built = usedAll.isEmpty ? [] : RouteCompiler.ruleSetDefinitions(usedAll, context: context)
            var defs = (route["rule_set"] as? [[String: Any]]) ?? []
            for def in built where !defs.contains(where: { ($0["tag"] as? String) == (def["tag"] as? String) }) {
                defs.append(def)
            }
            if !defs.isEmpty { route["rule_set"] = defs }

            // Набор без файла = «rule-set not found» на старте ядра. Выкидываем такие ссылки.
            let allowed = Set(defs.compactMap { $0["tag"] as? String })
            let safe: [[String: Any]] = (route["rules"] as? [[String: Any]] ?? []).compactMap { rule in
                guard let refs = rule["rule_set"] as? [String] else { return rule }
                let keep = refs.filter { allowed.contains($0) }
                if keep.isEmpty { return nil }
                var copy = rule
                copy["rule_set"] = keep
                return copy
            }
            route["rules"] = safe
            config["route"] = route

            // Раздельный DNS (как у Karing): RU-домены — прямой российский резолвер
            // (локальные узлы CDN и без подмены адресов), остальные — через сервер,
            // иначе заблокированные домены получают фейковые IP и висят в таймаутах.
            if var dns = config["dns"] as? [String: Any] {
                var servers = (dns["servers"] as? [[String: Any]]) ?? []
                servers.append(["type": "udp", "server": "77.88.8.8", "tag": "dns-direct"])
                dns["servers"] = servers
                dns["final"] = "dns-remote"
                if !dnsDirectSets.isEmpty {
                    dns["rules"] = [["rule_set": dnsDirectSets, "server": "dns-direct"]]
                }
                config["dns"] = dns
            }
        }

        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8)
        else { throw BuildError.encodingFailed }
        return (json, tags, probePorts, xrayPorts)
    }

    /// Один конфиг со всеми серверами сразу — для параллельного пинга через Clash API.
    ///
    /// Clash API (`experimental.clash_api`) умеет отдавать задержку конкретного outbound:
    /// `GET /proxies/<tag>/delay`. Поэтому не нужно поднимать и гасить ядро на каждый сервер —
    /// поднимаем одно с общим списком и меряем все задержки параллельно.
    ///
    /// WireGuard/AmneziaWG сюда не входят: в ядре это `endpoints`, а не outbounds, и Clash API
    /// их не видит. Xray и WireTurn тоже — у них своё ядро и свой транспорт.
    static func pingConfig(profiles: [Profile]) throws -> (json: String, tags: [UUID: String]) {
        var outbounds: [[String: Any]] = []
        var tags: [UUID: String] = [:]

        for profile in profiles {
            let tag = "p\(tags.count)"
            switch profile.kind {
            case .vless:
                guard let link = try? VLESSLink.parse(profile.payload) else { continue }
                var outbound = vlessOutbound(link)
                outbound["tag"] = tag
                outbounds.append(outbound)
                tags[profile.id] = tag
            case .vmess:
                guard let link = VMessLink.parse(profile.payload) else { continue }
                var outbound = vmessOutbound(link)
                outbound["tag"] = tag
                outbounds.append(outbound)
                tags[profile.id] = tag
            case .trojan:
                guard let link = TrojanLink.parse(profile.payload) else { continue }
                var outbound = trojanOutbound(link)
                outbound["tag"] = tag
                outbounds.append(outbound)
                tags[profile.id] = tag
            case .shadowsocks:
                guard let link = ShadowsocksLink.parse(profile.payload) else { continue }
                var outbound = shadowsocksOutbound(link)
                outbound["tag"] = tag
                outbounds.append(outbound)
                tags[profile.id] = tag
            case .tuic:
                guard let link = TUICLink.parse(profile.payload) else { continue }
                var outbound = tuicOutbound(link)
                outbound["tag"] = tag
                outbounds.append(outbound)
                tags[profile.id] = tag
            case .masterdns:
                guard let link = MasterDNSLink.parse(profile.payload) else { continue }
                var outbound = masterdnsOutbound(link)
                outbound["tag"] = tag
                outbounds.append(outbound)
                tags[profile.id] = tag
            case .hysteria2:
                guard let link = Hysteria2Link.parse(profile.payload) else { continue }
                var outbound = hysteria2Outbound(link)
                outbound["tag"] = tag
                outbounds.append(outbound)
                tags[profile.id] = tag
            case .mieru:
                guard let link = MieruLink.parse(profile.payload) else { continue }
                var outbound = mieruOutbound(link)
                outbound["tag"] = tag
                outbounds.append(outbound)
                tags[profile.id] = tag
            default:
                continue
            }
        }

        guard !outbounds.isEmpty else {
            throw BuildError.unsupported("нет серверов, которые sing-box может проверить одним конфигом")
        }

        let config: [String: Any] = [
            "log": ["level": "warn", "timestamp": true],
            "dns": dnsConfig().block,
            // Инбаунд не нужен для замеров, но с ним ядро ведёт себя как обычно (и пишет порт в лог).
            "inbounds": [inbound()],
            "outbounds": outbounds + [["type": "direct", "tag": "direct"]],
            "route": ["final": "direct", "auto_detect_interface": false],
            "experimental": [
                "clash_api": [
                    "external_controller": "127.0.0.1:\(clashPort)",
                    // Без секрета любой процесс на телефоне может читать соединения и
                    // переключать outbound через loopback.
                    "secret": ClashSecret.value,
                ],
            ],
        ]

        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8)
        else { throw BuildError.encodingFailed }
        return (json, tags)
    }

    static func note(for profile: Profile) -> String? {
        profile.note
    }

    // MARK: - Обвязка

    /// DNS ядра: системный резолвер, DoH или DoT — из настроек приложения.
    ///
    /// Для WireGuard-эндпоинтов резолвим **внутри туннеля**: системный резолвер на сетях
    /// с фильтрацией отдаёт подменённые адреса (www.cloudflare.com → 198.20.0.6, адрес
    /// чужой сети), и TCP уходит в никуда — ровно то, что выглядело как «wg не работает».
    /// VLESS/hysteria2/mieru передают домен серверу и от местного DNS не зависят, поэтому
    /// им хватает обычного резолвера. DoH по TCP, как в панели: UDP-запрос успевает уйти
    /// раньше хендшейка и теряется, а повторные попытки в клиенте доводят проверку.
    private static func dnsConfig(detour: String? = nil, udpThroughTunnel: Bool = false) -> (block: [String: Any], tag: String) {
        if let detour {
            if udpThroughTunnel {
                // WireTurn: UDP-DNS через туннель здесь проверен на практике, TLS поверх
                // медленного VK-релея только добавил бы задержку к каждой проверке.
                return ([
                    "servers": [[
                        "type": "udp",
                        "server": "1.1.1.1",
                        "tag": "dns-remote",
                        "detour": detour,
                    ]],
                    "final": "dns-remote",
                ], "dns-remote")
            }
            return ([
                "servers": [[
                    "type": "https",
                    "server": "1.1.1.1",
                    "tag": "dns-remote",
                    "detour": detour,
                ]],
                "final": "dns-remote",
            ], "dns-remote")
        }

        // Настройка пользователя: системный резолвер, DoH или DoT.
        let mode = UserDefaults.standard.string(forKey: "prefs.dnsMode") ?? "system"
        let configured = UserDefaults.standard.string(forKey: "prefs.dnsServer") ?? "https://1.1.1.1/dns-query"
        let host = URL(string: configured)?.host ?? configured

        switch mode {
        case "doh":
            return ([
                "servers": [["type": "https", "server": host, "tag": "dns-remote"]],
                "final": "dns-remote",
            ], "dns-remote")
        case "dot":
            return ([
                "servers": [["type": "tls", "server": host, "tag": "dns-remote"]],
                "final": "dns-remote",
            ], "dns-remote")
        default:
            // Формат 1.12+: у сервера есть тип. Старый вид {"address": "local"} удалён в 1.14.
            return ([
                "servers": [["type": "local", "tag": "dns-local"]],
                "final": "dns-local",
            ], "dns-local")
        }
    }

    /// Clash API нужен не только для параллельного пинга: живой трафик и список соединений
    /// тоже берутся из него, поэтому он включён в любом dev-конфиге.
    private static func clashAPI() -> [String: Any] {
        [
            "clash_api": [
                "external_controller": "127.0.0.1:\(clashPort)",
                "secret": ClashSecret.value,
            ],
        ]
    }

    private static func inbound() -> [String: Any] {
        var inbound: [String: Any] = [
            "type": "mixed",
            "tag": "mixed-in",
            "listen": "127.0.0.1",
            "listen_port": inboundPort,
        ]
        // Логин/пароль на локальный прокси: без них любой процесс на устройстве
        // может молча использовать наш порт.
        let users = inboundUsers
        if !users.isEmpty {
            inbound["users"] = users
        }
        return inbound
    }

    private static func directConfig(outbound: [String: Any]) throws -> [String: Any] {
        guard let tag = outbound["tag"] as? String else { throw BuildError.encodingFailed }
        return [
            "log": ["level": "info", "timestamp": true],
            "dns": dnsConfig().block,
            "inbounds": [inbound()],
            "outbounds": [outbound],
            "route": ["final": tag, "auto_detect_interface": false],
            "experimental": clashAPI(),
        ]
    }

    private static func endpointConfig(endpoint: [String: Any], udpThroughTunnel: Bool = false) -> [String: Any] {
        let tag = (endpoint["tag"] as? String) ?? "wg-out"
        // DNS внутри туннеля: снаружи резолвер отдаёт подменённые адреса (см. dnsConfig).
        let dns = dnsConfig(detour: tag, udpThroughTunnel: udpThroughTunnel)
        return [
            "log": ["level": "info", "timestamp": true],
            "dns": dns.block,
            "inbounds": [inbound()],
            "endpoints": [endpoint],
            "route": [
                "final": tag,
                "auto_detect_interface": false,
                "default_domain_resolver": dns.tag,
            ],
            "experimental": clashAPI(),
        ]
    }

    // MARK: - Протоколы

    private static func vlessOutbound(_ link: VLESSLink) -> [String: Any] {
        var outbound: [String: Any] = [
            "type": "vless",
            "tag": "proxy",
            "server": link.host,
            "server_port": link.port,
            "uuid": link.uuid,
        ]
        if let flow = link.flow { outbound["flow"] = flow }
        if let encoding = link.packetEncoding { outbound["packet_encoding"] = encoding }

        switch link.security.lowercased() {
        case "reality":
            var tls: [String: Any] = ["enabled": true, "server_name": link.serverName ?? link.host]
            var reality: [String: Any] = ["enabled": true]
            if let key = link.publicKey { reality["public_key"] = key }
            if let sid = link.shortID { reality["short_id"] = sid }
            tls["reality"] = reality
            if let fingerprint = link.fingerprint {
                tls["utls"] = ["enabled": true, "fingerprint": fingerprint]
            }
            outbound["tls"] = tls
        case "tls":
            var tls: [String: Any] = ["enabled": true, "server_name": link.serverName ?? link.host]
            if let fingerprint = link.fingerprint {
                tls["utls"] = ["enabled": true, "fingerprint": fingerprint]
            }
            outbound["tls"] = tls
        default:
            break
        }
        return outbound
    }

    // MARK: - Общие протоколы подписок

    private static func shadowsocksOutbound(_ link: ShadowsocksLink) -> [String: Any] {
        var outbound: [String: Any] = [
            "type": "shadowsocks",
            "tag": "proxy",
            "server": link.host,
            "server_port": link.port,
            "method": link.method,
            "password": link.password,
        ]
        // obfs-local / v2ray-plugin — ядро понимает их как plugin + plugin_opts.
        if let plugin = link.plugin, !plugin.isEmpty {
            outbound["plugin"] = plugin
            if let options = link.pluginOpts, !options.isEmpty {
                outbound["plugin_opts"] = options
            }
        }
        return outbound
    }

    private static func vmessOutbound(_ link: VMessLink) -> [String: Any] {
        var outbound: [String: Any] = [
            "type": "vmess",
            "tag": "proxy",
            "server": link.host,
            "server_port": link.port,
            "uuid": link.uuid,
            "security": link.security,
            "alter_id": link.alterID,
        ]
        if let transport = LinkTransport.make(link.network, path: link.path,
                                             host: link.hostHeader, serviceName: link.serviceName,
                                             mode: nil) {
            outbound["transport"] = transport
        }
        if link.tlsEnabled {
            outbound["tls"] = LinkTransport.tls(serverName: link.serverName, alpn: link.alpn,
                                                insecure: false, fingerprint: link.fingerprint)
        }
        return outbound
    }

    private static func trojanOutbound(_ link: TrojanLink) -> [String: Any] {
        var outbound: [String: Any] = [
            "type": "trojan",
            "tag": "proxy",
            "server": link.host,
            "server_port": link.port,
            "password": link.password,
            "tls": LinkTransport.tls(serverName: link.serverName, alpn: link.alpn,
                                     insecure: link.insecure, fingerprint: link.fingerprint),
        ]
        if let transport = LinkTransport.make(link.transport, path: link.path,
                                             host: link.hostHeader, serviceName: link.serviceName,
                                             mode: nil) {
            outbound["transport"] = transport
        }
        return outbound
    }

    private static func tuicOutbound(_ link: TUICLink) -> [String: Any] {
        [
            "type": "tuic",
            "tag": "proxy",
            "server": link.host,
            "server_port": link.port,
            "uuid": link.uuid,
            "password": link.password,
            "congestion_control": link.congestionControl,
            "udp_relay_mode": link.udpRelayMode,
            "tls": LinkTransport.tls(serverName: link.serverName, alpn: link.alpn,
                                     insecure: link.insecure, fingerprint: nil),
        ]
    }

    /// DNS-туннель: у выхода нет `server`/`server_port`, он ходит по резолверам.
    private static func masterdnsOutbound(_ link: MasterDNSLink) -> [String: Any] {
        var outbound: [String: Any] = [
            "type": "masterdns",
            "tag": "proxy",
            "domain": link.domains,
            "mode": link.mode,
            "encryption_method": link.encryptionMethod,
        ]
        if !link.encryptionKey.isEmpty { outbound["encryption_key"] = link.encryptionKey }
        if !link.resolvers.isEmpty { outbound["resolvers"] = link.resolvers }
        if let balancing = link.balancing { outbound["balancing_strategy"] = balancing }
        if let duplication = link.duplication { outbound["packet_duplication"] = duplication }
        return outbound
    }

    private static func hysteria2Outbound(_ link: Hysteria2Link) -> [String: Any] {
        var outbound: [String: Any] = [
            "type": "hysteria2",
            "tag": "proxy",
            "server": link.host,
            "server_port": link.port,
            "password": link.password,
        ]

        var tls: [String: Any] = [
            "enabled": true,
            "server_name": link.serverName ?? link.host,
        ]
        if !link.alpn.isEmpty { tls["alpn"] = link.alpn }
        if link.insecure { tls["insecure"] = true }
        outbound["tls"] = tls

        if let obfs = link.obfsType, obfs.lowercased() == "salamander", let password = link.obfsPassword {
            outbound["obfs"] = ["type": "salamander", "password": password]
        }
        if let range = link.portRange {
            outbound["server_ports"] = [range.replacingOccurrences(of: "-", with: ":")]
            if let hop = link.hopInterval { outbound["hop_interval"] = hop }
        }
        return outbound
    }

    private static func mieruOutbound(_ link: MieruLink) -> [String: Any] {
        var outbound: [String: Any] = [
            "type": "mieru",
            "tag": "proxy",
            "server": link.host,
            "server_port": link.port,
            "transport": link.transport,
            "username": link.userName,
            "password": link.password,
        ]
        if let range = link.portRange {
            outbound["server_ports"] = [range.replacingOccurrences(of: "-", with: ":")]
        }
        if let multiplexing = link.multiplexing {
            outbound["multiplexing"] = multiplexing
        }
        return outbound
    }

    /// Есть ли в payload ключи WireGuard (`wg`): у «сырого» Turnable их нет.
    static func hasWireGuard(_ payload: String) -> Bool {
        guard let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any]
        else { return false }
        return root["wg"] is [String: Any]
    }

    /// Профиль поднимает WireGuard-эндпоинт (WARP, `wg://` или панельный JSON с `endpoints`).
    /// У таких первая проба может упасть на DNS, пока идёт хендшейк, — им нужен запас по времени.
    static func isEndpointProfile(_ profile: Profile) -> Bool {
        switch profile.kind {
        case .wireguard, .amneziawg:
            return true
        // WireTurn/Turnable — тоже WG-эндпоинт (наружу смотрит 127.0.0.1:9000), и пробный
        // запрос по домену у них упирается в DNS внутри туннеля: первый запрос уходит раньше
        // хендшейка и честно ждёт 10 с таймаута (видно в логе как exchange4/exchange6 deadline).
        // IP-литерал убирает DNS из схемы целиком.
        case .wireturn, .turnable:
            return true
        case .custom:
            guard let data = profile.payload.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data),
                  let root = object as? [String: Any]
            else { return false }
            let endpoints = root["endpoints"] as? [[String: Any]] ?? []
            return !endpoints.isEmpty
        default:
            return false
        }
    }

    /// Что пишем в журнал перед стартом endpoint-профиля: узел, к которому реально пойдёт
    /// хендшейк. Ядро печатает только «sending handshake initiation» без адреса, поэтому без
    /// этой строки разбор мёртвого WARP-профиля упирается в догадки.
    /// Адрес сервера для простого TCP-замера: хост и порт, без транспорта.
    static func serverAddress(_ profile: Profile) -> (host: String, port: Int)? {
        switch profile.kind {
        case .vless, .xray:
            guard let link = try? VLESSLink.parse(profile.payload) else { return nil }
            return (link.host, link.port)
        case .vmess:
            guard let link = VMessLink.parse(profile.payload) else { return nil }
            return (link.host, link.port)
        case .trojan:
            guard let link = TrojanLink.parse(profile.payload) else { return nil }
            return (link.host, link.port)
        case .shadowsocks:
            guard let link = ShadowsocksLink.parse(profile.payload) else { return nil }
            return (link.host, link.port)
        case .tuic:
            guard let link = TUICLink.parse(profile.payload) else { return nil }
            return (link.host, link.port)
        case .hysteria2:
            guard let link = Hysteria2Link.parse(profile.payload) else { return nil }
            return (link.host, link.port)
        case .mieru:
            guard let link = MieruLink.parse(profile.payload) else { return nil }
            return (link.host, link.port)
        case .wireguard, .amneziawg:
            guard let wg = WireGuardConfig.parse(profile.payload) else { return nil }
            return (wg.host, wg.port)
        case .custom:
            guard let data = profile.payload.data(using: .utf8),
                  let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { return nil }
            let outbounds = root["outbounds"] as? [[String: Any]] ?? []
            for item in outbounds {
                let server = (item["server"] as? String) ?? ""
                let port = (item["server_port"] as? NSNumber)?.intValue ?? 0
                if !server.isEmpty, port > 0 { return (server, port) }
            }
            let endpoints = root["endpoints"] as? [[String: Any]] ?? []
            for item in endpoints {
                guard let peers = item["peers"] as? [[String: Any]], let peer = peers.first else { continue }
                let server = (peer["address"] as? String) ?? ""
                let port = (peer["port"] as? NSNumber)?.intValue ?? 0
                if !server.isEmpty, port > 0 { return (server, port) }
            }
            return nil
        default:
            return nil
        }
    }

    static func endpointPeerLine(_ profile: Profile) -> String? {
        guard let host = endpointHost(profile) else { return nil }
        if isIPAddress(host) { return "узел: \(host)" }
        return "узел: \(host) → \(resolveHost(host) ?? "не разрешился")"
    }

    /// Хост хендшейка: адрес из `wg://`-ссылки, `wgConfig.endpoint` подписки wireturn
    /// или `peers[0].address` JSON-подписки.
    private static func endpointHost(_ profile: Profile) -> String? {
        switch profile.kind {
        case .wireguard, .amneziawg:
            return WireGuardConfig.parse(profile.payload)?.host
        case .wireturn, .turnable:
            guard let data = profile.payload.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data),
                  let root = object as? [String: Any],
                  let wg = root["wg"] as? [String: Any],
                  let endpoint = wg["endpoint"] as? String
            else { return nil }
            return endpoint.split(separator: ":").first.map(String.init)
        case .custom:
            guard let data = profile.payload.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data),
                  let root = object as? [String: Any],
                  let endpoints = root["endpoints"] as? [[String: Any]],
                  let peers = endpoints.first?["peers"] as? [[String: Any]],
                  let address = peers.first?["address"] as? String
            else { return nil }
            return address.split(separator: ":").first.map(String.init)
        default:
            return nil
        }
    }

    /// Уже IP-литерал? Тогда резолв не нужен.
    private static func isIPAddress(_ host: String) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 { return true }
        var v6 = in6_addr()
        return inet_pton(AF_INET6, host, &v6) == 1
    }

    /// Адрес узла до поднятия туннеля. Сначала DoH по IP (запрос не зависит от местного
    /// резолвера), и только потом системный `getaddrinfo`.
    ///
    /// Почему: на сетях с фильтрацией системный резолвер отдаёт подменённые адреса
    /// (www.cloudflare.com → 198.20.0.6). Для WARP это фатально: `engage.cloudflareclient.com`
    /// превращается в чужой IP, WireGuard шлёт хендшейк в пустоту — «WARP не работает».
    private static func resolveHost(_ host: String) -> String? {
        if isIPAddress(host) { return host }
        // Один и тот же узел встречается у десятка профилей: второй раз в сеть не идём.
        resolvedHostsLock.lock()
        let cached = resolvedHosts[host]
        resolvedHostsLock.unlock()
        if let cached { return cached }

        let resolved = resolveHostDoH(host) ?? resolveHostSystem(host)
        if let resolved {
            resolvedHostsLock.lock()
            resolvedHosts[host] = resolved
            resolvedHostsLock.unlock()
        }
        return resolved
    }

    private static var resolvedHosts: [String: String] = [:]
    private static let resolvedHostsLock = NSLock()

    private static func resolveHostSystem(_ host: String) -> String? {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_DGRAM,
                             ai_protocol: 0, ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return nil }
        defer { freeaddrinfo(first) }
        var pointer: UnsafeMutablePointer<addrinfo>? = first
        while let current = pointer {
            if let address = current.pointee.ai_addr {
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(address, current.pointee.ai_addrlen, &buffer, socklen_t(buffer.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    return String(cString: buffer)
                }
            }
            pointer = current.pointee.ai_next
        }
        return nil
    }

    /// DNS-over-HTTPS по адресу, а не по имени: имя резолвить нечем — резолвер и есть проблема.
    private static func resolveHostDoH(_ host: String) -> String? {
        let endpoints = [
            "https://1.1.1.1/dns-query?name=\(host)&type=A",
            "https://8.8.8.8/resolve?name=\(host)&type=A",
        ]
        for endpoint in endpoints {
            guard let url = URL(string: endpoint) else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = 5
            request.setValue("application/dns-json", forHTTPHeaderField: "accept")

            let semaphore = DispatchSemaphore(value: 0)
            var answer: String?
            URLSession.shared.dataTask(with: request) { data, _, _ in
                defer { semaphore.signal() }
                guard let data,
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let answers = object["Answer"] as? [[String: Any]]
                else { return }
                // Тип 1 — A-запись. CNAME пропускаем: нужен адрес, а не имя.
                for record in answers where (record["type"] as? Int) == 1 {
                    if let address = record["data"] as? String, isIPAddress(address) {
                        answer = address
                        return
                    }
                }
            }.resume()
            _ = semaphore.wait(timeout: .now() + 6)
            if let answer { return answer }
        }
        return nil
    }

    private static func wireguardEndpoint(
        tag: String,
        privateKey: String,
        publicKey: String,
        addresses: [String],
        mtu: Int,
        keepAlive: Int,
        peerHost: String,
        peerPort: Int,
        amnezia: [String: Any]? = nil
    ) -> [String: Any] {
        // Пир может быть задан доменом (WARP: engage.cloudflareclient.com). Через туннель его не
        // разрешить — туннеля ещё нет, DNS-запрос ушёл бы в никуда. Резолвим заранее, системой.
        let resolved = Self.resolveHost(peerHost) ?? peerHost
        var endpoint: [String: Any] = [
            "type": "wireguard",
            "tag": tag,
            "system": false,
            "mtu": mtu,
            "address": addresses,
            "private_key": privateKey,
            "peers": [
                [
                    "address": resolved,
                    "port": peerPort,
                    "public_key": publicKey,
                    "allowed_ips": ["0.0.0.0/0", "::/0"],
                    "persistent_keepalive_interval": keepAlive,
                ]
            ],
        ]
        if let amnezia, !amnezia.isEmpty {
            endpoint["amnezia_wg"] = amnezia
        }
        return endpoint
    }

    /// WireTurn/Turnable: WG-эндпоинт из payload с указанным тегом (для buildLive).
    /// Отличается от wireturnConfig тем, что возвращает только endpoint, а не весь конфиг.
    private static func wireturnEndpoint(payload: String, tag: String, mtu override: Int?) throws -> [String: Any] {
        guard let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let parsed = object as? [String: Any],
              let wg = parsed["wg"] as? [String: Any]
        else { throw BuildError.badPayload("wireturn JSON") }

        let endpoint = (wg["endpoint"] as? String) ?? "127.0.0.1:\(wireturnPort)"
        let parts = endpoint.split(separator: ":")
        let host = parts.count > 0 ? String(parts[0]) : "127.0.0.1"
        var port = parts.count > 1 ? (Int(parts[1]) ?? wireturnPort) : wireturnPort
        // Замер при поднятом VPN: транспорт приложения слушает сдвинутый порт
        // (probeShift), значит и эндпоинт в конфиге пробы должен смотреть туда же —
        // иначе упрётся в 9000, занятый системным туннелем.
        if probeShift > 0, port == wireturnPort { port += probeShift }

        let addresses = (wg["address"] as? String ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        return wireguardEndpoint(
            tag: tag,
            privateKey: wg["privateKey"] as? String ?? "",
            publicKey: wg["publicKey"] as? String ?? "",
            addresses: addresses,
            mtu: override ?? Int(wg["mtu"] as? String ?? "") ?? 1280,
            keepAlive: Int(wg["persistentKeepalive"] as? String ?? "") ?? 25,
            peerHost: host,
            peerPort: port
        )
    }

    /// wireturn: WG-эндпоинт смотрит в локальный порт Turnable (в подписке это `127.0.0.1:9000`).
    private static func wireturnConfig(_ payload: String, mtu override: Int?) throws -> [String: Any] {
        guard let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let parsed = object as? [String: Any],
              let wg = parsed["wg"] as? [String: Any]
        else { throw BuildError.badPayload("wireturn JSON") }

        let endpoint = (wg["endpoint"] as? String) ?? "127.0.0.1:\(wireturnPort)"
        let parts = endpoint.split(separator: ":")
        let host = parts.count > 0 ? String(parts[0]) : "127.0.0.1"
        var port = parts.count > 1 ? (Int(parts[1]) ?? wireturnPort) : wireturnPort
        // Замер при поднятом VPN: транспорт приложения слушает сдвинутый порт
        // (probeShift), значит и эндпоинт в конфиге пробы должен смотреть туда же —
        // иначе упрётся в 9000, занятый системным туннелем.
        if probeShift > 0, port == wireturnPort { port += probeShift }

        let addresses = (wg["address"] as? String ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        let config = endpointConfig(endpoint: wireguardEndpoint(
            tag: "wg-out",
            privateKey: wg["privateKey"] as? String ?? "",
            publicKey: wg["publicKey"] as? String ?? "",
            addresses: addresses,
            mtu: override ?? Int(wg["mtu"] as? String ?? "") ?? 1280,
            keepAlive: Int(wg["persistentKeepalive"] as? String ?? "") ?? 25,
            peerHost: host,
            peerPort: port
        ), udpThroughTunnel: true)
        return config
    }

    /// Достаёт из панельного JSON один endpoint или outbound и перевешивает ему тег.
    private static func customEntry(payload: String, tag: String) -> (outbounds: [[String: Any]], endpoints: [[String: Any]])? {
        guard let data = payload.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data),
              let root = parsed as? [String: Any]
        else { return nil }

        if let endpoints = root["endpoints"] as? [[String: Any]],
           var endpoint = endpoints.first,
           let peers = endpoint["peers"] as? [[String: Any]], !peers.isEmpty {
            endpoint = sanitize(endpoint) as? [String: Any] ?? endpoint
            endpoint["tag"] = tag
            if var peerList = endpoint["peers"] as? [[String: Any]] {
                for index in peerList.indices {
                    if let host = peerList[index]["address"] as? String,
                       let resolved = Self.resolveHost(host) {
                        peerList[index]["address"] = resolved
                    }
                }
                endpoint["peers"] = peerList
            }
            return ([], [endpoint])
        }

        if let outbounds = root["outbounds"] as? [[String: Any]] {
            let usable = outbounds.filter {
                ($0["type"] as? String) != "direct"
                    && ($0["type"] as? String) != "block"
                    && ($0["type"] as? String) != "dns"
                    && $0["server"] != nil
            }
            if var outbound = usable.first {
                outbound = sanitize(outbound) as? [String: Any] ?? outbound
                outbound["tag"] = tag
                return ([outbound], [])
            }
        }
        return nil
    }

    /// Убирает ключи, которых нет в ядре: панель дописывает `amnezia_wg_*` в wireguard-endpoint,
    /// а sing-box на неизвестном поле отказывается разбирать конфиг целиком.
    private static func sanitize(_ value: Any) -> Any {
        if let dict = value as? [String: Any] {
            var result: [String: Any] = [:]
            for (key, item) in dict {
                if key == "amnezia_wg", let amnezia = item as? [String: Any] {
                    // Неизвестное поле ядро не примет и отвергнет конфиг целиком, поэтому
                    // оставляем только известные. Флаги AWG 3.1 повторяют поведение Throne PC:
                    // в конфиг попадает только включённый флаг, `false` не отправляем.
                    var filtered: [String: Any] = [:]
                    for (field, fieldValue) in amnezia
                    where WireGuardConfig.knownAmneziaFields.contains(field) {
                        if field == "random_trailers" || field == "disable_cookies" {
                            let on = (fieldValue as? Bool) == true
                                || (fieldValue as? Int) == 1
                                || (fieldValue as? String).map { WireGuardConfig.amneziaFlag($0) } == true
                            if on { filtered[field] = true }
                            continue
                        }
                        filtered[field] = fieldValue
                    }
                    result[key] = filtered
                } else {
                    result[key] = sanitize(item)
                }
            }
            return result
        }
        if let array = value as? [Any] {
            return array.map { sanitize($0) }
        }
        return value
    }

    /// Готовый конфиг sing-box из подписки: подменяем только `inbounds` (TUN в приложении недоступен)
    /// и гарантируем `route.final`, иначе sing-box не выберет исходящее.
    private static func customConfig(_ payload: String) throws -> [String: Any] {
        guard let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let raw = object as? [String: Any]
        else { throw BuildError.badPayload("sing-box JSON") }

        // Панель кладёт в wireguard-endpoint поля amnezia_wg_* — ядро их не знает и
        // отказывается парсить конфиг целиком (`unknown field "disable_cookies"`).
        // Срезаем их, чтобы конфиг хотя бы загрузился и было видно настоящую ошибку.
        var config = sanitize(raw) as? [String: Any] ?? raw

        config["inbounds"] = [inbound()]
        if config["log"] == nil {
            config["log"] = ["level": "info", "timestamp": true]
        }
        // DNS: если в конфиге есть WireGuard-эндпоинт — резолвим внутри него (панельный вариант
        // `udp 1.1.1.1 detour=<endpoint>` терял первый запрос до хендшейка, а системный резолвер
        // отдаёт подменённые адреса). Для обычных outbound'ов хватает системного.
        let endpointTag = ((config["endpoints"] as? [[String: Any]])?.first?["tag"] as? String)
        let dns = dnsConfig(detour: endpointTag)
        config["dns"] = dns.block

        var route = (config["route"] as? [String: Any]) ?? [:]
        // Панель ставит true, а платформы (NE) в dev-режиме нет: ядро падает с
        // «no available network interface» на любом outbound. Поэтому не «если nil», а всегда.
        route["auto_detect_interface"] = false
        // Панель оставляет здесь ссылку на свой сервер ("local"/"proxy"). После подмены DNS
        // такого тега нет — имена резолвились бы с ошибкой, поэтому указываем свой.
        route["default_domain_resolver"] = dns.tag

        // Эндпоинты WireGuard приходят с доменом в piere (WARP: engage.cloudflareclient.com).
        // Резолвить его через туннель нельзя — туннеля ещё нет, поэтому подставляем IP заранее.
        if var endpoints = config["endpoints"] as? [[String: Any]] {
            for index in endpoints.indices {
                var endpoint = endpoints[index]
                if var peers = endpoint["peers"] as? [[String: Any]] {
                    for peerIndex in peers.indices {
                        if let host = peers[peerIndex]["address"] as? String,
                           let resolved = Self.resolveHost(host) {
                            peers[peerIndex]["address"] = resolved
                        }
                    }
                    endpoint["peers"] = peers
                }
                endpoints[index] = endpoint
            }
            config["endpoints"] = endpoints
        }
        if route["final"] == nil {
            let outbounds = (config["outbounds"] as? [[String: Any]]) ?? []
            let endpoints = (config["endpoints"] as? [[String: Any]]) ?? []
            if let tag = (outbounds.first?["tag"] as? String) ?? (endpoints.first?["tag"] as? String) {
                route["final"] = tag
            }
        }
        config["route"] = route

        var experimental = (config["experimental"] as? [String: Any]) ?? [:]
        var clash = (experimental["clash_api"] as? [String: Any]) ?? [:]
        if clash["external_controller"] == nil {
            clash["external_controller"] = "127.0.0.1:\(clashPort)"
        }
        // Секрет задаём всегда, даже если он был в пользовательском конфиге: клиент ходит
        // к API только со своим значением, чужое привело бы к 401 на всех запросах.
        clash["secret"] = ClashSecret.value
        experimental["clash_api"] = clash
        config["experimental"] = experimental
        return config
    }
}
