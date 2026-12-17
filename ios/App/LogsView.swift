import SwiftUI

/// Журнал с двумя каналами:
///
/// - «Ядра» — что пишут sing-box и Turnable (соединения, рукопожатия, ошибки транспорта);
/// - «Debug» — что делает само приложение: импорт подписки, маршрут, замеры, диагностика.
///
/// Экспорт отдаёт текущий канал в системный лист «Поделиться» — оттуда он уезжает в Файлы
/// или мессенджер. Экспорт обоих сразу — пунктом «Экспорт обоих».
struct LogsView: View {
    @EnvironmentObject private var prefs: Prefs
    @ObservedObject private var logs = LogStore.shared
    @State private var channel: LogStore.Channel
    @State private var exportItem: ExportFile?
    @State private var follow = true
    /// Сколько строк журнала расширения уже перенесли: файл дописывается,
    /// поэтому каждый раз берём только хвост.
    private static var mergedTunnelLines = 0

    init(channel: LogStore.Channel = .core) {
        _channel = State(initialValue: channel)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Показываем хвост: один `Text` на весь журнал подвисал, и новые строки
                // не появлялись, пока список не очистишь.
                Text(tail.isEmpty ? "пусто" : tail)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                Color.clear.frame(height: 1).id("bottom")
            }
            .background(Color(uiColor: .secondarySystemBackground))
            .onChange(of: logs.text(for: channel)) { _ in
                guard follow else { return }
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: channel) { _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onAppear {
                mergeTunnelLog()
                logs.flush()
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .navigationTitle(channel == .core ? "Журнал" : "Журнал Debug")
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(prefs.menuStyle == .side)
            .safeAreaInset(edge: .top, spacing: 0) {
                Picker("Канал", selection: $channel) {
                    ForEach(LogStore.Channel.allCases) { item in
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
                            export(channel)
                        } label: {
                            Label("Экспорт в txt", systemImage: "square.and.arrow.up")
                        }
                        Button {
                            exportBoth()
                        } label: {
                            Label("Экспорт обоих", systemImage: "square.stack.3d.up")
                        }
                        Button {
                            UIPasteboard.general.string = logs.tail(2000, channel: channel)
                        } label: {
                            Label("Скопировать всё", systemImage: "doc.on.doc")
                        }
                        Button(role: .destructive) {
                            logs.clear(channel)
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

    private var tail: String { logs.tail(600, channel: channel) }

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

    private func export(_ channel: LogStore.Channel) {
        // На диске история длиннее, чем в памяти: экспортируем файл, а если его нет — сессию.
        mergeTunnelLog()
        logs.flush()
        let stored = LogStore.fileText(channel)
        let memory = logs.text(for: channel)
        let text: String
        if stored.isEmpty {
            text = memory
        } else if memory.isEmpty {
            text = stored
        } else {
            text = stored + "\n— текущая сессия —\n" + memory
        }
        write(text.isEmpty ? "журнал пуст\n" : text,
              suffix: channel == .core ? "core" : "debug")
    }

    private func exportBoth() {
        // Свежий хвост журнала расширения: без перечитывания экспорт показывает
        // слепок на момент последнего входа на экран.
        mergeTunnelLog()
        logs.flush()
        let cores = logs.text(for: .core)
        let app = logs.text(for: .app)
        let merged = "=== ЯДРА ===\n" + (cores.isEmpty ? "пусто\n" : cores)
            + "\n\n=== DEBUG ===\n" + (app.isEmpty ? "пусто\n" : app)
        write(merged, suffix: "all")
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
