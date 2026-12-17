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

    /// Тестовый режим с огромным журналом: файл расширения до 50 МБ, храним последние 40 МБ.
    /// При переполнении хвост копируется кусками по 1 МБ во временный файл — так в расширении
    /// не читается весь файл целиком (память у него ограничена ~50 МБ).
    private static let limitBytes = 50 * 1024 * 1024
    private static let keepBytes = 40 * 1024 * 1024
    private static func trimIfNeeded(_ url: URL) {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? Int) ?? 0
        guard size > limitBytes,
              let reader = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? reader.close() }
        let start = max(0, size - keepBytes)
        do { try reader.seek(toOffset: UInt64(start)) } catch { return }
        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(url.lastPathComponent + ".tmp")
        try? FileManager.default.removeItem(at: tmp)
        guard FileManager.default.createFile(atPath: tmp.path, contents: nil),
              let writer = try? FileHandle(forWritingTo: tmp) else { return }
        defer { try? writer.close() }
        var first = start > 0
        while true {
            guard let data = try? reader.read(upToCount: 1 << 20), !data.isEmpty else { break }
            var chunk = data
            if first {
                first = false
                // Первый кусок может начаться с середины строки — отбрасываем её хвост.
                if let newline = data.firstIndex(of: 0x0A) {
                    chunk = data.subdata(in: data.index(after: newline)..<data.endIndex)
                }
            }
            try? writer.write(contentsOf: chunk)
        }
        try? writer.close()
        _ = try? FileManager.default.replaceItemAt(url, withItemAt: tmp)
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
