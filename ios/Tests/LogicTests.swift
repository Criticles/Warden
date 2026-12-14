import XCTest
@testable import Warden

/// Тесты чистой логики: парсер ссылок, сборщик конфига, санитайзер маршрутов.
/// Гоняются на симуляторе в CI — ловят поломки до сборки и до телефона.
final class LogicTests: XCTestCase {

    // MARK: - Парсер подписок

    func testParseVless() throws {
        let link = "vless://11111111-2222-3333-4444-555555555555@example.com:443"
            + "?type=ws&path=%2Fpath&host=cdn.example.com&security=tls&sni=example.com#Мой сервер"
        let profile = try XCTUnwrap(ProfileParser.parse(link: link))
        XCTAssertEqual(profile.kind, .vless)
        XCTAssertEqual(profile.payload, link)
        XCTAssertEqual(profile.name, "Мой сервер")
    }

    func testParseXhttpBecomesXray() throws {
        let link = "vless://11111111-2222-3333-4444-555555555555@example.com:443"
            + "?type=xhttp&path=%2F&security=tls&sni=example.com#XHTTP"
        let profile = try XCTUnwrap(ProfileParser.parse(link: link))
        XCTAssertEqual(profile.kind, .xray)
    }

    func testParseHysteria2() throws {
        let link = "hysteria2://password@example.com:443/?sni=example.com#Hy2"
        let profile = try XCTUnwrap(ProfileParser.parse(link: link))
        XCTAssertEqual(profile.kind, .hysteria2)
        XCTAssertEqual(profile.name, "Hy2")
    }

    func testParseAmneziaWG() throws {
        // AmneziaWG отличается от WireGuard наличием обфускационных параметров:
        // без них amneziawg:// честно разбирается как обычный WireGuard.
        let ini = "[Interface]\nPrivateKey = cAKNTAT2zbN4cXvXMg5R6bH7XqY9Z3A0x1o2P3Q4R5S=\n"
            + "Address = 172.16.0.2/32\nDNS = 1.1.1.1\n"
            + "Jc = 4\nJmin = 40\nJmax = 70\nI1 = 1234567890abcdef\n"
            + "[Peer]\nPublicKey = abcdef0123456789abcdef0123456789abcdef01\n"
            + "Endpoint = 8.8.8.8:51820\n"
        let base64 = Data(ini.utf8).base64EncodedString()
        let profile = try XCTUnwrap(ProfileParser.parse(link: "amneziawg://" + base64 + "#WG"))
        XCTAssertEqual(profile.kind, .amneziawg)
        XCTAssertEqual(profile.badge, "AmneziaWG", "бейдж различает AWG и обычный WireGuard")
    }

    func testParsePlainWireGuardStaysWireGuard() throws {
        // amneziawg:// без параметров обфускации — это обычный WireGuard.
        let ini = "[Interface]\nPrivateKey = cAKNTAT2zbN4cXvXMg5R6bH7XqY9Z3A0x1o2P3Q4R5S=\n"
            + "Address = 172.16.0.2/32\nDNS = 1.1.1.1\n"
            + "[Peer]\nPublicKey = abcdef0123456789abcdef0123456789abcdef01\n"
            + "Endpoint = 8.8.8.8:51820\n"
        let base64 = Data(ini.utf8).base64EncodedString()
        let profile = try XCTUnwrap(ProfileParser.parse(link: "amneziawg://" + base64 + "#WG"))
        XCTAssertEqual(profile.kind, .wireguard)
        XCTAssertEqual(profile.badge, "WireGuard")
    }

    func testParseGarbageReturnsNil() {
        XCTAssertNil(ProfileParser.parse(link: "не ссылка вообще"))
        XCTAssertNil(ProfileParser.parse(link: "https://example.com/something"))
    }

    // MARK: - Сборка конфига

    func testBuildVlessConfigStructure() throws {
        let link = "vless://11111111-2222-3333-4444-555555555555@example.com:443"
            + "?type=ws&path=%2Fpath&host=cdn.example.com&security=tls&sni=example.com#Тест"
        let profile = try XCTUnwrap(ProfileParser.parse(link: link))
        let json = try ConfigBuilder.build(profile: profile, plan: nil, quickPlan: nil,
                                           ruleSetPaths: [:])
        let data = try XCTUnwrap(json.data(using: .utf8))
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        // Каркас sing-box: dns, вход, выход, маршрут, clash_api.
        XCTAssertNotNil(root["dns"])
        XCTAssertNotNil(root["inbounds"])
        XCTAssertNotNil(root["route"])
        XCTAssertNotNil(root["experimental"])

        let outbounds = try XCTUnwrap(root["outbounds"] as? [[String: Any]])
        let tags = outbounds.compactMap { $0["tag"] as? String }
        XCTAssertTrue(tags.contains("direct"), "в конфиге всегда есть direct")
    }

    func testBuildAmneziaWGConfigContainsEndpoint() throws {
        let ini = "[Interface]\nPrivateKey = cAKNTAT2zbN4cXvXMg5R6bH7XqY9Z3A0x1o2P3Q4R5S=\n"
            + "Address = 172.16.0.2/32\nDNS = 1.1.1.1\n"
            + "[Peer]\nPublicKey = abcdef0123456789abcdef0123456789abcdef01\n"
            + "Endpoint = 8.8.8.8:51820\n"
        let base64 = Data(ini.utf8).base64EncodedString()
        let profile = try XCTUnwrap(ProfileParser.parse(link: "amneziawg://" + base64 + "#WG"))
        let json = try ConfigBuilder.build(profile: profile, plan: nil, quickPlan: nil,
                                           ruleSetPaths: [:])
        let data = try XCTUnwrap(json.data(using: .utf8))
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let endpoints = root["endpoints"] as? [[String: Any]]
        XCTAssertNotNil(endpoints, "WireGuard/AmneziaWG собирается endpoint-ом формата 1.11+")
    }

    // MARK: - WireTurn: контракт payload

    /// parseWireturn кладёт клиентский конфиг в payload["kernel"] напрямую (без
    /// вложенного "config"). TunnelSetup обязан писать в meta.turnableConfig ровно
    /// payload["kernel"] — регресс: раньше искал kernel["config"] и транспорт в
    /// расширении молча не стартовал (127.0.0.1:9000 никто не слушал).
    func testWireturnKernelIsClientConfigNotWrapped() throws {
        let client = """
        {"type": "relay",
         "uuid": "11111111-1111-4111-8111-111111111111",
         "servers": {"s1": {"gateway": "turn.example.com:3478",
                            "platforms": {"vkteams-turn": {"platform": "vkteams", "public": true}}}},
         "routes": {"r1": {"socket": "udp", "port_hint": 8080}}}
        """
        let wireturn = """
        [{"name": "s1",
          "kernelConfig": {"config": \(client)},
          "wgConfig": {"endpoint": "127.0.0.1:9000", "address": "172.16.0.2/32", "mtu": "1200"}}]
        """
        let profiles = ProfileParser.parse(text: wireturn)
        XCTAssertEqual(profiles.count, 1, "wireturn-массив обязан импортироваться")
        let profile = try XCTUnwrap(profiles.first)
        XCTAssertEqual(profile.kind, .wireturn)

        let data = try XCTUnwrap(profile.payload.data(using: .utf8))
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let kernel = try XCTUnwrap(root["kernel"] as? [String: Any])
        // kernel — это сам клиентский конфиг 0.10, а не обёртка {"config": …}.
        XCTAssertNotNil(kernel["servers"], "kernel обязан быть клиентским конфигом напрямую")
        XCTAssertNotNil(kernel["routes"])
        XCTAssertNil(kernel["config"], "обёртка kernel[\"config\"] рвёт TunnelSetup")
        // wg под своим ключом: ConfigBuilder читает именно его.
        let wg = try XCTUnwrap(root["wg"] as? [String: Any])
        XCTAssertEqual(wg["endpoint"] as? String, "127.0.0.1:9000")
    }

    // MARK: - Санитайзер маршрутов

    func testSanitizeDropsFoldersWithoutConditions() {
        let plain = RoutePlanRule(name: "Пустая папка", outbound: "direct")
        let withDomain = RoutePlanRule(name: "С доменом", outbound: "direct",
                                       attrs: [RoutePlanAttr(attr: "domain",
                                                             values: ["example.com"])])
        // Папка без условий (кроме outbound) ловит весь трафик — вырезается.
        XCTAssertNil(RouteAttribute.sanitized(plain))
        // Папка с доменом выживает.
        let kept = RouteAttribute.sanitized(withDomain)
        XCTAssertNotNil(kept)
        XCTAssertEqual(kept?.name, "С доменом")
        // Автодобавление outbound-атрибута: счётчик и редактор показывают одно и то же.
        XCTAssertTrue(kept?.attrs.contains(where: { $0.attr == "outbound" }) == true)
    }

    // MARK: - Хранение папок маршрута

    /// Папка с портом обязана переживать сохранение и перезапуск: порт кодируется
    /// числами (как ждёт ядро), декодер обязан читать их обратно строками. Раньше
    /// папка «Proxy port» исчезала после перезахода — теперь это регресс-тест.
    func testFolderWithPortSurvivesStorageRoundtrip() throws {
        var folder = RoutePlanRule(name: "Proxy port", outbound: "proxy")
        folder.action = "route"
        folder.attrs = [RoutePlanAttr(attr: "port", values: ["9339"])]
        var plan = RoutePlan(name: "Проверка")
        plan.rules = [folder]

        let data = try JSONEncoder().encode([plan])
        let restored = try JSONDecoder().decode([RoutePlan].self, from: data)

        let back = try XCTUnwrap(restored.first?.rules.first)
        XCTAssertEqual(back.name, "Proxy port")
        let port = try XCTUnwrap(back.attrs.first { $0.attr == "port" })
        XCTAssertEqual(port.values, ["9339"])
        // Санайзер не имеет права вырезать папку с условием по порту.
        let sanitized = RouteAttribute.sanitized(back)
        XCTAssertNotNil(sanitized, "папка с портом вырезана санайзером после перезахода")
    }

    /// Служебные папки сохраняют locked: без него санайзер режет их на каждом запуске.
    func testServiceFolderKeepsLockedFlag() throws {
        var folder = RoutePlanRule(name: "Proxy", outbound: "proxy")
        folder.locked = true
        folder.action = "route"
        var plan = RoutePlan(name: "Быстрые правила")
        plan.isSystem = true
        plan.rules = [folder]

        let data = try JSONEncoder().encode([plan])
        let restored = try JSONDecoder().decode([RoutePlan].self, from: data)

        let back = try XCTUnwrap(restored.first?.rules.first)
        XCTAssertTrue(back.locked, "locked потерялся при сохранении — служебная папка будет вырезана санайзером")
    }
}
