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
    /// Раньше было 400 000 знаков — на активном трафике это ~2–3 минуты ядра,
    /// и хвост «Пинг всех» не помещался. Теперь 50 млн знаков на канал (два канала
    /// вместе — около 100 МБ): длинные тесты сторожа и серий влезают целиком.
    private let limit = 50_000_000
    /// Буферы непринятых строк и признак уже запланированной выкладки.
    private var pendingCore = ""
    private var pendingApp = ""
    private var flushScheduled = false

    /// Канал определяется по префиксу: ядра всегда пишут «core: …» или «turnable: …»,
    /// а всё из расширения туннеля приходит с префиксом «туннель: » — это тоже ядро,
    /// иначе вкладка «Ядра» оставалась пустой, пока VPN поднят.
    private static func channel(for line: String) -> Channel {
        if line.hasPrefix("core: ") || line.hasPrefix("turnable: ") || line.hasPrefix("xray: ")
            || line.hasPrefix("туннель: ") {
            return .core
        }
        return .app
    }

    /// Последняя записанная строка и когда: одинаковые подряд не пишем —
    /// ядро умеет выдавать одну и ту же ошибку сотнями строк в секунду.
    private var lastLine = ""
    private var lastChannel: Channel = .app
    private var lastLineAt = Date.distantPast
    private var suppressed = 0

    /// Строки замеров и сторожа не сворачиваем: даже повторяющиеся нужны по одной.
    private static func alwaysKeep(_ line: String) -> Bool {
        line.hasPrefix("пинг: ") || line.hasPrefix("итог: ") || line.hasPrefix("проверка: ")
            || line.hasPrefix("проверка отменена") || line.hasPrefix("сторож: ")
            || line.contains("→ Недоступен") || line.hasPrefix("параллельный пинг")
    }

    func append(_ line: String, stamp: Bool = true) {
        // Флаги стран — пары regional indicator: в моноширинном шрифте они рисуются
        // квадратами, и журнал превращается в кашу. Название страны в строке и так есть.
        // Токен подписки и ключи из строки убираем до записи: журнал пересылают как есть.
        let clean = Self.withoutFlags(SecretMask.apply(line))
        guard Self.isWorthKeeping(clean) else { return }
        let now = Date()
        if !Self.alwaysKeep(clean), clean == lastLine, now.timeIntervalSince(lastLineAt) < 2 {
            suppressed += 1
            lastLineAt = now
            return
        }
        if suppressed > 0 {
            let repeatCount = suppressed
            suppressed = 0
            // Пометка о повторе идёт в тот же канал, что и сама строка: раньше она
            // всегда падала в «Debug», и там оставались сироты без текста.
            enqueue("… предыдущая строка повторилась ещё " + String(repeatCount) + " раз",
                    stamp: stamp, channel: lastChannel)
        }
        lastLine = clean
        lastLineAt = now
        lastChannel = Self.channel(for: clean)
        enqueue(clean, stamp: stamp, channel: lastChannel)
    }

    private func enqueue(_ line: String, stamp: Bool, channel: Channel? = nil) {
        // Метка времени на каждой строке: без неё app-события не встают в хронологию
        // с логами ядра, и разбор «кто и когда» превращается в гадание.
        let entry = "[\(Self.formatter.string(from: Date()))] \(line)"
        switch channel ?? Self.channel(for: line) {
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

    /// Что вообще стоит показывать в журнале.
    ///
    /// Ядро пишет на уровне trace целые простыни (`XtlsPadding`, воркеры WireGuard,
    /// `connection upload finished` на каждое соединение) — по такому журналу ничего
    /// не найти. Оставляем INFO, WARN и ERROR: старт, соединения, ошибки.
    /// Отбрасываем неважное только в обычном режиме: при включённом тумблере
    /// «Подробные логи» показываем всё, включая DEBUG/TRACE ядра.
    private static func isWorthKeeping(_ line: String) -> Bool {
        // Строки расширения приходят как «[2026-…Z] core: DEBUG[…] …» — сначала
        // снимаем отметку времени, потом префикс «туннель: ». Иначе фильтр не видел
        // уровня, и в журнал лез весь DEBUG: тысячи строк за сеанс.
        var text = line
        if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
            text = String(text[text.index(after: close)...]).trimmingCharacters(in: .whitespaces)
        }
        if text.hasPrefix("туннель: ") { text.removeFirst("туннель: ".count) }
        guard text.hasPrefix("core: ") else { return true }
        if text.contains("TRACE[") || text.contains("DEBUG[") {
            return UserDefaults.standard.bool(forKey: "prefs.coreDebug")
        }
        return true
    }

    /// Выложить накопленное — одно обновление вместо сотни.
    func flush() {
        flushScheduled = false
        if !pendingCore.isEmpty {
            coreText = Self.merge(pendingCore, into: coreText, limit: limit)
            Self.persist(pendingCore, channel: .core)
            pendingCore = ""
        }
        if !pendingApp.isEmpty {
            appText = Self.merge(pendingApp, into: appText, limit: limit)
            Self.persist(pendingApp, channel: .app)
            pendingApp = ""
        }
    }

    // MARK: - Файл журнала

    /// Экономная запись на диск: два файла (ядра и приложение) с жёстким пределом.
    /// Когда файл перерастает предел, оставляем только половину — свежие строки.
    private static let fileLimit = 50 * 1024 * 1024
    /// При переполнении оставляем последние 40 МБ — на активном трафике это
    /// десятки минут ядра; два файла вместе — около 100 МБ.
    private static let fileTail = 40 * 1024 * 1024
    private static let fileQueue = DispatchQueue(label: "throne.log.file", qos: .utility)

    private static func fileURL(_ channel: Channel) -> URL? {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let folder = base.appendingPathComponent("Throne/Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(channel == .core ? "core.log" : "app.log")
    }

    private static func persist(_ chunk: String, channel: Channel) {
        guard let url = fileURL(channel), let data = chunk.data(using: .utf8) else { return }
        fileQueue.async {
            let manager = FileManager.default
            if !manager.fileExists(atPath: url.path) {
                try? data.write(to: url, options: .atomic)
                return
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            }
            let size = (try? manager.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            guard size > fileLimit, let stored = try? Data(contentsOf: url) else { return }
            let tail = stored.suffix(fileTail)
            try? Data(tail).write(to: url, options: .atomic)
        }
    }

    /// Текущий файл журнала: его отдаём в экспорт, он переживает перезапуск.
    static func fileText(_ channel: Channel) -> String {
        guard let url = fileURL(channel), let data = try? Data(contentsOf: url) else { return "" }
        return String(decoding: data, as: UTF8.self)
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
            // Журнал расширения тоже: иначе после перезахода его хвост снова
            // подмержится в «Ядра» и «очищенный» журнал вернётся.
            TunnelLog.clear()
        case .app:
            pendingApp = ""
            appText = ""
        }
        // Раньше очистка трогала только память: файлы core.log/app.log оставались,
        // и экспорт снова показывал старые часы логов («— текущая сессия —» после них).
        Self.truncateFile(channel)
    }

    private static func truncateFile(_ channel: Channel) {
        guard let url = fileURL(channel) else { return }
        fileQueue.async { try? Data().write(to: url, options: .atomic) }
    }

    // MARK: - «Логи» (полезное пользователю) и «Подробные логи»

    private static func withoutStamp(_ line: String) -> String {
        var text = line.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("["), let close = text.firstIndex(of: "]") {
            text = String(text[text.index(after: close)...]).trimmingCharacters(in: .whitespaces)
        }
        return text
    }

    private static func innerTunnel(_ text: String) -> String {
        guard text.hasPrefix("туннель: ") else { return text }
        var inner = String(text.dropFirst("туннель: ".count))
        if inner.hasPrefix("["), let close = inner.firstIndex(of: "]") {
            inner = String(inner[inner.index(after: close)...]).trimmingCharacters(in: .whitespaces)
        }
        return inner
    }

    /// Строка полезна пользователю: сторож, переключения, пинги и замеры, подъём
    /// Turnable, ошибки. Служебные соединения и info/debug ядра — нет.
    static func isUserLine(_ line: String) -> Bool {
        let text = innerTunnel(withoutStamp(line))
        if text.hasPrefix("turnable:") { return isTurnableSummary(text) }
        let low = text.lowercased()
        if low.contains("ошибк") || text.contains("ERROR") || low.contains("не удалось")
            || low.contains("не отвечает") || low.contains("не поднялся") || low.contains("таймаут")
            || low.contains("обрыв") || low.contains("упал ") || low.contains("отменено")
            || low.contains("недоступен") || low.contains("нет ответа") || low.contains("reconnect") {
            return true
        }
        if text.hasPrefix("сторож:") { return true }
        let prefixes = ["пинг:", "итог:", "проверка:", "проверка ", "параллельный пинг",
                        "пул при VPN", "вне пула", "скорость:", "выход:", "замер",
                        "старт:", "стоп:", "пауза", "возврат", "уведомление", "подключени",
                        "отключени", "туннель:", "startTunnel", "stopTunnel", "config:",
                        "startService", "xray: ", "warp:", "подпис", "импорт",
                        "маршрут", "правило", "правила", "сеть"]
        for prefix in prefixes where text.hasPrefix(prefix) { return true }
        if low.contains("снова работает") || low.contains("переключил") { return true }
        return false
    }

    /// Turnable в упрощённых логах — только итоги: подъём, остановка, отложен,
    /// запуск, ошибки. Процесс соединения (сокеты TURN, relay, link/path,
    /// статистика, reconnect, биндинг) остаётся только в подробных логах.
    private static func isTurnableSummary(_ text: String) -> Bool {
        let keep = ["подъём", "транспорт ", "запущен", "остановлен", "отложен",
                    "не удался", "ошибк", "не удалось", "нет конфига", "error", "fail"]
        return keep.contains { text.contains($0) }
    }

    private static func timeKey(_ line: String) -> String {
        guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return "" }
        return String(line[line.index(after: line.startIndex)..<close])
    }

    /// Слить два канала в хронологическом порядке и оставить хвост.
    static func mergeChronological(core: String, app: String, limit: Int = 600) -> [String] {
        func tail(_ text: String, _ lines: Int) -> [String] {
            let parts = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            return Array(parts.suffix(lines))
        }
        let a = tail(core, limit)
        let b = tail(app, limit)
        let merged = (a + b).sorted { timeKey($0) < timeKey($1) }
        return Array(merged.suffix(limit))
    }

    /// «Логи»: только полезные строки обоих каналов, по времени.
    func userTail(_ lines: Int = 600) -> String {
        let merged = Self.mergeChronological(core: text(for: .core), app: text(for: .app),
                                             limit: max(lines * 4, 1200))
        return merged.filter(Self.isUserLine).suffix(lines).joined(separator: "\n")
    }

    /// «Подробные логи»: всё из обоих каналов, по времени.
    func allTail(_ lines: Int = 600) -> String {
        Self.mergeChronological(core: text(for: .core), app: text(for: .app), limit: lines)
            .joined(separator: "\n")
    }

    /// Текст для экспорта «Логов»: из файлов и памяти, только полезные строки.
    func textForUsefulExport() -> String {
        var out = ""
        for channel in [Channel.core, Channel.app] {
            let stored = Self.fileText(channel)
            let memory = text(for: channel)
            let all = stored + (stored.isEmpty || memory.isEmpty ? "" : "\n") + memory
            let useful = all.split(separator: "\n", omittingEmptySubsequences: false)
                .map(String.init).filter(Self.isUserLine)
            if !useful.isEmpty {
                out += (out.isEmpty ? "" : "\n") + "=== \(channel == .core ? "ЯДРА" : "ПРИЛОЖЕНИЕ") ===\n"
                    + useful.joined(separator: "\n") + "\n"
            }
        }
        return out
    }

    /// Текст для экспорта «Подробных логов»: всё из файлов и памяти.
    func textForFullExport() -> String {
        func block(_ channel: Channel) -> String {
            let stored = Self.fileText(channel)
            let memory = text(for: channel)
            if stored.isEmpty { return memory }
            if memory.isEmpty { return stored }
            return stored + "\n— текущая сессия —\n" + memory
        }
        let core = block(.core)
        let app = block(.app)
        return "=== ЯДРА ===\n" + (core.isEmpty ? "пусто\n" : core)
            + "\n\n=== ПРИЛОЖЕНИЕ ===\n" + (app.isEmpty ? "пусто\n" : app)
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

extension Notification.Name {
    /// Копия восстановлена: хранилища перечитывают данные.
    static let wardenDidRestore = Notification.Name("throne.didRestore")
    /// Маршрутизация или правила изменились: поднятый туннель держит старый конфиг,
    /// его нужно пересобрать и перезапустить.
    static let wardenConfigDirty = Notification.Name("warden.configDirty")
    /// Пора применить отложенные изменения маршрута: ушли из настроек,
    /// свернули приложение или сменили режим.
    static let wardenApplyConfig = Notification.Name("warden.applyConfig")
}
