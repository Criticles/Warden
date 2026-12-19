import Foundation
import Network
import Libbox

/// Список сетевых интерфейсов для ядра (`PlatformInterface.getInterfaces`).
///
/// Раньше метод бросал ошибку, и sing-box не мог определить выходной интерфейс —
/// в журнале ядер появлялось `network: missing default interface`, а при переключении
/// Wi-Fi ↔ LTE ядро не пересобирало маршрут само.
///
/// Формат повторяет sing-box-for-apple: имя, индекс, тип. Флаги и адреса sing-box
/// на Apple не использует, поэтому оставлены пустыми.
enum InterfaceList {
    static func make(path: NWPath?) -> LibboxNetworkInterfaceIteratorProtocol {
        if let path, path.status == .satisfied, !path.availableInterfaces.isEmpty {
            var items: [LibboxNetworkInterface] = []
            for it in path.availableInterfaces {
                let interface = LibboxNetworkInterface()
                interface.name = it.name
                interface.index = Int32(it.index)
                switch it.type {
                case .wifi:
                    interface.type = LibboxInterfaceTypeWIFI
                case .cellular:
                    interface.type = LibboxInterfaceTypeCellular
                case .wiredEthernet:
                    interface.type = LibboxInterfaceTypeEthernet
                default:
                    interface.type = LibboxInterfaceTypeOther
                }
                items.append(interface)
            }
            return Iterator(items)
        }
        return Iterator(systemInterfaces())
    }

    /// Какой из доступных интерфейсов реально несёт выход в сеть.
    ///
    /// На двухсимочном iPhone `availableInterfaces` может первым отдать `pdp_ip1` —
    /// вторую линию без маршрута. Расширение брало `.first`, привязывало к ней
    /// исходящие сокеты, и VPN «поднимался», но трафика не было. Порядок задаём сами:
    /// Wi-Fi (en0) → основная сотовая (pdp_ip0) → остальные сотовые по номеру → en*.
    static func preferredDefault(names: [String]) -> String? {
        if let wifi = names.first(where: { $0 == "en0" }) { return wifi }
        let cellular = names.filter { $0.hasPrefix("pdp_ip") }
            .sorted { number($0, prefix: "pdp_ip") < number($1, prefix: "pdp_ip") }
        if let first = cellular.first { return first }
        let wired = names.filter { $0.hasPrefix("en") }.sorted()
        if let first = wired.first { return first }
        return names.first
    }

    private static func number(_ name: String, prefix: String) -> Int {
        Int(name.dropFirst(prefix.count)) ?? Int.max
    }

    /// Имя физического интерфейса (Wi-Fi или сотовая сеть), мимо туннеля.
    ///
    /// По нему ядро привязывает исходящие сокеты (`bind_interface` → `IP_BOUND_IF`),
    /// поэтому замер серверов идёт напрямую даже при поднятом VPN. Без привязки
    /// пакеты ушли бы в `utun` и вернулись в тот же туннель.
    static func physicalName() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }

        var names: Set<String> = []
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = pointer {
            defer { pointer = entry.pointee.ifa_next }
            guard let cName = entry.pointee.ifa_name,
                  let address = entry.pointee.ifa_addr else { continue }
            guard address.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(bitPattern: entry.pointee.ifa_flags)
            guard (flags & Int32(IFF_UP)) != 0, (flags & Int32(IFF_LOOPBACK)) == 0 else { continue }
            let name = String(cString: cName)
            // utun/ipsec — это туннели, awdl/llw — служебные каналы AirDrop.
            guard !name.hasPrefix("utun"), !name.hasPrefix("ipsec"),
                  !name.hasPrefix("awdl"), !name.hasPrefix("llw"), !name.hasPrefix("anpi") else { continue }
            names.insert(name)
        }
        // Wi-Fi → en0, иначе сотовая: pdp_ip0 — основная линия данных, pdp_ip1 —
        // вторая SIM (часто без маршрута). Раньше брали первый из Set, и выбор был
        // броском монетки; порядок задаём явно, в preferredDefault.
        return preferredDefault(names: Array(names))
    }

    /// Резервный путь: если NWPath ещё не готов (только что подняли туннель),
    /// перебираем интерфейсы через getifaddrs.
    private static func systemInterfaces() -> [LibboxNetworkInterface] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        var seen: Set<String> = []
        var items: [LibboxNetworkInterface] = []
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = pointer {
            defer { pointer = entry.pointee.ifa_next }
            guard let cName = entry.pointee.ifa_name else { continue }
            let name = String(cString: cName)
            let flags = Int32(bitPattern: entry.pointee.ifa_flags)
            let isLoopback = (flags & Int32(IFF_LOOPBACK)) != 0
            let isUp = (flags & Int32(IFF_UP)) != 0
            // Туннельные и служебные интерфейсы в список не отдаём: sing-box выбирал
            // utun как интерфейс по умолчанию и падал с «missing default interface».
            let isTunnel = name.hasPrefix("utun") || name.hasPrefix("ipsec")
                || name.hasPrefix("awdl") || name.hasPrefix("llw") || name.hasPrefix("anpi")
            guard !isLoopback, isUp, !isTunnel, !seen.contains(name) else { continue }
            seen.insert(name)

            let interface = LibboxNetworkInterface()
            interface.name = name
            interface.index = Int32(if_nametoindex(cName))
            if name.hasPrefix("pdp_ip") {
                interface.type = LibboxInterfaceTypeCellular
            } else if name.hasPrefix("en") {
                interface.type = LibboxInterfaceTypeWIFI
            } else {
                interface.type = LibboxInterfaceTypeOther
            }
            items.append(interface)
        }
        return items
    }

    final class Iterator: NSObject, LibboxNetworkInterfaceIteratorProtocol {
        private var items: IndexingIterator<[LibboxNetworkInterface]>
        private var nextValue: LibboxNetworkInterface?

        init(_ values: [LibboxNetworkInterface]) {
            items = values.makeIterator()
        }

        func hasNext() -> Bool {
            nextValue = items.next()
            return nextValue != nil
        }

        func next() -> LibboxNetworkInterface? {
            nextValue
        }
    }
}
