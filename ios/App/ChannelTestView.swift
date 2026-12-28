import SwiftUI

/// «Замер канала»: лестница объёмов (из настроек, по умолчанию 8 → 512 КиБ) через
/// каждый сервер по очереди и срезы потока по времени (каждые 250 мс). Только вручную.
struct ChannelTestView: View {
    @EnvironmentObject private var store: ProfileStore
    @EnvironmentObject private var engine: DevEngine
    @EnvironmentObject private var prefs: Prefs
    @State private var exportItem: ExportFile?
    /// Ступени лестницы в редакторе; сохраняются в prefs.channelPlan («КиБ:с,…»).
    @State private var rungs: [DevEngine.ChannelRung] = []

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
                Text("Подряд все серверы по лестнице ниже. Каждый шаг — отдельное соединение через сервер; внутри шага поток пишется срезами каждые 250 мс. Пауза 3 с между серверами.")
            }

            Section {
                ForEach($rungs) { $rung in
                    HStack(spacing: 6) {
                        TextField("КиБ", value: $rung.kib, formatter: Self.intFormat)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .font(.system(.subheadline, design: .monospaced))
                            .frame(width: 56)
                        Text("КиБ").font(.caption).foregroundColor(.secondary)
                        Spacer(minLength: 8)
                        TextField("с", value: $rung.seconds, formatter: Self.intFormat)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .font(.system(.subheadline, design: .monospaced))
                            .frame(width: 56)
                        Text("с").font(.caption).foregroundColor(.secondary)
                    }
                }
                .onDelete { offsets in
                    rungs.remove(atOffsets: offsets)
                }
                Button {
                    let last = rungs.last?.kib ?? 64
                    rungs.append(DevEngine.ChannelRung(kib: min(last * 2, 10240), seconds: 20))
                } label: {
                    Label("Добавить объём", systemImage: "plus")
                }
                Button {
                    rungs = DevEngine.parseChannelPlan(DevEngine.defaultChannelPlan)
                    prefs.channelPlan = ""
                } label: {
                    Label("Вернуть 8 → 512 КиБ", systemImage: "arrow.counterclockwise")
                }
            } header: {
                Text("Лестница объёмов")
            } footer: {
                Text("Шаги идут сверху вниз; у каждого объёма свой предел времени (2–300 с): столько даётся на скачивание, иначе шаг считается обрывом. Сдвиг влево — удалить ступень. Пусто — лестница по умолчанию 8 → 512 КиБ по 20 с.")
            }

            if !engine.channel.isEmpty {
                Section("Результаты") {
                    ForEach(engine.channel) { row in
                        HStack(alignment: .top, spacing: 8) {
                            ChannelRowView(row: row)
                            // Перетест одного сервера: лестница заново только для него.
                            Button {
                                retest(row)
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.subheadline.weight(.medium))
                            }
                            .buttonStyle(.borderless)
                            .disabled(engine.channelRunning)
                            .accessibilityLabel("Перетестировать " + row.name)
                        }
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
        .onAppear {
            engine.loadChannelHistory()
            let stored = DevEngine.parseChannelPlan(prefs.channelPlan)
            rungs = stored.isEmpty ? DevEngine.parseChannelPlan(DevEngine.defaultChannelPlan) : stored
        }
        .onChange(of: rungs) { newRungs in
            prefs.channelPlan = DevEngine.channelPlanText(newRungs)
        }
        .sheet(item: $exportItem) { item in
            ShareSheet(items: [item.url])
        }
    }

    private func retest(_ row: DevEngine.ChannelRow) {
        guard let profile = store.profiles.first(where: { $0.id == row.id }) else { return }
        engine.retestChannel(profile: profile)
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

    private static let intFormat: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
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
                    .font(.system(.caption2, design: .monospaced))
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
        return row.steps.isEmpty ? "—" : "вся лестница"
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
