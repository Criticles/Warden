import SwiftUI

/// Единый вид приложения: акцент, карточки, бейджи протоколов, кнопка подключения.
enum Theme {
    struct Accent: Identifiable, Hashable {
        let id: String
        let title: String
        let color: Color
    }

    /// Палитра акцентов. Первый — по умолчанию: зелёный из «майнкрафта», как просил.
    /// Дальше пять готовых цветов; свой цвет выбирается системным пикером в настройках.
    static let accents: [Accent] = [
        // Выбранный цвет: #0E9B94. Бирюзу #0E8794 из палитры убрал — она почти
        // такой же тон и рядом с дефолтом выглядела дублем.
        Accent(id: "primary", title: "Основной", color: Color(red: 0.055, green: 0.608, blue: 0.580)),
        Accent(id: "blue", title: "Синий", color: Color(red: 0.204, green: 0.478, blue: 0.957)),
        Accent(id: "purple", title: "Фиолетовый", color: Color(red: 0.545, green: 0.349, blue: 0.918)),
        Accent(id: "orange", title: "Оранжевый", color: Color(red: 0.957, green: 0.580, blue: 0.161)),
        Accent(id: "coral", title: "Коралл", color: Color(red: 0.941, green: 0.337, blue: 0.361)),
        Accent(id: "emerald", title: "Изумруд", color: Color(red: 0.153, green: 0.753, blue: 0.420)),
    ]

    /// Сколько готовых цветов показывать в настройках, не считая своего.
    static var defaultAccent: Accent { accents[0] }

    /// Текущий акцент. Меняется из настроек; чтобы весь интерфейс перерисовался,
    /// корень приложения получает новый `.id` при смене цвета (см. RootView).
    static var accentColor: Color = accents[0].color

    /// Фирменный коралл Throne — тот же, что в настольной и Android-версии.
    static var accent: Color { accentColor }

    static func accent(named id: String) -> Color {
        accents.first { $0.id == id }?.color ?? accents[0].color
    }

    /// Цвет из «#RRGGBB». Нужен, чтобы свой акцент переживал перезапуск:
    /// в настройках храним строку, а не объект цвета.
    static func color(hex: String) -> Color {
        var text = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, let value = UInt32(text, radix: 16) else {
            return accents[0].color
        }
        return Color(red: Double((value >> 16) & 0xFF) / 255,
                     green: Double((value >> 8) & 0xFF) / 255,
                     blue: Double(value & 0xFF) / 255)
    }

    static func hex(from color: Color) -> String {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha) else {
            return "#F0575C"
        }
        return String(format: "#%02X%02X%02X",
                      Int(round(red * 255)), Int(round(green * 255)), Int(round(blue * 255)))
    }

    /// Ширина правой колонки в списках маршрутизации. Одна на весь экран,
    /// поэтому тумблеры, плашки и «Выбрать» стоят на одной вертикальной оси.
    static let tailWidth: CGFloat = 190

    /// Задержка как светофор: зелёный — играть и смотреть, оранжевый — терпимо, красный — нет.
    static func pingColor(_ millis: Int?) -> Color {
        guard let millis else { return Color(uiColor: .tertiaryLabel) }
        switch millis {
        case ..<250: return .green
        case ..<500: return .orange
        default: return .red
        }
    }

    static func pingText(_ millis: Int?) -> String {
        guard let millis else { return "—" }
        return "\(millis) мс"
    }
}

/// Бейдж протокола: «VLESS · Reality», «Xray · XHTTP», «WireGuard».
struct ProtocolBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundColor(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(uiColor: .tertiarySystemFill))
            )
    }
}

/// Главная кнопка экрана «Серверы»: одно нажатие — туннель поднят или погашен.
struct PowerButton: View {
    let on: Bool
    let busy: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(on ? Theme.accent : Color(uiColor: .tertiarySystemFill))
                    .frame(width: 60, height: 60)
                if busy {
                    ProgressView().progressViewStyle(.circular).tint(.white)
                } else {
                    Image(systemName: "power")
                        .font(.system(size: 23, weight: .semibold))
                        .foregroundColor(on ? .white : .secondary)
                }
            }
            .overlay(
                Circle()
                    .stroke(Theme.accent.opacity(on ? 0.22 : 0), lineWidth: 7)
                    .frame(width: 60, height: 60)
            )
            .animation(.easeInOut(duration: 0.2), value: on)
        }
        .buttonStyle(.plain)
    }
}

/// «Папка» сверху списка: подписка целиком или все серверы.
struct FolderChip: View {
    let title: String
    let count: Int
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.subheadline.weight(selected ? .semibold : .regular))
                Text("\(count)")
                    .font(.caption2)
                    .foregroundColor(selected ? Color.white.opacity(0.85) : .secondary)
            }
            .foregroundColor(selected ? .white : .primary)
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .background(
                Capsule().fill(selected ? Theme.accent : Color(uiColor: .tertiarySystemFill))
            )
        }
        .buttonStyle(.plain)
    }
}

/// Плашка-кнопка: используется для «Пинг», «Скорость» и подсказок в карточках.
struct PlaqueButton: View {
    let title: String
    let icon: String
    var filled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.caption2.weight(.semibold))
                Text(title)
                    .font(.caption2.weight(.medium))
            }
            .foregroundColor(filled ? .white : Theme.accent)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(filled ? Theme.accent : Theme.accent.opacity(0.12))
            )
        }
        .buttonStyle(.borderless)
    }
}

/// Маленькая кнопка в заголовке секции: только иконка, чтобы не отнимать место у названия.
struct HeaderButton: View {
    let icon: String
    var tint: Color = .secondary
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
                .foregroundColor(tint)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Color(uiColor: .tertiarySystemFill)))
        }
        .buttonStyle(.borderless)
    }
}
