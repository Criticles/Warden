import Foundation

/// Порядок списка соединений.
///
/// По умолчанию — по объёму: в живом списке интересно, что тянет больше всего.
/// Остальные варианты нужны, когда ищешь конкретное: свежие сверху, по адресу
/// или сгруппированные по выходу (direct / proxy / конкретный сервер).
enum ConnectionsSort: String, CaseIterable, Identifiable {
    case traffic, newest, oldest, host, exit

    var id: String { rawValue }

    var title: String {
        switch self {
        case .traffic: return "По объёму"
        case .newest: return "Сначала новые"
        case .oldest: return "Сначала старые"
        case .host: return "По адресу"
        case .exit: return "По выходу"
        }
    }

    var icon: String {
        switch self {
        case .traffic: return "arrow.up.arrow.down"
        case .newest: return "clock.arrow.circlepath"
        case .oldest: return "clock"
        case .host: return "textformat.abc"
        case .exit: return "arrow.triangle.branch"
        }
    }
}
