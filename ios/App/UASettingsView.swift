import SwiftUI

/// «User-Agent подписки»: основной и дополнительные агенты. В настройках осталась
/// только строка-переход — поля и списки живут здесь.
struct UASettingsView: View {
    @EnvironmentObject private var prefs: Prefs
    /// Поле для добавления дополнительного User-Agent.
    @State private var newUA = ""

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("User-Agent подписки").font(.caption).foregroundColor(.secondary)
                    TextField("Throne/1.3.2", text: $prefs.subscriptionUA)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .font(.system(.footnote, design: .monospaced))
                }
            } header: {
                Text("Основной")
            } footer: {
                Text("Подставляется во все запросы подписок. Пустое поле — значение по умолчанию.")
            }

            Section {
                if prefs.extraUAs.isEmpty {
                    Text("дополнительных нет")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                ForEach(prefs.extraUAs, id: \.self) { agent in
                    HStack {
                        Text(agent).font(.system(.footnote, design: .monospaced))
                        Spacer()
                        Button {
                            prefs.extraUAs.removeAll { $0 == agent }
                        } label: {
                            Image(systemName: "minus.circle.fill").foregroundColor(.red)
                        }
                        .buttonStyle(.plain)
                    }
                }
                HStack {
                    TextField("Добавить User-Agent", text: $newUA)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .font(.system(.footnote, design: .monospaced))
                    Button("Добавить") {
                        add()
                    }
                    .disabled(newUA.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } header: {
                Text("Дополнительные")
            } footer: {
                Text("Каждый дополнительный UA — ещё один запрос подписки. Нужен, если панель отдаёт разным клиентам разные серверы.")
            }

            Section {
                HStack {
                    Text("WireTurn / Turnable")
                    Spacer()
                    Text("WireTurn/9.15.4 · встроенный").font(.caption).foregroundColor(.secondary)
                }
                HStack {
                    Text("Остальные протоколы")
                    Spacer()
                    Text("основной UA").font(.caption).foregroundColor(.secondary)
                }
            } header: {
                Text("Где применяется")
            } footer: {
                Text("Для WireTurn панели отдают серверы клиенту WireTurn — этот UA встроен и не меняется. Если панель его не знает, приложение повторяет запрос клиентом YPtun/3.7.0. Остальные запросы идут с основным UA и дополнительными по списку.")
            }
        }
        .navigationTitle("User-Agent")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) { DrawerButton() }
        }
    }

    private func add() {
        let value = newUA.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !prefs.extraUAs.contains(value) else { return }
        prefs.extraUAs.append(value)
        newUA = ""
    }
}
