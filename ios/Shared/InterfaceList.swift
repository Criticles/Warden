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
            guard !isLoopback, isUp, !seen.contains(name) else { continue }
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
