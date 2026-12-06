import SwiftUI

/// Что добавить в маршрутизацию из «Соединений»: атрибут и значение уже подставлены.
struct RouteInsertPrefill: Identifiable, Equatable {
    var id = UUID()
    var title = ""
    var attr = "domain"
    var value = ""
}

/// Переключение вкладок и переход из «Соединений» в маршрутизацию.
@MainActor
final class AppRouter: ObservableObject {
    /// 0 — Серверы, 1 — Маршрут, 2 — Статистика, 3 — Настройки.
    @Published var tab = 0

    /// Просьба открыть боковую шторку: кнопка в тулбаре любого экрана ставит true,
    /// шторка это видит и выезжает. Свайп от кромки работает не всегда — кнопка надёжнее.
    @Published var drawerOpen = false

    /// Экраны, которые в боковом меню открываются целиком, а не вкладкой.
    enum SidePage: String, Identifiable {
        case groups, about

        var id: String { rawValue }
    }

    @Published var sidePage: SidePage?
}

/// Добавление значения в выбранную папку выбранного профиля маршрутизации.
///
/// Порядок как у настольного клиента: профиль → папка с атрибутами → значение.
/// Если папок в профиле ещё нет, её можно создать прямо здесь.
