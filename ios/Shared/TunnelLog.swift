import Foundation

/// Простейший лог в App Group: расширение пишет, приложение читает.
/// Отдельный файл выбран специально — network-extension не может держать UI,
/// а обмен сообщениями `handleAppMessage` теряет строки при остановке туннеля.
enum TunnelLog {
    private static let queue = DispatchQueue(label: "throne.tunnel.log")
    /// Форматтер дорогой в создании; используется только внутри `queue` (последовательной).
    private static let stampFormatter = ISO8601DateFormatter()

    static func write(_ line: String) {
        guard let url = Shared.logURL else { return }
        // Журнал уезжает с устройства — секретам в нём не место.
        let line = SecretMask.apply(line)
        let date = Date()
        queue.async {
            let text = "[\(stampFormatter.string(from: date))] \(line)\n"
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(Data(text.utf8))
                try? handle.close()
            } else {
                try? text.write(to: url, atomically: true, encoding: .utf8)
            }
            // Хвост важнее начала: причина смерти туннеля всегда в последних строках,
            // а разросшийся файл до них не долистать и он не влезает в экспорт.
            Self.trimIfNeeded(url)
        }
    }

    /// Оставляем последние строки, если файл распух (≈ 2,5 МБ): при debug-уровне
    /// шум соединений съедает 1400 строк за ~3,5 минуты, а эксперименты со сменой
    /// сети надо разбирать целиком, а не по огрызку.
    private static func trimIfNeeded(_ url: URL) {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? Int) ?? 0
        guard size > 2_560_000,
              let handle = try? FileHandle(forReadingFrom: url) else { return }
        // Раньше файл целиком грузился в String и дробился на 20000+ подстрок —
        // пик в несколько раз больше файла внутри расширения с лимитом ~50 МБ.
        // Теперь читаем только последние ~1,5 МБ как Data и режем по границе строки.
        let keep = 1_500_000
        let tail: Data
        do {
            try handle.seek(toOffset: UInt64(max(0, size - keep)))
            tail = (try handle.readToEnd()) ?? Data()
            try handle.close()
        } catch {
            try? handle.close()
            return
        }
        var body = tail
        if size > keep, let newline = body.firstIndex(of: 0x0A) {
            body = body.suffix(from: body.index(after: newline))
        }
        try? body.write(to: url, options: .atomic)
    }

    static func read() -> String {
        guard let url = Shared.logURL else { return "" }
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    static func clear() {
        guard let url = Shared.logURL else { return }
        try? "".write(to: url, atomically: true, encoding: .utf8)
    }
}
