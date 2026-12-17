import SwiftUI

/// Журнал в двух видах:
///
/// - «Логи» — только то, что полезно пользователю: как работает сторож, переключения
///   серверов, пинги/замеры с результатом или ошибкой, подъём Turnable;
/// - «Подробные логи» — всё подряд из обоих каналов (ядра и приложение), то же,
///   что раньше давал «Подробный журнал ядра».
///
/// Строки подсвечиваются: сторож — акцентным цветом, пинги — зелёным, ошибки — красным.
/// Экспорт отдаёт тот вид, что сейчас на экране; второй в файл не подмешивается.
struct LogsView: View {
    enum Mode: String, CaseIterable, Identifiable {
        case logs, detailed
        var id: String { rawValue }
        var title: String {
            switch self {
            case .logs: return "Логи"
            case .detailed: return "Подробные логи"
            }
        }
    }

    @EnvironmentObject private var prefs: Prefs
    @ObservedObject private var logs = LogStore.shared
    @State private var mode: Mode
    @State private var exportItem: ExportFile?
    @State private var follow = true
    /// Сколько строк журнала расширения уже перенесли: файл дописывается,
    /// поэтому каждый раз берём только хвост.
    private static var mergedTunnelLines = 0

    init(mode: Mode = .logs) {
        _mode = State(initialValue: mode)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(tail.isEmpty ? "пусто" : attributed(tail))
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                Color.clear.frame(height: 1).id("bottom")
            }
            .background(Color(uiColor: .secondarySystemBackground))
            .onChange(of: logs.text(for: .core)) { _ in
                guard follow else { return }
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: logs.text(for: .app)) { _ in
                guard follow else { return }
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: mode) { _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onAppear {
                mergeTunnelLog()
                logs.flush()
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .navigationTitle("Журнал")
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(prefs.menuStyle == .side)
            .safeAreaInset(edge: .top, spacing: 0) {
                Picker("Вид", selection: $mode) {
                    ForEach(Mode.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color(uiColor: .secondarySystemBackground))
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    DrawerButton()
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button {
                            follow.toggle()
                        } label: {
                            Label(follow ? "Не следить за концом" : "Следить за концом",
                                  systemImage: follow ? "arrow.down.to.line.alt" : "arrow.down.to.line")
                        }
                        Button {
                            export(mode)
                        } label: {
                            Label(mode == .logs ? "Экспорт логов" : "Экспорт подробных логов",
                                  systemImage: "square.and.arrow.up")
                        }
                        Button {
                            UIPasteboard.general.string = tail
                        } label: {
                            Label("Скопировать всё", systemImage: "doc.on.doc")
                        }
                        Button(role: .destructive) {
                            logs.clear(.core)
                            logs.clear(.app)
                            Self.mergedTunnelLines = 0
                        } label: {
                            Label("Очистить", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
        }
        .sheet(item: $exportItem) { item in
            ShareSheet(items: [item.url])
        }
    }

    private var tail: String {
        mode == .logs ? logs.userTail(600) : logs.allTail(600)
    }

    /// Подсветка: ошибки — красным, сторож — акцентным цветом приложения,
    /// пинги и замеры — зелёным. Остальное — обычным цветом.
    private func attributed(_ text: String) -> AttributedString {
        var result = AttributedString()
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let raw = String(line)
            var piece = AttributedString(raw + "\n")
            let low = raw.lowercased()
            let errorMarkers = ["ошибк", "error", "не удалось", "таймаут", "обрыв",
                                "отменено", "не поднялся за", "нет ответа"]
            if errorMarkers.contains(where: { low.contains($0) }) {
                piece.foregroundColor = .red
            } else if raw.contains("сторож:") {
                piece.foregroundColor = Theme.accent
            } else if Self.isPingLine(raw) {
                piece.foregroundColor = Color(red: 0.16, green: 0.74, blue: 0.42)
            }
            result += piece
        }
        return result
    }

    private static func isPingLine(_ raw: String) -> Bool {
        var text = raw
        if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
            text = String(text[text.index(after: close)...]).trimmingCharacters(in: .whitespaces)
        }
        if text.hasPrefix("туннель: ") {
            text.removeFirst("туннель: ".count)
            if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
                text = String(text[text.index(after: close)...]).trimmingCharacters(in: .whitespaces)
            }
        }
        if text.hasPrefix("сторож:") { return false }
        let prefixes = ["пинг:", "итог:", "проверка:", "проверка ", "параллельный пинг",
                        "пул при VPN", "вне пула", "скорость:", "выход:", "замер"]
        return prefixes.contains { text.hasPrefix($0) }
    }

    /// Журнал расширения лежит отдельным файлом в App Group. Дописываем его хвост
    /// в канал «Ядра» с пометкой, чтобы он не терялся: из расширения к нам ничего не приходит.
    private func mergeTunnelLog() {
        let lines = TunnelLog.read().split(separator: "\n").map(String.init)
        if lines.count < Self.mergedTunnelLines { Self.mergedTunnelLines = 0 }
        guard lines.count > Self.mergedTunnelLines else { return }
        for line in lines[Self.mergedTunnelLines...] {
            LogStore.shared.append("туннель: " + line, stamp: false)
        }
        Self.mergedTunnelLines = lines.count
    }

    private func export(_ mode: Mode) {
        // Свежий хвост журнала расширения: без перечитывания экспорт показывает
        // слепок на момент последнего входа на экран.
        mergeTunnelLog()
        logs.flush()
        let text = mode == .logs ? logs.textForUsefulExport() : logs.textForFullExport()
        write(text.isEmpty ? "журнал пуст\n" : text, suffix: mode == .logs ? "logs" : "detailed")
    }

    private func write(_ text: String, suffix: String) {
        let stamp = Self.fileStamp.string(from: Date())
        let name = "warden-log-\(suffix)-" + stamp + ".txt"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        // Экспорт отдаём целиком в разумных пределах: раньше хвост резался на 400 000
        // знаках, и при активном трафике это ~2–3 минуты ядра — «Пинг всех» не влезал.
        // Теперь до 100 млн знаков (~100 МБ): длинные тесты влезают целиком.
        let body = text.count > 100_000_000 ? String(text.suffix(100_000_000)) : text
        do {
            try body.write(to: url, atomically: true, encoding: .utf8)
            exportItem = ExportFile(url: url)
        } catch {
            logs.append("экспорт не удался: " + error.localizedDescription)
        }
    }

    private static let fileStamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return formatter
    }()
}

struct ExportFile: Identifiable {
    let id = UUID()
    let url: URL
}
