import Foundation

enum ProfileKind: String, Codable, CaseIterable {
    case vless
    case vmess
    case trojan
    case shadowsocks
    case tuic
    case masterdns
    /// Цепочка: несколько серверов, где трафик идёт по порядку звеньев.
    case chain
    case xray
    case hysteria2
    case mieru
    case wireguard
    case amneziawg
    case wireturn
    case turnable
    case custom

    var title: String {
        switch self {
        case .vless: return "VLESS"
        case .xray: return "VLESS XHTTP (Xray)"
        case .hysteria2: return "Hysteria2"
        case .mieru: return "Mieru"
        case .wireguard: return "WireGuard"
        case .amneziawg: return "AmneziaWG"
        case .wireturn: return "WireTurn"
        case .turnable: return "Turnable"
        case .vmess: return "VMess"
        case .trojan: return "Trojan"
        case .shadowsocks: return "Shadowsocks"
        case .tuic: return "TUIC"
        case .masterdns: return "MasterDNS"
        case .chain: return "Цепочка"
        case .custom: return "JSON подписки"
        }
    }
}

extension ProfileKind {
    /// Что реально приходит из подписки. Цепочку пользователь собирает сам,
    /// а `turnable` — формат без ключей WireGuard: подключиться по нему нельзя,
    /// рабочий вариант панель отдаёт как `wireturn`.
    static let importable: [ProfileKind] = ProfileKind.allCases.filter {
        $0 != .chain && $0 != .turnable
    }

    /// Что показываем в фильтре протоколов. `custom` — внутренняя обёртка для серверов
    /// из JSON и для редких протоколов: не отдельный протокол, поэтому пункта нет.
    static let filterable: [ProfileKind] = importable.filter { $0 != .custom }
}

/// Профиль: то, из чего генерируется конфиг sing-box.
/// `payload` — исходная share-ссылка либо JSON подписки (для wireturn).
struct Profile: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var kind: ProfileKind
    var payload: String
    /// Почему профиль может не заработать в текущей сборке (например, нет движка Turnable).
    var note: String?
    /// Протокол для бейджа: имя сервера не трогаем, протокол показываем отдельно.
    var badge: String? = nil
    /// Папка в списке — подписка, из которой пришёл сервер (nil = добавлен вручную).
    /// Оставлено для чтения данных старых сборок: новое хранение — `folderID`.
    var group: String? = nil
    /// Папка по идентификатору: имена папок могут совпадать, поэтому группируем по id.
    var folderID: UUID? = nil
    /// Избранное: держим наверху списка.
    var favorite = false
    /// Заметка пользователя к серверу (не путать с `note` — предупреждением о сборке).
    var userNote: String? = nil
    /// Сервер пришёл из подписки. При обновлении такие удаляются, если панель их убрала;
    /// добавленные руками и цепочки/WARP остаются. Опциональное — иначе старые сохранения
    /// без этого поля не прочитались бы.
    var fromSubscription: Bool? = nil
}
