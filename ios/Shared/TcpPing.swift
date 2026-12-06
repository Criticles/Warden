import Foundation
import Network

/// Замер задержки простым TCP-подключением к серверу.
///
/// Никакого ядра, туннеля и пробных входов: открываем сокет к `host:port` сервера
/// и меряем время до готовности. Соединение принудительно идёт через физический
/// интерфейс (Wi-Fi или сотовая сеть), поэтому VPN может оставаться поднятым.
///
/// Ограничение честное: для серверов, которые слушают только UDP (Hysteria2,
/// WireGuard/AmneziaWG, часть Mieru), TCP-хендшейка нет — там будет «нет ответа».
enum TcpPing {
    /// Тип интерфейса, через который сейчас есть связь: Wi-Fi или сотовая сеть.
    static func currentInterfaceType() -> NWInterface.InterfaceType? {
        let monitor = NWPathMonitor()
        let queue = DispatchQueue(label: "warden.tcpPing.path")
        let semaphore = DispatchSemaphore(value: 0)
        var result: NWInterface.InterfaceType?
        monitor.pathUpdateHandler = { path in
            if path.status == .satisfied {
                if path.usesInterfaceType(.wifi) { result = .wifi }
                else if path.usesInterfaceType(.cellular) { result = .cellular }
                else if path.usesInterfaceType(.wiredEthernet) { result = .wiredEthernet }
            }
            semaphore.signal()
        }
        monitor.start(queue: queue)
        _ = semaphore.wait(timeout: .now() + 0.4)
        monitor.cancel()
        return result
    }

    /// Время до установки TCP-соединения, мс. `nil` — не подключились.
    static func measure(host: String, port: Int, timeout: TimeInterval = 6) async -> Int? {
        guard !host.isEmpty, port > 0, port <= 65_535,
              let nwPort = NWEndpoint.Port(rawValue: UInt16(port))
        else { return nil }

        let parameters = NWParameters.tcp
        parameters.prohibitExpensivePaths = false
        if let type = currentInterfaceType() {
            // Привязка к физическому типу: utun относится к «other», поэтому
            // соединение уходит мимо туннеля, даже когда VPN поднят.
            parameters.requiredInterfaceType = type
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)

        return await withCheckedContinuation { continuation in
            // Ровно один вызов из любой ветки: иначе continuation сработает дважды.
            let finished = AtomicFlag()
            let started = Date()
            let queue = DispatchQueue(label: "warden.tcpPing.conn")

            func finish(_ value: Int?) {
                guard finished.setIfUnset() else { return }
                connection.cancel()
                continuation.resume(returning: value)
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(max(1, Int(Date().timeIntervalSince(started) * 1000)))
                case .failed, .cancelled:
                    finish(nil)
                default:
                    break
                }
            }
            queue.asyncAfter(deadline: .now() + timeout) { finish(nil) }
            connection.start(queue: queue)
        }
    }
}

/// Простейший однократный флаг: замер может завершиться и по таймауту, и по ошибке.
final class AtomicFlag {
    private let lock = NSLock()
    private var value = false

    func setIfUnset() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if value { return false }
        value = true
        return true
    }
}
