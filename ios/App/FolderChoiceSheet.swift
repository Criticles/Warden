import SwiftUI

/// Выбор папки прямо в текущей шторке: затемнение + панель снизу.
/// Системный `confirmationDialog` внутри `.sheet` ведёт себя непредсказуемо —
/// всплывает у навбара и закрывает родителя, поэтому рисуем панель сами.
struct FolderChoiceSheet: View {
    struct Option: Identifiable {
        let id: UUID
        let title: String
        let detail: String?
        let isDefault: Bool
    }

    let title: String
    /// Не используются: пункт «По умолчанию» убран — имя задаётся полем над кнопкой.
    let defaultTitle: String
    let defaultDetail: String?
    let options: [Option]
    /// Показывать красный пункт «Отменить выбор», если папка уже выбрана.
    let clearTitle: String?
    let onDefault: () -> Void
    let onPick: (Option) -> Void
    let onNew: () -> Void
    let onClear: () -> Void
    let onCancel: () -> Void

    init(title: String,
         defaultTitle: String,
         defaultDetail: String?,
         options: [Option],
         clearTitle: String? = nil,
         onDefault: @escaping () -> Void,
         onPick: @escaping (Option) -> Void,
         onNew: @escaping () -> Void,
         onClear: @escaping () -> Void = {},
         onCancel: @escaping () -> Void) {
        self.title = title
        self.defaultTitle = defaultTitle
        self.defaultDetail = defaultDetail
        self.options = options
        self.clearTitle = clearTitle
        self.onDefault = onDefault
        self.onPick = onPick
        self.onNew = onNew
        self.onClear = onClear
        self.onCancel = onCancel
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture { onCancel() }

            VStack(spacing: 8) {
                Text(title)
                    .font(.headline)
                    .padding(.top, 14)

                ScrollView {
                    VStack(spacing: 7) {
                        if let clearTitle {
                            Button {
                                onClear()
                            } label: {
                                Text(clearTitle)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(.red)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 13)
                                    .background(Color.red.opacity(0.14))
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        ForEach(options) { option in
                            pill(option.title, detail: option.detail, accent: false) { onPick(option) }
                        }
                    }
                    .padding(.horizontal, 14)
                }
                .frame(maxHeight: 240)

                Button {
                    onNew()
                } label: {
                    Text("＋ Новая папка")
                        .font(.subheadline)
                        .foregroundColor(Theme.accent)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(Color(uiColor: .tertiarySystemFill))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 14)

                Button {
                    onCancel()
                } label: {
                    Text("Отмена")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(Color(uiColor: .tertiarySystemFill))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 14)
                .padding(.bottom, 4)
            }
            .background(
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            )
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
        .transition(.opacity)
    }

    private func pill(_ text: String, detail: String?, accent: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(text)
                    .font(.subheadline)
                    .foregroundColor(accent ? Theme.accent : .primary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if let detail {
                    Text(detail)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            .frame(maxWidth: .infinity)
            .background(accent ? Theme.accent.opacity(0.14) : Color(uiColor: .tertiarySystemFill))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}
