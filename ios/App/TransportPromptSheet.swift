import SwiftUI

/// Панель-предупреждение перед серией пинга: в списке есть WireTurn/Turnable —
/// они поднимают VK-авторизацию и SRTP, и серия растягивается.
struct TransportPromptSheet: View {
    enum Mode {
        /// Спросить, проверять ли транспорт.
        case ask
        /// Предложить перенести транспорт в отдельную папку.
        case move
    }

    let mode: Mode
    let count: Int
    /// Только для `.ask`: тумблер «Запомнить выбор».
    @Binding var remember: Bool
    let onConfirm: () -> Void
    let onDecline: () -> Void

    private var title: String {
        switch mode {
        case .ask: return "Проверять транспортные серверы?"
        case .move: return "Переместить транспорт в отдельную папку?"
        }
    }

    private var message: String {
        let profiles = String(count) + " " + Self.profilesWord(count)
        switch mode {
        case .ask:
            return "В серии " + profiles + " WireTurn/Turnable. Каждый поднимает VK-авторизацию и SRTP, "
                + "поэтому к серии пинга добавится примерно " + Self.minutes(count) + "."
        case .move:
            return "Создам папку «Транспорт» и перенесу туда " + profiles
                + ", чтобы они не попадали в серию пинга и не мешали в общем списке."
        }
    }

    private var confirmTitle: String {
        switch mode {
        case .ask: return "Проверять"
        case .move: return "Переместить"
        }
    }

    private var declineTitle: String {
        switch mode {
        case .ask: return "Пропустить транспорт"
        case .move: return "Оставить как есть"
        }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            // Затемнение мягкое: экран должен оставаться узнаваемым, а не превращаться
            // в чёрное пятно на весь телефон.
            Color.black.opacity(0.22)
                .ignoresSafeArea()
                .onTapGesture { onDecline() }

            VStack(spacing: 0) {
                Capsule()
                    .fill(Color(uiColor: .tertiaryLabel))
                    .frame(width: 36, height: 5)
                    .padding(.top, 8)
                    .padding(.bottom, 4)
                Text(title)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .padding(.top, 6)
                    .padding(.horizontal, 8)
                Text(message)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 6)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 12)

                if mode == .ask {
                    HStack {
                        Text("Запомнить выбор").font(.subheadline)
                        Spacer()
                        Toggle("", isOn: $remember).labelsHidden()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(Color(uiColor: .tertiarySystemFill))
                    )
                    .padding(.horizontal, 4)
                    .padding(.bottom, 10)
                }

                Button(action: onConfirm) {
                    Text(confirmTitle)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Theme.accent)
                        )
                }
                .buttonStyle(.plain)

                Button(action: onDecline) {
                    Text(declineTitle)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color(uiColor: .tertiarySystemFill))
                        )
                }
                .buttonStyle(.plain)
                .padding(.top, 7)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 20)
            .background(
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            )
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
    }

    private static func profilesWord(_ count: Int) -> String {
        let mod10 = count % 10
        let mod100 = count % 100
        if mod10 == 1 && mod100 != 11 { return "профиль" }
        if (2...4).contains(mod10) && !(12...14).contains(mod100) { return "профиля" }
        return "профилей"
    }

    /// Оценка по логу: 10–20 секунд на профиль.
    private static func minutes(_ count: Int) -> String {
        let low = count * 10 / 60
        let high = count * 20 / 60
        if high < 1 { return "полминуты" }
        if low == high { return "около " + String(high) + " мин" }
        return String(max(1, low)) + "–" + String(high) + " мин"
    }
}
