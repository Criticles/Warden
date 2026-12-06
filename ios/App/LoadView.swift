import SwiftUI
import UIKit

/// «Нагрузка»: сколько на самом деле ест приложение и туннель.
///
/// Цифры нужны для решений: расширение живёт в лимите памяти iOS, а в конфиг
/// туннеля теперь попадают все серверы. Без этого экрана видно только «вылетело».
struct LoadView: View {
    @State private var appMemory: UInt64 = 0
    @State private var appCPU: Double = 0
    @State private var freeMemory: UInt64?
    @State private var stats: TunnelStats?
    @State private var timer: Timer?
    @State private var sampler = LoadSampler()
    /// История за две минуты: один замер в секунду.
    @State private var cpuHistory: [Double] = []
    @State private var memoryHistory: [Double] = []
    private let historyLimit = 120

    private var totalMemory: UInt64 { Usage.deviceTotalBytes }
    private var memoryMB: Double { Double(appMemory) / 1_048_576 }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("ЦП").foregroundColor(.secondary)
                        Spacer()
                        Text(String(format: "%.0f %%", appCPU))
                            .font(.title2).monospacedDigit()
                    }
                    Sparkline(values: cpuHistory, color: .teal)
                    Text("100 % — одно ядро целиком, за 2 минуты")
                        .font(.caption2).foregroundColor(.secondary)
                }
                .padding(.vertical, 4)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Память").foregroundColor(.secondary)
                        Spacer()
                        Text(String(format: "%.1f МБ", memoryMB))
                            .font(.title2).monospacedDigit()
                    }
                    Sparkline(values: memoryHistory, color: .orange)
                    Text("За 2 минуты").font(.caption2).foregroundColor(.secondary)
                }
                .padding(.vertical, 4)
            } header: {
                Text("Приложение")
            }

            Section {
                row("Память", stats?.memoryBytes.map { size(UInt64(max(0, $0))) } ?? "—")
                // Свежесть данных не отдельной строкой: если расширение перестало
                // писать снимок, это и есть состояние — цифрам верить нельзя.
                row("Состояние", stateText)
            } header: {
                Text("Расширение (VPN)")
            } footer: {
                Text("У расширения свой жёсткий лимит памяти. Если он приближается к пределу, iOS прибивает туннель — здесь это видно заранее.")
            }

            Section {
                row("Свободно", freeMemory.map(size) ?? "—")
                row("Всего", size(totalMemory))
            } header: {
                Text("Телефон")
            }
        }
        .navigationTitle("Нагрузка")
        .onAppear(perform: start)
        .onDisappear(perform: stop)
    }

    private var stateText: String {
        guard let stats else { return "туннель выключен" }
        let age = Int(Date().timeIntervalSince(stats.at))
        if age > 10 { return "нет данных \(age) с" }
        return "работает"
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundColor(.secondary).monospacedDigit()
        }
    }

    private func size(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory)
    }

    private func start() {
        sample()
        // 1 с: чаще — рябь в цифрах, реже — не видно пиков при подключении.
        let timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            Task { @MainActor in sample() }
        }
        self.timer = timer
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
    }

    @MainActor
    private func sample() {
        appMemory = Usage.memoryBytes()
        appCPU = sampler.cpuPercent()
        freeMemory = Usage.deviceFreeBytes()
        stats = TunnelStats.read()
        cpuHistory.append(appCPU)
        memoryHistory.append(memoryMB)
        if cpuHistory.count > historyLimit { cpuHistory.removeFirst(cpuHistory.count - historyLimit) }
        if memoryHistory.count > historyLimit { memoryHistory.removeFirst(memoryHistory.count - historyLimit) }
    }
}

/// График без фреймворка Charts: минимальная iOS у приложения — 15, а Charts требует 16.
/// Шкала подстраивается под данные, иначе плавный рост памяти выглядел бы прямой линией.
private struct Sparkline: View {
    var values: [Double]
    var color: Color

    var body: some View {
        GeometryReader { geo in
            let low = values.min() ?? 0
            let high = values.max() ?? 1
            let span = max(high - low, max(high, 1) * 0.15)
            Path { path in
                for (index, value) in values.enumerated() {
                    let x = values.count > 1
                        ? geo.size.width * CGFloat(index) / CGFloat(values.count - 1)
                        : 0
                    let ratio = CGFloat(max(0, min(1, (value - low) / span)))
                    let y = geo.size.height - 4 - (geo.size.height - 8) * ratio
                    if index == 0 {
                        path.move(to: CGPoint(x: x, y: y))
                    } else {
                        path.addLine(to: CGPoint(x: x, y: y))
                    }
                }
            }
            .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        }
        .frame(height: 56)
        .background(color.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}
