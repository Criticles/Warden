import Foundation

/// Сборка конфига Xray для профилей, которые sing-box не умеет.
///
/// Пока это VLESS + XHTTP: панель отдаёт такую ссылку с `type=xhttp`, а sing-box поддерживает
/// только tcp/ws/grpc/quic. Xray поднимается рядом с sing-box (оба линкуются в Libbox) и
/// слушает собственный socks-инбаунд на 127.0.0.1:7892 — через него идёт проверка.
enum XrayConfig {
    /// Порт первого socks-входа helper'а: по одному на XHTTP-сервер, как в Throne.
    static let helperPortBase = 10808

    /// Конфиг helper'а «как в Throne»: по socks-входу на каждый XHTTP-сервер пула,
    /// правило разводит вход в свой outbound. sing-box ходит в эти входы
    /// (socks-outbound'ы пула), helper передаёт трафик в VLESS XHTTP.
    static func helperConfig(links: [String: String], ports: [String: Int]) -> String {
        var inbounds: [[String: Any]] = []
        var outbounds: [[String: Any]] = []
        var rules: [[String: Any]] = []
        for tag in links.keys.sorted() {
            guard let port = ports[tag],
                  let parsed = try? VLESSLink.parse(links[tag] ?? "")
            else { continue }
            let inTag = "helper-" + tag
            let outTag = "helper-out-" + tag
            inbounds.append([
                "tag": inTag,
                "listen": "127.0.0.1",
                "port": port,
                "protocol": "socks",
                "settings": ["auth": "noauth", "udp": true],
            ])
            outbounds.append(outbound(link: parsed, tag: outTag))
            rules.append(["type": "field", "inboundTag": [inTag], "outboundTag": outTag])
        }
        let config: [String: Any] = [
            "log": ["loglevel": "warning"],
            "inbounds": inbounds,
            "outbounds": outbounds,
            "routing": ["rules": rules],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return "{}" }
        return json
    }

    /// Локальный socks-порт Xray. Не пересекается с mixed-инбаундом sing-box (7891).
    static let socksPort = 7892
    /// Сдвиг портов ядра приложения при замере под поднятым VPN: 7892/8892 может
    /// занимать само расширение (активен XHTTP-сервер), поэтому ядро приложения
    /// уходит на 8892+сдвиг. Ставит DevEngine вместе с ConfigBuilder.probeShift.
    static var portShift = 0
    /// Первый порт общего конфига: по одному входу на сервер, как у sing-box в 21000+.
    static let socksPortBase = 7892
    /// HTTP-входы для проб: Xray-socks не понимает HTTP CONNECT, которым ходит Probe,
    /// поэтому рядом с каждым socks-входом поднимаем http на 8892+.
    static let httpPortBase = 8892

    private static func httpInbound(_ index: Int) -> [String: Any] {
        [
            "tag": "http-" + String(index),
            "listen": "127.0.0.1",
            "port": httpPortBase + portShift + index,
            "protocol": "http",
            "settings": [:],
        ]
    }

    /// Общий конфиг: по socks-входу и outbound'у на каждый XHTTP-сервер, правила разводят
    /// вход в свой сервер. Так Xray меряет все свои профили разом, а не перезапуском на каждый.
    static func buildPool(links: [(id: UUID, link: VLESSLink)],
                          interface: String? = nil) -> (json: String, ports: [UUID: Int]) {
        var inbounds: [[String: Any]] = []
        var outbounds: [[String: Any]] = []
        var rules: [[String: Any]] = []
        var ports: [UUID: Int] = [:]
        for (index, entry) in links.enumerated() {
            let port = socksPortBase + portShift + index
            let inTag = "socks-" + String(index)
            let httpTag = "http-" + String(index)
            let outTag = "proxy-" + String(index)
            inbounds.append([
                "tag": inTag,
                "listen": "127.0.0.1",
                "port": port,
                "protocol": "socks",
                "settings": ["auth": "noauth", "udp": true],
            ])
            inbounds.append(httpInbound(index))
            outbounds.append(outbound(link: entry.link, tag: outTag, interface: interface))
            rules.append(["type": "field", "inboundTag": [inTag, httpTag], "outboundTag": outTag])
            // Замер идёт через http-вход: Probe говорит HTTP CONNECT, socks его не понимает.
            ports[entry.id] = httpPortBase + portShift + index
        }
        outbounds.append(["protocol": "freedom", "tag": "direct"])
        let config: [String: Any] = [
            "log": ["loglevel": "warning"],
            "inbounds": inbounds,
            "outbounds": outbounds,
            "routing": ["rules": rules],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8)
        else { return ("{}", [:]) }
        return (json, ports)
    }

    static func build(link: VLESSLink, interface: String? = nil) -> [String: Any] {
        return [
            "log": ["loglevel": "warning"],
            "inbounds": [[
                "tag": "socks-in",
                "listen": "127.0.0.1",
                "port": socksPort + portShift,
                "protocol": "socks",
                "settings": ["auth": "noauth", "udp": true],
            ], httpInbound(0)],
            "outbounds": [outbound(link: link, tag: "proxy", interface: interface)],
        ]
    }

    /// Системный туннель: TUN-инбаунд Xray поверх дескриптора utun, который даёт
    /// NEPacketTunnelProvider. sing-box при этом не запускается — в памяти одно ядро.
    static func tunConfig(link: VLESSLink, mtu: Int, interfaceName: String) -> String {
        let config: [String: Any] = [
            "log": ["loglevel": "warning"],

            // Модуль DNS нужен самому ядру: без него домен сервера (cdn.aristasia.moe)
            // пришлось бы спрашивать у системного резолвера, а он смотрит в наш же
            // туннель — вышла бы петля. Ответы приложения сюда не идут: 53-й порт
            // уходит через прокси правилом ниже.
            "dns": ["servers": ["1.1.1.1", "8.8.8.8"], "queryStrategy": "UseIPv4"],
            "inbounds": [
            [
                "tag": "tun-in",
                "protocol": "tun",
                "settings": [
                    // Имя — реального utun, который дала iOS: ядро по нему находит
                    // индекс туннеля и исключает его из кандидатов на исходящий трафик.
                    // Адреса, DNS и маршруты ставит NEVPNManager: автонастройку
                    // (autoSystemRoutingTable) не включаем, в этой версии это список
                    // префиксов, а не флаг, и расширению такие вызовы запрещены.
                    "name": interfaceName,
                    "mtu": mtu,
                ],
                "sniffing": ["enabled": true, "destOverride": ["http", "tls", "quic"]],
            ],
            // Локальные входы для проб: монитор связи и приложение меряют выход
            // через http-вход (socks не понимает HTTP CONNECT, которым ходит Probe).
            httpInbound(0),
            [
                "tag": "socks-in",
                "listen": "127.0.0.1",
                "port": socksPort + portShift,
                "protocol": "socks",
                "settings": ["auth": "noauth", "udp": true],
            ],
            ],
            // Исходящие сокеты ядро обязано вешать на физический интерфейс,
            // иначе его же пакеты возвращаются в туннель и трафик зацикливается.
            "autoOutboundsInterface": "auto",
            "outbounds": [
                outbound(link: link, tag: "proxy"),
                ["tag": "direct", "protocol": "freedom"],
            ],
            "routing": [
                "domainStrategy": "AsIs",
                // DNS устройства идёт на 1.1.1.1 из настроек туннеля, и его тоже
                // гоним через прокси: свой резолвер (dns-out) здесь не помогает —
                // он спрашивает напрямую, а провайдер отвечает NXDOMAIN на часть
                // доменов. Через сервер ответ честный.
                "rules": [["type": "field", "port": "53", "outboundTag": "proxy"]],
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8)
        else { return "{}" }
        return json
    }

    // `interface`: привязка исходящих сокетов к физической сети — нужна замеру под
    // поднятым VPN: без неё Xray уходит в utun и меряется активный сервер туннеля.
    private static func outbound(link: VLESSLink, tag: String, interface: String? = nil) -> [String: Any] {
        var user: [String: Any] = ["id": link.uuid, "encryption": "none"]
        if let flow = link.flow, !flow.isEmpty {
            user["flow"] = flow
        }

        var stream: [String: Any] = [
            "network": link.transport.isEmpty ? "tcp" : link.transport,
        ]

        switch link.security.lowercased() {
        case "reality":
            stream["security"] = "reality"
            var reality: [String: Any] = ["serverName": link.serverName ?? link.host]
            if let fingerprint = link.fingerprint { reality["fingerprint"] = fingerprint }
            if let publicKey = link.publicKey { reality["publicKey"] = publicKey }
            if let shortID = link.shortID { reality["shortId"] = shortID }
            stream["realitySettings"] = reality
        case "tls":
            stream["security"] = "tls"
            var tls: [String: Any] = ["serverName": link.serverName ?? link.host]
            if let fingerprint = link.fingerprint { tls["fingerprint"] = fingerprint }
            if !link.alpn.isEmpty { tls["alpn"] = link.alpn }
            stream["tlsSettings"] = tls
        default:
            stream["security"] = "none"
        }

        // XHTTP: путь, Host-заголовок, режим и extra-объект (uplinkHTTPMethod и прочее).
        if link.transport == "xhttp" {
            var xhttp: [String: Any] = [:]
            if let path = link.path { xhttp["path"] = path }
            if let host = link.hostHeader { xhttp["host"] = host }
            // Без mode Xray по умолчанию берёт auto, но панели иногда кладут пустую строку —
            // тогда ядро падает на разборе конфига, поэтому подставляем явно.
            let mode = (link.mode ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            xhttp["mode"] = mode.isEmpty ? "auto" : mode
            if let extra = link.extra,
               let data = extra.removingPercentEncoding?.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data),
               let dict = object as? [String: Any] {
                xhttp["extra"] = dict
            }
            stream["xhttpSettings"] = xhttp
        }

        if let interface, !interface.isEmpty {
            stream["sockopt"] = ["interface": interface]
        }

        return [
            "tag": tag,
            "protocol": "vless",
            "settings": [
                "vnext": [[
                    "address": link.host,
                    "port": link.port,
                    "users": [user],
                ]],
            ],
            "streamSettings": stream,
        ]
    }
}
