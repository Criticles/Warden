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

    /// Вид строки для подсветки. Ошибки — красным, сеть — синим, сторож — акцентным
    /// цветом приложения, пинги — зелёным, маршрутизация — розовым, подписки —
    /// оранжевым, подключение/отключение — фиолетовым.
    private enum LineKind {
        case error, network, watchdog, ping, routing, subscription, connection, plain
    }

    private static func plainText(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
            text = String(text[text.index(after: close)...]).trimmingCharacters(in: .whitespaces)
        }
        if text.hasPrefix("туннель: ") {
            text.removeFirst("туннель: ".count)
            if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
                text = String(text[text.index(after: close)...]).trimmingCharacters(in: .whitespaces)
            }
        }
        return text
    }

    private static func kind(_ raw: String) -> LineKind {
        let text = plainText(raw)
        let low = text.lowercased()
        let errorMarkers = ["ошибк", "error", "не удалось", "таймаут", "обрыв",
                            "отменено", "не поднялся за", "нет ответа"]
        if errorMarkers.contains(where: { low.contains($0) }) { return .error }
        if low.contains("сеть изменилась") || text.hasPrefix("сеть") { return .network }
        if text.contains("сторож:") { return .watchdog }
        if isPingLine(raw) { return .ping }
        if text.hasPrefix("маршрут") || text.hasPrefix("правило") || text.hasPrefix("правила")
            || text.hasPrefix("правил:") { return .routing }
        if text.hasPrefix("импорт") || text.hasPrefix("подписк") { return .subscription }
        if low.hasPrefix("starttunnel") || low.hasPrefix("stoptunnel")
            || low.hasPrefix("подключени") || low.hasPrefix("отключени") { return .connection }
        return .plain
    }

    /// Подсветка строк по видам.
    private func attributed(_ text: String) -> AttributedString {
        var result = AttributedString()
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let raw = String(line)
            var piece = AttributedString(raw + "\n")
            switch Self.kind(raw) {
            case .error: piece.foregroundColor = .red
            case .network: piece.foregroundColor = Color(red: 0.204, green: 0.478, blue: 0.957)
            case .watchdog: piece.foregroundColor = Theme.accent
            case .ping: piece.foregroundColor = Color(red: 0.16, green: 0.74, blue: 0.42)
            case .routing: piece.foregroundColor = Color(red: 0.86, green: 0.36, blue: 0.66)
            case .subscription: piece.foregroundColor = Color(red: 0.957, green: 0.58, blue: 0.161)
            case .connection: piece.foregroundColor = Color(red: 0.545, green: 0.349, blue: 0.918)
            case .plain: break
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
