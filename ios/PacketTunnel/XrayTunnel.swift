import Foundation
import Libbox
import NetworkExtension

/// Приёмник логов ядра в журнал расширения. Без него наружу видно только
/// «ядро стартовало», а причина отказа остаётся внутри процесса.
final class XrayTunnelLogSink: NSObject, LibboxLibboxXrayLogSinkProtocol {
    static let shared = XrayTunnelLogSink()

    func writeLog(_ message: String?) {
        guard let text = message?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return
        }
        // Debug — внутренняя кухня XHTTP (XMUX, dialing): строка на каждый запрос.
        if text.contains("[Debug]") { return }
        TunnelLog.write("xray: " + text)
    }
}

/// Системный туннель на ядре Xray.
///
/// Зачем отдельный путь: XHTTP sing-box не умеет, поэтому для таких профилей расширение
/// поднимает Xray и не поднимает sing-box — одно ядро в памяти, лимит расширения не мешает.
/// Дескриптор utun берём у `NEPacketTunnelProvider` и передаём ядру через `xray.tun.fd`:
/// так форк Xray читает пакеты прямо из туннеля (ветка «fd from system» в tun_darwin.go).
enum XrayTunnel {
    static let mtu = 1420
    static let ipv4Address = "172.19.0.1"
    static let ipv4Mask = "255.255.255.252"
    static let ipv6Address = "fdfe:dcba:9876::1"
    static let ipv6Prefix = 126
    /// DNS «в туннель»: 53-й порт Xray перехватывает сам и разрешает через прокси.
    static let dnsServer = "172.19.0.1"

    enum TunnelError: LocalizedError {
        case settings(String)
        case noDescriptor
        case start(String)

        var errorDescription: String? {
            switch self {
            case .settings(let text): return "Xray: настройки туннеля — \(text)"
            case .noDescriptor: return "Xray: не удалось получить дескриптор utun"
            case .start(let text): return "Xray: ядро не запустилось — \(text)"
            }
        }
    }

    /// Настройки туннеля плюс дескриптор utun. Синхронно: вызывается из фоновой очереди
    /// старта, а `setTunnelNetworkSettings` ждём семафором (колбэк приходит на очередь провайдера).
    static func open(provider: NEPacketTunnelProvider) throws -> Int32 {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.mtu = NSNumber(value: mtu)

        let ipv4 = NEIPv4Settings(addresses: [ipv4Address], subnetMasks: [ipv4Mask])
        ipv4.includedRoutes = [NEIPv4Route.default()]
        settings.ipv4Settings = ipv4

        let ipv6 = NEIPv6Settings(addresses: [ipv6Address], networkPrefixLengths: [NSNumber(value: ipv6Prefix)])
        ipv6.includedRoutes = [NEIPv6Route.default()]
        settings.ipv6Settings = ipv6

        settings.dnsSettings = NEDNSSettings(servers: [dnsServer])

        let semaphore = DispatchSemaphore(value: 0)
        var failure: Error?
        provider.setTunnelNetworkSettings(settings) { error in
            failure = error
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + 30) == .timedOut {
            // Ответ мог прийти позже: настройки, возможно, уже применились.
            reset(provider: provider)
            throw TunnelError.settings("нет ответа за 30 с")
        }
        if let failure {
            reset(provider: provider)
            throw TunnelError.settings(failure.localizedDescription)
        }

        // Два способа, как и в PlatformInterface у sing-box: сначала напрямую из packetFlow,
        // затем поиск utun по control-имени средствами libbox. На iPhone рабочим оказался
        // второй — KVC по packetFlow там отдаёт nil.
        if let fd = provider.packetFlow.value(forKeyPath: "socket.fileDescriptor") as? Int32, fd > 0 {
            TunnelLog.write("xray: дескриптор utun \(fd) из packetFlow")
            return fd
        }
        let loopFD = LibboxGetTunnelFileDescriptor()
        if loopFD > 0 {
            TunnelLog.write("xray: дескриптор utun \(loopFD) из libbox")
            return loopFD
        }
        TunnelLog.write("xray: дескриптор utun не найден (packetFlow и libbox пусты)")
        // Критично: настройки уже применены, и маршруты «всё в туннель» остаются в системе.
        // Без сброса телефон остаётся без интернета, а VPN при этом «не подключён» —
        // выключить его можно только через Настройки. Снимаем настройки перед выходом.
        reset(provider: provider)
        throw TunnelError.noDescriptor
    }

    /// Снять настройки туннеля: возвращает телефону обычную маршрутизацию.
    static func reset(provider: NEPacketTunnelProvider) {
        let semaphore = DispatchSemaphore(value: 0)
        provider.setTunnelNetworkSettings(nil) { _ in semaphore.signal() }
        _ = semaphore.wait(timeout: .now() + 10)
        TunnelLog.write("xray: настройки туннеля сняты")
    }

    /// Запуск ядра. Возвращает false, если Xray отказался стартовать (текст — в журнале).
    static func start(link: String, fd: Int32) throws -> Bool {
        // Ядро читает дескриптор из окружения: другого способа передать его на iOS нет.
        setenv("xray.tun.fd", String(fd), 1)

        guard let parsed = try? VLESSLink.parse(link) else {
            throw TunnelError.start("ссылка профиля не разобрана")
        }
        let json = XrayConfig.tunConfig(link: parsed, mtu: mtu)
        LibboxXraySetLogSink(XrayTunnelLogSink.shared)

        var error: NSError?
        let ok = LibboxXrayStart(json, &error)
        if !ok {
            // Ядро не поднялось — маршруты в мёртвый туннель держать нельзя.
            throw TunnelError.start(error?.localizedDescription ?? "без текста")
        }
        TunnelLog.write("xray: ядро поднято, \(parsed.host):\(parsed.port) \(parsed.transport)")
        return true
    }

    static func stop() {
        guard LibboxXrayIsRunning() else { return }
        var error: NSError?
        _ = LibboxXrayStop(&error)
        LibboxXraySetLogSink(nil)
        TunnelLog.write("xray: остановлен")
    }
}
