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
    @State private var battery: Float?
    @State private var batteryState: UIDevice.BatteryState = .unknown
    @State private var stats: TunnelStats?
    @State private var timer: Timer?
    @State private var sampler = LoadSampler()

    private var totalMemory: UInt64 { Usage.deviceTotalBytes }

    var body: some View {
        List {
            Section {
                row("Память", size(appMemory))
                row("ЦП", String(format: "%.0f %%", appCPU))
            } header: {
                Text("Приложение")
            } footer: {
                Text("ЦП — сумма по всем ядрам, 100 % = одно ядро целиком.")
            }

            Section {
                row("Память", stats?.memoryBytes.map { size(UInt64(max(0, $0))) } ?? "—")
                row("Состояние", stats == nil ? "туннель выключен" : "работает")
                if let stats {
                    row("Снимок", "\(Int(Date().timeIntervalSince(stats.at))) с назад")
                }
            } header: {
                Text("Расширение (VPN)")
            } footer: {
                Text("У расширения свой жёсткий лимит памяти. Если он приближается к пределу, iOS прибивает туннель — здесь это видно заранее.")
            }

            Section {
                row("Свободно", freeMemory.map(size) ?? "—")
                row("Всего", size(totalMemory))
                row("Батарея", batteryText)
            } header: {
                Text("Телефон")
            }
        }
        .navigationTitle("Нагрузка")
        .onAppear(perform: start)
        .onDisappear(perform: stop)
    }

    private var batteryText: String {
        guard let battery else { return "—" }
        let percent = Int((battery * 100).rounded())
        switch batteryState {
        case .charging: return "\(percent) % · заряжается"
        case .full: return "\(percent) % · заряжено"
        case .unplugged: return "\(percent) % · от батареи"
        default: return "\(percent) %"
        }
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
        UIDevice.current.isBatteryMonitoringEnabled = true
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
        UIDevice.current.isBatteryMonitoringEnabled = false
    }

    @MainActor
    private func sample() {
        appMemory = Usage.memoryBytes()
        appCPU = sampler.cpuPercent()
        freeMemory = Usage.deviceFreeBytes()
        stats = TunnelStats.read()
        let level = UIDevice.current.batteryLevel
        battery = level >= 0 ? level : nil
        batteryState = UIDevice.current.batteryState
    }
}
