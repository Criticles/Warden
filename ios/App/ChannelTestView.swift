import SwiftUI

/// «Замер канала»: лестница объёмов (8 → 512 КиБ) через каждый сервер по очереди
/// и срезы потока по времени (каждые 250 мс). Только вручную: кнопка «Запустить».
struct ChannelTestView: View {
    @EnvironmentObject private var store: ProfileStore
    @EnvironmentObject private var engine: DevEngine
    @State private var exportItem: ExportFile?

    var body: some View {
        List {
            Section {
                if engine.channelRunning {
                    Button(role: .destructive) {
                        engine.cancelChannelTest()
                    } label: {
                        Label("Остановить", systemImage: "stop.fill")
                    }
                } else {
                    Button {
                        engine.runChannelTest(profiles: store.profiles)
                    } label: {
                        Label("Запустить", systemImage: "play.fill")
                    }
                    .disabled(store.profiles.isEmpty)
                }
            } header: {
                Text("Проверка")
            } footer: {
                Text("Подряд все серверы: 8 → 16 → 32 → 64 → 128 → 256 → 512 КиБ. Каждый шаг — отдельное соединение через сервер; внутри шага поток пишется срезами каждые 250 мс. Таймаут шага 20 с (чтобы «не успел» не путать с «оборвало»), пауза 3 с между серверами. Трафик — до ~1 МиБ на сервер.")
            }

            if !engine.channel.isEmpty {
                Section("Результаты") {
                    ForEach(engine.channel) { row in
                        ChannelRowView(row: row)
                    }
                }
            }

            if !engine.channelHistory.isEmpty {
                Section {
                    Button {
                        exportCSV()
                    } label: {
                        Label("Экспорт CSV (\(engine.channelHistory.count))", systemImage: "square.and.arrow.up")
                    }
                } header: {
                    Text("История")
                } footer: {
                    Text("Серии сохраняются в приложении (последние 30): дата, сеть, сервер, шаги, срезы.")
                }
            }
        }
        .navigationTitle("Замер канала")
        .onAppear { engine.loadChannelHistory() }
        .sheet(item: $exportItem) { item in
            ShareSheet(items: [item.url])
        }
    }

    private func exportCSV() {
        let stamp = Self.stamp.string(from: Date())
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("warden-channel-" + stamp + ".csv")
        do {
            try engine.channelCSV().write(to: url, atomically: true, encoding: .utf8)
            exportItem = ExportFile(url: url)
        } catch {
            // tmp почти недоступен только при нуле места — молчим, экран и так показывает историю
        }
    }

    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmm"
        return formatter
    }()
}

/// Строка одного сервера: имя, шаги лестницы и итог.
private struct ChannelRowView: View {
    let row: DevEngine.ChannelRow

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(row.name).font(.subheadline).lineLimit(2)
                Spacer(minLength: 8)
                Text(status).font(.caption).foregroundColor(statusColor)
            }
            Text(row.badge).font(.caption2).foregroundColor(.secondary)
            if !row.steps.isEmpty {
                Text(stepsLine)
                    .font(.caption2)
                    .monospaced()
                    .foregroundColor(.secondary)
            }
            if let note = row.note {
                Text(note).font(.caption2).foregroundColor(.orange)
            }
        }
    }

    private var status: String {
        if !row.done { return row.steps.isEmpty ? "ожидает" : "идёт…" }
        if let broken = row.brokenAt { return "обрыв на \(broken) КиБ" }
        return "до 512 КиБ"
    }

    private var statusColor: Color {
        if !row.done { return .secondary }
        return row.brokenAt == nil ? .green : .red
    }

    private var stepsLine: String {
        row.steps.map { step in
            let secs = Double(step.millis ?? 0) / 1000
            let mark = step.ok ? "✓" : "✗"
            return "\(step.sizeKiB)\(mark) \(String(format: "%.1f", secs))с"
        }.joined(separator: "  ")
    }
}
