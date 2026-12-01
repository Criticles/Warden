import SwiftUI

/// «Сведения» о сервере: пинг, скорость, расход за всё время и параметры подключения.
/// Всё, что можно обновить, обновляется здесь же.
struct ServerDetailsView: View {
    @EnvironmentObject private var engine: DevEngine
    @EnvironmentObject private var tunnel: TunnelController
    @EnvironmentObject private var store: ProfileStore
    @EnvironmentObject private var prefs: Prefs
    @EnvironmentObject private var rules: RuleStore
    @Environment(\.presentationMode) private var presentation
    /// Сколько строк показывать до раскрытия.
    private static let collapsedRows = 4
    @State private var expanded = false

    @StateObject private var stats = TrafficStatsStore.shared

    let profile: Profile

    private var bulkRow: DevEngine.BulkRow? {
        engine.bulk.first { $0.id == profile.id }
    }

    private var speed: DevEngine.SpeedResult? {
        engine.speed[profile.id]
    }

    private var traffic: (up: Int64, down: Int64) {
        stats.total(profile: profile.name)
    }

    private var pingText: String {
        guard let row = bulkRow, let result = row.result else { return "не проверялся" }
        guard result.ok else { return ProbeResult.unavailable }
        let country = Probe.countryName(code: result.countryCode, fallback: result.country) ?? result.ip ?? ""
        let millis = result.millis.map { String($0) + " мс" } ?? ""
        return (country + " · " + millis).trimmingCharacters(in: .whitespaces)
    }

    private var speedText: String {
        guard let speed else { return "не измерялась" }
        let down = String(format: "↓ %.1f", speed.downMbps)
        let up = speed.upMbps > 0 ? String(format: " · ↑ %.1f", speed.upMbps) : ""
        return down + up + " Мбит/с"
    }

    private var trafficText: String {
        let up = Format.size(traffic.up)
        let down = Format.size(traffic.down)
        return "↑ " + up + " · ↓ " + down
    }

    private var visibleRows: [(String, String)] {
        let rows = ServerInfo.rows(for: profile)
        guard !expanded, rows.count > Self.collapsedRows else { return rows }
        return Array(rows.prefix(Self.collapsedRows))
    }

    private func rowView(_ row: (String, String)) -> some View {
        HStack {
            Text(row.0)
            Spacer()
            Text(row.1)
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }

    var body: some View {
        content
    }

    private var content: some View {
        NavigationView {
            List {
                Section {
                    HStack(alignment: .top) {
                        Text(profile.name).font(.subheadline.weight(.medium))
                        Spacer()
                        ProtocolBadge(text: profile.badge ?? profile.kind.title)
                    }
                    if let note = profile.userNote {
                        Text(note)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                } header: {
                    Text("Сервер")
                }

                Section {
                    HStack {
                        Text("Пинг")
                        Spacer()
                        Text(pingText)
                            .font(.footnote)
                            .foregroundColor(bulkRow?.result?.ok == true ? Theme.pingColor(bulkRow?.result?.millis) : .secondary)
                            .multilineTextAlignment(.trailing)
                    }
                    HStack {
                        Text("Скорость")
                        Spacer()
                        Text(speedText)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Text("Трафик за всё время")
                        Spacer()
                        Text(trafficText)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                    HStack(spacing: 8) {
                        // Звезда — по центру строки, чуть левее кнопок замера.
                        Button {
                            store.toggleFavorite(profile)
                        } label: {
                            Image(systemName: profile.favorite ? "star.fill" : "star")
                                .font(.system(size: 17))
                                .foregroundColor(profile.favorite ? .yellow : Color(uiColor: .tertiaryLabel))
                                .frame(width: 30, height: 30)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        PlaqueButton(title: "Пинг", icon: "waveform.path.ecg") {
                            if tunnel.isConnected {
                                Task {
                                    let seconds = prefs.testTimeoutSec > 0 ? prefs.testTimeoutSec : 5
                                    engine.markProbing(profile)
                                    let result = await TunnelPinger.probe(profile: profile,
                                                                          tunnel: tunnel,
                                                                          timeoutSec: seconds)
                                    engine.applyProbe(result, for: profile)
                                }
                            } else {
                                engine.runCheck(profile: profile)
                            }
                        }
                        .disabled(engine.bulkRunning)
                        PlaqueButton(title: "Скорость", icon: "speedometer") {
                            if tunnel.isConnected {
                                let megabytes = prefs.speedMegabytes > 0 ? prefs.speedMegabytes : 10
                                Task { await engine.measureTunnelSpeed(profile: profile, megabytes: megabytes) }
                            } else {
                                engine.runSpeedAll(profiles: [profile])
                            }
                        }
                        .disabled(engine.speedRunning != nil || engine.bulkRunning)
                        Spacer()
                        if engine.speedRunning == profile.id || engine.bulkRunning {
                            ProgressView().scaleEffect(0.7)
                        }
                    }
                } header: {
                    Text("Показатели")
                } footer: {
                    Text("Пинг меряется по уже поднятому соединению. Замер скорости качает данные через этот сервер, поэтому текущее подключение на время теста прерывается.")
                }

                Section {
                    // В свёрнутом виде — только первые строки: по ним видно, что за сервер.
                    // Остальное по кнопке, иначе карточка у AWG/Hysteria занимает весь экран.
                    ForEach(Array(visibleRows.enumerated()), id: \.offset) { pair in
                        rowView(pair.element)
                    }
                    if ServerInfo.rows(for: profile).count > Self.collapsedRows {
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) { expanded.toggle() }
                        } label: {
                            HStack {
                                Text(expanded ? "Свернуть" : "Показать все параметры")
                                    .font(.subheadline)
                                Spacer()
                                Text(expanded ? "" : "+\(ServerInfo.rows(for: profile).count - Self.collapsedRows)")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("Настройки сервера")
                }

                Section {
                    Button {
                        store.select(profile.id)
                        engine.start(profile: profile, pool: store.profiles, plan: rules.plan,
                                     quickPlan: rules.quickPlan,
                                     ruleSetPaths: rules.ruleSetPaths(),
                            chainEntries: store.chainEntries())
                        presentation.wrappedValue.dismiss()
                    } label: {
                        Label("Подключиться к этому серверу", systemImage: "power")
                    }
                    Button(role: .destructive) {
                        store.delete(profile)
                        presentation.wrappedValue.dismiss()
                    } label: {
                        Label("Удалить сервер", systemImage: "trash")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Сведения")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { presentation.wrappedValue.dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
    }
}
