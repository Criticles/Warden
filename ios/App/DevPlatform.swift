import Foundation
import Libbox
import Network

/// Платформенная заглушка для запуска ядра **внутри приложения**.
///
/// В dev-режиме нет TUN: sing-box слушает локальный SOCKS, поэтому `openTun`
/// не вызывается вовсе. Всё остальное ядро может спросить — и получает
/// либо пустой ответ, либо понятную ошибку.
///
/// Набор методов повторяет `LibboxPlatformInterfaceProtocol` из ядра 183cf759:
/// там появились shell/SSH/SFTP/bridge/auto-redirect. На iOS они невозможны, поэтому
/// заглушки либо возвращают false/пустую строку, либо бросают ошибку — но сигнатуры
/// обязаны совпадать с протоколом дословно, иначе Swift не собирается.
final class DevPlatform: NSObject, LibboxPlatformInterfaceProtocol, LibboxCommandServerHandlerProtocol {
    private let onLog: (String) -> Void
    /// Монитор сети: без него ядро не знает основной интерфейс и пишет
    /// `network: missing default interface`, а при смене сети не пересобирает маршрут.
    private var pathMonitor: Network.NWPathMonitor?
    private var lastPathDescription = ""

    init(onLog: @escaping (String) -> Void) {
        self.onLog = onLog
        super.init()
    }

    private func unsupported(_ code: Int, _ text: String) -> NSError {
        NSError(domain: "com.criticles.warden.dev", code: code,
                userInfo: [NSLocalizedDescriptionKey: text])
    }

    // MARK: - TUN и сеть

    func openTun(_: LibboxTunOptionsProtocol?, ret0_: UnsafeMutablePointer<Int32>?) throws {
        throw unsupported(1, "dev-режим не использует TUN")
    }

    func usePlatformAutoDetectControl() -> Bool { false }
    func autoDetectControl(_: Int32) throws {}

    func findConnectionOwner(_: Int32, sourceAddress _: String?, sourcePort _: Int32,
                             destinationAddress _: String?, destinationPort _: Int32) throws -> LibboxConnectionOwner
    {
        throw unsupported(2, "владелец соединения недоступен на iOS")
    }

    func startDefaultInterfaceMonitor(_ listener: LibboxInterfaceUpdateListenerProtocol?) throws {
        guard let listener else { return }
        try? closeDefaultInterfaceMonitor(listener)
        let monitor = Network.NWPathMonitor()
        pathMonitor = monitor
        let semaphore = DispatchSemaphore(value: 0)
        var firstUpdate = true
        monitor.pathUpdateHandler = { [weak self] path in
            self?.publish(path, to: listener)
            if firstUpdate {
                firstUpdate = false
                semaphore.signal()
            }
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
        // Ждём первый ответ, чтобы ядро сразу узнало интерфейс, а не через полсекунды.
        _ = semaphore.wait(timeout: .now() + 2)
    }

    func closeDefaultInterfaceMonitor(_: LibboxInterfaceUpdateListenerProtocol?) throws {
        pathMonitor?.cancel()
        pathMonitor = nil
        lastPathDescription = ""
    }

    private func publish(_ path: Network.NWPath, to listener: LibboxInterfaceUpdateListenerProtocol) {
        let description = describe(path)
        if description == lastPathDescription { return }
        lastPathDescription = description
        // Не `.first`: на двухсимочной сотовой сети первым может идти pdp_ip1 —
        // вторая линия без маршрута. Выбираем по своему порядку (en0 → pdp_ip0 → …).
        let picked = InterfaceList.preferredDefault(names: path.availableInterfaces.map { $0.name })
        guard path.status == .satisfied,
              let interface = path.availableInterfaces.first(where: { $0.name == picked }) else {
            listener.updateDefaultInterface("", interfaceIndex: -1,
                                            isExpensive: false, isConstrained: false)
            return
        }
        listener.updateDefaultInterface(interface.name,
                                        interfaceIndex: Int32(interface.index),
                                        isExpensive: path.isExpensive,
                                        isConstrained: path.isConstrained)
    }

    private func describe(_ path: Network.NWPath) -> String {
        var parts = [path.status == .satisfied ? "satisfied" : "unsatisfied"]
        if let interface = path.availableInterfaces.first {
            parts.append(interface.name + "#" + String(interface.index))
        }
        if path.isExpensive { parts.append("expensive") }
        if path.isConstrained { parts.append("constrained") }
        return parts.joined(separator: " ")
    }

    func getInterfaces() throws -> LibboxNetworkInterfaceIteratorProtocol {
        // В приложении TUN не поднимается, но ядру всё равно нужен выходной интерфейс.
        InterfaceList.make(path: nil)
    }

    func startNeighborMonitor(_: LibboxNeighborUpdateListenerProtocol?) throws {
        throw unsupported(4, "neighbor monitor недоступен на iOS")
    }

    func closeNeighborMonitor(_: LibboxNeighborUpdateListenerProtocol?) throws {}
    func registerMyInterface(_: String?) {}

    func localDNSTransport() -> (any LibboxLocalDNSTransportProtocol)? { nil }
    func underNetworkExtension() -> Bool { false }
    func includeAllNetworks() -> Bool { false }
    func readWIFIState() -> LibboxWIFIState? { nil }
    func clearDNSCache() {}
    func send(_: LibboxNotification?) throws {}
    func cancelNotification(_: String?, typeID _: Int32) throws {}

    // MARK: - Shell / SSH / bridge (только десктоп)

    func usePlatformShell() -> Bool { false }

    func checkPlatformShell() throws {
        throw unsupported(5, "shell на iOS недоступен")
    }

    func openShellSession(_: LibboxPlatformUser?, command _: String?, environ _: (any LibboxStringIteratorProtocol)?,
                          term _: String?, rows _: Int32, cols _: Int32) throws -> any LibboxShellSessionProtocol
    {
        throw unsupported(6, "shell на iOS недоступен")
    }

    func lookupUser(_: String?) throws -> LibboxPlatformUser {
        throw unsupported(7, "пользователи на iOS недоступны")
    }

    func lookupSFTPServer(_ error: NSErrorPointer) -> String {
        error?.pointee = unsupported(8, "sftp на iOS недоступен")
        return ""
    }

    func readSystemSSHHostKey(_ error: NSErrorPointer) -> String {
        error?.pointee = unsupported(9, "ssh на iOS недоступен")
        return ""
    }

    func tailscaleHostname() -> String { "" }

    func usePlatformBridge() -> Bool { false }

    func createBridge(_: LibboxBridgeOptions?) throws -> any LibboxBridgeSessionProtocol {
        throw unsupported(10, "bridge на iOS недоступен")
    }

    func usePlatformAutoRedirect() -> Bool { false }

    func createAutoRedirect(_: Data?, handler _: (any LibboxAutoRedirectHandlerProtocol)?) throws -> any LibboxAutoRedirectSessionProtocol {
        throw unsupported(11, "auto-redirect на iOS недоступен")
    }

    // MARK: - CommandServerHandler

    func serviceStop() throws {
        onLog("core: serviceStop")
    }

    func serviceReload() throws {
        onLog("core: serviceReload")
    }

    func getSystemProxyStatus() throws -> LibboxSystemProxyStatus {
        throw unsupported(12, "системный прокси недоступен")
    }

    func setSystemProxyEnabled(_: Bool) throws {
        throw unsupported(13, "системный прокси недоступен")
    }

    func writeDebugMessage(_ message: String?) {
        if let message {
            onLog("core: \(message)")
        }
    }

    func connectSSHAgent(_: UnsafeMutablePointer<Int32>?) throws {
        throw unsupported(14, "ssh-agent на iOS недоступен")
    }

    func triggerNativeCrash() throws {
        throw unsupported(15, "native crash недоступен на iOS")
    }
}
