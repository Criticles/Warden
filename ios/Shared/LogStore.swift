import Foundation

/// Два журнала вместо одного:
///
/// - `core` — то, что пишут ядра: sing-box (`core: …`) и Turnable (`turnable: …`);
/// - `app`  — то, что делает приложение: импорт подписки, маршрут, замеры, ошибки.
///
/// Раньше всё лежало в одном потоке, и старт ядра с сотнями строк вытеснял сообщения
/// приложения — по журналу нельзя было понять, что делал сам клиент.
///
/// Строки копятся в буфере и выкладываются пачкой: ядро на старте пишет сотни строк в секунду,
/// а обновление `@Published` на каждую из них подвешивало экран журнала.
@MainActor
final class LogStore: ObservableObject {
    static let shared = LogStore()

    enum Channel: String, CaseIterable, Identifiable {
        case core, app

        var id: String { rawValue }

        var title: String {
            switch self {
            case .core: return "Ядра"
            case .app: return "Debug"
            }
        }
    }

    @Published private(set) var coreText = ""
    @Published private(set) var appText = ""

    /// Ограничение на каждый журнал, чтобы длинный лог не съел память приложения.
    private let limit = 400_000
    /// Буферы непринятых строк и признак уже запланированной выкладки.
    private var pendingCore = ""
    private var pendingApp = ""
    private var flushScheduled = false

    /// Канал определяется по префиксу: ядра всегда пишут «core: …» или «turnable: …».
    private static func channel(for line: String) -> Channel {
        if line.hasPrefix("core: ") || line.hasPrefix("turnable: ") || line.hasPrefix("xray: ") {
            return .core
        }
        return .app
    }

    func append(_ line: String, stamp: Bool = true) {
        // Флаги стран — пары regional indicator: в моноширинном шрифте они рисуются
        // квадратами, и журнал превращается в кашу. Название страны в строке и так есть.
        let clean = Self.withoutFlags(line)
        let entry = stamp ? "[\(Self.formatter.string(from: Date()))] \(clean)" : clean
        switch Self.channel(for: line) {
        case .core: pendingCore += entry + "\n"
        case .app: pendingApp += entry + "\n"
        }
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            self.flush()
        }
    }

    /// Выложить накопленное — одно обновление вместо сотни.
    func flush() {
        flushScheduled = false
        if !pendingCore.isEmpty {
            coreText = Self.merge(pendingCore, into: coreText, limit: limit)
            pendingCore = ""
        }
        if !pendingApp.isEmpty {
            appText = Self.merge(pendingApp, into: appText, limit: limit)
            pendingApp = ""
        }
    }

    /// Убирает региональные индикаторы (эмодзи-флаги) из строки.
    private static func withoutFlags(_ line: String) -> String {
        guard line.unicodeScalars.contains(where: { (0x1F1E6...0x1F1FF).contains($0.value) }) else {
            return line
        }
        var scalars = String.UnicodeScalarView()
        for scalar in line.unicodeScalars {
            if (0x1F1E6...0x1F1FF).contains(scalar.value) { continue }
            scalars.append(scalar)
        }
        return String(scalars).trimmingCharacters(in: .whitespaces)
    }

    private static func merge(_ chunk: String, into text: String, limit: Int) -> String {
        var next = text + chunk
        if next.count > limit {
            next = String(next.suffix(limit / 2))
        }
        return next
    }

    func text(for channel: Channel) -> String {
        switch channel {
        case .core: return coreText + pendingCore
        case .app: return appText + pendingApp
        }
    }

    func clear(_ channel: Channel) {
        switch channel {
        case .core:
            pendingCore = ""
            coreText = ""
        case .app:
            pendingApp = ""
            appText = ""
        }
    }

    func clearAll() {
        pendingCore = ""
        pendingApp = ""
        flushScheduled = false
        coreText = ""
        appText = ""
    }

    /// Хвост журнала для показа: `Text` на сотнях килобайт подвисает, а свежее — внизу.
    func tail(_ lines: Int = 600, channel: Channel = .core) -> String {
        var snapshot = text(for: channel)
        if snapshot.isEmpty { return "" }
        let parts = snapshot.split(separator: "\n", omittingEmptySubsequences: false)
        if parts.count > lines {
            snapshot = parts.suffix(lines).joined(separator: "\n")
        }
        return snapshot
    }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}
