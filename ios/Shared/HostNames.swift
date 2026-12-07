import Foundation

/// Обратное имя для IP-адреса.
///
/// Ядро для многих соединений знает только адрес: домен в SNI не приходит, а
/// `host` пустой. Человеку `142.250.74.14` ничего не говорит, поэтому спрашиваем
/// PTR-запись (`gethostbyaddr`) и подписываем адрес доменом.
///
/// Результат кэшируется, в том числе отрицательный: повторно один и тот же адрес
/// не запрашивается, иначе при обновлении списка раз в две секунды мы бы забили
/// резолвер.
final class HostNames {
    static let shared = HostNames()

    private var cache: [String: String?] = [:]
    private let lock = NSLock()

    /// Уже известное имя. `nil` — либо не смотрели, либо имени нет.
    func cached(_ ip: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return cache[ip] ?? nil
    }

    /// Смотрели ли адрес (чтобы не спрашивать повторно).
    func known(_ ip: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return cache.keys.contains(ip)
    }

    func resolve(_ ip: String) async -> String? {
        if known(ip) { return cached(ip) }
        let name = await Task.detached(priority: .utility) { Self.lookup(ip) }.value
        lock.lock()
        cache[ip] = name
        lock.unlock()
        return name
    }

    private static func lookup(_ ip: String) -> String? {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST
        hints.ai_family = AF_UNSPEC
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(ip, nil, &hints, &list) == 0, let first = list else { return nil }
        defer { freeaddrinfo(list) }

        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let status = getnameinfo(first.pointee.ai_addr,
                                 first.pointee.ai_addrlen,
                                 &host, socklen_t(host.count),
                                 nil, 0,
                                 NI_NAMEREQD)
        guard status == 0 else { return nil }
        let name = String(cString: host)
        // Провайдеры иногда отдают сам адрес вместо имени — такой «домен» бесполезен.
        return name.isEmpty || name == ip ? nil : name
    }
}
